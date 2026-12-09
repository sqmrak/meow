#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set the darwin cross toolchain bin directory}"
: "${BRIGHTON_IOS_SDK:?set the iphoneos 6.1 sdk root}"
[[ $# == 1 ]] || { echo 'usage: build.sh output' >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
crt=${BRIGHTON_IOS_CRT:-$BRIGHTON_IOS_SDK/usr/lib/crt1.3.1.o}
test -f "$crt" || { echo "missing ios 3 startup object: $crt" >&2; exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios3.1 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -fno-objc-arc -Wall -Wextra -Werror -fno-stack-protector -c "$here/probe.m" -o "$stage/probe.o"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios3.1 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -fno-objc-arc -Wall -Wextra -Werror -fno-stack-protector -c "$here/probe_es1.m" -o "$stage/probe_es1.o"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios3.1 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -fno-objc-arc -Wall -Wextra -Werror -fno-stack-protector -c "$here/probe_drawable.m" -o "$stage/probe_drawable.o"
# ios 3 dyld enters through LC_UNIXTHREAD, the ios 5 crt1.o calls newer libSystem entry points
"$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios3.1 \
    -isysroot "${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}" -nostartfiles "$crt" "$stage/probe.o" "$stage/probe_es1.o" "$stage/probe_drawable.o" \
    -framework Foundation -framework QuartzCore -framework OpenGLES -framework CoreFoundation -lobjc -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 8192 -o "$stage/probe"
python3 "$root/ios-tools/keybag_bootstrap/legacy_adhoc_sign.py" "$stage/probe" dev.brighton.glprobe "$here/entitlements.plist"
cp "$stage/probe" "$1"
