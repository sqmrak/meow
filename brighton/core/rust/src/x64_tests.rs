//! runs translated x86-64 code on the host and compares it with the in-place interpreter, instruction by instruction
//! programs of random instructions, on a flat memory where virtual and physical addresses are the same

use super::*;
use crate::cpu::{self, decode_arm, decode_thumb, decode_thumb32, inside_it, Instruction, Operand};
use crate::interpreter::brighton_interpret_try;
use crate::Tlb;
use std::collections::HashMap;

extern "C" {
    fn munmap(addr: *mut u8, len: usize) -> i32;
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut u8;
}

const RAM_BASE: u32 = 0x2000_0000;
const RAM_SIZE: usize = 2 << 20;
const CODE: u32 = RAM_BASE + 0x1000;
const DATA: u32 = RAM_BASE + 0x10_0000;
const STACK: u32 = RAM_BASE + 0x18_0000;
/// a page whose tlb entries have no host pointer: its accesses go to the interpreter, as a device's do
const DEVICE: u32 = DATA + 0x2000;
const ENTRIES: usize = TLB_ENTRIES as usize;
const TABLE_ENTRIES: usize = 1 << 17;

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u32 { self.0 ^= self.0 << 13; self.0 ^= self.0 >> 7; self.0 ^= self.0 << 17; (self.0 >> 16) as u32 }
    fn below(&mut self, n: u32) -> u32 { self.next() % n }
}

struct Machine {
    ram: Vec<u8>,
    regs: Vec<u32>,
    ctx: Vec<u64>,
    tlb: Box<Tlb>,
    tags: Vec<u32>,
    pages: Vec<u32>,
    hosts: Vec<*mut u8>,
    it_state: u32,
}

impl Machine {
    fn new(lazy: bool) -> Box<Machine> { Self::with_abi(lazy, false) }
    fn with_abi(lazy: bool, win64: bool) -> Box<Machine> {
        let mut m = Box::new(Machine {
            ram: vec![0; RAM_SIZE], regs: vec![0; 256], ctx: vec![0; 32],
            tlb: Box::new(Tlb { ttbr0: 0, ttbr1: 0, ttbcr: 0, dacr: 0, asid_mix: 0, asid_tag: 0, entries: TLB_ENTRIES, privileged: 1,
                ram_base: RAM_BASE, ram_length: RAM_SIZE as u32, ram: core::ptr::null_mut(), code_pages: core::ptr::null(),
                tags: [core::ptr::null_mut(); 3], pages: [core::ptr::null_mut(); 3], hosts: [core::ptr::null_mut(); 3], refilled: 0, declined: 0,
                all_tags: core::ptr::null_mut(), used_asids: core::ptr::null_mut(), faults: [0; 4], invalidated: 0, vectors: 0 }),
            tags: vec![u32::MAX; 3 * ENTRIES], pages: vec![0; 3 * ENTRIES], hosts: vec![core::ptr::null_mut(); 3 * ENTRIES], it_state: 0,
        });
        m.tlb.ram = m.ram.as_mut_ptr();
        for kind in 0..3 {
            m.tlb.tags[kind] = unsafe { m.tags.as_mut_ptr().add(kind * ENTRIES) };
            m.tlb.pages[kind] = unsafe { m.pages.as_mut_ptr().add(kind * ENTRIES) };
            m.tlb.hosts[kind] = unsafe { m.hosts.as_mut_ptr().add(kind * ENTRIES) };
        }
        for page in (RAM_BASE..RAM_BASE + RAM_SIZE as u32).step_by(4096) {
            for kind in 0..3 {
                if !lazy || kind == 2 || page < DATA { m.fill(page, kind); }
            }
        }
        let regs = m.regs.as_mut_ptr() as u64;
        let tlb = &mut *m.tlb as *mut Tlb as u64;
        m.set64(ctx::REGISTERS, regs);
        m.set64(ctx::READ_TAGS, m.tags.as_ptr() as u64);
        m.set64(ctx::READ_HOSTS, m.hosts.as_ptr() as u64);
        m.set64(ctx::WRITE_TAGS, unsafe { m.tags.as_ptr().add(ENTRIES) } as u64);
        m.set64(ctx::WRITE_HOSTS, unsafe { m.hosts.as_ptr().add(ENTRIES) } as u64);
        m.set64(ctx::EXECUTE_TAGS, unsafe { m.tags.as_ptr().add(2 * ENTRIES) } as u64);
        m.set64(ctx::EXECUTE_PAGES, unsafe { m.pages.as_ptr().add(2 * ENTRIES) } as u64);
        m.set64(ctx::INTERPRET_HELPER, if win64 { interpret_win64 as *const () as usize } else { crate::interpreter::brighton_interpret_in_place as *const () as usize } as u64);
        m.set64(0xf0, fallback as *const () as usize as u64);
        m.set64(ctx::TLB, tlb);
        m.set64(ctx::REFILL_HELPER, if win64 { refill_win64 as *const () as usize } else { refill as *const () as usize } as u64);
        m.set32(ctx::CPSR_CONTROL, 0xd3);
        m.set32(ctx::SYSTEM_FLAGS, 1);
        m
    }
    fn fill(&mut self, page: u32, kind: usize) {
        let slot = ((page >> 12) as usize) & (ENTRIES - 1);
        self.tags[kind * ENTRIES + slot] = page & 0xffff_f000;
        self.pages[kind * ENTRIES + slot] = page & 0xffff_f000;
        self.hosts[kind * ENTRIES + slot] = if kind != 2 && page & 0xffff_f000 == DEVICE { core::ptr::null_mut() }
            else { unsafe { self.ram.as_mut_ptr().add((page - RAM_BASE) as usize & !0xfff) } };
    }
    fn base(&mut self) -> *mut u8 { self.ctx.as_mut_ptr() as *mut u8 }
    fn set32(&mut self, offset: i32, value: u32) { unsafe { *(self.base().add(offset as usize) as *mut u32) = value; } }
    fn set64(&mut self, offset: i32, value: u64) { unsafe { *(self.base().add(offset as usize) as *mut u64) = value; } }
    fn get32(&mut self, offset: i32) -> u32 { unsafe { *(self.base().add(offset as usize) as *const u32) } }
    fn get64(&mut self, offset: i32) -> u64 { unsafe { *(self.base().add(offset as usize) as *const u64) } }
    fn write_code(&mut self, at: u32, bytes: &[u8]) {
        let offset = (at - RAM_BASE) as usize;
        self.ram[offset..offset + bytes.len()].copy_from_slice(bytes);
    }
    fn flags(&mut self) -> u32 { self.get32(ctx::NZCV) & 0xf000_0000 }
    fn thumb(&mut self) -> bool { self.get32(ctx::THUMB) != 0 }
    fn half(&self, address: u32) -> u16 {
        let offset = (address - RAM_BASE) as usize;
        u16::from_le_bytes([self.ram[offset], self.ram[offset + 1]])
    }

    /// one instruction, as the interpreter does it, with the it block the interpreter leaves to swift
    fn step(&mut self) {
        let pc = self.regs[15];
        let thumb = self.thumb();
        let size = if thumb && self.half(pc) >> 11 < 0x1d { 2 } else { 4 };
        if thumb {
            let hw = self.half(pc);
            if self.it_state == 0 && hw & 0xff00 == 0xbf00 && hw & 15 != 0 {
                self.it_state = (hw & 0xff) as u32;
                self.regs[15] = pc + 2;
                return;
            }
        }
        let mut restore = None;
        if self.it_state != 0 {
            let condition = self.it_state >> 4;
            self.it_state = advance_it(self.it_state);
            if !cpu::condition(condition, self.flags()) { self.regs[15] = pc + size; return; }
            if size == 2 {
                if let Some((instruction, _)) = decode_thumb(self.half(pc), pc) {
                    let flagged = |i: Instruction| matches!(i, Instruction::Alu { flags: true, .. } | Instruction::Shift { flags: true, .. } | Instruction::Multiply { flags: true, .. });
                    if flagged(instruction) && !flagged(inside_it(instruction)) { restore = Some(self.get32(ctx::NZCV)); }
                }
            }
        }
        self.set32(ctx::EXIT_IT_STATE, 0);
        let context = self.base();
        let result = unsafe { brighton_interpret_try(context, pc + size) };
        if result == 2 { unsafe { fallback(context, pc + size); } }
        if let Some(flags) = restore { self.set32(ctx::NZCV, flags); }
    }
}

/// what swift does for the instructions the rust interpreter leaves to it: here only memory accesses, on flat memory,
/// with no page checks (page crossings and the device page)
unsafe extern "C" fn fallback(context: *mut u8, expected_next: u32) -> u32 {
    let registers = *(context as *const *mut u32);
    let tlb = &*(*(context.add(0xc0) as *const *mut Tlb));
    let thumb = *(context.add(0x0c) as *const u32) != 0;
    let pc = *registers.add(15);
    let at = |address: u32| -> *mut u8 {
        let offset = address.wrapping_sub(tlb.ram_base);
        assert!(offset < tlb.ram_length - 160, "access outside ram at {address:#x} from {pc:#x}");
        tlb.ram.add(offset as usize)
    };
    let half = |address: u32| u16::from_le(core::ptr::read_unaligned(at(address) as *const u16));
    if !thumb {
        let word = u32::from_le(core::ptr::read_unaligned(at(pc) as *const u32));
        if word & 0x0ff0_f0f0 == 0x0000_0090 {
            if cpu::condition(word >> 28, *(context.add(8) as *const u32)) {
                *registers.add(((word >> 16) & 15) as usize) = (*registers.add((word & 15) as usize)).wrapping_mul(*registers.add(((word >> 8) & 15) as usize));
            }
            *registers.add(15) = pc + 4;
            return (pc + 4 != expected_next) as u32;
        }
    }
    let (instruction, size) = if thumb {
        let first = half(pc);
        if first >> 11 >= 0x1d { (decode_thumb32(first, half(pc + 2), pc).unwrap().0, 4) } else { (decode_thumb(first, pc).unwrap().0, 2) }
    } else { (decode_arm(u32::from_le(core::ptr::read_unaligned(at(pc) as *const u32)), pc).unwrap().0, 4) };
    let operand_pc = pc + if thumb { 4 } else { 8 };
    let mut next = pc + size;
    match instruction {
        Instruction::Memory { load, width, signed, rn, rt, rt2, offset, add, pre, writeback } => {
            let base = if rn == 15 { operand_pc & !3 } else { *registers.add(rn as usize) };
            let offset = match offset { Operand::Immediate(value, _) => value,
                Operand::Register(rm, kind, amount) => cpu::shifted(*registers.add(rm as usize), kind, amount, false).0 };
            let changed = if add { base.wrapping_add(offset) } else { base.wrapping_sub(offset) };
            let pointer = at(if pre { changed } else { base });
            if load {
                let value = match (width, signed) {
                    (1, false) => *pointer as u32, (1, true) => *pointer as i8 as i32 as u32,
                    (2, false) => core::ptr::read_unaligned(pointer as *const u16) as u32,
                    (2, true) => core::ptr::read_unaligned(pointer as *const u16) as i16 as i32 as u32,
                    _ => core::ptr::read_unaligned(pointer as *const u32),
                };
                if width == 8 { *registers.add(rt2 as usize) = core::ptr::read_unaligned(pointer.add(4) as *const u32); }
                if rt == 15 { next = value & !1; } else { *registers.add(rt as usize) = value; }
            } else {
                let value = *registers.add(rt as usize);
                match width { 1 => *pointer = value as u8, 2 => core::ptr::write_unaligned(pointer as *mut u16, value as u16),
                    _ => core::ptr::write_unaligned(pointer as *mut u32, value) }
                if width == 8 { core::ptr::write_unaligned(pointer.add(4) as *mut u32, *registers.add(rt2 as usize)); }
            }
            if writeback { *registers.add(rn as usize) = changed; }
        }
        Instruction::Multiple { load, rn, list, increment, before, writeback } => {
            let size = list.count_ones() * 4;
            let base = *registers.add(rn as usize);
            let start = base.wrapping_add(match (increment, before) {
                (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() });
            let pointer = at(start);
            let mut slot = 0;
            for register in 0..16 {
                if list & (1 << register) == 0 { continue; }
                let p = pointer.add(slot * 4) as *mut u32;
                if !load { core::ptr::write_unaligned(p, *registers.add(register)); }
                else if register == 15 { next = core::ptr::read_unaligned(p) & !1; }
                else { *registers.add(register) = core::ptr::read_unaligned(p); }
                slot += 1;
            }
            if writeback { *registers.add(rn as usize) = if increment { base.wrapping_add(size) } else { base.wrapping_sub(size) }; }
        }
        Instruction::Exclusive { load, size, rn, rt, rt2, rd, offset } => {
            let address = (*registers.add(rn as usize)).wrapping_add(offset);
            let monitor = context.add(0x80) as *mut u32;
            if load {
                let pointer = at(address);
                *registers.add(rt as usize) = match size { 1 => *pointer as u32, 2 => core::ptr::read_unaligned(pointer as *const u16) as u32,
                    _ => core::ptr::read_unaligned(pointer as *const u32) };
                if size == 8 { *registers.add(rt2 as usize) = core::ptr::read_unaligned(pointer.add(4) as *const u32); }
                *monitor = 1; *monitor.add(1) = address;
            } else if *monitor == 0 || *monitor.add(1) != address {
                *monitor = 0; *registers.add(rd as usize) = 1;
            } else {
                let pointer = at(address);
                let value = *registers.add(rt as usize);
                match size { 1 => *pointer = value as u8, 2 => core::ptr::write_unaligned(pointer as *mut u16, value as u16),
                    _ => core::ptr::write_unaligned(pointer as *mut u32, value) }
                if size == 8 { core::ptr::write_unaligned(pointer.add(4) as *mut u32, *registers.add(rt2 as usize)); }
                *monitor = 0; *registers.add(rd as usize) = 0;
            }
        }
        Instruction::TableBranch { rn, rm, half } => {
            let base = if rn == 15 { operand_pc } else { *registers.add(rn as usize) };
            let index = *registers.add(rm as usize);
            let pointer = at(base.wrapping_add(if half { index * 2 } else { index }));
            let value = if half { core::ptr::read_unaligned(pointer as *const u16) as u32 } else { *pointer as u32 };
            next = operand_pc + 2 * value;
        }
        Instruction::VectorElements { load, d, count, rn, rm } => {
            let address = *registers.add(rn as usize);
            let pointer = at(address);
            let vector = (registers as *mut u8).add(64 + d as usize * 8);
            if load { core::ptr::copy_nonoverlapping(pointer, vector, count as usize * 8); } else { core::ptr::copy_nonoverlapping(vector, pointer, count as usize * 8); }
            if rm == 13 { *registers.add(rn as usize) = address + count * 8; } else if rm != 15 { *registers.add(rn as usize) = address.wrapping_add(*registers.add(rm as usize)); }
        }
        Instruction::VectorMoveTwo { to_core, rt, rt2, offset } => {
            let vector = (registers as *mut u8).add(64 + offset as usize) as *mut u32;
            if to_core {
                let (low, high) = (core::ptr::read_unaligned(vector), core::ptr::read_unaligned(vector.add(1)));
                *registers.add(rt as usize) = low; *registers.add(rt2 as usize) = high;
            } else {
                core::ptr::write_unaligned(vector, *registers.add(rt as usize)); core::ptr::write_unaligned(vector.add(1), *registers.add(rt2 as usize));
            }
        }
        Instruction::VectorTransfer { load, size, first, count, rn, offset, writeback, decrement } => {
            let base = if rn == 15 { operand_pc & !3 } else { *registers.add(rn as usize) };
            let pointer = at(base.wrapping_add(offset));
            let vector = (registers as *mut u8).add(64 + (first * size) as usize);
            if load { core::ptr::copy_nonoverlapping(pointer, vector, (size * count) as usize); } else { core::ptr::copy_nonoverlapping(vector, pointer, (size * count) as usize); }
            if writeback { *registers.add(rn as usize) = if decrement { base.wrapping_sub(size * count) } else { base.wrapping_add(size * count) }; }
        }
        other => panic!("no fallback for {other:?} at {pc:#x}"),
    }
    *registers.add(15) = next;
    (next != expected_next) as u32
}

extern "win64" fn interpret_win64(context: *mut u8, expected: u32) -> u32 { unsafe { crate::interpreter::brighton_interpret_in_place(context, expected) } }
extern "win64" fn refill_win64(tlb: *mut Tlb, address: u32, access: u32) -> u32 { unsafe { refill(tlb, address, access) } }

/// the refill helper of the lazy machine: puts the page in, as the page table walk would
unsafe extern "C" fn refill(tlb: *mut Tlb, address: u32, access: u32) -> u32 {
    let tlb = &mut *tlb;
    let slot = ((address >> 12) as usize) & (ENTRIES - 1);
    let page = address & 0xffff_f000;
    if page.wrapping_sub(RAM_BASE) >= RAM_SIZE as u32 { return 0; }
    let kind = access as usize;
    *tlb.tags[kind].add(slot) = page;
    *tlb.pages[kind].add(slot) = page;
    let host = if kind != 2 && page == DEVICE { core::ptr::null_mut() } else { tlb.ram.add((page - RAM_BASE) as usize) };
    *tlb.hosts[kind].add(slot) = host;
    tlb.refilled += 1;
    (!host.is_null()) as u32
}

thread_local! { static WIN64: std::cell::Cell<bool> = const { std::cell::Cell::new(false) }; }

static DEOPTS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

struct Jit {
    region: *mut u8,
    cursor: usize,
    runtime: X64Runtime,
    table: Vec<u64>,
    slot_owners: HashMap<u32, u64>,
    blocks: usize,
    links: usize,
    instructions: usize,
    win64: bool,
    /// a snippet's start, index and exit
    snippet: Option<(u32, u32, u32)>,
}

impl Drop for Jit {
    fn drop(&mut self) {
        assert_eq!(unsafe { munmap(self.region, Self::CAPACITY) }, 0);
    }
}

impl Jit {
    const CAPACITY: usize = 16 << 20;

    fn new() -> Jit { Self::with_abi(false) }
    fn with_abi(win64: bool) -> Jit {
        let region = unsafe { mmap(core::ptr::null_mut(), Self::CAPACITY, 7, 0x22, -1, 0) };
        assert!(!region.is_null() && region as isize != -1);
        let mut runtime = X64Runtime::default();
        let length = unsafe { emit_runtime(region, 65536, TLB_ENTRIES, TABLE_ENTRIES as u32, &mut runtime, win64) };
        assert!(length > 0, "runtime did not fit");
        Jit { region, cursor: (length as usize + 63) & !63, runtime, table: vec![0; TABLE_ENTRIES * 4], slot_owners: HashMap::new(), blocks: 0, links: 0, instructions: 0, win64, snippet: None }
    }

    fn key(pc: u32, thumb: bool) -> u64 { (pc | thumb as u32) as u64 | (((pc & 0xffff_f000) | 1) as u64) << 32 }
    fn index(key: u64) -> usize { let v = key as u32; ((v ^ (v >> 15)) as usize) & (TABLE_ENTRIES - 1) }

    fn code(&mut self, m: &mut Machine, pc: u32, thumb: bool, stops: &[u32]) -> Option<*const u8> {
        let key = Self::key(pc, thumb);
        let index = Self::index(key);
        let row = index * 4;
        for slot in [row, row + 2] {
            if self.table[slot] == key { return Some(self.table[slot + 1] as *const u8); }
        }
        let mut words = vec![0u32; 8192];
        let mut relocations = vec![crate::compiler::Relocation { kind: 0, index: 0, target: 0 }; 256];
        let mut links = vec![0u32; 32];
        let mut successors = vec![0u32; 32];
        let refills = [self.runtime.refill_read, self.runtime.refill_write, self.runtime.refill_execute];
        let config = CompileConfig {
            page: unsafe { m.ram.as_ptr().add(((pc & 0xffff_f000) - RAM_BASE) as usize) }, page_length: 4096, virtual_address: pc,
            thumb: thumb as u32, dispatch: self.runtime.dispatch, dispatch_link: self.runtime.dispatch_link, exit: self.runtime.exit,
            interpret: self.runtime.interpret, stops: stops.as_ptr(), stop_count: stops.len() as u32,
            refills: refills.as_ptr(), refill_count: 3,
        };
        let mut output = CompileOutput {
            words: words.as_mut_ptr(), word_capacity: 8192, relocations: relocations.as_mut_ptr(), relocation_capacity: 256,
            links: links.as_mut_ptr(), link_capacity: 32, successors: successors.as_mut_ptr(), successor_capacity: 32,
            word_count: 0, relocation_count: 0, link_count: 0, successor_count: 0, instructions: 0,
        };
        let compiled = match self.snippet {
            Some((at, index, exit)) if at == pc => unsafe { super::brighton_x64_compile_snippet_block(&config, &mut output, index, exit) },
            _ => unsafe { brighton_x64_compile_block(&config, &mut output) },
        };
        if compiled == 0 { return None; }
        let length = output.word_count as usize * 4;
        let start = self.cursor;
        assert!(start + length <= Self::CAPACITY);
        let bytes = unsafe { core::slice::from_raw_parts(words.as_ptr() as *const u8, length) };
        let code = unsafe { core::slice::from_raw_parts_mut(self.region.add(start), length) };
        code.copy_from_slice(bytes);
        for relocation in &relocations[..output.relocation_count as usize] {
            let at = relocation.index as usize;
            let value = if relocation.kind == 0 {
                (relocation.target as i64 - (start + at + 4) as i64) as i32 as u32
            } else { (start + relocation.target as usize) as u32 };
            code[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        for &slot in &links[..output.link_count as usize] {
            assert_eq!(code[slot as usize], 0xe9);
            self.slot_owners.insert((start + slot as usize) as u32, key);
        }
        self.cursor = (start + length + 15) & !15;
        self.blocks += 1;
        self.instructions += output.instructions as usize;
        let pointer = unsafe { self.region.add(start) };
        self.table.copy_within(row..row + 2, row + 2);
        self.table[row] = key;
        self.table[row + 1] = pointer as u64;
        Some(pointer)
    }

    fn link(&mut self, slot: u32, target: u64) {
        assert!(self.slot_owners.contains_key(&slot), "link request for an unknown slot {slot:#x}");
        let rel = (target as i64 - (self.region as i64 + slot as i64 + 5)) as i32;
        unsafe {
            *self.region.add(slot as usize) = 0xe9;
            core::ptr::copy_nonoverlapping(rel.to_le_bytes().as_ptr(), self.region.add(slot as usize + 1), 4);
        }
        self.links += 1;
    }

    /// runs until the pc reaches `end`; returns the instructions retired
    fn run(&mut self, m: &mut Machine, end: u32, budget: u64) -> u64 {
        m.set64(ctx::TABLE, self.table.as_ptr() as u64);
        let address = unsafe { self.region.add(self.runtime.entry as usize) };
        let sysv: unsafe extern "C" fn(*mut u8, *const u8) = unsafe { core::mem::transmute(address) };
        let windows: unsafe extern "win64" fn(*mut u8, *const u8) = unsafe { core::mem::transmute(address) };
        let win64 = self.win64;
        let entry = |context: *mut u8, code: *const u8| unsafe { if win64 { windows(context, code) } else { sysv(context, code) } };
        let stops = [end];
        let mut retired = 0u64;
        let mut steps = 0;
        while m.regs[15] != end {
            steps += 1;
            assert!(steps < 200_000 && retired < budget, "runaway at {:#x}", m.regs[15]);
            let pc = m.regs[15];
            let thumb = m.thumb();
            if m.it_state != 0 { m.step(); retired += 1; continue; }
            let Some(code) = self.code(m, pc, thumb, &stops) else { m.step(); retired += 1; continue; };
            m.set64(ctx::RETIRED, retired);
            m.set64(ctx::LIMIT, retired + 100_000);
            m.set32(ctx::EXIT_REASON, 0);
            m.set32(ctx::EXIT_DEOPT, 0);
            m.set32(ctx::EXIT_IT_STATE, 0);
            entry(m.base(), code);
            retired = m.get64(ctx::RETIRED);
            let reason = m.get32(ctx::EXIT_REASON);
            if reason == 4 {
                let slot = m.get32(ctx::LINK_SLOT);
                let target = m.get64(ctx::LINK_TARGET);
                self.link(slot, target);
            }
            if m.get32(ctx::EXIT_DEOPT) != 0 { m.it_state = m.get32(ctx::EXIT_IT_STATE); DEOPTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed); }
        }
        retired
    }
}

fn advance_it(state: u32) -> u32 { super::advance_it(state) }

/// registers that random instructions may write, and the ones that address memory
struct Roles { dests: u32, bases: u32, offset: u32 }
const ARM_ROLES: Roles = Roles { dests: 0x07ff, bases: 1 << 12 | 1 << 13, offset: 11 };
const THUMB_ROLES: Roles = Roles { dests: 0x003f, bases: 1 << 7 | 1 << 12 | 1 << 13, offset: 6 };

fn acceptable(instruction: Instruction, roles: &Roles) -> bool {
    let dest = |r: u32| r < 15 && roles.dests & (1 << r) != 0;
    match instruction {
        Instruction::Alu { op, rd, .. } => (8..=11).contains(&op) || dest(rd),
        Instruction::Wide { rd, .. } | Instruction::Shift { rd, .. } | Instruction::Multiply { rd, .. } |
        Instruction::Extend { rd, .. } | Instruction::Reverse { rd, .. } | Instruction::BitField { rd, .. } => dest(rd),
        Instruction::Memory { load, width, rn, rt, rt2, offset, .. } => {
            let base = roles.bases & (1 << rn) != 0 || rn == 15 && load;
            let offset = match offset { Operand::Register(rm, kind, amount) => rm == roles.offset && (kind == 0 && amount <= 3 || kind == 1 || kind == 2), _ => true };
            let targets = if load { dest(rt) && (width != 8 || dest(rt2)) } else { rt != 15 };
            base && offset && targets
        }
        Instruction::Multiple { load, rn, list, .. } => roles.bases & (1 << rn) != 0 && list & 0x8000 == 0 && (!load || list & !roles.dests == 0),
        Instruction::Nop | Instruction::ClearExclusive => true,
        Instruction::MultiplyAccumulate { rd, .. } | Instruction::BitInsert { rd, .. } | Instruction::ExtendAdd { rd, .. } => dest(rd),
        Instruction::MultiplyLong { lo, hi, .. } => dest(lo) && dest(hi),
        Instruction::AluShifted { op, rd, .. } => (8..=11).contains(&op) || dest(rd),
        Instruction::VectorLogical { .. } | Instruction::VectorAdd { .. } | Instruction::VectorShift { .. } | Instruction::VectorExtract { .. } |
        Instruction::VectorReverse { .. } | Instruction::VectorImmediate { .. } => true,
        Instruction::VectorDuplicate { rt, .. } => rt < 15,
        Instruction::VectorMoveTwo { to_core, rt, rt2, .. } => if to_core { dest(rt) && dest(rt2) } else { rt < 15 && rt2 < 15 },
        Instruction::SaturatingBytes { rd, .. } | Instruction::Extend16 { rd, .. } => dest(rd),
        Instruction::Coprocessor { cp: 10, opc1, crn, crm, opc2, rt, load } => opc1 == 0 && crm == 0 && opc2 & 3 == 0 && (dest(rt) || !load && rt < 15) || opc1 == 7 && crn == 1 && load && (rt == 15 || dest(rt)),
        Instruction::VectorElements { rn, rm, .. } => roles.bases & (1 << rn) != 0 && (rm == 15 || rm == 13 || rm == roles.offset),
        Instruction::VectorTransfer { load, rn, .. } => roles.bases & (1 << rn) != 0 || rn == 15 && load,
        Instruction::Exclusive { load, size, rn, rt, rt2, rd, .. } => roles.bases & (1 << rn) != 0 &&
            if load { dest(rt) && (size != 8 || dest(rt2)) } else { dest(rd) && rt < 15 && (size != 8 || rt2 < 15) },
        _ => false,
    }
}

fn random_arm(rng: &mut Rng) -> u32 {
    loop {
        let condition = if rng.below(3) == 0 { rng.below(15) } else { 14 } << 28;
        let word = match rng.below(9) {
            0 | 1 => condition | 0x0200_0000 | rng.next() & 0x01ff_ffff,
            2 | 3 => condition | rng.next() & 0x01ff_ffef,
            4 => condition | 0x0300_0000 | rng.next() & 0x004f_ffff,
            5 => condition | 0x0680_0070 | [2, 3, 6, 7][rng.below(4) as usize] << 20 | 0xf << 16 | rng.next() & 0xfc0f,
            6 => condition | 0x0400_0000 | rng.next() & 0x03ff_ffef,
            7 => condition | 0x0000_0090 | rng.next() & 0x01ff_ff6f | rng.below(3) + 1 << 5,
            _ => condition | 0x0800_0000 | rng.next() & 0x01ff_ffff & !(1 << 22),
        };
        if let Some((instruction, _)) = decode_arm(word, CODE) {
            if acceptable(instruction, &ARM_ROLES) { return word; }
        }
    }
}

fn random_thumb(rng: &mut Rng) -> Vec<u16> {
    loop {
        if rng.below(3) == 0 {
            let first = (0xe800 | rng.next() & 0x17ff) as u16;
            let second = rng.next() as u16;
            if first >> 11 < 0x1d { continue; }
            if let Some((instruction, _)) = decode_thumb32(first, second, CODE) {
                if acceptable(instruction, &THUMB_ROLES) { return vec![first, second]; }
            }
        } else {
            let hw = rng.next() as u16;
            if hw >> 11 >= 0x1d || hw & 0xf000 == 0xd000 || hw & 0xf800 == 0xe000 || hw & 0xff00 == 0xbf00 { continue; }
            if let Some((instruction, _)) = decode_thumb(hw, CODE) {
                if acceptable(instruction, &THUMB_ROLES) { return vec![hw]; }
            }
        }
    }
}

fn setup(m: &mut Machine, rng: &mut Rng, thumb: bool, start: u32) {
    for r in 0..13 { m.regs[r] = rng.next(); }
    if rng.below(2) == 0 { m.regs[rng.below(11) as usize] = 0; }
    m.regs[11] = (rng.next() & 0x1fc) | if rng.below(4) == 0 { 1 } else { 0 };
    m.regs[6] = rng.next() & 0x1fe;
    m.regs[7] = DATA + 0x800 + (rng.next() & 0x7fc) + if rng.below(8) == 0 { 0xff8 } else { 0 };
    m.regs[12] = DATA + 0x4000 + (rng.next() & 0xffc);
    m.regs[13] = STACK;
    m.regs[14] = rng.next();
    m.regs[15] = start;
    for index in 16..256 { m.regs[index] = rng.next(); }
    m.regs[324 / 4] |= 0x4000_0000;
    // the saved status of svc mode: a plausible one (arm or thumb svc), its presence bit set
    m.regs[crate::interpreter::SAVED / 4 + 0x13] = (rng.next() & 0xf000_0000) | 0x13 | (rng.below(2) << 5);
    m.regs[crate::interpreter::SAVED_PRESENT / 4] = rng.next() | 1 << 0x13;
    for offset in [0x88, 0x8c, 0x90, 0xd0, 0xd4, 0xd8, 0xdc] { m.set32(offset, rng.next()); }
    m.set32(0x80, rng.below(2));
    m.set32(0x84, [m.regs[12], m.regs[13], m.regs[7], rng.next()][rng.below(4) as usize]);
    m.set32(ctx::NZCV, rng.next() & 0xf000_0000);
    m.set32(ctx::THUMB, thumb as u32);
    for offset in (0..0x10000).step_by(4) {
        let value = rng.next();
        let at = (DATA - RAM_BASE) as usize + offset;
        m.ram[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }
}

fn compare(reference: &mut Machine, translated: &mut Machine, what: &str) {
    for r in 0..16 {
        assert_eq!(reference.regs[r], translated.regs[r], "r{r} differs: {what}\n{:x?}\n{:x?}", &reference.regs[..16], &translated.regs[..16]);
    }
    assert_eq!(reference.flags(), translated.flags(), "flags differ: {what}");
    assert_eq!(reference.thumb(), translated.thumb(), "thumb differs: {what}");
    assert_eq!(&reference.regs[16..], &translated.regs[16..], "banked registers differ: {what}");
    for offset in [0x80, 0x84, 0x88, 0x8c, 0x90, 0x98, 0xb8, 0xd0, 0xd4, 0xd8, 0xdc, 0xe0, 0xe4, 0xe8] {
        assert_eq!(reference.get32(offset), translated.get32(offset), "context {offset:#x} differs: {what}");
    }
    if reference.ram != translated.ram {
        let first = reference.ram.iter().zip(&translated.ram).position(|(a, b)| a != b).unwrap();
        panic!("memory differs at {:#x}: {what}", RAM_BASE as usize + first);
    }
}

fn check(seed: u64, thumb: bool, start: u32, code: &[u8], lazy: bool) -> (usize, usize) { check_with(seed, thumb, start, code, lazy, |_| {}) }

/// a program of `code` at `start`: the same random start for both, interpreted and translated
fn check_with(seed: u64, thumb: bool, start: u32, code: &[u8], lazy: bool, adjust: impl Fn(&mut Machine)) -> (usize, usize) {
    let end = start + code.len() as u32;
    let mut rng = Rng(seed);
    let mut reference = Machine::new(false);
    let win64 = WIN64.with(|w| w.get());
    let mut translated = Machine::with_abi(lazy, win64);
    for m in [&mut reference, &mut translated] {
        m.write_code(start, code);
        setup(m, &mut Rng(rng.0), thumb, start);
        adjust(m);
    }
    rng.next();
    let mut steps = 0;
    while reference.regs[15] != end {
        reference.step();
        steps += 1;
        assert!(steps < 100_000, "reference runaway");
    }
    let mut jit = Jit::with_abi(win64);
    let retired = jit.run(&mut translated, end, 1_000_000);
    let what = format!("seed {seed} thumb {thumb} start {start:#x} code {:02x?}", code);
    compare(&mut reference, &mut translated, &what);
    assert_eq!(retired, steps as u64, "retired count differs: {what}");
    (jit.blocks, jit.links)
}

fn arm_program(rng: &mut Rng, count: usize) -> Vec<u8> {
    let mut words = Vec::new();
    for index in 0..count {
        // now and then a conditional branch over the next few, never past the end
        if rng.below(12) == 0 && index + 3 < count {
            let skip = rng.below(3);
            words.push((rng.below(15) << 28) | 0x0a00_0000 | skip);
            continue;
        }
        words.push(random_arm(rng));
    }
    words.iter().flat_map(|w| w.to_le_bytes()).collect()
}

fn thumb_program(rng: &mut Rng, count: usize) -> Vec<u8> {
    let mut halves: Vec<u16> = Vec::new();
    let mut i = 0;
    while i < count {
        i += 1;
        match rng.below(14) {
            0 => {
                // a conditional branch over the next instruction or two (each at most 4 bytes, counted in halfwords)
                halves.push(0xd000 | (rng.below(14) as u16) << 8 | rng.below(2) as u16);
                halves.push(0xbf00); halves.push(0xbf00);
            }
            1 => {
                // an it block of one to four instructions
                let first = rng.below(14) as u16;
                let length = rng.below(4) + 1;
                let mut mask = 0u16;
                for slot in 1..length { mask |= ((rng.below(2) as u16) ^ (first & 1)) << (4 - slot); }
                mask |= 1 << (4 - length);
                // the mask's then/else bits are relative to firstcond[0]
                let mut encoded = 0u16;
                for bit in (0..4).rev() {
                    let b = (mask >> bit) & 1;
                    encoded |= if bit as u32 > 4 - length { b ^ 0 } else { b } << bit;
                }
                halves.push(0xbf00 | first << 4 | encoded);
                for _ in 0..length { halves.extend(random_thumb(rng)); }
            }
            _ => halves.extend(random_thumb(rng)),
        }
    }
    halves.iter().flat_map(|h| h.to_le_bytes()).collect()
}

/// a 32-bit thumb instruction whose second halfword starts the next page, among plain arithmetic on both sides
#[test]
fn thumb_instructions_across_a_page() {
    let mut rng = Rng(0x7777_1234_abcd_0042);
    let arithmetic = |rng: &mut Rng| -> u16 {
        let (d, n, m) = (rng.below(8) as u16, rng.below(8) as u16, rng.below(8) as u16);
        match rng.below(4) {
            0 => 0x2000 | d << 8 | rng.below(256) as u16,       // movs rd, #imm
            1 => 0x1800 | m << 6 | n << 3 | d,                  // adds rd, rn, rm
            2 => (rng.below(32) as u16) << 6 | m << 3 | d,      // lsls rd, rm, #imm
            _ => 0x4040 | m << 3 | d,                           // eors rd, rm
        }
    };
    for seed in 0..300u64 {
        let mut halves: Vec<u16> = (0..6).map(|_| arithmetic(&mut rng)).collect();
        halves.push(0xf101 | rng.below(8) as u16);                                   // add.w rd, rn, #imm
        halves.push((rng.below(8) as u16) << 8 | rng.below(256) as u16);
        halves.extend((0..4).map(|_| arithmetic(&mut rng)));
        let code: Vec<u8> = halves.iter().flat_map(|h| h.to_le_bytes()).collect();
        check(seed + 1, true, CODE + 0x1000 - 14, &code, seed % 2 == 0);
    }
}

#[test]
fn runtime_assembles() {
    let jit = Jit::new();
    assert!(jit.runtime.length > 0);
    assert_eq!(jit.runtime.entry, 0);
}

#[test]
fn arm_random_programs_match_the_interpreter() {
    let mut rng = Rng(0x1234_5678_9abc_def1);
    let mut blocks = 0;
    for round in 0..6000 {
        let length = 1 + rng.below(60) as usize;
        let code = arm_program(&mut rng, length);
        let seed = rng.next() as u64 | 1;
        let (b, _) = check(seed, false, CODE, &code, round % 3 == 0);
        blocks += b;
    }
    assert!(blocks > 400);
}

#[test]
fn thumb_random_programs_match_the_interpreter() {
    let mut rng = Rng(0x0fed_cba9_8765_4321);
    for round in 0..6000 {
        let length = 1 + rng.below(50) as usize;
        let code = thumb_program(&mut rng, length);
        let seed = rng.next() as u64 | 1;
        check(seed, true, CODE, &code, round % 3 == 0);
    }
}

#[test]
fn blocks_across_a_page_end() {
    let mut rng = Rng(77);
    for round in 0..1000 {
        let thumb = round % 2 == 1;
        let code = if thumb { thumb_program(&mut rng, 40) } else { arm_program(&mut rng, 40) };
        let start = CODE + 0x1000 - 2 * (rng.below(30) + 1) * if thumb { 1 } else { 2 };
        check(rng.next() as u64 | 1, thumb, start, &code, false);
    }
}

#[test]
fn loops_link_their_blocks() {
    // mov r0, #200; loop: add r1, r1, r0; subs r0, r0, #1; bne loop
    let words = [0xe3a0_00c8u32, 0xe081_1000, 0xe250_0001, 0x1aff_fffc];
    let code: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
    let (_, links) = check(5, false, CODE, &code, false);
    assert!(links > 0, "the loop never linked");
    // thumb: movs r0, #200; loop: adds r1, r1, r0; subs r0, #1; bne loop
    let halves = [0x20c8u16, 0x1809, 0x3801, 0xd1fc];
    let code: Vec<u8> = halves.iter().flat_map(|h| h.to_le_bytes()).collect();
    let (_, links) = check(6, true, CODE, &code, false);
    assert!(links > 0, "the thumb loop never linked");
}

#[test]
fn interworking_and_calls() {
    // arm: add r0, pc, #1 (to the thumb code at +12 with bit 0); blx r0; b end; thumb: adds r1, #5; bx lr
    let arm = [0xe28f_0005u32, 0xe12f_ff30, 0xea00_0000];
    let mut code: Vec<u8> = arm.iter().flat_map(|w| w.to_le_bytes()).collect();
    for h in [0x3105u16, 0x4770] { code.extend(h.to_le_bytes()); }
    // b end lands past the thumb code
    let end_branch = 0xea00_0000u32 | 0;
    let _ = end_branch;
    check(9, false, CODE, &code, false);
}

/// every kind the compiler takes, one instruction at a time, so the flags it leaves are compared directly
#[test]
fn single_instructions_match_the_interpreter() {
    let mut rng = Rng(0x5151_7272_9393_a4a4);
    let mut kinds: HashMap<String, usize> = HashMap::new();
    for round in 0..30000 {
        let (thumb, code) = match round % 4 {
            0 => (false, if round % 8 == 0 { directed_arm(&mut rng) } else { random_arm(&mut rng) }.to_le_bytes().to_vec()),
            3 => (true, directed_thumb32(&mut rng)),
            1 => loop {
                let hw = rng.next() as u16;
                if hw >> 11 >= 0x1d || hw & 0xf000 == 0xd000 || hw & 0xf800 == 0xe000 || hw & 0xff00 == 0xbf00 { continue; }
                if let Some((i, _)) = decode_thumb(hw, CODE) { if acceptable(i, &THUMB_ROLES) { break (true, hw.to_le_bytes().to_vec()); } }
            },
            _ => loop {
                let first = (0xe800 | rng.next() & 0x17ff) as u16;
                let second = rng.next() as u16;
                if first >> 11 < 0x1d { continue; }
                if let Some((i, _)) = decode_thumb32(first, second, CODE) {
                    if acceptable(i, &THUMB_ROLES) { let mut v = first.to_le_bytes().to_vec(); v.extend(second.to_le_bytes()); break (true, v); }
                }
            },
        };
        let decoded = if !thumb { decode_arm(u32::from_le_bytes(code[..4].try_into().unwrap()), CODE).map(|d| d.0) }
            else if code.len() == 2 { decode_thumb(u16::from_le_bytes([code[0], code[1]]), CODE).map(|d| d.0) }
            else { decode_thumb32(u16::from_le_bytes([code[0], code[1]]), u16::from_le_bytes([code[2], code[3]]), CODE).map(|d| d.0) };
        let name = format!("{}{:?}", if thumb { if code.len() == 2 { "T16 " } else { "T32 " } } else { "A " }, decoded.unwrap());
        *kinds.entry(name.split(|c| c == ' ' || c == '{').take(2).collect::<Vec<_>>().join(" ")).or_default() += 1;
        check(rng.next() as u64 | 1, thumb, CODE, &code, round % 5 == 0);
    }
    let mut list: Vec<_> = kinds.into_iter().collect();
    list.sort();
    eprintln!("{list:?}");
}


/// arm encodings the random words rarely give: memory with the test's bases
fn directed_arm(rng: &mut Rng) -> u32 {
    loop {
        let rn = if rng.below(2) == 0 { 12 } else { 13 };
        let rd = rng.below(11);
        let condition = if rng.below(4) == 0 { rng.below(15) } else { 14 } << 28;
        let (rm, rs, ra) = (rng.below(11), rng.below(15), rng.below(11));
        let word = match rng.below(14) {
            3 => condition | rng.below(8) << 21 | rng.below(2) << 20 | rd << 16 | ra << 12 | rs << 8 | 0x90 | rm,
            4 | 5 => {
                let load = rng.below(2);
                let rt = if load == 1 { rd << 12 | 0xf } else { ra << 12 | rm };
                condition | 0x0180_0f90 | rng.below(4) << 21 | load << 20 | rn << 16 | (rt & 0xf00f) | (if load == 1 { 0 } else { 0 })
            }
            6 | 7 => condition | rng.below(16) << 21 | rng.below(2) << 20 | rng.below(15) << 16 | rd << 12 | rs << 8 | rng.below(4) << 5 | 0x10 | rm,
            8 => condition | 0x016f_0f10 | rd << 12 | rm,
            9 => condition | 0x06bf_0f30 | rng.below(2) << 22 | rng.below(2) << 7 | rd << 12 | rm,
            10 => condition | 0x07a0_0050 | rng.below(2) << 22 | rng.below(32) << 16 | rd << 12 | rng.below(32) << 7 | rm,
            11 => condition | 0x07c0_0010 | rng.below(32) << 16 | rd << 12 | rng.below(32) << 7 | if rng.below(4) == 0 { 15 } else { rm },
            12 => condition | 0x0680_0070 | [2, 3, 6, 7][rng.below(4) as usize] << 20 | rng.below(13) << 16 | rd << 12 | rng.below(4) << 10 | rm,
            13 => [0xf5d0_f000 | rng.below(16) << 16 | rng.below(4096), 0xf57f_f05f, 0xf57f_f04f, 0xf57f_f06f, 0xf57f_f01f][rng.below(5) as usize],
            0 => condition | 0x0400_0000 | rng.next() & 0x01b0_0fff | rn << 16 | rd << 12,
            1 => condition | 0x0600_0000 | rng.next() & 0x01b0_0f60 | rn << 16 | rd << 12 | 11,
            _ => condition | 0x0000_0090 | rng.next() & 0x01f0_0f6f & !0xf000 | rn << 16 | (rd & !1) << 12 | (rng.below(3) + 1) << 5,
        };
        if let Some((i, _)) = decode_arm(word, CODE) { if acceptable(i, &ARM_ROLES) { return word; } }
    }
}

/// thumb-2 encodings the random halfwords rarely give
fn directed_thumb32(rng: &mut Rng) -> Vec<u8> {
    loop {
        let (rd, rn, rm) = (rng.below(6), rng.below(13), rng.below(13));
        let base = [7, 12, 13][rng.below(3) as usize];
        let ra = rng.below(13);
        let (first, second): (u32, u32) = match rng.below(14) {
            6 => (0xe850 | base, rd << 12 | 0xf00 | rng.below(64)),
            7 => (0xe840 | base, rm << 12 | rd << 8 | rng.below(64)),
            8 => { let kind = [0x40, 0x50, 0x70][rng.below(3) as usize]; (0xe8d0 | base, rd << 12 | if kind == 0x70 { (rd ^ 1) << 8 } else { 0xf00 } | kind | 0xf) }
            9 => { let kind = [0x40, 0x50, 0x70][rng.below(3) as usize]; (0xe8c0 | base, rm << 12 | if kind == 0x70 { ra << 8 } else { 0xf00 } | kind | rd) }
            10 => (0xfb00 | rn, ra << 12 | rd << 8 | rng.below(2) << 4 | rm),
            11 => (0xfb80 | rng.below(4) << 5 | rn, rd << 12 | (rd + 1) << 8 | rm),
            12 => (0xf360 | if rng.below(4) == 0 { 15 } else { rn }, rng.below(8) << 12 | rd << 8 | rng.below(4) << 6 | rng.below(32)),
            13 => if rng.below(2) == 0 { (0xfa00 | [0, 1, 4, 5][rng.below(4) as usize] << 4 | rn.max(1), 0xf080 | rd << 8 | rng.below(4) << 4 | rm) }
                else { (0xfa20 | rng.below(2) << 4 | if rng.below(3) == 0 { 15 } else { rn }, 0xf080 | rd << 8 | rng.below(4) << 4 | rm) },
            0 => (0xf340 | (rng.below(2) << 7) | rn, (rng.below(8) << 12) | rd << 8 | rng.below(4) << 6 | rng.below(32)),
            1 => (0xfa90 | rm, 0xf080 | rd << 8 | rng.below(4) << 4 | rm),
            2 => (0xfab0 | rm, 0xf080 | rd << 8 | rm),
            3 => (0xfb00 | rn, 0xf000 | rd << 8 | rm),
            4 => (0xfa0f | [0, 1, 4, 5][rng.below(4) as usize] << 4, 0xf080 | rd << 8 | rng.below(4) << 4 | rm),
            _ => (0xfa00 | rng.below(4) << 5 | rng.below(2) << 4 | rn, 0xf000 | rd << 8 | rm),
        };
        if let Some((i, _)) = decode_thumb32(first as u16, second as u16, CODE) {
            if acceptable(i, &THUMB_ROLES) {
                let mut v = (first as u16).to_le_bytes().to_vec(); v.extend((second as u16).to_le_bytes()); return v;
            }
        }
    }
}

fn words(list: &[u32]) -> Vec<u8> { list.iter().flat_map(|w| w.to_le_bytes()).collect() }
fn halves(list: &[u16]) -> Vec<u8> { list.iter().flat_map(|h| h.to_le_bytes()).collect() }

#[test]
fn system_instructions_match_the_interpreter() {
    let mut rng = Rng(0xabcd_ef01_2345_6789);
    for round in 0..4000 {
        let rd = rng.below(11);
        let condition = if rng.below(3) == 0 { rng.below(15) } else { 14 } << 28;
        let word = match rng.below(10) {
            0 => condition | 0x010f_0000 | rd << 12,                                        // mrs rd, cpsr
            1 => condition | 0x014f_0000 | rd << 12,                                        // mrs rd, spsr
            2 => condition | 0x0128_f000 | 10,                                              // msr cpsr_f, r10
            3 => condition | 0x0328_f000 | rng.below(16) << 8 | rng.below(256),             // msr cpsr_f, #imm
            4 => condition | 0x0121_f000 | 10,                                              // msr cpsr_c, r10: the mode kept
            5 => condition | 0x0160_f000 | rng.below(16) << 16 | rng.below(11),             // msr spsr_<fields>, rm
            6 => 0xf10c_0000 | rng.below(8) << 6,                                           // cpsid
            7 => 0xf108_0000 | (rng.below(7) + 1) << 6,                                     // cpsie
            8 => condition | 0x0e1d_0f10 | (rng.below(3) + 2) << 5 | rd << 12 | 0x0010_0000, // mrc p15, 0, rd, c13, c0, 2..4
            _ => condition | 0x0e0d_0f10 | (rng.below(3) + 2) << 5 | rd << 12,              // mcr p15, 0, rd, c13, c0, 2..4
        };
        if decode_arm(word, CODE).is_none() { continue; }
        // the forms whose it or j bits or mode would change are the swift interpreter's
        if word & 0x0fb0_f000 == 0x0320_f000 && (word & 255).rotate_right(((word >> 8) & 15) * 2) & 0x0600_0000 != 0 { continue; }
        let control = [0xd3u32, 0x13, 0x53, 0x93][round as usize % 4];
        let r10 = (rng.next() & 0xf9ff_fe00) | (rng.next() & 0x1c0) | (control & 31);
        // an interrupt asserted now and then: cpsie must leave for it
        let program = words(&[word, 0xe280_0001]);
        let seed = rng.next() as u64 | 1;
        check_with(seed, false, CODE, &program, round % 2 == 0, |m| {
            if round % 7 == 0 { m.set32(ctx::SYSTEM_FLAGS, 3); }
            m.set32(ctx::CPSR_CONTROL, control);
            m.regs[10] = r10;
        });
    }
}

#[test]
fn unknown_instructions_run_in_place() {
    // add r0, r0, #1; mul r1, r2, r3 (left to the interpreter); mulne r4, r1, r1; add r0, r0, r1
    let program = words(&[0xe280_0001, 0xe001_0392, 0x1004_0191, 0xe080_0001]);
    for seed in 1..200 { check(seed, false, CODE, &program, seed % 2 == 0); }
}

#[test]
fn calls_and_returns() {
    // bl sub; add r0, r0, #2; b end; sub: push {r4, lr}; add r0, r0, #1; pop {r4, pc}
    let arm = words(&[0xeb00_0001, 0xe280_0002, 0xea00_0002, 0xe92d_4010, 0xe280_0001, 0xe8bd_8010]);
    for seed in 1..50 { check(seed, false, CODE, &arm, seed % 2 == 0); }
    // bl sub (thumb-2); adds r0, #2; b end; sub: push {r4, lr}; adds r0, #1; pop {r4, pc}
    let thumb = halves(&[0xf000, 0xf802, 0x3002, 0xe002, 0xb510, 0x3001, 0xbd10]);
    for seed in 1..50 { check(seed, true, CODE, &thumb, seed % 2 == 0); }
    // movs r0, #20; loop: subs r0, #1; cbz r0, done; b loop; done: nop
    let cbz = halves(&[0x2014, 0x3801, 0xb108, 0xe7fc, 0xbf00, 0xbf00]);
    for seed in 1..20 { check(seed, true, CODE, &cbz, false); }
    // ldr pc, [r12] after storing a thumb address there: str r1, [r12]; ldr pc, [r12]; (thumb) adds r2, #1; bx lr
    let start = CODE;
    let mut code = words(&[0xe28f_1009, 0xe58c_1000, 0xe59c_f000, 0xe1a0_0000]);
    code.extend(halves(&[0x3201, 0x4770]));
    for seed in 1..20 {
        check_with(seed, false, start, &code, false, |m| { m.regs[14] = start + code.len() as u32; });
    }
}

#[test]
fn it_blocks_deopt_at_devices() {
    let before = DEOPTS.load(std::sync::atomic::Ordering::Relaxed);
    let mut rng = Rng(99);
    for _ in 0..3000 {
        // it with a load or store through r7 that may reach the device page
        let first = rng.below(14) as u16;
        let memory = 0x6000 | (rng.below(2) as u16) << 11 | (rng.below(32) as u16) << 6 | 7 << 3 | rng.below(6) as u16;
        let code = halves(&[0xbf00 | first << 4 | 0x8, memory, 0x3001]);
        check_with(rng.next() as u64 | 1, true, CODE, &code, false, |m| { m.regs[7] = DEVICE - 64 + (rng_bits(m.regs[0]) & 0x7c); });
    }
    assert!(DEOPTS.load(std::sync::atomic::Ordering::Relaxed) > before, "no it block left at a device");
}

fn rng_bits(seed: u32) -> u32 { seed.wrapping_mul(0x9e37_79b1) >> 8 }

/// the same programs through the runtime made for windows' calling convention
#[test]
fn windows_calling_convention() {
    WIN64.with(|w| w.set(true));
    let mut rng = Rng(0x7777_1111_2222_3333);
    for round in 0..2000 {
        let thumb = round % 2 == 1;
        let code = if thumb { thumb_program(&mut rng, 30) } else { arm_program(&mut rng, 30) };
        check(rng.next() as u64 | 1, thumb, CODE, &code, round % 3 == 0);
    }
    let program = words(&[0xe280_0001, 0xe001_0392, 0x1004_0191, 0xe080_0001]);
    for seed in 1..50 { check(seed, false, CODE, &program, true); }
    WIN64.with(|w| w.set(false));
}

#[test]
#[ignore]
fn speed() {
    // r0 = 2_000_000; loop: ldr r1, [r12, #4]; add r1, r1, r0; str r1, [r12, #4]; eor r2, r2, r1, lsl #3; subs r0, r0, #1; bne loop
    let program = words(&[0xe59f_0014, 0xe59c_1004, 0xe081_1000, 0xe58c_1004, 0xe022_2181, 0xe250_0001, 0x1aff_fff9, 2_000_000]);
    let end = CODE + 7 * 4;
    let mut m = Machine::new(false);
    m.write_code(CODE, &program);
    setup(&mut m, &mut Rng(3), false, CODE);
    let mut jit = Jit::new();
    let started = std::time::Instant::now();
    let retired = jit.run(&mut m, end, u64::MAX);
    let spent = started.elapsed().as_secs_f64();
    eprintln!("jit: {retired} instructions in {spent:.3}s = {:.0} MIPS", retired as f64 / spent / 1e6);
    let mut r = Machine::new(false);
    r.write_code(CODE, &program);
    setup(&mut r, &mut Rng(3), false, CODE);
    let started = std::time::Instant::now();
    let mut steps = 0u64;
    while r.regs[15] != end { r.step(); steps += 1; }
    let spent = started.elapsed().as_secs_f64();
    eprintln!("rust interpreter: {steps} in {spent:.3}s = {:.0} MIPS", steps as f64 / spent / 1e6);
}

/// which instructions of the ios kernel the compiler does not decode, by the top bits of their encoding (a linear thumb
/// sweep, the kernel is mostly thumb-2). BRIGHTON_KERNEL points at kernel.macho
#[test]
#[ignore]
fn kernel_coverage() {
    let path = std::env::var("BRIGHTON_KERNEL").unwrap();
    let data = std::fs::read(path).unwrap();
    let r32 = |o: usize| u32::from_le_bytes(data[o..o + 4].try_into().unwrap());
    let mut ranges = vec![];
    let mut off = 28;
    for _ in 0..r32(16) {
        let (cmd, size) = (r32(off), r32(off + 4) as usize);
        if cmd == 1 {
            let name = String::from_utf8_lossy(&data[off + 8..off + 24]).trim_end_matches('\0').to_string();
            let (fileoff, filesize) = (r32(off + 32) as usize, r32(off + 36) as usize);
            if name == "__TEXT" { ranges.push((0x1000usize, 0x2862b0usize)); }
            if name == "__PRELINK_TEXT" { ranges.push((fileoff, filesize)); }
        }
        off += size;
    }
    let mut t16: HashMap<u16, usize> = HashMap::new();
    let mut t32: HashMap<u16, usize> = HashMap::new();
    let (mut ok, mut bad) = (0, 0);
    for (start, length) in ranges {
        let mut o = start;
        while o + 4 <= start + length {
            let hw = u16::from_le_bytes([data[o], data[o + 1]]);
            if hw >> 11 >= 0x1d {
                let second = u16::from_le_bytes([data[o + 2], data[o + 3]]);
                if decode_thumb32(hw, second, 0x1000).is_some() { ok += 1; } else { bad += 1; *t32.entry(hw & 0xfff0).or_default() += 1; }
                o += 4;
            } else {
                if decode_thumb(hw, 0x1000).is_some() || hw & 0xff00 == 0xbf00 { ok += 1; } else { bad += 1; *t16.entry(hw & 0xff00).or_default() += 1; }
                o += 2;
            }
        }
    }
    let mut a: Vec<_> = t32.into_iter().collect(); a.sort_by(|x, y| y.1.cmp(&x.1));
    let mut b: Vec<_> = t16.into_iter().collect(); b.sort_by(|x, y| y.1.cmp(&x.1));
    eprintln!("decoded {ok} not {bad}");
    eprintln!("t32: {:x?}", &a[..40.min(a.len())]);
    eprintln!("t16: {:x?}", &b[..20.min(b.len())]);
}

/// tbb and tbh through a table in data memory, and blx to thumb from arm
#[test]
fn table_branches_and_blx() {
    // thumb: r0 = index (0 to 3), r12 = table; tbb [r12, r0]; four targets each adding a different constant, then b end
    for half in [false, true] {
        for index in 0..4u32 {
            let tb = if half { [0xe8dcu16, 0xf010] } else { [0xe8dc, 0xf000] };
            // targets after the tb at offsets (in halfwords from pc + 4): each target is adds r1, #k; b end
            let mut code = vec![tb[0], tb[1]];
            for k in 0..4u16 { code.push(0x3100 | (k + 1)); code.push(0xe000 | ((5i32 - 2 * k as i32) as u16 & 0x7ff)); }
            // pad so every b lands on the same end
            let program = halves(&code);
            check_with(11 + index as u64, true, CODE, &program[..program.len() - 0], false, |m| {
                m.regs[0] = index;
                let table = m.regs[12];
                for k in 0..4u32 {
                    let entry = 2 * k; // halfwords from pc + 4 to target k
                    let at = (table - RAM_BASE) as usize + if half { k as usize * 2 } else { k as usize };
                    if half { m.ram[at..at + 2].copy_from_slice(&(entry as u16).to_le_bytes()); } else { m.ram[at] = entry as u8; }
                }
            });
        }
    }
    // arm: blx to thumb code that returns with bx lr
    let mut code = words(&[0xfa00_0001, 0xe280_0005, 0xea00_0000]);
    code.extend(halves(&[0x3107, 0x4770]));
    check(21, false, CODE, &code, false);
    // arm: add r1, pc, #5 (thumb code at +12); mov pc, r1 interworks; nop; thumb: adds r2, #1
    let mut code = words(&[0xe28f_1005, 0xe1a0_f001, 0xe1a0_0000]);
    code.extend(halves(&[0x3201]));
    for seed in 30..40 { check(seed, false, CODE, &code, false); }
}

/// an advanced simd or vfp transfer word in arm form (condition 15 for simd, 14 for the vfp ones)
fn random_vector(rng: &mut Rng, bases: &[u32], offset: u32) -> u32 {
    let r = |rng: &mut Rng| rng.below(16);
    let (d, n, m) = (rng.below(2), rng.below(2), rng.below(2));
    let (vd, vn, vm, q) = (r(rng), r(rng), r(rng), rng.below(2));
    let common = d << 22 | vn << 16 | vd << 12 | n << 7 | q << 6 | m << 5 | vm;
    match rng.below(11) {
        0 | 1 => 0xf200_0110 | rng.below(2) << 24 | rng.below(4) << 20 | common,
        2 => 0xf200_0800 | rng.below(2) << 24 | rng.below(4) << 20 | common,
        3 | 4 => {
            let long = rng.below(4) == 0;
            let imm6 = if long { rng.below(64) } else { 8 + rng.below(56) };
            0xf280_0010 | rng.below(2) << 24 | d << 22 | imm6 << 16 | vd << 12 | [0, 1, 4, 5][rng.below(4) as usize] << 8 | (long as u32) << 7 | q << 6 | m << 5 | vm
        }
        5 => 0xf2b0_0000 | d << 22 | vn << 16 | vd << 12 | rng.below(16) << 8 | n << 7 | q << 6 | m << 5 | vm,
        6 => 0xf3b0_0000 | d << 22 | rng.below(3) << 18 | vd << 12 | rng.below(3) << 7 | q << 6 | m << 5 | vm,
        7 => 0xf280_0010 | rng.below(2) << 24 | d << 22 | rng.below(8) << 16 | vd << 12 | rng.below(16) << 8 | q << 6 | rng.below(2) << 5 | rng.below(16),
        8 => 0xee80_0b10 | rng.below(2) << 22 | q << 21 | vn << 16 | rng.below(13) << 12 | d << 7 | rng.below(2) << 5,
        9 => {
            let rn = bases[rng.below(bases.len() as u32) as usize];
            let rm = [15, 13, offset][rng.below(3) as usize];
            0xf400_0000 | d << 22 | rng.below(2) << 21 | rn << 16 | vd << 12 | [7, 10, 6, 2][rng.below(4) as usize] << 8 | rng.below(4) << 6 | rng.below(4) << 4 | rm
        }
        _ => {
            let rn = bases[rng.below(bases.len() as u32) as usize];
            let (p, u, w) = [(1, 1, 0), (1, 0, 0), (0, 1, 0), (0, 1, 1), (1, 0, 1)][rng.below(5) as usize];
            let double = rng.below(2);
            let imm8 = if p == 1 && w == 0 { rng.below(64) } else { (1 + rng.below(6)) * (1 + double) };
            0xec00_0a00 | p << 24 | u << 23 | d << 22 | w << 21 | rng.below(2) << 20 | rn << 16 | vd << 12 | double << 8 | imm8
        }
    }
}

/// the thumb form of an arm-form vector word
fn thumb_vector(word: u32) -> Vec<u8> {
    let (first, second) = if word >> 25 == 0x79 { (0xef00 | (word >> 24 & 1) << 12 | (word >> 16) & 0xff, word & 0xffff) }
        else if word >> 24 == 0xf4 { (0xf900 | (word >> 16) & 0xff, word & 0xffff) } else { (word >> 16, word & 0xffff) };
    halves(&[first as u16, second as u16])
}

#[test]
fn vector_instructions_match_the_interpreter() {
    let mut rng = Rng(0x4242_1717_9898_3434);
    let mut made = 0;
    for round in 0..20000 {
        let thumb = round % 2 == 1;
        let word = random_vector(&mut rng, if thumb { &[7, 12, 13] } else { &[12, 13] }, if thumb { 6 } else { 11 });
        let code = if thumb { thumb_vector(word) } else { word.to_le_bytes().to_vec() };
        let decoded = if thumb { decode_thumb32(u16::from_le_bytes([code[0], code[1]]), u16::from_le_bytes([code[2], code[3]]), CODE) }
            else { decode_arm(word, CODE) };
        let Some((instruction, _)) = decoded else { continue };
        if !acceptable(instruction, if thumb { &THUMB_ROLES } else { &ARM_ROLES }) { continue; }
        made += 1;
        check(rng.next() as u64 | 1, thumb, CODE, &code, round % 4 == 0);
    }
    assert!(made > 10000, "only {made} vector instructions");
    // vmov d, r, r and vmov r, r, d and the two s register forms, arm and thumb
    for seed in 0..400u64 {
        let base = [0xec42_1b18u32, 0xec52_1b18, 0xec42_1a18, 0xec52_1a38, 0xec43_2b3f, 0xec53_2b3f][seed as usize % 6];
        let word = 0xe000_0000 | base & 0x0fff_ffff;
        assert!(matches!(decode_arm(word, CODE), Some((Instruction::VectorMoveTwo { .. }, _))), "{word:#x}");
        check(seed + 1, false, CODE, &words(&[word]), false);
        let thumb = [(base >> 16) as u16, base as u16];
        assert!(matches!(decode_thumb32(thumb[0], thumb[1], CODE), Some((Instruction::VectorMoveTwo { .. }, _))));
        let code: Vec<u8> = thumb.iter().flat_map(|h| h.to_le_bytes()).collect();
        check(seed + 1000, true, CODE, &code, false);
    }
    // uqsub8 and uqadd8
    for seed in 0..500u64 {
        let word = if seed % 2 == 0 { 0xe660_1ff2 } else { 0xe660_1f92 };
        check(seed + 1, false, CODE, &words(&[word]), false);
    }
}

/// the interpreter's vector results against values worked out by hand from the architecture manual
#[test]
fn vector_semantics_by_hand() {
    let cases: [(u32, u64, u64, u64, u64); 10] = [
        // word, d0 before, d1, d2, d0 after
        (0xf301_0112, 0, 0xff00_ff00_1234_5678, 0x0ff0_0ff0_ffff_0000, 0xf0f0_f0f0_edcb_5678), // veor d0, d1, d2
        (0xf3bc_0011, 0, 0x1234_5678_9abc_def0, 0, 0x0123_4567_09ab_cdef),                      // vshr.u32 d0, d1, #4
        (0xf298_0011, 0, 0x8000_7f00_ff00_0100, 0, 0xff80_007f_ffff_0001),                      // vshr.s16 d0, d1, #8
        (0xf3a8_0511, 0xaaaa_aaaa_bbbb_bbbb, 0x1122_3344_5566_7788, 0, 0x2233_44aa_6677_88bb), // vsli.32 d0, d1, #8
        (0xf3b8_0411, 0xaaaa_aaaa_bbbb_bbbb, 0x1122_3344_5566_7788, 0, 0xaa11_2233_bb55_6677), // vsri.32 d0, d1, #8
        (0xf2b1_0302, 0, 0x0706_0504_0302_0100, 0x0f0e_0d0c_0b0a_0908, 0x0a09_0807_0605_0403), // vext.8 d0, d1, d2, #3
        (0xf3b0_0001, 0, 0x0706_0504_0302_0100, 0, 0x0001_0203_0405_0607),                      // vrev64.8 d0, d1
        (0xf3b4_0081, 0, 0x3333_2222_1111_0000, 0, 0x2222_3333_0000_1111),                      // vrev32.16 d0, d1
        (0xf382_0e35, 0, 0, 0, 0xff00_ff00_00ff_00ff),                                          // vmov.i64 d0, #0xff00ff0000ff00ff
        (0xf201_0802, 0, 0x01ff_7f80_0000_00ff, 0x0101_0101_0101_0101, 0x0200_8081_0101_0100), // vadd.i8 d0, d1, d2
    ];
    for (word, d0, d1, d2, expected) in cases {
        for translated in [false, true] {
            let mut m = Machine::new(false);
            m.write_code(CODE, &word.to_le_bytes());
            setup(&mut m, &mut Rng(1), false, CODE);
            for (index, value) in [d0, d1, d2].iter().enumerate() {
                m.regs[16 + 2 * index] = *value as u32; m.regs[17 + 2 * index] = (*value >> 32) as u32;
            }
            if translated { Jit::new().run(&mut m, CODE + 4, 100); } else { m.step(); }
            let result = m.regs[16] as u64 | (m.regs[17] as u64) << 32;
            assert_eq!(result, expected, "{word:#x} translated {translated}: {result:#018x}");
        }
    }
}

#[test]
fn byte_pair_extends_and_vfp_moves() {
    let mut rng = Rng(0x5eed_0001);
    for round in 0..4000 {
        let rd = rng.below(11);
        let word = match round % 4 {
            0 => 0xe680_0070 | rng.below(2) << 22 | if rng.below(3) == 0 { 15 } else { rng.below(13) } << 16 | rd << 12 | rng.below(4) << 10 | rng.below(13),
            1 => 0xee00_0a10 | rng.below(2) << 20 | rng.below(16) << 16 | rd << 12 | rng.below(2) << 7,   // vmov s, r / r, s
            2 => 0xeef1_0a10 | if rng.below(2) == 0 { 15 } else { rd } << 12,                             // vmrs rt or apsr, fpscr
            _ => 0xe6cf_0070 | rd << 12 | rng.below(4) << 10 | rng.below(13),                               // uxtb16
        };
        let thumb = round % 8 >= 4 && round % 4 != 0 && round % 4 != 3;
        let code = if thumb { halves(&[(word >> 16) as u16, word as u16]) } else { word.to_le_bytes().to_vec() };
        check(rng.next() as u64 | 1, thumb, CODE, &code, false);
    }
}

#[test]
fn byte_pair_extends_by_hand() {
    // uxtb16 r0, r1; sxtb16 r0, r1; uxtab16 r0, r2, r1, ror #8
    let cases = [(0xe6cf_0071u32, 0x1122_3344u32, 0u32, 0x0022_0044u32), (0xe68f_0071, 0x80ff_7f81, 0, 0xffff_ff81),
                 (0xe6c2_0471, 0x00ff_ff00, 0xfffe_0001, 0xfffe_0100)];
    for (word, r1, r2, expected) in cases {
        for translated in [false, true] {
            let mut m = Machine::new(false);
            m.write_code(CODE, &word.to_le_bytes());
            setup(&mut m, &mut Rng(1), false, CODE);
            m.regs[1] = r1; m.regs[2] = r2;
            if translated { Jit::new().run(&mut m, CODE + 4, 100); } else { m.step(); }
            assert_eq!(m.regs[0], expected, "{word:#x} translated {translated}: {:#x}", m.regs[0]);
        }
    }
}


static SNIPPET_DOES_THE_WORK: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);

unsafe extern "C" fn snippet_helper(context: *mut u8, index: u32) -> u32 {
    assert_eq!(index, 3);

    let registers = *(context.add(ctx::REGISTERS as usize) as *const *mut u32);
    assert_eq!(*registers.add(15), CODE, "the snippet sees its own address in the pc");
    if !SNIPPET_DOES_THE_WORK.load(std::sync::atomic::Ordering::Relaxed) { return 0; }
    *registers.add(0) = 7;
    // flags the ios code would have left: z and c
    let flags = context.add(ctx::NZCV as usize) as *mut u32;
    *flags = 0x6000_0000;
    1
}

#[test]
fn snippets_replace_their_code() {
    // five mov r0, #1 the snippet stands for, then add r0, r0, #100
    let code = words(&[0xe3a0_0001, 0xe3a0_0001, 0xe3a0_0001, 0xe3a0_0001, 0xe3a0_0001, 0xe280_0064, 0xe1a0_0000]);
    for works in [true, false] {
        SNIPPET_DOES_THE_WORK.store(works, std::sync::atomic::Ordering::Relaxed);
        let mut m = Machine::new(false);
        m.write_code(CODE, &code);
        m.regs[15] = CODE;
        m.set32(ctx::THUMB, 0);
        m.set64(ctx::SNIPPET_HELPER, snippet_helper as *const () as usize as u64);
        let mut jit = Jit::new();
        jit.snippet = Some((CODE, 3, CODE + 20));
        jit.run(&mut m, CODE + 24, 1000);
        assert_eq!(m.regs[0], if works { 107 } else { 101 });
        if works { assert_eq!(m.flags(), 0x6000_0000); }
    }
}

#[test]
fn multiply_high_and_pack() {
    // smmul r0, r1, r2; smmulr r3, r1, r2; smmla r4, r1, r2, r5; smmls r6, r1, r2, r5; pkhbt r7, r1, r2, lsl #8; pkhtb r8, r1, r2, asr #12;
    // pkhtb r9, r1, r2, asr #32
    let arm = words(&[0xe750_f211, 0xe753_f231, 0xe754_5211, 0xe756_52d1, 0xe681_7412, 0xe681_8652, 0xe681_9052, 0xe1a0_0000]);
    for seed in 1..200 { check(seed, false, CODE, &arm, seed % 2 == 0); }
    // the same in thumb-2: smmul r0, r1, r2; smmulr r3, r1, r2; smmla r4, r1, r2, r5; smmls r6, r1, r2, r5;
    // pkhbt r7, r1, r2, lsl #8; pkhtb r8, r1, r2, asr #12
    let thumb = halves(&[0xfb51, 0xf002, 0xfb51, 0xf312, 0xfb51, 0x5402, 0xfb61, 0x5602, 0xeac1, 0x2702, 0xeac1, 0x3822, 0xbf00, 0xbf00]);
    for seed in 1..200 { check(seed, true, CODE, &thumb, seed % 2 == 0); }
}

#[test]
fn multiply_high_and_pack_by_hand() {
    let mut regs = [0u32; 16];
    let product = |a: u32, b: u32| ((a as i32 as i64) * (b as i32 as i64)) as u64;
    regs[1] = 0x8000_0001; regs[2] = 0x7fff_ffff; regs[5] = 0x1234_5678;
    let expect_smmul = (product(regs[1], regs[2]) >> 32) as u32;
    let expect_smmla = (((regs[5] as u64) << 32).wrapping_add(product(regs[1], regs[2])) >> 32) as u32;
    let expect_smmls = (((regs[5] as u64) << 32).wrapping_sub(product(regs[1], regs[2])) >> 32) as u32;
    assert_eq!(expect_smmul, 0xc000_0000);
    let mut m = Machine::new(false);
    m.write_code(CODE, &words(&[0xe750_f211, 0xe754_5211, 0xe756_52d1, 0xe681_7412, 0xe681_8652, 0xe1a0_0000]));
    m.regs[1] = regs[1]; m.regs[2] = regs[2]; m.regs[5] = regs[5];
    m.regs[15] = CODE;
    let mut jit = Jit::new();
    jit.run(&mut m, CODE + 20, 100);
    assert_eq!(m.regs[0], expect_smmul);
    assert_eq!(m.regs[4], expect_smmla);
    assert_eq!(m.regs[6], expect_smmls);
    assert_eq!(m.regs[7], (regs[1] & 0xffff) | ((regs[2] << 8) & 0xffff_0000));
    assert_eq!(m.regs[8], (regs[1] & 0xffff_0000) | ((regs[2] as i32 >> 12) as u32 & 0xffff));
}
