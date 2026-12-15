// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
import { LatestRequest } from './latest-request'

describe('LatestRequest', () => {
  it('keeps only the newest start current', () => {
    const latest = new LatestRequest()
    const first = latest.begin()
    expect(latest.isCurrent(first)).toBe(true)
    const second = latest.begin()
    expect(latest.isCurrent(first)).toBe(false)
    expect(latest.isCurrent(second)).toBe(true)
  })

  it('makes an in-flight start stale when its session is cancelled, whatever finishes first', () => {
    const latest = new LatestRequest()
    const inFlight = latest.begin()
    latest.cancel()
    // A newer session started after the cancel: the old start finishing later must not replace it.
    const newer = latest.begin()
    expect(latest.isCurrent(inFlight)).toBe(false)
    expect(latest.isCurrent(newer)).toBe(true)
    latest.cancel()
    expect(latest.isCurrent(newer)).toBe(false)
  })
})
