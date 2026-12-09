#ifndef BRIGHTON_HOST_FILE_H
#define BRIGHTON_HOST_FILE_H

#include <stddef.h>
#include <stdint.h>

int brighton_host_file_open(const char *path, intptr_t *file, uint64_t *size, uint32_t *error);
void brighton_host_file_close(intptr_t file);
int brighton_host_file_read(intptr_t file, uint64_t offset, void *bytes, size_t count, uint32_t *error);
int brighton_host_file_replace(const char *source, const char *destination, uint32_t *error);
#ifdef _WIN32
int brighton_host_file_sparse(const char *path, uint32_t *error);
#endif

#endif
