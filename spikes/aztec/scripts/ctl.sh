#!/usr/bin/env bash
# Drive the spike app over the loopback control channel: ctl.sh <cmd> [json-args] [timeoutSec]
# Needs `adb forward tcp:8765 tcp:8765`. Prints the JSON result of the page command.
cmd="$1"; args="${2:-{\}}"; timeout="${3:-1200}"
curl -s -m $((timeout + 30)) localhost:8765/__ctl/run -d "{\"cmd\":\"$cmd\",\"args\":$args,\"timeoutSec\":$timeout}"
echo
