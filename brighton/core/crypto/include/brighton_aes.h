#ifndef BRIGHTON_AES_H
#define BRIGHTON_AES_H

#include <stddef.h>
#include <stdint.h>

typedef enum {
    BRIGHTON_AES_OK = 0,
    BRIGHTON_AES_ARGUMENT = -1,
    BRIGHTON_AES_CAPACITY = -2,
    BRIGHTON_AES_CRYPTO = -3
} brighton_aes_status_t;

/* whole aes blocks, cbc or ecb, without padding */
brighton_aes_status_t brighton_aes_crypt(const uint8_t *input, size_t length,
    const uint8_t *key, size_t key_length, const uint8_t *iv, size_t iv_length,
    int encrypt, int cbc, uint8_t *output, size_t capacity);

#endif
