#define _POSIX_C_SOURCE 200809L
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN 1
#endif
#include "brighton_egl.h"
#include "brighton_frame.h"
#include "brighton_ios_gl.h"
#include "brighton_session.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#else
#include <poll.h>
#include <signal.h>
#include <unistd.h>
#endif

enum { INPUT_ERROR = -1, INPUT_CLOSED = -2 };
enum { NANOS_PER_MILLISECOND = 1000000, NANOS_PER_SECOND = 1000000000, FRAME_HZ = 60 };
enum { FRAME_PERIOD_NS = (NANOS_PER_SECOND + FRAME_HZ - 1) / FRAME_HZ };
/* the gl bridge refuses images above 4096 on either side, see brighton_ios_gl_image_bind */
enum { MAX_PANEL_SIDE = 4096, MAX_FRAME_BYTES = MAX_PANEL_SIDE * MAX_PANEL_SIDE * 4 };

static int frame_time(uint64_t *now) {
#ifdef _WIN32
    LARGE_INTEGER counter, frequency;
    if (!QueryPerformanceFrequency(&frequency) || !QueryPerformanceCounter(&counter)) return -1;
    *now = (uint64_t)((double)counter.QuadPart / (double)frequency.QuadPart * NANOS_PER_SECOND);
#else
    struct timespec time;
    if (clock_gettime(CLOCK_MONOTONIC, &time)) return -1;
    *now = (uint64_t)time.tv_sec * NANOS_PER_SECOND + (uint64_t)time.tv_nsec;
#endif
    return 0;
}

static int process_cpu_time(uint64_t *now) {
#ifdef _WIN32
    FILETIME creation, exit, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &creation, &exit, &kernel, &user)) return -1;
    ULARGE_INTEGER kernel_ticks, user_ticks;
    kernel_ticks.LowPart = kernel.dwLowDateTime;
    kernel_ticks.HighPart = kernel.dwHighDateTime;
    user_ticks.LowPart = user.dwLowDateTime;
    user_ticks.HighPart = user.dwHighDateTime;
    *now = (kernel_ticks.QuadPart + user_ticks.QuadPart) * 100;
#else
    struct timespec time;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)) return -1;
    *now = (uint64_t)time.tv_sec * NANOS_PER_SECOND + (uint64_t)time.tv_nsec;
#endif
    return 0;
}

struct performance_sample {
    uint64_t wall, cpu, retired;
};

static int sample_performance(struct performance_sample *previous, uint64_t now, uint64_t retired) {
    uint64_t cpu;
    if (now - previous->wall < NANOS_PER_SECOND / 2) return 0;
    if (process_cpu_time(&cpu)) return -1;
    if (previous->wall && retired >= previous->retired && cpu >= previous->cpu) {
        double elapsed = (double)(now - previous->wall);
        double mips = (double)(retired - previous->retired) * (NANOS_PER_SECOND / 1000000) / elapsed;
        double percent = (double)(cpu - previous->cpu) * 100 / elapsed;
        fprintf(stderr, "brighton-performance %.3f %.3f\n", mips, percent);
    }
    *previous = (struct performance_sample){now, cpu, retired};
    return 0;
}

static int read_input(uint8_t *buffer, size_t capacity, int timeout_ms) {
#ifdef _WIN32
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    DWORD available = 0, count = 0;
    if (!PeekNamedPipe(input, NULL, 0, NULL, &available, NULL)) {
        DWORD error = GetLastError();
        if (error == ERROR_BROKEN_PIPE || error == ERROR_NO_DATA) return INPUT_CLOSED;
        fprintf(stderr, "Brighton input pipe: Windows error %lu\n", (unsigned long)error);
        return INPUT_ERROR;
    }
    if (!available) {
        /* anonymous windows pipes cannot be polled */
        if (timeout_ms > 0) Sleep((DWORD)timeout_ms);
        return 0;
    }
    if (ReadFile(input, buffer, available < capacity ? available : (DWORD)capacity, &count, NULL))
        return count ? (int)count : INPUT_CLOSED;
    DWORD error = GetLastError();
    if (error == ERROR_BROKEN_PIPE || error == ERROR_NO_DATA) return INPUT_CLOSED;
    fprintf(stderr, "Brighton input read: Windows error %lu\n", (unsigned long)error);
    return INPUT_ERROR;
#else
    struct pollfd input = {STDIN_FILENO, POLLIN, 0};
    int ready = poll(&input, 1, timeout_ms);
    if (ready < 0 && errno == EINTR) return 0;
    if (ready <= 0) return ready;
    ssize_t count;
    do { count = read(input.fd, buffer, capacity); } while (count < 0 && errno == EINTR);
    if (count < 0) return INPUT_ERROR;
    return count ? (int)count : INPUT_CLOSED;
#endif
}

static FILE *open_wire(void) {
    fflush(stdout);
#ifdef _WIN32
    int out = _fileno(stdout);
    int fd = _dup(out);
    if (fd < 0) return NULL;
    FILE *wire = NULL;
    if (_setmode(fd, _O_BINARY) >= 0) wire = _fdopen(fd, "wb");
    if (wire && _dup2(_fileno(stderr), out) == 0) return wire;
    if (wire) fclose(wire);
    else _close(fd);
#else
    int fd = dup(STDOUT_FILENO);
    if (fd < 0) return NULL;
    FILE *wire = fdopen(fd, "wb");
    if (wire && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 && signal(SIGPIPE, SIG_IGN) != SIG_ERR) return wire;
    if (wire) fclose(wire);
    else close(fd);
#endif
    return NULL;
}

/* the panel geometry a session drives: the iPod touch 3 is 320 x 480, the iPad 768 x 1024
   and the iPod touch 4 640 x 960. the ios rotates inside the panel, so the scanout keeps
   the portrait size and a presented frame may only swap the two sides */
struct screen {
    EGLDisplay display;
    EGLContext context;
    EGLSurface surface;
    GLuint texture, framebuffer;
    uint32_t panel_width, panel_height;
    uint8_t *pixels;
    size_t capacity;
    uint8_t *previous;
    size_t previous_length;
    uint32_t previous_width, previous_height;
    int previous_mode;
    int emitted;
};

static int screen_open(struct screen *screen) {
    screen->display = brighton_egl_acquire();
    if (screen->display == EGL_NO_DISPLAY) return -1;
    EGLConfig config;
    EGLint count;
    const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,
        EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
    if (!eglChooseConfig(screen->display, attributes, &config, 1, &count) || count != 1) return -1;
    screen->context = eglCreateContext(screen->display, config, EGL_NO_CONTEXT, client);
    screen->surface = eglCreatePbufferSurface(screen->display, config, size);
    if (screen->context == EGL_NO_CONTEXT || screen->surface == EGL_NO_SURFACE ||
        !eglMakeCurrent(screen->display, screen->surface, screen->surface, screen->context)) return -1;
    glGenTextures(1, &screen->texture);
    glGenFramebuffers(1, &screen->framebuffer);
    return screen->texture && screen->framebuffer ? 0 : -1;
}

/* buffers follow the session's panel size; acquire may hand back the landscape frame,
   which has the same number of bytes */
static int screen_reserve(struct screen *screen, uint32_t width, uint32_t height) {
    if (!width || !height || width > MAX_PANEL_SIDE || height > MAX_PANEL_SIDE) return -1;
    size_t bytes = (size_t)width * height * 4;
    if (bytes > MAX_FRAME_BYTES) return -1;
    if (bytes > screen->capacity) {
        uint8_t *pixels = realloc(screen->pixels, bytes);
        if (!pixels) return -1;
        screen->pixels = pixels;
        uint8_t *previous = realloc(screen->previous, bytes);
        if (!previous) return -1;
        screen->previous = previous;
        screen->capacity = bytes;
    }
    return 0;
}

static int screen_close(const struct screen *screen) {
    if (screen->display == EGL_NO_DISPLAY) return 0;
    int failed = 0;
    if (eglGetCurrentContext() == screen->context && screen->context != EGL_NO_CONTEXT) {
        glDeleteFramebuffers(1, &screen->framebuffer);
        glDeleteTextures(1, &screen->texture);
        if (!eglMakeCurrent(screen->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) failed = 1;
    }
    if (screen->context != EGL_NO_CONTEXT && !eglDestroyContext(screen->display, screen->context)) failed = 1;
    if (screen->surface != EGL_NO_SURFACE && !eglDestroySurface(screen->display, screen->surface)) failed = 1;
    if (brighton_egl_release(screen->display)) failed = 1;
    return failed;
}

struct wire_frame {
    const uint8_t *pixels;
    uint32_t width, height;
};

/* 1: the guest has nothing new, 0: out describes a frame, -1: the display failed */
static int capture(struct screen *screen, uint64_t token, struct wire_frame *out) {
    int32_t lit, boot;
    if (brighton_session_panel_lit(token, &lit) || brighton_session_boot_screen(token, &boot)) return -1;
    int mode = !lit ? 0 : boot ? 1 : 2;
    if (mode != screen->previous_mode) {
        brighton_ios_gl_panel_lit(lit);
        /* the first frame after a lit, boot or dark transition must reach the frontend */
        screen->emitted = 0;
        screen->previous_mode = mode;
    }
    if (!lit) {
        if (screen->emitted) return 1;
        /* keep a sleeping guest in the last displayed orientation */
        out->width = screen->previous_width ? screen->previous_width : screen->panel_width;
        out->height = screen->previous_height ? screen->previous_height : screen->panel_height;
        size_t length = (size_t)out->width * out->height * 4;
        memset(screen->pixels, 0, length);
        for (size_t i = 3; i < length; i += 4) screen->pixels[i] = 255;
        out->pixels = screen->pixels;
        return 0;
    }
    if (boot) {
        if (brighton_session_frame(token, screen->pixels, screen->capacity)) return -1;
        /* the boot framebuffer is bgra, the wire carries rgba */
        for (size_t i = 0; i < (size_t)screen->panel_width * screen->panel_height * 4; i += 4) {
            uint8_t blue = screen->pixels[i];
            screen->pixels[i] = screen->pixels[i + 2];
            screen->pixels[i + 2] = blue;
        }
        out->pixels = screen->pixels;
        out->width = screen->panel_width;
        out->height = screen->panel_height;
        return 0;
    }
    struct brighton_gl_frame frame;
    int result = brighton_ios_gl_acquire(screen->texture, &frame);
    if (result == BRIGHTON_GL_BUSY || result == BRIGHTON_GL_STALE) return 1;
    if (result) return -1;
    result = -1;
    if (screen_reserve(screen, frame.width, frame.height)) {
        brighton_ios_gl_release(frame.lease);
        return -1;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, screen->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, screen->texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        glReadPixels(0, 0, (GLsizei)frame.width, (GLsizei)frame.height, GL_RGBA, GL_UNSIGNED_BYTE, screen->pixels);
        if (glGetError() == GL_NO_ERROR) result = 0;
    }
    if (brighton_ios_gl_release(frame.lease) || result) return -1;
    if (!frame.top_origin) {
        size_t row = (size_t)frame.width * 4;
        uint8_t swap[4096 * 4];
        if (row > sizeof(swap)) return -1;
        for (uint32_t y = 0; y < frame.height / 2; y++) {
            uint8_t *top = screen->pixels + (size_t)y * row;
            uint8_t *bottom = screen->pixels + (size_t)(frame.height - y - 1) * row;
            memcpy(swap, top, row);
            memcpy(top, bottom, row);
            memcpy(bottom, swap, row);
        }
    }
    out->pixels = screen->pixels;
    out->width = frame.width;
    out->height = frame.height;
    return 0;
}

/* frames repeat while the ios is static, the frontend only needs the ones that changed */
static int frame_changed(struct screen *screen, const struct wire_frame *frame) {
    size_t length = (size_t)frame->width * frame->height * 4;
    if (!screen->emitted || screen->previous_width != frame->width ||
        screen->previous_height != frame->height || screen->previous_length != length)
        return 1;
    return memcmp(screen->previous, frame->pixels, length) != 0;
}

static int frame_commit(struct screen *screen, const struct wire_frame *frame) {
    size_t length = (size_t)frame->width * frame->height * 4;
    memcpy(screen->previous, frame->pixels, length);
    screen->previous_length = length;
    screen->previous_width = frame->width;
    screen->previous_height = frame->height;
    screen->emitted = 1;
    return 0;
}

static int put(uint16_t value, FILE *wire) {
    uint8_t bytes[] = {value & 255, value >> 8};
    return fwrite(bytes, 1, sizeof(bytes), wire) == sizeof(bytes) ? 0 : -1;
}

/* a stream frontend announces the dimensioned frames in its environment and then reads each
   frame's width and height before the pixels. without it the frontend gets the panel-sized
   frames older builds wrote, so a frontend that does not know the iPad or iPod touch 3 size
   still reads the iPod touch 4 stream */
static const uint8_t dimensioned_magic[] = {'B', 'W', 2, 0};

static int write_frame(FILE *wire, const struct wire_frame *frame, int dimensions) {
    if (dimensions && (put((uint16_t)frame->width, wire) || put((uint16_t)frame->height, wire))) return -1;
    size_t length = (size_t)frame->width * frame->height * 4;
    return fwrite(frame->pixels, 1, length, wire) == length ? 0 : -1;
}

static int run(struct screen *screen, uint64_t token, FILE *wire, int dimensions) {
    uint8_t event[5];
    size_t used = 0;
    int performance = getenv("BRIGHTON_DESKTOP_PERFORMANCE") != NULL;
    struct performance_sample sample = {0};
    uint64_t deadline, now;
    if (frame_time(&deadline)) return -1;
    for (;;) {
        if (frame_time(&now)) return -1;
        uint64_t delay = deadline > now ? deadline - now : 0;
        int timeout = (int)((delay + NANOS_PER_MILLISECOND - 1) / NANOS_PER_MILLISECOND);
        int count = read_input(event + used, sizeof(event) - used, timeout);
        if (count == INPUT_CLOSED) return used ? -1 : 0;
        if (count < 0) return -1;
        if (count) {
            used += (size_t)count;
            if (used == sizeof(event)) {
                unsigned x = event[1] | (unsigned)event[2] << 8;
                unsigned y = event[3] | (unsigned)event[4] << 8;
                if (event[0] > 6 || x >= screen->panel_width || y >= screen->panel_height ||
                    brighton_session_input(token, event[0], 0, x, y, event[0] <= 2 || x != 0)) return -1;
                used = 0;
            }
        }
        if (frame_time(&now)) return -1;
        if (now < deadline) continue;
        int32_t state, jit;
        uint64_t retired, time;
        if (brighton_session_snapshot(token, &state, &retired, &time, &jit)) return -1;
        if (state == BRIGHTON_IOS_SHUT_DOWN || state == BRIGHTON_IOS_STOPPED) return 0;
        /* Like shutdown, a guest reboot ends this session and closes its SSH forward. */
        if (state == BRIGHTON_IOS_RESTARTING) {
            fprintf(stderr, "Brighton: iOS requested a restart\n");
            return 0;
        }
        if (state == BRIGHTON_IOS_PANICKED || state == BRIGHTON_IOS_HALTED) return -1;
        if (performance && sample_performance(&sample, now, retired)) {
            fprintf(stderr, "Brighton: could not read process CPU time\n");
            performance = 0;
        }
        struct wire_frame frame;
        int result = capture(screen, token, &frame);
        if (result < 0) return -1;
        /* the old stream has no room for a size: a landscape frame only fits the dimensioned one */
        if (!result && !dimensions &&
            (size_t)frame.width * frame.height != (size_t)screen->panel_width * screen->panel_height) {
            fprintf(stderr, "Brighton: the guest presented a %u x %u frame; set BRIGHTON_DESKTOP_FRAMES "
                "for the dimensioned stream\n", frame.width, frame.height);
            return -1;
        }
        if (!result && frame_changed(screen, &frame)) {
            if (write_frame(wire, &frame, dimensions) || fflush(wire)) return errno == EPIPE ? 0 : -1;
            frame_commit(screen, &frame);
        }
        if (frame_time(&now)) return -1;
        deadline = brighton_frame_next_deadline(deadline, now, FRAME_PERIOD_NS);
    }
}

static int desktop_main(int argc, char **argv) {
    if (argc != 4 && argc != 5) {
        fprintf(stderr, "usage: brighton-desktop KERNEL TREE DISK [DESKTOP_NETD]\n");
        return 2;
    }
#ifndef _WIN32
    if ((argc == 5 ? setenv("BRIGHTON_DESKTOP_NETD", argv[4], 1) : unsetenv("BRIGHTON_DESKTOP_NETD")) != 0) {
        perror("configure Brighton network");
        return 1;
    }
#endif
    /* swift and native driver diagnostics share stderr, leaving stdout for the frame stream */
    FILE *wire = open_wire();
    if (!wire) {
        perror("open Brighton frame stream");
        return 1;
    }

    struct screen screen;
    memset(&screen, 0, sizeof(screen));
    screen.display = EGL_NO_DISPLAY;
    screen.previous_mode = -1;
    uint64_t token = 0;
    int failed = 1;
    if (screen_open(&screen)) {
#ifdef _WIN32
        fprintf(stderr, "Brighton: EGL setup failed (0x%x); check the Vulkan driver and Vulkan-enabled ANGLE libraries\n", eglGetError());
#else
        fprintf(stderr, "Brighton: EGL setup failed (0x%x)\n", eglGetError());
#endif
        goto done;
    }
#ifdef _WIN32
    const GLubyte *renderer = glGetString(GL_RENDERER);
    if (renderer) fprintf(stderr, "Brighton: %s\n", (const char *)renderer);
#endif
    if (brighton_set_gl_backend(brighton_ios_gl_create, brighton_ios_gl_destroy, brighton_ios_gl_error,
        brighton_ios_gl_arity, brighton_ios_gl_string, brighton_ios_gl_execute, brighton_ios_gl_image_bind,
        brighton_ios_gl_image_upload, brighton_ios_gl_image_present, brighton_ios_gl_drawable, brighton_ios_gl_image_read)) {
        fprintf(stderr, "Brighton: could not register the GL driver\n");
        goto done;
    }
    char error[1024] = {0};
    token = brighton_session_create(argv[1], strlen(argv[1]), argv[2], strlen(argv[2]), argv[3], strlen(argv[3]),
        1, error, sizeof(error));
    if (!token) { fprintf(stderr, "Brighton: %s\n", error); goto done; }
    int32_t width, height;
    if (brighton_session_display_size(token, &width, &height) || width <= 0 || height <= 0 ||
        width > MAX_PANEL_SIDE || height > MAX_PANEL_SIDE) {
        fprintf(stderr, "Brighton: the guest has no usable panel\n");
        goto done;
    }
    screen.panel_width = (uint32_t)width;
    screen.panel_height = (uint32_t)height;
    if (screen_reserve(&screen, screen.panel_width, screen.panel_height)) {
        fprintf(stderr, "Brighton: could not allocate a %d x %d frame\n", width, height);
        goto done;
    }
    uint16_t port;
    if (brighton_session_forward(token, 0, 0, 22, &port, error, sizeof(error))) {
        fprintf(stderr, "Brighton SSH: %s\n", error);
        goto done;
    }
    if (brighton_session_start(token)) {
        fprintf(stderr, "Brighton: could not start iOS\n");
        goto done;
    }
    /* a frontend maps pointer positions into the portrait panel and sizes the window from the frames */
    if (put(port, wire)) {
        failed = errno != EPIPE;
        goto done;
    }
    int dimensions = getenv("BRIGHTON_DESKTOP_FRAMES") != NULL;
    if (dimensions && fwrite(dimensioned_magic, 1, sizeof(dimensioned_magic), wire) != sizeof(dimensioned_magic)) {
        failed = errno != EPIPE;
        goto done;
    }
    if (fflush(wire)) {
        failed = errno != EPIPE;
        goto done;
    }
    failed = run(&screen, token, wire, dimensions) != 0;
    if (failed) {
        if (brighton_session_error(token, error, sizeof(error))) error[0] = 0;
        fprintf(stderr, "Brighton: session or display failed%s%s\n", *error ? ": " : "", error);
    }

done:
    if (token && brighton_session_destroy(token)) {
        fprintf(stderr, "Brighton: could not flush the guest disk\n");
        failed = 1;
    }
    if (screen_close(&screen)) {
        fprintf(stderr, "Brighton: could not release the EGL display\n");
        failed = 1;
    }
    free(screen.pixels);
    free(screen.previous);
    if (fclose(wire) && errno != EPIPE) failed = 1;
    return failed;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **wide) {
    if (argc != 4 && argc != 5) return desktop_main(argc, NULL);
    int error = _wputenv_s(L"BRIGHTON_DESKTOP_NETD", argc == 5 ? wide[4] : L"");
    if (error != 0) {
        fprintf(stderr, "Brighton network helper: %s\n", strerror(error));
        return 1;
    }
    char *args[5] = {0};
    int result = 1;
    for (int i = 1; i <= 3; i++) {
        int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[i], -1, NULL, 0, NULL, NULL);
        if (!count) goto done;
        args[i] = malloc((size_t)count);
        if (!args[i] || !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[i], -1,
                                             args[i], count, NULL, NULL))
            goto done;
    }
    result = desktop_main(argc, args);
    goto cleanup;

done:
    fprintf(stderr, "Brighton: could not convert the command line to UTF-8\n");
cleanup:
    for (int i = 1; i <= 3; i++) free(args[i]);
    return result;
}
#else
int main(int argc, char **argv) {
    return desktop_main(argc, argv);
}
#endif
