#ifndef BRIGHTON_CTL_TZIF_H
#define BRIGHTON_CTL_TZIF_H

#include <stddef.h>
#include <stdint.h>

/* the utc offset in seconds a tzif zone file gives at `now`. 0 on success, -1 when the data is not a tzif file or is cut short */
int tzif_offset(const uint8_t *data, size_t size, int64_t now, int32_t *offset);

#endif
