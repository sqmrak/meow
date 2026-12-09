#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set the darwin cross toolchain bin directory}"
: "${BRIGHTON_IOS_SDK:?set the iphoneos 6.1 sdk root}"
[[ $# == 1 ]] || { echo 'usage: build.sh output-directory' >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
crt=${BRIGHTON_IOS_CRT:-$BRIGHTON_IOS_SDK/usr/lib/crt1.3.1.o}
test -f "$crt" || { echo "missing ios 3 startup object: $crt" >&2; exit 1; }
out=$1
mkdir -p "$out"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
link_sdk=${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}
build() { # name source frameworks...
    local name=$1 source=$2
    shift 2
    "$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios3.1 -isysroot "$BRIGHTON_IOS_SDK" -marm -Os -fno-objc-arc -Wall -Wextra -Werror \
        -fno-stack-protector -c "$here/$source" -o "$stage/$name.o"
    "$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios3.1 -isysroot "$link_sdk" -nostartfiles "$crt" "$stage/$name.o" \
        "$@" -lobjc -o "$stage/$name.unsigned"
    "$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/$name.unsigned" -a armv7 8192 -o "$stage/$name"
    python3 "$root/ios-tools/keybag_bootstrap/legacy_adhoc_sign.py" "$stage/$name" "dev.brighton.$name" "$here/entitlements.plist"
    cp "$stage/$name" "$out/$name"
}
build GLApp app.m -framework Foundation -framework UIKit -framework QuartzCore -framework OpenGLES -framework CoreGraphics -framework CoreFoundation
build glapp-launcher launcher.c -framework CoreFoundation
cp "$here/Info.plist" "$out/Info.plist"
