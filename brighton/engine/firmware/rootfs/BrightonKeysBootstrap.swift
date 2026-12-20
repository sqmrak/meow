import Foundation

// brighton_keys types the text the desktop app sends from the PC keyboard into the frontmost ios app; the host
// reaches its port through a forward in core/net, see ios-tools/brighton_keys
enum BrightonKeysBootstrap {
    static let path = "/usr/libexec/brighton_keys"
    static let jobPath = "/System/Library/LaunchDaemons/dev.brighton.keys.plist"
    static let port: UInt16 = 2324

    private static let jobDictionary: [String: Any] = [
        "Label": "dev.brighton.keys", "RunAtLoad": true, "KeepAlive": true,
        "ProgramArguments": [path],
        "StandardErrorPath": "/var/log/brighton-keys.log"]

    static func job() throws -> [UInt8] {
        Array(try PropertyListSerialization.data(fromPropertyList: jobDictionary, format: .binary, options: 0))
    }

    private static func isJob(_ bytes: [UInt8]) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? NSDictionary else { return false }
        return plist == jobDictionary as NSDictionary
    }

    static func install(in builder: RootFilesystemBuilder) throws {
        try builder.installFile(path, contents: Array(try BrightonKeysResources.keys()), owner: 0, group: 0, mode: 0o755)
        try builder.installFile(jobPath, contents: try job(), owner: 0, group: 0, mode: 0o644)
    }

    static func isInstalled(in builder: RootFilesystemBuilder) throws -> Bool {
        guard builder.contains(path), builder.contains(jobPath) else { return false }
        return try builder.contents(of: path) == Array(BrightonKeysResources.keys()) && isJob(builder.contents(of: jobPath))
    }
}
