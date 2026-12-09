import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

public struct BrightonDiskOptions {
    public static let cydia: UInt32 = 1, certificates: UInt32 = 2, network: UInt32 = 4,
        fastBoot: UInt32 = 8, interfaceArtwork: UInt32 = 16, statusBarName: UInt32 = 32
    /// what an unmarked disk is assumed to want
    public static let all: UInt32 = 63
    // old bit 64 removed fonts and input languages, bit 128 marked the opt-in host gl driver. disks and
    // callers of earlier builds still carry them, so they are accepted and dropped
    static let permitted: UInt32 = 255, retired: UInt32 = 64 | 128
    static let path = "/private/etc/brighton-preparation.plist"
    public let bytes: UInt64
    public let flags: UInt32
    /// android zone id such as Europe/Moscow, empty keeps the zone of the firmware
    public let timeZone: String
    /// the android device's UTC offset in seconds when it configures the disk
    public let utcOffset: Int?
    public init(bytes: UInt64, flags: UInt32, timeZone: String = "", utcOffset: Int? = nil) throws {
        guard bytes >= 1 << 30, bytes <= BrightonBlockDisk.maximumBytes, bytes % (1 << 20) == 0,
              flags & ~Self.permitted == 0 else { throw HFSPlusError.unsupported("disk options, capacity must be 1 to 16 GiB") }
        guard timeZone.isEmpty || !BrightonTimeZone.candidates(for: timeZone).isEmpty else {
            throw HFSPlusError.unsupported("disk options, \(timeZone) is not a time zone name")
        }
        self.bytes = bytes; self.flags = flags & ~Self.retired; self.timeZone = timeZone; self.utcOffset = utcOffset
    }
    func enabled(_ flag: UInt32) -> Bool { flags & flag != 0 }
    static func write(flags: UInt32, timeZone: String, in builder: RootFilesystemBuilder) throws {
        var values: [String: Any] = ["version": 1, "flags": flags & ~Self.retired, "timeZone": timeZone]
        if builder.contains(path) {
            let previous = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: path)), format: nil) as? [String: Any]
            if let network = previous?["network"] as? Bool { values["network"] = network }
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try builder.installFile(path, contents: Array(plist), owner: 0, group: 0, mode: 0o644)
    }
    static func timeZone(in builder: RootFilesystemBuilder) -> String {
        guard builder.contains(path), let bytes = try? builder.contents(of: path),
              let plist = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any] else { return "" }
        return plist["timeZone"] as? String ?? ""
    }
    static func flags(in builder: RootFilesystemBuilder) throws -> UInt32 {
        guard builder.contains(path) else { return all }
        let bytes = try builder.contents(of: path)
        guard let plist = try PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? [String: Any],
              let version = plist["version"] as? NSNumber, version.intValue == 1,
              let flags = plist["flags"] as? NSNumber, flags.int64Value >= 0,
              flags.uint64Value <= UInt64(permitted) else { throw HFSPlusError.corrupt("ios preparation options") }
        return flags.uint32Value & ~retired
    }
}

public enum BrightonDiskResize {
    // Android app domains deny hard links, so preserve the image with a sparse copy
    private static func copyBackup(_ disk: URL, to backup: URL, bytes: UInt64) throws {
        try brightonCreateHostDiskFile(backup)
        let input = try FileHandle(forReadingFrom: disk)
        defer { input.closeFile() }
        let output = try FileHandle(forWritingTo: backup)
        defer { output.closeFile() }
        var offset: UInt64 = 0
        while offset < bytes {
            #if canImport(Glibc) || canImport(Android)
            let dataOffset = lseek(input.fileDescriptor, off_t(offset), 3)
            if dataOffset < 0 {
                if errno == ENXIO { break }
                guard errno == EINVAL || errno == ENOTSUP || errno == ENOSYS else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                offset = UInt64(dataOffset)
                if offset >= bytes { break }
            }
            // SEEK_DATA skips unused disk capacity; old filesystems are scanned in chunks
            try input.seek(toOffset: offset)
            #endif
            guard let data = try input.read(upToCount: Int(min(1 << 20, bytes - offset))), !data.isEmpty else {
                throw HFSPlusError.corrupt("ios disk ended during backup")
            }
            if data.contains(where: { $0 != 0 }) {
                try output.seek(toOffset: offset)
                try output.write(contentsOf: data)
            }
            offset += UInt64(data.count)
        }
        try output.truncate(atOffset: bytes)
        try output.synchronize()
    }

    public static func resize(_ disk: URL, bytes: UInt64) throws {
        _ = try BrightonDiskOptions(bytes: bytes, flags: 0)
        let manager = FileManager.default
        let attributes = try disk.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let originalSize = attributes.fileSize, originalSize > 0,
              UInt64(originalSize) <= BrightonBlockDisk.maximumBytes else {
            throw HFSPlusError.unsupported("resize requires a regular ios disk, at most 16 GiB")
        }
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        guard UInt64(volume.header.totalBlocks) * UInt64(volume.blockSize) == UInt64(originalSize) else {
            throw HFSPlusError.corrupt("disk file and HFS+ capacity disagree")
        }
        if bytes == UInt64(originalSize) { return }
        let builder = try RootFilesystemBuilder(volume: volume)
        // keep unjournaled 7C145 volumes writable after resizing
        if volume.header.attributes & HFSPlusVolumeHeader.journaledAttribute != 0 { try builder.journal(size: 8 << 20) }
        let temporary = disk.deletingLastPathComponent().appendingPathComponent(".resize-" + UUID().uuidString + ".hfs")
        let backup = disk.deletingLastPathComponent().appendingPathComponent("disk.previous.hfs")
        let backupStage = disk.deletingLastPathComponent().appendingPathComponent(".resize-backup-" + UUID().uuidString)
        do {
            try builder.write(to: temporary, freeSpace: 8 << 20, maximumVolumeBytes: bytes)
            let rebuilt = try HFSPlusVolume(source: FileVolumeSource(url: temporary))
            let verified = try RootFilesystemBuilder(volume: rebuilt)
            guard UInt64(rebuilt.header.totalBlocks) * UInt64(rebuilt.blockSize) == bytes,
                  rebuilt.header.freeBlocks > 0, verified.fileCount == builder.fileCount else {
                throw HFSPlusError.corrupt("resized volume verification")
            }
            #if !os(Windows)
            let permissions = try manager.attributesOfItem(atPath: disk.path)[.posixPermissions]
            if let permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path) }
            #endif
            try copyBackup(disk, to: backupStage, bytes: UInt64(originalSize))
            #if !os(Windows)
            if let permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: backupStage.path) }
            #endif
            try brightonReplaceHostFile(backupStage, backup)
            try brightonReplaceHostFile(temporary, disk)
        } catch {
            for file in [temporary, backupStage] where manager.fileExists(atPath: file.path) {
                do { try manager.removeItem(at: file) }
                catch let cleanup { throw HFSPlusError.unsupported("resize failed: \(error); cleanup failed: \(cleanup)") }
            }
            throw error
        }
    }
}
