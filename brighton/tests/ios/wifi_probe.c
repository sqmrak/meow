#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <errno.h>
#include "host_time.h"

typedef const struct __SCDynamicStore *SCDynamicStoreRef;
extern SCDynamicStoreRef SCDynamicStoreCreate(CFAllocatorRef, CFStringRef, void *, void *);
extern CFPropertyListRef SCDynamicStoreCopyValue(SCDynamicStoreRef, CFStringRef);

static FILE *output;
static int completed;
static void *library;
static int association_status = -1;
static void associated(CFTypeRef device, CFTypeRef network, CFDictionaryRef info, int status, void *context) {
    (void)device; (void)network; (void)info;
    fprintf(output, "associate status=%d context=%p\n", status, context);
    fflush(output);
    association_status = status;
    completed = 1;
}
static void scanned(CFTypeRef device, CFArrayRef networks, int status, void *context) {
    fprintf(output, "scan status=%d context=%p count=%ld\n", status, context, networks ? CFArrayGetCount(networks) : -1L);
    if (status || !networks || CFArrayGetCount(networks) != 1) { completed = 1; fflush(output); return; }
    CFTypeRef network = CFArrayGetValueAtIndex(networks, 0);
    CFStringRef (*ssid)(CFTypeRef) = dlsym(library, "WiFiNetworkGetSSID");
    Boolean (*requires_password)(CFTypeRef) = dlsym(library, "WiFiNetworkRequiresPassword");
    Boolean (*set_password)(CFTypeRef, CFStringRef) = dlsym(library, "WiFiNetworkSetPassword");
    int (*associate)(CFTypeRef, CFTypeRef, void *, void *) = dlsym(library, "WiFiDeviceClientAssociateAsync");
    char name[33] = {0};
    if (!ssid || !requires_password || !set_password || !associate) { fprintf(output, "symbols missing\n"); completed = 1; fflush(output); return; }
    CFStringGetCString(ssid(network), name, sizeof name, kCFStringEncodingUTF8);
    fprintf(output, "network ssid=%s password=%d\n", name, requires_password(network));
    if (!set_password(network, CFSTR("fixture-password"))) {
        fprintf(output, "password storage failed\n"); completed = 1; fflush(output); return;
    }
    fprintf(output, "associate submit=%d\n", associate(device, network, associated, (void *)0x5678));
    fflush(output);
}

static int network_probe(void) {
    SCDynamicStoreRef store = SCDynamicStoreCreate(NULL, CFSTR("brighton_wifi_probe"), NULL, NULL);
    if (!store) return 0;
    int primary = 0;
    for (unsigned attempt = 0; attempt < 100 && !primary; ++attempt) {
        CFPropertyListRef ipv4 = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/IPv4"));
        CFPropertyListRef dns = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/DNS"));
        if (ipv4 && dns && CFGetTypeID(ipv4) == CFDictionaryGetTypeID() && CFGetTypeID(dns) == CFDictionaryGetTypeID()) {
            CFTypeRef service = CFDictionaryGetValue(ipv4, CFSTR("PrimaryService"));
            CFTypeRef servers = CFDictionaryGetValue(dns, CFSTR("ServerAddresses"));
            primary = service && CFEqual(service, CFSTR("dev.brighton.netd")) &&
                servers && CFGetTypeID(servers) == CFArrayGetTypeID() &&
                CFArrayGetCount(servers) == 1 && CFEqual(CFArrayGetValueAtIndex(servers, 0), CFSTR("10.0.2.3"));
        }
        if (ipv4) CFRelease(ipv4);
        if (dns) CFRelease(dns);
        if (!primary) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    }
    CFRelease(store);
    fprintf(output, "primary route and dns=%d\n", primary); fflush(output);
    if (!primary) return 0;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    struct sockaddr_in gateway;
    memset(&gateway, 0, sizeof gateway);
    gateway.sin_len = sizeof gateway;
    gateway.sin_family = AF_INET;
    gateway.sin_port = htons(BRIGHTON_TIME_PORT);
    inet_pton(AF_INET, "10.0.2.2", &gateway.sin_addr);
    struct timeval timeout = {5, 0};
    int ok = 0;
    if (connect(fd, (struct sockaddr *)&gateway, sizeof gateway) == 0 &&
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) == 0) {
        uint8_t request[BRIGHTON_TIME_REQUEST_SIZE], response[BRIGHTON_TIME_RESPONSE_SIZE + 1];
        uint64_t seconds;
        uint32_t microseconds;
        brighton_time_request(UINT64_C(0x123456789abcdef0), request);
        if (send(fd, request, sizeof request, 0) == sizeof request) {
            ssize_t count = recv(fd, response, sizeof response, 0);
            ok = count > 0 && brighton_time_read(response, (size_t)count, UINT64_C(0x123456789abcdef0), &seconds, &microseconds) == 0;
        }
    }
    close(fd);
    fprintf(output, "gateway udp=%d\n", ok); fflush(output);
    return ok;
}

static int announce_completion(const char *report, size_t length) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) return 0;
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_len = sizeof address;
    address.sin_family = AF_INET;
    address.sin_port = htons(48888);
    int client = -1, ok = 0;
    if (bind(listener, (struct sockaddr *)&address, sizeof address) == 0 && listen(listener, 1) == 0) {
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(listener, &readable);
        struct timeval timeout = {25, 0};
        if (select(listener + 1, &readable, NULL, NULL, &timeout) > 0) client = accept(listener, NULL, NULL);
    }
    close(listener);
    if (client < 0) return 0;
    int enabled = 1;
    struct timeval timeout = {5, 0};
    if (setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof enabled) == 0 &&
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) == 0) {
        static const char header[] = "brighton-wifi-network-ok\n";
        char message[4096 + sizeof header];
        memcpy(message, header, sizeof header - 1);
        memcpy(message + sizeof header - 1, report, length);
        size_t total = sizeof header - 1 + length;
        size_t offset = 0;
        while (offset < total) {
            ssize_t count = send(client, message + offset, total - offset, 0);
            if (count > 0) offset += (size_t)count;
            else if (count < 0 && errno == EINTR) continue;
            else break;
        }
        ok = offset == total;
    }
    close(client);
    return ok;
}
int main(void) {
    output = fopen("/var/log/brighton-wifi-probe.txt", "w+");
    if (!output) return 1;
    library = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
    if (!library) { fprintf(output, "dlopen %s\n", dlerror()); fclose(output); return 1; }
    CFTypeRef (*create)(CFAllocatorRef, int) = dlsym(library, "WiFiManagerClientCreate");
    CFArrayRef (*devices)(CFTypeRef) = dlsym(library, "WiFiManagerClientCopyDevices");
    void (*schedule)(CFTypeRef, CFRunLoopRef, CFStringRef) = dlsym(library, "WiFiManagerClientScheduleWithRunLoop");
    int (*scan)(CFTypeRef, CFDictionaryRef, void *, void *) = dlsym(library, "WiFiDeviceClientScanAsync");
    if (!create || !devices || !schedule || !scan) { fprintf(output, "symbols missing\n"); fclose(output); return 1; }
    fprintf(output, "symbols create=%p devices=%p scan=%p\n", create, devices, scan); fflush(output);
    CFTypeRef manager = NULL;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 60;
    while (!manager && CFAbsoluteTimeGetCurrent() < deadline) {
        manager = create(NULL, 0);
        if (!manager) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, false);
    }
    fprintf(output, "manager=%p\n", manager); fflush(output);
    if (!manager) { fclose(output); return 1; }
    schedule(manager, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    CFArrayRef array = NULL;
    deadline = CFAbsoluteTimeGetCurrent() + 60;
    do {
        if (array) CFRelease(array);
        array = devices(manager);
        if (array && CFArrayGetCount(array) == 1) break;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    } while (CFAbsoluteTimeGetCurrent() < deadline);
    fprintf(output, "devices=%ld\n", array ? CFArrayGetCount(array) : -1L); fflush(output);
    if (!array || CFArrayGetCount(array) != 1) { if (array) CFRelease(array); CFRelease(manager); fclose(output); return 1; }
    CFTypeRef device = CFArrayGetValueAtIndex(array, 0);
    CFDictionaryRef options = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    fprintf(output, "scan submit=%d\n", scan(device, options, scanned, (void *)0x1234)); fflush(output);
    CFRelease(options);
    deadline = CFAbsoluteTimeGetCurrent() + 60;
    while (!completed && CFAbsoluteTimeGetCurrent() < deadline) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    fprintf(output, "done=%d\n", completed);
    int network_ok = completed && association_status == 0 && network_probe();
    CFRelease(array);
    CFRelease(manager);
    /* HFS catalog updates can stay journaled after fsync, send the report over TCP */
    char report[4096];
    size_t length = 0;
    if (fflush(output) != 0 || fseek(output, 0, SEEK_SET) != 0) network_ok = 0;
    else {
        length = fread(report, 1, sizeof report, output);
        if (ferror(output) || length == sizeof report) network_ok = 0;
    }
    fclose(output);
    return network_ok && announce_completion(report, length) ? 0 : 1;
}
