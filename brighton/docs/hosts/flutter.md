# flutter console

brighton has a standalone flutter app for linux, macos, windows and android. on desktop it starts the native runtime in a child process. on android the screen and input come from the runtime module in the same app. the [meow panel](desktop.md) has its own settings and storage.

## desktop

build the runtime for your host and keep its executable, libraries and setup scripts together. see the [flutter build commands](../../app/flutter/README.md) for the runtime search order and bundle layout.

choose a firmware in **Guest systems** or **Settings → Device profiles**, then press **Start**. the profiles show whether each managed disk has its boot files. the console shows the build in the picker and the guest resolution below it. **Disk ready to start** means the three boot files are present. brighton still checks the device tree when it opens the guest. for a new managed disk, **Start** downloads the pinned ipsw, prepares the disk and boots it. the panel shows the current stage and opens **Logs** if setup or boot fails. when the window is short, the setup details scroll above **Start**.

| firmware | build | guest pixels |
| --- | --- | --- |
| ios 6.1.6 | `10B500` | 640 × 960 |
| ios 5.1.1 | `9B206` | 768 × 1024 |
| iphone os 3.1.1 | `7C145` | 320 × 480 |

use **Settings → Device and disk → Prepared iOS directory** to boot a disk you already have. select the directory containing `kernel.macho`, `tree.bin` and `disk.hfs`. keep `disk.hfs.nor` beside the ios 5 disk if it exists. brighton reads the guest type from `tree.bin`. clear the path to use the managed firmware picker again.

after boot, click and drag in the screen to send touch. wheel and trackpad scroll over the screen send swipes. **Home**, **Sleep** and the available volume buttons are below the guest details. use **Expand guest screen** in the toolbar to give the display the whole window. press Escape or **Return to console** to go back. copy the loopback address in the console or **Settings → Terminal and SSH** to use an ssh client. turn on **Show live performance** in settings to see guest mips and host cpu for the last 20 seconds. 100% cpu is one fully used logical core.

choose **Device only** in the toolbar to hide the console and window controls. drag the bezel to move the window. press Escape or right-click to return.

wait for **Stop** to finish before copying the guest directory. the standalone app uses `brighton/guests/<build>` under the host data directory. on linux that is `${XDG_DATA_HOME:-~/.local/share}`, on macos it is `~/Library/Application Support`, and on windows it is `LOCALAPPDATA` with `APPDATA` as a fallback. set `BRIGHTON_DATA_DIR` to use a different guest root. managed firmware downloads and the cydia cache sit in `firmware/` and `cydia/` under that root.

## android

open **Set up iOS** to choose firmware, capacity and setup options. the console shows the firmware and screen size for the current profile. the setup dialog reports download, verification, extraction and disk preparation separately. once the disk is ready, **Start** opens it. the terminal button appears when the guest publishes its ssh endpoint.

open **Settings → Device profiles** to keep separate disks. stop the guest before creating or switching profiles. open **Apps and files** on the selected, prepared profile for imports. photos and regular files require a stopped guest. ipa and deb actions also become available when the running guest has ssh. see [guest setup](../guest/ios.md) for the firmware and disk options.

the console puts the guest beside the controls in a wide landscape window. the fullscreen view leaves room for the guest display and its controls. use the exit fullscreen button to return to the console. **Logs** is in the overflow menu. use the copy button in the journal to copy the full log on either host. see [android builds](android.md#flutter-app) for sdk requirements and the apk path.

## follow a session

on desktop, [desktop_guest.dart](../../app/flutter/lib/desktop_guest.dart) resolves the runtime, prepares a managed disk and reads the device tree. [desktop_session.dart](../../app/flutter/lib/desktop_session.dart) holds the disk lock while the child runs. stdout starts with the ssh port and frame protocol marker, then carries frame dimensions and raw pixels. stderr carries logs and performance samples. the console sends input on stdin and closes it to stop the guest.

on android, [BrightonActivity.java](../../app/flutter/android/app/src/main/java/dev/brighton/BrightonActivity.java) publishes session status and creates the platform view. [BrightonToolsBridge.java](../../app/flutter/android/app/src/main/java/dev/brighton/BrightonToolsBridge.java) handles settings, setup and imports. [BrightonSession.java](../../android/src/main/java/dev/brighton/BrightonSession.java) owns the guest lifecycle. read [session and c abi](../engine/session.md) for what both hosts share below that boundary.
