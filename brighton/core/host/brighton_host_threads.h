#ifndef BRIGHTON_HOST_THREADS_H
#define BRIGHTON_HOST_THREADS_H

#include <stdint.h>

typedef void *(*brighton_thread_entry)(void *);

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN 1
#endif
#include <windows.h>
#include <process.h>
#include <stdlib.h>

typedef SRWLOCK brighton_mutex;
typedef DWORD brighton_thread_id;
typedef HANDLE brighton_host_thread;
typedef INIT_ONCE brighton_host_once;
#define BRIGHTON_MUTEX_INITIALIZER SRWLOCK_INIT
#define BRIGHTON_ONCE_INITIALIZER INIT_ONCE_STATIC_INIT

static inline int brighton_mutex_init(brighton_mutex *lock) { InitializeSRWLock(lock); return 0; }
static inline void brighton_mutex_destroy(brighton_mutex *lock) { (void)lock; }
static inline void brighton_mutex_lock(brighton_mutex *lock) { AcquireSRWLockExclusive(lock); }
static inline void brighton_mutex_unlock(brighton_mutex *lock) { ReleaseSRWLockExclusive(lock); }
static inline brighton_thread_id brighton_thread_current(void) { return GetCurrentThreadId(); }
static inline int brighton_thread_equal(brighton_thread_id left, brighton_thread_id right) { return left == right; }

struct brighton_thread_start {
    brighton_thread_entry entry;
    void *argument;
};

static unsigned __stdcall brighton_thread_trampoline(void *argument) {
    struct brighton_thread_start start = *(struct brighton_thread_start *)argument;
    free(argument);
    start.entry(start.argument);
    return 0;
}

static inline int brighton_host_thread_start(brighton_host_thread *handle, brighton_thread_entry entry,
                                             void *argument) {
    struct brighton_thread_start *start = malloc(sizeof(*start));
    if (!start) return -1;
    *start = (struct brighton_thread_start){entry, argument};
    uintptr_t thread = _beginthreadex(NULL, 0, brighton_thread_trampoline, start, 0, NULL);
    if (!thread) {
        free(start);
        return -1;
    }
    if (handle) *handle = (HANDLE)thread;
    else CloseHandle((HANDLE)thread);
    return 0;
}

static inline void brighton_host_thread_join(brighton_host_thread thread) {
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
}

static BOOL CALLBACK brighton_once_trampoline(PINIT_ONCE once, PVOID argument, PVOID *context) {
    (void)once;
    (void)context;
    (*(void (**)(void))argument)();
    return TRUE;
}

static inline void brighton_host_call_once(brighton_host_once *once, void (*entry)(void)) {
    InitOnceExecuteOnce(once, brighton_once_trampoline, &entry, NULL);
}

#else
#include <pthread.h>

typedef pthread_mutex_t brighton_mutex;
typedef pthread_t brighton_thread_id;
typedef pthread_t brighton_host_thread;
typedef pthread_once_t brighton_host_once;
#define BRIGHTON_MUTEX_INITIALIZER PTHREAD_MUTEX_INITIALIZER
#define BRIGHTON_ONCE_INITIALIZER PTHREAD_ONCE_INIT

static inline int brighton_mutex_init(brighton_mutex *lock) { return pthread_mutex_init(lock, NULL); }
static inline void brighton_mutex_destroy(brighton_mutex *lock) { pthread_mutex_destroy(lock); }
static inline void brighton_mutex_lock(brighton_mutex *lock) { pthread_mutex_lock(lock); }
static inline void brighton_mutex_unlock(brighton_mutex *lock) { pthread_mutex_unlock(lock); }
static inline brighton_thread_id brighton_thread_current(void) { return pthread_self(); }
static inline int brighton_thread_equal(brighton_thread_id left, brighton_thread_id right) { return pthread_equal(left, right); }

static inline int brighton_host_thread_start(brighton_host_thread *handle, brighton_thread_entry entry,
                                             void *argument) {
    if (handle) return pthread_create(handle, NULL, entry, argument);
    pthread_attr_t attributes;
    int status = pthread_attr_init(&attributes);
    if (status) return status;
    status = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t thread;
    if (!status) status = pthread_create(&thread, &attributes, entry, argument);
    pthread_attr_destroy(&attributes);
    return status;
}

static inline void brighton_host_thread_join(brighton_host_thread thread) { pthread_join(thread, NULL); }
static inline void brighton_host_call_once(brighton_host_once *once, void (*entry)(void)) { pthread_once(once, entry); }
#endif

#endif
