// SPDX-License-Identifier: LGPL-3.0-only
//
// Aztec spike worker. It builds the same Aztec session as the CRISP poll app (crisp-signal/app/src/lib/aztec.ts):
// EmbeddedWallet + PXE, a Schnorr initializerless account, sponsored fees (SponsoredFPC), the CrispAztec contract.
// It runs in a Web Worker because Android WebView refuses synchronous `new WebAssembly.Module(>4 KB)` on the main
// thread, which the CRISP SDK's wasm-bindgen glue uses, and because the PXE runs long synchronous circuit code.
// main.ts forwards commands here and results back to Flutter (`SpikeChannel`).
//
// Proving backend, chosen by the `connect` command:
//   wasm   - bb.js default (WasmWorker; multithreaded only when the page is cross-origin isolated).
//   native - every `bbapi` msgpack call is POSTed to the host app (`/__bbapi`), which calls native Barretenberg.
import { Barretenberg } from '@aztec-foundation/bb.js'

type Json = Record<string, any>

const DEFAULTS = {
  nodeUrl: 'https://aztec-testnet.drpc.org',
  crispAztec: '0x032392ec7fe49760082a98ab724ca7f6b2cc111818bce13bed56eef19f16bd57',
}

// ---------------------------------------------------------------------------------------------------------------
// Messages to the page (which forwards them to the host)
// ---------------------------------------------------------------------------------------------------------------

function post(message: Json) {
  self.postMessage(JSON.parse(JSON.stringify(message, (_k, v) => (typeof v === 'bigint' ? v.toString() : v))))
}

const nativeConsole = { log: console.log, info: console.info, warn: console.warn, error: console.error, debug: console.debug }
const stats: Json = { simulateMs: [] as number[], witnessMs: [] as number[], chonkMs: [] as number[] }

function onLog(level: keyof typeof nativeConsole, args: unknown[]) {
  const text = args.map((a) => (typeof a === 'string' ? a : a instanceof Error ? `${a.name}: ${a.message}` : safeJson(a))).join(' ')
  // Aztec's own timings (see BBPrivateKernelProver and PXE): the only place the PXE reports them.
  let m = /Simulation completed for \S+ in ([\d.]+)ms/.exec(text)
  if (m) stats.simulateMs.push(Number(m[1]))
  m = /Private kernel witness generation took ([\d.]+)ms/.exec(text)
  if (m) stats.witnessMs.push(Number(m[1]))
  m = /"eventName":"client-ivc-proof-generation","duration":([\d.]+)/.exec(text)
  if (m) stats.chonkMs.push(Number(m[1]))
  post({ type: 'log', level, text: text.slice(0, 600) })
}
function safeJson(v: unknown) {
  try {
    return JSON.stringify(v, (_k, x) => (typeof x === 'bigint' ? x.toString() : x))
  } catch {
    return String(v)
  }
}
for (const level of Object.keys(nativeConsole) as (keyof typeof nativeConsole)[]) {
  console[level] = (...args: unknown[]) => {
    nativeConsole[level](...args)
    onLog(level, args)
  }
}
self.addEventListener('error', (e) => onLog('error', [`worker error ${e.message} @ ${e.filename}:${e.lineno}`]))
self.addEventListener('unhandledrejection', (e) => onLog('error', [`unhandledrejection ${e.reason?.stack ?? e.reason}`]))

// ---------------------------------------------------------------------------------------------------------------
// Backend instrumentation (+ the native backend)
// ---------------------------------------------------------------------------------------------------------------

/** Per `bbapi` command: calls, total wall ms, max ms, bytes in/out. */
const bbCalls: Record<string, { n: number; ms: number; max: number; inBytes: number; outBytes: number }> = {}
let backendMode: 'wasm' | 'native' = 'wasm'
let bbInstance: Barretenberg | undefined

/** The command name of a msgpack `[[name, args]]` request, read from the first bytes without decoding. */
function commandName(input: Uint8Array): string {
  if (input[0] !== 0x91 || input[1] !== 0x92) return '?'
  const tag = input[2]
  if ((tag & 0xe0) === 0xa0) return new TextDecoder().decode(input.subarray(3, 3 + (tag & 0x1f)))
  if (tag === 0xd9) return new TextDecoder().decode(input.subarray(4, 4 + input[3]))
  return '?'
}

/** Sends a `bbapi` request to the host app, which runs it on native Barretenberg and answers with the msgpack response. */
class NativeBridgeBackend {
  async call(input: Uint8Array): Promise<Uint8Array> {
    console.info(`[bb-native] -> ${commandName(input)} (${input.length} B)`)
    const response = await fetch('/__bbapi', { method: 'POST', body: input, headers: { 'content-type': 'application/octet-stream' } })
    const bytes = new Uint8Array(await response.arrayBuffer())
    if (!response.ok) throw new Error(`native bbapi failed (${response.status}): ${new TextDecoder().decode(bytes)}`)
    return bytes
  }
  async destroy() {}
}

function instrument(api: Barretenberg) {
  const backend = (api as any).backend
  const call = backend.call.bind(backend)
  backend.call = async (input: Uint8Array) => {
    const name = commandName(input)
    const t0 = performance.now()
    const out: Uint8Array = await call(input)
    const ms = performance.now() - t0
    const s = (bbCalls[name] ??= { n: 0, ms: 0, max: 0, inBytes: 0, outBytes: 0 })
    s.n++
    s.ms += ms
    s.max = Math.max(s.max, ms)
    s.inBytes += input.length
    s.outBytes += out.length
    if (ms > 500) console.info(`[bb] ${name} ${ms.toFixed(0)} ms (in ${input.length} B, out ${out.length} B, ${backendMode})`)
    return out
  }
}

/** The PXE's prover calls `Barretenberg.initSingleton`, which calls `Barretenberg.new`; patch that one entry point. */
const originalNew = Barretenberg.new.bind(Barretenberg)
;(Barretenberg as any).new = async (options: any = {}) => {
  const t0 = performance.now()
  let api: Barretenberg
  if (backendMode === 'native') {
    api = new Barretenberg(new NativeBridgeBackend() as any, options)
    await api.initSRSChonk(options.srsSize)
  } else {
    api = await originalNew({ ...options, logger: (m: string) => console.info(`[bb.js] ${m}`) })
  }
  instrument(api)
  bbInstance = api
  console.info(`[bb] Barretenberg.new (${backendMode}) ${(performance.now() - t0).toFixed(0)} ms`)
  return api
}

// ---------------------------------------------------------------------------------------------------------------
// Environment
// ---------------------------------------------------------------------------------------------------------------

async function probeWasmFeatures() {
  const bytes = (b: number[]) => new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...b])
  const ok = (b: number[]) => {
    try {
      return WebAssembly.validate(bytes(b))
    } catch {
      return false
    }
  }
  return {
    // memory.atomic.notify (threads): a shared memory declaration
    sharedMemory: (() => {
      try {
        new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true })
        return true
      } catch {
        return false
      }
    })(),
    simd: ok([1, 5, 1, 0x60, 0, 1, 0x7b, 3, 2, 1, 0, 10, 10, 1, 8, 0, 65, 0, 253, 15, 253, 98, 11]),
  }
}

async function environment(): Promise<Json> {
  let opfs = false
  try {
    opfs = !!(await navigator.storage.getDirectory())
  } catch {
    opfs = false
  }
  const mem = (performance as any).memory
  return {
    userAgent: navigator.userAgent,
    origin: location.origin,
    secureContext: isSecureContext,
    crossOriginIsolated,
    sharedArrayBuffer: typeof SharedArrayBuffer !== 'undefined',
    hardwareConcurrency: navigator.hardwareConcurrency,
    deviceMemoryGB: (navigator as any).deviceMemory,
    indexedDB: typeof indexedDB !== 'undefined',
    opfs,
    localStorageInWorker: typeof localStorage !== 'undefined',
    wasm: await probeWasmFeatures(),
    jsHeapLimitMB: mem ? Math.round(mem.jsHeapSizeLimit / 1048576) : undefined,
    promiseWithResolvers: typeof (Promise as any).withResolvers === 'function',
    arrayToSorted: typeof (Array.prototype as any).toSorted === 'function',
  }
}

// ---------------------------------------------------------------------------------------------------------------
// The Aztec session (mirrors crisp-signal/app/src/lib/aztec.ts `createSession`)
// ---------------------------------------------------------------------------------------------------------------

type Session = {
  node: any
  wallet: any
  address: any
  fee: { paymentMethod: any }
  mods: any
}
let session: Session | undefined
let crisp: any

async function timed<T>(name: string, timings: Record<string, number>, fn: () => Promise<T>): Promise<T> {
  const t0 = performance.now()
  post({ type: 'phase', name, state: 'start' })
  try {
    return await fn()
  } finally {
    timings[name] = Math.round(performance.now() - t0)
    post({ type: 'phase', name, state: 'end', ms: timings[name] })
  }
}

async function connect(args: Json): Promise<Json> {
  const timings: Record<string, number> = {}
  backendMode = args.backend === 'native' ? 'native' : 'wasm'
  const nodeUrl = args.nodeUrl ?? DEFAULTS.nodeUrl
  const mods = await timed('import_aztec_modules', timings, async () => {
    const [node, fee, contracts, bn254, constants, fpcMod, wallets, kv] = await Promise.all([
      import('@aztec-labs/aztec.js/node'),
      import('@aztec-labs/aztec.js/fee'),
      import('@aztec-labs/aztec.js/contracts'),
      import('@aztec-labs/foundation/curves/bn254'),
      import('@aztec-labs/constants'),
      import('@aztec-labs/noir-contracts.js/SponsoredFPC'),
      import('@aztec-labs/wallets/embedded'),
      import('@aztec-labs/kv-store/sqlite-opfs'),
    ])
    return { node, fee, contracts, bn254, constants, fpcMod, wallets, kv }
  })
  const { Fq, Fr } = mods.bn254
  const node = mods.node.createAztecNodeClient(nodeUrl)
  const wallet = await timed('wallet_create_pxe', timings, async () =>
    mods.wallets.EmbeddedWallet.create(node, { ephemeral: true, pxe: { proverEnabled: true, store: await mods.kv.openTmpStore(true) } }),
  )
  // The page owns localStorage and passes the stored account keys in; a fresh set is returned for it to keep.
  const stored: { secret: string; salt: string; signingKey: string } = args.account ?? {
    secret: Fr.random().toString(),
    salt: Fr.random().toString(),
    signingKey: Fq.random().toString(),
  }
  const account = await timed('create_account', timings, () =>
    wallet.createSchnorrInitializerlessAccount(Fr.fromHexString(stored!.secret), Fr.fromHexString(stored!.salt), Fq.fromHexString(stored!.signingKey)),
  )
  const fpc = await timed('register_sponsored_fpc', timings, async () => {
    const instance = await mods.contracts.getContractInstanceFromInstantiationParams(mods.fpcMod.SponsoredFPCContract.artifact, {
      salt: new Fr(mods.constants.SPONSORED_FPC_SALT),
    })
    await wallet.registerContract(instance, mods.fpcMod.SponsoredFPCContract.artifact)
    return instance
  })
  session = { node, wallet, address: account.address, fee: { paymentMethod: new mods.fee.SponsoredFeePaymentMethod(fpc.address) }, mods }
  const version = await timed('node_get_version', timings, () => node.getVersion())
  return { account: account.address.toString(), storedAccount: stored, rollupVersion: version, timings }
}

async function connectCrisp(args: Json): Promise<Json> {
  if (!session) throw new Error('connect first')
  const timings: Record<string, number> = {}
  const address = args.crispAztec ?? DEFAULTS.crispAztec
  const { CrispAztec } = await timed('import_crisp_passport_sdk', timings, () => import('@crisp-e3/aztec/passport'))
  crisp = await timed('crisp_connect_register_artifact_get_config', timings, () => CrispAztec.connect(session as any, address))
  return { crispAztec: address, interfold: crisp.interfold, timings }
}

async function readLogs(): Promise<Json> {
  if (!crisp) throw new Error('connectCrisp first')
  const timings: Record<string, number> = {}
  const counts: Record<string, number> = {}
  for (const kind of ['RoundOpened', 'KeyPublished', 'MemberRegistered', 'InputCommitted', 'RoundClosed']) {
    counts[kind] = (await timed(`logs_${kind}`, timings, () => crisp.logs(kind))).length
  }
  return { counts, timings }
}

/** A utility (view) call of the CrispAztec contract, simulated in the PXE. */
async function simulateConfig(): Promise<Json> {
  if (!crisp || !session) throw new Error('connectCrisp first')
  const timings: Record<string, number> = {}
  await timed('pxe_sync', timings, () => (session as any).wallet.pxe.sync())
  const { result } = await timed('simulate_get_config', timings, () => crisp.contract.methods.get_config().simulate({ from: session!.address }))
  return { config: JSON.parse(safeJson(result)), timings }
}

/**
 * A real private transaction: an empty call batch from the account, fee paid by SponsoredFPC. The wallet simulates it, runs
 * the kernel circuits, proves it with ClientIVC (Chonk), sends it to the node and waits for a block.
 */
async function sendEmptyTx(): Promise<Json> {
  if (!session) throw new Error('connect first')
  const timings: Record<string, number> = {}
  stats.simulateMs = []
  stats.witnessMs = []
  stats.chonkMs = []
  for (const k of Object.keys(bbCalls)) delete bbCalls[k]
  const { BatchCall } = session.mods.contracts
  const receipt = await timed('send_total', timings, async () => new BatchCall(session!.wallet, []).send({ from: session!.address, fee: session!.fee }))
  const r = (receipt as any).receipt ?? receipt
  return {
    txHash: r.txHash?.toString(),
    status: r.status,
    executionResult: r.executionResult,
    blockNumber: r.blockNumber,
    transactionFee: r.transactionFee?.toString(),
    timings,
    pxeLogged: { ...stats },
    bbCalls: JSON.parse(JSON.stringify(bbCalls)),
  }
}

async function bbCallStats(): Promise<Json> {
  return { backend: backendMode, bbCalls: JSON.parse(JSON.stringify(bbCalls)), stats }
}

/** Bare Barretenberg start-up and one small call, without Aztec (isolates the bb.js backend cost). */
async function bbSmoke(args: Json): Promise<Json> {
  backendMode = args.backend === 'native' ? 'native' : 'wasm'
  const timings: Record<string, number> = {}
  const api = await timed('barretenberg_new', timings, () => Barretenberg.new({ threads: args.threads }))
  const hash = await timed('blake2s', timings, () => api.blake2s({ data: new Uint8Array([1, 2, 3]) }))
  await api.destroy()
  return { hash: Array.from((hash as any).hash).map((b: any) => b.toString(16).padStart(2, '0')).join(''), timings }
}

const commands: Record<string, (args: Json) => Promise<Json>> = {
  env: environment,
  connect,
  connectCrisp,
  readLogs,
  simulateConfig,
  sendEmptyTx,
  bbCallStats,
  bbSmoke,
}

self.onmessage = async (event: MessageEvent<{ id: number; cmd: string; args?: Json }>) => {
  const { id, cmd, args } = event.data
  const t0 = performance.now()
  try {
    const fn = commands[cmd]
    if (!fn) throw new Error(`unknown command ${cmd}`)
    const result = await fn(args ?? {})
    post({ type: 'result', id, cmd, ok: true, wallMs: Math.round(performance.now() - t0), result })
  } catch (error: any) {
    post({ type: 'result', id, cmd, ok: false, wallMs: Math.round(performance.now() - t0), error: String(error?.stack ?? error) })
  }
}

environment().then((env) => post({ type: 'ready', env }))
