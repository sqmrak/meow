import Foundation

// apt's http and https methods run through ios-tools/aptwrap, which ends a transfer that has
// stopped and reports it, so one dead source cannot hold Cydia's refresh forever. apt reads the
// methods from this folder, where the other methods are links to the stock ones and a package
// upgrade of apt7 cannot replace the wrapper
enum BrightonAptMethods {
    static let folder = "/usr/libexec/brighton-apt/methods"
    static let wrapped = ["http", "https"]
    // the methods apt7 0.7.25.3 ships besides those two
    static let linked = ["bzip2", "cdrom", "copy", "file", "ftp", "gpgv", "gzip", "lzma", "rred", "rsh", "ssh"]
    static let stockFolder = "/usr/lib/apt/methods"

    /// the ios 5 dyld cannot start the ios 6 build of the wrapper, see ios-tools/aptwrap/build_ios5.sh
    private static func wrapperBytes(firmware: BrightonGuestServices.Firmware) throws -> [UInt8] {
        switch firmware {
        case .ios3: return Array(try BrightonIOS3Resources.aptwrap())
        case .ios5: return Array(try BrightonAptResourcesIOS5.wrapper())
        case .ios6: return Array(try BrightonAptResources.wrapper())
        }
    }

    static func install(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws {
        var path = ""
        for component in folder.split(separator: "/") {
            path += "/" + component
            if !builder.isFolder(at: path) { try builder.addFolder(path, owner: 0, group: 0, mode: 0o755) }
        }
        let wrapper = try wrapperBytes(firmware: firmware)
        for name in wrapped { try builder.installFile(folder + "/" + name, contents: wrapper, owner: 0, group: 0, mode: 0o755) }
        for name in linked { try builder.installSymbolicLink(folder + "/" + name, target: stockFolder + "/" + name, owner: 0, group: 0) }
    }

    static func isInstalled(in builder: RootFilesystemBuilder, firmware: BrightonGuestServices.Firmware = .ios6) throws -> Bool {
        guard builder.isFolder(at: folder) else { return false }
        let wrapper = try wrapperBytes(firmware: firmware)
        for name in wrapped {
            guard builder.contains(folder + "/" + name), try builder.contents(of: folder + "/" + name) == wrapper else { return false }
        }
        for name in linked {
            let path = folder + "/" + name
            guard builder.isSymbolicLink(at: path), try builder.contents(of: path) == Array((stockFolder + "/" + name).utf8) else { return false }
        }
        return true
    }
}
