import XCTest
@testable import BrightonEngine

final class BrightonRegisterForwardingTests: XCTestCase {
    func testAdjacentRegisterStoreForwardsWithA32BitMove() {
        var a = A64Assembler()
        a.str(w: 4, 19, offset: 8)
        a.loadRegisterWord(w: 5, base: 19, offset: 8)
        XCTAssertEqual(a.words, [0xB900_0A64, 0x2A04_03E5])
    }

    func testLabelAndInterveningInstructionKeepTheLoad() {
        for barrier in [false, true] {
            var a = A64Assembler()
            a.str(w: 4, 19, offset: 8)
            if barrier { let label = a.newLabel(); a.bind(label) }
            else { a.mov(w: 4, 99) }
            a.loadRegisterWord(w: 5, base: 19, offset: 8)
            XCTAssertEqual(a.words.last, 0xB940_0A65)
        }
        var a = A64Assembler()
        a.str(w: 4, 19, offset: 8)
        a.loadRegisterWord(w: 5, base: 19, offset: 12)
        XCTAssertEqual(a.words.last, 0xB940_0E65)
    }

    func testForwardedCodeZeroExtendsAndPreservesFlags() throws {
        let region = try XCTUnwrap(JITMemory.shared)
        var a = A64Assembler()
        a.cmp(w: 31, 31)
        a.mov(x: 4, 0xFFFF_FFFF_1234_5678)
        a.str(w: 4, 0)
        a.loadRegisterWord(w: 4, base: 0, offset: 0)
        a.mrsNZCV(x: 1)
        a.orr(x: 0, 4, 1, lsl: 32)
        a.ret()
        let code = a.finalizedWords()
        region.write(at: region.size - 4096, length: code.count * 4) { pointer in
            code.withUnsafeBytes { pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }
        let call = unsafeBitCast(region.executable + region.size - 4096,
            to: (@convention(c) (UnsafeMutablePointer<UInt32>) -> UInt64).self)
        var stored: UInt32 = 0
        XCTAssertEqual(call(&stored), 0x6000_0000_1234_5678)
        XCTAssertEqual(stored, 0x1234_5678)
    }
    func testRegisterForwardingBenchmark() throws {
        guard ProcessInfo.processInfo.environment["BRIGHTON_BENCH_REGISTERS"] != nil else {
            throw XCTSkip("set BRIGHTON_BENCH_REGISTERS to compare generated load and forwarding loops")
        }
        let region = try XCTUnwrap(JITMemory.shared)
        typealias Loop = @convention(c) (UnsafeMutablePointer<UInt32>) -> UInt32
        func loop(forward: Bool, offset: Int) -> Loop {
            var a = A64Assembler()
            a.mov(w: 4, 0)
            a.mov(w: 5, 10_000_000)
            let start = a.newLabel(); a.bind(start)
            a.str(w: 4, 0)
            if forward { a.loadRegisterWord(w: 4, base: 0, offset: 0) }
            else { a.ldr(w: 4, 0) }
            a.add(w: 4, 4, imm: 1)
            a.subs(w: 5, 5, imm: 1)
            a.cbnz(w: 5, start)
            a.mov(w: 0, w: 4)
            a.ret()
            let code = a.finalizedWords()
            region.write(at: offset, length: code.count * 4) { pointer in
                code.withUnsafeBytes { pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            }
            return unsafeBitCast(region.executable + offset, to: Loop.self)
        }
        let old = loop(forward: false, offset: region.size - 4096)
        let new = loop(forward: true, offset: region.size - 2048)
        var durations = [[UInt64](), [UInt64]()]
        var value: UInt32 = 0
        for round in 0..<9 {
            for index in (round % 2 == 0 ? [0, 1] : [1, 0]) {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = (index == 0 ? old : new)(&value)
                let duration = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(result, 10_000_000)
                XCTAssertEqual(value, 9_999_999)
                if round >= 2 { durations[index].append(duration) }
            }
        }
        let oldTime = durations[0].sorted()[3], newTime = durations[1].sorted()[3]
        print("jit register loop: load=\(oldTime) ns, forwarding=\(newTime) ns, ratio=\(Double(oldTime) / Double(newTime))")
    }

}
