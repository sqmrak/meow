/* client vertices and indices of a draw reach the host as client pointers, a vertex array object draws its buffers:
   every draw must show its own data. the pbuffer is one pixel and each quad covers it, so the pixel is the tint of the
   last draw */
#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include "brighton_ios_gl.h"
#include "brighton_stats.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expression); exit(1); } } while (0)

enum { MEMORY = 8 << 20 };
static struct { uint8_t *bytes; } memory;
static uint32_t context;
static int direct_spans;

static int32_t ios_transfer(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    (void)owner;
    if ((uint64_t)address + count > MEMORY) return -9;
    if (access == BRIGHTON_GL_READ_SPAN) {
        if (!direct_spans || !bytes || !count) return -9;
        *(const void **)bytes = memory.bytes + address;
        return 0;
    }
    if (access > 3) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(bytes, memory.bytes + address, count);
    else if (access == BRIGHTON_GL_WRITE) memcpy(memory.bytes + address, bytes, count);
    return 0;
}
static uint32_t call(uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t result = 0;
    int32_t status = brighton_ios_gl_execute(context, slot, words, count, ios_transfer, NULL, &result);
    if (status) { fprintf(stderr, "slot %u returned %d\n", slot, status); exit(1); }
    return result;
}
#define CALL(slot, ...) call(slot, (const uint32_t[]){__VA_ARGS__}, sizeof((const uint32_t[]){__VA_ARGS__}) / 4)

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

static void pixel(uint8_t *out) {
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, out);
}

/* a quad of six vertices, repeated `quads` times: positions at `positions`, a 4 byte tint per vertex at `tints` */
static void fill(uint32_t positions, uint32_t tints, unsigned quads, uint8_t red, uint8_t green) {
    static const float quad[12] = {-1, -1, 1, -1, -1, 1, -1, 1, 1, -1, 1, 1};
    for (unsigned q = 0; q < quads; q++) {
        memcpy(memory.bytes + positions + q * sizeof(quad), quad, sizeof(quad));
        for (unsigned v = 0; v < 6; v++) {
            uint8_t *tint = memory.bytes + tints + (q * 6 + v) * 4;
            tint[0] = red; tint[1] = green; tint[2] = 7; tint[3] = 255;
        }
    }
}

int main(void) {
    memory.bytes = calloc(1, MEMORY);
    CHECK(memory.bytes);
    CHECK(brighton_ios_gl_create(0, &context) == 0 && brighton_ios_gl_current(context) == 0);
    GLuint program = CALL(597);
    CALL(598, program, shader(GL_VERTEX_SHADER, "attribute vec2 position;attribute vec4 tint;varying vec4 v;void main(){v=tint;gl_Position=vec4(position,0.0,1.0);}"));
    CALL(598, program, shader(GL_FRAGMENT_SHADER, "precision mediump float;varying vec4 v;void main(){gl_FragColor=v;}"));
    memcpy(memory.bytes + 0x2400, "position", 9);
    CALL(630, program, 0, 0x2400);
    memcpy(memory.bytes + 0x2400, "tint", 5);
    CALL(630, program, 1, 0x2400);
    CALL(599, program);
    CALL(600, program);
    CALL(335, 0, 0, 8, 8);
    CALL(512, 0);
    CALL(512, 1);
    const uint32_t positions = 0x10000, tints = 0x400000;
    uint8_t seen[4];

    brighton_stats_enable(1);
    /* many small draws: 6000 draws of about 150 bytes cross the end of the 256 KiB vertex ring three times */
    for (unsigned i = 0; i < 6000; i++) {
        fill(positions, tints, 1, (uint8_t)(i * 7), (uint8_t)(i * 13));
        CALL(511, 0, 2, GL_FLOAT, 0, 0, positions);
        CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, tints);
        CALL(65, GL_TRIANGLES, 0, 6);
        pixel(seen);
        if (seen[0] != (uint8_t)(i * 7) || seen[1] != (uint8_t)(i * 13)) {
            fprintf(stderr, "draw %u: pixel %u %u, wanted %u %u\n", i, seen[0], seen[1], (uint8_t)(i * 7), (uint8_t)(i * 13));
            return 1;
        }
    }

    uint64_t statistics[BRIGHTON_STAT_COUNT];
    brighton_stats_read(statistics, BRIGHTON_STAT_COUNT);
    CHECK(statistics[BRIGHTON_STAT_CLIENT_SCRATCH_GROWS] == 1);

    /* draws bigger than the starting ring grow it, in one call and again after a smaller one */
    for (unsigned round = 0; round < 3; round++) {
        const unsigned quads = round == 1 ? 3000 : 40000;
        const uint8_t red = (uint8_t)(50 + round * 60), green = (uint8_t)(200 - round * 30);
        fill(positions, tints, quads, red, green);
        CALL(511, 0, 2, GL_FLOAT, 0, 0, positions);
        CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, tints);
        CALL(65, GL_TRIANGLES, 0, quads * 6);
        pixel(seen);
        CHECK(seen[0] == red && seen[1] == green);
    }

    /* client indices: the element ring also wraps, and a draw can start in the middle of the vertex arrays */
    fill(positions, tints, 2, 90, 91);
    fill(positions + 48, tints + 24, 1, 200, 201);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, positions);
    CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, tints);
    for (unsigned i = 0; i < 70000; i++) {
        const uint16_t indices[6] = {6, 7, 8, 9, 10, 11};
        const uint16_t first[6] = {0, 1, 2, 3, 4, 5};
        const int which = (int)(i & 1);
        memcpy(memory.bytes + 0x300000, which ? indices : first, sizeof(indices));
        CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x300000);
        pixel(seen);
        if (seen[0] != (which ? 200 : 90) || seen[1] != (which ? 201 : 91)) { fprintf(stderr, "indexed draw %u: pixel %u %u\n", i, seen[0], seen[1]); return 1; }
    }
    /* interleaved attributes borrow one contiguous span and unaligned indices stay byte-safe */
    direct_spans = 1;
    const float points[12] = {-1, -1, 1, -1, -1, 1, -1, 1, 1, -1, 1, 1};
    for (unsigned i = 0; i < 6; i++) {
        memcpy(memory.bytes + positions + i * 12, points + i * 2, 8);
        const uint8_t tint[4] = {123, 234, 7, 255};
        memcpy(memory.bytes + positions + i * 12 + 8, tint, 4);
    }
    CALL(511, 0, 2, GL_FLOAT, 0, 12, positions);
    CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 12, positions + 8);
    uint32_t guest_pointer, guest_stride, guest_buffer;
    CALL(517, 1, GL_VERTEX_ATTRIB_ARRAY_POINTER, 0x2A40);
    memcpy(&guest_pointer, memory.bytes + 0x2A40, 4);
    CHECK(guest_pointer == positions + 8);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    CHECK(seen[0] == 123 && seen[1] == 234);
    const uint16_t borrowed_indices[6] = {0, 1, 2, 3, 4, 5};
    memcpy(memory.bytes + 0x300001, borrowed_indices, sizeof(borrowed_indices));
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x300001);
    pixel(seen);
    CHECK(seen[0] == 123 && seen[1] == 234);
    /* a vertex array object keeps its own attribute pointers. cocos2d draws its batches from vertex array objects and
       its other sprites from client arrays of the default one: a batch must show its buffers, whatever the client
       arrays set after its setup, and the default vertex array must still have its client arrays after a batch */
    direct_spans = 0;
    CALL(770, 1, 0x2A00);
    uint32_t vertex_array;
    memcpy(&vertex_array, memory.bytes + 0x2A00, 4);
    CALL(768, vertex_array);
    CALL(644, 2, 0x2A20);
    uint32_t vbo_positions, vbo_tints;
    memcpy(&vbo_positions, memory.bytes + 0x2A20, 4);
    memcpy(&vbo_tints, memory.bytes + 0x2A24, 4);
    fill(0x20000, 0x20100, 1, 200, 10);
    CALL(642, GL_ARRAY_BUFFER, vbo_positions);
    CALL(646, GL_ARRAY_BUFFER, 48, 0x20000, GL_STATIC_DRAW);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    CALL(512, 0);
    CALL(642, GL_ARRAY_BUFFER, vbo_tints);
    CALL(646, GL_ARRAY_BUFFER, 24, 0x20100, GL_STATIC_DRAW);
    CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, 0);
    CALL(512, 1);
    CALL(642, GL_ARRAY_BUFFER, 0);
    CALL(768, 0);
    /* the client arrays of the default vertex array come after, as a sprite drawn before the batch */
    fill(positions, tints, 1, 90, 91);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, positions);
    CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, tints);
    CALL(512, 0);
    CALL(512, 1);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    CHECK(seen[0] == 90 && seen[1] == 91);
    CALL(768, vertex_array);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    if (seen[0] != 200 || seen[1] != 10) { fprintf(stderr, "vertex array object draw: pixel %u %u, wanted 200 10\n", seen[0], seen[1]); return 1; }
    /* back in the default one nothing is specified again and the client bytes have changed since the draw above */
    CALL(768, 0);
    fill(positions, tints, 1, 33, 44);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    if (seen[0] != 33 || seen[1] != 44) { fprintf(stderr, "default vertex array draw: pixel %u %u, wanted 33 44\n", seen[0], seen[1]); return 1; }
    /* the ios (OES_vertex_array_object over es 2) draws client arrays and client indices with a vertex array object bound,
       es 3.1 refuses them there: the driver uploads them, and the attributes of another object are not touched */
    CALL(770, 1, 0x2A08);
    uint32_t other_array;
    memcpy(&other_array, memory.bytes + 0x2A08, 4);
    CALL(768, other_array);
    CALL(642, GL_ARRAY_BUFFER, 0);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, 0);
    fill(positions, tints, 1, 70, 71);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, positions);
    CALL(511, 1, 4, GL_UNSIGNED_BYTE, 1, 0, tints);
    CALL(512, 0);
    CALL(512, 1);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    if (seen[0] != 70 || seen[1] != 71) { fprintf(stderr, "client arrays under a vertex array object: pixel %u %u, wanted 70 71\n", seen[0], seen[1]); return 1; }
    CALL(517, 1, GL_VERTEX_ATTRIB_ARRAY_POINTER, 0x2A40);
    CALL(516, 1, GL_VERTEX_ATTRIB_ARRAY_STRIDE, 0x2A44);
    CALL(516, 1, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, 0x2A48);
    memcpy(&guest_pointer, memory.bytes + 0x2A40, 4);
    memcpy(&guest_stride, memory.bytes + 0x2A44, 4);
    memcpy(&guest_buffer, memory.bytes + 0x2A48, 4);
    CHECK(guest_pointer == tints && guest_stride == 0 && guest_buffer == 0);
    const uint16_t sequential[6] = {0, 1, 2, 3, 4, 5};
    memcpy(memory.bytes + 0x300000, sequential, sizeof(sequential));
    fill(positions, tints, 1, 55, 56);
    CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x300000);
    pixel(seen);
    if (seen[0] != 55 || seen[1] != 56) { fprintf(stderr, "client indices under a vertex array object: pixel %u %u, wanted 55 56\n", seen[0], seen[1]); return 1; }
    GLint element_binding = -1;
    glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &element_binding);
    CHECK(element_binding == 0);
    CALL(768, vertex_array);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    if (seen[0] != 200 || seen[1] != 10) { fprintf(stderr, "the first object's buffers after the other's client arrays: pixel %u %u, wanted 200 10\n", seen[0], seen[1]); return 1; }
    /* deleting the bound object leaves the default one, and its client arrays, bound */
    memcpy(memory.bytes + 0x2A0C, &vertex_array, 4);
    CALL(769, 1, 0x2A0C);
    fill(positions, tints, 1, 21, 22);
    CALL(65, GL_TRIANGLES, 0, 6);
    pixel(seen);
    if (seen[0] != 21 || seen[1] != 22) { fprintf(stderr, "default vertex array after a delete: pixel %u %u, wanted 21 22\n", seen[0], seen[1]); return 1; }
    CALL(768, 0);
    brighton_stats_read(statistics, BRIGHTON_STAT_COUNT);
    CHECK(statistics[BRIGHTON_STAT_CLIENT_DIRECT_BYTES] >= 144);
    CHECK(statistics[BRIGHTON_STAT_CLIENT_COPY_BYTES] > 0);
    CHECK(statistics[BRIGHTON_STAT_CLIENT_SCRATCH_GROWS] < 10);
    brighton_stats_enable(0);
    GLint element = -1, array = -1;
    glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &element);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &array);
    CHECK(element == 0 && array == 0);
    CHECK(glGetError() == GL_NO_ERROR);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    printf("client pointers, vertex array objects, growth and client indices passed\n");
    return 0;
}
