// SPDX-License-Identifier: LGPL-3.0-only
//
// Routes every Barretenberg call of the worker to the host app, which runs it on native Barretenberg (the one linked into
// `crisp_core`, with its SRS already loaded). bb.js talks to every backend the same way: it msgpack-encodes `[[name, args]]`,
// passes the bytes to `backend.call` and decodes the msgpack answer, so the bytes go to the app's `/__bbapi` unchanged.
//
// The PXE proves through `Barretenberg.initSingleton`, and the staging pass prover calls `Barretenberg.new`; patching that one entry
// point sends the ClientIVC proofs of Aztec transactions and the staging pass proofs to native code. The hash functions the PXE
// needs synchronously (`BarretenbergSync`: Poseidon2, Pedersen) stay in WASM: a call to the host would cost more than the hash.
import { Barretenberg, GrumpkinCrs } from '@aztec-foundation/bb.js'

export type BbCallStat = { n: number; ms: number; max: number; inBytes: number; outBytes: number }

/** Per `bbapi` command: calls, total wall ms, longest call and bytes. */
export const bbCalls: Record<string, BbCallStat> = {}

/** Called with the command name before a `bbapi` call starts and after it ends. */
export type BbListener = (command: string, phase: 'start' | 'end', ms?: number) => void
let listener: BbListener | undefined
export const onBbCall = (fn: BbListener) => {
  listener = fn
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
    listener?.(name, 'start')
    const t0 = performance.now()
    const response = await fetch('/__bbapi', { method: 'POST', body: input as BodyInit, headers: { 'content-type': 'application/octet-stream' } })
    const bytes = new Uint8Array(await response.arrayBuffer())
    if (!response.ok) throw new Error(`native bbapi ${name} failed (${response.status}): ${new TextDecoder().decode(bytes)}`)
    const ms = performance.now() - t0
    const stat = (bbCalls[name] ??= { n: 0, ms: 0, max: 0, inBytes: 0, outBytes: 0 })
    stat.n++
    stat.ms += ms
    stat.max = Math.max(stat.max, ms)
    stat.inBytes += input.length
    stat.outBytes += bytes.length
    listener?.(name, 'end', ms)
    return bytes
  }

  async destroy() {}
}

/** The Grumpkin SRS (ECCVM, IPA) is not part of the app's BN254 SRS: send it once per native process. */
let grumpkinReady: Promise<void> | undefined

async function initGrumpkin(api: Barretenberg, logger: (message: string) => void) {
  grumpkinReady ??= (async () => {
    const crs = await GrumpkinCrs.new(2 ** 16, undefined, logger)
    await api.srsInitGrumpkinSrs({ pointsBuf: crs.getG1Data(), numPoints: crs.numPoints })
  })()
  grumpkinReady.catch(() => (grumpkinReady = undefined))
  await grumpkinReady
}

/**
 * Makes `Barretenberg.new` return an instance backed by the host's native Barretenberg. The BN254 SRS is loaded by the host
 * (`init_srs` of `crisp_core`) before the worker starts; the instance sends no SRS of its own.
 */
export function useNativeBarretenberg(logger: (message: string) => void) {
  ;(Barretenberg as unknown as { new: (options?: object) => Promise<Barretenberg> }).new = async (options = {}) => {
    const api = new Barretenberg(new NativeBackend() as never, options as never)
    await initGrumpkin(api, logger)
    return api
  }
}
