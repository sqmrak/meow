import Foundation

enum BrightonCydiaLifecycle {
    private static let method: UInt32 = 0x0004_F948
    private static let branch: UInt32 = 0x0004_F96C
    private static let background: UInt32 = 0x0004_F994
    // Cydia 1.1.27's non-PIE applicationDidEnterBackground: and its literal pool
    private static let signature: [UInt32] = [
        0xE92D40B0, 0xE1A04000, 0xE59F00A8, 0xED9F0B27, 0xE28D7008, 0xE79F0000,
        0xED902B00, 0xEEB42BC0, 0xEEF1FA10, 0x5A000008, 0xE59F008C, 0xE79F1000,
        0xE1A00004, 0xEB0053FF, 0xE31000FF, 0x0A000002, 0xE59F0078, 0xE79F1000,
        0xEA000015, 0xE59F0070, 0xE59F2070, 0xE79F1000, 0xE79F0002, 0xEB0053F5,
        0xE59F1064, 0xE08F1001, 0xE5915070, 0xE1550000, 0x0A000009, 0xE59F1054,
        0xE3500000, 0xE08F1001, 0xE5810070, 0x0A000000, 0xEB00510B, 0xE3550000,
        0x0A000001, 0xE1A00005, 0xEB005104, 0xE59F0030, 0xE79F1000, 0xE1A00004,
        0xEB0053E2, 0xE8BD80B0, 0x00000000, 0x408F4000, 0x000246D0, 0x0002C670,
        0x0002C284, 0x0002B83C, 0x0002C794, 0x0003079C, 0x00030784, 0x0002C220
    ]

    static func install(on cpu: ARMv7CPU, report: @escaping (String) -> Void) {
        let memory = IOSPageCache(cpu: cpu)
        cpu.nativeFunctions[branch] = { cpu in
            guard cpu.cpsr.rawValue & 0x3F == 0x10, cpu.cpsr.negative else { return false }
            memory.begin()
            for (index, word) in signature.enumerated() {
                guard memory.read32(method + UInt32(index * 4)) == word else { return false }
            }
            // ios 6 otherwise calls terminateWithSuccess; keep Cydia's date, saveState and foreground path
            cpu.registers.pc = background
            report("Cydia: preserving state on background entry")
            return false
        }
    }
}
