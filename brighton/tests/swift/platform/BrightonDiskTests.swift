import Foundation
import XCTest
@testable import BrightonEngine

final class BrightonDiskTests: XCTestCase {
    private var directory: URL!
    private var disk: URL { directory.appendingPathComponent("disk.hfs") }
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private func sparse(_ bytes: UInt64) throws {
        XCTAssertTrue(FileManager.default.createFile(atPath: disk.path, contents: nil))
        let file = try FileHandle(forWritingTo: disk)
        try file.truncate(atOffset: bytes); try file.close()
    }
    private func cpu() throws -> ARMv7CPU {
        let cpu = ARMv7CPU(memory: FlatPhysicalMemory(length: 8 << 20, baseAddress: 0x40000000))
        cpu.linearMap = (0x80000000, 0x40000000, 8 << 20)
        for base: UInt32 in [0x800, 0xC00] {
            for section: UInt32 in 0..<8 {
                try cpu.memory.writeWord32(0x40000000 + (section << 20) | 0xC02,
                                           at: 0x40010000 + (base + section) * 4)
            }
        }
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 2, crm: 0, opc2: 0, value: 0x40010000)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 3, crm: 0, opc2: 0, value: 3)
        cpu.cp15.write(coprocessor: 15, opc1: 0, crn: 1, crm: 0, opc2: 0, value: 1)
        return cpu
    }
    func testSparseDiskTransfersAboveFourGiBAndAtLastSector() throws {
        try sparse(BrightonBlockDisk.maximumBytes)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
        defer { buffer.deallocate() }
        let backend = try BrightonBlockDisk(url: disk, persistent: true)
        for offset: UInt64 in [0, (4 << 30) + 512, (8 << 30) + 512, BrightonBlockDisk.maximumBytes - 512] {
            buffer.initializeMemory(as: UInt8.self, repeating: 0x5A, count: 512)
            try backend.transfer(offset: offset, buffer: buffer, count: 512, reading: false)
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 512)
            try backend.transfer(offset: offset, buffer: buffer, count: 512, reading: true)
            XCTAssertEqual(Array(UnsafeRawBufferPointer(start: buffer, count: 512)), [UInt8](repeating: 0x5A, count: 512))
        }
        XCTAssertThrowsError(try backend.transfer(offset: BrightonBlockDisk.maximumBytes, buffer: buffer, count: 1, reading: false))
        XCTAssertThrowsError(try backend.transfer(offset: UInt64.max, buffer: buffer, count: 1, reading: true))
        try backend.flush()
        let file = try FileHandle(forReadingFrom: disk)
        try file.seek(toOffset: BrightonBlockDisk.maximumBytes - 512)
        XCTAssertEqual(try file.read(upToCount: 1), Data([0x5A])); try file.close()
    }
    func testPrivateDiskChangesAreDiscardedAndUnsafeFilesRejected() throws {
        try sparse(4096)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
        defer { buffer.deallocate() }
        buffer.storeBytes(of: UInt8(0xAA), as: UInt8.self)
        do {
            let backend = try BrightonBlockDisk(url: disk, persistent: false)
            try backend.transfer(offset: 0, buffer: buffer, count: 1, reading: false)
            try backend.flush()
        }
        XCTAssertEqual(try Data(contentsOf: disk)[0], 0)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disk)
        XCTAssertThrowsError(try BrightonBlockDisk(url: link, persistent: true))
        try sparse(BrightonBlockDisk.maximumBytes + 512)
        XCTAssertThrowsError(try BrightonBlockDisk(url: disk, persistent: true))
    }

    func testPersistentDiskWithUnicodeFileNameCanBeReopened() throws {
        let url = directory.appendingPathComponent("гостевой диск.hfs")
        try Data(repeating: 0, count: 512).write(to: url)
        var byte: UInt8 = 0xA5
        do {
            let backend = try BrightonBlockDisk(url: url, persistent: true)
            try withUnsafeMutablePointer(to: &byte) {
                try backend.transfer(offset: 511, buffer: $0, count: 1, reading: false)
            }
            try backend.flush()
        }
        let reopened = try BrightonBlockDisk(url: url, persistent: false)
        byte = 0
        try withUnsafeMutablePointer(to: &byte) {
            try reopened.transfer(offset: 511, buffer: $0, count: 1, reading: true)
        }
        XCTAssertEqual(byte, 0xA5)
    }
    private func place(_ value: UInt32, in slot: BrightonBlockDisk.Profile.Slot, _ cpu: ARMv7CPU) throws {
        switch slot {
        case .register(let index): cpu.registers[index] = value
        case .stack(let offset): try cpu.writeData(value, cpu.registers.sp + offset, width: 4)
        }
    }
    func testEntryKeepsTheBufferWhereTheKernelReadsItAndRefusesOtherDevices() throws {
        for profile in BrightonBlockDisk.Profile.all {
            try sparse(4096)
            let backend = try BrightonBlockDisk(url: disk, persistent: false, profile: profile), cpu = try cpu()
            cpu.registers.sp = 0x80600000
            cpu.registers[5] = 0; cpu.registers[profile.entryBuffer] = 0x80500000
            XCTAssertTrue(try backend.handle(profile.entry, cpu: cpu), profile.name)
            XCTAssertEqual(cpu.registers.pc, profile.entryResume, profile.name)
            switch profile.entryKeep {
            case .register(let index): XCTAssertEqual(cpu.registers[index], 0x80500000, profile.name)
            case .stack(let offset): XCTAssertEqual(try cpu.readData(cpu.registers.sp + offset, width: 4), 0x80500000, profile.name)
            }
            try cpu.writeData(0x02000001, 0x80500038, width: 4)
            XCTAssertThrowsError(try backend.handle(profile.entry, cpu: cpu), profile.name)
            XCTAssertFalse(try backend.handle(0x80001000, cpu: cpu))
        }
    }
    func testBlockIoRetains64BitOffsetsAndErrorResiduals() throws {
        for profile in BrightonBlockDisk.Profile.all {
            try sparse(BrightonBlockDisk.maximumBytes)
            let backend = try BrightonBlockDisk(url: disk, persistent: true, profile: profile), cpu = try cpu()
            let buffer: UInt32 = 0x80500000, data: UInt32 = 0x80501FFC
            cpu.registers.sp = 0x80600000
            try place(buffer, in: profile.transferBuffer, cpu)
            try cpu.writeData(512, profile.sectorSize, width: 4)
            try cpu.writeData(8, buffer + 0x30, width: 4)
            let block = UInt32((8 << 30) / 512)
            try cpu.writeData(block, buffer + 0x48, width: 4)
            try cpu.writeData(data, cpu.registers.sp + profile.abi.mappedBuffer, width: 4)
            try cpu.writeData(0x12345678, data, width: 4)
            try cpu.writeData(0xABCDEF01, data + 4, width: 4)
            XCTAssertTrue(try backend.handle(profile.transfer, cpu: cpu))
            XCTAssertEqual(cpu.registers.pc, profile.transferResume, profile.name)
            XCTAssertEqual(cpu.registers[profile.abi.completionBuffer], buffer, profile.name)
            XCTAssertEqual(try cpu.readData(buffer + 0x34, width: 4), 0)
            try cpu.writeData(1, buffer + 0x20, width: 4)
            try cpu.writeData(0, data, width: 4)
            try backend.handle(profile.transfer, cpu: cpu)
            XCTAssertEqual(try cpu.readData(data, width: 4), 0x12345678, profile.name)
            XCTAssertEqual(try cpu.readData(data + 4, width: 4), 0xABCDEF01, profile.name)
            try cpu.writeData(UInt32((16 << 30) / 512 + 1), buffer + 0x48, width: 4)
            try backend.handle(profile.transfer, cpu: cpu)
            XCTAssertEqual(try cpu.readData(buffer + 0x28, width: 4), 22)
            XCTAssertEqual(try cpu.readData(buffer + 0x34, width: 4), 8)
            XCTAssertNotEqual(try cpu.readData(buffer + 0x20, width: 4) & 0x80000, 0)
            try backend.handle(profile.completion, cpu: cpu)
            XCTAssertEqual(cpu.registers.pc, profile.completionResume, profile.name)
            XCTAssertEqual(try cpu.readData(buffer + 0x34, width: 4), 8)
            try FileManager.default.removeItem(at: disk)
        }
    }
    func testCapacityIoctlUsesFullDiskAndRetainsIOSAuthorizationPath() throws {
        for profile in BrightonBlockDisk.Profile.all {
            try sparse(BrightonBlockDisk.maximumBytes)
            let backend = try BrightonBlockDisk(url: disk, persistent: true, profile: profile), cpu = try cpu()
            try cpu.writeData(512, profile.sectorSize, width: 4)
            cpu.registers[profile.abi.capacityData] = 0x80500000; cpu.registers[5] = 0
            cpu.registers[profile.abi.capacityCommand] = 0x40086419
            try backend.handle(profile.capacity, cpu: cpu)
            XCTAssertEqual(try cpu.readData(cpu.registers[profile.abi.capacityData], width: 4), 33554432, profile.name)
            XCTAssertEqual(try cpu.readData(cpu.registers[profile.abi.capacityData] + 4, width: 4), 0)
            XCTAssertEqual(cpu.registers.pc, profile.capacityReturn)
            cpu.registers[profile.abi.capacityCommand] = 0x40046418
            try backend.handle(profile.capacity, cpu: cpu)
            XCTAssertEqual(cpu.registers[profile.abi.compareRegister], profile.abi.compareValue)
            XCTAssertEqual(cpu.registers.pc, profile.capacityResume)
            try FileManager.default.removeItem(at: disk)
        }
    }
    func testRawDiskUsesBoundedScratchAndCommitsOnlyMovedBytes() throws {
        for profile in BrightonBlockDisk.Profile.all {
            try sparse(1 << 30)
            let backend = try BrightonBlockDisk(url: disk, persistent: true, profile: profile), cpu = try cpu()
            backend.setScratch(0x40400000)
            let uio: UInt32 = 0x80500000
            cpu.registers[profile.abi.rawUIO] = uio; cpu.registers[profile.abi.rawSegment] = 5
            try cpu.writeData(7, uio + 16, width: 4)
            try cpu.writeData(1, uio + 20, width: 4)
            try cpu.writeData(65540, uio + 24, width: 4)
            // the word after the residual is another field of the uio
            try cpu.writeData(0xDEAD_BEEF, uio + 28, width: 4)
            try backend.handle(profile.rawStart, cpu: cpu)
            XCTAssertEqual(cpu.registers[0], uio)
            XCTAssertEqual(cpu.registers[10], profile.abi.kernelVirtualBase + 0x400000)
            XCTAssertEqual(cpu.registers.pc, profile.rawStartResume)
            XCTAssertEqual(try cpu.readData(uio + 16, width: 4), 5)
            try backend.handle(profile.rawLength, cpu: cpu)
            XCTAssertEqual(cpu.registers[2], 65536)
            XCTAssertEqual(cpu.registers.pc, profile.rawLengthResume)
            try cpu.writeData(0x11223344, cpu.registers[10], width: 4)
            try cpu.writeData(65536, uio + 8, width: 4)
            try cpu.writeData(4, uio + 24, width: 4)
            cpu.registers[0] = 0
            try backend.handle(profile.rawFinish, cpu: cpu)
            XCTAssertEqual(cpu.registers.pc, profile.rawStart)
            try backend.handle(profile.rawStart, cpu: cpu)
            try backend.handle(profile.rawLength, cpu: cpu)
            XCTAssertEqual(cpu.registers[2], 4)
            try cpu.writeData(0x55667788, cpu.registers[10], width: 4)
            try cpu.writeData(0, uio + 24, width: 4)
            cpu.registers[0] = 0
            try backend.handle(profile.rawFinish, cpu: cpu)
            XCTAssertEqual(cpu.registers.pc, profile.rawFinishResume)
            XCTAssertEqual(try cpu.readData(uio + 16, width: 4), 5)
            let file = try FileHandle(forReadingFrom: disk)
            XCTAssertEqual(try file.read(upToCount: 4), Data([0x44,0x33,0x22,0x11]))
            try file.seek(toOffset: 65536)
            XCTAssertEqual(try file.read(upToCount: 4), Data([0x88,0x77,0x66,0x55])); try file.close()
            try FileManager.default.removeItem(at: disk)
        }
    }
    func testRawIoPassesKernelVirtualScratchForUserAndSystemRequests() throws {
        for profile in BrightonBlockDisk.Profile.all {
            try sparse(4096)
            let backend = try BrightonBlockDisk(url: disk, persistent: false, profile: profile), cpu = try cpu()
            backend.setScratch(0x40400000)
            let uio: UInt32 = 0x80500000
            for segment: UInt32 in [0, 2, 5, 8, 11] {
                cpu.registers[profile.abi.rawUIO] = uio; cpu.registers[profile.abi.rawSegment] = segment
                try cpu.writeData(7, uio + 16, width: 4)
                try cpu.writeData(0, uio + 8, width: 4)
                try cpu.writeData(4, uio + 24, width: 4)
                try backend.handle(profile.rawStart, cpu: cpu)
                XCTAssertEqual(cpu.registers[10], profile.abi.kernelVirtualBase + 0x400000)
                XCTAssertEqual(try cpu.translatedAddress(cpu.registers[10], access: .read), 0x40400000)
                XCTAssertEqual(try cpu.readData(uio + 16, width: 4), segment)
                try cpu.writeData(0, uio + 24, width: 4)
                cpu.registers[0] = 0
                try backend.handle(profile.rawFinish, cpu: cpu)
                XCTAssertEqual(try cpu.readData(uio + 16, width: 4), segment)
            }
            try FileManager.default.removeItem(at: disk)
        }
    }
    /// the kernels themselves, from the paths of the two prepared firmwares
    func testEachFirmwareKernelSelectsItsOwnProfile() throws {
        let environment = ProcessInfo.processInfo.environment
        let kernels = [("BRIGHTON_KERNEL_10B500", "10B500"), ("BRIGHTON_KERNEL_9B206", "9B206"), ("BRIGHTON_KERNEL_7C145", "7C145")]
        var checked = 0
        for (variable, name) in kernels {
            guard let path = environment[variable] else { continue }
            let kernel = try Data(contentsOf: URL(fileURLWithPath: path))
            XCTAssertEqual(BrightonBlockDisk.profile(for: kernel)?.name, name)
            // one flipped byte inside a signed instruction refuses the kernel
            var broken = kernel
            let profile = try XCTUnwrap(BrightonBlockDisk.profile(for: kernel))
            let segment = try XCTUnwrap(Self.fileOffset(of: profile.transfer, in: kernel))
            broken[segment] ^= 0xFF
            XCTAssertNil(BrightonBlockDisk.profile(for: broken))
            checked += 1
        }
        if checked == 0 { throw XCTSkip("set BRIGHTON_KERNEL_10B500 and BRIGHTON_KERNEL_9B206 to the prepared kernel.macho files") }
        XCTAssertNil(BrightonBlockDisk.profile(for: Data(count: 64)))
    }
    private static func fileOffset(of address: UInt32, in kernel: Data) -> Int? {
        var cursor = 28
        for _ in 0..<kernel.readUInt32LE(at: 16) {
            let length = Int(kernel.readUInt32LE(at: cursor + 4))
            if kernel.readUInt32LE(at: cursor) == 1 {
                let base = kernel.readUInt32LE(at: cursor + 24), span = kernel.readUInt32LE(at: cursor + 28)
                if address >= base, address - base < span { return Int(kernel.readUInt32LE(at: cursor + 32)) + Int(address - base) }
            }
            cursor += length
        }
        return nil
    }
    private func hfsFixture() throws {
        let template = BTreeHeader(nodeSize: 512, maxKeyLength: 255, clumpSize: 4096,
                                   btreeType: 0, keyCompareType: 0xBC, attributes: 6)
        var records: [HFSPlusCatalogRecord] = []
        for (id, parent, name) in [(UInt32(2),UInt32(1),"disk"), (3,2,"private"), (4,3,"etc")] {
            var bytes = [UInt8](repeating: 0, count: 88)
            bytes.putBE16(1, at: 0); bytes.putBE32(id, at: 8); bytes.putBE16(0o40755, at: 42)
            let record = HFSPlusCatalogRecord(parentID: parent, name: Array(name.utf16), data: bytes)
            records.append(record); records.append(.thread(for: record))
        }
        var bytes = [UInt8](repeating: 0, count: 248)
        bytes.putBE16(2, at: 0); bytes.putBE32(5, at: 8); bytes.putBE16(0o100644, at: 42)
        HFSPlusForkData.contiguous(logicalSize: 4, startBlock: 20, blockCount: 1).write(into: &bytes, at: 88)
        HFSPlusForkData.contiguous(logicalSize: 4, startBlock: 21, blockCount: 1).write(into: &bytes, at: 168)
        let file = HFSPlusCatalogRecord(parentID: 4, name: Array("fstab".utf16), data: bytes)
        records.append(file); records.append(.thread(for: file))
        records.sort(by: HFSPlusCatalogRecord.areInIncreasingOrder)
        let catalog = try BTreeBuilder.build(records: records.map { BTreeRecord(key: $0.key, data: $0.data) }, header: template, totalNodes: 8)
        let extents = try BTreeBuilder.build(records: [], header: template, totalNodes: 8)
        var image = [UInt8](repeating: 0, count: 64 * 512)
        var header = [UInt8](repeating: 0, count: 512)
        header.putBE16(0x4858, at: 0); header.putBE16(5, at: 2)
        header.putBE32(512, at: 40); header.putBE32(64, at: 44); header.putBE32(20, at: 48); header.putBE32(32, at: 64)
        HFSPlusForkData.contiguous(logicalSize: 4096, startBlock: 4, blockCount: 8).write(into: &header, at: 272)
        HFSPlusForkData.contiguous(logicalSize: 4096, startBlock: 12, blockCount: 8).write(into: &header, at: 192)
        image.replaceSubrange(1024..<1536, with: header)
        image.replaceSubrange(2048..<6144, with: catalog)
        image.replaceSubrange(6144..<10240, with: extents)
        image.replaceSubrange(10240..<10244, with: [1,2,3,4])
        image.replaceSubrange(10752..<10756, with: [5,6,7,8])
        try Data(image).write(to: disk)
    }
    func testCydiaInstallationSelectsEverySupportedFirmwareAndPreservesOptions() throws {
        let stage = directory.appendingPathComponent("cydia-stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let script = Array("#!/bin/bash\n".utf8)
        try Data(script).write(to: stage.appendingPathComponent("blob-0"))
        let manifest = """
        [{"path":"/usr/libexec/brighton-cydia/bootstrap","kind":"file","source":"blob-0","size":\(script.count),"mode":493,"owner":0,"group":0}]
        """
        try Data(manifest.utf8).write(to: stage.appendingPathComponent("manifest.json"))
        let profiles: [(String, BrightonGuestServices.Firmware)] = [("7C145", .ios3), ("9B206", .ios5), ("10B500", .ios6)]
        for (build, firmware) in profiles {
            try hfsFixture()
            let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            for path in ["/System", "/System/Library", "/System/Library/CoreServices", "/System/Library/LaunchDaemons",
                         "/usr", "/usr/bin", "/usr/sbin", "/usr/libexec", "/private/var", "/private/var/lib", "/private/var/lib/dpkg",
                         "/private/var/mobile", "/private/var/mobile/Library", "/private/var/mobile/Library/Preferences"] {
                try builder.addFolder(path, owner: 0, group: 0, mode: 0o755)
            }
            let version = try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .binary, options: 0)
            try builder.installFile("/System/Library/CoreServices/SystemVersion.plist", contents: Array(version), owner: 0, group: 0, mode: 0o644)
            let initial = BrightonDiskOptions.network | BrightonDiskOptions.fastBoot
            try BrightonDiskOptions.write(flags: initial, timeZone: "Asia/Novosibirsk", in: builder)
            try builder.write(to: disk, freeSpace: 8 << 20, maximumVolumeBytes: 128 << 20)
            let editor = try BrightonDiskEditor(disk: disk)
            XCTAssertTrue(try editor.installCydia(stage: stage), build)
            XCTAssertTrue(try editor.commit(), build)
            let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            XCTAssertTrue(try BrightonSSHBootstrap.isInstalled(in: result, firmware: firmware), build)
            XCTAssertTrue(try BrightonCtlBootstrap.isInstalled(in: result, firmware: firmware), build)
            XCTAssertTrue(try BrightonAptMethods.isInstalled(in: result, firmware: firmware), build)
            XCTAssertEqual(try BrightonDiskOptions.flags(in: result), initial | BrightonDiskOptions.cydia)
            XCTAssertEqual(BrightonDiskOptions.timeZone(in: result), "Asia/Novosibirsk")
            XCTAssertEqual(try result.contents(of: "/private/etc/fstab"), [1, 2, 3, 4])
            let again = try BrightonDiskEditor(disk: disk)
            XCTAssertFalse(try again.installCydia(stage: stage), build)
            XCTAssertFalse(try again.commit(), build)
        }
    }

    func testDiskEditKeepsCatalogBlocksThatOnlyExistInTheJournal() throws {
        try hfsFixture()
        var image = Array(try Data(contentsOf: disk))
        let catalog = Array(image[2048..<6144])
        image += [UInt8](repeating: 0, count: 65536 - image.count)
        image.replaceSubrange(2048..<6144, with: repeatElement(UInt8(0), count: 4096))
        image.putBE32(HFSPlusVolumeHeader.journaledAttribute, at: 1028)
        image.putBE32(30, at: 1036)
        image.putBE32(65536, at: 1068)
        image.putBE32(65500, at: 1072)
        image.putBE32(1, at: 15360)
        image.putBE64(16384, at: 15396)
        image.putBE64(8192, at: 15404)
        let header = 16384, list = 16896, payload = 17408
        image.putBE32(0x4A4E4C78, at: header)
        image.putBE32(0x12345678, at: header + 4)
        image.putBE64(512, at: header + 8)
        image.putBE64(5120, at: header + 16)
        image.putBE64(8192, at: header + 24)
        image.putBE32(512, at: header + 32)
        image.putBE32(512, at: header + 40)
        image.putBE32(HFSPlusJournal.checksum(Array(image[header..<header + 44])), at: header + 36)
        image.putBE16(31, at: list)
        image.putBE16(2, at: list + 2)
        image.putBE32(4608, at: list + 4)
        image.putBE32(3, at: list + 12)
        image.putBE32(1, at: list + 28)
        image.putBE64(4, at: list + 32)
        image.putBE32(4096, at: list + 40)
        image.putBE32(HFSPlusJournal.checksum(catalog), at: list + 44)
        image.putBE32(HFSPlusJournal.checksum(Array(image[list..<list + 32])), at: list + 8)
        image.replaceSubrange(payload..<payload + 4096, with: catalog)
        try Data(image).write(to: disk)
        let file = try FileHandle(forWritingTo: disk)
        try file.truncate(atOffset: 32 << 20)
        try file.close()
        let editor = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try editor.read("/private/etc/fstab"), [1, 2, 3, 4])
        let source = directory.appendingPathComponent("added.txt")
        try Data("saved after interrupted boot".utf8).write(to: source)
        try editor.put(source, kind: .file, name: "added.txt")
        XCTAssertTrue(try editor.commit())
        let reopened = try BrightonDiskEditor(disk: disk)
        XCTAssertEqual(try reopened.read("/private/etc/fstab"), [1, 2, 3, 4])
        XCTAssertEqual(try reopened.read(BrightonDiskEditor.filesFolder + "/added.txt"), Array("saved after interrupted boot".utf8))
    }

    func testResizeToSixteenGiBAndShrinkPreservesForksAndBackup() throws {
        try hfsFixture()
        let original = try Data(contentsOf: disk)
        try BrightonDiskResize.resize(disk, bytes: 16 << 30)
        let volume = try HFSPlusVolume(source: FileVolumeSource(url: disk))
        let builder = try RootFilesystemBuilder(volume: volume)
        XCTAssertEqual(UInt64(volume.header.totalBlocks) * UInt64(volume.blockSize), 16 << 30)
        XCTAssertEqual(try builder.contents(of: "/private/etc/fstab"), [1,2,3,4])
        let record = try XCTUnwrap(try volume.catalogRecords().first { $0.catalogNodeID == 5 && $0.isFile })
        XCTAssertEqual(try volume.readWholeFork(record.resourceFork, fileID: 5, forkType: 0xFF), [5,6,7,8])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("disk.previous.hfs")), original)
        try BrightonDiskResize.resize(disk, bytes: 1 << 30)
        let shrunk = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertEqual(try shrunk.contents(of: "/private/etc/fstab"), [1,2,3,4])
        XCTAssertEqual(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, 1 << 30)
    }
    func testInvalidResizeLeavesOriginalAndNoTemporaryFiles() throws {
        try hfsFixture()
        let before = try Data(contentsOf: disk)
        for size: UInt64 in [0, (1 << 30) - 1, (16 << 30) + 1] {
            XCTAssertThrowsError(try BrightonDiskResize.resize(disk, bytes: size))
            XCTAssertEqual(try Data(contentsOf: disk), before)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["disk.hfs"])
        XCTAssertThrowsError(try BrightonDiskOptions(bytes: 1 << 30, flags: 256))
        // bit 128 of earlier builds still opens
        XCTAssertEqual(try BrightonDiskOptions(bytes: 1 << 30, flags: 128).flags, 0, "the retired gl bit is accepted and dropped")
    }
    func testOptionMarkerKeepsCertificatesAndNameDisabledDuringRepair() throws {
        try hfsFixture()
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let plist = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": 0], format: .binary, options: 0)
        try builder.installFile(BrightonDiskOptions.path, contents: Array(plist), owner: 0, group: 0, mode: 0o644)
        let rebuilt = directory.appendingPathComponent("rebuilt.hfs")
        try builder.write(to: rebuilt, freeSpace: 16 << 20)
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: rebuilt, to: disk)
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk))
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertEqual(try BrightonDiskOptions.flags(in: result), 0)
        XCTAssertFalse(result.contains("/usr/libexec/brighton_trust"))
    }

    func testAptConfigurationCreatesTheFoldersAFreshRootLacks() throws {
        try hfsFixture()
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertFalse(builder.contains("/private/etc/apt"))
        try BrightonCydiaBootstrap.configureAPT(in: builder)
        XCTAssertTrue(builder.isFolder(at: "/private/etc/apt"))
        XCTAssertTrue(builder.isFolder(at: "/private/etc/apt/apt.conf.d"))
        XCTAssertEqual(try builder.contents(of: BrightonCydiaBootstrap.aptConfigurationPath), BrightonCydiaBootstrap.aptConfiguration)
        // folders the ios own packages already made are left alone
        try BrightonCydiaBootstrap.configureAPT(in: builder)
        XCTAssertEqual(try builder.contents(of: BrightonCydiaBootstrap.aptConfigurationPath), BrightonCydiaBootstrap.aptConfiguration)
    }

    func testIPadCydiaFreesDictionariesOnlyOnADiskTooSmallForIt() throws {
        try hfsFixture()
        func builder() throws -> RootFilesystemBuilder {
            let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            for path in ["/Library", "/Library/Dictionaries"] + RootFilesystemRecipe.ipadSpareDictionaries.map({ "/Library/Dictionaries/" + $0 }) {
                try builder.addFolder(path, owner: 0, group: 0, mode: 0o755)
            }
            return builder
        }
        func present(_ builder: RootFilesystemBuilder) -> Int {
            RootFilesystemRecipe.ipadSpareDictionaries.filter { builder.contains("/Library/Dictionaries/" + $0) }.count
        }
        let roomy = try builder()
        XCTAssertFalse(try RootFilesystemRecipe.makeRoomForCydiaIOS5(in: roomy, capacity: 2 << 30))
        XCTAssertEqual(present(roomy), 3)
        let tight = try builder()
        XCTAssertTrue(try RootFilesystemRecipe.makeRoomForCydiaIOS5(in: tight, capacity: RootFilesystemRecipe.cydiaIOS5Room))
        XCTAssertEqual(present(tight), 0)
        XCTAssertFalse(try RootFilesystemRecipe.makeRoomForCydiaIOS5(in: tight, capacity: RootFilesystemRecipe.cydiaIOS5Room))
    }

    func testSubstrateLaunchdDirectiveMovesToTheTwoLaunchJobsOnly() {
        let exact = BrightonSubstrateBootstrap.launcherLine
        XCTAssertNil(BrightonSubstrateBootstrap.remainingLaunchdConf(exact + "\n"))
        XCTAssertEqual(BrightonSubstrateBootstrap.remainingLaunchdConf("setenv FOO bar\n" + exact + "\nsetenv BAZ qux\n"),
                       "setenv FOO bar\nsetenv BAZ qux\n")
        let custom = "bsexec .. /usr/bin/cynject 1 /tmp/other.dylib\n"
        XCTAssertEqual(BrightonSubstrateBootstrap.remainingLaunchdConf(custom), custom)
        XCTAssertEqual(BrightonSubstrateBootstrap.injection(nil), BrightonSubstrateBootstrap.library)
        XCTAssertEqual(BrightonSubstrateBootstrap.injection("/usr/lib/a.dylib"), "/usr/lib/a.dylib:" + BrightonSubstrateBootstrap.library)
        XCTAssertEqual(BrightonSubstrateBootstrap.injection(BrightonSubstrateBootstrap.library + ":/usr/lib/a.dylib"),
                       BrightonSubstrateBootstrap.library + ":/usr/lib/a.dylib")
    }

    func testRepairMovesStockSubstrateInjectionOutOfLaunchdConf() throws {
        try hfsFixture()
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for path in ["/Library", "/Library/MobileSubstrate", "/Library/Frameworks", "/Library/Frameworks/CydiaSubstrate.framework",
                     "/Library/Frameworks/CydiaSubstrate.framework/Libraries", "/System", "/System/Library",
                     "/System/Library/LaunchDaemons", "/private", "/private/etc"] {
            try builder.addFolder(path, owner: 0, group: 0, mode: 0o755)
        }
        try builder.installFile(BrightonSubstrateBootstrap.framework, contents: [1], owner: 0, group: 0, mode: 0o755)
        try builder.installFile(BrightonSubstrateBootstrap.library, contents: [1], owner: 0, group: 0, mode: 0o755)
        try builder.installFile(BrightonSubstrateBootstrap.launchdConf, contents: Array((BrightonSubstrateBootstrap.launcherLine + "\n").utf8), owner: 0, group: 0, mode: 0o644)
        for (index, path) in BrightonSubstrateBootstrap.jobs.enumerated() {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["Label": "job\(index)", "EnvironmentVariables": ["KEEP": "yes"]], format: .xml, options: 0)
            try builder.installFile(path, contents: Array(plist), owner: 64, group: 64, mode: 0o644)
        }
        XCTAssertTrue(try BrightonSubstrateBootstrap.migrateIfNeeded(in: builder, firmware: .ios6))
        let rebuilt = directory.appendingPathComponent("rebuilt.hfs")
        try builder.write(to: rebuilt, freeSpace: 24 << 20)
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: rebuilt, to: disk)
        let checked = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertFalse(checked.contains(BrightonSubstrateBootstrap.launchdConf))
        for path in BrightonSubstrateBootstrap.jobs {
            let plist = try PropertyListSerialization.propertyList(from: Data(checked.contents(of: path)), format: nil) as? [String: Any]
            let environment = plist?["EnvironmentVariables"] as? [String: Any]
            XCTAssertEqual(environment?["KEEP"] as? String, "yes")
            XCTAssertEqual(environment?["DYLD_INSERT_LIBRARIES"] as? String, BrightonSubstrateBootstrap.library)
        }
        XCTAssertFalse(try BrightonSubstrateBootstrap.migrateIfNeeded(in: checked, firmware: .ios6))
        XCTAssertTrue(BrightonSubstrateBootstrap.migrated(in: checked, firmware: .ios6))
    }

    func testRepairTurnsOnHostGraphicsOnEveryDisk() throws {
        try checkGraphicsRepair(device: .iPodTouch4)
    }

    func testRepairTurnsOnIPadGraphicsWithoutInstallingIOS6Helpers() throws {
        try checkGraphicsRepair(device: .iPad1)
    }

    func testRepairTurnsOnIOS3SystemGraphics() throws {
        try checkGraphicsRepair(device: .iPodTouch3)
    }

    private func checkGraphicsRepair(device: BrightonDevice) throws {
        let jobPath = device != .iPodTouch4 ? "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist" : RootFilesystemRecipe.backboardPath
        func prepare(flags: UInt32) throws {
            try hfsFixture()
            let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
            for path in ["/System", "/System/Library", "/System/Library/LaunchDaemons", "/System/Library/CoreServices"] { try builder.addFolder(path, owner: 0, group: 0, mode: 0o755) }
            let job = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.apple.backboardd",
                "EnvironmentVariables": ["CA_NO_ACCEL": "1", "CA_ENABLE_OGL": "0"]], format: .binary, options: 0)
            try builder.installFile(jobPath, contents: Array(job), owner: 0, group: 0, mode: 0o644)
            if device != .iPodTouch4 {
                for path in ["/private/var", "/private/var/mobile", "/private/var/mobile/Library",
                             "/private/var/mobile/Library/Preferences", "/private/var/mobile/Library/Caches"] {
                    try builder.addFolder(path, owner: 501, group: 501, mode: 0o755)
                }
                try builder.addFolder("/Applications", owner: 0, group: 0, mode: 0o755)
                if device == .iPad1 {
                    try builder.addFolder("/Applications/Cydia.app", owner: 0, group: 0, mode: 0o755)
                    try builder.installFile("/Applications/Cydia.app/Cydia", contents: [1, 2, 3], owner: 0, group: 0, mode: 0o755)
                }
                let version = try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": device == .iPad1 ? "9B206" : "7C145"], format: .binary, options: 0)
                try builder.installFile("/System/Library/CoreServices/SystemVersion.plist", contents: Array(version), owner: 0, group: 0, mode: 0o644)
            }
            if device == .iPodTouch3 {
                try builder.addFolder("/usr", owner: 0, group: 0, mode: 0o755)
                try builder.addFolder("/usr/libexec", owner: 0, group: 0, mode: 0o755)
                let activation = RootFilesystemRecipe.lockdowndIOS3Activation
                var lockdownd = [UInt8](repeating: 0, count: activation.offset + activation.patched.count + 1)
                lockdownd.replaceSubrange(activation.offset..<activation.offset + activation.patched.count, with: activation.patched)
                try builder.installFile("/usr/libexec/lockdownd", contents: lockdownd, owner: 0, group: 0, mode: 0o755)
            }
            let marker = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": flags], format: .binary, options: 0)
            try builder.installFile(BrightonDiskOptions.path, contents: Array(marker), owner: 0, group: 0, mode: 0o644)
            let rebuilt = directory.appendingPathComponent("rebuilt.hfs")
            try builder.write(to: rebuilt, freeSpace: 24 << 20)
            try FileManager.default.removeItem(at: disk)
            try FileManager.default.moveItem(at: rebuilt, to: disk)
        }
        func graphics() throws -> Bool {
            try RootFilesystemRecipe.hardwareGraphics(in: RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk))))
        }
        try prepare(flags: device == .iPad1 ? BrightonDiskOptions.all : 0)
        XCTAssertFalse(try graphics())
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: device))
        XCTAssertTrue(try graphics())
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk, device: device))
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(result.contents(of: jobPath)), format: nil) as? [String: Any])
        if device == .iPad1 {
            XCTAssertEqual(try result.contents(of: "/Applications/Cydia.app/Cydia"), [1, 2, 3])
            XCTAssertTrue(result.contains("/.cydia_no_stash"))
            XCTAssertTrue(try BrightonAptMethods.isInstalled(in: result, firmware: .ios5))
            XCTAssertNoThrow(try BrightonIOS5Network.validate(result.contents(of: "/usr/libexec/brighton_trust"), library: false))
            XCTAssertNoThrow(try BrightonIOS5Network.validate(result.contents(of: BrightonCtlBootstrap.path), library: false))
            XCTAssertFalse(result.contains("/usr/libexec/brighton_sshd"))
        }
        XCTAssertEqual((plist["EnvironmentVariables"] as? [String: Any])?["CA_NO_ACCEL"] as? String, "1")
    }

    func testCydiaRepairDropsOnlyBinaryCachesAndPreservesIOSState() throws {
        try hfsFixture()
        let builder = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        for path in ["/Applications", "/Applications/Cydia.app", "/private/etc/apt", "/private/etc/apt/sources.list.d",
                     "/private/var", "/private/var/cache", "/private/var/cache/apt", "/private/var/lib", "/private/var/lib/dpkg",
                     "/private/var/mobile", "/private/var/mobile/Library", "/private/var/mobile/Library/Caches",
                     "/private/var/mobile/Library/Caches/com.saurik.Cydia", "/private/var/mobile/Library/Preferences"] {
            try builder.addFolder(path, owner: 0, group: 0, mode: 0o755)
        }
        let options = try PropertyListSerialization.data(fromPropertyList: ["version": 1, "flags": 0], format: .binary, options: 0)
        try builder.installFile(BrightonDiskOptions.path, contents: Array(options), owner: 0, group: 0, mode: 0o644)
        try builder.installFile("/Applications/Cydia.app/Cydia", contents: [0], owner: 0, group: 0, mode: 0o755)
        let state = ["/private/etc/apt/sources.list.d/cydia.list": "deb https://example.test/ ./\n",
                     "/private/var/lib/dpkg/status": "Package: custom-package\nStatus: install ok installed\n",
                     "/private/var/mobile/Library/Preferences/com.saurik.Cydia.plist": "user preferences",
                     "/private/var/mobile/Library/Caches/com.saurik.Cydia/repo_Packages": "Package: custom-package\n"]
        for (path, contents) in state {
            try builder.installFile(path, contents: Array(contents.utf8), owner: 501, group: 501, mode: 0o644)
        }
        for path in BrightonCydiaBootstrap.aptCachePaths {
            try builder.installFile(path, contents: [1, 2, 3], owner: 501, group: 501, mode: 0o644)
        }
        try builder.installSymbolicLink(BrightonCydiaBootstrap.aptCachePaths[0], target: "/private/var/lib/dpkg/status", owner: 0, group: 0)
        try builder.addFolder("/private/etc/apt/apt.conf.d", owner: 0, group: 0, mode: 0o755)
        try builder.installSymbolicLink(BrightonCydiaBootstrap.aptConfigurationPath, target: "/private/var/lib/dpkg/status", owner: 0, group: 0)
        let rebuilt = directory.appendingPathComponent("rebuilt.hfs")
        try builder.write(to: rebuilt, freeSpace: 24 << 20)
        try FileManager.default.removeItem(at: disk)
        try FileManager.default.moveItem(at: rebuilt, to: disk)
        let bytes = try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize
        XCTAssertTrue(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk))
        let result = try RootFilesystemBuilder(volume: HFSPlusVolume(source: FileVolumeSource(url: disk)))
        XCTAssertEqual(try result.contents(of: BrightonCydiaBootstrap.aptConfigurationPath), BrightonCydiaBootstrap.aptConfiguration)
        for path in BrightonCydiaBootstrap.aptCachePaths { XCTAssertFalse(result.contains(path), path) }
        for (path, contents) in state { XCTAssertEqual(try result.contents(of: path), Array(contents.utf8), path) }
        XCTAssertEqual(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes)
        XCTAssertFalse(try BrightonCydiaBootstrap.repairIfNeeded(rootFilesystem: disk))
        XCTAssertFalse(result.contains("/usr/libexec/brighton_trust"))
    }
}
