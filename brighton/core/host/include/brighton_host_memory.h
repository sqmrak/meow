#ifndef BRIGHTON_HOST_MEMORY_H
#define BRIGHTON_HOST_MEMORY_H

#include <stddef.h>
#include <stdint.h>

size_t brighton_host_page_size(void);
void *brighton_host_memory_allocate(size_t size, uint32_t *error);
void brighton_host_memory_release(void *bytes, size_t size);

#endif
