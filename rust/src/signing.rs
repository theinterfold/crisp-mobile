//! Ballot signing and `attachSignatureImpl` / `splitDigest` / `extractSignatureComponents`.

use anyhow::{anyhow, bail, Context, Result};
use k256::ecdsa::{RecoveryId, Signature, SigningKey, VerifyingKey};
use serde_json::{json, Value};
use sha3::{Digest, Keccak256};

/// Placeholder signature for masking votes (`MASK_SIGNATURE` of the SDK).
pub(crate) const MASK_SIGNATURE: &str =
    "0x8e7d77112641d59e9409ec3052041703bb9d9e6ed39bfcf75aefbcafe829ac6b21dd7648116ad5db0466fcb4bd468dcb28f6c069def8bc47cd9d859c85a016e31b";

pub(crate) fn keccak256(data: &[u8]) -> [u8; 32] {
    Keccak256::digest(data).into()
}

fn decode_hex(value: &str, what: &str) -> Result<Vec<u8>> {
    let hex = value.strip_prefix("0x").ok_or_else(|| anyhow!("{what} must start with 0x"))?;

    hex::decode(hex).with_context(|| format!("{what} is not valid hex"))
}

fn parse_digest(digest_hex: &str) -> Result<[u8; 32]> {
    // `splitDigest` rejects anything that is not 66 characters long.
    if digest_hex.len() != 66 {
        bail!("Invalid digest: expected 32 bytes, got {}", (digest_hex.len().max(2) - 2) / 2);
    }

    decode_hex(digest_hex, "digest")?.try_into().map_err(|_| anyhow!("digest is not 32 bytes"))
}

/// Sign a 32-byte digest raw, deterministically (RFC 6979) with a low `s`, as viem's `sign`.
pub(crate) fn sign_ballot(private_key: &[u8], digest_hex: &str) -> Result<String> {
    let digest = parse_digest(digest_hex)?;
    let key = SigningKey::from_slice(private_key).map_err(|e| anyhow!("invalid private key: {e}"))?;
    let (signature, recovery_id) = key
        .sign_prehash_recoverable(&digest)
        .map_err(|e| anyhow!("signing failed: {e}"))?;

    // viem serializes `v` as 27 + yParity.
    let mut bytes = signature.to_bytes().to_vec();
    bytes.push(27 + recovery_id.to_byte());

    Ok(format!("0x{}", hex::encode(bytes)))
}

pub(crate) struct SignatureComponents {
    pub public_key_x: [u8; 32],
    pub public_key_y: [u8; 32],
    /// `r || s`
    pub signature: [u8; 64],
}

/// `extractSignatureComponents`: recover the public key of the signature over the digest.
pub(crate) fn extract_signature_components(signature_hex: &str, digest: &[u8; 32]) -> Result<SignatureComponents> {
    let bytes = decode_hex(signature_hex, "signature")?;
    if bytes.len() != 65 {
        bail!("Invalid signature: expected 65 bytes, got {}", bytes.len());
    }
    let parity = match bytes[64] {
        0 | 27 => 0,
        1 | 28 => 1,
        v => bail!("Invalid signature: unsupported recovery byte {v}"),
    };
    let recovery_id = RecoveryId::from_byte(parity).ok_or_else(|| anyhow!("invalid recovery id"))?;
    let signature = Signature::from_slice(&bytes[..64]).map_err(|e| anyhow!("invalid signature: {e}"))?;
    let key = VerifyingKey::recover_from_prehash(digest, &signature, recovery_id)
        .map_err(|e| anyhow!("public key recovery failed: {e}"))?;
    let point = key.to_encoded_point(false);
    let (x, y) = (point.x().ok_or_else(|| anyhow!("identity key"))?, point.y().ok_or_else(|| anyhow!("identity key"))?);

    Ok(SignatureComponents {
        public_key_x: <[u8; 32]>::try_from(&x[..])?,
        public_key_y: <[u8; 32]>::try_from(&y[..])?,
        signature: bytes[..64].try_into()?,
    })
}

fn byte_array(bytes: &[u8]) -> Value {
    Value::Array(bytes.iter().map(|b| Value::String(b.to_string())).collect())
}

/// `attachSignatureImpl`: add `digest_hi`, `digest_lo` (the two 16-byte halves of the digest),
/// `public_key_x`, `public_key_y` and `signature` to the prepared inputs.
pub(crate) fn attach_signature(prepared_inputs_json: &str, digest_hex: &str, signature_hex: &str) -> Result<String> {
    let digest = parse_digest(digest_hex)?;
    let components = extract_signature_components(signature_hex, &digest)?;
    let mut inputs: Value = serde_json::from_str(prepared_inputs_json).context("prepared inputs are not valid JSON")?;
    let object = inputs.as_object_mut().ok_or_else(|| anyhow!("prepared inputs are not a JSON object"))?;

    object.insert("digest_hi".into(), json!(format!("0x{}", hex::encode(&digest[..16]))));
    object.insert("digest_lo".into(), json!(format!("0x{}", hex::encode(&digest[16..]))));
    object.insert("public_key_x".into(), byte_array(&components.public_key_x));
    object.insert("public_key_y".into(), byte_array(&components.public_key_y));
    object.insert("signature".into(), byte_array(&components.signature));

    Ok(serde_json::to_string(&inputs)?)
}

/// The Ethereum address (`0x` + lowercase hex) of the key.
pub(crate) fn address_of(key: &SigningKey) -> String {
    let point = key.verifying_key().to_encoded_point(false);
    let hash = keccak256(&point.as_bytes()[1..]);

    format!("0x{}", hex::encode(&hash[12..]))
}

/// A fresh secp256k1 key from the OS random source: the key bytes and its address.
pub(crate) fn generate_voter_key() -> Result<(Vec<u8>, String)> {
    loop {
        let bytes: [u8; 32] = rand::random();
        // A random 32-byte string is outside the curve order with probability about 2^-128.
        if let Ok(key) = SigningKey::from_slice(&bytes) {
            return Ok((bytes.to_vec(), address_of(&key)));
        }
    }
}

/// The Ethereum address of a private key.
pub(crate) fn address_of_private_key(private_key: &[u8]) -> Result<String> {
    let key = SigningKey::from_slice(private_key).map_err(|e| anyhow!("invalid private key: {e}"))?;

    Ok(address_of(&key))
}
