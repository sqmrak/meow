#!/usr/bin/env bash
# builds keybag_bootstrap for the ios 5.1.1 iPad (armv7, iOS 5 deployment) into ios-tools/prebuilt/keybag_bootstrap_ios5.bin
# iOS 5 dyld has no LC_MAIN, so the entry comes from a crt1 object (LC_UNIXTHREAD), unlike build.sh
# BRIGHTON_IOS_TC is the ios clang and ldid directory, BRIGHTON_IOS_SDK a legacy iphoneos sdk root, BRIGHTON_IOS_CRT its crt1 object
set -euo pipefail
cd "$(dirname "$0")"
: "${BRIGHTON_IOS_TC:?set BRIGHTON_IOS_TC}" "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK}" "${BRIGHTON_IOS_CRT:?set BRIGHTON_IOS_CRT}"
out=../prebuilt/keybag_bootstrap_ios5.bin
"$BRIGHTON_IOS_TC/clang" -B"$BRIGHTON_IOS_TC" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" -Os -nostartfiles -DBRIGHTON_EFFACEABLE \
    "$BRIGHTON_IOS_CRT" keybag_bootstrap.c -o "$out"
"$BRIGHTON_IOS_TC/ldid" -Sentitlements.plist "$out"
echo "wrote $out"
