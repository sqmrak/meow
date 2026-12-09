import XCTest
@testable import BrightonEngine

final class S5L8922XScalerTests: XCTestCase {
    func testSoftwareResetCompletesAndClearsPreviousState() {
        let scaler = S5L8922XScaler()
        for _ in 0..<2 {
            scaler.writeRegister(0x200, at: 4)
            scaler.writeRegister(1, at: 0xC)
            scaler.writeRegister(0x254, at: 0x220)
            scaler.writeRegister(scaler.readRegister(at: 4) | 2, at: 4)
            XCTAssertEqual(scaler.readRegister(at: 4), 0)
            XCTAssertEqual(scaler.readRegister(at: 0xC), 0)
            XCTAssertEqual(scaler.readRegister(at: 0x220), 0)
        }
    }

    func testIOS3ScalerAliasesOverrideTheGenericPeripheralBacking() throws {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 16))
        let platform = S5L8930XPlatform(cpu: cpu, device: .iPodTouch3)
        let base = S5L8922XScaler.base, alias = base | 0x8000_0000
        let bus = SegmentedMemoryBus(regions: platform.regions + [FlatPhysicalMemory(length: 0x1000, baseAddress: alias)])
        try bus.writeWord32(0x200, at: base + 4)
        XCTAssertEqual(try bus.readWord32(at: alias + 4), 0x200)
        try bus.writeWord32(0x202, at: alias + 4)
        XCTAssertEqual(try bus.readWord32(at: base + 4), 0)
        for device in [BrightonDevice.iPad1, .iPodTouch4] {
            XCTAssertNil(S5L8930XPlatform(cpu: cpu, device: device).m2Scaler)
        }
    }
}
