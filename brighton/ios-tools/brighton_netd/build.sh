#!/usr/bin/env bash
# builds brighton_netd for the ios (armv7, ios 6) into
# ios-tools/prebuilt/brighton_netd.bin, which ios preparation
# installs with its launchd job. the iphoneos 6 sdk is the one the ios
# runs, so nothing newer than ios 6.1 can be linked in. signed the way
# keybag_bootstrap is, because ios 6 amfi cannot read modern signatures
set -euo pipefail
: "${BRIGHTON_IOS_TOOLCHAIN:?set BRIGHTON_IOS_TOOLCHAIN to a darwin cross toolchain bin directory (clang, ld, codesign_allocate)}"
: "${BRIGHTON_IOS_SDK:?set BRIGHTON_IOS_SDK to an iphoneos 6.1 sdk root}"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
case "${1:-}" in
    "") out="$root/ios-tools/prebuilt/brighton_netd.bin";;
    --desktop) out="$root/ios-tools/prebuilt/brighton_netd_desktop.bin";;
    *) echo "usage: $0 [--desktop]" >&2; exit 2;;
esac
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
# arm code: dyld 6 enters main in the state LC_MAIN names
flags=(-target armv7-apple-ios6.0 -isysroot "$BRIGHTON_IOS_SDK" -marm -Os -std=gnu99 -Wall -Wextra -Werror)
if [[ "${1:-}" == --desktop ]]; then flags+=(-DBRIGHTON_DESKTOP_LINK); fi
for source in "$here/brighton_netd.c" "$root/core/net/slip.c" "$root/core/net/host_time.c"; do
    "$BRIGHTON_IOS_TOOLCHAIN/clang" "${flags[@]}" -I"$root/core/net" -c "$source" \
        -o "$stage/$(basename "$source" .c).o"
done
"$BRIGHTON_IOS_TOOLCHAIN/clang" "${flags[@]}" -B"$BRIGHTON_IOS_TOOLCHAIN" "$stage"/*.o \
    -framework CoreFoundation -framework SystemConfiguration -o "$stage/unsigned"
"$BRIGHTON_IOS_TOOLCHAIN/codesign_allocate" -i "$stage/unsigned" -a armv7 4096 -o "$stage/brighton_netd"
python3 "$here/../keybag_bootstrap/legacy_adhoc_sign.py" "$stage/brighton_netd" dev.brighton.netd "$here/entitlements.plist"
install -m 0644 "$stage/brighton_netd" "$out"
echo "wrote $out"
