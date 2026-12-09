#include "brighton_ios_gl_transfer.h"
#include "brighton_ios_gl_fixed.h"
#include "brighton_ios_gl_format.h"
#include "brighton_pvrtc.h"
#include "brighton_stats.h"
#include "brighton_ios_gl_log.h"
#include <GLES3/gl31.h>
#include <EGL/egl.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define TRANSFER_LIMIT (8u * 1024u * 1024u)
#define SOURCE_LIMIT (1024u * 1024u)
#define OBJECT_LIMIT 4096u

#if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error ios GL array transfers require a little endian host
#endif

static uint32_t component_bytes(GLenum type) {
    switch (type) {
    case GL_BYTE: case GL_UNSIGNED_BYTE: return 1;
    case GL_SHORT: case GL_UNSIGNED_SHORT: return 2;
    case GL_FLOAT: case GL_FIXED: return 4;
    default: return 0;
    }
}

static uint64_t vertex_generation = 1;

/* calls that cannot touch an attribute array, a vertex array object or the size of a buffer. an unknown slot is
   not listed, it invalidates: skipping the check for it would let a draw read past a shrunk buffer */
static int keeps_vertex_state(uint32_t slot) {
    switch (slot) {
    case 5: case 7: case 10: case 12: case 49: case 57: case 60: case 61: case 63: case 65: case 67: case 72:
    case 89: case 90: case 95: case 155: case 195: case 201: case 251: case 254: case 256: case 335: case 336:
    case 337: case 338: case 342: case 458: case 586: case 600: case 661: case 666: case 672: case 677: case 681:
    case 847: return 1;
    default: return slot >= 602 && slot <= 620;
    }
}

/* GL_MAX_VERTEX_ATTRIBS of the host, the same for every context */
static uint32_t host_attributes(void) {
    static GLint known;
    if (known < 1) glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &known);
    return known < 1 ? 0 : (uint32_t)known;
}

void brighton_gl_attrib_enable(struct brighton_client_arrays *arrays, uint32_t index, int enabled) {
    /* the host refuses an index it does not have and changes nothing. more than 64 attributes have no bit each,
       validate_vertices refuses every draw of such a host */
    if (index >= host_attributes() || index >= 64) return;
    if (enabled) arrays->attrib_enabled |= UINT64_C(1) << index;
    else arrays->attrib_enabled &= ~(UINT64_C(1) << index);
}

void brighton_gl_vertex_note(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count) {
    if ((slot == 512 || slot == 513) && count == 1) brighton_gl_attrib_enable(arrays, words[0], slot == 512);
    if (!keeps_vertex_state(slot)) vertex_generation++;
}

static int attrib_enabled(const struct brighton_client_arrays *arrays, uint32_t index) {
    return (arrays->attrib_enabled >> index) & 1;
}

static uint32_t buffer_size(struct brighton_client_arrays *arrays, GLuint buffer);

/* every enabled buffer attribute must stay inside its buffer for vertices first..last. the answer comes from the
   attribute records and the buffer sizes the driver keeps, and is kept until a call that can change either */
static int validate_vertices(struct brighton_client_arrays *arrays, uint32_t first, uint32_t count) {
    if (first > INT32_MAX || count > INT32_MAX || (uint64_t)first + count > INT32_MAX) return BRIGHTON_GL_ARGUMENT;
    if (!count) return 0;
    const uint32_t last = first + count - 1;
    if (arrays->vertex_generation == vertex_generation && last <= arrays->vertex_last) return 0;
    if (host_attributes() > 64) return BRIGHTON_GL_UNSUPPORTED;
    /* a client array was pointed at for exactly this draw */
    const uint64_t enabled = arrays->attrib_enabled & ~(uint64_t)arrays->attrib_streamed;
    /* no pointer call reaches an attribute past the records, the host array of one has no buffer */
    if (enabled >> BRIGHTON_CLIENT_ATTRIBS) return BRIGHTON_GL_UNSUPPORTED;
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) {
        if (!((enabled >> i) & 1)) continue;
        const struct brighton_client_array *array = &arrays->attrib[i];
        if (!array->buffer) return BRIGHTON_GL_UNSUPPORTED;
        const uint32_t width = component_bytes(array->type) * array->size;
        const uint64_t step = array->stride ? array->stride : width;
        const uint64_t span = (uint64_t)last * step + width;
        const uint64_t capacity = buffer_size(arrays, array->buffer);
        if (array->pointer > capacity || span > capacity - array->pointer) return BRIGHTON_GL_ARGUMENT;
    }
    if (arrays->vertex_generation != vertex_generation) arrays->vertex_last = 0;
    arrays->vertex_generation = vertex_generation;
    if (last > arrays->vertex_last) arrays->vertex_last = last;
    return 0;
}

static int transfer(brighton_gl_memory memory, void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count);

static uint8_t *scratch(uint8_t **buffer, uint32_t *capacity, uint32_t bytes) {
    if (bytes > TRANSFER_LIMIT) return NULL;
    if (bytes > *capacity) {
        uint32_t size = 4096;
        while (size < bytes) size <<= 1;
        uint8_t *grown = realloc(*buffer, size);
        if (!grown) return NULL;
        *buffer = grown;
        *capacity = size;
        if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_CLIENT_SCRATCH_GROWS, 1);
    }
    return *buffer;
}

static const void *read_span(brighton_gl_memory memory, void *owner, uint32_t address, uint32_t bytes) {
    const void *host = NULL;
    if (!bytes || !memory || !address || (uint64_t)address + bytes > UINT64_C(0x100000000)) return NULL;
    if (memory(owner, BRIGHTON_GL_READ_SPAN, address, &host, bytes) != 0) return NULL;
    return host;
}

/* the default vertex array takes client pointers, any other one needs buffers */
static int client_pointers_allowed(const struct brighton_client_arrays *arrays) {
    return arrays->vao == 0;
}

/* points every enabled client array at ios memory and lets the host driver read it inside the draw call. a write into
   a host buffer that the gpu still reads cost 60 us for vertices and 240 us for indices on adreno 830 (the driver
   copies the whole store, 4 kib or 256 kib alike scaled that cost), a client pointer 1.5 us. an array that read_span
   cannot map in place is copied into the scratch buffer, which the draw call consumes before the next one reuses it.
   the array buffer binding is cleared for glVertexAttribPointer and put back */
static int point_client_arrays(struct brighton_client_arrays *arrays, brighton_gl_memory memory, void *owner,
    uint64_t first, uint64_t last, GLint *previous) {
    const void *mapped[BRIGHTON_CLIENT_ATTRIBS] = {0};
    uint64_t start[BRIGHTON_CLIENT_ATTRIBS] = {0}, lower[BRIGHTON_CLIENT_ATTRIBS] = {0}, span[BRIGHTON_CLIENT_ATTRIBS] = {0}, total = 0;
    uint16_t used = 0, copied = 0;
    arrays->attrib_streamed = 0;
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) {
        const struct brighton_client_array *array = &arrays->attrib[i];
        if (!array->active || !attrib_enabled(arrays, i)) continue;
        uint32_t width = component_bytes(array->type) * array->size;
        uint64_t step = array->stride ? array->stride : width;
        lower[i] = first * step;
        span[i] = last * step + width - lower[i];
        if (last * step + width > TRANSFER_LIMIT || (uint64_t)array->pointer + last * step + width > UINT64_C(0x100000000)) return BRIGHTON_GL_ARGUMENT;
        used |= (uint16_t)(1u << i);
        mapped[i] = read_span(memory, owner, array->pointer + (uint32_t)lower[i], (uint32_t)span[i]);
        if (mapped[i]) {
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_CLIENT_DIRECT_BYTES, span[i]);
            continue;
        }
        start[i] = (total + 3) & ~UINT64_C(3);
        total = start[i] + span[i];
        if (total > TRANSFER_LIMIT) return BRIGHTON_GL_ARGUMENT;
        copied |= (uint16_t)(1u << i);
    }
    if (!used) return 0;
    uint8_t *data = copied ? scratch(&arrays->vertex_scratch, &arrays->vertex_scratch_capacity, (uint32_t)total) : NULL;
    if (copied && !data) return BRIGHTON_GL_CAPACITY;
    uint64_t started = copied && brighton_stats_on() ? brighton_stats_now() : 0;
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) if (copied & (1u << i)) {
        int result = transfer(memory, owner, BRIGHTON_GL_READ, arrays->attrib[i].pointer + (uint32_t)lower[i], data + start[i], (uint32_t)span[i]);
        if (result) return result;
        mapped[i] = data + start[i];
        if (started) brighton_stats_add(BRIGHTON_STAT_CLIENT_COPY_BYTES, span[i]);
    }
    if (started) brighton_stats_add(BRIGHTON_STAT_CLIENT_COPY_NANOSECONDS, brighton_stats_now() - started);
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_CLIENT_POINTED_DRAWS, 1);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, previous);
    if (*previous) glBindBuffer(GL_ARRAY_BUFFER, 0);
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) if (used & (1u << i)) {
        const struct brighton_client_array *array = &arrays->attrib[i];
        /* the host reads vertices first..last only, vertex zero is that many strides before the mapped bytes */
        glVertexAttribPointer(i, array->size, array->type, array->normalized, (GLsizei)array->stride,
            (const void *)((uintptr_t)mapped[i] - (uintptr_t)lower[i]));
    }
    if (*previous) glBindBuffer(GL_ARRAY_BUFFER, (GLuint)*previous);
    arrays->attrib_streamed = used;
    return 0;
}

/* es 3.1 refuses a client pointer under a vertex array object, the ios (OES_vertex_array_object over es 2) allows one:
   those vertices are uploaded to a buffer for the draw. fresh storage with glBufferData costs about 10 us on adreno 830,
   a sub-upload into a bigger store 60 to 240 us because the driver copies the whole store while a draw still reads it */
static int upload_client_arrays(struct brighton_client_arrays *arrays, brighton_gl_memory memory, void *owner,
    uint64_t first, uint64_t last, GLint *previous) {
    uint64_t start[BRIGHTON_CLIENT_ATTRIBS] = {0}, lower[BRIGHTON_CLIENT_ATTRIBS] = {0}, span[BRIGHTON_CLIENT_ATTRIBS] = {0}, total = 0;
    uint16_t used = 0;
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) {
        const struct brighton_client_array *array = &arrays->attrib[i];
        if (!array->active || !attrib_enabled(arrays, i)) continue;
        uint32_t width = component_bytes(array->type) * array->size;
        uint64_t step = array->stride ? array->stride : width;
        lower[i] = first * step;
        span[i] = last * step + width - lower[i];
        start[i] = (total + 3) & ~UINT64_C(3);
        if (last * step + width > TRANSFER_LIMIT || start[i] + last * step + width > TRANSFER_LIMIT ||
            (uint64_t)array->pointer + last * step + width > UINT64_C(0x100000000)) return BRIGHTON_GL_ARGUMENT;
        total = start[i] + last * step + width;
        used |= (uint16_t)(1u << i);
    }
    if (!used) return 0;
    uint8_t *data = scratch(&arrays->vertex_scratch, &arrays->vertex_scratch_capacity, (uint32_t)total);
    if (!data) return BRIGHTON_GL_CAPACITY;
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) if (used & (1u << i)) {
        int result = transfer(memory, owner, BRIGHTON_GL_READ, arrays->attrib[i].pointer + (uint32_t)lower[i], data + start[i] + lower[i], (uint32_t)span[i]);
        if (result) return result;
    }
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_CLIENT_UPLOADED_DRAWS, 1);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, previous);
    if (!arrays->stream) glGenBuffers(1, &arrays->stream);
    glBindBuffer(GL_ARRAY_BUFFER, arrays->stream);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)total, data, GL_STREAM_DRAW);
    for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) if (used & (1u << i)) {
        const struct brighton_client_array *array = &arrays->attrib[i];
        glVertexAttribPointer(i, array->size, array->type, array->normalized, (GLsizei)array->stride, (const void *)(uintptr_t)start[i]);
    }
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)*previous);
    arrays->attrib_streamed = used;
    return 0;
}

/* the client arrays of a draw: pointed at in the default vertex array, uploaded under any other */
static int stream_client_arrays(struct brighton_client_arrays *arrays, brighton_gl_memory memory, void *owner,
    uint64_t first, uint64_t last, GLint *previous, int client) {
    arrays->attrib_streamed = 0;
    return client ? point_client_arrays(arrays, memory, owner, first, last, previous)
                  : upload_client_arrays(arrays, memory, owner, first, last, previous);
}

static int transfer(brighton_gl_memory memory, void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    if (!count) return 0;
    if (!memory || !address || (uint64_t)address + count > UINT64_C(0x100000000)) return BRIGHTON_GL_MEMORY;
    return memory(owner, access, address, bytes, count) == 0 ? 0 : BRIGHTON_GL_MEMORY;
}

int brighton_gl_transfer(brighton_gl_memory memory, void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    return transfer(memory, owner, access, address, bytes, count);
}

static int read_string(brighton_gl_memory memory, void *owner, uint32_t address, char *bytes, uint32_t capacity, uint32_t *length) {
    *length = 0;
    for (uint32_t i = 0; i < capacity; i++) {
        if ((uint64_t)address + i > UINT32_MAX) return BRIGHTON_GL_MEMORY;
        int result = transfer(memory, owner, BRIGHTON_GL_READ, address + i, bytes + i, 1);
        if (result) return result;
        if (!bytes[i]) { *length = i; return 0; }
    }
    return BRIGHTON_GL_CAPACITY;
}

static int shader_source(const uint32_t *words, brighton_gl_memory memory, void *owner, int create, uint32_t *output) {
    if (words[1] > 256) return BRIGHTON_GL_ARGUMENT;
    uint32_t count = words[1];
    uint32_t pointers[256] = {0};
    GLint lengths[256] = {0};
    const GLchar *strings[256] = {0};
    int result = transfer(memory, owner, BRIGHTON_GL_READ, words[2], pointers, count * 4);
    if (!result && !create && words[3]) result = transfer(memory, owner, BRIGHTON_GL_READ, words[3], lengths, count * 4);
    char *source = NULL;
    if (!result && count) {
        source = malloc(SOURCE_LIMIT);
        if (!source) result = BRIGHTON_GL_CAPACITY;
    }
    uint32_t used = 0;
    for (uint32_t i = 0; i < count && !result; i++) {
        strings[i] = source + used;
        if (!create && words[3] && lengths[i] >= 0) {
            uint32_t length = (uint32_t)lengths[i];
            if (length > SOURCE_LIMIT - used) result = BRIGHTON_GL_CAPACITY;
            else {
                result = transfer(memory, owner, BRIGHTON_GL_READ, pointers[i], source + used, length);
                used += length;
            }
        } else {
            uint32_t length = 0;
            result = read_string(memory, owner, pointers[i], source + used, SOURCE_LIMIT - used, &length);
            if (!result) { lengths[i] = (GLint)length; used += length + 1; }
        }
    }
    if (!result) {
        if (create) *output = glCreateShaderProgramv(words[0], (GLsizei)count, strings);
        else glShaderSource(words[0], (GLsizei)count, strings, lengths);
    }
    free(source);
    return result;
}

static int object_array(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner, GLuint default_framebuffer, struct brighton_extra_state *state) {
    if (words[0] > OBJECT_LIMIT) return BRIGHTON_GL_ARGUMENT;
    GLuint objects[OBJECT_LIMIT] = {0};
    uint32_t bytes = words[0] * 4;
    int generate = slot == 98 || slot == 644 || slot == 668 || slot == 674 || slot == 770 || slot == 816;
    int result = transfer(memory, owner, generate ? BRIGHTON_GL_CHECK_WRITE : BRIGHTON_GL_READ, words[1], generate ? NULL : objects, bytes);
    if (result) return result;
    GLsizei count = (GLsizei)words[0];
    if (slot == 769 || slot == 770) {
        PFNGLGENVERTEXARRAYSOESPROC gen = (PFNGLGENVERTEXARRAYSOESPROC)eglGetProcAddress("glGenVertexArraysOES");
        PFNGLDELETEVERTEXARRAYSOESPROC del = (PFNGLDELETEVERTEXARRAYSOESPROC)eglGetProcAddress("glDeleteVertexArraysOES");
        if (!gen || !del) return BRIGHTON_GL_UNSUPPORTED;
        if (slot == 769) del(count, objects);
        else {
            gen(count, objects);
            result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], objects, bytes);
            if (result) del(count, objects);
        }
        return result;
    }
    switch (slot) {
    case 98: glGenTextures(count, objects); break;
    case 59:
        glDeleteTextures(count, objects);
        brighton_gl_storage_deleted(state, objects, (uint32_t)count);
        break;
    case 644: glGenBuffers(count, objects); break;
    case 643: glDeleteBuffers(count, objects); break;
    case 668: glGenRenderbuffers(count, objects); break;
    case 667: glDeleteRenderbuffers(count, objects); break;
    case 674: glGenFramebuffers(count, objects); break;
    case 816: glGenProgramPipelines(count, objects); break;
    case 815: glDeleteProgramPipelines(count, objects); break;
    case 673: {
        GLint read = 0, draw = 0;
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &draw);
        glDeleteFramebuffers(count, objects);
        for (GLsizei i = 0; i < count && default_framebuffer; i++) if (objects[i]) {
            if ((GLuint)read == objects[i]) glBindFramebuffer(GL_READ_FRAMEBUFFER, default_framebuffer);
            if ((GLuint)draw == objects[i]) glBindFramebuffer(GL_DRAW_FRAMEBUFFER, default_framebuffer);
        }
        break;
    }
    default: return BRIGHTON_GL_UNSUPPORTED;
    }
    if (generate) {
        result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], objects, bytes);
        if (result) {
            switch (slot) {
            case 98: glDeleteTextures(count, objects); break;
            case 644: glDeleteBuffers(count, objects); break;
            case 668: glDeleteRenderbuffers(count, objects); break;
            case 674: glDeleteFramebuffers(count, objects); break;
            case 816: glDeleteProgramPipelines(count, objects); break;
            }
        }
    }
    return result;
}

static int uniform_array(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner, int direct, GLuint program) {
    uint32_t width = slot < 614 ? slot - 609 : slot < 618 ? slot - 613 : slot == 618 ? 4 : slot == 619 ? 9 : 16;
    if (words[1] > TRANSFER_LIMIT / (width * 4)) return BRIGHTON_GL_ARGUMENT;
    uint32_t size = words[1] * width * 4;
    /* a vector or one matrix, the uniform call of nearly every draw, needs no heap block */
    uint32_t local[16];
    void *data = size <= sizeof(local) ? local : malloc(size);
    if (!data) return BRIGHTON_GL_CAPACITY;
    int result = transfer(memory, owner, BRIGHTON_GL_READ, words[slot < 618 ? 2 : 3], data, size);
    if (!result && !direct) switch (slot) {
    case 610: glUniform1fv((GLint)words[0], (GLsizei)words[1], data); break;
    case 611: glUniform2fv((GLint)words[0], (GLsizei)words[1], data); break;
    case 612: glUniform3fv((GLint)words[0], (GLsizei)words[1], data); break;
    case 613: glUniform4fv((GLint)words[0], (GLsizei)words[1], data); break;
    case 614: glUniform1iv((GLint)words[0], (GLsizei)words[1], data); break;
    case 615: glUniform2iv((GLint)words[0], (GLsizei)words[1], data); break;
    case 616: glUniform3iv((GLint)words[0], (GLsizei)words[1], data); break;
    case 617: glUniform4iv((GLint)words[0], (GLsizei)words[1], data); break;
    case 618: glUniformMatrix2fv((GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    case 619: glUniformMatrix3fv((GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    case 620: glUniformMatrix4fv((GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    }
    else if (!result) switch (slot) {
    case 610: glProgramUniform1fv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 611: glProgramUniform2fv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 612: glProgramUniform3fv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 613: glProgramUniform4fv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 614: glProgramUniform1iv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 615: glProgramUniform2iv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 616: glProgramUniform3iv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 617: glProgramUniform4iv(program, (GLint)words[0], (GLsizei)words[1], data); break;
    case 618: glProgramUniformMatrix2fv(program, (GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    case 619: glProgramUniformMatrix3fv(program, (GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    case 620: glProgramUniformMatrix4fv(program, (GLint)words[0], (GLsizei)words[1], (GLboolean)words[2], data); break;
    }
    if (data != local) free(data);
    return result;
}

/* the ios rows sit ios_stride apart, the host gets them repacked at stride */
struct pixel_layout {
    uint32_t row, stride, span, ios_stride, ios_span;
    struct brighton_pixel_format fmt;
};

#define GL_PACK_ROW_BYTES_APPLE 0x8A15
#define GL_UNPACK_ROW_BYTES_APPLE 0x8A16
#define GL_UNPACK_CLIENT_STORAGE_APPLE 0x85B2
/* OES_texture_half_float names its type 0x8D61, ES3 core 0x140B */
#define GL_HALF_FLOAT_TYPE_OES 0x8D61

void brighton_gl_pixel_store_begin(int read, GLint alignment, GLint row_length, struct brighton_pixel_store *saved) {
    GLenum buffer = read ? GL_PIXEL_PACK_BUFFER : GL_PIXEL_UNPACK_BUFFER;
    glGetIntegerv(read ? GL_PACK_ALIGNMENT : GL_UNPACK_ALIGNMENT, &saved->alignment);
    glGetIntegerv(read ? GL_PACK_ROW_LENGTH : GL_UNPACK_ROW_LENGTH, &saved->row_length);
    glGetIntegerv(read ? GL_PACK_SKIP_ROWS : GL_UNPACK_SKIP_ROWS, &saved->skip_rows);
    glGetIntegerv(read ? GL_PACK_SKIP_PIXELS : GL_UNPACK_SKIP_PIXELS, &saved->skip_pixels);
    glGetIntegerv(read ? GL_PIXEL_PACK_BUFFER_BINDING : GL_PIXEL_UNPACK_BUFFER_BINDING, &saved->buffer);
    glBindBuffer(buffer, 0);
    glPixelStorei(read ? GL_PACK_ALIGNMENT : GL_UNPACK_ALIGNMENT, alignment ? alignment : saved->alignment);
    glPixelStorei(read ? GL_PACK_ROW_LENGTH : GL_UNPACK_ROW_LENGTH, row_length);
    glPixelStorei(read ? GL_PACK_SKIP_ROWS : GL_UNPACK_SKIP_ROWS, 0);
    glPixelStorei(read ? GL_PACK_SKIP_PIXELS : GL_UNPACK_SKIP_PIXELS, 0);
}

void brighton_gl_pixel_store_end(int read, const struct brighton_pixel_store *saved) {
    glPixelStorei(read ? GL_PACK_ALIGNMENT : GL_UNPACK_ALIGNMENT, saved->alignment);
    glPixelStorei(read ? GL_PACK_ROW_LENGTH : GL_UNPACK_ROW_LENGTH, saved->row_length);
    glPixelStorei(read ? GL_PACK_SKIP_ROWS : GL_UNPACK_SKIP_ROWS, saved->skip_rows);
    glPixelStorei(read ? GL_PACK_SKIP_PIXELS : GL_UNPACK_SKIP_PIXELS, saved->skip_pixels);
    glBindBuffer(read ? GL_PIXEL_PACK_BUFFER : GL_PIXEL_UNPACK_BUFFER, (GLuint)saved->buffer);
}

static int pixel_layout(uint32_t width, uint32_t height, GLenum format, GLenum type, GLenum alignment_name,
    uint32_t row_bytes, struct pixel_layout *layout) {
    memset(layout, 0, sizeof(*layout));
    if (width > INT32_MAX || height > INT32_MAX) return BRIGHTON_GL_ARGUMENT;
    if (brighton_pixel_format(format, type, &layout->fmt) != BRIGHTON_PIXEL_OK) return BRIGHTON_GL_UNSUPPORTED;
    /* a 422 pair shares its chroma, so an odd width has no second luma to take it from */
    if (layout->fmt.convert >= BRIGHTON_PIXEL_UYVY && (width & 1)) return BRIGHTON_GL_ARGUMENT;
    const uint32_t pixel = layout->fmt.ios_pixel;
    GLint alignment = 0;
    glGetIntegerv(alignment_name, &alignment);
    if (alignment != 1 && alignment != 2 && alignment != 4 && alignment != 8) return BRIGHTON_GL_GPU;
    uint64_t row = (uint64_t)width * pixel;
    uint64_t stride = (row + (uint32_t)alignment - 1) & ~((uint64_t)alignment - 1);
    uint64_t span = height && width ? (height - 1) * stride + row : 0;
    if (span > TRANSFER_LIMIT || row > UINT32_MAX || stride > UINT32_MAX) return BRIGHTON_GL_CAPACITY;
    layout->row = (uint32_t)row;
    layout->stride = (uint32_t)stride;
    layout->span = (uint32_t)span;
    uint64_t ios_stride = row_bytes >= row ? row_bytes : stride;
    uint64_t ios_span = height && width ? (height - 1) * ios_stride + row : 0;
    if (ios_span > TRANSFER_LIMIT || ios_stride > UINT32_MAX) return BRIGHTON_GL_CAPACITY;
    layout->ios_stride = (uint32_t)ios_stride;
    layout->ios_span = (uint32_t)ios_span;
    return 0;
}

static void swap_bgra(uint8_t *data, uint32_t height, const struct pixel_layout *layout) {
    if (!layout->span) return;
    for (uint32_t y = 0; y < height; y++) {
        uint8_t *row = data + y * layout->stride;
        for (uint32_t x = 0; x < layout->row; x += 4) {
            uint8_t blue = row[x];
            row[x] = row[x + 2];
            row[x + 2] = blue;
        }
    }
}

static int pixel_rows(brighton_gl_memory memory, void *owner, uint32_t access, uint32_t address,
    void *data, uint32_t height, const struct pixel_layout *layout) {
    if (!layout->span) return 0;
    if (!address || (uint64_t)address + layout->ios_span > UINT64_C(0x100000000)) return BRIGHTON_GL_MEMORY;
    for (uint32_t y = 0; y < height; y++) {
        int result = transfer(memory, owner, access, address + y * layout->ios_stride, data ? (uint8_t *)data + y * layout->stride : NULL, layout->row);
        if (result) return result;
    }
    return 0;
}

/* sampler swizzle of a texture the host holds in red or red/green, see BRIGHTON_SWIZZLE_*. glTexImage2D of level zero
   sets it every time: a texture that is respecified as rgba must not keep the swizzle of its luminance life */
void brighton_gl_texture_swizzle(GLenum target, unsigned kind) {
    static const GLint masks[4][4] = {
        {GL_RED, GL_GREEN, GL_BLUE, GL_ALPHA},
        {GL_RED, GL_RED, GL_RED, GL_ONE},
        {GL_ZERO, GL_ZERO, GL_ZERO, GL_RED},
        {GL_RED, GL_RED, GL_RED, GL_GREEN},
    };
    if (kind > 3) kind = 0;
    const GLenum bound = target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z ? GL_TEXTURE_CUBE_MAP : target;
    glTexParameteri(bound, GL_TEXTURE_SWIZZLE_R, masks[kind][0]);
    glTexParameteri(bound, GL_TEXTURE_SWIZZLE_G, masks[kind][1]);
    glTexParameteri(bound, GL_TEXTURE_SWIZZLE_B, masks[kind][2]);
    glTexParameteri(bound, GL_TEXTURE_SWIZZLE_A, masks[kind][3]);
}

static int texture_pixels(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner, struct brighton_client_arrays *arrays) {
    int read = slot == 237, image = slot == 301;
    uint32_t width = words[read ? 2 : image ? 3 : 4], height = words[read ? 3 : image ? 4 : 5];
    GLenum format = words[read ? 4 : 6], type = words[read ? 5 : 7];
    uint32_t address = words[read ? 6 : 8];
    struct pixel_layout layout;
    int result = pixel_layout(width, height, format, type, read ? GL_PACK_ALIGNMENT : GL_UNPACK_ALIGNMENT,
        read ? arrays->pack_row_bytes : arrays->unpack_row_bytes, &layout);
    if (result) return result;
    struct brighton_pixel_format *fmt = &layout.fmt;
    const int decoded = fmt->convert >= BRIGHTON_PIXEL_UYVY;
    if (read && glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        arrays->extra.error = GL_INVALID_FRAMEBUFFER_OPERATION;
        return 0;
    }
    /* ES2 guarantees RGBA bytes and the framebuffer's implementation pair */
    const GLenum read_type = type == GL_HALF_FLOAT_TYPE_OES ? GL_HALF_FLOAT : type;
    if (read && (decoded || !(type == GL_UNSIGNED_BYTE && (format == GL_RGBA || format == GL_BGRA_EXT)))) {
        GLint read_format = 0, read_pair_type = 0;
        glGetIntegerv(GL_IMPLEMENTATION_COLOR_READ_FORMAT, &read_format);
        glGetIntegerv(GL_IMPLEMENTATION_COLOR_READ_TYPE, &read_pair_type);
        GLint framebuffer = 0, component = GL_UNSIGNED_NORMALIZED;
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &framebuffer);
        if (framebuffer && format == GL_RGBA && read_type == GL_FLOAT)
            glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE, &component);
        /* EXT_color_buffer_half_float requires RGBA/FLOAT reads even when the preferred pair is half float */
        int floating = format == GL_RGBA && read_type == GL_FLOAT && component == GL_FLOAT;
        if (decoded || (!floating && (format != (GLenum)read_format || read_type != (GLenum)read_pair_type))) return BRIGHTON_GL_UNSUPPORTED;
    }
    if (image && (words[5] != 0 || !brighton_pixel_internal_ok(words[2], format))) return BRIGHTON_GL_ARGUMENT;
    if (!read && !image && brighton_pixel_level_dependent(fmt)) {
        GLint stored = 0;
        glGetTexLevelParameteriv(words[0], (GLint)words[1], GL_TEXTURE_INTERNAL_FORMAT, &stored);
        brighton_pixel_for_level(fmt, (uint32_t)stored);
    }
    if (read || address || !image) {
        result = read ? pixel_rows(memory, owner, BRIGHTON_GL_CHECK_WRITE, address, NULL, height, &layout) :
            transfer(memory, owner, BRIGHTON_GL_CHECK_READ, address, NULL, layout.ios_span);
        if (result) return result;
    }
    uint8_t *data = layout.span && (read || address) ? calloc(1, layout.span) : NULL;
    if (layout.span && (read || address) && !data) return BRIGHTON_GL_CAPACITY;
    uint8_t *rgba = NULL;
    if (decoded && data) {
        rgba = malloc((size_t)width * height * 4);
        if (!rgba) result = BRIGHTON_GL_CAPACITY;
    }
    const int bgra = fmt->convert == BRIGHTON_PIXEL_BGRA;
    if (!result && !read && address) {
        result = pixel_rows(memory, owner, BRIGHTON_GL_READ, address, data, height, &layout);
        if (!result && bgra) swap_bgra(data, height, &layout);
        if (!result && decoded) for (uint32_t y = 0; y < height; y++)
            brighton_pixel_yuv_row(fmt->convert, data + (size_t)y * layout.stride, width, rgba + (size_t)y * width * 4);
    }
    if (!result) {
        struct brighton_pixel_store saved;
        /* the staging buffer uses the checked guest layout, without host offsets or buffer bindings */
        brighton_gl_pixel_store_begin(read, decoded ? 4 : 0, 0, &saved);
        if (read) {
            glReadPixels((GLint)words[0], (GLint)words[1], (GLsizei)width, (GLsizei)height, bgra ? GL_RGBA : format, read_type, data);
            arrays->extra.error = glGetError();
            if (!arrays->extra.error) {
                if (bgra) swap_bgra(data, height, &layout);
                result = pixel_rows(memory, owner, BRIGHTON_GL_WRITE, address, data, height, &layout);
            }
        } else {
            const void *pixels = decoded ? (const void *)rgba : (const void *)data;
            if (image) {
                glTexImage2D(words[0], (GLint)words[1], (GLint)fmt->internal_format, (GLsizei)width,
                    (GLsizei)height, (GLint)words[5], fmt->format, fmt->type, pixels);
                if (words[1] == 0) brighton_gl_texture_swizzle(words[0], fmt->swizzle);
            } else glTexSubImage2D(words[0], (GLint)words[1], (GLint)words[2], (GLint)words[3], (GLsizei)width,
                (GLsizei)height, fmt->format, fmt->type, pixels);
        }
        brighton_gl_pixel_store_end(read, &saved);
    }
    free(rgba);
    free(data);
    return result;
}

static uint16_t texture_half(float value) {
    uint32_t bits;
    memcpy(&bits, &value, 4);
    uint32_t sign = (bits >> 16) & 0x8000, mantissa = bits & 0x7FFFFF, exponent = (bits >> 23) & 255;
    if (exponent == 255) return (uint16_t)(sign | 0x7C00 | (mantissa ? 0x200 : 0));
    int e = (int)exponent - 127 + 15;
    if (e >= 31) return (uint16_t)(sign | 0x7C00);
    if (e < -10) return (uint16_t)sign;
    if (e <= 0) {
        mantissa |= 0x800000;
        unsigned shift = (unsigned)(14 - e);
        uint32_t rounded = (mantissa + ((1u << (shift - 1)) - 1) + ((mantissa >> shift) & 1)) >> shift;
        return (uint16_t)(sign | rounded);
    }
    uint32_t rounded = mantissa + 0xFFF + ((mantissa >> 13) & 1);
    return (uint16_t)(sign | (((uint32_t)e << 10) + (rounded >> 13)));
}

static unsigned texture_unorm(float value, unsigned maximum) {
    if (!(value > 0)) return 0;
    return value >= 1 ? maximum : (unsigned)floorf(value * maximum + 0.5f);
}

static void texture_pack(uint8_t *destination, const float *source, GLenum format, GLenum type, const GLint *swizzle) {
    float rgba[4], components[4];
    for (unsigned c = 0; c < 4; c++) rgba[c] = swizzle[c] == GL_ZERO ? 0 : swizzle[c] == GL_ONE ? 1 : source[swizzle[c] - GL_RED];
    unsigned count = 4;
    memcpy(components, rgba, sizeof(rgba));
    switch (format) {
    case GL_ALPHA: components[0] = rgba[3]; count = 1; break;
    case GL_RED: case GL_LUMINANCE: count = 1; break;
    case GL_LUMINANCE_ALPHA: components[1] = rgba[3]; count = 2; break;
    case GL_RG: count = 2; break;
    case GL_RGB: count = 3; break;
    case GL_BGRA_EXT: components[0] = rgba[2]; components[2] = rgba[0]; break;
    default: break;
    }
    if (type == GL_FLOAT) memcpy(destination, components, count * 4);
    else if (type == GL_HALF_FLOAT_TYPE_OES) {
        for (unsigned c = 0; c < count; c++) { uint16_t half = texture_half(components[c]); memcpy(destination + c * 2, &half, 2); }
    } else if (type == GL_UNSIGNED_BYTE) {
        for (unsigned c = 0; c < count; c++) destination[c] = (uint8_t)texture_unorm(components[c], 255);
    } else {
        uint16_t packed;
        if (type == GL_UNSIGNED_SHORT_5_6_5) packed = (uint16_t)(texture_unorm(rgba[0], 31) << 11 | texture_unorm(rgba[1], 63) << 5 | texture_unorm(rgba[2], 31));
        else if (type == GL_UNSIGNED_SHORT_4_4_4_4) packed = (uint16_t)(texture_unorm(rgba[0], 15) << 12 | texture_unorm(rgba[1], 15) << 8 | texture_unorm(rgba[2], 15) << 4 | texture_unorm(rgba[3], 15));
        else packed = (uint16_t)(texture_unorm(rgba[0], 31) << 11 | texture_unorm(rgba[1], 31) << 6 | texture_unorm(rgba[2], 31) << 1 | texture_unorm(rgba[3], 1));
        memcpy(destination, &packed, 2);
    }
}

static int texture_fetch_program(struct brighton_extra_state *state, unsigned shape, int stencil) {
    unsigned index = shape + (stencil ? 3 : 0);
    if (state->texture_fetch[index]) return 0;
    const char *samplers[] = {"sampler2D", "samplerCube", "sampler3D"};
    const char *coordinates[] = {
        "textureLod(image,(vec2(x,row)+0.5)/size,0.0)",
        "textureLod(image,direction,0.0)",
        "textureLod(image,vec3((vec2(x,row)+0.5)/size,(float(layer)+0.5)/float(textureSize(image,0).z)),0.0)"
    };
    char source[2048];
    int length = snprintf(source,sizeof(source),
        "#version 310 es\nprecision highp float;precision highp int;\n"
        "layout(local_size_x=64)in;layout(std430,binding=0)writeonly buffer Output{vec4 pixels[];};\n"
        "uniform highp %s%s image;uniform int width,row,layer,face;uniform vec2 size;\n"
        "void main(){int x=int(gl_GlobalInvocationID.x);if(x>=width)return;\n"
        "vec2 uv=(vec2(x,row)+0.5)/size*2.0-1.0;vec3 direction;\n"
        "if(face==0)direction=vec3(1,-uv.y,-uv.x);else if(face==1)direction=vec3(-1,-uv.y,uv.x);\n"
        "else if(face==2)direction=vec3(uv.x,1,uv.y);else if(face==3)direction=vec3(uv.x,-1,-uv.y);\n"
        "else if(face==4)direction=vec3(uv.x,-uv.y,1);else direction=vec3(-uv.x,-uv.y,-1);\n"
        "pixels[x]=vec4(%s);}\n",stencil ? "u" : "",samplers[shape],coordinates[shape]);
    if (length < 0 || (size_t)length >= sizeof(source)) return BRIGHTON_GL_CAPACITY;
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER), program = 0;
    const char *text = source;
    GLint compiled = 0, linked = 0;
    glShaderSource(shader,1,&text,NULL);
    glCompileShader(shader);
    glGetShaderiv(shader,GL_COMPILE_STATUS,&compiled);
    if (compiled) {
        program = glCreateProgram();
        glAttachShader(program,shader);
        glLinkProgram(program);
        glGetProgramiv(program,GL_LINK_STATUS,&linked);
    }
    if (!linked) {
        char log[512] = {0};
        if (compiled) glGetProgramInfoLog(program,sizeof(log)-1,NULL,log);
        else glGetShaderInfoLog(shader,sizeof(log)-1,NULL,log);
        BRIGHTON_GL_LOG("texture read shader failed: %s",log);
    }
    glDeleteShader(shader);
    if (!linked) { if (program) glDeleteProgram(program); return BRIGHTON_GL_GPU; }
    state->texture_fetch[index] = program;
    return 0;
}

static void texture_pack_row(uint8_t *destination, const GLfloat *pixels, unsigned width,
    GLenum format, GLenum type, const struct pixel_layout *layout) {
    const GLint identity[] = {GL_RED,GL_GREEN,GL_BLUE,GL_ALPHA};
    if (layout->fmt.depth) {
        for (unsigned x = 0; x < width; x++) {
            if (type == GL_UNSIGNED_SHORT) {
                uint16_t value = (uint16_t)texture_unorm(pixels[x*4],65535);
                memcpy(destination+x*2,&value,2);
            } else {
                uint32_t value = texture_unorm(pixels[x*4],format == GL_DEPTH_STENCIL ? 0xFFFFFF : UINT32_MAX);
                if (format == GL_DEPTH_STENCIL) value <<= 8;
                memcpy(destination+x*4,&value,4);
            }
        }
    } else if (layout->fmt.convert >= BRIGHTON_PIXEL_UYVY) {
        for (unsigned x = 0; x < width; x += 2) {
            float y[2], cb = 0, cr = 0;
            for (unsigned i = 0; i < 2; i++) {
                const float *p = pixels+(x+i)*4;
                y[i] = 16+65.481f*p[0]+128.553f*p[1]+24.966f*p[2];
                cb += 128-37.797f*p[0]-74.203f*p[1]+112*p[2];
                cr += 128+112*p[0]-93.786f*p[1]-18.214f*p[2];
            }
            uint8_t pair[4] = {(uint8_t)texture_unorm(cb/510,255),(uint8_t)texture_unorm(y[0]/255,255),
                (uint8_t)texture_unorm(cr/510,255),(uint8_t)texture_unorm(y[1]/255,255)};
            if (layout->fmt.convert == BRIGHTON_PIXEL_YUYV) {
                uint8_t value = pair[0];pair[0]=pair[1];pair[1]=value;
                value=pair[2];pair[2]=pair[3];pair[3]=value;
            }
            memcpy(destination+x*2,pair,4);
        }
    } else for (unsigned x = 0; x < width; x++)
        texture_pack(destination+x*layout->fmt.ios_pixel,pixels+x*4,format,type,identity);
}

static int texture_compute_read(const uint32_t *words, struct brighton_extra_state *state,
    unsigned width, unsigned height, unsigned depth, const struct pixel_layout *layout, uint8_t *output) {
    int cube = words[0] >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && words[0] <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z;
    unsigned shape = cube ? 1 : words[0] == GL_TEXTURE_3D ? 2 : 0;
    GLenum target = cube ? GL_TEXTURE_CUBE_MAP : words[0];
    GLint depth_size = 0, stencil_size = 0, internal = 0;
    glGetTexLevelParameteriv(words[0],(GLint)words[1],GL_TEXTURE_DEPTH_SIZE,&depth_size);
    glGetTexLevelParameteriv(words[0],(GLint)words[1],GL_TEXTURE_STENCIL_SIZE,&stencil_size);
    glGetTexLevelParameteriv(words[0],(GLint)words[1],GL_TEXTURE_INTERNAL_FORMAT,&internal);
    if (layout->fmt.depth && (!depth_size || (words[2] == GL_DEPTH_STENCIL && !stencil_size))) {
        state->error = GL_INVALID_OPERATION;
        return 0;
    }
    int result = texture_fetch_program(state,shape,0);
    if (!result && words[2] == GL_DEPTH_STENCIL) result = texture_fetch_program(state,shape,1);
    if (result) return result;
    GLfloat *encoded = malloc((size_t)width*16);
    if (!encoded) return BRIGHTON_GL_CAPACITY;
    GLint program = 0, unit = 0, sampler = 0, buffer = 0, indexed = 0, base = 0, maximum = 0, mode = GL_DEPTH_COMPONENT;
    GLint64 start = 0, size = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM,&program);
    glGetIntegerv(GL_ACTIVE_TEXTURE,&unit);
    glGetIntegerv(GL_SAMPLER_BINDING,&sampler);
    glGetIntegerv(GL_SHADER_STORAGE_BUFFER_BINDING,&buffer);
    glGetIntegeri_v(GL_SHADER_STORAGE_BUFFER_BINDING,0,&indexed);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_START,0,&start);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_SIZE,0,&size);
    glGetTexParameteriv(target,GL_TEXTURE_BASE_LEVEL,&base);
    glGetTexParameteriv(target,GL_TEXTURE_MAX_LEVEL,&maximum);
    if (stencil_size) glGetTexParameteriv(target,GL_DEPTH_STENCIL_TEXTURE_MODE,&mode);
    if (!state->texture_fetch_sampler) {
        glGenSamplers(1,&state->texture_fetch_sampler);
        glSamplerParameteri(state->texture_fetch_sampler,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
        glSamplerParameteri(state->texture_fetch_sampler,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
    }
    glBindSampler((GLuint)(unit-GL_TEXTURE0),state->texture_fetch_sampler);
    glTexParameteri(target,GL_TEXTURE_BASE_LEVEL,(GLint)words[1]);
    glTexParameteri(target,GL_TEXTURE_MAX_LEVEL,(GLint)words[1]);
    if (!state->texture_fetch_buffer) glGenBuffers(1,&state->texture_fetch_buffer);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,state->texture_fetch_buffer);
    glBufferData(GL_SHADER_STORAGE_BUFFER,(GLsizeiptr)width*16,NULL,GL_STREAM_READ);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,state->texture_fetch_buffer);
    for (unsigned pass = 0; pass < (words[2] == GL_DEPTH_STENCIL ? 2u : 1u) && !result; pass++) {
        GLuint fetch = state->texture_fetch[shape+pass*3];
        if (stencil_size) glTexParameteri(target,GL_DEPTH_STENCIL_TEXTURE_MODE,pass ? GL_STENCIL_INDEX : GL_DEPTH_COMPONENT);
        glUseProgram(fetch);
        glUniform1i(glGetUniformLocation(fetch,"image"),unit-GL_TEXTURE0);
        glUniform1i(glGetUniformLocation(fetch,"width"),(GLint)width);
        glUniform1i(glGetUniformLocation(fetch,"face"),cube ? (GLint)(words[0]-GL_TEXTURE_CUBE_MAP_POSITIVE_X) : 0);
        glUniform2f(glGetUniformLocation(fetch,"size"),(GLfloat)width,(GLfloat)height);
        for (unsigned z = 0; z < depth && !result; z++) {
            glUniform1i(glGetUniformLocation(fetch,"layer"),(GLint)z);
            for (unsigned y = 0; y < height && !result; y++) {
                glUniform1i(glGetUniformLocation(fetch,"row"),(GLint)y);
                glDispatchCompute((width+63)/64,1,1);
                glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
                GLfloat *pixels = glMapBufferRange(GL_SHADER_STORAGE_BUFFER,0,(GLsizeiptr)width*16,GL_MAP_READ_BIT);
                if (!pixels) { result = BRIGHTON_GL_GPU; break; }
                uint8_t *destination = output+((size_t)z*height+y)*layout->ios_stride;
                if (pass) {
                    for (unsigned x = 0; x < width; x++) destination[x*4] = (uint8_t)pixels[x*4];
                } else {
                    const GLfloat *values = pixels;
                    if (internal == GL_SRGB8 || internal == GL_SRGB8_ALPHA8) {
                        memcpy(encoded,pixels,(size_t)width*16);
                        for (unsigned x = 0; x < width; x++) for (unsigned c = 0; c < 3; c++) {
                            float value = pixels[x*4+c];
                            encoded[x*4+c] = value <= 0.0031308f ? value*12.92f : 1.055f*powf(value,1/2.4f)-0.055f;
                        }
                        values = encoded;
                    }
                    texture_pack_row(destination,values,width,words[2],words[3],layout);
                }
                if (!glUnmapBuffer(GL_SHADER_STORAGE_BUFFER)) result = BRIGHTON_GL_GPU;
            }
        }
    }
    if (stencil_size) glTexParameteri(target,GL_DEPTH_STENCIL_TEXTURE_MODE,mode);
    glTexParameteri(target,GL_TEXTURE_BASE_LEVEL,base);
    glTexParameteri(target,GL_TEXTURE_MAX_LEVEL,maximum);
    glBindSampler((GLuint)(unit-GL_TEXTURE0),(GLuint)sampler);
    if (indexed && size > 0) glBindBufferRange(GL_SHADER_STORAGE_BUFFER,0,(GLuint)indexed,(GLintptr)start,(GLsizeiptr)size);
    else glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,(GLuint)indexed);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,(GLuint)buffer);
    glUseProgram((GLuint)program);
    free(encoded);
    return result;
}

static int get_texture_image(const uint32_t *words, brighton_gl_memory memory, void *owner, struct brighton_client_arrays *arrays) {
    GLenum target = words[0], format = words[2], type = words[3];
    int cube = target >= GL_TEXTURE_CUBE_MAP_POSITIVE_X && target <= GL_TEXTURE_CUBE_MAP_NEGATIVE_Z;
    if (target != GL_TEXTURE_2D && target != GL_TEXTURE_3D && !cube) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
    if ((int32_t)words[1] < 0 || words[1] > 31) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
    GLenum binding = cube ? GL_TEXTURE_BINDING_CUBE_MAP : target == GL_TEXTURE_3D ? GL_TEXTURE_BINDING_3D : GL_TEXTURE_BINDING_2D;
    GLint texture = 0, width = 0, height = 0, depth = 1;
    glGetIntegerv(binding, &texture);
    if (!texture) { arrays->extra.error = GL_INVALID_OPERATION; return 0; }
    glGetTexLevelParameteriv(target, (GLint)words[1], GL_TEXTURE_WIDTH, &width);
    glGetTexLevelParameteriv(target, (GLint)words[1], GL_TEXTURE_HEIGHT, &height);
    if (target == GL_TEXTURE_3D) glGetTexLevelParameteriv(target, (GLint)words[1], GL_TEXTURE_DEPTH, &depth);
    if (width < 0 || height < 0 || depth < 0 || width > 4096 || height > 4096 || depth > 4096) return BRIGHTON_GL_CAPACITY;
    struct pixel_layout layout;
    int result = pixel_layout((uint32_t)width, (uint32_t)height, format, type, GL_PACK_ALIGNMENT, arrays->pack_row_bytes, &layout);
    if (result) return result;
    if (!width || !height || !depth) return 0;
    uint64_t rows = (uint64_t)height * depth, span = (rows - 1) * layout.ios_stride + layout.row;
    if (span > TRANSFER_LIMIT) return BRIGHTON_GL_CAPACITY;
    if (!words[4] || (uint64_t)words[4] + span > UINT64_C(0x100000000)) return BRIGHTON_GL_MEMORY;
    for (uint32_t y = 0; y < rows && !result; y++)
        result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[4] + y * layout.ios_stride, NULL, layout.row);
    if (result) return result;
    uint8_t *output = malloc((size_t)span);
    void *pixels = malloc((size_t)width * 16);
    if (!output || !pixels) { free(output); free(pixels); return BRIGHTON_GL_CAPACITY; }
    GLint framebuffer = 0, swizzle[4];
    struct brighton_pixel_store saved;
    const GLenum channels[4] = {GL_TEXTURE_SWIZZLE_R, GL_TEXTURE_SWIZZLE_G, GL_TEXTURE_SWIZZLE_B, GL_TEXTURE_SWIZZLE_A};
    brighton_gl_pixel_store_begin(1, 1, 0, &saved);
    for (unsigned i = 0; i < 4; i++) glGetTexParameteriv(cube ? GL_TEXTURE_CUBE_MAP : target, channels[i], &swizzle[i]);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &framebuffer);
    GLuint temporary = 0;
    glGenFramebuffers(1, &temporary);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, temporary);
    int compute = layout.fmt.depth || layout.fmt.convert >= BRIGHTON_PIXEL_UYVY;
    for (GLint z = 0; z < depth && !result && !compute && !arrays->extra.error; z++) {
        if (target == GL_TEXTURE_3D) glFramebufferTextureLayer(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, (GLuint)texture, (GLint)words[1], z);
        else glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, target, (GLuint)texture, (GLint)words[1]);
        if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { compute = 1; break; }
        GLint component = 0;
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE, &component);
        int floating = component == GL_FLOAT;
        if (!floating && component != GL_UNSIGNED_NORMALIZED) { result = BRIGHTON_GL_UNSUPPORTED; break; }
        for (GLint y = 0; y < height; y++) {
            glReadPixels(0, y, width, 1, GL_RGBA, floating ? GL_FLOAT : GL_UNSIGNED_BYTE, pixels);
            arrays->extra.error = glGetError();
            if (arrays->extra.error) break;
            for (GLint x = 0; x < width; x++) {
                size_t index = (size_t)x * 4;
                float rgba[4];
                for (unsigned c = 0; c < 4; c++) rgba[c] = floating ? ((float *)pixels)[index + c] : ((uint8_t *)pixels)[index + c] / 255.0f;
                texture_pack(output + ((size_t)z * height + y) * layout.ios_stride + (size_t)x * layout.fmt.ios_pixel, rgba, format, type, swizzle);
            }
        }
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)framebuffer);
    glDeleteFramebuffers(1, &temporary);
    brighton_gl_pixel_store_end(1, &saved);
    if (!result && compute) result = texture_compute_read(words,&arrays->extra,(unsigned)width,(unsigned)height,(unsigned)depth,&layout,output);
    if (arrays->extra.error) { free(output);free(pixels);return result; }
    for (uint32_t y = 0; y < rows && !result; y++)
        result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[4] + y * layout.ios_stride, output + y * layout.ios_stride, layout.row);
    free(output);
    free(pixels);
    return result;
}

static uint32_t compressed_block(GLenum format) {
    switch (format) {
    case GL_ETC1_RGB8_OES:
    case GL_COMPRESSED_RGB_S3TC_DXT1_EXT: case GL_COMPRESSED_RGBA_S3TC_DXT1_EXT: return 8;
    case GL_COMPRESSED_RGBA_S3TC_DXT3_EXT: case GL_COMPRESSED_RGBA_S3TC_DXT5_EXT: return 16;
    default: return 0;
    }
}

/* 4 pvrtc and the 10 paletted formats follow the host's own */
#define DRIVER_FORMATS (4u + BRIGHTON_PALETTE_COUNT)

static int compressed_formats(GLint *output, uint32_t *length) {
    *length = 0;
    GLint formats[4096], count = 0;
    glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS, &count);
    if (count < 0 || count > 4096) return BRIGHTON_GL_CAPACITY;
    if (count) glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS, formats);
    for (GLint i = 0; i < count; i++) {
        if (!compressed_block((GLenum)formats[i])) continue;
        if (*length >= 4096 - DRIVER_FORMATS) return BRIGHTON_GL_CAPACITY;
        if (output) output[*length] = formats[i];
        (*length)++;
    }
    /* the host has no pvrtc and no paletted textures, the driver decodes both when the texture is specified */
    static const GLint pvrtc[] = {BRIGHTON_PVRTC_RGB_4BPP, BRIGHTON_PVRTC_RGB_2BPP, BRIGHTON_PVRTC_RGBA_4BPP, BRIGHTON_PVRTC_RGBA_2BPP};
    for (unsigned i = 0; i < sizeof(pvrtc) / sizeof(pvrtc[0]); i++) {
        if (output) output[*length] = pvrtc[i];
        (*length)++;
    }
    for (unsigned i = 0; i < BRIGHTON_PALETTE_COUNT; i++) {
        if (output) output[*length] = (GLint)(BRIGHTON_PALETTE_FIRST + i);
        (*length)++;
    }
    return 0;
}

/* rgba bytes go to the host in place of a decoded level, rows top first, never padded */
static void upload_rgba(GLenum target, GLint level, int sub, uint32_t width, uint32_t height, const uint8_t *rgba) {
    struct brighton_pixel_store saved;
    brighton_gl_pixel_store_begin(0, 4, 0, &saved);
    if (sub) glTexSubImage2D(target, level, 0, 0, (GLsizei)width, (GLsizei)height, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
    else glTexImage2D(target, level, GL_RGBA, (GLsizei)width, (GLsizei)height, 0, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
    brighton_gl_pixel_store_end(0, &saved);
    if (!sub && level == 0) brighton_gl_texture_swizzle(target, BRIGHTON_SWIZZLE_NONE);
}

/* a pvrtc level: es2 on the host cannot sample it, rgba bytes go in its place. a null pointer only specifies the level.
   IMG_texture_compression_pvrtc allows glCompressedTexSubImage2D only for a whole level, so no source bytes are kept */
static int pvrtc_level(GLenum target, GLint level, GLenum format, int sub, uint32_t width, uint32_t height,
    uint32_t bytes, uint32_t address, brighton_gl_memory memory, void *owner) {
    size_t expected = brighton_pvrtc_size(format, width, height);
    if (!expected || expected != bytes || (uint64_t)width * height > (8u << 20) || (sub && !address)) return BRIGHTON_GL_ARGUMENT;
    if (sub) {
        GLint level_width = 0, level_height = 0;
        glGetTexLevelParameteriv(target, level, GL_TEXTURE_WIDTH, &level_width);
        glGetTexLevelParameteriv(target, level, GL_TEXTURE_HEIGHT, &level_height);
        if ((uint32_t)level_width != width || (uint32_t)level_height != height) return BRIGHTON_GL_ARGUMENT;
    }
    uint8_t *data = address ? malloc(bytes) : NULL, *rgba = address ? malloc((size_t)width * height * 4) : calloc((size_t)width * height, 4);
    int result = rgba && (data || !address) ? 0 : BRIGHTON_GL_CAPACITY;
    if (!result && address) result = transfer(memory, owner, BRIGHTON_GL_READ, address, data, bytes);
    if (!result && address && brighton_pvrtc_decode(format, width, height, data, bytes, rgba) != BRIGHTON_PVRTC_OK) result = BRIGHTON_GL_ARGUMENT;
    if (!result) upload_rgba(target, level, sub, width, height, rgba);
    free(data);
    free(rgba);
    return result;
}

/* glCompressedTexImage2D of a paletted level: a negative level count asks for the whole chain in one call, the palette
   once and then the indices of every level. the host gets rgba */
static int palette_image(const uint32_t *words, brighton_gl_memory memory, void *owner) {
    const GLenum target = words[0], format = words[2];
    const int32_t level = (int32_t)words[1];
    const uint32_t width = words[3], height = words[4], bytes = words[6], address = words[7];
    if (level > 0 || level < -(int32_t)(BRIGHTON_PALETTE_MAX_LEVELS - 1)) return BRIGHTON_GL_ARGUMENT;
    const uint32_t levels = (uint32_t)(1 - level);
    const size_t expected = brighton_palette_size(format, width, height, levels);
    if (!expected || expected != bytes || bytes > TRANSFER_LIMIT || (uint64_t)width * height > (8u << 20)) return BRIGHTON_GL_ARGUMENT;
    uint8_t *data = malloc(bytes), *rgba = malloc((size_t)width * height * 4);
    int result = data && rgba ? 0 : BRIGHTON_GL_CAPACITY;
    if (!result) result = transfer(memory, owner, BRIGHTON_GL_READ, address, data, bytes);
    size_t offset = brighton_palette_table_size(format);
    for (uint32_t i = 0; i < levels && !result; i++) {
        const uint32_t w = width >> i ? width >> i : 1, h = height >> i ? height >> i : 1;
        if (brighton_palette_expand(format, data, data + offset, w, h, rgba) != BRIGHTON_PIXEL_OK) result = BRIGHTON_GL_ARGUMENT;
        else upload_rgba(target, (GLint)i, 0, w, h, rgba);
        offset += brighton_palette_level_size(format, w, h);
    }
    free(data);
    free(rgba);
    return result;
}

static int compressed_pixels(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner) {
    int image = slot == 380;
    GLenum format = words[image ? 2 : 6];
    uint32_t width = words[image ? 3 : 4], height = words[image ? 4 : 5];
    uint32_t bytes = words[image ? 6 : 7], address = words[image ? 7 : 8];
    if (width > INT32_MAX || height > INT32_MAX || (image && words[5])) return BRIGHTON_GL_ARGUMENT;
    if (brighton_pvrtc_size(format, 1, 1)) {
        if (!image && (words[2] || words[3])) return BRIGHTON_GL_ARGUMENT;
        return pvrtc_level(words[0], (GLint)words[1], format, !image, width, height, bytes, address, memory, owner);
    }
    /* OES_compressed_paletted_texture has no sub image call */
    if (brighton_palette_known(format)) return image ? palette_image(words, memory, owner) : BRIGHTON_GL_ARGUMENT;
    uint32_t block = compressed_block(format);
    if (!block) return BRIGHTON_GL_UNSUPPORTED;
    uint64_t size = (((uint64_t)width + 3) / 4) * (((uint64_t)height + 3) / 4) * block;
    if (size > TRANSFER_LIMIT || size != bytes) return BRIGHTON_GL_ARGUMENT;
    GLint formats[4096];
    uint32_t count = 0;
    int result = compressed_formats(formats, &count);
    if (result) return result;
    int supported = 0;
    for (uint32_t i = 0; i < count; i++) if ((GLenum)formats[i] == format) supported = 1;
    if (!supported) return BRIGHTON_GL_UNSUPPORTED;
    void *data = bytes ? malloc(bytes) : NULL;
    if (bytes && !data) return BRIGHTON_GL_CAPACITY;
    result = transfer(memory, owner, BRIGHTON_GL_READ, address, data, bytes);
    if (!result) {
        struct brighton_pixel_store saved;
        brighton_gl_pixel_store_begin(0, 0, 0, &saved);
        if (image) glCompressedTexImage2D(words[0], (GLint)words[1], format, (GLsizei)width, (GLsizei)height,
            (GLint)words[5], (GLsizei)bytes, data);
        else glCompressedTexSubImage2D(words[0], (GLint)words[1], (GLint)words[2], (GLint)words[3],
            (GLsizei)width, (GLsizei)height, format, (GLsizei)bytes, data);
        brighton_gl_pixel_store_end(0, &saved);
    }
    free(data);
    return result;
}

static int state_width(GLenum name, uint32_t *width) {
    *width = 1;
    switch (name) {
    case GL_ALIASED_LINE_WIDTH_RANGE: case GL_ALIASED_POINT_SIZE_RANGE:
    case GL_DEPTH_RANGE: case GL_MAX_VIEWPORT_DIMS: *width = 2; return 0;
    case GL_BLEND_COLOR: case GL_COLOR_CLEAR_VALUE: case GL_COLOR_WRITEMASK:
    case GL_SCISSOR_BOX: case GL_VIEWPORT: *width = 4; return 0;
    case GL_COMPRESSED_TEXTURE_FORMATS: return compressed_formats(NULL, width);
    case GL_SHADER_BINARY_FORMATS: *width = 0; return 0;
    case GL_ACTIVE_TEXTURE: case GL_ALPHA_BITS: case GL_ARRAY_BUFFER_BINDING:
    case GL_BLEND: case GL_BLEND_DST_ALPHA: case GL_BLEND_DST_RGB:
    case GL_BLEND_EQUATION_ALPHA: case GL_BLEND_EQUATION_RGB:
    case GL_BLEND_SRC_ALPHA: case GL_BLEND_SRC_RGB: case GL_BLUE_BITS:
    case GL_CULL_FACE: case GL_CULL_FACE_MODE: case GL_CURRENT_PROGRAM:
    case GL_DEPTH_BITS: case GL_DEPTH_CLEAR_VALUE: case GL_DEPTH_FUNC:
    case GL_DEPTH_TEST: case GL_DEPTH_WRITEMASK: case GL_DITHER:
    case GL_ELEMENT_ARRAY_BUFFER_BINDING: case GL_FRAMEBUFFER_BINDING: case GL_READ_FRAMEBUFFER_BINDING: case GL_MAX_SAMPLES:
    case GL_FRONT_FACE: case GL_GENERATE_MIPMAP_HINT: case GL_GREEN_BITS:
    case GL_IMPLEMENTATION_COLOR_READ_FORMAT: case GL_IMPLEMENTATION_COLOR_READ_TYPE:
    case GL_LINE_WIDTH: case GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS: case GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT: case GL_VERTEX_ARRAY_BINDING_OES:
    case GL_MAX_CUBE_MAP_TEXTURE_SIZE: case GL_MAX_FRAGMENT_UNIFORM_VECTORS:
    case GL_MAX_RENDERBUFFER_SIZE: case GL_MAX_TEXTURE_IMAGE_UNITS:
    case GL_MAX_TEXTURE_SIZE: case GL_MAX_VARYING_VECTORS: case GL_MAX_VERTEX_ATTRIBS:
    case GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS: case GL_MAX_VERTEX_UNIFORM_VECTORS:
    case GL_NUM_COMPRESSED_TEXTURE_FORMATS: case GL_NUM_SHADER_BINARY_FORMATS:
    case GL_PACK_ALIGNMENT: case GL_POLYGON_OFFSET_FACTOR: case GL_POLYGON_OFFSET_FILL:
    case GL_POLYGON_OFFSET_UNITS: case GL_RED_BITS: case GL_RENDERBUFFER_BINDING:
    case GL_SAMPLE_ALPHA_TO_COVERAGE: case GL_SAMPLE_BUFFERS: case GL_SAMPLE_COVERAGE:
    case GL_SAMPLE_COVERAGE_INVERT: case GL_SAMPLE_COVERAGE_VALUE: case GL_SAMPLES:
    case GL_SCISSOR_TEST: case GL_SHADER_COMPILER: case GL_STENCIL_BACK_FAIL:
    case GL_STENCIL_BACK_FUNC: case GL_STENCIL_BACK_PASS_DEPTH_FAIL:
    case GL_STENCIL_BACK_PASS_DEPTH_PASS: case GL_STENCIL_BACK_REF:
    case GL_STENCIL_BACK_VALUE_MASK: case GL_STENCIL_BACK_WRITEMASK:
    case GL_STENCIL_BITS: case GL_STENCIL_CLEAR_VALUE: case GL_STENCIL_FAIL:
    case GL_STENCIL_FUNC: case GL_STENCIL_PASS_DEPTH_FAIL: case GL_STENCIL_PASS_DEPTH_PASS:
    case GL_STENCIL_REF: case GL_STENCIL_TEST: case GL_STENCIL_VALUE_MASK:
    case GL_STENCIL_WRITEMASK: case GL_SUBPIXEL_BITS: case GL_TEXTURE_BINDING_2D:
    case GL_TEXTURE_BINDING_CUBE_MAP: case GL_TEXTURE_BINDING_3D: case GL_MAX_3D_TEXTURE_SIZE: case GL_UNPACK_ALIGNMENT: case GL_PROGRAM_PIPELINE_BINDING: return 0;
    default: return BRIGHTON_GL_UNSUPPORTED;
    }
}

static int state_enum(GLenum name) {
    switch (name) {
    case GL_ACTIVE_TEXTURE: case GL_BLEND_DST_ALPHA: case GL_BLEND_DST_RGB: case GL_BLEND_SRC_ALPHA: case GL_BLEND_SRC_RGB:
    case GL_BLEND_EQUATION_ALPHA: case GL_BLEND_EQUATION_RGB: case GL_CULL_FACE_MODE: case GL_DEPTH_FUNC: case GL_FRONT_FACE:
    case GL_GENERATE_MIPMAP_HINT: case GL_IMPLEMENTATION_COLOR_READ_FORMAT: case GL_IMPLEMENTATION_COLOR_READ_TYPE:
    case GL_COMPRESSED_TEXTURE_FORMATS: case GL_SHADER_BINARY_FORMATS: case GL_STENCIL_BACK_FAIL: case GL_STENCIL_BACK_FUNC:
    case GL_STENCIL_BACK_PASS_DEPTH_FAIL: case GL_STENCIL_BACK_PASS_DEPTH_PASS: case GL_STENCIL_FAIL: case GL_STENCIL_FUNC:
    case GL_STENCIL_PASS_DEPTH_FAIL: case GL_STENCIL_PASS_DEPTH_PASS: return 1;
    default: return 0;
    }
}

static int state_query(uint32_t slot, const uint32_t *original, brighton_gl_memory memory, void *owner, GLuint default_framebuffer,
    struct brighton_client_arrays *arrays) {
    int fixed_result = brighton_fixed_query(arrays, slot, original[0], original[1], memory, owner);
    if (fixed_result != BRIGHTON_GL_UNSUPPORTED) return fixed_result;
    uint32_t words[2] = {original[0], original[1]};
    if (slot == 910 && words[0] == 0x9111) {
        int64_t timeout = INT64_MAX;
        return transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], &timeout, 8);
    }
    if (words[0] == GL_PACK_ROW_BYTES_APPLE || words[0] == GL_UNPACK_ROW_BYTES_APPLE) {
        /* the row length of APPLE_row_bytes is driver state here */
        uint32_t rows = words[0] == GL_PACK_ROW_BYTES_APPLE ? arrays->pack_row_bytes : arrays->unpack_row_bytes;
        int64_t rows_wide = rows;
        int32_t rows_fixed = brighton_gl_fixed_value((float)rows);
        float rows_float = (float)rows;
        uint8_t flag = rows != 0;
        return transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], slot == 910 ? (void *)&rows_wide : slot == 855 ? (void *)&rows_fixed : slot == 103 ? (void *)&rows_float : slot == 99 ? (void *)&flag : (void *)&rows, slot == 910 ? 8 : slot == 99 ? 1 : 4);
    }
    uint32_t width = 0;
    int result = state_width(words[0], &width);
    if (result == BRIGHTON_GL_UNSUPPORTED && slot == 910) {
        arrays->extra.error = GL_INVALID_ENUM;
        return 0;
    }
    uint32_t bytes = width * (slot == 910 ? 8u : slot == 99 ? 1u : 4u);
    if (!result) result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[1], NULL, bytes);
    void *data = bytes ? calloc(1, bytes) : NULL;
    if (bytes && !data) result = BRIGHTON_GL_CAPACITY;
    if (!result) {
        if (words[0] == GL_COMPRESSED_TEXTURE_FORMATS || words[0] == GL_NUM_COMPRESSED_TEXTURE_FORMATS) {
            GLint formats[4096];
            uint32_t length = 0;
            result = compressed_formats(formats, &length);
            if (!result && words[0] == GL_COMPRESSED_TEXTURE_FORMATS && length != width) result = BRIGHTON_GL_GPU;
            if (!result) for (uint32_t i = 0; i < width; i++) {
                GLint value = words[0] == GL_NUM_COMPRESSED_TEXTURE_FORMATS ? (GLint)length : formats[i];
                if (slot == 99) ((GLboolean *)data)[i] = value != 0;
                else if (slot == 103 || slot == 855) ((GLfloat *)data)[i] = (GLfloat)value;
                else ((GLint *)data)[i] = value;
            }
        } else if (words[0] == GL_NUM_SHADER_BINARY_FORMATS || words[0] == GL_SHADER_BINARY_FORMATS) {
            /* host shader binaries belong to another GPU ISA and are never guest formats */
        } else if (slot == 99) glGetBooleanv(words[0], data);
        else if (slot == 103 || slot == 855) glGetFloatv(words[0], data);
        else glGetIntegerv(words[0], data);
        if (!result) arrays->extra.error = glGetError();
        if (!result && !arrays->extra.error &&
            (words[0] == GL_FRAMEBUFFER_BINDING || words[0] == GL_READ_FRAMEBUFFER_BINDING) && default_framebuffer) {
            GLint bound = 0;
            glGetIntegerv(words[0], &bound);
            if ((GLuint)bound == default_framebuffer) memset(data, 0, bytes);
        }
        if (!result && !arrays->extra.error && slot == 855) for (uint32_t i = 0; i < width; i++) {
            float value;
            memcpy(&value, (uint8_t *)data + i * 4, 4);
            ((int32_t *)data)[i] = state_enum(words[0]) ? (int32_t)value : brighton_gl_fixed_value(value);
        }
        /* widen backwards, GL_VIEWPORT and variable-length formats are arrays */
        if (!result && !arrays->extra.error && slot == 910) for (uint32_t i = width; i > 0; i--) {
            GLint narrow;
            memcpy(&narrow, (uint8_t *)data + (i - 1) * 4, 4);
            ((int64_t *)data)[i - 1] = narrow;
        }
        if (!result && !arrays->extra.error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[1], data, bytes);
    }
    free(data);
    return result;
}

#define GL_TEXTURE_MAX_LEVEL_APPLE 0x813D

static int texture_parameter(GLenum name) {
    return name == GL_TEXTURE_MIN_FILTER || name == GL_TEXTURE_MAG_FILTER ||
        name == GL_TEXTURE_WRAP_S || name == GL_TEXTURE_WRAP_T || name == GL_TEXTURE_WRAP_R ||
        name == GL_TEXTURE_MAX_LEVEL_APPLE || name == GL_TEXTURE_MAX_ANISOTROPY_EXT || name == GL_TEXTURE_IMMUTABLE_FORMAT_EXT;
}

static void attachment_query(const uint32_t *words, struct brighton_client_arrays *arrays, GLint *value) {
    GLenum target = words[0], attachment = words[1], name = words[2];
    if (arrays->drawable_texture && (name == GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE ||
        name == GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME || name == GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL ||
        name == GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE || name == GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER)) {
        GLint type = GL_NONE;
        glGetFramebufferAttachmentParameteriv(target, attachment, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &type);
        if (type == GL_TEXTURE) {
            GLint texture = 0;
            glGetFramebufferAttachmentParameteriv(target, attachment, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &texture);
            if ((GLuint)texture == arrays->drawable_texture) {
                /* eagl attaches a guest renderbuffer that the host stores as a texture */
                if (name == GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE) *value = GL_RENDERBUFFER;
                else if (name == GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME) *value = (GLint)arrays->drawable_renderbuffer;
                else arrays->extra.error = GL_INVALID_ENUM;
                return;
            }
        }
    }
    glGetFramebufferAttachmentParameteriv(target, attachment, name, value);
}

static int parameter_query(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_client_arrays *arrays) {
    GLenum name = words[slot == 680 ? 2 : 1];
    switch (slot) {
    case 126: case 127:
        if (!texture_parameter(name)) return BRIGHTON_GL_UNSUPPORTED;
        break;
    case 651:
        if (name != GL_BUFFER_SIZE && name != GL_BUFFER_USAGE) return BRIGHTON_GL_UNSUPPORTED;
        break;
    case 670:
        if (name != GL_RENDERBUFFER_WIDTH && name != GL_RENDERBUFFER_HEIGHT && name != GL_RENDERBUFFER_INTERNAL_FORMAT &&
            name != GL_RENDERBUFFER_RED_SIZE && name != GL_RENDERBUFFER_GREEN_SIZE && name != GL_RENDERBUFFER_BLUE_SIZE &&
            name != GL_RENDERBUFFER_ALPHA_SIZE && name != GL_RENDERBUFFER_DEPTH_SIZE && name != GL_RENDERBUFFER_STENCIL_SIZE && name != GL_RENDERBUFFER_SAMPLES) return BRIGHTON_GL_UNSUPPORTED;
        break;
    case 680:
        if (name != GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE && name != GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME &&
            name != GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL && name != GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE &&
            name != GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE && name != GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING &&
            name != GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE && name != GL_FRAMEBUFFER_ATTACHMENT_GREEN_SIZE &&
            name != GL_FRAMEBUFFER_ATTACHMENT_BLUE_SIZE && name != GL_FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE &&
            name != GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE && name != GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE &&
            name != GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER) return BRIGHTON_GL_UNSUPPORTED;
        break;
    }
    uint32_t address = words[slot == 680 ? 3 : 2];
    int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, address, NULL, 4);
    union { GLint integer; GLfloat floating; } data = {0};
    if (!result) {
        switch (slot) {
        case 126: glGetTexParameterfv(words[0], name, &data.floating); break;
        case 127: glGetTexParameteriv(words[0], name, &data.integer); break;
        case 651: glGetBufferParameteriv(words[0], name, &data.integer); break;
        case 670: glGetRenderbufferParameteriv(words[0], name, &data.integer); break;
        case 680: attachment_query(words, arrays, &data.integer); break;
        }
        if (!arrays->extra.error) arrays->extra.error = glGetError();
        if (!arrays->extra.error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, address, &data, 4);
    }
    return result;
}

static int active_query(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state) {
    if (words[2] > SOURCE_LIMIT) return BRIGHTON_GL_ARGUMENT;
    uint32_t capacity = words[2];
    int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[6], NULL, capacity);
    for (unsigned i = 3; i < 6 && !result; i++) {
        if (i != 3 || words[i]) result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[i], NULL, 4);
    }
    char *name = capacity ? calloc(1, capacity) : NULL;
    if (capacity && !name) result = BRIGHTON_GL_CAPACITY;
    GLsizei length = 0;
    GLint size = 0;
    GLenum type = 0;
    if (!result) {
        if (slot == 626) glGetActiveUniform(words[0], words[1], (GLsizei)capacity, &length, &size, &type, name);
        else glGetActiveAttrib(words[0], words[1], (GLsizei)capacity, &length, &size, &type, name);
        state->error = glGetError();
        if (!state->error && (length < 0 || (capacity && (uint32_t)length >= capacity) || (!capacity && length))) result = BRIGHTON_GL_GPU;
        if (!result && !state->error) {
            result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[6], name, capacity ? (uint32_t)length + 1 : 0);
            if (!result && words[3]) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &length, 4);
            if (!result) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[4], &size, 4);
            if (!result) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[5], &type, 4);
        }
    }
    free(name);
    return result;
}

static uint32_t uniform_width(GLenum type) {
    switch (type) {
    case GL_FLOAT: case GL_INT: case GL_BOOL: case GL_SAMPLER_2D: case GL_SAMPLER_CUBE: return 1;
    case GL_FLOAT_VEC2: case GL_INT_VEC2: case GL_BOOL_VEC2: return 2;
    case GL_FLOAT_VEC3: case GL_INT_VEC3: case GL_BOOL_VEC3: return 3;
    case GL_FLOAT_VEC4: case GL_INT_VEC4: case GL_BOOL_VEC4: case GL_FLOAT_MAT2: return 4;
    case GL_FLOAT_MAT3: return 9;
    case GL_FLOAT_MAT4: return 16;
    default: return 0;
    }
}

static int uniform_query(uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state) {
    GLint count = 0, capacity = 0, linked = 0;
    if (!glIsProgram(words[0])) return BRIGHTON_GL_ARGUMENT;
    glGetProgramiv(words[0], GL_LINK_STATUS, &linked);
    if (!linked || words[1] > INT32_MAX) return BRIGHTON_GL_ARGUMENT;
    glGetProgramiv(words[0], GL_ACTIVE_UNIFORMS, &count);
    glGetProgramiv(words[0], GL_ACTIVE_UNIFORM_MAX_LENGTH, &capacity);
    if (count < 0 || count > 4096 || capacity < 1 || capacity > 4096) return BRIGHTON_GL_CAPACITY;
    char name[4096], element[4112];
    uint32_t width = 0, inspected = 0;
    for (GLint index = 0; index < count && !width; index++) {
        GLsizei length = 0;
        GLint size = 0;
        GLenum type = 0;
        glGetActiveUniform(words[0], (GLuint)index, capacity, &length, &size, &type, name);
        if (length < 1 || length >= capacity || size < 1 || size > 4096) return BRIGHTON_GL_GPU;
        name[length] = 0;
        if ((uint32_t)glGetUniformLocation(words[0], name) == words[1]) width = uniform_width(type);
        /* array locations need not be consecutive and structs may contain arrays */
        char *array = strstr(name, "[0]");
        for (GLint i = 1; array && i < size && !width; i++) {
            if (++inspected > 4096) return BRIGHTON_GL_CAPACITY;
            int size_written = snprintf(element, sizeof(element), "%.*s[%d]%s", (int)(array - name), name, i, array + 3);
            if (size_written < 0 || (size_t)size_written >= sizeof(element)) return BRIGHTON_GL_CAPACITY;
            if ((uint32_t)glGetUniformLocation(words[0], element) == words[1]) width = uniform_width(type);
        }
    }
    if (!width) return BRIGHTON_GL_ARGUMENT;
    int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, width * 4);
    union { GLint integer[16]; GLfloat floating[16]; } data = {0};
    if (!result) {
        if (slot == 627) glGetUniformfv(words[0], (GLint)words[1], data.floating);
        else glGetUniformiv(words[0], (GLint)words[1], data.integer);
        state->error = glGetError();
        if (!state->error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &data, width * 4);
    }
    return result;
}

void brighton_client_arrays_release(struct brighton_client_arrays *arrays) {
    brighton_fixed_release(arrays);
    free(arrays->vertex_scratch);
    free(arrays->index_scratch);
    arrays->vertex_scratch = arrays->index_scratch = NULL;
    arrays->vertex_scratch_capacity = arrays->index_scratch_capacity = 0;
    free(arrays->saved);
    free(arrays->saved_names);
    arrays->saved = NULL;
    arrays->saved_names = NULL;
    arrays->saved_count = arrays->saved_capacity = 0;
}

static struct brighton_vao_state *saved_state(struct brighton_client_arrays *arrays, GLuint name, int create) {
    for (uint32_t i = 0; i < arrays->saved_count; i++) if (arrays->saved_names[i] == name) return &arrays->saved[i];
    if (!create) return NULL;
    if (arrays->saved_count == arrays->saved_capacity) {
        uint32_t capacity = arrays->saved_capacity ? arrays->saved_capacity * 2 : 64;
        GLuint *names = realloc(arrays->saved_names, capacity * sizeof(*names));
        if (!names) return NULL;
        arrays->saved_names = names;
        struct brighton_vao_state *grown = realloc(arrays->saved, capacity * sizeof(*grown));
        if (!grown) return NULL;
        arrays->saved = grown;
        arrays->saved_capacity = capacity;
    }
    struct brighton_vao_state *state = &arrays->saved[arrays->saved_count];
    memset(state, 0, sizeof(*state));
    arrays->saved_names[arrays->saved_count++] = name;
    return state;
}

/* the records of a vertex array object that is bound again, or of a new one: nothing enabled, nothing pointed */
static void restore_state(struct brighton_client_arrays *arrays, const struct brighton_vao_state *state) {
    if (state) memcpy(arrays->attrib, state->attrib, sizeof(arrays->attrib));
    else memset(arrays->attrib, 0, sizeof(arrays->attrib));
    arrays->attrib_enabled = state ? state->enabled : 0;
}

int brighton_gl_vao_bound(struct brighton_client_arrays *arrays, GLuint name) {
    if (name == arrays->vao) return 0;
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_VAO_SWITCHES, 1);
    struct brighton_vao_state *old = saved_state(arrays, arrays->vao, 1);
    /* the records of the object that goes out of use would be lost, and its next draw checked against nothing */
    if (!old) return BRIGHTON_GL_CAPACITY;
    memcpy(old->attrib, arrays->attrib, sizeof(old->attrib));
    old->enabled = arrays->attrib_enabled;
    restore_state(arrays, saved_state(arrays, name, 0));
    arrays->vao = name;
    return 0;
}

void brighton_gl_vaos_deleted(struct brighton_client_arrays *arrays, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner) {
    if (count < 2 || words[0] > OBJECT_LIMIT) return;
    GLuint names[OBJECT_LIMIT] = {0};
    if (transfer(memory, owner, BRIGHTON_GL_READ, words[1], names, words[0] * 4) != 0) return;
    for (uint32_t index = 0; index < words[0]; index++) {
        if (!names[index]) continue;
        /* the bound one going leaves the default object bound */
        if (names[index] == arrays->vao) {
            restore_state(arrays, saved_state(arrays, 0, 0));
            arrays->vao = 0;
        }
        struct brighton_vao_state *state = saved_state(arrays, names[index], 0);
        if (state) {
            arrays->saved_count--;
            arrays->saved_names[state - arrays->saved] = arrays->saved_names[arrays->saved_count];
            *state = arrays->saved[arrays->saved_count];
        }
    }
}

static uint32_t shadow_slot(const struct brighton_shadow_table *table, GLuint buffer) {
    return (buffer * 2654435761u) & (table->capacity - 1);
}

static void shadow_publish(const struct brighton_shadow_table *table) {
    if (!brighton_stats_on()) return;
    brighton_stats_set(BRIGHTON_STAT_SHADOW_BUFFERS, table->count);
    brighton_stats_set(BRIGHTON_STAT_SHADOW_BYTES, table->bytes);
    brighton_stats_max(BRIGHTON_STAT_SHADOW_PEAK_BUFFERS, table->count);
}

void brighton_gl_shadow_table_release(struct brighton_shadow_table *table) {
    if (!table) return;
    for (uint32_t slot = 0; slot < table->capacity; slot++) {
        for (struct brighton_element_shadow *shadow = table->slots[slot], *next; shadow; shadow = next) {
            next = shadow->next;
            free(shadow->data);
            free(shadow);
        }
    }
    free(table->slots);
    free(table);
}

static struct brighton_element_shadow *shadow_find(struct brighton_shadow_table *table, GLuint buffer) {
    if (!table || !table->capacity) return NULL;
    for (struct brighton_element_shadow *shadow = table->slots[shadow_slot(table, buffer)]; shadow; shadow = shadow->next) {
        if (shadow->buffer == buffer) return shadow;
    }
    return NULL;
}

static void shadow_remove(struct brighton_shadow_table *table, GLuint buffer) {
    if (!table || !table->capacity) return;
    for (struct brighton_element_shadow **link = &table->slots[shadow_slot(table, buffer)]; *link; link = &(*link)->next) {
        struct brighton_element_shadow *shadow = *link;
        if (shadow->buffer != buffer) continue;
        *link = shadow->next;
        table->bytes -= shadow->data ? shadow->size : 0;
        table->count--;
        free(shadow->data);
        free(shadow);
        return;
    }
}

/* the bytes go, the record stays: it is the size of the buffer for the draw checks */
static void shadow_drop(struct brighton_shadow_table *table, struct brighton_element_shadow *shadow) {
    table->bytes -= shadow->data ? shadow->size : 0;
    free(shadow->data);
    shadow->data = NULL;
    shadow->range_count = shadow->range_next = 0;
}

static struct brighton_element_shadow *shadow_make(struct brighton_shadow_table *table, GLuint buffer) {
    if (table->count >= table->capacity) {
        uint32_t capacity = table->capacity ? table->capacity * 2 : 256;
        struct brighton_element_shadow **grown = calloc(capacity, sizeof(*grown));
        if (!grown) return NULL;
        struct brighton_shadow_table next = *table;
        next.slots = grown;
        next.capacity = capacity;
        for (uint32_t slot = 0; slot < table->capacity; slot++) {
            for (struct brighton_element_shadow *shadow = table->slots[slot], *after; shadow; shadow = after) {
                after = shadow->next;
                uint32_t target = shadow_slot(&next, shadow->buffer);
                shadow->next = grown[target];
                grown[target] = shadow;
            }
        }
        free(table->slots);
        *table = next;
    }
    struct brighton_element_shadow *shadow = calloc(1, sizeof(*shadow));
    if (!shadow) return NULL;
    shadow->buffer = buffer;
    uint32_t slot = shadow_slot(table, buffer);
    shadow->next = table->slots[slot];
    table->slots[slot] = shadow;
    table->count++;
    return shadow;
}

/* room for `bytes` more: the least recently used copies of array buffers go first, they only answer the rare
   glGetBufferSubData, and the one being written (`keep`) stays. false when only element buffers are left to evict */
static int shadow_reserve(struct brighton_shadow_table *table, uint64_t bytes, const struct brighton_element_shadow *keep) {
    while (table->bytes + bytes > BRIGHTON_SHADOW_LIMIT) {
        struct brighton_element_shadow *oldest = NULL;
        for (uint32_t slot = 0; slot < table->capacity; slot++) {
            for (struct brighton_element_shadow *shadow = table->slots[slot]; shadow; shadow = shadow->next) {
                if (shadow != keep && !shadow->element && shadow->data && (!oldest || shadow->used < oldest->used)) oldest = shadow;
            }
        }
        if (!oldest) return 0;
        shadow_drop(table, oldest);
        if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_SHADOW_EVICTIONS, 1);
    }
    return 1;
}

/* the shadow of a buffer, made when create is set */
static struct brighton_element_shadow *element_shadow(struct brighton_client_arrays *arrays, GLuint buffer, int create) {
    struct brighton_shadow_table *table = brighton_gl_shadow_table(&arrays->extra);
    if (!table) return NULL;
    struct brighton_element_shadow *shadow = shadow_find(table, buffer);
    if (!shadow && create) shadow = shadow_make(table, buffer);
    if (shadow) shadow->used = ++table->tick;
    return shadow;
}

/* the size of the host buffer, 0 for one that never got storage through the driver */
static uint32_t buffer_size(struct brighton_client_arrays *arrays, GLuint buffer) {
    const struct brighton_element_shadow *shadow = shadow_find(brighton_gl_shadow_table(&arrays->extra), buffer);
    return shadow ? shadow->size : 0;
}

void brighton_gl_buffers_deleted(struct brighton_client_arrays *arrays, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner) {
    struct brighton_shadow_table *table = brighton_gl_shadow_table(&arrays->extra);
    if (count < 2 || words[0] > OBJECT_LIMIT) return;
    GLuint names[OBJECT_LIMIT];
    if (transfer(memory, owner, BRIGHTON_GL_READ, words[1], names, words[0] * 4) != 0) return;
    for (uint32_t index = 0; index < words[0]; index++) {
        if (!names[index]) continue;
        /* the host detaches a deleted buffer from the bound vertex array object only, another object keeps it alive */
        for (unsigned i = 0; i < BRIGHTON_CLIENT_ATTRIBS; i++) if (arrays->attrib[i].buffer == names[index]) arrays->attrib[i].buffer = 0;
        shadow_remove(table, names[index]);
    }
    if (table) shadow_publish(table);
}

/* the usage values an es 3 host takes: any other one fails the call with GL_INVALID_ENUM and leaves the buffer as it was */
static int buffer_usage(GLenum usage) {
    return usage >= GL_STREAM_DRAW && usage <= GL_DYNAMIC_COPY && (usage & 3) != 3;
}

/* mirrors a glBufferData or glBufferSubData on the bound buffer of target. the size is the host buffer's and is kept
   for every buffer, the draw checks read it. the bytes are kept while the total has room: element buffers are
   scanned for the vertex range of a draw and array buffers answer glGetBufferSubData, es2 cannot read either back.
   a new buffer whose record cannot be made has no size, its draws are refused */
static void buffer_upload(struct brighton_client_arrays *arrays, GLenum target, int replace, uint32_t offset, uint32_t size, const void *data) {
    GLint bound = 0;
    glGetIntegerv(target == GL_ELEMENT_ARRAY_BUFFER ? GL_ELEMENT_ARRAY_BUFFER_BINDING : GL_ARRAY_BUFFER_BINDING, &bound);
    if (!bound) return;
    struct brighton_shadow_table *table = brighton_gl_shadow_table(&arrays->extra);
    struct brighton_element_shadow *shadow = element_shadow(arrays, (GLuint)bound, replace);
    if (!table || !shadow) {
        if (replace && brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_SHADOW_DROPS, 1);
        return;
    }
    if (replace) {
        shadow_drop(table, shadow);
        shadow->size = size;
        shadow->element = target == GL_ELEMENT_ARRAY_BUFFER;
        uint8_t *bytes = size && shadow_reserve(table, size, shadow) ? calloc(1, size) : NULL;
        if (size && !bytes) {
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_SHADOW_DROPS, 1);
        } else if (bytes) {
            shadow->data = bytes;
            table->bytes += size;
            if (data) memcpy(bytes, data, size);
        }
    } else if ((uint64_t)offset + size <= shadow->size) {
        shadow->range_count = shadow->range_next = 0;
        if (shadow->data && size) memcpy(shadow->data + offset, data, size);
    }
    /* a write past the end is refused by the host with GL_INVALID_VALUE, its bytes and the copy stay */
    shadow_publish(table);
}

/* OES_element_index_uint of the host, the string is the same for every context */
static int host_has_uint_indices(void) {
    static int known = -1;
    if (known < 0) {
        const char *list = (const char *)glGetString(GL_EXTENSIONS);
        known = list && strstr(list, "GL_OES_element_index_uint") ? 1 : 0;
    }
    return known;
}

/* the lowest and highest index of a draw. client indices are scanned at every draw, so each width has a loop of
   its own that the compiler turns into vector code; a load of a width known only at run time kept it scalar */
static void index_bounds(const uint8_t *source, uint32_t count, uint32_t width, uint32_t *minimum, uint32_t *maximum) {
    uint32_t low = UINT32_MAX, high = 0;
    if (width == 1) {
        uint8_t least = UINT8_MAX, most = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (source[i] < least) least = source[i];
            if (source[i] > most) most = source[i];
        }
        low = least;
        high = most;
    } else if (width == 2) {
        uint16_t least = UINT16_MAX, most = 0;
        for (uint32_t i = 0; i < count; i++) {
            uint16_t index;
            memcpy(&index, source + (size_t)i * 2, 2);
            if (index < least) least = index;
            if (index > most) most = index;
        }
        low = least;
        high = most;
    } else {
        for (uint32_t i = 0; i < count; i++) {
            uint32_t index;
            memcpy(&index, source + (size_t)i * 4, 4);
            if (index < low) low = index;
            if (index > high) high = index;
        }
    }
    *minimum = low;
    *maximum = high;
}

static int draw_elements(const uint32_t *words, brighton_gl_memory memory, void *owner, struct brighton_client_arrays *arrays) {
    if ((!arrays->ios_program && !arrays->ios_pipeline) && !brighton_fixed_draw_ready(arrays)) return 0;
    uint32_t width = words[2] == GL_UNSIGNED_BYTE ? 1 : words[2] == GL_UNSIGNED_SHORT ? 2 : words[2] == GL_UNSIGNED_INT && host_has_uint_indices() ? 4 : 0;
    if (!width) return BRIGHTON_GL_UNSUPPORTED;
    if (words[1] > TRANSFER_LIMIT / width) return BRIGHTON_GL_ARGUMENT;
    /* a draw of no indices does nothing, whatever the buffer holds: an empty batch has an element buffer nobody filled */
    if (!words[1]) return 0;
    GLint bound = 0;
    glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &bound);
    const int client = client_pointers_allowed(arrays);
    uint32_t bytes = words[1] * width;
    const void *source = NULL;
    struct brighton_element_shadow *index_shadow = NULL;
    void *indices = NULL;
    int result = 0;
    if (bound) {
        /* the pointer is a byte offset into the ios index buffer */
        struct brighton_element_shadow *shadow = element_shadow(arrays, (GLuint)bound, 0);
        if (!shadow || !shadow->data) {
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS, 1);
            return BRIGHTON_GL_UNSUPPORTED;
        }
        if (words[3] % width || (uint64_t)words[3] + bytes > shadow->size) return BRIGHTON_GL_ARGUMENT;
        source = shadow->data + words[3];
        index_shadow = shadow;
    } else {
        source = read_span(memory, owner, words[3], bytes);
        if (source) {
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_CLIENT_DIRECT_BYTES, bytes);
        } else {
            indices = bytes ? scratch(&arrays->index_scratch, &arrays->index_scratch_capacity, bytes) : NULL;
            if (bytes && !indices) return BRIGHTON_GL_CAPACITY;
            result = transfer(memory, owner, BRIGHTON_GL_READ, words[3], indices, bytes);
            source = indices;
        }
    }
    uint32_t minimum = UINT32_MAX, maximum = 0;
    if (!result) {
        const struct brighton_index_range *cached = NULL;
        if (index_shadow) for (unsigned i = 0; i < index_shadow->range_count; i++) {
            const struct brighton_index_range *range = &index_shadow->ranges[i];
            if (range->offset == words[3] && range->count == words[1] && range->width == width) {
                cached = range;
                break;
            }
        }
        if (cached) {
            minimum = cached->minimum;
            maximum = cached->maximum;
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_INDEX_RANGE_HITS, 1);
        } else {
            index_bounds(source, words[1], width, &minimum, &maximum);
            if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_INDEX_SCAN_BYTES, bytes);
            if (index_shadow) {
                unsigned slot = index_shadow->range_next;
                index_shadow->ranges[slot] = (struct brighton_index_range){words[3], words[1], width, minimum, maximum};
                index_shadow->range_next = (slot + 1) % BRIGHTON_INDEX_RANGES;
                if (index_shadow->range_count < BRIGHTON_INDEX_RANGES) index_shadow->range_count++;
            }
        }
        if (maximum >= INT32_MAX) return BRIGHTON_GL_ARGUMENT;
        GLint previous = 0;
        if (words[1]) result = stream_client_arrays(arrays, memory, owner, minimum, maximum, &previous, client);
        if (!result) result = validate_vertices(arrays, 0, words[1] ? maximum + 1 : 0);
        const int fixed = (!arrays->ios_program && !arrays->ios_pipeline);
        if (!result && fixed) result = brighton_fixed_begin(arrays, words[0]);
        if (!result) {
            const void *pointer = (const void *)(uintptr_t)words[3];
            /* the default vertex array has the host read client indices inside the draw call, under any other they are
               uploaded to an element buffer that the vertex array object holds only for this draw */
            const int uploaded = !bound && bytes && !client;
            if (!bound && bytes && client) pointer = source;
            if (uploaded) {
                if (!arrays->stream_elements) glGenBuffers(1, &arrays->stream_elements);
                glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, arrays->stream_elements);
                glBufferData(GL_ELEMENT_ARRAY_BUFFER, (GLsizeiptr)bytes, source, GL_STREAM_DRAW);
                pointer = NULL;
            }
            glDrawElements(words[0], (GLsizei)words[1], words[2], pointer);
            if (uploaded) glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
        }
        if (fixed) brighton_fixed_end(arrays);
    }
    return result;
}

int brighton_gl_attrib_pointer(struct brighton_client_arrays *arrays, uint32_t index, uint32_t size, uint32_t type,
    uint32_t normalized, uint32_t stride, uint32_t pointer) {
    if (index >= BRIGHTON_CLIENT_ATTRIBS) return BRIGHTON_GL_UNSUPPORTED;
    GLint bound = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &bound);
    if (size < 1 || size > 4 || !component_bytes(type) || stride > INT32_MAX || normalized > 1) return BRIGHTON_GL_ARGUMENT;
    /* the records are the bound vertex array object's, see brighton_gl_vao_bound */
    struct brighton_client_array *array = &arrays->attrib[index];
    array->pointer = pointer;
    array->stride = stride;
    array->size = (uint16_t)size;
    array->type = (uint16_t)type;
    array->normalized = (uint8_t)normalized;
    array->active = !bound;
    array->buffer = (GLuint)bound;
    if (bound) glVertexAttribPointer(index, (GLint)size, type, (GLboolean)normalized, (GLsizei)stride, (const void *)(uintptr_t)pointer);
    return 0;
}

int brighton_ios_gl_pointer(uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, GLuint default_framebuffer, struct brighton_client_arrays *arrays, uint32_t *output) {
    switch (slot) {
    case 123:
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        return get_texture_image(words, memory, owner, arrays);
    case 124: case 125: {
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, 4);
        if (result) return result;
        GLint value = 0;
        glGetTexLevelParameteriv(words[0], (GLint)words[1], words[2], &value);
        arrays->extra.error = glGetError();
        if (arrays->extra.error) return 0;
        if (slot == 124) {
            GLfloat floating = (GLfloat)value;
            return transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &floating, 4);
        }
        return transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &value, 4);
    }
    case 379: case 382: case 678:
        if (count != (slot == 379 ? 9u : slot == 382 ? 11u : 6u)) return BRIGHTON_GL_ARGUMENT;
        /* 10b500 leaves all three slots on the default GL_INVALID_OPERATION handler */
        arrays->extra.error = GL_INVALID_OPERATION;
        return 0;
    case 380: case 383:
        if (count != (slot == 380 ? 8u : 9u)) return BRIGHTON_GL_ARGUMENT;
        return compressed_pixels(slot, words, memory, owner);
    case 67:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        return draw_elements(words, memory, owner, arrays);
    case 648: {
        /* glGetBufferSubData, which ios es2 lacks, for a mapping that keeps the buffer's bytes: the copy of what the ios
           uploaded answers without a gpu wait, a buffer without one is read from the host */
        if (count != 4 || words[2] > TRANSFER_LIMIT || words[1] > TRANSFER_LIMIT) return BRIGHTON_GL_ARGUMENT;
        if (words[0] != GL_ARRAY_BUFFER && words[0] != GL_ELEMENT_ARRAY_BUFFER) return BRIGHTON_GL_UNSUPPORTED;
        GLint bound = 0, size = 0;
        glGetIntegerv(words[0] == GL_ELEMENT_ARRAY_BUFFER ? GL_ELEMENT_ARRAY_BUFFER_BINDING : GL_ARRAY_BUFFER_BINDING, &bound);
        const struct brighton_element_shadow *shadow = element_shadow(arrays, (GLuint)bound, 0);
        if (!bound) return BRIGHTON_GL_UNSUPPORTED;
        if (shadow && shadow->data && (uint64_t)words[1] + words[2] <= shadow->size)
            return transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], shadow->data + words[1], words[2]);
        glGetBufferParameteriv(words[0], GL_BUFFER_SIZE, &size);
        if (!words[2] || size < 0 || (uint64_t)words[1] + words[2] > (uint64_t)size) return BRIGHTON_GL_ARGUMENT;
        void *mapped = glMapBufferRange(words[0], (GLintptr)words[1], (GLsizeiptr)words[2], GL_MAP_READ_BIT);
        if (!mapped) return BRIGHTON_GL_GPU;
        int result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], mapped, words[2]);
        if (!glUnmapBuffer(words[0]) && !result) result = BRIGHTON_GL_GPU;
        return result;
    }
    case 405: {
        /* the range is a promise the draw does not need, the indices are scanned anyway */
        if (count != 6) return BRIGHTON_GL_ARGUMENT;
        const uint32_t plain[4] = {words[0], words[3], words[4], words[5]};
        return draw_elements(plain, memory, owner, arrays);
    }
    case 679:
        /* an EAGL drawable renderbuffer is a texture here, attaching it is attaching that texture */
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        if (!arrays->drawable_texture || words[2] != GL_RENDERBUFFER || words[3] != arrays->drawable_renderbuffer) return BRIGHTON_GL_UNSUPPORTED;
        glFramebufferTexture2D(words[0], words[1], GL_TEXTURE_2D, arrays->drawable_texture, 0);
        return 0;
    case 195:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        if (words[0] == GL_PACK_ROW_BYTES_APPLE || words[0] == GL_UNPACK_ROW_BYTES_APPLE) {
            if (words[1] > INT32_MAX) return BRIGHTON_GL_ARGUMENT;
            *(words[0] == GL_PACK_ROW_BYTES_APPLE ? &arrays->pack_row_bytes : &arrays->unpack_row_bytes) = words[1];
            return 0;
        }
        /* client storage only asks the driver to keep the pointer, the host copies at upload */
        return words[0] == GL_UNPACK_CLIENT_STORAGE_APPLE ? 0 : BRIGHTON_GL_UNSUPPORTED;
    case 301: case 307: case 237:
        if (count != (slot == 237 ? 7u : 9u)) return BRIGHTON_GL_ARGUMENT;
        return texture_pixels(slot, words, memory, owner, arrays);
    case 99: case 103: case 104: case 855: case 910:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        return state_query(slot, words, memory, owner, default_framebuffer, arrays);
    case 670: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        GLint bound = 0;
        glGetIntegerv(GL_RENDERBUFFER_BINDING, &bound);
        if (!arrays->drawable_texture || words[0] != GL_RENDERBUFFER || (GLuint)bound != arrays->drawable_renderbuffer ||
            (words[1] != GL_RENDERBUFFER_WIDTH && words[1] != GL_RENDERBUFFER_HEIGHT && words[1] != GL_RENDERBUFFER_INTERNAL_FORMAT &&
             words[1] != GL_RENDERBUFFER_RED_SIZE && words[1] != GL_RENDERBUFFER_GREEN_SIZE && words[1] != GL_RENDERBUFFER_BLUE_SIZE &&
             words[1] != GL_RENDERBUFFER_ALPHA_SIZE && words[1] != GL_RENDERBUFFER_DEPTH_SIZE && words[1] != GL_RENDERBUFFER_STENCIL_SIZE &&
             words[1] != GL_RENDERBUFFER_SAMPLES)) return parameter_query(slot, words, memory, owner, arrays);
        const int rgb565 = arrays->drawable_format == GL_RGB565;
        uint32_t value = 0;
        switch (words[1]) {
        case GL_RENDERBUFFER_WIDTH: value = arrays->drawable_width; break;
        case GL_RENDERBUFFER_HEIGHT: value = arrays->drawable_height; break;
        case GL_RENDERBUFFER_INTERNAL_FORMAT: value = arrays->drawable_format; break;
        case GL_RENDERBUFFER_RED_SIZE: case GL_RENDERBUFFER_BLUE_SIZE: value = rgb565 ? 5 : 8; break;
        case GL_RENDERBUFFER_GREEN_SIZE: value = rgb565 ? 6 : 8; break;
        case GL_RENDERBUFFER_ALPHA_SIZE: value = rgb565 ? 0 : 8; break;
        }
        return transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &value, 4);
    }
    case 126: case 127: case 651: case 680:
        if (count != (slot == 680 ? 4u : 3u)) return BRIGHTON_GL_ARGUMENT;
        return parameter_query(slot, words, memory, owner, arrays);
    case 626: case 631:
        if (count != 7) return BRIGHTON_GL_ARGUMENT;
        return active_query(slot, words, memory, owner, &arrays->extra);
    case 627: case 628:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        return uniform_query(slot, words, memory, owner, &arrays->extra);
    case 303: case 305: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if (!texture_parameter(words[1])) return BRIGHTON_GL_UNSUPPORTED;
        union { GLfloat floating; GLint integer; } data = {0};
        int result = transfer(memory, owner, BRIGHTON_GL_READ, words[2], &data, 4);
        if (!result) {
            if (slot == 303) glTexParameterfv(words[0], words[1], &data.floating);
            else glTexParameteriv(words[0], words[1], &data.integer);
        }
        return result;
    }
    case 489: case 492: case 495: case 503: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        GLfloat values[4] = {0};
        uint32_t width = slot == 489 ? 1 : slot == 492 ? 2 : slot == 495 ? 3 : 4;
        int result = transfer(memory, owner, BRIGHTON_GL_READ, words[1], values, width * 4);
        if (!result) switch (slot) {
        case 489: glVertexAttrib1fv(words[0], values); break;
        case 492: glVertexAttrib2fv(words[0], values); break;
        case 495: glVertexAttrib3fv(words[0], values); break;
        case 503: glVertexAttrib4fv(words[0], values); break;
        }
        return result;
    }
    case 515: case 516: case 517: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        GLenum name = words[1];
        if (slot == 517) {
            if (name != GL_VERTEX_ATTRIB_ARRAY_POINTER) return BRIGHTON_GL_UNSUPPORTED;
        } else if (name != GL_CURRENT_VERTEX_ATTRIB && name != GL_VERTEX_ATTRIB_ARRAY_ENABLED && name != GL_VERTEX_ATTRIB_ARRAY_SIZE &&
            name != GL_VERTEX_ATTRIB_ARRAY_STRIDE && name != GL_VERTEX_ATTRIB_ARRAY_TYPE && name != GL_VERTEX_ATTRIB_ARRAY_NORMALIZED &&
            name != GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING) return BRIGHTON_GL_UNSUPPORTED;
        uint32_t width = name == GL_CURRENT_VERTEX_ATTRIB ? 4 : 1;
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, width * 4);
        union { GLfloat floating[4]; GLint integer[4]; } data = {0};
        if (!result) {
            const struct brighton_client_array *array = words[0] < BRIGHTON_CLIENT_ATTRIBS ? &arrays->attrib[words[0]] : NULL;
            if (array && array->active && name != GL_CURRENT_VERTEX_ATTRIB && name != GL_VERTEX_ATTRIB_ARRAY_ENABLED) {
                /* streamed host bindings and offsets are private to the draw */
                uint32_t value = 0;
                switch (name) {
                case GL_VERTEX_ATTRIB_ARRAY_POINTER: value = array->pointer; break;
                case GL_VERTEX_ATTRIB_ARRAY_SIZE: value = array->size; break;
                case GL_VERTEX_ATTRIB_ARRAY_STRIDE: value = array->stride; break;
                case GL_VERTEX_ATTRIB_ARRAY_TYPE: value = array->type; break;
                case GL_VERTEX_ATTRIB_ARRAY_NORMALIZED: value = array->normalized; break;
                }
                if (slot == 515) data.floating[0] = (GLfloat)value;
                else memcpy(data.integer, &value, sizeof(value));
            } else if (slot == 515) glGetVertexAttribfv(words[0], name, data.floating);
            else if (slot == 516) glGetVertexAttribiv(words[0], name, data.integer);
            else {
                void *pointer = NULL;
                glGetVertexAttribPointerv(words[0], name, &pointer);
                if ((uintptr_t)pointer > UINT32_MAX) return BRIGHTON_GL_GPU;
                data.integer[0] = (GLint)(uintptr_t)pointer;
            }
            arrays->extra.error = glGetError();
            if (!arrays->extra.error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &data, width * 4);
        }
        return result;
    }
    case 818: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if (words[1] != GL_ACTIVE_PROGRAM && words[1] != GL_VERTEX_SHADER && words[1] != GL_FRAGMENT_SHADER &&
            words[1] != GL_VALIDATE_STATUS && words[1] != GL_INFO_LOG_LENGTH) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        GLint value = 0;
        if (!result) {
            glGetProgramPipelineiv(words[0], words[1], &value);
            arrays->extra.error = glGetError();
            if (!arrays->extra.error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &value, 4);
        }
        return result;
    }
    case 899: {
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 8);
        if (!result) result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, 4);
        GLint range[2] = {0}, precision = 0;
        if (!result) {
            glGetShaderPrecisionFormat(words[0], words[1], range, &precision);
            arrays->extra.error = glGetError();
            if (!arrays->extra.error) {
                result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], range, 8);
                if (!result) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], &precision, 4);
            }
        }
        return result;
    }
    case 759: {
        if (count != 4 || words[1] > OBJECT_LIMIT) return BRIGHTON_GL_ARGUMENT;
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, words[1] * 4);
        if (!result && words[2]) result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        GLuint shaders[OBJECT_LIMIT] = {0};
        GLsizei length = 0;
        if (!result) {
            glGetAttachedShaders(words[0], (GLsizei)words[1], &length, shaders);
            arrays->extra.error = glGetError();
            if (arrays->extra.error) return 0;
            if (length < 0 || (uint32_t)length > words[1]) return BRIGHTON_GL_GPU;
            result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], shaders, (uint32_t)length * 4);
            if (!result && words[2]) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &length, 4);
        }
        return result;
    }
    case 898:
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        /* 10B500 SGX rejects every shader binary without touching its shader list or payload */
        arrays->extra.error = GL_INVALID_ENUM;
        return 0;
    case 813:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if ((int32_t)words[1] < 0) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
        if (words[0] != GL_VERTEX_SHADER && words[0] != GL_FRAGMENT_SHADER) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        return shader_source(words, memory, owner, 1, output);
    case 595: /* glShaderSource */
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        return shader_source(words, memory, owner, 0, output);
    case 59: case 98: case 643: case 644: case 667: case 668: case 673: case 674: case 769: case 770: case 815: case 816: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        if ((slot == 815 || slot == 816) && (int32_t)words[0] < 0) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
        int result = object_array(slot, words, memory, owner, default_framebuffer, &arrays->extra);
        if (!result && slot == 815) {
            GLint bound = 0;
            glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING, &bound);
            arrays->ios_pipeline = (GLuint)bound;
        }
        return result;
    }
    case 829: case 830: case 831: case 832: case 833: case 834: case 835: case 836:
    case 837: case 838: case 839: {
        static const uint16_t plain[] = {614, 615, 616, 617, 610, 611, 612, 613, 618, 619, 620};
        const uint32_t base = plain[slot - 829];
        if (count != (base < 618 ? 4u : 5u)) return BRIGHTON_GL_ARGUMENT;
        return uniform_array(base, words + 1, memory, owner, 1, words[0]);
    }
    case 610: case 611: case 612: case 613: case 614: case 615: case 616: case 617:
    case 618: case 619: case 620:
        if (count != (slot < 618 ? 3u : 4u)) return BRIGHTON_GL_ARGUMENT;
        return uniform_array(slot, words, memory, owner, 0, 0);
    case 649: { /* glMapBufferOES, the host half: es2 cannot map, the ios gets a block of this size and glUnmapBufferOES uploads it */
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        GLint size = 0;
        glGetBufferParameteriv(words[0], GL_BUFFER_SIZE, &size);
        if (size < 0 || (uint32_t)size > TRANSFER_LIMIT) return BRIGHTON_GL_CAPACITY;
        *output = (uint32_t)size;
        return 0;
    }
    case 646: case 647: { /* glBufferData and glBufferSubData */
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        uint32_t size = words[slot == 646 ? 1 : 2], address = words[slot == 646 ? 2 : 3];
        if (words[0] != GL_ARRAY_BUFFER && words[0] != GL_ELEMENT_ARRAY_BUFFER) return BRIGHTON_GL_UNSUPPORTED;
        if (size > TRANSFER_LIMIT || (slot == 647 && (words[1] > INT32_MAX || (uint64_t)words[1] + size > INT32_MAX))) return BRIGHTON_GL_ARGUMENT;
        void *data = size && address ? malloc(size) : NULL;
        if (size && address && !data) return BRIGHTON_GL_CAPACITY;
        int result = slot == 646 && !address ? 0 : transfer(memory, owner, BRIGHTON_GL_READ, address, data, size);
        if (!result) {
            if (slot == 646) glBufferData(words[0], (GLsizeiptr)size, data, words[3]);
            else glBufferSubData(words[0], (GLintptr)words[1], (GLsizeiptr)size, data);
            if (slot == 647 || buffer_usage(words[3])) buffer_upload(arrays, words[0], slot == 646, slot == 646 ? 0 : words[1], size, data);
        }
        free(data);
        return result;
    }
    case 630: case 632: case 625: { /* attribute and uniform names */
        if (count != (slot == 630 ? 3u : 2u)) return BRIGHTON_GL_ARGUMENT;
        char name[4096];
        uint32_t length;
        int result = read_string(memory, owner, words[slot == 630 ? 2 : 1], name, sizeof(name), &length);
        if (!result) {
            if (slot == 630) glBindAttribLocation(words[0], words[1], name);
            else if (slot == 632) *output = (uint32_t)glGetAttribLocation(words[0], name);
            else *output = (uint32_t)glGetUniformLocation(words[0], name);
        }
        return result;
    }
    case 657: case 658: { /* glGetShaderiv and glGetProgramiv */
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        GLenum name = words[1];
        if (slot == 657) {
            if (name != GL_SHADER_TYPE && name != GL_DELETE_STATUS && name != GL_COMPILE_STATUS && name != GL_INFO_LOG_LENGTH && name != GL_SHADER_SOURCE_LENGTH) return BRIGHTON_GL_UNSUPPORTED;
        } else if (name != GL_DELETE_STATUS && name != GL_LINK_STATUS && name != GL_VALIDATE_STATUS && name != GL_INFO_LOG_LENGTH && name != GL_ATTACHED_SHADERS && name != GL_ACTIVE_ATTRIBUTES && name != GL_ACTIVE_ATTRIBUTE_MAX_LENGTH && name != GL_ACTIVE_UNIFORMS && name != GL_ACTIVE_UNIFORM_MAX_LENGTH && name != GL_PROGRAM_SEPARABLE) return BRIGHTON_GL_UNSUPPORTED;
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        GLint value = 0;
        if (!result) {
            if (slot == 657) glGetShaderiv(words[0], name, &value);
            else glGetProgramiv(words[0], name, &value);
            arrays->extra.error = glGetError();
            if (!arrays->extra.error) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &value, 4);
        }
        return result;
    }
    case 659: case 660: case 629: case 820: { /* shader logs and source */
        if (count != 4 || words[1] > SOURCE_LIMIT) return BRIGHTON_GL_ARGUMENT;
        uint32_t size = words[1];
        int result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[3], NULL, size);
        if (!result && words[2]) result = transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        char *text = size ? calloc(1, size) : NULL;
        if (size && !text) result = BRIGHTON_GL_CAPACITY;
        GLsizei length = 0;
        if (!result) {
            if (slot == 659) glGetShaderInfoLog(words[0], (GLsizei)size, &length, text);
            else if (slot == 660) glGetProgramInfoLog(words[0], (GLsizei)size, &length, text);
            else if (slot == 820) glGetProgramPipelineInfoLog(words[0], (GLsizei)size, &length, text);
            else glGetShaderSource(words[0], (GLsizei)size, &length, text);
            arrays->extra.error = glGetError();
            if (!arrays->extra.error && (length < 0 || (size && (uint32_t)length >= size) || (!size && length))) result = BRIGHTON_GL_GPU;
            if (!result && !arrays->extra.error) {
                result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[3], text, size ? (uint32_t)length + 1 : 0);
                if (!result && words[2]) result = transfer(memory, owner, BRIGHTON_GL_WRITE, words[2], &length, 4);
            }
        }
        free(text);
        return result;
    }
    case 511: /* glVertexAttribPointer, a VBO offset or a ios pointer kept for the next draw */
        if (count != 6) return BRIGHTON_GL_ARGUMENT;
        return brighton_gl_attrib_pointer(arrays, words[0], words[1], words[2], words[3], words[4], words[5]);
    case 65: { /* glDrawArrays with checked VBO spans */
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        if ((!arrays->ios_program && !arrays->ios_pipeline) && !brighton_fixed_draw_ready(arrays)) return 0;
        if (words[1] > INT32_MAX || words[2] > INT32_MAX || (uint64_t)words[1] + words[2] > INT32_MAX) return BRIGHTON_GL_ARGUMENT;
        GLint previous = 0;
        int result = words[2] ? stream_client_arrays(arrays, memory, owner, words[1], (uint64_t)words[1] + words[2] - 1, &previous, client_pointers_allowed(arrays)) : 0;
        if (!result) result = validate_vertices(arrays, words[1], words[2]);
        /* no program of the app means an es1 draw, the pipeline state becomes a program for it */
        const int fixed = (!arrays->ios_program && !arrays->ios_pipeline);
        if (!result && fixed) result = brighton_fixed_begin(arrays, words[0]);
        if (!result) glDrawArrays(words[0], (GLint)words[1], (GLsizei)words[2]);
        if (fixed) brighton_fixed_end(arrays);
        return result;
    }
    default: return brighton_ios_gl_extra(slot, words, count, memory, owner, &arrays->extra, default_framebuffer, output);
    }
}
