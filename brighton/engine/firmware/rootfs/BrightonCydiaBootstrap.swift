import Foundation

// the host seeds dpkg's runtime, the ios runs the original maintainer programs
// through dpkg before Cydia becomes ready
enum BrightonCydiaBootstrap {
    static let aptConfigurationPath = "/private/etc/apt/apt.conf.d/99brighton"
    static let aptConfiguration = Array("""
    // the small ios disk cannot hold APT's two preallocated binary caches
    Dir::Cache::pkgcache "";
    Dir::Cache::srcpkgcache "";
    // a source that stops answering fails after 30 s instead of holding the refresh, see ios-tools/aptwrap
    Dir::Bin::methods "/usr/libexec/brighton-apt/methods";
    // closed default repositories must not hold the entire refresh indefinitely
    Acquire::http::Timeout "20";
    Acquire::https::Timeout "20";
    Acquire::Retries "0";

    """.utf8)
    static let aptCachePaths = [
        "/private/var/cache/apt/pkgcache.bin", "/private/var/cache/apt/srcpkgcache.bin",
        "/private/var/mobile/Library/Caches/com.saurik.Cydia/pkgcache.bin",
        "/private/var/mobile/Library/Caches/com.saurik.Cydia/srcpkgcache.bin"
    ]

    static let cydiaPreferencesPath = "/private/var/mobile/Library/Preferences/com.saurik.Cydia.plist"
    // repo666.ultrasn0w.com answers 410 with a gzip body, and apt 0.7's http method then waits
    // forever on it, so the refresh of every other source never finishes
    static let deadSourceKeys = ["deb:http://repo666.ultrasn0w.com/:./"]

    private static func cydiaSource(_ uri: String, distribution: String) -> (String, [String: Any]) {
        ("deb:\(uri):\(distribution)", ["Type": "deb", "URI": uri, "Distribution": distribution, "Sections": ["main"]])
    }

    // the sources Cydia starts with, minus the dead ones, in the form Cydia itself stores them
    static func defaultSources() -> [String: Any] {
        Dictionary(uniqueKeysWithValues: [
            cydiaSource("http://apt.thebigboss.org/repofiles/cydia/", distribution: "stable"),
            cydiaSource("http://modmyi.saurik.com/", distribution: "stable"),
            cydiaSource("http://zodttd.saurik.com/repo/cydia/", distribution: "stable")])
    }

    private enum Preferences {
        case absent, unreadable
        case plist([String: Any])
    }

    private static func cydiaPreferences(in builder: RootFilesystemBuilder) throws -> Preferences {
        guard builder.contains(cydiaPreferencesPath) else { return .absent }
        let data = Data(try builder.contents(of: cydiaPreferencesPath))
        // a file that is not a plist is the user's data to keep, repair leaves it alone
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return .unreadable }
        return .plist(plist)
    }

    static func sourcesNeedRepair(in builder: RootFilesystemBuilder) throws -> Bool {
        switch try cydiaPreferences(in: builder) {
        case .absent: return true
        case .unreadable: return false
        case .plist(let plist):
            guard let sources = plist["CydiaSources"] as? [String: Any] else { return false }
            return deadSourceKeys.contains { sources[$0] != nil }
        }
    }

    // a disk that never ran Cydia gets the live defaults, one that did keeps every source of the user's
    // except the dead ones
    static func repairSources(in builder: RootFilesystemBuilder) throws {
        var plist: [String: Any]
        switch try cydiaPreferences(in: builder) {
        case .absent: plist = ["CydiaVersion": 1, "CydiaSources": defaultSources()]
        case .unreadable: return
        case .plist(let existing): plist = existing
        }
        if var sources = plist["CydiaSources"] as? [String: Any] {
            for key in deadSourceKeys { sources[key] = nil }
            plist["CydiaSources"] = sources
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try builder.installFile(cydiaPreferencesPath, contents: Array(data), owner: 501, group: 501, mode: 0o600)
    }

    private struct Entry: Decodable {
        let path: String
        let kind: String
        let source: String?
        let size: UInt64?
        let target: String?
        let mode: UInt16
        let owner: UInt32
        let group: UInt32
    }

    // root and /var share one RAM disk, relocating directories cannot free another partition
    static func preventStashing(in builder: RootFilesystemBuilder) throws {
        try builder.installFile("/.cydia_no_stash", contents: [], owner: 0, group: 0, mode: 0o644)
    }

    // pam's preinst calls move.sh even when Cydia stashing is disabled, its setnsfpn needs ios 4
    @discardableResult
    static func preventIOS3PackageStashing(in builder: RootFilesystemBuilder) throws -> Bool {
        let path = "/usr/libexec/cydia/move.sh"
        let original = "/usr/libexec/cydia/move.brighton-original.sh"
        let registry = "/private/var/lib/dpkg/diversions"
        let wrapper = Array("""
        #!/bin/bash
        set -euo pipefail
        if [[ -f /.cydia_no_stash ]]; then
            echo 'brighton: stashing disabled on the unified iOS 3 root' >&2
            exit 0
        fi
        exec /usr/libexec/cydia/move.brighton-original.sh "$@"

        """.utf8)
        let saved = builder.contains(registry) ? try builder.contents(of: registry, maximumBytes: 1 << 20) : []
        guard let text = String(bytes: saved, encoding: .utf8), !text.contains("\0") else {
            throw HFSPlusError.corrupt("dpkg diversions")
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard text.isEmpty || (text.hasSuffix("\n") && (lines.count - 1) % 3 == 0) else {
            throw HFSPlusError.corrupt("dpkg diversions")
        }
        var found = false
        for index in stride(from: 0, to: max(0, lines.count - 1), by: 3) where lines[index] == Substring(path) {
            guard lines[index + 1] == Substring(original), lines[index + 2] == ":" else {
                throw HFSPlusError.unsupported("Cydia move.sh already has another diversion")
            }
            found = true
        }
        if !found {
            if builder.contains(path) {
                let contents = try builder.contents(of: path, maximumBytes: 64 << 10)
                try builder.installFile(original, contents: contents, owner: 0, group: 0, mode: 0o755)
            }
            try builder.installFile(registry, contents: saved + Array((path + "\n" + original + "\n:\n").utf8),
                                    owner: 0, group: 0, mode: 0o644)
        }
        let changed = try !found || !builder.contains(path) || builder.contents(of: path) != wrapper
        if !builder.contains("/usr/libexec/cydia") { try builder.addFolder("/usr/libexec/cydia", owner: 0, group: 0, mode: 0o755) }
        try builder.installFile(path, contents: wrapper, owner: 0, group: 0, mode: 0o755)
        return changed
    }

    static func trustHelper(firmware: BrightonGuestServices.Firmware) throws -> Data {
        switch firmware {
        case .ios3: return try BrightonTrustResourcesIOS3.helper()
        case .ios5: return try BrightonTrustResourcesIOS5.helper()
        case .ios6: return try BrightonTrustResources.helper()
        }
    }

    static func installTrust(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws {
        try builder.installFile("/usr/libexec/brighton_trust", contents: Array(trustHelper(firmware: firmware)),
                                owner: 0, group: 0, mode: 0o755)
        let job: [String: Any] = ["Label": "dev.brighton.trust", "RunAtLoad": true,
                                "ProgramArguments": ["/usr/libexec/brighton_trust"],
                                "StandardOutPath": "/var/log/brighton-trust.log",
                                "StandardErrorPath": "/var/log/brighton-trust.log"]
        let data = try PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.trust.plist",
                                contents: Array(data), owner: 0, group: 0, mode: 0o644)
    }

    static func configureAPT(in builder: RootFilesystemBuilder) throws {
        let path = try builder.resolvedPath(aptConfigurationPath, resolvingFinalComponent: false)
        let parent = (path as NSString).deletingLastPathComponent
        // a fresh iOS 6 root has no /private/etc/apt, the apt7 package that owns it is installed by the ios later
        var missing: [String] = []
        var folder = parent
        while folder != "/", !builder.isFolder(at: folder) {
            missing.append(folder)
            folder = (folder as NSString).deletingLastPathComponent
        }
        for name in missing.reversed() { try builder.addFolder(name, owner: 0, group: 0, mode: 0o755) }
        try builder.installFile(path, contents: aptConfiguration, owner: 0, group: 0, mode: 0o644)
        for cache in aptCachePaths {
            let resolved = try builder.resolvedPath(cache, resolvingFinalComponent: false)
            if builder.contains(resolved) {
                guard !builder.isFolder(at: resolved) else { throw HFSPlusError.corrupt("APT cache is a directory: \(cache)") }
                try builder.remove(resolved)
            }
        }
    }

    // on 9B206 gssc waits for the graphics service during the first boot, blocking firmware.sh
    @discardableResult
    static func installIOS5CapabilitySnapshot(in builder: RootFilesystemBuilder) throws -> Bool {
        let bootstrap = "/usr/libexec/brighton-cydia/bootstrap"
        let directory = "/usr/libexec/brighton-cydia/ios5"
        let wrapper = directory + "/gssc"
        let ready = "/private/var/lib/brighton/cydia-ready"
        guard builder.contains(bootstrap), !builder.contains(ready) else { return false }
        let stockPath = "export PATH=/usr/bin:/bin:/usr/sbin:/sbin"
        let stagedPath = "export PATH=" + directory + ":/usr/bin:/bin:/usr/sbin:/sbin"
        let script = String(decoding: try builder.contents(of: bootstrap), as: UTF8.self)
        let lines = script.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.contains(Substring(stockPath)) || lines.contains(Substring(stagedPath)) else { return false }
        let profile = "/System/Library/CoreServices/SpringBoard.app/K48AP.plist"
        let data = Data(try builder.contents(of: profile))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let capabilities = plist?["capabilities"] as? [String: Any], !capabilities.isEmpty else {
            throw HFSPlusError.corrupt("9B206 SpringBoard capabilities")
        }
        let entries = capabilities.keys.sorted().compactMap { key -> String? in
            guard key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                       (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  let value = capabilities[key] as? NSNumber, value.doubleValue.isFinite else { return nil }
            let number = value.stringValue
            guard number.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
            return "    \(key) = \(number);"
        }
        let program = Array(("#!/bin/bash\n/bin/cat <<'BRIGHTON_GSSC'\n{\n" +
            entries.joined(separator: "\n") + "\n}\nBRIGHTON_GSSC\n").utf8)
        var changed = false
        if try !builder.contains(wrapper) || builder.contents(of: wrapper) != program {
            if !builder.contains(directory) { try builder.addFolder(directory, owner: 0, group: 0, mode: 0o755) }
            try builder.installFile(wrapper, contents: program, owner: 0, group: 0, mode: 0o755)
            changed = true
        }
        if lines.contains(Substring(stockPath)) {
            let replaced = lines.map { $0 == Substring(stockPath) ? stagedPath : String($0) }
            try builder.replaceContents(of: bootstrap, with: Array(replaced.joined(separator: "\n").utf8))
            changed = true
        }
        return changed
    }

    // repair stopped persistent ios without replacing their preferences or installed packages
    static func repairIfNeeded(rootFilesystem: URL, device: BrightonDevice = .iPodTouch4) throws -> Bool {
        let manager = FileManager.default
        let values = try brightonHostFileInfo(rootFilesystem)
        let originalSize = values.size
        guard values.isRegularFile, !values.isSymbolicLink, originalSize > 0 else {
            throw HFSPlusError.unsupported("Cydia repair requires a regular ios disk")
        }
        // the session API also accepts raw block images, only HFS+ has an iOS file tree
        if originalSize < 1026 { return false }
        let input = try FileHandle(forReadingFrom: rootFilesystem)
        let signature: Data?
        do { try input.seek(toOffset: 1024); signature = try input.read(upToCount: 2) }
        catch { try input.close(); throw error }
        try input.close()
        guard signature == Data([0x48, 0x2B]) || signature == Data([0x48, 0x58]) else { return false }
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: rootFilesystem))
        let builder = try RootFilesystemBuilder(volume: volume)
        let flags = try BrightonDiskOptions.flags(in: builder) & device.services.supportedOptions
        let servicesChanged = try device.services.firmware == .ios3 && RootFilesystemRecipe.installIOS3Services(in: builder,
            networkDaemon: flags & BrightonDiskOptions.network == 0 ? nil : Array(BrightonIOS3Resources.netd()))
        let ios5 = device.services.ios5
        let capabilitiesChanged = try ios5 && installIOS5CapabilitySnapshot(in: builder)
        let activationChanged = try device.services.firmware == .ios3 && RootFilesystemRecipe.applyHactivation(
            to: builder, site: RootFilesystemRecipe.lockdowndIOS3Activation, build: "7C145")
        let wantsTrust = flags & BrightonDiskOptions.certificates != 0
        // imported disks of another build keep their SpringBoard untouched
        let springBoardPath = RootFilesystemRecipe.springBoardPath
        let nameChanged: Bool
        if device.services.firmware == .ios3 {
            nameChanged = try builder.contains(springBoardPath) && RootFilesystemRecipe.applyIOS3StatusBarName(to: builder)
        } else if builder.contains(springBoardPath),
                  try RootFilesystemRecipe.statusBarName(in: builder.contents(of: springBoardPath)) != nil {
            nameChanged = try RootFilesystemRecipe.applyStatusBarName(to: builder)
        } else {
            nameChanged = false
        }
        // imported disks without brighton_netd have no link for the forward to reach
        let wantsSSH = (ios5 || flags & BrightonDiskOptions.network != 0) && builder.contains("/usr/libexec/brighton_netd")
        let application = try builder.resolvedPath("/Applications/Cydia.app/Cydia")
        let cydia = builder.contains(application)
        let stashingChanged = try cydia && device.services.firmware == .ios3 && preventIOS3PackageStashing(in: builder)
        let aptPath = try builder.resolvedPath(aptConfigurationPath, resolvingFinalComponent: false)
        let apt = try !cydia || (builder.contains(aptPath) && builder.contents(of: aptPath) == aptConfiguration)
        let sources = try !cydia || !sourcesNeedRepair(in: builder)
        let methods = try !cydia || BrightonAptMethods.isInstalled(in: builder, firmware: device.services.firmware)
        let trustPath = "/usr/libexec/brighton_trust"
        let trust = try !wantsTrust || (builder.contains(trustPath) && builder.contains("/System/Library/LaunchDaemons/dev.brighton.trust.plist")
            && (try builder.contents(of: trustPath)) == Array(try trustHelper(firmware: device.services.firmware)))
        let ssh = try !wantsSSH || BrightonSSHBootstrap.isInstalled(in: builder, firmware: device.services.firmware)
        // the PC keyboard reaches ios 6 through brighton_keys
        let keys = try !wantsSSH || device.services.firmware != .ios6 || BrightonKeysBootstrap.isInstalled(in: builder)
        // the control program registers bundles locally during bootstrap and over ssh after boot
        let wantsCtl = cydia || builder.contains("/usr/libexec/brighton-cydia/bootstrap")
        let ctl = try !wantsCtl || BrightonCtlBootstrap.isInstalled(in: builder, firmware: device.services.firmware)
        // only known render-server jobs are migrated to the matching host GL driver
        let graphics = try RootFilesystemRecipe.hardwareGraphics(in: builder)
        let registration = try (device.services.firmware == .ios6) || !BrightonApplicationRegistration.update(in: builder)
        if (!cydia || builder.contains("/.cydia_no_stash")) && trust && !nameChanged && apt && ssh && ctl && sources && methods && graphics && registration && keys && !activationChanged && !servicesChanged && !stashingChanged && !capabilitiesChanged { return false }
        if cydia {
            try preventStashing(in: builder)
            if !apt { try configureAPT(in: builder) }
            if !sources { try repairSources(in: builder) }
            if !methods { try BrightonAptMethods.install(in: builder, firmware: device.services.firmware) }
        }
        if !trust { try installTrust(in: builder, firmware: device.services.firmware) }
        if !ssh { try BrightonSSHBootstrap.install(in: builder, firmware: device.services.firmware) }
        if !keys { try BrightonKeysBootstrap.install(in: builder) }
        if !ctl { try BrightonCtlBootstrap.install(in: builder, firmware: device.services.firmware) }
        if !graphics { try RootFilesystemRecipe.setHardwareGraphics(in: builder) }
        if volume.header.attributes & HFSPlusVolumeHeader.journaledAttribute != 0 { try builder.journal(size: 8 << 20) }
        let temporary = rootFilesystem.deletingLastPathComponent().appendingPathComponent(".cydia-repair-" + UUID().uuidString + ".hfs")
        do {
            try builder.write(to: temporary, freeSpace: min(builder.volumeFreeBytes, 8 << 20),
                              maximumVolumeBytes: UInt64(originalSize))
            let verified = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: temporary)))
            let namePath = device.services.firmware == .ios3 ? BrightonDiskEditor.springBoardPreferences : springBoardPath
            guard (!cydia || (verified.contains("/.cydia_no_stash") && verified.contains(application))),
                  (try !cydia || verified.contents(of: aptPath) == aptConfiguration),
                  (!wantsTrust || verified.contains("/usr/libexec/brighton_trust")),
                  (try !wantsSSH || BrightonSSHBootstrap.isInstalled(in: verified, firmware: device.services.firmware)),
                  (try !wantsCtl || BrightonCtlBootstrap.isInstalled(in: verified, firmware: device.services.firmware)),
                  (try RootFilesystemRecipe.hardwareGraphics(in: verified)),
                  (try !cydia || !sourcesNeedRepair(in: verified)),
                  (try !cydia || BrightonAptMethods.isInstalled(in: verified, firmware: device.services.firmware)),
                  (try !nameChanged || verified.contents(of: namePath) == builder.contents(of: namePath)),
                  verified.fileCount == builder.fileCount else { throw HFSPlusError.corrupt("Cydia repair verification") }
            let output = try FileHandle(forWritingTo: temporary)
            do { try output.synchronize() }
            catch { try output.close(); throw error }
            try output.close()
            try brightonReplaceHostFile(temporary, rootFilesystem)
            return true
        } catch {
            if manager.fileExists(atPath: temporary.path) {
                do { try manager.removeItem(at: temporary) }
                catch let cleanup { throw HFSPlusError.unsupported("Cydia repair failed: \(error); cleanup failed: \(cleanup)") }
            }
            throw error
        }
    }

    static func install(from stage: URL, into builder: RootFilesystemBuilder, certificates: Bool = true,
                        firmware: BrightonGuestServices.Firmware = .ios6) throws {
        try preventStashing(in: builder)
        if certificates { try installTrust(in: builder, firmware: firmware) }
        let manifest = try Data(contentsOf: stage.appendingPathComponent("manifest.json"))
        guard manifest.count <= 8 << 20 else { throw HFSPlusError.corrupt("Cydia manifest size") }
        let entries = try JSONDecoder().decode([Entry].self, from: manifest)
        guard entries.count <= 20_000 else { throw HFSPlusError.corrupt("Cydia entry count") }
        func directory(_ path: String) throws {
            if path == "/" { return }
            let canonical = try builder.resolvedPath(path)
            if builder.isFolder(at: canonical) { return }
            try directory((canonical as NSString).deletingLastPathComponent)
            try builder.addFolder(canonical, owner: 0, group: 0, mode: 0o755)
        }
        for entry in entries {
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard entry.path.hasPrefix("/"), entry.path.utf8.count <= 1024,
                  !entry.path.contains("\0"), !components.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw HFSPlusError.corrupt("Cydia payload path")
            }
            let path = try builder.resolvedPath(entry.path, resolvingFinalComponent: false)
            try directory((path as NSString).deletingLastPathComponent)
            switch entry.kind {
            case "directory":
                let folder = try builder.resolvedPath(path)
                try builder.addFolder(folder, owner: entry.owner, group: entry.group, mode: entry.mode)
            case "file":
                guard let source = entry.source, source.hasPrefix("blob-"),
                      source.dropFirst(5).allSatisfy({ $0.isNumber }), let size = entry.size, size <= 32 << 20 else {
                    throw HFSPlusError.corrupt("Cydia staged file")
                }
                let url = stage.appendingPathComponent(source)
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      values.fileSize == Int(size) else { throw HFSPlusError.corrupt("Cydia file size") }
                try builder.installFile(path, from: url, length: size, owner: entry.owner, group: entry.group, mode: entry.mode)
            case "symlink":
                guard let target = entry.target, !target.isEmpty, !target.contains("\0") else {
                    throw HFSPlusError.corrupt("Cydia symlink")
                }
                try builder.installSymbolicLink(path, target: target, owner: entry.owner, group: entry.group)
                _ = try builder.resolvedPath(path)
            default: throw HFSPlusError.corrupt("Cydia entry kind")
            }
        }
        if firmware == .ios3 { try preventIOS3PackageStashing(in: builder) }
        if firmware == .ios5 { try installIOS5CapabilitySnapshot(in: builder) }
        for path in ["/var/lib/dpkg/updates", "/var/lib/dpkg/triggers", "/var/lib/cydia", "/var/log"] {
            try directory(path)
        }
        try configureAPT(in: builder)
        try repairSources(in: builder)
        try BrightonAptMethods.install(in: builder, firmware: firmware)
        let job: [String: Any] = ["Label": "dev.brighton.cydia-bootstrap", "RunAtLoad": true,
                                "ProgramArguments": ["/bin/bash", "/usr/libexec/brighton-cydia/bootstrap"],
                                "StandardOutPath": "/var/log/brighton-cydia-launch.log",
                                "StandardErrorPath": "/var/log/brighton-cydia-launch.log"]
        let data = try PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)
        try builder.installFile("/System/Library/LaunchDaemons/dev.brighton.cydia-bootstrap.plist",
                                contents: Array(data), owner: 0, group: 0, mode: 0o644)
    }
}
