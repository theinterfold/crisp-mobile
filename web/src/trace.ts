// SPDX-License-Identifier: LGPL-3.0-only
//
// The last 60 steps the engine worker took, with the seconds since it started: a failed command returns them, so an error shown on a phone says
// how far the command got (the error alone often does not: a dependency may reject with `null`).
//
// The worker's module graph can be evaluated more than once in WKWebView (see worker.ts: the entry chunk is imported again by its own
// dynamic chunks), and each evaluation would keep its own list, so the dynamic chunks' marks (register.ts, the ACVM shim) would never reach
// the evaluation that reports them. The list therefore lives on the worker's global.
const shared = globalThis as unknown as { crispTrace?: string[] }
const steps: string[] = (shared.crispTrace ??= [])

import { phase } from './perf'

/** The marks that start a phase of the command; the PXE's own sync, anchor and native-call marks happen inside one. */
const insideAPhase = /^(pxe|acvm|bbapi) |^prove: Chonk(?!Start|Prove|CompressProof)/

export function mark(step: string) {
  if (!insideAPhase.test(step)) phase(step)
  steps.push(`${Math.round(performance.now() / 1000)}s ${step}`)
  if (steps.length > 60) steps.shift()
}

export const recentSteps = () => [...steps]

/** A value somebody threw, in words: `null`, `undefined`, a string or an object are not `Error`s and carry no stack. */
export function describeThrown(value: unknown): string {
  if (value === null) return 'null'
  if (value === undefined) return 'undefined'
  try {
    const json = JSON.stringify(value)
    return `${typeof value} ${Object.prototype.toString.call(value)}${json === undefined ? '' : ` ${json.slice(0, 200)}`}`
  } catch {
    return String(value)
  }
}
