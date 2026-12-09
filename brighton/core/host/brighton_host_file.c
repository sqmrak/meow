#if defined(__APPLE__)
/* darwin hides O_NOFOLLOW when only POSIX names are enabled */
#define _DARWIN_C_SOURCE
#endif
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#endif
#include "brighton_host_file.h"
#include <limits.h>
#include <string.h>

#ifdef _WIN32
#ifndef NTDDI_VERSION
#define NTDDI_VERSION 0x0A000002
#endif
#include "brighton_windows_path.h"
#include <winioctl.h>

int brighton_host_file_open(const char *path, intptr_t *file, uint64_t *size, uint32_t *error) {
    *file = 0;
    *size = 0;
    *error = 0;
    wchar_t *wide = brighton_windows_path(path);
    if (!wide) {
        *error = GetLastError();
        return -1;
    }
    /* disk replacement keeps readers of the old image alive until the operation ends */
    HANDLE handle = CreateFileW(wide, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    DWORD failure = handle == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
    free(wide);
    if (failure) {
        *error = failure;
        return -1;
    }
    LARGE_INTEGER length;
    if (!GetFileSizeEx(handle, &length)) {
        *error = GetLastError();
        CloseHandle(handle);
        return -1;
    }
    *file = (intptr_t)handle;
    *size = (uint64_t)length.QuadPart;
    return 0;
}

void brighton_host_file_close(intptr_t file) { CloseHandle((HANDLE)file); }

int brighton_host_file_read(intptr_t file, uint64_t offset, void *bytes, size_t count, uint32_t *error) {
    *error = 0;
    if ((count && !bytes) || offset > INT64_MAX || count > (uint64_t)INT64_MAX - offset) {
        *error = ERROR_INVALID_PARAMETER;
        return -1;
    }
    if (!count) return 0;
    HANDLE handle = (HANDLE)file;
    HANDLE event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!event) {
        *error = GetLastError();
        return -1;
    }
    uint8_t *output = bytes;
    while (count) {
        OVERLAPPED operation = {0};
        operation.Offset = (DWORD)offset;
        operation.OffsetHigh = (DWORD)(offset >> 32);
        operation.hEvent = event;
        DWORD request = count > INT_MAX ? INT_MAX : (DWORD)count;
        DWORD moved = 0;
        if (!ReadFile(handle, output, request, &moved, &operation)) {
            DWORD failure = GetLastError();
            if (failure == ERROR_IO_PENDING) {
                if (!GetOverlappedResult(handle, &operation, &moved, TRUE)) failure = GetLastError();
                else failure = ERROR_SUCCESS;
            }
            if (failure) {
                *error = failure;
                break;
            }
        }
        if (!moved) {
            *error = ERROR_HANDLE_EOF;
            break;
        }
        count -= moved;
        offset += moved;
        output += moved;
    }
    CloseHandle(event);
    return *error ? -1 : 0;
}

int brighton_host_file_replace(const char *source, const char *destination, uint32_t *error) {
    *error = 0;
    wchar_t *from = brighton_windows_path(source);
    if (!from) {
        *error = GetLastError();
        return -1;
    }
    wchar_t *to = brighton_windows_path(destination);
    if (!to) {
        *error = GetLastError();
        free(from);
        return -1;
    }
    HANDLE handle = CreateFileW(from, DELETE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (handle == INVALID_HANDLE_VALUE) {
        *error = GetLastError();
    } else {
        size_t length = wcslen(to) * sizeof(*to);
        size_t bytes = sizeof(FILE_RENAME_INFO) + length;
        FILE_RENAME_INFO *info = bytes <= MAXDWORD ? calloc(1, bytes) : NULL;
        if (!info) {
            *error = bytes <= MAXDWORD ? ERROR_NOT_ENOUGH_MEMORY : ERROR_FILENAME_EXCED_RANGE;
        } else {
            /* the hfs builder still reads the original disk through a share-delete handle */
            info->Flags = FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS;
            info->FileNameLength = (DWORD)length;
            memcpy(info->FileName, to, length);
            if (!SetFileInformationByHandle(handle, FileRenameInfoEx, info, (DWORD)bytes))
                *error = GetLastError();
            free(info);
        }
        CloseHandle(handle);
    }
    free(to);
    free(from);
    return *error ? -1 : 0;
}

int brighton_host_file_sparse(const char *path, uint32_t *error) {
    *error = 0;
    wchar_t *wide = brighton_windows_path(path);
    if (!wide) {
        *error = GetLastError();
        return -1;
    }
    HANDLE handle = CreateFileW(wide, FILE_WRITE_DATA, 0, NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    DWORD failure = handle == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
    free(wide);
    if (failure) {
        *error = failure;
        return -1;
    }
    DWORD transferred = 0;
    if (!DeviceIoControl(handle, FSCTL_SET_SPARSE, NULL, 0, NULL, 0, &transferred, NULL)) {
        failure = GetLastError();
        if (failure != ERROR_INVALID_FUNCTION && failure != ERROR_NOT_SUPPORTED)
            *error = failure;
    }
    CloseHandle(handle);
    return *error ? -1 : 0;
}

#else
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

int brighton_host_file_open(const char *path, intptr_t *file, uint64_t *size, uint32_t *error) {
    *file = 0;
    *size = 0;
    *error = 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        *error = (uint32_t)errno;
        return -1;
    }
    struct stat info;
    if (fstat(fd, &info) != 0) {
        *error = (uint32_t)errno;
        close(fd);
        return -1;
    }
    *file = fd;
    *size = (uint64_t)info.st_size;
    return 0;
}

void brighton_host_file_close(intptr_t file) { close((int)file); }

int brighton_host_file_read(intptr_t file, uint64_t offset, void *bytes, size_t count, uint32_t *error) {
    *error = 0;
    if ((count && !bytes) || offset > INT64_MAX || count > (uint64_t)INT64_MAX - offset) {
        *error = EINVAL;
        return -1;
    }
    uint8_t *output = bytes;
    while (count) {
        size_t request = count > SSIZE_MAX ? SSIZE_MAX : count;
        ssize_t moved = pread((int)file, output, request, (off_t)offset);
        if (moved < 0 && errno == EINTR) continue;
        if (moved <= 0) {
            *error = moved < 0 ? (uint32_t)errno : EIO;
            return -1;
        }
        count -= (size_t)moved;
        offset += (uint64_t)moved;
        output += moved;
    }
    return 0;
}

int brighton_host_file_replace(const char *source, const char *destination, uint32_t *error) {
    *error = 0;
    if (rename(source, destination) == 0) return 0;
    *error = (uint32_t)errno;
    return -1;
}
#endif
