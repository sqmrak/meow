#include "zip.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

static uint32_t le16(const uint8_t *bytes) { return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8; }
static uint32_t le32(const uint8_t *bytes) { return le16(bytes) | le16(bytes + 2) << 16; }

int zip_safe_path(const char *name) {
    if (!name || !name[0] || name[0] == '/') return 0;
    size_t length = strlen(name);
    if (length >= ZIP_NAME_MAX) return 0;
    if (name[length - 1] == '/') length--;
    if (length == 0) return 0;
    size_t start = 0;
    for (size_t index = 0; index <= length; index++) {
        unsigned char value = index < length ? (unsigned char)name[index] : 0;
        if (value == '\\' || (value < 0x20 && index < length) || value == 0x7F) return 0;
        if (index == length || value == '/') {
            size_t size = index - start;
            if (size == 0 || size > 255 || (size == 1 && name[start] == '.') || (size == 2 && name[start] == '.' && name[start + 1] == '.')) return 0;
            start = index + 1;
        }
    }
    return 1;
}

static int read_at(FILE *file, uint64_t offset, void *bytes, size_t length) {
    if (fseeko(file, (off_t)offset, SEEK_SET) != 0) return -1;
    return fread(bytes, 1, length, file) == length ? 0 : -1;
}

int zip_open(zip_archive *archive, const char *path) {
    memset(archive, 0, sizeof(*archive));
    archive->file = fopen(path, "rb");
    if (!archive->file) return -1;
    if (fseeko(archive->file, 0, SEEK_END) != 0) return zip_close(archive), -1;
    off_t end = ftello(archive->file);
    if (end < 22 || end > (off_t)1 << 32) return zip_close(archive), -1;
    archive->length = (uint64_t)end;
    size_t tail = archive->length < 65557 ? (size_t)archive->length : 65557;
    uint8_t *buffer = malloc(tail);
    if (!buffer) return zip_close(archive), -1;
    if (read_at(archive->file, archive->length - tail, buffer, tail) != 0) { free(buffer); return zip_close(archive), -1; }
    size_t found = tail;
    for (size_t index = tail - 22 + 1; index-- > 0;) {
        if (le32(buffer + index) == 0x06054B50 && index + 22 + le16(buffer + index + 20) == tail) { found = index; break; }
    }
    if (found == tail) { free(buffer); return zip_close(archive), -1; }
    uint32_t count = le16(buffer + found + 10);
    uint32_t size = le32(buffer + found + 12);
    uint32_t offset = le32(buffer + found + 16);
    int single = le16(buffer + found + 4) == 0 && le16(buffer + found + 6) == 0 && count == le16(buffer + found + 8);
    free(buffer);
    if (!single || count == 0 || count > ZIP_ENTRY_LIMIT || count == 0xFFFF || (uint64_t)offset + size > archive->length) return zip_close(archive), -1;
    uint8_t *directory = malloc(size ? size : 1);
    archive->entries = calloc(count, sizeof(zip_entry));
    if (!directory || !archive->entries || read_at(archive->file, offset, directory, size) != 0) { free(directory); return zip_close(archive), -1; }
    size_t cursor = 0;
    for (uint32_t index = 0; index < count; index++) {
        if (cursor + 46 > size || le32(directory + cursor) != 0x02014B50) { free(directory); return zip_close(archive), -1; }
        const uint8_t *head = directory + cursor;
        uint32_t name = le16(head + 28);
        uint32_t extra = le16(head + 30);
        uint32_t comment = le16(head + 32);
        if (name == 0 || name >= ZIP_NAME_MAX || cursor + 46 + name + extra + comment > size) { free(directory); return zip_close(archive), -1; }
        zip_entry *entry = &archive->entries[index];
        memcpy(entry->name, head + 46, name);
        entry->method = le16(head + 10);
        entry->crc = le32(head + 16);
        entry->compressed = le32(head + 20);
        entry->size = le32(head + 24);
        entry->header = le32(head + 42);
        entry->mode = (le16(head + 4) >> 8) == 3 ? le32(head + 38) >> 16 : 0;
        entry->directory = entry->name[name - 1] == '/';
        if (entry->compressed == 0xFFFFFFFFu || entry->size == 0xFFFFFFFFu || entry->header == 0xFFFFFFFFu || (le16(head + 8) & 1)) { free(directory); return zip_close(archive), -1; }
        cursor += 46 + name + extra + comment;
    }
    free(directory);
    archive->count = count;
    return 0;
}

void zip_close(zip_archive *archive) {
    if (archive->file) fclose(archive->file);
    free(archive->entries);
    memset(archive, 0, sizeof(*archive));
}

static int data_offset(zip_archive *archive, const zip_entry *entry, uint64_t *offset) {
    uint8_t head[30];
    if (read_at(archive->file, entry->header, head, sizeof head) != 0 || le32(head) != 0x04034B50) return -1;
    uint64_t start = (uint64_t)entry->header + 30 + le16(head + 26) + le16(head + 28);
    if (start > archive->length || entry->compressed > archive->length - start) return -1;
    *offset = start;
    return 0;
}

static int write_all(int descriptor, const uint8_t *bytes, size_t length) {
    while (length) {
        ssize_t wrote = write(descriptor, bytes, length);
        if (wrote < 0 && errno == EINTR) continue;
        if (wrote <= 0) return -1;
        bytes += wrote;
        length -= (size_t)wrote;
    }
    return 0;
}

int zip_extract(zip_archive *archive, const zip_entry *entry, int descriptor, uint64_t limit) {
    uint64_t offset;
    if (entry->directory || entry->size > limit || data_offset(archive, entry, &offset) != 0) return -1;
    if (entry->method != 0 && entry->method != 8) return -1;
    if (fseeko(archive->file, (off_t)offset, SEEK_SET) != 0) return -1;
    uint8_t input[65536], output[65536];
    uint64_t remaining = entry->compressed, produced = 0;
    uLong crc = crc32(0, Z_NULL, 0);
    z_stream stream;
    memset(&stream, 0, sizeof stream);
    int inflating = entry->method == 8;
    if (inflating && inflateInit2(&stream, -15) != Z_OK) return -1;
    int result = -1, finished = 0;
    while (!finished) {
        size_t want = remaining < sizeof input ? (size_t)remaining : sizeof input;
        size_t got = want ? fread(input, 1, want, archive->file) : 0;
        if (got != want) break;
        remaining -= got;
        if (!inflating) {
            if (got == 0) { finished = 1; result = 0; break; }
            produced += got;
            if (produced > entry->size || write_all(descriptor, input, got) != 0) break;
            crc = crc32(crc, input, (uInt)got);
            if (remaining == 0) { finished = 1; result = 0; }
            continue;
        }
        stream.next_in = input;
        stream.avail_in = (uInt)got;
        for (;;) {
            stream.next_out = output;
            stream.avail_out = sizeof output;
            int status = inflate(&stream, Z_NO_FLUSH);
            size_t made = sizeof output - stream.avail_out;
            if (made) {
                produced += made;
                if (produced > entry->size || write_all(descriptor, output, made) != 0) { status = Z_DATA_ERROR; }
                else crc = crc32(crc, output, (uInt)made);
            }
            if (status == Z_STREAM_END) { finished = 1; result = remaining == 0 && stream.avail_in == 0 ? 0 : -1; break; }
            if (status != Z_OK && status != Z_BUF_ERROR) { finished = 1; result = -1; break; }
            if (stream.avail_out != 0 && stream.avail_in == 0) break;
        }
        if (!finished && got == 0) break;
    }
    if (inflating) inflateEnd(&stream);
    return result == 0 && produced == entry->size && (uint32_t)crc == entry->crc ? 0 : -1;
}

char *zip_read(zip_archive *archive, const zip_entry *entry, size_t limit, size_t *size) {
    if (entry->size > limit) return NULL;
    char template[] = "/var/tmp/brighton-ctl-XXXXXX";
    int descriptor = mkstemp(template);
    if (descriptor < 0) return NULL;
    unlink(template);
    char *bytes = NULL;
    if (zip_extract(archive, entry, descriptor, limit) == 0 && lseek(descriptor, 0, SEEK_SET) == 0 && (bytes = malloc(entry->size + 1))) {
        size_t done = 0;
        while (done < entry->size) {
            ssize_t got = read(descriptor, bytes + done, entry->size - done);
            if (got < 0 && errno == EINTR) continue;
            if (got <= 0) { free(bytes); bytes = NULL; break; }
            done += (size_t)got;
        }
        if (bytes) { bytes[entry->size] = 0; if (size) *size = entry->size; }
    }
    close(descriptor);
    return bytes;
}
