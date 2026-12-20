import BrightonRust
import Foundation

/// a dynamic binary translator: ios ARMv7 code, compiled a block at a
/// time into AArch64 and run natively, several times faster than
/// interpreting it
///
/// **Shape.** A block is a run of ios instructions from one entry
/// address to its first branch (or anything it doesn't translate), all on
/// one 4 KB page. Translated code keeps ios registers where the
/// interpreter does (`Registers.storage`) and the ios NZCV in the
/// host's NZCV, so the two hand over with no copying beyond the flags.
/// Blocks end by jumping to a dispatcher, itself machine code, that finds
/// the next block through the instruction TLB and a two-way associative
/// table, without returning to Swift; it returns only when the next block
/// isn't translated yet, a device is due (`nextDeviceEventAt`), or
/// something needs the interpreter
///
/// **Memory.** Loads and stores look up the CPU's own software TLB inline
/// , the same entries the interpreter fills, extended with each page's
/// host address, and touch host memory directly. Anything else (a TLB
/// miss, a device register, a page holding translated code for a store, a
/// page-crossing access) "deopts": the block stops before that
/// instruction, with every earlier one's effects complete, and the
/// interpreter runs it, taking any fault exactly as it would anyway.
/// Instructions that touch several words check every page first, so they
/// never deopt halfway
///
/// **Keys.** A block is found by its virtual address, Thumb state and
/// physical page together: its code embeds virtual addresses (return
/// addresses, PC-relative values), and the same physical page can be
/// mapped at different addresses in different processes (dyld's)
///
/// **Invalidation.** Pages that code was translated from are marked in a
/// bitmap the CPU checks on stores (translated stores to them deopt,
/// since the TLB withholds their host address for writes); a store to one
/// discards everything translated from it
final class DBTEngine {
    /// Unretained, and without the checks `unowned` makes on every use,
    /// translated code calls back into the engine for every instruction
    /// it leaves to the interpreter. The CPU owns the engine
    unowned(unsafe) let cpu: ARMv7CPU
    private let region: JITMemory


    /// Byte offsets into `context`; the stubs below load these into fixed
    /// host registers
    enum Context {
        static let registers = 0x00, nzcv = 0x08, thumb = 0x0C, retired = 0x10, limit = 0x18
        static let readTags = 0x20, readHosts = 0x28, writeTags = 0x30, writeHosts = 0x38
        static let executeTags = 0x40, executePages = 0x48, asidMix = 0x50, asidTag = 0x54
        static let table = 0x58, exitITState = 0x60, exitDeopt = 0x64
        static let engine = 0x68, interpretHelper = 0x70, exitReason = 0x78
        /// the exclusive monitor (valid flag, address), and the CP15 thread
        /// ID registers TPIDRURW/TPIDRURO/TPIDRPRW, mirrored from the CPU
        static let monitorValid = 0x80, monitorAddress = 0x84
        static let threadID = 0x88
        /// Nonzero while translated VFP/Advanced SIMD code may run: the
        /// unit is enabled and FPSCR has the standard modes. See
        /// `BlockEmitter.requireVectorUnit`
        static let vectorReady = 0x98
        /// a link request (exit reason 4): the slot's word offset, the
        /// block found for it and that block's key
        static let linkSlot = 0x9C, linkTarget = 0xA0, linkKey = 0xA8
        static let snippetHelper = 0xB0
        /// CPSR control bits mirrored by CPSID and same-mode MSR, the flags are the host's
        static let cpsrControl = 0xB8
        /// the rust TLB refill: its state block and the function (see `refillThunks`)
        static let tlb = 0xC0, refillHelper = 0xC8
        static let ttbr0 = 0xD0, ttbr1 = 0xD4, ttbcr = 0xD8, contextID = 0xDC
        static let userTTBR0 = 0xE0, userTTBCR = 0xE4, cp15Dirty = 0xE8
        static let rustInterpreted = 0xEC, swiftInterpretHelper = 0xF0, systemFlags = 0xFC
        static let size = 0x100
    }

    /// host registers generated code relies on (x18 is the platform's)
    enum Host {
        static let registers = 19, context = 20, readTags = 21, readHosts = 22, writeTags = 23, writeHosts = 24
        static let retired = 25, limit = 26, asidMix = 27, asidTag = 28
    }

    let context: UnsafeMutableRawPointer
    /// two 16-byte entries per set, each holding the
    /// virtual address with the Thumb bit (word 0), the physical page
    /// with bit 0 set (word 1), and the code's address (bytes 8...15)
    let table: UnsafeMutableRawPointer
    private static let tableSets = 1 << 17
    private static let tableBytes = tableSets * 32


    private var entryStub: UnsafeRawPointer!
    private var readFPCR: (@convention(c) () -> UInt64)!
    private var writeFPCR: (@convention(c) (UInt64) -> Void)!

    /// FPCR/FPSCR mode bits (DN, FZ, RMode) of the Advanced SIMD "standard
    /// FPSCR value": default NaN, flush to zero, round to nearest
    static let standardFPCR: UInt64 = 0x0300_0000
    static let fpscrModeMask: UInt32 = 0x03C0_0000
    /// Word offsets of the shared stubs in the region.
    /// A TLB miss in translated code walks the page tables in rust and retries the access, instead of leaving it to the
    /// interpreter. `BRIGHTON_NO_RUST_TLB` turns it off for comparisons; read when the engine is created
    static var rustTLBRefill = ProcessInfo.processInfo.environment["BRIGHTON_NO_RUST_TLB"] == nil

    /// the state block the rust refill reads and fills, and where the thunks that call it are in the region: for each of
    /// read, write and execute, one per host register that holds the address (0 to 7), at `kind * 8 + register`. Empty
    /// without the refill. A thunk saves every register and the flags, calls rust, and returns to the instruction after
    /// its call when the entry could be used, to the one after that when it could not
    private var userBanks: Bool?
    private let tlbState: UnsafeMutablePointer<brighton_tlb>
    private(set) var refillThunks: [Int] = []
    static let refillRegisters = 8

    /// What the rust refill has done since the engine was created, for the developer report
    var refillCounts: (refilled: UInt64, declined: UInt64) { (tlbState.pointee.refilled, tlbState.pointee.declined) }

    /// the worker translates branch successors ahead of execution, late demand compiles on the emulation thread. Off by
    /// default: in 60 s of boot it took 31 to 35 s of cpu against 22 s, made half again as many blocks and kept the
    /// emulation thread busier. BRIGHTON_ASYNC_TRANSLATION=1 turns it on for measurements
    static var asyncTranslation = ProcessInfo.processInfo.environment["BRIGHTON_ASYNC_TRANSLATION"] != nil
    static var rustBlockTranslation = ProcessInfo.processInfo.environment["BRIGHTON_SWIFT_BLOCK_COMPILER"] == nil
    static var rustInterpreter = ProcessInfo.processInfo.environment["BRIGHTON_SWIFT_INTERPRETER"] == nil
    private static let queueLimit = 256
    private var translationQueue: TranslationQueue?
    private let compiler = RustBlockTranslator(collectSuccessors: DBTEngine.asyncTranslation)
    private var settings: TranslationSettings!
    /// keys asked of the thread and not yet back
    private var pending = Set<UInt64>()
    /// speculative code gets executable memory only when the guest actually reaches it
    private var prepared = [TranslationResult?](repeating: nil, count: 64)
    /// bumped by every flush: a block made before one is not used after it
    private var generation = 0
    /// writes seen so far by each ios page that code was made from: a block made from a page that has been written since
    /// the request is not used
    private let pageEpoch: UnsafeMutablePointer<UInt32>

    private(set) var dispatchWord = 0
    private(set) var dispatchLinkWord = 0
    private(set) var exitWord = 0
    /// the routine blocks call to have the interpreter run one instruction (see `emitRuntime`)
    private(set) var interpretWord = 0
    private var runtimeEnd = 0
    /// Bytes of the region in use
    private var cursor = 0
    private let cacheLimit: Int
    private var chunkBytes = 0
    private var currentChunk = 0
    private var highWater = 0
    private var chunkKeys = [[UInt64]](repeating: [], count: 8)
    private var chunkForKey: [UInt64: Int] = [:]
    private var slotsByKey: [UInt64: [Int]] = [:]
    private var slotTargets: [Int: UInt64] = [:]


    /// every translation made since the last flush, by `key(virtual:thumb:page:)`;
    /// nil marks an address whose first instruction isn't translated
    private var translations: [UInt64: UnsafeRawPointer?] = [:]
    /// the keys translated from each physical page, and at each virtual
    /// page
    private var keysByPage: [UInt32: [UInt64]] = [:]
    private var keysByVirtualPage: [UInt32: [UInt64]] = [:]
    /// Chaining: which block each link slot (by word offset) belongs to,
    /// and the slots pointed at each block, put back when it's discarded
    private var slotOwners: [Int: UInt64] = [:]
    private var linksInto: [UInt64: [Int]] = [:]
    private var everTranslated = Set<UInt64>()
    private let codePageBitmap: UnsafeMutablePointer<UInt64>
    private let ramBase: UInt32
    private let ramPages: Int

    struct Statistics {
        var blocksTranslated = 0
        var rustBlocksTranslated = 0
        /// host time of the blocks the rust compiler made (with `measureTranslation`), the rest of `translateNanoseconds` is
        /// the swift translators, plus the rust attempts they took over from
        var rustTranslateNanoseconds: UInt64 = 0
        var rustInterpretedInPlace = 0
        var iosInstructionsTranslated = 0
        /// Blocks translated again after a flush (with `measureTranslation`), and the bytes they took
        var retranslated = 0
        var retranslatedBytes = 0
        var codeBytes = 0
        /// host time spent translating and installing blocks (with `measureTranslation`)
        var translateNanoseconds: UInt64 = 0
        var entries = 0
        var flushes = 0
        var cacheEvictions = 0
        var pagesInvalidated = 0
        /// live blocks dropped by a reclaimed chunk and by a store into a page they were made from, the two reasons a
        /// block is made again
        var evictedBlocks = 0, invalidatedBlocks = 0
        var notTranslatedARM = 0
        var notTranslatedThumb = 0
        var deopts = 0
        var interpretedInPlace = 0
        /// host time inside `interpretInPlace` and how much of it ended in leaving the block, with `timeInterpreted`
        var interpretedNanoseconds: UInt64 = 0, interpretedExitNanoseconds: UInt64 = 0, interpretedExits = 0
        /// in place calls (with `timeInterpreted`) in which the instruction reached a device, walked the page tables after
        /// a TLB miss, or crossed a page: the reasons a memory access was not done by translated code
        var interpretedDevice = 0, interpretedWalks = 0, interpretedSplits = 0
        /// TLB misses that the rust refill fixed without the interpreter, and the ones it left to it
        var tlbRefilled = 0, tlbDeclined = 0
        /// Blocks asked of the translation thread, taken in, and thrown away because the page was written, the code
        /// region flushed or the stop addresses changed meanwhile; and the most requests waiting at once
        var asyncRequests = 0, asyncInstalled = 0, asyncDropped = 0, asyncQueuePeak = 0
        /// 0 deopt or leave after an interpreted instruction, 1 limit,
        /// 2 instruction TLB miss, 3 block table miss, 4 link request
        var exitReasons = [0, 0, 0, 0, 0]
        var links = 0
        var unlinks = 0
        var snippetsRun = 0
        /// Instructions the interpreter ran while translation was on
        /// (with `profileInterpreted`), by where they are: the physical
        /// address, the Thumb bit (bit 32) and why (bits 33...: 0 not
        /// translated, 1 deopt, 2 in place). See `interpretedKinds()`
        var interpretedAt: [UInt64: Int] = [:]
        var interpretedAtDropped = 0
    }
    private(set) var statistics = Statistics()

    /// addresses (breakpoints, native functions) a block mustn't run
    /// through: execution has to come back to `ARMv7CPU.run` before them
    private(set) var stopAddresses: Set<UInt32> = []

    init?(cpu: ARMv7CPU, cacheBytes: Int? = nil) {
        guard let region = JITMemory.shared, let ram = cpu.ramRange else { return nil }
        self.cpu = cpu
        self.region = region
        cacheLimit = min(max(cacheBytes ?? region.size, 1 << 20), region.size) & ~15
        ramBase = ram.base
        ramPages = Int(ram.length >> 12)
        codePageBitmap = .allocate(capacity: (ramPages + 63) / 64)
        codePageBitmap.initialize(repeating: 0, count: (ramPages + 63) / 64)
        context = .allocate(byteCount: Context.size, alignment: 16)
        context.initializeMemory(as: UInt8.self, repeating: 0, count: Context.size)
        tlbState = .allocate(capacity: 1)
        tlbState.initialize(to: brighton_tlb())
        tlbState.pointee.entries = UInt32(ARMv7CPU.tlbEntries)
        tlbState.pointee.ram_base = ram.base
        tlbState.pointee.ram_length = UInt32(truncatingIfNeeded: ram.length)
        tlbState.pointee.ram = cpu.hostAddress(ofPhysicalRAM: ram.base)?.assumingMemoryBound(to: UInt8.self)
        tlbState.pointee.code_pages = UnsafePointer(codePageBitmap)
        tlbState.pointee.all_tags = cpu.tlbTags
        tlbState.pointee.used_asids = cpu.usedASIDs
        pageEpoch = .allocate(capacity: ramPages)
        pageEpoch.initialize(repeating: 0, count: ramPages)
        table = .allocate(byteCount: Self.tableBytes, alignment: 32)
        table.initializeMemory(as: UInt8.self, repeating: 0, count: Self.tableBytes)
        emitRuntime()
        chunkBytes = ((cacheLimit - runtimeEnd) / chunkKeys.count) & ~15
        highWater = runtimeEnd
        rebuildSettings()
        if Self.asyncTranslation {
            // demand and speculation can emit into their scratch buffers at the same time
            let worker = RustBlockTranslator()
            translationQueue = TranslationQueue { request in
                request.page.withUnsafeBytes {
                    Self.makeBlock(virtual: request.virtual, thumb: request.thumb, page: $0.baseAddress!, settings: request.settings, compiler: worker)
                }
            }
        }
        context.storeBytes(of: UInt64(UInt(bitPattern: cpu.registers.storage)), toByteOffset: Context.registers, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: table)), toByteOffset: Context.table, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: tlbState)), toByteOffset: Context.tlb, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: unsafeBitCast(brighton_tlb_refill as @convention(c) (UnsafeMutablePointer<brighton_tlb>?, UInt32, UInt32) -> UInt32,
                                                                      to: UnsafeRawPointer.self))), toByteOffset: Context.refillHelper, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())), toByteOffset: Context.engine, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: unsafeBitCast(Self.interpretHelper, to: UnsafeRawPointer.self))),
                           toByteOffset: Context.interpretHelper, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: unsafeBitCast(Self.interpretHelper, to: UnsafeRawPointer.self))),
                           toByteOffset: Context.swiftInterpretHelper, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: unsafeBitCast(Self.snippetHelper, to: UnsafeRawPointer.self))),
                           toByteOffset: Context.snippetHelper, as: UInt64.self)
        cpu.codePageBitmap = codePageBitmap
        cpu.codeWriteObserver = self
        #if arch(x86_64)
        // the interpreter's floating point runs in the host's default modes, as it did without translation
        cpu.hostFPCR = nil
        #else
        cpu.hostFPCR = (readFPCR, writeFPCR)
        #endif
    }

    deinit {
        // the thread reads ios memory, which must outlive it
        translationQueue?.shutdown()
        pageEpoch.deallocate()
        tlbState.deallocate()
        codePageBitmap.deallocate()
        context.deallocate()
        table.deallocate()
    }


    /// the entry stub (`(context, code) -> Void`, C convention), the
    /// dispatcher (next ios pc in w0, Thumb bit in w1), and the exit
    private func emitRuntime() {
        #if arch(x86_64)
        emitX64Runtime()
        #else
        emitA64Runtime()
        #endif
    }

    #if arch(x86_64)
    // the x64 emitter returns byte offsets instead of arm64 word offsets
    private func emitX64Runtime() {
        var layout = brighton_x64_layout()
        var bytes = [UInt8](repeating: 0, count: 1 << 16)
        let length = Int(bytes.withUnsafeMutableBufferPointer {
            brighton_x64_runtime($0.baseAddress, UInt32($0.count), UInt32(ARMv7CPU.tlbEntries), UInt32(Self.tableSets), &layout)
        })
        precondition(length > 0, "the x86-64 runtime did not assemble")
        writeBytes(Array(bytes[0..<length]), at: 0)
        entryStub = UnsafeRawPointer(region.executable + Int(layout.entry))
        dispatchWord = Int(layout.dispatch)
        dispatchLinkWord = Int(layout.dispatch_link)
        exitWord = Int(layout.exit)
        interpretWord = Int(layout.interpret)
        // the dispatcher refills the instruction tlb in rust whatever BRIGHTON_NO_RUST_TLB says, so the state is kept
        refillThunks = [Int(layout.refill_read), Int(layout.refill_write), Int(layout.refill_execute)]
        runtimeEnd = (length + 63) & ~63
        cursor = runtimeEnd
    }

    #endif

    private func emitA64Runtime() {
        var a = A64Assembler()
        let C = Context.self, H = Host.self
        // Entry
        a.stpPreIndex(x: 29, 30, sp: -96)
        a.stp(x: 19, 20, 31, offset: 16)
        a.stp(x: 21, 22, 31, offset: 32)
        a.stp(x: 23, 24, 31, offset: 48)
        a.stp(x: 25, 26, 31, offset: 64)
        a.stp(x: 27, 28, 31, offset: 80)
        a.add(x: 29, 31, imm: 0)                        // mov x29, sp
        a.mov(x: H.context, x: 0)
        a.ldr(x: H.registers, H.context, offset: C.registers)
        a.ldr(x: H.readTags, H.context, offset: C.readTags)
        a.ldr(x: H.readHosts, H.context, offset: C.readHosts)
        a.ldr(x: H.writeTags, H.context, offset: C.writeTags)
        a.ldr(x: H.writeHosts, H.context, offset: C.writeHosts)
        a.ldr(x: H.retired, H.context, offset: C.retired)
        a.ldr(x: H.limit, H.context, offset: C.limit)
        a.ldr(w: H.asidMix, H.context, offset: C.asidMix)
        a.ldr(w: H.asidTag, H.context, offset: C.asidTag)
        a.ldr(w: 9, H.context, offset: C.nzcv)
        a.msrNZCV(x: 9)
        // Floating point in the standard modes (see `VectorTranslator`),
        // left that way for the thread: switching costs more than the
        // rest of an entry
        let modesSet = a.newLabel()
        a.mrsFPCR(x: 9)
        a.movz(x: 10, UInt16(Self.standardFPCR >> 16), shift: 16)
        a.eor(x: 11, 9, 10)
        a.cbz(x: 11, modesSet)
        a.msrFPCR(x: 10)
        a.bind(modesSet)
        a.br(x: 1)

        // Dispatch: w0 = ios pc, w1 = Thumb (0/1). Never touches NZCV.
        // The linking dispatcher (from an exit that can be chained, with
        // its link slot's word offset in w2) finds the block the same way,
        // then leaves to have the slot patched to it (see `link`)
        let exit = a.newLabel()
        let exitLimit = a.newLabel(), exitTLB = a.newLabel(), exitTable = a.newLabel(), exitLink = a.newLabel()
        let refill = Self.rustTLBRefill
        let executeThunk = a.newLabel()
        for linking in [false, true] {
            if linking {
                dispatchLinkWord = a.position
                a.str(w: 2, H.context, offset: C.linkSlot)
            } else {
                dispatchWord = a.position
            }
            a.str(w: 0, H.registers, offset: 15 * 4)
            a.str(w: 1, H.context, offset: C.thumb)
            // an instruction TLB miss is refilled in rust and the lookup tried again
            let retry = a.newLabel(), miss = refill ? a.newLabel() : exitTLB
            a.bind(retry)
            a.sub(x: 9, H.limit, H.retired)
            a.cbz(x: 9, exitLimit)
            a.tbnz(9, bit: 63, exitLimit)
            a.lsr(w: 9, 0, 12)
            a.eor(w: 9, 9, H.asidMix)
            a.and(w: 9, 9, imm: UInt32(ARMv7CPU.tlbEntries - 1), scratch: 15)
            a.ldr(x: 10, H.context, offset: C.executeTags)
            a.ldr(w: 11, 10, index: 9)
            a.and(w: 12, 0, imm: 0xFFFF_F000, scratch: 15)
            a.orr(w: 12, 12, H.asidTag)
            a.eor(w: 11, 11, 12)
            a.cbnz(w: 11, miss)
            a.ldr(x: 10, H.context, offset: C.executePages)
            a.ldr(w: 11, 10, index: 9)
            a.orr(w: 11, 11, imm: 1, scratch: 15)
            a.orr(w: 12, 0, 1)
            a.eor(w: 13, 12, 12, .lsr, 15)
            a.and(w: 13, 13, imm: UInt32(Self.tableSets - 1), scratch: 15)
            a.ldr(x: 10, H.context, offset: C.table)
            a.add(x: 10, 10, 13, lsl: 5)
            let hit = a.newLabel()
            a.ldp(x: 13, 14, 10, offset: 0)
            a.orr(x: 12, 12, 11, lsl: 32)
            a.eor(x: 13, 13, 12)
            a.cbz(x: 13, hit)
            a.ldp(x: 13, 14, 10, offset: 16)
            a.eor(x: 13, 13, 12)
            a.cbnz(x: 13, exitTable)
            a.bind(hit)
            if linking {
                a.str(x: 14, H.context, offset: C.linkTarget)
                a.str(x: 12, H.context, offset: C.linkKey)
                a.b(exitLink)
            } else {
                a.br(x: 14)
            }
            if refill {
                a.bind(miss)
                a.bl(executeThunk)
                a.b(retry)
                a.b(exitTLB)
            }
        }
        for (label, reason) in [(exitLimit, 1), (exitTLB, 2), (exitTable, 3), (exitLink, 4)] {
            a.bind(label)
            a.mov(w: 9, UInt32(reason))
            a.str(w: 9, H.context, offset: C.exitReason)
            a.b(exit)
        }

        // Exit
        a.bind(exit)
        exitWord = a.position
        a.mrsNZCV(x: 9)
        a.str(w: 9, H.context, offset: C.nzcv)
        a.str(x: H.retired, H.context, offset: C.retired)
        a.ldp(x: 27, 28, 31, offset: 80)
        a.ldp(x: 25, 26, 31, offset: 64)
        a.ldp(x: 23, 24, 31, offset: 48)
        a.ldp(x: 21, 22, 31, offset: 32)
        a.ldp(x: 19, 20, 31, offset: 16)
        a.ldpPostIndex(x: 29, 30, sp: 96)
        a.ret()

        // the interpreter for one instruction of a block, called with `bl` by the code the block carries for each access or
        // instruction it does not translate: w9 = its address, w1 = the next instruction's address, w15 = how many
        // instructions of the block ran before it. It returns to the caller when the instruction went on to the next one.
        // When the interpreter changed course the block is left here, with the instruction counted, as the exit expects.
        // Each call site was 14 words of this, and blocks had one per memory access
        let interpretLeave = a.newLabel()
        interpretWord = a.position
        a.str(w: 9, H.registers, offset: 15 * 4)
        a.mrsNZCV(x: 9)
        a.str(w: 9, H.context, offset: C.nzcv)
        a.add(x: 9, H.retired, 15)
        a.str(x: 9, H.context, offset: C.retired)
        a.stpPreIndex(x: 15, 30, sp: -16)
        a.mov(x: 0, x: H.context)
        a.ldr(x: 16, H.context, offset: C.interpretHelper)
        a.blr(x: 16)
        a.ldpPostIndex(x: 15, 30, sp: 16)
        a.ldr(w: 9, H.context, offset: C.nzcv)
        a.msrNZCV(x: 9)
        a.ldr(x: H.limit, H.context, offset: C.limit)
        a.cbnz(w: 0, interpretLeave)
        a.ret()
        a.bind(interpretLeave)
        a.add(x: H.retired, H.retired, 15)
        a.add(x: H.retired, H.retired, imm: 1)
        a.b(exit)

        // for the interpreter (`ARMv7CPU.hostFPCR`)
        let readFPCRWord = a.position
        a.mrsFPCR(x: 0)
        a.ret()
        let writeFPCRWord = a.position
        a.msrFPCR(x: 0)
        a.ret()

        if refill {
            refillThunks = Array(repeating: 0, count: 3 * Self.refillRegisters)
            for kind in 0..<3 {
                for register in 0..<Self.refillRegisters {
                    if kind == 2 && register == 0 { a.bind(executeThunk) }
                    refillThunks[kind * Self.refillRegisters + register] = a.position
                    Self.emitRefillThunk(&a, address: register, kind: kind)
                }
            }
        }

        let words = a.finalizedWords()
        write(words, at: 0)
        entryStub = UnsafeRawPointer(region.executable)
        readFPCR = unsafeBitCast(region.executable + readFPCRWord * 4, to: (@convention(c) () -> UInt64).self)
        writeFPCR = unsafeBitCast(region.executable + writeFPCRWord * 4, to: (@convention(c) (UInt64) -> Void).self)
        runtimeEnd = (words.count * 4 + 63) & ~63
        cursor = runtimeEnd
    }

    /// Calls the rust refill for the ios address in host register `address`, for a read, write or execute (`kind` 0 to 2),
    /// from anywhere in generated code with `bl`. Every register but the stack pointer comes back as it was, and the flags
    /// too, because the instruction that missed is half done. The vector registers are not saved: the refill never
    /// touches them, which scripts/check_rust_registers.py checks in the compiled library. It returns to the instruction
    /// after the `bl` when the refill left a usable entry and to the one after that when it did not: the caller puts
    /// `b retry` there, and the way to the interpreter after it
    private static func emitRefillThunk(_ a: inout A64Assembler, address: Int, kind: Int) {
        let C = Context.self, H = Host.self
        // x0...x17 at 0, the flags at 144, x29 and x30 at 160
        let frame = 176
        a.sub(x: 31, 31, imm: UInt32(frame))
        for pair in 0..<9 { a.stp(x: pair * 2, pair * 2 + 1, 31, offset: pair * 16) }
        a.stp(x: 29, 30, 31, offset: 160)
        a.mrsNZCV(x: 16)
        a.str(x: 16, 31, offset: 144)
        a.mov(w: 1, w: address)
        a.ldr(x: 0, H.context, offset: C.tlb)
        a.mov(w: 2, UInt32(kind))
        a.ldr(x: 16, H.context, offset: C.refillHelper)
        a.blr(x: 16)
        let usable = a.newLabel()
        a.cbnz(w: 0, usable)
        a.ldr(x: 16, 31, offset: 168)
        a.add(x: 16, 16, imm: 4)
        a.str(x: 16, 31, offset: 168)
        a.bind(usable)
        a.ldr(x: 16, 31, offset: 144)
        a.msrNZCV(x: 16)
        a.ldp(x: 29, 30, 31, offset: 160)
        for pair in 0..<9 { a.ldp(x: pair * 2, pair * 2 + 1, 31, offset: pair * 16) }
        a.add(x: 31, 31, imm: UInt32(frame))
        a.ret()
    }

    private func writeBytes(_ bytes: [UInt8], at offset: Int) {
        region.write(at: offset, length: bytes.count) { base in
            bytes.withUnsafeBytes { base.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }
    }

    private func write(_ words: [UInt32], at offset: Int) {
        region.write(at: offset, length: words.count * 4) { base in
            words.withUnsafeBytes { base.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }
    }


    @inline(__always)
    private static func key(virtual: UInt32, thumb: Bool, page: UInt32) -> UInt64 {
        UInt64(virtual | (thumb ? 1 : 0)) | UInt64(page | 1) << 32
    }

    @inline(__always)
    private static func tableIndex(_ virtualKey: UInt32) -> Int {
        Int((virtualKey ^ (virtualKey >> 15)) & UInt32(tableSets - 1))
    }

    private func install(_ key: UInt64, code: UnsafeRawPointer) {
        let entry = table + Self.tableIndex(UInt32(truncatingIfNeeded: key)) * 32
        // retain the previous mapping when two hot targets share an index
        if entry.load(as: UInt64.self) != 0 {
            (entry + 16).copyMemory(from: entry, byteCount: 16)
        }
        entry.storeBytes(of: key, as: UInt64.self)
        entry.storeBytes(of: UInt64(UInt(bitPattern: code)), toByteOffset: 8, as: UInt64.self)
    }

    private func uninstall(_ key: UInt64) {
        let entry = table + Self.tableIndex(UInt32(truncatingIfNeeded: key)) * 32
        if entry.load(as: UInt64.self) == key {
            entry.storeBytes(of: 0, as: UInt64.self)
        } else if entry.load(fromByteOffset: 16, as: UInt64.self) == key {
            entry.storeBytes(of: 0, toByteOffset: 16, as: UInt64.self)
        }
    }


    enum RunResult {
        /// Nothing translated at the pc: interpret
        case notTranslated
        /// translated code ran up to a block it couldn't continue into
        case ran
        /// translated code stopped before an instruction the interpreter
        /// has to run (a TLB miss, a device, ...): interpret it next
        case deopted
    }

    // the TLB arrays outlive the engine, only a privilege switch changes their offsets
    private func selectBanks(user: Bool) {
        let C = Context.self
        let bank = ARMv7CPU.tlbEntries
        let privilege = user ? 1 : 0
        func tags(_ kind: Int) -> UInt64 { UInt64(UInt(bitPattern: cpu.tlbTags + (kind + privilege) * bank)) }
        func hosts(_ kind: Int) -> UInt64 { UInt64(UInt(bitPattern: UnsafeRawPointer(cpu.tlbHosts + (kind + privilege) * bank))) }
        context.storeBytes(of: tags(0), toByteOffset: C.readTags, as: UInt64.self)
        context.storeBytes(of: hosts(0), toByteOffset: C.readHosts, as: UInt64.self)
        context.storeBytes(of: tags(2), toByteOffset: C.writeTags, as: UInt64.self)
        context.storeBytes(of: hosts(2), toByteOffset: C.writeHosts, as: UInt64.self)
        context.storeBytes(of: tags(4), toByteOffset: C.executeTags, as: UInt64.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: cpu.tlbPages + (4 + privilege) * bank)), toByteOffset: C.executePages, as: UInt64.self)
        userBanks = user
        guard !refillThunks.isEmpty else { return }
        let state = tlbState
        state.pointee.privileged = user ? 0 : 1
        state.pointee.tags = (cpu.tlbTags + privilege * bank, cpu.tlbTags + (2 + privilege) * bank, cpu.tlbTags + (4 + privilege) * bank)
        state.pointee.pages = (cpu.tlbPages + privilege * bank, cpu.tlbPages + (2 + privilege) * bank, cpu.tlbPages + (4 + privilege) * bank)
        state.pointee.hosts = (cpu.tlbHosts + privilege * bank, cpu.tlbHosts + (2 + privilege) * bank, cpu.tlbHosts + (4 + privilege) * bank)
    }

    func run(budget: UInt64) -> RunResult {
        if let queue = translationQueue, queue.hasResults { collectFinished() }
        let pc = cpu.registers.pc
        let thumb = cpu.cpsr.thumbState
        guard !stopAddresses.contains(pc), let code = code(at: pc, thumb: thumb) else {
            if thumb { statistics.notTranslatedThumb += 1 } else { statistics.notTranslatedARM += 1 }
            if Self.tallyInterpreted { noteInterpreted(pc: pc, thumb: thumb, reason: 0) }
            return .notTranslated
        }

        let user = cpu.cpsr.rawValue & ARMv7CPU.modeBitsMask == ARMv7CPU.userModeBits
        if userBanks != user { selectBanks(user: user) }
        let mix = ((cpu.cp15.contextID & 0xFF) &* 0x9E37_79B1) >> 20
        let deviceLimit = cpu.nextDeviceEventAt == .max ? UInt64.max : cpu.nextDeviceEventAt &- cpu.idleInstructionsSkipped
        let limit = min(deviceLimit, cpu.retiredInstructionCount &+ budget)
        let C = Context.self
        context.storeBytes(of: cpu.cpsr.rawValue & 0xF000_0000, toByteOffset: C.nzcv, as: UInt32.self)
        context.storeBytes(of: thumb ? 1 : 0, toByteOffset: C.thumb, as: UInt32.self)
        context.storeBytes(of: cpu.retiredInstructionCount, toByteOffset: C.retired, as: UInt64.self)
        context.storeBytes(of: limit, toByteOffset: C.limit, as: UInt64.self)
        context.storeBytes(of: mix, toByteOffset: C.asidMix, as: UInt32.self)
        context.storeBytes(of: cpu.tlbTagContext, toByteOffset: C.asidTag, as: UInt32.self)
        cpu.markASIDUsed()
        if !refillThunks.isEmpty {
            let state = tlbState
            state.pointee.ttbr0 = cpu.cp15.ttbr0
            state.pointee.ttbr1 = cpu.cp15.ttbr1
            state.pointee.ttbcr = cpu.cp15.ttbcr
            state.pointee.dacr = cpu.cp15.dacr
            state.pointee.asid_mix = mix
            state.pointee.asid_tag = cpu.tlbTagContext
        }
        syncIn()
        // a nonzero IT state or deopt always leaves native code before the next dispatch
        context.storeBytes(of: 0, toByteOffset: C.exitITState, as: UInt32.self)
        context.storeBytes(of: 0, toByteOffset: C.exitDeopt, as: UInt32.self)
        context.storeBytes(of: 0, toByteOffset: C.exitReason, as: UInt32.self)
        context.storeBytes(of: UInt32(0), toByteOffset: C.rustInterpreted, as: UInt32.self)

        typealias Entry = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Void
        unsafeBitCast(entryStub, to: Entry.self)(context, code)
        statistics.entries += 1
        takeTLBInvalidation()
        let rustInterpreted = Int(context.load(fromByteOffset: C.rustInterpreted, as: UInt32.self))
        statistics.rustInterpretedInPlace += rustInterpreted
        statistics.interpretedInPlace += rustInterpreted
        statistics.tlbRefilled = Int(tlbState.pointee.refilled)
        statistics.tlbDeclined = Int(tlbState.pointee.declined)

        let reason = Int(context.load(fromByteOffset: C.exitReason, as: UInt32.self))
        statistics.exitReasons[min(reason, 4)] += 1
        if reason == 4 {
            link(slot: Int(context.load(fromByteOffset: C.linkSlot, as: UInt32.self)),
                 to: UnsafeRawPointer(bitPattern: UInt(context.load(fromByteOffset: C.linkTarget, as: UInt64.self)))!,
                 key: context.load(fromByteOffset: C.linkKey, as: UInt64.self))
        }
        syncOut()
        takeMasks()
        let nzcv = context.load(fromByteOffset: C.nzcv, as: UInt32.self)
        cpu.cpsr.rawValue = (cpu.cpsr.rawValue & 0x0FFF_FFFF) | (nzcv & 0xF000_0000)
        cpu.cpsr.thumbState = context.load(fromByteOffset: C.thumb, as: UInt32.self) != 0
        cpu.itState = UInt8(truncatingIfNeeded: context.load(fromByteOffset: C.exitITState, as: UInt32.self))
        cpu.retiredInstructionCount = context.load(fromByteOffset: C.retired, as: UInt64.self)
        if context.load(fromByteOffset: C.exitDeopt, as: UInt32.self) != 0 {
            statistics.deopts += 1
            if Self.tallyInterpreted { noteInterpreted(pc: cpu.registers.pc, thumb: cpu.cpsr.thumbState, reason: 1) }
            return .deopted
        }
        return .ran
    }


    /// the exclusive monitor, the thread ID registers and whether vector
    /// code may run, into the context
    private func syncIn() {
        let C = Context.self
        let helper = Self.rustInterpreter && !Self.timeInterpreted && !Self.profileInterpreted
            ? unsafeBitCast(brighton_interpret_in_place as @convention(c) (UnsafeMutableRawPointer?, UInt32) -> UInt32, to: UnsafeRawPointer.self)
            : unsafeBitCast(Self.interpretHelper, to: UnsafeRawPointer.self)
        context.storeBytes(of: UInt64(UInt(bitPattern: helper)), toByteOffset: C.interpretHelper, as: UInt64.self)
        let system: UInt32 = (cpu.mmuEnabled ? 1 : 0) | (cpu.irqAsserted ? 2 : 0) | (cpu.fiqAsserted ? 4 : 0)
        context.storeBytes(of: system, toByteOffset: C.systemFlags, as: UInt32.self)
        context.storeBytes(of: cpu.exclusiveMonitorAddress == nil ? 0 : 1, toByteOffset: C.monitorValid, as: UInt32.self)
        context.storeBytes(of: cpu.exclusiveMonitorAddress ?? 0, toByteOffset: C.monitorAddress, as: UInt32.self)
        let vectorReady = cpu.fpexc & ARMv7CPU.fpexcEnableBit != 0 && cpu.fpscr & Self.fpscrModeMask == UInt32(Self.standardFPCR)
        context.storeBytes(of: vectorReady ? 1 : 0, toByteOffset: C.vectorReady, as: UInt32.self)
        context.storeBytes(of: cpu.cpsr.rawValue & 0x0FFF_FFDF, toByteOffset: C.cpsrControl, as: UInt32.self)
        let threadIDs = cpu.cp15.threadIDs
        context.storeBytes(of: threadIDs.0, toByteOffset: C.threadID, as: UInt32.self)
        context.storeBytes(of: threadIDs.1, toByteOffset: C.threadID + 4, as: UInt32.self)
        context.storeBytes(of: threadIDs.2, toByteOffset: C.threadID + 8, as: UInt32.self)
        context.storeBytes(of: cpu.cp15.ttbr0, toByteOffset: C.ttbr0, as: UInt32.self)
        context.storeBytes(of: cpu.cp15.ttbr1, toByteOffset: C.ttbr1, as: UInt32.self)
        context.storeBytes(of: cpu.cp15.ttbcr, toByteOffset: C.ttbcr, as: UInt32.self)
        context.storeBytes(of: cpu.cp15.contextID, toByteOffset: C.contextID, as: UInt32.self)
        let faults = cpu.cp15.faults
        tlbState.pointee.faults = (faults.0, faults.1, faults.2, faults.3)
        tlbState.pointee.vectors = cpu.exceptionVectorBaseAddress
        context.storeBytes(of: cpu.cp15.userTTBR0, toByteOffset: C.userTTBR0, as: UInt32.self)
        context.storeBytes(of: cpu.cp15.userTTBCR, toByteOffset: C.userTTBCR, as: UInt32.self)
        context.storeBytes(of: UInt32(0), toByteOffset: C.cp15Dirty, as: UInt32.self)
    }

    /// pages the rust interpreter invalidated (it leaves the block after one): the cpu forgets what it cached of them
    @inline(__always)
    private func takeTLBInvalidation() {
        if tlbState.pointee.invalidated != 0 {
            tlbState.pointee.invalidated = 0
            cpu.noteTLBInvalidated()
        }
    }

    /// translated CPSID and MSR write the control mirror, bank and Thumb changes still use the interpreter
    private static let controlBits: UInt32 = 0x0FFF_FFDF

    private func takeMasks() {
        let mirrored = context.load(fromByteOffset: Context.cpsrControl, as: UInt32.self)
        cpu.cpsr.rawValue = (cpu.cpsr.rawValue & ~Self.controlBits) | (mirrored & Self.controlBits)
    }

    /// the exclusive monitor, back to the CPU (translated code never
    /// writes the thread ID registers)
    private func syncOut() {
        let C = Context.self
        cpu.exclusiveMonitorAddress = context.load(fromByteOffset: C.monitorValid, as: UInt32.self) != 0
            ? context.load(fromByteOffset: C.monitorAddress, as: UInt32.self) : nil
        if context.load(fromByteOffset: C.cp15Dirty, as: UInt32.self) != 0 {
            cpu.cp15.takeTranslated(ttbr0: context.load(fromByteOffset: C.ttbr0, as: UInt32.self),
                                    ttbcr: context.load(fromByteOffset: C.ttbcr, as: UInt32.self),
                                    contextID: context.load(fromByteOffset: C.contextID, as: UInt32.self),
                                    userTTBR0: context.load(fromByteOffset: C.userTTBR0, as: UInt32.self),
                                    userTTBCR: context.load(fromByteOffset: C.userTTBCR, as: UInt32.self),
                                    threadIDs: (context.load(fromByteOffset: C.threadID, as: UInt32.self),
                                                context.load(fromByteOffset: C.threadID + 4, as: UInt32.self),
                                                context.load(fromByteOffset: C.threadID + 8, as: UInt32.self)))
            context.storeBytes(of: UInt32(0), toByteOffset: C.cp15Dirty, as: UInt32.self)
        }
    }


    /// Called from translated code to have the interpreter run the
    /// instruction at the ios pc (one the translator doesn't handle, or
    /// one whose memory access needs the interpreter), with the context's
    /// NZCV and retired count. Returns 0 if the block can carry on
    /// (execution continued at `expectedNext` in the same state), 1 if it
    /// has to leave, the context then describes where the CPU is
    static let interpretHelper: @convention(c) (UnsafeMutableRawPointer, UInt32) -> UInt32 = { context, expectedNext in
        let engine = Unmanaged<DBTEngine>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(context.load(fromByteOffset: Context.engine, as: UInt64.self)))!)
            .takeUnretainedValue()
        return engine.interpretInPlace(expectedNext: expectedNext)
    }

    /// Debugging: times every in-place interpretation (two clock reads each)
    static var timeInterpreted = false

    private func interpretInPlace(expectedNext: UInt32) -> UInt32 {
        guard Self.timeInterpreted else { return interpretInPlaceUntimed(expectedNext: expectedNext) }
        let started = DispatchTime.now().uptimeNanoseconds
        let result = interpretInPlaceUntimed(expectedNext: expectedNext)
        let spent = DispatchTime.now().uptimeNanoseconds &- started
        statistics.interpretedNanoseconds &+= spent
        if result != 0 { statistics.interpretedExitNanoseconds &+= spent; statistics.interpretedExits += 1 }
        return result
    }

    private func interpretInPlaceUntimed(expectedNext: UInt32) -> UInt32 {
        let C = Context.self
        // untimed calls already tried rust before entering the swift fallback
        if Self.timeInterpreted && Self.rustInterpreter && !Self.profileInterpreted {
            let result = brighton_interpret_try(context, expectedNext)
            if result != 2 { takeTLBInvalidation(); return result }
        }
        if Self.tallyInterpreted {
            // the registers of the context are the running block's, translated code stored the pc before the call
            let registers = context.load(fromByteOffset: C.registers, as: UnsafeMutablePointer<UInt32>.self)
            noteInterpreted(pc: registers[15], thumb: context.load(fromByteOffset: C.thumb, as: UInt32.self) != 0, reason: 2)
        }
        cpu.cpsr.rawValue = (cpu.cpsr.rawValue & 0x0FFF_FFFF) | (context.load(fromByteOffset: C.nzcv, as: UInt32.self) & 0xF000_0000)
        // translated code only brings the CPU's T bit up to date when it
        // leaves; the current block's state is the dispatcher's
        cpu.cpsr.thumbState = context.load(fromByteOffset: C.thumb, as: UInt32.self) != 0
        cpu.retiredInstructionCount = context.load(fromByteOffset: C.retired, as: UInt64.self)
        takeMasks()
        syncOut()
        let stateBefore = cpu.cpsr.rawValue & 0x3F
        let translationBefore = (cpu.cp15.sctlr, cpu.cp15.ttbr0, cpu.cp15.ttbr1, cpu.cp15.ttbcr, cpu.cp15.dacr, cpu.cp15.contextID)
        let tlbGeneration = cpu.tlbGeneration
        let vectorReadyBefore = context.load(fromByteOffset: C.vectorReady, as: UInt32.self)
        let pagesBefore = statistics.pagesInvalidated
        let busBefore = cpu.busAccesses, walksBefore = cpu.pageWalks, splitsBefore = cpu.splitAccesses
        cpu.step()
        if Self.timeInterpreted {
            if cpu.busAccesses != busBefore { statistics.interpretedDevice += 1 }
            if cpu.pageWalks != walksBefore { statistics.interpretedWalks += 1 }
            if cpu.splitAccesses != splitsBefore { statistics.interpretedSplits += 1 }
        }
        syncIn()
        statistics.interpretedInPlace += 1
        context.storeBytes(of: cpu.cpsr.rawValue & 0xF000_0000, toByteOffset: C.nzcv, as: UInt32.self)
        context.storeBytes(of: cpu.cpsr.thumbState ? 1 : 0, toByteOffset: C.thumb, as: UInt32.self)
        context.storeBytes(of: UInt32(cpu.itState), toByteOffset: C.exitITState, as: UInt32.self)
        context.storeBytes(of: 0, toByteOffset: C.exitDeopt, as: UInt32.self)
        // Devices due sooner (WFI skipped time), or an interrupt now
        // wanted: leave at the next dispatch
        var limit = context.load(fromByteOffset: C.limit, as: UInt64.self)
        if cpu.nextDeviceEventAt != .max { limit = min(limit, cpu.nextDeviceEventAt &- cpu.idleInstructionsSkipped) }
        if (cpu.irqAsserted && !cpu.cpsr.irqDisabled) || (cpu.fiqAsserted && !cpu.cpsr.fiqDisabled) || cpu.idleBlocked { limit = 0 }
        context.storeBytes(of: limit, toByteOffset: C.limit, as: UInt64.self)
        let translationAfter = (cpu.cp15.sctlr, cpu.cp15.ttbr0, cpu.cp15.ttbr1, cpu.cp15.ttbcr, cpu.cp15.dacr, cpu.cp15.contextID)
        let carryOn = cpu.lastError == nil && cpu.itState == 0 && cpu.cpsr.rawValue & 0x3F == stateBefore
            && cpu.registers.pc == expectedNext && translationBefore == translationAfter && cpu.tlbGeneration == tlbGeneration
            && !cpu.idleBlocked && statistics.pagesInvalidated == pagesBefore
            && context.load(fromByteOffset: C.vectorReady, as: UInt32.self) == vectorReadyBefore
        return carryOn ? 0 : 1
    }

    /// Debugging: the host code a block at `virtual` would get, without
    /// installing it (placed as if at the region's start)
    func inspectTranslation(virtual: UInt32, thumb: Bool) -> (words: [UInt32], iosInstructions: Int)? {
        guard let physical = try? cpu.translatedAddress(virtual, access: .execute), let pageHost = ramHost(physical & 0xFFFF_F000),
              let block = Self.makeBlock(virtual: virtual, thumb: thumb, page: UnsafeRawPointer(pageHost),
                                         settings: TranslationSettings(stopAddresses: [], snippets: snippetTable, dispatchWord: dispatchWord,
                                                                       dispatchLinkWord: dispatchLinkWord, exitWord: exitWord, interpretWord: interpretWord, refillThunks: refillThunks)) else { return nil }
        return (block.placed(at: runtimeEnd / 4), block.instructions)
    }

    /// Debugging: every block translated since the last flush, as (region
    /// offset, byte length, ios address with the Thumb bit).
    /// With it, blocks also count their entries (see `iosProfile`)
    static var recordBlocks = false
    private(set) var blockRecords: [(offset: Int, length: Int, ios: UInt32, instructions: Int)] = []
    private static let maxCountedBlocks = 1 << 21
    private lazy var blockCounters: UnsafeMutablePointer<UInt64> = {
        let counters = UnsafeMutablePointer<UInt64>.allocate(capacity: Self.maxCountedBlocks)
        counters.initialize(repeating: 0, count: Self.maxCountedBlocks)
        return counters
    }()
    /// iOS instructions run by translated code since the last reset, by
    /// block address (with the Thumb bit), counting every entry as the
    /// whole block, a side exit makes it an overestimate
    private var retiredByBlock: [UInt32: UInt64] = [:]
    /// Translations by how often they were entered before the next profile fold: 0, 1, 2 to 3, 4 to 15, 16 or more
    private(set) var entryBuckets = [Int](repeating: 0, count: 5)

    private func foldBlockCounts() {
        for (index, record) in blockRecords.enumerated() where index < Self.maxCountedBlocks {
            let entries = blockCounters[index]
            entryBuckets[entries == 0 ? 0 : entries == 1 ? 1 : entries < 4 ? 2 : entries < 16 ? 3 : 4] += 1
            guard entries != 0 else { continue }
            retiredByBlock[record.ios, default: 0] += entries &* UInt64(record.instructions)
            blockCounters[index] = 0
        }
    }

    /// Debugging: `retiredByBlock`, then zeroed
    func iosProfile() -> [UInt32: UInt64] {
        foldBlockCounts()
        defer { retiredByBlock = [:] }
        return retiredByBlock
    }

    /// Debugging: the code region as it stands, its address and the
    /// bytes in use, for matching host samples to translated code
    func regionContents() -> (address: UInt, bytes: Data) {
        (UInt(bitPattern: region.executable), Data(bytes: region.executable, count: highWater))
    }


    /// Native code that translated code runs in place of a stretch of
    /// ios code (a hot loop), calling it directly rather than leaving,
    /// what a native function (`ARMv7CPU.nativeFunctions`) can't do from
    /// the middle of a function, and costs an exit for at its start. The
    /// body works on the CPU's state and returns true with the ios code
    /// done, the registers, flags and memory as it would have left them
    /// (the ios pc aside: translated code goes on at `exit`); false,
    /// having changed nothing, for the ios code to run instead. It sees
    /// the retired count as it stands there (a device read may depend on
    /// the time), and mustn't change device or interrupt state
    private struct Snippet {
        let exit: UInt32
        let body: (ARMv7CPU) -> Bool
    }
    private var snippets: [Snippet] = []
    /// By address with the Thumb bit: the snippet's index and exit
    private var snippetTable: [UInt32: (index: Int, exit: UInt32)] = [:]

    func registerSnippet(at virtual: UInt32, thumb: Bool, exit: UInt32, body: @escaping (ARMv7CPU) -> Bool) {
        snippetTable[virtual | (thumb ? 1 : 0)] = (snippets.count, exit)
        snippets.append(Snippet(exit: exit, body: body))
        rebuildSettings()
        // Translations that ran through it are retranslated with the call
        discardIndexed(keysByVirtualPage.removeValue(forKey: virtual & 0xFFFF_F000) ?? [])
    }

    /// Called from translated code: runs snippet `index` with the
    /// context's flags; 1 if it did the work, 0 if the ios code must
    static let snippetHelper: @convention(c) (UnsafeMutableRawPointer, UInt32) -> UInt32 = { context, index in
        let engine = Unmanaged<DBTEngine>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(context.load(fromByteOffset: Context.engine, as: UInt64.self)))!)
            .takeUnretainedValue()
        return engine.runSnippet(Int(index))
    }

    private func runSnippet(_ index: Int) -> UInt32 {
        let C = Context.self
        let flags = context.load(fromByteOffset: C.nzcv, as: UInt32.self) & 0xF000_0000
        cpu.cpsr.rawValue = (cpu.cpsr.rawValue & 0x0FFF_FFFF) | flags
        cpu.retiredInstructionCount = context.load(fromByteOffset: C.retired, as: UInt64.self)
        takeMasks()
        syncOut()
        guard snippets[index].body(cpu) else { return 0 }
        statistics.snippetsRun += 1
        context.storeBytes(of: cpu.cpsr.rawValue & 0xF000_0000, toByteOffset: C.nzcv, as: UInt32.self)
        return 1
    }

    /// Debugging: tally what the interpreter runs instead
    static var profileInterpreted = false

    /// Times translation and counts what is translated again after a flush: the developer option "collect data".
    /// Unlike `profileInterpreted` it keeps no per-instruction tally
    static var measureTranslation = false

    /// the tally by address behind `interpretedKinds`, kept in a profiled run and in a measured one
    static var tallyInterpreted: Bool { profileInterpreted || timeInterpreted }
    private static let tallyLimit = 400_000

    private func noteInterpreted(pc: UInt32, thumb: Bool, reason: UInt64) {
        guard let physical = try? cpu.translatedAddress(pc, access: .execute) else { return }
        let key = UInt64(physical) | (thumb ? 1 << 32 : 0) | reason << 33
        // a phone run must not grow the tally without bound, new addresses stop at a limit and are counted
        if statistics.interpretedAt[key] == nil && statistics.interpretedAt.count >= Self.tallyLimit { statistics.interpretedAtDropped += 1; return }
        statistics.interpretedAt[key, default: 0] += 1
    }

    /// the kinds the interpreter ran most, as `calls<TAB>kind` lines, decoded from the hottest addresses: all of them
    /// would take too long on the emulation thread. `rest` says how many calls the lines leave out
    func interpretedTable(addresses: Int = 3000, lines: Int = 40) -> [String] {
        guard !statistics.interpretedAt.isEmpty else { return [] }
        let hottest = statistics.interpretedAt.sorted { $0.value > $1.value }.prefix(addresses)
        let kinds = interpretedKinds(Dictionary(uniqueKeysWithValues: hottest.map { ($0.key, $0.value) }))
        let total = statistics.interpretedAt.values.reduce(0, +)
        let shown = kinds.values.reduce(0, +)
        var table = kinds.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(lines).map { "\($0.value)\t\($0.key)" }
        if total > shown { table.append("\(total - shown)\tother addresses (\(statistics.interpretedAt.count - hottest.count) of them)") }
        if statistics.interpretedAtDropped > 0 { table.append("\(statistics.interpretedAtDropped)\taddresses over the tally limit") }
        // the hottest single addresses with their raw instruction, to see which encoding the translator left out
        table.append("## самые частые адреса: вызовов, адрес, слово")
        for (key, count) in hottest.prefix(40) {
            let physical = UInt32(truncatingIfNeeded: key), thumb = key >> 32 & 1 != 0
            guard let page = ramHost(physical & 0xFFFF_F000) else { continue }
            let offset = Int(physical & 0xFFF)
            let word: String
            if thumb {
                let hw0 = page.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                let hw1: UInt16 = offset <= 0xFFC ? page.loadUnaligned(fromByteOffset: offset + 2, as: UInt16.self) : 0
                word = "T " + String(hw0, radix: 16) + " " + String(hw1, radix: 16)
            } else {
                word = "A " + String(page.loadUnaligned(fromByteOffset: offset & ~3, as: UInt32.self), radix: 16)
            }
            table.append("\(count)\t\(["", "deopt ", "in place "][Int(key >> 33 & 3)])\(String(physical, radix: 16))\t\(word)")
        }
        return table
    }

    /// `statistics.interpretedAt` by the kind of instruction (its decoded
    /// case name, prefixed with why it was interpreted), decoding each
    /// address as it is now
    func interpretedKinds(_ counts: [UInt64: Int]) -> [String: Int] {
        var kinds: [String: Int] = [:]
        for (key, count) in counts {
            let physical = UInt32(truncatingIfNeeded: key), thumb = key >> 32 & 1 != 0
            guard let page = ramHost(physical & 0xFFFF_F000) else { continue }
            let offset = Int(physical & 0xFFF)
            let name: String
            if thumb {
                let hw0 = page.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                let hw1: UInt16 = offset <= 0xFFC ? page.loadUnaligned(fromByteOffset: offset + 2, as: UInt16.self) : 0
                let text = "\(ThumbDecoder.decode(hw0, hw1))"
                // an Advanced SIMD instruction is told apart by what it does, not by being one
                name = "T " + (text.hasPrefix("advancedSIMD") ? String(text.replacingOccurrences(of: "BrightonEngine.", with: "").prefix(150))
                               : String(text.prefix { $0 != "(" }))
            } else {
                let text = "\(ARMDecoder.decode(page.loadUnaligned(fromByteOffset: offset & ~3, as: UInt32.self)))"
                // the privileged kinds keep their operands: which register or flag is what decides if they are worth translating
                let detailed = ["changeProcessorState", "moveFromStatusRegister", "moveToStatusRegister", "coprocessorRegisterTransfer"]
                // a media instruction is told apart by its operation, not by the registers it uses
                if text.hasPrefix("media("), let start = text.range(of: "operation: "), let end = text.range(of: "), d: ") {
                    name = "A media " + text[start.upperBound..<end.lowerBound].replacingOccurrences(of: "BrightonEngine.MediaInstruction.", with: "")
                } else {
                    name = "A " + (detailed.contains { text.hasPrefix($0) } ? text : String(text.prefix { $0 != "(" }))
                }
            }
            kinds[["", "deopt ", "in place "][Int(key >> 33 & 3)] + name, default: 0] += count
        }
        return kinds
    }

    /// the translated code for the block at virtual `pc`, translating it
    /// now if need be; nil if its first instruction isn't translated (or
    /// it can't be fetched, the interpreter takes that prefetch abort)
    private func code(at pc: UInt32, thumb: Bool) -> UnsafeRawPointer? {
        guard let physical = try? cpu.translatedAddress(pc, access: .execute) else { return nil }
        let page = physical & 0xFFFF_F000
        let key = Self.key(virtual: pc, thumb: thumb, page: page)
        let entry = table + Self.tableIndex(UInt32(truncatingIfNeeded: key)) * 32
        if entry.load(as: UInt64.self) == key {
            return UnsafeRawPointer(bitPattern: UInt(entry.load(fromByteOffset: 8, as: UInt64.self)))
        }
        if entry.load(fromByteOffset: 16, as: UInt64.self) == key {
            return UnsafeRawPointer(bitPattern: UInt(entry.load(fromByteOffset: 24, as: UInt64.self)))
        }
        if let known = translations[key] {
            if let known { install(key, code: known) }
            return known
        }
        guard let pageHost = ramHost(page) else {
            translations[key] = .some(nil)
            return nil
        }
        markCodePage(page)
        let translation = translate(virtual: pc, physical: physical, thumb: thumb, page: UnsafeRawPointer(pageHost))
        let code = translation?.code
        translations[key] = code
        if let successors = translation?.successors { speculate(successors, thumb: thumb, page: page, host: pageHost) }
        keysByPage[page, default: []].append(key)
        keysByVirtualPage[pc & 0xFFFF_F000, default: []].append(key)
        for slot in translation?.linkSlots ?? [] { slotOwners[slot] = key }
        if let slots = translation?.linkSlots { slotsByKey[key] = slots }
        if let code { install(key, code: code) }
        return code
    }

    private func ramHost(_ physicalPage: UInt32) -> UnsafeMutableRawPointer? {
        cpu.hostAddress(ofPhysicalRAM: physicalPage)
    }

    private func rebuildSettings() {
        discardPrepared { _ in true }
        settings = TranslationSettings(stopAddresses: stopAddresses, snippets: snippetTable, dispatchWord: dispatchWord,
                                       dispatchLinkWord: dispatchLinkWord, exitWord: exitWord, interpretWord: interpretWord, refillThunks: refillThunks)
    }

    /// Debugging: translate at most this many blocks (everything after
    /// runs interpreted), and report each one translated
    static var translationLimit = Int.max
    static var reportTranslation: ((UInt32, Bool, Int) -> Void)?

    /// the block at `virtual` with no place in the code region yet, from the instructions of `page`, nil when nothing there
    /// can be translated. Reads nothing of the engine, so it runs on any thread
    static func makeBlock(virtual: UInt32, thumb: Bool, page: UnsafeRawPointer, settings: TranslationSettings,
                          compiler: RustBlockTranslator = RustBlockTranslator(), counter: UnsafeMutablePointer<UInt64>? = nil) -> TranslatedBlock? {
        #if arch(x86_64)
        // only the rust compiler emits x86-64
        return compiler.translate(virtual: virtual, thumb: thumb, page: page, settings: settings)
        #else
        if Self.rustBlockTranslation, counter == nil,
           let block = compiler.translate(virtual: virtual, thumb: thumb, page: page, settings: settings) { return block }
        var emitter = BlockEmitter(dispatchWord: settings.dispatchWord, dispatchLinkWord: settings.dispatchLinkWord, exitWord: settings.exitWord,
                                   interpretWord: settings.interpretWord, thumb: thumb, page: virtual & 0xFFFF_F000, counter: counter, refillThunks: settings.refillThunks)
        emitter.snippets = settings.snippets
        let translated: Int
        if thumb {
            translated = ThumbTranslator.translate(into: &emitter, virtual: virtual, page: page, stopAddresses: settings.stopAddresses)
        } else {
            translated = ARMTranslator.translate(into: &emitter, virtual: virtual, page: page, stopAddresses: settings.stopAddresses)
        }
        guard translated > 0 else { return nil }
        let words = emitter.finish()
        return TranslatedBlock(words: words, relocations: emitter.relocations, linkSlots: emitter.linkSlots, instructions: translated,
                               successors: emitter.successors)
        #endif
    }

    /// uses a ready worker result or compiles a late demand without waiting, then places it
    private func translate(virtual: UInt32, physical: UInt32, thumb: Bool, page: UnsafeRawPointer) -> (code: UnsafeRawPointer, linkSlots: [Int], successors: [UInt32])? {
        guard statistics.blocksTranslated < Self.translationLimit else { return nil }
        if Self.recordBlocks && cursor + (1 << 20) > cacheLimit { flush() }
        let measuring = Self.measureTranslation || Self.profileInterpreted
        let translateStarted = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        defer { if measuring { statistics.translateNanoseconds &+= DispatchTime.now().uptimeNanoseconds &- translateStarted } }
        let counter = Self.recordBlocks && blockRecords.count < Self.maxCountedBlocks ? blockCounters + blockRecords.count : nil
        let physicalPage = physical & 0xFFFF_F000
        let key = Self.key(virtual: virtual, thumb: thumb, page: physicalPage)
        let requested = translationQueue != nil && pending.contains(key)
        var ready = translationQueue != nil && !Self.recordBlocks ? takePrepared(key: key, page: page) : nil
        if ready == nil, requested, let queue = translationQueue, !Self.recordBlocks, queue.hasResults {
            let request = TranslationRequest(key: key, virtual: virtual, thumb: thumb, page: Data(bytes: page, count: 0x1000),
                                             epoch: pageEpoch[Int((physicalPage &- ramBase) >> 12)], generation: generation, settings: settings)
            if let done = queue.takeReady(matching: request) {
                pending.remove(key)
                if measuring { statistics.translateNanoseconds &+= done.nanoseconds }
                ready = done
            }
        }
        let made: TranslatedBlock?
        if let ready {
            statistics.asyncInstalled += 1
            made = ready.block
        } else {
            if requested, let queue = translationQueue {
                let cancelled = queue.cancelQueued(key: key)
                if cancelled > 0 {
                    pending.remove(key)
                    statistics.asyncDropped += cancelled
                }
            }
            let madeStarted = measuring ? DispatchTime.now().uptimeNanoseconds : 0
            made = Self.makeBlock(virtual: virtual, thumb: thumb, page: page, settings: settings, compiler: compiler, counter: counter)
            if measuring, made?.rust == true { statistics.rustTranslateNanoseconds &+= DispatchTime.now().uptimeNanoseconds &- madeStarted }
        }
        guard let block = made else { return nil }
        return place(block, virtual: virtual, physical: physical, thumb: thumb)
    }

    /// installation runs between native entries, so a reclaimed chunk cannot still be executing
    private func place(_ block: TranslatedBlock, virtual: UInt32, physical: UInt32, thumb: Bool) -> (code: UnsafeRawPointer, linkSlots: [Int], successors: [UInt32]) {
        let length = (block.words.count * 4 + 15) & ~15
        if Self.recordBlocks {
            if cursor + length > cacheLimit { flush() }
        } else {
            precondition(length <= chunkBytes, "translation exceeds a cache chunk")
            if cursor + length > runtimeEnd + (currentChunk + 1) * chunkBytes {
                currentChunk = (currentChunk + 1) % chunkKeys.count
                evictChunk(currentChunk)
                cursor = runtimeEnd + currentChunk * chunkBytes
            }
        }
        markCodePage(physical & 0xFFFF_F000)
        let measuring = Self.measureTranslation || Self.profileInterpreted
        if measuring {
            statistics.codeBytes += block.words.count * 4
            if !everTranslated.insert(Self.key(virtual: virtual, thumb: thumb, page: physical & 0xFFFF_F000)).inserted {
                statistics.retranslated += 1
                statistics.retranslatedBytes += block.words.count * 4
            }
        }
        let start = cursor / 4
        region.write(at: cursor, length: block.words.count * 4) { base in
            block.place(at: start, into: UnsafeMutableBufferPointer(
                start: base.bindMemory(to: UInt32.self, capacity: block.words.count), count: block.words.count))
        }
        let code = UnsafeRawPointer(region.executable + cursor)
        cursor = (cursor + block.words.count * 4 + 15) & ~15
        highWater = max(highWater, cursor)
        let key = Self.key(virtual: virtual, thumb: thumb, page: physical & 0xFFFF_F000)
        chunkKeys[currentChunk].append(key)
        chunkForKey[key] = currentChunk
        statistics.blocksTranslated += 1
        if block.rust { statistics.rustBlocksTranslated += 1 }
        statistics.iosInstructionsTranslated += block.instructions
        Self.reportTranslation?(virtual, thumb, block.instructions)
        if Self.recordBlocks {
            blockRecords.append((code - UnsafeRawPointer(region.executable), block.words.count * 4, virtual | (thumb ? 1 : 0), block.instructions))
        }
        #if arch(x86_64)
        return (code, block.linkSlots.map { $0 + start * 4 }, block.successors)
        #else
        return (code, block.linkSlots.map { $0 + start }, block.successors)
        #endif
    }

    private func evictChunk(_ chunk: Int) {
        let entries = chunkKeys[chunk]
        let keys = Set(entries.filter { chunkForKey[$0] == chunk })
        chunkKeys[chunk].removeAll(keepingCapacity: true)
        guard !entries.isEmpty else { return }
        // invalidated blocks still leave page index entries to compact at reclamation
        for key in keys { discard(key, evicting: keys) }
        compactPageIndexes(entries)
        statistics.evictedBlocks += keys.count
        statistics.cacheEvictions += 1
    }

    private func compactPageIndexes(_ entries: [UInt64]) {
        let physicalPages = Set(entries.map { UInt32(truncatingIfNeeded: $0 >> 32) & 0xFFFF_F000 })
        let virtualPages = Set(entries.map { UInt32(truncatingIfNeeded: $0) & 0xFFFF_F000 })
        for page in physicalPages {
            var seen = Set<UInt64>()
            keysByPage[page]?.removeAll { translations[$0] == nil || !seen.insert($0).inserted }
            if keysByPage[page]?.isEmpty == true { keysByPage[page] = nil }
        }
        for page in virtualPages {
            var seen = Set<UInt64>()
            keysByVirtualPage[page]?.removeAll { translations[$0] == nil || !seen.insert($0).inserted }
            if keysByVirtualPage[page]?.isEmpty == true { keysByVirtualPage[page] = nil }
        }
    }

    @discardableResult
    private func discardIndexed(_ keys: [UInt64]) -> Int {
        guard !keys.isEmpty else { return 0 }
        let before = translations.count
        for key in keys { discard(key) }
        compactPageIndexes(keys)
        return before - translations.count
    }

    private static func preparedIndex(_ key: UInt64) -> Int {
        Int(((key >> 2) ^ (key >> 8) ^ (key >> 44)) & 63)
    }

    private func currentSnapshot(_ request: TranslationRequest, page: UnsafeRawPointer? = nil) -> Bool {
        let physical = UInt32(truncatingIfNeeded: request.key >> 32) & 0xFFFF_F000
        let index = Int((physical &- ramBase) >> 12)
        guard request.generation == generation, request.settings === settings,
              index < ramPages, pageEpoch[index] == request.epoch,
              let live = page ?? ramHost(physical).map({ UnsafeRawPointer($0) }) else { return false }
        return request.page.withUnsafeBytes {
            $0.elementsEqual(UnsafeRawBufferPointer(start: live, count: 0x1000))
        }
    }

    private func takePrepared(key: UInt64, page: UnsafeRawPointer) -> TranslationResult? {
        let slot = Self.preparedIndex(key)
        guard let result = prepared[slot], result.request.key == key else { return nil }
        prepared[slot] = nil
        guard currentSnapshot(result.request, page: page) else {
            statistics.asyncDropped += 1
            return nil
        }
        return result
    }

    private func hasPrepared(key: UInt64, page: UnsafeRawPointer) -> Bool {
        let slot = Self.preparedIndex(key)
        guard let result = prepared[slot], result.request.key == key else { return false }
        guard currentSnapshot(result.request, page: page) else {
            prepared[slot] = nil
            statistics.asyncDropped += 1
            return false
        }
        return true
    }

    private func discardPrepared(where matches: (TranslationRequest) -> Bool) {
        guard translationQueue != nil else { return }
        for slot in prepared.indices {
            if let result = prepared[slot], matches(result.request) {
                prepared[slot] = nil
                statistics.asyncDropped += 1
            }
        }
    }

    /// Asks the thread for the blocks the code just made goes on to, unless they are made or asked for already
    private func speculate(_ successors: [UInt32], thumb: Bool, page: UInt32, host: UnsafeMutableRawPointer) {
        guard let queue = translationQueue, !Self.recordBlocks else { return }
        let index = Int((page &- ramBase) >> 12)
        guard index >= 0, index < ramPages else { return }
        for target in successors where !stopAddresses.contains(target) {
            let key = Self.key(virtual: target, thumb: thumb, page: page)
            guard translations[key] == nil, !pending.contains(key), queue.pending < Self.queueLimit,
                  !hasPrepared(key: key, page: UnsafeRawPointer(host)),
                  statistics.blocksTranslated < Self.translationLimit else { continue }
            queue.submit(TranslationRequest(key: key, virtual: target, thumb: thumb, page: Data(bytes: host, count: 0x1000),
                                            epoch: pageEpoch[index], generation: generation, settings: settings))
            pending.insert(key)
            statistics.asyncRequests += 1
            statistics.asyncQueuePeak = max(statistics.asyncQueuePeak, pending.count)
        }
    }

    /// keeps valid speculative blocks bounded until demand, without occupying the executable cache
    private func collectFinished() {
        guard let queue = translationQueue else { return }
        for result in queue.takeResults() {
            let request = result.request
            pending.remove(request.key)
            statistics.translateNanoseconds &+= result.nanoseconds
            guard translations[request.key] == nil, currentSnapshot(request) else {
                statistics.asyncDropped += 1
                continue
            }
            let slot = Self.preparedIndex(request.key)
            if prepared[slot] != nil { statistics.asyncDropped += 1 }
            prepared[slot] = result
        }
    }

    /// diagnostics drain the worker between native entries, never from an interpreter callback
    func finishTranslations() {
        guard let queue = translationQueue else { return }
        while queue.pending != 0 {
            queue.waitUntilIdle()
            collectFinished()
        }
    }


    /// a link request: the block whose slot is `slot` jumped to `code`,
    /// the translation for `key`, through the dispatcher. From now on the
    /// slot branches there directly, unless either block has been
    /// discarded meanwhile
    private func link(slot: Int, to code: UnsafeRawPointer, key: UInt64) {
        guard let owner = slotOwners[slot], translations[owner] != nil,
              let known = translations[key], known == code else { return }
        #if arch(x86_64)
        // jmp rel32, the slot is a byte offset
        let rel = UInt32(truncatingIfNeeded: (code - UnsafeRawPointer(region.executable)) - (slot + 5))
        writeBytes([0xE9, UInt8(truncatingIfNeeded: rel), UInt8(truncatingIfNeeded: rel >> 8),
                    UInt8(truncatingIfNeeded: rel >> 16), UInt8(truncatingIfNeeded: rel >> 24)], at: slot)
        #else
        let delta = (code - UnsafeRawPointer(region.executable)) / 4 - slot
        write([0x1400_0000 | UInt32(truncatingIfNeeded: delta) & 0x03FF_FFFF], at: slot * 4)
        #endif
        if let old = slotTargets[slot] { linksInto[old]?.removeAll { $0 == slot } }
        slotTargets[slot] = key
        linksInto[key, default: []].append(slot)
        statistics.links += 1
    }

    /// Forgets the translation for `key`, pointing the slots linked to it
    /// back at the dispatcher
    private func discard(_ key: UInt64, evicting reclaimed: Set<UInt64>? = nil) {
        uninstall(key)
        translations[key] = nil
        for slot in linksInto.removeValue(forKey: key) ?? [] {
            slotTargets[slot] = nil
            guard let owner = slotOwners[slot] else { continue }
            // a slot of a block in the chunk being reclaimed is overwritten with that chunk, patching it only costs a cache
            // invalidation for code nothing runs again
            if let reclaimed, reclaimed.contains(owner) { continue }
            // a jump to the next instruction: the slot's unlinked path
            #if arch(x86_64)
            writeBytes([0xE9, 0, 0, 0, 0], at: slot)
            #else
            write([0x1400_0001], at: slot * 4)
            #endif
            statistics.unlinks += 1
        }
        for slot in slotsByKey.removeValue(forKey: key) ?? [] {
            slotOwners[slot] = nil
            if let target = slotTargets.removeValue(forKey: slot) {
                linksInto[target]?.removeAll { $0 == slot }
                if linksInto[target]?.isEmpty == true { linksInto[target] = nil }
            }
        }
        chunkForKey[key] = nil
    }


    private func markCodePage(_ page: UInt32) {
        let index = Int((page &- ramBase) >> 12)
        guard index >= 0, index < ramPages else { return }
        let bit = UInt64(1) << UInt64(index & 63)
        guard codePageBitmap[index >> 6] & bit == 0 else { return }
        codePageBitmap[index >> 6] |= bit
        cpu.withholdWriteHosts(forPhysicalPage: page)
    }

    /// a store changed a page code was translated from: forget it all
    func codeWasWritten(physicalPage page: UInt32) {
        let index = Int((page &- ramBase) >> 12)
        guard index >= 0, index < ramPages else { return }
        codePageBitmap[index >> 6] &= ~(UInt64(1) << UInt64(index & 63))
        // a block being made from this page is made from what it was
        pageEpoch[index] &+= 1
        discardPrepared { UInt32(truncatingIfNeeded: $0.key >> 32) & 0xFFFF_F000 == page }
        let written = keysByPage.removeValue(forKey: page) ?? []
        let invalidated = discardIndexed(written)
        statistics.invalidatedBlocks += invalidated
        cpu.restoreWriteHosts(forPhysicalPage: page)
        statistics.pagesInvalidated += 1
    }

    /// discards every translation for an explicit reset or detailed block profiling
    func flush() {
        table.initializeMemory(as: UInt8.self, repeating: 0, count: Self.tableBytes)
        translations.removeAll(keepingCapacity: true)
        keysByPage.removeAll(keepingCapacity: true)
        keysByVirtualPage.removeAll(keepingCapacity: true)
        slotOwners.removeAll(keepingCapacity: true)
        linksInto.removeAll(keepingCapacity: true)
        slotsByKey.removeAll(keepingCapacity: true)
        slotTargets.removeAll(keepingCapacity: true)
        chunkForKey.removeAll(keepingCapacity: true)
        for chunk in chunkKeys.indices { chunkKeys[chunk].removeAll(keepingCapacity: true) }
        currentChunk = 0
        if Self.recordBlocks { foldBlockCounts() }
        blockRecords.removeAll(keepingCapacity: true)
        codePageBitmap.update(repeating: 0, count: (ramPages + 63) / 64)
        cpu.flushTLB()
        cursor = runtimeEnd
        highWater = runtimeEnd
        statistics.flushes += 1
        // blocks still being made were made for code that is gone
        generation += 1
        discardPrepared { _ in true }
    }

    /// Breakpoints and native functions: blocks never contain them past
    /// their first instruction, and never start at them
    func setStopAddresses(_ addresses: Set<UInt32>) {
        guard addresses != stopAddresses else { return }
        let added = addresses.subtracting(stopAddresses)
        stopAddresses = addresses
        rebuildSettings()
        // Blocks that run through a new stop address: everything
        // translated at its virtual page (a removed one only means blocks
        // stop early where they needn't)
        for page in Set(added.map { $0 & 0xFFFF_F000 }) {
            discardIndexed(keysByVirtualPage.removeValue(forKey: page) ?? [])
        }
    }
}
