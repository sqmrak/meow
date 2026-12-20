# meow

<p align="center">
  <img src="docs/banner.png" alt="meow desktop with the project navigator, README preview, terminal and a Brighton iOS guest">
</p>

meow is a parallel incremental build tool for ios projects. it compiles and caches objects per
architecture, tracks header and linker inputs, and writes deb and ipa packages. the
[desktop editor](gui/README.md) uses the same planner and can run an ios 6.1.6 guest through
[brighton](docs/brighton.md).

## slices

- armv6: ios 2.0 to 4.2.1, needs an sdk up to 5.1
- armv7: ios 3.0 to 10.3.3
- arm64: ios 7.0 and later
- arm64e: ios 12.0 and later

a slice defines a compiler and flags in `meow.toml`. each target selects its slices.
run `meow ios` to list releases by architecture. meow rejects a slice whose `min_ios`
is above its last ios release.

## hosts

- linux
- macos
- android (termux)
- windows

see [docs/hosts.md](docs/hosts.md) for build commands and platform differences.

## build

```bash
git clone https://github.com/sqmrak/meow
cd meow
cargo build --locked --release
cargo test --locked
./target/release/meow --version
```

the graphical shell is a separate crate in [gui/](gui/README.md). it links the meow library and has its own lockfile.

build with a plain PATH. the theos toolchain shadows the host assembler and breaks cargo linking.

## packages

[builds](https://github.com/sqmrak/meow/actions/workflows/build.yml) include the CLI for linux and macos (x86_64 and aarch64), windows (x86_64), linux AppImages for the CLI and editor, and `SHA256SUMS`. the editor image includes the CLI for package and verification steps. brighton needs a separate runtime or checkout.

for a published release with these archives, run `./install.sh` on linux or macos. it checks the archive before installing to `$HOME/.local/bin/meow`. set `PREFIX` to choose another prefix. see [commands](docs/commands.md) for updates.

```bash
scripts/package-release.sh target/release/meow linux-x86_64 v3.0.0-stable
export APPIMAGETOOL=/path/to/appimagetool
scripts/package-appimage.sh target/release/meow cli v3.0.0-stable x86_64
scripts/package-appimage.sh gui/target/release/meow gui v3.0.0-stable x86_64 target/release/meow
```

## use

```bash
meow init                           # meow.toml for the c sources in src/
meow doctor                         # toolchain, sdks and host tools it found
meow plan app-fat                   # commands and what is stale, runs nothing
meow build app-fat -j 8             # build and lipo
meow build app --slice arm64        # one slice of a target
meow build                          # the names of `default` in meow.toml
meow test                           # host tests
meow why app-fat                    # why each stale step is stale
```

meow searches the current directory and its parents for `meow.toml`. use `-C dir` to
change the starting directory or `-f file` to select a manifest. relative paths resolve
from the manifest directory. build records live in `build/.meow`. `clean` removes
planned outputs under `build/` and their records.

use `--slice` with targets that build for individual architectures. request fat outputs,
steps, packages and verification by name.

## toolchain and cache

run `meow doctor` to see the tools and sdks meow found. `meow setup` lists the components
it can install. use the environment overrides in [toolchain](docs/toolchain.md) to select
existing inputs.

`MEOW_CACHE` sets the object cache directory, `MEOW_CACHE_MAX` sets its limit in MiB
(default 4096), and `MEOW_NO_CACHE=1` skips it. see [cache](docs/cache.md) for what makes
a build step stale.

## docs

- [config](docs/config.md): `meow.toml`, variables, include, default
- [brighton](docs/brighton.md): ios guest, package installation and desktop builds
- [hosts](docs/hosts.md): linux, macos, android and windows builds
- [toolchain](docs/toolchain.md): slices, toolchain and sdk lookup, ios versions, armv6
- [targets](docs/targets.md): sources, link kinds, fat outputs, link inputs
- [projects](docs/projects.md): `[project]`, `[package]`, `[product.*]`
- [steps](docs/steps.md): steps, dependencies, written files, host tests, compat checks
- [packages](docs/packages.md): deb, ipa, package checks, versions, install
- [verify](docs/verify.md): strip, signing, release checks on a binary
- [pictures](docs/pictures.md): icons, launch images, glyphs, images
- [cache](docs/cache.md): freshness, the object cache, why, compdb
- [setup](docs/setup.md): `meow setup`, installs the toolchain, headers, sdks, rust, go and swift
- [sdk](docs/sdk.md): `meow sdk`, ios sdks 2.0 to 16.5 from a pinned manifest
- [swift](docs/swift.md): `.swift` sources, ios 12.2 and later
- [go](docs/go.md): go packages as c archives, arm64 and armv7
- [rust](docs/rust.md): cargo crates linked into products
- [new](docs/new.md): `meow new`, project templates
- [migrate](docs/migrate.md): `meow migrate`, a meow.toml from theos or an xcode ios app
- [plist](docs/plist.md): `meow plist`, xml, binary and json
- [logos](docs/logos.md): `meow logos`, the logos preprocessor and logify
- [commands](docs/commands.md): every command and option

## license

meow is under the GNU GPL version 3 with one additional term: a project that is built with meow names meow, its author and its repository in its readme. one line is enough:

```
built with meow by sqmrak, https://github.com/sqmrak/meow
```

the full text and the exact rules are in [LICENSE](LICENSE).
