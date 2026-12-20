#!/usr/bin/env bash
set -euo pipefail

repo=sqmrak/meow
prefix=${PREFIX:-$HOME/.local}
tag=${1:-latest}
case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) echo "use the Windows zip or build from source" >&2; exit 1 ;;
esac
case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64|amd64) arch=x86_64 ;;
    *) echo "unsupported architecture" >&2; exit 1 ;;
esac
download() {
    curl -q --proto '=https' -fsSL --retry 2 "$@"
}
if [[ $tag == latest ]]; then
    url=$(download -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")
    tag=${url##*/}
fi
[[ $tag =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || { echo "expected a release tag such as v3.0.0-stable" >&2; exit 1; }
name=meow-$tag-$os-$arch
base=https://github.com/$repo/releases/download/$tag
stage=$(mktemp -d)
trap 'rm -r -- "$stage"' EXIT
download "$base/SHA256SUMS" -o "$stage/SHA256SUMS"
download "$base/$name.tar.gz" -o "$stage/$name.tar.gz"
(
    cd "$stage"
    expected=$(awk -v file="$name.tar.gz" '$2 == file { print $1 }' SHA256SUMS)
    [[ $expected =~ ^[[:xdigit:]]{64}$ ]] || { echo "missing or invalid checksum" >&2; exit 1; }
    if command -v sha256sum >/dev/null; then
        printf '%s  %s\n' "$expected" "$name.tar.gz" | sha256sum -c -
    else
        printf '%s  %s\n' "$expected" "$name.tar.gz" | shasum -a 256 -c -
    fi
    tar -xzOf "$name.tar.gz" "$name/meow" > meow
    test -s meow
)
mkdir -p "$prefix/bin"
install -m 755 "$stage/meow" "$prefix/bin/meow"
echo "installed $prefix/bin/meow"
