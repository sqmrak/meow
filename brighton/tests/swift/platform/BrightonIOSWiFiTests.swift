import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOSWiFiTests: XCTestCase {
    private let code: UInt32 = 0x1000, request: UInt32 = 0x2000

    private func makeCPU(signature: [UInt8] = BrightonIOSWiFi.ioctlSignature) throws -> (ARMv7CPU, FlatPhysicalMemory, (ARMv7CPU) -> Bool) {
        let ram = FlatPhysicalMemory(length: 0x4000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x4000)
        try ram.writeBytes(Data(signature), at: code)
        BrightonIOSWiFi.install(on: cpu, slide: code &- BrightonIOSWiFi.ioctlAddress) { XCTFail($0) }
        cpu.cpsr.thumbState = true
        return (cpu, ram, try XCTUnwrap(cpu.nativeFunctions[code]))
    }

    private func ask(_ cpu: ARMv7CPU, _ hook: (ARMv7CPU) -> Bool, request code: UInt32, name: String) throws -> Bool {
        cpu.registers[0] = 5
        cpu.registers[1] = code
        cpu.registers[2] = request
        return hook(cpu)
    }

    func testMediaQueryForTheWiFiInterfaceReportsAnActiveIEEE80211Link() throws {
        let (cpu, ram, hook) = try makeCPU()
        try ram.writeBytes(Data("en0\0".utf8), at: request)
        XCTAssertTrue(try ask(cpu, hook, request: 0xC028_6938, name: "en0"))
        XCTAssertEqual(cpu.registers[0], 0)
        XCTAssertEqual(try ram.readWord32(at: request + 16), 0x80)
        XCTAssertEqual(try ram.readWord32(at: request + 24), 3)
        XCTAssertEqual(try ram.readWord32(at: request + 28), 0x80)
        XCTAssertEqual(try ram.readWord32(at: request + 32), 0)
    }

    func testOtherInterfacesAndRequestsGoToTheIOS() throws {
        let (cpu, ram, hook) = try makeCPU()
        try ram.writeBytes(Data("utun0\0".utf8), at: request)
        XCTAssertFalse(try ask(cpu, hook, request: 0xC028_6938, name: "utun0"))
        XCTAssertEqual(try ram.readWord32(at: request + 16), 0)
        try ram.writeBytes(Data("en0\0".utf8), at: request)
        XCTAssertFalse(try ask(cpu, hook, request: 0xC020_698E, name: "en0"))
        cpu.registers[2] = 0
        cpu.registers[1] = 0xC028_6938
        XCTAssertFalse(hook(cpu))
    }

    func testChangedIOSCodeRemovesTheHook() throws {
        var signature = BrightonIOSWiFi.ioctlSignature
        signature[0] ^= 0xFF
        let ram = FlatPhysicalMemory(length: 0x4000)
        let cpu = ARMv7CPU(memory: ram)
        cpu.linearMap = (virtualBase: 0, physicalBase: 0, length: 0x4000)
        try ram.writeBytes(Data(signature), at: code)
        var reports: [String] = []
        BrightonIOSWiFi.install(on: cpu, slide: code &- BrightonIOSWiFi.ioctlAddress) { reports.append($0) }
        cpu.cpsr.thumbState = true
        try ram.writeBytes(Data("en0\0".utf8), at: request)
        let hook = try XCTUnwrap(cpu.nativeFunctions[code])
        cpu.registers[1] = 0xC028_6938
        cpu.registers[2] = request
        XCTAssertFalse(hook(cpu))
        XCTAssertNil(cpu.nativeFunctions[code])
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(try ram.readWord32(at: request + 16), 0)
    }
}
