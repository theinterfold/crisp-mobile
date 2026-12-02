# Run the proving benchmark on a phone

There are two benchmarks. Both run the same Rust core (`rust/`), with the prover `noir_rs` over
Barretenberg 6.0.0 and the verification keys precomputed in the binary.

- **App** (`app/`): the Flutter app. It makes a full CRISP ballot on the phone (encryption,
  inputs, witnesses, proofs) and shows the time of each step and the peak memory.
- **Command line** (`scripts/android-bench.sh`, Android only): the same full ballot without the
  UI, each case in its own process. It writes the JSON reports to `bench-results/<model>/`.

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
flutter build apk --release --target-platform android-arm64
$ANDROID_HOME/platform-tools/adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Open **CRISP** on the phone. The first run downloads the SRS (128 MiB), so use Wi-Fi.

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

1. Connect the iPhone with USB. Tap **Trust**.
2. Open **Settings > Privacy & Security > Developer Mode**. Turn it on. The iPhone restarts.

### Set the signing team (one time)

1. Run `open ~/Documents/zk/crisp-mobile/app/ios/Runner.xcworkspace`.
2. Select **Runner** (project) > target **Runner** > **Signing & Capabilities**.
3. Set **Team** to your Apple ID team.
4. If Xcode says that the bundle identifier is not available, change it
   (for example `com.<yourname>.crisp`).
5. If Xcode says that your team does not support **Increased Memory Limit**, remove that
   capability. Without it, iOS can stop the app at a lower memory limit (secure-8192 needs
   3 to 5 GB).

### Run the app

```sh
cd ~/Documents/zk/crisp-mobile/app
flutter devices                  # find the iPhone id
flutter run --release -d <iphone-id>
```

The first build compiles the Rust core for iOS. This takes some minutes.
If iOS says **Untrusted Developer**, open **Settings > General > VPN & Device Management**,
select your Apple ID, and tap **Trust**.

## What to record

In the app, tap **Copy full report** after each run. Send the JSON. It contains the phone OS,
the thread count, the time of each step, and the peak memory.

Run these cases, in this order:

| Case | Parameter set | Census | Ballot | Used by |
|---|---|---|---|---|
| 1 | insecure-64 | Merkle | Base proofs | testnet polls (Aztec) |
| 2 | insecure-64 | Merkle | Base + fold | testnet rounds on Ethereum |
| 3 | secure-8192 | On-chain | Base + fold | governance (mainnet) |

## Results so far (no phone yet)

Arm64 Android 14 emulator, 8 cores, warm runs, 2 December 2026:

| Case | Emulator RAM | Total | Peak memory |
|---|---|---|---|
| insecure-64 Merkle base | 8 GB | 0.5 s | 0.63 GiB |
| insecure-64 Merkle full | 8 GB | 4.3 s | 1.8 GiB |
| secure-8192 on-chain full | 8 GB | 16 s (app) | 3.41 GiB (app) |
| secure-8192 on-chain full | 6 GB | 20 s (command line) | 3.36 GiB (app) |
| secure-8192 on-chain full | 4 GB | 20 s (app) | 2.93 GiB (app) |

With less RAM, Barretenberg's peak goes down and the time goes up a little. Nothing was stopped
for memory, even at 4 GB.

Mac (M-series, 30 threads, other jobs running): insecure-64 Merkle base 1.1 s, peak 1.05 GB;
secure-8192 on-chain full 12 to 24 s, peak 5.4 GB.
