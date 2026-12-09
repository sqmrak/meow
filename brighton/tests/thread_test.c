#include "brighton_jit.h"
#include <assert.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

static int begins, reports, pauses, ends;
static int state;
static void *begin(int32_t tid, int64_t target) {
    assert(tid >= 0 && target == 16666666);
#if defined(__linux__)
    assert(tid > 0);
#endif
    begins++;
    return &state;
}
static void work(void *opaque, int64_t actual, int64_t target) {
    assert(opaque == &state && actual == 9000000 && target == 33333333);
    reports++;
}
static void pause_work(void *opaque) { assert(opaque == &state); pauses++; }
static void end(void *opaque) { assert(opaque == &state); ends++; }

int main(void) {
    uint8_t allowed[] = {1, 1, 1, 1, 1, 1, 1, 1}, selected[8];
    uint32_t capacities[] = {300, 300, 300, 300, 800, 800, 1024, 1024};
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 4);
    for (int i = 0; i < 8; i++) assert(selected[i] == (i >= 4));
    allowed[6] = allowed[7] = 0;
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 2);
    assert(selected[4] && selected[5] && !selected[6] && !selected[7]);
    allowed[4] = allowed[5] = 0;
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 4);
    memset(capacities, 0, sizeof(capacities));
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 0);
    for (int i = 0; i < 8; i++) assert(!selected[i]);
    capacities[0] = UINT32_MAX;
    capacities[1] = UINT32_MAX - 1;
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 2);
    memset(allowed, 0, sizeof(allowed));
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 8) == 0);
    assert(brighton_thread_select_cpus(NULL, capacities, selected, 8) == 0);
    assert(brighton_thread_select_cpus(allowed, capacities, selected, 0) == 0);
    uint8_t phone_allowed[] = {1, 1, 1, 1, 1, 1, 1, 1};
    uint32_t phone_capacities[] = {765, 765, 765, 765, 765, 765, 1024, 1024};
    assert(brighton_thread_select_cpus(phone_allowed, phone_capacities, selected, 8) == 8);
    for (int i = 0; i < 8; i++) assert(selected[i]);

    brighton_thread_set_hooks(begin, work, pause_work, end);
    char diagnostic[256] = "old";
    assert(brighton_thread_begin(0, diagnostic, sizeof(diagnostic)) == NULL);
    assert(!diagnostic[0] && begins == 0);
    void *session = brighton_thread_begin(16666666, diagnostic, sizeof(diagnostic));
    assert(session == &state && begins == 1);
    brighton_thread_work(NULL, 9000000, 33333333);
    brighton_thread_work(session, 0, 33333333);
    brighton_thread_work(session, 9000000, -1);
    assert(reports == 0);
    brighton_thread_work(session, 9000000, 33333333);
    brighton_thread_pause(session);
    brighton_thread_end(session);
    assert(reports == 1 && pauses == 1 && ends == 1);
    brighton_thread_set_hooks(NULL, NULL, NULL, NULL);
    assert(brighton_thread_begin(16666666, NULL, 0) == NULL);
    puts("thread capacity selection and work lifecycle passed");
    return 0;
}
