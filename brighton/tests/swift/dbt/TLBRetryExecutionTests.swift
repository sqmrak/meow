import XCTest
@testable import BrightonEngine

final class TLBRetryExecutionTests: XCTestCase {
    func testBankSwitchAndSparsePageInvalidation() throws {
        let memory = FlatPhysicalMemory(length: 1 << 20)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 1 << 20)
        try memory.writeWord32(0xE591_0000, at: 0)
        try memory.writeWord32(0xEAFF_FFFE, at: 4)
        try memory.writeWord32(0xEE08_2F37, at: 8) // invalidate by MVA
        try memory.writeWord32(0xC02, at: 0x4000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: 0x4000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        cpu.registers[1] = 0x2000
        cpu.registers[2] = 0x2000
        var slots = [Int]()
        for asid: UInt32 in [0, 63, 64, 127, 128, 191, 192, 255] {
            cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 13, crm: 0, opc2: 1, value: asid)
            let index = Int(2 ^ ((asid &* 0x9E37_79B1) >> 20))
            for bank in [0, 1, 1, 0] {
                cpu.cpsr.rawValue = bank == 0 ? 0xD3 : 0xD0
                cpu.registers.pc = 0
                _ = dbt.run(budget: 1)
                let slot = bank * ARMv7CPU.tlbEntries + index
                XCTAssertEqual(cpu.tlbTags[slot], 0x2000 | cpu.tlbTagContext)
                slots.append(slot)
            }
        }
        let generation = cpu.tlbGeneration
        cpu.registers.pc = 8
        cpu.step()
        XCTAssertEqual(cpu.tlbGeneration, generation + 1)
        for slot in slots { XCTAssertEqual(cpu.tlbTags[slot], 0) }
    }

    func testGeneratedLoadAndStoreRetryMissWithoutInterpreter() throws {
        let savedAsync = DBTEngine.asyncTranslation, savedRefill = DBTEngine.rustTLBRefill
        DBTEngine.asyncTranslation = false
        DBTEngine.rustTLBRefill = true
        defer {
            DBTEngine.asyncTranslation = savedAsync
            DBTEngine.rustTLBRefill = savedRefill
        }
        let base: UInt32 = 0x4000_0000
        for thumb in [false, true] {
            for store in [false, true] {
                let memory = FlatPhysicalMemory(length: 1 << 20, baseAddress: base)
                if thumb {
                    try memory.writeWord16(store ? 0x6008 : 0x6808, at: base)
                    try memory.writeWord16(0xE7FE, at: base + 2)
                } else {
                    try memory.writeWord32(store ? 0xE581_0000 : 0xE591_0000, at: base)
                    try memory.writeWord32(0xEAFF_FFFE, at: base + 4)
                }
                try memory.writeWord32(base | 0xC02, at: base + 0x4000)
                try memory.writeWord32(0x1234_5678, at: base + 0x2000)
                let cpu = ARMv7CPU(memory: memory)
                cpu.reset()
                cpu.linearMap = (virtualBase: 0, physicalBase: base, length: 1 << 20)
                cpu.cpsr.rawValue = 0xA000_00D3 | (thumb ? 0x20 : 0)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: base + 0x4000)
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
                cpu.registers[0] = 0xDEAD_BEEF
                cpu.registers[1] = 0x2000
                let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
                cpu.dbt = dbt
                _ = dbt.run(budget: 1)
                XCTAssertNil(cpu.lastError)
                XCTAssertEqual(cpu.registers[0], store ? 0xDEAD_BEEF : 0x1234_5678)
                XCTAssertEqual(try memory.readWord32(at: base + 0x2000), store ? 0xDEAD_BEEF : 0x1234_5678)
                XCTAssertEqual(cpu.cpsr.rawValue, 0xA000_00D3 | (thumb ? 0x20 : 0))
                XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
                XCTAssertEqual(dbt.refillCounts.refilled, 1)
                XCTAssertEqual(dbt.refillCounts.declined, 0)
            }
        }
    }
}
