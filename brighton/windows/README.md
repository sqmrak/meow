# windows

use developer powershell for the host architecture. install native swift, clang, msvc with `dumpbin`, rust, python, angle and zlib. run this from the brighton checkout:

```powershell
py -3 -B -m windows --output build/windows/bin `
    --graphics "$env:BRIGHTON_GRAPHICS" --zlib "$env:BRIGHTON_ZLIB"
```

point those variables at the sdks, with headers in `include/`, import libraries in `lib/` and dlls in `bin/`. the build checks exe dependencies and copies the required libraries. pass `--swift-runtime` if the swift dlls live in a separate directory. [desktop packaging](../docs/hosts/desktop.md)
