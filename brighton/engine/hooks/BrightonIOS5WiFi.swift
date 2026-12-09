import Foundation

// 9B206 MobileWiFi keeps its CF objects and delegates hardware work to the guest driver
final class BrightonIOS5WiFi {
    struct Entry {
        let address: UInt32
        let name: String
        let signature: [UInt8]
        init(_ address: UInt32, _ name: String, _ signature: [UInt8]) {
            self.address = address; self.name = name; self.signature = signature
        }
    }
    static let entries = [
        Entry(0x37ABF298, "copy_devices", [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x05, 0x04, 0x46, 0x00, 0x21, 0xE0, 0x69, 0x00, 0xB3]),
        Entry(0x37ABF1F4, "schedule", [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x05, 0x87, 0xB0, 0x14, 0x46, 0x0D, 0x46, 0x06, 0x46]),
        Entry(0x37ABF1C8, "unschedule", [0x90, 0xB5, 0x04, 0x46, 0x01, 0xAF, 0x04, 0xF1, 0x10, 0x02, 0x07, 0xCA, 0xFD, 0xF7, 0x24, 0xF9]),
        Entry(0x37ABEA04, "devices", [0xF0, 0xB5, 0x03, 0xAF, 0x4D, 0xF8, 0x04, 0x8D, 0x0C, 0x46, 0x05, 0x46, 0x20, 0x46, 0x04, 0xF0]),
        Entry(0x37AC02AC, "scan", [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x84, 0xB0, 0x4F, 0xF2, 0xC4, 0x0C, 0x00, 0x29]),
        Entry(0x37AC0224, "associate", [0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D, 0x81, 0xB0, 0x04, 0x46, 0x08, 0x46, 0xC4, 0xE9]),
        Entry(0x37AC021C, "cancel_scan", [0x40, 0x30, 0x08, 0x21, 0x02, 0xF0, 0x54, 0xBC, 0xF0, 0xB5, 0x03, 0xAF, 0x2D, 0xE9, 0x00, 0x0D]),
        Entry(0x37AC0214, "cancel_association", [0x48, 0x30, 0x08, 0x21, 0x02, 0xF0, 0x58, 0xBC, 0x40, 0x30, 0x08, 0x21, 0x02, 0xF0, 0x54, 0xBC]),
        Entry(0x37AC03C0, "current", [0xF0, 0xB5, 0x03, 0xAF, 0x4D, 0xF8, 0x04, 0x8D, 0x83, 0xB0, 0x00, 0x25, 0x04, 0x46, 0x02, 0x95]),
        Entry(0x37AC0390, "power", [0xF0, 0xB5, 0x03, 0xAF, 0x81, 0xB0, 0x04, 0x46, 0x00, 0x20, 0x00, 0x90, 0x20, 0x69, 0xA5, 0x68]),
        Entry(0x37ABF86C, "power", [0x80, 0xB5, 0x6F, 0x46, 0x81, 0xB0, 0x00, 0x21, 0x00, 0x91, 0xFF, 0xF7, 0x2D, 0xF9, 0x10, 0xB1]),
        Entry(0x37ABF88C, "set_power", [0x90, 0xB5, 0x01, 0xAF, 0x0C, 0x46, 0xFF, 0xF7, 0x1F, 0xF9, 0x00, 0x28, 0x08, 0xBF, 0x90, 0xBD]),
        Entry(0x37AC0350, "set_power", [0xF0, 0xB5, 0x03, 0xAF, 0x4D, 0xF8, 0x04, 0x8D, 0x05, 0x46, 0x0C, 0x46, 0x28, 0x69, 0xAE, 0x68]),
    ]
    static let ioctlAddress: UInt32 = 0x3558_DBEC
    static let ioctlSignature: [UInt8] = [0x82, 0xB0, 0x80, 0xB5, 0x6F, 0x46, 0x81, 0xB0, 0xFB, 0x60, 0xBA, 0x60, 0x07, 0xF1, 0x08, 0x02]
    private struct Function { let address: UInt32; let signature: [UInt8] }
    private let memory: IOSPageCache
    private let call: BrightonIOSCall
    private let bridge: BrightonWiFiBridge
    private let slide: UInt32
    private let report: (String) -> Void
    private var functions: [UInt64: [String: Function]] = [:]
    private var rejected: Set<UInt64> = []
    private var observed: Set<String> = []

    static func install(on cpu: ARMv7CPU, slide: UInt32, iosCall: BrightonIOSCall, bridge: BrightonWiFiBridge,
                        report: @escaping (String) -> Void) {
        report(String(format: "ios wifi 9B206: shared cache slide %08x", slide))
        let driver = BrightonIOS5WiFi(cpu: cpu, slide: slide, call: iosCall, bridge: bridge, report: report)
        for entry in entries {
            let address = entry.address &+ slide
            cpu.nativeFunctions[address] = { [driver] cpu in
                driver.memory.begin()
                if driver.observed.insert(entry.name).inserted { report("ios wifi entered: \(entry.name), thumb=\(cpu.cpsr.thumbState), code=\(String(describing: driver.memory.bytes(address, count: entry.signature.count, access: .execute)))") }
                guard cpu.cpsr.thumbState, let signature = driver.memory.bytes(address, count: entry.signature.count, access: .execute) else { return false }
                guard signature == entry.signature else {
                    cpu.nativeFunctions[address] = nil
                    report("ios wifi hook rejected: \(entry.name) differs from 9B206")
                    return false
                }
                return driver.invoke(entry.name, cpu: cpu)
            }
        }
        cpu.nativeFunctions[ioctlAddress &+ slide] = { [driver] cpu in driver.control(cpu) }
    }
    private init(cpu: ARMv7CPU, slide: UInt32, call: BrightonIOSCall, bridge: BrightonWiFiBridge, report: @escaping (String) -> Void) {
        self.memory = IOSPageCache(cpu: cpu); self.slide = slide
        self.call = call; self.bridge = bridge; self.report = report
    }
    private static func owner(_ cpu: ARMv7CPU) -> UInt64 { UInt64(cpu.cp15.ttbr0) << 32 | UInt64(cpu.cp15.contextID) }
    private func control(_ cpu: ARMv7CPU) -> Bool {
        if cpu.registers[1] == 0xC028_6938 { return media(cpu) }
        guard cpu.registers[0] == UInt32.max, cpu.registers[1] == BrightonWiFiBridge.control else { return false }
        memory.begin()
        let address = Self.ioctlAddress &+ slide, pointer = cpu.registers[2]
        guard cpu.cpsr.thumbState, memory.bytes(address, count: Self.ioctlSignature.count, access: .execute) == Self.ioctlSignature,
              pointer != 0, UInt64(pointer) + UInt64(BrightonWiFiBridge.size) <= UInt64(UInt32.max),
              let bytes = memory.bytes(pointer, count: BrightonWiFiBridge.size) else { return false }
        var spans: [(UnsafeMutableRawPointer, Int)] = []
        var offset = 0
        while offset < BrightonWiFiBridge.size {
            let cursor = pointer + UInt32(offset), count = min(BrightonWiFiBridge.size - offset, 4096 - Int(cursor & 4095))
            guard let span = memory.span(cursor, count: count, access: .write) else { return false }
            spans.append((span, count)); offset += count
        }
        guard let result = bridge.exchange(bytes, owner: Self.owner(cpu)) else {
            report("ios wifi rejected malformed or stale control request")
            cpu.registers[0] = UInt32.max
            return true
        }
        result.withUnsafeBytes { raw in
            var offset = 0
            for (span, count) in spans { span.copyMemory(from: raw.baseAddress! + offset, byteCount: count); offset += count }
        }
        cpu.registers[0] = 0
        return true
    }
    private func media(_ cpu: ARMv7CPU) -> Bool {
        memory.begin()
        let pointer = cpu.registers[2]
        guard cpu.cpsr.thumbState,
              memory.bytes(Self.ioctlAddress &+ slide, count: Self.ioctlSignature.count, access: .execute) == Self.ioctlSignature,
              pointer != 0, pointer <= UInt32.max - 40,
              memory.bytes(pointer, count: 4) == [101, 110, 48, 0],
              let span = memory.contiguousSpan(pointer, count: 40, access: .write) else { return false }
        var request = [UInt8](repeating: 0, count: BrightonWiFiBridge.size)
        BrightonWiFiBridge.put(1, in: &request, at: 0); BrightonWiFiBridge.put(1, in: &request, at: 4)
        guard let state = bridge.exchange(request, owner: Self.owner(cpu)) else { return false }
        let active: UInt32 = BrightonWiFiBridge.word(state, 16) & 2 != 0 ? 3 : 1
        for (index, value) in [UInt32(0x80), 0, active, 0x80, 0, 0].enumerated() {
            span.storeBytes(of: value.littleEndian, toByteOffset: 16 + index * 4, as: UInt32.self)
        }
        cpu.registers[0] = 0
        return true
    }
    private func completed(_ name: String, cpu: ARMv7CPU, result: UInt32) -> Bool {
        cpu.registers[0] = result
        return true
    }
    private func invoke(_ name: String, cpu: ARMv7CPU) -> Bool {
        let owner = Self.owner(cpu), arguments = (0..<4).map { cpu.registers[$0] }
        if let function = functions[owner]?[name] {
            if memory.bytes(function.address & ~1, count: 16, access: .execute) == function.signature {
                return call.call(function.address, arguments: arguments, on: cpu) { [self] cpu, result in completed(name, cpu: cpu, result: result) }
            }
            functions[owner] = nil
            rejected.remove(owner)
        }
        guard !rejected.contains(owner) else { return false }
        let path = Array("/usr/lib/libbrighton_wifi.dylib\0".utf8), symbol = Array("brighton_wifi_\(name)\0".utf8)
        let bytes = path + symbol
        return call.call(0x3473_DBB5 &+ slide, arguments: [UInt32(bytes.count)], on: cpu) { [self] cpu, pointer in
            guard pointer != 0 else { report("ios wifi driver allocation failed"); return false }
            return call.call(0x347A_B909 &+ slide, arguments: [pointer, 0, UInt32(bytes.count)], on: cpu) { [self] cpu, _ in
                memory.begin()
                guard let span = memory.contiguousSpan(pointer, count: bytes.count, access: .write) else {
                    report("ios wifi driver buffer is not writable")
                    return call.call(0x3473_8205 &+ slide, arguments: [pointer], on: cpu) { _, _ in false }
                }
                bytes.withUnsafeBytes { span.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
                return call.call(0x363A_D579 &+ slide, arguments: [pointer, 2], on: cpu) { [self] cpu, handle in
                    guard handle != 0 else {
                        reject(owner, reason: "guest driver could not load")
                        return call.call(0x3473_8205 &+ slide, arguments: [pointer], on: cpu) { _, _ in false }
                    }
                    return call.call(0x363A_D6ED &+ slide, arguments: [handle, pointer + UInt32(path.count)], on: cpu) { [self] cpu, function in
                        return call.call(0x3473_8205 &+ slide, arguments: [pointer], on: cpu) { [self] cpu, _ in
                            guard function != 0 else { reject(owner, reason: "guest driver symbol \(name) is unavailable"); return false }
                            // dyld maps text lazily, the first guest call faults its code pages in
                            return call.call(function, arguments: arguments, on: cpu) { [self] cpu, result in
                                memory.begin()
                                if let signature = memory.bytes(function & ~1, count: 16, access: .execute) {
                                    if functions.count >= 256 { functions.removeAll() }
                                    functions[owner, default: [:]][name] = Function(address: function, signature: signature)
                                }
                                return completed(name, cpu: cpu, result: result)
                            }
                        }
                    }
                }
            }
        }
    }
    private func reject(_ owner: UInt64, reason: String) {
        if rejected.count >= 256 { rejected.removeAll() }
        rejected.insert(owner)
        report("ios wifi unavailable: " + reason)
    }
}
