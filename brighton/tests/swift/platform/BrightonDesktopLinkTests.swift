import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonDesktopLinkTests: XCTestCase {
    func testOnlyTheDesktopControlUnitGetsTheUplink() throws {
        let base: UInt32 = 0x8000_0000, allocator: UInt32 = 0x800E_D2B8
        let args = base + 0x1000, name = base + 0x2000, enPrefix: UInt32 = 0x802A_EFE0
        let ram = FlatPhysicalMemory(length: 0x0030_0000, baseAddress: base)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (base, base, 0x0030_0000)
        cpu.cpsr.rawValue = 0x33
        cpu.registers[0] = args
        try ram.writeBytes(Data([0xF0, 0xB5, 0x03, 0xAF, 0x4D, 0xF8, 0x04, 0x8D, 0xC1, 0xB0, 0x88, 0x46]), at: allocator)
        try ram.writeBytes(Data("en\0".utf8), at: enPrefix)
        try ram.writeBytes(Data("utun\0".utf8), at: name)
        try ram.writeWord32(2, at: args)
        try ram.writeWord32(256, at: args + 4)
        try ram.writeWord32(name, at: args + 20)
        BrightonDesktopLink.install(on: cpu) { XCTFail($0) }
        let hook = try XCTUnwrap(cpu.nativeFunctions[allocator])

        try ram.writeWord32(0, at: args + 24)
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(try ram.readWord32(at: args + 20), name)

        try ram.writeWord32(63, at: args + 24)
        cpu.cpsr.rawValue = 0x30
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(try ram.readWord32(at: args + 20), name)

        cpu.cpsr.rawValue = 0x33
        XCTAssertFalse(hook(cpu))
        XCTAssertEqual(try ram.readWord32(at: args + 20), enPrefix)
        XCTAssertEqual(try ram.readWord32(at: args + 24), 0)
    }
}
