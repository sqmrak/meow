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
                // a thumb add or mov into pc stays in thumb
                if rd == 15 && !(8..=11).contains(&op) { next = value & !1; }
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
