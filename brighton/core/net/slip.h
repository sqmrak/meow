#ifndef BRIGHTON_SLIP_H
#define BRIGHTON_SLIP_H

#include <stddef.h>
#include <stdint.h>

/* rfc 1055 framing for ip packets on the ios uart. an END byte closes
   every frame and also opens it, so line noise before the first packet ends
   up in a frame that fails to parse instead of in front of a real one */

#define BRIGHTON_SLIP_END 0xc0
#define BRIGHTON_SLIP_ESC 0xdb
#define BRIGHTON_SLIP_ESC_END 0xdc
#define BRIGHTON_SLIP_ESC_ESC 0xdd
#define BRIGHTON_SLIP_FRAME_MAX 2048

/* worst case: every byte escaped, plus the two END bytes */
#define BRIGHTON_SLIP_ENCODED_MAX(length) (2 * (length) + 2)

typedef enum {
    BRIGHTON_SLIP_MORE = 0,      /* the byte was consumed, no frame yet */
    BRIGHTON_SLIP_FRAME = 1,     /* frame and length hold a complete packet */
    BRIGHTON_SLIP_OVERSIZE = -1, /* the frame outgrew the buffer and was dropped */
    BRIGHTON_SLIP_BAD_ESCAPE = -2 /* ESC was followed by a byte rfc 1055 does not define */
} brighton_slip_result;

typedef struct {
    uint8_t frame[BRIGHTON_SLIP_FRAME_MAX];
    size_t length;
    int escaped;
    int discarding; /* skip to the next END after an error */
    int delivered;  /* frame holds the last packet, the next byte starts over */
} brighton_slip_decoder;

void brighton_slip_decoder_reset(brighton_slip_decoder *decoder);

/* feeds one byte. after BRIGHTON_SLIP_FRAME the packet is in decoder->frame
   for decoder->length bytes until the next call. empty frames are skipped */
brighton_slip_result brighton_slip_decode(brighton_slip_decoder *decoder, uint8_t byte);

/* returns the encoded length, or 0 when capacity cannot hold the frame */
size_t brighton_slip_encode(const uint8_t *packet, size_t length, uint8_t *out, size_t capacity);

#endif
