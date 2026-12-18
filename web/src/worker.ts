// SPDX-License-Identifier: LGPL-3.0-only
//
// The Aztec side of the CRISP poll flow, as the poll web app runs it (crisp-signal/app/src/lib/{aztec,vote}.ts): an embedded wallet
// (PXE) with a Schnorr initializerless account, sponsored fees (SponsoredFPC, or the CrispFpc), the `CrispAztec` contract, the staging pass and the
// `register` / `cast` transactions. It runs in a Web Worker: the CRISP SDK compiles WebAssembly synchronously, which a WebView refuses
// on the main thread, and the PXE runs long synchronous circuit code. Every Barretenberg call goes to the host (native-bb.ts).
//
// The page (page.ts) forwards `{ id, cmd, args }` here and the answers back to the Flutter host.
import type { AztecSession, CastArguments, InputAttestation } from '@crisp-e3/aztec'
import type { FeeSetup, HeldTicket, TicketRequest } from './fee'
import type { DeployedCrispAztec } from './register'
import { bytesToHex, hexToBytes, keccak256, recoverAddress, type Address, type Hex } from 'viem'
import { sign } from 'viem/accounts'
import { bbCalls, onBbCall } from './native-bb'
import { perfMark, perfSince, recordRetry, recordRpc, recordSync, startLagSampler } from './perf'
import { deadlineFetch } from './deadline-fetch'
import { refusedByNode, trackingFetch } from './node-answer'
import { stageRequest, stageWithRefusals } from './staging-retry'
import { describeThrown, mark, recentSteps } from './trace'

// The command arguments come from the Dart host over JSON; the host builds them, so the worker reads them untyped.
// Aztec modules are imported dynamically on purpose: each is a separate chunk that loads when a command first needs it.
type Json = Record<string, any>

// ---------------------------------------------------------------------------------------------------------------
// Messages to the page
// ---------------------------------------------------------------------------------------------------------------

const post = (message: Json) => self.postMessage(JSON.parse(JSON.stringify(message, (_k, v) => (typeof v === 'bigint' ? v.toString() : v))))
const progress = (phase: string, detail?: string) => post({ type: 'progress', phase, detail })

const nativeConsole = { log: console.log, info: console.info, warn: console.warn, error: console.error, debug: console.debug }
const safeJson = (v: unknown) => {
  try {
    return JSON.stringify(v, (_k, x) => (typeof x === 'bigint' ? x.toString() : x))
  } catch {
    return String(v)
  }
}
/** Aztec's own timings, the only place the PXE reports them. */
const pxeTimings = { simulateMs: [] as number[], witnessMs: [] as number[], chonkMs: [] as number[] }
const onLog = (level: keyof typeof nativeConsole, args: unknown[]) => {
  const text = args.map((a) => (typeof a === 'string' ? a : a instanceof Error ? `${a.name}: ${a.message}` : safeJson(a))).join(' ')
  let m = /Simulation completed for \S+ in ([\d.]+)ms/.exec(text)
  if (m) pxeTimings.simulateMs.push(Number(m[1]))
  m = /Private kernel witness generation took ([\d.]+)ms/.exec(text)
  if (m) pxeTimings.witnessMs.push(Number(m[1]))
  m = /"eventName":"client-ivc-proof-generation","duration":([\d.]+)/.exec(text)
  if (m) pxeTimings.chonkMs.push(Number(m[1]))
  post({ type: 'log', level, text: text.slice(0, 600) })
}
async function timed<T>(name: string, timings: Record<string, number>, fn: () => Promise<T>): Promise<T> {
  const t0 = performance.now()
  try {
    return await fn()
  } finally {
    timings[name] = Math.round(performance.now() - t0)
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Reads of the public logs (no wallet)
// ---------------------------------------------------------------------------------------------------------------

/**
 * `feeFpc` (the `CrispFpc` that pays, unset where the SponsoredFPC pays) and `feeTicketUrl` (the CRISP server's `/voting/remote-input/fee-ticket`) are the
 * network's fee settings: see `fee.ts`. A mainnet host always passes both; a testnet host passes both only when it has a CrispFpc, else neither and the SponsoredFPC pays.
 */
type Config = { nodeUrl: string; aztecContract: Hex; interfold: Address; feeFpc?: string; feeTicketUrl?: string }
let config: Config | undefined
let nodePromise: Promise<any> | undefined

/** Every call to the Aztec node by method, with its wall time, attributed to the phase of the command (perf.ts). */
function timeNodeCalls<T extends object>(node: T): T {
  return new Proxy(node, {
    get(target, property, receiver) {
      const value = Reflect.get(target, property, receiver)
      if (typeof value !== 'function' || typeof property !== 'string') return value
      return (...args: unknown[]) => {
        const started = performance.now()
        const result = value.apply(target, args)
        if (result && typeof (result as Promise<unknown>).then === 'function') {
          const done = () => recordRpc(property, performance.now() - started)
          ;(result as Promise<unknown>).then(done, done)
        }
        return result
      }
    },
  })
}

/**
 * The node client's own transport retries a failed request after 1, 2 and 3 s, silently, so a phone whose requests fail shows only slow
 * calls. This one retries sooner (0.5, 1, 2 s) and counts each retry (and its first error) in the command's perf table.
 */
async function nodeFetch(host: string, body: unknown, extraHeaders: Record<string, string> = {}, noRetry?: boolean) {
  const [{ defaultFetch }, { NoRetryError }] = await Promise.all([import('@aztec-labs/foundation/json-rpc/client'), import('@aztec-labs/foundation/retry')])
  const delays = [500, 1000, 2000]
  for (let attempt = 0; ; attempt++) {
    try {
      return await defaultFetch(host, body, extraHeaders, noRetry ?? false)
    } catch (error) {
      if (error instanceof NoRetryError || attempt >= delays.length) throw error
      recordRetry(error instanceof Error ? error.message : String(error))
      await new Promise((resolve) => setTimeout(resolve, delays[attempt]))
    }
  }
}

/** A contract instance of an address never changes during a session (the PXE asks the node again for the same few contracts). */
const instances = new Map<string, Promise<unknown>>()
const cachedInstances = <T extends object>(node: T): T => {
  const getContract = (node as any).getContract.bind(node)
  const cached = (address: { toString(): string }, ...rest: unknown[]) => {
    const key = `${address}|${rest.map(String).join(',')}`
    let pending = instances.get(key)
    if (!pending) {
      pending = getContract(address, ...rest).then(
        (instance: unknown) => {
          if (instance === undefined) instances.delete(key)
          return instance
        },
        (error: unknown) => {
          instances.delete(key)
          throw error
        },
      )
      instances.set(key, pending!)
    }
    return pending
  }
  return new Proxy(node, { get: (target, property, receiver) => (property === 'getContract' ? cached : Reflect.get(target, property, receiver)) })
}

// ---------------------------------------------------------------------------------------------------------------
// The proven transaction is handed to the host before it is sent
// ---------------------------------------------------------------------------------------------------------------

/**
 * A transaction of a vote, a mask or a registration takes minutes to prove, and the app can be stopped at any time. So between "proven" and
 * "sent" the worker gives the host the transaction (with its hash and include-by time) and waits for the host's `ack` once it has written it
 * down. A restart then knows the hash before the node could have seen the transaction: it never sends a second one for the same action, and it
 * can send the proven one again if the node did not get it (`resumeTx`).
 */
let txCheckpoint = false
const acks = new Map<number, { resolve: () => void; reject: (error: Error) => void; what: string }>()
let nextCheckpoint = 1
let checkpointsDone = 0
// A phone the system froze for a while answers late; the saving is in the same process as this worker, so the wait is long.
const ACK_TIMEOUT_MS = 10 * 60_000

const base64Of = (bytes: Uint8Array): string => {
  let text = ''
  for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(text)
}
const bytesOf = (base64: string): Uint8Array => Uint8Array.from(atob(base64), (c) => c.charCodeAt(0))

async function checkpointTx(tx: any): Promise<void> {
  const id = nextCheckpoint++
  const hash = tx.getTxHash().toString()
  const acked = new Promise<void>((resolve, reject) => {
    acks.set(id, { resolve, reject, what: 'proven transaction' })
    setTimeout(() => {
      if (acks.delete(id)) reject(new Error('The app did not confirm that it saved the proven transaction, so it was not sent'))
    }, ACK_TIMEOUT_MS)
  })
  mark('checkpoint: the proven transaction goes to the host')
  post({ type: 'txProven', id, actionId: txAction, txHash: hash, expirationTimestamp: String(tx.data.expirationTimestamp), tx: base64Of(tx.toBuffer()) })
  await acked
  checkpointsDone++
  mark('checkpoint: the host saved the transaction')
}

/**
 * Transaction commands (a registration, a vote, a mask, the diagnostic transaction) run one at a time: the checkpoint flag and the send mode
 * are the worker's, not the command's, so two at once would save one's transaction into the other's record. A second one waits its turn, in
 * order, and says so (`progress` phase `waiting`), instead of failing. [acquireTx] resolves when it is this command's turn and returns what
 * ends it; a command calls that in a `finally`, so every outcome (done, failed, thrown) frees the next. (`ack` is not a transaction command.)
 */
let txTail: Promise<void> = Promise.resolve()
let txWaiting = 0
let txHolder = ''
/** The action the command that holds the lock works for (its `actionId` argument): its checkpoints carry it, so the host saves them for it. */
let txAction: string | undefined

async function acquireTx(who: string, actionId?: string): Promise<() => void> {
  const before = txTail
  let release!: () => void
  txTail = new Promise<void>((resolve) => (release = resolve))
  if (txHolder || txWaiting > 0) {
    txWaiting++
    mark(`${who}: waiting for ${txHolder || 'an earlier transaction'} to be sent`)
    progress('waiting', `Waiting for ${txHolder || 'an earlier transaction'} to be sent`)
    await before
    txWaiting--
  }
  txHolder = who
  txAction = actionId
  txCheckpoint = true
  mark(`${who}: its turn, the transaction lock is held`)
  let released = false
  return () => {
    if (released) return
    released = true
    txCheckpoint = false
    txAction = undefined
    txHolder = ''
    mark(`${who}: the transaction lock is released`)
    release()
  }
}

/**
 * A ticket the CRISP server just issued, with the keys of the account it is for, goes to the host to be saved with the action BEFORE the
 * transaction is built: the server hands a credential one ticket at a time, so a restart (or a failed attempt) must reuse this one, with
 * this account, instead of asking again and being told "still valid". The host's `ack` says it is written; its `nack` stops the transaction.
 */
async function checkpointTicket(ticket: unknown, account: AccountKeys): Promise<void> {
  if (!txCheckpoint) return
  const id = nextCheckpoint++
  const acked = new Promise<void>((resolve, reject) => {
    acks.set(id, { resolve, reject, what: 'fee ticket' })
    setTimeout(() => {
      if (acks.delete(id)) reject(new Error('The app did not confirm that it saved the fee ticket, so the transaction was not built'))
    }, ACK_TIMEOUT_MS)
  })
  post({ type: 'ticketIssued', id, actionId: txAction, ticket, account })
  await acked
}

/** The host saved what a `txProven`: the transaction may be sent. */
async function ack(args: Json): Promise<Json> {
  const waiting = acks.get(args.id)
  acks.delete(args.id)
  waiting?.resolve()
  return { ok: true }
}

/** The host did not save what a `txProven` or `ticketIssued` message carried (it belongs to no action the host holds): nothing is sent or built. */
async function nack(args: Json): Promise<Json> {
  const waiting = acks.get(args.id)
  acks.delete(args.id)
  waiting?.reject(
    new Error(
      waiting.what === 'fee ticket'
        ? 'The app did not save the fee ticket (it belongs to no action it holds), so the transaction was not built'
        : 'The app did not save the proven transaction (it belongs to no action it holds), so it was not sent',
    ),
  )
  return { ok: true }
}

/** The node client with a `sendTx` that first checkpoints the transaction (while [txCheckpoint] is on). */
const checkpointSends = <T extends object>(node: T): T =>
  new Proxy(node, {
    get(target, property, receiver) {
      const value = Reflect.get(target, property, receiver)
      if (property !== 'sendTx' || typeof value !== 'function') return value
      return async (tx: unknown, ...rest: unknown[]) => {
        if (txCheckpoint) await checkpointTx(tx)
        return value.call(target, tx, ...rest)
      }
    },
  })

const getNode = () =>
  (nodePromise ??= import('@aztec-labs/aztec.js/node').then(({ createAztecNodeClient }) =>
    checkpointSends(timeNodeCalls(cachedInstances(createAztecNodeClient(config!.nodeUrl, { fetch: nodeFetch as never })))),
  ))

async function init(args: Json): Promise<Json> {
  config = {
    nodeUrl: args.nodeUrl,
    aztecContract: args.aztecContract,
    interfold: args.interfold,
    feeFpc: args.feeFpc || undefined,
    feeTicketUrl: args.feeTicketUrl || undefined,
  }
  nodePromise = undefined
  instances.clear()
  return { ok: true }
}

/** What Aztec's public logs say about one round: the same reads as `loadRound` of the poll app. */
async function roundLogs(args: Json): Promise<Json> {
  if (!config) throw new Error('init first')
  const e3Id = BigInt(args.e3Id)
  const [{ readLogs, censusFromLogs }, node, { AztecAddress }] = await Promise.all([
    import('@crisp-e3/aztec'),
    getNode(),
    import('@aztec-labs/aztec.js/addresses'),
  ])
  const contract = AztecAddress.fromStringUnsafe(config.aztecContract)
  const [opened, keyPublished, registered, inputs, closed] = await Promise.all([
    readLogs(node, contract, 'RoundOpened', config.interfold, { e3Id }),
    readLogs(node, contract, 'KeyPublished', config.interfold, { e3Id }),
    readLogs(node, contract, 'MemberRegistered', config.interfold, { e3Id }),
    readLogs(node, contract, 'InputCommitted', config.interfold, { e3Id }),
    readLogs(node, contract, 'RoundClosed', config.interfold, { e3Id }),
  ])
  const members = [...registered].sort((a, b) => a.censusIndex - b.censusIndex)
  const committed = [...inputs].sort((a, b) => a.index - b.index)
  const census = censusFromLogs(members)
  return {
    opened: opened.length > 0,
    keyPublished: keyPublished.length > 0,
    committeeKey: keyPublished[0]?.committeePublicKey,
    closed: closed.length > 0,
    members: members.map((log) => log.slot),
    inputs: committed.length,
    census: { root: census.root, leaves: census.leaves },
    txs: {
      opened: opened[0]?.origin.txHash,
      keyPublished: keyPublished[0]?.origin.txHash,
      closed: closed[0]?.origin.txHash,
      members: members.map((log) => log.origin.txHash),
      inputs: committed.map((log) => log.origin.txHash),
    },
  }
}

// ---------------------------------------------------------------------------------------------------------------
// The Aztec session (mirrors crisp-signal/app/src/lib/aztec.ts `createSession`)
// ---------------------------------------------------------------------------------------------------------------

/**
 * How long the persistent PXE store may take to open before the engine falls back to memory. A store a crashed WebView still holds never
 * opens, and the fallback only costs a fresh sync (the account's keys are the host's), so a stuck open is not worth a long wait.
 */
const STORE_OPEN_TIMEOUT_MS = 15_000

/**
 * The PXE serialises its work in an operation queue whose error handler reads `error.name`: a dependency that rejects with `null` (or any
 * other non-`Error`) crashes that handler with "null is not an object (evaluating 'e.name')" and the real failure is lost. This wraps the
 * queue's three entry points (the sync with the node, the anchor block read and the operation itself) so such a rejection becomes an
 * `Error` that names the stage, the value and what the PXE was doing. Errors pass through untouched.
 */
function nameNonErrorRejections(wallet: any) {
  const queue = wallet?.pxe?.operationQueue
  if (!queue?.runSynced || !queue.synchronizer?.sync || !queue.anchorBlockStore?.getBlockHeader) {
    console.warn('the PXE operation queue has another shape; non-Error rejections are not named')
    return
  }
  const asError = (value: unknown, stage: string, context?: () => string[]) => {
    if (value instanceof Error) return value
    let doing = ''
    try {
      doing = context?.().join(' | ') ?? ''
    } catch {
      doing = ''
    }
    return new Error(`The PXE ${stage} rejected with ${describeThrown(value)}${doing ? ` (${doing.slice(0, 300)})` : ''}`)
  }
  const wrap = (owner: any, method: string, stage: string) => {
    const original = owner[method].bind(owner)
    owner[method] = async (...args: unknown[]) => {
      mark(`pxe ${stage}`)
      const started = performance.now()
      try {
        return await original(...args)
      } catch (error) {
        throw asError(error, stage)
      } finally {
        recordSync(stage === 'sync with the node' ? 'sync' : 'anchor', performance.now() - started)
      }
    }
  }
  wrap(queue.synchronizer, 'sync', 'sync with the node')
  wrap(queue.anchorBlockStore, 'getBlockHeader', 'anchor block read')
  const runSynced = queue.runSynced.bind(queue)
  queue.runSynced = (fn: (...args: unknown[]) => Promise<unknown>, options?: { errorContext?: () => string[] }) =>
    runSynced(async (...args: unknown[]) => {
      try {
        return await fn(...args)
      } catch (error) {
        throw asError(error, 'operation', options?.errorContext)
      }
    }, options)
}

/**
 * How the next transaction waits. `EmbeddedWallet.sendTx` first simulates the whole transaction (the private execution once more, and the
 * public part on the node) only to estimate gas and to collect authwit requests, then proves it, which runs the private execution again. A
 * phone pays for both. `BaseWallet.sendTx` (the wallet's parent class) is the same send without that simulation: it declares the network's
 * per-tx gas limit, which is what the wallet does when no limits are given, and the fee is charged for the gas used, not the limit. Our
 * transactions need no authwit (the account signs its own call). The only thing lost is an early error for a call that reverts in its public
 * part, which the receipt now reports.
 */
const sendMode = { wait: 'included' as 'included' | 'accepted', preSimulate: false }

function sendWithoutPreSimulation(wallet: any, wallets: any, contracts: any, stdlibTx: any) {
  const base = Object.getPrototypeOf(wallets.EmbeddedWallet.prototype)?.sendTx
  if (typeof base !== 'function' || typeof wallet.pxe?.sync !== 'function') {
    console.warn('the wallet has another shape; transactions keep its pre-simulation')
    return
  }
  const withPreSimulation = wallet.sendTx.bind(wallet)
  wallet.sendTx = async (payload: unknown, opts: Json) => {
    // `emptyTransaction` can turn the pre-simulation back on, to measure what it costs.
    if (sendMode.preSimulate) return withPreSimulation(payload, opts)
    mark('send: sync with the node')
    await wallet.pxe.sync()
    mark('send: prove and send')
    const accepted = sendMode.wait === 'accepted'
    const sent = await base.call(wallet, payload, {
      ...opts,
      wait: accepted ? contracts.NO_WAIT : { waitForStatus: stdlibTx.TxStatus.PROPOSED },
    })
    // The callers read `receipt.txHash`; a transaction that was not waited for has the hash only.
    return accepted ? { ...sent, receipt: { txHash: sent.txHash, blockNumber: undefined } } : sent
  }
}

/** The part of `connect` that is running, shown by the host ("Starting the Aztec engine"). */
const connectStep = (label: string) => progress('connect', label)

type Session = {
  node: any
  wallet: any
  /** The account that READS (simulates views). It never sends a sponsored transaction: those use a fresh account each (`transactionClient`). */
  address: any
  fee: AztecSession['fee']
  feeSetup: FeeSetup
  feeMod: typeof import('./fee')
  rollupVersion: number
  l1ChainId: number
  stop: () => Promise<void>
}
let session: Session | undefined
let client: DeployedCrispAztec | undefined

/** The connect in flight: one PXE owns the persistent store, so a second `connect` waits for the first instead of opening another. */
let connecting: Promise<Json> | undefined

function connect(args: Json): Promise<Json> {
  if (!config) throw new Error('init first')
  if (session && client) return Promise.resolve({ address: session.address.toString(), cached: true })
  connecting ??= openSession(args).finally(() => (connecting = undefined))
  return connecting
}

async function openSession(args: Json): Promise<Json> {
  const timings: Record<string, number> = {}
  connectStep('Starting the Aztec engine')
  const mods = await timed('import_modules', timings, async () => {
    // Everything a later command imports is loaded here, once: the page's server can be gone when the app returns from the background, and a
    // chunk that was not loaded yet then fails to import ("Importing a module script failed.").
    const [contracts, bn254, wallets, kv, passport, , , , stdlibTx, feeMod] = await Promise.all([
      import('@aztec-labs/aztec.js/contracts'),
      import('@aztec-labs/foundation/curves/bn254'),
      import('@aztec-labs/wallets/embedded'),
      import('@aztec-labs/kv-store/sqlite-opfs'),
      import('@crisp-e3/aztec/passport'),
      import('@crisp-e3/aztec'),
      import('@crisp-e3/sdk'),
      import('./register'),
      import('@aztec-labs/stdlib/tx'),
      import('./fee'),
    ] as const)
    return { contracts, bn254, wallets, kv, passport, stdlibTx, feeMod }
  })
  const { Fq, Fr } = mods.bn254
  const node = await getNode()
  // A first start makes the READER account's keys (it simulates views and sends nothing); the host keeps them in the OS keystore and passes
  // them back from then on. Sponsored transactions are sent from fresh accounts of their own (`newAccount`, `transactionClient`).
  const generated = args.account ? undefined : { secret: Fr.random().toString(), salt: Fr.random().toString(), signingKey: Fq.random().toString() }
  const keys: { secret: string; salt: string; signingKey: string } = args.account ?? generated!

  // The PXE keeps its notes and synced state in the WebView's OPFS, so a restart of the app starts from where it stopped. A WebView
  // without OPFS gets an in-memory store: slower to start, otherwise the same.
  let persistent = true
  connectStep('Opening the wallet store')
  const wallet = await timed('wallet_create_pxe', timings, async () => {
    const memory = async () =>
      mods.wallets.EmbeddedWallet.create(node, { ephemeral: true, pxe: { proverEnabled: true, store: await mods.kv.openTmpStore(true) } })
    try {
      // A store another WebView process still holds (after an app crash) never opens: give up after a while instead of waiting forever.
      return await Promise.race([
        mods.wallets.EmbeddedWallet.create(node, { pxe: { proverEnabled: true } }),
        new Promise<never>((_, reject) => setTimeout(() => reject(new Error('the persistent store did not open in time')), STORE_OPEN_TIMEOUT_MS)),
      ])
    } catch (error) {
      console.warn(`persistent PXE store unavailable (${error}); using memory`)
      persistent = false
      connectStep('The wallet store did not open; using a temporary one')
      return await memory()
    }
  })
  nameNonErrorRejections(wallet)
  sendWithoutPreSimulation(wallet, mods.wallets, mods.contracts, mods.stdlibTx)
  try {
    connectStep('Creating your Aztec account')
    const account = await timed('create_account', timings, () =>
      wallet.createSchnorrInitializerlessAccount(Fr.fromHexString(keys.secret), Fr.fromHexString(keys.salt), Fq.fromHexString(keys.signingKey)),
    )
    const feeSetup = await timed('register_fee_payer', timings, () =>
      mods.feeMod.connectFee(wallet, node, account.address, { fpc: config!.feeFpc, ticketUrl: config!.feeTicketUrl }),
    )
    session = {
      node,
      wallet,
      address: account.address,
      fee: mods.feeMod.sessionFee(feeSetup),
      feeSetup,
      feeMod: mods.feeMod,
      rollupVersion: await node.getVersion(),
      l1ChainId: await node.getChainId(),
      stop: () => wallet.stop(),
    }
    connectStep('Connecting to the poll contract')
    client = await timed('crisp_connect', timings, async () => (await import('./register')).connectCrispAztec(session as never, config!.aztecContract))
  } catch (error) {
    session = undefined
    client = undefined
    await wallet.stop()
    throw error
  }
  return { address: session.address.toString(), persistent, timings, generatedAccount: generated }
}

/**
 * Whether a poll's nationality rule is what it says. The contract verifies proofs against a ZKPassport commitment to the country list,
 * which Ethereum cannot recompute: a creator could name a list and commit to another. So the app recomputes the commitment and refuses a
 * poll that does not match (`checkRules` of the poll app).
 */
async function checkRules(args: Json): Promise<Json> {
  const { nationalityMode, countries, nationalityCommitment } = args as { nationalityMode: number; countries: string[]; nationalityCommitment: string }
  if (nationalityMode === 0) {
    return BigInt(nationalityCommitment) === 0n ? { ok: true } : { ok: false, reason: 'The poll carries a nationality commitment it does not use.' }
  }
  const passport = await import('@crisp-e3/aztec/passport')
  const expected = await passport.nationalityCommitment(nationalityMode as 1 | 2, countries)
  return expected === BigInt(nationalityCommitment)
    ? { ok: true }
    : { ok: false, reason: "The poll's nationality commitment does not match its country list, so ZKPassport proofs for this list cannot be registered." }
}

const requireClient = () => {
  if (!client || !session) throw new Error('connect first')
  return { client, session }
}

/** The ZKPassport circuits release and the validity window the contract verifies registrations against. */
async function zkpassportRequirements(): Promise<Json> {
  const { client } = requireClient()
  const { result } = await client.contract.methods.get_config().simulate({ from: client.session.address })
  const cfg = result as { zkpassport_version: bigint | { toBigInt(): bigint }; zkpassport_validity_period: bigint }
  const packed = typeof cfg.zkpassport_version === 'bigint' ? cfg.zkpassport_version : cfg.zkpassport_version.toBigInt()
  const part = (shift: bigint) => (packed >> shift) & 0xffffn
  return { circuitsVersion: `${part(240n)}.${part(224n)}.${part(208n)}`, validitySeconds: Number(cfg.zkpassport_validity_period) }
}

/**
 * The hashes of the two base circuits' verification keys the contract was deployed with, one pair per BFV preset (`Config.{encryption,crisp}_vk_hash`):
 * `cast` accepts only proofs of circuits that hash to them. The app compares them with the proofs it just made, before it stages anything.
 */
async function baseVkHashes(): Promise<Json> {
  const { client } = requireClient()
  const { result } = await client.contract.methods.get_config().simulate({ from: client.session.address })
  const cfg = result as { encryption_vk_hash: bigint | { toBigInt(): bigint }; crisp_vk_hash: bigint | { toBigInt(): bigint } }
  const hex = (value: bigint | { toBigInt(): bigint }) => `0x${(typeof value === 'bigint' ? value : value.toBigInt()).toString(16).padStart(64, '0')}`
  return { encryption: hex(cfg.encryption_vk_hash), crisp: hex(cfg.crisp_vk_hash) }
}

/** The round parameters the contract stored from the ROUND message, plus whether `slot` is registered. */
async function roundOnChain(args: Json): Promise<Json> {
  const { client } = requireClient()
  const e3Id = BigInt(args.e3Id)
  const round = await client.getRound(e3Id)
  const slotRegistered = args.slot ? await client.isSlotRegistered(e3Id, args.slot) : undefined
  return { round, slotRegistered }
}

/** The keys of an account: its address is what a registration's ZKPassport proof is bound to. */
type AccountKeys = { secret: string; salt: string; signingKey: string }

const openAccount = async (session: Session, keys: AccountKeys) => {
  const { Fq, Fr } = await import('@aztec-labs/foundation/curves/bn254')
  return session.wallet.createSchnorrInitializerlessAccount(Fr.fromHexString(keys.secret), Fr.fromHexString(keys.salt), Fq.fromHexString(keys.signingKey))
}

/**
 * A fresh throwaway account for ONE sponsored transaction (initializerless: nothing is deployed and nothing is paid). The host asks for it
 * before a registration's ZKPassport proof (the proof is bound to its address) and keeps its keys with the saved proof until the registration
 * is done, because the phone may be restarted in between. A cast makes its own inside [transactionClient]. Never the reader account.
 */
async function newAccount(): Promise<Json> {
  const { session } = requireClient()
  const { Fq, Fr } = await import('@aztec-labs/foundation/curves/bn254')
  const keys: AccountKeys = { secret: Fr.random().toString(), salt: Fr.random().toString(), signingKey: Fq.random().toString() }
  const account = await openAccount(session, keys)
  return { address: account.address.toString(), keys }
}

/**
 * The poll contract as ONE sponsored transaction sends it: from `keys`' account, and `pay`, which gets the transaction's ticket (for the
 * request and that account only) and arms the client with it. Call `pay` once, when the credential exists and BEFORE the transaction is
 * built: the ticket fixes the gas limits the transaction declares, and the same ticket pays its simulation and its send.
 *
 * `held` is the ticket the host kept for this action: while it lives it is reused (the server answers "still valid" to a second request),
 * and a ticket asked for here goes to the host to be kept (`checkpointTicket`) before anything is built. The ticket never comes from, or
 * links to, the reader account or an earlier transaction.
 */
async function transactionClient(keys: AccountKeys, held: HeldTicket): Promise<{ client: DeployedCrispAztec; pay: (request: TicketRequest) => Promise<void> }> {
  const { client, session } = requireClient()
  const account = await openAccount(session, keys)
  // The client keeps this session object: `pay` sets its `fee` before anything is sent (until then it is the setup's guard).
  const sender = { ...session, address: account.address, fee: session.feeMod.sessionFee(session.feeSetup) }
  return {
    client: client.withSession(sender as never),
    pay: async (request) => {
      const before = held.ticket
      sender.fee = await session.feeMod.feeForTransaction(session.feeSetup, account.address, request, held)
      if (held.ticket && held.ticket !== before) await checkpointTicket(held.ticket, keys)
    },
  }
}

const randomKeys = async (): Promise<AccountKeys> => {
  const { Fq, Fr } = await import('@aztec-labs/foundation/curves/bn254')
  return { secret: Fr.random().toString(), salt: Fr.random().toString(), signingKey: Fq.random().toString() }
}

async function register(args: Json): Promise<Json> {
  requireClient()
  if (!args.account) throw new Error('A registration is sent from the account its proof is bound to: pass its keys (`newAccount`).')
  const timings: Record<string, number> = {}
  progress('preparing', 'Preparing the registration')
  const release = await acquireTx('your registration', args.actionId)
  try {
    const held: HeldTicket = { ticket: args.ticket }
    const { client: sender, pay } = await transactionClient(args.account as AccountKeys, held)
    const sent = await timed('register_total', timings, () =>
      sender.register({ e3Id: BigInt(args.e3Id), slot: args.slot, proof: args.proof, onCapsule: (proof) => pay({ kind: 'register', e3Id: BigInt(args.e3Id), proof }) }),
    )
    return { ...sent, timings, pxe: { ...pxeTimings }, bbCalls: JSON.parse(JSON.stringify(bbCalls)) }
  } finally {
    release()
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Casting
// ---------------------------------------------------------------------------------------------------------------

/** The entry that holds `slot` (the end of its chain of committed inputs), from Aztec's public logs; a new input names it as its parent. */
async function slotHead(args: Json): Promise<Json> {
  const { client } = requireClient()
  const { slotHeadIndex } = await import('@crisp-e3/sdk')
  const slot = args.slot as Address
  const logs = (await client.logs('InputCommitted', { e3Id: BigInt(args.e3Id) })).filter((log) => log.slot.toLowerCase() === slot.toLowerCase())
  const index = await slotHeadIndex(
    logs.map((log) => ({ index: log.index, slot: log.slot, parentIndexPlusOne: log.parentIndexPlusOne })),
    slot,
    () => true,
  )
  // `contains`: whether the input with this ciphertext is in the slot's chain at all (it is the head, or something was added after it).
  const wanted = (args.encryptedVoteHash as string | undefined)?.toLowerCase()
  const contains = wanted === undefined ? undefined : logs.some((log) => log.encryptedVoteHash.toLowerCase() === wanted)
  // The slot's latest committed input (index + 1), usable or not: the guard `CrispAztec.cast` (0.31) carries, which reverts when it is not current.
  const lastSeenPlusOne = logs.reduce((latest, log) => Math.max(latest, log.index + 1), 0)
  if (index === undefined) return { head: null, contains, lastSeenPlusOne }
  const entry = logs.find((log) => log.index === index)!
  return { head: { index, encryptedVoteHash: entry.encryptedVoteHash }, contains, lastSeenPlusOne }
}

/** A 64-byte `r ‖ s` signature carries no recovery id, so try both parities. */
async function isSignedBy(digest: Hex, compact: Hex, signer: Address): Promise<boolean> {
  if (hexToBytes(compact).length !== 64) throw new Error('The attestation signature must be 64 bytes (r ‖ s)')
  for (const v of ['1b', '1c']) {
    const recovered = await recoverAddress({ hash: digest, signature: `${compact}${v}` as Hex })
    if (recovered.toLowerCase() === signer.toLowerCase()) return true
  }
  return false
}

/** How long the CRISP server has to answer a staging request completely (headers and body) before it is asked once more. */
const STAGING_DEADLINE_MS = 60_000

/**
 * The staging pass (an anonymous, rate-limited ticket proving the sender holds a registered slot key) and the server's availability
 * attestation for the ciphertext, checked the way `buildCast` of `@crisp-e3/aztec` checks it.
 */
async function stage(args: Json): Promise<Json> {
  mark('stage: load the staging code')
  const { availabilityDigest, buildStagingPass, destroyStagingPassProver, inputId, stageInput } = await import('@crisp-e3/aztec')
  const e3Id = BigInt(args.e3Id)
  const program = args.program as Address
  const l1ChainId = args.l1ChainId as number
  const ciphertext = hexToBytes(args.ciphertext as Hex)
  const staged = { e3Id, slot: args.slot as Address, ciphertext, ciphertextCommitment: args.ciphertextCommitment as Hex, parentIndexPlusOne: args.parentIndexPlusOne as number }
  const census = { leaves: (args.census.leaves as string[]).map((leaf) => BigInt(leaf)), root: BigInt(args.census.root) }
  const timings: Record<string, number> = {}
  for (const key of Object.keys(bbCalls)) delete bbCalls[key]

  // The census the pass proves membership of. A refusal for a superseded root replaces it with the newest, never with a smaller one: the
  // census the host read (the one a mask target was picked from) is the least a pass may name.
  let passCensus = census
  const prove = async () => {
    mark('stage: prove the staging pass')
    progress('pass', 'Proving you hold a registered slot, without saying which')
    try {
      return await timed('staging_pass', timings, () =>
        buildStagingPass({
          signer: (hash) => sign({ hash, privateKey: args.slotKey as Hex, to: 'hex' }),
          census: passCensus as never,
          credits: BigInt(args.credits),
          request: { l1ChainId, program, ...staged },
          maxRequests: args.maxRequests,
          counter: args.counter,
        }),
      )
    } finally {
      await destroyStagingPassProver()
    }
  }

  // A deadline on the whole answer (headers and body), and one retry of the same request when none came: a request that timed out may have
  // been accepted, and the retry then gets "already used" for the same pass, which the host takes as a spent pass (it takes the next counter).
  // The server's other refusals are answered here (`stageWithRefusals`): a superseded census root re-proves the pass with the same counter,
  // a rate limit waits and sends the same pass again.
  const stagingFetch = deadlineFetch(STAGING_DEADLINE_MS)
  /** The tag of the pass the server accepted: the credential of this ballot's fee ticket. */
  let stagingTag: string | undefined
  const attestation: InputAttestation = await timed('stage_input', timings, () =>
    stageWithRefusals({
      prove,
      stage: async (stagingPass, windowOpen) => {
        mark('stage: send the ciphertext to the CRISP server')
        progress('staging', 'Staging the encrypted ballot with the CRISP server')
        const attested = await stageRequest(
          () => stageInput(args.serverUrl, { ...staged, stagingPass }, stagingFetch),
          (error) => mark(`stage: the server gave no complete answer (${error.message}); asking once more with the same pass`),
          windowOpen,
        )
        // `census_root, round_id, request_digest_hi, request_digest_lo, max_requests, tag`; set only for a pass the server accepted.
        stagingTag = stagingPass.publicInputs[5]
        return attested
      },
      refresh: async () => {
        mark('stage: the census root was superseded; reading the newest census')
        progress('pass', 'A voter registered meanwhile: proving the staging pass again against the newest census')
        const { client } = requireClient()
        const newest = await client.getCensus(e3Id)
        if (newest.leaves.length < passCensus.leaves.length) throw new Error('The census read from Aztec is older than the one already used; try again.')
        passCensus = { leaves: newest.leaves, root: newest.root }
      },
      onWait: (reason) =>
        progress('staging', reason === 'registrations' ? 'Waiting for the server to see the latest registrations…' : 'The server is busy; sending the staging pass again shortly…'),
    }),
  )

  // Each part after the server's answer is timed on its own: a phone showed 30 s here while the server answered in under a second.
  mark('stage: check the attestation')
  const checking = performance.now()
  const encryptedVoteHash = keccak256(bytesToHex(ciphertext))
  const id = inputId({ program, e3Id, encryptedVoteHash, commitment: staged.ciphertextCommitment, slot: staged.slot, parentIndexPlusOne: staged.parentIndexPlusOne })
  if (attestation.inputId !== id || attestation.encryptedVoteHash !== encryptedVoteHash) throw new Error('The server attested a different input than the one built')
  const attested = availabilityDigest({ l1ChainId, program, e3Id, inputId: id, expiresAt: attestation.expiresAt })
  if (!(await isSignedBy(attested, attestation.signature, args.availabilitySigner))) throw new Error('The attestation is not signed by the availability signer')
  timings['attestation_check'] = Math.round(performance.now() - checking)
  // `bbCalls` says whether the staging pass proof ran on the native prover (calls to `/__bbapi`) or somewhere else.
  // The tag of the pass the server accepted is the credential of this ballot's fee ticket (`cast`); the host keeps it with the attestation.
  if (!stagingTag) throw new Error('The staging pass carries no tag')
  return { attestation: { ...attestation, stagingTag }, timings, bbCalls: JSON.parse(JSON.stringify(bbCalls)) }
}

const toBigints = (fields: string[]): bigint[] => fields.map((field) => BigInt(field))

/** `cast`: the two base proofs made on the phone, the attestation from `stage`, and a ClientIVC proof of the Aztec transaction. */
async function cast(args: Json): Promise<Json> {
  const { session } = requireClient()
  const timings: Record<string, number> = {}
  const attestation = args.attestation as InputAttestation
  const castArguments: CastArguments = {
    e3Id: BigInt(args.e3Id),
    encryptionVk: toBigints(args.encryptionVk),
    encryptionProof: toBigints(args.encryptionProof),
    encryptionPublicInputs: toBigints(args.encryptionPublicInputs),
    crispVk: toBigints(args.crispVk),
    crispProof: toBigints(args.crispProof),
    slot: args.slot,
    ctCommitment: args.ctCommitment,
    encryptedVoteHash: args.encryptedVoteHash,
    parentIndexPlusOne: args.parentIndexPlusOne,
    lastSeenPlusOne: args.lastSeenPlusOne,
    prevCommitment: BigInt(args.prevCommitment),
    censusRoot: BigInt(args.censusRoot),
    expiresAt: BigInt(attestation.expiresAt),
    signature: attestation.signature,
    encryptedVote: hexToBytes(args.encryptedVote),
    attestation: { ...attestation, expiresAt: BigInt(attestation.expiresAt) },
    stagingCounter: args.stagingCounter,
  }
  mark('cast: prepare')
  progress('preparing', 'Running the cast transaction in the Aztec simulator')
  // The ballot is cast once the node accepted the transaction; `confirm` follows its inclusion.
  const release = await acquireTx('your ballot', args.actionId)
  // After the wait: the figures belong to the command that runs.
  for (const key of Object.keys(bbCalls)) delete bbCalls[key]
  pxeTimings.simulateMs = []
  pxeTimings.witnessMs = []
  pxeTimings.chonkMs = []
  sendMode.wait = 'accepted'
  const checkpointsBefore = checkpointsDone
  try {
    // Sent from an account of its own (the slot key authorizes the cast; the account only sends), paid with a ticket whose credential is
    // the staging pass the server accepted for this ballot (its tag, kept in the attestation `stage` returned).
    // Only the CrispFpc asks for the tag; a testnet ballot saved before it was kept (the SponsoredFPC pays) resumes without one.
    const tag = (attestation as InputAttestation & { stagingTag?: string }).stagingTag
    if (session.feeSetup.kind === 'fpc' && !tag) throw new Error('The saved attestation carries no staging pass tag: stage the ballot again.')
    // The cast's account is made per attempt and kept with its ticket: a resumed attempt sends from the same account with the same ticket.
    const held: HeldTicket = { ticket: args.ticket }
    const { client: sender, pay } = await transactionClient((args.castAccount as AccountKeys | undefined) ?? (await randomKeys()), held)
    await pay({ kind: 'cast', e3Id: BigInt(args.e3Id), tag: tag ?? '' })
    const sent = await timed('cast_total', timings, () => sender.cast(castArguments))
    // False would mean the transaction reached the node without the host saving it first (the host warns).
    return { ...sent, checkpointed: checkpointsDone > checkpointsBefore, timings, pxe: { ...pxeTimings }, bbCalls: JSON.parse(JSON.stringify(bbCalls)) }
  } finally {
    sendMode.wait = 'included'
    release()
  }
}

/**
 * Where a transaction the node accepted ended up. `failed` is only a receipt that says so: the node dropped the transaction (after a short
 * grace, as `waitForTx` allows) or it was mined and reverted. A deadline, a failed `getTxReceipt` call and anything else says nothing about
 * the transaction, so the answer is `unknown` and the host asks again.
 */
async function confirm(args: Json): Promise<Json> {
  const { TxHash, TxStatus } = await import('@aztec-labs/stdlib/tx')
  const node = await getNode()
  const hash = TxHash.fromString(args.txHash as string)
  const deadline = Date.now() + ((args.timeoutSec as number | undefined) ?? 120) * 1000
  const startedAt = Date.now()
  const DROPPED_GRACE_MS = 5000
  let lastError: string | undefined
  while (Date.now() < deadline) {
    try {
      const receipt = await node.getTxReceipt(hash)
      lastError = undefined
      if (receipt.isDropped()) {
        if (Date.now() - startedAt > DROPPED_GRACE_MS) return { state: 'failed', error: `The node dropped the transaction. ${receipt.error ?? ''}`.trim() }
      } else if (receipt.isMined()) {
        if (!receipt.hasExecutionSucceeded()) return { state: 'failed', error: `The transaction reverted: ${receipt.executionResult}. ${receipt.error ?? ''}`.trim() }
        return { state: 'included', status: String(receipt.status ?? TxStatus.PROPOSED), blockNumber: receipt.blockNumber === undefined ? undefined : Number(receipt.blockNumber) }
      }
    } catch (error) {
      lastError = error instanceof Error ? error.message : String(error)
    }
    await new Promise((resolve) => setTimeout(resolve, 2000))
  }
  return { state: 'unknown', error: lastError ?? 'The transaction is not in a block yet' }
}

/** A real, cheap private transaction (an empty call batch, fee paid by the network's fee payer): proves the engine and native proving work end to end. */
async function emptyTransaction(args: Json): Promise<Json> {
  const { session } = requireClient()
  if (session.feeSetup.kind === 'fpc') {
    throw new Error("The test transaction is only available where Aztec's SponsoredFPC pays (a testnet build without a CrispFpc): our fee payer sponsors only registrations and ballots.")
  }
  const { BatchCall } = await import('@aztec-labs/aztec.js/contracts')
  const timings: Record<string, number> = {}
  // The diagnostic action of the app (`checkpoint`): the transaction is handed to the host before it is sent and the call returns once the
  // node accepted it, as for a vote; the host follows its inclusion with `confirm`.
  const diagnostic = args.checkpoint === true
  const release = diagnostic ? await acquireTx('the test transaction', args.actionId) : undefined
  if (diagnostic) sendMode.wait = 'accepted'
  for (const key of Object.keys(bbCalls)) delete bbCalls[key]
  pxeTimings.simulateMs = []
  pxeTimings.witnessMs = []
  pxeTimings.chonkMs = []
  sendMode.preSimulate = args.preSimulate === true
  const result = await timed('send_total', timings, () => new BatchCall(session.wallet, []).send({ from: session.address, fee: session.fee })).finally(() => {
    sendMode.preSimulate = false
    if (diagnostic) {
      sendMode.wait = 'included'
      release?.()
    }
  })
  const receipt = (result as { receipt?: Json }).receipt ?? (result as Json)
  return {
    txHash: receipt.txHash?.toString(),
    status: receipt.status,
    blockNumber: receipt.blockNumber,
    timings,
    pxe: { ...pxeTimings },
    bbCalls: JSON.parse(JSON.stringify(bbCalls)),
  }
}

const EXPIRY_MARGIN_SECONDS = 120

/**
 * A transaction this phone proved before it was stopped (`txProven`): what to do with it now. The node's receipt decides first: a
 * transaction it knows (waiting or mined) is only followed, never sent again and never replaced by another proof, or the voter would get a
 * second ballot. A transaction it does not know is sent again while it can still be mined. A receipt call that fails says nothing, so it
 * throws and the host asks again.
 *
 * A transaction is replaced only when it cannot reach a block any more: its include-by time is past (with a margin for block times) or the
 * node answered the send with a refusal. Until then a node that does not show it only means it did not show it yet (a send whose answer
 * was lost, a transaction still travelling between nodes), so the state is `uncertain` and the host asks again later.
 *
 * Answers: `known` (follow it), `sent` (the node accepted it now), `uncertain` (neither follow nor replace yet), `expired` (prove a new
 * one: it can no longer be mined) and `rejected` (the node refused it, and the host proves a new one).
 */
async function resumeTx(args: Json): Promise<Json> {
  const { Tx, TxHash } = await import('@aztec-labs/stdlib/tx')
  const node = await getNode()
  const hash = TxHash.fromString(args.txHash as string)
  if (!(await node.getTxReceipt(hash)).isDropped()) return { state: 'known' }
  let tx: InstanceType<typeof Tx> | undefined
  if (args.tx) {
    const kept = Tx.fromBuffer(bytesOf(args.tx as string) as never)
    if (kept.getTxHash().toString() === hash.toString()) tx = kept
  }
  const expiresAt = tx ? Number(tx.data.expirationTimestamp) : typeof args.expiresAt === 'number' ? args.expiresAt : undefined
  const now = Math.floor(Date.now() / 1000)
  if (expiresAt === undefined) return { state: 'expired', error: 'neither the proven transaction nor its include-by time was kept' }
  if (now > expiresAt + EXPIRY_MARGIN_SECONDS) return { state: 'expired', error: `the transaction's include-by time (${expiresAt}) is past (now ${now})` }
  if (!tx) return { state: 'uncertain', error: `the proven transaction was not kept; waiting for its include-by time (${expiresAt})` }
  // The send goes through a client of its own, not the shared one: the shared client checkpoints every `sendTx` into the action that holds
  // the transaction lock now, and this transaction is already saved (it belongs to the action that asked, not to that one). The client also
  // records what the node's HTTP endpoint answered, which decides what a failed send means.
  const { createAztecNodeClient } = await import('@aztec-labs/aztec.js/node')
  const transport = trackingFetch()
  const sender = createAztecNodeClient(config!.nodeUrl, { fetch: transport.fetch as never })
  try {
    await sender.sendTx(tx)
    return { state: 'sent' }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    // A node that already has the transaction refuses it as a duplicate; its receipt says so.
    await new Promise((resolve) => setTimeout(resolve, 3000))
    if (!(await node.getTxReceipt(hash)).isDropped()) return { state: 'known' }
    // Only an answer of the node that refuses the transaction replaces it. A send that got no answer (no connection, a timeout, a gateway
    // error with no JSON body) may have arrived: it is not replaced before the transaction can no longer be mined.
    if (refusedByNode(transport.answer())) return { state: 'rejected', error: message }
    return { state: 'uncertain', error: message }
  }
}

async function stop(): Promise<Json> {
  await session?.stop()
  session = undefined
  client = undefined
  return { ok: true }
}

const commands: Record<string, (args: Json) => Promise<Json>> = {
  init,
  roundLogs,
  checkRules,
  connect,
  newAccount,
  zkpassportRequirements,
  baseVkHashes,
  roundOnChain,
  register,
  slotHead,
  stage,
  cast,
  confirm,
  resumeTx,
  ack,
  nack,
  emptyTransaction,
  stop,
}

/**
 * Installs the worker: the log forwarding, the native prover and the command handler. WKWebView evaluates this module a second time in
 * the same worker global (seen on iOS 18.7, the first call of a dynamic `import()`), and the second evaluation would replace the command
 * handler with one that has none of the state the first built. So only the first evaluation installs anything.
 */
function start() {
  for (const level of Object.keys(nativeConsole) as (keyof typeof nativeConsole)[]) {
    console[level] = (...args: unknown[]) => {
      nativeConsole[level](...args)
      onLog(level, args)
    }
  }
  // A stall of a second or more is reported at once, with the clock time it ended, so the host can line it up with its own timeline.
  startLagSampler((lateMs) => post({ type: 'diag', source: 'worker', text: `event loop stalled ${(lateMs / 1000).toFixed(1)} s, ended ${new Date().toISOString().slice(11, 23)}` }))
  self.addEventListener('error', (e) => onLog('error', [`worker error ${e.message} @ ${e.filename}:${e.lineno}`]))
  self.addEventListener('unhandledrejection', (e) => onLog('error', [`unhandledrejection ${e.reason?.stack ?? e.reason}`]))


  // Phases of a transaction, from what the prover is doing: the host shows them as steps.
  let chonkStarted = 0
  onBbCall((command, phase, ms) => {
    if (command.startsWith('Chonk')) mark(`prove: ${command} ${phase}${ms === undefined ? '' : ` ${Math.round(ms)} ms`}`)
    if (command === 'ChonkStart' && phase === 'start') {
      chonkStarted = performance.now()
      progress('proving', 'Proving the Aztec transaction')
    }
    if (command === 'ChonkCompressProof' && phase === 'end') {
      console.info(`[bb] ClientIVC proof ${(performance.now() - chonkStarted).toFixed(0)} ms`)
      progress('sending', 'Sending the transaction to Aztec')
    }
    if (ms !== undefined && ms > 500) console.info(`[bb] ${command} ${ms.toFixed(0)} ms`)
    if (ms !== undefined && ms >= 2000) post({ type: 'diag', source: 'worker', text: `bbapi ${command} took ${(ms / 1000).toFixed(1)} s, answered ${new Date().toISOString().slice(11, 23)}` })
  })

  self.onmessage = async (event: MessageEvent<{ id: number; cmd: string; args?: Json }>) => {
    const { id, cmd, args } = event.data
    const t0 = performance.now()
    const quiet = cmd === 'roundLogs' || cmd === 'confirm' || cmd === 'ack' || cmd === 'nack'
    const perfFrom = perfMark()
    // The trace says which command a failure belongs to; the poll refresh would only crowd it.
    if (!quiet) mark(`command ${cmd} started`)
    try {
      const fn = commands[cmd]
      if (!fn) throw new Error(`unknown command ${cmd}`)
      const result = await fn(args ?? {})
      if (!quiet) mark(`command ${cmd} done in ${Math.round(performance.now() - t0)} ms`)
      post({ type: 'result', id, cmd, ok: true, wallMs: Math.round(performance.now() - t0), result, perf: quiet ? undefined : perfSince(perfFrom) })
    } catch (error: any) {
      post({
        type: 'result',
        id,
        cmd,
        ok: false,
        wallMs: Math.round(performance.now() - t0),
        error: String(error?.message ?? error),
        stack: String(error?.stack ?? ''),
        errorName: error instanceof Error ? error.name : `non-Error ${describeThrown(error)}`,
        steps: recentSteps(),
        perf: perfSince(perfFrom),
      })
    }
  }
}

const scope = self as unknown as { crispWorkerStarted?: boolean }
if (!scope.crispWorkerStarted) {
  scope.crispWorkerStarted = true
  start()
  post({ type: 'ready' })
}
