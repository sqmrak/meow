#include "brighton_pvrtc.h"
#include <string.h>

/* PVRTC1 reconstructs two wrapped colour images before applying per-texel modulation */

struct pvrtc_colour {
    int r, g, b, a;
};

static int is_power_of_two(uint32_t value) {
    return value && !(value & (value - 1));
}

static int supported(uint32_t format) {
    return format >= BRIGHTON_PVRTC_RGB_4BPP && format <= BRIGHTON_PVRTC_RGBA_2BPP;
}

size_t brighton_pvrtc_size(uint32_t format, uint32_t width, uint32_t height) {
    if (!supported(format) || !width || !height || width > 16384 || height > 16384) return 0;
    uint32_t minimum = format & 1 ? 16 : 8;
    uint64_t w = width < minimum ? minimum : width, h = height < 8 ? 8 : height;
    return (size_t)(w * h / (format & 1 ? 4 : 2));
}

/* Morton index of block (x, y), y in the low bit, interleaving stops where the smaller side runs out */
static uint32_t twiddle(uint32_t blocks_x, uint32_t blocks_y, uint32_t x, uint32_t y) {
    uint32_t minimum = blocks_x < blocks_y ? blocks_x : blocks_y;
    uint32_t rest = blocks_x < blocks_y ? y : x;
    uint32_t twiddled = 0, source = 1, destination = 1;
    unsigned shift = 0;
    while (source < minimum) {
        if (y & source) twiddled |= destination;
        if (x & source) twiddled |= destination << 1;
        source <<= 1;
        destination <<= 2;
        shift++;
    }
    return twiddled | (rest >> shift) << (2 * shift);
}

/* colours remain RGB555 and alpha4 until after bilinear interpolation, as PVRTC1 specifies */
static struct pvrtc_colour unpack_a(uint32_t word) {
    struct pvrtc_colour a;
    if (word & 0x8000) {
        int blue = (int)(word >> 1 & 15);
        a.r = (int)(word >> 10 & 31);
        a.g = (int)(word >> 5 & 31);
        a.b = blue << 1 | blue >> 3;
        a.a = 15;
    } else {
        int red = (int)(word >> 8 & 15), green = (int)(word >> 4 & 15), blue = (int)(word >> 1 & 7);
        a.r = red << 1 | red >> 3;
        a.g = green << 1 | green >> 3;
        a.b = blue << 2 | blue >> 1;
        a.a = (int)(word >> 12 & 7) << 1;
    }
    return a;
}

static struct pvrtc_colour unpack_b(uint32_t word) {
    struct pvrtc_colour b;
    uint32_t field = word >> 16;
    if (word & 0x80000000u) {
        b.r = (int)(field >> 10 & 31);
        b.g = (int)(field >> 5 & 31);
        b.b = (int)(field & 31);
        b.a = 15;
    } else {
        int red = (int)(field >> 8 & 15), green = (int)(field >> 4 & 15), blue = (int)(field & 15);
        b.r = red << 1 | red >> 3;
        b.g = green << 1 | green >> 3;
        b.b = blue << 1 | blue >> 3;
        b.a = (int)(field >> 12 & 7) << 1;
    }
    return b;
}

/* compressed words are little endian even when the caller or byte buffer is not aligned */
static uint32_t load_word(const uint8_t *data) {
    return (uint32_t)data[0] | (uint32_t)data[1] << 8 | (uint32_t)data[2] << 16 | (uint32_t)data[3] << 24;
}

static const uint8_t *word_at(const uint8_t *data, uint32_t nx, uint32_t ny, uint32_t x, uint32_t y) {
    return data + (size_t)twiddle(nx, ny, x & (nx - 1), y & (ny - 1)) * 8;
}

/* a neighbour of an unstored checkerboard texel always has a stored weight, including across blocks */
static int stored_weight(const uint8_t *data, uint32_t nx, uint32_t ny, uint32_t x, uint32_t y) {
    const uint8_t *block = word_at(data, nx, ny, x / 8, y / 4);
    uint32_t bits = load_word(block);
    unsigned pixel = (y & 3) * 8 + (x & 7);
    if (!(load_word(block + 4) & 1)) return bits >> pixel & 1 ? 8 : 0;
    /* bits 0 and 20 select the interpolation mode, their texels use a duplicated high bit */
    if (bits & 1) bits = (bits & ~(1u << 20)) | ((bits >> 21 & 1) << 20);
    bits = (bits & ~1u) | (bits >> 1 & 1);
    static const int weights[4] = {0, 3, 5, 8};
    return weights[bits >> (2 * (pixel / 2)) & 3];
}

static int modulation_2bpp(const uint8_t *data, uint32_t nx, uint32_t ny, uint32_t x, uint32_t y) {
    const uint8_t *block = word_at(data, nx, ny, x / 8, y / 4);
    uint32_t bits = load_word(block);
    if (!(load_word(block + 4) & 1) || !((x ^ y) & 1)) return stored_weight(data, nx, ny, x, y);
    uint32_t left = (x - 1) & (nx * 8 - 1), right = (x + 1) & (nx * 8 - 1);
    uint32_t up = (y - 1) & (ny * 4 - 1), down = (y + 1) & (ny * 4 - 1);
    int horizontal = !(bits & 1) || !(bits & (1u << 20));
    int vertical = !(bits & 1) || (bits & (1u << 20));
    int sum = 0;
    if (horizontal) sum += stored_weight(data, nx, ny, left, y) + stored_weight(data, nx, ny, right, y);
    if (vertical) sum += stored_weight(data, nx, ny, x, up) + stored_weight(data, nx, ny, x, down);
    return horizontal && vertical ? (sum + 2) / 4 : (sum + 1) / 2;
}

int brighton_pvrtc_decode(uint32_t format, uint32_t width, uint32_t height, const uint8_t *data, size_t size, uint8_t *rgba) {
    if (!supported(format)) return BRIGHTON_PVRTC_FORMAT;
    if (!is_power_of_two(width) || !is_power_of_two(height) || !brighton_pvrtc_size(format, width, height) ||
        size != brighton_pvrtc_size(format, width, height) || !data || !rgba) return BRIGHTON_PVRTC_SIZE;
    const int two = format & 1, alpha = format >= BRIGHTON_PVRTC_RGBA_4BPP;
    const uint32_t bw = two ? 8 : 4, nx = width < bw * 2 ? 2 : width / bw, ny = height < 8 ? 2 : height / 4;
    for (uint32_t y = 0; y < height; y++) for (uint32_t x = 0; x < width; x++) {
        uint32_t sx = (x + nx * bw - bw / 2) & (nx * bw - 1), sy = (y + ny * 4 - 2) & (ny * 4 - 1);
        uint32_t bx = sx / bw, by = sy / 4, px = sx % bw, py = sy % 4;
        int a[4] = {0}, b[4] = {0};
        for (unsigned j = 0; j < 2; j++) for (unsigned i = 0; i < 2; i++) {
            int weight = (int)(i ? px : bw - px) * (int)(j ? py : 4 - py);
            uint32_t colour = load_word(word_at(data, nx, ny, bx + i, by + j) + 4);
            struct pvrtc_colour ca = unpack_a(colour), cb = unpack_b(colour);
            a[0] += weight * ca.r; a[1] += weight * ca.g; a[2] += weight * ca.b; a[3] += weight * ca.a;
            b[0] += weight * cb.r; b[1] += weight * cb.g; b[2] += weight * cb.b; b[3] += weight * cb.a;
        }
        const uint8_t *own = word_at(data, nx, ny, x / bw, y / 4);
        int punch = !two && (load_word(own + 4) & 1);
        int modulation = two ? 0 : (int)(load_word(own) >> (2 * ((y & 3) * 4 + (x & 3))) & 3);
        static const int weights[4] = {0, 3, 5, 8}, punch_weights[4] = {0, 4, 4, 8};
        int weight_b = two ? modulation_2bpp(data, nx, ny, x, y) : punch ? punch_weights[modulation] : weights[modulation];
        uint8_t *out = rgba + ((size_t)y * width + x) * 4;
        for (int c = 0; c < 4; c++) {
            int av = c == 3 ? (a[c] >> two) + (a[c] >> (4 + two)) : (a[c] >> (1 + two)) + (a[c] >> (6 + two));
            int bv = c == 3 ? (b[c] >> two) + (b[c] >> (4 + two)) : (b[c] >> (1 + two)) + (b[c] >> (6 + two));
            out[c] = (uint8_t)((av * (8 - weight_b) + bv * weight_b) / 8);
        }
        if (punch && modulation == 2) out[3] = 0;
        if (!alpha) out[3] = 255;
    }
    return BRIGHTON_PVRTC_OK;
}
