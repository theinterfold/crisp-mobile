// SPDX-License-Identifier: LGPL-3.0-only
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { NATIONALITY, registrationSubproofs, selectOuterProof } from './passport'

const proof = (name: string, version = '0.23.0') => ({ name, version, proof: 'aa', vkeyHash: '0x01', index: 0, total: 1 }) as never

describe('registrationSubproofs', () => {
  it('counts the binding, plus one for each age and nationality rule', () => {
    expect(registrationSubproofs({ minAge: 0, nationalityMode: NATIONALITY.None })).toBe(4)
    expect(registrationSubproofs({ minAge: 18, nationalityMode: NATIONALITY.None })).toBe(5)
    expect(registrationSubproofs({ minAge: 0, nationalityMode: NATIONALITY.Out })).toBe(5)
    expect(registrationSubproofs({ minAge: 18, nationalityMode: NATIONALITY.In })).toBe(6)
  })
})

describe('selectOuterProof', () => {
  const expected = { subproofs: 5 as const, circuitsVersion: '0.23.0' }

  it('picks the outer proof of the result', () => {
    const picked = selectOuterProof([proof('disclose_bytes'), proof('outer_count_5')], expected)
    expect(picked).toMatchObject({ name: 'outer_count_5', vkeyHash: '0x01' })
  })

  it('refuses a result without an outer proof', () => {
    expect(() => selectOuterProof([proof('disclose_bytes')], expected)).toThrow(/no compressed outer proof/)
  })

  it('refuses an outer proof of another size or another circuits release', () => {
    expect(() => selectOuterProof([proof('outer_count_4')], expected)).toThrow(/aggregates 4 subproofs/)
    expect(() => selectOuterProof([proof('outer_count_5', '0.22.0')], expected)).toThrow(/circuits 0\.22\.0/)
  })
})

describe('startPassportRequest binds the Aztec network', () => {
  const bound: Array<[string, unknown]> = []
  const args = (aztecNetwork: unknown) =>
    ({
      domain: 'poll.theinterfold.com',
      scope: '0x01',
      rules: { minAge: 18, allowMockDocuments: false, nationalityMode: NATIONALITY.None, countries: [] },
      validitySeconds: 3600,
      purpose: 'p',
      aztecAddress: '0x1234',
      aztecNetwork,
      circuitsVersion: '0.23.0',
      returnDeepLink: 'crispvote://passport',
    }) as never

  beforeEach(() => {
    bound.length = 0
    vi.doMock('@zkpassport/sdk', () => {
      const builder: Record<string, unknown> = {}
      builder.gte = () => builder
      builder.in = () => builder
      builder.out = () => builder
      builder.bind = (key: string, value: unknown) => (bound.push([key, value]), builder)
      builder.done = () => ({
        url: 'https://zkpassport.id/r?d=x',
        requestId: 'id',
        onBridgeConnect: () => {},
        onRequestReceived: () => {},
        onGeneratingProof: () => {},
        onReject: () => {},
        onError: () => {},
        onSuccess: () => {},
      })
      class ZKPassport {
        request = async () => builder
        cancelRequest = () => {}
      }
      return { ZKPassport, NullifierType: { NON_SALTED: 1 } }
    })
  })

  for (const network of ['aztec_testnet', 'aztec'] as const) {
    it(`binds ${network}`, async () => {
      const { startPassportRequest } = await import('./passport')
      await startPassportRequest(args(network), () => {})
      expect(bound).toContainEqual(['chain', network])
      expect(bound).toContainEqual(['user_address', '0x1234'])
    })
  }

  it('refuses a missing or unknown network', async () => {
    const { startPassportRequest } = await import('./passport')
    await expect(startPassportRequest(args(undefined), () => {})).rejects.toThrow(/must be aztec or aztec_testnet/)
    await expect(startPassportRequest(args('mainnet'), () => {})).rejects.toThrow(/must be aztec or aztec_testnet/)
  })
})
