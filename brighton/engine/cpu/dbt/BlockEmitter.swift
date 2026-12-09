import Foundation

/// What translators emit a block through: the assembler, plus the
/// conventions every block follows (see `DBTEngine`), ios registers at
/// `x19`, the ios NZCV in the host's, the TLB banks and ASID in fixed
/// registers, exits through the shared dispatcher and exit stubs
///
/// Scratch registers: `w0`-`w8` and `x16`/`x17` for instruction
/// semantics; `x9`-`x12` belong to the memory-access sequence; `x13`/`x14`
/// to flag updates; `x15` to constants the assembler materializes
struct BlockEmitter {
    typealias Label = A64Assembler.Label
    typealias H = DBTEngine.Host

    var a = A64Assembler()
    /// the shared stubs of the runtime, as word offsets in the code region. A block is emitted as if it started at word 0
    /// and placed afterwards (see `Relocation`), so it can be made on any thread before its place is known
    let dispatchWord: Int
    let dispatchLinkWord: Int
    let exitWord: Int
    /// the runtime routine that has the interpreter run one instruction for a block, see `DBTEngine.interpretWord`
    let interpretWord: Int
    /// the refill thunks of the runtime (see `DBTEngine.refillThunks`), as word offsets, empty when a TLB miss is the
    /// interpreter's. A memory access that misses calls the thunk for its address register and retries
    let refillThunks: [Int]
    let thumb: Bool
    /// the block's virtual page: exits to other addresses on it, in the
    /// same instruction set, can be chained (see `exit(to:thumb:executed:)`)
    let page: UInt32
    /// Word offsets, in the block, of its link slots (`DBTEngine` adds where the block was placed)
    private(set) var linkSlots: [Int] = []
    /// Where the block goes on, to an address of its own page in its own instruction set: what is worth making next
    private(set) var successors: [UInt32] = []

    /// iOS instructions emitted so far: while emitting instruction `i`,
    /// `count == i`
    var count = 0
    /// What a plain read of r15 gives in the instruction being emitted,
    /// the interpreter's `registers[15]`, which by then holds the next
    /// instruction's address. Reads that see `Align(pc + 4)` or `pc + 8`
    /// instead use `read(_:ios:pcValue:)`
    var pcRead: UInt32 = 0

    private enum Stub {
        case stateExit(label: Label, pc: UInt32, executed: Int)
        /// leave for the interpreter at `pc`, before the instruction there
        case deopt(label: Label, pc: UInt32, itState: UInt8, executed: Int)
        /// Have the interpreter run the instruction at `pc`, then carry on
        /// at `resume` if it went on to `next`
        case interpret(label: Label, pc: UInt32, next: UInt32, executed: Int, resume: Label)
        /// Continue at a known ios address
        case jump(label: Label, pc: UInt32, thumb: Bool, executed: Int)
        /// leave, with the context already describing the CPU (after an
        /// interpreted instruction that changed course)
        case leave(label: Label, executed: Int)
    }
    /// placement fixes the branch displacement to a runtime stub
    /// a link slot's word offset is loaded with a fixed movz/movk pair
    enum Relocation {
        case branch(index: Int, target: Int)
        case slot(index: Int, local: Int)
    }
    private(set) var relocations: [Relocation] = []
    private var stubs: [Stub] = []
    /// TLB miss stubs carry the slow path, retry point and refill thunk
    private var refills: [(slow: Label, miss: Label, retry: Label, thunk: Int)] = []
    /// Resume points of this instruction's slow paths, bound after it
    private var pendingResumes: [Label] = []

    /// `counter`: debugging, a count the block adds one to each time
    /// it's entered
    init(dispatchWord: Int, dispatchLinkWord: Int, exitWord: Int, interpretWord: Int, thumb: Bool, page: UInt32,
         counter: UnsafeMutablePointer<UInt64>? = nil, refillThunks: [Int] = []) {
        self.refillThunks = refillThunks
        self.dispatchWord = dispatchWord
        self.dispatchLinkWord = dispatchLinkWord
        self.exitWord = exitWord
        self.interpretWord = interpretWord
        self.thumb = thumb
        self.page = page
        if let counter {
            a.mov(x: 9, UInt64(UInt(bitPattern: counter)))
            a.ldr(x: 10, 9, offset: 0)
            a.add(x: 10, 10, imm: 1)
            a.str(x: 10, 9, offset: 0)
        }
    }

    private mutating func branch(toWord word: Int) {
        relocations.append(.branch(index: a.position, target: word))
        a.b(wordDelta: 0)
    }


    mutating func load(_ host: Int, ios: Int) {
        if ios == 15 { a.mov(w: host, pcRead) } else { a.loadRegisterWord(w: host, base: H.registers, offset: ios * 4) }
    }

    mutating func store(ios: Int, _ host: Int) {
        precondition(ios != 15, "r15 writes are branches")
        a.str(w: host, H.registers, offset: ios * 4)
    }

    /// `host = ios`, where reading r15 gives `pcValue`
    mutating func read(_ host: Int, ios: Int, pcValue: UInt32) {
        if ios == 15 { a.mov(w: host, pcValue) } else { load(host, ios: ios) }
    }

    mutating func constant(_ host: Int, _ value: UInt32) { a.mov(w: host, value) }


    enum Carry {
        case keep
        /// the new C is bit 0 of this host register
        case register(Int)
        case constant(Bool)
    }

    /// N and Z from `result`, C as given, V unchanged, what the
    /// ios logical operations do
    mutating func setNZ(_ result: Int, carry: Carry) {
        a.mrsNZCV(x: 13)
        a.and(w: 13, 13, imm: 0x3000_0000, scratch: 15)
        switch carry {
        case .keep: break
        case .register(let r): a.bfi(w: 13, r, lsb: 29, width: 1)
        case .constant(true): a.orr(w: 13, 13, imm: 0x2000_0000, scratch: 15)
        case .constant(false): a.and(w: 13, 13, imm: 0x1000_0000, scratch: 15)
        }
        a.tst(w: result, result)
        a.mrsNZCV(x: 14)
        a.and(w: 14, 14, imm: 0xC000_0000, scratch: 15)
        a.orr(w: 14, 14, 13)
        a.msrNZCV(x: 14)
    }

    /// the ios C flag, into bit 0 of `host`
    mutating func carryFlag(into host: Int) {
        a.mrsNZCV(x: host)
        a.ubfx(w: host, host, lsb: 29, width: 1)
    }

    /// Saves the ios NZCV around code that needs the host's flags
    mutating func saveFlags() { a.mrsNZCV(x: 13) }
    mutating func restoreFlags() { a.msrNZCV(x: 13) }


    /// Branches past what follows when `condition` fails (the caller binds
    /// the returned label after it); nil if it always holds
    mutating func skipUnless(_ condition: ARMCondition) -> Label? {
        guard condition != .always else { return nil }
        let skip = a.newLabel()
        if condition == .never {
            a.b(skip)
        } else {
            a.b(A64Assembler.Condition(rawValue: UInt32(condition.rawValue))!.inverted, skip)
        }
        return skip
    }

    mutating func bind(_ label: Label?) {
        if let label { a.bind(label) }
    }


    /// Where an instruction goes when it can't finish in translated code
    /// (its memory needs the interpreter): outside an IT block, the
    /// interpreter runs it and the block carries on after it; inside
    /// one, the block leaves for the interpreter at `pc` (with
    /// `itState`). The instruction mustn't have changed anything yet
    mutating func slowPath(pc: UInt32, next: UInt32, itState: UInt8) -> Label {
        let label = a.newLabel()
        if itState == 0 {
            let resume = a.newLabel()
            pendingResumes.append(resume)
            stubs.append(.interpret(label: label, pc: pc, next: next, executed: count, resume: resume))
        } else {
            stubs.append(.deopt(label: label, pc: pc, itState: itState, executed: count))
        }
        return label
    }

    /// Binds the resume points of the slow paths made while emitting the
    /// current instruction; true if there were any
    mutating func bindResumes() -> Bool {
        let any = !pendingResumes.isEmpty
        for label in pendingResumes { a.bind(label) }
        // every load/store reuses these labels within the same block
        pendingResumes.removeAll(keepingCapacity: true)
        return any
    }

    /// Has the interpreter run the instruction at `pc` (one not
    /// translated), in line; the block leaves if it didn't simply go on
    /// to `next`
    mutating func interpret(pc: UInt32, next: UInt32) {
        emitInterpretCall(pc: pc, next: next, executed: count)
    }

    /// Calls the runtime routine for the instruction at `pc` with `executed` instructions of the block run before it.
    /// The routine returns here when the instruction went on to `next` and leaves the block itself when it did not
    private mutating func emitInterpretCall(pc: UInt32, next: UInt32, executed: Int) {
        a.mov(w: 9, pc)
        a.mov(w: 1, next)
        a.mov(w: 15, UInt32(executed))
        relocations.append(.branch(index: a.position, target: interpretWord))
        a.bl(wordDelta: 0)
    }

    /// Continues at `pc` once this instruction (included) has run
    mutating func jump(to pc: UInt32, thumb: Bool) {
        exit(to: pc, thumb: thumb, executed: count + 1)
    }

    /// Leaves for a known ios address with `executed` instructions of
    /// the block run. On the block's own page and in its instruction set,
    /// through a link slot: a branch that goes on to the dispatcher until
    /// `DBTEngine.link` points it at the translation there, so the jump
    /// then costs a limit check (for device events and interrupts) rather
    /// than a lookup. Elsewhere the mapping could change without this
    /// block knowing, so those always go through the dispatcher
    private mutating func exit(to pc: UInt32, thumb: Bool, executed: Int) {
        if executed > 0 { a.add(x: H.retired, H.retired, imm: UInt32(executed)) }
        guard pc & 0xFFFF_F000 == page, thumb == self.thumb else {
            a.mov(w: 0, pc)
            a.mov(w: 1, thumb ? 1 : 0)
            branch(toWord: dispatchWord)
            return
        }
        if !successors.contains(pc) { successors.append(pc) }
        let unlinked = a.newLabel()
        a.sub(x: 9, H.limit, H.retired)
        a.cbz(x: 9, unlinked)
        a.tbnz(9, bit: 63, unlinked)
        let slot = a.position
        linkSlots.append(slot)
        a.b(unlinked) // the link slot: to the next instruction until linked
        a.bind(unlinked)
        a.mov(w: 0, pc)
        a.mov(w: 1, thumb ? 1 : 0)
        relocations.append(.slot(index: a.position, local: slot))
        a.movz(w: 2, 0)
        a.movk(w: 2, 0, shift: 16)
        branch(toWord: dispatchLinkWord)
    }

    /// Like `jump(to:thumb:)`, from an out-of-line stub; for a branch
    /// that's taken while the block continues along the other path
    mutating func jumpLabel(to pc: UInt32, thumb: Bool) -> Label {
        let label = a.newLabel()
        stubs.append(.jump(label: label, pc: pc, thumb: thumb, executed: count + 1))
        return label
    }

    /// Continues at the address in `w0` (bit 0 already clear) in the
    /// state in `w1` (0 ARM, 1 Thumb), once this instruction has run
    mutating func jumpDynamic() {
        a.add(x: H.retired, H.retired, imm: UInt32(count + 1))
        branch(toWord: dispatchWord)
    }

    /// Ends the block before instruction `count` (at `pc`): the block's
    /// work so far is done, and the dispatcher takes it from `pc`
    mutating func fallThrough(to pc: UInt32, thumb: Bool) {
        exit(to: pc, thumb: thumb, executed: count)
    }


    enum Access { case read, write }

    /// Finds ios `address` (a host W register) in host memory through
    /// the TLB: afterwards the bytes are at `[x10, x11]`. Branches to
    /// `deopt` when they can't be reached directly, a miss, a page
    /// that isn't plain RAM (or, for writes, holds translated code), or
    /// `width` bytes that run into the next page
    mutating func locate(_ address: Int, width: Int, access: Access, deopt: Label) {
        let tags = access == .read ? H.readTags : H.writeTags
        let hosts = access == .read ? H.readHosts : H.writeHosts
        // a miss in the tags is refilled by the rust thunk and the lookup tried again, the interpreter only gets what the
        // refill could not make usable. Nothing is changed before this point, so starting again here is safe
        let thunk = refillThunks.isEmpty || address >= DBTEngine.refillRegisters ? nil
            : refillThunks[(access == .read ? 0 : 1) * DBTEngine.refillRegisters + address]
        let retry = a.newLabel()
        let miss = thunk == nil ? deopt : a.newLabel()
        a.bind(retry)
        a.lsr(w: 9, address, 12)
        a.eor(w: 9, 9, H.asidMix)
        a.and(w: 9, 9, imm: UInt32(ARMv7CPU.tlbEntries - 1), scratch: 15)
        a.ldr(w: 10, tags, index: 9)
        a.and(w: 11, address, imm: 0xFFFF_F000, scratch: 15)
        a.orr(w: 11, 11, H.asidTag)
        a.eor(w: 10, 10, 11)
        a.cbnz(w: 10, miss)
        if let thunk { refills.append((deopt, miss, retry, thunk)) }
        a.ldr(x: 10, hosts, index: 9)
        a.cbz(x: 10, deopt)
        a.and(w: 11, address, imm: 0xFFF, scratch: 15)
        if width > 1 {
            a.add(w: 12, 11, imm: UInt32(width - 1))
            a.tbnz(12, bit: 12, deopt)
        }
    }

    /// `host` = the `width`-byte value at ios `address`, sign-extended
    /// if `signed`
    mutating func loadMemory(_ host: Int, address: Int, width: Int, signed: Bool, deopt: Label) {
        locate(address, width: width, access: .read, deopt: deopt)
        switch (width, signed) {
        case (1, false): a.ldrb(w: host, 10, 11)
        case (1, true): a.ldrsb(w: host, 10, 11)
        case (2, false): a.ldrh(w: host, 10, 11)
        case (2, true): a.ldrsh(w: host, 10, 11)
        default: a.ldr(w: host, 10, 11)
        }
    }

    mutating func storeMemory(_ host: Int, address: Int, width: Int, deopt: Label) {
        locate(address, width: width, access: .write, deopt: deopt)
        switch width {
        case 1: a.strb(w: host, 10, 11)
        case 2: a.strh(w: host, 10, 11)
        default: a.str(w: host, 10, 11)
        }
    }

    /// for multi-word transfers: after this, `x10` points at ios
    /// `address` in host memory, all `width` bytes on one page
    mutating func locateRun(_ address: Int, width: Int, access: Access, deopt: Label) {
        locate(address, width: width, access: access, deopt: deopt)
        a.add(x: 10, 10, 11)
    }


    /// `LDREX{B,H,D}`: loads, and opens the monitor on the address
    mutating func loadExclusive(rt: Int, rt2: Int?, rn: Int, offset: UInt32, size: Int, slow: Label) {
        let C = DBTEngine.Context.self
        load(1, ios: rn)
        a.add(w: 1, 1, anyImm: offset, scratch: 15)
        if let rt2 {
            locateRun(1, width: 8, access: .read, deopt: slow)
            a.ldr(w: 4, 10, offset: 0)
            a.ldr(w: 5, 10, offset: 4)
            store(ios: rt, 4)
            store(ios: rt2, 5)
        } else {
            loadMemory(0, address: 1, width: size, signed: false, deopt: slow)
            store(ios: rt, 0)
        }
        a.str(w: 1, H.context, offset: C.monitorAddress)
        a.mov(w: 9, 1)
        a.str(w: 9, H.context, offset: C.monitorValid)
    }

    /// `STREX{B,H,D}`: stores only if the monitor is open on the address,
    /// reporting 0 (stored) or 1 in `rd`; closes the monitor either way
    mutating func storeExclusive(rd: Int, rt: Int, rt2: Int?, rn: Int, offset: UInt32, size: Int, slow: Label) {
        let C = DBTEngine.Context.self
        let fail = a.newLabel(), done = a.newLabel()
        load(1, ios: rn)
        a.add(w: 1, 1, anyImm: offset, scratch: 15)
        a.ldr(w: 9, H.context, offset: C.monitorValid)
        a.cbz(w: 9, fail)
        a.ldr(w: 9, H.context, offset: C.monitorAddress)
        a.eor(w: 9, 9, 1)
        a.cbnz(w: 9, fail)
        if let rt2 {
            locateRun(1, width: 8, access: .write, deopt: slow)
            load(4, ios: rt)
            load(5, ios: rt2)
            a.str(w: 4, 10, offset: 0)
            a.str(w: 5, 10, offset: 4)
        } else {
            load(0, ios: rt)
            storeMemory(0, address: 1, width: size, deopt: slow)
        }
        a.str(w: 31, H.context, offset: C.monitorValid)
        store(ios: rd, 31)
        a.b(done)
        a.bind(fail)
        a.str(w: 31, H.context, offset: C.monitorValid)
        a.mov(w: 2, 1)
        store(ios: rd, 2)
        a.bind(done)
    }

    mutating func clearExclusive() {
        a.str(w: 31, H.context, offset: DBTEngine.Context.monitorValid)
    }

    /// `MRC p15, 0, rt, c13, c0, opc2` for the thread ID registers
    /// (`opc2` 2...4); false for anything else
    mutating func readThreadID(_ instruction: CoprocessorRegisterTransferInstruction) -> Bool {
        guard instruction.isLoad, instruction.coprocessor == 15, instruction.opc1 == 0, instruction.crn == 13,
              instruction.crm == 0, (2...4).contains(instruction.opc2), instruction.rt != 15 else { return false }
        a.ldr(w: 0, H.context, offset: DBTEngine.Context.threadID + (instruction.opc2 - 2) * 4)
        store(ios: instruction.rt, 0)
        return true
    }

    /// a saturating vector instruction follows: the host FPSR.QC it may set is the ios FPSCR.QC,
    /// which the next VMRS or exception return reads. the host QC is cleared first, so only
    /// this instruction's saturation lands in the ios word. integer vector ops touch no other
    /// FPSR bit, and nothing else reads the host FPSR
    mutating func beginSaturation() { a.msrFPSR(x: 31) }
    mutating func endSaturation() {
        a.mrsFPSR(x: 9)
        a.ldr(w: 10, H.registers, offset: Registers.fpscrOffset)
        a.orr(w: 10, 10, 9)
        a.str(w: 10, H.registers, offset: Registers.fpscrOffset)
    }

    /// `MRS rd, CPSR` in ARM state, the kernel's way into every interrupt-masked section: the condition
    /// flags are the host's, the rest of the word is the CPU's (see `Context.cpsrControl`) with the Thumb bit clear
    mutating func readCPSR(into rd: Int) {
        a.mrsNZCV(x: 0)
        a.ldr(w: 1, H.context, offset: DBTEngine.Context.cpsrControl)
        a.orr(w: 0, 0, 1)
        store(ios: rd, 0)
    }

    /// `CPSID` without a mode change, the kernel's way into every interrupt-masked section. Only the mirror in
    /// the context changes (see `DBTEngine.takeMasks` for how the CPU gets the bits back), so the instruction
    /// costs three host instructions instead of a call into the interpreter. Masking never has to leave the
    /// block: an interrupt already pending is simply taken later. A no-op in User mode, like the interpreter.
    /// The check avoids flag-setting instructions, the host flags hold the ios condition flags
    mutating func maskInterrupts(abort: Bool, irq: Bool, fiq: Bool) {
        let bits: UInt32 = (abort ? 0x100 : 0) | (irq ? 0x80 : 0) | (fiq ? 0x40 : 0)
        let user = a.newLabel()
        a.ldr(w: 0, H.context, offset: DBTEngine.Context.cpsrControl)
        a.and(w: 1, 0, imm: 0x1F, scratch: 15)
        a.eor(w: 1, 1, imm: 0x10, scratch: 15)
        a.cbz(w: 1, user)
        a.orr(w: 0, 0, imm: bits, scratch: 15)
        a.str(w: 0, H.context, offset: DBTEngine.Context.cpsrControl)
        a.bind(user)
    }


    /// iOS `S`, `D` and `Q` registers at their place beside the core
    /// ones (see `Registers.extensionOffset`); `v` a host vector register.
    /// A `Q` operand is named by its first `D` register (even)
    mutating func loadS(_ v: Int, _ s: Int) { a.ldr(s: v, H.registers, offset: Registers.extensionOffset + 4 * s) }
    mutating func storeS(_ s: Int, _ v: Int) { a.str(s: v, H.registers, offset: Registers.extensionOffset + 4 * s) }
    mutating func loadD(_ v: Int, _ d: Int) { a.ldr(d: v, H.registers, offset: Registers.extensionOffset + 8 * d) }
    mutating func storeD(_ d: Int, _ v: Int) { a.str(d: v, H.registers, offset: Registers.extensionOffset + 8 * d) }
    mutating func loadVector(_ v: Int, _ d: Int, quad: Bool) {
        if quad { a.ldr(q: v, H.registers, offset: Registers.extensionOffset + 8 * d) } else { loadD(v, d) }
    }
    mutating func storeVector(_ d: Int, _ v: Int, quad: Bool) {
        if quad { a.str(q: v, H.registers, offset: Registers.extensionOffset + 8 * d) } else { storeD(d, v) }
    }

    /// Whether this block has checked, before an earlier instruction, that
    /// translated VFP/Advanced SIMD code may run (see `requireVectorUnit`)
    private var vectorUnitChecked = false

    /// before the block's first instruction that uses the VFP/Advanced
    /// SIMD unit: leaves for the interpreter at `pc` unless the unit is
    /// enabled and the ios FPSCR is the standard one translated code
    /// assumes (`DBTEngine.Context.vectorReady`). Emitted ahead of the
    /// instruction's condition, so it covers the rest of the block,
    /// anything that could change either leaves the block first
    mutating func requireVectorUnit(pc: UInt32, itState: UInt8) {
        guard !vectorUnitChecked else { return }
        vectorUnitChecked = true
        let leave = deopt(pc: pc, itState: itState)
        a.ldr(w: 9, H.context, offset: DBTEngine.Context.vectorReady)
        a.cbz(w: 9, leave)
    }

    /// a stub that leaves for the interpreter at `pc`, before the
    /// instruction there, whether or not it's in an IT block
    mutating func deopt(pc: UInt32, itState: UInt8) -> Label {
        let label = a.newLabel()
        stubs.append(.deopt(label: label, pc: pc, itState: itState, executed: count))
        return label
    }

    mutating func leaveAfter(pc: UInt32) {
        let label = a.newLabel()
        stubs.append(.stateExit(label: label, pc: pc, executed: count + 1))
        a.b(label)
    }

    mutating func coprocessorTransfer(_ i: CoprocessorRegisterTransferInstruction, pc: UInt32, next: UInt32, itState: UInt8) {
        let C = DBTEngine.Context.self
        if ARMTranslator.isCacheMaintenance(i) || readThreadID(i) { return }
        if ARMTranslator.isFPEXCRead(i) {
            let slow = slowPath(pc: pc, next: next, itState: itState)
            a.ldr(w: 0, H.context, offset: C.cpsrControl)
            a.and(w: 0, 0, imm: 0x1F, scratch: 15)
            a.eor(w: 0, 0, imm: 0x10, scratch: 15)
            a.cbz(w: 0, slow)
            a.ldr(w: 0, H.registers, offset: Registers.fpexcOffset)
            store(ios: i.rt, 0)
        } else if ARMTranslator.isCP15Write(i) {
            load(0, ios: i.rt)
            let offset = i.crn == 2 ? (i.opc2 == 0 ? C.ttbr0 : C.ttbcr)
                : (i.opc2 == 1 ? C.contextID : C.threadID + (i.opc2 - 2) * 4)
            a.str(w: 0, H.context, offset: offset)
            a.mov(w: 1, 1)
            a.str(w: 1, H.context, offset: C.cp15Dirty)
            if i.crn == 2 {
                let kernel = a.newLabel()
                a.ldr(w: 0, H.context, offset: C.ttbr0)
                a.ldr(w: 1, H.context, offset: C.ttbr1)
                a.eor(w: 1, 0, 1)
                a.cbz(w: 1, kernel)
                a.str(w: 0, H.context, offset: C.userTTBR0)
                a.ldr(w: 0, H.context, offset: C.ttbcr)
                a.str(w: 0, H.context, offset: C.userTTBCR)
                a.bind(kernel)
            }
            // a new address space must be looked up with the next entry's TLB context
            if i.crn == 2 || i.opc2 == 1 { leaveAfter(pc: next) }
        } else {
            VectorTranslator.emit(i, into: &self)
        }
    }

    mutating func writeCPSR(_ i: MSRInstruction, pc: UInt32, next: UInt32) {
        let C = DBTEngine.Context.self
        var mask: UInt32 = 0
        for bit in 0..<4 where i.fieldMask & (1 << bit) != 0 { mask |= 0xFF << (bit * 8) }
        guard mask != 0 else { return }
        switch i.source {
        case .register(let rm): read(0, ios: rm, pcValue: pc &+ 8)
        case .immediate(let value): constant(0, value)
        }
        a.mrsNZCV(x: 1)
        a.ldr(w: 2, H.context, offset: C.cpsrControl)
        a.orr(w: 1, 1, 2)
        a.and(w: 0, 0, imm: mask, scratch: 15)
        a.and(w: 2, 1, imm: ~mask, scratch: 15)
        a.orr(w: 0, 0, 2)
        // bank changes, Thumb changes and IT changes need the interpreter before any state is written
        let stateMask: UInt32 = mask & 0x0600_FC3F
        if stateMask != 0 {
            let slow = slowPath(pc: pc, next: next, itState: 0)
            a.eor(w: 2, 0, 1)
            a.and(w: 2, 2, imm: stateMask, scratch: 15)
            a.cbnz(w: 2, slow)
        }
        if mask & 0x1C0 != 0 {
            let masked = a.newLabel()
            a.bic(w: 2, 1, 0)
            a.and(w: 2, 2, imm: 0x1C0, scratch: 15)
            a.cbz(w: 2, masked)
            a.mov(x: H.limit, x: 31)
            // interpreter calls reload the limit, so they must keep this forced exit
            a.str(x: H.limit, H.context, offset: C.limit)
            a.bind(masked)
        }
        a.msrNZCV(x: 0)
        a.and(w: 0, 0, imm: 0x0FFF_FFDF, scratch: 15)
        a.str(w: 0, H.context, offset: C.cpsrControl)
    }


    /// See `DBTEngine.registerSnippet`: by address with the Thumb bit
    var snippets: [UInt32: (index: Int, exit: UInt32)] = [:]

    /// before the instruction at `pc`, where snippet `index` replaces the
    /// ios code up to `exit`: runs it, and goes on at `exit` if it did
    /// the work; otherwise falls through to the ios code's translation.
    /// The snippet counts as one instruction
    mutating func callSnippet(_ index: Int, exit: UInt32, pc: UInt32) {
        let C = DBTEngine.Context.self
        let fallback = a.newLabel()
        a.mrsNZCV(x: 9)
        a.str(w: 9, H.context, offset: C.nzcv)
        a.mov(w: 9, pc)
        a.str(w: 9, H.registers, offset: 15 * 4)
        a.add(x: 9, H.retired, imm: UInt32(count))
        a.str(x: 9, H.context, offset: C.retired)
        a.mov(x: 0, x: H.context)
        a.mov(w: 1, UInt32(index))
        a.ldr(x: 16, H.context, offset: C.snippetHelper)
        a.blr(x: 16)
        a.ldr(w: 9, H.context, offset: C.nzcv)
        a.msrNZCV(x: 9)
        a.cbz(w: 0, fallback)
        self.exit(to: exit, thumb: thumb, executed: count + 1)
        a.bind(fallback)
    }


    /// the miss stubs of the accesses whose slow path is `slow`, put right before it: each calls its thunk, retries the
    /// access when the entry is usable, and otherwise goes on to the next stub or, after the last, into the slow path
    private mutating func emitRefills(before slow: Label) {
        let mine = refills.filter { $0.slow == slow }
        for (index, refill) in mine.enumerated() {
            a.bind(refill.miss)
            relocations.append(.branch(index: a.position, target: refill.thunk))
            a.bl(wordDelta: 0)
            a.b(refill.retry)
            if index + 1 < mine.count { a.b(slow) }
        }
    }

    mutating func finish() -> [UInt32] {
        for stub in stubs {
            switch stub {
            case .deopt(let label, _, _, _), .interpret(let label, _, _, _, _), .leave(let label, _), .jump(let label, _, _, _), .stateExit(let label, _, _):
                emitRefills(before: label)
            }
            switch stub {
            case .stateExit(let label, let pc, let executed):
                a.bind(label)
                a.add(x: H.retired, H.retired, imm: UInt32(executed))
                a.mov(w: 0, pc)
                a.str(w: 0, H.registers, offset: 15 * 4)
                a.mov(w: 0, thumb ? 1 : 0)
                a.str(w: 0, H.context, offset: DBTEngine.Context.thumb)
                a.str(w: 31, H.context, offset: DBTEngine.Context.exitITState)
                a.str(w: 31, H.context, offset: DBTEngine.Context.exitDeopt)
                branch(toWord: exitWord)
            case .deopt(let label, let pc, let itState, let executed):
                a.bind(label)
                if executed > 0 { a.add(x: H.retired, H.retired, imm: UInt32(executed)) }
                a.mov(w: 0, pc)
                a.str(w: 0, H.registers, offset: 15 * 4)
                a.mov(w: 0, thumb ? 1 : 0)
                a.str(w: 0, H.context, offset: DBTEngine.Context.thumb)
                a.mov(w: 0, UInt32(itState))
                a.str(w: 0, H.context, offset: DBTEngine.Context.exitITState)
                a.mov(w: 0, 1)
                a.str(w: 0, H.context, offset: DBTEngine.Context.exitDeopt)
                branch(toWord: exitWord)
            case .interpret(let label, let pc, let next, let executed, let resume):
                a.bind(label)
                emitInterpretCall(pc: pc, next: next, executed: executed)
                a.b(resume)
            case .leave(let label, let executed):
                a.bind(label)
                a.add(x: H.retired, H.retired, imm: UInt32(executed))
                branch(toWord: exitWord)
            case .jump(let label, let pc, let thumb, let executed):
                a.bind(label)
                exit(to: pc, thumb: thumb, executed: executed)
            }
        }
        return a.finalizedWords()
    }
}
