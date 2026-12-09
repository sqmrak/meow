import XCTest
@testable import BrightonEngine

final class BankStorageTests: XCTestCase {
    private func makeCPU(_ program: [UInt32] = []) throws -> ARMv7CPU {
        let memory = FlatPhysicalMemory(length: 0x1000)
        for (index, word) in program.enumerated() {
            try memory.writeWord32(word, at: UInt32(index * 4))
        }
        let cpu = ARMv7CPU(memory: memory)
        cpu.reset()
        return cpu
    }

    private func changeMode(_ cpu: ARMv7CPU, to mode: UInt32) {
        cpu.switchProcessorMode(from: cpu.cpsr.rawValue & ARMv7CPU.modeBitsMask, to: mode)
        cpu.cpsr.rawValue = (cpu.cpsr.rawValue & ~ARMv7CPU.modeBitsMask) | mode
    }

    func testModeBanksStaySeparateAndUserSystemShareLiveRegisters() throws {
        let cpu = try makeCPU()
        let modes = [ARMv7CPU.svcModeBits, ARMv7CPU.userModeBits, ARMv7CPU.irqModeBits,
                     ARMv7CPU.fiqModeBits, ARMv7CPU.abortModeBits, ARMv7CPU.undefinedModeBits]
        XCTAssertTrue(cpu.bankedSP.isEmpty)
        XCTAssertTrue(cpu.bankedLR.isEmpty)
        for mode in modes {
            changeMode(cpu, to: mode)
            XCTAssertEqual(cpu.registers.sp, 0)
            XCTAssertEqual(cpu.registers.lr, 0)
            cpu.registers.sp = 0x1000 + mode
            cpu.registers.lr = 0x2000 + mode
        }
        for mode in modes {
            changeMode(cpu, to: mode)
            XCTAssertEqual(cpu.registers.sp, 0x1000 + mode)
            XCTAssertEqual(cpu.registers.lr, 0x2000 + mode)
        }
        changeMode(cpu, to: ARMv7CPU.userModeBits)
        let snapshot = cpu.bankedSP
        changeMode(cpu, to: ARMv7CPU.systemModeBits)
        XCTAssertEqual(cpu.registers.sp, 0x1000 + ARMv7CPU.userModeBits)
        XCTAssertEqual(cpu.bankedSP, snapshot)
        cpu.registers.sp = 0x1234
        changeMode(cpu, to: ARMv7CPU.userModeBits)
        XCTAssertEqual(cpu.registers.sp, 0x1234)
        XCTAssertNil(cpu.bankedSP[ARMv7CPU.systemModeBits])
    }

    func testSavedStatusDistinguishesUnsetFromZeroForEveryModeSlot() throws {
        let cpu = try makeCPU()
        for mode: UInt32 in 0..<32 { XCTAssertNil(cpu.savedProgramStatus(forModeBits: mode)) }
        for mode: UInt32 in 0..<32 {
            cpu.setSavedProgramStatus(mode == 31 ? 0 : 0xA000_0000 | mode, forModeBits: mode)
        }
        for mode: UInt32 in 0..<32 {
            XCTAssertEqual(cpu.savedProgramStatus(forModeBits: mode), mode == 31 ? 0 : 0xA000_0000 | mode)
        }
    }

    func testUserTransferInFIQReadsAndWritesSharedRegisters() throws {
        let cpu = try makeCPU([0xE8C0_7F00, 0xE8D0_7F00]) // stm/ldm r0, {r8-lr}^
        changeMode(cpu, to: ARMv7CPU.userModeBits)
        for index in 8...14 { cpu.registers[index] = UInt32(0x100 + index) }
        changeMode(cpu, to: ARMv7CPU.fiqModeBits)
        for index in 8...14 {
            XCTAssertEqual(cpu.registers[index], 0)
            cpu.registers[index] = UInt32(0x200 + index)
        }
        cpu.registers[0] = 0x400
        cpu.step()
        for index in 8...14 {
            XCTAssertEqual(try cpu.memory.readWord32(at: UInt32(0x400 + (index - 8) * 4)), UInt32(0x100 + index))
            try cpu.memory.writeWord32(UInt32(0x300 + index), at: UInt32(0x400 + (index - 8) * 4))
        }
        cpu.step()
        XCTAssertNil(cpu.lastError)
        for index in 8...14 { XCTAssertEqual(cpu.registers[index], UInt32(0x200 + index)) }
        changeMode(cpu, to: ARMv7CPU.systemModeBits)
        for index in 8...14 { XCTAssertEqual(cpu.registers[index], UInt32(0x300 + index)) }
        XCTAssertEqual(cpu.fiqR8toR12, (8...12).map { UInt32(0x200 + $0) })
        changeMode(cpu, to: ARMv7CPU.fiqModeBits)
        for index in 8...14 { XCTAssertEqual(cpu.registers[index], UInt32(0x200 + index)) }
        XCTAssertEqual(cpu.sharedR8toR12, (8...12).map { UInt32(0x300 + $0) })
    }

    func testStoreReturnStateUpdatesInactiveSystemAliasBank() throws {
        let cpu = try makeCPU([0xF96D_051F]) // srsdb sp!, #0x1f
        changeMode(cpu, to: ARMv7CPU.userModeBits)
        cpu.registers.sp = 0x800
        changeMode(cpu, to: ARMv7CPU.irqModeBits)
        cpu.registers.sp = 0x900
        cpu.registers.lr = 0x1234
        cpu.setSavedProgramStatus(0xABCD_0010, forModeBits: ARMv7CPU.irqModeBits)
        cpu.step()
        XCTAssertNil(cpu.lastError)
        XCTAssertEqual(cpu.registers.sp, 0x900)
        XCTAssertEqual(try cpu.memory.readWord32(at: 0x7F8), 0x1234)
        XCTAssertEqual(try cpu.memory.readWord32(at: 0x7FC), 0xABCD_0010)
        changeMode(cpu, to: ARMv7CPU.systemModeBits)
        XCTAssertEqual(cpu.registers.sp, 0x7F8)
    }

    func testResetPreservesBanksAndExtensionStateWhileClearingLiveRegisters() throws {
        let cpu = try makeCPU()
        cpu.registers.sp = 0x1234
        cpu.registers.lr = 0x5678
        for index in 8...12 { cpu.registers[index] = UInt32(index) }
        changeMode(cpu, to: ARMv7CPU.fiqModeBits)
        for index in 8...12 { cpu.registers[index] = UInt32(100 + index) }
        changeMode(cpu, to: ARMv7CPU.irqModeBits)
        cpu.setSavedProgramStatus(0, forModeBits: ARMv7CPU.svcModeBits)
        cpu.neon[0] = 0x1122_3344_5566_7788
        cpu.fpscr = 0x1234
        cpu.fpexc = 0x4000_0000
        let sp = cpu.bankedSP, lr = cpu.bankedLR
        let fiq = cpu.fiqR8toR12, shared = cpu.sharedR8toR12
        cpu.reset()
        for index in 0..<16 { XCTAssertEqual(cpu.registers[index], 0) }
        XCTAssertEqual(cpu.bankedSP, sp)
        XCTAssertEqual(cpu.bankedLR, lr)
        XCTAssertEqual(cpu.fiqR8toR12, fiq)
        XCTAssertEqual(cpu.sharedR8toR12, shared)
        XCTAssertEqual(cpu.savedProgramStatus(forModeBits: ARMv7CPU.svcModeBits), 0)
        XCTAssertNil(cpu.savedProgramStatus(forModeBits: ARMv7CPU.irqModeBits))
        XCTAssertEqual(cpu.neon[0], 0x1122_3344_5566_7788)
        XCTAssertEqual(cpu.fpscr, 0x1234)
        XCTAssertEqual(cpu.fpexc, 0x4000_0000)
    }
}
