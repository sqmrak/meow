#ifndef BRIGHTON_SESSION_H
#define BRIGHTON_SESSION_H

#include <stddef.h>
#include <stdint.h>
#include "brighton_gl_bridge.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
    BRIGHTON_SESSION_OK = 0,
    BRIGHTON_SESSION_ARGUMENT = -1,
    BRIGHTON_SESSION_STALE = -2,
    BRIGHTON_SESSION_STORAGE = -3,
    BRIGHTON_SESSION_CAPACITY = -4,
    BRIGHTON_SESSION_STATE = -5,
    BRIGHTON_SESSION_NETWORK = -6
};

/* install before creation, all nil removes the driver; calls run on the emulation thread
   the functions are the host half of the ios GL driver in app/native/brighton_ios_gl.h */
int32_t brighton_set_gl_backend(
    int32_t (*create)(uint32_t share, uint32_t *context),
    int32_t (*destroy)(uint32_t context),
    int32_t (*error)(uint32_t context, uint32_t error),
    int32_t (*arity)(uint32_t slot),
    int32_t (*string)(uint32_t context, uint32_t name, char *output, uint32_t capacity, uint32_t *length),
    brighton_gl_execute execute,
    int32_t (*image_bind)(uint32_t context, uint32_t key, uint32_t width, uint32_t height, uint32_t *created),
    int32_t (*image_upload)(uint32_t context, uint32_t key, const uint8_t *pixels, uint32_t stride,
        uint32_t width, uint32_t height, int32_t swap_red_blue),
    int32_t (*image_present)(uint32_t context, uint32_t key),
    int32_t (*drawable)(uint32_t context, uint32_t operation, uint32_t key, uint32_t width, uint32_t height),
    int32_t (*image_read)(uint32_t context, uint32_t key, uint8_t *pixels, uint32_t stride,
        uint32_t width, uint32_t height, int32_t format));

/* the developer option "collect data", install before creation: the engine then times translation and in place
   interpretation (a few percent of its speed), reports the processes the ios starts and keeps
   brighton_session_statistics current. without it those figures stay zero */
int32_t brighton_set_diagnostics(int32_t enabled);

/* work directory contains components, resources and cydia, output must not exist */
int32_t brighton_ios_prepare(const char *directory, size_t directory_length,
    char *error, size_t error_capacity);
enum {
    BRIGHTON_PREPARE_CYDIA = 1, BRIGHTON_PREPARE_CERTIFICATES = 2,
    BRIGHTON_PREPARE_NETWORK = 4, BRIGHTON_PREPARE_FAST_BOOT = 8,
    BRIGHTON_PREPARE_INTERFACE = 16, BRIGHTON_PREPARE_STATUS_NAME = 32,
    BRIGHTON_PREPARE_TRIM_ASSETS = 64
};
/* bit 128 asked for the host GL driver, which every disk uses now. it is accepted and ignored */
/* capacity is 1 to 16 GiB, aligned to MiB; unknown option bits are rejected.
   time_zone names an olson zone such as Europe/Moscow (at most 64 bytes, no terminator),
   empty keeps the firmware's zone, a name the ios does not have fails the preparation.
   utc_offset is the device's offset from UTC in seconds now: the firmware's zone data is from
   2013, and a zone that disagrees with it becomes the fixed Etc/GMT zone of that offset */
int32_t brighton_ios_prepare_with_options(const char *directory, size_t directory_length,
    uint64_t disk_bytes, uint32_t flags, const char *time_zone, size_t time_zone_length, int32_t utc_offset,
    char *error, size_t error_capacity);
/* device 0 is iPod4,1 (10B500), 1 is iPad1,1 (9B206), 2 is iPod3,1 (7C145) */
int32_t brighton_ios_prepare_for_device(const char *directory, size_t directory_length, int32_t device,
    uint64_t disk_bytes, uint32_t flags, const char *time_zone, size_t time_zone_length, int32_t utc_offset,
    char *error, size_t error_capacity);
/* stopped 10B500 ios, keeps the prior image at ios/disk.previous.hfs */
int32_t brighton_ios_resize(const char *directory, size_t directory_length,
    uint64_t disk_bytes, char *error, size_t error_capacity);

/* stopped ios only. writes apps.json and icon-N.png files into report_directory. the json object has the apps
   outside Apple's own (folder, name, id, version, protected, icon), the free bytes and the options
   hardware_graphics and status_bar_name. icons keep the compressed form ios ships them in */
int32_t brighton_disk_apps(const char *disk, size_t disk_length, const char *report_directory, size_t report_directory_length,
    char *error, size_t error_capacity);
/* stopped ios only. job is json {"operations": [...]} with install_ipa, remove_app, put, set_option and set_zone,
   see engine/session/BrightonDiskRuntime.swift. every edit is written or none is */
int32_t brighton_disk_apply(const char *disk, size_t disk_length, const char *job, size_t job_length,
    char *error, size_t error_capacity);

enum {
    BRIGHTON_IOS_RUNNING = 0,
    BRIGHTON_IOS_STOPPED = 1,
    BRIGHTON_IOS_SHUT_DOWN = 2,
    BRIGHTON_IOS_RESTARTING = 3,
    BRIGHTON_IOS_PANICKED = 4,
    BRIGHTON_IOS_HALTED = 5
};

/* paths are utf8 bytes without a terminator, at most 4096 bytes each
   default RAM is 256 MiB for iPod3,1 and 1024 MiB for the a4 devices
   one live session owns the shared dbt cache, zero means creation failed */
uint64_t brighton_session_create(const char *kernel, size_t kernel_length,
    const char *tree, size_t tree_length, const char *disk, size_t disk_length,
    int32_t persistent, char *error, size_t error_capacity);
/* ios RAM is 256, 512, 768 or 1024 MiB, includes kernel and display reservations
   iPod3,1 cannot map 1024 MiB at its 0xc0000000 kernel base */
uint64_t brighton_session_create_with_memory(const char *kernel, size_t kernel_length,
    const char *tree, size_t tree_length, const char *disk, size_t disk_length,
    int32_t persistent, uint32_t memory_mib, char *error, size_t error_capacity);
int32_t brighton_session_start(uint64_t token);
/* opens a host tcp port that reaches a tcp port of the ios, for ssh. it
   listens on loopback, or on every host interface with BRIGHTON_FORWARD_LAN.
   host_port 0 picks a free port. the port closes when the ios ends;
   BRIGHTON_SESSION_NETWORK carries the reason in error, for example a port in use */
enum { BRIGHTON_FORWARD_LAN = 1 };
int32_t brighton_session_forward(uint64_t token, uint32_t flags, uint16_t host_port,
    uint16_t ios_port, uint16_t *bound_port, char *error, size_t error_capacity);
/* turns the ios accelerometer, so iOS rotates its interface: quarter turns of the
   iPod counterclockwise from upright, 0 to 3. 1 puts its top at the left with Home on the right */
int32_t brighton_session_orientation(uint64_t token, int32_t turns);
/* the host's accelerometer in milli-g along the iPod's own axes, x right, y up the screen, z out of it,
   -1000 on y when it stands upright and still. each axis is within 8000. the ios picks its own
   interface orientation from it */
int32_t brighton_session_acceleration(uint64_t token, int32_t x, int32_t y, int32_t z);
/* display interrupts only, 15/30/60 Hz, preserves timer, audio and touch clocks */
int32_t brighton_session_set_frame_rate(uint64_t token, int32_t rate);
int32_t brighton_session_stop(uint64_t token);
/* a failed storage flush retains the token so the caller can retry */
int32_t brighton_session_destroy(uint64_t token);
int32_t brighton_session_snapshot(uint64_t token, int32_t *state,
    uint64_t *retired, uint64_t *virtual_time, int32_t *jit);
/* portrait panel size in pixels, outputs are zero on failure */
int32_t brighton_session_display_size(uint64_t token, int32_t *width, int32_t *height);
/* tightly packed bgra8 at the session's display size, capacity must hold a whole frame */
int32_t brighton_session_frame(uint64_t token, uint8_t *pixels, size_t capacity);
/* 1 while the panel shows the boot screen, before the ios system
   presents a surface of its own; 0 otherwise */
int32_t brighton_session_boot_screen(uint64_t token, int32_t *showing);
/* 0 once the ios turned the panel off, the last frame must then not stay on the display */
int32_t brighton_session_panel_lit(uint64_t token, int32_t *lit);
/* kinds 0/1/2: touch begin/move/end, 3/4/5/6: home/power/volume up/down */
int32_t brighton_session_input(uint64_t token, int32_t kind, int32_t touch_id,
    double x, double y, int32_t pressed);
/* the counters of the engine and its gl hooks, published every 100 ms by the emulation thread. the list is
   self describing, see brighton_session_statistic_names: a new counter needs no change here. values holds at most
   capacity of them, count how many there are */
int32_t brighton_session_statistics(uint64_t token, uint64_t *values, size_t capacity, size_t *count);
/* one "name<TAB>1 for a level, 0 for a total" line per counter in the order of the values, nul terminated.
   BRIGHTON_SESSION_CAPACITY when capacity is too small, length then holds the size needed */
int32_t brighton_session_statistic_names(uint64_t token, char *names, size_t capacity, size_t *length);
/* text tables of the engine for the report, nul terminated: a line "## title" and then one row per line, for each table.
   made every 30 s and when the run ends, empty before the first. needs brighton_set_diagnostics and measuring on.
   BRIGHTON_SESSION_CAPACITY when capacity is too small, length then holds the size needed */
int32_t brighton_session_tables(uint64_t token, char *text, size_t capacity, size_t *length);
/* process launches seen by the kernel, drained in bounded nul-terminated chunks like the messages: lines of
   ios seconds, a tab, exec or spawn, a tab and the program path. needs brighton_set_diagnostics */
int32_t brighton_session_launches(uint64_t token, char *lines, size_t capacity);
/* drains kernel messages in bounded nul-terminated chunks, empty means no new data */
int32_t brighton_session_messages(uint64_t token, char *messages, size_t capacity);
/* one event per call: count -1 means empty, 0 cancels, 1..32 waveform entries */
int32_t brighton_session_vibration(uint64_t token, uint32_t *durations,
    uint32_t *amplitudes, size_t capacity, int32_t *count);
/* stereo float PCM, capacity 2..8192 even samples; reports overflow explicitly */
int32_t brighton_session_audio(uint64_t token, float *samples, size_t capacity,
    uint32_t *rate, int32_t *count, uint64_t *dropped);
/* waits up to 250 ms, 1 means stereo samples are queued, 0 means timeout */
int32_t brighton_session_wait_audio(uint64_t token, int32_t milliseconds);
int32_t brighton_session_error(uint64_t token, char *error, size_t capacity);

int32_t brighton_ios_wifi_install(const char *disk, size_t disk_length,
    const uint8_t *daemon, size_t daemon_length, const uint8_t *driver, size_t driver_length,
    char *error, size_t capacity);
/* stages Cydia on a stopped ipad disk: `stage` is the folder with manifest.json and the blobs of the apk's cydia/ resources */
int32_t brighton_ios_cydia_install(const char *disk, size_t disk_length, const char *stage, size_t stage_length,
    char *error, size_t capacity);
int32_t brighton_session_wifi_request(uint64_t token, uint8_t *bytes, size_t capacity);
int32_t brighton_session_wifi_reply(uint64_t token, const uint8_t *bytes, size_t length);

#ifdef __cplusplus
}
#endif

#endif
