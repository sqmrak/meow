#ifndef BRIGHTON_HOST_SOCKET_H
#define BRIGHTON_HOST_SOCKET_H

#include <errno.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN 1
#endif
#include <winsock2.h>
#include <ws2tcpip.h>

typedef SOCKET host_socket;
typedef WSAPOLLFD host_pollfd;
typedef ULONG host_poll_count;
typedef int host_socklen;
#define HOST_SOCKET_INVALID INVALID_SOCKET
#define HOST_CONNECT_PENDING WSAEWOULDBLOCK
#define HOST_WOULD_BLOCK WSAEWOULDBLOCK
#define HOST_INTERRUPTED WSAEINTR
#define HOST_SHUT_WRITE SD_SEND

static inline int host_socket_error(void) { return WSAGetLastError(); }
static inline void host_socket_close(host_socket fd) { closesocket(fd); }
static inline int host_poll(host_pollfd *fds, host_poll_count count, int timeout) { return WSAPoll(fds, count, timeout); }
static inline host_socket host_socket_open(int type) {
    return WSASocketW(AF_INET, type, 0, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
}
static inline int host_socket_private(host_socket fd) {
    if (SetHandleInformation((HANDLE)fd, HANDLE_FLAG_INHERIT, 0)) return 0;
    WSASetLastError((int)GetLastError());
    return -1;
}
static inline int host_socket_nonblocking(host_socket fd) {
    u_long enabled = 1;
    return ioctlsocket(fd, FIONBIO, &enabled);
}
static inline int host_socket_set_int(host_socket fd, int level, int name, int value) {
    return setsockopt(fd, level, name, (const char *)&value, sizeof(value));
}
static inline int host_socket_get_int(host_socket fd, int level, int name, int *value) {
    int size = sizeof(*value);
    return getsockopt(fd, level, name, (char *)value, &size);
}
static inline ptrdiff_t host_socket_recv(host_socket fd, void *bytes, size_t length, int flags) {
    return recv(fd, (char *)bytes, (int)length, flags);
}
static inline ptrdiff_t host_socket_send(host_socket fd, const void *bytes, size_t length, int flags) {
    return send(fd, (const char *)bytes, (int)length, flags);
}
static inline ptrdiff_t host_socket_recvfrom(host_socket fd, void *bytes, size_t length,
                                            struct sockaddr *peer, host_socklen *size) {
    return recvfrom(fd, (char *)bytes, (int)length, 0, peer, size);
}
static inline ptrdiff_t host_socket_sendto(host_socket fd, const void *bytes, size_t length,
                                          const struct sockaddr *peer, host_socklen size) {
    return sendto(fd, (const char *)bytes, (int)length, 0, peer, size);
}

#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

typedef int host_socket;
typedef struct pollfd host_pollfd;
typedef nfds_t host_poll_count;
typedef socklen_t host_socklen;
#define HOST_SOCKET_INVALID (-1)
#define HOST_CONNECT_PENDING EINPROGRESS
#define HOST_WOULD_BLOCK EWOULDBLOCK
#define HOST_INTERRUPTED EINTR
#define HOST_SHUT_WRITE SHUT_WR

static inline int host_socket_error(void) { return errno; }
static inline void host_socket_close(host_socket fd) { close(fd); }
static inline int host_poll(host_pollfd *fds, host_poll_count count, int timeout) { return poll(fds, count, timeout); }
static inline host_socket host_socket_open(int type) { return socket(AF_INET, type, 0); }
static inline int host_socket_private(host_socket fd) { return fcntl(fd, F_SETFD, FD_CLOEXEC); }
static inline int host_socket_nonblocking(host_socket fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags < 0 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}
static inline int host_socket_set_int(host_socket fd, int level, int name, int value) {
    return setsockopt(fd, level, name, &value, sizeof(value));
}
static inline int host_socket_get_int(host_socket fd, int level, int name, int *value) {
    socklen_t size = sizeof(*value);
    return getsockopt(fd, level, name, value, &size);
}
static inline ptrdiff_t host_socket_recv(host_socket fd, void *bytes, size_t length, int flags) {
    return recv(fd, bytes, length, flags);
}
static inline ptrdiff_t host_socket_send(host_socket fd, const void *bytes, size_t length, int flags) {
    return send(fd, bytes, length, flags);
}
static inline ptrdiff_t host_socket_recvfrom(host_socket fd, void *bytes, size_t length,
                                            struct sockaddr *peer, host_socklen *size) {
    return recvfrom(fd, bytes, length, 0, peer, size);
}
static inline ptrdiff_t host_socket_sendto(host_socket fd, const void *bytes, size_t length,
                                          const struct sockaddr *peer, host_socklen size) {
    return sendto(fd, bytes, length, 0, peer, size);
}
#endif

static inline int host_socket_retry(int error) {
    return error == HOST_WOULD_BLOCK || error == HOST_INTERRUPTED
#ifndef _WIN32
        || error == EAGAIN
#endif
        ;
}

#endif
