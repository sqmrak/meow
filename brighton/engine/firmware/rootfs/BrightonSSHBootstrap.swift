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
    private static let openSSHJob = "/Library/LaunchDaemons/com.openssh.sshd.plist"
    private static let openSSHFiles = "/private/var/lib/dpkg/info/openssh.list"

    private static func jobDictionary(separate: Bool) -> [String: Any] { [
        "Label": "dev.brighton.dropbear", "RunAtLoad": true, "KeepAlive": true,
        // -R makes the host keys on the first connection. ed25519 and ecdsa are quick, a 2048 bit rsa
        // key would take minutes in the emulator. ecdsa is for clients that lack ed25519, such as
        // the terminal on android before 13
        "ProgramArguments": [dropbearPath, "-F", "-R", "-r", hostKeyPath, "-r", ecdsaHostKeyPath, "-p",
                             separate ? "10.0.2.15:\(port)" : String(port)],
        "StandardOutPath": "/var/log/brighton-dropbear.log",
        "StandardErrorPath": "/var/log/brighton-dropbear.log"] }

    static func job(separate: Bool = false) throws -> [UInt8] {
        Array(try PropertyListSerialization.data(fromPropertyList: jobDictionary(separate: separate), format: .binary, options: 0))
    }

    /// Cydia's stock OpenSSH job and Dropbear would compete for *:22. The
    /// desktop forward goes to the address assigned by brighton_netd; iOS
    /// clients expect to control their own sshd on localhost. Leave custom
    /// listeners and unrelated launch jobs alone.
    static func openSSHListener(_ plist: [String: Any]) -> String? {
        guard plist["Label"] as? String == "com.openssh.sshd",
              plist["Program"] as? String == "/usr/libexec/sshd-keygen-wrapper",
              plist["ProgramArguments"] as? [String] == ["/usr/sbin/sshd", "-i"],
              let sockets = plist["Sockets"] as? [String: [String: String]], sockets.count == 1,
              let listener = sockets["Listeners"], listener["SockServiceName"] == "ssh" else { return nil }
        if listener.count == 1 { return "*" }
        return listener.count == 2 && listener["SockNodeName"] == "127.0.0.1" ? "127.0.0.1" : nil
    }

    private static func openSSH(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware) -> (scp: Bool, listener: String?) {
        guard firmware == .ios6, builder.contains("/usr/sbin/sshd"),
              let files = try? builder.contents(of: openSSHFiles, maximumBytes: 64 << 10) else { return (false, nil) }
        let paths = String(decoding: files, as: UTF8.self).split(separator: "\n")
        let scp = builder.contains(scpPath) && paths.contains(Substring(scpPath))
        guard paths.contains(Substring(openSSHJob)), !builder.isSymbolicLink(at: openSSHJob),
              let bytes = try? builder.contents(of: openSSHJob, maximumBytes: 64 << 10),
              let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any] else { return (scp, nil) }
        return (scp, openSSHListener(plist))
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
        let ssh = openSSH(in: builder, firmware: firmware)
        if ssh.listener == "*" {
            try builder.editPropertyList(openSSHJob) {
                $0["Sockets"] = ["Listeners": ["SockServiceName": "ssh", "SockNodeName": "127.0.0.1"]]
            }
        }
        try builder.installFile(dropbearPath, contents: bundled.dropbear, owner: 0, group: 0, mode: 0o755)
        if !ssh.scp { try builder.installFile(scpPath, contents: bundled.scp, owner: 0, group: 0, mode: 0o755) }
        try builder.addFolder(hostKeyFolder, owner: 0, group: 0, mode: 0o755)
        try builder.installFile(jobPath, contents: try job(separate: ssh.listener != nil), owner: 0, group: 0, mode: 0o644)
    }

    /// the installed files are the bundled ones, so a disk from an older build is replaced
    static func isInstalled(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws -> Bool {
        guard builder.contains(dropbearPath), builder.contains(scpPath), builder.isFolder(at: hostKeyFolder),
              builder.contains(jobPath) else { return false }
        let ssh = openSSH(in: builder, firmware: firmware)
        guard ssh.listener != "*",
              let job = try? PropertyListSerialization.propertyList(from: Data(builder.contents(of: jobPath)), format: nil) as? NSDictionary,
              job == jobDictionary(separate: ssh.listener != nil) as NSDictionary else { return false }
        let bundled = try programs(firmware: firmware)
        return try builder.contents(of: dropbearPath) == bundled.dropbear
            && (ssh.scp || builder.contents(of: scpPath) == bundled.scp)
    }
}
