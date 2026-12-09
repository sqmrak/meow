import Foundation

public typealias BrightonGLMemoryFunction = @convention(c) (UnsafeMutableRawPointer?, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> Int32
public typealias BrightonGLExecuteFunction = @convention(c) (UInt32, UInt32, UnsafePointer<UInt32>?, Int, BrightonGLMemoryFunction?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?) -> Int32

final class BrightonIOSGLMemory {
    private unowned(unsafe) let cpu: ARMv7CPU
    private let memory: IOSPageCache
    private static let transferLimit = 8 << 20
    private(set) var blockedRead: (address: UInt32, count: UInt32)?
    /// ios bytes the caller copied after mapping them, served to the next call in place of the live pages
    private final class Captured {
        let address: UInt32
        var bytes: [UInt8]
        init(address: UInt32, count: Int) {
            self.address = address
            bytes = [UInt8](repeating: 0, count: count)
        }
    }
    private var captured: Captured?
    private var staged: (address: UInt32, bytes: [UInt8])?

    init(cpu: ARMv7CPU) {
        self.cpu = cpu
        memory = IOSPageCache(cpu: cpu)
    }

    func arguments(count: Int) -> [UInt32]? {
        guard count >= 0, count <= 16 else { return nil }
        memory.begin()
        var result: [UInt32] = []
        for index in 0..<count {
            if index < 3 {
                result.append(cpu.registers[index + 1])
            } else {
                let address = UInt64(cpu.registers.sp) + UInt64((index - 3) * 4)
                guard address <= UInt32.max, let value = memory.read32(UInt32(address)) else { return nil }
                result.append(value)
            }
        }
        return result
    }

    func stage(address: UInt32, bytes: [UInt8]) {
        staged = (address, bytes)
    }

    func execute(context: UInt32, slot: UInt32, arguments: [UInt32], using backend: BrightonGLExecuteFunction,
                 result: inout UInt32) -> Int32 {
        result = 0
        blockedRead = nil
        defer { staged = nil }
        guard (slot < 914 || (0x10000...0x10003).contains(slot)), arguments.count <= 16 else { return -1 }
        memory.begin()
        return arguments.withUnsafeBufferPointer {
            backend(context, slot, $0.baseAddress, $0.count, Self.callback, Unmanaged.passUnretained(self).toOpaque(), &result)
        }
    }

    func capture(context: UInt32, slot: UInt32, arguments: [UInt32], address: UInt32, count: Int,
                 using backend: BrightonGLExecuteFunction) -> (Int32, [UInt8]) {
        guard captured == nil, count >= 0, count <= Self.transferLimit,
              UInt64(address) + UInt64(count) <= 1 << 32 else { return (-9, []) }
        captured = Captured(address: address, count: count)
        defer { captured = nil }
        var result: UInt32 = 0
        let status = execute(context: context, slot: slot, arguments: arguments, using: backend, result: &result)
        return (status, captured!.bytes)
    }

    private static let callback: BrightonGLMemoryFunction = { owner, access, address, bytes, count in
        guard let owner else { return -9 }
        return Unmanaged<BrightonIOSGLMemory>.fromOpaque(owner).takeUnretainedValue()
            .transfer(access: access, address: address, bytes: bytes, count: count)
    }

    func transfer(access: UInt32, address: UInt32, bytes: UnsafeMutableRawPointer?, count: UInt32) -> Int32 {
        guard access <= 4, count <= Self.transferLimit,
              UInt64(address) + UInt64(count) <= 0x1_0000_0000 else { return -9 }
        if access == 4 {
            guard count > 0, address != 0, let bytes, staged == nil,
                  let host = memory.contiguousSpan(address, count: Int(count), access: .read) else { return -9 }
            bytes.storeBytes(of: host, as: UnsafeMutableRawPointer.self)
            return 0
        }
        if count == 0 { return 0 }
        guard address != 0, access >= 2 || bytes != nil else { return -9 }
        if let captured, access == 1 || access == 2 {
            guard address >= captured.address,
                  UInt64(address) + UInt64(count) <= UInt64(captured.address) + UInt64(captured.bytes.count) else { return -9 }
            if access == 1 {
                guard let bytes else { return -9 }
                let offset = Int(address - captured.address)
                captured.bytes.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: offset).copyMemory(from: bytes, byteCount: Int(count)) }
            }
            return 0
        }
        let permission: ARMv7MMU.Access = access == 1 || access == 2 ? .write : .read
        if permission == .read, let staged, address >= staged.address,
           UInt64(address) + UInt64(count) <= UInt64(staged.address) + UInt64(staged.bytes.count) {
            if access == 0 {
                guard let bytes else { return -9 }
                let offset = Int(address - staged.address)
                staged.bytes.withUnsafeBytes { bytes.copyMemory(from: $0.baseAddress! + offset, byteCount: Int(count)) }
            }
            return 0
        }
        var checked = 0
        while checked < Int(count) {
            let cursor = address + UInt32(checked)
            let length = min(Int(count) - checked, 0x1000 - Int(cursor & 0xFFF))
            guard memory.span(cursor, count: length, access: permission) != nil else {
                if permission == .read { blockedRead = (address, count) }
                return -9
            }
            checked += length
        }
        if access >= 2 { return 0 }
        guard let bytes else { return -9 }
        var copied = 0
        while copied < Int(count) {
            let cursor = address + UInt32(copied)
            let length = min(Int(count) - copied, 0x1000 - Int(cursor & 0xFFF))
            guard let host = memory.span(cursor, count: length, access: permission) else { return -9 }
            // ios mappings stay fixed until the native call returns
            if access == 0 { (bytes + copied).copyMemory(from: host, byteCount: length) }
            else { host.copyMemory(from: bytes + copied, byteCount: length) }
            copied += length
        }
        return 0
    }
}
