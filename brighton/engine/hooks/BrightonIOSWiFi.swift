import Foundation

// the ios kernel has no wifi chip. preferences lists a wifi interface only when
// ioctl(SIOCGIFMEDIA) on it succeeds with the ieee 802.11 media type, so the AirPort entity
// that brighton_netd publishes in configd stays hidden and settings shows wifi off. this
// answers that one query for `interface` and leaves every other ioctl to the ios
final class BrightonIOSWiFi {
    static let interface = "en0"
    static let ioctlAddress: UInt32 = 0x3929_8424
    static let ioctlSignature: [UInt8] = [0x82, 0xB0, 0x80, 0xB5, 0x6F, 0x46, 0x81, 0xB0, 0xFB, 0x60, 0xBA, 0x60, 0x07, 0xF1, 0x08, 0x02]
    private static let getMedia: UInt32 = 0xC028_6938
    // struct ifmediareq: name[16], current, mask, status, active, count, list pointer
    private static let requestSize = 40
    private static let ieee80211: UInt32 = 0x80
    private static let statusValidActive: UInt32 = 3

    static func install(on cpu: ARMv7CPU, slide: UInt32, report: @escaping (String) -> Void) {
        let memory = IOSPageCache(cpu: cpu)
        let name = Array(interface.utf8) + [0]
        let address = ioctlAddress &+ slide
        var verified = false
        cpu.nativeFunctions[address] = { cpu in
            guard cpu.registers[1] == getMedia, cpu.cpsr.thumbState else { return false }
            memory.begin()
            if !verified {
                guard memory.bytes(address, count: ioctlSignature.count, access: .execute) == ioctlSignature else {
                    cpu.nativeFunctions[address] = nil
                    report(String(format: "ios wifi hook rejected at %08x: code differs from 10B500", address))
                    return false
                }
                verified = true
            }
            let request = cpu.registers[2]
            guard request != 0, request <= UInt32.max - UInt32(requestSize),
                  memory.bytes(request, count: name.count) == name,
                  let host = memory.contiguousSpan(request, count: requestSize, access: .write) else { return false }
            for (index, value) in [ieee80211, 0, statusValidActive, ieee80211, 0, 0].enumerated() {
                (host + 16 + index * 4).storeBytes(of: value.littleEndian, as: UInt32.self)
            }
            cpu.registers[0] = 0
            return true
        }
    }
}
