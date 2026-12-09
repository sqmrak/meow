import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonTimeZoneTests: XCTestCase {
    func testZoneNamesAndAndroidCustomIds() {
        XCTAssertEqual(BrightonTimeZone.candidates(for: "Europe/Moscow"), ["Europe/Moscow", "Etc/Europe/Moscow"])
        XCTAssertEqual(BrightonTimeZone.candidates(for: "GMT+03:00").last, "Etc/GMT-3")
        XCTAssertEqual(BrightonTimeZone.candidates(for: "GMT-5").last, "Etc/GMT+5")
        XCTAssertEqual(BrightonTimeZone.candidates(for: "UTC+00:00").last, "Etc/GMT")
        XCTAssertEqual(BrightonTimeZone.candidates(for: "America/Argentina/Buenos_Aires").first, "America/Argentina/Buenos_Aires")
        // a half hour offset has no whole hour zone file
        XCTAssertEqual(BrightonTimeZone.candidates(for: "GMT+05:30"), ["GMT+05:30", "Etc/GMT+05:30"])
    }

    func testIdsThatAreNotZoneNamesAreRejected() {
        for id in ["", "/etc/passwd", "../../etc/passwd", "Europe/../Moscow", "-Moscow", "a//b", "Europe/Mos cow", "Europe\\Moscow",
                   String(repeating: "A", count: 65), "Москва"] {
            XCTAssertEqual(BrightonTimeZone.candidates(for: id), [], id)
        }
        XCTAssertThrowsError(try BrightonDiskOptions(bytes: 2 << 30, flags: 0, timeZone: "../../x"))
        XCTAssertNoThrow(try BrightonDiskOptions(bytes: 2 << 30, flags: 0, timeZone: "Asia/Tokyo"))
        XCTAssertEqual(try BrightonDiskOptions(bytes: 2 << 30, flags: 0).timeZone, "")
    }

    func testInstallRewritesTheLinkOnTheReferenceDisk() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS for the local reference firmware probe")
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-zone-\(UUID().uuidString).hfs")
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: copy)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: copy)))
        XCTAssertTrue(String(decoding: try builder.contents(of: BrightonTimeZone.link), as: UTF8.self).hasPrefix("/usr/share/zoneinfo/"))
        try BrightonTimeZone.install("GMT+03:00", in: builder)
        XCTAssertEqual(String(decoding: try builder.contents(of: BrightonTimeZone.link), as: UTF8.self), "/usr/share/zoneinfo/Etc/GMT-3")
        try BrightonTimeZone.install("Europe/Moscow", in: builder)
        XCTAssertEqual(String(decoding: try builder.contents(of: BrightonTimeZone.link), as: UTF8.self), "/usr/share/zoneinfo/Europe/Moscow")
        // the firmware knows Moscow as UTC+4 and Berlin as UTC+1 or +2, today's offsets decide
        let winter = Date(timeIntervalSince1970: 1_767_225_600), summer = Date(timeIntervalSince1970: 1_782_864_000)
        XCTAssertEqual(try BrightonTimeZone.iosOffset(of: "Europe/Moscow", at: summer, in: builder), 4 * 3600)
        XCTAssertEqual(try BrightonTimeZone.iosOffset(of: "Europe/Berlin", at: winter, in: builder), 3600)
        XCTAssertEqual(try BrightonTimeZone.iosOffset(of: "Europe/Berlin", at: summer, in: builder), 7200)
        XCTAssertEqual(try BrightonTimeZone.choose("Europe/Moscow", offset: 3 * 3600, now: summer, in: builder), "Etc/GMT-3")
        XCTAssertEqual(try BrightonTimeZone.choose("Europe/Moscow", offset: 4 * 3600, now: summer, in: builder), "Europe/Moscow")
        XCTAssertEqual(try BrightonTimeZone.choose("Europe/Berlin", offset: 7200, now: summer, in: builder), "Europe/Berlin")
        XCTAssertEqual(try BrightonTimeZone.choose("Europe/Berlin", offset: nil, now: summer, in: builder), "Europe/Berlin")
        // no whole hour zone exists for a half hour offset, the named zone stays
        XCTAssertEqual(try BrightonTimeZone.choose("Asia/Kolkata", offset: 19_800, now: summer, in: builder), "Asia/Kolkata")
        XCTAssertThrowsError(try BrightonTimeZone.install("Nowhere/Atlantis", in: builder))
        XCTAssertEqual(String(decoding: try builder.contents(of: BrightonTimeZone.link), as: UTF8.self), "/usr/share/zoneinfo/Europe/Moscow")
    }
}
