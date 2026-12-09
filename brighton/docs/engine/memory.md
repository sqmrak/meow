# memory, mmu and dma

the cpu starts with a virtual address. the mmu checks the cpu mode and permissions, then translates the address. the physical bus routes the access to ram or a device. dma can use its own address tables, such as the display controller's dart. [armv7 mmu](../../engine/cpu/armv7/ARMv7MMU.swift), [memory sources](../../engine/memory), [devices](devices.md)

- `CP15State`, `ARMv7MMU` and `MemoryAccessError` handle mmu state and faults.
- `ARMv7CPU` and `DBTEngine` use the tlb. `core/rust/src/mmu.rs` implements the rust refill path.
- `SegmentedMemoryBus` picks a physical region. `FlatPhysicalMemory` holds bytes and `MMIORegion` forwards accesses to devices.
- `core/host/brighton_host_memory.c` uses the host memory api.
- dart models live in `engine/platform`. `DisplayScanout` is one consumer.

for a page fault, get the virtual address, access type, cpu mode and fault reason. for mmio, start with the physical address and access width. if a dma frame is corrupt, check the controller's buffer address and the physical page it maps to. [mmu tests](../../tests/swift/cpu/ARMv7MMUTests.swift), [memory tests](../../tests/swift/memory), [refill tests](../../tests/swift/dbt/RustTLBRefillTests.swift)
