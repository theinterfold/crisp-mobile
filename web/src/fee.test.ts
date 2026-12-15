// SPDX-License-Identifier: LGPL-3.0-only
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { GasFees } from '@aztec-labs/stdlib/gas'
import { FeeRefusedError, feeForTransaction, readPolicy, requestFeeTicket, ticketPaymentMethod, type FeeSetup } from './fee'

const account = AztecAddress.fromStringUnsafe(`0x${'11'.repeat(32)}`)
const fpc = AztecAddress.fromStringUnsafe(`0x${'22'.repeat(32)}`)
const ticket = { ticketId: '7', expiresAt: '1800', maxL2Gas: '1200000', maxDaGas: '90000', signature: `0x${'ab'.repeat(64)}` }

afterEach(() => {
  vi.unstubAllGlobals()
})

const policy = readPolicy({ max_l2_gas: 4_500_000n, max_da_gas: 100_000n, max_fee_per_l2_gas: 9n, max_fee_per_da_gas: 3n })
const setup: FeeSetup = { kind: 'fpc', fpc, policy, ticketUrl: 'https://s/fee-ticket' }

describe('readPolicy', () => {
  it('takes the gas caps for the tickets and the fee caps as bids, with no priority fee', () => {
    expect(policy.caps).toEqual({ maxL2Gas: 4_500_000n, maxDaGas: 100_000n })
    expect(policy.maxFeesPerGas).toEqual(new GasFees(3n, 9n))
    expect(policy.maxPriorityFeesPerGas).toEqual(new GasFees(0n, 0n))
  })
})

describe('feeForTransaction', () => {
  it('declares the ticket\'s gas limits, teardown 0 and the policy\'s bids', async () => {
    const fetchMock = vi.fn().mockResolvedValue(new Response(JSON.stringify(ticket)))
    vi.stubGlobal('fetch', fetchMock)
    const fee = (await feeForTransaction(setup, account, { kind: 'cast', e3Id: 1n, tag: '0x01' })) as never as {
      gasSettings: { gasLimits: { l2Gas: number; daGas: number }; teardownGasLimits: { l2Gas: number; daGas: number }; maxFeesPerGas: GasFees }
      paymentMethod: { getExecutionPayload(): Promise<{ calls: { args: unknown[] }[] }> }
    }
    expect([fee.gasSettings.gasLimits.l2Gas, fee.gasSettings.gasLimits.daGas]).toEqual([1_200_000, 90_000])
    expect([fee.gasSettings.teardownGasLimits.l2Gas, fee.gasSettings.teardownGasLimits.daGas]).toEqual([0, 0])
    expect(fee.gasSettings.maxFeesPerGas).toEqual(policy.maxFeesPerGas)
    // One ticket (one request) pays the simulation and the send.
    await fee.paymentMethod.getExecutionPayload()
    await fee.paymentMethod.getExecutionPayload()
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it('refuses a ticket above the policy', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ ...ticket, maxL2Gas: '4500001' }))))
    await expect(feeForTransaction(setup, account, { kind: 'cast', e3Id: 1n, tag: '0x01' })).rejects.toThrow(/above the fee payer/)
  })
})

describe('requestFeeTicket', () => {
  it('posts the credential and the account, never anything else', async () => {
    const fetchMock = vi.fn().mockResolvedValue(new Response(JSON.stringify(ticket)))
    vi.stubGlobal('fetch', fetchMock)
    expect(await requestFeeTicket('https://s/fee-ticket', account, { kind: 'cast', e3Id: 5n, tag: '0x01' })).toEqual(ticket)
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ kind: 'cast', e3Id: '5', tag: '0x01', account: account.toString() })
  })

  it('names the refusal and its status', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ error: 'budget used' }), { status: 429 })))
    await expect(requestFeeTicket('u', account, { kind: 'register', e3Id: 1n, proof: '0x00' })).rejects.toMatchObject({ name: 'FeeRefusedError', status: 429 })
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ error: 'unknown pass' }), { status: 403 })))
    await expect(requestFeeTicket('u', account, { kind: 'cast', e3Id: 1n, tag: '0x00' })).rejects.toThrow(/unknown pass/)
    expect(new FeeRefusedError(503, '').message).toMatch(/not configured/)
  })

  it('refuses a malformed ticket', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ ...ticket, signature: '0x12' }))))
    await expect(requestFeeTicket('u', account, { kind: 'cast', e3Id: 1n, tag: '0x00' })).rejects.toThrow(/malformed/)
  })
})

describe('ticketPaymentMethod', () => {
  it('puts the ticket, its expiry, its gas limits and the signature in the sponsor call', async () => {
    const method = await ticketPaymentMethod(fpc, ticket)
    const payload = await method.getExecutionPayload()
    expect(payload.calls).toHaveLength(1)
    // ticket_id, expires_at, max_l2_gas, max_da_gas, then 64 signature bytes.
    expect(payload.calls[0].args).toHaveLength(68)
    expect(payload.calls[0].args.slice(0, 4).map((field) => field.toBigInt())).toEqual([7n, 1800n, 1_200_000n, 90_000n])
    expect(await method.getFeePayer()).toEqual(fpc)
  })
})
