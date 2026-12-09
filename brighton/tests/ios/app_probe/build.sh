#!/usr/bin/env bash
# builds a small signed ios 6 application and packs it as an ipa, to test installing apps into a ios.
# the signature is the classic ad hoc layout ios 6 AMFI reads
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set the darwin cross toolchain bin directory}"
: "${BRIGHTON_IOS_SDK:?set the iphoneos 6.1 sdk root}"
[[ $# == 1 ]] || { echo 'usage: build.sh output.ipa' >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/Payload/BrightonProbe.app"
mkdir -p "$app"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios6.0 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -fobjc-runtime=ios-6.0 -fno-objc-arc -Wall -Wextra -Werror -Wno-unused-parameter \
    -c "$here/probe.m" -o "$stage/probe.o"
# stubs avoid the old linux linker's mmap failure on unaligned fat SDK slices
"$BRIGHTON_IOS_TOOLCHAIN/ld" -arch armv7 -ios_version_min 6.0 -e _main \
    "$stage/probe.o" "$here/System.tbd" "$here/libobjc.tbd" "$here/CoreFoundation.tbd" \
    "$here/Foundation.tbd" "$here/UIKit.tbd" -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$app/BrightonProbe"
python3 "$root/ios-tools/keybag_bootstrap/legacy_adhoc_sign.py" "$app/BrightonProbe" dev.brighton.probe "$here/entitlements.plist"
cp "$here/Info.plist" "$app/Info.plist"
printf 'APPL????' > "$app/PkgInfo"
python3 "$here/make_icons.py" "$app"
(cd "$stage" && zip -q -r -X "$stage/probe.ipa" Payload)
cp "$stage/probe.ipa" "$1"
