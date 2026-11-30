//! End-to-end benchmark: a fresh voter and committee key, one ballot per run.

use std::time::Instant;

use anyhow::{bail, Result};
use k256::ecdsa::SigningKey;
use num_bigint::BigUint;
use rand::RngCore;
use serde_json::{json, Value};

use crate::api::crisp::{BallotRequest, Census, ProofMode, Timings};
use crate::{census, prepare, prover, signing, sysinfo};

/// Votes and balances are fixed: only the cost of the steps matters.
const BALANCE: u64 = 100;
const CENSUS_SIZE: usize = 16;

fn ms(start: Instant) -> u64 {
    start.elapsed().as_millis() as u64
}

fn random_bytes<const N: usize>() -> [u8; N] {
    let mut bytes = [0u8; N];
    rand::rng().fill_bytes(&mut bytes);

    bytes
}

fn random_key() -> Result<SigningKey> {
    loop {
        // Rejects the (astronomically unlikely) out-of-range scalars.
        if let Ok(key) = SigningKey::from_slice(&random_bytes::<32>()) {
            return Ok(key);
        }
    }
}

fn timings_json(t: &Timings) -> Value {
    json!({
        "witness_encryption_ms": t.witness_encryption_ms,
        "witness_ballot_ms": t.witness_ballot_ms,
        "witness_fold_ms": t.witness_fold_ms,
        "vk_encryption_ms": t.vk_encryption_ms,
        "vk_ballot_ms": t.vk_ballot_ms,
        "vk_fold_ms": t.vk_fold_ms,
        "prove_encryption_ms": t.prove_encryption_ms,
        "prove_ballot_ms": t.prove_ballot_ms,
        "prove_fold_ms": t.prove_fold_ms,
        "prove_total_ms": t.total_ms,
    })
}

/// `keccak256(ct_commitment || e3_id)` as in the SDK tests, with `e3_id = (1 << 200) + 7`.
fn ballot_digest(ct_commitment: &str) -> Result<String> {
    let commitment = hex::decode(ct_commitment.trim_start_matches("0x"))?;
    let e3_id: BigUint = (BigUint::from(1u8) << 200usize) + BigUint::from(7u8);
    let e3_bytes = e3_id.to_bytes_be();
    let mut data = commitment;
    data.extend(std::iter::repeat(0u8).take(32 - e3_bytes.len()));
    data.extend(e3_bytes);

    Ok(format!("0x{}", hex::encode(signing::keccak256(&data))))
}

pub(crate) fn run(
    preset: crate::api::crisp::Preset,
    census: Census,
    mode: ProofMode,
    runs: u32,
    srs_path: Option<&str>,
) -> Result<String> {
    if runs == 0 {
        bail!("runs must be at least 1");
    }

    let start = Instant::now();
    let srs_points = prover::init_srs(srs_path)?;
    let srs_ms = ms(start);

    let start = Instant::now();
    let committee = prepare::generate_bfv_keys(preset)?;
    let keygen_ms = ms(start);

    let mut reports = Vec::new();
    for run in 1..=runs {
        let voter = random_key()?;
        let slot_address = signing::address_of(&voter);

        let mut merkle_leaves = Vec::new();
        if census == Census::Merkle {
            for _ in 0..CENSUS_SIZE - 1 {
                let address = format!("0x{}", hex::encode(random_bytes::<20>()));
                merkle_leaves.push(census::hash_leaf(&address, &BigUint::from(1 + random_bytes::<1>()[0] as u64))?.to_string());
            }
            // The voter's leaf at a random position.
            let position = random_bytes::<1>()[0] as usize % CENSUS_SIZE;
            merkle_leaves.insert(position, census::hash_leaf(&slot_address, &BigUint::from(BALANCE))?.to_string());
        }

        let total = Instant::now();

        let start = Instant::now();
        let prepared = prepare::prepare_ballot(BallotRequest {
            preset,
            census,
            public_key: committee.public_key.clone(),
            slot_address: slot_address.clone(),
            vote: vec![10, 0],
            is_mask_vote: false,
            num_options: 2,
            previous_ciphertext: None,
            previous_index: None,
            balance: (census == Census::Merkle).then(|| BALANCE.to_string()),
            merkle_leaves,
            voting_power: (census == Census::Onchain).then(|| BALANCE.to_string()),
        })?;
        let prepare_ms = ms(start);

        let start = Instant::now();
        let digest = ballot_digest(&prepared.ct_commitment)?;
        let signature = signing::sign_ballot(&voter.to_bytes(), &digest)?;
        let inputs = signing::attach_signature(&prepared.inputs_json, &digest, &signature)?;
        let sign_attach_ms = ms(start);

        let timings = match mode {
            ProofMode::Base => prover::prove_base(preset, census, &inputs)?.timings,
            ProofMode::Full => prover::prove_full(preset, census, &inputs)?.timings,
        };

        reports.push(json!({
            "run": run,
            "cold": run == 1,
            "prepare_ms": prepare_ms,
            "sign_attach_ms": sign_attach_ms,
            "steps": timings_json(&timings),
            "total_ms": ms(total),
            "peak_rss_bytes": sysinfo::peak_rss_bytes(),
        }));
    }

    let report = json!({
        "preset": preset.name(),
        "census": census.name(),
        "mode": match mode { ProofMode::Base => "base", ProofMode::Full => "full" },
        "runs": runs,
        "threads": std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1),
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "srs_points": srs_points,
        "srs_init_ms": srs_ms,
        "committee_keygen_ms": keygen_ms,
        "peak_rss_bytes": sysinfo::peak_rss_bytes(),
        "results": reports,
    });

    Ok(serde_json::to_string_pretty(&report)?)
}
