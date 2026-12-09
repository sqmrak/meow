#include "brighton_pvrtc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expression); exit(1); } } while (0)

/* a block with colour A, colour B (both opaque) and one modulation value for every texel */
static void block(uint8_t *at, uint32_t a_rgb554, uint32_t b_rgb555, int modulation, int mode) {
    uint32_t modulation_word = 0;
    for (int i = 0; i < 16; i++) modulation_word |= (uint32_t)modulation << (2 * i);
    uint32_t colour = (uint32_t)mode | (a_rgb554 & 0x3FFF) << 1 | 0x8000u | (b_rgb555 & 0x7FFF) << 16 | 0x80000000u;
    memcpy(at, &modulation_word, 4);
    memcpy(at + 4, &colour, 4);
}

int main(void) {
    CHECK(brighton_pvrtc_size(BRIGHTON_PVRTC_RGBA_4BPP, 8, 8) == 32);
    CHECK(brighton_pvrtc_size(BRIGHTON_PVRTC_RGBA_4BPP, 1, 1) == 32);
    CHECK(brighton_pvrtc_size(BRIGHTON_PVRTC_RGB_4BPP, 64, 32) == 1024);
    CHECK(brighton_pvrtc_size(0x8C01, 8, 8) == 32 && brighton_pvrtc_size(0x8C03, 8, 8) == 32 && brighton_pvrtc_size(0x1908, 8, 8) == 0);
    uint8_t data[32], rgba[8 * 8 * 4];
    /* all four blocks one flat colour, A is 31 31 15 (554) and B is 31 0 0 (555): modulation 0 shows A, 3 shows B */
    for (int i = 0; i < 4; i++) block(data + i * 8, 31 << 9 | 31 << 4 | 15, 31 << 10, 0, 0);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    for (int i = 0; i < 64; i++) CHECK(rgba[i * 4] == 255 && rgba[i * 4 + 1] == 255 && rgba[i * 4 + 2] == 255 && rgba[i * 4 + 3] == 255);
    for (int i = 0; i < 4; i++) block(data + i * 8, 31 << 9 | 31 << 4 | 15, 31 << 10, 3, 0);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    for (int i = 0; i < 64; i++) CHECK(rgba[i * 4] == 255 && rgba[i * 4 + 1] == 0 && rgba[i * 4 + 2] == 0 && rgba[i * 4 + 3] == 255);
    /* modulation 1 and 2 blend three and five eighths of the way */
    for (int i = 0; i < 4; i++) block(data + i * 8, 0, 31 << 10, 1, 0);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGB_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    CHECK(rgba[0] == 95 && rgba[1] == 0 && rgba[2] == 0 && rgba[3] == 255);
    for (int i = 0; i < 4; i++) block(data + i * 8, 0, 31 << 10, 2, 0);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGB_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    CHECK(rgba[0] == 159 && rgba[3] == 255);
    /* punch through: the third level is half way and transparent */
    for (int i = 0; i < 4; i++) block(data + i * 8, 0, 31 << 10, 2, 1);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    CHECK(rgba[0] == 127 && rgba[3] == 0);
    /* a texture smaller than a block grid decodes its top left corner */
    for (int i = 0; i < 4; i++) block(data + i * 8, 31 << 9 | 31 << 4 | 15, 31 << 10, 0, 0);
    uint8_t small[2 * 2 * 4];
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 2, 2, data, sizeof(data), small) == 0 && small[0] == 255 && small[15] == 255);
    /* one white block among black ones: Morton order of a 2 by 2 grid is y + 2 * x, so block (1, 0) is third.
       its own middle texel is pure, texels towards a neighbour blend in fourths, the grid wraps */
    block(data, 0, 0, 0, 0);
    block(data + 8, 0, 0, 0, 0);
    block(data + 16, 31 << 9 | 31 << 4 | 15, 31 << 10, 0, 0);
    block(data + 24, 0, 0, 0, 0);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGB_4BPP, 8, 8, data, sizeof(data), rgba) == 0);
    CHECK(rgba[(2 * 8 + 6) * 4] == 255 && rgba[(2 * 8 + 2) * 4] == 0);
    CHECK(rgba[(2 * 8 + 4) * 4] == 127 && rgba[(2 * 8 + 5) * 4] == 191 && rgba[(2 * 8 + 3) * 4] == 63);
    CHECK(rgba[(0 * 8 + 6) * 4] == 127);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 8, 8, data, sizeof(data) - 1, rgba) == BRIGHTON_PVRTC_SIZE);
    CHECK(brighton_pvrtc_decode(BRIGHTON_PVRTC_RGBA_4BPP, 12, 8, data, sizeof(data), rgba) == BRIGHTON_PVRTC_SIZE);
    CHECK(brighton_pvrtc_decode(0x8C04, 8, 8, data, sizeof(data), rgba) == BRIGHTON_PVRTC_FORMAT);
    /* hashes from Imagination's PVRTDecompressPVRTC, independent of this decoder */
    const uint32_t fixtures[][5] = {
        {0x8C03, 16, 8, 0, 0x6ABB5B9Eu}, {0x8C03, 16, 8, 1, 0x26048C8Bu},
        {0x8C03, 16, 8, 2, 0x8FB56060u}, {0x8C03, 16, 8, 3, 0x498C0F75u},
        {0x8C03, 64, 16, 4, 0x7968D83Bu}, {0x8C03, 16, 64, 4, 0xDA79E745u},
        {0x8C03, 2, 2, 4, 0xA1451909u}, {0x8C01, 32, 16, 4, 0x472A4F49u},
        {0x8C02, 8, 32, 4, 0xDBB76665u}, {0x8C02, 32, 8, 4, 0x160607B6u},
        {0x8C00, 4, 2, 4, 0x98C32CEBu}
    };
    for (unsigned f = 0; f < sizeof(fixtures) / sizeof(fixtures[0]); f++) {
        const uint32_t *v = fixtures[f];
        size_t bytes = brighton_pvrtc_size(v[0], v[1], v[2]), pixels = (size_t)v[1] * v[2] * 4;
        uint8_t *encoded = malloc(bytes + 1), *decoded = malloc(pixels + 2);
        CHECK(encoded && decoded);
        uint32_t random = 0x12345678;
        for (size_t i = 0; i < bytes; i++) {
            random ^= random << 13; random ^= random >> 17; random ^= random << 5;
            encoded[1 + i] = (uint8_t)random;
        }
        for (size_t i = 0; i < bytes / 8; i++) {
            uint32_t mode = v[3] < 4 ? v[3] : (uint32_t)i % 4;
            encoded[1 + i * 8 + 4] = (encoded[1 + i * 8 + 4] & ~1u) | (mode != 0);
            encoded[1 + i * 8] = (encoded[1 + i * 8] & ~1u) | (mode >= 2);
            encoded[1 + i * 8 + 2] = (encoded[1 + i * 8 + 2] & ~16u) | (mode == 3 ? 16 : 0);
        }
        decoded[0] = decoded[pixels + 1] = 0xA5;
        CHECK(brighton_pvrtc_decode(v[0], v[1], v[2], encoded + 1, bytes, decoded + 1) == 0);
        uint32_t hash = 2166136261u;
        for (size_t i = 0; i < pixels; i++) hash = (hash ^ decoded[1 + i]) * 16777619u;
        CHECK(hash == v[4] && decoded[0] == 0xA5 && decoded[pixels + 1] == 0xA5);
        CHECK(brighton_pvrtc_decode(v[0], v[1], v[2], encoded + 1, bytes - 1, decoded + 1) == BRIGHTON_PVRTC_SIZE);
        free(encoded); free(decoded);
    }
    CHECK(brighton_pvrtc_decode(0x8C03, 16384, 16384, data, 0, rgba) == BRIGHTON_PVRTC_SIZE);
    CHECK(brighton_pvrtc_decode(0x8C03, 0, 8, data, 32, rgba) == BRIGHTON_PVRTC_SIZE);
    CHECK(brighton_pvrtc_size(0x8C03, 32768, 8) == 0);
    puts("pvrtc decoder passed");
    return 0;
}
