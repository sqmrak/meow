---
name: meow-config
description: write or change meow.toml, model build inputs and outputs, or migrate a theos project to meow
---

# configure meow

- read the existing config and every file it includes. in the meow checkout, read `docs/config.md` and the page for the table in use. paths in included files resolve from the main config's directory.
- keep `default` above the tables. keep compiler and sdk choices in slices and product inputs in targets. use fat outputs to join slices. preserve the project's minimum ios, per-slice flags, install paths, and signing inputs.
- use a built-in table when it models the work. for an external step, use argument vectors in `run`, list prerequisites in `needs`, declare indirect inputs, and name the files the command produces. use a stamp only when the step has no output.
- use `meow migrate "$project"` to preview a theos migration. compare the old and new compile, link, signing, and package inputs before writing the config.
- run `meow list` and `meow plan target` from the intended project. check the command lines and dependency order, then run the relevant host test and build. inspect the resulting slices or package when those inputs changed.
