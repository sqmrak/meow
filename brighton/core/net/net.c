#include "include/brighton_net.h"

#include "capture.h"
#include "dns.h"
#include "host_time.h"
#include "slip.h"

#include "lwip/init.h"
#include "lwip/ip4.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/priv/tcp_priv.h"
#include "lwip/tcp.h"
#include "lwip/timeouts.h"

#include "host_socket.h"
#include "../host/brighton_host_threads.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(_WIN32)
#include <bcrypt.h>
#elif !defined(__APPLE__)
#include <sys/random.h>
#endif

#define LISTEN_PORT 7
#define TO_HOST_CAPACITY (256u * 1024u)
#define TO_IOS_CAPACITY (1024u * 1024u)
/* host sockets are read only while this much room is left for the ios,
   more than one full tcp window of every busy flow needs in practice */
#define TO_IOS_RESERVE (256u * 1024u)
#define FRAME_ENCODED_MAX BRIGHTON_SLIP_ENCODED_MAX(BRIGHTON_NET_MTU)
#ifndef CONNECT_TIMEOUT_MS
#define CONNECT_TIMEOUT_MS 15000u
#endif
#define UDP_FLOWS 64
#define UDP_PEERS 8
#define UDP_IDLE_MS 120000u
#define UDP_PAYLOAD_MAX (BRIGHTON_NET_MTU - 28)
#define DNS_JOBS 32
#define DNS_WORKERS 4
#define DNS_TTL 60u
#define HOST_CHUNK 16384u
#define WRITE_RETRY_MS 50u
/* flows toward the ios, after the ios-initiated ones in the same table */
#define FORWARD_FLOWS 16
#define FLOW_COUNT (BRIGHTON_CAPTURE_MAX + FORWARD_FLOWS)
#define FORWARD_BACKLOG 4
#define FORWARD_ACCEPTS_PER_ROUND 4

static const uint8_t ios_address[4] = { 10, 0, 2, 15 };
static const uint8_t gateway_address[4] = { 10, 0, 2, 2 };
static const uint8_t dns_address[4] = { 10, 0, 2, 3 };
static const uint8_t synthetic_address[4] = { 10, 0, 2, 254 };

typedef struct {
    uint8_t *data;
    size_t capacity, head, length;
} ring;

/* FLOW_FORWARDING: a host client was accepted and lwip is still opening the
   connection to the ios */
enum { FLOW_FREE = 0, FLOW_CONNECTING, FLOW_ACCEPTING, FLOW_OPEN, FLOW_DRAINING, FLOW_FORWARDING };

typedef struct {
    int state;
    host_socket fd;
    uint64_t deadline_ms;
    uint64_t retry_ms; /* lwip had no memory for host bytes, try again then */
    struct tcp_pcb *pcb;
    struct pbuf *to_host; /* ios bytes not written to the host socket yet */
    int ios_eof;
    int host_eof;
    int host_shut;
    int failed;
    struct brighton_net *owner; /* forwards only, for callbacks lwip makes with the flow */
} tcp_flow;

typedef struct {
    host_socket fd;
    uint16_t ios_port;
    uint64_t last_ms;
    size_t peer_count;
    struct sockaddr_in peers[UDP_PEERS]; /* replies are accepted only from these */
} udp_flow;

typedef struct {
    brighton_dns_query query;
    uint16_t ios_port;
    int rcode;
    size_t count;
    uint8_t addresses[BRIGHTON_DNS_ANSWERS_MAX][4];
} dns_job;

/* shared with detached getaddrinfo workers, which can outlive the link:
   getaddrinfo cannot be interrupted, and destroy must not wait for it */
typedef struct {
    brighton_mutex lock;
    int references;
    int cancelled;
    host_socket wake_fd;
    int workers;
    size_t queued, done;
    dns_job queue[DNS_JOBS];
    dns_job results[DNS_JOBS];
} resolver;

struct brighton_net {
    brighton_mutex lock;
    ring to_host;
    ring to_ios;
    int to_host_signaled;
    int to_ios_blocked;
    brighton_net_stats stats;

    uint32_t flags;
    brighton_net_wake wake;
    void *context;
    host_socket wake_fds[2];
    int stopping;
    brighton_host_thread thread;
    /* host listeners of the port forwards, appended under the lock */
    struct {
        host_socket fd;
        uint16_t ios_port;
    } forwards[BRIGHTON_NET_FORWARDS_MAX];
    size_t forward_count;

    /* everything below is owned by the network thread */
    struct netif netif;
    struct tcp_pcb *listener;
    brighton_capture capture;
    brighton_slip_decoder decoder;
    tcp_flow flows[FLOW_COUNT];
    udp_flow udp[UDP_FLOWS];
    resolver *resolver;
};

static brighton_mutex instance_lock = BRIGHTON_MUTEX_INITIALIZER;
static int instance_exists;

static uint64_t now_ms(void) {
#ifdef _WIN32
    return GetTickCount64();
#else
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
#endif
}

u32_t sys_now(void) {
    return (u32_t)now_ms();
}

/* tcp initial sequence numbers come from here */
uint32_t brighton_net_random(void) {
    uint32_t value;
#if defined(__APPLE__)
    value = arc4random();
#elif defined(_WIN32)
    if (BCryptGenRandom(NULL, (PUCHAR)&value, sizeof(value), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        abort();
#else
    while (getrandom(&value, sizeof value, 0) != (ssize_t)sizeof value) {
        if (errno != EINTR) abort();
    }
#endif
    return value;
}

static void set_error(char *error, size_t capacity, const char *text) {
    if (error && capacity) snprintf(error, capacity, "%s", text);
}

static void set_forward_error(char *error, size_t capacity, const char *step, uint16_t port, int problem) {
    if (!error || !capacity) return;
#ifdef _WIN32
    snprintf(error, capacity, "cannot %s forward port %u: Windows error %d", step, (unsigned)port, problem);
#else
    snprintf(error, capacity, "cannot %s forward port %u: %s", step, (unsigned)port, strerror(problem));
#endif
}

static size_t ring_space(const ring *r) {
    return r->capacity - r->length;
}

static void ring_push(ring *r, const uint8_t *bytes, size_t length) {
    size_t tail = (r->head + r->length) % r->capacity;
    size_t first = length < r->capacity - tail ? length : r->capacity - tail;
    memcpy(r->data + tail, bytes, first);
    memcpy(r->data, bytes + first, length - first);
    r->length += length;
}

static size_t ring_pop(ring *r, uint8_t *bytes, size_t capacity) {
    size_t length = capacity < r->length ? capacity : r->length;
    size_t first = length < r->capacity - r->head ? length : r->capacity - r->head;
    memcpy(bytes, r->data + r->head, first);
    memcpy(bytes + first, r->data, length - first);
    r->head = (r->head + length) % r->capacity;
    r->length -= length;
    return length;
}

static void signal_fd(host_socket fd) {
    uint8_t byte = 1;
    /* a full channel already holds a wakeup */
#ifdef _WIN32
    while (host_socket_send(fd, &byte, 1, 0) < 0 && host_socket_error() == HOST_INTERRUPTED) {}
#else
    while (write(fd, &byte, 1) < 0 && errno == EINTR) {}
#endif
}

static void drain_wake_channel(host_socket fd) {
    uint8_t sink[64];
#ifdef _WIN32
    while (host_socket_recv(fd, sink, sizeof(sink), 0) > 0) {}
#else
    while (read(fd, sink, sizeof(sink)) > 0) {}
#endif
}

#ifdef _WIN32
static int socket_start_error;
static void cleanup_sockets(void) { WSACleanup(); }
static void initialize_sockets(void) {
    WSADATA data;
    socket_start_error = WSAStartup(MAKEWORD(2, 2), &data);
    if (!socket_start_error && atexit(cleanup_sockets) != 0) {
        WSACleanup();
        socket_start_error = WSASYSNOTREADY;
    }
}
#endif

static int create_wake_channel(host_socket fds[2]) {
#ifdef _WIN32
    /* winsock polls sockets only, so exchange wakeups on two connected loopback endpoints */
    struct sockaddr_in addresses[2] = {{0}, {0}};
    for (size_t i = 0; i < 2; ++i) {
        fds[i] = host_socket_open(SOCK_DGRAM);
        if (fds[i] == HOST_SOCKET_INVALID) return -1;
        addresses[i].sin_family = AF_INET;
        addresses[i].sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        host_socklen size = sizeof(addresses[i]);
        if (bind(fds[i], (const struct sockaddr *)&addresses[i], size) != 0 ||
            getsockname(fds[i], (struct sockaddr *)&addresses[i], &size) != 0)
            return -1;
    }
    if (connect(fds[0], (const struct sockaddr *)&addresses[1], sizeof(addresses[1])) != 0 ||
        connect(fds[1], (const struct sockaddr *)&addresses[0], sizeof(addresses[0])) != 0)
        return -1;
#else
    if (pipe(fds) != 0) return -1;
#endif
    for (size_t i = 0; i < 2; ++i) {
        if (host_socket_nonblocking(fds[i]) != 0 || host_socket_private(fds[i]) != 0)
            return -1;
    }
    return 0;
}

static int destination_allowed(const brighton_net *net, const uint8_t *address) {
    if (address[0] == 0 || address[0] >= 224) return 0;
    if (address[0] == 127) return (net->flags & BRIGHTON_NET_ALLOW_LOOPBACK) != 0;
    if (address[0] == 10 && address[1] == 0 && address[2] == 2) return 0;
    return 1;
}

/* whole frames only: a partial frame would corrupt the next one */
static int send_to_ios(brighton_net *net, const uint8_t *packet, size_t length) {
    uint8_t encoded[FRAME_ENCODED_MAX];
    size_t size = brighton_slip_encode(packet, length, encoded, sizeof encoded);
    if (!size) return -1;
    brighton_mutex_lock(&net->lock);
    int was_empty = net->to_ios.length == 0;
    int fits = ring_space(&net->to_ios) >= size;
    if (fits) {
        ring_push(&net->to_ios, encoded, size);
        ++net->stats.packets_to_ios;
    } else {
        net->to_ios_blocked = 1;
    }
    brighton_mutex_unlock(&net->lock);
    if (fits && was_empty && net->wake) net->wake(net->context);
    return fits ? 0 : -1;
}

static void count_drop(brighton_net *net) {
    brighton_mutex_lock(&net->lock);
    ++net->stats.dropped_from_ios;
    brighton_mutex_unlock(&net->lock);
}

static err_t link_output(struct netif *netif, struct pbuf *p, const ip4_addr_t *address) {
    (void)address;
    brighton_net *net = netif->state;
    uint8_t packet[BRIGHTON_NET_MTU];
    if (p->tot_len > sizeof packet || pbuf_copy_partial(p, packet, p->tot_len, 0) != p->tot_len)
        return ERR_BUF;
    if (brighton_capture_outbound(&net->capture, packet, p->tot_len, NULL, NULL) != BRIGHTON_CAPTURE_PASS)
        return ERR_OK; /* dropped on purpose: a retry would be refused the same way */
    if (send_to_ios(net, packet, p->tot_len) != 0) {
        brighton_mutex_lock(&net->lock);
        ++net->stats.dropped_to_ios;
        brighton_mutex_unlock(&net->lock);
        /* keeps the segment queued in lwip; tcp sends it again */
        return ERR_MEM;
    }
    return ERR_OK;
}

static err_t link_setup(struct netif *netif) {
    netif->name[0] = 'g';
    netif->name[1] = 's';
    netif->mtu = BRIGHTON_NET_MTU;
    netif->output = link_output;
    netif->flags = NETIF_FLAG_UP | NETIF_FLAG_LINK_UP;
    return ERR_OK;
}

static void inject(brighton_net *net, const uint8_t *packet, size_t length) {
    struct pbuf *p = pbuf_alloc(PBUF_RAW, (u16_t)length, PBUF_POOL);
    if (!p) {
        count_drop(net);
        return;
    }
    if (pbuf_take(p, packet, (u16_t)length) != ERR_OK || net->netif.input(p, &net->netif) != ERR_OK) {
        pbuf_free(p);
        count_drop(net);
    }
}

/* tcp */

static void detach_pcb(struct tcp_pcb *pcb) {
    tcp_arg(pcb, NULL);
    tcp_recv(pcb, NULL);
    tcp_sent(pcb, NULL);
    tcp_err(pcb, NULL);
}

static int stack_holds_slot(size_t slot) {
    /* a forward detaches its pcb when it closes, and lwip finishes the
       time-wait on its own */
    if (slot >= BRIGHTON_CAPTURE_MAX) return 0;
    uint16_t port = brighton_capture_port(slot);
    for (struct tcp_pcb *pcb = tcp_active_pcbs; pcb; pcb = pcb->next)
        if (pcb->local_port == LISTEN_PORT && pcb->remote_port == port) return 1;
    for (struct tcp_pcb *pcb = tcp_tw_pcbs; pcb; pcb = pcb->next)
        if (pcb->local_port == LISTEN_PORT && pcb->remote_port == port) return 1;
    return 0;
}

static void close_host(tcp_flow *flow) {
    if (flow->fd != HOST_SOCKET_INVALID) host_socket_close(flow->fd);
    flow->fd = HOST_SOCKET_INVALID;
    if (flow->to_host) pbuf_free(flow->to_host);
    flow->to_host = NULL;
}

static void forget_flow(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    close_host(flow);
    flow->pcb = NULL;
    flow->state = FLOW_FREE;
    brighton_capture_release(&net->capture, slot);
    brighton_mutex_lock(&net->lock);
    --net->stats.tcp_active;
    brighton_mutex_unlock(&net->lock);
}

/* the host side failed: the ios gets a reset */
static void abort_flow(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    if (flow->pcb) {
        detach_pcb(flow->pcb);
        tcp_abort(flow->pcb);
        flow->pcb = NULL;
    }
    close_host(flow);
    brighton_capture_close(&net->capture, slot);
    flow->state = FLOW_DRAINING;
}

static void refuse_flow(brighton_net *net, size_t slot) {
    uint8_t reset[40];
    size_t length = 0;
    if (brighton_capture_reject(&net->capture, slot, reset, sizeof reset, &length) == 0)
        (void)send_to_ios(net, reset, length);
    else
        brighton_capture_release(&net->capture, slot);
    tcp_flow *flow = &net->flows[slot];
    close_host(flow);
    flow->state = FLOW_FREE;
    brighton_mutex_lock(&net->lock);
    --net->stats.tcp_active;
    ++net->stats.tcp_refused;
    brighton_mutex_unlock(&net->lock);
}

static void on_flow_error(void *arg, err_t err) {
    (void)err;
    tcp_flow *flow = arg;
    /* lwip already freed the pcb */
    if (flow) {
        flow->pcb = NULL;
        flow->failed = 1;
    }
}

/* ios bytes are acknowledged to the ios only once the host socket took
   them, so the ios window follows the host connection */
static err_t on_flow_receive(void *arg, struct tcp_pcb *pcb, struct pbuf *p, err_t err) {
    (void)err;
    tcp_flow *flow = arg;
    if (!flow) {
        if (p) pbuf_free(p);
        tcp_abort(pcb);
        return ERR_ABRT;
    }
    if (!p) flow->ios_eof = 1;
    else if (flow->to_host) pbuf_cat(flow->to_host, p);
    else flow->to_host = p;
    return ERR_OK;
}

static err_t on_accept(void *arg, struct tcp_pcb *pcb, err_t err) {
    brighton_net *net = arg;
    size_t slot;
    if (err != ERR_OK || !pcb || !net) return ERR_VAL;
    if (!brighton_capture_slot_for_port(pcb->remote_port, &slot) ||
        net->flows[slot].state != FLOW_ACCEPTING) {
        tcp_abort(pcb);
        return ERR_ABRT;
    }
    tcp_flow *flow = &net->flows[slot];
    flow->pcb = pcb;
    flow->state = FLOW_OPEN;
    tcp_arg(pcb, flow);
    tcp_recv(pcb, on_flow_receive);
    tcp_err(pcb, on_flow_error);
    tcp_nagle_disable(pcb);
    return ERR_OK;
}

static void start_flow(brighton_net *net, size_t slot) {
    const brighton_capture_entry *entry = brighton_capture_entry_at(&net->capture, slot);
    tcp_flow *flow = &net->flows[slot];
    memset(flow, 0, sizeof *flow);
    flow->fd = HOST_SOCKET_INVALID;
    flow->state = FLOW_CONNECTING;
    flow->deadline_ms = now_ms() + CONNECT_TIMEOUT_MS;
    brighton_mutex_lock(&net->lock);
    ++net->stats.tcp_active;
    brighton_mutex_unlock(&net->lock);
    if (!destination_allowed(net, entry->key.destination)) {
        refuse_flow(net, slot);
        return;
    }
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    memcpy(&address.sin_addr, entry->key.destination, 4);
    address.sin_port = htons(entry->key.destination_port);
    flow->fd = host_socket_open(SOCK_STREAM);
    if (flow->fd == HOST_SOCKET_INVALID || host_socket_nonblocking(flow->fd) != 0) {
        refuse_flow(net, slot);
        return;
    }
    (void)host_socket_set_int(flow->fd, IPPROTO_TCP, TCP_NODELAY, 1);
#if defined(SO_NOSIGPIPE)
    (void)host_socket_set_int(flow->fd, SOL_SOCKET, SO_NOSIGPIPE, 1);
#endif
    if (connect(flow->fd, (struct sockaddr *)&address, sizeof address) != 0 &&
        host_socket_error() != HOST_CONNECT_PENDING)
        refuse_flow(net, slot);
}

static void finish_connect(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    int problem = 0;
    if (host_socket_get_int(flow->fd, SOL_SOCKET, SO_ERROR, &problem) != 0) problem = host_socket_error();
    if (problem == EINPROGRESS || problem == EALREADY) return;
    if (problem) {
        refuse_flow(net, slot);
        return;
    }
    uint8_t syn[BRIGHTON_CAPTURE_SYN_MAX];
    size_t length = 0;
    if (brighton_capture_accept(&net->capture, slot, syn, sizeof syn, &length) != 0) {
        refuse_flow(net, slot);
        return;
    }
    flow->state = FLOW_ACCEPTING;
    brighton_mutex_lock(&net->lock);
    ++net->stats.tcp_opened;
    brighton_mutex_unlock(&net->lock);
    inject(net, syn, length);
}

/* port forwards: the host client is accepted first, then lwip opens the
   connection to the ios from the gateway address. the ios segments
   reach lwip unchanged, see forward_from_ios */

static uint16_t be16(const uint8_t *p) {
    return (uint16_t)(p[0] << 8 | p[1]);
}

static int forward_connection_exists(uint16_t ios_port, uint16_t local_port) {
    for (struct tcp_pcb *pcb = tcp_active_pcbs; pcb; pcb = pcb->next)
        if (pcb->local_port == local_port && pcb->remote_port == ios_port) return 1;
    for (struct tcp_pcb *pcb = tcp_tw_pcbs; pcb; pcb = pcb->next)
        if (pcb->local_port == local_port && pcb->remote_port == ios_port) return 1;
    return 0;
}

/* a syn aimed at the gateway never opens a connection, only segments of
   one lwip started are handed on */
static void forward_from_ios(brighton_net *net, uint8_t *packet, size_t length,
                               const brighton_ipv4_view *view) {
    uint8_t flags = view->transport[13];
    if (((flags & TCP_SYN) && !(flags & TCP_ACK)) ||
        !forward_connection_exists(be16(view->transport), be16(view->transport + 2))) {
        count_drop(net);
        return;
    }
    inject(net, packet, length);
}

static err_t on_forward_connected(void *arg, struct tcp_pcb *pcb, err_t err) {
    tcp_flow *flow = arg;
    if (!flow || err != ERR_OK) {
        tcp_abort(pcb);
        return ERR_ABRT;
    }
    flow->state = FLOW_OPEN;
    tcp_recv(pcb, on_flow_receive);
    tcp_nagle_disable(pcb);
    brighton_mutex_lock(&flow->owner->lock);
    ++flow->owner->stats.forward_opened;
    brighton_mutex_unlock(&flow->owner->lock);
    return ERR_OK;
}

static void refuse_forward(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    if (flow->pcb) {
        detach_pcb(flow->pcb);
        tcp_abort(flow->pcb);
    }
    forget_flow(net, slot);
    brighton_mutex_lock(&net->lock);
    ++net->stats.forward_refused;
    brighton_mutex_unlock(&net->lock);
}

static void start_forward(brighton_net *net, host_socket host_fd, uint16_t ios_port) {
    size_t slot = BRIGHTON_CAPTURE_MAX;
    while (slot < FLOW_COUNT && net->flows[slot].state != FLOW_FREE) ++slot;
    struct tcp_pcb *pcb = slot < FLOW_COUNT ? tcp_new_ip_type(IPADDR_TYPE_V4) : NULL;
    if (!pcb || host_socket_nonblocking(host_fd) != 0) {
        if (pcb) tcp_abort(pcb);
        host_socket_close(host_fd);
        brighton_mutex_lock(&net->lock);
        ++net->stats.forward_refused;
        brighton_mutex_unlock(&net->lock);
        return;
    }
    (void)host_socket_set_int(host_fd, IPPROTO_TCP, TCP_NODELAY, 1);
#if defined(SO_NOSIGPIPE)
    (void)host_socket_set_int(host_fd, SOL_SOCKET, SO_NOSIGPIPE, 1);
#endif
    tcp_flow *flow = &net->flows[slot];
    memset(flow, 0, sizeof *flow);
    flow->fd = host_fd;
    flow->pcb = pcb;
    flow->owner = net;
    flow->state = FLOW_FORWARDING;
    flow->deadline_ms = now_ms() + CONNECT_TIMEOUT_MS;
    brighton_mutex_lock(&net->lock);
    ++net->stats.tcp_active;
    brighton_mutex_unlock(&net->lock);
    tcp_arg(pcb, flow);
    tcp_err(pcb, on_flow_error);
    ip_addr_t ios;
    IP_ADDR4(&ios, ios_address[0], ios_address[1], ios_address[2], ios_address[3]);
    if (tcp_connect(pcb, &ios, ios_port, on_forward_connected) != ERR_OK) refuse_forward(net, slot);
}

static void accept_forwards(brighton_net *net, host_socket listener_fd, uint16_t ios_port) {
    for (int round = 0; round < FORWARD_ACCEPTS_PER_ROUND; ++round) {
        host_socket fd = accept(listener_fd, NULL, NULL);
        if (fd == HOST_SOCKET_INVALID) return;
        (void)host_socket_private(fd);
        start_forward(net, fd, ios_port);
    }
}

static void host_to_ios(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    uint8_t buffer[HOST_CHUNK];
    size_t room = tcp_sndbuf(flow->pcb);
    if (room > sizeof buffer) room = sizeof buffer;
    if (!room) return;
    /* peeked first: bytes lwip cannot queue must stay in the socket */
    ptrdiff_t peeked = host_socket_recv(flow->fd, buffer, room, MSG_PEEK);
    if (peeked < 0) {
        if (!host_socket_retry(host_socket_error())) abort_flow(net, slot);
        return;
    }
    if (peeked == 0) {
        flow->host_eof = 1;
        if (tcp_shutdown(flow->pcb, 0, 1) != ERR_OK) abort_flow(net, slot);
        return;
    }
    if (tcp_write(flow->pcb, buffer, (u16_t)peeked, TCP_WRITE_FLAG_COPY) != ERR_OK) {
        flow->retry_ms = now_ms() + WRITE_RETRY_MS;
        return;
    }
    if (host_socket_recv(flow->fd, buffer, (size_t)peeked, 0) != peeked) {
        abort_flow(net, slot);
        return;
    }
    tcp_output(flow->pcb);
}

static void ios_to_host(brighton_net *net, size_t slot) {
    tcp_flow *flow = &net->flows[slot];
    uint8_t buffer[HOST_CHUNK];
    while (flow->to_host) {
        u16_t length = pbuf_copy_partial(flow->to_host, buffer,
            flow->to_host->tot_len < sizeof buffer ? flow->to_host->tot_len : (u16_t)sizeof buffer, 0);
#if defined(MSG_NOSIGNAL)
        ptrdiff_t sent = host_socket_send(flow->fd, buffer, length, MSG_NOSIGNAL);
#else
        ptrdiff_t sent = host_socket_send(flow->fd, buffer, length, 0);
#endif
        if (sent < 0) {
            if (!host_socket_retry(host_socket_error())) abort_flow(net, slot);
            return;
        }
        flow->to_host = pbuf_free_header(flow->to_host, (u16_t)sent);
        tcp_recved(flow->pcb, (u16_t)sent);
    }
    if (flow->ios_eof && !flow->host_shut) {
        (void)shutdown(flow->fd, HOST_SHUT_WRITE);
        flow->host_shut = 1;
    }
}

static void service_flow(brighton_net *net, size_t slot, short revents) {
    tcp_flow *flow = &net->flows[slot];
    switch (flow->state) {
    case FLOW_CONNECTING:
        if (revents) finish_connect(net, slot);
        else if (now_ms() >= flow->deadline_ms) refuse_flow(net, slot);
        return;
    case FLOW_ACCEPTING:
        /* the ios abandoned the handshake and lwip dropped it */
        if (!stack_holds_slot(slot)) {
            close_host(flow);
            brighton_capture_close(&net->capture, slot);
            flow->state = FLOW_DRAINING;
        }
        return;
    case FLOW_OPEN:
        if (flow->failed) {
            close_host(flow);
            brighton_capture_close(&net->capture, slot);
            flow->state = FLOW_DRAINING;
            return;
        }
        if (flow->to_host || (flow->ios_eof && !flow->host_shut)) ios_to_host(net, slot);
        if (flow->state == FLOW_OPEN && (revents & (POLLIN | POLLHUP | POLLERR)) && !flow->host_eof)
            host_to_ios(net, slot);
        if (flow->state == FLOW_OPEN && flow->host_eof && flow->host_shut && !flow->to_host) {
            struct tcp_pcb *pcb = flow->pcb;
            detach_pcb(pcb);
            flow->pcb = NULL;
            if (tcp_close(pcb) != ERR_OK) tcp_abort(pcb);
            close_host(flow);
            brighton_capture_close(&net->capture, slot);
            flow->state = FLOW_DRAINING;
        }
        return;
    case FLOW_FORWARDING:
        /* a reset from the ios sets failed and lwip frees the pcb itself */
        if (flow->failed || now_ms() >= flow->deadline_ms) refuse_forward(net, slot);
        return;
    case FLOW_DRAINING:
        if (!stack_holds_slot(slot)) forget_flow(net, slot);
        return;
    default:
        return;
    }
}

static void tcp_from_ios(brighton_net *net, uint8_t *packet, size_t length) {
    size_t slot;
    switch (brighton_capture_inbound(&net->capture, packet, length, &slot, NULL)) {
    case BRIGHTON_CAPTURE_PASS:
        inject(net, packet, length);
        return;
    case BRIGHTON_CAPTURE_NEW:
        start_flow(net, slot);
        return;
    case BRIGHTON_CAPTURE_HELD:
        return;
    default:
        count_drop(net);
        return;
    }
}

/* udp keeps one host socket per ios port, so a reply reaches the ios
   from any destination it sent to */

static void close_udp(brighton_net *net, udp_flow *flow) {
    if (flow->fd == HOST_SOCKET_INVALID) return;
    host_socket_close(flow->fd);
    memset(flow, 0, sizeof *flow);
    flow->fd = HOST_SOCKET_INVALID;
    brighton_mutex_lock(&net->lock);
    --net->stats.udp_active;
    brighton_mutex_unlock(&net->lock);
}

static udp_flow *udp_flow_for(brighton_net *net, uint16_t ios_port) {
    udp_flow *oldest = NULL, *empty = NULL;
    for (size_t i = 0; i < UDP_FLOWS; ++i) {
        udp_flow *flow = &net->udp[i];
        if (flow->fd == HOST_SOCKET_INVALID) {
            if (!empty) empty = flow;
            continue;
        }
        if (flow->ios_port == ios_port) return flow;
        if (!oldest || flow->last_ms < oldest->last_ms) oldest = flow;
    }
    if (!empty) {
        close_udp(net, oldest);
        empty = oldest;
    }
    host_socket fd = host_socket_open(SOCK_DGRAM);
    if (fd == HOST_SOCKET_INVALID) return NULL;
    if (host_socket_nonblocking(fd) != 0) {
        host_socket_close(fd);
        return NULL;
    }
    empty->fd = fd;
    empty->ios_port = ios_port;
    empty->peer_count = 0;
    brighton_mutex_lock(&net->lock);
    ++net->stats.udp_active;
    brighton_mutex_unlock(&net->lock);
    return empty;
}

static void udp_from_ios(brighton_net *net, const brighton_flow_key *key, const uint8_t *payload,
                           size_t length) {
    if (!destination_allowed(net, key->destination)) {
        count_drop(net);
        return;
    }
    udp_flow *flow = udp_flow_for(net, key->source_port);
    if (!flow) {
        count_drop(net);
        return;
    }
    struct sockaddr_in peer;
    memset(&peer, 0, sizeof peer);
    peer.sin_family = AF_INET;
    memcpy(&peer.sin_addr, key->destination, 4);
    peer.sin_port = htons(key->destination_port);
    size_t known = 0;
    while (known < flow->peer_count && (flow->peers[known].sin_addr.s_addr != peer.sin_addr.s_addr ||
                                        flow->peers[known].sin_port != peer.sin_port))
        ++known;
    if (known == flow->peer_count) {
        if (flow->peer_count == UDP_PEERS) {
            memmove(flow->peers, flow->peers + 1, sizeof flow->peers[0] * (UDP_PEERS - 1));
            --flow->peer_count;
        }
        flow->peers[flow->peer_count++] = peer;
    }
    flow->last_ms = now_ms();
    if (host_socket_sendto(flow->fd, payload, length, (struct sockaddr *)&peer, sizeof peer) < 0 &&
        !host_socket_retry(host_socket_error()))
        count_drop(net);
}

static void udp_to_ios(brighton_net *net, udp_flow *flow) {
    uint8_t payload[UDP_PAYLOAD_MAX + 1];
    uint8_t packet[BRIGHTON_NET_MTU];
    for (;;) {
        struct sockaddr_in peer;
        host_socklen size = sizeof peer;
        ptrdiff_t length = host_socket_recvfrom(flow->fd, payload, sizeof payload, (struct sockaddr *)&peer, &size);
        if (length < 0) return;
        size_t known = 0;
        while (known < flow->peer_count && (flow->peers[known].sin_addr.s_addr != peer.sin_addr.s_addr ||
                                            flow->peers[known].sin_port != peer.sin_port))
            ++known;
        /* the link does not fragment, and unknown peers are filtered */
        if (peer.sin_family != AF_INET || known == flow->peer_count || (size_t)length > UDP_PAYLOAD_MAX)
            continue;
        brighton_flow_key key;
        memcpy(key.source, ios_address, 4);
        key.source_port = flow->ios_port;
        memcpy(key.destination, &peer.sin_addr, 4);
        key.destination_port = ntohs(peer.sin_port);
        size_t built = 0;
        if (brighton_udp_build(&key, payload, (size_t)length, packet, sizeof packet, &built) == 0) {
            flow->last_ms = now_ms();
            if (send_to_ios(net, packet, built) != 0) {
                brighton_mutex_lock(&net->lock);
                ++net->stats.dropped_to_ios;
                brighton_mutex_unlock(&net->lock);
            }
        }
    }
}

/* dns */

static void release_resolver(resolver *r) {
    brighton_mutex_lock(&r->lock);
    int last = --r->references == 0;
    brighton_mutex_unlock(&r->lock);
    if (!last) return;
    brighton_mutex_destroy(&r->lock);
    free(r);
}

static void resolve(dns_job *job) {
    job->count = 0;
    if (job->query.class_ != BRIGHTON_DNS_CLASS_IN) {
        job->rcode = BRIGHTON_DNS_NOTIMP;
        return;
    }
    if (job->query.type == BRIGHTON_DNS_TYPE_AAAA) {
        job->rcode = BRIGHTON_DNS_NOERROR;
        return;
    }
    if (job->query.type != BRIGHTON_DNS_TYPE_A) {
        job->rcode = BRIGHTON_DNS_NOTIMP;
        return;
    }
    if (!job->query.name[0]) {
        job->rcode = BRIGHTON_DNS_SERVFAIL;
        return;
    }
    struct addrinfo hints, *found = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    int status = getaddrinfo(job->query.name, NULL, &hints, &found);
    if (status == 0) {
        job->rcode = BRIGHTON_DNS_NOERROR;
        for (struct addrinfo *item = found; item && job->count < BRIGHTON_DNS_ANSWERS_MAX; item = item->ai_next) {
            if (item->ai_family != AF_INET) continue;
            memcpy(job->addresses[job->count++], &((struct sockaddr_in *)item->ai_addr)->sin_addr, 4);
        }
        freeaddrinfo(found);
        return;
    }
#if defined(EAI_NODATA) && EAI_NODATA != EAI_NONAME
    if (status == EAI_NODATA) {
        job->rcode = BRIGHTON_DNS_NOERROR;
        return;
    }
#endif
    job->rcode = status == EAI_NONAME ? BRIGHTON_DNS_NXDOMAIN : BRIGHTON_DNS_SERVFAIL;
}

static void *resolver_worker(void *argument) {
    resolver *r = argument;
    brighton_mutex_lock(&r->lock);
    while (r->queued && !r->cancelled) {
        dns_job job = r->queue[0];
        memmove(r->queue, r->queue + 1, sizeof r->queue[0] * (r->queued - 1));
        --r->queued;
        brighton_mutex_unlock(&r->lock);
        resolve(&job);
        brighton_mutex_lock(&r->lock);
        /* the wake pipe is closed only after cancelled is set under this lock */
        if (!r->cancelled && r->done < DNS_JOBS) {
            r->results[r->done++] = job;
            signal_fd(r->wake_fd);
        }
    }
    --r->workers;
    brighton_mutex_unlock(&r->lock);
    release_resolver(r);
    return NULL;
}

static void answer_dns(brighton_net *net, const brighton_dns_query *query, uint16_t ios_port,
                       int rcode, const uint8_t (*addresses)[4], size_t count) {
    uint8_t message[BRIGHTON_DNS_MESSAGE_MAX], packet[BRIGHTON_NET_MTU];
    size_t length = brighton_dns_answer(query, rcode, addresses, count, DNS_TTL, message, sizeof message);
    brighton_flow_key key;
    memcpy(key.source, ios_address, 4);
    key.source_port = ios_port;
    memcpy(key.destination, dns_address, 4);
    key.destination_port = 53;
    size_t built = 0;
    if (length && brighton_udp_build(&key, message, length, packet, sizeof packet, &built) == 0)
        (void)send_to_ios(net, packet, built);
}

static void dns_from_ios(brighton_net *net, const brighton_flow_key *key, const uint8_t *payload,
                           size_t length) {
    dns_job job;
    memset(&job, 0, sizeof job);
    if (brighton_dns_parse(payload, length, &job.query) != 0) {
        count_drop(net);
        return;
    }
    brighton_mutex_lock(&net->lock);
    ++net->stats.dns_queries;
    brighton_mutex_unlock(&net->lock);
    job.ios_port = key->source_port;
    resolver *r = net->resolver;
    brighton_mutex_lock(&r->lock);
    int queued = r->queued < DNS_JOBS;
    if (queued) r->queue[r->queued++] = job;
    int spawn = queued && r->workers < DNS_WORKERS && (size_t)r->workers < r->queued;
    if (spawn) {
        ++r->workers;
        ++r->references;
    }
    brighton_mutex_unlock(&r->lock);
    if (!queued) {
        answer_dns(net, &job.query, job.ios_port, BRIGHTON_DNS_SERVFAIL, NULL, 0);
        return;
    }
    if (!spawn) return;
    int started = brighton_host_thread_start(NULL, resolver_worker, r) == 0;
    if (started) return;
    brighton_mutex_lock(&r->lock);
    --r->workers;
    --r->references;
    /* with no worker left the queue would never drain */
    size_t stranded = r->workers ? 0 : r->queued;
    dns_job jobs[DNS_JOBS];
    memcpy(jobs, r->queue, sizeof jobs[0] * stranded);
    if (stranded) r->queued = 0;
    brighton_mutex_unlock(&r->lock);
    for (size_t i = 0; i < stranded; ++i)
        answer_dns(net, &jobs[i].query, jobs[i].ios_port, BRIGHTON_DNS_SERVFAIL, NULL, 0);
}

static void deliver_dns(brighton_net *net) {
    dns_job results[DNS_JOBS];
    resolver *r = net->resolver;
    brighton_mutex_lock(&r->lock);
    size_t count = r->done;
    memcpy(results, r->results, sizeof results[0] * count);
    r->done = 0;
    brighton_mutex_unlock(&r->lock);
    for (size_t i = 0; i < count; ++i)
        answer_dns(net, &results[i].query, results[i].ios_port, results[i].rcode,
                   (const uint8_t (*)[4])results[i].addresses, results[i].count);
}

static void time_from_ios(brighton_net *net, const brighton_flow_key *key,
    const uint8_t *payload, size_t length) {
    struct timespec now;
    uint8_t response[BRIGHTON_TIME_RESPONSE_SIZE], packet[BRIGHTON_NET_MTU];
#ifdef _WIN32
    FILETIME utc;
    GetSystemTimePreciseAsFileTime(&utc);
    uint64_t ticks = ((uint64_t)utc.dwHighDateTime << 32) | utc.dwLowDateTime;
    if (ticks < UINT64_C(116444736000000000)) {
        count_drop(net);
        return;
    }
    ticks -= UINT64_C(116444736000000000);
    now.tv_sec = ticks / 10000000u;
    now.tv_nsec = ticks % 10000000u * 100u;
#else
    if (clock_gettime(CLOCK_REALTIME, &now) != 0 || now.tv_sec < 0) {
        fprintf(stderr, "brighton host clock unavailable: %s\n", strerror(errno));
        count_drop(net);
        return;
    }
#endif
    if (brighton_time_answer(payload, length, (uint64_t)now.tv_sec,
        (uint32_t)(now.tv_nsec / 1000), response, sizeof response) != 0) {
        count_drop(net);
        return;
    }
    size_t built = 0;
    if (brighton_udp_build(key, response, sizeof response, packet, sizeof packet, &built) == 0)
        (void)send_to_ios(net, packet, built);
}

/* the ios link */

static void ios_packet(brighton_net *net, uint8_t *packet, size_t length) {
    brighton_mutex_lock(&net->lock);
    ++net->stats.packets_from_ios;
    brighton_mutex_unlock(&net->lock);
    brighton_ipv4_view view;
    if (brighton_ipv4_view_packet(packet, length, &view) != BRIGHTON_DROP_NONE ||
        memcmp(view.source, ios_address, 4) != 0) {
        count_drop(net);
        return;
    }
    if (view.protocol == BRIGHTON_IP_TCP) {
        if (memcmp(view.destination, gateway_address, 4) == 0) forward_from_ios(net, packet, length, &view);
        else tcp_from_ios(net, packet, length);
        return;
    }
    if (view.protocol == BRIGHTON_IP_UDP) {
        brighton_flow_key key;
        const uint8_t *payload;
        size_t payload_length;
        if (brighton_udp_view(packet, length, &key, &payload, &payload_length) != 1) {
            count_drop(net);
        } else if (memcmp(key.destination, gateway_address, 4) == 0 && key.destination_port == BRIGHTON_TIME_PORT) {
            time_from_ios(net, &key, payload, payload_length);
        } else if (memcmp(key.destination, dns_address, 4) == 0) {
            if (key.destination_port == 53) dns_from_ios(net, &key, payload, payload_length);
            else count_drop(net);
        } else {
            udp_from_ios(net, &key, payload, payload_length);
        }
        return;
    }
    if (view.protocol == BRIGHTON_IP_ICMP && memcmp(view.destination, gateway_address, 4) == 0) {
        inject(net, packet, length);
        return;
    }
    count_drop(net);
}

static void drain_ios(brighton_net *net) {
    uint8_t bytes[8192];
    for (;;) {
        brighton_mutex_lock(&net->lock);
        size_t length = ring_pop(&net->to_host, bytes, sizeof bytes);
        if (!length) net->to_host_signaled = 0;
        brighton_mutex_unlock(&net->lock);
        if (!length) return;
        for (size_t i = 0; i < length; ++i) {
            brighton_slip_result result = brighton_slip_decode(&net->decoder, bytes[i]);
            if (result == BRIGHTON_SLIP_FRAME) ios_packet(net, net->decoder.frame, net->decoder.length);
            else if (result != BRIGHTON_SLIP_MORE) count_drop(net);
        }
    }
}

static int ios_has_room(brighton_net *net) {
    brighton_mutex_lock(&net->lock);
    int room = ring_space(&net->to_ios) >= TO_IOS_RESERVE;
    brighton_mutex_unlock(&net->lock);
    return room;
}

static void retry_blocked_output(brighton_net *net) {
    brighton_mutex_lock(&net->lock);
    int retry = net->to_ios_blocked && ring_space(&net->to_ios) >= FRAME_ENCODED_MAX;
    if (retry) net->to_ios_blocked = 0;
    brighton_mutex_unlock(&net->lock);
    if (!retry) return;
    for (size_t slot = 0; slot < FLOW_COUNT; ++slot)
        if (net->flows[slot].state == FLOW_OPEN && net->flows[slot].pcb) tcp_output(net->flows[slot].pcb);
}

static void *network_thread(void *argument) {
    brighton_net *net = argument;
    host_pollfd fds[1 + FLOW_COUNT + UDP_FLOWS + BRIGHTON_NET_FORWARDS_MAX];
    int tcp_index[FLOW_COUNT], udp_index[UDP_FLOWS], forward_index[BRIGHTON_NET_FORWARDS_MAX];
    for (;;) {
        int room = ios_has_room(net);
        host_poll_count count = 0;
        fds[count++] = (host_pollfd){ net->wake_fds[0], POLLIN, 0 };
        uint64_t now = now_ms();
        uint32_t timeout = sys_timeouts_sleeptime();
        if (timeout > 1000u) timeout = 1000u;
        for (size_t slot = 0; slot < FLOW_COUNT; ++slot) {
            tcp_flow *flow = &net->flows[slot];
            tcp_index[slot] = -1;
            short events = 0;
            if (flow->state == FLOW_CONNECTING) {
                events = POLLOUT;
                uint64_t left = flow->deadline_ms > now ? flow->deadline_ms - now : 0;
                if (left < timeout) timeout = (uint32_t)left;
            } else if (flow->state == FLOW_OPEN && flow->fd != HOST_SOCKET_INVALID) {
                if (flow->to_host) events |= POLLOUT;
                if (now < flow->retry_ms) {
                    if (flow->retry_ms - now < timeout) timeout = (uint32_t)(flow->retry_ms - now);
                } else if (room && !flow->host_eof && flow->pcb && tcp_sndbuf(flow->pcb) >= TCP_MSS) {
                    events |= POLLIN;
                }
            } else if (flow->state == FLOW_FORWARDING) {
                uint64_t left = flow->deadline_ms > now ? flow->deadline_ms - now : 0;
                if (left < timeout) timeout = (uint32_t)left;
            } else if (flow->state == FLOW_ACCEPTING || flow->state == FLOW_DRAINING) {
                /* lwip lets go of these without a callback */
                if (timeout > 250u) timeout = 250u;
            }
            if (!events) continue;
            tcp_index[slot] = (int)count;
            fds[count++] = (host_pollfd){ flow->fd, events, 0 };
        }
        for (size_t i = 0; i < UDP_FLOWS; ++i) {
            udp_index[i] = -1;
            if (net->udp[i].fd == HOST_SOCKET_INVALID || !room) continue;
            udp_index[i] = (int)count;
            fds[count++] = (host_pollfd){ net->udp[i].fd, POLLIN, 0 };
        }
        brighton_mutex_lock(&net->lock);
        size_t forwards = net->forward_count;
        brighton_mutex_unlock(&net->lock);
        for (size_t i = 0; i < BRIGHTON_NET_FORWARDS_MAX; ++i) {
            forward_index[i] = -1;
            if (i >= forwards) continue;
            forward_index[i] = (int)count;
            fds[count++] = (host_pollfd){ net->forwards[i].fd, POLLIN, 0 };
        }
        if (host_poll(fds, count, (int)timeout) < 0 && host_socket_error() != HOST_INTERRUPTED) break;

        if (fds[0].revents) drain_wake_channel(net->wake_fds[0]);
        brighton_mutex_lock(&net->lock);
        int stopping = net->stopping;
        brighton_mutex_unlock(&net->lock);
        if (stopping) break;

        drain_ios(net);
        deliver_dns(net);
        for (size_t i = 0; i < forwards; ++i)
            if (forward_index[i] >= 0 && fds[forward_index[i]].revents & POLLIN)
                accept_forwards(net, net->forwards[i].fd, net->forwards[i].ios_port);
        for (size_t slot = 0; slot < FLOW_COUNT; ++slot) {
            if (net->flows[slot].state == FLOW_FREE) continue;
            service_flow(net, slot, tcp_index[slot] >= 0 ? fds[tcp_index[slot]].revents : 0);
        }
        now = now_ms();
        for (size_t i = 0; i < UDP_FLOWS; ++i) {
            udp_flow *flow = &net->udp[i];
            if (udp_index[i] >= 0 && fds[udp_index[i]].revents) udp_to_ios(net, flow);
            if (flow->fd != HOST_SOCKET_INVALID && now - flow->last_ms >= UDP_IDLE_MS) close_udp(net, flow);
        }
        sys_check_timeouts();
        retry_blocked_output(net);
    }

    for (size_t slot = 0; slot < FLOW_COUNT; ++slot) {
        tcp_flow *flow = &net->flows[slot];
        if (flow->pcb) {
            detach_pcb(flow->pcb);
            tcp_abort(flow->pcb);
        }
        close_host(flow);
    }
    for (size_t i = 0; i < net->forward_count; ++i) host_socket_close(net->forwards[i].fd);
    net->forward_count = 0;
    /* connections still in the handshake or time-wait belong to this link */
    while (tcp_active_pcbs) tcp_abort(tcp_active_pcbs);
    while (tcp_tw_pcbs) tcp_abort(tcp_tw_pcbs);
    for (size_t i = 0; i < UDP_FLOWS; ++i)
        if (net->udp[i].fd != HOST_SOCKET_INVALID) host_socket_close(net->udp[i].fd);
    tcp_arg(net->listener, NULL);
    tcp_accept(net->listener, NULL);
    tcp_close(net->listener);
    netif_remove(&net->netif);
    return NULL;
}

static void free_net(brighton_net *net) {
    resolver *r = net->resolver;
    if (r) {
        brighton_mutex_lock(&r->lock);
        r->cancelled = 1;
        brighton_mutex_unlock(&r->lock);
        release_resolver(r);
    }
    if (net->wake_fds[0] != HOST_SOCKET_INVALID) host_socket_close(net->wake_fds[0]);
    if (net->wake_fds[1] != HOST_SOCKET_INVALID) host_socket_close(net->wake_fds[1]);
    brighton_mutex_destroy(&net->lock);
    free(net->to_host.data);
    free(net->to_ios.data);
    free(net);
    brighton_mutex_lock(&instance_lock);
    instance_exists = 0;
    brighton_mutex_unlock(&instance_lock);
}

int brighton_net_create(brighton_net **out, uint32_t flags, brighton_net_wake wake,
                        void *context, char *error, size_t error_capacity) {
    if (error && error_capacity) error[0] = '\0';
    if (!out) return BRIGHTON_NET_ARGUMENT;
    *out = NULL;
#ifdef _WIN32
    static brighton_host_once socket_once = BRIGHTON_ONCE_INITIALIZER;
    brighton_host_call_once(&socket_once, initialize_sockets);
    if (socket_start_error) {
        if (error && error_capacity)
            snprintf(error, error_capacity, "cannot start Winsock: Windows error %d", socket_start_error);
        return BRIGHTON_NET_SYSTEM;
    }
#endif
    brighton_mutex_lock(&instance_lock);
    int busy = instance_exists;
    instance_exists = 1;
    brighton_mutex_unlock(&instance_lock);
    if (busy) {
        set_error(error, error_capacity, "another ios network link is still open");
        return BRIGHTON_NET_BUSY;
    }
    brighton_net *net = calloc(1, sizeof *net);
    resolver *r = calloc(1, sizeof *r);
    if (net) {
        net->wake_fds[0] = net->wake_fds[1] = HOST_SOCKET_INVALID;
        net->resolver = r;
    }
    if (!net || !r || brighton_mutex_init(&r->lock) != 0) {
        free(r);
        if (net) net->resolver = NULL;
        if (net) free(net);
        brighton_mutex_lock(&instance_lock);
        instance_exists = 0;
        brighton_mutex_unlock(&instance_lock);
        set_error(error, error_capacity, "not enough memory for the ios network");
        return BRIGHTON_NET_SYSTEM;
    }
    r->references = 1;
    brighton_mutex_init(&net->lock);
    net->flags = flags;
    net->wake = wake;
    net->context = context;
    net->to_host.data = malloc(TO_HOST_CAPACITY);
    net->to_host.capacity = TO_HOST_CAPACITY;
    net->to_ios.data = malloc(TO_IOS_CAPACITY);
    net->to_ios.capacity = TO_IOS_CAPACITY;
    if (!net->to_host.data || !net->to_ios.data) {
        free_net(net);
        set_error(error, error_capacity, "not enough memory for the ios link buffers");
        return BRIGHTON_NET_SYSTEM;
    }
    if (create_wake_channel(net->wake_fds) != 0) {
        free_net(net);
        set_error(error, error_capacity, "cannot create the ios network wake channel");
        return BRIGHTON_NET_SYSTEM;
    }
    r->wake_fd = net->wake_fds[1];
    for (size_t i = 0; i < UDP_FLOWS; ++i) net->udp[i].fd = HOST_SOCKET_INVALID;
    for (size_t i = 0; i < FLOW_COUNT; ++i) net->flows[i].fd = HOST_SOCKET_INVALID;
    brighton_slip_decoder_reset(&net->decoder);
    (void)brighton_capture_init(&net->capture, gateway_address, synthetic_address, LISTEN_PORT);

    /* lwip has no teardown; the interface is what comes and goes */
    static brighton_host_once lwip_once = BRIGHTON_ONCE_INITIALIZER;
    brighton_host_call_once(&lwip_once, lwip_init);
    ip4_addr_t address, netmask, gateway;
    IP4_ADDR(&address, gateway_address[0], gateway_address[1], gateway_address[2], gateway_address[3]);
    IP4_ADDR(&netmask, 255, 255, 255, 0);
    ip4_addr_set_zero(&gateway);
    if (!netif_add(&net->netif, &address, &netmask, &gateway, net, link_setup, ip4_input)) {
        free_net(net);
        set_error(error, error_capacity, "cannot attach the ios link to the ip stack");
        return BRIGHTON_NET_SYSTEM;
    }
    netif_set_default(&net->netif);
    netif_set_link_up(&net->netif);
    netif_set_up(&net->netif);
    struct tcp_pcb *pcb = tcp_new_ip_type(IPADDR_TYPE_V4);
    if (pcb && tcp_bind(pcb, IP4_ADDR_ANY, LISTEN_PORT) == ERR_OK) net->listener = tcp_listen(pcb);
    if (!net->listener) {
        if (pcb) tcp_abort(pcb);
        netif_remove(&net->netif);
        free_net(net);
        set_error(error, error_capacity, "cannot start the ios tcp listener");
        return BRIGHTON_NET_SYSTEM;
    }
    tcp_arg(net->listener, net);
    tcp_accept(net->listener, on_accept);
    if (brighton_host_thread_start(&net->thread, network_thread, net) != 0) {
        tcp_arg(net->listener, NULL);
        tcp_accept(net->listener, NULL);
        tcp_close(net->listener);
        netif_remove(&net->netif);
        free_net(net);
        set_error(error, error_capacity, "cannot start the ios network thread");
        return BRIGHTON_NET_SYSTEM;
    }
    *out = net;
    return BRIGHTON_NET_OK;
}

void brighton_net_destroy(brighton_net *net) {
    if (!net) return;
    brighton_mutex_lock(&net->lock);
    net->stopping = 1;
    brighton_mutex_unlock(&net->lock);
    signal_fd(net->wake_fds[1]);
    brighton_host_thread_join(net->thread);
    free_net(net);
}

int brighton_net_forward_open(brighton_net *net, uint32_t flags, uint16_t host_port,
                              uint16_t ios_port, uint16_t *bound_port,
                              char *error, size_t error_capacity) {
    if (error && error_capacity) error[0] = '\0';
    if (bound_port) *bound_port = 0;
    if (!net || !ios_port || (flags & ~BRIGHTON_NET_FORWARD_ANY)) return BRIGHTON_NET_ARGUMENT;
    host_socket fd = host_socket_open(SOCK_STREAM);
    if (fd == HOST_SOCKET_INVALID) {
        set_forward_error(error, error_capacity, "create", host_port, host_socket_error());
        return BRIGHTON_NET_SYSTEM;
    }
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl((flags & BRIGHTON_NET_FORWARD_ANY) ? INADDR_ANY : INADDR_LOOPBACK);
    address.sin_port = htons(host_port);
    host_socklen size = sizeof address;
    const char *step = NULL;
#ifdef _WIN32
    if (host_socket_set_int(fd, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, 1) != 0) step = "reserve";
#else
    if (host_socket_set_int(fd, SOL_SOCKET, SO_REUSEADDR, 1) != 0) step = "reuse";
#endif
    else if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0) step = "bind";
    else if (listen(fd, FORWARD_BACKLOG) != 0) step = "listen";
    else if (host_socket_nonblocking(fd) != 0 || host_socket_private(fd) != 0) step = "configure";
    else if (getsockname(fd, (struct sockaddr *)&address, &size) != 0) step = "name";
    if (step) {
        int problem = host_socket_error();
        host_socket_close(fd);
        set_forward_error(error, error_capacity, step, host_port, problem);
        return BRIGHTON_NET_SYSTEM;
    }
    brighton_mutex_lock(&net->lock);
    int full = net->forward_count == BRIGHTON_NET_FORWARDS_MAX;
    if (!full) {
        net->forwards[net->forward_count].fd = fd;
        net->forwards[net->forward_count].ios_port = ios_port;
        ++net->forward_count;
    }
    brighton_mutex_unlock(&net->lock);
    if (full) {
        host_socket_close(fd);
        set_error(error, error_capacity, "too many forwarded ports");
        return BRIGHTON_NET_BUSY;
    }
    if (bound_port) *bound_port = ntohs(address.sin_port);
    signal_fd(net->wake_fds[1]);
    return BRIGHTON_NET_OK;
}

/* the uart hands over a byte or a few at a time. the network thread is
   woken once a frame can be complete, or before the buffer fills */
size_t brighton_net_write(brighton_net *net, const uint8_t *bytes, size_t length) {
    if (!net || !bytes || !length) return 0;
    brighton_mutex_lock(&net->lock);
    size_t taken = ring_space(&net->to_host);
    if (taken > length) taken = length;
    ring_push(&net->to_host, bytes, taken);
    int wake = !net->to_host_signaled && taken &&
        (memchr(bytes, BRIGHTON_SLIP_END, taken) || net->to_host.length >= net->to_host.capacity / 2);
    if (wake) net->to_host_signaled = 1;
    brighton_mutex_unlock(&net->lock);
    if (wake) signal_fd(net->wake_fds[1]);
    return taken;
}

size_t brighton_net_read(brighton_net *net, uint8_t *bytes, size_t capacity) {
    if (!net || !bytes || !capacity) return 0;
    brighton_mutex_lock(&net->lock);
    size_t before = ring_space(&net->to_ios);
    size_t length = ring_pop(&net->to_ios, bytes, capacity);
    size_t after = ring_space(&net->to_ios);
    int notify = (before < TO_IOS_RESERVE && after >= TO_IOS_RESERVE) ||
        (net->to_ios_blocked && before < FRAME_ENCODED_MAX && after >= FRAME_ENCODED_MAX);
    brighton_mutex_unlock(&net->lock);
    if (notify) signal_fd(net->wake_fds[1]);
    return length;
}

void brighton_net_get_stats(brighton_net *net, brighton_net_stats *stats) {
    if (!stats) return;
    memset(stats, 0, sizeof *stats);
    if (!net) return;
    brighton_mutex_lock(&net->lock);
    *stats = net->stats;
    brighton_mutex_unlock(&net->lock);
}
