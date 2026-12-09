// SPDX-License-Identifier: LGPL-3.0-only
//
// What the Aztec node's HTTP endpoint answered to a request, so that a failed `sendTx` can be told apart by the response and not by the
// words of its message. The node client throws `Error(statusText)` for an error response whose body is not JSON (a gateway's "Bad Gateway"),
// which says nothing of what the node itself did with the transaction.
import { jsonStringify } from '@aztec-labs/foundation/json-rpc'

/** What the endpoint answered last. `refusal`: the node itself answered, with a JSON-RPC error, to say it does not take the request. */
export type NodeAnswer = { status: number; refusal: boolean }

/**
 * A transport for `createAztecNodeClient({ fetch })` that remembers the last answer. One send per instance: the answer belongs to the request
 * that failed.
 *
 * A refusal is an error answered in JSON by the node: an HTTP 4xx (not a gateway's 408 or 429), or an HTTP 200 whose JSON carries `error`. A
 * 5xx, a 408 or 429, a body that is not JSON and a request that got no response at all are no refusal: the node may have received the
 * transaction.
 */
export function trackingFetch(fetchImpl: typeof fetch = fetch) {
  let last: NodeAnswer | undefined

  const transport = async (host: string, body: unknown, extraHeaders: Record<string, string> = {}) => {
    last = undefined
    const response = await fetchImpl(host, {
      method: 'POST',
      body: jsonStringify(body),
      headers: { 'content-type': 'application/json', ...extraHeaders },
    })
    const text = await response.text()
    let json: { error?: { message?: string } } | undefined
    try {
      json = JSON.parse(text)
    } catch {
      last = { status: response.status, refusal: false }
      throw new Error(response.ok ? `Failed to parse body as JSON: ${text}` : response.statusText || `HTTP ${response.status}`)
    }
    const gatewayStatus = response.status >= 500 || response.status === 408 || response.status === 429
    last = { status: response.status, refusal: !gatewayStatus && (response.ok ? json?.error !== undefined : true) }
    if (!response.ok) throw new Error(`Error ${response.status} from server ${host}: ${json?.error?.message ?? JSON.stringify(json)}`)
    return { response: json, headers: response.headers }
  }

  return { fetch: transport, answer: () => last }
}

/** Whether the node itself refused the request, going by what it answered (see [trackingFetch]). */
export const refusedByNode = (answer: NodeAnswer | undefined): boolean => answer?.refusal === true
