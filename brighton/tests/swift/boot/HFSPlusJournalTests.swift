import Foundation
import XCTest
@testable import BrightonEngine

final class HFSPlusJournalTests: XCTestCase {
    private struct Bytes: VolumeByteSource {
        var bytes: [UInt8]
        func readBytes(_ count: Int, at offset: UInt64) throws -> [UInt8] {
            guard count >= 0, offset <= UInt64(bytes.count), UInt64(count) <= UInt64(bytes.count) - offset else {
                throw HFSPlusError.corrupt("fixture read")
            }
            return Array(bytes[Int(offset)..<Int(offset) + count])
        }
    }

    private func fixture(little: Bool = true, wrapped: Bool = false, repeated: Bool = false) -> Bytes {
        var bytes = [UInt8](repeating: 0, count: 65536)
        bytes.putBE16(0x482B, at: 1024)
        bytes.putBE32(HFSPlusVolumeHeader.journaledAttribute, at: 1028)
        bytes.putBE32(3, at: 1036)
        bytes.putBE32(512, at: 1064)
        bytes.putBE32(128, at: 1068)
        bytes.putBE32(1, at: 1536)
        bytes.putBE64(4096, at: 1572)
        bytes.putBE64(8192, at: 1580)
        func put(_ value: UInt64, _ offset: Int, _ length: Int) {
            for index in 0..<length {
                bytes[offset + (little ? index : length - index - 1)] = UInt8(truncatingIfNeeded: value >> (index * 8))
            }
        }
        let start = wrapped ? 7680 : 512
        let end = wrapped ? 1024 : repeated ? 2560 : 1536
        put(0x4A4E4C78, 4096, 4)
        put(0x12345678, 4100, 4)
        put(UInt64(start), 4104, 8)
        put(UInt64(end), 4112, 8)
        put(8192, 4120, 8)
        put(512, 4128, 4)
        put(512, 4136, 4)
        put(UInt64(HFSPlusJournal.checksum(Array(bytes[4096..<4140]))), 4132, 4)
        for index in 0..<(repeated ? 2 : 1) {
            let list = 4096 + start + index * 1024
            let payload = wrapped ? 4608 : list + 512
            let value = UInt8(0x41 + index)
            bytes.replaceSubrange(payload..<payload + 512, with: repeatElement(value, count: 512))
            put(31, list, 2)
            put(2, list + 2, 2)
            put(1024, list + 4, 4)
            put(3, list + 12, 4)
            put(UInt64(index + 1), list + 28, 4)
            put(40, list + 32, 8)
            put(512, list + 40, 4)
            put(UInt64(HFSPlusJournal.checksum(Array(bytes[payload..<payload + 512]))), list + 44, 4)
            put(UInt64(HFSPlusJournal.checksum(Array(bytes[list..<list + 32]))), list + 8, 4)
        }
        return Bytes(bytes: bytes)
    }

    func testCommittedBlocksOverlayTheOriginalWithoutChangingIt() throws {
        for little in [true, false] {
            for wrapped in [true, false] {
                let original = fixture(little: little, wrapped: wrapped)
                let recovered = try HFSPlusJournal.recovered(original)
                XCTAssertEqual(try recovered.readBytes(512, at: 40 * 512), [UInt8](repeating: 0x41, count: 512))
                XCTAssertEqual(try recovered.readBytes(4, at: 40 * 512 - 2), [0, 0, 0x41, 0x41])
                XCTAssertEqual(try recovered.readBytes(4, at: 41 * 512 - 2), [0x41, 0x41, 0, 0])
                XCTAssertEqual(try original.readBytes(512, at: 40 * 512), [UInt8](repeating: 0, count: 512))
            }
        }
        let recovered = try HFSPlusJournal.recovered(fixture(repeated: true))
        XCTAssertEqual(try recovered.readBytes(512, at: 40 * 512), [UInt8](repeating: 0x42, count: 512))
    }

    func testCorruptHeadersBlocksAndRangesAreRejectedBeforeReadingTheCatalog() throws {
        for offset in [4100, 4104, 4128, 4136, 4608, 4610, 4612, 4640, 4648, 5120] {
            var source = fixture()
            source.bytes[offset] ^= 0xFF
            XCTAssertThrowsError(try HFSPlusJournal.recovered(source), "offset \(offset)")
        }
        var source = fixture()
        source.bytes.putBE64(UInt64.max, at: 1572)
        XCTAssertThrowsError(try HFSPlusJournal.recovered(source))
        source = fixture()
        source.bytes.putBE64(129 << 20, at: 1580)
        XCTAssertThrowsError(try HFSPlusJournal.recovered(source))
    }

    func testNewJournalAndUnjournaledVolumesHaveNoOverlay() throws {
        var source = fixture()
        source.bytes.putBE32(5, at: 1536)
        XCTAssertEqual(try HFSPlusJournal.recovered(source).readBytes(1, at: 40 * 512), [0])
        source.bytes.putBE32(0, at: 1028)
        XCTAssertEqual(try HFSPlusJournal.recovered(source).readBytes(1, at: 40 * 512), [0])
    }
}
