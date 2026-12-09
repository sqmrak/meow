#ifndef BRIGHTON_NET_H
#define BRIGHTON_NET_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* the host end of the ios serial network link. the ios daemon
   (ios-tools/brighton_netd) frames ipv4 packets with slip on its uart;
   this side terminates its tcp in lwip, forwards udp, answers dns and
   reaches the internet through ordinary host sockets, without root.

   the link is point to point:
     ios   10.0.2.15
     gateway 10.0.2.2, the lwip end, answers ping
     dns     10.0.2.3, udp port 53
   loopback, link, multicast and broadcast destinations are refused */

#define BRIGHTON_NET_MTU 1500

enum {
    BRIGHTON_NET_OK = 0,
    BRIGHTON_NET_ARGUMENT = -1,
    BRIGHTON_NET_BUSY = -2,   /* another link exists; lwip is one per process */
    BRIGHTON_NET_SYSTEM = -3
};

/* host tests reach their own listeners on 127.0.0.1. sessions never set it,
   since ios code must not reach services bound to the phone's loopback */
#define BRIGHTON_NET_ALLOW_LOOPBACK 1u

typedef struct brighton_net brighton_net;

/* called on the network thread when bytes for the ios become available
   after the link was drained. it must not call back into the link */
typedef void (*brighton_net_wake)(void *context);

int brighton_net_create(brighton_net **net, uint32_t flags, brighton_net_wake wake,
                        void *context, char *error, size_t error_capacity);
/* stops the network thread, closes every host socket and frees the link */
void brighton_net_destroy(brighton_net *net);

/* bytes the ios transmitted. returns how many were taken; the rest must
   stay in the uart until the link drains */
size_t brighton_net_write(brighton_net *net, const uint8_t *bytes, size_t length);
/* bytes for the ios receiver, up to capacity */
size_t brighton_net_read(brighton_net *net, uint8_t *bytes, size_t capacity);

/* a tcp port on the host that reaches a tcp port of the ios, for ssh.
   the ios sees each connection come from the gateway, 10.0.2.2. the port
   listens on loopback unless BRIGHTON_NET_FORWARD_ANY asks for every host
   interface. host_port 0 picks a free port, reported in *bound_port.
   returns BRIGHTON_NET_BUSY when BRIGHTON_NET_FORWARDS_MAX are open and
   BRIGHTON_NET_SYSTEM, with the reason in error, when the port cannot be bound.
   the listener lives until the link is destroyed */
#define BRIGHTON_NET_FORWARD_ANY 1u
#define BRIGHTON_NET_FORWARDS_MAX 4

int brighton_net_forward_open(brighton_net *net, uint32_t flags, uint16_t host_port,
                              uint16_t ios_port, uint16_t *bound_port,
                              char *error, size_t error_capacity);

typedef struct {
    uint64_t packets_from_ios;
    uint64_t packets_to_ios;
    uint64_t dropped_from_ios; /* malformed, refused or unroutable */
    uint64_t dropped_to_ios;   /* the ios receive buffer was full */
    uint64_t tcp_opened;
    uint64_t tcp_refused;
    uint64_t dns_queries;
    uint32_t tcp_active;
    uint32_t udp_active;
    uint64_t forward_opened;     /* forwarded connections the ios accepted */
    uint64_t forward_refused;    /* the ios refused, stayed silent or no slot was free */
} brighton_net_stats;

void brighton_net_get_stats(brighton_net *net, brighton_net_stats *stats);

#ifdef __cplusplus
}
#endif

#endif
