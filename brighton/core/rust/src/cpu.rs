//! integer instructions shared by the rust block compiler and in-place interpreter

#[derive(Clone, Copy, Debug)]
pub enum Operand {
    Immediate(u32, Option<bool>),
    Register(u32, u32, u32),
}

/// alu ops are the arm data processing opcodes, thumb-2 adds orn
pub const ORN: u32 = 16;

#[derive(Clone, Copy, Debug)]
pub enum Instruction {
    /// an rd of 15 only comes from a thumb add or mov of high registers: a branch that stays in thumb
    Alu { op: u32, flags: bool, rd: u32, rn: u32, operand: Operand },
    Wide { rd: u32, value: u32, top: bool },
    /// `arm` is a thumb blx, which goes on in arm state
    Branch { target: u32, link: bool, arm: bool },
    Exchange { rm: u32, link: bool },
    /// width 1, 2 or 4, or 8 for a doubleword into rt and rt2. an rn of 15 reads Align(pc, 4). a register offset has an
    /// lsl, lsr, asr or ror amount of 1 to 31, or no shift
    Memory { load: bool, width: u32, signed: bool, rn: u32, rt: u32, rt2: u32, offset: Operand, add: bool, pre: bool, writeback: bool },
    /// ldm and stm: the lowest register at the lowest address. never pc in a store list, never rn in the list with writeback
    Multiple { load: bool, rn: u32, list: u32, increment: bool, before: bool, writeback: bool },
    CompareBranch { rn: u32, target: u32, nonzero: bool },
    /// lsl, lsr, asr and ror by the low byte of rs
    Shift { kind: u32, flags: bool, rd: u32, rn: u32, rs: u32 },
    /// mul: flags are n and z, c and v stay
    Multiply { rd: u32, rn: u32, rm: u32, flags: bool },
    /// sxth, sxtb, uxth, uxtb of rm rotated right by `rotate` bytes
    Extend { rd: u32, rm: u32, signed: bool, half: bool, rotate: u32 },
    /// 0 rev, 1 rev16, 2 revsh, 3 rbit, 4 clz
    Reverse { rd: u32, rm: u32, kind: u32 },
    BitField { rd: u32, rn: u32, lsb: u32, width: u32, signed: bool },
    Mrs { rd: u32 },
    Msr { mask: u32, operand: Operand },
    /// mrs and msr of the current mode's spsr: never a mode change, its bank is in the register block
    MrsSaved { rd: u32 },
    MsrSaved { mask: u32, operand: Operand },
    /// cps with a mode change in arm state: `clear` and `set` are the i, f and a bits it names
    ChangeMode { clear: u32, set: u32, mode: u32 },
    /// an arm data processing instruction with s set that writes pc (movs pc, lr and subs pc, lr, #4): cpsr is restored from
    /// the spsr of the current mode
    ReturnAlu { op: u32, rn: u32, operand: Operand },
    /// ldm with the caret and pc in the list: the same restore, the pc from memory
    ReturnMultiple { rn: u32, list: u32, increment: bool, before: bool, writeback: bool },
    /// ldm and stm with the caret and no pc: the registers of the user bank, not those of the current mode
    UserMultiple { load: bool, rn: u32, list: u32, increment: bool, before: bool, writeback: bool },
    /// cpsie without a mode change
    Coprocessor { load: bool, cp: u32, opc1: u32, crn: u32, crm: u32, opc2: u32, rt: u32 },
    Unmask { bits: u32 },
    Mask { bits: u32 },
    Nop,
    /// mla and mls: rd = ra + rn * rm, or ra - rn * rm. flags (mla only) are n and z, c and v stay
    MultiplyAccumulate { rd: u32, rn: u32, rm: u32, ra: u32, subtract: bool, flags: bool },
    /// umull, smull, umlal and smlal: hi:lo = rn * rm, plus hi:lo when accumulating. flags are n and z of the 64 bits
    MultiplyLong { lo: u32, hi: u32, rn: u32, rm: u32, signed: bool, accumulate: bool, flags: bool },
    /// ldrex and strex of 1, 2, 4 or 8 bytes at rn + offset: a store writes 0 to rd when the exclusive monitor still holds
    /// that address and 1 otherwise, closing the monitor either way
    Exclusive { load: bool, size: u32, rn: u32, rt: u32, rt2: u32, rd: u32, offset: u32 },
    ClearExclusive,
    /// tbb and tbh: a branch forward by twice the byte or halfword at rn + rm (rm * 2 for tbh)
    TableBranch { rn: u32, rm: u32, half: bool },
    /// an arm data processing instruction whose operand is rm shifted by the low byte of rs
    AluShifted { op: u32, flags: bool, rd: u32, rn: u32, rm: u32, kind: u32, rs: u32 },
    /// bfi, bfc when rn is 15
    BitInsert { rd: u32, rn: u32, lsb: u32, width: u32 },
    /// sxtab, sxtah, uxtab and uxtah: rd = rn + the extended rm rotated right by `rotate` bytes
    ExtendAdd { rd: u32, rn: u32, rm: u32, signed: bool, half: bool, rotate: u32 },
    /// blx of an immediate in arm state: the link, then thumb at `target`
    BranchToThumb { target: u32 },
    /// advanced simd, on d registers or (`quad`) the q register made of d and d + 1. d, n and m number d registers.
    /// op 0 vand, 1 vbic, 2 vorr, 3 vorn, 4 veor, 5 vbsl, 6 vbit, 7 vbif
    VectorLogical { op: u32, d: u32, n: u32, m: u32, quad: bool },
    /// vadd and vsub of elements of `size` bytes
    VectorAdd { subtract: bool, size: u32, d: u32, n: u32, m: u32, quad: bool },
    /// shifts by an immediate of elements of `size` bits: op 0 vshr, 1 vsra, 4 vsri, 5 vshl, 6 vsli
    VectorShift { op: u32, unsigned: bool, size: u32, shift: u32, d: u32, m: u32, quad: bool },
    /// vext: the bytes of m:n from byte `bytes` of n on
    VectorExtract { bytes: u32, d: u32, n: u32, m: u32, quad: bool },
    /// vrev: elements of `size` bits reversed in each `region` of bits
    VectorReverse { region: u32, size: u32, d: u32, m: u32, quad: bool },
    /// vmov and vmvn of an immediate, already expanded to 64 bits
    VectorImmediate { value: u64, d: u32, quad: bool },
    /// vdup of the low `size` bits of rt
    VectorDuplicate { size: u32, d: u32, rt: u32, quad: bool },
    /// vld1 and vst1 of `count` whole d registers from d on: rm 15 keeps rn, 13 adds the size, any other adds rm
    VectorElements { load: bool, d: u32, count: u32, rn: u32, rm: u32 },
    /// vmov between two core registers and the 8 bytes at `offset` in the vector registers: a d register, or two
    /// consecutive s registers. rt takes or gives the low word, rt2 the high one
    VectorMoveTwo { to_core: bool, rt: u32, rt2: u32, offset: u32 },
    /// vldr, vstr, vldm and vstm of `count` registers of `size` bytes: s registers from `first` (size 4) or d registers.
    /// The access starts at rn + offset (rn 15 reads Align(pc, 4)); writeback adds or (`decrement`) takes the size
    VectorTransfer { load: bool, size: u32, first: u32, count: u32, rn: u32, offset: u32, writeback: bool, decrement: bool },
    /// svc: the supervisor call exception, taken by the rust interpreter (see `interpreter::supervisor_call`)
    SupervisorCall,
    /// srs: lr and the spsr of the current mode to the stack of `mode`, from its sp (increment after, decrement before and
    /// the other two), with writeback to that sp
    StoreReturnState { increment: bool, before: bool, writeback: bool, mode: u32 },
    /// uqadd8 and uqsub8: four unsigned saturating byte lanes
    SaturatingBytes { rd: u32, rn: u32, rm: u32, subtract: bool },
    /// sxtb16, uxtb16, sxtab16 and uxtab16: bytes 0 and 2 of rm rotated right by `rotate` bytes, extended to halfwords,
    /// plus the halfwords of rn unless it is 15
    Extend16 { rd: u32, rn: u32, rm: u32, signed: bool, rotate: u32 },
    /// an advanced simd instruction (in its arm form) that translated code leaves to the rust interpreter: the widening,
    /// narrowing and pairwise operations and the interleaving loads and stores (see `interpreter::neon_extra`)
    NeonExtra { word: u32 },
    /// a vfp data processing instruction (vadd, vmul, vcmp, vcvt and the like) that translated code leaves to the rust
    /// interpreter (see `interpreter::vfp_extra`)
    VfpExtra { word: u32 },
    /// smmul, smmla and smmls: the top word of rn * rm (signed), added to or taken from ra << 32 unless ra is 15, rounded
    /// to nearest with `round`
    MultiplyHigh { rd: u32, rn: u32, rm: u32, ra: u32, subtract: bool, round: bool },
    /// pkhbt (rn's bottom half, rm << shift's top half) and pkhtb (rn's top half, rm asr shift's bottom half, 0 for 32)
    Pack { rd: u32, rn: u32, rm: u32, shift: u32, top: bool },
}

/// the advanced simd forms `Instruction::NeonExtra` stands for
fn neon_extra(word: u32) -> bool {
    let data = word >> 25 == 0x79;
    data && word & 0xfe80_0fd0 == 0xf280_0a10 && matches!((word >> 19) & 7, 1 | 2 | 4) ||      // vshll, vmovl
    data && word & 0xfe80_0e90 == 0xf280_0810 && (word >> 19) & 7 != 0 ||                      // narrowing shifts
    word & 0xffb3_0f10 == 0xf3b2_0200 && (word >> 18) & 3 != 3 ||                              // vmovn, vqmovn, vqmovun
    data && word & 0xfe80_0050 == 0xf280_0000 && (word >> 20) & 3 != 3 && matches!((word >> 8) & 15, 0 | 1 | 2 | 3 | 8 | 10 | 12) ||
    word & 0xff80_0f50 == 0xf200_0b10 && (word >> 20) & 3 != 3 ||                              // vpadd
    word & 0xffb3_0b10 == 0xf3b0_0200 && (word >> 18) & 3 != 3 ||                              // vpaddl, vpadal
    word & 0xff90_0000 == 0xf400_0000 && matches!((word >> 8) & 15, 0 | 1 | 3 | 4 | 5 | 8 | 9) ||
    word & 0xff90_0000 == 0xf480_0000 ||
    word & 0xfe80_0f10 == 0xf200_0d00 && (word >> 20) & 1 == 0 ||                              // vadd, vsub, vpadd, vabd .f32
    word & 0xfe80_0f10 == 0xf200_0d10 && (word >> 20) & 1 == 0 ||                              // vmla, vmls, vmul .f32
    word & 0xff80_0f10 == 0xf200_0f00 && (word >> 20) & 1 == 0 ||                              // vmax, vmin .f32
    word & 0xffb0_0c10 == 0xf3b0_0800 ||                                                       // vtbl, vtbx
    word & 0xffb0_0f90 == 0xf3b0_0c00 && (word >> 16) & 7 != 0                                 // vdup of a scalar
}

/// sp and pc, which the thumb-2 data processing forms do not take
fn bad(register: u32) -> bool { register == 13 || register == 15 }

/// AdvSIMDExpandImm for the vmov and vmvn forms, none for the vorr, vbic and float forms
fn simd_immediate(op: u32, cmode: u32, imm8: u32) -> Option<u64> {
    let imm = imm8 as u64;
    let replicate32 = |v: u64| v | v << 32;
    let replicate16 = |v: u64| v | v << 16 | v << 32 | v << 48;
    let value = match cmode {
        0 | 2 | 4 | 6 => replicate32(imm << (8 * (cmode / 2))),
        8 | 10 => replicate16(imm << (8 * ((cmode - 8) / 2))),
        12 => replicate32(imm << 8 | 0xff),
        13 => replicate32(imm << 16 | 0xffff),
        14 if op == 0 => imm * 0x0101_0101_0101_0101,
        14 => (0..8).fold(0u64, |v, bit| if imm8 & (1 << bit) != 0 { v | 0xff << (8 * bit) } else { v }),
        _ => return None,
    };
    if cmode & 1 != 0 && cmode < 12 { return None; }
    Some(if op == 1 && cmode != 14 { !value } else { value })
}

/// the advanced simd and vfp transfers of an arm word (condition 15 for the simd ones, any for the vfp ones)
fn decode_vector(word: u32) -> Option<Instruction> {
    // arm64 uses the swift vector translator for fpscr modes and undefined encodings
    if !cfg!(any(target_arch = "x86_64", test)) { return None; }
    if neon_extra(word) { return Some(Instruction::NeonExtra { word }); }
    if word >> 28 != 15 && word & 0x0f00_0e10 == 0x0e00_0a00 { return Some(Instruction::VfpExtra { word }); }
    let vd = (word >> 12) & 15 | (word >> 18) & 16;
    let vn = (word >> 16) & 15 | (word >> 3) & 16;
    let vm = word & 15 | (word >> 1) & 16;
    let quad = word & 0x40 != 0;
    let even = |r: u32| !quad || r & 1 == 0;
    if word >> 25 == 0x79 {
        let unsigned = word & (1 << 24) != 0;
        let a = (word >> 8) & 15;
        if word & (1 << 23) == 0 {
            if !(even(vd) && even(vn) && even(vm)) { return None; }
            let c = (word >> 20) & 3;
            if a == 1 && word & 0x10 != 0 { return Some(Instruction::VectorLogical { op: (unsigned as u32) * 4 + c, d: vd, n: vn, m: vm, quad }); }
            if a == 8 && word & 0x10 == 0 { return Some(Instruction::VectorAdd { subtract: unsigned, size: 1 << c, d: vd, n: vn, m: vm, quad }); }
            return None;
        }
        if word & 0xffb0_0010 == 0xf2b0_0000 {
            let bytes = (word >> 8) & 15;
            if !(even(vd) && even(vn) && even(vm)) || !quad && bytes > 7 { return None; }
            return Some(Instruction::VectorExtract { bytes, d: vd, n: vn, m: vm, quad });
        }
        if word & 0xffb3_0e10 == 0xf3b0_0000 {
            let (op, size) = ((word >> 7) & 3, (word >> 18) & 3);
            if op + size >= 3 || !(even(vd) && even(vm)) { return None; }
            return Some(Instruction::VectorReverse { region: 64 >> op, size: 8 << size, d: vd, m: vm, quad });
        }
        if word & 0x10 != 0 {
            let total = (word >> 7) & 1;
            let imm6 = (word >> 16) & 63;
            if total == 0 && imm6 >> 3 == 0 {
                // one register and a modified immediate
                let imm8 = (word >> 17) & 0x80 | (word >> 12) & 0x70 | word & 15;
                if !even(vd) { return None; }
                let value = simd_immediate((word >> 5) & 1, (word >> 8) & 15, imm8)?;
                return Some(Instruction::VectorImmediate { value, d: vd, quad });
            }
            let size = if total == 1 { 64 } else if imm6 & 32 != 0 { 32 } else if imm6 & 16 != 0 { 16 } else { 8 };
            let value = total << 6 | imm6;
            if !(even(vd) && even(vm)) { return None; }
            let (op, shift) = match (a, unsigned) {
                (0, _) => (0, 2 * size - value), (1, _) => (1, 2 * size - value), (4, true) => (4, 2 * size - value),
                (5, false) => (5, value - size), (5, true) => (6, value - size), _ => return None,
            };
            return Some(Instruction::VectorShift { op, unsigned, size, shift, d: vd, m: vm, quad });
        }
        return None;
    }
    if word & 0xff90_0000 == 0xf400_0000 {
        let count = match (word >> 8) & 15 { 7 => 1, 10 => 2, 6 => 3, 2 => 4, _ => return None };
        let (rn, rm) = ((word >> 16) & 15, word & 15);
        if rn == 15 || vd + count > 32 || count == 1 && word & 0x20 != 0 { return None; }
        return Some(Instruction::VectorElements { load: word & (1 << 21) != 0, d: vd, count, rn, rm });
    }
    // vdup from a core register
    if word & 0x0f90_0f5f == 0x0e80_0b10 {
        let size = match ((word >> 22) & 1, (word >> 5) & 1) { (1, 0) => 8, (0, 1) => 16, (0, 0) => 32, _ => return None };
        let rt = (word >> 12) & 15;
        let d = (word >> 16) & 15 | (word >> 3) & 16;
        let quad = word & (1 << 21) != 0;
        if rt == 15 || quad && d & 1 != 0 { return None; }
        return Some(Instruction::VectorDuplicate { size, d, rt, quad });
    }
    // vmov of a d register or two s registers to or from two core registers (before vldm, whose encoding it shares)
    if word & 0x0fe0_0ed0 == 0x0c40_0a10 {
        let (to_core, rt2, rt) = (word & (1 << 20) != 0, (word >> 16) & 15, (word >> 12) & 15);
        let double = word & 0x100 != 0;
        let offset = if double { (word & 15 | (word >> 1) & 16) * 8 } else { ((word & 15) << 1 | (word >> 5) & 1) * 4 };
        if rt == 15 || rt2 == 15 || to_core && rt == rt2 || !double && offset == 31 * 4 { return None; }
        return Some(Instruction::VectorMoveTwo { to_core, rt, rt2, offset });
    }
    // vldr, vstr, vldm and vstm of s or d registers
    if word & 0x0e00_0e00 == 0x0c00_0a00 {
        let (p, u, w, load) = (word >> 24 & 1, word >> 23 & 1, word >> 21 & 1, word & (1 << 20) != 0);
        let rn = (word >> 16) & 15;
        let double = word & 0x100 != 0;
        let first = if double { (word >> 12) & 15 | (word >> 18) & 16 } else { ((word >> 12) & 15) << 1 | (word >> 22) & 1 };
        let imm8 = word & 255;
        let size = if double { 8 } else { 4 };
        if p == 1 && w == 0 {
            let offset = if u == 1 { imm8 * 4 } else { (imm8 * 4).wrapping_neg() };
            return Some(Instruction::VectorTransfer { load, size, first, count: 1, rn, offset, writeback: false, decrement: false });
        }
        let count = if double { imm8 / 2 } else { imm8 };
        if p == u || rn == 15 && w == 1 || count == 0 || double && (imm8 & 1 != 0 || count > 16) || first + count > if double { 32 } else { 32 } { return None; }
        let decrement = p == 1;
        return Some(Instruction::VectorTransfer { load, size, first, count, rn, offset: if decrement { (size * count).wrapping_neg() } else { 0 },
            writeback: w == 1, decrement });
    }
    None
}

pub fn decode_arm(word: u32, pc: u32) -> Option<(Instruction, u32)> {
    let condition = word >> 28;
    let body = word & 0x0fff_ffff;
    if condition == 15 {
        // cps with a mode: imod 00 names no mask bit, 10 clears the named ones, 11 sets them, 01 is reserved
        if word & 0xfff3_fe20 == 0xf102_0000 {
            let bits = word & 0x1c0;
            return match (word >> 18) & 3 {
                0 if bits == 0 => Some((Instruction::ChangeMode { clear: 0, set: 0, mode: word & 31 }, 14)),
                2 => Some((Instruction::ChangeMode { clear: bits, set: 0, mode: word & 31 }, 14)),
                3 => Some((Instruction::ChangeMode { clear: 0, set: bits, mode: word & 31 }, 14)),
                _ => None,
            };
        }
        if word & 0xffff_fe3f == 0xf10c_0000 {
            return Some((Instruction::Mask { bits: word & 0x1c0 }, 14));
        }
        if word & 0xffff_fe3f == 0xf108_0000 && word & 0x1c0 != 0 {
            return Some((Instruction::Unmask { bits: word & 0x1c0 }, 14));
        }
        if word & 0xfe00_0000 == 0xfa00_0000 {
            let offset = ((word << 8) as i32 >> 6) as u32 | (word >> 23) & 2;
            return Some((Instruction::BranchToThumb { target: pc.wrapping_add(8).wrapping_add(offset) }, 14));
        }
        // only immediate pld is a hint in ARMDecoder
        if word & 0xff30_f000 == 0xf510_f000 {
            return Some((Instruction::Nop, 14));
        }
        // dsb, dmb and isb order nothing for one cpu, clrex closes the monitor
        if matches!(word & 0xffff_fff0, 0xf57f_f040 | 0xf57f_f050 | 0xf57f_f060) { return Some((Instruction::Nop, 14)); }
        if word == 0xf57f_f01f { return Some((Instruction::ClearExclusive, 14)); }
        if word & 0xfe5f_ffe0 == 0xf84d_0500 {
            return Some((Instruction::StoreReturnState { increment: word & (1 << 23) != 0, before: word & (1 << 24) != 0,
                writeback: word & (1 << 21) != 0, mode: word & 31 }, 14));
        }
        return decode_vector(word).map(|i| (i, 14));
    }
    if word & 0x0f00_0000 == 0x0f00_0000 { return Some((Instruction::SupervisorCall, condition)); }
    let rd = (word >> 12) & 15;
    let rn = (word >> 16) & 15;
    if body & 0x0fff_fff0 == 0x012f_ff10 || body & 0x0fff_fff0 == 0x012f_ff30 {
        return Some((Instruction::Exchange { rm: word & 15, link: body & 0x20 != 0 }, condition));
    }
    if word & 0x0e00_0000 == 0x0a00_0000 {
        let offset = ((word << 8) as i32 >> 6) as u32;
        return Some((Instruction::Branch { target: pc.wrapping_add(8).wrapping_add(offset), link: word & (1 << 24) != 0, arm: false }, condition));
    }
    if body & 0x0fb0_0000 == 0x0300_0000 && rd != 15 {
        return Some((Instruction::Wide { rd, value: ((word >> 4) & 0xf000) | (word & 0xfff), top: word & (1 << 22) != 0 }, condition));
    }
    if body & 0x0fbf_0fff == 0x010f_0000 && rd != 15 {
        return Some((if word & (1 << 22) != 0 { Instruction::MrsSaved { rd } } else { Instruction::Mrs { rd } }, condition));
    }
    // smmul, smmla and smmls: cccc 0111 0101 dddd aaaa mmmm 0SR1 nnnn, S the subtracting smmls (with 11R1)
    if word & 0x0ff0_0010 == 0x0750_0010 && matches!(word & 0xc0, 0 | 0xc0) {
        let (rd, ra, rm, rn) = ((word >> 16) & 15, (word >> 12) & 15, (word >> 8) & 15, word & 15);
        let subtract = word & 0xc0 == 0xc0;
        if word & 0xc0 == 0x40 || rd == 15 || rm == 15 || rn == 15 || subtract && ra == 15 { return None; }
        return Some((Instruction::MultiplyHigh { rd, rn, rm, ra, subtract, round: word & 0x20 != 0 }, condition));
    }
    // pkhbt and pkhtb: cccc 0110 1000 nnnn dddd iiii it01 mmmm
    if word & 0x0ff0_0030 == 0x0680_0010 {
        let rm = word & 15;
        if rn == 15 || rd == 15 || rm == 15 { return None; }
        return Some((Instruction::Pack { rd, rn, rm, shift: (word >> 7) & 31, top: word & 0x40 != 0 }, condition));
    }
    // mul, mla, mls, umull, umlal, smull and smlal
    if word & 0x0f00_00f0 == 0x0000_0090 {
        let (rm, rs, low, high) = (word & 15, (word >> 8) & 15, (word >> 12) & 15, (word >> 16) & 15);
        let flags = word & (1 << 20) != 0;
        if rm == 15 || rs == 15 || high == 15 { return None; }
        return match (word >> 21) & 7 {
            0 => Some((Instruction::Multiply { rd: high, rn: rm, rm: rs, flags }, condition)),
            1 if low != 15 => Some((Instruction::MultiplyAccumulate { rd: high, rn: rm, rm: rs, ra: low, subtract: false, flags }, condition)),
            3 if low != 15 && !flags => Some((Instruction::MultiplyAccumulate { rd: high, rn: rm, rm: rs, ra: low, subtract: true, flags }, condition)),
            op @ 4..=7 if low != 15 && low != high =>
                Some((Instruction::MultiplyLong { lo: low, hi: high, rn: rm, rm: rs, signed: op & 2 != 0, accumulate: op & 1 != 0, flags }, condition)),
            _ => None,
        };
    }
    // ldrex and strex, of a word, a doubleword, a byte or a halfword
    if word & 0x0f80_0ff0 == 0x0180_0f90 {
        let size = [4, 8, 1, 2][((word >> 21) & 3) as usize];
        let load = word & (1 << 20) != 0;
        if rn == 15 || rd == 15 { return None; }
        if load {
            if word & 15 != 15 || size == 8 && (rd & 1 != 0 || rd == 14) { return None; }
            return Some((Instruction::Exclusive { load, size, rn, rt: rd, rt2: rd + 1, rd: 0, offset: 0 }, condition));
        }
        let rt = word & 15;
        if rt == 15 || rd == rn || rd == rt || size == 8 && (rt & 1 != 0 || rt == 14 || rd == rt + 1) { return None; }
        return Some((Instruction::Exclusive { load, size, rn, rt, rt2: rt + 1, rd, offset: 0 }, condition));
    }
    if word & 0x0fff_0ff0 == 0x016f_0f10 && rd != 15 && word & 15 != 15 {
        return Some((Instruction::Reverse { rd, rm: word & 15, kind: 4 }, condition));
    }
    if word & 0x0fbf_0f70 == 0x06bf_0f30 && rd != 15 && word & 15 != 15 {
        // rev, rev16, rbit and revsh
        let kind = match (word >> 22 & 1, word >> 7 & 1) { (0, 0) => 0, (0, _) => 1, (_, 0) => 3, _ => 2 };
        return Some((Instruction::Reverse { rd, rm: word & 15, kind }, condition));
    }
    if word & 0x0fa0_0070 == 0x07a0_0050 && rd != 15 && word & 15 != 15 {
        let (lsb, width) = ((word >> 7) & 31, ((word >> 16) & 31) + 1);
        if lsb + width > 32 { return None; }
        return Some((Instruction::BitField { rd, rn: word & 15, lsb, width, signed: word & (1 << 22) == 0 }, condition));
    }
    if word & 0x0fe0_0070 == 0x07c0_0010 && rd != 15 {
        let (lsb, msb) = ((word >> 7) & 31, (word >> 16) & 31);
        if msb < lsb { return None; }
        return Some((Instruction::BitInsert { rd, rn: word & 15, lsb, width: msb - lsb + 1 }, condition));
    }
    if word & 0x0fb0_03f0 == 0x0680_0070 && rd != 15 && word & 15 != 15 {
        return Some((Instruction::Extend16 { rd, rn, rm: word & 15, signed: word & (1 << 22) == 0, rotate: (word >> 10) & 3 }, condition));
    }
    if word & 0x0f80_03f0 == 0x0680_0070 && matches!((word >> 20) & 7, 2 | 3 | 6 | 7) && rd != 15 && rn != 15 && word & 15 != 15 {
        let op = (word >> 20) & 7;
        return Some((Instruction::ExtendAdd { rd, rn, rm: word & 15, signed: op < 4, half: op & 1 != 0, rotate: (word >> 10) & 3 }, condition));
    }
    // sxtb, sxth, uxtb and uxth with a rotation, not the accumulating or 16-bit lane forms
    if word & 0x0f8f_03f0 == 0x068f_0070 && matches!((word >> 20) & 7, 2 | 3 | 6 | 7) && rd != 15 && word & 15 != 15 {
        let op = (word >> 20) & 7;
        return Some((Instruction::Extend { rd, rm: word & 15, signed: op < 4, half: op & 1 != 0, rotate: (word >> 10) & 3 }, condition));
    }
    if body & 0x0db0_f000 == 0x0120_f000 {
        let saved = word & (1 << 22) != 0;
        let operand = if word & (1 << 25) != 0 {
            let rotate = ((word >> 8) & 15) * 2;
            Operand::Immediate((word & 255).rotate_right(rotate), None)
        } else if word & 0xff0 == 0 {
            Operand::Register(word & 15, 0, 0)
        } else { return None };
        let fields = (word >> 16) & 15;
        if word & (1 << 25) != 0 && fields == 0 {
            return if !saved && body & 0x000f_fffc == 0x0000_f000 && word & 255 != 3 { Some((Instruction::Nop, condition)) } else { None };
        }
        let mut mask = 0;
        for byte in 0..4 { if fields & (1 << byte) != 0 { mask |= 255 << (byte * 8); } }
        if saved { return if mask == 0 { None } else { Some((Instruction::MsrSaved { mask, operand }, condition)) }; }
        return Some((Instruction::Msr { mask, operand }, condition));
    }
    if word & 0x0e00_0e00 == 0x0c00_0a00 || word & 0x0f90_0f5f == 0x0e80_0b10 || word & 0x0f00_0e10 == 0x0e00_0a00 {
        if let Some(i) = decode_vector(word) { return Some((i, condition)); }
    }
    if word & 0x0ff0_0f70 == 0x0660_0f70 && word & 0x80 == 0x80 || word & 0x0ff0_0ff0 == 0x0660_0f90 {
        let (rd, rn, rm) = ((word >> 12) & 15, (word >> 16) & 15, word & 15);
        if rd == 15 || rn == 15 || rm == 15 { return None; }
        return Some((Instruction::SaturatingBytes { rd, rn, rm, subtract: word & 0xf0 == 0xf0 }, condition));
    }
    if body & 0x0f00_0010 == 0x0e00_0010 {
        return Some((Instruction::Coprocessor { load: word & (1 << 20) != 0, cp: (word >> 8) & 15,
            opc1: (word >> 21) & 7, crn: rn, crm: word & 15, opc2: (word >> 5) & 7, rt: rd }, condition));
    }
    // ldr and str with an immediate offset, or a register shifted by a constant
    // a word load into pc is a branch that interworks
    let pc_load = rd == 15 && word & (1 << 20) != 0 && word & (1 << 22) == 0;
    if (word & 0x0e00_0000 == 0x0400_0000 || word & 0x0e00_0010 == 0x0600_0000) && (rd != 15 || pc_load) && !(rn == 15 && word & (1 << 21) != 0) {
        let pre = word & (1 << 24) != 0;
        let writeback = !pre || word & (1 << 21) != 0;
        if writeback && (rn == 15 || rn == rd) { return None; }
        let offset = if word & (1 << 25) == 0 { Operand::Immediate(word & 0xfff, None) } else {
            let (rm, kind, amount) = (word & 15, (word >> 5) & 3, (word >> 7) & 31);
            // lsr and asr #32 and rrx are left to the swift paths
            if rm == 15 || amount == 0 && kind != 0 || writeback && rm == rn { return None; }
            Operand::Register(rm, kind, amount)
        };
        return Some((Instruction::Memory { load: word & (1 << 20) != 0, width: if word & (1 << 22) != 0 { 1 } else { 4 }, signed: false,
            rn, rt: rd, rt2: 0, offset, add: word & (1 << 23) != 0, pre, writeback }, condition));
    }
    // ldrh, strh, ldrsb, ldrsh, ldrd and strd
    if word & 0x0e00_0090 == 0x0000_0090 && word & 0x60 != 0 {
        let pre = word & (1 << 24) != 0;
        if !pre && word & (1 << 21) != 0 { return None; }
        let writeback = !pre || word & (1 << 21) != 0;
        let load = word & (1 << 20) != 0;
        let (load, width, signed) = match ((word >> 5) & 3, load) {
            (1, true) => (true, 2, false), (2, true) => (true, 1, true), (3, true) => (true, 2, true),
            (1, false) => (false, 2, false), (2, false) => (true, 8, false), _ => (false, 8, false),
        };
        let offset = if word & (1 << 22) != 0 { Operand::Immediate(((word >> 4) & 0xf0) | (word & 15), None) } else {
            if word & 0xf00 != 0 || word & 15 == 15 { return None; }
            Operand::Register(word & 15, 0, 0)
        };
        let rt2 = if width == 8 { rd + 1 } else { 0 };
        if rd == 15 || writeback && (rn == 15 || rn == rd) { return None; }
        if width == 8 && (rd & 1 != 0 || rd == 14 || writeback && rn == rt2) { return None; }
        if let Operand::Register(rm, _, _) = offset {
            if writeback && rm == rn || width == 8 && load && (rm == rd || rm == rt2) { return None; }
        }
        return Some((Instruction::Memory { load, width, signed, rn, rt: rd, rt2, offset, add: word & (1 << 23) != 0, pre, writeback }, condition));
    }
    // ldm and stm without user registers
    if word & 0x0e50_8000 == 0x0850_8000 {
        let (writeback, list) = (word & (1 << 21) != 0, word & 0xffff);
        if rn == 15 || writeback && list & (1 << rn) != 0 { return None; }
        return Some((Instruction::ReturnMultiple { rn, list, increment: word & (1 << 23) != 0, before: word & (1 << 24) != 0, writeback }, condition));
    }
    if word & 0x0e40_0000 == 0x0840_0000 {
        let (load, writeback, list) = (word & (1 << 20) != 0, word & (1 << 21) != 0, word & 0xffff);
        if rn == 15 || list == 0 || list & 0x8000 != 0 || writeback && list & (1 << rn) != 0 { return None; }
        return Some((Instruction::UserMultiple { load, rn, list, increment: word & (1 << 23) != 0, before: word & (1 << 24) != 0, writeback }, condition));
    }
    if word & 0x0e40_0000 == 0x0800_0000 {
        let (load, writeback, list) = (word & (1 << 20) != 0, word & (1 << 21) != 0, word & 0xffff);
        if rn == 15 || list == 0 || writeback && list & (1 << rn) != 0 || !load && list & 0x8000 != 0 { return None; }
        return Some((Instruction::Multiple { load, rn, list, increment: word & (1 << 23) != 0, before: word & (1 << 24) != 0, writeback }, condition));
    }
    if word & 0x0c00_0000 != 0 { return None; }
    let op = (word >> 21) & 15;
    let flags = word & (1 << 20) != 0;
    if (8..=11).contains(&op) && !flags { return None; }
    let operand = if word & (1 << 25) != 0 {
        let rotate = ((word >> 8) & 15) * 2;
        let value = (word & 255).rotate_right(rotate);
        Operand::Immediate(value, if rotate != 0 { Some(value >> 31 != 0) } else { None })
    } else {
        if word & 0x10 != 0 {
            let (rm, rs) = (word & 15, (word >> 8) & 15);
            if word & 0x80 != 0 || rd == 15 || rn == 15 || rm == 15 || rs == 15 { return None; }
            return Some((Instruction::AluShifted { op, flags, rd, rn, rm, kind: (word >> 5) & 3, rs }, condition));
        }
        Operand::Register(word & 15, (word >> 5) & 3, (word >> 7) & 31)
    };
    if rd == 15 && !(8..=11).contains(&op) && flags { return Some((Instruction::ReturnAlu { op, rn, operand }, condition)); }
    Some((Instruction::Alu { op, flags, rd, rn, operand }, condition))
}

fn memory(load: bool, width: u32, signed: bool, rn: u32, rt: u32, offset: Operand) -> Option<(Instruction, u32)> {
    Some((Instruction::Memory { load, width, signed, rn, rt, rt2: 0, offset, add: true, pre: true, writeback: false }, 14))
}

pub fn decode_thumb(word: u16, pc: u32) -> Option<(Instruction, u32)> {
    let word = word as u32;
    if word & 0xff00 == 0xdf00 { return Some((Instruction::SupervisorCall, 14)); }
    let rd = word & 7;
    let rn = (word >> 3) & 7;
    let operand_pc = pc.wrapping_add(4);
    if word & 0xe000 == 0 && word & 0x1800 != 0x1800 {
        let shift = (word >> 11) & 3;
        return Some((Instruction::Alu { op: 13, flags: true, rd, rn: 0,
            operand: Operand::Register(rn, shift, (word >> 6) & 31) }, 14));
    }
    if word & 0xf800 == 0x1800 {
        let rhs = (word >> 6) & 7;
        return Some((Instruction::Alu { op: if word & 0x200 != 0 { 2 } else { 4 }, flags: true, rd, rn,
            operand: if word & 0x400 != 0 { Operand::Immediate(rhs, None) } else { Operand::Register(rhs, 0, 0) } }, 14));
    }
    if word & 0xe000 == 0x2000 {
        let rn = (word >> 8) & 7;
        let op = [13, 10, 4, 2][((word >> 11) & 3) as usize];
        return Some((Instruction::Alu { op, flags: true, rd: rn, rn, operand: Operand::Immediate(word & 255, None) }, 14));
    }
    if word & 0xf800 == 0xe000 {
        let offset = ((word << 21) as i32 >> 20) as u32;
        return Some((Instruction::Branch { target: operand_pc.wrapping_add(offset), link: false, arm: false }, 14));
    }
    if word & 0xf000 == 0xd000 && (word >> 8) & 15 < 14 {
        let offset = ((word << 24) as i32 >> 23) as u32;
        return Some((Instruction::Branch { target: operand_pc.wrapping_add(offset), link: false, arm: false }, (word >> 8) & 15));
    }
    if word & 0xff00 == 0x4700 {
        return Some((Instruction::Exchange { rm: (word >> 3) & 15, link: word & 0x80 != 0 }, 14));
    }
    if word & 0xe000 == 0x6000 {
        let byte = word & 0x1000 != 0;
        return memory(word & 0x800 != 0, if byte { 1 } else { 4 }, false, rn, rd,
            Operand::Immediate(((word >> 6) & 31) << if byte { 0 } else { 2 }, None));
    }
    if word & 0xfff8 == 0xb670 {
        return Some((Instruction::Mask { bits: (word & 7) << 6 }, 14));
    }
    if word & 0xfff8 == 0xb660 && word & 7 != 0 {
        return Some((Instruction::Unmask { bits: (word & 7) << 6 }, 14));
    }
    if word == 0xbf00 { return Some((Instruction::Nop, 14)); }
    if word & 0xfc00 == 0x4000 {
        // 16-bit data processing on low registers: rd is also the first operand, rn holds rm
        let register = Operand::Register(rn, 0, 0);
        let alu = |op| Some((Instruction::Alu { op, flags: true, rd, rn: rd, operand: register }, 14));
        return match (word >> 6) & 15 {
            0 => alu(0), 1 => alu(1), 5 => alu(5), 6 => alu(6), 8 => alu(8), 10 => alu(10), 11 => alu(11),
            12 => alu(12), 14 => alu(14), 15 => alu(15),
            9 => Some((Instruction::Alu { op: 3, flags: true, rd, rn, operand: Operand::Immediate(0, None) }, 14)),
            13 => Some((Instruction::Multiply { rd, rn: rd, rm: rn, flags: true }, 14)),
            op => Some((Instruction::Shift { kind: match op { 2 => 0, 3 => 1, 4 => 2, _ => 3 }, flags: true, rd, rn: rd, rs: rn }, 14)),
        };
    }
    if word & 0xfc00 == 0x4400 {
        let rdn = (word & 7) | ((word >> 4) & 8);
        let rm = (word >> 3) & 15;
        let register = Operand::Register(rm, 0, 0);
        return match (word >> 8) & 3 {
            0 => Some((Instruction::Alu { op: 4, flags: false, rd: rdn, rn: rdn, operand: register }, 14)),
            1 if rdn != 15 => Some((Instruction::Alu { op: 10, flags: true, rd: 0, rn: rdn, operand: register }, 14)),
            2 => Some((Instruction::Alu { op: 13, flags: false, rd: rdn, rn: 0, operand: register }, 14)),
            _ => None,
        };
    }
    if word & 0xf800 == 0x4800 {
        return memory(true, 4, false, 15, (word >> 8) & 7, Operand::Immediate((word & 255) << 2, None));
    }
    if word & 0xf000 == 0x5000 {
        let (load, width, signed) = match (word >> 9) & 7 {
            0 => (false, 4, false), 1 => (false, 2, false), 2 => (false, 1, false), 3 => (true, 1, true),
            4 => (true, 4, false), 5 => (true, 2, false), 6 => (true, 1, false), _ => (true, 2, true),
        };
        return memory(load, width, signed, rn, rd, Operand::Register((word >> 6) & 7, 0, 0));
    }
    if word & 0xf000 == 0x8000 {
        return memory(word & 0x800 != 0, 2, false, rn, rd, Operand::Immediate(((word >> 6) & 31) << 1, None));
    }
    if word & 0xf000 == 0x9000 {
        return memory(word & 0x800 != 0, 4, false, 13, (word >> 8) & 7, Operand::Immediate((word & 255) << 2, None));
    }
    if word & 0xf000 == 0xa000 {
        let (rd, imm) = ((word >> 8) & 7, (word & 255) << 2);
        return if word & 0x800 == 0 {
            Some((Instruction::Wide { rd, value: (operand_pc & !3).wrapping_add(imm), top: false }, 14))
        } else {
            Some((Instruction::Alu { op: 4, flags: false, rd, rn: 13, operand: Operand::Immediate(imm, None) }, 14))
        };
    }
    if word & 0xff00 == 0xb000 {
        return Some((Instruction::Alu { op: if word & 0x80 != 0 { 2 } else { 4 }, flags: false, rd: 13, rn: 13,
            operand: Operand::Immediate((word & 127) << 2, None) }, 14));
    }
    if word & 0xf500 == 0xb100 {
        let offset = ((word >> 9) & 1) << 6 | ((word >> 3) & 31) << 1;
        return Some((Instruction::CompareBranch { rn: rd, target: operand_pc.wrapping_add(offset), nonzero: word & 0x800 != 0 }, 14));
    }
    if word & 0xff00 == 0xb200 {
        let op = (word >> 6) & 3;
        return Some((Instruction::Extend { rd, rm: rn, signed: op < 2, half: op & 1 == 0, rotate: 0 }, 14));
    }
    if word & 0xfe00 == 0xb400 || word & 0xfe00 == 0xbc00 {
        let load = word & 0x800 != 0;
        let list = (word & 255) | ((word >> 8) & 1) << if load { 15 } else { 14 };
        if list == 0 { return None; }
        return Some((Instruction::Multiple { load, rn: 13, list, increment: load, before: !load, writeback: true }, 14));
    }
    if word & 0xff00 == 0xba00 {
        return match (word >> 6) & 3 { 2 => None, kind => Some((Instruction::Reverse { rd, rm: rn, kind: kind.min(2) }, 14)) };
    }
    if word & 0xf000 == 0xc000 {
        let (rn, list, load) = ((word >> 8) & 7, word & 255, word & 0x800 != 0);
        // a store of its own base writes a value that depends on its place in the list
        if list == 0 || !load && list & (1 << rn) != 0 { return None; }
        return Some((Instruction::Multiple { load, rn, list, increment: true, before: false, writeback: !load || list & (1 << rn) == 0 }, 14));
    }
    None
}

/// ThumbExpandImm_C: the value and the carry it sets, none for the forms that keep it. none for the unpredictable zero forms
fn thumb_immediate(imm12: u32) -> Option<(u32, Option<bool>)> {
    if imm12 >> 10 == 0 {
        let (imm8, form) = (imm12 & 255, (imm12 >> 8) & 3);
        if form != 0 && imm8 == 0 { return None; }
        return Some((match form { 0 => imm8, 1 => imm8 << 16 | imm8, 2 => imm8 << 24 | imm8 << 8, _ => imm8 * 0x0101_0101 }, None));
    }
    let value = (0x80 | (imm12 & 0x7f)).rotate_right(imm12 >> 7);
    Some((value, Some(value >> 31 != 0)))
}

/// the thumb-2 data processing opcode as an alu op, with rd 15 and flags turning and, eor, add and sub into tst, teq, cmn
/// and cmp, and rn 15 turning orr and orn into mov and mvn
fn thumb_alu(op: u32, flags: bool, rd: u32, rn: u32) -> Option<u32> {
    let test = rd == 15 && flags;
    let alu = match op {
        0 => if test { 8 } else { 0 }, 1 => 14, 2 => if rn == 15 { 13 } else { 12 }, 3 => if rn == 15 { 15 } else { ORN },
        4 => if test { 9 } else { 1 }, 8 => if test { 11 } else { 4 }, 10 => 5, 11 => 6, 13 => if test { 10 } else { 2 }, 14 => 3,
        _ => return None,
    };
    if rd == 15 && !(8..=11).contains(&alu) || rn == 15 && !matches!(alu, 13 | 15) { return None; }
    Some(alu)
}

pub fn decode_thumb32(first: u16, second: u16, pc: u32) -> Option<(Instruction, u32)> {
    let (hw1, hw2) = (first as u32, second as u32);
    let operand_pc = pc.wrapping_add(4);
    if hw1 & 0xef00 == 0xef00 {
        return decode_vector(0xf200_0000 | ((hw1 >> 12) & 1) << 24 | (hw1 & 0xff) << 16 | hw2).map(|i| (i, 14));
    }
    if hw1 & 0xff10 == 0xf900 {
        return decode_vector(0xf400_0000 | (hw1 & 0xff) << 16 | hw2).map(|i| (i, 14));
    }
    if hw1 & 0xfe00 == 0xec00 || hw1 & 0xef00 == 0xee00 {
        // vfp transfers and coprocessor moves have the arm encoding with condition 14
        return match decode_arm(0xe000_0000 | (hw1 as u32 & 0x0fff) << 16 | hw2, pc)? {
            (i @ (Instruction::Coprocessor { .. } | Instruction::VectorTransfer { .. } | Instruction::VectorDuplicate { .. } |
                  Instruction::VectorMoveTwo { .. } | Instruction::VfpExtra { .. }), _) => Some((i, 14)),
            _ => None,
        };
    }
    let rn = hw1 & 15;
    // ldrex, strex, tbb, tbh and the byte, halfword and doubleword exclusives
    if hw1 & 0xfff0 == 0xe840 {
        let (rt, rd) = (hw2 >> 12, (hw2 >> 8) & 15);
        if rn == 15 || bad(rt) || bad(rd) || rd == rn || rd == rt { return None; }
        return Some((Instruction::Exclusive { load: false, size: 4, rn, rt, rt2: 0, rd, offset: (hw2 & 255) << 2 }, 14));
    }
    if hw1 & 0xfff0 == 0xe850 && hw2 & 0x0f00 == 0x0f00 {
        let rt = hw2 >> 12;
        if rn == 15 || bad(rt) { return None; }
        return Some((Instruction::Exclusive { load: true, size: 4, rn, rt, rt2: 0, rd: 0, offset: (hw2 & 255) << 2 }, 14));
    }
    if hw1 & 0xfff0 == 0xe8d0 && hw2 & 0xffe0 == 0xf000 {
        let rm = hw2 & 15;
        if rn == 13 || bad(rm) { return None; }
        return Some((Instruction::TableBranch { rn, rm, half: hw2 & 0x10 != 0 }, 14));
    }
    if hw1 & 0xffe0 == 0xe8c0 && matches!(hw2 & 0xf0, 0x40 | 0x50 | 0x70) {
        let (load, size) = (hw1 & 0x10 != 0, [1, 2, 0, 8][((hw2 >> 4) & 3) as usize]);
        let (rt, rt2, rd) = (hw2 >> 12, (hw2 >> 8) & 15, hw2 & 15);
        if rn == 15 || bad(rt) || size == 8 && (bad(rt2) || load && rt == rt2) || size != 8 && rt2 != 15 { return None; }
        if load {
            if rd != 15 { return None; }
            return Some((Instruction::Exclusive { load, size, rn, rt, rt2, rd: 0, offset: 0 }, 14));
        }
        if bad(rd) || rd == rn || rd == rt || size == 8 && rd == rt2 { return None; }
        return Some((Instruction::Exclusive { load, size, rn, rt, rt2, rd, offset: 0 }, 14));
    }
    if hw1 == 0xf3bf && hw2 == 0x8f2f { return Some((Instruction::ClearExclusive, 14)); }
    if hw1 & 0xf800 == 0xf000 && hw2 & 0x8000 != 0 {
        let (s, j1, j2) = ((hw1 >> 10) & 1, (hw2 >> 13) & 1, (hw2 >> 11) & 1);
        let wide = (s << 24 | (!(j1 ^ s) & 1) << 23 | (!(j2 ^ s) & 1) << 22 | (hw1 & 0x3ff) << 12 | (hw2 & 0x7ff) << 1) << 7;
        let offset = (wide as i32 >> 7) as u32;
        return match hw2 & 0x5000 {
            0x5000 => Some((Instruction::Branch { target: operand_pc.wrapping_add(offset), link: true, arm: false }, 14)),
            0x1000 => Some((Instruction::Branch { target: operand_pc.wrapping_add(offset), link: false, arm: false }, 14)),
            0x4000 if hw2 & 1 == 0 => Some((Instruction::Branch { target: (operand_pc & !3).wrapping_add(offset), link: true, arm: true }, 14)),
            0x4000 => None,
            _ => {
                let condition = (hw1 >> 6) & 15;
                if condition >= 14 {
                    // dsb, dmb and isb order nothing an interpreter of one cpu could see, nop.w is a nop
                    return if hw1 == 0xf3bf && matches!(hw2 & 0xfff0, 0x8f40 | 0x8f50 | 0x8f60) || hw1 == 0xf3af && hw2 == 0x8000 {
                        Some((Instruction::Nop, 14))
                    } else { None };
                }
                let offset = ((s << 20 | j2 << 19 | j1 << 18 | (hw1 & 0x3f) << 12 | (hw2 & 0x7ff) << 1) << 11) as i32 >> 11;
                Some((Instruction::Branch { target: operand_pc.wrapping_add(offset as u32), link: false, arm: false }, condition))
            }
        };
    }
    let rd = (hw2 >> 8) & 15;
    let imm12 = ((hw1 >> 10) & 1) << 11 | ((hw2 >> 12) & 7) << 8 | (hw2 & 255);
    if hw1 & 0xfa00 == 0xf000 && hw2 & 0x8000 == 0 {
        let flags = hw1 & 0x10 != 0;
        let alu = thumb_alu((hw1 >> 5) & 15, flags, rd, rn)?;
        let (value, carry) = thumb_immediate(imm12)?;
        return Some((Instruction::Alu { op: alu, flags: flags || (8..=11).contains(&alu), rd, rn, operand: Operand::Immediate(value, carry) }, 14));
    }
    if hw1 & 0xfa00 == 0xf200 && hw2 & 0x8000 == 0 {
        if rd == 15 { return None; }
        return match (hw1 >> 4) & 31 {
            0 if rn == 15 => Some((Instruction::Wide { rd, value: (operand_pc & !3).wrapping_add(imm12), top: false }, 14)),
            10 if rn == 15 => Some((Instruction::Wide { rd, value: (operand_pc & !3).wrapping_sub(imm12), top: false }, 14)),
            0 => Some((Instruction::Alu { op: 4, flags: false, rd, rn, operand: Operand::Immediate(imm12, None) }, 14)),
            10 => Some((Instruction::Alu { op: 2, flags: false, rd, rn, operand: Operand::Immediate(imm12, None) }, 14)),
            op @ (4 | 12) => Some((Instruction::Wide { rd, value: (hw1 & 15) << 12 | imm12, top: op == 12 }, 14)),
            22 => {
                let (lsb, msb) = (((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3, hw2 & 31);
                if hw1 & 0x400 != 0 || hw2 & 0x20 != 0 || msb < lsb || bad(rd) || rn == 13 { return None; }
                Some((Instruction::BitInsert { rd, rn, lsb, width: msb - lsb + 1 }, 14))
            }
            op @ (20 | 28) => {
                let (lsb, width) = (((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3, (hw2 & 31) + 1);
                if hw1 & 0x400 != 0 || hw2 & 0x20 != 0 || rn == 15 || lsb + width > 32 { return None; }
                Some((Instruction::BitField { rd, rn, lsb, width, signed: op == 20 }, 14))
            }
            _ => None,
        };
    }
    // pkhbt and pkhtb: eac n, 0 imm3 d imm2 t 0 m
    if hw1 & 0xfff0 == 0xeac0 && hw2 & 0x8010 == 0 {
        if bad((hw2 >> 8) & 15) || bad(hw1 & 15) || bad(hw2 & 15) { return None; }
        return Some((Instruction::Pack { rd: (hw2 >> 8) & 15, rn: hw1 & 15, rm: hw2 & 15, shift: (hw2 >> 10) & 0x1c | (hw2 >> 6) & 3, top: hw2 & 0x20 != 0 }, 14));
    }
    if hw1 & 0xfe00 == 0xea00 {
        let flags = hw1 & 0x10 != 0;
        let rm = hw2 & 15;
        if hw2 & 0x8000 != 0 || rm == 15 { return None; }
        let alu = thumb_alu((hw1 >> 5) & 15, flags, rd, rn)?;
        let (kind, amount) = ((hw2 >> 4) & 3, ((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3);
        return Some((Instruction::Alu { op: alu, flags: flags || (8..=11).contains(&alu), rd, rn, operand: Operand::Register(rm, kind, amount) }, 14));
    }
    if hw1 & 0xfe00 == 0xf800 {
        let (signed, size, load, rt) = (hw1 & 0x100 != 0, (hw1 >> 5) & 3, hw1 & 0x10 != 0, hw2 >> 12);
        // rt 15 is a word load into pc, a branch that interworks, or a preload hint
        if load && rt == 15 && size != 2 && size != 3 { return Some((Instruction::Nop, 14)); }
        if size == 3 || signed && (!load || size == 2) || rt == 15 && (!load || size != 2) { return None; }
        let width = 1 << size;
        let single = |offset, add, pre, writeback| Some((Instruction::Memory { load, width, signed, rn, rt, rt2: 0, offset, add, pre, writeback }, 14));
        if rn == 15 {
            return if load { single(Operand::Immediate(hw2 & 0xfff, None), hw1 & 0x80 != 0, true, false) } else { None };
        }
        if hw1 & 0x80 != 0 { return single(Operand::Immediate(hw2 & 0xfff, None), true, true, false); }
        if hw2 & 0x800 != 0 {
            let (pre, add, writeback) = (hw2 & 0x400 != 0, hw2 & 0x200 != 0, hw2 & 0x100 != 0);
            // ldrt and strt, and the undefined form without index or writeback
            if pre && add && !writeback || !pre && !writeback || writeback && rn == rt { return None; }
            return single(Operand::Immediate(hw2 & 255, None), add, pre, writeback);
        }
        let rm = hw2 & 15;
        if hw2 & 0xfc0 != 0 || rm == 13 || rm == 15 { return None; }
        return single(Operand::Register(rm, 0, (hw2 >> 4) & 3), true, true, false);
    }
    if hw1 & 0xfe40 == 0xe800 {
        let (load, writeback, kind) = (hw1 & 0x10 != 0, hw1 & 0x20 != 0, (hw1 >> 7) & 3);
        let list = hw2;
        if kind == 0 || kind == 3 || rn == 15 || list & 0x2000 != 0 || list.count_ones() < 2 { return None; }
        if load && list & 0xc000 == 0xc000 || !load && list & 0x8000 != 0 || writeback && list & (1 << rn) != 0 { return None; }
        return Some((Instruction::Multiple { load, rn, list, increment: kind == 1, before: kind == 2, writeback }, 14));
    }
    if hw1 & 0xfe40 == 0xe840 && hw1 & 0x120 != 0 {
        let (pre, add, writeback, load) = (hw1 & 0x100 != 0, hw1 & 0x80 != 0, hw1 & 0x20 != 0, hw1 & 0x10 != 0);
        let (rt, rt2) = (hw2 >> 12, (hw2 >> 8) & 15);
        if rn == 15 && (writeback || !load) || writeback && (rn == rt || rn == rt2) { return None; }
        if bad(rt) || bad(rt2) || load && rt == rt2 { return None; }
        return Some((Instruction::Memory { load, width: 8, signed: false, rn, rt, rt2, offset: Operand::Immediate((hw2 & 255) << 2, None), add, pre, writeback }, 14));
    }
    let rm = hw2 & 15;
    if hw1 & 0xff80 == 0xfa00 && hw2 & 0xf0f0 == 0xf000 {
        if bad(rd) || bad(rn) || bad(rm) { return None; }
        return Some((Instruction::Shift { kind: (hw1 >> 5) & 3, flags: hw1 & 0x10 != 0, rd, rn, rs: rm }, 14));
    }
    // sxtb16 and uxtb16 (op 2 and 3) share the encoding and are decoded as Extend16 below
    if hw1 & 0xff8f == 0xfa0f && hw2 & 0xf0c0 == 0xf080 && matches!((hw1 >> 4) & 7, 0 | 1 | 4 | 5) {
        let op = (hw1 >> 4) & 7;
        if bad(rd) || bad(rm) { return None; }
        return Some((Instruction::Extend { rd, rm, signed: op & 1 == 0, half: op < 4, rotate: (hw2 >> 4) & 3 }, 14));
    }
    // rev, rev16, rbit and revsh at fa9x, clz at fabx: rm is written twice
    if (hw1 & 0xfff0 == 0xfa90 || hw1 & 0xfff0 == 0xfab0) && hw2 & 0xf0c0 == 0xf080 && rm == rn {
        let kind = match (hw1 & 0x20 != 0, (hw2 >> 4) & 3) { (false, 0) => 0, (false, 1) => 1, (false, 2) => 3, (false, _) => 2, (true, 0) => 4, _ => return None };
        if bad(rd) || bad(rm) { return None; }
        return Some((Instruction::Reverse { rd, rm, kind }, 14));
    }
    // smmul, smmla (fb5x, ra 15 for smmul) and smmls (fb6x), bit 4 of hw2 rounds
    if (hw1 & 0xfff0 == 0xfb50 || hw1 & 0xfff0 == 0xfb60) && hw2 & 0x00e0 == 0 {
        let ra = hw2 >> 12;
        let subtract = hw1 & 0xfff0 == 0xfb60;
        if bad(rd) || bad(rn) || bad(rm) || ra == 13 || subtract && ra == 15 { return None; }
        return Some((Instruction::MultiplyHigh { rd, rn, rm, ra, subtract, round: hw2 & 0x10 != 0 }, 14));
    }
    if hw1 & 0xfff0 == 0xfb00 && hw2 & 0xf0f0 == 0xf000 {
        if bad(rd) || bad(rn) || bad(rm) { return None; }
        return Some((Instruction::Multiply { rd, rn, rm, flags: false }, 14));
    }
    if hw1 & 0xfff0 == 0xfb00 && hw2 & 0x00e0 == 0 {
        let ra = hw2 >> 12;
        if bad(rd) || bad(rn) || bad(rm) || bad(ra) { return None; }
        return Some((Instruction::MultiplyAccumulate { rd, rn, rm, ra, subtract: hw2 & 0x10 != 0, flags: false }, 14));
    }
    if matches!(hw1 & 0xfff0, 0xfb80 | 0xfba0 | 0xfbc0 | 0xfbe0) && hw2 & 0x00f0 == 0 {
        let (lo, hi) = (hw2 >> 12, (hw2 >> 8) & 15);
        if bad(lo) || bad(hi) || bad(rn) || bad(rm) || lo == hi { return None; }
        return Some((Instruction::MultiplyLong { lo, hi, rn, rm, signed: hw1 & 0x20 == 0, accumulate: hw1 & 0x40 != 0, flags: false }, 14));
    }
    if hw1 & 0xffe0 == 0xfa20 && hw2 & 0xf0c0 == 0xf080 {
        if bad(rd) || bad(rm) || rn == 13 { return None; }
        return Some((Instruction::Extend16 { rd, rn, rm, signed: hw1 & 0x10 == 0, rotate: (hw2 >> 4) & 3 }, 14));
    }
    if hw1 & 0xff80 == 0xfa00 && rn != 15 && hw2 & 0xf0c0 == 0xf080 {
        let op = (hw1 >> 4) & 7;
        if bad(rd) || rn == 13 || bad(rm) || !matches!(op, 0 | 1 | 4 | 5) { return None; }
        return Some((Instruction::ExtendAdd { rd, rn, rm, signed: op & 1 == 0, half: op < 4, rotate: (hw2 >> 4) & 3 }, 14));
    }
    None
}

/// a 16-bit instruction inside an it block: everything but the compares leaves the flags alone
pub fn inside_it(instruction: Instruction) -> Instruction {
    match instruction {
        Instruction::Alu { op, rd, rn, operand, .. } if !(8..=11).contains(&op) => Instruction::Alu { op, flags: false, rd, rn, operand },
        Instruction::Shift { kind, rd, rn, rs, .. } => Instruction::Shift { kind, flags: false, rd, rn, rs },
        Instruction::Multiply { rd, rn, rm, .. } => Instruction::Multiply { rd, rn, rm, flags: false },
        other => other,
    }
}

pub fn condition(condition: u32, flags: u32) -> bool {
    let n = flags >> 31 != 0;
    let z = flags & (1 << 30) != 0;
    let c = flags & (1 << 29) != 0;
    let v = flags & (1 << 28) != 0;
    match condition { 0 => z, 1 => !z, 2 => c, 3 => !c, 4 => n, 5 => !n, 6 => v, 7 => !v,
        8 => c && !z, 9 => !c || z, 10 => n == v, 11 => n != v, 12 => !z && n == v, 13 => z || n != v,
        14 => true, _ => false }
}

pub fn shifted(value: u32, kind: u32, amount: u32, carry: bool) -> (u32, bool) {
    match kind {
        0 if amount == 0 => (value, carry),
        0 => (value << amount, value & (1 << (32 - amount)) != 0),
        1 if amount == 0 => (0, value >> 31 != 0),
        1 => (value >> amount, value & (1 << (amount - 1)) != 0),
        2 if amount == 0 => (((value as i32) >> 31) as u32, value >> 31 != 0),
        2 => (((value as i32) >> amount) as u32, value & (1 << (amount - 1)) != 0),
        3 if amount == 0 => (((carry as u32) << 31) | (value >> 1), value & 1 != 0),
        _ => (value.rotate_right(amount), value & (1 << (amount - 1)) != 0),
    }
}

/// a shift by the low byte of a register: the carry stays for an amount of 0, every bit goes out from 32 on
pub fn shifted_by(value: u32, kind: u32, amount: u32, carry: bool) -> (u32, bool) {
    if amount == 0 { return (value, carry); }
    match kind {
        0 if amount < 32 => (value << amount, value & (1 << (32 - amount)) != 0),
        0 => (0, amount == 32 && value & 1 != 0),
        1 if amount < 32 => (value >> amount, value & (1 << (amount - 1)) != 0),
        1 => (0, amount == 32 && value >> 31 != 0),
        2 if amount < 32 => (((value as i32) >> amount) as u32, value & (1 << (amount - 1)) != 0),
        2 => (((value as i32) >> 31) as u32, value >> 31 != 0),
        _ if amount & 31 == 0 => (value, value >> 31 != 0),
        _ => (value.rotate_right(amount & 31), value & (1 << ((amount & 31) - 1)) != 0),
    }
}

pub fn alu(op: u32, a: u32, b: u32, old_flags: u32, shifter_carry: bool) -> (u32, u32) {
    let carry = old_flags & (1 << 29) != 0;
    let arithmetic = matches!(op, 2..=7 | 10 | 11);
    let (lhs, rhs, input) = match op { 2 | 10 => (a, !b, true), 3 => (b, !a, true),
        4 | 11 => (a, b, false), 5 => (a, b, carry), 6 => (a, !b, carry), 7 => (b, !a, carry), _ => (0, 0, false) };
    let sum = lhs as u64 + rhs as u64 + input as u64;
    let value = if arithmetic { sum as u32 } else { match op { 0 | 8 => a & b, 1 | 9 => a ^ b,
        12 => a | b, 13 => b, 14 => a & !b, ORN => a | !b, _ => !b } };
    let mut flags = (value & 0x8000_0000) | if value == 0 { 1 << 30 } else { 0 };
    if arithmetic {
        let signed = lhs as i32 as i64 + rhs as i32 as i64 + input as i64;
        flags |= ((sum >> 32) as u32) << 29;
        if signed != value as i32 as i64 { flags |= 1 << 28; }
    } else { flags |= ((shifter_carry as u32) << 29) | (old_flags & (1 << 28)); }
    (value, flags)
}
