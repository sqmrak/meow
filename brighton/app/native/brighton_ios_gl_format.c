#include "brighton_ios_gl_format.h"
#include <string.h>

#define F_DEPTH_COMPONENT 0x1902
#define F_RED 0x1903
#define F_RGB 0x1907
#define F_RGBA 0x1908
#define F_ALPHA 0x1906
#define F_LUMINANCE 0x1909
#define F_LUMINANCE_ALPHA 0x190A
#define F_BGRA 0x80E1
#define F_RG 0x8227
#define F_DEPTH_STENCIL 0x84F9
#define F_YCBCR_422 0x85B9
#define F_RGB_422 0x8A1F

#define T_UNSIGNED_BYTE 0x1401
#define T_UNSIGNED_SHORT 0x1403
#define T_UNSIGNED_INT 0x1405
#define T_FLOAT 0x1406
#define T_HALF_FLOAT 0x140B
#define T_UNSIGNED_SHORT_4_4_4_4 0x8033
#define T_UNSIGNED_SHORT_5_5_5_1 0x8034
#define T_UNSIGNED_SHORT_5_6_5 0x8363
#define T_UNSIGNED_INT_24_8 0x84FA
#define T_UNSIGNED_SHORT_8_8 0x85BA
#define T_UNSIGNED_SHORT_8_8_REV 0x85BB
/* OES_texture_half_float names the type 0x8D61, ES3 core 0x140B */
#define T_HALF_FLOAT_OES 0x8D61

#define I_RGBA4 0x8056
#define I_RGB5_A1 0x8057
#define I_RGB8 0x8051
#define I_RGBA8 0x8058
#define I_R8 0x8229
#define I_RG8 0x822B
#define I_R16F 0x822D
#define I_R32F 0x822E
#define I_RG16F 0x822F
#define I_RG32F 0x8230
#define I_RGBA32F 0x8814
#define I_RGB32F 0x8815
#define I_RGBA16F 0x881A
#define I_RGB16F 0x881B
#define I_RGB565 0x8D62
#define I_DEPTH16 0x81A5
#define I_DEPTH24 0x81A6
#define I_DEPTH32_OES 0x81A7
#define I_DEPTH24_STENCIL8 0x88F0
#define I_ALPHA8_EXT 0x803C
#define I_LUMINANCE8_EXT 0x8040
#define I_LUMINANCE8_ALPHA8_EXT 0x8045
#define I_ALPHA32F_EXT 0x8816
#define I_LUMINANCE32F_EXT 0x8818
#define I_LUMINANCE_ALPHA32F_EXT 0x8819
#define I_ALPHA16F_EXT 0x881C
#define I_LUMINANCE16F_EXT 0x881E
#define I_LUMINANCE_ALPHA16F_EXT 0x881F
#define I_BGRA8_EXT 0x93A1

#define PVRTC_FIRST 0x8C00
#define PVRTC_LAST 0x8C03

/* float and half float uploads: the host form of each ios format */
static const struct {
    uint32_t format, half, single, host_format;
    uint8_t swizzle;
} wide[] = {
    {F_RED, I_R16F, I_R32F, F_RED, BRIGHTON_SWIZZLE_NONE},
    {F_RG, I_RG16F, I_RG32F, F_RG, BRIGHTON_SWIZZLE_NONE},
    {F_RGB, I_RGB16F, I_RGB32F, F_RGB, BRIGHTON_SWIZZLE_NONE},
    {F_RGBA, I_RGBA16F, I_RGBA32F, F_RGBA, BRIGHTON_SWIZZLE_NONE},
    {F_ALPHA, I_R16F, I_R32F, F_RED, BRIGHTON_SWIZZLE_ALPHA},
    {F_LUMINANCE, I_R16F, I_R32F, F_RED, BRIGHTON_SWIZZLE_LUMINANCE},
    {F_LUMINANCE_ALPHA, I_RG16F, I_RG32F, F_RG, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA},
};

static int depth_format(uint32_t format, uint32_t type, struct brighton_pixel_format *out) {
    if (format == F_DEPTH_COMPONENT && type == T_UNSIGNED_SHORT) out->ios_pixel = 2;
    else if (format == F_DEPTH_COMPONENT && type == T_UNSIGNED_INT) out->ios_pixel = 4;
    else if (format == F_DEPTH_STENCIL && type == T_UNSIGNED_INT_24_8) out->ios_pixel = 4;
    else return BRIGHTON_PIXEL_UNSUPPORTED;
    out->host_pixel = out->ios_pixel;
    out->internal_format = out->format = format;
    out->type = type;
    out->depth = 1;
    return BRIGHTON_PIXEL_OK;
}

int brighton_pixel_format(uint32_t format, uint32_t type, struct brighton_pixel_format *out) {
    memset(out, 0, sizeof(*out));
    uint32_t components;
    switch (format) {
    case F_ALPHA: case F_LUMINANCE: case F_RED: components = 1; break;
    case F_LUMINANCE_ALPHA: case F_RG: components = 2; break;
    case F_RGB: components = 3; break;
    case F_RGBA: case F_BGRA: components = 4; break;
    case F_DEPTH_COMPONENT: case F_DEPTH_STENCIL: return depth_format(format, type, out);
    case F_RGB_422: case F_YCBCR_422:
        if (type != T_UNSIGNED_SHORT_8_8 && type != T_UNSIGNED_SHORT_8_8_REV) return BRIGHTON_PIXEL_UNSUPPORTED;
        out->ios_pixel = 2;
        out->host_pixel = 4;
        out->internal_format = out->format = F_RGBA;
        out->type = T_UNSIGNED_BYTE;
        out->convert = type == T_UNSIGNED_SHORT_8_8 ? BRIGHTON_PIXEL_UYVY : BRIGHTON_PIXEL_YUYV;
        return BRIGHTON_PIXEL_OK;
    default: return BRIGHTON_PIXEL_UNSUPPORTED;
    }
    if (type == T_UNSIGNED_BYTE) {
        out->ios_pixel = out->host_pixel = components;
        out->type = T_UNSIGNED_BYTE;
        if (format == F_BGRA) {
            out->internal_format = out->format = F_RGBA;
            out->convert = BRIGHTON_PIXEL_BGRA;
        } else if (format == F_RED || format == F_RG) {
            /* ES3 has no unsized red formats */
            out->internal_format = format == F_RED ? I_R8 : I_RG8;
            out->format = format;
        } else out->internal_format = out->format = format;
        return BRIGHTON_PIXEL_OK;
    }
    if (type == T_FLOAT || type == T_HALF_FLOAT_OES) {
        for (unsigned i = 0; i < sizeof(wide) / sizeof(wide[0]); i++) {
            if (wide[i].format != format) continue;
            const int half = type == T_HALF_FLOAT_OES;
            out->ios_pixel = out->host_pixel = components * (half ? 2 : 4);
            out->internal_format = half ? wide[i].half : wide[i].single;
            out->format = wide[i].host_format;
            out->type = half ? T_HALF_FLOAT : T_FLOAT;
            out->swizzle = wide[i].swizzle;
            return BRIGHTON_PIXEL_OK;
        }
        return BRIGHTON_PIXEL_UNSUPPORTED;
    }
    if ((type == T_UNSIGNED_SHORT_5_6_5 && format == F_RGB) ||
        ((type == T_UNSIGNED_SHORT_4_4_4_4 || type == T_UNSIGNED_SHORT_5_5_5_1) && format == F_RGBA)) {
        out->ios_pixel = out->host_pixel = 2;
        out->internal_format = out->format = format;
        out->type = type;
        return BRIGHTON_PIXEL_OK;
    }
    return BRIGHTON_PIXEL_UNSUPPORTED;
}

int brighton_pixel_internal_ok(uint32_t internal_format, uint32_t format) {
    if (internal_format == format) return 1;
    if (format == F_BGRA) return internal_format == F_RGBA;
    if (format == F_RGB_422 || format == F_YCBCR_422)
        return internal_format == F_RGB || internal_format == F_RGB_422 || internal_format == F_YCBCR_422;
    return 0;
}

int brighton_pixel_level_dependent(const struct brighton_pixel_format *format) {
    return format->swizzle == BRIGHTON_SWIZZLE_NONE && format->convert == BRIGHTON_PIXEL_COPY && format->type == T_UNSIGNED_BYTE &&
        (format->format == F_ALPHA || format->format == F_LUMINANCE || format->format == F_LUMINANCE_ALPHA);
}

void brighton_pixel_for_level(struct brighton_pixel_format *format, uint32_t level_internal_format) {
    if (!brighton_pixel_level_dependent(format)) return;
    if (level_internal_format == I_R8 && format->format != F_LUMINANCE_ALPHA) format->format = F_RED;
    else if (level_internal_format == I_RG8 && format->format == F_LUMINANCE_ALPHA) format->format = F_RG;
}

static const struct {
    uint32_t ios, host;
    uint8_t swizzle;
} storage[] = {
    {I_ALPHA8_EXT, I_R8, BRIGHTON_SWIZZLE_ALPHA},
    {I_LUMINANCE8_EXT, I_R8, BRIGHTON_SWIZZLE_LUMINANCE},
    {I_LUMINANCE8_ALPHA8_EXT, I_RG8, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA},
    {I_ALPHA16F_EXT, I_R16F, BRIGHTON_SWIZZLE_ALPHA},
    {I_LUMINANCE16F_EXT, I_R16F, BRIGHTON_SWIZZLE_LUMINANCE},
    {I_LUMINANCE_ALPHA16F_EXT, I_RG16F, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA},
    {I_ALPHA32F_EXT, I_R32F, BRIGHTON_SWIZZLE_ALPHA},
    {I_LUMINANCE32F_EXT, I_R32F, BRIGHTON_SWIZZLE_LUMINANCE},
    {I_LUMINANCE_ALPHA32F_EXT, I_RG32F, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA},
    /* uploads in BGRA order are swapped to RGBA before the host sees them */
    {I_BGRA8_EXT, I_RGBA8, BRIGHTON_SWIZZLE_NONE},
    /* ES3 core has 24 bit depth and a 32 bit float one that a fixed point upload cannot fill */
    {I_DEPTH32_OES, I_DEPTH24, BRIGHTON_SWIZZLE_NONE},
    {I_RGB8, I_RGB8, BRIGHTON_SWIZZLE_NONE},
    {I_RGBA8, I_RGBA8, BRIGHTON_SWIZZLE_NONE},
    {I_RGBA4, I_RGBA4, BRIGHTON_SWIZZLE_NONE},
    {I_RGB5_A1, I_RGB5_A1, BRIGHTON_SWIZZLE_NONE},
    {I_RGB565, I_RGB565, BRIGHTON_SWIZZLE_NONE},
    {I_R8, I_R8, BRIGHTON_SWIZZLE_NONE},
    {I_RG8, I_RG8, BRIGHTON_SWIZZLE_NONE},
    {I_R16F, I_R16F, BRIGHTON_SWIZZLE_NONE},
    {I_R32F, I_R32F, BRIGHTON_SWIZZLE_NONE},
    {I_RG16F, I_RG16F, BRIGHTON_SWIZZLE_NONE},
    {I_RG32F, I_RG32F, BRIGHTON_SWIZZLE_NONE},
    {I_RGB16F, I_RGB16F, BRIGHTON_SWIZZLE_NONE},
    {I_RGB32F, I_RGB32F, BRIGHTON_SWIZZLE_NONE},
    {I_RGBA16F, I_RGBA16F, BRIGHTON_SWIZZLE_NONE},
    {I_RGBA32F, I_RGBA32F, BRIGHTON_SWIZZLE_NONE},
    {I_DEPTH16, I_DEPTH16, BRIGHTON_SWIZZLE_NONE},
    {I_DEPTH24, I_DEPTH24, BRIGHTON_SWIZZLE_NONE},
    {I_DEPTH24_STENCIL8, I_DEPTH24_STENCIL8, BRIGHTON_SWIZZLE_NONE},
};

int brighton_storage_format(uint32_t ios_internal_format, struct brighton_storage_format *out) {
    memset(out, 0, sizeof(*out));
    if (ios_internal_format >= PVRTC_FIRST && ios_internal_format <= PVRTC_LAST) {
        /* a pvrtc level is held as the rgba the driver decodes it to */
        out->internal_format = I_RGBA8;
        out->pvrtc = 1;
        return BRIGHTON_PIXEL_OK;
    }
    for (unsigned i = 0; i < sizeof(storage) / sizeof(storage[0]); i++) {
        if (storage[i].ios != ios_internal_format) continue;
        out->internal_format = storage[i].host;
        out->swizzle = storage[i].swizzle;
        return BRIGHTON_PIXEL_OK;
    }
    return BRIGHTON_PIXEL_UNSUPPORTED;
}

static uint8_t clip8(int value) {
    return value < 0 ? 0 : value > 255 ? 255 : (uint8_t)value;
}

static void yuv_pixel(uint8_t *to, int y, int cb, int cr) {
    const int c = y - 16, d = cb - 128, e = cr - 128;
    to[0] = clip8((298 * c + 409 * e + 128) >> 8);
    to[1] = clip8((298 * c - 100 * d - 208 * e + 128) >> 8);
    to[2] = clip8((298 * c + 516 * d + 128) >> 8);
    to[3] = 255;
}

void brighton_pixel_yuv_row(int convert, const uint8_t *from, uint32_t width, uint8_t *rgba) {
    const int uyvy = convert == BRIGHTON_PIXEL_UYVY;
    for (uint32_t x = 0; x < width; x += 2) {
        const uint8_t *pair = from + (size_t)x * 2;
        if (x + 1 < width) {
            const int cb = uyvy ? pair[0] : pair[1], cr = uyvy ? pair[2] : pair[3];
            yuv_pixel(rgba + (size_t)x * 4, uyvy ? pair[1] : pair[0], cb, cr);
            yuv_pixel(rgba + (size_t)x * 4 + 4, uyvy ? pair[3] : pair[2], cb, cr);
        } else yuv_pixel(rgba + (size_t)x * 4, uyvy ? pair[1] : pair[0], uyvy ? pair[0] : pair[1], 128);
    }
}

/* palette entry kinds in format order: rgb8, rgba8, r5g6b5, rgba4, rgb5a1; the first five formats index 4 bits, the rest 8 */
int brighton_palette_known(uint32_t format) {
    return format >= BRIGHTON_PALETTE_FIRST && format < BRIGHTON_PALETTE_FIRST + BRIGHTON_PALETTE_COUNT;
}

static uint32_t palette_bits(uint32_t format) {
    return format - BRIGHTON_PALETTE_FIRST < 5 ? 4 : 8;
}

static uint32_t palette_entry_bytes(uint32_t format) {
    static const uint32_t bytes[5] = {3, 4, 2, 2, 2};
    return bytes[(format - BRIGHTON_PALETTE_FIRST) % 5];
}

size_t brighton_palette_table_size(uint32_t format) {
    if (!brighton_palette_known(format)) return 0;
    return ((size_t)1 << palette_bits(format)) * palette_entry_bytes(format);
}

size_t brighton_palette_level_size(uint32_t format, uint32_t width, uint32_t height) {
    if (!brighton_palette_known(format) || !width || !height) return 0;
    const uint64_t bits = (uint64_t)width * height * palette_bits(format);
    return (size_t)((bits + 7) / 8);
}

size_t brighton_palette_size(uint32_t format, uint32_t width, uint32_t height, uint32_t levels) {
    if (!brighton_palette_known(format) || !width || !height || !levels || levels > BRIGHTON_PALETTE_MAX_LEVELS) return 0;
    uint64_t total = brighton_palette_table_size(format);
    for (uint32_t level = 0; level < levels; level++) {
        const uint32_t w = width >> level ? width >> level : 1, h = height >> level ? height >> level : 1;
        total += brighton_palette_level_size(format, w, h);
    }
    return total > UINT32_MAX ? 0 : (size_t)total;
}

static uint32_t expand(uint32_t value, unsigned bits) {
    const uint32_t full = (1u << bits) - 1;
    return (value * 255u + full / 2) / full;
}

static void palette_entry(uint32_t format, const uint8_t *entry, uint8_t *rgba) {
    const uint32_t kind = (format - BRIGHTON_PALETTE_FIRST) % 5;
    if (kind == 0) {
        rgba[0] = entry[0]; rgba[1] = entry[1]; rgba[2] = entry[2]; rgba[3] = 255;
    } else if (kind == 1) memcpy(rgba, entry, 4);
    else {
        /* 16 bit words, red in the top bits */
        const uint32_t word = entry[0] | (uint32_t)entry[1] << 8;
        if (kind == 2) {
            rgba[0] = (uint8_t)expand(word >> 11 & 31, 5);
            rgba[1] = (uint8_t)expand(word >> 5 & 63, 6);
            rgba[2] = (uint8_t)expand(word & 31, 5);
            rgba[3] = 255;
        } else if (kind == 3) {
            rgba[0] = (uint8_t)expand(word >> 12 & 15, 4);
            rgba[1] = (uint8_t)expand(word >> 8 & 15, 4);
            rgba[2] = (uint8_t)expand(word >> 4 & 15, 4);
            rgba[3] = (uint8_t)expand(word & 15, 4);
        } else {
            rgba[0] = (uint8_t)expand(word >> 11 & 31, 5);
            rgba[1] = (uint8_t)expand(word >> 6 & 31, 5);
            rgba[2] = (uint8_t)expand(word >> 1 & 31, 5);
            rgba[3] = word & 1 ? 255 : 0;
        }
    }
}

int brighton_palette_expand(uint32_t format, const uint8_t *palette, const uint8_t *indices, uint32_t width, uint32_t height, uint8_t *rgba) {
    if (!brighton_palette_known(format) || !palette || !indices || !rgba || !width || !height) return BRIGHTON_PIXEL_UNSUPPORTED;
    const uint32_t entry_bytes = palette_entry_bytes(format), bits = palette_bits(format);
    uint8_t table[256][4];
    const uint32_t entries = 1u << bits;
    for (uint32_t i = 0; i < entries; i++) palette_entry(format, palette + (size_t)i * entry_bytes, table[i]);
    const uint64_t texels = (uint64_t)width * height;
    for (uint64_t i = 0; i < texels; i++) {
        /* the first texel of a byte sits in its high nibble */
        const uint32_t index = bits == 8 ? indices[i] : (i & 1 ? indices[i / 2] & 15 : indices[i / 2] >> 4);
        memcpy(rgba + i * 4, table[index], 4);
    }
    return BRIGHTON_PIXEL_OK;
}

size_t brighton_image_unit(int format) {
    switch (format) {
    case BRIGHTON_GL_IMAGE_L8: case BRIGHTON_GL_IMAGE_R8: case BRIGHTON_GL_IMAGE_A8: return 1;
    case BRIGHTON_GL_IMAGE_X1R5G5B5: case BRIGHTON_GL_IMAGE_LA8: case BRIGHTON_GL_IMAGE_R5G6B5:
    case BRIGHTON_GL_IMAGE_RG8: case BRIGHTON_GL_IMAGE_UYVY: case BRIGHTON_GL_IMAGE_YUYV: return 2;
    case BRIGHTON_GL_IMAGE_RGBA: case BRIGHTON_GL_IMAGE_BGRA: return 4;
    default: return 0;
    }
}

void brighton_image_row(uint8_t *to, const uint8_t *from, uint32_t width, int format) {
    switch (format) {
    case BRIGHTON_GL_IMAGE_RGBA:
        memcpy(to, from, (size_t)width * 4);
        return;
    case BRIGHTON_GL_IMAGE_BGRA:
        /* a BGRA word swaps its low and third byte */
        for (uint32_t x = 0; x < width; x++) {
            uint32_t word;
            memcpy(&word, from + (size_t)x * 4, 4);
            word = (word & 0xFF00FF00u) | (word & 0xFFu) << 16 | (word >> 16 & 0xFFu);
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_X1R5G5B5:
        /* 16LE555 words, the top bit is unused so the sample is opaque */
        for (uint32_t x = 0; x < width; x++) {
            uint32_t word = from[(size_t)x * 2] | (uint32_t)from[(size_t)x * 2 + 1] << 8;
            uint32_t r = word >> 10 & 31, g = word >> 5 & 31, b = word & 31;
            r = r << 3 | r >> 2;
            g = g << 3 | g >> 2;
            b = b << 3 | b >> 2;
            word = r | g << 8 | b << 16 | 0xFF000000u;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_R5G6B5:
        for (uint32_t x = 0; x < width; x++) {
            uint32_t word = from[(size_t)x * 2] | (uint32_t)from[(size_t)x * 2 + 1] << 8;
            uint32_t r = word >> 11 & 31, g = word >> 5 & 63, b = word & 31;
            r = r << 3 | r >> 2;
            g = g << 2 | g >> 4;
            b = b << 3 | b >> 2;
            word = r | g << 8 | b << 16 | 0xFF000000u;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_A8:
        /* ES2 alpha textures have zero RGB and keep the mask in alpha */
        for (uint32_t x = 0; x < width; x++) {
            const uint32_t word = (uint32_t)from[x] << 24;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_LA8:
        /* ES2 luminance alpha samples as (L, L, L, A), the alpha byte is the label coverage */
        for (uint32_t x = 0; x < width; x++) {
            const uint32_t word = from[(size_t)x * 2] * 0x010101u | (uint32_t)from[(size_t)x * 2 + 1] << 24;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_R8:
        for (uint32_t x = 0; x < width; x++) {
            const uint32_t word = from[x] | 0xFF000000u;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_RG8:
        for (uint32_t x = 0; x < width; x++) {
            const uint32_t word = from[(size_t)x * 2] | (uint32_t)from[(size_t)x * 2 + 1] << 8 | 0xFF000000u;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
        return;
    case BRIGHTON_GL_IMAGE_UYVY:
        brighton_pixel_yuv_row(BRIGHTON_PIXEL_UYVY, from, width, to);
        return;
    case BRIGHTON_GL_IMAGE_YUYV:
        brighton_pixel_yuv_row(BRIGHTON_PIXEL_YUYV, from, width, to);
        return;
    default:
        /* ES2 luminance samples as (L, L, L, 1) */
        for (uint32_t x = 0; x < width; x++) {
            const uint32_t word = from[x] * 0x010101u | 0xFF000000u;
            memcpy(to + (size_t)x * 4, &word, 4);
        }
    }
}
