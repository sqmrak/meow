import Foundation

enum MediaTranslator {
    static func isSupported(_ instruction: ARMInstruction) -> Bool {
        guard case .media(let i) = instruction, i.d != 15, i.n != 15 else { return false }
        switch i.operation {
        case .halfwordMultiply(_, _, _, let long):
            return i.m != 15 && (!long || (i.a != 15 && i.a != i.d))
        case .saturate, .saturate16:
            return true
        default:
            return false
        }
    }

    static func emit(_ i: MediaInstruction, into e: inout BlockEmitter) {
        e.load(0, ios: i.n)
        switch i.operation {
        case .halfwordMultiply(let nTop, let mTop, let wide, let long):
            e.load(1, ios: i.m)
            e.a.sbfx(w: 1, 1, lsb: mTop ? 16 : 0, width: 16)
            if !wide { e.a.sbfx(w: 0, 0, lsb: nTop ? 16 : 0, width: 16) }
            e.a.smaddl(x: 2, 0, 1, 31)
            if wide { e.a.asr(x: 2, 2, 16) }
            if long {
                e.load(3, ios: i.a)
                e.load(4, ios: i.d)
                e.a.orr(x: 3, 3, 4, lsl: 32)
                e.a.add(x: 2, 2, 3)
                e.store(ios: i.a, 2)
                e.a.lsr(x: 3, 2, 32)
                e.store(ios: i.d, 3)
                return
            }
            if i.a != 15 {
                e.load(3, ios: i.a)
                e.a.sxtw(x: 3, 3)
                e.a.add(x: 2, 2, 3)
                // accumulation may overflow without changing NZCV, Q stays set until MSR clears it
                e.a.sxtw(x: 3, 2)
                e.a.eor(x: 3, 3, 2)
                let fits = e.a.newLabel()
                e.a.cbz(x: 3, fits)
                setQ(into: &e)
                e.a.bind(fits)
            }
            e.store(ios: i.d, 2)

        case .saturate(let signed, let bits, let arithmeticRight, let shift):
            if arithmeticRight { e.a.asr(w: 0, 0, min(shift, 31)) }
            else if shift != 0 { e.a.lsl(w: 0, 0, shift) }
            e.saveFlags()
            clamp(source: 0, result: 1, signed: signed, bits: bits, into: &e)
            updateQIfChanged(source: 0, result: 1, into: &e)
            e.restoreFlags()
            e.store(ios: i.d, 1)

        case .saturate16(let signed, let bits):
            e.saveFlags()
            e.a.sbfx(w: 5, 0, lsb: 16, width: 16)
            e.a.sxth(w: 0, 0)
            clamp(source: 0, result: 1, signed: signed, bits: bits, into: &e)
            updateQIfChanged(source: 0, result: 1, into: &e)
            clamp(source: 5, result: 6, signed: signed, bits: bits, into: &e)
            updateQIfChanged(source: 5, result: 6, into: &e)
            e.a.bfi(w: 1, 6, lsb: 16, width: 16)
            e.restoreFlags()
            e.store(ios: i.d, 1)

        default:
            preconditionFailure("unsupported media instruction")
        }
    }

    private static func clamp(source: Int, result: Int, signed: Bool, bits: Int, into e: inout BlockEmitter) {
        let maximum = signed ? (UInt32(1) << (bits - 1)) - 1 : (UInt32(1) << bits) - 1
        let minimum = signed ? 0 &- (UInt32(1) << (bits - 1)) : 0
        e.constant(2, maximum)
        e.constant(3, minimum)
        e.a.cmp(w: source, 2)
        e.a.csel(w: result, source, 2, .le)
        e.a.cmp(w: result, 3)
        e.a.csel(w: result, result, 3, .ge)
    }

    private static func updateQIfChanged(source: Int, result: Int, into e: inout BlockEmitter) {
        e.a.cmp(w: source, result)
        e.a.cset(w: 4, .ne)
        e.a.ldr(w: 7, BlockEmitter.H.context, offset: DBTEngine.Context.cpsrControl)
        e.a.orr(w: 7, 7, 4, .lsl, 27)
        e.a.str(w: 7, BlockEmitter.H.context, offset: DBTEngine.Context.cpsrControl)
    }

    private static func setQ(into e: inout BlockEmitter) {
        e.a.ldr(w: 4, BlockEmitter.H.context, offset: DBTEngine.Context.cpsrControl)
        e.a.orr(w: 4, 4, imm: 1 << 27, scratch: 15)
        e.a.str(w: 4, BlockEmitter.H.context, offset: DBTEngine.Context.cpsrControl)
    }
}
