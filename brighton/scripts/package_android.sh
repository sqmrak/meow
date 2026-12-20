#!/usr/bin/env bash
set -euo pipefail
version=$(awk '/^version: / {print $2}' app/flutter/pubspec.yaml)
name="Brighton-v${version:?missing app version}"
export PATH="$JAVA_HOME/bin:$PATH"

make android
./scripts/build_jni_android.sh
BRIGHTON_JAVA_HOME="$JAVA_HOME" ./scripts/test_android_host.sh
(
  cd app/flutter
  flutter pub get
  flutter analyze
  flutter test
  flutter build apk --debug --target-platform android-arm64
)

apk=app/flutter/build/app/outputs/flutter-apk/app-debug.apk
apksigner verify "$apk"
zipalign -c -P 16 4 "$apk"
unzip -tq "$apk"
unzip -l "$apk" 'lib/arm64-v8a/libBrighton*.so' 'assets/ios-tools.zip'
mkdir -p build/dist
cp "$apk" "build/dist/$name.apk"
