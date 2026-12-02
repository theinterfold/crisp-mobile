#!/usr/bin/env bash
# Sample PSS (KB) of the spike app and its WebView renderer every 2 s: mem.sh <outfile>. Stop with Ctrl-C / kill.
# Columns: epoch_s app_pss renderer_pss total_pss
out="${1:-/tmp/aztec-spike-mem.csv}"
: > "$out"
while true; do
  ps_out=$(adb shell ps -A -o PID,NAME 2>/dev/null)
  app=$(echo "$ps_out" | awk '$2=="com.theinterfold.aztecspike"{print $1}')
  ren=$(echo "$ps_out" | awk '$2 ~ /^com.google.android.webview:sandboxed_process/{print $1}' | head -1)
  pss() { adb shell dumpsys meminfo "$1" 2>/dev/null | awk '/TOTAL PSS:/{print $3; exit}'; }
  a=$( [ -n "$app" ] && pss "$app" || echo 0 ); r=$( [ -n "$ren" ] && pss "$ren" || echo 0 )
  echo "$(date +%s) ${a:-0} ${r:-0} $(( ${a:-0} + ${r:-0} ))" >> "$out"
  sleep 2
done
