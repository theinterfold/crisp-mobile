// SPDX-License-Identifier: LGPL-3.0-only
import { describe, expect, it } from 'vitest'
import { refusedByNode, trackingFetch } from './node-answer'

/** What a failed `sendTx` through a transport that got [response] means. */
async function failedSend(response: Response | Error) {
  const transport = trackingFetch((async () => {
    if (response instanceof Error) throw response
    return response
  }) as typeof fetch)
  // The transport itself throws for an error status; for an HTTP 200 the client reads the error from the answer.
  await transport.fetch('http://node', { method: 'node_sendTx', params: [] }).catch(() => undefined)
  return refusedByNode(transport.answer())
}

describe('what a failed send says of the transaction', () => {
  it('a gateway error with a plain body is no refusal: the node may have the transaction', async () => {
    expect(await failedSend(new Response('<html>Bad Gateway</html>', { status: 502, statusText: 'Bad Gateway' }))).toBe(false)
    expect(await failedSend(new Response('', { status: 504, statusText: 'Gateway Timeout' }))).toBe(false)
  })

  it('a gateway error with a JSON body is no refusal either', async () => {
    expect(await failedSend(new Response(JSON.stringify({ error: { message: 'upstream' } }), { status: 502 }))).toBe(false)
    expect(await failedSend(new Response(JSON.stringify({ error: { message: 'slow down' } }), { status: 429 }))).toBe(false)
  })

  it('a request that got no response is no refusal', async () => {
    expect(await failedSend(new TypeError('Failed to fetch'))).toBe(false)
  })

  it('a JSON error the node answered with is a refusal, whether the node says it with HTTP 400 or with HTTP 200', async () => {
    expect(await failedSend(new Response(JSON.stringify({ error: { message: 'Invalid tx: duplicate nullifier' } }), { status: 400 }))).toBe(true)
    expect(await failedSend(new Response(JSON.stringify({ error: { message: 'Invalid tx' } }), { status: 200 }))).toBe(true)
  })

  it('a body that is not JSON is no refusal even when it comes with HTTP 400', async () => {
    expect(await failedSend(new Response('Bad Request', { status: 400, statusText: 'Bad Request' }))).toBe(false)
  })

  it('an accepted send answers its result and records no refusal', async () => {
    const transport = trackingFetch((async () => new Response(JSON.stringify({ result: null }), { status: 200 })) as typeof fetch)
    const answered = await transport.fetch('http://node', { method: 'node_sendTx', params: [] })
    expect(answered.response).toEqual({ result: null })
    expect(refusedByNode(transport.answer())).toBe(false)
  })
})
