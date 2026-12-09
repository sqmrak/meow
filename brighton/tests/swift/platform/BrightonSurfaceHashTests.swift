import XCTest
@testable import BrightonEngine

/// the hash that tells whether an IOSurface changed is handed the pages of ios memory one run at a time, so its value
/// must not depend on where the runs break
final class BrightonSurfaceHashTests: XCTestCase {
    private func sample(_ count: Int) -> [UInt8] {
        var state: UInt32 = 0x1234_5678
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
    }

    private func hash(_ bytes: [UInt8], runs: [Int]) -> UInt64 {
        var hasher = BrightonSurfaceHash(length: bytes.count)
        bytes.withUnsafeBytes { raw in
            var offset = 0, index = 0
            while offset < bytes.count {
                let run = min(runs[index % runs.count], bytes.count - offset)
                hasher.update(UnsafeRawBufferPointer(rebasing: raw[offset..<offset + run]))
                offset += run
                index += 1
            }
        }
        return hasher.value
    }

    func testValueDoesNotDependOnTheRunsTheBytesArriveIn() {
        for count in [0, 1, 7, 31, 32, 33, 63, 64, 4095, 4096, 4097, 9000, 100_003] {
            let bytes = sample(count)
            let whole = hash(bytes, runs: [max(count, 1)])
            for runs in [[1], [3], [31], [32], [33], [4096], [4000, 96], [1, 31, 32, 4096], [4093, 4096, 7]] {
                XCTAssertEqual(hash(bytes, runs: runs), whole, "count \(count) runs \(runs)")
            }
        }
    }

    func testEveryByteChangesTheValue() {
        // the first and last words, the unaligned tail, and a position in each of the four lanes
        let bytes = sample(4096 + 21)
        let original = hash(bytes, runs: [4096])
        for position in [0, 1, 7, 8, 15, 16, 23, 24, 31, 32, 2048, 4095, 4096, 4100, 4096 + 20] {
            var changed = bytes
            changed[position] ^= 0x01
            XCTAssertNotEqual(hash(changed, runs: [4096]), original, "byte \(position)")
        }
    }

    func testLengthIsPartOfTheValue() {
        let zeros = [UInt8](repeating: 0, count: 64)
        XCTAssertNotEqual(hash(Array(zeros.prefix(32)), runs: [32]), hash(zeros, runs: [32]))
        XCTAssertNotEqual(hash(Array(zeros.prefix(5)), runs: [5]), hash(Array(zeros.prefix(6)), runs: [6]))
    }

    func testDriverFingerprintOfAnArrayMatchesTheRunHash() {
        let small = sample(70_000)
        XCTAssertEqual(BrightonIOSGL.fingerprint(of: small), hash(small, runs: [4096]))
        // changes between the former sample positions must be visible above the old 4 MiB boundary
        for count in [(4 << 20) - 1, 4 << 20, (4 << 20) + 4096, 8 << 20] {
            let large = sample(count)
            let original = BrightonIOSGL.fingerprint(of: large)
            XCTAssertEqual(original, hash(large, runs: [4096]))
            for position in [0, 100, count / 2 + 17, count - 1] {
                var changed = large
                changed[position] ^= 0xFF
                XCTAssertNotEqual(BrightonIOSGL.fingerprint(of: changed), original, "byte \(position), length \(count)")
            }
        }
    }
}
