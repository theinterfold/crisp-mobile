//! The flutter_rust_bridge-facing API of the native CRISP core.
//!
//! Only owned, FRB-friendly types appear here. The implementation lives in the sibling modules of
//! the crate; this file declares the types and forwards to them.
//!
//! Typical flow of a ballot (mirrors `@crisp-e3/sdk`):
//!
//! 1. [`init_srs`] once per process.
//! 2. [`prepare_ballot`] encrypts the vote and builds every circuit input that does not depend on
//!    the signature; its `ct_commitment` is what `CRISPProgram.ballotDigest` takes.
//! 3. [`sign_ballot`] (or an external signer) signs the digest, [`attach_signature`] adds it.
//! 4. [`prove_base`] (Aztec: encryption + ballot proofs) or [`prove_full`] (Ethereum: plus fold).

use anyhow::Result;

use crate::frb_generated::StreamSink;

/// Which BFV parameter set (and therefore which compiled circuits) a ballot uses.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Preset {
    Insecure64,
    Secure8192,
}

/// How a round proves voter eligibility: a Merkle proof over a census, or the on-chain voting power.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Census {
    Merkle,
    Onchain,
}

/// What [`bench`] proves: the two base circuits, or the base circuits plus the fold.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ProofMode {
    Base,
    Full,
}

/// A BFV key pair in the serialization `zk-inputs` uses (secret key: bincode of the coefficients).
#[derive(Clone, Debug)]
pub struct BfvKeyPair {
    pub secret_key: Vec<u8>,
    pub public_key: Vec<u8>,
}

/// Everything needed to encrypt a ballot before the voter has signed anything
/// (`PrepareBallotInputs` of the SDK).
#[derive(Clone, Debug)]
pub struct BallotRequest {
    pub preset: Preset,
    pub census: Census,
    /// The committee BFV public key.
    pub public_key: Vec<u8>,
    /// The voter's slot address (`0x…`); lowercased before it enters the circuit inputs.
    pub slot_address: String,
    /// One weight per option. Ignored for a mask, where `num_options` is read instead.
    pub vote: Vec<u64>,
    pub is_mask_vote: bool,
    /// Number of options; read for a mask, where there is no vote to take a length from.
    pub num_options: u32,
    /// The ciphertext currently in the slot, when it is not empty.
    pub previous_ciphertext: Option<Vec<u8>>,
    /// The tree index of `previous_ciphertext`. Required when `previous_ciphertext` is set.
    pub previous_index: Option<u64>,
    /// `Merkle`: the voter's balance as a decimal string.
    pub balance: Option<String>,
    /// `Merkle`: the census leaves (`0x…` hex, 64 unprefixed hex digits, or decimal).
    pub merkle_leaves: Vec<String>,
    /// `Onchain`: the voting power as a decimal string.
    pub voting_power: Option<String>,
}

/// A ballot that is encrypted but not yet signed (`PreparedBallot` of the SDK).
#[derive(Clone, Debug)]
pub struct PreparedBallot {
    /// The partial circuit inputs, as the JSON the circuits' ABIs are encoded from.
    pub inputs_json: String,
    /// The ciphertext to publish.
    pub encrypted_vote: Vec<u8>,
    /// `0x` + 64 hex digits: the commitment to `encrypted_vote`, to pass to `CRISPProgram.ballotDigest`.
    pub ct_commitment: String,
    /// Zero when there is nothing to extend, otherwise the parent's tree index plus one.
    pub parent_index_plus_one: u64,
    pub census: Census,
}

/// One Barretenberg proof with everything a recursive verifier takes.
#[derive(Clone, Debug)]
pub struct ProofArtifacts {
    pub proof: Vec<u8>,
    /// `proof` as 32-byte fields, each `0x` + 64 hex digits.
    pub proof_fields: Vec<String>,
    /// Public inputs, each `0x` + 64 hex digits.
    pub public_inputs: Vec<String>,
    /// The verification key as fields, each `0x` + 64 hex digits.
    pub vk_fields: Vec<String>,
    /// `0x` + 64 hex digits.
    pub vk_hash: String,
}

/// Wall-clock time of each step in milliseconds. Steps that did not run are zero. Verification keys
/// are precomputed and embedded, so no step computes one.
#[derive(Clone, Debug, Default)]
pub struct Timings {
    pub witness_encryption_ms: u64,
    pub witness_ballot_ms: u64,
    pub witness_fold_ms: u64,
    pub prove_encryption_ms: u64,
    pub prove_ballot_ms: u64,
    pub prove_fold_ms: u64,
    pub total_ms: u64,
}

/// The two base proofs (`noir-recursive-no-zk`), for a verifier that checks both itself.
#[derive(Clone, Debug)]
pub struct BaseProofs {
    pub encryption: ProofArtifacts,
    pub ballot: ProofArtifacts,
    pub timings: Timings,
}

/// The base proofs plus the fold proof (`evm`: keccak, zero-knowledge) that L1 verifies.
#[derive(Clone, Debug)]
pub struct FullProof {
    pub encryption: ProofArtifacts,
    pub ballot: ProofArtifacts,
    /// The fold proof bytes.
    pub fold_proof: Vec<u8>,
    /// The fold's public inputs, each `0x` + 64 hex digits.
    pub fold_public_inputs: Vec<String>,
    pub timings: Timings,
}

/// Initialize the process-wide SRS with 2^21 + 1 points (what the fold and the secure circuits
/// need). Barretenberg honors only the first initialization of a process, so this sizes it once for
/// the largest circuit; later calls are no-ops.
///
/// With `srs_path` set, reads that `.dat` file (the first `(2^21 + 1) * 64` bytes of
/// `https://crs.aztec.network/g1.dat`); otherwise downloads the points. Returns the point count.
pub fn init_srs(srs_path: Option<String>) -> Result<u32> {
    crate::prover::init_srs(srs_path.as_deref())
}

/// Turn Barretenberg's file-backed polynomial storage on or off. Slower (about 2x) but uses far
/// less RAM. Call before proving.
pub fn set_low_memory_mode(enabled: bool) {
    crate::prover::set_low_memory_mode(enabled)
}

/// Generate a committee-style BFV key pair for `preset` (bench and test helper).
pub fn generate_bfv_keys(preset: Preset) -> Result<BfvKeyPair> {
    crate::prepare::generate_bfv_keys(preset)
}

/// Phase one of a ballot: encrypt the vote and build every circuit input that does not depend on
/// the signature. Mirrors `prepareBallot` / `prepareCircuitInputsImpl` of the SDK.
pub fn prepare_ballot(req: BallotRequest) -> Result<PreparedBallot> {
    crate::prepare::prepare_ballot(req)
}

/// The placeholder signature a mask carries (`MASK_SIGNATURE` of the SDK).
pub fn mask_signature() -> String {
    crate::signing::MASK_SIGNATURE.to_string()
}

/// Sign a 32-byte digest (`0x` + 64 hex digits) with a secp256k1 private key, raw (no prefix, no
/// further hashing), as viem's `sign({ hash, privateKey, to: 'hex' })`. Returns `0x` + `r || s || v`
/// with `v` in {27, 28}.
pub fn sign_ballot(private_key: Vec<u8>, digest_hex: String) -> Result<String> {
    crate::signing::sign_ballot(&private_key, &digest_hex)
}

/// Phase two of a ballot: attach the signed digest to the prepared inputs (`attachSignatureImpl`).
/// Recovers the signer's public key from the signature over the digest. Returns the complete
/// circuit inputs JSON.
pub fn attach_signature(
    prepared_inputs_json: String,
    digest_hex: String,
    signature_hex: String,
) -> Result<String> {
    crate::signing::attach_signature(&prepared_inputs_json, &digest_hex, &signature_hex)
}

/// Prove the two base circuits of a ballot: `user_data_encryption` and the ballot circuit, both
/// UltraHonk with poseidon2 and no zero-knowledge (`noir-recursive-no-zk`).
pub fn prove_base(preset: Preset, census: Census, inputs_json: String) -> Result<BaseProofs> {
    crate::prover::prove_base(preset, census, &inputs_json)
}

/// Prove the base circuits and then the fold (UltraHonk with keccak and zero-knowledge, `evm`).
pub fn prove_full(preset: Preset, census: Census, inputs_json: String) -> Result<FullProof> {
    crate::prover::prove_full(preset, census, &inputs_json)
}

/// Verify the two base proofs against their circuits' verification keys.
pub fn verify_base_proofs(preset: Preset, census: Census, proofs: BaseProofs) -> Result<bool> {
    crate::prover::verify_base(preset, census, &proofs.encryption, &proofs.ballot)
}

/// Verify a fold proof (keccak, zero-knowledge) against the fold circuit's verification key.
pub fn verify_fold_proof(
    census: Census,
    fold_proof: Vec<u8>,
    fold_public_inputs: Vec<String>,
) -> Result<bool> {
    crate::prover::verify_fold(census, &fold_proof, &fold_public_inputs)
}

/// End-to-end benchmark on a fresh random voter and a fresh committee key (`e3_id` is
/// `(1 << 200) + 7`, the digest is `keccak256(ct_commitment || e3_id)` as in the SDK tests).
///
/// Runs prepare, sign, attach and prove `runs` times (the first run is cold) and returns a JSON
/// report with per-step and per-run timings, the thread count and the peak resident set size when
/// available. Used by `examples/bench.rs` and `scripts/android-bench.sh`; not part of the app.
#[flutter_rust_bridge::frb(ignore)]
pub fn bench(
    preset: Preset,
    census: Census,
    mode: ProofMode,
    runs: u32,
    srs_path: Option<String>,
) -> Result<String> {
    crate::bench::run(preset, census, mode, runs, srs_path.as_deref())
}

/// A voter's secp256k1 key: 32 secret bytes and the Ethereum address derived from them.
#[derive(Clone, Debug)]
pub struct VoterKey {
    pub private_key: Vec<u8>,
    /// `0x` + 40 lowercase hex digits.
    pub address: String,
}

/// A fresh voter key from the OS random source. The app keeps `private_key` in the OS keystore.
pub fn generate_voter_key() -> Result<VoterKey> {
    let (private_key, address) = crate::signing::generate_voter_key()?;

    Ok(VoterKey { private_key, address })
}

/// The address (`0x` + 40 lowercase hex digits) of a 32-byte secp256k1 private key.
pub fn voter_address(private_key: Vec<u8>) -> Result<String> {
    crate::signing::address_of_private_key(&private_key)
}

/// One step of [`prove_full_with_progress`], reported as it starts.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProofStage {
    WitnessEncryption,
    ProveEncryption,
    WitnessBallot,
    ProveBallot,
    WitnessFold,
    ProveFold,
}

/// What [`prove_full_with_progress`] streams: a step that just started, or the finished proof.
/// Exactly one field is set.
#[derive(Clone, Debug)]
pub struct ProofEvent {
    pub stage: Option<ProofStage>,
    pub proof: Option<FullProof>,
}

/// [`prove_full`] as a stream: an event with `stage` set as each witness and proof step starts, then
/// one with `proof` set. A failure ends the stream with an error.
pub fn prove_full_with_progress(
    preset: Preset,
    census: Census,
    inputs_json: String,
    progress: StreamSink<ProofEvent>,
) -> Result<()> {
    let proof = crate::prover::prove_full_with(preset, census, &inputs_json, &|stage| {
        // A closed stream means the app stopped listening; the proof still completes.
        let _ = progress.add(ProofEvent { stage: Some(stage), proof: None });
    })?;
    let _ = progress.add(ProofEvent { stage: None, proof: Some(proof) });

    Ok(())
}

/// A ballot as `CRISPProgram.publishInput` takes it, with the identity the CRISP server matches it by.
#[derive(Clone, Debug)]
pub struct EncodedInput {
    /// `0x` + hex of `abi.encode(proof, slot, commitment, hash, parentIndexPlusOne, ciphertext)`:
    /// the `encoded_proof` of `voting/broadcast`.
    pub envelope: String,
    /// `0x` + 40 hex digits.
    pub slot_address: String,
    /// `0x` + 64 hex digits.
    pub ciphertext_commitment: String,
    /// `0x` + 64 hex digits: `keccak256(ciphertext)`.
    pub ciphertext_hash: String,
    pub parent_index_plus_one: u64,
}

/// `encodeSolidityProof` of the SDK: wrap a fold proof, its public inputs and the ciphertext into
/// the envelope `CRISPProgram` decodes.
pub fn encode_solidity_proof(
    fold_proof: Vec<u8>,
    fold_public_inputs: Vec<String>,
    encrypted_vote: Vec<u8>,
    parent_index_plus_one: u64,
) -> Result<EncodedInput> {
    crate::ethereum::encode_solidity_proof(&fold_proof, &fold_public_inputs, &encrypted_vote, parent_index_plus_one)
}

/// `CRISPProgram.ballotDigest(e3Id, slot, ciphertextCommitment)`, computed locally (EIP-712 domain
/// `CRISP` / `1`). `e3_id` is a decimal or `0x` integer. The voter signs this with [`sign_ballot`].
pub fn ballot_digest(
    chain_id: u64,
    program: String,
    e3_id: String,
    slot: String,
    ct_commitment: String,
) -> Result<String> {
    crate::ethereum::ballot_digest(chain_id, &program, &e3_id, &slot, &ct_commitment)
}

/// The BFV parameters of a preset, to compare with the ones a round registers on the coordinator.
#[derive(Clone, Debug)]
pub struct PresetParams {
    pub degree: u32,
    pub plaintext_modulus: u64,
    pub moduli: Vec<u64>,
}

pub fn preset_params(preset: Preset) -> Result<PresetParams> {
    crate::prepare::preset_params(preset)
}

/// The commitment of a serialized committee public key (`computePkCommitment` of the SDK), `0x` +
/// 64 hex digits. A key is the committee's only if this equals the round's on-chain
/// `committeePublicKey`; anything else may let its supplier decrypt the ballot.
pub fn committee_key_commitment(preset: Preset, public_key: Vec<u8>) -> Result<String> {
    crate::prepare::committee_key_commitment(preset, &public_key)
}

/// The commitment of a serialized ciphertext (`computeCiphertextCommitment`), `0x` + 64 hex digits.
/// A slot head received from a server is a valid parent only if this equals the commitment
/// `CRISPProgram` stored for its tree index.
pub fn ciphertext_commitment(preset: Preset, ciphertext: Vec<u8>) -> Result<String> {
    crate::prepare::ciphertext_commitment(preset, &ciphertext)
}

/// One msgpack command for Barretenberg (`bbapi`): `[[command_name, args]]` in, the msgpack response out. The Aztec engine in the
/// WebView sends the bytes bb.js would give its WASM module, so ClientIVC proofs of Aztec transactions run on this native copy of
/// Barretenberg. Call [`init_srs`] first: the engine sends no BN254 SRS of its own.
pub fn bbapi_call(input: Vec<u8>) -> Result<Vec<u8>> {
    crate::bbapi::call(input)
}

/// `keccak256` of `data`, `0x` + 64 hex digits: the hash an Aztec `cast` and the server's attestation carry for a ciphertext.
pub fn keccak256_hex(data: Vec<u8>) -> String {
    format!("0x{}", hex::encode(crate::signing::keccak256(&data)))
}
