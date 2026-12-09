#include "brighton_gpu.h"
#include "brighton_frame.h"
#include "brighton_egl.h"
#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <android/log.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>

/* the session worker owns the egl context and its native window */
static EGLDisplay display = EGL_NO_DISPLAY;
static EGLContext context = EGL_NO_CONTEXT;
static EGLSurface surface = EGL_NO_SURFACE;
static EGLConfig config;
static EGLint native_format;
static ANativeWindow *target;
static GLuint program, texture, ios_texture;
static GLint rgba_uniform;
static uint64_t ios_lease;
static int shown_turns, panel_width, panel_height;
static char dump_directory[256];
static int dump_sequence;
static uint8_t previous_frame[768 * 1024 * 4];
static struct brighton_frame_cache frame_cache = {previous_frame, sizeof(previous_frame), 0};

int brighton_gpu_release(void) {
    int result = 0;
    if (display != EGL_NO_DISPLAY) {
        if (ios_lease) {
            if (!eglMakeCurrent(display, surface, surface, context)) return -6;
            int released = brighton_ios_gl_release(ios_lease);
            if (released != 0) {
                __android_log_print(ANDROID_LOG_ERROR, "Brighton", "ios GPU cleanup failed: %d", released);
                return -7;
            }
            ios_lease = 0;
        }
        if (context != EGL_NO_CONTEXT && surface != EGL_NO_SURFACE) {
            if (eglMakeCurrent(display, surface, surface, context)) {
                if (texture) glDeleteTextures(1, &texture);
                if (ios_texture) glDeleteTextures(1, &ios_texture);
                if (program) glDeleteProgram(program);
            } else result = -6;
        }
        if (!eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) result = -6;
        if (surface != EGL_NO_SURFACE && !eglDestroySurface(display, surface)) result = -6;
        if (context != EGL_NO_CONTEXT && !eglDestroyContext(display, context)) result = -6;
        if (brighton_egl_release(display) != 0) result = -6;
    }
    if (target) ANativeWindow_release(target);
    target = NULL;
    display = EGL_NO_DISPLAY;
    context = EGL_NO_CONTEXT;
    surface = EGL_NO_SURFACE;
    program = texture = ios_texture = 0;
    frame_cache.valid = 0;
    return result;
}

static GLuint shader(GLenum type, const char *source) {
    GLuint object = glCreateShader(type);
    if (!object) return 0;
    glShaderSource(object, 1, &source, NULL);
    glCompileShader(object);
    GLint compiled = 0;
    glGetShaderiv(object, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        char message[1024] = {0};
        glGetShaderInfoLog(object, sizeof(message), NULL, message);
        __android_log_print(ANDROID_LOG_ERROR, "Brighton", "gpu shader: %s", message);
        glDeleteShader(object);
        return 0;
    }
    return object;
}


/* each corner of the view, top origin and unit size, lands on the upright ipod where the rotation puts it */
static void quad(int flip, int turns) {
    static const GLfloat corners[4][2] = {{-1, -1}, {1, -1}, {-1, 1}, {1, 1}};
    GLfloat vertices[16];
    for (int i = 0; i < 4; i++) {
        GLfloat vx = (corners[i][0] + 1) / 2, vy = (1 - corners[i][1]) / 2, px, py;
        switch (turns & 3) {
        case 1: px = 1 - vy; py = vx; break;
        case 2: px = 1 - vx; py = 1 - vy; break;
        case 3: px = vy; py = 1 - vx; break;
        default: px = vx; py = vy; break;
        }
        vertices[i * 4] = corners[i][0];
        vertices[i * 4 + 1] = corners[i][1];
        vertices[i * 4 + 2] = px;
        vertices[i * 4 + 3] = flip ? py : 1 - py;
    }
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat), vertices);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(GLfloat), vertices + 2);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

static int verify_pixels(void) {
    const uint8_t input[] = {0,0,255,255, 0,255,0,255, 255,0,0,255, 255,255,255,255};
    const uint8_t expected[] = {0,0,255,255, 255,255,255,255, 255,0,0,255, 0,255,0,255};
    uint8_t result[16] = {0};
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, input);
    glViewport(0, 0, 2, 2);
    quad(1, 0);
    glReadPixels(0, 0, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, result);
    if (glGetError() != GL_NO_ERROR || memcmp(result, expected, sizeof(result)) != 0) return -7;
    __android_log_print(ANDROID_LOG_INFO, "Brighton", "gpu pixel check passed (bgra, orientation and alpha)");
    return 0;
}

/* a window surface keeps the buffer size it was created with, so a turn or a new window needs a new surface on the
   same context. the caller drops its extra reference when the window is already the target */
static int attach_surface(ANativeWindow *window, int turns) {
    int result = 0;
    if (surface != EGL_NO_SURFACE) {
        if (!eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT) || !eglDestroySurface(display, surface)) result = -6;
        else surface = EGL_NO_SURFACE;
    }
    if (window != target) {
        if (target) ANativeWindow_release(target);
        target = window;
    }
    shown_turns = turns & 3;
    if (result) return result;
    if (ANativeWindow_setBuffersGeometry(target, turns & 1 ? panel_height : panel_width, turns & 1 ? panel_width : panel_height, native_format) != 0) return -6;
    surface = eglCreateWindowSurface(display, config, target, NULL);
    if (surface == EGL_NO_SURFACE || !eglMakeCurrent(display, surface, surface, context)) return -6;
    if (!eglSwapInterval(display, 1)) return -6;
    /* a new surface has no previous image, an identical frame must still be drawn */
    frame_cache.valid = 0;
    return 0;
}

static int initialize(ANativeWindow *window, int turns) {
    target = window;
    display = brighton_egl_acquire();
    if (display == EGL_NO_DISPLAY) return -7;
    const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLint count = 0;
    if (!eglChooseConfig(display, attributes, &config, 1, &count) || count != 1 ||
        !eglGetConfigAttrib(display, config, EGL_NATIVE_VISUAL_ID, &native_format)) return -7;
    const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    context = eglCreateContext(display, config, EGL_NO_CONTEXT, client);
    if (context == EGL_NO_CONTEXT) return -7;
    int attached = attach_surface(window, turns);
    if (attached != 0) return attached;
    GLuint vertex = shader(GL_VERTEX_SHADER,
        "attribute vec2 position; attribute vec2 coordinate; varying vec2 uv;"
        "void main(){gl_Position=vec4(position,0.0,1.0);uv=coordinate;}");
    GLuint fragment = shader(GL_FRAGMENT_SHADER,
        "precision mediump float; uniform sampler2D pixels; uniform bool rgba; varying vec2 uv;"
        "void main(){vec4 p=texture2D(pixels,uv);gl_FragColor=vec4(rgba?p.rgb:p.bgr,1.0);}");
    if (!vertex || !fragment) {
        if (vertex) glDeleteShader(vertex);
        if (fragment) glDeleteShader(fragment);
        return -7;
    }
    program = glCreateProgram();
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glBindAttribLocation(program, 0, "position");
    glBindAttribLocation(program, 1, "coordinate");
    glLinkProgram(program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return -7;
    glUseProgram(program);
    glUniform1i(glGetUniformLocation(program, "pixels"), 0);
    rgba_uniform = glGetUniformLocation(program, "rgba");
    if (rgba_uniform < 0) return -7;
    glUniform1i(rgba_uniform, 0);
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glDisable(GL_DITHER);
    glDisable(GL_BLEND);
    if (verify_pixels() != 0) return -7;
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, panel_width, panel_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenTextures(1, &ios_texture);
    glBindTexture(GL_TEXTURE_2D, ios_texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindTexture(GL_TEXTURE_2D, texture);
    return glGetError() == GL_NO_ERROR ? 0 : -7;
}

void brighton_gpu_set_dump_directory(const char *directory) {
    snprintf(dump_directory, sizeof(dump_directory), "%s", directory ? directory : "");
}

/* `setprop debug.brighton.dump N` writes the next N drawn frames as seq-NNN.ppm into the dump directory,
   what the phone really shows when a glitch does not reproduce on the host */
static void dump_frame(int width, int height) {
    char value[PROP_VALUE_MAX] = "";
    if (!dump_directory[0] || __system_property_get("debug.brighton.dump", value) <= 0) { dump_sequence = 0; return; }
    int wanted = atoi(value);
    if (wanted <= 0 || wanted > 60 || dump_sequence >= wanted) return;
    uint8_t *rgba = malloc((size_t)width * height * 4);
    if (!rgba) return;
    glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
    char path[320];
    snprintf(path, sizeof(path), "%s/seq-%03d.ppm", dump_directory, dump_sequence);
    FILE *file = fopen(path, "wb");
    if (file) {
        fprintf(file, "P6\n%d %d\n255\n", width, height);
        for (int y = height - 1; y >= 0; y--) {
            for (int x = 0; x < width; x++) fwrite(rgba + ((size_t)y * width + x) * 4, 1, 3, file);
        }
        if (fclose(file) == 0) dump_sequence++;
    }
    free(rgba);
}

int brighton_gpu_draw(ANativeWindow *window, const uint8_t *pixels, int turns) {
    return brighton_gpu_draw_panel(window, pixels, turns, 640, 960);
}

int brighton_gpu_panel_supported(int width, int height) {
    return (width == 320 && height == 480) || (width == 640 && height == 960) || (width == 768 && height == 1024);
}

int brighton_gpu_draw_panel(ANativeWindow *window, const uint8_t *pixels, int turns, int width, int height) {
    if (turns < 0 || turns > 3 || !brighton_gpu_panel_supported(width, height)) {
        if (window) ANativeWindow_release(window);
        return -1;
    }
    if (!window || (!pixels && !brighton_ios_gl_has_frame())) {
        if (window) ANativeWindow_release(window);
        return -1;
    }
    if (width != panel_width || height != panel_height) {
        int cleaned = brighton_gpu_release();
        if (cleaned != 0) { ANativeWindow_release(window); return cleaned; }
        panel_width = width;
        panel_height = height;
        frame_cache.capacity = (size_t)width * height * 4;
    }
    /* the buffer shape follows the turn, which needs a new window surface */
    if (window != target || turns != shown_turns) {
        int result;
        if (context != EGL_NO_CONTEXT && !ios_lease) {
            if (window == target) ANativeWindow_release(window);
            result = attach_surface(window, turns);
        } else {
            int cleaned = brighton_gpu_release();
            if (cleaned != 0) { ANativeWindow_release(window); return cleaned; }
            result = initialize(window, turns);
        }
        if (result != 0) {
            __android_log_print(ANDROID_LOG_ERROR, "Brighton", "gpu setup failed: %d, egl 0x%x", result, eglGetError());
            int cleanup = brighton_gpu_release();
            if (cleanup != 0) __android_log_print(ANDROID_LOG_WARN, "Brighton", "gpu cleanup failed: %d", cleanup);
            return result;
        }
        if (!pixels) {
            /* a new android surface needs the last iOS image even when the ios has not drawn again */
            int repeated = brighton_ios_gl_repeat();
            if (repeated != 0 && repeated != BRIGHTON_GL_STALE) return -7;
        }
    } else ANativeWindow_release(window);
    if (ios_lease) return -7;
    /* no pixels means the caller chose the ios GL image, a dark panel passes its black frame */
    if (!pixels) {
        struct brighton_gl_frame frame;
        int acquired = brighton_ios_gl_acquire(ios_texture, &frame);
        if (acquired == BRIGHTON_GL_BUSY || acquired == BRIGHTON_GL_STALE) return 0;
        if (acquired != 0) return -7;
        uint64_t drawing = brighton_stats_on() ? brighton_stats_now() : 0;
        ios_lease = frame.lease;
        glUniform1i(rgba_uniform, 1);
        glViewport(0, 0, turns & 1 ? panel_height : panel_width, turns & 1 ? panel_width : panel_height);
        quad((int)frame.top_origin, turns);
        dump_frame(turns & 1 ? panel_height : panel_width, turns & 1 ? panel_width : panel_height);
        int result = glGetError() == GL_NO_ERROR ? 0 : -7;
        int released = brighton_ios_gl_release(frame.lease);
        if (released != 0) {
            __android_log_print(ANDROID_LOG_ERROR, "Brighton", "ios GPU frame release failed: %d", released);
            result = -7;
        } else ios_lease = 0;
        uint64_t swapping = drawing ? brighton_stats_now() : 0;
        if (!result && !eglSwapBuffers(display, surface)) result = eglGetError() == EGL_CONTEXT_LOST ? -7 : -6;
        if (drawing) {
            uint64_t done = brighton_stats_now();
            if (result) brighton_stats_add(BRIGHTON_STAT_DISPLAY_FAILED, 1);
            else {
                brighton_stats_add(BRIGHTON_STAT_DISPLAY_DRAWS, 1);
                brighton_stats_add(BRIGHTON_STAT_DISPLAY_DRAW_NANOSECONDS, done - drawing);
                brighton_stats_add(BRIGHTON_STAT_DISPLAY_SWAPS, 1);
                brighton_stats_gap(BRIGHTON_GAP_SWAP);
                brighton_stats_add(BRIGHTON_STAT_DISPLAY_SWAP_NANOSECONDS, done - swapping);
                brighton_stats_max(BRIGHTON_STAT_DISPLAY_SWAP_MAX_NANOSECONDS, done - swapping);
            }
        }
        frame_cache.valid = 0;
        return result;
    }
    if (!pixels) return 0;
    int changed = brighton_frame_cache_changed(&frame_cache, pixels, frame_cache.capacity);
    if (changed == 0) brighton_stats_add(BRIGHTON_STAT_DISPLAY_IDENTICAL, 1);
    if (changed <= 0) return changed;
    uint64_t drawing = brighton_stats_on() ? brighton_stats_now() : 0;
    glViewport(0, 0, turns & 1 ? panel_height : panel_width, turns & 1 ? panel_width : panel_height);
    glBindTexture(GL_TEXTURE_2D, texture);
    glUniform1i(rgba_uniform, 0);
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, panel_width, panel_height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    quad(1, turns);
    if (glGetError() != GL_NO_ERROR) return -7;
    uint64_t swapping = drawing ? brighton_stats_now() : 0;
    if (!eglSwapBuffers(display, surface)) return eglGetError() == EGL_CONTEXT_LOST ? -7 : -6;
    if (drawing) {
        uint64_t done = brighton_stats_now();
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_CPU_FRAMES, 1);
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_DRAW_NANOSECONDS, done - drawing);
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_SWAPS, 1);
                brighton_stats_gap(BRIGHTON_GAP_SWAP);
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_SWAP_NANOSECONDS, done - swapping);
        brighton_stats_max(BRIGHTON_STAT_DISPLAY_SWAP_MAX_NANOSECONDS, done - swapping);
    }
    return brighton_frame_cache_commit(&frame_cache, pixels, frame_cache.capacity);
}

/* vendor, renderer, version, shading language and the largest texture of the display context, one per line; only
   on the thread that owns the context, NULL before the first frame */
const char *brighton_gpu_info(void) {
    static char text[1024];
    if (context == EGL_NO_CONTEXT) return NULL;
    GLint texture_size = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &texture_size);
    const GLenum names[4] = {GL_VENDOR, GL_RENDERER, GL_VERSION, GL_SHADING_LANGUAGE_VERSION};
    size_t used = 0;
    for (int index = 0; index < 4; index++) {
        const char *value = (const char *)glGetString(names[index]);
        used += (size_t)snprintf(text + used, sizeof(text) - used, "%s\n", value ? value : "?");
        if (used >= sizeof(text)) return NULL;
    }
    snprintf(text + used, sizeof(text) - used, "%d", (int)texture_size);
    return text;
}

const char *brighton_gpu_renderer(void) {
    return context != EGL_NO_CONTEXT ? (const char *)glGetString(GL_RENDERER) : NULL;
}
