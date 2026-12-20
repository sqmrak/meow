# standalone builds

run each recipe from the brighton checkout root with flutter 3.35.7. the
desktop recipes use native toolchains on the target os and architecture.
the app version comes from `app/flutter/pubspec.yaml`.

| host | artifact in `build/dist/` |
| --- | --- |
| android | `Brighton-v2.0.0-stable.apk` |
| linux | `Brighton-v2.0.0-stable-linux-arm64.tar.gz` |
| linux | `Brighton-v2.0.0-stable-linux-x64.tar.gz` |
| macos | `Brighton-v2.0.0-stable-macos-arm64.dmg` |
| macos | `Brighton-v2.0.0-stable-macos-x64.dmg` |
| windows | `Brighton-v2.0.0-stable-windows-x64.zip` |

keep artifacts for different architectures in separate directories. desktop
guest preparation needs python 3.11 or later on the destination machine,
using `py -3` on windows. see the [standalone console guide](flutter.md) for
firmware preparation and first launch.

## github actions

the [build workflow](../../.github/workflows/build.yml) runs on pull requests,
pushes to main, version tags and manual runs. download the package for each
host from the run. linux and macos build separately for arm64 and x64.

pushing a version tag matching the app version creates a github release
with the five desktop packages and `SHA256SUMS.txt`. the debug apk stays
in actions. tags ending in `-stable` mark stable releases.

## android

use jdk 17, android sdk 35, an android swift sdk configured with its
`setup-android-sdk.sh`, and the rust `aarch64-linux-android` target. set
`BRIGHTON_NDK` and `BRIGHTON_OPENSSL` as described in the
[native build guide](build.md#android-native-build). put `apksigner` and
`zipalign` from android build-tools on your path. on linux arm64, follow
the [android host tool overrides](android.md#flutter-app). the native
build's ndk must satisfy the swift sdk, and gradle can use a separate
host-native ndk. set `android.aapt2FromMavenOverride` to a compatible aapt2
in the user gradle properties. use a zipalign that runs on the build host
and supports `-P 16`.

`bash scripts/package_android.sh`

the apk uses gradle's debug signature and requires android 9 or later
on arm64.

## linux

install the [linux runtime dependencies](../../linux/README.md) and the
flutter linux build dependencies, including cmake, ninja and gtk 3
development headers. use a system with egl and opengl es 3.1 for launch.

`bash scripts/package_linux.sh`

extract the archive and run `./brighton` from the extracted directory.

## macos

install xcode and rust. set `BRIGHTON_GRAPHICS` to an ANGLE sdk for the
host architecture as described in the [macos runtime guide](../../macos/README.md).

`bash scripts/package_macos.sh`

the dmg contains an ad hoc signed app for local testing. developer id
distribution requires signing and notarization.

## windows

use native developer powershell 7.4 or newer. install the
[windows runtime dependencies](../../windows/README.md) and visual studio
with the desktop development with c++ workload. set `BRIGHTON_GRAPHICS`
and `BRIGHTON_ZLIB` to the native ANGLE and zlib sdks.

`pwsh -File scripts/package_windows.ps1`

extract the entire zip and run `brighton.exe` from the extracted directory.
