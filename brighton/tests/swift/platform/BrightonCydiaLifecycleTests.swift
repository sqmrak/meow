import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonCydiaLifecycleTests: XCTestCase {
    private let method: UInt32 = 0x4F948
    private let branch: UInt32 = 0x4F96C
    private let background: UInt32 = 0x4F994

    private func fixture() throws -> [UInt8] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("tests/fixtures/cydia-1.1.27-background.hex"), encoding: .utf8)
        return try text.split(whereSeparator: { $0.isWhitespace }).flatMap { token -> [UInt8] in
            let word = try XCTUnwrap(UInt32(token, radix: 16))
            return (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) }
        }
    }

    private func cpu(_ bytes: [UInt8]) throws -> ARMv7CPU {
        let ram = FlatPhysicalMemory(length: 0x60000)
        try ram.writeBytes(Data(bytes), at: method)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (0, 0, 0x60000)
        cpu.registers.pc = branch
        cpu.registers[0] = 0x12345678
        cpu.registers[4] = 0x4321
        cpu.registers.sp = 0x5F000
        cpu.registers.lr = 0x1000
        cpu.cpsr.rawValue = 0xA0000010
        return cpu
    }

    func testIOS6TakesExistingSaveStatePathInsteadOfTermination() throws {
        let bytes = try fixture()
        let original = try cpu(bytes)
        XCTAssertEqual(original.run(maxUnits: 1), 1)
        XCTAssertEqual(original.registers.pc, branch + 4)
        XCTAssertEqual(original.registers[0], 0x12345678)

        let patched = try cpu(bytes)
        let flags = patched.cpsr.rawValue
        var reports: [String] = []
        BrightonCydiaLifecycle.install(on: patched, report: { reports.append($0) })
        XCTAssertEqual(patched.run(maxUnits: 1), 1)
        XCTAssertEqual(patched.registers.pc, background + 4)
        XCTAssertEqual(patched.registers[0], 0x2B83C)
        XCTAssertEqual(patched.registers[4], 0x4321)
        XCTAssertEqual(patched.registers.sp, 0x5F000)
        XCTAssertEqual(patched.registers.lr, 0x1000)
        XCTAssertEqual(patched.cpsr.rawValue, flags)
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(patched.lastError)
    }

    func testOtherExecutableAndSupervisorKeepOriginalBranch() throws {
        var changed = try fixture()
        changed[0] ^= 1
        for (bytes, flags) in [(changed, UInt32(0xA0000010)), (try fixture(), UInt32(0xA0000013))] {
            let cpu = try cpu(bytes)
            cpu.cpsr.rawValue = flags
            var reports: [String] = []
            BrightonCydiaLifecycle.install(on: cpu, report: { reports.append($0) })
            XCTAssertEqual(cpu.run(maxUnits: 1), 1)
            XCTAssertEqual(cpu.registers.pc, branch + 4)
            XCTAssertTrue(reports.isEmpty)
        }
    }

    func testExistingNewerOSBranchNeedsNoOverride() throws {
        let cpu = try cpu(fixture())
        cpu.cpsr.negative = false
        var reports: [String] = []
        BrightonCydiaLifecycle.install(on: cpu, report: { reports.append($0) })
        XCTAssertEqual(cpu.run(maxUnits: 1), 1)
        XCTAssertEqual(cpu.registers.pc, background)
        XCTAssertTrue(reports.isEmpty)
    }

    func testUnmappedMethodAndThumbCallDoNotRedirect() throws {
        let unmapped = ARMv7CPU(memory: FlatPhysicalMemory(length: 0x1000))
        unmapped.linearMap = (0, 0, 0x1000)
        unmapped.cpsr.rawValue = 0x10
        let thumb = try cpu(fixture())
        thumb.cpsr.thumbState = true
        for cpu in [unmapped, thumb] {
            cpu.registers.pc = branch
            cpu.cpsr.negative = true
            BrightonCydiaLifecycle.install(on: cpu, report: { _ in XCTFail("unrelated call reported as Cydia") })
            XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[branch])(cpu))
            XCTAssertEqual(cpu.registers.pc, branch)
        }
    }
}
