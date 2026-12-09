import Foundation

// ios 5 uicache updates this map, deleting it leaves installed bundles invisible to SpringBoard
enum BrightonApplicationRegistration {
    static let path = "/private/var/mobile/Library/Caches/com.apple.mobile.installation.plist"

    @discardableResult
    static func update(in builder: RootFilesystemBuilder) throws -> Bool {
        var cache: [String: Any] = [:]
        if builder.contains(path) {
            guard let saved = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: path, maximumBytes: 16 << 20)), format: nil) as? [String: Any] else {
                throw HFSPlusError.corrupt("mobile installation cache")
            }
            cache = saved
        }
        let previous = cache as NSDictionary
        guard cache["System"] == nil || cache["System"] is [String: Any],
              cache["User"] == nil || cache["User"] is [String: Any] else { throw HFSPlusError.corrupt("mobile installation cache sections") }
        var system = (cache["System"] as? [String: Any]) ?? [:]
        var installed = Set<String>()
        let applications = try builder.children(of: "/Applications")
        guard applications.count <= 4096 else { throw HFSPlusError.unsupported("too many application bundles") }
        for record in applications where record.name.hasSuffix(".app") {
            let bundle = "/Applications/" + record.name
            let infoPath = bundle + "/Info.plist"
            guard builder.contains(infoPath) else { continue }
            guard let info = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: infoPath, maximumBytes: 4 << 20)), format: nil) as? [String: Any],
                  let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty, identifier.utf8.count <= 255 else {
                throw HFSPlusError.corrupt("application Info.plist: " + bundle)
            }
            guard installed.insert(identifier).inserted else { throw HFSPlusError.corrupt("duplicate application identifier: " + identifier) }
            var entry = (system[identifier] as? [String: Any]) ?? [:]
            for (key, value) in info { entry[key] = value }
            entry["Path"] = bundle
            entry["ApplicationType"] = "System"
            system[identifier] = entry
        }
        for (identifier, value) in system {
            guard let entry = value as? [String: Any], let bundle = entry["Path"] as? String,
                  bundle.hasPrefix("/Applications/"), bundle.dropFirst(14).split(separator: "/").count == 1 else { continue }
            if !installed.contains(identifier) { system[identifier] = nil }
        }
        cache["System"] = system
        if cache["User"] == nil { cache["User"] = [String: Any]() }
        if cache["Metadata"] == nil {
            cache["Metadata"] = try PropertyListSerialization.propertyList(from: Data(builder.contents(of:
                "/System/Library/CoreServices/SystemVersion.plist")), format: nil)
        }
        if previous == cache as NSDictionary { return false }
        let data = try PropertyListSerialization.data(fromPropertyList: cache, format: .binary, options: 0)
        try builder.addFolder("/private/var/mobile/Library/Caches", owner: 501, group: 501, mode: 0o755)
        try builder.installFile(path, contents: Array(data), owner: 501, group: 501, mode: 0o644)
        return true
    }
}
