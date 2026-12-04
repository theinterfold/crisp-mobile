// SPDX-License-Identifier: LGPL-3.0-only
//
// Where the time of an engine command goes, per phase of the command (the steps of trace.ts that name a phase): wall time, calls to the Aztec
// node (count, total time, by method), the PXE's sync with the node and anchor block reads, and the ACVM's witness generation split into the
// time it computes and the time it waits for its oracle callbacks (which read the stores and the node). A command returns its table; the
// host shows it next to the result so a phone run can be read without a debugger.
//
// Like the trace, the state lives on the worker's global: the module can be evaluated more than once (see worker.ts).

type Count = { n: number; ms: number }
type Phase = {
  label: string
  startedAt: number
  wallMs: number
  rpc: Record<string, Count>
  sync: Count
  anchor: Count
  acvm: { runs: number; wallMs: number; oracleMs: number; maxConcurrent: number }
  /** Node requests that failed and were sent again (see worker.ts `nodeFetch`), with the first error. */
  retries: { n: number; first?: string }
  /** The worker's event loop: the longest time a 100 ms timer fired late, and the total lateness over 250 ms. A phone that stalls here (a
   * synchronous job, a suspended WebView) makes every network answer look slow. */
  lag: { maxMs: number; stalls: number }
}

const shared = globalThis as unknown as { crispPerf?: { phases: Phase[]; active: number } }
const state = (shared.crispPerf ??= { phases: [], active: 0 })

const blank = (label: string): Phase => ({
  label,
  startedAt: performance.now(),
  wallMs: 0,
  rpc: {},
  sync: { n: 0, ms: 0 },
  anchor: { n: 0, ms: 0 },
  acvm: { runs: 0, wallMs: 0, oracleMs: 0, maxConcurrent: 0 },
  retries: { n: 0 },
  lag: { maxMs: 0, stalls: 0 },
})

const current = (): Phase => state.phases.at(-1) ?? (state.phases.push(blank('start')), state.phases.at(-1)!)

/** Starts a phase: closes the wall time of the one before. */
export function phase(label: string) {
  const last = state.phases.at(-1)
  if (last) last.wallMs = performance.now() - last.startedAt
  state.phases.push(blank(label))
  if (state.phases.length > 80) state.phases.shift()
}

export function recordRpc(method: string, ms: number) {
  const entry = (current().rpc[method] ??= { n: 0, ms: 0 })
  entry.n++
  entry.ms += ms
}
export function recordRetry(error: string) {
  const retries = current().retries
  retries.n++
  retries.first ??= error.slice(0, 160)
}

/** Starts the event loop lag sampler once per worker. */
const SAMPLE_MS = 100
export function startLagSampler(onStall?: (lateMs: number) => void) {
  const shared = globalThis as unknown as { crispLagSampler?: boolean }
  if (shared.crispLagSampler) return
  shared.crispLagSampler = true
  let expected = performance.now() + SAMPLE_MS
  setInterval(() => {
    const now = performance.now()
    const late = now - expected
    expected = now + SAMPLE_MS
    if (late < 50) return
    const lag = current().lag
    lag.maxMs = Math.max(lag.maxMs, late)
    if (late >= 250) lag.stalls++
    if (late >= 1000) onStall?.(late)
  }, SAMPLE_MS)
}

export function recordSync(kind: 'sync' | 'anchor', ms: number) {
  const entry = current()[kind]
  entry.n++
  entry.ms += ms
}
export function acvmStarted() {
  state.active++
  const acvm = current().acvm
  acvm.maxConcurrent = Math.max(acvm.maxConcurrent, state.active)
}
export function acvmEnded(wallMs: number, oracleMs: number) {
  state.active--
  const acvm = current().acvm
  acvm.runs++
  acvm.wallMs += wallMs
  acvm.oracleMs += oracleMs
}

/** A snapshot of the phases from index `from` on, in a form the host prints. */
export const perfMark = () => state.phases.length

export function perfSince(from: number) {
  const now = performance.now()
  return state.phases.slice(from).map((p) => {
    const rpcAll = Object.entries(p.rpc)
    const rpcMs = rpcAll.reduce((sum, [, c]) => sum + c.ms, 0)
    return {
      phase: p.label,
      wallMs: Math.round(p.wallMs || now - p.startedAt),
      rpc: { calls: rpcAll.reduce((sum, [, c]) => sum + c.n, 0), ms: Math.round(rpcMs), top: rpcAll.sort((a, b) => b[1].ms - a[1].ms).slice(0, 4).map(([m, c]) => `${m} ${c.n}x ${Math.round(c.ms)}ms`) },
      sync: { n: p.sync.n, ms: Math.round(p.sync.ms) },
      anchor: { n: p.anchor.n, ms: Math.round(p.anchor.ms) },
      retries: p.retries,
      lag: { maxMs: Math.round(p.lag.maxMs), stalls: p.lag.stalls },
      acvm: { runs: p.acvm.runs, wallMs: Math.round(p.acvm.wallMs), oracleMs: Math.round(p.acvm.oracleMs), cpuMs: Math.round(p.acvm.wallMs - p.acvm.oracleMs), maxConcurrent: p.acvm.maxConcurrent },
    }
  })
}
