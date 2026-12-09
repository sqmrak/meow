#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include "brighton_egl.h"
#include <GLES2/gl2ext.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sched.h>
#include <math.h>

#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "%s:%d: %s, EGL 0x%x GL 0x%x\n", __FILE__, __LINE__, #expression, eglGetError(), glGetError()); exit(1); } } while (0)

struct ios_memory {
    uint8_t bytes[65536];
    uint32_t writable;
};

static int32_t ios_transfer(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    struct ios_memory *memory = owner;
    if (!memory || access > 3 || (uint64_t)address + count > sizeof(memory->bytes)) return -9;
    if ((access == BRIGHTON_GL_WRITE || access == BRIGHTON_GL_CHECK_WRITE) && (uint64_t)address + count > memory->writable) return -9;
    if (access < 2 && count && !bytes) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(bytes, memory->bytes + address, count);
    else if (access == BRIGHTON_GL_WRITE) memcpy(memory->bytes + address, bytes, count);
    return 0;
}

/* adreno 830 lists neither GL_EXT_occlusion_query_boolean nor GL_EXT_texture_storage in its es 3.1 context. the driver answers
   unsupported for the query and does not advertise it to the ios, --missing-extensions covers that. texture storage is core
   in es 3.0, so the driver provides it whatever the host lists */
static int host_has_extension(const char *name) {
    const char *list = (const char *)glGetString(GL_EXTENSIONS);
    const size_t length = strlen(name);
    /* whole tokens, adreno lists GL_EXT_texture_storage_compression without GL_EXT_texture_storage */
    for (const char *at = list; list && (at = strstr(at, name)); at += length)
        if ((at == list || at[-1] == ' ') && (!at[length] || at[length] == ' ')) return 1;
    return 0;
}

static uint32_t ios_call(uint32_t context, struct ios_memory *memory, uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t result = 17;
    int32_t status = brighton_ios_gl_execute(context, slot, words, count, ios_transfer, memory, &result);
    if (status) fprintf(stderr, "slot %u returned %d\n", slot, status);
    CHECK(status == 0);
    return result;
}

static GLuint ios_shader(uint32_t context, struct ios_memory *memory, GLenum type, const char *source) {
    const uint32_t create[] = {type};
    GLuint shader = ios_call(context, memory, 594, create, 1);
    CHECK(shader);
    size_t length = strlen(source);
    CHECK(length < 4096);
    size_t first = length / 2;
    memcpy(memory->bytes + 0xFFC, source, first);
    memcpy(memory->bytes + 0x1800, source + first, length - first + 1);
    const uint32_t pointers[] = {0xFFC, 0x1800};
    const GLint lengths[] = {(GLint)first, -1};
    memcpy(memory->bytes + 0x200, pointers, sizeof(pointers));
    memcpy(memory->bytes + 0x220, lengths, sizeof(lengths));
    const uint32_t text[] = {shader, 2, 0x200, 0x220};
    CHECK(ios_call(context, memory, 595, text, 4) == 0);
    CHECK(ios_call(context, memory, 596, &shader, 1) == 0);
    const uint32_t compiled[] = {shader, GL_COMPILE_STATUS, 0x208};
    CHECK(ios_call(context, memory, 657, compiled, 3) == 0);
    GLint status = 0;
    memcpy(&status, memory->bytes + 0x208, 4);
    if (!status) {
        const uint32_t log[] = {shader, 1024, 0x208, 0x3000};
        ios_call(context, memory, 659, log, 4);
        fprintf(stderr, "ios shader: %s\n", memory->bytes + 0x3000);
    }
    CHECK(status == GL_TRUE);
    return shader;
}

struct consumer {
    EGLDisplay display;
    EGLContext context;
    EGLSurface surface;
    GLuint texture, framebuffer;
};

static struct consumer consumer_create(void) {
    struct consumer consumer = {0};
    consumer.display = brighton_egl_acquire();
    CHECK(consumer.display != EGL_NO_DISPLAY);
    EGLConfig config;
    EGLint count = 0;
    const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 4, EGL_HEIGHT, 4, EGL_NONE};
    CHECK(eglChooseConfig(consumer.display, attributes, &config, 1, &count) && count == 1);
    consumer.context = eglCreateContext(consumer.display, config, EGL_NO_CONTEXT, client);
    CHECK(consumer.context != EGL_NO_CONTEXT);
    consumer.surface = eglCreatePbufferSurface(consumer.display, config, size);
    CHECK(consumer.surface != EGL_NO_SURFACE);
    CHECK(eglMakeCurrent(consumer.display, consumer.surface, consumer.surface, consumer.context));
    glGenTextures(1, &consumer.texture);
    glBindTexture(GL_TEXTURE_2D, consumer.texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glGenFramebuffers(1, &consumer.framebuffer);
    CHECK(glGetError() == GL_NO_ERROR);
    return consumer;
}

static void consumer_current(struct consumer *consumer) {
    CHECK(eglMakeCurrent(consumer->display, consumer->surface, consumer->surface, consumer->context));
}

static void consumer_destroy(struct consumer *consumer) {
    consumer_current(consumer);
    glDeleteFramebuffers(1, &consumer->framebuffer);
    glDeleteTextures(1, &consumer->texture);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(eglMakeCurrent(consumer->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT));
    CHECK(eglDestroySurface(consumer->display, consumer->surface));
    CHECK(eglDestroyContext(consumer->display, consumer->context));
    CHECK(brighton_egl_release(consumer->display) == 0);
}

static void verify_frame(struct consumer *consumer, uint8_t r, uint8_t g, uint8_t b) {
    uint8_t pixels[4 * 4 * 4] = {0};
    glBindFramebuffer(GL_FRAMEBUFFER, consumer->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, consumer->texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glReadPixels(0, 0, 4, 4, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    CHECK(glGetError() == GL_NO_ERROR);
    if (pixels[0] != r || pixels[1] != g || pixels[2] != b || pixels[3] != 255) fprintf(stderr, "pixel %u,%u,%u,%u expected %u,%u,%u,255\n", pixels[0], pixels[1], pixels[2], pixels[3], r, g, b);
    for (unsigned i = 0; i < sizeof(pixels); i += 4) CHECK(pixels[i] == r && pixels[i + 1] == g && pixels[i + 2] == b && pixels[i + 3] == 255);
}

static int acquire_frame(GLuint texture, struct brighton_gl_frame *frame) {
    struct timespec start, now;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    int result;
    do {
        result = brighton_ios_gl_acquire(texture, frame);
        if (result != BRIGHTON_GL_BUSY) return result;
        CHECK(frame->lease == 0);
        CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
        CHECK(now.tv_sec - start.tv_sec < 5);
        sched_yield();
    } while (1);
}

static void render(uint32_t context, uint32_t surface, float r, float g, float b) {
    CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    uint32_t output = 17;
    const uint32_t viewport[] = {0, 0, 4, 4}, mask[] = {GL_COLOR_BUFFER_BIT};
    const float color[] = {r, g, b, 1};
    uint32_t words[4];
    memcpy(words, color, sizeof(words));
    CHECK(brighton_ios_gl_scalar(context, 335, viewport, 4, &output) == 0 && output == 0);
    CHECK(brighton_ios_gl_scalar(context, 12, words, 3, &output) == BRIGHTON_GL_ARGUMENT && output == 0);
    CHECK(brighton_ios_gl_scalar(context, 12, words, 4, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 10, mask, 1, &output) == 0);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(brighton_ios_gl_present(context, surface) == 0);
}

static void wake_frame_test(void) {
    uint32_t context = 0, surface = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    CHECK(brighton_ios_gl_surface_create(context, 4, 4, &surface) == 0);
    render(context, surface, 1, 0, 0);
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame frame = {0};
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 255, 0, 0);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    brighton_ios_gl_panel_lit(0);
    brighton_ios_gl_panel_lit(1);
    CHECK(brighton_ios_gl_repeat() == BRIGHTON_GL_STALE);
    CHECK(acquire_frame(consumer.texture, &frame) == BRIGHTON_GL_STALE && !frame.lease);
    render(context, surface, 0, 1, 0);
    consumer_current(&consumer);
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 0, 255, 0);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    /* frames queued during sleep are stale too, only the first post-wake presentation is visible */
    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    uint32_t created = 0;
    CHECK(brighton_ios_gl_image_bind(context, 955, 4, 4, &created) == 0);
    uint8_t pixels[64];
    for (unsigned i = 0; i < sizeof(pixels); i += 4) {
        pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 255; pixels[i + 3] = 255;
    }
    CHECK(brighton_ios_gl_image_upload(context, 955, pixels, 16, 4, 4, BRIGHTON_GL_IMAGE_RGBA) == 0);
    CHECK(brighton_ios_gl_image_present(context, 955) == 0);
    consumer_current(&consumer);
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    brighton_ios_gl_panel_lit(0);
    CHECK(brighton_ios_gl_repeat() == BRIGHTON_GL_STALE);
    brighton_ios_gl_panel_lit(1);
    CHECK(brighton_ios_gl_repeat() == BRIGHTON_GL_STALE);
    CHECK(acquire_frame(consumer.texture, &frame) == BRIGHTON_GL_STALE && !frame.lease);
    brighton_ios_gl_panel_lit(0);
    CHECK(brighton_ios_gl_image_present(context, 955) == 0);
    consumer_current(&consumer);
    brighton_ios_gl_panel_lit(0);
    CHECK(acquire_frame(consumer.texture, &frame) == BRIGHTON_GL_STALE && !frame.lease);
    brighton_ios_gl_panel_lit(1);
    CHECK(brighton_ios_gl_repeat() == BRIGHTON_GL_STALE);
    CHECK(acquire_frame(consumer.texture, &frame) == BRIGHTON_GL_STALE && !frame.lease);
    CHECK(brighton_ios_gl_image_present(context, 955) == 0);
    consumer_current(&consumer);
    CHECK(brighton_ios_gl_repeat() == 0);
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 0, 0, 255);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    CHECK(!brighton_ios_gl_has_frame());
    CHECK(brighton_ios_gl_image_destroy(955) == BRIGHTON_GL_STALE);
    /* a new ios run can reuse the surface id while the display still owns the old frame */
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    CHECK(brighton_ios_gl_image_bind(context, 955, 4, 4, &created) == 0 && created == 1);
    for (unsigned i = 0; i < sizeof(pixels); i += 4) { pixels[i] = 255; pixels[i + 2] = 0; }
    CHECK(brighton_ios_gl_image_upload(context, 955, pixels, 16, 4, 4, BRIGHTON_GL_IMAGE_RGBA) == 0);
    CHECK(brighton_ios_gl_image_present(context, 955) == 0);
    consumer_current(&consumer);
    verify_frame(&consumer, 0, 0, 255);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 255, 0, 0);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    glDeleteTextures(1, &texture);
    consumer_destroy(&consumer);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    CHECK(!brighton_ios_gl_has_frame());
    CHECK(brighton_ios_gl_image_destroy(955) == BRIGHTON_GL_STALE);
    puts("wake rejects old surface and image frames, waits for a post-wake presentation");
}

static uint32_t float_word(float value) {
    uint32_t word;
    memcpy(&word, &value, 4);
    return word;
}

static void fixed_pixel(uint8_t *pixel, int x, int y) {
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
}

/* the es1 pipeline: matrices, colour, client arrays, texture environment, alpha test, fog and lighting */
static void ios_fixed_test(uint32_t context) {
    static struct ios_memory memory = {.writable = 32768};
    uint32_t output = 17;
    CHECK(brighton_ios_gl_current(context) == 0);
    GLuint texture = 0, framebuffer = 0;
    glGenTextures(1, &texture);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, texture}, 2);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 8, 8, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glViewport(0, 0, 8, 8);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    /* a quad of two triangles over the whole viewport, as a client array */
    const GLfloat quad[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    memcpy(memory.bytes + 0x4000, quad, sizeof(quad));
    const GLfloat coords[] = {0, 0, 1, 0, 0, 1, 1, 1};
    memcpy(memory.bytes + 0x4100, coords, sizeof(coords));
    const uint32_t vertex_array[] = {0x8074};
    const uint32_t vertex_pointer[] = {2, GL_FLOAT, 0, 0x4000}, coord_pointer[] = {2, GL_FLOAT, 0, 0x4100};
    ios_call(context, &memory, 73, vertex_array, 1);
    ios_call(context, &memory, 334, vertex_pointer, 4);
    const uint32_t draw[] = {GL_TRIANGLE_STRIP, 0, 4};
    uint8_t pixel[4];

    /* the current colour with the default identity matrices */
    const uint32_t red[] = {float_word(1), 0, 0, float_word(1)};
    ios_call(context, &memory, 37, red, 4);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 3, 3);
    CHECK(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);

    /* a projection and a modelview matrix: the quad scaled to a quarter leaves the corners alone */
    const uint32_t ortho[] = {float_word(-2), float_word(2), float_word(-2), float_word(2), float_word(-1), float_word(1)};
    const uint32_t projection_mode[] = {0x1701}, modelview_mode[] = {0x1700};
    ios_call(context, &memory, 174, projection_mode, 1);
    ios_call(context, &memory, 157, NULL, 0);
    ios_call(context, &memory, 870, ortho, 6);
    ios_call(context, &memory, 174, modelview_mode, 1);
    const uint32_t move[] = {float_word(0.5f), 0, 0};
    ios_call(context, &memory, 210, NULL, 0);
    ios_call(context, &memory, 309, move, 3);
    glClear(GL_COLOR_BUFFER_BIT);
    const uint32_t green[] = {0, float_word(1), 0, float_word(1)};
    ios_call(context, &memory, 37, green, 4);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] == 0 && pixel[1] == 255 && pixel[2] == 0);
    fixed_pixel(pixel, 0, 0);
    CHECK(pixel[1] == 0 && pixel[0] == 0);
    uint32_t matrix[16];
    const uint32_t matrix_query[] = {0xBA6, 0x2000};
    ios_call(context, &memory, 103, matrix_query, 2);
    memcpy(matrix, memory.bytes + 0x2000, 64);
    CHECK(matrix[12] == float_word(0.5f) && matrix[0] == float_word(1));
    ios_call(context, &memory, 205, NULL, 0);
    CHECK(brighton_ios_gl_execute(context, 205, NULL, 0, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    ios_call(context, &memory, 174, projection_mode, 1);
    ios_call(context, &memory, 157, NULL, 0);
    ios_call(context, &memory, 174, modelview_mode, 1);

    /* a texture is modulated by the colour: a white texel keeps the colour, and replace takes the texel */
    const uint8_t texel[] = {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255};
    memcpy(memory.bytes + 0x4200, texel, sizeof(texel));
    GLuint sample = 0;
    glGenTextures(1, &sample);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    const uint32_t image[] = {GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0x4200};
    ios_call(context, &memory, 301, image, 9);
    const uint32_t nearest_min[] = {GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST}, nearest_mag[] = {GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST};
    ios_call(context, &memory, 878, nearest_min, 3);
    GLint filter = 0;
    glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, &filter);
    CHECK(filter == GL_NEAREST);
    ios_call(context, &memory, 304, nearest_mag, 3);
    if (strstr((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_texture_filter_anisotropic")) {
        const uint32_t anisotropy = 98304, default_anisotropy = 65536;
        const uint32_t anisotropy_query[] = {GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT, 0x2100};
        ios_call(context, &memory, 878, (const uint32_t[]){GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT, anisotropy}, 3);
        ios_call(context, &memory, 859, anisotropy_query, 3);
        uint32_t fixed = 0;
        memcpy(&fixed, memory.bytes + 0x2100, sizeof(fixed));
        CHECK(fixed == anisotropy);
        memcpy(memory.bytes + 0x2104, &default_anisotropy, sizeof(default_anisotropy));
        ios_call(context, &memory, 879, (const uint32_t[]){GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT, 0x2104}, 3);
        ios_call(context, &memory, 859, anisotropy_query, 3);
        memcpy(&fixed, memory.bytes + 0x2100, sizeof(fixed));
        CHECK(fixed == default_anisotropy);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    }
    const uint32_t enable_texture[] = {GL_TEXTURE_2D}, enable_coords[] = {0x8078};
    ios_call(context, &memory, 72, enable_texture, 1);
    CHECK(ios_call(context, &memory, 143, enable_texture, 1) == 1);
    ios_call(context, &memory, 73, enable_coords, 1);
    ios_call(context, &memory, 289, coord_pointer, 4);
    const uint32_t half_red[] = {float_word(0.5f), 0, 0, float_word(1)};
    ios_call(context, &memory, 37, half_red, 4);
    /* a level-zero-only texture becomes complete when APPLE limits the mip range */
    const uint32_t mip_filter[] = {GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST};
    const uint32_t max_level[] = {GL_TEXTURE_2D, 0x813D, 0}, max_level_query[] = {GL_TEXTURE_2D, 0x813D, 0x2100};
    ios_call(context, &memory, 304, mip_filter, 3);
    ios_call(context, &memory, 304, max_level, 3);
    ios_call(context, &memory, 127, max_level_query, 3);
    uint32_t maximum_level = 17;
    memcpy(&maximum_level, memory.bytes + 0x2100, 4);
    CHECK(maximum_level == 0);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] >= 127 && pixel[0] <= 128 && pixel[1] == 0 && pixel[3] == 255);
    ios_call(context, &memory, 304, (const uint32_t[]){GL_TEXTURE_2D, 0x813D, 1}, 3);
    ios_call(context, &memory, 304, (const uint32_t[]){GL_TEXTURE_2D, 0x8191, 1}, 3);
    GLint mip_width = -1;
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 1, GL_TEXTURE_WIDTH, &mip_width);
    CHECK(mip_width == 0);
    ios_call(context, &memory, 307,
        (const uint32_t[]){GL_TEXTURE_2D, 0, 2, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, 0x4200}, 9);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 1, GL_TEXTURE_WIDTH, &mip_width);
    CHECK(mip_width == 0);
    ios_call(context, &memory, 307,
        (const uint32_t[]){GL_TEXTURE_2D, 0, 0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, 0x4200}, 9);
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 1, GL_TEXTURE_WIDTH, &mip_width);
    CHECK(mip_width == 1);
    ios_call(context, &memory, 304, (const uint32_t[]){GL_TEXTURE_2D, 0x8191, 0}, 3);
    /* an alpha only texture keeps the colour and scales the alpha */
    /* two texels a row, rows padded to four bytes */
    const uint8_t alpha_texel[] = {128, 128, 0, 0, 128, 128, 0, 0};
    memcpy(memory.bytes + 0x4300, alpha_texel, sizeof(alpha_texel));
    GLuint alpha = 0;
    glGenTextures(1, &alpha);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, alpha}, 2);
    const uint32_t alpha_image[] = {GL_TEXTURE_2D, 0, GL_ALPHA, 2, 2, 0, GL_ALPHA, GL_UNSIGNED_BYTE, 0x4300};
    ios_call(context, &memory, 301, alpha_image, 9);
    ios_call(context, &memory, 304, nearest_min, 3);
    ios_call(context, &memory, 304, nearest_mag, 3);
    glDisable(GL_BLEND);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] >= 127 && pixel[0] <= 128 && pixel[1] == 0 && pixel[3] >= 127 && pixel[3] <= 129);
    /* the replace environment takes the texel as it is */
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    const uint32_t replace[] = {0x2300, 0x2200, float_word(0x1E01)};
    ios_call(context, &memory, 290, replace, 3);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] == 255 && pixel[1] == 255 && pixel[2] == 255);
    const uint32_t environment_query[] = {0x2300, 0x2200, 0x2100}, modulate[] = {0x2300, 0x2200, 0x2100};
    ios_call(context, &memory, 292, modulate, 3);
    ios_call(context, &memory, 119, environment_query, 3);
    uint32_t mode = 0;
    memcpy(&mode, memory.bytes + 0x2100, 4);
    CHECK(mode == 0x2100);

    /* the alpha test drops fragments of an alpha under the reference */
    const uint32_t disable_texture[] = {GL_TEXTURE_2D}, alpha_test[] = {0xBC0}, alpha_func[] = {0x204, float_word(0.5f)};
    ios_call(context, &memory, 63, disable_texture, 1);
    const uint32_t dim[] = {float_word(1), float_word(1), float_word(1), float_word(0.25f)};
    ios_call(context, &memory, 37, dim, 4);
    ios_call(context, &memory, 72, alpha_test, 1);
    ios_call(context, &memory, 1, alpha_func, 2);
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] == 0 && pixel[2] == 255);
    ios_call(context, &memory, 63, alpha_test, 1);

    /* linear fog from white at the fog start to the fog colour at the end */
    const uint32_t fog[] = {0xB60}, fog_mode[] = {0xB65, float_word(0x2601)}, fog_start[] = {0xB63, float_word(0)}, fog_end[] = {0xB64, float_word(2)};
    const uint32_t fog_color_words[] = {0xB66, 0x2200};
    const float fog_color[] = {1, 0, 0, 1};
    memcpy(memory.bytes + 0x2200, fog_color, sizeof(fog_color));
    ios_call(context, &memory, 91, fog_mode, 2);
    ios_call(context, &memory, 91, fog_start, 2);
    ios_call(context, &memory, 91, fog_end, 2);
    ios_call(context, &memory, 92, fog_color_words, 2);
    ios_call(context, &memory, 72, fog, 1);
    const uint32_t solid[] = {0, float_word(1), 0, float_word(1)};
    ios_call(context, &memory, 37, solid, 4);
    /* the quad is at eye depth one, half way between the start and the end */
    const uint32_t depth_move[] = {0, 0, float_word(-1)};
    ios_call(context, &memory, 309, depth_move, 3);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] >= 127 && pixel[0] <= 128 && pixel[1] >= 127 && pixel[1] <= 128 && pixel[2] == 0);
    ios_call(context, &memory, 63, fog, 1);
    ios_call(context, &memory, 157, NULL, 0);

    /* one light, a normal facing it: the diffuse term is the material times the light */
    const uint32_t lighting[] = {0xB50}, light0[] = {0x4000}, normal_array[] = {0x8075};
    const GLfloat normals[] = {0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1};
    memcpy(memory.bytes + 0x4400, normals, sizeof(normals));
    const uint32_t normal_pointer[] = {GL_FLOAT, 0, 0x4400};
    ios_call(context, &memory, 73, normal_array, 1);
    ios_call(context, &memory, 188, normal_pointer, 3);
    ios_call(context, &memory, 72, lighting, 1);
    ios_call(context, &memory, 72, light0, 1);
    const GLfloat position[] = {0, 0, 1, 0}, diffuse[] = {1, 1, 1, 1}, material[] = {0.5f, 0.25f, 0, 1}, ambient[] = {0, 0, 0, 1};
    memcpy(memory.bytes + 0x2300, position, sizeof(position));
    memcpy(memory.bytes + 0x2310, diffuse, sizeof(diffuse));
    memcpy(memory.bytes + 0x2320, material, sizeof(material));
    memcpy(memory.bytes + 0x2330, ambient, sizeof(ambient));
    const uint32_t light_position[] = {0x4000, 0x1203, 0x2300}, light_diffuse[] = {0x4000, 0x1201, 0x2310};
    const uint32_t material_diffuse[] = {0x408, 0x1201, 0x2320}, model_ambient[] = {0xB53, 0x2330}, material_ambient[] = {0x408, 0x1200, 0x2330};
    ios_call(context, &memory, 151, light_position, 3);
    ios_call(context, &memory, 151, light_diffuse, 3);
    ios_call(context, &memory, 171, material_diffuse, 3);
    ios_call(context, &memory, 171, material_ambient, 3);
    ios_call(context, &memory, 147, model_ambient, 2);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] >= 127 && pixel[0] <= 128 && pixel[1] >= 63 && pixel[1] <= 64 && pixel[2] == 0);
    ios_call(context, &memory, 63, lighting, 1);

    /* a combiner: replace with the constant colour, then two texture units, the second one modulating the first */
    ios_call(context, &memory, 72, enable_texture, 1);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    const uint32_t combine_mode[] = {0x2300, 0x2200, 0x8570}, combine_rgb[] = {0x2300, 0x8571, 0x1E01}, combine_source[] = {0x2300, 0x8580, 0x8576};
    const GLfloat blue_constant[] = {0, 0, 1, 1};
    memcpy(memory.bytes + 0x2400, blue_constant, sizeof(blue_constant));
    const uint32_t env_color[] = {0x2300, 0x2201, 0x2400};
    ios_call(context, &memory, 292, combine_mode, 3);
    ios_call(context, &memory, 292, combine_rgb, 3);
    ios_call(context, &memory, 292, combine_source, 3);
    ios_call(context, &memory, 291, env_color, 3);
    ios_call(context, &memory, 37, solid, 4);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 255);
    ios_call(context, &memory, 292, modulate, 3);
    const uint32_t second_unit[] = {GL_TEXTURE1}, first_unit[] = {GL_TEXTURE0}, client_second[] = {0x84C1}, client_first[] = {0x84C0};
    GLuint second = 0;
    glGenTextures(1, &second);
    ios_call(context, &memory, 342, (const uint32_t[]){GL_TEXTURE1}, 1);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, second}, 2);
    const uint8_t dark[16] = {0, 128, 0, 255, 0, 128, 0, 255, 0, 128, 0, 255, 0, 128, 0, 255};
    memcpy(memory.bytes + 0x4600, dark, sizeof(dark));
    const uint32_t dark_image[] = {GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0x4600};
    ios_call(context, &memory, 301, dark_image, 9);
    ios_call(context, &memory, 304, nearest_min, 3);
    ios_call(context, &memory, 304, nearest_mag, 3);
    ios_call(context, &memory, 342, (const uint32_t[]){GL_TEXTURE0}, 1);
    ios_call(context, &memory, 342, second_unit, 1);
    ios_call(context, &memory, 72, enable_texture, 1);
    ios_call(context, &memory, 341, client_second, 1);
    ios_call(context, &memory, 73, enable_coords, 1);
    ios_call(context, &memory, 289, coord_pointer, 4);
    ios_call(context, &memory, 341, client_first, 1);
    ios_call(context, &memory, 342, first_unit, 1);
    const uint32_t white[] = {float_word(1), float_word(1), float_word(1), float_word(1)};
    ios_call(context, &memory, 37, white, 4);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[0] == 0 && pixel[1] >= 127 && pixel[1] <= 128 && pixel[2] == 0);
    ios_call(context, &memory, 342, second_unit, 1);
    ios_call(context, &memory, 63, enable_texture, 1);
    ios_call(context, &memory, 342, first_unit, 1);
    glDeleteTextures(1, &second);
    ios_call(context, &memory, 63, enable_texture, 1);

    /* an indexed draw takes the same path, and a host program of the app takes it away again */
    const uint16_t indices[] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x4500, indices, sizeof(indices));
    const uint32_t elements[] = {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x4500};
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 67, elements, 4);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[1] == 255);
    glClear(GL_COLOR_BUFFER_BIT);
    const uint32_t range[] = {GL_TRIANGLES, 0, 3, 6, GL_UNSIGNED_SHORT, 0x4500};
    ios_call(context, &memory, 405, range, 6);
    fixed_pixel(pixel, 4, 4);
    CHECK(pixel[1] == 255);
    GLint program = -1;
    glGetIntegerv(GL_CURRENT_PROGRAM, &program);
    CHECK(program == 0 && glGetError() == GL_NO_ERROR);
    CHECK(brighton_ios_gl_execute(context, 174, (const uint32_t[]){0x1234}, 1, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);

    /* equations retain the inverse-transposed modelview from the call, not the later draw */
    const GLfloat equation[] = {1, 0, 0, 0};
    memcpy(memory.bytes + 0x4800, equation, 16);
    ios_call(context, &memory, 309, (const uint32_t[]){float_word(0.25f), 0, 0}, 3);
    ios_call(context, &memory, 844, (const uint32_t[]){0x3000, 0x4800}, 2);
    ios_call(context, &memory, 157, NULL, 0);
    ios_call(context, &memory, 853, (const uint32_t[]){0x3000, 0x4810}, 2);
    GLfloat returned[4];
    memcpy(returned, memory.bytes + 0x4810, 16);
    CHECK(returned[0] == 1 && returned[3] == -0.25f);
    ios_call(context, &memory, 72, (const uint32_t[]){0x3000}, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 3, 3);
    CHECK(pixel[1] == 0);
    fixed_pixel(pixel, 6, 3);
    CHECK(pixel[1] == 255);
    ios_call(context, &memory, 63, (const uint32_t[]){0x3000}, 1);
    CHECK(ios_call(context, &memory, 143, (const uint32_t[]){0x3000}, 1) == 0);
    ios_call(context, &memory, 854, (const uint32_t[]){0x3000, 0x4810}, 2);
    int32_t fixed_equation[4];
    memcpy(fixed_equation, memory.bytes + 0x4810, 16);
    CHECK(fixed_equation[0] == 65536 && fixed_equation[3] == -16384);
    CHECK(brighton_ios_gl_execute(context, 844, (const uint32_t[]){0x3000, sizeof(memory.bytes) - 8}, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    /* flat colour comes from the provoking vertex for both array and indexed strips */
    const GLfloat colors[] = {1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1};
    memcpy(memory.bytes + 0x4900, colors, sizeof(colors));
    ios_call(context, &memory, 51, (const uint32_t[]){4, GL_FLOAT, 0, 0x4900}, 4);
    ios_call(context, &memory, 73, (const uint32_t[]){0x8076}, 1);
    ios_call(context, &memory, 253, (const uint32_t[]){0x1D00}, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 1, 1);
    CHECK(pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 255);
    fixed_pixel(pixel, 6, 6);
    CHECK(pixel[0] == 255 && pixel[1] == 255 && pixel[2] == 255);
    ios_call(context, &memory, 253, (const uint32_t[]){0x1D01}, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 1, 1);
    CHECK(pixel[0] > 0 && pixel[1] > 0 && pixel[2] > 0 && pixel[2] < 255);
    ios_call(context, &memory, 64, (const uint32_t[]){0x8076}, 1);
    /* the back-facing strip uses flipped normals with two-sided lighting */
    ios_call(context, &memory, 72, (const uint32_t[]){0xB50}, 1);
    ios_call(context, &memory, 72, (const uint32_t[]){0x4000}, 1);
    ios_call(context, &memory, 146, (const uint32_t[]){0xB52, float_word(1)}, 2);
    glFrontFace(GL_CW);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 3, 3);
    CHECK(pixel[0] < 64 && pixel[1] < 64 && pixel[2] < 64);
    ios_call(context, &memory, 146, (const uint32_t[]){0xB52, 0}, 2);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 3, 3);
    CHECK(pixel[0] >= 127 && pixel[0] <= 128 && pixel[1] >= 63 && pixel[1] <= 64 && pixel[2] == 0);
    glFrontFace(GL_CCW);
    ios_call(context, &memory, 63, (const uint32_t[]){0xB50}, 1);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);

    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    glDeleteTextures(1, &sample);
    glDeleteTextures(1, &alpha);
    /* an es2 context state is not disturbed: the enable of an es2 name still reaches the host */
    const uint32_t blend[] = {GL_BLEND};
    ios_call(context, &memory, 72, blend, 1);
    CHECK(glIsEnabled(GL_BLEND) == GL_TRUE);
    ios_call(context, &memory, 63, blend, 1);
}

static void ios_shader_draw(uint32_t context) {
    struct ios_memory memory = {.writable = 32768};
    CHECK(brighton_ios_gl_current(context) == 0);
    const char *vertex_source = "attribute vec2 position;void main(){gl_Position=vec4(position,0.0,1.0);}";
    const char *fragment_source = "precision mediump float;uniform vec4 color;void main(){gl_FragColor=color;}";
    GLuint vertex = ios_shader(context, &memory, GL_VERTEX_SHADER, vertex_source);
    GLuint fragment = ios_shader(context, &memory, GL_FRAGMENT_SHADER, fragment_source);
    uint32_t output = 17;
    const uint32_t bad_source[] = {fragment, 1, 65534, 0};
    CHECK(brighton_ios_gl_execute(context, 595, bad_source, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY && output == 0);
    const uint32_t missing_binary[] = {1, 65534, 0, 0x3000, 8};
    CHECK(brighton_ios_gl_execute(context, 898, missing_binary, 5, ios_transfer, &memory, &output) == 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    ios_call(context, &memory, 104, (const uint32_t[]){GL_NUM_SHADER_BINARY_FORMATS, 0x208}, 2);
    uint32_t binary_count = 1;
    memcpy(&binary_count, memory.bytes + 0x208, 4);
    CHECK(binary_count == 0);
    const uint32_t saved_source[] = {fragment, 1024, 0x208, 0x3000};
    ios_call(context, &memory, 629, saved_source, 4);
    CHECK(strcmp((char *)memory.bytes + 0x3000, fragment_source) == 0);
    GLuint program = ios_call(context, &memory, 597, NULL, 0);
    const uint32_t attach_vertex[] = {program, vertex}, attach_fragment[] = {program, fragment};
    ios_call(context, &memory, 598, attach_vertex, 2);
    ios_call(context, &memory, 598, attach_fragment, 2);
    memcpy(memory.bytes + 0x2400, "position", 9);
    const uint32_t attribute[] = {program, 0, 0x2400};
    ios_call(context, &memory, 630, attribute, 3);
    ios_call(context, &memory, 599, &program, 1);
    const uint32_t linked[] = {program, GL_LINK_STATUS, 0x208};
    ios_call(context, &memory, 658, linked, 3);
    GLint value = 0;
    memcpy(&value, memory.bytes + 0x208, 4);
    CHECK(value == GL_TRUE);
    ios_call(context, &memory, 600, &program, 1);
    memcpy(memory.bytes + 0x2400, "color", 6);
    const uint32_t uniform[] = {program, 0x2400};
    GLint location = (GLint)ios_call(context, &memory, 625, uniform, 2);
    CHECK(location >= 0);
    const GLfloat color[] = {0, 1, 0, 1};
    memcpy(memory.bytes + 0x2500, color, sizeof(color));
    const uint32_t set_color[] = {(uint32_t)location, 1, 0x2500};
    ios_call(context, &memory, 613, set_color, 3);
    const uint32_t query_color[] = {program, (uint32_t)location, 0x2600};
    ios_call(context, &memory, 627, query_color, 3);
    CHECK(memcmp(memory.bytes + 0x2600, color, sizeof(color)) == 0);
    /* separate shader object uniforms reach a program that is not in use and leave the current one alone */
    const uint32_t no_program[] = {0};
    ios_call(context, &memory, 600, no_program, 1);
    const GLfloat blue[] = {0, 0, 1, 1};
    memcpy(memory.bytes + 0x2500, blue, sizeof(blue));
    const uint32_t program_color[] = {program, (uint32_t)location, 1, 0x2500};
    ios_call(context, &memory, 836, program_color, 4);
    ios_call(context, &memory, 627, query_color, 3);
    CHECK(memcmp(memory.bytes + 0x2600, blue, sizeof(blue)) == 0);
    const GLfloat one = 1;
    uint32_t one_word;
    memcpy(&one_word, &one, 4);
    const uint32_t program_scalar[] = {program, (uint32_t)location, one_word, one_word, 0, one_word};
    ios_call(context, &memory, 828, program_scalar, 6);
    ios_call(context, &memory, 627, query_color, 3);
    const GLfloat magenta[] = {1, 1, 0, 1};
    CHECK(memcmp(memory.bytes + 0x2600, magenta, sizeof(magenta)) == 0);
    GLint current = -1;
    glGetIntegerv(GL_CURRENT_PROGRAM, &current);
    CHECK(current == 0);
    ios_call(context, &memory, 600, &program, 1);
    memcpy(memory.bytes + 0x2500, color, sizeof(color));
    ios_call(context, &memory, 613, set_color, 3);
    /* vertex array objects come from OES_vertex_array_object on the host */
    const uint32_t generate_array[] = {1, 0x2A40};
    ios_call(context, &memory, 770, generate_array, 2);
    uint32_t array_name = 0;
    memcpy(&array_name, memory.bytes + 0x2A40, 4);
    CHECK(array_name);
    ios_call(context, &memory, 768, &array_name, 1);
    CHECK(ios_call(context, &memory, 771, &array_name, 1) == 1);
    const uint32_t no_array[] = {0};
    ios_call(context, &memory, 768, no_array, 1);
    ios_call(context, &memory, 769, generate_array, 2);
    CHECK(ios_call(context, &memory, 771, &array_name, 1) == 0);
    const uint32_t protected_color[] = {program, (uint32_t)location, 32760};
    memset(memory.bytes + 32760, 0xA5, 16);
    CHECK(brighton_ios_gl_execute(context, 627, protected_color, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    for (unsigned i = 32760; i < 32776; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t active_color[] = {program, 0, 64, 0x2640, 0x2644, 0x2648, 0x2680};
    ios_call(context, &memory, 626, active_color, 7);
    CHECK(strcmp((char *)memory.bytes + 0x2680, "color") == 0);
    memcpy(&value, memory.bytes + 0x2644, 4);
    CHECK(value == 1);
    memcpy(&value, memory.bytes + 0x2648, 4);
    CHECK(value == GL_FLOAT_VEC4);
    const uint32_t protected_active[] = {program, 0, 64, 0x2640, 32768, 0x2648, 0x2680};
    memset(memory.bytes + 0x2680, 0xA5, 64);
    CHECK(brighton_ios_gl_execute(context, 626, protected_active, 7, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    for (unsigned i = 0x2680; i < 0x26C0; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t bad_uniform[] = {(uint32_t)location, UINT32_MAX, 0x2500};
    CHECK(brighton_ios_gl_execute(context, 613, bad_uniform, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t generate[] = {1, 0x2800};
    ios_call(context, &memory, 644, generate, 2);
    GLuint buffer = 0;
    memcpy(&buffer, memory.bytes + 0x2800, 4);
    CHECK(buffer);
    const uint32_t bind[] = {GL_ARRAY_BUFFER, buffer};
    ios_call(context, &memory, 642, bind, 2);
    const GLfloat vertices[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    memcpy(memory.bytes + 0x4000, vertices, sizeof(vertices));
    const uint32_t upload[] = {GL_ARRAY_BUFFER, sizeof(vertices), 0x4000, GL_STATIC_DRAW};
    ios_call(context, &memory, 646, upload, 4);
    const uint32_t bad_update[] = {GL_ARRAY_BUFFER, 0, 4, UINT32_MAX};
    CHECK(brighton_ios_gl_execute(context, 647, bad_update, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    /* APPLE synchronization and EXT queries use real host completion */
    {
        const uint32_t generate_fences[] = {2, 0x2C00}, one[] = {1}, two[] = {2};
        ios_call(context, &memory, 463, generate_fences, 2);
        uint32_t names[2];
        memcpy(names, memory.bytes + 0x2C00, 8);
        CHECK(names[0] == 1 && names[1] == 2);
        CHECK(ios_call(context, &memory, 466, one, 1) == 1 && ios_call(context, &memory, 466, two, 1) == 1);
        CHECK(ios_call(context, &memory, 467, one, 1) == 1);
        ios_call(context, &memory, 465, one, 1);
        CHECK(ios_call(context, &memory, 467, one, 1) <= 1);
        ios_call(context, &memory, 468, one, 1);
        CHECK(ios_call(context, &memory, 467, one, 1) == 1);
        ios_call(context, &memory, 464, generate_fences, 2);
        CHECK(ios_call(context, &memory, 466, one, 1) == 0);
        const uint32_t fence_sync[] = {0x9117, 0}, bad_sync[] = {0x9117, 1};
        uint32_t sync = ios_call(context, &memory, 905, fence_sync, 2);
        CHECK(sync >= 0x5C000000u);
        CHECK(ios_call(context, &memory, 905, bad_sync, 2) == 0);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
        const uint32_t wait[] = {sync, 1, 1000000000u, 0}, sync_status[] = {sync, 0x9114, 1, 0x2C40, 0x2C50}, sync_only[] = {sync};
        CHECK(ios_call(context, &memory, 906, sync_only, 1) == 1);
        uint32_t waited = ios_call(context, &memory, 908, wait, 4);
        CHECK(waited == 0x911A || waited == 0x911C);
        ios_call(context, &memory, 911, sync_status, 5);
        uint32_t written = 0, status = 0;
        memcpy(&written, memory.bytes + 0x2C40, 4);
        memcpy(&status, memory.bytes + 0x2C50, 4);
        CHECK(written == 1 && status == 0x9119);
        ios_call(context, &memory, 907, sync_only, 1);
        CHECK(ios_call(context, &memory, 906, sync_only, 1) == 0);
        CHECK(ios_call(context, &memory, 908, wait, 4) == 0x911D);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
        if (host_has_extension("GL_EXT_occlusion_query_boolean")) {
            const uint32_t generate_queries[] = {1, 0x2C60}, end_query[] = {0x8C2F};
            ios_call(context, &memory, 634, generate_queries, 2);
            uint32_t query = 0;
            memcpy(&query, memory.bytes + 0x2C60, 4);
            const uint32_t begin_query[] = {0x8C2F, query}, query_result[] = {query, 0x8866, 0x2C70}, query_current[] = {0x8C2F, 0x8865, 0x2C78};
            ios_call(context, &memory, 641, query_result, 3);
            CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
            ios_call(context, &memory, 637, begin_query, 2);
            ios_call(context, &memory, 639, query_current, 3);
            uint32_t current = 0, result = 0;
            memcpy(&current, memory.bytes + 0x2C78, 4);
            CHECK(current == query);
            ios_call(context, &memory, 637, begin_query, 2);
            CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
            ios_call(context, &memory, 638, end_query, 1);
            ios_call(context, &memory, 641, query_result, 3);
            memcpy(&result, memory.bytes + 0x2C70, 4);
            CHECK(result == 0);
            ios_call(context, &memory, 635, generate_queries, 2);
        }
        /* the copy of the upload answers a read of the buffer, the bytes of a mapping that keeps them */
        const uint32_t read_buffer[] = {GL_ARRAY_BUFFER, 8, 16, 0x2D00}, read_past[] = {GL_ARRAY_BUFFER, 24, 16, 0x2D00};
        ios_call(context, &memory, 648, read_buffer, 4);
        CHECK(!memcmp(memory.bytes + 0x2D00, (const uint8_t *)vertices + 8, 16));
        CHECK(brighton_ios_gl_execute(context, 648, read_past, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        /* a buffer with no copy is read from the host, otherwise a mapping would upload zeros over what it did not write */
        {
            GLuint unseen = 0;
            const uint8_t bytes[24] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24};
            glGenBuffers(1, &unseen);
            glBindBuffer(GL_ARRAY_BUFFER, unseen);
            glBufferData(GL_ARRAY_BUFFER, sizeof(bytes), bytes, GL_STATIC_DRAW);
            const uint32_t read_unseen[] = {GL_ARRAY_BUFFER, 4, 12, 0x2D00};
            ios_call(context, &memory, 648, read_unseen, 4);
            CHECK(!memcmp(memory.bytes + 0x2D00, bytes + 4, 12));
            CHECK(brighton_ios_gl_execute(context, 648, read_past, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
            glBindBuffer(GL_ARRAY_BUFFER, buffer);
            glDeleteBuffers(1, &unseen);
        }
        const uint32_t discard[] = {GL_FRAMEBUFFER, 1, 0x2D80}, discard_many[] = {GL_FRAMEBUFFER, 9, 0x2D80};
        const uint32_t color_attachment = GL_COLOR_EXT;
        memcpy(memory.bytes + 0x2D80, &color_attachment, 4);
        ios_call(context, &memory, 901, discard, 3);
        CHECK(brighton_ios_gl_execute(context, 901, discard_many, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        const uint32_t marker[] = {0, 0}, label[] = {GL_BUFFER_OBJECT_EXT, buffer, 0, 0};
        ios_call(context, &memory, 808, marker, 2);
        ios_call(context, &memory, 806, label, 4);
        memcpy(memory.bytes + 0x2E00, "vertex stream", 14);
        const uint32_t set_label[] = {GL_BUFFER_OBJECT_EXT, buffer, 0, 0x2E00};
        const uint32_t get_label[] = {GL_BUFFER_OBJECT_EXT, buffer, 32, 0x2E30, 0x2E40};
        ios_call(context, &memory, 806, set_label, 4);
        ios_call(context, &memory, 807, get_label, 5);
        uint32_t label_length = 0;
        memcpy(&label_length, memory.bytes + 0x2E30, 4);
        CHECK(label_length == 13 && !strcmp((char *)memory.bytes + 0x2E40, "vertex stream"));
        const uint32_t short_label[] = {GL_BUFFER_OBJECT_EXT, buffer, 4, 0x2E30, 0x2E40};
        ios_call(context, &memory, 807, short_label, 5);
        memcpy(&label_length, memory.bytes + 0x2E30, 4);
        CHECK(label_length == 3 && !strcmp((char *)memory.bytes + 0x2E40, "ver"));
        const uint32_t label_size[] = {GL_BUFFER_OBJECT_EXT, buffer, 0, 0x2E30, 0};
        ios_call(context, &memory, 807, label_size, 5);
        memcpy(&label_length, memory.bytes + 0x2E30, 4);
        CHECK(label_length == 13);
        const uint32_t protected_label[] = {GL_BUFFER_OBJECT_EXT, buffer, 32, 0x2E30, memory.writable - 16};
        memset(memory.bytes + 0x2E30, 0xA5, 4);
        CHECK(brighton_ios_gl_execute(context, 807, protected_label, 5, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
        CHECK(memory.bytes[0x2E30] == 0xA5);
        ios_call(context, &memory, 806, label, 4);
        ios_call(context, &memory, 807, get_label, 5);
        memcpy(&label_length, memory.bytes + 0x2E30, 4);
        CHECK(label_length == 0 && memory.bytes[0x2E40] == 0);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        ios_call(context, &memory, 810, NULL, 0);
        GLuint storage = 0;
        glGenTextures(1, &storage);
        glBindTexture(GL_TEXTURE_2D, storage);
        const uint32_t texture_storage[] = {GL_TEXTURE_2D, 3, 0x8058, 8, 8}, bad_storage[] = {GL_TEXTURE_2D, 3, 0x1234, 8, 8};
        ios_call(context, &memory, 912, bad_storage, 5);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
        ios_call(context, &memory, 912, texture_storage, 5);
        CHECK(glGetError() == GL_NO_ERROR);
        const uint32_t immutable[] = {GL_TEXTURE_2D, 0x912F, 0x2D94};
        ios_call(context, &memory, 127, immutable, 3);
        uint32_t is_immutable = 0;
        memcpy(&is_immutable, memory.bytes + 0x2D94, 4);
        CHECK(is_immutable == 1);
        const uint32_t redefine[] = {GL_TEXTURE_2D, 0, GL_RGBA, 8, 8, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0};
        ios_call(context, &memory, 301, redefine, 9);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
        ios_call(context, &memory, 912, texture_storage, 5);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
        glBindTexture(GL_TEXTURE_2D, 0);
        glDeleteTextures(1, &storage);
        glGenTextures(1, &storage);
        glBindTexture(GL_TEXTURE_CUBE_MAP, storage);
        const uint32_t cube_storage[] = {GL_TEXTURE_CUBE_MAP, 3, 0x8058, 8, 8};
        ios_call(context, &memory, 912, cube_storage, 5);
        GLuint cube_framebuffer = 0;
        glGenFramebuffers(1, &cube_framebuffer);
        glBindFramebuffer(GL_FRAMEBUFFER, cube_framebuffer);
        for (unsigned face = 0; face < 6; face++) {
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_CUBE_MAP_POSITIVE_X + face, storage, 2);
            CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        }
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &cube_framebuffer);
        glBindTexture(GL_TEXTURE_CUBE_MAP, 0);
        glDeleteTextures(1, &storage);
        const uint32_t max_samples[] = {0x8D57, 0x2D90};
        memset(memory.bytes + 0x2D90, 0xFF, 4);
        ios_call(context, &memory, 104, max_samples, 2);
        uint32_t maximum = 0;
        memcpy(&maximum, memory.bytes + 0x2D90, 4);
        CHECK(maximum >= 4);
    }
    /* glMapBufferOES asks the host for the size of the bound store, the ios allocates it */
    const uint32_t map_array[] = {GL_ARRAY_BUFFER, 0x88B9}, map_element[] = {GL_ELEMENT_ARRAY_BUFFER, 0x88B9}, map_target[] = {0x1234, 0x88B9};
    CHECK(ios_call(context, &memory, 649, map_array, 2) == sizeof(vertices));
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(ios_call(context, &memory, 649, map_element, 2) == 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    CHECK(ios_call(context, &memory, 649, map_target, 2) == 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    CHECK(brighton_ios_gl_execute(context, 649, map_array, 1, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t pointer[] = {0, 2, GL_FLOAT, GL_FALSE, 0, 0}, index[] = {0};
    ios_call(context, &memory, 511, pointer, 6);
    ios_call(context, &memory, 512, index, 1);
    uint32_t surface = 0;
    CHECK(brighton_ios_gl_surface_create(context, 4, 4, &surface) == 0);
    CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    const uint32_t discard_default[] = {GL_FRAMEBUFFER, 1, 0x2D80};
    uint32_t discard_attachment = GL_COLOR_EXT;
    memcpy(memory.bytes + 0x2D80, &discard_attachment, 4);
    ios_call(context, &memory, 901, discard_default, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    discard_attachment = GL_COLOR_ATTACHMENT0;
    memcpy(memory.bytes + 0x2D80, &discard_attachment, 4);
    ios_call(context, &memory, 901, discard_default, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    const uint32_t framebuffer_query[] = {GL_FRAMEBUFFER_BINDING, 0x2B00};
    memset(memory.bytes + 0x2B00, 0xA5, 4);
    ios_call(context, &memory, 104, framebuffer_query, 2);
    memcpy(&value, memory.bytes + 0x2B00, 4);
    CHECK(value == 0);
    const uint32_t viewport[] = {0, 0, 4, 4};
    ios_call(context, &memory, 335, viewport, 4);
    const uint32_t bad_draw[] = {GL_TRIANGLE_STRIP, 0, 5};
    CHECK(brighton_ios_gl_execute(context, 65, bad_draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t draw[] = {GL_TRIANGLE_STRIP, 0, 4};
    ios_call(context, &memory, 65, draw, 3);
    /* the draw check is kept between draws: a smaller buffer, a draw past the checked span and an attribute that
       points elsewhere must each be checked again */
    {
        const uint32_t shrunk[] = {GL_ARRAY_BUFFER, 16, 0x4000, GL_STATIC_DRAW}, in_range[] = {GL_TRIANGLE_STRIP, 0, 2};
        ios_call(context, &memory, 65, draw, 3);
        ios_call(context, &memory, 65, in_range, 3);
        ios_call(context, &memory, 646, shrunk, 4);
        CHECK(brighton_ios_gl_execute(context, 65, draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        ios_call(context, &memory, 65, in_range, 3);
        ios_call(context, &memory, 646, upload, 4);
        ios_call(context, &memory, 65, draw, 3);
        CHECK(brighton_ios_gl_execute(context, 65, bad_draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        ios_call(context, &memory, 513, index, 1);
        ios_call(context, &memory, 65, bad_draw, 3);
        ios_call(context, &memory, 512, index, 1);
        CHECK(brighton_ios_gl_execute(context, 65, bad_draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        ios_call(context, &memory, 102, NULL, 0);
    }
    /* empty, visible and scissor-rejected draws must not all report visible */
    if (host_has_extension("GL_EXT_occlusion_query_boolean")) {
        const uint32_t generate_query[] = {1, 0x2C60}, end_query[] = {0x8C2F};
        ios_call(context, &memory, 634, generate_query, 2);
        uint32_t query;
        memcpy(&query, memory.bytes + 0x2C60, 4);
        CHECK(ios_call(context, &memory, 636, &query, 1) == 0);
        const uint32_t begin_query[] = {0x8C2F, query}, result_query[] = {query, 0x8866, 0x2C70};
        const uint32_t available[] = {query, 0x8867, 0x2C74}, wrong_target[] = {0x8D6A};
        for (unsigned mode = 0; mode < 3; mode++) {
            ios_call(context, &memory, 637, begin_query, 2);
            CHECK(ios_call(context, &memory, 636, &query, 1) == 1);
            if (mode == 0) {
                ios_call(context, &memory, 638, wrong_target, 1);
                CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
                memset(memory.bytes + 0x2C70, 0xA5, 4);
                ios_call(context, &memory, 641, result_query, 3);
                CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
                CHECK(memory.bytes[0x2C70] == 0xA5);
            } else {
                if (mode == 2) { glEnable(GL_SCISSOR_TEST); glScissor(0, 0, 0, 0); }
                ios_call(context, &memory, 65, draw, 3);
                if (mode == 2) glDisable(GL_SCISSOR_TEST);
            }
            ios_call(context, &memory, 638, end_query, 1);
            ios_call(context, &memory, 641, available, 3);
            uint32_t value;
            memcpy(&value, memory.bytes + 0x2C74, 4);
            CHECK(value <= 1);
            ios_call(context, &memory, 641, result_query, 3);
            memcpy(&value, memory.bytes + 0x2C70, 4);
            CHECK(value == (mode == 1));
            ios_call(context, &memory, 640, available, 3);
            memcpy(&value, memory.bytes + 0x2C74, 4);
            CHECK(value == 1);
        }
        const uint32_t changed_target[] = {0x8D6A, query};
        ios_call(context, &memory, 637, changed_target, 2);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
        const uint32_t protected_result[] = {query, 0x8866, memory.writable - 2};
        memset(memory.bytes + memory.writable - 2, 0xA5, 4);
        CHECK(brighton_ios_gl_execute(context, 641, protected_result, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
        CHECK(memory.bytes[memory.writable - 2] == 0xA5);
        ios_call(context, &memory, 637, begin_query, 2);
        ios_call(context, &memory, 635, generate_query, 2);
        CHECK(ios_call(context, &memory, 636, &query, 1) == 0);
        ios_call(context, &memory, 638, end_query, 1);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    }
    const GLushort triangle_indices[] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x5000, triangle_indices, sizeof(triangle_indices));
    const uint32_t indexed[] = {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x5000};
    ios_call(context, &memory, 67, indexed, 4);
    GLushort outside = 4;
    memcpy(memory.bytes + 0x5000, &outside, 2);
    CHECK(brighton_ios_gl_execute(context, 67, indexed, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t bad_indices[] = {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 65530};
    CHECK(brighton_ios_gl_execute(context, 67, bad_indices, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    memcpy(memory.bytes + 0x5000, triangle_indices, sizeof(triangle_indices));
    /* indices in an element buffer are a byte offset, the host scans its own copy of the uploaded bytes for the vertex range */
    const uint32_t generate_element[] = {1, 0x2810};
    ios_call(context, &memory, 644, generate_element, 2);
    GLuint element_buffer = 0;
    memcpy(&element_buffer, memory.bytes + 0x2810, 4);
    CHECK(element_buffer);
    const uint32_t bind_element[] = {GL_ELEMENT_ARRAY_BUFFER, element_buffer}, unbind_element[] = {GL_ELEMENT_ARRAY_BUFFER, 0};
    ios_call(context, &memory, 642, bind_element, 2);
    const uint32_t element_draw[] = {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0};
    CHECK(brighton_ios_gl_execute(context, 67, element_draw, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
    const uint32_t element_upload[] = {GL_ELEMENT_ARRAY_BUFFER, sizeof(triangle_indices), 0x5000, GL_STATIC_DRAW};
    ios_call(context, &memory, 646, element_upload, 4);
    ios_call(context, &memory, 67, element_draw, 4);
    const uint32_t element_odd[] = {GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, 1}, element_far[] = {GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 2};
    CHECK(brighton_ios_gl_execute(context, 67, element_odd, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_execute(context, 67, element_far, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    GLushort beyond = 4;
    memcpy(memory.bytes + 0x5200, &beyond, 2);
    const uint32_t element_update[] = {GL_ELEMENT_ARRAY_BUFFER, 4, 2, 0x5200};
    ios_call(context, &memory, 647, element_update, 4);
    CHECK(brighton_ios_gl_execute(context, 67, element_draw, 4, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    ios_call(context, &memory, 642, unbind_element, 2);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    const GLint fixed_vertices[] = {-65536, -65536, 65536, -65536, -65536, 65536, 65536, 65536};
    memcpy(memory.bytes + 0x4000, fixed_vertices, sizeof(fixed_vertices));
    ios_call(context, &memory, 646, upload, 4);
    const uint32_t fixed_pointer[] = {0, 2, GL_FIXED, GL_FALSE, 0, 0};
    ios_call(context, &memory, 511, fixed_pointer, 6);
    ios_call(context, &memory, 65, draw, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    uint8_t center[4] = {0};
    glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, center);
    CHECK(center[0] == 0 && center[1] == 255 && center[2] == 0);
    /* vertex arrays in ios memory are copied into a stream buffer for the draw that reads them */
    const GLfloat red[] = {1, 0, 0, 1};
    memcpy(memory.bytes + 0x2500, red, sizeof(red));
    ios_call(context, &memory, 613, set_color, 3);
    const uint32_t unbind[] = {GL_ARRAY_BUFFER, 0};
    ios_call(context, &memory, 642, unbind, 2);
    const GLfloat client_vertices[] = {9, 9, -1, -1, 1, -1, -1, 1, 1, 1};
    memcpy(memory.bytes + 0x4000, client_vertices, sizeof(client_vertices));
    const uint32_t client_pointer[] = {0, 2, GL_FLOAT, GL_FALSE, 0, 0x4008};
    ios_call(context, &memory, 511, client_pointer, 6);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, center);
    CHECK(center[0] == 255 && center[1] == 0 && center[2] == 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    /* a skipped first vertex, and indices that start above zero */
    glClear(GL_COLOR_BUFFER_BIT);
    const uint32_t skipped[] = {GL_TRIANGLE_STRIP, 1, 4};
    const uint32_t client_pointer_first[] = {0, 2, GL_FLOAT, GL_FALSE, 0, 0x4000};
    ios_call(context, &memory, 511, client_pointer_first, 6);
    ios_call(context, &memory, 65, skipped, 3);
    glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, center);
    CHECK(center[0] == 255 && center[1] == 0 && center[2] == 0);
    glClear(GL_COLOR_BUFFER_BIT);
    const GLushort high_indices[] = {1, 2, 3, 3, 2, 4};
    memcpy(memory.bytes + 0x5000, high_indices, sizeof(high_indices));
    ios_call(context, &memory, 67, indexed, 4);
    glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, center);
    CHECK(center[0] == 255 && center[1] == 0 && center[2] == 0);
    /* a pointer past the readable ios bytes fails the draw and leaves the host untouched */
    const uint32_t far_pointer[] = {0, 2, GL_FLOAT, GL_FALSE, 0, 0xFFF8};
    ios_call(context, &memory, 511, far_pointer, 6);
    CHECK(brighton_ios_gl_execute(context, 65, draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    const uint32_t null_pointer[] = {0, 2, GL_FLOAT, GL_FALSE, 0, 0};
    ios_call(context, &memory, 511, null_pointer, 6);
    CHECK(brighton_ios_gl_execute(context, 65, draw, 3, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    const uint32_t bad_attribute[] = {16, 2, GL_FLOAT, GL_FALSE, 0, 0x4000}, bad_size[] = {0, 5, GL_FLOAT, GL_FALSE, 0, 0x4000};
    CHECK(brighton_ios_gl_execute(context, 511, bad_attribute, 6, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
    CHECK(brighton_ios_gl_execute(context, 511, bad_size, 6, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    /* a VBO set later replaces the ios pointer for that attribute */
    memcpy(memory.bytes + 0x4000, vertices, sizeof(vertices));
    ios_call(context, &memory, 642, bind, 2);
    ios_call(context, &memory, 646, upload, 4);
    ios_call(context, &memory, 511, pointer, 6);
    ios_call(context, &memory, 65, draw, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    memcpy(memory.bytes + 0x2500, color, sizeof(color));
    ios_call(context, &memory, 613, set_color, 3);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    CHECK(brighton_ios_gl_present(context, surface) == 0);
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame frame;
    CHECK(acquire_frame(consumer.texture, &frame) == 0 && frame.top_origin == 0);
    verify_frame(&consumer, 0, 255, 0);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    consumer_destroy(&consumer);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    const uint32_t protected_output[] = {1, 32766};
    CHECK(brighton_ios_gl_execute(context, 644, protected_output, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    ios_call(context, &memory, 643, generate, 2);
    ios_call(context, &memory, 591, &vertex, 1);
    ios_call(context, &memory, 591, &fragment, 1);
    const uint32_t unused[] = {0};
    ios_call(context, &memory, 600, unused, 1);
    ios_call(context, &memory, 591, &program, 1);
}

/* the rgba bytes of one texel of a level, read through a scratch framebuffer that leaves the binding as it was */
static void texel_of(GLuint texture, GLint level, GLint x, GLint y, uint8_t out[4]) {
    GLint previous = 0;
    GLuint framebuffer = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, level);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, out);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)previous);
    glDeleteFramebuffers(1, &framebuffer);
}

static GLint texture_level_format(GLenum target) {
    GLint format = 0;
    glGetTexLevelParameteriv(target, 0, GL_TEXTURE_INTERNAL_FORMAT, &format);
    return format;
}

static GLint texture_swizzle_alpha(GLenum target) {
    GLint swizzle = 0;
    glGetTexParameteriv(target, GL_TEXTURE_SWIZZLE_A, &swizzle);
    return swizzle;
}

static void ios_texture_formats(uint32_t context) {
    struct ios_memory block = {.writable = 32768}, *memory = &block;
    uint32_t output = 0;
    CHECK(brighton_ios_gl_current(context) == 0);
    GLuint texture = 0;
    uint8_t texel[4];
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    const uint32_t unpack[] = {GL_UNPACK_ALIGNMENT, 1};
    ios_call(context, memory, 195, unpack, 2);

    /* float luminance is held in red and sampled back as (L, L, L, 1), alpha as (0, 0, 0, A) */
    const float lum[2] = {0.25f, 0.75f};
    memcpy(memory->bytes + 0x3900, lum, 8);
    const uint32_t float_lum[] = {GL_TEXTURE_2D, 0, GL_LUMINANCE, 2, 1, 0, GL_LUMINANCE, GL_FLOAT, 0x3900};
    ios_call(context, memory, 301, float_lum, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(texture_level_format(GL_TEXTURE_2D) == 0x822E && texture_swizzle_alpha(GL_TEXTURE_2D) == GL_ONE);
    const uint32_t half_alpha[] = {GL_TEXTURE_2D, 0, GL_ALPHA, 2, 1, 0, GL_ALPHA, 0x8D61, 0x3900};
    ios_call(context, memory, 301, half_alpha, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(texture_level_format(GL_TEXTURE_2D) == 0x822D && texture_swizzle_alpha(GL_TEXTURE_2D) == GL_RED);
    /* respecifying the texture as rgba drops the swizzle */
    const uint32_t rgba_bytes[] = {GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0x3900};
    ios_call(context, memory, 301, rgba_bytes, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(texture_swizzle_alpha(GL_TEXTURE_2D) == GL_ALPHA);
    /* a type or format pair the ios driver lacks is an error, not a conversion */
    const uint32_t bgra_float[] = {GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_BGRA_EXT, GL_FLOAT, 0x3900};
    CHECK(brighton_ios_gl_execute(context, 301, bgra_float, 9, ios_transfer, memory, &output) == BRIGHTON_GL_UNSUPPORTED);

    /* EXT_texture_rg */
    memory->bytes[0x3910] = 40;
    memory->bytes[0x3911] = 200;
    const uint32_t red[] = {GL_TEXTURE_2D, 0, 0x1903, 2, 1, 0, 0x1903, GL_UNSIGNED_BYTE, 0x3910};
    ios_call(context, memory, 301, red, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(texture, 0, 1, 0, texel);
    CHECK(texel[0] == 200 && texel[1] == 0 && texel[2] == 0 && texel[3] == 255);
    const uint32_t red_green[] = {GL_TEXTURE_2D, 0, 0x8227, 1, 1, 0, 0x8227, GL_UNSIGNED_BYTE, 0x3910};
    ios_call(context, memory, 301, red_green, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(texture, 0, 0, 0, texel);
    CHECK(texel[0] == 40 && texel[1] == 200 && texel[2] == 0 && texel[3] == 255);

    /* APPLE_rgb_422: '2vuy' bytes, black then white at video range */
    const uint8_t uyvy[4] = {128, 16, 128, 235};
    memcpy(memory->bytes + 0x3920, uyvy, 4);
    const uint32_t ycbcr[] = {GL_TEXTURE_2D, 0, 0x8A1F, 2, 1, 0, 0x8A1F, 0x85BA, 0x3920};
    ios_call(context, memory, 301, ycbcr, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(texture, 0, 0, 0, texel);
    CHECK(texel[0] == 0 && texel[1] == 0 && texel[2] == 0 && texel[3] == 255);
    texel_of(texture, 0, 1, 0, texel);
    CHECK(texel[0] == 255 && texel[1] == 255 && texel[2] == 255 && texel[3] == 255);
    const uint32_t odd_ycbcr[] = {GL_TEXTURE_2D, 0, 0x8A1F, 3, 1, 0, 0x8A1F, 0x85BA, 0x3920};
    CHECK(brighton_ios_gl_execute(context, 301, odd_ycbcr, 9, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);

    /* texture storage holds luminance8 in red, a luminance sub image has to name red */
    GLuint stored = 0;
    glGenTextures(1, &stored);
    glBindTexture(GL_TEXTURE_2D, stored);
    const uint32_t storage[] = {GL_TEXTURE_2D, 1, 0x8040, 2, 1};
    ios_call(context, memory, 912, storage, 5);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(texture_level_format(GL_TEXTURE_2D) == 0x8229 && texture_swizzle_alpha(GL_TEXTURE_2D) == GL_ONE);
    const uint32_t update[] = {GL_TEXTURE_2D, 0, 0, 0, 2, 1, GL_LUMINANCE, GL_UNSIGNED_BYTE, 0x3910};
    ios_call(context, memory, 307, update, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(stored, 0, 1, 0, texel);
    CHECK(texel[0] == 200);
    glDeleteTextures(1, &stored);
    glBindTexture(GL_TEXTURE_2D, texture);

    /* OES_compressed_paletted_texture: a negative level is the whole chain, palette first */
    uint8_t *palette_data = memory->bytes + 0x3A00;
    memset(palette_data, 0, 64);
    palette_data[3] = 10; palette_data[4] = 20; palette_data[5] = 30;
    palette_data[6] = 40; palette_data[7] = 50; palette_data[8] = 60;
    palette_data[48] = 0x12;
    palette_data[49] = 0x21;
    palette_data[50] = 0x20;
    const uint32_t chain[] = {GL_TEXTURE_2D, (uint32_t)-1, 0x8B90, 2, 2, 0, 51, 0x3A00};
    ios_call(context, memory, 380, chain, 8);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(texture, 0, 0, 0, texel);
    CHECK(texel[0] == 10 && texel[1] == 20 && texel[2] == 30 && texel[3] == 255);
    texel_of(texture, 0, 1, 0, texel);
    CHECK(texel[0] == 40 && texel[1] == 50 && texel[2] == 60);
    texel_of(texture, 0, 1, 1, texel);
    CHECK(texel[0] == 10);
    texel_of(texture, 1, 0, 0, texel);
    CHECK(texel[0] == 40 && texel[1] == 50 && texel[2] == 60 && texel[3] == 255);
    const uint32_t short_chain[] = {GL_TEXTURE_2D, (uint32_t)-1, 0x8B90, 2, 2, 0, 50, 0x3A00};
    const uint32_t positive_level[] = {GL_TEXTURE_2D, 1, 0x8B90, 2, 2, 0, 50, 0x3A00};
    const uint32_t palette_update[] = {GL_TEXTURE_2D, 0, 0, 0, 2, 2, 0x8B90, 50, 0x3A00};
    CHECK(brighton_ios_gl_execute(context, 380, short_chain, 8, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_execute(context, 380, positive_level, 8, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_execute(context, 383, palette_update, 9, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);

    /* a pvrtc level is replaced whole: null data specifies it, a partial or offset update is refused */
    const uint32_t pvr_null[] = {GL_TEXTURE_2D, 0, 0x8C02, 8, 8, 0, 32, 0};
    ios_call(context, memory, 380, pvr_null, 8);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    texel_of(texture, 0, 5, 5, texel);
    CHECK(texel[0] == 0 && texel[1] == 0 && texel[2] == 0 && texel[3] == 0);
    memset(memory->bytes + 0x3B00, 0, 32);
    const uint32_t pvr_whole[] = {GL_TEXTURE_2D, 0, 0, 0, 8, 8, 0x8C02, 32, 0x3B00};
    ios_call(context, memory, 383, pvr_whole, 9);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_NO_ERROR);
    const uint32_t pvr_offset[] = {GL_TEXTURE_2D, 0, 4, 0, 8, 8, 0x8C02, 32, 0x3B00};
    const uint32_t pvr_part[] = {GL_TEXTURE_2D, 0, 0, 0, 4, 4, 0x8C02, 32, 0x3B00};
    const uint32_t pvr_nothing[] = {GL_TEXTURE_2D, 0, 0, 0, 8, 8, 0x8C02, 32, 0};
    CHECK(brighton_ios_gl_execute(context, 383, pvr_offset, 9, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_execute(context, 383, pvr_part, 9, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_execute(context, 383, pvr_nothing, 9, ios_transfer, memory, &output) == BRIGHTON_GL_ARGUMENT);

    /* storage with an unknown format names the format */
    const uint32_t bad_target[] = {0x8D41, 1, 0x8058, 2, 2}, bad_format[] = {GL_TEXTURE_2D, 1, 0x1908, 2, 2};
    ios_call(context, memory, 912, bad_target, 5);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_INVALID_ENUM);
    ios_call(context, memory, 912, bad_format, 5);
    CHECK(ios_call(context, memory, 102, NULL, 0) == GL_INVALID_ENUM);

    const uint32_t restore[] = {GL_UNPACK_ALIGNMENT, 4};
    ios_call(context, memory, 195, restore, 2);
    glBindTexture(GL_TEXTURE_2D, 0);
    glDeleteTextures(1, &texture);
}

static void ios_texture_transfer(uint32_t context) {
    struct ios_memory memory = {.writable = 32768};
    CHECK(brighton_ios_gl_current(context) == 0);
    GLuint texture = 0, framebuffer = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    const uint32_t unpack[] = {GL_UNPACK_ALIGNMENT, 8}, pack[] = {GL_PACK_ALIGNMENT, 8};
    uint32_t output = 0;
    const uint32_t row_length[] = {0x0CF2, 65536}, pixel_buffer[] = {0x88EC, 1};
    CHECK(brighton_ios_gl_execute(context, 195, row_length, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
    CHECK(brighton_ios_gl_execute(context, 642, pixel_buffer, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
    ios_call(context, &memory, 195, unpack, 2);
    ios_call(context, &memory, 195, pack, 2);
    for (unsigned y = 0; y < 2; y++) for (unsigned x = 0; x < 3; x++) {
        uint8_t *pixel = memory.bytes + 0xFFC + y * 16 + x * 3;
        pixel[0] = 17; pixel[1] = 91; pixel[2] = 203;
    }
    const uint32_t upload[] = {GL_TEXTURE_2D, 0, GL_RGB, 3, 2, 0, GL_RGB, GL_UNSIGNED_BYTE, 0xFFC};
    GLuint pixel_buffers[2] = {0};
    glGenBuffers(2, pixel_buffers);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pixel_buffers[0]);
    glBufferData(GL_PIXEL_UNPACK_BUFFER, 256, NULL, GL_STATIC_DRAW);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 9);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, 1);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, 2);
    ios_call(context, &memory, 301, upload, 9);
    GLint stored = 0;
    glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &stored);
    CHECK((GLuint)stored == pixel_buffers[0]);
    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &stored);
    CHECK(stored == 9);
    glGetIntegerv(GL_UNPACK_SKIP_ROWS, &stored);
    CHECK(stored == 1);
    glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &stored);
    CHECK(stored == 2);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);
    memset(memory.bytes + 0x2800, 0xA5, 24);
    ios_call(context, &memory, 125, (const uint32_t[]){GL_TEXTURE_2D, UINT32_MAX, GL_TEXTURE_WIDTH, 0x2800}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 626, (const uint32_t[]){0, 0, 4, 0x2800, 0x2804, 0x2808, 0x280C}, 7);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 899, (const uint32_t[]){0, GL_HIGH_FLOAT, 0x2800, 0x2808}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    for (unsigned i = 0; i < 24; i++) CHECK(memory.bytes[0x2800 + i] == 0xA5);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    memset(memory.bytes + 0x2800, 0xA5, 32);
    const uint32_t read[] = {0, 0, 3, 2, GL_RGBA, GL_UNSIGNED_BYTE, 0x2800};
    glBindBuffer(GL_PIXEL_PACK_BUFFER, pixel_buffers[1]);
    glBufferData(GL_PIXEL_PACK_BUFFER, 256, NULL, GL_STREAM_READ);
    glPixelStorei(GL_PACK_ROW_LENGTH, 9);
    glPixelStorei(GL_PACK_SKIP_ROWS, 1);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 2);
    ios_call(context, &memory, 237, read, 7);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &stored);
    CHECK((GLuint)stored == pixel_buffers[1]);
    glGetIntegerv(GL_PACK_ROW_LENGTH, &stored);
    CHECK(stored == 9);
    glGetIntegerv(GL_PACK_SKIP_ROWS, &stored);
    CHECK(stored == 1);
    glGetIntegerv(GL_PACK_SKIP_PIXELS, &stored);
    CHECK(stored == 2);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
    glDeleteBuffers(2, pixel_buffers);
    for (unsigned y = 0; y < 2; y++) for (unsigned x = 0; x < 3; x++) {
        uint8_t *pixel = memory.bytes + 0x2800 + y * 16 + x * 4;
        CHECK(pixel[0] == 17 && pixel[1] == 91 && pixel[2] == 203 && pixel[3] == 255);
    }
    for (unsigned i = 12; i < 16; i++) CHECK(memory.bytes[0x2800 + i] == 0xA5);
    for (unsigned i = 28; i < 32; i++) CHECK(memory.bytes[0x2800 + i] == 0xA5);
    GLuint multisample = 0;
    glGenRenderbuffers(1, &multisample);
    glBindRenderbuffer(GL_RENDERBUFFER, multisample);
    glRenderbufferStorageMultisample(GL_RENDERBUFFER, 4, GL_RGBA8, 3, 2);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, multisample);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    memset(memory.bytes + 0x2800, 0xA5, 32);
    ios_call(context, &memory, 237, read, 7);
    for (unsigned i = 0; i < 32; i++) CHECK(memory.bytes[0x2800 + i] == 0xA5);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, 0);
    ios_call(context, &memory, 237, read, 7);
    for (unsigned i = 0; i < 32; i++) CHECK(memory.bytes[0x2800 + i] == 0xA5);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_FRAMEBUFFER_OPERATION);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    glDeleteRenderbuffers(1, &multisample);
    glEnable(0xFFFFFFFFu);
    ios_call(context, &memory, 237, read, 7);
    CHECK(memory.bytes[0x2800] == 17 && memory.bytes[0x2810] == 17);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    const uint32_t protected_read[] = {0, 0, 3, 2, GL_RGBA, GL_UNSIGNED_BYTE, 32750};
    memset(memory.bytes + 32750, 0xA5, 32);
    CHECK(brighton_ios_gl_execute(context, 237, protected_read, 7, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    for (unsigned i = 32750; i < 32782; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t bad_upload[] = {GL_TEXTURE_2D, 0, GL_RGB, 3, 2, 0, GL_RGB, GL_UNSIGNED_BYTE, 65520};
    CHECK(brighton_ios_gl_execute(context, 301, bad_upload, 9, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    const uint32_t overflowing[] = {GL_TEXTURE_2D, 0, GL_RGBA, UINT32_MAX, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0xFFC};
    CHECK(brighton_ios_gl_execute(context, 301, overflowing, 9, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t parameter[] = {GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, 0x2800};
    GLint nearest = GL_NEAREST;
    memcpy(memory.bytes + 0x2800, &nearest, 4);
    ios_call(context, &memory, 305, parameter, 3);
    ios_call(context, &memory, 127, parameter, 3);
    CHECK(memcmp(memory.bytes + 0x2800, &nearest, 4) == 0);
    for (unsigned i = 0; i < 16; i += 4) {
        memory.bytes[0xFFC + i] = 203; memory.bytes[0xFFD + i] = 91;
        memory.bytes[0xFFE + i] = 17; memory.bytes[0xFFF + i] = 255;
    }
    const uint32_t bgra[] = {GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0xFFC};
    ios_call(context, &memory, 301, bgra, 9);
    const uint32_t read_bgra[] = {0, 0, 2, 2, GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0x2800};
    ios_call(context, &memory, 237, read_bgra, 7);
    CHECK(memcmp(memory.bytes + 0x2800, memory.bytes + 0xFFC, 16) == 0);
    /* APPLE_row_bytes puts the ios rows a fixed distance apart, a texture then reads them at that pitch */
    const uint32_t row_bytes[] = {0x8A16, 24}, client_storage[] = {0x85B2, 1}, no_row_bytes[] = {0x8A16, 0};
    ios_call(context, &memory, 195, row_bytes, 2);
    ios_call(context, &memory, 195, client_storage, 2);
    memset(memory.bytes + 0x3000, 0x55, 64);
    for (unsigned y = 0; y < 2; y++) for (unsigned x = 0; x < 2; x++) {
        uint8_t *pixel = memory.bytes + 0x3000 + y * 24 + x * 4;
        pixel[0] = (uint8_t)(10 + y * 100 + x); pixel[1] = 2; pixel[2] = 3; pixel[3] = 255;
    }
    const uint32_t padded[] = {GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0x3000};
    ios_call(context, &memory, 301, padded, 9);
    memset(memory.bytes + 0x3200, 0xA5, 64);
    const uint32_t read_padded[] = {0, 0, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, 0x3200};
    ios_call(context, &memory, 195, no_row_bytes, 2);
    ios_call(context, &memory, 237, read_padded, 7);
    CHECK(memory.bytes[0x3200] == 10 && memory.bytes[0x3204] == 11 && memory.bytes[0x3208] == 110 && memory.bytes[0x320C] == 111);
    const uint32_t read_row_bytes[] = {0x8A15, 24};
    ios_call(context, &memory, 195, read_row_bytes, 2);
    memset(memory.bytes + 0x3200, 0xA5, 64);
    ios_call(context, &memory, 237, read_padded, 7);
    CHECK(memory.bytes[0x3200] == 10 && memory.bytes[0x3204] == 11 && memory.bytes[0x3218] == 110 && memory.bytes[0x321C] == 111);
    CHECK(memory.bytes[0x3208] == 0xA5);
    ios_call(context, &memory, 195, (const uint32_t[]){0x8A15, 0}, 2);
    const uint32_t black[] = {0, 0, 0, 255};
    for (unsigned i = 0; i < 4; i++) memory.bytes[0x2900 + i] = (uint8_t)black[i];
    const uint32_t update[] = {GL_TEXTURE_2D, 0, 1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, 0x2900};
    ios_call(context, &memory, 307, update, 9);
    ios_call(context, &memory, 237, read_bgra, 7);
    CHECK(memcmp(memory.bytes + 0x280C, memory.bytes + 0x2900, 4) == 0);
    const uint32_t viewport[] = {GL_VIEWPORT, 0x2A00};
    GLint host_viewport[4];
    glGetIntegerv(GL_VIEWPORT, host_viewport);
    ios_call(context, &memory, 104, viewport, 2);
    CHECK(memcmp(memory.bytes + 0x2A00, host_viewport, 16) == 0);
    GLint formats[4096], format_count = 0;
    glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &format_count);
    CHECK(format_count >= 0 && format_count <= 4096);
    glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS, formats);
    const uint32_t query_format_count[] = {GL_NUM_COMPRESSED_TEXTURE_FORMATS, 0x2B00};
    ios_call(context, &memory, 104, query_format_count, 2);
    uint32_t ios_format_count = 0;
    memcpy(&ios_format_count, memory.bytes + 0x2B00, 4);
    /* the host's etc1 and s3tc formats, then 4 pvrtc and 10 paletted formats the driver decodes itself */
    uint32_t expected_formats = 4 + BRIGHTON_PALETTE_COUNT;
    for (GLint i = 0; i < format_count; i++) {
        const GLenum host = (GLenum)formats[i];
        if (host == GL_ETC1_RGB8_OES || host == GL_COMPRESSED_RGB_S3TC_DXT1_EXT || host == GL_COMPRESSED_RGBA_S3TC_DXT1_EXT ||
            host == GL_COMPRESSED_RGBA_S3TC_DXT3_EXT || host == GL_COMPRESSED_RGBA_S3TC_DXT5_EXT) expected_formats++;
    }
    CHECK(ios_format_count == expected_formats);
    const uint32_t query_formats[] = {GL_COMPRESSED_TEXTURE_FORMATS, 0x3000};
    ios_call(context, &memory, 104, query_formats, 2);
    for (uint32_t i = 0; i < ios_format_count; i++) {
        uint32_t format = 0;
        memcpy(&format, memory.bytes + 0x3000 + i * 4, 4);
        CHECK(format == GL_ETC1_RGB8_OES || format == GL_COMPRESSED_RGB_S3TC_DXT1_EXT || format == GL_COMPRESSED_RGBA_S3TC_DXT1_EXT ||
            format == GL_COMPRESSED_RGBA_S3TC_DXT3_EXT || format == GL_COMPRESSED_RGBA_S3TC_DXT5_EXT ||
            (format >= 0x8C00 && format <= 0x8C03) || (format >= 0x8B90 && format <= 0x8B99));
    }
    /* all PVRTC1 formats decode to uploadable RGBA levels */
    {
        uint32_t pvrtc_listed = 0;
        for (uint32_t i = 0; i < ios_format_count; i++) {
            uint32_t format = 0;
            memcpy(&format, memory.bytes + 0x3000 + i * 4, 4);
            if ((format >= 0x8C00 && format <= 0x8C03)) pvrtc_listed++;
        }
        CHECK(pvrtc_listed == 4);
        uint32_t paletted_listed = 0;
        for (uint32_t i = 0; i < ios_format_count; i++) {
            uint32_t format = 0;
            memcpy(&format, memory.bytes + 0x3000 + i * 4, 4);
            if (format >= 0x8B90 && format <= 0x8B99) paletted_listed++;
        }
        CHECK(paletted_listed == 10);
        for (int i = 0; i < 4; i++) {
            const uint32_t colour = 0x8000u | ((31u << 9 | 31u << 4 | 15u) << 1) | 0x80000000u | (31u << 10) << 16, modulation = 0;
            memcpy(memory.bytes + 0x2A00 + i * 8, &modulation, 4);
            memcpy(memory.bytes + 0x2A00 + i * 8 + 4, &colour, 4);
        }
        GLuint pvr_texture = 0, pvr_framebuffer = 0;
        glGenTextures(1, &pvr_texture);
        glGenFramebuffers(1, &pvr_framebuffer);
        glBindTexture(GL_TEXTURE_2D, pvr_texture);
        const uint32_t pvr[] = {GL_TEXTURE_2D, 0, 0x8C02, 8, 8, 0, 32, 0x2A00};
        ios_call(context, &memory, 380, pvr, 8);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        const uint32_t two_bit[] = {GL_TEXTURE_2D, 0, 0x8C03, 8, 8, 0, 32, 0x2A00}, wrong_size[] = {GL_TEXTURE_2D, 0, 0x8C02, 8, 8, 0, 16, 0x2A00};
        ios_call(context, &memory, 380, two_bit, 8);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        CHECK(brighton_ios_gl_execute(context, 380, wrong_size, 8, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        GLint previous_framebuffer = 0;
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous_framebuffer);
        glBindFramebuffer(GL_FRAMEBUFFER, pvr_framebuffer);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, pvr_texture, 0);
        uint8_t decoded[4] = {0};
        glReadPixels(5, 5, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, decoded);
        CHECK(decoded[0] == 255 && decoded[1] == 255 && decoded[2] == 255 && decoded[3] == 255);
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)previous_framebuffer);
        glDeleteFramebuffers(1, &pvr_framebuffer);
        glDeleteTextures(1, &pvr_texture);
        glBindTexture(GL_TEXTURE_2D, texture);
    }
    for (GLint i = 0; i < format_count; i++) {
        if (formats[i] != GL_COMPRESSED_RGBA_S3TC_DXT1_EXT) continue;
        const uint8_t block[] = {0, 248, 0, 248, 0, 0, 0, 0};
        memcpy(memory.bytes + 0x2900, block, 8);
        const uint32_t compressed[] = {GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_S3TC_DXT1_EXT, 4, 4, 0, 8, 0x2900};
        ios_call(context, &memory, 380, compressed, 8);
        const uint32_t compressed_update[] = {GL_TEXTURE_2D, 0, 0, 0, 4, 4, GL_COMPRESSED_RGBA_S3TC_DXT1_EXT, 8, 0x2900};
        ios_call(context, &memory, 383, compressed_update, 9);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        const uint32_t truncated_compressed[] = {GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_S3TC_DXT1_EXT, 4, 4, 0, 7, 0x2900};
        CHECK(brighton_ios_gl_execute(context, 380, truncated_compressed, 8, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
        const uint32_t missing_compressed[] = {GL_TEXTURE_2D, 0, GL_COMPRESSED_RGBA_S3TC_DXT1_EXT, 4, 4, 0, 8, 65532};
        CHECK(brighton_ios_gl_execute(context, 380, missing_compressed, 8, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
        break;
    }
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    const uint32_t restore_unpack[] = {GL_UNPACK_ALIGNMENT, 4}, restore_pack[] = {GL_PACK_ALIGNMENT, 4};
    ios_call(context, &memory, 195, restore_unpack, 2);
    ios_call(context, &memory, 195, restore_pack, 2);
}

static void *wrong_thread(void *argument) {
    uint32_t context = *(uint32_t *)argument;
    CHECK(brighton_ios_gl_current(context) == BRIGHTON_GL_THREAD);
    CHECK(brighton_ios_gl_destroy(context) == BRIGHTON_GL_THREAD);
    uint32_t child = 42;
    CHECK(brighton_ios_gl_create(context, &child) == BRIGHTON_GL_THREAD && child == 0);
    return NULL;
}

static void *consume_thread(void *argument) {
    (void)argument;
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame frame;
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 0, 0, 255);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(brighton_ios_gl_release(frame.lease) == BRIGHTON_GL_STALE);
    consumer_destroy(&consumer);
    return NULL;
}

static uint32_t created;

static void image_attach_and_clear(uint32_t context, uint32_t key, GLuint texture, GLuint framebuffer, float r, float g, float b) {
    CHECK(brighton_ios_gl_current(context) == 0);
    glBindTexture(GL_TEXTURE_2D, texture);
    CHECK(brighton_ios_gl_image_bind(context, key, 4, 4, &created) == 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glClearColor(r, g, b, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

/* an IOSurface id names one storage that unrelated contexts and the display all see */
static void ios_image_test(uint32_t first) {
    uint32_t second = 0;
    CHECK(brighton_ios_gl_create(0, &second) == 0);
    CHECK(brighton_ios_gl_image_bind(first, 0, 4, 4, &created) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_bind(first, 7, 4, 4, NULL) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_bind(first, 7, 0, 4, &created) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_bind(first, 7, 4, 4, &created) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_bind(999, 7, 4, 4, &created) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_image_present(first, 7) == BRIGHTON_GL_STALE);
    GLuint texture[2], framebuffer[2];
    CHECK(brighton_ios_gl_current(first) == 0);
    glGenTextures(1, &texture[0]);
    glGenFramebuffers(1, &framebuffer[0]);
    image_attach_and_clear(first, 7, texture[0], framebuffer[0], 1, 0, 0);
    CHECK(brighton_ios_gl_image_present(first, 7) == 0);
    CHECK(brighton_ios_gl_current(second) == 0);
    glGenTextures(1, &texture[1]);
    glGenFramebuffers(1, &framebuffer[1]);
    glBindTexture(GL_TEXTURE_2D, texture[1]);
    CHECK(brighton_ios_gl_image_bind(second, 7, 4, 4, &created) == 0 && created == 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer[1]);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture[1], 0);
    /* CPU-written ios BGRA bytes land as RGBA in the shared storage
       a fresh id, not one a GPU clear touched: asahi keeps clear metadata that hides later uploads */
    uint8_t bgra[4 * 6 * 4];
    for (unsigned i = 0; i < sizeof(bgra); i += 4) { bgra[i] = 10; bgra[i + 1] = 20; bgra[i + 2] = 30; bgra[i + 3] = 255; }
    GLuint upload_texture;
    glGenTextures(1, &upload_texture);
    glBindTexture(GL_TEXTURE_2D, upload_texture);
    CHECK(brighton_ios_gl_image_bind(second, 8, 4, 4, &created) == 0 && created == 1);
    CHECK(brighton_ios_gl_image_upload(second, 8, bgra, 24, 4, 4, 1) == 0);
    uint8_t uploaded[4] = {0};
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer[1]);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, upload_texture, 0);
    glReadPixels(3, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, uploaded);
    CHECK(uploaded[0] == 30 && uploaded[1] == 20 && uploaded[2] == 10 && uploaded[3] == 255);
    CHECK(brighton_ios_gl_image_upload(second, 8, bgra, 12, 4, 4, 1) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_upload(second, 8, bgra, 24, 8, 4, 1) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_upload(second, 99, bgra, 24, 4, 4, 1) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_image_upload(second, 8, bgra, 24, 4, 4, 0) == 0);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, uploaded);
    CHECK(uploaded[0] == 10 && uploaded[2] == 30);
    CHECK(brighton_ios_gl_image_upload(second, 8, NULL, 24, 4, 4, 0) == BRIGHTON_GL_ARGUMENT);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture[1], 0);
    glBindTexture(GL_TEXTURE_2D, texture[1]);
    glDeleteTextures(1, &upload_texture);
    CHECK(brighton_ios_gl_image_destroy(8) == 0);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture[1], 0);
    uint8_t pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(glGetError() == GL_NO_ERROR && pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame frame = {0};
    CHECK(acquire_frame(consumer.texture, &frame) == 0 && frame.width == 4 && frame.height == 4 && frame.top_origin == 1);
    verify_frame(&consumer, 255, 0, 0);
    struct brighton_gl_frame none = {0};
    CHECK(brighton_ios_gl_acquire(consumer.texture, &none) == BRIGHTON_GL_STALE && none.lease == 0);
    CHECK(brighton_ios_gl_image_destroy(7) == BRIGHTON_GL_BUSY);
    /* the ios draws the next frame into the same id while the display still holds the last one */
    image_attach_and_clear(second, 7, texture[1], framebuffer[1], 0, 1, 0);
    CHECK(brighton_ios_gl_image_present(second, 7) == 0);
    consumer_current(&consumer);
    struct brighton_gl_frame held = {0};
    CHECK(brighton_ios_gl_acquire(consumer.texture, &none) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    CHECK(brighton_ios_gl_release(frame.lease) == BRIGHTON_GL_STALE);
    CHECK(acquire_frame(consumer.texture, &held) == 0);
    verify_frame(&consumer, 0, 255, 0);
    CHECK(brighton_ios_gl_release(held.lease) == 0);
    consumer_destroy(&consumer);
    /* the kernel can reuse an id for a surface of another size */
    CHECK(brighton_ios_gl_current(second) == 0);
    CHECK(brighton_ios_gl_image_bind(second, 7, 8, 8, &created) == 0 && created == 1);
    CHECK(brighton_ios_gl_image_present(second, 7) == 0);
    CHECK(brighton_ios_gl_image_destroy(7) == 0);
    CHECK(brighton_ios_gl_image_destroy(7) == BRIGHTON_GL_STALE);
    /* an EAGL drawable renders into a host texture, the present copies it upside down into the image */
    {
        static struct ios_memory drawable_memory = {.writable = 32768};
        uint32_t answer = 0;
        GLuint renderbuffer = 0, drawable_framebuffer = 0, view = 0, view_framebuffer = 0;
        CHECK(brighton_ios_gl_current(second) == 0);
        glGenRenderbuffers(1, &renderbuffer);
        glGenFramebuffers(1, &drawable_framebuffer);
        glBindRenderbuffer(GL_RENDERBUFFER, 0);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_ATTACH, 500, 4, 4) == BRIGHTON_GL_ARGUMENT);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_PRESENT, 500, 4, 4) == BRIGHTON_GL_STALE);
        CHECK(brighton_ios_gl_drawable(second, 4, 500, 4, 4) == BRIGHTON_GL_ARGUMENT);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_ATTACH, 500, 0, 4) == BRIGHTON_GL_ARGUMENT);
        glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_ATTACH, 500, 4, 4) == 0);
        glBindFramebuffer(GL_FRAMEBUFFER, drawable_framebuffer);
        const uint32_t attach[] = {GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer};
        CHECK(brighton_ios_gl_execute(second, 679, attach, 4, ios_transfer, &drawable_memory, &answer) == 0);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        const uint32_t width_query[] = {GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, 0x100}, format_query[] = {GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, 0x104};
        CHECK(brighton_ios_gl_execute(second, 670, width_query, 3, ios_transfer, &drawable_memory, &answer) == 0);
        CHECK(drawable_memory.bytes[0x100] == 4);
        CHECK(brighton_ios_gl_execute(second, 670, format_query, 3, ios_transfer, &drawable_memory, &answer) == 0);
        CHECK(drawable_memory.bytes[0x104] == 0x58 && drawable_memory.bytes[0x105] == 0x80);
        glClearColor(0, 1, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glEnable(GL_SCISSOR_TEST);
        glScissor(0, 0, 4, 1);
        glClearColor(1, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glDisable(GL_SCISSOR_TEST);
        glViewport(1, 2, 3, 2);
        glUseProgram(0);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_PRESENT, 500, 4, 4) == 0);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_PRESENT, 500, 8, 4) == BRIGHTON_GL_STALE);
        GLint restored = 0, box[4] = {0};
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &restored);
        glGetIntegerv(GL_VIEWPORT, box);
        CHECK(glGetError() == GL_NO_ERROR && (GLuint)restored == drawable_framebuffer && !glIsEnabled(GL_SCISSOR_TEST));
        CHECK(box[0] == 1 && box[1] == 2 && box[2] == 3 && box[3] == 2);
        glGenTextures(1, &view);
        glBindTexture(GL_TEXTURE_2D, view);
        CHECK(brighton_ios_gl_image_bind(second, 500, 4, 4, &created) == 0 && created == 0);
        glGenFramebuffers(1, &view_framebuffer);
        glBindFramebuffer(GL_FRAMEBUFFER, view_framebuffer);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, view, 0);
        uint8_t top[4] = {0}, bottom[4] = {0};
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, top);
        glReadPixels(3, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, bottom);
        /* the picture's top row is the image's first row, the app drew its red row at the bottom */
        CHECK(top[0] == 0 && top[1] == 255 && bottom[0] == 255 && bottom[1] == 0 && bottom[3] == 255);
        CHECK(brighton_ios_gl_drawable(second, BRIGHTON_GL_DRAWABLE_DETACH, 0, 0, 0) == 0);
        CHECK(brighton_ios_gl_execute(second, 670, width_query, 3, ios_transfer, &drawable_memory, &answer) == 0);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &view_framebuffer);
        glDeleteFramebuffers(1, &drawable_framebuffer);
        glDeleteTextures(1, &view);
        glDeleteRenderbuffers(1, &renderbuffer);
        glBindTexture(GL_TEXTURE_2D, texture[1]);
        CHECK(brighton_ios_gl_image_destroy(500) == 0);
    }
    /* more ids than the table holds evicts the least recently bound */
    for (uint32_t key = 100; key < 100 + 208; key++) CHECK(brighton_ios_gl_image_bind(second, key, 4, 4, &created) == 0);
    CHECK(brighton_ios_gl_image_destroy(100) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_image_destroy(307) == 0);
    for (uint32_t key = 116; key < 307; key++) CHECK(brighton_ios_gl_image_destroy(key) == 0);
    glDeleteFramebuffers(1, &framebuffer[1]);
    glDeleteTextures(1, &texture[1]);
    CHECK(brighton_ios_gl_current(first) == 0);
    glDeleteFramebuffers(1, &framebuffer[0]);
    glDeleteTextures(1, &texture[0]);
    CHECK(brighton_ios_gl_destroy(second) == 0);
}

static void image_upload_sync_test(void) {
    uint32_t writer = 0, reader = 0, created = 0;
    CHECK(brighton_ios_gl_create(0, &writer) == 0);
    GLuint writer_texture, reader_texture, framebuffer;
    glGenTextures(1, &writer_texture);
    glBindTexture(GL_TEXTURE_2D, writer_texture);
    CHECK(brighton_ios_gl_image_bind(writer, 9000, 256, 256, &created) == 0);
    CHECK(brighton_ios_gl_create(0, &reader) == 0);
    glGenTextures(1, &reader_texture);
    glGenFramebuffers(1, &framebuffer);
    glBindTexture(GL_TEXTURE_2D, reader_texture);
    CHECK(brighton_ios_gl_image_bind(reader, 9000, 256, 256, &created) == 0 && created == 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, reader_texture, 0);
    uint8_t *pixels = malloc(256 * 256 * 4);
    CHECK(pixels);
    for (unsigned frame = 0; frame < 32; frame++) {
        for (unsigned i = 0; i < 256 * 256; i++) {
            pixels[i * 4] = frame;
            pixels[i * 4 + 1] = 70;
            pixels[i * 4 + 2] = 255 - frame;
            pixels[i * 4 + 3] = 255;
        }
        CHECK(brighton_ios_gl_current(writer) == 0);
        CHECK(brighton_ios_gl_image_upload(writer, 9000, pixels, 1024, 256, 256, 0) == 0);
        CHECK(brighton_ios_gl_image_bind(reader, 9000, 256, 256, &created) == 0 && created == 0);
        uint8_t pixel[4] = {0};
        glReadPixels(255, 255, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        CHECK(glGetError() == GL_NO_ERROR && pixel[0] == frame && pixel[1] == 70 && pixel[2] == 255 - frame && pixel[3] == 255);
    }
    free(pixels);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &reader_texture);
    CHECK(brighton_ios_gl_destroy(reader) == 0);
    CHECK(brighton_ios_gl_current(writer) == 0);
    glDeleteTextures(1, &writer_texture);
    CHECK(brighton_ios_gl_image_destroy(9000) == 0);
    CHECK(brighton_ios_gl_destroy(writer) == 0);
}

/* an upload sends the whole surface in the formats the ios uses */
/* what the gpu drew into an image reaches the ios cpu as BGRA rows in the upload's order, with the ios row pitch, and
   the ios bindings and pack state stay as they were */
static void image_read_test(void) {
    uint32_t context = 0, created = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint texture, framebuffer, other;
    glGenTextures(1, &texture);
    glGenTextures(1, &other);
    glGenFramebuffers(1, &framebuffer);
    glBindTexture(GL_TEXTURE_2D, texture);
    CHECK(brighton_ios_gl_image_bind(context, 9300, 32, 16, &created) == 0 && created == 1);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    /* rows 0 to 7 red, 8 to 15 blue, as an ios framebuffer draw would leave them */
    glViewport(0, 0, 32, 16);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 0, 32, 8);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glScissor(0, 8, 32, 8);
    glClearColor(0, 0, 1, 0.5f);
    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_SCISSOR_TEST);
    glBindTexture(GL_TEXTURE_2D, other);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    const uint32_t stride = 32 * 4 + 16;
    uint8_t *pixels = calloc(stride, 16);
    CHECK(pixels);
    CHECK(brighton_ios_gl_image_read(context, 9300, pixels, stride, 32, 16, BRIGHTON_GL_IMAGE_BGRA) == 0);
    /* BGRA: red is byte 2, blue byte 0 */
    CHECK(pixels[2] == 255 && pixels[1] == 0 && pixels[0] == 0 && pixels[3] == 255);
    CHECK(pixels[7 * stride + 31 * 4 + 2] == 255);
    const uint8_t *blue = pixels + 8 * stride + 5 * 4;
    CHECK(blue[0] == 255 && blue[2] == 0 && blue[3] >= 127 && blue[3] <= 128);
    /* the row padding is the ios's own and is not written */
    CHECK(pixels[32 * 4] == 0 && pixels[stride - 1] == 0);
    GLint bound = 0, alignment = 0, read = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read);
    CHECK(bound == (GLint)other && alignment == 1 && read == (GLint)framebuffer);
    CHECK(brighton_ios_gl_image_read(context, 9300, pixels, stride, 32, 16, BRIGHTON_GL_IMAGE_L8) == BRIGHTON_GL_UNSUPPORTED);
    CHECK(brighton_ios_gl_image_read(context, 9300, pixels, 32 * 4 + 2, 32, 16, BRIGHTON_GL_IMAGE_BGRA) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_read(context, 9300, pixels, stride, 16, 16, BRIGHTON_GL_IMAGE_BGRA) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_read(context, 9399, pixels, stride, 32, 16, BRIGHTON_GL_IMAGE_BGRA) == BRIGHTON_GL_STALE);
    CHECK(glGetError() == GL_NO_ERROR);
    free(pixels);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    glDeleteTextures(1, &other);
    CHECK(brighton_ios_gl_image_destroy(9300) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

/* IOSurface storage is expanded RGBA even when the texture previously held ES2 luminance alpha */
static void image_sampler_test(void) {
    uint32_t context = 0, created = 0;
    struct ios_memory memory = { .writable = sizeof(memory.bytes) };
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint program = glCreateProgram();
    GLuint vertex = ios_shader(context, &memory, GL_VERTEX_SHADER,
        "#version 300 es\nvoid main(){vec2 p=vec2(float((gl_VertexID<<1)&2),float(gl_VertexID&2));gl_Position=vec4(p*2.0-1.0,0,1);}");
    GLuint fragment = ios_shader(context, &memory, GL_FRAGMENT_SHADER,
        "#version 300 es\nprecision highp float;uniform sampler2D image;out vec4 color;void main(){color=texture(image,gl_FragCoord.xy/vec2(3,1));}");
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    CHECK(linked);
    glUseProgram(program);
    glUniform1i(glGetUniformLocation(program, "image"), 0);
    glViewport(0, 0, 3, 1);
    GLuint output_texture, framebuffer;
    glGenTextures(1, &output_texture);
    glBindTexture(GL_TEXTURE_2D, output_texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 3, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, output_texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    const uint8_t labels[] = {0, 0, 255, 128, 255, 255};
    memcpy(memory.bytes + 0x100, labels, sizeof(labels));
    for (unsigned import = 0; import < 2; import++) {
        GLuint texture;
        glGenTextures(1, &texture);
        glBindTexture(GL_TEXTURE_2D, texture);
        ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D, 0, GL_LUMINANCE_ALPHA,
            3, 1, 0, GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE, 0x100}, 9);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        /* wide ES2 luminance alpha uses explicit swizzles on ES3 hosts */
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_A, GL_GREEN);
        CHECK(brighton_ios_gl_image_bind(context, 9191, 3, 1, &created) == 0 && created == (import == 0));
        if (!import) CHECK(brighton_ios_gl_image_upload(context, 9191, labels, 6, 3, 1, BRIGHTON_GL_IMAGE_LA8) == 0);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        uint8_t pixel[12] = {0};
        glReadPixels(0, 0, 3, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        CHECK(pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 0);
        if (pixel[7] != 128) fprintf(stderr, "label sample: %u %u %u %u, import %u\n", pixel[4], pixel[5], pixel[6], pixel[7], import);
        CHECK(pixel[4] == 255 && pixel[5] == 255 && pixel[6] == 255 && pixel[7] == 128);
        CHECK(pixel[8] == 255 && pixel[9] == 255 && pixel[10] == 255 && pixel[11] == 255);
        glDeleteTextures(1, &texture);
    }
    glDeleteProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &output_texture);
    CHECK(brighton_ios_gl_image_destroy(9191) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

static void image_upload_test(void) {
    uint32_t context = 0, created = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint texture, framebuffer;
    glGenTextures(1, &texture);
    glGenFramebuffers(1, &framebuffer);
    glBindTexture(GL_TEXTURE_2D, texture);
    CHECK(brighton_ios_gl_image_bind(context, 9100, 64, 64, &created) == 0 && created == 1);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    uint8_t *pixels = malloc(64 * 64 * 4);
    CHECK(pixels);
    for (unsigned i = 0; i < 64 * 64; i++) { pixels[i * 4] = 1; pixels[i * 4 + 1] = 2; pixels[i * 4 + 2] = 3; pixels[i * 4 + 3] = 255; }
    uint8_t pixel[4];
    CHECK(brighton_ios_gl_image_upload(context, 9100, pixels, 256, 64, 64, BRIGHTON_GL_IMAGE_RGBA) == 0);
    glReadPixels(5, 63, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 1 && pixel[1] == 2 && pixel[2] == 3);
    /* every upload sends the whole surface, a host-only mark does not survive it and a changed row arrives */
    const uint8_t mark[4] = {200, 100, 50, 255};
    glTexSubImage2D(GL_TEXTURE_2D, 0, 5, 10, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, mark);
    for (unsigned x = 0; x < 64; x++) { pixels[(40 * 64 + x) * 4] = 9; pixels[(40 * 64 + x) * 4 + 1] = 8; pixels[(40 * 64 + x) * 4 + 2] = 7; }
    CHECK(brighton_ios_gl_image_upload(context, 9100, pixels, 256, 64, 64, BRIGHTON_GL_IMAGE_RGBA) == 0);
    glReadPixels(5, 40, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 9 && pixel[1] == 8 && pixel[2] == 7);
    glReadPixels(5, 39, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 1 && pixel[1] == 2 && pixel[2] == 3);
    glReadPixels(5, 10, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 1 && pixel[1] == 2 && pixel[2] == 3);
    /* a rejected format and a narrow stride change nothing */
    CHECK(brighton_ios_gl_image_upload(context, 9100, pixels, 256, 64, 64, BRIGHTON_GL_IMAGE_LAST + 1) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_upload(context, 9100, pixels, 63, 64, 64, BRIGHTON_GL_IMAGE_L8) == BRIGHTON_GL_ARGUMENT);
    /* luminance rows are one byte wide and padded */
    uint8_t *gray = malloc(64 * 70);
    CHECK(gray);
    memset(gray, 0x40, 64 * 70);
    CHECK(brighton_ios_gl_image_upload(context, 9100, gray, 70, 64, 64, BRIGHTON_GL_IMAGE_L8) == 0);
    glReadPixels(5, 10, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0x40 && pixel[1] == 0x40 && pixel[2] == 0x40 && pixel[3] == 255);
    CHECK(glGetError() == GL_NO_ERROR);
    free(gray);
    /* luminance alpha rows hold two bytes per pixel, the label coverage stays in alpha and the colour does not go black */
    uint8_t *labels = malloc(64 * 130);
    CHECK(labels);
    memset(labels, 0, 64 * 130);
    labels[0] = 0xFF; labels[1] = 0x80;
    labels[2] = 0xC0; labels[3] = 0x00;
    labels[4] = 0x20; labels[5] = 0xFF;
    CHECK(brighton_ios_gl_image_upload(context, 9100, labels, 127, 64, 64, BRIGHTON_GL_IMAGE_LA8) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_upload(context, 9100, labels, 130, 64, 64, BRIGHTON_GL_IMAGE_LA8) == 0);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0xFF && pixel[1] == 0xFF && pixel[2] == 0xFF && pixel[3] == 0x80);
    glReadPixels(1, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0xC0 && pixel[1] == 0xC0 && pixel[2] == 0xC0 && pixel[3] == 0x00);
    glReadPixels(2, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0x20 && pixel[1] == 0x20 && pixel[2] == 0x20 && pixel[3] == 0xFF);
    /* the second row starts at the padded stride */
    labels[130] = 0x55; labels[131] = 0x66;
    CHECK(brighton_ios_gl_image_upload(context, 9100, labels, 130, 64, 64, BRIGHTON_GL_IMAGE_LA8) == 0);
    glReadPixels(0, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0x55 && pixel[1] == 0x55 && pixel[2] == 0x55 && pixel[3] == 0x66);
    CHECK(glGetError() == GL_NO_ERROR);
    free(labels);
    /* 16LE555 rows have two bytes per pixel, red in bits 10 to 14 */
    uint8_t *small = calloc(128 * 64, 1);
    CHECK(small);
    small[0] = 0x00; small[1] = 0x7C;
    small[2] = 0x1F; small[3] = 0x00;
    CHECK(brighton_ios_gl_image_upload(context, 9100, small, 66, 64, 64, BRIGHTON_GL_IMAGE_X1R5G5B5) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_image_upload(context, 9100, small, 128, 64, 64, BRIGHTON_GL_IMAGE_X1R5G5B5) == 0);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);
    glReadPixels(1, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 255 && pixel[3] == 255);
    CHECK(glGetError() == GL_NO_ERROR);
    free(small);
    free(pixels);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    CHECK(brighton_ios_gl_image_destroy(9100) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

static void displayed_image_cache_test(void) {
    uint32_t context = 0, created = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint textures[4], framebuffers[3];
    glGenTextures(4, textures);
    glGenFramebuffers(3, framebuffers);
    for (unsigned i = 0; i < 3; i++) {
        glBindTexture(GL_TEXTURE_2D, textures[i]);
        CHECK(brighton_ios_gl_image_bind(context, 3000 + i, 4, 4, &created) == 0 && created == 1);
        image_attach_and_clear(context, 3000 + i, textures[i], framebuffers[i], i == 0, i == 1, i == 2);
        CHECK(brighton_ios_gl_image_present(context, 3000 + i) == 0);
    }
    glBindTexture(GL_TEXTURE_2D, textures[3]);
    for (uint32_t key = 4000; key < 4208; key++) CHECK(brighton_ios_gl_image_bind(context, key, 4, 4, &created) == 0);
    for (unsigned i = 0; i < 3; i++) {
        CHECK(brighton_ios_gl_image_present(context, 3000 + i) == 0);
        glBindTexture(GL_TEXTURE_2D, textures[i]);
        CHECK(brighton_ios_gl_image_bind(context, 3000 + i, 4, 4, &created) == 0 && created == 0);
    }
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame frame = {0};
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 0, 0, 255);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    consumer_destroy(&consumer);
    /* android recreates its surface while iOS still displays the same image */
    consumer = consumer_create();
    CHECK(brighton_ios_gl_acquire(consumer.texture, &frame) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_repeat() == 0);
    CHECK(acquire_frame(consumer.texture, &frame) == 0);
    verify_frame(&consumer, 0, 0, 255);
    CHECK(brighton_ios_gl_repeat() == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_release(frame.lease) == 0);
    consumer_destroy(&consumer);
    CHECK(brighton_ios_gl_current(context) == 0);
    glBindTexture(GL_TEXTURE_2D, textures[3]);
    for (uint32_t key = 5000; key < 5189; key++) {
        CHECK(brighton_ios_gl_image_bind(context, key, 4, 4, &created) == 0);
        CHECK(brighton_ios_gl_image_present(context, key) == 0);
    }
    CHECK(brighton_ios_gl_image_bind(context, 6000, 4, 4, &created) == BRIGHTON_GL_CAPACITY && created == 0);
    for (uint32_t key = 5000; key < 5189; key++) CHECK(brighton_ios_gl_image_destroy(key) == 0);
    for (unsigned i = 0; i < 3; i++) CHECK(brighton_ios_gl_image_destroy(3000 + i) == 0);
    for (uint32_t key = 4000; key < 4208; key++) {
        int result = brighton_ios_gl_image_destroy(key);
        CHECK(result == 0 || result == BRIGHTON_GL_STALE);
    }
    glDeleteFramebuffers(3, framebuffers);
    glDeleteTextures(4, textures);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

static void ios_sync_test(void) {
    struct ios_memory memory = {.writable = 8192};
    uint32_t parent = 0, child = 0, other = 0, output = 17;
    CHECK(brighton_ios_gl_create(0, &parent) == 0);
    CHECK(brighton_ios_gl_create(parent, &child) == 0);
    CHECK(brighton_ios_gl_create(0, &other) == 0);
    CHECK(brighton_ios_gl_arity(908) == 4 && brighton_ios_gl_arity(909) == 4);
    const uint32_t fence_sync[] = {0x9117, 0};
    uint32_t sync = ios_call(parent, &memory, 905, fence_sync, 2);
    const uint32_t only[] = {sync}, poll[] = {sync, 0, 0, 0};
    const uint32_t server[] = {sync, 0, UINT32_MAX, UINT32_MAX};
    uint32_t polled = ios_call(parent, &memory, 908, poll, 4);
    CHECK(polled == 0x911A || polled == 0x911B || polled == 0x911C);
    ios_call(parent, &memory, 90, NULL, 0);
    CHECK(ios_call(child, &memory, 906, only, 1) == 1);
    CHECK(ios_call(other, &memory, 906, only, 1) == 0);
    CHECK(ios_call(other, &memory, 908, poll, 4) == 0x911D);
    CHECK(ios_call(other, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(child, &memory, 909, server, 4);
    const uint32_t bad_flags[] = {sync, 2, 0, 0}, bad_server_flags[] = {sync, 1, UINT32_MAX, UINT32_MAX};
    const uint32_t bad_timeout[] = {sync, 0, UINT32_MAX, 0};
    CHECK(ios_call(child, &memory, 908, bad_flags, 4) == 0x911D);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(child, &memory, 909, bad_server_flags, 4);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(child, &memory, 909, bad_timeout, 4);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    CHECK(brighton_ios_gl_execute(child, 908, poll, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    const uint32_t invalid_condition[] = {0x1234, 0};
    CHECK(ios_call(child, &memory, 905, invalid_condition, 2) == 0);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    const uint32_t status[] = {sync, 0x9114, 1, 0x100, 0x104};
    ios_call(child, &memory, 911, status, 5);
    uint32_t value = 0;
    memcpy(&value, memory.bytes + 0x104, 4);
    CHECK(value == 0x9118 || value == 0x9119);
    const uint32_t invalid_status[] = {sync, 0x1234, 1, 0x100, 0x104};
    memset(memory.bytes + 0x100, 0xA5, 8);
    ios_call(child, &memory, 911, invalid_status, 5);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    for (unsigned i = 0x100; i < 0x108; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t protected_status[] = {sync, 0x9114, 1, 0x100, memory.writable - 2};
    CHECK(brighton_ios_gl_execute(child, 911, protected_status, 5, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(memory.bytes[0x100] == 0xA5);
    const uint32_t protected_length[] = {sync, 0x9114, 1, memory.writable - 2, 0x104};
    CHECK(brighton_ios_gl_execute(child, 911, protected_length, 5, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(memory.bytes[0x104] == 0xA5);
    const uint32_t no_values[] = {sync, 0x9114, 0, 0x100, 0};
    ios_call(child, &memory, 911, no_values, 5);
    memcpy(&value, memory.bytes + 0x100, 4);
    CHECK(value == 0 && memory.bytes[0x104] == 0xA5);
    memcpy(memory.bytes + 0x800, "frame", 6);
    const uint32_t sync_label[] = {0x8A53, sync, 0, 0x800};
    ios_call(parent, &memory, 806, sync_label, 4);
    CHECK(brighton_ios_gl_destroy(parent) == 0);
    CHECK(ios_call(child, &memory, 906, only, 1) == 1);
    const uint32_t read_label[] = {0x8A53, sync, 16, 0x810, 0x820};
    ios_call(child, &memory, 807, read_label, 5);
    memcpy(&value, memory.bytes + 0x810, 4);
    CHECK(value == 5 && !strcmp((char *)memory.bytes + 0x820, "frame"));
    const uint32_t wait[] = {sync, 1, 0, 1};
    uint32_t waited = ios_call(child, &memory, 908, wait, 4);
    CHECK(waited == 0x911A || waited == 0x911C);
    ios_call(child, &memory, 911, status, 5);
    memcpy(&value, memory.bytes + 0x104, 4);
    CHECK(value == 0x9119);
    ios_call(child, &memory, 907, only, 1);
    CHECK(ios_call(child, &memory, 906, only, 1) == 0);
    memset(memory.bytes + 0x810, 0xA5, 32);
    ios_call(child, &memory, 807, read_label, 5);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    CHECK(memory.bytes[0x810] == 0xA5 && memory.bytes[0x820] == 0xA5);
    ios_call(child, &memory, 907, (const uint32_t[]){0}, 1);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_NO_ERROR);
    uint32_t replacement = ios_call(child, &memory, 905, fence_sync, 2);
    CHECK(replacement != sync);
    CHECK(ios_call(child, &memory, 908, poll, 4) == 0x911D);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_VALUE);

    /* vector queries write 64-bit elements and preserve pending host errors */
    glViewport(-3, -5, 9, 7);
    glEnable(0x1234);
    const uint32_t viewport[] = {GL_VIEWPORT, 0x200};
    ios_call(child, &memory, 910, viewport, 2);
    int64_t wide[4];
    memcpy(wide, memory.bytes + 0x200, sizeof(wide));
    CHECK(wide[0] == -3 && wide[1] == -5 && wide[2] == 9 && wide[3] == 7);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    const uint32_t invalid_integer[] = {0x1234, 0x200};
    memset(memory.bytes + 0x200, 0xA5, 32);
    ios_call(child, &memory, 910, invalid_integer, 2);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    for (unsigned i = 0x200; i < 0x220; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t protected_viewport[] = {GL_VIEWPORT, memory.writable - 16};
    memset(memory.bytes + memory.writable - 16, 0xA5, 32);
    CHECK(brighton_ios_gl_execute(child, 910, protected_viewport, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    for (uint32_t i = memory.writable - 16; i < memory.writable + 16; i++) CHECK(memory.bytes[i] == 0xA5);
    const uint32_t modelview[] = {0xBA6, 0x400};
    ios_call(child, &memory, 910, modelview, 2);
    int64_t matrix[16];
    memcpy(matrix, memory.bytes + 0x400, sizeof(matrix));
    for (unsigned i = 0; i < 16; i++) CHECK(matrix[i] == (i % 5 == 0));
    const uint32_t formats[] = {GL_COMPRESSED_TEXTURE_FORMATS, 0x600};
    ios_call(child, &memory, 910, formats, 2);
    const uint32_t max_timeout[] = {0x9111, 0x200};
    ios_call(child, &memory, 910, max_timeout, 2);
    int64_t maximum;
    memcpy(&maximum, memory.bytes + 0x200, 8);
    CHECK(maximum == INT64_MAX);

    /* APPLE_fence tests real completion, including never-set and reset names */
    const uint32_t generate[] = {1, 0x100}, one[] = {1};
    ios_call(child, &memory, 463, generate, 2);
    CHECK(ios_call(child, &memory, 467, one, 1) == 1);
    ios_call(child, &memory, 465, one, 1);
    ios_call(child, &memory, 465, one, 1);
    ios_call(child, &memory, 468, one, 1);
    CHECK(ios_call(child, &memory, 467, one, 1) == 1);
    const uint32_t fence_object[] = {0x8A0B, 1};
    CHECK(ios_call(child, &memory, 469, fence_object, 2) == 1);
    ios_call(child, &memory, 470, fence_object, 2);
    ios_call(child, &memory, 464, generate, 2);
    CHECK(ios_call(child, &memory, 467, one, 1) == 1);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    const uint32_t multisample[] = {GL_RENDERBUFFER, 4, GL_RGBA4, 4, 4};
    ios_call(child, &memory, 756, multisample, 5);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    for (unsigned i = 1; i < 256; i++) CHECK(ios_call(child, &memory, 905, fence_sync, 2) != 0);
    CHECK(brighton_ios_gl_execute(child, 905, fence_sync, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_CAPACITY && output == 0);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(ios_call(other, &memory, 906, &replacement, 1) == 0);
    CHECK(brighton_ios_gl_destroy(other) == 0);
}

static void ios_drawable_formats_test(void) {
    struct ios_memory memory = {.writable = 8192};
    uint32_t context = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    printf("drawable test renderer: %s\n", glGetString(GL_RENDERER));
    GLuint renderbuffer = 0, framebuffer = 0;
    glGenRenderbuffers(1, &renderbuffer);
    glGenFramebuffers(1, &framebuffer);
    struct consumer consumer = consumer_create();
    const uint32_t operations[] = {BRIGHTON_GL_DRAWABLE_ATTACH_RGB565, BRIGHTON_GL_DRAWABLE_ATTACH, BRIGHTON_GL_DRAWABLE_ATTACH_RGB565};
    const GLenum queries[] = {GL_RENDERBUFFER_WIDTH, GL_RENDERBUFFER_HEIGHT, GL_RENDERBUFFER_INTERNAL_FORMAT,
        GL_RENDERBUFFER_RED_SIZE, GL_RENDERBUFFER_GREEN_SIZE, GL_RENDERBUFFER_BLUE_SIZE, GL_RENDERBUFFER_ALPHA_SIZE,
        GL_RENDERBUFFER_DEPTH_SIZE, GL_RENDERBUFFER_STENCIL_SIZE, GL_RENDERBUFFER_SAMPLES};
    for (unsigned pass = 0; pass < 3; pass++) {
        CHECK(brighton_ios_gl_current(context) == 0);
        glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
        const int rgb565 = operations[pass] == BRIGHTON_GL_DRAWABLE_ATTACH_RGB565;
        uint32_t key = 600 + pass;
        CHECK(brighton_ios_gl_drawable(context, operations[pass], key, 4, 4) == 0);
        const uint32_t expected[] = {4, 4, rgb565 ? GL_RGB565 : GL_RGBA8, rgb565 ? 5 : 8, rgb565 ? 6 : 8,
            rgb565 ? 5 : 8, rgb565 ? 0 : 8, 0, 0, 0};
        for (unsigned i = 0; i < sizeof(queries) / sizeof(queries[0]); i++) {
            ios_call(context, &memory, 670, (const uint32_t[]){GL_RENDERBUFFER, queries[i], 0x100}, 3);
            uint32_t value = 0;
            memcpy(&value, memory.bytes + 0x100, 4);
            CHECK(value == expected[i]);
        }
        glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
        ios_call(context, &memory, 679, (const uint32_t[]){GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer}, 4);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        glBindRenderbuffer(GL_RENDERBUFFER, 0);
        const uint32_t attachment_type[] = {GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, 0x110};
        const uint32_t attachment_name[] = {GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, 0x114};
        ios_call(context, &memory, 680, attachment_type, 4);
        ios_call(context, &memory, 680, attachment_name, 4);
        uint32_t type, name;
        memcpy(&type, memory.bytes + 0x110, 4);
        memcpy(&name, memory.bytes + 0x114, 4);
        CHECK(type == GL_RENDERBUFFER && name == renderbuffer);
        ios_call(context, &memory, 680, (const uint32_t[]){GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL, 0x114}, 4);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
        memcpy(&name, memory.bytes + 0x114, 4);
        CHECK(name == renderbuffer);
        const GLenum components[] = {GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE, GL_FRAMEBUFFER_ATTACHMENT_GREEN_SIZE,
            GL_FRAMEBUFFER_ATTACHMENT_BLUE_SIZE, GL_FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE};
        for (unsigned i = 0; i < 4; i++) {
            GLint value = 0;
            glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, components[i], &value);
            CHECK((uint32_t)value == expected[i + 3]);
        }
        glDisable(GL_DITHER);
        glClearColor(0.5f, 0.25f, 0.75f, 0.25f);
        glClear(GL_COLOR_BUFFER_BIT);
        uint8_t source[4] = {0};
        glReadPixels(0, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, source);
        CHECK(abs((int)source[0] - (rgb565 ? 132 : 128)) <= 1);
        CHECK(abs((int)source[1] - (rgb565 ? 65 : 64)) <= 1);
        CHECK(abs((int)source[2] - (rgb565 ? 189 : 191)) <= 1);
        CHECK(abs((int)source[3] - (rgb565 ? 255 : 64)) <= 1);
        glEnable(GL_SCISSOR_TEST);
        glScissor(0, 0, 4, 1);
        glClearColor(1, 0, 0, 0.5f);
        glClear(GL_COLOR_BUFFER_BIT);
        glEnable(GL_BLEND);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        glColorMask(GL_TRUE, GL_FALSE, GL_FALSE, GL_FALSE);
        glViewport(1, 2, 2, 1);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
        CHECK(brighton_ios_gl_drawable(context, BRIGHTON_GL_DRAWABLE_PRESENT, key, 4, 4) == 0);
        GLint bound = 0, viewport[4] = {0};
        GLboolean mask[4] = {0};
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &bound);
        CHECK((GLuint)bound == framebuffer);
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &bound);
        CHECK(bound == 0);
        glGetIntegerv(GL_VIEWPORT, viewport);
        CHECK(viewport[0] == 1 && viewport[1] == 2 && viewport[2] == 2 && viewport[3] == 1);
        glGetBooleanv(GL_COLOR_WRITEMASK, mask);
        CHECK(mask[0] && !mask[1] && !mask[2] && !mask[3] && glIsEnabled(GL_SCISSOR_TEST) && glIsEnabled(GL_BLEND));
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_BLEND);
        CHECK(brighton_ios_gl_image_present(context, key) == 0);
        consumer_current(&consumer);
        struct brighton_gl_frame frame = {0};
        CHECK(acquire_frame(consumer.texture, &frame) == 0);
        CHECK(frame.width == 4 && frame.height == 4 && frame.top_origin == 1);
        glBindFramebuffer(GL_FRAMEBUFFER, consumer.framebuffer);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, consumer.texture, 0);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        uint8_t top[4] = {0}, bottom[4] = {0};
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, top);
        glReadPixels(0, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, bottom);
        for (unsigned i = 0; i < 4; i++) CHECK(abs((int)top[i] - source[i]) <= 1);
        CHECK(bottom[0] == 255 && bottom[1] == 0 && bottom[2] == 0 && abs((int)bottom[3] - (rgb565 ? 255 : 128)) <= 1);
        CHECK(glGetError() == GL_NO_ERROR);
        CHECK(brighton_ios_gl_release(frame.lease) == 0);
    }
    consumer_destroy(&consumer);
    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(brighton_ios_gl_drawable(context, BRIGHTON_GL_DRAWABLE_DETACH, 0, 0, 0) == 0);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteRenderbuffers(1, &renderbuffer);
    for (uint32_t key = 600; key < 603; key++) CHECK(brighton_ios_gl_image_destroy(key) == 0);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("RGB565 and RGBA8 drawable storage, queries, conversion, presentation and state passed");
}

static void ios_msaa_test(void) {
    struct ios_memory memory = {.writable = 8192};
    uint32_t context = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint framebuffers[2], renderbuffers[2];
    ios_call(context, &memory, 674, (const uint32_t[]){2, 0x100}, 2);
    memcpy(framebuffers, memory.bytes + 0x100, 8);
    ios_call(context, &memory, 668, (const uint32_t[]){2, 0x110}, 2);
    memcpy(renderbuffers, memory.bytes + 0x110, 8);
    for (unsigned i = 0; i < 2; i++) {
        ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER, framebuffers[i]}, 2);
        ios_call(context, &memory, 666, (const uint32_t[]){GL_RENDERBUFFER, renderbuffers[i]}, 2);
        ios_call(context, &memory, 756, (const uint32_t[]){GL_RENDERBUFFER, i ? 0 : 4, GL_RGBA8, 16, 16}, 5);
        ios_call(context, &memory, 679, (const uint32_t[]){GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffers[i]}, 4);
        CHECK(ios_call(context, &memory, 675, (const uint32_t[]){GL_FRAMEBUFFER}, 1) == GL_FRAMEBUFFER_COMPLETE);
        ios_call(context, &memory, 670, (const uint32_t[]){GL_RENDERBUFFER, GL_RENDERBUFFER_SAMPLES, 0x200}, 3);
        GLint samples = -1;
        memcpy(&samples, memory.bytes + 0x200, 4);
        CHECK(i ? samples == 0 : samples >= 4);
        glClearColor(i ? 1 : 0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
    }
    ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER, framebuffers[0]}, 2);
    glViewport(0, 0, 16, 16);
    const GLfloat vertices[] = {-1, -1, 1, -1, -1, 1};
    memcpy(memory.bytes + 0x400, vertices, sizeof(vertices));
    ios_call(context, &memory, 73, (const uint32_t[]){0x8074}, 1);
    ios_call(context, &memory, 334, (const uint32_t[]){2, GL_FLOAT, 0, 0x400}, 4);
    ios_call(context, &memory, 65, (const uint32_t[]){GL_TRIANGLES, 0, 3}, 3);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_DRAW_FRAMEBUFFER, framebuffers[1]}, 2);
    ios_call(context, &memory, 104, (const uint32_t[]){GL_READ_FRAMEBUFFER_BINDING, 0x200}, 2);
    uint32_t read = 0;
    memcpy(&read, memory.bytes + 0x200, 4);
    CHECK(read == framebuffers[0]);
    uint32_t surface = 0;
    CHECK(brighton_ios_gl_surface_create(context, 4, 4, &surface) == 0);
    GLint bound = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &bound);
    CHECK((GLuint)bound == framebuffers[0]);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &bound);
    CHECK((GLuint)bound == framebuffers[1]);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 0, 8, 16);
    ios_call(context, &memory, 904, NULL, 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_READ_FRAMEBUFFER, framebuffers[1]}, 2);
    uint8_t pixel[4];
    fixed_pixel(pixel, 2, 2);
    CHECK(pixel[0] == 255 && pixel[1] == 255);
    fixed_pixel(pixel, 12, 2);
    CHECK(pixel[0] == 255 && pixel[1] == 0);
    glDisable(GL_SCISSOR_TEST);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_READ_FRAMEBUFFER, framebuffers[0]}, 2);
    ios_call(context, &memory, 904, NULL, 0);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_READ_FRAMEBUFFER, framebuffers[1]}, 2);
    fixed_pixel(pixel, 7, 8);
    CHECK(pixel[0] > 0 && pixel[0] < 255 && pixel[0] == pixel[1]);
    fixed_pixel(pixel, 14, 14);
    CHECK(pixel[0] == 0 && pixel[1] == 0);
    /* a single-sample source, incomplete target and unequal dimensions are ios GL errors */
    ios_call(context, &memory, 904, NULL, 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_READ_FRAMEBUFFER, framebuffers[0]}, 2);
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffers[1]);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGB565, 8, 16);
    ios_call(context, &memory, 904, NULL, 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGB565, 16, 16);
    ios_call(context, &memory, 904, NULL, 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_READ_FRAMEBUFFER, framebuffers[1]}, 2);
    fixed_pixel(pixel, 2, 2);
    CHECK(pixel[0] == 255 && pixel[1] == 255 && pixel[2] == 255);
    ios_call(context, &memory, 756, (const uint32_t[]){GL_RENDERBUFFER, UINT32_MAX, GL_RGBA8, 16, 16}, 5);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 756, (const uint32_t[]){0x1234, 4, GL_RGBA8, 16, 16}, 5);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    ios_call(context, &memory, 679, (const uint32_t[]){GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, 0}, 4);
    ios_call(context, &memory, 904, NULL, 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_FRAMEBUFFER_OPERATION);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(2, framebuffers);
    glDeleteRenderbuffers(2, renderbuffers);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

static void ios_fixed_extensions_test(void) {
    struct ios_memory memory = {.writable = 8192};
    uint32_t context = 0, output = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint texture = 0, framebuffer = 0;
    glGenTextures(1, &texture);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, texture}, 2);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    glViewport(0, 0, 16, 16);
    glDisable(GL_DITHER);
    glClearColor(0, 0, 0, 1);
    const float quad[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    memcpy(memory.bytes + 0x200, quad, sizeof(quad));
    ios_call(context, &memory, 334, (const uint32_t[]){2, GL_FLOAT, 0, 0x200}, 4);
    ios_call(context, &memory, 73, (const uint32_t[]){0x8074}, 1);
    const uint32_t draw[] = {GL_TRIANGLE_STRIP, 0, 4};
    uint8_t pixel[4];

    /* two palette matrices place the quad at a weighted translation, independent of modelview */
    ios_call(context, &memory, 174, (const uint32_t[]){0x8840}, 1);
    for (unsigned i = 0; i < 2; i++) {
        ios_call(context, &memory, 886, &i, 1);
        ios_call(context, &memory, 157, NULL, 0);
        ios_call(context, &memory, 250, (const uint32_t[]){float_word(0.25f), float_word(0.25f), float_word(1)}, 3);
        ios_call(context, &memory, 309, (const uint32_t[]){float_word(i ? 2 : -2), 0, 0}, 3);
    }
    ios_call(context, &memory, 174, (const uint32_t[]){0x1700}, 1);
    ios_call(context, &memory, 309, (const uint32_t[]){float_word(4), 0, 0}, 3);
    const uint8_t palette_indices[] = {0, 1, 0, 1, 0, 1, 0, 1};
    const float weights[] = {0.25f, 0.75f, 0.25f, 0.75f, 0.25f, 0.75f, 0.25f, 0.75f};
    memcpy(memory.bytes + 0x300, palette_indices, sizeof(palette_indices));
    memcpy(memory.bytes + 0x340, weights, sizeof(weights));
    ios_call(context, &memory, 888, (const uint32_t[]){2, GL_UNSIGNED_BYTE, 0, 0x300}, 4);
    ios_call(context, &memory, 889, (const uint32_t[]){2, GL_FLOAT, 0, 0x340}, 4);
    ios_call(context, &memory, 73, (const uint32_t[]){0x8844}, 1);
    ios_call(context, &memory, 73, (const uint32_t[]){0x86AD}, 1);
    ios_call(context, &memory, 72, (const uint32_t[]){0x8840}, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 10, 8);
    CHECK(pixel[0] == 255 && pixel[1] == 255);
    fixed_pixel(pixel, 3, 8);
    CHECK(pixel[0] == 0);
    ios_call(context, &memory, 64, (const uint32_t[]){0x86AD}, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 10, 8);
    CHECK(pixel[0] == 0);
    ios_call(context, &memory, 73, (const uint32_t[]){0x86AD}, 1);
    CHECK(ios_call(context, &memory, 143, (const uint32_t[]){0x86AD}, 1) == 1);
    ios_call(context, &memory, 886, (const uint32_t[]){9}, 1);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 888, (const uint32_t[]){2, GL_SHORT, 0, 0x300}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    /* VBO palette weights retain their ios offset when queried and in indexed draws */
    /* through the driver, which keeps the size of every buffer for its draw checks */
    GLuint weight_buffer = 0;
    ios_call(context, &memory, 644, (const uint32_t[]){1, 0x100}, 2);
    memcpy(&weight_buffer, memory.bytes + 0x100, 4);
    ios_call(context, &memory, 642, (const uint32_t[]){GL_ARRAY_BUFFER, weight_buffer}, 2);
    ios_call(context, &memory, 646, (const uint32_t[]){GL_ARRAY_BUFFER, sizeof(weights), 0x340, GL_STATIC_DRAW}, 4);
    ios_call(context, &memory, 889, (const uint32_t[]){2, GL_FLOAT, 0, 0}, 4);
    ios_call(context, &memory, 115, (const uint32_t[]){0x86AC, 0x100}, 2);
    uint32_t pointer = 17;
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == 0);
    const uint8_t indices[] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x380, indices, sizeof(indices));
    glClear(GL_COLOR_BUFFER_BIT);
    ios_call(context, &memory, 67, (const uint32_t[]){GL_TRIANGLES, 6, GL_UNSIGNED_BYTE, 0x380}, 4);
    fixed_pixel(pixel, 10, 8);
    CHECK(pixel[0] == 255);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    ios_call(context, &memory, 63, (const uint32_t[]){0x8840}, 1);
    ios_call(context, &memory, 64, (const uint32_t[]){0x8844}, 1);
    ios_call(context, &memory, 64, (const uint32_t[]){0x86AD}, 1);
    ios_call(context, &memory, 157, NULL, 0);
    ios_call(context, &memory, 887, NULL, 0);
    ios_call(context, &memory, 855, (const uint32_t[]){0xBA6, 0x500}, 2);
    int32_t matrix[16];
    memcpy(matrix, memory.bytes + 0x500, 64);
    for (unsigned i = 0; i < 16; i++) CHECK(matrix[i] == (i % 5 == 0 ? 65536 : 0));
    glClearColor(0.25f, 0.5f, 0.75f, 1);
    ios_call(context, &memory, 855, (const uint32_t[]){GL_COLOR_CLEAR_VALUE, 0x500}, 2);
    memcpy(matrix, memory.bytes + 0x500, 16);
    CHECK(matrix[0] == 16384 && matrix[1] == 32768 && matrix[2] == 49152 && matrix[3] == 65536);

    /* every logic operation reads the actual destination, and takes precedence over blending */
    const uint8_t source[] = {0x96, 0x3C, 0xF0, 255}, destination[] = {0x69, 0x5A, 0xCC, 255};
    const uint8_t expected[] = {0x00, 0x00, 0x96, 0x96, 0x69, 0x69, 0xFF, 0xFF,
        0x00, 0x00, 0x96, 0x96, 0x69, 0x69, 0xFF, 0xFF};
    ios_call(context, &memory, 43, (const uint32_t[]){source[0], source[1], source[2], source[3]}, 4);
    ios_call(context, &memory, 72, (const uint32_t[]){0xBF2}, 1);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ZERO, GL_ZERO);
    for (unsigned i = 0; i < 16; i++) {
        glClearColor(destination[0] / 255.0f, destination[1] / 255.0f, destination[2] / 255.0f, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        ios_call(context, &memory, 161, (const uint32_t[]){0x1500 + i}, 1);
        ios_call(context, &memory, 65, draw, 3);
        fixed_pixel(pixel, 2, 2);
        CHECK(pixel[0] == expected[i]);
        CHECK(glIsEnabled(GL_BLEND));
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    }
    ios_call(context, &memory, 161, (const uint32_t[]){0x1234}, 1);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    ios_call(context, &memory, 63, (const uint32_t[]){0xBF2}, 1);
    glDisable(GL_BLEND);
    glClearColor(0, 0, 0, 1);

    /* reduced precision logic operations truncate before combining, with ordered dithering when enabled */
    GLuint color_storage = 0;
    glGenRenderbuffers(1, &color_storage);
    glBindRenderbuffer(GL_RENDERBUFFER, color_storage);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGB565, 16, 16);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, color_storage);
    ios_call(context, &memory, 37, (const uint32_t[]){float_word(0.12f), float_word(0.12f), float_word(0.12f), float_word(1)}, 4);
    ios_call(context, &memory, 72, (const uint32_t[]){0xBF2}, 1);
    ios_call(context, &memory, 161, (const uint32_t[]){0x1503}, 1);
    ios_call(context, &memory, 65, draw, 3);
    fixed_pixel(pixel, 1, 1);
    CHECK(pixel[0] >= 24 && pixel[0] <= 25 && pixel[1] >= 28 && pixel[1] <= 29);
    glEnable(GL_DITHER);
    ios_call(context, &memory, 65, draw, 3);
    unsigned darker = 0, lighter = 0;
    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) {
        fixed_pixel(pixel, x, y);
        CHECK(pixel[0] >= 24 && pixel[0] <= 33);
        if (pixel[0] < 30) darker++; else lighter++;
    }
    CHECK(darker && lighter && glIsEnabled(GL_DITHER));
    ios_call(context, &memory, 63, (const uint32_t[]){0xBF2}, 1);
    glDisable(GL_DITHER);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    glDeleteRenderbuffers(1, &color_storage);
    /* draw texture bypasses matrices, clipping, lighting and client arrays, with per-texture crop */
    GLuint sample = 0;
    glGenTextures(1, &sample);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    const uint8_t texels[] = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255};
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    const int32_t crop[] = {0, 0, 2, 2};
    memcpy(memory.bytes + 0x600, crop, 16);
    ios_call(context, &memory, 305, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 0x600}, 3);
    ios_call(context, &memory, 72, (const uint32_t[]){GL_TEXTURE_2D}, 1);
    ios_call(context, &memory, 292, (const uint32_t[]){0x2300, 0x2200, GL_REPLACE}, 3);
    ios_call(context, &memory, 309, (const uint32_t[]){float_word(100), 0, 0}, 3);
    ios_call(context, &memory, 174, (const uint32_t[]){0x1702}, 1);
    ios_call(context, &memory, 250, (const uint32_t[]){float_word(0.01f), float_word(0.01f), float_word(1)}, 3);
    ios_call(context, &memory, 174, (const uint32_t[]){0x1700}, 1);
    const float equation[] = {1, 0, 0, -1000};
    memcpy(memory.bytes + 0x640, equation, sizeof(equation));
    ios_call(context, &memory, 844, (const uint32_t[]){0x3000, 0x640}, 2);
    ios_call(context, &memory, 72, (const uint32_t[]){0x3000}, 1);
    ios_call(context, &memory, 72, (const uint32_t[]){0xB50}, 1);
    ios_call(context, &memory, 334, (const uint32_t[]){2, GL_FLOAT, 0, sizeof(memory.bytes) - 4}, 4);
    glEnable(GL_CULL_FACE);
    glFrontFace(GL_CW);
    const uint32_t slots[] = {890, 891, 892, 893, 894, 895, 896, 897};
    for (unsigned i = 0; i < 8; i++) {
        uint32_t slot = slots[i], args[5] = {4, 5, 0, 4, 4};
        int vector = slot == 893 || slot == 894 || slot == 895 || slot == 897;
        for (unsigned j = 0; j < 5; j++) {
            if (slot == 892 || slot == 895) args[j] <<= 16;
            else if (slot == 896 || slot == 897) args[j] = float_word((float)args[j]);
        }
        if (slot == 893) {
            const int16_t small[] = {4, 5, 0, 4, 4};
            memcpy(memory.bytes + 0x680, small, sizeof(small));
        } else memcpy(memory.bytes + 0x680, args, sizeof(args));
        glClear(GL_COLOR_BUFFER_BIT);
        ios_call(context, &memory, slot, vector ? (const uint32_t[]){0x680} : args, vector ? 1 : 5);
        fixed_pixel(pixel, 4, 5); CHECK(pixel[0] == 255 && pixel[1] == 0);
        fixed_pixel(pixel, 6, 5); CHECK(pixel[0] == 0 && pixel[1] == 255);
        fixed_pixel(pixel, 4, 7); CHECK(pixel[0] == 0 && pixel[2] == 255);
        fixed_pixel(pixel, 0, 0); CHECK(pixel[0] == 0 && pixel[1] == 0);
        CHECK(glIsEnabled(GL_CULL_FACE) && glIsEnabled(0x3000));
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    }
    ios_call(context, &memory, 891, (const uint32_t[]){0, 0, 0, 0, 4}, 5);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    CHECK(brighton_ios_gl_execute(context, 897, (const uint32_t[]){sizeof(memory.bytes) - 12}, 1, ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    const int32_t flipped[] = {2, 0, -2, 2};
    memcpy(memory.bytes + 0x600, flipped, 16);
    ios_call(context, &memory, 305, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 0x600}, 3);
    ios_call(context, &memory, 891, (const uint32_t[]){4, 5, 0, 4, 4}, 5);
    fixed_pixel(pixel, 4, 5); CHECK(pixel[0] == 0 && pixel[1] == 255);
    ios_call(context, &memory, 115, (const uint32_t[]){0x808E, 0x100}, 2);
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == sizeof(memory.bytes) - 4);
    ios_call(context, &memory, 858, (const uint32_t[]){0x2300, 0x2200, 0x100}, 3);
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == GL_REPLACE);
    ios_call(context, &memory, 859, (const uint32_t[]){GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, 0x100}, 3);
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == GL_NEAREST);
    ios_call(context, &memory, 104, (const uint32_t[]){0x8846, 0x100}, 2);
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == 2);
    ios_call(context, &memory, 104, (const uint32_t[]){0x889E, 0x100}, 2);
    memcpy(&pointer, memory.bytes + 0x100, 4);
    CHECK(pointer == weight_buffer);
    ios_call(context, &memory, 856, (const uint32_t[]){0x4000, 0x1201, 0x740}, 3);
    memcpy(matrix, memory.bytes + 0x740, 16);
    CHECK(matrix[0] == 65536 && matrix[3] == 65536);
    ios_call(context, &memory, 857, (const uint32_t[]){GL_BACK, 0x1201, 0x740}, 3);
    memcpy(matrix, memory.bytes + 0x740, 16);
    CHECK(matrix[0] >= 52428 && matrix[0] <= 52429 && matrix[3] == 65536);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    /* crop survives creator destruction and deletion while a shared context keeps the old object bound */
    uint32_t child = 0;
    CHECK(brighton_ios_gl_create(context, &child) == 0);
    ios_call(child, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    ios_call(child, &memory, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 0x700}, 3);
    CHECK(!memcmp(memory.bytes + 0x700, flipped, 16));
    CHECK(brighton_ios_gl_current(context) == 0);
    memcpy(memory.bytes + 0x710, &sample, 4);
    ios_call(context, &memory, 59, (const uint32_t[]){1, 0x710}, 2);
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, sample}, 2);
    ios_call(context, &memory, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 0x700}, 3);
    CHECK(!memory.bytes[0x700] && !memory.bytes[0x708]);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    glDeleteBuffers(1, &weight_buffer);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    ios_call(child, &memory, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 0x700}, 3);
    CHECK(!memcmp(memory.bytes + 0x700, flipped, 16));
    CHECK(brighton_ios_gl_destroy(child) == 0);
}

/* the ios glFinish is a fence: fences, syncs and other contexts must still see the work before it as complete */
static void ios_deferred_finish_test(void) {
    struct ios_memory memory = {.writable = 8192};
    uint32_t parent = 0, child = 0;
    uint64_t before[BRIGHTON_STAT_COUNT], after[BRIGHTON_STAT_COUNT];
    CHECK(brighton_stats_read(before, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    CHECK(brighton_ios_gl_create(0, &parent) == 0);
    CHECK(brighton_ios_gl_create(parent, &child) == 0);
    const uint32_t generate_fences[] = {1, 0x1C00}, one[] = {1}, fence_sync[] = {0x9117, 0};
    ios_call(parent, &memory, 463, generate_fences, 2);
    CHECK(brighton_ios_gl_current(parent) == 0);
    GLuint texture = 0, framebuffer = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    ios_call(parent, &memory, 465, one, 1);
    uint32_t sync = ios_call(parent, &memory, 905, fence_sync, 2);
    ios_call(parent, &memory, 89, NULL, 0);
    /* a second finish waits for the first, the queue holds one interval */
    ios_call(parent, &memory, 89, NULL, 0);
    CHECK(ios_call(parent, &memory, 467, one, 1) == 1);
    const uint32_t poll[] = {sync, 0, 0, 0};
    CHECK(ios_call(parent, &memory, 908, poll, 4) == 0x911A);
    ios_call(parent, &memory, 89, NULL, 0);
    /* the shared texture cleared before the finish reads back in the other context */
    CHECK(brighton_ios_gl_current(child) == 0);
    framebuffer = 0;
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    uint8_t pixel[4] = {0};
    glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    ios_call(parent, &memory, 907, (const uint32_t[]){sync}, 1);
    ios_call(parent, &memory, 464, generate_fences, 2);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_destroy(parent) == 0);
    CHECK(brighton_stats_read(after, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    if (brighton_stats_on()) {
        CHECK(after[BRIGHTON_STAT_FINISH_DEFERRED] - before[BRIGHTON_STAT_FINISH_DEFERRED] == 3);
        CHECK(after[BRIGHTON_STAT_FINISH_OBSERVED] - before[BRIGHTON_STAT_FINISH_OBSERVED] == 1);
    }
}

static void ios_copy_attributes_test(void) {
    uint32_t source=0,shared=0,independent=0;
    struct ios_memory memory = {.writable=sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0,&source) == 0);
    CHECK(brighton_ios_gl_create(source,&shared) == 0);
    CHECK(brighton_ios_gl_create(0,&independent) == 0);
    CHECK(brighton_ios_gl_current(source) == 0);
    ios_call(source,&memory,5,(const uint32_t[]){GL_TEXTURE_2D,40001},2);
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,2,2,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
    GLuint source_framebuffer,source_stencil;
    glGenFramebuffers(1,&source_framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER,source_framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,40001,0);
    glGenRenderbuffers(1,&source_stencil);
    glBindRenderbuffer(GL_RENDERBUFFER,source_stencil);
    glRenderbufferStorage(GL_RENDERBUFFER,GL_STENCIL_INDEX8,2,2);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER,GL_STENCIL_ATTACHMENT,GL_RENDERBUFFER,source_stencil);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,GL_CLAMP_TO_EDGE);
    const int32_t crop[] = {1,2,3,4};
    memcpy(memory.bytes+0x200,crop,sizeof(crop));
    ios_call(source,&memory,305,(const uint32_t[]){GL_TEXTURE_2D,0x8B9D,0x200},3);
    ios_call(source,&memory,37,(const uint32_t[]){float_word(1),float_word(0.25f),float_word(0.5f),float_word(1)},4);
    ios_call(source,&memory,174,(const uint32_t[]){0x1701},1);
    ios_call(source,&memory,309,(const uint32_t[]){float_word(2),0,0},3);
    glViewport(3,4,16,12);
    glScissor(2,1,9,8);
    glEnable(GL_BLEND);
    glEnable(GL_DEPTH_TEST);
    glBlendFuncSeparate(GL_SRC_ALPHA,GL_ONE_MINUS_SRC_ALPHA,GL_ONE,GL_ZERO);
    glDepthFunc(GL_GREATER);
    glStencilFuncSeparate(GL_BACK,GL_NOTEQUAL,7,0x3F);
    glStencilOpSeparate(GL_BACK,GL_REPLACE,GL_INCR,GL_DECR);
    for (unsigned pass=0;pass<2;pass++) {
        uint32_t destination=pass ? independent : shared;
        CHECK(brighton_ios_gl_current(destination) == 0);
        ios_call(destination,&memory,174,(const uint32_t[]){0x1700},1);
        ios_call(destination,&memory,309,(const uint32_t[]){float_word(7),0,0},3);
        GLuint vs=ios_shader(destination,&memory,GL_VERTEX_SHADER,"attribute vec4 p;void main(){gl_Position=p;}");
        GLuint fs=ios_shader(destination,&memory,GL_FRAGMENT_SHADER,"precision mediump float;void main(){gl_FragColor=vec4(1);}");
        GLuint program=glCreateProgram();
        glAttachShader(program,vs);
        glAttachShader(program,fs);
        glLinkProgram(program);
        ios_call(destination,&memory,600,&program,1);
        GLuint framebuffer;
        glGenFramebuffers(1,&framebuffer);
        ios_call(destination,&memory,672,(const uint32_t[]){GL_FRAMEBUFFER,framebuffer},2);
        GLuint target_texture,target_stencil;
        glGenTextures(1,&target_texture);
        glBindTexture(GL_TEXTURE_2D,target_texture);
        glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,2,2,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
        glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,target_texture,0);
        glGenRenderbuffers(1,&target_stencil);
        glBindRenderbuffer(GL_RENDERBUFFER,target_stencil);
        glRenderbufferStorage(GL_RENDERBUFFER,GL_STENCIL_INDEX8,2,2);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER,GL_STENCIL_ATTACHMENT,GL_RENDERBUFFER,target_stencil);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        ios_call(destination,&memory,73,(const uint32_t[]){0x8074},1);
        ios_call(destination,&memory,195,(const uint32_t[]){0x8A15,24},2);
        CHECK(ios_call(destination,&memory,BRIGHTON_GL_COPY_ATTRIBUTES,&source,1) == (pass ? 0u : 1u));
        GLint value=0,viewport[4];
        glGetIntegerv(GL_FRAMEBUFFER_BINDING,&value);
        CHECK((GLuint)value == framebuffer);
        glGetIntegerv(GL_CURRENT_PROGRAM,&value);
        CHECK((GLuint)value == program);
        glGetVertexAttribiv(0,GL_VERTEX_ATTRIB_ARRAY_ENABLED,&value);
        CHECK(value == GL_TRUE);
        glGetIntegerv(GL_VIEWPORT,viewport);
        CHECK(!memcmp(viewport,(const GLint[]){3,4,16,12},sizeof(viewport)));
        CHECK(glIsEnabled(GL_BLEND) && glIsEnabled(GL_DEPTH_TEST));
        glGetIntegerv(GL_DEPTH_FUNC,&value);
        CHECK(value == GL_GREATER);
        glGetIntegerv(GL_STENCIL_BACK_REF,&value);
        CHECK(value == 7);
        glGetIntegerv(GL_STENCIL_BACK_PASS_DEPTH_FAIL,&value);
        CHECK(value == GL_INCR);
        glGetIntegerv(GL_TEXTURE_BINDING_2D,&value);
        CHECK(value == 40001);
        glGetTexParameteriv(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,&value);
        CHECK(value == GL_CLAMP_TO_EDGE);
        glGetTexLevelParameteriv(GL_TEXTURE_2D,0,GL_TEXTURE_WIDTH,&value);
        CHECK(value == (pass ? 0 : 2));
        ios_call(destination,&memory,127,(const uint32_t[]){GL_TEXTURE_2D,0x8B9D,0x300},3);
        CHECK(!memcmp(memory.bytes+0x300,crop,sizeof(crop)));
        ios_call(destination,&memory,104,(const uint32_t[]){0xBA0,0x300},2);
        memcpy(&value,memory.bytes+0x300,4);
        CHECK(value == 0x1701);
        ios_call(destination,&memory,103,(const uint32_t[]){0xBA6,0x300},2);
        GLfloat matrix[16];
        memcpy(matrix,memory.bytes+0x300,sizeof(matrix));
        CHECK(matrix[12] == 7);
        ios_call(destination,&memory,103,(const uint32_t[]){0xBA7,0x300},2);
        memcpy(matrix,memory.bytes+0x300,sizeof(matrix));
        CHECK(matrix[12] == 0);
        ios_call(destination,&memory,103,(const uint32_t[]){0xB00,0x300},2);
        const GLfloat color[] = {1,0.25f,0.5f,1};
        CHECK(!memcmp(memory.bytes+0x300,color,sizeof(color)));
        ios_call(destination,&memory,104,(const uint32_t[]){0x8A15,0x300},2);
        memcpy(&value,memory.bytes+0x300,4);
        CHECK(value == 24);
        CHECK(ios_call(destination,&memory,102,NULL,0) == GL_NO_ERROR);
        glDeleteFramebuffers(1,&framebuffer);
        glDeleteRenderbuffers(1,&target_stencil);
        glDeleteTextures(1,&target_texture);
        ios_call(destination,&memory,600,(const uint32_t[]){0},1);
        glDeleteProgram(program);
        glDeleteShader(vs);
        glDeleteShader(fs);
    }
    CHECK(ios_call(source,&memory,BRIGHTON_GL_COPY_ATTRIBUTES,&source,1) == 1);
    CHECK(brighton_ios_gl_current(source) == 0);
    glDeleteFramebuffers(1,&source_framebuffer);
    glDeleteRenderbuffers(1,&source_stencil);
    CHECK(brighton_ios_gl_destroy(independent) == 0);
    CHECK(brighton_ios_gl_destroy(shared) == 0);
    CHECK(brighton_ios_gl_destroy(source) == 0);
    puts("server attributes copy across shared and independent contexts, preserving programs, matrices, client arrays and images");
}

static void ios_texture_fetch_test(void) {
    uint32_t context = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0,&context) == 0);
    GLuint texture, buffers[2], sampler;
    glGenTextures(1,&texture);
    glBindTexture(GL_TEXTURE_2D,texture);
    glGenBuffers(2,buffers);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,buffers[0]);
    glBufferData(GL_SHADER_STORAGE_BUFFER,256,NULL,GL_STATIC_DRAW);
    glBindBufferRange(GL_SHADER_STORAGE_BUFFER,0,buffers[0],0,128);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,buffers[1]);
    glGenSamplers(1,&sampler);
    glBindSampler(0,sampler);
    const GLfloat rgb[] = {2,-0.5f,0.25f,1,0.75f,0.5f};
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGB32F,2,1,0,GL_RGB,GL_FLOAT,rgb);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,GL_FLOAT,0x300},5);
    const GLfloat expected[] = {2,-0.5f,0.25f,1,1,0.75f,0.5f,1};
    CHECK(!memcmp(memory.bytes+0x300,expected,sizeof(expected)));
    const GLfloat mip_base[] = {2,-0.5f,0.25f,1,0.75f,0.5f,2,-0.5f,0.25f,1,0.75f,0.5f};
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGB32F,4,1,0,GL_RGB,GL_FLOAT,mip_base);
    glTexImage2D(GL_TEXTURE_2D,2,GL_RGB32F,1,1,0,GL_RGB,GL_FLOAT,rgb);
    CHECK(ios_call(context,&memory,102,NULL,0) == GL_NO_ERROR);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,2,GL_RGBA,GL_FLOAT,0x300},5);
    CHECK(!memcmp(memory.bytes+0x300,expected,16));
    GLint value = -1;
    glGetIntegerv(GL_SHADER_STORAGE_BUFFER_BINDING,&value);CHECK((GLuint)value == buffers[1]);
    glGetIntegeri_v(GL_SHADER_STORAGE_BUFFER_BINDING,0,&value);CHECK((GLuint)value == buffers[0]);
    glGetIntegeri_v(GL_SHADER_STORAGE_BUFFER_SIZE,0,&value);CHECK(value == 128);
    glGetIntegerv(GL_SAMPLER_BINDING,&value);CHECK((GLuint)value == sampler);
    glGetTexParameteriv(GL_TEXTURE_2D,GL_TEXTURE_BASE_LEVEL,&value);CHECK(value == 0);
    glGetTexParameteriv(GL_TEXTURE_2D,GL_TEXTURE_MAX_LEVEL,&value);CHECK(value == 1000);
    const uint16_t depth[] = {0,65535};
    glTexImage2D(GL_TEXTURE_2D,0,GL_DEPTH_COMPONENT16,2,1,0,GL_DEPTH_COMPONENT,GL_UNSIGNED_SHORT,depth);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,GL_DEPTH_COMPONENT,GL_UNSIGNED_SHORT,0x300},5);
    CHECK(!memcmp(memory.bytes+0x300,depth,sizeof(depth)));
    const uint32_t depth_stencil[] = {0x1234567B,0xFFFFFFC9};
    glTexImage2D(GL_TEXTURE_2D,0,GL_DEPTH24_STENCIL8,2,1,0,GL_DEPTH_STENCIL,GL_UNSIGNED_INT_24_8,depth_stencil);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,GL_DEPTH_STENCIL,GL_UNSIGNED_INT_24_8,0x300},5);
    CHECK(!memcmp(memory.bytes+0x300,depth_stencil,sizeof(depth_stencil)));
    glGetTexParameteriv(GL_TEXTURE_2D,GL_DEPTH_STENCIL_TEXTURE_MODE,&value);CHECK(value == GL_DEPTH_COMPONENT);
    const uint8_t black_white[] = {0,0,0,255,255,255,255,255};
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,2,1,0,GL_RGBA,GL_UNSIGNED_BYTE,black_white);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,0x8A1F,0x85BA,0x300},5);
    const uint8_t uyvy[] = {128,16,128,235};
    CHECK(!memcmp(memory.bytes+0x300,uyvy,4));
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,0x8A1F,0x85BB,0x300},5);
    const uint8_t yuyv[] = {16,128,235,128};
    CHECK(!memcmp(memory.bytes+0x300,yuyv,4));
    const uint8_t etc[8] = {0};
    glCompressedTexImage2D(GL_TEXTURE_2D,0,GL_COMPRESSED_RGB8_ETC2,4,4,0,8,etc);
    ios_call(context,&memory,123,(const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,GL_UNSIGNED_BYTE,0x300},5);
    const uint8_t gray[] = {2,2,2,255};
    CHECK(!memcmp(memory.bytes+0x300,gray,4));
    CHECK(ios_call(context,&memory,102,NULL,0) == GL_NO_ERROR);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,0);
    glBindSampler(0,0);
    glDeleteBuffers(2,buffers);glDeleteSamplers(1,&sampler);glDeleteTextures(1,&texture);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("compute texture reads preserve HDR, mip levels, depth/stencil, compressed colors, YCbCr and host state");
}

static void ios_get_texture_image_test(void) {
    uint32_t context = 0, output = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint textures[2];
    glGenTextures(2, textures);
    const uint8_t rgba[] = {255,0,0,255, 0,255,0,128, 0,0,255,64, 255,255,255,0};
    memcpy(memory.bytes + 0x200, rgba, sizeof(rgba));
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D,textures[0]}, 2);
    ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,2,2,0,GL_RGBA,GL_UNSIGNED_BYTE,0x200}, 9);
    const struct { GLenum format, type; unsigned row; uint8_t first[8]; } cases[] = {
        {GL_RGBA,GL_UNSIGNED_BYTE,8,{255,0,0,255,0,255,0,128}},
        {GL_BGRA_EXT,GL_UNSIGNED_BYTE,8,{0,0,255,255,0,255,0,128}},
        {GL_RGB,GL_UNSIGNED_BYTE,6,{255,0,0,0,255,0}},
        {GL_LUMINANCE_ALPHA,GL_UNSIGNED_BYTE,4,{255,255,0,128}},
        {GL_ALPHA,GL_UNSIGNED_BYTE,2,{255,128}},
        {GL_RGB,GL_UNSIGNED_SHORT_5_6_5,4,{0,248,224,7}},
        {GL_RGBA,GL_UNSIGNED_SHORT_4_4_4_4,4,{15,240,8,15}},
        {GL_RGBA,GL_UNSIGNED_SHORT_5_5_5_1,4,{1,248,193,7}},
    };
    ios_call(context, &memory, 195, (const uint32_t[]){0x8A15,20}, 2);
    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        memset(memory.bytes + 0x300, 0x55, 64);
        ios_call(context, &memory, 123, (const uint32_t[]){GL_TEXTURE_2D,0,cases[i].format,cases[i].type,0x300}, 5);
        CHECK(!memcmp(memory.bytes + 0x300, cases[i].first, cases[i].row));
        CHECK(memory.bytes[0x300 + cases[i].row] == 0x55);
        CHECK(memory.bytes[0x300 + 20 + cases[i].row] == 0x55);
    }
    memory.writable = 0x318;
    memset(memory.bytes + 0x300, 0x55, 64);
    CHECK(brighton_ios_gl_execute(context, 123, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,GL_UNSIGNED_BYTE,0x300}, 5,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(memory.bytes[0x300] == 0x55);
    memory.writable = sizeof(memory.bytes);
    ios_call(context, &memory, 195, (const uint32_t[]){0x8A15,0}, 2);
    if (host_has_extension("GL_EXT_color_buffer_float")) {
        const GLfloat hdr[] = {2,-0.5f,0.25f,1};
        memcpy(memory.bytes + 0x200, hdr, sizeof(hdr));
        ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,1,1,0,GL_RGBA,GL_FLOAT,0x200}, 9);
        ios_call(context, &memory, 123, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,GL_FLOAT,0x300}, 5);
        CHECK(!memcmp(memory.bytes + 0x300, hdr, sizeof(hdr)));
        ios_call(context, &memory, 123, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,0x8D61,0x300}, 5);
        const uint16_t half[] = {0x4000,0xB800,0x3400,0x3C00};
        CHECK(!memcmp(memory.bytes + 0x300, half, sizeof(half)));
        const GLfloat luma[] = {0.25f,0.5f};
        memcpy(memory.bytes + 0x200, luma, sizeof(luma));
        ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D,0,GL_LUMINANCE_ALPHA,1,1,0,GL_LUMINANCE_ALPHA,GL_FLOAT,0x200}, 9);
        ios_call(context, &memory, 123, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,GL_FLOAT,0x300}, 5);
        const GLfloat expanded[] = {0.25f,0.25f,0.25f,0.5f};
        CHECK(!memcmp(memory.bytes + 0x300, expanded, sizeof(expanded)));
    }
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_CUBE_MAP,textures[1]}, 2);
    for (unsigned face = 0; face < 6; face++) {
        memcpy(memory.bytes + 0x200, rgba, sizeof(rgba));
        memory.bytes[0x200] = (uint8_t)(20 + face);
        ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_CUBE_MAP_POSITIVE_X+face,0,GL_RGBA,2,2,0,GL_RGBA,GL_UNSIGNED_BYTE,0x200}, 9);
        ios_call(context, &memory, 123, (const uint32_t[]){GL_TEXTURE_CUBE_MAP_POSITIVE_X+face,0,GL_RGBA,GL_UNSIGNED_BYTE,0x300}, 5);
        CHECK(!memcmp(memory.bytes + 0x200, memory.bytes + 0x300, sizeof(rgba)));
    }
    GLint binding = 0, pack = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_CUBE_MAP, &binding);
    CHECK((GLuint)binding == textures[1]);
    glGetIntegerv(GL_PACK_ALIGNMENT, &pack);
    CHECK(pack == 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    for (unsigned slot = 0; slot < 3; slot++) {
        const uint32_t numbers[] = {379,382,678}, counts[] = {9,11,6};
        uint32_t unreadable[11];
        for (unsigned i = 0; i < 11; i++) unreadable[i] = UINT32_MAX;
        ios_call(context, &memory, numbers[slot], unreadable, counts[slot]);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    }
    glDeleteTextures(2, textures);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("texture level readback preserves color formats, HDR, cube faces, row padding, bounds and state");
}

static void ios_float_targets_test(void) {
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    uint32_t context = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint vertex = ios_shader(context, &memory, GL_VERTEX_SHADER,
        "attribute vec2 position;void main(){gl_Position=vec4(position,0.,1.);}");
    GLuint fragment = ios_shader(context, &memory, GL_FRAGMENT_SHADER,
        "precision highp float;uniform vec4 tint;void main(){gl_FragColor=tint;}");
    GLuint program = ios_call(context, &memory, 597, NULL, 0);
    ios_call(context, &memory, 598, (const uint32_t[]){program, vertex}, 2);
    ios_call(context, &memory, 598, (const uint32_t[]){program, fragment}, 2);
    memcpy(memory.bytes + 0x200, "position", 9);
    ios_call(context, &memory, 630, (const uint32_t[]){program, 0, 0x200}, 3);
    ios_call(context, &memory, 599, &program, 1);
    ios_call(context, &memory, 600, &program, 1);
    GLint tint = glGetUniformLocation(program, "tint");
    CHECK(tint >= 0);
    const GLfloat positions[] = {-1,-1, 1,-1, -1,1, 1,1}, expected[] = {2,-0.5f,0.25f,1};
    memcpy(memory.bytes + 0x300, positions, sizeof(positions));
    ios_call(context, &memory, 511, (const uint32_t[]){0,2,GL_FLOAT,0,0,0x300}, 6);
    ios_call(context, &memory, 512, (const uint32_t[]){0}, 1);
    ios_call(context, &memory, 605, (const uint32_t[]){(uint32_t)tint,float_word(2),float_word(-0.5f),float_word(0.25f),float_word(1)}, 5);
    GLuint texture, framebuffer, renderbuffer;
    glGenTextures(1, &texture);
    glGenFramebuffers(1, &framebuffer);
    glGenRenderbuffers(1, &renderbuffer);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER,framebuffer}, 2);
    ios_call(context, &memory, 335, (const uint32_t[]){0,0,2,2}, 4);
    for (unsigned single = 0; single < 2; single++) {
        const char *extension = single ? "GL_EXT_color_buffer_float" : "GL_EXT_color_buffer_half_float";
        if (!host_has_extension(extension)) continue;
        ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D,texture}, 2);
        ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D,0,GL_RGBA,2,2,0,GL_RGBA,single ? GL_FLOAT : GL_HALF_FLOAT_OES,0}, 9);
        ios_call(context, &memory, 677, (const uint32_t[]){GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,texture,0}, 5);
        CHECK(ios_call(context, &memory, 675, (const uint32_t[]){GL_FRAMEBUFFER}, 1) == GL_FRAMEBUFFER_COMPLETE);
        ios_call(context, &memory, 680, (const uint32_t[]){GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE,0x100}, 4);
        uint32_t value = 0;
        memcpy(&value, memory.bytes + 0x100, 4);
        CHECK(value == GL_FLOAT);
        ios_call(context, &memory, 125, (const uint32_t[]){GL_TEXTURE_2D,0,GL_TEXTURE_WIDTH,0x100}, 4);
        memcpy(&value, memory.bytes + 0x100, 4);
        CHECK(value == 2);
        ios_call(context, &memory, 124, (const uint32_t[]){GL_TEXTURE_2D,0,GL_TEXTURE_HEIGHT,0x100}, 4);
        GLfloat height;
        memcpy(&height, memory.bytes + 0x100, 4);
        CHECK(height == 2);
        for (unsigned rb = 0; rb < 2; rb++) {
            if (rb) {
                ios_call(context, &memory, 666, (const uint32_t[]){GL_RENDERBUFFER,renderbuffer}, 2);
                ios_call(context, &memory, 669, (const uint32_t[]){GL_RENDERBUFFER,single ? GL_RGBA32F : GL_RGBA16F,2,2}, 4);
                ios_call(context, &memory, 679, (const uint32_t[]){GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_RENDERBUFFER,renderbuffer}, 4);
            }
            ios_call(context, &memory, 65, (const uint32_t[]){GL_TRIANGLE_STRIP,0,4}, 3);
            ios_call(context, &memory, 237, (const uint32_t[]){0,0,1,1,GL_RGBA,GL_FLOAT,0x400}, 7);
            GLfloat pixels[4];
            memcpy(pixels, memory.bytes + 0x400, sizeof(pixels));
            CHECK(!memcmp(pixels, expected, sizeof(expected)));
            CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    glDeleteRenderbuffers(1, &renderbuffer);
    ios_call(context, &memory, 600, (const uint32_t[]){0}, 1);
    const GLuint objects[] = {program,vertex,fragment};
    for (unsigned i = 0; i < 3; i++) ios_call(context, &memory, 591, objects+i, 1);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("half and float targets preserve negative and HDR pixels in textures and renderbuffers");
}

static void ios_planar_image_test(void) {
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    uint32_t context = 0, child = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint textures[3], framebuffer;
    glGenTextures(3, textures);
    glGenFramebuffers(1, &framebuffer);
    for (uint32_t plane = 0; plane < 2; plane++) {
        unsigned size = plane ? 2 : 4, unit = plane ? 2 : 1;
        glBindTexture(GL_TEXTURE_2D, textures[plane]);
        CHECK(ios_call(context, &memory, BRIGHTON_GL_PLANE_BIND, (const uint32_t[]){UINT32_MAX, plane, size, size, plane ? BRIGHTON_GL_IMAGE_RG8 : BRIGHTON_GL_IMAGE_L8}, 5) == 1);
        memset(memory.bytes + 0x200, 0xA5, 64);
        for (unsigned y = 0; y < size; y++) for (unsigned x = 0; x < size; x++) {
            memory.bytes[0x200 + y * 8 + x * unit] = plane ? 17 : (uint8_t)(40 + x + y);
            if (plane) memory.bytes[0x201 + y * 8 + x * unit] = 201;
        }
        ios_call(context, &memory, BRIGHTON_GL_PLANE_UPLOAD, (const uint32_t[]){UINT32_MAX, plane, 0x200, 8, size, size, plane ? BRIGHTON_GL_IMAGE_RG8 : BRIGHTON_GL_IMAGE_L8}, 7);
    }
    glBindTexture(GL_TEXTURE_2D, textures[2]);
    uint32_t created = 0;
    CHECK(brighton_ios_gl_image_bind(context, UINT32_MAX, 1, 1, &created) == 0 && created);
    const uint8_t blue[4] = {0,0,255,255};
    CHECK(brighton_ios_gl_image_upload(context, UINT32_MAX, blue, 4, 1, 1, BRIGHTON_GL_IMAGE_RGBA) == 0);
    CHECK(brighton_ios_gl_create(context, &child) == 0);
    glBindTexture(GL_TEXTURE_2D, textures[1]);
    CHECK(ios_call(child, &memory, BRIGHTON_GL_PLANE_BIND, (const uint32_t[]){UINT32_MAX, 1, 2, 2, BRIGHTON_GL_IMAGE_RG8}, 5) == 0);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    for (unsigned i = 0; i < 3; i++) {
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[i], 0);
        CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
        uint8_t pixel[4];
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        const uint8_t expected[][4] = {{40,0,0,255}, {17,201,0,255}, {0,0,255,255}};
        CHECK(!memcmp(pixel, expected[i], 4));
    }
    memset(memory.bytes + 0x300, 0xA5, 16);
    ios_call(context, &memory, BRIGHTON_GL_PLANE_READ, (const uint32_t[]){UINT32_MAX, 1, 0x300, 8, 2, 2, BRIGHTON_GL_IMAGE_RG8}, 7);
    CHECK(memory.bytes[0x300] == 17 && memory.bytes[0x301] == 201 && memory.bytes[0x308] == 17 && memory.bytes[0x309] == 201);
    CHECK(memory.bytes[0x304] == 0xA5 && memory.bytes[0x30C] == 0xA5);
    uint32_t output = 0;
    memory.writable = 0x30A;
    memset(memory.bytes + 0x300, 0xA5, 16);
    CHECK(brighton_ios_gl_execute(context, BRIGHTON_GL_PLANE_READ, (const uint32_t[]){UINT32_MAX, 1, 0x300, 8, 2, 2, BRIGHTON_GL_IMAGE_RG8}, 7,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(memory.bytes[0x300] == 0xA5);
    CHECK(brighton_ios_gl_execute(context, BRIGHTON_GL_PLANE_BIND, (const uint32_t[]){UINT32_MAX, 2, 2, 2, BRIGHTON_GL_IMAGE_RG8}, 5,
        ios_transfer, &memory, &output) == BRIGHTON_GL_ARGUMENT);
    memory.writable = sizeof(memory.bytes);
    GLuint views[2], sample_texture, sample_framebuffer;
    glGenTextures(2, views);
    for (unsigned i = 0; i < 2; i++) {
        glBindTexture(GL_TEXTURE_2D, views[i]);
        CHECK(ios_call(context, &memory, BRIGHTON_GL_PLANE_BIND,
            (const uint32_t[]){UINT32_MAX,1,2,2,i ? BRIGHTON_GL_IMAGE_RG8 : BRIGHTON_GL_IMAGE_LA8},5) == 0);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    }
    glGenTextures(1, &sample_texture);
    glBindTexture(GL_TEXTURE_2D, sample_texture);
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,1,1,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
    glGenFramebuffers(1, &sample_framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER,sample_framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,sample_texture,0);
    GLuint vs = ios_shader(context, &memory, GL_VERTEX_SHADER,
        "#version 300 es\nvoid main(){vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);gl_Position=vec4(p*2.0-1.0,0,1);}");
    GLuint fs = ios_shader(context, &memory, GL_FRAGMENT_SHADER,
        "#version 300 es\nprecision highp float;uniform sampler2D image;out vec4 color;void main(){color=texelFetch(image,ivec2(0),0);}");
    GLuint program = glCreateProgram();
    glAttachShader(program,vs);glAttachShader(program,fs);glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program,GL_LINK_STATUS,&linked);
    CHECK(linked);
    glUseProgram(program);
    glUniform1i(glGetUniformLocation(program,"image"),0);
    glViewport(0,0,1,1);
    for (unsigned pass = 0; pass < 2; pass++) {
        if (pass) {
            glBindFramebuffer(GL_FRAMEBUFFER,framebuffer);
            glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,textures[1],0);
            glClearColor(0.25f,0.5f,0,0.75f);
            glClear(GL_COLOR_BUFFER_BIT);
            glBindFramebuffer(GL_FRAMEBUFFER,sample_framebuffer);
        }
        for (unsigned view = 0; view < 2; view++) {
            glBindTexture(GL_TEXTURE_2D,views[view]);
            glDrawArrays(GL_TRIANGLES,0,3);
            uint8_t sampled[4];
            glReadPixels(0,0,1,1,GL_RGBA,GL_UNSIGNED_BYTE,sampled);
            uint8_t r = pass ? 64 : 17, g = pass ? 128 : 201;
            const uint8_t expected[4] = {r, view ? g : r, view ? 0 : r, view ? 255 : g};
            CHECK(!memcmp(sampled,expected,4));
        }
    }
    CHECK(glGetError() == GL_NO_ERROR);
    glUseProgram(0);
    glDeleteProgram(program);glDeleteShader(vs);glDeleteShader(fs);
    glDeleteFramebuffers(1,&sample_framebuffer);
    glDeleteTextures(1,&sample_texture);
    glDeleteTextures(2,views);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(3, textures);
    CHECK(brighton_ios_gl_image_destroy(UINT32_MAX) == 0);
    glGenTextures(1, textures);
    glBindTexture(GL_TEXTURE_2D, textures[0]);
    CHECK(ios_call(context, &memory, BRIGHTON_GL_PLANE_BIND, (const uint32_t[]){UINT32_MAX, 0, 4, 4, BRIGHTON_GL_IMAGE_L8}, 5) == 1);
    CHECK(ios_call(context, &memory, BRIGHTON_GL_PLANE_BIND, (const uint32_t[]){UINT32_MAX, 1, 2, 2, BRIGHTON_GL_IMAGE_RG8}, 5) == 1);
    glDeleteTextures(1, textures);
    CHECK(brighton_ios_gl_image_destroy(UINT32_MAX) == 0);
    CHECK(brighton_ios_gl_image_destroy(UINT32_MAX) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("IOSurface plane keys, Y/CbCr pixels, shared imports, readback rows and bounds passed");
}

struct marker_capture {
    unsigned count;
    GLenum types[8];
    char text[8][32];
};

static void GL_APIENTRY capture_marker(GLenum source, GLenum type, GLuint id, GLenum severity,
    GLsizei length, const GLchar *message, const void *owner) {
    (void)id;
    (void)severity;
    if (source != GL_DEBUG_SOURCE_APPLICATION_KHR) return;
    struct marker_capture *capture = (struct marker_capture *)owner;
    CHECK(capture->count < 8 && length >= 0 && length < 32);
    capture->types[capture->count] = type;
    memcpy(capture->text[capture->count], message, (size_t)length);
    capture->text[capture->count][length] = 0;
    capture->count++;
}

static void ios_marker_test(void) {
    uint32_t context = 0, output = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    if (!host_has_extension("GL_KHR_debug")) {
        CHECK(brighton_ios_gl_execute(context, 810, NULL, 0, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
        CHECK(brighton_ios_gl_destroy(context) == 0);
        return;
    }
    PFNGLDEBUGMESSAGECALLBACKKHRPROC callback = (PFNGLDEBUGMESSAGECALLBACKKHRPROC)eglGetProcAddress("glDebugMessageCallbackKHR");
    PFNGLDEBUGMESSAGECONTROLKHRPROC control = (PFNGLDEBUGMESSAGECONTROLKHRPROC)eglGetProcAddress("glDebugMessageControlKHR");
    CHECK(callback && control);
    glEnable(GL_DEBUG_OUTPUT_KHR);
    glEnable(GL_DEBUG_OUTPUT_SYNCHRONOUS_KHR);
    control(GL_DONT_CARE, GL_DONT_CARE, GL_DONT_CARE, 0, NULL, GL_TRUE);
    struct marker_capture capture = {0};
    callback(capture_marker, &capture);
    memcpy(memory.bytes + 0x200, "frame", 6);
    ios_call(context, &memory, 809, (const uint32_t[]){0, 0x200}, 2);
    memcpy(memory.bytes + 0x200, "drawignore", 11);
    ios_call(context, &memory, 808, (const uint32_t[]){4, 0x200}, 2);
    ios_call(context, &memory, 809, (const uint32_t[]){0, 0}, 2);
    ios_call(context, &memory, 810, NULL, 0);
    ios_call(context, &memory, 810, NULL, 0);
    unsigned count = capture.count;
    ios_call(context, &memory, 810, NULL, 0);
    CHECK(capture.count == count && count == 5);
    CHECK(capture.types[0] == GL_DEBUG_TYPE_PUSH_GROUP_KHR && !strcmp(capture.text[0], "frame"));
    CHECK(capture.types[1] == GL_DEBUG_TYPE_MARKER_KHR && !strcmp(capture.text[1], "draw"));
    CHECK(capture.types[2] == GL_DEBUG_TYPE_PUSH_GROUP_KHR && !capture.text[2][0]);
    CHECK(capture.types[3] == GL_DEBUG_TYPE_POP_GROUP_KHR && !capture.text[3][0]);
    CHECK(capture.types[4] == GL_DEBUG_TYPE_POP_GROUP_KHR && !strcmp(capture.text[4], "frame"));
    CHECK(brighton_ios_gl_execute(context, 808, (const uint32_t[]){8, sizeof(memory.bytes) - 4}, 2,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    memset(memory.bytes + sizeof(memory.bytes) - 4, 'x', 4);
    CHECK(brighton_ios_gl_execute(context, 808, (const uint32_t[]){0, sizeof(memory.bytes) - 4}, 2,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(capture.count == count);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    callback(NULL, NULL);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("debug event and group markers reach the host, preserve nesting and reject unreadable strings");
}

static void ios_smoothing_test(void) {
    uint32_t context = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint texture, framebuffer;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 32, 32, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER, framebuffer}, 2);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    const GLfloat vertices[] = {0,0, -0.5f,-0.25f, 0.5f,0.25f};
    memcpy(memory.bytes + 0x400, vertices, sizeof(vertices));
    ios_call(context, &memory, 334, (const uint32_t[]){2, GL_FLOAT, 0, 0x400}, 4);
    ios_call(context, &memory, 73, (const uint32_t[]){0x8074}, 1);
    ios_call(context, &memory, 335, (const uint32_t[]){0,0,32,32}, 4);
    ios_call(context, &memory, 199, (const uint32_t[]){0x40A00000}, 1);
    ios_call(context, &memory, 72, (const uint32_t[]){0xB10}, 1);
    int lines = host_has_extension("GL_EXT_geometry_shader");
    if (!lines) {
        ios_call(context, &memory, 72, (const uint32_t[]){0xB20}, 1);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
        ios_call(context, &memory, 99, (const uint32_t[]){0xB20,0x200}, 2);
        CHECK(memory.bytes[0x200] == GL_FALSE);
    }
    for (unsigned pass = 0; pass < (lines ? 4u : 1u); pass++) {
        ios_call(context, &memory, 12, (const uint32_t[]){0,0,0,0}, 4);
        ios_call(context, &memory, 10, (const uint32_t[]){GL_COLOR_BUFFER_BIT}, 1);
        if (pass) {
            ios_call(context, &memory, 72, (const uint32_t[]){0xB20}, 1);
            ios_call(context, &memory, 155, (const uint32_t[]){0x40400000}, 1);
            ios_call(context, &memory, 72, (const uint32_t[]){GL_CULL_FACE}, 1);
            ios_call(context, &memory, 72, (const uint32_t[]){GL_POLYGON_OFFSET_FILL}, 1);
        }
        if (pass == 2 && host_has_extension("GL_EXT_clip_cull_distance")) {
            const GLfloat equation[] = {1,0,0,0};
            memcpy(memory.bytes + 0x200, equation, sizeof(equation));
            ios_call(context, &memory, 157, NULL, 0);
            ios_call(context, &memory, 844, (const uint32_t[]){0x3000,0x200}, 2);
            ios_call(context, &memory, 72, (const uint32_t[]){0x3000}, 1);
        }
        if (pass == 3) {
            ios_call(context, &memory, 63, (const uint32_t[]){0x3000}, 1);
            ios_call(context, &memory, 253, (const uint32_t[]){0x1D00}, 1);
        }
        ios_call(context, &memory, 65, (const uint32_t[]){pass ? GL_LINES : GL_POINTS, pass ? 1 : 0, pass ? 2 : 1}, 3);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        if (pass) { CHECK(glIsEnabled(GL_CULL_FACE)); CHECK(glIsEnabled(GL_POLYGON_OFFSET_FILL)); }
        uint8_t pixels[32 * 32 * 4];
        glReadPixels(0,0,32,32,GL_RGBA,GL_UNSIGNED_BYTE,pixels);
        double coverage = 0;
        unsigned partial = 0;
        for (unsigned i = 0; i < 32 * 32; i++) {
            coverage += pixels[i * 4 + 3] / 255.0;
            partial += pixels[i * 4 + 3] > 0 && pixels[i * 4 + 3] < 255;
        }
        double expected = pass ? 3 * sqrt(16 * 16 + 8 * 8) : 3.141592653589793 * 6.25;
        if (pass == 2 && host_has_extension("GL_EXT_clip_cull_distance")) expected *= 0.5;
        if (fabs(coverage - expected) >= 0.3) {
            int min_x=32,min_y=32,max_x=-1,max_y=-1;
            GLfloat line_width=0;
            glGetFloatv(GL_LINE_WIDTH,&line_width);
            for (int y=0;y<32;y++) for (int x=0;x<32;x++) if (pixels[(y*32+x)*4+3]) {
                if(x<min_x)min_x=x;
                if(x>max_x)max_x=x;
                if(y<min_y)min_y=y;
                if(y>max_y)max_y=y;
            }
            fprintf(stderr,"smooth pass %u area %.4f expected %.4f, line width %g, bounds %d %d %d %d\n",pass,coverage,expected,line_width,min_x,min_y,max_x,max_y);
        }
        CHECK(fabs(coverage - expected) < 0.3);
        CHECK(partial >= 8);
        CHECK(pixels[3] == 0);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("ES1 point and line area coverage, user clipping and draw state restoration passed");
}

static void ios_point_fade_test(void) {
    uint32_t context = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint framebuffers[2], texture, renderbuffer;
    glGenFramebuffers(2, framebuffers);
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 8, 8, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffers[1]);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    glGenRenderbuffers(1, &renderbuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
    ios_call(context, &memory, 756, (const uint32_t[]){GL_RENDERBUFFER, 4, GL_RGBA8, 8, 8}, 5);
    ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER, framebuffers[0]}, 2);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    const GLfloat positions[] = {0,0, -1,-1, 1,-1, -1,1, 1,1};
    memcpy(memory.bytes + 0x400, positions, sizeof(positions));
    ios_call(context, &memory, 334, (const uint32_t[]){2, GL_FLOAT, 0, 0x400}, 4);
    ios_call(context, &memory, 73, (const uint32_t[]){0x8074}, 1);
    ios_call(context, &memory, 335, (const uint32_t[]){0,0,8,8}, 4);
    ios_call(context, &memory, 199, (const uint32_t[]){0x40000000}, 1);
    ios_call(context, &memory, 540, (const uint32_t[]){0x8128, 0x40800000}, 2);
    ios_call(context, &memory, 855, (const uint32_t[]){0x8128, 0x100}, 2);
    int32_t queried = 0;
    memcpy(&queried, memory.bytes + 0x100, 4);
    CHECK(queried == 4 * 65536);
    ios_call(context, &memory, 540, (const uint32_t[]){0x8128, 0xBF800000}, 2);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 104, (const uint32_t[]){0x8128, 0x100}, 2);
    memcpy(&queried, memory.bytes + 0x100, 4);
    CHECK(queried == 4);
    const GLfloat attenuation[] = {1, -1, 0};
    memcpy(memory.bytes + 0x200, attenuation, sizeof(attenuation));
    ios_call(context, &memory, 541, (const uint32_t[]){0x8129, 0x200}, 2);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 103, (const uint32_t[]){0x8129, 0x200}, 2);
    GLfloat coefficients[3];
    memcpy(coefficients, memory.bytes + 0x200, sizeof(coefficients));
    CHECK(coefficients[0] == 1 && coefficients[1] == 0 && coefficients[2] == 0);
    for (unsigned pass = 0; pass < 4; pass++) {
        ios_call(context, &memory, 672, (const uint32_t[]){GL_FRAMEBUFFER, framebuffers[pass == 3 ? 1 : 0]}, 2);
        ios_call(context, &memory, 12, (const uint32_t[]){0,0,0,0}, 4);
        ios_call(context, &memory, 10, (const uint32_t[]){GL_COLOR_BUFFER_BIT}, 1);
        if (pass == 1) {
            ios_call(context, &memory, 1, (const uint32_t[]){GL_GREATER, 0x3F000000}, 2);
            ios_call(context, &memory, 72, (const uint32_t[]){0xBC0}, 1);
        } else ios_call(context, &memory, 63, (const uint32_t[]){0xBC0}, 1);
        ios_call(context, &memory, 65, (const uint32_t[]){pass == 2 ? GL_TRIANGLE_STRIP : GL_POINTS, pass == 2 ? 1 : 0, pass == 2 ? 4 : 1}, 3);
        if (pass != 3) {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, framebuffers[0]);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, framebuffers[1]);
            glBlitFramebuffer(0,0,8,8, 0,0,8,8, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        }
        glBindFramebuffer(GL_READ_FRAMEBUFFER, framebuffers[1]);
        uint8_t pixel[4];
        glReadPixels(3, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        CHECK(pixel[0] == (pass == 1 ? 0 : 255));
        CHECK(pass == 0 ? pixel[3] >= 63 && pixel[3] <= 65 : pixel[3] == (pass == 1 ? 0 : 255));
    }
    if (host_has_extension("GL_EXT_multisample_compatibility")) {
        ios_call(context, &memory, 72, (const uint32_t[]){0x809F}, 1);
        CHECK(glIsEnabled(0x809F));
        ios_call(context, &memory, 63, (const uint32_t[]){0x809D}, 1);
        CHECK(!glIsEnabled(0x809D));
        ios_call(context, &memory, 72, (const uint32_t[]){0x809D}, 1);
        ios_call(context, &memory, 63, (const uint32_t[]){0x809F}, 1);
    }
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(2, framebuffers);
    glDeleteRenderbuffers(1, &renderbuffer);
    glDeleteTextures(1, &texture);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("point fade pixels, alpha test, primitive isolation, fixed queries and invalid coefficients passed");
}

static void ios_copy_texture_levels_test(void) {
    uint32_t context = 0, child = 0;
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    char extensions[2048];
    uint32_t length = 0;
    CHECK(brighton_ios_gl_string(context, GL_EXTENSIONS, extensions, sizeof(extensions), &length) == 0);
    if (!host_has_extension("GL_EXT_copy_image")) {
        CHECK(!strstr(extensions, "GL_APPLE_copy_texture_levels"));
        uint32_t output = 0;
        CHECK(brighton_ios_gl_execute(context, 913, (const uint32_t[]){1, 2, 0, 1}, 4,
            ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
        GLuint texture;
        glGenTextures(1, &texture);
        ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, texture}, 2);
        ios_call(context, &memory, 912, (const uint32_t[]){GL_TEXTURE_2D, 1, GL_RGBA8, 1, 1}, 5);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
        glDeleteTextures(1, &texture);
        CHECK(brighton_ios_gl_destroy(context) == 0);
        return;
    }
    CHECK(strstr(extensions, "GL_APPLE_copy_texture_levels"));
    GLuint textures[5], framebuffer;
    glGenTextures(5, textures);
    glGenFramebuffers(1, &framebuffer);
    for (unsigned cube = 0; cube < 2; cube++) {
        GLenum target = cube ? GL_TEXTURE_CUBE_MAP : GL_TEXTURE_2D;
        for (unsigned i = 0; i < 2; i++) {
            ios_call(context, &memory, 5, (const uint32_t[]){target, textures[cube * 2 + i]}, 2);
            ios_call(context, &memory, 912, (const uint32_t[]){target, i ? 2 : 3, GL_RGBA8, i ? 2 : 4, i ? 2 : 4}, 5);
            for (unsigned level = 0; level < (i ? 2u : 3u); level++) {
                unsigned size = (i ? 2 : 4) >> level;
                for (unsigned face = 0; face < (cube ? 6u : 1u); face++) {
                    for (unsigned pixel = 0; pixel < size * size; pixel++) {
                        memory.bytes[0x200 + pixel * 4] = i ? 0 : (uint8_t)(40 + level * 60);
                        memory.bytes[0x201 + pixel * 4] = i ? 0 : (uint8_t)(20 + face * 30);
                        memory.bytes[0x202 + pixel * 4] = 0;
                        memory.bytes[0x203 + pixel * 4] = 255;
                    }
                    GLenum face_target = cube ? GL_TEXTURE_CUBE_MAP_POSITIVE_X + face : GL_TEXTURE_2D;
                    ios_call(context, &memory, 307, (const uint32_t[]){face_target, level, 0, 0, size, size, GL_RGBA, GL_UNSIGNED_BYTE, 0x200}, 9);
                }
            }
        }
        GLint binding = 0;
        glGetIntegerv(cube ? GL_TEXTURE_BINDING_CUBE_MAP : GL_TEXTURE_BINDING_2D, &binding);
        ios_call(context, &memory, 72, (const uint32_t[]){GL_SCISSOR_TEST}, 1);
        ios_call(context, &memory, 251, (const uint32_t[]){0, 0, 0, 0}, 4);
        /* source level one fits destination level zero; all cube faces are copied, independently of scissor */
        ios_call(context, &memory, 913, (const uint32_t[]){textures[cube * 2 + 1], textures[cube * 2], 1, 2}, 4);
        GLint after = 0;
        glGetIntegerv(cube ? GL_TEXTURE_BINDING_CUBE_MAP : GL_TEXTURE_BINDING_2D, &after);
        CHECK(after == binding);
        ios_call(context, &memory, 63, (const uint32_t[]){GL_SCISSOR_TEST}, 1);
        for (unsigned level = 0; level < 2; level++) for (unsigned face = 0; face < (cube ? 6u : 1u); face++) {
            glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                cube ? GL_TEXTURE_CUBE_MAP_POSITIVE_X + face : GL_TEXTURE_2D, textures[cube * 2 + 1], (GLint)level);
            CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
            uint8_t pixel[4];
            glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
            CHECK(pixel[0] == 100 + level * 60 && pixel[1] == 20 + face * 30 && pixel[2] == 0 && pixel[3] == 255);
        }
    }
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    const uint32_t invalid[][5] = {
        {0, textures[0], 0, 1, GL_INVALID_VALUE},
        {textures[1], textures[0], UINT32_MAX, 1, GL_INVALID_VALUE},
        {textures[1], textures[0], 0, 0, GL_INVALID_VALUE},
        {textures[1], textures[0], 2, 2, GL_INVALID_VALUE},
        {textures[1], textures[0], 0, 3, GL_INVALID_OPERATION},
        {textures[1], textures[2], 1, 2, GL_INVALID_OPERATION},
    };
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(invalid[0]); i++) {
        ios_call(context, &memory, 913, invalid[i], 4);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == invalid[i][4]);
    }
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, textures[4]}, 2);
    ios_call(context, &memory, 912, (const uint32_t[]){GL_TEXTURE_2D, 2, GL_RGB565, 2, 2}, 5);
    ios_call(context, &memory, 913, (const uint32_t[]){textures[4], textures[0], 1, 2}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    CHECK(brighton_ios_gl_create(context, &child) == 0);
    ios_call(child, &memory, 913, (const uint32_t[]){textures[0], textures[1], 0, 2}, 4);
    CHECK(ios_call(child, &memory, 102, NULL, 0) == GL_NO_ERROR);
    memcpy(memory.bytes + 0x100, textures, 4);
    ios_call(child, &memory, 59, (const uint32_t[]){1, 0x100}, 2);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    ios_call(context, &memory, 913, (const uint32_t[]){textures[1], textures[0], 1, 2}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    /* binding a reused name must not inherit its deleted immutable storage record */
    ios_call(context, &memory, 5, (const uint32_t[]){GL_TEXTURE_2D, textures[0]}, 2);
    ios_call(context, &memory, 301, (const uint32_t[]){GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0}, 9);
    ios_call(context, &memory, 913, (const uint32_t[]){textures[1], textures[0], 1, 1}, 4);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_OPERATION);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    memcpy(memory.bytes + 0x100, textures, sizeof(textures));
    ios_call(context, &memory, 59, (const uint32_t[]){5, 0x100}, 2);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("immutable mip copies, cube faces, shared storage, invalid ranges and name reuse passed");
}

static GLuint ios_separable_program(uint32_t context, struct ios_memory *memory, GLenum type, const char *source) {
    uint32_t address = 0x2000;
    memcpy(memory->bytes + 0x100, &address, 4);
    CHECK(strlen(source) < 8192);
    strcpy((char *)memory->bytes + address, source);
    GLuint program = ios_call(context, memory, 813, (const uint32_t[]){type, 1, 0x100}, 3);
    CHECK(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[2048];
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "separable program: %s\n", log);
    }
    CHECK(linked);
    ios_call(context, memory, 658, (const uint32_t[]){program, GL_PROGRAM_SEPARABLE, 0x180}, 3);
    GLint separable;
    memcpy(&separable, memory->bytes + 0x180, 4);
    CHECK(separable == GL_TRUE);
    return program;
}

static void ios_pipeline_test(void) {
    struct ios_memory memory = {.writable = sizeof(memory.bytes)};
    uint32_t context = 0, child = 0, surface = 0;
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    if (!host_has_extension("GL_EXT_separate_shader_objects")) {
        char extensions[2048];
        uint32_t length = 0;
        CHECK(brighton_ios_gl_string(context, GL_EXTENSIONS, extensions, sizeof(extensions), &length) == 0);
        CHECK(!strstr(extensions, "GL_EXT_separate_shader_objects"));
        CHECK(brighton_ios_gl_destroy(context) == 0);
        return;
    }
    CHECK(brighton_ios_gl_surface_create(context, 4, 4, &surface) == 0);
    CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    GLuint vertex = ios_separable_program(context, &memory, GL_VERTEX_SHADER,
        "#version 100\n#extension GL_EXT_separate_shader_objects : require\n"
        "attribute vec2 position;varying mediump vec4 colour;uniform mat4 transform;void main(){colour=vec4(1.);gl_Position=transform*vec4(position,0.,1.);}");
    GLuint fragment = ios_separable_program(context, &memory, GL_FRAGMENT_SHADER,
        "#version 100\n#extension GL_EXT_separate_shader_objects : require\n"
        "precision mediump float;varying vec4 colour;uniform vec4 tint;void main(){gl_FragColor=tint*colour;}");
    ios_call(context, &memory, 816, (const uint32_t[]){1, 0x180}, 2);
    GLuint pipeline;
    memcpy(&pipeline, memory.bytes + 0x180, 4);
    CHECK(pipeline);
    CHECK(!ios_call(context, &memory, 817, &pipeline, 1));
    ios_call(context, &memory, 814, &pipeline, 1);
    CHECK(ios_call(context, &memory, 817, &pipeline, 1));
    ios_call(context, &memory, 811, (const uint32_t[]){pipeline, GL_VERTEX_SHADER_BIT, vertex}, 3);
    ios_call(context, &memory, 811, (const uint32_t[]){pipeline, GL_FRAGMENT_SHADER_BIT, fragment}, 3);
    ios_call(context, &memory, 818, (const uint32_t[]){pipeline, GL_VERTEX_SHADER, 0x180}, 3);
    GLuint queried;
    memcpy(&queried, memory.bytes + 0x180, 4);
    CHECK(queried == vertex);
    ios_call(context, &memory, 104, (const uint32_t[]){GL_PROGRAM_PIPELINE_BINDING, 0x180}, 2);
    memcpy(&queried, memory.bytes + 0x180, 4);
    CHECK(queried == pipeline);

    GLint tint = glGetUniformLocation(fragment, "tint"), transform = glGetUniformLocation(vertex, "transform");
    CHECK(tint >= 0 && transform >= 0);
    const GLfloat identity[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
    memcpy(memory.bytes + 0x400, identity, sizeof(identity));
    ios_call(context, &memory, 839, (const uint32_t[]){vertex, (uint32_t)transform, 1, 0, 0x400}, 5);
    const GLfloat colour[4] = {0, 1, 0, 1};
    memcpy(memory.bytes + 0x400, colour, sizeof(colour));
    ios_call(context, &memory, 836, (const uint32_t[]){fragment, (uint32_t)tint, 1, 0x400}, 4);
    GLint current = -1;
    glGetIntegerv(GL_CURRENT_PROGRAM, &current);
    CHECK(current == 0);
    GLfloat value[4];
    glGetUniformfv(fragment, tint, value);
    CHECK(!memcmp(value, colour, sizeof(value)));
    const GLfloat points[] = {-1,-1, 1,-1, -1,1, 1,1};
    memcpy(memory.bytes + 0x500, points, sizeof(points));
    GLint position = glGetAttribLocation(vertex, "position");
    CHECK(position >= 0);
    ios_call(context, &memory, 511, (const uint32_t[]){(uint32_t)position, 2, GL_FLOAT, 0, 0, 0x500}, 6);
    ios_call(context, &memory, 512, (const uint32_t[]){(uint32_t)position}, 1);
    ios_call(context, &memory, 335, (const uint32_t[]){0, 0, 4, 4}, 4);
    ios_call(context, &memory, 65, (const uint32_t[]){GL_TRIANGLE_STRIP, 0, 4}, 3);
    uint8_t pixel[4] = {0};
    glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 0 && pixel[1] == 255 && pixel[2] == 0 && pixel[3] == 255);
    ios_call(context, &memory, 812, (const uint32_t[]){pipeline, fragment}, 2);
    ios_call(context, &memory, 818, (const uint32_t[]){pipeline, GL_ACTIVE_PROGRAM, 0x180}, 3);
    memcpy(&queried, memory.bytes + 0x180, 4);
    CHECK(queried == fragment);
    ios_call(context, &memory, 605, (const uint32_t[]){(uint32_t)tint, 0x3F800000, 0, 0, 0x3F800000}, 5);
    ios_call(context, &memory, 65, (const uint32_t[]){GL_TRIANGLE_STRIP, 0, 4}, 3);
    glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);
    ios_call(context, &memory, 819, &pipeline, 1);
    ios_call(context, &memory, 818, (const uint32_t[]){pipeline, GL_VALIDATE_STATUS, 0x180}, 3);
    memcpy(&queried, memory.bytes + 0x180, 4);
    CHECK(queried == GL_TRUE);
    ios_call(context, &memory, 820, (const uint32_t[]){pipeline, 8, 0x180, 0x200}, 4);
    CHECK(memory.bytes[0x200] == 0);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);

    ios_call(context, &memory, 600, (const uint32_t[]){UINT32_MAX}, 1);
    CHECK(ios_call(context, &memory, 102, NULL, 0) != GL_NO_ERROR);
    ios_call(context, &memory, 65, (const uint32_t[]){GL_TRIANGLE_STRIP, 0, 4}, 3);
    glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    CHECK(pixel[0] == 255 && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);

    uint32_t failed_result = 0;
    CHECK(brighton_ios_gl_execute(context, 813, (const uint32_t[]){GL_VERTEX_SHADER, 1, sizeof(memory.bytes) - 2}, 3,
        ios_transfer, &memory, &failed_result) == BRIGHTON_GL_MEMORY && !failed_result);
    ios_call(context, &memory, 813, (const uint32_t[]){GL_VERTEX_SHADER, UINT32_MAX, 0}, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 816, (const uint32_t[]){UINT32_MAX, 0}, 2);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    uint32_t bad_source = 0x2000;
    memcpy(memory.bytes + 0x100, &bad_source, 4);
    strcpy((char *)memory.bytes + bad_source, "this is not GLSL");
    GLuint failed_program = ios_call(context, &memory, 813, (const uint32_t[]){GL_VERTEX_SHADER, 1, 0x100}, 3);
    CHECK(failed_program);
    GLint linked = 1;
    glGetProgramiv(failed_program, GL_LINK_STATUS, &linked);
    CHECK(!linked);
    ios_call(context, &memory, 660, (const uint32_t[]){failed_program, 128, 0x180, 0x200}, 4);
    CHECK(memory.bytes[0x200]);
    ios_call(context, &memory, 591, &failed_program, 1);

    /* a monolithic program takes precedence; direct uniforms leave it and the pipeline selected */
    GLuint mono = ios_call(context, &memory, 597, NULL, 0);
    GLuint vs = ios_shader(context, &memory, GL_VERTEX_SHADER,
        "attribute vec2 position;void main(){gl_Position=vec4(position,0.,1.);}");
    GLuint fs = ios_shader(context, &memory, GL_FRAGMENT_SHADER,
        "precision mediump float;void main(){gl_FragColor=vec4(0.,0.,1.,1.);}");
    ios_call(context, &memory, 598, (const uint32_t[]){mono, vs}, 2);
    ios_call(context, &memory, 598, (const uint32_t[]){mono, fs}, 2);
    ios_call(context, &memory, 599, &mono, 1);
    ios_call(context, &memory, 600, &mono, 1);
    ios_call(context, &memory, 828, (const uint32_t[]){fragment, (uint32_t)tint, 0, 0x3F800000, 0, 0x3F800000}, 6);
    glGetIntegerv(GL_CURRENT_PROGRAM, &current);
    CHECK((GLuint)current == mono);
    glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING, &current);
    CHECK((GLuint)current == pipeline);
    ios_call(context, &memory, 600, (const uint32_t[]){0}, 1);

    uint32_t output = 0;
    memset(memory.bytes + 0x200, 0xA5, 16);
    memory.writable = 0x208;
    CHECK(brighton_ios_gl_execute(context, 820, (const uint32_t[]){pipeline, 16, 0x180, 0x200}, 4,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    CHECK(memory.bytes[0x200] == 0xA5);
    CHECK(brighton_ios_gl_execute(context, 818, (const uint32_t[]){pipeline, GL_ACTIVE_PROGRAM, 0x207}, 3,
        ios_transfer, &memory, &output) == BRIGHTON_GL_MEMORY);
    memory.writable = sizeof(memory.bytes);
    ios_call(context, &memory, 811, (const uint32_t[]){pipeline, 4, vertex}, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 689, (const uint32_t[]){vertex, GL_PROGRAM_SEPARABLE, 2}, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_VALUE);
    ios_call(context, &memory, 689, (const uint32_t[]){vertex, 0xFFFFFFFF, 1}, 3);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
    ios_call(context, &memory, 828, (const uint32_t[]){0xFFFFFFFF, (uint32_t)tint, 0, 0, 0, 0}, 6);
    CHECK(ios_call(context, &memory, 102, NULL, 0) != GL_NO_ERROR);
    glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING, &current);
    CHECK((GLuint)current == pipeline);

    CHECK(brighton_ios_gl_create(context, &child) == 0);
    CHECK(glIsProgram(vertex) && glIsProgram(fragment));
    CHECK(!ios_call(child, &memory, 817, &pipeline, 1));
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    memcpy(memory.bytes + 0x180, &pipeline, 4);
    ios_call(context, &memory, 815, (const uint32_t[]){1, 0x180}, 2);
    CHECK(!ios_call(context, &memory, 817, &pipeline, 1));
    glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING, &current);
    CHECK(current == 0);
    const GLuint objects[] = {vertex, fragment, mono, vs, fs};
    for (unsigned i = 0; i < sizeof(objects) / sizeof(objects[0]); i++) ios_call(context, &memory, 591, objects + i, 1);
    CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_NO_ERROR);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    puts("separable shaders, pipeline pixels, uniforms, sharing, bounds and deletion passed");
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--copy-attributes")) { ios_copy_attributes_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--fetch-image")) { ios_texture_fetch_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--get-image")) { ios_get_texture_image_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--smoothing")) { ios_smoothing_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--float-targets")) { ios_float_targets_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--planes")) { ios_planar_image_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--markers")) { ios_marker_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--point-fade")) { ios_point_fade_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--copy-levels")) { ios_copy_texture_levels_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--pipelines")) { ios_pipeline_test(); return 0; }
    if (argc == 2 && !strcmp(argv[1], "--drawable-formats")) { ios_drawable_formats_test(); return 0; }
    if (argc == 1) brighton_stats_enable(1);
    if (argc == 1) { ios_copy_attributes_test(); ios_texture_fetch_test(); ios_get_texture_image_test(); ios_smoothing_test(); ios_float_targets_test(); ios_planar_image_test(); ios_marker_test(); ios_point_fade_test(); ios_copy_texture_levels_test(); ios_pipeline_test(); ios_drawable_formats_test(); ios_msaa_test(); ios_fixed_extensions_test(); }
    if (argc == 2 && !strcmp(argv[1], "--missing-fixed-extensions")) {
        struct ios_memory memory = {.writable = 8192};
        uint32_t context = 0;
        CHECK(brighton_ios_gl_create(0, &context) == 0);
        const char *host = (const char *)glGetString(GL_EXTENSIONS);
        CHECK(host && !strstr(host, "GL_EXT_clip_cull_distance") && !strstr(host, "GL_EXT_shader_framebuffer_fetch "));
        ios_call(context, &memory, 72, (const uint32_t[]){0x3000}, 1);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
        CHECK(ios_call(context, &memory, 143, (const uint32_t[]){0x3000}, 1) == 0);
        ios_call(context, &memory, 72, (const uint32_t[]){0xBF2}, 1);
        CHECK(ios_call(context, &memory, 102, NULL, 0) == GL_INVALID_ENUM);
        CHECK(ios_call(context, &memory, 143, (const uint32_t[]){0xBF2}, 1) == 0);
        CHECK(brighton_ios_gl_destroy(context) == 0);
        puts("missing clipping and coherent fetch do not enable ineffective ES1 state");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--missing-extensions")) {
        struct ios_memory memory = {.writable = 8192};
        uint32_t context = 0, output = 0, length = 0;
        CHECK(brighton_ios_gl_create(0, &context) == 0);
        const char *host = (const char *)glGetString(GL_EXTENSIONS);
        CHECK(host && !strstr(host, "GL_EXT_occlusion_query_boolean"));
        char extensions[1024];
        CHECK(brighton_ios_gl_string(context, GL_EXTENSIONS, extensions, sizeof(extensions), &length) == 0);
        CHECK(!strstr(extensions, "GL_EXT_occlusion_query_boolean"));
        const uint32_t queries[] = {1, 0x100};
        CHECK(brighton_ios_gl_execute(context, 634, queries, 2, ios_transfer, &memory, &output) == BRIGHTON_GL_UNSUPPORTED);
        const uint32_t fence_sync[] = {0x9117, 0};
        CHECK(ios_call(context, &memory, 905, fence_sync, 2) != 0);
        CHECK(brighton_ios_gl_destroy(context) == 0);
        puts("missing host queries are not advertised or replaced by success");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--image-upload-sync")) {
        image_upload_sync_test();
        image_sampler_test();
    image_upload_test();
        puts("image upload sync checks passed");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--displayed-image-cache")) {
        ios_sync_test();
    displayed_image_cache_test();
        puts("displayed image cache checks passed");
        return 0;
    }
    uint32_t context = 17, child = 0, isolated = 0, surface = 17;
    CHECK(brighton_ios_gl_create(999, &context) == BRIGHTON_GL_STALE && context == 0);
    CHECK(brighton_ios_gl_create(0, &context) == 0 && context != 0);
    printf("ios GL test renderer: %s\n", glGetString(GL_RENDERER));
    ios_texture_transfer(context);
    ios_texture_formats(context);
    GLuint object;
    glGenTextures(1, &object);
    glBindTexture(GL_TEXTURE_2D, object);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    CHECK(glIsTexture(object));
    CHECK(brighton_ios_gl_create(context, &child) == 0);
    CHECK(glIsTexture(object));
    CHECK(brighton_ios_gl_create(0, &isolated) == 0);
    CHECK(!glIsTexture(object));
    CHECK(brighton_ios_gl_destroy(isolated) == 0);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(glIsTexture(object));
    uint32_t shader = 0, program = 0, output = 17;
    const uint32_t shader_type[] = {GL_VERTEX_SHADER};
    CHECK(brighton_ios_gl_scalar(context, 594, shader_type, 1, &shader) == 0 && shader);
    CHECK(brighton_ios_gl_scalar(context, 597, NULL, 0, &program) == 0 && program && program != shader);
    CHECK(brighton_ios_gl_scalar(context, 655, &shader, 1, &output) == 0 && output == GL_TRUE);
    CHECK(brighton_ios_gl_scalar(context, 656, &program, 1, &output) == 0 && output == GL_TRUE);
    CHECK(brighton_ios_gl_scalar(context, 591, &shader, 1, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 591, &program, 1, &output) == 0);
    CHECK(!glIsShader(shader) && !glIsProgram(program));
    CHECK(brighton_ios_gl_scalar(context, 595, NULL, 0, &output) == BRIGHTON_GL_UNSUPPORTED && output == 0);
    CHECK(brighton_ios_gl_scalar(context, 914, NULL, 0, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_scalar(context, 10, NULL, 1, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_arity(470) == 2);
    const uint32_t finish_texture[] = {0x1702, object};
    const uint32_t finish_default[] = {0x1702, 0};
    const uint32_t finish_invalid[] = {0x1702, 0xffffffff};
    const uint32_t finish_enum[] = {GL_RENDERBUFFER, object};
    CHECK(brighton_ios_gl_scalar(context, 470, finish_texture, 2, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 470, finish_default, 2, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 470, finish_texture, 1, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(brighton_ios_gl_scalar(context, 470, finish_invalid, 2, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 102, NULL, 0, &output) == 0 && output == GL_INVALID_OPERATION);
    CHECK(brighton_ios_gl_scalar(context, 470, finish_enum, 2, &output) == 0);
    CHECK(brighton_ios_gl_scalar(context, 102, NULL, 0, &output) == 0 && output == GL_INVALID_OPERATION);
    CHECK(brighton_ios_gl_scalar(context, 102, NULL, 0, &output) == 0 && output == GL_NO_ERROR);
    const uint32_t invalid_cap[] = {0xffffffff};
    CHECK(brighton_ios_gl_scalar(context, 72, invalid_cap, 1, &output) == 0);
    CHECK(brighton_ios_gl_surface_create(context, 0, 4, &surface) == BRIGHTON_GL_ARGUMENT && surface == 0);
    CHECK(brighton_ios_gl_surface_create(context, 4097, 1, &surface) == BRIGHTON_GL_ARGUMENT && surface == 0);
    CHECK(brighton_ios_gl_surface_create(context, 4096, 4096, &surface) == BRIGHTON_GL_CAPACITY && surface == 0);
    CHECK(brighton_ios_gl_surface_create(context, 4, 4, &surface) == 0);
    CHECK(brighton_ios_gl_scalar(context, 102, NULL, 0, &output) == 0 && output == GL_INVALID_ENUM);
    CHECK(brighton_ios_gl_scalar(context, 102, NULL, 0, &output) == 0 && output == GL_NO_ERROR);
    CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    const uint32_t default_bind[] = {GL_FRAMEBUFFER, 0};
    CHECK(brighton_ios_gl_scalar(context, 672, default_bind, 2, &output) == 0);
    GLint bound = 0;
    GLuint expected = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &bound);
    CHECK(brighton_ios_gl_framebuffer(context, &expected) == 0 && expected && expected == (GLuint)bound);
    CHECK(brighton_ios_gl_destroy(context) == BRIGHTON_GL_BUSY);
    render(context, surface, 1, 0, 0);
    struct consumer consumer = consumer_create();
    struct brighton_gl_frame red = {0}, green = {0};
    CHECK(acquire_frame(consumer.texture, &red) == 0 && red.width == 4 && red.height == 4);
    verify_frame(&consumer, 255, 0, 0);
    CHECK(brighton_ios_gl_acquire(consumer.texture, &green) == BRIGHTON_GL_STALE && green.lease == 0);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == BRIGHTON_GL_BUSY);
    render(context, surface, 0, 1, 0);
    consumer_current(&consumer);
    CHECK(acquire_frame(consumer.texture, &green) == 0);
    verify_frame(&consumer, 0, 255, 0);
    CHECK(brighton_ios_gl_surface_bind(context, surface) == 0);
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    CHECK(brighton_ios_gl_present(context, surface) == BRIGHTON_GL_BUSY);
    CHECK(brighton_ios_gl_release(red.lease) == BRIGHTON_GL_EGL);
    consumer_current(&consumer);
    CHECK(brighton_ios_gl_release(red.lease) == 0);
    CHECK(brighton_ios_gl_release(green.lease) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(brighton_ios_gl_present(context, surface) == 0);
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, consume_thread, NULL) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(pthread_create(&thread, NULL, wrong_thread, &context) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    for (unsigned i = 0; i < 100; i++) render(context, surface, 1, 0, 0);
    render(context, surface, 0, 1, 0);
    consumer_current(&consumer);
    CHECK(acquire_frame(consumer.texture, &green) == 0);
    verify_frame(&consumer, 0, 255, 0);
    CHECK(brighton_ios_gl_release(green.lease) == 0);
    consumer_destroy(&consumer);
    render(context, surface, 1, 0, 0);
    consumer = consumer_create();
    CHECK(acquire_frame(consumer.texture, &red) == 0);
    verify_frame(&consumer, 255, 0, 0);
    CHECK(brighton_ios_gl_release(red.lease) == 0);
    consumer_destroy(&consumer);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == 0);
    CHECK(brighton_ios_gl_surface_destroy(context, surface) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_current(context) == 0);
    glDeleteTextures(1, &object);
    ios_shader_draw(context);
    ios_fixed_test(context);
    ios_image_test(context);
    char text[1024];
    uint32_t length = 17;
    CHECK(brighton_ios_gl_string(context, GL_VERSION, text, sizeof(text), &length) == 0 && length == strlen(text) && !strncmp(text, "OpenGL ES 2.0", 13));
    CHECK(brighton_ios_gl_string(context, GL_EXTENSIONS, text, sizeof(text), &length) == 0 && length == strlen(text) && strstr(text, "GL_OES_rgb8_rgba8"));
    CHECK(strstr(text, "GL_IMG_texture_compression_pvrtc") && strstr(text, "GL_OES_mapbuffer") && strstr(text, "GL_APPLE_sync"));
    CHECK(length < 1024 - 1);
    CHECK(brighton_ios_gl_string(context, GL_EXTENSIONS, text, 8, &length) == BRIGHTON_GL_CAPACITY && length == 0 && !text[0]);
    CHECK(brighton_ios_gl_string(context, 0x8a1e, text, sizeof(text), &length) == BRIGHTON_GL_UNSUPPORTED && length == 0);
    CHECK(brighton_ios_gl_string(999, GL_VENDOR, text, sizeof(text), &length) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    CHECK(brighton_ios_gl_current(context) == BRIGHTON_GL_STALE);
    CHECK(brighton_ios_gl_create(0, &child) == 0 && child != context);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    wake_frame_test();
    ios_sync_test();
    ios_deferred_finish_test();
    displayed_image_cache_test();
    image_upload_sync_test();
    image_sampler_test();
    image_upload_test();
    image_read_test();
    if (argc == 1) {
        /* the whole run went through the counters */
        uint64_t values[BRIGHTON_STAT_COUNT], calls[BRIGHTON_STATS_SLOTS], times[BRIGHTON_STATS_SLOTS], failed[BRIGHTON_STATS_SLOTS];
        int32_t results[BRIGHTON_STATS_SLOTS];
        CHECK(brighton_stats_read(values, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
        CHECK(values[BRIGHTON_STAT_GL_CALLS] > 100 && values[BRIGHTON_STAT_GL_NANOSECONDS] > 0);
        CHECK(values[BRIGHTON_STAT_GL_FAILED] > 0 && values[BRIGHTON_STAT_GL_UNSUPPORTED] <= values[BRIGHTON_STAT_GL_FAILED]);
        CHECK(values[BRIGHTON_STAT_CONTEXTS_CREATED] >= 2 && values[BRIGHTON_STAT_CONTEXTS_LIVE] == 0);
        CHECK(values[BRIGHTON_STAT_IMAGE_UPLOADS] > 0 && values[BRIGHTON_STAT_IMAGE_UPLOAD_BYTES] > 0);
        brighton_stats_read_slots(calls, times, failed, results);
        uint64_t total = 0;
        for (int slot = 0; slot < BRIGHTON_STATS_SLOTS; slot++) total += calls[slot];
        CHECK(total == values[BRIGHTON_STAT_GL_CALLS]);
        brighton_stats_enable(0);
    }
    puts("ios GL contexts, sharegroups, EGL images, fences, frame leases and teardown passed");
    return 0;
}
