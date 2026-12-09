#include "capture.h"

#include <string.h>

#define TCP_SYN 0x02
#define TCP_RST 0x04
#define TCP_ACK 0x10

static uint16_t read16(const uint8_t *p) {
    return (uint16_t)((p[0] << 8) | p[1]);
}

static void write16(uint8_t *p, uint16_t value) {
    p[0] = (uint8_t)(value >> 8);
    p[1] = (uint8_t)value;
}

static uint32_t read32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void write32(uint8_t *p, uint32_t value) {
    write16(p, (uint16_t)(value >> 16));
    write16(p + 2, (uint16_t)value);
}

static uint32_t sum_words(const uint8_t *data, size_t length, uint32_t sum) {
    size_t i = 0;
    for (; i + 1 < length; i += 2) sum += read16(data + i);
    if (i < length) sum += (uint32_t)data[i] << 8;
    return sum;
}

static uint16_t fold(uint32_t sum) {
    while (sum >> 16) sum = (sum & 0xffffu) + (sum >> 16);
    return (uint16_t)sum;
}

/* rfc 1624 eqn 3. a segment that arrived with a bad checksum keeps a bad
   checksum after the rewrite, so lwip still refuses it */
static void checksum_replace(uint8_t *check, const uint8_t *before, const uint8_t *after,
                             size_t length) {
    uint32_t sum = (uint16_t)~read16(check);
    for (size_t i = 0; i + 1 < length; i += 2) {
        sum += (uint16_t)~read16(before + i);
        sum += read16(after + i);
    }
    write16(check, (uint16_t)~fold(sum));
}

static void ipv4_header_checksum(uint8_t *ip, size_t header_length) {
    write16(ip + 10, 0);
    write16(ip + 10, (uint16_t)~fold(sum_words(ip, header_length, 0)));
}

static uint32_t pseudo_header_sum(const brighton_ipv4_view *view) {
    uint32_t sum = sum_words(view->source, 4, 0);
    sum = sum_words(view->destination, 4, sum);
    return sum + view->protocol + (uint32_t)view->transport_length;
}

static int transport_checksum_ok(const brighton_ipv4_view *view) {
    return fold(sum_words(view->transport, view->transport_length, pseudo_header_sum(view))) == 0xffffu;
}

static void transport_checksum_fill(const brighton_ipv4_view *view, size_t check_offset) {
    write16(view->transport + check_offset, 0);
    uint32_t sum = sum_words(view->transport, view->transport_length, pseudo_header_sum(view));
    write16(view->transport + check_offset, (uint16_t)~fold(sum));
}

brighton_drop_reason brighton_ipv4_view_packet(uint8_t *packet, size_t length, brighton_ipv4_view *view) {
    memset(view, 0, sizeof *view);
    if (!packet || length < 20 || packet[0] >> 4 != 4) return BRIGHTON_DROP_MALFORMED;
    size_t header_length = (size_t)(packet[0] & 0x0f) * 4u;
    if (header_length < 20 || header_length > length || read16(packet + 2) != length)
        return BRIGHTON_DROP_MALFORMED;
    /* a rewrite recomputes the header checksum, which would launder a header
       that arrived corrupted */
    if (fold(sum_words(packet, header_length, 0)) != 0xffffu) return BRIGHTON_DROP_CHECKSUM;
    uint16_t fragment = read16(packet + 6);
    if ((fragment & 0x2000u) || (fragment & 0x1fffu)) return BRIGHTON_DROP_FRAGMENT;
    view->protocol = packet[9];
    view->header_length = header_length;
    view->source = packet + 12;
    view->destination = packet + 16;
    view->transport = packet + header_length;
    view->transport_length = length - header_length;
    if (view->protocol == BRIGHTON_IP_TCP) {
        if (view->transport_length < 20) return BRIGHTON_DROP_MALFORMED;
        size_t data_offset = (size_t)(view->transport[12] >> 4) * 4u;
        if (data_offset < 20 || data_offset > view->transport_length) return BRIGHTON_DROP_MALFORMED;
    }
    return BRIGHTON_DROP_NONE;
}

uint16_t brighton_capture_port(size_t slot) {
    return (uint16_t)(BRIGHTON_CAPTURE_PORT_BASE + slot);
}

int brighton_capture_slot_for_port(uint16_t port, size_t *slot) {
    if (port < BRIGHTON_CAPTURE_PORT_BASE || port - BRIGHTON_CAPTURE_PORT_BASE >= BRIGHTON_CAPTURE_MAX)
        return 0;
    if (slot) *slot = (size_t)(port - BRIGHTON_CAPTURE_PORT_BASE);
    return 1;
}

int brighton_capture_init(brighton_capture *capture, const uint8_t local[4],
                          const uint8_t synthetic[4], uint16_t listen_port) {
    if (!capture || !local || !synthetic || !listen_port) return -1;
    /* the listener must not look like a synthetic port */
    if (brighton_capture_slot_for_port(listen_port, NULL)) return -1;
    if (memcmp(local, synthetic, 4) == 0) return -1;
    memset(capture, 0, sizeof *capture);
    memcpy(capture->local, local, 4);
    memcpy(capture->synthetic, synthetic, 4);
    capture->listen_port = listen_port;
    return 0;
}

const brighton_capture_entry *brighton_capture_entry_at(const brighton_capture *capture, size_t slot) {
    if (!capture || slot >= BRIGHTON_CAPTURE_MAX) return NULL;
    return &capture->entries[slot];
}

static int key_equal(const brighton_flow_key *a, const brighton_flow_key *b) {
    return a->source_port == b->source_port && a->destination_port == b->destination_port &&
        memcmp(a->source, b->source, 4) == 0 && memcmp(a->destination, b->destination, 4) == 0;
}

/* a live slot wins over a draining one with the same tuple: a ios that
   reconnects from the same port while the old connection drains gets a new
   slot, and its later segments must reach that one */
static int find_entry(const brighton_capture *capture, const brighton_flow_key *key, size_t *slot) {
    size_t draining = SIZE_MAX;
    for (size_t i = 0; i < BRIGHTON_CAPTURE_MAX; ++i) {
        const brighton_capture_entry *entry = &capture->entries[i];
        if (entry->state == BRIGHTON_CAPTURE_FREE || !key_equal(&entry->key, key)) continue;
        if (entry->state == BRIGHTON_CAPTURE_DRAINING) {
            if (draining == SIZE_MAX) draining = i;
            continue;
        }
        *slot = i;
        return 1;
    }
    if (draining == SIZE_MAX) return 0;
    *slot = draining;
    return 1;
}

static void key_from_view(const brighton_ipv4_view *view, brighton_flow_key *key) {
    memcpy(key->source, view->source, 4);
    memcpy(key->destination, view->destination, 4);
    key->source_port = read16(view->transport);
    key->destination_port = read16(view->transport + 2);
}

static void rewrite_tcp(brighton_ipv4_view *view, uint8_t *packet, const uint8_t *source,
                        uint16_t source_port, const uint8_t *destination, uint16_t destination_port) {
    uint8_t *check = view->transport + 16;
    uint8_t ports[4];
    write16(ports, source_port);
    write16(ports + 2, destination_port);
    checksum_replace(check, view->source, source, 4);
    checksum_replace(check, view->destination, destination, 4);
    checksum_replace(check, view->transport, ports, 4);
    memcpy(view->source, source, 4);
    memcpy(view->destination, destination, 4);
    memcpy(view->transport, ports, 4);
    ipv4_header_checksum(packet, view->header_length);
}

static brighton_capture_verdict drop(brighton_capture *capture, brighton_drop_reason reason,
                                     brighton_drop_reason *out) {
    ++capture->dropped[reason];
    if (out) *out = reason;
    return BRIGHTON_CAPTURE_DROP;
}

brighton_capture_verdict brighton_capture_inbound(brighton_capture *capture, uint8_t *packet,
                                                  size_t length, size_t *slot_out,
                                                  brighton_drop_reason *reason) {
    if (reason) *reason = BRIGHTON_DROP_NONE;
    if (slot_out) *slot_out = SIZE_MAX;
    if (!capture || !packet) return BRIGHTON_CAPTURE_DROP;
    brighton_ipv4_view view;
    brighton_drop_reason problem = brighton_ipv4_view_packet(packet, length, &view);
    if (problem != BRIGHTON_DROP_NONE) return drop(capture, problem, reason);
    if (view.protocol != BRIGHTON_IP_TCP) return drop(capture, BRIGHTON_DROP_PROTOCOL, reason);
    if (memcmp(view.destination, capture->local, 4) == 0 ||
        memcmp(view.destination, capture->synthetic, 4) == 0)
        return drop(capture, BRIGHTON_DROP_RESERVED, reason);

    brighton_flow_key key;
    key_from_view(&view, &key);
    uint8_t flags = view.transport[13];
    int opening = (flags & TCP_SYN) && !(flags & (TCP_ACK | TCP_RST));
    size_t slot = SIZE_MAX;
    brighton_capture_entry *entry = find_entry(capture, &key, &slot) ? &capture->entries[slot] : NULL;

    if (entry && entry->state == BRIGHTON_CAPTURE_PENDING) {
        if (slot_out) *slot_out = slot;
        if (opening) return BRIGHTON_CAPTURE_HELD;
        return drop(capture, BRIGHTON_DROP_PENDING, reason);
    }
    /* a syn for an active slot is a retransmission after a lost syn-ack, and
       the stack must see it to answer again. a syn for a draining tuple is a
       new connection and gets its own slot */
    if (entry && (entry->state == BRIGHTON_CAPTURE_ACTIVE || !opening)) {
        rewrite_tcp(&view, packet, capture->synthetic, brighton_capture_port(slot),
                    capture->local, capture->listen_port);
        if (slot_out) *slot_out = slot;
        return BRIGHTON_CAPTURE_PASS;
    }
    if (!opening) return drop(capture, BRIGHTON_DROP_NO_FLOW, reason);
    if (!transport_checksum_ok(&view)) return drop(capture, BRIGHTON_DROP_CHECKSUM, reason);

    /* data riding on the syn is left unacknowledged, and the ios sends it
       again after the handshake */
    size_t kept = view.header_length + (size_t)(view.transport[12] >> 4) * 4u;
    if (kept > BRIGHTON_CAPTURE_SYN_MAX) return drop(capture, BRIGHTON_DROP_MALFORMED, reason);
    for (slot = 0; slot < BRIGHTON_CAPTURE_MAX; ++slot)
        if (capture->entries[slot].state == BRIGHTON_CAPTURE_FREE) break;
    if (slot == BRIGHTON_CAPTURE_MAX) return drop(capture, BRIGHTON_DROP_TABLE_FULL, reason);

    entry = &capture->entries[slot];
    memset(entry, 0, sizeof *entry);
    entry->state = BRIGHTON_CAPTURE_PENDING;
    entry->key = key;
    memcpy(entry->syn, packet, kept);
    entry->syn_length = kept;
    if (kept != length) {
        brighton_ipv4_view held;
        write16(entry->syn + 2, (uint16_t)kept);
        ipv4_header_checksum(entry->syn, view.header_length);
        if (brighton_ipv4_view_packet(entry->syn, kept, &held) != BRIGHTON_DROP_NONE) {
            brighton_capture_release(capture, slot);
            return drop(capture, BRIGHTON_DROP_MALFORMED, reason);
        }
        transport_checksum_fill(&held, 16);
    }
    if (slot_out) *slot_out = slot;
    return BRIGHTON_CAPTURE_NEW;
}

brighton_capture_verdict brighton_capture_outbound(brighton_capture *capture, uint8_t *packet,
                                                   size_t length, size_t *slot_out,
                                                   brighton_drop_reason *reason) {
    if (reason) *reason = BRIGHTON_DROP_NONE;
    if (slot_out) *slot_out = SIZE_MAX;
    if (!capture || !packet) return BRIGHTON_CAPTURE_DROP;
    brighton_ipv4_view view;
    brighton_drop_reason problem = brighton_ipv4_view_packet(packet, length, &view);
    if (problem != BRIGHTON_DROP_NONE) return drop(capture, problem, reason);
    /* echo replies from the stack's own address need no translation */
    if (memcmp(view.destination, capture->synthetic, 4) != 0) return BRIGHTON_CAPTURE_PASS;
    if (view.protocol != BRIGHTON_IP_TCP) return drop(capture, BRIGHTON_DROP_PROTOCOL, reason);
    size_t slot;
    if (read16(view.transport) != capture->listen_port || memcmp(view.source, capture->local, 4) != 0 ||
        !brighton_capture_slot_for_port(read16(view.transport + 2), &slot))
        return drop(capture, BRIGHTON_DROP_NO_FLOW, reason);
    brighton_capture_entry *entry = &capture->entries[slot];
    if (entry->state != BRIGHTON_CAPTURE_ACTIVE && entry->state != BRIGHTON_CAPTURE_DRAINING)
        return drop(capture, BRIGHTON_DROP_NO_FLOW, reason);
    rewrite_tcp(&view, packet, entry->key.destination, entry->key.destination_port,
                entry->key.source, entry->key.source_port);
    if (slot_out) *slot_out = slot;
    return BRIGHTON_CAPTURE_PASS;
}

int brighton_capture_accept(brighton_capture *capture, size_t slot, uint8_t *out,
                            size_t capacity, size_t *out_length) {
    if (out_length) *out_length = 0;
    if (!capture || !out || !out_length || slot >= BRIGHTON_CAPTURE_MAX) return -1;
    brighton_capture_entry *entry = &capture->entries[slot];
    if (entry->state != BRIGHTON_CAPTURE_PENDING || entry->syn_length > capacity) return -1;
    memcpy(out, entry->syn, entry->syn_length);
    brighton_ipv4_view view;
    if (brighton_ipv4_view_packet(out, entry->syn_length, &view) != BRIGHTON_DROP_NONE) return -1;
    rewrite_tcp(&view, out, capture->synthetic, brighton_capture_port(slot), capture->local,
                capture->listen_port);
    entry->state = BRIGHTON_CAPTURE_ACTIVE;
    *out_length = entry->syn_length;
    entry->syn_length = 0;
    return 0;
}

/* the answer a closed port gives: a reset from the original destination
   that acknowledges the syn, so the ios accepts it */
int brighton_capture_reject(brighton_capture *capture, size_t slot, uint8_t *out,
                            size_t capacity, size_t *out_length) {
    if (out_length) *out_length = 0;
    if (!capture || !out || !out_length || slot >= BRIGHTON_CAPTURE_MAX) return -1;
    brighton_capture_entry *entry = &capture->entries[slot];
    brighton_ipv4_view syn;
    if (entry->state != BRIGHTON_CAPTURE_PENDING || capacity < 40 ||
        brighton_ipv4_view_packet(entry->syn, entry->syn_length, &syn) != BRIGHTON_DROP_NONE)
        return -1;
    uint32_t acknowledged = read32(syn.transport + 4) + 1u;
    memset(out, 0, 40);
    out[0] = 0x45;
    write16(out + 2, 40);
    out[8] = 64;
    out[9] = BRIGHTON_IP_TCP;
    memcpy(out + 12, syn.destination, 4);
    memcpy(out + 16, syn.source, 4);
    brighton_ipv4_view reply = { BRIGHTON_IP_TCP, 20, out + 12, out + 16, out + 20, 20 };
    memcpy(reply.transport, syn.transport + 2, 2);
    memcpy(reply.transport + 2, syn.transport, 2);
    write32(reply.transport + 8, acknowledged);
    reply.transport[12] = 0x50;
    reply.transport[13] = TCP_RST | TCP_ACK;
    transport_checksum_fill(&reply, 16);
    ipv4_header_checksum(out, 20);
    brighton_capture_release(capture, slot);
    *out_length = 40;
    return 0;
}

void brighton_capture_close(brighton_capture *capture, size_t slot) {
    if (!capture || slot >= BRIGHTON_CAPTURE_MAX) return;
    if (capture->entries[slot].state == BRIGHTON_CAPTURE_ACTIVE)
        capture->entries[slot].state = BRIGHTON_CAPTURE_DRAINING;
}

void brighton_capture_release(brighton_capture *capture, size_t slot) {
    if (!capture || slot >= BRIGHTON_CAPTURE_MAX) return;
    memset(&capture->entries[slot], 0, sizeof capture->entries[slot]);
}

int brighton_udp_view(uint8_t *packet, size_t length, brighton_flow_key *key,
                      const uint8_t **payload, size_t *payload_length) {
    *payload = NULL;
    *payload_length = 0;
    memset(key, 0, sizeof *key);
    brighton_ipv4_view view;
    if (brighton_ipv4_view_packet(packet, length, &view) != BRIGHTON_DROP_NONE) return -1;
    if (view.protocol != BRIGHTON_IP_UDP) return 0;
    if (view.transport_length < 8 || read16(view.transport + 4) != view.transport_length ||
        !read16(view.transport) || !read16(view.transport + 2))
        return -1;
    if (read16(view.transport + 6) != 0 && !transport_checksum_ok(&view)) return -1;
    key_from_view(&view, key);
    *payload = view.transport + 8;
    *payload_length = view.transport_length - 8;
    return 1;
}

int brighton_udp_build(const brighton_flow_key *key, const uint8_t *payload,
                       size_t payload_length, uint8_t *out, size_t capacity,
                       size_t *out_length) {
    if (out_length) *out_length = 0;
    if (!key || !out || !out_length || (payload_length && !payload) ||
        !key->source_port || !key->destination_port || payload_length > 65535u - 28u ||
        payload_length + 28u > capacity)
        return -1;
    size_t total = payload_length + 28u;
    memset(out, 0, 28);
    out[0] = 0x45;
    write16(out + 2, (uint16_t)total);
    out[8] = 64;
    out[9] = BRIGHTON_IP_UDP;
    memcpy(out + 12, key->destination, 4);
    memcpy(out + 16, key->source, 4);
    brighton_ipv4_view view = { BRIGHTON_IP_UDP, 20, out + 12, out + 16, out + 20, payload_length + 8u };
    write16(view.transport, key->destination_port);
    write16(view.transport + 2, key->source_port);
    write16(view.transport + 4, (uint16_t)(payload_length + 8u));
    if (payload_length) memcpy(view.transport + 8, payload, payload_length);
    transport_checksum_fill(&view, 6);
    /* zero means no checksum in udp over ipv4 */
    if (read16(view.transport + 6) == 0) write16(view.transport + 6, 0xffffu);
    ipv4_header_checksum(out, 20);
    *out_length = total;
    return 0;
}
