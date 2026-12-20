//! the common in-place interpreter operates on the dbt context without a swift object lookup

use crate::cpu::{self, Instruction, Operand};
use crate::Tlb;
use core::ptr;

/// the saved status words of each mode in the register block, and the word with a bit for each mode whose spsr is set
/// (`savedStatusOffset` and `bankPresence[2]` of Registers.swift)
pub const SAVED: usize = 584;
pub const SAVED_PRESENT: usize = 720;
/// the banked stack pointers and link registers by mode, their presence words, and the fiq and shared copies of r8 to r12
const BANKED_SP: usize = 328;
const BANKED_LR: usize = 456;
const BANK_PRESENT: usize = 712;
const FIQ_BANK: usize = 724;
const SHARED_BANK: usize = 744;

unsafe fn get(context: *mut u8, offset: usize) -> u32 { ptr::read(context.add(offset) as *const u32) }
unsafe fn set(context: *mut u8, offset: usize, value: u32) { ptr::write(context.add(offset) as *mut u32, value); }

unsafe fn host(tlb: &mut Tlb, address: u32, access: usize, mmu: bool, width: u32) -> Option<*mut u8> {
    if width == 0 || (address & 4095) + width > 4096 { return None; }
    if !mmu {
        if tlb.ram.is_null() || tlb.ram_length < width || address.wrapping_sub(tlb.ram_base) > tlb.ram_length - width ||
            access == 1 && crate::is_code_page(tlb, address) { return None; }
        return Some(tlb.ram.add(address.wrapping_sub(tlb.ram_base) as usize));
    }
    if tlb.entries == 0 || tlb.entries & (tlb.entries - 1) != 0 || tlb.tags[access].is_null() || tlb.hosts[access].is_null() { return None; }
    let slot = (((address >> 12) ^ tlb.asid_mix) & (tlb.entries - 1)) as usize;
    let tag = (address & 0xffff_f000) | tlb.asid_tag;
    if *tlb.tags[access].add(slot) != tag && crate::brighton_tlb_refill(tlb, address, access as u32) == 0 { return None; }
    let page = *tlb.hosts[access].add(slot);
    if page.is_null() { None } else { Some(page.add((address & 4095) as usize)) }
}

/// the registers of the mode left go to its bank and the new mode's come in, as `switchProcessorMode` of ARMv7CPU.swift:
/// user and system share a bank, only fiq banks r8 to r12
unsafe fn switch_mode(registers: *mut u32, old: u32, new: u32) {
    let key = |mode: u32| if mode == 31 { 16 } else { mode } as usize;
    let (old_key, new_key) = (key(old), key(new));
    if old_key == new_key { return; }
    let block = registers as *mut u8;
    set(block, BANKED_SP + old_key * 4, *registers.add(13));
    set(block, BANK_PRESENT, get(block, BANK_PRESENT) | 1 << old_key);
    set(block, BANKED_LR + old_key * 4, *registers.add(14));
    set(block, BANK_PRESENT + 4, get(block, BANK_PRESENT + 4) | 1 << old_key);
    *registers.add(13) = get(block, BANKED_SP + new_key * 4);
    *registers.add(14) = get(block, BANKED_LR + new_key * 4);
    if (old_key == 17) != (new_key == 17) {
        for index in 0..5 {
            let (from, to) = if new_key == 17 { (SHARED_BANK, FIQ_BANK) } else { (FIQ_BANK, SHARED_BANK) };
            set(block, from + index * 4, *registers.add(8 + index));
            *registers.add(8 + index) = get(block, to + index * 4);
        }
    }
}

/// the spsr an exception return restores, `None` where the swift interpreter has to decide: user and system mode have no
/// spsr, and the itstate in it is not kept in the context
unsafe fn return_status(registers: *mut u32, control: u32) -> Option<u32> {
    let mode = control & 31;
    let block = registers as *mut u8;
    if mode == 16 || mode == 31 || get(block, SAVED_PRESENT) & (1 << mode) == 0 { return None; }
    let status = get(block, SAVED + mode as usize * 4);
    if status & 0x0600_fc00 != 0 { return None; }
    Some(status)
}

/// cpsr from `status`, banks for its mode. the caller sets pc and leaves the block
unsafe fn restore_status(context: *mut u8, registers: *mut u32, control: u32, status: u32) {
    switch_mode(registers, control & 31, status & 31);
    if control & !status & 0x1c0 != 0 { ptr::write(context.add(0x18) as *mut u64, 0); }
    set(context, 8, status & 0xf000_0000);
    set(context, 0xb8, status & 0x0fff_ffdf);
    set(context, 0x0c, (status >> 5) & 1);
}

unsafe fn operand(registers: *mut u32, value: Operand, pc: u32, flags: u32) -> (u32, bool) {
    let carry = flags & (1 << 29) != 0;
    match value {
        Operand::Immediate(value, shifted_carry) => (value, shifted_carry.unwrap_or(carry)),
        Operand::Register(rm, kind, amount) => cpu::shifted(if rm == 15 { pc } else { *registers.add(rm as usize) }, kind, amount, carry),
    }
}

unsafe fn run(context: *mut u8, expected_next: u32) -> Option<u32> {
    let registers = ptr::read(context as *const *mut u32);
    let tlb = ptr::read(context.add(0xc0) as *const *mut Tlb);
    if registers.is_null() || tlb.is_null() || get(context, 0x60) != 0 { return None; }
    let thumb = get(context, 0x0c) != 0;
    let pc = *registers.add(15);
    let system = get(context, 0xfc);
    let instruction_host = host(&mut *tlb, pc, 2, system & 1 != 0, if thumb { 2 } else { 4 })?;
    let (instruction, condition, size) = if thumb {
        let first = u16::from_le(ptr::read_unaligned(instruction_host as *const u16));
        if first >> 11 >= 0x1d {
            let second_host = host(&mut *tlb, pc.wrapping_add(2), 2, system & 1 != 0, 2)?;
            let second = u16::from_le(ptr::read_unaligned(second_host as *const u16));
            let (i, condition) = cpu::decode_thumb32(first, second, pc)?;
            (i, condition, 4)
        } else {
            let (i, condition) = cpu::decode_thumb(first, pc)?;
            (i, condition, 2)
        }
    } else {
        let word = u32::from_le(ptr::read_unaligned(instruction_host as *const u32));
        let (i, condition) = cpu::decode_arm(word, pc)?;
        (i, condition, 4)
    };
    let mut next = pc.wrapping_add(size);
    let operand_pc = pc.wrapping_add(if thumb { 4 } else { 8 });
    let flags = get(context, 8);
    let control = get(context, 0xb8);
    let mut leave = false;
    if cpu::condition(condition, flags) {
        match instruction {
            Instruction::Alu { op, flags: write_flags, rd, rn, operand: value } => {
                let (b, carry) = operand(registers, value, operand_pc, flags);
                let a = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
                let (value, new_flags) = cpu::alu(op, a, b, flags, carry);
                if write_flags { set(context, 8, new_flags); }
                // a thumb add or mov into pc stays in thumb, an arm one interworks
                if rd == 15 && !(8..=11).contains(&op) {
                    next = value & !1;
                    if !thumb { set(context, 0x0c, value & 1); leave = value & 1 != 0; }
                }
                else if !(8..=11).contains(&op) { *registers.add(rd as usize) = value; }
            }
            Instruction::Wide { rd, value, top } => {
                let target = registers.add(rd as usize);
                *target = if top { (*target & 0xffff) | (value << 16) } else { value };
            }
            Instruction::Branch { target, link, arm } => {
                if link { *registers.add(14) = next | thumb as u32; }
                next = target;
                if arm { set(context, 0x0c, 0); leave = true; }
            }
            Instruction::Exchange { rm, link } => {
                if thumb && rm == 15 { return None; }
                let target = if rm == 15 { operand_pc } else { *registers.add(rm as usize) };
                if link { *registers.add(14) = next | thumb as u32; }
                set(context, 0x0c, target & 1);
                next = target & !1;
                leave = target & 1 != thumb as u32;
            }
            Instruction::Memory { load, width, signed, rn, rt, rt2, offset, add, pre, writeback } => {
                let base = if rn == 15 { operand_pc & !3 } else { *registers.add(rn as usize) };
                let offset = match offset {
                    Operand::Immediate(value, _) => value,
                    Operand::Register(rm, kind, amount) => cpu::shifted(*registers.add(rm as usize), kind, amount, false).0,
                };
                let changed = if add { base.wrapping_add(offset) } else { base.wrapping_sub(offset) };
                let address = if pre { changed } else { base };
                let pointer = host(&mut *tlb, address, if load { 0 } else { 1 }, system & 1 != 0, width)?;
                if load {
                    let value = match (width, signed) {
                        (1, false) => *pointer as u32, (1, true) => *pointer as i8 as i32 as u32,
                        (2, false) => u16::from_le(ptr::read_unaligned(pointer as *const u16)) as u32,
                        (2, true) => u16::from_le(ptr::read_unaligned(pointer as *const u16)) as i16 as i32 as u32,
                        _ => u32::from_le(ptr::read_unaligned(pointer as *const u32)),
                    };
                    if width == 8 { *registers.add(rt2 as usize) = u32::from_le(ptr::read_unaligned(pointer.add(4) as *const u32)); }
                    if rt == 15 {
                        set(context, 0x0c, value & 1);
                        next = value & !1;
                        leave = value & 1 != thumb as u32;
                    } else { *registers.add(rt as usize) = value; }
                } else {
                    let value = *registers.add(rt as usize);
                    match width {
                        1 => *pointer = value as u8,
                        2 => ptr::write_unaligned(pointer as *mut u16, (value as u16).to_le()),
                        _ => ptr::write_unaligned(pointer as *mut u32, value.to_le()),
                    }
                    if width == 8 { ptr::write_unaligned(pointer.add(4) as *mut u32, (*registers.add(rt2 as usize)).to_le()); }
                }
                if writeback { *registers.add(rn as usize) = changed; }
            }
            Instruction::Multiple { load, rn, list, increment, before, writeback } => {
                let size = list.count_ones() * 4;
                let base = *registers.add(rn as usize);
                let start = base.wrapping_add(match (increment, before) {
                    (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() });
                let pointer = host(&mut *tlb, start, if load { 0 } else { 1 }, system & 1 != 0, size)?;
                let mut slot = 0;
                let mut loaded_pc = None;
                for register in 0..16 {
                    if list & (1 << register) == 0 { continue; }
                    let at = pointer.add(slot * 4) as *mut u32;
                    if !load { ptr::write_unaligned(at, (*registers.add(register)).to_le()); }
                    else if register == 15 { loaded_pc = Some(u32::from_le(ptr::read_unaligned(at))); }
                    else { *registers.add(register) = u32::from_le(ptr::read_unaligned(at)); }
                    slot += 1;
                }
                if writeback { *registers.add(rn as usize) = if increment { base.wrapping_add(size) } else { base.wrapping_sub(size) }; }
                if let Some(value) = loaded_pc {
                    set(context, 0x0c, value & 1);
                    next = value & !1;
                    leave = value & 1 != thumb as u32;
                }
            }
            Instruction::CompareBranch { rn, target, nonzero } => {
                if (*registers.add(rn as usize) != 0) == nonzero { next = target; }
            }
            Instruction::Shift { kind, flags: write_flags, rd, rn, rs } => {
                let (value, carry) = cpu::shifted_by(*registers.add(rn as usize), kind, *registers.add(rs as usize) & 255, flags & (1 << 29) != 0);
                if write_flags {
                    set(context, 8, (value & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | (carry as u32) << 29 | flags & (1 << 28));
                }
                *registers.add(rd as usize) = value;
            }
            Instruction::Multiply { rd, rn, rm, flags: write_flags } => {
                let value = (*registers.add(rn as usize)).wrapping_mul(*registers.add(rm as usize));
                if write_flags { set(context, 8, (value & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | flags & 0x3000_0000); }
                *registers.add(rd as usize) = value;
            }
            Instruction::Extend { rd, rm, signed, half, rotate } => {
                let value = (*registers.add(rm as usize)).rotate_right(rotate * 8);
                *registers.add(rd as usize) = match (signed, half) {
                    (true, true) => value as i16 as i32 as u32, (true, false) => value as i8 as i32 as u32,
                    (false, true) => value & 0xffff, _ => value & 255,
                };
            }
            Instruction::Reverse { rd, rm, kind } => {
                let value = *registers.add(rm as usize);
                let halves = ((value & 0x00ff_00ff) << 8) | ((value >> 8) & 0x00ff_00ff);
                *registers.add(rd as usize) = match kind {
                    0 => value.swap_bytes(), 1 => halves, 2 => halves as i16 as i32 as u32, 3 => value.reverse_bits(), _ => value.leading_zeros(),
                };
            }
            Instruction::BitField { rd, rn, lsb, width, signed } => {
                let value = *registers.add(rn as usize);
                *registers.add(rd as usize) = if signed { (((value << (32 - lsb - width)) as i32) >> (32 - width)) as u32 }
                    else { (value >> lsb) & (u32::MAX >> (32 - width)) };
            }
            Instruction::Mrs { rd } => *registers.add(rd as usize) = flags | control,
            Instruction::Msr { mask, operand: value } => {
                let value = operand(registers, value, operand_pc, flags).0;
                let old = flags | control | if thumb { 32 } else { 0 };
                let changed = (old & !mask) | (value & mask);
                if (old ^ changed) & 0x0600_fc3f != 0 { return None; }
                if old & !changed & 0x1c0 != 0 { ptr::write(context.add(0x18) as *mut u64, 0); }
                set(context, 8, changed & 0xf000_0000);
                set(context, 0xb8, changed & 0x0fff_ffdf);
            }
            Instruction::Mask { bits } => { if control & 31 != 16 { set(context, 0xb8, control | bits); } }
            // a pending interrupt it unmasks clears the limit below, the block leaves at its next exit
            Instruction::Unmask { bits } => { if control & 31 != 16 { set(context, 0xb8, control & !bits); } }
            Instruction::MrsSaved { rd } => {
                let mode = control & 31;
                let present = get(registers as *mut u8, SAVED_PRESENT) & (1 << mode) != 0;
                *registers.add(rd as usize) = if present { get(registers as *mut u8, SAVED + mode as usize * 4) } else { 0 };
            }
            Instruction::MsrSaved { mask, operand: value } => {
                let value = operand(registers, value, operand_pc, flags).0;
                let mode = control & 31;
                let present = get(registers as *mut u8, SAVED_PRESENT);
                let old = if present & (1 << mode) != 0 { get(registers as *mut u8, SAVED + mode as usize * 4) } else { 0 };
                set(registers as *mut u8, SAVED + mode as usize * 4, (old & !mask) | (value & mask));
                set(registers as *mut u8, SAVED_PRESENT, present | 1 << mode);
            }
            Instruction::Coprocessor { load, cp, opc1, crn, crm, opc2, rt } if cfg!(target_arch = "x86_64") && cp == 10 && (opc1 == 0 && crm == 0 && opc2 & 3 == 0 && rt != 15 || opc1 == 7 && crn == 1 && load) => {
                // vmov between a core register and an s register, vmrs of fpscr (to the flags with rt 15)
                if ptr::read((registers as *const u8).add(324) as *const u32) & 0x4000_0000 == 0 { return None; }
                if opc1 == 7 {
                    let fpscr = ptr::read((registers as *const u8).add(320) as *const u32);
                    if rt == 15 { set(context, 8, fpscr & 0xf000_0000); } else { *registers.add(rt as usize) = fpscr; }
                } else {
                    let single = (registers as *mut u8).add(VECTOR + ((crn << 1 | opc2 >> 2) * 4) as usize) as *mut u32;
                    if load { *registers.add(rt as usize) = ptr::read_unaligned(single); } else { ptr::write_unaligned(single, *registers.add(rt as usize)); }
                }
            }
            Instruction::Coprocessor { load, cp, opc1, crn, crm, opc2, rt } => {
                if rt == 15 { return None; }
                if cp == 10 && opc1 == 7 && crn == 8 {
                    if control & 31 == 16 { return None; }
                    if load { *registers.add(rt as usize) = ptr::read((registers as *const u8).add(324) as *const u32); }
                    else {
                        ptr::write((registers as *mut u8).add(324) as *mut u32, *registers.add(rt as usize) & 0x4000_0000);
                        let fpscr = ptr::read((registers as *const u8).add(320) as *const u32);
                        set(context, 0x98, (*registers.add(rt as usize) & 0x4000_0000 != 0 && fpscr & 0x03c0_0000 == 0x0300_0000) as u32);
                        leave = true;
                    }
                } else if cp == 15 && opc1 == 0 && crm == 0 &&
                    (crn == 2 && opc2 <= 2 || crn == 13 && (1..=4).contains(&opc2)) {
                    let offset = if crn == 2 { match opc2 { 0 => 0xd0, 1 => 0xd4, _ => 0xd8 } }
                        else if opc2 == 1 { 0xdc } else { 0x88 + (opc2 as usize - 2) * 4 };
                    if load { *registers.add(rt as usize) = get(context, offset); }
                    else {
                        if crn == 2 && opc2 == 1 { return None; }
                        set(context, offset, *registers.add(rt as usize)); set(context, 0xe8, 1);
                        if crn == 2 && get(context, 0xd0) != get(context, 0xd4) {
                            set(context, 0xe0, get(context, 0xd0)); set(context, 0xe4, get(context, 0xd8));
                        }
                        leave = crn == 2 || opc2 == 1;
                    }
                } else if !load && cp == 15 && opc1 == 0 && crn == 7 && matches!(crm, 1 | 5 | 6 | 10 | 11 | 13 | 14) {
                } else if !load && cp == 15 && opc1 == 0 && crn == 8 && matches!(opc2, 1 | 3) {
                    // other c8 writes must stay in the cp15 register file for readback
                    if !matches!(crm, 5..=7) { return None; }
                    // tlbimva and tlbimvaa (any of the c8 forms): the page under every asid with entries, as
                    // `ARMv7CPU.invalidateTLB(page:)` does; the engine forgets its cached page when it sees `invalidated`
                    if control & 31 == 16 || !invalidate_page(&mut *tlb, *registers.add(rt as usize) & 0xffff_f000) { return None; }
                    leave = true;
                } else if load && cp == 15 && opc1 == 0 && crm == 0 && (crn == 5 && opc2 <= 1 || crn == 6 && (opc2 == 0 || opc2 == 2)) {
                    if control & 31 == 16 || (*tlb).all_tags.is_null() { return None; }
                    *registers.add(rt as usize) = (*tlb).faults[if crn == 5 { opc2 as usize } else { 2 + opc2 as usize / 2 }];
                } else { return None; }
            }
            Instruction::ChangeMode { clear, set: raise, mode } => {
                if control & 31 != 16 {
                    let changed = ((control & !clear) | raise) & !31 | mode;
                    switch_mode(registers, control & 31, mode);
                    if control & !changed & 0x1c0 != 0 { ptr::write(context.add(0x18) as *mut u64, 0); }
                    set(context, 0xb8, changed);
                    leave = control & 31 != mode;
                }
            }
            Instruction::ReturnAlu { op, rn, operand: value } => {
                let status = return_status(registers, control)?;
                let (b, carry) = operand(registers, value, operand_pc, flags);
                let a = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
                next = cpu::alu(op, a, b, flags, carry).0;
                restore_status(context, registers, control, status);
                leave = true;
            }
            Instruction::ReturnMultiple { rn, list, increment, before, writeback } => {
                let status = return_status(registers, control)?;
                let size = list.count_ones() * 4;
                let base = *registers.add(rn as usize);
                let start = base.wrapping_add(match (increment, before) {
                    (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() });
                let pointer = host(&mut *tlb, start, 0, system & 1 != 0, size)?;
                let mut slot = 0;
                let mut loaded_pc = 0;
                for register in 0..16 {
                    if list & (1 << register) == 0 { continue; }
                    let value = u32::from_le(ptr::read_unaligned(pointer.add(slot * 4) as *const u32));
                    if register == 15 { loaded_pc = value; } else { *registers.add(register) = value; }
                    slot += 1;
                }
                if writeback { *registers.add(rn as usize) = if increment { base.wrapping_add(size) } else { base.wrapping_sub(size) }; }
                restore_status(context, registers, control, status);
                next = loaded_pc & if status & 32 != 0 { !1 } else { !3 };
                leave = true;
            }
            Instruction::UserMultiple { load, rn, list, increment, before, writeback } => {
                let size = list.count_ones() * 4;
                let base = *registers.add(rn as usize);
                let start = base.wrapping_add(match (increment, before) {
                    (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() });
                let pointer = host(&mut *tlb, start, if load { 0 } else { 1 }, system & 1 != 0, size)?;
                let mode = control & 31;
                let block = registers as *mut u8;
                let user_bank = mode != 16 && mode != 31;
                let mut slot = 0;
                for register in 0..15 {
                    if list & (1 << register) == 0 { continue; }
                    let at = pointer.add(slot * 4) as *mut u32;
                    // r13 and r14 of the user bank, and r8 to r12 while fiq holds the other copy of them
                    let banked = if !user_bank { None } else { match register {
                        13 => Some((BANKED_SP + 16 * 4, BANK_PRESENT)), 14 => Some((BANKED_LR + 16 * 4, BANK_PRESENT + 4)),
                        8..=12 if mode == 17 => Some((SHARED_BANK + (register - 8) * 4, 0)), _ => None } };
                    if load {
                        let value = u32::from_le(ptr::read_unaligned(at));
                        match banked {
                            Some((offset, present)) => {
                                set(block, offset, value);
                                if present != 0 { set(block, present, get(block, present) | 1 << 16); }
                            }
                            None => *registers.add(register) = value,
                        }
                    } else {
                        let value = match banked { Some((offset, _)) => get(block, offset), None => *registers.add(register) };
                        ptr::write_unaligned(at, value.to_le());
                    }
                    slot += 1;
                }
                if writeback { *registers.add(rn as usize) = if increment { base.wrapping_add(size) } else { base.wrapping_sub(size) }; }
            }
            Instruction::Nop => {},
            Instruction::MultiplyAccumulate { rd, rn, rm, ra, subtract, flags: write_flags } => {
                let product = (*registers.add(rn as usize)).wrapping_mul(*registers.add(rm as usize));
                let base = *registers.add(ra as usize);
                let value = if subtract { base.wrapping_sub(product) } else { base.wrapping_add(product) };
                if write_flags { set(context, 8, (value & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | flags & 0x3000_0000); }
                *registers.add(rd as usize) = value;
            }
            Instruction::MultiplyLong { lo, hi, rn, rm, signed, accumulate, flags: write_flags } => {
                let (a, b) = (*registers.add(rn as usize), *registers.add(rm as usize));
                let mut value = if signed { (a as i32 as i64).wrapping_mul(b as i32 as i64) as u64 } else { a as u64 * b as u64 };
                if accumulate { value = value.wrapping_add((*registers.add(hi as usize) as u64) << 32 | *registers.add(lo as usize) as u64); }
                if write_flags { set(context, 8, ((value >> 32) as u32 & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | flags & 0x3000_0000); }
                *registers.add(lo as usize) = value as u32;
                *registers.add(hi as usize) = (value >> 32) as u32;
            }
            Instruction::Exclusive { load, size, rn, rt, rt2, rd, offset } => {
                let address = (*registers.add(rn as usize)).wrapping_add(offset);
                if load {
                    let pointer = host(&mut *tlb, address, 0, system & 1 != 0, size)?;
                    let value = match size {
                        1 => *pointer as u32, 2 => u16::from_le(ptr::read_unaligned(pointer as *const u16)) as u32,
                        _ => u32::from_le(ptr::read_unaligned(pointer as *const u32)),
                    };
                    if size == 8 { *registers.add(rt2 as usize) = u32::from_le(ptr::read_unaligned(pointer.add(4) as *const u32)); }
                    *registers.add(rt as usize) = value;
                    set(context, 0x80, 1); set(context, 0x84, address);
                } else if get(context, 0x80) == 0 || get(context, 0x84) != address {
                    set(context, 0x80, 0);
                    *registers.add(rd as usize) = 1;
                } else {
                    let pointer = host(&mut *tlb, address, 1, system & 1 != 0, size)?;
                    let value = *registers.add(rt as usize);
                    match size {
                        1 => *pointer = value as u8,
                        2 => ptr::write_unaligned(pointer as *mut u16, (value as u16).to_le()),
                        _ => ptr::write_unaligned(pointer as *mut u32, value.to_le()),
                    }
                    if size == 8 { ptr::write_unaligned(pointer.add(4) as *mut u32, (*registers.add(rt2 as usize)).to_le()); }
                    set(context, 0x80, 0);
                    *registers.add(rd as usize) = 0;
                }
            }
            Instruction::ClearExclusive => set(context, 0x80, 0),
            Instruction::TableBranch { rn, rm, half } => {
                let base = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
                let index = *registers.add(rm as usize);
                let address = base.wrapping_add(if half { index.wrapping_mul(2) } else { index });
                let pointer = host(&mut *tlb, address, 0, system & 1 != 0, if half { 2 } else { 1 })?;
                let value = if half { u16::from_le(ptr::read_unaligned(pointer as *const u16)) as u32 } else { *pointer as u32 };
                next = operand_pc.wrapping_add(value * 2);
            }
            Instruction::AluShifted { op, flags: write_flags, rd, rn, rm, kind, rs } => {
                let (b, carry) = cpu::shifted_by(*registers.add(rm as usize), kind, *registers.add(rs as usize) & 255, flags & (1 << 29) != 0);
                let (value, new_flags) = cpu::alu(op, *registers.add(rn as usize), b, flags, carry);
                if write_flags { set(context, 8, new_flags); }
                if !(8..=11).contains(&op) { *registers.add(rd as usize) = value; }
            }
            Instruction::BitInsert { rd, rn, lsb, width } => {
                let mask = if width == 32 { u32::MAX } else { ((1u32 << width) - 1) << lsb };
                let source = if rn == 15 { 0 } else { *registers.add(rn as usize) };
                let target = registers.add(rd as usize);
                *target = (*target & !mask) | ((source << lsb) & mask);
            }
            Instruction::ExtendAdd { rd, rn, rm, signed, half, rotate } => {
                let value = (*registers.add(rm as usize)).rotate_right(rotate * 8);
                let extended = match (signed, half) {
                    (true, true) => value as i16 as i32 as u32, (true, false) => value as i8 as i32 as u32,
                    (false, true) => value & 0xffff, _ => value & 255,
                };
                *registers.add(rd as usize) = (*registers.add(rn as usize)).wrapping_add(extended);
            }
            Instruction::VectorLogical { .. } | Instruction::VectorAdd { .. } | Instruction::VectorShift { .. } |
            Instruction::VectorExtract { .. } | Instruction::VectorReverse { .. } | Instruction::VectorImmediate { .. } |
            Instruction::VectorDuplicate { .. } | Instruction::VectorElements { .. } | Instruction::VectorTransfer { .. } |
            Instruction::VectorMoveTwo { .. } => {
                // with the unit off these are undefined: the swift interpreter takes the exception
                if ptr::read((registers as *const u8).add(324) as *const u32) & 0x4000_0000 == 0 { return None; }
                if !vector(&mut *tlb, registers, instruction, operand_pc, system & 1 != 0) { return None; }
            }
            Instruction::MultiplyHigh { rd, rn, rm, ra, subtract, round } => {
                let product = (*registers.add(rn as usize) as i32 as i64).wrapping_mul(*registers.add(rm as usize) as i32 as i64);
                let base = if ra == 15 { 0 } else { ((*registers.add(ra as usize) as u64) << 32) as i64 };
                let mut value = if subtract { base.wrapping_sub(product) } else { base.wrapping_add(product) };
                if round { value = value.wrapping_add(0x8000_0000); }
                *registers.add(rd as usize) = (value >> 32) as u32;
            }
            Instruction::Pack { rd, rn, rm, shift, top } => {
                let (n, m) = (*registers.add(rn as usize), *registers.add(rm as usize));
                *registers.add(rd as usize) = if top {
                    (n & 0xffff_0000) | ((m as i32 >> if shift == 0 { 31 } else { shift }) as u32 & 0xffff)
                } else { (n & 0xffff) | ((m << shift) & 0xffff_0000) };
            }
            Instruction::VfpExtra { word } => {
                if ptr::read((registers as *const u8).add(324) as *const u32) & 0x4000_0000 == 0 { return None; }
                if !vfp_extra(registers, word) { return None; }
            }
            Instruction::NeonExtra { word } => {
                if ptr::read((registers as *const u8).add(324) as *const u32) & 0x4000_0000 == 0 { return None; }
                if !neon_extra(&mut *tlb, registers, word, system & 1 != 0) { return None; }
            }
            Instruction::Extend16 { rd, rn, rm, signed, rotate } => {
                let value = (*registers.add(rm as usize)).rotate_right(rotate * 8);
                let extend = |byte: u32| if signed { byte as u8 as i8 as i16 as u16 as u32 } else { byte & 255 };
                let (mut low, mut high) = (extend(value & 255), extend((value >> 16) & 255));
                if rn != 15 {
                    let add = *registers.add(rn as usize);
                    low = low.wrapping_add(add & 0xffff) & 0xffff;
                    high = high.wrapping_add(add >> 16) & 0xffff;
                }
                *registers.add(rd as usize) = high << 16 | low;
            }
            Instruction::SaturatingBytes { rd, rn, rm, subtract } => {
                let (a, b) = (*registers.add(rn as usize), *registers.add(rm as usize));
                let mut value = 0;
                for lane in 0..4 {
                    let (x, y) = ((a >> (8 * lane)) & 255, (b >> (8 * lane)) & 255);
                    let r = if subtract { x.saturating_sub(y) } else { (x + y).min(255) };
                    value |= r << (8 * lane);
                }
                *registers.add(rd as usize) = value;
            }
            Instruction::SupervisorCall => {
                // `ARMv7CPU.takeSupervisorCall`, but for the system calls IOSAccommodations answers (fcntl
                // F_SETPROTECTIONCLASS from user mode), which the swift interpreter takes
                let mode = control & 31;
                if mode == 16 && *registers.add(12) == 92 && *registers.add(1) == 64 { return None; }
                let vectors = (*tlb).vectors;
                if (*tlb).all_tags.is_null() || vectors & 0xffff != 0 { return None; }
                let saved = flags & 0xf000_0000 | control & !0x0600_fc20 | (thumb as u32) << 5;
                restore_status(context, registers, control, saved & 0xf000_0000 | (control & !0x0600_fc3f) | 0x93);
                let block = registers as *mut u8;
                set(block, SAVED + 19 * 4, saved);
                set(block, SAVED_PRESENT, get(block, SAVED_PRESENT) | 1 << 19);
                *registers.add(14) = next;
                next = vectors.wrapping_add(8);
                leave = true;
            }
            Instruction::StoreReturnState { increment, before, writeback, mode } => {
                // `ARMv7CPU.executeStoreReturnState`: nothing in user and system mode, which have no spsr
                let current = control & 31;
                let block = registers as *mut u8;
                if current != 16 && current != 31 {
                    if get(block, SAVED_PRESENT) & (1 << current) == 0 { return None; }
                    let key = |m: u32| if m == 31 { 16 } else { m } as usize;
                    let same = key(mode) == key(current);
                    if !same && (mode == 17 || get(block, BANK_PRESENT) & (1 << key(mode)) == 0) { return None; }
                    let base = if same { *registers.add(13) } else { get(block, BANKED_SP + key(mode) * 4) };
                    let address = match (increment, before) {
                        (true, false) => base, (true, true) => base.wrapping_add(4), (false, false) => base.wrapping_sub(4), (false, true) => base.wrapping_sub(8) };
                    let pointer = host(&mut *tlb, address, 1, system & 1 != 0, 8)?;
                    ptr::write_unaligned(pointer as *mut u32, (*registers.add(14)).to_le());
                    ptr::write_unaligned(pointer.add(4) as *mut u32, get(block, SAVED + current as usize * 4).to_le());
                    if writeback {
                        let new_base = if increment { base.wrapping_add(8) } else { base.wrapping_sub(8) };
                        if same { *registers.add(13) = new_base; } else { set(block, BANKED_SP + key(mode) * 4, new_base); }
                    }
                }
            }
            Instruction::BranchToThumb { target } => {
                *registers.add(14) = next;
                next = target;
                set(context, 0x0c, 1);
                leave = true;
            }
        }
    }
    *registers.add(15) = next;
    set(context, 0xec, get(context, 0xec).wrapping_add(1));
    if system & 2 != 0 && get(context, 0xb8) & 0x80 == 0 || system & 4 != 0 && get(context, 0xb8) & 0x40 == 0 {
        ptr::write(context.add(0x18) as *mut u64, 0);
    }
    set(context, 0x60, 0); set(context, 0x64, 0);
    Some((leave || next != expected_next) as u32)
}

/// # Safety
/// context is a live DBTEngine context with registers, tlb and fallback pointers initialized by its owning thread
#[no_mangle]
pub unsafe extern "C" fn brighton_interpret_in_place(context: *mut u8, expected_next: u32) -> u32 {
    if let Some(result) = run(context, expected_next) { return result; }
    let fallback = ptr::read(context.add(0xf0) as *const unsafe extern "C" fn(*mut u8, u32) -> u32);
    fallback(context, expected_next)
}

/// # Safety
/// the same context contract, returns 2 without effects when the rust interpreter needs its swift fallback
#[no_mangle]
pub unsafe extern "C" fn brighton_interpret_try(context: *mut u8, expected_next: u32) -> u32 {
    run(context, expected_next).unwrap_or(2)
}

/// drops `page` from every bank for each asid that has entries; false when the engine gave no banks
unsafe fn invalidate_page(tlb: &mut Tlb, page: u32) -> bool {
    if tlb.all_tags.is_null() || tlb.used_asids.is_null() || tlb.entries == 0 || tlb.entries & (tlb.entries - 1) != 0 { return false; }
    let entries = tlb.entries as usize;
    for word in 0..4usize {
        let mut bits = *tlb.used_asids.add(word);
        while bits != 0 {
            let asid = (word as u32) << 6 | bits.trailing_zeros();
            bits &= bits - 1;
            let index = (((page >> 12) ^ (asid.wrapping_mul(0x9E37_79B1) >> 20)) & (tlb.entries - 1)) as usize;
            for bank in 0..6 {
                let tag = tlb.all_tags.add(bank * entries + index);
                if *tag & 0xffff_f000 == page { *tag = 0; }
            }
        }
    }
    tlb.invalidated = 1;
    true
}

/// the d registers, after the 16 core registers
const VECTOR: usize = 64;
unsafe fn get_d(registers: *mut u32, d: u32) -> u64 { ptr::read_unaligned((registers as *const u8).add(VECTOR + d as usize * 8) as *const u64) }
unsafe fn set_d(registers: *mut u32, d: u32, value: u64) { ptr::write_unaligned((registers as *mut u8).add(VECTOR + d as usize * 8) as *mut u64, value); }

/// each `size`-bit lane of a and b through `f`
fn lanes(a: u64, b: u64, size: u32, f: impl Fn(u64, u64) -> u64) -> u64 {
    let mask = if size == 64 { u64::MAX } else { (1u64 << size) - 1 };
    let mut value = 0;
    let mut shift = 0;
    while shift < 64 { value |= (f((a >> shift) & mask, (b >> shift) & mask) & mask) << shift; shift += size; }
    value
}

/// the advanced simd and vfp register transfers, false where the swift interpreter has to run it (a fault, a device, a
/// page crossing)
unsafe fn vector(tlb: &mut Tlb, registers: *mut u32, instruction: Instruction, operand_pc: u32, mmu: bool) -> bool {
    let halves = |quad: bool| if quad { 2 } else { 1 };
    match instruction {
        Instruction::VectorLogical { op, d, n, m, quad } => {
            for half in 0..halves(quad) {
                let (x, y, z) = (get_d(registers, d + half), get_d(registers, n + half), get_d(registers, m + half));
                set_d(registers, d + half, match op {
                    0 => y & z, 1 => y & !z, 2 => y | z, 3 => y | !z, 4 => y ^ z,
                    5 => (y & x) | (z & !x), 6 => (x & !z) | (y & z), _ => (x & z) | (y & !z),
                });
            }
        }
        Instruction::VectorAdd { subtract, size, d, n, m, quad } => {
            for half in 0..halves(quad) {
                let (y, z) = (get_d(registers, n + half), get_d(registers, m + half));
                set_d(registers, d + half, lanes(y, z, size * 8, |a, b| if subtract { a.wrapping_sub(b) } else { a.wrapping_add(b) }));
            }
        }
        Instruction::VectorShift { op, unsigned, size, shift, d, m, quad } => {
            for half in 0..halves(quad) {
                let (x, z) = (get_d(registers, d + half), get_d(registers, m + half));
                let mask = if size == 64 { u64::MAX } else { (1u64 << size) - 1 };
                let right = |v: u64| if shift >= 64 { if unsigned || v >> (size - 1) & 1 == 0 { 0 } else { mask } }
                    else if unsigned { v >> shift } else { (((v << (64 - size)) as i64 >> (64 - size)) >> shift.min(63)) as u64 & mask };
                let value = match op {
                    0 => lanes(z, 0, size, |v, _| right(v)),
                    1 => lanes(x, z, size, |a, v| a.wrapping_add(right(v))),
                    4 => lanes(x, z, size, |a, v| {
                        let kept = if shift >= size { mask } else { !(mask >> shift) & mask };
                        (a & kept) | (if shift >= 64 { 0 } else { v >> shift })
                    }),
                    5 => lanes(z, 0, size, |v, _| if shift >= 64 { 0 } else { v << shift }),
                    _ => lanes(x, z, size, |a, v| {
                        let kept = if shift >= 64 { mask } else { (1u64 << shift) - 1 };
                        (a & kept) | (if shift >= 64 { 0 } else { v << shift })
                    }),
                };
                set_d(registers, d + half, value);
            }
        }
        Instruction::VectorExtract { bytes, d, n, m, quad } => {
            if bytes >= if quad { 16 } else { 8 } { return false; }
            // read both sources before writing an overlapping destination
            let low = get_d(registers, n);
            let high = get_d(registers, m);
            let extract = |a: u64, b: u64| ((a as u128 | (b as u128) << 64) >> ((bytes & 7) * 8)) as u64;
            if quad {
                let left = get_d(registers, n + 1);
                let right = get_d(registers, m + 1);
                let (a, b, c) = if bytes < 8 { (low, left, high) } else { (left, high, right) };
                set_d(registers, d, extract(a, b));
                set_d(registers, d + 1, extract(b, c));
            } else {
                set_d(registers, d, extract(low, high));
            }
        }
        Instruction::VectorReverse { region, size, d, m, quad } => {
            if size == 0 || size >= region || region > 64 { return false; }
            for half in 0..halves(quad) {
                let z = get_d(registers, m + half);
                let mask = (1u64 << size) - 1;
                let per = region / size;
                let mut value = 0;
                for element in 0..64 / size {
                    let target = element ^ (per - 1);
                    value |= ((z >> (element * size)) & mask) << (target * size);
                }
                set_d(registers, d + half, value);
            }
        }
        Instruction::VectorImmediate { value, d, quad } => {
            for half in 0..halves(quad) { set_d(registers, d + half, value); }
        }
        Instruction::VectorDuplicate { size, d, rt, quad } => {
            let v = *registers.add(rt as usize) as u64 & if size == 32 { 0xffff_ffff } else { (1u64 << size) - 1 };
            let value = lanes(0, 0, size, |_, _| v);
            for half in 0..halves(quad) { set_d(registers, d + half, value); }
        }
        Instruction::VectorElements { load, d, count, rn, rm } => {
            let address = *registers.add(rn as usize);
            let Some(pointer) = host(tlb, address, if load { 0 } else { 1 }, mmu, count * 8) else { return false };
            for index in 0..count {
                let at = pointer.add(index as usize * 8) as *mut u64;
                if load { set_d(registers, d + index, u64::from_le(ptr::read_unaligned(at))); }
                else { ptr::write_unaligned(at, get_d(registers, d + index).to_le()); }
            }
            if rm == 13 { *registers.add(rn as usize) = address.wrapping_add(count * 8); }
            else if rm != 15 { *registers.add(rn as usize) = address.wrapping_add(*registers.add(rm as usize)); }
        }
        Instruction::VectorMoveTwo { to_core, rt, rt2, offset } => {
            let at = (registers as *mut u8).add(VECTOR + offset as usize) as *mut u32;
            if to_core {
                let (low, high) = (ptr::read_unaligned(at), ptr::read_unaligned(at.add(1)));
                *registers.add(rt as usize) = low;
                *registers.add(rt2 as usize) = high;
            } else {
                ptr::write_unaligned(at, *registers.add(rt as usize));
                ptr::write_unaligned(at.add(1), *registers.add(rt2 as usize));
            }
        }
        Instruction::VectorTransfer { load, size, first, count, rn, offset, writeback, decrement } => {
            let base = if rn == 15 { operand_pc & !3 } else { *registers.add(rn as usize) };
            let address = base.wrapping_add(offset);
            let Some(pointer) = host(tlb, address, if load { 0 } else { 1 }, mmu, size * count) else { return false };
            for index in 0..count {
                let at = pointer.add((index * size) as usize);
                let register = (registers as *mut u8).add(VECTOR + ((first + index) * size) as usize);
                if load { ptr::copy_nonoverlapping(at, register, size as usize); } else { ptr::copy_nonoverlapping(register, at, size as usize); }
            }
            if writeback {
                *registers.add(rn as usize) = if decrement { base.wrapping_sub(size * count) } else { base.wrapping_add(size * count) };
            }
        }
        _ => return false,
    }
    true
}


/// element `index` of `bits` bits of the vector that starts at d register `d` (a q register spans d and d + 1)
unsafe fn element(registers: *mut u32, d: u32, index: u32, bits: u32) -> u64 {
    let at = (registers as *const u8).add(VECTOR + d as usize * 8 + (index * bits / 8) as usize);
    match bits { 8 => *at as u64, 16 => ptr::read_unaligned(at as *const u16) as u64, 32 => ptr::read_unaligned(at as *const u32) as u64,
                 _ => ptr::read_unaligned(at as *const u64) }
}
unsafe fn set_element(registers: *mut u32, d: u32, index: u32, bits: u32, value: u64) {
    let at = (registers as *mut u8).add(VECTOR + d as usize * 8 + (index * bits / 8) as usize);
    match bits { 8 => *at = value as u8, 16 => ptr::write_unaligned(at as *mut u16, value as u16),
                 32 => ptr::write_unaligned(at as *mut u32, value as u32), _ => ptr::write_unaligned(at as *mut u64, value) }
}
/// `value`, the low `bits` of it, as a signed number
fn signed(value: u64, bits: u32) -> i128 { if bits == 64 { value as i64 as i128 } else { ((value << (64 - bits)) as i64 >> (64 - bits)) as i128 } }
/// `value` saturated to `bits`, signed or not, and whether it saturated
fn saturate(value: i128, bits: u32, unsigned: bool) -> (u64, bool) {
    let (low, high) = if unsigned { (0i128, (1i128 << bits) - 1) } else { (-(1i128 << (bits - 1)), (1i128 << (bits - 1)) - 1) };
    let clamped = value.clamp(low, high);
    (clamped as u64 & if bits == 64 { u64::MAX } else { (1u64 << bits) - 1 }, clamped != value)
}
unsafe fn set_saturated(registers: *mut u32) {
    let fpscr = (registers as *mut u8).add(320) as *mut u32;
    ptr::write(fpscr, ptr::read(fpscr) | 1 << 27);
}

/// the advanced simd forms decoded as `Instruction::NeonExtra`, false where the swift interpreter has to run it
pub(crate) unsafe fn neon_extra(tlb: &mut Tlb, registers: *mut u32, word: u32, mmu: bool) -> bool {
    let vd = (word >> 12) & 15 | (word >> 18) & 16;
    let vn = (word >> 16) & 15 | (word >> 3) & 16;
    let vm = word & 15 | (word >> 1) & 16;
    let unsigned = word & (1 << 24) != 0;
    let mut saturated = false;
    if word >> 25 == 0x79 && word & 0xfe80_0fd0 == 0xf280_0a10 && matches!((word >> 19) & 7, 1 | 2 | 4) {
        // vshll and vmovl: each element of dm widened and shifted left into qd
        let imm6 = (word >> 16) & 63;
        let bits = if imm6 & 32 != 0 { 32 } else if imm6 & 16 != 0 { 16 } else { 8 };
        let shift = imm6 - bits;
        if vd & 1 != 0 { return false; }
        let source = get_d(registers, vm);
        for i in 0..64 / bits {
            let v = (source >> (i * bits)) & ((1u64 << bits) - 1);
            let wide = if unsigned { v } else { signed(v, bits) as u64 };
            set_element(registers, vd, i, bits * 2, wide << shift);
        }
        return true;
    }
    if word >> 25 == 0x79 && word & 0xfe80_0e90 == 0xf280_0810 && (word >> 19) & 7 != 0 {
        // vshrn, vrshrn, vqshrun, vqrshrun, vqshrn and vqrshrn: the elements of qm shifted right into half as wide ones in dd
        let imm6 = (word >> 16) & 63;
        let bits = if imm6 & 32 != 0 { 32 } else if imm6 & 16 != 0 { 16 } else { 8 };
        let shift = 2 * bits - imm6;
        let round = word & 0x40 != 0;
        let saturating_op = word & 0x100 != 0;
        if vm & 1 != 0 { return false; }
        let mut result = 0u64;
        for i in 0..64 / bits {
            let v = element(registers, vm, i, bits * 2);
            let wide: i128 = if !saturating_op && !unsigned || saturating_op && unsigned { v as i128 } else { signed(v, bits * 2) };
            let rounded = if round { wide + (1i128 << (shift - 1)) } else { wide };
            let shifted = rounded >> shift;
            let narrow = if !saturating_op && !unsigned { shifted as u64 & ((1u64 << bits) - 1) } else {
                let (value, clamped) = saturate(shifted, bits, unsigned || !saturating_op);
                saturated |= clamped;
                value
            };
            result |= narrow << (i * bits);
        }
        set_d(registers, vd, result);
        if saturated { set_saturated(registers); }
        return true;
    }
    if word & 0xffb3_0f10 == 0xf3b2_0200 && (word >> 18) & 3 != 3 {
        // vmovn, vqmovun, vqmovn: the elements of qm narrowed into dd
        let bits = 8 << ((word >> 18) & 3);
        let op = (word >> 6) & 3;
        if vm & 1 != 0 { return false; }
        let mut result = 0u64;
        for i in 0..64 / bits {
            let v = element(registers, vm, i, bits * 2);
            let narrow = match op {
                0 => v & ((1u64 << bits) - 1),
                1 => { let (x, c) = saturate(signed(v, bits * 2), bits, true); saturated |= c; x }
                2 => { let (x, c) = saturate(signed(v, bits * 2), bits, false); saturated |= c; x }
                _ => { let (x, c) = saturate(v as i128, bits, true); saturated |= c; x }
            };
            result |= narrow << (i * bits);
        }
        set_d(registers, vd, result);
        if saturated { set_saturated(registers); }
        return true;
    }
    if word >> 25 == 0x79 && word & 0xfe80_0050 == 0xf280_0000 && (word >> 20) & 3 != 3 && matches!((word >> 8) & 15, 0 | 1 | 2 | 3 | 8 | 10 | 12) {
        // vaddl, vaddw, vsubl, vsubw, vmlal, vmlsl and vmull: dn (qn for the w forms) and dm into the double width qd
        let bits = 8 << ((word >> 20) & 3);
        let a = (word >> 8) & 15;
        let wide_n = a == 1 || a == 3;
        if vd & 1 != 0 || wide_n && vn & 1 != 0 { return false; }
        let extend = |v: u64| -> i128 { if unsigned { v as i128 } else { signed(v, bits) } };
        let mut out = [0u64; 8];
        let count = 64 / bits;
        for i in 0..count {
            let n = if wide_n { let v = element(registers, vn, i, bits * 2); if unsigned { v as i128 } else { signed(v, bits * 2) } }
                    else { extend(element(registers, vn, i, bits)) };
            let m = extend(element(registers, vm, i, bits));
            let accumulator = element(registers, vd, i, bits * 2) as i128;
            let value = match a { 0 | 1 => n + m, 2 | 3 => n - m, 8 => accumulator + n * m, 10 => accumulator - n * m, _ => n * m };
            out[i as usize] = value as u64;
        }
        for i in 0..count { set_element(registers, vd, i, bits * 2, out[i as usize]); }
        return true;
    }
    if word & 0xff80_0f50 == 0xf200_0b10 && (word >> 20) & 3 != 3 {
        // vpadd of integers: the pairs of dn, then of dm
        let bits = 8 << ((word >> 20) & 3);
        let (n, m) = (get_d(registers, vn), get_d(registers, vm));
        let half = 32 / bits;
        let mask = if bits == 64 { u64::MAX } else { (1u64 << bits) - 1 };
        let mut result = 0u64;
        for i in 0..half {
            let pair = |v: u64| ((v >> (2 * i * bits)) & mask).wrapping_add((v >> ((2 * i + 1) * bits)) & mask) & mask;
            result |= pair(n) << (i * bits) | pair(m) << ((i + half) * bits);
        }
        set_d(registers, vd, result);
        return true;
    }
    if word & 0xffb3_0b10 == 0xf3b0_0200 && (word >> 18) & 3 != 3 {
        // vpaddl and vpadal: pairs of elements added into elements twice as wide
        let bits = 8 << ((word >> 18) & 3);
        let is_unsigned = word & 0x80 != 0;
        let accumulate = word & 0x400 != 0;
        let quad = word & 0x40 != 0;
        if quad && (vd | vm) & 1 != 0 { return false; }
        let registers_count = if quad { 2 } else { 1 };
        let pairs = 32 / bits * registers_count;
        let mut out = [0u64; 16];
        for i in 0..pairs {
            let x = element(registers, vm, 2 * i, bits);
            let y = element(registers, vm, 2 * i + 1, bits);
            let sum = if is_unsigned { x as i128 + y as i128 } else { signed(x, bits) + signed(y, bits) };
            let base = if accumulate { element(registers, vd, i, bits * 2) as i128 } else { 0 };
            out[i as usize] = (sum + base) as u64;
        }
        for i in 0..pairs { set_element(registers, vd, i, bits * 2, out[i as usize]); }
        return true;
    }
    if word & 0xff90_0000 == 0xf400_0000 {
        // vld2, vld3 and vld4 (and their stores) of whole registers: structures of `members` elements, interleaved in memory
        let load = word & (1 << 21) != 0;
        let (rn, rm) = ((word >> 16) & 15, word & 15);
        let bits = 8 << ((word >> 6) & 3);
        if bits == 64 || rn == 15 { return false; }
        let (members, step, span) = match (word >> 8) & 15 { 8 => (2, 1, 1), 9 => (2, 2, 1), 3 => (2, 2, 2), 4 => (3, 1, 1), 5 => (3, 2, 1),
                                                           0 => (4, 1, 1), 1 => (4, 2, 1), _ => return false };
        // span: registers per member (2 for the four-register vld2, whose members are q registers)
        if vd + (members - 1) * step + span > 32 { return false; }
        let per_register = 64 / bits;
        let total = members * span * 8;
        let address = *registers.add(rn as usize);
        let Some(pointer) = host(tlb, address, if load { 0 } else { 1 }, mmu, total) else { return false };
        for i in 0..per_register * span {
            for member in 0..members {
                let register = vd + member * step + i / per_register;
                let lane = i % per_register;
                let at = pointer.add(((i * members + member) * bits / 8) as usize);
                if load {
                    let v = match bits { 8 => *at as u64, 16 => u16::from_le(ptr::read_unaligned(at as *const u16)) as u64,
                                         _ => u32::from_le(ptr::read_unaligned(at as *const u32)) as u64 };
                    set_element(registers, register, lane, bits, v);
                } else {
                    let v = element(registers, register, lane, bits);
                    match bits { 8 => *at = v as u8, 16 => ptr::write_unaligned(at as *mut u16, (v as u16).to_le()),
                                 _ => ptr::write_unaligned(at as *mut u32, (v as u32).to_le()) }
                }
            }
        }
        if rm == 13 { *registers.add(rn as usize) = address.wrapping_add(total); }
        else if rm != 15 { *registers.add(rn as usize) = address.wrapping_add(*registers.add(rm as usize)); }
        return true;
    }
    if word & 0xff90_0000 == 0xf480_0000 {
        // vld1 to vld4 of one lane or to all lanes, vst1 to vst4 of one lane
        let load = word & (1 << 21) != 0;
        let (rn, rm) = ((word >> 16) & 15, word & 15);
        let members = ((word >> 8) & 3) + 1;
        let size = (word >> 10) & 3;
        if rn == 15 { return false; }
        let address = *registers.add(rn as usize);
        let read = |at: *const u8, bits: u32| -> u64 { match bits { 8 => *at as u64,
            16 => u16::from_le(ptr::read_unaligned(at as *const u16)) as u64, _ => u32::from_le(ptr::read_unaligned(at as *const u32)) as u64 } };
        let total;
        if size == 3 {
            // to all lanes
            if !load { return false; }
            let bits = 8 << ((word >> 6) & 3);
            if bits == 64 { return false; }
            let t = (word >> 5) & 1;
            let (step, copies) = if members == 1 { (1, t + 1) } else { (t + 1, 1) };
            if vd + (members - 1) * step + copies > 32 { return false; }
            total = members * bits / 8;
            let Some(pointer) = host(tlb, address, 0, mmu, total) else { return false };
            for member in 0..members {
                let v = read(pointer.add((member * bits / 8) as usize), bits);
                let value = lanes(0, 0, bits, |_, _| v);
                for copy in 0..copies { set_d(registers, vd + member * step + copy, value); }
            }
        } else {
            let bits = 8 << size;
            let index_align = (word >> 4) & 15;
            let index = index_align >> (size + 1);
            let step = match size { 0 => 1, 1 => if index_align & 2 != 0 { 2 } else { 1 }, _ => if index_align & 4 != 0 { 2 } else { 1 } };
            if vd + (members - 1) * step > 31 { return false; }
            total = members * bits / 8;
            let Some(pointer) = host(tlb, address, if load { 0 } else { 1 }, mmu, total) else { return false };
            for member in 0..members {
                let at = pointer.add((member * bits / 8) as usize);
                let register = vd + member * step;
                if load { set_element(registers, register, index, bits, read(at, bits)); } else {
                    let v = element(registers, register, index, bits);
                    match bits { 8 => *at = v as u8, 16 => ptr::write_unaligned(at as *mut u16, (v as u16).to_le()),
                                 _ => ptr::write_unaligned(at as *mut u32, (v as u32).to_le()) }
                }
            }
        }
        if rm == 13 { *registers.add(rn as usize) = address.wrapping_add(total); }
        else if rm != 15 { *registers.add(rn as usize) = address.wrapping_add(*registers.add(rm as usize)); }
        return true;
    }
    let quad = word & 0x40 != 0;
    if word >> 25 == 0x79 && word & (1 << 23) == 0 && (word >> 20) & 1 == 0 && matches!((word >> 8) & 15, 13 | 15) {
        // the single precision vector arithmetic: always flush to zero and the default nan
        let a = (word >> 8) & 15;
        let b = word & 0x10 != 0;
        let high = word & (1 << 21) != 0;
        let op = match (a, b, unsigned, high) {
            (13, false, false, false) => 0, (13, false, false, true) => 1, (13, false, true, false) => 2, (13, false, true, true) => 3,
            (13, true, false, false) => 4, (13, true, false, true) => 5, (13, true, true, false) => 6,
            (15, false, false, false) => 7, (15, false, false, true) => 8, _ => return false,
        };
        if op == 2 && quad { return false; }
        if quad && (vd | vn | vm) & 1 != 0 { return false; }
        let count = if quad { 4 } else { 2 };
        let mut out = [0u32; 4];
        for i in 0..count {
            let x = flush32(f32::from_bits(element(registers, vn, i, 32) as u32));
            let y = flush32(f32::from_bits(element(registers, vm, i, 32) as u32));
            let acc = flush32(f32::from_bits(element(registers, vd, i, 32) as u32));
            let value = match op {
                0 => x + y, 1 => x - y, 3 => (x - y).abs(), 4 => acc + flush32(x * y), 5 => acc - flush32(x * y), 6 => x * y,
                7 => if x.is_nan() || y.is_nan() { f32::NAN } else if x == y && x == 0.0 { if x.is_sign_negative() { y } else { x } } else { x.max(y) },
                8 => if x.is_nan() || y.is_nan() { f32::NAN } else if x == y && x == 0.0 { if x.is_sign_negative() { x } else { y } } else { x.min(y) },
                _ => {
                    // vpadd: the pair of dn, then the pair of dm
                    let source = if i == 0 { vn } else { vm };
                    flush32(f32::from_bits(element(registers, source, 0, 32) as u32)) + flush32(f32::from_bits(element(registers, source, 1, 32) as u32))
                }
            };
            out[i as usize] = standard32(value);
        }
        for i in 0..count { set_element(registers, vd, i, 32, out[i as usize] as u64); }
        return true;
    }
    if word & 0xffb0_0c10 == 0xf3b0_0800 {
        // vtbl and vtbx: bytes of the table of `length` registers from dn, indexed by dm
        let length = ((word >> 8) & 3) + 1;
        let extension = word & 0x40 != 0;
        if vn + length > 32 { return false; }
        let indices = get_d(registers, vm);
        let previous = get_d(registers, vd);
        let mut result = 0u64;
        for i in 0..8 {
            let index = (indices >> (i * 8)) & 255;
            let byte = if index < (length * 8) as u64 { element(registers, vn + (index / 8) as u32, (index % 8) as u32, 8) }
                       else if extension { (previous >> (i * 8)) & 255 } else { 0 };
            result |= byte << (i * 8);
        }
        set_d(registers, vd, result);
        return true;
    }
    if word & 0xffb0_0f90 == 0xf3b0_0c00 {
        // vdup of a scalar: imm4 picks the size and the element of dm
        let imm4 = (word >> 16) & 15;
        let (bits, index) = if imm4 & 1 != 0 { (8, imm4 >> 1) } else if imm4 & 2 != 0 { (16, imm4 >> 2) } else if imm4 & 4 != 0 { (32, imm4 >> 3) } else { return false };
        if quad && vd & 1 != 0 { return false; }
        let v = element(registers, vm, index, bits);
        let value = lanes(0, 0, bits, |_, _| v);
        set_d(registers, vd, value);
        if quad { set_d(registers, vd + 1, value); }
        return true;
    }
    false
}

/// a denormal flushed to a zero of its sign
fn flush32(x: f32) -> f32 { if x.is_subnormal() { if x.is_sign_negative() { -0.0 } else { 0.0 } } else { x } }
fn flush64(x: f64) -> f64 { if x.is_subnormal() { if x.is_sign_negative() { -0.0 } else { 0.0 } } else { x } }
/// the bits of a result in the advanced simd's standard mode: flushed, with the default nan
fn standard32(x: f32) -> u32 { if x.is_nan() { 0x7fc0_0000 } else { flush32(x).to_bits() } }

/// the vfp data processing forms decoded as `Instruction::VfpExtra`, under the fpscr's modes, false for the swift interpreter:
/// short vectors, rounding other than to nearest, the fixed point and half precision conversions
pub(crate) unsafe fn vfp_extra(registers: *mut u32, word: u32) -> bool {
    let fpscr_at = (registers as *mut u8).add(320) as *mut u32;
    let fpscr = ptr::read(fpscr_at);
    // short vectors (len, stride) and directed rounding are left to swift
    if fpscr & 0x0037_0000 != 0 || fpscr & 0x00c0_0000 != 0 { return false; }
    let flush = fpscr & (1 << 24) != 0;
    let default_nan = fpscr & (1 << 25) != 0;
    let double = word & 0x100 != 0;
    let (d, n, m) = if double {
        ((word >> 12) & 15 | (word >> 18) & 16, (word >> 16) & 15 | (word >> 3) & 16, word & 15 | (word >> 1) & 16)
    } else {
        (((word >> 12) & 15) << 1 | (word >> 22) & 1, ((word >> 16) & 15) << 1 | (word >> 7) & 1, (word & 15) << 1 | (word >> 5) & 1)
    };
    let single_at = |r: u32| (registers as *mut u8).add(VECTOR + r as usize * 4) as *mut u32;
    let get = |r: u32| -> f64 {
        if double { let v = f64::from_bits(get_d(registers, r)); if flush { flush64(v) } else { v } }
        else { let v = f32::from_bits(ptr::read_unaligned(single_at(r))); (if flush { flush32(v) } else { v }) as f64 }
    };
    // a result rounded to the register's precision, flushed and with the default nan as the modes say
    let put = |r: u32, v: f64| {
        if double {
            let x = if v.is_nan() && default_nan { f64::from_bits(0x7ff8_0000_0000_0000) } else if flush { flush64(v) } else { v };
            set_d(registers, r, x.to_bits());
        } else {
            let y = v as f32;
            let bits = if y.is_nan() && default_nan { 0x7fc0_0000 } else if flush { flush32(y).to_bits() } else { y.to_bits() };
            ptr::write_unaligned(single_at(r), bits);
        }
    };
    let opc1 = (word >> 20) & 0xb;
    let negate_bit = word & 0x40 != 0;
    // single precision arithmetic is done in f64 and rounded once: exact for products and sums of two f32
    let round = |v: f64| if double { v } else { v as f32 as f64 };
    match opc1 {
        0 | 1 => {
            // vmla, vmls, vnmla, vnmls: the product rounded, then the sum
            let product = round(get(n) * get(m));
            let product = if double { if flush { flush64(product) } else { product } } else { if flush { flush32(product as f32) as f64 } else { product } };
            let product = if negate_bit { -product } else { product };
            let acc = get(d);
            put(d, if opc1 == 0 { acc + product } else { -acc + product });
        }
        2 => { let p = round(get(n) * get(m)); put(d, if negate_bit { -p } else { p }); }
        3 => put(d, if negate_bit { get(n) - get(m) } else { get(n) + get(m) }),
        8 if !negate_bit => put(d, get(n) / get(m)),
        11 => {
            let opc2 = (word >> 16) & 15;
            let op3 = (word >> 6) & 3;
            if op3 & 1 == 0 { return false; } // vmov of an immediate
            match (opc2, op3) {
                (0, 1) => { if double { set_d(registers, d, get_d(registers, m)); } else { ptr::write_unaligned(single_at(d), ptr::read_unaligned(single_at(m))); } }
                (0, 3) => { if double { set_d(registers, d, get_d(registers, m) & !(1 << 63)); } else { ptr::write_unaligned(single_at(d), ptr::read_unaligned(single_at(m)) & !(1 << 31)); } }
                (1, 1) => { if double { set_d(registers, d, get_d(registers, m) ^ 1 << 63); } else { ptr::write_unaligned(single_at(d), ptr::read_unaligned(single_at(m)) ^ 1 << 31); } }
                (4, _) | (5, _) => {
                    let x = get(d);
                    let y = if opc2 == 5 { 0.0 } else { get(m) };
                    let flags = if x.is_nan() || y.is_nan() { 0x3 } else if x == y { 0x6 } else if x < y { 0x8 } else { 0x2 };
                    ptr::write(fpscr_at, (ptr::read(fpscr_at) & 0x0fff_ffff) | flags << 28);
                }
                (7, 3) => {
                    // vcvt between double and single: d's precision is the other one
                    if double {
                        let s = (((word >> 12) & 15) << 1 | (word >> 22) & 1) as u32;
                        let v = f64::from_bits(get_d(registers, m));
                        let v = if flush { flush64(v) } else { v };
                        let y = v as f32;
                        let bits = if y.is_nan() && default_nan { 0x7fc0_0000 } else if flush { flush32(y).to_bits() } else { y.to_bits() };
                        ptr::write_unaligned(single_at(s), bits);
                    } else {
                        let dd = (word >> 12) & 15 | (word >> 18) & 16;
                        let v = f32::from_bits(ptr::read_unaligned(single_at(m)));
                        let v = (if flush { flush32(v) } else { v }) as f64;
                        let x = if v.is_nan() && default_nan { f64::from_bits(0x7ff8_0000_0000_0000) } else { v };
                        set_d(registers, dd, x.to_bits());
                    }
                }
                (8, _) => {
                    // an integer in the s register m to a float in d
                    let sm = (word & 15) << 1 | (word >> 5) & 1;
                    let bits = ptr::read_unaligned(single_at(sm));
                    let v = if word & 0x80 != 0 { bits as i32 as f64 } else { bits as f64 };
                    put(d, round(v));
                }
                (12, _) | (13, _) => {
                    // a float to an integer in the s register d, toward zero or (bit 7 clear) to nearest
                    let sd = ((word >> 12) & 15) << 1 | (word >> 22) & 1;
                    let v = get(m);
                    // `as` truncates toward zero and saturates, nan to 0; to nearest, ties to even, from there
                    let mut whole = v as i64;
                    if word & 0x80 == 0 && !v.is_nan() && v.abs() < 4.0e18 {
                        let fraction = v - whole as f64;
                        if fraction > 0.5 || fraction == 0.5 && whole & 1 != 0 { whole += 1; }
                        if fraction < -0.5 || fraction == -0.5 && whole & 1 != 0 { whole -= 1; }
                    }
                    let result = if opc2 == 13 { whole.clamp(i32::MIN as i64, i32::MAX as i64) as i32 as u32 }
                                 else { whole.clamp(0, u32::MAX as i64) as u32 };
                    ptr::write_unaligned(single_at(sd), result);
                }
                _ => return false,
            }
        }
        _ => return false,
    }
    true
}

#[cfg(test)]
mod neon_extra_tests {
    use super::*;

    struct Fixture { regs: Vec<u32>, ram: Vec<u8>, tlb: Tlb }
    impl Fixture {
        fn new() -> Box<Fixture> {
            let mut f = Box::new(Fixture { regs: vec![0; 128], ram: vec![0; 8192], tlb: unsafe { core::mem::zeroed() } });
            f.tlb.ram = f.ram.as_mut_ptr();
            f.tlb.ram_base = 0x1000_0000;
            f.tlb.ram_length = 8192;
            f
        }
        fn d(&mut self, d: u32) -> u64 { unsafe { get_d(self.regs.as_mut_ptr(), d) } }
        fn set(&mut self, d: u32, v: u64) { unsafe { set_d(self.regs.as_mut_ptr(), d, v) } }
        fn run(&mut self, word: u32) {
            assert!(crate::cpu::decode_arm(word, 0).map(|(i, _)| matches!(i, Instruction::NeonExtra { .. })).unwrap_or(false), "{word:08x} decodes");
            assert!(unsafe { neon_extra(&mut self.tlb, self.regs.as_mut_ptr(), word, false) }, "{word:08x} runs");
        }
        fn qc(&self) -> bool { self.regs[80] & 1 << 27 != 0 }
    }

    #[test]
    fn extract_across_overlapping_registers() {
        let mut f = Fixture::new();
        let data: Vec<u8> = (0..32).collect();
        for bytes in 0..16 {
            for (index, chunk) in data.chunks_exact(8).enumerate() {
                f.set(index as u32, u64::from_le_bytes(chunk.try_into().unwrap()));
            }
            let op = Instruction::VectorExtract { bytes, d: 2, n: 0, m: 2, quad: true };
            assert!(unsafe { vector(&mut f.tlb, f.regs.as_mut_ptr(), op, 0, false) });
            let start = bytes as usize;
            assert_eq!(f.d(2).to_le_bytes(), data[start..start + 8]);
            assert_eq!(f.d(3).to_le_bytes(), data[start + 8..start + 16]);
        }
    }

    #[test]
    fn widening_and_narrowing() {
        let mut f = Fixture::new();
        f.set(16, 0x8001_7f02_ff03_0004);
        f.run(0xf3c8_0a30); // vmovl.u8 q8, d16
        assert_eq!((f.d(16), f.d(17)), (0x00ff_0003_0000_0004, 0x0080_0001_007f_0002));
        f.set(16, 0x8001_7f02_ff03_0004);
        f.run(0xf2c8_0a30); // vmovl.s8 q8, d16
        assert_eq!((f.d(16), f.d(17)), (0xffff_0003_0000_0004, 0xff80_0001_007f_0002));

        f.set(16, 0xffff_fffb_0001_0000);
        f.set(17, 0x0000_c000_4000_0000);
        f.run(0xf3d2_0830); // vqshrun.s32 d16, q8, #14
        assert_eq!(f.d(16), 0x0003_ffff_0000_0004);
        assert!(f.qc());

        f.regs[80] = 0;
        f.set(16, 0xffff_00ff_0100_0012);
        f.set(17, 0x0001_0101_0080_0000);
        f.run(0xf3f2_02e0); // vqmovn.u16 d16, q8
        assert_eq!(f.d(16), 0x01ff_8000_ffff_ff12);
        assert!(f.qc());

        f.set(24, 0xdead_beef_1234_5678);
        f.set(25, 0xffff_0002_0000_0001);
        f.run(0xf3f6_8228); // vmovn.i32 d24, q12
        assert_eq!(f.d(24), 0x0002_0001_beef_5678);
    }

    #[test]
    fn long_and_pairwise() {
        let mut f = Fixture::new();
        f.set(16, 0x8000_012c_fffe_0001); // 1, -2, 300, -32768
        f.set(22, 0x0002_fffb_0004_0003); // 3, 4, -5, 2
        f.set(24, 20 << 32 | 10);
        f.set(25, 40 << 32 | 30);
        f.run(0xf2d0_88a6); // vmlal.s16 q12, d16, d22
        assert_eq!((f.d(24), f.d(25)), (0x0000_000c_0000_000d, 0xffff_0028_ffff_fa42));

        f.set(16, 2 << 32 | 1);
        f.set(17, 0xffff_ffff_0000_0003);
        f.run(0xf260_0bb1); // vpadd.i32 d16, d16, d17
        assert_eq!(f.d(16), 0x0000_0002_0000_0003);

        f.set(17, 0x0000_0002_7fff_ffff);
        f.run(0xf3f8_1221); // vpaddl.s32 d17, d17
        assert_eq!(f.d(17), 0x8000_0001);
    }

    fn s(f: &mut Fixture, r: u32) -> f32 { f32::from_bits(f.regs[16 + r as usize]) }
    fn set_s(f: &mut Fixture, r: u32, v: f32) { f.regs[16 + r as usize] = v.to_bits(); }
    fn vfp(f: &mut Fixture, word: u32) {
        assert!(crate::cpu::decode_arm(word, 0).map(|(i, _)| matches!(i, Instruction::VfpExtra { .. })).unwrap_or(false), "{word:08x} decodes");
        assert!(unsafe { vfp_extra(f.regs.as_mut_ptr(), word) }, "{word:08x} runs");
    }

    #[test]
    fn vfp_arithmetic() {
        let mut f = Fixture::new();
        set_s(&mut f, 1, 1.5); set_s(&mut f, 2, -0.25);
        vfp(&mut f, 0xee30_0a81); // vadd.f32 s0, s1, s2
        assert_eq!(s(&mut f, 0), 1.25);
        f.set(1, 3.0f64.to_bits()); f.set(2, 0.1f64.to_bits());
        vfp(&mut f, 0xee21_0b02); // vmul.f64 d0, d1, d2
        assert_eq!(f64::from_bits(f.d(0)), 3.0 * 0.1);
        set_s(&mut f, 0, 2.0); set_s(&mut f, 1, 3.0);
        vfp(&mut f, 0xeeb4_0a60); // vcmp.f32 s0, s1
        assert_eq!(f.regs[80] >> 28, 0x8);
        set_s(&mut f, 1, -7.9);
        vfp(&mut f, 0xeebd_0ae0); // vcvt.s32.f32 s0, s1
        assert_eq!(f.regs[16], -7i32 as u32);
        f.regs[17] = -12i32 as u32;
        vfp(&mut f, 0xeeb8_0ae0); // vcvt.f32.s32 s0, s1
        assert_eq!(s(&mut f, 0), -12.0);
        set_s(&mut f, 0, 10.0); set_s(&mut f, 1, 2.0); set_s(&mut f, 2, 3.0);
        vfp(&mut f, 0xee10_0ac1); // vnmla.f32 s0, s1, s2: -10 - 6
        assert_eq!(s(&mut f, 0), -16.0);
        set_s(&mut f, 0, 10.0);
        vfp(&mut f, 0xee10_0a81); // vnmls.f32 s0, s1, s2: -10 + 6
        assert_eq!(s(&mut f, 0), -4.0);
        // 1/3 rounds as single precision
        set_s(&mut f, 1, 1.0); set_s(&mut f, 2, 3.0);
        vfp(&mut f, 0xee80_0a81); // vdiv.f32 s0, s1, s2
        assert_eq!(s(&mut f, 0), 1.0f32 / 3.0f32);
    }

    #[test]
    fn float_vectors_tables_and_scalars() {
        let mut f = Fixture::new();
        let pack = |a: f32, b: f32| (b.to_bits() as u64) << 32 | a.to_bits() as u64;
        f.set(2, pack(1.0, 2.0)); f.set(3, pack(3.0, 4.0)); f.set(4, pack(0.5, 0.25)); f.set(5, pack(-1.0, 1e-40));
        f.run(0xf202_0d44); // vadd.f32 q0, q1, q2
        assert_eq!((f.d(0), f.d(1)), (pack(1.5, 2.25), pack(2.0, 4.0)));
        f.set(1, pack(2.0, 3.0)); f.set(2, pack(4.0, -0.5));
        f.run(0xf301_0d12); // vmul.f32 d0, d1, d2
        assert_eq!(f.d(0), pack(8.0, -1.5));
        f.set(1, 0x0706_0504_0302_0100); f.set(2, 0x0f0e_0d0c_0b0a_0908); f.set(3, 0x2000_0f01_0800_0710);
        f.run(0xf3b1_0903); // vtbl.8 d0, {d1, d2}, d3
        assert_eq!(f.d(0), u64::from_le_bytes([0, 7, 0, 8, 1, 15, 0, 0]));
        f.set(1, 0xaaaa_bbbb_cccc_dddd);
        f.run(0xf3bc_0c41); // vdup.32 q0, d1[1]
        assert_eq!((f.d(0), f.d(1)), (0xaaaa_bbbb_aaaa_bbbb, 0xaaaa_bbbb_aaaa_bbbb));
    }

    #[test]
    fn interleaved_loads_and_stores() {
        let mut f = Fixture::new();
        for i in 0..64 { f.ram[i] = i as u8; }
        f.regs[9] = 0x1000_0000;
        f.run(0xf469_050d); // vld3.8 {d16, d18, d20}, [r9]!
        assert_eq!(f.d(16), u64::from_le_bytes([0, 3, 6, 9, 12, 15, 18, 21]));
        assert_eq!(f.d(18), u64::from_le_bytes([1, 4, 7, 10, 13, 16, 19, 22]));
        assert_eq!(f.d(20), u64::from_le_bytes([2, 5, 8, 11, 14, 17, 20, 23]));
        assert_eq!(f.regs[9], 0x1000_0018);

        f.set(16, 0); f.set(17, 0); f.set(18, 0);
        f.regs[9] = 0x1000_0004;
        f.run(0xf4e9_024d); // vld3.8 {d16[2], d17[2], d18[2]}, [r9]!
        assert_eq!((f.d(16), f.d(17), f.d(18)), (4 << 16, 5 << 16, 6 << 16));
        assert_eq!(f.regs[9], 0x1000_0007);

        f.set(16, 0xcafe_f00d_1234_5678);
        f.regs[6] = 0x1000_0100;
        f.run(0xf4c6_088d); // vst1.32 {d16[1]}, [r6]!
        assert_eq!(&f.ram[0x100..0x104], &0xcafe_f00du32.to_le_bytes());
        assert_eq!(f.regs[6], 0x1000_0104);
    }
}

#[cfg(test)]
mod tlb_maintenance_tests {
    use super::*;

    /// a page invalidation clears the page's slot under each used asid in all six banks, and nothing else
    #[test]
    fn page_invalidation_clears_every_bank_of_each_used_asid() {
        const ENTRIES: usize = 8192;
        let mut tags = vec![0u32; 6 * ENTRIES];
        let mut used = [0u64; 4];
        let mut tlb: Tlb = unsafe { core::mem::zeroed() };
        tlb.entries = ENTRIES as u32;
        tlb.all_tags = tags.as_mut_ptr();
        tlb.used_asids = used.as_mut_ptr();
        let slot = |page: u32, asid: u32| (((page >> 12) ^ (asid.wrapping_mul(0x9E37_79B1) >> 20)) as usize) & (ENTRIES - 1);
        let page = 0x4abc_d000;
        for asid in [3u32, 77, 200] {
            used[(asid >> 6) as usize] |= 1 << (asid & 63);
            for bank in 0..6 { tags[bank * ENTRIES + slot(page, asid)] = page | asid << 1 | 1; }
        }
        // another page in a slot of its own, and the page under an asid that is not marked used
        let other = 0x1000_0000;
        tags[slot(other, 3)] = other | 3 << 1 | 1;
        tags[2 * ENTRIES + slot(page, 9)] = page | 9 << 1 | 1;
        assert!(unsafe { invalidate_page(&mut tlb, page) });
        for asid in [3u32, 77, 200] {
            for bank in 0..6 { assert_eq!(tags[bank * ENTRIES + slot(page, asid)], 0); }
        }
        assert_eq!(tags[slot(other, 3)], other | 3 << 1 | 1);
        assert_eq!(tags[2 * ENTRIES + slot(page, 9)], page | 9 << 1 | 1);
        assert_eq!(tlb.invalidated, 1);
        tlb.all_tags = core::ptr::null_mut();
        assert!(!unsafe { invalidate_page(&mut tlb, page) });
    }
}

#[cfg(test)]
mod exception_tests {
    use super::*;

    const RAM: u32 = 0x8000_0000;

    struct Machine { context: Vec<u64>, block: Vec<u32>, ram: Vec<u8>, tags: Vec<u32>, used: [u64; 4], tlb: Box<Tlb> }

    impl Machine {
        fn new(code: &[u8], at: u32, thumb: bool, cpsr: u32) -> Box<Machine> {
            let mut m = Box::new(Machine { context: vec![0; 32], block: vec![0; 256], ram: vec![0; 0x4000], tags: vec![0; 6 * 16],
                used: [0; 4], tlb: Box::new(unsafe { core::mem::zeroed() }) });
            m.ram[(at - RAM) as usize..(at - RAM) as usize + code.len()].copy_from_slice(code);
            m.tlb.ram = m.ram.as_mut_ptr(); m.tlb.ram_base = RAM; m.tlb.ram_length = m.ram.len() as u32; m.tlb.entries = 16;
            m.tlb.all_tags = m.tags.as_mut_ptr(); m.tlb.used_asids = m.used.as_mut_ptr(); m.tlb.vectors = 0xffff_0000;
            let context = m.context.as_mut_ptr() as *mut u8;
            unsafe {
                ptr::write(context as *mut *mut u32, m.block.as_mut_ptr());
                ptr::write(context.add(0xc0) as *mut *mut Tlb, &mut *m.tlb);
                set(context, 8, cpsr & 0xf000_0000);
                set(context, 0x0c, thumb as u32);
                set(context, 0xb8, cpsr & 0x0fff_ffdf);
                ptr::write(context.add(0x18) as *mut u64, 1000);
            }
            m.block[15] = at;
            m
        }
        fn context(&mut self) -> *mut u8 { self.context.as_mut_ptr() as *mut u8 }
        fn get(&mut self, offset: usize) -> u32 { unsafe { get(self.context(), offset) } }
        fn word(&self, offset: usize) -> u32 { self.block[offset / 4] }
    }

    /// svc from user mode in thumb: svc mode, the user status in spsr_svc, lr the next instruction, the svc vector,
    /// irqs masked, arm state, and the user sp and lr banked
    #[test]
    fn supervisor_call_enters_svc_mode() {
        let mut m = Machine::new(&0xdf80u16.to_le_bytes(), RAM + 0x100, true, 0x6000_0010);
        m.block[13] = 0x1234; m.block[14] = 0x5678; m.block[12] = 3;
        // the svc bank's sp and lr, present
        m.block[(BANKED_SP + 19 * 4) / 4] = 0xc000_1000; m.block[(BANKED_LR + 19 * 4) / 4] = 0xdead;
        let context = m.context();
        assert_eq!(unsafe { brighton_interpret_try(context, RAM + 0x102) }, 1);
        assert_eq!(m.block[15], 0xffff_0008);
        assert_eq!(m.block[14], RAM + 0x102);
        assert_eq!(m.block[13], 0xc000_1000);
        assert_eq!(m.get(0xb8) & 0x3f, 0x13);
        assert_eq!(m.get(0xb8) & 0x80, 0x80);
        assert_eq!(m.get(0x0c), 0);
        assert_eq!(m.get(8), 0x6000_0000);
        assert_eq!(m.word(SAVED + 19 * 4), 0x6000_0030);
        assert_ne!(m.word(SAVED_PRESENT) & 1 << 19, 0);
        assert_eq!(m.word(BANKED_SP + 16 * 4), 0x1234);
        assert_eq!(m.word(BANKED_LR + 16 * 4), 0x5678);
    }

    /// the system call IOSAccommodations answers stays with the swift interpreter, and so does svc without vectors
    #[test]
    fn supervisor_call_declines() {
        let mut m = Machine::new(&0xef00_0080u32.to_le_bytes(), RAM + 0x100, false, 0x10);
        m.block[12] = 92; m.block[1] = 64;
        let context = m.context();
        assert_eq!(unsafe { brighton_interpret_try(context, RAM + 0x104) }, 2);
        m.block[1] = 4;
        m.tlb.all_tags = ptr::null_mut();
        assert_eq!(unsafe { brighton_interpret_try(context, RAM + 0x104) }, 2);
        m.tlb.all_tags = m.tags.as_mut_ptr();
        assert_eq!(unsafe { brighton_interpret_try(context, RAM + 0x104) }, 1);
        assert_eq!(m.block[15], 0xffff_0008);
    }

    /// srsia sp, #19 from irq mode: lr and spsr_irq to the svc stack, no writeback; srsdb sp!, #19 with it
    #[test]
    fn store_return_state() {
        for (word, writeback) in [(0xf8cd_0513u32, false), (0xf96d_0513, true)] {
            let mut m = Machine::new(&word.to_le_bytes(), RAM + 0x100, false, 0x0000_00d2);
            m.block[14] = 0xaaaa_0004;
            m.block[(SAVED + 18 * 4) / 4] = 0x2000_0010;
            m.block[(SAVED_PRESENT) / 4] = 1 << 18;
            m.block[(BANKED_SP + 19 * 4) / 4] = RAM + 0x2000;
            m.block[(BANK_PRESENT) / 4] = 1 << 19;
            let context = m.context();
            assert_eq!(unsafe { brighton_interpret_try(context, RAM + 0x104) }, 0, "{word:08x}");
            let at = if writeback { 0x2000 - 8 } else { 0x2000 } as usize;
            assert_eq!(u32::from_le_bytes(m.ram[at..at + 4].try_into().unwrap()), 0xaaaa_0004);
            assert_eq!(u32::from_le_bytes(m.ram[at + 4..at + 8].try_into().unwrap()), 0x2000_0010);
            assert_eq!(m.word(BANKED_SP + 19 * 4), if writeback { RAM + 0x2000 - 8 } else { RAM + 0x2000 });
        }
    }
}
