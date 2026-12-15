// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
import { NoAnswerError } from './deadline-fetch'
import { RATE_MAX_MS, RATE_START_MS, RATE_WAIT_MS, ROOT_RETRY_MS, ROOT_WAIT_MS, STALE_RETRIES, classifyRefusal, stageRequest, stageWithRefusals } from './staging-retry'

const refusal = (status: number | string, body: string) => new Error(`CRISP server input staging failed (${status}): ${body}`)
const USED = refusal(400, 'The staging pass was already used')
const UNKNOWN = refusal(400, 'The staging pass names a census root this round has not had')
const STALE = refusal(400, 'The staging pass names a census root this round has superseded; prove against the newest census')
const BUSY = refusal(429, 'This round is receiving too many staging passes, try again shortly')

function harness(outcomes: (Error | 'ok')[], proveMs: number[] = []) {
  const proved: number[] = []
  const sent: string[] = []
  const sleeps: number[] = []
  const waits: string[] = []
  const windowChecks: boolean[] = []
  let census = 1
  let clock = 0
  const run = () =>
    stageWithRefusals({
      prove: async () => {
        clock += proveMs[proved.length] ?? 0
        proved.push(census)
        return `pass-${census}`
      },
      stage: async (pass, windowOpen) => {
        windowChecks.push(windowOpen())
        sent.push(pass)
        const next = outcomes.shift()
        if (next === undefined || next === 'ok') return 'attested'
        throw next
      },
      refresh: async () => void census++,
      onWait: (reason) => waits.push(reason),
      sleep: async (ms) => {
        sleeps.push(ms)
        clock += ms
      },
      now: () => clock,
    })
  return { run, proved, sent, sleeps, waits, windowChecks }
}

describe('classifyRefusal', () => {
  it('reads the status and the refusal', () => {
    expect(classifyRefusal(USED)).toBe('tag-used')
    expect(classifyRefusal(UNKNOWN)).toBe('unknown-root')
    expect(classifyRefusal(STALE)).toBe('stale-root')
    expect(classifyRefusal(BUSY)).toBe('rate-limited')
    expect(classifyRefusal(refusal('400 Bad Request', 'The staging pass names a census root this round has superseded'))).toBe('stale-root')
    expect(classifyRefusal(refusal(400, 'The staging pass proof is invalid'))).toBe('other')
    expect(classifyRefusal(refusal(503, 'The staging pass was already used'))).toBe('other')
    expect(classifyRefusal(new Error('network down'))).toBe('other')
  })
})

describe('stageWithRefusals', () => {
  it('stages a pass the server accepts', async () => {
    const h = harness(['ok'])
    expect(await h.run()).toBe('attested')
    expect(h.proved).toEqual([1])
  })

  it('re-proves against a fresh census on a superseded root and sends the new pass', async () => {
    const h = harness([STALE, 'ok'])
    expect(await h.run()).toBe('attested')
    expect(h.proved).toEqual([1, 2])
    expect(h.sent).toEqual(['pass-1', 'pass-2'])
  })

  it('gives up after STALE_RETRIES re-proofs', async () => {
    const h = harness(Array.from({ length: STALE_RETRIES + 2 }, () => STALE))
    await expect(h.run()).rejects.toBe(STALE)
    expect(h.proved).toHaveLength(STALE_RETRIES + 1)
  })

  it('resends the same pass while the root is unknown, until the wait is over', async () => {
    const h = harness([UNKNOWN, UNKNOWN, 'ok'])
    await h.run()
    expect(h.sent).toEqual(['pass-1', 'pass-1', 'pass-1'])
    expect(h.sleeps).toEqual([ROOT_RETRY_MS, ROOT_RETRY_MS])
    expect(h.waits).toEqual(['registrations', 'registrations'])

    const never = harness(Array.from({ length: 1000 }, () => UNKNOWN))
    await expect(never.run()).rejects.toBe(UNKNOWN)
    const slept = never.sleeps.reduce((a, b) => a + b, 0)
    expect(slept).toBeGreaterThanOrEqual(ROOT_WAIT_MS)
    // Never past the window, and nothing is sent after it.
    expect(slept).toBeLessThanOrEqual(ROOT_WAIT_MS)
    expect(never.sent).toHaveLength(ROOT_WAIT_MS / ROOT_RETRY_MS)
    expect(never.proved).toEqual([1])
  })

  it('backs off on 429 and resends the same pass', async () => {
    const h = harness([BUSY, BUSY, BUSY, BUSY, BUSY, BUSY, 'ok'])
    await h.run()
    expect(h.sleeps).toEqual([RATE_START_MS, 10_000, 20_000, 40_000, RATE_MAX_MS, RATE_MAX_MS])
    expect(new Set(h.sent).size).toBe(1)
    expect(h.proved).toEqual([1])

    const never = harness(Array.from({ length: 1000 }, () => BUSY))
    await expect(never.run()).rejects.toBe(BUSY)
    const slept = never.sleeps.reduce((a, b) => a + b, 0)
    expect(slept).toBe(RATE_WAIT_MS)
    // 0, 5, 15, 35, 75, 135, 195, 255 s: the wait after the last is cut to the window's end and no pass is sent after it.
    expect(never.sent).toHaveLength(8)
    expect(never.sleeps.at(-1)).toBe(45_000)
  })

  it('sends nothing past the earliest window still open', async () => {
    // The root is unknown at first, then the server is busy: the root window (3 min) closes while the rate window (5 min) is still open.
    const h = harness([UNKNOWN, ...Array.from({ length: 1000 }, () => BUSY)])
    await expect(h.run()).rejects.toBeInstanceOf(Error)
    expect(h.sleeps.reduce((a, b) => a + b, 0)).toBeLessThanOrEqual(ROOT_WAIT_MS)
  })

  it('does not send after a window that closed while the pass was being proved again', async () => {
    // The root is unknown at 0 s (window until 180 s), then superseded at 5 s; reading the census and proving again takes 200 s.
    const h = harness([UNKNOWN, STALE, 'ok'], [0, 200_000])
    await expect(h.run()).rejects.toBe(STALE)
    expect(h.sent).toEqual(['pass-1', 'pass-1'])
    expect(h.proved).toEqual([1, 2])
  })

  it('tells the request whether its own retry may still be sent', async () => {
    const h = harness([UNKNOWN, 'ok'])
    await h.run()
    expect(h.windowChecks).toEqual([true, true])
  })

  it('leaves a spent tag and every other refusal to the host', async () => {
    await expect(harness([USED]).run()).rejects.toBe(USED)
    const invalid = refusal(400, 'The staging pass proof is invalid')
    await expect(harness([invalid]).run()).rejects.toBe(invalid)
  })
})

describe('stageRequest: the request\'s own no-answer retry obeys the shared window', () => {
  it('retries a missing answer once while the window is open', async () => {
    const clock = { t: 0 }
    const sends: number[] = []
    const answer = await stageRequest(
      async () => {
        sends.push(clock.t)
        clock.t += 60_000
        if (sends.length === 1) throw new NoAnswerError('stalled')
        return 'attested'
      },
      undefined,
      () => true,
    )
    expect([answer, sends]).toEqual(['attested', [0, 60_000]])
  })

  it('does not resend a request that started inside the window and timed out past it', async () => {
    // The root stays unknown until 175 s (the window ends at 180 s): that send gets no answer for 60 s, and the clock is at 235 s when it
    // gives up. Wired, the missing answer is reported; unwired (`windowOpen` ignored) another send would start at 235 s.
    const clock = { t: 0 }
    const sends: number[] = []
    const stalled: number[] = []
    const run = stageWithRefusals({
      prove: async () => 'pass',
      stage: (_pass, windowOpen) =>
        stageRequest(
          async () => {
            sends.push(clock.t)
            if (clock.t < 175_000) throw UNKNOWN
            stalled.push(clock.t)
            clock.t += 60_000
            throw new NoAnswerError('stalled')
          },
          undefined,
          windowOpen,
        ),
      refresh: async () => {},
      sleep: async (ms) => void (clock.t += ms),
      now: () => clock.t,
    })
    await expect(run).rejects.toBeInstanceOf(NoAnswerError)
    expect(stalled).toEqual([175_000])
    expect(sends.slice(-3)).toEqual([165_000, 170_000, 175_000])
    expect(sends.every((t) => t < ROOT_WAIT_MS)).toBe(true)
  })
})
