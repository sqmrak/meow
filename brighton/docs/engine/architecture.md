# brighton architecture

## how the guest starts

1. firmware setup reads the selected components and writes `kernel.macho`, `tree.bin` and `disk.hfs` before the guest starts. [firmware setup](../guest/firmware.md)
2. the frontend passes those paths to `brighton_session_create`. the engine picks a guest profile from the device tree, allocates memory, attaches the disk and sets up the kernel registers. [session](session.md), [boot](boot.md)
3. `brighton_session_start` starts the emulation thread. the cpu runs guest code while the platform advances timers, raises interrupts and handles device accesses. [cpu](cpu.md), [devices](devices.md)
4. the frontend reads frames, audio and logs through the abi and sends input back. on stop, the engine waits for the thread and tries to flush disk and nor. [display and input](../graphics/media.md), [disk](../guest/disk.md)

## what goes where

- [engine](../../engine) holds the swift session, boot loader, cpu, devices, firmware preparation and hfs+ code.
- [core](../../core) holds the c abi, host adapters, lwip network, jit support and rust hot paths.
- [app/native](../../app/native) runs guest gl calls through egl. its `android` subdirectory handles jni and rendering to a surface.
- [android](../../android) builds the aar and handles guest lifecycle, audio, surface and ssh.
- [tools](../../tools) holds the desktop runtime and disk tools.
- [ios-tools](../../ios-tools) holds the programs that run inside ios.

swiftpm defines `BrightonEngine`, the shared library `BrightonCore`, and the tools `BrightonIOSPrep` and `BrightonDiskTool`. the makefile ties together the rust and swift builds and the tests. [package.swift](../../Package.swift), [makefile](../../Makefile)
