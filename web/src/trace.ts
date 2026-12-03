// SPDX-License-Identifier: LGPL-3.0-only
//
// The last 60 steps the engine worker took, with the seconds since it started: a failed command returns them, so an error shown on a phone says
// how far the command got (the error alone often does not: a dependency may reject with `null`).
const steps: string[] = []

export function mark(step: string) {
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
