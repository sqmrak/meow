#ifndef BRIGHTON_RUST_H
#define BRIGHTON_RUST_H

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
    /* all six banks of tags (read, write and execute, each privileged then user) and the asids with entries, one bit
       each: what a page invalidation by the rust interpreter clears */
    uint32_t *all_tags;
    uint64_t *used_asids;
    /* dfsr, ifsr, dfar and ifar as the interpreter last left them, for the rust interpreter's reads */
    uint32_t faults[4];
    /* set by the rust interpreter when it invalidated tlb entries, for the engine to forget what it cached */
    uint32_t invalidated;
    /* where the exception vectors are (0 or 0xffff0000), for exceptions the rust interpreter takes */
    uint32_t vectors;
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

/* x86-64 hosts: the runtime stubs and the block compiler of core/rust/src/x64.rs. offsets are bytes from the start of the
   code region, the runtime sits at its start */
struct brighton_x64_layout {
    uint32_t entry, dispatch, dispatch_link, exit, interpret, refill_read, refill_write, refill_execute, length;
};

/* writes the runtime for this host's calling convention, returns its length or 0 when it did not fit */
uint32_t brighton_x64_runtime(uint8_t *bytes, uint32_t capacity, uint32_t tlb_entries, uint32_t table_entries,
                              struct brighton_x64_layout *out);

/* the same contract as brighton_compile_block, with `words` holding x86-64 bytes (word_count of them in 4-byte units):
   a relocation of kind 0 is the rel32 at byte `index` of a jmp or call to runtime byte `target`, one of kind 1 the imm32
   at byte `index` that takes the region byte offset of the link slot at block byte `target`, and link slots are the
   byte offsets of 5-byte jmps */
uint32_t brighton_x64_compile_block(const struct brighton_compile_config *config, struct brighton_compile_output *output);
/* the same, starting with a call of snippet `index` (the context's snippet helper) that stands for the ios code up to `exit` */
uint32_t brighton_x64_compile_snippet_block(const struct brighton_compile_config *config, struct brighton_compile_output *output,
    uint32_t index, uint32_t exit);

/* common instructions run on raw dbt context state, faults/devices/bank changes use the configured swift fallback */
uint32_t brighton_interpret_in_place(void *context, uint32_t expected_next);
/* returns 2 without architectural effects when the instruction is not handled by rust */
uint32_t brighton_interpret_try(void *context, uint32_t expected_next);

#endif
