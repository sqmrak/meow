import Foundation

/// Cydia Substrate's install script asks launchd to inject its launcher into
/// every process. iOS 6 sandboxes many daemons and apps away from
/// /Library/MobileSubstrate, so those processes fail before main(). Migrate
/// that exact global directive to the two launch jobs that use the tweaks:
/// SpringBoard hosts the panel, mediaserverd supplies system media state.
enum BrightonSubstrateBootstrap {
    static let launchdConf = "/private/etc/launchd.conf"
    static let launcherLine = "bsexec .. /usr/bin/cynject 1 /Library/Frameworks/CydiaSubstrate.framework/Libraries/SubstrateLauncher.dylib"
    static let library = "/Library/MobileSubstrate/MobileSubstrate.dylib"
    static let framework = "/Library/Frameworks/CydiaSubstrate.framework/Libraries/SubstrateLauncher.dylib"
    static let jobs = [
        "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist",
        "/System/Library/LaunchDaemons/com.apple.mediaserverd.plist",
    ]

    static func remainingLaunchdConf(_ text: String) -> String? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let before = lines.count
        lines.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == launcherLine }
        guard lines.count != before else { return text }
        let remaining = lines.joined(separator: "\n")
        return remaining.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remaining
    }

    static func injection(_ value: String?) -> String {
        let parts = (value ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        return parts.contains(library) ? parts.joined(separator: ":") : (parts + [library]).joined(separator: ":")
    }

    private static func needsInjection(_ plist: [String: Any]) -> Bool {
        let environment = plist["EnvironmentVariables"] as? [String: Any]
        let value = environment?["DYLD_INSERT_LIBRARIES"] as? String
        return injection(value) != value
    }

    private static func plist(at path: String, in builder: RootFilesystemBuilder) -> [String: Any]? {
        guard builder.contains(path), !builder.isSymbolicLink(at: path),
              let bytes = try? builder.contents(of: path, maximumBytes: 128 << 10),
              let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any] else { return nil }
        return plist
    }

    static func migrateIfNeeded(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware) throws -> Bool {
        guard firmware == .ios6, builder.contains(framework), builder.contains(library) else { return false }
        var changed = false
        if builder.contains(launchdConf), !builder.isSymbolicLink(at: launchdConf) {
            let original = try String(decoding: builder.contents(of: launchdConf, maximumBytes: 64 << 10), as: UTF8.self)
            if let remaining = remainingLaunchdConf(original) {
                if remaining != original { try builder.replaceContents(of: launchdConf, with: Array(remaining.utf8)); changed = true }
            } else {
                try builder.remove(launchdConf); changed = true
            }
        }
        for path in jobs {
            guard let plist = plist(at: path, in: builder), needsInjection(plist) else { continue }
            try builder.editPropertyList(path) { dictionary in
                let existing = dictionary["EnvironmentVariables"] as? [String: Any] ?? [:]
                let environment = NSMutableDictionary()
                for (key, value) in existing { environment[key] = value }
                environment["DYLD_INSERT_LIBRARIES"] = injection(existing["DYLD_INSERT_LIBRARIES"] as? String)
                dictionary["EnvironmentVariables"] = environment
            }
            changed = true
        }
        return changed
    }

    static func migrated(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware) -> Bool {
        guard firmware == .ios6, builder.contains(framework), builder.contains(library) else { return true }
        if builder.contains(launchdConf), !builder.isSymbolicLink(at: launchdConf),
           let text = try? String(decoding: builder.contents(of: launchdConf, maximumBytes: 64 << 10), as: UTF8.self),
           remainingLaunchdConf(text) != text { return false }
        return jobs.allSatisfy { path in
            guard let plist = plist(at: path, in: builder) else { return false }
            return !needsInjection(plist)
        }
    }
}
