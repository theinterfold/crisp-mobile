# Aztec polls in the app

The **Polls** tab runs the poll flow of the CRISP poll web app (`crisp-signal/app`) on the phone.
A voter registers once with a passport (ZKPassport), then votes privately on Aztec. Every proof is
made on the phone.

## How it works

```text
Flutter (Dart)                         hidden WebView (page + Web Worker)
  AztecEngine ──runJavaScript──►  page.ts ──► worker.ts: PXE, wallet, CrispAztec,
              ◄──JavaScriptChannel──┘            staging pass, register, cast
  LoopbackServer (127.0.0.1:8765)  ◄── fetch /__bbapi (msgpack bytes of bb.js)
  └─ crisp_core: bbapi_call ──► native Barretenberg (one copy, one SRS)
  crisp_core: prepare_ballot, sign_ballot, prove_base (the two ballot proofs)
```

- `web/` is a Vite project. `scripts/build-web.sh` builds it into `app/assets/web` (about 85 MB, not
  committed). Run the script before `flutter run`, `flutter test` or `flutter build`.
- The engine is the Aztec stack of the web app: `@aztec-labs/*` 6.0.0, `@crisp-e3/aztec` 0.29.0,
  `@zkpassport/sdk` 0.21.0. The worker routes every `Barretenberg.new` to native code. This covers the
  ClientIVC proofs of the PXE and the staging pass proof. The page has no WASM prover.
- `crisp_core` exports `bbapi_call(bytes) -> bytes` (the C `bbapi` of the linked Barretenberg). The
  BN254 SRS is the one `init_srs` loads for ballots. The engine sends only the Grumpkin SRS (4 MB).
- The PXE store is persistent (OPFS in the WebView). The worker falls back to a memory store when the
  persistent store does not open in 15 s, and the app says so ("The wallet store did not open; using a
  temporary one").
- The engine starts in the background when the app opens (`AztecPolls.connect`: SRS check, WebView,
  worker, account, poll contract). Registration and voting share that start, or start it again if it
  failed. While it runs, the step and its elapsed time show (`StartStep`; the worker reports
  `connect` progress events).
- **Parameter sets.** A poll names its BFV parameter set on Ethereum (`E3.paramSet`) and the app proves with the circuits of that set
  (`app/lib/src/aztec/param_sets.dart`): set 4 is `insecure-64` (Sepolia's ciphernodes), set 3 is `secure-8192` (production). Both
  circuit sets are in the binary; a poll of any other set is refused before anything is proved. A `CrispAztec` deployment pins the
  verification-key hashes of one set, so after proving the app reads them from the contract (`baseVkHashes` of the engine) and stops, before
  it stages anything, when the proofs' keys hash to something else. The staging pass, the masks' transactions and the engine do not depend on
  the set. A secure-8192 ciphertext is 369 kB (1.3 kB for insecure-64); it travels hex-encoded through the engine's `stage` call and is kept in
  the poll's JSON files, never the keystore. Numbers: `run-on-phones.md`.
- The Sepolia ballot proof peaks at about 4 GiB, so while one is made the app stops the engine (the WebView:
  about 340 MB of footprint idle on the simulator, plus the GPU process) and starts it again afterwards
  (`BallotProving`, `AztecEngine.pause` / `resume`). Polls reads wait meanwhile.
- The ZKPassport registry was upgraded on 2 Dec 2025, and `@zkpassport/aztec` 0.1.0-beta still bundles
  the previous artifact. `web/src/register.ts` registers with the artifact of the deployed build
  (`web/src/zkpassport-registry/`, pinned to a zkpassport-packages commit), which
  `registerZKPassportRegistry` accepts only when its class is the registry's current class on the node.
  The CrispAztec of the board differs from the one `@crisp-e3/aztec` 0.29.0 bundles in its class and in the proof capsule
  (`vk ‖ proof ‖ public_inputs ‖ circuit_version`), so `register.ts` connects with the vendored artifact of CRISP PR #27
  and builds that capsule.
- iOS invalidates the sockets of a suspended app, and the engine page is served by the app's loopback server (`127.0.0.1:8765`). After a
  long stay in the background the server can be dead, and the first chunk of the engine the page had not loaded yet failed to import
  ("Importing a module script failed.", a TypeError; reproduced on the simulator by closing the server and importing an unloaded chunk). On
  resume, and before the next command, the app asks the server's `/__health` and, if it does not answer, binds it again on the same port
  (the origin, and with it the PXE store, belong to it). The worker also imports everything a later command needs (`@crisp-e3/aztec`,
  `@crisp-e3/sdk`, `register`) during `connect`, and records `command … started/done` and `stage:` / `cast:` steps in its trace.
- Timings: every engine command returns where its time went, per phase (`web/src/perf.ts`): wall time, Aztec node calls by method, the
  PXE's sync and anchor block reads, and the ACVM's witness generation split into compute and waits for its oracle callbacks. The vote
  and registration panels have a "Copy timings" button with that and the per-call timings of the vote's check step. Each phase also
  reports node requests that failed and were sent again, the longest time the worker's event loop was stalled (a 100 ms timer that fires
  seconds late: a suspended WebView or a synchronous job, not a slow network), and each command lists the native prover's calls (per
  `bbapi` command: count, total, longest), the PXE's own simulation, witness and ClientIVC times, and when the app went to the
  background or came back (a locked screen suspends the app and its WebView).
- The native prover patch (`Barretenberg.new`, `web/src/native-bb.ts`) runs when that module loads, in every evaluation of the worker: in
  WKWebView the worker's entry chunk is evaluated twice (the dynamic chunks import it again), and the PXE's prover uses the second copy,
  which an install in `start()` left unpatched. That copy proved in WASM inside the WebView, with bb.js's IndexedDB SRS cache; the
  failures "Attempt to get a record from database without an in-progress transaction" and "rejected with null" came from there. The
  worker's trace list and bbapi statistics live on the worker's global for the same reason. A ClientIVC proof of an empty transaction
  takes 2.3 s natively (13 s in WASM) on the simulator.
- `scripts/check-worker-idb.mjs` (run by `build-web.sh`) fails the build if any chunk the worker loads mentions IndexedDB, and in the
  worker's bundle `idb-keyval` is replaced by a module that throws.
- The engine worker uses no IndexedDB: bb.js's `GrumpkinCrs` caches the SRS in it (idb-keyval, a connection kept for the worker's
  life, which WebKit can drop while iOS suspends the app), so `native-bb.ts` downloads the Grumpkin points itself (HTTP cache).
  A failed command returns the error's name, the last steps the worker took (`trace.ts`) and its stack; the app shows them behind the
  message (`EngineException.diagnostics`).
- The PXE's operation queue crashes on a rejection with `null` ("null is not an object (evaluating 'e.name')") and hides the real error.
  `nameNonErrorRejections` (worker.ts) turns such a rejection into an `Error` naming the stage, the value and what the PXE was doing.
  `src/acvm-shim.ts` (a Vite alias of `@aztec-foundation/noir-acvm_js`) does the same for the ACVM and its oracle callbacks, naming the
  circuit, the time and the last oracle. The source of the `null` seen on an iPhone after the ZKPassport hand-off is not found yet.
- A proof of a mock (test) document (nullifier type 2 or 3, public input `K + 2`) is refused when the proof arrives if the poll takes real
  documents only (`selectOuterProof`); the contract would reject it with "nullifier type requires dev mode" after the simulation. The
  proof capsule built by `register.ts` equals, field for field, the verifier fixture of CRISP PR #27 (`AGE_FIXTURE_BLOB`).
- A failed command's error has a "Copy details" button: the message, the error name, the worker's last 60 steps (including `register:`,
  `prove:` ClientIVC phases and the native `bbapi` calls over 1 s or that failed) and the full stack.
- The ZKPassport SDK deletes the IndexedDB database `keyval-store` once per origin; bb.js keeps the worker's Grumpkin
  SRS in it. The page marks the SDK's migration as done (`keepBbCache`), because the delete blocks on the worker's open
  connection and hangs the SDK's verification, or races the worker's open.
- The keys of the phone's READER account (`secret`, `salt`, `signingKey`, which simulates views and sends nothing) and one EVM slot key
  per poll are in the OS keystore (`flutter_secure_storage`). The engine receives the account keys at start. Every sponsored transaction
  is sent from a fresh account of its own (`docs/aztec-fees.md`); a registration keeps its account's keys with its saved ZKPassport proof,
  in the keystore, until it is done.
- Ethereum reads (board, Interfold, program, IPFS metadata) run in the page with viem. The list shows
  every poll of the board and every round the CRISP server knows (`state/all`), newest first, six at a
  time.

## Registration

1. The app reads the poll and its rules from Ethereum, and the round from Aztec's public logs.
2. The engine builds the same request as `crisp-signal/app/src/lib/zkpassport.ts`: domain
   `AztecPollConfig.zkPassportDomain` (`poll-testnet.theinterfold.com` on the testnet, the mainnet define on mainnet), the program's `scopeOf(e3Id)`, `compressed` mode, `NON_SALTED`
   identifier, `age >= minAge`, nationality rule, `bind(user_address, <Aztec address>)`, `bind(chain, <Aztec network>)`.
   The proof is bound to the Aztec account and to the network (`bind(chain, aztec_testnet)`):
   `AztecPollConfig.zkPassportAztecNetwork` is `aztec_testnet`, which the CrispAztec of the board (CRISP PR #27)
   verifies. Null binds the account only, for a contract with an older verifier (it commits to `user_address`
   alone, and a chain-bound proof fails with "param commitment mismatch"). An unknown value is refused.
3. `url_launcher` opens `request.url` (`https://zkpassport.id/r?...`) as a universal link. The
   request carries the return link `crispvote://passport`. The scheme is in `Info.plist` and the
   Android manifest. The link only brings the app to the front.
4. The proof arrives over the encrypted bridge. The SDK replays missed messages. When the app
   returns from the background, the app closes its bridge sockets, and the bridge reconnects and
   replays.
5. `selectOuterProof` picks the `outer_count_N` proof and checks the circuits version. Then
   `CrispAztec.register` runs: the PXE executes it and native Barretenberg proves it.

### The domain check (evidence)

The bridge server tells the ZKPassport app the `Origin` header of the request's creator. The app
compares it with the request domain. A WebView page can only send `http://127.0.0.1:<port>`.
So the page's `WebSocket` for `wss://bridge.zkpassport.id` is a proxy (`wsproxy.ts`), and the app
opens the real socket with `Origin: https://<zkPassportDomain>` (`AztecPollConfig.bridgeOrigin`: `https://poll-testnet.theinterfold.com` on the testnet).

`dart:io` writes header names in lower case, and the server reads only the exact name `Origin`. The
app does the upgrade by hand and keeps the case (`HttpHeaders.add(..., preserveHeaderCase: true)`).

Test with the official `@obsidion/bridge` joiner (pinned origin) against a request that the engine
created in the iOS simulator: `secure channel established; bridge origin https://poll.theinterfold.com`,
and the engine reported `bridgeConnected` and `requestReceived`. A creator without the fix gave the
joiner `Origin on connect none does not match expected origin`. The ZKPassport app itself was not
tested: it needs a passport.

## Vote

`CastSession` follows `submitBallot` of the web app:

1. Check the round, the committee key (Aztec log, Interfold, server, and the commitment computed
   from the key bytes), the server wiring and the slot head.
2. `prepare_ballot` (insecure-64, Merkle census rebuilt from the Aztec logs), EIP-712 digest, slot
   signature, `prove_base` (two proofs). The app checks the public inputs and the field counts
   (115 and 410) before it sends anything.
3. The worker builds the staging pass (native proof), stages the ciphertext with the server and
   verifies the attestation.
4. The worker sends `cast`. The PXE runs it and native Barretenberg makes the ClientIVC proof. The vote is shown as sent when the
   node accepts the transaction; the app then waits in the background for the block that includes it (`confirm`). If the node
   drops the transaction or it reverts, the vote in the phone's memory goes back to what it was and the voter is asked to vote again.

### Where the time of a vote goes

- The screen stays on while a vote or a registration runs (`keepAwake`, `wakelock_plus`). A phone that locks its screen suspends the
  app, and the WebView with it. A vote on an iPhone took 6 minutes with stalls of about 30 s each: the CRISP server answered the
  staging request in 0.4 s (its Caddy log), yet the phone saw the answer 29.6 s later; three node calls that ran at once (a public data
  witness, a private logs read, the public simulation) each took 29 s while the other calls of the same kinds took 0.2 s. The
  lifecycle and event-loop lines of "Copy timings" show whether that is the cause.
- `EmbeddedWallet.sendTx` simulates the whole transaction before it proves it (the private execution once more, and the public part on
  the node) only to estimate gas and to collect authwit requests. `sendWithoutPreSimulation` (`web/src/worker.ts`) calls the
  parent's `BaseWallet.sendTx`, which declares the network's per-tx gas limit; the fee is charged for the gas used. The price is that a
  call that reverts in its public part is reported by the receipt and not before the proof.
- The node client retried a failed request silently after 1, 2 and 3 s; the engine's `nodeFetch` retries after 0.5, 1 and 2 s and
  counts each retry. The node's `getContract` answers are kept for the session (the PXE asked for the same few instances again).
- `cast` returns when the node accepts the transaction (`sendTx`); waiting for the block (3 to 9 s on the simulator) moved to `confirm`.
- Measured on the simulator (empty transaction, same code, `emptyTransaction` with and without `preSimulate`): 8.0, 9.0 and 9.4 s
  without the pre-simulation against 8.5, 10.9 and 16.3 s with it. The ballot's own transaction (larger private execution, two
  proofs verified in the circuit) cannot be run on the simulator without a registered slot.

The phone keeps each ciphertext it staged, so a re-vote extends the slot head at once.
The staging counter is used before staging, as in the web app.

The count of staging passes used is kept twice, in the poll memory file and in the keystore next to the slot key (`staging_used_v1_<poll>`):
the OS restores a file and a keystore entry on its own terms (there is no export in the app), so a slot key that comes back without its
counter would stage with spent passes. The larger of the two counts is used and neither is ever lowered (`AztecPolls.stagingUsed`).

The server's refusals of a staging pass are answered in the engine (`web/src/staging-retry.ts`, as `stageWithNextPass` of CRISP main):
`STALE_ROOT` (a member registered since the census was read) reads the census again and proves the pass again with the same counter, three
times at most; 429 (rate limit) waits 5 s doubling to 60 s and sends the same pass again, for five minutes, spending no counter; `UNKNOWN_ROOT`
sends the same pass every 5 s for three minutes. "Already used" ends the call and the host takes the next counter, as above. A pass never
names a census smaller than the one the phone read when it picked its mask target.

A ballot that loses the race for its slot (`parent is not the slot head`, or a dropped transaction once the head has moved) is made again
from the slot head, up to three attempts in all, then the voter is told so (`CastSession._watch`). Once included, the panel says whether Aztec
shows the input as the slot's head; it is confirmed once its epoch is proven.

## Mask

A mask is an empty (all-zero) encrypted ballot added to a registered slot. (Fee sponsoring puts a trust assumption on masking: IP addresses can link ticket requests; see `aztec-fees.md`, "Privacy: a trust assumption".) The poll screen offers two, as the web app does, while
the poll is open: "Mask a random voter" (a uniformly random registered slot, the phone's own included) and "Mask my own ballot". `CastSession`
runs the same path as a vote (`submitBallot` with `ballot: { kind: 'mask' }` on the web) with these differences:

- the written slot is the masked one: its head is resolved from the Aztec logs (the ciphertext from the phone's memory, else from
  the server) and the ballot is prepared with `isMaskVote`, so it adds to what the slot holds;
- no signature of the slot's key: the digest carries the SDK's placeholder `MASK_SIGNATURE`;
- the staging pass is the phone's own, for its own slot key, and takes the next staging counter. Votes and masks share the server's limit
  per slot key (`staging_max_requests`);
- the receipt is kept apart (`PollMemory.masks`): a mask never changes the phone's current vote or its choice. A mask the node drops
  or that reverts is taken out of the phone's last mask and nothing else; one whose receipt is not known yet stays until it is.

## Request a test poll

Use the poll web app's flow (`CreatePoll.tsx`): pin the metadata (`crisp-signal/poll@1`) to IPFS,
approve the fee token (MockUSDC), then call `createPoll` of the board
`0x9F2b02cacCC113F330d9803a118BD2E46F62BfA0` (Sepolia). Rules for the test poll: 2 options,
`minAge` 18, `allowMockDocuments` false, `nationalityMode` 0, parameter set 4 (insecure-64),
committee size 0 (minimum), crypto config id `0xd76c4f52…07f4`. The input window must start at least
2916 s after the request (936 randomness + 180 sortition + 1800 DKG). Watch for `KeyPublished` on
Ethereum, then `RoundOpened` and `KeyPublished` in the Aztec logs, then
`POST <server>/aztec/rounds/current`. The server routes are POST.

## Evidence (iOS simulator, Apple silicon Mac)

| Item | Result |
|---|---|
| Engine start (WebView, loopback, OPFS) | page ready in under 2 s; `opfs: true`, `indexedDB: true` |
| Poll read | board poll 2 with title, rules, windows; round open on Aztec, key relayed |
| PXE + account + SponsoredFPC + `CrispAztec.connect` | 5.6 s first start, 4.2 s after a restart (`create_account` 1098 ms, then 34 ms: the PXE persists) |
| Real Aztec transaction, native proofs | tx `0x29d44569aec3b07e2862281a28194db0205ed04bfc5faa5eafc89f0af39d965e` (block 92880), 18.7 s with the first SRS and Grumpkin load |
| Same, steady state | tx `0x0271d9bd4fad0f74911319ffd7929517357f30f7a668764c4c87107b4bd6b89d` (block 92882), 8.8 s; ClientIVC 2.2 s (`ChonkProve` 0.56 s) |
| Staging pass proof | native `CircuitProve` 0.52 s; the server refused only the unknown census root (test key, expected) |
| ZKPassport request | URL created, bridge connected, joiner test above |

Not verified: registration with a real passport, `register` and `cast` on a live registered slot,
and anything on the physical iPhone or on Android.

## Risks

- A WebView process that an app crash leaves behind can hold the OPFS store. On the simulator this
  hung `connect`; kill the orphaned `WebContent` processes. The worker now falls back to memory
  after 45 s.
- WKWebView evaluated `worker.ts` twice in one worker global (iOS 18.7). The worker installs itself
  only on the first evaluation.
- iOS can end the WebView process in the background. The ZKPassport request would be lost; the
  voter starts again.
- The engine needs about 600 MB for the PXE plus the native prover memory.
- The IPFS gateway is the dedicated one of the web app's `.env`; the public Pinata gateway did not
  serve the metadata.
