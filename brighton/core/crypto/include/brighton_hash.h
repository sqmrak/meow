#ifndef BRIGHTON_HASH_H
#define BRIGHTON_HASH_H
#include <stddef.h>
#include <stdint.h>
int brighton_sha1(const uint8_t *input, size_t length, uint8_t *output, size_t capacity);
int brighton_sha1_block(uint32_t *state, size_t words, const uint8_t *block, size_t length);
int brighton_hmac_sha1(const uint8_t *input, size_t length, const uint8_t *key,
    size_t key_length, uint8_t *output, size_t capacity);
#endif
