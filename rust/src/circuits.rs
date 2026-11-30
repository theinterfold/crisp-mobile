//! The compiled Noir artifacts, embedded in the binary, and their parsed forms.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};

use anyhow::{anyhow, Context, Result};
use noirc_abi::Abi;
use serde::Deserialize;

use crate::api::crisp::{Census, Preset};

const INSECURE_ENCRYPTION: &str = include_str!("../../circuits/insecure-64/user_data_encryption.json");
const INSECURE_CRISP: &str = include_str!("../../circuits/insecure-64/crisp.json");
const INSECURE_CRISP_ONCHAIN: &str = include_str!("../../circuits/insecure-64/crisp_onchain.json");
const SECURE_ENCRYPTION: &str = include_str!("../../circuits/secure-8192/user_data_encryption.json");
const SECURE_CRISP: &str = include_str!("../../circuits/secure-8192/crisp.json");
const SECURE_CRISP_ONCHAIN: &str = include_str!("../../circuits/secure-8192/crisp_onchain.json");
const FOLD: &str = include_str!("../../circuits/fold.json");
const FOLD_ONCHAIN: &str = include_str!("../../circuits/fold_onchain.json");

impl Preset {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Preset::Insecure64 => "insecure-64",
            Preset::Secure8192 => "secure-8192",
        }
    }

}

impl Census {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Census::Merkle => "merkle",
            Census::Onchain => "onchain",
        }
    }

}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Kind {
    Encryption,
    Ballot,
    Fold,
}

/// Identifies one circuit. The fold ignores the preset and the encryption ignores the census (the
/// constructors normalize the unused field), so a key is also the verification-key cache key.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct CircuitKey {
    pub preset: Preset,
    pub census: Census,
    pub kind: Kind,
}

impl CircuitKey {
    pub fn encryption(preset: Preset) -> Self {
        Self { preset, census: Census::Merkle, kind: Kind::Encryption }
    }

    pub fn ballot(preset: Preset, census: Census) -> Self {
        Self { preset, census, kind: Kind::Ballot }
    }

    pub fn fold(census: Census) -> Self {
        Self { preset: Preset::Insecure64, census, kind: Kind::Fold }
    }

    /// The proof settings the SDK uses for this circuit.
    pub fn settings(self) -> barretenberg_rs::generated_types::ProofSystemSettings {
        match self.kind {
            // `noir-recursive-no-zk`
            Kind::Encryption | Kind::Ballot => settings("poseidon2", true),
            // `evm`
            Kind::Fold => settings("keccak", false),
        }
    }

    pub fn label(self) -> &'static str {
        match self.kind {
            Kind::Encryption => "encryption",
            Kind::Ballot => "ballot",
            Kind::Fold => "fold",
        }
    }

    fn source(self) -> &'static str {
        match (self.kind, self.preset, self.census) {
            (Kind::Fold, _, Census::Merkle) => FOLD,
            (Kind::Fold, _, Census::Onchain) => FOLD_ONCHAIN,
            (Kind::Encryption, Preset::Insecure64, _) => INSECURE_ENCRYPTION,
            (Kind::Encryption, Preset::Secure8192, _) => SECURE_ENCRYPTION,
            (Kind::Ballot, Preset::Insecure64, Census::Merkle) => INSECURE_CRISP,
            (Kind::Ballot, Preset::Insecure64, Census::Onchain) => INSECURE_CRISP_ONCHAIN,
            (Kind::Ballot, Preset::Secure8192, Census::Merkle) => SECURE_CRISP,
            (Kind::Ballot, Preset::Secure8192, Census::Onchain) => SECURE_CRISP_ONCHAIN,
        }
    }
}

fn settings(oracle_hash_type: &str, disable_zk: bool) -> barretenberg_rs::generated_types::ProofSystemSettings {
    barretenberg_rs::generated_types::ProofSystemSettings {
        ipa_accumulation: false,
        oracle_hash_type: oracle_hash_type.to_string(),
        disable_zk,
        optimized_solidity_verifier: false,
    }
}

pub(crate) struct Circuit {
    /// Base64 of the gzipped ACIR, as noir_rs's `execute` takes it.
    pub bytecode: String,
    /// The uncompressed ACIR Barretenberg takes.
    pub acir: Vec<u8>,
    pub abi: Abi,
}

#[derive(Deserialize)]
struct Artifact {
    bytecode: String,
    abi: Abi,
}

fn parse(key: CircuitKey) -> Result<Circuit> {
    let artifact: Artifact = serde_json::from_str(key.source())
        .with_context(|| format!("parsing the {} circuit artifact", key.label()))?;
    let acir = noir_rs::circuit::get_acir_buffer_uncompressed(&artifact.bytecode).map_err(|e| anyhow!(e))?;

    Ok(Circuit { bytecode: artifact.bytecode, acir, abi: artifact.abi })
}

/// The parsed circuit, loaded on first use and kept for the life of the process.
pub(crate) fn load(key: CircuitKey) -> Result<Arc<Circuit>> {
    static CACHE: LazyLock<Mutex<HashMap<CircuitKey, Arc<Circuit>>>> = LazyLock::new(Default::default);

    if let Some(circuit) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
        return Ok(circuit.clone());
    }
    let circuit = Arc::new(parse(key)?);
    CACHE.lock().unwrap_or_else(|e| e.into_inner()).insert(key, circuit.clone());

    Ok(circuit)
}
