#ifndef BRIGHTON_WIFI_H
#define BRIGHTON_WIFI_H

#include <stdint.h>

/* fixed little-endian messages shared by armv7 ios and the arm64 host */
#define BRIGHTON_WIFI_VERSION 1u
#define BRIGHTON_WIFI_IOCTL 0xC000B701u
#define BRIGHTON_WIFI_MAX_NETWORKS 32u
#define BRIGHTON_WIFI_STATE 1u
#define BRIGHTON_WIFI_SCAN 2u
#define BRIGHTON_WIFI_ASSOCIATE 3u
#define BRIGHTON_WIFI_POLL 4u
#define BRIGHTON_WIFI_CANCEL 5u
#define BRIGHTON_WIFI_POWER 6u
#define BRIGHTON_WIFI_PENDING 1
#define BRIGHTON_WIFI_POWERED 1u
#define BRIGHTON_WIFI_CONNECTED 2u
#define BRIGHTON_WIFI_OPEN 0u
#define BRIGHTON_WIFI_WPA2 1u
#define BRIGHTON_WIFI_WPA3 2u
#define BRIGHTON_WIFI_UNSUPPORTED 3u

typedef struct {
    uint32_t security;
    int32_t rssi;
    uint32_t frequency;
    uint32_t ssid_length;
    uint8_t ssid[32];
    char bssid[20];
} brighton_wifi_network;

typedef struct {
    uint32_t version;
    uint32_t operation;
    uint32_t identity;
    int32_t status;
    uint32_t flags;
    uint32_t count;
    uint32_t password_length;
    uint32_t reserved;
    uint8_t password[64];
    brighton_wifi_network networks[BRIGHTON_WIFI_MAX_NETWORKS];
} brighton_wifi_message;

#define BRIGHTON_WIFI_MESSAGE_SIZE 2272u
typedef char brighton_wifi_size_check[sizeof(brighton_wifi_message) == BRIGHTON_WIFI_MESSAGE_SIZE ? 1 : -1];

#endif
