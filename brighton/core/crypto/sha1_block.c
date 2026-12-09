#include "brighton_hash.h"

static uint32_t rotate_left(uint32_t value, unsigned bits)
{
    return (value << bits) | (value >> (32 - bits));
}

/* the s5l8922 driver supplies padded blocks and can restore an intermediate state */
int brighton_sha1_block(uint32_t *state, size_t words, const uint8_t *block, size_t length)
{
    uint32_t schedule[80], a, b, c, d, e;
    unsigned index;
    if (!state || words != 5 || !block || length != 64) return -1;
    for (index = 0; index < 16; index++) {
        const uint8_t *part = block + index * 4;
        schedule[index] = (uint32_t)part[0] << 24 | (uint32_t)part[1] << 16 |
            (uint32_t)part[2] << 8 | part[3];
    }
    for (index = 16; index < 80; index++) {
        schedule[index] = rotate_left(schedule[index - 3] ^ schedule[index - 8] ^
            schedule[index - 14] ^ schedule[index - 16], 1);
    }
    a = state[0]; b = state[1]; c = state[2]; d = state[3]; e = state[4];
    for (index = 0; index < 80; index++) {
        uint32_t function, constant, next;
        if (index < 20) { function = (b & c) | (~b & d); constant = UINT32_C(0x5a827999); }
        else if (index < 40) { function = b ^ c ^ d; constant = UINT32_C(0x6ed9eba1); }
        else if (index < 60) { function = (b & c) | (b & d) | (c & d); constant = UINT32_C(0x8f1bbcdc); }
        else { function = b ^ c ^ d; constant = UINT32_C(0xca62c1d6); }
        next = rotate_left(a, 5) + function + e + constant + schedule[index];
        e = d; d = c; c = rotate_left(b, 30); b = a; a = next;
    }
    state[0] += a; state[1] += b; state[2] += c; state[3] += d; state[4] += e;
    return 0;
}
