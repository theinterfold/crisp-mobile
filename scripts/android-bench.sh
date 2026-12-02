#!/usr/bin/env bash
# Proves full CRISP ballots on a USB-connected Android phone (arm64, Android 11+) with the same
# Rust core as the app, without the UI: cross-compiles rust/examples/bench, pushes it with the
# SRS and libc++ to /data/local/tmp/crisp-core, and runs each case in its own process.
#
#   scripts/android-bench.sh            # all three cases
#   scripts/android-bench.sh poll       # insecure-64 Merkle base, then full
#   scripts/android-bench.sh governance # secure-8192 on-chain full
#
# The JSON reports are written to bench-results/<phone model>/.
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="$HOME/.cargo/bin:$PATH"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/28.2.13676358}"
ADB="${ADB:-$HOME/Library/Android/sdk/platform-tools/adb}"
SRS="${CRISP_SRS:-$HOME/Documents/zk/crisp-mobile-bench/fixtures/srs-g1.dat}"
DIR=/data/local/tmp/crisp-core
what="${1:-all}"

[ -f "$SRS" ] || { echo "No SRS at $SRS: set CRISP_SRS to the first 2^21+1 points of g1.dat"; exit 1; }
[ "$("$ADB" devices | grep -c 'device$')" -ge 1 ] || { echo "No phone: enable USB debugging and accept the prompt"; exit 1; }

(cd rust && cargo ndk -t arm64-v8a --platform 30 build --release --example bench)

model="$("$ADB" shell getprop ro.product.model | tr -d '\r')"
echo "== $("$ADB" shell getprop ro.product.manufacturer | tr -d '\r') $model," \
  "Android $("$ADB" shell getprop ro.build.version.release | tr -d '\r'), $("$ADB" shell nproc | tr -d '\r') cores," \
  "$("$ADB" shell cat /proc/meminfo | awk '/MemTotal/ {printf "%.1f GiB RAM", $2/1048576}')"

"$ADB" shell mkdir -p "$DIR"
"$ADB" push -q rust/target/aarch64-linux-android/release/examples/bench "$DIR/"
"$ADB" push -q app/android/app/src/main/jniLibs/arm64-v8a/libc++.so "$DIR/"
"$ADB" push -q "$SRS" "$DIR/srs-g1.dat"

out="bench-results/${model// /_}"
mkdir -p "$out"

run() { # preset census mode
  local file="$out/$1-$2-$3.json"
  echo "== $1 $2 $3"
  if ! "$ADB" shell "cd $DIR && LD_LIBRARY_PATH=$DIR ./bench $1 $2 $3 3 srs-g1.dat 2>/dev/null" > "$file"; then
    echo "  failed (a kill usually means out of memory)"
    return
  fi
  jq -r '"  peak memory \((.peak_rss_bytes / 1073741824 * 100 | floor) / 100) GiB",
    (.results[] | "  run \(.run): total \(.total_ms) ms (witness \(.steps.witness_encryption_ms + .steps.witness_ballot_ms + .steps.witness_fold_ms) ms, proofs \(.steps.prove_encryption_ms) + \(.steps.prove_ballot_ms) + \(.steps.prove_fold_ms) ms)")' "$file"
}

if [ "$what" = all ] || [ "$what" = poll ]; then
  run insecure-64 merkle base
  run insecure-64 merkle full
fi
if [ "$what" = all ] || [ "$what" = governance ]; then
  run secure-8192 onchain full
fi
echo "Reports: $out/"
