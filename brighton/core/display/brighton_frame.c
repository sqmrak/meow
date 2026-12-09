#include "brighton_frame.h"
#include <string.h>

int brighton_frame_cache_changed(const struct brighton_frame_cache *cache, const uint8_t *pixels, size_t length) {
    if (!cache || !cache->pixels || !pixels || !length || length != cache->capacity) return -1;
    return !cache->valid || memcmp(cache->pixels, pixels, length) != 0;
}

int brighton_frame_cache_commit(struct brighton_frame_cache *cache, const uint8_t *pixels, size_t length) {
    if (!cache || !cache->pixels || !pixels || !length || length != cache->capacity) return -1;
    memcpy(cache->pixels, pixels, length);
    cache->valid = 1;
    return 0;
}

uint64_t brighton_frame_next_deadline(uint64_t deadline, uint64_t now, uint64_t period) {
    if (!period || now < deadline) return deadline;
    uint64_t remaining = period - (now - deadline) % period;
    return remaining > UINT64_MAX - now ? UINT64_MAX : now + remaining;
}

int brighton_frame_rgba(const uint8_t *source, size_t source_capacity,
    uint8_t *destination, size_t destination_capacity, size_t width,
    size_t height, size_t stride_pixels) {
    if (!source || !destination || !width || !height || stride_pixels < width ||
        stride_pixels > SIZE_MAX / 4 || height > SIZE_MAX / (stride_pixels * 4) ||
        width > SIZE_MAX / 4 || height > SIZE_MAX / (width * 4)) return -1;
    if (source_capacity < width * height * 4 || destination_capacity < stride_pixels * height * 4) return -1;
    /* android native windows use rgba, the ios scanout supplies bgra */
    for (size_t y = 0; y < height; y++) {
        for (size_t x = 0; x < width; x++) {
            const uint8_t *pixel = source + (y * width + x) * 4;
            uint8_t *target = destination + (y * stride_pixels + x) * 4;
            target[0] = pixel[2];
            target[1] = pixel[1];
            target[2] = pixel[0];
            target[3] = 255;
        }
    }
    return 0;
}
