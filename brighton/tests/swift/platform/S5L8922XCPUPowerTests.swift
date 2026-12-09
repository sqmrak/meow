import XCTest
@testable import BrightonEngine

final class S5L8922XCPUPowerTests: XCTestCase {
    private func kernel() -> Data {
        let names = Data("\0_ml_arm_sleep\0_ExceptionLowVectorsBase\0".utf8)
        var data = Data(count: 76)
        for (offset, value): (Int, UInt32) in [(0, 0xFEED_FACE), (16, 1), (20, 24),
                                             (28, 2), (32, 24), (36, 52), (40, 2),
                                             (44, 76), (48, UInt32(names.count)),
                                             (52, 1), (60, 0xC000_0100), (64, 15), (72, 0xC000_0200)] {
            data.writeUInt32LE(value, at: offset)
        }
        return data + names
    }

    private func memory() throws -> FlatPhysicalMemory {
        let ram = FlatPhysicalMemory(length: 0x1000, baseAddress: 0x4000_0000)
        try ram.writeWord32(0xEE07_3F9A, at: 0x4000_0120)
        try ram.writeWord32(0xEAFF_FFFE, at: 0x4000_0124)
        try ram.writeWord32(0xE28F_F040, at: 0x4000_0200)
        return ram
    }

    func testWakeResetsCPUTranslationAndRunsTheGuestResetVectorWithoutClearingRAMOrTime() throws {
        let ram = try memory()
        let power = try XCTUnwrap(S5L8922XCPUPower(kernel: kernel(), device: .iPodTouch3, memory: ram))
        let cpu = ARMv7CPU(memory: ram)
        XCTAssertEqual(power.sleepLoop, 0xC000_0124)
        cpu.registers.pc = power.sleepLoop
        power.wake(cpu: cpu)
        XCTAssertEqual(cpu.registers.pc, power.sleepLoop)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        let time = cpu.virtualTime
        power.enterSleep()
        XCTAssertTrue(power.sleeping)
        power.wake(cpu: cpu)
        XCTAssertFalse(power.sleeping)
        XCTAssertEqual(cpu.registers.pc, 0x4000_0000)
        XCTAssertEqual(cpu.cpsr.rawValue, 0xD3)
        XCTAssertEqual(cpu.cp15.sctlr, 0)
        XCTAssertEqual(cpu.virtualTime, time)
        XCTAssertEqual(try ram.readWord32(at: 0x4000_0200), 0xE28F_F040)
    }

    func testRejectsMissingSymbolsWrongSleepInstructionsAndOtherDevices() throws {
        let ram = try memory()
        XCTAssertNil(S5L8922XCPUPower(kernel: Data(), device: .iPodTouch3, memory: ram))
        for device in [BrightonDevice.iPodTouch4, .iPad1] {
            XCTAssertNil(S5L8922XCPUPower(kernel: kernel(), device: device, memory: ram))
        }
        for address: UInt32 in [0x4000_0120, 0x4000_0124, 0x4000_0200] {
            let original = try ram.readWord32(at: address)
            try ram.writeWord32(0, at: address)
            XCTAssertNil(S5L8922XCPUPower(kernel: kernel(), device: .iPodTouch3, memory: ram))
            try ram.writeWord32(original, at: address)
        }
    }
}
