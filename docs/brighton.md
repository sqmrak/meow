# brighton

brighton runs an armv7 ios 6.1.6 guest beside the meow editor. the right pane holds the ios screen, controls and a loopback ssh terminal. the guest disk stays in the user data directory between runs.

## start

open **Brighton** from the welcome screen or toolbar. from a shell, start it with the editor.

```bash
./meow --brighton
./meow --brighton /path/to/project
```

click **Install Brighton**. meow downloads the latest stable [brighton release](https://github.com/sqmrak/brighton/releases) for this host and checks the archive against the release's `SHA256SUMS.txt`. only the runtime and guest resources are installed. the flutter interface and download are discarded.

click **Install iOS 6** to prepare and boot the guest. the guest creates its own keychain on first boot. brighton uses a matching local ipsw when present. otherwise it downloads the ipsw from apple and checks it before preparing the disk. **Stop** flushes the disk. the next start reuses it.

choose **Device only** to hide the toolbar and terminal in the Brighton pane. press Escape or right-click inside the pane to bring them back.

the ssh terminal connects when the guest is ready. it uses the default brighton login on a new disk. use **Reconnect** for an interactive login if the password changed. logs are in the storage directory as `brighton.log` and `brighton-install.log`.

## runtime

install python 3.11 or newer, curl and openssh. windows can use the python distribution included by the packager or `python.exe` on PATH. linux needs glibc, EGL and GLES. macos uses hdiutil to mount the verified disk image read-only.

stop the guest and click **Update Brighton** to install the latest stable version. the active version lives under `runtime/` in storage. meow switches versions after verification and keeps the previous version and guest disk. starting an installed runtime needs no github request.

**Settings → Brighton → Runtime or source folder** or `MEOW_BRIGHTON_ROOT` selects a local runtime with `bin/`, `scripts/` and `ios-tools/`. a bundle beside the editor still works. on linux you can also point to a separate brighton source checkout. only that mode runs `make desktop` and uses `BRIGHTON_SWIFT`.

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

use **Install…**, drop ipa or deb files on the window, or select a built package in the inspector and click **Install in Brighton**. packages install one at a time. a stopped guest can take an ipa through the disk editor. a deb starts the guest if needed and waits for cydia before installing. a running guest uses `brighton_ctl` over loopback ssh.

see [brighton mcp](../mcp/README.md) for the ios screen, session log and ssh probes from an agent.

## build a desktop bundle

run the packager from the meow root. the editor builds without brighton, swift or flutter.

```bash
python3 gui/packaging/build-desktop.py --output /path/to/output
```

use `--target` for a different host and `--gui-binary` for an existing editor build. on windows, `--python-runtime` includes an unpacked embeddable python distribution.

## setup log

read `brighton.log` in the storage directory after setup stops.

- **Downloading iOS 6.1.6…** runs curl. a dropped connection can retry twice. the download moves into storage after curl succeeds.
- **Installing iOS 6…** checks the firmware and stages the pinned debs. a failed cydia download prints the package filename. size and sha256 are checked before a deb enters the cache.
- **Starting iOS…** launches the runtime with the kernel, tree and guest disk. the ssh terminal connects when the guest answers on loopback.

for an offline ipa install failure, read `brighton-install.log`. to reuse a verified cydia cache,
set `BRIGHTON_CYDIA_CACHE` to its directory before starting meow.
