import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonHapticsTests: XCTestCase {
    private func plist(_ pattern: [Any], intensity: Any = 1) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["VibePattern": pattern, "Intensity": intensity], format: .binary, options: 0)
    }

    func testPatternPreservesSilenceDurationAndIntensity() throws {
        let request = try BrightonVibration.decode(plist([true, 200, false, 100, true, 500], intensity: 0.5))
        XCTAssertEqual(request.durations, [200, 100, 500])
        XCTAssertEqual(request.amplitudes, [128, 0, 128])
        XCTAssertEqual(try BrightonVibration.decode(plist([false, 0, true, 10000])).durations, [10000])
        XCTAssertEqual(try BrightonVibration.decode(plist(Array(repeating: [true, 1], count: 32).flatMap { $0 })).durations.count, 32)
    }

    func testMalformedAndExcessivePatternsAreRejected() throws {
        for pattern: [Any] in [[], [true], [1, 10], [true, true], [true, -1], [true, 0],
            [true, 1.5], [true, 10001], [true, 9999, false, 2], Array(repeating: [true, 1], count: 33).flatMap({ $0 })] {
            XCTAssertThrowsError(try BrightonVibration.decode(plist(pattern)))
        }
        for intensity: Any in [-1, 1.1, true, "1"] {
            XCTAssertThrowsError(try BrightonVibration.decode(plist([true, 10], intensity: intensity)))
        }
        XCTAssertThrowsError(try BrightonVibration.decode(Data()))
        XCTAssertThrowsError(try BrightonVibration.decode(Data(repeating: 0, count: 65537)))
    }

    func testValidatedIOSCallsReachHostWithoutChangingOtherSounds() throws {
        let ram = FlatPhysicalMemory(length: 0x20000)
        let cpu = ARMv7CPU(memory: ram)
        let slide = UInt32(0x1000) &- BrightonIOSHaptics.playAddress
        let play = BrightonIOSHaptics.playAddress &+ slide
        let stop = BrightonIOSHaptics.stopAddress &+ slide
        try ram.writeBytes(Data(BrightonIOSHaptics.playSignature), at: play)
        try ram.writeBytes(Data(BrightonIOSHaptics.playSignature), at: stop)
        var emitted: [BrightonVibration] = [], errors: [String] = []
        BrightonIOSHaptics.install(on: cpu, slide: slide, emit: { emitted.append($0) }, report: { errors.append($0) })
        cpu.cpsr.thumbState = true
        cpu.registers[0] = 4095
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[play])(cpu))
        XCTAssertEqual(emitted, [.pulse])
        cpu.registers[0] = 1007
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[play])(cpu))
        XCTAssertEqual(emitted.count, 1)
        let data = try plist([true, 200, false, 100, true, 50])
        try ram.writeBytes(data, at: 0x3FF0)
        cpu.registers[2] = 0x3FF0
        cpu.registers[3] = UInt32(data.count)
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[play])(cpu))
        XCTAssertEqual(emitted.last?.durations, [200, 100, 50])
        cpu.registers[0] = 4095
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[stop])(cpu))
        XCTAssertEqual(emitted.last, .cancel)
        try ram.writeByte(0, at: play)
        XCTAssertFalse(try XCTUnwrap(cpu.nativeFunctions[play])(cpu))
        XCTAssertNil(cpu.nativeFunctions[play])
        XCTAssertEqual(errors.count, 1)
    }
}
