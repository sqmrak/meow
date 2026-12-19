//! Common VFPv3 operations. The Swift path still owns lazy enable traps,
//! exceptional operands, non-default rounding and transfers across pages.

use super::{host, set, Tlb};
use core::ptr;

#[inline(never)]
pub(super) unsafe fn execute(context: *mut u8, registers: *mut u32, tlb: &mut Tlb, word: u32, mmu: bool, pc: u32) -> Option<()> {
    if *registers.add(81) & (1 << 30) == 0 { return None; } // FPEXC.EN
    let s = registers.add(16);
    let fpscr = registers.add(80);
    let double = word & 256 != 0;
    let load = word & (1 << 20) != 0;
    let (vd, vn, vm) = ((word >> 12 & 15) as usize, (word >> 16 & 15) as usize, (word & 15) as usize);
    let (d, n, m) = ((word >> 22 & 1) as usize, (word >> 7 & 1) as usize, (word >> 5 & 1) as usize);
    // The D and S views alias the same bytes; only D0..D15 have an S view.
    let index = |v: usize, bit: usize| if double { 2 * (v + 16 * bit) } else { 2 * v + bit };
    let (dest, left, right) = (index(vd, d), index(vn, n), index(vm, m));

    if word & (1 << 25) == 0 {
        // VLDR/VSTR, VLDM/VSTM and 64-bit VMOV. Validate the whole span
        // before altering either register bank or writing back the base.
        let pre = word & (1 << 24) != 0;
        let up = word & (1 << 23) != 0;
        let writeback = word & (1 << 21) != 0;
        if !pre && !up {
            if d == 0 || writeback || word & 0xd0 != 0x10 || vd == 15 || vn == 15 || right == 31 && !double { return None; }
            if load {
                *registers.add(vd) = *s.add(right);
                *registers.add(vn) = *s.add(right + 1);
            } else {
                *s.add(right) = *registers.add(vd);
                *s.add(right + 1) = *registers.add(vn);
            }
            return Some(());
        }
        let base = if vn == 15 { pc & !3 } else { *registers.add(vn) };
        let span = (word & 255) * 4;
        let changed = if up { base.wrapping_add(span) } else { base.wrapping_sub(span) };
        let size = if pre && !writeback { if double { 8 } else { 4 } } else {
            if pre == up || vn == 15 || span == 0 || double && span & 7 != 0 { return None; }
            span
        };
        if dest * 4 + size as usize > if double { 256 } else { 128 } { return None; }
        let p = host(tlb, if pre { changed } else { base }, if load { 0 } else { 1 }, mmu, size)?;
        let v = s.add(dest).cast::<u8>();
        if load { ptr::copy_nonoverlapping(p, v, size as usize); }
        else { ptr::copy_nonoverlapping(v, p, size as usize); }
        if writeback { *registers.add(vn) = changed; }
        return Some(());
    }

    if word & 16 != 0 {
        // VMRS, VMOV between an S register and a GPR, VDUP from a GPR.
        if word & 0x0fff_0fff == 0x0ef1_0a10 {
            if vd == 15 { set(context, 8, *fpscr & 0xf000_0000); }
            else { *registers.add(vd) = *fpscr; }
        } else if vd != 15 && word & 0x0fe0_0f7f == 0x0e00_0a10 {
            if load { *registers.add(vd) = *s.add(left); }
            else { *s.add(left) = *registers.add(vd); }
        } else if vd != 15 && word & 0x0f90_0f5f == 0x0e80_0b10 {
            let quad = word & (1 << 21) != 0;
            if quad && left & 2 != 0 { return None; }
            let value = *registers.add(vd);
            let pattern = match (d, m) {
                (0, 0) => value, (0, 1) => (value & 65535) * 0x0001_0001,
                (1, 0) => (value & 255) * 0x0101_0101, _ => return None,
            };
            for i in 0..if quad { 4 } else { 2 } { *s.add(left + i) = pattern; }
        } else { return None; }
        return Some(());
    }

    let op = word >> 20 & 11;
    let negate = word & 64 != 0;
    if op == 11 && !negate {
        if word & 0xf0 != 0 { return None; }
        let imm = (vn << 4 | vm) as u32;
        let top = (imm & 128) << 24 | if imm & 64 != 0 { 0x3fff_ffff } else { 0x4000_0000 };
        if double {
            *s.add(dest) = 0;
            *s.add(dest + 1) = top & 0xffc0_0000 | (imm & 63) << 16;
        } else { *s.add(dest) = top & 0xfe00_0000 | (imm & 63) << 19; }
        return Some(());
    }
    if *fpscr & 0x00c0_0000 != 0 { return None; }
    // Ordinary finite values round identically with or without FZ/DN.
    // Decline before committing any result that needs special handling.
    macro_rules! arithmetic {
        ($ty:ty) => {{
            let read = |i| ptr::read_unaligned(s.add(i).cast::<$ty>());
            let normal = |v: $ty| if v.is_finite() && !v.is_subnormal() { Some(v) } else { None };
            let value = if op == 11 {
                let b = read(right);
                match vn {
                    0 => if n == 0 { b } else { b.abs() },
                    1 if n == 0 => -b,
                    4 | 5 => {
                        if vn == 5 && word & 63 != 0 { return None; }
                        let a = read(dest);
                        let b = if vn == 5 { 0.0 } else { b };
                        if a.is_subnormal() || b.is_subnormal() { return None; }
                        let flags = if a.is_nan() || b.is_nan() { 3 } else if a == b { 6 } else if a < b { 8 } else { 2 };
                        *fpscr = *fpscr & 0x0fff_ffff | flags << 28;
                        return Some(());
                    }
                    8 => {
                        let raw = *s.add(vm * 2 + m);
                        if n == 0 { raw as $ty } else { raw as i32 as $ty }
                    }
                    _ => return None,
                }
            } else {
                let a = normal(read(left))?;
                let b = normal(read(right))?;
                normal(match op {
                    0 | 1 => {
                        // VMLA rounds the product before adding the accumulator.
                        let product = normal(a * b)?;
                        let acc = normal(read(dest))?;
                        (if op == 0 { acc } else { -acc }) + if negate { -product } else { product }
                    }
                    2 => if negate { -(a * b) } else { a * b },
                    3 => if negate { a - b } else { a + b },
                    8 if !negate => a / b,
                    _ => return None,
                })?
            };
            ptr::write_unaligned(s.add(dest).cast::<$ty>(), value);
        }}
    }
    if double { arithmetic!(f64); } else { arithmetic!(f32); }
    Some(())
}
