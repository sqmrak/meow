import XCTest
@testable import BrightonEngine

final class S5L8922XDARTTests: XCTestCase {
    func testDisplayPagesUseTheH2PSegmentSelectorAndDRAMOffsets() throws {
        let dart = S5L8922XDART()
        let ram = FlatPhysicalMemory(length: 0x10000, baseAddress: 0x4000_0000)
        XCTAssertEqual(dart.translateDisplay(0x4000_1234, memory: ram), 0x4000_1234)
        XCTAssertNil(dart.translateDisplay(0x3C00_1234, memory: ram))
        dart.writeRegister(0x0000_1001, at: 8)
        dart.writeRegister(0x0000_2101, at: 8)
        try ram.writeWord32(0x0000_8001, at: 0x4000_1004)
        try ram.writeWord32(0x0000_A001, at: 0x4000_2004)
        XCTAssertEqual(dart.translateDisplay(0x3C00_1234, memory: ram), 0x4000_8234)
        XCTAssertEqual(dart.translateDisplay(0x3C40_1ABC, memory: ram), 0x4000_AABC)
        XCTAssertNil(dart.translateDisplay(0x3C00_2000, memory: ram))
        XCTAssertNil(dart.translateDisplay(0x3C80_1000, memory: ram))
        dart.writeRegister(0, at: 8)
        XCTAssertNil(dart.translateDisplay(0x3C00_1234, memory: ram))
        XCTAssertEqual(dart.translateDisplay(0x3C40_1ABC, memory: ram), 0x4000_AABC)
        dart.writeRegister(0x000F_FF01, at: 8)
        XCTAssertNil(dart.translateDisplay(0x3FFF_FFFF, memory: ram))
    }

    func testOnlyTheIPod3MapsBothH2PControllersAndTheirAliases() throws {
        for device in BrightonDevice.all {
            let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 0x1000))
            let platform = S5L8930XPlatform(cpu: cpu, device: device)
            XCTAssertEqual(platform.h2pDART != nil, device == .iPodTouch3)
            XCTAssertEqual(platform.h2pDART1 != nil, device == .iPodTouch3)
            guard device == .iPodTouch3 else { continue }
            let bus = SegmentedMemoryBus(regions: platform.regions)
            try bus.writeWord32(0x0000_1001, at: 0x3FE0_0008)
            XCTAssertEqual(try bus.readWord32(at: 0xBFE0_0008), 0x0000_1001)
            try bus.writeWord32(0x0000_2001, at: 0xBFF0_0008)
            XCTAssertEqual(try bus.readWord32(at: 0x3FF0_0008), 0x0000_2001)
            XCTAssertEqual(try bus.readWord32(at: 0x3FE0_0008), 0x0000_1001)
        }
    }
}
