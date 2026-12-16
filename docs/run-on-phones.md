# Run the app and the proving benchmark on a phone

The app (`app/`) votes in CRISP rounds on Sepolia and in Aztec polls. It has no benchmark screen.
To measure proving on a phone, use the command-line benchmark (`scripts/android-bench.sh`,
Android only). It makes the same full ballot with the same Rust core (`rust/`, `noir_rs` over
Barretenberg 6.0.0, verification keys precomputed in the binary), each case in its own process,
and writes the JSON reports to `bench-results/<model>/`.

The iPhone results below were measured with the benchmark screen that earlier app versions had.

## Install a release

Releases are on <https://github.com/theinterfold/crisp-mobile/releases>. Each has an Android
APK, an unsigned iOS IPA and `SHA256SUMS`. Check the download with
`shasum -a 256 -c SHA256SUMS`.

### Android and GrapheneOS (arm64, Android 11 or later)

1. Download `crisp-<version>-android-arm64.apk`. GrapheneOS uses the same file. The app does not
   use Google Play services.
2. Allow your browser or file manager to install unknown apps (on GrapheneOS: **Settings > Apps >
   Special app access > Install unknown apps**).
3. Open the APK and install it. Install the ZKPassport app too: registration needs it.
4. Optional: check the signing certificate. The release notes list its SHA-256. With the Android
   SDK: `apksigner verify --print-certs crisp-<version>-android-arm64.apk`.

Obtainium can track the GitHub releases: add `https://github.com/theinterfold/crisp-mobile`.
Updates install over the old app only because every release uses the same signing key.

### iPhone

The IPA is not signed. Sideload it with AltStore, SideStore or Sideloadly: they sign it with your
Apple ID. With a free Apple ID the app stops working after 7 days; sign it again.

### Sign releases (maintainers)

Release builds read `app/android/key.properties` (git ignores it) with `storeFile`,
`storePassword`, `keyAlias` and `keyPassword`. Without it, the build uses the debug key. The
release key is at `~/.config/crisp-mobile/release.jks`. Never commit it or its password.

## Testnet and mainnet builds

After a new `CrispAztec` deploy, swap the vendored artifact `web/src/zkpassport-registry/CrispAztec.json` (see the README beside it:
the app refuses any other contract class), then register and vote once in the app before announcing.

One build serves one network, chosen with `--dart-define=NETWORK=testnet|mainnet` on `flutter run`, `flutter build` and `flutter test`
(`app/lib/src/aztec/aztec_config.dart`). Without the define the build is the **testnet** one, which is what the app always was.

| | `NETWORK=testnet` (default) | `NETWORK=mainnet` |
|---|---|---|
| Polls | the Sepolia board of poll-testnet.theinterfold.com, Aztec testnet | the Ethereum mainnet board of poll.theinterfold.com, Aztec mainnet |
| BFV parameters | insecure-64 (set 4) | secure-8192 (set 3) |
| ZKPassport binding | `aztec_testnet` | `aztec` |
| Deployment overrides | optional `--dart-define`s `TESTNET_BOARD=0x…` (board), `TESTNET_SERVER_URL=https://…` (its CRISP server) and `TESTNET_PARAM_SET=3` (secure-8192; the app refuses polls of any other set than the build's), for a second testnet deployment such as the temporary secure-8192 one; each validated, a malformed one throws at launch | ignored: only `MAINNET_*` count |
| Fee payer | Aztec's SponsoredFPC, or a CrispFpc when `--dart-define=TESTNET_FEE_FPC=0x…` is passed (optional, 32-byte Aztec address; see [aztec-fees.md](aztec-fees.md)) | the CrispFpc `MAINNET_FEE_FPC`, required |
| ZKPassport domain | poll-testnet.theinterfold.com | `MAINNET_ZKPASSPORT_DOMAIN` |
| Test documents | polls may accept them | never: a poll that asks for them cannot be registered for |
| Notice | "Testnet demo" bar under the title | none |
| "How it works" / FAQ links | poll-testnet.theinterfold.com | poll.theinterfold.com |

The mainnet Interfold, node, explorer and chain are built in. What is not deployed yet has no default and must be passed, otherwise the
app starts on a screen that names the missing defines instead of the poll list (and `flutter test` fails the same way):

```sh
cd app
../scripts/build-web.sh
flutter build apk --release --target-platform android-arm64 \
  --dart-define=NETWORK=mainnet \
  --dart-define=MAINNET_BOARD=0x...                       `# CrispSignalAztec on Ethereum mainnet` \
  --dart-define=MAINNET_SERVER_URL=https://...            `# CRISP server in Aztec mode for mainnet` \
  --dart-define=MAINNET_ZKPASSPORT_DOMAIN=...             `# the domain the mainnet CrispAztec was deployed with` \
  --dart-define=MAINNET_FEE_FPC=0x...                     `# the CrispFpc on Aztec mainnet that pays voters' fees (32-byte address)`
```

Optional: `MAINNET_RPC_URL` (development only, see below), `MAINNET_AZTEC_NODE_URL` (default `https://aztec-mainnet.drpc.org`),
`MAINNET_AZTEC_EXPLORER_URL` (default `https://aztecscan.xyz`), `MAINNET_IPFS_GATEWAY`. The testnet build is
`flutter build apk --release --target-platform android-arm64` (or add `--dart-define=NETWORK=testnet`). The two builds share the
package name, so one replaces the other when installed over it. Each network keeps its own records on the phone (poll memory, pending
actions, slot keys, account keys: the mainnet ones in a `mainnet/` folder and under `mainnet_`-prefixed keystore names; the testnet ones
are where they always were), so switching builds loses no key or progress and never mixes networks. The Aztec wallet store is already
separate per chain and rollup.

### A second testnet deployment (for example secure-8192)

`TESTNET_BOARD`, `TESTNET_SERVER_URL` and `TESTNET_PARAM_SET` point a testnet build at another deployment on the same testnet. Only those
three change; everything else stays the testnet's, so the other deployment must share it: the **same Interfold** (Sepolia), the **same
Aztec testnet**, the **same ZKPassport domain** (`poll-testnet.theinterfold.com`, the one its `CrispAztec` was deployed with) and a
**`CrispAztec` of the class the vendored artifact** `web/src/zkpassport-registry/CrispAztec.json` has (the app refuses any other). Its CRISP
server must list the deployment's board, program, Interfold, ciphernode registry and fee token in `INDEX_CONTRACTS`. `TESTNET_BOARD` is an
Ethereum address, all lower case or with a correct EIP-55 checksum (all upper case is refused); `TESTNET_SERVER_URL` an `https` URL without spaces, credentials, query or
fragment (trailing slashes are dropped); `TESTNET_PARAM_SET` one of the sets the app has circuits for (3 or 4). A malformed value stops the
app at launch with a screen naming it. A secure-8192 testnet build:

```sh
cd app
../scripts/build-web.sh
flutter build apk --release --target-platform android-arm64 \
  --dart-define=TESTNET_BOARD=0x...                       `# CrispSignalAztec of the secure deployment on Sepolia` \
  --dart-define=TESTNET_SERVER_URL=https://...            `# its CRISP server in Aztec mode` \
  --dart-define=TESTNET_PARAM_SET=3                       `# secure-8192: ballots prove in about 30 s, about 4 GiB of memory`
```

The app refuses a poll whose set is not the build's, naming both. Both testnet builds keep their records in the same place on the phone
(the testnet namespace is the empty one), so two testnet deployments **share one data namespace**: poll memory, pending actions, slot keys
and account keys of one build are visible to the other. Poll ids are per Interfold E3, so they do not collide, but do not run two
deployments side by side on one phone for real use.

### Ethereum reads

The app reads Ethereum (the board, the Interfold, the CRISP program) through the CRISP server's read-only endpoint
`<server URL>/chain/rpc`, so it carries no provider key. The server answers only for the contracts in its `INDEX_CONTRACTS`: **the
mainnet server must list the mainnet board, program, Interfold, ciphernode registry and fee token (USDS).** `MAINNET_RPC_URL` replaces
the endpoint for local development; the testnet build has no override.

## Mac setup (one time)

```sh
~/Documents/zk/crisp-mobile-bench/scripts/setup-mobile-toolchain.sh
export PATH="$HOME/.cargo/bin:$HOME/development/flutter/bin:$PATH"
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
export ANDROID_HOME="$HOME/Library/Android/sdk"
```

Use the rustup `cargo` (`~/.cargo/bin`). The Homebrew `cargo` does not have the mobile targets.

## Android (Android 11 or later, arm64)

### Prepare the phone

1. Open **Settings > About phone**. Tap **Build number** 7 times.
2. Open **Settings > Developer options**. Turn on **USB debugging**.
3. Connect the phone with USB. On the phone, accept **Allow USB debugging**.
4. On the Mac, run `$ANDROID_HOME/platform-tools/adb devices`. Make sure that the phone shows
   `device`.

### App

```sh
cd ~/Documents/zk/crisp-mobile/app
../scripts/build-web.sh          # the Aztec engine bundle; run it before every build
flutter build apk --release --target-platform android-arm64
$ANDROID_HOME/platform-tools/adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Open **CRISP** on the phone. The first vote or registration downloads the SRS (128 MiB), so use
Wi-Fi.

### Command line

```sh
cd ~/Documents/zk/crisp-mobile
scripts/android-bench.sh            # all three cases (about 2 minutes)
scripts/android-bench.sh poll       # insecure-64 only
scripts/android-bench.sh governance # secure-8192 only
```

The script prints the phone model, its RAM, and the time and peak memory of each case. If a case
prints `failed`, the phone probably did not have sufficient memory.

### No phone: arm64 emulator

Use the emulator to check a build. Its times and memory are not phone results.

```sh
$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager "emulator" "system-images;android-34;google_apis;arm64-v8a"
echo no | $ANDROID_HOME/cmdline-tools/latest/bin/avdmanager create avd -n crisp34 \
  -k "system-images;android-34;google_apis;arm64-v8a" -d pixel_7
$ANDROID_HOME/emulator/emulator -avd crisp34 &
```

Then use the `adb install` and `scripts/android-bench.sh` commands above. To test a smaller
phone, change `hw.ramSize` in `~/.android/avd/crisp34.avd/config.ini` and restart the emulator.
The emulator runs on the Mac's cores, so its times depend on what else the Mac is doing. Its
memory figures are reliable.

## iPhone

### Prepare the Mac (one time)

1. Install Xcode from the App Store.
2. Run:

   ```sh
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -runFirstLaunch
   xcodebuild -downloadPlatform iOS
   ```

3. In Xcode, open **Settings > Accounts** and add your Apple ID. A free account is sufficient.
   The app stays installed for 7 days.

### Prepare the iPhone (one time)

1. Connect the iPhone with a data cable. Unlock it and tap **Trust**.
2. In Xcode, open **Window > Devices and Simulators** and wait until the iPhone shows.
3. On the iPhone, open **Settings > Privacy & Security > Developer Mode** (at the bottom). Turn it
   on. The iPhone restarts. Tap **Turn On**.

The Apple ID in Xcode can be different from the Apple ID on the iPhone.

### Set the signing team (one time)

1. Find your team ID: in Xcode, **Settings > Accounts**, select the Apple ID. The team ID is 10
   characters (for example `ABCDE12345`).
2. Write it to `app/ios/Flutter/Signing.xcconfig`. Git ignores this file, so the team ID stays
   out of the repository:

   ```sh
   printf 'DEVELOPMENT_TEAM = ABCDE12345\nCODE_SIGN_STYLE = Automatic\n' \
     > ~/Documents/zk/crisp-mobile/app/ios/Flutter/Signing.xcconfig
   ```

3. Do not set the team in the Xcode project: Xcode writes it into `project.pbxproj`, which is in
   git.
4. If the build says that the bundle identifier `com.theinterfold.crisp` is not available, change
   it in Xcode (**Signing & Capabilities > Bundle Identifier**, for example `com.<yourname>.crisp`).
   The target setting overrides the xcconfig file, so this changes `project.pbxproj`. Do not
   commit that change.

During the first build, macOS asks several times for the keychain password (code signing). Type
your Mac login password and click **Always Allow**.

### Run the app

```sh
cd ~/Documents/zk/crisp-mobile/app
flutter devices                  # find the iPhone id
../scripts/build-web.sh          # the Aztec engine bundle; run it before every build
flutter run --release -d <iphone-id>
```

The first build compiles the Rust core for iOS. This takes some minutes.
If iOS says **Untrusted Developer**, open **Settings > General > VPN & Device Management**,
select your Apple ID, and tap **Trust**.

## What to record

Run the command-line benchmark (`scripts/android-bench.sh`) and send the files in
`bench-results/<model>/`. They contain the phone, the thread count, the time of each step and the
peak memory for these cases:

| Case | Parameter set | Census | Ballot | Used by |
|---|---|---|---|---|
| 1 | insecure-64 | Merkle | Base proofs | testnet polls (Aztec) |
| 2 | insecure-64 | Merkle | Base + fold | testnet rounds on Ethereum |
| 3 | secure-8192 | On-chain | Base + fold | governance (mainnet) |

## Results

### iPhone 17 Pro (iOS 27.0.1, 6 threads, app, free Apple ID with Increased Memory Limit)

2 December 2026, two runs each, cold and warm about the same:

| Case | Encryption | Ballot | Fold | Total | Peak memory |
|---|---|---|---|---|---|
| secure-8192 Merkle base | 9.4–9.9 s | 9.7–10.5 s | – | 23 s | 3.80 GiB |
| secure-8192 on-chain full | 9.4–10.1 s | 9.9 s | 7.1–7.3 s | 30 s | 4.00 GiB |

Witnesses and ballot preparation add about 2.7 s. iOS did not stop the app for memory.

### Arm64 Android 14 emulator (no Android phone tested)

8 cores, warm runs, 2 December 2026:

| Case | Emulator RAM | Total | Peak memory |
|---|---|---|---|
| insecure-64 Merkle base | 8 GB | 0.5 s | 0.63 GiB |
| insecure-64 Merkle full | 8 GB | 4.3 s | 1.8 GiB |
| secure-8192 on-chain full | 8 GB | 16 s (app) | 3.41 GiB (app) |
| secure-8192 on-chain full | 6 GB | 20 s (command line) | 3.36 GiB (app) |
| secure-8192 on-chain full | 4 GB | 20 s (app) | 2.93 GiB (app) |

With less RAM, Barretenberg's peak goes down and the time goes up a little. Nothing was stopped
for memory, even at 4 GB.

Aztec poll ballot (Merkle census, base proofs only, what `cast` takes), secure-8192, 14 December 2026, `rust/examples/bench` on an M-series Mac
with 30 threads and other jobs running: 12.1 s and 13.7 s for the two runs (encryption 3.7 to 5.6 s, ballot 3.4 to 4.2 s, witnesses 3 to 4 s), peak 5.5 GB
resident (4.9 GiB footprint); with `LOW_MEMORY=1` 10.6 to 13.1 s and 5.7 GB, so the file-backed mode does not lower the peak on the Mac. The ignored test
`prove_base_secure_merkle_vote_revote_and_mask_verify` proves a vote, a re-vote and a mask in 32 s. The iOS simulator did not give a number: the same
binary built for `aarch64-apple-ios-sim` and started with `simctl spawn` ran 21 minutes (50 CPU minutes) without finishing one ballot, and Safari in the
simulator did not answer `simctl openurl`, so the iPhone 17 Pro figures above (secure-8192 Merkle base 23 s, 3.8 GiB) remain the phone measurement.
Release builds carry no `increased-memory-limit` entitlement (dropped for sideloading), so a 4 GiB ballot on a phone with less headroom may be stopped by iOS.

Mac (M-series, 30 threads, other jobs running): insecure-64 Merkle base 1.1 s, peak 1.05 GB;
secure-8192 on-chain full 12 to 24 s, peak 5.4 GB.

## Background work and resume

A vote, a mask or a registration takes minutes. While one runs, the app must keep working when the
user switches apps or locks the screen, and when the system stops it anyway the action must carry
on from its last step, not from zero.

**Keep running.** `ActionHold` (`app/lib/src/aztec/background_work.dart`) keeps the screen on and
asks the platform for background time while an action runs, with the action's steps as progress:

| | What | Where |
|---|---|---|
| iOS 26+ | `BGContinuedProcessingTask` (identifier `com.theinterfold.crisp.action.<uuid>`, wildcard in `BGTaskSchedulerPermittedIdentifiers`). The system shows the title and progress. Needs no capability or entitlement, so a free Apple ID can sign it | `ios/Runner/BackgroundWork.swift` |
| iOS before 26 | `beginBackgroundTask` (about 30 s of grace), also taken on iOS 26 until the continued task starts | same |
| iOS web view | `WKPreferences.inactiveSchedulingPolicy = .none` on the engine's web view (iOS 17+), applied to the web view found in the window and read back; the app trace says what it found | same |
| Android | Foreground service of type `dataSync` with a progress notification, a partial wake lock and a keep-alive for the engine's WebView (renderer priority, `resumeTimers`) | `android/app/src/main/kotlin/…/BackgroundWork*.kt`, `WebViewKeepAlive.kt` |

The background task (the Live Activity on iOS, the notification on Android) covers the heavy work the app must do while it may be
backgrounded: proving and sending. It ends as done when the ballot or the registration transaction is sent and saved, not when its
receipt arrives. The receipt is followed while the app runs. If the system stops the app first, the saved action (state `sent`) is
resumed when the poll is opened again: the reopened page follows the receipt and does what the live one would have done. A ballot that
lost the race for its slot is made again with the saved option (it takes a new task for that attempt), and a ballot Aztec did not include
for another reason shows "not counted, vote again". A receipt that says the transaction failed shows in the poll page, not in the task.

The trace ("Copy timings", or `adb logcat -s flutter` in a `DIAG_ACTION` build) has `bg …` lines from
the platform, `app paused/resumed` from the lifecycle, the page's `visibilitychange`, `freeze` and
`main thread stalled` lines, the worker's `event loop stalled` lines, and a watchdog: while an action
runs the host pings the engine page every 5 s and logs when it answered late (`the page answered after
N s`) or not at all for 10 s (`the page has not answered for N s`). A page that WebKit suspended
answers nothing until the app is in the foreground again.

**Resume.** Each step that finishes is saved before the next begins (`pending_action.dart`):

```text
vote / mask   proofs ─► staging pass #n ─► attestation ─► proven tx + hash ─► node accepted ─► receipt
registration  ZKPassport proof ─► proven tx + hash ─► node accepted ─► receipt
```

- The ballot's proofs, the option of an unfinished vote and the ZKPassport proof are secret: while
  the action is pending they are kept in the platform keystore (Keychain, Android Keystore; on iOS
  readable after the first unlock, so a locked phone can still save a step), never in a plain pending
  file. Once the node accepts a ballot, the phone's own history of it (`aztec-polls.json`: the vote,
  its option, its outcome) is a plain file, as it was before background work. The ciphertext, the
  attestation, the staging counter, the proven transaction and its hash are public and are kept in
  `aztec-pending.json` and `aztec-pending-tx-<poll>.b64`. A registration receipt that says included
  deletes all of it. One that says failed keeps the saved record and the ZKPassport proof, and the
  next attempt resumes from that proof without a new scan. For a vote or a mask, a receipt that says
  included or failed deletes all of it.
- The staging counter a ballot uses is written before the staging request. The server refuses any
  second use of a tag, so: a saved attestation that is still valid is reused with no request; a
  counter saved without an attestation is tried once more, and "already used" from the server means
  spent, so the next counter is taken; an expired attestation means a spent pass, so the next
  counter is taken and staged. Spent passes are recorded in the ballot's record (`spent_passes`).
- The staging request has a 60 s deadline covering the server's headers and body (`deadline-fetch.ts`), because a
  held action never abandons a command and the staging client sets none. With no complete answer it is
  asked once more with the same pass: if the server had accepted the first, it answers "already used",
  which is a spent pass (the next counter is taken, as above). A second missing answer fails the step,
  and Try again resumes from the saved counter.
- The worker hands every proven transaction to the host and waits for its `ack` before sending it, so
  the hash is on disk before the node can have seen the transaction.
- On resume the node's receipt decides: a transaction the node knows is only followed. One it does
  not know is sent again while it can still be mined. It is replaced (a new one is proven from the
  saved proofs and attestation) only when it can no longer reach a block: its include-by time is
  past, or the node answered the send with a refusal. A refusal is an answer of the node itself: a
  JSON error (HTTP 4xx, or an HTTP 200 with an error). A send that got no answer from the node (a
  timeout, a lost connection) or only a gateway's (HTTP 5xx, 408 or 429, or any body that is not
  JSON, such as a bare `Bad Gateway`) leaves it `uncertain`: the node is asked again until the
  transaction is known or expired. A transaction the node accepted is never sent again.
- A cleanup that is cut short never loses the reference to a sent transaction: the record goes
  before the secrets, a transaction file no record names is removed, and a receipt settles only the
  action it belongs to (a registration's receipt never removes a ballot that began under the same
  poll, and a late registration receipt that says failed resets only the registration's own record).
- Each saved action has an id, and its secrets are kept under a name its record gives
  (`pending_secret_v1_<poll>` or `…_<poll>.next`, alternating). A new action's secrets are written
  first, then its record names them, then the old secrets are removed, so a stop at any point leaves
  a record with its own secrets. Secrets no record names are removed when the poll opens.
- One transaction command (register, cast, the diagnostic) runs at a time. The host gives each its
  action's id, the worker puts that id on every checkpoint, and the host saves a checkpoint (the
  transaction and its hash in one write) only while the record on disk is still that action's. A
  checkpoint of another action (the command of an action that timed out in the app and still runs in
  the worker) is refused: it is not saved and not acknowledged (the worker is told, and does not send
  it). The acknowledgment goes only to the engine that made the checkpoint. A resend on resume goes
  through a client of its own that does not checkpoint, so it never lands in another action's record.
- "Discard saved progress" (and "Scan again") removes the saved action only when no transaction hash
  was saved, or when the node says that transaction can no longer be mined (past its include-by time,
  or refused). While the node has it, does not say, or cannot be reached, nothing is removed and the
  panel says why: that hash may be the only reference to a transaction the node accepted. It removes
  only the action the panel shows, and no other action can start while it runs.
- The WebView process ending (iOS memory pressure or a crash while suspended) fails the running
  command with `EngineRestarted`; the action starts a new engine and resumes from its saved step.
- A registration waiting for the ZKPassport proof cannot survive an engine restart (the request lives
  in the page): it says so and the voter scans again. After the proof arrived it is kept.

### Test script: iPhone (iOS 26+)

Build and install: `cd app && ../scripts/build-web.sh && flutter build ios --release`, then
`xcrun devicectl device install app --device <udid> build/ios/iphoneos/Runner.app` (or
`flutter run --release -d <iphone-id>`). Open a poll with a registered slot.

1. Lock the screen mid-action: start a vote, lock the phone for 60 s, unlock, wait for the end,
   tap **Copy timings**, paste it.
2. Switch apps mid-action: start a vote, go to the home screen or another app for 60 s, come back.
3. Mask the same way (**Mask my own ballot**).
4. Kill mid-action: start a vote, swipe the app away from the app switcher when the step is
   "Aztec transaction", open the app, open the poll: the panel says "Resuming your vote…".

Look for, in the timings:

- `bg continued processing task started`: the system accepted the task. A Live Activity with the
  step shows on the Lock Screen and in the Dynamic Island. `bg continued processing task refused`
  or `launch handler registered: no` means the identifier or the task request was rejected.
- `web view scheduling policy: <n> web view(s): suspend -> none`.
- `app inactive`, `app paused`, then `app resumed` about 60 s later. Between them:
  `watchdog: the page answered after …` (or nothing): if the page answers every 5 s while the app
  is paused, the engine kept working in the background. `page has not answered for 10 s` and then a
  `watchdog: the page answered after 58 s` right after `app resumed` means WebKit suspended the
  engine's WebContent process even with the task and the policy: the PXE must move out of the web
  view for background execution.
- `page: visibilitychange -> hidden`, `freeze`, `pagehide` lines in the same window say the same.
- `worker: event loop stalled N s, ended …` right after `app resumed`: a suspended worker.
- `bg expired: …`: the system took the time back; the step list must then show
  "Resuming…" next time with `resume: vote at …` lines and no new `staging pass`.
- Per-step times: the proof steps must not be much longer than in a foreground run.

### Test script: Android emulator (arm64, API 30+, no registered slot needed)

The vote needs a registered slot (ZKPassport), which an emulator cannot make. The diagnostic action
sends an empty Aztec transaction (sync, simulate, native ClientIVC proof, send, receipt) through
the same background and resume machinery. It is not in the release UI: it needs
`--dart-define=DIAG_ACTION=true` (the panel on the poll list and the trace in logcat) and
`AUTO_DIAG=true` (starts it at launch when none is saved; a saved one always resumes).

```sh
export PATH="$HOME/.cargo/bin:$HOME/development/flutter/bin:$PATH"
export ANDROID_HOME="$HOME/Library/Android/sdk"; ADB="$ANDROID_HOME/platform-tools/adb"
cd ~/Documents/zk/crisp-mobile/app && ../scripts/build-web.sh
flutter build apk --release --target-platform android-arm64 --dart-define=DIAG_ACTION=true --dart-define=AUTO_DIAG=true
$ADB install -r build/app/outputs/flutter-apk/app-release.apk
APP=com.theinterfold.crisp
$ADB shell pm grant $APP android.permission.POST_NOTIFICATIONS
# A new process for every scenario (the saved record, which C and D need, is kept: no `pm clear`)
start() { $ADB shell am force-stop $APP; $ADB logcat -c; $ADB shell am start -n $APP/.MainActivity; }
wait_for() { $ADB logcat -v time -s flutter | grep -m1 -E "$1"; }   # blocks until the line shows
finish() { wait_for "diagnostic: Included in block"; }   # the transaction reached its receipt
```

A. Home button mid-proof:

```sh
start; wait_for "diagnostic: Simulating, proving"
$ADB shell input keyevent KEYCODE_HOME; sleep 60
$ADB shell dumpsys activity services $APP | grep -i -B1 -A3 BackgroundWorkService   # isForeground=true
$ADB shell dumpsys notification --noredact | grep -A6 "Aztec test transaction"        # the progress notification
$ADB shell am start -n $APP/.MainActivity; finish
$ADB logcat -d -v time -s flutter | grep -E "\[trace\]" > /tmp/diag-home.txt
```

B. Screen off mid-proof (same, with the power key):

```sh
start; wait_for "diagnostic: Simulating, proving"
$ADB shell input keyevent 26; sleep 60                       # screen off
$ADB shell input keyevent 26; $ADB shell input keyevent 82   # on, unlock
finish; $ADB logcat -d -v time -s flutter | grep "\[trace\]" > /tmp/diag-screen.txt
```

C. Stop the app after the proven transaction was saved, then resume:

```sh
start; wait_for "checkpoint: the proven transaction"
$ADB shell am force-stop $APP; sleep 5
start; finish
$ADB logcat -d -v time -s flutter | grep "\[trace\]" > /tmp/diag-resume.txt
```

D. Stop it during the proof (before the checkpoint): same as C with
`wait_for "diagnostic: Simulating, proving"`, then `start; finish`. It proves again (nothing was saved
but the record).

Run the scenarios one after the other, each to its `finish`. `start` keeps the saved record, so a
transaction still waiting for its receipt would be resumed by the next scenario, which then skips the
proving step its `wait_for` expects. Only the interruption and the restart inside C and D are left
unfinished on purpose, and the restart ends in `finish`.

Look for in the files: `bg begin "Aztec test transaction": running`, `watchdog on`, `app paused`
… `app resumed`, `watchdog:` lines (see the iPhone list), `checkpoint: the proven transaction 0x… (N KB)
is saved`, a final `diagnostic: Included in block N`. In C: `resume: diagnostic transaction at
txProven`, then `resume: transaction 0x… is known` (the node has it: no second send) or `is sent`
(the node did not have it: sent again) or `is expired` followed by `proving a new one`. The test
passes when the action ends in "Included in block" without a second Aztec transaction for the
same record. Vote, mask and registration resume on Android stay untested until a real phone has a
registered slot.
