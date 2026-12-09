#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "brighton_jit.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <errno.h>
#include <mach/mach.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <libkern/OSCacheControl.h>

#define CS_DEBUGGED 0x10000000
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

bool brighton_jit_debugger_attached(void) {
    unsigned int flags = 0;
    return csops(getpid(), 0, &flags, sizeof(flags)) == 0 && (flags & CS_DEBUGGED) != 0;
}

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR

// StikDebug's JIT26 protocol: `brk #0xf00d` with the command in x16.
// Command 1 prepares [x0, x0 + x1) as executable memory the process may
// fill in (TXM won't let it otherwise); command 0 detaches the debugger
__attribute__((noinline, optnone))
static void jit26_prepare_region(void *address, size_t length) {
    __asm__ volatile("mov x0, %0\n"
                     "mov x1, %1\n"
                     "mov x16, #1\n"
                     "brk #0xf00d\n"
                     :: "r"(address), "r"(length) : "x0", "x1", "x16", "memory");
}

__attribute__((noinline, optnone))
static void jit26_detach(void) {
    __asm__ volatile("mov x16, #0\n"
                     "brk #0xf00d\n"
                     ::: "x16", "memory");
}

// if nothing services the breakpoint (no debugger, or one without the
// script), it arrives as SIGTRAP; this turns that into a failed request
// instead of a crash
static sigjmp_buf trap_jump;

static void on_trap(int signal) {
    (void)signal;
    siglongjmp(trap_jump, 1);
}

static bool guarded(void (*body)(void *, size_t), void *address, size_t length) {
    struct sigaction handler, previous;
    memset(&handler, 0, sizeof(handler));
    handler.sa_handler = on_trap;
    sigemptyset(&handler.sa_mask);
    sigaction(SIGTRAP, &handler, &previous);
    bool ok = false;
    if (sigsetjmp(trap_jump, 1) == 0) {
        body(address, length);
        ok = true;
    }
    sigaction(SIGTRAP, &previous, NULL);
    return ok;
}

static void detach_body(void *address, size_t length) {
    (void)address;
    (void)length;
    jit26_detach();
}

#endif

void *brighton_jit_allocate(size_t size, void **writable, BrightonJITMode *mode) {
    *writable = NULL;
    *mode = BrightonJITModeNone;

    void *rwx = mmap(NULL, size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (rwx != MAP_FAILED) {
        *writable = rwx;
        *mode = BrightonJITModeRWX;
        fprintf(stderr, "[brighton-jit] RWX MAP_JIT region at %p, %zu bytes\n", rwx, size);
        return rwx;
    }
    fprintf(stderr, "[brighton-jit] RWX MAP_JIT refused (errno %d)\n", errno);

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    if (!brighton_jit_debugger_attached()) {
        fprintf(stderr, "[brighton-jit] no debugger attached; no JIT\n");
        return NULL;
    }
    void *executable = mmap(NULL, size, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (executable == MAP_FAILED) {
        fprintf(stderr, "[brighton-jit] RX region refused (errno %d)\n", errno);
        return NULL;
    }
    if (!guarded(jit26_prepare_region, executable, size)) {
        fprintf(stderr, "[brighton-jit] the debugger didn't prepare the region (no JIT26 script?)\n");
        munmap(executable, size);
        return NULL;
    }
    guarded(detach_body, NULL, 0);

    vm_address_t alias = 0;
    vm_prot_t current = 0, maximum = 0;
    kern_return_t result = vm_remap(mach_task_self(), &alias, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                                    (vm_address_t)executable, false, &current, &maximum, VM_INHERIT_DEFAULT);
    if (result != KERN_SUCCESS || mprotect((void *)alias, size, PROT_READ | PROT_WRITE) != 0) {
        fprintf(stderr, "[brighton-jit] writable alias failed (kr %d, errno %d)\n", result, errno);
        if (result == KERN_SUCCESS) vm_deallocate(mach_task_self(), alias, size);
        munmap(executable, size);
        return NULL;
    }
    *writable = (void *)alias;
    *mode = BrightonJITModeDualMapped;
    fprintf(stderr, "[brighton-jit] dual-mapped region: runs at %p, written at %p, %zu bytes\n", executable, (void *)alias, size);
    return executable;
#else
    return NULL;
#endif
}

#elif defined(__linux__)

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <linux/memfd.h>

void *brighton_jit_allocate(size_t size, void **writable, BrightonJITMode *mode) {
    if (writable) *writable = NULL;
    if (mode) *mode = BrightonJITModeNone;
    if (!writable || !mode || !size || size > PTRDIFF_MAX) {
        errno = EINVAL;
        return NULL;
    }

    /* shared aliases let the translator patch blocks without an rwx mapping */
    int fd = (int)syscall(SYS_memfd_create, "brighton-jit", MFD_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "[brighton-jit] memfd_create failed: %d\n", errno);
        return NULL;
    }
    void *write_mapping = MAP_FAILED;
    void *execute_mapping = MAP_FAILED;
    if (ftruncate(fd, (off_t)size) != 0) goto failed;
    write_mapping = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (write_mapping == MAP_FAILED) goto failed;
    execute_mapping = mmap(NULL, size, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);
    if (execute_mapping == MAP_FAILED) goto failed;
    close(fd);
    *writable = write_mapping;
    *mode = BrightonJITModeDualMapped;
    return execute_mapping;

failed: {
    int saved_errno = errno;
    if (write_mapping != MAP_FAILED) munmap(write_mapping, size);
    close(fd);
    errno = saved_errno;
    fprintf(stderr, "[brighton-jit] shared mapping failed: %d\n", saved_errno);
    return NULL;
}
}

#elif defined(_WIN32)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <errno.h>
#include <stdio.h>

void *brighton_jit_allocate(size_t size, void **writable, BrightonJITMode *mode) {
    if (writable) *writable = NULL;
    if (mode) *mode = BrightonJITModeNone;
    if (!writable || !mode || !size || size > PTRDIFF_MAX) {
        errno = EINVAL;
        return NULL;
    }

    uint64_t length = size;
    HANDLE mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_EXECUTE_READWRITE,
                                       (DWORD)(length >> 32), (DWORD)length, NULL);
    if (!mapping) goto failure;
    void *write_view = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, size);
    void *execute_view = write_view ? MapViewOfFile(mapping, FILE_MAP_READ | FILE_MAP_EXECUTE, 0, 0, size) : NULL;
    DWORD error = execute_view ? ERROR_SUCCESS : GetLastError();
    CloseHandle(mapping);
    if (execute_view) {
        *writable = write_view;
        *mode = BrightonJITModeDualMapped;
        return execute_view;
    }
    if (write_view) UnmapViewOfFile(write_view);
    SetLastError(error);

failure:
    fprintf(stderr, "[brighton-jit] shared mapping failed: Windows error %lu\n", (unsigned long)GetLastError());
    errno = EIO;
    return NULL;
}

#else
#error unsupported jit host
#endif

void brighton_jit_invalidate(void *executable, void *writable, size_t length) {
#if defined(__APPLE__)
    (void)writable;
    sys_icache_invalidate(executable, length);
#elif defined(_WIN32)
    (void)writable;
    if (length && !FlushInstructionCache(GetCurrentProcess(), executable, length))
        fprintf(stderr, "[brighton-jit] instruction cache flush failed: Windows error %lu\n", (unsigned long)GetLastError());
#elif defined(__aarch64__)
    /* both aliases map the same pages, and data cleaning to the point of unification works on
       the physical line, so one clean through the write alias and one instruction invalidate
       through the execute alias are enough. two full __clear_cache calls repeated both steps and
       their barriers for every translated block and every link patch */
    if (!length) return;
    /* some kernels trap this register read, so it is read once, every core reports the same line sizes */
    static uint64_t cached_ctr;
    uint64_t ctr = __atomic_load_n(&cached_ctr, __ATOMIC_RELAXED);
    if (!ctr) {
        __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
        __atomic_store_n(&cached_ctr, ctr, __ATOMIC_RELAXED);
    }
    uintptr_t data_line = (uintptr_t)4 << ((ctr >> 16) & 0xF);
    uintptr_t code_line = (uintptr_t)4 << (ctr & 0xF);
    if (!(ctr & (1ull << 28))) {
        uintptr_t end = (uintptr_t)writable + length;
        for (uintptr_t line = (uintptr_t)writable & ~(data_line - 1); line < end; line += data_line)
            __asm__ volatile("dc cvau, %0" : : "r"(line) : "memory");
    }
    __asm__ volatile("dsb ish" : : : "memory");
    if (!(ctr & (1ull << 29))) {
        uintptr_t end = (uintptr_t)executable + length;
        for (uintptr_t line = (uintptr_t)executable & ~(code_line - 1); line < end; line += code_line)
            __asm__ volatile("ic ivau, %0" : : "r"(line) : "memory");
        __asm__ volatile("dsb ish" : : : "memory");
    }
    __asm__ volatile("isb" : : : "memory");
#else
    __builtin___clear_cache((char *)writable, (char *)writable + length);
    if (executable != writable)
        __builtin___clear_cache((char *)executable, (char *)executable + length);
#endif
}

int brighton_jit_release(void *executable, void *writable, size_t size) {
#if defined(_WIN32)
    (void)size;
    BOOL writable_released = !writable || writable == executable || UnmapViewOfFile(writable);
    BOOL executable_released = !executable || UnmapViewOfFile(executable);
    if (!writable_released || !executable_released) {
        errno = EIO;
        return -1;
    }
#else
    int saved_errno = 0;
    if (writable && writable != executable && munmap(writable, size) != 0)
        saved_errno = errno;
    if (executable && munmap(executable, size) != 0 && !saved_errno)
        saved_errno = errno;
    if (saved_errno) {
        errno = saved_errno;
        return -1;
    }
#endif
    return 0;
}
