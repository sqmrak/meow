#!/usr/bin/env bash
set -euo pipefail

: "${BRIGHTON_NDK:?set BRIGHTON_NDK to an android ndk root}"
: "${BRIGHTON_OPENSSL:?set BRIGHTON_OPENSSL to the android openssl prefix}"
BRIGHTON_SWIFT=${BRIGHTON_SWIFT:-swift}
BRIGHTON_ANDROID_API=${BRIGHTON_ANDROID_API:-28}
BRIGHTON_SWIFT_SDK=${BRIGHTON_SWIFT_SDK:-swift-6.4.0-RELEASE_android}
BRIGHTON_SWIFT_SDKS=${BRIGHTON_SWIFT_SDKS:-"$HOME/.swiftpm/swift-sdks"}
BRIGHTON_READELF=${BRIGHTON_READELF:-readelf}
BRIGHTON_JOBS=${BRIGHTON_JOBS:-4}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
case "$BRIGHTON_ANDROID_API" in *[!0-9]*|'') echo 'invalid android api' >&2; exit 1 ;; esac
sdk="$BRIGHTON_SWIFT_SDKS/$BRIGHTON_SWIFT_SDK.artifactbundle/swift-android"
prebuilt=("$BRIGHTON_NDK"/toolchains/llvm/prebuilt/*)
[[ ${#prebuilt[@]} == 1 && -d ${prebuilt[0]}/sysroot ]] || { echo 'expected one ndk sysroot' >&2; exit 1; }
[[ -d $sdk/ndk-sysroot ]] || { echo 'configure the swift android sdk with its setup-android-sdk.sh first' >&2; exit 1; }
[[ -f $BRIGHTON_OPENSSL/lib/libcrypto.a && -f $BRIGHTON_OPENSSL/include/openssl/evp.h ]] || {
    echo 'build android openssl with scripts/build_openssl_android.sh first' >&2; exit 1;
}
cd "$root"
"$root/scripts/build_rust.sh" android
"$BRIGHTON_SWIFT" build --build-system native --configuration release \
    --swift-sdks-path "$BRIGHTON_SWIFT_SDKS" --swift-sdk "$BRIGHTON_SWIFT_SDK" \
    --triple "aarch64-unknown-linux-android$BRIGHTON_ANDROID_API" \
    --product BrightonCore --jobs "$BRIGHTON_JOBS" \
    -Xswiftc -enforce-exclusivity=unchecked \
    -Xcc "-I$BRIGHTON_OPENSSL/include" -Xlinker "-L$BRIGHTON_OPENSSL/lib" \
    -Xlinker --exclude-libs=libcrypto.a
python3 scripts/stage_android_core.py \
    --core ".build/aarch64-unknown-linux-android$BRIGHTON_ANDROID_API/release/libBrightonCore.so" \
    --swift-libs "$sdk/swift-resources/usr/lib/swift-aarch64/android" \
    --ndk-libs "${prebuilt[0]}/sysroot/usr/lib/aarch64-linux-android" \
    --output build/android --api "$BRIGHTON_ANDROID_API" --readelf "$BRIGHTON_READELF"
