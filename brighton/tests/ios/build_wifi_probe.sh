#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set BRIGHTON_IOS_TOOLCHAIN}"
: "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK to an ios 5.1 sdk}"
BRIGHTON_IOS_CRT=${BRIGHTON_IOS_CRT:-$BRIGHTON_IOS_SDK/usr/lib/crt1.o}
BRIGHTON_IOS_LINK_SDK=${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}
[[ $# == 1 ]] || { echo 'usage: build_wifi_probe.sh output' >&2; exit 1; }
test -f "$BRIGHTON_IOS_CRT" || { echo "missing ios 5 crt: $BRIGHTON_IOS_CRT" >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -std=c99 -Wall -Wextra -Werror -I"$root/core/net" \
    -c "$here/wifi_probe.c" -o "$stage/probe.o"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -std=c99 -Wall -Wextra -Werror -I"$root/core/net" \
    -c "$root/core/net/host_time.c" -o "$stage/host_time.o"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios5.0 \
    -isysroot "$BRIGHTON_IOS_LINK_SDK" -nostartfiles "$BRIGHTON_IOS_CRT" "$stage/probe.o" "$stage/host_time.o" \
    -framework CoreFoundation -framework SystemConfiguration -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$stage/probe"
python3 "$root/ios-tools/keybag_bootstrap/legacy_adhoc_sign.py" "$stage/probe" \
    dev.brighton.wifi.probe "$here/wifi_probe_entitlements.plist"
install -m 0755 "$stage/probe" "$1"
