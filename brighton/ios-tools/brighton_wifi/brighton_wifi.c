#include "brighton_wifi.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <syslog.h>

/* the ios 5.1 sdk omits servers/bootstrap.h, libSystem exports the lookup */
extern kern_return_t bootstrap_look_up(mach_port_t port, const char *name, mach_port_t *service);

typedef CFTypeRef wifi_device;
typedef CFTypeRef wifi_network;
typedef void (*scan_callback)(wifi_device, CFArrayRef, int, void *);
typedef void (*association_callback)(wifi_device, wifi_network, CFDictionaryRef, int, void *);

typedef struct {
    uint32_t identity, operation;
    int cancelled;
    wifi_device device;
    wifi_network network;
    scan_callback scanned;
    association_callback associated;
    void *context;
    CFRunLoopTimerRef timer;
    uint64_t deadline;
} wifi_request;

static wifi_request requests[8];
static pthread_mutex_t request_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t timeout_ticks;
static pthread_mutex_t symbol_lock = PTHREAD_MUTEX_INITIALIZER;
static wifi_device (*device_create)(CFAllocatorRef, mach_port_t, CFStringRef);
static mach_port_t server_port;
static wifi_network (*network_create)(CFAllocatorRef, CFDictionaryRef);
static CFStringRef (*network_ssid)(wifi_network);
static CFDataRef (*network_ssid_data)(wifi_network);
static CFStringRef (*network_password)(wifi_network);
static void (*network_wpa)(wifi_network, Boolean);
static Boolean (*network_is_wpa)(wifi_network);
static CFTypeRef (*network_property)(wifi_network, CFStringRef);
static CFArrayRef (*manager_devices)(CFTypeRef);
static wifi_device (*manager_device)(CFTypeRef, CFStringRef);
static void (*dispatch_power)(wifi_device);
static void (*dispatch_link)(wifi_device);

typedef struct {
    CFTypeRef manager;
    CFRunLoopTimerRef timer;
    uint32_t flags;
    brighton_wifi_network network;
} wifi_watch;
static wifi_watch watches[8];

static int initialize_locked(void) {
    if (network_create) return 0;
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0 || timebase.denom == 0 ||
        timebase.denom > UINT64_MAX / UINT64_C(95000000000)) {
        syslog(LOG_ERR, "brighton wifi: monotonic clock unavailable");
        return -1;
    }
    timeout_ticks = UINT64_C(95000000000) * timebase.denom / timebase.numer;
    void *library = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
    if (!library) { syslog(LOG_ERR, "brighton wifi: MobileWiFi load failed: %s", dlerror()); return -1; }
    network_create = dlsym(library, "WiFiNetworkCreate");
    network_ssid = dlsym(library, "WiFiNetworkGetSSID");
    network_ssid_data = dlsym(library, "WiFiNetworkGetSSIDData");
    network_password = dlsym(library, "WiFiNetworkCopyPassword");
    network_wpa = dlsym(library, "WiFiNetworkSetWPA");
    network_is_wpa = dlsym(library, "WiFiNetworkIsWPA");
    network_property = dlsym(library, "WiFiNetworkGetProperty");
    manager_devices = dlsym(library, "WiFiManagerClientCopyDevices");
    manager_device = dlsym(library, "WiFiManagerClientGetDevice");
    device_create = dlsym(library, "_WiFiDeviceClientCreate");
    dispatch_power = dlsym(library, "_WiFiDeviceClientDispatchPowerEvent");
    dispatch_link = dlsym(library, "_WiFiDeviceClientDispatchLinkEvent");
    if (!device_create || !network_create || !network_ssid || !network_ssid_data || !network_password || !network_wpa || !network_is_wpa || !network_property || !manager_devices || !manager_device || !dispatch_power || !dispatch_link) {
        network_create = NULL;
        syslog(LOG_ERR, "brighton wifi: MobileWiFi symbols missing");
        dlclose(library);
        return -1;
    }
    /* the private constructor and device dictionary layout belong to 9B206 */
    static const uint8_t device_signature[] = {
        0xf0, 0xb5, 0x03, 0xaf, 0x4d, 0xf8, 0x04, 0x8d,
        0x0c, 0x46, 0x05, 0x46, 0x00, 0x26, 0x00, 0x2c
    };
    if (((uintptr_t)device_create & 1) == 0 ||
        memcmp((const void *)((uintptr_t)device_create & ~(uintptr_t)1), device_signature, sizeof device_signature) != 0) {
        network_create = NULL;
        syslog(LOG_ERR, "brighton wifi: MobileWiFi constructor differs from 9B206");
        dlclose(library);
        return -1;
    }
    /* MobileWiFi function pointers stay valid until this process exits */
    return 0;
}

static int initialize(void) {
    pthread_mutex_lock(&symbol_lock);
    int status = initialize_locked();
    pthread_mutex_unlock(&symbol_lock);
    return status;
}

static void message_init(brighton_wifi_message *message, uint32_t operation) {
    memset(message, 0, sizeof *message);
    message->version = BRIGHTON_WIFI_VERSION;
    message->operation = operation;
}

static int exchange(brighton_wifi_message *message) {
    if (ioctl(-1, BRIGHTON_WIFI_IOCTL, message) != 0 || message->version != BRIGHTON_WIFI_VERSION ||
        message->count > BRIGHTON_WIFI_MAX_NETWORKS) {
        syslog(LOG_ERR, "brighton wifi: host control failed: %s", strerror(errno));
        return -EIO;
    }
    return message->status;
}

static wifi_network make_network(const brighton_wifi_network *record) {
    if (record->ssid_length == 0 || record->ssid_length > 32 || record->security > BRIGHTON_WIFI_UNSUPPORTED ||
        !memchr(record->bssid, '\0', sizeof record->bssid)) return NULL;
    CFStringRef ssid = CFStringCreateWithBytes(NULL, record->ssid, record->ssid_length, kCFStringEncodingUTF8, false);
    CFStringRef bssid = CFStringCreateWithCString(NULL, record->bssid, kCFStringEncodingASCII);
    CFDataRef data = CFDataCreate(NULL, record->ssid, record->ssid_length);
    CFNumberRef rssi = CFNumberCreate(NULL, kCFNumberSInt32Type, &record->rssi);
    int channel = record->frequency == 2484 ? 14 : record->frequency < 5000 ? ((int)record->frequency - 2407) / 5 : ((int)record->frequency - 5000) / 5;
    CFNumberRef channel_value = CFNumberCreate(NULL, kCFNumberIntType, &channel);
    CFNumberRef security = CFNumberCreate(NULL, kCFNumberSInt32Type, &record->security);
    wifi_network network = NULL;
    if (ssid && bssid && data && rssi && channel_value && security) {
        const void *keys[] = {CFSTR("SSID_STR"), CFSTR("SSID"), CFSTR("BSSID"), CFSTR("RSSI"), CFSTR("CHANNEL"), CFSTR("BrightonSecurity")};
        const void *values[] = {ssid, data, bssid, rssi, channel_value, security};
        CFDictionaryRef dictionary = CFDictionaryCreate(NULL, keys, values, 6, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (dictionary) { network = network_create(NULL, dictionary); CFRelease(dictionary); }
        if (network && record->security != BRIGHTON_WIFI_OPEN) network_wpa(network, true);
    }
    if (ssid) CFRelease(ssid);
    if (bssid) CFRelease(bssid);
    if (data) CFRelease(data);
    if (rssi) CFRelease(rssi);
    if (channel_value) CFRelease(channel_value);
    if (security) CFRelease(security);
    return network;
}

static void finish(wifi_request *request, uint32_t identity, int status, const brighton_wifi_message *message) {
    pthread_mutex_lock(&request_lock);
    if (request->identity != identity || !request->device) { pthread_mutex_unlock(&request_lock); return; }
    wifi_request completed = *request;
    memset(request, 0, sizeof *request);
    pthread_mutex_unlock(&request_lock);
    CFRunLoopTimerInvalidate(completed.timer);
    CFRelease(completed.timer);
    CFMutableArrayRef networks = NULL;
    if (completed.operation == BRIGHTON_WIFI_SCAN && status == 0) {
        networks = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        if (!networks) status = -ENOMEM;
        for (uint32_t i = 0; networks && i < message->count; ++i) {
            wifi_network network = make_network(&message->networks[i]);
            if (!network) { status = -EINVAL; break; }
            CFArrayAppendValue(networks, network);
            CFRelease(network);
        }
    }
    if (completed.scanned) completed.scanned(completed.device, status == 0 ? networks : NULL, status, completed.context);
    if (completed.associated) completed.associated(completed.device, completed.network, NULL, status, completed.context);
    if (networks) CFRelease(networks);
    if (completed.network) CFRelease(completed.network);
    CFRelease(completed.device);
}

static void poll(CFRunLoopTimerRef timer, void *info) {
    wifi_request *request = info;
    pthread_mutex_lock(&request_lock);
    if (request->timer != timer) { pthread_mutex_unlock(&request_lock); return; }
    uint32_t identity = request->identity;
    int cancelled = request->cancelled;
    uint64_t deadline = request->deadline;
    pthread_mutex_unlock(&request_lock);
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_POLL);
    message.identity = identity;
    int status = cancelled ? -ECANCELED : exchange(&message);
    if (status == BRIGHTON_WIFI_PENDING && mach_absolute_time() < deadline) return;
    if (status == BRIGHTON_WIFI_PENDING) {
        message_init(&message, BRIGHTON_WIFI_CANCEL);
        message.identity = identity;
        (void)exchange(&message);
        status = -ETIMEDOUT;
    }
    finish(request, identity, status, &message);
}

static int submit(wifi_device device, wifi_network network, scan_callback scanned, association_callback associated,
                  void *context, brighton_wifi_message *message) {
    if (!device || initialize() != 0) return -EIO;
    pthread_mutex_lock(&request_lock);
    wifi_request *request = NULL;
    for (unsigned i = 0; i < sizeof requests / sizeof requests[0]; ++i) {
        if (requests[i].device == device && requests[i].operation == message->operation && !requests[i].cancelled) { pthread_mutex_unlock(&request_lock); return -EBUSY; }
        if (!requests[i].device) request = &requests[i];
    }
    if (!request) { pthread_mutex_unlock(&request_lock); return -EBUSY; }
    CFRunLoopTimerContext timer_context = {0, request, NULL, NULL, NULL};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 0.1, 0.1, 0, 0, poll, &timer_context);
    if (!timer) { pthread_mutex_unlock(&request_lock); return -ENOMEM; }
    int result = exchange(message);
    if (result != BRIGHTON_WIFI_PENDING) { CFRelease(timer); pthread_mutex_unlock(&request_lock); return result; }
    request->identity = message->identity;
    request->operation = message->operation;
    request->device = CFRetain(device);
    request->network = network ? CFRetain(network) : NULL;
    request->scanned = scanned;
    request->associated = associated;
    request->context = context;
    request->timer = timer;
    request->deadline = mach_absolute_time() + timeout_ticks;
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopCommonModes);
    pthread_mutex_unlock(&request_lock);
    return 0;
}

static CFMutableDictionaryRef device_dictionary(CFTypeRef manager) {
    if (!manager) return NULL;
    /* the checked 9B206 manager stores its retained device dictionary at byte 28 */
    CFMutableDictionaryRef dictionary;
    memcpy(&dictionary, (const char *)manager + 28, sizeof dictionary);
    return dictionary && CFGetTypeID(dictionary) == CFDictionaryGetTypeID() ? dictionary : NULL;
}

void brighton_wifi_devices(CFTypeRef manager, CFArrayRef identifiers) {
    (void)identifiers;
    if (initialize() != 0) return;
    CFMutableDictionaryRef dictionary = device_dictionary(manager);
    if (!dictionary || manager_device(manager, CFSTR("en0"))) return;
    pthread_mutex_lock(&symbol_lock);
    if (server_port == MACH_PORT_NULL) {
        kern_return_t status = bootstrap_look_up(bootstrap_port, "com.apple.wifi.manager", &server_port);
        if (status != KERN_SUCCESS) {
            server_port = MACH_PORT_NULL;
            pthread_mutex_unlock(&symbol_lock);
            syslog(LOG_ERR, "brighton wifi: wifid service lookup failed: %d", status);
            return;
        }
    }
    mach_port_t port = server_port;
    pthread_mutex_unlock(&symbol_lock);
    /* hardware enumeration blocks without the A4 wifi chip, host control owns en0 */
    wifi_device device = device_create(NULL, port, CFSTR("en0"));
    if (!device) { syslog(LOG_ERR, "brighton wifi: en0 client creation failed"); return; }
    CFDictionarySetValue(dictionary, CFSTR("en0"), device);
    CFRelease(device);
}

CFArrayRef brighton_wifi_copy_devices(CFTypeRef manager) {
    brighton_wifi_devices(manager, NULL);
    CFMutableDictionaryRef dictionary = device_dictionary(manager);
    if (!dictionary) return NULL;
    CFIndex count = CFDictionaryGetCount(dictionary);
    if (count < 0 || count > 32) { syslog(LOG_ERR, "brighton wifi: invalid device count"); return NULL; }
    const void *values[32];
    CFDictionaryGetKeysAndValues(dictionary, NULL, values);
    return CFArrayCreate(NULL, values, count, &kCFTypeArrayCallBacks);
}

int brighton_wifi_scan(wifi_device device, CFDictionaryRef options, scan_callback callback, void *context) {
    (void)options;
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_SCAN);
    return submit(device, NULL, callback, NULL, context, &message);
}

int brighton_wifi_associate(wifi_device device, wifi_network network, association_callback callback, void *context) {
    if (!network || initialize() != 0) return -EINVAL;
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_ASSOCIATE);
    message.count = 1;
    CFDataRef ssid_data = network_ssid_data(network);
    CFStringRef ssid = network_ssid(network);
    if (ssid_data && CFDataGetLength(ssid_data) > 0 && CFDataGetLength(ssid_data) <= 32) {
        message.networks[0].ssid_length = (uint32_t)CFDataGetLength(ssid_data);
        memcpy(message.networks[0].ssid, CFDataGetBytePtr(ssid_data), message.networks[0].ssid_length);
    } else if (ssid) {
        char name[33];
        if (!CFStringGetCString(ssid, name, sizeof name, kCFStringEncodingUTF8)) return -EINVAL;
        message.networks[0].ssid_length = (uint32_t)strlen(name);
        memcpy(message.networks[0].ssid, name, message.networks[0].ssid_length);
    } else return -EINVAL;
    message.networks[0].security = network_is_wpa(network) ? BRIGHTON_WIFI_WPA2 : BRIGHTON_WIFI_OPEN;
    CFTypeRef security = network_property(network, CFSTR("BrightonSecurity"));
    if (security && CFGetTypeID(security) == CFNumberGetTypeID()) {
        int value;
        if (!CFNumberGetValue(security, kCFNumberIntType, &value) || value < 0 || value > 3) return -EINVAL;
        message.networks[0].security = (uint32_t)value;
    }
    CFStringRef password = network_password(network);
    if (password) {
        char value[65];
        int copied = CFStringGetCString(password, value, sizeof value, kCFStringEncodingUTF8);
        CFRelease(password);
        if (!copied) return -EINVAL;
        message.password_length = (uint32_t)strlen(value);
        memcpy(message.password, value, message.password_length);
        memset(value, 0, sizeof value);
    }
    int result = submit(device, network, NULL, callback, context, &message);
    memset(message.password, 0, sizeof message.password);
    return result;
}

static int cancel(wifi_device device, uint32_t operation) {
    pthread_mutex_lock(&request_lock);
    for (unsigned i = 0; i < sizeof requests / sizeof requests[0]; ++i) {
        wifi_request *request = &requests[i];
        if (request->device != device || request->operation != operation || request->cancelled) continue;
        brighton_wifi_message message;
        message_init(&message, BRIGHTON_WIFI_CANCEL);
        message.identity = request->identity;
        request->cancelled = 1;
        /* MobileWiFi cancel clears callbacks before their owner can be released */
        request->scanned = NULL;
        request->associated = NULL;
        request->context = NULL;
        uint32_t identity = request->identity;
        pthread_mutex_unlock(&request_lock);
        int result = exchange(&message);
        finish(request, identity, -ECANCELED, NULL);
        return result;
    }
    pthread_mutex_unlock(&request_lock);
    return 0;
}
int brighton_wifi_cancel_scan(wifi_device device) { return cancel(device, BRIGHTON_WIFI_SCAN); }
int brighton_wifi_cancel_association(wifi_device device) { return cancel(device, BRIGHTON_WIFI_ASSOCIATE); }

wifi_network brighton_wifi_current(wifi_device device) {
    (void)device;
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_STATE);
    if (initialize() != 0 || exchange(&message) != 0 || !(message.flags & BRIGHTON_WIFI_CONNECTED) || message.count != 1) return NULL;
    return make_network(&message.networks[0]);
}
Boolean brighton_wifi_power(CFTypeRef device) {
    (void)device;
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_STATE);
    return exchange(&message) == 0 && (message.flags & BRIGHTON_WIFI_POWERED) != 0;
}
int brighton_wifi_set_power(CFTypeRef device, Boolean powered) {
    brighton_wifi_message message;
    message_init(&message, BRIGHTON_WIFI_POWER);
    message.flags = powered ? BRIGHTON_WIFI_POWERED : 0;
    return submit(device, NULL, NULL, NULL, NULL, &message);
}

static void state_changed(CFRunLoopTimerRef timer, void *info) {
    wifi_watch *watch = info;
    brighton_wifi_message state;
    message_init(&state, BRIGHTON_WIFI_STATE);
    if (exchange(&state) != 0) return;
    pthread_mutex_lock(&request_lock);
    if (watch->timer != timer || !watch->manager) { pthread_mutex_unlock(&request_lock); return; }
    int power_changed = (watch->flags & BRIGHTON_WIFI_POWERED) != (state.flags & BRIGHTON_WIFI_POWERED);
    int link_changed = (watch->flags & BRIGHTON_WIFI_CONNECTED) != (state.flags & BRIGHTON_WIFI_CONNECTED) ||
        memcmp(&watch->network, &state.networks[0], sizeof watch->network) != 0;
    CFTypeRef manager = CFRetain(watch->manager);
    watch->flags = state.flags;
    watch->network = state.networks[0];
    pthread_mutex_unlock(&request_lock);
    CFArrayRef devices = manager_devices(manager);
    if (devices) {
        for (CFIndex i = 0; i < CFArrayGetCount(devices); ++i) {
            wifi_device device = CFArrayGetValueAtIndex(devices, i);
            if (power_changed) dispatch_power(device);
            if (link_changed) dispatch_link(device);
        }
        CFRelease(devices);
    }
    CFRelease(manager);
}

void brighton_wifi_unschedule(CFTypeRef manager) {
    if (manager && initialize() == 0) {
        CFArrayRef devices = manager_devices(manager);
        if (devices) {
            for (CFIndex i = 0; i < CFArrayGetCount(devices); ++i) {
                wifi_device device = CFArrayGetValueAtIndex(devices, i);
                cancel(device, BRIGHTON_WIFI_SCAN);
                cancel(device, BRIGHTON_WIFI_ASSOCIATE);
                cancel(device, BRIGHTON_WIFI_POWER);
            }
            CFRelease(devices);
        }
    }
    pthread_mutex_lock(&request_lock);
    for (unsigned i = 0; i < sizeof watches / sizeof watches[0]; ++i) {
        if (watches[i].manager != manager) continue;
        wifi_watch removed = watches[i];
        memset(&watches[i], 0, sizeof watches[i]);
        pthread_mutex_unlock(&request_lock);
        CFRunLoopTimerInvalidate(removed.timer);
        CFRelease(removed.timer);
        CFRelease(removed.manager);
        return;
    }
    pthread_mutex_unlock(&request_lock);
}

void brighton_wifi_schedule(CFTypeRef manager, CFRunLoopRef run_loop, CFStringRef mode) {
    if (!manager || !run_loop || !mode || initialize() != 0) return;
    brighton_wifi_unschedule(manager);
    pthread_mutex_lock(&request_lock);
    wifi_watch *watch = NULL;
    for (unsigned i = 0; i < sizeof watches / sizeof watches[0]; ++i) if (!watches[i].manager) { watch = &watches[i]; break; }
    if (!watch) { pthread_mutex_unlock(&request_lock); syslog(LOG_ERR, "brighton wifi: client watch capacity exceeded"); return; }
    CFRunLoopTimerContext context = {0, watch, NULL, NULL, NULL};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 0.2, 0.2, 0, 0, state_changed, &context);
    if (!timer) { pthread_mutex_unlock(&request_lock); syslog(LOG_ERR, "brighton wifi: client timer allocation failed"); return; }
    watch->manager = CFRetain(manager);
    watch->timer = timer;
    CFRunLoopAddTimer(run_loop, timer, mode);
    pthread_mutex_unlock(&request_lock);
}
