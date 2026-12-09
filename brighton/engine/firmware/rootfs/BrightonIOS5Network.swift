import Foundation

enum BrightonIOS5Network {
    static let daemonPath = "/usr/libexec/brighton_netd"
    static let driverPath = "/usr/lib/libbrighton_wifi.dylib"
    static let jobPath = "/System/Library/LaunchDaemons/dev.brighton.netd.plist"
    static let job: [String: Any] = ["Label": "dev.brighton.netd", "ProgramArguments": [daemonPath],
        "RunAtLoad": true, "KeepAlive": true, "StandardErrorPath": "/var/log/brighton-netd.log"]

    static func validate(_ bytes: [UInt8], library: Bool) throws {
        guard (128...1048576).contains(bytes.count) else { throw HFSPlusError.corrupt("ios 5 network tool size") }
        func word(_ offset: Int) -> UInt32 { BrightonWiFiBridge.word(bytes, offset) }
        guard word(0) == 0xFEED_FACE, word(4) == 12, word(8) & 0x00FF_FFFF == 9,
              word(12) == (library ? 6 : 2), word(16) <= 128, word(20) <= UInt32(bytes.count - 28) else {
            throw HFSPlusError.corrupt("ios 5 network tool architecture")
        }
        let end = 28 + Int(word(20))
        var offset = 28, entry = library, deployment = false, signed = false
        for _ in 0..<Int(word(16)) {
            guard offset <= end - 8 else { throw HFSPlusError.corrupt("ios 5 network load command") }
            let command = word(offset), size = Int(word(offset + 4))
            guard size >= 8, size % 4 == 0, size <= end - offset else { throw HFSPlusError.corrupt("ios 5 network load command size") }
            if command == 0x8000_0028 { throw HFSPlusError.unsupported("ios 5 dyld cannot read LC_MAIN") }
            if command == 5 { entry = true }
            if command == 0x25 {
                guard size >= 16, word(offset + 8) >= 0x0005_0000, word(offset + 8) <= 0x0005_0100 else {
                    throw HFSPlusError.unsupported("network tool requires a newer ios")
                }
                deployment = true
            }
            if command == 0x1D {
                guard size >= 16, word(offset + 8) <= UInt32(bytes.count),
                      word(offset + 12) <= UInt32(bytes.count) - word(offset + 8), word(offset + 12) >= 12 else {
                    throw HFSPlusError.corrupt("ios 5 network signature bounds")
                }
                signed = true
            }
            offset += size
        }
        guard offset == end, entry, deployment, signed else { throw HFSPlusError.corrupt("ios 5 network tool metadata") }
    }
    static func install(networkDaemon: [UInt8], wifiDriver: [UInt8], in builder: RootFilesystemBuilder) throws {
        try validate(networkDaemon, library: false)
        try validate(wifiDriver, library: true)
        try builder.installFile(daemonPath, contents: networkDaemon, owner: 0, group: 0, mode: 0o755)
        try builder.installFile(driverPath, contents: wifiDriver, owner: 0, group: 0, mode: 0o755)
        let plist = try PropertyListSerialization.data(fromPropertyList: job, format: .binary, options: 0)
        try builder.installFile(jobPath, contents: Array(plist), owner: 0, group: 0, mode: 0o644)
    }
    static func isInstalled(networkDaemon: [UInt8], wifiDriver: [UInt8], in builder: RootFilesystemBuilder) throws -> Bool {
        guard builder.contains(daemonPath), builder.contains(driverPath), builder.contains(jobPath),
              try builder.contents(of: daemonPath) == networkDaemon, (try builder.contents(of: driverPath)) == wifiDriver else { return false }
        let plist = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: jobPath)), format: nil) as? NSDictionary
        return plist == job as NSDictionary
    }
}
