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

Mac (M-series, 30 threads, other jobs running): insecure-64 Merkle base 1.1 s, peak 1.05 GB;
secure-8192 on-chain full 12 to 24 s, peak 5.4 GB.
