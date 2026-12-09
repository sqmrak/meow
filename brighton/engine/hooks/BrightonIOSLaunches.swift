import Foundation

// every process the ios starts gets its program in the kernel's `execve` or `posix_spawn` (syscalls 59 and 244 in the
// kernel's sysent, found by `KernelEntries`). for the developer option "collect data" this reads the path at the entry
// of each and lets the kernel go on. the path is a user pointer in the arguments r1 points at: the first word for
// `execve`, the second for `posix_spawn`, which has the `pid` pointer before it
final class BrightonIOSLaunches {
    private static let pathLimit = 256

    /// `report(kind, path)` runs on the emulation thread, `path` is "?" when the ios could not read it
    static func install(on cpu: ARMv7CPU, launches: [KernelEntries.Launch], report: @escaping (String, String) -> Void) {
        let memory = IOSPageCache(cpu: cpu)
        // the offset of `p_comm` in the kernel's `proc`, which r0 points at; found in the first process, launchd
        var commOffset: UInt32?
        for launch in launches {
            cpu.nativeFunctions[launch.address] = { cpu in
                memory.begin()
                let arguments = cpu.registers[1]
                let pointer = memory.read32(arguments &+ launch.pathOffset)
                if commOffset == nil {
                    commOffset = stride(from: UInt32(0), to: 0x300, by: 4).first {
                        memory.read32(cpu.registers[0] &+ $0) == 0x6E75_616C && memory.read32(cpu.registers[0] &+ $0 &+ 4) == 0x0064_6863
                    }
                }
                let name = commOffset.flatMap { memory.bytes(cpu.registers[0] &+ $0, count: 17, access: .read) }
                    .map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } ?? "?"
                // `p_pid` follows the two list pointers, `p_ppid` is the fifth word
                let ids = "\(memory.read32(cpu.registers[0] &+ 8).map(String.init) ?? "?")/\(memory.read32(cpu.registers[0] &+ 20).map(String.init) ?? "?")"
                report(launch.kind, name + "[" + ids + "] " + (pointer.flatMap { path(at: $0, cpu: cpu) } ?? "?"))
                return false
            }
        }
    }

    /// the NUL terminated string at an address of the process that made the system call, at most `pathLimit`
    /// bytes, nil if the ios would fault on the first page. XNU has loaded the kernel's own address space by
    /// the time a system call runs, so the walk goes through the user one the CPU last held
    static func path(at address: UInt32, cpu: ARMv7CPU) -> String? {
        guard address != 0 else { return nil }
        var bytes: [UInt8] = []
        var cursor = address
        while bytes.count < pathLimit {
            let chunk = min(pathLimit - bytes.count, 0x1000 - Int(cursor & 0xFFF))
            guard let physical = try? ARMv7MMU.translate(virtualAddress: cursor, access: .read, ttbcr: cpu.cp15.userTTBCR,
                      ttbr0: cpu.cp15.userTTBR0, ttbr1: cpu.cp15.ttbr1, dacr: cpu.cp15.dacr, memory: cpu.memory, privileged: true),
                  let host = cpu.hostAddress(ofPhysicalRAM: physical & 0xFFFF_F000) else {
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            let found = UnsafeRawBufferPointer(start: host + Int(physical & 0xFFF), count: chunk)
            if let end = found.firstIndex(of: 0) {
                bytes.append(contentsOf: found[0..<end])
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(contentsOf: found)
            cursor &+= UInt32(chunk)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
