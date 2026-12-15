// SPDX-License-Identifier: LGPL-3.0-only
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { FeeRefusedError, gasFromPolicy, requestFeeTicket, ticketPaymentMethod } from './fee'

const account = AztecAddress.fromStringUnsafe(`0x${'11'.repeat(32)}`)
const fpc = AztecAddress.fromStringUnsafe(`0x${'22'.repeat(32)}`)
const ticket = { ticketId: '7', expiresAt: '1800', signature: `0x${'ab'.repeat(64)}` }

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('gasFromPolicy', () => {
  it('declares the policy caps, no priority fee and teardown 0', () => {
    const gas = gasFromPolicy({ max_l2_gas: 4_500_000n, max_da_gas: 100_000n, max_fee_per_l2_gas: 9n, max_fee_per_da_gas: 3n })
    expect([gas.gasLimits.l2Gas, gas.gasLimits.daGas]).toEqual([4_500_000, 100_000])
    expect([gas.teardownGasLimits.l2Gas, gas.teardownGasLimits.daGas]).toEqual([0, 0])
    expect([gas.maxFeesPerGas.feePerL2Gas, gas.maxFeesPerGas.feePerDaGas]).toEqual([9n, 3n])
    expect([gas.maxPriorityFeesPerGas.feePerL2Gas, gas.maxPriorityFeesPerGas.feePerDaGas]).toEqual([0n, 0n])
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
  it('asks for one ticket however often the wallet builds the payment', async () => {
    const getTicket = vi.fn().mockResolvedValue(ticket)
    const method = await ticketPaymentMethod(fpc, getTicket)
    const [simulation, send] = [await method.getExecutionPayload(), await method.getExecutionPayload()]
    expect(getTicket).toHaveBeenCalledTimes(1)
    expect(send.calls).toHaveLength(1)
    expect(simulation.calls[0].args).toHaveLength(66)
    expect(await method.getFeePayer()).toEqual(fpc)
  })
})
