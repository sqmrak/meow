import Foundation
import XCTest
@testable import BrightonEngine

private final class ClockProbeLink: SerialLink {
    let upstream: BrightonNetworkLink
    private var frame: [UInt8] = []
    private var escaped = false
    private let lock = NSLock()
    private var observed: [UInt32] = []

    init() throws { upstream = try BrightonNetworkLink(wake: {}) }

    func transmit(_ bytes: UnsafeRawBufferPointer) -> Int {
        let accepted = upstream.transmit(bytes)
        for byte in bytes.prefix(accepted) {
            if byte == 0xC0 {
                if frame.count >= 44, frame[9] == 17 {
                    let offset = Int(frame[0] & 15) * 4
                    if offset >= 20, frame.count == offset + 24,
                       frame[offset + 2] == 0xC0, frame[offset + 3] == 0,
                       Array(frame[(offset + 8)..<(offset + 16)]) == [66, 82, 84, 73, 77, 69, 0, 1] {
                        let start = offset + 16
                        let seconds = frame[start..<(start + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                        lock.lock()
                        observed.append(seconds)
                        lock.unlock()
                    }
                }
                frame.removeAll(keepingCapacity: true)
                escaped = false
            } else if byte == 0xDB {
                escaped = true
            } else {
                if frame.count < 1500 { frame.append(escaped ? (byte == 0xDC ? 0xC0 : 0xDB) : byte) }
                escaped = false
            }
        }
        return accepted
    }

    func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int { upstream.receive(into: buffer) }

    var iosSeconds: [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return observed
    }
}

final class BrightonHostTimeTests: XCTestCase {
    func testReferenceIOSAdoptsHostTimeAndFinishesBootConsole() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_CLOCK_IOS"] else {
            throw XCTSkip("set BRIGHTON_CLOCK_IOS for the reference ios clock integration probe")
        }
        let directory = URL(fileURLWithPath: path)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
            rootFilesystem: directory.appendingPathComponent("disk.hfs"))
        let link = try ClockProbeLink()
        session.platform.networkUART.link = link
        XCTAssertTrue(session.display.showsBootScreen)
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(100)
        var finishedBoot = false
        while Date() < deadline {
            if !session.display.showsBootScreen { finishedBoot = true }
            let times = link.iosSeconds
            if times.count >= 3, let seconds = times.last,
               abs(Double(seconds) - Date().timeIntervalSince1970) < 10, finishedBoot { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let times = link.iosSeconds
        XCTAssertGreaterThanOrEqual(times.count, 3)
        if let seconds = times.last { XCTAssertLessThan(abs(Double(seconds) - Date().timeIntervalSince1970), 10) }
        XCTAssertTrue(finishedBoot)
        XCTAssertFalse(session.display.showsBootScreen)
    }
}
