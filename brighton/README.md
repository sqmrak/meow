# brighton

the main guest is ios 6.1.6 (10B500), armv7. open the screen, buttons and ssh terminal in meow.

## start

from the meow root:

```bash
cargo run --manifest-path gui/Cargo.toml --release --locked -- --brighton
```

on linux, meow builds the runtime on first launch. if Swift is outside PATH, set
`BRIGHTON_SWIFT` to the path to `swift`. see [Brighton in Meow](../docs/brighton.md)
for settings and desktop packaging.

choose **Install iOS 6 with Cydia** to prepare a disk from the original ipsw. **Stop** saves the disk for the next run.

## what goes where

- `engine/` and `core/` hold the armv7 cpu, memory, graphics, network and disk preparation.
- `tools/desktop/` runs the desktop guest. `tools/ios-prep/` and `tools/disk-tool/` prepare and edit disks.
- [flutter](app/flutter/README.md) runs the desktop console and the android app.
- [android](docs/hosts/android.md) builds the aar with guest sessions, surfaces, audio, ssh and disk preparation.
- [linux](linux/README.md), [macos](macos/README.md) and [windows](windows/README.md) build the desktop runtime and stage its libraries.
- `ios-tools/` runs inside the guest.
- `tests/` covers the engine, abi and guest tools.

[start with the docs](docs/README.md)
