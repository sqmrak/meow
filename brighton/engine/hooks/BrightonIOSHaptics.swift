import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

private func isBoolean(_ value: NSNumber) -> Bool {
#if canImport(CoreFoundation)
    return CFGetTypeID(value) == CFBooleanGetTypeID()
#else
    // windows foundation stores property list booleans as shared NSNumber instances
    return value === NSNumber(value: true) || value === NSNumber(value: false)
#endif
}

struct BrightonVibration: Equatable {
    let durations: [UInt32]
    let amplitudes: [UInt32]
    static let pulse = BrightonVibration(durations: [500], amplitudes: [255])
    static let cancel = BrightonVibration(durations: [], amplitudes: [])

    // ios 6 sends VibePattern as alternating boolean and millisecond entries
    static func decode(_ data: Data) throws -> BrightonVibration {
        guard !data.isEmpty, data.count <= 65536,
              let dictionary = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let pattern = dictionary["VibePattern"] as? [Any],
              !pattern.isEmpty, pattern.count <= 64, pattern.count % 2 == 0 else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        var amplitude: UInt32 = 255
        if let intensity = dictionary["Intensity"] {
            guard let value = intensity as? NSNumber, !isBoolean(value),
                  value.doubleValue.isFinite, (0...1).contains(value.doubleValue) else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            amplitude = UInt32((value.doubleValue * 255).rounded())
        }
        var durations: [UInt32] = [], amplitudes: [UInt32] = []
        var total: UInt32 = 0
        for index in stride(from: 0, to: pattern.count, by: 2) {
            guard let enabled = pattern[index] as? NSNumber, isBoolean(enabled),
                  let duration = pattern[index + 1] as? NSNumber, !isBoolean(duration),
                  duration.doubleValue.isFinite, duration.doubleValue.rounded() == duration.doubleValue,
                  duration.doubleValue >= 0, duration.doubleValue <= Double(10000 - total) else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            let milliseconds = duration.uint32Value
            total += milliseconds
            if milliseconds != 0 {
                durations.append(milliseconds)
                amplitudes.append(enabled.boolValue ? amplitude : 0)
            }
        }
        guard total > 0 else { throw CocoaError(.propertyListReadCorrupt) }
        return BrightonVibration(durations: durations, amplitudes: amplitudes)
    }
}

final class BrightonIOSHaptics {
    static let playAddress: UInt32 = 0x30BD_4158
    static let stopAddress: UInt32 = 0x30BD_486C
    static let playSignature: [UInt8] = [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0xAD, 0xF1, 0x40, 0x04, 0x24, 0xF0, 0x0F, 0x04]

    static func install(on cpu: ARMv7CPU, slide: UInt32,
        emit: @escaping (BrightonVibration) -> Void, report: @escaping (String) -> Void) {
        let memory = IOSPageCache(cpu: cpu)
        let functions: [(UInt32, [UInt8], (ARMv7CPU) -> Bool)] = [
            (playAddress, playSignature, { cpu in
                let vibrate = cpu.registers[0] == 4095
                let address = cpu.registers[2], length = cpu.registers[3]
                if address != 0, length != 0 {
                    guard length <= 65536, let bytes = memory.bytes(address, count: Int(length), access: .read) else {
                        report("ios vibration property list is unreadable or too large")
                        return false
                    }
                    do { emit(try BrightonVibration.decode(Data(bytes))) }
                    catch { report("ios vibration property list rejected: \(error)") }
                } else if vibrate { emit(.pulse) }
                // sound playback and completion delivery remain owned by ios
                return false
            }),
            (stopAddress, playSignature, { cpu in
                guard cpu.registers[0] == 4095 else { return false }
                emit(.cancel)
                return false
            }),
        ]
        for (unslid, signature, body) in functions {
            let address = unslid &+ slide
            cpu.nativeFunctions[address] = { cpu in
                guard cpu.cpsr.thumbState else { return false }
                memory.begin()
                guard let found = memory.bytes(address, count: signature.count, access: .execute) else { return false }
                guard found == signature else {
                    cpu.nativeFunctions[address] = nil
                    report(String(format: "ios vibration hook rejected at %08x: code differs from 10B500", address))
                    return false
                }
                return body(cpu)
            }
        }
    }
}
