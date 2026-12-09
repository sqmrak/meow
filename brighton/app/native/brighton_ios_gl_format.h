#ifndef BRIGHTON_IOS_GL_FORMAT_H
#define BRIGHTON_IOS_GL_FORMAT_H

#include <stddef.h>
#include <stdint.h>

/* texture formats of the ios ES2 and ES1 drivers and the ES 3.1 host formats that hold them. the tables use plain
   enumerants and no GL header, so they build and test without a GL driver */

#define BRIGHTON_PIXEL_OK 0
#define BRIGHTON_PIXEL_UNSUPPORTED (-1)
#define BRIGHTON_PIXEL_SIZE (-2)

/* ES3 core has no luminance or alpha storage for float types and no unsized form of them, so the host holds them in
   red or red/green and the sampler swizzles back to what ES2 samples: (L, L, L, 1), (0, 0, 0, A) and (L, L, L, A) */
enum { BRIGHTON_SWIZZLE_NONE = 0, BRIGHTON_SWIZZLE_LUMINANCE = 1, BRIGHTON_SWIZZLE_ALPHA = 2, BRIGHTON_SWIZZLE_LUMINANCE_ALPHA = 3 };

/* what the cpu does to ios rows before the host sees them */
enum { BRIGHTON_PIXEL_COPY = 0, BRIGHTON_PIXEL_BGRA, BRIGHTON_PIXEL_UYVY, BRIGHTON_PIXEL_YUYV };

struct brighton_pixel_format {
    /* bytes of one pixel in ios memory, and in the buffer handed to the host (4 for a decoded 422 pixel) */
    uint32_t ios_pixel, host_pixel;
    uint32_t internal_format, format, type;
    uint8_t swizzle, convert, depth;
};

/* the host upload of an ios (format, type) pair, UNSUPPORTED when the ios driver has no such texture */
int brighton_pixel_format(uint32_t format, uint32_t type, struct brighton_pixel_format *out);

/* glTexImage2D takes the internal format of its format, BGRA also as RGBA, 422 also as RGB */
int brighton_pixel_internal_ok(uint32_t internal_format, uint32_t format);

/* a luminance or alpha byte upload into a level the host stores in red or red/green (made by glTexStorage2DEXT)
   must name the red and green formats, so the level has to be asked first */
int brighton_pixel_level_dependent(const struct brighton_pixel_format *format);
void brighton_pixel_for_level(struct brighton_pixel_format *format, uint32_t level_internal_format);

/* sized formats of EXT_texture_storage */
struct brighton_storage_format {
    uint32_t internal_format;
    uint8_t swizzle, pvrtc;
};
int brighton_storage_format(uint32_t ios_internal_format, struct brighton_storage_format *out);

/* APPLE_rgb_422 rows to rgba bytes, BT.601 video range. an odd width gives its last pixel a neutral Cr */
void brighton_pixel_yuv_row(int convert, const uint8_t *from, uint32_t width, uint8_t *rgba);

/* OES_compressed_paletted_texture: a palette, then the indices of `levels` images, each level half the size of the one before */
#define BRIGHTON_PALETTE_FIRST 0x8B90
#define BRIGHTON_PALETTE_COUNT 10
#define BRIGHTON_PALETTE_MAX_LEVELS 14
int brighton_palette_known(uint32_t format);
/* bytes of the data for `levels` levels, 0 when the format or the sizes are not valid */
size_t brighton_palette_size(uint32_t format, uint32_t width, uint32_t height, uint32_t levels);
/* bytes of the palette and of one level's indices */
size_t brighton_palette_table_size(uint32_t format);
size_t brighton_palette_level_size(uint32_t format, uint32_t width, uint32_t height);
/* rgba is width * height * 4 bytes, rows top first */
int brighton_palette_expand(uint32_t format, const uint8_t *palette, const uint8_t *indices, uint32_t width, uint32_t height, uint8_t *rgba);

/* ios pixel formats of an IOSurface upload, stride counts bytes of the ios format */
enum {
    BRIGHTON_GL_IMAGE_RGBA = 0,
    BRIGHTON_GL_IMAGE_BGRA = 1,
    BRIGHTON_GL_IMAGE_L8 = 2,
    BRIGHTON_GL_IMAGE_X1R5G5B5 = 3,
    BRIGHTON_GL_IMAGE_LA8 = 4,
    BRIGHTON_GL_IMAGE_R5G6B5 = 5,
    /* red and red/green samples are (R, 0, 0, 1) and (R, G, 0, 1) like EXT_texture_rg */
    BRIGHTON_GL_IMAGE_R8 = 6,
    BRIGHTON_GL_IMAGE_RG8 = 7,
    /* '2vuy' (Cb Y0 Cr Y1) and 'yuvs' (Y0 Cb Y1 Cr) */
    BRIGHTON_GL_IMAGE_UYVY = 8,
    BRIGHTON_GL_IMAGE_YUYV = 9,
    BRIGHTON_GL_IMAGE_A8 = 10,
    BRIGHTON_GL_IMAGE_LAST = BRIGHTON_GL_IMAGE_A8
};

/* bytes of one pixel of an image format, 0 for a number that is none */
size_t brighton_image_unit(int format);

/* rgba bytes for one row of ios pixels, the host is little endian */
void brighton_image_row(uint8_t *rgba, const uint8_t *from, uint32_t width, int format);

#endif
