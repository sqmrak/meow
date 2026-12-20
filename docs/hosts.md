# hosts

build the command line tool from the meow root.

```bash
cargo build --locked --release
cargo test --locked
```

use a rust toolchain with the standard library for the target. a cross build also needs a linker and sysroot for that target. see [gui](../gui/README.md) for the editor and [brighton](brighton.md) for desktop bundles.

| host | arm64 | x86-64 |
| --- | --- | --- |
| linux | `aarch64-unknown-linux-gnu` | `x86_64-unknown-linux-gnu` |
| macos | `aarch64-apple-darwin` | `x86_64-apple-darwin` |
| windows with llvm-mingw | `aarch64-pc-windows-gnullvm` | `x86_64-pc-windows-gnullvm` |
| android | `aarch64-linux-android` | |

pass the triple with `cargo build --locked --release --target TRIPLE`. when cross-building,
set cargo's linker for that triple. this builds the x86-64 windows target with llvm-mingw.

```bash
export CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER=/path/to/x86_64-w64-mingw32-clang
cargo build --locked --release --target x86_64-pc-windows-gnullvm
```

## linux

for the command line on musl, `cargo build --locked --release` on a musl host makes a static binary. use zig and cargo-zigbuild to cross-build it from another host.

```bash
rustup target add x86_64-unknown-linux-musl
cargo zigbuild --locked --release --target x86_64-unknown-linux-musl
```

the [gui](../gui/README.md#build) links musl dynamically to load the system graphics libraries.

## macos

- the toolchain directory is looked up under `toolchain/darwin/iphone/bin`
- meow writes deb and ipa archives without host tar or gzip

## android

install in termux with `bash install.sh --source`. meow uses unix paths on android.

- meow launches commands by argument vector. steps that call a shell need its path in the termux environment
- the iOS toolchain has to exist in the build environment

## windows

- deb and ipa are packed from a tree kept in memory, the modes come from the package spec and not from the filesystem. tar entries use GNU format and are sorted by name
- a file taken from a `tree` has no mode bits to read, so a mach-o file or a `#!` script is packed as 755 and everything else as 644. set `mode` on the `file` or `tree` entry to override it
- symlinks inside a tree need developer mode or admin rights to exist on windows, a link read back with backslashes is stored with slashes
- `write` applies no mode, there is no execute bit to set
- `sdk-thin` copies the target of a file symlink instead of making a link, a link to a directory is an error
- tools are found without their `.exe` suffix, `Command` adds it
- the cache directory is `%LOCALAPPDATA%\meow` when `MEOW_CACHE` and `XDG_CACHE_HOME` are not set
- the status line needs the console to accept escape sequences. meow turns that mode on, and falls back to plain lines when the console refuses
- host tools that meow calls must be on PATH: `curl`, `tar`, `unzip`, `patch`, `git` (dependencies), `sh` for `sh_check`. Git for Windows brings most of them
- `install` needs `ssh` and `scp`, and `sshpass` for `--password-env`, which has no windows build. use a key

## packaging

run from the repository root after building the CLI and editor.

```bash
scripts/package-release.sh target/release/meow linux-x86_64 v3.0.0-stable
export APPIMAGETOOL=/path/to/appimagetool
scripts/package-appimage.sh target/release/meow cli v3.0.0-stable x86_64
scripts/package-appimage.sh gui/target/release/meow gui v3.0.0-stable x86_64 target/release/meow
```
