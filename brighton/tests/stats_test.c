#define _POSIX_C_SOURCE 200809L
#include "brighton_stats.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static uint64_t counter(enum brighton_stat stat) {
    uint64_t values[BRIGHTON_STAT_COUNT];
    assert(brighton_stats_read(values, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    return values[stat];
}

int main(void) {
    assert(!brighton_stats_on());
    assert(brighton_stats_count() == BRIGHTON_STAT_COUNT);
    uint64_t first = brighton_stats_now(), second = brighton_stats_now();
    assert(first != 0 && second >= first);

    brighton_stats_enable(1);
    assert(brighton_stats_on());
    brighton_stats_call(10, 500, 0);
    brighton_stats_call(10, 700, 0);
    brighton_stats_call(65, 40, -8);
    brighton_stats_call(65, 60, -1);
    brighton_stats_call(BRIGHTON_STATS_SLOTS, 1, 0);
    assert(counter(BRIGHTON_STAT_GL_CALLS) == 4);
    assert(counter(BRIGHTON_STAT_GL_NANOSECONDS) == 1300);
    assert(counter(BRIGHTON_STAT_GL_FAILED) == 2);
    assert(counter(BRIGHTON_STAT_GL_UNSUPPORTED) == 1);

    uint64_t calls[BRIGHTON_STATS_SLOTS], times[BRIGHTON_STATS_SLOTS], failed[BRIGHTON_STATS_SLOTS];
    int32_t results[BRIGHTON_STATS_SLOTS];
    brighton_stats_read_slots(calls, times, failed, results);
    assert(calls[10] == 2 && times[10] == 1200 && failed[10] == 0 && results[10] == 0);
    assert(calls[65] == 2 && times[65] == 100 && failed[65] == 2 && results[65] == -1);
    assert(calls[0] == 0);

    brighton_stats_ios_error(0x500);
    brighton_stats_ios_error(0x502);
    brighton_stats_ios_error(0x502);
    brighton_stats_ios_error(0x4FF);
    brighton_stats_ios_error(0x508);
    assert(counter(BRIGHTON_STAT_IOS_ERROR_BASE) == 1);
    assert(counter(BRIGHTON_STAT_IOS_ERROR_BASE + 2) == 2);
    /* an enum the driver does not know lands on the last of the eight */
    assert(counter(BRIGHTON_STAT_IOS_ERROR_OTHER) == 2 && BRIGHTON_STAT_IOS_ERROR_OTHER == BRIGHTON_STAT_IOS_ERROR_BASE + 7);

    brighton_stats_context(1);
    brighton_stats_context(1);
    brighton_stats_context(-1);
    assert(counter(BRIGHTON_STAT_CONTEXTS_CREATED) == 2);
    assert(counter(BRIGHTON_STAT_CONTEXTS_LIVE) == 1);
    assert(counter(BRIGHTON_STAT_CONTEXTS_PEAK) == 2);
    brighton_stats_context(-1);
    brighton_stats_context(-1);
    assert(counter(BRIGHTON_STAT_CONTEXTS_LIVE) == 0);

    brighton_stats_max(BRIGHTON_STAT_DISPLAY_SWAP_MAX_NANOSECONDS, 30);
    brighton_stats_max(BRIGHTON_STAT_DISPLAY_SWAP_MAX_NANOSECONDS, 10);
    assert(counter(BRIGHTON_STAT_DISPLAY_SWAP_MAX_NANOSECONDS) == 30);
    brighton_stats_add(BRIGHTON_STAT_COUNT, 1);
    uint64_t few[3];
    assert(brighton_stats_read(few, 3) == 3);
    assert(brighton_stats_read(NULL, 3) == 0);

    /* every counter has a distinct dotted name, and levels are the ones that go down */
    for (size_t index = 0; index < BRIGHTON_STAT_COUNT; index++) {
        const char *name = brighton_stats_name(index);
        assert(name && strchr(name, '.') && !strchr(name, ' ') && !strchr(name, '\t') && !strchr(name, '\n'));
        assert(brighton_stats_level(index) == 0 || brighton_stats_level(index) == 1);
        for (size_t other = 0; other < index; other++) assert(strcmp(name, brighton_stats_name(other)) != 0);
    }
    assert(strcmp(brighton_stats_name(BRIGHTON_STAT_GL_CALLS), "gl.calls") == 0);
    assert(brighton_stats_level(BRIGHTON_STAT_CONTEXTS_LIVE) == 1 && brighton_stats_level(BRIGHTON_STAT_GL_CALLS) == 0);
    assert(brighton_stats_name(BRIGHTON_STAT_COUNT) == NULL && brighton_stats_level(BRIGHTON_STAT_COUNT) == -1);

    /* the slot names come from the audit: glClear, glDrawArrays, and nothing for a slot the audit does not know */
    assert(strcmp(brighton_stats_slot_name(10), "glClear") == 0);
    assert(strcmp(brighton_stats_slot_name(65), "glDrawArrays") == 0);
    assert(brighton_stats_slot_name(0) == NULL);
    assert(brighton_stats_slot_name(BRIGHTON_STATS_SLOTS) == NULL);

    /* the first failure of each slot and result is kept with its arguments, a repeat is not */
    char table[1024];
    assert(brighton_stats_failure_table(table, sizeof(table)) == 0 && table[0] == 0);
    const uint32_t words[] = {0x1000, 0x20, 0xDEADBEEF};
    brighton_stats_failure(647, -9, words, 3);
    brighton_stats_failure(647, -9, words, 3);
    brighton_stats_failure(647, -8, NULL, 0);
    size_t used = brighton_stats_failure_table(table, sizeof(table));
    assert(used == strlen(table));
    assert(strstr(table, "glBufferSubData (647)\tios memory\t00001000 00000020 deadbeef\n"));
    assert(strstr(table, "glBufferSubData (647)\tunsupported\t\n"));
    size_t rows = 0;
    for (const char *at = table; (at = strchr(at, '\n')); at++) rows++;
    assert(rows == 2);
    /* a small buffer is cut at a whole row and stays terminated */
    char small[40];
    used = brighton_stats_failure_table(small, sizeof(small));
    assert(used == strlen(small) && used < sizeof(small) && (used == 0 || small[used - 1] == '\n'));

    /* the first frame of a series has no gap, a quick one lands in the first bucket, a slow one in the third or later */
    brighton_stats_gap(BRIGHTON_GAP_GAME);
    brighton_stats_gap(BRIGHTON_GAP_GAME);
    assert(counter(BRIGHTON_STAT_GAME_GAP_A) == 1);
    const struct timespec pause = {0, 30 * 1000 * 1000};
    nanosleep(&pause, NULL);
    brighton_stats_gap(BRIGHTON_GAP_GAME);
    assert(counter(BRIGHTON_STAT_GAME_GAP_A) == 1 && counter(BRIGHTON_STAT_GAME_GAP_B) == 0);
    assert(counter(BRIGHTON_STAT_GAME_GAP_C) + counter(BRIGHTON_STAT_GAME_GAP_D) + counter(BRIGHTON_STAT_GAME_GAP_E) == 1);
    /* the series are counted apart */
    assert(counter(BRIGHTON_STAT_SWAP_GAP_A) + counter(BRIGHTON_STAT_COMPOSITOR_GAP_A) == 0);
    assert(strcmp(brighton_stats_name(BRIGHTON_STAT_GAME_GAP_C), "gl.game_gap_20_40ms") == 0);

    /* turning it off keeps the figures, turning it on again starts from zero */
    brighton_stats_enable(0);
    assert(!brighton_stats_on() && counter(BRIGHTON_STAT_GL_CALLS) == 4);
    brighton_stats_enable(1);
    assert(counter(BRIGHTON_STAT_GL_CALLS) == 0 && counter(BRIGHTON_STAT_IOS_ERROR_BASE + 2) == 0);
    assert(brighton_stats_failure_table(table, sizeof(table)) == 0 && counter(BRIGHTON_STAT_GAME_GAP_A) == 0);
    brighton_stats_read_slots(calls, NULL, NULL, NULL);
    assert(calls[10] == 0);
    puts("gl statistics passed");
    return 0;
}
