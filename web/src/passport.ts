// SPDX-License-Identifier: LGPL-3.0-only
//
// The ZKPassport request of a poll, as the poll web app makes it (crisp-signal/app/src/lib/zkpassport.ts): the same domain, scope, rules
// and binding to the voter's Aztec address (and Aztec network, when configured); the same choice of the outer proof. The official SDK runs here, so the encrypted bridge
// protocol is the official one. The request URL (`https://zkpassport.id/r?...`) is opened by the host as a universal link into the
// ZKPassport app, with a return link back to this app.
import { LatestRequest } from './latest-request'
import type { ProofResult, ZKPassport } from '@zkpassport/sdk'

type Json = Record<string, unknown>

/** ZKPassport nationality rule of a poll: any nationality, only the listed countries, or all but the listed countries. */
export const NATIONALITY = { None: 0, In: 1, Out: 2 } as const

export type PassportRules = { minAge: number; allowMockDocuments: boolean; nationalityMode: number; countries: string[] }

/** The subproofs a registration's outer proof aggregates: disclosure of the bound data, plus one per age / nationality rule. */
export const registrationSubproofs = (rules: Pick<PassportRules, 'minAge' | 'nationalityMode'>): 4 | 5 | 6 =>
  (4 + (rules.minAge > 0 ? 1 : 0) + (rules.nationalityMode !== NATIONALITY.None ? 1 : 0)) as 4 | 5 | 6

/** `outer_count_5` → 5: the number of subproofs the outer circuit aggregates. */
const subproofsOf = (name: string | undefined) => {
  const match = name?.match(/(\d+)$/)
  return match ? Number(match[1]) : undefined
}

/**
 * Picks the outer proof of a `compressed` result and checks it fits the poll. A proof the contract cannot verify is only found out
 * after minutes of proving on Aztec, so everything knowable from the result is checked here and reported with the proof's own
 * `name` and `version`.
 */
type ProofDataReader = (proof: string, publicInputs: number) => { publicInputs: string[] }

/** The nullifier types ZKPassport gives its mock (test) documents: `NON_SALTED_MOCK` and `SALTED_MOCK`. */
const MOCK_NULLIFIER_TYPES = [2, 3]

export function selectOuterProof(
  proofs: ProofResult[],
  expected: { subproofs: 4 | 5 | 6; circuitsVersion: string; allowMockDocuments: boolean },
  getProofData: ProofDataReader,
) {
  const seen = proofs.map((p) => `${p.name ?? '?'}@${p.version ?? '?'}`).join(', ') || 'none'
  console.info('ZKPassport returned proofs', JSON.stringify(proofs.map((p) => ({ name: p.name, version: p.version, index: p.index, total: p.total }))))

  const outer = proofs.find((p) => p.name?.startsWith('outer'))
  if (!outer?.proof || !outer.vkeyHash) {
    throw new Error(`ZKPassport returned no compressed outer proof (proofs received: ${seen}). Update the ZKPassport app and try again.`)
  }
  const subproofs = subproofsOf(outer.name)
  if (subproofs !== undefined && subproofs !== expected.subproofs) {
    throw new Error(
      `ZKPassport returned the proof ${outer.name} (circuits ${outer.version ?? 'unknown'}), which aggregates ${subproofs} subproofs; ` +
        `this poll verifies ${expected.subproofs}-subproof proofs of circuits ${expected.circuitsVersion}.`,
    )
  }
  if (outer.version && outer.version !== expected.circuitsVersion) {
    throw new Error(
      `ZKPassport returned the proof ${outer.name} of circuits ${outer.version}, but this poll verifies circuits ${expected.circuitsVersion}. ` +
        'The ZKPassport app and the poll are on different circuit releases.',
    )
  }
  // The contract reads the nullifier type from the proof's public inputs (`K + 2` of `K + 6`) and refuses a mock one unless the round
  // accepts test documents ("nullifier type requires dev mode"), which is only found out after the transaction is simulated.
  const publicInputs = getProofData(outer.proof, expected.subproofs + 6).publicInputs
  const nullifierType = Number(BigInt(publicInputs[expected.subproofs + 2]))
  console.info('ZKPassport proof nullifier type', nullifierType)
  if (MOCK_NULLIFIER_TYPES.includes(nullifierType) && !expected.allowMockDocuments) {
    throw new Error(
      `The ZKPassport app returned a proof for a test (mock) document (nullifier type ${nullifierType}), but this poll accepts real documents only. ` +
        'Scan a real passport or ID card; if you did, check that the ZKPassport app is not in its developer or test mode.',
    )
  }
  return { proof: outer.proof, vkeyHash: outer.vkeyHash, name: outer.name, version: outer.version }
}

/** The Aztec networks a ZKPassport proof can be bound to: the ones ZKPassport has a registry of certificate roots on. */
export type AztecNetwork = 'aztec' | 'aztec_testnet'

/**
 * The network to also bind the proof to, or `undefined` for the account only (the default). It must match the verifier the deployed
 * `CrispAztec` vendors: one from before ZKPassport's chain binding commits to `user_address` alone, and a proof that also binds `chain`
 * fails with "param commitment mismatch". A given but unknown network fails closed.
 */
export function checkAztecNetwork(network: unknown): AztecNetwork | undefined {
  if (network === undefined || network === null) return undefined
  if (network === 'aztec' || network === 'aztec_testnet') return network
  throw new Error(`The Aztec network to bind the ZKPassport proof to must be aztec or aztec_testnet, not ${JSON.stringify(network)}.`)
}

/**
 * The ZKPassport SDK's verifier migrates its CRS cache once per origin: it deletes the IndexedDB database `keyval-store` (unless
 * localStorage says the migration ran) before it first verifies. bb.js keeps the Grumpkin SRS of the engine's worker in that same
 * database (idb-keyval) and holds a connection to it that never closes, so the delete blocks or races the worker's open, and the SDK's
 * verification and the registration hang or fail. This origin has nothing to migrate, so mark the migration as done before the SDK runs.
 */
function keepBbCache() {
  try {
    localStorage.setItem('__zkpassport_bb_version', 'v5')
  } catch {
    // No localStorage: the SDK skips the migration as well.
  }
}

export type PassportArgs = {
  domain: string
  /** The round's scope: the L1 program's `scopeOf(e3Id)`. */
  scope: string
  rules: PassportRules
  validitySeconds: number
  purpose: string
  /** The voter's Aztec account: the proof is bound to it, and it sends `register`. */
  aztecAddress: string
  /** The Aztec network the proof is also bound to, for a contract whose verifier checks it; absent binds the account only. */
  aztecNetwork?: AztecNetwork | null
  circuitsVersion: string
  /** Where the ZKPassport app sends the user back to, a link of this app. */
  returnDeepLink: string
}

/** Which start is the newest: one still in flight when it was cancelled or replaced does not install itself (see `latest-request.ts`). */
const starts = new LatestRequest()

let active: { zkPassport: ZKPassport; requestId: string; connected: boolean } | undefined

/**
 * Opens the request and reports what the phone does through `emit`: `requestReceived` (the app opened it), `generatingProof`,
 * `rejected`, `error`, and `proof` with the selected outer proof. The bridge socket reconnects and replays missed messages on its own, so
 * a proof the phone sent while this app was in the background arrives when the app comes back.
 */
/** Dynamic on purpose: the SDK is large and only voters who register load it. */
const loadSdk = async () => {
  const [{ ZKPassport, NullifierType }, { getProofData }] = await Promise.all([import('@zkpassport/sdk'), import('@zkpassport/utils')])
  return { ZKPassport, NullifierType, getProofData }
}

export async function startPassportRequest(
  args: PassportArgs,
  emit: (event: Json) => void,
  load: typeof loadSdk = loadSdk,
): Promise<{ url: string; requestId: string }> {
  cancelPassportRequest()
  const token = starts.begin()
  const stale = () => new Error('The ZKPassport request was cancelled before it started.')
  const aztecNetwork = checkAztecNetwork(args.aztecNetwork)
  if (!/^0x[0-9a-fA-F]+$/.test(args.aztecAddress)) throw new Error('The Aztec address is not hex.')
  keepBbCache()
  const { ZKPassport, NullifierType, getProofData } = await load()
  const zkPassport = new ZKPassport(args.domain)
  const { rules } = args
  let query = await zkPassport.request({
    name: 'CRISP Signal',
    purpose: args.purpose,
    scope: args.scope,
    mode: 'compressed',
    devMode: rules.allowMockDocuments,
    validity: args.validitySeconds,
    uniqueIdentifierType: NullifierType.NON_SALTED,
    returnDeepLink: args.returnDeepLink,
    replayMissedMessages: true,
  })

  if (rules.minAge > 0) query = query.gte('age', rules.minAge)
  // The verifier compares the committed list as given, so pass exactly the stored order.
  if (rules.nationalityMode === NATIONALITY.In) query = query.in('nationality', rules.countries as never)
  if (rules.nationalityMode === NATIONALITY.Out) query = query.out('nationality', rules.countries as never)

  const bound = query.bind('user_address', args.aztecAddress as `0x${string}`)
  const request = (aztecNetwork === undefined ? bound : bound.bind('chain', aztecNetwork)).done()
  // The SDK loaded and the request was made while this start was in flight: if the session was cancelled or replaced meanwhile, the request
  // it made (its bridge is already open) is cancelled and nothing below touches `active`, which a newer request may hold.
  if (!starts.isCurrent(token)) {
    zkPassport.cancelRequest(request.requestId)
    throw stale()
  }
  active = { zkPassport, requestId: request.requestId, connected: false }
  // Every event names its request, so the host can ignore one of a request it has since replaced.
  const send = emit
  emit = (event) => send({ ...event, requestId: request.requestId })

  request.onBridgeConnect(() => {
    if (active) active.connected = true
    emit({ event: 'bridgeConnected' })
  })
  request.onRequestReceived(() => emit({ event: 'requestReceived' }))
  request.onGeneratingProof(() => emit({ event: 'generatingProof' }))
  request.onReject(() => emit({ event: 'rejected' }))
  request.onError((error: unknown) => emit({ event: 'error', message: typeof error === 'string' ? error : String(error) }))
  request.onSuccess(({ proofs }) => {
    try {
      emit({ event: 'proof', ...selectOuterProof(proofs, { subproofs: registrationSubproofs(rules), circuitsVersion: args.circuitsVersion, allowMockDocuments: rules.allowMockDocuments }, getProofData) })
    } catch (error) {
      emit({ event: 'error', message: error instanceof Error ? error.message : String(error) })
    }
  })

  return { url: request.url, requestId: request.requestId }
}

export function passportState(): Json {
  return active ? { active: true, requestId: active.requestId, bridgeConnected: active.connected } : { active: false }
}

export function cancelPassportRequest() {
  starts.cancel()
  if (active) active.zkPassport.cancelRequest(active.requestId)
  active = undefined
}
