#!/usr/bin/env bash
# records the cpu of the running app on the phone with simpleperf (the app is profileable, no root) and prints where the
# time goes by symbol and by library. generated ios code has no symbols and shows as one anonymous block, the share of
# everything else (the translator, the interpreter in place, the memory helpers, gl) is what this is for.
# usage: scripts/profile_phone.sh [seconds] [output directory]; ANDROID_SERIAL picks the device, BRIGHTON_ADB the adb binary
set -euo pipefail
adb=${BRIGHTON_ADB:-adb}
seconds=${1:-15}
out=${2:-${BRIGHTON_REPORTS:-build/reports/device}}
package=dev.brighton
pid=$("$adb" shell pidof "$package" | tr -d '\r') || true
[[ -n $pid ]] || { echo "$package is not running, start the app and the ios first" >&2; exit 1; }
mkdir -p "$out"
remote=/data/local/tmp/brighton-perf.data
"$adb" shell "simpleperf record -p $pid -f 1000 -g --duration $seconds -o $remote" >/dev/null
stamp=$(date +%Y%m%d-%H%M%S)
text="$out/brighton-perf-$stamp.txt"
{
    echo "simpleperf, $seconds s, pid $pid"
    echo; echo "== by symbol (self time) =="
    "$adb" shell "simpleperf report -i $remote --sort symbol --percent-limit 0.4 --print-event-count" | head -80
    echo; echo "== by library =="
    "$adb" shell "simpleperf report -i $remote --sort dso --percent-limit 0.3" | head -30
    echo; echo "== by thread =="
    "$adb" shell "simpleperf report -i $remote --sort comm,tid --percent-limit 0.5" | head -20
} > "$text"
"$adb" pull "$remote" "$out/brighton-perf-$stamp.data" >/dev/null
"$adb" shell rm -f "$remote"
echo "$text"
