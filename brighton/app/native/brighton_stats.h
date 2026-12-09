#ifndef BRIGHTON_STATS_H
#define BRIGHTON_STATS_H

#include <stddef.h>
#include <stdint.h>

/* counters of the ios GL driver and the display, collected while the developer option "collect data" is on.
   the emulation thread, the display thread and the java sampler all touch them, every access is a relaxed
   atomic. a disabled collector costs one relaxed load per call site */
#define BRIGHTON_STATS_SLOTS 914

/* how long a series of frames waits between one frame and the next, in five counters: under 12 ms, up to 20, 40 and 100 ms,
   and longer. an even 60 frames a second sits in the second one, bursts and stalls show in the others */
#define BRIGHTON_GAP_STATS(X, ID, NAME) \
    X(ID##_A, NAME "_lt12ms", 0) X(ID##_B, NAME "_12_20ms", 0) X(ID##_C, NAME "_20_40ms", 0) \
    X(ID##_D, NAME "_40_100ms", 0) X(ID##_E, NAME "_gt100ms", 0)

/* one line per counter: id, name, kind. a total only grows, a level is a value at the moment of reading. the names are
   what the report and the csv show, adding a line here is all a new counter needs */
#define BRIGHTON_STATS_LIST(X) \
    X(GL_CALLS, "gl.calls", 0) X(GL_NANOSECONDS, "gl.ns", 0) X(GL_LOCK_WAIT_NANOSECONDS, "gl.lock_wait_ns", 0) \
    X(GL_FAILED, "gl.failed", 0) X(GL_UNSUPPORTED, "gl.unsupported", 0) \
    X(IOS_ERROR_INVALID_ENUM, "gl.ios_error.invalid_enum", 0) X(IOS_ERROR_INVALID_VALUE, "gl.ios_error.invalid_value", 0) \
    X(IOS_ERROR_INVALID_OPERATION, "gl.ios_error.invalid_operation", 0) X(IOS_ERROR_STACK_OVERFLOW, "gl.ios_error.stack_overflow", 0) \
    X(IOS_ERROR_STACK_UNDERFLOW, "gl.ios_error.stack_underflow", 0) X(IOS_ERROR_OUT_OF_MEMORY, "gl.ios_error.out_of_memory", 0) \
    X(IOS_ERROR_INVALID_FRAMEBUFFER_OPERATION, "gl.ios_error.invalid_framebuffer_operation", 0) X(IOS_ERROR_OTHER, "gl.ios_error.other", 0) \
    X(CONTEXTS_CREATED, "gl.contexts_created", 0) X(CONTEXTS_LIVE, "gl.contexts_live", 1) X(CONTEXTS_PEAK, "gl.contexts_peak", 1) \
    X(SURFACE_PRESENTS, "gl.surface_presents", 0) X(SURFACE_PRESENT_NANOSECONDS, "gl.surface_present_ns", 0) \
    X(DRAWABLE_ATTACHES, "gl.drawable_attaches", 0) X(DRAWABLE_PRESENTS, "gl.drawable_presents", 0) \
    X(DRAWABLE_PRESENT_NANOSECONDS, "gl.drawable_present_ns", 0) \
    X(IMAGE_BINDS, "gl.image_binds", 0) X(IMAGES_CREATED, "gl.images_created", 0) \
    X(IMAGE_UPLOADS, "gl.image_uploads", 0) X(IMAGE_UPLOAD_BYTES, "gl.image_upload_bytes", 0) X(IMAGE_UPLOAD_NANOSECONDS, "gl.image_upload_ns", 0) \
    X(IMAGE_READS, "gl.image_reads", 0) X(IMAGE_READ_NANOSECONDS, "gl.image_read_ns", 0) \
    X(IMAGE_PRESENTS, "gl.image_presents", 0) X(IMAGE_PRESENT_NANOSECONDS, "gl.image_present_ns", 0) \
    X(ACQUIRED, "gl.acquired", 0) X(ACQUIRE_BUSY, "gl.acquire_busy", 0) X(ACQUIRE_STALE, "gl.acquire_stale", 0) \
    X(DISPLAY_DRAWS, "display.draws", 0) X(DISPLAY_DRAW_NANOSECONDS, "display.draw_ns", 0) \
    X(DISPLAY_SWAPS, "display.swaps", 0) X(DISPLAY_SWAP_NANOSECONDS, "display.swap_ns", 0) X(DISPLAY_SWAP_MAX_NANOSECONDS, "display.swap_max_ns", 1) \
    X(DISPLAY_CPU_FRAMES, "display.cpu_frames", 0) X(DISPLAY_IDENTICAL, "display.identical", 0) X(DISPLAY_FAILED, "display.failed", 0) \
    X(CLIENT_SCRATCH_GROWS, "gl.client_scratch_grows", 0) X(CLIENT_DIRECT_BYTES, "gl.client_direct_bytes", 0) \
    X(CLIENT_COPY_BYTES, "gl.client_copy_bytes", 0) X(CLIENT_COPY_NANOSECONDS, "gl.client_copy_ns", 0) \
    X(PRESENT_STATE_NANOSECONDS, "gl.present_state_ns", 0) X(PRESENT_BLIT_NANOSECONDS, "gl.present_blit_ns", 0) \
    X(CLIENT_POINTED_DRAWS, "gl.client_pointed_draws", 0) X(CLIENT_UPLOADED_DRAWS, "gl.client_uploaded_draws", 0) \
    X(VAO_SWITCHES, "gl.vao_switches", 0) \
    X(FINISH_DEFERRED, "gl.finish_deferred", 0) X(FINISH_OBSERVED, "gl.finish_observed", 0) \
    X(FINISH_WAIT_NANOSECONDS, "gl.finish_wait_ns", 0) \
    X(SHADOW_BUFFERS, "gl.shadow_buffers", 1) X(SHADOW_BYTES, "gl.shadow_bytes", 1) X(SHADOW_PEAK_BUFFERS, "gl.shadow_peak_buffers", 1) \
    X(SHADOW_EVICTIONS, "gl.shadow_evictions", 0) X(SHADOW_DROPS, "gl.shadow_drops", 0) X(SHADOW_REFUSED_DRAWS, "gl.shadow_refused_draws", 0) \
    X(INDEX_RANGE_HITS, "gl.index_range_hits", 0) X(INDEX_SCAN_BYTES, "gl.index_scan_bytes", 0) \
    X(FIXED_UNIFORM_GROUPS, "gl.fixed_uniform_groups", 0) \
    X(DISPLAY_LOCK_WAIT_NANOSECONDS, "gl.display_lock_wait_ns", 0) X(DISPLAY_LOCK_WAIT_MAX_NANOSECONDS, "gl.display_lock_wait_max_ns", 1) \
    X(DISPLAY_LOCK_HOLD_NANOSECONDS, "gl.display_lock_hold_ns", 0) \
    X(FINISH_WAIT_MAX_NANOSECONDS, "gl.finish_wait_max_ns", 1) X(FINISH_SERVER_WAITS, "gl.finish_server_waits", 0) \
    BRIGHTON_GAP_STATS(X, SWAP_GAP, "display.swap_gap") \
    BRIGHTON_GAP_STATS(X, COMPOSITOR_GAP, "gl.compositor_gap") \
    BRIGHTON_GAP_STATS(X, GAME_GAP, "gl.game_gap")

enum brighton_stat {
#define BRIGHTON_STAT_ENUM(id, name, level) BRIGHTON_STAT_##id,
    BRIGHTON_STATS_LIST(BRIGHTON_STAT_ENUM)
#undef BRIGHTON_STAT_ENUM
    BRIGHTON_STAT_COUNT
};
/* the first of the eight GL errors the ios reads back, GL_INVALID_ENUM (0x500), the others follow in the order of their enums */
#define BRIGHTON_STAT_IOS_ERROR_BASE BRIGHTON_STAT_IOS_ERROR_INVALID_ENUM

extern int brighton_stats_active;

static inline int brighton_stats_on(void) { return __atomic_load_n(&brighton_stats_active, __ATOMIC_RELAXED); }
/* turning it on zeroes every counter */
void brighton_stats_enable(int enabled);
uint64_t brighton_stats_now(void);
void brighton_stats_add(enum brighton_stat stat, uint64_t value);
void brighton_stats_max(enum brighton_stat stat, uint64_t value);
/* a level takes the value as it is now */
void brighton_stats_set(enum brighton_stat stat, uint64_t value);
/* one dispatch of a slot: host time inside the driver and its result, a negative result counts as failed */
void brighton_stats_call(uint32_t slot, uint64_t nanoseconds, int32_t result);
/* an error the ios will read: a GL enum, anything outside 0x500 to 0x507 is dropped */
void brighton_stats_ios_error(uint32_t error);
enum brighton_gap_series { BRIGHTON_GAP_SWAP, BRIGHTON_GAP_COMPOSITOR, BRIGHTON_GAP_GAME, BRIGHTON_GAP_SERIES };
/* a frame of the series is shown or presented now: the time since the previous one is counted in its bucket */
void brighton_stats_gap(enum brighton_gap_series series);
/* the first calls that failed, one per slot and result, with their arguments: the table of "slot, result, words" rows
   as text for the report, empty when none failed */
size_t brighton_stats_failure_table(char *text, size_t capacity);
void brighton_stats_failure(uint32_t slot, int32_t result, const uint32_t *words, size_t count);
/* a live count that goes down as well as up, the peak is kept */
void brighton_stats_context(int delta);

size_t brighton_stats_count(void);
const char *brighton_stats_name(size_t index);
/* 1 for a level, 0 for a total, -1 for an index out of range */
int brighton_stats_level(size_t index);
/* copies min(count, BRIGHTON_STAT_COUNT) counters, returns how many */
size_t brighton_stats_read(uint64_t *values, size_t count);
/* per slot totals, each array BRIGHTON_STATS_SLOTS long; result holds the last failing result of the slot */
void brighton_stats_read_slots(uint64_t *calls, uint64_t *nanoseconds, uint64_t *failed, int32_t *result);
/* the name of an ios dispatch slot, NULL when the audit knows none */
const char *brighton_stats_slot_name(uint32_t slot);

#endif
