import Foundation

/// 10B500's point-to-point packet callbacks also serve the desktop uplink.
/// The reserved control unit gets its own en0 at allocation, leaving the
/// regular utun interface namespace to guest VPN clients.
enum BrightonDesktopLink {
    private static let allocator: UInt32 = 0x800E_D2B8
    private static let enPrefix: UInt32 = 0x802A_EFE0
    private static let desktopControlUnit: UInt32 = 64
    private static let entry: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x4D, 0xF8, 0x04, 0x8D, 0xC1, 0xB0, 0x88, 0x46]

    static func supports(kernel: Data) -> Bool {
        // check the link profile before the disk switches to the desktop daemon
        KernelEntries.symbols(in: kernel, named: ["_ifnet_allocate_extended"])["_ifnet_allocate_extended"] == allocator
            && kernel.dropFirst(0x000E_C2B8).prefix(entry.count).elementsEqual(entry)
            && kernel.dropFirst(0x002A_DFE0).prefix(3).elementsEqual([0x65, 0x6E, 0])
    }

    static func install(on cpu: ARMv7CPU, report: @escaping (String) -> Void) {
        let memory = IOSPageCache(cpu: cpu)
        cpu.nativeFunctions[allocator] = { cpu in
            guard cpu.cpsr.thumbState, cpu.cpsr.rawValue & ARMv7CPU.modeBitsMask != ARMv7CPU.userModeBits else { return false }
            memory.begin()
            let args = cpu.registers[0]
            // 10B500 uses the version 2 extended ifnet parameters on this path
            guard args <= UInt32.max - 28, memory.read32(args) == 2, memory.read32(args + 4) == 256,
                  let name = memory.read32(args + 20), memory.read32(args + 24) == desktopControlUnit - 1,
                  memory.bytes(name, count: 5) == [0x75, 0x74, 0x75, 0x6E, 0] else { return false }
            guard memory.bytes(allocator, count: entry.count, access: .execute) == entry,
                  memory.bytes(enPrefix, count: 3) == [0x65, 0x6E, 0],
                  let pair = memory.span(args + 20, count: 8, access: .write) else {
                report("desktop network: the 10B500 ifnet allocator did not match")
                return false
            }
            pair.storeBytes(of: enPrefix.littleEndian, as: UInt32.self)
            (pair + 4).storeBytes(of: UInt32(0), as: UInt32.self)
            return false
        }
    }
}
