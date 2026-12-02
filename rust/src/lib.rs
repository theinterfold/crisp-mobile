//! Native CRISP ballot core.
//!
//! Builds exactly what the `@crisp-e3/sdk` 0.29.0 TypeScript SDK builds (BFV encryption inputs,
//! Noir witnesses, Barretenberg proofs) so the proofs verify against the same verifiers. The
//! FRB-facing API is in [`api::crisp`]; everything else is internal.

pub mod api;

mod bbapi;
mod bench;
mod frb_generated;
mod census;
mod circuits;
mod ethereum;
mod prepare;
mod prover;
mod signing;
mod sysinfo;
mod witness;

#[cfg(test)]
mod tests;
