import XCTest
@testable import BrightonEngine

final class S5L8922XCLCDTests: XCTestCase {
    func testMaskedVblankStaysPendingUntilAcknowledged() {
        var asserted = false
        let display = S5L8922XCLCD { asserted = $0 }
        display.writeRegister(1, at: 0)
        display.frameEnded()
        XCTAssertEqual(display.readRegister(at: 0xC), 1)
        XCTAssertFalse(asserted)
        display.writeRegister(1, at: 8)
        XCTAssertTrue(asserted)
        display.writeRegister(0, at: 0xC)
        XCTAssertTrue(asserted)
        display.writeRegister(1, at: 0xC)
        XCTAssertFalse(asserted)
        XCTAssertEqual(display.readRegister(at: 0xC), 0)
        display.frameEnded()
        XCTAssertTrue(asserted)
    }

    func testStopAndResetBitsLetTheM2DriverFinishPolling() {
        let display = S5L8922XCLCD { _ in }
        for offset: UInt32 in [0, 0x1B10] {
            display.writeRegister(1, at: offset)
            XCTAssertEqual(display.readRegister(at: offset) & 3, 1)
            display.writeRegister(0, at: offset)
            XCTAssertEqual(display.readRegister(at: offset) & 3, 2)
        }
        display.writeRegister(0x100, at: 0)
        XCTAssertEqual(display.readRegister(at: 0) & 0x100, 0)
        display.frameEnded()
        XCTAssertEqual(display.readRegister(at: 0xC), 0)
    }
}
