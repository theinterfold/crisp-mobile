// SPDX-License-Identifier: LGPL-3.0-only
//
// Routes every Barretenberg call of the worker to the host app, which runs it on native Barretenberg (the one linked into
// `crisp_core`, with its SRS already loaded). bb.js talks to every backend the same way: it msgpack-encodes `[[name, args]]`,
// passes the bytes to `backend.call` and decodes the msgpack answer, so the bytes go to the app's `/__bbapi` unchanged.
//
// The PXE proves through `Barretenberg.initSingleton`, and the staging pass prover calls `Barretenberg.new`; patching that one entry
// point sends the ClientIVC proofs of Aztec transactions and the staging pass proofs to native code. The hash functions the PXE
// needs synchronously (`BarretenbergSync`: Poseidon2, Pedersen) stay in WASM: a call to the host would cost more than the hash.
import { Barretenberg } from '@aztec-foundation/bb.js'
import { describeThrown, mark } from './trace'

export type BbCallStat = { n: number; ms: number; max: number; inBytes: number; outBytes: number }

// The same reasoning as trace.ts: the statistics and the listener are shared by every evaluation of this module.
const shared = globalThis as unknown as { crispBb?: { calls: Record<string, BbCallStat>; listener?: BbListener } }
const state = (shared.crispBb ??= { calls: {} })

/** Per `bbapi` command: calls, total wall ms, longest call and bytes. */
export const bbCalls: Record<string, BbCallStat> = state.calls

/** Called with the command name before a `bbapi` call starts and after it ends. */
export type BbListener = (command: string, phase: 'start' | 'end', ms?: number) => void
export const onBbCall = (fn: BbListener) => {
  state.listener = fn
}

/** The command name of a msgpack `[[name, args]]` request, read from the first bytes without decoding. */
function commandName(input: Uint8Array): string {
  if (input[0] !== 0x91 || input[1] !== 0x92) return '?'
  const tag = input[2]
  if ((tag & 0xe0) === 0xa0) return new TextDecoder().decode(input.subarray(3, 3 + (tag & 0x1f)))
  if (tag === 0xd9) return new TextDecoder().decode(input.subarray(4, 4 + input[3]))
  return '?'
}

class NativeBackend {
  async call(input: Uint8Array): Promise<Uint8Array> {
    const name = commandName(input)
    state.listener?.(name, 'start')
    const t0 = performance.now()
    let response: Response
    let bytes: Uint8Array
    try {
      response = await fetch('/__bbapi', { method: 'POST', body: input as BodyInit, headers: { 'content-type': 'application/octet-stream' } })
      bytes = new Uint8Array(await response.arrayBuffer())
    } catch (error) {
      mark(`bbapi ${name} ${input.length} B: no answer after ${Math.round(performance.now() - t0)} ms (${error instanceof Error ? error.message : describeThrown(error)})`)
      throw error instanceof Error ? error : new Error(`native bbapi ${name} rejected with ${describeThrown(error)}`)
    }
    if (!response.ok) {
      mark(`bbapi ${name} ${input.length} B: HTTP ${response.status} after ${Math.round(performance.now() - t0)} ms`)
      throw new Error(`native bbapi ${name} failed (${response.status}): ${new TextDecoder().decode(bytes)}`)
    }
    const ms = performance.now() - t0
    if (ms > 1000) mark(`bbapi ${name} ${input.length} B → ${bytes.length} B in ${Math.round(ms)} ms`)
    const stat = (bbCalls[name] ??= { n: 0, ms: 0, max: 0, inBytes: 0, outBytes: 0 })
    stat.n++
    stat.ms += ms
    stat.max = Math.max(stat.max, ms)
    stat.inBytes += input.length
    stat.outBytes += bytes.length
    state.listener?.(name, 'end', ms)
    return bytes
  }

  async destroy() {}
}

const GRUMPKIN_SRS_HOSTS = ['https://crs.aztec-cdn.foundation', 'https://crs.aztec-labs.com']

/**
 * The first `numPoints` points of the Grumpkin SRS, uncompressed (64 bytes each). bb.js's own `GrumpkinCrs` caches them in IndexedDB
 * (idb-keyval), whose connection the worker would keep for the engine's lifetime: WebKit drops it when iOS suspends the app, and the next
 * proof fails on the dead connection. The browser's HTTP cache serves repeat downloads, and the engine needs no IndexedDB at all.
 */
async function downloadGrumpkinSrs(numPoints: number): Promise<Uint8Array> {
  const init = { headers: { Range: `bytes=0-${numPoints * 64 - 1}` }, cache: 'force-cache' as const }
  let failure: unknown
  for (const host of GRUMPKIN_SRS_HOSTS) {
    try {
      const response = await fetch(`${host}/grumpkin_g1_v2.dat`, init)
      if (!response.ok && response.status !== 206) throw new Error(`HTTP ${response.status} from ${host}`)
      const bytes = new Uint8Array(await response.arrayBuffer())
      if (bytes.length !== numPoints * 64) throw new Error(`The Grumpkin SRS from ${host} has ${bytes.length} bytes, expected ${numPoints * 64}`)
      return bytes
    } catch (error) {
      failure = error
    }
  }
  throw failure
}

/** The Grumpkin SRS (ECCVM, IPA) is not part of the app's BN254 SRS: send it once per native process. */
let grumpkinReady: Promise<void> | undefined

async function initGrumpkin(api: Barretenberg, logger: (message: string) => void) {
  grumpkinReady ??= (async () => {
    const numPoints = 2 ** 16
    const started = performance.now()
    const pointsBuf = await downloadGrumpkinSrs(numPoints)
    logger(`Grumpkin SRS: ${pointsBuf.length} bytes in ${Math.round(performance.now() - started)} ms`)
    await api.srsInitGrumpkinSrs({ pointsBuf, numPoints })
  })()
  grumpkinReady.catch(() => (grumpkinReady = undefined))
  await grumpkinReady
}

/**
 * Makes `Barretenberg.new` return an instance backed by the host's native Barretenberg. The BN254 SRS is loaded by the host
 * (`init_srs` of `crisp_core`) before the worker starts; the instance sends no SRS of its own.
 *
 * It runs when this module loads, in every evaluation of it: the PXE's prover reaches `Barretenberg` through the evaluation its own chunks
 * import, which is not always the one the worker script started (see worker.ts), and an unpatched one proves in WASM, with bb.js's
 * IndexedDB SRS cache, in the WebView.
 */
function useNativeBarretenberg(logger: (message: string) => void) {
  ;(Barretenberg as unknown as { new: (options?: object) => Promise<Barretenberg> }).new = async (options = {}) => {
    const api = new Barretenberg(new NativeBackend() as never, options as never)
    await initGrumpkin(api, logger)
    return api
  }
}

useNativeBarretenberg((message) => console.info(`[bb.js] ${message}`))
