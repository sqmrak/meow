import Foundation
import BrightonHost

// the memory device of 10B500 and 9B206 truncates byte offsets at 4 GB and reserves the disk in RAM
// keep its buffer mapping and completion code, serve md0 from a host file instead
final class BrightonBlockDisk {
    static let maximumBytes = brighton_host_disk_maximum_size()
    static let scratchBytes = 1 << 20

    /// where the instructions of one kernel's `memdev.c` sit. both kernels are built from the same source, so the
    /// stops do the same work and only the addresses and the registers the compiler picked differ
    struct Profile {
        /// a value the kernel keeps in a register or in a stack slot of the function being served
        enum Slot { case register(Int), stack(UInt32) }

        struct ABI {
            var capacityCommand = 6, capacityData = 4, capacityResult = 8
            var compareRegister = 1
            var compareValue: UInt32 = 0x6417
            var mappedBuffer: UInt32 = 8
            var completionBuffer = 4
            var rawUIO = 4, rawSegment = 5, rawHigh = 8
            var kernelVirtualBase: UInt32 = 0x8000_0000
        }

        let name: String
        fileprivate let signatures: [(UInt32, [UInt8])]
        /// `mdev[0].mdSecsize`
        let sectorSize: UInt32
        /// `mdevioctl` at the `movw r1, #0x6417` that starts the command compare: r4 is the argument, r5 the
        /// minor and r6 the command, `capacityResume` is the instruction after it and `capacityReturn` the
        /// epilogue that returns r8
        let capacity: UInt32, capacityResume: UInt32, capacityReturn: UInt32
        /// `mdevstrategy` once the buf's count is read: `entryBuffer` holds the buf, `entryKeep` is where the code at
        /// `entryResume` (the `buf_map` call) reads it from
        let entry: UInt32, entryBuffer: Int, entryKeep: Slot, entryResume: UInt32
        /// the first instruction after `buf_map`, with the buf in `transferBuffer`, and the `buf_unmap` call that
        /// ends the strategy routine
        let transfer: UInt32, transferBuffer: Slot, transferResume: UInt32
        /// the `buf_seterror(bp, 0)` that would clear the error the transfer left, and the call after it
        let completion: UInt32, completionResume: UInt32
        /// `mdevrw`: the instruction that loads the uio into r0 for `uio_resid`, the one that moves the resid into
        /// the length of `uiomove64`, and the store that restores the uio's segment flag at the end
        let rawStart: UInt32, rawStartResume: UInt32
        let rawLength: UInt32, rawLengthResume: UInt32
        let rawFinish: UInt32, rawFinishResume: UInt32
        var abi = ABI()

        var stops: Set<UInt32> { [capacity, entry, transfer, completion, rawStart, rawLength, rawFinish] }

        /// 10B500, ios 6.1.6, the ipod touch 4
        static let ios6 = Profile(
            name: "10B500",
            signatures: [
                (0x80097474, [0xF0,0xB5,0x03,0xAF,0x2D,0xE9,0x00,0x05,0x20,0xF0,0x7F,0x40,0x0C,0x46,0x10,0x28]),
                (0x80097534, [0x46,0xF2,0x17,0x41,0x19,0x20,0xC4,0xF2,0x04,0x01,0x8E,0x42,0x1C,0xDC,0x46,0xF2]),
                (0x80097704, [0x05,0xEB,0xC5,0x00,0xA0,0x46,0x06,0xEB,0x80,0x04,0x06,0x46,0x40,0x46,0x05,0xF0]),
                (0x80097772, [0x60,0x68,0x43,0xF6,0x88,0x01,0xC0,0xF2,0x29,0x01,0x79,0x44,0x00,0x03,0x51,0xF8]),
                (0x80097908, [0x20,0x46,0x00,0x21,0x05,0xF0,0x7E,0xFA,0x20,0x46,0x05,0xF0,0x5F,0xFE,0x03,0xB0]),
                (0x8009D178, [0xD0,0xE9,0x12,0x01,0x70,0x47,0x00,0xBF,0xD0,0xE9,0x10,0x01,0x70,0x47,0x00,0xBF])
            ],
            sectorSize: 0x8032B018,
            capacity: 0x80097534, capacityResume: 0x80097538, capacityReturn: 0x800976B4,
            entry: 0x80097704, entryBuffer: 4, entryKeep: .register(8), entryResume: 0x80097758,
            transfer: 0x80097772, transferBuffer: .register(5), transferResume: 0x80097902,
            completion: 0x80097908, completionResume: 0x80097910,
            rawStart: 0x800974D2, rawStartResume: 0x800974D4,
            rawLength: 0x800974D8, rawLengthResume: 0x800974DA,
            rawFinish: 0x800974E4, rawFinishResume: 0x800974E6)

        /// 9B206, ios 5.1.1, the ipad. the buf is spilled to the stack where 10B500 keeps it in registers
        static let ios5 = Profile(
            name: "9B206",
            signatures: [
                (0x800884BC, [0xF0,0xB5,0x03,0xAF,0x2D,0xE9,0x00,0x05,0x0C,0x46,0x20,0xF0,0x7F,0x41,0x06,0x20]),
                (0x80088516, [0x20,0x46,0x22,0xF1,0xDA,0xF9,0x41,0x46,0x23,0x46,0x02,0x46,0x50,0x46,0x22,0xF1]),
                (0x80088520, [0x02,0x46,0x50,0x46,0x22,0xF1,0x1E,0xF9,0x25,0x61,0xBD,0xE8,0x00,0x05,0xF0,0xBD]),
                (0x80088528, [0x25,0x61,0xBD,0xE8,0x00,0x05,0xF0,0xBD,0x2C,0x36,0x2E,0x80,0x80,0xB5,0x6F,0x46]),
                (0x8008854C, [0xF0,0xB5,0x03,0xAF,0x4D,0xF8,0x04,0x8D,0x20,0xF0,0x7F,0x45,0x14,0x46,0x0E,0x46]),
                (0x80088574, [0x46,0xF2,0x17,0x41,0x19,0x20,0xC4,0xF2,0x04,0x01,0x8E,0x42,0x18,0xDC,0x46,0xF2]),
                (0x80088688, [0xF0,0xB5,0x03,0xAF,0x2D,0xE9,0x00,0x0D,0x83,0xB0,0x01,0x46,0xDF,0xF8,0x0C,0x82]),
                (0x800886D8, [0x01,0x96,0x30,0x46,0x25,0x46,0x05,0xF0,0xB7,0xFD,0x21,0x69,0xA1,0xFB,0x00,0x60]),
                (0x80088730, [0x64,0x68,0x58,0xF8,0x2A,0x50,0x01,0x98,0x05,0xF0,0xC0,0xFB,0x22,0x03,0xDB,0xF8]),
                (0x8008888E, [0x20,0x46,0x00,0x21,0x05,0xF0,0x33,0xFB,0x20,0x46,0x05,0xF0,0x10,0xFF,0x03,0xB0]),
                (0x8008E250, [0xD0,0xE9,0x12,0x01,0x70,0x47,0x00,0xBF,0xD0,0xE9,0x10,0x01,0x70,0x47,0x00,0xBF])
            ],
            sectorSize: 0x802E363C,
            capacity: 0x80088574, capacityResume: 0x80088578, capacityReturn: 0x8008867C,
            entry: 0x800886D8, entryBuffer: 6, entryKeep: .stack(4), entryResume: 0x8008871E,
            transfer: 0x80088730, transferBuffer: .stack(4), transferResume: 0x80088888,
            completion: 0x8008888E, completionResume: 0x80088896,
            rawStart: 0x80088516, rawStartResume: 0x80088518,
            rawLength: 0x80088520, rawLengthResume: 0x80088522,
            rawFinish: 0x80088528, rawFinishResume: 0x8008852A)

        // 7C145 bcopy_phys only addresses linear DRAM, so external disk pages cannot back md0
        static let ios3 = Profile(
            name: "7C145",
            signatures: [
                (0xC00720BA, [0x35,0x4B,0x9C,0x42,0x2C,0xD0,0x0B,0xD9,0x34,0x4B,0x9C,0x42,0x28,0xD0,0x27,0xD3]),
                (0xC00722C0, [0x01,0x46,0x40,0x46,0x05,0xF0,0x4E,0xFB,0x40,0x46,0x05,0xF0,0xA9,0xFB,0xD4,0xF8]),
                (0xC007230A, [0x40,0x46,0x03,0xA9,0x05,0xF0,0x03,0xFF,0x00,0x28,0x40,0xF0,0xE8,0x80,0x78,0x4B]),
                (0xC0072318, [0x78,0x4B,0x61,0x68,0xAA,0x46,0x4F,0xF0,0x00,0x0B,0xF0,0x58,0x0B,0x03,0x02,0x03]),
                (0xC00724BE, [0x40,0x46,0x05,0xF0,0x50,0xFE,0x40,0x46,0x00,0x21,0x05,0xF0,0x4C,0xFA,0x40,0x46]),
                (0xC00724C4, [0x40,0x46,0x00,0x21,0x05,0xF0,0x4C,0xFA,0x40,0x46,0x06,0xF0,0xF1,0xFD,0xED,0xE6]),
                (0xC0072236, [0x30,0x46,0xB1,0xF0,0x88,0xFD,0x29,0x03,0x41,0xEA,0x14,0x51,0x33,0x46,0x02,0x46]),
                (0xC0072244, [0x02,0x46,0x20,0x03,0x1A,0xEB,0x00,0x0A,0x4B,0xEB,0x01,0x0B,0x50,0x46,0x59,0x46]),
                (0xC0072258, [0xC6,0xF8,0x10,0x80,0xBD,0xE8,0x00,0x0D,0xF0,0xBD,0x06,0x20,0xFA,0xE7,0x07,0x23]),
                (0xC00778EC, [0x81,0x62,0x21,0xB1,0x03,0x6A,0x43,0xF4,0x00,0x23,0x03,0x62,0x70,0x47,0x03,0x6A]),
                (0xC0077950, [0x00,0x6B,0x70,0x47,0x01,0x63,0x70,0x47,0xC0,0x6A,0x70,0x47,0xC1,0x62,0x70,0x47]),
                (0xC0077A20, [0x00,0xF1,0x48,0x00,0x03,0xC8,0x70,0x47,0x00,0xF1,0x40,0x00,0x03,0xC8,0x70,0x47]),
                (0xC0123D4C, [0x00,0xB1,0x80,0x69,0x70,0x47,0x00,0xBF,0x00,0xB1,0x81,0x61,0x70,0x47,0x00,0xBF])
            ],
            sectorSize: 0xC022643C,
            capacity: 0xC00720BA, capacityResume: 0xC00720BC, capacityReturn: 0xC00720A6,
            entry: 0xC00722C0, entryBuffer: 8, entryKeep: .register(8), entryResume: 0xC007230A,
            transfer: 0xC0072318, transferBuffer: .register(8), transferResume: 0xC00724BE,
            completion: 0xC00724C4, completionResume: 0xC00724CC,
            rawStart: 0xC0072236, rawStartResume: 0xC0072238,
            rawLength: 0xC0072244, rawLengthResume: 0xC0072250,
            rawFinish: 0xC0072258, rawFinishResume: 0xC007225C,
            abi: ABI(capacityCommand: 4, capacityData: 8, capacityResult: 6,
                     compareRegister: 3, compareValue: 0x40086440, mappedBuffer: 12, completionBuffer: 8,
                     rawUIO: 6, rawSegment: 8, rawHigh: 11, kernelVirtualBase: 0xC000_0000))

        static let all = [ios6, ios5, ios3]
    }

    /// the profile whose instructions the kernel holds, nil for any other kernel
    static func profile(for kernel: Data) -> Profile? {
        guard kernel.count >= 28, kernel.readUInt32LE(at: 0) == 0xFEEDFACE else { return nil }
        var segments: [(UInt32, UInt32, UInt32)] = []
        var cursor = 28
        let commands = kernel.readUInt32LE(at: 16)
        guard commands <= 128 else { return nil }
        for _ in 0..<commands {
            guard cursor <= kernel.count - 8 else { return nil }
            let length = Int(kernel.readUInt32LE(at: cursor + 4))
            guard length >= 8, length <= kernel.count - cursor else { return nil }
            if kernel.readUInt32LE(at: cursor) == 1, length >= 56 {
                segments.append((kernel.readUInt32LE(at: cursor + 24), kernel.readUInt32LE(at: cursor + 32),
                                 kernel.readUInt32LE(at: cursor + 36)))
            }
            cursor += length
        }
        return Profile.all.first { profile in
            profile.signatures.allSatisfy { address, bytes in
                for (base, offset, size) in segments where address >= base {
                    let delta = UInt64(address - base), start = UInt64(offset) + delta
                    if delta + UInt64(bytes.count) <= UInt64(size), start + UInt64(bytes.count) <= UInt64(kernel.count) {
                        return Array(kernel[Int(start)..<Int(start) + bytes.count]) == bytes
                    }
                }
                return false
            }
        }
    }
    static func supports(_ kernel: Data) -> Bool { profile(for: kernel) != nil }

    let profile: Profile
    var stops: Set<UInt32> { profile.stops }
    let size: Int
    private var storage: BrightonHostDisk
    private var scratch: UInt32 = 0
    private struct RawTransfer {
        let slot: Int
        let offset: UInt64
        let count: Int
        let residual: UInt64
        let reading: Bool
    }
    private var raw: [UInt32: RawTransfer] = [:]

    init(url: URL, persistent: Bool, profile: Profile = .ios6) throws {
        var storage = BrightonHostDisk()
        var error: UInt32 = 0
        let status = url.path.withCString { brighton_host_disk_open($0, persistent, &storage, &error) }
        if status == BRIGHTON_HOST_DISK_INVALID {
            throw HFSPlusError.unsupported("disk must be a sector-aligned regular file, at most 16 GiB")
        }
        guard status == BRIGHTON_HOST_DISK_OK else { throw brightonHostError(error) }
        self.storage = storage
        self.size = storage.size
        self.profile = profile
    }
    deinit { brighton_host_disk_close(&storage) }

    func setScratch(_ address: UInt32) { scratch = address }
    func flush() throws {
        var error: UInt32 = 0
        if brighton_host_disk_flush(&storage, &error) != BRIGHTON_HOST_DISK_OK {
            throw brightonHostError(error)
        }
    }
    func transfer(offset: UInt64, buffer: UnsafeMutableRawPointer, count: Int, reading: Bool) throws {
        guard count >= 0, count <= Self.scratchBytes, offset <= UInt64(size), UInt64(count) <= UInt64(size) - offset else {
            throw HFSPlusError.corrupt("disk transfer outside capacity")
        }
        let pointer = storage.bytes + Int(offset)
        if reading { buffer.copyMemory(from: pointer, byteCount: count) }
        else { pointer.copyMemory(from: buffer, byteCount: count) }
    }
    private func read64(_ cpu: ARMv7CPU, _ address: UInt32) throws -> UInt64 {
        UInt64(try cpu.readData(address, width: 4)) | UInt64(try cpu.readData(address &+ 4, width: 4)) << 32
    }
    private func write64(_ cpu: ARMv7CPU, _ value: UInt64, _ address: UInt32) throws {
        try cpu.writeData(UInt32(truncatingIfNeeded: value), address, width: 4)
        try cpu.writeData(UInt32(value >> 32), address &+ 4, width: 4)
    }
    private func completeBuffer(_ cpu: ARMv7CPU, buffer: UInt32, residual: UInt32, error: UInt32) throws {
        let flags = try cpu.readData(buffer &+ 0x20, width: 4)
        try cpu.writeData(error, buffer &+ 0x28, width: 4)
        try cpu.writeData(error == 0 ? flags & ~0x80000 : flags | 0x80000, buffer &+ 0x20, width: 4)
        try cpu.writeData(residual, buffer &+ 0x34, width: 4)
    }
    private func copyBuffer(_ cpu: ARMv7CPU, address: UInt32, count: Int, offset: UInt64, reading: Bool) throws {
        guard count <= Self.scratchBytes, UInt64(address) + UInt64(count) <= 0x1_0000_0000 else {
            throw HFSPlusError.corrupt("disk buffer bounds")
        }
        var pages: [(UInt32, UnsafeMutableRawPointer, Int)] = []
        var done = 0
        while done < count {
            let cursor = address + UInt32(done), run = min(count - done, 4096 - Int(cursor & 4095))
            let physical = try cpu.translatedAddress(cursor, access: reading ? .write : .read)
            guard let host = cpu.hostAddress(ofPhysicalRAM: physical) else { throw HFSPlusError.corrupt("disk buffer outside RAM") }
            // hostAddress(ofPhysicalRAM:) returns the start of the page
            pages.append((physical, host + Int(physical & 0xFFF), run)); done += run
        }
        done = 0
        for (physical, host, run) in pages {
            try transfer(offset: offset + UInt64(done), buffer: host, count: run, reading: reading)
            // an executable buffer must invalidate translated code after a disk read
            if reading, run > 0 { try cpu.writePhysical8(host.load(as: UInt8.self), physical) }
            done += run
        }
    }
    private func load(_ slot: Profile.Slot, _ cpu: ARMv7CPU) throws -> UInt32 {
        switch slot {
        case .register(let index): return cpu.registers[index]
        case .stack(let offset): return try cpu.readData(cpu.registers.sp &+ offset, width: 4)
        }
    }
    private func store(_ value: UInt32, in slot: Profile.Slot, _ cpu: ARMv7CPU) throws {
        switch slot {
        case .register(let index): cpu.registers[index] = value
        case .stack(let offset): try cpu.writeData(value, cpu.registers.sp &+ offset, width: 4)
        }
    }
    /// `uio_resid` is a word at uio + 24 in both kernels, the word after it belongs to another field
    private func uioResidual(_ cpu: ARMv7CPU, uio: UInt32) throws -> UInt64 {
        UInt64(try cpu.readData(uio &+ 24, width: 4))
    }
    func handle(_ address: UInt32, cpu: ARMv7CPU) throws -> Bool {
        let profile = self.profile
        let abi = profile.abi
        guard profile.stops.contains(address) else { return false }
        if address == profile.capacity {
            let command = cpu.registers[abi.capacityCommand]
            if cpu.registers[5] == 0, command == 0x40086419 || command == 0x40046419 {
                let sector = try cpu.readData(profile.sectorSize, width: 4)
                guard sector >= 512 else { throw HFSPlusError.corrupt("memory device sector size") }
                let blocks = (UInt64(size) + UInt64(sector) - 1) / UInt64(sector)
                if command == 0x40086419 { try write64(cpu, blocks, cpu.registers[abi.capacityData]) }
                else { try cpu.writeData(UInt32(blocks), cpu.registers[abi.capacityData], width: 4) }
                cpu.registers[abi.capacityResult] = 0
                cpu.registers.pc = profile.capacityReturn
            } else {
                cpu.registers[abi.compareRegister] = abi.compareValue; cpu.registers.pc = profile.capacityResume
            }
        } else if address == profile.entry {
            let buffer = cpu.registers[profile.entryBuffer]
            guard try cpu.readData(buffer &+ 0x38, width: 4) & 0x00FF_FFFF == 0 else {
                throw HFSPlusError.unsupported("only md0 is file-backed")
            }
            try store(cpu.registers[profile.entryBuffer], in: profile.entryKeep, cpu)
            cpu.registers.pc = profile.entryResume
        } else if address == profile.transfer {
            let buffer = try load(profile.transferBuffer, cpu)
            let count = try cpu.readData(buffer &+ 0x30, width: 4)
            let block = try read64(cpu, buffer &+ 0x48)
            let sector = try cpu.readData(profile.sectorSize, width: 4)
            let (offset, overflow) = block.multipliedReportingOverflow(by: UInt64(sector))
            var error: UInt32 = 0, residual = count
            if overflow || sector < 512 || offset > UInt64(size) { error = 22 }
            else if offset < UInt64(size) {
                let length = min(UInt64(count), UInt64(size) - offset)
                if length > UInt64(Self.scratchBytes) { error = 22 }
                else {
                    let target = try cpu.readData(cpu.registers.sp &+ abi.mappedBuffer, width: 4)
                    let reading = try cpu.readData(buffer &+ 0x20, width: 4) & 1 != 0
                    try copyBuffer(cpu, address: target, count: Int(length), offset: offset, reading: reading)
                    residual -= UInt32(length)
                }
            }
            try completeBuffer(cpu, buffer: buffer, residual: residual, error: error)
            cpu.registers[abi.completionBuffer] = buffer; cpu.registers.pc = profile.transferResume
        } else if address == profile.completion {
            // retain EOF and error residuals through the ios buf_unmap and biodone
            cpu.registers.pc = profile.completionResume
        } else if address == profile.rawStart {
            let uio = cpu.registers[abi.rawUIO], offset = try read64(cpu, cpu.registers[abi.rawUIO] &+ 8)
            let residual = try uioResidual(cpu, uio: uio)
            guard offset <= UInt64(size), residual <= UInt64(Int32.max) else {
                cpu.registers[0] = 22; cpu.registers.pc = profile.rawFinish; return true
            }
            let occupied = Set(raw.values.map { $0.slot })
            guard let slot = (0..<16).first(where: { !occupied.contains($0) }) else {
                throw HFSPlusError.unsupported("too many simultaneous raw disk requests")
            }
            let count = Int(min(residual, UInt64(size) - offset, 65536))
            let reading = try cpu.readData(uio &+ 20, width: 4) == 0
            let physical = scratch + UInt32(slot * 65536)
            guard let host = cpu.hostAddress(ofPhysicalRAM: physical) else { throw HFSPlusError.corrupt("disk scratch buffer") }
            if reading { try transfer(offset: offset, buffer: host, count: count, reading: true) }
            raw[uio] = RawTransfer(slot: slot, offset: offset, count: count, residual: residual, reading: reading)
            // uiomove's copyin/copyout require a kernel virtual buffer, even when md0 is physical
            try cpu.writeData(cpu.registers[abi.rawSegment], uio &+ 16, width: 4)
            cpu.registers[0] = uio
            cpu.registers[10] = physical &- IOSMemoryLayout.ramPhysicalBase &+ abi.kernelVirtualBase
            cpu.registers[abi.rawHigh] = 0; cpu.registers.pc = profile.rawStartResume
        } else if address == profile.rawLength {
            guard let pending = raw[cpu.registers[abi.rawUIO]] else { throw HFSPlusError.corrupt("missing raw disk transfer") }
            cpu.registers[2] = UInt32(pending.count); cpu.registers.pc = profile.rawLengthResume
        } else {
            let uio = cpu.registers[abi.rawUIO]
            if let pending = raw.removeValue(forKey: uio) {
                let remaining = try uioResidual(cpu, uio: uio)
                guard remaining <= pending.residual, pending.residual - remaining <= UInt64(pending.count) else {
                    throw HFSPlusError.corrupt("raw disk residual")
                }
                let moved = Int(pending.residual - remaining)
                if !pending.reading, moved > 0 {
                    guard let host = cpu.hostAddress(ofPhysicalRAM: scratch + UInt32(pending.slot * 65536)) else {
                        throw HFSPlusError.corrupt("disk scratch buffer")
                    }
                    try transfer(offset: pending.offset, buffer: host, count: moved, reading: false)
                }
                if cpu.registers[0] == 0, remaining > 0, moved > 0, pending.offset + UInt64(moved) < UInt64(size) {
                    cpu.registers.pc = profile.rawStart; return true
                }
            }
            try cpu.writeData(cpu.registers[abi.rawSegment], uio &+ 16, width: 4)
            cpu.registers.pc = profile.rawFinishResume
        }
        return true
    }
}
