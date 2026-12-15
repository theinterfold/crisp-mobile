// SPDX-License-Identifier: LGPL-3.0-only
//
// What to do with the CRISP server's refusals of a staging pass (`staging_pass.rs`), as `stageWithNextPass` of `@crisp-e3/aztec` does it
// (CRISP main; the published SDK predates it). Only a spent tag costs a counter, and a refusal that came before anything was spent is
// answered with the SAME counter:
//
//   refusal                          status  spent  next
//   …root this round has not had     400     no     send the same pass every 5 s for 3 minutes
//   …root … has superseded…          400     no     read the census again, prove the pass again with the same counter, 3 times at most
//   …too many staging passes…        429     no     send the same pass after a pause of 5 s that doubles to 60 s, for 5 minutes
//   …already used                    400     yes    NOT handled here: it ends the call and the host takes the next counter
//
// Everything else ends the call with the refusal.

import { retryOnNoAnswer } from './deadline-fetch'

export const TAG_USED = 'The staging pass was already used'
export const UNKNOWN_ROOT = 'The staging pass names a census root this round has not had'
export const STALE_ROOT = 'The staging pass names a census root this round has superseded'

export const ROOT_WAIT_MS = 3 * 60_000
export const ROOT_RETRY_MS = 5_000
export const RATE_WAIT_MS = 5 * 60_000
export const RATE_START_MS = 5_000
export const RATE_MAX_MS = 60_000
/** Each re-proof is a proof: a census that keeps moving is not a race to run. */
export const STALE_RETRIES = 3

export type Refusal = 'tag-used' | 'unknown-root' | 'stale-root' | 'rate-limited' | 'other'

/** The SDK's failure reads `CRISP server input staging failed (<status>): <body>`. */
export function classifyRefusal(error: unknown): Refusal {
  const message = error instanceof Error ? error.message : ''
  const status = /\((\d{3})\b/.exec(message)?.[1]
  if (status === '429') return 'rate-limited'
  if (status !== undefined && status !== '400') return 'other'
  if (message.includes(TAG_USED)) return 'tag-used'
  if (message.includes(STALE_ROOT)) return 'stale-root'
  if (message.includes(UNKNOWN_ROOT)) return 'unknown-root'
  return 'other'
}

export type StageWithRefusals<Pass, Attestation> = {
  prove: () => Promise<Pass>
  /** `windowOpen` says whether a window of the retry policy still allows a send: a request's own retry must ask it before it resends. */
  stage: (pass: Pass, windowOpen: () => boolean) => Promise<Attestation>
  /** Replaces what `prove` proves against with the newest census, after the server named the pass's root superseded. */
  refresh: () => Promise<void>
  /** Called before each wait, with what is being waited for. */
  onWait?: (reason: 'registrations' | 'rate-limit') => void
  sleep?: (ms: number) => Promise<void>
  now?: () => number
}

export async function stageWithRefusals<Pass, Attestation>(args: StageWithRefusals<Pass, Attestation>): Promise<Attestation> {
  const sleep = args.sleep ?? ((ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms)))
  const now = args.now ?? Date.now
  let pass = await args.prove()
  let rootDeadline: number | undefined
  let rateDeadline: number | undefined
  let ratePause = RATE_START_MS
  let reproved = 0
  // The earliest window still open: a pass is never sent, nor waited for, past any of them.
  const limit = () => Math.min(rootDeadline ?? Infinity, rateDeadline ?? Infinity)
  const pause = async (error: unknown, ms: number, reason: 'registrations' | 'rate-limit') => {
    if (now() >= limit()) throw error
    args.onWait?.(reason)
    await sleep(Math.min(ms, limit() - now()))
    if (now() >= limit()) throw error
  }
  for (;;) {
    try {
      return await args.stage(pass, () => now() < limit())
    } catch (error) {
      switch (classifyRefusal(error)) {
        case 'stale-root':
          if (reproved >= STALE_RETRIES || now() >= limit()) throw error
          reproved++
          await args.refresh()
          pass = await args.prove()
          // The refresh and the proof take time: a window that closed meanwhile closes the send too.
          if (now() >= limit()) throw error
          break
        case 'unknown-root':
          rootDeadline ??= now() + ROOT_WAIT_MS
          await pause(error, ROOT_RETRY_MS, 'registrations')
          break
        case 'rate-limited':
          rateDeadline ??= now() + RATE_WAIT_MS
          await pause(error, ratePause, 'rate-limit')
          ratePause = Math.min(ratePause * 2, RATE_MAX_MS)
          break
        default:
          throw error
      }
    }
  }
}

/**
 * One staging request as the worker sends it: a request that got no complete answer is sent once more, but only while `windowOpen` (the
 * retry policy's earliest open window, handed to `stage` by `stageWithRefusals`) says a send is still allowed. A request that started inside
 * a window and timed out past it is reported, not resent.
 */
export const stageRequest = <T>(send: () => Promise<T>, onRetry: ((error: Error) => void) | undefined, windowOpen: () => boolean): Promise<T> =>
  retryOnNoAnswer(send, onRetry, windowOpen)
