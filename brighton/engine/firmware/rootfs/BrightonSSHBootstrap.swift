import Foundation

// dropbear is the ios sshd on port 22. the host reaches it through the
// forward in core/net, see ios-tools/dropbear
enum BrightonSSHBootstrap {
    static let dropbearPath = "/usr/sbin/dropbear"
    static let scpPath = "/usr/bin/scp"
    static let hostKeyFolder = "/private/etc/dropbear"
    static let hostKeyPath = hostKeyFolder + "/dropbear_ed25519_host_key"
    static let ecdsaHostKeyPath = hostKeyFolder + "/dropbear_ecdsa_host_key"
    static let jobPath = "/System/Library/LaunchDaemons/dev.brighton.dropbear.plist"
    static let port = 22

    private static let jobDictionary: [String: Any] = [
        "Label": "dev.brighton.dropbear", "RunAtLoad": true, "KeepAlive": true,
        // -R makes the host keys on the first connection. ed25519 and ecdsa are quick, a 2048 bit rsa
        // key would take minutes in the emulator. ecdsa is for clients that lack ed25519, such as
        // the terminal on android before 13
        "ProgramArguments": [dropbearPath, "-F", "-R", "-r", hostKeyPath, "-r", ecdsaHostKeyPath, "-p", String(port)],
        "StandardOutPath": "/var/log/brighton-dropbear.log",
        "StandardErrorPath": "/var/log/brighton-dropbear.log"]

    static func job() throws -> [UInt8] {
        Array(try PropertyListSerialization.data(fromPropertyList: jobDictionary, format: .binary, options: 0))
    }

    /// a binary plist does not serialize the same twice, so the job is compared as parsed
    private static func isJob(_ bytes: [UInt8]) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? NSDictionary else { return false }
        return plist == jobDictionary as NSDictionary
    }

    /// the programs of the ios the disk is for: the ios 5 dyld cannot start the ios 6 builds, see ios-tools/dropbear/build_ios5.sh
    private static func programs(firmware: BrightonGuestServices.Firmware) throws -> (dropbear: [UInt8], scp: [UInt8]) {
        switch firmware {
        case .ios3: return (Array(try BrightonSSHResourcesIOS3.dropbear()), Array(try BrightonSSHResourcesIOS3.scp()))
        case .ios5: return (Array(try BrightonSSHResourcesIOS5.dropbear()), Array(try BrightonSSHResourcesIOS5.scp()))
        case .ios6: return (Array(try BrightonSSHResources.dropbear()), Array(try BrightonSSHResources.scp()))
        }
    }

    static func install(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws {
        let bundled = try programs(firmware: firmware)
        try builder.installFile(dropbearPath, contents: bundled.dropbear, owner: 0, group: 0, mode: 0o755)
        try builder.installFile(scpPath, contents: bundled.scp, owner: 0, group: 0, mode: 0o755)
        try builder.addFolder(hostKeyFolder, owner: 0, group: 0, mode: 0o755)
        try builder.installFile(jobPath, contents: try job(), owner: 0, group: 0, mode: 0o644)
    }

    /// the installed files are the bundled ones, so a disk from an older build is replaced
    static func isInstalled(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws -> Bool {
        guard builder.contains(dropbearPath), builder.contains(scpPath), builder.isFolder(at: hostKeyFolder),
              builder.contains(jobPath) else { return false }
        let bundled = try programs(firmware: firmware)
        return try builder.contents(of: dropbearPath) == bundled.dropbear
            && builder.contents(of: scpPath) == bundled.scp
            && isJob(builder.contents(of: jobPath))
    }
}
