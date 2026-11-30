//! The census Merkle tree: `hashLeaf`, the LeanIMT and `generateMerkleProof` of the SDK.
//!
//! The hash is circom's Poseidon over BN254 with two inputs (poseidon-lite's `poseidon2`), which
//! `light-poseidon` implements.

use anyhow::{anyhow, bail, Result};
use ark_bn254::Fr;
use ark_ff::{BigInteger, PrimeField};
use light_poseidon::{Poseidon, PoseidonHasher};
use num_bigint::BigUint;
use num_traits::Num;

/// `MERKLE_TREE_MAX_DEPTH` of the SDK: hard-coded in the circuit.
pub(crate) const MERKLE_TREE_MAX_DEPTH: usize = 20;

#[derive(Debug)]
pub(crate) struct MerkleProof {
    pub root: BigUint,
    /// Number of siblings before padding.
    pub length: usize,
    /// Path bits, zero-padded to `MERKLE_TREE_MAX_DEPTH`.
    pub indices: Vec<bool>,
    /// Siblings, zero-padded to `MERKLE_TREE_MAX_DEPTH`.
    pub siblings: Vec<BigUint>,
}

struct Hasher(Poseidon<Fr>);

impl Hasher {
    fn new() -> Result<Self> {
        Poseidon::<Fr>::new_circom(2).map(Self).map_err(|e| anyhow!("poseidon init: {e}"))
    }

    fn hash(&mut self, a: &BigUint, b: &BigUint) -> Result<BigUint> {
        let out = self.0.hash(&[to_fr(a)?, to_fr(b)?]).map_err(|e| anyhow!("poseidon hash: {e}"))?;

        Ok(BigUint::from_bytes_be(&out.into_bigint().to_bytes_be()))
    }
}

fn to_fr(value: &BigUint) -> Result<Fr> {
    if *value >= BigUint::from_bytes_be(&Fr::MODULUS.to_bytes_be()) {
        bail!("value {value} does not fit the BN254 scalar field");
    }

    Ok(Fr::from_be_bytes_mod_order(&value.to_bytes_be()))
}

/// `BigInt(string)` of JavaScript for the shapes that reach it: `0x` hex or decimal.
pub(crate) fn parse_big(value: &str) -> Result<BigUint> {
    let value = value.trim();
    let parsed = match value.strip_prefix("0x").or_else(|| value.strip_prefix("0X")) {
        Some(hex) => BigUint::from_str_radix(hex, 16),
        None => BigUint::from_str_radix(value, 10),
    };

    parsed.map_err(|e| anyhow!("invalid integer {value:?}: {e}"))
}

/// A Merkle leaf returned by the CRISP server or supplied as an integer (`parseMerkleLeaf`).
fn parse_leaf(leaf: &str) -> Result<BigUint> {
    // The server's persisted tree format is a fixed-width, unprefixed hexadecimal string.
    if leaf.len() == 64 && !leaf.starts_with("0x") && leaf.bytes().all(|b| b.is_ascii_hexdigit()) {
        return BigUint::from_str_radix(leaf, 16).map_err(|e| anyhow!("invalid leaf {leaf:?}: {e}"));
    }

    parse_big(leaf)
}

/// `hashLeaf`: `poseidon2([address.toLowerCase(), balance])`.
pub(crate) fn hash_leaf(address: &str, balance: &BigUint) -> Result<BigUint> {
    let address = parse_big(&address.to_lowercase())?;

    Hasher::new()?.hash(&address, balance)
}

/// `generateMerkleProof`: the LeanIMT proof of the leaf for `(address, balance)` among `leaves`,
/// padded to the circuit's fixed depth.
pub(crate) fn generate_merkle_proof(balance: &BigUint, address: &str, leaves: &[String]) -> Result<MerkleProof> {
    let mut hasher = Hasher::new()?;
    let leaf = hasher.hash(&parse_big(&address.to_lowercase())?, balance)?;
    let leaves = leaves.iter().map(|l| parse_leaf(l)).collect::<Result<Vec<_>>>()?;
    let Some(mut index) = leaves.iter().position(|candidate| *candidate == leaf) else {
        bail!("Leaf not found in the tree");
    };

    // LeanIMT: a node without a right sibling moves up unchanged.
    let mut level = leaves;
    let mut siblings = Vec::new();
    let mut bits = Vec::new();
    while level.len() > 1 {
        if index % 2 == 1 {
            siblings.push(level[index - 1].clone());
            bits.push(true);
        } else if index + 1 < level.len() {
            siblings.push(level[index + 1].clone());
            bits.push(false);
        }
        let mut next = Vec::with_capacity(level.len().div_ceil(2));
        for pair in level.chunks(2) {
            next.push(match pair {
                [left, right] => hasher.hash(left, right)?,
                [only] => only.clone(),
                _ => unreachable!(),
            });
        }
        level = next;
        index /= 2;
    }

    let length = siblings.len();
    if length > MERKLE_TREE_MAX_DEPTH {
        bail!("Merkle proof of depth {length} exceeds the circuit's maximum depth {MERKLE_TREE_MAX_DEPTH}");
    }
    siblings.resize(MERKLE_TREE_MAX_DEPTH, BigUint::default());
    bits.resize(MERKLE_TREE_MAX_DEPTH, false);

    Ok(MerkleProof { root: level.swap_remove(0), length, indices: bits, siblings })
}
