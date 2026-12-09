#ifndef _WIN32
#define _DEFAULT_SOURCE
#endif
#include "brighton_host_memory.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

size_t brighton_host_page_size(void) {
    SYSTEM_INFO info;
    GetSystemInfo(&info);
    return info.dwPageSize;
}

void *brighton_host_memory_allocate(size_t size, uint32_t *error) {
    void *bytes = VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    *error = bytes ? 0 : GetLastError();
    return bytes;
}

void brighton_host_memory_release(void *bytes, size_t size) {
    (void)size;
    VirtualFree(bytes, 0, MEM_RELEASE);
}

#else
#include <errno.h>
#include <sys/mman.h>
#include <unistd.h>

size_t brighton_host_page_size(void) { return (size_t)getpagesize(); }

void *brighton_host_memory_allocate(size_t size, uint32_t *error) {
    void *bytes = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    *error = bytes != MAP_FAILED ? 0 : (uint32_t)errno;
    return bytes != MAP_FAILED ? bytes : NULL;
}

void brighton_host_memory_release(void *bytes, size_t size) { munmap(bytes, size); }
#endif
