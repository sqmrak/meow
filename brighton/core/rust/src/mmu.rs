//! ARMv7 short-descriptor table walk (ARM DDI 0406C, B3.6)
//!
//! the Swift tests compare this walk and ARMv7MMU.translate on random tables

use crate::Tlb;

#[allow(dead_code)]
pub const READ: u32 = 0;
pub const WRITE: u32 = 1;
pub const EXECUTE: u32 = 2;

fn field(value: u32, high: u32, low: u32) -> u32 {
    (value >> low) & ((1u32 << (high - low + 1)) - 1)
}

fn bit(value: u32, index: u32) -> bool {
    (value >> index) & 1 != 0
}

/// reads page table entries from RAM only
fn word(tlb: &Tlb, physical: u32) -> Option<u32> {
    let offset = physical.wrapping_sub(tlb.ram_base);
    if tlb.ram.is_null() || tlb.ram_length < 4 || offset > tlb.ram_length - 4 {
        return None;
    }
    // SAFETY: all four bytes are inside the RAM block supplied by Swift
    let value = unsafe { core::ptr::read_unaligned(tlb.ram.add(offset as usize).cast::<u32>()) };
    Some(u32::from_le(value))
}

/// the domain's two bits of dacr: client checks the permissions, manager skips them, no access and the reserved value fault
fn domain_checks_permissions(domain: u32, dacr: u32) -> Option<bool> {
    match (dacr >> (domain * 2)) & 0b11 {
        0b11 => Some(false),
        0b01 => Some(true),
        _ => None,
    }
}

/// table b3-8: 000 and the reserved 100 no access, 001 and 101 privileged only, 101 and 11x read only for privileged code,
/// 011 read and write for both and any other user access read only; execute-never refuses an execute
fn permitted(ap: u32, access: u32, execute_never: bool, privileged: bool) -> bool {
    if ap == 0b000 || ap == 0b100 {
        return false;
    }
    if !privileged && (ap == 0b001 || ap == 0b101) {
        return false;
    }
    if access == EXECUTE && execute_never {
        return false;
    }
    let read_only = if privileged { ap == 0b101 || ap == 0b110 || ap == 0b111 } else { ap != 0b011 };
    !(access == WRITE && read_only)
}

/// a fault or a page table outside RAM sends the access to the interpreter
pub fn translate(tlb: &Tlb, address: u32, access: u32) -> Option<u32> {
    let n = field(tlb.ttbcr, 2, 0);
    // with n = 0 ttbr0 covers the whole space, otherwise ttbr1 covers everything above 2^(32-n) and ttbr0's table shrinks
    let use_ttbr1 = n > 0 && (address >> (32 - n)) != 0;
    let ttbr = if use_ttbr1 { tlb.ttbr1 } else { tlb.ttbr0 };
    let effective = if use_ttbr1 { 0 } else { n };
    let index_bits = 12 - effective;
    let base = ttbr & !((1u32 << (14 - effective)) - 1);
    let first_address = base.wrapping_add(((address >> 20) & ((1u32 << index_bits) - 1)) << 2);
    let first = word(tlb, first_address)?;
    let privileged = tlb.privileged != 0;
    match first & 0b11 {
        0b01 => {
            // the second level entry is read before the domain, a translation fault wins over a domain fault
            let second_address = (first & 0xFFFF_FC00).wrapping_add(field(address, 19, 12) << 2);
            let second = word(tlb, second_address)?;
            if second & 0b11 == 0 {
                return None;
            }
            let large = second & 0b11 == 0b01;
            if domain_checks_permissions(field(first, 8, 5), tlb.dacr)? {
                let ap = (field(second, 9, 9) << 2) | field(second, 5, 4);
                let execute_never = if large { bit(second, 15) } else { bit(second, 0) };
                if !permitted(ap, access, execute_never, privileged) {
                    return None;
                }
            }
            Some(if large { (second & 0xFFFF_0000) | (address & 0x0000_FFFF) } else { (second & 0xFFFF_F000) | (address & 0x0000_0FFF) })
        }
        0b10 => {
            if domain_checks_permissions(field(first, 8, 5), tlb.dacr)? {
                let ap = (field(first, 15, 15) << 2) | field(first, 11, 10);
                if !permitted(ap, access, bit(first, 4), privileged) {
                    return None;
                }
            }
            // a supersection's extra base bits address more memory than the ios has and are not read
            Some(if bit(first, 18) { (first & 0xFF00_0000) | (address & 0x00FF_FFFF) } else { (first & 0xFFF0_0000) | (address & 0x000F_FFFF) })
        }
        _ => None,
    }
}
