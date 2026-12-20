import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonDiskEditorTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func copyOfReferenceDisk() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS for the local reference firmware probe")
        }
        let copy = directory.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: copy)
        return copy
    }

    // a stored zip, enough for the installer: Payload/<folder>.app with an Info.plist, an executable and an icon
    private func ipa(folder: String = "Test", identifier: String = "dev.brighton.test", name: String = "Test", version: String = "2.5") throws -> URL {
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "run", "CFBundleDisplayName": name,
                                   "CFBundleShortVersionString": version, "CFBundleIconFiles": ["Icon.png"], "CFBundlePackageType": "APPL"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let files: [(String, Data)] = [("Payload/\(folder).app/Info.plist", plist), ("Payload/\(folder).app/run", Data(repeating: 0xCF, count: 4096)),
                                       ("Payload/\(folder).app/Icon.png", Self.icon)]
        let url = directory.appendingPathComponent(UUID().uuidString + ".ipa")
        try Self.zip(files).write(to: url)
        return url
    }

    // a 2x2 png after the crushed-form header chunk ios puts first
    static let icon = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 4, 0x43, 0x67, 0x42, 0x49, 0x50, 0, 0x20, 6, 0, 0, 0, 0,
                            0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, 0, 0, 0, 0x72, 0, 0, 0, 0x72, 8, 6, 0, 0, 0, 0, 0, 0, 0])

    static func zip(_ files: [(String, Data)]) -> Data {
        // a table, the archives of the size tests hold hundreds of megabytes
        let table: [UInt32] = (0...255).map { index in
            (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1 }
        }
        func crc(_ data: Data) -> UInt32 {
            var value: UInt32 = 0xFFFF_FFFF
            data.withUnsafeBytes { bytes in
                for byte in bytes { value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8) }
            }
            return ~value
        }
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        func le32(_ value: Int) -> [UInt8] { le16(value & 0xFFFF) + le16(value >> 16 & 0xFFFF) }
        var archive = Data(), central = Data()
        for (name, data) in files {
            let offset = archive.count, checksum = Int(crc(data)), nameBytes = Array(name.utf8)
            archive.append(contentsOf: le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(checksum)
                           + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + nameBytes)
            archive.append(data)
            central.append(contentsOf: le32(0x0201_4B50) + le16(0x031E) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(checksum)
                           + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + le16(0) + le16(0) + le16(0)
                           + le32(0o100755 << 16) + le32(offset) + nameBytes)
        }
        let start = archive.count
        archive.append(central)
        archive.append(contentsOf: le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count) + le32(central.count) + le32(start) + le16(0))
        return archive
    }

    // hash values stay the same inside one process, which is all a before and after comparison needs
    private func digest(_ url: URL) throws -> Int {
        try Data(contentsOf: url, options: .alwaysMapped).hashValue
    }

    func testInstallListAndRemoveAnApp() throws {
        let disk = try copyOfReferenceDisk()
        let staging = directory.appendingPathComponent("staging")
        let editor = try BrightonDiskEditor(disk: disk)
        XCTAssertFalse(try editor.apps().contains { $0.bundleIdentifier == "dev.brighton.test" })
        XCTAssertEqual(try editor.installIPAs([try ipa()], staging: staging), ["Test.app"])
        XCTAssertTrue(try editor.commit())
        XCTAssertFalse(try editor.commit())

        let reopened = try BrightonDiskEditor(disk: disk)
        let app = try XCTUnwrap(try reopened.apps().first { $0.bundleIdentifier == "dev.brighton.test" })
        XCTAssertEqual([app.folder, app.name, app.version, String(app.isProtected)], ["Test", "Test", "2.5", "false"])
        XCTAssertEqual(app.icon.map(Data.init), Self.icon)
        XCTAssertFalse(reopened.exists("/private/var/mobile/Library/Caches/com.apple.mobile.installation.plist"))
        // a user app, as installd lays them out: its own container, owned by mobile, beside its data folders
        let containers = try reopened.children(of: "/private/var/mobile/Applications").filter { reopened.exists("/private/var/mobile/Applications/\($0)/Test.app/Info.plist") }
        XCTAssertEqual(containers.count, 1)
        let home = "/private/var/mobile/Applications/" + containers[0]
        XCTAssertFalse(reopened.exists("/Applications/Test.app"))
        for part in ["Documents", "Library/Preferences", "Library/Caches", "tmp"] { XCTAssertTrue(reopened.exists(home + "/" + part), part) }

        // the same app again is an update: same container, the data kept
        XCTAssertEqual(try reopened.installIPAs([try ipa()], staging: staging), ["Test.app"])
        try reopened.commit()
        let updated = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try updated.children(of: "/private/var/mobile/Applications").filter { updated.exists("/private/var/mobile/Applications/\($0)/Test.app") }, containers)
        XCTAssertTrue(updated.exists(home + "/Documents"))

        try updated.removeApp(folder: "Test")
        try updated.commit()
        XCTAssertFalse(try BrightonDiskEditor(disk: disk).exists(home))
        XCTAssertFalse(try BrightonDiskEditor(disk: disk).apps().contains { $0.bundleIdentifier == "dev.brighton.test" })
    }

    /// an app with one stored file of `bytes`
    private func ipa(payloadBytes: Int, folder: String, identifier: String) throws -> URL {
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "run", "CFBundleDisplayName": folder,
                                   "CFBundleShortVersionString": "1", "CFBundlePackageType": "APPL"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let url = directory.appendingPathComponent(UUID().uuidString + ".ipa")
        try Self.zip([("Payload/\(folder).app/Info.plist", plist), ("Payload/\(folder).app/run", Data(repeating: 0xCF, count: 4096)),
                      ("Payload/\(folder).app/data.bin", Data(repeating: 0x5A, count: payloadBytes))]).write(to: url)
        return url
    }

    /// the old limits were 512 MiB for an archive and for a file in it, 2 GiB unpacked
    func testAnIPAPastTheOldLimitsInstalls() throws {
        let disk = try copyOfReferenceDisk()
        try BrightonDiskResize.resize(disk, bytes: 3 << 30)
        let staging = directory.appendingPathComponent("staging")
        let editor = try BrightonDiskEditor(disk: disk)
        let big = try ipa(payloadBytes: 640 << 20, folder: "Big", identifier: "dev.brighton.big")
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: big.path)[.size] as? NSNumber).intValue, 512 << 20)
        XCTAssertEqual(try editor.installIPAs([big], staging: staging), ["Big.app"])
        XCTAssertTrue(try editor.commit())
        let reopened = try BrightonDiskEditor(disk: disk)
        XCTAssertTrue(try reopened.apps().contains { $0.bundleIdentifier == "dev.brighton.big" })
        XCTAssertTrue(try reopened.children(of: "/private/var/mobile/Applications").contains { reopened.exists("/private/var/mobile/Applications/\($0)/Big.app/data.bin") })
    }

    /// an app that cannot fit is refused from the sizes in its archive, before anything is unpacked, and the disk stays as it was
    func testAnIPALargerThanTheFreeSpaceIsRefusedBeforeItIsUnpacked() throws {
        let disk = try copyOfReferenceDisk()
        let before = try digest(disk)
        let staging = directory.appendingPathComponent("staging")
        let editor = try BrightonDiskEditor(disk: disk)
        let free = Int(try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk))).volumeFreeBytes)
        let heavy = try ipa(payloadBytes: free + (1 << 20), folder: "Heavy", identifier: "dev.brighton.heavy")
        XCTAssertThrowsError(try editor.installIPAs([heavy], staging: staging)) { error in
            guard case IPAInstaller.InstallError.insufficientSpace = error else { return XCTFail("\(error)") }
            XCTAssertTrue(String(describing: error).contains("enough free space"))
        }
        let unpacked = FileManager.default.enumerator(at: staging, includingPropertiesForKeys: [.isRegularFileKey])?
            .compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile } }.filter { $0 }.count
        XCTAssertEqual(unpacked ?? 0, 0, "nothing was unpacked")
        XCTAssertFalse(try editor.commit())
        XCTAssertEqual(try digest(disk), before)
    }

    func testNothingChangesWhenAnEditFails() throws {
        let disk = try copyOfReferenceDisk()
        let before = try digest(disk)
        let editor = try BrightonDiskEditor(disk: disk)
        let broken = directory.appendingPathComponent("broken.ipa")
        try Data("not a zip".utf8).write(to: broken)
        XCTAssertThrowsError(try editor.installIPAs([broken], staging: directory.appendingPathComponent("staging")))
        XCTAssertThrowsError(try editor.removeApp(folder: "Cydia"), "protected app")
        XCTAssertThrowsError(try editor.removeApp(folder: "../Cydia"))
        XCTAssertFalse(try editor.commit())
        XCTAssertEqual(try digest(disk), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".edit-") }, [])
    }

    func testPutAndRemoveFiles() throws {
        let disk = try copyOfReferenceDisk()
        let source = directory.appendingPathComponent("source.bin")
        try Data("photo".utf8).write(to: source)
        let editor = try BrightonDiskEditor(disk: disk)
        try editor.put(source, kind: .photo, name: "holiday.jpg")
        try editor.put(source, kind: .photo, name: "other.JPEG")
        XCTAssertThrowsError(try editor.put(source, kind: .photo, name: "no-extension"))
        try editor.put(source, kind: .inbox, name: "tool.deb")
        try editor.put(source, kind: .file, name: "notes.txt")
        for bad in ["", ".hidden", "a/b", "a:b", "..", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try editor.put(source, kind: .file, name: bad), bad)
        }
        try editor.commit()
        let reopened = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try reopened.read(BrightonDiskEditor.photoFolder + "/IMG_0001.JPG"), Array("photo".utf8))
        XCTAssertTrue(reopened.exists(BrightonDiskEditor.photoFolder + "/IMG_0002.JPEG"))
        try reopened.put(source, kind: .photo, name: "again.jpg")
        XCTAssertTrue(reopened.exists(BrightonDiskEditor.photoFolder + "/IMG_0003.JPG"), "the next free number, nothing replaced")
        XCTAssertTrue(reopened.exists(BrightonDiskEditor.inboxFolder + "/tool.deb"))
        try reopened.remove("tool.deb", kind: .inbox)
        try reopened.commit()
        XCTAssertFalse(try BrightonDiskEditor(disk: disk).exists(BrightonDiskEditor.inboxFolder + "/tool.deb"))
    }

    func testOptionsFollowTheDiskFlags() throws {
        let disk = try copyOfReferenceDisk()
        let editor = try BrightonDiskEditor(disk: disk)
        let name = try editor.isEnabled(.statusBarName)
        try editor.set(.statusBarName, enabled: !name)
        try editor.setTimeZone("GMT+03:00", utcOffset: 10800)
        try editor.commit()
        let reopened = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try reopened.isEnabled(.statusBarName), !name)
        XCTAssertEqual(String(decoding: try reopened.read(BrightonTimeZone.link), as: UTF8.self), "/usr/share/zoneinfo/Etc/GMT-3")
        try reopened.set(.statusBarName, enabled: name)
        try reopened.commit()
        let restored = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try restored.isEnabled(.statusBarName), name)
    }

    func testStatusBarNameIsAvailableOnlyWhereTheSpringBoardPatchExists() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let ios3 = environment["BRIGHTON_PREPARED_IOS3"], let ios6 = environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 and BRIGHTON_PREPARED_IOS to prepared disk directories")
        }
        let old = try BrightonDiskEditor(disk: URL(fileURLWithPath: ios3).appendingPathComponent("disk.hfs"))
        XCTAssertFalse(try old.isAvailable(.statusBarName))
        XCTAssertFalse(try old.isEnabled(.statusBarName))
        let current = try BrightonDiskEditor(disk: URL(fileURLWithPath: ios6).appendingPathComponent("disk.hfs"))
        XCTAssertTrue(try current.isAvailable(.statusBarName))
    }

    func testCarrierNameOnIOS3IsTextInSpringBoardPreferences() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS3"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 to a prepared 7C145 directory")
        }
        let disk = directory.appendingPathComponent("ios3.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: disk)
        let editor = try BrightonDiskEditor(disk: disk)
        XCTAssertTrue(try editor.carrierNameAvailable())
        XCTAssertNil(try editor.carrierName())
        for bad in ["default", "DEFAULT", String(repeating: "a", count: 25), "a\nb", "a\u{7F}"] {
            XCTAssertThrowsError(try editor.setCarrierName(bad), bad)
        }
        try editor.setCarrierName("Привет, sqmrak")
        try editor.commit()
        let reopened = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try reopened.carrierName(), "Привет, sqmrak")
        // the other keys of the preferences stay
        let plist = try PropertyListSerialization.propertyList(from: Data(try reopened.read(BrightonDiskEditor.springBoardPreferences)), format: nil) as? [String: Any]
        XCTAssertEqual(plist?["SBLastSystemVersion"] as? String, "7C145")
        try reopened.setCarrierName("")
        try reopened.commit()
        XCTAssertNil(try BrightonDiskEditor(disk: disk).carrierName())
    }

    func testCarrierNameIsUnavailableOutsideIOS3() throws {
        let editor = try BrightonDiskEditor(disk: try copyOfReferenceDisk())
        XCTAssertFalse(try editor.carrierNameAvailable())
        XCTAssertNil(try editor.carrierName())
        XCTAssertThrowsError(try editor.setCarrierName("name"))
    }

    func testJobRunnerAndReport() throws {
        let disk = try copyOfReferenceDisk()
        let file = try ipa(folder: "Job", identifier: "dev.brighton.job", name: "Job")
        let source = directory.appendingPathComponent("song.mp3")
        try Data("song".utf8).write(to: source)
        let photo = directory.appendingPathComponent("photo.png")
        try Self.icon.write(to: photo)
        let initial = try BrightonDiskEditor(disk: disk)
        let oldPhotos = initial.exists(BrightonDiskEditor.photoFolder)
            ? Set(try initial.children(of: BrightonDiskEditor.photoFolder)) : []
        func job(_ operations: [[String: Any]]) throws -> Data { try JSONSerialization.data(withJSONObject: ["operations": operations]) }
        try BrightonDiskCommands.apply(disk: disk, job: job([
            ["operation": "install_ipa", "path": file.path],
            ["operation": "put", "kind": "file", "path": source.path],
            ["operation": "put", "kind": "photo", "path": photo.path],
            ["operation": "put", "kind": "inbox", "path": source.path, "name": "package.deb"],
            ["operation": "set_zone", "zone": "Europe/Berlin", "offset": 3600]]))
        let icons = directory.appendingPathComponent("icons")
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(BrightonDiskCommands.apps(disk: disk, icons: icons).utf8)) as? [String: Any])
        let apps = try XCTUnwrap(report["apps"] as? [[String: Any]])
        let entry = try XCTUnwrap(apps.first { $0["id"] as? String == "dev.brighton.job" })
        XCTAssertEqual(try Data(contentsOf: icons.appendingPathComponent(try XCTUnwrap(entry["icon"] as? String))), Self.icon)
        XCTAssertNotNil(report["free"] as? NSNumber)
        XCTAssertTrue(try BrightonDiskEditor(disk: disk).exists(BrightonDiskEditor.filesFolder + "/song.mp3"))
        let edited = try BrightonDiskEditor(disk: disk)
        let addedPhotos = Set(try edited.children(of: BrightonDiskEditor.photoFolder)).subtracting(oldPhotos)
        XCTAssertEqual(addedPhotos.count, 1)
        XCTAssertEqual(try edited.read(BrightonDiskEditor.photoFolder + "/" + XCTUnwrap(addedPhotos.first)), Array(Self.icon))
        XCTAssertEqual(try edited.read(BrightonDiskEditor.inboxFolder + "/package.deb"), Array("song".utf8))

        let before = try digest(disk)
        for bad in [["operation": "remove_app", "folder": "Missing"], ["operation": "delete_everything"], ["operation": "put", "kind": "elsewhere", "path": source.path],
                    ["operation": "install_ipa", "path": "relative.ipa"], ["operation": "set_option", "option": "unknown", "enabled": true]] as [[String: Any]] {
            XCTAssertThrowsError(try BrightonDiskCommands.apply(disk: disk, job: job([bad])), "\(bad)")
        }
        XCTAssertThrowsError(try BrightonDiskCommands.apply(disk: disk, job: Data("{}".utf8)))
        for invalid in ["[]", "{\"operations\":null}", "{\"operations\":{}}", "{\"operations\":[null]}"] {
            XCTAssertThrowsError(try BrightonDiskCommands.apply(disk: disk, job: Data(invalid.utf8)))
        }
        XCTAssertThrowsError(try BrightonDiskCommands.apply(disk: disk, job: job(Array(repeating: ["operation": "remove_app", "folder": "x"], count: 65))))
        XCTAssertEqual(try digest(disk), before)
    }
}
