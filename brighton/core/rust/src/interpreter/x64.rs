//! Windows x64 backend for the batched interpreter. Blocks use the same
//! register file, TLB and instruction budget as `run`. They never call out:
//! slow paths leave before the responsible instruction, including its IT
//! state. Only the emulation thread owns or executes this arena.

mod asm;
mod translate;

use super::{get, host, possible_stop, set, Batch, Tlb};
use asm::*;
use core::{mem, ptr, slice};

// Win64 nonvolatile registers saved once per chain. AX/CX/DX and R8/R9 are
// scratch. The dispatch key is the guest PC with Thumb state in bit zero.
const REGS: Reg = DI;
const CTX: Reg = SI;
const TLB: Reg = BX;
const PAGE: Reg = BP;
const KEY: Reg = R10;
const TAG: Reg = R11;
const FLAGS: Reg = R12;
const MASK: Reg = R13;
const TABLE: Reg = R14;
const LEFT: Reg = R15;

// The ARM64 backend doesn't coexist with this one. Its dispatcher fields
// are scratch space here; the interpreter's architectural fields are shared.
const PACKED: usize = 0x50;
const NEXT: usize = 0x54;
const SLOTS: usize = 0x58;
const REASON: usize = 0x78;
const SLOW: u32 = 2;

pub(super) unsafe fn needs_interpreter(context: *mut u8) -> bool { get(context, REASON) == SLOW }

// LAHF puts S, Z, C in bits 15, 14, 8. SETO supplies bit zero.
fn pack(nzcv: u32) -> u32 {
    (nzcv >> 16 & 0xc000) | (nzcv >> 21 & 0x100) | (nzcv >> 28 & 1)
}
fn unpack(flags: u32) -> u32 {
    (flags & 0xc000) << 16 | (flags & 0x100) << 21 | (flags & 1) << 28
}

const COUNT: usize = 1 << 19;
const BLOCK_SPACE: usize = 12 << 10;
// Reclaim the arena in slices so recently compiled system and shared code
// survives a whole-arena reset. Direct chains never cross a slice boundary.
const SEGMENT: usize = 24 << 20;
const HOT: u16 = 4;
const RETRY: u16 = 64;
fn index(key: u32) -> usize { ((key >> 1 ^ key >> 13) as usize) & (COUNT - 1) }

#[repr(C)]
#[derive(Clone, Copy)]
struct Slot {
    key: u32,
    candidate: u16,
    remaining: u16,
    code: *const u8,
}
const _: () = assert!(mem::size_of::<Slot>() == 16 && mem::offset_of!(Slot, code) == 8);

impl Slot {
    // The index already determines bits 1..19 given bits 20..31. Count
    // misses for a second key without displacing a live translation on
    // the first visit. Only the full 32-bit key can select executable code.
    fn ready(&mut self, key: u32) -> bool {
        let tag = ((key >> 19 & !1) | (key & 1)) as u16;
        if self.candidate != tag || self.remaining == 0 {
            self.candidate = tag;
            self.remaining = HOT;
        }
        self.remaining -= 1;
        self.remaining == 0
    }

    fn saved(self, rx: *const u8) -> Saved {
        // A non-null entry is always inside this arena, past the runtime.
        let offset = if self.code.is_null() { 0 } else { self.code as usize - rx as usize };
        Saved { key: self.key, offset: offset as u32 }
    }
}

// Keep generated dispatch at one 16-byte slot per index. On a conflict,
// Rust can restore one of three displaced blocks without translating it
// again. Offset zero means empty; an arena is at most i32::MAX bytes.
#[derive(Clone, Copy)]
struct Saved {
    key: u32,
    offset: u32,
}

#[derive(Clone, Copy)]
struct Runtime {
    low: usize,
    slots: *const Slot,
    rx: *const u8,
    key: u32,
    entry: usize,
    exit: usize,
    slow: usize,
    dispatch: usize,
    end: usize,
}

type Invalidate = unsafe extern "C" fn(*const u8, *mut u8, usize);
type Enter = unsafe extern "C" fn(*mut u8, *mut u8, *const u8, u32) -> u32;

// All fields have a valid zero representation. Until configured, this
// requires no executable memory and the regular Rust loop runs unchanged.
pub(super) struct Cache {
    rx: *const u8,
    rw: *mut u8,
    capacity: usize,
    cursor: usize,
    end: usize,
    wrapped: bool,
    invalidate: Option<Invalidate>,
    runtime: Runtime,
    retired: u64,
    entries: u64,
    blocks: u64,
    stale: u64,
    flushes: u64,
    slots: [Slot; COUNT],
    displaced: [[Saved; 3]; COUNT],
}

impl Cache {
    pub fn enabled(&self) -> bool { !self.rx.is_null() }

    fn reset(&mut self) {
        // Nothing links directly to reclaimed code. Empty all slots before
        // reusing the space, while no block is running.
        unsafe {
            ptr::write_bytes(self.slots.as_mut_ptr(), 0, COUNT);
            ptr::write_bytes(self.displaced.as_mut_ptr(), 0, COUNT);
        }
        self.cursor = self.runtime.end;
        self.end = self.capacity.min(SEGMENT);
        self.wrapped = false;
        self.flushes += 1;
    }

    unsafe fn next_segment(&mut self) {
        let mut start = self.end;
        if self.capacity - start < BLOCK_SPACE {
            start = 0;
            self.wrapped = true;
        }
        self.end = self.capacity.min(start + SEGMENT);
        self.cursor = start.max(self.runtime.end);
        if !self.wrapped { return; }
        // The slice about to be overwritten loses every entry that points
        // into it before its old machine code is replaced.
        let base = self.rx.add(start) as usize;
        let size = self.end - start;
        for slot in &mut self.slots {
            if (slot.code as usize).wrapping_sub(base) < size {
                *slot = Slot { key: 0, candidate: 0, remaining: 0, code: ptr::null() };
            }
        }
        for ways in &mut self.displaced {
            for saved in ways {
                if (saved.offset as usize).wrapping_sub(start) < size {
                    *saved = Saved { key: 0, offset: 0 };
                }
            }
        }
        self.flushes += 1;
    }

    #[inline(never)]
    unsafe fn compile(&mut self, key: u32, page: *mut u8, filter: *const u64) -> *const u8 {
        if self.end - self.cursor < BLOCK_SPACE { self.next_segment(); }
        let start = self.cursor;
        let code = self.rx.add(start);
        let output = self.rw.add(start);
        let mut a = Asm::new(slice::from_raw_parts_mut(output, BLOCK_SPACE), start);
        let bytes = &*page.cast::<[u8; 4096]>();
        let rt = Runtime { low: start / SEGMENT * SEGMENT, slots: self.slots.as_ptr(), rx: self.rx, key,
                           ..self.runtime };
        let Some((entry, size)) = translate::block(&mut a, rt, key, bytes, filter) else {
            // An unsupported instruction can be visited millions of times.
            // Keep interpreting the actual bytes and retry translation later.
            self.slots[index(key)].remaining = RETRY;
            return ptr::null();
        };
        self.invalidate.unwrap()(code, output, size);
        let code = self.rx.add(entry);
        self.cursor = (start + size + 15) & !15;
        self.blocks += 1;
        let i = index(key);
        let old = self.slots[i];
        if !old.code.is_null() {
            self.displaced[i].rotate_right(1);
            self.displaced[i][0] = old.saved(self.rx);
        }
        self.slots[i] = Slot { key, candidate: 0, remaining: 0, code };
        code
    }

    /// The outer loop has already checked the initial PC. Never make a
    /// dispatchable entry for a potential hook, including a false positive.
    #[inline(never)]
    pub unsafe fn execute(&mut self, context: *mut u8, batch: &mut Batch<'_>, filter: *const u64,
                          budget: u32) -> u32 {
        let regs = *context.cast::<*mut u32>();
        let pc = *regs.add(15);
        if pc & 1 != 0 { return 0; }
        if possible_stop(filter, pc) { return 0; }
        let key = pc | (get(context, 0x0c) & 1);
        let i = index(key);
        let slot = &mut self.slots[i];
        if slot.key != key {
            if let Some(saved) = self.displaced[i].iter_mut().find(|v| v.key == key && v.offset != 0) {
                let entry = self.rx.add(saved.offset as usize);
                *saved = slot.saved(self.rx);
                slot.key = key;
                slot.code = entry;
            }
        }
        let mut code = if slot.key == key { slot.code } else { ptr::null() };
        if code.is_null() && !slot.ready(key) { return 0; }
        let page = pc & !4095;
        if batch.page != page {
            let tlb = *context.add(0xc0).cast::<*mut Tlb>();
            let Some(base) = host(&mut *tlb, page, 2, true, 4096) else { return 0; };
            batch.page = page;
            batch.host = base;
        }
        if code.is_null() {
            code = self.compile(key, batch.host, filter);
            if code.is_null() { return 0; }
        }
        set(context, PACKED, pack(get(context, 8)));
        set(context, NEXT, key);
        set(context, REASON, 0);
        ptr::write(context.add(SLOTS).cast::<*const Slot>(), self.slots.as_ptr());
        let enter: Enter = mem::transmute(self.rx);
        let left = enter(context, batch.host, code, budget);
        let next = get(context, NEXT);
        *regs.add(15) = next & !1;
        set(context, 0x0c, next & 1);
        set(context, 8, unpack(get(context, PACKED)));
        let reason = get(context, REASON);
        if reason > SLOW {
            // Only the block that detected stale bytes is cleared. A direct
            // chain may still enter it from an older translation, whose entry
            // check keeps exiting safely until the slot holds current code.
            let slot = &mut self.slots[index(next)];
            if slot.code as usize == self.rx as usize + reason as usize { slot.code = ptr::null(); }
            self.stale += 1;
        }
        let ran = budget - left;
        self.retired += ran as u64;
        self.entries += 1;
        ran
    }
}

/// # Safety
/// `storage` is a freshly zeroed interpreter cache. The two mappings must
/// cover the same `length` bytes and outlive every use of this cache.
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_init(storage: *mut u8, rx: *const u8, rw: *mut u8, length: usize,
                                          invalidate: Option<Invalidate>) -> u32 {
    if storage.is_null() || rx.is_null() || rw.is_null() || rx == rw.cast_const() || invalidate.is_none() ||
        !(2 * BLOCK_SPACE..=i32::MAX as usize).contains(&length) { return 0; }
    let cache = &mut (*storage.cast::<super::Storage>()).native;
    let mut a = Asm::new(slice::from_raw_parts_mut(rw, BLOCK_SPACE), 0);
    let runtime = runtime(&mut a);
    let Some(size) = a.size() else { return 0; };
    let capacity = length & !15;
    if runtime.end > capacity || capacity - runtime.end < BLOCK_SPACE || runtime.end > capacity.min(SEGMENT) { return 0; }
    invalidate.unwrap()(rx, rw, size);
    cache.runtime = runtime;
    cache.cursor = runtime.end;
    cache.end = capacity.min(SEGMENT);
    cache.wrapped = false;
    cache.rx = rx;
    cache.rw = rw;
    cache.capacity = capacity;
    cache.invalidate = invalidate;
    1
}

/// # Safety
/// The owning CPU calls this between batches when its hook set changes.
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_reset(storage: *mut u8) {
    (*storage.cast::<super::Storage>()).native.reset();
}

/// # Safety
/// The cache belongs to this thread and `out` holds six 64-bit counters.
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_statistics(storage: *const u8, out: *mut u64) {
    let cache = &(*storage.cast::<super::Storage>()).native;
    let values = [cache.retired, cache.entries, cache.blocks, cache.cursor as u64, cache.stale, cache.flushes];
    ptr::copy_nonoverlapping(values.as_ptr(), out, values.len());
}

/// CX = virtual address. An exact tag and non-null host pointer are
/// required even for instruction fetches. R9 = page base on success.
fn lookup(a: &mut Asm<'_>, access: i32, miss: usize) {
    a.mov(DX, CX);
    a.shift(SHR, DX, 12);
    a.alu_mem(XOR, DX, at(TLB, mem::offset_of!(Tlb, asid_mix) as i32));
    a.alu(AND, DX, MASK);
    a.mov(AX, CX);
    a.imm(AND, AX, !4095);
    a.alu(OR, AX, TAG);
    a.load64(R9, at(TLB, mem::offset_of!(Tlb, tags) as i32 + access * 8));
    a.alu_mem(CMP, AX, indexed(R9, DX, 2, 0));
    a.jcc(NE, miss);
    a.load64(R9, at(TLB, mem::offset_of!(Tlb, hosts) as i32 + access * 8));
    a.load64(R9, indexed(R9, DX, 3, 0));
    a.test64(R9);
    a.jcc(E, miss);
}

fn runtime(a: &mut Asm<'_>) -> Runtime {
    let saved = [BX, BP, SI, DI, R12, R13, R14, R15];
    for r in saved { a.push(r); }
    a.mov64(CTX, CX);
    a.mov64(PAGE, DX);
    a.mov(LEFT, R9);
    a.load64(REGS, at(CTX, 0));
    a.load64(TLB, at(CTX, 0xc0));
    a.load64(TABLE, at(CTX, SLOTS as i32));
    a.load(TAG, at(TLB, mem::offset_of!(Tlb, asid_tag) as i32));
    a.load(MASK, at(TLB, mem::offset_of!(Tlb, entries) as i32));
    a.imm(SUB, MASK, 1);
    a.load(FLAGS, at(CTX, PACKED as i32));
    a.load(KEY, at(CTX, NEXT as i32));
    a.jump_reg(R8);

    let exit = a.pos();
    a.store(at(CTX, PACKED as i32), FLAGS);
    a.store(at(CTX, NEXT as i32), KEY);
    a.mov(AX, LEFT);
    for r in saved.into_iter().rev() { a.pop(r); }
    a.byte(0xc3); // ret
    let slow = a.pos();
    a.store_imm(at(CTX, REASON as i32), SLOW);
    a.jump(exit);

    let dispatch = a.pos();
    a.mov(CX, KEY);
    lookup(a, 2, exit);
    a.mov64(PAGE, R9);
    // Same hash as index(). Guest bytes are never host jump addresses.
    a.mov(AX, KEY);
    a.shift(SHR, AX, 1);
    a.shift(SHR, CX, 13);
    a.alu(XOR, AX, CX);
    a.imm(AND, AX, COUNT as u32 - 1);
    a.shift(SHL, AX, 4);
    a.alu_mem(CMP, KEY, indexed(TABLE, AX, 0, 0));
    a.jcc(NE, exit);
    a.load64(DX, indexed(TABLE, AX, 0, 8));
    a.test64(DX);
    a.jcc(E, exit);
    a.jump_reg(DX);
    Runtime { low: 0, slots: ptr::null(), rx: ptr::null(), key: 0, entry: 0, exit, slow, dispatch,
              end: (a.pos() + 15) & !15 }
}
