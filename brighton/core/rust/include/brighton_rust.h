#ifndef BRIGHTON_RUST_H
#define BRIGHTON_RUST_H

#include <stddef.h>
#include <stdint.h>

/* the part of the translated code's software tlb that the rust helper fills. the swift side owns every array and fills
   this block before translated code runs, the layout is mirrored by `Tlb` in core/rust/src/lib.rs and checked by
   brighton_rust.c and by `brighton_tlb_layout` */
enum { BRIGHTON_TLB_READ = 0, BRIGHTON_TLB_WRITE = 1, BRIGHTON_TLB_EXECUTE = 2 };

struct brighton_tlb {
    /* the registers the table walk reads */
    uint32_t ttbr0, ttbr1, ttbcr, dacr;
    /* (asid * 0x9E3779B1) >> 20, the tag of the current address space and the entries per bank (a power of two) */
    uint32_t asid_mix, asid_tag, entries;
    /* 1 while the cpu is privileged: the permission check of the walk */
    uint32_t privileged;
    /* physical ram: its first address, its size and where it is in host memory */
    uint32_t ram_base, ram_length;
    uint8_t *ram;
    /* one bit per ram page, set for pages that hold translated code */
    const uint64_t *code_pages;
    /* per access kind, the bank for the current privilege: tag, physical page and host pointer of each entry */
    uint32_t *tags[3];
    uint32_t *pages[3];
    void **hosts[3];
    /* refills that left a usable entry, and refills that did not */
    uint64_t refilled, declined;
};

/* walks the page tables for `address` and `access` (BRIGHTON_TLB_*), and when the walk succeeds writes the tag, page and
   host pointer of the entry in the same way the interpreter's own refill does. returns 1 when the entry can be used by
   translated code for this access (plain ram, and for a write not a page of translated code; for an execute any
   successful walk), 0 when it cannot and the interpreter has to take the access (a fault, a device, a code page) */
uint32_t brighton_tlb_refill(struct brighton_tlb *tlb, uint32_t address, uint32_t access);

/* size of the block and the offset of each field in the rust mirror: size, then ttbr0, entries, ram, code_pages, tags,
   pages, hosts, refilled */
void brighton_tlb_layout(uint32_t *values, uint32_t capacity);

struct brighton_compile_config {
    const uint8_t *page;
    uint32_t page_length, virtual_address, thumb;
    uint32_t dispatch, dispatch_link, exit, interpret;
    /* sorted ascending, the compiler searches them for every instruction */
    const uint32_t *stops;
    uint32_t stop_count;
    const uint32_t *refills;
    uint32_t refill_count;
};

/* kind 0 is a branch to a runtime word, kind 1 relocates a link-slot movz/movk pair */
struct brighton_relocation { uint32_t kind, index, target; };

struct brighton_compile_output {
    uint32_t *words;
    uint32_t word_capacity;
    struct brighton_relocation *relocations;
    uint32_t relocation_capacity;
    uint32_t *links;
    uint32_t link_capacity;
    uint32_t *successors;
    uint32_t successor_capacity;
    uint32_t word_count, relocation_count, link_count, successor_count, instructions;
};

/* returns 1 with a whole relocatable block, 0 for unsupported instructions or insufficient output capacity */
uint32_t brighton_compile_block(const struct brighton_compile_config *config, struct brighton_compile_output *output);

/* common instructions run on raw dbt context state, faults/devices/bank changes use the configured swift fallback */
uint32_t brighton_interpret_in_place(void *context, uint32_t expected_next);
/* returns 2 without architectural effects when the instruction is not handled by rust */
uint32_t brighton_interpret_try(void *context, uint32_t expected_next);
/* caller-owned, zeroed once and aligned to 64 bytes */
uint32_t brighton_interpreter_cache_size(void);
#if defined(_WIN32) && (defined(_M_X64) || defined(__x86_64__))
/* Optional per-CPU x64 code arena, with separate RX and RW views. Initialize
   once, then reset between batches whenever the breakpoint filter changes. */
uint32_t brighton_x64_init(void *cache, void *rx, void *rw, size_t length,
                           void (*invalidate)(void *, void *, size_t));
void brighton_x64_reset(void *cache);
/* Instructions, entries, translations, bytes in use, code mismatches, resets and reused segments. */
void brighton_x64_statistics(const void *cache, uint64_t counters[6]);
#endif
/* The caller has checked the initial PC. Stop before the next breakpoint, a device deadline, a change of
   address space or an instruction for Swift (exitDeopt). The filter is two consecutive 32768-bit maps,
   indexed by (PC >> 1) & 32767 and (PC >> 12) & 32767. A possible stop has both bits set.
   Counter reads at timer_base (0 disables) see the virtual instruction count / instructions_per_tick. */
uint32_t brighton_interpret_loop(void *context, uint32_t units, const uint64_t *filter, void *cache,
                                 uint64_t virtual_time, uint32_t timer_base, uint32_t instructions_per_tick);

#endif
