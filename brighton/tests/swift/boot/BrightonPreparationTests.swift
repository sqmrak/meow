import XCTest
@testable import BrightonEngine

final class BrightonPreparationTests: XCTestCase {
    func testBootReadFilesAcceptWindowsAndUnixLineEndings() {
        let paths = ["/sbin/launchd", "/Applications/Preferences.app/Preferences", "/folder/file with spaces"]
        let lines = ["# boot files", paths[0], "", "# apps", paths[1], paths[2]]
        for separator in ["\n", "\r\n", "\r"] {
            XCTAssertEqual(RootFilesystemRecipe.fileList(lines.joined(separator: separator) + separator), paths)
        }
    }

    func testIOS3RecipeWritesAnUnjournaledRootAndPreservesSystemPrograms() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS3"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 to a prepared 7C145 directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        let builder = try RootFilesystemBuilder(volume: volume)
        let program = try builder.contents(of: "/sbin/launchd")
        let job = try builder.contents(of: "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist")
        let logo = try builder.contents(of: BrightonBootLogo.path)
        try RootFilesystemRecipe.applyIOS3(to: builder, bootLogo: logo)
        let activation = RootFilesystemRecipe.lockdowndIOS3Activation
        let lockdown = try builder.contents(of: "/usr/libexec/lockdownd")
        XCTAssertEqual(Array(lockdown[activation.offset..<activation.offset + activation.patched.count]), activation.patched)
        XCTAssertFalse(try RootFilesystemRecipe.applyHactivation(to: builder, site: activation, build: "7C145"))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".hfs")
        defer { try? FileManager.default.removeItem(at: output) }
        try builder.write(to: output, freeSpace: RootFilesystemRecipe.freeSpace)
        let rebuilt = try HFSPlusVolume(source: FileVolumeSource(url: output))
        XCTAssertEqual(rebuilt.header.attributes & HFSPlusVolumeHeader.journaledAttribute, 0)
        XCTAssertEqual(rebuilt.header.bytes.be32(12), 0)
        let checked = try RootFilesystemBuilder(volume: rebuilt)
        XCTAssertFalse(checked.contains("/.journal"))
        XCTAssertFalse(checked.contains("/.journal_info_block"))
        XCTAssertEqual(try checked.contents(of: "/sbin/launchd"), program)
        XCTAssertEqual(try checked.contents(of: "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist"), job)
        XCTAssertEqual(String(decoding: try checked.contents(of: "/private/etc/fstab"), as: UTF8.self), "/dev/md0 / hfs rw 0 1\n")
    }

    func testIOS3BootReadFilesAreStoredUncompressedWithTheirContents() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS3"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 to a prepared 7C145 directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        let list = RootFilesystemRecipe.fileList(try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ios-tools/prebuilt/boot_read_files_ios3.txt")))
        XCTAssertEqual(list.count, 23)
        let before = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        let compressedBefore = try before.catalogRecords().filter { $0.isFile && $0.isCompressed }.count
        let builder = try RootFilesystemBuilder(volume: before)
        let contents = try list.map { try builder.contents(of: $0) }
        try RootFilesystemRecipe.applyIOS3(to: builder, bootLogo: builder.contents(of: BrightonBootLogo.path),
                                          bootReadFiles: list + ["/missing/file"], interfaceArtwork: false)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".hfs")
        defer { try? FileManager.default.removeItem(at: output) }
        try builder.write(to: output, freeSpace: RootFilesystemRecipe.freeSpace)
        let after = try HFSPlusVolume(source: FileVolumeSource(url: output))
        XCTAssertEqual(try after.catalogRecords().filter { $0.isFile && $0.isCompressed }.count, compressedBefore - list.count)
        let checked = try RootFilesystemBuilder(volume: after)
        for (path, bytes) in zip(list, contents) { XCTAssertEqual(try checked.contents(of: path), bytes, path) }
    }

    func testIOS3DiskEditsAndResizePreserveUnjournaledVolume() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS3"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 to a prepared 7C145 directory")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: disk)
        let editor = try BrightonDiskEditor(disk: disk)
        try editor.setTimeZone("Etc/UTC", utcOffset: 0)
        XCTAssertTrue(try editor.commit())
        func check() throws {
            let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
            XCTAssertEqual(volume.header.attributes & HFSPlusVolumeHeader.journaledAttribute, 0)
            let builder = try RootFilesystemBuilder(volume: volume)
            XCTAssertEqual(BrightonDiskOptions.timeZone(in: builder), "Etc/UTC")
        }
        try check()
        try BrightonDiskResize.resize(disk, bytes: 2 << 30)
        try check()
        XCTAssertEqual(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, 2 << 30)
    }

    func testIOS3RepairSelectsMatchingProgramsAndPreservesTheRootFormat() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS3"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS3 to a prepared 7C145 directory")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk.hfs")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path).appendingPathComponent("disk.hfs"), to: disk)
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: .iPodTouch3))
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: .iPodTouch3))
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        XCTAssertEqual(volume.header.attributes & HFSPlusVolumeHeader.journaledAttribute, 0)
        let builder = try RootFilesystemBuilder(volume: volume)
        let preferences = try PropertyListSerialization.propertyList(
            from: Data(builder.contents(of: BrightonDiskEditor.springBoardPreferences)), format: nil) as? [String: Any]
        XCTAssertEqual(preferences?[BrightonDiskEditor.carrierKey] as? String, "Brighton")
        XCTAssertEqual(preferences?["SBLastSystemVersion"] as? String, "7C145")
        XCTAssertTrue(try BrightonSSHBootstrap.isInstalled(in: builder, firmware: .ios3))
        XCTAssertEqual(try builder.contents(of: "/usr/libexec/brighton_netd"), Array(try BrightonIOS3Resources.netd()))
        let site = RootFilesystemRecipe.lockdowndIOS3Activation
        let lockdownd = try builder.contents(of: "/usr/libexec/lockdownd")
        XCTAssertEqual(Array(lockdownd[site.offset..<site.offset + site.patched.count]), site.patched)
    }

    func testFirmwareServiceOptions() throws {
        for device in BrightonDevice.all {
            XCTAssertEqual(device.services.supportedOptions, BrightonDiskOptions.all)
            XCTAssertEqual(device.services.defaultOptions, BrightonDiskOptions.all)
            for flags in 0...BrightonDiskOptions.all {
                XCTAssertNoThrow(try device.services.validate(flags))
            }
            XCTAssertThrowsError(try device.services.validate(256))
        }
    }

    func testSharedNetworkServiceInstallerSelectsGuestPrograms() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS to a prepared disk directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        for device in BrightonDevice.all {
            guard device.services.supportedOptions & BrightonDiskOptions.network != 0 else { continue }
            let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            let options = try BrightonDiskOptions(bytes: 2 << 30, flags: BrightonDiskOptions.network)
            try device.services.installAdditions(in: builder, cydia: disk.appendingPathComponent("unused"), options: options)
            XCTAssertTrue(try BrightonSSHBootstrap.isInstalled(in: builder, firmware: device.services.firmware))
            XCTAssertFalse(try BrightonSSHBootstrap.isInstalled(in: builder, firmware: device.services.ios5 ? .ios6 : .ios5))
        }
    }

    func testDiskEditsPreserveExplicitNetworkChoice() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS to a prepared disk directory")
        }
        let disk = URL(fileURLWithPath: path).appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for network in [false, true] {
            let original = try PropertyListSerialization.data(fromPropertyList:
                ["version": 1, "flags": 5, "network": network], format: .binary, options: 0)
            try builder.installFile(BrightonDiskOptions.path, contents: Array(original), owner: 0, group: 0, mode: 0o644)
            try BrightonDiskOptions.write(flags: 5, timeZone: "", in: builder)
            let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
                BrightonDiskOptions.path)), format: nil) as? [String: Any])
            XCTAssertEqual(saved["network"] as? Bool, network)
        }
        let old = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": 1], format: .binary, options: 0)
        try builder.installFile(BrightonDiskOptions.path, contents: Array(old), owner: 0, group: 0, mode: 0o644)
        try BrightonDiskOptions.write(flags: 1, timeZone: "", in: builder)
        let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            BrightonDiskOptions.path)), format: nil) as? [String: Any])
        XCTAssertNil(saved["network"])
    }

    func testPreparedIPadPreservesSystemServices() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IPAD"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IPAD to a prepared 9B206 directory")
        }
        let directory = URL(fileURLWithPath: path)
        XCTAssertEqual(BrightonDevice.identify(deviceTree: try Data(contentsOf: directory.appendingPathComponent("tree.bin"))), .iPad1)
        let disk = directory.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let lockdown = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            "/System/Library/LaunchDaemons/com.apple.mobile.lockdown.plist")), format: nil) as? [String: Any])
        XCTAssertEqual(lockdown["ProgramArguments"] as? [String], ["/usr/libexec/lockdownd"])
        XCTAssertNotNil(lockdown["Sockets"] as? [String: Any])
        XCTAssertFalse(builder.contains("/usr/libexec/brighton_lockdownd"))
        let logo = try XCTUnwrap(BrightonBootLogo.load(rootFilesystem: disk, key: ReferenceFirmwareKeys.iPad1.appleLogo))
        XCTAssertEqual(logo.width, 72)
        XCTAssertEqual(logo.height, 84)
        for name in ["itunesstored", "apsd", "backupd", "fairplayd.K48", "usbptpd", "wifid", "iapd", "locationd"] {
            XCTAssertTrue(builder.contains("/System/Library/LaunchDaemons/com.apple.\(name).plist"), name)
        }
        XCTAssertFalse(try builder.contents(of: "/usr/libexec/keybag_bootstrap").isEmpty)
        XCTAssertEqual(String(decoding: try builder.contents(of: "/private/etc/fstab"), as: UTF8.self), "/dev/md0 / hfs rw 0 1\n")
        for name in ["com.apple.purplebuddy.plist", "ByHost/com.apple.purplebuddy.plist"] {
            let setup = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of:
                "/private/var/mobile/Library/Preferences/" + name)), format: nil) as? [String: Any])
            XCTAssertEqual(setup["SetupDone"] as? Bool, true)
            XCTAssertEqual(setup["SetupVersion"] as? Int, 3)
        }
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk)
        XCTAssertEqual(session.device, .iPad1)
        XCTAssertEqual(session.entries.sharedRegion, 0x801E_1008)
    }

    func testRetiredFlagsAreIgnored() throws {
        let choices: [(UInt32, UInt32)] = [(0, 0), (64, 0), (127, 63), (128, 0), (255, 63)]
        for (saved, expected) in choices {
            XCTAssertEqual(try BrightonDiskOptions(bytes: 2 << 30, flags: saved).flags, expected)
        }
        XCTAssertEqual(BrightonDiskOptions.all, 63)
        XCTAssertThrowsError(try BrightonDiskOptions(bytes: 2 << 30, flags: 256))
    }

    func testRecipePreservesFirmwareLanguages() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_LANGUAGE_ROOTFS"] else {
            throw XCTSkip("set BRIGHTON_LANGUAGE_ROOTFS to the original decrypted root filesystem")
        }
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: UDIFDiskImage(url: URL(fileURLWithPath: path))))
        let folders = ["/System/Library/Fonts/Cache", "/System/Library/TextInput", "/System/Library/LinguisticData",
            "/System/Library/PrivateFrameworks/VoiceServices.framework/TTSResources",
            "/System/Library/PrivateFrameworks/VoiceServices.framework/RecognitionResources",
            "/usr/share/mecabra", "/usr/share/tokenizer"]
        var before: [String: [String]] = [:]
        for folder in folders {
            before[folder] = try builder.children(of: folder).map(\.name).sorted()
            XCTAssertFalse(try XCTUnwrap(before[folder]).isEmpty, folder)
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ios-tools/prebuilt")
        try RootFilesystemRecipe.apply(to: builder,
            keybagBootstrap: Array(Data(contentsOf: resources.appendingPathComponent("keybag_bootstrap.bin"))),
            interfaceArtwork: false, statusBarName: false)
        for folder in folders {
            XCTAssertEqual(try builder.children(of: folder).map(\.name).sorted(), before[folder], folder)
        }
        if let prepared = ProcessInfo.processInfo.environment["BRIGHTON_LANGUAGE_PREPARED"] {
            let written = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: URL(fileURLWithPath: prepared))))
            for folder in folders {
                XCTAssertEqual(try written.children(of: folder).map(\.name).sorted(), before[folder], folder)
            }
            let font = "/System/Library/Fonts/Cache/STHeiti-Light.ttc"
            XCTAssertEqual(try written.contents(of: font), try builder.contents(of: font))
        }
        let old = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": 127], format: .binary, options: 0)
        try builder.installFile(BrightonDiskOptions.path, contents: Array(old), owner: 0, group: 0, mode: 0o644)
        XCTAssertEqual(try BrightonDiskOptions.flags(in: builder), 63)
        try BrightonDiskOptions.write(flags: 255, timeZone: "", in: builder)
        let written = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(builder.contents(of: BrightonDiskOptions.path)), format: nil) as? [String: Any])
        XCTAssertEqual((written["flags"] as? NSNumber)?.uint32Value, 191)
    }

    func testPreparedReferenceIOSLoads() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGHTON_PREPARED_IOS"] else {
            throw XCTSkip("set BRIGHTON_PREPARED_IOS for the local reference firmware probe")
        }
        let directory = URL(fileURLWithPath: path)
        let disk = directory.appendingPathComponent("disk.hfs")
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let backboard = try builder.contents(of: "/System/Library/LaunchDaemons/com.apple.backboardd.plist")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(backboard), format: nil) as? [String: Any])
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: Any])
        XCTAssertEqual(environment["CA_NO_ACCEL"] as? String, "1")
        XCTAssertEqual(environment["CA_ENABLE_OGL"] as? String, "1")
        XCTAssertEqual(String(decoding: try builder.contents(of: "/private/etc/fstab"), as: UTF8.self), "/dev/md0 / hfs rw 0 1\n")
        XCTAssertFalse(try builder.contents(of: "/usr/libexec/keybag_bootstrap").isEmpty)
        XCTAssertFalse(try builder.contents(of: "/usr/libexec/brighton_syncd").isEmpty)
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: try builder.contents(of: RootFilesystemRecipe.springBoardPath)), true)
        _ = try RootFilesystemRecipe.applyStatusBarName(to: builder)
        let text = RootFilesystemRecipe.springBoardDesktopOperatorString
        var springBoard = try builder.contents(of: RootFilesystemRecipe.springBoardPath)
        XCTAssertEqual(Array(springBoard[text.offset..<text.offset + text.patched.count]), Array("Brighton\0".utf8))
        XCTAssertFalse(try RootFilesystemRecipe.applyStatusBarName(to: builder))
        try RootFilesystemRecipe.setStatusBarName("Test", in: &springBoard)
        try builder.replaceContents(of: RootFilesystemRecipe.springBoardPath, with: springBoard)
        XCTAssertTrue(try RootFilesystemRecipe.applyStatusBarName(to: builder))
        XCTAssertFalse(try RootFilesystemRecipe.applyStatusBarName(to: builder))
        let session = try EmulationSession(kernel: Data(contentsOf: directory.appendingPathComponent("kernel.macho")),
            deviceTree: Data(contentsOf: directory.appendingPathComponent("tree.bin")), rootFilesystem: disk)
        withExtendedLifetime(session) {}
    }

    func testIOS5ActivationSiteChangesOnlyTheCbz() {
        let site = RootFilesystemRecipe.lockdowndIOS5Activation
        XCTAssertEqual(site.original.count, site.patched.count)
        XCTAssertEqual(site.offset, 0xB932)
        let changed = site.original.indices.filter { site.original[$0] != site.patched[$0] }
        XCTAssertEqual(changed, [4, 5])
        XCTAssertEqual(Array(site.original[4...5]), [0x68, 0xB1])
        XCTAssertEqual(Array(site.patched[4...5]), [0x00, 0xBF])
        XCTAssertEqual(Array(site.original[0...3]), [0xFF, 0xF7, 0x33, 0xFE])
    }

    func testCustomStatusBarNameFitsKnownSlots() throws {
        for (code, text) in [
            (RootFilesystemRecipe.springBoardOperatorName, RootFilesystemRecipe.springBoardOperatorString),
            (RootFilesystemRecipe.springBoardOperatorNameIOS5, RootFilesystemRecipe.springBoardOperatorStringIOS5),
        ] {
            var binary = [UInt8](repeating: 0, count: max(code.offset + code.original.count, text.offset + text.original.count))
            binary.replaceSubrange(code.offset..<code.offset + code.original.count, with: code.original)
            XCTAssertThrowsError(try RootFilesystemRecipe.setStatusBarName("toolong!", in: &binary))
            XCTAssertThrowsError(try RootFilesystemRecipe.setStatusBarName("Привет", in: &binary))
            try RootFilesystemRecipe.setStatusBarName("Bright!", in: &binary)
            XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: binary), true)
            XCTAssertEqual(Array(binary[text.offset..<text.offset + 8]), Array("Bright!\0".utf8))
            try RootFilesystemRecipe.setStatusBarName("Test", in: &binary)
            XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: binary), true)
            XCTAssertEqual(Array(binary[text.offset..<text.offset + 8]), Array("Test\0\0\0\0".utf8))
        }
    }

    func testStatusBarNameSites() {
        let code = RootFilesystemRecipe.springBoardOperatorName, string = RootFilesystemRecipe.springBoardOperatorString
        var binary = [UInt8](repeating: 0, count: string.offset + string.original.count)
        binary.replaceSubrange(code.offset..<code.offset + code.original.count, with: code.original)
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: binary), false)
        var patched = binary
        patched.replaceSubrange(code.offset..<code.offset + code.patched.count, with: code.patched)
        XCTAssertNil(RootFilesystemRecipe.statusBarName(in: patched))
        patched.replaceSubrange(string.offset..<string.offset + string.patched.count, with: string.patched)
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: patched), true)
        var foreign = binary
        foreign[code.offset] ^= 1
        XCTAssertNil(RootFilesystemRecipe.statusBarName(in: foreign))
        XCTAssertNil(RootFilesystemRecipe.statusBarName(in: Array(binary.prefix(code.offset + code.original.count - 1))))

        let desktopCode = RootFilesystemRecipe.springBoardDesktopOperatorName
        let desktopString = RootFilesystemRecipe.springBoardDesktopOperatorString
        var desktop = Array(binary.dropLast())
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: desktop), false)
        desktop.replaceSubrange(desktopCode.offset..<desktopCode.offset + desktopCode.patched.count, with: desktopCode.patched)
        XCTAssertNil(RootFilesystemRecipe.statusBarName(in: desktop))
        desktop.replaceSubrange(desktopString.offset..<desktopString.offset + desktopString.patched.count, with: desktopString.patched)
        XCTAssertEqual(RootFilesystemRecipe.statusBarName(in: desktop), true)
        XCTAssertEqual(Array(string.patched.prefix(7)), Array("sqmrak\0".utf8))
    }

    func testSHA1AndHMACVectors() throws {
        XCTAssertEqual(try BrightonHash.sha1(Array("abc".utf8)), Array(Data(hex: "a9993e364706816aba3e25717850c26c9cd0d89d")))
        XCTAssertEqual(try BrightonHash.sha1([]), Array(Data(hex: "da39a3ee5e6b4b0d3255bfef95601890afd80709")))
        XCTAssertEqual(try BrightonHash.hmacSHA1(Array("Hi There".utf8), key: [UInt8](repeating: 0x0b, count: 20)),
            Array(Data(hex: "b617318655057264e28bc0b6fb378c8ef146be00")))
        XCTAssertThrowsError(try BrightonHash.hmacSHA1([], key: []))
    }

    func testRawDeflateRejectsTruncationAndWrongOutputSize() throws {
        let stream: [UInt8] = [0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00]
        XCTAssertEqual(try BrightonInflate.raw(stream, expected: 5), Array("hello".utf8))
        for length in 0..<stream.count {
            XCTAssertThrowsError(try BrightonInflate.raw(Array(stream.prefix(length)), expected: 5))
        }
        XCTAssertThrowsError(try BrightonInflate.raw(stream, expected: 4))
        XCTAssertThrowsError(try BrightonInflate.raw(stream, expected: 6))
        XCTAssertThrowsError(try BrightonInflate.raw(stream, expected: 0))
        XCTAssertThrowsError(try BrightonInflate.raw(stream, expected: (128 << 20) + 1))
    }

    func testEncryptedDiskImageAcrossSplitReads() throws {
        let key = Array(0..<36).map(UInt8.init)
        let plain = Array(0..<32).map(UInt8.init)
        let iv = try BrightonHash.hmacSHA1([0, 0, 0, 0], key: Array(key.suffix(20)))
        let encrypted = try BrightonAES.crypt(Data(plain), key: Array(key.prefix(16)), iv: Array(iv.prefix(16)), encrypt: true, cbc: true)
        var image = Data(repeating: 0, count: 72)
        image.replaceSubrange(0..<8, with: "encrcdsa".utf8)
        image[11] = 2
        image[55] = 32
        image[63] = 32
        image[71] = 72
        image.append(encrypted)
        for stride in [1, 7, 16, 72, 104] {
            var result: [UInt8] = []
            let decoder = try EncryptedDiskImageDecryptor(key: key) { result += $0 }
            var offset = 0
            while offset < image.count {
                let end = min(image.count, offset + stride)
                try image.subdata(in: offset..<end).withUnsafeBytes { try decoder.feed($0) }
                offset = end
            }
            XCTAssertTrue(decoder.isComplete)
            XCTAssertEqual(result, plain)
        }
        let incomplete = try EncryptedDiskImageDecryptor(key: key) { _ in XCTFail("truncated block was emitted") }
        try image.dropLast().withUnsafeBytes { try incomplete.feed($0) }
        XCTAssertFalse(incomplete.isComplete)
        XCTAssertThrowsError(try EncryptedDiskImageDecryptor(key: [], output: { _ in }))
        for (offset, value) in [(11, UInt8(1)), (55, UInt8(0)), (71, UInt8(0)), (52, UInt8(0x7f)), (56, UInt8(0x7f))] {
            var invalid = image
            invalid[offset] = value
            let decoder = try EncryptedDiskImageDecryptor(key: key) { _ in XCTFail("invalid header was accepted") }
            XCTAssertThrowsError(try invalid.withUnsafeBytes { try decoder.feed($0) })
        }
    }
}
