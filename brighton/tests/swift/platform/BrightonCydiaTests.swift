import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonCydiaTests: XCTestCase {
    func testRepositoryTransportInDisposableIOS() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_REPOSITORY_IOS"] else {
            throw XCTSkip("set BRIGHTON_REPOSITORY_IOS to a disposable prepared ios directory")
        }
        let directory = URL(fileURLWithPath: path), disk = directory.appendingPathComponent("disk.hfs")
        _ = try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let sources = try builder.resolvedPath("/etc/apt/sources.list.d")
        if builder.isFolder(at: sources) {
            for name in try builder.children(of: sources) {
                print("source \(name.name): " + String(decoding: try builder.contents(of: sources + "/" + name.name), as: UTF8.self))
            }
        }
        guard builder.contains(try builder.resolvedPath("/usr/bin/apt-get")) else {
            return XCTFail("the disposable ios must have completed Cydia package installation")
        }
        let script = """
        #!/bin/bash
        set -euo pipefail
        sleep 15
        date
        df -k
        mount
        mkdir -p /var/tmp/brighton-repo-lists/partial
        /usr/bin/apt-config dump
        /usr/bin/apt-get -o Dir::Etc::sourcelist=/usr/libexec/brighton-repo-sources.list -o Dir::Etc::sourceparts=/usr/libexec/brighton-repo-empty -o Dir::State::lists=/var/tmp/brighton-repo-lists update
        /usr/bin/apt-cache -o Dir::State::lists=/var/tmp/brighton-repo-lists show apt7
        echo brighton-repository-probe-complete
        """
        try builder.installFile("/usr/libexec/brighton_repo_probe", contents: Array(script.utf8), owner: 0, group: 0, mode: 0o755)
        try builder.addFolder("/usr/libexec/brighton-repo-empty", owner: 0, group: 0, mode: 0o755)
        try builder.installFile("/usr/libexec/brighton-repo-sources.list", contents: Array("deb http://apt.saurik.com/ ios/793.00 main\ndeb http://apt.thebigboss.org/repofiles/cydia/ stable main\n".utf8), owner: 0, group: 0, mode: 0o644)
        let job: [String: Any] = ["Label": "dev.brighton.repoprobe", "RunAtLoad": true,
            "ProgramArguments": ["/bin/bash", "/usr/libexec/brighton_repo_probe"],
            "StandardOutPath": "/var/log/brighton-repositories.log", "StandardErrorPath": "/var/log/brighton-repositories.log"]
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.repoprobe.plist",
            contents: Array(PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)), owner: 0, group: 0, mode: 0o644)
        let staging = directory.appendingPathComponent("probe-staging.hfs")
        try builder.write(to: staging, freeSpace: 32 << 20, maximumVolumeBytes: UInt64(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize!))
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: staging, to: disk)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk, persistent: true, network: true)
        let network = session.platform.networkUART.link as? BrightonNetworkLink
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(240)
        var nextReport = Date()
        while Date() < deadline {
            if Date() >= nextReport {
                print(session.newDiagnostics())
                if let stats = network?.statistics { print("network packets=\(stats.packets_from_ios)/\(stats.packets_to_ios) dns=\(stats.dns_queries) tcp=\(stats.tcp_opened)/\(stats.tcp_refused) active=\(stats.tcp_active) drops=\(stats.dropped_from_ios)/\(stats.dropped_to_ios)") }
                nextReport = Date().addingTimeInterval(10)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(session.stop().storageFlushed)
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let log = String(decoding: try after.contents(of: "/private/var/log/brighton-repositories.log"), as: UTF8.self)
        print(log)
        XCTAssertTrue(log.contains("brighton-repository-probe-complete"), log)
        let lists = try after.children(of: "/private/var/tmp/brighton-repo-lists")
        XCTAssertEqual(lists.filter { $0.name.hasSuffix("_Packages") }.count, 2, log)
        for list in lists where list.name.hasSuffix("_Packages") {
            let contents = try after.contents(of: "/private/var/tmp/brighton-repo-lists/" + list.name)
            XCTAssertGreaterThan(contents.count, 10_000, list.name)
            XCTAssertTrue(String(decoding: contents, as: UTF8.self).contains("Package: "), list.name)
        }
        XCTAssertTrue(log.contains("Package: apt7"), log)
        XCTAssertFalse(log.contains("No space left on device"), log)
    }

    func testBundledTrustHelperContainsBothRoots() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = try BrightonTrustResources.helper()
        XCTAssertEqual(helper.readUInt32LE(at: 0), 0xFEEDFACE)
        XCTAssertEqual(helper.readUInt32LE(at: 4), 12)
        for name in ["isrgrootx1.der", "digicertglobalrootg2.der"] {
            let certificate = try Data(contentsOf: root.appendingPathComponent("ios-tools/brighton_trust/" + name))
            XCTAssertNotNil(helper.range(of: certificate), name)
        }
    }
    func testExistingCydiaDiskRepairPreservesDataAndIsIdempotent() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_CYDIA_REPAIR_DISK"] else {
            throw XCTSkip("set BRIGHTON_CYDIA_REPAIR_DISK to a disposable copy of an existing Cydia disk")
        }
        let url = URL(fileURLWithPath: path)
        let originalSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let before = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: url)))
        let preferences = "/private/var/mobile/Library/Preferences/com.saurik.Cydia.plist"
        let status = try before.contents(of: "/private/var/lib/dpkg/status")
        let preferencesBefore = before.contains(preferences) ? try before.contents(of: preferences) : nil
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: url))
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: url)))
        XCTAssertTrue(after.contains("/.cydia_no_stash"))
        XCTAssertEqual(try after.contents(of: "/private/var/lib/dpkg/status"), status)
        // the user's sources survive, only the dead default goes, and a disk that never ran Cydia gets the live ones
        func sources(_ bytes: [UInt8]) throws -> [String: Any] {
            let plist = try PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any]
            return plist?["CydiaSources"] as? [String: Any] ?? [:]
        }
        let sourcesAfter = try sources(after.contents(of: preferences))
        XCTAssertTrue(BrightonCydiaBootstrap.deadSourceKeys.allSatisfy { sourcesAfter[$0] == nil })
        if let expected = preferencesBefore {
            var kept = try sources(expected)
            for key in BrightonCydiaBootstrap.deadSourceKeys { kept[key] = nil }
            XCTAssertEqual(NSDictionary(dictionary: sourcesAfter), NSDictionary(dictionary: kept))
        } else {
            XCTAssertEqual(NSDictionary(dictionary: sourcesAfter), NSDictionary(dictionary: BrightonCydiaBootstrap.defaultSources()))
        }
        let added = ["/.cydia_no_stash", "/usr/libexec/brighton_trust", "/System/Library/LaunchDaemons/dev.brighton.trust.plist", BrightonCydiaBootstrap.aptConfigurationPath, preferences,
                     BrightonSSHBootstrap.dropbearPath, BrightonSSHBootstrap.scpPath, BrightonSSHBootstrap.hostKeyFolder, BrightonSSHBootstrap.jobPath]
            .filter { !before.contains($0) }.count + (["/usr/libexec/brighton-apt", BrightonAptMethods.folder]
            + (BrightonAptMethods.wrapped + BrightonAptMethods.linked).map { BrightonAptMethods.folder + "/" + $0 }).filter { !before.contains($0) }.count
        let removed = BrightonCydiaBootstrap.aptCachePaths.filter { before.contains($0) }.count
        XCTAssertEqual(after.fileCount, before.fileCount + added - removed)
        XCTAssertEqual(try after.contents(of: BrightonCydiaBootstrap.aptConfigurationPath), BrightonCydiaBootstrap.aptConfiguration)
        XCTAssertEqual(try after.contents(of: "/usr/libexec/brighton_trust"), Array(try BrightonTrustResources.helper()))
        XCTAssertTrue(try BrightonAptMethods.isInstalled(in: after))
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, originalSize)
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: url))
    }

    func testRepairDropsOnlyTheDeadSourceFromUserSources() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_CYDIA_SOURCES_DISK"] else {
            throw XCTSkip("set BRIGHTON_CYDIA_SOURCES_DISK to a disposable copy of an existing Cydia disk")
        }
        let url = URL(fileURLWithPath: path)
        let preferences = BrightonCydiaBootstrap.cydiaPreferencesPath
        func source(_ uri: String, _ distribution: String) -> [String: Any] {
            ["Type": "deb", "URI": uri, "Distribution": distribution, "Sections": distribution == "./" ? [] : ["main"]]
        }
        let user = "deb:https://example.org/repo/:./"
        let sources: [String: Any] = [BrightonCydiaBootstrap.deadSourceKeys[0]: source("http://repo666.ultrasn0w.com/", "./"),
                                      user: source("https://example.org/repo/", "./")]
        let seeded = try PropertyListSerialization.data(fromPropertyList: ["CydiaVersion": 1, "CydiaSources": sources, "Other": "kept"],
                                                        format: .binary, options: 0)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: url)))
        try builder.installFile(preferences, contents: Array(seeded), owner: 501, group: 501, mode: 0o600)
        let staged = url.deletingLastPathComponent().appendingPathComponent("sources-staged.hfs")
        try builder.journal(size: 8 << 20)
        try builder.write(to: staged, freeSpace: min(builder.volumeFreeBytes, 8 << 20),
                          maximumVolumeBytes: UInt64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: staged, to: url)
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: url))
        let after = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: url)))
        let plist = try PropertyListSerialization.propertyList(from: Data(after.contents(of: preferences)), format: nil) as? [String: Any]
        let kept = plist?["CydiaSources"] as? [String: Any]
        XCTAssertEqual(Set(kept?.keys.map { $0 } ?? []), [user])
        XCTAssertEqual(plist?["Other"] as? String, "kept")
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: url))
    }

    func testIOSInstallsModernRootsInTrustStore() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_TRUST_IOS"] else {
            throw XCTSkip("set BRIGHTON_TRUST_IOS to a disposable prepared ios directory")
        }
        let directory = URL(fileURLWithPath: path), disk = directory.appendingPathComponent("disk.hfs")
        _ = try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk)
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk,
            persistent: true, network: true)
        session.start()
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(80)
        while Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
        XCTAssertTrue(session.stop().storageFlushed)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let log = String(decoding: try builder.contents(of: "/private/var/log/brighton-trust.log"), as: UTF8.self)
        print(log)
        XCTAssertTrue(log.contains("121 roots") && log.contains(" 0 failed"), log)
        XCTAssertTrue(builder.contains("/private/var/Keychains/TrustStore.sqlite3"))
    }

    func testReferenceIOSConfiguresCydia() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_CYDIA_IOS"] else {
            throw XCTSkip("set BRIGHTON_CYDIA_IOS for the first boot package installation probe")
        }
        let directory = URL(fileURLWithPath: path)
        let disk = directory.appendingPathComponent("disk.hfs")
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")),
            rootFilesystem: disk, persistent: true, network: true)
        session.start()
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertTrue(session.stop().storageFlushed)
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for name in ["/private/var/log/brighton-cydia-launch.log", "/private/var/log/brighton-cydia.log"] {
            if builder.contains(name) {
                print(name + ":\n" + String(decoding: try builder.contents(of: name), as: UTF8.self))
            }
        }
        XCTAssertTrue(builder.contains("/private/var/lib/brighton/cydia-ready"))
        XCTAssertTrue(builder.contains("/Applications/Cydia.app/Cydia"))
        for name in ["GameKit@2x.artwork", "GameKit@2x~iphone.artwork"] {
            XCTAssertTrue(builder.contains("/System/Library/Frameworks/GameKit.framework/" + name), name)
        }
        let status = String(decoding: try builder.contents(of: "/private/var/lib/dpkg/status"), as: UTF8.self)
        for package in ["cydia", "dpkg", "apt7", "ncurses", "firmware"] {
            let record = status.components(separatedBy: "\n\n").first { $0.hasPrefix("Package: " + package + "\n") }
            XCTAssertTrue(record?.contains("Status: install ok installed") == true, package)
        }
    }
}
