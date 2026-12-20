//! CPU and MMU routines used by the Swift engine
//!
//! operate on caller-owned memory without allocation or unwinding
//! see brighton_rust.h for the ABI
#![cfg_attr(not(feature = "std"), no_std)]

mod mmu;
mod cpu;
mod compiler;
mod interpreter;
#[cfg(target_arch = "x86_64")]
mod x64;

use core::ptr;

/// mirror of `struct brighton_tlb` in include/brighton_rust.h
#[repr(C)]
pub struct Tlb {
    pub ttbr0: u32,
    pub ttbr1: u32,
    pub ttbcr: u32,
    pub dacr: u32,
    pub asid_mix: u32,
    pub asid_tag: u32,
    pub entries: u32,
    pub privileged: u32,
    pub ram_base: u32,
    pub ram_length: u32,
    pub ram: *mut u8,
    pub code_pages: *const u64,
    pub tags: [*mut u32; 3],
    pub pages: [*mut u32; 3],
    pub hosts: [*mut *mut u8; 3],
    pub refilled: u64,
    pub declined: u64,
    pub all_tags: *mut u32,
    pub used_asids: *mut u64,
    pub faults: [u32; 4],
    pub invalidated: u32,
    pub vectors: u32,
}

#[cfg(not(feature = "std"))]
#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    extern "C" {
        fn abort() -> !;
    }
    // SAFETY: abort never returns and has no preconditions
    unsafe { abort() }
}

/// whether a ram page holds translated code, as `ARMv7CPU.isCodePage` reads the bitmap
fn is_code_page(tlb: &Tlb, physical: u32) -> bool {
    if tlb.code_pages.is_null() || physical.wrapping_sub(tlb.ram_base) >= tlb.ram_length {
        return false;
    }
    let page = (physical.wrapping_sub(tlb.ram_base) >> 12) as usize;
    // SAFETY: the bitmap holds one bit per ram page and the page is inside ram
    unsafe { *tlb.code_pages.add(page >> 6) & (1u64 << (page & 63)) != 0 }
}

/// # Safety
/// `tlb` must point to a block filled in by the swift engine whose arrays hold `entries` words each
#[no_mangle]
pub unsafe extern "C" fn brighton_tlb_refill(tlb: *mut Tlb, address: u32, access: u32) -> u32 {
    let tlb = &mut *tlb;
    if access > mmu::EXECUTE || tlb.entries == 0 || tlb.entries & (tlb.entries - 1) != 0 {
        return 0;
    }
    let physical = match mmu::translate(tlb, address, access) {
        Some(physical) => physical,
        None => {
            tlb.declined += 1;
            return 0;
        }
    };
    let page = physical & 0xFFFF_F000;
    // the page as host memory when it is plain ram, and not for a write to a page that holds translated code: such a store
    // has to go through the interpreter, which throws the translations of the page away
    let in_ram = !tlb.ram.is_null() && tlb.ram_length >= 0x1000 && page.wrapping_sub(tlb.ram_base) <= tlb.ram_length - 0x1000;
    let host: *mut u8 = if in_ram && !(access == mmu::WRITE && is_code_page(tlb, physical)) {
        tlb.ram.add(page.wrapping_sub(tlb.ram_base) as usize)
    } else {
        ptr::null_mut()
    };
    let slot = (((address >> 12) ^ tlb.asid_mix) & (tlb.entries - 1)) as usize;
    let kind = access as usize;
    *tlb.tags[kind].add(slot) = (address & 0xFFFF_F000) | tlb.asid_tag;
    *tlb.pages[kind].add(slot) = page;
    *tlb.hosts[kind].add(slot) = host;
    if access == mmu::EXECUTE || !host.is_null() {
        tlb.refilled += 1;
        1
    } else {
        tlb.declined += 1;
        0
    }
}

/// # Safety
/// `values` must hold `capacity` words
#[no_mangle]
pub unsafe extern "C" fn brighton_tlb_layout(values: *mut u32, capacity: u32) {
    let layout = [
        core::mem::size_of::<Tlb>(),
        core::mem::offset_of!(Tlb, ttbr0),
        core::mem::offset_of!(Tlb, entries),
        core::mem::offset_of!(Tlb, ram),
        core::mem::offset_of!(Tlb, code_pages),
        core::mem::offset_of!(Tlb, tags),
        core::mem::offset_of!(Tlb, pages),
        core::mem::offset_of!(Tlb, hosts),
        core::mem::offset_of!(Tlb, refilled),
    ];
    for (index, value) in layout.iter().enumerate() {
        if (index as u32) < capacity {
            *values.add(index) = *value as u32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_matches_the_header() {
        let mut values = [0u32; 9];
        unsafe { brighton_tlb_layout(values.as_mut_ptr(), 9) };
        assert_eq!(values, [184, 0, 24, 40, 48, 56, 80, 104, 128]);
    }
}
