import XCTest
@testable import BrightonEngine

final class MediaTranslationTests: XCTestCase {
    private var previousAsync = false

    override func setUp() {
        super.setUp()
        previousAsync = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
    }

    override func tearDown() {
        DBTEngine.asyncTranslation = previousAsync
        super.tearDown()
    }

    private func check(_ word: UInt32, thumb: Bool = false, it: Bool = false) throws {
        let memory = FlatPhysicalMemory(length: 65536)
        if thumb {
            let at: UInt32 = it ? 2 : 0
            if it { try memory.writeWord16(0xBF08, at: 0) }
            try memory.writeWord16(UInt16(word >> 16), at: at)
            try memory.writeWord16(UInt16(truncatingIfNeeded: word), at: at + 2)
            try memory.writeWord16(0xE7FE, at: at + 4)
        } else {
            try memory.writeWord32(word, at: 0)
            try memory.writeWord32(0xEAFF_FFFE, at: 4)
        }
        let reference = ARMv7CPU(memory: memory), compiled = ARMv7CPU(memory: memory)
        for cpu in [reference, compiled] {
            cpu.reset()
            cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        }
        let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
        compiled.dbt = dbt
        let edges: [UInt32] = [0, 1, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF,
                               0x8000_8000, 0x7FFF_7FFF, 0x0000_FFFF, 0xFFFF_0000,
                               0x1234_5678, 0x0000_8000, 0xFFFF_7FFF]
        var seed: UInt32 = 0x1234_5678
        for sample in 0..<64 {
            let control: UInt32 = 0x000F_00D3 | (thumb ? 0x20 : 0)
                | (UInt32(sample & 15) << 28) | (sample & 16 == 0 ? 0 : 1 << 27)
            for cpu in [reference, compiled] {
                cpu.cpsr.rawValue = control
                cpu.itState = 0
                cpu.registers.pc = 0
                cpu.retiredInstructionCount = 0
                cpu.lastError = nil
            }
            for register in 0..<15 {
                seed = seed &* 1664525 &+ 1013904223
                let value = sample < edges.count ? edges[(sample + register) % edges.count] : seed
                reference.registers[register] = value
                compiled.registers[register] = value
            }
            let count = it ? 2 : 1
            for _ in 0..<count { reference.step() }
            _ = dbt.run(budget: UInt64(count))
            let label = String(format: "%08x sample %d", word, sample)
            for register in 0..<16 {
                XCTAssertEqual(compiled.registers[register], reference.registers[register], "r\(register) \(label)")
            }
            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue, label)
            XCTAssertEqual(compiled.itState, reference.itState, label)
            XCTAssertEqual(compiled.lastError, reference.lastError, label)
            XCTAssertNil(compiled.lastError, label)
        }
        XCTAssertEqual(dbt.statistics.interpretedInPlace, 0, String(format: "%08x", word))
    }

    func testHalfwordMultipliesConditionsAndAliases() throws {
        for operation: UInt32 in [0x0100_0080, 0x0120_0080, 0x0120_00A0, 0x0140_0080, 0x0160_0080] {
            for halves: UInt32 in [0, 0x40] {
                for condition: UInt32 in [0, 1, 14] {
                    for destination: UInt32 in [0, 1, 2, 3] {
                        let noAccumulator = operation == 0x0120_00A0 || operation == 0x0160_0080
                        let accumulator: UInt32 = noAccumulator ? 0 : (destination == 3 ? 4 : 3)
                        let word = condition << 28 | operation | halves | destination << 16
                            | accumulator << 12 | 2 << 8 | 1
                        try check(word)
                    }
                }
            }
        }
        // nTop picks the high half only in the 16 by 16 forms
        for operation: UInt32 in [0x0100_0080, 0x0140_0080, 0x0160_0080] {
            try check(0xE000_0000 | operation | 0x20 | 2 << 8 | 1
                      | (operation == 0x0160_0080 ? 0 : 3 << 12))
        }
    }

    func testSaturationWidthsShiftsConditionsAndQ() throws {
        for signed in [false, true] {
            for bits in signed ? [1, 8, 16, 32] : [0, 8, 16, 31] {
                for shift: UInt32 in [0, 1, 10, 31] {
                    for arithmetic: UInt32 in [0, 0x40] {
                        for condition: UInt32 in [0, 1, 14] {
                            let word = condition << 28 | (signed ? 0x06A0_0010 : 0x06E0_0010)
                                | UInt32(signed ? bits - 1 : bits) << 16 | shift << 7 | arithmetic | 1
                            try check(word)
                        }
                    }
                }
            }
            for bits in signed ? [1, 8, 16] : [0, 8, 15] {
                try check(0xE000_0000 | (signed ? 0x06A0_0030 : 0x06E0_0030)
                          | UInt32(signed ? bits - 1 : bits) << 16 | 1)
            }
        }
    }

    func testThumbMediaAndITConditions() throws {
        for word: UInt32 in [0xFB31_F002, 0xFB31_F012, 0xFB31_3002, 0xFB31_3012,
                             0xFB11_3002, 0xFB11_F032, 0xFBC1_0382,
                             0xF301_000F, 0xF321_208F, 0xF381_0000,
                             0xF321_0007, 0xF3A1_0007] {
            try check(word, thumb: true)
            try check(word, thumb: true, it: true)
        }
    }
}
