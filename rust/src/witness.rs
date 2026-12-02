//! Native witness generation: JSON inputs -> ABI encoding -> ACVM execution -> the serialized
//! witness stack Barretenberg takes.

use anyhow::{anyhow, Context, Result};
use bn254_blackbox_solver::Bn254BlackBoxSolver;
use nargo::foreign_calls::default::DefaultForeignCallBuilder;
use nargo::ops::execute_program;
use noir_rs::acir::native_types::{Witness, WitnessStack};
use noir_rs::{AcirField, FieldElement};
use noirc_abi::input_parser::Format;

use crate::circuits::Circuit;

pub(crate) struct SolvedWitness {
    /// The uncompressed serialized witness stack.
    pub serialized: Vec<u8>,
    /// The circuit's return values as `0x` hex fields. Empty unless asked for.
    pub returns: Vec<String>,
}

/// Execute `circuit` for `inputs_json`. Keys the ABI does not name are ignored, so the full ballot
/// inputs can be passed to any circuit.
pub(crate) fn solve(circuit: &Circuit, inputs_json: &str) -> Result<WitnessStack<FieldElement>> {
    let input_map = Format::Json
        .parse(inputs_json, &circuit.abi)
        .map_err(|e| anyhow!("encoding circuit inputs: {e}"))?;
    let initial = circuit
        .abi
        .encode(&input_map, None)
        .map_err(|e| anyhow!("encoding circuit inputs: {e}"))?;
    drop(input_map);

    let solver = Bn254BlackBoxSolver::default();
    let mut foreign_calls = DefaultForeignCallBuilder::default().build();
    execute_program(&circuit.program, initial, &solver, &mut foreign_calls).map_err(|e| anyhow!("executing circuit: {e}"))
}

/// [`solve`] and serialize the witness stack the way Barretenberg takes it.
pub(crate) fn generate(circuit: &Circuit, inputs_json: &str, want_returns: bool) -> Result<SolvedWitness> {
    let stack = solve(circuit, inputs_json)?;

    let mut returns = Vec::new();
    if want_returns {
        if let Some(return_type) = &circuit.abi.return_type {
            // The return values follow the parameters in the main function's witness map.
            let mut probe = stack.clone();
            let main = std::iter::from_fn(|| probe.pop())
                .find(|item| item.index == 0)
                .ok_or_else(|| anyhow!("witness stack has no main function"))?;
            let start = circuit.abi.field_count();
            for i in 0..return_type.abi_type.field_count() {
                let value = main
                    .witness
                    .get(&Witness(start + i))
                    .ok_or_else(|| anyhow!("return value {i} missing from the solved witness"))?;
                returns.push(format!("0x{}", value.to_hex()));
            }
        }
    }

    let serialized = noir_rs::witness::serialize_witness(stack).map_err(|e| anyhow!(e)).context("serializing witness")?;

    Ok(SolvedWitness { serialized, returns })
}

