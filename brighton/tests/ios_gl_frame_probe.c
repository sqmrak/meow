#include "brighton_ios_gl.h"
#include "brighton_egl.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

/* host test aid: a display consumer that copies the newest presented frame, rows top first */
static EGLDisplay display = EGL_NO_DISPLAY;
static EGLContext context = EGL_NO_CONTEXT;
static EGLSurface surface = EGL_NO_SURFACE;
static GLuint texture, framebuffer;

static int consumer_create(void) {
    display = brighton_egl_acquire();
    if (display == EGL_NO_DISPLAY) return -1;
    EGLConfig config;
    EGLint count = 0;
    const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
    if (!eglChooseConfig(display, attributes, &config, 1, &count) || count != 1) return -1;
    context = eglCreateContext(display, config, EGL_NO_CONTEXT, client);
    surface = eglCreatePbufferSurface(display, config, size);
    if (context == EGL_NO_CONTEXT || surface == EGL_NO_SURFACE || !eglMakeCurrent(display, surface, surface, context)) return -1;
    glGenTextures(1, &texture);
    glGenFramebuffers(1, &framebuffer);
    return 0;
}

/* 0 copied a new frame, 1 none yet, negative on failure */
int brighton_test_frame(uint8_t *rgba, uint32_t capacity, uint32_t *width, uint32_t *height) {
    if (!rgba || !width || !height) return -1;
    if (context == EGL_NO_CONTEXT && consumer_create()) return -2;
    struct brighton_gl_frame frame;
    int status = brighton_ios_gl_acquire(texture, &frame);
    if (status == BRIGHTON_GL_BUSY || status == BRIGHTON_GL_STALE) return 1;
    if (status) return status;
    int result = 0;
    uint64_t bytes = (uint64_t)frame.width * frame.height * 4;
    if (bytes > capacity) result = -3;
    else {
        glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
        uint8_t *rows = malloc((size_t)bytes);
        if (!rows) result = -4;
        else {
            glReadPixels(0, 0, (GLsizei)frame.width, (GLsizei)frame.height, GL_RGBA, GL_UNSIGNED_BYTE, rows);
            for (uint32_t y = 0; y < frame.height; y++)
                memcpy(rgba + (size_t)y * frame.width * 4, rows + (size_t)(frame.top_origin ? y : frame.height - 1 - y) * frame.width * 4, (size_t)frame.width * 4);
            free(rows);
            *width = frame.width;
            *height = frame.height;
        }
    }
    int released = brighton_ios_gl_release(frame.lease);
    return result ? result : released;
}

struct texture_alias { uint32_t context, texture, key, width, height; };
static struct texture_alias aliases[1024];
static unsigned alias_count;

int brighton_test_image_bind(uint32_t id, uint32_t key, uint32_t width, uint32_t height, uint32_t *created) {
    int status = brighton_ios_gl_image_bind(id, key, width, height, created);
    if (!status && getenv("BRIGHTON_GL_TRACE")) {
        GLint texture = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        unsigned i = 0;
        while (i < alias_count && (aliases[i].context != id || aliases[i].texture != (uint32_t)texture)) i++;
        if (i == alias_count && alias_count < 1024) alias_count++;
        if (i < 1024) aliases[i] = (struct texture_alias){id, (uint32_t)texture, key, width, height};
        fprintf(stderr, "ios GL alias context %u texture %u surface %u size %u %u\n", id, texture, key, width, height);
    }
    return status;
}

/* records the ios CPU pixels before upload to separate raster errors from GL errors */
int brighton_test_image_upload(uint32_t id, uint32_t key, const uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format) {
    int result = brighton_ios_gl_image_upload(id, key, pixels, stride, width, height, format);
    if (result) return result;
    const char *directory = getenv("BRIGHTON_GL_DUMP");
    if (directory && (format == BRIGHTON_GL_IMAGE_RGBA || format == BRIGHTON_GL_IMAGE_BGRA) && pixels && width && height && stride >= width * 4u) {
        char path[4096];
        int length = snprintf(path, sizeof(path), "%s/surface-%u.rgba", directory, key);
        if (length < 0 || (size_t)length >= sizeof(path)) return BRIGHTON_GL_CAPACITY;
        FILE *file = fopen(path, "wb");
        if (!file) return BRIGHTON_GL_ARGUMENT;
        int failed = fprintf(file, "%u %u %u\n", width, height, format != BRIGHTON_GL_IMAGE_RGBA) < 0;
        for (uint32_t y = 0; y < height && !failed; y++)
            failed = fwrite(pixels + (size_t)y * stride, 4, width, file) != width;
        if (fclose(file) || failed) return BRIGHTON_GL_ARGUMENT;
        GLint previous = 0, bound = 0;
        GLuint target = 0;
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
        glGenFramebuffers(1, &target);
        glBindFramebuffer(GL_FRAMEBUFFER, target);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, (GLuint)bound, 0);
        uint8_t *gpu = malloc((size_t)width * height * 4);
        int readable = gpu && glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
        if (readable) glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, gpu);
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)previous);
        glDeleteFramebuffers(1, &target);
        if (readable) {
            length = snprintf(path, sizeof(path), "%s/gpu-%u.rgba", directory, key);
            if (length < 0 || (size_t)length >= sizeof(path)) { free(gpu); return BRIGHTON_GL_CAPACITY; }
            file = fopen(path, "wb");
            if (!file) { free(gpu); return BRIGHTON_GL_ARGUMENT; }
            failed = fprintf(file, "%u %u 0\n", width, height) < 0;
            if (fwrite(gpu, 4, (size_t)width * height, file) != (size_t)width * height) failed = 1;
            if (fclose(file) || failed) { free(gpu); return BRIGHTON_GL_ARGUMENT; }
        }
        free(gpu);
        if (!readable) return BRIGHTON_GL_GPU;
    }
    return 0;
}

/* keep ios errors pending while naming the host command that produced them */
int brighton_test_execute(uint32_t id, uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, uint32_t *output) {
    int result = brighton_ios_gl_execute(id, slot, words, count, memory, owner, output);
    if (!result && getenv("BRIGHTON_GL_TRACE") && (slot == 470 || slot == 677 || slot == 237)) {
        fprintf(stderr, "ios GL transfer context %u slot %u:", id, slot);
        for (size_t i = 0; i < count; i++) fprintf(stderr, " %08x", words[i]);
        fputc('\n', stderr);
    }
    const char *directory = getenv("BRIGHTON_GL_TEXTURE_DUMP");
    if (!result && directory && (slot == 301 || slot == 307) && count == 9 && words[8] && words[7] == GL_UNSIGNED_BYTE) {
        uint32_t width = words[slot == 301 ? 3 : 4], height = words[slot == 301 ? 4 : 5];
        uint32_t format = words[6], components = format == GL_RGBA || format == 0x80e1 ? 4 : format == GL_RGB ? 3 :
            format == GL_LUMINANCE || format == GL_ALPHA ? 1 : format == GL_LUMINANCE_ALPHA ? 2 : 0;
        GLint alignment = 0, texture = 0;
        glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        if (components && width && height && width <= 4096 && height <= 4096 && alignment > 0) {
            uint64_t row = (uint64_t)width * components, stride = (row + alignment - 1) & ~(uint64_t)(alignment - 1);
            uint64_t length = stride * (height - 1) + row;
            if (length <= 8u * 1024u * 1024u) {
                uint8_t *bytes = malloc(length);
                if (!bytes) return BRIGHTON_GL_CAPACITY;
                if (memory(owner, BRIGHTON_GL_READ, words[8], bytes, (uint32_t)length)) { free(bytes); return BRIGHTON_GL_MEMORY; }
                static unsigned sequence;
                char path[4096];
                int n = snprintf(path, sizeof(path), "%s/texture-%04u-%u-%u.pixels", directory, sequence++, id, texture);
                if (n < 0 || (size_t)n >= sizeof(path)) { free(bytes); return BRIGHTON_GL_CAPACITY; }
                FILE *file = fopen(path, "wb");
                if (!file) { free(bytes); return BRIGHTON_GL_ARGUMENT; }
                int failed = fprintf(file, "%u %u %u %u %u %u\n", width, height, format, slot, words[2], words[3]) < 0;
                for (uint32_t y = 0; y < height && !failed; y++) failed = fwrite(bytes + y * stride, 1, row, file) != row;
                free(bytes);
                if (fclose(file) || failed) return BRIGHTON_GL_ARGUMENT;
            }
        }
    }
    if (!result && slot != 102 && getenv("BRIGHTON_GL_TRACE")) {
        GLenum error = glGetError();
        if (error != GL_NO_ERROR) {
            static unsigned reported;
            if (reported++ < 256) {
                fprintf(stderr, "ios GL host error %04x at slot %u:", error, slot);
                for (size_t i = 0; i < count; i++) fprintf(stderr, " %08x", words[i]);
                fputc('\n', stderr);
            }
            int queued = brighton_ios_gl_error(id, error);
            if (queued) return queued;
        }
    }
    return result;
}
