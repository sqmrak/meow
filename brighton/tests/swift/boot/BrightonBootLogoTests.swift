import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonBootLogoTests: XCTestCase {
    private func fixture() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes.replaceSubrange(0..<8, with: Array("iBootIm\0".utf8))
        bytes.replaceSubrange(12..<16, with: Array("sszl".utf8))
        bytes.replaceSubrange(16..<20, with: Array("yerg".utf8))
        bytes[20] = 2
        bytes[22] = 2
        bytes += [0xFF, 200, 0, 255, 255, 100, 127, 60, 0]
        let checksum = Adler32.checksum(of: Array(bytes[12...]))
        for index in 0..<4 { bytes[8 + index] = UInt8(truncatingIfNeeded: checksum >> (index * 8)) }
        return bytes
    }

    func testLiteralImageAndCenteredScreen() throws {
        let image = try BrightonBootLogo.decode(iBootImage: fixture())
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(image.pixels, [200, 0, 255, 255, 100, 127, 60, 0])
        let screen = BrightonBootLogo.screen(image, width: 6, height: 4)
        XCTAssertEqual(screen.count, 24)
        XCTAssertEqual(screen[8], 0xFFC8_C8C8)
        XCTAssertEqual(screen[9], 0xFF00_0000)
        XCTAssertEqual(screen[14], 0xFF32_3232)
        XCTAssertEqual(screen[15], 0xFF3C_3C3C)
        for index in screen.indices where ![8, 14, 15].contains(index) {
            XCTAssertEqual(screen[index], 0xFF00_0000)
        }
    }

    func testChecksumRejectsChangedPayload() {
        var bytes = fixture()
        bytes[65] ^= 1
        XCTAssertThrowsError(try BrightonBootLogo.decode(iBootImage: bytes)) { error in
            guard case BrightonBootLogoError.checksumMismatch = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testTruncatedHeaderAndBitstream() {
        XCTAssertThrowsError(try BrightonBootLogo.decode(iBootImage: []))
        XCTAssertThrowsError(try BrightonBootLogo.decode(iBootImage: Array(fixture().prefix(24))))
        var bytes = fixture()
        bytes.removeLast()
        let checksum = Adler32.checksum(of: Array(bytes[12...]))
        for index in 0..<4 { bytes[8 + index] = UInt8(truncatingIfNeeded: checksum >> (index * 8)) }
        XCTAssertThrowsError(try BrightonBootLogo.decode(iBootImage: bytes))
    }
}
