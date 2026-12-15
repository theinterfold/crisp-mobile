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
// - The transactions declare the gas the FPC's policy admits (`get_policy`, read at connect), teardown 0.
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

type Ticket = { ticketId: string; expiresAt: string; signature: string }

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
            ? 'Fee sponsorship is not configured on this network\'s CRISP server.'
            : `The fee service failed (${status}). ${detail}`.trim(),
    )
    this.name = 'FeeRefusedError'
  }
}

/** `POST /voting/remote-input/fee-ticket` of the CRISP server: the account's one ticket for `request`. */
export async function requestFeeTicket(ticketUrl: string, account: AztecAddress, request: TicketRequest): Promise<Ticket> {
  const body = { ...request, e3Id: request.e3Id.toString(), account: account.toString() }
  const response = await fetch(ticketUrl, {
    signal: AbortSignal.timeout(20_000),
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
  if (!/^0x[0-9a-fA-F]{128}$/.test(ticket.signature) || !/^\d+$/.test(ticket.ticketId) || !/^\d+$/.test(ticket.expiresAt)) {
    throw new Error('The fee service answered a malformed ticket.')
  }
  return ticket
}

/** `sponsor(ticket_id: Field, expires_at: u64, signature: [u8; 64])` of `CrispFpc`. */
const SPONSOR_SIGNATURE = 'sponsor(Field,u64,[u8;64])'

/**
 * Pays through a `CrispFpc` with one ticket. `getTicket` is asked once, when the wallet first builds the payment, and its answer
 * serves every later build of this payment method (the simulation, the send): make one per transaction.
 */
export async function ticketPaymentMethod(fpc: AztecAddress, getTicket: () => Promise<Ticket>): Promise<FeePaymentMethod> {
  const selector = await FunctionSelector.fromSignature(SPONSOR_SIGNATURE)
  let ticket: Promise<Ticket> | undefined
  return {
    getAsset: () => Promise.reject(new Error('CrispFpc pays in Fee Juice and takes no asset')),
    getFeePayer: () => Promise.resolve(fpc),
    getGasSettings: () => undefined,
    async getExecutionPayload(): Promise<ExecutionPayload> {
      ticket ??= getTicket()
      const { ticketId, expiresAt, signature } = await ticket
      const hex = signature.replace(/^0x/, '')
      const bytes = Array.from({ length: 64 }, (_, i) => new Fr(BigInt(`0x${hex.slice(2 * i, 2 * i + 2)}`)))
      return new ExecutionPayload(
        [
          FunctionCall.from({
            name: 'sponsor',
            to: fpc,
            selector,
            type: FunctionType.PRIVATE,
            hideMsgSender: false,
            isStatic: false,
            args: [new Fr(BigInt(ticketId)), new Fr(BigInt(expiresAt)), ...bytes],
          }),
        ],
        [],
        [],
        [],
        fpc,
      )
    },
  }
}

/** What the FPC's policy lets a transaction declare: the apps declare exactly this (`get_policy` of `CrispFpc`). */
export type FpcGas = { gasLimits: Gas; teardownGasLimits: Gas; maxFeesPerGas: GasFees; maxPriorityFeesPerGas: GasFees }

type PolicyResult = Record<'max_l2_gas' | 'max_da_gas' | 'max_fee_per_l2_gas' | 'max_fee_per_da_gas', bigint | number | { toBigInt(): bigint }>

const big = (value: PolicyResult[keyof PolicyResult]): bigint => (typeof value === 'object' ? value.toBigInt() : BigInt(value))

/** The gas settings the policy admits: its caps as limits and fee bids, no priority fee, teardown 0 (the contract requires it). */
export function gasFromPolicy(policy: PolicyResult): FpcGas {
  return {
    gasLimits: new Gas(Number(big(policy.max_da_gas)), Number(big(policy.max_l2_gas))),
    teardownGasLimits: new Gas(0, 0),
    maxFeesPerGas: new GasFees(big(policy.max_fee_per_da_gas), big(policy.max_fee_per_l2_gas)),
    maxPriorityFeesPerGas: new GasFees(0, 0),
  }
}

/** The network's fee arrangement for a session: how to build the payment of one transaction. */
export type FeeSetup =
  | { kind: 'sponsored'; paymentMethod: SponsoredFeePaymentMethod }
  | { kind: 'fpc'; fpc: AztecAddress; gas: FpcGas; ticketUrl: string }

/**
 * Registers the fee payer with the wallet and, for a `CrispFpc`, reads its policy (a utility simulation from `reader`) so the
 * transactions declare the gas the policy allows and follow it when the admin changes it.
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
  const { result } = await Contract.at(fpc, artifact, wallet).methods.get_policy().simulate({ from: reader })
  return { kind: 'fpc', fpc, gas: gasFromPolicy(result as PolicyResult), ticketUrl: config.ticketUrl }
}

/** The session-level `fee` of a setup. With an FPC it is a guard: a transaction needs a ticket for its own request (`feeForTransaction`). */
export function sessionFee(setup: FeeSetup): AztecSession['fee'] {
  if (setup.kind === 'sponsored') return { paymentMethod: setup.paymentMethod }
  const refuse = () => Promise.reject(new Error('A sponsored transaction needs a fee ticket for its own request: send it from its own account.'))
  const guard: FeePaymentMethod = { getAsset: refuse, getFeePayer: refuse, getGasSettings: () => undefined, getExecutionPayload: refuse }
  // The SDK types a payment method as the SponsoredFeePaymentMethod up to 0.29; from 0.30 on as any FeePaymentMethod.
  return { paymentMethod: guard as never, gasSettings: setup.gas } as never
}

/**
 * The `fee` of ONE transaction sent from `account`. With an FPC the ticket is asked of the CRISP server for `request` and `account`
 * only, when the wallet first builds the payment, and serves that transaction's simulation and send alike.
 */
export async function feeForTransaction(setup: FeeSetup, account: AztecAddress, request: () => TicketRequest): Promise<AztecSession['fee']> {
  if (setup.kind === 'sponsored') return { paymentMethod: setup.paymentMethod }
  const paymentMethod = await ticketPaymentMethod(setup.fpc, () => requestFeeTicket(setup.ticketUrl, account, request()))
  return { paymentMethod: paymentMethod as never, gasSettings: setup.gas } as never
}
