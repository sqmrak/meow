#include "brighton_session.h"
#include "brighton_wifi.h"

#include <stdio.h>
#include <string.h>

static int expect(int actual, int expected, const char *operation) {
    if (actual == expected) return 0;
    fprintf(stderr, "%s: got %d, expected %d\n", operation, actual, expected);
    return 1;
}

int main(void) {
    int failed = 0;
    int32_t width = 99, height = 99;
    failed |= expect(brighton_session_display_size(0, &width, &height), BRIGHTON_SESSION_STALE, "display size token");
    if (width != 0 || height != 0) failed = 1;
    width = 99;
    failed |= expect(brighton_session_display_size(0, &width, NULL), BRIGHTON_SESSION_ARGUMENT, "display size output");
    if (width != 0) failed = 1;
    failed |= expect(brighton_session_set_frame_rate(0, 30), BRIGHTON_SESSION_STALE, "frame rate token");
    failed |= expect(brighton_session_set_frame_rate(0, 31), BRIGHTON_SESSION_ARGUMENT, "invalid frame rate");
    failed |= expect(brighton_session_wait_audio(0, 0), BRIGHTON_SESSION_STALE, "audio wait token");
    failed |= expect(brighton_session_wait_audio(0, -1), BRIGHTON_SESSION_ARGUMENT, "audio wait negative");
    failed |= expect(brighton_session_wait_audio(0, 251), BRIGHTON_SESSION_ARGUMENT, "audio wait maximum");
    char error[128];
    memset(error, 'x', sizeof(error));
    failed |= expect(brighton_ios_prepare_for_device(NULL, 0, INT32_MAX, 1ULL << 30, 0, NULL, 0, 0, error, sizeof(error)),
        BRIGHTON_SESSION_ARGUMENT, "unknown preparation device");
    if (!strstr(error, "unknown ios device")) failed = 1;
    failed |= expect(brighton_ios_prepare(NULL, 0, error, sizeof(error)), BRIGHTON_SESSION_STORAGE, "prepare path");
    if (!error[0] || !memchr(error, '\0', sizeof(error))) failed = 1;
    failed |= expect(brighton_ios_prepare(NULL, 0, NULL, 0), BRIGHTON_SESSION_ARGUMENT, "prepare error buffer");
    uint64_t token = brighton_session_create(NULL, 0, NULL, 0, NULL, 0, 0, error, sizeof(error));
    if (token != 0 || error[0] == '\0' || !memchr(error, '\0', sizeof(error))) {
        fprintf(stderr, "invalid paths did not return a terminated error\n");
        failed = 1;
    }
    failed |= expect(brighton_session_start(0), BRIGHTON_SESSION_STALE, "start");
    token = brighton_session_create_with_memory(NULL, 0, NULL, 0, NULL, 0, 0, UINT32_MAX, error, sizeof(error));
    if (token != 0 || !strstr(error, "ios RAM") || !memchr(error, '\0', sizeof(error))) {
        fprintf(stderr, "invalid memory size did not return a terminated error\n");
        failed = 1;
    }
    failed |= expect(brighton_session_stop(0), BRIGHTON_SESSION_STALE, "stop");
    failed |= expect(brighton_session_destroy(0), BRIGHTON_SESSION_STALE, "destroy");
    int32_t state = -1, jit = -1;
    uint64_t retired = 99, time = 99;
    failed |= expect(brighton_session_snapshot(0, &state, &retired, &time, &jit), BRIGHTON_SESSION_STALE, "snapshot");
    if (state != BRIGHTON_IOS_STOPPED || jit != 0 || retired != 0 || time != 0) {
        fprintf(stderr, "stale snapshot did not initialize outputs\n");
        failed = 1;
    }
    int32_t showing = 99;
    failed |= expect(brighton_session_boot_screen(0, &showing), BRIGHTON_SESSION_STALE, "boot screen");
    if (showing != 0) failed = 1;
    failed |= expect(brighton_session_boot_screen(0, NULL), BRIGHTON_SESSION_ARGUMENT, "boot screen output");
    int32_t lit = 99;
    failed |= expect(brighton_session_panel_lit(0, &lit), BRIGHTON_SESSION_STALE, "panel lit");
    if (lit != 1) failed = 1;
    failed |= expect(brighton_session_panel_lit(0, NULL), BRIGHTON_SESSION_ARGUMENT, "panel lit output");
    uint8_t pixels[2] = {0xAB, 0xCD};
    failed |= expect(brighton_session_frame(0, pixels, sizeof(pixels)), BRIGHTON_SESSION_CAPACITY, "frame");
    if (pixels[0] != 0xAB || pixels[1] != 0xCD) failed = 1;
    failed |= expect(brighton_session_input(0, 3, 0, 0, 0, 1), BRIGHTON_SESSION_STALE, "input");
    failed |= expect(brighton_session_error(0, error, sizeof(error)), BRIGHTON_SESSION_STALE, "error");
    failed |= expect(brighton_session_messages(0, error, sizeof(error)), BRIGHTON_SESSION_STALE, "messages");
    if (error[0] != '\0') failed = 1;
    failed |= expect(brighton_session_messages(0, error, 1), BRIGHTON_SESSION_ARGUMENT, "message capacity");
    failed |= expect(brighton_session_orientation(0, 0), BRIGHTON_SESSION_STALE, "orientation token");
    failed |= expect(brighton_session_orientation(0, 4), BRIGHTON_SESSION_ARGUMENT, "orientation range");
    failed |= expect(brighton_session_orientation(0, -1), BRIGHTON_SESSION_ARGUMENT, "orientation negative");
    failed |= expect(brighton_session_acceleration(0, 0, -1000, 0), BRIGHTON_SESSION_STALE, "acceleration token");
    failed |= expect(brighton_session_acceleration(0, 8001, 0, 0), BRIGHTON_SESSION_ARGUMENT, "acceleration range");
    failed |= expect(brighton_session_acceleration(0, 0, -8001, 0), BRIGHTON_SESSION_ARGUMENT, "acceleration negative range");
    uint16_t bound = 99;
    failed |= expect(brighton_session_forward(0, 0, 0, 22, &bound, error, sizeof(error)), BRIGHTON_SESSION_STALE, "forward token");
    if (bound != 0) failed = 1;
    failed |= expect(brighton_session_forward(0, 2, 0, 22, &bound, error, sizeof(error)), BRIGHTON_SESSION_ARGUMENT, "forward flags");
    failed |= expect(brighton_session_forward(0, 0, 0, 0, &bound, error, sizeof(error)), BRIGHTON_SESSION_ARGUMENT, "forward ios port");
    failed |= expect(brighton_session_forward(0, 0, 0, 22, NULL, error, sizeof(error)), BRIGHTON_SESSION_ARGUMENT, "forward output");
    uint8_t wifi[sizeof(brighton_wifi_message)] = {0};
    failed |= expect(brighton_session_wifi_request(0, NULL, sizeof(wifi)), BRIGHTON_SESSION_ARGUMENT, "wifi request output");
    failed |= expect(brighton_session_wifi_request(0, wifi, sizeof(wifi) - 1), BRIGHTON_SESSION_ARGUMENT, "wifi request capacity");
    failed |= expect(brighton_session_wifi_request(0, wifi, sizeof(wifi)), BRIGHTON_SESSION_STALE, "wifi request token");
    failed |= expect(brighton_session_wifi_reply(0, NULL, sizeof(wifi)), BRIGHTON_SESSION_ARGUMENT, "wifi reply input");
    failed |= expect(brighton_session_wifi_reply(0, wifi, sizeof(wifi) + 1), BRIGHTON_SESSION_ARGUMENT, "wifi reply length");
    failed |= expect(brighton_session_wifi_reply(0, wifi, sizeof(wifi)), BRIGHTON_SESSION_STALE, "wifi reply token");
    failed |= expect(brighton_ios_wifi_install(NULL, 0, NULL, 0, NULL, 0, error, sizeof(error)), BRIGHTON_SESSION_ARGUMENT, "wifi install inputs");
    if (!failed) puts("session c abi passed");
    return failed;
}
