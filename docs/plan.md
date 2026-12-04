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

## What exists (milestone 1)

| Part | State |
|---|---|
| `rust/` `crisp_core` | `prepare_ballot`, `sign_ballot`, `attach_signature`, `prove_base`, `prove_full`, `prove_full_with_progress`, `verify_*`, `bench`, plus the Ethereum side: `encode_solidity_proof`, `ballot_digest`, `committee_key_commitment`, `ciphertext_commitment`, `preset_params`, `generate_voter_key`. 20 tests and 2 heavy ignored tests: witnesses, Merkle, signature, Solidity envelope, EIP-712 digest and commitments equal the SDK, viem and the live Sepolia contracts |
| `circuits/` | Compiled circuits exported from `@crisp-e3/sdk` 0.29.0 (`scripts/export-circuits.mjs`) |
| `app/` | Flutter app (Flutter 3.50), two tabs. **Vote**: Sepolia CRISP rounds (voter key in the OS keystore, committee key and census checked against Sepolia, native proving, relay through the CRISP server, receipt and tally, all rounds). **Polls**: Aztec polls (ZKPassport registration, native proving through the Aztec engine, `docs/aztec-polls.md`). The proving benchmark is command-line only (`examples/bench.rs`, `scripts/android-bench.sh`) |
| Sepolia | Three test rounds requested for the app; an iPhone 17 Pro cast a ballot in round 3 (the Sepolia CRISP vote flow, since retired) |
| Android | arm64, Android 11+ (API 30: the libc++ that Barretenberg's Android library needs). Tested on the arm64 emulator only |
| iOS | Runs on an iPhone 17 Pro (iOS 27.0.1), signed with a free Apple ID (`docs/run-on-phones.md`) |

## CRISP client features to port (from `@crisp-e3/sdk` 0.29.0 and the two apps)

| Feature | Web source | Where it goes | Notes |
|---|---|---|---|
| Ballot: encrypt, inputs, witness, proofs | `vote.ts`, `circuitInputs.ts` | Rust (done) | |
| Ballot digest (`CRISPProgram.ballotDigest`) | contract read | Rust (done) + Dart check | computed locally (EIP-712), compared with the contract read |
| Round state, BFV params, input window | `round.ts`, `state.ts` | Dart (done) | JSON-RPC reads through the server's `/chain/rpc`; decoders tested against recorded Sepolia responses |
| Committee public key (+ authenticity check) | `committeeKey.ts` | Dart fetch + Rust check (done) | the server gives the key bytes; the app compares their commitment with `Interfold.getE3`. It does not scan the registry logs |
| Slot head / previous ciphertext (re-vote, mask) | `slotHead.ts`, `headRule.ts`, `da.ts` | Dart (head read + commitment check, done); re-vote and mask screens open | the app takes the head from `state/previous-ciphertext`, not from DA readers |
| Census: token holders, Merkle leaves | `api.ts` (`getTokenHolderHashes`) | Dart (done) + Rust (done) | the app compares the Merkle root with `getRoundData` |
| On-chain voting power | `getOnchainVotingPower` | Dart (read done) | governance census; no live round tested |
| Submit a ballot on Ethereum | `encodeSolidityProof` (`envelope.ts`) + server `broadcastVote` | Rust (encoding, done) + Dart (relay, done) | the server pays the gas. The wallet path (`send_from_wallet`) is not offered |
| Results | `decodeTally`, `getRoundResult` | Dart (done) | `CRISPProgram.decodeTally`, then `state/result` |
| Wallet / slot key | wagmi (web) | Dart (done) | generated in Rust, stored with `flutter_secure_storage`; no wallet connection |
| Aztec path (poll app): PXE, account, `cast`, staging pass, register | `@crisp-e3/aztec`, aztec.js | Hidden WebView engine (`web/`) with native proving | done; `docs/aztec-polls.md` |
| ZKPassport registration | ZKPassport app + `@zkpassport/sdk` (`lib/zkpassport.ts`, `PassportStep.tsx`) | The SDK in the engine page; the bridge socket opens in Dart with the poll's Origin | done up to the passport scan; `docs/aztec-polls.md` |
| Browse all rounds | `state/all`, board | Rounds lists on the Vote and Polls tabs | done |

## Decisions and risks

1. **Memory: not a blocker (emulator).** A full secure-8192 ballot peaks at 3.4 GiB in the app on
   an 8-core arm64 emulator with 8 GB RAM, and at 2.9 GiB with 4 GB RAM; nothing was stopped for
   memory. The Mac peaks higher (5.4 GB) because Barretenberg uses 30 threads there. Confirm on
   real phones (`docs/run-on-phones.md`).
2. **Aztec: done.** aztec.js runs in a hidden WebView served by an in-app loopback server. Its
   Barretenberg calls go to the native `bbapi` of `crisp_core` (ClientIVC 2.2 s on the simulator).
   See `docs/aztec-polls.md`.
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
   Aztec (decision 2). The app runs the SDK in the engine page. The WebView cannot set the bridge
   `Origin`, so Dart opens the socket (`docs/aztec-polls.md`).

## Next slice

Finish and extend the Ethereum path:
1. **Verify the first live ballot on a device.** The app, the parity tests and the round requests
   are done (that flow is retired). The emulator was stopped before the ballot was cast, so
   the acceptance by the live server and the Sepolia `publishInput` transaction are not yet shown.
   Start the emulator, install the APK, open a round (the request commands are in
   the retired Sepolia CRISP vote flow) and cast.
2. Re-vote and mask (the Rust inputs and the slot-head check already exist; add the screens and the
   mask target choice from `GET state/eligible-addresses`).
3. On-chain census rounds (governance): the Rust circuit and the `votingPowerOf` read exist; test
   them with a round of that kind.
4. Proving memory on real phones, then the Aztec path (decision 2) and ZKPassport (decision 5).
