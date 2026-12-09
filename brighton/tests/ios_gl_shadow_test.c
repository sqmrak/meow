/* the driver keeps the bytes of every buffer the ios uploads, a draw scans the index buffer for its vertex range. a game
   has hundreds of buffers (cocos2d gives every particle system two) in more than one context of a share group: a draw
   must not be refused because its index buffer is the 257th, or was made in another context, and a buffer's copy must
   go with the buffer. the pbuffer is one pixel and each quad covers it */
#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expression); exit(1); } } while (0)

enum { MEMORY = 1 << 20 };
static struct { uint8_t *bytes; } memory;
static uint32_t context;

static int32_t ios_transfer(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    (void)owner;
    if ((uint64_t)address + count > MEMORY || access == BRIGHTON_GL_READ_SPAN) return -9;
    if (access > 3) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(bytes, memory.bytes + address, count);
    else if (access == BRIGHTON_GL_WRITE) memcpy(memory.bytes + address, bytes, count);
    return 0;
}
/* linked with --wrap on these three names (make ios-gl-shadow-test) every host query about an attribute array or a
   buffer size is counted: on adreno 830 each one cost microseconds and a draw made 20 to 40 */
#ifdef BRIGHTON_WRAPPED_QUERIES
static unsigned host_queries;
void __real_glGetVertexAttribiv(GLuint, GLenum, GLint *);
void __wrap_glGetVertexAttribiv(GLuint index, GLenum name, GLint *value) { host_queries++; __real_glGetVertexAttribiv(index, name, value); }
void __real_glGetVertexAttribPointerv(GLuint, GLenum, void **);
void __wrap_glGetVertexAttribPointerv(GLuint index, GLenum name, void **value) { host_queries++; __real_glGetVertexAttribPointerv(index, name, value); }
void __real_glGetBufferParameteriv(GLenum, GLenum, GLint *);
void __wrap_glGetBufferParameteriv(GLenum target, GLenum name, GLint *value) { host_queries++; __real_glGetBufferParameteriv(target, name, value); }
#endif

static int32_t status(uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t result = 0;
    return brighton_ios_gl_execute(context, slot, words, count, ios_transfer, NULL, &result);
}
static uint32_t call(uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t result = 0;
    int32_t code = brighton_ios_gl_execute(context, slot, words, count, ios_transfer, NULL, &result);
    if (code) { fprintf(stderr, "slot %u returned %d\n", slot, code); exit(1); }
    return result;
}
#define CALL(slot, ...) call(slot, (const uint32_t[]){__VA_ARGS__}, sizeof((const uint32_t[]){__VA_ARGS__}) / 4)
#define STATUS(slot, ...) status(slot, (const uint32_t[]){__VA_ARGS__}, sizeof((const uint32_t[]){__VA_ARGS__}) / 4)

static uint64_t counter(enum brighton_stat stat) {
    uint64_t values[BRIGHTON_STAT_COUNT];
    CHECK(brighton_stats_read(values, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    return values[stat];
}

static GLuint shader(GLenum type, const char *source) {
    GLuint object = CALL(594, type);
    size_t length = strlen(source);
    memcpy(memory.bytes + 0x1000, source, length + 1);
    uint32_t pointer = 0x1000;
    int32_t size = (int32_t)length;
    memcpy(memory.bytes + 0x200, &pointer, 4);
    memcpy(memory.bytes + 0x220, &size, 4);
    CALL(595, object, 1, 0x200, 0x220);
    CALL(596, object);
    return object;
}

static uint32_t generate(uint32_t slot_names, uint32_t at) {
    CALL(slot_names, 1, at);
    uint32_t name;
    memcpy(&name, memory.bytes + at, 4);
    return name;
}

/* a new element buffer holding the indices of one quad, drawn once */
static uint32_t quad_indices(void) {
    const uint16_t indices[6] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x3100, indices, sizeof(indices));
    uint32_t buffer = generate(644, 0x2A04);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, buffer);
    CALL(646, GL_ELEMENT_ARRAY_BUFFER, sizeof(indices), 0x3100, GL_STATIC_DRAW);
    return buffer;
}

static void clear(void) {
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
}

static int covered(void) {
    uint8_t pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    return pixel[0] > 200 && pixel[1] < 30;
}

/* the state a context needs to draw from buffers: the quad's four vertices in an array buffer */
static void prepare(uint32_t program) {
    static const float quad[8] = {-1, -1, 1, -1, -1, 1, 1, 1};
    memcpy(memory.bytes + 0x3000, quad, sizeof(quad));
    uint32_t vertices = generate(644, 0x2A00);
    CALL(600, program);
    CALL(642, GL_ARRAY_BUFFER, vertices);
    CALL(646, GL_ARRAY_BUFFER, sizeof(quad), 0x3000, GL_STATIC_DRAW);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    CALL(512, 0);
    CALL(335, 0, 0, 8, 8);
}

static void range_cache_test(void) {
    uint32_t buffer = quad_indices();
    uint64_t scanned = counter(BRIGHTON_STAT_INDEX_SCAN_BYTES), hits = counter(BRIGHTON_STAT_INDEX_RANGE_HITS);
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(counter(BRIGHTON_STAT_INDEX_SCAN_BYTES) == scanned + 12);
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(counter(BRIGHTON_STAT_INDEX_SCAN_BYTES) == scanned + 12 && counter(BRIGHTON_STAT_INDEX_RANGE_HITS) == hits + 1);
    /* offset, count and index width each select a different range */
    CALL(67, GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, 0);
    CALL(67, GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, 6);
    CALL(67, GL_TRIANGLES, 3, GL_UNSIGNED_BYTE, 0);
    CHECK(counter(BRIGHTON_STAT_INDEX_SCAN_BYTES) == scanned + 27);
    /* a write through ARRAY_BUFFER must invalidate the same shared object */
    CALL(642, GL_ARRAY_BUFFER, buffer);
    uint16_t invalid = 99;
    memcpy(memory.bytes + 0x3200, &invalid, sizeof(invalid));
    CALL(647, GL_ARRAY_BUFFER, 0, sizeof(invalid), 0x3200);
    CHECK(STATUS(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0) == BRIGHTON_GL_ARGUMENT);
    CHECK(counter(BRIGHTON_STAT_INDEX_SCAN_BYTES) == scanned + 39);
    const uint16_t indices[6] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x3200, indices, sizeof(indices));
    CALL(646, GL_ARRAY_BUFFER, sizeof(indices), 0x3200, GL_STATIC_DRAW);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    /* unsigned-int maximum must not wrap the vertex count back to zero, cached or not */
    if (strstr((const char *)glGetString(GL_EXTENSIONS), "GL_OES_element_index_uint")) {
        uint32_t maximum = UINT32_MAX;
        memcpy(memory.bytes + 0x3200, &maximum, 4);
        CALL(646, GL_ARRAY_BUFFER, 4, 0x3200, GL_STATIC_DRAW);
        CHECK(STATUS(67, GL_POINTS, 1, GL_UNSIGNED_INT, 0) == BRIGHTON_GL_ARGUMENT);
        CHECK(STATUS(67, GL_POINTS, 1, GL_UNSIGNED_INT, 0) == BRIGHTON_GL_ARGUMENT);
    }
    memcpy(memory.bytes + 0x3200, &buffer, 4);
    CALL(643, 1, 0x3200);
}

/* the draw checks answer from the driver's records, never from the host: the attribute pointers and enables of each
   vertex array object, and the size of every buffer */
static void draw_check_test(void) {
    uint32_t vertices;
    memcpy(&vertices, memory.bytes + 0x2A00, 4);
    uint32_t buffer = quad_indices();
    /* an index past the four vertices is found wherever it sits in a run long enough for vector code and its tail */
    enum { RUN = 67 };
    for (unsigned width = 1; width <= 4; width *= 2) {
        if (width == 4 && !strstr((const char *)glGetString(GL_EXTENSIONS), "GL_OES_element_index_uint")) continue;
        const uint32_t type = width == 1 ? GL_UNSIGNED_BYTE : width == 2 ? GL_UNSIGNED_SHORT : GL_UNSIGNED_INT;
        for (unsigned bad = 0; bad <= RUN; bad += 11) {
            for (unsigned i = 0; i < RUN; i++) {
                const uint32_t index = i == bad ? 4 : i & 3;
                memcpy(memory.bytes + 0x3200 + i * width, &index, width);
            }
            CALL(646, GL_ELEMENT_ARRAY_BUFFER, RUN * width, 0x3200, GL_STATIC_DRAW);
            CHECK(STATUS(67, GL_POINTS, RUN, type, 0) == (bad < RUN ? BRIGHTON_GL_ARGUMENT : 0));
        }
    }
    /* enables belong to the vertex array object: one that enables an attribute nobody pointed has nothing to draw */
    uint32_t object = generate(770, 0x2A30);
    CALL(768, object);
    CALL(512, 1);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 4) == BRIGHTON_GL_UNSUPPORTED);
    CALL(768, 0);
    clear();
    CALL(65, GL_TRIANGLE_STRIP, 0, 4);
    CHECK(covered());
    CALL(768, object);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 4) == BRIGHTON_GL_UNSUPPORTED);
    /* a name the host never made is refused, the bound object and its records stay */
    CALL(768, object + 1000);
    CHECK(call(102, NULL, 0) == GL_INVALID_OPERATION);
    GLint binding = 0;
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &binding);
    CHECK((uint32_t)binding == object);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 4) == BRIGHTON_GL_UNSUPPORTED);
    CALL(513, 1);
    CALL(642, GL_ARRAY_BUFFER, vertices);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    CALL(512, 0);
    clear();
    CALL(65, GL_TRIANGLE_STRIP, 0, 4);
    CHECK(covered());
    /* a buffer that shrinks is caught by the next draw of an object bound again since */
    CALL(768, 0);
    CALL(768, object);
    CALL(646, GL_ARRAY_BUFFER, 24, 0x3000, GL_STATIC_DRAW);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 4) == BRIGHTON_GL_ARGUMENT);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 3) == 0);
    CALL(646, GL_ARRAY_BUFFER, 32, 0x3000, GL_STATIC_DRAW);
    /* a usage or a range the host refuses leaves the buffer, and the size the checks use, as they were */
    CALL(646, GL_ARRAY_BUFFER, 8, 0x3000, 0x1234);
    CHECK(call(102, NULL, 0) == GL_INVALID_ENUM);
    CALL(647, GL_ARRAY_BUFFER, 28, 8, 0x3000);
    CHECK(call(102, NULL, 0) == GL_INVALID_VALUE);
    clear();
    CALL(65, GL_TRIANGLE_STRIP, 0, 4);
    CHECK(covered());
    /* the same for the copy of an index buffer: the refused call took two bytes, the six indices are still there */
    const uint16_t indices[6] = {0, 1, 2, 2, 1, 3};
    memcpy(memory.bytes + 0x3200, indices, sizeof(indices));
    CALL(768, 0);
    CALL(646, GL_ELEMENT_ARRAY_BUFFER, sizeof(indices), 0x3200, GL_STATIC_DRAW);
    CALL(646, GL_ELEMENT_ARRAY_BUFFER, 2, 0x3200, 0x1234);
    CHECK(call(102, NULL, 0) == GL_INVALID_ENUM);
    CALL(647, GL_ELEMENT_ARRAY_BUFFER, 8, 8, 0x3200);
    CHECK(call(102, NULL, 0) == GL_INVALID_VALUE);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    CALL(768, object);
    /* a deleted buffer leaves the bound object, which then has nothing to read */
    uint32_t gone = generate(644, 0x2A34);
    CALL(642, GL_ARRAY_BUFFER, gone);
    CALL(646, GL_ARRAY_BUFFER, 32, 0x3000, GL_STATIC_DRAW);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    clear();
    CALL(65, GL_TRIANGLE_STRIP, 0, 4);
    CHECK(covered());
    CALL(643, 1, 0x2A34);
    CHECK(STATUS(65, GL_TRIANGLE_STRIP, 0, 4) == BRIGHTON_GL_UNSUPPORTED);
    /* deleting the bound object brings back the default one with the pointer and enable it had */
    CALL(769, 1, 0x2A30);
    CALL(642, GL_ARRAY_BUFFER, vertices);
    clear();
    CALL(65, GL_TRIANGLE_STRIP, 0, 4);
    CHECK(covered());
    memcpy(memory.bytes + 0x3200, &buffer, 4);
    CALL(643, 1, 0x3200);
    CHECK(glGetError() == GL_NO_ERROR);
}

int main(void) {
    memory.bytes = calloc(1, MEMORY);
    CHECK(memory.bytes);
    CHECK(brighton_ios_gl_create(0, &context) == 0 && brighton_ios_gl_current(context) == 0);
    brighton_stats_enable(1);
    GLuint program = CALL(597);
    CALL(598, program, shader(GL_VERTEX_SHADER, "attribute vec2 position;void main(){gl_Position=vec4(position,0.0,1.0);}"));
    CALL(598, program, shader(GL_FRAGMENT_SHADER, "precision mediump float;void main(){gl_FragColor=vec4(1.0,0.0,0.0,1.0);}"));
    memcpy(memory.bytes + 0x2400, "position", 9);
    CALL(630, program, 0, 0x2400);
    CALL(599, program);
    uint32_t first_context = context;
    prepare(program);
    range_cache_test();
    draw_check_test();

    /* more element buffers than the old table held, every one still draws, the oldest too */
    enum { BUFFERS = 1100 };
    uint32_t *names = calloc(BUFFERS, sizeof(uint32_t));
    CHECK(names);
    for (unsigned i = 0; i < BUFFERS; i++) {
        names[i] = quad_indices();
        clear();
        CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
        CHECK(covered());
    }
    for (unsigned i = 0; i < BUFFERS; i++) {
        CALL(642, GL_ELEMENT_ARRAY_BUFFER, names[BUFFERS - 1 - i]);
        clear();
        CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
        CHECK(covered());
    }
    CHECK(counter(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS) == 0 && counter(BRIGHTON_STAT_SHADOW_DROPS) == 0);
    CHECK(counter(BRIGHTON_STAT_SHADOW_BUFFERS) >= BUFFERS && counter(BRIGHTON_STAT_SHADOW_PEAK_BUFFERS) >= BUFFERS);

    /* a buffer of another context of the group is drawn from this one */
    uint32_t second_context = 0;
    CHECK(brighton_ios_gl_create(first_context, &second_context) == 0);
    context = second_context;
    CHECK(brighton_ios_gl_current(context) == 0);
    prepare(program);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, names[7]);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    CHECK(counter(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS) == 0);
    /* and one made there is drawn from the first */
    uint16_t changed = 99;
    memcpy(memory.bytes + 0x3200, &changed, 2);
    CALL(647, GL_ELEMENT_ARRAY_BUFFER, 0, 2, 0x3200);
    context = first_context;
    CHECK(brighton_ios_gl_current(context) == 0);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, names[7]);
    CHECK(STATUS(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0) == BRIGHTON_GL_ARGUMENT);
    changed = 0;
    memcpy(memory.bytes + 0x3200, &changed, 2);
    CALL(647, GL_ELEMENT_ARRAY_BUFFER, 0, 2, 0x3200);
    context = second_context;
    CHECK(brighton_ios_gl_current(context) == 0);
    uint32_t made_there = quad_indices();
    context = first_context;
    CHECK(brighton_ios_gl_current(context) == 0);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, made_there);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    CHECK(counter(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS) == 0);

    /* an empty draw does nothing, even from a buffer nobody filled */
    uint32_t empty = generate(644, 0x2A08);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, empty);
    CHECK(STATUS(67, GL_TRIANGLES, 0, GL_UNSIGNED_SHORT, 0) == 0);
    /* but a draw of indices that were never uploaded is still refused, and counted */
    CHECK(STATUS(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0) == BRIGHTON_GL_UNSUPPORTED);
    CHECK(counter(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS) == 1);

    /* the copy of a buffer goes with the buffer */
    uint64_t before = counter(BRIGHTON_STAT_SHADOW_BUFFERS), bytes_before = counter(BRIGHTON_STAT_SHADOW_BYTES);
    for (unsigned i = 0; i < 500; i++) memcpy(memory.bytes + 0x4000 + i * 4, &names[i], 4);
    CALL(643, 500, 0x4000);
    CHECK(counter(BRIGHTON_STAT_SHADOW_BUFFERS) == before - 500);
    CHECK(counter(BRIGHTON_STAT_SHADOW_BYTES) == bytes_before - 500 * 12);

    /* a total over the limit gives up array buffers, oldest first, and keeps the index buffers */
    uint64_t evictions = counter(BRIGHTON_STAT_SHADOW_EVICTIONS);
    for (unsigned i = 0; i < 7; i++) {
        uint32_t array = generate(644, 0x2A10);
        CALL(642, GL_ARRAY_BUFFER, array);
        CALL(646, GL_ARRAY_BUFFER, 6u << 20, 0, GL_STATIC_DRAW);
    }
    CHECK(counter(BRIGHTON_STAT_SHADOW_EVICTIONS) > evictions);
    CHECK(counter(BRIGHTON_STAT_SHADOW_BYTES) <= (32u << 20));
    /* the quad's vertices lost their copy first, the size that checks their draws stays */
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, names[901]);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    prepare(program);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, names[900]);
    clear();
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    CHECK(covered());
    CHECK(counter(BRIGHTON_STAT_SHADOW_REFUSED_DRAWS) == 1);

    CHECK(glGetError() == GL_NO_ERROR);
#ifdef BRIGHTON_WRAPPED_QUERIES
    CHECK(host_queries == 0);
#endif
    context = second_context;
    CHECK(brighton_ios_gl_current(context) == 0 && brighton_ios_gl_destroy(second_context) == 0);
    context = first_context;
    CHECK(brighton_ios_gl_current(context) == 0 && brighton_ios_gl_destroy(first_context) == 0);
    free(names);
    printf("index buffer copies survive hundreds of buffers, other contexts, deletion and the size limit passed\n");
    return 0;
}
