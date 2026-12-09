#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "brighton_jit.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#if defined(__linux__)
#include <sched.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

static BrightonThreadBegin begin_hook;
static BrightonThreadWork work_hook;
static BrightonThreadEnd pause_hook, end_hook;

void brighton_thread_set_hooks(BrightonThreadBegin begin, BrightonThreadWork work,
                              BrightonThreadEnd pause, BrightonThreadEnd end) {
    begin_hook = begin;
    work_hook = work;
    pause_hook = pause;
    end_hook = end;
}

size_t brighton_thread_select_cpus(const uint8_t *allowed, const uint32_t *capacities,
                                  uint8_t *selected, size_t count) {
    if (!allowed || !capacities || !selected) return 0;
    uint32_t smallest = UINT32_MAX;
    for (size_t i = 0; i < count; i++) {
        if (allowed[i] && capacities[i] && capacities[i] < smallest) smallest = capacities[i];
    }
    uint32_t threshold = smallest, previous = smallest, gap_low = 0, gap_high = 0;
    while (previous != UINT32_MAX) {
        uint32_t next = UINT32_MAX;
        int found = 0;
        for (size_t i = 0; i < count; i++) {
            if (allowed[i] && capacities[i] > previous && (!found || capacities[i] < next)) {
                next = capacities[i];
                found = 1;
            }
        }
        if (!found) break;
        // prime cores alone are not a separate performance class on the galaxy s25
        if ((uint64_t)next * 2 >= (uint64_t)previous * 3 &&
            (!gap_low || (uint64_t)next * gap_low > (uint64_t)gap_high * previous)) {
            gap_low = previous;
            gap_high = next;
            threshold = next;
        }
        previous = next;
    }
    size_t chosen = 0;
    for (size_t i = 0; i < count; i++) {
        selected[i] = allowed[i] && capacities[i] && capacities[i] >= threshold;
        chosen += selected[i] != 0;
    }
    return chosen;
}

#if defined(__ANDROID__)
static void configure_thread(char *diagnostic, size_t capacity) {
    cpu_set_t allowed_mask, selected_mask;
    uint8_t allowed[CPU_SETSIZE] = {0}, selected[CPU_SETSIZE] = {0};
    uint32_t capacities[CPU_SETSIZE] = {0};
    char affinity[128];
    int status = sched_getaffinity(0, sizeof(allowed_mask), &allowed_mask);
    if (status != 0) snprintf(affinity, sizeof(affinity), "affinity unavailable: %s", strerror(errno));
    else {
        int unknown = 0;
        size_t available = 0;
        for (int i = 0; i < CPU_SETSIZE; i++) {
            if (!CPU_ISSET(i, &allowed_mask)) continue;
            allowed[i] = 1;
            available++;
            char path[96];
            snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%d/cpu_capacity", i);
            FILE *file = fopen(path, "r");
            if (!file || fscanf(file, "%u", &capacities[i]) != 1 || !capacities[i]) unknown = 1;
            if (file) fclose(file);
        }
        // partial capacity data could exclude an unknown faster cpu
        size_t chosen = unknown ? 0 : brighton_thread_select_cpus(allowed, capacities, selected, CPU_SETSIZE);
        if (!chosen) snprintf(affinity, sizeof(affinity), "cpu capacity unavailable, keeping %zu allowed cpus", available);
        else {
            CPU_ZERO(&selected_mask);
            for (int i = 0; i < CPU_SETSIZE; i++) if (selected[i]) CPU_SET(i, &selected_mask);
            if (sched_setaffinity(0, sizeof(selected_mask), &selected_mask) != 0)
                snprintf(affinity, sizeof(affinity), "affinity rejected: %s", strerror(errno));
            else snprintf(affinity, sizeof(affinity), "affinity: %zu of %zu allowed cpus", chosen, available);
        }
    }
    errno = 0;
    int priority = getpriority(PRIO_PROCESS, 0), priority_error = errno;
    if (!priority_error && priority > -4 && setpriority(PRIO_PROCESS, 0, -4) != 0) priority_error = errno;
    if (diagnostic && capacity) {
        if (priority_error) snprintf(diagnostic, capacity, "%s; priority unavailable: %s", affinity, strerror(priority_error));
        else snprintf(diagnostic, capacity, "%s; priority: %d", affinity, getpriority(PRIO_PROCESS, 0));
    }
}
#endif

void *brighton_thread_begin(int64_t target_ns, char *diagnostic, size_t capacity) {
    if (diagnostic && capacity) diagnostic[0] = 0;
    if (target_ns <= 0) return NULL;
#if defined(__ANDROID__)
    configure_thread(diagnostic, capacity);
#endif
    int32_t tid = 0;
#if defined(__linux__)
    tid = (int32_t)syscall(SYS_gettid);
#endif
    return begin_hook ? begin_hook(tid, target_ns) : NULL;
}

void brighton_thread_work(void *state, int64_t actual_ns, int64_t target_ns) {
    if (state && work_hook && actual_ns > 0 && target_ns > 0) work_hook(state, actual_ns, target_ns);
}

void brighton_thread_pause(void *state) {
    if (state && pause_hook) pause_hook(state);
}

void brighton_thread_end(void *state) {
    if (state && end_hook) end_hook(state);
}
