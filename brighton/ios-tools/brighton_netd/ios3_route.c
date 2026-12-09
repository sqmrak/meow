#include "ios3_route.h"
#include "ios3_route_message.h"
#include <arpa/inet.h>
#include <errno.h>
#include <net/if.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static uint32_t word(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 | (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
}

static int route_request(int fd, uint16_t index, const uint8_t gateway[4], int default_route) {
    uint8_t request[BRIGHTON_IOS3_ROUTE_MAX], reply[2048];
    size_t length = 0;
    if (brighton_ios3_route_message(index, gateway, default_route, getpid(), request, sizeof request, &length) != 0) {
        errno = EINVAL;
        return -1;
    }
    for (int attempt = 0; attempt < 2; attempt++) {
        ssize_t sent;
        do { sent = write(fd, request, length); } while (sent < 0 && errno == EINTR);
        if (sent != (ssize_t)length) { if (sent >= 0) errno = EIO; return -1; }
        for (int count = 0; count < 32; count++) {
            ssize_t got;
            do { got = read(fd, reply, sizeof reply); } while (got < 0 && errno == EINTR);
            if (got < 0) return -1;
            if (got < BRIGHTON_IOS3_ROUTE_HEADER || reply[2] != 5 ||
                ((size_t)reply[0] | (size_t)reply[1] << 8) > (size_t)got) { errno = EPROTO; return -1; }
            if (word(reply + 16) != word(request + 16) || word(reply + 20) != word(request + 20)) continue;
            uint32_t problem = word(reply + 24);
            if (problem == EEXIST && attempt == 0) {
                request[3] = 4;
                break;
            }
            if (problem) { errno = (int)problem; return -1; }
            if (attempt != 0 && ((uint16_t)reply[4] | (uint16_t)reply[5] << 8) != index) { errno = EEXIST; return -1; }
            return 0;
        }
    }
    errno = ETIMEDOUT;
    return -1;
}

int brighton_ios3_routes(const char *interface_name, const char *gateway) {
    unsigned int index = if_nametoindex(interface_name);
    if (!index || index > UINT16_MAX) { errno = ENODEV; return -1; }
    struct in_addr address;
    if (inet_pton(AF_INET, gateway, &address) != 1) { errno = EINVAL; return -1; }
    int fd = socket(PF_ROUTE, SOCK_RAW, 0);
    if (fd < 0) return -1;
    struct timeval timeout = {3, 0};
    int result = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    if (result == 0) result = route_request(fd, (uint16_t)index, (const uint8_t *)&address, 0);
    if (result == 0) result = route_request(fd, (uint16_t)index, (const uint8_t *)&address, 1);
    int problem = errno;
    close(fd);
    errno = problem;
    return result;
}
