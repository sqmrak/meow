#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include "brighton_egl.h"
#include "brighton_ios_gl_fixed.h"
#include "brighton_ios_gl_log.h"
#include <GLES3/gl31.h>
#include "brighton_ios_gl_transfer.h"
#include <EGL/eglext.h>
#include <GLES2/gl2ext.h>
#include "../../core/host/brighton_host_threads.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CONTEXT_LIMIT 64
#define SURFACE_LIMIT 64
#define BUFFER_COUNT 3
#define IMAGE_LIMIT 192
#define PIXEL_LIMIT (32u * 1024u * 1024u)

enum buffer_state { BUFFER_FREE, BUFFER_WRITING, BUFFER_READY, BUFFER_READING };

struct gl_buffer {
    GLuint texture, framebuffer;
    EGLImageKHR image;
    EGLSyncKHR producer, consumer;
    enum buffer_state state;
    uint64_t lease;
    EGLContext reader;
    brighton_thread_id reader_thread;
};

/* storage keyed by a ios IOSurface id, shared by every context and the display */
struct gl_image {
    uint64_t key;
    uint32_t width, height;
    EGLDisplay display;
    EGLImageKHR image;
    EGLSyncKHR producer, consumer;
    int ready, reading, displayed, retired;
    uint64_t lease, sequence, used;
    EGLContext reader;
    brighton_thread_id reader_thread;
};

struct gl_surface {
    uint32_t id, owner, width, height;
    uint64_t sequence;
    unsigned writing;
    struct gl_buffer buffers[BUFFER_COUNT];
};

struct gl_context {
    uint32_t id;
    brighton_thread_id thread;
    EGLContext egl;
    EGLSurface pbuffer;
    EGLDisplay display;
    struct gl_surface *bound;
    GLenum errors[8];
    unsigned error_count;
    struct brighton_client_arrays arrays;
    /* the program and quad that copy an EAGL frame into its image, made on first use */
    GLuint blit_program, blit_buffer, blit_vao, blit_target, blit_framebuffer;
    GLint blit_sampler;
    /* the last deferred ios glFinish this context's host queue is ordered after, see order_after_finish */
    uint64_t finish_seen;
};

/* EGL images cross sharegroups without merging unrelated ios GL namespaces */
static brighton_mutex lock = BRIGHTON_MUTEX_INITIALIZER;
static struct gl_context *contexts[CONTEXT_LIMIT];
static struct gl_surface *surfaces[SURFACE_LIMIT];
static struct gl_image *images[IMAGE_LIMIT];
static struct gl_surface *latest;
static struct gl_image *latest_image;
static uint8_t *upload_scratch;
static size_t upload_scratch_size;
static uint64_t next_sequence = 1;
/* a wake waits for a new presentation, cached pixels may still belong to the unlocked screen */
static uint64_t visible_sequence;
static int panel_lit = 1;
static uint32_t next_id = 1;
static uint64_t next_lease = 1;
static PFNEGLCREATEIMAGEKHRPROC create_image;
static PFNEGLDESTROYIMAGEKHRPROC destroy_image;
static PFNEGLCREATESYNCKHRPROC create_sync;
static PFNEGLDESTROYSYNCKHRPROC destroy_sync;
static PFNEGLWAITSYNCKHRPROC wait_sync;
static PFNEGLCLIENTWAITSYNCKHRPROC poll_sync;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_texture;
/* looked up once: the loader searches by name on every eglGetProcAddress, and the ios binds a vertex array object per batch */
static PFNGLBINDVERTEXARRAYOESPROC bind_vertex_array;
static PFNGLISVERTEXARRAYOESPROC is_vertex_array;
/* an ios glFinish is a fence: waiting for the host queue there cost 0.5 to 0.9 ms a call on adreno 830, and only fence,
   sync and query results and the other contexts can tell the work is still running. they wait for this fence */
static EGLSyncKHR finish_sync = EGL_NO_SYNC_KHR;
static EGLDisplay finish_display = EGL_NO_DISPLAY;
static uint64_t finish_serial;

static uint64_t committed_pixels(void);

int brighton_gl_has_extension(const char *list, const char *name) {
    if (!list) return 0;
    size_t length = strlen(name);
    const char *at = list;
    while ((at = strstr(at, name))) {
        if ((at == list || at[-1] == ' ') && (at[length] == ' ' || !at[length])) return 1;
        at += length;
    }
    return 0;
}

static struct gl_context *find_context(uint32_t id) {
    for (unsigned i = 0; i < CONTEXT_LIMIT; i++) if (contexts[i] && contexts[i]->id == id) return contexts[i];
    return NULL;
}

static struct gl_surface *find_surface(uint32_t id) {
    for (unsigned i = 0; i < SURFACE_LIMIT; i++) if (surfaces[i] && surfaces[i]->id == id) return surfaces[i];
    return NULL;
}

static int settle_finish(void) {
    if (finish_sync == EGL_NO_SYNC_KHR) return 0;
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    EGLint waited = poll_sync(finish_display, finish_sync, 0, EGL_FOREVER_KHR);
    EGLBoolean destroyed = destroy_sync(finish_display, finish_sync);
    finish_sync = EGL_NO_SYNC_KHR;
    if (started) {
        uint64_t elapsed = brighton_stats_now() - started;
        brighton_stats_add(BRIGHTON_STAT_FINISH_WAIT_NANOSECONDS, elapsed);
        brighton_stats_max(BRIGHTON_STAT_FINISH_WAIT_MAX_NANOSECONDS, elapsed);
    }
    return waited == EGL_CONDITION_SATISFIED_KHR && destroyed ? 0 : BRIGHTON_GL_EGL;
}

/* the previous finish is waited for, so the host queue never holds more than the work between two of them */
static int defer_finish(struct gl_context *context) {
    EGLSyncKHR sync = create_sync(context->display, EGL_SYNC_FENCE_KHR, NULL);
    if (sync == EGL_NO_SYNC_KHR) return BRIGHTON_GL_EGL;
    glFlush();
    int result = settle_finish();
    finish_sync = sync;
    finish_display = context->display;
    context->finish_seen = ++finish_serial;
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_FINISH_DEFERRED, 1);
    return result;
}

/* a texture another context drew before the ios glFinish must be complete when this one samples it */
static int order_after_finish(struct gl_context *context) {
    if (finish_sync == EGL_NO_SYNC_KHR || context->finish_seen == finish_serial) return 0;
    if (!wait_sync(finish_display, finish_sync, 0)) return BRIGHTON_GL_EGL;
    context->finish_seen = finish_serial;
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_FINISH_SERVER_WAITS, 1);
    return 0;
}

/* calls whose answer says whether earlier work completed: they see the deferred finish as done */
static int observes_completion(uint32_t slot) {
    return (slot >= 467 && slot <= 470) || slot == 640 || slot == 641 || slot == 908 || slot == 911;
}

static int make_current(struct gl_context *context) {
    if (!brighton_thread_equal(context->thread, brighton_thread_current())) return BRIGHTON_GL_THREAD;
    /* a context handle belongs to one display, and every egl query is a dispatch through the loader */
    if (eglGetCurrentContext() != context->egl && !eglMakeCurrent(context->display, context->pbuffer, context->pbuffer, context->egl))
        return BRIGHTON_GL_EGL;
    return order_after_finish(context);
}

static int save_ios_errors(struct gl_context *context) {
    int failed = 0;
    /* surface setup must not consume the ios pending glGetError results */
    for (unsigned i = 0; i < 8; i++) {
        GLenum error = glGetError();
        if (error == GL_NO_ERROR) break;
        failed = 1;
        unsigned j = 0;
        while (j < context->error_count && context->errors[j] != error) j++;
        if (j == context->error_count && j < 8) context->errors[context->error_count++] = error;
    }
    return failed;
}

static int shadow_mutation(uint32_t slot) {
    switch (slot) {
    case 5: case 54: case 56: case 59: case 301: case 307: case 342: case 380: case 383: case 912:
        return 1;
    default:
        return 0;
    }
}

static int query_checks_error(uint32_t slot) {
    switch (slot) {
    case 99: case 103: case 104: case 123: case 124: case 125: case 126: case 127: case 237:
    case 515: case 516: case 517: case 626: case 627: case 628: case 629: case 631: case 651:
    case 657: case 658: case 659: case 660: case 670: case 680: case 759: case 818: case 820:
    case 855: case 859: case 899: case 910:
        return 1;
    default:
        return 0;
    }
}

static void observe_call(struct gl_context *context, uint32_t slot, const uint32_t *words, size_t count, brighton_gl_memory memory, void *owner) {
    brighton_fixed_observe(&context->arrays, slot, words, count, memory, owner);
    if (slot == 643) brighton_gl_buffers_deleted(&context->arrays, words, count, memory, owner);
    if (slot == 769) brighton_gl_vaos_deleted(&context->arrays, words, count, memory, owner);
    if ((slot == 380 || slot == 912) && count >= 2) brighton_gl_texture_note(&context->arrays, words[0], slot == 912 ? 0 : (GLint)words[1], 0);
    switch (slot) {
    case 672: case 673: case 677: case 679: case 667: case 669: case 756:
        brighton_fixed_samples_invalidate(&context->arrays);
        break;
    }
}

static int initialize_extensions(EGLDisplay display) {
    static const char *const egl_required[] = {"EGL_KHR_image_base", "EGL_KHR_gl_texture_2D_image", "EGL_KHR_fence_sync", "EGL_KHR_wait_sync"};
    static const char *const gles_required[] = {"GL_OES_EGL_image", "GL_OES_EGL_sync"};
    const char *egl_list = eglQueryString(display, EGL_EXTENSIONS);
    const char *gles_list = (const char *)glGetString(GL_EXTENSIONS);
    int missing = 0;
    for (unsigned i = 0; i < sizeof(egl_required) / sizeof(egl_required[0]); i++) if (!brighton_gl_has_extension(egl_list, egl_required[i])) {
        BRIGHTON_GL_LOG("host egl lacks %s", egl_required[i]);
        missing = 1;
    }
    for (unsigned i = 0; i < sizeof(gles_required) / sizeof(gles_required[0]); i++) if (!brighton_gl_has_extension(gles_list, gles_required[i])) {
        BRIGHTON_GL_LOG("host gles lacks %s", gles_required[i]);
        missing = 1;
    }
    if (missing) {
        const char *renderer = (const char *)glGetString(GL_RENDERER), *version = (const char *)glGetString(GL_VERSION);
        BRIGHTON_GL_LOG("host gpu %s, %s", renderer ? renderer : "unknown", version ? version : "unknown");
        return BRIGHTON_GL_UNSUPPORTED;
    }
    create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    create_sync = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
    destroy_sync = (PFNEGLDESTROYSYNCKHRPROC)eglGetProcAddress("eglDestroySyncKHR");
    wait_sync = (PFNEGLWAITSYNCKHRPROC)eglGetProcAddress("eglWaitSyncKHR");
    poll_sync = (PFNEGLCLIENTWAITSYNCKHRPROC)eglGetProcAddress("eglClientWaitSyncKHR");
    image_texture = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    bind_vertex_array = (PFNGLBINDVERTEXARRAYOESPROC)eglGetProcAddress("glBindVertexArrayOES");
    is_vertex_array = (PFNGLISVERTEXARRAYOESPROC)eglGetProcAddress("glIsVertexArrayOES");
    if (create_image && destroy_image && create_sync && destroy_sync && wait_sync && poll_sync && image_texture) return 0;
    BRIGHTON_GL_LOG("host egl advertises the image and sync extensions but does not export their functions");
    return BRIGHTON_GL_UNSUPPORTED;
}

static GLfloat word_float(uint32_t word) {
    GLfloat result;
    memcpy(&result, &word, sizeof(result));
    return result;
}

static void queue_error(struct gl_context *context, GLenum error) {
    brighton_stats_ios_error(error);
    unsigned i = 0;
    while (i < context->error_count && context->errors[i] != error) i++;
    if (i == context->error_count && i < 8) context->errors[context->error_count++] = error;
}

static int scalar_call(uint32_t slot, const uint32_t *words, size_t count, GLuint default_framebuffer, struct gl_context *context, uint32_t *output) {
    switch (slot) {
#include "brighton_ios_gl_scalar.inc"
    default: return BRIGHTON_GL_UNSUPPORTED;
    }
}

/* argument words plus one, so that zero marks a slot without an ES2 call */
static const uint8_t slot_words[914] = {
#include "brighton_ios_gl_arity.inc"
};

int brighton_ios_gl_arity(uint32_t slot) {
    if (slot >= 914) return BRIGHTON_GL_ARGUMENT;
    return slot_words[slot] ? slot_words[slot] - 1 : BRIGHTON_GL_UNSUPPORTED;
}

int brighton_ios_gl_error(uint32_t id, uint32_t error) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? 0 : BRIGHTON_GL_STALE;
    if (!result) {
        queue_error(context, error);
    }
    brighton_mutex_unlock(&lock);
    return result;
}

/* what the ios sees in GL_EXTENSIONS: each name is a call or a format the driver handles, and one that
   needs the host is listed only when the host has it. A null host name means the driver does the work
   itself (the map calls, fences, pvrtc and palette decoding, bgra and 422 conversion) or the ES 3.1 context
   has the feature in core (texture formats, npot, depth and float textures, texture storage), whatever its
   extension string says */
static const struct { const char *name, *host; } advertised[] = {
    {"GL_OES_texture_npot", NULL},
    {"GL_OES_rgb8_rgba8", NULL},
    {"GL_OES_depth24", NULL},
    {"GL_OES_packed_depth_stencil", NULL},
    {"GL_EXT_texture_format_BGRA8888", NULL},
    {"GL_OES_standard_derivatives", "GL_OES_standard_derivatives"},
    {"GL_OES_depth_texture", NULL},
    {"GL_OES_texture_float", NULL},
    {"GL_EXT_color_buffer_half_float", "GL_EXT_color_buffer_half_float"},
    {"GL_EXT_color_buffer_float", "GL_EXT_color_buffer_float"},
    {"GL_OES_texture_half_float", NULL},
    {"GL_OES_texture_half_float_linear", NULL},
    {"GL_OES_texture_float_linear", "GL_OES_texture_float_linear"},
    {"GL_EXT_texture_rg", NULL},
    {"GL_APPLE_rgb_422", NULL},
    {"GL_APPLE_client_storage", NULL},
    {"GL_EXT_shadow_samplers", "GL_EXT_shadow_samplers"},
    {"GL_OES_element_index_uint", "GL_OES_element_index_uint"},
    {"GL_OES_vertex_array_object", "GL_OES_vertex_array_object"},
    {"GL_EXT_blend_minmax", "GL_EXT_blend_minmax"},
    {"GL_EXT_shader_texture_lod", "GL_EXT_shader_texture_lod"},
    {"GL_EXT_texture_filter_anisotropic", "GL_EXT_texture_filter_anisotropic"},
    {"GL_EXT_separate_shader_objects", "GL_EXT_separate_shader_objects"},
    {"GL_OES_mapbuffer", NULL},
    {"GL_EXT_map_buffer_range", NULL},
    {"GL_EXT_discard_framebuffer", "GL_EXT_discard_framebuffer"},
    {"GL_EXT_debug_label", "GL_EXT_debug_label"},
    {"GL_EXT_debug_marker", "GL_KHR_debug"},
    {"GL_EXT_occlusion_query_boolean", "GL_EXT_occlusion_query_boolean"},
    {"GL_EXT_texture_storage", NULL},
    {"GL_APPLE_copy_texture_levels", "GL_EXT_copy_image"},
    {"GL_OES_draw_texture", NULL},
    {"GL_OES_matrix_palette", NULL},
    {"GL_APPLE_framebuffer_multisample", NULL},
    {"GL_APPLE_sync", NULL},
    {"GL_APPLE_fence", NULL},
    {"GL_APPLE_texture_max_level", "GL_APPLE_texture_max_level"},
    {"GL_IMG_texture_compression_pvrtc", NULL},
    {"GL_OES_compressed_paletted_texture", NULL},
};

int brighton_ios_gl_string(uint32_t id, uint32_t name, char *output, uint32_t capacity, uint32_t *length) {
    if (!output || !capacity || !length) return BRIGHTON_GL_ARGUMENT;
    *length = 0;
    output[0] = 0;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    int written = -1;
    if (!result) switch (name) {
    case GL_VENDOR:
        written = snprintf(output, capacity, "Brighton");
        break;
    case GL_RENDERER: {
        const char *host = (const char *)glGetString(GL_RENDERER);
        written = snprintf(output, capacity, "Brighton ES 2.0 on %s", host ? host : "unknown");
        break;
    }
    case GL_VERSION:
        written = snprintf(output, capacity, "OpenGL ES 2.0 Brighton");
        break;
    case GL_SHADING_LANGUAGE_VERSION:
        written = snprintf(output, capacity, "OpenGL ES GLSL ES 1.00");
        break;
    case GL_EXTENSIONS: {
        const char *host = (const char *)glGetString(GL_EXTENSIONS);
        written = 0;
        for (unsigned i = 0; i < sizeof(advertised) / sizeof(advertised[0]) && written >= 0 && (uint32_t)written < capacity; i++) {
            if (advertised[i].host && !brighton_gl_has_extension(host, advertised[i].host)) continue;
            written += snprintf(output + written, capacity - (uint32_t)written, "%s%s", written ? " " : "", advertised[i].name);
        }
        break;
    }
    default:
        result = BRIGHTON_GL_UNSUPPORTED;
    }
    if (!result && (written < 0 || (uint32_t)written >= capacity)) {
        output[0] = 0;
        result = BRIGHTON_GL_CAPACITY;
    } else if (!result) *length = (uint32_t)written;
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_scalar(uint32_t id, uint32_t slot, const uint32_t *words, size_t count, uint32_t *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    *output = 0;
    if ((count && !words) || count > 8 || slot >= 914) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    if (!result && observes_completion(slot) && finish_sync != EGL_NO_SYNC_KHR) {
        if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_FINISH_OBSERVED, 1);
        result = settle_finish();
    }
    if (!result) {
        if (slot == 102 && count == 0 && context->error_count) {
            *output = context->errors[--context->error_count];
        } else {
            GLuint framebuffer = context->bound ? context->bound->buffers[context->bound->writing].framebuffer : 0;
            if (shadow_mutation(slot)) save_ios_errors(context);
            brighton_gl_vertex_note(&context->arrays, slot, words, count);
            result = scalar_call(slot, words, count, framebuffer, context, output);
            int failed = shadow_mutation(slot) && save_ios_errors(context);
            if (!result && !failed) observe_call(context, slot, words, count, NULL, NULL);
        }
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_has_frame(void) {
    brighton_mutex_lock(&lock);
    int result = latest != NULL || latest_image != NULL;
    brighton_mutex_unlock(&lock);
    return result;
}

struct copied_attributes {
    GLboolean enabled[9], color_mask[4], depth_mask, coverage_invert;
    GLfloat color[4], blend_color[4], depth_range[2], clear_depth, line_width, offset[2], coverage;
    GLfloat current[BRIGHTON_CLIENT_ATTRIBS][4];
    GLint viewport[4], scissor[4], depth_func, cull, winding, clear_stencil, blend[6], stencil[2][7], hint[2];
    GLint active, units;
    GLint *textures, *texture_parameters;
};

static const GLenum copied_caps[] = {GL_BLEND, GL_CULL_FACE, GL_DEPTH_TEST, GL_DITHER,
    GL_POLYGON_OFFSET_FILL, GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE, GL_SCISSOR_TEST, GL_STENCIL_TEST};

static const GLenum copied_texture_parameters[] = {GL_TEXTURE_MIN_FILTER, GL_TEXTURE_MAG_FILTER,
    GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T, GL_TEXTURE_WRAP_R, GL_TEXTURE_BASE_LEVEL, GL_TEXTURE_MAX_LEVEL,
    GL_TEXTURE_COMPARE_MODE, GL_TEXTURE_COMPARE_FUNC, GL_TEXTURE_SWIZZLE_R, GL_TEXTURE_SWIZZLE_G,
    GL_TEXTURE_SWIZZLE_B, GL_TEXTURE_SWIZZLE_A};
#define COPIED_TEXTURE_PARAMETERS (sizeof(copied_texture_parameters) / sizeof(copied_texture_parameters[0]))

static void read_attributes(struct copied_attributes *state) {
    for (unsigned i = 0; i < sizeof(copied_caps) / sizeof(copied_caps[0]); i++) state->enabled[i] = glIsEnabled(copied_caps[i]);
    glGetBooleanv(GL_COLOR_WRITEMASK, state->color_mask);
    glGetBooleanv(GL_DEPTH_WRITEMASK, &state->depth_mask);
    glGetBooleanv(GL_SAMPLE_COVERAGE_INVERT, &state->coverage_invert);
    glGetFloatv(GL_COLOR_CLEAR_VALUE, state->color);
    glGetFloatv(GL_BLEND_COLOR, state->blend_color);
    glGetFloatv(GL_DEPTH_RANGE, state->depth_range);
    glGetFloatv(GL_DEPTH_CLEAR_VALUE, &state->clear_depth);
    glGetFloatv(GL_LINE_WIDTH, &state->line_width);
    glGetFloatv(GL_POLYGON_OFFSET_FACTOR, &state->offset[0]);
    glGetFloatv(GL_POLYGON_OFFSET_UNITS, &state->offset[1]);
    glGetFloatv(GL_SAMPLE_COVERAGE_VALUE, &state->coverage);
    for (GLuint i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) glGetVertexAttribfv(i, GL_CURRENT_VERTEX_ATTRIB, state->current[i]);
    glGetIntegerv(GL_VIEWPORT, state->viewport);
    glGetIntegerv(GL_SCISSOR_BOX, state->scissor);
    glGetIntegerv(GL_DEPTH_FUNC, &state->depth_func);
    glGetIntegerv(GL_CULL_FACE_MODE, &state->cull);
    glGetIntegerv(GL_FRONT_FACE, &state->winding);
    glGetIntegerv(GL_STENCIL_CLEAR_VALUE, &state->clear_stencil);
    static const GLenum blend[] = {GL_BLEND_SRC_RGB, GL_BLEND_DST_RGB, GL_BLEND_SRC_ALPHA,
        GL_BLEND_DST_ALPHA, GL_BLEND_EQUATION_RGB, GL_BLEND_EQUATION_ALPHA};
    static const GLenum stencil[][7] = {
        {GL_STENCIL_FUNC, GL_STENCIL_REF, GL_STENCIL_VALUE_MASK, GL_STENCIL_WRITEMASK,
         GL_STENCIL_FAIL, GL_STENCIL_PASS_DEPTH_FAIL, GL_STENCIL_PASS_DEPTH_PASS},
        {GL_STENCIL_BACK_FUNC, GL_STENCIL_BACK_REF, GL_STENCIL_BACK_VALUE_MASK, GL_STENCIL_BACK_WRITEMASK,
         GL_STENCIL_BACK_FAIL, GL_STENCIL_BACK_PASS_DEPTH_FAIL, GL_STENCIL_BACK_PASS_DEPTH_PASS}
    };
    for (unsigned i = 0; i < 6; i++) glGetIntegerv(blend[i], &state->blend[i]);
    for (unsigned side = 0; side < 2; side++) for (unsigned i = 0; i < 7; i++) glGetIntegerv(stencil[side][i], &state->stencil[side][i]);
    glGetIntegerv(GL_GENERATE_MIPMAP_HINT, &state->hint[0]);
    glGetIntegerv(GL_FRAGMENT_SHADER_DERIVATIVE_HINT, &state->hint[1]);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &state->active);
    for (GLint unit = 0; unit < state->units; unit++) {
        glActiveTexture(GL_TEXTURE0 + (GLuint)unit);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &state->textures[unit * 3]);
        glGetIntegerv(GL_TEXTURE_BINDING_CUBE_MAP, &state->textures[unit * 3 + 1]);
        glGetIntegerv(GL_TEXTURE_BINDING_3D, &state->textures[unit * 3 + 2]);
        static const GLenum targets[] = {GL_TEXTURE_2D, GL_TEXTURE_CUBE_MAP, GL_TEXTURE_3D};
        for (unsigned target = 0; target < 3; target++) for (unsigned parameter = 0; parameter < COPIED_TEXTURE_PARAMETERS; parameter++)
            glGetTexParameteriv(targets[target], copied_texture_parameters[parameter],
                &state->texture_parameters[((size_t)unit * 3 + target) * COPIED_TEXTURE_PARAMETERS + parameter]);
    }
    glActiveTexture((GLenum)state->active);
}

static int write_attributes(const struct copied_attributes *state, struct brighton_client_arrays *arrays, const struct brighton_client_arrays *source) {
    for (unsigned i = 0; i < sizeof(copied_caps) / sizeof(copied_caps[0]); i++) {
        if (state->enabled[i]) glEnable(copied_caps[i]);
        else glDisable(copied_caps[i]);
    }
    glColorMask(state->color_mask[0], state->color_mask[1], state->color_mask[2], state->color_mask[3]);
    glDepthMask(state->depth_mask);
    glClearColor(state->color[0], state->color[1], state->color[2], state->color[3]);
    glBlendColor(state->blend_color[0], state->blend_color[1], state->blend_color[2], state->blend_color[3]);
    glDepthRangef(state->depth_range[0], state->depth_range[1]);
    glClearDepthf(state->clear_depth);
    glLineWidth(state->line_width);
    glPolygonOffset(state->offset[0], state->offset[1]);
    glSampleCoverage(state->coverage, state->coverage_invert);
    for (GLuint i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) glVertexAttrib4fv(i, state->current[i]);
    glViewport(state->viewport[0], state->viewport[1], state->viewport[2], state->viewport[3]);
    glScissor(state->scissor[0], state->scissor[1], state->scissor[2], state->scissor[3]);
    glDepthFunc((GLenum)state->depth_func);
    glCullFace((GLenum)state->cull);
    glFrontFace((GLenum)state->winding);
    glClearStencil(state->clear_stencil);
    glBlendFuncSeparate((GLenum)state->blend[0], (GLenum)state->blend[1], (GLenum)state->blend[2], (GLenum)state->blend[3]);
    glBlendEquationSeparate((GLenum)state->blend[4], (GLenum)state->blend[5]);
    for (unsigned side = 0; side < 2; side++) {
        GLenum face = side ? GL_BACK : GL_FRONT;
        glStencilFuncSeparate(face, (GLenum)state->stencil[side][0], state->stencil[side][1], (GLuint)state->stencil[side][2]);
        glStencilMaskSeparate(face, (GLuint)state->stencil[side][3]);
        glStencilOpSeparate(face, (GLenum)state->stencil[side][4], (GLenum)state->stencil[side][5], (GLenum)state->stencil[side][6]);
    }
    glHint(GL_GENERATE_MIPMAP_HINT, (GLenum)state->hint[0]);
    glHint(GL_FRAGMENT_SHADER_DERIVATIVE_HINT, (GLenum)state->hint[1]);
    for (GLint unit = 0; unit < state->units; unit++) {
        uint32_t active = GL_TEXTURE0 + (GLuint)unit;
        glActiveTexture(active);
        brighton_fixed_observe(arrays, 342, &active, 1, NULL, NULL);
        const uint32_t binding[] = {GL_TEXTURE_2D, (GLuint)state->textures[unit * 3]};
        glBindTexture(GL_TEXTURE_2D, binding[1]);
        brighton_fixed_observe(arrays, 5, binding, 2, NULL, NULL);
        glBindTexture(GL_TEXTURE_CUBE_MAP, (GLuint)state->textures[unit * 3 + 1]);
        glBindTexture(GL_TEXTURE_3D, (GLuint)state->textures[unit * 3 + 2]);
        static const GLenum targets[] = {GL_TEXTURE_2D, GL_TEXTURE_CUBE_MAP, GL_TEXTURE_3D};
        for (unsigned target = 0; target < 3; target++) for (unsigned parameter = 0; parameter < COPIED_TEXTURE_PARAMETERS; parameter++)
            glTexParameteri(targets[target], copied_texture_parameters[parameter],
                state->texture_parameters[((size_t)unit * 3 + target) * COPIED_TEXTURE_PARAMETERS + parameter]);
        int result = brighton_fixed_copy_texture_parameters(arrays, source, (unsigned)unit);
        if (result) return result;
    }
    glActiveTexture((GLenum)state->active);
    uint32_t active = (uint32_t)state->active;
    brighton_fixed_observe(arrays, 342, &active, 1, NULL, NULL);
    return 0;
}

static int copy_attributes_command(uint32_t destination, const uint32_t *words, size_t count, uint32_t *shared) {
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *src = find_context(words[0]), *dst = find_context(destination);
    int result = !src || !dst ? BRIGHTON_GL_STALE : 0;
    if (!result) *shared = src->arrays.extra.sync_group == dst->arrays.extra.sync_group;
    struct copied_attributes attributes = {0};
    if (!result && src != dst) result = make_current(src);
    if (!result && src != dst) {
        save_ios_errors(src);
        result = brighton_fixed_prepare(&src->arrays);
        glGetIntegerv(GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS, &attributes.units);
        if (attributes.units < 1 || attributes.units > 4096) result = BRIGHTON_GL_CAPACITY;
        if (!result) {
            attributes.textures = calloc((size_t)attributes.units * 3, sizeof(*attributes.textures));
            attributes.texture_parameters = calloc((size_t)attributes.units * 3 * COPIED_TEXTURE_PARAMETERS, sizeof(*attributes.texture_parameters));
            if (!attributes.textures || !attributes.texture_parameters) result = BRIGHTON_GL_CAPACITY;
        }
        if (!result) {
            read_attributes(&attributes);
            if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
        }
    }
    if (!result && src != dst) result = make_current(dst);
    if (!result && src != dst) {
        save_ios_errors(dst);
        result = brighton_fixed_copy_attributes(&dst->arrays, &src->arrays);
        if (!result) result = write_attributes(&attributes, &dst->arrays, &src->arrays);
        if (glGetError() != GL_NO_ERROR && !result) result = BRIGHTON_GL_GPU;
    }
    free(attributes.textures);
    free(attributes.texture_parameters);
    brighton_mutex_unlock(&lock);
    return result;
}

static int plane_command(uint32_t id, uint32_t command, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, uint32_t *output);

int32_t brighton_ios_gl_execute(uint32_t id, uint32_t slot, const uint32_t *words,
    size_t count, brighton_gl_memory memory, void *owner, uint32_t *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    *output = 0;
    if ((count && !words) || count > 16 || !memory) return BRIGHTON_GL_ARGUMENT;
    if (slot == BRIGHTON_GL_COPY_ATTRIBUTES) return copy_attributes_command(id, words, count, output);
    if (slot >= BRIGHTON_GL_PLANE_BIND && slot <= BRIGHTON_GL_PLANE_READ)
        return plane_command(id, slot, words, count, memory, owner, output);
    if (slot >= 914) return BRIGHTON_GL_ARGUMENT;
    uint64_t requested = brighton_stats_on() ? brighton_stats_now() : 0;
    brighton_mutex_lock(&lock);
    uint64_t locked = requested ? brighton_stats_now() : 0;
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    if (!result && observes_completion(slot) && finish_sync != EGL_NO_SYNC_KHR) {
        if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_FINISH_OBSERVED, 1);
        result = settle_finish();
    }
    if (!result) {
        if (slot == 102 && count == 0 && context->error_count) *output = context->errors[--context->error_count];
        else {
            GLuint framebuffer = context->bound ? context->bound->buffers[context->bound->writing].framebuffer : 0;
            if (shadow_mutation(slot) || query_checks_error(slot)) save_ios_errors(context);
            brighton_gl_vertex_note(&context->arrays, slot, words, count);
            /* the es1 pipeline answers its own calls and the es1 names of the shared ones */
            result = brighton_fixed_call(&context->arrays, slot, words, count, memory, owner, output);
            if (result == BRIGHTON_GL_UNSUPPORTED) {
                /* these two read the drawable table before the plain call would see them */
                result = slot == 65 || slot == 679 ? brighton_ios_gl_pointer(slot, words, count, memory, owner, framebuffer, &context->arrays, output) :
                    scalar_call(slot, words, count, framebuffer, context, output);
                if (result == BRIGHTON_GL_UNSUPPORTED && slot == 679) result = scalar_call(slot, words, count, framebuffer, context, output);
                else if (result == BRIGHTON_GL_UNSUPPORTED) result = brighton_ios_gl_pointer(slot, words, count, memory, owner, framebuffer, &context->arrays, output);
            }
            int failed = shadow_mutation(slot) && save_ios_errors(context);
            if (!result && !failed && !context->arrays.extra.error) observe_call(context, slot, words, count, memory, owner);
            if (context->arrays.extra.error) {
                queue_error(context, context->arrays.extra.error);
                context->arrays.extra.error = GL_NO_ERROR;
            }
        }
    }
    if (requested) {
        brighton_stats_add(BRIGHTON_STAT_GL_LOCK_WAIT_NANOSECONDS, locked - requested);
        brighton_stats_call(slot, brighton_stats_now() - locked, result);
        if (result < 0) brighton_stats_failure(slot, result, words, count);
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_create(uint32_t share, uint32_t *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    *output = 0;
    brighton_mutex_lock(&lock);
    int any_context = 0;
    for (unsigned i = 0; i < CONTEXT_LIMIT; i++) if (contexts[i]) any_context = 1;
    if (!any_context) { panel_lit = 1; visible_sequence = 0; }
    EGLDisplay previous_display = eglGetCurrentDisplay();
    EGLContext previous_context = eglGetCurrentContext();
    EGLSurface previous_draw = eglGetCurrentSurface(EGL_DRAW);
    EGLSurface previous_read = eglGetCurrentSurface(EGL_READ);
    struct gl_context *parent = share ? find_context(share) : NULL;
    int result = 0;
    unsigned slot = 0;
    while (slot < CONTEXT_LIMIT && contexts[slot]) slot++;
    if (share && !parent) result = BRIGHTON_GL_STALE;
    else if (parent && !brighton_thread_equal(parent->thread, brighton_thread_current())) result = BRIGHTON_GL_THREAD;
    else if (slot == CONTEXT_LIMIT || !next_id) result = BRIGHTON_GL_CAPACITY;
    struct gl_context *context = NULL;
    if (!result) {
        context = calloc(1, sizeof(*context));
        if (!context) result = BRIGHTON_GL_CAPACITY;
    }
    if (!result) {
        context->display = brighton_egl_acquire();
        context->egl = EGL_NO_CONTEXT;
        context->pbuffer = EGL_NO_SURFACE;
        if (context->display == EGL_NO_DISPLAY) result = BRIGHTON_GL_EGL;
    }
    if (!result) {
        EGLConfig config;
        EGLint count = 0;
        const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
        const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_CONTEXT_MINOR_VERSION_KHR, 1, EGL_NONE};
        const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
        if (!eglBindAPI(EGL_OPENGL_ES_API) || !eglChooseConfig(context->display, attributes, &config, 1, &count) || count != 1) {
            BRIGHTON_GL_LOG("host egl has no OpenGL ES 3 pbuffer config, egl 0x%x", eglGetError());
            result = BRIGHTON_GL_EGL;
        } else {
            context->egl = eglCreateContext(context->display, config, parent ? parent->egl : EGL_NO_CONTEXT, client);
            if (context->egl == EGL_NO_CONTEXT) {
                BRIGHTON_GL_LOG("host refused an OpenGL ES 3.1 context, egl 0x%x", eglGetError());
                result = BRIGHTON_GL_EGL;
            } else {
                context->pbuffer = eglCreatePbufferSurface(context->display, config, size);
                if (context->pbuffer == EGL_NO_SURFACE) {
                    BRIGHTON_GL_LOG("host egl refused a pbuffer surface, egl 0x%x", eglGetError());
                    result = BRIGHTON_GL_EGL;
                }
            }
        }
    }
    if (!result) {
        context->thread = brighton_thread_current();
        result = make_current(context);
        if (!result) result = initialize_extensions(context->display);
        if (!result) result = brighton_ios_gl_extra_initialize(&context->arrays.extra, context->display,
            parent ? &parent->arrays.extra : NULL,
            (const char *)glGetString(GL_EXTENSIONS));
    }
    if (!result) {
        context->id = next_id++;
        contexts[slot] = context;
        brighton_stats_context(1);
        *output = context->id;
    } else if (context) {
        if (context->display != EGL_NO_DISPLAY) {
            if (eglGetCurrentContext() == context->egl && !eglMakeCurrent(context->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) result = BRIGHTON_GL_EGL;
            if (context->pbuffer != EGL_NO_SURFACE && !eglDestroySurface(context->display, context->pbuffer)) result = BRIGHTON_GL_EGL;
            if (context->egl != EGL_NO_CONTEXT && !eglDestroyContext(context->display, context->egl)) result = BRIGHTON_GL_EGL;
            if (brighton_egl_release(context->display)) result = BRIGHTON_GL_EGL;
        }
        free(context);
        if (previous_context != EGL_NO_CONTEXT && !eglMakeCurrent(previous_display, previous_draw, previous_read, previous_context)) result = BRIGHTON_GL_EGL;
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_current(uint32_t id) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    brighton_mutex_unlock(&lock);
    return result;
}

static int delete_buffers(struct gl_context *context, struct gl_surface *surface) {
    int result = 0;
    for (unsigned i = 0; i < BUFFER_COUNT; i++) {
        struct gl_buffer *buffer = &surface->buffers[i];
        if (buffer->consumer != EGL_NO_SYNC_KHR) {
            if (!wait_sync(context->display, buffer->consumer, 0)) result = BRIGHTON_GL_EGL;
            if (!destroy_sync(context->display, buffer->consumer)) result = BRIGHTON_GL_EGL;
        }
        if (buffer->producer != EGL_NO_SYNC_KHR && !destroy_sync(context->display, buffer->producer)) result = BRIGHTON_GL_EGL;
        if (buffer->image != EGL_NO_IMAGE_KHR && !destroy_image(context->display, buffer->image)) result = BRIGHTON_GL_EGL;
        if (buffer->framebuffer) glDeleteFramebuffers(1, &buffer->framebuffer);
        if (buffer->texture) glDeleteTextures(1, &buffer->texture);
    }
    if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    return result;
}

int brighton_ios_gl_surface_create(uint32_t id, uint32_t width, uint32_t height, uint32_t *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    *output = 0;
    if (!width || !height || width > 4096 || height > 4096 || (uint64_t)width * height > PIXEL_LIMIT) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    unsigned slot = 0;
    while (slot < SURFACE_LIMIT && surfaces[slot]) slot++;
    if (!result && (slot == SURFACE_LIMIT || !next_id)) result = BRIGHTON_GL_CAPACITY;
    uint64_t pixels = (uint64_t)width * height * BUFFER_COUNT;
    pixels += committed_pixels();
    if (!result && pixels > PIXEL_LIMIT) result = BRIGHTON_GL_CAPACITY;
    struct gl_surface *surface = NULL;
    if (!result) {
        surface = calloc(1, sizeof(*surface));
        if (!surface) result = BRIGHTON_GL_CAPACITY;
    }
    GLint texture = 0, framebuffer = 0, read_framebuffer = 0;
    if (!result) {
        save_ios_errors(context);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &framebuffer);
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read_framebuffer);
        surface->width = width;
        surface->height = height;
        surface->owner = id;
        const EGLint attributes[] = {EGL_GL_TEXTURE_LEVEL_KHR, 0, EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
        for (unsigned i = 0; i < BUFFER_COUNT && !result; i++) {
            struct gl_buffer *buffer = &surface->buffers[i];
            glGenTextures(1, &buffer->texture);
            glBindTexture(GL_TEXTURE_2D, buffer->texture);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, (GLsizei)width, (GLsizei)height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
            glGenFramebuffers(1, &buffer->framebuffer);
            glBindFramebuffer(GL_FRAMEBUFFER, buffer->framebuffer);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, buffer->texture, 0);
            if (!buffer->texture || !buffer->framebuffer || glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE || glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
            else {
                buffer->image = create_image(context->display, context->egl, EGL_GL_TEXTURE_2D_KHR, (EGLClientBuffer)(uintptr_t)buffer->texture, attributes);
                if (buffer->image == EGL_NO_IMAGE_KHR) result = BRIGHTON_GL_EGL;
            }
        }
        glBindTexture(GL_TEXTURE_2D, (GLuint)texture);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)framebuffer);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)read_framebuffer);
        if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    }
    if (!result) {
        surface->id = next_id++;
        surface->buffers[0].state = BUFFER_WRITING;
        surfaces[slot] = surface;
        *output = surface->id;
    } else if (surface) {
        int cleaned = delete_buffers(context, surface);
        if (cleaned) result = cleaned;
        free(surface);
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_surface_bind(uint32_t id, uint32_t surface_id) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_surface *surface = find_surface(surface_id);
    int result = !context || !surface ? BRIGHTON_GL_STALE : surface->owner != id ? BRIGHTON_GL_ARGUMENT : make_current(context);
    if (!result) {
        save_ios_errors(context);
        glBindFramebuffer(GL_FRAMEBUFFER, surface->buffers[surface->writing].framebuffer);
        brighton_fixed_samples_invalidate(&context->arrays);
        if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
        else context->bound = surface;
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_framebuffer(uint32_t id, GLuint *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    *output = 0;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = !context ? BRIGHTON_GL_STALE : !brighton_thread_equal(context->thread, brighton_thread_current()) ? BRIGHTON_GL_THREAD : 0;
    if (!result && context->bound) *output = context->bound->buffers[context->bound->writing].framebuffer;
    brighton_mutex_unlock(&lock);
    return result;
}

static int present_measured(uint32_t id, uint32_t surface_id);
int brighton_ios_gl_present(uint32_t id, uint32_t surface_id) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = present_measured(id, surface_id);
    if (started && result == 0) {
        brighton_stats_add(BRIGHTON_STAT_SURFACE_PRESENTS, 1);
        brighton_stats_add(BRIGHTON_STAT_SURFACE_PRESENT_NANOSECONDS, brighton_stats_now() - started);
    }
    return result;
}
static int present_measured(uint32_t id, uint32_t surface_id) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_surface *surface = find_surface(surface_id);
    int result = !context || !surface ? BRIGHTON_GL_STALE : surface->owner != id || context->bound != surface ? BRIGHTON_GL_ARGUMENT : make_current(context);
    unsigned next = BUFFER_COUNT;
    if (!result) {
        save_ios_errors(context);
        for (unsigned i = 0; i < BUFFER_COUNT; i++) {
            struct gl_buffer *buffer = &surface->buffers[i];
            if (buffer->state != BUFFER_FREE && buffer->state != BUFFER_READY) continue;
            if (buffer->consumer != EGL_NO_SYNC_KHR) {
                EGLint ready = poll_sync(context->display, buffer->consumer, 0, 0);
                if (ready == EGL_TIMEOUT_EXPIRED_KHR) continue;
                if (ready != EGL_CONDITION_SATISFIED_KHR) { result = BRIGHTON_GL_EGL; break; }
            }
            next = i;
            break;
        }
        if (!result && next == BUFFER_COUNT) result = BRIGHTON_GL_BUSY;
    }
    EGLSyncKHR completed = EGL_NO_SYNC_KHR;
    GLint previous_framebuffer = 0, previous_read = 0;
    if (!result) {
        struct gl_buffer *back = &surface->buffers[next];
        if (back->consumer != EGL_NO_SYNC_KHR) {
            if (!wait_sync(context->display, back->consumer, 0)) result = BRIGHTON_GL_EGL;
            else if (!destroy_sync(context->display, back->consumer)) result = BRIGHTON_GL_EGL;
            else back->consumer = EGL_NO_SYNC_KHR;
        }
        if (!result && back->producer != EGL_NO_SYNC_KHR) {
            if (!destroy_sync(context->display, back->producer)) result = BRIGHTON_GL_EGL;
            else back->producer = EGL_NO_SYNC_KHR;
        }
        if (!result) {
            glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &previous_framebuffer);
            glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &previous_read);
            if ((GLuint)previous_framebuffer == surface->buffers[surface->writing].framebuffer) glBindFramebuffer(GL_DRAW_FRAMEBUFFER, back->framebuffer);
            if ((GLuint)previous_read == surface->buffers[surface->writing].framebuffer) glBindFramebuffer(GL_READ_FRAMEBUFFER, back->framebuffer);
            if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
        }
    }
    if (!result) {
        completed = create_sync(context->display, EGL_SYNC_FENCE_KHR, NULL);
        if (completed == EGL_NO_SYNC_KHR) {
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)previous_framebuffer);
            glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)previous_read);
            result = glGetError() == GL_NO_ERROR ? BRIGHTON_GL_EGL : BRIGHTON_GL_GPU;
        } else glFlush();
    }
    if (!result) {
        if (latest) for (unsigned i = 0; i < BUFFER_COUNT; i++) {
            if (latest->buffers[i].state == BUFFER_READY) latest->buffers[i].state = BUFFER_FREE;
        }
        struct gl_buffer *front = &surface->buffers[surface->writing];
        front->producer = completed;
        front->state = BUFFER_READY;
        surface->buffers[next].state = BUFFER_WRITING;
        surface->writing = next;
        surface->sequence = next_sequence++;
        latest = surface;
    } else if (completed != EGL_NO_SYNC_KHR && !destroy_sync(context->display, completed)) result = BRIGHTON_GL_EGL;
    brighton_mutex_unlock(&lock);
    return result;
}

static struct gl_image *find_image(uint64_t key) {
    for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i] && !images[i]->retired && images[i]->key == key) return images[i];
    return NULL;
}

static int image_free(struct gl_image *image) {
    int result = 0;
    if (image->consumer != EGL_NO_SYNC_KHR && !destroy_sync(image->display, image->consumer)) result = BRIGHTON_GL_EGL;
    if (image->producer != EGL_NO_SYNC_KHR && !destroy_sync(image->display, image->producer)) result = BRIGHTON_GL_EGL;
    if (image->image != EGL_NO_IMAGE_KHR && !destroy_image(image->display, image->image)) result = BRIGHTON_GL_EGL;
    if (brighton_egl_release(image->display)) result = BRIGHTON_GL_EGL;
    for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i] == image) images[i] = NULL;
    if (latest_image == image) latest_image = NULL;
    free(image);
    return result;
}

static uint64_t committed_pixels(void) {
    uint64_t pixels = 0;
    for (unsigned i = 0; i < SURFACE_LIMIT; i++) if (surfaces[i]) pixels += (uint64_t)surfaces[i]->width * surfaces[i]->height * BUFFER_COUNT;
    for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i]) pixels += (uint64_t)images[i]->width * images[i]->height;
    return pixels;
}

/* the ios never reports an IOSurface release, so the least recently bound image is dropped
   when the table or the pixel budget is full; a live image that returns is created again */
static int image_evict(uint64_t needed) {
    for (;;) {
        unsigned count = 0;
        struct gl_image *oldest = NULL;
        for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i]) {
            count++;
            /* iOS reuses its display surfaces after they leave the current frame */
            if (!images[i]->reading && !images[i]->displayed && (!oldest || images[i]->used < oldest->used)) oldest = images[i];
        }
        if (count < IMAGE_LIMIT && committed_pixels() + needed <= PIXEL_LIMIT) return 0;
        if (!oldest) return BRIGHTON_GL_CAPACITY;
        int result = image_free(oldest);
        if (result) return result;
    }
}

static int image_create(struct gl_context *context, uint64_t key, uint32_t width, uint32_t height, struct gl_image **output) {
    int result = image_evict((uint64_t)width * height);
    if (result) return result;
    unsigned slot = 0;
    while (slot < IMAGE_LIMIT && images[slot]) slot++;
    struct gl_image *image = calloc(1, sizeof(*image));
    if (!image) return BRIGHTON_GL_CAPACITY;
    image->display = brighton_egl_acquire();
    if (image->display == EGL_NO_DISPLAY) {
        free(image);
        return BRIGHTON_GL_EGL;
    }
    image->key = key;
    image->width = width;
    image->height = height;
    image->image = EGL_NO_IMAGE_KHR;
    image->producer = EGL_NO_SYNC_KHR;
    image->consumer = EGL_NO_SYNC_KHR;
    GLint previous = 0;
    GLuint source = 0;
    save_ios_errors(context);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &previous);
    glGenTextures(1, &source);
    glBindTexture(GL_TEXTURE_2D, source);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    GLenum channels = key >> 32 == 1 ? GL_RED : key >> 32 == 2 ? GL_RG : GL_RGBA;
    GLint storage = channels == GL_RED ? GL_R8 : channels == GL_RG ? GL_RG8 : GL_RGBA;
    glTexImage2D(GL_TEXTURE_2D, 0, storage, (GLsizei)width, (GLsizei)height, 0, channels, GL_UNSIGNED_BYTE, NULL);
    if (!source || glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    else {
        /* the image owns the storage once created, so the source texture can go */
        const EGLint attributes[] = {EGL_GL_TEXTURE_LEVEL_KHR, 0, EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
        image->image = create_image(context->display, context->egl, EGL_GL_TEXTURE_2D_KHR, (EGLClientBuffer)(uintptr_t)source, attributes);
        if (image->image == EGL_NO_IMAGE_KHR) result = BRIGHTON_GL_EGL;
    }
    glBindTexture(GL_TEXTURE_2D, (GLuint)previous);
    if (source) glDeleteTextures(1, &source);
    if (glGetError() != GL_NO_ERROR && !result) result = BRIGHTON_GL_GPU;
    if (result) {
        if (image->image != EGL_NO_IMAGE_KHR) destroy_image(image->display, image->image);
        brighton_egl_release(image->display);
        free(image);
        return result;
    }
    images[slot] = image;
    *output = image;
    return 0;
}

static int image_bind_measured(uint32_t id, uint64_t key, uint32_t width, uint32_t height, int format, uint32_t *created);
int brighton_ios_gl_image_bind(uint32_t id, uint32_t key, uint32_t width, uint32_t height, uint32_t *created) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = image_bind_measured(id, key, width, height, BRIGHTON_GL_IMAGE_RGBA, created);
    if (started && result == 0) {
        brighton_stats_add(BRIGHTON_STAT_IMAGE_BINDS, 1);
        if (created && *created) brighton_stats_add(BRIGHTON_STAT_IMAGES_CREATED, 1);
    }
    return result;
}
static int image_bind_measured(uint32_t id, uint64_t key, uint32_t width, uint32_t height, int format, uint32_t *created) {
    if (!created) return BRIGHTON_GL_ARGUMENT;
    *created = 0;
    if (!key || !width || !height || width > 4096 || height > 4096 || (uint64_t)width * height > PIXEL_LIMIT) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    GLint texture = 0;
    if (!result) {
        save_ios_errors(context);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        if (!texture) result = BRIGHTON_GL_ARGUMENT;
    }
    struct gl_image *image = result ? NULL : find_image(key);
    if (image && (image->width != width || image->height != height)) {
        /* the kernel reused the id for a surface of another size */
        result = image->reading ? BRIGHTON_GL_BUSY : image_free(image);
        image = NULL;
    }
    if (!result && !image) {
        result = image_create(context, key, width, height, &image);
        if (!result) *created = 1;
    }
    if (!result) {
        if (image->consumer != EGL_NO_SYNC_KHR) {
            if (!wait_sync(context->display, image->consumer, 0)) result = BRIGHTON_GL_EGL;
            else if (!destroy_sync(context->display, image->consumer)) result = BRIGHTON_GL_EGL;
            else image->consumer = EGL_NO_SYNC_KHR;
        }
        /* another context may still be drawing into the image */
        if (!result && image->producer != EGL_NO_SYNC_KHR && !wait_sync(context->display, image->producer, 0)) result = BRIGHTON_GL_EGL;
        if (!result) {
            image_texture(GL_TEXTURE_2D, image->image);
            /* plane views keep one R8/RG8 store while each texture selects its ES2 channel mapping */
            unsigned swizzle = key >> 32 ? (format == BRIGHTON_GL_IMAGE_L8 ? BRIGHTON_SWIZZLE_LUMINANCE :
                format == BRIGHTON_GL_IMAGE_LA8 ? BRIGHTON_SWIZZLE_LUMINANCE_ALPHA : BRIGHTON_SWIZZLE_NONE) : BRIGHTON_SWIZZLE_NONE;
            brighton_gl_texture_swizzle(GL_TEXTURE_2D, swizzle);
            if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
            else {
                brighton_gl_texture_note(&context->arrays, GL_TEXTURE_2D, 0, format == BRIGHTON_GL_IMAGE_L8 ? GL_LUMINANCE : format == BRIGHTON_GL_IMAGE_LA8 ? GL_LUMINANCE_ALPHA : GL_RGBA);
                image->used = next_sequence++;
            }
        }
    }
    brighton_mutex_unlock(&lock);
    return result;
}

static int image_upload_measured(uint32_t id, uint64_t key, const uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format);
int brighton_ios_gl_image_upload(uint32_t id, uint32_t key, const uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = image_upload_measured(id, key, pixels, stride, width, height, format);
    if (started && result == 0) {
        brighton_stats_add(BRIGHTON_STAT_IMAGE_UPLOADS, 1);
        brighton_stats_add(BRIGHTON_STAT_IMAGE_UPLOAD_BYTES, (uint64_t)stride * height);
        brighton_stats_add(BRIGHTON_STAT_IMAGE_UPLOAD_NANOSECONDS, brighton_stats_now() - started);
    }
    return result;
}
static int image_upload_measured(uint32_t id, uint64_t key, const uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format) {
    const size_t unit = brighton_image_unit(format);
    if (!unit) return BRIGHTON_GL_ARGUMENT;
    if (!pixels || !width || !height || width > 4096 || height > 4096 || stride < width * unit) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_image *image = find_image(key);
    int result = !context || !image ? BRIGHTON_GL_STALE : image->width != width || image->height != height ? BRIGHTON_GL_ARGUMENT : 0;
    if (!result) result = make_current(context);
    const size_t needed = (size_t)width * height * 4;
    if (!result && upload_scratch_size < needed) {
        uint8_t *grown = realloc(upload_scratch, needed);
        if (!grown) result = BRIGHTON_GL_CAPACITY;
        else {
            upload_scratch = grown;
            upload_scratch_size = needed;
        }
    }
    if (!result) {
        const size_t row = (size_t)width * (key >> 32 ? unit : 4);
        for (uint32_t y = 0; y < height; y++) {
            if (key >> 32) memcpy(upload_scratch + (size_t)y * row, pixels + (size_t)y * stride, row);
            else brighton_image_row(upload_scratch + (size_t)y * row, pixels + (size_t)y * stride, width, format);
        }
        /* the image's texture is the one bound by image_bind */
        struct brighton_pixel_store saved;
        save_ios_errors(context);
        brighton_gl_pixel_store_begin(0, 1, 0, &saved);
        GLenum channels = key >> 32 == 1 ? GL_RED : key >> 32 == 2 ? GL_RG : GL_RGBA;
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, (GLsizei)width, (GLsizei)height, channels, GL_UNSIGNED_BYTE, upload_scratch);
        brighton_gl_pixel_store_end(0, &saved);
        if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    }
    if (!result) {
        /* another ios context can import the upload before this context draws again */
        EGLSyncKHR completed = create_sync(context->display, EGL_SYNC_FENCE_KHR, NULL);
        if (completed == EGL_NO_SYNC_KHR) result = BRIGHTON_GL_EGL;
        else {
            /* the consumer waits on the fence with eglWaitSync, the flush only has to submit it. glFinish here cost 0.6 ms a frame on adreno 830 */
            glFlush();
            if (image->producer != EGL_NO_SYNC_KHR && !destroy_sync(context->display, image->producer)) result = BRIGHTON_GL_EGL;
            image->producer = completed;
        }
    }
    /* a large frame must not keep its conversion buffer for the life of the process */
    if (upload_scratch_size > (16u << 20)) {
        free(upload_scratch);
        upload_scratch = NULL;
        upload_scratch_size = 0;
    }
    brighton_mutex_unlock(&lock);
    return result;
}

static int image_read_measured(uint32_t id, uint64_t key, uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format);
int brighton_ios_gl_image_read(uint32_t id, uint32_t key, uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format) {
    return image_read_measured(id, key, pixels, stride, width, height, format);
}

static int image_read_measured(uint32_t id, uint64_t key, uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format) {
    if (format != BRIGHTON_GL_IMAGE_BGRA) return BRIGHTON_GL_UNSUPPORTED;
    if (!pixels || !width || !height || width > 4096 || height > 4096 || stride < width * 4 || stride % 4) return BRIGHTON_GL_ARGUMENT;
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_image *image = find_image(key);
    int result = !context || !image ? BRIGHTON_GL_STALE : image->width != width || image->height != height ? BRIGHTON_GL_ARGUMENT : 0;
    if (!result) result = make_current(context);
    /* an upload by another context may still be on its way */
    if (!result && image->producer != EGL_NO_SYNC_KHR && !wait_sync(context->display, image->producer, 0)) result = BRIGHTON_GL_EGL;
    if (!result) {
        save_ios_errors(context);
        GLint framebuffer = 0, texture = 0;
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &framebuffer);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        GLuint source = 0, reader = 0;
        glGenTextures(1, &source);
        glBindTexture(GL_TEXTURE_2D, source);
        image_texture(GL_TEXTURE_2D, image->image);
        glGenFramebuffers(1, &reader);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, reader);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, source, 0);
        if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) result = BRIGHTON_GL_GPU;
        else {
            struct brighton_pixel_store saved;
            brighton_gl_pixel_store_begin(1, 4, (GLint)(stride / 4), &saved);
            glReadPixels(0, 0, (GLsizei)width, (GLsizei)height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
            brighton_gl_pixel_store_end(1, &saved);
        }
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)framebuffer);
        glBindTexture(GL_TEXTURE_2D, (GLuint)texture);
        glDeleteFramebuffers(1, &reader);
        glDeleteTextures(1, &source);
        if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    }
    brighton_mutex_unlock(&lock);
    if (!result) {
        for (uint32_t y = 0; y < height; y++) {
            uint8_t *row = pixels + (size_t)y * stride;
            for (uint32_t x = 0; x < width; x++) {
                uint8_t red = row[x * 4];
                row[x * 4] = row[x * 4 + 2];
                row[x * 4 + 2] = red;
            }
        }
    }
    if (started && !result) {
        brighton_stats_add(BRIGHTON_STAT_IMAGE_READS, 1);
        brighton_stats_add(BRIGHTON_STAT_IMAGE_READ_NANOSECONDS, brighton_stats_now() - started);
    }
    return result;
}

static int plane_command(uint32_t id, uint32_t command, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, uint32_t *output) {
    if (count != (command == BRIGHTON_GL_PLANE_BIND ? 5u : 7u) || !words[0] || words[1] > 1) return BRIGHTON_GL_ARGUMENT;
    uint32_t view = words[command == BRIGHTON_GL_PLANE_BIND ? 4 : 6];
    if (words[1] == 0 ? (view != BRIGHTON_GL_IMAGE_L8 && view != BRIGHTON_GL_IMAGE_R8) :
        (view != BRIGHTON_GL_IMAGE_LA8 && view != BRIGHTON_GL_IMAGE_RG8)) return BRIGHTON_GL_ARGUMENT;
    uint64_t key = (uint64_t)(words[1] + 1) << 32 | words[0];
    if (command == BRIGHTON_GL_PLANE_BIND) return image_bind_measured(id, key, words[2], words[3], (int)view, output);
    uint32_t address = words[2], stride = words[3], width = words[4], height = words[5], format = words[6];
    size_t bytes = brighton_image_unit((int)format);
    if ((format != BRIGHTON_GL_IMAGE_L8 && format != BRIGHTON_GL_IMAGE_R8 &&
        format != BRIGHTON_GL_IMAGE_LA8 && format != BRIGHTON_GL_IMAGE_RG8) ||
        !width || !height || width > 4096 || height > 4096 || bytes < 1 || stride < width * (unsigned)bytes) return BRIGHTON_GL_ARGUMENT;
    uint32_t row = width * (uint32_t)bytes;
    uint64_t span = (uint64_t)(height - 1) * stride + row;
    if (!address || span > (8u << 20) || (uint64_t)address + span > UINT64_C(0x100000000)) return BRIGHTON_GL_MEMORY;
    uint8_t *pixels = malloc(command == BRIGHTON_GL_PLANE_READ ? (size_t)width * height * 4 : (size_t)span);
    if (!pixels) return BRIGHTON_GL_CAPACITY;
    int result = 0;
    if (command == BRIGHTON_GL_PLANE_UPLOAD) {
        result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, address, pixels, (uint32_t)span);
        if (!result) result = image_upload_measured(id, key, pixels, stride, width, height, (int)format);
    } else {
        for (uint32_t y = 0; y < height && !result; y++)
            result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, address + y * stride, NULL, row);
        if (!result) result = image_read_measured(id, key, pixels, width * 4, width, height, BRIGHTON_GL_IMAGE_BGRA);
        uint8_t *converted = !result ? malloc(row) : NULL;
        if (!result && !converted) result = BRIGHTON_GL_CAPACITY;
        for (uint32_t y = 0; y < height && !result; y++) {
            for (uint32_t x = 0; x < width; x++) {
                const uint8_t *pixel = pixels + ((size_t)y * width + x) * 4;
                converted[x * (unsigned)bytes] = pixel[2];
                if (bytes == 2) converted[x * 2 + 1] = pixel[1];
            }
            result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address + y * stride, converted, row);
        }
        free(converted);
    }
    free(pixels);
    return result;
}

static int image_present_measured(uint32_t id, uint32_t key);
int brighton_ios_gl_image_present(uint32_t id, uint32_t key) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = image_present_measured(id, key);
    if (started && result == 0) {
        brighton_stats_add(BRIGHTON_STAT_IMAGE_PRESENTS, 1);
        brighton_stats_gap(BRIGHTON_GAP_COMPOSITOR);
        brighton_stats_add(BRIGHTON_STAT_IMAGE_PRESENT_NANOSECONDS, brighton_stats_now() - started);
    }
    return result;
}
static int image_present_measured(uint32_t id, uint32_t key) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_image *image = find_image(key);
    int result = !context || !image ? BRIGHTON_GL_STALE : make_current(context);
    if (!result) {
        save_ios_errors(context);
        EGLSyncKHR completed = create_sync(context->display, EGL_SYNC_FENCE_KHR, NULL);
        if (completed == EGL_NO_SYNC_KHR) result = BRIGHTON_GL_EGL;
        else {
            glFlush();
            if (image->producer != EGL_NO_SYNC_KHR && !destroy_sync(context->display, image->producer)) result = BRIGHTON_GL_EGL;
            image->producer = completed;
            image->ready = 1;
            image->displayed = 1;
            image->sequence = next_sequence++;
            latest_image = image;
        }
    }
    brighton_mutex_unlock(&lock);
    return result;
}

/* the image of a surface key, made or resized to fit and idle for this context to write */
static int image_ready(struct gl_context *context, uint64_t key, uint32_t width, uint32_t height, struct gl_image **output) {
    struct gl_image *image = find_image(key);
    int result = 0;
    if (image && (image->width != width || image->height != height)) {
        result = image->reading ? BRIGHTON_GL_BUSY : image_free(image);
        image = NULL;
    }
    if (!result && !image) result = image_create(context, key, width, height, &image);
    if (!result && image->consumer != EGL_NO_SYNC_KHR) {
        if (!wait_sync(context->display, image->consumer, 0) || !destroy_sync(context->display, image->consumer)) result = BRIGHTON_GL_EGL;
        else image->consumer = EGL_NO_SYNC_KHR;
    }
    if (!result && image->producer != EGL_NO_SYNC_KHR && !wait_sync(context->display, image->producer, 0)) result = BRIGHTON_GL_EGL;
    if (!result) {
        image->used = next_sequence++;
        *output = image;
    }
    return result;
}

static GLuint blit_shader(GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    GLint compiled = 0;
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

/* a private vertex array keeps the copy draw from changing the app attributes */
static int blit_prepare(struct gl_context *context, GLuint index) {
    if (context->blit_program) return 0;
    static const char vertex[] = "attribute vec2 p;varying vec2 t;void main(){gl_Position=vec4(p,0.0,1.0);t=vec2(p.x*0.5+0.5,0.5-p.y*0.5);}";
    static const char fragment[] = "precision mediump float;varying vec2 t;uniform sampler2D s;void main(){gl_FragColor=texture2D(s,t);}";
    static const GLfloat quad[8] = {-1, -1, 1, -1, -1, 1, 1, 1};
    GLuint vs = blit_shader(GL_VERTEX_SHADER, vertex), fs = blit_shader(GL_FRAGMENT_SHADER, fragment);
    GLuint program = glCreateProgram();
    GLint linked = 0;
    if (vs && fs) {
        glAttachShader(program, vs);
        glAttachShader(program, fs);
        glBindAttribLocation(program, index, "p");
        glLinkProgram(program);
        glGetProgramiv(program, GL_LINK_STATUS, &linked);
    }
    if (vs) glDeleteShader(vs);
    if (fs) glDeleteShader(fs);
    if (!linked) {
        glDeleteProgram(program);
        return BRIGHTON_GL_GPU;
    }
    GLint array = 0, vao = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &array);
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &vao);
    glGenVertexArrays(1, &context->blit_vao);
    glBindVertexArray(context->blit_vao);
    glGenBuffers(1, &context->blit_buffer);
    glBindBuffer(GL_ARRAY_BUFFER, context->blit_buffer);
    glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STATIC_DRAW);
    glVertexAttribPointer(index, 2, GL_FLOAT, GL_FALSE, 0, NULL);
    glEnableVertexAttribArray(index);
    glBindVertexArray((GLuint)vao);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)array);
    context->blit_program = program;
    context->blit_sampler = glGetUniformLocation(program, "s");
    return 0;
}

/* draws the app's frame, bottom row first, into the image so that its first row is the top of the picture
   every piece of state the draw changes is put back, the ios does not know it ran */
static int drawable_blit(struct gl_context *context, struct gl_image *image) {
    struct brighton_client_arrays *drawable = &context->arrays;
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    GLint program = 0, array = 0, vao = 0, framebuffer = 0, read_framebuffer = 0, viewport[4] = {0}, unit = 0, texture = 0, mask[4] = {1, 1, 1, 1};
    int result = blit_prepare(context, 0);
    if (result) return result;
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &vao);
    glGetIntegerv(GL_CURRENT_PROGRAM, &program);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &array);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &framebuffer);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read_framebuffer);
    glGetIntegerv(GL_VIEWPORT, viewport);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
    glGetIntegerv(GL_COLOR_WRITEMASK, mask);
    const GLenum flags[] = {GL_BLEND, GL_DEPTH_TEST, GL_SCISSOR_TEST, GL_STENCIL_TEST, GL_CULL_FACE, GL_DITHER};
    GLboolean was[sizeof(flags) / sizeof(flags[0])];
    for (unsigned i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) was[i] = glIsEnabled(flags[i]);
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);

    if (started) brighton_stats_add(BRIGHTON_STAT_PRESENT_STATE_NANOSECONDS, brighton_stats_now() - started);
    uint64_t blitting = started ? brighton_stats_now() : 0;
    if (!context->blit_target) glGenTextures(1, &context->blit_target);
    glBindTexture(GL_TEXTURE_2D, context->blit_target);
    image_texture(GL_TEXTURE_2D, image->image);
    if (!context->blit_framebuffer) glGenFramebuffers(1, &context->blit_framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, context->blit_framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, context->blit_target, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) result = BRIGHTON_GL_GPU;
    else {
        for (unsigned i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) glDisable(flags[i]);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glViewport(0, 0, (GLsizei)image->width, (GLsizei)image->height);
        glUseProgram(context->blit_program);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, drawable->drawable_texture);
        glUniform1i(context->blit_sampler, 0);
        glBindVertexArray(context->blit_vao);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
    }
    if (blitting) brighton_stats_add(BRIGHTON_STAT_PRESENT_BLIT_NANOSECONDS, brighton_stats_now() - blitting);
    uint64_t restoring = started ? brighton_stats_now() : 0;
    glBindVertexArray((GLuint)vao);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)array);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)framebuffer);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)read_framebuffer);

    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, (GLuint)texture);
    glActiveTexture((GLenum)unit);
    glUseProgram((GLuint)program);
    glViewport(viewport[0], viewport[1], viewport[2], viewport[3]);
    glColorMask((GLboolean)mask[0], (GLboolean)mask[1], (GLboolean)mask[2], (GLboolean)mask[3]);
    for (unsigned i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) {
        if (was[i]) glEnable(flags[i]);
        else glDisable(flags[i]);
    }
    if (restoring) brighton_stats_add(BRIGHTON_STAT_PRESENT_STATE_NANOSECONDS, brighton_stats_now() - restoring);
    return result;
}

static int drawable_measured(uint32_t id, uint32_t operation, uint32_t key, uint32_t width, uint32_t height);
int brighton_ios_gl_drawable(uint32_t id, uint32_t operation, uint32_t key, uint32_t width, uint32_t height) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = drawable_measured(id, operation, key, width, height);
    if (started && result == 0) {
        if (operation == BRIGHTON_GL_DRAWABLE_PRESENT) {
            brighton_stats_add(BRIGHTON_STAT_DRAWABLE_PRESENTS, 1);
            brighton_stats_gap(BRIGHTON_GAP_GAME);
            brighton_stats_add(BRIGHTON_STAT_DRAWABLE_PRESENT_NANOSECONDS, brighton_stats_now() - started);
        } else if (operation == BRIGHTON_GL_DRAWABLE_ATTACH || operation == BRIGHTON_GL_DRAWABLE_ATTACH_RGB565) {
            brighton_stats_add(BRIGHTON_STAT_DRAWABLE_ATTACHES, 1);
        }
    }
    return result;
}
static int drawable_measured(uint32_t id, uint32_t operation, uint32_t key, uint32_t width, uint32_t height) {
    if (operation > BRIGHTON_GL_DRAWABLE_ATTACH_RGB565) return BRIGHTON_GL_ARGUMENT;
    if (operation != BRIGHTON_GL_DRAWABLE_DETACH && (!key || !width || !height || width > 4096 || height > 4096 || (uint64_t)width * height > PIXEL_LIMIT)) return BRIGHTON_GL_ARGUMENT;
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = context ? make_current(context) : BRIGHTON_GL_STALE;
    struct brighton_client_arrays *drawable = result ? NULL : &context->arrays;
    if (!result) {
        save_ios_errors(context);
        brighton_fixed_samples_invalidate(&context->arrays);
    }
    if (!result && (operation == BRIGHTON_GL_DRAWABLE_ATTACH || operation == BRIGHTON_GL_DRAWABLE_ATTACH_RGB565)) {
        GLenum format = operation == BRIGHTON_GL_DRAWABLE_ATTACH_RGB565 ? GL_RGB565 : GL_RGBA8;
        GLint renderbuffer = 0, texture = 0;
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &renderbuffer);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
        if (!renderbuffer) result = BRIGHTON_GL_ARGUMENT;
        else {
            if (drawable->drawable_renderbuffer != (GLuint)renderbuffer && drawable->drawable_texture) {
                glDeleteTextures(1, &drawable->drawable_texture);
                drawable->drawable_texture = 0;
            }
            int fresh = !drawable->drawable_texture;
            if (fresh) glGenTextures(1, &drawable->drawable_texture);
            glBindTexture(GL_TEXTURE_2D, drawable->drawable_texture);
            if (fresh || drawable->drawable_width != width || drawable->drawable_height != height || drawable->drawable_format != format) {
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                glTexImage2D(GL_TEXTURE_2D, 0, (GLint)format, (GLsizei)width, (GLsizei)height, 0,
                    format == GL_RGB565 ? GL_RGB : GL_RGBA, format == GL_RGB565 ? GL_UNSIGNED_SHORT_5_6_5 : GL_UNSIGNED_BYTE, NULL);
            }
            glBindTexture(GL_TEXTURE_2D, (GLuint)texture);
            if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
            else {
                drawable->drawable_renderbuffer = (GLuint)renderbuffer;
                drawable->drawable_width = width;
                drawable->drawable_height = height;
                drawable->drawable_format = format;
            }
        }
    } else if (!result && operation == BRIGHTON_GL_DRAWABLE_PRESENT) {
        struct gl_image *image = NULL;
        if (!drawable->drawable_texture || drawable->drawable_width != width || drawable->drawable_height != height) result = BRIGHTON_GL_STALE;
        if (!result) result = image_ready(context, key, width, height, &image);
        if (!result) result = drawable_blit(context, image);
        if (!result) {
            /* the display context waits on this fence before it samples the image */
            EGLSyncKHR completed = create_sync(context->display, EGL_SYNC_FENCE_KHR, NULL);
            if (completed == EGL_NO_SYNC_KHR) result = BRIGHTON_GL_EGL;
            else {
                glFlush();
                if (image->producer != EGL_NO_SYNC_KHR && !destroy_sync(context->display, image->producer)) result = BRIGHTON_GL_EGL;
                image->producer = completed;
            }
        }
    } else if (!result) {
        if (drawable->drawable_texture) glDeleteTextures(1, &drawable->drawable_texture);
        drawable->drawable_texture = drawable->drawable_renderbuffer = 0;
        drawable->drawable_width = drawable->drawable_height = drawable->drawable_format = 0;
    }
    brighton_mutex_unlock(&lock);
    return result;
}

void brighton_ios_gl_panel_lit(int lit) {
    brighton_mutex_lock(&lock);
    if (lit && !panel_lit) visible_sequence = next_sequence;
    panel_lit = lit != 0;
    brighton_mutex_unlock(&lock);
}

int brighton_ios_gl_repeat(void) {
    brighton_mutex_lock(&lock);
    int result = panel_lit && latest_image && latest_image->sequence >= visible_sequence && !latest_image->reading ? 0 : BRIGHTON_GL_STALE;
    if (!result) latest_image->ready = 1;
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_image_destroy(uint32_t key) {
    brighton_mutex_lock(&lock);
    int result = BRIGHTON_GL_STALE;
    for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i] && !images[i]->retired && (uint32_t)images[i]->key == key) {
        if (images[i]->reading) { result = BRIGHTON_GL_BUSY; break; }
        result = 0;
    }
    if (!result) for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i] && !images[i]->retired && (uint32_t)images[i]->key == key) {
        int freed = image_free(images[i]);
        if (freed && !result) result = freed;
    }
    brighton_mutex_unlock(&lock);
    return result;
}

static int acquire_measured(GLuint texture, struct brighton_gl_frame *output);
int brighton_ios_gl_acquire(GLuint texture, struct brighton_gl_frame *output) {
    uint64_t started = brighton_stats_on() ? brighton_stats_now() : 0;
    int result = acquire_measured(texture, output);
    if (started) {
        if (result == 0) brighton_stats_add(BRIGHTON_STAT_ACQUIRED, 1);
        else if (result == BRIGHTON_GL_BUSY) brighton_stats_add(BRIGHTON_STAT_ACQUIRE_BUSY, 1);
        else if (result == BRIGHTON_GL_STALE) brighton_stats_add(BRIGHTON_STAT_ACQUIRE_STALE, 1);
    }
    return result;
}
static int acquire_measured(GLuint texture, struct brighton_gl_frame *output) {
    if (!output) return BRIGHTON_GL_ARGUMENT;
    memset(output, 0, sizeof(*output));
    if (!texture) return BRIGHTON_GL_ARGUMENT;
    uint64_t requested = brighton_stats_on() ? brighton_stats_now() : 0;
    brighton_mutex_lock(&lock);
    uint64_t locked = requested ? brighton_stats_now() : 0;
    if (requested) {
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_LOCK_WAIT_NANOSECONDS, locked - requested);
        brighton_stats_max(BRIGHTON_STAT_DISPLAY_LOCK_WAIT_MAX_NANOSECONDS, locked - requested);
    }
    int result = 0;
    struct gl_buffer *buffer = NULL;
    struct gl_image *image = NULL;
    struct gl_context *context = latest ? find_context(latest->owner) : NULL;
    EGLDisplay display = context ? context->display : EGL_NO_DISPLAY;
    uint32_t width = latest ? latest->width : 0, height = latest ? latest->height : 0;
    /* the newest presentation wins, whichever path made it */
    if (latest_image && (!latest || latest_image->sequence > latest->sequence)) {
        image = latest_image;
        display = image->display;
        width = image->width;
        height = image->height;
        if (!image->ready || image->reading) result = BRIGHTON_GL_STALE;
    } else if (latest) {
        for (unsigned i = 0; i < BUFFER_COUNT; i++) if (latest->buffers[i].state == BUFFER_READY) {
            if (buffer) { result = BRIGHTON_GL_BUSY; break; }
            buffer = &latest->buffers[i];
        }
        if (!result && !buffer) result = BRIGHTON_GL_STALE;
    } else result = BRIGHTON_GL_STALE;
    uint64_t sequence = image ? image->sequence : latest ? latest->sequence : 0;
    if (!result && (!panel_lit || sequence < visible_sequence)) result = BRIGHTON_GL_STALE;
    if (!result && (eglGetCurrentContext() == EGL_NO_CONTEXT || eglGetCurrentDisplay() != display)) result = BRIGHTON_GL_EGL;
    if (!result && !next_lease) result = BRIGHTON_GL_CAPACITY;
    if (!result) {
        /* asahi can import stale clear metadata before a server wait completes */
        EGLSyncKHR producer = image ? image->producer : buffer->producer;
        EGLImageKHR source = image ? image->image : buffer->image;
        EGLint ready = poll_sync(display, producer, 0, 0);
        if (ready == EGL_TIMEOUT_EXPIRED_KHR) result = BRIGHTON_GL_BUSY;
        else if (ready != EGL_CONDITION_SATISFIED_KHR) result = BRIGHTON_GL_EGL;
        else {
            glBindTexture(GL_TEXTURE_2D, texture);
            image_texture(GL_TEXTURE_2D, source);
            if (glGetError() != GL_NO_ERROR) result = BRIGHTON_GL_GPU;
        }
    }
    if (!result) {
        EGLContext reader = eglGetCurrentContext();
        if (image) {
            image->ready = 0;
            image->reading = 1;
            image->lease = next_lease++;
            image->reader = reader;
            image->reader_thread = brighton_thread_current();
            output->lease = image->lease;
            output->top_origin = 1;
        } else {
            buffer->state = BUFFER_READING;
            buffer->lease = next_lease++;
            buffer->reader = reader;
            buffer->reader_thread = brighton_thread_current();
            output->lease = buffer->lease;
        }
        output->width = width;
        output->height = height;
    }
    if (locked) brighton_stats_add(BRIGHTON_STAT_DISPLAY_LOCK_HOLD_NANOSECONDS, brighton_stats_now() - locked);
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_release(uint64_t lease) {
    if (!lease) return BRIGHTON_GL_ARGUMENT;
    uint64_t requested = brighton_stats_on() ? brighton_stats_now() : 0;
    brighton_mutex_lock(&lock);
    uint64_t locked = requested ? brighton_stats_now() : 0;
    if (requested) {
        brighton_stats_add(BRIGHTON_STAT_DISPLAY_LOCK_WAIT_NANOSECONDS, locked - requested);
        brighton_stats_max(BRIGHTON_STAT_DISPLAY_LOCK_WAIT_MAX_NANOSECONDS, locked - requested);
    }
    struct gl_buffer *buffer = NULL;
    struct gl_image *image = NULL;
    EGLDisplay display = EGL_NO_DISPLAY;
    for (unsigned i = 0; i < IMAGE_LIMIT && !image; i++) if (images[i] && images[i]->reading && images[i]->lease == lease) {
        image = images[i];
        display = image->display;
    }
    for (unsigned i = 0; i < SURFACE_LIMIT && !buffer && !image; i++) if (surfaces[i]) {
        for (unsigned j = 0; j < BUFFER_COUNT; j++) if (surfaces[i]->buffers[j].state == BUFFER_READING && surfaces[i]->buffers[j].lease == lease) {
            buffer = &surfaces[i]->buffers[j];
            struct gl_context *context = find_context(surfaces[i]->owner);
            display = context ? context->display : EGL_NO_DISPLAY;
            break;
        }
    }
    EGLContext reader = image ? image->reader : buffer ? buffer->reader : EGL_NO_CONTEXT;
    brighton_thread_id reader_thread = image ? image->reader_thread : buffer ? buffer->reader_thread : brighton_thread_current();
    int result = !image && !buffer ? BRIGHTON_GL_STALE : !brighton_thread_equal(reader_thread, brighton_thread_current()) ? BRIGHTON_GL_THREAD :
        display == EGL_NO_DISPLAY || eglGetCurrentContext() != reader || eglGetCurrentDisplay() != display ? BRIGHTON_GL_EGL : 0;
    if (!result) {
        EGLSyncKHR completed = create_sync(display, EGL_SYNC_FENCE_KHR, NULL);
        if (completed == EGL_NO_SYNC_KHR) result = BRIGHTON_GL_EGL;
        else {
            glFlush();
            if (image) {
                if (image->consumer != EGL_NO_SYNC_KHR && !destroy_sync(display, image->consumer)) result = BRIGHTON_GL_EGL;
                image->consumer = completed;
                image->reading = 0;
                image->lease = 0;
                image->reader = EGL_NO_CONTEXT;
            } else {
                buffer->consumer = completed;
                buffer->state = BUFFER_FREE;
                buffer->lease = 0;
                buffer->reader = EGL_NO_CONTEXT;
            }
        }
    }
    /* the final producer may exit while the display still owns a frame from that ios run */
    if (!result && image && image->retired) result = image_free(image);
    if (locked) brighton_stats_add(BRIGHTON_STAT_DISPLAY_LOCK_HOLD_NANOSECONDS, brighton_stats_now() - locked);
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_surface_destroy(uint32_t id, uint32_t surface_id) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    struct gl_surface *surface = find_surface(surface_id);
    int result = !context || !surface ? BRIGHTON_GL_STALE : surface->owner != id ? BRIGHTON_GL_ARGUMENT : make_current(context);
    if (!result) for (unsigned i = 0; i < BUFFER_COUNT; i++) if (surface->buffers[i].state == BUFFER_READING) result = BRIGHTON_GL_BUSY;
    if (!result) {
        save_ios_errors(context);
        if (context->bound == surface) {
            GLint read = 0, draw = 0;
            glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read);
            glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &draw);
            GLuint backing = surface->buffers[surface->writing].framebuffer;
            if ((GLuint)read == backing) glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
            if ((GLuint)draw == backing) glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
            context->bound = NULL;
        }
        if (latest == surface) latest = NULL;
        result = delete_buffers(context, surface);
        for (unsigned i = 0; i < SURFACE_LIMIT; i++) if (surfaces[i] == surface) surfaces[i] = NULL;
        free(surface);
    }
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_ios_gl_destroy(uint32_t id) {
    brighton_mutex_lock(&lock);
    struct gl_context *context = find_context(id);
    int result = !context ? BRIGHTON_GL_STALE : !brighton_thread_equal(context->thread, brighton_thread_current()) ? BRIGHTON_GL_THREAD : 0;
    if (!result) for (unsigned i = 0; i < SURFACE_LIMIT; i++) if (surfaces[i] && surfaces[i]->owner == id) result = BRIGHTON_GL_BUSY;
    unsigned live = 0;
    for (unsigned i = 0; i < CONTEXT_LIMIT; i++) if (contexts[i]) live++;
    if (!result) {
        result = make_current(context);
    }
    /* the deferred finish fence lives on a display this destroy may release */
    if (!result) result = settle_finish();
    /* IOSurface ids belong to this ios run, a later run must not inherit its images or EGL display references */
    if (!result && live == 1) {
        latest_image = NULL;
        for (unsigned i = 0; i < IMAGE_LIMIT; i++) if (images[i]) {
            if (images[i]->reading) {
                images[i]->retired = 1;
                images[i]->displayed = 0;
            } else {
                int status = image_free(images[i]);
                if (status) result = status;
            }
        }
    }
    if (!result) {
        if (context->arrays.stream) glDeleteBuffers(1, &context->arrays.stream);
        if (context->arrays.stream_elements) glDeleteBuffers(1, &context->arrays.stream_elements);
        if (context->arrays.drawable_texture) glDeleteTextures(1, &context->arrays.drawable_texture);
        if (context->blit_program) glDeleteProgram(context->blit_program);
        if (context->blit_buffer) glDeleteBuffers(1, &context->blit_buffer);
        if (context->blit_vao) glDeleteVertexArrays(1, &context->blit_vao);
        if (context->blit_target) glDeleteTextures(1, &context->blit_target);
        if (context->blit_framebuffer) glDeleteFramebuffers(1, &context->blit_framebuffer);
        brighton_client_arrays_release(&context->arrays);
        result = brighton_ios_gl_extra_release(&context->arrays.extra);
        if (eglGetCurrentContext() == context->egl && !eglMakeCurrent(context->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) result = BRIGHTON_GL_EGL;
        if (!eglDestroySurface(context->display, context->pbuffer)) result = BRIGHTON_GL_EGL;
        if (!eglDestroyContext(context->display, context->egl)) result = BRIGHTON_GL_EGL;
        if (brighton_egl_release(context->display)) result = BRIGHTON_GL_EGL;
        for (unsigned i = 0; i < CONTEXT_LIMIT; i++) if (contexts[i] == context) contexts[i] = NULL;
        brighton_stats_context(-1);
        free(context);
    }
    brighton_mutex_unlock(&lock);
    return result;
}
