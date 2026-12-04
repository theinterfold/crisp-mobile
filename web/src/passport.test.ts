// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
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
  const expected = { subproofs: 5 as const, circuitsVersion: '0.23.0', allowMockDocuments: false }
  // Eleven public inputs, the nullifier type (index 7) 0: a real document.
  const getProofData = () => ({ publicInputs: Array.from({ length: 11 }, () => '0x00') })

  it('picks the outer proof of the result', () => {
    const picked = selectOuterProof([proof('disclose_bytes'), proof('outer_count_5')], expected, getProofData)
    expect(picked).toMatchObject({ name: 'outer_count_5', vkeyHash: '0x01' })
  })

  it('refuses a result without an outer proof', () => {
    expect(() => selectOuterProof([proof('disclose_bytes')], expected, getProofData)).toThrow(/no compressed outer proof/)
  })

  it('refuses an outer proof of another size or another circuits release', () => {
    expect(() => selectOuterProof([proof('outer_count_4')], expected, getProofData)).toThrow(/aggregates 4 subproofs/)
    expect(() => selectOuterProof([proof('outer_count_5', '0.22.0')], expected, getProofData)).toThrow(/circuits 0\.22\.0/)
  })
})
