/* the zip reader and the zone parser of ios-tools/brighton_ctl, on the host */
#include "tzif.h"
#include "zip.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

static int failures;
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); failures++; } } while (0)

typedef struct { const char *name; const uint8_t *data; size_t size; int deflate; uint32_t mode; } member;

static void le16(uint8_t *out, uint32_t value) { out[0] = (uint8_t)value; out[1] = (uint8_t)(value >> 8); }
static void le32(uint8_t *out, uint32_t value) { le16(out, value & 0xFFFF); le16(out + 2, value >> 16); }

/* writes a zip with the given members, `damage` flips one byte of the first member's data */
static void write_zip(const char *path, const member *members, size_t count, int damage) {
    FILE *file = fopen(path, "wb");
    uint8_t *central = calloc(1, 65536);
    size_t central_size = 0, offset = 0;
    for (size_t index = 0; index < count; index++) {
        const member *item = &members[index];
        uint8_t compressed[65536];
        size_t compressed_size = item->size;
        if (item->deflate) {
            z_stream stream;
            memset(&stream, 0, sizeof stream);
            deflateInit2(&stream, 9, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY);
            stream.next_in = (Bytef *)item->data; stream.avail_in = (uInt)item->size;
            stream.next_out = compressed; stream.avail_out = sizeof compressed;
            deflate(&stream, Z_FINISH);
            compressed_size = sizeof compressed - stream.avail_out;
            deflateEnd(&stream);
        } else memcpy(compressed, item->data, item->size);
        if (damage && index == 0 && compressed_size) compressed[compressed_size / 2] ^= 0x55;
        uint32_t crc = (uint32_t)crc32(crc32(0, Z_NULL, 0), item->data, (uInt)item->size);
        size_t name = strlen(item->name);
        uint8_t header[30] = {0};
        le32(header, 0x04034B50); le16(header + 4, 20); le16(header + 8, item->deflate ? 8 : 0);
        le32(header + 14, crc); le32(header + 18, (uint32_t)compressed_size); le32(header + 22, (uint32_t)item->size); le16(header + 26, (uint32_t)name);
        fwrite(header, 1, 30, file); fwrite(item->name, 1, name, file); fwrite(compressed, 1, compressed_size, file);
        uint8_t *entry = central + central_size;
        le32(entry, 0x02014B50); le16(entry + 4, 0x031E); le16(entry + 6, 20); le16(entry + 10, item->deflate ? 8 : 0);
        le32(entry + 16, crc); le32(entry + 20, (uint32_t)compressed_size); le32(entry + 24, (uint32_t)item->size); le16(entry + 28, (uint32_t)name);
        le32(entry + 38, item->mode << 16); le32(entry + 42, (uint32_t)offset);
        memcpy(entry + 46, item->name, name);
        central_size += 46 + name;
        offset += 30 + name + compressed_size;
    }
    fwrite(central, 1, central_size, file);
    uint8_t end[22] = {0};
    le32(end, 0x06054B50); le16(end + 8, (uint32_t)count); le16(end + 10, (uint32_t)count); le32(end + 12, (uint32_t)central_size); le32(end + 16, (uint32_t)offset);
    fwrite(end, 1, 22, file);
    fclose(file);
    free(central);
}

static const zip_entry *find(const zip_archive *archive, const char *name) {
    for (size_t index = 0; index < archive->count; index++) if (strcmp(archive->entries[index].name, name) == 0) return &archive->entries[index];
    return NULL;
}

static char *extract_all(zip_archive *archive, const zip_entry *entry, size_t *size, uint64_t limit) {
    char path[] = "/tmp/brighton-ctl-extract-XXXXXX";
    int descriptor = mkstemp(path);
    int status = zip_extract(archive, entry, descriptor, limit);
    char *bytes = NULL;
    *size = 0;
    if (status == 0) {
        off_t length = lseek(descriptor, 0, SEEK_END);
        lseek(descriptor, 0, SEEK_SET);
        bytes = malloc((size_t)length + 1);
        if (read(descriptor, bytes, (size_t)length) == length) *size = (size_t)length;
    }
    close(descriptor);
    unlink(path);
    return bytes;
}

static void zip_tests(void) {
    uint8_t big[20000];
    for (size_t index = 0; index < sizeof big; index++) big[index] = (uint8_t)(index * 7 % 251 + (index / 300));
    const char *text = "<plist>hello</plist>";
    member members[] = {{"Payload/", NULL, 0, 0, 040755}, {"Payload/A.app/Info.plist", (const uint8_t *)text, strlen(text), 1, 0100644},
        {"Payload/A.app/run", big, sizeof big, 1, 0100755}, {"Payload/A.app/raw.bin", big, 5000, 0, 0100644}, {"Payload/A.app/link", (const uint8_t *)"run", 3, 0, 0120755}};
    write_zip("/tmp/brighton-ctl.zip", members, 5, 0);
    zip_archive archive;
    CHECK(zip_open(&archive, "/tmp/brighton-ctl.zip") == 0 && archive.count == 5);
    const zip_entry *plist = find(&archive, "Payload/A.app/Info.plist"), *run = find(&archive, "Payload/A.app/run"), *raw = find(&archive, "Payload/A.app/raw.bin");
    CHECK(plist && run && raw && find(&archive, "Payload/")->directory);
    CHECK((find(&archive, "Payload/A.app/link")->mode & 0170000) == 0120000 && (run->mode & 0777) == 0755);
    size_t size = 0;
    char *bytes = extract_all(&archive, plist, &size, 1 << 20);
    CHECK(bytes && size == strlen(text) && memcmp(bytes, text, size) == 0);
    free(bytes);
    bytes = extract_all(&archive, run, &size, 1 << 20);
    CHECK(bytes && size == sizeof big && memcmp(bytes, big, size) == 0);
    free(bytes);
    bytes = extract_all(&archive, raw, &size, 1 << 20);
    CHECK(bytes && size == 5000 && memcmp(bytes, big, size) == 0);
    free(bytes);
    CHECK(extract_all(&archive, run, &size, 100) == NULL);
    char *small = zip_read(&archive, plist, 1024, &size);
    CHECK(small && size == strlen(text) && small[size] == 0);
    free(small);
    CHECK(zip_read(&archive, run, 1024, &size) == NULL);
    zip_close(&archive);

    /* a flipped byte fails the checksum or the deflate stream, a cut file does not open */
    write_zip("/tmp/brighton-ctl-damaged.zip", members + 2, 2, 1);
    CHECK(zip_open(&archive, "/tmp/brighton-ctl-damaged.zip") == 0);
    CHECK(extract_all(&archive, &archive.entries[0], &size, 1 << 20) == NULL);
    zip_close(&archive);
    FILE *file = fopen("/tmp/brighton-ctl.zip", "rb");
    uint8_t buffer[65536];
    size_t length = fread(buffer, 1, sizeof buffer, file);
    fclose(file);
    for (size_t cut = 0; cut < length; cut += length / 9 + 1) {
        file = fopen("/tmp/brighton-ctl-cut.zip", "wb");
        fwrite(buffer, 1, cut, file);
        fclose(file);
        CHECK(zip_open(&archive, "/tmp/brighton-ctl-cut.zip") != 0);
    }
    CHECK(zip_open(&archive, "/tmp/brighton-ctl-missing.zip") != 0);
    /* zip64 sizes and encrypted members are refused */
    buffer[length - 22 - 0] = buffer[length - 22];
    uint8_t copy[65536];
    memcpy(copy, buffer, length);
    for (size_t index = 0; index + 46 < length; index++) if (copy[index] == 0x50 && copy[index + 1] == 0x4B && copy[index + 2] == 1 && copy[index + 3] == 2) { le32(copy + index + 20, 0xFFFFFFFFu); break; }
    file = fopen("/tmp/brighton-ctl-zip64.zip", "wb");
    fwrite(copy, 1, length, file);
    fclose(file);
    CHECK(zip_open(&archive, "/tmp/brighton-ctl-zip64.zip") != 0);
    unlink("/tmp/brighton-ctl.zip"); unlink("/tmp/brighton-ctl-damaged.zip"); unlink("/tmp/brighton-ctl-cut.zip"); unlink("/tmp/brighton-ctl-zip64.zip");
}

static void path_tests(void) {
    const char *good[] = {"Payload/A.app/Info.plist", "a", "a/b/", "Payload/", "x.y/z", "...a/b", "a b/c d"};
    const char *bad[] = {"", "/a", "../a", "a/../b", "a/./b", "a//b", ".", "..", "a/..", "a\\b", "a/b\x01", "//", "a/\x7f", "./a"};
    for (size_t index = 0; index < sizeof good / sizeof good[0]; index++) CHECK(zip_safe_path(good[index]));
    for (size_t index = 0; index < sizeof bad / sizeof bad[0]; index++) CHECK(!zip_safe_path(bad[index]));
    char long_name[ZIP_NAME_MAX + 8];
    memset(long_name, 'a', sizeof long_name);
    long_name[sizeof long_name - 1] = 0;
    CHECK(!zip_safe_path(long_name));
    char long_part[300];
    memset(long_part, 'b', sizeof long_part);
    long_part[sizeof long_part - 1] = 0;
    CHECK(!zip_safe_path(long_part));
    CHECK(!zip_safe_path(NULL));
}

/* a zone with the standard time of 4 hours until a change and 3 hours after it, as the firmware's Moscow */
static void zone_tests(void) {
    uint8_t zone[200] = {0};
    memcpy(zone, "TZif2", 5);
    le32(zone + 32, 0); /* overwritten below in big endian */
    size_t offset = 20;
    const uint32_t counts[6] = {0, 0, 0, 3, 3, 8};
    for (int index = 0; index < 6; index++) {
        zone[offset++] = (uint8_t)(counts[index] >> 24); zone[offset++] = (uint8_t)(counts[index] >> 16);
        zone[offset++] = (uint8_t)(counts[index] >> 8); zone[offset++] = (uint8_t)counts[index];
    }
    const int32_t times[3] = {1000, 2000, 3000};
    for (int index = 0; index < 3; index++) {
        zone[offset++] = (uint8_t)((uint32_t)times[index] >> 24); zone[offset++] = (uint8_t)((uint32_t)times[index] >> 16);
        zone[offset++] = (uint8_t)((uint32_t)times[index] >> 8); zone[offset++] = (uint8_t)times[index];
    }
    zone[offset++] = 1; zone[offset++] = 2; zone[offset++] = 0;
    const int32_t types[3] = {10800, 14400, -3600};
    for (int index = 0; index < 3; index++) {
        zone[offset++] = (uint8_t)((uint32_t)types[index] >> 24); zone[offset++] = (uint8_t)((uint32_t)types[index] >> 16);
        zone[offset++] = (uint8_t)((uint32_t)types[index] >> 8); zone[offset++] = (uint8_t)types[index];
        zone[offset++] = 0; zone[offset++] = 0;
    }
    memcpy(zone + offset, "AAA\0BBB", 8);
    offset += 8;
    int32_t value = 0;
    CHECK(tzif_offset(zone, offset, 0, &value) == 0 && value == 10800);
    CHECK(tzif_offset(zone, offset, 1000, &value) == 0 && value == 14400);
    CHECK(tzif_offset(zone, offset, 2500, &value) == 0 && value == -3600);
    CHECK(tzif_offset(zone, offset, 3000, &value) == 0 && value == 10800);
    CHECK(tzif_offset(zone, offset, 4000000000LL, &value) == 0 && value == 10800);
    CHECK(tzif_offset(zone, offset - 20, 0, &value) != 0);
    CHECK(tzif_offset(zone, 40, 0, &value) != 0);
    zone[0] = 'X';
    CHECK(tzif_offset(zone, offset, 0, &value) != 0);
    CHECK(tzif_offset(NULL, 0, 0, &value) != 0 && tzif_offset(zone, offset, 0, NULL) != 0);
}

int main(void) {
    zip_tests();
    path_tests();
    zone_tests();
    if (failures) { fprintf(stderr, "%d checks failed\n", failures); return 1; }
    puts("ios ctl checks passed");
    return 0;
}
