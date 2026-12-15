// SPDX-License-Identifier: LGPL-3.0-only
//
// A deadline for a request to the CRISP server that covers the answer's headers AND its body. `stageInput` of `@crisp-e3/aztec` sets none,
// and a server that sends its headers and then stalls leaves `response.json()` waiting for ever, which a held action no longer abandons.

/** The request got no complete answer (no connection, or the deadline passed while waiting for the headers or the body). */
export class NoAnswerError extends Error {
  constructor(message: string) {
    super(message)
    this.name = 'NoAnswerError'
  }
}

/**
 * A `fetch` that aborts the request [timeoutMs] after it started, whether it is still waiting for the headers or for the body. The timer
 * stops once the body is read. A failure to get a complete answer is a [NoAnswerError]; an HTTP error status is left to the caller.
 */
export function deadlineFetch(timeoutMs: number, fetchImpl: typeof fetch = fetch): typeof fetch {
  return (async (input: RequestInfo | URL, init?: RequestInit) => {
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), timeoutMs)
    const lost = (error: unknown) =>
      new NoAnswerError(controller.signal.aborted ? `no complete answer within ${Math.round(timeoutMs / 1000)} s` : `no answer: ${error instanceof Error ? error.message : String(error)}`)
    let response: Response
    try {
      response = await fetchImpl(input, { ...init, signal: controller.signal })
    } catch (error) {
      clearTimeout(timer)
      throw lost(error)
    }
    // The body is read through these; the deadline runs until one of them is done.
    for (const method of ['json', 'text', 'arrayBuffer', 'blob'] as const) {
      const read = response[method].bind(response) as () => Promise<unknown>
      Object.defineProperty(response, method, {
        value: async () => {
          try {
            return await read()
          } catch (error) {
            throw controller.signal.aborted || error instanceof TypeError ? lost(error) : error
          } finally {
            clearTimeout(timer)
          }
        },
      })
    }
    return response
  }) as typeof fetch
}

/**
 * Runs [attempt], and once more when it got no complete answer. The retry is the same request: the server refuses a second use of a staging
 * pass, so a request that was accepted and whose answer was lost comes back as "already used", which the host takes as a spent pass.
 * [canRetry] says whether a window of the caller's own policy still allows another send; when it does not, the missing answer is reported.
 */
export async function retryOnNoAnswer<T>(attempt: () => Promise<T>, onRetry?: (error: Error) => void, canRetry: () => boolean = () => true): Promise<T> {
  try {
    return await attempt()
  } catch (error) {
    if (!(error instanceof NoAnswerError) || !canRetry()) throw error
    onRetry?.(error)
    return await attempt()
  }
}
