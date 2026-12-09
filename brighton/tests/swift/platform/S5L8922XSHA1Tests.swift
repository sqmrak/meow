import XCTest
import BrightonCrypto
@testable import BrightonEngine

final class S5L8922XSHA1Tests: XCTestCase {
    private func padded(_ bytes: [UInt8]) -> [UInt8] {
        var block = bytes + [0x80]
        while block.count % 64 != 56 { block.append(0) }
        let length = UInt64(bytes.count * 8)
        block += (0..<8).map { UInt8(truncatingIfNeeded: length >> ((7 - $0) * 8)) }
        return block
    }

    private func digest(_ device: S5L8922XSHA1) -> [UInt8] {
        (0..<5).flatMap { index -> [UInt8] in
            let word = device.readRegister(at: 0x20 + UInt32(index * 4))
            return (0..<4).map { UInt8(truncatingIfNeeded: word >> ((3 - $0) * 8)) }
        }
    }

    func testFIFOHashesPaddedBlocksAndRestoresIntermediateState() throws {
        for count in [0, 3, 55, 56, 64, 1000] {
            let input = (0..<count).map { UInt8(truncatingIfNeeded: $0) }
            let bytes = padded(input), device = S5L8922XSHA1()
            device.writeRegister(1, at: 4)
            for byte in bytes.prefix(64) { device.dmaPush(byte) }
            let resumed = S5L8922XSHA1()
            for offset: UInt32 in stride(from: 0x20, to: 0x34, by: 4) {
                resumed.writeRegister(device.readRegister(at: offset), at: offset)
            }
            for byte in bytes.dropFirst(64) { resumed.dmaPush(byte) }
            XCTAssertEqual(digest(resumed), try BrightonHash.sha1(input), "length \(count)")
            XCTAssertEqual(resumed.dmaSpace, 64)
            XCTAssertEqual(resumed.dmaAvailable, 0)
        }
    }

    func testResetDropsPartialBlockAndCompressionRejectsInvalidBounds() throws {
        let device = S5L8922XSHA1()
        device.dmaPush(1)
        XCTAssertEqual(device.dmaSpace, 63)
        device.writeRegister(1, at: 4)
        for byte in padded([]) { device.dmaPush(byte) }
        XCTAssertEqual(digest(device), try BrightonHash.sha1([]))
        var state = [UInt32](repeating: 0, count: 5), block = [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(brighton_sha1_block(&state, 4, &block, 64), -1)
        XCTAssertEqual(brighton_sha1_block(&state, 5, &block, 63), -1)
        XCTAssertEqual(brighton_sha1_block(nil, 5, &block, 64), -1)
        XCTAssertEqual(state, [UInt32](repeating: 0, count: 5))
    }
}
