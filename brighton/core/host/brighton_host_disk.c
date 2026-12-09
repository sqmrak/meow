#if defined(__APPLE__)
/* darwin hides O_NOFOLLOW when only POSIX names are enabled */
#define _DARWIN_C_SOURCE
#endif
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#endif
#include "brighton_host_disk.h"

uint64_t brighton_host_disk_maximum_size(void) {
    return UINT64_C(16) << 30;
}

static bool valid_size(uint64_t size) {
    return size && size <= brighton_host_disk_maximum_size() && size <= SIZE_MAX && size % 512 == 0;
}

#ifdef _WIN32
#include "brighton_windows_path.h"

static HANDLE open_file(const char *path, bool persistent) {
    wchar_t *wide = brighton_windows_path(path);
    if (!wide) return INVALID_HANDLE_VALUE;
    DWORD access = GENERIC_READ | (persistent ? GENERIC_WRITE : 0);
    HANDLE file = CreateFileW(wide, access, FILE_SHARE_READ | (persistent ? 0 : FILE_SHARE_WRITE),
                              NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    DWORD failure = file == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
    free(wide);
    SetLastError(failure);
    return file;
}

int brighton_host_disk_open(const char *path, bool persistent, BrightonHostDisk *disk, uint32_t *error) {
    *disk = (BrightonHostDisk){0};
    *error = 0;
    HANDLE file = open_file(path, persistent);
    if (file == INVALID_HANDLE_VALUE) {
        *error = GetLastError();
        return BRIGHTON_HOST_DISK_IO;
    }
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(file, &info)) goto failure;
    uint64_t size = (uint64_t)info.nFileSizeHigh << 32 | info.nFileSizeLow;
    if (GetFileType(file) != FILE_TYPE_DISK ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
        !valid_size(size)) {
        CloseHandle(file);
        return BRIGHTON_HOST_DISK_INVALID;
    }
    HANDLE mapping = CreateFileMappingW(file, NULL, persistent ? PAGE_READWRITE : PAGE_WRITECOPY, 0, 0, NULL);
    if (!mapping) goto failure;
    void *bytes = MapViewOfFile(mapping, persistent ? FILE_MAP_WRITE : FILE_MAP_COPY, 0, 0, (size_t)size);
    DWORD map_error = bytes ? ERROR_SUCCESS : GetLastError();
    CloseHandle(mapping);
    if (!bytes) {
        SetLastError(map_error);
        goto failure;
    }
    *disk = (BrightonHostDisk){bytes, (size_t)size, (intptr_t)file, persistent};
    return BRIGHTON_HOST_DISK_OK;

failure:
    *error = GetLastError();
    CloseHandle(file);
    return BRIGHTON_HOST_DISK_IO;
}

int brighton_host_disk_flush(const BrightonHostDisk *disk, uint32_t *error) {
    *error = 0;
    if (!disk->persistent) return BRIGHTON_HOST_DISK_OK;
    if (FlushViewOfFile(disk->bytes, disk->size) && FlushFileBuffers((HANDLE)disk->file))
        return BRIGHTON_HOST_DISK_OK;
    *error = GetLastError();
    return BRIGHTON_HOST_DISK_IO;
}

void brighton_host_disk_close(BrightonHostDisk *disk) {
    if (!disk->bytes) return;
    UnmapViewOfFile(disk->bytes);
    CloseHandle((HANDLE)disk->file);
    *disk = (BrightonHostDisk){0};
}

#else
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

int brighton_host_disk_open(const char *path, bool persistent, BrightonHostDisk *disk, uint32_t *error) {
    *disk = (BrightonHostDisk){0};
    *error = 0;
    int file = open(path, (persistent ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC);
    if (file < 0) {
        *error = (uint32_t)errno;
        return BRIGHTON_HOST_DISK_IO;
    }
    struct stat info;
    if (fstat(file, &info) != 0) goto failure;
    if (!S_ISREG(info.st_mode) || info.st_size < 0 || !valid_size((uint64_t)info.st_size)) {
        close(file);
        return BRIGHTON_HOST_DISK_INVALID;
    }
    size_t size = (size_t)info.st_size;
    void *bytes = mmap(NULL, size, PROT_READ | PROT_WRITE, persistent ? MAP_SHARED : MAP_PRIVATE, file, 0);
    if (bytes == MAP_FAILED) goto failure;
    *disk = (BrightonHostDisk){bytes, size, file, persistent};
    return BRIGHTON_HOST_DISK_OK;

failure:
    *error = (uint32_t)errno;
    close(file);
    return BRIGHTON_HOST_DISK_IO;
}

int brighton_host_disk_flush(const BrightonHostDisk *disk, uint32_t *error) {
    *error = 0;
    if (!disk->persistent) return BRIGHTON_HOST_DISK_OK;
    if (msync(disk->bytes, disk->size, MS_SYNC) == 0 && fsync((int)disk->file) == 0)
        return BRIGHTON_HOST_DISK_OK;
    *error = (uint32_t)errno;
    return BRIGHTON_HOST_DISK_IO;
}

void brighton_host_disk_close(BrightonHostDisk *disk) {
    if (!disk->bytes) return;
    munmap(disk->bytes, disk->size);
    close((int)disk->file);
    *disk = (BrightonHostDisk){0};
}
#endif
