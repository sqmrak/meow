#include <jni.h>
#include <stdlib.h>
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "brighton_session.h"
#include "brighton_wifi.h"
#include "brighton_gpu.h"
#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include "brighton_performance.h"

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    (void)reserved;
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    brighton_performance_install(vm, env);
    if (brighton_set_gl_backend(brighton_ios_gl_create, brighton_ios_gl_destroy, brighton_ios_gl_error,
        brighton_ios_gl_arity, brighton_ios_gl_string, brighton_ios_gl_execute, brighton_ios_gl_image_bind,
        brighton_ios_gl_image_upload, brighton_ios_gl_image_present, brighton_ios_gl_drawable, brighton_ios_gl_image_read) != 0) return JNI_ERR;
    return JNI_VERSION_1_6;
}


JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_prepare(JNIEnv *env, jclass type,
    jbyteArray directory, jbyteArray error) {
    (void)type;
    if (!directory || !error) return BRIGHTON_SESSION_ARGUMENT;
    jsize length = (*env)->GetArrayLength(env, directory);
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (length < 1 || length > 4096 || capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char path[4096], message[4096] = {0};
    (*env)->GetByteArrayRegion(env, directory, 0, length, (jbyte *)path);
    if ((*env)->ExceptionCheck(env)) return BRIGHTON_SESSION_ARGUMENT;
    int result = brighton_ios_prepare(path, (size_t)length, message, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

static jint ios_disk_operation(JNIEnv *env, jbyteArray directory, jlong disk_bytes,
    jint flags, jbyteArray time_zone, jint utc_offset, jbyteArray error, int resize, int device) {
    if (!directory || !error || disk_bytes < 0) return BRIGHTON_SESSION_ARGUMENT;
    jsize length = (*env)->GetArrayLength(env, directory), capacity = (*env)->GetArrayLength(env, error);
    if (length < 1 || length > 4096 || capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char path[4096], message[4096] = {0}, zone[64];
    jsize zone_length = time_zone ? (*env)->GetArrayLength(env, time_zone) : 0;
    if (zone_length < 0 || zone_length > (jsize)sizeof(zone)) return BRIGHTON_SESSION_ARGUMENT;
    (*env)->GetByteArrayRegion(env, directory, 0, length, (jbyte *)path);
    if ((*env)->ExceptionCheck(env)) return BRIGHTON_SESSION_ARGUMENT;
    if (zone_length) {
        (*env)->GetByteArrayRegion(env, time_zone, 0, zone_length, (jbyte *)zone);
        if ((*env)->ExceptionCheck(env)) return BRIGHTON_SESSION_ARGUMENT;
    }
    int result = resize ? brighton_ios_resize(path, (size_t)length, (uint64_t)disk_bytes, message, (size_t)capacity)
        : brighton_ios_prepare_for_device(path, (size_t)length, device, (uint64_t)disk_bytes, (uint32_t)flags,
            zone, (size_t)zone_length, (int32_t)utc_offset, message, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_prepareOptions(JNIEnv *env, jclass type,
    jbyteArray directory, jlong disk_bytes, jint flags, jbyteArray time_zone, jint utc_offset, jbyteArray error) {
    (void)type;
    return ios_disk_operation(env, directory, disk_bytes, flags, time_zone, utc_offset, error, 0, 0);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_prepareDevice(JNIEnv *env, jclass type,
    jbyteArray directory, jint device, jlong disk_bytes, jint flags, jbyteArray time_zone, jint utc_offset, jbyteArray error) {
    (void)type;
    return ios_disk_operation(env, directory, disk_bytes, flags, time_zone, utc_offset, error, 0, device);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_displaySize(JNIEnv *env, jclass type, jlong token, jintArray size) {
    (void)type;
    if (!size || (*env)->GetArrayLength(env, size) != 2) return BRIGHTON_SESSION_ARGUMENT;
    int32_t width = 0, height = 0;
    int status = brighton_session_display_size((uint64_t)token, &width, &height);
    jint values[2] = {width, height};
    (*env)->SetIntArrayRegion(env, size, 0, 2, values);
    return status;
}

/* a disk edit of the stopped ios: the apps listing and a json job, see brighton_session.h */
JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_diskApps(JNIEnv *env, jclass type,
    jbyteArray disk, jbyteArray report, jbyteArray error) {
    (void)type;
    if (!disk || !report || !error) return BRIGHTON_SESSION_ARGUMENT;
    jsize disk_length = (*env)->GetArrayLength(env, disk), report_length = (*env)->GetArrayLength(env, report);
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (disk_length < 1 || disk_length > 4096 || report_length < 1 || report_length > 4096 || capacity < 2 || capacity > 4096)
        return BRIGHTON_SESSION_ARGUMENT;
    char disk_path[4096], report_path[4096], message[4096] = {0};
    (*env)->GetByteArrayRegion(env, disk, 0, disk_length, (jbyte *)disk_path);
    (*env)->GetByteArrayRegion(env, report, 0, report_length, (jbyte *)report_path);
    if ((*env)->ExceptionCheck(env)) return BRIGHTON_SESSION_ARGUMENT;
    int result = brighton_disk_apps(disk_path, (size_t)disk_length, report_path, (size_t)report_length, message, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_diskApply(JNIEnv *env, jclass type,
    jbyteArray disk, jbyteArray job, jbyteArray error) {
    (void)type;
    if (!disk || !job || !error) return BRIGHTON_SESSION_ARGUMENT;
    jsize disk_length = (*env)->GetArrayLength(env, disk), job_length = (*env)->GetArrayLength(env, job);
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (disk_length < 1 || disk_length > 4096 || job_length < 1 || job_length > (256 << 10) || capacity < 2 || capacity > 4096)
        return BRIGHTON_SESSION_ARGUMENT;
    char disk_path[4096], message[4096] = {0};
    char *job_text = malloc((size_t)job_length);
    if (!job_text) return BRIGHTON_SESSION_CAPACITY;
    (*env)->GetByteArrayRegion(env, disk, 0, disk_length, (jbyte *)disk_path);
    (*env)->GetByteArrayRegion(env, job, 0, job_length, (jbyte *)job_text);
    int result = (*env)->ExceptionCheck(env) ? BRIGHTON_SESSION_ARGUMENT
        : brighton_disk_apply(disk_path, (size_t)disk_length, job_text, (size_t)job_length, message, (size_t)capacity);
    free(job_text);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_resize(JNIEnv *env, jclass type,
    jbyteArray directory, jlong disk_bytes, jbyteArray error) {
    (void)type;
    return ios_disk_operation(env, directory, disk_bytes, 0, NULL, 0, error, 1, 0);
}

JNIEXPORT jlong JNICALL Java_dev_brighton_BrightonNative_create(JNIEnv *env, jclass type,
    jbyteArray kernel, jbyteArray tree, jbyteArray disk, jint memory_mib, jbyteArray error) {
    (void)type;
    if (!kernel || !tree || !disk || !error) return 0;
    jbyteArray paths[3] = {kernel, tree, disk};
    jsize lengths[3] = {0};
    char copies[3][4096];
    char message[4096] = {0};
    uint64_t token = 0;
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (capacity < 1 || capacity > 4096) return 0;
    for (int i = 0; i < 3; i++) {
        lengths[i] = (*env)->GetArrayLength(env, paths[i]);
        if (lengths[i] < 1 || lengths[i] > 4096) {
            snprintf(message, sizeof(message), "invalid ios path length");
            goto finish;
        }
        (*env)->GetByteArrayRegion(env, paths[i], 0, lengths[i], (jbyte *)copies[i]);
        if ((*env)->ExceptionCheck(env)) return 0;
    }
    token = brighton_session_create_with_memory(copies[0], (size_t)lengths[0], copies[1], (size_t)lengths[1],
        copies[2], (size_t)lengths[2], 1, (uint32_t)memory_mib, message, (size_t)capacity);
finish:
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return (jlong)token;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_start(JNIEnv *env, jclass type, jlong token) {
    (void)env; (void)type;
    return brighton_session_start((uint64_t)token);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_forward(JNIEnv *env, jclass type, jlong token,
    jint flags, jint host_port, jint ios_port, jintArray bound, jbyteArray error) {
    (void)type;
    if (!bound || !error || (*env)->GetArrayLength(env, bound) != 1 || host_port < 0 || host_port > 65535 ||
        ios_port < 1 || ios_port > 65535 || flags < 0) return BRIGHTON_SESSION_ARGUMENT;
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char message[4096] = {0};
    uint16_t port = 0;
    int result = brighton_session_forward((uint64_t)token, (uint32_t)flags, (uint16_t)host_port, (uint16_t)ios_port,
        &port, message, (size_t)capacity);
    jint value = port;
    (*env)->SetIntArrayRegion(env, bound, 0, 1, &value);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_orientation(JNIEnv *env, jclass type, jlong token, jint turns) {
    (void)env; (void)type;
    return brighton_session_orientation((uint64_t)token, turns);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_acceleration(JNIEnv *env, jclass type, jlong token, jint x, jint y, jint z) {
    (void)env; (void)type;
    return brighton_session_acceleration((uint64_t)token, x, y, z);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_frameRate(JNIEnv *env, jclass type, jlong token, jint rate) {
    (void)env; (void)type;
    return brighton_session_set_frame_rate((uint64_t)token, rate);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_destroy(JNIEnv *env, jclass type, jlong token) {
    (void)env; (void)type;
    return brighton_session_destroy((uint64_t)token);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_snapshot(JNIEnv *env, jclass type,
    jlong token, jlongArray values) {
    (void)type;
    if (!values || (*env)->GetArrayLength(env, values) != 4) return BRIGHTON_SESSION_ARGUMENT;
    int32_t state = BRIGHTON_IOS_STOPPED, jit = 0;
    uint64_t retired = 0, time = 0;
    int status = brighton_session_snapshot((uint64_t)token, &state, &retired, &time, &jit);
    jlong result[4] = {state, (jlong)retired, (jlong)time, jit};
    (*env)->SetLongArrayRegion(env, values, 0, 4, result);
    return status;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_error(JNIEnv *env, jclass type,
    jlong token, jbyteArray error) {
    (void)type;
    if (!error) return BRIGHTON_SESSION_ARGUMENT;
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (capacity < 1 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char message[4096] = {0};
    int status = brighton_session_error((uint64_t)token, message, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return status;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_messages(JNIEnv *env, jclass type,
    jlong token, jbyteArray error) {
    (void)type;
    if (!error) return BRIGHTON_SESSION_ARGUMENT;
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char message[4096] = {0};
    int status = brighton_session_messages((uint64_t)token, message, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return status;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_input(JNIEnv *env, jclass type,
    jlong token, jint kind, jint id, jdouble x, jdouble y, jint pressed) {
    (void)env; (void)type;
    return brighton_session_input((uint64_t)token, kind, id, x, y, pressed);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_vibration(JNIEnv *env, jclass type,
    jlong token, jlongArray durations, jintArray amplitudes) {
    (void)type;
    if (!durations || !amplitudes || (*env)->GetArrayLength(env, durations) != 32
        || (*env)->GetArrayLength(env, amplitudes) != 32) return -10;
    uint32_t times[32] = {0}, levels[32] = {0};
    int32_t count = -1;
    int status = brighton_session_vibration((uint64_t)token, times, levels, 32, &count);
    if (status != BRIGHTON_SESSION_OK) return status - 10;
    if (count > 0) {
        jlong output_times[32];
        jint output_levels[32];
        for (int i = 0; i < count; i++) { output_times[i] = times[i]; output_levels[i] = (jint)levels[i]; }
        (*env)->SetLongArrayRegion(env, durations, 0, count, output_times);
        (*env)->SetIntArrayRegion(env, amplitudes, 0, count, output_levels);
    }
    return count;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_audio(JNIEnv *env, jclass type,
    jlong token, jobject samples, jlongArray values) {
    (void)type;
    if (!samples || !values || (*env)->GetArrayLength(env, values) != 3) return BRIGHTON_SESSION_ARGUMENT;
    float *buffer = (*env)->GetDirectBufferAddress(env, samples);
    jlong bytes = (*env)->GetDirectBufferCapacity(env, samples);
    if (!buffer || bytes != 8192 * (jlong)sizeof(float)) return BRIGHTON_SESSION_ARGUMENT;
    uint32_t rate = 0;
    int32_t count = 0;
    uint64_t dropped = 0;
    int status = brighton_session_audio((uint64_t)token, buffer, 8192, &rate, &count, &dropped);
    jlong result[3] = {rate, count, (jlong)dropped};
    (*env)->SetLongArrayRegion(env, values, 0, 3, result);
    return status;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_render(JNIEnv *env, jclass type,
    jlong token, jobject surface, jobject frame, jint turns) {
    (void)type;
    if (!surface || !frame) return BRIGHTON_SESSION_ARGUMENT;
    uint8_t *pixels = (*env)->GetDirectBufferAddress(env, frame);
    jlong capacity = (*env)->GetDirectBufferCapacity(env, frame);
    int32_t width = 0, height = 0;
    int size_status = brighton_session_display_size((uint64_t)token, &width, &height);
    if (size_status != BRIGHTON_SESSION_OK) return size_status;
    if (!brighton_gpu_panel_supported(width, height)) return BRIGHTON_SESSION_ARGUMENT;
    size_t frame_bytes = (size_t)width * height * 4;
    if (!pixels || capacity < (jlong)frame_bytes) return BRIGHTON_SESSION_CAPACITY;
    int32_t lit = 1;
    int status = brighton_session_panel_lit((uint64_t)token, &lit);
    if (status != BRIGHTON_SESSION_OK) return status;
    brighton_ios_gl_panel_lit(lit);
    if (brighton_ios_gl_has_frame() && lit) pixels = NULL;
    else if (brighton_ios_gl_has_frame()) {
        /* a blanked panel is still lit for the scanout, which would show the boot logo */
        memset(pixels, 0, frame_bytes);
    } else {
        int status = brighton_session_frame((uint64_t)token, pixels, frame_bytes);
        if (status != BRIGHTON_SESSION_OK) return status;
    }
    ANativeWindow *window = ANativeWindow_fromSurface(env, surface);
    if (!window) return -6;
    return brighton_gpu_draw_panel(window, pixels, turns, width, height);
}

JNIEXPORT void JNICALL Java_dev_brighton_BrightonNative_setDumpDirectory(JNIEnv *env, jclass type, jstring directory) {
    (void)type;
    const char *path = directory ? (*env)->GetStringUTFChars(env, directory, NULL) : NULL;
    brighton_gpu_set_dump_directory(path);
    if (path) (*env)->ReleaseStringUTFChars(env, directory, path);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_releaseDisplay(JNIEnv *env, jclass type) {
    (void)env; (void)type;
    return brighton_gpu_release();
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_waitAudio(JNIEnv *env, jclass type,
    jlong token, jint milliseconds) {
    (void)env; (void)type;
    return brighton_session_wait_audio((uint64_t)token, milliseconds);
}

JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_renderer(JNIEnv *env, jclass type) {
    (void)type;
    const char *name = brighton_gpu_renderer();
    return name ? (*env)->NewStringUTF(env, name) : NULL;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_bootScreen(JNIEnv *env, jclass type, jlong token) {
    (void)env; (void)type;
    int32_t showing = 0;
    int status = brighton_session_boot_screen((uint64_t)token, &showing);
    return status == BRIGHTON_SESSION_OK ? showing : status;
}

/* developer data collection: the engine and the gl driver count and time what they normally skip */
JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_setDiagnostics(JNIEnv *env, jclass type, jboolean enabled) {
    (void)env; (void)type;
    int32_t status = brighton_set_diagnostics(enabled ? 1 : 0);
    if (status != BRIGHTON_SESSION_OK) return status;
    brighton_stats_enable(enabled ? 1 : 0);
    return BRIGHTON_SESSION_OK;
}

#define STATISTICS_CAPACITY 256

/* the engine's counters; the return value is how many exist, a negative status on failure */
JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_engineStatistics(JNIEnv *env, jclass type,
    jlong token, jlongArray values) {
    (void)type;
    if (!values || (*env)->GetArrayLength(env, values) != STATISTICS_CAPACITY) return BRIGHTON_SESSION_ARGUMENT;
    uint64_t raw[STATISTICS_CAPACITY] = {0};
    size_t count = 0;
    int status = brighton_session_statistics((uint64_t)token, raw, STATISTICS_CAPACITY, &count);
    if (status != BRIGHTON_SESSION_OK) return status;
    if (count > STATISTICS_CAPACITY) count = STATISTICS_CAPACITY;
    jlong copy[STATISTICS_CAPACITY];
    for (size_t index = 0; index < STATISTICS_CAPACITY; index++) copy[index] = index < count ? (jlong)raw[index] : 0;
    (*env)->SetLongArrayRegion(env, values, 0, STATISTICS_CAPACITY, copy);
    return (jint)count;
}

/* "name<TAB>level" lines of the engine's counters, null when there are none yet */
JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_engineStatisticNames(JNIEnv *env, jclass type, jlong token) {
    (void)type;
    char names[8192];
    size_t length = 0;
    if (brighton_session_statistic_names((uint64_t)token, names, sizeof(names), &length) != BRIGHTON_SESSION_OK || length == 0) return NULL;
    return (*env)->NewStringUTF(env, names);
}

/* the engine's text tables, null when there are none yet */
JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_engineTables(JNIEnv *env, jclass type, jlong token) {
    (void)type;
    char text[32768];
    size_t length = 0;
    if (brighton_session_tables((uint64_t)token, text, sizeof(text), &length) != BRIGHTON_SESSION_OK || length == 0) return NULL;
    return (*env)->NewStringUTF(env, text);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_launches(JNIEnv *env, jclass type,
    jlong token, jbyteArray lines) {
    (void)type;
    if (!lines) return BRIGHTON_SESSION_ARGUMENT;
    jsize capacity = (*env)->GetArrayLength(env, lines);
    if (capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char text[4096] = {0};
    int status = brighton_session_launches((uint64_t)token, text, (size_t)capacity);
    (*env)->SetByteArrayRegion(env, lines, 0, capacity, (const jbyte *)text);
    return status;
}

/* the gl driver's and display's counters; the return value is how many there are */
JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_glStatistics(JNIEnv *env, jclass type, jlongArray values) {
    (void)type;
    if (!values || (*env)->GetArrayLength(env, values) != STATISTICS_CAPACITY) return BRIGHTON_SESSION_ARGUMENT;
    uint64_t raw[STATISTICS_CAPACITY] = {0};
    size_t count = brighton_stats_read(raw, STATISTICS_CAPACITY);
    jlong copy[STATISTICS_CAPACITY];
    for (size_t index = 0; index < STATISTICS_CAPACITY; index++) copy[index] = index < count ? (jlong)raw[index] : 0;
    (*env)->SetLongArrayRegion(env, values, 0, STATISTICS_CAPACITY, copy);
    return (jint)count;
}

/* "name<TAB>level" lines of the gl driver's and display's counters */
JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_glStatisticNames(JNIEnv *env, jclass type) {
    (void)type;
    char names[4096];
    size_t used = 0;
    for (size_t index = 0; index < brighton_stats_count(); index++) {
        int written = snprintf(names + used, sizeof(names) - used, "%s\t%d\n", brighton_stats_name(index), brighton_stats_level(index));
        if (written < 0 || (size_t)written >= sizeof(names) - used) return NULL;
        used += (size_t)written;
    }
    return (*env)->NewStringUTF(env, names);
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_glSlots(JNIEnv *env, jclass type,
    jlongArray calls, jlongArray nanoseconds, jlongArray failed, jintArray results) {
    (void)type;
    if (!calls || !nanoseconds || !failed || !results || (*env)->GetArrayLength(env, calls) != BRIGHTON_STATS_SLOTS
        || (*env)->GetArrayLength(env, nanoseconds) != BRIGHTON_STATS_SLOTS || (*env)->GetArrayLength(env, failed) != BRIGHTON_STATS_SLOTS
        || (*env)->GetArrayLength(env, results) != BRIGHTON_STATS_SLOTS) return BRIGHTON_SESSION_ARGUMENT;
    uint64_t call_counts[BRIGHTON_STATS_SLOTS], times[BRIGHTON_STATS_SLOTS], failures[BRIGHTON_STATS_SLOTS];
    int32_t last[BRIGHTON_STATS_SLOTS];
    brighton_stats_read_slots(call_counts, times, failures, last);
    jlong a[BRIGHTON_STATS_SLOTS], b[BRIGHTON_STATS_SLOTS], c[BRIGHTON_STATS_SLOTS];
    jint d[BRIGHTON_STATS_SLOTS];
    for (int slot = 0; slot < BRIGHTON_STATS_SLOTS; slot++) {
        a[slot] = (jlong)call_counts[slot];
        b[slot] = (jlong)times[slot];
        c[slot] = (jlong)failures[slot];
        d[slot] = last[slot];
    }
    (*env)->SetLongArrayRegion(env, calls, 0, BRIGHTON_STATS_SLOTS, a);
    (*env)->SetLongArrayRegion(env, nanoseconds, 0, BRIGHTON_STATS_SLOTS, b);
    (*env)->SetLongArrayRegion(env, failed, 0, BRIGHTON_STATS_SLOTS, c);
    (*env)->SetIntArrayRegion(env, results, 0, BRIGHTON_STATS_SLOTS, d);
    return BRIGHTON_SESSION_OK;
}

/* the first failing calls with their arguments as text rows, null when none failed */
JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_glFailureTable(JNIEnv *env, jclass type) {
    (void)type;
    char text[8192];
    if (brighton_stats_failure_table(text, sizeof(text)) == 0) return NULL;
    return (*env)->NewStringUTF(env, text);
}

JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_glSlotName(JNIEnv *env, jclass type, jint slot) {
    (void)type;
    const char *name = slot >= 0 ? brighton_stats_slot_name((uint32_t)slot) : NULL;
    return name ? (*env)->NewStringUTF(env, name) : NULL;
}

JNIEXPORT jstring JNICALL Java_dev_brighton_BrightonNative_gpuInfo(JNIEnv *env, jclass type) {
    (void)type;
    const char *info = brighton_gpu_info();
    return info ? (*env)->NewStringUTF(env, info) : NULL;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_wifiRequest(JNIEnv *env, jclass type, jlong token, jbyteArray bytes) {
    (void)type;
    if (!bytes || (*env)->GetArrayLength(env, bytes) != (jsize)sizeof(brighton_wifi_message)) return BRIGHTON_SESSION_ARGUMENT;
    uint8_t message[sizeof(brighton_wifi_message)] = {0};
    int result = brighton_session_wifi_request((uint64_t)token, message, sizeof message);
    if (result > 0) (*env)->SetByteArrayRegion(env, bytes, 0, sizeof message, (const jbyte *)message);
    memset(message, 0, sizeof message);
    return result;
}
JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_wifiReply(JNIEnv *env, jclass type, jlong token, jbyteArray bytes) {
    (void)type;
    if (!bytes || (*env)->GetArrayLength(env, bytes) != (jsize)sizeof(brighton_wifi_message)) return BRIGHTON_SESSION_ARGUMENT;
    uint8_t message[sizeof(brighton_wifi_message)];
    (*env)->GetByteArrayRegion(env, bytes, 0, sizeof message, (jbyte *)message);
    int result = (*env)->ExceptionCheck(env) ? BRIGHTON_SESSION_ARGUMENT : brighton_session_wifi_reply((uint64_t)token, message, sizeof message);
    memset(message, 0, sizeof message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_cydiaInstall(JNIEnv *env, jclass type,
    jbyteArray disk, jbyteArray stage, jbyteArray error) {
    (void)type;
    if (!disk || !stage || !error) return BRIGHTON_SESSION_ARGUMENT;
    jsize disk_length = (*env)->GetArrayLength(env, disk), stage_length = (*env)->GetArrayLength(env, stage);
    jsize capacity = (*env)->GetArrayLength(env, error);
    if (disk_length < 1 || disk_length > 4096 || stage_length < 1 || stage_length > 4096 || capacity < 2 || capacity > 4096)
        return BRIGHTON_SESSION_ARGUMENT;
    char disk_path[4096], stage_path[4096], message[4096] = {0};
    (*env)->GetByteArrayRegion(env, disk, 0, disk_length, (jbyte *)disk_path);
    (*env)->GetByteArrayRegion(env, stage, 0, stage_length, (jbyte *)stage_path);
    int result = (*env)->ExceptionCheck(env) ? BRIGHTON_SESSION_ARGUMENT
        : brighton_ios_cydia_install(disk_path, disk_length, stage_path, stage_length, message, capacity);
    if (!(*env)->ExceptionCheck(env)) (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_brighton_BrightonNative_wifiInstall(JNIEnv *env, jclass type,
    jbyteArray disk, jbyteArray daemon, jbyteArray driver, jbyteArray error) {
    (void)type;
    if (!disk || !daemon || !driver || !error) return BRIGHTON_SESSION_ARGUMENT;
    jsize disk_length = (*env)->GetArrayLength(env, disk), daemon_length = (*env)->GetArrayLength(env, daemon);
    jsize driver_length = (*env)->GetArrayLength(env, driver), capacity = (*env)->GetArrayLength(env, error);
    if (disk_length < 1 || disk_length > 4096 || daemon_length < 128 || daemon_length > 1048576 ||
        driver_length < 128 || driver_length > 1048576 || capacity < 2 || capacity > 4096) return BRIGHTON_SESSION_ARGUMENT;
    char path[4096], message[4096] = {0};
    uint8_t *daemon_copy = malloc((size_t)daemon_length), *driver_copy = malloc((size_t)driver_length);
    if (!daemon_copy || !driver_copy) { free(daemon_copy); free(driver_copy); return BRIGHTON_SESSION_CAPACITY; }
    (*env)->GetByteArrayRegion(env, disk, 0, disk_length, (jbyte *)path);
    (*env)->GetByteArrayRegion(env, daemon, 0, daemon_length, (jbyte *)daemon_copy);
    (*env)->GetByteArrayRegion(env, driver, 0, driver_length, (jbyte *)driver_copy);
    int result = (*env)->ExceptionCheck(env) ? BRIGHTON_SESSION_ARGUMENT : brighton_ios_wifi_install(path, disk_length,
        daemon_copy, daemon_length, driver_copy, driver_length, message, capacity);
    free(daemon_copy);
    free(driver_copy);
    if (!(*env)->ExceptionCheck(env)) (*env)->SetByteArrayRegion(env, error, 0, capacity, (const jbyte *)message);
    return result;
}
