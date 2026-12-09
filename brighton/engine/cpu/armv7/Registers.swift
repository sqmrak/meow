import Foundation

/// the 16 architectural registers ARM code addresses directly: r0-r12
/// general purpose, r13 (SP) stack pointer, r14 (LR) link register, r15
/// (PC) program counter
///
/// the CPU swaps banked SP/LR and FIQ r8-r12 into these live words
/// when the processor mode changes
struct Registers {
    /// the 16 words, in heap storage the CPU owns for its whole life:
    /// translated code (`DBTEngine`) reads and writes ios registers at
    /// fixed offsets from this pointer, while the interpreter goes
    /// through the accessors below. A copy of `Registers` refers to the
    /// same storage
    let storage: UnsafeMutablePointer<UInt32>

    static let pcIndex = 15
    static let lrIndex = 14
    static let spIndex = 13

    /// the same block holds the VFP/Advanced SIMD state after the 16
    /// words, so translated code reaches all of it from one base
    /// register: `D0`...`D31` from `extensionOffset` (`Sn` and `Qn` alias
    /// them, as on the hardware: little-endian halves and pairs), then
    /// FPSCR and FPEXC
    static let extensionOffset = 64
    static let fpscrOffset = 320
    static let fpexcOffset = 324
    // banks follow the existing translated-code layout without moving its offsets
    private static let bankedSPOffset = 328
    private static let bankedLROffset = bankedSPOffset + 32 * 4
    private static let savedStatusOffset = bankedLROffset + 32 * 4
    private static let bankPresenceOffset = savedStatusOffset + 32 * 4
    private static let fiqBankOffset = bankPresenceOffset + 3 * 4
    private static let byteCount = 768

    init() {
        let block = UnsafeMutableRawPointer.allocate(byteCount: Self.byteCount, alignment: 64)
        block.initializeMemory(as: UInt8.self, repeating: 0, count: Self.byteCount)
        storage = block.bindMemory(to: UInt32.self, capacity: 16)
        (block + Self.extensionOffset).bindMemory(to: UInt64.self, capacity: 32)
        (block + Self.fpscrOffset).bindMemory(to: UInt32.self, capacity: 2)
        (block + Self.bankedSPOffset).bindMemory(to: UInt32.self, capacity: 109)
    }

    var bankedSPStorage: UnsafeMutablePointer<UInt32> {
        (UnsafeMutableRawPointer(storage) + Self.bankedSPOffset).assumingMemoryBound(to: UInt32.self)
    }

    var bankedLRStorage: UnsafeMutablePointer<UInt32> {
        (UnsafeMutableRawPointer(storage) + Self.bankedLROffset).assumingMemoryBound(to: UInt32.self)
    }

    private var savedStatusStorage: UnsafeMutablePointer<UInt32> {
        (UnsafeMutableRawPointer(storage) + Self.savedStatusOffset).assumingMemoryBound(to: UInt32.self)
    }

    var bankPresence: UnsafeMutablePointer<UInt32> {
        (UnsafeMutableRawPointer(storage) + Self.bankPresenceOffset).assumingMemoryBound(to: UInt32.self)
    }

    var fiqBankStorage: UnsafeMutablePointer<UInt32> {
        (UnsafeMutableRawPointer(storage) + Self.fiqBankOffset).assumingMemoryBound(to: UInt32.self)
    }

    var sharedBankStorage: UnsafeMutablePointer<UInt32> { fiqBankStorage + 5 }

    @inline(__always)
    private func bankIndex(_ modeBits: UInt32) -> Int {
        precondition(modeBits <= 0x1F, "processor mode must fit five bits")
        return Int(modeBits)
    }

    @inline(__always)
    func bankedStackPointer(_ modeBits: UInt32) -> UInt32 {
        bankedSPStorage[bankIndex(modeBits)]
    }

    @inline(__always)
    func setBankedStackPointer(_ value: UInt32, _ modeBits: UInt32) {
        bankedSPStorage[bankIndex(modeBits)] = value
        bankPresence[0] |= 1 << modeBits
    }

    @inline(__always)
    func bankedLinkRegister(_ modeBits: UInt32) -> UInt32 {
        bankedLRStorage[bankIndex(modeBits)]
    }

    @inline(__always)
    func setBankedLinkRegister(_ value: UInt32, _ modeBits: UInt32) {
        bankedLRStorage[bankIndex(modeBits)] = value
        bankPresence[1] |= 1 << modeBits
    }

    @inline(__always)
    func savedProgramStatus(_ modeBits: UInt32) -> UInt32? {
        let index = bankIndex(modeBits)
        return bankPresence[2] & (1 << modeBits) == 0 ? nil : savedStatusStorage[index]
    }

    @inline(__always)
    func setSavedProgramStatus(_ value: UInt32, _ modeBits: UInt32) {
        savedStatusStorage[bankIndex(modeBits)] = value
        bankPresence[2] |= 1 << modeBits
    }

    /// `D0`...`D31`
    var extensionRegisters: UnsafeMutablePointer<UInt64> {
        (UnsafeMutableRawPointer(storage) + Self.extensionOffset).assumingMemoryBound(to: UInt64.self)
    }

    var fpscr: UInt32 {
        get { (UnsafeMutableRawPointer(storage) + Self.fpscrOffset).load(as: UInt32.self) }
        nonmutating set { (UnsafeMutableRawPointer(storage) + Self.fpscrOffset).storeBytes(of: newValue, as: UInt32.self) }
    }

    var fpexc: UInt32 {
        get { (UnsafeMutableRawPointer(storage) + Self.fpexcOffset).load(as: UInt32.self) }
        nonmutating set { (UnsafeMutableRawPointer(storage) + Self.fpexcOffset).storeBytes(of: newValue, as: UInt32.self) }
    }

    subscript(index: Int) -> UInt32 {
        get {
            precondition((0..<16).contains(index), "Register index out of range: \(index)")
            return storage[index]
        }
        nonmutating set {
            precondition((0..<16).contains(index), "Register index out of range: \(index)")
            storage[index] = newValue
        }
    }

    var pc: UInt32 {
        get { storage[15] }
        nonmutating set { storage[15] = newValue }
    }

    var lr: UInt32 {
        get { storage[14] }
        nonmutating set { storage[14] = newValue }
    }

    var sp: UInt32 {
        get { storage[13] }
        nonmutating set { storage[13] = newValue }
    }

    /// the value an instruction sees when it reads r15 as an operand:
    /// the address of the instruction currently executing, plus 8,
    /// ARM's fetch/decode/execute pipeline convention, not a bug.
    /// `pc` itself always holds the address of the *next* instruction to
    /// fetch, which is what `pcForOperandRead` is derived from
    var pcForOperandRead: UInt32 {
        pc &+ 4
    }

    func reset() {
        storage.update(repeating: 0, count: 16)
    }

    /// Frees the storage; for the owning CPU's `deinit` only
    func deallocate() {
        UnsafeMutableRawPointer(storage).deallocate()
    }

    /// the register file as a raw pointer, for the old JIT's blocks
    func withUnsafeMutableStorage<T>(_ body: (UnsafeMutablePointer<UInt32>) -> T) -> T {
        body(storage)
    }
}
