import XCTest
@testable import BrightonEngine

final class DisplayScanoutTests: XCTestCase {
    private var ram: FlatPhysicalMemory!
    private var pipe: FlatPhysicalMemory!
    private var bus: SegmentedMemoryBus!
    private var dart: S5L8930XDART!
    private var scanout: DisplayScanout!

    override func setUp() {
        ram = FlatPhysicalMemory(length: 0x20000, baseAddress: 0x4000_0000)
        pipe = FlatPhysicalMemory(length: 0x7000, baseAddress: DisplayScanout.pipeBase)
        bus = SegmentedMemoryBus(regions: [ram, pipe])
        dart = S5L8930XDART()
        let boot = IOSFramebuffer(memory: ram, baseAddress: 0x4001_0000, pixelWidth: 4, pixelHeight: 2)
        scanout = DisplayScanout(memory: bus, dart: dart, bootFramebuffer: boot)
    }

    func testBootScreenTracksPhysicalAndMappedSurfaces() throws {
        XCTAssertTrue(scanout.showsBootScreen)
        let layer = DisplayScanout.pipeBase + DisplayScanout.layerOffsets[0]
        try bus.writeWord32(1, at: layer)
        try bus.writeWord32(4 << 16 | 2, at: layer + 0x20)
        try bus.writeWord32(0x4001_0000, at: layer + 4)
        XCTAssertTrue(scanout.showsBootScreen)
        dart.writeRegister(0x4000_1001, at: 0x08)
        dart.writeRegister(5, at: 0x00)
        try ram.writeWord32(0x4001_0001, at: 0x4000_1004)
        try bus.writeWord32(0x1000, at: layer + 4)
        XCTAssertTrue(scanout.showsBootScreen)
        try ram.writeWord32(0x4000_8001, at: 0x4000_1004)
        XCTAssertFalse(scanout.showsBootScreen)
    }

    func testBootConsoleEndsWhenIOSReusesBootMemory() throws {
        XCTAssertTrue(scanout.showsBootScreen)
        try ram.writeWord32(0xFF12_3456, at: 0x4001_0000)
        XCTAssertFalse(scanout.showsBootScreen)
        try ram.writeWord32(0, at: 0x4001_0000)
        XCTAssertFalse(scanout.showsBootScreen)
    }

    func testGLPresentationEndsBootConsoleWithoutChangingBootMemory() throws {
        XCTAssertTrue(scanout.showsBootScreen)
        scanout.iosFramePresented()
        XCTAssertFalse(scanout.showsBootScreen)
        XCTAssertEqual(frame(), Array(repeating: 0, count: 8))
        XCTAssertFalse(scanout.showsBootScreen)
    }

    func testBootConsoleDoesNotReturnAfterLayerIsDisabled() throws {
        let layer = DisplayScanout.pipeBase + DisplayScanout.layerOffsets[0]
        try bus.writeWord32(1, at: layer)
        try bus.writeWord32(4 << 16 | 2, at: layer + 0x20)
        try bus.writeWord32(0x4000_8000, at: layer + 4)
        XCTAssertFalse(scanout.showsBootScreen)
        try bus.writeWord32(0, at: layer)
        XCTAssertFalse(scanout.showsBootScreen)
    }

    func testFullLayerClearsMissingPagesAndOverflowingRows() throws {
        let layer = DisplayScanout.pipeBase + DisplayScanout.layerOffsets[0]
        try bus.writeWord32(1, at: layer)
        try bus.writeWord32(4 << 16 | 2, at: layer + 0x20)
        try bus.writeWord32(0xFFFF_F000, at: layer + 4)
        try bus.writeWord32(0x1000, at: layer + 8)
        XCTAssertEqual(frame(), Array(repeating: 0xFF00_0000, count: 8))
    }

    private func frame() -> [UInt32] {
        var pixels = [UInt32](repeating: 0, count: 8)
        pixels.withUnsafeMutableBytes { scanout.copyCurrentFrame(into: $0) }
        return pixels
    }

    func testFallsBackToTheBootFramebufferUntilALayerIsEnabled() throws {
        try ram.writeWord32(0xFF12_3456, at: 0x4001_0000)
        XCTAssertEqual(frame()[0], 0xFF12_3456)
    }

    func testM2ReadsPhysicalRGB565WithPixelStrideAndPanelPower() throws {
        let controller = FlatPhysicalMemory(length: 0x3000, baseAddress: 0x8540_0000)
        bus = SegmentedMemoryBus(regions: [ram, controller])
        let boot = IOSFramebuffer(memory: ram, baseAddress: 0x4001_0000, pixelWidth: 4, pixelHeight: 2)
        scanout = DisplayScanout(memory: bus, dart: dart, bootFramebuffer: boot, device: .iPodTouch3)
        try controller.writeWord32(1, at: 0x8540_0000)
        try controller.writeWord32(1 << 4, at: 0x8540_0004)
        try controller.writeWord32(0x200400, at: 0x8540_0020)
        try controller.writeWord32(0x4000_8000, at: 0x8540_0024)
        try controller.writeWord32(3, at: 0x8540_0028)
        try controller.writeWord32(2 << 16 | 2, at: 0x8540_0030)
        try ram.writeBytes(Data([0, 0xF8, 0xE0, 7, 0xAA, 0xAA, 0x1F, 0, 0xFF, 0xFF]), at: 0x4000_8000)
        XCTAssertEqual(frame(), [0xFFFF_0000, 0xFF00_FF00, 0xFF00_0000, 0xFF00_0000,
                                 0xFF00_00FF, 0xFFFF_FFFF, 0xFF00_0000, 0xFF00_0000])
        try controller.writeWord32(UInt32.max, at: 0x8540_0028)
        XCTAssertEqual(Array(frame()[4..<8]), Array(repeating: 0xFF00_0000, count: 4))
        try controller.writeWord32(0, at: 0x8540_0000)
        XCTAssertFalse(scanout.isLit)
        XCTAssertEqual(frame(), Array(repeating: 0xFF00_0000, count: 8))
    }

    func testM2FetchesBothWindowsThroughH2PAndKeepsTheBootConsoleHiddenAfterWake() throws {
        let controller = FlatPhysicalMemory(length: 0x3000, baseAddress: 0x8540_0000)
        bus = SegmentedMemoryBus(regions: [ram, controller])
        let h2p = S5L8922XDART()
        let boot = IOSFramebuffer(memory: ram, baseAddress: 0x4001_0000, pixelWidth: 4, pixelHeight: 2)
        scanout = DisplayScanout(memory: bus, dart: dart, bootFramebuffer: boot, device: .iPodTouch3, h2pDART: h2p)
        h2p.writeRegister(0x1001, at: 8)
        try ram.writeWord32(0x4001, at: 0x4000_1004)
        try ram.writeWord32(0x9001, at: 0x4000_1008)
        try ram.writeWord32(0xA001, at: 0x4000_100C)
        try ram.writeWord32(0x0011_2233, at: 0x4000_4FFC)
        try ram.writeWord32(0x0044_5566, at: 0x4000_9000)
        try ram.writeWord32(0x807F_0000, at: 0x4000_A000)
        try controller.writeWord32(1, at: 0x8540_0000)
        try controller.writeWord32(0x30, at: 0x8540_0004)
        for (base, address, width) in [(UInt32(0x8540_0020), UInt32(0x3C00_1FFC), UInt32(2)),
                                      (UInt32(0x8540_0040), UInt32(0x3C00_3000), UInt32(1))] {
            try controller.writeWord32(0x200700, at: base)
            try controller.writeWord32(address, at: base + 4)
            try controller.writeWord32(width, at: base + 8)
            try controller.writeWord32(width << 16 | 1, at: base + 0x10)
        }
        XCTAssertEqual(scanout.activeLayers.count, 2)
        XCTAssertFalse(scanout.showsBootScreen)
        XCTAssertEqual(Array(frame().prefix(2)), [0xFF87_1019, 0xFF44_5566])
        try controller.writeWord32(0x10, at: 0x8540_0004)
        let visible = frame()
        XCTAssertEqual(Array(visible.prefix(2)), [0xFF11_2233, 0xFF44_5566])
        try controller.writeWord32(0, at: 0x8540_0000)
        XCTAssertFalse(scanout.isLit)
        XCTAssertEqual(frame(), Array(repeating: 0xFF00_0000, count: 8))
        try controller.writeWord32(1, at: 0x8540_0000)
        XCTAssertTrue(scanout.isLit)
        XCTAssertFalse(scanout.showsBootScreen)
        XCTAssertEqual(frame(), visible)
        try ram.writeWord32(0, at: 0x4000_1008)
        XCTAssertEqual(Array(frame().prefix(2)), [0xFF11_2233, 0xFF00_0000])
    }

    /// a 2x2 BGRA layer at device address 0x1FF8, straddling two device
    /// pages that the DART maps to physical pages far apart: each row
    /// must be fetched page by page
    func testFetchesLayerRowsThroughTheDART() throws {
        dart.writeRegister(0x4000_1001, at: 0x08)
        dart.writeRegister(5, at: 0x00)
        try ram.writeWord32(0x4000_4001, at: 0x4000_1000 + 1 * 4)
        try ram.writeWord32(0x4000_9001, at: 0x4000_1000 + 2 * 4)
        // Row 0: 0x1FF8 (page 1, end) and 0x1FFC; row 1 at stride 0x40:
        // 0x2038 and 0x203C, on page 2
        try ram.writeWord32(0x0011_1111, at: 0x4000_4FF8)
        try ram.writeWord32(0x0022_2222, at: 0x4000_4FFC)
        try ram.writeWord32(0x0033_3333, at: 0x4000_9038)
        try ram.writeWord32(0x0044_4444, at: 0x4000_903C)
        let layer = DisplayScanout.pipeBase + DisplayScanout.layerOffsets[0]
        try bus.writeWord32(1, at: layer)
        try bus.writeWord32(0x1FF8, at: layer + 4)
        try bus.writeWord32(0x40 | 2, at: layer + 8)
        try bus.writeWord32(2 << 16 | 2, at: layer + 0x20)

        XCTAssertEqual(frame(), [0xFF11_1111, 0xFF22_2222, 0xFF00_0000, 0xFF00_0000,
                                 0xFF33_3333, 0xFF44_4444, 0xFF00_0000, 0xFF00_0000])
    }
}
