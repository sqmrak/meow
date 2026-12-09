import XCTest
@testable import BrightonEngine

final class BrightonIOSGLFirmwareTests: XCTestCase {
    func testIOS3MappingIsDistinctFromThePixelOffset() throws {
        var raw = [UInt32](repeating: 0, count: 17)
        raw[2] = 0x100000
        raw[3] = 27
        raw[5] = 320
        raw[6] = 480
        raw[7] = 1280
        raw[9] = 0x42475241
        raw[13] = 0x01010004
        raw[15] = 0x200000
        let client = try XCTUnwrap(BrightonIOSGLFirmware.ios3.surfaceClient(raw))
        XCTAssertEqual(client[2], 0x100000)
        XCTAssertEqual(client[11], 0)
        XCTAssertEqual(client[4] + 8, 0x200008)
        XCTAssertEqual(client[6], 27)
        XCTAssertEqual(client[8], 320)
        XCTAssertEqual(client[9], 480)
        XCTAssertEqual(client[10], 1280)
        XCTAssertEqual(client[12], 0x42475241)
        XCTAssertEqual(client[16], 4)
        raw[8] = 4096
        let offset = try XCTUnwrap(BrightonIOSGLFirmware.ios3.surfaceClient(raw))
        XCTAssertEqual(offset[2], 0x100000)
        XCTAssertEqual(offset[11], 4096)
    }

    func testFirmwareLayoutsRejectShortRecordsAndPreserveTheIOS6Order() throws {
        let raw = (0..<17).map(UInt32.init)
        XCTAssertEqual(BrightonIOSGLFirmware.ios6.surfaceClient(raw), raw)
        let client = try XCTUnwrap(BrightonIOSGLFirmware.ios5.surfaceClient(raw))
        XCTAssertEqual(client[2], 2)
        XCTAssertEqual(client[4], 16)
        XCTAssertEqual(client[6], 4)
        XCTAssertEqual(client[8], 6)
        XCTAssertEqual(client[9], 7)
        XCTAssertEqual(client[10], 8)
        XCTAssertEqual(client[11], 9)
        XCTAssertEqual(client[12], 10)
        XCTAssertEqual(client[16], 14)
        for firmware in [BrightonIOSGLFirmware.ios3, .ios5, .ios6] {
            XCTAssertNil(firmware.surfaceClient([]))
            XCTAssertNil(firmware.surfaceClient(Array(raw.prefix(16))))
            XCTAssertNil(firmware.surfaceClient(raw + [17]))
        }
    }
}
