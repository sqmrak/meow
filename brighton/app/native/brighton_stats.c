#define _POSIX_C_SOURCE 200809L
#include "brighton_stats.h"
#include "../../core/host/brighton_host_threads.h"
#include <stdio.h>
#include <string.h>
#include <time.h>

int brighton_stats_active;

static uint64_t counters[BRIGHTON_STAT_COUNT];
static uint64_t slot_calls[BRIGHTON_STATS_SLOTS], slot_nanoseconds[BRIGHTON_STATS_SLOTS], slot_failed[BRIGHTON_STATS_SLOTS];
static int32_t slot_result[BRIGHTON_STATS_SLOTS];
static uint64_t gap_last[BRIGHTON_GAP_SERIES];

#define FAILURE_LIMIT 32
static struct { uint32_t slot, count; int32_t result; uint32_t words[6]; uint64_t call; } failures[FAILURE_LIMIT];
static unsigned failure_count;
static brighton_mutex failure_lock = BRIGHTON_MUTEX_INITIALIZER;

static const char *const slot_names[BRIGHTON_STATS_SLOTS] = {
#include "brighton_ios_gl_names.inc"
};

static void reset(void) {
    for (size_t index = 0; index < BRIGHTON_STAT_COUNT; index++) __atomic_store_n(&counters[index], 0, __ATOMIC_RELAXED);
    for (size_t slot = 0; slot < BRIGHTON_STATS_SLOTS; slot++) {
        __atomic_store_n(&slot_calls[slot], 0, __ATOMIC_RELAXED);
        __atomic_store_n(&slot_nanoseconds[slot], 0, __ATOMIC_RELAXED);
        __atomic_store_n(&slot_failed[slot], 0, __ATOMIC_RELAXED);
        __atomic_store_n(&slot_result[slot], 0, __ATOMIC_RELAXED);
    }
    for (size_t series = 0; series < BRIGHTON_GAP_SERIES; series++) __atomic_store_n(&gap_last[series], 0, __ATOMIC_RELAXED);
    brighton_mutex_lock(&failure_lock);
    failure_count = 0;
    brighton_mutex_unlock(&failure_lock);
}

void brighton_stats_enable(int enabled) {
    if (enabled && !brighton_stats_on()) reset();
    __atomic_store_n(&brighton_stats_active, enabled ? 1 : 0, __ATOMIC_RELAXED);
}

uint64_t brighton_stats_now(void) {
#ifdef _WIN32
    LARGE_INTEGER ticks, rate;
    if (!QueryPerformanceCounter(&ticks) || !QueryPerformanceFrequency(&rate)) return 0;
    uint64_t time = (uint64_t)ticks.QuadPart, frequency = (uint64_t)rate.QuadPart;
    return time / frequency * UINT64_C(1000000000) +
        time % frequency * UINT64_C(1000000000) / frequency;
#else
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 0;
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
#endif
}

void brighton_stats_add(enum brighton_stat stat, uint64_t value) {
    if (stat < BRIGHTON_STAT_COUNT) __atomic_fetch_add(&counters[stat], value, __ATOMIC_RELAXED);
}

void brighton_stats_max(enum brighton_stat stat, uint64_t value) {
    if (stat >= BRIGHTON_STAT_COUNT) return;
    uint64_t seen = __atomic_load_n(&counters[stat], __ATOMIC_RELAXED);
    while (value > seen && !__atomic_compare_exchange_n(&counters[stat], &seen, value, 1, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

void brighton_stats_set(enum brighton_stat stat, uint64_t value) {
    if (stat >= BRIGHTON_STAT_COUNT) return;
    __atomic_store_n(&counters[stat], value, __ATOMIC_RELAXED);
}

void brighton_stats_call(uint32_t slot, uint64_t nanoseconds, int32_t result) {
    if (slot >= BRIGHTON_STATS_SLOTS) return;
    __atomic_fetch_add(&slot_calls[slot], 1, __ATOMIC_RELAXED);
    __atomic_fetch_add(&slot_nanoseconds[slot], nanoseconds, __ATOMIC_RELAXED);
    __atomic_fetch_add(&counters[BRIGHTON_STAT_GL_CALLS], 1, __ATOMIC_RELAXED);
    __atomic_fetch_add(&counters[BRIGHTON_STAT_GL_NANOSECONDS], nanoseconds, __ATOMIC_RELAXED);
    if (result < 0) {
        __atomic_fetch_add(&slot_failed[slot], 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&counters[BRIGHTON_STAT_GL_FAILED], 1, __ATOMIC_RELAXED);
        __atomic_store_n(&slot_result[slot], result, __ATOMIC_RELAXED);
        /* -8 is BRIGHTON_GL_UNSUPPORTED in brighton_ios_gl.h */
        if (result == -8) __atomic_fetch_add(&counters[BRIGHTON_STAT_GL_UNSUPPORTED], 1, __ATOMIC_RELAXED);
    }
}

void brighton_stats_gap(enum brighton_gap_series series) {
    if (series >= BRIGHTON_GAP_SERIES || !brighton_stats_on()) return;
    static const enum brighton_stat first[BRIGHTON_GAP_SERIES] = {BRIGHTON_STAT_SWAP_GAP_A, BRIGHTON_STAT_COMPOSITOR_GAP_A, BRIGHTON_STAT_GAME_GAP_A};
    uint64_t now = brighton_stats_now();
    uint64_t before = __atomic_exchange_n(&gap_last[series], now, __ATOMIC_RELAXED);
    if (!before) return;
    uint64_t gap = now - before;
    unsigned bucket = gap < 12000000u ? 0 : gap < 20000000u ? 1 : gap < 40000000u ? 2 : gap < 100000000u ? 3 : 4;
    __atomic_fetch_add(&counters[first[series] + bucket], 1, __ATOMIC_RELAXED);
}

void brighton_stats_failure(uint32_t slot, int32_t result, const uint32_t *words, size_t count) {
    uint64_t call = __atomic_load_n(&counters[BRIGHTON_STAT_GL_CALLS], __ATOMIC_RELAXED);
    brighton_mutex_lock(&failure_lock);
    unsigned known = 0;
    for (unsigned index = 0; index < failure_count; index++) if (failures[index].slot == slot && failures[index].result == result) known = 1;
    if (!known && failure_count < FAILURE_LIMIT) {
        failures[failure_count].slot = slot;
        failures[failure_count].result = result;
        failures[failure_count].call = call;
        failures[failure_count].count = count > 6 ? 6 : (uint32_t)count;
        memset(failures[failure_count].words, 0, sizeof(failures[failure_count].words));
        if (words) memcpy(failures[failure_count].words, words, failures[failure_count].count * sizeof(uint32_t));
        failure_count++;
    }
    brighton_mutex_unlock(&failure_lock);
}

/* the names of the BRIGHTON_GL_ statuses of brighton_ios_gl.h, which this file does not include */
static const char *failure_name(int32_t result) {
    static const char *const names[] = {"argument", "stale", "capacity", "thread", "busy", "egl", "gpu", "unsupported", "ios memory"};
    return result <= -1 && result >= -9 ? names[-result - 1] : "unknown";
}

size_t brighton_stats_failure_table(char *text, size_t capacity) {
    if (!text || !capacity) return 0;
    size_t used = 0;
    text[0] = 0;
    brighton_mutex_lock(&failure_lock);
    for (unsigned index = 0; index < failure_count; index++) {
        const char *name = failures[index].slot < BRIGHTON_STATS_SLOTS ? slot_names[failures[index].slot] : NULL;
        int written = snprintf(text + used, capacity - used, "call %llu\t%s (%u)\t%s\t",
            (unsigned long long)failures[index].call, name ? name : "?", failures[index].slot, failure_name(failures[index].result));
        if (written < 0 || (size_t)written >= capacity - used) break;
        used += (size_t)written;
        for (uint32_t word = 0; word < failures[index].count; word++) {
            written = snprintf(text + used, capacity - used, word ? " %08x" : "%08x", failures[index].words[word]);
            if (written < 0 || (size_t)written >= capacity - used) break;
            used += (size_t)written;
        }
        if (used + 2 > capacity) break;
        text[used++] = '\n';
        text[used] = 0;
    }
    brighton_mutex_unlock(&failure_lock);
    /* a row that did not fit left its start in the buffer */
    text[used] = 0;
    return used;
}

void brighton_stats_ios_error(uint32_t error) {
    /* 0x500 to 0x506 are the enums of GLES 2, anything else lands on the last of the eight */
    unsigned index = error >= 0x500 && error < 0x507 ? error - 0x500 : 7;
    __atomic_fetch_add(&counters[BRIGHTON_STAT_IOS_ERROR_BASE + index], 1, __ATOMIC_RELAXED);
}

void brighton_stats_context(int delta) {
    if (delta > 0) {
        __atomic_fetch_add(&counters[BRIGHTON_STAT_CONTEXTS_CREATED], 1, __ATOMIC_RELAXED);
        uint64_t live = __atomic_add_fetch(&counters[BRIGHTON_STAT_CONTEXTS_LIVE], 1, __ATOMIC_RELAXED);
        brighton_stats_max(BRIGHTON_STAT_CONTEXTS_PEAK, live);
    } else if (delta < 0 && __atomic_load_n(&counters[BRIGHTON_STAT_CONTEXTS_LIVE], __ATOMIC_RELAXED) > 0) {
        __atomic_fetch_sub(&counters[BRIGHTON_STAT_CONTEXTS_LIVE], 1, __ATOMIC_RELAXED);
    }
}

static const struct { const char *name; int level; } descriptions[BRIGHTON_STAT_COUNT] = {
#define BRIGHTON_STAT_DESCRIBE(id, name, level) {name, level},
    BRIGHTON_STATS_LIST(BRIGHTON_STAT_DESCRIBE)
#undef BRIGHTON_STAT_DESCRIBE
};

size_t brighton_stats_count(void) { return BRIGHTON_STAT_COUNT; }
const char *brighton_stats_name(size_t index) { return index < BRIGHTON_STAT_COUNT ? descriptions[index].name : NULL; }
int brighton_stats_level(size_t index) { return index < BRIGHTON_STAT_COUNT ? descriptions[index].level : -1; }

size_t brighton_stats_read(uint64_t *values, size_t count) {
    if (!values) return 0;
    size_t copied = count < BRIGHTON_STAT_COUNT ? count : BRIGHTON_STAT_COUNT;
    for (size_t index = 0; index < copied; index++) values[index] = __atomic_load_n(&counters[index], __ATOMIC_RELAXED);
    return copied;
}

void brighton_stats_read_slots(uint64_t *calls, uint64_t *nanoseconds, uint64_t *failed, int32_t *result) {
    for (size_t slot = 0; slot < BRIGHTON_STATS_SLOTS; slot++) {
        if (calls) calls[slot] = __atomic_load_n(&slot_calls[slot], __ATOMIC_RELAXED);
        if (nanoseconds) nanoseconds[slot] = __atomic_load_n(&slot_nanoseconds[slot], __ATOMIC_RELAXED);
        if (failed) failed[slot] = __atomic_load_n(&slot_failed[slot], __ATOMIC_RELAXED);
        if (result) result[slot] = __atomic_load_n(&slot_result[slot], __ATOMIC_RELAXED);
    }
}

const char *brighton_stats_slot_name(uint32_t slot) { return slot < BRIGHTON_STATS_SLOTS ? slot_names[slot] : NULL; }
