import XCTest
@testable import BrightonEngine

/// the rust block compiler and the rust in-place interpreter are the default paths. One random instruction on random
/// registers and flags runs on the reference interpreter and on the DBT with each of them on and off. A few samples differ
/// from the reference on every path, the DBT stops at its budget differently there, those make the baseline. A rust path
/// must add none to it. The rust compiler refuses what it does not know and the swift translators take over, so a refusal
/// is never a difference
final class RustBlockTranslatorTests: XCTestCase {
    private let codeBytes: UInt32 = 0x4000, dataBase: UInt32 = 0x4000, dataBytes: UInt32 = 0x2000
    private static let tableBase: UInt32 = 0x8000
    private var saved: (async: Bool, blocks: Bool, interpreter: Bool, timed: Bool) = (false, true, true, false)

    override func setUp() {
        super.setUp()
        saved = (DBTEngine.asyncTranslation, DBTEngine.rustBlockTranslation, DBTEngine.rustInterpreter, DBTEngine.timeInterpreted)
        DBTEngine.asyncTranslation = false
    }

    override func tearDown() {
        (DBTEngine.asyncTranslation, DBTEngine.rustBlockTranslation, DBTEngine.rustInterpreter, DBTEngine.timeInterpreted) = saved
        super.tearDown()
    }

    /// a deterministic stream, the same samples on every run
    private struct Sequence {
        var state: UInt64
        mutating func next() -> UInt32 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt32(truncatingIfNeeded: state >> 16)
        }
    }

    private func fill(_ memory: FlatPhysicalMemory, _ sequence: inout Sequence) throws {
        for offset in stride(from: dataBase, to: dataBase + dataBytes, by: 4) { try memory.writeWord32(sequence.next(), at: offset) }
    }

    private func collect(blocks: Bool, interpreter: Bool, thumb: Bool, privileged: Bool, samples: Int, seed: UInt64, measured: Bool = false,
                         generate: ((inout Sequence) -> UInt32)? = nil, mmu: Bool = false) throws -> (failures: [Int: String], interpreted: Int, table: [String], rustBlocks: Int) {
        DBTEngine.rustBlockTranslation = blocks
        DBTEngine.rustInterpreter = interpreter
        DBTEngine.timeInterpreted = measured
        let referenceMemory = FlatPhysicalMemory(length: 65536), compiledMemory = FlatPhysicalMemory(length: 65536)
        let reference = ARMv7CPU(memory: referenceMemory), compiled = ARMv7CPU(memory: compiledMemory)
        for cpu in [reference, compiled] {
            cpu.reset()
            cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
            // without the mmu every tlb refill declines and translated loads and stores all take the interpreter: a table at
            // 0x8000 maps the first megabyte onto itself in a manager domain, so the fast paths run
            if mmu {
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: Self.tableBase)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
            }
        }
        let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
        compiled.dbt = dbt
        var sequence = Sequence(state: seed)
        // every instruction sits at an address of its own so that no block of an earlier sample is found again
        let slot: UInt32 = 8
        var failures: [Int: String] = [:]
        for sample in 0..<samples where UInt32(sample) * slot < codeBytes - slot {
            let address = UInt32(sample) * slot
            var word = generate.map { $0(&sequence) } ?? (privileged ? Self.privilegedWord(&sequence, sample, thumb: thumb) : sequence.next())
            if generate == nil && !privileged && !thumb && word & 0x8000 == 0 { word = (word & 0x0FFF_FFFF) | 0xE000_0000 }
            for memory in [referenceMemory, compiledMemory] {
                if thumb {
                    // the second halfword is random only for a 32-bit instruction, otherwise it would run as the next one
                    let first = UInt16(truncatingIfNeeded: word)
                    try memory.writeWord16(first, at: address)
                    try memory.writeWord16(first >> 11 >= 0x1D ? UInt16(truncatingIfNeeded: word >> 16) : 0xE7FE, at: address + 2)
                    try memory.writeWord16(0xE7FE, at: address + 4)
                } else {
                    try memory.writeWord32(word, at: address)
                    try memory.writeWord32(0xEAFF_FFFE, at: address + 4)
                }
            }
            if mmu {
                // an earlier sample may have stored over the section or left entries of its own
                for (memory, cpu) in [(referenceMemory, reference), (compiledMemory, compiled)] {
                    try memory.writeWord32(0xC02, at: Self.tableBase)
                    cpu.flushTLB()
                }
            }
            var data = Sequence(state: seed ^ UInt64(sample) &* 0x9E37_79B9_7F4A_7C15 | 1)
            try fill(referenceMemory, &data)
            data = Sequence(state: seed ^ UInt64(sample) &* 0x9E37_79B9_7F4A_7C15 | 1)
            try fill(compiledMemory, &data)
            var state = Sequence(state: seed &+ UInt64(sample) &* 0xD1B5_4A32_D192_ED03 | 1)
            let flags = (state.next() & 0xF) << 28
            for cpu in [reference, compiled] {
                // the privileged corpora also start in fiq, irq and system mode: they bank differently
                let start: UInt32 = privileged && !thumb ? [0x13, 0x11, 0x1F, 0x12][sample % 4] : 0x13
                cpu.cpsr.rawValue = 0xC0 | start | flags | (thumb ? 0x20 : 0)
                cpu.registers.pc = address
                cpu.retiredInstructionCount = 0
                // step() does nothing after an error, an earlier sample must not stop the next one, nor its it block
                // condition the next one
                cpu.lastError = nil
                cpu.itState = 0
            }
            var local = state
            for index in 0..<13 {
                // half of the registers point into the data window so that loads and stores often land
                let value = local.next()
                let register = index % 2 == 0 ? dataBase + (value & (dataBytes - 1) & ~3) : value
                reference.registers[index] = register
                compiled.registers[index] = register
            }
            reference.registers.sp = dataBase + (local.next() & (dataBytes - 1) & ~3)
            compiled.registers.sp = reference.registers.sp
            reference.registers.lr = local.next()
            compiled.registers.lr = reference.registers.lr
            if privileged {
                // a saved status for the exception returns: any of the real modes, thumb or arm, no itstate
                let modes: [UInt32] = [0x10, 0x11, 0x12, 0x13, 0x17, 0x1B, 0x1F]
                let saved = (local.next() & 0xF800_0000) | (local.next() & 0x0000_01C0) | (local.next() & 0x20) | modes[Int(local.next() % 7)]
                for mode: UInt32 in [0x11, 0x12, 0x13] {
                    reference.setSavedProgramStatus(saved, forModeBits: mode)
                    compiled.setSavedProgramStatus(saved, forModeBits: mode)
                }
                // every bank holds its own words, or a swap that reads the wrong bank reads zero on both sides
                for mode: UInt32 in [0x10, 0x11, 0x12, 0x13, 0x17, 0x1B] {
                    let sp = local.next() & 0xFFFF_FFFC, lr = local.next()
                    for cpu in [reference, compiled] {
                        cpu.registers.setBankedStackPointer(sp, mode)
                        cpu.registers.setBankedLinkRegister(lr, mode)
                    }
                }
                for index in 0..<5 {
                    let fiq = local.next(), shared = local.next()
                    for cpu in [reference, compiled] {
                        cpu.registers.fiqBankStorage[index] = fiq
                        cpu.registers.sharedBankStorage[index] = shared
                    }
                }
            }
            reference.step()
            // what the cpu's run loop does: the interpreter takes what translated code could not or stopped before
            if dbt.run(budget: 1) != .ran { compiled.step() }
            var difference: String?
            if compiled.cpsr.rawValue != reference.cpsr.rawValue { difference = String(format: "cpsr %08x, wanted %08x", compiled.cpsr.rawValue, reference.cpsr.rawValue) }
            else if compiled.registers.pc != reference.registers.pc { difference = String(format: "pc %08x, wanted %08x, retired %d, wanted %d", compiled.registers.pc, reference.registers.pc, compiled.retiredInstructionCount, reference.retiredInstructionCount) }
            else if compiled.registers.sp != reference.registers.sp { difference = "sp" }
            else if compiled.registers.lr != reference.registers.lr { difference = "lr" }
            else if compiled.itState != reference.itState { difference = String(format: "itstate %02x, wanted %02x", compiled.itState, reference.itState) }
            else if let index = (0..<13).first(where: { compiled.registers[$0] != reference.registers[$0] }) {
                difference = String(format: "r%d %08x, wanted %08x", index, compiled.registers[index], reference.registers[index])
            } else if compiled.lastError != reference.lastError { difference = "lastError \(String(describing: compiled.lastError)), wanted \(String(describing: reference.lastError))" }
            else {
                for offset in stride(from: dataBase, to: dataBase + dataBytes, by: 4)
                where try compiledMemory.readWord32(at: offset) != referenceMemory.readWord32(at: offset) {
                    difference = String(format: "memory at %08x", offset)
                    break
                }
            }
            if let difference {
                failures[sample] = thumb ? String(format: "thumb %04x %04x: %@", word & 0xFFFF, word >> 16, difference)
                                         : String(format: "arm %08x: %@", word, difference)
            }
        }
        return (failures, dbt.statistics.rustInterpretedInPlace, dbt.interpretedTable(), dbt.statistics.rustBlocksTranslated)
    }

    /// what the in-place interpreter takes: status registers, CPS, CP15 and FPEXC moves and loads and stores, in the shapes
    /// a random word almost never has
    private static func privilegedWord(_ sequence: inout Sequence, _ round: Int, thumb: Bool) -> UInt32 {
        let random = sequence.next()
        let condition: UInt32 = random & 7 == 0 ? ((random >> 4) % 15) << 28 : 0xE000_0000
        let rt = (random >> 8 & 0xF) << 12
        let crn = random >> 12 & 0xF, crm = random >> 16 & 0xF, opc2 = random >> 20 & 7, load = random >> 23 & 1
        let spsr = (random >> 22 & 1) << 22, mask = (random >> 16 & 0xF) << 16
        if thumb { return (rt | 0x0F10 | opc2 << 5 | crm) << 16 | (0xEE00 | load << 4 | crn) }
        // exception returns: movs/subs pc with any data processing op, and ldm with the caret and pc in the list
        let operation = (random >> 4 & 0xF) << 21, rn = (random >> 12 & 0xF) << 16
        switch round % 11 {
        case 10: return condition | 0x0840_0000 | (random >> 20 & 1) << 24 | (random >> 21 & 1) << 23 | (random >> 22 & 1) << 21 | (random >> 23 & 1) << 20 | rn | (random & 0x7FFF)
        case 7: return condition | 0x0010_F000 | operation | rn | (random & 0xFFF)
        case 8: return condition | 0x0850_8000 | (random >> 20 & 1) << 24 | (random >> 21 & 1) << 23 | (random >> 22 & 1) << 21 | rn | (random & 0x7FFF)
        case 9: return condition | 0x0250_F000 | (random >> 4 & 0xF) << 21 | rn | (random & 0xFFF)
        case 0: return condition | 0x010F_0000 | rt | spsr
        case 1: return condition | 0x0120_F000 | mask | spsr | (random & 0xF)
        case 2: return condition | 0x0320_F000 | mask | spsr | (random >> 24 & 0xF) << 8 | (random & 0xFF)
        case 3: return 0xF100_0000 | (2 + (random >> 3 & 1)) << 18 | (random >> 5 & 1) << 17 | (random >> 6 & 7) << 6 | (random >> 9 & 0x1F)
        case 4: return condition | 0x0E00_0F10 | load << 20 | crn << 16 | rt | opc2 << 5 | crm
        case 5: return condition | (load == 1 ? 0x0EF8_0A10 : 0x0EE8_0A10) | rt
        default: return condition | 0x0400_0000 | (random >> 20 & 0x1F) << 20 | (random >> 12 & 0xF) << 16 | rt | (random & 0xFFF)
        }
    }

    private func check(thumb: Bool, privileged: Bool, samples: Int, seed: UInt64, interpretedAtLeast: Int = 0, mmu: Bool = false) throws {
        let baseline = try collect(blocks: false, interpreter: false, thumb: thumb, privileged: privileged, samples: samples, seed: seed, mmu: mmu).failures
        XCTAssertLessThan(baseline.count, samples / 10, "the harness differs from the reference on too many samples to mean anything")
        for (blocks, interpreter) in [(true, false), (false, true), (true, true)] {
            let result = try collect(blocks: blocks, interpreter: interpreter, thumb: thumb, privileged: privileged, samples: samples, seed: seed, mmu: mmu)
            let added = result.failures.filter { baseline[$0.key] == nil }.sorted { $0.key < $1.key }.map(\.value)
            XCTAssertTrue(added.isEmpty, "\(added.count) new differences, rust blocks \(blocks), rust interpreter \(interpreter):\n" + added.prefix(12).joined(separator: "\n"))
            // without this a rust interpreter that never runs would pass for ever
            if interpreter && privileged { XCTAssertGreaterThan(result.interpreted, interpretedAtLeast, "the corpus must reach the rust interpreter") }
        }
    }

    /// a report run times the interpreter. it used to switch the rust interpreter off, so the report measured a path the
    /// unmeasured run does not take. the same samples must end the same and the rust interpreter must run
    func testAMeasuredRunKeepsTheRustInterpreterAndTalliesByKind() throws {
        let seed: UInt64 = 0x2545_F491_4F6C_DD1D
        let baseline = try collect(blocks: false, interpreter: false, thumb: false, privileged: true, samples: 2000, seed: seed).failures
        let plain = try collect(blocks: true, interpreter: true, thumb: false, privileged: true, samples: 2000, seed: seed)
        let measured = try collect(blocks: true, interpreter: true, thumb: false, privileged: true, samples: 2000, seed: seed, measured: true)
        XCTAssertTrue(measured.failures.filter { baseline[$0.key] == nil }.isEmpty, "a measured run differs from the reference")
        XCTAssertGreaterThan(measured.interpreted, 100, "the measured run never reached the rust interpreter")
        XCTAssertEqual(measured.interpreted, plain.interpreted, "the rust interpreter takes the same instructions measured or not")
        XCTAssertTrue(plain.table.isEmpty, "an unmeasured run keeps no tally")
        XCTAssertFalse(measured.table.isEmpty, "a measured run tallies the interpreted instructions")
        let calls = measured.table.compactMap { Int($0.split(separator: "\t").first ?? "") }
        XCTAssertEqual(calls, calls.sorted(by: >), "the most frequent kind comes first")
        XCTAssertTrue(measured.table.contains { $0.contains("in place ") }, measured.table.joined(separator: "\n"))
    }

    /// a class of encodings: random words with the fixed bits set. thumb words are the first halfword in the low half
    private struct Class {
        let name: String
        let value: UInt32, mask: UInt32
        var fix: ((UInt32) -> UInt32)? = nil
    }

    /// every class the rust compiler takes, a few hundred random members each against the reference: no difference the
    /// swift paths do not have, and rust must make a fair share of the blocks or the class is not tested at all
    private func checkClasses(_ classes: [Class], thumb: Bool, seed: UInt64, samples: Int = 400) throws {
        for (index, c) in classes.enumerated() {
            let generate: (inout Sequence) -> UInt32 = { sequence in
                var word = (sequence.next() & ~c.mask) | c.value
                if !thumb { word = (word & 0x0FFF_FFFF) | 0xE000_0000 }
                return c.fix?(word) ?? word
            }
            let classSeed = seed &+ UInt64(index) &* 0x9E37_79B9
            let baseline = try collect(blocks: false, interpreter: false, thumb: thumb, privileged: false, samples: samples, seed: classSeed,
                                       generate: generate, mmu: true).failures
            // the rust interpreter also runs these for swift blocks, for what the swift translators leave to it
            for blocks in [true, false] {
                let result = try collect(blocks: blocks, interpreter: true, thumb: thumb, privileged: false, samples: samples, seed: classSeed,
                                         generate: generate, mmu: true)
                let added = result.failures.filter { baseline[$0.key] == nil }.sorted { $0.key < $1.key }.map(\.value)
                XCTAssertTrue(added.isEmpty, "\(c.name), rust blocks \(blocks): \(added.count) new differences:\n" + added.prefix(12).joined(separator: "\n"))
                if blocks { XCTAssertGreaterThan(result.rustBlocks, samples / 5, "\(c.name): rust made \(result.rustBlocks) of \(samples) blocks") }
            }
        }
    }

    private static func thumb32(_ name: String, _ first: UInt32, _ firstMask: UInt32, _ second: UInt32, _ secondMask: UInt32,
                                fix: ((UInt32) -> UInt32)? = nil) -> Class {
        Class(name: name, value: first | second << 16, mask: firstMask | secondMask << 16, fix: fix)
    }

    func testThumbClassesOfTheRustCompilerMatchTheReference() throws {
        let thumb16: [Class] = [
            Class(name: "data processing", value: 0x4000, mask: 0xFC00), Class(name: "high registers", value: 0x4400, mask: 0xFC00),
            Class(name: "literal", value: 0x4800, mask: 0xF800), Class(name: "register offset", value: 0x5000, mask: 0xF000),
            Class(name: "halfword", value: 0x8000, mask: 0xF000), Class(name: "sp relative", value: 0x9000, mask: 0xF000),
            Class(name: "adr and add sp", value: 0xA000, mask: 0xF000), Class(name: "adjust sp", value: 0xB000, mask: 0xFF00),
            Class(name: "cbz", value: 0xB100, mask: 0xF500), Class(name: "extend", value: 0xB200, mask: 0xFF00),
            Class(name: "push", value: 0xB400, mask: 0xFE00), Class(name: "pop", value: 0xBC00, mask: 0xFE00),
            Class(name: "rev", value: 0xBA00, mask: 0xFF00), Class(name: "ldm and stm", value: 0xC000, mask: 0xF000),
            Class(name: "cps", value: 0xB660, mask: 0xFFE8),
        ]
        let same: (UInt32) -> UInt32 = { word in (word & ~0x000F_0000) | (word & 0xF) << 16 }
        let wide: [Class] = [
            Self.thumb32("bl", 0xF000, 0xF800, 0xD000, 0xD000), Self.thumb32("blx", 0xF000, 0xF800, 0xC000, 0xD001),
            Self.thumb32("b.w", 0xF000, 0xF800, 0x9000, 0xD000), Self.thumb32("bcc.w", 0xF000, 0xFB80, 0x8000, 0xD000),
            Self.thumb32("barriers", 0xF3BF, 0xFFFF, 0x8F40, 0xFFE0),
            Self.thumb32("modified immediate", 0xF000, 0xFA00, 0x0000, 0x8000),
            Self.thumb32("addw", 0xF200, 0xFBF0, 0x0000, 0x8000), Self.thumb32("subw", 0xF2A0, 0xFBF0, 0x0000, 0x8000),
            Self.thumb32("movw", 0xF240, 0xFBF0, 0x0000, 0x8000), Self.thumb32("movt", 0xF2C0, 0xFBF0, 0x0000, 0x8000),
            Self.thumb32("shifted register", 0xEA00, 0xFE00, 0x0000, 0x8000),
            Self.thumb32("load and store", 0xF800, 0xFE00, 0x0000, 0x0000),
            Self.thumb32("load and store imm12", 0xF880, 0xFE80, 0x0000, 0x0000),
            Self.thumb32("ldm and stm", 0xE800, 0xFE40, 0x0000, 0x2000),
            Self.thumb32("ldrd and strd", 0xE940, 0xFF40, 0x0000, 0x0000),
            Self.thumb32("shift by register", 0xFA00, 0xFF80, 0xF000, 0xF0F0),
            Self.thumb32("extend", 0xFA0F, 0xFF8F, 0xF080, 0xF0C0),
            Self.thumb32("rev and clz", 0xFA90, 0xFFD0, 0xF080, 0xF0C0, fix: same),
            Self.thumb32("mul", 0xFB00, 0xFFF0, 0xF000, 0xF0F0),
            Self.thumb32("bitfield", 0xF340, 0xFF70, 0x0000, 0x8020),
        ]
        try checkClasses(thumb16 + wide, thumb: true, seed: 0x3C6E_F372_FE94_F82B)
    }

    func testArmClassesOfTheRustCompilerMatchTheReference() throws {
        try checkClasses([
            Class(name: "register offset", value: 0x0600_0000, mask: 0x0E00_0010),
            Class(name: "halfword and dual", value: 0x0000_0090, mask: 0x0E00_0090, fix: { $0 & 0x60 == 0 ? $0 | 0x20 : $0 }),
            Class(name: "ldm and stm", value: 0x0800_0000, mask: 0x0E40_0000),
            Class(name: "extend", value: 0x068F_0070, mask: 0x0F8F_03F0, fix: { $0 & 0x0020_0000 == 0 ? $0 | 0x0020_0000 : $0 }),
            Class(name: "mrs spsr", value: 0x014F_0000, mask: 0x0FFF_0FFF),
            Class(name: "msr spsr", value: 0x0160_F000, mask: 0x0FF0_FFF0),
            Class(name: "cps", value: 0xF108_0000, mask: 0xFFF3_FE3F, fix: { word in (word & 0x0FFF_FFFF) | 0xF000_0000 }),
        ], thumb: false, seed: 0xA54F_F53A_5F1D_36F1)
    }

    /// a random thumb instruction for a sequence at `index` of `count`: data processing, immediates, loads and stores near
    /// sp, and conditional branches and cbz that only go forward inside the sequence or to its end
    private static func sequenceHalfwords(_ sequence: inout Sequence, index: Int, count: Int) -> [UInt16] {
        let random = sequence.next()
        let low = UInt16(truncatingIfNeeded: random)
        switch random >> 28 {
        case 0, 1: return [0x4000 | low & 0x03FF] // data processing on low registers
        case 2: return [0x1800 | low & 0x07FF] // add and sub, register or 3-bit immediate
        case 3: return [0x2000 | low & 0x1FFF] // mov, cmp, add, sub of an 8-bit immediate
        case 4: return [low & 0x17FF] // lsl and lsr by an immediate
        case 5: return [0x9000 | low & 0x0FFF & ~0x00C0] // ldr and str near sp, inside the data window
        case 6: return [0x4400 | low & 0x02FF & ~0x0080] // add and mov of low registers through the high register form
        case 7, 8:
            // b<c> to a later instruction of the sequence or its end, never al or the undefined forms
            let target = index + 1 + Int(random >> 8 & 0xFF) % (count - index)
            let condition = UInt16(random >> 16 & 0xF) % 14
            return [0xD000 | condition << 8 | UInt16(UInt8(bitPattern: Int8(target - index - 2)))]
        case 9 where index + 2 <= count:
            let target = index + 2 + Int(random >> 8 & 0xFF) % (count - index - 1)
            let offset = UInt16(target - index - 2) * 2
            return [0xB100 | UInt16(random >> 16 & 0x800) | (offset & 0x40) << 3 | (offset & 0x3E) << 2 | low & 7]
        case 10: return [0xF000 | UInt16(random >> 16 & 0x05EF), UInt16(random & 0x7FFF)] // modified immediate data processing
        case 11: return [0xEA00 | UInt16(random >> 16 & 0x01EF), UInt16(random & 0x7FF7)] // shifted register data processing
        // str into an earlier sample's code through r7: the write takes the slow path, inside an it block the deopt
        case 12: return [0x6000 | low & 0x07C7 | 7 << 3]
        default: return [0x4280 | low & 0x003F] // cmp of low registers, to give the branches flags
        }
    }

    /// an it instruction and the instructions it covers, none of them a branch
    private static func itGroup(_ sequence: inout Sequence, members: Int) -> [UInt16] {
        let random = sequence.next()
        let mask = UInt16(random & 0xF) & (0xF << (5 - members)) & 0xF | 1 << (4 - members)
        var group = [0xBF00 | UInt16(random >> 4 & 0xF) % 14 << 4 | mask]
        for _ in 0..<members {
            var member: [UInt16]
            repeat { member = sequenceHalfwords(&sequence, index: 0, count: 6) } while member[0] & 0xF000 == 0xD000 || member[0] & 0xF500 == 0xB100
            group += member
        }
        return group
    }

    func testForwardedALUResultSurvivesRRXAndSkippedWrite() throws {
        DBTEngine.rustBlockTranslation = true
        let memory = FlatPhysicalMemory(length: 65536)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        let words: [UInt32] = [
            0xE3A0_0003, // mov r0, #3
            0xE080_1000, // add r1, r0, r0
            0xE081_2060, // add r2, r1, r0, rrx
            0x03A0_2000, // moveq r2, #0
            0xE282_3001, // add r3, r2, #1
            0xEAFF_FFFE,
        ]
        for (index, word) in words.enumerated() {
            try memory.writeWord32(word, at: UInt32(index * 4))
        }
        for flags: UInt32 in [0, 0x2000_0000, 0x4000_0000] {
            cpu.cpsr.rawValue = 0xD3 | flags
            cpu.registers.pc = 0
            _ = dbt.run(budget: 5)
            XCTAssertEqual(cpu.registers[1], 6)
            XCTAssertEqual(cpu.registers[3], flags == 0 ? 8 : flags == 0x2000_0000 ? 0x8000_0008 : 1)
            XCTAssertEqual(cpu.cpsr.rawValue & 0xF000_0000, flags)
        }
        XCTAssertEqual(dbt.statistics.rustBlocksTranslated, 1)
    }

    /// sequences of six random thumb instructions as one block: the reference steps to the end, the dbt runs the block.
    /// conditional exits in the middle of a rust block and flags carried from one instruction to the next are what one
    /// instruction at a time does not reach
    func testThumbSequencesMatchTheReference() throws {
        for seed: UInt64 in [0x1F83_D9AB_FB41_BD6B, 0x5BE0_CD19_137E_2179, 0xCBBB_9D5D_C105_9ED8] { try checkSequences(seed: seed) }
    }

    private func checkSequences(seed: UInt64) throws {
        let samples = 600, count = 6, slot: UInt32 = 32
        var results: [[Int: String]] = []
        var rustBlocks = 0, compared = 0
        for blocks in [false, true] {
            DBTEngine.rustBlockTranslation = blocks
            DBTEngine.rustInterpreter = blocks
            let referenceMemory = FlatPhysicalMemory(length: 65536), compiledMemory = FlatPhysicalMemory(length: 65536)
            let reference = ARMv7CPU(memory: referenceMemory), compiled = ARMv7CPU(memory: compiledMemory)
            for cpu in [reference, compiled] {
                cpu.reset()
                cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: Self.tableBase)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
            }
            let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
            compiled.dbt = dbt
            var sequence = Sequence(state: seed)
            var failures: [Int: String] = [:]
            for sample in 0..<samples where UInt32(sample) * slot < codeBytes - slot {
                let address = UInt32(sample) * slot
                var halfwords: [UInt16] = []
                var index = 0
                // a third of the samples start with an it block
                if sequence.next() % 3 == 0 {
                    let members = 1 + Int(sequence.next() % 4)
                    halfwords = Self.itGroup(&sequence, members: members)
                    index = members + 1
                }
                while index < count { halfwords += Self.sequenceHalfwords(&sequence, index: index, count: count); index += 1 }
                // branch offsets count instructions, and a 32-bit one moves everything after it: rebuild with the real
                // addresses, dropping branches that would no longer land on an instruction of the sequence
                halfwords = Self.realign(halfwords, count: count)
                let end = address + UInt32(halfwords.count * 2)
                for memory in [referenceMemory, compiledMemory] {
                    for (offset, halfword) in halfwords.enumerated() { try memory.writeWord16(halfword, at: address + UInt32(offset * 2)) }
                    try memory.writeWord16(0xE7FE, at: end)
                    try memory.writeWord32(0xC02, at: Self.tableBase)
                }
                reference.flushTLB(); compiled.flushTLB()
                var data = Sequence(state: seed ^ UInt64(sample) &* 0x9E37_79B9_7F4A_7C15 | 1)
                try fill(referenceMemory, &data)
                data = Sequence(state: seed ^ UInt64(sample) &* 0x9E37_79B9_7F4A_7C15 | 1)
                try fill(compiledMemory, &data)
                var state = Sequence(state: seed &+ UInt64(sample) &* 0xD1B5_4A32_D192_ED03 | 1)
                let flags = (state.next() & 0xF) << 28
                for cpu in [reference, compiled] {
                    cpu.cpsr.rawValue = 0xD3 | flags | 0x20
                    cpu.registers.pc = address
                    cpu.retiredInstructionCount = 0
                    cpu.lastError = nil
                    cpu.itState = 0
                }
                for index in 0..<15 {
                    let value = state.next()
                    let register = index == 13 ? dataBase + 0x400 + (value & 0x3FC) : index == 7 ? 0x100 + (value & 0xFC)
                        : (index % 2 == 0 ? dataBase + (value & (dataBytes - 1) & ~3) : value)
                    reference.registers[index] = register
                    compiled.registers[index] = register
                }
                var steps = 0
                while reference.registers.pc != end && steps < 2 * count && reference.lastError == nil { reference.step(); steps += 1 }
                // an exception leaves for vectors that hold no code of the sample, one instruction at a time covers those
                guard reference.registers.pc == end else { continue }
                if blocks { compared += 1 }
                // one entry ends at the first exit that is not linked yet: go on as the cpu's run loop does
                var entries = 0
                while compiled.registers.pc != end && compiled.retiredInstructionCount < UInt64(steps) && entries < 4 * count {
                    entries += 1
                    // inside an it block the cpu interprets, as its run loop does after a deopt there
                    if compiled.itState != 0 || dbt.run(budget: UInt64(steps) - compiled.retiredInstructionCount) != .ran { compiled.step() }
                }
                var difference: String?
                if compiled.registers.pc != reference.registers.pc { difference = String(format: "pc %08x, wanted %08x", compiled.registers.pc, reference.registers.pc) }
                else if compiled.cpsr.rawValue != reference.cpsr.rawValue { difference = String(format: "cpsr %08x, wanted %08x", compiled.cpsr.rawValue, reference.cpsr.rawValue) }
                else if let index = (0..<15).first(where: { compiled.registers[$0] != reference.registers[$0] }) {
                    difference = String(format: "r%d %08x, wanted %08x", index, compiled.registers[index], reference.registers[index])
                } else {
                    for offset in stride(from: dataBase, to: dataBase + dataBytes, by: 4)
                    where try compiledMemory.readWord32(at: offset) != referenceMemory.readWord32(at: offset) {
                        difference = String(format: "memory at %08x", offset)
                        break
                    }
                }
                if let difference {
                    failures[sample] = halfwords.map { String(format: "%04x", $0) }.joined(separator: " ") + ": " + difference
                }
            }
            results.append(failures)
            if blocks { rustBlocks = dbt.statistics.rustBlocksTranslated }
        }
        let added = results[1].filter { results[0][$0.key] == nil }.sorted { $0.key < $1.key }.map(\.value)
        XCTAssertLessThan(results[0].count, samples / 10, "the swift paths differ from the reference on too many sequences:\n" + results[0].values.sorted().prefix(12).joined(separator: "\n"))
        XCTAssertTrue(added.isEmpty, "\(added.count) new differences:\n" + added.prefix(12).joined(separator: "\n"))
        XCTAssertGreaterThan(rustBlocks, samples / 3, "rust made \(rustBlocks) blocks for \(samples) sequences")
        XCTAssertGreaterThan(compared, samples / 2, "only \(compared) of \(samples) sequences ran to their end")
    }

    /// the halfwords with every b<c> and cbz pointed again at the instruction it was meant for, counted in instructions
    /// from the start: an encoded offset counts halfwords, and a 32-bit instruction before the target is two of them
    private static func realign(_ halfwords: [UInt16], count: Int) -> [UInt16] {
        var starts: [Int] = [], index = 0
        while index < halfwords.count {
            starts.append(index)
            index += halfwords[index] >> 11 >= 0x1D ? 2 : 1
        }
        starts.append(halfwords.count)
        var result = halfwords
        for (instruction, start) in starts.dropLast().enumerated() {
            let halfword = halfwords[start]
            if halfword & 0xF000 == 0xD000 {
                let target = min(instruction + 2 + Int(Int8(bitPattern: UInt8(halfword & 0xFF))), starts.count - 1)
                result[start] = halfword & 0xFF00 | UInt16(UInt8(bitPattern: Int8(clamping: starts[max(target, instruction + 1)] - start - 2)))
            } else if halfword & 0xF500 == 0xB100 {
                let offset = Int((halfword >> 3 & 0x1F) << 1 | (halfword >> 9 & 1) << 6) / 2
                let target = max(min(instruction + 2 + offset, starts.count - 1), instruction + 1)
                let distance = (starts[target] - start - 2) * 2
                result[start] = distance < 0 ? 0xBF00 : halfword & 0xF807 | UInt16(distance & 0x40) << 3 | UInt16(distance & 0x3E) << 2
            }
        }
        return result
    }

    func testArmRustPathsAddNoDifferenceToTheReferenceBaseline() throws {
        try check(thumb: false, privileged: false, samples: 2000, seed: 0x9E37_79B9_7F4A_7C15)
    }

    func testArmPrivilegedFormsOfTheRustInterpreterAddNoDifference() throws {
        try check(thumb: false, privileged: true, samples: 2000, seed: 0x2545_F491_4F6C_DD1D, interpretedAtLeast: 100)
    }

    func testThumbRustPathsAddNoDifferenceToTheReferenceBaseline() throws {
        try check(thumb: true, privileged: false, samples: 2000, seed: 0xD1B5_4A32_D192_ED03)
    }

    func testArmRustPathsAddNoDifferenceWithTheMMUOn() throws {
        try check(thumb: false, privileged: false, samples: 2000, seed: 0x510E_527F_ADE6_82D1, mmu: true)
    }

    func testThumbRustPathsAddNoDifferenceWithTheMMUOn() throws {
        try check(thumb: true, privileged: false, samples: 2000, seed: 0x9B05_688C_2B3E_6C1F, mmu: true)
    }

    func testThumbCoprocessorMovesOfTheRustInterpreterAddNoDifference() throws {
        try check(thumb: true, privileged: true, samples: 2000, seed: 0x6A09_E667_F3BC_C909)
    }
}
