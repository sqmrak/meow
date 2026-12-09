# guest kernel boot

`KernelBootstrap.prepare` sets up the machine from the prepared mach-o and device tree. the session creates ram and low sram and registers devices on the bus first. [bootstrap](../../engine/boot/KernelBootstrap.swift), [session](../../engine/session/EmulationSession.swift)

## from files to the first instruction

- `BrightonDevice` picks the addresses, display and services for the device tree. `IOSMemoryLayout` places ram, the framebuffer and boot data.
- `MachOLoader` reads kernel segments and the entry point. `KernelcachePatcher` holds patches for the matching guest kernel.
- `DeviceTreePatcher` updates tree properties. `BootArgsBuilder` writes boot arguments and video information.
- the session loads the starting registers and sets hook points. `KernelEntries` holds the addresses the engine needs after control passes to the kernel.

[boot sources](../../engine/boot), [device tree sources](../../engine/firmware/boot)

## early boot failures

if the thread never starts, check the device tree match, loaded segments and boot argument addresses. once the kernel runs, check the stop address and kernel log for a cpu exception or device access. when changing a profile, check both firmware setup and the mmio map. [boot tests](../../tests/swift/boot), [memory](memory.md), [devices](devices.md)
