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
| ZKPassport registration | ZKPassport app + `@zkpassport/sdk` (`lib/zkpassport.ts`, `PassportStep.tsx`) | Dart (request URL, bridge) | see decision 5 |

## Decisions and risks

1. **Memory: not a blocker (emulator).** A full secure-8192 ballot peaks at 3.4 GiB in the app on
   an 8-core arm64 emulator with 8 GB RAM, and at 2.9 GiB with 4 GB RAM; nothing was stopped for
   memory. The Mac peaks higher (5.4 GB) because Barretenberg uses 30 threads there. Confirm on
   real phones (`docs/run-on-phones.md`).
2. **Aztec.** The poll app casts ballots on Aztec, and every Aztec transaction needs the PXE
   (private execution, kernel proofs). There is no native client. Options: a JavaScript engine in
   the app running aztec.js with native proving through Rust, or Aztec-free rounds on Ethereum
   first.
3. **Witness time: done.** Each circuit's program is parsed once (`nargo::ops::execute_program`
   on a cached `Program`). Secure-8192 witnesses now take 1.5 s (encryption) and 0.9 s (ballot)
   on the emulator.
4. **Verification keys: done.** The 8 keys are in `circuits/**/*.vk.json`, embedded in the
   binary. The ignored test `vk_files_match_circuits` checks them, and `UPDATE_VKS=1`
   regenerates them after a circuit export.
5. **ZKPassport.** The web poll app asks the official ZKPassport app for an `outer_count_N` proof
   (age, nationality, bound to the voter's Aztec address), receives it over ZKPassport's encrypted
   WebSocket bridge, and registers it on Aztec. The Flutter app can do the same: open the request
   URL (universal link to the ZKPassport app, with a return link) and implement the bridge's
   receiving side in Dart (secp256k1 ECDH, AES-GCM, JSON-RPC over `wss://bridge.zkpassport.id`).
   There is no official native SDK, so this follows the open-source `@zkpassport/sdk` and
   `@obsidion/bridge`. Reading the passport and proving inside our own app is not possible:
   the verifier accepts face-match proofs only from the official app. Registration still needs
   Aztec (decision 2).

## Next slice (after the phone benchmark)

Vote in an Ethereum CRISP round from the app, end to end on Sepolia:
1. Dart: read a round (state, input window, committee key, BFV params) from a configured
   `CRISPProgram` + Interfold.
2. Rust: authenticate the committee key; build, sign and prove a full ballot; encode the
   Solidity proof envelope.
3. Dart: submit (wallet or CRISP server relay) and show the receipt; read the result.
