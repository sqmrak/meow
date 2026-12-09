#include "brighton_ios_gl_fixed_state.h"
#include "brighton_ios_gl_format.h"
#include <GLES3/gl31.h>
#include <stdlib.h>
#include <string.h>

#define APPLE_SYNC_FENCE 0x9116
#define APPLE_SYNC_GPU_COMMANDS_COMPLETE 0x9117
#define APPLE_UNSIGNALED 0x9118
#define APPLE_SIGNALED 0x9119
#define APPLE_ALREADY_SIGNALED 0x911A
#define APPLE_TIMEOUT_EXPIRED 0x911B
#define APPLE_CONDITION_SATISFIED 0x911C
#define APPLE_WAIT_FAILED 0x911D
#define APPLE_OBJECT_TYPE 0x9112
#define APPLE_SYNC_CONDITION 0x9113
#define APPLE_SYNC_STATUS 0x9114
#define APPLE_SYNC_FLAGS 0x9115
#define APPLE_FENCE 0x8A0B
#define EXT_CURRENT_QUERY 0x8865
#define EXT_QUERY_RESULT 0x8866
#define EXT_QUERY_RESULT_AVAILABLE 0x8867
#define EXT_ANY_SAMPLES_PASSED 0x8C2F
#define EXT_ANY_SAMPLES_PASSED_CONSERVATIVE 0x8D6A
#define MARKER_LIMIT 4096u

#define STORAGE_TEXTURE_LIMIT 4096u

struct storage_texture {
    GLuint name;
    GLenum target, format;
    uint32_t width, height, levels;
};

struct brighton_sync_entry {
    uint32_t handle;
    EGLSyncKHR sync;
    char *label;
    uint32_t label_length;
};

/* APPLE_sync is shared state, queries and APPLE_fence remain context-local */
struct brighton_sync_group {
    uint32_t owners;
    struct brighton_fixed_textures *textures;
    struct brighton_shadow_table *shadows;
    struct storage_texture *storage;
    struct brighton_sync_entry entries[BRIGHTON_EXTRA_NAMES];
};

static uint32_t next_sync = 0x5C000000u;
static PFNEGLCREATESYNCKHRPROC create_sync;
static PFNEGLDESTROYSYNCKHRPROC destroy_sync;
static PFNEGLCLIENTWAITSYNCKHRPROC client_wait;
static PFNEGLWAITSYNCKHRPROC server_wait;

int brighton_ios_gl_extra_initialize(struct brighton_extra_state *state, EGLDisplay display,
    struct brighton_extra_state *share, const char *extensions) {
    state->display = display;
    create_sync = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
    destroy_sync = (PFNEGLDESTROYSYNCKHRPROC)eglGetProcAddress("eglDestroySyncKHR");
    client_wait = (PFNEGLCLIENTWAITSYNCKHRPROC)eglGetProcAddress("eglClientWaitSyncKHR");
    server_wait = (PFNEGLWAITSYNCKHRPROC)eglGetProcAddress("eglWaitSyncKHR");
    if (!create_sync || !destroy_sync || !client_wait || !server_wait) return BRIGHTON_GL_UNSUPPORTED;
    if (brighton_gl_has_extension(extensions, "GL_EXT_occlusion_query_boolean")) {
        state->gen_queries = (PFNGLGENQUERIESEXTPROC)eglGetProcAddress("glGenQueriesEXT");
        state->delete_queries = (PFNGLDELETEQUERIESEXTPROC)eglGetProcAddress("glDeleteQueriesEXT");
        state->begin_query = (PFNGLBEGINQUERYEXTPROC)eglGetProcAddress("glBeginQueryEXT");
        state->end_query = (PFNGLENDQUERYEXTPROC)eglGetProcAddress("glEndQueryEXT");
        state->query_result = (PFNGLGETQUERYOBJECTUIVEXTPROC)eglGetProcAddress("glGetQueryObjectuivEXT");
        if (!state->gen_queries || !state->delete_queries || !state->begin_query || !state->end_query || !state->query_result)
            return BRIGHTON_GL_UNSUPPORTED;
    }
    if (brighton_gl_has_extension(extensions, "GL_EXT_debug_label")) {
        state->label_object = (PFNGLLABELOBJECTEXTPROC)eglGetProcAddress("glLabelObjectEXT");
        state->get_label = (PFNGLGETOBJECTLABELEXTPROC)eglGetProcAddress("glGetObjectLabelEXT");
        if (!state->label_object || !state->get_label) return BRIGHTON_GL_UNSUPPORTED;
    }
    if (brighton_gl_has_extension(extensions, "GL_EXT_discard_framebuffer")) {
        state->discard_framebuffer = (PFNGLDISCARDFRAMEBUFFEREXTPROC)eglGetProcAddress("glDiscardFramebufferEXT");
        if (!state->discard_framebuffer) return BRIGHTON_GL_UNSUPPORTED;
    }
    if (brighton_gl_has_extension(extensions, "GL_EXT_copy_image")) {
        state->copy_image = (PFNGLCOPYIMAGESUBDATAEXTPROC)eglGetProcAddress("glCopyImageSubDataEXT");
        if (!state->copy_image) return BRIGHTON_GL_UNSUPPORTED;
    }
    if (brighton_gl_has_extension(extensions, "GL_KHR_debug")) {
        state->insert_marker = (PFNGLDEBUGMESSAGEINSERTKHRPROC)eglGetProcAddress("glDebugMessageInsertKHR");
        state->push_marker = (PFNGLPUSHDEBUGGROUPKHRPROC)eglGetProcAddress("glPushDebugGroupKHR");
        state->pop_marker = (PFNGLPOPDEBUGGROUPKHRPROC)eglGetProcAddress("glPopDebugGroupKHR");
        if (!state->insert_marker || !state->push_marker || !state->pop_marker) return BRIGHTON_GL_UNSUPPORTED;
        GLint depth = 0, length = 0;
        glGetIntegerv(GL_MAX_DEBUG_GROUP_STACK_DEPTH_KHR, &depth);
        glGetIntegerv(GL_MAX_DEBUG_MESSAGE_LENGTH_KHR, &length);
        if (depth < 2 || length < 1) return BRIGHTON_GL_UNSUPPORTED;
        state->marker_limit = (uint32_t)depth - 1;
        state->marker_length = (uint32_t)length;
    }
    if (share) state->sync_group = share->sync_group;
    else {
        state->sync_group = calloc(1, sizeof(*state->sync_group));
        if (!state->sync_group) return BRIGHTON_GL_CAPACITY;
    }
    state->sync_group->owners++;
    return 0;
}

struct brighton_fixed_textures *brighton_gl_fixed_textures(struct brighton_extra_state *state) {
    if (!state->sync_group) return NULL;
    if (!state->sync_group->textures) state->sync_group->textures = calloc(1, sizeof(*state->sync_group->textures));
    return state->sync_group->textures;
}

struct brighton_shadow_table *brighton_gl_shadow_table(struct brighton_extra_state *state) {
    if (!state->sync_group) return NULL;
    if (!state->sync_group->shadows) state->sync_group->shadows = calloc(1, sizeof(*state->sync_group->shadows));
    return state->sync_group->shadows;
}

int brighton_ios_gl_extra_release(struct brighton_extra_state *state) {
    int result = 0;
    for (unsigned i = 0; i < 6; i++) if (state->texture_fetch[i]) glDeleteProgram(state->texture_fetch[i]);
    if (state->texture_fetch_buffer) glDeleteBuffers(1,&state->texture_fetch_buffer);
    if (state->texture_fetch_sampler) glDeleteSamplers(1,&state->texture_fetch_sampler);
    if (state->active_query) state->end_query(state->active_query_target);
    if (state->active_query_deleted) state->delete_queries(1, &state->active_query);
    for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES; i++) {
        if (state->fence_syncs[i] != EGL_NO_SYNC_KHR && !destroy_sync(state->display, state->fence_syncs[i])) result = BRIGHTON_GL_EGL;
        if (state->queries[i]) state->delete_queries(1, &state->queries[i]);
    }
    if (state->sync_group && --state->sync_group->owners == 0) {
        for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES; i++) {
            EGLSyncKHR sync = state->sync_group->entries[i].sync;
            if (sync != EGL_NO_SYNC_KHR && !destroy_sync(state->display, sync)) result = BRIGHTON_GL_EGL;
            free(state->sync_group->entries[i].label);
        }
        free(state->sync_group->textures);
        free(state->sync_group->storage);
        brighton_gl_shadow_table_release(state->sync_group->shadows);
        free(state->sync_group);
    }
    memset(state, 0, sizeof(*state));
    return result;
}

static int ios_error(struct brighton_extra_state *state, GLenum error) {
    state->error = error;
    return 0;
}

static struct storage_texture *storage_texture(struct brighton_extra_state *state, GLuint name, int create) {
    if (!state->sync_group) return NULL;
    if (!state->sync_group->storage && create) state->sync_group->storage = calloc(STORAGE_TEXTURE_LIMIT, sizeof(struct storage_texture));
    struct storage_texture *table = state->sync_group->storage, *empty = NULL;
    if (!table) return NULL;
    for (unsigned i = 0; i < STORAGE_TEXTURE_LIMIT; i++) {
        if (table[i].name == name) return table + i;
        if (!table[i].name && !empty) empty = table + i;
    }
    return create ? empty : NULL;
}

void brighton_gl_storage_deleted(struct brighton_extra_state *state, const GLuint *names, uint32_t count) {
    if (!state->sync_group || !state->sync_group->storage) return;
    for (uint32_t i = 0; i < count; i++) if (names[i]) {
        struct storage_texture *texture = storage_texture(state, names[i], 0);
        if (texture) memset(texture, 0, sizeof(*texture));
    }
}

static uint32_t mip_size(uint32_t size, uint32_t level) {
    return size >> level ? size >> level : 1;
}

static int copy_texture_levels(const uint32_t *words, struct brighton_extra_state *state) {
    if (!state->copy_image) return BRIGHTON_GL_UNSUPPORTED;
    uint32_t base = words[2], count = words[3];
    if (!words[0] || !words[1] || base > 31 || !count || count > 32) return ios_error(state, GL_INVALID_VALUE);
    const struct storage_texture *source = storage_texture(state, words[1], 0), *destination = storage_texture(state, words[0], 0);
    if (!source || !destination) return ios_error(state, GL_INVALID_OPERATION);
    if (base >= source->levels || count > source->levels - base) return ios_error(state, GL_INVALID_VALUE);
    if (source->target != destination->target || source->format != destination->format) return ios_error(state, GL_INVALID_OPERATION);
    uint32_t first = 0;
    while (first < destination->levels && (mip_size(source->width, base) != mip_size(destination->width, first) ||
        mip_size(source->height, base) != mip_size(destination->height, first))) first++;
    if (first == destination->levels || count > destination->levels - first) return ios_error(state, GL_INVALID_OPERATION);
    /* validate every level before the first copy, a failed range must leave all destination levels intact */
    for (uint32_t i = 0; i < count; i++) if (mip_size(source->width, base + i) != mip_size(destination->width, first + i) ||
        mip_size(source->height, base + i) != mip_size(destination->height, first + i)) return ios_error(state, GL_INVALID_OPERATION);
    if (source == destination && first == base) return 0;
    for (uint32_t i = 0; i < count; i++) state->copy_image(source->name, source->target, (GLint)(base + i), 0, 0, 0,
        destination->name, destination->target, (GLint)(first + i), 0, 0, 0,
        (GLsizei)mip_size(source->width, base + i), (GLsizei)mip_size(source->height, base + i), source->target == GL_TEXTURE_CUBE_MAP ? 6 : 1);
    return 0;
}

static int live(const uint8_t *table, uint32_t name) {
    return name >= 1 && name <= BRIGHTON_EXTRA_NAMES && table[name - 1];
}

static int fence_names(const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state, int generate) {
    if ((int32_t)words[0] < 0) return ios_error(state, GL_INVALID_VALUE);
    if (words[0] > BRIGHTON_EXTRA_NAMES) return BRIGHTON_GL_CAPACITY;
    uint32_t names[BRIGHTON_EXTRA_NAMES] = {0};
    uint32_t bytes = words[0] * 4;
    int result = brighton_gl_transfer(memory, owner, generate ? BRIGHTON_GL_CHECK_WRITE : BRIGHTON_GL_READ, words[1], generate ? NULL : names, bytes);
    if (result) return result;
    if (generate) {
        uint32_t found = 0;
        for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES && found < words[0]; i++) if (!state->fences[i]) names[found++] = i + 1;
        if (found != words[0]) return BRIGHTON_GL_CAPACITY;
        result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], names, bytes);
        if (!result) for (uint32_t i = 0; i < words[0]; i++) state->fences[names[i] - 1] = 1;
    } else for (uint32_t i = 0; i < words[0]; i++) if (live(state->fences, names[i])) {
        uint32_t index = names[i] - 1;
        if (state->fence_syncs[index] != EGL_NO_SYNC_KHR && !destroy_sync(state->display, state->fence_syncs[index])) return BRIGHTON_GL_EGL;
        state->fence_syncs[index] = EGL_NO_SYNC_KHR;
        state->fences[index] = 0;
    }
    return result;
}

static int fence_test(struct brighton_extra_state *state, uint32_t name, int finish, uint32_t *output) {
    *output = 1;
    if (!live(state->fences, name)) return ios_error(state, GL_INVALID_OPERATION);
    EGLSyncKHR sync = state->fence_syncs[name - 1];
    /* generated fences with no SetFenceAPPLE have already-complete status */
    if (sync == EGL_NO_SYNC_KHR) return 0;
    EGLint result = client_wait(state->display, sync, EGL_SYNC_FLUSH_COMMANDS_BIT_KHR, finish ? EGL_FOREVER_KHR : 0);
    if (result != EGL_CONDITION_SATISFIED_KHR && result != EGL_TIMEOUT_EXPIRED_KHR) return BRIGHTON_GL_EGL;
    *output = result == EGL_CONDITION_SATISFIED_KHR;
    return 0;
}

/* a zero handle selects a free entry; published handles are never reused */
static struct brighton_sync_entry *sync_entry(struct brighton_extra_state *state, uint32_t handle) {
    for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES; i++) if (state->sync_group->entries[i].handle == handle) return &state->sync_group->entries[i];
    return NULL;
}

static int sync_values(const uint32_t *words, brighton_gl_memory memory, void *owner, struct brighton_extra_state *state) {
    struct brighton_sync_entry *entry = words[0] ? sync_entry(state, words[0]) : NULL;
    if (!entry || (int32_t)words[2] < 0) return ios_error(state, GL_INVALID_VALUE);
    uint32_t value;
    switch (words[1]) {
    case APPLE_OBJECT_TYPE: value = APPLE_SYNC_FENCE; break;
    case APPLE_SYNC_CONDITION: value = APPLE_SYNC_GPU_COMMANDS_COMPLETE; break;
    case APPLE_SYNC_STATUS: {
        EGLint result = client_wait(state->display, entry->sync, 0, 0);
        if (result != EGL_CONDITION_SATISFIED_KHR && result != EGL_TIMEOUT_EXPIRED_KHR) return BRIGHTON_GL_EGL;
        value = result == EGL_CONDITION_SATISFIED_KHR ? APPLE_SIGNALED : APPLE_UNSIGNALED;
        break;
    }
    case APPLE_SYNC_FLAGS: value = 0; break;
    default: return ios_error(state, GL_INVALID_ENUM);
    }
    uint32_t written = words[2] ? 1 : 0;
    /* both destinations must be writable before either is changed */
    int result = words[3] ? brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, 4) : 0;
    if (!result && written) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[4], NULL, 4);
    if (!result && written) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[4], &value, 4);
    if (!result && words[3]) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &written, 4);
    return result;
}

static int query_index(struct brighton_extra_state *state, GLuint name) {
    if (!name) return -1;
    for (int i = 0; i < BRIGHTON_EXTRA_NAMES; i++) if (state->queries[i] == name) return i;
    return -1;
}

static int query_names(const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state, int generate) {
    if ((int32_t)words[0] < 0) return ios_error(state, GL_INVALID_VALUE);
    if (words[0] > BRIGHTON_EXTRA_NAMES) return BRIGHTON_GL_CAPACITY;
    GLuint names[BRIGHTON_EXTRA_NAMES] = {0};
    uint32_t bytes = words[0] * 4;
    int result = brighton_gl_transfer(memory, owner, generate ? BRIGHTON_GL_CHECK_WRITE : BRIGHTON_GL_READ, words[1], generate ? NULL : names, bytes);
    if (result) return result;
    if (generate) {
        uint32_t free_slots = 0;
        for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES; i++) if (!state->queries[i]) free_slots++;
        if (words[0] > free_slots) return BRIGHTON_GL_CAPACITY;
        state->gen_queries((GLsizei)words[0], names);
        for (uint32_t i = 0; i < words[0]; i++) if (!names[i]) {
            state->delete_queries((GLsizei)words[0], names);
            return BRIGHTON_GL_CAPACITY;
        }
        result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], names, bytes);
        if (result) state->delete_queries((GLsizei)words[0], names);
        else {
            uint32_t added = 0;
            for (uint32_t i = 0; i < BRIGHTON_EXTRA_NAMES && added < words[0]; i++) if (!state->queries[i]) state->queries[i] = names[added++];
        }
    } else for (uint32_t i = 0; i < words[0]; i++) {
        int index = query_index(state, names[i]);
        if (index < 0) continue;
        /* ES2 drivers may reject deleting an active native query, defer its storage release */
        if (names[i] == state->active_query) state->active_query_deleted = 1;
        else state->delete_queries(1, &names[i]);
        state->queries[index] = 0;
        state->query_targets[index] = 0;
    }
    return result;
}

static int query_call(uint32_t slot, const uint32_t *words, size_t count, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state, uint32_t *output) {
    if (!state->gen_queries) return BRIGHTON_GL_UNSUPPORTED;
    switch (slot) {
    case 634: case 635:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        return query_names(words, memory, owner, state, slot == 634);
    case 636: {
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        int index = query_index(state, words[0]);
        *output = index >= 0 && state->query_targets[index] != 0;
        return 0;
    }
    case 637: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        if (words[0] != EXT_ANY_SAMPLES_PASSED && words[0] != EXT_ANY_SAMPLES_PASSED_CONSERVATIVE) return ios_error(state, GL_INVALID_ENUM);
        int index = query_index(state, words[1]);
        if (index < 0 || state->active_query || (state->query_targets[index] && state->query_targets[index] != words[0]))
            return ios_error(state, GL_INVALID_OPERATION);
        state->begin_query(words[0], words[1]);
        state->query_targets[index] = words[0];
        state->active_query = words[1];
        state->active_query_target = words[0];
        return 0;
    }
    case 638:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        if (words[0] != EXT_ANY_SAMPLES_PASSED && words[0] != EXT_ANY_SAMPLES_PASSED_CONSERVATIVE) return ios_error(state, GL_INVALID_ENUM);
        if (!state->active_query || state->active_query_target != words[0]) return ios_error(state, GL_INVALID_OPERATION);
        state->end_query(words[0]);
        if (state->active_query_deleted) state->delete_queries(1, &state->active_query);
        state->active_query = 0;
        state->active_query_deleted = 0;
        state->active_query_target = 0;
        return 0;
    case 639: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if ((words[0] != EXT_ANY_SAMPLES_PASSED && words[0] != EXT_ANY_SAMPLES_PASSED_CONSERVATIVE) || words[1] != EXT_CURRENT_QUERY)
            return ios_error(state, GL_INVALID_ENUM);
        uint32_t value = state->active_query_target == words[0] ? state->active_query : 0;
        return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &value, 4);
    }
    case 640: case 641: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        int index = query_index(state, words[0]);
        if (index < 0 || !state->query_targets[index] || state->active_query == words[0]) return ios_error(state, GL_INVALID_OPERATION);
        if (words[1] != EXT_QUERY_RESULT && words[1] != EXT_QUERY_RESULT_AVAILABLE) return ios_error(state, GL_INVALID_ENUM);
        int result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        if (result) return result;
        GLuint value = 0;
        state->query_result(words[0], words[1], &value);
        return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &value, 4);
    }
    default: return BRIGHTON_GL_UNSUPPORTED;
    }
}

static int debug_label(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state) {
    if (!state->label_object) return BRIGHTON_GL_UNSUPPORTED;
    if ((int32_t)words[2] < 0) return ios_error(state, GL_INVALID_VALUE);
    if (words[2] > MARKER_LIMIT) return BRIGHTON_GL_CAPACITY;
    struct brighton_sync_entry *sync = NULL;
    if (words[0] == 0x8A53) {
        sync = words[1] ? sync_entry(state, words[1]) : NULL;
        if (!sync) return ios_error(state, GL_INVALID_OPERATION);
    } else if (words[0] == GL_QUERY_OBJECT_EXT) {
        int index = query_index(state, words[1]);
        if (index < 0 || !state->query_targets[index]) return ios_error(state, GL_INVALID_OPERATION);
    }
    char label[MARKER_LIMIT + 1] = {0};
    if (slot == 806) {
        uint32_t length = words[2];
        int result = 0;
        if (words[3] && length) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[3], label, length);
        else if (words[3]) {
            for (;;) {
                if (length > MARKER_LIMIT || (uint64_t)words[3] + length > UINT32_MAX) return BRIGHTON_GL_CAPACITY;
                result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[3] + length, label + length, 1);
                if (result || !label[length]) break;
                length++;
            }
        } else length = 0;
        if (result) return result;
        if (!sync) state->label_object(words[0], words[1], (GLsizei)length, words[3] ? label : NULL);
        else {
            char *copy = length ? malloc((size_t)length + 1) : NULL;
            if (length && !copy) return BRIGHTON_GL_CAPACITY;
            if (copy) memcpy(copy, label, (size_t)length + 1);
            free(sync->label);
            sync->label = copy;
            sync->label_length = length;
        }
        return 0;
    }
    int result = words[3] ? brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, 4) : 0;
    if (!result && words[4] && words[2]) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[4], NULL, words[2]);
    if (result) return result;
    GLsizei written = -1;
    if (!sync) state->get_label(words[0], words[1], (GLsizei)words[2], &written, words[4] ? label : NULL);
    else {
        uint32_t length = sync->label_length;
        if (words[4]) {
            length = words[2] ? (length < words[2] ? length : words[2] - 1) : 0;
            if (length) memcpy(label, sync->label, length);
        }
        written = (GLsizei)length;
    }
    /* a native GL error leaves length untouched, preserve both ios outputs */
    if (written < 0) return 0;
    if ((uint32_t)written > MARKER_LIMIT || (words[4] && words[2] && (uint32_t)written >= words[2])) return BRIGHTON_GL_GPU;
    if (words[4] && words[2]) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[4], label, (uint32_t)written + 1);
    if (!result && words[3]) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &written, 4);
    return result;
}

struct resolve_image {
    GLint width, height, format, samples, components[4];
};

/* attachment queries preserve texture and renderbuffer bindings used by subsequent ios calls */
static int resolve_image(GLenum target, struct resolve_image *image) {
    GLint bound = 0, type = 0, name = 0;
    glGetIntegerv(target == GL_READ_FRAMEBUFFER ? GL_READ_FRAMEBUFFER_BINDING : GL_DRAW_FRAMEBUFFER_BINDING, &bound);
    if (!bound) {
        image->width = image->height = 1;
        image->format = GL_RGBA8;
        for (unsigned i = 0; i < 4; i++) image->components[i] = 8;
        return 1;
    }
    glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &type);
    if (type == GL_NONE) return 0;
    glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &name);
    const GLenum sizes[] = {GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE, GL_FRAMEBUFFER_ATTACHMENT_GREEN_SIZE,
        GL_FRAMEBUFFER_ATTACHMENT_BLUE_SIZE, GL_FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE};
    for (unsigned i = 0; i < 4; i++) glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, sizes[i], &image->components[i]);
    if (type == GL_RENDERBUFFER) {
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &bound);
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)name);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &image->width);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &image->height);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &image->format);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_SAMPLES, &image->samples);
        glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)bound);
    } else {
        GLint level = 0, face = 0;
        glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL, &level);
        glGetFramebufferAttachmentParameteriv(target, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE, &face);
        GLenum texture_target = face ? GL_TEXTURE_CUBE_MAP : GL_TEXTURE_2D;
        glGetIntegerv(face ? GL_TEXTURE_BINDING_CUBE_MAP : GL_TEXTURE_BINDING_2D, &bound);
        glBindTexture(texture_target, (GLuint)name);
        GLenum face_target = face ? (GLenum)face : GL_TEXTURE_2D;
        glGetTexLevelParameteriv(face_target, level, GL_TEXTURE_WIDTH, &image->width);
        glGetTexLevelParameteriv(face_target, level, GL_TEXTURE_HEIGHT, &image->height);
        glGetTexLevelParameteriv(face_target, level, GL_TEXTURE_INTERNAL_FORMAT, &image->format);
        glBindTexture(texture_target, (GLuint)bound);
    }
    return 1;
}

static int resolve_multisample(struct brighton_extra_state *state) {
    if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE ||
        glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return ios_error(state, GL_INVALID_FRAMEBUFFER_OPERATION);
    struct resolve_image source = {0}, destination = {0};
    if (!resolve_image(GL_READ_FRAMEBUFFER, &source) || !resolve_image(GL_DRAW_FRAMEBUFFER, &destination) ||
        !source.samples || destination.samples || source.width != destination.width || source.height != destination.height)
        return ios_error(state, GL_INVALID_OPERATION);
    for (unsigned i = 0; i < 4; i++) if (destination.components[i] && !source.components[i]) return ios_error(state, GL_INVALID_OPERATION);
    if (source.format == destination.format) {
        glBlitFramebuffer(0, 0, source.width, source.height, 0, 0, source.width, source.height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        return 0;
    }
    /* ES3 requires identical resolve formats, APPLE permits dropping components and changing precision */
    GLint read = 0, draw = 0, renderbuffer = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &draw);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &renderbuffer);
    GLuint framebuffer = 0, storage = 0;
    glGenFramebuffers(1, &framebuffer);
    glGenRenderbuffers(1, &storage);
    glBindRenderbuffer(GL_RENDERBUFFER, storage);
    glRenderbufferStorage(GL_RENDERBUFFER, (GLenum)source.format, source.width, source.height);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, framebuffer);
    glFramebufferRenderbuffer(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, storage);
    int result = 0;
    if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) result = BRIGHTON_GL_GPU;
    else {
        glBlitFramebuffer(0, 0, source.width, source.height, 0, 0, source.width, source.height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, framebuffer);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)draw);
        glBlitFramebuffer(0, 0, source.width, source.height, 0, 0, source.width, source.height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)read);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)draw);
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)renderbuffer);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteRenderbuffers(1, &storage);
    return result;
}

int brighton_ios_gl_extra(uint32_t slot, const uint32_t *words, size_t count, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state, GLuint default_framebuffer, uint32_t *output) {
    if (slot >= 634 && slot <= 641) return query_call(slot, words, count, memory, owner, state, output);
    switch (slot) {
    case 463: case 464:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        return fence_names(words, memory, owner, state, slot == 463);
    case 465: {
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        if (!live(state->fences, words[0])) return ios_error(state, GL_INVALID_OPERATION);
        EGLSyncKHR sync = create_sync(state->display, EGL_SYNC_FENCE_KHR, NULL);
        if (sync == EGL_NO_SYNC_KHR) return BRIGHTON_GL_EGL;
        EGLSyncKHR old = state->fence_syncs[words[0] - 1];
        state->fence_syncs[words[0] - 1] = sync;
        if (old != EGL_NO_SYNC_KHR && !destroy_sync(state->display, old)) return BRIGHTON_GL_EGL;
        return 0;
    }
    case 466:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        *output = live(state->fences, words[0]);
        return 0;
    case 467: case 468:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        return fence_test(state, words[0], slot == 468, output);
    case 469: case 470: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        if (words[0] == APPLE_FENCE) return fence_test(state, words[1], slot == 470, output);
        /* scalar_call answers the texture form of glFinishObjectAPPLE before this */
        if (slot == 470) return BRIGHTON_GL_UNSUPPORTED;
        if (words[0] != GL_TEXTURE) return ios_error(state, GL_INVALID_ENUM);
        if (words[1] && !glIsTexture(words[1])) return ios_error(state, GL_INVALID_VALUE);
        /* ES2 cannot track a texture's last use, test completion of the current queue */
        EGLSyncKHR sync = create_sync(state->display, EGL_SYNC_FENCE_KHR, NULL);
        if (sync == EGL_NO_SYNC_KHR) return BRIGHTON_GL_EGL;
        EGLint result = client_wait(state->display, sync, EGL_SYNC_FLUSH_COMMANDS_BIT_KHR, 0);
        if (!destroy_sync(state->display, sync)) return BRIGHTON_GL_EGL;
        if (result != EGL_CONDITION_SATISFIED_KHR && result != EGL_TIMEOUT_EXPIRED_KHR) return BRIGHTON_GL_EGL;
        *output = result == EGL_CONDITION_SATISFIED_KHR;
        return 0;
    }
    case 905: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        if (words[0] != APPLE_SYNC_GPU_COMMANDS_COMPLETE) return ios_error(state, GL_INVALID_ENUM);
        if (words[1]) return ios_error(state, GL_INVALID_VALUE);
        struct brighton_sync_entry *entry = sync_entry(state, 0);
        if (!entry || next_sync == UINT32_MAX) return BRIGHTON_GL_CAPACITY;
        EGLSyncKHR sync = create_sync(state->display, EGL_SYNC_FENCE_KHR, NULL);
        if (sync == EGL_NO_SYNC_KHR) return BRIGHTON_GL_EGL;
        entry->sync = sync;
        entry->handle = ++next_sync;
        *output = entry->handle;
        return 0;
    }
    case 906:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        *output = words[0] && sync_entry(state, words[0]) != NULL;
        return 0;
    case 907: {
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        if (!words[0]) return 0;
        struct brighton_sync_entry *entry = sync_entry(state, words[0]);
        if (!entry) return ios_error(state, GL_INVALID_VALUE);
        if (!destroy_sync(state->display, entry->sync)) return BRIGHTON_GL_EGL;
        free(entry->label);
        memset(entry, 0, sizeof(*entry));
        return 0;
    }
    case 908: case 909: {
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        if (slot == 908) *output = APPLE_WAIT_FAILED;
        struct brighton_sync_entry *entry = words[0] ? sync_entry(state, words[0]) : NULL;
        uint64_t timeout = (uint64_t)words[2] | (uint64_t)words[3] << 32;
        if (!entry || (slot == 908 ? words[1] & ~1u : words[1] || timeout != UINT64_MAX)) return ios_error(state, GL_INVALID_VALUE);
        if (slot == 909) return server_wait(state->display, entry->sync, 0) ? 0 : BRIGHTON_GL_EGL;
        EGLint result = client_wait(state->display, entry->sync, 0, 0);
        if (result == EGL_CONDITION_SATISFIED_KHR) { *output = APPLE_ALREADY_SIGNALED; return 0; }
        if (result != EGL_TIMEOUT_EXPIRED_KHR) return BRIGHTON_GL_EGL;
        result = client_wait(state->display, entry->sync, words[1] ? EGL_SYNC_FLUSH_COMMANDS_BIT_KHR : 0, timeout);
        if (result != EGL_CONDITION_SATISFIED_KHR && result != EGL_TIMEOUT_EXPIRED_KHR) return BRIGHTON_GL_EGL;
        *output = result == EGL_CONDITION_SATISFIED_KHR ? APPLE_CONDITION_SATISFIED : APPLE_TIMEOUT_EXPIRED;
        return 0;
    }
    case 911:
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        return sync_values(words, memory, owner, state);
    case 756:
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        glRenderbufferStorageMultisample(words[0], (GLsizei)words[1], words[2], (GLsizei)words[3], (GLsizei)words[4]);
        return 0;
    case 904:
        if (count) return BRIGHTON_GL_ARGUMENT;
        return resolve_multisample(state);
    case 901: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if ((int32_t)words[1] < 0) return ios_error(state, GL_INVALID_VALUE);
        if (words[1] > 8) return BRIGHTON_GL_ARGUMENT;
        if (!state->discard_framebuffer) return BRIGHTON_GL_UNSUPPORTED;
        if (words[0] != GL_FRAMEBUFFER && words[0] != GL_DRAW_FRAMEBUFFER && words[0] != GL_READ_FRAMEBUFFER) return ios_error(state, GL_INVALID_ENUM);
        uint32_t attachments[8];
        int result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[2], attachments, words[1] * 4);
        if (result) return result;
        GLint bound = 0;
        glGetIntegerv(words[0] == GL_READ_FRAMEBUFFER ? GL_READ_FRAMEBUFFER_BINDING : GL_DRAW_FRAMEBUFFER_BINDING, &bound);
        int ios_default = !bound || (default_framebuffer && (GLuint)bound == default_framebuffer);
        for (uint32_t i = 0; i < words[1]; i++) {
            uint32_t attachment = attachments[i];
            if (ios_default) {
                if (attachment != GL_COLOR_EXT && attachment != GL_DEPTH_EXT && attachment != GL_STENCIL_EXT) return ios_error(state, GL_INVALID_ENUM);
                /* ios framebuffer zero may be a context-local host FBO */
                if (bound) attachments[i] = attachment == GL_COLOR_EXT ? GL_COLOR_ATTACHMENT0 : attachment == GL_DEPTH_EXT ? GL_DEPTH_ATTACHMENT : GL_STENCIL_ATTACHMENT;
            } else if (attachment != GL_COLOR_ATTACHMENT0 && attachment != GL_DEPTH_ATTACHMENT && attachment != GL_STENCIL_ATTACHMENT)
                return ios_error(state, GL_INVALID_ENUM);
        }
        glInvalidateFramebuffer(words[0], (GLsizei)words[1], attachments);
        return 0;
    }
    case 806: case 807:
        if (count != (slot == 806 ? 4u : 5u)) return BRIGHTON_GL_ARGUMENT;
        return debug_label(slot, words, memory, owner, state);
    case 808: case 809: {
        if (count != 2 || words[0] > MARKER_LIMIT) return BRIGHTON_GL_ARGUMENT;
        if (!state->insert_marker) return BRIGHTON_GL_UNSUPPORTED;
        char marker[MARKER_LIMIT + 1] = {0};
        uint32_t length = words[1] ? words[0] : 0;
        int result = 0;
        if (words[1] && length) result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[1], marker, length);
        else if (words[1]) {
            while (length < MARKER_LIMIT) {
                if ((uint64_t)words[1] + length > UINT32_MAX) return BRIGHTON_GL_ARGUMENT;
                result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[1] + length, marker + length, 1);
                if (result || !marker[length]) break;
                length++;
            }
            if (!result && length == MARKER_LIMIT) return BRIGHTON_GL_CAPACITY;
        }
        if (result) return result;
        if (length >= state->marker_length) return BRIGHTON_GL_CAPACITY;
        if (slot == 808) state->insert_marker(GL_DEBUG_SOURCE_APPLICATION_KHR, GL_DEBUG_TYPE_MARKER_KHR, 0,
            GL_DEBUG_SEVERITY_NOTIFICATION_KHR, (GLsizei)length, marker);
        else {
            if (state->marker_depth == state->marker_limit) return BRIGHTON_GL_CAPACITY;
            state->push_marker(GL_DEBUG_SOURCE_APPLICATION_KHR, 0, (GLsizei)length, marker);
            state->marker_depth++;
        }
        return 0;
    }
    case 810:
        if (count) return BRIGHTON_GL_ARGUMENT;
        if (!state->pop_marker) return BRIGHTON_GL_UNSUPPORTED;
        /* EXT_debug_marker ignores an empty stack, KHR_debug would raise a stack underflow */
        if (state->marker_depth) { state->pop_marker(); state->marker_depth--; }
        return 0;
    case 689:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if (words[1] != GL_PROGRAM_SEPARABLE_EXT) return ios_error(state, GL_INVALID_ENUM);
        glProgramParameteri(words[0], words[1], (GLint)words[2]);
        return 0;
    case 913:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        return copy_texture_levels(words, state);
    case 912: {
        /* glTexStorage2D is core in ES 3.0, so the host needs no GL_EXT_texture_storage for it */
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        struct brighton_storage_format storage;
        if ((words[0] != GL_TEXTURE_2D && words[0] != GL_TEXTURE_CUBE_MAP) || brighton_storage_format(words[2], &storage) != BRIGHTON_PIXEL_OK) {
            state->error = GL_INVALID_ENUM;
            return 0;
        }
        GLint bound = 0, immutable = 0;
        glGetIntegerv(words[0] == GL_TEXTURE_2D ? GL_TEXTURE_BINDING_2D : GL_TEXTURE_BINDING_CUBE_MAP, &bound);
        if (bound) glGetTexParameteriv(words[0], GL_TEXTURE_IMMUTABLE_FORMAT, &immutable);
        struct storage_texture *record = NULL;
        if (bound && !immutable && state->copy_image) {
            record = storage_texture(state, (GLuint)bound, 1);
            if (!record) return BRIGHTON_GL_CAPACITY;
        }
        glTexStorage2D(words[0], (GLsizei)words[1], storage.internal_format, (GLsizei)words[3], (GLsizei)words[4]);
        /* an immutable texture keeps its storage and its swizzle, the host reports the second call itself */
        if (bound && !immutable) {
            GLint allocated = 0;
            glGetTexParameteriv(words[0], GL_TEXTURE_IMMUTABLE_FORMAT, &allocated);
            if (allocated) {
                if (record) *record = (struct storage_texture){(GLuint)bound, words[0], words[2], words[3], words[4], words[1]};
                brighton_gl_texture_swizzle(words[0], storage.swizzle);
            }
        }
        return 0;
    }
    default:
        return BRIGHTON_GL_UNSUPPORTED;
    }
}
