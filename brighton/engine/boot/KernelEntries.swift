import Foundation

/// the kernel addresses a session watches. `_panic` and `_boot` come from
/// the kernel's symbol table, `panic_context` from its first instructions,
/// which are the same in the 9B206 and 10B500 kernelcaches. The shared
/// region entry comes from sysent in 9B206 and the known entry in 10B500
struct KernelEntries {
    /// `_panic`, and the unexported `panic_context` (reached from exception
    /// handlers, jumping into `_panic`'s tail): address -> the register that
    /// holds the format string
    let panic: [UInt32: Int]
    /// `boot(paniced, howto, command)`, where every shutdown and restart begins once launchd asks
    /// for one; `howto` bit 3 (`RB_HALT`) tells a shutdown from a restart. The run ends there:
    /// everything the kernel does after it, syncing and unmounting a root filesystem whose changes
    /// are discarded at power-off anyway, telling every driver, only takes time. A lot of it: by
    /// then the root filesystem's cached pages are going, and a launchd thread that wakes up faults
    /// on its own code, takes the signal, faults again in the handler, and crowds out the halt for
    /// a minute or more
    let shutdown: UInt32?
    /// `shared_region_map_and_slide_np` (syscall 438 of 10B500), which launchd's dyld calls
    /// once to map the dyld shared cache: the slide it picked is the fourth word of the
    /// arguments (`r1 + 0xc`), and the ios hooks need it
    let sharedRegion: UInt32?
    /// `mdevadd`, which roots the kernel on the RAM disk; a kernel `BrightonBlockDisk` has no profile for
    /// has the disk pointed at the host file window through it
    let memoryDeviceAdd: UInt32?

    /// where a process starts running its program: `execve` and `posix_spawn`, found through the sysent table
    struct Launch {
        let kind: String
        let address: UInt32
        /// where the path pointer sits in the munged argument structure that r1 points at
        let pathOffset: UInt32
    }
    let launches: [Launch]

    private static let execvePrologue: [UInt8] = [0x80, 0xB5, 0x6F, 0x46, 0x84, 0xB0, 0x0B, 0x68]
    private static let posixSpawnPrologue: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D]
    private static let sysentStride = 24, execveNumber = 59, posixSpawnNumber = 244

    /// the first instructions of `panic_context`, the same thumb code in the 9B206 and 10B500 kernels
    private static let panicContextPrologue: [UInt8] = [0x81, 0xB0, 0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x05, 0x81, 0xB0]
    /// the first instructions of 9B206's `mdevadd`: push r4-r7 and lr, then r8, r10 and r11, 36 bytes
    /// of locals, the stack arguments spilled
    private static let memoryDeviceAddPrologue: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x89, 0xB0, 0x83, 0x46,
                                                           0x05, 0x93, 0x08, 0x92]
    private static let sharedRegion10B500: UInt32 = 0x8021_DC94

    init(kernel: Data) {
        let symbols = Self.symbols(in: kernel, named: ["_panic", "_boot"])
        var panic: [UInt32: Int] = [:]
        if let address = symbols["_panic"] {
            panic[address] = 0
            // the entry sits within a few kilobytes of _panic
            if let context = Self.find(Self.panicContextPrologue, in: kernel, from: address, length: 0x1000) { panic[context] = 2 }
        }
        shutdown = symbols["_boot"]
        let blockDisk = BrightonBlockDisk.profile(for: kernel)
        sharedRegion = blockDisk?.name == BrightonBlockDisk.Profile.ios6.name ? Self.sharedRegion10B500 : Self.findSharedRegion(in: kernel)
        memoryDeviceAdd = blockDisk != nil ? nil : Self.find(Self.memoryDeviceAddPrologue, in: kernel, from: 0x8000_1000, length: 0x40_0000)
        self.panic = panic
        launches = Self.findLaunches(in: kernel)
    }

    /// the function with `execve`'s prologue that the sysent entry 59 points at, which puts the entry of
    /// `posix_spawn` at 244
    private static func findLaunches(in kernel: Data) -> [Launch] {
        guard let table = findSysent(in: kernel) else {
            // 7C145 exports both entries and uses a different prologue and kernel base
            let entries = symbols(in: kernel, named: ["_execve", "_posix_spawn"])
            return [("_execve", "exec", UInt32(0)), ("_posix_spawn", "spawn", UInt32(4))].compactMap { symbol, kind, offset in
                entries[symbol].map { Launch(kind: kind, address: $0 & ~1, pathOffset: offset) }
            }
        }
        return [Launch(kind: "exec", address: kernel.readUInt32LE(at: table + execveNumber * sysentStride + 4) & ~1, pathOffset: 0),
                Launch(kind: "spawn", address: kernel.readUInt32LE(at: table + posixSpawnNumber * sysentStride + 4) & ~1, pathOffset: 4)]
    }

    private static func findSharedRegion(in kernel: Data) -> UInt32? {
        guard let table = findSysent(in: kernel), table + 438 * sysentStride + 8 <= kernel.count else { return nil }
        let entry = table + 438 * sysentStride
        guard kernel.readUInt32LE(at: entry) == 6 else { return nil }
        let address = kernel.readUInt32LE(at: entry + 4) & ~1
        let signature: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0xD0, 0xB0, 0x8B, 0x46, 0x06, 0x46, 0xDB, 0xF8]
        return find(signature, in: kernel, from: address, length: signature.count) == address ? address : nil
    }

    private static func findSysent(in kernel: Data) -> Int? {
        for execve in findAll(execvePrologue, in: kernel, from: 0x8000_1000, length: 0x2B9000) {
            var word = (execve | 1).littleEndian
            let pointer = Data(bytes: &word, count: 4)
            var search = kernel.startIndex
            while let match = kernel.range(of: pointer, in: search..<kernel.endIndex) {
                search = match.lowerBound + 1
                let table = match.lowerBound - 4 - execveNumber * sysentStride
                let spawnEntry = table + posixSpawnNumber * sysentStride + 4
                guard table >= kernel.startIndex, spawnEntry + 4 <= kernel.endIndex else { continue }
                let spawn = kernel.readUInt32LE(at: spawnEntry) & ~1
                guard find(posixSpawnPrologue, in: kernel, from: spawn, length: posixSpawnPrologue.count + 2) == spawn else { continue }
                return table
            }
        }
        return nil
    }

    /// the virtual address of the first match of `pattern` in the kernel's `__TEXT`, searched in
    /// `length` bytes from the virtual address `start`
    private static func find(_ pattern: [UInt8], in macho: Data, from start: UInt32, length: Int) -> UInt32? {
        findAll(pattern, in: macho, from: start, length: length).first
    }

    /// every virtual address in the `__TEXT`-like segment holding `start` where `pattern` begins on a halfword,
    /// searched in `length` bytes from `start`
    private static func findAll(_ pattern: [UInt8], in macho: Data, from start: UInt32, length: Int) -> [UInt32] {
        guard macho.count >= 28, macho.readUInt32LE(at: 0) == 0xFEED_FACE else { return [] }
        let commands = Int(macho.readUInt32LE(at: 16))
        guard commands <= 128 else { return [] }
        var cursor = 28
        for _ in 0..<commands {
            guard cursor + 8 <= macho.count else { return [] }
            let command = macho.readUInt32LE(at: cursor), size = Int(macho.readUInt32LE(at: cursor + 4))
            guard size >= 8, cursor + size <= macho.count else { return [] }
            if command == 1, size >= 56 {
                let base = macho.readUInt32LE(at: cursor + 24), span = macho.readUInt32LE(at: cursor + 28)
                let offset = Int(macho.readUInt32LE(at: cursor + 32)), filesize = Int(macho.readUInt32LE(at: cursor + 36))
                if start >= base, start - base < span, offset <= macho.count, filesize <= macho.count - offset {
                    let first = offset + Int(start - base)
                    let last = min(first + length, offset + filesize) - pattern.count
                    guard first <= last else { return [] }
                    let bytes = macho.startIndex + first
                    return stride(from: 0, through: last - first, by: 2).filter {
                        macho[bytes + $0..<bytes + $0 + pattern.count].elementsEqual(pattern)
                    }.map { start + UInt32($0) }
                }
            }
            cursor += size
        }
        return []
    }

    var breakpoints: Set<UInt32> {
        Set(panic.keys).union([shutdown, sharedRegion, memoryDeviceAdd].compactMap { $0 })
    }

    /// `LC_SYMTAB` entries of a 32-bit Mach-O, by name; a symbol the table lacks is absent
    static func symbols(in macho: Data, named names: Set<String>) -> [String: UInt32] {
        guard macho.count >= 28, macho.readUInt32LE(at: 0) == 0xFEED_FACE else { return [:] }
        let commands = Int(macho.readUInt32LE(at: 16))
        guard commands <= 128 else { return [:] }
        var cursor = 28
        for _ in 0..<commands {
            guard cursor + 8 <= macho.count else { return [:] }
            let command = macho.readUInt32LE(at: cursor), length = Int(macho.readUInt32LE(at: cursor + 4))
            guard length >= 8, cursor + length <= macho.count else { return [:] }
            if command == 2, length >= 24 {
                let table = Int(macho.readUInt32LE(at: cursor + 8)), count = Int(macho.readUInt32LE(at: cursor + 12))
                let strings = Int(macho.readUInt32LE(at: cursor + 16)), stringsSize = Int(macho.readUInt32LE(at: cursor + 20))
                guard count <= 1 << 20, table <= macho.count, count * 12 <= macho.count - table,
                      strings <= macho.count, stringsSize <= macho.count - strings else { return [:] }
                var found: [String: UInt32] = [:]
                for index in 0..<count {
                    let entry = table + index * 12
                    let nameOffset = Int(macho.readUInt32LE(at: entry))
                    guard nameOffset < stringsSize else { continue }
                    let start = macho.startIndex + strings + nameOffset
                    let end = macho.startIndex + strings + stringsSize
                    let name = String(decoding: macho[start..<end].prefix(while: { $0 != 0 }), as: UTF8.self)
                    if names.contains(name), found[name] == nil {
                        found[name] = macho.readUInt32LE(at: entry + 8)
                    }
                }
                return found
            }
            cursor += length
        }
        return [:]
    }
}
