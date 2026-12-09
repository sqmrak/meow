import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOS3GLLoaderTests: XCTestCase {
    private var messages: [String] = []

    private func install() throws -> (cpu: ARMv7CPU, memory: FlatPhysicalMemory) {
        let base: UInt32 = 0x31E8_6000
        let memory = FlatPhysicalMemory(length: 0x2000, baseAddress: base)
        let cpu = ARMv7CPU(memory: memory)
        cpu.linearMap = (virtualBase: base, physicalBase: base, length: 0x2000)
        cpu.cpsr.thumbState = true
        try memory.writeBytes(Data([0xB0, 0xB5, 0x02, 0xAF, 0x0D, 0x46, 0x08, 0x49, 0x04, 0x46, 0x79, 0x44, 0x0B, 0x68, 0x1B, 0xB9]), at: 0x31E8_6970)
        try memory.writeBytes(Data([0xB0, 0xB5, 0x02, 0xAF, 0x81, 0xB0, 0x04, 0x46, 0x0D, 0xF1, 0x03, 0x00, 0x0D, 0x46, 0xFF, 0xF7]), at: 0x31E8_6BB0)
        let unused = BrightonGLBackend(create: { _, _ in XCTFail("unexpected host context"); return -1 },
            destroy: { _ in -1 }, error: { _, _ in -1 }, arity: { _ in -1 }, string: { _, _, _, _, _ in -1 },
            execute: { _, _, _, _, _, _, _ in -1 }, imageBind: { _, _, _, _, _ in -1 },
            imageUpload: { _, _, _, _, _, _, _ in -1 }, imagePresent: { _, _ in -1 },
            drawable: { _, _, _, _, _ in -1 }, imageRead: { _, _, _, _, _, _, _ in -1 })
        BrightonIOSGL.install(on: cpu, sharedCacheSlide: 0, device: .iPodTouch3, backend: unused, report: { self.messages.append($0) })
        return (cpu, memory)
    }

    private func call(_ hook: (ARMv7CPU) -> Bool, on cpu: ARMv7CPU, memory: FlatPhysicalMemory, arguments: [UInt32], string: String, caller: UInt32) throws -> Bool {
        let address: UInt32 = 0x31E8_7000
        try memory.writeBytes(Data(string.utf8) + Data([0]), at: address)
        cpu.registers[0] = arguments[0]
        cpu.registers[1] = arguments.count > 1 ? arguments[1] : address
        cpu.registers[2] = arguments.count > 2 ? arguments[2] : 0
        cpu.registers.lr = caller
        if arguments.count == 1 { cpu.registers[0] = address }
        return hook(cpu)
    }

    func testLoaderAnswersOnlyEAGLAndOnlyForTheGLEngineBundle() throws {
        let (cpu, memory) = try install()
        let dlopen = try XCTUnwrap(cpu.nativeFunctions[0x31E8_6970]), dlsym = try XCTUnwrap(cpu.nativeFunctions[0x31E8_6BB0])
        let eagl: UInt32 = 0x31B1_8DA1, elsewhere: UInt32 = 0x3169_5DAF
        let path = "/System/Library/Frameworks/OpenGLES.framework/GLEngine.bundle/GLEngine"
        XCTAssertTrue(try call(dlopen, on: cpu, memory: memory, arguments: [0], string: path, caller: eagl))
        let handle = cpu.registers[0]
        XCTAssertEqual(handle, 0x474C_4531)
        // the same path from another library, and another library from EAGL, run the real dlopen
        XCTAssertFalse(try call(dlopen, on: cpu, memory: memory, arguments: [0], string: path, caller: elsewhere))
        XCTAssertFalse(try call(dlopen, on: cpu, memory: memory, arguments: [0], string: "/usr/lib/libz.1.dylib", caller: eagl))
        // gli names become the stubs in order: gliInitializeLibrary 0, gliChoosePixelFormat 1, ... gliGetVersion 15
        for (index, name) in ["gliInitializeLibrary", "gliChoosePixelFormat", "gliCreateContext", "gliGetVersion"].enumerated() {
            let expected = [0, 1, 5, 15][index]
            XCTAssertTrue(try call(dlsym, on: cpu, memory: memory, arguments: [handle, 0x31E8_7000], string: name, caller: eagl))
            XCTAssertEqual(cpu.registers[0], (0xBFF0_4000 + UInt32(expected) * 4) | 1, name)
        }
        XCTAssertTrue(try call(dlsym, on: cpu, memory: memory, arguments: [handle, 0x31E8_7000], string: "gliNoSuchCall", caller: eagl))
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertFalse(try call(dlsym, on: cpu, memory: memory, arguments: [handle, 0x31E8_7000], string: "gliCreateContext", caller: elsewhere))
        XCTAssertFalse(try call(dlsym, on: cpu, memory: memory, arguments: [0x1234, 0x31E8_7000], string: "gliCreateContext", caller: eagl))
        XCTAssertTrue(messages.isEmpty, "\(messages)")
    }

    func testStubsLiveAboveTheGuestExecutablesAndEverySlotHasOne() throws {
        let (cpu, _) = try install()
        // 7C145 executables are linked at 0x1000, a hook there would take over their code
        XCTAssertNil(cpu.nativeFunctions[0x1000])
        XCTAssertNil(cpu.nativeFunctions[0x2400])
        for slot in 0..<822 { XCTAssertNotNil(cpu.nativeFunctions[0xBFF0_0000 + UInt32(slot) * 4], "slot \(slot)") }
        XCTAssertNil(cpu.nativeFunctions[0xBFF0_0000 + 822 * 4])
        for index in 0..<16 { XCTAssertNotNil(cpu.nativeFunctions[0xBFF0_4000 + UInt32(index) * 4], "gli stub \(index)") }
    }

    func testSlotTableFollowsTheExecutorNumbering() {
        let table = BrightonIOS3GLSlots.executor
        XCTAssertEqual(table.count, 822)
        // glBindTexture, glClear and glDrawElements keep their numbers, the fixed point and draw texture calls moved up
        XCTAssertEqual(table[5], 5)
        XCTAssertEqual(table[10], 10)
        XCTAssertEqual(table[67], 67)
        // slot 761 is glAlphaFuncx on 7C145, which the executor numbers 840
        XCTAssertEqual(table[761], 840)
        XCTAssertTrue(table.allSatisfy { $0 >= -1 && $0 < 914 })
        // no two slots run the same executor call
        let used = table.filter { $0 >= 0 }
        XCTAssertEqual(Set(used).count, used.count)
    }
}
