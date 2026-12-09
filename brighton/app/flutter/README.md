# brighton flutter

the android app shares its theme and translations with the desktop console. the
desktop console runs ios 6.1.6 (10B500), ios 5.1.1 (9B206) and iphone os 3.1.1
(7C145) using the native brighton runtime.

build the runtime for your host first. see the [linux](../../linux/README.md),
[macos](../../macos/README.md), and [windows](../../windows/README.md) commands.
build the flutter app from this directory on the matching host.

| host | run from source | build a release |
| --- | --- | --- |
| linux | `flutter run -d linux` | `flutter build linux` |
| macos | `flutter run -d macos` | `flutter build macos` |
| windows | `flutter run -d windows` | `flutter build windows` |

put the entire desktop runtime output in `runtime` next to the executable
(`Contents/MacOS/runtime` on macos). from a checkout the app can also find
`build/<host>/bin` or `.build/release`. use `BRIGHTON_RUNTIME_DIR` to override it.
the first start needs python 3.11 or later (`py -3` on windows), internet access
and free space for the firmware and disk. `BRIGHTON_PYTHON` can set the interpreter.

choose a firmware in the console and press **Start**. brighton downloads the
pinned apple ipsw, checks its size and sha-256, prepares the disk and starts ios.
each build has its own persistent disk. `BRIGHTON_DATA_DIR` overrides the app's
guest data directory. the default on linux is
`${XDG_DATA_HOME:-~/.local/share}/brighton/guests`.

to use an existing guest, set **Prepared iOS directory** in settings or set
`BRIGHTON_GUEST_DIR`. the directory must contain `kernel.macho`, `tree.bin`
and `disk.hfs`. keep `disk.hfs.nor` with the ios 5 disk if it exists. clear the
path in settings to return to managed disks. pass `--start` to skip the button
and start the selected guest on launch.

to prepare from a local ipsw, use the same scripts from the checkout:

```bash
python3 scripts/prepare_ios.py /path/to/firmware.ipsw /path/to/new-guest \
    --executable /path/to/runtime/BrightonIOSPrep
```

the desktop console exposes the ios screen, mouse input, device buttons,
logs, and the local ssh port. rebuild the runtime to see live mips and cpu
graphs. 100% cpu means one logical core is fully used. stop ios to flush the
disk before sharing the
guest directory with another host application. macos builds run outside the
app sandbox so they can open the selected runtime and guest directories.
