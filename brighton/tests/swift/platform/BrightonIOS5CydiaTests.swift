import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonIOS5CydiaTests: XCTestCase {
    func testIOS5CydiaBootstrap() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_IPAD_BOOTSTRAP"],
              let stage = ProcessInfo.processInfo.environment["BRIGHTON_CYDIA_STAGE"] else {
            throw XCTSkip("set BRIGHTON_IPAD_BOOTSTRAP and BRIGHTON_CYDIA_STAGE for a copied ios 5 bootstrap probe")
        }
        let original = URL(fileURLWithPath: path)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-ios5-bootstrap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: original.appendingPathComponent("disk.hfs"))))
        try BrightonDevice.iPad1.services.installAdditions(in: builder, cydia: URL(fileURLWithPath: stage),
            options: BrightonDiskOptions(bytes: 2 << 30, flags: BrightonDiskOptions.all))
        try RootFilesystemRecipe.applyStatusBarName(to: builder)
        try BrightonApplicationRegistration.update(in: builder)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.brighton.ios5-install",
            "CFBundleExecutable": "run", "CFBundleDisplayName": "Install probe", "CFBundlePackageType": "APPL",
            "UIDeviceFamily": [2], "MinimumOSVersion": "5.0"], format: .binary, options: 0)
        let ipa = BrightonDiskEditorTests.zip([("Payload/InstallProbe.app/Info.plist", info),
            ("Payload/InstallProbe.app/run", try BrightonCtlResourcesIOS5.ctl())])
        try builder.installFile("/usr/libexec/brighton-install-probe.ipa", contents: Array(ipa), owner: 0, group: 0, mode: 0o644)
        let bootstrap = "/usr/libexec/brighton-cydia/bootstrap"
        let script = try builder.contents(of: bootstrap) + Array("\n/usr/libexec/brighton_ctl install-ipa /usr/libexec/brighton-install-probe.ipa\necho brighton-install-probe-complete\n".utf8)
        try builder.replaceContents(of: bootstrap, with: script)
        try builder.write(to: disk, freeSpace: 64 << 20, maximumVolumeBytes: 2 << 30)
        try FileManager.default.copyItem(at: original.appendingPathComponent("disk.hfs.nor"), to: folder.appendingPathComponent("disk.hfs.nor"))
        let session = try EmulationSession(kernel: Data(contentsOf: original.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: original.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
        XCTAssertTrue(session.stop().storageFlushed)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for path in ["/private/var/log/brighton-cydia-launch.log", "/private/var/log/brighton-cydia.log"] {
            if after.contains(path) { print(path + "\n" + String(decoding: try after.contents(of: path), as: UTF8.self)) }
        }
        if after.contains("/private/var/log/brighton-trust.log") { print(String(decoding: try after.contents(of: "/private/var/log/brighton-trust.log"), as: UTF8.self)) }
        print(session.newDiagnostics())
        XCTAssertTrue(after.contains("/private/var/lib/brighton/cydia-ready"))
        XCTAssertTrue(after.contains("/Applications/Cydia.app/Cydia"))
        let cache = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(after.contents(of:
            BrightonApplicationRegistration.path)), format: nil) as? [String: Any])
        let system = try XCTUnwrap(cache["System"] as? [String: Any])
        XCTAssertNotNil(system["com.saurik.Cydia"])
        XCTAssertNotNil(system["dev.brighton.ios5-install"])
        let log = String(decoding: try after.contents(of: "/private/var/log/brighton-cydia.log"), as: UTF8.self)
        XCTAssertTrue(log.contains("brighton-install-probe-complete"), log)
        let trust = String(decoding: try after.contents(of: "/private/var/log/brighton-trust.log"), as: UTF8.self)
        XCTAssertTrue(trust.contains("0 failed of 121 roots"), trust)
    }

    func testIOS5WrapperUsesTheIOS5LoaderAndTheIOS6OneDoesNot() throws {
        XCTAssertNoThrow(try BrightonIOS5Network.validate(Array(try BrightonAptResourcesIOS5.wrapper()), library: false))
        XCTAssertThrowsError(try BrightonIOS5Network.validate(Array(try BrightonAptResources.wrapper()), library: false))
    }

    func testIOS5SshAndControlProgramsUseTheIOS5LoaderAndTheIOS6OnesDoNot() throws {
        let ios5 = [try BrightonSSHResourcesIOS5.dropbear(), try BrightonSSHResourcesIOS5.scp(), try BrightonCtlResourcesIOS5.ctl()]
        let ios6 = [try BrightonSSHResources.dropbear(), try BrightonSSHResources.scp(), try BrightonCtlResources.ctl()]
        for program in ios5 { XCTAssertNoThrow(try BrightonIOS5Network.validate(Array(program), library: false)) }
        for program in ios6 { XCTAssertThrowsError(try BrightonIOS5Network.validate(Array(program), library: false)) }
    }

    func testIPadSupportsEveryPreparationOption() throws {
        for flags in UInt32(0)...BrightonDiskOptions.all {
            XCTAssertNoThrow(try BrightonDevice.iPad1.services.validate(flags))
        }
        XCTAssertThrowsError(try BrightonDevice.iPad1.services.validate(256))
        let helper = Array(try BrightonTrustResourcesIOS5.helper())
        XCTAssertNoThrow(try BrightonIOS5Network.validate(helper, library: false))
    }

    // opt-in: a prepared 9B206 disk gets the staged Cydia, the room for it and the ios 5 apt wrapper
    func testDiskEditorStagesCydiaOnAnIPadDisk() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_WIFI_IPAD"] else {
            throw XCTSkip("set BRIGHTON_WIFI_IPAD to a prepared 9B206 disk directory")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("brighton-cydia-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: disk)
        let stage = folder.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let script = Array("#!/bin/bash\n".utf8)
        try Data(script).write(to: stage.appendingPathComponent("blob-0"))
        let manifest = """
        [{"path": "/usr/libexec/brighton-cydia/bootstrap", "kind": "file", "source": "blob-0", "size": \(script.count), "mode": 493, "owner": 0, "group": 0}]
        """
        try Data(manifest.utf8).write(to: stage.appendingPathComponent("manifest.json"))
        func spare() throws -> Int {
            let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            return RootFilesystemRecipe.ipadSpareDictionaries.filter { builder.contains("/Library/Dictionaries/" + $0) }.count
        }
        let before = try spare()
        let editor = try BrightonDiskEditor(disk: disk)
        XCTAssertTrue(try editor.installCydia(stage: stage))
        XCTAssertTrue(try editor.commit())
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertTrue(builder.contains("/usr/libexec/brighton-cydia/bootstrap"))
        XCTAssertTrue(builder.contains("/System/Library/LaunchDaemons/dev.brighton.cydia-bootstrap.plist"))
        XCTAssertTrue(try BrightonAptMethods.isInstalled(in: builder, firmware: .ios5))
        XCTAssertTrue(try BrightonSSHBootstrap.isInstalled(in: builder, firmware: .ios5))
        XCTAssertTrue(try BrightonCtlBootstrap.isInstalled(in: builder, firmware: .ios5))
        XCTAssertFalse(try BrightonSSHBootstrap.isInstalled(in: builder))
        XCTAssertFalse(try BrightonCtlBootstrap.isInstalled(in: builder))
        XCTAssertFalse(try BrightonAptMethods.isInstalled(in: builder))
        XCTAssertEqual(try spare(), 0, "dictionaries before: \(before)")
        XCTAssertEqual(try BrightonDiskOptions.flags(in: builder), BrightonDiskOptions.cydia)
        // a second call finds the bootstrap and leaves the disk alone
        let again = try BrightonDiskEditor(disk: disk)
        XCTAssertFalse(try again.installCydia(stage: stage))
        XCTAssertFalse(try again.commit())
    }
}
