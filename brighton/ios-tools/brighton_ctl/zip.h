#ifndef BRIGHTON_CTL_ZIP_H
#define BRIGHTON_CTL_ZIP_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define ZIP_NAME_MAX 1024
#define ZIP_ENTRY_LIMIT 50000

typedef struct {
    char name[ZIP_NAME_MAX];
    uint32_t method, crc, compressed, size, mode, header;
    int directory;
} zip_entry;

typedef struct {
    FILE *file;
    zip_entry *entries;
    size_t count;
    uint64_t length;
} zip_archive;

/* 0 on success. only stored and deflated members of an archive without zip64 are read */
int zip_open(zip_archive *archive, const char *path);
void zip_close(zip_archive *archive);
/* a path inside an archive that stays below its root: no absolute path, no empty, dot or dot-dot parts, no backslash or controls */
int zip_safe_path(const char *name);
/* streams a member to `descriptor`, at most `limit` bytes, and checks its crc and size. 0 on success */
int zip_extract(zip_archive *archive, const zip_entry *entry, int descriptor, uint64_t limit);
/* a small member into memory, nul terminated, NULL on failure. `size` gets the length */
char *zip_read(zip_archive *archive, const zip_entry *entry, size_t limit, size_t *size);

#endif
