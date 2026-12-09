import XCTest
@testable import BrightonEngine

final class KernelBootstrapTests: XCTestCase {
    func testIOS3EnablesTheBootWindowBeforeTheDisplayDriverStarts() throws {
        let device = BrightonDevice.iPodTouch3
        let ram = FlatPhysicalMemory(length: device.preferredRAMBytes, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        let cpu = ARMv7CPU(memory: ram)
        let platform = S5L8930XPlatform(cpu: cpu, device: device)
        let bus = SegmentedMemoryBus(regions: [ram] + platform.regions)
        let kernel = makeKernel(vmaddr: device.kernelVirtualBase + 0x1000, payload: Data([0, 0, 0, 0]), entry: device.kernelVirtualBase + 0x1000)
        let tree = le32(1) + le32(0) + Data("name".utf8) + Data(count: 28) + le32(1) + Data(count: 4)
        _ = try KernelBootstrap.prepare(kernel: kernel, deviceTree: tree, on: bus, ramBytes: device.preferredRAMBytes, device: device)
        let base = S5L8922XCLCD.base | 0x8000_0000
        XCTAssertEqual(try bus.readWord32(at: base + 4) & 0x30, 0x10)
        XCTAssertEqual(try bus.readWord32(at: base + 0x24), IOSMemoryLayout.framebufferAddress(ramBytes: device.preferredRAMBytes, device: device))
        XCTAssertEqual(try bus.readWord32(at: base + 0x28), UInt32(device.panelWidth))
        XCTAssertEqual(try bus.readWord32(at: base + 0x30), UInt32(device.panelWidth << 16 | device.panelHeight))
    }

    private func le32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    /// a minimal kernel: one segment at the real link address with a
    /// 4-byte payload, and an LC_UNIXTHREAD entry point
    private func makeKernel(vmaddr: UInt32, payload: Data, entry: UInt32) -> Data {
        let headerSize = 28, segmentSize = 56, threadSize = 8 + 8 + 17 * 4
        var segment = le32(0x1) + le32(UInt32(segmentSize)) + Data(repeating: 0, count: 16)
        segment += le32(vmaddr) + le32(UInt32(payload.count))
        segment += le32(UInt32(headerSize + segmentSize + threadSize)) + le32(UInt32(payload.count))
        segment += le32(7) + le32(7) + le32(0) + le32(0)
        var thread = le32(0x5) + le32(UInt32(threadSize)) + le32(1) + le32(17)
        for _ in 0..<15 { thread += le32(0) }
        thread += le32(entry) + le32(0)
        let header = le32(0xFEED_FACE) + le32(12) + le32(0) + le32(2) + le32(2) + le32(UInt32(segmentSize + threadSize)) + le32(0)
        return header + segment + thread + payload
    }

    private func word(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    /// the kernel lands at its physical address in DRAM (virtual
    /// `0x8000xxxx` -> physical `0x4000xxxx`), starts there with the MMU
    /// off, and gets `boot_args` in r0 with the real A4 bases
    func testLoadsKernelThroughTheLinearMapAndLaysOutBootArgs() throws {
        let ram = FlatPhysicalMemory(length: IOSMemoryLayout.ramSize, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        let bus = SegmentedMemoryBus(regions: [ram])
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0xDE, 0xAD, 0xBE, 0xEF]), entry: 0x8000_1000)

        let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: nil, on: bus)

        XCTAssertEqual(try bus.readWord32(at: 0x4000_1000), 0xEFBE_ADDE)
        XCTAssertEqual(prepared.entryPoint, 0x4000_1000)
        XCTAssertEqual(prepared.initialRegisters[0], prepared.bootArgsAddress)
        XCTAssertEqual(prepared.bootArgsAddress, 0x4000_2000, "the page after the kernel")
        XCTAssertNil(prepared.deviceTreeAddress)

        let bootArgs = try bus.readBytes(BootArgsBuilder.structSize, at: prepared.bootArgsAddress)
        XCTAssertEqual(word(bootArgs, 4), 0x8000_0000, "virtBase")
        XCTAssertEqual(word(bootArgs, 8), 0x4000_0000, "physBase")
        XCTAssertEqual(word(bootArgs, 12), prepared.memorySizeGivenToKernel, "memSize")
        XCTAssertEqual(word(bootArgs, 20), IOSMemoryLayout.framebufferAddress(ramBytes: IOSMemoryLayout.ramSize, device: .iPodTouch4), "video base is physical")

        let topOfKernelData = word(bootArgs, 16)
        XCTAssertEqual(topOfKernelData & 0x3FFF, 0, "goes straight into TTBR0: 16 KB aligned")
        XCTAssertGreaterThanOrEqual(topOfKernelData, prepared.pramAddress + prepared.pramSize)
    }

    /// the framebuffer carve-out at the top of DRAM is never handed to
    /// the kernel as ordinary memory
    func testMemoryGivenToKernelStopsBelowTheFramebuffer() throws {
        let ram = FlatPhysicalMemory(length: IOSMemoryLayout.ramSize, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0, 0, 0, 0]), entry: 0x8000_1000)
        let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: nil, on: SegmentedMemoryBus(regions: [ram]))
        XCTAssertLessThanOrEqual(IOSMemoryLayout.ramPhysicalBase + prepared.memorySizeGivenToKernel, IOSMemoryLayout.framebufferAddress(ramBytes: IOSMemoryLayout.ramSize, device: .iPodTouch4))
        XCTAssertEqual(prepared.memorySizeGivenToKernel & 0xF_FFFF, 0)
    }

    func testLinearMapConversionsRoundTrip() {
        XCTAssertEqual(IOSMemoryLayout.physical(fromKernelVirtual: 0x8000_1000), 0x4000_1000)
        XCTAssertEqual(IOSMemoryLayout.kernelVirtual(fromPhysical: 0x4FFF_F000), 0x8FFF_F000)
        XCTAssertFalse(IOSMemoryLayout.ramPhysicalRange.contains(0x8630_0000), "peripherals, not RAM")
    }

    func testConfiguredRAMMovesFramebufferAndBoundsKernelMemory() throws {
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0, 0, 0, 0]), entry: 0x8000_1000)
        for mib in [256, 512, 768, 1024] {
            let bytes = mib << 20
            let ram = try FlatPhysicalMemory(reserving: bytes, baseAddress: IOSMemoryLayout.ramPhysicalBase)
            let bus = SegmentedMemoryBus(regions: [ram])
            let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: nil, on: bus, ramBytes: bytes)
            let framebuffer = IOSMemoryLayout.framebufferAddress(ramBytes: bytes, device: .iPodTouch4)
            let args = try bus.readBytes(BootArgsBuilder.structSize, at: prepared.bootArgsAddress)
            XCTAssertEqual(word(args, 12), UInt32(bytes - (3 << 20)))
            XCTAssertEqual(word(args, 20), framebuffer)
            XCTAssertLessThanOrEqual(IOSMemoryLayout.ramPhysicalBase + prepared.memorySizeGivenToKernel, framebuffer)
            try bus.writeWord32(0x12345678, at: framebuffer + BrightonDevice.iPodTouch4.framebufferSize - 4)
            XCTAssertThrowsError(try bus.readByte(at: IOSMemoryLayout.ramPhysicalBase + UInt32(bytes)))
        }
    }

    func testRAMConfigurationRejectsInvalidSizesAndOverlappingRAMDisks() throws {
        for bytes in [-1, 0, 128 << 20, 257 << 20, 1280 << 20, Int.max] {
            XCTAssertThrowsError(try IOSMemoryLayout.validateRAMSize(bytes))
        }
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0, 0, 0, 0]), entry: 0x8000_1000)
        let bytes = 256 << 20
        let ram = FlatPhysicalMemory(length: bytes, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        for size in [-1, 0, bytes - (2 << 20), bytes, bytes + 1, Int.max] {
            XCTAssertThrowsError(try KernelBootstrap.prepare(kernel: kernel, deviceTree: nil,
                on: SegmentedMemoryBus(regions: [ram]), ramDiskSize: size, ramBytes: bytes))
        }
    }

    func testConfiguredRAMUpdatesDeviceTreeAndDisplayController() throws {
        func property(_ name: String, _ value: Data) -> Data {
            var header = Data(repeating: 0, count: 32)
            header.replaceSubrange(0..<name.utf8.count, with: name.utf8)
            return header + le32(UInt32(value.count)) + value + Data(repeating: 0, count: (4 - value.count % 4) % 4)
        }
        let tree = le32(1) + le32(1) + property("name", Data([0]))
            + le32(2) + le32(0) + property("name", Data("vram\0".utf8))
            + property("reg", le32(0) + le32(0))
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0, 0, 0, 0]), entry: 0x8000_1000)
        for mib in [256, 512, 768, 1024] {
            let bytes = mib << 20
            let bus = SegmentedMemoryBus(regions: [
                FlatPhysicalMemory(length: bytes, baseAddress: IOSMemoryLayout.ramPhysicalBase),
                FlatPhysicalMemory(length: 0x10000, baseAddress: KernelBootstrap.displayPipe),
                FlatPhysicalMemory(length: 0x1000, baseAddress: KernelBootstrap.clcdSecondaryWindow)
            ])
            let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: tree, on: bus, ramBytes: bytes)
            let stored = try bus.readBytes(prepared.deviceTreeLength, at: XCTUnwrap(prepared.deviceTreeAddress))
            let vram = try XCTUnwrap(DeviceTreeMemoryMap.nodes(in: stored).first { $0.path == "/vram" }?.properties["reg"])
            let address = IOSMemoryLayout.framebufferAddress(ramBytes: bytes, device: .iPodTouch4)
            XCTAssertEqual(word(vram, 0), address)
            XCTAssertEqual(word(vram, 4), BrightonDevice.iPodTouch4.framebufferSize)
            XCTAssertEqual(try bus.readWord32(at: KernelBootstrap.displayPipe + 0x5044), address)
        }
    }

    /// a RAM disk goes in the static region, after the device tree and
    /// pram, 1 MB aligned, below `topOfKernelData`, and switches the
    /// boot-args to root on it
    func testRAMDiskIsPlacedInTheStaticRegion() throws {
        let ram = FlatPhysicalMemory(length: IOSMemoryLayout.ramSize, baseAddress: IOSMemoryLayout.ramPhysicalBase)
        let kernel = makeKernel(vmaddr: 0x8000_1000, payload: Data([0, 0, 0, 0]), entry: 0x8000_1000)
        let size = 0x0300_0000
        let prepared = try KernelBootstrap.prepare(kernel: kernel, deviceTree: nil, on: SegmentedMemoryBus(regions: [ram]), ramDiskSize: size)

        guard let address = prepared.ramDiskAddress else { return XCTFail("no RAM disk address") }
        XCTAssertEqual(address & 0xF_FFFF, 0)
        XCTAssertGreaterThanOrEqual(address, prepared.pramAddress + prepared.pramSize)
        let bootArgs = try ram.readBytes(BootArgsBuilder.structSize, at: prepared.bootArgsAddress)
        XCTAssertGreaterThanOrEqual(word(bootArgs, 16), address + UInt32(size), "topOfKernelData covers the RAM disk")
        let commandLine = String(decoding: bootArgs[56..<312].prefix(while: { $0 != 0 }), as: UTF8.self)
        XCTAssertTrue(commandLine.contains("rd=md0"))
    }
}
