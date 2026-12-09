import Foundation

/// an application bundle in the ios /Applications that the user can manage
public struct BrightonApp: Equatable {
    public let folder: String
    public let name: String
    public let bundleIdentifier: String
    public let version: String
    /// png bytes as the bundle ships them, ios compresses them in a form android cannot decode
    public let icon: [UInt8]?
    /// the app is part of the system image or of the package manager
    public let isProtected: Bool
}

enum BrightonApps {
    static let root = "/Applications"
    private static let protectedIdentifiers: Set<String> = ["com.saurik.Cydia"]
    private static let iconLimit = 512 << 10
    private static let infoLimit = 4 << 20

    /// every bundle outside Apple's own, sorted by name
    static func list(in builder: RootFilesystemBuilder, icons: Bool = true) throws -> [BrightonApp] {
        let applications = try builder.resolvedPath(root)
        guard builder.isFolder(at: applications) else { return [] }
        var apps: [BrightonApp] = []
        for child in try builder.children(of: applications) where child.name.hasSuffix(".app") {
            let bundle = applications + "/" + child.name
            guard builder.isFolder(at: bundle), let info = try info(of: bundle, in: builder),
                  let identifier = info["CFBundleIdentifier"] as? String, !identifier.hasPrefix("com.apple.") else { continue }
            let folder = String(child.name.dropLast(4))
            let name = (info["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (info["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? folder
            apps.append(BrightonApp(folder: folder, name: name, bundleIdentifier: identifier,
                                    version: (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String) ?? "",
                                    icon: icons ? try icon(of: bundle, info: info, in: builder) : nil,
                                    isProtected: protectedIdentifiers.contains(identifier)))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func info(of bundle: String, in builder: RootFilesystemBuilder) throws -> [String: Any]? {
        let path = bundle + "/Info.plist"
        guard builder.contains(path) else { return nil }
        let bytes = try builder.contents(of: path)
        guard bytes.count <= infoLimit else { return nil }
        return try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any]
    }

    /// the icon file that fits a list row best: the largest one up to 256 pixels, else the smallest
    private static func icon(of bundle: String, info: [String: Any], in builder: RootFilesystemBuilder) throws -> [UInt8]? {
        var names: [String] = []
        if let files = info["CFBundleIconFiles"] as? [String] { names += files }
        if let icons = info["CFBundleIcons"] as? [String: Any], let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] { names += files }
        if let file = info["CFBundleIconFile"] as? String { names.append(file) }
        names += ["Icon.png", "Icon@2x.png"]
        var best: (width: Int, bytes: [UInt8])?
        var seen = Set<String>()
        for name in names where name.utf8.count < 128 && !name.contains("/") {
            let base = name.hasSuffix(".png") ? String(name.dropLast(4)) : name
            for candidate in [base + ".png", base + "@2x.png"] where seen.insert(candidate).inserted {
                let path = bundle + "/" + candidate
                guard builder.contains(path), let bytes = try? builder.contents(of: path), bytes.count <= iconLimit,
                      let width = pngWidth(bytes) else { continue }
                let better: Bool
                if let current = best {
                    better = (width <= 256 && current.width > 256) || (width <= 256 && width > current.width) || (current.width > 256 && width < current.width)
                } else { better = true }
                if better { best = (width, bytes) }
            }
        }
        return best?.bytes
    }

    /// Width from the IHDR chunk, which follows the CgBI chunk in ios own png files
    static func pngWidth(_ bytes: [UInt8]) -> Int? {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count > 33, Array(bytes[0..<8]) == signature else { return nil }
        var offset = 8
        for _ in 0..<2 {
            guard offset + 12 <= bytes.count else { return nil }
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            if Array(bytes[offset + 4..<offset + 8]) == Array("IHDR".utf8) {
                guard length == 13, offset + 16 <= bytes.count else { return nil }
                let width = Int(bytes[offset + 8]) << 24 | Int(bytes[offset + 9]) << 16 | Int(bytes[offset + 10]) << 8 | Int(bytes[offset + 11])
                return width > 0 && width <= 4096 ? width : nil
            }
            guard length < 64 else { return nil }
            offset += 12 + length
        }
        return nil
    }
}
