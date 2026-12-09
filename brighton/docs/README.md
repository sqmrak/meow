# brighton docs

brighton boots the ios kernel, runs armv7 code and models the devices the kernel uses. the desktop runtime and android aar share the same engine through the c abi.

## build and run

- [build, tests and abi](hosts/build.md)
- [desktop, disks and app installs](hosts/desktop.md)
- [guest setup and ios versions](guest/ios.md)
- [android aar](hosts/android.md)
- [linux](../linux/README.md), [macos](../macos/README.md) and [windows](../windows/README.md)

## modules

- [architecture](engine/architecture.md), [session](engine/session.md) and [boot](engine/boot.md) follow startup from the frontend to the kernel.
- [cpu and translation](engine/cpu.md) covers instructions, branches and exceptions.
- [memory and mmu](engine/memory.md) and [devices](engine/devices.md) cover page faults, dma and register accesses.
- [firmware](guest/firmware.md) and [disk](guest/disk.md) cover ipsw preparation, hfs+ and app installs.
- [display, input and audio](graphics/media.md) and [opengl es](graphics/ios-gl.md) follow frames, touch and sound.
- [network](network/network.md) and [guest tools](guest/guest-tools.md) cover packets, wi-fi and ssh.
- [host libraries](engine/host-libraries.md) covers system calls, crypto and link dependencies.
- [diagnostics](development/diagnostics.md) and [tests](development/testing.md) show where to find logs and run checks.

## research

- [research draft](../paper.md)
- [graphics plan](../gpu.md)
- [desktop port plan](../comp.md)
