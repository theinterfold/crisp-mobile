//! The Ethereum encodings a CRISP ballot needs: the input envelope that `CRISPProgram.publishInput`
//! decodes (`encodeSolidityProof` of the SDK) and the EIP-712 digest a voter signs
//! (`CRISPProgram.ballotDigest`).
//!
//! Both are plain ABI encodings; they are written by hand here so the app needs no ABI library in
//! Dart, and the tests pin them against viem and the live contract.

use anyhow::{anyhow, bail, Context, Result};

use crate::api::crisp::EncodedInput;
use crate::census::parse_big;
use crate::signing::keccak256;

/// Index of the slot address among the fold circuit's public inputs.
const SLOT_ADDRESS_INPUT: usize = 3;
/// Index of the final ciphertext commitment among the fold circuit's public inputs.
const FINAL_CT_COMMITMENT_INPUT: usize = 7;
/// The fold circuit has 9 public inputs:
/// `prev_ct_commitment, digest_hi, digest_lo, slot_address, merkle_root | voting_power,
/// is_first_vote, num_options, final_ct_commitment, committee public key`.
const FOLD_PUBLIC_INPUTS: usize = 9;

fn word_from_hex(value: &str, what: &str) -> Result<[u8; 32]> {
    let digits = value.strip_prefix("0x").ok_or_else(|| anyhow!("{what} must start with 0x"))?;
    let bytes = hex::decode(format!("{digits:0>64}")).with_context(|| format!("{what} is not valid hex"))?;

    bytes.try_into().map_err(|_| anyhow!("{what} is longer than 32 bytes"))
}

fn word_from_u64(value: u64) -> [u8; 32] {
    let mut word = [0u8; 32];
    word[24..].copy_from_slice(&value.to_be_bytes());

    word
}

fn address_word(address: &str) -> Result<[u8; 32]> {
    let bytes = hex::decode(address.strip_prefix("0x").unwrap_or(address)).context("address is not valid hex")?;
    if bytes.len() != 20 {
        bail!("an address is 20 bytes, got {}", bytes.len());
    }
    let mut word = [0u8; 32];
    word[12..].copy_from_slice(&bytes);

    Ok(word)
}

fn uint_word(value: &str, what: &str) -> Result<[u8; 32]> {
    let number = parse_big(value).with_context(|| what.to_string())?;
    let bytes = number.to_bytes_be();
    if bytes.len() > 32 {
        bail!("{what} does not fit in 256 bits");
    }
    let mut word = [0u8; 32];
    word[32 - bytes.len()..].copy_from_slice(&bytes);

    Ok(word)
}

/// A `bytes` tail: the length word, then the data padded to a multiple of 32 bytes.
fn push_bytes(out: &mut Vec<u8>, data: &[u8]) {
    out.extend_from_slice(&word_from_u64(data.len() as u64));
    out.extend_from_slice(data);
    out.resize(out.len().next_multiple_of(32), 0);
}

/// `encodeSolidityProof`: `abi.encode(bytes proof, address slot, bytes32 commitment, bytes32 hash,
/// uint40 parentIndexPlusOne, bytes ciphertext)`, with the slot and the commitment read from the
/// fold proof's public inputs. Returns the envelope and the identity the server matches it by.
pub(crate) fn encode_solidity_proof(
    fold_proof: &[u8],
    fold_public_inputs: &[String],
    encrypted_vote: &[u8],
    parent_index_plus_one: u64,
) -> Result<EncodedInput> {
    if fold_public_inputs.len() != FOLD_PUBLIC_INPUTS {
        bail!("the fold proof has {} public inputs, expected {FOLD_PUBLIC_INPUTS}", fold_public_inputs.len());
    }
    if parent_index_plus_one >= 1 << 40 {
        bail!("parentIndexPlusOne does not fit in uint40");
    }
    let slot_word = word_from_hex(&fold_public_inputs[SLOT_ADDRESS_INPUT], "slot address")?;
    if slot_word[..12].iter().any(|&b| b != 0) {
        bail!("the slot address public input is wider than 20 bytes");
    }
    let commitment = word_from_hex(&fold_public_inputs[FINAL_CT_COMMITMENT_INPUT], "ciphertext commitment")?;
    let ciphertext_hash = keccak256(encrypted_vote);

    let proof_tail = 32 + fold_proof.len().next_multiple_of(32);
    let mut out = Vec::with_capacity(6 * 32 + proof_tail + 32 + encrypted_vote.len() + 32);
    out.extend_from_slice(&word_from_u64(6 * 32));
    out.extend_from_slice(&slot_word);
    out.extend_from_slice(&commitment);
    out.extend_from_slice(&ciphertext_hash);
    out.extend_from_slice(&word_from_u64(parent_index_plus_one));
    out.extend_from_slice(&word_from_u64((6 * 32 + proof_tail) as u64));
    push_bytes(&mut out, fold_proof);
    push_bytes(&mut out, encrypted_vote);

    Ok(EncodedInput {
        envelope: format!("0x{}", hex::encode(out)),
        slot_address: format!("0x{}", hex::encode(&slot_word[12..])),
        ciphertext_commitment: format!("0x{}", hex::encode(commitment)),
        ciphertext_hash: format!("0x{}", hex::encode(ciphertext_hash)),
        parent_index_plus_one,
    })
}

/// `CRISPProgram.ballotDigest(e3Id, slot, ciphertextCommitment)`: the EIP-712 digest of
/// `Ballot(uint256 e3Id,address slot,bytes32 ciphertextCommitment)` under the domain
/// `EIP712("CRISP", "1")` of the program on `chain_id`.
pub(crate) fn ballot_digest(chain_id: u64, program: &str, e3_id: &str, slot: &str, ct_commitment: &str) -> Result<String> {
    let domain_typehash = keccak256(b"EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    let mut domain = Vec::with_capacity(5 * 32);
    domain.extend_from_slice(&domain_typehash);
    domain.extend_from_slice(&keccak256(b"CRISP"));
    domain.extend_from_slice(&keccak256(b"1"));
    domain.extend_from_slice(&word_from_u64(chain_id));
    domain.extend_from_slice(&address_word(program)?);
    let domain_separator = keccak256(&domain);

    let mut message = Vec::with_capacity(4 * 32);
    message.extend_from_slice(&keccak256(b"Ballot(uint256 e3Id,address slot,bytes32 ciphertextCommitment)"));
    message.extend_from_slice(&uint_word(e3_id, "e3 id")?);
    message.extend_from_slice(&address_word(slot)?);
    message.extend_from_slice(&word_from_hex(ct_commitment, "ciphertext commitment")?);
    let struct_hash = keccak256(&message);

    let mut digest = vec![0x19, 0x01];
    digest.extend_from_slice(&domain_separator);
    digest.extend_from_slice(&struct_hash);

    Ok(format!("0x{}", hex::encode(keccak256(&digest))))
}
