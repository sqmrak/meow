#include "dns.h"

#include <string.h>

#define FLAG_RESPONSE 0x8000u
#define FLAG_OPCODE 0x7800u
#define FLAG_RECURSION_DESIRED 0x0100u
#define FLAG_RECURSION_AVAILABLE 0x0080u

static uint16_t read16(const uint8_t *p) {
    return (uint16_t)((p[0] << 8) | p[1]);
}

static void write16(uint8_t *p, uint16_t value) {
    p[0] = (uint8_t)(value >> 8);
    p[1] = (uint8_t)value;
}

int brighton_dns_parse(const uint8_t *message, size_t length, brighton_dns_query *query) {
    if (!message || !query) return -1;
    memset(query, 0, sizeof *query);
    if (length < 12 || length > BRIGHTON_DNS_MESSAGE_MAX) return -1;
    query->id = read16(message);
    query->flags = read16(message + 2);
    if (query->flags & (FLAG_RESPONSE | FLAG_OPCODE)) return -1;
    if (read16(message + 4) != 1) return -1;
    size_t offset = 12, name_length = 0;
    int usable = 1;
    for (;;) {
        if (offset >= length) return -1;
        uint8_t label = message[offset++];
        if (label == 0) break;
        /* compression pointers and the reserved label types have no place in
           a question that starts at offset 12 */
        if (label & 0xc0) return -1;
        if (offset + label > length) return -1;
        if (name_length + (name_length ? 1u : 0u) + label > BRIGHTON_DNS_NAME_MAX) return -1;
        if (name_length) query->name[name_length++] = '.';
        for (uint8_t i = 0; i < label; ++i) {
            uint8_t byte = message[offset + i];
            if (byte == '.' || byte == 0) usable = 0;
            query->name[name_length++] = (char)byte;
        }
        offset += label;
    }
    if (offset + 4 > length) return -1;
    query->type = read16(message + offset);
    query->class_ = read16(message + offset + 2);
    offset += 4;
    query->question_length = offset - 12;
    memcpy(query->question, message + 12, query->question_length);
    query->name[name_length] = '\0';
    if (!usable) query->name[0] = '\0';
    return 0;
}

size_t brighton_dns_answer(const brighton_dns_query *query, int rcode,
                           const uint8_t (*addresses)[4], size_t count, uint32_t ttl,
                           uint8_t *out, size_t capacity) {
    if (!query || !out || (count && !addresses) || rcode < 0 || rcode > 15) return 0;
    if (rcode != BRIGHTON_DNS_NOERROR) count = 0;
    if (count > BRIGHTON_DNS_ANSWERS_MAX) count = BRIGHTON_DNS_ANSWERS_MAX;
    size_t length = 12 + query->question_length + count * 16;
    if (length > capacity || length > BRIGHTON_DNS_MESSAGE_MAX) return 0;
    write16(out, query->id);
    uint16_t flags = FLAG_RESPONSE | FLAG_RECURSION_AVAILABLE |
        (query->flags & FLAG_RECURSION_DESIRED) | (uint16_t)rcode;
    write16(out + 2, flags);
    write16(out + 4, 1);
    write16(out + 6, (uint16_t)count);
    write16(out + 8, 0);
    write16(out + 10, 0);
    memcpy(out + 12, query->question, query->question_length);
    uint8_t *answer = out + 12 + query->question_length;
    for (size_t i = 0; i < count; ++i, answer += 16) {
        write16(answer, 0xc00c); /* the name of the question at offset 12 */
        write16(answer + 2, BRIGHTON_DNS_TYPE_A);
        write16(answer + 4, BRIGHTON_DNS_CLASS_IN);
        write16(answer + 6, (uint16_t)(ttl >> 16));
        write16(answer + 8, (uint16_t)ttl);
        write16(answer + 10, 4);
        memcpy(answer + 12, addresses[i], 4);
    }
    return length;
}
