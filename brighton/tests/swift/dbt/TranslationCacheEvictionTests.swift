import XCTest
@testable import BrightonEngine

final class TranslationCacheEvictionTests: XCTestCase {
    func testCollidingIndirectTargetsStayNativeUntilInvalidated() throws {
        let memory = FlatPhysicalMemory(length: 1 << 20)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 1 << 20)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: 0xC0000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        try memory.writeWord32(0xC02, at: 0xC0000)
        // both branch targets hash to zero, BX prevents direct block linking
        cpu.registers[0] = 0x40008
        cpu.registers[1] = 0
        try memory.writeWord32(0xE12F_FF10, at: 0)
        try memory.writeWord32(0xE12F_FF11, at: 0x40008)
        for pc: UInt32 in [0, 0x40008] {
            cpu.registers.pc = pc
            _ = dbt.run(budget: 1)
        }
        let exits = dbt.statistics.exitReasons[3]
        let retired = cpu.retiredInstructionCount
        _ = dbt.run(budget: 1000)
        XCTAssertEqual(cpu.retiredInstructionCount, retired + 1000)
        XCTAssertEqual(dbt.statistics.exitReasons[3], exits)
        try memory.writeWord32(0xE3A0_202A, at: 0)
        try memory.writeWord32(0xEAFF_FFFE, at: 4)
        dbt.codeWasWritten(physicalPage: 0)
        cpu.registers.pc = 0x40008
        _ = dbt.run(budget: 10)
        XCTAssertEqual(cpu.registers.pc, 0)
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers[2], 42)
    }

    func testEvictionKeepsOtherChunksAndNeverResetsTheTLB() throws {
        let previous = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
        defer { DBTEngine.asyncTranslation = previous }
        let memory = FlatPhysicalMemory(length: 1 << 20)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 1 << 20)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu, cacheBytes: 1 << 20))
        cpu.dbt = dbt
        let tlbFlushes = cpu.tlbFlushes
        var last: UInt32 = 0
        for index in 0..<24000 {
            let address = UInt32(index * 16)
            try memory.writeWord32(0xE3A0_0000 | UInt32(index & 255), at: address)
            try memory.writeWord32(0xEAFF_FFFE, at: address + 4)
            cpu.registers.pc = address
            _ = dbt.run(budget: 1)
            XCTAssertEqual(cpu.registers[0], UInt32(index & 255))
            last = address
        }
        XCTAssertGreaterThan(dbt.statistics.cacheEvictions, 0)
        XCTAssertEqual(dbt.statistics.flushes, 0)
        XCTAssertEqual(cpu.tlbFlushes, tlbFlushes)
        let count = dbt.statistics.blocksTranslated
        cpu.registers.pc = last
        _ = dbt.run(budget: 1)
        XCTAssertEqual(dbt.statistics.blocksTranslated, count, "the newest chunk remains cached")
        cpu.registers.pc = 0
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(dbt.statistics.blocksTranslated, count + 1, "the reclaimed oldest block is compiled again")
    }

    func testReclaimedLinkSlotsCannotBePatchedByOldTargets() throws {
        let previous = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
        defer { DBTEngine.asyncTranslation = previous }
        let memory = FlatPhysicalMemory(length: 1 << 20)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 1 << 20)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu, cacheBytes: 1 << 20))
        cpu.dbt = dbt
        // same-page links use the normal execute TLB, with a real section mapping
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: 0xC0000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
        try memory.writeWord32(0xC02, at: 0xC0000)
        try memory.writeWord32(0xEA00_0000, at: 0)
        try memory.writeWord32(0xE3A0_0007, at: 8)
        try memory.writeWord32(0xEAFF_FFFE, at: 12)
        cpu.registers.pc = 8
        _ = dbt.run(budget: 1)
        for _ in 0..<8 {
            cpu.registers.pc = 0
            _ = dbt.run(budget: 4)
        }
        XCTAssertGreaterThan(dbt.statistics.links, 0)
        for index in 1..<24000 {
            let address = UInt32(0x1000 + index * 16)
            try memory.writeWord32(0xE3A0_0009, at: address)
            try memory.writeWord32(0xEAFF_FFFE, at: address + 4)
            cpu.registers.pc = address
            _ = dbt.run(budget: 1)
        }
        XCTAssertGreaterThan(dbt.statistics.cacheEvictions, 0)
        try cpu.writePhysical32(0xE3A0_000B, 8)
        cpu.registers.pc = 0
        for _ in 0..<4 { _ = dbt.run(budget: 4) }
        XCTAssertEqual(cpu.registers[0], 11)
        XCTAssertNil(cpu.lastError)
    }

    func testSelfModifyingStoreLeavesBeforeRunningReplacedCode() throws {
        let previous = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
        defer { DBTEngine.asyncTranslation = previous }
        let memory = FlatPhysicalMemory(length: 65536)
        try memory.writeWord32(0xE581_0000, at: 0)
        try memory.writeWord32(0xE3A0_2007, at: 4)
        try memory.writeWord32(0xEAFF_FFFE, at: 8)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        cpu.registers[0] = 0xE3A0_2009
        cpu.registers[1] = 4
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers.pc, 4)
        XCTAssertEqual(cpu.registers[2], 0)
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers[2], 9)
        XCTAssertEqual(dbt.statistics.pagesInvalidated, 1)
    }

    func testRepeatedCodeWritesKeepPageIndexesBoundedAcrossWraps() throws {
        let previous = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
        defer { DBTEngine.asyncTranslation = previous }
        let memory = FlatPhysicalMemory(length: 65536)
        try memory.writeWord32(0xEAFF_FFFE, at: 4)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu, cacheBytes: 1 << 20))
        cpu.dbt = dbt
        for index in 0..<24000 {
            try cpu.writePhysical32(0xE3A0_0000 | UInt32(index & 255), 0)
            cpu.registers.pc = 0
            _ = dbt.run(budget: 1)
            XCTAssertEqual(cpu.registers[0], UInt32(index & 255))
        }
        XCTAssertGreaterThan(dbt.statistics.cacheEvictions, 0)
        XCTAssertEqual(dbt.statistics.flushes, 0)
        // inspect bookkeeping without exposing private index storage in the engine api
        let indexes = try XCTUnwrap(Mirror(reflecting: dbt).children.first { $0.label == "keysByVirtualPage" }?.value as? [UInt32: [UInt64]])
        XCTAssertLessThan(indexes.values.reduce(0) { $0 + $1.count }, 2000)
    }

    func testUntranslatedCodeWritesDoNotAccumulatePageIndexes() throws {
        let previous = DBTEngine.asyncTranslation
        DBTEngine.asyncTranslation = false
        defer { DBTEngine.asyncTranslation = previous }
        let memory = FlatPhysicalMemory(length: 65536)
        try memory.writeWord16(0x0F10, at: 4)
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
        cpu.cpsr.rawValue = 0xF3
        let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
        cpu.dbt = dbt
        for _ in 0..<2000 {
            // it eq followed by an address-space write cannot be translated as a group
            try cpu.writePhysical32(0xEE02_BF08, 0)
            cpu.registers.pc = 0
            if case .notTranslated = dbt.run(budget: 1) {} else { XCTFail("expected an untranslated IT group") }
        }
        XCTAssertEqual(dbt.statistics.blocksTranslated, 0)
        XCTAssertEqual(dbt.statistics.pagesInvalidated, 1999)
        let indexes = try XCTUnwrap(Mirror(reflecting: dbt).children.first { $0.label == "keysByVirtualPage" }?.value as? [UInt32: [UInt64]])
        XCTAssertEqual(indexes.values.reduce(0) { $0 + $1.count }, 1)
        try cpu.writePhysical32(0xE7FE_2107, 0)
        cpu.registers.pc = 0
        _ = dbt.run(budget: 1)
        XCTAssertEqual(cpu.registers[1], 7)
        XCTAssertEqual(dbt.statistics.blocksTranslated, 1)
    }
}
