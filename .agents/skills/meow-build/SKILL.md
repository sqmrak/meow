---
name: meow-build
description: build, test, diagnose, or inspect a project that already uses meow.toml
---

# build with meow

- read the project's readme and check git status in that checkout. use its documented target names, or find them with `meow -C "$project" list`.
- run `meow -C "$project" doctor` for toolchain and sdk lookup. use the existing environment overrides when a path is missing. check the meow readme and `docs/toolchain.md` before changing the project.
- use `meow plan target` to see the commands and `meow why target` to explain stale work. the plan runs nothing. keep the incremental state when diagnosing a rebuild.
- run the narrow host test first, then the documented build or package target. `meow test name` selects a configured host test. `meow build app --slice armv7` selects a slice of a compile target. fat outputs, steps, packages, and verify targets span slices.
- inspect the artifact at the path reported by the build. use `meow verify-macho` with the project's slice, deployment, signature, and linkage requirements. inspect deb metadata and contents with `dpkg-deb`, or list and test the ipa with `unzip`. report which checks ran on the host and which still need the guest or a device.
