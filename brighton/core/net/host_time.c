#include "host_time.h"

#include <string.h>

static const uint8_t magic[8] = {'B', 'R', 'T', 'I', 'M', 'E', 0, 1};

static void write64(uint8_t *bytes, uint64_t value) {
    for (int index = 7; index >= 0; --index) {
        bytes[index] = (uint8_t)value;
        value >>= 8;
    }
}

static uint64_t read64(const uint8_t *bytes) {
    uint64_t value = 0;
    for (int index = 0; index < 8; ++index) value = (value << 8) | bytes[index];
    return value;
}

void brighton_time_request(uint64_t nonce, uint8_t request[BRIGHTON_TIME_REQUEST_SIZE]) {
    memcpy(request, magic, sizeof magic);
    write64(request + 8, nonce);
}

int brighton_time_answer(const uint8_t *request, size_t length, uint64_t seconds,
    uint32_t microseconds, uint8_t *response, size_t capacity) {
    if (!request || !response || length != BRIGHTON_TIME_REQUEST_SIZE ||
        capacity < BRIGHTON_TIME_RESPONSE_SIZE || microseconds >= 1000000 ||
        memcmp(request, magic, sizeof magic) != 0) return -1;
    memcpy(response, request, BRIGHTON_TIME_REQUEST_SIZE);
    write64(response + 16, seconds);
    for (int index = 27; index >= 24; --index) {
        response[index] = (uint8_t)microseconds;
        microseconds >>= 8;
    }
    return 0;
}

int brighton_time_read(const uint8_t *response, size_t length, uint64_t nonce,
    uint64_t *seconds, uint32_t *microseconds) {
    if (seconds) *seconds = 0;
    if (microseconds) *microseconds = 0;
    if (!response || !seconds || !microseconds || length != BRIGHTON_TIME_RESPONSE_SIZE ||
        memcmp(response, magic, sizeof magic) != 0 || read64(response + 8) != nonce) return -1;
    uint32_t fraction = 0;
    for (int index = 24; index < 28; ++index) fraction = (fraction << 8) | response[index];
    if (fraction >= 1000000) return -1;
    *seconds = read64(response + 16);
    *microseconds = fraction;
    return 0;
}
