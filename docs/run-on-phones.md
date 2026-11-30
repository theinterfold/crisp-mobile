# Run the proving benchmark on a phone

There are two benchmarks:

- **App** (`crisp-mobile/app`): the Flutter app. It makes a full CRISP ballot on the phone
  (encryption, inputs, witnesses, proofs) and shows the time of each step and the peak memory.
- **Command line** (`crisp-mobile-bench`, Android only): one binary that proves saved
  witnesses, one circuit per process. Use it to measure the memory of each circuit alone.

Both use the same prover: `noir_rs` over Barretenberg 6.0.0.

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
cd ~/Documents/zk/crisp-mobile-bench
scripts/build-android-bench.sh
scripts/android-bench.sh            # poll ballot, then governance ballot
scripts/android-bench.sh poll       # insecure-64 only (fast)
scripts/android-bench.sh governance # secure-8192 only
```

The script prints the phone model, RAM, the time and the peak memory of each circuit. If a
circuit stops with `Killed` or `signal 9`, the phone did not have sufficient memory.

### No phone: arm64 emulator

Use the emulator to check a build. Its times and memory are not phone results.

```sh
$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager "emulator" "system-images;android-34;google_apis;arm64-v8a"
echo no | $ANDROID_HOME/cmdline-tools/latest/bin/avdmanager create avd -n crisp34 \
  -k "system-images;android-34;google_apis;arm64-v8a" -d pixel_7
$ANDROID_HOME/emulator/emulator -avd crisp34 &
```

The default emulator RAM (about 2 GB) is sufficient for insecure-64 only. For secure-8192, set
`hw.ramSize=8192` in `~/.android/avd/crisp34.avd/config.ini` before you start the emulator.

Then use the `adb install` and `scripts/android-bench.sh` commands above.
On this Mac (4 emulated cores), the app proved the insecure-64 poll ballot in 3.2 s (warm run).
secure-8192 has not run on any Android device or emulator yet.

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

Case 3 can fail because of memory. If it fails, record that it failed and the phone RAM.

## Reference: Mac (M-series, 30 threads)

| Case | Total, warm run | Peak memory |
|---|---|---|
| insecure-64 Merkle base | 0.8 s | about 1 GB (process) |
| secure-8192 on-chain full | 47 s (cold 60 s, VKs computed in the run) | 4.8 GB |
