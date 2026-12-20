import BrightonRust
import Foundation

final class RustBlockTranslator {
    private static let wordCapacity = 8192
    private static let relocationCapacity = 256
    /// link slots and successors: one per exit to the block's own page, a block that goes on past conditional branches has several
    private static let slotCapacity = 32

    private let words = UnsafeMutablePointer<UInt32>.allocate(capacity: wordCapacity)
    private let relocations = UnsafeMutablePointer<brighton_relocation>.allocate(capacity: relocationCapacity)
    private let links = UnsafeMutablePointer<UInt32>.allocate(capacity: slotCapacity)
    private let successors = UnsafeMutablePointer<UInt32>.allocate(capacity: slotCapacity)
    private let collectSuccessors: Bool

    init(collectSuccessors: Bool = true) {
        self.collectSuccessors = collectSuccessors
    }

    deinit {
        words.deallocate()
        relocations.deallocate()
        links.deallocate()
        successors.deallocate()
    }

    func translate(virtual: UInt32, thumb: Bool, page: UnsafeRawPointer,
                   settings: TranslationSettings) -> TranslatedBlock? {
        let snippet = settings.snippets[virtual | (thumb ? 1 : 0)]
        #if !arch(x86_64)
        guard snippet == nil else { return nil }
        #endif
        let stops = settings.rustStops[thumb ? 1 : 0], refills = settings.rustRefills
        var input = brighton_compile_config()
        input.page = page.assumingMemoryBound(to: UInt8.self)
        input.page_length = 4096
        input.virtual_address = virtual
        input.thumb = thumb ? 1 : 0
        input.dispatch = UInt32(settings.dispatchWord)
        input.dispatch_link = UInt32(settings.dispatchLinkWord)
        input.exit = UInt32(settings.exitWord)
        input.interpret = UInt32(settings.interpretWord)
        var output = brighton_compile_output()
        output.words = words
        output.word_capacity = UInt32(Self.wordCapacity)
        output.relocations = relocations
        output.relocation_capacity = UInt32(Self.relocationCapacity)
        output.links = links
        output.link_capacity = UInt32(Self.slotCapacity)
        output.successors = successors
        output.successor_capacity = UInt32(Self.slotCapacity)
        let compiled: UInt32 = stops.withUnsafeBufferPointer { stopList in
            refills.withUnsafeBufferPointer { refillList in
                input.stops = stopList.baseAddress
                input.stop_count = UInt32(stopList.count)
                input.refills = refillList.baseAddress
                input.refill_count = UInt32(refillList.count)
                #if arch(x86_64)
                // a snippet's block starts with the call, the arm64 one is made by the swift translator
                if let snippet { return brighton_x64_compile_snippet_block(&input, &output, UInt32(snippet.index), snippet.exit) }
                return brighton_x64_compile_block(&input, &output)
                #else
                return brighton_compile_block(&input, &output)
                #endif
            }
        }
        guard compiled == 1 else { return nil }
        var placements: [BlockEmitter.Relocation] = []
        placements.reserveCapacity(Int(output.relocation_count))
        for index in 0..<Int(output.relocation_count) {
            let relocation = relocations[index]
            if relocation.kind == 0 {
                placements.append(.branch(index: Int(relocation.index), target: Int(relocation.target)))
            } else {
                placements.append(.slot(index: Int(relocation.index), local: Int(relocation.target)))
            }
        }
        var block = TranslatedBlock(
            words: Array(UnsafeBufferPointer(start: words, count: Int(output.word_count))),
            relocations: placements,
            linkSlots: UnsafeBufferPointer(start: links, count: Int(output.link_count)).map { Int($0) },
            instructions: Int(output.instructions),
            successors: collectSuccessors ? Array(Set(UnsafeBufferPointer(start: successors, count: Int(output.successor_count)))) : [])
        block.rust = true
        return block
    }
}
