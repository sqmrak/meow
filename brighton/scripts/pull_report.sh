#!/usr/bin/env bash
# pulls the newest developer report (txt and csv) from the phone over adb, usb or wireless, and prints where it went.
# BRIGHTON_ADB picks the adb binary, ANDROID_SERIAL the device when more than one is connected
set -euo pipefail
adb=${BRIGHTON_ADB:-adb}
out=${1:-${BRIGHTON_REPORTS:-build/reports/device}}
mkdir -p "$out"
newest=""
for directory in /sdcard/Download/Brighton /sdcard/Android/data/dev.brighton/files/diagnostics; do
    latest=$("$adb" shell "ls -1 $directory/brighton-*.txt 2>/dev/null | tail -n 1" | tr -d '\r') || true
    if [[ -n $latest ]]; then newest=$latest; break; fi
done
[[ -n $newest ]] || { echo 'no report on the phone, turn on settings, developer functions, collect data and run the ios' >&2; exit 1; }
"$adb" pull "$newest" "$out/" >/dev/null
table=${newest%.txt}.csv
"$adb" pull "$table" "$out/" >/dev/null 2>&1 || echo "no csv next to $(basename "$newest")" >&2
echo "$out/$(basename "$newest")"
