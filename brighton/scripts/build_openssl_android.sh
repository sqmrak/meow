#!/usr/bin/env bash
set -euo pipefail

: "${BRIGHTON_NDK:?set BRIGHTON_NDK to an android ndk root}"
: "${BRIGHTON_OPENSSL_SOURCE:?set BRIGHTON_OPENSSL_SOURCE to an openssl 3 source tree}"
BRIGHTON_CC=${BRIGHTON_CC:-clang}
BRIGHTON_AR=${BRIGHTON_AR:-llvm-ar}
BRIGHTON_RANLIB=${BRIGHTON_RANLIB:-llvm-ranlib}
BRIGHTON_ANDROID_API=${BRIGHTON_ANDROID_API:-28}
BRIGHTON_JOBS=${BRIGHTON_JOBS:-4}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BRIGHTON_OPENSSL=${BRIGHTON_OPENSSL:-"$root/.toolchains/openssl-android$BRIGHTON_ANDROID_API"}
case "$BRIGHTON_ANDROID_API" in *[!0-9]*|'') echo 'invalid android api' >&2; exit 1 ;; esac
prebuilt=("$BRIGHTON_NDK"/toolchains/llvm/prebuilt/*)
[[ ${#prebuilt[@]} == 1 && -d ${prebuilt[0]}/sysroot ]] || {
    echo 'expected one ndk prebuilt sysroot' >&2; exit 1;
}
[[ -f $BRIGHTON_OPENSSL_SOURCE/Configure ]] || { echo 'missing openssl Configure' >&2; exit 1; }
for tool in "$BRIGHTON_CC" "$BRIGHTON_AR" "$BRIGHTON_RANLIB"; do
    command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done
resources=("${prebuilt[0]}"/lib/clang/*)
[[ ${#resources[@]} == 1 && -d ${resources[0]} ]] || { echo 'expected one ndk clang resource directory' >&2; exit 1; }
export BRIGHTON_CC BRIGHTON_ANDROID_API
export BRIGHTON_NDK_SYSROOT="${prebuilt[0]}/sysroot"
export BRIGHTON_NDK_RESOURCES="${resources[0]}"
stage="$root/.build/openssl-android$BRIGHTON_ANDROID_API"
mkdir -p "$stage"
cat > "$stage/cc" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
exec "$BRIGHTON_CC" --target="aarch64-linux-android$BRIGHTON_ANDROID_API" \
    --sysroot="$BRIGHTON_NDK_SYSROOT" -resource-dir="$BRIGHTON_NDK_RESOURCES" "$@"
WRAPPER
chmod +x "$stage/cc"
cd "$stage"
# the ndk ships x86 tools, use host llvm with the android sysroot on arm64 linux
CC="$stage/cc" AR="$BRIGHTON_AR" RANLIB="$BRIGHTON_RANLIB" \
    perl "$BRIGHTON_OPENSSL_SOURCE/Configure" linux-aarch64 \
    no-shared no-tests no-apps no-module no-dso -fPIC \
    --prefix="$BRIGHTON_OPENSSL" --libdir=lib
make -j "$BRIGHTON_JOBS" build_libs
make install_dev
