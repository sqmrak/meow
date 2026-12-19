#ifndef BRIGHTON_HOST_VIDEO_H
#define BRIGHTON_HOST_VIDEO_H

#include <stddef.h>
#include <stdint.h>

/* Native H.264 encoder available to the guest's VideoToolbox bridge. */
typedef struct brighton_h264_encoder brighton_h264_encoder;

enum {
    BRIGHTON_VIDEO_BGRA = 1,
    BRIGHTON_VIDEO_NV12 = 2
};

brighton_h264_encoder *brighton_h264_create(int width, int height, int frames_per_second, int bit_rate);
int brighton_h264_encode(brighton_h264_encoder *encoder, const uint8_t *plane0, const uint8_t *plane1,
    int stride0, int stride1, int format, int width, int height, int64_t timestamp_us, int force_key,
    const uint8_t **packet, size_t *packet_size, int *keyframe);
void brighton_h264_destroy(brighton_h264_encoder *encoder);

#endif
