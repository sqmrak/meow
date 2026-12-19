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
    MultiplyAdd { rd: u32, rn: u32, rm: u32, ra: u32, flags: bool },
    /// mls: ra - rn * rm
    MultiplySubtract { rd: u32, rn: u32, rm: u32, ra: u32 },
    /// smmul: high 32 bits of the signed product
    MultiplyHighSigned { rd: u32, rn: u32, rm: u32 },
    /// pkhbt (top false: low half of rn, high half of rm << shift) or
    /// pkhtb (top true: high half of rn, low half of rm asr shift; 0 means 32)
    PackHalfword { top: bool, rd: u32, rn: u32, rm: u32, amount: u32 },
    MultiplyLong { lo: u32, hi: u32, rn: u32, rm: u32, signed: bool, accumulate: bool, flags: bool },
    AluRegisterShift { op: u32, flags: bool, rd: u32, rn: u32, rm: u32, kind: u32, rs: u32 },
    Uqsub8 { rd: u32, rn: u32, rm: u32 },
    /// bfi or, with rn == 15, bfc
    Insert { rd: u32, rn: u32, lsb: u32, mask: u32 },
    /// Thumb-2 names both data registers explicitly and permits a word offset.
    Exclusive { load: bool, width: u32, rn: u32, rt: u32, rt2: u32, rd: u32, offset: u32 },
    ClearExclusive,
    TableBranch { rn: u32, rm: u32, half: bool },
    /// Interpreter only: ARM encoding, including the remapped Thumb-2 forms.
    Vector { word: u32 },
    /// Extend the rotated byte or halfword, optionally adding rn (15 means no add).
    /// byte16 extends bytes 0 and 2 separately into the two halfwords and
    /// adds rn's halfwords independently (SXTB16/UXTB16/SXTAB16/UXTAB16).
    Extend { rd: u32, rn: u32, rm: u32, signed: bool, half: bool, byte16: bool, rotate: u32 },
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
}

pub fn decode_arm(word: u32, pc: u32) -> Option<(Instruction, u32)> {
    let condition = word >> 28;
    let body = word & 0x0fff_ffff;
    if condition == 15 {
        // BLX (immediate): bits27-25=101, H at bit24, switches to Thumb.
        // The target is marked with bit 0 so Branch handlers can tell it
        // from ordinary aligned branches.
        if word & 0xfe00_0000 == 0xfa00_0000 {
            let h = (word >> 24) & 1;
            let imm24 = word & 0x00ff_ffff;
            let offset = (((imm24 << 2) | (h << 1)) as i32) << 6 >> 6;
            let target = ((pc.wrapping_add(8) & !3).wrapping_add(offset as u32)) | 1;
            return Some((Instruction::Branch { target, link: true, arm: false }, 14));
        }
        // As for Thumb-2, a single interpreter CPU observes memory operations in order.
        if word == 0xf57f_f01f { return Some((Instruction::ClearExclusive, 14)); }
        if matches!(word & 0xffff_fff0, 0xf57f_f040 | 0xf57f_f050 | 0xf57f_f060) ||
            word & 0xff30_f000 == 0xf510_f000 { // PLD (immediate)
            return Some((Instruction::Nop, 14));
        }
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
        return None;
    }
    let rd = (word >> 12) & 15;
    let rn = (word >> 16) & 15;
    if body & 0x0fff_fff0 == 0x01a0_f000 { // MOV pc, Rm interworks like BX on ARMv7
        return Some((Instruction::Exchange { rm: word & 15, link: false }, condition));
    }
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
    // SXTB, SXTH, UXTB, UXTH and their accumulating forms.
    if word & 0x0f80_03f0 == 0x0680_0070 && matches!((word >> 20) & 7, 2 | 3 | 6 | 7) && rd != 15 && word & 15 != 15 {
        let op = (word >> 20) & 7;
        return Some((Instruction::Extend { rd, rn, rm: word & 15, signed: op < 4, half: op & 1 != 0, byte16: false, rotate: (word >> 10) & 3 }, condition));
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
    if body & 0x0f00_0010 == 0x0e00_0010 {
        return Some((Instruction::Coprocessor { load: word & (1 << 20) != 0, cp: (word >> 8) & 15,
            opc1: (word >> 21) & 7, crn: rn, crm: word & 15, opc2: (word >> 5) & 7, rt: rd }, condition));
    }
    let (rm, rs) = (word & 15, word >> 8 & 15);
    // ARM media BFI/BFC and UBFX. Bit 4 is 1 for media and 0 for the
    // register-offset load/store space that shares bits 27:21.
    if body & 0x0fe0_0000 == 0x07c0_0000 && word & 0x10 != 0 {
        let msb = (word >> 16) & 31;
        let lsb = (word >> 7) & 31;
        let source = word & 15;
        let target = (word >> 12) & 15;
        if msb < lsb { return None; }
        let mask = (u32::MAX << lsb) & (u32::MAX >> (31 - msb));
        return Some((Instruction::Insert { rd: target, rn: source, lsb, mask }, condition));
    }
    if body & 0x0fe0_0000 == 0x07e0_0000 && (word >> 4) & 7 == 5 {
        let width_minus_one = (word >> 16) & 31;
        let lsb = (word >> 7) & 31;
        let source = word & 15;
        if lsb + width_minus_one >= 32 { return None; }
        return Some((Instruction::BitField { rd, rn: source, lsb, width: width_minus_one + 1, signed: false }, condition));
    }
    if body & 0x0f00_00f0 == 0x0100_0090 {
        // Exclude SWP and the reserved register combinations.
        let load = word & (1 << 20) != 0;
        if word & (1 << 23) == 0 || rn == 15 || rd == 15 || rs != 15 || load != (rm == 15) { return None; }
        let rt = if load { rd } else { rm };
        let width = [4, 8, 1, 2][(word >> 21 & 3) as usize];
        if width == 8 && (rt & 1 != 0 || rt >= 14) || !load && (rd == rn || rd == rt || width == 8 && rd == rt + 1) { return None; }
        return Some((Instruction::Exclusive { load, width, rn, rt, rt2: rt + 1, rd, offset: 0 }, condition));
    }
    if rm != 15 && rd != 15 {
        match body & 0x0fff_0ff0 {
            0x016f_0f10 => return Some((Instruction::Reverse { rd, rm, kind: 4 }, condition)), // CLZ
            0x06bf_0f30 => return Some((Instruction::Reverse { rd, rm, kind: 0 }, condition)), // REV
            _ => {}
        }
        if body & 0x0ff0_0ff0 == 0x0660_0ff0 && rn != 15 {
            return Some((Instruction::Uqsub8 { rd, rn, rm }, condition));
        }
    }
    // Register shifts (MOV with Rs) and MUL share their execution with Thumb.
    if rm != 15 && rs != 15 {
        if body & 0x0fef_0090 == 0x01a0_0010 && rd != 15 {
            return Some((Instruction::Shift { kind: word >> 5 & 3, flags: word & (1 << 20) != 0, rd, rn: rm, rs }, condition));
        }
        if body & 0x0fe0_f0f0 == 0x0000_0090 && rn != 15 {
            return Some((Instruction::Multiply { rd: rn, rn: rm, rm: rs, flags: word & (1 << 20) != 0 }, condition));
        }
        if body & 0x0fe0_00f0 == 0x0020_0090 && rn != 15 && rd != 15 {
            return Some((Instruction::MultiplyAdd { rd: rn, rn: rm, rm: rs, ra: rd, flags: word & (1 << 20) != 0 }, condition));
        }
        if body & 0x0f80_00f0 == 0x0080_0090 && rn != 15 && rd != 15 && rn != rd {
            return Some((Instruction::MultiplyLong { lo: rd, hi: rn, rn: rm, rm: rs, signed: word & (1 << 22) != 0,
                accumulate: word & (1 << 21) != 0, flags: word & (1 << 20) != 0 }, condition));
        }
        if body & 0x0ff0_00f0 == 0x0060_0090 {
            return Some((Instruction::MultiplySubtract { rd: rn, rn: rm, rm: rs, ra: rd }, condition));
        }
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
    // rd == 15 without S is ALUWritePC (an interworking branch), handled below.
    let operand = if word & (1 << 25) != 0 {
        let rotate = ((word >> 8) & 15) * 2;
        let value = (word & 255).rotate_right(rotate);
        Operand::Immediate(value, if rotate != 0 { Some(value >> 31 != 0) } else { None })
    } else {
        if word & 0x10 != 0 {
            if word & 0x80 != 0 || rn == 15 || rd == 15 || rm == 15 || rs == 15 { return None; }
            return Some((Instruction::AluRegisterShift { op, flags, rd, rn, rm, kind: word >> 5 & 3, rs }, condition));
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
    if word == 0x4778 {
        // BX pc in a Thumb-to-ARM veneer reads the architectural PC.
        return Some((Instruction::Branch { target: operand_pc, link: false, arm: true }, 14));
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
        return Some((Instruction::Extend { rd, rn: 15, rm: rn, signed: op < 2, half: op & 1 == 0, byte16: false, rotate: 0 }, 14));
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
    if hw1 & 0xef00 == 0xee00 {
        return match decode_arm(hw1 << 16 | hw2, pc)? { (i @ Instruction::Coprocessor { .. }, _) => Some((i, 14)), _ => None };
    }
    let rn = hw1 & 15;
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
            22 if hw1 & 0x400 == 0 && hw2 & 0x20 == 0 => {
                let (lsb, msb) = (((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3, hw2 & 31);
                if msb < lsb || rd == 13 || rn == 13 { return None; }
                let mask = (u32::MAX << lsb) & (u32::MAX >> (31 - msb));
                Some((Instruction::Insert { rd, rn, lsb, mask }, 14))
            }
            op @ (20 | 28) => {
                let (lsb, width) = (((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3, (hw2 & 31) + 1);
                if hw1 & 0x400 != 0 || hw2 & 0x20 != 0 || rn == 15 || lsb + width > 32 { return None; }
                Some((Instruction::BitField { rd, rn, lsb, width, signed: op == 20 }, 14))
            }
            _ => None,
        };
    }
    if hw1 & 0xfe00 == 0xea00 {
        let flags = hw1 & 0x10 != 0;
        let rm = hw2 & 15;
        if hw2 & 0x8000 != 0 || rm == 15 { return None; }
        let (kind, amount) = ((hw2 >> 4) & 3, ((hw2 >> 12) & 7) << 2 | (hw2 >> 6) & 3);
        if (hw1 >> 5) & 15 == 6 && hw2 & 0x10 == 0 {
            return Some((Instruction::PackHalfword { top: hw2 & 0x20 != 0, rd, rn, rm, amount }, 14));
        }
        let alu = thumb_alu((hw1 >> 5) & 15, flags, rd, rn)?;
        return Some((Instruction::Alu { op: alu, flags: flags || (8..=11).contains(&alu), rd, rn, operand: Operand::Register(rm, kind, amount) }, 14));
    }
    if hw1 & 0xfe00 == 0xf800 {
        let (signed, size, load, rt) = (hw1 & 0x100 != 0, (hw1 >> 5) & 3, hw1 & 0x10 != 0, hw2 >> 12);
        // As in ThumbDecoder, byte and halfword loads to PC are PLD/PLI
        // or reserved hints. They don't touch memory or fault on a bad address.
        if load && rt == 15 && size < 2 { return Some((Instruction::Nop, 14)); }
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
    // P=W=0 encodes exclusives or a table branch, not a doubleword transfer.
    if hw1 & 0xfff0 == 0xe8d0 && hw2 & 0xffe0 == 0xf000 {
        let rm = hw2 & 15;
        if rm == 13 || rm == 15 || rn == 13 { return None; }
        return Some((Instruction::TableBranch { rn, rm, half: hw2 & 16 != 0 }, 14));
    }
    if hw1 & 0xff60 == 0xe840 {
        let load = hw1 & 16 != 0;
        let rt = hw2 >> 12;
        let field = hw2 >> 8 & 15;
        let (width, rt2, rd, offset) = if hw1 & 128 == 0 {
            (4, 0, field, (hw2 & 255) * 4)
        } else {
            let width = match hw2 >> 4 & 15 {
                4 if field == 15 => 1, 5 if field == 15 => 2, 7 => 8, _ => return None,
            };
            (width, field, hw2 & 15, 0)
        };
        if rn == 15 || matches!(rt, 13 | 15) || width == 8 && (matches!(rt2, 13 | 15) || rt2 == rt) ||
            load && rd != 15 || !load && (matches!(rd, 13 | 15) || rd == rn || rd == rt || width == 8 && rd == rt2) { return None; }
        return Some((Instruction::Exclusive { load, width, rn, rt, rt2, rd, offset }, 14));
    }
    if hw1 & 0xfe40 == 0xe840 && hw1 & 0x120 != 0 {
        let (pre, add, writeback, load) = (hw1 & 0x100 != 0, hw1 & 0x80 != 0, hw1 & 0x20 != 0, hw1 & 0x10 != 0);
        let (rt, rt2) = (hw2 >> 12, (hw2 >> 8) & 15);
        if rn == 15 && (writeback || !load) || writeback && (rn == rt || rn == rt2) { return None; }
        if rt >= 13 || rt2 >= 13 || load && rt == rt2 { return None; }
        return Some((Instruction::Memory { load, width: 8, signed: false, rn, rt, rt2, offset: Operand::Immediate((hw2 & 255) << 2, None), add, pre, writeback }, 14));
    }
    let rm = hw2 & 15;
    if hw1 & 0xff80 == 0xfa00 && hw2 & 0xf0f0 == 0xf000 {
        if [rd, rn, rm].iter().any(|&r| r == 13 || r == 15) { return None; }
        return Some((Instruction::Shift { kind: (hw1 >> 5) & 3, flags: hw1 & 0x10 != 0, rd, rn, rs: rm }, 14));
    }
    if hw1 & 0xff80 == 0xfa00 && hw2 & 0xf0c0 == 0xf080 {
        let op = (hw1 >> 4) & 7;
        if matches!(rd, 13 | 15) || matches!(rm, 13 | 15) || rn == 13 || !matches!(op, 0..=5) { return None; }
        return Some((Instruction::Extend { rd, rn, rm, signed: op & 1 == 0, half: op < 2,
            byte16: op == 2 || op == 3, rotate: (hw2 >> 4) & 3 }, 14));
    }
    // rev, rev16, rbit and revsh at fa9x, clz at fabx: rm is written twice
    if (hw1 & 0xfff0 == 0xfa90 || hw1 & 0xfff0 == 0xfab0) && hw2 & 0xf0c0 == 0xf080 && rm == rn {
        let kind = match (hw1 & 0x20 != 0, (hw2 >> 4) & 3) { (false, 0) => 0, (false, 1) => 1, (false, 2) => 3, (false, _) => 2, (true, 0) => 4, _ => return None };
        if rd >= 13 || rm >= 13 { return None; }
        return Some((Instruction::Reverse { rd, rm, kind }, 14));
    }
    if matches!(hw1 & 0xfff0, 0xfb00 | 0xfb80 | 0xfba0 | 0xfbc0 | 0xfbe0) && hw2 & 0xf0 == 0 {
        if [rd, rn, rm].iter().any(|&r| r == 13 || r == 15) { return None; }
        let ra = hw2 >> 12;
        if ra == 13 { return None; }
        if hw1 & 0x80 != 0 {
            if ra == 15 || ra == rd { return None; }
            return Some((Instruction::MultiplyLong { lo: ra, hi: rd, rn, rm,
                signed: hw1 & 32 == 0, accumulate: hw1 & 64 != 0, flags: false }, 14));
        }
        return Some((if ra == 15 { Instruction::Multiply { rd, rn, rm, flags: false } }
            else { Instruction::MultiplyAdd { rd, rn, rm, ra, flags: false } }, 14));
    }
    if hw1 & 0xfff0 == 0xfb00 && hw2 & 0xf0 == 0x10 {
        if [rd, rn, rm].iter().any(|&r| r == 13 || r == 15) || hw2 >> 12 == 13 { return None; }
        return Some((Instruction::MultiplySubtract { rd, rn, rm, ra: hw2 >> 12 }, 14));
    }
    if hw1 & 0xfff0 == 0xfb50 && hw2 & 0xf0f0 == 0xf000 {
        if [rd, rn, rm].iter().any(|&r| r == 13 || r == 15) { return None; }
        return Some((Instruction::MultiplyHighSigned { rd, rn, rm }, 14));
    }
    None
}

/// ITAdvance, as in ARMv7CPU.advanceThumbITState
pub fn advance_it(state: u32) -> u32 {
    if state & 7 == 0 { 0 } else { (state & 0xe0) | ((state << 1) & 0x1f) }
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
