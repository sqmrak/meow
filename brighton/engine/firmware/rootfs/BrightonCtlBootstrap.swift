import Foundation

// brighton_ctl is the control program the android app runs over ssh in the running ios: it installs an ipa or a
// deb and makes springboard list the app, see ios-tools/brighton_ctl
enum BrightonCtlBootstrap {
    static let path = "/usr/libexec/brighton_ctl"

    private static func program(firmware: BrightonGuestServices.Firmware) throws -> [UInt8] {
        switch firmware {
        case .ios3: return Array(try BrightonIOS3Resources.ctl())
        case .ios5: return Array(try BrightonCtlResourcesIOS5.ctl())
        case .ios6: return Array(try BrightonCtlResources.ctl())
        }
    }

    static func install(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws {
        try builder.installFile(path, contents: try program(firmware: firmware), owner: 0, group: 0, mode: 0o755)
    }

    /// the installed file is the bundled one, so a disk from an older build is replaced
    static func isInstalled(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws -> Bool {
        guard builder.contains(path) else { return false }
        return try builder.contents(of: path) == program(firmware: firmware)
    }
}
