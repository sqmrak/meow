//! decodes guest instructions and emits host code for Swift to place

use crate::cpu::{decode_arm, decode_thumb, decode_thumb32, inside_it, Instruction, Operand, ORN};

#[repr(C)]
pub struct CompileConfig {
    pub page: *const u8,
    pub page_length: u32,
    pub virtual_address: u32,
    pub thumb: u32,
    pub dispatch: u32,
    pub dispatch_link: u32,
    pub exit: u32,
    pub interpret: u32,
    pub stops: *const u32,
    pub stop_count: u32,
    pub refills: *const u32,
    pub refill_count: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Relocation { pub kind: u32, pub index: u32, pub target: u32 }

#[repr(C)]
pub struct CompileOutput {
    pub words: *mut u32,
    pub word_capacity: u32,
    pub relocations: *mut Relocation,
    pub relocation_capacity: u32,
    pub links: *mut u32,
    pub link_capacity: u32,
    pub successors: *mut u32,
    pub successor_capacity: u32,
    pub word_count: u32,
    pub relocation_count: u32,
    pub link_count: u32,
    pub successor_count: u32,
    pub instructions: u32,
}

/// the slow path of one load or store, emitted after the block so that the fast path runs straight through
#[derive(Clone, Copy)]
/// `it_state` is the itstate of an access inside an it block: the interpreter cannot run it in place there, the block leaves
/// for it instead
struct Stub { retry: u32, miss: u32, device: u32, split: u32, resume: u32, load: bool, pc: u32, next: u32, count: u32, it_state: u32 }

const STUBS: usize = 96;

struct Emitter<'a> { config: &'a CompileConfig, output: &'a mut CompileOutput, failed: bool, stubs: [Stub; STUBS], stub_count: usize, it_state: u32 }

/// the immr:imms field of a 32-bit logical immediate, none for a value that is not one rotated run of ones repeated in
/// an element of 2 to 32 bits
fn bitmask(value: u32) -> Option<u32> {
    if value == 0 || value == u32::MAX { return None; }
    let mut size = 32u32;
    while size > 2 {
        let half = size / 2;
        let mask = (1u32 << half) - 1;
        if value & mask != (value >> half) & mask { break; }
        size = half;
    }
    let mask = if size == 32 { u32::MAX } else { (1u32 << size) - 1 };
    // only one zero-to-one transition per repeated element can start the run
    let starts = (value & !value.rotate_left(1)) & mask;
    if !starts.is_power_of_two() { return None; }
    let immr = starts.trailing_zeros().wrapping_neg() & (size - 1);
    let ones = (value & mask).count_ones();
    Some(immr << 6 | ((!(size - 1) << 1) & 0x3f) | (ones - 1))
}

impl Emitter<'_> {
    fn position(&self) -> u32 { self.output.word_count }
    fn word(&mut self, word: u32) {
        let index = self.position();
        if index < self.output.word_capacity {
            // SAFETY: the ffi contract gives the output buffer its stated capacity
            unsafe { *self.output.words.add(index as usize) = word; }
        } else { self.failed = true; }
        self.output.word_count += 1;
    }
    fn patch(&mut self, index: u32, target: u32, conditional: bool) {
        if index >= self.output.word_capacity { self.failed = true; return; }
        let delta = target.wrapping_sub(index);
        unsafe { *self.output.words.add(index as usize) |= if conditional { (delta & 0x7ffff) << 5 } else { delta & 0x03ff_ffff }; }
    }
    /// a tbnz or tbz: 14 bits of distance
    fn patch_test(&mut self, index: u32, target: u32) {
        if index >= self.output.word_capacity || target.wrapping_sub(index) >= 0x2000 { self.failed = true; return; }
        unsafe { *self.output.words.add(index as usize) |= (target - index) << 5; }
    }
    fn branch(&mut self) -> u32 { let index = self.position(); self.word(0x1400_0000); index }
    fn cbz(&mut self, register: u32, nonzero: bool) -> u32 {
        let index = self.position(); self.word(0x3400_0000 | ((nonzero as u32) << 24) | register); index
    }
    fn relocation(&mut self, kind: u32, index: u32, target: u32) {
        let offset = self.output.relocation_count;
        if offset < self.output.relocation_capacity {
            unsafe { *self.output.relocations.add(offset as usize) = Relocation { kind, index, target }; }
        } else { self.failed = true; }
        self.output.relocation_count += 1;
    }
    fn external(&mut self, target: u32, call: bool) {
        self.relocation(0, self.position(), target);
        self.word(if call { 0x9400_0000 } else { 0x1400_0000 });
    }
    fn constant(&mut self, rd: u32, value: u32) {
        self.word(0x5280_0000 | (value & 0xffff) << 5 | rd);
        if value >> 16 != 0 { self.word(0x72a0_0000 | (value >> 16) << 5 | rd); }
    }
    fn load(&mut self, rd: u32, base: u32, offset: u32) { self.word(0xb940_0000 | (offset / 4) << 10 | base << 5 | rd); }
    fn store(&mut self, rd: u32, base: u32, offset: u32) { self.word(0xb900_0000 | (offset / 4) << 10 | base << 5 | rd); }
    fn read(&mut self, rd: u32, guest: u32, pc: u32) {
        if guest == 15 { self.constant(rd, pc); } else { self.load(rd, 19, guest * 4); }
    }
    fn alu_source(&mut self, guest: u32, previous: Option<u32>, scratch: u32, pc: u32) -> u32 {
        if previous == Some(guest) { return 2; }
        self.read(scratch, guest, pc);
        scratch
    }
    fn logical(&mut self, op: u32, rd: u32, rn: u32, rm: u32, invert: bool) {
        self.word(0x0a00_0000 | op << 29 | (invert as u32) << 21 | rm << 16 | rn << 5 | rd);
    }
    fn mask(&mut self, rd: u32, rn: u32, mask: u32) {
        match bitmask(mask) {
            Some(field) => self.word(0x1200_0000 | field << 10 | rn << 5 | rd),
            None => { self.constant(15, mask); self.logical(0, rd, rn, 15, false); }
        }
    }
    fn extract(&mut self, rd: u32, rn: u32, lsb: u32, width: u32) {
        self.word(0x5300_0000 | lsb << 16 | (lsb + width - 1) << 10 | rn << 5 | rd);
    }
    fn shifted(&mut self, rd: u32, rn: u32, kind: u32, amount: u32) {
        self.word(match kind {
            0 => 0x5300_0000 | ((32 - amount) & 31) << 16 | (31 - amount) << 10 | rn << 5 | rd,
            1 => 0x5300_0000 | amount << 16 | 31 << 10 | rn << 5 | rd,
            2 => 0x1300_0000 | amount << 16 | 31 << 10 | rn << 5 | rd,
            _ => 0x1380_0000 | rn << 16 | amount << 10 | rn << 5 | rd,
        });
    }
    /// the operand in w1. with `carry` (flags of a logical op, or rrx) also the shifter carry in w3 and the nzcv in x13
    fn operand(&mut self, operand: Operand, pc: u32, carry: bool) {
        if carry {
            self.word(0xd53b_420d); // mrs x13, nzcv
            self.extract(3, 13, 29, 1);
        }
        match operand {
            Operand::Immediate(value, carry) => {
                self.constant(1, value);
                if let Some(carry) = carry { self.constant(3, carry as u32); }
            }
            Operand::Register(rm, kind, amount) => {
                self.read(1, rm, pc);
                if kind == 0 && amount == 0 { return; }
                if kind == 3 && amount == 0 {
                    self.shifted(4, 3, 0, 31);
                    self.word(0x2a41_0481); // orr w1, w4, w1, lsr #1
                    self.read(3, rm, pc);
                    self.extract(3, 3, 0, 1);
                } else if amount == 0 {
                    self.extract(3, 1, 31, 1);
                    if kind == 1 { self.constant(1, 0); } else { self.shifted(1, 1, 2, 31); }
                } else {
                    self.extract(3, 1, if kind == 0 { 32 - amount } else { amount - 1 }, 1);
                    self.shifted(1, 1, kind, amount);
                }
            }
        }
    }
    /// n and z from w2, c from w3, v from the nzcv in x13
    fn logical_flags(&mut self) {
        self.word(0x3303_006d); // bfi w13, w3, #29, #1
        self.result_flags();
    }
    /// n and z from w2, c and v from the nzcv in x13
    fn result_flags(&mut self) {
        self.word(0x7100_005f);
        self.word(0xd53b_420e);
        self.word(0x3300_75ae); // bfxil w14, w13, #0, #30
        self.word(0xd51b_420e);
    }
    fn add_constant(&mut self, rd: u32, rn: u32, value: u32) {
        if value < 4096 { self.word(0x1100_0000 | value << 10 | rn << 5 | rd); }
        else if value.wrapping_neg() < 4096 { self.word(0x5100_0000 | value.wrapping_neg() << 10 | rn << 5 | rd); }
        else { self.constant(15, value); self.word(0x0b0f_0000 | rn << 5 | rd); }
    }
    /// leaves for the ios address in w0, bit 0 clear, in the state in w1 (1 thumb)
    fn jump_dynamic(&mut self, executed: u32) {
        self.word(0x9100_0000 | executed << 10 | 25 << 5 | 25);
        self.external(self.config.dispatch, false);
    }
    fn interpret(&mut self, pc: u32, next: u32, executed: u32) {
        self.constant(9, pc); self.constant(1, next); self.constant(15, executed);
        self.external(self.config.interpret, true);
    }
    /// the current mode in w0, x9 at the register block plus 4 for each mode below it, and the mode's spsr in w1, 0 when its
    /// bank was never set
    fn saved_status(&mut self) {
        self.load(0, 20, 0xb8); self.mask(0, 0, 31);
        self.word(0x8b20_4a69); // add x9, x19, w0, uxtw #2
        self.load(1, 9, crate::interpreter::SAVED as u32);
        self.load(2, 19, crate::interpreter::SAVED_PRESENT as u32);
        self.word(0x1ac0_2442); // lsrv w2, w2, w0
        self.extract(2, 2, 0, 1); self.word(0x4b02_03e2); // neg w2, w2
        self.logical(0, 1, 1, 2, false);
    }
    /// leaves for the interpreter before the instruction at `pc` inside an it block, with its itstate
    fn deopt(&mut self, pc: u32, count: u32, it_state: u32) {
        self.word(0x9100_0000 | count << 10 | 25 << 5 | 25);
        self.constant(0, pc); self.store(0, 19, 60);
        self.constant(0, self.config.thumb); self.store(0, 20, 0x0c);
        self.constant(0, it_state); self.store(0, 20, 0x60);
        self.constant(0, 1); self.store(0, 20, 0x64);
        self.external(self.config.exit, false);
    }
    fn exit(&mut self, pc: u32, count: u32, force: bool) {
        self.word(0x9100_0000 | count << 10 | 25 << 5 | 25);
        if force {
            self.constant(0, pc); self.store(0, 19, 60);
            self.constant(0, self.config.thumb); self.store(0, 20, 0x0c);
            self.store(31, 20, 0x60); self.store(31, 20, 0x64);
            self.external(self.config.exit, false);
            return;
        }
        if pc & 0xffff_f000 != self.config.virtual_address & 0xffff_f000 {
            self.constant(0, pc); self.constant(1, self.config.thumb); self.external(self.config.dispatch, false); return;
        }
        let successor = self.output.successor_count;
        if successor < self.output.successor_capacity {
            unsafe { *self.output.successors.add(successor as usize) = pc; }
        } else { self.failed = true; }
        self.output.successor_count += 1;
        self.word(0xcb19_0349); // sub x9, x26, x25
        let zero = self.cbz(9, false);
        // x form of cbz
        if zero < self.output.word_capacity { unsafe { *self.output.words.add(zero as usize) |= 0x8000_0000; } }
        let negative = self.position(); self.word(0xb7f8_0009); // tbnz x9, #63
        let slot = self.position(); self.word(0x1400_0001);
        let link = self.output.link_count;
        if link < self.output.link_capacity { unsafe { *self.output.links.add(link as usize) = slot; } } else { self.failed = true; }
        self.output.link_count += 1;
        self.patch(zero, self.position(), true);
        if negative < self.output.word_capacity { unsafe { *self.output.words.add(negative as usize) |= ((self.position() - negative) & 0x3fff) << 5; } }
        self.constant(0, pc); self.constant(1, self.config.thumb);
        self.relocation(1, self.position(), slot);
        self.word(0x5280_0002); self.word(0x72a0_0002);
        self.external(self.config.dispatch_link, false);
    }
    /// finds the `width` bytes at the address in w1 through the tlb, afterwards x10 points at them. the branches out of the
    /// fast path go to `slow`, nothing of the ios may change before them
    fn locate(&mut self, load: bool, width: u32, run: bool) -> [u32; 4] {
        let retry = self.position();
        self.shifted(9, 1, 1, 12); self.logical(2, 9, 9, 27, false); self.mask(9, 9, 8191);
        self.word(0xb869_780a | if load { 21 << 5 } else { 23 << 5 });
        self.mask(11, 1, 0xffff_f000); self.logical(1, 11, 11, 28, false); self.logical(2, 10, 10, 11, false);
        let miss = self.cbz(10, true);
        self.word(0xf869_780a | if load { 22 << 5 } else { 24 << 5 });
        let device = self.cbz(10, false);
        if device < self.output.word_capacity { unsafe { *self.output.words.add(device as usize) |= 0x8000_0000; } }
        self.mask(11, 1, 4095);
        let split = if width == 1 { u32::MAX } else {
            self.word(0x1100_016c | (width - 1) << 10); // add w12, w11, #width - 1
            let index = self.position(); self.word(0x3760_000c); index // tbnz w12, #12
        };
        // a single access reads [x10, x11], a run of words needs the address in x10
        if run { self.word(0x8b2b_414a); } // add x10, x10, w11, uxtw
        [retry, miss, device, split]
    }
    /// after the access: a miss is refilled and tried again, a device, a code page or a page crossing has the interpreter
    /// run the whole instruction. both out of line, see `stubs`, back to here after the interpreter
    fn slow(&mut self, load: bool, access: [u32; 4], pc: u32, next: u32, count: u32) {
        let [retry, miss, device, split] = access;
        // no indexing that can panic: the panic path drags an unwinding object of core into the library
        let resume = self.position();
        match self.stubs.get_mut(self.stub_count) {
            Some(slot) => { *slot = Stub { retry, miss, device, split, resume, load, pc, next, count, it_state: self.it_state }; self.stub_count += 1; }
            None => self.failed = true,
        }
    }
    fn emit_stubs(&mut self) {
        let stubs = self.stubs;
        for stub in stubs.iter().take(self.stub_count) {
            self.patch(stub.miss, self.position(), true);
            let refill = if stub.load { 1 } else { 9 };
            if !self.config.refills.is_null() && refill < self.config.refill_count {
                let target = unsafe { *self.config.refills.add(refill as usize) };
                self.external(target, true);
                let again = self.branch(); self.patch(again, stub.retry, false);
            }
            self.patch(stub.device, self.position(), true);
            if stub.split != u32::MAX { self.patch_test(stub.split, self.position()); }
            if stub.it_state != 0 { self.deopt(stub.pc, stub.count, stub.it_state); continue; }
            self.interpret(stub.pc, stub.next, stub.count);
            let back = self.branch(); self.patch(back, stub.resume, false);
        }
    }
    /// emits one instruction, true when the block ends with it. `conditional` is under a skip the caller patches
    fn instruction(&mut self, instruction: Instruction, pc: u32, size: u32, count: u32, conditional: bool, previous: Option<u32>) -> Option<bool> {
        let next = pc.wrapping_add(size);
        let operand_pc = pc.wrapping_add(if self.config.thumb == 0 { 8 } else { 4 });
        match instruction {
            Instruction::Alu { op, flags, rd, rn, operand } => {
                // an arm write to pc interworks, the swift translators take it
                if rd == 15 && self.config.thumb == 0 && !(8..=11).contains(&op) { return None; }
                let arithmetic = matches!(op, 2..=7 | 10 | 11);
                let immediate = if let Operand::Immediate(value, carry) = operand { Some((value, carry)) } else { None };
                // add and sub of a 12-bit immediate, and the logical ops of an encodable mask, are one instruction. a negated
                // immediate flips add and sub, which changes the carry, so only without flags
                let quick = immediate.and_then(|(value, _)| {
                    if !matches!(op, 2 | 4 | 10 | 11) { None }
                    else if value < 4096 { Some((matches!(op, 2 | 10), value)) }
                    else if !flags && value.wrapping_neg() < 4096 { Some((!matches!(op, 2 | 10), value.wrapping_neg())) }
                    else { None }
                });
                let logical = immediate.and_then(|(value, _)| match op {
                    0 | 8 => bitmask(value).map(|field| 0x1200_0000 | field << 10), 1 | 9 => bitmask(value).map(|field| 0x5200_0000 | field << 10),
                    12 => bitmask(value).map(|field| 0x3200_0000 | field << 10), 14 => bitmask(!value).map(|field| 0x1200_0000 | field << 10),
                    ORN => bitmask(!value).map(|field| 0x3200_0000 | field << 10), _ => None,
                });
                let lhs = if matches!(op, 13 | 15) { 31 } else { self.alu_source(rn, previous, 0, operand_pc) };
                if let Some((subtract, value)) = quick {
                    self.word(0x1100_0002 | (subtract as u32) << 30 | (flags as u32) << 29 | value << 10 | lhs << 5);
                } else if let (Some((value, carry)), true) = (immediate, logical.is_some() || op == 13 || op == 15) {
                    if flags { self.word(0xd53b_420d); }
                    match logical {
                        Some(word) => self.word(word | lhs << 5 | 2),
                        None => self.constant(2, if op == 13 { value } else { !value }),
                    }
                    if flags {
                        if let Some(carry) = carry {
                            self.constant(3, carry as u32);
                            self.logical_flags();
                        } else { self.result_flags(); }
                    }
                } else {
                    let plain = matches!(operand, Operand::Register(_, 0, 0));
                    let rhs = if let Operand::Register(rm, 0, 0) = operand {
                        if flags && !arithmetic { self.word(0xd53b_420d); }
                        self.alu_source(rm, previous, 1, operand_pc)
                    } else {
                        self.operand(operand, operand_pc, flags && !arithmetic || matches!(operand, Operand::Register(_, 3, 0)));
                        1
                    };
                    if arithmetic {
                        let base = match op {
                            2 | 3 | 10 => 0x4b00_0002,
                            4 | 11 => 0x0b00_0002,
                            5 => 0x1a00_0002,
                            _ => 0x5a00_0002,
                        };
                        let (a, b) = if matches!(op, 3 | 7) { (rhs, lhs) } else { (lhs, rhs) };
                        self.word(base | (flags as u32) << 29 | b << 16 | a << 5);
                    } else {
                        let kind = match op { 0 | 8 | 14 => 0, 1 | 9 => 2, _ => 1 };
                        self.logical(kind, 2, lhs, rhs, matches!(op, 14 | 15 | ORN));
                        if flags {
                            if plain { self.result_flags(); } else { self.logical_flags(); }
                        }
                    }
                }
                if rd == 15 && !(8..=11).contains(&op) {
                    // a thumb add or mov into pc stays in thumb
                    self.mask(0, 2, 0xffff_fffe); self.constant(1, 1);
                    self.jump_dynamic(count + 1); return Some(true);
                }
                if !(8..=11).contains(&op) { self.store(2, 19, rd * 4); }
            }
            Instruction::Wide { rd, value, top } => {
                if top { self.load(0, 19, rd * 4); self.word(0x72a0_0000 | value << 5); }
                else { self.constant(0, value); }
                self.store(0, 19, rd * 4);
            }
            Instruction::Branch { target, link, arm } => {
                if link { self.constant(0, next | self.config.thumb); self.store(0, 19, 56); }
                if arm { self.constant(0, target); self.constant(1, 0); self.jump_dynamic(count + 1); }
                else { self.exit(target, count + 1, false); }
                // keep translating the fallthrough of a conditional branch
                return Some(!conditional);
            }
            Instruction::Exchange { rm, link } => {
                if self.config.thumb != 0 && rm == 15 { return None; }
                self.read(2, rm, operand_pc);
                if link { self.constant(3, next | self.config.thumb); self.store(3, 19, 56); }
                self.mask(0, 2, 0xffff_fffe); self.mask(1, 2, 1);
                self.jump_dynamic(count + 1); return Some(true);
            }
            Instruction::Mrs { rd } => {
                self.word(0xd53b_4200); self.load(1, 20, 0xb8); self.logical(1, 0, 0, 1, false); self.store(0, 19, rd * 4);
            }
            Instruction::Unmask { bits } => {
                self.load(0, 20, 0xb8); self.mask(1, 0, 31); self.constant(2, 16); self.logical(2, 1, 1, 2, false);
                let user = self.cbz(1, false);
                self.mask(0, 0, !bits); self.store(0, 20, 0xb8);
                // an asserted irq or fiq it unmasks: w4 holds i enabled in bit 1 and f enabled in bit 0, the system flags
                // at 0xfc irq in bit 1 and fiq in bit 2
                self.load(2, 20, 0xfc); self.logical(1, 4, 31, 0, true); self.extract(4, 4, 6, 2);
                self.logical(0, 3, 2, 4, false); self.mask(3, 3, 2);
                self.shifted(5, 2, 1, 2); self.logical(0, 5, 5, 4, false); self.mask(5, 5, 1); self.logical(1, 3, 3, 5, false);
                let calm = self.cbz(3, false);
                // a limit of 0 leaves at this exit: the interrupt is taken before the next instruction
                self.word(0xaa1f_03fa); // mov x26, xzr
                self.word(0xf900_0e9a); // str x26, [x20, #24]
                self.exit(next, count + 1, false);
                self.patch(calm, self.position(), true);
                self.patch(user, self.position(), true);
            }
            Instruction::MrsSaved { rd } => {
                self.saved_status();
                self.store(1, 19, rd * 4);
            }
            Instruction::MsrSaved { mask, operand } => {
                self.saved_status();
                match operand {
                    Operand::Immediate(value, _) => self.constant(3, value),
                    Operand::Register(rm, _, _) => self.read(3, rm, operand_pc),
                }
                self.mask(1, 1, !mask); self.mask(3, 3, mask); self.logical(1, 1, 1, 3, false);
                self.store(1, 9, crate::interpreter::SAVED as u32);
                // the bank is set now: presence |= 1 << mode
                self.constant(4, 1); self.word(0x1ac0_2084); // lslv w4, w4, w0
                self.load(2, 19, crate::interpreter::SAVED_PRESENT as u32); self.logical(1, 2, 2, 4, false);
                self.store(2, 19, crate::interpreter::SAVED_PRESENT as u32);
            }
            Instruction::Mask { bits } => {
                self.load(0, 20, 0xb8); self.mask(1, 0, 31); self.constant(2, 16); self.logical(2, 1, 1, 2, false);
                let user = self.cbz(1, false);
                self.constant(1, bits); self.logical(1, 0, 0, 1, false); self.store(0, 20, 0xb8);
                self.patch(user, self.position(), true);
            }
            Instruction::Msr { mask, operand } => {
                if mask == 0 { return Some(false); }
                self.operand(operand, operand_pc, true);
                self.load(0, 20, 0xb8); self.logical(1, 0, 0, 13, false);
                self.mask(1, 1, mask); self.mask(2, 0, !mask); self.logical(1, 2, 1, 2, false);
                self.logical(2, 3, 2, 0, false); self.mask(3, 3, mask & 0x0600_fc3f);
                let slow = self.cbz(3, true);
                if mask & 0x1c0 != 0 {
                    self.logical(0, 3, 0, 2, true); self.mask(3, 3, 0x1c0);
                    let unchanged = self.cbz(3, false);
                    self.word(0xaa1f_03fa); // mov x26, xzr
                    self.word(0xf900_0e9a); // str x26, [x20, #24]
                    self.patch(unchanged, self.position(), true);
                }
                self.word(0xd51b_4202); self.mask(2, 2, 0x0fff_ffdf); self.store(2, 20, 0xb8);
                let done = self.branch(); self.patch(slow, self.position(), true);
                self.interpret(pc, next, count); self.patch(done, self.position(), false);
            }
            Instruction::Coprocessor { load, cp, opc1, crn, crm, opc2, rt } => {
                if rt == 15 { return None; }
                if load && cp == 10 && opc1 == 7 && crn == 8 {
                    self.load(0, 20, 0xb8); self.mask(0, 0, 31); self.constant(1, 16); self.logical(2, 0, 0, 1, false);
                    let user = self.cbz(0, false);
                    self.load(0, 19, 324); self.store(0, 19, rt * 4);
                    let done = self.branch(); self.patch(user, self.position(), true);
                    self.interpret(pc, next, count); self.patch(done, self.position(), false);
                } else if cp == 15 && opc1 == 0 && crm == 0 && crn == 13 && load && (2..=4).contains(&opc2) {
                    self.load(0, 20, 0x88 + (opc2 - 2) * 4); self.store(0, 19, rt * 4);
                } else if !load && cp == 15 && opc1 == 0 && crm == 0 &&
                    (crn == 2 && (opc2 == 0 || opc2 == 2) || crn == 13 && (1..=4).contains(&opc2)) {
                    self.read(0, rt, operand_pc);
                    let offset = if crn == 2 { if opc2 == 0 { 0xd0 } else { 0xd8 } }
                        else if opc2 == 1 { 0xdc } else { 0x88 + (opc2 - 2) * 4 };
                    self.store(0, 20, offset); self.constant(0, 1); self.store(0, 20, 0xe8);
                    if crn == 2 {
                        self.load(0, 20, 0xd0); self.load(1, 20, 0xd4); self.logical(2, 1, 0, 1, false);
                        let kernel = self.cbz(1, false);
                        self.store(0, 20, 0xe0); self.load(0, 20, 0xd8); self.store(0, 20, 0xe4);
                        self.patch(kernel, self.position(), true);
                    }
                    if crn == 2 || opc2 == 1 { self.exit(next, count + 1, true); return Some(true); }
                } else { return None; }
            }
            Instruction::Memory { load, width, signed, rn, rt, rt2, offset, add, pre, writeback } => {
                // the address in w1. with writeback w3 holds the new base
                match (offset, pre && !writeback) {
                    (Operand::Immediate(value, _), true) => {
                        let value = if add { value } else { value.wrapping_neg() };
                        if rn == 15 { self.constant(1, (operand_pc & !3).wrapping_add(value)); }
                        else { self.load(1, 19, rn * 4); if value != 0 { self.add_constant(1, 1, value); } }
                    }
                    (Operand::Register(rm, kind, amount), true) if kind != 3 => {
                        if rn == 15 { self.constant(2, operand_pc & !3); } else { self.load(2, 19, rn * 4); }
                        self.read(3, rm, operand_pc);
                        // add or sub w1, w2, w3 with lsl, lsr or asr
                        self.word(if add { 0x0b00_0000 } else { 0x4b00_0000 } | kind << 22 | 3 << 16 | amount << 10 | 2 << 5 | 1);
                    }
                    _ => {
                        if rn == 15 { self.constant(2, operand_pc & !3); } else { self.load(2, 19, rn * 4); }
                        match offset {
                            Operand::Immediate(value, _) => self.constant(3, value),
                            Operand::Register(rm, kind, amount) => { self.read(3, rm, operand_pc); if amount != 0 { self.shifted(3, 3, kind, amount); } }
                        }
                        self.word(if add { 0x0b03_0043 } else { 0x4b03_0043 });
                        self.logical(1, 1, 31, if pre { 3 } else { 2 }, false);
                    }
                }
                if !load { self.read(0, rt, operand_pc); if width == 8 { self.read(4, rt2, operand_pc); } }
                let access = self.locate(load, width, width == 8);
                self.word(match (load, width, signed) {
                    (true, 1, false) => 0x386b_6940, (true, 1, true) => 0x38eb_6940, (true, 2, false) => 0x786b_6940,
                    (true, 2, true) => 0x78eb_6940, (true, 4, _) => 0xb86b_6940, (true, _, _) => 0xb940_0140,
                    (false, 1, _) => 0x382b_6940, (false, 2, _) => 0x782b_6940, (false, 4, _) => 0xb82b_6940, (false, _, _) => 0xb900_0140,
                });
                if width == 8 { self.word(if load { 0xb940_0544 } else { 0xb900_0544 }); } // the second word at [x10, #4] in w4
                if load && rt != 15 { self.store(0, 19, rt * 4); if width == 8 { self.store(4, 19, rt2 * 4); } }
                if writeback { self.store(3, 19, rn * 4); }
                if load && rt == 15 {
                    self.mask(1, 0, 1); self.mask(0, 0, 0xffff_fffe); self.jump_dynamic(count + 1);
                    self.slow(load, access, pc, next, count);
                    // the interpreter loaded pc with the next address itself
                    self.exit(next, count + 1, false); return Some(true);
                }
                self.slow(load, access, pc, next, count);
            }
            Instruction::Multiple { load, rn, list, increment, before, writeback } => {
                let size = list.count_ones() * 4;
                self.load(2, 19, rn * 4);
                self.add_constant(1, 2, match (increment, before) {
                    (true, false) => 0, (true, true) => 4, (false, false) => 4u32.wrapping_sub(size), (false, true) => size.wrapping_neg() });
                let access = self.locate(load, size, true);
                let mut slot = 0;
                for register in 0..16 {
                    if list & (1 << register) == 0 { continue; }
                    if load {
                        // pc goes to w6 and is taken last
                        self.word(0xb940_0140 | slot << 10 | if register == 15 { 6 } else { 3 });
                        if register != 15 { self.store(3, 19, register * 4); }
                    } else {
                        self.read(3, register, operand_pc); self.word(0xb900_0143 | slot << 10);
                    }
                    slot += 1;
                }
                if writeback { self.add_constant(3, 2, if increment { size } else { size.wrapping_neg() }); self.store(3, 19, rn * 4); }
                let jumps = load && list & 0x8000 != 0;
                if jumps { self.mask(0, 6, 0xffff_fffe); self.mask(1, 6, 1); self.jump_dynamic(count + 1); }
                self.slow(load, access, pc, next, count);
                // the interpreter loaded pc with the next address itself
                if jumps { self.exit(next, count + 1, false); return Some(true); }
            }
            Instruction::CompareBranch { rn, target, nonzero } => {
                self.load(0, 19, rn * 4);
                let skip = self.cbz(0, !nonzero);
                self.exit(target, count + 1, false);
                self.patch(skip, self.position(), true);
            }
            Instruction::Shift { kind, flags, rd, rn, rs } => {
                self.load(0, 19, rn * 4); self.load(4, 19, rs * 4); self.extract(4, 4, 0, 8);
                self.word(0xd53b_420d); // mrs x13, nzcv: the clamp below changes the host flags
                if kind == 3 { self.extract(5, 4, 0, 5); } else {
                    // amounts past 33, or 32 for asr, shift as far as those
                    self.constant(5, if kind == 2 { 32 } else { 33 });
                    self.word(0x6b05_009f); self.word(0x1a85_3085); // cmp w4, w5; csel w5, w4, w5, lo
                }
                match kind {
                    // lslv x6, x0, x5; mov w2, w6; ubfx x3, x6, #32, #1
                    0 => { self.word(0x9ac5_2006); self.word(0x2a06_03e2); self.word(0xd360_80c3); }
                    // lsrv x2, x0, x5; lsl x6, x0, #1; lsrv x6, x6, x5
                    1 => { self.word(0x9ac5_2402); self.word(0xd37f_f806); self.word(0x9ac5_24c6); self.extract(3, 6, 0, 1); }
                    // sxtw x6, w0; asrv x2, x6, x5; lsl x7, x6, #1; asrv x7, x7, x5
                    2 => { self.word(0x9340_7c06); self.word(0x9ac5_28c2); self.word(0xd37f_f8c7); self.word(0x9ac5_28e7); self.extract(3, 7, 0, 1); }
                    _ => { self.word(0x1ac5_2c02); self.extract(3, 2, 31, 1); } // rorv w2, w0, w5
                }
                if flags {
                    // an amount of 0 keeps the carry: cmp w4, #0; csel w3, w3, w8, ne
                    self.extract(8, 13, 29, 1); self.word(0x7100_009f); self.word(0x1a88_1063);
                    self.logical_flags();
                } else { self.word(0xd51b_420d); } // msr nzcv, x13
                self.store(2, 19, rd * 4);
            }
            Instruction::Multiply { rd, rn, rm, flags } => {
                self.load(0, 19, rn * 4); self.load(1, 19, rm * 4); self.word(0x1b01_7c02); // mul w2, w0, w1
                if flags { self.word(0xd53b_420d); self.result_flags(); }
                self.store(2, 19, rd * 4);
            }
            Instruction::Extend { rd, rm, signed, half, rotate } => {
                self.load(0, 19, rm * 4);
                if rotate != 0 { self.shifted(0, 0, 3, rotate * 8); }
                self.word(match (signed, half) { (true, true) => 0x1300_3c00, (true, false) => 0x1300_1c00, (false, true) => 0x5300_3c00, _ => 0x5300_1c00 });
                self.store(0, 19, rd * 4);
            }
            Instruction::Reverse { rd, rm, kind } => {
                self.load(0, 19, rm * 4);
                match kind {
                    0 => self.word(0x5ac0_0800), 1 => self.word(0x5ac0_0400),
                    2 => { self.word(0x5ac0_0400); self.word(0x1300_3c00); }
                    3 => self.word(0x5ac0_0000), _ => self.word(0x5ac0_1000),
                }
                self.store(0, 19, rd * 4);
            }
            Instruction::BitField { rd, rn, lsb, width, signed } => {
                self.load(0, 19, rn * 4);
                if signed { self.word(0x1300_0000 | lsb << 16 | (lsb + width - 1) << 10); } else { self.extract(0, 0, lsb, width); }
                self.store(0, 19, rd * 4);
            }
            Instruction::ChangeMode { .. } | Instruction::UserMultiple { .. } => self.interpret(pc, next, count),
            Instruction::ReturnAlu { .. } | Instruction::ReturnMultiple { .. } => {
                // an explicit exit covers returns the interpreter declines
                self.interpret(pc, next, count);
                self.exit(next, count + 1, false);
                return Some(true);
            }
            Instruction::Nop => {},
            // the swift translators take these on arm64
            Instruction::MultiplyAccumulate { .. } | Instruction::MultiplyLong { .. } | Instruction::Exclusive { .. } |
            Instruction::ClearExclusive | Instruction::TableBranch { .. } | Instruction::AluShifted { .. } |
            Instruction::BitInsert { .. } | Instruction::ExtendAdd { .. } | Instruction::BranchToThumb { .. } |
            Instruction::VectorLogical { .. } | Instruction::VectorAdd { .. } | Instruction::VectorShift { .. } |
            Instruction::VectorExtract { .. } | Instruction::VectorReverse { .. } | Instruction::VectorImmediate { .. } |
            Instruction::VectorDuplicate { .. } | Instruction::VectorElements { .. } | Instruction::VectorTransfer { .. } | Instruction::VectorMoveTwo { .. } |
            Instruction::SaturatingBytes { .. } | Instruction::Extend16 { .. } | Instruction::NeonExtra { .. } | Instruction::VfpExtra { .. } | Instruction::MultiplyHigh { .. } | Instruction::Pack { .. } |
            Instruction::SupervisorCall | Instruction::StoreReturnState { .. } => return None,
        }
        Some(false)
    }
}

/// # Safety
/// every buffer must have the stated capacity, the page must remain immutable for this call
#[no_mangle]
pub unsafe extern "C" fn brighton_compile_block(config: *const CompileConfig, output: *mut CompileOutput) -> u32 {
    if config.is_null() || output.is_null() { return 0; }
    let config = &*config;
    let output = &mut *output;
    output.word_count = 0; output.relocation_count = 0; output.link_count = 0; output.successor_count = 0; output.instructions = 0;
    if config.page.is_null() || config.page_length != 4096 || config.virtual_address & if config.thumb == 0 { 3 } else { 1 } != 0 ||
        output.words.is_null() || output.relocations.is_null() || output.links.is_null() || output.successors.is_null() { return 0; }
    let mut e = Emitter { config, output, failed: false, stubs: [Stub { retry: 0, miss: 0, device: 0, split: u32::MAX, resume: 0, load: false, pc: 0, next: 0, count: 0, it_state: 0 }; STUBS],
        stub_count: 0, it_state: 0 };
    let base = config.virtual_address & 0xffff_f000;
    let mut pc = config.virtual_address;
    let mut count = 0;
    // the itstate of the instruction being made, 0 outside an it block
    let mut it_state = 0u32;
    let mut previous = None;
    while count < 96 {
        let at_stop = pc != config.virtual_address && !config.stops.is_null() &&
            core::slice::from_raw_parts(config.stops, config.stop_count as usize).binary_search(&pc).is_ok();
        // an it block is made whole or not at all, a block never starts or stops inside one
        if pc & 0xffff_f000 != base || at_stop { if it_state != 0 { return 0; } break; }
        let offset = pc & 4095;
        let (instruction, condition, size) = if config.thumb == 0 {
            let word = u32::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u32));
            match decode_arm(word, pc) { Some((i, c)) => (i, c, 4), None => return 0 }
        } else {
            let hw = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize) as *const u16));
            if hw >> 11 >= 0x1d {
                if offset > 4092 { if it_state != 0 { return 0; } break; }
                let second = u16::from_le(core::ptr::read_unaligned(config.page.add(offset as usize + 2) as *const u16));
                match decode_thumb32(hw, second, pc) { Some((i, c)) => (i, c, 4), None => return 0 }
            } else if hw & 0xff00 == 0xbf00 && hw & 15 != 0 {
                // it: the conditions of up to four instructions. al and the reserved condition are left to the swift
                // translators, they would set flags inside the block
                if it_state != 0 || (hw >> 4) & 15 >= 14 { return 0; }
                it_state = (hw & 0xff) as u32;
                count += 1;
                e.output.instructions = count;
                pc = pc.wrapping_add(2);
                continue;
            } else {
                match decode_thumb(hw, pc) { Some((i, c)) => (if it_state != 0 { inside_it(i) } else { i }, c, 2), None => return 0 }
            }
        };
        let last = it_state != 0 && advance_it(it_state) == 0;
        let condition = if it_state == 0 { condition } else {
            // no condition of its own, no compare and branch and no privileged form inside an it block
            if condition != 14 || matches!(instruction, Instruction::CompareBranch { .. } | Instruction::Coprocessor { .. } |
                Instruction::Msr { .. } | Instruction::Mask { .. } | Instruction::Unmask { .. } | Instruction::Mrs { .. }) { return 0; }
            it_state >> 4
        };
        // a branch can only be the last instruction of an it block. inside one an unconditional branch is conditional
        // and would not end the block, so this looks at what the instruction is
        if it_state != 0 && !last && changes_pc(instruction) { return 0; }
        e.it_state = it_state;
        let conditional = if condition != 14 {
            let index = e.position(); e.word(0x5400_0000 | (condition ^ 1)); Some(index)
        } else { None };
        let ended = match e.instruction(instruction, pc, size, count, conditional.is_some(), previous) { Some(ended) => ended, None => return 0 };
        count += 1;
        e.output.instructions = count;
        // only an unconditional ALU write leaves a known guest value in w2 on every path
        previous = match instruction {
            Instruction::Alu { rd, op, .. } if conditional.is_none() && !(8..=11).contains(&op) => Some(rd),
            _ => None,
        };
        if let Some(skip) = conditional { e.patch(skip, e.position(), true); }
        it_state = advance_it(it_state);
        if ended {
            if conditional.is_some() { e.exit(pc.wrapping_add(size), count, false); }
            e.emit_stubs();
            return if e.failed { 0 } else { 1 };
        }
        pc = pc.wrapping_add(size);
    }
    if it_state != 0 || e.output.instructions == 0 { return 0; }
    e.exit(pc, e.output.instructions, false);
    e.emit_stubs();
    if e.failed { 0 } else { 1 }
}

fn changes_pc(instruction: Instruction) -> bool {
    match instruction {
        Instruction::Branch { .. } | Instruction::Exchange { .. } | Instruction::CompareBranch { .. } | Instruction::Unmask { .. } |
        Instruction::ReturnAlu { .. } | Instruction::ReturnMultiple { .. } => true,
        Instruction::Multiple { load, list, .. } => load && list & 0x8000 != 0,
        Instruction::Memory { load, rt, .. } => load && rt == 15,
        Instruction::Alu { op, rd, .. } => rd == 15 && !(8..=11).contains(&op),
        _ => false,
    }
}

/// itstate after one instruction of the block, the interpreter's advanceThumbITState
fn advance_it(state: u32) -> u32 {
    if state & 7 == 0 { 0 } else { (state & 0xe0) | ((state << 1) & 0x1f) }
}

#[cfg(test)]
mod tests {
    use super::bitmask;

    /// DecodeBitMasks of the architecture for a 32-bit logical immediate
    fn decode(field: u32) -> u32 {
        let (immr, imms) = (field >> 6, field & 63);
        let size = 1u32 << (31 - ((!imms & 63) | 1).leading_zeros()) .min(5);
        let levels = size - 1;
        let element = (1u64 << ((imms & levels) + 1)) as u32 - 1;
        let rotation = immr & levels;
        let mask = if size == 32 { u32::MAX } else { (1 << size) - 1 };
        let rotated = if rotation == 0 { element } else { ((element >> rotation) | (element << (size - rotation))) & mask };
        (0..32 / size).fold(0, |value, copy| value | rotated << (copy * size))
    }

    #[test]
    fn logical_immediates_decode_to_their_value() {
        assert_eq!(bitmask(0x1fff), Some(12));
        assert_eq!(bitmask(0xffff_f000), Some(20 << 6 | 19));
        assert_eq!(bitmask(0x5555_5555), Some(60));
        assert_eq!(bitmask(0), None);
        assert_eq!(bitmask(u32::MAX), None);
        assert_eq!(bitmask(0x1234_5678), None);
        let mut found = 0;
        // every rotated run in every element size
        for size in [2u32, 4, 8, 16, 32] {
            for ones in 1..size {
                for rotation in 0..size {
                    let mask = if size == 32 { u32::MAX } else { (1 << size) - 1 };
                    let run = (1u32 << ones) - 1;
                    let element = if rotation == 0 { run } else { ((run >> rotation) | (run << (size - rotation))) & mask };
                    let value = (0..32 / size).fold(0, |value, copy| value | element << (copy * size));
                    let field = bitmask(value).expect("a rotated run encodes");
                    assert_eq!(decode(field), value, "{value:#x}");
                    found += 1;
                }
            }
        }
        assert_eq!(found, 2 + 12 + 56 + 240 + 992);
        let mut state = 0x9e37_79b9_7f4a_7c15u64;
        for _ in 0..200_000 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17;
            let value = (state >> 16) as u32;
            if let Some(field) = bitmask(value) { assert_eq!(decode(field), value, "{value:#x}"); }
        }
    }
}
