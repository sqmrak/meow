#include "brighton_ios_gl_format.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); exit(1); } } while (0)

enum { ALPHA = 0x1906, LUMINANCE = 0x1909, LUMINANCE_ALPHA = 0x190A, RGB = 0x1907, RGBA = 0x1908, BGRA = 0x80E1, RED = 0x1903, RG = 0x8227 };
enum { UBYTE = 0x1401, USHORT = 0x1403, UINT = 0x1405, FLOAT = 0x1406, HALF_OES = 0x8D61, HALF = 0x140B, S565 = 0x8363, S4444 = 0x8033, S5551 = 0x8034 };

struct pixel_case {
    uint32_t format, type;
    uint32_t ios_pixel, host_pixel, internal_format, host_format, host_type;
    uint8_t swizzle, convert;
};

static void formats(void) {
    static const struct pixel_case cases[] = {
        {RGBA, UBYTE, 4, 4, RGBA, RGBA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGB, UBYTE, 3, 3, RGB, RGB, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {LUMINANCE, UBYTE, 1, 1, LUMINANCE, LUMINANCE, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {ALPHA, UBYTE, 1, 1, ALPHA, ALPHA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {LUMINANCE_ALPHA, UBYTE, 2, 2, LUMINANCE_ALPHA, LUMINANCE_ALPHA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {BGRA, UBYTE, 4, 4, RGBA, RGBA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_BGRA},
        {RED, UBYTE, 1, 1, 0x8229, RED, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RG, UBYTE, 2, 2, 0x822B, RG, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGB, S565, 2, 2, RGB, RGB, S565, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGBA, S4444, 2, 2, RGBA, RGBA, S4444, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGBA, S5551, 2, 2, RGBA, RGBA, S5551, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGBA, FLOAT, 16, 16, 0x8814, RGBA, FLOAT, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {RGB, HALF_OES, 6, 6, 0x881B, RGB, HALF, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {LUMINANCE, FLOAT, 4, 4, 0x822E, RED, FLOAT, BRIGHTON_SWIZZLE_LUMINANCE, BRIGHTON_PIXEL_COPY},
        {ALPHA, HALF_OES, 2, 2, 0x822D, RED, HALF, BRIGHTON_SWIZZLE_ALPHA, BRIGHTON_PIXEL_COPY},
        {LUMINANCE_ALPHA, FLOAT, 8, 8, 0x8230, RG, FLOAT, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA, BRIGHTON_PIXEL_COPY},
        {LUMINANCE_ALPHA, HALF_OES, 4, 4, 0x822F, RG, HALF, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA, BRIGHTON_PIXEL_COPY},
        {RG, FLOAT, 8, 8, 0x8230, RG, FLOAT, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {0x1902, USHORT, 2, 2, 0x1902, 0x1902, USHORT, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {0x1902, UINT, 4, 4, 0x1902, 0x1902, UINT, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {0x84F9, 0x84FA, 4, 4, 0x84F9, 0x84F9, 0x84FA, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_COPY},
        {0x8A1F, 0x85BA, 2, 4, RGBA, RGBA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_UYVY},
        {0x85B9, 0x85BB, 2, 4, RGBA, RGBA, UBYTE, BRIGHTON_SWIZZLE_NONE, BRIGHTON_PIXEL_YUYV},
    };
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        struct brighton_pixel_format f;
        CHECK(brighton_pixel_format(cases[i].format, cases[i].type, &f) == BRIGHTON_PIXEL_OK);
        CHECK(f.ios_pixel == cases[i].ios_pixel && f.host_pixel == cases[i].host_pixel);
        CHECK(f.internal_format == cases[i].internal_format && f.format == cases[i].host_format && f.type == cases[i].host_type);
        CHECK(f.swizzle == cases[i].swizzle && f.convert == cases[i].convert);
    }
    static const uint32_t refused[][2] = {
        {BGRA, FLOAT}, {BGRA, S5551}, {RGB, S4444}, {RGBA, S565}, {LUMINANCE, USHORT}, {LUMINANCE, S565},
        {0x1902, UBYTE}, {0x1902, FLOAT}, {0x84F9, UINT}, {0x8A1F, UBYTE}, {0x1234, UBYTE}, {RGBA, 0x1234}, {0, 0},
    };
    for (unsigned i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
        struct brighton_pixel_format f;
        CHECK(brighton_pixel_format(refused[i][0], refused[i][1], &f) == BRIGHTON_PIXEL_UNSUPPORTED);
        CHECK(f.ios_pixel == 0 && f.internal_format == 0);
    }
}

static void internal_formats(void) {
    CHECK(brighton_pixel_internal_ok(RGBA, RGBA) && brighton_pixel_internal_ok(RED, RED));
    CHECK(brighton_pixel_internal_ok(RGBA, BGRA) && brighton_pixel_internal_ok(BGRA, BGRA));
    CHECK(!brighton_pixel_internal_ok(RGB, BGRA) && !brighton_pixel_internal_ok(RGB, RGBA) && !brighton_pixel_internal_ok(0x8229, RED));
    CHECK(brighton_pixel_internal_ok(RGB, 0x8A1F) && brighton_pixel_internal_ok(0x8A1F, 0x85B9) && !brighton_pixel_internal_ok(RGBA, 0x8A1F));
}

static void level_formats(void) {
    struct brighton_pixel_format f;
    CHECK(brighton_pixel_format(LUMINANCE, UBYTE, &f) == 0 && brighton_pixel_level_dependent(&f));
    brighton_pixel_for_level(&f, 0x8229);
    CHECK(f.format == RED);
    CHECK(brighton_pixel_format(ALPHA, UBYTE, &f) == 0);
    brighton_pixel_for_level(&f, LUMINANCE);
    CHECK(f.format == ALPHA);
    CHECK(brighton_pixel_format(LUMINANCE_ALPHA, UBYTE, &f) == 0);
    brighton_pixel_for_level(&f, 0x8229);
    CHECK(f.format == LUMINANCE_ALPHA);
    brighton_pixel_for_level(&f, 0x822B);
    CHECK(f.format == RG);
    CHECK(brighton_pixel_format(LUMINANCE, FLOAT, &f) == 0 && !brighton_pixel_level_dependent(&f));
    brighton_pixel_for_level(&f, 0x8229);
    CHECK(f.format == RED && f.type == FLOAT);
    CHECK(brighton_pixel_format(RGBA, UBYTE, &f) == 0 && !brighton_pixel_level_dependent(&f));
}

static void storage_formats(void) {
    struct brighton_storage_format s;
    CHECK(brighton_storage_format(0x803C, &s) == 0 && s.internal_format == 0x8229 && s.swizzle == BRIGHTON_SWIZZLE_ALPHA && !s.pvrtc);
    CHECK(brighton_storage_format(0x8040, &s) == 0 && s.internal_format == 0x8229 && s.swizzle == BRIGHTON_SWIZZLE_LUMINANCE);
    CHECK(brighton_storage_format(0x8045, &s) == 0 && s.internal_format == 0x822B && s.swizzle == BRIGHTON_SWIZZLE_LUMINANCE_ALPHA);
    CHECK(brighton_storage_format(0x881F, &s) == 0 && s.internal_format == 0x822F);
    CHECK(brighton_storage_format(0x8819, &s) == 0 && s.internal_format == 0x8230);
    CHECK(brighton_storage_format(0x93A1, &s) == 0 && s.internal_format == 0x8058);
    CHECK(brighton_storage_format(0x81A7, &s) == 0 && s.internal_format == 0x81A6);
    CHECK(brighton_storage_format(0x8058, &s) == 0 && s.internal_format == 0x8058 && s.swizzle == BRIGHTON_SWIZZLE_NONE);
    for (uint32_t pvrtc = 0x8C00; pvrtc <= 0x8C03; pvrtc++) CHECK(brighton_storage_format(pvrtc, &s) == 0 && s.internal_format == 0x8058 && s.pvrtc);
    CHECK(brighton_storage_format(0x8C04, &s) == BRIGHTON_PIXEL_UNSUPPORTED && s.internal_format == 0);
    CHECK(brighton_storage_format(0x1234, &s) == BRIGHTON_PIXEL_UNSUPPORTED);
    CHECK(brighton_storage_format(RGBA, &s) == BRIGHTON_PIXEL_UNSUPPORTED);
}

static void yuv(void) {
    uint8_t rgba[16];
    /* '2vuy': Cb Y0 Cr Y1, a neutral chroma keeps luma grey, video range 16 is black and 235 white */
    const uint8_t uyvy[] = {128, 16, 128, 235};
    brighton_pixel_yuv_row(BRIGHTON_PIXEL_UYVY, uyvy, 2, rgba);
    static const uint8_t black_white[] = {0, 0, 0, 255, 255, 255, 255, 255};
    CHECK(memcmp(rgba, black_white, 8) == 0);
    /* 'yuvs': Y0 Cb Y1 Cr gives the same pixels */
    const uint8_t yuvs[] = {16, 128, 235, 128};
    memset(rgba, 0, sizeof(rgba));
    brighton_pixel_yuv_row(BRIGHTON_PIXEL_YUYV, yuvs, 2, rgba);
    CHECK(memcmp(rgba, black_white, 8) == 0);
    /* a red chroma raises red and lowers green and blue */
    const uint8_t red[] = {90, 81, 240, 81};
    brighton_pixel_yuv_row(BRIGHTON_PIXEL_UYVY, red, 2, rgba);
    CHECK(rgba[0] > 200 && rgba[1] < 60 && rgba[2] < 60 && rgba[3] == 255);
    CHECK(rgba[0] == rgba[4] && rgba[1] == rgba[5] && rgba[2] == rgba[6]);
    /* an odd width has no second luma and no Cr for the last pixel, which takes a neutral one; nothing past it is written */
    memset(rgba, 0xA5, sizeof(rgba));
    const uint8_t odd[] = {128, 235, 128, 16, 128, 81};
    brighton_pixel_yuv_row(BRIGHTON_PIXEL_UYVY, odd, 3, rgba);
    CHECK(rgba[0] == 255 && rgba[4] == 0 && rgba[8] == 76 && rgba[9] == 76 && rgba[10] == 76 && rgba[11] == 255);
    for (unsigned i = 12; i < 16; i++) CHECK(rgba[i] == 0xA5);
}

static void palettes(void) {
    CHECK(!brighton_palette_known(0x8B8F) && brighton_palette_known(0x8B90) && brighton_palette_known(0x8B99) && !brighton_palette_known(0x8B9A));
    CHECK(brighton_palette_table_size(0x8B90) == 48 && brighton_palette_table_size(0x8B91) == 64 && brighton_palette_table_size(0x8B92) == 32);
    CHECK(brighton_palette_table_size(0x8B95) == 768 && brighton_palette_table_size(0x8B96) == 1024 && brighton_palette_table_size(0x8B97) == 512);
    CHECK(brighton_palette_table_size(0x8B9A) == 0);
    CHECK(brighton_palette_level_size(0x8B90, 2, 2) == 2 && brighton_palette_level_size(0x8B90, 1, 1) == 1 && brighton_palette_level_size(0x8B90, 3, 3) == 5);
    CHECK(brighton_palette_level_size(0x8B95, 3, 3) == 9 && brighton_palette_level_size(0x8B95, 0, 3) == 0);
    CHECK(brighton_palette_size(0x8B90, 2, 2, 1) == 50 && brighton_palette_size(0x8B90, 2, 2, 2) == 51);
    CHECK(brighton_palette_size(0x8B90, 4, 1, 3) == 48 + 2 + 1 + 1);
    CHECK(brighton_palette_size(0x8B90, 2, 2, 0) == 0 && brighton_palette_size(0x8B90, 0, 2, 1) == 0);
    CHECK(brighton_palette_size(0x8B90, 2, 2, BRIGHTON_PALETTE_MAX_LEVELS + 1) == 0 && brighton_palette_size(0x1234, 2, 2, 1) == 0);

    uint8_t palette[1024] = {0}, indices[16] = {0}, rgba[16];
    for (unsigned i = 0; i < 16; i++) {
        palette[i * 3] = (uint8_t)(i * 16);
        palette[i * 3 + 1] = (uint8_t)(255 - i);
        palette[i * 3 + 2] = (uint8_t)i;
    }
    /* the first texel of a byte is its high nibble */
    indices[0] = 0x1F;
    indices[1] = 0x20;
    CHECK(brighton_palette_expand(0x8B90, palette, indices, 2, 2, rgba) == 0);
    CHECK(rgba[0] == 16 && rgba[1] == 254 && rgba[2] == 1 && rgba[3] == 255);
    CHECK(rgba[4] == 240 && rgba[5] == 240 && rgba[6] == 15 && rgba[7] == 255);
    CHECK(rgba[8] == 32 && rgba[12] == 0);
    /* an odd texel count leaves the low nibble of the last byte unused */
    CHECK(brighton_palette_expand(0x8B90, palette, indices, 3, 1, rgba) == 0 && rgba[8] == 32);

    memset(palette, 0, sizeof(palette));
    palette[0] = 0x00; palette[1] = 0xF8;
    palette[2] = 0xE0; palette[3] = 0x07;
    palette[4] = 0x1F; palette[5] = 0x00;
    memset(indices, 0, sizeof(indices));
    indices[1] = 1;
    indices[2] = 2;
    CHECK(brighton_palette_expand(0x8B97, palette, indices, 3, 1, rgba) == 0);
    CHECK(rgba[0] == 255 && rgba[1] == 0 && rgba[2] == 0 && rgba[3] == 255);
    CHECK(rgba[4] == 0 && rgba[5] == 255 && rgba[6] == 0);
    CHECK(rgba[8] == 0 && rgba[9] == 0 && rgba[10] == 255);
    /* rgba4 and rgb5_a1 keep their alpha */
    palette[0] = 0x0F; palette[1] = 0xF0;
    palette[2] = 0x00; palette[3] = 0x50;
    CHECK(brighton_palette_expand(0x8B98, palette, indices, 2, 1, rgba) == 0);
    CHECK(rgba[0] == 255 && rgba[1] == 0 && rgba[2] == 0 && rgba[3] == 255 && rgba[7] == 0);
    palette[0] = 0x01; palette[1] = 0xF8;
    palette[2] = 0x00; palette[3] = 0xF8;
    CHECK(brighton_palette_expand(0x8B99, palette, indices, 2, 1, rgba) == 0);
    CHECK(rgba[0] == 255 && rgba[3] == 255 && rgba[4] == 255 && rgba[7] == 0);
    CHECK(brighton_palette_expand(0x8B9A, palette, indices, 2, 1, rgba) == BRIGHTON_PIXEL_UNSUPPORTED);
    CHECK(brighton_palette_expand(0x8B90, NULL, indices, 2, 1, rgba) == BRIGHTON_PIXEL_UNSUPPORTED);
}

static void images(void) {
    CHECK(brighton_image_unit(-1) == 0 && brighton_image_unit(BRIGHTON_GL_IMAGE_LAST + 1) == 0);
    CHECK(brighton_image_unit(BRIGHTON_GL_IMAGE_RGBA) == 4 && brighton_image_unit(BRIGHTON_GL_IMAGE_R8) == 1);
    CHECK(brighton_image_unit(BRIGHTON_GL_IMAGE_RG8) == 2 && brighton_image_unit(BRIGHTON_GL_IMAGE_UYVY) == 2 && brighton_image_unit(BRIGHTON_GL_IMAGE_R5G6B5) == 2);
    uint8_t rgba[8];
    const uint8_t bgra[] = {1, 2, 3, 4, 5, 6, 7, 8};
    brighton_image_row(rgba, bgra, 2, BRIGHTON_GL_IMAGE_BGRA);
    static const uint8_t swapped[] = {3, 2, 1, 4, 7, 6, 5, 8};
    CHECK(memcmp(rgba, swapped, 8) == 0);
    brighton_image_row(rgba, bgra, 2, BRIGHTON_GL_IMAGE_RGBA);
    CHECK(memcmp(rgba, bgra, 8) == 0);
    const uint8_t gray[] = {7, 200};
    brighton_image_row(rgba, gray, 2, BRIGHTON_GL_IMAGE_L8);
    static const uint8_t gray_rgba[] = {7, 7, 7, 255, 200, 200, 200, 255};
    CHECK(memcmp(rgba, gray_rgba, 8) == 0);
    CHECK(brighton_image_unit(BRIGHTON_GL_IMAGE_A8) == 1);
    const uint8_t mask[] = {0, 128};
    brighton_image_row(rgba, mask, 2, BRIGHTON_GL_IMAGE_A8);
    static const uint8_t mask_rgba[] = {0, 0, 0, 0, 0, 0, 0, 128};
    CHECK(memcmp(rgba, mask_rgba, sizeof(mask_rgba)) == 0);
    brighton_image_row(rgba, gray, 2, BRIGHTON_GL_IMAGE_R8);
    static const uint8_t red_rgba[] = {7, 0, 0, 255, 200, 0, 0, 255};
    CHECK(memcmp(rgba, red_rgba, 8) == 0);
    brighton_image_row(rgba, gray, 1, BRIGHTON_GL_IMAGE_LA8);
    static const uint8_t la_rgba[] = {7, 7, 7, 200};
    CHECK(memcmp(rgba, la_rgba, 4) == 0);
    brighton_image_row(rgba, gray, 1, BRIGHTON_GL_IMAGE_RG8);
    static const uint8_t rg_rgba[] = {7, 200, 0, 255};
    CHECK(memcmp(rgba, rg_rgba, 4) == 0);
    /* 16LE words: 0x7FFF is white in 555 and 0xFFFF white in 565, red sits in the high bits */
    const uint8_t x555[] = {0xFF, 0x7F, 0x00, 0x7C};
    brighton_image_row(rgba, x555, 2, BRIGHTON_GL_IMAGE_X1R5G5B5);
    static const uint8_t x555_rgba[] = {255, 255, 255, 255, 255, 0, 0, 255};
    CHECK(memcmp(rgba, x555_rgba, 8) == 0);
    const uint8_t r565[] = {0xFF, 0xFF, 0x00, 0xF8};
    brighton_image_row(rgba, r565, 2, BRIGHTON_GL_IMAGE_R5G6B5);
    static const uint8_t r565_rgba[] = {255, 255, 255, 255, 255, 0, 0, 255};
    CHECK(memcmp(rgba, r565_rgba, 8) == 0);
    const uint8_t uyvy[] = {128, 16, 128, 235};
    brighton_image_row(rgba, uyvy, 2, BRIGHTON_GL_IMAGE_UYVY);
    static const uint8_t black_white[] = {0, 0, 0, 255, 255, 255, 255, 255};
    CHECK(memcmp(rgba, black_white, 8) == 0);
}

int main(void) {
    formats();
    internal_formats();
    level_formats();
    storage_formats();
    yuv();
    palettes();
    images();
    puts("ios gl format checks passed");
    return 0;
}
