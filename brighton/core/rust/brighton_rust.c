#include "brighton_rust.h"
#include <stddef.h>

/* the rust side mirrors this block; if one changes the other must, and `brighton_tlb_layout` reports the rust offsets to the tests */
_Static_assert(offsetof(struct brighton_tlb, ttbr0) == 0, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, entries) == 24, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, ram) == 40, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, code_pages) == 48, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, tags) == 56, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, pages) == 80, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, hosts) == 104, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, refilled) == 128, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, all_tags) == 144, "tlb layout");
_Static_assert(offsetof(struct brighton_tlb, faults) == 160, "tlb layout");
_Static_assert(sizeof(struct brighton_tlb) == 184, "tlb layout");
