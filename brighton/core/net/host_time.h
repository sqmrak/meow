#ifndef BRIGHTON_HOST_TIME_H
#define BRIGHTON_HOST_TIME_H

#include <stddef.h>
#include <stdint.h>

#define BRIGHTON_TIME_PORT 49152
#define BRIGHTON_TIME_REQUEST_SIZE 16
#define BRIGHTON_TIME_RESPONSE_SIZE 28

/* this service exists only on the emulated gateway, never on a host socket */
void brighton_time_request(uint64_t nonce, uint8_t request[BRIGHTON_TIME_REQUEST_SIZE]);
int brighton_time_answer(const uint8_t *request, size_t length, uint64_t seconds,
    uint32_t microseconds, uint8_t *response, size_t capacity);
int brighton_time_read(const uint8_t *response, size_t length, uint64_t nonce,
    uint64_t *seconds, uint32_t *microseconds);

#endif
