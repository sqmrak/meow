/* the ios end of brighton's network link. ipv4 packets from a utun
   interface go to the host as slip frames on uart2, and frames from the host
   go back into utun. configd gets a service for the interface, so the
   system routes and resolves through it. the host side is core/net */

#include "slip.h"
#include "host_time.h"
#ifdef BRIGHTON_IOS3
#include "ios3_route.h"
#endif
#ifdef BRIGHTON_WIFI_HOST
#include "brighton_wifi.h"
#endif

#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <stdint.h>
#include <sys/sockio.h>
#include <syslog.h>
#include <termios.h>
#include <unistd.h>

#define LINK_DEVICE "/dev/uart.debug"
#define IOS_ADDRESS "10.0.2.15"
#define GATEWAY_ADDRESS "10.0.2.2"
#define DNS_ADDRESS "10.0.2.3"
#define LINK_MTU 1500
#define SERVICE_KEY "State:/Network/Service/dev.brighton.netd/"
#define SETUP_SERVICE_KEY "Setup:/Network/Service/dev.brighton.netd"
#define WIFI_INTERFACE "en0"
#define WIFI_NAME "Brighton"
#define INTERFACE_LIST_KEY "State:/Network/Interface"
#define WIFI_KEY INTERFACE_LIST_KEY "/" WIFI_INTERFACE "/"

/* the ios 6 sdk ships neither sys/kern_control.h nor net/if_utun.h */
#ifndef AF_SYSTEM
#define AF_SYSTEM 32
#endif
#ifndef PF_SYSTEM
#define PF_SYSTEM AF_SYSTEM
#endif
#define SYSPROTO_CONTROL 2
#define AF_SYS_CONTROL 2
#define UTUN_OPT_IFNAME 2

struct ctl_info {
    unsigned int ctl_id;
    char ctl_name[96];
};

struct sockaddr_ctl {
    unsigned char sc_len;
    unsigned char sc_family;
    unsigned short ss_sysaddr;
    unsigned int sc_id;
    unsigned int sc_unit;
    unsigned int sc_reserved[5];
};

#define CTLIOCGINFO _IOWR('N', 3, struct ctl_info)

/* SystemConfiguration exports these on ios 6, but the sdk headers mark them
   __IPHONE_NA */
typedef const struct __SCDynamicStore *SCDynamicStoreRef;
extern SCDynamicStoreRef SCDynamicStoreCreate(CFAllocatorRef allocator, CFStringRef name,
                                              void *callout, void *context);
extern Boolean SCDynamicStoreAddTemporaryValue(SCDynamicStoreRef store, CFStringRef key,
                                               CFPropertyListRef value);
extern Boolean SCDynamicStoreRemoveValue(SCDynamicStoreRef store, CFStringRef key);
extern CFPropertyListRef SCDynamicStoreCopyValue(SCDynamicStoreRef store, CFStringRef key);
extern Boolean SCDynamicStoreSetValue(SCDynamicStoreRef store, CFStringRef key, CFPropertyListRef value);
extern int SCError(void);
extern const char *SCErrorString(int status);

static void say(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vsyslog(LOG_NOTICE, format, arguments);
    va_end(arguments);
    /* launchd keeps stderr in brighton-netd.log, including early startup failures */
    va_start(arguments, format);
    flockfile(stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    funlockfile(stderr);
    va_end(arguments);
}

static int open_link(void) {
    int fd = open(LINK_DEVICE, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) {
        say("cannot open " LINK_DEVICE ": %s", strerror(errno));
        return -1;
    }
    struct termios mode;
    if (tcgetattr(fd, &mode) == 0) {
        /* raw bytes with rts flow control, so the uart holds frames back
           instead of the driver dropping them */
        cfmakeraw(&mode);
        mode.c_cflag |= CREAD | CLOCAL | CRTSCTS;
        cfsetspeed(&mode, B115200);
        if (tcsetattr(fd, TCSANOW, &mode) != 0) say("cannot set raw mode on the link: %s", strerror(errno));
    }
    /* nonblocking only for the open, which must not wait for carrier */
    if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) != 0) {
        say("cannot make " LINK_DEVICE " blocking: %s", strerror(errno));
        close(fd);
        return -1;
    }
    return fd;
}

static int open_utun(char *name, size_t capacity) {
    struct ctl_info info;
    memset(&info, 0, sizeof info);
    strncpy(info.ctl_name, "com.apple.net.utun_control", sizeof info.ctl_name - 1);
    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) return -1;
    struct sockaddr_ctl address;
    memset(&address, 0, sizeof address);
    address.sc_len = sizeof address;
    address.sc_family = AF_SYSTEM;
    address.ss_sysaddr = AF_SYS_CONTROL;
#ifdef BRIGHTON_DESKTOP_LINK
    /* the 10B500 desktop adapter assigns en0 to this control connection */
    address.sc_unit = 64;
#endif
    socklen_t length = (socklen_t)capacity;
    if (ioctl(fd, CTLIOCGINFO, &info) != 0 ||
        (address.sc_id = info.ctl_id, connect(fd, (struct sockaddr *)&address, sizeof address)) != 0 ||
        getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &length) != 0 || !name[0]) {
        int problem = errno;
        close(fd);
        errno = problem;
        return -1;
    }
    name[capacity - 1] = '\0';
#ifdef BRIGHTON_DESKTOP_LINK
    if (strcmp(name, WIFI_INTERFACE) != 0) {
        say("the desktop link allocated %s, expected " WIFI_INTERFACE, name);
        close(fd);
        errno = ENODEV;
        return -1;
    }
#endif
    return fd;
}

static int set_address(int fd, const char *name, unsigned long request, const char *text) {
    struct ifreq request_data;
    memset(&request_data, 0, sizeof request_data);
    snprintf(request_data.ifr_name, sizeof request_data.ifr_name, "%s", name);
    struct sockaddr_in *address = (struct sockaddr_in *)&request_data.ifr_addr;
    address->sin_len = sizeof *address;
    address->sin_family = AF_INET;
    inet_pton(AF_INET, text, &address->sin_addr);
    return ioctl(fd, request, &request_data);
}

static int configure_interface(const char *name) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    struct ifreq request;
    int ok = set_address(fd, name, SIOCSIFADDR, IOS_ADDRESS) == 0 &&
        set_address(fd, name, SIOCSIFDSTADDR, GATEWAY_ADDRESS) == 0 &&
        set_address(fd, name, SIOCSIFNETMASK, "255.255.255.255") == 0;
    memset(&request, 0, sizeof request);
    snprintf(request.ifr_name, sizeof request.ifr_name, "%s", name);
    request.ifr_mtu = LINK_MTU;
    ok = ok && ioctl(fd, SIOCSIFMTU, &request) == 0 && ioctl(fd, SIOCGIFFLAGS, &request) == 0;
    request.ifr_flags |= IFF_UP | IFF_RUNNING;
    ok = ok && ioctl(fd, SIOCSIFFLAGS, &request) == 0;
    int problem = errno;
    close(fd);
    errno = problem;
    return ok ? 0 : -1;
}

static CFStringRef text(const char *value) {
    return CFStringCreateWithCString(kCFAllocatorDefault, value, kCFStringEncodingUTF8);
}

static CFArrayRef one(const char *value) {
    CFStringRef item = text(value);
    CFArrayRef array = CFArrayCreate(kCFAllocatorDefault, (const void **)&item, 1, &kCFTypeArrayCallBacks);
    CFRelease(item);
    return array;
}

static void put(CFMutableDictionaryRef dictionary, const char *key, CFTypeRef value) {
    CFStringRef name = text(key);
    CFDictionarySetValue(dictionary, name, value);
    CFRelease(name);
    CFRelease(value);
}

static int add_temporary(SCDynamicStoreRef store, const char *key, CFDictionaryRef value) {
    CFStringRef name = text(key);
    /* a temporary value cannot replace a key left by an earlier run */
    (void)SCDynamicStoreRemoveValue(store, name);
    Boolean added = SCDynamicStoreAddTemporaryValue(store, name, value);
    CFRelease(name);
    if (added) return 0;
    say("configd refused %s: %s", key, SCErrorString(SCError()));
    return -1;
}

/* configd lists the real interfaces, and the emulated ios has no wifi
   chip, so en0 is added for the settings app to look at */
static int list_wifi_interface(SCDynamicStoreRef store) {
    CFStringRef key = text(INTERFACE_LIST_KEY), field = text("Interfaces"), wifi = text(WIFI_INTERFACE);
    CFPropertyListRef current = SCDynamicStoreCopyValue(store, key);
    int result = -1;
    CFMutableDictionaryRef next = NULL;
    CFMutableArrayRef names = NULL;
    if (current && CFGetTypeID(current) != CFDictionaryGetTypeID()) {
        say("%s is not a dictionary", INTERFACE_LIST_KEY);
    } else {
        next = current ? CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, current) :
            CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFTypeRef old = current ? CFDictionaryGetValue(current, field) : NULL;
        if (old && CFGetTypeID(old) != CFArrayGetTypeID()) say("%s Interfaces is not an array", INTERFACE_LIST_KEY);
        else {
            names = old ? CFArrayCreateMutableCopy(kCFAllocatorDefault, 0, old) :
                CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
            if (!CFArrayContainsValue(names, CFRangeMake(0, CFArrayGetCount(names)), wifi)) CFArrayAppendValue(names, wifi);
            CFDictionarySetValue(next, field, names);
            if (SCDynamicStoreSetValue(store, key, next)) result = 0;
            else say("configd refused " INTERFACE_LIST_KEY ": %s", SCErrorString(SCError()));
        }
    }
    if (names) CFRelease(names);
    if (next) CFRelease(next);
    if (current) CFRelease(current);
    CFRelease(wifi);
    CFRelease(field);
    CFRelease(key);
    return result;
}

#ifdef BRIGHTON_IOS3
/* 7C145 IPMonitor ranks only services that have a setup entity and ignores OverridePrimary, so without
   this there is no State:/Network/Global/DNS and getaddrinfo fails with EAI_NONAME */
static int publish_setup(SCDynamicStoreRef store, const char *name) {
    CFMutableDictionaryRef service = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef interface = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    put(service, "UserDefinedName", text(WIFI_NAME));
    put(interface, "DeviceName", text(name));
    put(interface, "Type", text("Ethernet"));
    int ok = add_temporary(store, SETUP_SERVICE_KEY "/Interface", interface) == 0 &&
        add_temporary(store, SETUP_SERVICE_KEY, service) == 0;
    CFRelease(service);
    CFRelease(interface);
    return ok ? 0 : -1;
}
#endif

/* the settings app shows wifi on and named when the interface has an
   AirPort entity with POWER as an array whose first item is the number 1,
   and SSID_STR. a string "1" reads as off */
#ifndef BRIGHTON_WIFI_HOST
static int publish_wifi(SCDynamicStoreRef store) {
    int on = 1;
    CFNumberRef power = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &on);
    CFArrayRef powered = CFArrayCreate(kCFAllocatorDefault, (const void **)&power, 1, &kCFTypeArrayCallBacks);
    CFRelease(power);
    CFMutableDictionaryRef airport = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef link = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    put(airport, "POWER", powered);
    put(airport, "SSID_STR", text(WIFI_NAME));
    put(link, "Active", CFRetain(kCFBooleanTrue));
    int ok = add_temporary(store, WIFI_KEY "AirPort", airport) == 0 &&
        add_temporary(store, WIFI_KEY "Link", link) == 0 && list_wifi_interface(store) == 0;
    CFRelease(airport);
    CFRelease(link);
    return ok ? 0 : -1;
}

#else
static CFDictionaryRef host_ipv4, host_dns;
static uint32_t host_flags;
static brighton_wifi_network host_network;
static int host_published;

static int update_host_network(SCDynamicStoreRef store) {
    brighton_wifi_message state;
    memset(&state, 0, sizeof state);
    state.version = BRIGHTON_WIFI_VERSION;
    state.operation = BRIGHTON_WIFI_STATE;
    if (ioctl(-1, BRIGHTON_WIFI_IOCTL, &state) != 0 || state.status != 0 || state.count > 1) {
        say("cannot read Android wifi state: %s", strerror(errno));
        return -1;
    }
    if (host_published && host_flags == state.flags && memcmp(&host_network, &state.networks[0], sizeof host_network) == 0) return 0;
    int powered = (state.flags & BRIGHTON_WIFI_POWERED) != 0;
    int connected = (state.flags & BRIGHTON_WIFI_CONNECTED) != 0 && state.count == 1;
    CFNumberRef power = CFNumberCreate(NULL, kCFNumberIntType, &powered);
    CFArrayRef powers = CFArrayCreate(NULL, (const void **)&power, 1, &kCFTypeArrayCallBacks);
    CFRelease(power);
    CFMutableDictionaryRef airport = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef link = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    put(airport, "POWER", powers);
    put(link, "Active", CFRetain(connected ? kCFBooleanTrue : kCFBooleanFalse));
    if (connected) {
        CFStringRef ssid = CFStringCreateWithBytes(NULL, state.networks[0].ssid, state.networks[0].ssid_length, kCFStringEncodingUTF8, false);
        if (!ssid) { CFRelease(airport); CFRelease(link); say("Android wifi SSID is not utf8"); return -1; }
        put(airport, "SSID_STR", ssid);
    }
    int ok = add_temporary(store, WIFI_KEY "AirPort", airport) == 0 && add_temporary(store, WIFI_KEY "Link", link) == 0;
    CFRelease(airport);
    CFRelease(link);
    if (connected) ok = ok && add_temporary(store, SERVICE_KEY "DNS", host_dns) == 0 && add_temporary(store, SERVICE_KEY "IPv4", host_ipv4) == 0;
    else if (host_flags & BRIGHTON_WIFI_CONNECTED) {
        Boolean removed_dns = SCDynamicStoreRemoveValue(store, CFSTR(SERVICE_KEY "DNS"));
        Boolean removed_ipv4 = SCDynamicStoreRemoveValue(store, CFSTR(SERVICE_KEY "IPv4"));
        if (!removed_dns || !removed_ipv4) {
            say("cannot withdraw wifi routes: %s", SCErrorString(SCError())); ok = 0;
        }
    }
    if (!ok) return -1;
    host_flags = state.flags;
    host_network = state.networks[0];
    host_published = 1;
    return 0;
}
#endif

/* the keys live as long as this process holds the store: configd's
   IPMonitor then makes the interface primary, routes the default through
   the gateway and points the resolver at the host */
static SCDynamicStoreRef publish(const char *name) {
    CFStringRef label = text("brighton_netd");
    SCDynamicStoreRef store = SCDynamicStoreCreate(kCFAllocatorDefault, label, NULL, NULL);
    CFRelease(label);
    if (!store) {
        say("cannot open the configd store: %s", SCErrorString(SCError()));
        return NULL;
    }
    CFMutableDictionaryRef ipv4 = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef dns = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    put(ipv4, "Addresses", one(IOS_ADDRESS));
    put(ipv4, "DestAddresses", one(GATEWAY_ADDRESS));
    put(ipv4, "SubnetMasks", one("255.255.255.255"));
    put(ipv4, "InterfaceName", text(name));
    put(ipv4, "Router", text(GATEWAY_ADDRESS));
    /* a service missing from the setup service order is otherwise never
       ranked primary, and IPMonitor installs no default route or resolver */
    int primary = 1;
    put(ipv4, "OverridePrimary", CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &primary));
    put(dns, "ServerAddresses", one(DNS_ADDRESS));
    put(dns, "InterfaceName", text(name));
#ifdef BRIGHTON_WIFI_HOST
    host_dns = CFRetain(dns);
    host_ipv4 = CFRetain(ipv4);
    int ok = list_wifi_interface(store) == 0 && update_host_network(store) == 0;
#elif defined(BRIGHTON_IOS3)
    int ok = publish_setup(store, name) == 0 &&
        add_temporary(store, SERVICE_KEY "DNS", dns) == 0 && add_temporary(store, SERVICE_KEY "IPv4", ipv4) == 0;
#else
    int ok = add_temporary(store, SERVICE_KEY "DNS", dns) == 0 && add_temporary(store, SERVICE_KEY "IPv4", ipv4) == 0;
#endif
    CFRelease(ipv4);
    CFRelease(dns);
    /* the network works without the settings row, so a refusal is only logged */
#ifndef BRIGHTON_WIFI_HOST
    if (ok && publish_wifi(store) != 0) say("settings will show wifi off");
#endif
    if (ok) return store;
    CFRelease(store);
    return NULL;
}

/* each direction blocks in its own read: select on /dev/uart.debug never
   wakes for the other descriptor's data on ios 6, which left utun packets
   queued while the loop slept */
typedef struct {
    int link;
    int tunnel;
    const char *name;
} endpoints;

static void *to_host(void *argument) {
    const endpoints *ends = argument;
    uint8_t packet[4 + LINK_MTU], out[BRIGHTON_SLIP_ENCODED_MAX(LINK_MTU)];
    for (;;) {
        ssize_t got = read(ends->tunnel, packet, sizeof packet);
        if (got < 0) {
            if (errno == EINTR) continue;
            say("%s read failed: %s", ends->name, strerror(errno));
            exit(1);
        }
        uint32_t family;
        memcpy(&family, packet, 4);
        if (got <= 4 || ntohl(family) != AF_INET) continue;
        size_t length = brighton_slip_encode(packet + 4, (size_t)got - 4, out, sizeof out);
        for (size_t sent = 0; sent < length;) {
            ssize_t wrote = write(ends->link, out + sent, length - sent);
            if (wrote > 0) {
                sent += (size_t)wrote;
            } else if (wrote < 0 && errno != EINTR) {
                say("link write failed: %s", strerror(errno));
                exit(1);
            }
        }
    }
    return NULL;
}

/* ios time advances with emulation, so refresh it from the host gateway */
static void *sync_time(void *argument) {
#ifdef BRIGHTON_WIFI_HOST
    SCDynamicStoreRef store = argument;
#else
    (void)argument;
#endif
    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (socket_fd < 0) {
        say("host time socket failed: %s", strerror(errno));
        exit(1);
    }
    struct sockaddr_in gateway;
    memset(&gateway, 0, sizeof gateway);
    gateway.sin_len = sizeof gateway;
    gateway.sin_family = AF_INET;
    gateway.sin_port = htons(BRIGHTON_TIME_PORT);
    inet_pton(AF_INET, GATEWAY_ADDRESS, &gateway.sin_addr);
    struct timeval timeout = {5, 0};
    if (connect(socket_fd, (struct sockaddr *)&gateway, sizeof gateway) != 0 ||
        setsockopt(socket_fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) != 0) {
        say("host time socket setup failed: %s", strerror(errno));
        close(socket_fd);
        exit(1);
    }
    for (;;) {
#ifdef BRIGHTON_WIFI_HOST
        if (update_host_network(store) != 0) say("wifi state publication failed");
#endif
        struct timeval ios_time;
        if (gettimeofday(&ios_time, NULL) != 0) {
            say("cannot read ios time: %s", strerror(errno));
            exit(1);
        }
        uint64_t nonce = (uint64_t)(uint32_t)ios_time.tv_sec << 32 | (uint32_t)ios_time.tv_usec;
        uint8_t request[BRIGHTON_TIME_REQUEST_SIZE], response[BRIGHTON_TIME_RESPONSE_SIZE + 1];
        brighton_time_request(nonce, request);
        ssize_t sent;
        do { sent = send(socket_fd, request, sizeof request, 0); } while (sent < 0 && errno == EINTR);
        ssize_t received = -1;
        if (sent == sizeof request) {
            do { received = recv(socket_fd, response, sizeof response, 0); } while (received < 0 && errno == EINTR);
        }
        uint64_t seconds = 0;
        uint32_t microseconds = 0;
        if (received < 0) {
            say("host time request failed: %s", strerror(errno));
        } else if (brighton_time_read(response, (size_t)received, nonce, &seconds, &microseconds) != 0 ||
            seconds > INT32_MAX) {
            say("host time response invalid or outside armv7 time_t range");
        } else {
            struct timeval host = {(time_t)seconds, (suseconds_t)microseconds};
            if (settimeofday(&host, NULL) != 0) say("cannot set host time: %s", strerror(errno));
        }
        unsigned int remaining = 3;
        while (remaining) remaining = sleep(remaining);
    }
    return NULL;
}

int main(void) {
    openlog("brighton_netd", LOG_PID, LOG_DAEMON);
    char name[IFNAMSIZ] = { 0 };
    int link = open_link();
    if (link < 0) return 1;
    int tunnel = open_utun(name, sizeof name);
    if (tunnel < 0) {
        say("cannot create a utun interface: %s", strerror(errno));
        return 1;
    }
    if (configure_interface(name) != 0) {
        say("cannot configure %s: %s", name, strerror(errno));
        return 1;
    }
    SCDynamicStoreRef store = publish(name);
    if (!store) return 1;
#ifdef BRIGHTON_IOS3
    /* 7C145 IPMonitor ignores OverridePrimary for the utun service */
    if (brighton_ios3_routes(name, GATEWAY_ADDRESS) != 0) {
        say("cannot install ios 3 utun routes: %s", strerror(errno));
        return 1;
    }
#endif
    endpoints ends = { link, tunnel, name };
    pthread_t thread;
    if (pthread_create(&thread, NULL, to_host, &ends) != 0) {
        say("cannot start the transmit thread");
        return 1;
    }
    pthread_t clock_thread;
    int clock_status = pthread_create(&clock_thread, NULL, sync_time, (void *)store);
    if (clock_status != 0) {
        say("cannot start host time thread: %s", strerror(clock_status));
        return 1;
    }
    say("%s up, " IOS_ADDRESS " via " GATEWAY_ADDRESS " on " LINK_DEVICE, name);

    static brighton_slip_decoder decoder;
    brighton_slip_decoder_reset(&decoder);
    uint8_t in[4096], frame[4 + BRIGHTON_SLIP_FRAME_MAX];
    unsigned long dropped = 0, refused = 0;
    for (;;) {
        ssize_t got = read(link, in, sizeof in);
        if (got < 0) {
            if (errno == EINTR) continue;
            say("link read failed: %s", strerror(errno));
            return 1;
        }
        for (ssize_t i = 0; i < got; ++i) {
            if (brighton_slip_decode(&decoder, in[i]) != BRIGHTON_SLIP_FRAME) continue;
            if (decoder.length < 20 || decoder.frame[0] >> 4 != 4) {
                if (++dropped % 100 == 1) say("dropped %lu frames that are not ipv4", dropped);
                continue;
            }
            uint32_t family = htonl(AF_INET);
            memcpy(frame, &family, 4);
            memcpy(frame + 4, decoder.frame, decoder.length);
            /* a full utun queue drops the packet, as a busy interface does */
            if (write(tunnel, frame, 4 + decoder.length) < 0 && ++refused % 100 == 1)
                say("%s refused %lu packets: %s", name, refused, strerror(errno));
        }
    }
}
