//! Tests of the native core against what `@crisp-e3/sdk` 0.30.0 produces.
//!
//! The expected Merkle and signature values were computed by running the SDK (`generateMerkleProof`,
//! poseidon-lite, viem's `sign` / `recoverPublicKey`) and are hard-coded here.
//!
//! Proving tests need the 2^21-point SRS: set `CRISP_SRS` to a `g1.dat` file, otherwise the local
//! benchmark checkout's file is used when present, otherwise the points are downloaded.

use std::io::Read;
use std::sync::{LazyLock, Once};

use k256::ecdsa::SigningKey;
use noir_rs::acir::native_types::WitnessStack;
use noir_rs::FieldElement;
use noirc_abi::input_parser::Format;
use num_bigint::BigUint;
use serde_json::Value;

use crate::api::crisp::*;
use crate::circuits::{self, CircuitKey};
use crate::{census, prepare, signing, witness};

const ECDSA_PRIVATE_KEY: &str = "0x04da7c413e00d26569910a463c51ab514dca3bc5168c5ceb174b361cd33f9ecc";
/// A sibling `crisp-mobile-bench` checkout's SRS file, used when present (`CRISP_SRS` overrides it).
const LOCAL_SRS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../crisp-mobile-bench/fixtures/srs-g1.dat");

fn init() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let path = std::env::var("CRISP_SRS")
            .ok()
            .or_else(|| std::path::Path::new(LOCAL_SRS).exists().then(|| LOCAL_SRS.to_string()));
        assert_eq!(init_srs(path).unwrap(), (1 << 21) + 1);
    });
}

fn voter() -> SigningKey {
    SigningKey::from_slice(&hex::decode(&ECDSA_PRIVATE_KEY[2..]).unwrap()).unwrap()
}

fn committee_key() -> &'static BfvKeyPair {
    static KEYS: LazyLock<BfvKeyPair> = LazyLock::new(|| generate_bfv_keys(Preset::Insecure64).unwrap());
    &KEYS
}

/// The digest of the SDK tests: `keccak256(ctCommitment || e3Id)` with `e3Id = (1 << 200) + 7`.
fn digest_of(ct_commitment: &str) -> String {
    let e3_id = ((BigUint::from(1u8) << 200usize) + BigUint::from(7u8)).to_bytes_be();
    let mut data = hex::decode(&ct_commitment[2..]).unwrap();
    data.resize(32 + 32 - e3_id.len(), 0);
    data.extend(e3_id);

    format!("0x{}", hex::encode(signing::keccak256(&data)))
}

const CENSUS_ADDRESSES: [&str; 5] = [
    "0x145B2260E2DAa2965F933A76f5ff5aE3be5A7e5a",
    "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
    "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC",
    "0x90F79bf6EB2c4f870365E785982E1f101E93b906",
    "0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65",
];
const CENSUS_BALANCES: [u64; 5] = [10, 25, 7, 100, 3];
/// `poseidon2([address.toLowerCase(), balance])` of poseidon-lite for the five voters above.
const CENSUS_LEAVES: [&str; 5] = [
    "12054266620915781378546674186776436202562346254642940732814792784035263739822",
    "20839379435061445102468264853520742784696334175772565340725187989848849796751",
    "6558593639703762626755557679007805955891593213599722628669774986404797131144",
    "15081434178815755610091811306740922558139748698721768371988245714043212214348",
    "21288279242984332728350608629264226855428049252187782919007869438157334812443",
];
const CENSUS_ROOT: &str = "14360131682819713974298405237611962927467577963630507992080485397100614536271";

fn census_leaves() -> Vec<String> {
    CENSUS_LEAVES.iter().map(|l| l.to_string()).collect()
}

#[test]
fn leaf_hash_matches_poseidon_lite() {
    for (i, expected) in CENSUS_LEAVES.iter().enumerate() {
        let leaf = census::hash_leaf(CENSUS_ADDRESSES[i], &BigUint::from(CENSUS_BALANCES[i])).unwrap();
        assert_eq!(leaf.to_string(), *expected, "leaf {i}");
    }
}

/// `(index, expected length, expected path bits, expected unpadded siblings)` from `generateMerkleProof`.
#[allow(clippy::type_complexity)]
fn expected_proofs() -> Vec<(usize, usize, Vec<bool>, Vec<&'static str>)> {
    vec![
        (
            0,
            3,
            vec![false, false, false],
            vec![
                "20839379435061445102468264853520742784696334175772565340725187989848849796751",
                "2793922507678029498476534710272858151449266090467118631030835070808262799430",
                "21288279242984332728350608629264226855428049252187782919007869438157334812443",
            ],
        ),
        (
            3,
            3,
            vec![true, true, false],
            vec![
                "6558593639703762626755557679007805955891593213599722628669774986404797131144",
                "7415015702064521151857649971868655177547990702981974832438656856651354830192",
                "21288279242984332728350608629264226855428049252187782919007869438157334812443",
            ],
        ),
        // The last leaf of an odd-sized level moves up without a sibling, so its path is shorter.
        (
            4,
            1,
            vec![true],
            vec!["5342762360739682919222077257006769090252844918384743042533293294248696235626"],
        ),
    ]
}

#[test]
fn merkle_proof_matches_the_sdk() {
    for (index, length, bits, siblings) in expected_proofs() {
        let proof = census::generate_merkle_proof(
            &BigUint::from(CENSUS_BALANCES[index]),
            CENSUS_ADDRESSES[index],
            &census_leaves(),
        )
        .unwrap();

        assert_eq!(proof.root.to_string(), CENSUS_ROOT, "root of leaf {index}");
        assert_eq!(proof.length, length, "length of leaf {index}");
        assert_eq!(proof.indices.len(), census::MERKLE_TREE_MAX_DEPTH);
        assert_eq!(proof.siblings.len(), census::MERKLE_TREE_MAX_DEPTH);

        let mut expected_bits = bits.clone();
        expected_bits.resize(census::MERKLE_TREE_MAX_DEPTH, false);
        assert_eq!(proof.indices, expected_bits, "indices of leaf {index}");

        let mut expected_siblings: Vec<String> = siblings.iter().map(|s| s.to_string()).collect();
        expected_siblings.resize(census::MERKLE_TREE_MAX_DEPTH, "0".to_string());
        let got: Vec<String> = proof.siblings.iter().map(|s| s.to_string()).collect();
        assert_eq!(got, expected_siblings, "siblings of leaf {index}");
    }
}

#[test]
fn merkle_proof_accepts_every_leaf_encoding_and_rejects_strangers() {
    let hex_leaves: Vec<String> = CENSUS_LEAVES
        .iter()
        .map(|l| format!("0x{}", census::parse_big(l).unwrap().to_str_radix(16)))
        .collect();
    let bare: Vec<String> = CENSUS_LEAVES
        .iter()
        .map(|l| format!("{:0>64}", census::parse_big(l).unwrap().to_str_radix(16)))
        .collect();
    for leaves in [hex_leaves, bare] {
        let proof = census::generate_merkle_proof(&BigUint::from(100u8), CENSUS_ADDRESSES[3], &leaves).unwrap();
        assert_eq!(proof.root.to_string(), CENSUS_ROOT);
    }

    // The slot address is lowercased before hashing, so its case does not matter.
    let proof =
        census::generate_merkle_proof(&BigUint::from(100u8), &CENSUS_ADDRESSES[3].to_lowercase(), &census_leaves()).unwrap();
    assert_eq!(proof.length, 3);

    let err = census::generate_merkle_proof(&BigUint::from(101u8), CENSUS_ADDRESSES[3], &census_leaves()).unwrap_err();
    assert_eq!(err.to_string(), "Leaf not found in the tree");
}

#[test]
fn single_leaf_tree_has_an_empty_proof() {
    let leaf = census::hash_leaf(CENSUS_ADDRESSES[0], &BigUint::from(10u8)).unwrap();
    let proof = census::generate_merkle_proof(&BigUint::from(10u8), CENSUS_ADDRESSES[0], &[leaf.to_string()]).unwrap();
    assert_eq!(proof.length, 0);
    assert_eq!(proof.root, leaf);
}

// What viem's `sign({ hash: digest, privateKey, to: 'hex' })` and `recoverPublicKey` return for
// the ECDSA test key and the digest of ctCommitment 123456789 with e3Id (1 << 200) + 7.
const SIGN_CT_COMMITMENT: &str = "0x00000000000000000000000000000000000000000000000000000000075bcd15";
const SIGN_DIGEST: &str = "0xe586b011b0b792f6c33f9a6cbe53a6b4f688019f06cbc4854afdf43108d91522";
const SIGN_SIGNATURE: &str = "0x65ddc900cfa97e5fb6fe7d11fc402048e9f9acbf687f2d13551b589ec9f27e785d7584af413ea6238b60d94082f54c412eed1ad3a6c332b1d0ae36e42e00b7391b";
const SIGN_PUBLIC_KEY: &str = "0x04803f440eb94e8a18831bb33268d20363b8c6e632fe425de5a9b16e6caa2d6bf67d8572b3029dbc17a0021271fee5faf58f1367104b96df09d923892984acf77e";

#[test]
fn sign_ballot_matches_viem() {
    assert_eq!(digest_of(SIGN_CT_COMMITMENT), SIGN_DIGEST);

    let signature = sign_ballot(voter().to_bytes().to_vec(), SIGN_DIGEST.to_string()).unwrap();
    assert_eq!(signature, SIGN_SIGNATURE);
}

#[test]
fn attach_signature_matches_the_sdk() {
    let attached = attach_signature(r#"{"kept":"1"}"#.into(), SIGN_DIGEST.into(), SIGN_SIGNATURE.into()).unwrap();
    let inputs: Value = serde_json::from_str(&attached).unwrap();
    let bytes = |name: &str| -> Vec<u8> {
        inputs[name]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().parse::<u8>().unwrap())
            .collect()
    };
    let public_key = hex::decode(&SIGN_PUBLIC_KEY[2..]).unwrap();
    let signature = hex::decode(&SIGN_SIGNATURE[2..]).unwrap();

    assert_eq!(inputs["kept"], "1");
    assert_eq!(inputs["digest_hi"], format!("0x{}", &SIGN_DIGEST[2..34]));
    assert_eq!(inputs["digest_lo"], format!("0x{}", &SIGN_DIGEST[34..66]));
    assert_eq!(bytes("public_key_x"), public_key[1..33]);
    assert_eq!(bytes("public_key_y"), public_key[33..65]);
    // r || s, without v.
    assert_eq!(bytes("signature"), signature[..64]);
}

#[test]
fn signing_rejects_malformed_input() {
    assert!(sign_ballot(vec![0; 32], SIGN_DIGEST.into()).is_err());
    assert!(sign_ballot(voter().to_bytes().to_vec(), "0x1234".into()).is_err());
    assert!(attach_signature("{}".into(), SIGN_DIGEST.into(), "0x00".into()).is_err());
    assert!(attach_signature("[]".into(), SIGN_DIGEST.into(), SIGN_SIGNATURE.into()).is_err());
}

fn request(census: Census) -> BallotRequest {
    let address = signing::address_of(&voter());
    // The voter's leaf among a few others.
    let leaves = (0..4)
        .map(|i| census::hash_leaf(CENSUS_ADDRESSES[i], &BigUint::from(CENSUS_BALANCES[i])).unwrap().to_string())
        .chain([census::hash_leaf(&address, &BigUint::from(100u8)).unwrap().to_string()])
        .collect();

    BallotRequest {
        preset: Preset::Insecure64,
        census,
        public_key: committee_key().public_key.clone(),
        slot_address: address.to_uppercase().replacen("0X", "0x", 1),
        vote: vec![10, 0],
        is_mask_vote: false,
        num_options: 2,
        previous_ciphertext: None,
        previous_index: None,
        balance: (census == Census::Merkle).then(|| "100".to_string()),
        merkle_leaves: if census == Census::Merkle { leaves } else { vec![] },
        voting_power: (census == Census::Onchain).then(|| "100".to_string()),
    }
}

/// Prepare, sign over the SDK-test digest and attach.
fn signed(req: BallotRequest, signature: Option<String>) -> (PreparedBallot, String) {
    let prepared = prepare_ballot(req).unwrap();
    let digest = digest_of(&prepared.ct_commitment);
    let signature = signature.unwrap_or_else(|| sign_ballot(voter().to_bytes().to_vec(), digest.clone()).unwrap());
    let inputs = attach_signature(prepared.inputs_json.clone(), digest, signature).unwrap();

    (prepared, inputs)
}

#[test]
fn prepare_ballot_builds_the_sdk_inputs() {
    let prepared = prepare_ballot(request(Census::Merkle)).unwrap();
    let inputs: Value = serde_json::from_str(&prepared.inputs_json).unwrap();

    assert_eq!(inputs["slot_address"], signing::address_of(&voter()));
    assert_eq!(inputs["is_first_vote"], true);
    assert_eq!(inputs["is_mask_vote"], false);
    assert_eq!(inputs["num_options"], "2");
    assert_eq!(inputs["balance"], "100");
    assert_eq!(inputs["merkle_proof_indices"].as_array().unwrap().len(), census::MERKLE_TREE_MAX_DEPTH);
    assert_eq!(inputs["merkle_proof_siblings"].as_array().unwrap().len(), census::MERKLE_TREE_MAX_DEPTH);
    assert!(inputs["merkle_root"].is_string() && inputs["merkle_proof_length"].is_string());
    assert!(inputs.get("voting_power").is_none());
    assert_eq!(prepared.parent_index_plus_one, 0);

    // The commitment the circuit will return is the commitment of the published ciphertext.
    let commitment = prepare::generator(Preset::Insecure64)
        .unwrap()
        .compute_ciphertext_commitment(&prepared.encrypted_vote)
        .unwrap();
    assert_eq!(prepared.ct_commitment, format!("0x{}", hex::encode(commitment)));

    let onchain = prepare_ballot(request(Census::Onchain)).unwrap();
    let inputs: Value = serde_json::from_str(&onchain.inputs_json).unwrap();
    assert_eq!(inputs["voting_power"], "100");
    assert!(inputs.get("merkle_root").is_none() && inputs.get("balance").is_none());
}

#[test]
fn prepare_ballot_validates_the_vote() {
    let reject = |edit: &dyn Fn(&mut BallotRequest)| {
        let mut req = request(Census::Onchain);
        edit(&mut req);
        prepare_ballot(req).unwrap_err().to_string()
    };

    assert!(reject(&|r| r.vote = vec![1]).contains("at least two choices"));
    assert!(reject(&|r| r.vote = vec![1; 11]).contains("MAX_VOTE_OPTIONS"));
    assert!(reject(&|r| r.vote = vec![u64::MAX, 0]).contains("plaintext modulus"));
    assert!(reject(&|r| r.vote = vec![1, 1]).contains("only one choice"));
    assert!(reject(&|r| r.vote = vec![101, 0]).contains("exceeds balance"));
    assert!(reject(&|r| r.vote = vec![60, 30, 20]).contains("exceed balance"));
    assert!(reject(&|r| r.voting_power = None).contains("voting_power"));
    assert!(reject(&|r| r.previous_ciphertext = Some(vec![])).contains("previousIndex"));
    assert!(reject(&|r| r.public_key = vec![1, 2, 3]).contains("public key"));
}

/// The golden witnesses are what the SDK's Noir 1.0.0-rc.3 produced for a real ballot. Recover the
/// inputs from each (the first `field_count` witnesses are the ABI-encoded inputs), run them through
/// the native path (JSON -> ABI encoding -> ACVM) and require the same witness stack.
fn assert_matches_golden(key: CircuitKey, golden_gz: &[u8]) {
    let circuit = circuits::load(key).unwrap();
    let golden = WitnessStack::<FieldElement>::deserialize(golden_gz).unwrap();
    let main = golden.peek().unwrap().witness.clone();
    let (input_map, _) = circuit.abi.decode(&main).unwrap();
    let json = Format::Json.serialize(&input_map, &circuit.abi).unwrap();

    let native = witness::solve(&circuit, &json).unwrap();
    assert!(native == golden, "{} witness stack differs from the SDK's", key.label());

    // Barretenberg takes the raw (decompressed) serialization.
    let mut raw = Vec::new();
    flate2::read::GzDecoder::new(golden_gz).read_to_end(&mut raw).unwrap();
    let serialized = witness::generate(&circuit, &json, false).unwrap().serialized;
    assert_eq!(serialized.first(), raw.first(), "{} witness format marker", key.label());
}

#[test]
fn native_witnesses_equal_the_sdk_witnesses() {
    assert_matches_golden(
        CircuitKey::encryption(Preset::Insecure64),
        include_bytes!("../testdata/insecure-64-merkle/encryption.witness.gz"),
    );
    assert_matches_golden(
        CircuitKey::ballot(Preset::Insecure64, Census::Merkle),
        include_bytes!("../testdata/insecure-64-merkle/ballot.witness.gz"),
    );
    assert_matches_golden(CircuitKey::fold(Census::Merkle), include_bytes!("../testdata/insecure-64-merkle/fold.witness.gz"));
}

fn assert_base_verifies(preset: Preset, census: Census, proofs: &BaseProofs) {
    assert!(verify_base_proofs(preset, census, proofs.clone()).unwrap());

    // 115 verification key fields and a 32-byte hash, as bb.js reports them.
    for proof in [&proofs.encryption, &proofs.ballot] {
        assert_eq!(proof.vk_fields.len(), 115);
        assert_eq!(proof.vk_hash.len(), 66);
        assert_eq!(proof.proof.len(), proof.proof_fields.len() * 32);
    }

    // A tampered public input must not verify.
    let mut tampered = proofs.clone();
    tampered.ballot.public_inputs[0] = tampered.encryption.public_inputs[0].clone();
    if tampered.ballot.public_inputs[0] != proofs.ballot.public_inputs[0] {
        assert!(!matches!(verify_base_proofs(preset, census, tampered), Ok(true)));
    }
}

#[test]
fn prove_base_insecure_merkle_verifies() {
    init();
    let (_, inputs) = signed(request(Census::Merkle), None);
    let proofs = prove_base(Preset::Insecure64, Census::Merkle, inputs).unwrap();

    assert_base_verifies(Preset::Insecure64, Census::Merkle, &proofs);
    assert_eq!(proofs.timings.prove_fold_ms, 0);
    // The Aztec `cast` takes each proof as exactly 410 fields (and each key as 115, checked above).
    assert_eq!(proofs.encryption.proof_fields.len(), 410);
    assert_eq!(proofs.ballot.proof_fields.len(), 410);
    assert_eq!(proofs.encryption.public_inputs.len(), 3);
    assert_eq!(proofs.ballot.public_inputs.len(), 10);
}

#[test]
fn prove_base_insecure_onchain_verifies() {
    init();
    let (_, inputs) = signed(request(Census::Onchain), None);
    let proofs = prove_base(Preset::Insecure64, Census::Onchain, inputs).unwrap();

    assert_base_verifies(Preset::Insecure64, Census::Onchain, &proofs);
}

#[test]
fn revote_and_mask_over_an_occupied_slot_prove() {
    init();
    let (first, _) = signed(request(Census::Onchain), None);

    // A re-vote replaces the slot; it names the slot head as its parent.
    let mut revote = request(Census::Onchain);
    revote.vote = vec![0, 20];
    revote.previous_ciphertext = Some(first.encrypted_vote.clone());
    revote.previous_index = Some(3);
    let (prepared, inputs) = signed(revote, None);
    assert_eq!(prepared.parent_index_plus_one, 4);
    let inputs_json: Value = serde_json::from_str(&inputs).unwrap();
    assert_eq!(inputs_json["is_first_vote"], false);
    let proofs = prove_base(Preset::Insecure64, Census::Onchain, inputs).unwrap();
    assert_base_verifies(Preset::Insecure64, Census::Onchain, &proofs);

    // A mask adds a zero ballot to the slot and carries the placeholder signature.
    let mut mask = request(Census::Onchain);
    mask.is_mask_vote = true;
    mask.vote = vec![];
    mask.previous_ciphertext = Some(first.encrypted_vote.clone());
    mask.previous_index = Some(0);
    let (prepared, inputs) = signed(mask, Some(mask_signature()));
    assert_eq!(prepared.parent_index_plus_one, 1);
    assert_ne!(prepared.encrypted_vote, first.encrypted_vote);
    let proofs = prove_base(Preset::Insecure64, Census::Onchain, inputs).unwrap();
    assert_base_verifies(Preset::Insecure64, Census::Onchain, &proofs);
}

#[test]
fn prove_full_insecure_merkle_verifies_the_fold() {
    init();
    let (prepared, inputs) = signed(request(Census::Merkle), None);
    let full = prove_full(Preset::Insecure64, Census::Merkle, inputs).unwrap();

    let base = BaseProofs { encryption: full.encryption.clone(), ballot: full.ballot.clone(), timings: Timings::default() };
    assert!(verify_base_proofs(Preset::Insecure64, Census::Merkle, base).unwrap());
    assert!(verify_fold_proof(Census::Merkle, full.fold_proof.clone(), full.fold_public_inputs.clone()).unwrap());
    assert!(full.timings.prove_fold_ms > 0);

    // The envelope names the slot and ciphertext this ballot was made for: the public-input
    // positions it reads are the fold circuit's, and the server matches an input by these values.
    let input = encode_solidity_proof(
        full.fold_proof.clone(),
        full.fold_public_inputs.clone(),
        prepared.encrypted_vote.clone(),
        prepared.parent_index_plus_one,
    )
    .unwrap();
    assert_eq!(input.slot_address, signing::address_of(&voter()));
    assert_eq!(input.ciphertext_commitment, prepared.ct_commitment);
    assert_eq!(input.ciphertext_hash, format!("0x{}", hex::encode(signing::keccak256(&prepared.encrypted_vote))));

    // A different public input must not verify against the fold proof.
    let mut public_inputs = full.fold_public_inputs.clone();
    public_inputs[0] = public_inputs[1].clone();
    if public_inputs[0] != full.fold_public_inputs[0] {
        assert!(!matches!(verify_fold_proof(Census::Merkle, full.fold_proof, public_inputs), Ok(true)));
    }
}

#[test]
fn bench_reports_every_step() {
    let report = bench(Preset::Insecure64, Census::Onchain, ProofMode::Base, 2, std::env::var("CRISP_SRS").ok().or_else(|| {
        std::path::Path::new(LOCAL_SRS).exists().then(|| LOCAL_SRS.to_string())
    }))
    .unwrap();
    let report: Value = serde_json::from_str(&report).unwrap();

    assert_eq!(report["results"].as_array().unwrap().len(), 2);
    assert_eq!(report["results"][0]["cold"], true);
    assert!(report["threads"].as_u64().unwrap() >= 1);
    assert!(report["results"][0]["steps"]["prove_ballot_ms"].as_u64().is_some());
}

/// The embedded verification keys equal what Barretenberg computes from the embedded circuits.
/// After exporting new circuits, regenerate them with
/// `UPDATE_VKS=1 cargo test --release vk_files_match_circuits -- --include-ignored`.
/// Heavy (computes 8 keys, several GiB): `cargo test --release -- --ignored`.
#[test]
#[ignore]
fn vk_files_match_circuits() {
    init();
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../circuits");
    let update = std::env::var_os("UPDATE_VKS").is_some();
    for key in CircuitKey::all() {
        let computed = crate::prover::compute_vk(key).unwrap();
        let path = dir.join(format!("{}.vk.json", key.stem()));
        if update {
            std::fs::write(&path, serde_json::to_string_pretty(&computed).unwrap() + "\n").unwrap();
            continue;
        }
        let stored: crate::prover::VkFile = serde_json::from_str(circuits::embedded_vk(key)).unwrap();
        assert_eq!(stored, computed, "{} is stale: regenerate it", path.display());
    }
}

/// Heavy (several GiB, about a minute): `cargo test --release -- --ignored`.
#[test]
#[ignore]
fn prove_full_secure_onchain_verifies() {
    init();
    let keys = generate_bfv_keys(Preset::Secure8192).unwrap();
    let mut req = request(Census::Onchain);
    req.preset = Preset::Secure8192;
    req.public_key = keys.public_key;
    let (_, inputs) = signed(req, None);
    let full = prove_full(Preset::Secure8192, Census::Onchain, inputs).unwrap();

    let base = BaseProofs { encryption: full.encryption.clone(), ballot: full.ballot.clone(), timings: Timings::default() };
    assert!(verify_base_proofs(Preset::Secure8192, Census::Onchain, base).unwrap());
    assert!(verify_fold_proof(Census::Onchain, full.fold_proof, full.fold_public_inputs).unwrap());
}

/// A secure-8192 request: the committee key and the preset follow the poll's parameter set.
fn secure_request(census: Census, keys: &BfvKeyPair) -> BallotRequest {
    let mut req = request(census);
    req.preset = Preset::Secure8192;
    req.public_key = keys.public_key.clone();

    req
}

/// The Aztec poll path of a mainnet poll (parameter set 3): a vote, a re-vote and a mask over the occupied slot, each as the two base proofs
/// `cast` takes, against the Merkle census. Heavy (several GiB, about 30 s a ballot): `cargo test --release -- --ignored`.
#[test]
#[ignore]
fn prove_base_secure_merkle_vote_revote_and_mask_verify() {
    init();
    let keys = generate_bfv_keys(Preset::Secure8192).unwrap();
    let (first, inputs) = signed(secure_request(Census::Merkle, &keys), None);
    let proofs = prove_base(Preset::Secure8192, Census::Merkle, inputs).unwrap();
    assert_base_verifies(Preset::Secure8192, Census::Merkle, &proofs);
    assert_eq!(proofs.timings.prove_fold_ms, 0);
    assert_eq!(proofs.encryption.proof_fields.len(), 410);
    assert_eq!(proofs.ballot.proof_fields.len(), 410);
    assert_eq!(proofs.encryption.public_inputs.len(), 3);
    assert_eq!(proofs.ballot.public_inputs.len(), 10);
    // The links `cast` checks in place of the fold: the ciphertext and `k1` commitments are shared by both proofs.
    assert_eq!(proofs.encryption.public_inputs[1], proofs.ballot.public_inputs[8]);
    assert_eq!(proofs.encryption.public_inputs[2], proofs.ballot.public_inputs[9]);
    // The keys `crisp_aztec` is deployed with for this preset (the constants below).
    assert_eq!(proofs.encryption.vk_hash, SECURE_ENCRYPTION_VK_HASH);
    assert_eq!(proofs.ballot.vk_hash, SECURE_CRISP_VK_HASH);

    let mut revote = secure_request(Census::Merkle, &keys);
    revote.vote = vec![0, 20];
    revote.previous_ciphertext = Some(first.encrypted_vote.clone());
    revote.previous_index = Some(3);
    let (prepared, inputs) = signed(revote, None);
    assert_eq!(prepared.parent_index_plus_one, 4);
    let proofs = prove_base(Preset::Secure8192, Census::Merkle, inputs).unwrap();
    assert_base_verifies(Preset::Secure8192, Census::Merkle, &proofs);

    let mut mask = secure_request(Census::Merkle, &keys);
    mask.is_mask_vote = true;
    mask.vote = vec![];
    mask.previous_ciphertext = Some(first.encrypted_vote.clone());
    mask.previous_index = Some(0);
    let (prepared, inputs) = signed(mask, Some(mask_signature()));
    assert_eq!(prepared.parent_index_plus_one, 1);
    assert_ne!(prepared.encrypted_vote, first.encrypted_vote);
    let proofs = prove_base(Preset::Secure8192, Census::Merkle, inputs).unwrap();
    assert_base_verifies(Preset::Secure8192, Census::Merkle, &proofs);
}

/// What a `crisp_aztec` deployment of each preset pins: the Poseidon2 hashes of the two base circuits' `noir-recursive-no-zk` keys
/// (`encryptionVkHash`, `crispVkHash`; `pnpm base-vk-hashes <preset>` of `@crisp-e3/aztec`). Both stacks measured them: bb.js in Chrome and
/// WebKit, and Barretenberg natively.
const INSECURE_ENCRYPTION_VK_HASH: &str = "0x0e3125146d5c11b54cd466942d48661d73cf3e4b987ab5c5c6cd8d736747805b";
const INSECURE_CRISP_VK_HASH: &str = "0x1bfc0bf296db462aa99f853566cadea70e63856f800d156616d1c52539a92a51";
const SECURE_ENCRYPTION_VK_HASH: &str = "0x2d3310e93b6dbb75dce12dea382f47cac8b552cd26fe060390495c173bfeb28a";
const SECURE_CRISP_VK_HASH: &str = "0x057ee1af2d57713a105f42ae78b645861ee996ff505fbfea8671407b4dce11d7";

#[test]
fn embedded_base_vk_hashes_are_the_ones_a_deployment_pins() {
    let hash = |key| serde_json::from_str::<crate::prover::VkFile>(circuits::embedded_vk(key)).unwrap().hash;

    assert_eq!(hash(CircuitKey::encryption(Preset::Insecure64)), INSECURE_ENCRYPTION_VK_HASH);
    assert_eq!(hash(CircuitKey::ballot(Preset::Insecure64, Census::Merkle)), INSECURE_CRISP_VK_HASH);
    assert_eq!(hash(CircuitKey::encryption(Preset::Secure8192)), SECURE_ENCRYPTION_VK_HASH);
    assert_eq!(hash(CircuitKey::ballot(Preset::Secure8192, Census::Merkle)), SECURE_CRISP_VK_HASH);
}

/// Values the web SDK and viem produced (`scripts/ethereum-fixtures.mjs`).
fn sdk_pins() -> Value {
    serde_json::from_str(include_str!("../testdata/ethereum.json")).unwrap()
}

fn hex_of(value: &Value) -> Vec<u8> {
    hex::decode(value.as_str().unwrap().trim_start_matches("0x")).unwrap()
}

fn strings(value: &Value) -> Vec<String> {
    value.as_array().unwrap().iter().map(|v| v.as_str().unwrap().to_string()).collect()
}

#[test]
fn solidity_envelope_is_byte_identical_to_the_sdk() {
    let pins = sdk_pins();
    let e = &pins["envelope"];
    let input = encode_solidity_proof(
        hex_of(&e["proof"]),
        strings(&e["public_inputs"]),
        hex_of(&e["encrypted_vote"]),
        e["parent_index_plus_one"].as_u64().unwrap(),
    )
    .unwrap();

    assert_eq!(input.envelope, e["encoded"].as_str().unwrap());
    assert_eq!(input.ciphertext_hash, e["ciphertext_hash"].as_str().unwrap());
    assert_eq!(input.slot_address, "0xa59d1b8e66d3e4459bea570bc49eb5c90772dbd5");
    assert_eq!(input.parent_index_plus_one, 5);
}

#[test]
fn ballot_digest_equals_the_program_digest() {
    // viem's `hashTypedData`, which also equals `CRISPProgram.ballotDigest` on Sepolia (read with
    // `cast call` for these inputs).
    let d = &sdk_pins()["ballot_digest"];
    let digest = ballot_digest(
        d["chain_id"].as_u64().unwrap(),
        d["program"].as_str().unwrap().to_string(),
        d["e3_id"].as_str().unwrap().to_string(),
        d["slot"].as_str().unwrap().to_string(),
        d["ct_commitment"].as_str().unwrap().to_string(),
    )
    .unwrap();

    assert_eq!(digest, d["digest"].as_str().unwrap());
    assert_eq!(digest, "0x1175a620715b80e24058f14fb02bc185ebd6d788327382d809d90693036d24a8");
}

#[test]
fn committee_key_and_ciphertext_commitments_match_the_sdk() {
    let k = &sdk_pins()["insecure_64"];

    assert_eq!(
        committee_key_commitment(Preset::Insecure64, hex_of(&k["public_key"])).unwrap(),
        k["public_key_commitment"].as_str().unwrap()
    );
    assert_eq!(
        ciphertext_commitment(Preset::Insecure64, hex_of(&k["ciphertext"])).unwrap(),
        k["ciphertext_commitment"].as_str().unwrap()
    );
    // Bytes that are not a key are an error, never a commitment that could be compared.
    assert!(committee_key_commitment(Preset::Insecure64, vec![1, 2, 3]).is_err());
}

#[test]
fn voter_key_derives_the_address_viem_derives() {
    let v = &sdk_pins()["voter"];
    let address = voter_address(hex_of(&v["private_key"])).unwrap();
    assert_eq!(address, v["address"].as_str().unwrap().to_lowercase());

    // A generated key is a different, working key: its address is what its signatures recover to.
    let key = generate_voter_key().unwrap();
    assert_eq!(key.private_key.len(), 32);
    assert_eq!(key.address, voter_address(key.private_key.clone()).unwrap());
    assert_ne!(key.private_key, hex_of(&v["private_key"]));
}

#[test]
fn insecure_preset_equals_the_parameters_sepolia_registers() {
    // `Interfold.paramSetRegistry(4)` on the Sepolia v0.20.0 deployment. The app only votes in a
    // round whose registered parameters equal a preset's, so a drift here would stop every vote.
    let params = preset_params(Preset::Insecure64).unwrap();

    assert_eq!(params.degree, 64);
    assert_eq!(params.plaintext_modulus, 17_000_000);
    assert_eq!(params.moduli, vec![134_217_089, 134_215_681, 134_215_553]);
}

#[test]
fn secure_preset_equals_the_parameters_mainnet_registers() {
    // `Interfold.paramSetRegistry(3)` on the Ethereum mainnet Interfold (0x28cF63B459e6218C69EA97ea7D90541cf648c715), also registered on Sepolia.
    let params = preset_params(Preset::Secure8192).unwrap();

    assert_eq!(params.degree, 8192);
    assert_eq!(params.plaintext_modulus, 17_000_000);
    assert_eq!(params.moduli, vec![576_460_752_317_792_257, 576_460_752_317_399_041, 576_460_752_316_776_449]);
}

/// `[["Blake2s", {"data": h'010203'}]]`: the cheapest `bbapi` command, which carries no state. The answer holds the BLAKE2s hash.
#[test]
fn bbapi_call_runs_a_msgpack_command() {
    let mut request = vec![0x91, 0x92, 0xa7];
    request.extend_from_slice(b"Blake2s");
    request.extend_from_slice(&[0x81, 0xa4]);
    request.extend_from_slice(b"data");
    request.extend_from_slice(&[0xc4, 3, 1, 2, 3]);

    let response = bbapi_call(request).unwrap();
    let expected = hex::decode("5f76d39b042c1b6000041e7ba3746c8f1d4707425c571cebd70cab0f87317eff").unwrap();
    assert!(response.windows(32).any(|window| window == expected.as_slice()), "response {}", hex::encode(&response));
}

#[test]
fn keccak256_hex_matches_the_known_vectors() {
    assert_eq!(keccak256_hex(vec![]), "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470");
    assert_eq!(keccak256_hex(b"abc".to_vec()), "0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45");
}
