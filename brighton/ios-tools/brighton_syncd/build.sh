#!/bin/zsh
# Builds brighton_syncd for the ios (armv7, iOS 6) and writes it to
# ios-tools/prebuilt/brighton_syncd.bin, which the app installs into
# the root file system it prepares. Built and signed like keybag_bootstrap
# (see its build.sh for why)
set -e
cd "$(dirname "$0")"
OUT=../prebuilt/brighton_syncd.bin
TMP=$(mktemp -d)
xcrun --sdk iphoneos clang -target armv7-apple-ios6.0 -marm -Os -c brighton_syncd.c -o "$TMP/brighton_syncd.o"
xcrun ld -arch armv7 -platform_version ios 6.0 6.0 -e _main "$TMP/brighton_syncd.o" libSystem.tbd -o "$TMP/brighton_syncd.unsigned"
xcrun codesign_allocate -i "$TMP/brighton_syncd.unsigned" -a armv7 4096 -o "$TMP/brighton_syncd"
python3 ../keybag_bootstrap/legacy_adhoc_sign.py "$TMP/brighton_syncd" com.brighton.syncd entitlements.plist
cp "$TMP/brighton_syncd" "$OUT"
rm -rf "$TMP"
echo "wrote $OUT"
