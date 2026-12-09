import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

final class BrightonIOSGLMemoryTests: XCTestCase {
    func testReadOnlyMMUPageCannotReceiveGLQueryOutput() throws {
        let ram = FlatPhysicalMemory(length: 0x20000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x20000)
        try ram.writeWord32(0x8001, at: 0x4020)
        try ram.writeWord32(0x10232, at: 0x8000)
        try ram.writeWord32(0xDEADBEEF, at: 0x10000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: 0x4000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 1)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes {
            XCTAssertEqual(memory.transfer(access: 0, address: 0x00800000, bytes: $0.baseAddress, count: 4), 0)
            XCTAssertEqual(memory.transfer(access: 1, address: 0x00800000, bytes: $0.baseAddress, count: 4), -9)
        }
        XCTAssertEqual(bytes, [0xEF, 0xBE, 0xAD, 0xDE])
        XCTAssertEqual(try ram.readWord32(at: 0x10000), 0xDEADBEEF)
    }

    func testCPUCallbackWithRealEGLBackend() throws {
#if os(Linux)
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_GL_HOST_LIBRARY"] else {
            throw XCTSkip("set BRIGHTON_GL_HOST_LIBRARY to the host EGL backend")
        }
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            XCTFail("cannot load host EGL backend: \(String(cString: dlerror()))")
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
        let read = unsafeBitCast(try symbol("glReadPixels"), to: (@convention(c) (Int32, Int32, Int32, Int32, UInt32, UInt32, UnsafeMutableRawPointer?) -> Void).self)
        var context: UInt32 = 0
        XCTAssertEqual(create(0, &context), 0)
        guard context != 0 else { return }
        defer { XCTAssertEqual(destroy(context), 0) }
        let ram = FlatPhysicalMemory(length: 0x4000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x4000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        var result: UInt32 = 0
        XCTAssertEqual(memory.execute(context: context, slot: 594, arguments: [0x8B31], using: execute, result: &result), 0)
        let shader = result
        XCTAssertNotEqual(shader, 0)
        let first = Data("void main(){".utf8), second = Data("gl_Position=vec4(0.0);}\0".utf8)
        try ram.writeBytes(first, at: 0x1200)
        try ram.writeBytes(second, at: 0x1400)
        try ram.writeWord32(0x1200, at: 0x1FFC)
        try ram.writeWord32(0x1400, at: 0x2000)
        try ram.writeWord32(UInt32(first.count), at: 0x2100)
        try ram.writeWord32(UInt32.max, at: 0x2104)
        cpu.registers[0] = 0xDEADBEEF
        cpu.registers[1] = shader
        cpu.registers[2] = 2
        cpu.registers[3] = 0x1FFC
        cpu.registers.sp = 0x2800
        try ram.writeWord32(0x2100, at: 0x2800)
        let arguments = try XCTUnwrap(memory.arguments(count: 4))
        XCTAssertEqual(memory.execute(context: context, slot: 595, arguments: arguments, using: execute, result: &result), 0)
        XCTAssertEqual(memory.execute(context: context, slot: 596, arguments: [shader], using: execute, result: &result), 0)
        XCTAssertEqual(memory.execute(context: context, slot: 657, arguments: [shader, 0x8B81, 0x2500], using: execute, result: &result), 0)
        XCTAssertEqual(try ram.readWord32(at: 0x2500), 1)
        XCTAssertEqual(memory.execute(context: context, slot: 591, arguments: [shader], using: execute, result: &result), 0)
        XCTAssertEqual(memory.execute(context: context, slot: 12, arguments: [0, 0, Float(1).bitPattern, Float(1).bitPattern], using: execute, result: &result), 0)
        XCTAssertEqual(memory.execute(context: context, slot: 10, arguments: [0x4000], using: execute, result: &result), 0)
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { read(0, 0, 1, 1, 0x1908, 0x1401, $0.baseAddress) }
        XCTAssertEqual(pixel, [0, 0, 255, 255])
        XCTAssertEqual(memory.execute(context: context, slot: 102, arguments: [], using: execute, result: &result), 0)
        XCTAssertEqual(result, 0)
#else
        throw XCTSkip("the host EGL backend test runs on Linux")
#endif
    }

    func testPartialPhysicalPageIsRejected() {
        let ram = FlatPhysicalMemory(length: 0x1001)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x1001)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        XCTAssertEqual(memory.transfer(access: 2, address: 0x1000, bytes: nil, count: 1), -9)
        XCTAssertEqual(memory.transfer(access: 2, address: 0x1000, bytes: nil, count: 2), -9)
    }
    func testTransferPreflightsAllPagesAndRejectsAddressWrap() throws {
        let ram = FlatPhysicalMemory(length: 0x3000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x3000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        var bytes: [UInt8] = [1, 2, 3, 4]
        bytes.withUnsafeMutableBytes {
            XCTAssertEqual(memory.transfer(access: 1, address: 0x2FFE, bytes: $0.baseAddress, count: 4), -9)
        }
        XCTAssertEqual(try ram.readWord16(at: 0x2FFE), 0)
        bytes.withUnsafeMutableBytes {
            XCTAssertEqual(memory.transfer(access: 1, address: 0xFFE, bytes: $0.baseAddress, count: 4), 0)
        }
        XCTAssertEqual(try ram.readWord16(at: 0xFFE), 0x0201)
        XCTAssertEqual(try ram.readWord16(at: 0x1000), 0x0403)
        bytes = [0, 0, 0, 0]
        bytes.withUnsafeMutableBytes {
            XCTAssertEqual(memory.transfer(access: 0, address: 0xFFE, bytes: $0.baseAddress, count: 4), 0)
            XCTAssertEqual(memory.transfer(access: 0, address: 0xFFFF_FFFE, bytes: $0.baseAddress, count: 4), -9)
            XCTAssertEqual(memory.transfer(access: 0, address: 0, bytes: $0.baseAddress, count: 4), -9)
        }
        XCTAssertEqual(bytes, [1, 2, 3, 4])
        XCTAssertEqual(memory.transfer(access: 2, address: 0xFFE, bytes: nil, count: 4), 0)
        XCTAssertEqual(memory.transfer(access: 0, address: 0xFFE, bytes: nil, count: 4), -9)
        XCTAssertEqual(memory.transfer(access: 4, address: 0xFFE, bytes: nil, count: 0), -9)
        XCTAssertEqual(memory.transfer(access: 2, address: 0x1000, bytes: nil, count: 8 << 20), -9)
        XCTAssertEqual(memory.transfer(access: 2, address: 0, bytes: nil, count: 0), 0)
    }

    func testBorrowedSpanChecksEveryPageAndKeepsFallbackState() throws {
        let ram = FlatPhysicalMemory(length: 0x3000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x3000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        try ram.writeWord32(0x04030201, at: 0xFFE)
        var host: UnsafeMutableRawPointer?
        XCTAssertEqual(memory.transfer(access: 4, address: 0xFFE, bytes: &host, count: 4), 0)
        XCTAssertEqual(try XCTUnwrap(host).loadUnaligned(as: UInt32.self), 0x04030201)
        host = nil
        XCTAssertEqual(memory.transfer(access: 4, address: 0x2FFE, bytes: &host, count: 4), -9)
        XCTAssertNil(host)
        XCTAssertNil(memory.blockedRead)
        XCTAssertEqual(memory.transfer(access: 4, address: 0xFFFF_FFFE, bytes: &host, count: 4), -9)
        memory.stage(address: 0xFFE, bytes: [5, 6, 7, 8])
        XCTAssertEqual(memory.transfer(access: 4, address: 0xFFE, bytes: &host, count: 4), -9)
        var copied: UInt32 = 0
        XCTAssertEqual(memory.transfer(access: 0, address: 0xFFE, bytes: &copied, count: 4), 0)
        XCTAssertEqual(copied, 0x08070605)
    }

    func testHiddenContextArgumentShiftAndStackBounds() throws {
        let ram = FlatPhysicalMemory(length: 0x3000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x3000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        cpu.registers[0] = 0xDEADBEEF
        cpu.registers[1] = 1
        cpu.registers[2] = 2
        cpu.registers[3] = 3
        cpu.registers.sp = 0x1000
        for index in 0..<13 { try ram.writeWord32(UInt32(index + 4), at: 0x1000 + UInt32(index * 4)) }
        XCTAssertEqual(memory.arguments(count: 16), Array(1...16).map(UInt32.init))
        XCTAssertEqual(memory.arguments(count: 0), [])
        XCTAssertNil(memory.arguments(count: 17))
        XCTAssertNil(memory.arguments(count: -1))
        cpu.registers.sp = 0x2FFC
        XCTAssertEqual(memory.arguments(count: 4), [1, 2, 3, 0])
        XCTAssertNil(memory.arguments(count: 5))
        cpu.registers.sp = 0xFFFF_FFFC
        XCTAssertNil(memory.arguments(count: 5))
    }

    func testCFunctionCallbackReadsAndWritesIOSBytes() throws {
        let ram = FlatPhysicalMemory(length: 0x2000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x2000)
        try ram.writeWord32(0x04030201, at: 0x1000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        let backend: BrightonGLExecuteFunction = { _, _, arguments, count, transfer, owner, output in
            guard let arguments, count == 2, let transfer, let output else { return -1 }
            var bytes = [UInt8](repeating: 0, count: 4)
            return bytes.withUnsafeMutableBytes {
                let read = transfer(owner, 0, arguments[0], $0.baseAddress, 4)
                if read != 0 { return read }
                output.pointee = UInt32($0[0]) + UInt32($0[1]) + UInt32($0[2]) + UInt32($0[3])
                return transfer(owner, 1, arguments[1], $0.baseAddress, 4)
            }
        }
        var result: UInt32 = 17
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x1000, 0x1FFC], using: backend, result: &result), 0)
        XCTAssertEqual(result, 10)
        XCTAssertEqual(try ram.readWord32(at: 0x1FFC), 0x04030201)
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x2000, 0x1000], using: backend, result: &result), -9)
        XCTAssertEqual(memory.blockedRead?.address, 0x2000)
        XCTAssertEqual(memory.blockedRead?.count, 4)
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x1000, 0x2000], using: backend, result: &result), -9)
        XCTAssertNil(memory.blockedRead)
        XCTAssertEqual(memory.execute(context: 1, slot: 914, arguments: [], using: backend, result: &result), -1)
        XCTAssertEqual(result, 0)
    }

    func testStagedBytesReplaceUnmappedPagesForOneCall() throws {
        let ram = FlatPhysicalMemory(length: 0x2000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x2000)
        let memory = BrightonIOSGLMemory(cpu: cpu)
        // the ios dropped the mapping of 0x2000 after the page-in call, as XNU does under pressure
        let backend: BrightonGLExecuteFunction = { _, _, arguments, count, transfer, owner, output in
            guard let arguments, count == 2, let transfer, let output else { return -1 }
            var bytes = [UInt8](repeating: 0, count: 4)
            let read = bytes.withUnsafeMutableBytes { transfer(owner, 0, arguments[0], $0.baseAddress, 4) }
            output.pointee = UInt32(bytes[0]) | UInt32(bytes[3]) << 24
            return read
        }
        var result: UInt32 = 0
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x2000, 0], using: backend, result: &result), -9)
        XCTAssertEqual(memory.blockedRead?.address, 0x2000)
        memory.stage(address: 0x2000, bytes: [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x2004, 0], using: backend, result: &result), 0)
        XCTAssertEqual(result, 5 | 8 << 24)
        // the staged copy belongs to one call, and never covers bytes past its end
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x2004, 0], using: backend, result: &result), -9)
        memory.stage(address: 0x2000, bytes: [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(memory.execute(context: 1, slot: 646, arguments: [0x2006, 0], using: backend, result: &result), -9)
    }
}
