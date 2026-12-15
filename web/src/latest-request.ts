// SPDX-License-Identifier: LGPL-3.0-only
//
// The engine holds one ZKPassport request at a time. A `startPassportRequest` is async (the SDK loads, the bridge is asked), so one that was
// still in flight when its session was cancelled, or when a newer request began, must not install itself afterwards: it would replace the
// newer request's state. Every start takes a token; a cancel or a newer start makes older tokens stale.

export class LatestRequest {
  private current = 0

  /** A token for a request that is starting now; every earlier token is stale from here on. */
  begin(): number {
    return ++this.current
  }

  /** Makes every token stale (the request was cancelled). */
  cancel(): void {
    this.current++
  }

  isCurrent(token: number): boolean {
    return token === this.current
  }
}
