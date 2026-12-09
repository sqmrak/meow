import XCTest
@testable import BrightonEngine

/// `CPSID` without a mode change is translated in line, the forms that unmask or change the mode still go to the interpreter
final class CPSTranslationTests: XCTestCase {
    private let bxLR: UInt32 = 0xE12F_FF1E
    private let callInterpreter: UInt32 = 0x9400_0000 // bl to the interpret routine, its offset filled in on placement

    private func block(_ program: [UInt32]) -> [UInt32] {
        var page = [UInt32](repeating: 0, count: 1024)
        for (index, word) in program.enumerated() { page[index] = word.littleEndian }
        var emitter = BlockEmitter(dispatchWord: 0x10, dispatchLinkWord: 0x20, exitWord: 0x30, interpretWord: 0x40, thumb: false, page: 0x8000_0000)
        let count = page.withUnsafeBytes { ARMTranslator.translate(into: &emitter, virtual: 0x8000_0000, page: $0.baseAddress!, stopAddresses: []) }
        XCTAssertEqual(count, program.count)
        return emitter.finish()
    }

    private var storesMirror: UInt32 {
        var a = A64Assembler()
        a.str(w: 0, BlockEmitter.H.context, offset: DBTEngine.Context.cpsrControl)
        return a.words[0]
    }

    func testMaskingStaysInTranslatedCode() {
        for word: UInt32 in [0xF10C_0080, 0xF10C_00C0, 0xF10C_01C0, 0xF10C_0140] { // cpsid i, if, aif, af
            let words = block([word, bxLR])
            XCTAssertFalse(words.contains(callInterpreter), String(word, radix: 16))
            XCTAssertTrue(words.contains(storesMirror), String(word, radix: 16))
        }
    }

    func testUnmaskingAndModeChangesStillGoToTheInterpreter() {
        for word: UInt32 in [0xF108_0080, 0xF108_00C0, 0xF102_0013, 0xF10E_0093] { // cpsie i, cpsie if, cps #19, cpsid i #19
            let words = block([word, bxLR])
            XCTAssertTrue(words.contains(callInterpreter), String(word, radix: 16))
            XCTAssertFalse(words.contains(storesMirror), String(word, radix: 16))
        }
    }
}
