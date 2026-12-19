# brighton

brighton runs an armv7 ios 6.1.6 guest beside the meow editor. the right pane holds the ios screen, controls and a loopback ssh terminal. the guest disk stays in the user data directory between runs.

## start

open **Brighton** from the welcome screen or toolbar. from a shell, start it with the editor.

```bash
./meow --brighton
./meow --brighton /path/to/project
```

click **Install iOS 6 with Cydia** to prepare and boot the guest. the guest creates its own keychain on first boot. brighton uses a matching local ipsw when present. otherwise it downloads the ipsw from apple and checks it before preparing the disk. **Stop** flushes the disk. the next start reuses it.

the ssh terminal connects when the guest is ready. it uses the default brighton login on a new disk. use **Reconnect** for an interactive login if the password changed. logs are in the storage directory as `brighton.log` and `brighton-install.log`.

on windows, keep `curl.exe` and the openssh client on PATH. the bundle supplies python for guest preparation. Brighton uses Vulkan through ANGLE; `brighton.log` shows the graphics device in use.

## build from source on linux

meow uses the `brighton/` source directory in its checkout when run from a Cargo build.
from the meow root:

```bash
cargo run --manifest-path gui/Cargo.toml --release --locked -- --brighton
```

meow runs `make desktop` when the Brighton runtime needs building. install Swift, a C
toolchain, EGL and GLES headers and libraries, Python 3, dpkg-deb, curl and OpenSSH.
set `BRIGHTON_SWIFT` or **Settings → Brighton → Swift executable** if `swift` is outside PATH.

**Settings → Brighton → Source** or `MEOW_BRIGHTON_ROOT` selects another checkout.

## storage

**Settings → Brighton → Storage directory** takes an absolute directory. on linux the default is
`$XDG_DATA_HOME/meow/brighton` or `~/.local/share/meow/brighton`. on windows it is
`%LOCALAPPDATA%\meow\brighton`. each storage directory has its own guest.

- `10B500/disk.hfs` holds the guest filesystem. `kernel.macho` and `tree.bin` in the same directory hold the boot inputs.
- disk capacity is 1 to 16 gib and defaults to 16 gib. resizing keeps the previous image as `10B500/disk.previous.hfs`.
- `known_hosts` holds the key used by the loopback ssh client.
- `cydia-packages/` holds downloaded debs for the desktop bundle. source builds can share a cache through `BRIGHTON_CYDIA_CACHE`.

stop the guest before copying the storage directory.

## install packages

use **Install…**, drop ipa or deb files on the window, or select a built package in the inspector and click **Install in Brighton**. `.deb` files chosen together are uploaded and installed in one `dpkg` transaction after checking their dependencies and archives against a private copy of the dpkg database; the panel lists missing dependencies without changing the guest, and the original package files are never edited. each `.ipa` is installed on its own, and a later selection is a separate installation job. a stopped guest can take an ipa through the disk editor. a deb starts the guest if needed and waits for cydia before installing. a running guest uses `brighton_ctl` over loopback ssh.

on iOS 6, a stock Cydia Substrate install is moved from the global `/etc/launchd.conf` injection to the SpringBoard and mediaserverd launch jobs on the next start. sandboxed daemons and apps then stop trying to load `/Library/MobileSubstrate/MobileSubstrate.dylib` from outside their container; the installed package files are unchanged.

on Windows x64, iOS 6 screen recording uses the Windows Media Foundation H.264 encoder through the VideoToolbox bridge. The bridge encodes the current composited display frame, so a repeated capture client's `UIGetScreenImage` request reuses one screen image and skips its redundant 640×960 bitmap draw. Recordings remain in the guest Photos library as MP4 files.

see [brighton mcp](../mcp/README.md) for the ios screen, session log and ssh probes from an agent.

## build a desktop bundle

run the packager from the meow root. it builds the gui and the native runtime from `brighton/` by default. keep the resulting `brighton/` directory next to the executable when extracting the zip.

```bash
python3 gui/packaging/build-desktop.py --output /path/to/output
```

use `--brighton-root` to point to a checkout in a different directory. the packager also reads `MEOW_BRIGHTON_ROOT`.

the native packager selects the host os and cpu. run `python3 gui/packaging/build-desktop.py --help` for target names and toolchain options. the linux runtime build uses `patchelf` to set the search path next to the executable. on macos and windows, pass the target's angle sdk with `--graphics`. on windows also pass zlib with `--zlib` and unpacked embeddable python with `--python-runtime`. the packaging swift option takes `swiftc`.

the prepared sdk directory keeps the swift installers under `downloads/` as
`swift-6.4.3-macos.pkg` and `swift-6.4.3-windows-arm64.exe`. run the installer on its host os.

### macos

install xcode and select its developer directory. use the native swift toolchain from xcode or install the swift.org macos package. set `BRIGHTON_SDK_ROOT` to the directory that holds the prepared angle sdk. choose `angle-macos-arm64` or `angle-macos-x64` for the host.

```bash
python3 gui/packaging/build-desktop.py \
    --cc "$(xcrun --find clang)" --swift "$(xcrun --find swiftc)" \
    --graphics "$BRIGHTON_SDK_ROOT/angle-macos-arm64" \
    --license "$BRIGHTON_SDK_ROOT/angle-macos-arm64/LICENSE"
```

### windows arm64

install swift for arm64, the matching msvc tools and windows sdk. run the build from the arm64 developer powershell with cargo, clang, swiftc and python on PATH. set `$env:BRIGHTON_SDK_ROOT` to the directory holding the prepared sdks.

```powershell
rustup target add aarch64-pc-windows-msvc
py -3 gui/packaging/build-desktop.py --target windows-arm64 `
    --graphics "$env:BRIGHTON_SDK_ROOT/angle-windows-arm64" `
    --zlib "$env:BRIGHTON_SDK_ROOT/zlib-windows-arm64" `
    --python-runtime "$env:BRIGHTON_SDK_ROOT/python-3.14.9-arm64" `
    --license "$env:BRIGHTON_SDK_ROOT/zlib-windows-arm64/LICENSE-zlib" `
    --license "$env:BRIGHTON_SDK_ROOT/angle-windows-arm64/LICENSE"
```

the angle sdk has headers under `include/`. on macos the dylibs live in `lib/`. on windows the import libraries live in `lib/` and the dlls in `bin/`. use a [Vulkan-enabled Windows ANGLE runtime](../brighton/windows/README.md#graphics). the zlib sdk follows the same windows layout and supplies `lib/z.lib`.

sources for the build inputs are [swift for macos](https://www.swift.org/install/macos/), [swift for windows](https://www.swift.org/install/windows/manual/), [angle-libs a96fca8](https://github.com/yorickreum/angle-libs/releases/tag/a96fca8), [zlib](https://zlib.net/) and [python 3.14.9](https://www.python.org/downloads/release/python-3149/).

### cross build

for a cross build, point `--brighton-bin` to the runtime built for the target. it must contain
`brighton-desktop`, `BrightonIOSPrep`, `BrightonDiskTool` and their runtime libraries. set the
target linker in cargo's environment and run the packager with `--target`.

```bash
python3 gui/packaging/build-desktop.py --target linux-x86-64 \
    --brighton-bin /path/to/brighton/bin --output /path/to/output
```

the packager builds the gui with build paths remapped. use `--rust-target` to select the
windows rust toolchain when it differs from the native msvc target. for the windows
gnullvm build, pass the target's `libunwind.dll` with `--gui-library`. add `--gui-binary`
if the gui is already built. the packager checks the architecture and looks for local
build paths before writing the zip.

## setup log

read `brighton.log` in the storage directory after setup stops.

- **Downloading iOS 6.1.6…** runs curl. a dropped connection can retry twice. the download moves into storage after curl succeeds.
- **Installing iOS 6 and Cydia…** checks the firmware and stages the pinned debs. a failed cydia download prints the package filename. size and sha256 are checked before a deb enters the cache.
- **Starting iOS…** launches the runtime with the kernel, tree and guest disk. the ssh terminal connects when the guest answers on loopback.

for an offline ipa install failure, read `brighton-install.log`. to reuse a verified cydia cache,
set `BRIGHTON_CYDIA_CACHE` to its directory before starting meow.
