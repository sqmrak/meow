#include "ios3_route_message.h"
#include <string.h>

static void put32(uint8_t *output, uint32_t value) {
    for (unsigned int byte = 0; byte < 4; byte++) output[byte] = (uint8_t)(value >> (byte * 8));
}

int brighton_ios3_route_message(uint16_t interface_index, const uint8_t gateway[4],
    int default_route, int32_t pid, uint8_t *output, size_t capacity, size_t *length) {
    if (length) *length = 0;
    size_t size = BRIGHTON_IOS3_ROUTE_HEADER + (default_route ? 48 : 24);
    if (!interface_index || !gateway || !output || !length || capacity < size || (default_route != 0 && default_route != 1)) return -1;
    memset(output, 0, size);
    output[0] = (uint8_t)size;
    output[1] = (uint8_t)(size >> 8);
    output[2] = 5;
    output[3] = 1;
    output[4] = (uint8_t)interface_index;
    output[5] = (uint8_t)(interface_index >> 8);
    put32(output + 8, 0x801 | (default_route ? 2 : 4));
    put32(output + 12, default_route ? 7 : 3);
    put32(output + 16, (uint32_t)pid);
    put32(output + 20, default_route ? 2 : 1);
    uint8_t *destination = output + BRIGHTON_IOS3_ROUTE_HEADER;
    destination[0] = 16;
    destination[1] = 2;
    if (!default_route) memcpy(destination + 4, gateway, 4);
    uint8_t *next = destination + 16;
    if (default_route) {
        next[0] = next[16] = 16;
        next[1] = next[17] = 2;
        memcpy(next + 4, gateway, 4);
    } else {
        next[0] = 8;
        next[1] = 18;
        next[2] = (uint8_t)interface_index;
        next[3] = (uint8_t)(interface_index >> 8);
    }
    *length = size;
    return 0;
}
