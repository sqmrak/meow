//! Integer NEON operations common in page copies, zlib and graphics.
//! Other encodings and memory transfers needing the bus stay with Swift.

use super::{host, Tlb};
use core::ptr;

#[inline(never)]
pub(super) unsafe fn execute(registers: *mut u32, tlb: &mut Tlb, word: u32, mmu: bool) -> Option<()> {
    if *registers.add(324 / 4) & (1 << 30) == 0 { return None; } // FPEXC.EN
    let vectors = registers.add(16).cast::<u8>();
    // D-register numbers. A Q register is a pair starting at an even D.
    let d = ((word >> 12) & 15 | (word >> 18) & 16) as usize;
    let m = ((word & 15) | (word >> 1) & 16) as usize;
    let n = ((word >> 16) & 15 | (word >> 3) & 16) as usize;
    if word & 0xff90_0000 == 0xf400_0000 {
        // VLD1/VST1 of consecutive D registers. Translate the whole transfer
        // before touching memory or registers, including the base writeback.
        let count = match word >> 8 & 15 { 7 => 1, 10 => 2, 6 => 3, 2 => 4, _ => return None };
        let rn = n & 15;
        if d + count > 32 || rn == 15 { return None; }
        let size = count * 8;
        let base = *registers.add(rn);
        let load = word & (1 << 21) != 0;
        let memory = host(tlb, base, if load { 0 } else { 1 }, mmu, size as u32)?;
        let vector = vectors.add(d * 8);
        if load { ptr::copy_nonoverlapping(memory, vector, size); }
        else { ptr::copy_nonoverlapping(vector, memory, size); }
        let offset = match m & 15 { 15 => return Some(()), 13 => size as u32, rm => *registers.add(rm) };
        *registers.add(rn) = base.wrapping_add(offset);
        return Some(());
    }

    // Long operations read D registers but write a Q register. Read both
    // inputs first: the destination may overlap either of them.
    let double = |index: usize| vectors.add(index * 8).cast::<[u32; 2]>();
    let quad = |index: usize| vectors.add(index * 8).cast::<[u32; 4]>();
    if word & 0x40 == 0 {
        match word & 0xffb0_0f50 {
            0xf380_0c00 if d & 1 == 0 => { // VMULL.U8
                let a: [u8; 8] = ptr::read_unaligned(double(n).cast());
                let b: [u8; 8] = ptr::read_unaligned(double(m).cast());
                let product: [u16; 8] = core::array::from_fn(|i| a[i] as u16 * b[i] as u16);
                ptr::write_unaligned(quad(d).cast(), product);
            }
            0xf290_0800 if d & 1 == 0 => { // VMLAL.S16
                let a: [i16; 4] = ptr::read_unaligned(double(n).cast());
                let b: [i16; 4] = ptr::read_unaligned(double(m).cast());
                let acc = ptr::read_unaligned(quad(d));
                ptr::write_unaligned(quad(d), core::array::from_fn(|i| acc[i].wrapping_add((a[i] as i32 * b[i] as i32) as u32)));
            }
            _ if word & 0xffbf_0fd0 == 0xf388_0a10 && d & 1 == 0 => { // VMOVL.U8
                let a: [u8; 8] = ptr::read_unaligned(double(m).cast());
                ptr::write_unaligned(quad(d).cast(), a.map(u16::from));
            }
            _ if word & 0xffa0_0fd0 == 0xf3a0_0a10 && d & 1 == 0 => { // VSHLL.U32
                let a = ptr::read_unaligned(double(m));
                ptr::write_unaligned(quad(d).cast(), a.map(|v| (v as u64) << (word >> 16 & 31)));
            }
            op => {
                let a = ptr::read_unaligned(double(n));
                let b = ptr::read_unaligned(double(m));
                let result = match op {
                    0xf220_0b10 => [a[0].wrapping_add(a[1]), b[0].wrapping_add(b[1])], // VPADD.I32
                    0xf220_0800 => core::array::from_fn(|i| a[i].wrapping_add(b[i])),
                    0xf220_0110 => core::array::from_fn(|i| a[i] | b[i]),
                    0xf300_0110 => core::array::from_fn(|i| a[i] ^ b[i]),
                    _ => return None,
                };
                ptr::write_unaligned(double(d), result);
            }
        }
        return Some(());
    }
    if (d | m) & 1 != 0 { return None; }
    let b = ptr::read_unaligned(quad(m));
    let result = if word & 0xffa0_0fd0 == 0xf2a0_0550 { // VSHL.I32
        b.map(|v| v << (word >> 16 & 31))
    } else if word & 0xffa0_0fd0 == 0xf3a0_0050 { // VSHR.U32, including a shift by 32
        b.map(|v| v.checked_shr(32 - (word >> 16 & 31)).unwrap_or(0))
    } else if word & 0xffbf_0fd0 == 0xf3b0_00c0 { // VREV32.8
        b.map(u32::swap_bytes)
    } else if word & 0xffbf_0fd0 == 0xf3b4_02c0 { // VPADDL.U16
        b.map(|v| (v & 65535) + (v >> 16))
    } else {
        if n & 1 != 0 { return None; }
        let a = ptr::read_unaligned(quad(n));
        match word & 0xffb0_0f50 {
            0xf300_0150 => core::array::from_fn(|i| a[i] ^ b[i]), // VEOR
            0xf220_0150 => core::array::from_fn(|i| a[i] | b[i]), // VORR
            0xf210_0840 => { // VADD.I16
                let a: [u16; 8] = ptr::read_unaligned(quad(n).cast());
                let b: [u16; 8] = ptr::read_unaligned(quad(m).cast());
                let sum: [u16; 8] = core::array::from_fn(|i| a[i].wrapping_add(b[i]));
                ptr::write_unaligned(quad(d).cast(), sum);
                return Some(());
            }
            0xf220_0840 => core::array::from_fn(|i| a[i].wrapping_add(b[i])), // VADD.I32
            _ if word & 0xffb0_0050 == 0xf2b0_0040 => { // VEXT, offset in bytes
                let offset = (word >> 8 & 15) as usize;
                let pair = [a, b];
                ptr::read_unaligned(pair.as_ptr().cast::<u8>().add(offset).cast::<[u32; 4]>())
            }
            _ => return None,
        }
    };
    ptr::write_unaligned(quad(d), result);
    Some(())
}
