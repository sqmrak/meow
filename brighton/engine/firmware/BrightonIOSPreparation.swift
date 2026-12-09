import Foundation

public enum BrightonIOSPreparation {
    public static func prepare(components: URL, resources: URL, output: URL, cydia: URL,
                               options: BrightonDiskOptions? = nil, device: BrightonDevice = .iPodTouch4) throws {
        let keys = ReferenceFirmwareKeys.keys(for: device)
        let services = device.services
        try services.validate(options?.flags ?? services.supportedOptions)
        if let options, options.bytes > services.maximumDiskBytes {
            throw HFSPlusError.unsupported("guest firmware supports disks up to \(services.maximumDiskBytes >> 30) GiB")
        }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: output.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        try manager.createDirectory(at: output, withIntermediateDirectories: false)
        func unwrap(_ name: String, key: ReferenceFirmwareKeys.ComponentKey, limit: Int) throws -> (Data, Int) {
            let url = components.appendingPathComponent(name)
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= limit else { throw HFSPlusError.corrupt("component size") }
            let container = try IMG3Container(data: Data(contentsOf: url))
            let payload = container.isEncrypted
                ? try FirmwareDecryption.aes256CBCDecrypt(container.payload, key: key.key, iv: key.iv)
                : container.payload
            return (payload, Int(container.declaredDataLength))
        }
        let (compressed, _) = try unwrap("kernel.img3", key: keys.kernelcache, limit: 64 << 20)
        let kernel = try AppleLZSS.decompress(compressed)
        guard kernel.count >= 12, kernel.readUInt32LE(at: 0) == 0xfeedface,
              kernel.readUInt32LE(at: 4) == 12 else { throw HFSPlusError.corrupt("kernel is not arm Mach-O") }
        try kernel.write(to: output.appendingPathComponent("kernel.macho"), options: .atomic)
        let (treePayload, treeLength) = try unwrap("tree.img3", key: keys.deviceTree, limit: 4 << 20)
        guard treeLength > 0, treeLength <= treePayload.count else { throw HFSPlusError.corrupt("device tree length") }
        let tree = Data(treePayload.prefix(treeLength))
        guard !DeviceTreeMemoryMap.nodes(in: tree).isEmpty else { throw HFSPlusError.corrupt("device tree") }
        guard BrightonDevice.identify(deviceTree: tree) == device else { throw HFSPlusError.corrupt("device tree model does not match firmware") }
        try tree.write(to: output.appendingPathComponent("tree.bin"), options: .atomic)
        let decodedURL = output.appendingPathComponent("root-decoded.dmg")
        guard manager.createFile(atPath: decodedURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let input = try FileHandle(forReadingFrom: components.appendingPathComponent("root-encrypted.dmg"))
        let decoded = try FileHandle(forWritingTo: decodedURL)
        do {
            let decryptor = try EncryptedDiskImageDecryptor(key: Array(keys.rootFilesystem)) {
                try decoded.write(contentsOf: Data($0))
            }
            while let bytes = try input.read(upToCount: 65536), !bytes.isEmpty {
                try bytes.withUnsafeBytes { try decryptor.feed($0) }
            }
            guard decryptor.isComplete else { throw HFSPlusError.corrupt("truncated encrypted disk") }
            try input.close()
            try decoded.synchronize()
            try decoded.close()
        } catch {
            try input.close()
            try decoded.close()
            throw error
        }
        print("decrypted root filesystem")
        // decoded once here so a wrong key or file fails preparation, not boots
        let bootLogo = try Data(contentsOf: components.appendingPathComponent("applelogo.img3"))
        _ = try BrightonBootLogo.decode(img3: bootLogo, key: keys.appleLogo)
        let image = try UDIFDiskImage(url: decodedURL)
        let volume = try HFSPlusVolume(source: image)
        let builder = try RootFilesystemBuilder(volume: volume)
        func resource(_ name: String) throws -> Data { try Data(contentsOf: resources.appendingPathComponent(name)) }
        if services.firmware == .ios3 {
            try RootFilesystemRecipe.applyIOS3(to: builder, bootLogo: Array(bootLogo),
                networkDaemon: options?.enabled(BrightonDiskOptions.network) == false ? nil : Array(BrightonIOS3Resources.netd()),
                bootReadFiles: options?.enabled(BrightonDiskOptions.fastBoot) == false ? [] :
                    RootFilesystemRecipe.fileList(String(decoding: resource("boot_read_files_ios3.txt"), as: UTF8.self)),
                interfaceArtwork: options?.enabled(BrightonDiskOptions.interfaceArtwork) ?? true)
        } else if !services.ios5 {
            let firstBootState = resources.appendingPathComponent("first_boot_state.plist")
            let useFirstBootState = options?.enabled(BrightonDiskOptions.fastBoot) != false
                && FileManager.default.fileExists(atPath: firstBootState.path)
            try RootFilesystemRecipe.apply(to: builder,
                keybagBootstrap: Array(resource("keybag_bootstrap.bin")),
                syncDaemon: Array(resource("brighton_syncd.bin")),
                networkDaemon: options?.enabled(BrightonDiskOptions.network) == false ? nil : Array(resource("brighton_netd.bin")),
                bootLogo: Array(bootLogo),
                firstBootState: useFirstBootState ? Data(contentsOf: firstBootState) : nil,
                bootReadFiles: options?.enabled(BrightonDiskOptions.fastBoot) == false ? [] :
                    RootFilesystemRecipe.fileList(String(decoding: resource("boot_read_files.txt"), as: UTF8.self)),
                interfaceArtwork: options?.enabled(BrightonDiskOptions.interfaceArtwork) ?? true)
        } else {
            try RootFilesystemRecipe.applyIOS5(to: builder, keybagBootstrap: Array(resource("keybag_bootstrap_ios5.bin")), bootLogo: Array(bootLogo),
                                                diagnostics: try? Array(resource("brighton_diag.bin")),
                                                networkDaemon: options?.enabled(BrightonDiskOptions.network) == false ? nil : Array(resource("brighton_netd_ios5.bin")),
                                                wifiDriver: options?.enabled(BrightonDiskOptions.network) == false ? nil : Array(resource("brighton_wifi_ios5.dylib")),
                                                bootReadFiles: options?.enabled(BrightonDiskOptions.fastBoot) == false ? [] :
                                                    RootFilesystemRecipe.fileList(String(decoding: resource("boot_read_files.txt"), as: UTF8.self)),
                                                interfaceArtwork: options?.enabled(BrightonDiskOptions.interfaceArtwork) ?? true)
        }
        try services.installAdditions(in: builder, cydia: cydia, options: options)
        if let zone = options?.timeZone, !zone.isEmpty { try BrightonTimeZone.install(zone, offset: options?.utcOffset, in: builder) }
        if let options {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": options.flags, "timeZone": options.timeZone, "network": options.enabled(BrightonDiskOptions.network)], format: .binary, options: 0)
            try builder.installFile(BrightonDiskOptions.path, contents: Array(plist), owner: 0, group: 0, mode: 0o644)
        }
        let diskURL = output.appendingPathComponent("disk.hfs")
        try builder.write(to: diskURL, freeSpace: RootFilesystemRecipe.freeSpace, maximumVolumeBytes: options?.bytes)
        let verified = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: diskURL)))
        _ = try verified.contents(of: "/sbin/launchd")
        _ = try verified.contents(of: "/private/etc/fstab")
        try manager.removeItem(at: decodedURL)
        print("prepared and verified kernel, tree and root filesystem (recipe \(RootFilesystemRecipe.version))")
    }
}
