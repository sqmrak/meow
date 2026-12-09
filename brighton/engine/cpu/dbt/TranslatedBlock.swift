import Foundation

/// runtime stubs, snippets and stop addresses captured for translation
/// DBTEngine replaces this snapshot when any of them changes
final class TranslationSettings {
    let stopAddresses: Set<UInt32>
    let snippets: [UInt32: (index: Int, exit: UInt32)]
    let dispatchWord: Int, dispatchLinkWord: Int, exitWord: Int, interpretWord: Int
    let refillThunks: [Int]
    /// stop addresses sorted for Rust's binary search, ARM at index 0 and Thumb at index 1
    /// building them per block took 3 percent of emulation thread time
    let rustStops: [[UInt32]]
    let rustRefills: [UInt32]

    init(stopAddresses: Set<UInt32>, snippets: [UInt32: (index: Int, exit: UInt32)], dispatchWord: Int, dispatchLinkWord: Int,
         exitWord: Int, interpretWord: Int, refillThunks: [Int]) {
        self.stopAddresses = stopAddresses
        self.snippets = snippets
        self.dispatchWord = dispatchWord
        self.dispatchLinkWord = dispatchLinkWord
        self.exitWord = exitWord
        self.interpretWord = interpretWord
        self.refillThunks = refillThunks
        rustStops = [false, true].map { thumb in
            stopAddresses.union(snippets.keys.compactMap { ($0 & 1 != 0) == thumb ? $0 & ~1 : nil }).sorted()
        }
        rustRefills = refillThunks.map { UInt32($0) }
    }
}

/// block words emitted at origin zero, with relocations applied when the block is placed
/// translation reads only the guest instructions and captured settings
struct TranslatedBlock {
    var rust = false
    let words: [UInt32]
    let relocations: [BlockEmitter.Relocation]
    let linkSlots: [Int]
    let instructions: Int
    /// addresses on the block's page, in its instruction set, that it goes on to
    let successors: [UInt32]

    /// the words of the block started at region word `start`
    func placed(at start: Int) -> [UInt32] {
        var placed = words
        for relocation in relocations {
            switch relocation {
            case .branch(let index, let target):
                let delta = target - (start + index)
                precondition(delta >= -(1 << 25) && delta < (1 << 25), "branch out of range")
                placed[index] |= UInt32(truncatingIfNeeded: delta) & 0x03FF_FFFF
            case .slot(let index, let local):
                let slot = UInt32(start + local)
                placed[index] |= (slot & 0xFFFF) << 5
                placed[index + 1] |= (slot >> 16) << 5
            }
        }
        return placed
    }
}
