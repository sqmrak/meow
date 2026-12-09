#include "slip.h"

void brighton_slip_decoder_reset(brighton_slip_decoder *decoder) {
    decoder->length = 0;
    decoder->escaped = 0;
    decoder->discarding = 0;
    decoder->delivered = 0;
}

brighton_slip_result brighton_slip_decode(brighton_slip_decoder *decoder, uint8_t byte) {
    if (decoder->delivered) brighton_slip_decoder_reset(decoder);
    if (byte == BRIGHTON_SLIP_END) {
        int complete = !decoder->discarding && !decoder->escaped && decoder->length > 0;
        size_t length = decoder->length;
        brighton_slip_decoder_reset(decoder);
        if (!complete) return BRIGHTON_SLIP_MORE;
        decoder->length = length;
        decoder->delivered = 1;
        return BRIGHTON_SLIP_FRAME;
    }
    if (decoder->discarding) return BRIGHTON_SLIP_MORE;
    if (decoder->escaped) {
        decoder->escaped = 0;
        if (byte == BRIGHTON_SLIP_ESC_END) byte = BRIGHTON_SLIP_END;
        else if (byte == BRIGHTON_SLIP_ESC_ESC) byte = BRIGHTON_SLIP_ESC;
        else {
            decoder->discarding = 1;
            return BRIGHTON_SLIP_BAD_ESCAPE;
        }
    } else if (byte == BRIGHTON_SLIP_ESC) {
        decoder->escaped = 1;
        return BRIGHTON_SLIP_MORE;
    }
    if (decoder->length == sizeof decoder->frame) {
        decoder->discarding = 1;
        return BRIGHTON_SLIP_OVERSIZE;
    }
    decoder->frame[decoder->length++] = byte;
    return BRIGHTON_SLIP_MORE;
}

size_t brighton_slip_encode(const uint8_t *packet, size_t length, uint8_t *out, size_t capacity) {
    if (!packet || !length || !out) return 0;
    size_t used = 0;
    if (capacity < 2) return 0;
    out[used++] = BRIGHTON_SLIP_END;
    for (size_t i = 0; i < length; ++i) {
        uint8_t byte = packet[i];
        int escape = byte == BRIGHTON_SLIP_END || byte == BRIGHTON_SLIP_ESC;
        if (used + (escape ? 2u : 1u) + 1u > capacity) return 0;
        if (escape) {
            out[used++] = BRIGHTON_SLIP_ESC;
            out[used++] = byte == BRIGHTON_SLIP_END ? BRIGHTON_SLIP_ESC_END : BRIGHTON_SLIP_ESC_ESC;
        } else {
            out[used++] = byte;
        }
    }
    out[used++] = BRIGHTON_SLIP_END;
    return used;
}
