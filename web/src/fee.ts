// SPDX-License-Identifier: LGPL-3.0-only
//
// How the engine's Aztec session pays its fees (the poll web app has the same in crisp-signal/app/src/lib/fee.ts).
//
// - No `fpc` (the testnet): the network's SponsoredFPC, which pays for every transaction.
// - An `fpc` (mainnet has no SponsoredFPC): our `CrispFpc` (crisp repo, extensions/aztec/contracts/crisp_fpc), which pays for a
//   transaction whose account presents a ticket: a single-use voucher that `ticketUrl` (the poll site's `/api/fee-ticket`) signs for
//   that account. A ticket is asked for whenever the wallet builds the payment, so every transaction gets its own.
//
// The contract artifact is `crisp-fpc.json` (`pnpm fpc-artifact <out>` in the crisp repo's extensions/aztec/sdk). It is imported
// statically: the engine loads every module when it connects, because a chunk fetched later fails once the page's server is gone.

import { loadContractArtifact } from '@aztec-labs/aztec.js/abi'
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { getContractInstanceFromInstantiationParams } from '@aztec-labs/aztec.js/contracts'
import { type FeePaymentMethod, SponsoredFeePaymentMethod } from '@aztec-labs/aztec.js/fee'
import { SPONSORED_FPC_SALT } from '@aztec-labs/constants'
import { Fr } from '@aztec-labs/foundation/curves/bn254'
import { SponsoredFPCContract } from '@aztec-labs/noir-contracts.js/SponsoredFPC'
import { FunctionCall, FunctionSelector, FunctionType } from '@aztec-labs/stdlib/abi'
import { Gas } from '@aztec-labs/stdlib/gas'
import type { AztecNode } from '@aztec-labs/stdlib/interfaces/client'
import { ExecutionPayload } from '@aztec-labs/stdlib/tx'
import type { EmbeddedWallet } from '@aztec-labs/wallets/embedded'
import type { AztecSession } from '@crisp-e3/aztec'
import crispFpcArtifact from './crisp-fpc.json'

export type FeeConfig = {
  /** The `CrispFpc` that pays, as a 32-byte hex address. Unset: the SponsoredFPC. */
  fpc?: string
  /** Where tickets come from, an absolute URL: `POST { account }` answers `{ ticketId, expiresAt, signature }`. Required with `fpc`. */
  ticketUrl?: string
}

/** `sponsor(ticket_id: Field, expires_at: u64, signature: [u8; 64])` of `CrispFpc`. */
const SPONSOR_SIGNATURE = 'sponsor(Field,u64,[u8;64])'

type Ticket = { ticketId: string; expiresAt: string; signature: string }

/** Pays through a `CrispFpc`, with a ticket fetched for the account at every build. */
async function ticketPaymentMethod(fpc: AztecAddress, account: AztecAddress, ticketUrl: string): Promise<FeePaymentMethod> {
  const selector = await FunctionSelector.fromSignature(SPONSOR_SIGNATURE)
  const fetchTicket = async (): Promise<Ticket> => {
    const response = await fetch(ticketUrl, {
      signal: AbortSignal.timeout(20_000),
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ account: account.toString() }),
    })
    if (!response.ok) {
      const detail = await response.text().catch(() => '')
      throw new Error(`The fee service refused to sponsor this transaction (${response.status}). ${detail}`.trim())
    }
    return (await response.json()) as Ticket
  }

  return {
    getAsset: () => Promise.reject(new Error('CrispFpc pays in Fee Juice and takes no asset')),
    getFeePayer: () => Promise.resolve(fpc),
    getGasSettings: () => undefined,
    async getExecutionPayload(): Promise<ExecutionPayload> {
      const ticket = await fetchTicket()
      const signature = ticket.signature.replace(/^0x/, '')
      if (signature.length !== 128) throw new Error('The fee service answered a malformed ticket.')
      const bytes = Array.from({ length: 64 }, (_, i) => new Fr(BigInt(`0x${signature.slice(2 * i, 2 * i + 2)}`)))
      return new ExecutionPayload(
        [
          FunctionCall.from({
            name: 'sponsor',
            to: fpc,
            selector,
            type: FunctionType.PRIVATE,
            hideMsgSender: false,
            isStatic: false,
            args: [new Fr(BigInt(ticket.ticketId)), new Fr(BigInt(ticket.expiresAt)), ...bytes],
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

/**
 * The fee settings of a session whose wallet is `wallet`, for `account`. With an `fpc` the gas limits are fixed (the node's per-transaction
 * maximum, which is what a wallet declares anyway): the wallet would otherwise simulate with estimation limits far above the FPC's
 * policy, and the FPC refuses those.
 */
export async function connectFee(wallet: EmbeddedWallet, node: AztecNode, account: AztecAddress, config: FeeConfig): Promise<AztecSession['fee']> {
  if (!config.fpc) {
    const sponsored = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(SPONSORED_FPC_SALT) })
    await wallet.registerContract(sponsored, SponsoredFPCContract.artifact)
    return { paymentMethod: new SponsoredFeePaymentMethod(sponsored.address) }
  }

  const fpc = AztecAddress.fromStringUnsafe(config.fpc)
  const instance = await node.getContract(fpc)
  if (!instance) throw new Error(`No fee payer is deployed at ${config.fpc} on this network.`)
  await wallet.registerContract(instance, loadContractArtifact(crispFpcArtifact as never))

  const { txsLimits } = await node.getNodeInfo()
  if (!config.ticketUrl) throw new Error('A fee payer needs a ticket URL.')
  const paymentMethod = await ticketPaymentMethod(fpc, account, config.ticketUrl)
  return {
    // The SDK types a payment method as the SponsoredFeePaymentMethod up to 0.29; from 0.30 on as any FeePaymentMethod.
    paymentMethod: paymentMethod as never,
    gasSettings: { gasLimits: new Gas(txsLimits.gas.daGas, txsLimits.gas.l2Gas), teardownGasLimits: new Gas(0, 0) },
  } as never
}
