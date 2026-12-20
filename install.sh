#!/usr/bin/env bash
set -euo pipefail

repo=sqmrak/meow
prefix=${PREFIX:-$HOME/.local}
usage() {
    echo "usage: install.sh [--gui] [--ci | --from DIR | latest | vTAG] | --source"
}
fail() {
    echo "meow: $*" >&2
    exit 1
}
program=meow
if [[ ${1:-} == --gui ]]; then
    program=meow-gui
    shift
fi
mode=${1:---ci}
case "$mode" in
    --help|-h) usage; exit 0 ;;
    --from) [[ $# == 2 && -d $2 ]] || fail "expected a package directory" ;;
    *) [[ $# -le 1 ]] || { usage >&2; exit 2; } ;;
esac
case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    MINGW*|MSYS*) os=windows; program=$program.exe ;;
    *) fail "unsupported host" ;;
esac
if [[ $mode == --source ]]; then
    [[ $program != meow-gui* ]] || fail "--source builds the CLI only"
    root=$(cd "$(dirname "$0")" && pwd)
    [[ -f $root/Cargo.lock && -f $root/install.sh ]] || fail "run ./install.sh --source from a meow checkout"
    (cd "$root" && cargo install --locked --path . --root "$prefix" --force)
    exit
fi
[[ -z ${TERMUX_VERSION:-} && $(uname -o 2>/dev/null || true) != Android ]] || fail "use --source in termux"
case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64|amd64) arch=x86_64 ;;
    *) fail "unsupported architecture" ;;
esac
artifact=$os-$arch
stem=meow
suffix=tar.gz
if [[ $program == meow-gui* ]]; then
    [[ $os == linux ]] || fail "the editor AppImage requires linux"
    artifact=appimage-$arch
    stem=meow-gui
    suffix=AppImage
elif [[ $os == windows ]]; then
    [[ $arch == x86_64 ]] || fail "windows packages require x86_64"
    wintar="${SYSTEMROOT:-C:/Windows}/System32/tar.exe"
    suffix=zip
fi
download() {
    curl -q --proto '=https' -fsSL --retry 2 "$@"
}
verify() {
    local expected=$1 file=$2 actual
    [[ $expected =~ ^[[:xdigit:]]{64}$ ]] || fail "missing or invalid checksum for $file"
    if command -v sha256sum >/dev/null; then
        actual=$(sha256sum -b < "$file")
    else
        actual=$(shasum -b -a 256 < "$file")
    fi
    [[ ${actual%% *} == "$expected" ]] || fail "checksum mismatch for $file"
}
fetch_artifact() {
    local name=$1 digest
    digest=$(awk -F '"' -v name="$name" '
        $2 == "name" { selected = ($4 == name) }
        selected && $2 == "digest" && $4 ~ /^sha256:/ { print substr($4, 8) }
    ' "$stage/artifacts.json")
    [[ $digest =~ ^[[:xdigit:]]{64}$ ]] || fail "no GitHub digest for $name"
    download "https://nightly.link/$repo/actions/runs/$run/$name.zip" -o "$stage/$name.zip"
    verify "$digest" "$stage/$name.zip"
}
stage=$(mktemp -d)
trap 'rm -r -- "$stage"' EXIT
packages=$stage
case "$mode" in
    --ci)
        if [[ $os != windows ]]; then
            command -v unzip >/dev/null || fail "install unzip to extract build artifacts"
        fi
        api=https://api.github.com/repos/$repo/actions
        download "$api/workflows/build.yml/runs?branch=main&event=push&status=success&per_page=1" -o "$stage/runs.json"
        run=$(awk -F '[:,]' '/^[[:space:]]*"id":/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$stage/runs.json")
        [[ $run =~ ^[0-9]+$ ]] || fail "no successful main build"
        echo "https://github.com/$repo/actions/runs/$run"
        download "$api/runs/$run/artifacts" -o "$stage/artifacts.json"
        fetch_artifact checksums
        fetch_artifact "$artifact"
        pattern="$stem-v[0-9]*-$os-$arch.$suffix"
        if [[ $os == windows ]]; then
            "$wintar" -xf "$stage/checksums.zip" -C "$stage" SHA256SUMS
            "$wintar" -xf "$stage/$artifact.zip" -C "$stage" "$pattern"
        else
            unzip -p "$stage/checksums.zip" SHA256SUMS > "$stage/SHA256SUMS"
            unzip -j "$stage/$artifact.zip" "$pattern" -d "$stage"
        fi
        ;;
    --from) packages=$2 ;;
    *)
        tag=$mode
        if [[ $tag == latest ]]; then
            url=$(download -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")
            tag=${url##*/}
            [[ $tag != releases ]] || fail "no release yet, use --ci"
        fi
        [[ $tag =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || fail "expected a release tag, see --help"
        base=https://github.com/$repo/releases/download/$tag
        file=$stem-$tag-$os-$arch.$suffix
        download "$base/SHA256SUMS" -o "$stage/SHA256SUMS"
        download "$base/$file" -o "$stage/$file"
        ;;
esac
set -- "$packages/$stem"-v[0-9]*-"$os-$arch.$suffix"
[[ $# == 1 && -f $1 ]] || fail "expected one $stem package for $os-$arch"
file=${1##*/}
[[ $file =~ ^[a-zA-Z0-9._-]+$ ]] || fail "invalid package name"
expected=$(awk -v file="$file" '{ sub(/\r$/, ""); sub(/^\*/, "", $2) } $2 == file { print $1 }' "$packages/SHA256SUMS")
verify "$expected" "$1"
case "$suffix" in
    AppImage) binary=$1 ;;
    zip) binary=$stage/meow.exe; "$wintar" -xOf "$1" "${file%.zip}/meow.exe" > "$binary" ;;
    tar.gz) binary=$stage/meow; tar -xzOf "$1" "${file%.tar.gz}/meow" > "$binary" ;;
esac
[[ -s $binary ]] || fail "empty executable"
mkdir -p "$prefix/bin"
install -m 755 "$binary" "$prefix/bin/$program"
echo "installed $prefix/bin/$program"
