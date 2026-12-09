#ifndef BRIGHTON_PVRTC_H
#define BRIGHTON_PVRTC_H

#include <stddef.h>
#include <stdint.h>

/* PVRTC1 formats of IMG_texture_compression_pvrtc */
#define BRIGHTON_PVRTC_RGB_4BPP 0x8C00
#define BRIGHTON_PVRTC_RGB_2BPP 0x8C01
#define BRIGHTON_PVRTC_RGBA_4BPP 0x8C02
#define BRIGHTON_PVRTC_RGBA_2BPP 0x8C03

enum brighton_pvrtc_status {
    BRIGHTON_PVRTC_OK = 0,
    BRIGHTON_PVRTC_FORMAT = -1,
    BRIGHTON_PVRTC_SIZE = -2
};

/* bytes of one mip level, 0 for a format that is not decoded; minimum 8 by 8 texels for 4 bpp, 16 by 8 for 2 bpp */
size_t brighton_pvrtc_size(uint32_t format, uint32_t width, uint32_t height);

/* rgba is width * height * 4 bytes, rows top first; the data must be exactly brighton_pvrtc_size bytes
   width and height are powers of two, as the hardware requires */
int brighton_pvrtc_decode(uint32_t format, uint32_t width, uint32_t height, const uint8_t *data, size_t size, uint8_t *rgba);

#endif
