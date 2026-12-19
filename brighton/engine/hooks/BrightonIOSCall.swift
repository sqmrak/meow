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

    /// Keep synthetic entry points near the top of iOS 5/6 user space. Non-PIE
    /// executables (including Cydia's grep) have real code at 0x1000 and 0x2000.
    static let callbackRegion: UInt32 = 0x7FF0_0000
    static let returnAddress: UInt32 = callbackRegion + 0x2000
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
        guard arguments.count <= 16, frames.count < Self.depthLimit, function & 2 == 0 || function & 1 == 1 else { return false }
        let stackArguments = max(0, arguments.count - 4)
        let gap = max(Self.stackGap, UInt32(stackArguments * 4) + 32)
        let stack = (cpu.registers.sp &- gap) & ~7
        let key = Self.key(cpu, stack: stack)
        guard frames[key] == nil else { return false }
        if arguments.count > 4 {
            for index in 4..<arguments.count {
                do { try cpu.writeData(arguments[index], stack &+ UInt32((index - 4) * 4), width: 4) }
                catch { return false }
            }
        }
        frames[key] = Frame(registers: (0..<13).map { cpu.registers[$0] }, stackPointer: cpu.registers.sp,
                            linkRegister: cpu.registers.lr, entry: cpu.registers.pc, thumb: cpu.cpsr.thumbState, completion: completion)
        for index in 0..<min(arguments.count, 4) { cpu.registers[index] = arguments[index] }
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
