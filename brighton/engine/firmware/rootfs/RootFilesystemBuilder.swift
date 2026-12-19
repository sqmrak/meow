import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// Edits an HFS+ volume's catalog in memory, removing items, replacing
/// file contents, adding files, then writes the result as a new, packed
/// volume with `HFSPlusVolumeWriter`
///
/// Records are kept byte for byte (ownership, modes, dates, hard-link
/// chains, flags), so everything not edited comes through unchanged; only
/// where each fork lives is new
final class RootFilesystemBuilder {
    private let volume: HFSPlusVolume
    private var records: [HFSPlusCatalogRecord]
    private var removed = Set<Int>()
    private var indexByID: [UInt32: Int] = [:]
    private var childrenByParent: [UInt32: [Int]] = [:]
    private var cachedAttributes: [HFSPlusAttributeRecord]?
    private func attributes() throws -> [HFSPlusAttributeRecord] {
        if let cachedAttributes { return cachedAttributes }
        // the ios 5 pre-boot check reads ordinary files without touching the attributes tree
        let records = try volume.attributeRecords()
        cachedAttributes = records
        return records
    }
    private var replacedContent: [UInt32: [UInt8]] = [:]
    private var replacedFileContent: [UInt32: (url: URL, length: UInt64)] = [:]
    /// Compressed files whose contents were replaced: their decmpfs
    /// attribute and resource fork are dropped
    private var decompressed = Set<UInt32>()
    private var nextCatalogID: UInt32
    /// the journal's files, when the volume is written journaled
    private var journalFiles: (infoBlock: UInt32, journal: UInt32)?

    init(volume: HFSPlusVolume) throws {
        self.volume = volume
        records = try volume.catalogRecords()
        nextCatalogID = volume.header.nextCatalogID
        for (index, record) in records.enumerated() where record.isFolder || record.isFile {
            indexByID[record.catalogNodeID] = index
            childrenByParent[record.parentID, default: []].append(index)
        }
        guard indexByID[HFSPlusVolume.rootFolderID] != nil else { throw HFSPlusError.corrupt("no root folder") }
    }

    var fileCount: Int { records.indices.filter { !removed.contains($0) && records[$0].isFile }.count }
    var volumeFreeBytes: UInt64 { UInt64(volume.header.freeBlocks) * UInt64(volume.blockSize) }
    var volumeBytes: UInt64 { UInt64(volume.header.totalBlocks) * UInt64(volume.blockSize) }
    var volumeUsedBytes: UInt64 { volumeBytes - volumeFreeBytes }


    static func components(_ path: String) -> [[UInt16]] {
        path.split(separator: "/").map { Array(String($0).utf16) }
    }

    func index(of path: String) -> Int? {
        var current = HFSPlusVolume.rootFolderID
        var found: Int? = indexByID[current]
        for component in Self.components(path) {
            guard let match = (childrenByParent[current] ?? []).first(where: { !removed.contains($0) && records[$0].name == component }) else { return nil }
            found = match
            current = records[match].catalogNodeID
        }
        return found
    }

    func children(of path: String) throws -> [(name: String, index: Int)] {
        guard let folder = index(of: path), records[folder].isFolder else { throw HFSPlusError.missingPath(path) }
        return (childrenByParent[records[folder].catalogNodeID] ?? []).filter { !removed.contains($0) }
            .map { (String(decoding: records[$0].name, as: UTF16.self), $0) }
    }

    func contains(_ path: String) -> Bool { index(of: path) != nil }

    func isFolder(at path: String) -> Bool {
        guard let index = index(of: path) else { return false }
        return records[index].isFolder
    }

    func isSymbolicLink(at path: String) -> Bool {
        guard let index = index(of: path) else { return false }
        return records[index].isSymbolicLink
    }

    /// Resolves existing symlink components without allowing a path to walk
    /// above the ios root. Package archives are untrusted and must not be
    /// able to redirect writes outside their ios-visible destination
    func resolvedPath(_ path: String, resolvingFinalComponent: Bool = true) throws -> String {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw HFSPlusError.unsupported("ios path must be absolute and contain no NUL")
        }
        var pending = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var resolved: [String] = []
        var symlinkHops = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                guard !resolved.isEmpty else { throw HFSPlusError.unsupported("ios path escapes the root: \(path)") }
                resolved.removeLast()
                continue
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            if let item = index(of: candidate), records[item].isSymbolicLink,
               resolvingFinalComponent || !pending.isEmpty {
                symlinkHops += 1
                guard symlinkHops <= 40 else { throw HFSPlusError.unsupported("symbolic-link loop at \(candidate)") }
                let target = String(decoding: try contents(of: candidate), as: UTF8.self)
                guard !target.isEmpty, !target.unicodeScalars.contains(where: { $0.value == 0 }) else {
                    throw HFSPlusError.unsupported("invalid symbolic link at \(candidate)")
                }
                let remainder = pending
                if target.hasPrefix("/") {
                    resolved.removeAll(keepingCapacity: true)
                }
                pending = target.split(separator: "/", omittingEmptySubsequences: false).map(String.init) + remainder
            } else {
                resolved.append(component)
            }
        }
        return resolved.isEmpty ? "/" : "/" + resolved.joined(separator: "/")
    }

    func installFile(_ path: String, from sourceURL: URL, length: UInt64, owner: UInt32, group: UInt32, mode: UInt16) throws {
        if let existing = index(of: path) {
            guard !records[existing].isFolder else { throw HFSPlusError.unsupported("package file conflicts with directory \(path)") }
            try remove(index: existing)
        }
        try addFile(path, from: sourceURL, length: length, owner: owner, group: group, mode: mode, template: "/private/etc/fstab")
    }

    func installSymbolicLink(_ path: String, target: String, owner: UInt32, group: UInt32) throws {
        if let existing = index(of: path) {
            guard !records[existing].isFolder else { throw HFSPlusError.unsupported("package symlink conflicts with directory \(path)") }
            try remove(index: existing)
        }
        try addSymbolicLink(path, target: target, owner: owner, group: group, template: "/private/etc/fstab")
    }

    func installFile(_ path: String, contents: [UInt8], owner: UInt32, group: UInt32, mode: UInt16) throws {
        if let existing = index(of: path) {
            guard !records[existing].isFolder else { throw HFSPlusError.unsupported("package file conflicts with directory \(path)") }
            try remove(index: existing)
        }
        try addFile(path, contents: contents, owner: owner, group: group, mode: mode, template: "/private/etc/fstab")
    }

    func addFile(_ path: String, from sourceURL: URL, length: UInt64, owner: UInt32, group: UInt32, mode: UInt16,
                 template templatePath: String = "/private/etc/fstab") throws {
        guard index(of: path) == nil else { throw HFSPlusError.unsupported("file already exists: \(path)") }
        var parts = Self.components(path)
        guard let name = parts.popLast() else { throw HFSPlusError.missingPath(path) }
        let parentPath = "/" + parts.map { String(decoding: $0, as: UTF16.self) }.joined(separator: "/")
        guard let parent = index(of: parentPath), records[parent].isFolder else { throw HFSPlusError.missingPath(parentPath) }
        guard let templateIndex = index(of: templatePath), records[templateIndex].isFile, !records[templateIndex].isHardLink else {
            throw HFSPlusError.missingPath(templatePath)
        }
        let id = nextCatalogID
        nextCatalogID += 1
        var data = records[templateIndex].data
        data.putBE16(0x0002, at: 2)
        data.putBE32(id, at: 8)
        data[40] = 0
        data[41] = 0
        data.putBE16((data.be16(42) & 0xF000) | (mode & 0x0FFF), at: 42)
        data.putBE32(0, at: 44)
        for offset in 48..<80 { data[offset] = 0 }
        insert(HFSPlusCatalogRecord(parentID: records[parent].catalogNodeID, name: name, data: data), parent: parent)
        setOwnership(records.count - 1, owner: owner, group: group, mode: mode)
        replacedFileContent[id] = (sourceURL, length)
    }

    func contents(of path: String, maximumBytes: Int = Int.max) throws -> [UInt8] {
        guard let index = index(of: path), records[index].isFile else { throw HFSPlusError.missingPath(path) }
        let record = records[index]
        let id = record.catalogNodeID
        guard maximumBytes >= 0 else { throw HFSPlusError.corrupt("negative file read limit") }
        if let replaced = replacedContent[id] {
            guard replaced.count <= maximumBytes else { throw HFSPlusError.unsupported("file exceeds read limit: " + path) }
            return replaced
        }
        if let staged = replacedFileContent[id] {
            guard staged.length <= UInt64(maximumBytes) else { throw HFSPlusError.unsupported("staged file exceeds read limit: " + path) }
            let input = try FileHandle(forReadingFrom: staged.url)
            defer { input.closeFile() }
            var bytes: [UInt8] = []
            while UInt64(bytes.count) < staged.length {
                let count = Int(min(staged.length - UInt64(bytes.count), 65536))
                guard let data = try input.read(upToCount: count), !data.isEmpty else { throw HFSPlusError.corrupt("staged file truncated: " + path) }
                bytes += data
            }
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw HFSPlusError.corrupt("staged file grew: " + path) }
            return bytes
        }
        if record.isCompressed, let header = try decmpfsAttribute(of: id) {
            guard header.count >= 16 else { throw HFSPlusError.corrupt("short decmpfs header") }
            let length = (0..<8).reduce(UInt64(0)) { $0 | UInt64(header[8 + $1]) << ($1 * 8) }
            guard length <= UInt64(maximumBytes) else { throw HFSPlusError.unsupported("compressed file exceeds read limit: " + path) }
            let encodedLimit = UInt64(maximumBytes) + UInt64(maximumBytes / 8) + 65536
            guard record.resourceFork.logicalSize <= encodedLimit else { throw HFSPlusError.unsupported("compressed fork exceeds read limit: " + path) }
            return try Decmpfs.decompress(attribute: header) {
                try volume.readWholeFork(record.resourceFork, fileID: id, forkType: 0xFF)
            }
        }
        guard record.dataFork.logicalSize <= UInt64(maximumBytes) else { throw HFSPlusError.unsupported("file exceeds read limit: " + path) }
        return try volume.readWholeFork(record.dataFork, fileID: id, forkType: 0)
    }

    private func decmpfsAttribute(of fileID: UInt32) throws -> [UInt8]? {
        let name = Array(Decmpfs.attributeName.utf16)
        return try attributes().first { $0.fileID == fileID && $0.name == name }?.inlineData
    }


    /// Removes an item (a folder with everything in it). Missing paths
    /// are ignored, as `rm -rf` would
    func remove(_ path: String) throws {
        guard let index = index(of: path) else { return }
        try remove(index: index)
    }

    /// Replaces a file's contents, stored uncompressed.
    /// Stores a compressed file's contents plainly. Hard links and files
    /// that aren't compressed (or aren't there) are left as they are
    func storeUncompressed(_ path: String) throws {
        guard let index = index(of: path), records[index].isFile, records[index].isCompressed, !records[index].isHardLink else { return }
        try replaceContents(of: path, with: try contents(of: path))
    }

    func replaceContents(of path: String, with bytes: [UInt8]) throws {
        guard let index = index(of: path), records[index].isFile, !records[index].isHardLink else { throw HFSPlusError.missingPath(path) }
        let id = records[index].catalogNodeID
        if records[index].isCompressed {
            records[index].isCompressed = false
            decompressed.insert(id)
            let decmpfsName = Array(Decmpfs.attributeName.utf16)
            if try !attributes().contains(where: { $0.fileID == id && $0.name != decmpfsName }) {
                records[index].flags &= ~HFSPlusCatalogRecord.hasAttributesFlag
            }
        }
        replacedFileContent[id] = nil
        replacedContent[id] = bytes
    }

    /// Rewrites a property list file, keeping its format (binary or XML)
    func editPropertyList(_ path: String, _ edit: (NSMutableDictionary) -> Void) throws {
        var format = PropertyListSerialization.PropertyListFormat.binary
        let original = try contents(of: path)
        guard let values = try PropertyListSerialization.propertyList(from: Data(original), format: &format) as? [String: Any] else {
            throw HFSPlusError.corrupt("\(path) isn't a dictionary property list")
        }
        // swift corelibs returns immutable dictionaries for mutable plist options
        let plist = NSMutableDictionary(dictionary: values)
        edit(plist)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0)
        try replaceContents(of: path, with: [UInt8](data))
    }

    /// Adds (or replaces) a file, copying ownership, mode and dates from
    /// `template`, an existing file, unless `mode` overrides the
    /// permission bits
    func addFile(_ path: String, contents: [UInt8], template templatePath: String, mode: UInt16? = nil) throws {
        if index(of: path) != nil {
            try replaceContents(of: path, with: contents)
            return
        }
        var parts = Self.components(path)
        let name = parts.removeLast()
        let parentPath = "/" + parts.map { String(decoding: $0, as: UTF16.self) }.joined(separator: "/")
        guard let parent = index(of: parentPath), records[parent].isFolder else { throw HFSPlusError.missingPath(parentPath) }
        guard let templateIndex = index(of: templatePath), records[templateIndex].isFile, !records[templateIndex].isHardLink else {
            throw HFSPlusError.missingPath(templatePath)
        }
        let id = nextCatalogID
        nextCatalogID += 1
        var data = records[templateIndex].data
        data.putBE16(0x0002, at: 2) // thread record exists; no attributes, no link chain
        data.putBE32(id, at: 8)
        data[40] = 0 // adminFlags
        data[41] = 0 // ownerFlags: not compressed
        if let mode { data.putBE16((data.be16(42) & 0xF000) | (mode & 0x0FFF), at: 42) }
        data.putBE32(0, at: 44) // bsdInfo.special
        for offset in 48..<80 { data[offset] = 0 } // Finder info
        insert(HFSPlusCatalogRecord(parentID: records[parent].catalogNodeID, name: name, data: data), parent: parent)
        replacedContent[id] = contents
    }

    /// Adds a folder (or updates an existing one's ownership and mode),
    /// its record modeled on its parent's
    func addFolder(_ path: String, owner: UInt32, group: UInt32, mode: UInt16) throws {
        if let existing = index(of: path) {
            guard records[existing].isFolder else { throw HFSPlusError.unsupported("\(path) exists and isn't a folder") }
            setOwnership(existing, owner: owner, group: group, mode: mode)
            return
        }
        let (parent, name) = try parentAndName(of: path)
        let id = nextCatalogID
        nextCatalogID += 1
        var data = records[parent].data
        data.putBE32(0, at: 4) // valence
        data.putBE32(id, at: 8)
        data.putBE32(0, at: 84) // folderCount
        data.putBE16(data.be16(2) & HFSPlusCatalogRecord.hasFolderCountFlag, at: 2)
        for offset in 48..<80 { data[offset] = 0 } // Finder info
        insert(HFSPlusCatalogRecord(parentID: records[parent].catalogNodeID, name: name, data: data), parent: parent)
        setOwnership(records.count - 1, owner: owner, group: group, mode: mode)
    }

    /// Adds (or replaces) a file with explicit ownership and mode
    func addFile(_ path: String, contents: [UInt8], owner: UInt32, group: UInt32, mode: UInt16, template templatePath: String) throws {
        try addFile(path, contents: contents, template: templatePath)
        guard let index = index(of: path) else { throw HFSPlusError.missingPath(path) }
        setOwnership(index, owner: owner, group: group, mode: mode)
    }

    /// Adds a symbolic link: an HFS+ file of type 'slnk'/'rhap' whose data
    /// fork is the target path
    func addSymbolicLink(_ path: String, target: String, owner: UInt32, group: UInt32, template templatePath: String) throws {
        try addFile(path, contents: Array(target.utf8), template: templatePath)
        guard let index = index(of: path) else { throw HFSPlusError.missingPath(path) }
        records[index].data.putBE32(0x736C_6E6B, at: 48) // 'slnk'
        records[index].data.putBE32(0x7268_6170, at: 52) // 'rhap'
        setOwnership(index, owner: owner, group: group, mode: 0o120755)
    }

    private func setOwnership(_ index: Int, owner: UInt32, group: UInt32, mode: UInt16) {
        records[index].data.putBE32(owner, at: 32)
        records[index].data.putBE32(group, at: 36)
        let type = records[index].isFolder ? 0o040000 : (mode & 0o170000 != 0 ? mode & 0o170000 : 0o100000)
        records[index].data.putBE16(UInt16(type) | (mode & 0o7777), at: 42)
    }

    private func parentAndName(of path: String) throws -> (parent: Int, name: [UInt16]) {
        var parts = Self.components(path)
        let name = parts.removeLast()
        let parentPath = "/" + parts.map { String(decoding: $0, as: UTF16.self) }.joined(separator: "/")
        guard let parent = index(of: parentPath), records[parent].isFolder else { throw HFSPlusError.missingPath(parentPath) }
        return (parent, name)
    }

    private func insert(_ record: HFSPlusCatalogRecord, parent: Int) {
        records.append(record)
        let newIndex = records.count - 1
        indexByID[record.catalogNodeID] = newIndex
        childrenByParent[record.parentID, default: []].append(newIndex)
        records[parent].valence += 1
        if record.isFolder, records[parent].flags & HFSPlusCatalogRecord.hasFolderCountFlag != 0 {
            records[parent].folderCount += 1
        }
    }

    private func remove(index: Int) throws {
        let record = records[index]
        guard record.catalogNodeID != HFSPlusVolume.rootFolderID else { throw HFSPlusError.unsupported("removing the root folder") }
        guard !record.isHardLink else { throw HFSPlusError.unsupported("removing hard link \(String(decoding: record.name, as: UTF16.self))") }
        removeSubtree(index)
        if let parent = indexByID[record.parentID] {
            records[parent].valence -= 1
            if record.isFolder, records[parent].flags & HFSPlusCatalogRecord.hasFolderCountFlag != 0 {
                records[parent].folderCount -= 1
            }
        }
    }

    private func removeSubtree(_ index: Int) {
        removed.insert(index)
        let id = records[index].catalogNodeID
        if records[index].isFolder {
            for child in childrenByParent[id] ?? [] where !removed.contains(child) { removeSubtree(child) }
        }
    }

    /// writes the volume journaled, with a `size`-byte journal in its own
    /// `/.journal` (and `/.journal_info_block`), made if they aren't there:
    /// after a sudden power-off the kernel replays the journal, rather
    /// than fsck checking the whole volume
    func journal(size: UInt64) throws {
        let files = [("/.journal_info_block", UInt64(volume.blockSize)), ("/.journal", size)]
        var ids: [UInt32] = []
        for (path, length) in files {
            let zeros = [UInt8](repeating: 0, count: Int(length))
            if index(of: path) != nil {
                try replaceContents(of: path, with: zeros)
            } else {
                try addFile(path, contents: zeros, owner: 0, group: 0, mode: 0o400, template: "/private/etc/fstab")
            }
            guard let index = index(of: path) else { throw HFSPlusError.missingPath(path) }
            ids.append(records[index].catalogNodeID)
        }
        journalFiles = (ids[0], ids[1])
    }


    /// writes the edited volume with `freeSpace` bytes free (journaled
    /// after `journal(size:)`)
    func write(to url: URL, freeSpace: UInt64, maximumVolumeBytes: UInt64? = nil,
               progress: (HFSPlusVolumeWriter.Progress) -> Void = { _ in }) throws {
        var removedIDs = Set<UInt32>()
        var catalog: [HFSPlusCatalogRecord] = []
        var content: [UInt32: (data: HFSPlusForkContent?, resource: HFSPlusForkContent?)] = [:]
        for index in records.indices where !records[index].isThread {
            if removed.contains(index) { removedIDs.insert(records[index].catalogNodeID); continue }
            let record = records[index]
            catalog.append(record)
            catalog.append(HFSPlusCatalogRecord.thread(for: record))
            guard record.isFile else { continue }
            let id = record.catalogNodeID
            let data: HFSPlusForkContent? = replacedFileContent[id].map { .file($0.url, length: $0.length) }
                ?? replacedContent[id].map { .bytes($0) }
                ?? (record.dataFork.logicalSize > 0 ? .sourceFork(record.dataFork, fileID: id, forkType: 0) : nil)
            let resource: HFSPlusForkContent? = record.resourceFork.logicalSize > 0 && !decompressed.contains(id)
                ? .sourceFork(record.resourceFork, fileID: id, forkType: 0xFF) : nil
            content[id] = (data, resource)
        }
        catalog.sort(by: HFSPlusCatalogRecord.areInIncreasingOrder)
        let decmpfsName = Array(Decmpfs.attributeName.utf16)
        let keptAttributes = try attributes().filter {
            !removedIDs.contains($0.fileID) && !(decompressed.contains($0.fileID) && $0.name == decmpfsName)
        }
        if let external = keptAttributes.first(where: { $0.recordType != HFSPlusAttributeRecord.inlineDataType }) {
            throw HFSPlusError.unsupported(String(format: "extended attribute stored out of line (type 0x%x) on file %u", external.recordType, external.fileID))
        }
        try HFSPlusVolumeWriter(copyingParametersOf: volume).write(
            catalog: catalog,
            attributes: keptAttributes.sorted(by: HFSPlusAttributeRecord.areInIncreasingOrder),
            content: content,
            nextCatalogID: nextCatalogID,
            freeSpace: freeSpace,
            maximumVolumeBytes: maximumVolumeBytes,
            journalFiles: journalFiles,
            to: url,
            progress: progress
        )
    }
}

/// the changes Brighton makes to iOS 6.1.6's root filesystem so it can boot
/// from a RAM disk in the emulator, the same set `prepare_rootfs.sh`
/// applies on a Mac
enum RootFilesystemRecipe {
    /// a stock 9B206 root fills a 1 GiB disk and leaves 53 MiB, less than Cydia takes. The three Shogakukan
    /// Japanese dictionaries and their thesaurus hold 81 MiB that nothing outside the Dictionary lookup uses
    static let ipadSpareDictionaries = ["Shogakukan Daijisen.dictionary", "Shogakukan Ruigo Reikai Jiten.dictionary",
        "Shogakukan Progressive English-Japanese Japanese-English Dictionary.dictionary"]

    /// Cydia's staged files (22 MiB), the packages dpkg unpacks on the first boot (30 MiB) and the 64 MiB
    /// `freeSpace` the ios writes into
    static let cydiaIOS5Room: UInt64 = 128 << 20

    /// Frees the room the ipad's Cydia needs on a disk of `capacity` bytes. Returns false when the disk has the
    /// room already, or when the dictionaries are gone
    @discardableResult
    static func makeRoomForCydiaIOS5(in builder: RootFilesystemBuilder, capacity: UInt64) throws -> Bool {
        guard capacity < builder.volumeUsedBytes + cydiaIOS5Room else { return false }
        var removed = false
        for name in ipadSpareDictionaries {
            let path = "/Library/Dictionaries/" + name
            guard builder.contains(path) else { continue }
            try builder.remove(path)
            removed = true
        }
        return removed
    }

    /// Bumped whenever the edits change, so prepared images are rebuilt
    static let version = 22
    static let backboardPath = "/System/Library/LaunchDaemons/com.apple.backboardd.plist"
    /// Room left for the ios to write into (logs, caches, preferences)
    static let freeSpace: UInt64 = 64 << 20

    @discardableResult
    static func installIOS3Services(in builder: RootFilesystemBuilder, networkDaemon: [UInt8]?) throws -> Bool {
        var files: [(String, [UInt8], UInt16)] = [
            ("/usr/libexec/brighton_syncd", Array(try BrightonIOS3Resources.syncd()), 0o755),
            ("/System/Library/LaunchDaemons/com.brighton.syncd.plist", try binaryPlist([
                "Label": "com.brighton.syncd", "ProgramArguments": ["/usr/libexec/brighton_syncd"],
                "RunAtLoad": true, "KeepAlive": true]), 0o644)]
        if let networkDaemon {
            files.append((BrightonIOS5Network.daemonPath, networkDaemon, 0o755))
            files.append((BrightonIOS5Network.jobPath, try binaryPlist(BrightonIOS5Network.job), 0o644))
        }
        var changed = false
        for (path, contents, mode) in files {
            if builder.contains(path) {
                let previous = try builder.contents(of: path)
                if previous == contents { continue }
                if path.hasSuffix(".plist"),
                   let saved = try PropertyListSerialization.propertyList(from: Data(previous), format: nil) as? NSDictionary,
                   let expected = try PropertyListSerialization.propertyList(from: Data(contents), format: nil) as? NSDictionary,
                   saved == expected { continue }
            }
            try builder.installFile(path, contents: contents, owner: 0, group: 0, mode: mode)
            changed = true
        }
        return changed
    }

    static func applyIOS3(to builder: RootFilesystemBuilder, bootLogo: [UInt8], networkDaemon: [UInt8]? = nil,
                          bootReadFiles: [String] = [], interfaceArtwork: Bool = true, statusBarName: Bool = true) throws {
        // 7C145 has no journal implementation, a journaled root fails its writable remount
        for path in ["/.journal", "/.journal_info_block"] where builder.contains(path) {
            try builder.remove(path)
        }
        try builder.replaceContents(of: "/private/etc/fstab", with: Array("/dev/md0 / hfs rw 0 1\n".utf8))
        // a fresh IPSW has no earlier user databases for DataMigrator to upgrade
        let preferences = "/private/var/mobile/Library/Preferences/"
        var springBoardPreferences = ["SBLastSystemVersion": "7C145"]
        if statusBarName { springBoardPreferences[BrightonDiskEditor.carrierKey] = defaultStatusBarName }
        try builder.addFile(BrightonDiskEditor.springBoardPreferences, contents: try binaryPlist(springBoardPreferences),
                            template: preferences + ".GlobalPreferences.plist")
        try applyHactivation(to: builder, site: lockdowndIOS3Activation, build: "7C145")
        try installIOS3Services(in: builder, networkDaemon: networkDaemon)
        try setHardwareGraphics(in: builder)
        try installBootLogo(bootLogo, in: builder)
        if interfaceArtwork {
            // 7C145 stores its artwork plainly but inflates localized resources when opening lists
            for bundle in ["/Applications/Preferences.app", "/System/Library/Frameworks/UIKit.framework",
                           "/System/Library/PrivateFrameworks/Preferences.framework"] {
                for (locale, _) in try builder.children(of: bundle) where locale.hasSuffix(".lproj") {
                    let directory = bundle + "/" + locale
                    for (name, _) in try builder.children(of: directory)
                        where name.hasSuffix(".strings") || name.hasSuffix(".plist") {
                        try builder.storeUncompressed(directory + "/" + name)
                    }
                }
            }
        }
        // 7C145 inflates every compressed file it reads, the boot reads some of them
        for path in bootReadFiles where builder.contains(path) { try builder.storeUncompressed(path) }
    }

    /// iOS 5.1.1 (9B206) on the iPad: root on the RAM disk, and the system keybag a restore would have
    /// made. What a boot of this firmware needs beyond that is found by booting it
    static func applyIOS5(to builder: RootFilesystemBuilder, keybagBootstrap: [UInt8], bootLogo: [UInt8]? = nil, diagnostics: [UInt8]?, networkDaemon: [UInt8]? = nil, wifiDriver: [UInt8]? = nil,
                          bootReadFiles: [String] = [], interfaceArtwork: Bool = true, statusBarName: Bool = true) throws {
        try builder.journal(size: 8 << 20)
        try builder.replaceContents(of: "/private/etc/fstab", with: Array("/dev/md0 / hfs rw 0 1\n".utf8))

        // SpringBoard compares SBLastSystemVersion with the build and shows the Apple logo with a progress
        // bar while DataMigrator converts the databases of the previous version, which an image straight
        // from the ipsw has no use for. Setup Assistant is marked done as on iOS 6.1.6 (see `apply`)
        let preferences = "/private/var/mobile/Library/Preferences/"
        let template = preferences + ".GlobalPreferences.plist"
        try builder.addFile(preferences + "com.apple.springboard.plist",
                            contents: try binaryPlist(["SBLastSystemVersion": "9B206"]), template: template)
        let setupDone = try binaryPlist(["SetupDone": true, "SetupFinishedAllSteps": true, "SetupVersion": 3])
        try builder.addFile(preferences + "com.apple.purplebuddy.plist", contents: setupDone, template: template)

        // Preferences.framework checks the current-host copy before showing Setup on iOS 5
        try builder.addFolder(preferences + "ByHost", owner: 501, group: 501, mode: 0o755)
        try builder.addFile(preferences + "ByHost/com.apple.purplebuddy.plist", contents: setupDone, template: template)
        try builder.addFile(preferences + "com.apple.keyboard.plist",
                            contents: try binaryPlist(["BuddySetupDone": true]), template: template)

        // the ios 5 image has no shell, so the probe records process and thread state
        if let diagnostics {
            try builder.addFile("/usr/libexec/brighton_diag", contents: diagnostics, template: "/usr/libexec/keybagd", mode: 0o755)
            try builder.addFile("/System/Library/LaunchDaemons/dev.brighton.diag.plist",
                                contents: try binaryPlist(["Label": "dev.brighton.diag", "ProgramArguments": ["/usr/libexec/brighton_diag"],
                                                           "RunAtLoad": true, "KeepAlive": true]),
                                template: "/System/Library/LaunchDaemons/com.apple.mobile.keybagd.plist")
        }

        // SpringBoard owns the iOS 5 render server, its GL calls use the host driver
        try builder.editPropertyList("/System/Library/LaunchDaemons/com.apple.SpringBoard.plist") { plist in
            let environment = NSMutableDictionary(dictionary: (plist["EnvironmentVariables"] as? [String: Any]) ?? [:])
            environment["CA_NO_ACCEL"] = "1"
            environment["CA_ENABLE_OGL"] = "1"
            plist["EnvironmentVariables"] = environment
        }

        if let networkDaemon, let wifiDriver {
            try BrightonIOS5Network.install(networkDaemon: networkDaemon, wifiDriver: wifiDriver, in: builder)
        }

        if interfaceArtwork {
            // ios 5 artwork has no indexed header, remove HFS compression without changing its pixels
            for name in ["Shared.artwork", "Shared~ipad.artwork"] {
                try builder.storeUncompressed("/System/Library/Frameworks/UIKit.framework/" + name)
            }
        }
        if statusBarName { try applyStatusBarName(to: builder) }
        // ios 6 keychains and application caches do not belong to the ios 5 disk and NOR pair
        for path in bootReadFiles where builder.contains(path) { try builder.storeUncompressed(path) }

        try BrightonApplicationRegistration.update(in: builder)

        if let bootLogo { try installBootLogo(bootLogo, in: builder) }

        try applyHactivation(to: builder, site: lockdowndIOS5Activation, build: "9B206")

        // keybagd reboots without a system keybag, as on iOS 6.1.6 (see `apply`)
        try builder.addFile("/usr/libexec/keybag_bootstrap", contents: keybagBootstrap, template: "/usr/libexec/keybagd", mode: 0o755)
        try builder.editPropertyList("/System/Library/LaunchDaemons/com.apple.mobile.keybagd.plist") { plist in
            plist["ProgramArguments"] = ["/usr/libexec/keybag_bootstrap", "/usr/libexec/keybagd", "-t", "15"]
        }
    }

    static func apply(to builder: RootFilesystemBuilder, keybagBootstrap: [UInt8], syncDaemon: [UInt8]? = nil,
                      networkDaemon: [UInt8]? = nil, bootLogo: [UInt8]? = nil, firstBootState: Data? = nil,
                      bootReadFiles: [String] = [],
                      interfaceArtwork: Bool = true, statusBarName: Bool = true) throws {
        // the volume is rebuilt with a fresh 8 MB journal (the kernel sets
        // it up on first mount): the app keeps the ios writes, and a
        // sudden power-off then costs a journal replay instead of a full
        // fsck of the volume at the next boot (about 10 billion ios
        // instructions)
        try builder.journal(size: 8 << 20)

        // Root on the RAM disk, read-write. (No content protection: see
        // IOSAccommodations.)
        try builder.replaceContents(of: "/private/etc/fstab", with: Array("/dev/md0 / hfs rw 0 1\n".utf8))

        // There's no SGX GPU: CoreAnimation's window server retries its
        // OpenGL ES context on every frame when that fails, each try a long
        // SGX driver timeout in the kernel. The host GL driver
        // (BrightonIOSGL) answers it, so every disk renders through it.
        // CA_NO_ACCEL keeps CoreGraphics off the IOSurface accelerator
        try builder.editPropertyList(backboardPath) { plist in
            let environment = NSMutableDictionary(dictionary: (plist["EnvironmentVariables"] as? [String: Any]) ?? [:])
            environment["CA_NO_ACCEL"] = "1"
            environment["CA_ENABLE_OGL"] = "1"
            plist["EnvironmentVariables"] = environment
        }

        // keybagd reboots into recovery without a system keybag, which only
        // a restore creates; keybag_bootstrap creates it the way a restore
        // does, then execs keybagd
        try builder.addFile("/usr/libexec/keybag_bootstrap", contents: keybagBootstrap, template: "/usr/libexec/keybagd", mode: 0o755)
        try builder.editPropertyList("/System/Library/LaunchDaemons/com.apple.mobile.keybagd.plist") { plist in
            plist["ProgramArguments"] = ["/usr/libexec/keybag_bootstrap", "/usr/libexec/keybagd", "-t", "15"]
        }

        // the app boots a copy of this image that keeps the ios writes,
        // and its Power Off stops the machine at once; the volume has no
        // journal. brighton_syncd flushes the ios cache to it every few
        // seconds, so little can be lost and the volume stays consistent
        if let syncDaemon {
            try builder.addFile("/usr/libexec/brighton_syncd", contents: syncDaemon, template: "/usr/libexec/keybagd", mode: 0o755)
            try builder.addFile("/System/Library/LaunchDaemons/com.brighton.syncd.plist",
                                contents: try binaryPlist(["Label": "com.brighton.syncd", "ProgramArguments": ["/usr/libexec/brighton_syncd"],
                                                           "RunAtLoad": true, "KeepAlive": true]),
                                template: "/System/Library/LaunchDaemons/com.apple.mobile.keybagd.plist")
        }

        // brighton_netd carries the ios ipv4 over uart2 to the host
        // (core/net), see ios-tools/brighton_netd
        if let networkDaemon {
            try builder.addFile("/usr/libexec/brighton_netd", contents: networkDaemon, template: "/usr/libexec/keybagd", mode: 0o755)
            try builder.addFile("/System/Library/LaunchDaemons/dev.brighton.netd.plist",
                                contents: try binaryPlist(["Label": "dev.brighton.netd", "ProgramArguments": ["/usr/libexec/brighton_netd"],
                                                           "RunAtLoad": true, "KeepAlive": true]),
                                template: "/System/Library/LaunchDaemons/com.apple.mobile.keybagd.plist")
        }

        // the firmware's own encrypted boot logo, for the boot screen iBoot
        // would draw (see BrightonBootLogo)
        if let bootLogo {
            try installBootLogo(bootLogo, in: builder)
        }

        // first-boot state a restored device already has: data migration
        // done for this build, and Setup Assistant finished. Setup can't
        // finish here, it activates the device with Apple, so this is
        // what it records when it does: `SetupDone`, and `SetupVersion` 3
        // (Preferences.framework's PSSetupAssistantNeedsToRun runs it
        // again below that). They're read both per host
        // (kCFPreferencesCurrentHost, which CoreFoundation files under
        // ByHost, PSSetupAssistantNeedsToRun) and for any host
        // (CFPreferencesGetAppBooleanValue), so both files are written
        let preferences = "/private/var/mobile/Library/Preferences/"
        let template = preferences + ".GlobalPreferences.plist"
        try builder.addFile(preferences + "com.apple.backboardd.plist",
                            contents: try binaryPlist(["BKDataMigratorLastSystemVersion": "10B500"]), template: template)
        let setupDone = try binaryPlist(["SetupDone": true, "SetupFinishedAllSteps": true, "SetupVersion": 3])
        try builder.addFile(preferences + "com.apple.purplebuddy.plist", contents: setupDone, template: template)
        try builder.addFolder(preferences + "ByHost", owner: 501, group: 501, mode: 0o755)
        try builder.addFile(preferences + "ByHost/com.apple.purplebuddy.plist", contents: setupDone, template: template)
        try builder.addFile(preferences + "com.apple.keyboard.plist",
                            contents: try binaryPlist(["BuddySetupDone": true]), template: template)

        try applyHactivation(to: builder)
        if statusBarName { try applyStatusBarName(to: builder) }

        if let firstBootState { try applyFirstBootState(firstBootState, to: builder) }

        // Grouped table views, Settings and most other lists, fill their
        // background with UITableViewTexture.png, 16 by 2 pixels. With no
        // GPU, CoreAnimation draws a pattern one image-sized tile at a
        // time, each a quad through its whole software renderer: some
        // 17,000 for one screen, nearly all the work of a frame while
        // Settings scrolls. The same stripes tiled out to a screenful look
        // the same (the pattern is drawn pixel for pixel, and a screen is
        // a whole number of periods) and draw as one tile
        if interfaceArtwork {
            try UIKitArtwork.tile(image: "UITableViewTexture.png", in: "/System/Library/Frameworks/UIKit.framework/Shared@2x.artwork",
                                  toWidth: 640, height: 960, builder: builder)
        }

        // the files the ios reads while it boots, stored uncompressed.
        // Nearly every file here is HFS-compressed (decmpfs), and the
        // kernel inflates whatever it reads, every page of the ICU data,
        // every exec of dyld, daemons' binaries, /etc, which was a tenth
        // of all the instructions a boot ran. The list (measured by
        // logging the kernel's decmpfs reads across a boot) costs ~43 MB
        // of the RAM disk and takes away nearly all of that
        for path in bootReadFiles { try builder.storeUncompressed(path) }
    }

    /// first boot's one-time work, done ahead of time: what a first boot
    /// of this very image leaves in /private/var, the system keybag, the
    /// keychain holding lockdownd's activation identity (a 1024-bit RSA
    /// key pair whose generation was most of a first boot's instructions),
    /// lockdownd's records, and every cache and database first boot builds
    /// (LaunchServices', SpringBoard's rendered images and icons, the
    /// apps' databases). A power-on here starts from the image every time,
    /// so without this every boot would be a first boot. It was captured
    /// by booting in the emulator until well past the lock screen (see
    /// ios-tools/first_boot_capture); the keybag and keychain are sealed
    /// with the emulated A4's stand-in UID key, which is the same on every
    /// run, so they open here too
    ///
    /// a binary property list: an array of `path`, `kind` (folder, file,
    /// symlink), `mode`, `uid`, `gid`, and `data` or `target`, parents
    /// before children
    static func applyFirstBootState(_ plist: Data, to builder: RootFilesystemBuilder) throws {
        guard let entries = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [[String: Any]] else {
            throw HFSPlusError.corrupt("first-boot state isn't an array of entries")
        }
        let template = "/private/var/mobile/Library/Preferences/.GlobalPreferences.plist"
        for entry in entries {
            guard let path = entry["path"] as? String, let kind = entry["kind"] as? String,
                  let mode = entry["mode"] as? Int, let uid = entry["uid"] as? Int, let gid = entry["gid"] as? Int else { continue }
            switch kind {
            case "folder":
                try builder.addFolder(path, owner: UInt32(uid), group: UInt32(gid), mode: UInt16(mode))
            case "file":
                try builder.addFile(path, contents: [UInt8](entry["data"] as? Data ?? Data()), owner: UInt32(uid), group: UInt32(gid),
                                    mode: UInt16(mode), template: template)
            case "symlink":
                try builder.addSymbolicLink(path, target: entry["target"] as? String ?? "", owner: UInt32(uid), group: UInt32(gid), template: template)
            default:
                continue
            }
        }
    }

    private static func installBootLogo(_ logo: [UInt8], in builder: RootFilesystemBuilder) throws {
        for path in ["/usr/standalone", "/usr/standalone/firmware"] where builder.index(of: path) == nil {
            try builder.addFolder(path, owner: 0, group: 0, mode: 0o755)
        }
        try builder.addFile(BrightonBootLogo.path, contents: logo, owner: 0, group: 0, mode: 0o644, template: "/private/etc/fstab")
    }

    /// Activation. A restored iOS 6 device is unactivated until Apple's
    /// activation server signs a record for its hardware identity, and
    /// until then lockdownd reports it bricked and SpringBoard runs Setup
    /// to activate it, a virtual iPod has no identity Apple would sign.
    /// lockdownd has its own way past this for devices that shouldn't be
    /// activated ("hactivation"): when MobileGestalt's ShouldHactivate
    /// answer is true it reports the device Activated without a record
    /// (dealwith_activation: "Short circuiting activation state to
    /// Activated."). That answer comes from a per-model table in which
    /// every retail model, the iPod touch 4 included, says no. So this
    /// changes the one instruction in lockdownd's device-type setup that
    /// takes the answer (`mov r2, r0` after MGGetBoolAnswer("ShouldHactivate"),
    /// stored as the flag) to `movs r2, #1`, and recomputes the changed
    /// page's hash in lockdownd's (ad-hoc) signature so the kernel keeps
    /// it valid, lockdownd needs its entitlements for the keychain
    static let lockdowndShouldHactivate = (offset: 0x1_BD40, original: [0x00, 0xF0, 0xE8, 0xF8, 0x02, 0x46, 0x49, 0xF6] as [UInt8],
                                           patched: [0x00, 0xF0, 0xE8, 0xF8, 0x01, 0x22, 0x49, 0xF6] as [UInt8])

    /// ios 5.1.1 (9B206) lockdownd has no ShouldHactivate answer. Its dealwith_activation reports the
    /// device Activated without a record when `0xC59C` finds "fpga" in a MobileGestalt string (the log
    /// reads "This is some kind of fpga- bypassing activation"), and the `cbz r0` right after that call
    /// sends every other device to Apple's activation server. The iPad has no identity Apple would
    /// sign, so SpringBoard keeps Setup open on its activation page for good. The `cbz` becomes a
    /// `nop` (vm address `0xC936`, file offset `0xB936`) and the call result no longer matters
    static let lockdowndIOS5Activation = (offset: 0xB932, original: [0xFF, 0xF7, 0x33, 0xFE, 0x68, 0xB1, 0x4F, 0xF6] as [UInt8],
                                          patched: [0xFF, 0xF7, 0x33, 0xFE, 0x00, 0xBF, 0x4F, 0xF6] as [UInt8])

    // 7C145 already reports Activated for iFPGA, the conditional branch excludes the virtual iPod
    static let lockdowndIOS3Activation = (offset: 0x6568, original: [0x00, 0x2C, 0x32, 0xD0, 0x66, 0x48, 0x6E, 0x49] as [UInt8],
                                          patched: [0x00, 0x2C, 0x00, 0xBF, 0x66, 0x48, 0x6E, 0x49] as [UInt8])

    /// returns false when the image already carries the patch
    @discardableResult
    static func applyHactivation(to builder: RootFilesystemBuilder, site: (offset: Int, original: [UInt8], patched: [UInt8]) = lockdowndShouldHactivate,
                                 build: String = "10B500") throws -> Bool {
        let path = "/usr/libexec/lockdownd"
        var lockdownd = try builder.contents(of: path)
        let end = site.offset + site.original.count
        guard lockdownd.count > end else { throw HFSPlusError.corrupt("lockdownd isn't the \(build) build this expects") }
        let current = Array(lockdownd[site.offset..<end])
        if current == site.patched { return false }
        guard current == site.original else { throw HFSPlusError.corrupt("lockdownd isn't the \(build) build this expects") }
        lockdownd.replaceSubrange(site.offset..<end, with: site.patched)
        try CodeDirectory.updatePageHashes(&lockdownd)
        try builder.replaceContents(of: path, with: lockdownd)
        return true
    }

    // without a cellular radio -[SBTelephonyManager operatorName] returns
    // GSSystemCopyCapability(kGSDeviceNameString), the "iPod" in the status bar.
    // the patch returns an owned CFString so the caller can still autorelease it
    private static let defaultStatusBarName = "Brighton"
    static let springBoardPath = "/System/Library/CoreServices/SpringBoard.app/SpringBoard"
    static let springBoardOperatorName = (offset: 0x5_401E,
        original: [0x40, 0xF2, 0x3A, 0x20, 0xC0, 0xF2, 0x1C, 0x00, 0x78, 0x44, 0x00, 0x68, 0x00, 0x68, 0xBE, 0xF1, 0xF6, 0xEC] as [UInt8],
        patched: [0x00, 0x20, 0x4E, 0xF6, 0xCC, 0x71, 0xC0, 0xF2, 0x1B, 0x01, 0x79, 0x44, 0x00, 0x22, 0xBE, 0xF1, 0xC2, 0xEF] as [UInt8])
    static let springBoardOperatorString = (offset: 0x21_2FF8, original: [UInt8](repeating: 0, count: 8),
                                            patched: Array("sqmrak".utf8) + [0, 0])

    static func graphicsDaemon(in builder: RootFilesystemBuilder) throws -> String? {
        if builder.contains(backboardPath) { return backboardPath }
        let versionPath = "/System/Library/CoreServices/SystemVersion.plist"
        let springBoardJob = "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist"
        guard builder.contains(versionPath), builder.contains(springBoardJob) else { return nil }
        let version = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: versionPath)), format: nil) as? [String: Any]
        guard let build = version?["ProductBuildVersion"] as? String else { return nil }
        return ["7C145", "9B206"].contains(build) ? springBoardJob : nil
    }

    static func hardwareGraphics(in builder: RootFilesystemBuilder) throws -> Bool {
        guard let path = try graphicsDaemon(in: builder) else { return true }
        let plist = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: path)), format: nil) as? [String: Any]
        let environment = plist?["EnvironmentVariables"] as? [String: Any]
        return environment?["CA_ENABLE_OGL"] as? String == "1" && environment?["CA_NO_ACCEL"] as? String == "1"
    }

    // older prepared disks predate the matching host compositor driver
    static func setHardwareGraphics(in builder: RootFilesystemBuilder) throws {
        guard let path = try graphicsDaemon(in: builder) else { return }
        try builder.editPropertyList(path) { plist in
            let environment = NSMutableDictionary(dictionary: (plist["EnvironmentVariables"] as? [String: Any]) ?? [:])
            environment["CA_ENABLE_OGL"] = "1"
            environment["CA_NO_ACCEL"] = "1"
            plist["EnvironmentVariables"] = environment
        }
    }

    // 9B206 operatorName has the same owned-string return, its header padding holds the replacement name
    static let springBoardOperatorNameIOS5 = (offset: 0x5_0498,
        original: [0x4D, 0xF2, 0xE4, 0x60, 0xC0, 0xF2, 0x1B, 0x00, 0x78, 0x44, 0x00, 0x68, 0x00, 0x68, 0xBB, 0xF1, 0xDE, 0xE9] as [UInt8],
        patched: [0x00, 0x20, 0x42, 0xF6, 0x3E, 0x01, 0xCF, 0xF6, 0xFB, 0x71, 0x79, 0x44, 0x00, 0x22, 0xBB, 0xF1, 0x2C, 0xE8] as [UInt8])
    static let springBoardOperatorStringIOS5 = (offset: 0x2CE4, original: [UInt8](repeating: 0, count: 9),
                                               patched: Array(defaultStatusBarName.utf8) + [0])

    // 10B500's old slot ends at the data segment, so the longer desktop name uses header padding
    static let springBoardDesktopOperatorName = (offset: springBoardOperatorName.offset,
        original: springBoardOperatorName.original,
        patched: [0x00, 0x20, 0x4E, 0xF6, 0xB8, 0x41, 0xCF, 0xF6, 0xFA, 0x71, 0x79, 0x44, 0x00, 0x22, 0xBE, 0xF1, 0xC2, 0xEF] as [UInt8])
    static let springBoardDesktopOperatorString = (offset: 0x2CE4,
        original: [UInt8](repeating: 0, count: 9), patched: Array(defaultStatusBarName.utf8) + [0])

    private static func statusBarSites(in springBoard: [UInt8]) -> [(offset: Int, original: [UInt8], patched: [UInt8])]? {
        for sites in [[springBoardOperatorName, springBoardOperatorString],
                      [springBoardOperatorNameIOS5, springBoardOperatorStringIOS5],
                      [springBoardDesktopOperatorName, springBoardDesktopOperatorString]] {
            let originals = sites.allSatisfy { site in
                springBoard.count >= site.offset + site.original.count &&
                    Array(springBoard[site.offset..<site.offset + site.original.count]) == site.original
            }
            let code = sites[0], text = sites[1]
            let codeRange = code.offset..<code.offset + code.patched.count
            let textRange = text.offset..<text.offset + text.patched.count
            let patched = springBoard.count >= max(codeRange.upperBound, textRange.upperBound) &&
                springBoard[codeRange].elementsEqual(code.patched) &&
                validStatusBarSlot(springBoard[textRange])
            if originals || patched { return sites }
        }
        return nil
    }

    private static func validStatusBarSlot(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let terminator = bytes.firstIndex(of: 0), terminator != bytes.startIndex else { return false }
        return bytes[..<terminator].allSatisfy { (0x20...0x7e).contains($0) } &&
            bytes[terminator...].allSatisfy { $0 == 0 }
    }

    static func setStatusBarName(_ name: String, in springBoard: inout [UInt8]) throws {
        guard let sites = statusBarSites(in: springBoard) else {
            throw HFSPlusError.corrupt("SpringBoard status bar sites")
        }
        let bytes = Array(name.utf8)
        let code = sites[0], text = sites[1]
        guard !bytes.isEmpty, bytes.count <= 7, bytes.count < text.patched.count,
              bytes.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw HFSPlusError.unsupported("the status bar name needs 1 to 7 printable ASCII characters")
        }
        springBoard.replaceSubrange(code.offset..<code.offset + code.patched.count, with: code.patched)
        springBoard.replaceSubrange(text.offset..<text.offset + text.patched.count,
                                    with: bytes + [UInt8](repeating: 0, count: text.patched.count - bytes.count))
    }

    static func statusBarName(in springBoard: [UInt8]) -> Bool? {
        guard let sites = statusBarSites(in: springBoard), let site = sites.first else { return nil }
        return Array(springBoard[site.offset..<site.offset + site.patched.count]) == site.patched
    }

    /// returns false when the image already shows Brighton
    @discardableResult
    static func applyStatusBarName(to builder: RootFilesystemBuilder) throws -> Bool {
        var springBoard = try builder.contents(of: springBoardPath)
        guard let sites = statusBarSites(in: springBoard) else {
            throw HFSPlusError.corrupt("SpringBoard does not match 10B500 or 9B206")
        }
        if sites[0].offset == springBoardOperatorName.offset {
            return try applyDesktopStatusBarName(to: builder, binary: springBoard)
        }
        if sites.allSatisfy({ springBoard[$0.offset..<$0.offset + $0.patched.count].elementsEqual($0.patched) }) {
            return false
        }
        for site in sites {
            springBoard.replaceSubrange(site.offset..<site.offset + site.patched.count, with: site.patched)
        }
        try CodeDirectory.updatePageHashes(&springBoard)
        try builder.replaceContents(of: springBoardPath, with: springBoard)
        return true
    }

    static func applyDesktopStatusBarName(to builder: RootFilesystemBuilder) throws -> Bool {
        try applyDesktopStatusBarName(to: builder, binary: builder.contents(of: springBoardPath))
    }

    private static func applyDesktopStatusBarName(to builder: RootFilesystemBuilder, binary original: [UInt8]) throws -> Bool {
        var binary = original
        let code = springBoardDesktopOperatorName, text = springBoardDesktopOperatorString
        let codeRange = code.offset..<code.offset + code.patched.count
        let textRange = text.offset..<text.offset + text.patched.count
        let old = springBoardOperatorString
        let oldRange = old.offset..<old.offset + old.patched.count
        guard binary.count >= oldRange.upperBound else { throw HFSPlusError.corrupt("SpringBoard status bar sites") }
        if binary[codeRange].elementsEqual(code.patched) {
            if binary[textRange].elementsEqual(text.patched) { return false }
            guard validStatusBarSlot(binary[textRange]) else { throw HFSPlusError.corrupt("SpringBoard status bar string") }
        } else {
            guard binary[textRange].elementsEqual(text.original),
                  (binary[codeRange].elementsEqual(code.original) && binary[oldRange].elementsEqual(old.original)) ||
                  (binary[codeRange].elementsEqual(springBoardOperatorName.patched) && validStatusBarSlot(binary[oldRange]))
            else { throw HFSPlusError.corrupt("SpringBoard does not match the 10B500 status bar sites") }
            binary.replaceSubrange(oldRange, with: old.original)
        }
        binary.replaceSubrange(codeRange, with: code.patched)
        binary.replaceSubrange(textRange, with: text.patched)
        try CodeDirectory.updatePageHashes(&binary)
        try builder.replaceContents(of: springBoardPath, with: binary)
        return true
    }

    static func applyIOS3StatusBarName(to builder: RootFilesystemBuilder) throws -> Bool {
        let path = BrightonDiskEditor.springBoardPreferences
        if builder.contains(path) {
            let plist = try PropertyListSerialization.propertyList(from: Data(builder.contents(of: path)), format: nil) as? [String: Any]
            if plist?[BrightonDiskEditor.carrierKey] as? String == defaultStatusBarName { return false }
            try builder.editPropertyList(path) { $0[BrightonDiskEditor.carrierKey] = defaultStatusBarName }
        } else {
            try builder.installFile(path, contents: binaryPlist([BrightonDiskEditor.carrierKey: defaultStatusBarName]),
                                    owner: 501, group: 501, mode: 0o600)
        }
        return true
    }

    /// puts SpringBoard's original bytes back, false when the image does not carry the patch
    @discardableResult
    static func revertStatusBarName(in builder: RootFilesystemBuilder) throws -> Bool {
        var springBoard = try builder.contents(of: springBoardPath)
        guard let patched = statusBarName(in: springBoard), let sites = statusBarSites(in: springBoard) else {
            throw HFSPlusError.corrupt("SpringBoard does not match 10B500 or 9B206")
        }
        if !patched { return false }
        for site in sites {
            springBoard.replaceSubrange(site.offset..<site.offset + site.original.count, with: site.original)
        }
        try CodeDirectory.updatePageHashes(&springBoard)
        try builder.replaceContents(of: springBoardPath, with: springBoard)
        return true
    }

    /// a file list resource: one path per line; `#` starts a comment
    static func fileList(_ text: String) -> [String] {
        // Swift treats CRLF as one Character. A literal LF separator skips
        // every line in a Windows checkout, leaving the entire list a comment.
        text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.map(String.init)
    }

    private static func binaryPlist(_ dictionary: [String: Any]) throws -> [UInt8] {
        [UInt8](try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0))
    }
}
