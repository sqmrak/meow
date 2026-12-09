#!/usr/bin/env bash
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set BRIGHTON_IOS_TOOLCHAIN}"
: "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK to an ios 5.1 sdk}"
BRIGHTON_IOS_CRT=${BRIGHTON_IOS_CRT:-$BRIGHTON_IOS_SDK/usr/lib/crt1.o}
BRIGHTON_IOS_LINK_SDK=${BRIGHTON_IOS_LINK_SDK:-$BRIGHTON_IOS_SDK}
test -f "$BRIGHTON_IOS_CRT" || { echo "missing ios 5 crt: $BRIGHTON_IOS_CRT" >&2; exit 1; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
for source in "$here/brighton_netd.c" "$root/core/net/slip.c" "$root/core/net/host_time.c"; do
    "$BRIGHTON_IOS_TOOLCHAIN/clang" -target armv7-apple-ios5.0 -isysroot "$BRIGHTON_IOS_SDK" \
        -marm -Os -std=gnu99 -Wall -Wextra -Werror -DBRIGHTON_WIFI_HOST \
        -I"$root/core/net" -I"$root/core/session" -c "$source" -o "$stage/$(basename "$source" .c).o"
done
# ios 5 dyld starts from LC_UNIXTHREAD and cannot read LC_MAIN
"$BRIGHTON_IOS_TOOLCHAIN/clang" -B"$BRIGHTON_IOS_TOOLCHAIN" -target armv7-apple-ios5.0 \
    -isysroot "$BRIGHTON_IOS_LINK_SDK" -nostartfiles "$BRIGHTON_IOS_CRT" "$stage"/*.o \
    -framework CoreFoundation -framework SystemConfiguration -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$stage/netd"
python3 "$here/../keybag_bootstrap/legacy_adhoc_sign.py" "$stage/netd" dev.brighton.netd "$here/entitlements.plist"
install -m 0644 "$stage/netd" "$root/ios-tools/prebuilt/brighton_netd_ios5.bin"
