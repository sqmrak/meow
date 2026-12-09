#if os(Linux) || os(Android)
import XCTest
import BrightonJIT
@testable import BrightonEngine

final class LinuxJITMemoryTests: XCTestCase {
    func testInvalidAllocationClearsOutputs() {
        for size in [0, Int.max] {
            var writable = UnsafeMutableRawPointer(bitPattern: 1)
            var mode = BrightonJITModeRWX
            XCTAssertNil(brighton_jit_allocate(size, &writable, &mode))
            XCTAssertNil(writable)
            XCTAssertEqual(mode, BrightonJITModeNone)
        }
    }

    func testMissingOutputsAreRejected() {
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        XCTAssertNil(brighton_jit_allocate(4096, nil, &mode))
        XCTAssertNil(brighton_jit_allocate(4096, &writable, nil))
    }

    #if arch(arm64)
    func testInvalidateMakesRewrittenCodeVisibleThroughTheExecuteAlias() throws {
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        let executable = try XCTUnwrap(brighton_jit_allocate(4096, &writable, &mode))
        let write = try XCTUnwrap(writable)
        defer { XCTAssertEqual(brighton_jit_release(executable, write, 4096), 0) }
        typealias Function = @convention(c) () -> UInt32
        // movz w0, #n; ret, rewritten in place across a cache line boundary of other patches
        for round in 0..<2000 {
            let value = UInt32(round & 0xFFFF)
            let words: [UInt32] = [0x5280_0000 | value << 5, 0xD65F_03C0]
            for (index, word) in words.enumerated() { (write + 56 + index * 4).storeBytes(of: word, as: UInt32.self) }
            brighton_jit_invalidate(executable + 56, write + 56, 8)
            XCTAssertEqual(unsafeBitCast(executable + 56, to: Function.self)(), value, "round \(round)")
        }
        brighton_jit_invalidate(executable, write, 0)
    }
    #endif

    func testAliasesShareWritesWithSeparatePermissions() throws {
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        let executable = try XCTUnwrap(brighton_jit_allocate(4097, &writable, &mode))
        let write = try XCTUnwrap(writable)
        defer { XCTAssertEqual(brighton_jit_release(executable, write, 4097), 0) }
        XCTAssertEqual(mode, BrightonJITModeDualMapped)
        XCTAssertNotEqual(executable, write)
        write.storeBytes(of: UInt32(0x12345678), as: UInt32.self)
        XCTAssertEqual(executable.load(as: UInt32.self), 0x12345678)
        (write + 4096).storeBytes(of: UInt8(0xAB), as: UInt8.self)
        XCTAssertEqual((executable + 4096).load(as: UInt8.self), 0xAB)

        #if os(Linux)
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/proc/self/maps"))
        defer { file.closeFile() }
        let maps = try XCTUnwrap(String(data: file.readDataToEndOfFile(), encoding: .utf8))
        for (pointer, expected) in [(write, "rw-s"), (executable, "r-xs")] {
            let address = UInt(bitPattern: pointer)
            let permissions = maps.split(separator: "\n").compactMap { line -> String? in
                let fields = line.split(separator: " ")
                let range = fields[0].split(separator: "-")
                guard let low = UInt(range[0], radix: 16), let high = UInt(range[1], radix: 16),
                      address >= low, address < high else { return nil }
                return String(fields[1])
            }
            XCTAssertEqual(permissions, [expected])
        }
        #endif
    }

    #if os(Linux)
    func testRepeatedAllocationDoesNotLeakMappingsOrDescriptors() throws {
        func mappingCount() throws -> Int {
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/proc/self/maps"))
            defer { file.closeFile() }
            let maps = try XCTUnwrap(String(data: file.readDataToEndOfFile(), encoding: .utf8))
            return maps.split(separator: "\n").filter { $0.contains("memfd:brighton-jit") }.count
        }
        let mappings = try mappingCount()
        let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count
        for _ in 0..<16 {
            var writable: UnsafeMutableRawPointer?
            var mode = BrightonJITModeNone
            let executable = try XCTUnwrap(brighton_jit_allocate(4096, &writable, &mode))
            XCTAssertEqual(brighton_jit_release(executable, writable, 4096), 0)
        }
        XCTAssertEqual(try mappingCount(), mappings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count, descriptors)
    }
    #endif

    #if arch(arm64)
    func testDBTPairedByteExtensionMatchesInterpreter() throws {
        for signed in [false, true] {
            for rotate in 0..<4 {
                for rn in [15, 0, 1, 2] {
                    for rd in [0, 1, 2] {
                        for source: UInt32 in [0, 0x807FFF01, 0xFF80FEFF, 0x12345678] {
                            let memory = FlatPhysicalMemory(length: 65536)
                            let first = UInt16(0xFA00 | (signed ? 0x20 : 0x30) | rn)
                            let second = UInt16(0xF080 | rd << 8 | rotate << 4 | 1)
                            try memory.writeWord16(first, at: 0)
                            try memory.writeWord16(second, at: 2)
                            try memory.writeWord16(0xE7FE, at: 4)
                            let reference = ARMv7CPU(memory: memory)
                            let compiled = ARMv7CPU(memory: memory)
                            for cpu in [reference, compiled] {
                                cpu.reset()
                                cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                                cpu.cpsr.thumbState = true
                                cpu.cpsr.negative = true
                                cpu.cpsr.carry = true
                                cpu.registers[0] = 0xFFFF_FFFF
                                cpu.registers[1] = source
                                cpu.registers[2] = 0x8000_7FFF
                            }
                            reference.step()
                            let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
                            compiled.dbt = dbt
                            _ = dbt.run(budget: 1)
                            XCTAssertNil(compiled.lastError)
                            XCTAssertEqual((0..<15).map { compiled.registers[$0] }, (0..<15).map { reference.registers[$0] })
                            XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
                            XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
                            XCTAssertEqual(dbt.statistics.notTranslatedThumb, 0)
                        }
                    }
                }
            }
        }
    }

    func testDBTUnsignedSaturatingByteSubtractMatchesInterpreter() throws {
        let values: [UInt32] = [0, 0xFFFF_FFFF, 0x0102_0304, 0x0403_0201, 0x80FF_007F, 0x7F00_FF80, 0x1234_5678, 0xFF00_FF00]
        for (rn, rm, rd) in [(0, 1, 2), (1, 0, 3), (2, 2, 4), (3, 4, 3), (0, 1, 0)] {
            for first in values {
                for second in values {
                    let memory = FlatPhysicalMemory(length: 65536)
                    try memory.writeWord32(0xE660_0FF0 | UInt32(rn) << 16 | UInt32(rd) << 12 | UInt32(rm), at: 0)
                    try memory.writeWord32(0xEAFF_FFFE, at: 4)
                    let reference = ARMv7CPU(memory: memory)
                    let compiled = ARMv7CPU(memory: memory)
                    for cpu in [reference, compiled] {
                        cpu.reset()
                        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                        cpu.cpsr.thumbState = false
                        cpu.cpsr.negative = true
                        cpu.cpsr.carry = true
                        for index in 0..<5 { cpu.registers[index] = 0xA5A5_0000 | UInt32(index) }
                        cpu.registers[rn] = first
                        cpu.registers[rm] = rn == rm ? first : second
                    }
                    reference.step()
                    let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
                    compiled.dbt = dbt
                    _ = dbt.run(budget: 1)
                    XCTAssertNil(compiled.lastError)
                    XCTAssertEqual((0..<15).map { compiled.registers[$0] }, (0..<15).map { reference.registers[$0] })
                    XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
                    XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
                    XCTAssertEqual(dbt.statistics.notTranslatedARM, 0)
                }
            }
        }
    }

    func testDBTMoveFromCPSRMatchesInterpreter() throws {
        // user, FIQ, IRQ, supervisor, abort, undefined and system modes, with the interrupt and abort masks, Q, GE and E bits
        let controls: [UInt32] = [0x10, 0x11 | 0xC0, 0x12 | 0x80, 0x13 | 0xC0, 0x13, 0x17 | 0x100, 0x1B | 0x40, 0x1F | 0x0A_0200, 0x13 | 0x0800_0000 | 0x000F_0000]
        for condition: UInt32 in [0xE, 0x0, 0x1, 0xB] {
            for rd in [0, 3, 12] {
                for flags in UInt32(0)..<16 {
                    for control in controls {
                        let memory = FlatPhysicalMemory(length: 65536)
                        try memory.writeWord32(condition << 28 | 0x010F_0000 | UInt32(rd) << 12, at: 0)
                        try memory.writeWord32(0xEAFF_FFFE, at: 4)
                        let reference = ARMv7CPU(memory: memory)
                        let compiled = ARMv7CPU(memory: memory)
                        for cpu in [reference, compiled] {
                            cpu.reset()
                            cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
                            cpu.cpsr.rawValue = flags << 28 | control
                            for index in 0..<13 { cpu.registers[index] = 0xA5A5_0000 | UInt32(index) }
                        }
                        reference.step()
                        let dbt = try XCTUnwrap(DBTEngine(cpu: compiled))
                        compiled.dbt = dbt
                        _ = dbt.run(budget: 1)
                        XCTAssertNil(compiled.lastError)
                        XCTAssertEqual((0..<15).map { compiled.registers[$0] }, (0..<15).map { reference.registers[$0] },
                                       "cond \(condition) rd \(rd) flags \(flags) control \(control)")
                        XCTAssertEqual(compiled.cpsr.rawValue, reference.cpsr.rawValue)
                        XCTAssertEqual(dbt.statistics.interpretedInPlace, 0)
                        XCTAssertEqual(dbt.statistics.notTranslatedARM, 0)
                    }
                }
            }
        }
    }

    func testGeneratedCodeCanBePatchedAndExecuted() throws {
        var writable: UnsafeMutableRawPointer?
        var mode = BrightonJITModeNone
        let executable = try XCTUnwrap(brighton_jit_allocate(4096, &writable, &mode))
        let write = try XCTUnwrap(writable)
        defer { XCTAssertEqual(brighton_jit_release(executable, write, 4096), 0) }
        let run = unsafeBitCast(executable, to: (@convention(c) () -> UInt32).self)
        for value: UInt32 in [7, 9, 0, 65535] {
            write.storeBytes(of: UInt32(0x52800000) | (value << 5), as: UInt32.self)
            (write + 4).storeBytes(of: UInt32(0xD65F03C0), as: UInt32.self)
            brighton_jit_invalidate(executable, write, 8)
            XCTAssertEqual(run(), value)
        }
    }

    func testDBTExecutesARMAndThumbBlocks() throws {
        for thumb in [false, true] {
            let memory = FlatPhysicalMemory(length: 65536)
            if thumb {
                try memory.writeWord16(0x2005, at: 0)
                try memory.writeWord16(0x3003, at: 2)
                try memory.writeWord16(0xE7FE, at: 4)
            } else {
                try memory.writeWord32(0xE3A00005, at: 0)
                try memory.writeWord32(0xE2800003, at: 4)
                try memory.writeWord32(0xEAFFFFFE, at: 8)
            }
            let cpu = ARMv7CPU(memory: memory)
            cpu.reset()
            cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 65536)
            cpu.cpsr.thumbState = thumb
            let dbt = try XCTUnwrap(DBTEngine(cpu: cpu))
            cpu.dbt = dbt
            _ = dbt.run(budget: 2)
            XCTAssertNil(cpu.lastError)
            XCTAssertEqual(cpu.registers[0], 8)
            XCTAssertGreaterThan(dbt.statistics.iosInstructionsTranslated, 0)
        }
    }
    #endif
}
#endif
