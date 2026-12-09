import Foundation

enum BrightonIOSAudio {
    static let clockAddress: UInt32 = 0x80BB_82AC
    static let signature: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x04, 0x46, 0x9B, 0x46, 0xD4, 0xF8, 0x88, 0x00]

    static let ipadClockAddress: UInt32 = 0x809C_9158
    static let ipadSignature: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x8B, 0xB0, 0x04, 0x46, 0x40, 0xF2, 0xC2, 0x20]

    static let ios3ClockAddress: UInt32 = 0xC05D_0688
    static let ios3Signature: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x05, 0x1D, 0x46, 0x90, 0xF8, 0xA8, 0x30, 0x06, 0x46]

    // PMGR does not model the audio PLL; observe the driver's requested rate
    static func install(on cpu: ARMv7CPU, controller: S5L8930XI2S, device: BrightonDevice = .iPodTouch4, report: @escaping (String) -> Void) {
        let clockAddress: UInt32, signature: [UInt8], build: String
        switch device {
        case .iPodTouch3:
            clockAddress = ios3ClockAddress; signature = ios3Signature; build = "7C145"
        case .iPad1:
            clockAddress = ipadClockAddress; signature = ipadSignature; build = "9B206"
        default:
            clockAddress = Self.clockAddress; signature = Self.signature; build = "10B500"
        }
        let memory = IOSPageCache(cpu: cpu)
        cpu.nativeFunctions[clockAddress] = { cpu in
            guard cpu.cpsr.thumbState else { return false }
            memory.begin()
            guard let bytes = memory.bytes(clockAddress, count: signature.count, access: .execute) else { return false }
            guard bytes == signature else {
                cpu.nativeFunctions[clockAddress] = nil
                report("audio clock hook rejected: code differs from \(build)")
                return false
            }
            if device == .iPad1 {
                // 9B206 passes a 32-bit rate, port 0 is the speaker and r3 forces a clock update
                if cpu.registers[1] == 0 && cpu.registers[2] != 0 { controller.setSampleRate(cpu.registers[2]) }
            } else if cpu.registers[3] == 0 { controller.setSampleRate(cpu.registers[2]) }
            else { report("audio clock rate exceeds 32 bits") }
            return false
        }
    }
}
