#!/usr/bin/env bash
# One measured session on the emulator: bench.sh <wasm|native> [txCount]
# Reloads the page (fresh JS heap), connects with the backend, reads the CrispAztec contract, sends txCount empty
# sponsored transactions and samples app + WebView renderer memory (PSS) every 2 s. Prints one JSON line per step.
# Needs the app installed (build-install.sh) and `adb forward tcp:8765 tcp:8765`.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
source "$here/env.sh"
backend="${1:?wasm or native}"
count="${2:-1}"
mem="/tmp/aztec-spike-mem-$backend.csv"

front() { adb shell am start -n com.theinterfold.aztecspike/.MainActivity >/dev/null 2>&1 || true; }
step() { front; "$here/scripts/ctl.sh" "$@"; }

adb forward tcp:8765 tcp:8765 >/dev/null
adb shell am force-stop com.theinterfold.aztecspike
front
for _ in $(seq 1 30); do curl -s -m 2 localhost:8765/__ctl/ready >/dev/null && break; sleep 1; done
"$here/scripts/mem.sh" "$mem" &
sampler=$!
trap 'kill $sampler 2>/dev/null || true' EXIT

step connect "{\"backend\":\"$backend\"}" 600
step connectCrisp '{}' 600
step readLogs '{}' 600
step simulateConfig '{}' 600
for _ in $(seq 1 "$count"); do step sendEmptyTx '{}' 1500; done
step bbCallStats '{}' 60
kill $sampler 2>/dev/null || true
echo "memory samples: $mem (epoch_s app_pss_kb renderer_pss_kb total_pss_kb)"
sort -k4 -n -r "$mem" | head -1 | awk '{printf "peak: app %d MB, renderer %d MB, total %d MB\n", $2/1024, $3/1024, $4/1024}'
