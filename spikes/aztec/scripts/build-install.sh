#!/usr/bin/env bash
# Rebuild the web bundle and the APK, install it on the running emulator and start the app.
#   --native   also rebuild libbbspike.so (needs BB_LIB_DIR, see README)
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
source "$here/env.sh"
jni="$here/app/android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$jni"
# Barretenberg's Android library needs the LLVM libc++.so; the CRISP app already ships it.
[ -f "$jni/libc++.so" ] || cp "$here/../../app/android/app/src/main/jniLibs/arm64-v8a/libc++.so" "$jni/"
if [ "${1:-}" = "--native" ]; then
  (cd "$here/native" && cargo build --release --target aarch64-linux-android)
  cp "$here/native/target/aarch64-linux-android/release/libbbspike.so" "$here/app/android/app/src/main/jniLibs/arm64-v8a/"
fi
"$here/scripts/sync-web.sh" >/dev/null
(cd "$here/app" && flutter build apk --release --target-platform android-arm64 | tail -1)
adb install -r "$here/app/build/app/outputs/flutter-apk/app-release.apk" | tail -1
adb forward tcp:8765 tcp:8765 >/dev/null
adb shell am force-stop com.theinterfold.aztecspike
adb shell am start -n com.theinterfold.aztecspike/.MainActivity >/dev/null
curl -s -m 120 localhost:8765/__ctl/ready >/dev/null || sleep 8
curl -s -m 120 localhost:8765/__ctl/ready | head -c 80; echo
