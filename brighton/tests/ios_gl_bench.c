/* cost of the ios gl driver per call on the host: guest calls go through brighton_ios_gl_execute exactly as the
   hooks make them, with a pbuffer as the target. run it before and after a driver change, same machine */
#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include <GLES2/gl2ext.h>
#include <EGL/egl.h>
#include "brighton_ios_gl.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct ios_memory { uint8_t bytes[65536]; uint32_t writable; };

static int32_t ios_transfer(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    struct ios_memory *memory = owner;
    if (!memory || access > 3 || (uint64_t)address + count > sizeof(memory->bytes)) return -9;
    if ((access == BRIGHTON_GL_WRITE || access == BRIGHTON_GL_CHECK_WRITE) && (uint64_t)address + count > memory->writable) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(bytes, memory->bytes + address, count);
    else if (access == BRIGHTON_GL_WRITE) memcpy(memory->bytes + address, bytes, count);
    return 0;
}

static struct ios_memory memory = {.writable = 32768};
static uint32_t context;

static uint32_t call(uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t result = 0;
    int32_t status = brighton_ios_gl_execute(context, slot, words, count, ios_transfer, &memory, &result);
    if (status) { fprintf(stderr, "slot %u returned %d\n", slot, status); exit(1); }
    return result;
}
#define CALL(slot, ...) call(slot, (const uint32_t[]){__VA_ARGS__}, sizeof((const uint32_t[]){__VA_ARGS__}) / 4)
#define CALL0(slot) call(slot, NULL, 0)

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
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

/* the scenario really drew: the quad covers the pbuffer, so its one pixel holds the uniform colour */
static const char *last_check = "";
/* linked with tests/ios_gl_count.c the host gl calls of each row are listed under it */
extern void brighton_count_print(unsigned iterations) __attribute__((weak));
static void clear_target(void) {
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
}
static int drew(int textured);
static int drew(int textured) {
    uint8_t pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    return textured ? pixel[3] != 0 : (pixel[0] > 40 && pixel[0] < 62 && pixel[1] > 95 && pixel[1] < 110 && pixel[2] > 145 && pixel[2] < 160);
}
static void report(const char *name, unsigned iterations, unsigned calls, uint64_t started) {
    glFinish();
    uint64_t spent = now() - started;
    printf("%-38s %8.0f ns per call  %8.0f ns per iteration (%u calls each) %s\n", name, (double)spent / iterations / calls,
        (double)spent / iterations, calls, last_check);
    last_check = "";
    if (brighton_count_print) brighton_count_print(iterations);
}

int main(int argc, char **argv) {
    const unsigned N = argc > 2 ? (unsigned)atoi(argv[2]) : 40000;
    const char *only = argc > 1 && strcmp(argv[1], "all") ? argv[1] : NULL;
#define RUN(name) (!only || !strcmp(only, name))
    if (brighton_ios_gl_create(0, &context) != 0 || brighton_ios_gl_current(context) != 0) { fputs("no host gl\n", stderr); return 1; }
    printf("renderer %s\n", glGetString(GL_RENDERER));
    GLuint program = CALL0(597);
    CALL(598, program, shader(GL_VERTEX_SHADER, "attribute vec2 position;void main(){gl_Position=vec4(position,0.0,1.0);}"));
    CALL(598, program, shader(GL_FRAGMENT_SHADER, "precision mediump float;uniform vec4 color;void main(){gl_FragColor=color;}"));
    memcpy(memory.bytes + 0x2400, "position", 9);
    CALL(630, program, 0, 0x2400);
    CALL(599, program);
    memcpy(memory.bytes + 0x2400, "color", 6);
    GLint color = (GLint)CALL(625, program, 0x2400);
    const float rgba[4] = {0.2f, 0.4f, 0.6f, 1.0f};
    memcpy(memory.bytes + 0x2500, rgba, sizeof(rgba));
    const float quad[12] = {-1, -1, 1, -1, -1, 1, -1, 1, 1, -1, 1, 1};
    memcpy(memory.bytes + 0x3000, quad, sizeof(quad));
    const uint16_t indices[6] = {0, 1, 2, 3, 4, 5};
    memcpy(memory.bytes + 0x3100, indices, sizeof(indices));
    CALL(335, 0, 0, 64, 64);
    uint64_t started;

    /* the same work straight on the host gl: what is left over in the rows below is the driver */
    started = now();
    for (unsigned i = 0; i < N; i++) { glEnable(GL_BLEND); glDisable(GL_BLEND); }
    report("direct host glEnable + glDisable", N, 2, started);
    {
        GLuint buffer;
        glGenBuffers(1, &buffer);
        glBindBuffer(GL_ARRAY_BUFFER, buffer);
        glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STATIC_DRAW);
        GLuint vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
        glEnableVertexAttribArray(0);
        glUseProgram(program);
        started = now();
        for (unsigned i = 0; i < N; i++) glDrawArrays(GL_TRIANGLES, 0, 6);
        report("direct host glDrawArrays (vbo)", N, 1, started);
        GLuint stream;
        glGenBuffers(1, &stream);
        glBindBuffer(GL_ARRAY_BUFFER, stream);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
        started = now();
        for (unsigned i = 0; i < N; i++) { glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STREAM_DRAW); glDrawArrays(GL_TRIANGLES, 0, 6); }
        report("direct host stream bufferData + draw", N, 1, started);
        /* the ring of the driver without the driver: what the host gpu charges for writing a buffer it is still reading */
        static const unsigned sizes[] = {4096, 16384, 65536, 262144};
        for (unsigned size_index = 0; size_index < 4; size_index++) for (unsigned map = 0; map < 2; map++) {
            const unsigned ring = sizes[size_index], step = 48;
            char name[64];
            snprintf(name, sizeof(name), "direct host %uk ring %s + draw", ring / 1024, map ? "map" : "subdata");
            glBufferData(GL_ARRAY_BUFFER, ring, NULL, GL_STREAM_DRAW);
            unsigned at = 0;
            started = now();
            for (unsigned i = 0; i < N; i++) {
                if (at + step > ring) { glBufferData(GL_ARRAY_BUFFER, ring, NULL, GL_STREAM_DRAW); at = 0; }
                if (map) {
                    void *mapped = glMapBufferRange(GL_ARRAY_BUFFER, at, sizeof(quad), GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_RANGE_BIT | GL_MAP_UNSYNCHRONIZED_BIT);
                    if (mapped) memcpy(mapped, quad, sizeof(quad));
                    glUnmapBuffer(GL_ARRAY_BUFFER);
                } else glBufferSubData(GL_ARRAY_BUFFER, at, sizeof(quad), quad);
                glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, (const void *)(uintptr_t)at);
                glDrawArrays(GL_TRIANGLES, 0, 6);
                at += step;
            }
            report(name, N, 1, started);
        }
        {
            /* a pool of small stores written in turn, each one is idle again before it is written */
            GLuint pool[16];
            glGenBuffers(16, pool);
            for (unsigned i = 0; i < 16; i++) { glBindBuffer(GL_ARRAY_BUFFER, pool[i]); glBufferData(GL_ARRAY_BUFFER, 4096, NULL, GL_STREAM_DRAW); }
            started = now();
            for (unsigned i = 0; i < N; i++) {
                glBindBuffer(GL_ARRAY_BUFFER, pool[i & 15]);
                glBufferSubData(GL_ARRAY_BUFFER, 0, sizeof(quad), quad);
                glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
                glDrawArrays(GL_TRIANGLES, 0, 6);
            }
            report("direct host pool of 16 x 4k + draw", N, 1, started);
            glDeleteBuffers(16, pool);
        }
        {
            /* no host buffer at all: with the default vertex array the host driver reads client memory itself at the draw */
            const uint16_t client_indices[6] = {0, 1, 2, 3, 4, 5};
            glBindVertexArray(0);
            glBindBuffer(GL_ARRAY_BUFFER, 0);
            glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
            glEnableVertexAttribArray(0);
            glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, quad);
            started = now();
            for (unsigned i = 0; i < N; i++) glDrawArrays(GL_TRIANGLES, 0, 6);
            report("direct host client pointer + draw", N, 1, started);
            started = now();
            for (unsigned i = 0; i < N; i++) glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, client_indices);
            report("direct host client pointer + client indices", N, 1, started);
            glDisableVertexAttribArray(0);
        }
        {
            /* persistent coherent store: the host gpu reads what the cpu wrote, nothing is copied by the driver */
            PFNGLBUFFERSTORAGEEXTPROC storage = (PFNGLBUFFERSTORAGEEXTPROC)eglGetProcAddress("glBufferStorageEXT");
            if (storage) {
                const unsigned ring = 262144, step = 48, flags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT_EXT | GL_MAP_COHERENT_BIT_EXT;
                GLuint persistent;
                glGenBuffers(1, &persistent);
                glBindVertexArray(vao);
                glBindBuffer(GL_ARRAY_BUFFER, persistent);
                storage(GL_ARRAY_BUFFER, ring, NULL, flags);
                uint8_t *base = glMapBufferRange(GL_ARRAY_BUFFER, 0, ring, flags);
                if (base) {
                    unsigned at = 0;
                    started = now();
                    for (unsigned i = 0; i < N; i++) {
                        if (at + step > ring) at = 0;
                        memcpy(base + at, quad, sizeof(quad));
                        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, (const void *)(uintptr_t)at);
                        glDrawArrays(GL_TRIANGLES, 0, 6);
                        at += step;
                    }
                    report("direct host persistent ring + draw (unfenced)", N, 1, started);
                    glUnmapBuffer(GL_ARRAY_BUFFER);
                }
                glBindBuffer(GL_ARRAY_BUFFER, 0);
                glBindVertexArray(0);
                glDeleteBuffers(1, &persistent);
            }
        }
        glBindVertexArray(0);
        glUseProgram(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    /* state calls only */
    started = now();
    for (unsigned i = 0; i < N; i++) { CALL(72, 0xBE2); CALL(63, 0xBE2); }
    report("glEnable + glDisable", N, 2, started);

    /* es2, vertex buffer */
    CALL(600, program);
    CALL(644, 1, 0x2A00);
    uint32_t vbo, ebo;
    memcpy(&vbo, memory.bytes + 0x2A00, 4);
    CALL(642, GL_ARRAY_BUFFER, vbo);
    CALL(646, GL_ARRAY_BUFFER, sizeof(quad), 0x3000, GL_STATIC_DRAW);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    CALL(512, 0);
    CALL(644, 1, 0x2A04);
    memcpy(&ebo, memory.bytes + 0x2A04, 4);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, ebo);
    CALL(646, GL_ELEMENT_ARRAY_BUFFER, sizeof(indices), 0x3100, GL_STATIC_DRAW);
    clear_target();
    started = now();
    for (unsigned i = 0; i < N; i++) { CALL(613, (uint32_t)color, 1, 0x2500); CALL(65, GL_TRIANGLES, 0, 6); }
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 vbo: uniform + glDrawArrays", N, 2, started);
    clear_target();
    started = now();
    for (unsigned i = 0; i < N; i++) CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 vbo: glDrawElements (ebo)", N, 1, started);

    /* es2, client array */
    CALL(642, GL_ARRAY_BUFFER, 0);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, 0);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0x3000);
    clear_target();
    started = now();
    if (RUN("arrays-client")) for (unsigned i = 0; i < N; i++) { CALL(613, (uint32_t)color, 1, 0x2500); CALL(65, GL_TRIANGLES, 0, 6); }
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 client array: uniform + draw", N, 2, started);
    clear_target();
    started = now();
    if (RUN("elements-client")) for (unsigned i = 0; i < N; i++) CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0x3100);
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 client array: glDrawElements", N, 1, started);

    /* es2, the sprite batch of cocos2d: a vertex array object holds the buffers and is bound for each draw */
    CALL(770, 1, 0x2A08);
    uint32_t batch;
    memcpy(&batch, memory.bytes + 0x2A08, 4);
    CALL(768, batch);
    CALL(642, GL_ARRAY_BUFFER, vbo);
    CALL(512, 0);
    CALL(511, 0, 2, GL_FLOAT, 0, 0, 0);
    CALL(642, GL_ELEMENT_ARRAY_BUFFER, ebo);
    CALL(768, 0);
    CALL(642, GL_ARRAY_BUFFER, 0);
    clear_target();
    started = now();
    for (unsigned i = 0; i < N; i++) { CALL(768, batch); CALL(67, GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0); CALL(768, 0); }
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 vao: bind + glDrawElements + unbind", N, 3, started);
    /* the sprites between two batches: client arrays of the default object, pointed at again for every sprite */
    clear_target();
    started = now();
    for (unsigned i = 0; i < N; i++) { CALL(511, 0, 2, GL_FLOAT, 0, 0, 0x3000); CALL(65, GL_TRIANGLES, 0, 6); }
    last_check = drew(0) ? "pixel ok" : "NO PIXEL";
    report("es2 client array after a vao: pointer + draw", N, 2, started);

    /* es1, textured client arrays */
    CALL(600, 0);
    CALL(512 + 0, 0);
    CALL(98, 1, 0x2A10);
    uint32_t texture;
    memcpy(&texture, memory.bytes + 0x2A10, 4);
    CALL(5, GL_TEXTURE_2D, texture);
    memset(memory.bytes + 0x4000, 0x80, 64);
    CALL(301, GL_TEXTURE_2D, 0, GL_RGBA, 4, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0x4000);
    CALL(304, GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    CALL(73, 0x8074);
    CALL(73, 0x8078);
    CALL(72, GL_TEXTURE_2D);
    CALL(334, 2, GL_FLOAT, 0, 0x3000);
    CALL(289, 2, GL_FLOAT, 0, 0x3000);
    clear_target();
    started = now();
    for (unsigned i = 0; i < N; i++) { CALL(5, GL_TEXTURE_2D, texture); CALL(65, GL_TRIANGLES, 0, 6); }
    last_check = drew(1) ? "pixel ok" : "NO PIXEL";
    report("es1 textured: bind + draw", N, 2, started);
    return 0;
}
