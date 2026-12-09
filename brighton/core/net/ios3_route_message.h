#ifndef BRIGHTON_IOS3_ROUTE_MESSAGE_H
#define BRIGHTON_IOS3_ROUTE_MESSAGE_H
#include <stddef.h>
#include <stdint.h>
#define BRIGHTON_IOS3_ROUTE_HEADER 92
#define BRIGHTON_IOS3_ROUTE_MAX 140
int brighton_ios3_route_message(uint16_t interface_index, const uint8_t gateway[4],
    int default_route, int32_t pid, uint8_t *output, size_t capacity, size_t *length);
#endif
