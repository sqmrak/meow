import XCTest
@testable import BrightonEngine

/// Blocks are made without a place in the code region and placed afterwards: the placed words must be what a block made
/// at that place would have been, whichever place it is
final class TranslatedBlockTests: XCTestCase {
    private func settings(refill: Bool) -> TranslationSettings {
        TranslationSettings(stopAddresses: [], snippets: [:], dispatchWord: 40, dispatchLinkWord: 90, exitWord: 140, interpretWord: 170,
                            refillThunks: refill ? (0..<24).map { 200 + $0 * 60 } : [])
    }

    /// a page of arm code: ALU, loads, stores and branches, so that the block has exits, link slots and slow paths
    private func page(_ words: [UInt32]) -> UnsafeMutableRawPointer {
        let page = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        page.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        for (index, word) in words.enumerated() { page.storeBytes(of: word.littleEndian, toByteOffset: index * 4, as: UInt32.self) }
        return page
    }

    func testPlacingMovesOnlyTheBranchesOutAndTheSlotNumbers() throws {
        let memory = page([
            0xE3A0_0001, // mov r0, #1
            0xE080_1000, // add r1, r0, r0
            0xE591_2000, // ldr r2, [r1]
            0xE581_2004, // str r2, [r1, #4]
            0xE353_0000, // cmp r3, #0
            0x1A00_0001, // bne +12, a branch on the page and so a link slot
            0xE592_3008, // ldr r3, [r2, #8]
            0xE12F_FF1E, // bx lr
            0xEAFF_FFF8, // b to the start
        ])
        defer { memory.deallocate() }
        for refill in [false, true] {
            let block = try XCTUnwrap(DBTEngine.makeBlock(virtual: 0x8000_0000, thumb: false, page: UnsafeRawPointer(memory), settings: settings(refill: refill)))
            XCTAssertFalse(block.linkSlots.isEmpty)
            let near = block.placed(at: 100), far = block.placed(at: 70_000)
            XCTAssertEqual(near.count, block.words.count)
            var touched = Set<Int>()
            for relocation in block.relocations {
                switch relocation {
                case .branch(let index, _): touched.insert(index)
                case .slot(let index, _): touched.insert(index); touched.insert(index + 1)
                }
            }
            for index in 0..<near.count where !touched.contains(index) {
                XCTAssertEqual(near[index], far[index], "word \(index) does not depend on the place")
                XCTAssertEqual(near[index], block.words[index])
            }
            for relocation in block.relocations {
                switch relocation {
                case .branch(let index, let target):
                    // b or bl, and the branch lands on the word it was asked for at both places
                    for (start, words) in [(100, near), (70_000, far)] {
                        let delta = Int(Int32(bitPattern: (words[index] & 0x03FF_FFFF) << 6) >> 6)
                        XCTAssertEqual(start + index + delta, target)
                        XCTAssertEqual(words[index] & 0xFC00_0000, block.words[index] & 0xFC00_0000)
                    }
                case .slot(let index, let local):
                    for (start, words) in [(100, near), (70_000, far)] {
                        let value = (words[index] >> 5) & 0xFFFF | ((words[index + 1] >> 5) & 0xFFFF) << 16
                        XCTAssertEqual(Int(value), start + local)
                    }
                }
            }
        }
    }
}
