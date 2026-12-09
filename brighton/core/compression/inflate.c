#include "include/brighton_inflate.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

int brighton_inflate_raw(const uint8_t *input, size_t length, uint8_t *output, size_t capacity) {
    if (!input || !length || !output || !capacity || length > UINT_MAX || capacity > UINT_MAX) return -1;
    z_stream stream = {0};
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)length;
    stream.next_out = output;
    stream.avail_out = (uInt)capacity;
    if (inflateInit2(&stream, -15) != Z_OK) return -3;
    int status = inflate(&stream, Z_FINISH);
    int succeeded = status == Z_STREAM_END && stream.total_out == capacity;
    int cleaned = inflateEnd(&stream);
    if (succeeded && cleaned == Z_OK) return 0;
    memset(output, 0, capacity);
    return -3;
}

struct brighton_inflater {
    z_stream stream;
};

brighton_inflater *brighton_inflater_create(void) {
    brighton_inflater *inflater = calloc(1, sizeof(*inflater));
    if (!inflater) return NULL;
    if (inflateInit2(&inflater->stream, -15) != Z_OK) {
        free(inflater);
        return NULL;
    }
    return inflater;
}

int brighton_inflater_run(brighton_inflater *inflater, const uint8_t *input, size_t length, size_t *used,
    uint8_t *output, size_t capacity, size_t *produced) {
    if (used) *used = 0;
    if (produced) *produced = 0;
    if (!inflater || !used || !produced || !output || !capacity || length > UINT_MAX || capacity > UINT_MAX || (length && !input)) return -1;
    inflater->stream.next_in = (Bytef *)input;
    inflater->stream.avail_in = (uInt)length;
    inflater->stream.next_out = output;
    inflater->stream.avail_out = (uInt)capacity;
    int status = inflate(&inflater->stream, Z_NO_FLUSH);
    *used = length - inflater->stream.avail_in;
    *produced = capacity - inflater->stream.avail_out;
    if (status == Z_STREAM_END) return 1;
    if (status == Z_OK || status == Z_BUF_ERROR) return 0;
    return -3;
}

void brighton_inflater_destroy(brighton_inflater *inflater) {
    if (!inflater) return;
    inflateEnd(&inflater->stream);
    free(inflater);
}
