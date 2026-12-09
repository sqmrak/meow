import Foundation
import XCTest
@testable import BrightonEngine

/// the report of a run reads what the ios crash reporter left on the disk
final class BrightonCrashLogTests: XCTestCase {
    func testNewestComeFirstWhateverTheProcessName() {
        let names = ["HornGame_2026-10-07-184310_iPod.plist", "LowMemory-2026-10-07-184900.plist", "Geometry_2026-10-06-120000_iPod.plist",
                     "notes.txt", "HornGame_2026-10-07-184120_iPod.plist", ".synced"]
        XCTAssertEqual(BrightonDiskCommands.newestFirst(names), [
            "LowMemory-2026-10-07-184900.plist", "HornGame_2026-10-07-184310_iPod.plist", "HornGame_2026-10-07-184120_iPod.plist",
            "Geometry_2026-10-06-120000_iPod.plist", "notes.txt", ".synced"])
        XCTAssertEqual(BrightonDiskCommands.newestFirst([]), [])
    }

    /// a disk the person has not crashed an app on still reports, with empty lists
    func testTheDiskReportCarriesTheCrashFields() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS for the local reference firmware probe")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = directory.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: disk)
        let json = try BrightonDiskCommands.apps(disk: disk, icons: directory.appendingPathComponent("icons"))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let names = try XCTUnwrap(report["crash_names"] as? [String])
        let logs = try XCTUnwrap(report["crash_logs"] as? [[String: String]])
        XCTAssertLessThanOrEqual(logs.count, 6)
        XCTAssertLessThanOrEqual(names.count, 80)
        for log in logs { XCTAssertLessThanOrEqual((log["text"] ?? "").utf8.count, 12 << 10) }
    }
}
