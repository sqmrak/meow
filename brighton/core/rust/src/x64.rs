//! the x86-64 back end of the translator: the runtime stubs translated code runs between, and a block compiler that turns
//! the instructions `cpu` decodes into x86-64. It mirrors `compiler.rs`, which emits arm64, and shares its decoder, its
//! context layout and its contract with DBTEngine.swift.
//!
//! Host registers while translated code runs:
//! - rbx: the ios register block (r0 to r15 at 4 bytes each, then the banks)
//! - rbp: the DBTEngine context
//! - r12: retired instructions, r13: the retired count to leave at
//! - r14d: the ios NZCV, in the bits of the cpsr (31 to 28), every other bit clear
//! The rest is scratch. The stack pointer is 16-byte aligned in a block, so the runtime can call C from it.
//!
//! The code is position independent apart from rel32 branches to the runtime and between blocks, and one imm32 that
//! names a link slot: the relocations tell Swift where they are. A link slot is a `jmp rel32`, to the next instruction
//! (the way to the linking dispatcher) until it is linked to a block.

use crate::compiler::{CompileConfig, CompileOutput, Relocation};
use crate::cpu::{decode_arm, decode_thumb, decode_thumb32, inside_it, Instruction, Operand, ORN};

pub const RAX: u8 = 0;
pub const RCX: u8 = 1;
pub const RDX: u8 = 2;
pub const RBX: u8 = 3;
pub const RSP: u8 = 4;
pub const RBP: u8 = 5;
pub const RSI: u8 = 6;
pub const RDI: u8 = 7;
pub const R8: u8 = 8;
pub const R9: u8 = 9;
pub const R10: u8 = 10;
pub const R11: u8 = 11;
pub const R12: u8 = 12;
pub const R13: u8 = 13;
pub const R14: u8 = 14;
pub const R15: u8 = 15;

/// the C calling convention: the first three integer arguments, windows' or the system v one
const WIN64_ARGS: [u8; 3] = [RCX, RDX, R8];
const SYSV_ARGS: [u8; 3] = [RDI, RSI, RDX];

/// condition codes of jcc, setcc and cmovcc
const O: u8 = 0;
const AE: u8 = 3;
const E: u8 = 4;
const NE: u8 = 5;
const S: u8 = 8;
const NS: u8 = 9;
const LE: u8 = 0xe;

/// `DBTEngine.Context`
pub mod ctx {
    pub const REGISTERS: i32 = 0x00;
    pub const NZCV: i32 = 0x08;
    pub const THUMB: i32 = 0x0c;
    pub const RETIRED: i32 = 0x10;
    pub const LIMIT: i32 = 0x18;
    pub const SNIPPET_HELPER: i32 = 0xb0;
    pub const READ_TAGS: i32 = 0x20;
    pub const READ_HOSTS: i32 = 0x28;
    pub const WRITE_TAGS: i32 = 0x30;
    pub const WRITE_HOSTS: i32 = 0x38;
    pub const EXECUTE_TAGS: i32 = 0x40;
    pub const EXECUTE_PAGES: i32 = 0x48;
    pub const ASID_MIX: i32 = 0x50;
    pub const ASID_TAG: i32 = 0x54;
    pub const TABLE: i32 = 0x58;
    pub const EXIT_IT_STATE: i32 = 0x60;
    pub const EXIT_DEOPT: i32 = 0x64;
    pub const INTERPRET_HELPER: i32 = 0x70;
    pub const EXIT_REASON: i32 = 0x78;
    pub const LINK_SLOT: i32 = 0x9c;
    pub const LINK_TARGET: i32 = 0xa0;
    pub const LINK_KEY: i32 = 0xa8;
    pub const CPSR_CONTROL: i32 = 0xb8;
    pub const TLB: i32 = 0xc0;
    pub const REFILL_HELPER: i32 = 0xc8;
    pub const SYSTEM_FLAGS: i32 = 0xfc;
}

/// `ARMv7CPU.tlbEntries`, the arm64 compiler has the same constant
pub const TLB_ENTRIES: u32 = 8192;

/// a byte buffer owned by the caller
pub struct Asm {
    buf: *mut u8,
    cap: u32,
    pub len: u32,
    pub failed: bool,
}

impl Asm {
    pub fn new(buf: *mut u8, cap: u32) -> Asm { Asm { buf, cap, len: 0, failed: buf.is_null() } }

    pub fn byte(&mut self, b: u8) {
        if self.len < self.cap {
            // SAFETY: the caller gave the buffer `cap` bytes
            unsafe { *self.buf.add(self.len as usize) = b; }
        } else { self.failed = true; }
        self.len += 1;
    }
    fn bytes(&mut self, bytes: &[u8]) { for &b in bytes { self.byte(b); } }
    fn u32(&mut self, value: u32) { for shift in [0, 8, 16, 24] { self.byte((value >> shift) as u8); } }
    pub fn put_u32(&mut self, at: u32, value: u32) {
        if at.checked_add(4).map_or(true, |end| end > self.cap) { self.failed = true; return; }
        for index in 0..4u32 {
            // SAFETY: checked against the capacity above
            unsafe { *self.buf.add((at + index) as usize) = (value >> (index * 8)) as u8; }
        }
    }
    fn rex(&mut self, w: bool, r: u8, x: u8, b: u8) {
        let value = 0x40 | (w as u8) << 3 | (r >> 3 & 1) << 2 | (x >> 3 & 1) << 1 | (b >> 3 & 1);
        if value != 0x40 { self.byte(value); }
    }
    /// the modrm (and sib, displacement) of `reg` with the memory operand [base + disp]
    fn mem(&mut self, reg: u8, base: u8, disp: i32) {
        let (r, b) = ((reg & 7) << 3, base & 7);
        if disp == 0 && b != 5 {
            self.byte(r | b);
            if b == 4 { self.byte(0x24); }
        } else if (-128..=127).contains(&disp) {
            self.byte(0x40 | r | b);
            if b == 4 { self.byte(0x24); }
            self.byte(disp as u8);
        } else {
            self.byte(0x80 | r | b);
            if b == 4 { self.byte(0x24); }
            self.u32(disp as u32);
        }
    }
    /// [base + index << scale + disp], index never rsp
    fn mem_index(&mut self, reg: u8, base: u8, index: u8, scale: u8, disp: i32) {
        let (r, b) = ((reg & 7) << 3, base & 7);
        let sib = scale << 6 | (index & 7) << 3 | b;
        if disp == 0 && b != 5 { self.byte(0x04 | r); self.byte(sib); }
        else if (-128..=127).contains(&disp) { self.byte(0x44 | r); self.byte(sib); self.byte(disp as u8); }
        else { self.byte(0x84 | r); self.byte(sib); self.u32(disp as u32); }
    }
    fn op_mem(&mut self, w: bool, op: &[u8], reg: u8, base: u8, disp: i32) {
        self.rex(w, reg, 0, base); self.bytes(op); self.mem(reg, base, disp);
    }
    fn op_rr(&mut self, w: bool, op: &[u8], reg: u8, rm: u8) {
        self.rex(w, reg, 0, rm); self.bytes(op); self.byte(0xc0 | (reg & 7) << 3 | (rm & 7));
    }

    pub fn load32(&mut self, dst: u8, base: u8, disp: i32) { self.op_mem(false, &[0x8b], dst, base, disp); }
    pub fn store32(&mut self, src: u8, base: u8, disp: i32) { self.op_mem(false, &[0x89], src, base, disp); }
    pub fn load64(&mut self, dst: u8, base: u8, disp: i32) { self.op_mem(true, &[0x8b], dst, base, disp); }
    pub fn store64(&mut self, src: u8, base: u8, disp: i32) { self.op_mem(true, &[0x89], src, base, disp); }
    fn load_index32(&mut self, dst: u8, base: u8, index: u8, scale: u8) {
        self.rex(false, dst, index, base); self.byte(0x8b); self.mem_index(dst, base, index, scale, 0);
    }
    fn load_index64(&mut self, dst: u8, base: u8, index: u8, scale: u8) {
        self.rex(true, dst, index, base); self.byte(0x8b); self.mem_index(dst, base, index, scale, 0);
    }
    pub fn mov32(&mut self, dst: u8, src: u8) { self.op_rr(false, &[0x89], src, dst); }
    pub fn mov64(&mut self, dst: u8, src: u8) { self.op_rr(true, &[0x89], src, dst); }
    pub fn movi(&mut self, dst: u8, value: u32) {
        if value == 0 { self.alu(0x31, dst, dst, false); return; }
        self.rex(false, 0, 0, dst); self.byte(0xb8 + (dst & 7)); self.u32(value);
    }
    pub fn store_imm32(&mut self, base: u8, disp: i32, value: u32) { self.op_mem(false, &[0xc7], 0, base, disp); self.u32(value); }
    /// op r/m, reg: 0x01 add, 0x09 or, 0x11 adc, 0x19 sbb, 0x21 and, 0x29 sub, 0x31 xor, 0x39 cmp
    pub fn alu(&mut self, op: u8, dst: u8, src: u8, w: bool) { self.op_rr(w, &[op], src, dst); }
    /// op reg, [base + disp]: 0x03 add, 0x0b or, 0x23 and, 0x2b sub, 0x33 xor, 0x3b cmp
    fn alu_mem(&mut self, op: u8, reg: u8, base: u8, disp: i32, w: bool) { self.op_mem(w, &[op], reg, base, disp); }
    /// group 1 with an immediate: 0 add, 1 or, 2 adc, 3 sbb, 4 and, 5 sub, 6 xor, 7 cmp
    pub fn alui(&mut self, ext: u8, dst: u8, value: u32, w: bool) {
        if (value as i32) >= -128 && (value as i32) <= 127 { self.op_rr(w, &[0x83], ext, dst); self.byte(value as u8); }
        else { self.op_rr(w, &[0x81], ext, dst); self.u32(value); }
    }
    /// group 2: 0 rol, 1 ror, 4 shl, 5 shr, 7 sar
    pub fn shift(&mut self, ext: u8, reg: u8, amount: u8, w: bool) {
        if amount == 0 { return; }
        if amount == 1 { self.op_rr(w, &[0xd1], ext, reg); } else { self.op_rr(w, &[0xc1], ext, reg); self.byte(amount); }
    }
    fn shift_cl(&mut self, ext: u8, reg: u8, w: bool) { self.op_rr(w, &[0xd3], ext, reg); }
    pub fn testi(&mut self, reg: u8, value: u32) { self.op_rr(false, &[0xf7], 0, reg); self.u32(value); }
    pub fn test(&mut self, a: u8, b: u8, w: bool) { self.op_rr(w, &[0x85], b, a); }
    /// setcc into the low byte of rax, rcx, rdx or r8 to r15
    fn setcc(&mut self, cc: u8, reg: u8) { self.rex(false, 0, 0, reg); self.bytes(&[0x0f, 0x90 + cc]); self.byte(0xc0 | (reg & 7)); }
    fn movzx8(&mut self, dst: u8, src: u8) { self.op_rr(false, &[0x0f, 0xb6], dst, src); }
    fn movzx16(&mut self, dst: u8, src: u8) { self.op_rr(false, &[0x0f, 0xb7], dst, src); }
    fn movsx8(&mut self, dst: u8, src: u8) { self.op_rr(false, &[0x0f, 0xbe], dst, src); }
    fn movsx16(&mut self, dst: u8, src: u8) { self.op_rr(false, &[0x0f, 0xbf], dst, src); }
    fn cmov(&mut self, cc: u8, dst: u8, src: u8) { self.op_rr(false, &[0x0f, 0x40 + cc], dst, src); }
    fn bt(&mut self, reg: u8, bit: u8) { self.op_rr(false, &[0x0f, 0xba], 4, reg); self.byte(bit); }
    fn not(&mut self, reg: u8) { self.op_rr(false, &[0xf7], 2, reg); }
    fn bswap(&mut self, reg: u8) { self.rex(false, 0, 0, reg); self.bytes(&[0x0f, 0xc8 + (reg & 7)]); }
    fn push(&mut self, reg: u8) { self.rex(false, 0, 0, reg); self.byte(0x50 + (reg & 7)); }
    fn pop(&mut self, reg: u8) { self.rex(false, 0, 0, reg); self.byte(0x58 + (reg & 7)); }
    fn ret(&mut self) { self.byte(0xc3); }
    /// jmp, jcc and call with a rel32 to patch: the offset of the rel32
    pub fn jmp(&mut self) -> u32 { self.byte(0xe9); let at = self.len; self.u32(0); at }
    pub fn jcc(&mut self, cc: u8) -> u32 { self.bytes(&[0x0f, 0x80 + cc]); let at = self.len; self.u32(0); at }
    pub fn call(&mut self) -> u32 { self.byte(0xe8); let at = self.len; self.u32(0); at }
    /// points the rel32 at `at` to `target`
    pub fn patch(&mut self, at: u32, target: u32) { self.put_u32(at, target.wrapping_sub(at + 4)); }
    pub fn here(&mut self, at: u32) { let target = self.len; self.patch(at, target); }
    fn call_mem(&mut self, base: u8, disp: i32) { self.op_mem(false, &[0xff], 2, base, disp); }
    /// an sse instruction (66, f2 or f3 prefix, 0f and `op`) between xmm `reg` and xmm or general register `rm`
    fn sse(&mut self, prefix: u8, op: u8, reg: u8, rm: u8) { self.byte(prefix); self.op_rr(false, &[0x0f, op], reg, rm); }
    fn sse_mem(&mut self, prefix: u8, op: u8, reg: u8, base: u8, disp: i32) { self.byte(prefix); self.op_mem(false, &[0x0f, op], reg, base, disp); }
    /// sse shift group with an immediate: 0x71 words, 0x72 dwords, 0x73 qwords (and /3 /7 bytes of the whole)
    fn sse_shift(&mut self, op: u8, ext: u8, reg: u8, amount: u8) { self.byte(0x66); self.op_rr(false, &[0x0f, op], ext, reg); self.byte(amount); }
    fn movi64(&mut self, dst: u8, value: u64) { self.rex(true, 0, 0, dst); self.byte(0xb8 + (dst & 7)); self.u32(value as u32); self.u32((value >> 32) as u32); }
    fn jmp_reg(&mut self, reg: u8) { self.op_rr(false, &[0xff], 4, reg); }
}

/// where the runtime's entry points are in the bytes `brighton_x64_runtime` wrote
#[repr(C)]
#[derive(Default, Clone, Copy, Debug)]
pub struct X64Runtime {
    pub entry: u32,
    pub dispatch: u32,
    pub dispatch_link: u32,
    pub exit: u32,
    pub interpret: u32,
    pub refill_read: u32,
    pub refill_write: u32,
    pub refill_execute: u32,
    pub length: u32,
}

/// a TLB refill for the address in `address` (`kind` 0 read, 1 write, 2 execute), called from anywhere in translated
/// code. Every register comes back as it was. It returns past the call when the entry can be used, and 5 bytes further
/// when it cannot: the caller puts a `jmp rel32` to its retry there
fn refill_thunk(a: &mut Asm, address: u8, kind: u32, args: [u8; 3]) {
    #[allow(non_snake_case)]
    let ARGS = args;
    const SAVED: [u8; 9] = [RAX, RCX, RDX, RSI, RDI, R8, R9, R10, R11];
    for &reg in SAVED.iter() { a.push(reg); }
    a.alui(5, RSP, 32, true);
    a.mov32(ARGS[1], address);
    a.movi(ARGS[2], kind);
    a.load64(ARGS[0], RBP, ctx::TLB);
    a.call_mem(RBP, ctx::REFILL_HELPER);
    a.alui(0, RSP, 32, true);
    a.test(RAX, RAX, false);
    let usable = a.jcc(NE);
    // add qword [rsp + 72], 5
    a.op_mem(true, &[0x83], 0, RSP, 72); a.byte(5);
    a.here(usable);
    for &reg in SAVED.iter().rev() { a.pop(reg); }
    a.ret();
}

/// # Safety
/// `bytes` must hold `capacity` bytes and `out` must be writable
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_runtime(bytes: *mut u8, capacity: u32, tlb_entries: u32, table_entries: u32, out: *mut X64Runtime) -> u32 {
    emit_runtime(bytes, capacity, tlb_entries, table_entries, out, cfg!(windows))
}

/// the runtime for windows' calling convention (`win64`) or the system v one
pub(crate) unsafe fn emit_runtime(bytes: *mut u8, capacity: u32, tlb_entries: u32, table_entries: u32, out: *mut X64Runtime, win64: bool) -> u32 {
    #[allow(non_snake_case)]
    let ARGS = if win64 { WIN64_ARGS } else { SYSV_ARGS };
    if out.is_null() || tlb_entries == 0 || tlb_entries & (tlb_entries - 1) != 0 || table_entries == 0 || table_entries & (table_entries - 1) != 0 {
        return 0;
    }
    let mut a = Asm::new(bytes, capacity);
    let mut r = X64Runtime::default();
    const CALLEE: [u8; 8] = [RBX, RBP, R12, R13, R14, R15, RSI, RDI];

    // entry(context, code): the C convention, from swift
    r.entry = a.len;
    for &reg in CALLEE.iter() { a.push(reg); }
    // 8 pushes and the return address leave the stack 8 off alignment
    a.alui(5, RSP, 8, true);
    a.mov64(RBP, ARGS[0]);
    a.load64(RBX, RBP, ctx::REGISTERS);
    a.load64(R12, RBP, ctx::RETIRED);
    a.load64(R13, RBP, ctx::LIMIT);
    a.load32(R14, RBP, ctx::NZCV);
    a.jmp_reg(ARGS[1]);

    // exit: back to swift with the flags and the retired count in the context
    align(&mut a);
    r.exit = a.len;
    a.store32(R14, RBP, ctx::NZCV);
    a.store64(R12, RBP, ctx::RETIRED);
    a.alui(0, RSP, 8, true);
    for &reg in CALLEE.iter().rev() { a.pop(reg); }
    a.ret();

    // the reasons to leave from the dispatcher: 1 limit, 2 instruction TLB miss, 3 block table miss, 4 link request
    let mut reasons = [0u32; 5];
    for reason in 1..5u32 {
        reasons[reason as usize] = a.len;
        a.store_imm32(RBP, ctx::EXIT_REASON, reason);
        let to_exit = a.jmp(); a.patch(to_exit, r.exit);
    }

    // interpret: eax the ios pc, ecx the next instruction's address, edx how many instructions of the block ran before.
    // Returns when the block can go on, leaves the block otherwise, with the instruction counted
    align(&mut a);
    r.interpret = a.len;
    a.store32(RAX, RBX, 15 * 4);
    a.store32(R14, RBP, ctx::NZCV);
    // lea rax, [r12 + rdx]
    a.rex(true, RAX, RDX, R12); a.byte(0x8d); a.mem_index(RAX, R12, RDX, 0, 0);
    a.store64(RAX, RBP, ctx::RETIRED);
    a.push(RDX);
    a.alui(5, RSP, 32, true);
    a.mov32(ARGS[1], RCX);
    a.mov64(ARGS[0], RBP);
    a.call_mem(RBP, ctx::INTERPRET_HELPER);
    a.alui(0, RSP, 32, true);
    a.pop(RDX);
    a.load32(R14, RBP, ctx::NZCV);
    a.load64(R13, RBP, ctx::LIMIT);
    a.test(RAX, RAX, false);
    let leave = a.jcc(NE);
    a.ret();
    a.here(leave);
    // lea r12, [r12 + rdx + 1]
    a.rex(true, R12, RDX, R12); a.byte(0x8d); a.mem_index(R12, R12, RDX, 0, 1);
    a.alui(0, RSP, 8, true);
    let to_exit = a.jmp(); a.patch(to_exit, r.exit);

    align(&mut a);
    r.refill_read = a.len;
    refill_thunk(&mut a, RCX, 0, ARGS);
    align(&mut a);
    r.refill_write = a.len;
    refill_thunk(&mut a, RCX, 1, ARGS);
    align(&mut a);
    r.refill_execute = a.len;
    refill_thunk(&mut a, RAX, 2, ARGS);

    // dispatch: eax the ios pc, ecx 1 in thumb. The linking one also has its link slot in edx, and leaves with the block
    // it found for swift to link the slot to
    for linking in [false, true] {
        align(&mut a);
        if linking {
            r.dispatch_link = a.len;
            a.store32(RDX, RBP, ctx::LINK_SLOT);
        } else {
            r.dispatch = a.len;
        }
        a.store32(RAX, RBX, 15 * 4);
        a.store32(RCX, RBP, ctx::THUMB);
        a.store_imm32(RBP, ctx::EXIT_IT_STATE, 0);
        a.store_imm32(RBP, ctx::EXIT_DEOPT, 0);
        let retry = a.len;
        a.mov64(RDX, R13);
        a.alu(0x29, RDX, R12, true);
        let limit = a.jcc(LE); a.patch(limit, reasons[1]);
        a.mov32(R8, RAX);
        a.shift(5, R8, 12, false);
        a.alu_mem(0x33, R8, RBP, ctx::ASID_MIX, false);
        a.alui(4, R8, tlb_entries - 1, false);
        a.load64(R9, RBP, ctx::EXECUTE_TAGS);
        a.load_index32(R10, R9, R8, 2);
        a.mov32(R11, RAX);
        a.alui(4, R11, 0xffff_f000, false);
        a.alu_mem(0x0b, R11, RBP, ctx::ASID_TAG, false);
        a.alu(0x39, R10, R11, false);
        let miss = a.jcc(NE);
        a.load64(R9, RBP, ctx::EXECUTE_PAGES);
        a.load_index32(R10, R9, R8, 2);
        a.alui(1, R10, 1, false);
        a.mov32(R11, RAX);
        a.alu(0x09, R11, RCX, false);
        a.mov32(RDX, R11);
        a.shift(5, RDX, 15, false);
        a.alu(0x31, RDX, R11, false);
        a.alui(4, RDX, table_entries - 1, false);
        a.shift(4, RDX, 5, true);
        a.alu_mem(0x03, RDX, RBP, ctx::TABLE, true);
        a.shift(4, R10, 32, true);
        a.alu(0x09, R10, R11, true);
        // cmp [rdx], r10
        a.op_mem(true, &[0x39], R10, RDX, 0);
        let first = a.jcc(E);
        a.alui(0, RDX, 16, true);
        a.op_mem(true, &[0x39], R10, RDX, 0);
        let table = a.jcc(NE); a.patch(table, reasons[3]);
        a.patch(first, a.len);
        a.load64(RAX, RDX, 8);
        if linking {
            a.store64(RAX, RBP, ctx::LINK_TARGET);
            a.store64(R10, RBP, ctx::LINK_KEY);
            let link = a.jmp(); a.patch(link, reasons[4]);
        } else {
            a.jmp_reg(RAX);
        }
        a.here(miss);
        let refill = a.call(); a.patch(refill, r.refill_execute);
        let again = a.jmp(); a.patch(again, retry);
        let tlb = a.jmp(); a.patch(tlb, reasons[2]);
    }
    align(&mut a);
    r.length = a.len;
    *out = r;
    if a.failed { 0 } else { a.len }
}

fn align(a: &mut Asm) { while a.len % 16 != 0 { a.byte(0xcc); } }

#[derive(Clone, Copy)]
struct Stub { retry: u32, miss: u32, device: u32, split: u32, resume: u32, load: bool, pc: u32, next: u32, count: u32, it_state: u32 }

const STUBS: usize = 96;

struct Emitter<'a> {
    a: Asm,
    config: &'a CompileConfig,
    output: &'a mut CompileOutput,
    stubs: [Stub; STUBS],
    stub_count: usize,
    it_state: u32,
}

/// why a block could not be made: give up on it, or make it again ending before instruction `count`
enum Stop { Fail, Before(u32) }

impl Emitter<'_> {
    fn fail(&mut self) { self.a.failed = true; }
    fn relocation(&mut self, kind: u32, index: u32, target: u32) {
        let offset = self.output.relocation_count;
        if offset < self.output.relocation_capacity {
            // SAFETY: the ffi contract gives the relocation buffer its stated capacity
            unsafe { *self.output.relocations.add(offset as usize) = Relocation { kind, index, target }; }
        } else { self.fail(); }
        self.output.relocation_count += 1;
    }
    /// a jmp or call to a runtime entry point
    fn external(&mut self, target: u32, call: bool) {
        let at = if call { self.a.call() } else { self.a.jmp() };
        self.relocation(0, at, target);
    }
    fn read(&mut self, dst: u8, guest: u32, pc: u32) {
        if guest == 15 { self.a.movi(dst, pc); } else { self.a.load32(dst, RBX, guest as i32 * 4); }
    }
    fn write(&mut self, src: u8, guest: u32) { self.a.store32(src, RBX, guest as i32 * 4); }
    /// the C flag as 0 or 1 in `dst`
    fn old_carry(&mut self, dst: u8) {
        self.a.mov32(dst, R14); self.a.shift(5, dst, 29, false); self.a.alui(4, dst, 1, false);
    }
    /// lsl, lsr, asr or ror of `reg` by a constant 1 to 31
    fn shift_by(&mut self, reg: u8, kind: u32, amount: u32) {
        self.a.shift([4, 5, 7, 1][kind as usize & 3], reg, amount as u8, false);
    }
    /// the operand in ecx, with `carry` also the shifter carry (0 or 1) in edx
    fn operand(&mut self, operand: Operand, pc: u32, carry: bool) {
        match operand {
            Operand::Immediate(value, shifted) => {
                self.a.movi(RCX, value);
                if carry {
                    match shifted { Some(bit) => self.a.movi(RDX, bit as u32), None => self.old_carry(RDX) }
                }
            }
            Operand::Register(rm, kind, amount) => {
                self.read(RCX, rm, pc);
                if kind == 0 && amount == 0 {
                    if carry { self.old_carry(RDX); }
                } else if kind == 3 && amount == 0 {
                    // rrx: the carry into bit 31, bit 0 out
                    self.old_carry(RAX); self.a.shift(4, RAX, 31, false);
                    self.a.mov32(RDX, RCX); self.a.alui(4, RDX, 1, false);
                    self.a.shift(5, RCX, 1, false); self.a.alu(0x09, RCX, RAX, false);
                } else if amount == 0 {
                    // lsr and asr #32
                    self.a.mov32(RDX, RCX); self.a.shift(5, RDX, 31, false);
                    if kind == 1 { self.a.movi(RCX, 0); } else { self.a.shift(7, RCX, 31, false); }
                } else {
                    let bit = if kind == 0 { 32 - amount } else { amount - 1 };
                    self.a.mov32(RDX, RCX); self.a.shift(5, RDX, bit as u8, false); self.a.alui(4, RDX, 1, false);
                    self.shift_by(RCX, kind, amount);
                }
            }
        }
    }
    /// NZCV from the host flags of an add (`borrow` false) or a subtract (true, the arm carry is the inverse of x86's)
    fn arithmetic_flags(&mut self, borrow: bool) {
        let a = &mut self.a;
        if borrow { a.byte(0xf5); } // cmc
        a.byte(0x9f); // lahf: ah = sf zf 0 af 0 pf 1 cf
        a.setcc(O, RAX);
        a.movzx16(RAX, RAX);
        a.mov32(R14, RAX); a.alui(4, R14, 0xc000, false); a.shift(4, R14, 16, false);
        a.mov32(R9, RAX); a.alui(4, R9, 0x100, false); a.shift(4, R9, 21, false); a.alu(0x09, R14, R9, false);
        a.alui(4, RAX, 1, false); a.shift(4, RAX, 28, false); a.alu(0x09, R14, RAX, false);
    }
    /// n and z of `result`, then c from edx (with `carry`) or kept, v kept
    fn result_flags(&mut self, result: u8, carry: bool) {
        let a = &mut self.a;
        a.alui(4, R14, if carry { 0x1000_0000 } else { 0x3000_0000 }, false);
        a.mov32(RAX, result); a.alui(4, RAX, 0x8000_0000, false); a.alu(0x09, R14, RAX, false);
        a.test(result, result, false); a.setcc(E, RAX); a.movzx8(RAX, RAX); a.shift(4, RAX, 30, false); a.alu(0x09, R14, RAX, false);
        if carry { a.shift(4, RDX, 29, false); a.alu(0x09, R14, RDX, false); }
    }
    /// the jcc that skips an instruction whose condition fails, to patch past it
    fn skip_unless(&mut self, condition: u32) -> u32 {
        let a = &mut self.a;
        let bit = |n: u32| 1u32 << n;
        match condition {
            0 | 1 => { a.testi(R14, bit(30)); a.jcc(if condition == 0 { E } else { NE }) }
            2 | 3 => { a.testi(R14, bit(29)); a.jcc(if condition == 2 { E } else { NE }) }
            4 | 5 => { a.test(R14, R14, false); a.jcc(if condition == 4 { NS } else { S }) }
            6 | 7 => { a.testi(R14, bit(28)); a.jcc(if condition == 6 { E } else { NE }) }
            8 | 9 => {
                a.mov32(RAX, R14); a.alui(4, RAX, 0x6000_0000, false); a.alui(7, RAX, 0x2000_0000, false);
                a.jcc(if condition == 8 { NE } else { E })
            }
            10 | 11 => {
                a.mov32(RAX, R14); a.shift(4, RAX, 3, false); a.alu(0x31, RAX, R14, false);
                a.jcc(if condition == 10 { S } else { NS })
            }
            _ => {
                a.mov32(RAX, R14); a.shift(4, RAX, 3, false); a.alu(0x31, RAX, R14, false); a.alui(4, RAX, 0x8000_0000, false);
                a.mov32(RCX, R14); a.alui(4, RCX, bit(30), false); a.alu(0x09, RAX, RCX, false);
                a.jcc(if condition == 12 { NE } else { E })
            }
        }
    }
    /// leaves for the ios address in eax, bit 0 clear, in the state in ecx (1 thumb)
    fn jump_dynamic(&mut self, executed: u32) {
        self.a.alui(0, R12, executed, true);
        self.external(self.config.dispatch, false);
    }
    fn interpret(&mut self, pc: u32, next: u32, executed: u32) {
        self.a.movi(RAX, pc); self.a.movi(RCX, next); self.a.movi(RDX, executed);
        self.external(self.config.interpret, true);
    }
    /// leaves for the interpreter before the instruction at `pc` inside an it block, with its itstate
    fn deopt(&mut self, pc: u32, count: u32, it_state: u32) {
        self.a.alui(0, R12, count, true);
        self.a.store_imm32(RBX, 60, pc);
        self.a.store_imm32(RBP, ctx::THUMB, self.config.thumb);
        self.a.store_imm32(RBP, ctx::EXIT_IT_STATE, it_state);
        self.a.store_imm32(RBP, ctx::EXIT_DEOPT, 1);
        self.external(self.config.exit, false);
    }
    fn exit(&mut self, pc: u32, count: u32, force: bool) {
        self.a.alui(0, R12, count, true);
        if force {
            self.a.store_imm32(RBX, 60, pc);
            self.a.store_imm32(RBP, ctx::THUMB, self.config.thumb);
            self.a.store_imm32(RBP, ctx::EXIT_IT_STATE, 0);
            self.a.store_imm32(RBP, ctx::EXIT_DEOPT, 0);
            self.external(self.config.exit, false);
            return;
        }
        if pc & 0xffff_f000 != self.config.virtual_address & 0xffff_f000 {
            self.a.movi(RAX, pc); self.a.movi(RCX, self.config.thumb); self.external(self.config.dispatch, false); return;
        }
        let successor = self.output.successor_count;
        if successor < self.output.successor_capacity {
            // SAFETY: the ffi contract gives the successor buffer its stated capacity
            unsafe { *self.output.successors.add(successor as usize) = pc; }
        } else { self.fail(); }
        self.output.successor_count += 1;
        // at the limit (or past it) the dispatcher leaves
        self.a.mov64(RAX, R13);
        self.a.alu(0x29, RAX, R12, true);
        let limited = self.a.jcc(LE);
        let slot = self.a.len;
        let jump = self.a.jmp();
        let link = self.output.link_count;
        if link < self.output.link_capacity {
            unsafe { *self.output.links.add(link as usize) = slot; }
        } else { self.fail(); }
        self.output.link_count += 1;
        self.a.here(jump);
        self.a.here(limited);
        self.a.movi(RAX, pc); self.a.movi(RCX, self.config.thumb);
        // mov edx, imm32: the slot's offset in the region
        self.a.byte(0xba);
        let index = self.a.len;
        self.a.u32(0);
        self.relocation(1, index, slot);
        self.external(self.config.dispatch_link, false);
    }
    /// finds the `width` bytes at the address in ecx through the tlb, afterwards rdx points at them. Keeps ecx, edi and
    /// r8 to r15; the branches out of the fast path go to the stub, nothing of the ios may change before them
    fn locate(&mut self, load: bool, width: u32) -> [u32; 4] {
        let a = &mut self.a;
        let retry = a.len;
        a.mov32(RAX, RCX); a.shift(5, RAX, 12, false);
        a.alu_mem(0x33, RAX, RBP, ctx::ASID_MIX, false);
        a.alui(4, RAX, TLB_ENTRIES - 1, false);
        a.load64(RDX, RBP, if load { ctx::READ_TAGS } else { ctx::WRITE_TAGS });
        a.load_index32(RDX, RDX, RAX, 2);
        a.mov32(RSI, RCX); a.alui(4, RSI, 0xffff_f000, false);
        a.alu_mem(0x0b, RSI, RBP, ctx::ASID_TAG, false);
        a.alu(0x39, RDX, RSI, false);
        let miss = a.jcc(NE);
        a.load64(RDX, RBP, if load { ctx::READ_HOSTS } else { ctx::WRITE_HOSTS });
        a.load_index64(RDX, RDX, RAX, 3);
        a.test(RDX, RDX, true);
        let device = a.jcc(E);
        a.mov32(RSI, RCX); a.alui(4, RSI, 0xfff, false);
        let split = if width == 1 { u32::MAX } else {
            // lea eax, [rsi + width - 1]
            a.op_mem(false, &[0x8d], RAX, RSI, width as i32 - 1);
            a.testi(RAX, 0x1000);
            a.jcc(NE)
        };
        a.alu(0x01, RDX, RSI, true);
        [retry, miss, device, split]
    }
    fn slow(&mut self, load: bool, access: [u32; 4], pc: u32, next: u32, count: u32) {
        let [retry, miss, device, split] = access;
        let resume = self.a.len;
        match self.stubs.get_mut(self.stub_count) {
            Some(slot) => { *slot = Stub { retry, miss, device, split, resume, load, pc, next, count, it_state: self.it_state }; self.stub_count += 1; }
            None => self.fail(),
        }
    }
    fn emit_stubs(&mut self) {
        let stubs = self.stubs;
        for stub in stubs.iter().take(self.stub_count) {
            self.a.here(stub.miss);
            let refill = if stub.load { 0 } else { 1 };
            if !self.config.refills.is_null() && refill < self.config.refill_count {
                let target = unsafe { *self.config.refills.add(refill as usize) };
                self.external(target, true);
                let again = self.a.jmp(); self.a.patch(again, stub.retry);
            }
            self.a.here(stub.device);
            if stub.split != u32::MAX { self.a.here(stub.split); }
            if stub.it_state != 0 { self.deopt(stub.pc, stub.count, stub.it_state); continue; }
            self.interpret(stub.pc, stub.next, stub.count);
            let back = self.a.jmp(); self.a.patch(back, stub.resume);
        }
    }

    /// eax: the current mode; ecx: its spsr, 0 when its bank was never set
    fn saved_status(&mut self) {
        let a = &mut self.a;
        a.load32(RAX, RBP, ctx::CPSR_CONTROL); a.alui(4, RAX, 31, false);
        // mov ecx, [rbx + rax * 4 + SAVED]
        a.rex(false, RCX, RAX, RBX); a.byte(0x8b); a.mem_index(RCX, RBX, RAX, 2, crate::interpreter::SAVED as i32);
        a.load32(RDX, RBX, crate::interpreter::SAVED_PRESENT as i32);
        // bt edx, eax; sbb edx, edx: all ones when the bank is set
        a.op_rr(false, &[0x0f, 0xa3], RAX, RDX);
        a.alu(0x19, RDX, RDX, false);
        a.alu(0x21, RCX, RDX, false);
    }
    /// eax: the mode bits xor 16, zero in user mode
    fn mode_is_user(&mut self) -> u32 {
        let a = &mut self.a;
        a.load32(RAX, RBP, ctx::CPSR_CONTROL); a.mov32(RCX, RAX); a.alui(4, RCX, 31, false); a.alui(7, RCX, 16, false);
        a.jcc(E)
    }
    fn set_limit_zero(&mut self) {
        self.a.alu(0x31, R13, R13, false);
        self.a.store64(R13, RBP, ctx::LIMIT);
    }

    /// d register `d` (and d + 1 with `quad`) into xmm `x`, or back
    fn vload(&mut self, x: u8, d: u32, quad: bool) {
        if quad { self.a.sse_mem(0xf3, 0x6f, x, RBX, 64 + d as i32 * 8); } else { self.a.sse_mem(0xf3, 0x7e, x, RBX, 64 + d as i32 * 8); }
    }
    fn vstore(&mut self, x: u8, d: u32, quad: bool) {
        if quad { self.a.sse_mem(0xf3, 0x7f, x, RBX, 64 + d as i32 * 8); } else { self.a.sse_mem(0x66, 0xd6, x, RBX, 64 + d as i32 * 8); }
    }
    /// a 64-bit constant in both halves of xmm 3
    fn vconstant(&mut self, value: u64) {
        self.a.movi64(RAX, value);
        self.a.byte(0x66); self.a.op_rr(true, &[0x0f, 0x6e], 3, RAX); // movq xmm3, rax
        self.a.sse(0x66, 0x6c, 3, 3); // punpcklqdq xmm3, xmm3
    }
    /// the vector unit must be on, or the instruction is undefined: then the interpreter takes it. Returns the jcc to patch
    fn vector_ready(&mut self) -> u32 {
        self.a.op_mem(false, &[0xf7], 0, RBX, 324); self.a.u32(0x4000_0000);
        self.a.jcc(E)
    }
    fn vector_unready(&mut self, unready: u32, pc: u32, next: u32, count: u32) {
        let done = self.a.jmp();
        self.a.here(unready);
        self.interpret(pc, next, count);
        self.a.here(done);
    }
    /// the lanes of xmm `x` shifted by `shift`, left (`left`) or right, logical or arithmetic: false when sse2 has no
    /// such shift (signed bytes and signed 64-bit lanes)
    fn vshift(&mut self, x: u8, size: u32, shift: u32, left: bool, arithmetic: bool) -> bool {
        let amount = shift.min(255) as u8;
        match (size, left, arithmetic) {
            (8, _, true) | (64, false, true) => return false,
            (8, _, false) => {
                if shift >= 8 { self.a.sse(0x66, 0xef, x, x); return true; }
                self.a.sse_shift(0x71, if left { 6 } else { 2 }, x, amount);
                let lane = if left { (0xffu64 << shift) & 0xff } else { 0xff >> shift };
                self.vconstant(lane * 0x0101_0101_0101_0101);
                self.a.sse(0x66, 0xdb, x, 3);
            }
            _ => {
                let op = match size { 16 => 0x71, 32 => 0x72, _ => 0x73 };
                let ext = if left { 6 } else if arithmetic { 4 } else { 2 };
                // sse saturates the shift amount at the lane size, as the instruction wants
                self.a.sse_shift(op, ext, x, if arithmetic { amount.min(size as u8 - 1) } else { amount.min(size as u8) });
            }
        }
        true
    }
    /// x86 padd or psub for lanes of `size` bytes
    fn vadd_op(size: u32, subtract: bool) -> u8 {
        match (size, subtract) { (1, false) => 0xfc, (2, false) => 0xfd, (4, false) => 0xfe, (_, false) => 0xd4,
            (1, true) => 0xf8, (2, true) => 0xf9, (4, true) => 0xfa, _ => 0xfb }
    }
    /// lanes of `size` bits replicated into 64: a mask of the `bits` low bits of each
    fn lane_mask(size: u32, bits: u32) -> u64 {
        let lane = if bits >= 64 { u64::MAX } else { (1u64 << bits) - 1 };
        let mut value = 0;
        let mut at = 0;
        while at < 64 { value |= lane << at; at += size; }
        value
    }

    /// an alu op on rn and the operand in ecx (with the shifter carry in edx for a logical op with flags), into rd.
    /// true when it wrote pc and left the block
    fn alu_tail(&mut self, op: u32, flags: bool, rd: u32, rn: u32, operand_pc: u32, count: u32) -> bool {
        let arithmetic = matches!(op, 2..=7 | 10 | 11);
        let test = (8..=11).contains(&op);
        if op != 13 && op != 15 { self.read(RSI, rn, operand_pc); }
        let a = &mut self.a;
        match op {
            4 | 11 => a.alu(0x01, RSI, RCX, false),
            2 | 10 => a.alu(0x29, RSI, RCX, false),
            3 => { a.alu(0x29, RCX, RSI, false); a.mov32(RSI, RCX); }
            5 => { a.bt(R14, 29); a.alu(0x11, RSI, RCX, false); }
            6 => { a.bt(R14, 29); a.byte(0xf5); a.alu(0x19, RSI, RCX, false); }
            7 => { a.bt(R14, 29); a.byte(0xf5); a.alu(0x19, RCX, RSI, false); a.mov32(RSI, RCX); }
            0 | 8 => a.alu(0x21, RSI, RCX, false),
            1 | 9 => a.alu(0x31, RSI, RCX, false),
            12 => a.alu(0x09, RSI, RCX, false),
            13 => a.mov32(RSI, RCX),
            14 => { a.not(RCX); a.alu(0x21, RSI, RCX, false); }
            ORN => { a.not(RCX); a.alu(0x09, RSI, RCX, false); }
            _ => { a.mov32(RSI, RCX); a.not(RSI); }
        }
        if flags {
            if arithmetic { self.arithmetic_flags(matches!(op, 2 | 3 | 6 | 7 | 10)); } else { self.result_flags(RSI, true); }
        }
        if rd == 15 && !test {
            // a thumb add or mov into pc stays in thumb, an arm one interworks like bx
            self.a.mov32(RAX, RSI); self.a.alui(4, RAX, 0xffff_fffe, false);
            if self.config.thumb != 0 { self.a.movi(RCX, 1); } else { self.a.mov32(RCX, RSI); self.a.alui(4, RCX, 1, false); }
            self.jump_dynamic(count + 1); return true;
        }
        if !test { self.write(RSI, rd); }
        false
    }

    /// rm shifted by the low byte of rs (lsl, lsr, asr or ror) into eax, the shifter carry in edx: the old carry for an
    /// amount of 0. Uses rcx, r8 and r9
    fn shift_register(&mut self, rm: u32, rs: u32, kind: u32) {
        let a = &mut self.a;
        a.load32(RAX, RBX, rm as i32 * 4);
        a.load32(RCX, RBX, rs as i32 * 4); a.alui(4, RCX, 255, false);
        a.mov32(R9, RCX);
        if kind == 3 {
            a.alui(4, RCX, 31, false);
            a.shift_cl(1, RAX, false);
            a.mov32(RDX, RAX); a.shift(5, RDX, 31, false);
        } else {
            // amounts past 33, or 32 for asr, shift as far as those
            a.movi(RDX, if kind == 2 { 32 } else { 33 });
            a.alu(0x39, RCX, RDX, false); a.cmov(AE, RCX, RDX);
            match kind {
                0 => { a.shift_cl(4, RAX, true); a.mov64(RDX, RAX); a.shift(5, RDX, 32, true); a.alui(4, RDX, 1, false); }
                1 => { a.mov64(RDX, RAX); a.shift_cl(5, RAX, true); a.shift(4, RDX, 1, true); a.shift_cl(5, RDX, true); a.alui(4, RDX, 1, false); }
                _ => {
                    a.op_rr(true, &[0x63], RAX, RAX); // movsxd rax, eax
                    a.mov64(RDX, RAX); a.shift_cl(7, RAX, true); a.shift(4, RDX, 1, true); a.shift_cl(7, RDX, true); a.alui(4, RDX, 1, false);
                }
            }
        }
        self.old_carry(R8);
        self.a.test(R9, R9, false); self.a.cmov(E, RDX, R8);
    }

    /// emits one instruction, true when the block ends with it. `conditional` is under a skip the caller patches
    fn instruction(&mut self, instruction: Instruction, pc: u32, size: u32, count: u32, conditional: bool) -> bool {
        let next = pc.wrapping_add(size);
        let operand_pc = pc.wrapping_add(if self.config.thumb == 0 { 8 } else { 4 });
        match instruction {
            Instruction::Alu { op, flags, rd, rn, operand } => {
                let arithmetic = matches!(op, 2..=7 | 10 | 11);
                self.operand(operand, operand_pc, flags && !arithmetic);
                return self.alu_tail(op, flags, rd, rn, operand_pc, count);
            }
            Instruction::AluShifted { op, flags, rd, rn, rm, kind, rs } => {
                self.shift_register(rm, rs, kind);
                self.a.mov32(RCX, RAX);
                return self.alu_tail(op, flags, rd, rn, operand_pc, count);
            }
            Instruction::Wide { rd, value, top } => {
                if top {
                    // mov word [rbx + rd * 4 + 2], imm16
                    self.a.byte(0x66); self.a.op_mem(false, &[0xc7], 0, RBX, rd as i32 * 4 + 2);
                    self.a.byte(value as u8); self.a.byte((value >> 8) as u8);
                } else { self.a.store_imm32(RBX, rd as i32 * 4, value); }
            }
            Instruction::Branch { target, link, arm } => {
                if link { self.a.store_imm32(RBX, 56, next | self.config.thumb); }
                if arm { self.a.movi(RAX, target); self.a.movi(RCX, 0); self.jump_dynamic(count + 1); }
                else { self.exit(target, count + 1, false); }
                // keep translating the fallthrough of a conditional branch
                return !conditional;
            }
            Instruction::Exchange { rm, link } => {
                if self.config.thumb != 0 && rm == 15 { self.interpret(pc, next, count); self.exit(next, count + 1, false); return true; }
                self.read(RDX, rm, operand_pc);
                if link { self.a.store_imm32(RBX, 56, next | self.config.thumb); }
                self.a.mov32(RAX, RDX); self.a.alui(4, RAX, 0xffff_fffe, false);
                self.a.mov32(RCX, RDX); self.a.alui(4, RCX, 1, false);
                self.jump_dynamic(count + 1); return true;
            }
            Instruction::Mrs { rd } => {
                self.a.mov32(RAX, R14); self.a.alu_mem(0x0b, RAX, RBP, ctx::CPSR_CONTROL, false); self.write(RAX, rd);
            }
            Instruction::Unmask { bits } => {
                let user = self.mode_is_user();
                let a = &mut self.a;
                a.alui(4, RAX, !bits, false); a.store32(RAX, RBP, ctx::CPSR_CONTROL);
                // an asserted irq or fiq it unmasks: the system flags have irq in bit 1 and fiq in bit 2, the control i
                // in bit 7 and f in bit 6
                a.load32(RCX, RBP, ctx::SYSTEM_FLAGS);
                a.not(RAX);
                a.mov32(RDX, RAX); a.shift(5, RDX, 7, false); a.alui(4, RDX, 1, false);
                a.mov32(RSI, RCX); a.shift(5, RSI, 1, false); a.alu(0x21, RSI, RDX, false);
                a.shift(5, RAX, 6, false); a.alui(4, RAX, 1, false);
                a.shift(5, RCX, 2, false); a.alu(0x21, RCX, RAX, false);
                a.alu(0x09, RCX, RSI, false);
                let calm = a.jcc(E);
                // a limit of 0 leaves at this exit: the interrupt is taken before the next instruction
                self.set_limit_zero();
                self.exit(next, count + 1, false);
                self.a.here(calm);
                self.a.here(user);
            }
            Instruction::MrsSaved { rd } => { self.saved_status(); self.write(RCX, rd); }
            Instruction::MsrSaved { mask, operand } => {
                match operand {
                    Operand::Immediate(value, _) => self.a.movi(R8, value),
                    Operand::Register(rm, _, _) => self.read(R8, rm, operand_pc),
                }
                self.saved_status();
                let a = &mut self.a;
                a.alui(4, RCX, !mask, false); a.alui(4, R8, mask, false); a.alu(0x09, RCX, R8, false);
                a.rex(false, RCX, RAX, RBX); a.byte(0x89); a.mem_index(RCX, RBX, RAX, 2, crate::interpreter::SAVED as i32);
                // the bank is set now: bts [presence], eax
                a.load32(RDX, RBX, crate::interpreter::SAVED_PRESENT as i32);
                a.op_rr(false, &[0x0f, 0xab], RAX, RDX);
                a.store32(RDX, RBX, crate::interpreter::SAVED_PRESENT as i32);
            }
            Instruction::Mask { bits } => {
                let user = self.mode_is_user();
                self.a.alui(1, RAX, bits, false); self.a.store32(RAX, RBP, ctx::CPSR_CONTROL);
                self.a.here(user);
            }
            Instruction::Msr { mask, operand } => {
                if mask == 0 { return false; }
                self.operand(operand, operand_pc, false);
                let a = &mut self.a;
                a.load32(RAX, RBP, ctx::CPSR_CONTROL); a.alu(0x09, RAX, R14, false);
                a.mov32(RDX, RCX); a.alui(4, RDX, mask, false);
                a.mov32(RSI, RAX); a.alui(4, RSI, !mask, false); a.alu(0x09, RDX, RSI, false);
                a.mov32(RSI, RDX); a.alu(0x31, RSI, RAX, false); a.testi(RSI, mask & 0x0600_fc3f);
                let slow = a.jcc(NE);
                if mask & 0x1c0 != 0 {
                    a.mov32(RSI, RDX); a.not(RSI); a.alu(0x21, RSI, RAX, false); a.testi(RSI, 0x1c0);
                    let unchanged = a.jcc(E);
                    self.set_limit_zero();
                    self.a.here(unchanged);
                }
                let a = &mut self.a;
                a.mov32(R14, RDX); a.alui(4, R14, 0xf000_0000, false);
                a.alui(4, RDX, 0x0fff_ffdf, false); a.store32(RDX, RBP, ctx::CPSR_CONTROL);
                let done = a.jmp(); a.here(slow);
                self.interpret(pc, next, count); self.a.here(done);
            }
            Instruction::Coprocessor { load, cp, opc1, crn, crm, opc2, rt } if cp == 10 && (opc1 == 0 && crm == 0 && opc2 & 3 == 0 && rt != 15 || opc1 == 7 && crn == 1 && load) => {
                let unready = self.vector_ready();
                if opc1 == 7 {
                    self.a.load32(RAX, RBX, 320);
                    if rt == 15 { self.a.mov32(R14, RAX); self.a.alui(4, R14, 0xf000_0000, false); } else { self.write(RAX, rt); }
                } else {
                    let single = 64 + ((crn << 1 | opc2 >> 2) * 4) as i32;
                    if load { self.a.load32(RAX, RBX, single); self.write(RAX, rt); } else { self.read(RAX, rt, 0); self.a.store32(RAX, RBX, single); }
                }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::Coprocessor { load, cp, opc1, crn, crm, opc2, rt } => {
                if rt != 15 && load && cp == 10 && opc1 == 7 && crn == 8 {
                    let user = self.mode_is_user();
                    self.a.load32(RAX, RBX, 324); self.write(RAX, rt);
                    let done = self.a.jmp(); self.a.here(user);
                    self.interpret(pc, next, count); self.a.here(done);
                } else if rt != 15 && cp == 15 && opc1 == 0 && crm == 0 && crn == 13 && load && (2..=4).contains(&opc2) {
                    self.a.load32(RAX, RBP, 0x88 + (opc2 as i32 - 2) * 4); self.write(RAX, rt);
                } else if rt != 15 && !load && cp == 15 && opc1 == 0 && crm == 0 &&
                    (crn == 2 && (opc2 == 0 || opc2 == 2) || crn == 13 && (1..=4).contains(&opc2)) {
                    self.read(RAX, rt, operand_pc);
                    let offset = if crn == 2 { if opc2 == 0 { 0xd0 } else { 0xd8 } }
                        else if opc2 == 1 { 0xdc } else { 0x88 + (opc2 as i32 - 2) * 4 };
                    self.a.store32(RAX, RBP, offset); self.a.store_imm32(RBP, 0xe8, 1);
                    if crn == 2 {
                        let a = &mut self.a;
                        a.load32(RAX, RBP, 0xd0); a.alu_mem(0x3b, RAX, RBP, 0xd4, false);
                        let kernel = a.jcc(E);
                        a.store32(RAX, RBP, 0xe0); a.load32(RAX, RBP, 0xd8); a.store32(RAX, RBP, 0xe4);
                        a.here(kernel);
                    }
                    if crn == 2 || opc2 == 1 { self.exit(next, count + 1, true); return true; }
                } else {
                    self.interpret(pc, next, count);
                }
            }
            Instruction::Memory { load, width, signed, rn, rt, rt2, offset, add, pre, writeback } => {
                // the address in ecx, with writeback the new base in edi
                match (offset, pre && !writeback) {
                    (Operand::Immediate(value, _), true) => {
                        let value = if add { value } else { value.wrapping_neg() };
                        if rn == 15 { self.a.movi(RCX, (operand_pc & !3).wrapping_add(value)); }
                        else { self.a.load32(RCX, RBX, rn as i32 * 4); if value != 0 { self.a.alui(0, RCX, value, false); } }
                    }
                    (Operand::Register(rm, kind, amount), true) if kind != 3 => {
                        if rn == 15 { self.a.movi(RDX, operand_pc & !3); } else { self.a.load32(RDX, RBX, rn as i32 * 4); }
                        self.read(RSI, rm, operand_pc);
                        if amount != 0 { self.shift_by(RSI, kind, amount); }
                        self.a.mov32(RCX, RDX); self.a.alu(if add { 0x01 } else { 0x29 }, RCX, RSI, false);
                    }
                    _ => {
                        if rn == 15 { self.a.movi(RDX, operand_pc & !3); } else { self.a.load32(RDX, RBX, rn as i32 * 4); }
                        match offset {
                            Operand::Immediate(value, _) => self.a.movi(RSI, value),
                            Operand::Register(rm, kind, amount) => { self.read(RSI, rm, operand_pc); if amount != 0 { self.shift_by(RSI, kind, amount); } }
                        }
                        self.a.mov32(RDI, RDX); self.a.alu(if add { 0x01 } else { 0x29 }, RDI, RSI, false);
                        self.a.mov32(RCX, if pre { RDI } else { RDX });
                    }
                }
                if !load { self.read(R10, rt, operand_pc); if width == 8 { self.read(R11, rt2, operand_pc); } }
                let access = self.locate(load, width);
                let a = &mut self.a;
                if load {
                    match (width, signed) {
                        (1, false) => a.op_mem(false, &[0x0f, 0xb6], RAX, RDX, 0),
                        (1, true) => a.op_mem(false, &[0x0f, 0xbe], RAX, RDX, 0),
                        (2, false) => a.op_mem(false, &[0x0f, 0xb7], RAX, RDX, 0),
                        (2, true) => a.op_mem(false, &[0x0f, 0xbf], RAX, RDX, 0),
                        _ => a.load32(RAX, RDX, 0),
                    }
                    if width == 8 { a.load32(R11, RDX, 4); }
                } else {
                    match width {
                        1 => a.op_mem(false, &[0x88], R10, RDX, 0),
                        2 => { a.byte(0x66); a.op_mem(false, &[0x89], R10, RDX, 0); }
                        _ => a.store32(R10, RDX, 0),
                    }
                    if width == 8 { a.store32(R11, RDX, 4); }
                }
                if load && rt != 15 { self.write(RAX, rt); if width == 8 { self.write(R11, rt2); } }
                if writeback { self.write(RDI, rn); }
                if load && rt == 15 {
                    self.a.mov32(RCX, RAX); self.a.alui(4, RCX, 1, false); self.a.alui(4, RAX, 0xffff_fffe, false);
                    self.jump_dynamic(count + 1);
                    self.slow(load, access, pc, next, count);
                    // the interpreter loaded pc with the next address itself
                    self.exit(next, count + 1, false); return true;
                }
                self.slow(load, access, pc, next, count);
            }
            Instruction::Multiple { load, rn, list, increment, before, writeback } => {
                let size = list.count_ones() * 4;
                self.a.load32(RDI, RBX, rn as i32 * 4);
                self.a.mov32(RCX, RDI);
                let start = match (increment, before) { (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() };
                if start != 0 { self.a.alui(0, RCX, start, false); }
                let access = self.locate(load, size);
                let mut slot = 0;
                for register in 0..16 {
                    if list & (1 << register) == 0 { continue; }
                    if load {
                        // pc goes to r8d and is taken last
                        if register == 15 { self.a.load32(R8, RDX, slot * 4); }
                        else { self.a.load32(RAX, RDX, slot * 4); self.write(RAX, register); }
                    } else {
                        self.read(RAX, register, operand_pc); self.a.store32(RAX, RDX, slot * 4);
                    }
                    slot += 1;
                }
                if writeback { self.a.alui(0, RDI, if increment { size } else { size.wrapping_neg() }, false); self.write(RDI, rn); }
                let jumps = load && list & 0x8000 != 0;
                if jumps {
                    self.a.mov32(RCX, R8); self.a.alui(4, RCX, 1, false);
                    self.a.mov32(RAX, R8); self.a.alui(4, RAX, 0xffff_fffe, false);
                    self.jump_dynamic(count + 1);
                }
                self.slow(load, access, pc, next, count);
                if jumps { self.exit(next, count + 1, false); return true; }
            }
            Instruction::CompareBranch { rn, target, nonzero } => {
                // cmp dword [rbx + rn * 4], 0
                self.a.op_mem(false, &[0x83], 7, RBX, rn as i32 * 4); self.a.byte(0);
                let skip = self.a.jcc(if nonzero { E } else { NE });
                self.exit(target, count + 1, false);
                self.a.here(skip);
            }
            Instruction::Shift { kind, flags, rd, rn, rs } => {
                self.shift_register(rn, rs, kind);
                self.a.mov32(RSI, RAX);
                if flags { self.result_flags(RSI, true); }
                self.write(RSI, rd);
            }
            Instruction::Multiply { rd, rn, rm, flags } => {
                self.a.load32(RSI, RBX, rn as i32 * 4);
                self.a.op_mem(false, &[0x0f, 0xaf], RSI, RBX, rm as i32 * 4);
                if flags { self.result_flags(RSI, false); }
                self.write(RSI, rd);
            }
            Instruction::Extend { rd, rm, signed, half, rotate } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rm as i32 * 4);
                if rotate != 0 { a.shift(1, RAX, (rotate * 8) as u8, false); }
                match (signed, half) { (true, true) => a.movsx16(RAX, RAX), (true, false) => a.movsx8(RAX, RAX),
                    (false, true) => a.movzx16(RAX, RAX), _ => a.movzx8(RAX, RAX) }
                self.write(RAX, rd);
            }
            Instruction::Reverse { rd, rm, kind } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rm as i32 * 4);
                match kind {
                    0 => a.bswap(RAX),
                    1 => { a.bswap(RAX); a.shift(1, RAX, 16, false); }
                    2 => { a.bswap(RAX); a.shift(1, RAX, 16, false); a.movsx16(RAX, RAX); }
                    3 => {
                        a.bswap(RAX);
                        for (shift, mask) in [(4u8, 0x0f0f_0f0fu32), (2, 0x3333_3333), (1, 0x5555_5555)] {
                            a.mov32(RCX, RAX); a.shift(5, RCX, shift, false); a.alui(4, RCX, mask, false);
                            a.alui(4, RAX, mask, false); a.shift(4, RAX, shift, false); a.alu(0x09, RAX, RCX, false);
                        }
                    }
                    _ => {
                        // clz: 31 - bsr, 32 for zero
                        a.movi(RCX, 63); a.op_rr(false, &[0x0f, 0xbd], RAX, RAX); a.cmov(E, RAX, RCX); a.alui(6, RAX, 31, false);
                    }
                }
                self.write(RAX, rd);
            }
            Instruction::BitField { rd, rn, lsb, width, signed } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rn as i32 * 4);
                if signed { a.shift(4, RAX, (32 - lsb - width) as u8, false); a.shift(7, RAX, (32 - width) as u8, false); }
                else { a.shift(5, RAX, lsb as u8, false); if width < 32 { a.alui(4, RAX, (1u32 << width) - 1, false); } }
                self.write(RAX, rd);
            }
            Instruction::ChangeMode { .. } | Instruction::UserMultiple { .. } | Instruction::StoreReturnState { .. } => self.interpret(pc, next, count),
            Instruction::SupervisorCall => {
                // the interpreter takes the exception and leaves the block
                self.interpret(pc, next, count);
                self.exit(next, count + 1, true);
                return true;
            }
            Instruction::ReturnAlu { .. } | Instruction::ReturnMultiple { .. } => {
                // an explicit exit covers returns the interpreter declines
                self.interpret(pc, next, count);
                self.exit(next, count + 1, false);
                return true;
            }
            Instruction::Nop => {}
            Instruction::MultiplyAccumulate { rd, rn, rm, ra, subtract, flags } => {
                let a = &mut self.a;
                a.load32(RSI, RBX, rn as i32 * 4);
                a.op_mem(false, &[0x0f, 0xaf], RSI, RBX, rm as i32 * 4);
                if subtract { a.load32(RAX, RBX, ra as i32 * 4); a.alu(0x29, RAX, RSI, false); a.mov32(RSI, RAX); }
                else { a.alu_mem(0x03, RSI, RBX, ra as i32 * 4, false); }
                if flags { self.result_flags(RSI, false); }
                self.write(RSI, rd);
            }
            Instruction::MultiplyLong { lo, hi, rn, rm, signed, accumulate, flags } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rn as i32 * 4);
                a.load32(RCX, RBX, rm as i32 * 4);
                a.op_rr(false, &[0xf7], if signed { 5 } else { 4 }, RCX); // imul or mul ecx: edx:eax
                if accumulate {
                    a.alu_mem(0x03, RAX, RBX, lo as i32 * 4, false);
                    a.op_mem(false, &[0x13], RDX, RBX, hi as i32 * 4); // adc edx, [hi]
                }
                self.write(RAX, lo); self.write(RDX, hi);
                if flags {
                    let a = &mut self.a;
                    a.alui(4, R14, 0x3000_0000, false);
                    a.mov32(RSI, RAX); a.alu(0x09, RSI, RDX, false);
                    a.setcc(E, RCX); a.movzx8(RCX, RCX); a.shift(4, RCX, 30, false); a.alu(0x09, R14, RCX, false);
                    a.mov32(RSI, RDX); a.alui(4, RSI, 0x8000_0000, false); a.alu(0x09, R14, RSI, false);
                }
            }
            Instruction::Exclusive { load, size, rn, rt, rt2, rd, offset } => {
                self.a.load32(RCX, RBX, rn as i32 * 4);
                if offset != 0 { self.a.alui(0, RCX, offset, false); }
                if load {
                    let access = self.locate(true, size);
                    let a = &mut self.a;
                    match size {
                        1 => a.op_mem(false, &[0x0f, 0xb6], RAX, RDX, 0),
                        2 => a.op_mem(false, &[0x0f, 0xb7], RAX, RDX, 0),
                        _ => a.load32(RAX, RDX, 0),
                    }
                    if size == 8 { a.load32(R11, RDX, 4); }
                    self.write(RAX, rt);
                    if size == 8 { self.write(R11, rt2); }
                    self.a.store_imm32(RBP, 0x80, 1);
                    self.a.store32(RCX, RBP, 0x84);
                    self.slow(true, access, pc, next, count);
                } else {
                    // a monitor not open on this address fails the store, writing nothing
                    let a = &mut self.a;
                    a.op_mem(false, &[0x83], 7, RBP, 0x80); a.byte(0);
                    let closed = a.jcc(E);
                    a.alu_mem(0x3b, RCX, RBP, 0x84, false);
                    let elsewhere = a.jcc(NE);
                    self.read(R10, rt, 0);
                    if size == 8 { self.read(R11, rt2, 0); }
                    let access = self.locate(false, size);
                    let a = &mut self.a;
                    match size {
                        1 => a.op_mem(false, &[0x88], R10, RDX, 0),
                        2 => { a.byte(0x66); a.op_mem(false, &[0x89], R10, RDX, 0); }
                        _ => a.store32(R10, RDX, 0),
                    }
                    if size == 8 { a.store32(R11, RDX, 4); }
                    a.store_imm32(RBP, 0x80, 0);
                    a.store_imm32(RBX, rd as i32 * 4, 0);
                    self.slow(false, access, pc, next, count);
                    let a = &mut self.a;
                    let done = a.jmp();
                    a.here(closed); a.here(elsewhere);
                    a.store_imm32(RBP, 0x80, 0);
                    a.store_imm32(RBX, rd as i32 * 4, 1);
                    a.here(done);
                }
            }
            Instruction::ClearExclusive => self.a.store_imm32(RBP, 0x80, 0),
            Instruction::TableBranch { rn, rm, half } => {
                if rn == 15 { self.a.movi(RCX, operand_pc); } else { self.a.load32(RCX, RBX, rn as i32 * 4); }
                self.a.load32(RAX, RBX, rm as i32 * 4);
                if half { self.a.shift(4, RAX, 1, false); }
                self.a.alu(0x01, RCX, RAX, false);
                let access = self.locate(true, if half { 2 } else { 1 });
                let a = &mut self.a;
                a.op_mem(false, if half { &[0x0f, 0xb7] } else { &[0x0f, 0xb6] }, RAX, RDX, 0);
                a.shift(4, RAX, 1, false); a.alui(0, RAX, operand_pc, false);
                a.movi(RCX, 1);
                self.jump_dynamic(count + 1);
                self.slow(true, access, pc, next, count);
                // the interpreter took the branch itself
                self.exit(next, count + 1, false);
                return true;
            }
            Instruction::BitInsert { rd, rn, lsb, width } => {
                let mask = if width == 32 { u32::MAX } else { ((1u32 << width) - 1) << lsb };
                let a = &mut self.a;
                a.load32(RAX, RBX, rd as i32 * 4);
                a.alui(4, RAX, !mask, false);
                if rn != 15 {
                    a.load32(RCX, RBX, rn as i32 * 4); a.shift(4, RCX, lsb as u8, false); a.alui(4, RCX, mask, false);
                    a.alu(0x09, RAX, RCX, false);
                }
                self.write(RAX, rd);
            }
            Instruction::ExtendAdd { rd, rn, rm, signed, half, rotate } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rm as i32 * 4);
                if rotate != 0 { a.shift(1, RAX, (rotate * 8) as u8, false); }
                match (signed, half) { (true, true) => a.movsx16(RAX, RAX), (true, false) => a.movsx8(RAX, RAX),
                    (false, true) => a.movzx16(RAX, RAX), _ => a.movzx8(RAX, RAX) }
                a.alu_mem(0x03, RAX, RBX, rn as i32 * 4, false);
                self.write(RAX, rd);
            }
            Instruction::VectorLogical { op, d, n, m, quad } => {
                let unready = self.vector_ready();
                if op >= 5 { self.vload(0, d, quad); }
                self.vload(1, n, quad); self.vload(2, m, quad);
                let a = &mut self.a;
                let out = match op {
                    0 => { a.sse(0x66, 0xdb, 1, 2); 1 }
                    1 => { a.sse(0x66, 0xdf, 2, 1); 2 }
                    2 => { a.sse(0x66, 0xeb, 1, 2); 1 }
                    3 => { a.sse(0x66, 0x76, 3, 3); a.sse(0x66, 0xef, 2, 3); a.sse(0x66, 0xeb, 1, 2); 1 }
                    4 => { a.sse(0x66, 0xef, 1, 2); 1 }
                    5 => { a.sse(0x66, 0xdb, 1, 0); a.sse(0x66, 0xdf, 0, 2); a.sse(0x66, 0xeb, 0, 1); 0 }
                    6 => { a.sse(0x66, 0xdb, 1, 2); a.sse(0x66, 0xdf, 2, 0); a.sse(0x66, 0xeb, 1, 2); 1 }
                    _ => { a.sse(0x66, 0xdb, 0, 2); a.sse(0x66, 0xdf, 2, 1); a.sse(0x66, 0xeb, 0, 2); 0 }
                };
                self.vstore(out, d, quad);
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorAdd { subtract, size, d, n, m, quad } => {
                let unready = self.vector_ready();
                self.vload(1, n, quad); self.vload(2, m, quad);
                self.a.sse(0x66, Self::vadd_op(size, subtract), 1, 2);
                self.vstore(1, d, quad);
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorShift { op, unsigned, size, shift, d, m, quad } => {
                let arithmetic = !unsigned && op <= 1;
                if arithmetic && (size == 8 || size == 64) {
                    self.interpret(pc, next, count);
                    return false;
                }
                let unready = self.vector_ready();
                self.vload(2, m, quad);
                match op {
                    0 | 5 => { self.vshift(2, size, shift, op == 5, arithmetic); self.vstore(2, d, quad); }
                    1 => {
                        self.vshift(2, size, shift, false, arithmetic);
                        self.vload(0, d, quad);
                        self.a.sse(0x66, Self::vadd_op(size / 8, false), 0, 2);
                        self.vstore(0, d, quad);
                    }
                    _ => {
                        // vsri keeps the top `shift` bits of each lane of d, vsli the bottom ones
                        let insert_left = op == 6;
                        self.vshift(2, size, shift, insert_left, false);
                        let kept = if insert_left { Self::lane_mask(size, shift) } else { !Self::lane_mask(size, size.saturating_sub(shift)) & Self::lane_mask(size, size) };
                        self.vload(0, d, quad);
                        self.vconstant(kept);
                        self.a.sse(0x66, 0xdb, 0, 3);
                        self.a.sse(0x66, 0xeb, 0, 2);
                        self.vstore(0, d, quad);
                    }
                }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorExtract { bytes, d, n, m, quad } => {
                let unready = self.vector_ready();
                if quad {
                    self.vload(1, n, true); self.vload(2, m, true);
                    if bytes != 0 { self.a.sse_shift(0x73, 3, 1, bytes as u8); self.a.sse_shift(0x73, 7, 2, (16 - bytes) as u8); self.a.sse(0x66, 0xeb, 1, 2); }
                    self.vstore(1, d, true);
                } else {
                    let a = &mut self.a;
                    a.load64(RAX, RBX, 64 + n as i32 * 8);
                    if bytes != 0 {
                        a.load64(RCX, RBX, 64 + m as i32 * 8);
                        a.shift(5, RAX, (8 * bytes) as u8, true); a.shift(4, RCX, (64 - 8 * bytes) as u8, true); a.alu(0x09, RAX, RCX, true);
                    }
                    a.store64(RAX, RBX, 64 + d as i32 * 8);
                }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorReverse { region, size, d, m, quad } => {
                let unready = self.vector_ready();
                for half in 0..if quad { 2 } else { 1 } {
                    let a = &mut self.a;
                    a.load64(RAX, RBX, 64 + (m + half) as i32 * 8);
                    // swap neighbouring groups of `bits` inside each group of twice that
                    let swap = |a: &mut Asm, bits: u32| {
                        if bits == 32 { a.shift(0, RAX, 32, true); return; }
                        let mask = Self::lane_mask(bits * 2, bits);
                        a.movi64(R8, mask);
                        a.mov64(RCX, RAX); a.shift(5, RCX, bits as u8, true); a.alu(0x21, RCX, R8, true);
                        a.alu(0x21, RAX, R8, true); a.shift(4, RAX, bits as u8, true); a.alu(0x09, RAX, RCX, true);
                    };
                    let mut bits = size;
                    while bits < region { swap(a, bits); bits *= 2; }
                    a.store64(RAX, RBX, 64 + (d + half) as i32 * 8);
                }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorImmediate { value, d, quad } => {
                let unready = self.vector_ready();
                self.a.movi64(RAX, value);
                self.a.store64(RAX, RBX, 64 + d as i32 * 8);
                if quad { self.a.store64(RAX, RBX, 64 + (d + 1) as i32 * 8); }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorDuplicate { size, d, rt, quad } => {
                let unready = self.vector_ready();
                let a = &mut self.a;
                a.load32(RAX, RBX, rt as i32 * 4);
                if size < 32 {
                    a.alui(4, RAX, (1u32 << size) - 1, false);
                    // imul eax, eax, replicate
                    a.op_rr(false, &[0x69], RAX, RAX); a.u32(if size == 8 { 0x0101_0101 } else { 0x0001_0001 });
                }
                a.mov32(RCX, RAX); a.shift(4, RCX, 32, true); a.alu(0x09, RAX, RCX, true);
                a.store64(RAX, RBX, 64 + d as i32 * 8);
                if quad { a.store64(RAX, RBX, 64 + (d + 1) as i32 * 8); }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorMoveTwo { to_core, rt, rt2, offset } => {
                let unready = self.vector_ready();
                let a = &mut self.a;
                if to_core {
                    a.load64(RAX, RBX, 64 + offset as i32);
                    a.store32(RAX, RBX, rt as i32 * 4);
                    a.shift(5, RAX, 32, true);
                    a.store32(RAX, RBX, rt2 as i32 * 4);
                } else {
                    a.load32(RAX, RBX, rt as i32 * 4);
                    a.load32(RCX, RBX, rt2 as i32 * 4);
                    a.shift(4, RCX, 32, true); a.alu(0x09, RAX, RCX, true);
                    a.store64(RAX, RBX, 64 + offset as i32);
                }
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorElements { load, d, count: registers, rn, rm } => {
                let unready = self.vector_ready();
                self.a.load32(RCX, RBX, rn as i32 * 4);
                let access = self.locate(load, registers * 8);
                let a = &mut self.a;
                for index in 0..registers as i32 {
                    if load { a.load64(RAX, RDX, index * 8); a.store64(RAX, RBX, 64 + (d as i32 + index) * 8); }
                    else { a.load64(RAX, RBX, 64 + (d as i32 + index) * 8); a.store64(RAX, RDX, index * 8); }
                }
                if rm == 13 { a.mov32(RAX, RCX); a.alui(0, RAX, registers * 8, false); a.store32(RAX, RBX, rn as i32 * 4); }
                else if rm != 15 { a.mov32(RAX, RCX); a.alu_mem(0x03, RAX, RBX, rm as i32 * 4, false); a.store32(RAX, RBX, rn as i32 * 4); }
                self.slow(load, access, pc, next, count);
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::VectorTransfer { load, size, first, count: registers, rn, offset, writeback, decrement } => {
                let unready = self.vector_ready();
                if rn == 15 { self.a.movi(RDI, operand_pc & !3); } else { self.a.load32(RDI, RBX, rn as i32 * 4); }
                self.a.mov32(RCX, RDI);
                if offset != 0 { self.a.alui(0, RCX, offset, false); }
                let access = self.locate(load, size * registers);
                let a = &mut self.a;
                for index in 0..registers as i32 {
                    let register = 64 + (first as i32 + index) * size as i32;
                    let memory = index * size as i32;
                    if size == 8 {
                        if load { a.load64(RAX, RDX, memory); a.store64(RAX, RBX, register); } else { a.load64(RAX, RBX, register); a.store64(RAX, RDX, memory); }
                    } else if load { a.load32(RAX, RDX, memory); a.store32(RAX, RBX, register); } else { a.load32(RAX, RBX, register); a.store32(RAX, RDX, memory); }
                }
                if writeback {
                    let total = size * registers;
                    a.alui(0, RDI, if decrement { total.wrapping_neg() } else { total }, false);
                    a.store32(RDI, RBX, rn as i32 * 4);
                }
                self.slow(load, access, pc, next, count);
                self.vector_unready(unready, pc, next, count);
            }
            Instruction::MultiplyHigh { rd, rn, rm, ra, subtract, round } => {
                let a = &mut self.a;
                a.op_mem(true, &[0x63], RAX, RBX, rn as i32 * 4);          // movsxd rax, rn
                a.op_mem(true, &[0x63], RCX, RBX, rm as i32 * 4);          // movsxd rcx, rm
                a.op_rr(true, &[0x0f, 0xaf], RAX, RCX);                   // imul rax, rcx
                if ra != 15 {
                    a.load32(RDX, RBX, ra as i32 * 4);
                    a.shift(4, RDX, 32, true);
                    if subtract { a.alu(0x29, RDX, RAX, true); a.mov64(RAX, RDX); } else { a.alu(0x01, RAX, RDX, true); }
                }
                if round { a.movi(RCX, 0x8000_0000); a.alu(0x01, RAX, RCX, true); }
                a.shift(7, RAX, 32, true);
                self.write(RAX, rd);
            }
            Instruction::Pack { rd, rn, rm, shift, top } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rn as i32 * 4);
                a.load32(RCX, RBX, rm as i32 * 4);
                if top {
                    a.shift(7, RCX, if shift == 0 { 31 } else { shift as u8 }, false);
                    a.movzx16(RCX, RCX);
                    a.alui(4, RAX, 0xffff_0000, false);
                } else {
                    a.shift(4, RCX, shift as u8, false);
                    a.alui(4, RCX, 0xffff_0000, false);
                    a.movzx16(RAX, RAX);
                }
                a.alu(0x09, RAX, RCX, false);
                self.write(RAX, rd);
            }
            // never reaches the emitter: compile leaves it to the interpreter
            Instruction::NeonExtra { .. } | Instruction::VfpExtra { .. } => { self.fail(); return false; }
            Instruction::Extend16 { rd, rn, rm, signed, rotate } => {
                let a = &mut self.a;
                a.load32(RAX, RBX, rm as i32 * 4);
                if rotate != 0 { a.shift(1, RAX, (rotate * 8) as u8, false); }
                a.mov32(RCX, RAX); a.shift(5, RCX, 16, false);
                if signed { a.movsx8(RAX, RAX); a.movsx8(RCX, RCX); } else { a.movzx8(RAX, RAX); a.movzx8(RCX, RCX); }
                if rn != 15 {
                    a.load32(RDX, RBX, rn as i32 * 4);
                    a.alu(0x01, RAX, RDX, false);
                    a.shift(5, RDX, 16, false); a.alu(0x01, RCX, RDX, false);
                }
                a.movzx16(RAX, RAX); a.shift(4, RCX, 16, false); a.alu(0x09, RAX, RCX, false);
                self.write(RAX, rd);
            }
            Instruction::SaturatingBytes { rd, rn, rm, subtract } => {
                let a = &mut self.a;
                a.sse_mem(0x66, 0x6e, 1, RBX, rn as i32 * 4);
                a.sse_mem(0x66, 0x6e, 2, RBX, rm as i32 * 4);
                a.sse(0x66, if subtract { 0xd8 } else { 0xdc }, 1, 2);
                a.sse_mem(0x66, 0x7e, 1, RBX, rd as i32 * 4);
            }
            Instruction::BranchToThumb { target } => {
                self.a.store_imm32(RBX, 56, next);
                self.a.movi(RAX, target); self.a.movi(RCX, 1);
                self.jump_dynamic(count + 1);
                return true;
            }
        }
        false
    }
}

/// a 32-bit thumb instruction the decoder does not take that may write pc: a load multiple with pc, or a load to pc
unsafe fn thumb32_changes_pc(config: &CompileConfig, offset: u32) -> bool {
    let first = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u16));
    let second = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize + 2) as *const u16));
    first & 0xfe50 == 0xe810 && second & 0x8000 != 0 || first & 0xff00 == 0xf800 && first & 0x10 != 0 && second >> 12 == 15
}

fn changes_pc(instruction: Instruction) -> bool {
    match instruction {
        Instruction::Branch { .. } | Instruction::Exchange { .. } | Instruction::CompareBranch { .. } | Instruction::Unmask { .. } |
        Instruction::ReturnAlu { .. } | Instruction::ReturnMultiple { .. } | Instruction::TableBranch { .. } |
        Instruction::BranchToThumb { .. } | Instruction::SupervisorCall => true,
        Instruction::Multiple { load, list, .. } => load && list & 0x8000 != 0,
        Instruction::Memory { load, rt, .. } => load && rt == 15,
        Instruction::Alu { op, rd, .. } | Instruction::AluShifted { op, rd, .. } => rd == 15 && !(8..=11).contains(&op),
        _ => false,
    }
}

fn advance_it(state: u32) -> u32 {
    if state & 7 == 0 { 0 } else { (state & 0xe0) | ((state << 1) & 0x1f) }
}

/// room an instruction may need at most: past it the block ends early instead of failing
const BYTES_PER_INSTRUCTION: u32 = 1024;

/// with `snippet` (its index and the address after the code it replaces), the block first calls the snippet helper: when
/// it did the work the block leaves for that address, otherwise it runs the ios code as usual
unsafe fn compile_with(config: &CompileConfig, output: &mut CompileOutput, limit: u32, snippet: Option<(u32, u32)>) -> Result<(), Stop> {
    output.word_count = 0; output.relocation_count = 0; output.link_count = 0; output.successor_count = 0; output.instructions = 0;
    let capacity = output.word_capacity.saturating_mul(4);
    let mut e = Emitter { a: Asm::new(output.words as *mut u8, capacity), config, output,
        stubs: [Stub { retry: 0, miss: 0, device: 0, split: u32::MAX, resume: 0, load: false, pc: 0, next: 0, count: 0, it_state: 0 }; STUBS],
        stub_count: 0, it_state: 0 };
    let base = config.virtual_address & 0xffff_f000;
    let mut pc = config.virtual_address;
    let mut count = 0;
    if let Some((index, exit)) = snippet {
        #[allow(non_snake_case)]
        let ARGS = if cfg!(windows) { WIN64_ARGS } else { SYSV_ARGS };
        e.a.store_imm32(RBX, 60, pc);
        e.a.store32(R14, RBP, ctx::NZCV);
        e.a.store64(R12, RBP, ctx::RETIRED);
        // translated code runs with the stack 16-byte aligned, which the call needs: only the 32 bytes of shadow space
        e.a.alui(5, RSP, 32, true);
        e.a.mov64(ARGS[0], RBP);
        e.a.movi(ARGS[1], index);
        e.a.call_mem(RBP, ctx::SNIPPET_HELPER);
        e.a.alui(0, RSP, 32, true);
        e.a.load32(R14, RBP, ctx::NZCV);
        e.a.load64(R13, RBP, ctx::LIMIT);
        e.a.test(RAX, RAX, false);
        let fallback = e.a.jcc(E);
        e.exit(exit, 1, false);
        e.a.here(fallback);
    }
    let mut it_state = 0u32;
    // where the current it block started, to end the block before it when something in it cannot be made
    let mut it_start = 0u32;
    let give_up = |_count: u32, it_state: u32, it_start: u32| if it_state != 0 && it_start > 0 { Stop::Before(it_start) } else { Stop::Fail };
    while count < limit {
        let at_stop = pc != config.virtual_address && !config.stops.is_null() &&
            core::slice::from_raw_parts(config.stops, config.stop_count as usize).binary_search(&pc).is_ok();
        if pc & 0xffff_f000 != base || at_stop { if it_state != 0 { return Err(give_up(count, it_state, it_start)); } break; }
        // the stubs, relocations and bytes left: end the block here rather than run out (never inside an it block)
        if it_state == 0 && count > 0 && (e.stub_count + 4 > STUBS || e.output.relocation_count + 24 > e.output.relocation_capacity ||
            e.output.link_count + 4 > e.output.link_capacity || e.output.successor_count + 4 > e.output.successor_capacity ||
            e.a.len + BYTES_PER_INSTRUCTION * 2 + (e.stub_count as u32) * 64 > capacity) { break; }
        let offset = pc & 4095;
        let decoded = if config.thumb == 0 {
            let word = u32::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u32));
            decode_arm(word, pc).map(|(i, c)| (i, c)).ok_or(4u32)
        } else {
            let hw = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u16));
            if hw >> 11 >= 0x1d {
                if offset > 4092 {
                    // its second halfword is on the next page: the interpreter runs it in place (it reads each half
                    // through the tlb), then the block leaves for the next page
                    if it_state != 0 { return Err(give_up(count, it_state, it_start)); }
                    e.it_state = 0;
                    e.interpret(pc, pc.wrapping_add(4), count);
                    count += 1;
                    e.output.instructions = count;
                    e.exit(pc.wrapping_add(4), count, false);
                    e.emit_stubs();
                    return finish(e);
                }
                let second = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize + 2) as *const u16));
                decode_thumb32(hw, second, pc).ok_or(4u32)
            } else if hw & 0xff00 == 0xbf00 && hw & 15 != 0 {
                // it: the conditions of up to four instructions. al and the reserved condition set flags inside the block,
                // the interpreter takes those
                if it_state != 0 { return Err(give_up(count, it_state, it_start)); }
                if (hw >> 4) & 15 >= 14 { if count == 0 { return Err(Stop::Fail); } break; }
                it_state = (hw & 0xff) as u32;
                it_start = count;
                count += 1;
                e.output.instructions = count;
                pc = pc.wrapping_add(2);
                continue;
            } else {
                decode_thumb(hw, pc).map(|(i, c)| (if it_state != 0 { inside_it(i) } else { i }, c)).ok_or(2u32)
            }
        };
        // a coprocessor transfer inside an it block runs in the interpreter, like an instruction the decoder leaves
        let decoded = match decoded { Ok((Instruction::Coprocessor { .. }, _)) if it_state != 0 => Err(4), other => other };
        // the rust interpreter runs these in place
        let decoded = match decoded { Ok((Instruction::NeonExtra { .. } | Instruction::VfpExtra { .. }, _)) => Err(4), other => other };
        let (instruction, condition, size) = match decoded {
            Ok((instruction, condition)) => {
                let size = if config.thumb == 0 { 4 } else {
                    let hw = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u16));
                    if hw >> 11 >= 0x1d { 4 } else { 2 }
                };
                (Some(instruction), condition, size)
            }
            Err(size) => {
                // not decoded: the interpreter runs it in place. inside an it block only a 32-bit one, whose meaning is
                // the same there, under the block's condition
                if it_state != 0 {
                    if size != 4 || advance_it(it_state) != 0 && thumb32_changes_pc(config, offset) { return Err(give_up(count, it_state, it_start)); }
                    let skip = e.skip_unless(it_state >> 4);
                    e.it_state = 0;
                    e.interpret(pc, pc.wrapping_add(4), count);
                    e.a.here(skip);
                    it_state = advance_it(it_state);
                    count += 1;
                    e.output.instructions = count;
                    pc = pc.wrapping_add(4);
                    continue;
                }
                (None, 14, size)
            }
        };
        let Some(instruction) = instruction else {
            e.it_state = 0;
            e.interpret(pc, pc.wrapping_add(size), count);
            count += 1;
            e.output.instructions = count;
            pc = pc.wrapping_add(size);
            continue;
        };
        let last = it_state != 0 && advance_it(it_state) == 0;
        let condition = if it_state == 0 { condition } else {
            if condition != 14 || matches!(instruction, Instruction::CompareBranch { .. } | Instruction::Coprocessor { .. } |
                Instruction::Msr { .. } | Instruction::Mask { .. } | Instruction::Unmask { .. } | Instruction::Mrs { .. }) {
                return Err(give_up(count, it_state, it_start));
            }
            it_state >> 4
        };
        if condition == 15 { if it_state != 0 { return Err(give_up(count, it_state, it_start)); } return Err(if count == 0 { Stop::Fail } else { Stop::Before(count) }); }
        if it_state != 0 && !last && changes_pc(instruction) { return Err(give_up(count, it_state, it_start)); }
        e.it_state = it_state;
        let conditional = if condition != 14 { Some(e.skip_unless(condition)) } else { None };
        let ended = e.instruction(instruction, pc, size, count, conditional.is_some());
        count += 1;
        e.output.instructions = count;
        if let Some(skip) = conditional { e.a.here(skip); }
        it_state = advance_it(it_state);
        if ended {
            if conditional.is_some() { e.exit(pc.wrapping_add(size), count, false); }
            e.emit_stubs();
            return finish(e);
        }
        pc = pc.wrapping_add(size);
    }
    if it_state != 0 { return Err(give_up(count, it_state, it_start)); }
    if e.output.instructions == 0 { return Err(Stop::Fail); }
    e.exit(pc, e.output.instructions, false);
    e.emit_stubs();
    finish(e)
}

fn finish(mut e: Emitter) -> Result<(), Stop> {
    while e.a.len % 4 != 0 { e.a.byte(0xcc); }
    e.output.word_count = e.a.len / 4;
    if e.a.failed { Err(Stop::Fail) } else { Ok(()) }
}

/// the arm64 compiler's contract with x86-64 code: `words` holds the bytes (word_count of them in 4-byte units), a
/// relocation of kind 0 is the rel32 at byte `index` of a jmp or call to runtime byte `target`, one of kind 1 the imm32 at
/// byte `index` that takes the region byte offset of the link slot at block byte `target`, and link slots are the byte
/// offsets of 5-byte jmps
///
/// # Safety
/// every buffer must have the stated capacity, the page must remain immutable for this call
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_compile_block(config: *const CompileConfig, output: *mut CompileOutput) -> u32 {
    brighton_x64_compile_snippet_block(config, output, u32::MAX, 0)
}

/// a block that starts with a call of snippet `index` (`u32::MAX` for none), which replaces the ios code up to `exit`
#[no_mangle]
pub unsafe extern "C" fn brighton_x64_compile_snippet_block(config: *const CompileConfig, output: *mut CompileOutput, index: u32, exit: u32) -> u32 {
    if config.is_null() || output.is_null() { return 0; }
    let config = &*config;
    let output = &mut *output;
    if config.page.is_null() || config.page_length != 4096 || config.virtual_address & if config.thumb == 0 { 3 } else { 1 } != 0 ||
        output.words.is_null() || output.relocations.is_null() || output.links.is_null() || output.successors.is_null() { return 0; }
    let mut limit = 96;
    loop {
        match compile_with(config, output, limit, if index == u32::MAX { None } else { Some((index, exit)) }) {
            Ok(()) => return 1,
            Err(Stop::Before(count)) if count > 0 && count < limit => limit = count,
            Err(_) => { output.word_count = 0; return 0; }
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
#[path = "x64_tests.rs"]
mod tests;
