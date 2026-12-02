//! Phase one of a ballot: `prepareBallot` / `prepareCircuitInputsImpl` of the SDK.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};

use anyhow::{anyhow, bail, Context, Result};
use num_bigint::BigUint;
use serde_json::{json, Value};
use zk_inputs::ZKInputsGenerator;

use crate::api::crisp::{BallotRequest, BfvKeyPair, Census, PreparedBallot, Preset, PresetParams};
use crate::census::{self, parse_big};

/// `MAX_MSG_NON_ZERO_COEFFS` of the SDK.
const MAX_MSG_NON_ZERO_COEFFS: usize = 50;
/// `MAX_VOTE_OPTIONS` of the SDK.
const MAX_VOTE_OPTIONS: usize = 10;
/// `Number.MAX_SAFE_INTEGER`
const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

/// One generator per preset: building it derives the encryption configuration.
pub(crate) fn generator(preset: Preset) -> Result<Arc<ZKInputsGenerator>> {
    static CACHE: LazyLock<Mutex<HashMap<Preset, Arc<ZKInputsGenerator>>>> = LazyLock::new(Default::default);

    if let Some(generator) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).get(&preset) {
        return Ok(generator.clone());
    }
    let generator = Arc::new(
        ZKInputsGenerator::from_preset_name(preset.name()).map_err(|e| anyhow!("BFV preset {}: {e}", preset.name()))?,
    );
    CACHE.lock().unwrap_or_else(|e| e.into_inner()).insert(preset, generator.clone());

    Ok(generator)
}

pub(crate) fn generate_bfv_keys(preset: Preset) -> Result<BfvKeyPair> {
    let (secret_key, public_key) = generator(preset)?.generate_keys().map_err(|e| anyhow!("generating BFV keys: {e}"))?;

    Ok(BfvKeyPair { secret_key, public_key })
}

pub(crate) fn preset_params(preset: Preset) -> Result<PresetParams> {
    let params = generator(preset)?.get_bfv_params();

    Ok(PresetParams {
        degree: params.degree() as u32,
        plaintext_modulus: params.plaintext(),
        moduli: params.moduli().to_vec(),
    })
}

fn hex_commitment(bytes: &[u8]) -> String {
    format!("0x{}", hex::encode(bytes))
}

pub(crate) fn committee_key_commitment(preset: Preset, public_key: &[u8]) -> Result<String> {
    let commitment = generator(preset)?
        .compute_public_key_commitment(public_key)
        .map_err(|e| anyhow!("committee key commitment: {e}"))?;

    Ok(hex_commitment(&commitment))
}

pub(crate) fn ciphertext_commitment(preset: Preset, ciphertext: &[u8]) -> Result<String> {
    let commitment = generator(preset)?
        .compute_ciphertext_commitment(ciphertext)
        .map_err(|e| anyhow!("ciphertext commitment: {e}"))?;

    Ok(hex_commitment(&commitment))
}

/// `encodeVote`: the coefficients, `degree` entries long.
fn encode_vote(vote: &[u64], degree: usize, plaintext_modulus: u64) -> Result<Vec<u64>> {
    let choices = vote.len();
    if choices < 2 {
        bail!("Vote must have at least two choices");
    }
    // The circuit asserts num_options <= MAX_OPTIONS, so a larger vote can never be proved.
    if choices > MAX_VOTE_OPTIONS {
        bail!("Number of choices ({choices}) exceeds MAX_VOTE_OPTIONS ({MAX_VOTE_OPTIONS})");
    }
    if degree < MAX_MSG_NON_ZERO_COEFFS {
        bail!("BFV degree ({degree}) must be at least MAX_MSG_NON_ZERO_COEFFS ({MAX_MSG_NON_ZERO_COEFFS})");
    }
    check_vote_weights(vote, plaintext_modulus)?;

    let mut coefficients = vote.to_vec();
    coefficients.resize(degree, 0);

    Ok(coefficients)
}

/// `checkVoteWeights`: a weight at or above `t` wraps around in the plaintext ring.
fn check_vote_weights(vote: &[u64], plaintext_modulus: u64) -> Result<()> {
    for (choice, &value) in vote.iter().enumerate() {
        if value > MAX_SAFE_INTEGER || value >= plaintext_modulus {
            bail!(
                "Vote value for choice {choice} must be a non-negative integer below the plaintext modulus ({plaintext_modulus})"
            );
        }
    }

    Ok(())
}

/// `validateVote`: the weights against the balance (or voting power).
fn validate_vote(vote: &[u64], balance: &BigUint, plaintext_modulus: u64) -> Result<()> {
    check_vote_weights(vote, plaintext_modulus)?;

    if vote.len() == 2 {
        // Binary: mutually exclusive.
        if vote.iter().filter(|&&v| v > 0).count() > 1 {
            bail!("Invalid vote: for 2 options, only one choice can be non-zero");
        }
        let voted = vote.iter().copied().find(|&v| v > 0).unwrap_or(0);
        if BigUint::from(voted) > *balance {
            bail!("Invalid vote: vote exceeds balance");
        }
    } else {
        // 3+ options: split allowed, total capped.
        let total: BigUint = vote.iter().map(|&v| BigUint::from(v)).sum();
        if total > *balance {
            bail!("Invalid vote: total votes ({total}) exceed balance ({balance})");
        }
    }

    Ok(())
}

pub(crate) fn prepare_ballot(req: BallotRequest) -> Result<PreparedBallot> {
    let generator = generator(req.preset)?;
    let params = generator.get_bfv_params();
    let (degree, plaintext_modulus) = (params.degree(), params.plaintext());

    let census_balance = match req.census {
        Census::Merkle => req.balance.as_deref().ok_or_else(|| anyhow!("a merkle ballot needs `balance`"))?,
        Census::Onchain => req.voting_power.as_deref().ok_or_else(|| anyhow!("an onchain ballot needs `voting_power`"))?,
    };
    let census_balance = parse_big(census_balance).context("balance / voting power")?;

    // `prepareBallot` validates a real vote against the balance; a mask carries no vote.
    if !req.is_mask_vote {
        validate_vote(&req.vote, &census_balance, plaintext_modulus)?;
    }

    let num_options = if req.is_mask_vote { req.num_options as usize } else { req.vote.len() };
    let vote = if req.is_mask_vote { vec![0; num_options] } else { req.vote.clone() };
    let encoded = encode_vote(&vote, degree, plaintext_modulus)?;

    // Checked before the encryption, which is the expensive step. Zero when there is nothing to extend, which is what the contract reads as `is_first_vote`.
    let parent_index_plus_one = match (&req.previous_ciphertext, req.previous_index) {
        (None, _) => 0,
        (Some(_), Some(index)) if index < MAX_SAFE_INTEGER => index + 1,
        (Some(_), other) => bail!(
            "previousCiphertext needs a non-negative safe integer previousIndex; got {other:?}. Pass the slot head as a pair."
        ),
    };

    // Only a mask adds to what the slot already holds. A vote replaces it, so a voter cannot have
    // their old ballot counted alongside the new one.
    let keep_previous = req.is_mask_vote && req.previous_ciphertext.is_some();

    let (encrypted_vote, inputs_json) = generator
        .generate_inputs(req.previous_ciphertext.as_deref(), &req.public_key, encoded, keep_previous)
        .map_err(|e| anyhow!("generating circuit inputs: {e}"))?;
    let mut inputs: Value = serde_json::from_str(&inputs_json).context("zk-inputs returned invalid JSON")?;
    let object = inputs.as_object_mut().ok_or_else(|| anyhow!("zk-inputs returned a non-object"))?;

    object.insert("slot_address".into(), json!(req.slot_address.to_lowercase()));
    object.insert("is_first_vote".into(), json!(req.previous_ciphertext.is_none()));
    object.insert("is_mask_vote".into(), json!(req.is_mask_vote));
    object.insert("num_options".into(), json!(num_options.to_string()));

    match req.census {
        Census::Onchain => {
            object.insert("voting_power".into(), json!(census_balance.to_string()));
        }
        Census::Merkle => {
            let proof = census::generate_merkle_proof(&census_balance, &req.slot_address, &req.merkle_leaves)?;
            object.insert("balance".into(), json!(census_balance.to_string()));
            object.insert("merkle_root".into(), json!(proof.root.to_string()));
            object.insert("merkle_proof_length".into(), json!(proof.length.to_string()));
            object.insert("merkle_proof_indices".into(), json!(proof.indices));
            object.insert(
                "merkle_proof_siblings".into(),
                Value::Array(proof.siblings.iter().map(|s| json!(s.to_string())).collect()),
            );
        }
    }

    // The commitment to `encrypted_vote`: the circuit returns the same value as
    // `final_ct_commitment`, and the ballot digest is built over it.
    let sum_ct_commitment = object
        .get("sum_ct_commitment")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("zk-inputs returned no sum_ct_commitment"))?;
    let ct_commitment = format!("0x{:0>64}", parse_big(sum_ct_commitment)?.to_str_radix(16));

    Ok(PreparedBallot {
        inputs_json: serde_json::to_string(&inputs)?,
        encrypted_vote,
        ct_commitment,
        parent_index_plus_one,
        census: req.census,
    })
}
