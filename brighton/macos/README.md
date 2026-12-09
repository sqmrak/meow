# macos

install xcode and rust. use an angle sdk for the host architecture and build from the brighton checkout:

```bash
python3 -B -m macos --output build/macos/bin \
  --cc "$(xcrun --find clang)" --swift "$(xcrun --find swiftc)" \
  --graphics "$BRIGHTON_GRAPHICS"
```

set `BRIGHTON_GRAPHICS` to the sdk with headers in `include/` and `libEGL.dylib` and `libGLESv2.dylib` in `lib/`. the build copies the libraries beside the runtime, sets their dependency paths to `@loader_path` and signs the result ad hoc. [desktop packaging](../docs/hosts/desktop.md)
