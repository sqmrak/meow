import XCTest
@testable import BrightonEngine

final class PrivilegedTranslationTests: XCTestCase {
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

    private func pair(_ program: [UInt32], control: UInt32 = 0xD3) throws -> (ARMv7CPU, ARMv7CPU, DBTEngine) {
        let memory = FlatPhysicalMemory(length: 65536)
        for (index, word) in (program + [0xEAFF_FFFE]).enumerated() {
            try memory.writeWord32(word, at: UInt32(index * 4))
        }
        let reference = ARMv7CPU(memory: memory), compiled = ARMv7CPU(memory: memory)
        for cpu in [reference, compiled] {
            cpu.reset()
            cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
            cpu.cpsr.rawValue = control
        }
        let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
        compiled.dbt = dbt
        return (reference, compiled, dbt)
    }

    func testMSRByteMasksConditionsAndRegisterSourcesMatchInterpreter() throws {
        for mask: UInt32 in [0, 1, 2, 4, 8, 9, 15] {
            for condition: UInt32 in [0, 1, 14] {
                for value: UInt32 in [0xD3, 0x13, 0xF800_00D3, 0x000F_02D3, 0xFFFF_FFFF] {
                    let (reference, compiled, dbt) = try pair([condition << 28 | 0x0120_F000 | mask << 16])
                    for cpu in [reference, compiled] { cpu.registers[0] = value }
                    reference.step()
                    _ = dbt.run(budget: 1)
                    XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue, "mask \(mask), condition \(condition), value \(value)")
                    XCTAssertEqual(compiled.registers.sp, reference.registers.sp)
                    XCTAssertEqual(compiled.registers.lr, reference.registers.lr)
                    XCTAssertEqual(compiled.lastError, reference.lastError)
                }
            }
        }
    }

    func testMSRImmediateAndSameModeControlAvoidInterpreter() throws {
        for (word, value): (UInt32, UInt32) in [(0xE328_F20F, 0), (0xE121_F000, 0x13), (0xE121_F000, 0xD3), (0xE124_F000, 0x000F_0000)] {
            let (reference, compiled, dbt) = try pair([word])
            for cpu in [reference, compiled] { cpu.registers[0] = value }
            reference.step()
            _ = dbt.run(budget: 1)
            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
            XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
        }
    }

    /// a mode change needs the interpreter's banking, an spsr write goes to the current mode's bank in translated code
    func testMSRModeChangeKeepsInterpreterBankingAndSPSRIsTranslated() throws {
        for word: UInt32 in [0xE121_F000, 0xE16F_F000] {
            let (reference, compiled, dbt) = try pair([word])
            for cpu in [reference, compiled] {
                cpu.registers[0] = 0xD2
                cpu.registers.sp = 0x1234
                cpu.registers.lr = 0x5678
            }
            reference.step()
            _ = dbt.run(budget: 1)
            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
            XCTAssertEqual(compiled.registers.sp, reference.registers.sp)
            XCTAssertEqual(compiled.registers.lr, reference.registers.lr)
            XCTAssertEqual(compiled.savedProgramStatus(forModeBits: 0x13), reference.savedProgramStatus(forModeBits: 0x13))
            XCTAssertEqual(dbt.statistics.interpretedInPlace, word == 0xE16F_F000 ? 0 : 1)
        }
    }

    /// cpsie leaves the block at once: an interrupt it unmasks is taken before the next instruction runs
    func testCPSIELeavesBeforeTheNextInstructionWhenAnInterruptWaits() throws {
        // an irq waits, a fiq waits that cpsie i leaves masked, nothing waits
        for (irq, fiq) in [(true, false), (false, true), (false, false)] {
            let waiting = irq
            // cpsie i; mov r0, #1; then b . from `pair`
            let (_, compiled, dbt) = try pair([0xF108_0080, 0xE3A0_0001])
            compiled.irqAsserted = irq
            compiled.fiqAsserted = fiq
            _ = dbt.run(budget: 64)
            XCTAssertEqual(compiled.cpsr.rawValue & 0x80, 0, "cpsie cleared I")
            if waiting {
                XCTAssertEqual(compiled.registers.pc, 4)
                XCTAssertEqual(compiled.registers[0], 0, "the mov after cpsie must wait for the interrupt")
                XCTAssertEqual(compiled.retiredInstructionCount, 1)
            } else {
                XCTAssertEqual(compiled.registers[0], 1)
            }
        }
    }

    func testMSRUnmaskExitSurvivesRemaskingAndInterpreterCall() throws {
        // msr CPSR_c; cpsid i; mrc CONTEXTIDR; b back to msr
        let (_, compiled, dbt) = try pair([0xE121_F000, 0xF10C_0080, 0xEE1D_2F30, 0xEAFF_FFFB])
        for _ in 0..<2 {
            compiled.registers.pc = 0
            compiled.registers[0] = 0x13
            compiled.cpsr.rawValue = 0xD3
            compiled.retiredInstructionCount = 0
            _ = dbt.run(budget: 64)
            XCTAssertEqual(compiled.retiredInstructionCount, 4)
            XCTAssertEqual(compiled.registers.pc, 0)
            XCTAssertEqual(compiled.cpsr.rawValue, 0x93)
        }
        XCTAssertEqual(dbt.statistics.interpretedInPlace, 2)
    }

    func testFPEXCReadWhileDisabledAndEnabledMatchesInterpreter() throws {
        for control: UInt32 in [0xD3, 0x10] {
            for fpexc: UInt32 in [0, 0x4000_0000] {
                let (reference, compiled, dbt) = try pair([0xEEF8_0A10], control: control)
                for cpu in [reference, compiled] { cpu.fpexc = fpexc }
                reference.step()
                _ = dbt.run(budget: 1)
                XCTAssertEqual(compiled.registers[0], reference.registers[0])
                XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
                XCTAssertEqual(compiled.lastError, reference.lastError)
                XCTAssertEqual(dbt.statistics.interpretedInPlace, control == 0x10 ? 1 : 0)
            }
        }
    }

    func testCP15AddressSpaceAndThreadWritesMatchInterpreter() throws {
        for (crn, opc2) in [(2, 0), (2, 2), (13, 1), (13, 2), (13, 3), (13, 4)] {
            let word: UInt32 = 0xEE00_0F10 | UInt32(crn) << 16 | UInt32(opc2) << 5
            let (reference, compiled, dbt) = try pair([word])
            for cpu in [reference, compiled] {
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 1, value: 0x4000_4000)
                cpu.registers[0] = 0x4000_8001
            }
            reference.step()
            _ = dbt.run(budget: 1)
            XCTAssertEqual(compiled.cp15.read(coprocessor: 15, opc1: 0, crn: crn, crm: 0, opc2: opc2), reference.cp15.read(coprocessor: 15, opc1: 0, crn: crn, crm: 0, opc2: opc2))
            XCTAssertEqual(compiled.cp15.userTTBR0, reference.cp15.userTTBR0)
            XCTAssertEqual(compiled.cp15.userTTBCR, reference.cp15.userTTBCR)
            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
            XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
        }
    }

    func testThreadWriteIsVisibleToTranslatedReadAndInterpretedInstruction() throws {
        // mcr TPIDRURW; mrc TPIDRURW; mrc CONTEXTIDR (interpreted)
        let (reference, compiled, dbt) = try pair([0xEE0D_0F50, 0xEE1D_1F50, 0xEE1D_2F30])
        for cpu in [reference, compiled] { cpu.registers[0] = 0xDEAD_BEEF }
        for _ in 0..<3 { reference.step() }
        _ = dbt.run(budget: 3)
        XCTAssertEqual(compiled.registers[1], reference.registers[1])
        XCTAssertEqual(compiled.registers[2], reference.registers[2])
        XCTAssertEqual(compiled.cp15.threadIDs.0, reference.cp15.threadIDs.0)
        XCTAssertEqual(dbt.statistics.interpretedInPlace, 1)
    }

    func testAddressSpaceWriteResumesWithTheNewInstructionMapping() throws {
        let base: UInt32 = 0x4000_0000
        let memory = FlatPhysicalMemory(length: 2 << 20, baseAddress: base)
        let oldTable = base + 0x4000, newTable = base + 0x8000
        // each address space maps virtual page zero to a different physical page
        try memory.writeWord32(base + 0x10000 | 1, at: oldTable)
        try memory.writeWord32(base + 0x10400 | 1, at: newTable)
        try memory.writeWord32(base | 0x32, at: base + 0x10000)
        try memory.writeWord32(base + 0x1000 | 0x32, at: base + 0x10400)
        for page in [base, base + 0x1000] {
            try memory.writeWord32(0xEE02_0F10, at: page)
            try memory.writeWord32(0xEE0D_1F30, at: page + 4)
            try memory.writeWord32(page == base ? 0xE3A0_2007 : 0xE3A0_2009, at: page + 8)
            try memory.writeWord32(0xEAFF_FFFE, at: page + 12)
        }
        let reference = ARMv7CPU(memory: memory), compiled = ARMv7CPU(memory: memory)
        for cpu in [reference, compiled] {
            cpu.reset()
            cpu.linearMap = (virtualBase: 0, physicalBase: base, length: 2 << 20)
            cpu.cpsr.rawValue = 0xD3
            cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
            cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: oldTable)
            cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
            cpu.registers[0] = newTable
            cpu.registers[1] = 1
        }
        let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
        compiled.dbt = dbt
        for _ in 0..<3 {
            reference.step()
            _ = dbt.run(budget: 1)
        }
        XCTAssertNil(compiled.lastError)
        XCTAssertEqual(reference.registers[2], 9)
        XCTAssertEqual(compiled.registers[2], reference.registers[2])
        XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
    }

    func testThumbCP15WritesAndFPEXCReadMatchInterpreter() throws {
        for word: UInt32 in [0xEE02_0F10, 0xEE02_0F50, 0xEE0D_0F30, 0xEE0D_0F50, 0xEEF8_0A10] {
            let memory = FlatPhysicalMemory(length: 65536)
            try memory.writeWord16(UInt16(word >> 16), at: 0)
            try memory.writeWord16(UInt16(truncatingIfNeeded: word), at: 2)
            try memory.writeWord16(0xE7FE, at: 4)
            let reference = ARMv7CPU(memory: memory), compiled = ARMv7CPU(memory: memory)
            for cpu in [reference, compiled] {
                cpu.reset()
                cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                cpu.cpsr.rawValue = 0xA000_00F3
                cpu.registers[0] = 0x4000_8001
                cpu.fpexc = 0
            }
            let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
            compiled.dbt = dbt
            reference.step()
            _ = dbt.run(budget: 1)
            XCTAssertEqual(compiled.registers[0], reference.registers[0])
            XCTAssertEqual(compiled.cp15.ttbr0, reference.cp15.ttbr0)
            XCTAssertEqual(compiled.cp15.ttbcr, reference.cp15.ttbcr)
            XCTAssertEqual(compiled.cp15.contextID, reference.cp15.contextID)
            XCTAssertEqual(compiled.cp15.threadIDs.0, reference.cp15.threadIDs.0)
            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
            XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
        }
    }

    func testThumbITAddressSpaceWritesStayInInterpreter() throws {
        for word: UInt32 in [0xEE02_0F10, 0xEE02_0F50, 0xEE0D_0F30] {
            for taken in [false, true] {
                let memory = FlatPhysicalMemory(length: 65536)
                try memory.writeWord16(0xBF08, at: 0) // it eq
                try memory.writeWord16(UInt16(word >> 16), at: 2)
                try memory.writeWord16(UInt16(truncatingIfNeeded: word), at: 4)
                try memory.writeWord16(0x2107, at: 6) // movs r1, #7
                try memory.writeWord16(0xE7FE, at: 8)
                let reference = ARMv7CPU(memory: memory), compiled = ARMv7CPU(memory: memory)
                for cpu in [reference, compiled] {
                    cpu.reset()
                    cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                    cpu.cpsr.rawValue = 0xF3 | (taken ? 0x4000_0000 : 0)
                    cpu.registers[0] = 0x4000_8001
                }
                let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
                compiled.dbt = dbt
                XCTAssertNil(dbt.inspectTranslation(virtual: 0, thumb: true))
                if case .notTranslated = dbt.run(budget: 3) {} else {
                    XCTFail("an IT address-space write must stay in the interpreter")
                }
                for _ in 0..<3 {
                    reference.step()
                    compiled.step()
                }
                XCTAssertEqual(compiled.cp15.ttbr0, reference.cp15.ttbr0)
                XCTAssertEqual(compiled.cp15.ttbcr, reference.cp15.ttbcr)
                XCTAssertEqual(compiled.cp15.contextID, reference.cp15.contextID)
                XCTAssertEqual(compiled.registers[1], 7)
                XCTAssertEqual(compiled.registers.pc, reference.registers.pc)
                XCTAssertEqual(compiled.itState, 0)
                XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
                XCTAssertEqual(compiled.lastError, reference.lastError)
            }
        }
    }
}
