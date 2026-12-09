#include "brighton_net.h"
#include "capture.h"
#include "dns.h"
#include "host_time.h"
#include "ios3_route_message.h"
#include "slip.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int failures;

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            ++failures; \
        } \
    } while (0)

static const uint8_t ios[4] = { 10, 0, 2, 15 };
static const uint8_t loopback[4] = { 127, 0, 0, 1 };

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static void wr16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)rd16(p) << 16 | rd16(p + 2); }
static void wr32(uint8_t *p, uint32_t v) { wr16(p, (uint16_t)(v >> 16)); wr16(p + 2, (uint16_t)v); }

/* an independent checksum, so the module is not checked against itself */
static uint16_t sum(const uint8_t *data, size_t length, uint32_t acc) {
    for (size_t i = 0; i + 1 < length; i += 2) acc += rd16(data + i);
    if (length & 1) acc += (uint32_t)data[length - 1] << 8;
    while (acc >> 16) acc = (acc & 0xffff) + (acc >> 16);
    return (uint16_t)acc;
}

static int ip_ok(const uint8_t *packet) {
    return sum(packet, (size_t)(packet[0] & 15) * 4, 0) == 0xffff;
}

static int transport_ok(const uint8_t *packet, size_t length) {
    size_t header = (size_t)(packet[0] & 15) * 4;
    uint32_t pseudo = sum(packet + 12, 8, 0) + packet[9] + (uint32_t)(length - header);
    return sum(packet + header, length - header, pseudo) == 0xffff;
}

static void fill_checksums(uint8_t *packet, size_t length) {
    size_t header = (size_t)(packet[0] & 15) * 4;
    wr16(packet + 10, 0);
    wr16(packet + 10, (uint16_t)~sum(packet, header, 0));
    size_t check = packet[9] == 6 ? 16 : packet[9] == 17 ? 6 : 2;
    wr16(packet + header + check, 0);
    uint32_t pseudo = packet[9] == 1 ? 0 : sum(packet + 12, 8, 0) + packet[9] + (uint32_t)(length - header);
    wr16(packet + header + check, (uint16_t)~sum(packet + header, length - header, pseudo));
}

static size_t make_tcp(uint8_t *out, const uint8_t *source, uint16_t sport, const uint8_t *destination,
                       uint16_t dport, uint32_t seq, uint32_t ack, uint8_t flags, const char *data) {
    size_t data_length = data ? strlen(data) : 0, length = 40 + data_length;
    memset(out, 0, 40);
    out[0] = 0x45;
    wr16(out + 2, (uint16_t)length);
    out[8] = 64;
    out[9] = 6;
    memcpy(out + 12, source, 4);
    memcpy(out + 16, destination, 4);
    wr16(out + 20, sport);
    wr16(out + 22, dport);
    wr32(out + 24, seq);
    wr32(out + 28, ack);
    out[32] = 0x50;
    out[33] = flags;
    wr16(out + 34, 65535);
    if (data_length) memcpy(out + 40, data, data_length);
    fill_checksums(out, length);
    return length;
}

static size_t make_udp(uint8_t *out, const uint8_t *source, uint16_t sport, const uint8_t *destination,
                       uint16_t dport, const uint8_t *payload, size_t payload_length) {
    size_t length = 28 + payload_length;
    memset(out, 0, 28);
    out[0] = 0x45;
    wr16(out + 2, (uint16_t)length);
    out[8] = 64;
    out[9] = 17;
    memcpy(out + 12, source, 4);
    memcpy(out + 16, destination, 4);
    wr16(out + 20, sport);
    wr16(out + 22, dport);
    wr16(out + 24, (uint16_t)(8 + payload_length));
    memcpy(out + 28, payload, payload_length);
    fill_checksums(out, length);
    return length;
}

static void test_slip(void) {
    const uint8_t packet[] = { 0x45, 0xc0, 0x01, 0xdb, 0xdc, 0xdd };
    uint8_t encoded[32];
    size_t length = brighton_slip_encode(packet, sizeof packet, encoded, sizeof encoded);
    const uint8_t expected[] = { 0xc0, 0x45, 0xdb, 0xdc, 0x01, 0xdb, 0xdd, 0xdc, 0xdd, 0xc0 };
    CHECK(length == sizeof expected && memcmp(encoded, expected, length) == 0);
    CHECK(brighton_slip_encode(packet, sizeof packet, encoded, length - 1) == 0);

    brighton_slip_decoder decoder;
    brighton_slip_decoder_reset(&decoder);
    /* noise before the first END is its own frame, which fails to parse as
       ip; the empty frame after it produces nothing */
    const uint8_t noise[] = { 0x13, 0x37, 0xc0, 0xc0 };
    CHECK(brighton_slip_decode(&decoder, noise[0]) == BRIGHTON_SLIP_MORE);
    CHECK(brighton_slip_decode(&decoder, noise[1]) == BRIGHTON_SLIP_MORE);
    CHECK(brighton_slip_decode(&decoder, noise[2]) == BRIGHTON_SLIP_FRAME && decoder.length == 2);
    CHECK(brighton_slip_decode(&decoder, noise[3]) == BRIGHTON_SLIP_MORE);
    int frames = 0;
    for (int round = 0; round < 2; ++round) {
        for (size_t i = 0; i < length; ++i) {
            brighton_slip_result result = brighton_slip_decode(&decoder, encoded[i]);
            if (result == BRIGHTON_SLIP_FRAME) {
                ++frames;
                CHECK(decoder.length == sizeof packet && memcmp(decoder.frame, packet, sizeof packet) == 0);
            }
        }
    }
    CHECK(frames == 2);

    const uint8_t bad[] = { 0x01, 0xdb, 0x02, 0x03, 0xc0, 0x09, 0xc0 };
    brighton_slip_result results[sizeof bad];
    for (size_t i = 0; i < sizeof bad; ++i) results[i] = brighton_slip_decode(&decoder, bad[i]);
    CHECK(results[2] == BRIGHTON_SLIP_BAD_ESCAPE && results[4] == BRIGHTON_SLIP_MORE);
    CHECK(results[6] == BRIGHTON_SLIP_FRAME && decoder.length == 1 && decoder.frame[0] == 0x09);

    brighton_slip_result last = BRIGHTON_SLIP_MORE;
    int oversize = 0;
    for (size_t i = 0; i <= BRIGHTON_SLIP_FRAME_MAX; ++i) {
        last = brighton_slip_decode(&decoder, 0x11);
        if (last == BRIGHTON_SLIP_OVERSIZE) ++oversize;
    }
    CHECK(oversize == 1);
    CHECK(brighton_slip_decode(&decoder, 0xc0) == BRIGHTON_SLIP_MORE);
    CHECK(brighton_slip_decode(&decoder, 0x22) == BRIGHTON_SLIP_MORE);
    CHECK(brighton_slip_decode(&decoder, 0xc0) == BRIGHTON_SLIP_FRAME && decoder.length == 1);
}

static void test_dns(void) {
    /* dig example.com A, recursion desired */
    const uint8_t query[] = { 0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0,
        7, 'e', 'x', 'a', 'm', 'p', 'l', 'e', 3, 'c', 'o', 'm', 0, 0, 1, 0, 1 };
    brighton_dns_query parsed;
    CHECK(brighton_dns_parse(query, sizeof query, &parsed) == 0);
    CHECK(parsed.id == 0x1234 && parsed.type == 1 && parsed.class_ == 1);
    CHECK(strcmp(parsed.name, "example.com") == 0 && parsed.question_length == 17);

    const uint8_t addresses[2][4] = { { 93, 184, 215, 14 }, { 1, 2, 3, 4 } };
    uint8_t answer[512];
    size_t length = brighton_dns_answer(&parsed, BRIGHTON_DNS_NOERROR, addresses, 2, 60, answer, sizeof answer);
    CHECK(length == 12 + 17 + 32);
    CHECK(rd16(answer) == 0x1234 && rd16(answer + 2) == 0x8180 && rd16(answer + 4) == 1 && rd16(answer + 6) == 2);
    CHECK(memcmp(answer + 12, query + 12, 17) == 0);
    const uint8_t record[] = { 0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 93, 184, 215, 14 };
    CHECK(memcmp(answer + 29, record, sizeof record) == 0);
    CHECK(brighton_dns_answer(&parsed, BRIGHTON_DNS_NOERROR, addresses, 2, 60, answer, length - 1) == 0);
    length = brighton_dns_answer(&parsed, BRIGHTON_DNS_NXDOMAIN, addresses, 2, 60, answer, sizeof answer);
    CHECK(length == 29 && rd16(answer + 2) == 0x8183 && rd16(answer + 6) == 0);

    uint8_t message[sizeof query];
    memcpy(message, query, sizeof query);
    message[2] = 0x81; /* a response, not a query */
    CHECK(brighton_dns_parse(message, sizeof message, &parsed) != 0);
    memcpy(message, query, sizeof query);
    message[12] = 0xc0; /* compression pointer in the question */
    CHECK(brighton_dns_parse(message, sizeof message, &parsed) != 0);
    memcpy(message, query, sizeof query);
    message[5] = 2;
    CHECK(brighton_dns_parse(message, sizeof message, &parsed) != 0);
    CHECK(brighton_dns_parse(query, sizeof query - 1, &parsed) != 0);
    memcpy(message, query, sizeof query);
    message[16] = '.'; /* "exa.ple" in one label cannot be passed to getaddrinfo */
    CHECK(brighton_dns_parse(message, sizeof message, &parsed) == 0 && parsed.name[0] == '\0');

    uint8_t longest[12 + 4 * 64 + 1 + 4];
    memset(longest, 0, sizeof longest);
    wr16(longest + 4, 1);
    size_t at = 12;
    for (int label = 0; label < 4; ++label) {
        longest[at++] = 63;
        memset(longest + at, 'a', 63);
        at += 63;
    }
    longest[at++] = 0;
    wr16(longest + at, 1);
    wr16(longest + at + 2, 1);
    CHECK(brighton_dns_parse(longest, at + 4, &parsed) != 0); /* 255 characters */
    longest[12 + 3 * 64] = 61;
    memmove(longest + 12 + 3 * 64 + 62, longest + 12 + 3 * 64 + 64, 5);
    CHECK(brighton_dns_parse(longest, at + 2, &parsed) == 0 && strlen(parsed.name) == 253);
}

static void test_capture(void) {
    const uint8_t local[4] = { 10, 0, 2, 2 }, synthetic[4] = { 10, 0, 2, 254 };
    const uint8_t server[4] = { 93, 184, 215, 14 };
    static brighton_capture capture;
    CHECK(brighton_capture_init(&capture, local, local, 7) != 0);
    CHECK(brighton_capture_init(&capture, local, synthetic, 40001) != 0);
    CHECK(brighton_capture_init(&capture, local, synthetic, 7) == 0);

    uint8_t packet[128], copy[128];
    size_t length = make_tcp(packet, ios, 50000, server, 443, 1000, 0, 0x02, NULL);
    size_t slot = 99;
    memcpy(copy, packet, length);
    CHECK(brighton_capture_inbound(&capture, copy, length, &slot, NULL) == BRIGHTON_CAPTURE_NEW && slot == 0);
    memcpy(copy, packet, length);
    CHECK(brighton_capture_inbound(&capture, copy, length, &slot, NULL) == BRIGHTON_CAPTURE_HELD);
    size_t ack_length = make_tcp(copy, ios, 50000, server, 443, 1001, 1, 0x10, NULL);
    brighton_drop_reason reason;
    CHECK(brighton_capture_inbound(&capture, copy, ack_length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_PENDING);

    uint8_t syn[BRIGHTON_CAPTURE_SYN_MAX];
    size_t syn_length = 0;
    CHECK(brighton_capture_accept(&capture, 0, syn, sizeof syn, &syn_length) == 0 && syn_length == 40);
    CHECK(memcmp(syn + 12, synthetic, 4) == 0 && memcmp(syn + 16, local, 4) == 0);
    CHECK(rd16(syn + 20) == 40000 && rd16(syn + 22) == 7 && rd32(syn + 24) == 1000);
    CHECK(ip_ok(syn) && transport_ok(syn, syn_length));

    /* the stack's syn-ack goes back to the ios from the original server */
    uint8_t reply[64];
    size_t reply_length = make_tcp(reply, local, 7, synthetic, 40000, 5000, 1001, 0x12, NULL);
    CHECK(brighton_capture_outbound(&capture, reply, reply_length, &slot, NULL) == BRIGHTON_CAPTURE_PASS);
    CHECK(memcmp(reply + 12, server, 4) == 0 && memcmp(reply + 16, ios, 4) == 0);
    CHECK(rd16(reply + 20) == 443 && rd16(reply + 22) == 50000 && ip_ok(reply) && transport_ok(reply, reply_length));

    /* data from the ios is translated; a corrupted segment stays corrupted */
    length = make_tcp(packet, ios, 50000, server, 443, 1001, 5001, 0x18, "hello");
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, NULL) == BRIGHTON_CAPTURE_PASS);
    CHECK(rd16(packet + 20) == 40000 && transport_ok(packet, length));
    length = make_tcp(packet, ios, 50000, server, 443, 1001, 5001, 0x18, "hello");
    packet[44] ^= 0xff;
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, NULL) == BRIGHTON_CAPTURE_PASS);
    CHECK(!transport_ok(packet, length));

    /* a refused syn gets a reset from the server acknowledging it */
    length = make_tcp(packet, ios, 50001, server, 80, 7777, 0, 0x02, NULL);
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, NULL) == BRIGHTON_CAPTURE_NEW && slot == 1);
    uint8_t reset[40];
    size_t reset_length = 0;
    CHECK(brighton_capture_reject(&capture, 1, reset, sizeof reset, &reset_length) == 0 && reset_length == 40);
    CHECK(memcmp(reset + 12, server, 4) == 0 && rd16(reset + 20) == 80 && rd16(reset + 22) == 50001);
    CHECK(reset[33] == 0x14 && rd32(reset + 28) == 7778 && ip_ok(reset) && transport_ok(reset, 40));
    CHECK(brighton_capture_entry_at(&capture, 1)->state == BRIGHTON_CAPTURE_FREE);

    /* a draining tuple that reconnects gets a fresh slot */
    brighton_capture_close(&capture, 0);
    length = make_tcp(packet, ios, 50000, server, 443, 9000, 0, 0x02, NULL);
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, NULL) == BRIGHTON_CAPTURE_NEW && slot == 1);

    length = make_tcp(packet, ios, 50002, local, 80, 1, 0, 0x02, NULL);
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_RESERVED);
    length = make_tcp(packet, ios, 50003, server, 80, 1, 0, 0x02, NULL);
    packet[10] ^= 1;
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_CHECKSUM);
    length = make_tcp(packet, ios, 50003, server, 80, 1, 0, 0x10, NULL);
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_NO_FLOW);
    length = make_tcp(packet, ios, 50003, server, 80, 1, 0, 0x02, NULL);
    wr16(packet + 2, (uint16_t)(length + 1));
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_MALFORMED);
    length = make_tcp(packet, ios, 50003, server, 80, 1, 0, 0x02, NULL);
    wr16(packet + 6, 0x2000);
    fill_checksums(packet, length);
    CHECK(brighton_capture_inbound(&capture, packet, length, &slot, &reason) == BRIGHTON_CAPTURE_DROP &&
          reason == BRIGHTON_DROP_FRAGMENT);

    for (uint16_t port = 0; port < BRIGHTON_CAPTURE_MAX; ++port) {
        length = make_tcp(packet, ios, (uint16_t)(1000 + port), server, 80, 1, 0, 0x02, NULL);
        (void)brighton_capture_inbound(&capture, packet, length, &slot, &reason);
    }
    CHECK(reason == BRIGHTON_DROP_TABLE_FULL);

    uint8_t datagram[64];
    const uint8_t payload[] = { 1, 2, 3 };
    size_t built = 0;
    brighton_flow_key key = { { 10, 0, 2, 15 }, { 8, 8, 8, 8 }, 5353, 53 };
    CHECK(brighton_udp_build(&key, payload, sizeof payload, datagram, sizeof datagram, &built) == 0 && built == 31);
    CHECK(memcmp(datagram + 12, key.destination, 4) == 0 && rd16(datagram + 22) == 5353);
    CHECK(ip_ok(datagram) && transport_ok(datagram, built));
    CHECK(brighton_udp_build(&key, payload, sizeof payload, datagram, 30, &built) != 0);
    brighton_flow_key seen;
    const uint8_t *data;
    size_t data_length;
    built = make_udp(datagram, ios, 5353, key.destination, 53, payload, sizeof payload);
    CHECK(brighton_udp_view(datagram, built, &seen, &data, &data_length) == 1 && data_length == 3);
    CHECK(seen.source_port == 5353 && seen.destination_port == 53 && data[2] == 3);
    datagram[30] ^= 0x40;
    CHECK(brighton_udp_view(datagram, built, &seen, &data, &data_length) == -1);
}

/* end to end through the network thread, against listeners on loopback */

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t ready;
    int wakes;
} waker;

static void on_wake(void *context) {
    waker *w = context;
    pthread_mutex_lock(&w->lock);
    ++w->wakes;
    pthread_cond_signal(&w->ready);
    pthread_mutex_unlock(&w->lock);
}

static void send_packet(brighton_net *net, const uint8_t *packet, size_t length) {
    uint8_t encoded[BRIGHTON_SLIP_ENCODED_MAX(BRIGHTON_NET_MTU)];
    size_t size = brighton_slip_encode(packet, length, encoded, sizeof encoded);
    CHECK(size && brighton_net_write(net, encoded, size) == size);
}

static uint64_t ms_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
}

/* the next packet from the link matching protocol, or 0 after a timeout */
static size_t next_packet(brighton_net *net, waker *w, brighton_slip_decoder *decoder, uint8_t protocol,
                          uint8_t *out) {
    uint64_t deadline = ms_now() + 5000;
    while (ms_now() < deadline) {
        uint8_t byte;
        while (brighton_net_read(net, &byte, 1) == 1) {
            if (brighton_slip_decode(decoder, byte) != BRIGHTON_SLIP_FRAME) continue;
            if (decoder->length < 20 || decoder->frame[9] != protocol) continue;
            memcpy(out, decoder->frame, decoder->length);
            return decoder->length;
        }
        pthread_mutex_lock(&w->lock);
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_nsec += 20000000;
        if (until.tv_nsec >= 1000000000) {
            ++until.tv_sec;
            until.tv_nsec -= 1000000000;
        }
        pthread_cond_timedwait(&w->ready, &w->lock, &until);
        pthread_mutex_unlock(&w->lock);
    }
    return 0;
}

static int listener(int type, uint16_t *port) {
    int fd = socket(AF_INET, type, 0);
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t size = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) != 0 ||
        (type == SOCK_STREAM && listen(fd, 4) != 0) ||
        getsockname(fd, (struct sockaddr *)&address, &size) != 0) {
        perror("listener");
        return -1;
    }
    *port = ntohs(address.sin_port);
    return fd;
}

static int readable(int fd, int ms) {
    struct pollfd p = { fd, POLLIN, 0 };
    return poll(&p, 1, ms) == 1;
}

static void test_link(void) {
    waker w = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0 };
    brighton_net *net = NULL, *second = NULL;
    char error[128];
    CHECK(brighton_net_create(&net, BRIGHTON_NET_ALLOW_LOOPBACK, on_wake, &w, error, sizeof error) == BRIGHTON_NET_OK);
    if (!net) {
        fprintf(stderr, "link: %s\n", error);
        ++failures;
        return;
    }
    CHECK(brighton_net_create(&second, 0, NULL, NULL, error, sizeof error) == BRIGHTON_NET_BUSY && !second);
    brighton_slip_decoder decoder;
    brighton_slip_decoder_reset(&decoder);
    uint8_t packet[BRIGHTON_NET_MTU], in[BRIGHTON_NET_MTU];

    /* tcp: handshake, data both ways, close from the host */
    uint16_t port;
    int server = listener(SOCK_STREAM, &port);
    size_t length = make_tcp(packet, ios, 49152, loopback, port, 100, 0, 0x02, NULL);
    send_packet(net, packet, length);
    size_t got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got >= 40 && in[33] == 0x12 && rd32(in + 28) == 101);
    CHECK(memcmp(in + 12, loopback, 4) == 0 && rd16(in + 20) == port && rd16(in + 22) == 49152);
    CHECK(ip_ok(in) && transport_ok(in, got));
    uint32_t server_seq = rd32(in + 24) + 1;
    int peer = accept(server, NULL, NULL);
    CHECK(peer >= 0);
    length = make_tcp(packet, ios, 49152, loopback, port, 101, server_seq, 0x18, "hello");
    send_packet(net, packet, length);
    char text[16] = { 0 };
    CHECK(readable(peer, 5000) && recv(peer, text, sizeof text, 0) == 5 && memcmp(text, "hello", 5) == 0);
    CHECK(send(peer, "world", 5, 0) == 5);
    do got = next_packet(net, &w, &decoder, 6, in);
    while (got == 40 && !(in[33] & 0x01));
    CHECK(got == 45 && memcmp(in + 40, "world", 5) == 0 && rd32(in + 24) == server_seq);
    close(peer);
    uint32_t fin_seq = 0;
    for (int i = 0; i < 4 && !fin_seq; ++i) {
        got = next_packet(net, &w, &decoder, 6, in);
        if (got && (in[33] & 0x01)) fin_seq = rd32(in + 24);
    }
    CHECK(fin_seq == server_seq + 5);
    length = make_tcp(packet, ios, 49152, loopback, port, 106, fin_seq + 1, 0x11, NULL);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got == 40 && in[33] == 0x10 && rd32(in + 28) == 107);

    /* a closed port is refused with a reset to the syn */
    close(server);
    length = make_tcp(packet, ios, 49153, loopback, port, 500, 0, 0x02, NULL);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got == 40 && in[33] == 0x14 && rd32(in + 28) == 501 && rd16(in + 22) == 49153);

    /* udp out and back */
    int echo = listener(SOCK_DGRAM, &port);
    const uint8_t ping[] = { 'p', 'i', 'n', 'g' };
    length = make_udp(packet, ios, 40000, loopback, port, ping, sizeof ping);
    send_packet(net, packet, length);
    struct sockaddr_in from;
    socklen_t size = sizeof from;
    uint8_t datagram[16];
    CHECK(readable(echo, 5000) &&
          recvfrom(echo, datagram, sizeof datagram, 0, (struct sockaddr *)&from, &size) == 4);
    CHECK(sendto(echo, "pong", 4, 0, (struct sockaddr *)&from, size) == 4);
    got = next_packet(net, &w, &decoder, 17, in);
    CHECK(got == 32 && rd16(in + 20) == port && rd16(in + 22) == 40000 && memcmp(in + 28, "pong", 4) == 0);
    CHECK(transport_ok(in, got));
    close(echo);

    /* dns through the host resolver */
    const uint8_t query[] = { 0xab, 0xcd, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0,
        9, 'l', 'o', 'c', 'a', 'l', 'h', 'o', 's', 't', 0, 0, 1, 0, 1 };
    const uint8_t resolver[4] = { 10, 0, 2, 3 };
    length = make_udp(packet, ios, 40001, resolver, 53, query, sizeof query);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 17, in);
    CHECK(got >= 28 + 12 + 15 + 16 && rd16(in + 20) == 53 && rd16(in + 28) == 0xabcd);
    CHECK(got >= 28 + 12 + 15 + 16 && (rd16(in + 30) & 0x000f) == 0 && rd16(in + 34) >= 1 &&
          memcmp(in + 28 + 27 + 12, loopback, 4) == 0);
    uint8_t aaaa[sizeof query];
    memcpy(aaaa, query, sizeof query);
    aaaa[24] = 28;
    length = make_udp(packet, ios, 40002, resolver, 53, aaaa, sizeof aaaa);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 17, in);
    CHECK(got == 28 + 12 + 15 && rd16(in + 34) == 0 && (rd16(in + 30) & 0x000f) == 0);

    /* the gateway clock uses host realtime even when ios time is stale */
    const uint8_t gateway[4] = {10, 0, 2, 2};
    uint8_t time_request[BRIGHTON_TIME_REQUEST_SIZE];
    brighton_time_request(12345, time_request);
    time_t before = time(NULL);
    length = make_udp(packet, ios, 40003, gateway, BRIGHTON_TIME_PORT, time_request, sizeof time_request);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 17, in);
    uint64_t host_seconds = 0;
    uint32_t host_fraction = 0;
    CHECK(got == 28 + BRIGHTON_TIME_RESPONSE_SIZE);
    CHECK(rd16(in + 20) == BRIGHTON_TIME_PORT && rd16(in + 22) == 40003);
    CHECK(memcmp(in + 12, gateway, 4) == 0 && ip_ok(in) && transport_ok(in, got));
    CHECK(brighton_time_read(in + 28, got - 28, 12345, &host_seconds, &host_fraction) == 0);
    CHECK(host_seconds >= (uint64_t)before && host_seconds <= (uint64_t)time(NULL));

    /* the gateway answers ping */
    uint8_t echo_request[28] = { 0x45, 0, 0, 28, 0, 0, 0, 0, 64, 1, 0, 0, 10, 0, 2, 15, 10, 0, 2, 2,
        8, 0, 0, 0, 0x12, 0x34, 0, 1 };
    fill_checksums(echo_request, sizeof echo_request);
    send_packet(net, echo_request, sizeof echo_request);
    got = next_packet(net, &w, &decoder, 1, in);
    CHECK(got == 28 && in[20] == 0 && rd16(in + 24) == 0x1234 && memcmp(in + 16, ios, 4) == 0);

    brighton_net_stats stats;
    brighton_net_get_stats(net, &stats);
    CHECK(stats.tcp_opened == 1 && stats.tcp_refused == 1 && stats.dns_queries == 2);
    CHECK(stats.packets_from_ios >= 8 && stats.packets_to_ios >= 8);
    brighton_net_destroy(net);

    /* without the test flag the ios cannot reach the host's loopback */
    CHECK(brighton_net_create(&net, 0, on_wake, &w, error, sizeof error) == BRIGHTON_NET_OK);
    if (!net) return;
    brighton_slip_decoder_reset(&decoder);
    server = listener(SOCK_STREAM, &port);
    length = make_tcp(packet, ios, 49154, loopback, port, 900, 0, 0x02, NULL);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got == 40 && in[33] == 0x14 && rd32(in + 28) == 901);
    CHECK(!readable(server, 100));
    close(server);
    brighton_net_destroy(net);
}

/* the ios side of a forwarded connection is played by hand: the link
   opens it from the gateway and the ios answers like sshd would */

static int client_to(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(port);
    if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        perror("forward client");
        if (fd >= 0) close(fd);
        return -1;
    }
    return fd;
}

static void test_forward(void) {
    waker w = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0 };
    brighton_net *net = NULL;
    char error[128];
    uint16_t port = 0, extra = 0;
    const uint8_t gateway[4] = { 10, 0, 2, 2 };
    CHECK(brighton_net_create(&net, 0, on_wake, &w, error, sizeof error) == BRIGHTON_NET_OK);
    if (!net) return;
    CHECK(brighton_net_forward_open(net, 0, 0, 22, &port, error, sizeof error) == BRIGHTON_NET_OK && port);
    CHECK(brighton_net_forward_open(net, 0, port, 22, &extra, error, sizeof error) == BRIGHTON_NET_SYSTEM &&
          !extra && error[0]);
    CHECK(brighton_net_forward_open(net, 2, 0, 22, &extra, error, sizeof error) == BRIGHTON_NET_ARGUMENT);
    CHECK(brighton_net_forward_open(net, 0, 0, 0, &extra, error, sizeof error) == BRIGHTON_NET_ARGUMENT);
    CHECK(brighton_net_forward_open(NULL, 0, 0, 22, &extra, error, sizeof error) == BRIGHTON_NET_ARGUMENT);
    for (int i = 1; i < BRIGHTON_NET_FORWARDS_MAX; ++i)
        CHECK(brighton_net_forward_open(net, 0, 0, 80, NULL, NULL, 0) == BRIGHTON_NET_OK);
    CHECK(brighton_net_forward_open(net, 0, 0, 80, NULL, error, sizeof error) == BRIGHTON_NET_BUSY && error[0]);

    brighton_slip_decoder decoder;
    brighton_slip_decoder_reset(&decoder);
    uint8_t packet[BRIGHTON_NET_MTU], in[BRIGHTON_NET_MTU];

    /* handshake, data both ways, close from the host */
    int client = client_to(port);
    size_t got = next_packet(net, &w, &decoder, 6, in);
    CHECK(client >= 0 && got >= 40 && in[33] == 0x02 && ip_ok(in) && transport_ok(in, got));
    CHECK(memcmp(in + 12, gateway, 4) == 0 && memcmp(in + 16, ios, 4) == 0 && rd16(in + 22) == 22);
    uint16_t ephemeral = rd16(in + 20);
    uint32_t seq = rd32(in + 24) + 1;
    size_t length = make_tcp(packet, ios, 22, gateway, ephemeral, 7000, seq, 0x12, NULL);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got == 40 && in[33] == 0x10 && rd32(in + 24) == seq && rd32(in + 28) == 7001);
    CHECK(send(client, "ssh", 3, 0) == 3);
    do got = next_packet(net, &w, &decoder, 6, in);
    while (got == 40);
    CHECK(got == 43 && memcmp(in + 40, "ssh", 3) == 0 && rd32(in + 24) == seq && transport_ok(in, got));
    length = make_tcp(packet, ios, 22, gateway, ephemeral, 7001, seq + 3, 0x18, "ok");
    send_packet(net, packet, length);
    char text[8] = { 0 };
    CHECK(readable(client, 5000) && recv(client, text, sizeof text, 0) == 2 && memcmp(text, "ok", 2) == 0);
    close(client);
    uint32_t fin_seq = 0;
    for (int i = 0; i < 4 && !fin_seq; ++i) {
        got = next_packet(net, &w, &decoder, 6, in);
        if (got && (in[33] & 0x01)) fin_seq = rd32(in + 24);
    }
    CHECK(fin_seq == seq + 3);
    length = make_tcp(packet, ios, 22, gateway, ephemeral, 7003, fin_seq + 1, 0x11, NULL);
    send_packet(net, packet, length);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(got == 40 && in[33] == 0x10 && rd32(in + 28) == 7004);

    /* a closed ios port resets the syn and the host client sees the close */
    client = client_to(port);
    got = next_packet(net, &w, &decoder, 6, in);
    CHECK(client >= 0 && got >= 40 && in[33] == 0x02);
    length = make_tcp(packet, ios, 22, gateway, rd16(in + 20), 0, rd32(in + 24) + 1, 0x14, NULL);
    send_packet(net, packet, length);
    char byte;
    CHECK(readable(client, 5000) && recv(client, &byte, 1, 0) == 0);
    close(client);

    /* a ios that never answers is given up on after the connect timeout */
    client = client_to(port);
    CHECK(client >= 0 && readable(client, 10 * CONNECT_TIMEOUT_MS) && recv(client, &byte, 1, 0) == 0);
    if (client >= 0) close(client);

    /* a syn aimed at the gateway never opens a connection */
    length = make_tcp(packet, ios, 40000, gateway, ephemeral, 1, 0, 0x02, NULL);
    send_packet(net, packet, length);
    length = make_tcp(packet, ios, 22, gateway, 1234, 1, 0, 0x10, NULL);
    send_packet(net, packet, length);
    uint8_t echo_request[28] = { 0x45, 0, 0, 28, 0, 0, 0, 0, 64, 1, 0, 0, 10, 0, 2, 15, 10, 0, 2, 2,
        8, 0, 0, 0, 0x12, 0x34, 0, 1 };
    fill_checksums(echo_request, sizeof echo_request);
    send_packet(net, echo_request, sizeof echo_request);
    got = next_packet(net, &w, &decoder, 1, in);
    CHECK(got == 28 && in[20] == 0);
    brighton_net_stats stats;
    brighton_net_get_stats(net, &stats);
    CHECK(stats.forward_opened == 1 && stats.forward_refused == 2 && stats.dropped_from_ios >= 2);
    brighton_net_destroy(net);
}

static void test_host_time(void) {
    uint8_t request[BRIGHTON_TIME_REQUEST_SIZE], response[BRIGHTON_TIME_RESPONSE_SIZE];
    uint64_t seconds = 99;
    uint32_t fraction = 99;
    brighton_time_request(UINT64_C(0x0102030405060708), request);
    CHECK(request[8] == 1 && request[15] == 8);
    CHECK(brighton_time_answer(request, sizeof request, 1760000000, 999999, response, sizeof response) == 0);
    CHECK(brighton_time_read(response, sizeof response, UINT64_C(0x0102030405060708), &seconds, &fraction) == 0);
    CHECK(seconds == 1760000000 && fraction == 999999);
    CHECK(brighton_time_read(response, sizeof response, 9, &seconds, &fraction) == -1);
    CHECK(seconds == 0 && fraction == 0);
    CHECK(brighton_time_read(response, sizeof response - 1, 0, &seconds, &fraction) == -1);
    CHECK(brighton_time_answer(request, sizeof request - 1, 0, 0, response, sizeof response) == -1);
    CHECK(brighton_time_answer(request, sizeof request, 0, 1000000, response, sizeof response) == -1);
    CHECK(brighton_time_answer(request, sizeof request, 0, 0, response, sizeof response - 1) == -1);
    request[0] ^= 1;
    CHECK(brighton_time_answer(request, sizeof request, 0, 0, response, sizeof response) == -1);
    response[0] ^= 1;
    CHECK(brighton_time_read(response, sizeof response, 0, &seconds, &fraction) == -1);
}

static void test_ios3_route_plan(void) {
    const uint8_t gateway[4] = {10, 0, 2, 2};
    uint8_t bytes[BRIGHTON_IOS3_ROUTE_MAX + 1];
    size_t length = 99;
    memset(bytes, 0xA5, sizeof bytes);
    CHECK(brighton_ios3_route_message(5, gateway, 0, 123, bytes, 115, &length) == -1);
    CHECK(length == 0 && bytes[0] == 0xA5);
    CHECK(brighton_ios3_route_message(0, gateway, 0, 123, bytes, sizeof bytes, &length) == -1);
    CHECK(brighton_ios3_route_message(5, gateway, 2, 123, bytes, sizeof bytes, &length) == -1);
    CHECK(brighton_ios3_route_message(5, gateway, 0, 123, bytes, sizeof bytes, &length) == 0);
    const uint8_t header[] = {116, 0, 5, 1, 5, 0, 0, 0, 5, 8, 0, 0, 3, 0, 0, 0, 123, 0, 0, 0, 1, 0, 0, 0};
    const uint8_t addresses[] = {16, 2, 0, 0, 10, 0, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 8, 18, 5, 0, 0, 0, 0, 0};
    CHECK(length == 116 && memcmp(bytes, header, sizeof header) == 0);
    CHECK(memcmp(bytes + 92, addresses, sizeof addresses) == 0 && bytes[116] == 0xA5);
    CHECK(brighton_ios3_route_message(5, gateway, 1, 123, bytes, 140, &length) == 0);
    CHECK(length == 140 && bytes[0] == 140 && bytes[8] == 3 && bytes[12] == 7 && bytes[20] == 2);
    CHECK(bytes[96] == 0 && bytes[108] == 16 && bytes[109] == 2 && memcmp(bytes + 112, gateway, 4) == 0);
    CHECK(bytes[124] == 16 && bytes[125] == 2 && bytes[128] == 0 && bytes[140] == 0xA5);
}

int main(void) {
    test_ios3_route_plan();
    test_host_time();
    test_slip();
    test_dns();
    test_capture();
    test_link();
    test_forward();
    if (failures) {
        fprintf(stderr, "%d net checks failed\n", failures);
        return 1;
    }
    puts("net checks passed");
    return 0;
}
