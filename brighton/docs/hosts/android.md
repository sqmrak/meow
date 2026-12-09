# android aar

`android` builds an aar with the `dev.brighton` java api, arm64 libraries and guest resources. gradle uses `compileSdk 35` and `minSdk 28`. the app that links the aar owns the screen and controls. [gradle](../../android/build.gradle), [build](build.md#android-aar)

## connect a session

1. get `BrightonSession.get(context)` and call `attach` on the main thread. watch `Status` for preparation, running and stopped states. call `detach` when the screen closes.
2. call `requestStart` for the current disk or `requestPreparation` to prepare a guest. call these while the app is in the foreground so android can start the foreground service.
3. pass the surface to `surface` when it is ready. pass the same object to `clearSurface` when it goes away. the app owns the surface.
4. `stop` saves the disk asynchronously. wait for `hasSession == false` and `busy == false` before replacing it.

[session](../../android/src/main/java/dev/brighton/BrightonSession.java), [service](../../android/src/main/java/dev/brighton/BrightonService.java)

## what goes where

java calls `BrightonNative` and jni forwards the call to the engine. `BrightonAudio` and `BrightonAudioPacer` handle sound. `BrightonRotation` and `BrightonMotion` send rotation and motion. `BrightonTerminalSession` runs the ssh terminal and `BrightonHotInstall` installs packages inside running ios. the java tests cover wi-fi, terminal output, audio pacing, install names and setup options. [java sources](../../android/src/main/java/dev/brighton), [jni](../../app/native/android/brighton_jni.c), [tests](../../tests/java/dev/brighton)

## flutter app

`app/flutter` links the android runtime module directly. use flutter 3.35.7,
jdk 17 and android sdk 35. build the native runtime and jni first with the
[android build steps](build.md#android-native-build).

the interface uses the android language. english, russian and simplified chinese are available. on android 13 and later, change it in the system app language settings for Brighton.

open device profiles in settings. stop ios to create, rename or switch profiles. each profile has its own disk and firmware. the default profile keeps the current disk and its backup.

```bash
cd app/flutter
flutter pub get
flutter analyze
flutter test
flutter build apk --debug --target-platform android-arm64
```

on linux arm64, use a host-native cmake and ndk. set `cmake.dir` and `ndk.dir`
in `app/flutter/android/local.properties`, then set `brightonNdkVersion` to the
ndk's `Pkg.Revision` in the user's gradle properties. use the
[aapt2 override](build.md#android-aar) with an aapt2 that can read sdk 35.

the debug apk is written to
`app/flutter/build/app/outputs/flutter-apk/app-debug.apk` from the checkout root.
