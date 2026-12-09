#ifndef BRIGHTON_INFLATE_H
#define BRIGHTON_INFLATE_H
#include <stddef.h>
#include <stdint.h>
int brighton_inflate_raw(const uint8_t *input, size_t length, uint8_t *output, size_t capacity);

/* incremental raw deflate: run returns 0 for more, 1 at the end of the stream, negative on bad data.
   it reads at most `length` bytes (`used` tells how many) and writes at most `capacity` bytes */
typedef struct brighton_inflater brighton_inflater;
brighton_inflater *brighton_inflater_create(void);
int brighton_inflater_run(brighton_inflater *inflater, const uint8_t *input, size_t length, size_t *used,
    uint8_t *output, size_t capacity, size_t *produced);
void brighton_inflater_destroy(brighton_inflater *inflater);
#endif
