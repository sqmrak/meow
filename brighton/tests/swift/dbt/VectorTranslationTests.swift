import XCTest
@testable import BrightonEngine

/// VFP and Advanced SIMD instructions translated by `VectorTranslator` against the reference interpreter: one random
/// member of an encoding class at a time, on random D registers that hold zeros, infinities, NaNs, denormals and ordinary
/// numbers, with the FPSCR mode the ios runs (default NaN and flush to zero). Registers, D0-D31, FPSCR and the data window
/// must match. The mmu is on, otherwise every load and store takes the interpreter
final class VectorTranslationTests: XCTestCase {
    private let dataBase: UInt32 = 0x4000, dataBytes: UInt32 = 0x2000, tableBase: UInt32 = 0x8000

    private struct Sequence {
        var state: UInt64
        mutating func next() -> UInt32 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt32(truncatingIfNeeded: state >> 16)
        }
    }

    /// a single precision value: the special ones a skinning or matrix loop meets, or random bits
    private static func single(_ sequence: inout Sequence) -> UInt32 {
        let random = sequence.next()
        let sign = random & 0x8000_0000
        switch random & 15 {
        case 0: return sign // zero
        case 1: return sign | 0x7F80_0000 // infinity
        case 2: return 0x7FC0_0000 | random >> 9 & 0x3F_FFFF // quiet nan
        case 3: return sign | random >> 9 & 0x7F_FFFF // denormal
        case 4: return sign | 0x3F80_0000 // one
        case 5...10: return sign | (0x3C00_0000 + (random >> 8 & 0x0FFF_FFFF) % 0x0600_0000) // ordinary, 2^-7 to 2^5
        default: return sequence.next()
        }
    }

    private struct Class {
        let name: String
        let value: UInt32, mask: UInt32
        let thumb: Bool
    }

    private func check(_ classes: [Class], samples: Int = 600, seed: UInt64, requireNative: Bool = false) throws {
        var report: [String] = []
        for (index, c) in classes.enumerated() {
            var sequence = Sequence(state: seed &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15 | 1)
            let referenceMemory = FlatPhysicalMemory(length: 65536), compiledMemory = FlatPhysicalMemory(length: 65536)
            let reference = ARMv7CPU(memory: referenceMemory), compiled = ARMv7CPU(memory: compiledMemory)
            for cpu in [reference, compiled] {
                cpu.reset()
                cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: tableBase)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
            }
            let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
            compiled.dbt = dbt
            var failures: [String] = []
            // samples the translated code ran itself
            var translated = 0
            for sample in 0..<samples where UInt32(sample) * 8 < 0x3FF8 {
                let address = UInt32(sample) * 8
                var word = (sequence.next() & ~c.mask) | c.value
                if !c.thumb && word >> 28 != 15 { word = (word & 0x0FFF_FFFF) | 0xE000_0000 }
                for memory in [referenceMemory, compiledMemory] {
                    if c.thumb {
                        // the first halfword is the high half of the encoding
                        try memory.writeWord16(UInt16(word >> 16), at: address)
                        try memory.writeWord16(UInt16(truncatingIfNeeded: word), at: address + 2)
                        try memory.writeWord16(0xE7FE, at: address + 4)
                    } else {
                        try memory.writeWord32(word, at: address)
                        try memory.writeWord32(0xEAFF_FFFE, at: address + 4)
                    }
                    try memory.writeWord32(0xC02, at: tableBase)
                }
                var data = Sequence(state: seed ^ UInt64(sample) &* 0xD1B5_4A32_D192_ED03 | 1)
                for offset in stride(from: dataBase, to: dataBase + dataBytes, by: 4) {
                    let value = Self.single(&data)
                    try referenceMemory.writeWord32(value, at: offset)
                    try compiledMemory.writeWord32(value, at: offset)
                }
                var state = Sequence(state: seed &+ UInt64(sample) &* 0x2545_F491_4F6C_DD1D | 1)
                let flags = (state.next() & 0xF) << 28, fpscrFlags = (state.next() & 0xF) << 28
                var doubles: [UInt64] = []
                for _ in 0..<32 { doubles.append(UInt64(Self.single(&state)) | UInt64(Self.single(&state)) << 32) }
                var core: [UInt32] = []
                for index in 0..<15 {
                    let value = state.next()
                    core.append(index == 13 ? dataBase + 0x800 + (value & 0x3FC) : index % 2 == 0 ? dataBase + (value & (dataBytes - 1) & ~7) : value)
                }
                for cpu in [reference, compiled] {
                    cpu.flushTLB()
                    cpu.cpsr.rawValue = 0xD3 | flags | (c.thumb ? 0x20 : 0)
                    cpu.registers.pc = address
                    cpu.retiredInstructionCount = 0
                    cpu.lastError = nil
                    cpu.itState = 0
                    cpu.fpexc = ARMv7CPU.fpexcEnableBit
                    cpu.fpscr = 0x0300_0000 | fpscrFlags
                    for (index, value) in core.enumerated() { cpu.registers[index] = value }
                    for (index, value) in doubles.enumerated() { cpu.neon[index] = value }
                }
                reference.step()
                // native: the block ran it without the interpreter or a deopt
                let interpreted = dbt.statistics.interpretedInPlace, deopts = dbt.statistics.deopts
                let ran = dbt.run(budget: 1)
                if ran != .ran { compiled.step() }
                if ran == .ran && dbt.statistics.interpretedInPlace == interpreted && dbt.statistics.deopts == deopts { translated += 1 }
                var difference: String?
                if compiled.registers.pc != reference.registers.pc { difference = String(format: "pc %08x, wanted %08x", compiled.registers.pc, reference.registers.pc) }
                else if compiled.cpsr.rawValue != reference.cpsr.rawValue { difference = String(format: "cpsr %08x, wanted %08x", compiled.cpsr.rawValue, reference.cpsr.rawValue) }
                else if let index = (0..<15).first(where: { compiled.registers[$0] != reference.registers[$0] }) {
                    difference = String(format: "r%d %08x, wanted %08x", index, compiled.registers[index], reference.registers[index])
                } else if let index = (0..<32).first(where: { compiled.neon[$0] != reference.neon[$0] }) {
                    difference = String(format: "d%d %016llx, wanted %016llx (was %016llx)", index, compiled.neon[index], reference.neon[index], doubles[index])
                } else if compiled.fpscr != reference.fpscr {
                    difference = String(format: "fpscr %08x, wanted %08x", compiled.fpscr, reference.fpscr)
                } else if compiled.lastError != reference.lastError {
                    difference = "lastError \(String(describing: compiled.lastError)), wanted \(String(describing: reference.lastError))"
                } else {
                    for offset in stride(from: dataBase, to: dataBase + dataBytes, by: 4)
                    where try compiledMemory.readWord32(at: offset) != referenceMemory.readWord32(at: offset) {
                        difference = String(format: "memory at %08x", offset)
                        break
                    }
                }
                if let difference { failures.append(String(format: "%08x: ", word) + difference) }
            }
            report.append("\(c.name): \(failures.count) of \(samples), native \(translated)")
            if requireNative { XCTAssertEqual(translated, samples, c.name) }
            XCTAssertTrue(failures.isEmpty, "\(c.name): \(failures.count) differences:\n" + failures.prefix(16).joined(separator: "\n"))
        }
        print("VECTOR " + report.joined(separator: " | "))
    }

    func testSaturatingAddAndSubtractTranslateAndMatchTheReference() throws {
        try check([
            Class(name: "ARM vqadd.s8", value: 0xF201_0012, mask: .max, thumb: false),
            Class(name: "ARM vqsub.u16", value: 0xF312_0254, mask: .max, thumb: false),
            Class(name: "Thumb vqadd.u32", value: 0xFF22_0054, mask: .max, thumb: true),
            Class(name: "Thumb vqsub.s16", value: 0xEF11_0212, mask: .max, thumb: true),
        ], samples: 16, seed: 0x6A09_E667_F3BC_C908, requireNative: true)
    }

    func testARMVectorClassesMatchTheReference() throws {
        try check([
            Class(name: "vfp data processing", value: 0x0E00_0A00, mask: 0x0F00_0E10, thumb: false),
            Class(name: "vfp register transfer", value: 0x0E00_0A10, mask: 0x0F00_0E10, thumb: false),
            Class(name: "vldr and vstr", value: 0x0D00_0A00, mask: 0x0F20_0E00, thumb: false),
            Class(name: "vldm and vstm", value: 0x0C00_0A00, mask: 0x0E00_0E00, thumb: false),
            Class(name: "neon data processing", value: 0xF200_0000, mask: 0xFE00_0000, thumb: false),
            Class(name: "neon by scalar", value: 0xF280_0040, mask: 0xFE80_0050, thumb: false),
            Class(name: "neon load and store", value: 0xF400_0000, mask: 0xFF10_0000, thumb: false),
        ], seed: 0x6A09_E667_F3BC_C908)
    }

    func testThumbVectorClassesMatchTheReference() throws {
        try check([
            Class(name: "vfp data processing", value: 0xEE00_0A00, mask: 0xFF00_0E10, thumb: true),
            Class(name: "vldr and vstr", value: 0xED00_0A00, mask: 0xFF20_0E00, thumb: true),
            Class(name: "neon data processing", value: 0xEF00_0000, mask: 0xEF00_0000, thumb: true),
            Class(name: "neon by scalar", value: 0xEF80_0040, mask: 0xEF80_0050, thumb: true),
            Class(name: "neon load and store", value: 0xF900_0000, mask: 0xFF10_0000, thumb: true),
        ], seed: 0xBB67_AE85_84CA_A73B)
    }
}
