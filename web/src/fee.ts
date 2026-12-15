// SPDX-License-Identifier: LGPL-3.0-only
//
// How the engine's Aztec session pays its fees (the poll web app has the same in crisp-signal/app/src/lib/fee.ts).
//
// - No `fpc` (the testnet): the network's SponsoredFPC, which pays for every transaction.
// - An `fpc` (mainnet has no SponsoredFPC and the host never falls back to one): our `CrispFpc` (crisp repo,
//   extensions/aztec/contracts/crisp_fpc), which pays for a transaction that carries a ticket: a single-use voucher the CRISP server
//   (`ticketUrl` = `{server}/voting/remote-input/fee-ticket`) signs for the throwaway account that sends the transaction, after checking
//   the credential of the request: the ZKPassport proof of a registration, the accepted staging pass of a cast. The engine never signs.
// - One ticket per transaction, asked for that transaction's account only (a fresh account per sponsored transaction, see worker.ts).
// - The ticket is asked for BEFORE the transaction is built: it is signed over the gas limits (`maxL2Gas`, `maxDaGas`) the transaction must
//   declare, and the same ticket pays the simulation and the send. Teardown gas is 0; the fee bids are the policy's (`get_policy`, read at connect).
//
// The contract artifact is `crisp-fpc.json` (`pnpm fpc-artifact <out>` in the crisp repo's extensions/aztec/sdk). It is imported
// statically: the engine loads every module when it connects, because a chunk fetched later fails once the page's server is gone.

import { loadContractArtifact } from '@aztec-labs/aztec.js/abi'
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { Contract, getContractInstanceFromInstantiationParams } from '@aztec-labs/aztec.js/contracts'
import { type FeePaymentMethod, SponsoredFeePaymentMethod } from '@aztec-labs/aztec.js/fee'
import { SPONSORED_FPC_SALT } from '@aztec-labs/constants'
import { Fr } from '@aztec-labs/foundation/curves/bn254'
import { SponsoredFPCContract } from '@aztec-labs/noir-contracts.js/SponsoredFPC'
import { FunctionCall, FunctionSelector, FunctionType } from '@aztec-labs/stdlib/abi'
import { Gas, GasFees } from '@aztec-labs/stdlib/gas'
import type { AztecNode } from '@aztec-labs/stdlib/interfaces/client'
import { ExecutionPayload } from '@aztec-labs/stdlib/tx'
import type { EmbeddedWallet } from '@aztec-labs/wallets/embedded'
import type { AztecSession } from '@crisp-e3/aztec'
import { deadlineFetch } from './deadline-fetch'
import crispFpcArtifact from './crisp-fpc.json'

export type FeeConfig = {
  /** The `CrispFpc` that pays, as a 32-byte hex address. Unset: the SponsoredFPC (the testnet; the host requires an FPC on mainnet). */
  fpc?: string
  /** The CRISP server's ticket route, an absolute URL. Required with `fpc`. */
  ticketUrl?: string
}

/** What a ticket request proves: the credential the server checks. */
export type TicketRequest =
  | { kind: 'register'; e3Id: bigint; /** The registration proof capsule, 32-byte big-endian fields, `0x` hex. */ proof: string }
  | { kind: 'cast'; e3Id: bigint; /** The tag (last public input) of the staging pass the server accepted for this ballot. */ tag: string }

/** What the server signed: the ticket, its expiry and the gas limits the transaction must declare (the contract checks them). Decimal strings. */
export type Ticket = { ticketId: string; expiresAt: string; maxL2Gas: string; maxDaGas: string; signature: string }

/** The server refused to sponsor a transaction: a credential it does not accept (403), a limit or the budget (429), or it has no fee payer (503). */
export class FeeRefusedError extends Error {
  constructor(
    readonly status: number,
    detail: string,
  ) {
    super(
      status === 429
        ? `Sponsored transactions are at their limit for now (${detail || 'a per-credential or budget limit was reached'}). Try again later.`
        : status === 403
          ? `The fee service refused to sponsor this transaction: ${detail || 'the credential was not accepted'}.`
          : status === 503
            ? `Fee sponsorship is unavailable right now: ${detail || 'the CRISP server has no fee configuration'}.`
            : `The fee service failed (${status}). ${detail}`.trim(),
    )
    this.name = 'FeeRefusedError'
  }
}

/** `POST /voting/remote-input/fee-ticket` of the CRISP server: the account's one ticket for `request`. */
export async function requestFeeTicket(ticketUrl: string, account: AztecAddress, request: TicketRequest): Promise<Ticket> {
  const body = { ...request, e3Id: request.e3Id.toString(), account: account.toString() }
  const response = await deadlineFetch(20_000)(ticketUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
  if (!response.ok) {
    const detail = await response
      .json()
      .then((json: { error?: unknown }) => (typeof json.error === 'string' ? json.error : ''))
      .catch(() => '')
    throw new FeeRefusedError(response.status, detail)
  }
  const ticket = (await response.json()) as Ticket
  if (!/^0x[0-9a-fA-F]{128}$/.test(ticket.signature) || !/^\d+$/.test(ticket.ticketId) || !/^\d+$/.test(ticket.expiresAt) || !/^\d+$/.test(ticket.maxL2Gas) || !/^\d+$/.test(ticket.maxDaGas)) {
    throw new Error('The fee service answered a malformed ticket.')
  }
  return ticket
}

/** `sponsor(ticket_id: Field, expires_at: u64, max_l2_gas: u32, max_da_gas: u32, signature: [u8; 64])` of `CrispFpc`. */
const SPONSOR_SIGNATURE = 'sponsor(Field,u64,u32,u32,[u8;64])'

/**
 * Pays through a `CrispFpc` with `ticket`. The same payment method serves every build of the payment (the simulation, the send), so one
 * ticket pays one transaction.
 */
export async function ticketPaymentMethod(fpc: AztecAddress, ticket: Ticket): Promise<FeePaymentMethod> {
  const selector = await FunctionSelector.fromSignature(SPONSOR_SIGNATURE)
  const hex = ticket.signature.replace(/^0x/, '')
  const bytes = Array.from({ length: 64 }, (_, i) => new Fr(BigInt(`0x${hex.slice(2 * i, 2 * i + 2)}`)))
  const args = [new Fr(BigInt(ticket.ticketId)), new Fr(BigInt(ticket.expiresAt)), new Fr(BigInt(ticket.maxL2Gas)), new Fr(BigInt(ticket.maxDaGas)), ...bytes]
  return {
    getAsset: () => Promise.reject(new Error('CrispFpc pays in Fee Juice and takes no asset')),
    getFeePayer: () => Promise.resolve(fpc),
    getGasSettings: () => undefined,
    getExecutionPayload: () =>
      Promise.resolve(
        new ExecutionPayload(
          [FunctionCall.from({ name: 'sponsor', to: fpc, selector, type: FunctionType.PRIVATE, hideMsgSender: false, isStatic: false, args })],
          [],
          [],
          [],
          fpc,
        ),
      ),
  }
}

/**
 * What the FPC's policy fixes for the apps (`get_policy` of `CrispFpc`): the fee bids every transaction declares, and the caps a ticket's
 * gas limits may not exceed. The gas limits themselves are the ticket's (`feeForTransaction`); teardown is always 0.
 */
export type FpcPolicy = { caps: { maxL2Gas: bigint; maxDaGas: bigint }; maxFeesPerGas: GasFees; maxPriorityFeesPerGas: GasFees }

type PolicyResult = Record<'max_l2_gas' | 'max_da_gas' | 'max_fee_per_l2_gas' | 'max_fee_per_da_gas', bigint | number | { toBigInt(): bigint }>

const big = (value: PolicyResult[keyof PolicyResult]): bigint => (typeof value === 'object' ? value.toBigInt() : BigInt(value))

/** The policy's fee caps as the bids, no priority fee; its gas caps bound the tickets. */
export function readPolicy(policy: PolicyResult): FpcPolicy {
  return {
    caps: { maxL2Gas: big(policy.max_l2_gas), maxDaGas: big(policy.max_da_gas) },
    maxFeesPerGas: new GasFees(big(policy.max_fee_per_da_gas), big(policy.max_fee_per_l2_gas)),
    maxPriorityFeesPerGas: new GasFees(0, 0),
  }
}

/** The network's fee arrangement for a session: how to build the payment of one transaction. */
export type FeeSetup =
  | { kind: 'sponsored'; paymentMethod: SponsoredFeePaymentMethod }
  | { kind: 'fpc'; fpc: AztecAddress; /** Reads `get_policy` now: asked for every transaction, so the apps follow the admin's changes. */ readPolicy: () => Promise<FpcPolicy>; ticketUrl: string }

/**
 * Registers the fee payer with the wallet and, for a `CrispFpc`, gives the way to read its policy (a utility simulation from `reader`).
 * The policy is read for each transaction (`feeForTransaction`), not once: its fee bids and gas caps follow the admin's changes. It is
 * read here once too, so a fee payer that cannot be read fails at connect.
 */
export async function connectFee(wallet: EmbeddedWallet, node: AztecNode, reader: AztecAddress, config: FeeConfig): Promise<FeeSetup> {
  if (!config.fpc) {
    // Only a testnet build gets here (the host refuses a mainnet build without an FPC).
    const sponsored = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(SPONSORED_FPC_SALT) })
    await wallet.registerContract(sponsored, SponsoredFPCContract.artifact)
    return { kind: 'sponsored', paymentMethod: new SponsoredFeePaymentMethod(sponsored.address) }
  }

  if (!config.ticketUrl) throw new Error('A fee payer needs a ticket URL.')
  const artifact = loadContractArtifact(crispFpcArtifact as never)
  const fpc = AztecAddress.fromStringUnsafe(config.fpc)
  const instance = await node.getContract(fpc)
  if (!instance) throw new Error(`No fee payer is deployed at ${config.fpc} on this network.`)
  await wallet.registerContract(instance, artifact)
  const contract = Contract.at(fpc, artifact, wallet)
  const readNow = async () => readPolicy((await contract.methods.get_policy().simulate({ from: reader })).result as PolicyResult)
  await readNow()
  return { kind: 'fpc', fpc, readPolicy: readNow, ticketUrl: config.ticketUrl }
}

/** The session-level `fee` of a setup. With an FPC it is a guard: a transaction needs a ticket for its own request (`feeForTransaction`). */
export function sessionFee(setup: FeeSetup): AztecSession['fee'] {
  if (setup.kind === 'sponsored') return { paymentMethod: setup.paymentMethod }
  const refuse = () => Promise.reject(new Error('A sponsored transaction needs a fee ticket for its own request: send it from its own account.'))
  const guard: FeePaymentMethod = { getAsset: refuse, getFeePayer: refuse, getGasSettings: () => undefined, getExecutionPayload: refuse }
  // The SDK types a payment method as the SponsoredFeePaymentMethod up to 0.29; from 0.30 on as any FeePaymentMethod.
  return { paymentMethod: guard as never } as never
}

/** A ticket is reused while it has at least this long to live: proving takes a minute or two and the transaction's expiry is the ticket's. */
const TICKET_MARGIN_SECONDS = 60

export const ticketLive = (ticket: Ticket, nowSeconds = Date.now() / 1000): boolean => Number(ticket.expiresAt) - nowSeconds > TICKET_MARGIN_SECONDS

/**
 * A ticket kept for a retry: the server hands a credential one ticket at a time (a second request while the first is unexpired and
 * unspent answers 429 "still valid"), so a retry after a failed attempt must use the ticket it already has.
 */
export type HeldTicket = { ticket?: Ticket }

/** The chain refused the transaction because its ticket was already spent (the ticket's nullifier exists). */
export const isTicketSpent = (error: unknown): boolean => error instanceof Error && /nullifier|already (exist|spent|used)/i.test(error.message)

/**
 * The `fee` of ONE transaction sent from `account`. With an FPC the ticket is asked of the CRISP server for `request` and `account`
 * only, BEFORE the transaction is built: the ticket carries the gas limits the transaction must declare (it is signed over them), and
 * the same ticket pays the simulation and the send. Teardown gas is 0; the fee bids are the policy's, read now.
 *
 * A `held` ticket still live is reused (a retry must not ask again); the ticket asked for is put in `held`. Clear it
 * (`held.ticket = undefined`) when the chain says it was spent (`isTicketSpent`), and the next call asks anew.
 */
export async function feeForTransaction(setup: FeeSetup, account: AztecAddress, request: TicketRequest, held: HeldTicket = {}): Promise<AztecSession['fee']> {
  if (setup.kind === 'sponsored') return { paymentMethod: setup.paymentMethod }
  if (!held.ticket || !ticketLive(held.ticket)) held.ticket = await requestFeeTicket(setup.ticketUrl, account, request)
  const ticket = held.ticket
  const policy = await setup.readPolicy()
  const maxL2Gas = BigInt(ticket.maxL2Gas)
  const maxDaGas = BigInt(ticket.maxDaGas)
  if (maxL2Gas > policy.caps.maxL2Gas || maxDaGas > policy.caps.maxDaGas) {
    throw new Error('The fee service issued a ticket above the fee payer\'s policy: it would be refused on chain.')
  }
  const paymentMethod = await ticketPaymentMethod(setup.fpc, ticket)
  return {
    paymentMethod: paymentMethod as never,
    gasSettings: {
      gasLimits: new Gas(Number(maxDaGas), Number(maxL2Gas)),
      teardownGasLimits: new Gas(0, 0),
      maxFeesPerGas: policy.maxFeesPerGas,
      maxPriorityFeesPerGas: policy.maxPriorityFeesPerGas,
    },
  } as never
}
