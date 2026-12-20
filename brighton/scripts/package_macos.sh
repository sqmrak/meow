#!/usr/bin/env bash
set -euo pipefail
version=$(awk '/^version: / {print $2}' app/flutter/pubspec.yaml)
arch=$(uname -m)
if [[ $arch == x86_64 ]]; then arch=x64; fi
name="Brighton-v${version:?missing app version}-macos-$arch"
mkdir -p build/dist
stage=$(mktemp -d "$PWD/build/dist/macos.XXXXXX")
mkdir "$stage/image"

python3 -B -m macos --output "$stage/runtime" \
  --cc "$(xcrun --find clang)" --swift "$(xcrun --find swiftc)" \
  --graphics "${BRIGHTON_GRAPHICS:?set the path to the native angle sdk}"
(cd app/flutter && flutter build macos --release)
app="$stage/image/brighton.app"
ditto app/flutter/build/macos/Build/Products/Release/brighton.app "$app"
mv "$stage/runtime" "$app/Contents/MacOS/runtime"
# codesign treats guest binaries in MacOS as nested host code
for dir in ios-tools scripts; do
  mv "$app/Contents/MacOS/runtime/$dir" "$app/Contents/Resources/$dir"
  ln -s "../../Resources/$dir" "$app/Contents/MacOS/runtime/$dir"
done
test -f "$app/Contents/MacOS/runtime/scripts/prepare_ios.py"
lipo "$app/Contents/MacOS/brighton" -verify_arch "$(uname -m)"
lipo "$app/Contents/MacOS/runtime/brighton-desktop" -verify_arch "$(uname -m)"
codesign --force --sign - \
  --entitlements app/flutter/macos/Runner/Release.entitlements "$app"
codesign --verify --deep --strict "$app"

hdiutil create -volname "$name" -srcfolder "$stage/image" -format UDZO "$stage/$name.dmg"
hdiutil verify "$stage/$name.dmg"
mv "$stage/$name.dmg" "build/dist/$name.dmg"
