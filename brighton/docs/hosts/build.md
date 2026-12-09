# build

## linux arm64

install swift, rust, clang, lld, openssl, zlib, egl and gles. disk setup also needs python 3, curl, dpkg-deb and openssh.

```bash
make test
make desktop
make abi-test
```

- `make test` runs the c, rust, python and swift tests. the jit tests need arm64.
- `make desktop` builds `brighton-desktop` and `BrightonIOSPrep` with swiftpm.
- `make abi-test` checks calls into the engine from c.
- `make android` builds the arm64 native runtime in `build/android/arm64-v8a/`.

set `BRIGHTON_SWIFT`, `BRIGHTON_HOST_CC` or `BRIGHTON_JOBS` to pick tools or change the job count. see [desktop packaging](desktop.md) for a bundle with meow.

## android native build

the scripts target arm64-v8a and api 28. install the swift android sdk with its `setup-android-sdk.sh`, then point the build at the ndk and openssl.

```bash
export BRIGHTON_NDK=/path/to/android-ndk
export BRIGHTON_OPENSSL=/path/to/openssl-android28
make android
./scripts/build_jni_android.sh
```

if you need to build openssl, set `BRIGHTON_OPENSSL_SOURCE` and run `scripts/build_openssl_android.sh`. use `BRIGHTON_SWIFT_SDKS` and `BRIGHTON_SWIFT_SDK` to choose the swift sdk directory and name.

## android aar

after building the core and jni, use jdk 17, gradle 8.11.1 and android sdk 35. on linux arm64, pass a compatible aapt2 with `-Pandroid.aapt2FromMavenOverride=/path/to/aapt2`.

```bash
BRIGHTON_JAVA_HOME="$JAVA_HOME" ./scripts/test_android_host.sh
gradle -p android assembleRelease
```

the aar is at `android/build/outputs/aar/brighton-android-release.aar`. it includes the java api, arm64 libraries and `assets/ios-tools.zip`. point `BRIGHTON_CYDIA_CACHE` at an existing verified package cache if you have one. when linking the aar as a file, add `com.github.mwiede:jsch:2.28.7` to the app. gradle resolves it automatically when linking the module. [aar integration](android.md)

## session abi

`core/session/brighton_session.h` takes absolute utf8 paths with explicit lengths. the kernel limit is 64 mib and the device tree limit is 4 mib. one live session owns the translation cache. start once, poll the snapshot, query `brighton_session_display_size`, copy the bgra frame and send touch in guest pixels. stop waits and flushes storage. a failed flush keeps the token for a retry. `persistent = 1` writes to the image, so use a working copy.

`brighton_ios_prepare_with_options` takes the working directory, disk size from 1 to 16 gib, option flags, host zone id, utc offset in seconds and an error buffer.

`brighton_ios_prepare_for_device` also takes a profile index. use 0 for 10B500, 1 for 9B206 and 2 for 7C145. all three profiles accept the six setup options and disks up to 16 gib. unknown profiles and mismatched device trees fail.

## boot test

point the test at a prepared ios 6.1.6 directory with `kernel.macho`, `tree.bin` and `disk.hfs`.

```bash
BRIGHTON_BOOT_IOS=/path/to/10B500 BRIGHTON_BOOT_SECONDS=60 \
  swift test --build-system native --filter BrightonDeviceBootTests.testBootLog
```

the test writes the kernel log and opens a private disk mapping. set `BRIGHTON_BOOT_OUT` to save the last frame.
