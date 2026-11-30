//! Command-line front end of `crisp_core::api::crisp::bench`, for desktop testing and for running
//! on Android over adb.
//!
//!   bench <insecure-64|secure-8192> <merkle|onchain> <base|full> [runs] [srs g1.dat]
//!
//! The SRS path may also come from `CRISP_SRS`; with neither, the points are downloaded.
//! `LOW_MEMORY=1` turns on Barretenberg's file-backed memory mode.

use crisp_core::api::crisp::{bench, set_low_memory_mode, Census, Preset, ProofMode};

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let usage = || anyhow::anyhow!("usage: {} <insecure-64|secure-8192> <merkle|onchain> <base|full> [runs] [srs g1.dat]", args[0]);

    let preset = match args.get(1).map(String::as_str) {
        Some("insecure-64") => Preset::Insecure64,
        Some("secure-8192") => Preset::Secure8192,
        _ => return Err(usage()),
    };
    let census = match args.get(2).map(String::as_str) {
        Some("merkle") => Census::Merkle,
        Some("onchain") => Census::Onchain,
        _ => return Err(usage()),
    };
    let mode = match args.get(3).map(String::as_str) {
        Some("base") => ProofMode::Base,
        Some("full") => ProofMode::Full,
        _ => return Err(usage()),
    };
    let runs = args.get(4).map(|r| r.parse()).transpose()?.unwrap_or(2);
    let srs = args.get(5).cloned().or_else(|| std::env::var("CRISP_SRS").ok());

    if std::env::var("LOW_MEMORY").is_ok_and(|v| v == "1") {
        set_low_memory_mode(true);
    }
    println!("{}", bench(preset, census, mode, runs, srs)?);

    Ok(())
}
