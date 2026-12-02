# CRISP mobile

A Flutter app for iOS and Android that votes in CRISP rounds and makes every zero-knowledge
proof on the phone, with a native Rust prover (Barretenberg 6.0.0 through `noir_rs`).

| Folder | Content |
|---|---|
| `rust/` | `crisp_core`: ballot encryption, circuit inputs, witnesses, proofs, census, signatures |
| `app/` | Flutter app. It calls `crisp_core` through flutter_rust_bridge 2.13 |
| `circuits/` | Compiled circuits from `@crisp-e3/sdk` 0.29.0 (`scripts/export-circuits.mjs`) |
| `docs/run-on-phones.md` | Build and run the benchmark on Android and iPhone |
| `docs/sepolia-voting.md` | Vote in a Sepolia CRISP round from the app; request a test round |
| `docs/plan.md` | Architecture, features to port, risks, next slice |

## Develop

```sh
export PATH="$HOME/.cargo/bin:$HOME/development/flutter/bin:$PATH"
cd rust && cargo test --release          # SDK parity and proof tests
cargo run --release --example bench -- insecure-64 merkle base 2
cd ../app && flutter_rust_bridge_codegen generate   # after a change to rust/src/api
```
