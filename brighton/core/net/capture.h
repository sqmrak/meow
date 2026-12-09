#ifndef BRIGHTON_CAPTURE_H
#define BRIGHTON_CAPTURE_H

#include <stddef.h>
#include <stdint.h>

/* ipv4 packet handling between the ios link and lwip, adapted from
   senko's daemon/core/tun_nat.c.

   lwip only accepts segments addressed to its own interface and port, while
   the ios connects to any internet address. every captured tcp flow gets a
   slot, and its segments are rewritten on the way in and out:

     ios -> stack   G:g -> D:d   becomes   S:s -> L:P
     stack -> ios   L:P -> S:s   becomes   D:d -> G:g

   L:P is the stack's one listener, S a reserved synthetic peer address and
   s = BRIGHTON_CAPTURE_PORT_BASE + slot. the first syn of a flow is held
   until the host connect succeeds (accept) or fails (reject), so the ios
   sees a refused port as a reset from that port and not as a connection
   that opens and then dies */

#define BRIGHTON_CAPTURE_MAX 128
#define BRIGHTON_CAPTURE_SYN_MAX 120
#define BRIGHTON_CAPTURE_PORT_BASE 40000u

#define BRIGHTON_IP_TCP 6
#define BRIGHTON_IP_UDP 17
#define BRIGHTON_IP_ICMP 1

typedef struct {
    uint8_t source[4];
    uint8_t destination[4];
    uint16_t source_port;
    uint16_t destination_port;
} brighton_flow_key;

typedef enum {
    BRIGHTON_CAPTURE_FREE = 0,
    BRIGHTON_CAPTURE_PENDING,  /* the syn waits for the host connect */
    BRIGHTON_CAPTURE_ACTIVE,
    BRIGHTON_CAPTURE_DRAINING  /* closed, lwip may still hold the pcb */
} brighton_capture_state;

typedef enum {
    BRIGHTON_CAPTURE_PASS = 0, /* hand the (possibly rewritten) packet on */
    BRIGHTON_CAPTURE_NEW,      /* a syn opened a pending slot */
    BRIGHTON_CAPTURE_HELD,     /* a repeated syn for a pending slot */
    BRIGHTON_CAPTURE_DROP
} brighton_capture_verdict;

typedef enum {
    BRIGHTON_DROP_NONE = 0,
    BRIGHTON_DROP_MALFORMED,
    BRIGHTON_DROP_CHECKSUM,
    BRIGHTON_DROP_FRAGMENT,
    BRIGHTON_DROP_PROTOCOL,
    BRIGHTON_DROP_NO_FLOW,
    BRIGHTON_DROP_PENDING,
    BRIGHTON_DROP_TABLE_FULL,
    BRIGHTON_DROP_RESERVED,
    BRIGHTON_DROP_REASON_COUNT
} brighton_drop_reason;

typedef struct {
    brighton_capture_state state;
    brighton_flow_key key; /* the tuple as the ios sent it */
    size_t syn_length;
    uint8_t syn[BRIGHTON_CAPTURE_SYN_MAX];
} brighton_capture_entry;

typedef struct {
    uint8_t local[4];     /* the stack's own address */
    uint8_t synthetic[4]; /* the peer every captured flow appears to come from */
    uint16_t listen_port;
    brighton_capture_entry entries[BRIGHTON_CAPTURE_MAX];
    uint64_t dropped[BRIGHTON_DROP_REASON_COUNT];
} brighton_capture;

/* a validated ipv4 packet: no fragments, header checksum correct, lengths
   consistent. transport points into the packet */
typedef struct {
    uint8_t protocol;
    size_t header_length;
    uint8_t *source;
    uint8_t *destination;
    uint8_t *transport;
    size_t transport_length;
} brighton_ipv4_view;

brighton_drop_reason brighton_ipv4_view_packet(uint8_t *packet, size_t length, brighton_ipv4_view *view);

/* 0 on success, -1 when the addresses or port cannot work */
int brighton_capture_init(brighton_capture *capture, const uint8_t local[4],
                          const uint8_t synthetic[4], uint16_t listen_port);

/* a tcp segment from the ios. on PASS it was rewritten in place for the
   stack; on NEW the syn is held in *slot until accept or reject */
brighton_capture_verdict brighton_capture_inbound(brighton_capture *capture, uint8_t *packet,
                                                  size_t length, size_t *slot,
                                                  brighton_drop_reason *reason);

/* a packet from the stack, rewritten in place back to the ios view */
brighton_capture_verdict brighton_capture_outbound(brighton_capture *capture, uint8_t *packet,
                                                   size_t length, size_t *slot,
                                                   brighton_drop_reason *reason);

/* the host connected: *out gets the held syn translated for the stack */
int brighton_capture_accept(brighton_capture *capture, size_t slot, uint8_t *out,
                            size_t capacity, size_t *out_length);

/* the host refused: the slot is freed and *out gets a reset from the
   original destination */
int brighton_capture_reject(brighton_capture *capture, size_t slot, uint8_t *out,
                            size_t capacity, size_t *out_length);

/* an active flow is done; the slot stays reserved until release, once lwip
   no longer holds a connection on its synthetic port */
void brighton_capture_close(brighton_capture *capture, size_t slot);
void brighton_capture_release(brighton_capture *capture, size_t slot);

const brighton_capture_entry *brighton_capture_entry_at(const brighton_capture *capture, size_t slot);
uint16_t brighton_capture_port(size_t slot);
int brighton_capture_slot_for_port(uint16_t port, size_t *slot);

/* a udp datagram from the ios: 1 with the tuple and payload, 0 when the
   packet is not udp, -1 when it is malformed */
int brighton_udp_view(uint8_t *packet, size_t length, brighton_flow_key *key,
                      const uint8_t **payload, size_t *payload_length);

/* a datagram for the ios from key->destination to key->source. 0 or -1
   when it does not fit capacity */
int brighton_udp_build(const brighton_flow_key *key, const uint8_t *payload,
                       size_t payload_length, uint8_t *out, size_t capacity,
                       size_t *out_length);

#endif
