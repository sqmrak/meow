#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 || ! $2 =~ ^(linux|macos)-(x86_64|aarch64)$ || ! $3 =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
    echo "usage: $0 BINARY PLATFORM TAG" >&2
    exit 2
fi
name="meow-$3-$2"
mkdir -p dist
stage=$(mktemp -d dist/package.XXXXXXXX)
trap 'rm -r -- "$stage"' EXIT
mkdir "$stage/$name"
install -m 755 "$1" "$stage/$name/meow"
cp LICENSE README.md "$stage/$name/"
tar -C "$stage" -czf "$stage/$name.tar.gz" "$name"
mv "$stage/$name.tar.gz" dist/
echo "dist/$name.tar.gz"
