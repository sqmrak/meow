#ifndef BRIGHTON_FRAME_H
#define BRIGHTON_FRAME_H
#include <stddef.h>
#include <stdint.h>

struct brighton_frame_cache {
    uint8_t *pixels;
    size_t capacity;
    int valid;
};
/* commit only after successful presentation; reset valid when the surface changes */
int brighton_frame_cache_changed(const struct brighton_frame_cache *cache, const uint8_t *pixels, size_t length);
int brighton_frame_cache_commit(struct brighton_frame_cache *cache, const uint8_t *pixels, size_t length);

uint64_t brighton_frame_next_deadline(uint64_t deadline, uint64_t now, uint64_t period);

int brighton_frame_rgba(const uint8_t *source, size_t source_capacity,
    uint8_t *destination, size_t destination_capacity, size_t width,
    size_t height, size_t stride_pixels);
#endif
