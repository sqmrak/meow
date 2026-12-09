# linux

build the desktop runtime from the brighton checkout:

```bash
python3 -B -m linux --output build/linux/bin
```

install swift, rust, clang, openssl, zlib, egl, gles, patchelf and readelf. use `--swift` and `--cc` to pick compilers. graphics needs an egl driver with opengl es 3.1.

the output holds `brighton-desktop`, `BrightonIOSPrep`, `BrightonDiskTool` and their swift libraries. the elf runpath points to `$ORIGIN`, so the programs look for libraries beside them. pass the output directory to the meow packager with `--brighton-bin` to build a desktop bundle. [desktop packaging](../docs/hosts/desktop.md)
