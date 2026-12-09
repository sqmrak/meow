#ifndef BRIGHTON_LWIP_ARCH_CC_H
#define BRIGHTON_LWIP_ARCH_CC_H

/* limits.h first: lwip declares its own ssize_t unless SSIZE_MAX is visible,
   which then conflicts with unistd.h */
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#ifndef BYTE_ORDER
#define LITTLE_ENDIAN 1234
#define BIG_ENDIAN 4321
#define BYTE_ORDER LITTLE_ENDIAN
#endif

/* a failed lwip assertion means the stack state is already corrupt */
#define LWIP_PLATFORM_ASSERT(message) \
    do { \
        fprintf(stderr, "brighton net: lwip assertion failed: %s at %s:%d\n", \
                (message), __FILE__, __LINE__); \
        abort(); \
    } while (0)

#define LWIP_PLATFORM_DIAG(argument) do { printf argument; } while (0)

/* libc already defines htons and friends as macros on darwin and bionic */
#define LWIP_DONT_PROVIDE_BYTEORDER_FUNCTIONS 1

uint32_t brighton_net_random(void);
#define LWIP_RAND() ((u32_t)brighton_net_random())

#endif
