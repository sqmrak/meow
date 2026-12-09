#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set BRIGHTON_IOS_TOOLCHAIN}"
: "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK to an ios 5.1 sdk}"
BRIGHTON_IOS_LINK_SDK=${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" \
    -marm -Os -std=c99 -Wall -Wextra -Werror -I"$root/core/session" \
    -c "$here/brighton_wifi.c" -o "$stage/wifi.o"
"$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios5.0 \
    -isysroot "$BRIGHTON_IOS_LINK_SDK" -dynamiclib "$stage/wifi.o" -framework CoreFoundation \
    -Wl,-install_name,/usr/lib/libbrighton_wifi.dylib -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$stage/wifi.dylib"
python3 "$here/../keybag_bootstrap/legacy_adhoc_sign.py" "$stage/wifi.dylib" dev.brighton.wifi "$here/../brighton_netd/entitlements.plist"
install -m 0644 "$stage/wifi.dylib" "$root/ios-tools/prebuilt/brighton_wifi_ios5.dylib"
