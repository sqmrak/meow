//! The small subset of x86-64 used by the ARMv7 translator. All transfers
//! within the arena use rel32, so both aliases have exactly the same layout.

pub(super) type Reg = u8;
pub(super) const AX: Reg = 0;
pub(super) const CX: Reg = 1;
pub(super) const DX: Reg = 2;
pub(super) const BX: Reg = 3;
pub(super) const BP: Reg = 5;
pub(super) const SI: Reg = 6;
pub(super) const DI: Reg = 7;
pub(super) const R8: Reg = 8;
pub(super) const R9: Reg = 9;
pub(super) const R10: Reg = 10;
pub(super) const R11: Reg = 11;
pub(super) const R12: Reg = 12;
pub(super) const R13: Reg = 13;
pub(super) const R14: Reg = 14;
pub(super) const R15: Reg = 15;

// Group 1 opcodes, in the x86 encoding order.
pub(super) const ADD: u8 = 0;
pub(super) const OR: u8 = 1;
pub(super) const ADC: u8 = 2;
pub(super) const SBB: u8 = 3;
pub(super) const AND: u8 = 4;
pub(super) const SUB: u8 = 5;
pub(super) const XOR: u8 = 6;
pub(super) const CMP: u8 = 7;
pub(super) const ROR: u8 = 1;
pub(super) const SHL: u8 = 4;
pub(super) const SHR: u8 = 5;
pub(super) const SAR: u8 = 7;
pub(super) const B: u8 = 2;
pub(super) const E: u8 = 4;
pub(super) const NE: u8 = 5;
pub(super) const A: u8 = 7;

#[derive(Clone, Copy)]
pub(super) struct Mem {
    base: Reg,
    index: Reg,
    scale: u8,
    disp: i32,
}

pub(super) fn at(base: Reg, disp: i32) -> Mem {
    Mem { base, index: 4, scale: 0, disp }
}

pub(super) fn indexed(base: Reg, index: Reg, scale: u8, disp: i32) -> Mem {
    debug_assert!(index != 4 && scale < 4);
    Mem { base, index, scale, disp }
}

pub(super) struct Asm<'a> {
    bytes: &'a mut [u8],
    start: usize,
    len: usize,
}

impl<'a> Asm<'a> {
    pub fn new(bytes: &'a mut [u8], start: usize) -> Self {
        Self { bytes, start, len: 0 }
    }
    pub fn pos(&self) -> usize { self.start + self.len }
    pub fn size(&self) -> Option<usize> { (self.len <= self.bytes.len()).then_some(self.len) }
    pub fn byte(&mut self, byte: u8) {
        if let Some(dest) = self.bytes.get_mut(self.len) { *dest = byte; }
        self.len += 1;
    }
    pub fn emit(&mut self, bytes: &[u8]) {
        let end = self.len + bytes.len();
        if let Some(dest) = self.bytes.get_mut(self.len..end) { dest.copy_from_slice(bytes); }
        self.len = end;
    }
    fn imm32(&mut self, word: u32) { self.emit(&word.to_le_bytes()); }
    fn rex(&mut self, wide: bool, reg: Reg, index: Reg, base: Reg) {
        let rex = 0x40 | (wide as u8) << 3 | (reg >> 3) << 2 | (index >> 3) << 1 | base >> 3;
        if rex != 0x40 { self.byte(rex); }
    }
    fn rr(&mut self, wide: bool, op: &[u8], reg: Reg, rm: Reg) {
        self.rex(wide, reg, 0, rm);
        self.emit(op);
        self.byte(0xc0 | (reg & 7) << 3 | (rm & 7));
    }
    pub fn mem(&mut self, wide: bool, op: &[u8], reg: Reg, addr: Mem) {
        let Mem { base, index, scale, disp } = addr;
        let mode = if disp == 0 && base & 7 != 5 { 0 } else if disp == disp as i8 as i32 { 1 } else { 2 };
        let sib = index != 4 || base & 7 == 4;
        self.rex(wide, reg, index, base);
        self.emit(op);
        self.byte(mode << 6 | (reg & 7) << 3 | if sib { 4 } else { base & 7 });
        if sib { self.byte(scale << 6 | (index & 7) << 3 | (base & 7)); }
        if mode == 1 { self.byte(disp as u8); }
        if mode == 2 { self.imm32(disp as u32); }
    }
    pub fn mov(&mut self, dst: Reg, src: Reg) { self.rr(false, &[0x89], src, dst); }
    pub fn mov64(&mut self, dst: Reg, src: Reg) { self.rr(true, &[0x89], src, dst); }
    pub fn constant(&mut self, dst: Reg, value: u32) {
        self.rex(false, 0, 0, dst);
        self.byte(0xb8 | (dst & 7));
        self.imm32(value);
    }
    pub fn load(&mut self, dst: Reg, addr: Mem) { self.mem(false, &[0x8b], dst, addr); }
    pub fn load64(&mut self, dst: Reg, addr: Mem) { self.mem(true, &[0x8b], dst, addr); }
    pub fn store(&mut self, addr: Mem, src: Reg) { self.mem(false, &[0x89], src, addr); }
    pub fn store_imm(&mut self, addr: Mem, value: u32) {
        self.mem(false, &[0xc7], 0, addr);
        self.imm32(value);
    }
    pub fn cmp_imm(&mut self, addr: Mem, value: u32, half: bool) {
        if half { self.byte(0x66); }
        self.mem(false, &[0x81], CMP, addr);
        if half { self.emit(&(value as u16).to_le_bytes()); } else { self.imm32(value); }
    }
    /// Compare eight source bytes against an absolute 64-bit constant.
    pub fn cmp_chunk(&mut self, addr: Mem, value: &[u8]) {
        debug_assert_eq!(value.len(), 8);
        self.emit(&[0x48, 0xb8]); // movabs rax, imm64
        self.emit(value);
        self.mem(true, &[0x39], AX, addr); // cmp [addr], rax
    }
    pub fn back(&mut self, cc: u8, target: usize) {
        let distance = self.pos() + 2 - target;
        if distance <= 128 {
            self.byte(0x70 | cc);
            self.byte(target.wrapping_sub(self.pos() + 1) as u8);
        } else {
            self.jcc(cc, target);
        }
    }
    pub fn alu(&mut self, op: u8, dst: Reg, src: Reg) { self.rr(false, &[1 | op << 3], src, dst); }
    pub fn alu_mem(&mut self, op: u8, dst: Reg, addr: Mem) { self.mem(false, &[3 | op << 3], dst, addr); }
    pub fn imm(&mut self, op: u8, dst: Reg, value: u32) {
        if value as i8 as u32 == value {
            self.rr(false, &[0x83], op, dst);
            self.byte(value as u8);
        } else {
            self.rr(false, &[0x81], op, dst);
            self.imm32(value);
        }
    }
    pub fn shift(&mut self, kind: u8, dst: Reg, count: u32) {
        if count != 0 {
            self.rr(false, &[0xc1], kind, dst);
            self.byte(count as u8);
        }
    }
    pub fn bit(&mut self, reg: Reg, bit: u8) {
        self.rr(false, &[0x0f, 0xba], 4, reg);
        self.byte(bit);
    }
    pub fn test(&mut self, reg: Reg, mask: u32) {
        self.rr(false, &[0xf7], 0, reg);
        self.imm32(mask);
    }
    pub fn test64(&mut self, reg: Reg) { self.rr(true, &[0x85], reg, reg); }
    pub fn cmp64(&mut self, a: Reg, b: Reg) { self.rr(true, &[0x39], b, a); }
    pub fn push(&mut self, reg: Reg) {
        self.rex(false, 0, 0, reg);
        self.byte(0x50 | (reg & 7));
    }
    pub fn pop(&mut self, reg: Reg) {
        self.rex(false, 0, 0, reg);
        self.byte(0x58 | (reg & 7));
    }
    pub fn jump_reg(&mut self, reg: Reg) { self.rr(false, &[0xff], 4, reg); }
    pub fn jump(&mut self, target: usize) {
        self.byte(0xe9);
        self.imm32(target.wrapping_sub(self.pos() + 4) as u32);
    }
    pub fn forward(&mut self) -> usize {
        self.jump(0);
        self.pos()
    }
    pub fn jcc(&mut self, cc: u8, target: usize) {
        self.emit(&[0x0f, 0x80 | cc]);
        self.imm32(target.wrapping_sub(self.pos() + 4) as u32);
    }
    pub fn skip(&mut self, cc: u8) -> usize {
        self.jcc(cc, 0);
        self.pos()
    }
    pub fn bind(&mut self, end: usize) {
        let offset = end - self.start;
        let distance = (self.pos() - end) as u32;
        if let Some(bytes) = self.bytes.get_mut(offset - 4..offset) {
            bytes.copy_from_slice(&distance.to_le_bytes());
        }
    }
}
