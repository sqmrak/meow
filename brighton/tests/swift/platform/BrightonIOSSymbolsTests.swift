import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOSSymbolsTests: XCTestCase {
    private let base: UInt32 = 0x2FE0_0000
    private let stub: UInt32 = 0x2FE2_0086, header: UInt32 = 0x2FE1_0000, cache: UInt32 = 0x2FE1_8000, out: UInt32 = 0x2FE3_3000
    /// an image linked at 0x4000 and loaded at `header`, its link edit data at 0x20000 from file offset 0x1000
    private let slide: UInt32 = 0x2FE1_0000 &- 0x4000, lazyFileOffset: UInt32 = 0x1100
    private var linkEdit: UInt32 { slide + 0x20000 + (lazyFileOffset - 0x1000) }
    private var reports: [String] = []

    private func makeCPU() throws -> (ARMv7CPU, FlatPhysicalMemory) {
        let ram = FlatPhysicalMemory(length: 0x40000, baseAddress: base)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: base, physicalBase: base, length: 0x40000)
        cpu.cpsr.thumbState = true
        try ram.writeBytes(Data(BrightonIOSSymbols.stubEntrySignature), at: stub - 4)
        BrightonIOSSymbols.install(on: cpu, slide: stub &- BrightonIOSSymbols.stubEntryAddress, iosCall: BrightonIOSCall(cpu: cpu)) { self.reports.append($0) }
        // a mach header with a text segment, a link edit segment and the dyld info command
        try ram.writeWord32(0xFEED_FACE, at: header)
        try ram.writeWord32(12, at: header + 4)
        try ram.writeWord32(2, at: header + 12)
        try ram.writeWord32(3, at: header + 16)
        try ram.writeWord32(56 * 2 + 48, at: header + 20)
        var at = header + 28
        for (name, address, fileOffset) in [("__TEXT", UInt32(0x4000), UInt32(0)), ("__LINKEDIT", UInt32(0x20000), UInt32(0x1000))] {
            try ram.writeWord32(1, at: at)
            try ram.writeWord32(56, at: at + 4)
            try ram.writeBytes(Data(name.utf8) + Data(count: 16 - name.utf8.count), at: at + 8)
            try ram.writeWord32(address, at: at + 24)
            try ram.writeWord32(fileOffset, at: at + 32)
            at += 56
        }
        try ram.writeWord32(0x8000_0022, at: at)
        try ram.writeWord32(48, at: at + 4)
        try ram.writeWord32(lazyFileOffset, at: at + 32)
        try ram.writeWord32(0x400, at: at + 36)
        return (cpu, ram)
    }

    /// the lazy binding stream of one bind at `offset`: ordinal, symbol, segment and offset, then the bind
    private func stream(_ ram: FlatPhysicalMemory, symbol: String, at offset: UInt32) throws {
        let bytes: [UInt8] = [0x11, 0x40] + Array(symbol.utf8) + [0, 0x72, 0x90, 0x01, 0x90, 0x00]
        try ram.writeBytes(Data(bytes), at: linkEdit + offset)
    }

    private func enter(_ cpu: ARMv7CPU, offset: UInt32) throws -> Bool {
        cpu.registers[0] = cache
        cpu.registers[1] = offset
        cpu.registers[2] = 0x2FE0_9999
        return try XCTUnwrap(cpu.nativeFunctions[stub])(cpu)
    }

    func testLowNonPIEAddressesExecuteGuestCode() throws {
        let ram = FlatPhysicalMemory(length: 0x4000)
        let cpu = ARMv7CPU(memory: ram)
        BrightonIOSSymbols.install(on: cpu, slide: 0, iosCall: BrightonIOSCall(cpu: cpu)) { _ in }
        XCTAssertFalse(cpu.nativeFunctions.keys.contains { $0 < 0x3000 })
        XCTAssertGreaterThanOrEqual(BrightonIOSGL.slotBase, 0x3000)
        // An ordinary ARM function in /bin/grep spans the old resolver slots.
        try ram.writeWord32(0xE3A0_0005, at: 0x2180) // mov r0, #5
        try ram.writeWord32(0xE280_0002, at: 0x2184) // add r0, r0, #2
        cpu.registers.pc = 0x2180
        cpu.breakpoints = [0x2188]
        cpu.run(maxUnits: 3)
        XCTAssertEqual(cpu.hitBreakpoint, 0x2188)
        XCTAssertEqual(cpu.registers[0], 7)
    }

    func testMissingMathSymbolsBindToNativeFunctions() throws {
        let (cpu, ram) = try makeCPU()
        for (index, name) in ["___sincosf_stret", "___sincos_stret", "___exp10f", "_CVMetalTextureGetTexture"].enumerated() {
            try stream(ram, symbol: name, at: UInt32(index) * 0x40)
            XCTAssertFalse(try enter(cpu, offset: UInt32(index) * 0x40))
            // dyld's function is replaced by the native one that answers with the host version
            XCTAssertEqual(cpu.registers[2], BrightonIOSSymbols.resolverBase + UInt32(index) * 4)
            XCTAssertTrue(try XCTUnwrap(cpu.nativeFunctions[cpu.registers[2]])(cpu))
            XCTAssertEqual(cpu.registers[0], BrightonIOSSymbols.functionBase + UInt32(index) * 4)
        }
        cpu.registers[0] = out
        cpu.registers[1] = Float(0.5).bitPattern
        XCTAssertTrue(try XCTUnwrap(cpu.nativeFunctions[BrightonIOSSymbols.functionBase])(cpu))
        XCTAssertEqual(Float(bitPattern: try ram.readWord32(at: out)), sinf(0.5))
        XCTAssertEqual(Float(bitPattern: try ram.readWord32(at: out + 4)), cosf(0.5))

        let angle = Double(1.25).bitPattern
        cpu.registers[0] = out
        cpu.registers[1] = UInt32(truncatingIfNeeded: angle)
        cpu.registers[2] = UInt32(angle >> 32)
        XCTAssertTrue(try XCTUnwrap(cpu.nativeFunctions[BrightonIOSSymbols.functionBase + 4])(cpu))
        let sine = UInt64(try ram.readWord32(at: out)) | UInt64(try ram.readWord32(at: out + 4)) << 32
        let cosine = UInt64(try ram.readWord32(at: out + 8)) | UInt64(try ram.readWord32(at: out + 12)) << 32
        XCTAssertEqual(Double(bitPattern: sine), sin(1.25))
        XCTAssertEqual(Double(bitPattern: cosine), cos(1.25))

        cpu.registers[0] = Float(2).bitPattern
        XCTAssertTrue(try XCTUnwrap(cpu.nativeFunctions[BrightonIOSSymbols.functionBase + 8])(cpu))
        XCTAssertEqual(Float(bitPattern: cpu.registers[0]), 100, accuracy: 0.001)
        XCTAssertEqual(reports.count, 4)
        XCTAssertTrue(reports.allSatisfy { $0.contains("is provided by the host") })
    }

    func testOtherSymbolsAndUnreadableStreamsStayWithDyld() throws {
        let (cpu, ram) = try makeCPU()
        try stream(ram, symbol: "_malloc", at: 0)
        XCTAssertFalse(try enter(cpu, offset: 0))
        XCTAssertEqual(cpu.registers[2], 0x2FE0_9999)
        try stream(ram, symbol: "___sincosf_stretch", at: 0x40)
        XCTAssertFalse(try enter(cpu, offset: 0x40))
        XCTAssertEqual(cpu.registers[2], 0x2FE0_9999)
        // an offset past the stream and a slot below no image are dyld's to handle
        XCTAssertFalse(try enter(cpu, offset: 0x400))
        XCTAssertEqual(cpu.registers[2], 0x2FE0_9999)
        try ram.writeWord32(0, at: header)
        try stream(ram, symbol: "___exp10f", at: 0x80)
        XCTAssertFalse(try enter(cpu, offset: 0x80))
        XCTAssertEqual(cpu.registers[2], 0x2FE0_9999)
        XCTAssertTrue(reports.allSatisfy { $0.contains("trace no stream") })
    }

    func testChangedLibdyldCodeRemovesTheHook() throws {
        let (cpu, ram) = try makeCPU()
        try ram.writeBytes(Data([0, 0, 0, 0, 0, 0]), at: stub - 4)
        try stream(ram, symbol: "___exp10f", at: 0)
        XCTAssertFalse(try enter(cpu, offset: 0))
        XCTAssertEqual(cpu.registers[2], 0x2FE0_9999)
        XCTAssertNil(cpu.nativeFunctions[stub])
        XCTAssertEqual(reports.count, 1)
    }
}
