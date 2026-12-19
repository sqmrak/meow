import XCTest
@testable import BrightonEngine

final class BrightonMultitouchTests: XCTestCase {
    private func exchange(_ controller: MultitouchN1, _ bytes: [UInt8]) -> [UInt8] {
        controller.chipSelectChanged(true)
        let reply = bytes.map { controller.exchange($0) }
        controller.chipSelectChanged(false)
        return reply
    }

    func testIPadCoordinatesMatchIOS5ActiveGrid() {
        let points: [(Double, Double, Int16, Int16)] = [
            (0, 0, -83, 7284), (1, 1, 4664, -84), (0.5, 0.5, 2290, 3600),
            (290.0 / 768, 960.0 / 1024, 1709, 376), (-1, 2, -83, -84)
        ]
        for (x, y, expectedX, expectedY) in points {
            let controller = MultitouchN1(device: .iPad1)
            _ = exchange(controller, [0x1D, 0x53])
            controller.touch(.began, x: x, y: y, time: 100)
            _ = exchange(controller, MultitouchN1.packet([0xEB, 2, 0]))
            let frame = exchange(controller, [0xEB, 2, 1] + Array(repeating: 0, count: 56))
            func signed(_ offset: Int) -> Int16 { Int16(bitPattern: UInt16(frame[offset]) | UInt16(frame[offset + 1]) << 8) }
            XCTAssertEqual(signed(33), expectedX)
            XCTAssertEqual(signed(35), expectedY)
            XCTAssertEqual(controller.reports[0xD9]?.suffix(8), [0xAD, 0xFF, 0xAC, 0xFF, 0x38, 0x12, 0x74, 0x1C])
        }
        let ipod = MultitouchN1()
        XCTAssertEqual(ipod.reports[0xD9]?.suffix(8), [0, 0, 0, 0, 0x88, 0x13, 0x4C, 0x1D])
    }

    func testOutputEnablePulseResetsTouchFirmware() {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 4096))
        let platform = S5L8930XPlatform(cpu: cpu)
        let gpio = platform.gpio!, controller = platform.touch
        _ = exchange(controller, [0x1D, 0x53])
        gpio.writeRegister(0x202, at: UInt32(MultitouchN1.resetPin * 4))
        gpio.writeRegister(0x200, at: UInt32(MultitouchN1.resetPin * 4))
        XCTAssertEqual(Array(exchange(controller, [0x1A, 0xA1, 0x18, 0xE1]).prefix(4)), [0x4B, 0xC1, 0x4B, 0xC1])
        withExtendedLifetime(cpu) {}
    }

    func testReportQueryReannouncesQueuedFrame() {
        let controller = MultitouchN1()
        var edges: [Bool] = []
        controller.setAttention = { edges.append($0) }
        _ = exchange(controller, [0x1D, 0x53])
        controller.touch(.began, x: 0.5, y: 0.5, time: 100)
        let report = MultitouchN1.packet([0xE3, 0xD3])
        _ = exchange(controller, report)
        XCTAssertEqual(Array(exchange(controller, report).prefix(5)), [0xE3, 0xD3, 0, 5, 0])
        let length = exchange(controller, MultitouchN1.packet([0xEB, 2, 0]))
        XCTAssertEqual(Array(length.prefix(3)), [0xEA, 54, 0])
        let frame = exchange(controller, [0xEB, 2, 1] + Array(repeating: 0, count: 56))
        XCTAssertEqual(frame[5], 0x44)
        XCTAssertEqual(frame[30], 3)
        XCTAssertEqual(edges, [true, false, true, false])
    }

    func testResetDiscardsPartialTransactionAndOldReplyOffset() {
        let controller = MultitouchN1()
        _ = exchange(controller, [0x1D, 0x53])
        controller.chipSelectChanged(true)
        _ = controller.exchange(0x1D)
        _ = controller.exchange(0x53)
        _ = controller.exchange(0)
        controller.reset()
        controller.chipSelectChanged(false)
        XCTAssertEqual(exchange(controller, [0x1A, 0xA1, 0x18, 0xE1]), [0x4B, 0xC1, 0x4B, 0xC1])
    }

    func testDiagnosticsCacheUpdatesAfterFirmwareTouchAndReset() {
        let controller = MultitouchN1()
        XCTAssertTrue(controller.diagnostics.contains("bootloader"))
        _ = exchange(controller, [0x1D, 0x53])
        XCTAssertTrue(controller.diagnostics.contains("firmware"))
        controller.touch(.began, x: 0.5, y: 0.5, time: 100)
        let touching = controller.diagnostics
        XCTAssertTrue(touching.contains("input 1"))
        XCTAssertTrue(touching.contains("queued 1"))
        controller.reset()
        let reset = controller.diagnostics
        XCTAssertNotEqual(reset, touching)
        XCTAssertTrue(reset.contains("bootloader"))
        XCTAssertTrue(reset.contains("reset 1"))
        XCTAssertTrue(reset.contains("queued 0"))
    }
}
