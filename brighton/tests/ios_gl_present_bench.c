#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include "brighton_ios_gl.h"
#include "brighton_egl.h"
#include "brighton_stats.h"
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s EGL=%x GL=%x\n", __FILE__, __LINE__, #x, eglGetError(), glGetError()); exit(1); } } while (0)
enum { WIDTH = 640, HEIGHT = 960, KEY = 901 };

static uint64_t now(void) {
    struct timespec time;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &time) == 0);
    return (uint64_t)time.tv_sec * 1000000000 + (uint64_t)time.tv_nsec;
}

struct consumer { EGLDisplay display; EGLSurface surface; EGLContext context; GLuint texture, framebuffer; };

static void current(struct consumer *consumer) {
    CHECK(eglMakeCurrent(consumer->display, consumer->surface, consumer->surface, consumer->context));
}

static struct consumer make_consumer(void) {
    struct consumer consumer = {0};
    consumer.display = brighton_egl_acquire();
    CHECK(consumer.display != EGL_NO_DISPLAY);
    EGLConfig config;
    EGLint count = 0;
    const EGLint attrs[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    const EGLint version[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
    CHECK(eglChooseConfig(consumer.display, attrs, &config, 1, &count) && count == 1);
    consumer.context = eglCreateContext(consumer.display, config, EGL_NO_CONTEXT, version);
    consumer.surface = eglCreatePbufferSurface(consumer.display, config, size);
    CHECK(consumer.context != EGL_NO_CONTEXT && consumer.surface != EGL_NO_SURFACE);
    current(&consumer);
    glGenTextures(1, &consumer.texture);
    glBindTexture(GL_TEXTURE_2D, consumer.texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glGenFramebuffers(1, &consumer.framebuffer);
    CHECK(glGetError() == GL_NO_ERROR);
    return consumer;
}

static void verify(struct consumer *consumer, unsigned green) {
    struct brighton_gl_frame frame = {0};
    int result = BRIGHTON_GL_BUSY;
    const struct timespec delay = {0, 100000};
    for (unsigned i = 0; i < 10000 && result == BRIGHTON_GL_BUSY; i++) {
        result = brighton_ios_gl_acquire(consumer->texture, &frame);
        if (result == BRIGHTON_GL_BUSY) nanosleep(&delay, NULL);
    }
    CHECK(result == 0 && frame.lease && frame.width == WIDTH && frame.height == HEIGHT);
    glBindFramebuffer(GL_FRAMEBUFFER, consumer->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, consumer->texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    const GLint points[2][2] = {{0, 0}, {WIDTH - 1, HEIGHT - 1}};
    for (unsigned i = 0; i < 2; i++) {
        uint8_t rgba[4] = {0};
        glReadPixels(points[i][0], points[i][1], 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
        CHECK(glGetError() == GL_NO_ERROR);
        CHECK(rgba[0] == (green ? 0 : 255) && rgba[1] == (green ? 255 : 0) && rgba[2] == 0 && rgba[3] == 255);
    }
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(brighton_ios_gl_release(frame.lease) == BRIGHTON_GL_STALE);
}

static int compare_time(const void *left, const void *right) {
    uint64_t a = *(const uint64_t *)left, b = *(const uint64_t *)right;
    return a < b ? -1 : a > b;
}

static void distribution(const char *name, uint64_t *times, unsigned count) {
    qsort(times, count, sizeof(*times), compare_time);
    printf("%s_ns p50=%llu p95=%llu p99=%llu max=%llu\n", name,
        (unsigned long long)times[(count * 50 + 99) / 100 - 1],
        (unsigned long long)times[(count * 95 + 99) / 100 - 1],
        (unsigned long long)times[(count * 99 + 99) / 100 - 1], (unsigned long long)times[count - 1]);
}

static int32_t no_memory(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    (void)owner; (void)access; (void)address; (void)bytes; (void)count;
    return BRIGHTON_GL_MEMORY;
}

static void run(unsigned iterations, int drawable) {
    uint32_t context = 0, surface = 0, result = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    printf("present renderer=%s mode=%s size=%dx%d iterations=%u\n", glGetString(GL_RENDERER), drawable ? "drawable" : "surface", WIDTH, HEIGHT, iterations);
    GLuint renderbuffer = 0, framebuffer = 0;
    if (drawable) {
        glGenRenderbuffers(1, &renderbuffer);
        glGenFramebuffers(1, &framebuffer);
        glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
        CHECK(brighton_ios_gl_drawable(context, BRIGHTON_GL_DRAWABLE_ATTACH, KEY, WIDTH, HEIGHT) == 0);
        glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
        const uint32_t attach[] = {GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer};
        CHECK(brighton_ios_gl_execute(context, 679, attach, 4, no_memory, NULL, &result) == 0);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    } else {
        CHECK(brighton_ios_gl_surface_create(context, WIDTH, HEIGHT, &surface) == 0);
        CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    }
    struct consumer consumer = make_consumer();
    uint64_t present_ns = 0, consume_ns = 0;
    uint64_t *present_times = calloc(iterations, sizeof(uint64_t));
    uint64_t *consume_times = calloc(iterations, sizeof(uint64_t));
    CHECK(present_times && consume_times);
    brighton_stats_enable(0);
    for (unsigned i = 0; i < iterations + 50; i++) {
        if (i == 50) brighton_stats_enable(1);
        CHECK(brighton_ios_gl_current(context) == 0);
        if (!drawable) CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
        else glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
        glViewport(0, 0, WIDTH, HEIGHT);
        glClearColor(i & 1 ? 0 : 1, i & 1 ? 1 : 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        uint64_t started = now();
        if (drawable) {
            CHECK(brighton_ios_gl_drawable(context, BRIGHTON_GL_DRAWABLE_PRESENT, KEY, WIDTH, HEIGHT) == 0);
            CHECK(brighton_ios_gl_image_present(context, KEY) == 0);
        } else CHECK(brighton_ios_gl_present(context, surface) == 0);
        uint64_t finished = now();
        current(&consumer);
        verify(&consumer, i & 1);
        if (i >= 50) {
            uint64_t consumed = now() - finished;
            present_times[i - 50] = finished - started;
            consume_times[i - 50] = consumed;
            present_ns += finished - started;
            consume_ns += consumed;
        }
    }
    uint64_t values[BRIGHTON_STAT_COUNT];
    CHECK(brighton_stats_read(values, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    printf("present_mean_ns=%.0f consume_with_pixel_check_mean_ns=%.0f total_mean_ns=%.0f\n",
        (double)present_ns / iterations, (double)consume_ns / iterations, (double)(present_ns + consume_ns) / iterations);
    distribution("present", present_times, iterations);
    distribution("consume_with_pixel_check", consume_times, iterations);
    free(present_times);
    free(consume_times);
    for (unsigned i = 0; i < BRIGHTON_STAT_COUNT; i++) {
        const char *name = brighton_stats_name(i);
        if (values[i]) printf("counter %s=%llu per_frame=%.0f\n", name, (unsigned long long)values[i], (double)values[i] / iterations);
    }
    brighton_stats_enable(0);
    current(&consumer);
    glDeleteFramebuffers(1, &consumer.framebuffer);
    glDeleteTextures(1, &consumer.texture);
    CHECK(eglMakeCurrent(consumer.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT));
    CHECK(eglDestroySurface(consumer.display, consumer.surface));
    CHECK(eglDestroyContext(consumer.display, consumer.context));
    CHECK(brighton_egl_release(consumer.display) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    if (drawable) {
        CHECK(brighton_ios_gl_drawable(context, BRIGHTON_GL_DRAWABLE_DETACH, 0, 0, 0) == 0);
        CHECK(brighton_ios_gl_image_destroy(KEY) == 0);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &framebuffer);
        glDeleteRenderbuffers(1, &renderbuffer);
    } else CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("present frame pixels, alternating colours, leases and teardown passed");
}

int main(int argc, char **argv) {
    unsigned iterations = argc > 1 ? (unsigned)strtoul(argv[1], NULL, 10) : 300;
    CHECK(iterations > 0 && iterations <= 10000);
    run(iterations, 0);
    run(iterations, 1);
    return 0;
}
