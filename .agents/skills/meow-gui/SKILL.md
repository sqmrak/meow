---
name: meow-gui
description: open or work on meow-gui, its editor and build panel, or its brighton integration
---

# work in meow-gui

- read `gui/README.md` in the meow checkout. build the gui with `cargo build --manifest-path gui/Cargo.toml --release`. the gui executable is also named `meow`, so use the path under `gui/target` to open a project or pass `--brighton`.
- the gui uses the meow library for plans and builds. trace a wrong plan through the library before changing the interface. inspect the build log and the command-line plan for the same project and target.
- for changes to editor, layout, or build state, run `cargo test --manifest-path gui/Cargo.toml`. the ui tests draw without a display and exercise keyboard events and layout.
- for brighton, start with `gui/src/brighton.rs`. the gui starts `brighton-desktop` from the brighton checkout and receives the loopback ssh port, then rgba frames. use the mcp tools for the live guest. run the firmware boot test only with a disposable brighton data directory.
