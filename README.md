# meow

<p align="center">
  <img src="docs/banner.png" alt="meow desktop with the project navigator, README preview, terminal and a Brighton iOS guest">
</p>

meow is a parallel incremental build tool for ios projects. it compiles and caches objects per
architecture, tracks header and linker inputs, and writes deb and ipa packages. the
[desktop editor](gui/README.md) uses the same planner and can run an ios 6.1.6 guest through
[brighton](docs/brighton.md).

## install

### linux, macos and windows

use bash on linux or macos (x86_64 or arm64), or Git Bash on windows (x86_64).
you need curl, tar and either sha256sum or shasum. linux and macos also need unzip. windows uses the system tar.exe. no account or token is required.

```bash
curl -fsSL https://raw.githubusercontent.com/sqmrak/meow/main/install.sh -o install.sh &&
  bash install.sh
export PATH="$HOME/.local/bin:$PATH"
meow about
```

by default, the script downloads the last successful [build on main](https://github.com/sqmrak/meow/actions/workflows/build.yml)
through [nightly.link](https://nightly.link). it checks both archives against GitHub’s SHA-256 digests before extraction, then verifies the package against `SHA256SUMS` from the same run. rerun the installer to update.
add `$HOME/.local/bin` to your shell profile for new sessions. set `PREFIX` to install
in another directory, for example `PREFIX="$HOME/tools" bash install.sh`.

### linux editor

use the same script to install the editor AppImage. it includes the CLI for packaging
and verification. [brighton](docs/brighton.md) needs its own runtime or checkout.

```bash
bash install.sh --gui
meow-gui
```

if FUSE is unavailable, run `APPIMAGE_EXTRACT_AND_RUN=1 meow-gui`.
see [gui](gui/README.md) for desktop shortcuts and source builds.

### from source and termux

use git, stable rust and a host linker. keep the theos assembler out of PATH.
in termux, run `pkg install git rust clang` first. this path needs no GitHub login.

```bash
git clone https://github.com/sqmrak/meow.git
cd meow
bash install.sh --source
"${PREFIX:-$HOME/.local}/bin/meow" --version
```

to update a clean checkout, run `git pull --ff-only && bash install.sh --source`.

### releases and offline installs

- once a release is published, use `bash install.sh latest` or pass its tag in place of `latest`. `meow update --check` checks published releases.
- for offline installation, put the package and its trusted `SHA256SUMS` in one directory and run `bash install.sh --from ./packages`. add `--gui` before `--from` for the linux editor.

see [hosts](docs/hosts.md) for cross builds, packaging and platform differences.
the ios toolchain and sdks are separate. run `meow doctor` in your project to check them.

## slices

- armv6: ios 2.0 to 4.2.1, needs an sdk up to 5.1
- armv7: ios 3.0 to 10.3.3
- arm64: ios 7.0 and later
- arm64e: ios 12.0 and later

a slice defines a compiler and flags in `meow.toml`. each target selects its slices.
run `meow ios` to list releases by architecture. meow rejects a slice whose `min_ios`
is above its last ios release.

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
