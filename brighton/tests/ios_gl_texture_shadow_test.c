#define _POSIX_C_SOURCE 200809L
#include <GLES3/gl31.h>
#include "brighton_ios_gl_fixed_state.h"
#include "brighton_stats.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expression) do { if (!(expression)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expression); exit(1); } } while (0)

static unsigned integer_queries, sample_queries, format_queries;
void __real_glGetIntegerv(GLenum, GLint *);
void __wrap_glGetIntegerv(GLenum name, GLint *value) {
    integer_queries++;
    if (name == GL_SAMPLES) sample_queries++;
    __real_glGetIntegerv(name, value);
}
void __real_glGetTexLevelParameteriv(GLenum, GLint, GLenum, GLint *);
void __wrap_glGetTexLevelParameteriv(GLenum target, GLint level, GLenum name, GLint *value) {
    if (name == GL_TEXTURE_INTERNAL_FORMAT) format_queries++;
    __real_glGetTexLevelParameteriv(target, level, name, value);
}

static int32_t read_name(void *owner, uint32_t access, uint32_t address, void *out, uint32_t count) {
    if ((access != BRIGHTON_GL_READ && access != BRIGHTON_GL_CHECK_READ) || address != 1 || count != 4) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(out, owner, count);
    return 0;
}

static void bind(struct brighton_client_arrays *arrays, unsigned unit, GLuint name) {
    glActiveTexture(GL_TEXTURE0 + unit);
    brighton_fixed_observe(arrays, 342, (const uint32_t[]){GL_TEXTURE0 + unit}, 1, NULL, NULL);
    glBindTexture(GL_TEXTURE_2D, name);
    CHECK(glGetError() == GL_NO_ERROR);
    brighton_fixed_observe(arrays, 5, (const uint32_t[]){GL_TEXTURE_2D, name}, 2, NULL, NULL);
}

static int32_t dispatch_memory(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count) {
    if (!address || (uint64_t)address + count > 65 || access > BRIGHTON_GL_CHECK_WRITE) return -9;
    if (access == BRIGHTON_GL_READ) memcpy(bytes, (uint8_t *)owner + address - 1, count);
    else if (access == BRIGHTON_GL_WRITE) memcpy((uint8_t *)owner + address - 1, bytes, count);
    return 0;
}

static uint32_t scalar(uint32_t context, uint32_t slot, const uint32_t *words, size_t count) {
    uint32_t output = 0;
    CHECK(brighton_ios_gl_scalar(context, slot, words, count, &output) == 0);
    return output;
}

static void dispatch_errors(void) {
    uint32_t context, output = 0;
    uint32_t memory[16] = {11, 12, 13, 14};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    GLuint textures[2];
    glGenTextures(2, textures);
    scalar(context, 5, (const uint32_t[]){GL_TEXTURE_2D, textures[0]}, 2);
    CHECK(brighton_ios_gl_execute(context, 305, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 1}, 3,
        dispatch_memory, memory, &output) == 0);
    glBindTexture(GL_TEXTURE_CUBE_MAP, textures[1]);
    /* an existing cube object cannot be rebound as 2d, the old crop must stay selected */
    scalar(context, 5, (const uint32_t[]){GL_TEXTURE_2D, textures[1]}, 2);
    CHECK(scalar(context, 102, NULL, 0) == GL_INVALID_OPERATION);
    memset(memory, 0, sizeof(memory));
    CHECK(brighton_ios_gl_execute(context, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 1}, 3,
        dispatch_memory, memory, &output) == 0);
    CHECK(memory[0] == 11 && memory[3] == 14);

    GLint units;
    glGetIntegerv(GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS, &units);
    CHECK(brighton_ios_gl_error(context, GL_INVALID_VALUE) == 0);
    scalar(context, 342, (const uint32_t[]){GL_TEXTURE0 + (uint32_t)units}, 1);
    uint32_t first_error = scalar(context, 102, NULL, 0), second_error = scalar(context, 102, NULL, 0);
    CHECK((first_error == GL_INVALID_ENUM && second_error == GL_INVALID_VALUE) ||
        (first_error == GL_INVALID_VALUE && second_error == GL_INVALID_ENUM));
    CHECK(scalar(context, 102, NULL, 0) == GL_NO_ERROR);
    memset(memory, 0, sizeof(memory));
    CHECK(brighton_ios_gl_execute(context, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 1}, 3,
        dispatch_memory, memory, &output) == 0);
    CHECK(memory[0] == 11 && memory[3] == 14);
    CHECK(brighton_ios_gl_error(context, GL_INVALID_VALUE) == 0);
    CHECK(brighton_ios_gl_execute(context, 59, (const uint32_t[]){UINT32_MAX, 1}, 2,
        dispatch_memory, memory, &output) == BRIGHTON_GL_ARGUMENT);
    CHECK(scalar(context, 102, NULL, 0) == GL_INVALID_VALUE);
    CHECK(glIsTexture(textures[0]));
    memory[0] = textures[0];
    CHECK(brighton_ios_gl_execute(context, 59, (const uint32_t[]){1, 1}, 2,
        dispatch_memory, memory, &output) == 0);
    CHECK(!glIsTexture(textures[0]));
    memset(memory, 255, sizeof(memory));
    CHECK(brighton_ios_gl_execute(context, 127, (const uint32_t[]){GL_TEXTURE_2D, 0x8B9D, 1}, 3,
        dispatch_memory, memory, &output) == 0);
    CHECK(!memory[0] && !memory[3]);
    glDeleteTextures(1, textures + 1);
    CHECK(brighton_ios_gl_destroy(context) == 0);
}

static uint64_t uniform_groups(void) {
    uint64_t values[BRIGHTON_STAT_COUNT];
    CHECK(brighton_stats_read(values, BRIGHTON_STAT_COUNT) == BRIGHTON_STAT_COUNT);
    return values[BRIGHTON_STAT_FIXED_UNIFORM_GROUPS];
}

static void uniform_value(const char *name, const float *expected, unsigned count) {
    GLint program = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &program);
    GLint location = glGetUniformLocation((GLuint)program, name);
    CHECK(location >= 0 && count <= 16);
    float actual[16] = {0};
    glGetUniformfv((GLuint)program, location, actual);
    CHECK(!memcmp(actual, expected, count * sizeof(float)));
}

static void uniform_cache_test(void) {
    uint32_t context = 0;
    struct brighton_client_arrays arrays = {0};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    CHECK(brighton_ios_gl_extra_initialize(&arrays.extra, eglGetCurrentDisplay(), NULL,
        (const char *)glGetString(GL_EXTENSIONS)) == 0);
    bind(&arrays, 0, 0);
    struct brighton_fixed *state = arrays.fixed;
    CHECK(state);
    brighton_stats_enable(1);
    CHECK(fixed_use_program(state, &arrays) == 0);
    uint64_t before = uniform_groups();
    CHECK(before > 0);
    CHECK(fixed_use_program(state, &arrays) == 0 && uniform_groups() == before);
    state->modelview[0][12] = 0.25f;
    CHECK(fixed_use_program(state, &arrays) == 0 && uniform_groups() == before + 1);
    uniform_value("u_mvp", state->modelview[0], 16);
    /* a second program gets its own values, returning to the first must update its stale matrices */
    state->cap[CAP_FOG] = 1;
    state->fog_mode = 0x2601;
    CHECK(fixed_use_program(state, &arrays) == 0);
    state->modelview[0][12] = 0.5f;
    state->fog_color[1] = 0.75f;
    CHECK(fixed_use_program(state, &arrays) == 0);
    uniform_value("u_mvp", state->modelview[0], 16);
    uniform_value("u_fog_color", state->fog_color, 4);
    state->cap[CAP_FOG] = 0;
    CHECK(fixed_use_program(state, &arrays) == 0);
    uniform_value("u_mvp", state->modelview[0], 16);
    state->cap[CAP_FOG] = 1;
    CHECK(fixed_use_program(state, &arrays) == 0);
    before = uniform_groups();
    CHECK(fixed_use_program(state, &arrays) == 0 && uniform_groups() == before);
    /* lighting and material values stay with each program too */
    state->cap[CAP_LIGHTING] = state->cap[CAP_LIGHT0] = 1;
    CHECK(fixed_use_program(state, &arrays) == 0);
    before = uniform_groups();
    CHECK(fixed_use_program(state, &arrays) == 0 && uniform_groups() == before);
    state->light[0].diffuse[0] = 0.25f;
    state->material.diffuse[1] = 0.5f;
    CHECK(fixed_use_program(state, &arrays) == 0 && uniform_groups() == before + 2);
    uniform_value("u_light_diffuse[0]", state->light[0].diffuse, 4);
    uniform_value("u_mat_diffuse", state->material.diffuse, 4);
    CHECK(glGetError() == GL_NO_ERROR);
    glUseProgram(0);
    brighton_client_arrays_release(&arrays);
    CHECK(brighton_ios_gl_extra_release(&arrays.extra) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    brighton_stats_enable(0);
}

int main(void) {
    uint32_t context, child;
    struct brighton_client_arrays parent_arrays = {0}, child_arrays = {0};
    CHECK(brighton_ios_gl_create(0, &context) == 0);
    CHECK(brighton_ios_gl_extra_initialize(&parent_arrays.extra, eglGetCurrentDisplay(), NULL,
        (const char *)glGetString(GL_EXTENSIONS)) == 0);
    GLuint name;
    glGenTextures(1, &name);
    bind(&parent_arrays, 0, name);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 1, 1, 0, GL_RGB, GL_UNSIGNED_BYTE, NULL);
    brighton_gl_texture_note(&parent_arrays, GL_TEXTURE_2D, 0, 0);
    struct fixed_texture *old = fixed_texture_at(parent_arrays.fixed, 0);
    unsigned queries_before = format_queries;
    GLint old_format = fixed_texture_format(parent_arrays.fixed, 0);
    CHECK(old_format == GL_RGB || old_format == GL_RGB8);
    CHECK(format_queries == queries_before + 1);
    queries_before = integer_queries;
    for (unsigned i = 0; i < 100; i++) {
        bind(&parent_arrays, 0, name);
        CHECK(fixed_texture_format(parent_arrays.fixed, 0) == old_format);
    }
    CHECK(integer_queries == queries_before && format_queries == 1);

    bind(&parent_arrays, 1, name);
    CHECK(fixed_texture_at(parent_arrays.fixed, 1) == old);
    CHECK(old->references == 2 && fixed_texture_format(parent_arrays.fixed, 1) == old_format);
    CHECK(format_queries == 1);
    bind(&parent_arrays, 1, 0);
    CHECK(fixed_texture_format(parent_arrays.fixed, 1) == 0 && format_queries == 1);
    CHECK(old->references == 1);
    bind(&parent_arrays, 0, name);

    /* a storage change through es2 is visible to the es1 object in another context */
    CHECK(brighton_ios_gl_create(context, &child) == 0);
    CHECK(brighton_ios_gl_extra_initialize(&child_arrays.extra, eglGetCurrentDisplay(), &parent_arrays.extra,
        (const char *)glGetString(GL_EXTENSIONS)) == 0);
    bind(&child_arrays, 0, name);
    CHECK(fixed_texture_at(child_arrays.fixed, 0) == old && old->references == 2);
    bind(&child_arrays, 5, name);
    CHECK(old->references == 3);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    brighton_gl_texture_note(&child_arrays, GL_TEXTURE_2D, 0, GL_RGBA);
    CHECK(fixed_texture_format(child_arrays.fixed, 0) == GL_RGBA && format_queries == 1);
    bind(&child_arrays, 5, 0);
    bind(&child_arrays, 0, name);
    CHECK(old->references == 2);
    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(fixed_texture_format(parent_arrays.fixed, 0) == GL_RGBA && format_queries == 1);
    brighton_gl_texture_note(&parent_arrays, GL_TEXTURE_2D, 1, 0);
    CHECK(old->format_known);
    brighton_gl_texture_note(&parent_arrays, GL_TEXTURE_CUBE_MAP, 0, 0);
    CHECK(old->format_known);
    brighton_gl_texture_note(&parent_arrays, GL_TEXTURE_2D, 0, 0);
    CHECK(!old->format_known);
    CHECK(fixed_texture_format(parent_arrays.fixed, 0) != 0 && format_queries == 2);
    old_format = old->format;
    CHECK(brighton_ios_gl_current(child) == 0);
    bind(&child_arrays, 5, name);
    CHECK(old->references == 3);
    CHECK(brighton_ios_gl_current(context) == 0);

    /* deleting a name releases this context's binding, the other context keeps its storage */
    glDeleteTextures(1, &name);
    brighton_fixed_observe(&parent_arrays, 59, (const uint32_t[]){1, 1}, 2, read_name, &name);
    CHECK(!old->live && old->references == 2);
    CHECK(fixed_texture_at(parent_arrays.fixed, 0)->name == 0);
    bind(&parent_arrays, 0, name);
    struct fixed_texture *fresh = fixed_texture_at(parent_arrays.fixed, 0);
    CHECK(fresh != old && fresh->live && fresh->references == 1);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 1, 1, 0, GL_RGB, GL_UNSIGNED_BYTE, NULL);
    brighton_gl_texture_note(&parent_arrays, GL_TEXTURE_2D, 0, GL_RGB);
    CHECK(fixed_texture_format(parent_arrays.fixed, 0) == GL_RGB);
    CHECK(brighton_ios_gl_current(child) == 0);
    CHECK(fixed_texture_at(child_arrays.fixed, 0) == old);
    CHECK(fixed_texture_format(child_arrays.fixed, 0) == old_format);
    CHECK(old->references == 2 && format_queries == 2);
    brighton_gl_texture_note(&child_arrays, GL_TEXTURE_2D, 0, GL_RGBA);
    CHECK(old->format == GL_RGBA && fresh->format == GL_RGB);
    glBindTexture(GL_TEXTURE_2D, 0);
    glBindTexture(GL_TEXTURE_2D, name);
    queries_before = integer_queries;
    brighton_gl_texture_restore(&child_arrays, 5);
    CHECK(integer_queries == queries_before);
    CHECK(fixed_texture_at(child_arrays.fixed, 5) == fresh && old->references == 1 && fresh->references == 2);
    bind(&child_arrays, 5, 0);
    CHECK(old->references == 1);
    bind(&child_arrays, 0, name);
    CHECK(fixed_texture_at(child_arrays.fixed, 0) == fresh && !old->references && fresh->references == 2);

    CHECK(brighton_ios_gl_current(context) == 0);
    CHECK(fixed_samples(parent_arrays.fixed) == 0);
    CHECK(brighton_ios_gl_current(child) == 0);
    unsigned samples_before = sample_queries;
    CHECK(fixed_samples(child_arrays.fixed) == 0);
    CHECK(fixed_samples(child_arrays.fixed) == 0 && sample_queries == samples_before + 1);
    GLuint framebuffer, renderbuffer;
    glGenFramebuffers(1, &framebuffer);
    glGenRenderbuffers(1, &renderbuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
    glRenderbufferStorageMultisample(GL_RENDERBUFFER, 4, GL_RGBA8, 4, 4);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    brighton_fixed_samples_invalidate(&child_arrays);
    CHECK(fixed_samples(child_arrays.fixed) >= 4);
    CHECK(fixed_samples(child_arrays.fixed) >= 4 && sample_queries == samples_before + 2);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    brighton_fixed_samples_invalidate(&child_arrays);
    CHECK(fixed_samples(child_arrays.fixed) == 0 && sample_queries == samples_before + 3);
    CHECK(brighton_ios_gl_current(context) == 0);
    samples_before = sample_queries;
    CHECK(fixed_samples(parent_arrays.fixed) == 0 && sample_queries == samples_before + 1);
    CHECK(brighton_ios_gl_current(child) == 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteRenderbuffers(1, &renderbuffer);
    CHECK(glGetError() == GL_NO_ERROR);
    brighton_client_arrays_release(&child_arrays);
    CHECK(brighton_ios_gl_extra_release(&child_arrays.extra) == 0);
    CHECK(fresh->references == 1);
    CHECK(brighton_ios_gl_destroy(child) == 0);
    CHECK(brighton_ios_gl_current(context) == 0);
    glDeleteTextures(1, &name);
    brighton_client_arrays_release(&parent_arrays);
    CHECK(brighton_ios_gl_extra_release(&parent_arrays.extra) == 0);
    CHECK(brighton_ios_gl_destroy(context) == 0);
    dispatch_errors();
    uniform_cache_test();
    puts("texture formats, binding queries, shared deletion, framebuffer samples and dispatch errors passed");
    return 0;
}
