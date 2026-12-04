// SPDX-License-Identifier: LGPL-3.0-only
//
// Stands in for `@aztec-foundation/noir-acvm_js` (see vite.config.ts) and forwards to it, with one addition: a failure of the ACVM
// (the witness generation of every circuit the PXE runs) or of one of its foreign-call (oracle) callbacks that is not an `Error` becomes
// one, naming the circuit, how long it ran and the oracle it was in. The PXE's own handler would otherwise crash on a `null`
// rejection ("null is not an object (evaluating 'e.name')") and hide it; the worker's trace (trace.ts) records the same for the report.
import * as real from '../node_modules/@aztec-foundation/noir-acvm_js/web/acvm_js.js'
import { acvmEnded, acvmStarted } from './perf'
import { describeThrown, mark } from './trace'

export * from '../node_modules/@aztec-foundation/noir-acvm_js/web/acvm_js.js'
export { default } from '../node_modules/@aztec-foundation/noir-acvm_js/web/acvm_js.js'

type ForeignCallHandler = (name: string, args: unknown[]) => unknown
type Execute = (program: Uint8Array, initialWitness: unknown, handler: ForeignCallHandler) => Promise<unknown>

function guarded(label: string, execute: Execute): Execute {
  return async (program, initialWitness, handler) => {
    const started = performance.now()
    let oracle = 'none'
    let oracleMs = 0
    acvmStarted()
    const nameOracleFailure = (value: unknown, name: string) =>
      value instanceof Error ? value : new Error(`Oracle ${name} rejected with ${describeThrown(value)}`)
    const watched: ForeignCallHandler = (name, args) => {
      oracle = name
      const asked = performance.now()
      let result: unknown
      try {
        result = handler(name, args)
      } catch (error) {
        oracleMs += performance.now() - asked
        throw nameOracleFailure(error, name)
      }
      if (result && typeof (result as Promise<unknown>).then === 'function') {
        return (result as Promise<unknown>).then(
          (value) => {
            oracleMs += performance.now() - asked
            return value
          },
          (error) => {
            oracleMs += performance.now() - asked
            throw nameOracleFailure(error, name)
          },
        )
      }
      oracleMs += performance.now() - asked
      return result
    }
    try {
      const result = await execute(program, initialWitness, watched)
      const ms = performance.now() - started
      acvmEnded(ms, oracleMs)
      if (ms > 2000) mark(`acvm ${label} ${program.length} B took ${Math.round(ms)} ms (${Math.round(oracleMs)} ms in oracles)`)
      return result
    } catch (error) {
      acvmEnded(performance.now() - started, oracleMs)
      mark(`acvm ${label} ${program.length} B failed after ${Math.round(performance.now() - started)} ms, last oracle ${oracle}`)
      if (error instanceof Error) throw error
      throw new Error(`The ACVM (${label}, ${program.length} B circuit) rejected with ${describeThrown(error)} after ${Math.round(performance.now() - started)} ms, last oracle ${oracle}`)
    }
  }
}

export const executeCircuit = guarded('executeCircuit', real.executeCircuit as Execute) as typeof real.executeCircuit
export const executeCircuitWithReturnWitness = guarded('executeCircuitWithReturnWitness', real.executeCircuitWithReturnWitness as Execute) as typeof real.executeCircuitWithReturnWitness
export const executeProgram = guarded('executeProgram', real.executeProgram as Execute) as typeof real.executeProgram
