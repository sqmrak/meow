#include "brighton_frame.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    assert(brighton_frame_next_deadline(100, 90, 16) == 100);
    assert(brighton_frame_next_deadline(100, 100, 16) == 116);
    assert(brighton_frame_next_deadline(100, 115, 16) == 116);
    assert(brighton_frame_next_deadline(100, 132, 16) == 148);
    assert(brighton_frame_next_deadline(UINT64_MAX - 5, UINT64_MAX - 1, 16) == UINT64_MAX);
    uint8_t previous[16] = {0}, current[16] = {0};
    struct brighton_frame_cache cache = {previous, sizeof(previous), 0};
    assert(brighton_frame_cache_changed(&cache, current, sizeof(current)) == 1);
    assert(brighton_frame_cache_commit(&cache, current, sizeof(current)) == 0);
    assert(brighton_frame_cache_changed(&cache, current, sizeof(current)) == 0);
    current[15] = 1;
    assert(brighton_frame_cache_changed(&cache, current, sizeof(current)) == 1);
    assert(brighton_frame_cache_changed(&cache, current, sizeof(current)) == 1);
    assert(brighton_frame_cache_commit(&cache, current, sizeof(current)) == 0);
    cache.valid = 0;
    assert(brighton_frame_cache_changed(&cache, current, sizeof(current)) == 1);
    assert(brighton_frame_cache_commit(&cache, current, 15) == -1);
    assert(cache.valid == 0);
    assert(brighton_frame_cache_changed(NULL, current, sizeof(current)) == -1);
    uint8_t source[16] = {1,2,3,4, 5,6,7,8, 9,10,11,12, 13,14,15,16};
    uint8_t destination[24];
    memset(destination, 0xAB, sizeof(destination));
    assert(brighton_frame_rgba(source, sizeof(source), destination, sizeof(destination), 2, 2, 3) == 0);
    uint8_t expected[24] = {3,2,1,255, 7,6,5,255, 0xAB,0xAB,0xAB,0xAB,
        11,10,9,255, 15,14,13,255, 0xAB,0xAB,0xAB,0xAB};
    assert(memcmp(destination, expected, sizeof(expected)) == 0);
    memset(destination, 0xAB, sizeof(destination));
    assert(brighton_frame_rgba(source, 15, destination, sizeof(destination), 2, 2, 3) == -1);
    assert(brighton_frame_rgba(source, sizeof(source), destination, 23, 2, 2, 3) == -1);
    assert(brighton_frame_rgba(source, sizeof(source), destination, sizeof(destination), 2, 2, 1) == -1);
    assert(brighton_frame_rgba(source, sizeof(source), destination, sizeof(destination), 1, 2, SIZE_MAX) == -1);
    assert(brighton_frame_rgba(source, sizeof(source), destination, sizeof(destination), SIZE_MAX, 2, SIZE_MAX) == -1);
    assert(brighton_frame_rgba(NULL, 0, destination, sizeof(destination), 2, 2, 3) == -1);
    assert(brighton_frame_rgba(source, sizeof(source), destination, sizeof(destination), 0, 2, 3) == -1);
    for (size_t i = 0; i < sizeof(destination); i++) assert(destination[i] == 0xAB);
    puts("frame conversion and bounds passed");
    return 0;
}
