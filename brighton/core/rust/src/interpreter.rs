//! the common in-place interpreter operates on the dbt context without a swift object lookup

use crate::cpu::{self, Instruction, Operand};
use crate::Tlb;
use core::{mem::MaybeUninit, ptr};

mod neon;
mod vfp;
#[cfg(all(windows, target_arch = "x86_64"))]
mod x64;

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

/// Decoding depends only on the virtual PC (for relative branches), the state and the fetched bytes.
/// Checking the bytes on every hit also covers aliased stores, remaps and code written by devices.
#[repr(C)]
struct CachedInst {
    pc: u32,
    word: u32,
    state: u8, // 0 empty, 1 ARM, 2 Thumb
    condition: u8,
    instruction: MaybeUninit<Instruction>,
}

const CACHE_ENTRIES: usize = 1 << 17;
type DecodeCache = [CachedInst; CACHE_ENTRIES];

#[repr(C)]
struct Storage {
    decode: DecodeCache,
    #[cfg(all(windows, target_arch = "x86_64"))]
    native: x64::Cache,
}

/// A batch ends whenever the execute mapping can change. Keep the current
/// page across instructions, but fetch its actual bytes each time.
struct Batch<'a> {
    cache: &'a mut DecodeCache,
    page: u32,
    host: *mut u8,
    timer: Timebase,
}

#[derive(Clone, Copy)]
struct Timebase {
    now: u64,
    base: u32,
    instructions_per_tick: u32,
}

/// A device refill installs a physical page and a null host pointer. Only
/// accept an exact read tag: a failed walk must still fault in Swift. Each
/// LDR sees its own tick, including the high/low/high rollover retry.
#[inline(never)]
unsafe fn counter(tlb: &Tlb, address: u32, timer: Timebase) -> Option<u32> {
    if timer.base == 0 || tlb.entries == 0 || tlb.tags[0].is_null() || tlb.pages[0].is_null() { return None; }
    let slot = (((address >> 12) ^ tlb.asid_mix) & (tlb.entries - 1)) as usize;
    if *tlb.tags[0].add(slot) != (address & !4095) | tlb.asid_tag { return None; }
    let physical = *tlb.pages[0].add(slot) | (address & 4095);
    let ticks = timer.now.checked_div(timer.instructions_per_tick as u64)?;
    match (physical & !0x8000_0000).wrapping_sub(timer.base) {
        0 => Some(ticks as u32),
        4 => Some((ticks >> 32) as u32),
        _ => None,
    }
}

#[no_mangle]
pub extern "C" fn brighton_interpreter_cache_size() -> u32 {
    core::mem::size_of::<Storage>() as u32
}

#[inline(always)]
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

#[inline(always)]
unsafe fn operand(registers: *mut u32, value: Operand, pc: u32, flags: u32) -> (u32, bool) {
    let carry = flags & (1 << 29) != 0;
    match value {
        Operand::Immediate(value, shifted_carry) => (value, shifted_carry.unwrap_or(carry)),
        Operand::Register(rm, kind, amount) => {
            let value = if rm == 15 { pc } else { *registers.add(rm as usize) };
            if kind | amount == 0 { (value, carry) } else { cpu::shifted(value, kind, amount, carry) }
        }
    }
}

#[inline(always)]
unsafe fn run(context: *mut u8, expected_next: u32, mut state: Option<&mut Batch<'_>>) -> Option<u32> {
    let registers = ptr::read(context as *const *mut u32);
    let tlb = ptr::read(context.add(0xc0) as *const *mut Tlb);
    let batch = state.is_some();
    let it = get(context, 0x60);
    if registers.is_null() || tlb.is_null() || !batch && it != 0 { return None; }
    let thumb = get(context, 0x0c) != 0;
    let pc = *registers.add(15);
    let system = get(context, 0xfc);
    let instruction_host = if let Some(fetch) = state.as_mut().filter(|_| system & 1 != 0) {
        let page = pc & !4095;
        if pc & 4095 > (if thumb { 4094 } else { 4092 }) { return None; }
        if fetch.page != page {
            fetch.host = host(&mut *tlb, page, 2, true, 4096)?;
            fetch.page = page;
        }
        fetch.host.add((pc & 4095) as usize)
    } else { host(&mut *tlb, pc, 2, system & 1 != 0, if thumb { 2 } else { 4 })? };
    let (word, size) = if thumb {
        let first = u16::from_le(ptr::read_unaligned(instruction_host as *const u16));
        if first >> 11 >= 0x1d {
            let second_host = if pc & 4095 <= 4092 && system & 1 != 0 {
                instruction_host.add(2)
            } else { host(&mut *tlb, pc.wrapping_add(2), 2, system & 1 != 0, 2)? };
            let second = u16::from_le(ptr::read_unaligned(second_host as *const u16));
            (first as u32 | (second as u32) << 16, 4)
        } else { (first as u32, 2) }
    } else {
        (u32::from_le(ptr::read_unaligned(instruction_host as *const u32)), 4)
    };
    let decode = || {
        if batch && size == 4 {
            let arm = if !thumb { word } else {
                let swapped = word.rotate_left(16);
                match word >> 8 & 255 {
                    0xef | 0xff => 0xf200_0000 | (swapped & 0x00ff_ffff) | (word & 0x1000) << 12,
                    0xf9 if word & 0x10 == 0 => 0xf400_0000 | (swapped & 0x00ff_ffff),
                    0xec..=0xee => swapped,
                    _ => 0,
                }
            };
            if (0xf2..=0xf4).contains(&(arm >> 24)) {
                return Some((Instruction::Vector { word: arm }, 14));
            }
            // Coprocessors 10/11. Keep the privileged enable/disable
            // registers with the normal system register path below.
            if arm >> 28 != 15 && (arm & 0x0e00_0e00 == 0x0c00_0a00 || arm & 0x0f00_0e00 == 0x0e00_0a00) &&
                arm & 0x0fef_0f10 != 0x0ee8_0a10 {
                return Some((Instruction::Vector { word: arm }, arm >> 28));
            }
        }
        if !thumb { cpu::decode_arm(word, pc) }
        else if size == 2 { cpu::decode_thumb(word as u16, pc) }
        else { cpu::decode_thumb32(word as u16, (word >> 16) as u16, pc) }
    };
    let starting = batch && size == 2 && word & 0xff00 == 0xbf00 && word & 15 != 0;
    let timer = state.as_ref().map(|s| s.timer);
    let decoded;
    let (instruction, mut condition) = if starting {
        (&Instruction::Nop, 14)
    } else if let Some(batch) = state {
        // Fold in high bits so code at the same offsets in dyld, the kernel
        // and the app doesn't continually evict the other two.
        let entry = &mut batch.cache[(((pc >> 1) ^ (pc >> 15)) as usize) & (CACHE_ENTRIES - 1)];
        let state = 1 + thumb as u8;
        if entry.pc != pc || entry.word != word || entry.state != state {
            let (instruction, condition) = decode()?;
            *entry = CachedInst { pc, word, state, condition: condition as u8, instruction: MaybeUninit::new(instruction) };
        }
        // Only a successfully decoded instruction sets a nonzero state. Match
        // by reference so a hit only reads the fields of the active variant.
        (entry.instruction.assume_init_ref(), entry.condition as u32)
    } else {
        decoded = decode()?;
        (&decoded.0, decoded.1)
    };
    let mut suppress_flags = false;
    if it & 15 != 0 && condition == 14 && !matches!(instruction, Instruction::CompareBranch { .. }) {
        condition = it >> 4;
        suppress_flags = size == 2 && condition != 14;
    }
    let mut next = pc.wrapping_add(size);
    let operand_pc = pc.wrapping_add(if thumb { 4 } else { 8 });
    let flags = get(context, 8);
    let control = get(context, 0xb8);
    let mut leave = false;
    if condition == 14 || cpu::condition(condition, flags) {
        match *instruction {
            Instruction::Vector { word } => {
                if word >> 28 == 15 {
                    neon::execute(registers, &mut *tlb, word, system & 1 != 0)?;
                } else {
                    vfp::execute(context, registers, &mut *tlb, word, system & 1 != 0, operand_pc)?;
                }
            }
            Instruction::Alu { op, flags: write_flags, rd, rn, operand: value } => {
                let (b, carry) = operand(registers, value, operand_pc, flags);
                let a = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
                let (value, new_flags) = cpu::alu(op, a, b, flags, carry);
                if write_flags && (!suppress_flags || (8..=11).contains(&op)) { set(context, 8, new_flags); }
                if rd == 15 && !(8..=11).contains(&op) {
                    if thumb {
                        // a thumb add or mov into pc stays in thumb
                        next = value & !1;
                    } else {
                        // ARM ALUWritePC interworks like BX
                        set(context, 0x0c, value & 1);
                        next = value & !1;
                        leave = !batch && value & 1 != thumb as u32;
                    }
                } else if !(8..=11).contains(&op) { *registers.add(rd as usize) = value; }
            }
            Instruction::Wide { rd, value, top } => {
                let target = registers.add(rd as usize);
                *target = if top { (*target & 0xffff) | (value << 16) } else { value };
            }
            Instruction::Branch { target, link, arm } => {
                if link { *registers.add(14) = next | thumb as u32; }
                if arm { set(context, 0x0c, 0); next = target; leave = !batch; }
                else if !thumb && target & 1 != 0 {
                    // ARM BLX immediate: switch to Thumb; bit 0 marks the target
                    set(context, 0x0c, 1);
                    next = target & !1;
                    leave = !batch;
                } else { next = target; }
            }
            Instruction::Exchange { rm, link } => {
                if thumb && rm == 15 { return None; }
                let target = if rm == 15 { operand_pc } else { *registers.add(rm as usize) };
                if link { *registers.add(14) = next | thumb as u32; }
                set(context, 0x0c, target & 1);
                next = target & !1;
                leave = !batch && target & 1 != thumb as u32;
            }
            Instruction::Memory { load, width, signed, rn, rt, rt2, offset, add, pre, writeback } => {
                let base = if rn == 15 { operand_pc & !3 } else { *registers.add(rn as usize) };
                let offset = match offset {
                    Operand::Immediate(value, _) => value,
                    Operand::Register(rm, kind, amount) => cpu::shifted(*registers.add(rm as usize), kind, amount, false).0,
                };
                let changed = if add { base.wrapping_add(offset) } else { base.wrapping_sub(offset) };
                let address = if pre { changed } else { base };
                let pointer = host(&mut *tlb, address, if load { 0 } else { 1 }, system & 1 != 0, width);
                if load {
                    let value = if let Some(pointer) = pointer {
                        if width == 8 { *registers.add(rt2 as usize) = u32::from_le(ptr::read_unaligned(pointer.add(4) as *const u32)); }
                        match (width, signed) {
                            (1, false) => *pointer as u32, (1, true) => *pointer as i8 as i32 as u32,
                            (2, false) => u16::from_le(ptr::read_unaligned(pointer as *const u16)) as u32,
                            (2, true) => u16::from_le(ptr::read_unaligned(pointer as *const u16)) as i16 as i32 as u32,
                            _ => u32::from_le(ptr::read_unaligned(pointer as *const u32)),
                        }
                    } else if width == 4 && system & 1 != 0 { counter(&*tlb, address, timer?)? }
                    else { return None; };
                    if rt == 15 {
                        set(context, 0x0c, value & 1);
                        next = value & !1;
                        leave = !batch && value & 1 != thumb as u32;
                    } else { *registers.add(rt as usize) = value; }
                } else {
                    let pointer = pointer?;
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
                let mut remaining = list;
                while remaining != 0 {
                    let register = remaining.trailing_zeros() as usize;
                    remaining &= remaining - 1;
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
                    leave = !batch && value & 1 != thumb as u32;
                }
            }
            Instruction::CompareBranch { rn, target, nonzero } => {
                if (*registers.add(rn as usize) != 0) == nonzero { next = target; }
            }
            Instruction::Shift { kind, flags: write_flags, rd, rn, rs } => {
                let (value, carry) = cpu::shifted_by(*registers.add(rn as usize), kind, *registers.add(rs as usize) & 255, flags & (1 << 29) != 0);
                if write_flags && !suppress_flags {
                    set(context, 8, (value & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | (carry as u32) << 29 | flags & (1 << 28));
                }
                *registers.add(rd as usize) = value;
            }
            Instruction::Multiply { rd, rn, rm, flags: write_flags } => {
                let value = (*registers.add(rn as usize)).wrapping_mul(*registers.add(rm as usize));
                if write_flags && !suppress_flags { set(context, 8, (value & 0x8000_0000) | (value == 0) as u32 * (1 << 30) | flags & 0x3000_0000); }
                *registers.add(rd as usize) = value;
            }
            Instruction::MultiplyAdd { rd, rn, rm, ra, flags: write_flags } => {
                let value = (*registers.add(rn as usize)).wrapping_mul(*registers.add(rm as usize));
                let result = value.wrapping_add(*registers.add(ra as usize));
                *registers.add(rd as usize) = result;
                if write_flags {
                    set(context, 8, result & 0x8000_0000 | ((result == 0) as u32) << 30 | flags & 0x3000_0000);
                }
            }
            Instruction::MultiplySubtract { rd, rn, rm, ra } => {
                let value = (*registers.add(rn as usize)).wrapping_mul(*registers.add(rm as usize));
                *registers.add(rd as usize) = (*registers.add(ra as usize)).wrapping_sub(value);
            }
            Instruction::MultiplyHighSigned { rd, rn, rm } => {
                let product = (*registers.add(rn as usize) as i32 as i64).wrapping_mul(*registers.add(rm as usize) as i32 as i64);
                *registers.add(rd as usize) = ((product as u64) >> 32) as u32;
            }
            Instruction::PackHalfword { top, rd, rn, rm, amount } => {
                let n = *registers.add(rn as usize);
                let m = *registers.add(rm as usize);
                *registers.add(rd as usize) = if top {
                    let amount = if amount == 0 { 32 } else { amount };
                    let shifted = ((m as i32) >> amount.min(31)) as u32;
                    let extended = if amount >= 32 { if m >> 31 != 0 { u32::MAX } else { 0 } } else { shifted };
                    (n & 0xffff_0000) | (extended & 0xffff)
                } else {
                    ((m << amount) & 0xffff_0000) | (n & 0xffff)
                };
            }
            Instruction::MultiplyLong { lo, hi, rn, rm, signed, accumulate, flags: write_flags } => {
                let a = *registers.add(rn as usize);
                let b = *registers.add(rm as usize);
                let mut value = if signed { (a as i32 as i64 * b as i32 as i64) as u64 } else { a as u64 * b as u64 };
                if accumulate {
                    let acc = (*registers.add(hi as usize) as u64) << 32 | *registers.add(lo as usize) as u64;
                    value = value.wrapping_add(acc);
                }
                if write_flags {
                    set(context, 8, (value >> 32) as u32 & 0x8000_0000 | ((value == 0) as u32) << 30 | flags & 0x3000_0000);
                }
                *registers.add(lo as usize) = value as u32;
                *registers.add(hi as usize) = (value >> 32) as u32;
            }
            Instruction::AluRegisterShift { op, flags: write_flags, rd, rn, rm, kind, rs } => {
                let (b, carry) = cpu::shifted_by(*registers.add(rm as usize), kind, *registers.add(rs as usize) & 255, flags & (1 << 29) != 0);
                let (value, new_flags) = cpu::alu(op, *registers.add(rn as usize), b, flags, carry);
                if write_flags { set(context, 8, new_flags); }
                if !(8..=11).contains(&op) { *registers.add(rd as usize) = value; }
            }
            Instruction::Uqsub8 { rd, rn, rm } => {
                let a = (*registers.add(rn as usize)).to_le_bytes();
                let b = (*registers.add(rm as usize)).to_le_bytes();
                *registers.add(rd as usize) = u32::from_le_bytes(core::array::from_fn(|i| a[i].saturating_sub(b[i])));
            }
            Instruction::Insert { rd, rn, lsb, mask } => {
                let source = if rn == 15 { 0 } else { *registers.add(rn as usize) };
                let target = registers.add(rd as usize);
                *target = (*target & !mask) | ((source << lsb) & mask);
            }
            Instruction::ClearExclusive => set(context, 0x80, 0),
            Instruction::Exclusive { load, width, rn, rt, rt2, rd, offset } => {
                // The single CPU shares its local monitor with Swift. On a fault,
                // leave it untouched so the fallback can retry this instruction.
                let address = (*registers.add(rn as usize)).wrapping_add(offset);
                let rt = registers.add(rt as usize);
                if load {
                    let p = host(&mut *tlb, address, 0, system & 1 != 0, width)?;
                    *rt = match width {
                        1 => *p as u32,
                        2 => u16::from_le(ptr::read_unaligned(p.cast())) as u32,
                        _ => u32::from_le(ptr::read_unaligned(p.cast())),
                    };
                    if width == 8 { *registers.add(rt2 as usize) = u32::from_le(ptr::read_unaligned(p.add(4).cast())); }
                    set(context, 0x80, 1);
                    set(context, 0x84, address);
                } else {
                    let success = get(context, 0x80) != 0 && get(context, 0x84) == address;
                    if success {
                        let p = host(&mut *tlb, address, 1, system & 1 != 0, width)?;
                        match width {
                            1 => *p = *rt as u8,
                            2 => ptr::write_unaligned(p.cast(), (*rt as u16).to_le()),
                            _ => ptr::write_unaligned(p.cast(), (*rt).to_le()),
                        }
                        if width == 8 { ptr::write_unaligned(p.add(4).cast(), (*registers.add(rt2 as usize)).to_le()); }
                    }
                    set(context, 0x80, 0);
                    *registers.add(rd as usize) = u32::from(!success);
                }
            }
            Instruction::TableBranch { rn, rm, half } => {
                let base = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
                let address = base.wrapping_add(*registers.add(rm as usize) << half as u32);
                let p = host(&mut *tlb, address, 0, system & 1 != 0, if half { 2 } else { 1 })?;
                let offset = if half { u16::from_le(ptr::read_unaligned(p.cast())) as u32 } else { *p as u32 };
                next = operand_pc.wrapping_add(offset * 2);
            }
            Instruction::Extend { rd, rn, rm, signed, half, byte16, rotate } => {
                let value = (*registers.add(rm as usize)).rotate_right(rotate * 8);
                let added = if rn == 15 { 0 } else { *registers.add(rn as usize) };
                *registers.add(rd as usize) = if byte16 {
                    let lane = |byte: u32| -> u16 {
                        if signed { (byte as u8 as i8 as i16) as u16 } else { (byte & 0xff) as u16 }
                    };
                    let low = (added as u16).wrapping_add(lane(value));
                    let high = ((added >> 16) as u16).wrapping_add(lane(value >> 16));
                    u32::from(low) | (u32::from(high) << 16)
                } else {
                    let extended = match (signed, half) {
                        (true, true) => value as i16 as i32 as u32, (true, false) => value as i8 as i32 as u32,
                        (false, true) => value & 0xffff, _ => value & 255,
                    };
                    if rn == 15 { extended } else { extended.wrapping_add(added) }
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
                let mut remaining = list;
                while remaining != 0 {
                    let register = remaining.trailing_zeros() as usize;
                    remaining &= remaining - 1;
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
                let mut remaining = list;
                while remaining != 0 {
                    let register = remaining.trailing_zeros() as usize;
                    remaining &= remaining - 1;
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
    if !batch { set(context, 0xec, get(context, 0xec).wrapping_add(1)); }
    if system & 2 != 0 && get(context, 0xb8) & 0x80 == 0 || system & 4 != 0 && get(context, 0xb8) & 0x40 == 0 {
        ptr::write(context.add(0x18) as *mut u64, 0);
    }
    if starting { set(context, 0x60, word & 255); }
    else if it != 0 { set(context, 0x60, cpu::advance_it(it)); }
    if !batch { set(context, 0x64, 0); }
    Some((leave || !batch && next != expected_next) as u32)
}

/// # Safety
/// context is a live DBTEngine context with registers, tlb and fallback pointers initialized by its owning thread
#[no_mangle]
pub unsafe extern "C" fn brighton_interpret_in_place(context: *mut u8, expected_next: u32) -> u32 {
    if let Some(result) = run(context, expected_next, None) { return result; }
    let fallback = ptr::read(context.add(0xf0) as *const unsafe extern "C" fn(*mut u8, u32) -> u32);
    fallback(context, expected_next)
}

/// # Safety
/// the same context contract, returns 2 without effects when the rust interpreter needs its swift fallback
#[no_mangle]
pub unsafe extern "C" fn brighton_interpret_try(context: *mut u8, expected_next: u32) -> u32 {
    run(context, expected_next, None).unwrap_or(2)
}

#[inline(always)]
unsafe fn possible_stop(filter: *const u64, pc: u32) -> bool {
    let page = ((pc >> 12) & 32767) as usize;
    let offset = ((pc >> 1) & 32767) as usize;
    *filter.add(512 + (page >> 6)) & (1u64 << (page & 63)) != 0 &&
        *filter.add(offset >> 6) & (1u64 << (offset & 63)) != 0
}

/// Interpret a batch, preserving the exact instruction boundaries of interrupts and Swift hooks.
/// Returning on CP15 and mode changes lets Swift select the new TLB banks before the next fetch.
///
/// # Safety
/// Live context as above, a 1024-word filter and an exclusive, initially zeroed cache of
/// brighton_interpreter_cache_size() bytes. Neither pointer is retained across calls.
#[no_mangle]
pub unsafe extern "C" fn brighton_interpret_loop(context: *mut u8, units: u32, filter: *const u64, cache: *mut u8,
                                                virtual_time: u64, timer_base: u32, instructions_per_tick: u32) -> u32 {
    let registers = ptr::read(context as *const *mut u32);
    let timer = Timebase { now: virtual_time, base: timer_base, instructions_per_tick };
    let storage = &mut *cache.cast::<Storage>();
    let mut batch = Batch { cache: &mut storage.decode, page: 1, host: ptr::null_mut(), timer };
    let retired = ptr::read(context.add(0x10).cast::<u64>());
    #[cfg(all(windows, target_arch = "x86_64"))]
    let native = storage.native.enabled() && get(context, 0xfc) & 1 != 0 && {
        let tlb = &**context.add(0xc0).cast::<*mut Tlb>();
        tlb.entries.is_power_of_two() && tlb.tags.iter().all(|p| !p.is_null()) && tlb.hosts.iter().all(|p| !p.is_null())
    };
    let mut ran = 0;
    set(context, 0x64, 0);
    while ran < units && retired + (ran as u64) < ptr::read(context.add(0x18).cast::<u64>()) {
        #[cfg(all(windows, target_arch = "x86_64"))]
        if native && get(context, 0x60) == 0 {
            let left = (units - ran) as u64;
            let budget = left.min(ptr::read(context.add(0x18).cast::<u64>()) - retired - ran as u64) as u32;
            let n = storage.native.execute(context, &mut batch, filter, budget);
            if n != 0 {
                ran += n;
                if possible_stop(filter, *registers.add(15)) { break; }
                if n >= budget || !x64::needs_interpreter(context) { continue; }
            }
        }
        batch.timer.now = virtual_time.wrapping_add(ran as u64);
        let Some(leave) = run(context, 0, Some(&mut batch)) else {
            set(context, 0x64, 1);
            break;
        };
        ran += 1;
        if leave != 0 { break; }
        if possible_stop(filter, *registers.add(15)) { break; }
    }
    ptr::write(context.add(0x10).cast::<u64>(), retired + ran as u64);
    ran
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Cpu {
        context: [u64; 32],
        registers: [u32; 192],
        ram: Vec<u8>,
        cache: Vec<u64>,
        filter: [u64; 1024],
        warm: Vec<u32>,
        write_denied: Vec<u32>,
        #[cfg(all(windows, target_arch = "x86_64"))]
        jit: Option<x64_support::Arena>,
    }

    impl Cpu {
        fn new() -> Self {
            let mut cpu = Self {
                context: [0; 32], registers: [0; 192], ram: vec![0; 0x11000], filter: [0; 1024],
                cache: vec![0; brighton_interpreter_cache_size() as usize / 8],
                warm: Vec::new(),
                write_denied: Vec::new(),
                #[cfg(all(windows, target_arch = "x86_64"))]
                jit: None,
            };
            cpu.context[3] = u64::MAX; // device deadline
            cpu
        }

        fn run(&mut self, count: u32) -> u32 {
            self.run_with_clock(count, 4)
        }

        fn run_with_clock(&mut self, count: u32, instructions_per_tick: u32) -> u32 {
            // RAM and TLB pointers are live only for this batch.
            unsafe {
                let mut tlb: Tlb = core::mem::zeroed();
                let mut tags = [[0; 64]; 3];
                let mut pages = [[0; 64]; 3];
                let mut hosts = [[ptr::null_mut(); 64]; 3];
                tlb.entries = 64;
                tlb.asid_tag = 1;
                tlb.dacr = 3;
                tlb.tags = tags.each_mut().map(|bank| bank.as_mut_ptr());
                tlb.pages = pages.each_mut().map(|bank| bank.as_mut_ptr());
                tlb.hosts = hosts.each_mut().map(|bank| bank.as_mut_ptr());
                tlb.ram = self.ram.as_mut_ptr();
                tlb.ram_length = self.ram.len() as u32;
                for index in 0..self.warm.len() {
                    let page = self.warm[index] & !4095;
                    let slot = (((page >> 12) ^ tlb.asid_mix) & (tlb.entries - 1)) as usize;
                    let tag = page | tlb.asid_tag;
                    let host = self.ram.as_mut_ptr().add(page as usize);
                    for access in 0..3 {
                        *tlb.tags[access].add(slot) = tag;
                        *tlb.pages[access].add(slot) = page;
                        *tlb.hosts[access].add(slot) = if access == 1 && self.write_denied.contains(&page) {
                            ptr::null_mut()
                        } else { host };
                    }
                }
                self.context[0] = self.registers.as_mut_ptr() as u64;
                self.context[0xc0 / 8] = ptr::addr_of_mut!(tlb) as u64;
                brighton_interpret_loop(self.context.as_mut_ptr().cast(), count, self.filter.as_ptr(), self.cache.as_mut_ptr().cast(),
                                        self.context[2], 0x3f10_2000, instructions_per_tick)
            }
        }

        fn code(&mut self, words: &[u32]) {
            for (bytes, word) in self.ram.chunks_exact_mut(4).zip(words) {
                bytes.copy_from_slice(&word.to_le_bytes());
            }
        }
    }

    #[test]
    fn hook_filter_ignores_an_unrelated_page_with_the_same_offset() {
        let mut cpu = Cpu::new();
        cpu.filter[0] = 1 << 2;
        cpu.filter[512] = 1 << 16;
        cpu.code(&[0xe3a0_0001, 0xe3a0_0002]); // mov r0,#1; mov r0,#2
        cpu.ram.copy_within(0..8, 0x10000);
        assert_eq!(cpu.run(2), 2);
        assert_eq!(cpu.registers[0], 2);
        cpu.registers[15] = 0x10000;
        assert_eq!(cpu.run(2), 1);
        assert_eq!((cpu.registers[15], cpu.registers[0]), (0x10004, 1));
    }

    #[test]
    fn long_multiply_accumulates_before_overlapping_writes_and_preserves_cv() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 0x3000_0000;
        cpu.code(&[0xe0b1_0290, 0xe0d4_3290]); // umlals r0,r1,r0,r2; smulls r3,r4,r0,r2
        cpu.registers[0] = 0x8000_0000;
        cpu.registers[1] = u32::MAX;
        cpu.registers[2] = 1;
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.registers[0], cpu.registers[1], cpu.context[1]), (0, 0, 0x7000_0000));
        cpu.registers[0] = u32::MAX;
        cpu.registers[2] = 5;
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.registers[3], cpu.registers[4], cpu.context[1]), (0xffff_fffb, u32::MAX, 0xb000_0000));
    }

    #[test]
    fn thumb_exclusives_keep_the_offset_and_second_register_across_batches() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 1 << 32;
        cpu.registers[3] = 64;
        cpu.ram[68] = 123;
        cpu.code(&[
            0x1f01_e853, 0x0201_e843, // ldrex r1,[r3,#4]; strex r2,r0,[r3,#4]
            0x467f_e8d3, 0x4672_e8c3, // ldrexd r4,r6,[r3]; strexd r2,r4,r6,[r3]
        ]);
        cpu.registers[0] = 21;
        cpu.registers[5] = 999;
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.registers[1], cpu.context[16]), (123, (68 << 32) | 1));
        assert_eq!(cpu.run(2), 2);
        assert_eq!(&cpu.registers[4..7], &[0, 999, 21]);
        cpu.registers[6] = 27;
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.ram[68], cpu.registers[2], cpu.context[16] as u32), (27, 0, 0));
    }

    #[test]
    fn thumb_table_branch_reads_the_unaligned_operand_pc_and_obeys_faults() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 1 << 32;
        cpu.registers[0] = 3;
        cpu.registers[5] = 0xff;
        cpu.code(&[0xf085_fa40, 0xe8df_bf00, 0x0000_f010]); // sxtab r0,r0,r5; nop; tbh [pc,r0,lsl #1]
        cpu.ram[14] = 9;
        assert_eq!(cpu.run(3), 3);
        assert_eq!((cpu.registers[0], cpu.registers[15]), (2, 28));
        cpu.registers[15] = 6;
        cpu.registers[0] = 0x4000_0000;
        assert_eq!(cpu.run(1), 0);
        assert_eq!(cpu.registers[15], 6);
    }

    #[test]
    fn thumb_vfp_load_arithmetic_compare_and_flags_use_the_same_d_registers() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 1 << 32;
        cpu.registers[3] = 64;
        cpu.ram[64..72].copy_from_slice(&(-1.5f64).to_le_bytes());
        cpu.code(&[
            0x0b00_edd3, 0x0ba0_ee70, // vldr d16,[r3]; vadd.f64 d16,d16,d16
            0x0bc0_eef5, 0xfa10_eef1, // vcmpe.f64 d16,#0; vmrs apsr_nzcv,fpscr
            0x0b02_edc3,              // vstr d16,[r3,#8]
        ]);
        assert_eq!(cpu.run(5), 0);
        cpu.registers[81] = 1 << 30;
        cpu.registers[80] = 0x0300_0000;
        assert_eq!(cpu.run(5), 5);
        assert_eq!(&cpu.ram[72..80], &(-3f64).to_le_bytes());
        assert_eq!((cpu.registers[80], cpu.context[1]), (0x8300_0000, (1 << 32) | 0x8000_0000));
        cpu.registers[15] = 16;
        cpu.registers[3] = 4084;
        assert_eq!(cpu.run(1), 0);
        assert_eq!(&cpu.ram[4092..4100], &[0; 8]);
    }

    #[test]
    fn vfp_arithmetic_defers_special_operands_and_invalid_encodings_without_writes() {
        let mut cpu = Cpu::new();
        cpu.registers[81] = 1 << 30;
        cpu.registers[16] = 1; // smallest positive subnormal as S0
        cpu.registers[17] = 99;
        cpu.code(&[0xee70_0a00]); // vadd.f32 s1,s0,s0
        assert_eq!(cpu.run(1), 0);
        cpu.registers[16] = f32::NAN.to_bits();
        assert_eq!(cpu.run(1), 0);
        cpu.registers[16] = 1.25f32.to_bits();
        cpu.registers[80] = 1 << 22;
        assert_eq!(cpu.run(1), 0);
        assert_eq!((cpu.registers[17], cpu.registers[15]), (99, 0));
        cpu.registers[80] = 0;
        cpu.code(&[0xee70_0a00, 0xeeb5_0b41]); // invalid vcmp with zero
        assert_eq!(cpu.run(2), 1);
        assert_eq!(cpu.registers[17], 2.5f32.to_bits());
    }

    #[test]
    fn neon_widening_and_pairwise_add_read_overlapping_sources_first() {
        let mut cpu = Cpu::new();
        cpu.registers[81] = 1 << 30;
        cpu.registers[16..18].fill(0x0403_0201);
        cpu.registers[18..20].fill(0x1010_1010);
        cpu.code(&[
            0xf380_0c01, // vmull.u8 q0,d0,d1
            0xf210_0840, // vadd.i16 q0,q0,q0
            0xf3b4_02c0, // vpaddl.u16 q0,q0
            0xf220_0b11, // vpadd.i32 d0,d0,d1
        ]);
        assert_eq!(cpu.run(4), 4);
        assert_eq!(&cpu.registers[16..20], &[320, 320, 96, 224]);
        cpu.context[1] = 1 << 32;
        cpu.registers[15] = 0;
        cpu.code(&[0x0c01_ff80, 0x0840_ef10]); // same first two operations in Thumb
        cpu.registers[16..20].fill(u32::MAX);
        assert_eq!(cpu.run(2), 2);
        assert_eq!(&cpu.registers[16..20], &[0xfc02_fc02; 4]);
    }

    #[test]
    fn cached_branches_use_their_own_pc_and_refetch_rewritten_code() {
        let mut cpu = Cpu::new();
        for pc in [0, 0x10000] {
            cpu.registers[15] = pc;
            cpu.ram[pc as usize..pc as usize + 4].copy_from_slice(&0xea00_0000u32.to_le_bytes()); // b pc+8
            assert_eq!(cpu.run(1), 1);
            assert_eq!(cpu.registers[15], pc + 8);
        }
        cpu.registers[15] = 0x10000;
        cpu.ram[0x10000..0x10004].copy_from_slice(&0xe3a0_002au32.to_le_bytes()); // mov r0,#42
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.registers[0], cpu.registers[15]), (42, 0x10004));
    }

    #[test]
    fn last_thumb_slot_handles_a_wide_instruction_and_changes_to_either_half() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 1 << 32; // Thumb
        for (first, second, value, next) in [(0xf240u16, 0x0001u16, 1, 0x1002), (0xf240, 2, 2, 0x1002), (0x2003, 2, 3, 0x1000)] {
            cpu.registers[15] = 0xffe;
            cpu.ram[0xffe..0x1000].copy_from_slice(&first.to_le_bytes());
            cpu.ram[0x1000..0x1002].copy_from_slice(&second.to_le_bytes());
            assert_eq!(cpu.run(1), 1);
            assert_eq!((cpu.registers[0], cpu.registers[15]), (value, next));
        }
    }

    #[test]
    fn it_survives_deadline_and_breakpoint_then_stops_before_wfi() {
        let mut cpu = Cpu::new();
        cpu.context[1] = (1 << 32) | (1 << 30); // Thumb, Z set
        cpu.ram[..8].copy_from_slice(&[0x0c, 0xbf, 5, 0x20, 6, 0x20, 0x30, 0xbf]); // ite eq; moveq; movne; wfi
        cpu.context[3] = 1;
        assert_eq!(cpu.run(8), 1);
        assert_eq!(cpu.context[0x60 / 8], 0x0c);
        cpu.context[3] = 10;
        cpu.filter[0] = 1 << 2;
        cpu.filter[512] = 1;
        assert_eq!(cpu.run(8), 1);
        assert_eq!((cpu.registers[0], cpu.registers[15]), (5, 4));
        assert_eq!(cpu.context[1] as u32, 1 << 30);
        assert_eq!(cpu.run(8), 1);
        assert_eq!((cpu.registers[0], cpu.registers[15]), (5, 6));
        assert_eq!(cpu.context[2], 3);
        assert_eq!(cpu.context[0x60 / 8], 1 << 32); // IT cleared, exitDeopt set
    }

    #[test]
    fn address_space_change_exits_before_the_next_fetch() {
        let mut cpu = Cpu::new();
        cpu.registers[0] = 0x31;
        cpu.ram[..4].copy_from_slice(&0xee0d_0f30u32.to_le_bytes()); // mcr p15,0,r0,c13,c0,1
        assert_eq!(cpu.run(4), 1);
        assert_eq!(cpu.context[0xd8 / 8] >> 32, 0x31);
        assert_eq!(cpu.context[0xe8 / 8] as u32, 1);
        assert_eq!(cpu.registers[15], 4);
    }

    #[test]
    fn remapped_execute_page_and_a_store_to_its_alias_refetch_the_new_bytes() {
        let mut cpu = Cpu::new();
        cpu.context[0xf8 / 8] = 1 << 32; // MMU enabled
        cpu.ram[..4].copy_from_slice(&0x4001u32.to_le_bytes()); // coarse table
        for index in [1, 2] {
            let offset = 0x4000 + index * 4;
            cpu.ram[offset..offset + 4].copy_from_slice(&0x8002u32.to_le_bytes());
        }
        cpu.ram[0x8000..0x8004].copy_from_slice(&0xe581_0000u32.to_le_bytes()); // str r0,[r1]
        cpu.ram[0x8004..0x8008].copy_from_slice(&0xe3a0_2001u32.to_le_bytes()); // mov r2,#1
        cpu.registers[15] = 0x1004;
        assert_eq!(cpu.run(1), 1);
        assert_eq!(cpu.registers[2], 1);
        cpu.registers[15] = 0x1000;
        cpu.registers[0] = 0xe3a0_2002; // mov r2,#2
        cpu.registers[1] = 0x2004;
        assert_eq!(cpu.run(2), 2);
        assert_eq!(cpu.registers[2], 2);
        cpu.ram[0x4004..0x4008].copy_from_slice(&0x9002u32.to_le_bytes());
        cpu.ram[0x9004..0x9008].copy_from_slice(&0xe3a0_2003u32.to_le_bytes());
        cpu.registers[15] = 0x1004;
        assert_eq!(cpu.run(1), 1);
        assert_eq!(cpu.registers[2], 3);
    }

    #[test]
    fn register_shift_and_multiply_stop_before_a_faulting_exclusive_load() {
        let mut cpu = Cpu::new();
        cpu.registers[0] = 0x8000_0000;
        cpu.registers[1] = 31;
        let words = [0xe1b0_2130u32, 0xe003_0192, 0xe190_4f9f]; // lsrs r2,r0,r1; mul r3,r2,r1; ldrex r4,[r0]
        for (i, word) in words.iter().enumerate() { cpu.ram[i * 4..i * 4 + 4].copy_from_slice(&word.to_le_bytes()); }
        assert_eq!(cpu.run(3), 2);
        assert_eq!((cpu.registers[2], cpu.registers[3], cpu.registers[15]), (1, 31, 8));
    }

    #[test]
    fn exclusive_monitor_survives_batches_and_a_clear_forces_a_retry() {
        let mut cpu = Cpu::new();
        cpu.registers[0] = 64;
        cpu.registers[1] = 101;
        let words = [0xe190_2f9fu32, 0xe180_3f91, 0xe190_2f9f, 0xf57f_f01f, 0xe180_3f91]; // LDREX/STREX; LDREX/CLREX/STREX
        for (i, word) in words.iter().enumerate() { cpu.ram[i * 4..i * 4 + 4].copy_from_slice(&word.to_le_bytes()); }
        assert_eq!(cpu.run(1), 1);
        assert_eq!(cpu.context[0x80 / 8], (64 << 32) | 1);
        assert_eq!(cpu.run(1), 1);
        assert_eq!((cpu.registers[3], cpu.ram[64]), (0, 101));
        cpu.registers[1] = 42;
        assert_eq!(cpu.run(3), 3);
        assert_eq!((cpu.registers[2], cpu.registers[3], cpu.ram[64]), (101, 1, 101));
    }

    #[test]
    fn timer_uses_each_loads_virtual_tick_and_retries_the_rollover_in_guest_code() {
        let mut cpu = Cpu::new();
        cpu.context[0xf8 / 8] = 1 << 32;
        cpu.ram[..4].copy_from_slice(&0x4001u32.to_le_bytes());
        cpu.ram[0x4004..0x4008].copy_from_slice(&0x8002u32.to_le_bytes());
        cpu.ram[0x4008..0x400c].copy_from_slice(&0xbf10_2002u32.to_le_bytes()); // timer alias
        cpu.registers[15] = 0x1000;
        cpu.registers[12] = 0x2000;
        let words = [0xe59c_1004u32, 0xe59c_0000, 0xe59c_2004, 0xe151_0002, 0x1aff_fffa, 0xe59c_3008];
        for (i, word) in words.iter().enumerate() { cpu.ram[0x8000 + i * 4..0x8004 + i * 4].copy_from_slice(&word.to_le_bytes()); }
        for rate in [1, 2, 4, 8, 12, 16] {
            cpu.registers[15] = 0x1000;
            cpu.context[2] = ((rate as u64) << 32) - 1; // one instruction before the low word wraps
            assert_eq!(cpu.run_with_clock(5, rate), 5);
            assert_eq!((cpu.registers[1], cpu.registers[2], cpu.registers[15]), (0, 1, 0x1000));
            assert_eq!(cpu.run_with_clock(6, rate), 5); // the countdown at +8 must go through the bus
            assert_eq!((cpu.registers[0], cpu.registers[1], cpu.registers[15]), (5 / rate, 1, 0x1014));
        }
        cpu.registers[15] = 0x1000;
        assert_eq!(cpu.run_with_clock(1, 0), 0);
        cpu.ram[0x4008..0x400c].fill(0);
        assert_eq!(cpu.run(1), 0); // no translation
    }

    #[test]
    fn thumb_wide_multiply_reads_overlapping_inputs_before_writing_both_halves() {
        let mut cpu = Cpu::new();
        cpu.context[1] = 1 << 32;
        cpu.registers[0] = u32::MAX;
        cpu.registers[5] = 3;
        cpu.registers[1] = 2;
        let words = [0x4000_fba5u32, 0x0501_fb05, 0x050b_f36f]; // umull r4,r0,r5,r0; mla r5,r5,r1,r0; bfc r5,#0,#12
        for (i, word) in words.iter().enumerate() { cpu.ram[i * 4..i * 4 + 4].copy_from_slice(&word.to_le_bytes()); }
        assert_eq!(cpu.run(2), 2);
        assert_eq!((cpu.registers[4], cpu.registers[0], cpu.registers[5]), (0xffff_fffd, 2, 8));
        assert_eq!(cpu.run(1), 1);
        assert_eq!(cpu.registers[5], 0);
    }

    #[test]
    fn neon_uses_the_shared_register_bank_and_preserves_lazy_enable_and_faults() {
        let mut cpu = Cpu::new();
        let words = [
            0xf463_eaadu32, // vld1.32 {d30,d31},[r3:128]!
            0xf26e_81fe,    // vorr q12,q15,q15
            0xf268_a8ee,    // vadd.i32 q13,q12,q15
            0xf44e_aaad,    // vst1.32 {d26,d27},[lr:128]!
        ];
        for (i, word) in words.iter().enumerate() { cpu.ram[i * 4..i * 4 + 4].copy_from_slice(&word.to_le_bytes()); }
        cpu.registers[3] = 64;
        cpu.registers[14] = 4090;
        cpu.ram[64..80].copy_from_slice(&[1, 0, 0, 0, 0, 0, 0, 128, 255, 255, 255, 255, 4, 0, 0, 0]);
        assert_eq!(cpu.run(4), 0); // FPEXC.EN clear
        cpu.registers[81] = 1 << 30;
        assert_eq!(cpu.run(4), 3); // store straddles two pages
        assert_eq!((cpu.registers[3], cpu.registers[14]), (80, 4090));
        assert_eq!(&cpu.ram[4090..4096], &[0; 6]);
        cpu.registers[14] = 128;
        assert_eq!(cpu.run(1), 1);
        assert_eq!(&cpu.ram[128..144], &[2, 0, 0, 0, 0, 0, 0, 0, 254, 255, 255, 255, 8, 0, 0, 0]);
        assert_eq!(cpu.registers[14], 144);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    mod x64_support {
        use core::ffi::c_void;

        #[link(name = "kernel32")]
        extern "system" {
            fn CreateFileMappingW(h: *mut c_void, attributes: *mut c_void, protect: u32,
                                  high: u32, low: u32, name: *const u16) -> *mut c_void;
            fn MapViewOfFile(mapping: *mut c_void, access: u32, high: u32, low: u32, size: usize) -> *mut c_void;
            fn UnmapViewOfFile(base: *const c_void) -> i32;
            fn CloseHandle(handle: *mut c_void) -> i32;
            fn FlushInstructionCache(process: *mut c_void, base: *const c_void, size: usize) -> i32;
            fn GetCurrentProcess() -> *mut c_void;
        }

        pub struct Arena {
            pub rx: *mut u8,
            pub rw: *mut u8,
            pub size: usize,
        }

        impl Arena {
            pub fn new(size: usize) -> Self {
                unsafe {
                    let mapping = CreateFileMappingW(!0usize as *mut c_void, core::ptr::null_mut(),
                                                     0x40, (size >> 32) as u32, size as u32, core::ptr::null());
                    assert!(!mapping.is_null(), "CreateFileMappingW failed");
                    let rw = MapViewOfFile(mapping, 0x2, 0, 0, size);
                    let rx = MapViewOfFile(mapping, 0x4 | 0x20, 0, 0, size);
                    CloseHandle(mapping);
                    assert!(!rw.is_null() && !rx.is_null(), "MapViewOfFile failed");
                    Self { rx: rx.cast(), rw: rw.cast(), size }
                }
            }
        }

        impl Drop for Arena {
            fn drop(&mut self) {
                unsafe {
                    assert_ne!(UnmapViewOfFile(self.rw.cast()), 0);
                    assert_ne!(UnmapViewOfFile(self.rx.cast()), 0);
                }
            }
        }

        pub unsafe extern "C" fn invalidate(rx: *const u8, _rw: *mut u8, length: usize) {
            if length != 0 {
                assert_ne!(FlushInstructionCache(GetCurrentProcess(), rx.cast(), length), 0);
            }
        }

        pub fn statistics(cpu: &super::Cpu) -> [u64; 6] {
            let mut values = [0u64; 6];
            unsafe {
                super::super::x64::brighton_x64_statistics(cpu.cache.as_ptr().cast(), values.as_mut_ptr());
            }
            values
        }

        pub fn reset(cpu: &mut super::Cpu) {
            unsafe { super::super::x64::brighton_x64_reset(cpu.cache.as_mut_ptr().cast()); }
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn set_possible_stop(filter: &mut [u64; 1024], pc: u32, enabled: bool) {
        let page = ((pc >> 12) & 32767) as usize;
        let offset = ((pc >> 1) & 32767) as usize;
        for (word, bit) in [(offset >> 6, offset & 63), (512 + (page >> 6), page & 63)] {
            if enabled {
                filter[word] |= 1u64 << bit;
            } else {
                filter[word] &= !(1u64 << bit);
            }
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn configure_mmu_code(cpu: &mut Cpu) {
        cpu.ram[..4].copy_from_slice(&0x4001u32.to_le_bytes());
        cpu.ram[0x4004..0x4008].copy_from_slice(&0x8002u32.to_le_bytes());
        cpu.ram[0x4008..0x400C].copy_from_slice(&0x8002u32.to_le_bytes());
        cpu.context[0xf8 / 8] = 1u64 << 32;
        cpu.registers[15] = 0x1000;
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    impl Cpu {
        fn fork(&self) -> Self {
            Self {
                context: self.context,
                registers: self.registers,
                ram: self.ram.clone(),
                cache: self.cache.clone(),
                filter: self.filter,
                warm: self.warm.clone(),
                write_denied: self.write_denied.clone(),
                jit: None,
            }
        }

        fn enable_native(&mut self) {
            self.enable_native_with(1 << 20);
        }

        fn enable_native_with(&mut self, size: usize) {
            assert!(self.jit.is_none());
            let arena = x64_support::Arena::new(size);
            let ok = unsafe {
                super::x64::brighton_x64_init(self.cache.as_mut_ptr().cast(), arena.rx, arena.rw, arena.size,
                                              Some(x64_support::invalidate))
            };
            assert_eq!(ok, 1, "brighton_x64_init failed");
            self.jit = Some(arena);
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn native_cpu_pair(bytes: &[u8], thumb: bool) -> (Cpu, Cpu) {
        let mut reference = Cpu::new();
        reference.ram[..4].copy_from_slice(&2u32.to_le_bytes()); // identity section, domain manager
        reference.context[0xf8 / 8] = 1u64 << 32; // MMU enabled
        if thumb {
            reference.context[1] |= 1u64 << 32;
        }
        reference.registers[15] = 0x1000;
        reference.ram[0x1000..0x1000 + bytes.len()].copy_from_slice(bytes);
        reference.warm = (1..=0x10).map(|page| page << 12).collect();
        let mut tested = reference.fork();
        tested.enable_native();
        (reference, tested)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn compare_cpus(reference: &Cpu, tested: &Cpu, ran_reference: u32, ran_native: u32) {
        assert_eq!(ran_reference, ran_native, "instruction counts differ");
        assert_eq!(tested.registers, reference.registers, "registers differ");
        assert_eq!(tested.context[1], reference.context[1], "nzcv/thumb differ");
        assert_eq!(tested.context[2], reference.context[2], "retired count differs");
        assert_eq!(tested.context[12], reference.context[12], "IT/deopt state differs");
        assert_eq!(tested.context[16], reference.context[16], "exclusive monitor differs");
        assert_eq!(tested.ram, reference.ram, "memory differs");
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn compile_native_block(reference: &mut Cpu, tested: &mut Cpu) {
        for _ in 0..4 {
            reference.registers[15] = 0x1000;
            tested.registers[15] = 0x1000;
            let a = reference.run(1);
            let b = tested.run(1);
            compare_cpus(reference, tested, a, b);
        }
        assert!(x64_support::statistics(tested)[2] >= 1, "block was not compiled");
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn exercise_native(bytes: &[u8], count: u32, thumb: bool, setup: impl Fn(&mut Cpu)) -> (Cpu, Cpu, [u64; 6]) {
        let (mut reference, mut tested) = native_cpu_pair(bytes, thumb);
        compile_native_block(&mut reference, &mut tested);
        setup(&mut reference);
        setup(&mut tested);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(count);
        let b = tested.run(count);
        compare_cpus(&reference, &tested, a, b);
        let stats = x64_support::statistics(&tested);
        (reference, tested, stats)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_dp_imm(op: u32, s: u32, rn: u32, rd: u32, imm8: u32, rot: u32) -> u32 {
        0xE000_0000 | (1 << 25) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (rot << 8) | imm8
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_dp_reg(op: u32, s: u32, rn: u32, rd: u32, rm: u32, kind: u32, amount: u32) -> u32 {
        0xE000_0000 | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (amount << 7) | (kind << 5) | rm
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_dp_regshift(op: u32, s: u32, rn: u32, rd: u32, rm: u32, kind: u32, rs: u32) -> u32 {
        0xE000_0000 | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (rs << 8) | (kind << 5) | 0x10 | rm
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_branch(cond: u32, link: bool, from: u32, to: u32) -> u32 {
        (cond << 28) | 0x0A00_0000 | ((link as u32) << 24) |
            (to.wrapping_sub(from.wrapping_add(8)) >> 2 & 0x00FF_FFFF)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mul(rd: u32, rn: u32, rm: u32, flags: bool) -> u32 {
        0xE000_0000 | ((flags as u32) << 20) | (rd << 16) | (rm << 8) | 0x90 | rn
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mull(signed: bool, accumulate: bool, flags: bool, lo: u32, hi: u32, rn: u32, rm: u32) -> u32 {
        0xE000_0000 | (1 << 23) | ((signed as u32) << 22) | ((accumulate as u32) << 21) |
            ((flags as u32) << 20) | (hi << 16) | (lo << 12) | (rm << 8) | 0x90 | rn
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mem(load: bool, byte: bool, rn: u32, rt: u32, offset: i32, pre: bool, writeback: bool) -> u32 {
        let add = offset >= 0;
        let magnitude = offset.unsigned_abs() & 0xFFF;
        0xE400_0000 | ((pre as u32) << 24) | ((add as u32) << 23) | ((byte as u32) << 22) |
            ((writeback as u32) << 21) | ((load as u32) << 20) | (rn << 16) | (rt << 12) | magnitude
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mem_reg(load: bool, byte: bool, rn: u32, rt: u32, rm: u32, kind: u32, amount: u32,
                         add: bool, pre: bool, writeback: bool) -> u32 {
        0xE600_0000 | ((pre as u32) << 24) | ((add as u32) << 23) | ((byte as u32) << 22) |
            ((writeback as u32) << 21) | ((load as u32) << 20) | (rn << 16) | (rt << 12) |
            (amount << 7) | (kind << 5) | rm
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_extra(load: bool, width: u32, signed: bool, rn: u32, rt: u32, offset: u32,
                       pre: bool, add: bool, writeback: bool, register: bool) -> u32 {
        let sh = if width == 8 {
            if load { 2 } else { 3 }
        } else if width == 1 {
            2
        } else if signed {
            3
        } else {
            1
        };
        let raw_load = if width == 8 { false } else { load };
        let base = 0xE000_0000 | ((pre as u32) << 24) | ((add as u32) << 23) |
            ((!register as u32) << 22) | ((writeback as u32) << 21) | ((raw_load as u32) << 20) |
            (rn << 16) | (rt << 12) | 0x90 | (sh << 5);
        if register {
            base | (offset & 15)
        } else {
            base | (((offset >> 4) & 0xF) << 8) | (offset & 15)
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_multiple(load: bool, rn: u32, list: u32, increment: bool, before: bool, writeback: bool) -> u32 {
        0xE800_0000 | ((before as u32) << 24) | ((increment as u32) << 23) |
            ((writeback as u32) << 21) | ((load as u32) << 20) | (rn << 16) | list
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_exclusive(load: bool, width: u32, rn: u32, rt: u32, rd: u32) -> u32 {
        let kind = match width { 4 => 0u32, 8 => 1, 1 => 2, _ => 3 };
        let base = 0xE180_0000 | (kind << 21) | ((load as u32) << 20) | (rn << 16) |
            (15 << 8) | 0x90;
        if load { base | (rt << 12) | 15 } else { base | (rd << 12) | (rt & 15) }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_wide(rd: u32, value: u32, top: bool) -> u32 {
        0xE300_0000 | ((top as u32) << 22) | ((value & 0xF000) << 4) | (rd << 12) | (value & 0xFFF)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_extend(rd: u32, rn: u32, rm: u32, signed: bool, half: bool, rotate: u32) -> u32 {
        let op = (if signed { 2u32 } else { 6 }) + (half as u32);
        0xE680_0070 | (op << 20) | (rn << 16) | (rd << 12) | (rotate << 10) | rm
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_rev(rd: u32, rm: u32) -> u32 { 0xE6BF_0F30 | (rd << 12) | rm }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_clz(rd: u32, rm: u32) -> u32 { 0xE16F_0F10 | (rd << 12) | rm }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn arm_code(ops: &[u32]) -> (Vec<u8>, u32) {
        let mut words = vec![0xE1A0_0000u32]; // mov r0,r0
        words.extend_from_slice(ops);
        let branch_pc = 0x1000 + words.len() as u32 * 4;
        words.push(arm_branch(14, false, branch_pc, branch_pc + 4));
        let count = words.len() as u32;
        let bytes = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        (bytes, count)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    struct ThumbCode {
        bytes: Vec<u8>,
        count: u32,
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    impl ThumbCode {
        fn new() -> Self {
            let mut code = Self { bytes: Vec::new(), count: 0 };
            code.t16(0xBF00); // nop
            code
        }
        fn t16(&mut self, word: u16) {
            self.bytes.extend_from_slice(&word.to_le_bytes());
            self.count += 1;
        }
        fn t32(&mut self, pair: (u16, u16)) {
            self.t16(pair.0);
            self.t16(pair.1);
            self.count -= 1;
        }
        fn pc(&self) -> u32 { 0x1000 + self.bytes.len() as u32 }
        fn branch_next(&mut self) {
            self.t16(0xE7FF); // b pc+2
        }
        fn finish(mut self) -> (Vec<u8>, u32) {
            self.branch_next();
            (self.bytes, self.count)
        }
        fn finish_raw(self) -> (Vec<u8>, u32) {
            (self.bytes, self.count)
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t16_b(cond: Option<u32>, from: u32, to: u32) -> u16 {
        let delta = to.wrapping_sub(from.wrapping_add(4));
        match cond {
            None => 0xE000 | ((delta >> 1) & 0x7FF) as u16,
            Some(condition) => 0xD000 | ((condition as u16) << 8) | ((delta >> 1) & 0xFF) as u16,
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t16_cbz(nonzero: bool, rn: u32, from: u32, to: u32) -> u16 {
        let offset = to.wrapping_sub(from.wrapping_add(4));
        let i = (offset >> 6) & 1;
        let imm5 = (offset >> 1) & 0x1F;
        0xB100 | ((nonzero as u16) << 11) | ((i as u16) << 9) | ((imm5 as u16) << 3) | rn as u16
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mrc(rt: u32, opc2: u32) -> u32 {
        0xEE1D_0F10 | (rt << 12) | (opc2 << 5)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_mls(rd: u32, rn: u32, rm: u32, ra: u32) -> u32 {
        0xE060_0090 | (rd << 16) | (ra << 12) | (rm << 8) | rn
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_bfi(rd: u32, rn: u32, lsb: u32, width: u32) -> u32 {
        0xE7C0_0010 | ((lsb + width - 1) << 16) | (rd << 12) | (lsb << 7) | rn
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    const fn arm_ubfx(rd: u32, rn: u32, lsb: u32, width: u32) -> u32 {
        0xE7E0_0050 | ((width - 1) << 16) | (rd << 12) | (lsb << 7) | rn
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn arm_blx(from: u32, to: u32) -> u32 {
        let offset = to.wrapping_sub(from.wrapping_add(8) & !3);
        let h = (offset >> 1) & 1;
        0xFA00_0000 | (h << 24) | ((offset >> 2) & 0x00ff_ffff)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mls(rd: u32, rn: u32, rm: u32, ra: u32) -> (u16, u16) {
        (0xFB00 | rn as u16, ((ra as u16) << 12) | ((rd as u16) << 8) | 0x10 | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_smmul(rd: u32, rn: u32, rm: u32) -> (u16, u16) {
        (0xFB50 | rn as u16, 0xF000 | ((rd as u16) << 8) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_pack(top: bool, rd: u32, rn: u32, rm: u32, amount: u32) -> (u16, u16) {
        let hw1 = 0xEAC0 | rn as u16;
        let hw2 = ((((amount >> 2) & 7) as u16) << 12) | ((rd as u16) << 8) |
            (((amount & 3) as u16) << 6) | ((top as u16) << 5) | rm as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_branch(from: u32, to: u32, link: bool, arm: bool, condition: Option<u32>) -> (u16, u16) {
        let delta = to.wrapping_sub(if arm { from.wrapping_add(4) & !3 } else { from.wrapping_add(4) });
        if let Some(c) = condition {
            let s = (delta >> 20) & 1;
            let j1 = (delta >> 18) & 1;
            let j2 = (delta >> 19) & 1;
            let imm6 = (delta >> 12) & 0x3F;
            let imm11 = (delta >> 1) & 0x7FF;
            let hw1 = 0xF000 | ((s as u16) << 10) | ((c as u16) << 6) | imm6 as u16;
            let hw2 = 0x8000 | ((j1 as u16) << 13) | ((j2 as u16) << 11) | imm11 as u16;
            return (hw1, hw2);
        }
        let s = (delta >> 24) & 1;
        let i1 = (delta >> 23) & 1;
        let i2 = (delta >> 22) & 1;
        let j1 = (!(i1 ^ s)) & 1;
        let j2 = (!(i2 ^ s)) & 1;
        let imm10 = (delta >> 12) & 0x3FF;
        let imm11 = (delta >> 1) & 0x7FF;
        let hw1 = 0xF000 | ((s as u16) << 10) | imm10 as u16;
        let bit14 = (link || arm) as u16;
        let bit12 = (!arm) as u16;
        let hw2 = 0x8000 | (bit14 << 14) | ((j1 as u16) << 13) | (bit12 << 12) |
            ((j2 as u16) << 11) | imm11 as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_imm(op: u32, s: u32, rn: u32, rd: u32, imm12: u32) -> (u16, u16) {
        let hw1 = 0xF000 | ((((imm12 >> 11) & 1) as u16) << 10) | ((op as u16) << 5) |
            ((s as u16) << 4) | rn as u16;
        let hw2 = ((((imm12 >> 8) & 7) as u16) << 12) | ((rd as u16) << 8) | (imm12 & 0xFF) as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_reg(op: u32, s: u32, rn: u32, rd: u32, rm: u32, kind: u32, amount: u32) -> (u16, u16) {
        let hw1 = 0xEA00 | ((op as u16) << 5) | ((s as u16) << 4) | rn as u16;
        let hw2 = ((((amount >> 2) & 7) as u16) << 12) | ((rd as u16) << 8) |
            (((amount & 3) as u16) << 6) | ((kind as u16) << 4) | rm as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_shift_reg(kind: u32, s: u32, rn: u32, rd: u32, rs: u32) -> (u16, u16) {
        let hw1 = 0xFA00 | ((kind as u16) << 5) | ((s as u16) << 4) | rn as u16;
        let hw2 = 0xF000 | ((rd as u16) << 8) | rs as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_extend_add(op: u32, rn: u32, rd: u32, rm: u32, rotate: u32) -> (u16, u16) {
        let hw1 = 0xFA00 | ((op as u16) << 4) | rn as u16;
        let hw2 = 0xF080 | ((rotate as u16) << 4) | ((rd as u16) << 8) | rm as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_reverse(op: u32, rd: u32, rm: u32) -> (u16, u16) {
        (0xFA90 | rm as u16, 0xF080 | ((op as u16) << 4) | ((rd as u16) << 8) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_clz(rd: u32, rm: u32) -> (u16, u16) {
        (0xFAB0 | rm as u16, 0xF080 | ((rd as u16) << 8) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mul(rd: u32, rn: u32, rm: u32, ra: u32) -> (u16, u16) {
        (0xFB00 | rn as u16, ((ra as u16) << 12) | ((rd as u16) << 8) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mull(signed: bool, accumulate: bool, lo: u32, hi: u32, rn: u32, rm: u32) -> (u16, u16) {
        let mut flags = 0x80u16;
        if !signed { flags |= 0x20; }
        if accumulate { flags |= 0x40; }
        (0xFB00 | flags | rn as u16, ((lo as u16) << 12) | ((hi as u16) << 8) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mem(load: bool, signed: bool, size: u32, rn: u32, rt: u32, imm12: u32) -> (u16, u16) {
        let hw1 = 0xF800 | ((signed as u16) << 8) | ((size as u16) << 5) | ((load as u16) << 4) |
            0x80 | rn as u16;
        (hw1, ((rt as u16) << 12) | (imm12 & 0xFFF) as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mem8(load: bool, signed: bool, size: u32, rn: u32, rt: u32, offset: i32,
                pre: bool, writeback: bool) -> (u16, u16) {
        let hw1 = 0xF800 | ((signed as u16) << 8) | ((size as u16) << 5) | ((load as u16) << 4) | rn as u16;
        let add = offset >= 0;
        let hw2 = ((rt as u16) << 12) | 0x800 | ((pre as u16) << 10) | ((add as u16) << 9) |
            ((writeback as u16) << 8) | (offset.unsigned_abs() & 0xFF) as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mem_reg(load: bool, signed: bool, size: u32, rn: u32, rt: u32, rm: u32, shift: u32) -> (u16, u16) {
        let hw1 = 0xF800 | ((signed as u16) << 8) | ((size as u16) << 5) | ((load as u16) << 4) | rn as u16;
        (hw1, ((rt as u16) << 12) | ((shift as u16) << 4) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_double(load: bool, rn: u32, rt: u32, rt2: u32, offset: u32,
                  pre: bool, add: bool, writeback: bool) -> (u16, u16) {
        let hw1 = 0xE840 | ((pre as u16) << 8) | ((add as u16) << 7) | ((writeback as u16) << 5) |
            ((load as u16) << 4) | rn as u16;
        (hw1, ((rt as u16) << 12) | ((rt2 as u16) << 8) | ((offset >> 2) & 0xFF) as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_multiple(load: bool, rn: u32, list: u32, increment: bool, before: bool, writeback: bool) -> (u16, u16) {
        let kind = if increment && !before { 1u16 } else if !increment && before { 2u16 } else { panic!() };
        (0xE800 | (kind << 7) | ((writeback as u16) << 5) | ((load as u16) << 4) | rn as u16, list as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_table(half: bool, rn: u32, rm: u32) -> (u16, u16) {
        (0xE8D0 | rn as u16, 0xF000 | ((half as u16) << 4) | rm as u16)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_exclusive(load: bool, width: u32, rn: u32, rt: u32, rt2: u32, rd: u32, offset: u32) -> (u16, u16) {
        if width == 4 {
            let hw1 = 0xE840 | ((load as u16) << 4) | rn as u16;
            (hw1, ((rt as u16) << 12) | (((if load { 15 } else { rd }) as u16) << 8) |
                ((offset >> 2) & 0xFF) as u16)
        } else {
            let hw1 = 0xE8C0 | ((load as u16) << 4) | rn as u16;
            let hw2 = match width {
                1 | 2 => {
                    let op = if width == 1 { 4u16 } else { 5u16 };
                    ((rt as u16) << 12) | (15 << 8) | (op << 4) | (if load { 15 } else { rd }) as u16
                }
                _ => ((rt as u16) << 12) | ((rt2 as u16) << 8) | (7 << 4) | (if load { 15 } else { rd }) as u16,
            };
            (hw1, hw2)
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_insert(rd: u32, rn: u32, lsb: u32, width: u32) -> (u16, u16) {
        let msb = lsb + width - 1;
        let hw1 = 0xF200 | (0x16 << 4) | rn as u16;
        let hw2 = ((((lsb >> 2) & 7) as u16) << 12) | ((rd as u16) << 8) |
            (((lsb & 3) as u16) << 6) | (msb & 31) as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_bitfield(signed: bool, rd: u32, rn: u32, lsb: u32, width: u32) -> (u16, u16) {
        let op = if signed { 28u16 } else { 20u16 };
        let hw1 = 0xF200 | (op << 4) | rn as u16;
        let hw2 = ((((lsb >> 2) & 7) as u16) << 12) | ((rd as u16) << 8) |
            (((lsb & 3) as u16) << 6) | ((width - 1) & 31) as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    fn t32_mov(rd: u32, value: u32, top: bool) -> (u16, u16) {
        let op = if top { 12u16 } else { 4u16 };
        let i = ((value >> 11) & 1) as u16;
        let hw1 = 0xF200 | (op << 4) | (i << 10) | ((value >> 12) & 15) as u16;
        let hw2 = ((((value >> 8) & 7) as u16) << 12) | ((rd as u16) << 8) | (value & 0xFF) as u16;
        (hw1, hw2)
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_runs_a_straight_arm_block_and_matches_the_interpreter() {
        let words = [
            0xe1a0_0000u32, // nop (mov r0,r0)
            0xe3a0_1007,    // mov r1,#7
            0xe081_2001,    // add r2,r1,r1
            0xe292_3001,    // adds r3,r2,#1
            0xe353_0008,    // cmp r3,#8
            0xeaff_ffff,    // b next
        ];
        let bytes: Vec<u8> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
        reference.registers[0] = 5;
        tested.registers[0] = 5;
        compile_native_block(&mut reference, &mut tested);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(6);
        let b = tested.run(6);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[1], tested.registers[2], tested.registers[3], tested.registers[15]),
                   (5, 7, 14, 15, 0x1018));
        assert_eq!(x64_support::statistics(&tested)[0], 6);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_data_processing_and_flags_match_the_interpreter() {
        let ops = [
            arm_dp_reg(4, 1, 0, 4, 1, 0, 0),        // adds r4,r0,r1
            arm_dp_reg(5, 1, 4, 5, 2, 0, 0),        // adcs r5,r4,r2
            arm_dp_reg(6, 1, 1, 6, 2, 0, 0),        // sbcs r6,r1,r2
            arm_dp_imm(3, 1, 2, 7, 0, 0),           // rsbs r7,r2,#0
            arm_dp_reg(7, 1, 3, 8, 2, 0, 0),        // rscs r8,r3,r2
            arm_dp_imm(13, 1, 0, 9, 2, 1),          // movs r9,#0x80000000
            arm_dp_imm(15, 1, 0, 10, 0, 0),         // mvns r10,#0
            arm_dp_reg(0, 1, 0, 11, 1, 0, 1),       // ands r11,r0,r1,lsl #1
            arm_dp_reg(12, 1, 0, 12, 1, 3, 1),      // orrs r12,r0,r1,ror #1
            arm_dp_reg(1, 1, 2, 0, 3, 1, 0),        // eors r0,r2,r3,lsr #32
            arm_dp_reg(13, 1, 0, 1, 2, 3, 0),       // movs r1,r2,rrx
            arm_dp_reg(14, 1, 0, 2, 1, 0, 0),       // bics r2,r0,r1
            arm_dp_reg(8, 1, 0, 0, 1, 0, 0),        // tst r0,r1
            arm_dp_reg(9, 1, 0, 0, 0, 0, 1),        // teq r0,r0,lsl #1
            arm_dp_imm(10, 1, 4, 0, 16, 0),         // cmp r4,#16
            arm_dp_reg(11, 1, 1, 0, 2, 0, 0),       // cmn r1,r2
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.context[1] = 0xA000_0000;
            cpu.registers[0] = 0x8000_0001;
            cpu.registers[1] = 3;
            cpu.registers[2] = 0x7FFF_FFFF;
            cpu.registers[3] = 0xFFFF_FFFF;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[4], tested.registers[15]), (0x8000_0004, 0x1000 + count * 4));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_register_shifts_and_multiplies_match_the_interpreter() {
        let ops = [
            arm_dp_regshift(4, 0, 0, 4, 1, 0, 5),    // add r4,r0,r1,lsl r5
            arm_dp_regshift(2, 1, 0, 6, 1, 1, 7),    // subs r6,r0,r1,lsr r7
            arm_dp_regshift(12, 1, 2, 8, 3, 3, 5),   // orrs r8,r2,r3,ror r5
            arm_dp_regshift(13, 1, 0, 9, 0, 2, 7),   // movs r9,r0,asr r7
            arm_dp_regshift(13, 1, 0, 10, 2, 0, 5),  // movs r10,r2,lsl r5
            arm_dp_reg(0, 1, 0, 11, 1, 3, 0),        // ands r11,r0,r1,rrx
            arm_mul(12, 1, 2, false),                // mul r12,r1,r2
            arm_mul(13, 0, 3, true),                 // muls r13,r0,r3
            arm_mull(false, true, true, 0, 1, 0, 2), // umlals r0,r1,r0,r2
            arm_mull(true, true, true, 3, 4, 0, 2),  // smlals r3,r4,r0,r2
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.context[1] = 0x5000_0000;
            cpu.registers[0] = 0x8000_0001;
            cpu.registers[1] = 0x0000_0003;
            cpu.registers[2] = 0x7FFF_FFFF;
            cpu.registers[3] = 0xFFFF_FFFD;
            cpu.registers[4] = 0xFFFF_FFFF;
            cpu.registers[5] = 5;
            cpu.registers[7] = 5;
            cpu.registers[8] = 0x1111_1111;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[15], 0x1000 + count * 4);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_large_register_shifts_and_byte_saturation_match_arm() {
        let (bytes, count) = arm_code(&[
            arm_dp_regshift(12, 0, 4, 5, 0, 0, 1), // orr r5,r4,r0,lsl r1
            arm_dp_regshift(13, 0, 0, 6, 0, 1, 1), // mov r6,r0,lsr r1
            arm_dp_regshift(13, 0, 0, 7, 0, 2, 1), // mov r7,r0,asr r1
            arm_dp_regshift(13, 0, 0, 8, 0, 3, 1), // mov r8,r0,ror r1
            0xe663_2ff2, // uqsub8 r2,r3,r2
        ]);
        for amount in [0, 31, 32, 33, 64, 255, 256] {
            let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
                cpu.context[1] = 0x3000_0000;
                cpu.registers[0] = 0x8000_0001;
                cpu.registers[1] = amount;
                cpu.registers[2] = 0x0203_1010;
                cpu.registers[3] = 0x0123_10ff;
                cpu.registers[4] = 2;
            });
            assert_eq!(stats[0], count as u64);
            assert_eq!(tested.registers[2], 0x0020_00ef);
            assert_eq!(tested.context[1] as u32, 0x3000_0000);
            if (32..256).contains(&amount) {
                assert_eq!(&tested.registers[5..8], &[2, 0, u32::MAX]);
            }
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_vector_load_store_matches_interpreter_and_guards_pages() {
        let ops = [
            0xedd3_0b00, // vldr d16,[r3]
            0xedc3_0b02, // vstr d16,[r3,#8]
            0xed531a01, // vldr s3,[r3,#-4]
            0xed511b02, // vldr d17,[r1,#-8]
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[81] = 1 << 30;
            cpu.registers[1] = 0x8048;
            cpu.registers[3] = 0x8020;
            cpu.ram[0x801c..0x8020].copy_from_slice(&0x1122_3344u32.to_le_bytes());
            cpu.ram[0x8020..0x8028].copy_from_slice(&[0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]);
            cpu.ram[0x8040..0x8048].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(&tested.ram[0x8028..0x8030], &[0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]);
        assert_eq!((tested.registers[48], tested.registers[49]), (0x5566_7788, 0x1122_3344));
        assert_eq!(tested.registers[19], 0x1122_3344);
        assert_eq!((tested.registers[50], tested.registers[51]), (0x0403_0201, 0x0807_0605));
        assert_eq!((tested.registers[1], tested.registers[3]), (0x8048, 0x8020));

        let mut code = ThumbCode::new();
        code.t32((0xf921, 0x022d)); // vld1.8 {d0,d1,d2,d3},[r1:0x80]!
        code.t32((0xf90c, 0x022d)); // vst1.8 {d0,d1,d2,d3},[ip:0x80]!
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[12] = 0x8040;
            cpu.registers[1] = 0x8000;
            cpu.registers[81] = 1 << 30;
            for i in 0..32 { cpu.ram[0x8000 + i] = 0x40 + i as u8; }
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(&tested.ram[0x8040..0x8060], &tested.ram[0x8000..0x8020]);
        assert_eq!((tested.registers[1], tested.registers[12]), (0x8020, 0x8060));

        let mut code = ThumbCode::new();
        code.t32((0xedd3, 0x0b00)); // vldr d16,[r3]
        code.t32((0xedc3, 0x0b02)); // vstr d16,[r3,#8]
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[3] = 0x8020;
            cpu.registers[81] = 1 << 30;
            cpu.ram[0x8020..0x8028].copy_from_slice(&[8, 7, 6, 5, 4, 3, 2, 1]);
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(&tested.ram[0x8028..0x8030], &[8, 7, 6, 5, 4, 3, 2, 1]);

        let ops = [0xf463_eaad, 0xf44e_aaad]; // vld1.32 {d30,d31},[r3:0x80]!; vst1.32 {d26,d27},[lr:0x80]!
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[3] = 0x8000;
            cpu.registers[14] = 0x8040;
            cpu.registers[81] = 1 << 30;
            for i in 0..16 { cpu.ram[0x8000 + i] = 0x10 + i as u8; }
            cpu.registers[16 + 26 * 2..16 + 26 * 2 + 4].copy_from_slice(&[0xA1A2_A3A4, 0xB1B2_B3B4, 0xC1C2_C3C4, 0xD1D2_D3D4]);
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[3], tested.registers[14]), (0x8010, 0x8050));
        assert_eq!(&tested.ram[0x8040..0x8050], &[0xA4, 0xA3, 0xA2, 0xA1, 0xB4, 0xB3, 0xB2, 0xB1, 0xC4, 0xC3, 0xC2, 0xC1, 0xD4, 0xD3, 0xD2, 0xD1]);

        // Lazy FPEXC enable stops before touching registers or memory.
        let ops = [0xedd3_0b00]; // vldr d16,[r3]
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[3] = 0x8020;
            cpu.registers[48] = 0xDEAD_BEEF;
            cpu.ram[0x8020..0x8028].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        });
        assert_eq!(stats[0], 1);
        assert_eq!((tested.registers[48], tested.registers[15]), (0xDEAD_BEEF, 0x1004));

        // A transfer across the end of a page leaves the instruction to Swift.
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[81] = 1 << 30;
            cpu.registers[3] = 0x8FFC;
            cpu.registers[48] = 0xDEAD_BEEF;
        });
        assert_eq!(stats[0], 1);
        assert_eq!((tested.registers[48], tested.registers[15]), (0xDEAD_BEEF, 0x1004));

        // Storing into the block's own code page exits before changing it.
        let ops = [0xedc3_0b00]; // vstr d16,[r3]
        let (bytes, count) = arm_code(&ops);
        let code_copy = bytes.clone();
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[81] = 1 << 30;
            cpu.registers[3] = 0x1000;
            cpu.registers[48] = 0x1234_5678;
            cpu.registers[49] = 0x9ABC_DEF0;
            cpu.write_denied.push(0x1000);
        });
        assert_eq!(stats[0], 1);
        assert_eq!(tested.registers[15], 0x1004);
        assert_eq!(&tested.ram[0x1000..0x1000 + code_copy.len()], &code_copy[..]);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb_preload_hints_do_not_access_memory() {
        let mut code = ThumbCode::new();
        code.t32((0xf893, 0xf040)); // pld [r3,#64]
        code.t32((0xf993, 0xf040)); // pli [r3,#64]
        code.t16(0x2007); // movs r0,#7
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| cpu.registers[3] = 0xa000_0000);
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[0], tested.registers[3]), (7, 0xa000_0000));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_conflicting_slots_restore_displaced_blocks_without_recompiling() {
        let mut cpu = Cpu::new();
        // Two PCs with the same index, in both ARM and Thumb state. The
        // second PC needs a sparse identity RAM mapping beyond 64 MiB.
        let other = 0x1000u32 ^ 0x0400_4004;
        cpu.ram.resize(0x0400_6000, 0);
        cpu.ram[..4].copy_from_slice(&2u32.to_le_bytes());
        cpu.context[0xf8 / 8] = 1u64 << 32; // MMU enabled
        cpu.ram[0x1000..0x1004].copy_from_slice(&0xE3A0_0001u32.to_le_bytes()); // ARM mov r0,#1
        cpu.ram[other as usize..other as usize + 4].copy_from_slice(&0xE3A0_2003u32.to_le_bytes()); // ARM mov r2,#3
        cpu.warm = vec![0x1000, other & !4095];
        cpu.enable_native();
        let visit = |cpu: &mut Cpu, pc: u32, thumb: bool| {
            cpu.registers[15] = pc;
            cpu.context[1] = if thumb { 1u64 << 32 } else { 0 };
            cpu.run(1)
        };
        let keys = [(0x1000, false), (0x1000, true), (other, false), (other, true)];
        for (i, (pc, thumb)) in keys.iter().copied().enumerate() {
            for _ in 0..4 { visit(&mut cpu, pc, thumb); }
            let stats = x64_support::statistics(&cpu);
            assert_eq!(stats[2], i as u64 + 1, "key {i} did not compile");
        }
        let before = x64_support::statistics(&cpu);
        for (i, (pc, thumb)) in keys.iter().copied().enumerate() {
            visit(&mut cpu, pc, thumb);
            let stats = x64_support::statistics(&cpu);
            assert_eq!(stats[2], before[2], "key {i} was recompiled instead of restored");
            assert_eq!(stats[1], before[1] + i as u64 + 1, "key {i} did not enter restored code");
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_direct_chaining_between_blocks_matches_the_interpreter() {
        let words = [
            0xE290_0001u32, // adds r0,r0,#1
            arm_branch(14, false, 0x1004, 0x1008),
            0xE290_0001, // adds r0,r0,#1
            arm_branch(14, false, 0x100C, 0x1000),
        ];
        let bytes: Vec<_> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
        reference.registers[0] = 0;
        tested.registers[0] = 0;
        for pc in [0x1008u32, 0x1000] {
            for _ in 0..4 {
                reference.registers[15] = pc;
                tested.registers[15] = pc;
                let a = reference.run(1);
                let b = tested.run(1);
                compare_cpus(&reference, &tested, a, b);
            }
        }
        assert_eq!(x64_support::statistics(&tested)[2], 2);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(100);
        let b = tested.run(100);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!(tested.registers[0], 58);
        assert_eq!(x64_support::statistics(&tested)[2], 2);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_mla_reads_addend_before_writeback_and_mlas_preserves_cv() {
        for (addend, expected, flags) in [
            (2, 0, 0x7000_0000),
            (1, u32::MAX, 0xb000_0000),
            (3, 1, 0x3000_0000),
        ] {
            let (bytes, count) = arm_code(&[
                0xe032_2493, // mlas r2,r3,r4,r2
                0xe026_6493, // mla r6,r3,r4,r6
                0x0027_7493, // mlaeq r7,r3,r4,r7
            ]);
            let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
                cpu.context[1] = 0x3000_0000;
                cpu.registers[2] = addend;
                cpu.registers[3] = u32::MAX;
                cpu.registers[4] = 2;
                cpu.registers[6] = 7;
                cpu.registers[7] = 8;
            });
            assert_eq!(stats[0], count as u64);
            assert_eq!(tested.registers[2], expected);
            assert_eq!(tested.registers[6], 5);
            assert_eq!(tested.registers[7], if expected == 0 { 6 } else { 8 });
            assert_eq!(tested.context[1] as u32, flags);
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_cache_maintenance_keeps_chaining_but_tlb_invalidation_exits() {
        let (bytes, count) = arm_code(&[
            0xee07_0f3b, // mcr p15,0,r0,c7,c11,1 (clean by MVA to PoU)
            0xe280_0040, // add r0,r0,#64
            0xee07_0f35, // mcr p15,0,r0,c7,c5,1 (invalidate I-cache by MVA)
            0xee08_0f37, // mcr p15,0,r0,c8,c7,1 (invalidate TLB by MVA)
            0xe280_0040,
        ]);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |_| {});
        assert_eq!(stats[0], 4);
        assert_eq!((tested.registers[0], tested.registers[15]), (64, 0x1010));
        assert_eq!(tested.context[12] >> 32, 1);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_multiply_long_overlapping_writes_and_cv_preservation() {
        let words = [
            0xE0B1_0290u32, // umlals r0,r1,r0,r2
            0xE0D4_3290,    // smulls r3,r4,r0,r2
        ];
        let mut ops = vec![];
        for word in words {
            ops.push(word);
        }
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.context[1] = 0x3000_0000;
            cpu.registers[0] = 0x8000_0000;
            cpu.registers[1] = u32::MAX;
            cpu.registers[2] = 1;
            cpu.registers[3] = 0;
            cpu.registers[4] = 0;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[0], tested.registers[1], tested.registers[3], tested.registers[4]),
                   (0, 0, 0, 0));
        assert_eq!(tested.context[1] as u32, 0x7000_0000);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_loads_and_stores_match_the_interpreter() {
        let ops = [
            arm_mem(false, false, 1, 0, 4, true, false),   // str r0,[r1,#4]
            arm_mem(false, true, 1, 0, 1, true, false),    // strb r0,[r1,#1]
            arm_extra(false, 2, false, 1, 0, 2, true, true, false, false), // strh r0,[r1,#2]
            arm_mem(true, true, 1, 3, 1, true, false),     // ldrb r3,[r1,#1]
            arm_extra(true, 2, false, 1, 13, 2, true, true, false, false), // ldrh r13,[r1,#2]
            arm_mem(false, true, 1, 6, 9, true, false),    // strb r6,[r1,#9]
            arm_extra(true, 1, true, 1, 5, 9, true, true, false, false), // ldrsb r5,[r1,#9]
            arm_extra(false, 2, false, 1, 12, 10, true, true, false, false), // strh r12,[r1,#10]
            arm_extra(true, 2, true, 1, 7, 10, true, true, false, false), // ldrsh r7,[r1,#10]
            arm_extra(false, 8, false, 1, 8, 16, true, true, false, false), // strd r8,r9,[r1,#16]
            arm_extra(true, 8, false, 1, 10, 16, true, true, false, false), // ldrd r10,r11,[r1,#16]
            arm_mem(true, false, 1, 12, 4, true, true),    // ldr r12,[r1,#4]!
            arm_mem(true, false, 1, 0, 4, false, true),    // ldr r0,[r1],#4
            arm_mem(true, false, 1, 2, -4, true, false),   // ldr r2,[r1,#-4]
            arm_mem_reg(true, false, 1, 4, 14, 0, 2, true, true, false), // ldr r4,[r1,r14,lsl #2]
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[0] = 0x1122_3344;
            cpu.registers[1] = 0x8000;
            cpu.registers[6] = 0x80;
            cpu.registers[8] = 0x5566_7788;
            cpu.registers[9] = 0x99AA_BBCC;
            cpu.registers[12] = 0x8000;
            cpu.registers[14] = 1;
            cpu.ram[0x800C..0x8010].copy_from_slice(&0xCAFE_BABEu32.to_le_bytes());
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[0], 0x1122_3344);
        assert_eq!(tested.registers[1], 0x8008);
        assert_eq!((tested.registers[2], tested.registers[3], tested.registers[4], tested.registers[5]),
                   (0x1122_3344, 0x44, 0xCAFE_BABE, 0xFFFF_FF80));
        assert_eq!((tested.registers[7], tested.registers[13]), (0xFFFF_8000, 0x3344));
        assert_eq!((tested.registers[8], tested.registers[9], tested.registers[10], tested.registers[11]),
                   (0x5566_7788, 0x99AA_BBCC, 0x5566_7788, 0x99AA_BBCC));
        assert_eq!(tested.registers[12], 0x1122_3344);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb16_data_processing_matches_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t16(0x2081); // movs r0,#0x81
        code.t16(0x3001); // adds r0,#1
        code.t16(0x3903); // subs r1,#3
        code.t16(0x1842); // adds r2,r0,r1
        code.t16(0x1A52); // subs r2,r2,r1
        code.t16(0x0043); // lsls r3,r0,#1
        code.t16(0x0F94); // lsrs r4,r2,#30
        code.t16(0x1105); // asrs r5,r0,#4
        code.t16(0x4010); // ands r0,r2
        code.t16(0x4301); // orrs r1,r0
        code.t16(0x404A); // eors r2,r1
        code.t16(0x43D3); // mvns r3,r2
        code.t16(0x434C); // muls r4,r1
        code.t16(0x4095); // lsls r5,r2
        code.t16(0xB2C6); // uxtb r6,r0
        code.t16(0xBA0F); // rev r7,r1
        code.t16(0x4680); // mov r8,r0
        code.t16(0x4488); // add r8,r1
        code.t16(0x4580); // cmp r8,r0
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x5000_0000 | (1u64 << 32);
            cpu.registers[0] = 0xCAFE_BABE;
            cpu.registers[1] = 0x1234_5603;
            cpu.registers[2] = 0x1111_1111;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
        assert_eq!(tested.registers[8], tested.registers[0].wrapping_add(tested.registers[1]));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb16_memory_stack_and_writeback_match_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t16(0x6050); // str r0,[r2,#4]
        code.t16(0x6851); // ldr r1,[r2,#4]
        code.t16(0x7050); // strb r0,[r2,#1]
        code.t16(0x7853); // ldrb r3,[r2,#1]
        code.t16(0x8050); // strh r0,[r2,#2]
        code.t16(0x8854); // ldrh r4,[r2,#2]
        code.t16(0x51A8); // str r0,[r5,r6]
        code.t16(0x59AF); // ldr r7,[r5,r6]
        code.t16(0xB405); // push {r0,r2}
        code.t16(0xBC41); // pop {r0,r6}
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[0] = 0x1122_3344;
            cpu.registers[1] = 0xAAAA_5555;
            cpu.registers[2] = 0x8000;
            cpu.registers[5] = 0x8008;
            cpu.registers[6] = 4;
            cpu.registers[13] = 0x9000;
            cpu.registers[14] = 0xDEAD_BEEF;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[1], tested.registers[3], tested.registers[4], tested.registers[7]),
                   (0x1122_3344, 0x44, 0x3344, 0x1122_3344));
        assert_eq!((tested.registers[0], tested.registers[6], tested.registers[13]),
                   (0x1122_3344, 0x8000, 0x9000));
        assert_eq!(&tested.ram[0x8FF8..0x9000],
                   &[0x44, 0x33, 0x22, 0x11, 0x00, 0x80, 0x00, 0x00]);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb32_alu_bitfields_shifts_and_wide_moves_match_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t32(t32_mov(0, 0xABCD, false));          // movw r0,#0xabcd
        code.t32(t32_mov(0, 0x1234, true));           // movt r0,#0x1234
        code.t32(t32_imm(2, 1, 15, 1, 0x55));         // movs.w r1,#0x55
        code.t32(t32_imm(8, 1, 0, 2, 0x10));          // adds.w r2,r0,#0x10
        code.t32(t32_imm(13, 1, 2, 2, 0x20));         // subs.w r2,r2,#0x20
        code.t32(t32_imm(1, 1, 0, 3, 0xF0));          // bics.w r3,r0,#0xf0
        code.t32(t32_imm(3, 0, 15, 4, 0xF0));         // mvn.w r4,#0xf0
        code.t32(t32_imm(4, 1, 2, 5, 0x0F));          // eors.w r5,r2,#0xf
        code.t32(t32_imm(10, 1, 1, 6, 1));            // adcs.w r6,r1,#1
        code.t32(t32_imm(11, 1, 1, 7, 2));            // sbcs.w r7,r1,#2
        code.t32(t32_imm(0, 1, 0, 15, 0x0F));         // tst.w r0,#0xf
        code.t32(t32_imm(13, 1, 0, 15, 0x10));        // cmp.w r0,#0x10
        code.t32(t32_reg(2, 1, 0, 8, 1, 0, 3));       // orrs.w r8,r0,r1,lsl #3
        code.t32(t32_reg(13, 1, 0, 9, 1, 1, 5));      // subs.w r9,r0,r1,lsr #5
        code.t32(t32_reg(10, 1, 0, 10, 1, 3, 1));     // adcs.w r10,r0,r1,ror #1
        code.t32(t32_shift_reg(0, 1, 0, 11, 12));     // lsls.w r11,r0,r12
        code.t32(t32_shift_reg(3, 1, 0, 12, 14));     // rors.w r12,r0,r14
        code.t32(t32_insert(0, 1, 4, 8));             // bfi r0,r1,#4,#8
        code.t32(t32_insert(0, 15, 8, 4));            // bfc r0,#8,#4
        code.t32(t32_bitfield(false, 3, 0, 4, 8));    // ubfx r3,r0,#4,#8
        code.t32(t32_bitfield(true, 4, 0, 4, 8));     // sbfx r4,r0,#4,#8
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x3000_0000 | (1u64 << 32);
            cpu.registers[12] = 3;
            cpu.registers[14] = 4;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[1], 0x55);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb32_extend_reverse_clz_and_multiply_match_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t32(t32_extend_add(0, 1, 2, 0, 1));      // sxtah.w r2,r1,r0,ror #8
        code.t32(t32_extend_add(1, 1, 3, 0, 0));      // uxtah.w r3,r1,r0
        code.t32(t32_extend_add(4, 1, 4, 0, 2));      // sxtab.w r4,r1,r0,ror #16
        code.t32(t32_extend_add(5, 15, 5, 0, 0));     // uxtab.w r5,r15,r0
        code.t32(t32_reverse(0, 6, 0));               // rev.w r6,r0
        code.t32(t32_clz(10, 0));                     // clz r10,r0
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x6000_0000 | (1u64 << 32);
            cpu.registers[0] = 0xF1A2_B3C4;
            cpu.registers[1] = 0x8000_0003;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);

        let mut code = ThumbCode::new();
        code.t32(t32_reverse(1, 6, 0));               // rev16.w r6,r0
        code.t32(t32_reverse(2, 7, 0));               // rbit r7,r0
        code.t32(t32_reverse(3, 8, 0));               // revsh.w r8,r0
        let (bytes, count) = code.finish();
        let (_, tested, _) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x6000_0000 | (1u64 << 32);
            cpu.registers[0] = 0xF1A2_B3C4;
        });
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
        assert_eq!(tested.registers[6], 0xA2F1_C4B3);

        let mut code = ThumbCode::new();
        code.t32(t32_mul(11, 1, 0, 15));               // mul r11,r1,r0
        code.t32(t32_mul(12, 1, 0, 2));                // mla r12,r1,r0,r2
        code.t32(t32_mull(false, false, 4, 5, 1, 2));  // umull r4,r5,r1,r2
        code.t32(t32_mull(true, false, 6, 7, 0, 1));   // smull r6,r7,r0,r1
        code.t32(t32_mull(true, true, 8, 9, 2, 3));    // smlal r8,r9,r2,r3
        code.t32(t32_mull(false, true, 14, 10, 2, 3)); // umlal r14,r10,r2,r3
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x6000_0000 | (1u64 << 32);
            cpu.registers[0] = 0xF1A2_B3C4;
            cpu.registers[1] = 0x8000_0003;
            cpu.registers[2] = 5;
            cpu.registers[3] = 7;
            cpu.registers[8] = 17;
            cpu.registers[9] = 19;
            cpu.registers[10] = 23;
            cpu.registers[14] = 29;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb32_memory_doubleword_and_multiple_match_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t32(t32_mem(false, false, 2, 13, 0, 4));        // str.w r0,[sp,#4]
        code.t32(t32_mem8(false, false, 1, 13, 1, -2, true, false)); // strh.w r1,[sp,#-2]
        code.t32(t32_mem8(true, false, 1, 13, 3, -2, true, false));  // ldrh.w r3,[sp,#-2]
        code.t32(t32_mem_reg(false, false, 2, 13, 0, 12, 0)); // str.w r0,[sp,r12]
        code.t32(t32_mem_reg(true, false, 2, 13, 4, 12, 0));  // ldr.w r4,[sp,r12]
        code.t32(t32_double(false, 11, 0, 1, 8, true, true, false)); // strd r0,r1,[r11,#8]
        code.t32(t32_double(true, 11, 8, 9, 8, true, true, true));   // ldrd r8,r9,[r11,#8]!
        code.t32(t32_multiple(false, 6, 0x14, true, false, true));   // stmia r6!,{r2,r4}
        code.t32(t32_multiple(true, 7, 0x03, true, false, true));    // ldmia r7!,{r0,r1}
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[0] = 0x1122_3344;
            cpu.registers[1] = 0x5566_7788;
            cpu.registers[2] = 0x99AA_BBCC;
            cpu.registers[3] = 0xDDEE_FF00;
            cpu.registers[4] = 0xA1B2_C3D4;
            cpu.registers[6] = 0x8060;
            cpu.registers[7] = 0x8060;
            cpu.registers[11] = 0x8010;
            cpu.registers[12] = 0;
            cpu.registers[13] = 0x8000;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[3], tested.registers[8], tested.registers[9]),
                   (0x7788, 0x1122_3344, 0x5566_7788));
        assert_eq!((tested.registers[4], tested.registers[11], tested.registers[6], tested.registers[7]),
                   (0x1122_3344, 0x8018, 0x8068, 0x8068));
        assert_eq!((tested.registers[0], tested.registers[1]), (0x99AA_BBCC, 0x1122_3344));
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_block_data_transfer_modes_match_the_interpreter() {
        let ops = [
            arm_multiple(false, 4, 0x003, true, false, true),  // stmia r4!,{r0,r1}
            arm_multiple(false, 5, 0x003, true, true, true),   // stmib r5!,{r0,r1}
            arm_multiple(false, 6, 0x003, false, false, true), // stmda r6!,{r0,r1}
            arm_multiple(false, 7, 0x003, false, true, true),  // stmdb r7!,{r0,r1}
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[0] = 0x1111_1111;
            cpu.registers[1] = 0x2222_2222;
            cpu.registers[4] = 0x8000;
            cpu.registers[5] = 0x8020;
            cpu.registers[6] = 0x8040;
            cpu.registers[7] = 0x8060;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[4], tested.registers[5], tested.registers[6], tested.registers[7]),
                   (0x8008, 0x8028, 0x8038, 0x8058));
        assert_eq!(u32::from_le_bytes(tested.ram[0x8000..0x8004].try_into().unwrap()), 0x1111_1111);
        assert_eq!(u32::from_le_bytes(tested.ram[0x8004..0x8008].try_into().unwrap()), 0x2222_2222);
        assert_eq!(u32::from_le_bytes(tested.ram[0x8024..0x8028].try_into().unwrap()), 0x1111_1111);
        assert_eq!(u32::from_le_bytes(tested.ram[0x8028..0x802C].try_into().unwrap()), 0x2222_2222);
        assert_eq!(u32::from_le_bytes(tested.ram[0x803C..0x8040].try_into().unwrap()), 0x1111_1111);
        assert_eq!(u32::from_le_bytes(tested.ram[0x8040..0x8044].try_into().unwrap()), 0x2222_2222);
        assert_eq!(u32::from_le_bytes(tested.ram[0x8058..0x805C].try_into().unwrap()), 0x1111_1111);
        assert_eq!(u32::from_le_bytes(tested.ram[0x805C..0x8060].try_into().unwrap()), 0x2222_2222);

        let ops = [
            arm_multiple(true, 1, 0x060, true, false, false),  // ldmia r1,{r5,r6}
            arm_multiple(true, 2, 0x180, true, true, false),   // ldmib r2,{r7,r8}
            arm_multiple(true, 3, 0x600, false, false, false), // ldmda r3,{r9,r10}
            arm_multiple(true, 4, 0x1800, false, true, false), // ldmdb r4,{r11,r12}
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[1] = 0x8000;
            cpu.registers[2] = 0x81FC;
            cpu.registers[3] = 0x8304;
            cpu.registers[4] = 0x8408;
            for (address, value) in [(0x8000, 0xA0u32), (0x8004, 0xB0), (0x8200, 0xC0), (0x8204, 0xD0),
                                     (0x8300, 0xE0), (0x8304, 0xF0), (0x8400, 0x1234), (0x8404, 0x5678)] {
                cpu.ram[address..address + 4].copy_from_slice(&value.to_le_bytes());
            }
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[1], tested.registers[2], tested.registers[3], tested.registers[4]),
                   (0x8000, 0x81FC, 0x8304, 0x8408));
        assert_eq!((tested.registers[5], tested.registers[6], tested.registers[7], tested.registers[8]),
                   (0xA0, 0xB0, 0xC0, 0xD0));
        assert_eq!((tested.registers[9], tested.registers[10], tested.registers[11], tested.registers[12]),
                   (0xE0, 0xF0, 0x1234, 0x5678));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_load_to_pc_literal_and_branch_exchange_match_the_interpreter() {
        let bytes = [0xE1A0_0000u32, arm_mem(true, false, 1, 15, 0, true, false)]
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<u8>>();
        for target in [0x1800u32, 0x1801] {
            let (_, tested, stats) = exercise_native(&bytes, 2, false, move |cpu| {
                cpu.registers[1] = 0x8000;
                cpu.ram[0x8000..0x8004].copy_from_slice(&target.to_le_bytes());
            });
            assert_eq!(stats[0], 2);
            assert_eq!(tested.registers[15], 0x1800);
            assert_eq!((tested.context[1] >> 32) as u32, target & 1);
        }

        let ops = [arm_mem(true, false, 15, 0, 0x7F4, true, false)];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.ram[0x1800..0x1804].copy_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[0], 0xDEAD_BEEF);

        let bytes = [0xE1A0_0000u32, 0xE12F_FF30u32 | 0] // nop; blx r0
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<u8>>();
        let (_, tested, stats) = exercise_native(&bytes, 2, false, |cpu| {
            cpu.registers[0] = 0x1801;
        });
        assert_eq!(stats[0], 2);
        assert_eq!((tested.registers[14], tested.registers[15], (tested.context[1] >> 32) as u32),
                   (0x1008, 0x1800, 1));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb_bx_pc_enters_the_aligned_arm_veneer() {
        // nop; nop; bx pc; padding; mov r0, #42
        let bytes = [0xBF00u16, 0xBF00, 0x4778, 0xDE00, 0x002A, 0xE3A0]
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<_>>();
        let (_, tested, stats) = exercise_native(&bytes, 4, true, |cpu| cpu.registers[14] = 0x55);
        assert!(stats[0] >= 3);
        assert_eq!((tested.context[1] >> 32) as u32, 0);
        assert_eq!((tested.registers[0], tested.registers[14], tested.registers[15]), (42, 0x55, 0x100c));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_condition_codes_match_the_interpreter() {
        let mut ops = Vec::new();
        for cond in 0..14u32 {
            ops.push((arm_dp_imm(13, 0, 0, cond, 1, 0) & 0x0FFF_FFFF) | (cond << 28));
        }
        let (bytes, count) = arm_code(&ops);
        for flags in 0..16u32 {
            let initial = flags << 28;
            let (_, tested, stats) = exercise_native(&bytes, count, false, move |cpu| {
                cpu.context[1] = initial as u64;
                for register in 0..14 {
                    cpu.registers[register] = 0;
                }
            });
            assert_eq!(stats[0], count as u64);
            assert_eq!(tested.context[1] as u32, initial);
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_conditional_branch_taken_and_not_taken_match_the_interpreter() {
        let words = [
            0xE1A0_0000u32,             // nop
            0xE350_0000,                // cmp r0,#0
            arm_branch(0, false, 0x1008, 0x1010), // beq +0x1010
            0xE3A0_1011,                // mov r1,#0x11
            0xE3A0_2022,                // mov r2,#0x22
            arm_branch(14, false, 0x1014, 0x1018), // b next
        ];
        let bytes: Vec<u8> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        for (initial, pc, r1) in [(0u32, 0x1018u32, 0x33u32), (1, 0x1014, 0x11)] {
            let (_, tested, stats) = exercise_native(&bytes, 5, false, move |cpu| {
                cpu.registers[0] = initial;
                cpu.registers[1] = 0x33;
            });
            assert_eq!(stats[0], 3);
            assert_eq!((tested.registers[1], tested.registers[2], tested.registers[15]), (r1, 0x22, pc));
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_wide_extend_reverse_and_clz_match_the_interpreter() {
        let ops = [
            arm_wide(0, 0x1234, false),                  // movw r0,#0x1234
            arm_wide(0, 0xABCD, true),                   // movt r0,#0xabcd
            arm_wide(1, 0x0081, false),                  // movw r1,#0x81
            arm_extend(2, 15, 1, true, false, 0),        // sxtb r2,r1
            arm_extend(3, 0, 1, true, false, 0),         // sxtab r3,r0,r1
            arm_extend(4, 15, 0, false, true, 1),        // uxth r4,r0,ror #8
            arm_extend(5, 1, 0, false, false, 2),        // uxtab r5,r1,r0,ror #16
            arm_rev(6, 0),                               // rev r6,r0
            arm_rev(7, 1),                               // rev r7,r1
            arm_clz(8, 0),                               // clz r8,r0
            arm_clz(9, 10),                              // clz r9,r10 (zero)
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[10] = 0;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[0], tested.registers[2]), (0xABCD_1234, 0xFFFF_FF81));
        assert_eq!((tested.registers[8], tested.registers[9]), (0xABCD_1234u32.leading_zeros(), 32));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb16_cbz_cbnz_and_branches_match_the_interpreter() {
        for nonzero in [false, true] {
            for value in [0u32, 1] {
                let mut code = ThumbCode::new();
                let branch_pc = code.pc();
                code.t16(t16_cbz(nonzero, 0, branch_pc, branch_pc + 6));
                code.t16(0x2111); // movs r1,#0x11
                code.t16(0x2222); // movs r2,#0x22
                code.t16(0x2322); // movs r3,#0x22
                let (bytes, count) = code.finish();
                let (_, tested, stats) = exercise_native(&bytes, count, true, move |cpu| {
                    cpu.context[1] = 1u64 << 32;
                    cpu.registers[0] = value;
                });
                assert_eq!(stats[0], 2);
                let taken = (value != 0) == nonzero;
                if taken {
                    assert_eq!((tested.registers[1], tested.registers[2], tested.registers[3]),
                               (0, 0, 0x22));
                } else {
                    assert_eq!((tested.registers[1], tested.registers[2], tested.registers[3]),
                               (0x11, 0x22, 0x22));
                }
            }
        }
        let mut code = ThumbCode::new();
        let pc = code.pc();
        code.t16(t16_b(Some(0), pc, pc + 6)); // beq over movs r1 and r2
        code.t16(0x2111); // movs r1,#0x11
        code.t16(0x2222); // movs r2,#0x22
        let (bytes, count) = code.finish();
        let (_, tested, _) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32; // Z clear: branch not taken
        });
        assert_eq!(tested.registers[1], 0x11);
        assert_eq!(tested.registers[2], 0x22);
        let (_, tested, _) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 0x4000_0000 | (1u64 << 32); // Z set: branch taken
        });
        assert_eq!((tested.registers[1], tested.registers[2]), (0, 0));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb32_branches_links_it_and_table_branches_match_the_interpreter() {
        let mut code = ThumbCode::new();
        let pc = code.pc();
        code.t32(t32_branch(pc, pc + 4, false, false, None)); // b.w next
        let (bytes, count) = code.finish_raw();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |_| {});
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);

        let mut code = ThumbCode::new();
        let pc = code.pc();
        code.t32(t32_branch(pc, 0x1010, true, false, None)); // bl.w 0x1010
        let (bytes, count) = code.finish_raw();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |_| {});
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[14], tested.registers[15], (tested.context[1] >> 32) as u32),
                   (pc + 4 + 1, 0x1010, 1));

        let mut code = ThumbCode::new();
        let pc = code.pc();
        code.t32(t32_branch(pc, 0x1010, true, true, None)); // blx.w 0x1010 (ARM)
        let (bytes, count) = code.finish_raw();
        let (_, tested, _) = exercise_native(&bytes, count, true, |_| {});
        assert_eq!((tested.registers[14], tested.registers[15], (tested.context[1] >> 32) as u32),
                   (pc + 4 + 1, 0x1010, 0));

        let mut code = ThumbCode::new();
        code.t16(0xBF0C); // ite eq
        code.t16(0x2005); // moveq r0,#5
        code.t16(0x2006); // movne r0,#6
        let (bytes, count) = code.finish();
        for (flags, expected) in [(0x4000_0000u32, 5u32), (0u32, 6)] {
            let (_, tested, stats) = exercise_native(&bytes, count, true, move |cpu| {
                cpu.context[1] = flags as u64 | (1u64 << 32);
            });
            assert_eq!(stats[0], count as u64);
            assert_eq!(tested.registers[0], expected);
            assert_eq!(tested.context[1] as u32, flags);
        }

        for (half, index, entry, target) in [(false, 1u32, 3u32, 0x100C), (true, 1u32, 5u32, 0x1010)] {
            let mut code = ThumbCode::new();
            code.t32(t32_table(half, 0, 1));
            let (bytes, count) = code.finish_raw();
            let (_, tested, stats) = exercise_native(&bytes, count, true, move |cpu| {
                cpu.context[1] = 1u64 << 32;
                cpu.registers[0] = 0x8000;
                cpu.registers[1] = index;
                if half {
                    cpu.ram[0x8000 + index as usize * 2..0x8000 + index as usize * 2 + 2]
                        .copy_from_slice(&(entry as u16).to_le_bytes());
                } else {
                    cpu.ram[0x8000 + index as usize] = entry as u8;
                }
            });
            assert_eq!(stats[0], count as u64);
            assert_eq!((tested.registers[15], (tested.context[1] >> 32) as u32), (target, 1));
        }
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_exclusive_monitor_and_cp15_reads_match_the_interpreter() {
        let ops = [
            arm_exclusive(true, 4, 3, 1, 0),    // ldrex r1,[r3]
            arm_exclusive(false, 4, 3, 0, 2),   // strex r2,r0,[r3]
            arm_exclusive(false, 4, 3, 0, 4),   // strex r4,r0,[r3] (fails)
            arm_exclusive(true, 4, 3, 5, 0),    // ldrex r5,[r3]
            arm_exclusive(true, 8, 3, 6, 0),    // ldrexd r6,r7,[r3]
            arm_exclusive(false, 8, 3, 8, 2),   // strexd r2,r8,r9,[r3]
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[0] = 0x1234_5678;
            cpu.registers[3] = 0x8000;
            cpu.registers[8] = 0x1122_3344;
            cpu.registers[9] = 0x5566_7788;
            cpu.ram[0x8000..0x8004].copy_from_slice(&0xAABB_CCDDu32.to_le_bytes());
            cpu.ram[0x8004..0x8008].copy_from_slice(&0xCAFE_BABEu32.to_le_bytes());
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[1], tested.registers[2], tested.registers[4], tested.registers[5]),
                   (0xAABB_CCDD, 0, 1, 0x1234_5678));
        assert_eq!((tested.registers[6], tested.registers[7]), (0x1234_5678, 0xCAFE_BABE));
        assert_eq!(&tested.ram[0x8000..0x8008],
                   &[0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55]);
        assert_eq!(tested.context[16] as u32, 0);

        let ops = [arm_mrc(0, 2), arm_mrc(1, 3), arm_mrc(2, 4)];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.context[17] = 0x2222_2222_1111_1111;
            cpu.context[18] = 0x3333_3333;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!((tested.registers[0], tested.registers[1], tested.registers[2]),
                   (0x1111_1111, 0x2222_2222, 0x3333_3333));

        let mut code = ThumbCode::new();
        code.t32(t32_exclusive(true, 4, 3, 1, 0, 15, 4));    // ldrex r1,[r3,#4]
        code.t32(t32_exclusive(false, 4, 3, 0, 0, 2, 4));    // strex r2,r0,[r3,#4]
        code.t32(t32_exclusive(true, 8, 3, 4, 6, 15, 0));    // ldrexd r4,r6,[r3]
        code.t32(t32_exclusive(false, 8, 3, 4, 6, 2, 0));    // strexd r2,r4,r6,[r3]
        code.t32(t32_exclusive(true, 1, 3, 1, 0, 15, 0));    // ldrexb r1,[r3]
        code.t32(t32_exclusive(false, 1, 3, 0, 0, 2, 0));    // strexb r2,r0,[r3]
        code.t32(t32_exclusive(true, 2, 3, 1, 0, 15, 0));    // ldrexh r1,[r3]
        code.t32(t32_exclusive(false, 2, 3, 0, 0, 2, 0));    // strexh r2,r0,[r3]
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[0] = 0x1234_5678;
            cpu.registers[3] = 0x8000;
            cpu.ram[0x8004..0x8008].copy_from_slice(&0xCAFE_BABEu32.to_le_bytes());
            cpu.ram[0x8000..0x8004].copy_from_slice(&0x0102_0304u32.to_le_bytes());
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.context[16] as u32, 0);
        assert_eq!((tested.registers[1], tested.registers[2]), (0x0378, 0));
        assert_eq!(u32::from_le_bytes(tested.ram[0x8000..0x8004].try_into().unwrap()), 0x0102_5678);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_loop_budget_and_direct_chaining_match_the_interpreter() {
        let words = [0xE290_0001u32, arm_branch(14, false, 0x1004, 0x1000)]; // adds r0,r0,#1; b 0x1000
        let bytes: Vec<_> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        for budget in [1u32, 2, 3, 4, 5, 7, 37, 100] {
            let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
            reference.registers[0] = 0;
            tested.registers[0] = 0;
            let a = reference.run(budget);
            let b = tested.run(budget);
            compare_cpus(&reference, &tested, a, b);
            assert_eq!(tested.registers[0], (budget + 1) / 2);
            assert_eq!(tested.registers[15], if budget % 2 == 0 { 0x1000 } else { 0x1004 });
        }
        let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
        let a = reference.run(100);
        let b = tested.run(100);
        compare_cpus(&reference, &tested, a, b);
        let stats = x64_support::statistics(&tested);
        assert!(stats[2] >= 1);
        assert_eq!(stats[0], 94);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_cold_tlb_slow_exit_and_it_resume_match_the_interpreter() {
        let ops = [
            0xE280_0001, // add r0,r0,#1
            arm_mem(true, false, 2, 1, 0, true, false),  // ldr r1,[r2]
            0xE280_0001, // add r0,r0,#1
            arm_mem(false, false, 2, 0, 4, true, false), // str r0,[r2,#4]
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[0] = 10;
            cpu.registers[2] = 0x8000;
            cpu.ram[0x8000..0x8004].copy_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
            cpu.warm.retain(|&page| page == 0x1000);
        });
        assert_eq!(stats[0], 2);
        assert_eq!((tested.registers[0], tested.registers[1]), (12, 0xDEAD_BEEF));
        assert_eq!(u32::from_le_bytes(tested.ram[0x8004..0x8008].try_into().unwrap()), 12);

        let mut code = ThumbCode::new();
        code.t16(0xBF0C); // ite eq
        code.t16(0x2005); // moveq r0,#5
        code.t16(0x6811); // ldrne r1,[r2]
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32; // Z clear
            cpu.registers[2] = 0x8000;
            cpu.ram[0x8000..0x8004].copy_from_slice(&0x1234_5678u32.to_le_bytes());
            cpu.warm.retain(|&page| page == 0x1000);
        });
        assert_eq!(stats[0], 3);
        assert_eq!((tested.registers[0], tested.registers[1]), (0, 0x1234_5678));
        assert_eq!(tested.context[12] as u32, 0);

        let ops = [arm_mem(true, false, 2, 1, 0, true, false)];
        let (bytes, count) = arm_code(&ops);
        let (reference, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[2] = 0x8FFD; // word crosses the page boundary
        });
        assert_eq!(stats[0], 1);
        assert_eq!(reference.registers[15], tested.registers[15]);
        assert_eq!(tested.context[12] >> 32, 1);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_code_rewrite_stale_and_code_page_store_guard_match_the_interpreter() {
        let words = [0xE290_0001u32, arm_branch(14, false, 0x1004, 0x1000)];
        let bytes: Vec<_> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
        let a = reference.run(40);
        let b = tested.run(40);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[15]), (20, 0x1000));
        let before = x64_support::statistics(&tested);
        assert!(before[2] >= 1 && before[0] > 0);
        let replacement = 0xE290_0002u32.to_le_bytes(); // adds r0,r0,#2
        reference.ram[0x1000..0x1004].copy_from_slice(&replacement);
        tested.ram[0x1000..0x1004].copy_from_slice(&replacement);
        let a = reference.run(40);
        let b = tested.run(40);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[15]), (60, 0x1000));
        let after = x64_support::statistics(&tested);
        assert_eq!(after[4], 1, "expected one stale invalidation");
        assert!(after[2] >= 2, "expected the block to be recompiled");

        let ops = [
            arm_mem(false, false, 2, 0, 0, true, false), // str r0,[r2] into the code page
            0xE280_7001, // place-holder replaced by the store
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[0] = 0xE3A0_0042; // mov r0,#0x42
            cpu.registers[2] = 0x1008;
        });
        assert_eq!(stats[0], 1);
        assert_eq!(tested.registers[0], 0x42);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arena_wrap_clears_slots_and_recompiles_correctly() {
        let mut reference = Cpu::new();
        reference.ram[..4].copy_from_slice(&2u32.to_le_bytes());
        reference.context[0xf8 / 8] = 1u64 << 32;
        for word in 0x1000..0x10000u32 {
            if word % 4 == 0 {
                reference.ram[word as usize..word as usize + 4].copy_from_slice(&0xE280_0001u32.to_le_bytes());
            }
        }
        reference.warm = (1..=0x10).map(|page| page << 12).collect();
        let mut tested = reference.fork();
        tested.enable_native_with(2 * 12 * 1024);
        let initial = x64_support::statistics(&tested);
        for index in 0..100u32 {
            let pc = 0x1000 + index * 4;
            for _ in 0..4 {
                reference.registers[15] = pc;
                tested.registers[15] = pc;
                let a = reference.run(1);
                let b = tested.run(1);
                compare_cpus(&reference, &tested, a, b);
            }
        }
        let wrapped = x64_support::statistics(&tested);
        assert!(wrapped[5] > initial[5], "expected the arena to wrap");
        assert!(wrapped[2] >= 80, "expected many compiled blocks");
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let before = reference.registers[0];
        let a = reference.run(100);
        let b = tested.run(100);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!(tested.registers[0], before + 100);
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_filter_possible_stop_and_reset_match_the_interpreter() {
        let ops = [0xE3A0_0001u32, 0xE3A0_0002, 0xE3A0_0003]; // mov r0,#1/#2/#3
        let (bytes, count) = arm_code(&ops);
        let (mut reference, mut tested) = native_cpu_pair(&bytes, false);
        set_possible_stop(&mut reference.filter, 0x1008, true);
        set_possible_stop(&mut tested.filter, 0x1008, true);
        compile_native_block(&mut reference, &mut tested);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(4);
        let b = tested.run(4);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((a, tested.registers[0], tested.registers[15]), (2, 1, 0x1008));
        let before_reset = x64_support::statistics(&tested);
        assert_eq!(before_reset[0], 2);
        assert_eq!(before_reset[2], 1);

        set_possible_stop(&mut reference.filter, 0x1008, false);
        set_possible_stop(&mut tested.filter, 0x1008, false);
        x64_support::reset(&mut tested);
        let after_reset = x64_support::statistics(&tested);
        assert_eq!(after_reset[5], before_reset[5] + 1);
        assert_eq!(after_reset[3], after_reset[3] & !15); // runtime end is 16-byte aligned
        assert!(after_reset[3] < before_reset[3]);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(4);
        let b = tested.run(4);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((a, tested.registers[0], tested.registers[15]), (4, 3, 0x1010));
        let after_run = x64_support::statistics(&tested);
        assert_eq!((after_run[0], after_run[2]), (2, 1));

        let (_, mut plain) = native_cpu_pair(&bytes, false);
        let initial = x64_support::statistics(&plain);
        assert_eq!(plain.run(1), 1);
        let touched = x64_support::statistics(&plain);
        assert_eq!(touched[2], 0);
        assert_eq!(touched[3], initial[3]);
        x64_support::reset(&mut plain);
        let reset = x64_support::statistics(&plain);
        assert_eq!(reset[5], 1);
        assert_eq!(reset[3], initial[3]);
        let _ = count;
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_mmu_remap_and_alias_store_refetch_and_guard() {
        let words = [0xE290_0001u32, arm_branch(14, false, 0x1004, 0x1000)];
        let bytes: Vec<_> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        let mut reference = Cpu::new();
        configure_mmu_code(&mut reference);
        reference.ram[0x8000..0x8008].copy_from_slice(&bytes);
        let mut tested = reference.fork();
        tested.enable_native();
        let a = reference.run(40);
        let b = tested.run(40);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[15]), (20, 0x1000));
        let before_map = x64_support::statistics(&tested);
        assert!(before_map[2] >= 1);
        let new_words = [0xE290_0002u32, arm_branch(14, false, 0x1004, 0x1000)];
        let new_bytes: Vec<_> = new_words.iter().flat_map(|word| word.to_le_bytes()).collect();
        for cpu in [&mut reference, &mut tested] {
            cpu.ram[0x4004..0x4008].copy_from_slice(&0x9002u32.to_le_bytes());
            cpu.ram[0x9000..0x9008].copy_from_slice(&new_bytes);
        }
        let a = reference.run(40);
        let b = tested.run(40);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[15]), (60, 0x1000));
        let after_map = x64_support::statistics(&tested);
        assert!(after_map[4] >= 1 && after_map[2] >= 2);

        let code_words = [
            0xE1A0_0000u32,
            arm_mem(false, false, 1, 0, 0, true, false), // str r0,[r1]
            0xE280_0001, // to be replaced through the alias
            arm_branch(14, false, 0x100C, 0x1010),
        ];
        let code_bytes: Vec<_> = code_words.iter().flat_map(|word| word.to_le_bytes()).collect();
        let mut reference = Cpu::new();
        configure_mmu_code(&mut reference);
        reference.ram[0x8000..0x8010].copy_from_slice(&code_bytes);
        reference.registers[0] = 0xE3A0_0042;
        reference.registers[1] = 0x2008;
        let mut tested = reference.fork();
        tested.enable_native();
        compile_native_block(&mut reference, &mut tested);
        reference.registers[15] = 0x1000;
        tested.registers[15] = 0x1000;
        let a = reference.run(4);
        let b = tested.run(4);
        compare_cpus(&reference, &tested, a, b);
        assert_eq!((tested.registers[0], tested.registers[15]), (0x42, 0x1010));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_arm_media_mls_bfi_blx_and_alu_write_pc_match_the_interpreter() {
        let ops = [
            arm_mls(2, 3, 4, 5),           // mls r2,r3,r4,r5
            arm_bfi(6, 7, 4, 8),           // bfi r6,r7,#4,#8
            arm_bfi(8, 15, 8, 4),          // bfc r8,#8,#4 (rn=15)
            arm_ubfx(9, 2, 4, 8),          // ubfx r9,r2,#4,#8
        ];
        let (bytes, count) = arm_code(&ops);
        let (_, tested, stats) = exercise_native(&bytes, count, false, |cpu| {
            cpu.registers[2] = 0xFFFF_FFFF;
            cpu.registers[3] = 7;
            cpu.registers[4] = 9;
            cpu.registers[5] = 100;
            cpu.registers[6] = 0xAAAA_AAAA;
            cpu.registers[7] = 0x1234_5678;
            cpu.registers[8] = 0xFFFF_FFFF;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[2], 100u32.wrapping_sub(63));
        assert_eq!(tested.registers[6], 0xAAAA_A78A);
        assert_eq!(tested.registers[8], 0xFFFF_F0FF);
        assert_eq!(tested.registers[9], (tested.registers[2] >> 4) & 0xff);

        let bytes = [0xE1A0_0000u32, arm_blx(0x1004, 0x1502)]
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<u8>>();
        let (_, tested, stats) = exercise_native(&bytes, 2, false, |_| {});
        assert_eq!(stats[0], 2);
        assert_eq!(tested.registers[15], 0x1502);
        assert_eq!((tested.context[1] >> 32) as u32, 1);
        assert_eq!(tested.registers[14], 0x1008);

        let bytes = [0xE1A0_0000u32, arm_dp_imm(4, 0, 15, 15, 0x30, 0)]
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<u8>>();
        let (_, tested, _) = exercise_native(&bytes, 2, false, |_| {});
        assert_eq!((tested.registers[15], (tested.context[1] >> 32) as u32), (0x103C, 0));

        let bytes = [0xE1A0_0000u32, arm_dp_reg(4, 0, 2, 15, 1, 0, 0)]
            .iter().flat_map(|word| word.to_le_bytes()).collect::<Vec<u8>>();
        let (_, tested, _) = exercise_native(&bytes, 2, false, |cpu| {
            cpu.registers[2] = 0x1800;
            cpu.registers[1] = 1;
        });
        assert_eq!((tested.registers[15], (tested.context[1] >> 32) as u32), (0x1800, 1));
    }

    #[cfg(all(windows, target_arch = "x86_64"))]
    #[test]
    fn x64_thumb_mls_smmul_pack_and_byte16_extend_match_the_interpreter() {
        let mut code = ThumbCode::new();
        code.t32(t32_mls(0, 1, 2, 3));        // mls r0,r1,r2,r3
        code.t32(t32_smmul(4, 1, 2));          // smmul r4,r1,r2
        code.t32(t32_pack(false, 5, 6, 7, 8)); // pkhbt r5,r6,r7,lsl #8
        code.t32(t32_pack(true, 8, 6, 7, 4));  // pkhtb r8,r6,r7,asr #4
        code.t32(t32_pack(true, 9, 6, 7, 0));  // pkhtb r9,r6,r7,asr #32
        code.t32(t32_extend_add(3, 15, 10, 1, 1)); // uxtb16 r10,r1,ror #8
        code.t32(t32_extend_add(2, 6, 11, 1, 0));  // sxtab16 r11,r6,r1
        let (bytes, count) = code.finish();
        let (_, tested, stats) = exercise_native(&bytes, count, true, |cpu| {
            cpu.context[1] = 1u64 << 32;
            cpu.registers[1] = 0x8000_0081;
            cpu.registers[2] = 0x8000_0001;
            cpu.registers[3] = 125;
            cpu.registers[6] = 0x1234_5678;
            cpu.registers[7] = 0x9ABC_DEF0;
        });
        assert_eq!(stats[0], count as u64);
        assert_eq!(tested.registers[0], 125u32.wrapping_sub(0x8000_0081u32.wrapping_mul(0x8000_0001)));
        assert_eq!(tested.registers[4],
                   (((0x8000_0081u32 as i32 as i64).wrapping_mul(0x8000_0001u32 as i32 as i64) as u64) >> 32) as u32);
        assert_eq!(tested.registers[5], 0xBCDE_5678);
        assert_eq!(tested.registers[8], 0x1234_CDEF);
        assert_eq!(tested.registers[9], 0x1234_FFFF);
        assert_eq!(tested.registers[10], 0x0080_0000);
        assert_eq!(tested.registers[11], 0x1234_55F9);
        assert_eq!(tested.registers[15], 0x1000 + bytes.len() as u32);
    }
}
