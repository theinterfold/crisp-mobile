//! Proving: SRS, verification-key cache, base proofs and the fold.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Instant;

use anyhow::{anyhow, bail, Context, Result};
use noir_rs::barretenberg::api::{self, circuit_prove, circuit_verify};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::api::crisp::{BaseProofs, Census, FullProof, Preset, ProofArtifacts, ProofStage, Timings};
use crate::circuits::{self, CircuitKey, Kind};
use crate::witness;

/// The fold and the secure circuits are 2^21 gates (dyadic), so proving needs 2^21 points.
const SRS_GATES: u32 = 1 << 21;

/// Barretenberg keeps process-global state (SRS, thread pool, memory configuration), so calls into
/// it are serialized.
static BB_LOCK: Mutex<()> = Mutex::new(());
static SRS_READY: AtomicBool = AtomicBool::new(false);

pub(crate) fn bb_lock() -> std::sync::MutexGuard<'static, ()> {
    BB_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

pub(crate) fn init_srs(srs_path: Option<&str>) -> Result<u32> {
    let _guard = bb_lock();
    let points = noir_rs::barretenberg::srs::setup_srs(SRS_GATES, srs_path).map_err(|e| anyhow!(e))?;
    SRS_READY.store(true, Ordering::SeqCst);

    Ok(points)
}

pub(crate) fn set_low_memory_mode(enabled: bool) {
    let _guard = bb_lock();
    api::configure_memory(enabled, None);
}

/// Proving before `init_srs` downloads the SRS rather than failing deep inside Barretenberg.
fn ensure_srs() -> Result<()> {
    if SRS_READY.load(Ordering::SeqCst) {
        return Ok(());
    }

    init_srs(None).map(|_| ())
}

fn ms(start: Instant) -> u64 {
    start.elapsed().as_millis() as u64
}

fn hex32(bytes: &[u8]) -> String {
    format!("0x{}", hex::encode(bytes))
}

fn unhex(value: &str) -> Result<Vec<u8>> {
    hex::decode(value.strip_prefix("0x").unwrap_or(value)).with_context(|| format!("invalid hex {value:?}"))
}

/// A verification key as `circuits/<stem>.vk.json` stores it: the bytes Barretenberg takes, the
/// fields the fold circuit takes, and the key hash.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct VkFile {
    pub bytes: String,
    pub fields: Vec<String>,
    pub hash: String,
}

struct Vk {
    bytes: Vec<u8>,
    fields: Vec<String>,
    hash: String,
}

/// Computes the verification key of `key` with Barretenberg. For secure-8192 this takes 3 to 5 s
/// and gigabytes of memory, so the app ships the keys precomputed; the `vk_files_match_circuits`
/// test checks them and regenerates them with this.
#[cfg(test)]
pub(crate) fn compute_vk(key: CircuitKey) -> Result<VkFile> {
    use noir_rs::barretenberg::api::circuit_compute_vk;

    ensure_srs()?;
    let circuit = circuits::load(key)?;
    let _guard = bb_lock();
    let response = circuit_compute_vk(&circuit.acir, &key.settings()).map_err(|e| anyhow!(e))?;

    Ok(VkFile {
        bytes: hex32(&response.bytes),
        fields: response.fields.iter().map(|f| hex32(f)).collect(),
        hash: hex32(&response.hash),
    })
}

/// The verification key of `key`, parsed from the embedded file once per process.
fn verification_key(key: CircuitKey) -> Result<Arc<Vk>> {
    static CACHE: LazyLock<Mutex<HashMap<CircuitKey, Arc<Vk>>>> = LazyLock::new(Default::default);

    if let Some(vk) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return Ok(vk.clone());
    }
    let file: VkFile = serde_json::from_str(circuits::embedded_vk(key))
        .with_context(|| format!("parsing the {} verification key", key.label()))?;
    let vk = Arc::new(Vk { bytes: unhex(&file.bytes)?, fields: file.fields, hash: file.hash });
    CACHE.lock().unwrap_or_else(|e| e.into_inner()).insert(key, vk.clone());

    Ok(vk)
}

struct Step {
    artifacts: ProofArtifacts,
    returns: Vec<String>,
    witness_ms: u64,
    prove_ms: u64,
}

/// Reports each step of a proof to the caller.
pub(crate) type Progress<'a> = &'a (dyn Fn(ProofStage) + Sync);

fn stage(key: CircuitKey, proving: bool) -> ProofStage {
    match (key.kind, proving) {
        (Kind::Encryption, false) => ProofStage::WitnessEncryption,
        (Kind::Encryption, true) => ProofStage::ProveEncryption,
        (Kind::Ballot, false) => ProofStage::WitnessBallot,
        (Kind::Ballot, true) => ProofStage::ProveBallot,
        (Kind::Fold, false) => ProofStage::WitnessFold,
        (Kind::Fold, true) => ProofStage::ProveFold,
    }
}

/// Solve and prove one circuit.
fn run_circuit(key: CircuitKey, inputs_json: &str, want_returns: bool, progress: Progress) -> Result<Step> {
    let circuit = circuits::load(key)?;
    let vk = verification_key(key)?;

    progress(stage(key, false));
    let start = Instant::now();
    let solved = witness::generate(&circuit, inputs_json, want_returns)
        .with_context(|| format!("{} witness", key.label()))?;
    let witness_ms = ms(start);
    progress(stage(key, true));

    let start = Instant::now();
    let response = {
        let _guard = bb_lock();
        circuit_prove(&circuit.acir, &solved.serialized, &vk.bytes, &key.settings())
            .map_err(|e| anyhow!(e))
            .with_context(|| format!("{} proof", key.label()))?
    };
    let prove_ms = ms(start);

    let artifacts = ProofArtifacts {
        proof: response.proof.concat(),
        proof_fields: response.proof.iter().map(|f| hex32(f)).collect(),
        public_inputs: response.public_inputs.iter().map(|f| hex32(f)).collect(),
        vk_fields: vk.fields.clone(),
        vk_hash: vk.hash.clone(),
    };

    Ok(Step { artifacts, returns: solved.returns, witness_ms, prove_ms })
}

struct Base {
    encryption: Step,
    ballot: Step,
}

fn run_base(preset: Preset, census: Census, inputs_json: &str, want_ballot_returns: bool, progress: Progress) -> Result<Base> {
    ensure_srs()?;
    let encryption = run_circuit(CircuitKey::encryption(preset), inputs_json, false, progress)?;
    let ballot = run_circuit(CircuitKey::ballot(preset, census), inputs_json, want_ballot_returns, progress)?;

    Ok(Base { encryption, ballot })
}

fn base_timings(base: &Base) -> Timings {
    Timings {
        witness_encryption_ms: base.encryption.witness_ms,
        witness_ballot_ms: base.ballot.witness_ms,
        prove_encryption_ms: base.encryption.prove_ms,
        prove_ballot_ms: base.ballot.prove_ms,
        ..Timings::default()
    }
}

pub(crate) fn prove_base(preset: Preset, census: Census, inputs_json: &str) -> Result<BaseProofs> {
    let start = Instant::now();
    let base = run_base(preset, census, inputs_json, false, &|_| {})?;
    let mut timings = base_timings(&base);
    timings.total_ms = ms(start);

    Ok(BaseProofs { encryption: base.encryption.artifacts, ballot: base.ballot.artifacts, timings })
}

/// The inputs of the fold circuit, exactly as `generateProof` of the SDK builds them.
fn fold_inputs(census: Census, inputs_json: &str, base: &Base) -> Result<String> {
    let inputs: Value = serde_json::from_str(inputs_json).context("ballot inputs are not valid JSON")?;
    let get = |name: &str| inputs.get(name).cloned().ok_or_else(|| anyhow!("ballot inputs have no {name}"));
    let [final_ct_commitment, ct_commitment, k1_commitment] = base.ballot.returns.as_slice() else {
        bail!("the ballot circuit returned {} values, expected 3", base.ballot.returns.len());
    };
    let (encryption, ballot) = (&base.encryption.artifacts, &base.ballot.artifacts);

    let mut fold = json!({
        "user_data_encryption_verification_key": encryption.vk_fields,
        "user_data_encryption_proof": encryption.proof_fields,
        "user_data_encryption_public_inputs": encryption.public_inputs,
        "user_data_encryption_key_hash": encryption.vk_hash,
        "crisp_verification_key": ballot.vk_fields,
        "crisp_proof": ballot.proof_fields,
        "crisp_key_hash": ballot.vk_hash,
        "prev_ct_commitment": get("prev_ct_commitment")?,
        "digest_hi": get("digest_hi")?,
        "digest_lo": get("digest_lo")?,
        "slot_address": get("slot_address")?,
        "is_first_vote": get("is_first_vote")?,
        "num_options": get("num_options")?,
        "final_ct_commitment": final_ct_commitment,
        "ct_commitment": ct_commitment,
        "k1_commitment": k1_commitment,
    });
    // Position 4 of the public inputs, and the only slot the two stacks disagree on.
    let (name, value) = match census {
        Census::Onchain => ("voting_power", get("voting_power")?),
        Census::Merkle => ("merkle_root", get("merkle_root")?),
    };
    fold[name] = value;

    Ok(serde_json::to_string(&fold)?)
}

pub(crate) fn prove_full(preset: Preset, census: Census, inputs_json: &str) -> Result<FullProof> {
    prove_full_with(preset, census, inputs_json, &|_| {})
}

pub(crate) fn prove_full_with(preset: Preset, census: Census, inputs_json: &str, progress: Progress) -> Result<FullProof> {
    let start = Instant::now();
    let base = run_base(preset, census, inputs_json, true, progress)?;
    let mut timings = base_timings(&base);

    let fold_json = fold_inputs(census, inputs_json, &base)?;
    let fold = run_circuit(CircuitKey::fold(census), &fold_json, false, progress)?;
    timings.witness_fold_ms = fold.witness_ms;
    timings.prove_fold_ms = fold.prove_ms;
    timings.total_ms = ms(start);

    Ok(FullProof {
        encryption: base.encryption.artifacts,
        ballot: base.ballot.artifacts,
        fold_proof: fold.artifacts.proof,
        fold_public_inputs: fold.artifacts.public_inputs,
        timings,
    })
}

fn verify_with(key: CircuitKey, public_inputs: &[String], proof_fields: &[String]) -> Result<bool> {
    let vk = verification_key(key)?;
    let public_inputs = public_inputs.iter().map(|f| unhex(f)).collect::<Result<Vec<_>>>()?;
    let proof = proof_fields.iter().map(|f| unhex(f)).collect::<Result<Vec<_>>>()?;
    let _guard = bb_lock();

    circuit_verify(&vk.bytes, public_inputs, proof, &key.settings()).map_err(|e| anyhow!(e))
}

pub(crate) fn verify_base(preset: Preset, census: Census, encryption: &ProofArtifacts, ballot: &ProofArtifacts) -> Result<bool> {
    ensure_srs()?;

    Ok(verify_with(CircuitKey::encryption(preset), &encryption.public_inputs, &encryption.proof_fields)?
        && verify_with(CircuitKey::ballot(preset, census), &ballot.public_inputs, &ballot.proof_fields)?)
}

pub(crate) fn verify_fold(census: Census, proof: &[u8], public_inputs: &[String]) -> Result<bool> {
    ensure_srs()?;
    if proof.len() % 32 != 0 {
        bail!("fold proof length {} is not a multiple of 32", proof.len());
    }
    let fields: Vec<String> = proof.chunks(32).map(hex32).collect();

    verify_with(CircuitKey::fold(census), public_inputs, &fields)
}
