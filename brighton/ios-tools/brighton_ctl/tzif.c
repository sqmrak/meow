#include "tzif.h"

#include <string.h>

static int64_t be32(const uint8_t *bytes) {
    return (int32_t)((uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 | (uint32_t)bytes[2] << 8 | bytes[3]);
}

int tzif_offset(const uint8_t *data, size_t size, int64_t now, int32_t *offset) {
    if (!data || !offset || size < 44 || memcmp(data, "TZif", 4) != 0) return -1;
    uint64_t times = (uint64_t)be32(data + 32), types = (uint64_t)be32(data + 36);
    if (times > 4096 || types < 1 || types > 256) return -1;
    uint64_t kinds = 44 + times * 4, infos = kinds + times;
    if (infos + types * 6 > size) return -1;
    uint64_t type = 0;
    for (uint64_t index = 0; index < times; index++) {
        if (be32(data + 44 + index * 4) > now) break;
        type = data[kinds + index];
    }
    if (type >= types) return -1;
    *offset = (int32_t)be32(data + infos + type * 6);
    return 0;
}
