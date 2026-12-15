// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
import { NoAnswerError, deadlineFetch, retryOnNoAnswer } from './deadline-fetch'

/** Headers at once, then a body that never ends (until the request is aborted). */
const stalledBody = (): typeof fetch =>
  (async (_input: RequestInfo | URL, init?: RequestInit) => {
    const signal = init?.signal
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('{"input_id"'))
        signal?.addEventListener('abort', () => controller.error(new DOMException('aborted', 'AbortError')))
      },
    })
    return new Response(body, { status: 200 })
  }) as typeof fetch

describe('the deadline covers the body as well as the headers', () => {
  it('a body that stalls ends in NoAnswerError', async () => {
    const fetchWithDeadline = deadlineFetch(50, stalledBody())
    const response = await fetchWithDeadline('http://server')
    await expect(response.json()).rejects.toBeInstanceOf(NoAnswerError)
  })

  it('headers that never come end in NoAnswerError', async () => {
    const never = ((_i: RequestInfo | URL, init?: RequestInit) =>
      new Promise((_resolve, reject) => init?.signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError'))))) as typeof fetch
    await expect(deadlineFetch(50, never)('http://server')).rejects.toBeInstanceOf(NoAnswerError)
  })

  it('an answer that arrives in time is returned untouched', async () => {
    const ok = (async () => new Response(JSON.stringify({ input_id: '0x1' }), { status: 200 })) as typeof fetch
    const response = await deadlineFetch(1000, ok)('http://server')
    expect(await response.json()).toEqual({ input_id: '0x1' })
  })

  it('an HTTP error status is not a missing answer', async () => {
    const refused = (async () => new Response('The staging pass was already used', { status: 409 })) as typeof fetch
    const response = await deadlineFetch(1000, refused)('http://server')
    expect(response.status).toBe(409)
    expect(await response.text()).toContain('already used')
  })
})

describe('one retry, only for a missing answer', () => {
  it('retries once after a stalled body and returns the second answer', async () => {
    let calls = 0
    const retried: string[] = []
    const result = await retryOnNoAnswer(
      async () => {
        calls++
        if (calls === 1) throw new NoAnswerError('stalled')
        return 'attested'
      },
      (error) => retried.push(error.message),
    )
    expect([result, calls, retried]).toEqual(['attested', 2, ['stalled']])
  })

  it('does not retry when the caller says its window is over', async () => {
    let calls = 0
    await expect(
      retryOnNoAnswer(async () => { calls++; throw new NoAnswerError('stalled') }, undefined, () => false),
    ).rejects.toBeInstanceOf(NoAnswerError)
    expect(calls).toBe(1)
  })

  it('gives up after the second missing answer, and never retries another failure', async () => {
    let calls = 0
    await expect(retryOnNoAnswer(async () => { calls++; throw new NoAnswerError('stalled') })).rejects.toBeInstanceOf(NoAnswerError)
    expect(calls).toBe(2)
    calls = 0
    await expect(retryOnNoAnswer(async () => { calls++; throw new Error('input staging: 409 The staging pass was already used') })).rejects.toThrow(/already used/)
    expect(calls).toBe(1)
  })
})
