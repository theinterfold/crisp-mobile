# CRISP mobile (Flutter): plan

## Goal

A Flutter app for iOS and Android that votes in CRISP rounds with every zero-knowledge step done
natively on the phone. First CRISP, then ZKPassport (registration with a passport or ID card)
inside the same app.

## Architecture

```text
Flutter (Dart): screens, wallet, network calls, state
   │  flutter_rust_bridge (generated: app/lib/src/rust, rust/src/frb_generated.rs)
   ▼
crisp_core (Rust, rust/):
   BFV encryption + circuit inputs  ← zk-inputs (CRISP repository, same code as the web SDK's WASM)
   witness generation               ← noirc_abi + noir_rs ACVM (Noir 1.0.0; circuits are rc.3)
   proofs + verification keys       ← noir_rs over Barretenberg 6.0.0 (prebuilt static library)
   census (LeanIMT, Poseidon), ECDSA ballot signature, keccak digest
```

Rule: anything that must produce the same bytes as `@crisp-e3/sdk` lives in Rust and is tested
against the SDK. Dart holds UI, networking and storage.

## What exists (milestone 0, done)

| Part | State |
|---|---|
| `rust/` `crisp_core` | `prepare_ballot`, `sign_ballot`, `attach_signature`, `prove_base`, `prove_full`, `verify_*`, `bench`. 15 tests: witnesses equal the SDK's, proofs verify, Merkle and signature match viem / the SDK |
| `circuits/` | Compiled circuits exported from `@crisp-e3/sdk` 0.29.0 (`scripts/export-circuits.mjs`) |
| `app/` | Flutter app (Flutter 3.50) with a benchmark screen calling `bench` |
| Android | arm64, Android 11+ (API 30: the libc++ that Barretenberg's Android library needs) |
| iOS | Project ready; needs Xcode to build (see `docs/run-on-phones.md`) |

## CRISP client features to port (from `@crisp-e3/sdk` 0.29.0 and the two apps)

| Feature | Web source | Where it goes | Notes |
|---|---|---|---|
| Ballot: encrypt, inputs, witness, proofs | `vote.ts`, `circuitInputs.ts` | Rust (done) | |
| Ballot digest (`CRISPProgram.ballotDigest`) | contract read | Dart (eth_call) | the bench builds it locally |
| Round state, BFV params, input window | `round.ts`, `state.ts` | Dart | JSON-RPC reads; ABI from `@crisp-e3/contracts` |
| Committee public key (+ authenticity check) | `committeeKey.ts` | Dart fetch + Rust check | `isCommitteeKeyAuthentic` needs the BFV commitment: Rust (`zk-inputs`) |
| Slot head / previous ciphertext (re-vote, mask) | `slotHead.ts`, `headRule.ts`, `da.ts` | Dart (reads) + Rust (ciphertext checks) | DA readers: HTTP / Avail |
| Census: token holders, Merkle leaves | `api.ts` (`getTokenHolderHashes`) | Dart | tree + proof in Rust (done) |
| On-chain voting power | `getOnchainVotingPower` | Dart | governance census |
| Submit a ballot on Ethereum | `encodeSolidityProof` (`envelope.ts`) + wallet tx or server `broadcastVote` | Rust (encoding) + Dart (send) | |
| Results | `decodeTally`, `getRoundResult` | Dart | |
| Wallet / slot key | wagmi (web) | Dart | WalletConnect / embedded key; key storage in the OS keystore |
| Aztec path (poll app): PXE, account, `cast`, staging pass, register | `@crisp-e3/aztec`, aztec.js | **open** | no Dart or Rust Aztec client exists |
| ZKPassport registration | ZKPassport app + `@zkpassport/*` | phase 2 | their mobile app (Expo, Apache 2.0) has native NFC + proving modules; Rust prover is the same (`noir_rs`) |

## Decisions and risks

1. **Memory (blocker for secure-8192 on phones).** Proving one secure-8192 circuit peaks at
   3.3 to 4.7 GB on a Mac (encryption 4.7, ballot 3.9, fold 3.3), with precomputed verification
   keys. Barretenberg's low-memory mode did not lower it. Measure on phones first; insecure-64
   stays under 0.5 GB per circuit.
2. **Aztec.** The poll app casts ballots on Aztec, and every Aztec transaction needs the PXE
   (private execution, kernel proofs). There is no native client. Options: a JavaScript engine in
   the app running aztec.js with native proving through Rust, or Aztec-free rounds on Ethereum
   first. Start with Ethereum rounds (governance path); decide Aztec after the phone numbers.
3. **Witness time.** Native witness generation takes 2 to 7 s per secure-8192 circuit because
   `noir_rs::execute` re-parses the bytecode each call. Cache the parsed program (`nargo` direct).
4. **Verification keys.** Ship precomputed keys per circuit (computing them takes 3 to 5 s each
   for secure-8192).

## Next slice (after the phone benchmark)

Vote in an Ethereum CRISP round from the app, end to end on Sepolia:
1. Dart: read a round (state, input window, committee key, BFV params) from a configured
   `CRISPProgram` + Interfold.
2. Rust: authenticate the committee key; build, sign and prove a full ballot; encode the
   Solidity proof envelope.
3. Dart: submit (wallet or CRISP server relay) and show the receipt; read the result.
