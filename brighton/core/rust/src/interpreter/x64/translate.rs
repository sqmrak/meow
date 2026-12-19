//! Single-page ARM and Thumb blocks. Never speculate a TLB refill or a
//! device access: a failed guard resumes the batched interpreter at that PC.

use super::asm::*;
use super::{index, lookup, possible_stop, Runtime, CTX, FLAGS, KEY, LEFT, PAGE, REGS, TABLE};
use crate::cpu::{self, Instruction as I, Operand};

const MAX: usize = 24;

#[derive(Clone, Copy)]
struct Op {
    pc: u32,
    next: u32,
    condition: u32,
    instruction: I,
    slow: usize,
}

impl Op {
    fn branches(self) -> bool {
        match self.instruction {
            I::Branch { .. } | I::Exchange { .. } | I::CompareBranch { .. } | I::TableBranch { .. } |
            I::Memory { load: true, rt: 15, .. } => true,
            I::Multiple { load: true, list, .. } => list & 0x8000 != 0,
            I::Alu { rd: 15, op, .. } => !(8..=11).contains(&op),
            _ => false,
        }
    }

    fn can_deopt(self) -> bool {
        matches!(self.instruction, I::Memory { .. } | I::Multiple { .. } | I::Exclusive { .. } |
            I::TableBranch { .. } | I::Shift { .. } | I::AluRegisterShift { .. } | I::Vector { .. })
    }
}

fn decode(page: &[u8; 4096], pc: u32, thumb: bool, it: u32) -> Option<(Op, u32)> {
    let offset = (pc & 4095) as usize;
    let first = u16::from_le_bytes(page.get(offset..offset + 2)?.try_into().ok()?);
    let short = thumb && first >> 11 < 0x1d;
    let starts_it = short && first & 0xff00 == 0xbf00 && first & 15 != 0;
    let (mut instruction, mut condition) = if starts_it {
        if it != 0 { return None; }
        (I::Nop, 14)
    } else if short {
        cpu::decode_thumb(first, pc)?
    } else {
        let second = u16::from_le_bytes(page.get(offset + 2..offset + 4)?.try_into().ok()?);
        // Thumb-2 VFP/NEON encodings put the ARM high halfword first. The
        // interpreter maps Thumb NEON multiple transfers to the ARM form.
        let word = if thumb {
            let word = (first as u32) << 16 | second as u32;
            if first & 0xff10 == 0xf900 { 0xf400_0000 | word & 0x00ff_ffff } else { word }
        } else {
            first as u32 | (second as u32) << 16
        };
        let neon = (!thumb || first & 0xff10 == 0xf900) && word & 0xff90_0000 == 0xf400_0000;
        let vfp = word >> 28 != 15 && word & 0x0f20_0e00 == 0x0d00_0a00;
        if neon || vfp {
            vector(word)?;
            (I::Vector { word }, if thumb || word >> 28 == 15 { 14 } else { word >> 28 })
        } else if thumb {
            cpu::decode_thumb32(first, second, pc)?
        } else {
            cpu::decode_arm(word, pc)?
        }
    };
    if it & 15 != 0 && condition == 14 && !matches!(instruction, I::CompareBranch { .. }) {
        condition = it >> 4;
        if short && condition != 14 { instruction = cpu::inside_it(instruction); }
    }
    if condition > 14 { return None; }
    match instruction {
        I::Exchange { rm: 15, .. } if thumb => return None,
        I::Reverse { kind: 0 | 4, .. } => {}
        I::Coprocessor { load: true, cp: 15, opc1: 0, crn: 13, crm: 0, opc2: 2..=4, rt: 0..=14 } => {}
        // Cache maintenance is a no-op on the interpreter's coherent RAM.
        // In particular, keep the kernel's per-cache-line loop in one chain.
        // TLB operations (c8) and WFI still exit to the CPU.
        I::Coprocessor { load: false, cp: 15, opc1: 0, crn: 7, crm: 1 | 5 | 6 | 10 | 11 | 13 | 14,
                         rt: 0..=14, .. } => instruction = I::Nop,
        I::Reverse { .. } | I::Mrs { .. } | I::Msr { .. } | I::MrsSaved { .. } |
        I::MsrSaved { .. } | I::ChangeMode { .. } | I::ReturnAlu { .. } | I::ReturnMultiple { .. } |
        I::UserMultiple { .. } | I::Coprocessor { .. } | I::Unmask { .. } | I::Mask { .. } => return None,
        _ => {}
    }
    let next = pc.wrapping_add(if short { 2 } else { 4 });
    let after = if starts_it { first as u32 & 255 } else { cpu::advance_it(it) };
    let op = Op { pc, next, condition, instruction, slow: 0 };
    if after != 0 && op.branches() { return None; }
    Some((op, after))
}

pub(super) unsafe fn block(a: &mut Asm<'_>, rt: Runtime, key: u32, page: &[u8; 4096],
                           filter: *const u64) -> Option<(usize, usize)> {
    let (start, thumb) = (key & !1, key & 1 != 0);
    let mut ops = [Op { pc: 0, next: 0, condition: 14, instruction: I::Nop, slow: 0 }; MAX];
    let (mut pc, mut it, mut count) = (start, 0, 0);
    while count < MAX && (pc ^ start) < 4096 && !possible_stop(filter, pc) {
        let Some((mut op, after)) = decode(page, pc, thumb, it) else { break; };
        // Keep the fault exits out of the hot instruction stream. No guest
        // state changes until every guard for this instruction has passed.
        if op.can_deopt() {
            op.slow = a.pos();
            a.constant(KEY, pc | thumb as u32);
            if count != 0 { a.imm(SUB, LEFT, count as u32); }
            if it != 0 { a.store_imm(at(CTX, 0x60), it); }
            a.jump(rt.slow);
        }
        ops[count] = op;
        pc = op.next;
        it = after;
        count += 1;
        if op.branches() { break; }
    }
    if count == 0 { return None; }
    // A stale entry is reported by address, so many direct links into one
    // outdated block don't clear the slot of a newer translation of its PC.
    let stale = a.pos();
    let entry = stale + 12;
    a.store_imm(at(CTX, super::REASON as i32), entry as u32);
    a.jump(rt.exit);
    assert_eq!(a.pos(), entry);
    let rt = Runtime { entry, ..rt };
    a.imm(CMP, LEFT, count as u32);
    a.jcc(B, rt.slow);
    // Revalidate *all* source bytes on entry, including after remaps and
    // aliased writes. Stores into this page exit to Rust before the store.
    let mut offset = (start & 4095) as usize;
    let end = offset + pc.wrapping_sub(start) as usize;
    while offset < end {
        if end - offset >= 8 {
            a.cmp_chunk(at(PAGE, offset as i32), &page[offset..offset + 8]);
            a.back(NE, stale);
            offset += 8;
            continue;
        }
        let half = end - offset == 2;
        let expected = if half {
            u16::from_le_bytes(page[offset..offset + 2].try_into().ok()?) as u32
        } else {
            u32::from_le_bytes(page[offset..offset + 4].try_into().ok()?)
        };
        a.cmp_imm(at(PAGE, offset as i32), expected, half);
        a.back(NE, stale);
        offset += if half { 2 } else { 4 };
    }
    for (i, op) in ops[..count].iter().copied().enumerate() {
        let skip = if op.condition == 14 { None } else { Some(condition_failed(a, op.condition)) };
        emit(a, rt, op, thumb, i as u32 + 1)?;
        if let Some(skip) = skip { a.bind(skip); }
    }
    let last = ops[count - 1];
    if !last.branches() || last.condition != 14 || matches!(last.instruction, I::CompareBranch { .. }) {
        if it == 0 {
            direct(a, rt, start, pc | thumb as u32, count as u32);
        } else {
            a.constant(KEY, pc | thumb as u32);
            a.imm(SUB, LEFT, count as u32);
            a.store_imm(at(CTX, 0x60), it);
            a.jump(rt.slow);
        }
    }
    Some((entry, a.size()?))
}

fn direct(a: &mut Asm<'_>, rt: Runtime, pc: u32, key: u32, count: u32) {
    a.constant(KEY, key);
    a.imm(SUB, LEFT, count);
    if (pc ^ key) >= 4096 {
        a.jump(rt.dispatch);
    } else if key == rt.key {
        a.jump(rt.entry);
    } else {
        // Bind a slot that was already present at compile time. A block's
        // entry still validates its source bytes, so evicted or stale code
        // remains safe to enter. Reclaimed segments clear all slots first.
        let known = unsafe { *rt.slots.add(index(key)) };
        let target = known.code as usize;
        let offset = target.wrapping_sub(rt.rx as usize);
        if known.key == key && !known.code.is_null() && offset <= isize::MAX as usize &&
            offset / super::SEGMENT == rt.low / super::SEGMENT {
            a.jump(offset);
            return;
        }
        let slot = (index(key) * 16) as i32;
        a.alu_mem(CMP, KEY, at(TABLE, slot));
        a.jcc(NE, rt.exit);
        a.load64(DX, at(TABLE, slot + 8));
        a.test64(DX);
        a.jcc(E, rt.exit);
        a.jump_reg(DX);
    }
}

fn condition_failed(a: &mut Asm<'_>, cond: u32) -> usize {
    // Odd conditions are the inverse of the preceding even one.
    let fail = match cond >> 1 {
        0..=3 => {
            a.test(FLAGS, [0x4000, 0x100, 0x8000, 1][(cond >> 1) as usize]);
            E
        }
        4 => { // HI: C && !Z
            a.mov(AX, FLAGS);
            a.imm(AND, AX, 0x4100);
            a.imm(CMP, AX, 0x100);
            NE
        }
        _ => { // GE: N == V; GT additionally requires !Z
            a.mov(AX, FLAGS);
            a.shift(SHR, AX, 15);
            a.alu(XOR, AX, FLAGS);
            a.test(AX, if cond < 12 { 1 } else { 0x4001 });
            NE
        }
    };
    a.skip(fail ^ (cond as u8 & 1))
}

fn reg(r: u32) -> Mem { at(REGS, (r * 4) as i32) }
fn read(a: &mut Asm<'_>, dst: Reg, r: u32, pc: u32) {
    if r == 15 { a.constant(dst, pc); } else { a.load(dst, reg(r)); }
}

fn nz(a: &mut Asm<'_>, result: Reg) {
    a.alu(OR, result, result);
    a.byte(0x9f); // lahf
    a.imm(AND, AX, 0xc000);
    a.imm(AND, FLAGS, 0x101);
    a.alu(OR, FLAGS, AX);
}

fn save_carry(a: &mut Asm<'_>) {
    a.emit(&[0x0f, 0x92, 0xc0, 0x0f, 0xb6, 0xc0]); // setc al; movzx eax,al
    a.shift(SHL, AX, 8);
    a.imm(AND, FLAGS, !0x100);
    a.alu(OR, FLAGS, AX);
}

fn operand(a: &mut Asm<'_>, value: Operand, pc: u32, set_carry: bool) {
    match value {
        Operand::Immediate(n, carry) => {
            a.constant(DX, n);
            if let Some(bit) = carry.filter(|_| set_carry) {
                if bit { a.imm(OR, FLAGS, 0x100); } else { a.imm(AND, FLAGS, !0x100); }
            }
        }
        Operand::Register(rm, kind, amount) => {
            read(a, DX, rm, pc);
            match (kind, amount) {
                (0, 0) => return,
                (1 | 2, 0) => {
                    if set_carry { a.bit(DX, 31); save_carry(a); }
                    if kind == 1 { a.constant(DX, 0); } else { a.shift(SAR, DX, 31); }
                    return;
                }
                (3, 0) => {
                    a.bit(FLAGS, 8);
                    a.emit(&[0xd1, 0xda]); // rcr edx,1 (RRX)
                }
                _ => a.shift([SHL, SHR, SAR, ROR][kind as usize], DX, amount),
            }
            if set_carry { save_carry(a); }
        }
    }
}

// ARM uses the low byte of the count, x86 only five bits. For shifts that
// produce carry, leave the distinct 32 and >32 cases to cpu::shifted_by.
fn variable_shift(a: &mut Asm<'_>, rm: u32, rs: u32, kind: u32, flags: bool, slow: usize) {
    a.load(DX, reg(rm));
    a.mem(false, &[0x0f, 0xb6], CX, reg(rs));
    if flags {
        a.imm(CMP, CX, 31);
        a.jcc(A, slow);
        a.bit(FLAGS, 8); // count zero keeps C
    } else if kind != 3 { // ROR already has the required modulo-32 behavior
        a.imm(CMP, CX, 32);
        let short = a.skip(B);
        if kind == 2 { a.constant(CX, 31); } // ASR: fill with the sign bit
        else { a.alu(XOR, DX, DX); }
        a.bind(short);
    }
    a.emit(&[0xd3, 0xc2 | ([SHL, SHR, SAR, ROR][kind as usize] << 3)]);
    if flags { save_carry(a); }
}

fn arithmetic(op: u32) -> bool { matches!(op, 2..=7 | 10 | 11) }

// DX is the shifted operand. Leave the result in CX or DX.
fn alu(a: &mut Asm<'_>, op: u32, flags: bool, rn: u32, pc: u32) -> Reg {
    if !matches!(op, 13 | 15) { read(a, CX, rn, pc); }
    let (dst, src) = if matches!(op, 3 | 7 | 13 | 15) { (DX, CX) } else { (CX, DX) };
    let sub = matches!(op, 2 | 3 | 6 | 7 | 10);
    if matches!(op, 5..=7) {
        a.bit(FLAGS, 8);
        if sub { a.byte(0xf5); } // cmc: SBC subtracts !C
    }
    match op {
        0 | 8 => a.alu(AND, dst, src),
        1 | 9 => a.alu(XOR, dst, src),
        2 | 3 | 10 => a.alu(SUB, dst, src),
        4 | 11 => a.alu(ADD, dst, src),
        5 => a.alu(ADC, dst, src),
        6 | 7 => a.alu(SBB, dst, src),
        12 => a.alu(OR, dst, src),
        13 => {}
        _ => {
            a.emit(&[0xf7, 0xd2]); // not edx
            if op != 15 { a.alu(if op == 14 { AND } else { OR }, dst, src); }
        }
    }
    if flags {
        if arithmetic(op) {
            if sub { a.byte(0xf5); } // a borrow clears ARM C
            a.emit(&[0x9f, 0x0f, 0x90, 0xc0, 0x44, 0x0f, 0xb7, 0xe0]); // lahf; seto al; movzx r12d,ax
            a.imm(AND, FLAGS, 0xc101);
        } else { nz(a, dst); }
    }
    dst
}

// CX contains the virtual address. Check the entire transfer first, then
// R9 addresses the first byte and CX remains available for writeback.
fn locate(a: &mut Asm<'_>, load: bool, width: u32, slow: usize) {
    a.mov(R8, CX);
    a.imm(AND, R8, 4095);
    if width > 1 {
        a.imm(CMP, R8, 4096 - width);
        a.jcc(A, slow);
    }
    lookup(a, if load { 0 } else { 1 }, slow);
    if !load {
        a.cmp64(R9, PAGE);
        a.jcc(E, slow);
    }
    a.mem(true, &[0x8d], R9, indexed(R9, R8, 0, 0)); // lea
}

fn transfer(a: &mut Asm<'_>, load: bool, width: u32, signed: bool, rt: u32, offset: i32) {
    let address = at(R9, offset);
    if load {
        let dst = if rt == 15 { KEY } else { AX };
        match width {
            1 | 2 => a.mem(false, &[0x0f, 0xb6 | (signed as u8) << 3 | (width as u8 - 1)], dst, address),
            _ => a.load(dst, address),
        }
        if rt != 15 { a.store(reg(rt), dst); }
    } else {
        a.load(AX, reg(rt));
        if width == 2 { a.byte(0x66); }
        a.mem(false, &[if width == 1 { 0x88 } else { 0x89 }], AX, address);
    }
}

fn offset(a: &mut Asm<'_>, add: bool, amount: Operand) {
    let op = if add { ADD } else { SUB };
    match amount {
        Operand::Immediate(0, _) => {}
        Operand::Immediate(n, _) => a.imm(op, CX, n),
        Operand::Register(rm, 0, 0) => a.alu_mem(op, CX, reg(rm)),
        other => { operand(a, other, 0, false); a.alu(op, CX, DX); }
    }
}

// Guest register-bank byte offset, transfer width, signed base offset and
// writeback field. Covers VLDR/VSTR and consecutive NEON VLD1/VST1 only;
// other VFP and NEON forms stay with the interpreter.
fn vector(word: u32) -> Option<(i32, u32, i32, u32)> {
    if word >> 28 == 15 {
        let count = match word >> 8 & 15 { 7 => 1, 10 => 2, 6 => 3, 2 => 4, _ => return None };
        let d = (word >> 12 & 15) + 16 * (word >> 22 & 1);
        if d + count > 32 || word >> 16 & 15 == 15 { return None; }
        Some((64 + (d * 8) as i32, count * 8, 0, word & 15))
    } else {
        let double = word & 256 != 0;
        let v = word >> 12 & 15;
        let d = if double { 2 * (v + 16 * (word >> 22 & 1)) } else { 2 * v + (word >> 22 & 1) };
        let offset = ((word & 255) * 4) as i32;
        let delta = if word & 0x800000 != 0 { offset } else { -offset };
        Some((64 + (d * 4) as i32, if double { 8 } else { 4 }, delta, 15))
    }
}

fn emit(a: &mut Asm<'_>, rt: Runtime, op: Op, thumb: bool, count: u32) -> Option<()> {
    let pc = op.pc.wrapping_add(if thumb { 4 } else { 8 });
    let link_value = op.next | thumb as u32;
    match op.instruction {
        I::Vector { word } => {
            let (bank, width, delta, rm) = vector(word)?;
            let load = if word >> 28 == 15 { word & (1 << 21) != 0 } else { word & (1 << 20) != 0 };
            let rn = word >> 16 & 15;
            a.load(AX, at(REGS, 324));
            a.test(AX, 1 << 30);
            a.jcc(E, op.slow);
            read(a, CX, rn, pc & !3);
            if delta != 0 { a.imm(ADD, CX, delta as u32); }
            locate(a, load, width, op.slow);
            for offset in (0..width as i32).step_by(8) {
                let wide = width >= 8;
                let memory = at(R9, offset);
                let register = at(REGS, bank + offset);
                if load {
                    a.mem(wide, &[0x8b], AX, memory);
                    a.mem(wide, &[0x89], AX, register);
                } else {
                    a.mem(wide, &[0x8b], AX, register);
                    a.mem(wide, &[0x89], AX, memory);
                }
            }
            if rm != 15 {
                if rm == 13 { a.imm(ADD, CX, width); } else { a.alu_mem(ADD, CX, reg(rm)); }
                a.store(reg(rn), CX);
            }
        }
        I::Nop => {}
        I::Wide { rd, value, top } => {
            if top {
                a.constant(AX, value);
                a.byte(0x66);
                a.store(at(REGS, rd as i32 * 4 + 2), AX);
            } else { a.store_imm(reg(rd), value); }
        }
        I::Alu { op: kind, flags, rn, rd, operand: value } => {
            operand(a, value, pc, flags && !arithmetic(kind));
            let result = alu(a, kind, flags, rn, pc);
            if !(8..=11).contains(&kind) {
                if rd == 15 {
                    a.mov(KEY, result);
                    // Thumb high-register ADD/MOV stays Thumb; ARM ALUWritePC
                    // interworks, so its result's bit 0 is the Thumb key.
                    if thumb { a.imm(OR, KEY, 1); }
                } else { a.store(reg(rd), result); }
            }
        }
        I::AluRegisterShift { op: kind, flags, rn, rd, rm, rs, kind: shift } => {
            variable_shift(a, rm, rs, shift, flags && !arithmetic(kind), op.slow);
            let result = alu(a, kind, flags, rn, pc);
            if !(8..=11).contains(&kind) { a.store(reg(rd), result); }
        }
        I::Shift { kind, flags, rd, rn, rs } => {
            variable_shift(a, rn, rs, kind, flags, op.slow);
            if flags { nz(a, DX); }
            a.store(reg(rd), DX);
        }
        I::Branch { target, link, arm } => {
            if link { a.store_imm(reg(14), link_value); }
            direct(a, rt, op.pc, target | (thumb && !arm) as u32, count);
            return Some(());
        }
        I::CompareBranch { rn, target, nonzero } => {
            a.cmp_imm(reg(rn), 0, false);
            let skip = a.skip(if nonzero { E } else { NE });
            direct(a, rt, op.pc, target | 1, count);
            a.bind(skip);
            return Some(());
        }
        I::Exchange { rm, link } => {
            read(a, KEY, rm, pc);
            if link { a.store_imm(reg(14), link_value); }
        }
        I::Memory { load, width, signed, rn, rt, rt2, offset: amount, add, pre, writeback } => {
            read(a, CX, rn, pc & !3);
            if pre { offset(a, add, amount); }
            locate(a, load, width, op.slow);
            if writeback && !pre { offset(a, add, amount); }
            transfer(a, load, width, signed, rt, 0);
            if width == 8 { transfer(a, load, 4, false, rt2, 4); }
            if writeback { a.store(reg(rn), CX); }
        }
        I::Multiple { load, rn, list, increment, before, writeback } => {
            let size = list.count_ones() * 4;
            let delta = match (increment, before) {
                (true, false) => 0, (true, true) => 4,
                (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg(),
            };
            a.load(CX, reg(rn));
            if delta != 0 { a.imm(ADD, CX, delta); }
            locate(a, load, size, op.slow);
            let mut disp = 0;
            for r in 0..16 {
                if list & (1 << r) == 0 { continue; }
                transfer(a, load, 4, false, r, disp);
                disp += 4;
            }
            if writeback {
                let update = (if increment { size } else { size.wrapping_neg() }).wrapping_sub(delta);
                if update != 0 { a.imm(ADD, CX, update); }
                a.store(reg(rn), CX);
            }
        }
        I::Exclusive { load, rn, rt, rt2, rd, width, offset } => {
            a.load(CX, reg(rn));
            if offset != 0 { a.imm(ADD, CX, offset); }
            let failure = if !load {
                a.cmp_imm(at(CTX, 0x80), 0, false);
                let invalid = a.skip(E);
                a.alu_mem(CMP, CX, at(CTX, 0x84));
                Some((invalid, a.skip(NE)))
            } else { None };
            locate(a, load, width, op.slow);
            transfer(a, load, width, false, rt, 0);
            if width == 8 { transfer(a, load, 4, false, rt2, 4); }
            if let Some((invalid, different)) = failure {
                a.store_imm(reg(rd), 0);
                let done = a.forward();
                a.bind(invalid);
                a.bind(different);
                a.store_imm(reg(rd), 1);
                a.bind(done);
                a.store_imm(at(CTX, 0x80), 0);
            } else {
                a.store_imm(at(CTX, 0x80), 1);
                a.store(at(CTX, 0x84), CX);
            }
        }
        I::ClearExclusive => a.store_imm(at(CTX, 0x80), 0),
        I::TableBranch { rn, rm, half } => {
            read(a, CX, rn, pc);
            a.load(DX, reg(rm));
            if half { a.shift(SHL, DX, 1); }
            a.alu(ADD, CX, DX);
            locate(a, true, if half { 2 } else { 1 }, op.slow);
            a.mem(false, &[0x0f, if half { 0xb7 } else { 0xb6 }], KEY, at(R9, 0));
            a.shift(SHL, KEY, 1);
            a.imm(ADD, KEY, pc | 1);
        }
        I::Multiply { rd, rn, rm, flags } => {
            a.load(CX, reg(rn));
            a.mem(false, &[0x0f, 0xaf], CX, reg(rm));
            if flags { nz(a, CX); }
            a.store(reg(rd), CX);
        }
        I::MultiplyAdd { rd, rn, rm, ra, flags } => {
            a.load(CX, reg(rn));
            a.mem(false, &[0x0f, 0xaf], CX, reg(rm));
            a.alu_mem(ADD, CX, reg(ra));
            if flags { nz(a, CX); }
            a.store(reg(rd), CX);
        }
        I::MultiplySubtract { rd, rn, rm, ra } => {
            a.load(CX, reg(rn));
            a.mem(false, &[0x0f, 0xaf], CX, reg(rm));
            a.load(DX, reg(ra));
            a.alu(SUB, DX, CX);
            a.store(reg(rd), DX);
        }
        I::MultiplyHighSigned { rd, rn, rm } => {
            a.load(AX, reg(rn));
            a.mem(false, &[0xf7], 5, reg(rm));
            a.store(reg(rd), DX);
        }
        I::Uqsub8 { rd, rn, rm } => {
            // This is an integer instruction. XMM0 and XMM1 are volatile
            // host scratch registers, independent of the guest's VFP state.
            a.mem(false, &[0x66, 0x0f, 0x6e], 0, reg(rn)); // movd xmm0,[rn]
            a.mem(false, &[0x66, 0x0f, 0x6e], 1, reg(rm)); // movd xmm1,[rm]
            a.emit(&[0x66, 0x0f, 0xd8, 0xc1]); // psubusb xmm0,xmm1
            a.mem(false, &[0x66, 0x0f, 0x7e], 0, reg(rd)); // movd [rd],xmm0
        }
        I::PackHalfword { top, rd, rn, rm, amount } => {
            a.load(CX, reg(rm));
            if top {
                a.shift(SAR, CX, if amount == 0 { 31 } else { amount });
                a.imm(AND, CX, 0xffff);
                a.load(DX, reg(rn));
                a.imm(AND, DX, 0xffff_0000);
                a.alu(OR, CX, DX);
            } else {
                a.shift(SHL, CX, amount);
                a.imm(AND, CX, 0xffff_0000);
                a.load(DX, reg(rn));
                a.imm(AND, DX, 0xffff);
                a.alu(OR, CX, DX);
            }
            a.store(reg(rd), CX);
        }
        I::MultiplyLong { lo, hi, rn, rm, signed, accumulate, flags } => {
            a.load(AX, reg(rn));
            a.mem(false, &[0xf7], if signed { 5 } else { 4 }, reg(rm)); // [i]mul
            if accumulate {
                a.alu_mem(ADD, AX, reg(lo));
                a.alu_mem(ADC, DX, reg(hi));
            }
            a.store(reg(lo), AX);
            a.store(reg(hi), DX);
            if flags {
                a.emit(&[0x48, 0xc1, 0xe2, 32, 0x48, 0x09, 0xc2, 0x9f]); // shl rdx,32; or rdx,rax; lahf
                a.imm(AND, AX, 0xc000);
                a.imm(AND, FLAGS, 0x101);
                a.alu(OR, FLAGS, AX);
            }
        }
        I::Extend { rd, rn, rm, signed, half, byte16, rotate } => {
            a.load(CX, reg(rm));
            a.shift(ROR, CX, rotate * 8);
            if byte16 {
                if signed {
                    a.emit(&[0x0f, 0xbe, 0xc1]); // movsx eax, cl
                    a.imm(AND, AX, 0xffff);
                } else {
                    a.emit(&[0x0f, 0xb6, 0xc1]); // movzx eax, cl
                }
                a.mov(DX, CX);
                a.shift(SHR, DX, 16);
                a.emit(&[0x0f, 0xb6 | (signed as u8) << 3, 0xd2]); // mov[s/z]x edx, dl
                if signed {
                    a.imm(AND, DX, 0xffff);
                }
                a.shift(SHL, DX, 16);
                a.alu(OR, AX, DX);
                if rn != 15 {
                    a.load(R8, reg(rn));
                    a.mov(CX, AX);
                    a.imm(AND, CX, 0xffff);
                    a.mov(DX, R8);
                    a.imm(AND, DX, 0xffff);
                    a.alu(ADD, CX, DX);
                    a.imm(AND, CX, 0xffff);
                    a.shift(SHR, AX, 16);
                    a.shift(SHR, R8, 16);
                    a.alu(ADD, AX, R8);
                    a.imm(AND, AX, 0xffff);
                    a.shift(SHL, AX, 16);
                    a.alu(OR, AX, CX);
                }
                a.store(reg(rd), AX);
            } else {
                a.emit(&[0x0f, 0xb6 | (signed as u8) << 3 | half as u8, 0xc9]);
                if rn != 15 { a.alu_mem(ADD, CX, reg(rn)); }
                a.store(reg(rd), CX);
            }
        }
        I::Insert { rd, rn, lsb, mask } => {
            a.load(CX, reg(rd));
            a.imm(AND, CX, !mask);
            if rn != 15 {
                a.load(DX, reg(rn));
                a.shift(SHL, DX, lsb);
                a.imm(AND, DX, mask);
                a.alu(OR, CX, DX);
            }
            a.store(reg(rd), CX);
        }
        I::BitField { rd, rn, lsb, width, signed } => {
            a.load(CX, reg(rn));
            a.shift(SHL, CX, 32 - width - lsb);
            a.shift(if signed { SAR } else { SHR }, CX, 32 - width);
            a.store(reg(rd), CX);
        }
        I::Reverse { rd, rm, kind: 0 } => {
            a.load(AX, reg(rm));
            a.emit(&[0x0f, 0xc8]); // bswap eax
            a.store(reg(rd), AX);
        }
        I::Reverse { rd, rm, kind: 4 } => {
            a.mem(false, &[0x0f, 0xbd], AX, reg(rm)); // bsr eax, [rm]
            let found = a.skip(NE);
            a.constant(AX, 63);
            a.bind(found);
            a.imm(XOR, AX, 31);
            a.store(reg(rd), AX);
        }
        I::Coprocessor { load: true, cp: 15, opc1: 0, crn: 13, crm: 0, opc2: n @ 2..=4, rt } => {
            a.load(AX, at(CTX, 0x88 + 4 * (n - 2) as i32));
            a.store(reg(rt), AX);
        }
        _ => return None,
    }
    if op.branches() {
        a.imm(SUB, LEFT, count);
        a.jump(rt.dispatch);
    }
    Some(())
}
