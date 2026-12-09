import XCTest
@testable import BrightonEngine

final class TLBRetryExecutionTests: XCTestCase {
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
