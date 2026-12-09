import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonAccelerometerTests: XCTestCase {
    func testOrientationMapsToChipAxes() throws {
        let sensor = LIS331DLHAccelerometer()
        func sample() throws -> [Int16] {
            let bytes = try XCTUnwrap(sensor.read(register: 0x28 | 0x80, count: 6))
            return stride(from: 0, to: 6, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
        }
        XCTAssertEqual(sensor.read(register: 0x0F, count: 1), [0x32])
        // +-2 g full scale: 1 g is 16384 counts of the left-justified 16 bit output
        XCTAssertEqual(try sample(), [16384, 0, 0], "upright: the device's -y is the chip's +x")
        sensor.setOrientation(turns: 1)
        XCTAssertEqual(try sample(), [0, 16384, 0], "top at the left")
        sensor.setOrientation(turns: 2)
        XCTAssertEqual(try sample(), [-16384, 0, 0], "upside down")
        sensor.setOrientation(turns: 3)
        XCTAssertEqual(try sample(), [0, -16384, 0], "top at the right")
        sensor.setOrientation(turns: 4)
        XCTAssertEqual(try sample(), [16384, 0, 0], "turns wrap")
        XCTAssertEqual(sensor.read(register: 0x27, count: 1), [0x0F], "data is always ready")
        // +-4 g halves the counts, big endian swaps the bytes
        XCTAssertTrue(sensor.write(register: 0x23, bytes: [0x10 | 0x40]))
        XCTAssertEqual(sensor.read(register: 0x28 | 0x80, count: 2), [0x20, 0x00])
        // the identity and the outputs are read only
        XCTAssertTrue(sensor.write(register: 0x0F, bytes: [0x00]))
        XCTAssertEqual(sensor.read(register: 0x0F, count: 1), [0x32])
        XCTAssertTrue(sensor.write(register: 0x28, bytes: [0xFF]))
        XCTAssertEqual(sensor.read(register: 0x28 | 0x80, count: 2), [0x20, 0x00])
        // a transfer past the output block keeps walking the registers
        XCTAssertEqual(sensor.read(register: 0x2D, count: 2)?.count, 2)
    }

    func testIOS5TabletUsesItsOwnDeviceTreeAxes() throws {
        let sensor = LIS331DLHAccelerometer(device: .iPad1)
        let expected: [[Int16]] = [[0, 16384, 0], [-16384, 0, 0], [0, -16384, 0], [16384, 0, 0]]
        for (turns, gravity) in expected.enumerated() {
            sensor.setOrientation(turns: turns)
            let bytes = try XCTUnwrap(sensor.read(register: 0xA8, count: 6))
            let axes = stride(from: 0, to: 6, by: 2)
                .map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
            XCTAssertEqual(axes, gravity, "turns: \(turns)")
        }
        sensor.setAcceleration(x: 0.5, y: -0.25, z: -1)
        XCTAssertEqual(sensor.read(register: 0xA8, count: 6), [0, 0x20, 0, 0x10, 0, 0xC0])
    }

    func testAccelerationFollowsTheHostSensor() throws {
        let sensor = LIS331DLHAccelerometer()
        func sample() throws -> [Int16] {
            let bytes = try XCTUnwrap(sensor.read(register: 0x28 | 0x80, count: 6))
            return stride(from: 0, to: 6, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
        }
        sensor.setAcceleration(x: 0, y: 0, z: -1)
        XCTAssertEqual(try sample(), [0, 0, -16384], "face up")
        sensor.setAcceleration(x: 0.5, y: -0.5, z: 0)
        XCTAssertEqual(try sample(), [8192, -8192, 0], "tilted halfway between upright and top at the right")
        // a quarter turn is the same reading as the sensor reports for a phone held that way
        sensor.setAcceleration(x: -1, y: 0, z: 0)
        let turned = try sample()
        sensor.setOrientation(turns: 1)
        XCTAssertEqual(try sample(), turned, "top at the left")
    }

    /// drives a booted disposable ios from a command file, for looking at
    /// how iOS reacts: `frame NAME`, `touch X Y`, `swipe X1 Y1 X2 Y2`, `home`,
    /// `power`, `orient TURNS`, `i2c` and `quit`
    func testDriveDisposableIOS() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_DRIVE_IOS"] else {
            throw XCTSkip("set BRIGHTON_DRIVE_IOS to a disposable prepared ios directory")
        }
        let directory = URL(fileURLWithPath: path)
        let commands = directory.appendingPathComponent("commands.txt")
        try Data().write(to: commands)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
            rootFilesystem: directory.appendingPathComponent("disk.hfs"), persistent: false, network: false)
        var trace: [String] = []
        let lock = NSLock()
        session.platform.i2c2.log = { lock.lock(); if trace.count < 2000 { trace.append($0) }; lock.unlock() }
        session.start()
        defer { session.stop() }
        var done = 0
        let deadline = Date().addingTimeInterval(7200)
        func touch(_ x: Double, _ y: Double, ended: Bool = false, moved: Bool = false) {
            let point = TouchPoint(x: x, y: y, touchID: 0)
            session.send(ended ? .touchEnded(point) : moved ? .touchMoved(point) : .touchBegan(point))
        }
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            let lines = (try? String(contentsOf: commands, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            guard lines.count > done else { continue }
            for line in lines[done...] {
                let words = line.split(separator: " ").map(String.init)
                let numbers = words.dropFirst().compactMap(Double.init)
                switch words.first {
                case "frame":
                    var pixels = [UInt8](repeating: 0, count: Int(BrightonDevice.iPodTouch4.framebufferSize))
                    pixels.withUnsafeMutableBytes { session.display.copyCurrentFrame(into: $0) }
                    try Data(pixels).write(to: directory.appendingPathComponent((words.dropFirst().first ?? "frame") + ".bgra"))
                case "touch" where numbers.count == 2:
                    touch(numbers[0], numbers[1]); Thread.sleep(forTimeInterval: 0.15); touch(numbers[0], numbers[1], ended: true)
                case "swipe" where numbers.count == 4:
                    touch(numbers[0], numbers[1])
                    for step in 1...12 {
                        Thread.sleep(forTimeInterval: 0.05)
                        let t = Double(step) / 12
                        touch(numbers[0] + (numbers[2] - numbers[0]) * t, numbers[1] + (numbers[3] - numbers[1]) * t, moved: true)
                    }
                    touch(numbers[2], numbers[3], ended: true)
                case "home": session.send(.homeButton(pressed: true)); Thread.sleep(forTimeInterval: 0.2); session.send(.homeButton(pressed: false))
                case "power": session.send(.powerButton(pressed: true)); Thread.sleep(forTimeInterval: 0.2); session.send(.powerButton(pressed: false))
                case "orient" where numbers.count == 1: session.setOrientation(turns: Int(numbers[0]))
                case "i2c":
                    lock.lock(); try trace.joined(separator: "\n").write(to: directory.appendingPathComponent("i2c.txt"), atomically: true, encoding: .utf8); lock.unlock()
                case "quit": return
                default: break
                }
            }
            done = lines.count
        }
    }
}
