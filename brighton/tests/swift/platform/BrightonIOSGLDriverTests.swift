import Foundation
import XCTest
@testable import BrightonEngine
#if os(Linux)
import Glibc
#endif

#if os(Linux)
// runs the real iOS 5 and 6 EAGL entry points against the host EGL backend, no ios disk is opened
final class BrightonIOSGLDriverTests: XCTestCase {
    private let ram = FlatPhysicalMemory(length: 0x10000000, baseAddress: 0x30000000)
    private lazy var cpu: ARMv7CPU = {
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0x30000000, physicalBase: 0x30000000, length: 0x10000000)
        return cpu
    }()
    private var messages: [String] = []
    private let stack: UInt32 = 0x3D080000, returnAddress: UInt32 = 0x3D06F000

    private func loadCache(_ cache: Data) throws {
        guard cache.count >= 32, cache.prefix(16) == Data("dyld_v1   armv7\0".utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let mappingOffset = UInt64(cache.readUInt32LE(at: 16)), mappingCount = UInt64(cache.readUInt32LE(at: 20))
        guard mappingCount > 0, mappingCount <= 16, mappingOffset + mappingCount * 32 <= UInt64(cache.count) else { throw CocoaError(.fileReadCorruptFile) }
        for index in 0..<mappingCount {
            let offset = Int(mappingOffset + index * 32)
            func word64(_ at: Int) -> UInt64 { UInt64(cache.readUInt32LE(at: at)) | UInt64(cache.readUInt32LE(at: at + 4)) << 32 }
            let base = word64(offset), count = word64(offset + 8), fileOffset = word64(offset + 16)
            guard count > 0, base >= 0x30000000, base <= 0x3F800000, count <= 0x3F800000 - base,
                  fileOffset <= UInt64(cache.count), count <= UInt64(cache.count) - fileOffset else { throw CocoaError(.fileReadCorruptFile) }
            try ram.writeBytes(cache.subdata(in: Int(fileOffset)..<Int(fileOffset + count)), at: UInt32(base))
        }
    }

    private func run(entry: UInt32, registers: [UInt32], stackWords: [UInt32] = []) throws {
        cpu.reset()
        cpu.fpexc = ARMv7CPU.fpexcEnableBit
        cpu.cpsr.thumbState = true
        for (index, value) in registers.enumerated() { cpu.registers[index] = value }
        for (index, word) in stackWords.enumerated() { try ram.writeWord32(word, at: stack + UInt32(index * 4)) }
        cpu.registers.sp = stack
        cpu.registers.lr = returnAddress | 1
        cpu.registers.pc = entry
        cpu.breakpoints = [returnAddress]
        _ = cpu.run(maxUnits: 100_000)
        XCTAssertNil(cpu.lastError)
        XCTAssertEqual(cpu.hitBreakpoint, returnAddress)
    }

    /// a native dispatch slot, entered the way a wrapper's `bx` enters it
    private func slot(_ number: UInt32, token: UInt32, _ arguments: [UInt32] = []) throws -> UInt32 {
        for (index, word) in arguments.dropFirst(3).enumerated() { try ram.writeWord32(word, at: stack + UInt32(index * 4)) }
        cpu.registers[0] = token
        for (index, word) in arguments.prefix(3).enumerated() { cpu.registers[index + 1] = word }
        cpu.registers.sp = stack
        let function = try XCTUnwrap(cpu.nativeFunctions[BrightonIOSGL.slotBase + number * 4])
        XCTAssertTrue(function(cpu))
        return cpu.registers[0]
    }

    private func pixel(_ read: (Int32, Int32, Int32, Int32, UInt32, UInt32, UnsafeMutableRawPointer?) -> Void, x: Int32 = 0, y: Int32 = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { read(x, y, 1, 1, 0x1908, 0x1401, $0.baseAddress) }
        return bytes
    }

    func testEAGLContextSurfacesAndPresentation() throws {
        try checkEAGL(device: .iPodTouch4, cacheVariable: "BRIGHTON_GL_CACHE")
    }

    func testIOS5EAGLContextSurfacesAndPresentation() throws {
        try checkEAGL(device: .iPad1, cacheVariable: "BRIGHTON_GL_IOS5_CACHE")
    }

    func testIOS5EntriesAndNativeMemsetMatchTheSharedCache() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_GL_IOS5_CACHE"] else {
            throw XCTSkip("set BRIGHTON_GL_IOS5_CACHE")
        }
        try loadCache(Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
        for field in Mirror(reflecting: BrightonIOSGLFirmware.ios5.engine!).children {
            if let entry = field.value as? BrightonIOSGLFirmware.Function {
                XCTAssertEqual(try ram.readBytes(entry.signature.count, at: entry.unslidAddress), Data(entry.signature), field.label ?? "entry")
            }
        }
        let routines = BrightonIOSGL.Routines.sharedCache(slide: 0, device: .iPad1)
        for (address, bytes) in routines.signatures {
            XCTAssertEqual(try ram.readBytes(bytes.count, at: address), Data(bytes))
        }
        let destination: UInt32 = 0x3D200003
        try ram.writeBytes(Data(repeating: 7, count: 8192), at: destination - 3)
        try run(entry: routines.memset & ~1, registers: [destination, 0x5A, 4109])
        XCTAssertEqual(cpu.registers[0], destination)
        XCTAssertEqual(try ram.readBytes(3, at: destination - 3), Data(repeating: 7, count: 3))
        XCTAssertEqual(try ram.readBytes(4109, at: destination), Data(repeating: 0x5A, count: 4109))
        XCTAssertEqual(try ram.readByte(at: destination + 4109), 7)
    }

    func testIOS5RejectsAnUnknownGLEngineEntry() throws {
        let memory = FlatPhysicalMemory(length: 0x4000)
        let processor = ARMv7CPU(memory: memory)
        processor.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x4000)
        processor.cpsr.thumbState = true
        // rejection happens before the allocator or host backend can be entered
        let entry = BrightonIOSGLFirmware.ios5.engine!.createContext
        try memory.writeBytes(Data(entry.signature), at: 0x3000)
        try memory.writeByte(0, at: 0x3000)
        let unused = BrightonGLBackend(create: { _, _ in XCTFail("unexpected host context"); return -1 },
            destroy: { _ in -1 }, error: { _, _ in -1 }, arity: { _ in -1 }, string: { _, _, _, _, _ in -1 },
            execute: { _, _, _, _, _, _, _ in -1 }, imageBind: { _, _, _, _, _ in -1 },
            imageUpload: { _, _, _, _, _, _, _ in -1 }, imagePresent: { _, _ in -1 },
            drawable: { _, _, _, _, _ in -1 }, imageRead: { _, _, _, _, _, _, _ in -1 })
        BrightonIOSGL.install(on: processor, sharedCacheSlide: 0x3000 &- entry.unslidAddress, device: .iPad1,
            backend: unused, report: { self.messages.append($0) })
        XCTAssertFalse(try XCTUnwrap(processor.nativeFunctions[0x3000])(processor))
        XCTAssertNil(processor.nativeFunctions[0x3000])
        XCTAssertTrue(messages.contains { $0.contains("differs from 9B206") })
    }

    func testRetailSGXRejectsShaderBinariesWithoutReadingPayloads() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_GL_CACHE"] else {
            throw XCTSkip("set BRIGHTON_GL_CACHE to the read-only 10B500 cache")
        }
        try loadCache(Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
        let binary: UInt32 = 0x324F6134
        XCTAssertEqual(try ram.readBytes(20, at: binary), Data([0x48, 0xF2, 0x90, 0x31, 0x42, 0x5A, 0x00, 0x2A,
            0x02, 0xBF, 0x08, 0x44, 0x4F, 0xF4, 0xA0, 0x61, 0x01, 0x80, 0x70, 0x47]))
        let nativeContext: UInt32 = 0x3D100000
        let error = nativeContext + 33680
        for words in [[UInt32(0), UInt32.max, UInt32.max], [1, UInt32.max, 0], [UInt32.max, 0, 0]] {
            try ram.writeWord16(0, at: error)
            try run(entry: binary, registers: [nativeContext] + words, stackWords: [UInt32.max, UInt32.max])
            XCTAssertEqual(try ram.readWord16(at: error), 0x500)
        }
    }

    func testRetailSGXHasNo3DDispatch() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_GL_CACHE"] else { throw XCTSkip("set BRIGHTON_GL_CACHE") }
        try loadCache(Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
        let nativeContext: UInt32 = 0x3D100000, front: UInt32 = 0x3D120000, back: UInt32 = 0x3D124000
        try ram.writeWord32(front, at: nativeContext + 33244)
        try ram.writeWord32(back, at: nativeContext + 33248)
        try ram.writeByte(2, at: nativeContext + 38077)
        try run(entry: 0x324D214C, registers: [nativeContext])
        for slot: UInt32 in [379, 382, 678] {
            let function = try ram.readWord32(at: front + slot * 4)
            XCTAssertEqual(function, 0x3258919D)
            try ram.writeWord16(0, at: nativeContext + 33680)
            try run(entry: function & ~1, registers: [nativeContext, UInt32.max, UInt32.max, UInt32.max])
            XCTAssertEqual(try ram.readWord16(at: nativeContext + 33680), 0x502)
        }
    }

    func testRetailAttributeGroupsKeepMatricesOutsideTheCopy() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_GL_CACHE"] else { throw XCTSkip("set BRIGHTON_GL_CACHE") }
        try loadCache(Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
        let nativeContext: UInt32 = 0x3D100000, output: UInt32 = 0x3D140000
        try ram.writeWord32(0x1701, at: nativeContext + 20084)
        try run(entry: 0x325890D8, registers: [nativeContext, 0x1000, output])
        XCTAssertEqual(try ram.readWord32(at: output), 6)
        XCTAssertEqual(try ram.readWord32(at: output + 4), 0x1701)
        let viewport: [UInt32] = [3, 4, 16, 12]
        for (index, value) in viewport.enumerated() { try ram.writeWord32(value, at: nativeContext + 9056 + UInt32(index * 4)) }
        try run(entry: 0x325890D8, registers: [nativeContext, 0x800, output])
        for (index, value) in viewport.enumerated() { XCTAssertEqual(try ram.readWord32(at: output + 16 + UInt32(index * 4)), value) }
    }

    private func checkEAGL(device: BrightonDevice, cacheVariable: String) throws {
        let firmware: BrightonIOSGLFirmware = device == .iPad1 ? .ios5 : .ios6
        let environment = ProcessInfo.processInfo.environment
        guard let cachePath = environment[cacheVariable], let libraryPath = environment["BRIGHTON_GL_HOST_LIBRARY"] else {
            throw XCTSkip("set BRIGHTON_GL_CACHE and BRIGHTON_GL_HOST_LIBRARY")
        }
        try loadCache(Data(contentsOf: URL(fileURLWithPath: cachePath), options: .mappedIfSafe))
        guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else { return XCTFail("cannot load host EGL backend") }
        defer { XCTAssertEqual(dlclose(library), 0) }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let found = dlsym(library, name) else { throw CocoaError(.executableLink) }
            return unsafeBitCast(found, to: type)
        }
        let backend = BrightonGLBackend(
            create: try symbol("brighton_ios_gl_create", as: BrightonGLCreateFunction.self),
            destroy: try symbol("brighton_ios_gl_destroy", as: BrightonGLContextFunction.self),
            error: try symbol("brighton_ios_gl_error", as: BrightonGLErrorFunction.self),
            arity: try symbol("brighton_ios_gl_arity", as: BrightonGLContextFunction.self),
            string: try symbol("brighton_ios_gl_string", as: BrightonGLStringFunction.self),
            execute: try symbol("brighton_ios_gl_execute", as: BrightonGLExecuteFunction.self),
            imageBind: try symbol("brighton_ios_gl_image_bind", as: BrightonGLImageBindFunction.self),
            imageUpload: try symbol("brighton_ios_gl_image_upload", as: BrightonGLImageUploadFunction.self),
            imagePresent: try symbol("brighton_ios_gl_image_present", as: BrightonGLImagePresentFunction.self),
            drawable: try symbol("brighton_ios_gl_drawable", as: BrightonGLDrawableFunction.self),
            imageRead: try symbol("brighton_ios_gl_image_read", as: BrightonGLImageReadFunction.self))
        let imageDestroy = try symbol("brighton_ios_gl_image_destroy", as: BrightonGLContextFunction.self)
        let hasFrame = try symbol("brighton_ios_gl_has_frame", as: (@convention(c) () -> Int32).self)
        let readPixels = try symbol("glReadPixels", as: (@convention(c) (Int32, Int32, Int32, Int32, UInt32, UInt32, UnsafeMutableRawPointer?) -> Void).self)

        // test routines for the ios allocator, the real one needs a booted process: a bump pointer, then returns
        let malloc: UInt32 = 0x3D0F0000, memset: UInt32 = 0x3D0F0100, free: UInt32 = 0x3D0F0200, cell: UInt32 = 0x3D0F0300
        let memcmp: UInt32 = 0x3D0F0400, touched: UInt32 = 0x3D0F0500
        try ram.writeBytes(Data([0x02, 0x49, 0x0A, 0x68, 0x13, 0x18, 0x0B, 0x60, 0x10, 0x46, 0x70, 0x47]), at: malloc)
        try ram.writeWord32(cell, at: malloc + 12)
        try ram.writeWord32(0x3D100000, at: cell)
        let cleared: UInt32 = 0x3D0F0600, clearRecords: UInt32 = 0x3D0F0700
        try ram.writeWord32(clearRecords, at: cleared)
        // the ios routine records each writable range before returning
        try ram.writeBytes(Data([0x03, 0x4B, 0x19, 0x68, 0x08, 0x60, 0x4A, 0x60,
                                 0x08, 0x31, 0x19, 0x60, 0x70, 0x47, 0x00, 0xBF]), at: memset)
        try ram.writeWord32(cleared, at: memset + 16)
        try ram.writeBytes(Data([0x70, 0x47]), at: free)
        // memcmp records its first argument, the ios would map the pages it reads
        try ram.writeBytes(Data([0x01, 0x4B, 0x18, 0x60, 0x70, 0x47, 0x00, 0xBF]), at: memcmp)
        try ram.writeWord32(touched, at: memcmp + 8)
        BrightonIOSGL.install(on: cpu, sharedCacheSlide: 0, device: device,
            routines: BrightonIOSGL.Routines(malloc: malloc, memset: memset | 1, free: free, memcmp: memcmp, signatures: []),
            backend: backend, report: { self.messages.append($0) })

        let create = firmware.engine!.createContext.unslidAddress, destroy = firmware.engine!.destroyContext.unslidAddress, setInteger = firmware.engine!.setInteger.unslidAddress
        let texImage = firmware.engine!.texImageIOSurface.unslidAddress, swapSetLayer = firmware.engine!.swapSetLayer.unslidAddress
        let out: UInt32 = 0x3D020000, front: UInt32 = 0x3D010000, back: UInt32 = 0x3D012000
        XCTAssertEqual(hasFrame(), 0)
        for table in [front, back] { try ram.writeWord32(0xCAFE1234, at: table + UInt32(firmware.slotCount * 4)) }

        // EAGL passes the output word, pixel format, sharegroup and front table, then the back table on the stack
        try run(entry: create, registers: [out, 0x3D030000, 0x3D031000, front], stackWords: [back, 8])
        XCTAssertEqual(messages, [])
        let token = try ram.readWord32(at: out)
        XCTAssertEqual(token & 0xFFFF0000, 0xB1600000)
        for table in [front, back] {
            for number in [0, 5, 10, 117, firmware.slotCount - 1] {
                XCTAssertEqual(try ram.readWord32(at: table + UInt32(number * 4)), (BrightonIOSGL.slotBase + UInt32(number) * 4) | 1)
            }
        }
        XCTAssertEqual(try ram.readWord32(at: cell), 0x3D100000 + 1440)
        for table in [front, back] { XCTAssertEqual(try ram.readWord32(at: table + UInt32(firmware.slotCount * 4)), 0xCAFE1234) }

        XCTAssertEqual(try ram.readWord32(at: cleared), clearRecords + 32)
        for (index, expected) in [(UInt32(0x3D100000), UInt32(1440)), (out, 4), (front, UInt32(firmware.slotCount * 4)), (back, UInt32(firmware.slotCount * 4))].enumerated() {
            XCTAssertEqual(try ram.readWord32(at: clearRecords + UInt32(index * 8)), expected.0)
            XCTAssertEqual(try ram.readWord32(at: clearRecords + UInt32(index * 8 + 4)), expected.1)
        }

        // a second context of the same sharegroup shares objects, another sharegroup does not
        try run(entry: create, registers: [out + 4, 0x3D030000, 0x3D031000, front + 0x4000], stackWords: [back + 0x4000, 8])
        let sibling = try ram.readWord32(at: out + 4)
        XCTAssertNotEqual(sibling, token)
        XCTAssertEqual(messages, [])
        XCTAssertEqual(try slot(98, token: token, [1, 0x3D020100]), 0)
        let shared = try ram.readWord32(at: 0x3D020100)
        XCTAssertNotEqual(shared, 0)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, shared]), 0)
        XCTAssertEqual(try slot(145, token: sibling, [shared]), 1)

        // glGetString comes from ios memory the host wrote at creation
        let version = try slot(117, token: token, [0x1F02])
        XCTAssertNotEqual(version, 0)
        XCTAssertEqual(try ram.readBytes(22, at: version), Data("OpenGL ES 2.0 Brighton".utf8))
        let extensions = try ram.readBytes(1024, at: try slot(117, token: token, [0x1F03]))
        XCTAssertFalse(String(decoding: extensions.prefix { $0 != 0 }, as: UTF8.self).contains("PVRTC"))
        let privateList = try slot(117, token: token, [0x8A1E])
        XCTAssertNotEqual(privateList, 0)
        XCTAssertEqual(try ram.readBytes(1, at: privateList), Data([0]))
        XCTAssertEqual(try slot(117, token: token, [0x1234]), 0)
        XCTAssertEqual(try slot(102, token: token), 0x500)

        // slots without an ES2 call report a GL error instead of crashing the wrapper
        XCTAssertEqual(try slot(844, token: token), 0)
        XCTAssertEqual(try slot(102, token: token), 0x502)
        XCTAssertTrue(messages.contains { $0.contains("slot 844") })
        XCTAssertEqual(try slot(5, token: 0x12345678, [0xDE1, 1]), 0)

        // an IOSurface the ios wrote on the CPU becomes the texture content
        func surface(id: UInt32, at object: UInt32, pixels: UInt32, rowBytes: UInt32, seed: UInt32, format: UInt32 = 0x42475241, pixelBytes: UInt32 = 4, width: UInt32 = 4, height: UInt32 = 4) throws {
            let client = object + 0x100, seedBlock = object + 0x200
            try ram.writeWord32(client, at: object + 8)
            try ram.writeWord32(pixels, at: client + 8)
            let fields: [(Int, Int, UInt32)] = [(16, 64, seedBlock), (24, 16, id), (32, 24, width), (36, 28, height),
                (40, 32, rowBytes), (44, 36, 0), (48, 40, format), (64, 56, pixelBytes)]
            for (ios6, ios5, value) in fields {
                try ram.writeWord32(value, at: client + UInt32(device == .iPad1 ? ios5 : ios6))
            }
            try ram.writeWord32(seed, at: seedBlock + 8)
        }
        func description(id: UInt32, format: UInt32 = 0x80E1, type: UInt32 = 0x1401, width: UInt32 = 4, height: UInt32 = 4) throws -> UInt32 {
            let words: [UInt32] = [id, 0xDE1, format == 0x80E1 ? 0x1908 : format, width, height, format, type, 0, 0]
            for (index, word) in words.enumerated() { try ram.writeWord32(word, at: 0x3D020200 + UInt32(index * 4)) }
            return 0x3D020200
        }
        func bindSurface(_ object: UInt32, id: UInt32, format: UInt32 = 0x80E1, type: UInt32 = 0x1401, width: UInt32 = 4, height: UInt32 = 4) throws -> UInt32 {
            cpu.registers[2] = object
            XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[texImage])(cpu))
            cpu.registers[0] = token
            cpu.registers[1] = 0x38E
            cpu.registers[2] = try description(id: id, format: format, type: type, width: width, height: height)
            cpu.registers.sp = stack
            cpu.registers.lr = returnAddress | 1
            cpu.breakpoints = [returnAddress]
            if !(try XCTUnwrap(cpu.nativeFunctions[setInteger])(cpu)) {
                // the driver handed the call to ios code
                _ = cpu.run(maxUnits: 100_000)
                XCTAssertNil(cpu.lastError)
                XCTAssertEqual(cpu.hitBreakpoint, returnAddress)
            }
            return cpu.registers[0]
        }
        let objectA: UInt32 = 0x3D200000, pixelsA: UInt32 = 0x3D210000
        try ram.writeBytes(Data((0..<16).flatMap { _ in [10, 20, 30, 255] as [UInt8] }), at: pixelsA)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 1)
        XCTAssertEqual(try slot(98, token: token, [1, 0x3D020100]), 0)
        let textureA = try ram.readWord32(at: 0x3D020100)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        // ios updates text in an existing surface without another gliSetInteger call
        try ram.writeBytes(Data([7, 8, 9, 255]), at: pixelsA + 60)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        XCTAssertEqual(try slot(674, token: token, [1, 0x3D020100]), 0)
        let framebuffer = try ram.readWord32(at: 0x3D020100)
        XCTAssertEqual(try slot(672, token: token, [0x8D40, framebuffer]), 0)
        // glFramebufferTexture2D has five words, two of them on the stack
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureA, 0]), 0)
        XCTAssertEqual(try slot(675, token: token, [0x8D40]), 0x8CD5)
        XCTAssertEqual(pixel(readPixels), [30, 20, 10, 255])
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [9, 8, 7, 255])
        try ram.writeBytes(Data([10, 20, 30, 255]), at: pixelsA + 60)
        // unchanged bytes keep the texture, new bytes under the same seed upload again (the seed alone repeats across processes)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [30, 20, 10, 255])
        // rebinding an attached surface must not restore stale cpu pixels over gpu output
        XCTAssertEqual(try slot(12, token: token, [0, Float(1).bitPattern, 0, Float(1).bitPattern]), 0)
        XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
        XCTAssertEqual(pixel(readPixels), [0, 255, 0, 255])
        // a GPU write changes the IOSurface seed while ios CPU bytes still hold the old frame
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 2)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [0, 255, 0, 255])
        try ram.writeBytes(Data([1, 2, 3, 255]), at: pixelsA + 60)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        XCTAssertEqual(pixel(readPixels), [0, 255, 0, 255])
        try ram.writeBytes(Data((0..<16).flatMap { _ in [1, 2, 3, 255] as [UInt8] }), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [3, 2, 1, 255])
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 2)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [3, 2, 1, 255])

        // the real IOSurface lock maps an imported surface through IOKit's output descriptor
        let ioMethod: UInt32 = 0x3D0F0800, lockRecords: UInt32 = 0x3D0F0A00, lockLog: UInt32 = 0x3D0F0B00
        try ram.writeWord32(1, at: device == .iPad1 ? 0x3F2D48C0 : 0x3A5D8918)
        try ram.writeWord32(lockLog, at: lockRecords)
        try ram.writeBytes(Data([0x08, 0x4B, 0x1A, 0x68, 0x11, 0x60, 0x00, 0x98, 0x40, 0x68, 0x50, 0x60, 0x08, 0x32, 0x1A, 0x60, 0x02, 0x29, 0x05, 0xD1, 0x04, 0x9B, 0x18, 0x68, 0x00, 0x28, 0x01, 0xD1, 0x02, 0x4A, 0x1A, 0x60, 0x00, 0x20, 0x70, 0x47, 0x00, 0x0A, 0x0F, 0x3D, 0x00, 0x00, 0x21, 0x3D]), at: ioMethod)
        // the cache's ARM import stub enters the test IOKit implementation in Thumb state
        let ioStub: UInt32 = device == .iPad1 ? 0x35C5F1B0 : 0x34F74130
        try ram.writeWord32(0xE59FC000, at: ioStub)
        try ram.writeWord32(0xE12FFF1C, at: ioStub + 4)
        try ram.writeWord32(ioMethod | 1, at: ioStub + 8)

        // a CPU lock receives GPU pixels once, later locks keep the CPU's edits
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureA, 0]), 0)
        XCTAssertEqual(try slot(12, token: token, [0, 0, Float(1).bitPattern, Float(1).bitPattern]), 0)
        XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
        try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [objectA + 0x100, 1, 0])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try ram.readBytes(4, at: pixelsA), Data([255, 0, 0, 255]))
        try ram.writeByte(123, at: pixelsA)
        try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [objectA + 0x100, 1, 0])
        XCTAssertEqual(try ram.readByte(at: pixelsA), 123)

        // padding must also fit the bound when the last visible row is tiny
        for height: UInt32 in [1, 4] {
            XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
            XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureA, 0]), 0)
            try ram.writeWord32(height, at: objectA + (device == .iPad1 ? 0x11C : 0x124))
            try ram.writeWord32(128 << 20, at: objectA + (device == .iPad1 ? 0x120 : 0x128))
            try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [objectA + 0x100, 1, 0])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(try ram.readByte(at: pixelsA), 123)
            XCTAssertTrue(messages.contains { $0.contains("read back of IOSurface 5 exceeds") })
        }
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 2)

        XCTAssertEqual(try slot(12, token: token, [0, Float(1).bitPattern, 0, Float(1).bitPattern]), 0)

        // recycled storage must not inherit its old uploaded seed after a page-in retry
        XCTAssertEqual(imageDestroy(5), 0)
        try surface(id: 5, at: objectA, pixels: 0x50000000, rowBytes: 16, seed: 2)
        try ram.writeWord32(0, at: touched)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(try ram.readWord32(at: touched), 0x50000000)
        XCTAssertTrue(messages.contains { $0.contains("IOSurface 5 (") && $0.contains("pixels are not readable") })
        // an unreadable source never marks its seed uploaded, later mapped pixels must be copied
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 2)
        try ram.writeBytes(Data((0..<16).flatMap { _ in [7, 8, 9, 255] as [UInt8] }), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [9, 8, 7, 255])

        // an imported client with no base address maps before its first host upload
        try ram.writeWord32(lockLog, at: lockRecords)
        XCTAssertEqual(imageDestroy(5), 0)
        try surface(id: 5, at: objectA, pixels: 0, rowBytes: 16, seed: 2)
        XCTAssertEqual(try bindSurface(objectA, id: 5), 0)
        XCTAssertEqual(pixel(readPixels), [9, 8, 7, 255])
        XCTAssertEqual(try ram.readWord32(at: objectA + 0x108), pixelsA)
        XCTAssertEqual(try ram.readWord32(at: lockRecords), lockLog + 16)
        XCTAssertEqual(try ram.readWord32(at: lockLog), 2)
        XCTAssertEqual(try ram.readWord32(at: lockLog + 4), 1)
        XCTAssertEqual(try ram.readWord32(at: lockLog + 8), 3)
        XCTAssertEqual(try ram.readWord32(at: lockLog + 12), 1)
        // recreated storage can hold cpu pixels even when the prior image was a gpu target
        try ram.writeBytes(Data([17, 18, 19, 255]), at: pixelsA + 60)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [19, 18, 17, 255])

        // pages the host cannot read are first mapped by the ios, then the call is retried
        let objectC: UInt32 = 0x3D250000
        try surface(id: 11, at: objectC, pixels: 0x50000000, rowBytes: 16, seed: 1)
        XCTAssertEqual(try slot(98, token: token, [1, 0x3D020100]), 0)
        let textureC = try ram.readWord32(at: 0x3D020100)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureC]), 0)
        try ram.writeWord32(0, at: touched)
        XCTAssertEqual(try bindSurface(objectC, id: 11), 0)
        XCTAssertEqual(try ram.readWord32(at: touched), 0x50000000)
        XCTAssertTrue(messages.contains { $0.contains("IOSurface 11 (") && $0.contains("pixels are not readable") })
        // a bind must not page in a source that never supplied cpu pixels
        try ram.writeWord32(0, at: touched)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureC]), 0)
        XCTAssertEqual(try ram.readWord32(at: touched), 0)
        // gpu ownership survives the first readable upload of a previously unmapped surface
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureC, 0]), 0)
        let pixelsC: UInt32 = 0x3D260000
        try surface(id: 11, at: objectC, pixels: pixelsC, rowBytes: 16, seed: 2)
        try ram.writeBytes(Data((0..<16).flatMap { _ in [1, 2, 3, 255] as [UInt8] }), at: pixelsC)
        XCTAssertEqual(try bindSurface(objectC, id: 11), 0)
        XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
        try ram.writeBytes(Data([17, 18, 19, 255]), at: pixelsC + 60)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureC]), 0)
        XCTAssertEqual(pixel(readPixels), [0, 255, 0, 255])
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureA, 0]), 0)

        let planarObject: UInt32 = 0x3D500000, planarPixels: UInt32 = 0x3D501000
        let planarClient = planarObject + 0x100
        let planeProfile = try XCTUnwrap(firmware.surfacePlanes)
        for fourcc in [UInt32(0x34323076), UInt32(0x34323066)] {
            let planarID: UInt32 = fourcc == 0x34323076 ? 31 : 32
            try surface(id: planarID, at: planarObject, pixels: planarPixels, rowBytes: 8, seed: 9, format: fourcc, pixelBytes: 1)
            try ram.writeWord32(64, at: planarClient + planeProfile.allocation)
            try ram.writeWord32(2, at: planarClient + planeProfile.count)
            let planes: [[UInt32]] = [[4,4,32,0,8,0,0x01010001,0,0,0], [2,2,16,32,8,0,0x01010002,0,0,0]]
            for (plane, record) in planes.enumerated() {
                for (index, word) in record.enumerated() {
                    try ram.writeWord32(word, at: planarClient + planeProfile.first + UInt32(plane * 40 + index * 4))
                }
            }
            try ram.writeBytes(Data(repeating: 40, count: 32) + Data([17,201,17,201,0,0,0,0,17,201,17,201]), at: planarPixels)
            XCTAssertEqual(try slot(98, token: token, [2, 0x3D020100]), 0)
            for plane in 0..<2 {
                let texture = try ram.readWord32(at: 0x3D020100 + UInt32(plane * 4))
                XCTAssertEqual(try slot(5, token: token, [0xDE1, texture]), 0)
                let size: UInt32 = plane == 0 ? 4 : 2, format: UInt32 = plane == 0 ? 0x1909 : 0x190A
                let values: [UInt32] = [planarID, 0xDE1, format, size, size, format, 0x1401, UInt32(plane), 0]
                for (index, word) in values.enumerated() { try ram.writeWord32(word, at: 0x3D020200 + UInt32(index * 4)) }
                cpu.registers[2] = planarObject
                XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[texImage])(cpu))
                try run(entry: setInteger, registers: [token, 0x38E, 0x3D020200])
                XCTAssertEqual(cpu.registers[0], 0)
                XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, texture, 0]), 0)
                XCTAssertEqual(pixel(readPixels), plane == 0 ? [40,0,0,255] : [17,201,0,255])
            }
            for (index, word) in [planarID, 0xDE1, 0x8227, 2, 2, 0x8227, 0x1401, 1, 0].enumerated() {
                try ram.writeWord32(word, at: 0x3D020200 + UInt32(index * 4))
            }
            cpu.registers[2] = planarObject
            XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[texImage])(cpu))
            try run(entry: setInteger, registers: [token, 0x38E, 0x3D020200])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(pixel(readPixels), [17,201,0,255])
            XCTAssertEqual(try slot(12, token: token, [Float(0.25).bitPattern, Float(0.5).bitPattern, 0, 0]), 0)
            XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
            try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [planarClient, 1, 0])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(try ram.readBytes(4, at: planarPixels), Data([40,40,40,40]))
            XCTAssertEqual(try ram.readBytes(8, at: planarPixels + 32), Data([64,128,64,128,0,0,0,0]))
            try ram.writeByte(211, at: planarPixels + 32)
            try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [planarClient, 1, 0])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(try ram.readByte(at: planarPixels + 32), 211)
            XCTAssertEqual(try slot(12, token: token, [Float(0.5).bitPattern, Float(0.25).bitPattern, 0, 0]), 0)
            XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
            try run(entry: firmware.engine!.surfaceLock.unslidAddress, registers: [planarClient, 1, 0])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(try ram.readBytes(4, at: planarPixels + 32), Data([128,64,128,64]))
            XCTAssertEqual(try slot(59, token: token, [2, 0x3D020100]), 0)
        }
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureA, 0]), 0)

        // descriptions the host cannot alias are refused and reported
        let before = messages.count
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x1908), 0)
        XCTAssertNotEqual(try bindSurface(objectA, id: 6), 0)
        XCTAssertEqual(messages.count, before + 2)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 16, seed: 2, format: 0x4C303038)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5), 0)

        // the untagged bgra surface observed on ios 6 keeps its padded rows and channel order
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 20, seed: 3, format: 0, pixelBytes: 0x0101_0004)
        try ram.writeBytes(Data([13, 27, 61, 255]), at: pixelsA)
        try ram.writeBytes(Data([71, 33, 17, 255]), at: pixelsA + 72)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        let untaggedBind = try bindSurface(objectA, id: 5)
        XCTAssertEqual(untaggedBind, 0, messages.suffix(4).joined(separator: "\n"))
        XCTAssertEqual(pixel(readPixels), [61, 27, 13, 255])
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [17, 33, 71, 255])
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x1908), 0)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 20, seed: 3, format: 0, pixelBytes: 4)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5), 0)

        // L008 has padded single-byte rows, ES2 gives it opaque grayscale samples
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 8, seed: 3, format: 0x4C303038, pixelBytes: 1)
        try ram.writeBytes(Data([11, 12, 13, 14, 99, 99, 99, 99, 21, 22, 23, 24, 99, 99, 99, 99,
                                 31, 32, 33, 34, 99, 99, 99, 99, 41, 42, 43, 44]), at: pixelsA)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureA]), 0)
        XCTAssertEqual(try bindSurface(objectA, id: 5, format: 0x1909), 0)
        XCTAssertEqual(pixel(readPixels), [11, 11, 11, 255])
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [44, 44, 44, 255])
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 3, seed: 4, format: 0x4C303038, pixelBytes: 1)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x1909), 0)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 8, seed: 4, format: 0x4C303038, pixelBytes: 4)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x1909), 0)

        // core animation's a008 mask has single-byte coverage and may have an odd width
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 8, seed: 5,
                    format: 0x4130_3038, pixelBytes: 0x0101_0001, width: 3)
        try ram.writeBytes(Data([0, 64, 128, 255, 99, 99, 99, 99, 255, 128, 64, 0, 99, 99, 99, 99,
                                 0, 64, 128, 255, 99, 99, 99, 99, 255, 128, 64, 0]), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5, format: 0x1906, width: 3), 0)
        XCTAssertEqual(pixel(readPixels), [0, 0, 0, 0])
        XCTAssertEqual(pixel(readPixels, x: 2), [0, 0, 0, 128])
        XCTAssertEqual(pixel(readPixels, x: 0, y: 1), [0, 0, 0, 255])
        XCTAssertEqual(pixel(readPixels, x: 2, y: 3), [0, 0, 0, 64])

        // 9B206 icon labels are luminance alpha surfaces with no pixel format, the coverage must stay in alpha
        let labelWord: UInt32 = 0x0101_0102
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 10, seed: 6, format: 0, pixelBytes: labelWord)
        try ram.writeBytes(Data([10, 200, 20, 100, 30, 0, 40, 255, 99, 99,
                                 11, 201, 21, 101, 31, 1, 41, 254, 99, 99,
                                 12, 202, 22, 102, 32, 2, 42, 253, 99, 99,
                                 13, 203, 23, 103, 33, 3, 43, 252]), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5, format: 0x190A), 0)
        XCTAssertEqual(pixel(readPixels), [10, 10, 10, 200])
        XCTAssertEqual(pixel(readPixels, x: 1), [20, 20, 20, 100])
        XCTAssertEqual(pixel(readPixels, x: 2), [30, 30, 30, 0])
        XCTAssertEqual(pixel(readPixels, x: 3), [40, 40, 40, 255])
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [43, 43, 43, 252])
        // stock 9B206 SpringBoard also emits 0x01010002 for its 101 by 17 label textures
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 10, seed: 7, format: 0, pixelBytes: 0x0101_0002)
        try ram.writeBytes(Data([91, 42]), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5, format: 0x190A), 0)
        XCTAssertEqual(pixel(readPixels), [91, 91, 91, 42])
        XCTAssertEqual(pixel(readPixels, x: 2), [30, 30, 30, 0])
        XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [43, 43, 43, 252])
        // any other element word, a pixel format or a row narrower than two bytes a pixel is refused and reported
        let refused = messages.count
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 10, seed: 7, format: 0, pixelBytes: 0x0202)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x190A), 0)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 10, seed: 7, format: 0x4C303038, pixelBytes: labelWord)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x190A), 0)
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 7, seed: 7, format: 0, pixelBytes: labelWord)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x190A), 0)
        XCTAssertNotEqual(try bindSurface(objectA, id: 5, format: 0x190A, type: 0x8034), 0)
        XCTAssertEqual(messages.count, refused + 4)

        // 16LE555 rows carry two bytes per pixel, the host expands them to opaque rgb
        try surface(id: 5, at: objectA, pixels: pixelsA, rowBytes: 8, seed: 5, format: 0x4C353535, pixelBytes: 2)
        try ram.writeBytes(Data([0x00, 0x7C, 0x1F, 0x00, 0xE0, 0x03, 0xFF, 0x7F] + [UInt8](repeating: 0, count: 24)), at: pixelsA)
        XCTAssertEqual(try bindSurface(objectA, id: 5, type: 0x8034), 0)
        XCTAssertEqual(pixel(readPixels), [255, 0, 0, 255])
        XCTAssertEqual(pixel(readPixels, x: 1), [0, 0, 255, 255])
        XCTAssertEqual(pixel(readPixels, x: 2), [0, 255, 0, 255])
        XCTAssertEqual(pixel(readPixels, x: 3), [255, 255, 255, 255])

        // CoreAnimation renders into a second IOSurface and presents it
        let objectB: UInt32 = 0x3D220000
        try surface(id: 7, at: objectB, pixels: 0x3D230000, rowBytes: 16, seed: 1)
        XCTAssertEqual(try slot(98, token: token, [1, 0x3D020100]), 0)
        let textureB = try ram.readWord32(at: 0x3D020100)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureB]), 0)
        XCTAssertEqual(try bindSurface(objectB, id: 7), 0)
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureB, 0]), 0)
        XCTAssertEqual(try slot(12, token: token, [0, 0, 0x3F800000, 0x3F800000]), 0)
        XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
        XCTAssertEqual(pixel(readPixels), [0, 0, 255, 255])
        XCTAssertEqual(hasFrame(), 0)
        cpu.registers[2] = objectB
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[swapSetLayer])(cpu))
        XCTAssertEqual(hasFrame(), 1)
        // a surface drawn only on the CPU leaves the existing scanout path alone
        let unknown: UInt32 = 0x3D240000
        try surface(id: 9, at: unknown, pixels: pixelsA, rowBytes: 16, seed: 1)
        cpu.registers[2] = unknown
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[swapSetLayer])(cpu))
        XCTAssertFalse(messages.contains { $0.contains("presenting") })

        // the real framebuffer entry calls its owning implementation with the original transaction
        let eagl: UInt32 = 0x3D250000, storage: UInt32 = 0x3D250100, iosFramebuffer: UInt32 = 0x3D250200
        let signal: UInt32 = 0x3D250400, signaled: UInt32 = 0x3D250500
        let privateOffset = try ram.readWord32(at: firmware.engine!.privateOffset)
        try ram.writeWord32(storage, at: eagl + privateOffset)
        try ram.writeWord32(token, at: storage + 0x10)
        try ram.writeWord32(signal | 1, at: iosFramebuffer + 0x160)
        try ram.writeBytes(Data([0x03, 0x4B, 0x18, 0x60, 0x59, 0x60, 0x9A, 0x60, 0x00, 0x20, 0x70, 0x47, 0x00, 0xBF, 0x00, 0xBF]), at: signal)
        try ram.writeWord32(signaled, at: signal + 16)
        for (entry, transaction) in [(firmware.engine!.swapNotification.unslidAddress, UInt32(41)), (firmware.engine!.swapNotification.unslidAddress, UInt32(42))] {
            try run(entry: entry, registers: [eagl, 0, iosFramebuffer, transaction], stackWords: [2])
            XCTAssertEqual(cpu.registers[0], 0)
            XCTAssertEqual(try ram.readWord32(at: signaled), iosFramebuffer)
            XCTAssertEqual(try ram.readWord32(at: signaled + 4), transaction)
            XCTAssertEqual(try ram.readWord32(at: signaled + 8), 2)
            XCTAssertFalse(messages.contains { $0.contains("signal failed") })
        }

        // software EAGL contexts retain their ios notification path
        try ram.writeWord32(0, at: storage + 0x10)
        cpu.registers[0] = eagl
        cpu.registers[2] = iosFramebuffer
        cpu.registers[3] = 43
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[firmware.engine!.swapNotification.unslidAddress])(cpu))
        try ram.writeWord32(token, at: storage + 0x10)

        // a rejected ios framebuffer signal stays visible at the driver boundary
        try ram.writeWord32(0, at: iosFramebuffer + 0x160)
        try run(entry: firmware.engine!.swapNotification.unslidAddress, registers: [eagl, 0, iosFramebuffer, 43], stackWords: [0])
        XCTAssertEqual(cpu.registers[0], 0xE00002C2)
        XCTAssertTrue(messages.contains { $0.contains("transaction 43 signal failed") })

        // glMapBufferOES gives the ios a zeroed block of the store's size, the unmap uploads it and frees it
        XCTAssertEqual(try slot(644, token: token, [1, 0x3D020100]), 0)
        let mapped = try ram.readWord32(at: 0x3D020100)
        XCTAssertEqual(try slot(642, token: token, [0x8892, mapped]), 0)
        XCTAssertEqual(try slot(646, token: token, [0x8892, 16, 0, 0x88E8]), 0)
        XCTAssertEqual(try slot(102, token: token), 0)
        let clearedBefore = try ram.readWord32(at: cleared)
        try run(entry: BrightonIOSGL.slotBase + 649 * 4, registers: [token, 0x8892, 0x88B9])
        let block = cpu.registers[0]
        XCTAssertNotEqual(block, 0)
        XCTAssertEqual(try ram.readWord32(at: cleared), clearedBefore + 8)
        XCTAssertEqual(try ram.readWord32(at: clearedBefore), block)
        XCTAssertEqual(try ram.readWord32(at: clearedBefore + 4), 16)
        try ram.writeBytes(Data((1...16).map { UInt8($0) }), at: block)
        try run(entry: BrightonIOSGL.slotBase + 649 * 4, registers: [token, 0x8892, 0x88B9])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(102, token: token), 0x502)
        try run(entry: BrightonIOSGL.slotBase + 650 * 4, registers: [token, 0x8892])
        XCTAssertEqual(cpu.registers[0], 1)
        XCTAssertEqual(try slot(102, token: token), 0)
        try run(entry: BrightonIOSGL.slotBase + 650 * 4, registers: [token, 0x8892])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(102, token: token), 0x502)
        try run(entry: BrightonIOSGL.slotBase + 649 * 4, registers: [token, 0x8892, 0x88B8])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(102, token: token), 0x500)
        try run(entry: BrightonIOSGL.slotBase + 649 * 4, registers: [token, 0x8893, 0x88B9])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(102, token: token), 0x502)
        XCTAssertEqual(try slot(642, token: token, [0x8892, 0]), 0)

        // unprovided integers fail visibly
        cpu.registers[0] = token
        cpu.registers[1] = 0x2C1
        cpu.registers[2] = 0x3D020200
        XCTAssertTrue(try XCTUnwrap(cpu.nativeFunctions[setInteger])(cpu))
        XCTAssertNotEqual(cpu.registers[0], 0)

        // a texture read gets one ios page-in attempt, an invalid range still fails visibly
        try ram.writeWord32(0, at: touched)
        try run(entry: BrightonIOSGL.slotBase + 301 * 4,
                registers: [token, 0xDE1, 0, 0x1908], stackWords: [4, 4, 0, 0x1908, 0x1401, 0x50000000])
        XCTAssertEqual(try ram.readWord32(at: touched), 0x50000000)
        XCTAssertTrue(messages.contains { $0.contains("slot 301 failed with -9") })

        // a sparse write outside the former hash samples must refresh a CPU IOSurface over 4 MiB
        let largeObject: UInt32 = 0x3D290000, largePixels: UInt32 = 0x3D400000
        let largeWidth: UInt32 = 1024, largeHeight: UInt32 = 1025
        try ram.writeBytes(Data(repeating: 0, count: Int(largeWidth * largeHeight * 4)), at: largePixels)
        try surface(id: 513, at: largeObject, pixels: largePixels, rowBytes: largeWidth * 4, seed: 1,
                    width: largeWidth, height: largeHeight)
        XCTAssertEqual(try slot(5, token: token, [0xDE1, textureB]), 0)
        XCTAssertEqual(try bindSurface(largeObject, id: 513, width: largeWidth, height: largeHeight), 0)
        XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureB, 0]), 0)
        XCTAssertEqual(pixel(readPixels, x: 25), [0, 0, 0, 0])
        try ram.writeBytes(Data([3, 7, 11, 255]), at: largePixels + 100)
        // even an unchanged seed cannot hide a CPU write from the content check
        XCTAssertEqual(try bindSurface(largeObject, id: 513, width: largeWidth, height: largeHeight), 0)
        XCTAssertEqual(pixel(readPixels, x: 25), [11, 7, 3, 255])
        XCTAssertEqual(imageDestroy(513), 0)

        // RGB565 EAGL storage must bind and present through the ios window callbacks
        let window: UInt32 = 0x3D260000, attachWindow: UInt32 = 0x3D261000, detachWindow: UInt32 = 0x3D261020
        let beginWindow: UInt32 = 0x3D261040, swapWindow: UInt32 = 0x3D261060, propertiesWindow: UInt32 = 0x3D261080
        let windowRecord: UInt32 = 0x3D261100, windowSurface: UInt32 = 0x3D270000, nextSurface: UInt32 = 0x3D280000
        // attach records the display format and driver callbacks; begin returns the window's current surface
        try ram.writeBytes(Data([0x02, 0x4B, 0x18, 0x60, 0x59, 0x60, 0x9A, 0x60, 0x01, 0x20, 0x70, 0x47]), at: attachWindow)
        try ram.writeWord32(windowRecord, at: attachWindow + 12)
        for entry in [detachWindow, swapWindow] { try ram.writeBytes(Data([0x01, 0x20, 0x70, 0x47]), at: entry) }
        try ram.writeBytes(Data([0xC0, 0x69, 0x70, 0x47]), at: beginWindow)
        try ram.writeBytes(Data([0x00, 0x20, 0x70, 0x47]), at: propertiesWindow)
        for (index, word) in [UInt32(2), attachWindow | 1, detachWindow | 1, beginWindow | 1, swapWindow | 1, 0, propertiesWindow | 1, windowSurface].enumerated() {
            try ram.writeWord32(word, at: window + UInt32(index * 4))
        }
        try surface(id: 511, at: windowSurface, pixels: 0x3D270800, rowBytes: 16, seed: 1)
        try surface(id: 512, at: nextSurface, pixels: 0x3D280800, rowBytes: 16, seed: 1)
        let bindView = firmware.engine!.bindViewES.unslidAddress, presentView = firmware.engine!.presentViewES.unslidAddress
        try run(entry: bindView, registers: [token, window, 0, 0x8056])
        XCTAssertEqual(cpu.registers[0], 0)
        let priorMessages = messages.count
        for _ in 0..<16 { if try slot(102, token: token) == 0 { break } }
        XCTAssertEqual(try slot(102, token: token), 0)
        XCTAssertEqual(try slot(668, token: token, [1, out + 0x100]), 0)
        let renderbuffer = try ram.readWord32(at: out + 0x100)
        XCTAssertEqual(try slot(674, token: token, [1, out + 0x100]), 0)
        let eaglFramebuffer = try ram.readWord32(at: out + 0x100)
        for (format, retained): (UInt32, UInt32) in [(0x8D62, 0), (0x8058, 0), (0x8D62, 1), (0x8058, 1)] {
            try ram.writeWord32(windowSurface, at: window + 28)
            XCTAssertEqual(try slot(666, token: token, [0x8D41, renderbuffer]), 0)
            try run(entry: bindView, registers: [token, window, retained, format])
            XCTAssertEqual(cpu.registers[0], 1)
            XCTAssertEqual(try ram.readWord32(at: windowRecord), window)
            XCTAssertEqual(try ram.readWord32(at: windowRecord + 4), 0x42475241)
            XCTAssertEqual(try ram.readWord32(at: windowRecord + 8), 0x3D100000 + 1424)
            XCTAssertEqual(try slot(670, token: token, [0x8D41, 0x8D44, out + 0x100]), 0)
            XCTAssertEqual(try ram.readWord32(at: out + 0x100), format)
            XCTAssertEqual(try slot(670, token: token, [0x8D41, 0x8D53, out + 0x100]), 0)
            XCTAssertEqual(try ram.readWord32(at: out + 0x100), format == 0x8D62 ? 0 : 8)
            XCTAssertEqual(try slot(672, token: token, [0x8D40, eaglFramebuffer]), 0)
            XCTAssertEqual(try slot(679, token: token, [0x8D40, 0x8CE0, 0x8D41, renderbuffer]), 0)
            XCTAssertEqual(try slot(675, token: token, [0x8D40]), 0x8CD5)
            for (object, id, color) in [(windowSurface, UInt32(511), [UInt32(0), 0x3F800000, 0, 0]),
                                         (nextSurface, UInt32(512), [UInt32(0x3F800000), 0, 0, 0])] {
                XCTAssertEqual(try slot(672, token: token, [0x8D40, eaglFramebuffer]), 0)
                XCTAssertEqual(try slot(679, token: token, [0x8D40, 0x8CE0, 0x8D41, renderbuffer]), 0)
                XCTAssertEqual(try slot(12, token: token, color), 0)
                if retained != 0 && id == 512 {
                    // only the left half changes, the right half keeps the previous green frame
                    XCTAssertEqual(try slot(72, token: token, [0xC11]), 0)
                    XCTAssertEqual(try slot(251, token: token, [0, 0, 2, 4]), 0)
                }
                XCTAssertEqual(try slot(10, token: token, [0x4000]), 0)
                XCTAssertEqual(try slot(63, token: token, [0xC11]), 0)
                try ram.writeWord32(nextSurface, at: window + 28)
                try run(entry: presentView, registers: [token])
                XCTAssertEqual(cpu.registers[0], 1)
                XCTAssertEqual(try slot(5, token: token, [0xDE1, textureB]), 0)
                XCTAssertEqual(try bindSurface(object, id: id), 0)
                XCTAssertEqual(try slot(677, token: token, [0x8D40, 0x8CE0, 0xDE1, textureB, 0]), 0)
                XCTAssertEqual(pixel(readPixels), id == 511 ? [0, 255, 0, format == 0x8D62 ? 255 : 0] : [255, 0, 0, format == 0x8D62 ? 255 : 0])
                if retained != 0 && id == 512 {
                    XCTAssertEqual(pixel(readPixels, x: 3, y: 3), [0, 255, 0, format == 0x8D62 ? 255 : 0])
                }
            }
            try run(entry: bindView, registers: [token, 0, 0, format])
            XCTAssertEqual(cpu.registers[0], 1)
            XCTAssertEqual(try slot(102, token: token), 0)
        }
        XCTAssertFalse(messages.dropFirst(priorMessages).contains { $0.contains("drawable") || $0.contains("gliBindViewES") || $0.contains("gliPresentViewES") })
        try ram.writeWord32(eaglFramebuffer, at: out + 0x100)
        XCTAssertEqual(try slot(673, token: token, [1, out + 0x100]), 0)
        try ram.writeWord32(renderbuffer, at: out + 0x100)
        XCTAssertEqual(try slot(667, token: token, [1, out + 0x100]), 0)
        XCTAssertEqual(imageDestroy(511), 0)
        XCTAssertEqual(imageDestroy(512), 0)

        XCTAssertEqual(try slot(335, token: token, [3,4,16,12]), 0)
        XCTAssertEqual(try slot(335, token: sibling, [0,0,1,1]), 0)
        try run(entry: firmware.engine!.copyAttributes.unslidAddress, registers: [token,sibling])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(104, token: sibling, [0xBA2,out + 0x100]), 0)
        for (index, value) in [UInt32(3),4,16,12].enumerated() {
            XCTAssertEqual(try ram.readWord32(at: out + 0x100 + UInt32(index * 4)), value)
        }

        try run(entry: destroy, registers: [sibling])
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try slot(5, token: sibling, [0xDE1, 1]), 0)
        XCTAssertTrue(messages.contains { $0.contains("without a live context") })
        try run(entry: destroy, registers: [token])
        XCTAssertEqual(cpu.registers[0], 0)
    }
}
#endif
