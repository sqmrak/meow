#ifndef BRIGHTON_JIT_H
#define BRIGHTON_JIT_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

/// How `brighton_jit_allocate` got its memory, for the log
typedef enum {
    BrightonJITModeNone = 0,
    /// one read-write-execute `MAP_JIT` mapping (a debugger attached on
    /// iOS before TXM)
    BrightonJITModeRWX = 1,
    /* separate rw and rx aliases, prepared by the ios debugger or linux memfd */
    BrightonJITModeDualMapped = 2,
} BrightonJITMode;

/// Whether a debugger has attached (CS_DEBUGGED), which is what lets iOS
/// hand out memory that can be both written and run
#if defined(__APPLE__)
bool brighton_jit_debugger_attached(void);
#endif

/* returns the execute address and stores the write alias, null on failure
   ios callers reuse one region because repeated debugger requests can fail */
void *brighton_jit_allocate(size_t size, void **writable, BrightonJITMode *mode);

/* keep write and execute aliases coherent before running translated code */
void brighton_jit_invalidate(void *executable, void *writable, size_t length);
int brighton_jit_release(void *executable, void *writable, size_t size);

/* a word one thread sets and another reads without a lock: acquire and release, nothing more */
static inline int32_t brighton_flag_load(const int32_t *flag) { return __atomic_load_n(flag, __ATOMIC_ACQUIRE); }
static inline void brighton_flag_store(int32_t *flag, int32_t value) { __atomic_store_n(flag, value, __ATOMIC_RELEASE); }

/* installed before emulation starts, each callback runs on the emulation thread */
typedef void *(*BrightonThreadBegin)(int32_t tid, int64_t target_ns);
typedef void (*BrightonThreadWork)(void *state, int64_t actual_ns, int64_t target_ns);
typedef void (*BrightonThreadEnd)(void *state);
void brighton_thread_set_hooks(BrightonThreadBegin begin, BrightonThreadWork work,
                              BrightonThreadEnd pause, BrightonThreadEnd end);
void *brighton_thread_begin(int64_t target_ns, char *diagnostic, size_t capacity);
void brighton_thread_work(void *state, int64_t actual_ns, int64_t target_ns);
void brighton_thread_pause(void *state);
void brighton_thread_end(void *state);

/* separates little cpus only at a clear capacity gap, otherwise keeps every allowed cpu */
size_t brighton_thread_select_cpus(const uint8_t *allowed, const uint32_t *capacities,
                                  uint8_t *selected, size_t count);

#endif
