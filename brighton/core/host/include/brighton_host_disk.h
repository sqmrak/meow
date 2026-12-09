#ifndef BRIGHTON_HOST_DISK_H
#define BRIGHTON_HOST_DISK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    BRIGHTON_HOST_DISK_OK = 0,
    BRIGHTON_HOST_DISK_INVALID = 1,
    BRIGHTON_HOST_DISK_IO = 2
};

typedef struct {
    void *bytes;
    size_t size;
    intptr_t file;
    bool persistent;
} BrightonHostDisk;

uint64_t brighton_host_disk_maximum_size(void);
int brighton_host_disk_open(const char *path, bool persistent, BrightonHostDisk *disk, uint32_t *error);
int brighton_host_disk_flush(const BrightonHostDisk *disk, uint32_t *error);
void brighton_host_disk_close(BrightonHostDisk *disk);

#endif
