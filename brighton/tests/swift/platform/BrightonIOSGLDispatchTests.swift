import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

final class BrightonIOSGLDispatchTests: XCTestCase {
    private struct Entry: Decodable {
        let slot: UInt32?
        let name: String?
        let address: String
        let signature: String
    }

    private struct Report: Decodable {
        struct Engine: Decodable {
            let initializer: String
            let es2: [Entry]
        }
        let engine_dispatch: Engine
        let gl: [Entry]
    }

    private func address(_ text: String) throws -> UInt32 {
        guard text.hasPrefix("0x"), let result = UInt32(text.dropFirst(2), radix: 16) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    func testRealEngineTablesAndExportedWrappers() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let cachePath = environment["BRIGHTON_GL_CACHE"], let reportPath = environment["BRIGHTON_GL_ABI"] else {
            throw XCTSkip("set BRIGHTON_GL_CACHE and BRIGHTON_GL_ABI to the audited 10B500 cache and report")
        }
        let cache = try Data(contentsOf: URL(fileURLWithPath: cachePath), options: .mappedIfSafe)
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: URL(fileURLWithPath: reportPath)))
        guard cache.count >= 32, cache.prefix(16) == Data("dyld_v1   armv7\0".utf8), report.engine_dispatch.es2.count == 221 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let ram = FlatPhysicalMemory(length: 0x10000000, baseAddress: 0x30000000)
        let mappingOffset = UInt64(cache.readUInt32LE(at: 16))
        let mappingCount = UInt64(cache.readUInt32LE(at: 20))
        guard mappingCount > 0, mappingCount <= 16, mappingOffset + mappingCount * 32 <= UInt64(cache.count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for index in 0..<mappingCount {
            let offset = Int(mappingOffset + index * 32)
            func word64(_ offset: Int) -> UInt64 {
                UInt64(cache.readUInt32LE(at: offset)) | (UInt64(cache.readUInt32LE(at: offset + 4)) << 32)
            }
            let base = word64(offset), count = word64(offset + 8), fileOffset = word64(offset + 16)
            guard count > 0, base >= 0x30000000, base <= 0x3F000000, count <= 0x3F000000 - base,
                  fileOffset <= UInt64(cache.count), count <= UInt64(cache.count) - fileOffset else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try ram.writeBytes(cache.subdata(in: Int(fileOffset)..<Int(fileOffset + count)), at: UInt32(base))
        }
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0x30000000, physicalBase: 0x30000000, length: 0x10000000)
        let driver: UInt32 = 0x3F000000, front: UInt32 = 0x3F010000, back: UInt32 = 0x3F012000
        let returnAddress: UInt32 = 0x3F06F000
        let initializer = try address(report.engine_dispatch.initializer)
        XCTAssertEqual(try ram.readBytes(4, at: initializer), Data(hex: "b0b548f2"))
        let expected = try Dictionary(uniqueKeysWithValues: report.engine_dispatch.es2.map { entry -> (UInt32, UInt32) in
            guard let slot = entry.slot, slot < 914 else { throw CocoaError(.fileReadCorruptFile) }
            let target = try address(entry.address)
            XCTAssertEqual(try ram.readBytes(32, at: target), Data(hex: entry.signature))
            return (slot, target | 1)
        })
        for preserveFront in [false, true] {
            try ram.writeBytes(Data(repeating: 0, count: 0x20000), at: driver)
            try ram.writeWord32(front, at: driver + 0x81DC)
            try ram.writeWord32(back, at: driver + 0x81E0)
            try ram.writeByte(2, at: driver + 0x94BD)
            if preserveFront {
                for slot in 0..<914 { try ram.writeWord32(0xFEDCBA99, at: front + UInt32(slot * 4)) }
            }
            cpu.reset()
            cpu.cpsr.thumbState = true
            cpu.registers[0] = driver
            cpu.registers.sp = 0x3F080000
            cpu.registers.lr = returnAddress | 1
            cpu.registers.pc = initializer
            cpu.breakpoints = [returnAddress]
            _ = cpu.run(maxUnits: 20000)
            XCTAssertNil(cpu.lastError)
            XCTAssertEqual(cpu.hitBreakpoint, returnAddress)
            let output = preserveFront ? back : front
            for slot in 0..<914 {
                XCTAssertEqual(try ram.readWord32(at: output + UInt32(slot * 4)), expected[UInt32(slot)] ?? 0x3258919D, "slot \(slot)")
                XCTAssertEqual(try ram.readWord32(at: (preserveFront ? front : back) + UInt32(slot * 4)), preserveFront ? 0xFEDCBA99 : 0)
            }
        }
#if os(Linux)
        if let libraryPath = environment["BRIGHTON_GL_HOST_LIBRARY"] {
            guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else {
                XCTFail("cannot load host EGL backend")
                return
            }
            defer { XCTAssertEqual(dlclose(library), 0) }
            func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
                guard let result = dlsym(library, name) else { throw CocoaError(.executableLink) }
                return result
            }
            let create = unsafeBitCast(try symbol("brighton_ios_gl_create"), to: (@convention(c) (UInt32, UnsafeMutablePointer<UInt32>) -> Int32).self)
            let destroy = unsafeBitCast(try symbol("brighton_ios_gl_destroy"), to: (@convention(c) (UInt32) -> Int32).self)
            let execute = unsafeBitCast(try symbol("brighton_ios_gl_execute"), to: BrightonGLExecuteFunction.self)
            let readPixels = unsafeBitCast(try symbol("glReadPixels"), to: (@convention(c) (Int32, Int32, Int32, Int32, UInt32, UInt32, UnsafeMutableRawPointer?) -> Void).self)
            var context: UInt32 = 0
            XCTAssertEqual(create(0, &context), 0)
            guard context != 0 else { return }
            defer { XCTAssertEqual(destroy(context), 0) }
            let macro: UInt32 = 0x3F040000, tls: UInt32 = 0x3F060000
            try ram.writeWord32(driver, at: macro + 0x10)
            try ram.writeBytes(ram.readBytes(914 * 4, at: back), at: macro + 0x14)
            try ram.writeWord32(macro, at: tls + 0x78)
            let memory = BrightonIOSGLMemory(cpu: cpu)
            var sync: UInt32 = 0
            XCTAssertEqual(memory.execute(context: context, slot: 905, arguments: [0x9117, 0], using: execute, result: &sync), 0)
            var ignored: UInt32 = 0
            XCTAssertEqual(memory.execute(context: context, slot: 89, arguments: [], using: execute, result: &ignored), 0)
            let arity = unsafeBitCast(try symbol("brighton_ios_gl_arity"), to: BrightonGLContextFunction.self)
            XCTAssertEqual(arity(908), 4)
            XCTAssertEqual(arity(909), 4)
            XCTAssertEqual(arity(756), 5)
            XCTAssertEqual(arity(896), 5)
            XCTAssertEqual(arity(897), 1)
            let parameters: UInt32 = 0x3F050000
            for (index, word) in [UInt32(0x3F800000), 0, 0, 0].enumerated() {
                try ram.writeWord32(word, at: parameters + UInt32(index * 4))
            }
            XCTAssertEqual(memory.execute(context: context, slot: 668, arguments: [1, parameters + 0x80], using: execute, result: &ignored), 0)
            let renderbuffer = try ram.readWord32(at: parameters + 0x80)
            XCTAssertEqual(memory.execute(context: context, slot: 666, arguments: [0x8D41, renderbuffer], using: execute, result: &ignored), 0)
            XCTAssertEqual(memory.execute(context: context, slot: 816, arguments: [1, parameters + 0x108], using: execute, result: &ignored), 0)
            let pipeline = try ram.readWord32(at: parameters + 0x108)
            for (name, slot, arguments) in [("glClearColor", UInt32(12), [UInt32(0), 0, 0x3F800000, 0x3F800000]),
                                            ("glClear", UInt32(10), [UInt32(0x4000)]),
                                            ("glCreateShaderProgramvEXT", UInt32(813), [0x8B31, UInt32.max, 0]),
                                            ("glCopyTextureLevelsAPPLE", UInt32(913), [0, 0, 0, 1]),
                                            ("glGenProgramPipelinesEXT", UInt32(816), [1, parameters + 0x100]),
                                            ("glBindProgramPipelineEXT", UInt32(814), [pipeline]),
                                            ("glGetProgramPipelineivEXT", UInt32(818), [pipeline, 0x8259, parameters + 0x104]),
                                            ("glDeleteProgramPipelinesEXT", UInt32(815), [1, parameters + 0x100]),
                                            ("glDeleteProgramPipelinesEXT", UInt32(815), [1, parameters + 0x108]),
                                            ("glClientWaitSyncAPPLE", UInt32(908), [sync, 0, 0x12345678, 0x9ABCDEF0]),
                                            ("glWaitSyncAPPLE", UInt32(909), [sync, 0, UInt32.max, UInt32.max]),
                                            ("glRenderbufferStorageMultisampleAPPLE", UInt32(756), [0x8D41, 4, 0x8058, 4, 4]),
                                            ("glClipPlanef", UInt32(844), [0x3000, parameters]),
                                            ("glGetClipPlanex", UInt32(854), [0x3000, parameters + 0x20]),
                                            ("glGetFixedv", UInt32(855), [0xC22, parameters + 0x40]),
                                            ("glCurrentPaletteMatrixOES", UInt32(886), [2]),
                                            ("glMatrixIndexPointerOES", UInt32(888), [1, 0x1401, 0, parameters]),
                                            ("glDrawTexiOES", UInt32(891), [UInt32.max, UInt32.max - 1, 0, 0, 1]),
                                            ("glDrawTexfOES", UInt32(896), [0, 0, 0, 0xBF800000, 0x3F800000])] {
                let entry = try XCTUnwrap(report.gl.first { $0.name == name })
                let wrapper = try address(entry.address)
                XCTAssertEqual(try ram.readBytes(32, at: wrapper), Data(hex: entry.signature))
                let target: UInt32
                if expected[slot] == nil {
                    // the ES2 initializer leaves ES1 and extension slots to other initialization passes
                    target = BrightonIOSGL.slotBase + slot * 4
                    try ram.writeWord32(target | 1, at: macro + 0x14 + slot * 4)
                } else { target = try XCTUnwrap(expected[slot]) & ~1 }
                var called = 0
                cpu.nativeFunctions[target] = { cpu in
                    XCTAssertEqual(cpu.registers[0], driver)
                    guard let words = memory.arguments(count: arguments.count) else { return false }
                    XCTAssertEqual(words, arguments)
                    var result: UInt32 = 0
                    let status = memory.execute(context: context, slot: slot, arguments: words, using: execute, result: &result)
                    XCTAssertEqual(status, 0)
                    if slot == 908 { XCTAssertEqual(result, 0x911A) }
                    cpu.registers[0] = result
                    called += 1
                    return status == 0
                }
                cpu.reset()
                cpu.fpexc = ARMv7CPU.fpexcEnableBit
                cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 13, crm: 0, opc2: 3, value: tls)
                cpu.cpsr.thumbState = true
                for (index, word) in arguments.prefix(4).enumerated() { cpu.registers[index] = word }
                cpu.registers.sp = 0x3F080000
                for (index, word) in arguments.dropFirst(4).enumerated() {
                    try ram.writeWord32(word, at: cpu.registers.sp + UInt32(index * 4))
                }
                cpu.registers.lr = returnAddress | 1
                cpu.registers.pc = wrapper
                _ = cpu.run(maxUnits: 256)
                XCTAssertNil(cpu.lastError)
                XCTAssertEqual(cpu.hitBreakpoint, returnAddress)
                XCTAssertEqual(called, 1)
                XCTAssertEqual(memory.execute(context: context, slot: 102, arguments: [], using: execute, result: &ignored), 0)
                XCTAssertEqual(ignored, slot == 813 || slot == 913 || slot == 891 || slot == 896 ? 0x501 : 0)
            }
            XCTAssertEqual(try ram.readWord32(at: parameters + 0x20), 65536)
            XCTAssertEqual(try ram.readWord32(at: parameters + 0x48), 65536)
            XCTAssertEqual(try ram.readWord32(at: parameters + 0x4C), 65536)
            XCTAssertEqual(memory.execute(context: context, slot: 907, arguments: [sync], using: execute, result: &ignored), 0)
            var pixel = [UInt8](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes { readPixels(0, 0, 1, 1, 0x1908, 0x1401, $0.baseAddress) }
            XCTAssertEqual(pixel, [0, 0, 255, 255])
        }
#endif
    }
}
