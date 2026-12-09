#!/usr/bin/env bash
# builds the rust helpers (core/rust) as a static library the swift engine links:
#   scripts/build_rust.sh host      build/rust/host/libbrighton_rs.a, for the machine running the tests
#   scripts/build_rust.sh android   build/rust/android/libbrighton_rs.a, for aarch64-linux-android
# BRIGHTON_CARGO picks cargo, BRIGHTON_RUST_FLAGS adds rustc flags. the library has no std and needs no linker of its own
set -euo pipefail
kind=${1:-host}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PATH="$HOME/.cargo/bin:$PATH"
cargo=${BRIGHTON_CARGO:-cargo}
command -v "$cargo" >/dev/null || { echo 'cargo not found, install rust with rustup (stable, plus the aarch64-linux-android target for the apk)' >&2; exit 1; }
cd "$root"
export CARGO_TARGET_DIR="$root/build/rust/target"
arguments=(build --release --manifest-path core/rust/Cargo.toml)
case "$kind" in
    host) built="$CARGO_TARGET_DIR/release" ;;
    android)
        arguments+=(--target aarch64-linux-android)
        built="$CARGO_TARGET_DIR/aarch64-linux-android/release" ;;
    *) echo "usage: build_rust.sh host|android" >&2; exit 1 ;;
esac
RUSTFLAGS="${BRIGHTON_RUST_FLAGS:-}" "$cargo" "${arguments[@]}"
mkdir -p "build/rust/$kind"
install -m 0644 "$built/libbrighton_rs.a" "build/rust/$kind/libbrighton_rs.a"
echo "build/rust/$kind/libbrighton_rs.a"
