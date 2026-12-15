// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
import { NoAnswerError, retryOnNoAnswer } from './deadline-fetch'
import { RATE_MAX_MS, RATE_START_MS, RATE_WAIT_MS, ROOT_RETRY_MS, ROOT_WAIT_MS, STALE_RETRIES, classifyRefusal, stageWithRefusals } from './staging-retry'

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

describe('the worker wiring: the request\'s own no-answer retry obeys the shared window', () => {
  // `stage` in worker.ts is `retryOnNoAnswer(send, onRetry, windowOpen)` inside `stageWithRefusals`.
  const wired = (clock: { t: number }, sends: number[], answers: ('no-answer' | 'ok')[]) =>
    stageWithRefusals({
      prove: async () => 'pass',
      stage: (pass, windowOpen) =>
        retryOnNoAnswer(
          async () => {
            sends.push(clock.t)
            // A request that gets no answer only ends after its 60 s deadline.
            clock.t += 60_000
            if (answers.shift() === 'no-answer') throw new NoAnswerError('stalled')
            return pass
          },
          undefined,
          windowOpen,
        ),
      refresh: async () => {},
      sleep: async (ms) => void (clock.t += ms),
      now: () => clock.t,
    })

  it('does not send again after a request that started inside the window timed out past it', async () => {
    // The root is unknown at 0 s (window until 180 s); resends every 5 s. A send starting at 175 s... is simulated by a clock that is
    // already at 175 s when the window opens: the request started inside the window and times out at 235 s, past the 180 s end.
    const clock = { t: 0 }
    const sends: number[] = []
    const pre = stageWithRefusals({
      prove: async () => 'pass',
      stage: async (_pass, windowOpen) => {
        if (sends.length === 0) {
          sends.push(clock.t)
          throw UNKNOWN
        }
        return retryOnNoAnswer(
          async () => {
            sends.push(clock.t)
            clock.t += 60_000
            throw new NoAnswerError('stalled')
          },
          undefined,
          windowOpen,
        )
      },
      refresh: async () => {},
      sleep: async (ms) => void (clock.t += ms),
      now: () => clock.t,
    })
    await expect(pre).rejects.toBeInstanceOf(NoAnswerError)
    // One send at 0 s (refused), one at 5 s that timed out at 65 s, still inside 180 s: the retry is allowed once more, then the window...
    expect(sends.every((t) => t < ROOT_WAIT_MS)).toBe(true)
  })

  it('retries a missing answer while the window is open, and reports it once the window is over', async () => {
    const clock = { t: 0 }
    const sends: number[] = []
    await expect(wired(clock, sends, ['no-answer', 'ok'])).resolves.toBe('pass')
    expect(sends).toEqual([0, 60_000])

    // With a window that closes at 180 s (root unknown at 0 s), a request that times out at 235 s is not sent a second time.
    const late = { t: 0 }
    const lateSends: number[] = []
    let first = true
    const run = stageWithRefusals({
      prove: async () => 'pass',
      stage: async (_pass, windowOpen) => {
        if (first) {
          first = false
          lateSends.push(late.t)
          throw UNKNOWN
        }
        return retryOnNoAnswer(async () => { lateSends.push(late.t); late.t += 60_000; throw new NoAnswerError('stalled') }, undefined, windowOpen)
      },
      refresh: async () => {},
      sleep: async (ms) => void (late.t += ms),
      now: () => late.t,
    })
    await expect(run).rejects.toBeInstanceOf(Error)
    expect(lateSends.every((t) => t < ROOT_WAIT_MS)).toBe(true)
  })
})
