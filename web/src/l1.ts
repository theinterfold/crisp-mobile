// SPDX-License-Identifier: LGPL-3.0-only
//
// Reads of Ethereum (Sepolia on the testnet build, mainnet on the mainnet one): the poll board, the Interfold coordinator and the CRISP Aztec program, as the poll web app reads them
// (crisp-signal/app/src/lib/polls.ts). The page does these reads: viem decodes the ABI, so the host needs no decoder of its own.
import { createPublicClient, decodeAbiParameters, http, type Address, type Hex } from 'viem'
import { mainnet, sepolia } from 'viem/chains'
import { boardAbi, crispAztecProgramAbi, E3_STAGES, interfoldAbi } from './abi'

export type L1Config = { chainId: number; rpcUrl: string; board: Address; interfold: Address; ipfsGateway: string }

export type PollMetadata = { title: string; description: string; organisation: string; options: string[] }

const MAX_OPTIONS = 10
const LIMITS = { title: 160, organisation: 80, description: 4000, option: 80 } as const
const isText = (value: unknown, max: number): value is string => typeof value === 'string' && value.length <= max

/** Accepts exactly a CRISP Signal poll document within the form's limits (`parseMetadata` of the poll app). */
function parseMetadata(value: unknown): PollMetadata {
  if (typeof value === 'object' && value !== null && 'schema' in value && value.schema === 'crisp-signal/poll@1') {
    const doc = value as Record<string, unknown>
    const options = doc.options
    if (
      isText(doc.title, LIMITS.title) &&
      doc.title.trim() !== '' &&
      isText(doc.description, LIMITS.description) &&
      isText(doc.organisation, LIMITS.organisation) &&
      Array.isArray(options) &&
      options.length >= 2 &&
      options.length <= MAX_OPTIONS &&
      options.every((o: unknown) => isText(o, LIMITS.option) && o.trim() !== '')
    ) {
      return { title: doc.title, description: doc.description, organisation: doc.organisation, options: options as string[] }
    }
  }
  throw new Error('Not a CRISP Signal poll document.')
}

/** `abi.encode(numOptions, credits, minAge, allowMockDocuments, nationalityMode, countries, nationalityCommitment)`. */
function decodeRules(customParams: Hex) {
  const [numOptions, credits, minAge, allowMockDocuments, nationalityMode, countries, nationalityCommitment] = decodeAbiParameters(
    [{ type: 'uint256' }, { type: 'uint256' }, { type: 'uint256' }, { type: 'bool' }, { type: 'uint8' }, { type: 'string[]' }, { type: 'uint256' }],
    customParams,
  )
  if (nationalityMode > 2) throw new Error(`Unknown nationality mode ${nationalityMode}.`)
  return {
    numOptions: Number(numOptions),
    credits: credits.toString(),
    rules: { minAge: Number(minAge), allowMockDocuments, nationalityMode, countries: [...countries], nationalityCommitment: nationalityCommitment.toString() },
  }
}

/** The L1 chains of the two networks; the app names the one of its build. */
const CHAINS = { [mainnet.id]: mainnet, [sepolia.id]: sepolia } as const

export function createL1(config: L1Config) {
  const chain = CHAINS[config.chainId as keyof typeof CHAINS]
  if (!chain) throw new Error(`Unsupported Ethereum chain ${config.chainId}.`)
  const client = createPublicClient({ chain, transport: http(config.rpcUrl), batch: { multicall: true } })
  const metadata = new Map<string, Promise<PollMetadata>>()

  /** Content-addressed, so a CID's metadata never changes and is fetched once per session. */
  function fetchMetadata(cid: string): Promise<PollMetadata> {
    let pending = metadata.get(cid)
    if (!pending) {
      pending = fetch(`${config.ipfsGateway}${encodeURIComponent(cid)}`)
        .then((res) => {
          if (!res.ok) throw new Error(`IPFS gateway answered ${res.status} for ${cid}`)
          return res.json()
        })
        .then(parseMetadata)
      pending.catch(() => metadata.delete(cid))
      metadata.set(cid, pending)
    }
    return pending
  }

  /** The L1 program the board requests rounds from, and the Aztec contract that program is wired to. */
  async function deployment() {
    const program = await client.readContract({ address: config.board, abi: boardAbi, functionName: 'CRISP_PROGRAM' })
    const [interfold, l2Program] = await Promise.all([
      client.readContract({ address: program, abi: crispAztecProgramAbi, functionName: 'interfold' }),
      client.readContract({ address: program, abi: crispAztecProgramAbi, functionName: 'l2Program' }),
    ])
    if (BigInt(l2Program) === 0n) throw new Error('The CRISP program on Ethereum is not wired to an Aztec contract yet.')
    return { program, interfold, aztecContract: l2Program }
  }

  type BoardEntry = { id: bigint; e3Id: bigint; creator: Address; createdAt: bigint; metadataCid: string }

  /** The polls of the board by e3 id, read once a minute: rounds that were requested without the board have no entry. */
  let board: { at: number; value: Promise<Map<string, BoardEntry>> } | undefined
  function boardIndex(): Promise<Map<string, BoardEntry>> {
    if (board && Date.now() - board.at < 60_000) return board.value
    const value = (async () => {
      const count = await client.readContract({ address: config.board, abi: boardAbi, functionName: 'pollCount' })
      const index = new Map<string, BoardEntry>()
      if (count === 0n) return index
      const [ids, page] = await client.readContract({ address: config.board, abi: boardAbi, functionName: 'getPolls', args: [count, count] })
      page.forEach((p, i) => index.set(p.e3Id.toString(), { id: ids[i], e3Id: p.e3Id, creator: p.creator, createdAt: p.createdAt, metadataCid: p.metadataCid }))
      return index
    })()
    board = { at: Date.now(), value }
    value.catch(() => (board = undefined))
    return value
  }

  /** One round with everything its screen needs. A round on the board has its title and options; any other has the rules only. */
  async function hydrate(e3Id: bigint, withScope: boolean) {
    const entry = (await boardIndex()).get(e3Id.toString())
    const [stage, e3] = await Promise.all([
      client.readContract({ address: config.interfold, abi: interfoldAbi, functionName: 'getE3Stage', args: [e3Id] }),
      client.readContract({ address: config.interfold, abi: interfoldAbi, functionName: 'getE3', args: [e3Id] }),
    ])
    const program = e3.e3Program
    const { numOptions, credits, rules } = decodeRules(e3.customParams)
    const complete = E3_STAGES[stage] === 'Complete'
    const [round, tally, scope, meta] = await Promise.all([
      client.readContract({ address: program, abi: crispAztecProgramAbi, functionName: 'getRound', args: [e3Id] }),
      complete ? client.readContract({ address: program, abi: crispAztecProgramAbi, functionName: 'decodeTally', args: [e3Id] }) : undefined,
      withScope ? client.readContract({ address: program, abi: crispAztecProgramAbi, functionName: 'scopeOf', args: [e3Id] }) : undefined,
      entry
        ? fetchMetadata(entry.metadataCid).catch((error) => {
            console.warn(`round ${e3Id}: metadata unavailable: ${error}`)
            return undefined
          })
        : undefined,
    ])
    return {
      boardId: entry?.id.toString(),
      e3Id: e3Id.toString(),
      creator: entry?.creator ?? e3.requester,
      metadata: meta,
      program,
      paramSet: e3.paramSet,
      stage: E3_STAGES[stage] ?? `Unknown(${stage})`,
      opensAt: Number(e3.inputWindow[0]),
      closesAt: Number(e3.inputWindow[1]),
      committeeKeyCommitment: e3.committeePublicKey,
      numOptions,
      credits,
      rules,
      rootSubmitted: round.rootSubmitted,
      numInputs: Number(round.numInputs),
      tally: tally ? tally.map((v) => v.toString()) : undefined,
      scope,
    }
  }

  return {
    deployment,
    /** The e3 ids of the board's polls. */
    async boardRounds() {
      return [...(await boardIndex()).keys()]
    },
    round: hydrate,
    async blockTimestamp() {
      const block = await client.getBlock()
      return Number(block.timestamp)
    },
  }
}
