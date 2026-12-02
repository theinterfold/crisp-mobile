# Aztec spike: the CRISP poll flow's Aztec side inside a Flutter app

This spike answers one question. Can the Aztec part of the CRISP poll flow (PXE, wallet, sponsored
fees, the `CrispAztec` contract, ClientIVC proofs) run inside a Flutter app on a phone?

Short answer: **yes.** It runs in a WebView with the same JavaScript stack as the poll web app.
WebAssembly proving in the WebView is slow and single-threaded. Routing the proving calls to native
Barretenberg works and is about 10 times faster on the emulator.

Everything below was measured on the shared Android 14 arm64 emulator (8 cores, 8 GB, WebView
113.0.5672.136). The numbers vary from run to run because other jobs use the same host. The
variation is part of the result. Real phones are not measured.

## What is in this directory

| Path | Content |
|---|---|
| `web/` | Vite bundle. `src/worker.ts` builds the Aztec session (same calls as `crisp-signal/app/src/lib/aztec.ts`). `src/main.ts` is the page and the bridge. |
| `app/` | Flutter app `com.theinterfold.aztecspike`. `lib/server.dart` is the loopback HTTP server. `lib/main.dart` is the WebView and the Dart-to-JS bridge. `lib/native_bb.dart` is the FFI call to native Barretenberg. |
| `native/` | Rust crate `bbspike`. One C function, `spike_bbapi`, runs a msgpack `bbapi` request on Barretenberg 6.0.0. `examples/replay.rs` replays a saved request on the host or on the phone. |
| `scripts/` | `build-install.sh`, `sync-web.sh`, `ctl.sh`, `bench.sh`, `mem.sh`. |
| `env.sh` | Shell environment (PATH, JDK, NDK, linker). |

## How it works

```text
Flutter (Dart)
  WebViewWidget ──────────────► http://127.0.0.1:8765/index.html   (served by the app: lib/server.dart)
  JavaScriptChannel "SpikeChannel" ◄── page ◄── Web Worker (worker.ts: PXE, wallet, CrispAztec, bb.js)
  runJavaScript("window.spike.run(..)") ──► page ──► Worker
                                                         │ backend = native:  fetch POST /__bbapi  (msgpack bytes)
  server.dart ◄──────────────────────────────────────────┘
  └─ NativeBb isolate ─► dart:ffi ─► libbbspike.so: spike_bbapi ─► Barretenberg bbapi (C++, multithreaded)
```

- The page runs in a Web Worker. Android WebView refuses a synchronous `new WebAssembly.Module`
  larger than 4 KB on the main thread. The CRISP SDK does this when it loads (see "Failures").
- The server sends `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy:
  require-corp` on every response. This does not help in Android WebView (see "Threads").
- Every `bbapi` request is `msgpack([[commandName, args]])`. The native route sends the same bytes
  that bb.js would give to its WASM module, and returns the same response bytes.
- The control channel `/__ctl/*` lets a test script on the Mac drive the page through
  `adb forward tcp:8765 tcp:8765`.

## Prerequisites

- The environment of `../../docs/run-on-phones.md` (rustup `cargo`, Flutter, JDK 17, NDK 28.2).
- Node 22 or later and npm.
- An arm64 Android 11 (API 30) or later device or emulator with `adb`.
- Network access. The page downloads the BN254 SRS (`crs.aztec-labs.com`) on first use and talks to
  the Aztec testnet node.

## Build and run

1. Source the environment.

   ```sh
   cd spikes/aztec
   source env.sh
   ```

2. Build the Rust library, the web bundle and the APK. Install it and start it.

   ```sh
   # Optional: reuse a Barretenberg static library you already have. Without it, cargo downloads v6.0.0.
   export BB_LIB_DIR=/path/to/dir/with/libbb-external.a   # arm64-android build
   scripts/build-install.sh --native
   ```

   `build-install.sh` copies `libc++.so` from `../../app/android/app/src/main/jniLibs/arm64-v8a/`.
   Barretenberg's Android library needs the LLVM libc++ (see `../../rust/build.rs`).
   Leave out `--native` to skip the Rust build.

3. Keep the app in the foreground. Android freezes a background app, and the control channel stops.

4. Run a measured session. The first argument is the backend, the second is the number of
   transactions.

   ```sh
   scripts/bench.sh wasm 3
   scripts/bench.sh native 3
   ```

   Each step prints one JSON line. Memory samples go to `/tmp/aztec-spike-mem-<backend>.csv`
   (columns: epoch s, app PSS KB, WebView renderer PSS KB, total PSS KB).

5. Or run single commands.

   ```sh
   scripts/ctl.sh connect '{"backend":"native"}'   # PXE + account + SponsoredFPC; backend: wasm | native
   scripts/ctl.sh connectCrisp                      # register CrispAztec, simulate get_config
   scripts/ctl.sh readLogs                          # the five public log kinds
   scripts/ctl.sh simulateConfig                    # PXE sync + utility simulate
   scripts/ctl.sh sendEmptyTx '{}' 1500             # real sponsored private tx, proved with ClientIVC
   scripts/ctl.sh bbCallStats                       # per-bbapi-command totals
   curl -s localhost:8765/__ctl/eval -d 'self.crossOriginIsolated'   # run JS in the page
   ```

   After `connect` with one backend, reload the page (`curl localhost:8765/__ctl/reload`) before
   you connect with the other one. bb.js keeps one Barretenberg singleton per page.

6. Desktop test without Flutter: `cd web && npm run dev`, open `http://localhost:5181`.

The native library can also run without the app. Build `examples/replay` and run it with a saved
request (`replay <request.bin>`). It prints the command, the time and the response type.

## Results

### What ran on the emulator

All steps use the live deployment: node `https://aztec-testnet.drpc.org`, `CrispAztec`
`0x032392ec7fe49760082a98ab724ca7f6b2cc111818bce13bed56eef19f16bd57`.

| Step | Result |
|---|---|
| Load the page, `crossOriginIsolated`, threads | Page loads. `crossOriginIsolated=false`, `SharedArrayBuffer` undefined. |
| PXE, Schnorr initializerless account, SponsoredFPC | Works. The account needs no deployment and no fee. |
| `CrispAztec.connect` (artifact registration, `get_config` simulate) | Works. `interfold` = `0x5611c8aa…fddb`, `l1_program` = `0x3ecfb1f1…e9c8`, same as the live config. |
| Public logs | Works. RoundOpened 2, KeyPublished 2, MemberRegistered 1, InputCommitted 1, RoundClosed 2. |
| Real private transaction with WASM proving | Works. 7 transactions, all `success`. |
| Real private transaction with native proving | Works. 4 transactions, all `success`. |

The transaction is an empty call batch from the account. The fee is paid by SponsoredFPC. It runs
the account entrypoint, the FPC call and three kernel circuits, and ends with a ClientIVC proof.
It is a real private transaction, but it is not a `cast`. No `cast` is possible: the two rounds on
the contract are closed, and `register` needs a ZKPassport proof. The `cast` and `register`
circuits were measured by gate count only (below).

Transaction hashes (Aztec testnet):

| Backend | Hash | Block |
|---|---|---|
| WASM | `0x1f5ab17917de3fa5bd3cf8ccd8b12bdaf40dd28466144debe07037bf4ca5ed17` | 92321 |
| WASM | `0x242a41072025742013ba5a82d5664083495d58c71164eead46c13cb325c3b00c` | 92353 |
| WASM | `0x26cd8eaeffee62f408fc81a0819c7380c2c8dc4d56aec58425acd0c4d342ee40` | 92355 |
| WASM | `0x16feb8dafaebf5ba471db7b79cbf771b8c7cea6a3832898c399a42a5c62f6702` | 92357 |
| WASM | `0x081af66458c68ad4973613be8d7c922649aa322ca65f2bfd643f42929732930a` | 92360 |
| WASM | `0x293ebf3f5c578a5c8a911a99dfef030c5eac97524c77fa5516711747f7f5d2d2` | 92364 |
| WASM | `0x2c6b07491e89b4080df1dd1e790a5375225b0d3af3faa2d84dc4862a6e8d9736` | 92368 |
| Native | `0x183ea0b865d4d4ea8528397031be8fdb3cc75a023f5a46c8f76ea8021428a6ee` | 92340 |
| Native | `0x0280855693ee5aec2362fd27dd5377c9a5e48e91ac6e7ccec7ee05018fd52077` | 92371 |
| Native | `0x1eacc77dd8d64fe43b1db5eb830570782f60792420a702973164bbca1da75885` | 92372 |
| Native | `0x11dce6eee0916c6bc3beaea6463a3341eb7bb9ab8f34d0b9d21dbc47d19efa4d` | 92373 |
| Mac, Node, native `bb` binary (reference) | `0x0a6b83cc7d1fd787aa2db8df0cd327b7e758453b7e505fb096b35e3be66cb4b8` | 92298 |

### Time per phase (milliseconds, emulator)

Ranges cover all runs in the session list. "First" is the first run after the page loads.

| Phase | WASM in WebView | Native route |
|---|---|---|
| Import Aztec modules (dynamic imports) | 160 to 1500 | 160 to 180 |
| PXE creation (`EmbeddedWallet.create`, in-memory store) | 2800 to 7200 | 2100 to 2400 |
| Account creation | 1300 to 2200 | 1300 to 1400 |
| `CrispAztec.connect` (fetch instance, register artifact, simulate `get_config`) | 2800 to 3900 | 2800 to 2900 |
| One public-log query | 150 to 200 | 150 to 220 |
| PXE sync | 160 to 360 | 160 |
| Utility simulate `get_config` (after sync) | 230 to 1700 | 160 |
| Transaction: simulate | 440 to 1900 | 430 to 1700 |
| Transaction: kernel witness generation | 520 to 2200 | 520 to 700 |
| ClientIVC proof, total (`Barretenberg.new`, load, accumulate, prove, verify, compress) | 15 700 to 49 000 (median 22 800) | 2 250 to 6 400 (median 2 500) |
| of which `ChonkAccumulate` (5 circuits) | 5 900 to 17 600 (median 8 600) | 760 to 2 100 |
| of which `ChonkProve` | 9 300 to 29 500 (median 11 700) | 910 to 2 400 |
| Transaction: total, send to proposed block | 24 400 to 56 900 (median 32 900) | 9 500 to 13 900 (median 13 300) |
| First `Barretenberg.new` in a page (WASM: compile and SRS download; native: SRS from the page cache, 33 MB over the bridge) | 9 700 (one run) | 880 (one run) |

The rest of the native total (about 5 s to 9 s) is node submission and the wait for a proposed
block. It does not depend on the backend.

For reference: Node on the Mac made the same transaction in 15.3 s, with 8.3 s for the ClientIVC
proof. bb.js chose the native `bb` binary that ships in the package (16 threads, over a Unix
socket), so this time includes the process start and the SRS download. It is not a WASM number.

Gate counts (Mega circuit size from `chonkStats`, measured on the Mac):

| Circuit | Gates |
|---|---|
| Empty sponsored transaction: account entrypoint | 15 777 |
| SponsoredFPC `sponsor_unconditionally` | 4 975 |
| `private_kernel_init_2` | 57 095 |
| `private_kernel_reset_tail` | 69 262 |
| `hiding_kernel` | 40 502 |
| **Empty transaction, total** | **187 611** |
| `CrispAztec.cast` | 213 828 |
| `CrispAztec.register` | 23 012 |
| `CrispAztec.register_with_age_and_nationality` | 23 169 |

A `cast` transaction adds 213 828 gates to the kernel and entrypoint circuits, so it has about
2.1 to 2.5 times the gates of the measured transaction. [INFERENCE] If ClientIVC time scales with
gate count, a `cast` proof takes about 35 s to 100 s with single-thread WASM in the WebView and
about 5 s to 7 s with the native route on this emulator. The poll web app says "about a minute" in
a desktop browser. No `cast` was proved here.

### Memory (PSS, `adb shell dumpsys meminfo <pid>`)

The WebView runs in a separate renderer process (`com.google.android.webview:sandboxed_process0`).
Add it to the app process for the real cost.

| State | App | Renderer | Total |
|---|---|---|---|
| Idle, page loaded, no PXE | 100 to 115 MB | 55 MB | 160 MB |
| PXE and contracts loaded | 100 to 110 MB | 450 to 550 MB | about 600 MB |
| Peak during a WASM transaction | 107 MB | 615 to 704 MB | 720 to 811 MB |
| Peak during a native-routed transaction | 235 to 256 MB | 466 to 576 MB | 700 to 832 MB |

The native route moves the Barretenberg memory from the renderer to the app, but the total stays
about the same. It stays high because the PXE and its WASM modules remain in the renderer. The
emulator has 8 GB. Nothing was killed. [INFERENCE] A phone with 4 GB or less, and iOS (see below),
may kill a 700 MB to 800 MB WebView process.

Sizes: web bundle 70 MB (most of it the protocol-circuit artifacts), APK 69 MB (release, arm64).

## Findings

### WebView WASM proving is single-threaded

- bb.js uses WASM threads only if `crossOriginIsolated && typeof SharedArrayBuffer !== 'undefined'`
  (`fetchModuleAndThreads` in `bb.js/dest/browser/barretenberg_wasm/index.js`). The thread count is
  `navigator.hardwareConcurrency` (8 here).
- In Android WebView both conditions are false, although the server sends COOP and COEP. bb.js logs
  `threads: 1; shared memory: false` and loads the single-thread WASM module.
- `postMessage` of a shared `WebAssembly.Memory` buffer to a worker fails with `DataCloneError:
  SharedArrayBuffer transfer requires self.crossOriginIsolated`. There is no workaround in the page.
- Chromium confirms this is by design. Issue 40914606: "WebView does not support cross-origin
  isolation at all ... WebView only use[s] one renderer process for each Android app" (status
  Won't Fix). Newer WebView versions did not change that in public reports up to Nov 2025.
  [INFERENCE] The same limit applies to WebView 120+ on real phones.
- A local server with COOP and COEP is still correct for iOS. WebKit supports COOP and COEP from
  iOS 15.2 for pages loaded over the network stack, which includes `http://127.0.0.1`. A custom
  `WKURLSchemeHandler` scheme does not get isolation, because the request does not go through the
  network process (juejin.cn/post/7444088656279519251). [INFERENCE] Not run here: this machine has
  Xcode 27.2 but no simulator runtime.

### bb.js 6.0.0 and Barretenberg

- Every bb.js call is a msgpack command `[[name, args]]` sent to `backend.call(bytes) ->
  Promise<bytes>`. The response is `[variantName, result]`. The generated `AsyncApi` class does only
  this (`bb.js/dest/browser/cbind/generated/async.js`).
- Backends (`BackendType`): `Wasm`, `WasmWorker`, `NativeUnixSocket` (`bb` binary, Node only),
  `NativeSharedMemory` (NAPI, sync API only). In a browser, `Barretenberg.new` always uses
  `WasmWorker`.
- `barretenberg-rs` 6.0.0 uses the same protocol. Its `Backend` trait is `call(&[u8]) -> Vec<u8>`.
  Its `FfiBackend` calls the C function `bbapi(in, in_len, **out, *out_len)`. `native/src/lib.rs`
  exports this call as `spike_bbapi`.
- The PXE proves through `Barretenberg.initSingleton()` in `BBPrivateKernelProver.createChonkProof`.
  It then drives `AztecClientBackend`: `chonkStart`, `chonkLoad` and `chonkAccumulate` for each of
  the 5 circuits, `chonkProve`, `chonkVerify`, `chonkCompressProof`. A native backend therefore needs
  no special Aztec code: the same commands run on native Barretenberg.
- The spike replaces `Barretenberg.new` in the page (`worker.ts`). With `backend: native` it builds
  `new Barretenberg(new NativeBridgeBackend(), options)`, which is a public constructor. The
  Barretenberg hash functions that the PXE uses synchronously (`BarretenbergSync`: Poseidon2,
  Pedersen) stay in WASM. A call from JavaScript to the host would cost more than the hash.
- A cleaner seam exists and was not exercised: `EmbeddedWallet.create(node, { pxe: { proverOrOptions:
  <PrivateKernelProver> } })`. A custom prover can override `createChonkProof` and avoid patching a
  bb.js static method.

### Native routing is feasible

- It works end to end: 4 real transactions with every ClientIVC proof made by native Barretenberg
  in the app process, called from the WebView through `fetch` to the loopback server, Dart FFI and
  Rust.
- It is 9 to 10 times faster for the ClientIVC proof (median 22.8 s to 2.5 s). The ChonkProve step
  is about 13 times faster (median 11.7 s to 0.9 s).
- Payloads on the bridge: 17.8 MB for the five `ChonkLoad` calls (bytecode and keys), 2.1 MB for
  `ChonkAccumulate`, 85 KB response for `ChonkProve`. The SRS call (`SrsInitSrs`, 2^19 points) is
  33.5 MB. The loopback transfer cost is small: `ChonkLoad` takes 250 to 300 ms in total.
- The SRS call is not needed over the bridge in a real app. The native side can load the SRS from
  its own file and skip this request (`NativeBridgeBackend` can answer `SrsInitSrs` locally).
- One gotcha: `bbapi` crashed (SIGSEGV in `msgpack_encode_buffer`) when the output pointer and the
  output length started uninitialised. Zero them before each call. `barretenberg-rs`' `FfiBackend`
  does. The Rust wrapper and the Dart code now do.
- The Rust wrapper runs each call on a thread with a 256 MiB stack and serialises calls. The stack
  was not the cause of the crash. Keep it: `bbapi` keeps global state (SRS, Chonk accumulator), as
  one `bb` process does.

### Failures (exact)

| Step | Failure | Cause and fix |
|---|---|---|
| `connectCrisp` on the page's main thread | `RangeError: WebAssembly.Compile is disallowed on the main thread, if the buffer size is larger than 4KB. Use WebAssembly.compile, or compile on a worker thread.` | The CRISP SDK bundle (wasm-bindgen `initSync`) compiles a module synchronously. Fix: run the Aztec code in a Web Worker. |
| Page in Android WebView | `crossOriginIsolated=false`, `SharedArrayBuffer` undefined | WebView has no cross-origin isolation. No fix. |
| First native call (`SrsInitSrs`, 33 MB) | App process crash, `SIGSEGV code 1`, in `msgpack_encode_buffer` (inside `bbapi`) | Uninitialised output slots. Fix: zero them. |
| `flutter build apk` | `lintVitalAnalyzeRelease` fails in `webview_flutter_android`: `NoSuchMethodError List.removeLast` | Android lint bug with this JDK. Fix: `app/android/build.gradle.kts` turns the lint tasks off. |
| Backgrounded app | The control channel stops answering until the app is in the foreground again | Android froze the app (observed on the shared emulator). |
| Timing noise | The same WASM run took 24 s to 57 s | The emulator host is shared. Compare medians, not single runs. |

## Recommended architecture for the real app

1. **Keep the Aztec client in JavaScript, in a hidden WebView** that loads the Vite bundle from an
   in-app loopback server. There is no native Aztec PXE. The PXE needs WASM (ACVM, noir ABI,
   SQLite), which a plain JavaScript engine in Flutter cannot run. The page makes the same calls as
   the poll web app, so it keeps working when `@crisp-e3/aztec` changes.
2. **Run the page in a Web Worker.** This avoids the 4 KB main-thread compile limit and keeps the
   WebView responsive during ACVM execution.
3. **Prove natively.** Add the `spike_bbapi` export to `crisp_core` (`../../rust`), the library the
   app already links. Do not ship a second Barretenberg copy: two copies mean two SRS in memory and
   two sets of global state. One native Barretenberg then serves the CRISP ballot proofs
   (`prove_base`) and the Aztec ClientIVC proofs. Send the SRS only once, from native code.
4. **Bridge.** Use `fetch` to the loopback server for binary `bbapi` bodies. A `JavaScriptChannel`
   needs base64 and copies 18 MB per transaction. Keep the channel for small JSON (commands,
   results, progress). Prefer the `proverOrOptions` seam to the `Barretenberg.new` patch.
5. **Keep CRISP proofs in Rust.** The page only needs the `cast` arguments (`CastArguments`: vk,
   proof and public input fields as bigint arrays, `encryptedVote`, attestation fields). Build a
   page bundle with `aztec.js` and the `CrispAztec` artifact, and call `contract.methods.cast`
   directly. This removes `@crisp-e3/sdk` and its WASM (the `passport` chunk is 7.4 MB) from the
   bundle.
6. **Secrets.** Keep the Aztec account keys (`secret`, `salt`, `signingKey`) in the OS keystore.
   Pass them to the page in `connect`. The spike keeps them in the page's `localStorage`, like the
   poll app.
7. **Foreground.** Android froze the backgrounded spike. Run the vote transaction in the foreground
   (a foreground service on Android).

### iOS and WKWebView caveats

- No WASM threads without isolation. WKWebView isolates a page that the network process loaded with
  COOP and COEP, so a loopback HTTP server works [INFERENCE: not run]. A custom scheme does not.
  Native routing makes this less important: the heavy work does not run in the WebView.
- Allow loopback HTTP in `Info.plist` (`NSAllowsLocalNetworking`). Serve the page and `/__bbapi`
  from the same origin to avoid mixed-content rules.
- Link Barretenberg statically into the app (`libbb-external.a` has an `arm64-ios` build) and call
  it with `DynamicLibrary.process()`. The spike ships `libbbspike.so` for Android only.
- Memory: bb.js itself reduces the default SRS to 2^18 on iPhone and iPad because "we expect the
  mobile iOS browser to kill us >=1GB" (`barretenberg/index.js`, `IOS_BB_CRS_SIZE`). Do not
  prove in WASM on iOS. The measured WebView process here is 620 MB to 700 MB without a `cast`.
- OPFS and `sqlite3mc-wasm` for a persistent PXE store need a check on the target iOS version.
  The poll app uses an in-memory store (`openTmpStore(true)`), and so does the spike.

## Open risks

- No `cast` or `register` transaction ran. Their private execution time (1.26 MB ACIR for `cast`,
  run by the WASM ACVM in the WebView) and their ClientIVC time are extrapolated from gate counts.
  A closed round blocks a real test. Open a test round on testnet, or run `cast` on a deployment you
  control.
- All numbers come from an emulator on a shared Mac. Measure on real phones, on Android and iOS.
- WebView 113 is old. Newer WebView builds can differ in speed. They do not add isolation.
- The Barretenberg memory in the app (230 MB to 260 MB for a small transaction) may grow for a
  `cast`. Measure it.
- `@aztec-labs/*` 6.0.0 talked to a node that reports 6.1.0. It worked. Pin and test on every
  upgrade.
