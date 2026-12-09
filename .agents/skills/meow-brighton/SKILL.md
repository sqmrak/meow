---
name: meow-brighton
description: Modify or review Meow itself, the Brighton emulator, or the integration between them. Use for IDE, build engine, desktop backend, Android frontend, and emulator engine changes.
---

# work on meow and brighton

start at the workspace containing `tools/meow` and `ios/Brighton`. read its `AGENTS.md` and the instructions and README for the project you are changing. check git status in each repository you touch. if the Brighton directory has no git metadata, review the changed files directly. use `ios/senko` and `ios/exteria` as style references for comparable code.

## find the owner

- meow cli, planner, scheduler, and packaging live in `tools/meow/src`. the gui is a separate cargo workspace in `gui/` and calls the same meow library for plans and builds. compare the gui and cli on the same manifest, target, slice, and environment before changing the planner
- meow gui state and project switching live in `gui/src/app.rs`, settings and persistence in `settings_view.rs` and `settings.rs`, shared styles in `theme.rs`. keep worker events with their project when switching. keep unsaved buffers and terminal ownership with their project
- the emulator integration lives in `gui/src/brighton.rs`. it launches `brighton-desktop` from the Brighton checkout, reads the loopback SSH port followed by RGBA frames, and closes the child's input to stop the guest. keep launch settings fixed for the life of that guest
- Brighton's desktop wrapper is `ios/Brighton/tools/desktop/main.c`. trace shared behavior through `core/` and `engine/`. Android UI, JNI, and native GPU integration live in `app/`. check the session ABI when behavior crosses these boundaries

## verify the change

- for the meow library or cli, run `cargo test` and `cargo build --release` at the meow root. for the gui, run them in `gui/`. keep the Theos assembler out of the host build PATH. keep `sh` on PATH for the shell fixtures. the release gui is `gui/target/release/meow`
- for gui layout, use the screenless tests under `gui/src/ui_tests.rs` and the screenshot mode documented in `gui/README.md`. check the actual release window for changes to shared styles or panel geometry
- for Brighton, use the narrow Makefile target for the changed subsystem, then the documented host build. `make desktop` rebuilds the executable and firmware preparer used by Meow. rebuild these artifacts after a backend change because Meow only builds them automatically when they are missing. the full `make test` includes arm64 JIT execution. see `ios/Brighton/docs/build.md` for toolchain overrides and Android builds
- for a change that needs an iOS boot, use a fresh disposable storage directory. the ignored gui test `installs_ios_and_reaches_the_guest_terminal` takes it through `MEOW_BRIGHTON_TEST_DATA`. for inspection of an already running guest, follow `mcp/README.md`. use the port from that session and check the log or guest response after boot. keep existing guest disks and reference firmware intact. report host tests, emulator checks, and physical-device checks separately
