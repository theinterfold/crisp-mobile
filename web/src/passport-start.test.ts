// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it, vi } from 'vitest'
import { cancelPassportRequest, startPassportRequest, type PassportArgs } from './passport'

const args = {
  domain: 'poll.example.org',
  scope: '0x01',
  rules: { minAge: 0, nationalityMode: 0, countries: [], allowMockDocuments: false },
  validitySeconds: 100,
  purpose: 'test',
  aztecAddress: '0x1234',
  circuitsVersion: '0.23.0',
  returnDeepLink: 'crispvote://passport',
} as unknown as PassportArgs

/** A fake SDK whose `request` can be held, to cancel or replace the start while it is in flight. */
function fakeSdk() {
  const cancelled: string[] = []
  let release!: () => void
  const gate = new Promise<void>((resolve) => (release = resolve))
  let n = 0
  class ZKPassport {
    async request() {
      await gate
      const id = `request-${++n}`
      const builder: any = { gte: () => builder, in: () => builder, out: () => builder, bind: () => builder }
      builder.done = () => ({
        url: `https://zkpassport.id/r?${id}`,
        requestId: id,
        onBridgeConnect() {},
        onRequestReceived() {},
        onGeneratingProof() {},
        onReject() {},
        onError() {},
        onSuccess() {},
      })
      return builder
    }
    cancelRequest(id: string) {
      cancelled.push(id)
    }
  }
  const load = async () => ({ ZKPassport, NullifierType: { NON_SALTED: 1 }, getProofData: () => ({}) }) as never
  return { load, release, cancelled }
}

describe('startPassportRequest', () => {
  it('cancels the request a cancelled start already made, and does not install it', async () => {
    const sdk = fakeSdk()
    const events = vi.fn()
    const start = startPassportRequest(args, events, sdk.load)
    // The session is cancelled while the SDK is still making the request.
    cancelPassportRequest()
    sdk.release()
    await expect(start).rejects.toThrow(/cancelled before it started/)
    expect(sdk.cancelled).toEqual(['request-1'])
  })

  it('cancels the request of a start a newer start replaced, and keeps the newer one', async () => {
    const sdk = fakeSdk()
    const first = startPassportRequest(args, vi.fn(), sdk.load)
    const second = startPassportRequest(args, vi.fn(), sdk.load)
    sdk.release()
    await expect(first).rejects.toThrow(/cancelled before it started/)
    await expect(second).resolves.toMatchObject({ requestId: expect.stringMatching(/^request-/) })
    // Only the stale one was cancelled.
    expect(sdk.cancelled).toHaveLength(1)
    cancelPassportRequest()
  })

  it('refuses a non-hex account before it makes anything', async () => {
    const sdk = fakeSdk()
    await expect(startPassportRequest({ ...args, aztecAddress: 'nope' }, vi.fn(), sdk.load)).rejects.toThrow(/not hex/)
    expect(sdk.cancelled).toEqual([])
  })
})
