# windows

use developer powershell for the host architecture. install native swift, clang, msvc with `dumpbin`, rust, python, angle and zlib. run this from the brighton checkout:

```powershell
py -3 -B -m windows --output build/windows/bin `
    --graphics "$env:BRIGHTON_GRAPHICS" --zlib "$env:BRIGHTON_ZLIB"
```

point those variables at the sdks, with headers in `include/`, import libraries in `lib/` and dlls in `bin/`. the build checks exe dependencies and copies the required libraries. pass `--swift-runtime` if the swift dlls live in a separate directory. [desktop packaging](../docs/hosts/desktop.md)

## x64 performance

on Windows x64 the CPU runs ARM and Thumb instructions in batches in Rust. Swift handles device accesses, faults and instructions outside that fast path. the translated code cache maps 128 MiB (64 MiB if the host reserves less), reuses it in 24 MiB segments, keeps three displaced blocks per hash index, and chains blocks within a page after revalidating their source bytes. the guest clock advances one 24 MHz tick per twelve instructions, with the same ratio for the display, touch, audio and host pacing.

for diagnostics, set these environment variables before starting Meow:

- `BRIGHTON_DESKTOP_PERFORMANCE=1` logs guest MIPS and host CPU usage to `brighton.log`.
- `BRIGHTON_NO_X64_BACKEND=1` keeps the Rust interpreter but disables the dynamic x64 code cache, for comparing it with the Swift interpreter or diagnosing a translated block.
- `BRIGHTON_RUST_LOOP_TRACE=1` logs details of long-running guest loops to `brighton.log`.
- `BRIGHTON_SWIFT_LOOP=1` selects the single-step Swift interpreter.
- `BRIGHTON_INSTRUCTIONS_PER_TICK` accepts 1, 2, 4, 8, 12 or 16. the default is 12 with the x64 translator (one 24 MHz tick per twelve instructions, about 288 MIPS at full speed) and 4 for the interpreter fallback. `BRIGHTON_INSTRUCTIONS_PER_TICK=16` restores the original 384 MIPS ratio for comparisons. lower ratios give iOS less CPU time between interrupts; very low values can stall startup.

the x64 runtime also uses Windows Media Foundation's H.264 encoder for the iOS VideoToolbox software path when recording the guest screen; the bridge encodes the current composited display frame, and repeated screen capture requests reuse one screen image and skip a redundant bitmap draw. that path is Windows x64 only. the ARM64 Windows build has no ARM-on-ARM translator or this video bridge.

## graphics

use **ANGLE with Vulkan** and a Vulkan-capable graphics driver. Brighton selects the Vulkan backend for both the iOS renderer and the display. the default D3D11 backend lacks ES 3.1 and the WGL backend lacks the EGL images and fences needed to share frames. `brighton.log` shows the selected renderer.

for a tested x64 sdk, copy `include/` and `lib/` from [angle-libs a96fca8](https://github.com/yorickreum/angle-libs/releases/tag/a96fca8) into a new directory. its Windows dlls do not include Vulkan support. instead, put `libEGL.dll`, `libGLESv2.dll` and `vulkan-1.dll` from [electron-v37.10.3-win32-x64.zip](https://github.com/electron/electron/releases/tag/v37.10.3) together in the new `bin/`. verify the archive against the release's `SHASUMS256.txt` and include `LICENSES.chromium.html` with `--license` when packaging. ANGLE loads `vulkan-1.dll` at runtime, so it must be staged even though `dumpbin /dependents` does not list it.
