import Foundation
import XCTest
@testable import BrightonEngine

/// a hook hands work to an ios function and finishes after it: Thumb functions by their odd address, ARM functions such
/// as the libsystem `memset` export of 10B500 by their even one
final class BrightonIOSCallTests: XCTestCase {
    private let base: UInt32 = 0x2FE0_0000

    func testCallPassesArgumentsBeyondTheFourthOnTheStack() throws {
        let ram = FlatPhysicalMemory(length: 0x10000, baseAddress: base)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: base, physicalBase: base, length: 0x10000)
        let iosCall = BrightonIOSCall(cpu: cpu)
        let function = base + 0x100, caller = base + 0x400
        // add r0, r0, r1; ldr r2, [sp]; ldr r3, [sp, #4]; add r0, r0, r2; add r0, r0, r3; bx lr
        let instructions: [UInt32] = [0xE080_0001, 0xE59D_2000, 0xE59D_3004, 0xE080_0002, 0xE080_0003, 0xE12F_FF1E]
        for (index, word) in instructions.enumerated() {
            try ram.writeWord32(word, at: function + UInt32(index * 4))
        }
        try ram.writeWord16(0xE7FE, at: caller)
        cpu.registers.sp = base + 0x8000
        cpu.registers.lr = caller | 1
        let requested = iosCall.call(function, arguments: [1, 2, 0, 0, 30, 40], on: cpu) { _, result in
            cpu.registers[0] = result
            return true
        }
        XCTAssertFalse(requested)
        let ran = cpu.run(maxUnits: 7)
        XCTAssertNil(cpu.lastError)
        XCTAssertEqual(cpu.registers[0], 73)
        XCTAssertEqual(cpu.registers.pc, caller)
        XCTAssertEqual(ran, 7)
    }

    func testCallsArmAndThumbFunctionsAndReturnsToTheHook() throws {
        let ram = FlatPhysicalMemory(length: 0x10000, baseAddress: base)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: base, physicalBase: base, length: 0x10000)
        let iosCall = BrightonIOSCall(cpu: cpu)
        // arm: add r0, r0, r1; bx lr. thumb: adds r0, r0, r1 is 0x1840, bx lr is 0x4770
        let arm = base + 0x100, thumb = base + 0x200, hooked = base + 0x300, caller = base + 0x400
        try ram.writeWord32(0xE080_0001, at: arm)
        try ram.writeWord32(0xE12F_FF1E, at: arm + 4)
        try ram.writeWord16(0x1840, at: thumb)
        try ram.writeWord16(0x4770, at: thumb + 2)
        // the caller spins on b . once the hooked function returns to it
        try ram.writeWord16(0xE7FE, at: caller)
        var results: [UInt32] = []
        var target = arm
        cpu.nativeFunctions[hooked] = { cpu in
            iosCall.call(target, arguments: [40, 2], on: cpu) { cpu, result in
                results.append(result)
                XCTAssertTrue(cpu.cpsr.thumbState, "the hooked function's state comes back")
                XCTAssertEqual(cpu.registers[5], 0x5555)
                cpu.registers[0] = result
                return true
            }
        }
        for function in [arm, thumb | 1] {
            target = function
            cpu.registers.sp = base + 0x8000
            cpu.registers[5] = 0x5555
            cpu.registers.lr = caller | 1
            cpu.registers.pc = hooked
            cpu.cpsr.rawValue = 0x10 | 0x20
            // the run loop is what fires native functions
            _ = cpu.run(maxUnits: 8)
            XCTAssertNil(cpu.lastError)
            XCTAssertEqual(cpu.registers.pc, caller)
            XCTAssertEqual(cpu.registers[0], 42)
        }
        XCTAssertEqual(results, [42, 42])
        // an arm address that is not word aligned is no function
        XCTAssertFalse(iosCall.call(arm + 2, arguments: [], on: cpu) { _, _ in true })
    }
}
