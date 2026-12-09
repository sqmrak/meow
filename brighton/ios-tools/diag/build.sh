#!/usr/bin/env bash
# builds the bring-up probe for the ios (armv7, iOS 5 deployment) into ios-tools/prebuilt/brighton_diag.bin
# BRIGHTON_IOS_TC is the ios clang and ldid directory, BRIGHTON_IOS_SDK a legacy iphoneos sdk root, BRIGHTON_IOS_CRT its crt1 object
set -euo pipefail
cd "$(dirname "$0")"
: "${BRIGHTON_IOS_TC:?set BRIGHTON_IOS_TC}" "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK}" "${BRIGHTON_IOS_CRT:?set BRIGHTON_IOS_CRT}"
out=../prebuilt/brighton_diag.bin
"$BRIGHTON_IOS_TC/clang" -B"$BRIGHTON_IOS_TC" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" -Os -nostartfiles \
    "$BRIGHTON_IOS_CRT" brighton_diag.c -o "$out"
"$BRIGHTON_IOS_TC/ldid" -Sentitlements.plist "$out"
echo "wrote $out"
