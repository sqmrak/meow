#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set the darwin cross toolchain bin directory}"
: "${BRIGHTON_IOS_SDK:?set the iphoneos 6.1 sdk root}"
[[ $# == 1 ]] || { echo 'usage: build.sh output' >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
deployment=${BRIGHTON_IOS_VERSION:-6.0}
case "$deployment" in 3.1|6.0) ;; *) echo "unsupported probe deployment: $deployment" >&2; exit 1 ;; esac
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios"$deployment" -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -std=gnu99 -Wall -Wextra -Werror -fno-stack-protector \
    -c "$here/probe.c" -o "$stage/probe.o"
if [[ $deployment == 3.1 ]]; then
    crt=${BRIGHTON_IOS_CRT:-$BRIGHTON_IOS_SDK/usr/lib/crt1.3.1.o}
    test -f "$crt" || { echo "missing ios 3 startup object: $crt" >&2; exit 1; }
    "$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios3.1 \
        -isysroot "${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}" -nostartfiles "$crt" "$stage/probe.o" \
        -framework AudioToolbox -framework CoreFoundation -o "$stage/unsigned"
else
    # stubs avoid the old linux linker's mmap failure on unaligned fat SDK slices
    "$BRIGHTON_IOS_TOOLCHAIN/ld" -arch armv7 -ios_version_min 6.0 -e _main \
        "$stage/probe.o" "$here/System.tbd" "$here/AudioToolbox.tbd" "$here/CoreFoundation.tbd" \
        -o "$stage/unsigned"
fi
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$stage/probe"
python3 "$root/ios-tools/keybag_bootstrap/legacy_adhoc_sign.py" \
    "$stage/probe" dev.brighton.audioquality "$here/entitlements.plist"
cp "$stage/probe" "$1"
