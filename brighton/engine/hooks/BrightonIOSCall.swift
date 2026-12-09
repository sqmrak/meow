import Foundation

/// Runs one ios function on behalf of a native hook
///
/// a native hook cannot allocate ios memory itself, and the ios own
/// allocator has to run in the ios address space. `call` saves the
/// hooked function's registers, points the CPU at the callee with a
/// return address that is itself a native function, and lets translated
/// code run. When the callee returns, the registers come back and
/// `completion` finishes the hooked function: true returns to its
/// caller, false hands the call to the ios own code at the hooked
/// entry point
final class BrightonIOSCall {
    typealias Completion = (ARMv7CPU, UInt32) -> Bool

    private struct Frame {
        let registers: [UInt32]
        let stackPointer: UInt32
        let linkRegister: UInt32
        let entry: UInt32
        let thumb: Bool
        let completion: Completion
    }

    /// Unmapped, so only the native function table ever sees it
    static let returnAddress: UInt32 = 0x0000_2000
    /// iOS code runs below the hooked function's stack pointer, a hook
    /// keeps nothing there
    private static let stackGap: UInt32 = 0x80
    private static let depthLimit = 16

    private var frames: [UInt64: Frame] = [:]

    init(cpu: ARMv7CPU) {
        cpu.nativeFunctions[Self.returnAddress] = { [unowned self] cpu in self.finish(cpu) }
    }

    /// the caller returns false so translated code goes on into `function`,
    /// Thumb code when its bit 0 is set, ARM code otherwise. A failed setup
    /// also returns false: the hooked function then runs in the ios unchanged
    func call(_ function: UInt32, arguments: [UInt32], on cpu: ARMv7CPU, then completion: @escaping Completion) -> Bool {
        guard arguments.count <= 4, frames.count < Self.depthLimit, function & 2 == 0 || function & 1 == 1 else { return false }
        let stack = (cpu.registers.sp &- Self.stackGap) & ~7
        let key = Self.key(cpu, stack: stack)
        guard frames[key] == nil else { return false }
        frames[key] = Frame(registers: (0..<13).map { cpu.registers[$0] }, stackPointer: cpu.registers.sp,
                            linkRegister: cpu.registers.lr, entry: cpu.registers.pc, thumb: cpu.cpsr.thumbState, completion: completion)
        for (index, value) in arguments.enumerated() { cpu.registers[index] = value }
        cpu.registers.sp = stack
        cpu.registers.lr = Self.returnAddress | 1
        cpu.registers.pc = function & ~1
        cpu.cpsr.thumbState = function & 1 != 0
        return false
    }

    private func finish(_ cpu: ARMv7CPU) -> Bool {
        guard let frame = frames.removeValue(forKey: Self.key(cpu, stack: cpu.registers.sp)) else { return false }
        let result = cpu.registers[0]
        for (index, value) in frame.registers.enumerated() { cpu.registers[index] = value }
        cpu.registers.sp = frame.stackPointer
        cpu.registers.lr = frame.linkRegister
        cpu.registers.pc = frame.entry
        cpu.cpsr.thumbState = frame.thumb
        return frame.completion(cpu, result)
    }

    private static func key(_ cpu: ARMv7CPU, stack: UInt32) -> UInt64 {
        UInt64(stack) << 8 | UInt64(cpu.cp15.contextID & 0xFF)
    }
}
