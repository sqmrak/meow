import XCTest
@testable import BrightonEngine

final class S5L8922XGPIOTests: XCTestCase {
    func testButtonUsesPerPinMaskAndWriteOneToClearStatusAt800() {
        var asserted = false
        let gpio = S5L8930XGPIO(inputPins: [182], s5l8922: true) { asserted = $0 }
        let pin: UInt32 = 182 * 4, mask: UInt32 = 1 << 22
        gpio.writeRegister(0x21C, at: pin)
        gpio.setInputLevel(false, pin: 182)
        XCTAssertEqual(gpio.readRegister(at: 0x814), 0)
        XCTAssertFalse(asserted)
        gpio.writeRegister(0x20C, at: pin)
        gpio.setInputLevel(true, pin: 182)
        XCTAssertTrue(asserted)
        XCTAssertEqual(gpio.readRegister(at: 0x814), mask)
        gpio.writeRegister(0, at: 0x814)
        XCTAssertTrue(asserted)
        gpio.writeRegister(mask, at: 0x814)
        XCTAssertFalse(asserted)
        gpio.setInputLevel(false, pin: 182)
        XCTAssertTrue(asserted)
        gpio.writeRegister(0x21C, at: pin)
        XCTAssertFalse(asserted)
    }

    func testSeventhBankReassertsActiveLevelUntilAcknowledgedAfterRelease() {
        var asserted = false
        let gpio = S5L8930XGPIO(inputPins: [223], s5l8922: true) { asserted = $0 }
        let mask: UInt32 = 1 << 31
        gpio.writeRegister(0x206, at: 223 * 4)
        gpio.setInputLevel(false, pin: 223)
        XCTAssertEqual(gpio.readRegister(at: 0x818), mask)
        XCTAssertTrue(asserted)
        gpio.writeRegister(mask, at: 0x818)
        XCTAssertTrue(asserted)
        gpio.setInputLevel(true, pin: 223)
        gpio.writeRegister(mask, at: 0x818)
        XCTAssertFalse(asserted)
        XCTAssertEqual(gpio.readRegister(at: 0x814), 0)
    }

    func testPlatformRoutesHomeThroughBothGPIOAliases() throws {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 0x1000))
        let platform = S5L8930XPlatform(cpu: cpu, device: .iPodTouch3)
        let bus = SegmentedMemoryBus(regions: platform.regions)
        try bus.writeWord32(0x20C, at: 0x8300_02D8)
        platform.handle(.homeButton(pressed: true))
        XCTAssertEqual(try bus.readWord32(at: 0x0300_0814), 1 << 22)
        XCTAssertEqual(try bus.readWord32(at: 0x8300_02D8) & 1, 0)
        try bus.writeWord32(1 << 22, at: 0x8300_0814)
        XCTAssertEqual(try bus.readWord32(at: 0x0300_0814), 0)
        try bus.writeWord32(0x210, at: 0x8300_05BC)
        XCTAssertEqual(try bus.readWord32(at: 0x0300_05BC), 0x210)
    }
}
