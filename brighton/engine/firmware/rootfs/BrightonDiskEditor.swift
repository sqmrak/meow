import Foundation

/// Changes the files of a stopped ios disk: applications, media, options. The edits collect in
/// memory and `commit` rewrites the volume next to the disk and swaps it in with one rename, so a
/// failure at any point leaves the previous disk as it was
public final class BrightonDiskEditor {
    public enum Failure: Error, CustomStringConvertible {
        case notHFSPlus
        case badName(String)
        case unknownApp(String)
        public var description: String {
            switch self {
            case .notHFSPlus: return "the ios disk is not an hfs+ volume"
            case .badName(let name): return "\(name) is not a usable file name"
            case .unknownApp(let name): return "no application \(name) in the ios"
            }
        }
    }

    public enum Kind: UInt32 {
        /// goes to `/var/mobile/Media/DCIM/100APPLE`, the photos app finds it after the next scan
        case photo = 1
        /// goes to `/var/mobile/Media/Brighton/Inbox`, the ios installs or imports it at boot
        case inbox = 2
        /// goes to `/var/mobile/Media/Brighton/Files`
        case file = 3
    }

    static let photoFolder = "/private/var/mobile/Media/DCIM/100APPLE"
    static let inboxFolder = "/private/var/mobile/Media/Brighton/Inbox"
    static let filesFolder = "/private/var/mobile/Media/Brighton/Files"
    static let mobile: UInt32 = 501
    private static let nameLimit = 128

    private let disk: URL
    private let builder: RootFilesystemBuilder
    private let originalSize: UInt64
    private let journaled: Bool
    private var changed = false

    public init(disk: URL) throws {
        let values = try brightonHostFileInfo(disk)
        let size = values.size
        guard values.isRegularFile, !values.isSymbolicLink, size > 1026 else {
            throw HFSPlusError.unsupported("editing needs a regular ios disk")
        }
        let input = try FileHandle(forReadingFrom: disk)
        defer { try? input.close() }
        try input.seek(toOffset: 1024)
        let signature = try input.read(upToCount: 2)
        guard signature == Data([0x48, 0x2B]) || signature == Data([0x48, 0x58]) else { throw Failure.notHFSPlus }
        self.disk = disk
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        journaled = volume.header.attributes & HFSPlusVolumeHeader.journaledAttribute != 0
        builder = try RootFilesystemBuilder(volume: volume)
        originalSize = UInt64(size)
    }


    public func apps(icons: Bool = true) throws -> [BrightonApp] { try BrightonApps.list(in: builder, icons: icons) }
    public func exists(_ path: String) -> Bool { builder.contains(path) }
    public func children(of path: String) throws -> [String] { try builder.children(of: path).map(\.name) }
    public func read(_ path: String) throws -> [UInt8] { try builder.contents(of: path) }
    public var freeBytes: UInt64 { builder.volumeFreeBytes }
    /// removes a file or folder, as `rm -rf` would; written by `commit()`
    public func removeItem(_ path: String) throws {
        guard builder.contains(path) else { return }
        try builder.remove(path)
        changed = true
    }


    /// Copies the apps of the ipa files into /Applications, and returns their names
    @discardableResult
    public func installIPAs(_ urls: [URL], staging: URL) throws -> [String] {
        let installed = try IPAInstaller.install(urls, into: builder, stagingDirectory: staging)
        try forgetInstalledApps()
        changed = true
        return installed.map(\.name)
    }

    public func removeApp(folder: String) throws {
        guard Self.isPlainName(folder), let app = try apps(icons: false).first(where: { $0.folder == folder }) else {
            throw Failure.unknownApp(folder)
        }
        guard !app.isProtected else { throw Failure.unknownApp(folder) }
        guard let path = try BrightonApps.removablePath(folder: folder, in: builder) else { throw Failure.unknownApp(folder) }
        try builder.remove(path)
        try forgetInstalledApps()
        changed = true
    }

    /// SpringBoard lists the apps of its installation cache and launch services database, and
    /// builds them again from /Applications when they are missing
    private func forgetInstalledApps() throws {
        let version = try PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            "/System/Library/CoreServices/SystemVersion.plist")), format: nil) as? [String: Any]
        let build = version?["ProductBuildVersion"] as? String
        let installationMap = build == "9B206" || build == "7C145"
        if installationMap { try BrightonApplicationRegistration.update(in: builder) }
        let caches = "/private/var/mobile/Library/Caches"
        guard builder.isFolder(at: caches) else { return }
        for name in try builder.children(of: caches).map(\.name)
        where (!installationMap && name.hasPrefix("com.apple.mobile.installation")) || name.hasPrefix("com.apple.LaunchServices-") || name == "com.apple.IconsCache" {
            try builder.remove(caches + "/" + name)
        }
    }


    public enum Option {
        case statusBarName
        var flag: UInt32 { BrightonDiskOptions.statusBarName }
    }

    /// the patch sites exist only in the 10B500 and 9B206 SpringBoard, 7C145 draws its own "iPod" artwork
    public func isAvailable(_ option: Option) throws -> Bool {
        switch option {
        case .statusBarName: return try RootFilesystemRecipe.statusBarName(in: builder.contents(of: RootFilesystemRecipe.springBoardPath)) != nil
        }
    }

    static let springBoardPreferences = "/private/var/mobile/Library/Preferences/com.apple.springboard.plist"
    static let carrierKey = "SBFakeCarrier"
    static let carrierNameLimit = 24

    private func buildVersion() throws -> String? {
        let version = try PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            "/System/Library/CoreServices/SystemVersion.plist")), format: nil) as? [String: Any]
        return version?["ProductBuildVersion"] as? String
    }

    /// 7C145 SpringBoard returns the SBFakeCarrier preference where it would answer "iPod", so the name is
    /// text in its preferences instead of a patch. the other firmwares keep the binary patch above
    public func carrierNameAvailable() throws -> Bool { try buildVersion() == "7C145" }

    /// the name shown in place of "iPod", nil while the disk shows the stock label
    public func carrierName() throws -> String? {
        guard try carrierNameAvailable(), builder.contains(Self.springBoardPreferences),
              let plist = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: Self.springBoardPreferences)),
                                                                     format: nil) as? [String: Any] else { return nil }
        return plist[Self.carrierKey] as? String
    }

    /// nil or an empty name brings the stock label back
    public func setCarrierName(_ name: String?) throws {
        guard try carrierNameAvailable() else { throw HFSPlusError.unsupported("a status bar name needs ios 3.1.1 7C145") }
        let value = name ?? ""
        let scalars = value.unicodeScalars
        // SpringBoard keeps "default" for the stock label, and the bar has room for a short word
        guard scalars.count <= Self.carrierNameLimit, value.lowercased() != "default",
              !scalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw HFSPlusError.unsupported("the status bar name is at most \(Self.carrierNameLimit) characters without controls")
        }
        try builder.editPropertyList(Self.springBoardPreferences) { plist in
            if value.isEmpty { plist.removeObject(forKey: Self.carrierKey) } else { plist[Self.carrierKey] = value }
        }
        changed = true
    }

    func setStatusName(_ name: String) throws {
        if try carrierNameAvailable() {
            try setCarrierName(name)
        } else if name.isEmpty {
            try set(.statusBarName, enabled: false)
        } else {
            var binary = try builder.contents(of: RootFilesystemRecipe.springBoardPath)
            try RootFilesystemRecipe.setStatusBarName(name, in: &binary)
            try CodeDirectory.updatePageHashes(&binary)
            try builder.replaceContents(of: RootFilesystemRecipe.springBoardPath, with: binary)
            changed = true
        }
    }

    func applyDesktopStatusBarName() throws {
        guard try buildVersion() == "10B500" else { throw HFSPlusError.unsupported("the desktop name needs iOS 6.1.6 10B500") }
        if try RootFilesystemRecipe.applyDesktopStatusBarName(to: builder) { changed = true }
    }

    func configureDesktopLink(helper: Data?) throws {
        let service = "/System/Library/LaunchDaemons/dev.brighton.netd.plist"
        let stock = "/usr/libexec/brighton_netd"
        let desktop = "/usr/libexec/brighton_netd_desktop"
        guard builder.contains(service) else {
            if helper != nil { throw HFSPlusError.unsupported("the iOS disk has no Brighton network service") }
            return
        }
        let bytes = try builder.contents(of: service)
        let object = try PropertyListSerialization.propertyList(from: Data(bytes), format: nil)
        guard let job = object as? [String: Any], let arguments = job["ProgramArguments"] as? [String] else {
            if helper != nil { throw HFSPlusError.unsupported("the iOS disk has a custom Brighton network service") }
            return
        }
        let executable = helper == nil ? stock : desktop
        if let helper {
            guard try buildVersion() == "10B500" else {
                throw HFSPlusError.unsupported("the desktop link needs iOS 6.1.6 10B500")
            }
            let bytes = Array(helper)
            guard bytes.starts(with: [0xCE, 0xFA, 0xED, 0xFE]) else {
                throw HFSPlusError.corrupt("Brighton desktop network daemon")
            }
            if try !builder.contains(desktop) || builder.contents(of: desktop) != bytes {
                try builder.installFile(desktop, contents: bytes, owner: 0, group: 0, mode: 0o755)
                changed = true
            }
        }
        guard arguments == [stock] || arguments == [desktop] else {
            if helper != nil { throw HFSPlusError.unsupported("the iOS disk has a custom Brighton network service") }
            return
        }
        let diagnostics = "/var/log/brighton-netd-desktop.log"
        let oldLog = job["StandardErrorPath"] as? String
        let log = helper != nil ? (oldLog ?? diagnostics) : (oldLog == diagnostics ? nil : oldLog)
        if arguments != [executable] || oldLog != log {
            try builder.editPropertyList(service) {
                $0["ProgramArguments"] = [executable]
                if let log { $0["StandardErrorPath"] = log }
                else { $0.removeObject(forKey: "StandardErrorPath") }
            }
            changed = true
        }
    }

    public func isEnabled(_ option: Option) throws -> Bool {
        switch option {
        case .statusBarName: return try RootFilesystemRecipe.statusBarName(in: builder.contents(of: RootFilesystemRecipe.springBoardPath)) == true
        }
    }

    /// the disk starts the way the option says. The option flags of the disk follow, so the checks at
    /// the next start keep what was chosen here
    public func set(_ option: Option, enabled: Bool) throws {
        switch option {
        case .statusBarName:
            if enabled { try RootFilesystemRecipe.applyStatusBarName(to: builder) } else { try RootFilesystemRecipe.revertStatusBarName(in: builder) }
        }
        let flags = try BrightonDiskOptions.flags(in: builder)
        try BrightonDiskOptions.write(flags: enabled ? flags | option.flag : flags & ~option.flag,
                                      timeZone: BrightonDiskOptions.timeZone(in: builder), in: builder)
        changed = true
    }

    /// Points the ios at an android zone, see `BrightonTimeZone`
    public func setTimeZone(_ id: String, utcOffset: Int?) throws {
        try BrightonTimeZone.install(id, offset: utcOffset, in: builder)
        try BrightonDiskOptions.write(flags: try BrightonDiskOptions.flags(in: builder), timeZone: id, in: builder)
        changed = true
    }


    /// Adds a file. `name` is the file name only, an existing file of that name is replaced. A photo
    /// keeps only the extension of `name` and gets the next free `IMG_NNNN`, as a camera names them
    public func put(_ source: URL, kind: Kind, name requested: String) throws {
        guard Self.isPlainName(requested) else { throw Failure.badName(requested) }
        var name = requested
        if kind == .photo {
            // a camera numbers its files across extensions
            let taken = builder.contains(Self.photoFolder) ? Set(try builder.children(of: Self.photoFolder).map { String($0.name.uppercased().prefix(8)) }) : []
            let ext = (requested as NSString).pathExtension.uppercased()
            guard !ext.isEmpty, ext.utf8.count <= 5, ext.unicodeScalars.allSatisfy({ ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x30 && $0.value <= 0x39) }) else {
                throw Failure.badName(requested)
            }
            guard let number = (1...9999).first(where: { !taken.contains(String(format: "IMG_%04d", $0)) }) else {
                throw Failure.badName(requested)
            }
            name = String(format: "IMG_%04d.", number) + ext
        }
        let length = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(UInt64.init) ?? 0
        let folder: String
        switch kind {
        case .photo: folder = Self.photoFolder
        case .inbox: folder = Self.inboxFolder
        case .file: folder = Self.filesFolder
        }
        try ensureFolder(folder)
        try builder.installFile(folder + "/" + name, from: source, length: length, owner: Self.mobile, group: Self.mobile, mode: 0o644)
        changed = true
    }

    public func remove(_ name: String, kind: Kind) throws {
        guard Self.isPlainName(name) else { throw Failure.badName(name) }
        let folder = kind == .photo ? Self.photoFolder : kind == .inbox ? Self.inboxFolder : Self.filesFolder
        if builder.contains(folder + "/" + name) { try builder.remove(folder + "/" + name); changed = true }
    }

    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= nameLimit && name != "." && name != ".." && !name.hasPrefix(".")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0 == "/" || $0 == ":" || $0 == "\\" }
    }

    private func ensureFolder(_ path: String) throws {
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            if !builder.contains(current) { try builder.addFolder(current, owner: Self.mobile, group: Self.mobile, mode: 0o755) }
        }
    }

    private func requireIOS5(for purpose: String) throws {
        let version = try PropertyListSerialization.propertyList(from: Data(builder.contents(of:
            "/System/Library/CoreServices/SystemVersion.plist")), format: nil) as? [String: Any]
        guard version?["ProductVersion"] as? String == "5.1.1", version?["ProductBuildVersion"] as? String == "9B206" else {
            throw HFSPlusError.unsupported("\(purpose) requires ios 5.1.1 9B206")
        }
    }

    /// ipad disks prepared before the activation patch still send Setup to Apple's activation server
    @discardableResult
    func skipIOS5Activation() throws -> Bool {
        try requireIOS5(for: "activation patch")
        guard try RootFilesystemRecipe.applyHactivation(to: builder, site: RootFilesystemRecipe.lockdowndIOS5Activation, build: "9B206") else { return false }
        changed = true
        return true
    }

    // the disk firmware selects the same package helpers as initial preparation
    @discardableResult
    func installCydia(stage: URL) throws -> Bool {
        let firmware: BrightonGuestServices.Firmware
        switch try buildVersion() {
        case "7C145": firmware = .ios3
        case "9B206": firmware = .ios5
        case "10B500": firmware = .ios6
        default: throw HFSPlusError.unsupported("cydia requires a supported ios build")
        }
        if builder.contains("/usr/libexec/brighton-cydia/bootstrap") { return false }
        if firmware == .ios5 { try RootFilesystemRecipe.makeRoomForCydiaIOS5(in: builder, capacity: originalSize) }
        try BrightonCydiaBootstrap.install(from: stage, into: builder, certificates: false, firmware: firmware)
        try BrightonSSHBootstrap.install(in: builder, firmware: firmware)
        try BrightonCtlBootstrap.install(in: builder, firmware: firmware)
        try BrightonDiskOptions.write(flags: (try BrightonDiskOptions.flags(in: builder)) | BrightonDiskOptions.cydia, timeZone: BrightonDiskOptions.timeZone(in: builder), in: builder)
        changed = true
        return true
    }

    func installIOS5Network(networkDaemon: [UInt8], wifiDriver: [UInt8]) throws -> Bool {
        try requireIOS5(for: "wifi driver")
        if builder.contains(BrightonDiskOptions.path) {
            let plist = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: BrightonDiskOptions.path)), format: nil) as? [String: Any]
            // old ipad disks always installed networking, only an explicit choice disables it
            if plist?["network"] as? Bool == false { return false }
        }
        try BrightonIOS5Network.validate(networkDaemon, library: false)
        try BrightonIOS5Network.validate(wifiDriver, library: true)
        if try BrightonIOS5Network.isInstalled(networkDaemon: networkDaemon, wifiDriver: wifiDriver, in: builder) { return false }
        try BrightonIOS5Network.install(networkDaemon: networkDaemon, wifiDriver: wifiDriver, in: builder)
        changed = true
        return true
    }


    /// writes every edit. Returns false when there was nothing to write
    @discardableResult
    public func commit() throws -> Bool {
        guard changed else { return false }
        let manager = FileManager.default
        // 7C145 cannot mount a journaled root after a disk edit
        if journaled { try builder.journal(size: 8 << 20) }
        let temporary = disk.deletingLastPathComponent().appendingPathComponent(".edit-" + UUID().uuidString + ".hfs")
        do {
            try builder.write(to: temporary, freeSpace: min(builder.volumeFreeBytes, 8 << 20), maximumVolumeBytes: originalSize)
            let verified = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: temporary)))
            guard verified.fileCount == builder.fileCount else { throw HFSPlusError.corrupt("disk edit verification") }
            let output = try FileHandle(forWritingTo: temporary)
            do { try output.synchronize() } catch { try output.close(); throw error }
            try output.close()
            #if !os(Windows)
            if let permissions = try manager.attributesOfItem(atPath: disk.path)[.posixPermissions] {
                try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
            }
            #endif
            try brightonReplaceHostFile(temporary, disk)
            changed = false
            return true
        } catch {
            if manager.fileExists(atPath: temporary.path) {
                do { try manager.removeItem(at: temporary) }
                catch let cleanup { throw HFSPlusError.unsupported("disk edit failed: \(error); cleanup failed: \(cleanup)") }
            }
            throw error
        }
    }
}
