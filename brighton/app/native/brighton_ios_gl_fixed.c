#include "brighton_ios_gl_fixed_state.h"
#include <GLES3/gl31.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PI 3.14159265358979f

/* the ES1 api in terms of the state the shader generator reads, see brighton_ios_gl_fixed.h */

static float word_float(uint32_t word) {
    float result;
    memcpy(&result, &word, sizeof(result));
    return result;
}

/* 16.16 fixed point of the x calls */
static float fixed_float(uint32_t word) {
    return (float)(int32_t)word / 65536.0f;
}

static float clamp01(float value) {
    return value < 0 ? 0 : value > 1 ? 1 : value;
}

static void identity(float *m) {
    memset(m, 0, 16 * sizeof(float));
    m[0] = m[5] = m[10] = m[15] = 1;
}

static void bind_texture(struct brighton_fixed *state, unsigned unit, GLuint name);

static struct brighton_fixed *state_of(struct brighton_client_arrays *arrays) {
    if (arrays->fixed) return arrays->fixed;
    struct brighton_fixed *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    GLint units = 0;
    glGetIntegerv(GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS, &units);
    if (units < FIXED_UNITS || units > FIXED_TEXTURE_NAMES) { free(state); return NULL; }
    state->binding_units = (unsigned)units;
    state->bound_texture = calloc(state->binding_units, sizeof(*state->bound_texture));
    state->bound_names = calloc(state->binding_units, sizeof(*state->bound_names));
    if (!state->bound_texture || !state->bound_names) {
        free(state->bound_texture); free(state->bound_names); free(state); return NULL;
    }
    state->textures = brighton_gl_fixed_textures(&arrays->extra);
    if (!state->textures) { free(state->bound_texture); free(state->bound_names); free(state); return NULL; }
    for (unsigned i = 0; i < FIXED_PALETTE_MATRICES; i++) identity(state->palette[i]);
    state->matrix_mode = GLF_MODELVIEW;
    state->active_unit = arrays->active_unit < FIXED_UNITS ? arrays->active_unit : 0;
    state->native_unit = arrays->active_unit;
    identity(state->modelview[0]);
    identity(state->projection[0]);
    for (int unit = 0; unit < FIXED_UNITS; unit++) {
        identity(state->texture[unit][0]);
        state->texcoord[unit][3] = 1;
        struct fixed_env *env = &state->env[unit];
        env->mode = env->combine_rgb = env->combine_alpha = 0x2100;
        env->source_rgb[0] = env->source_alpha[0] = 0x1702;
        env->source_rgb[1] = env->source_alpha[1] = 0x8578;
        env->source_rgb[2] = env->source_alpha[2] = 0x8576;
        env->operand_rgb[0] = env->operand_rgb[1] = 0x300;
        env->operand_rgb[2] = 0x302;
        for (int i = 0; i < 3; i++) env->operand_alpha[i] = 0x302;
        env->scale_rgb = env->scale_alpha = 1;
    }
    state->color[0] = state->color[1] = state->color[2] = state->color[3] = 1;
    state->normal[2] = 1;
    for (int i = 0; i < FIXED_LIGHTS; i++) {
        struct fixed_light *light = &state->light[i];
        light->ambient[3] = light->diffuse[3] = light->specular[3] = 1;
        if (i == 0) {
            for (int c = 0; c < 3; c++) light->diffuse[c] = light->specular[c] = 1;
        }
        light->position[2] = 1;
        light->direction[2] = -1;
        light->cutoff = 180;
        light->constant = 1;
    }
    for (int c = 0; c < 4; c++) state->material.ambient[c] = c < 3 ? 0.2f : 1;
    for (int c = 0; c < 4; c++) state->material.diffuse[c] = c < 3 ? 0.8f : 1;
    state->material.specular[3] = state->material.emission[3] = 1;
    for (int c = 0; c < 4; c++) state->model_ambient[c] = c < 3 ? 0.2f : 1;
    state->fog_mode = 0x800;
    state->fog_density = 1;
    state->fog_end = 1;
    state->alpha_func = 0x207;
    state->point_size = 1;
    state->point_max = 256;
    state->point_threshold = 1;
    state->point_fade[0] = 1;
    state->shade_model = 0x1D01;
    state->logic_op = 0x1503;
    state->logic_supported = brighton_gl_has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_shader_framebuffer_fetch");
    GLfloat range[2] = {1, 1};
    glGetFloatv(GL_ALIASED_POINT_SIZE_RANGE, range);
    state->smooth_point_max = fmaxf(1, floorf(range[1]) - 2);
    state->geometry_supported = brighton_gl_has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_geometry_shader");
    state->cap[CAP_MULTISAMPLE] = 1;
    state->multisample_supported = brighton_gl_has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_multisample_compatibility");
    state->clip_supported = brighton_gl_has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_clip_cull_distance");
    /* host fixture setup may predate the first guest call, afterwards binds are observed */
    GLint active = 0;
    glGetIntegerv(GL_ACTIVE_TEXTURE, &active);
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) {
        GLint name = 0;
        glActiveTexture(GL_TEXTURE0 + unit);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &name);
        bind_texture(state, unit, (GLuint)name);
    }
    glActiveTexture((GLenum)active);
    arrays->fixed = state;
    return state;
}

int brighton_fixed_prepare(struct brighton_client_arrays *arrays) {
    return state_of(arrays) ? 0 : BRIGHTON_GL_CAPACITY;
}

int brighton_fixed_copy_attributes(struct brighton_client_arrays *destination, const struct brighton_client_arrays *source) {
    struct brighton_fixed *dst = state_of(destination);
    const struct brighton_fixed *src = source->fixed;
    if (!dst || !src) return BRIGHTON_GL_CAPACITY;
    /* gliCopyAttributes copies server attribute groups, never matrix stacks or client arrays */
    dst->matrix_mode = src->matrix_mode;
    memcpy(dst->color, src->color, sizeof(dst->color));
    memcpy(dst->normal, src->normal, sizeof(dst->normal));
    memcpy(dst->texcoord, src->texcoord, sizeof(dst->texcoord));
    memcpy(dst->cap, src->cap, sizeof(dst->cap));
    memcpy(dst->light, src->light, sizeof(dst->light));
    memcpy(dst->model_ambient, src->model_ambient, sizeof(dst->model_ambient));
    dst->material = src->material;
    dst->fog_mode = src->fog_mode;
    dst->alpha_func = src->alpha_func;
    dst->fog_density = src->fog_density;
    dst->fog_start = src->fog_start;
    dst->fog_end = src->fog_end;
    memcpy(dst->fog_color, src->fog_color, sizeof(dst->fog_color));
    dst->alpha_ref = src->alpha_ref;
    memcpy(dst->env, src->env, sizeof(dst->env));
    dst->point_size = src->point_size;
    dst->point_min = src->point_min;
    dst->point_max = src->point_max;
    dst->point_threshold = src->point_threshold;
    memcpy(dst->point_fade, src->point_fade, sizeof(dst->point_fade));
    dst->shade_model = src->shade_model;
    dst->light_model_two_side = src->light_model_two_side;
    memcpy(dst->clip, src->clip, sizeof(dst->clip));
    dst->logic_op = src->logic_op;
    dst->palette_index = src->palette_index;
    memcpy(dst->default_texture.crop, src->default_texture.crop, sizeof(dst->default_texture.crop));
    dst->default_texture.generate_mipmap = src->default_texture.generate_mipmap;
    if (dst->clip_supported) for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) {
        if (dst->cap[CAP_CLIP0 + i]) glEnable(GL_CLIP_DISTANCE0_EXT + i);
        else glDisable(GL_CLIP_DISTANCE0_EXT + i);
    }
    if (dst->multisample_supported) {
        if (dst->cap[CAP_MULTISAMPLE]) glEnable(GLF_MULTISAMPLE);
        else glDisable(GLF_MULTISAMPLE);
        if (dst->cap[CAP_SAMPLE_ALPHA_TO_ONE]) glEnable(GLF_SAMPLE_ALPHA_TO_ONE);
        else glDisable(GLF_SAMPLE_ALPHA_TO_ONE);
    }
    return 0;
}

int brighton_fixed_copy_texture_parameters(struct brighton_client_arrays *destination, const struct brighton_client_arrays *source, unsigned unit) {
    struct fixed_texture *src = fixed_texture_at(source->fixed, unit);
    struct fixed_texture *dst = fixed_texture_at(destination->fixed, unit);
    if (!src || !dst) return BRIGHTON_GL_CAPACITY;
    memcpy(dst->crop, src->crop, sizeof(dst->crop));
    dst->generate_mipmap = src->generate_mipmap;
    return 0;
}

void brighton_fixed_release(struct brighton_client_arrays *arrays) {
    if (!arrays->fixed) return;
    for (unsigned i = 0; i < arrays->fixed->binding_units; i++) if (arrays->fixed->bound_texture[i]) arrays->fixed->bound_texture[i]->references--;
    fixed_release_programs(arrays->fixed);
    if (arrays->fixed->draw_texture_buffer) glDeleteBuffers(1, &arrays->fixed->draw_texture_buffer);
    if (arrays->fixed->draw_texture_array) glDeleteVertexArrays(1, &arrays->fixed->draw_texture_array);
    free(arrays->fixed->bound_texture);
    free(arrays->fixed->bound_names);
    free(arrays->fixed);
    arrays->fixed = NULL;
}

/* deleted textures retain their ES1 parameters while another context still has the object bound */
struct fixed_texture *fixed_texture_at(struct brighton_fixed *state, unsigned unit) {
    if (unit >= state->binding_units) return NULL;
    struct fixed_texture *bound = state->bound_texture[unit];
    if (bound) return bound;
    GLuint name = state->bound_names[unit];
    if (!name) return &state->default_texture;
    struct fixed_texture *empty = NULL;
    for (unsigned i = 0; i < FIXED_TEXTURE_NAMES; i++) {
        struct fixed_texture *object = &state->textures->objects[i];
        if (object->live && object->name == name) { bound = object; break; }
        if (!object->live && !object->references && !empty) empty = object;
    }
    if (!bound) {
        if (!empty) return NULL;
        memset(empty, 0, sizeof(*empty));
        bound = empty;
        bound->name = name;
        bound->live = 1;
    }
    bound->references++;
    state->bound_texture[unit] = bound;
    return bound;
}

static struct fixed_texture *bound_texture(struct brighton_fixed *state) {
    return state->native_unit < FIXED_UNITS ? fixed_texture_at(state, state->native_unit) : NULL;
}

static void bind_texture(struct brighton_fixed *state, unsigned unit, GLuint name) {
    if (unit >= state->binding_units) return;
    struct fixed_texture *old = state->bound_texture[unit];
    if (old && old->live && old->name == name) return;
    if (old) old->references--;
    state->bound_texture[unit] = NULL;
    state->bound_names[unit] = name;
    (void)fixed_texture_at(state, unit);
}

GLint fixed_texture_format(struct brighton_fixed *state, unsigned unit) {
    struct fixed_texture *texture = fixed_texture_at(state, unit);
    if (!texture || !texture->name) return 0;
    if (!texture->format_known) {
        glActiveTexture(GL_TEXTURE0 + unit);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_INTERNAL_FORMAT, &texture->format);
        glActiveTexture(GL_TEXTURE0 + state->native_unit);
        texture->format_known = 1;
    }
    return texture->format;
}

void brighton_gl_texture_note(struct brighton_client_arrays *arrays, GLenum target, GLint level, GLint format) {
    if (target != GL_TEXTURE_2D || level != 0) return;
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return;
    struct fixed_texture *texture = fixed_texture_at(state, arrays->active_unit);
    if (!texture) return;
    texture->format = format;
    texture->format_known = format != 0;
}

void brighton_gl_texture_restore(struct brighton_client_arrays *arrays, uint32_t unit) {
    struct brighton_fixed *state = arrays->fixed;
    if (!state || unit >= state->binding_units) return;
    struct fixed_texture *old = state->bound_texture[unit];
    if (old && !old->live) bind_texture(state, unit, old->name);
}

void brighton_fixed_samples_invalidate(struct brighton_client_arrays *arrays) {
    /* renderbuffer storage can change an attachment in another shared context */
    struct brighton_fixed_textures *textures = brighton_gl_fixed_textures(&arrays->extra);
    if (textures) textures->sample_generation++;
    if (arrays->fixed) arrays->fixed->samples_known = 0;
}

GLint fixed_samples(struct brighton_fixed *state) {
    if (!state->samples_known || state->sample_generation != state->textures->sample_generation) {
        glGetIntegerv(GL_SAMPLES, &state->samples);
        state->sample_generation = state->textures->sample_generation;
        state->samples_known = 1;
    }
    return state->samples;
}

static int read_words(brighton_gl_memory memory, void *owner, uint32_t address, uint32_t *out, uint32_t count) {
    return brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, address, out, count * 4);
}

static int read_floats(brighton_gl_memory memory, void *owner, uint32_t address, float *out, uint32_t count, int fixed) {
    uint32_t words[16];
    if (count > 16) return BRIGHTON_GL_ARGUMENT;
    int result = read_words(memory, owner, address, words, count);
    for (uint32_t i = 0; i < count && !result; i++) out[i] = fixed ? fixed_float(words[i]) : word_float(words[i]);
    return result;
}

static int write_words(brighton_gl_memory memory, void *owner, uint32_t address, const void *values, uint32_t count) {
    return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address, (void *)values, count * 4);
}

/* a matrix operation is the current matrix times the operand */
static void apply(struct brighton_fixed *state, const float *operand) {
    float *current = fixed_current_matrix(state);
    fixed_matrix_multiply(current, current, operand);
}

static int apply_translate(struct brighton_fixed *state, float x, float y, float z) {
    float m[16];
    identity(m);
    m[12] = x; m[13] = y; m[14] = z;
    apply(state, m);
    return 0;
}

static int apply_scale(struct brighton_fixed *state, float x, float y, float z) {
    float m[16];
    identity(m);
    m[0] = x; m[5] = y; m[10] = z;
    apply(state, m);
    return 0;
}

static int apply_rotate(struct brighton_fixed *state, float angle, float x, float y, float z) {
    const float length = sqrtf(x * x + y * y + z * z);
    if (length == 0) return 0;
    x /= length; y /= length; z /= length;
    const float radians = angle * PI / 180.0f, c = cosf(radians), s = sinf(radians), t = 1 - c;
    float m[16];
    identity(m);
    m[0] = t * x * x + c;     m[4] = t * x * y - s * z; m[8] = t * x * z + s * y;
    m[1] = t * x * y + s * z; m[5] = t * y * y + c;     m[9] = t * y * z - s * x;
    m[2] = t * x * z - s * y; m[6] = t * y * z + s * x; m[10] = t * z * z + c;
    apply(state, m);
    return 0;
}

static int apply_frustum(struct brighton_fixed *state, float l, float r, float b, float t, float n, float f) {
    if (n <= 0 || f <= 0 || l == r || b == t || n == f) return BRIGHTON_GL_ARGUMENT;
    float m[16] = {0};
    m[0] = 2 * n / (r - l); m[5] = 2 * n / (t - b);
    m[8] = (r + l) / (r - l); m[9] = (t + b) / (t - b); m[10] = -(f + n) / (f - n); m[11] = -1;
    m[14] = -2 * f * n / (f - n);
    apply(state, m);
    return 0;
}

static int apply_ortho(struct brighton_fixed *state, float l, float r, float b, float t, float n, float f) {
    if (l == r || b == t || n == f) return BRIGHTON_GL_ARGUMENT;
    float m[16];
    identity(m);
    m[0] = 2 / (r - l); m[5] = 2 / (t - b); m[10] = -2 / (f - n);
    m[12] = -(r + l) / (r - l); m[13] = -(t + b) / (t - b); m[14] = -(f + n) / (f - n);
    apply(state, m);
    return 0;
}

static int push_matrix(struct brighton_fixed *state) {
    float *current = fixed_current_matrix(state);
    switch (state->matrix_mode) {
    case GLF_PROJECTION:
        if (state->projection_top + 1 >= FIXED_PROJECTION_DEPTH) return BRIGHTON_GL_ARGUMENT;
        memcpy(state->projection[state->projection_top + 1], current, 64);
        state->projection_top++;
        break;
    case GLF_TEXTURE: {
        unsigned *top = &state->texture_top[state->active_unit];
        if (*top + 1 >= FIXED_TEXTURE_DEPTH) return BRIGHTON_GL_ARGUMENT;
        memcpy(state->texture[state->active_unit][*top + 1], current, 64);
        (*top)++;
        break;
    }
    default:
        if (state->modelview_top + 1 >= FIXED_MODELVIEW_DEPTH) return BRIGHTON_GL_ARGUMENT;
        memcpy(state->modelview[state->modelview_top + 1], current, 64);
        state->modelview_top++;
    }
    return 0;
}

static int pop_matrix(struct brighton_fixed *state) {
    unsigned *top = state->matrix_mode == GLF_PROJECTION ? &state->projection_top :
        state->matrix_mode == GLF_TEXTURE ? &state->texture_top[state->active_unit] : &state->modelview_top;
    if (!*top) return BRIGHTON_GL_ARGUMENT;
    (*top)--;
    return 0;
}

/* index of an array name among the six attributes, texture coordinates follow the client unit */
static int array_attribute(const struct brighton_fixed *state, uint32_t name) {
    switch (name) {
    case GLF_VERTEX_ARRAY: return BRIGHTON_ATTRIB_POSITION;
    case GLF_NORMAL_ARRAY: return BRIGHTON_ATTRIB_NORMAL;
    case GLF_COLOR_ARRAY: return BRIGHTON_ATTRIB_COLOR;
    case GLF_TEXTURE_COORD_ARRAY: return BRIGHTON_ATTRIB_TEXCOORD0 + (int)state->client_unit;
    case 0x8844: return BRIGHTON_ATTRIB_MATRIX_INDEX;
    case 0x86AD: return BRIGHTON_ATTRIB_WEIGHT;
    case GLF_POINT_SIZE_ARRAY: return BRIGHTON_ATTRIB_POINT_SIZE;
    default: return -1;
    }
}

static int cap_of(unsigned active_unit, uint32_t name) {
    if (name >= GLF_CLIP_PLANE0 && name < GLF_CLIP_PLANE0 + FIXED_CLIP_PLANES) return CAP_CLIP0 + (int)(name - GLF_CLIP_PLANE0);
    if (name >= GLF_LIGHT0 && name < GLF_LIGHT0 + FIXED_LIGHTS) return CAP_LIGHT0 + (int)(name - GLF_LIGHT0);
    switch (name) {
    case GL_TEXTURE_2D: return active_unit < FIXED_UNITS ? CAP_TEXTURE0 + (int)active_unit : -1;
    case 0x8840: return CAP_PALETTE;
    case GLF_LIGHTING: return CAP_LIGHTING;
    case GLF_FOG: return CAP_FOG;
    case GLF_ALPHA_TEST: return CAP_ALPHA_TEST;
    case GLF_COLOR_MATERIAL: return CAP_COLOR_MATERIAL;
    case GLF_NORMALIZE: return CAP_NORMALIZE;
    case GLF_RESCALE_NORMAL: return CAP_RESCALE_NORMAL;
    case GLF_POINT_SPRITE: return CAP_POINT_SPRITE;
    case GLF_LINE_SMOOTH: return CAP_LINE_SMOOTH;
    case GLF_POINT_SMOOTH: return CAP_POINT_SMOOTH;
    case GLF_MULTISAMPLE: return CAP_MULTISAMPLE;
    case GLF_SAMPLE_ALPHA_TO_ONE: return CAP_SAMPLE_ALPHA_TO_ONE;
    case GLF_COLOR_LOGIC_OP: return CAP_COLOR_LOGIC_OP;
    default: return -1;
    }
}

static int is_enum_param(uint32_t pname, uint32_t target) {
    if (target == GLF_TEXTURE_ENV) return pname != GLF_TEXTURE_ENV_COLOR && pname != 0x8573 && pname != 0x0D1C;
    return pname == 0xB65;
}

/* glTexEnv of the active unit, value is a float for scale and colour parameters, else an enumerant */
static int tex_env(struct brighton_fixed *state, uint32_t target, uint32_t pname, const float *values, uint32_t count) {
    struct fixed_env *env = &state->env[state->active_unit];
    if (target == GLF_POINT_SPRITE) {
        if (pname != GLF_POINT_SPRITE_COORD_REPLACE) return BRIGHTON_GL_ARGUMENT;
        env->coord_replace = values[0] != 0;
        return 0;
    }
    if (target != GLF_TEXTURE_ENV) return BRIGHTON_GL_ARGUMENT;
    const uint32_t value = (uint32_t)values[0];
    switch (pname) {
    case GLF_TEXTURE_ENV_MODE:
        if (value != 0x2100 && value != 0x1E01 && value != 0x2101 && value != 0x104 && value != 0xBE2 && value != 0x8570) return BRIGHTON_GL_ARGUMENT;
        env->mode = value;
        return 0;
    case GLF_TEXTURE_ENV_COLOR:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        for (int i = 0; i < 4; i++) env->color[i] = clamp01(values[i]);
        return 0;
    case 0x8571: env->combine_rgb = value; return 0;
    case 0x8572: env->combine_alpha = value; return 0;
    case 0x8580: case 0x8581: case 0x8582: env->source_rgb[pname - 0x8580] = value; return 0;
    case 0x8588: case 0x8589: case 0x858A: env->source_alpha[pname - 0x8588] = value; return 0;
    case 0x8590: case 0x8591: case 0x8592: env->operand_rgb[pname - 0x8590] = value; return 0;
    case 0x8598: case 0x8599: case 0x859A: env->operand_alpha[pname - 0x8598] = value; return 0;
    case 0x8573: case 0x0D1C:
        if (values[0] != 1 && values[0] != 2 && values[0] != 4) return BRIGHTON_GL_ARGUMENT;
        if (pname == 0x8573) env->scale_rgb = values[0]; else env->scale_alpha = values[0];
        return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

static int light_value(struct brighton_fixed *state, uint32_t light_name, uint32_t pname, const float *values, uint32_t count) {
    if (light_name < GLF_LIGHT0 || light_name >= GLF_LIGHT0 + FIXED_LIGHTS) return BRIGHTON_GL_ARGUMENT;
    struct fixed_light *light = &state->light[light_name - GLF_LIGHT0];
    const float *mv = state->modelview[state->modelview_top];
    switch (pname) {
    case 0x1200: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(light->ambient, values, 16); return 0;
    case 0x1201: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(light->diffuse, values, 16); return 0;
    case 0x1202: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(light->specular, values, 16); return 0;
    case 0x1203:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        for (int row = 0; row < 4; row++) light->position[row] = mv[row] * values[0] + mv[4 + row] * values[1] + mv[8 + row] * values[2] + mv[12 + row] * values[3];
        return 0;
    case 0x1204:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        for (int row = 0; row < 3; row++) light->direction[row] = mv[row] * values[0] + mv[4 + row] * values[1] + mv[8 + row] * values[2];
        {
            const float length = sqrtf(light->direction[0] * light->direction[0] + light->direction[1] * light->direction[1] + light->direction[2] * light->direction[2]);
            if (length > 0) for (int row = 0; row < 3; row++) light->direction[row] /= length;
        }
        return 0;
    case 0x1205: if (values[0] < 0 || values[0] > 128) return BRIGHTON_GL_ARGUMENT; light->exponent = values[0]; return 0;
    case 0x1206: if ((values[0] < 0 || values[0] > 90) && values[0] != 180) return BRIGHTON_GL_ARGUMENT; light->cutoff = values[0]; return 0;
    case 0x1207: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; light->constant = values[0]; return 0;
    case 0x1208: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; light->linear = values[0]; return 0;
    case 0x1209: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; light->quadratic = values[0]; return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

static int material_value(struct brighton_fixed *state, uint32_t face, uint32_t pname, const float *values, uint32_t count) {
    if (face != 0x408) return BRIGHTON_GL_ARGUMENT;
    struct fixed_material *material = &state->material;
    switch (pname) {
    case 0x1200: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(material->ambient, values, 16); return 0;
    case 0x1201: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(material->diffuse, values, 16); return 0;
    case 0x1602:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        memcpy(material->ambient, values, 16);
        memcpy(material->diffuse, values, 16);
        return 0;
    case 0x1202: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(material->specular, values, 16); return 0;
    case 0x1600: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(material->emission, values, 16); return 0;
    case 0x1601: if (values[0] < 0 || values[0] > 128) return BRIGHTON_GL_ARGUMENT; material->shininess = values[0]; return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

static int light_model(struct brighton_fixed *state, uint32_t pname, const float *values, uint32_t count) {
    switch (pname) {
    case 0xB53: if (count != 4) return BRIGHTON_GL_ARGUMENT; memcpy(state->model_ambient, values, 16); return 0;
    case 0xB52: state->light_model_two_side = values[0] != 0; return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

static int fog_value(struct brighton_fixed *state, uint32_t pname, const float *values, uint32_t count) {
    switch (pname) {
    case 0xB65:
        if ((uint32_t)values[0] != 0x800 && (uint32_t)values[0] != 0x801 && (uint32_t)values[0] != 0x2601) return BRIGHTON_GL_ARGUMENT;
        state->fog_mode = (uint32_t)values[0];
        return 0;
    case 0xB62: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; state->fog_density = values[0]; return 0;
    case 0xB63: state->fog_start = values[0]; return 0;
    case 0xB64: state->fog_end = values[0]; return 0;
    case 0xB66: if (count != 4) return BRIGHTON_GL_ARGUMENT; for (int i = 0; i < 4; i++) state->fog_color[i] = clamp01(values[i]); return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

static int point_parameter(struct brighton_fixed *state, uint32_t pname, const float *values, uint32_t count) {
    switch (pname) {
    case 0x8126: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; state->point_min = values[0]; return 0;
    case 0x8127: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; state->point_max = values[0]; return 0;
    case 0x8128: if (values[0] < 0) return BRIGHTON_GL_ARGUMENT; state->point_threshold = values[0]; return 0;
    case 0x8129:
        if (count != 3 || values[0] < 0 || values[1] < 0 || values[2] < 0) return BRIGHTON_GL_ARGUMENT;
        memcpy(state->point_fade, values, 12);
        return 0;
    default: return BRIGHTON_GL_ARGUMENT;
    }
}

/* number of values a parameter of the light, material, fog or environment calls takes */
static uint32_t light_width(uint32_t pname) { return pname <= 0x1203 ? 4 : pname == 0x1204 ? 3 : 1; }
static uint32_t material_width(uint32_t pname) { return pname == 0x1601 ? 1 : 4; }
static uint32_t env_width(uint32_t target, uint32_t pname) { return target == GLF_TEXTURE_ENV && pname == GLF_TEXTURE_ENV_COLOR ? 4 : 1; }
static uint32_t fog_width(uint32_t pname) { return pname == 0xB66 ? 4 : 1; }

/* glTexEnv, glFog, glLight, glMaterial and glLightModel in all their forms: `vector` says the values are
   behind a pointer, `integer` that a scalar is a plain integer (the i calls), `fixed` the 16.16 forms */
static int parameter_call(struct brighton_fixed *state, uint32_t kind, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, int vector, int integer, int fixed) {
    const uint32_t leading = kind == 'l' || kind == 'm' || kind == 'e' ? 1 : 0;
    if (count != leading + 2) return BRIGHTON_GL_ARGUMENT;
    const uint32_t pname = words[leading];
    uint32_t width = 1;
    if (kind == 'l') width = light_width(pname);
    else if (kind == 'm') width = material_width(pname);
    else if (kind == 'e') width = env_width(words[0], pname);
    else if (kind == 'f') width = fog_width(pname);
    else if (kind == 'g') width = pname == 0xB53 ? 4 : 1;
    else width = pname == 0x8129 ? 3 : 1;
    const int enumerated = kind == 'e' ? is_enum_param(pname, words[0]) : kind == 'f' ? pname == 0xB65 : 0;
    uint32_t raw[4] = {0};
    int result = 0;
    if (vector) result = read_words(memory, owner, words[leading + 1], raw, width);
    else raw[0] = words[leading + 1];
    if (result) return result;
    /* the i forms are integers, the f forms floats, the x forms 16.16 except for an enumerant, which is the integer */
    float values[4];
    for (uint32_t i = 0; i < width; i++) {
        if (integer || (fixed && enumerated)) values[i] = (float)(int32_t)raw[i];
        else values[i] = fixed ? fixed_float(raw[i]) : word_float(raw[i]);
    }
    switch (kind) {
    case 'l': return light_value(state, words[0], pname, values, width);
    case 'm': return material_value(state, words[0], pname, values, width);
    case 'e': return tex_env(state, words[0], pname, values, width);
    case 'f': return fog_value(state, pname, values, width);
    case 'g': return light_model(state, pname, values, width);
    default: return point_parameter(state, pname, values, width);
    }
}

static int get_parameter(struct brighton_fixed *state, uint32_t slot, const uint32_t *words, brighton_gl_memory memory, void *owner) {
    float values[4] = {0};
    uint32_t width = 1;
    const uint32_t pname = words[1];
    if (slot == 105 || slot == 856) {
        if (words[0] < GLF_LIGHT0 || words[0] >= GLF_LIGHT0 + FIXED_LIGHTS || pname < 0x1200 || pname > 0x1209) return BRIGHTON_GL_ARGUMENT;
        const struct fixed_light *light = &state->light[words[0] - GLF_LIGHT0];
        width = light_width(pname);
        const float *source[10] = {light->ambient, light->diffuse, light->specular, light->position, light->direction, &light->exponent, &light->cutoff, &light->constant, &light->linear, &light->quadratic};
        memcpy(values, source[pname - 0x1200], width * 4);
    } else if (slot == 110 || slot == 857) {
        if (words[0] != GL_FRONT && words[0] != GL_BACK) return BRIGHTON_GL_ARGUMENT;
        const struct fixed_material *material = &state->material;
        width = material_width(pname);
        const float *source = pname == 0x1200 || pname == 0x1602 ? material->ambient : pname == 0x1201 ? material->diffuse :
            pname == 0x1202 ? material->specular : pname == 0x1600 ? material->emission : pname == 0x1601 ? &material->shininess : NULL;
        if (!source) return BRIGHTON_GL_ARGUMENT;
        memcpy(values, source, width * 4);
    } else {
        const struct fixed_env *env = &state->env[state->active_unit];
        if (words[0] == GLF_POINT_SPRITE && pname == GLF_POINT_SPRITE_COORD_REPLACE) values[0] = env->coord_replace;
        else if (words[0] != GLF_TEXTURE_ENV) return BRIGHTON_GL_ARGUMENT;
        else switch (pname) {
        case GLF_TEXTURE_ENV_MODE: values[0] = (float)env->mode; break;
        case GLF_TEXTURE_ENV_COLOR: width = 4; memcpy(values, env->color, 16); break;
        case 0x8571: values[0] = (float)env->combine_rgb; break;
        case 0x8572: values[0] = (float)env->combine_alpha; break;
        case 0x8573: values[0] = env->scale_rgb; break;
        case 0x0D1C: values[0] = env->scale_alpha; break;
        case 0x8580: case 0x8581: case 0x8582: values[0] = (float)env->source_rgb[pname - 0x8580]; break;
        case 0x8588: case 0x8589: case 0x858A: values[0] = (float)env->source_alpha[pname - 0x8588]; break;
        case 0x8590: case 0x8591: case 0x8592: values[0] = (float)env->operand_rgb[pname - 0x8590]; break;
        case 0x8598: case 0x8599: case 0x859A: values[0] = (float)env->operand_alpha[pname - 0x8598]; break;
        default: return BRIGHTON_GL_ARGUMENT;
        }
    }
    uint32_t out[4];
    for (uint32_t i = 0; i < width; i++) {
        if (slot == 856 || slot == 857 || slot == 858) out[i] = slot == 858 && is_enum_param(pname, words[0]) ? (uint32_t)values[i] : (uint32_t)brighton_gl_fixed_value(values[i]);
        else if (slot == 119) out[i] = (uint32_t)(int32_t)lroundf(values[i]);
        else memcpy(&out[i], &values[i], 4);
    }
    return write_words(memory, owner, words[2], out, width);
}

static int set_pointer(struct brighton_client_arrays *arrays, struct brighton_fixed *state, int attribute, uint32_t size, uint32_t type,
    uint32_t stride, uint32_t pointer) {
    (void)state;
    const int normalized = (attribute == BRIGHTON_ATTRIB_COLOR && type == GL_UNSIGNED_BYTE) ||
        (attribute == BRIGHTON_ATTRIB_NORMAL && (type == GL_BYTE || type == GL_SHORT));
    return brighton_gl_attrib_pointer(arrays, (uint32_t)attribute, size, type, normalized, stride, pointer);
}

/* ES1 sets the current texture coordinate of a unit, a target of 0x84C0 is unit 0 */
static int multi_texcoord(struct brighton_fixed *state, uint32_t target, const float *values) {
    if (target < 0x84C0 || target >= 0x84C0 + FIXED_UNITS) return BRIGHTON_GL_ARGUMENT;
    memcpy(state->texcoord[target - 0x84C0], values, 16);
    return 0;
}

static int enable_cap(struct brighton_client_arrays *arrays, uint32_t slot, uint32_t name, uint32_t *output) {
    const int cap = cap_of(arrays->active_unit, name);
    if (cap < 0) return BRIGHTON_GL_UNSUPPORTED;
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    if (((cap >= CAP_CLIP0 && cap <= CAP_CLIP5) && !state->clip_supported) ||
        (cap == CAP_COLOR_LOGIC_OP && !state->logic_supported)) {
        /* native enum acceptance does not guarantee that the generated shader can implement the state */
        if (slot == 72) arrays->extra.error = GL_INVALID_ENUM;
        *output = 0;
        return 0;
    }
    if (slot == 72 && ((cap == CAP_LINE_SMOOTH && !state->geometry_supported) || (cap == CAP_SAMPLE_ALPHA_TO_ONE && !state->multisample_supported))) return BRIGHTON_GL_UNSUPPORTED;
    if (slot == 63 && cap == CAP_MULTISAMPLE && !state->multisample_supported) {
        if (fixed_samples(state)) return BRIGHTON_GL_UNSUPPORTED;
    }
    if (slot == 143) *output = state->cap[cap];
    else {
        state->cap[cap] = slot == 72;
        if ((cap >= CAP_CLIP0 && cap <= CAP_CLIP5) ||
            ((cap == CAP_MULTISAMPLE || cap == CAP_SAMPLE_ALPHA_TO_ONE) && state->multisample_supported)) {
            if (slot == 72) glEnable(name); else glDisable(name);
        }
    }
    return 0;
}

/* the slots of calls that exist in es1 only, or in es1 with another argument form: no es2 context reaches them */
static int is_es1_slot(uint32_t slot) {
    switch (slot) {
    case 1: case 37: case 43: case 51: case 64: case 73: case 91: case 92: case 105: case 110: case 115: case 118: case 119:
    case 146: case 147: case 150: case 151: case 157: case 159: case 161: case 170: case 171: case 174: case 176: case 182:
    case 188: case 199: case 205: case 210: case 248: case 250: case 253: case 289: case 290: case 291: case 292: case 293:
    case 309: case 334: case 341: case 369: case 540: case 541:
    case 886: case 887: case 888: case 889: case 890: case 891: case 892: case 893: case 894: case 895: case 896: case 897:
    case 844: case 845: case 853: case 854: case 855: case 856: case 857: case 858: case 859:
    case 840: case 841: case 843: case 846: case 848: case 849: case 850: case 851: case 852: case 860: case 861: case 862:
    case 863: case 864: case 865: case 866: case 867: case 868: case 869: case 870: case 871: case 872: case 873: case 874:
    case 875: case 876: case 877: case 878: case 879: case 880: case 881: case 882: case 883: case 884: case 885:
        return 1;
    default:
        return 0;
    }
}

/* a clip equation is stored in eye space, using the inverse transpose at the time of the call */
static int clip_equation(struct brighton_fixed *state, uint32_t plane, const float *equation) {
    double work[4][5];
    const float *mv = state->modelview[state->modelview_top];
    for (unsigned row = 0; row < 4; row++) {
        for (unsigned col = 0; col < 4; col++) work[row][col] = mv[row * 4 + col];
        work[row][4] = equation[row];
    }
    for (unsigned col = 0; col < 4; col++) {
        unsigned pivot = col;
        for (unsigned row = col + 1; row < 4; row++) if (fabs(work[row][col]) > fabs(work[pivot][col])) pivot = row;
        if (work[pivot][col] == 0) return BRIGHTON_GL_ARGUMENT;
        for (unsigned i = 0; i < 5; i++) { double v = work[col][i]; work[col][i] = work[pivot][i]; work[pivot][i] = v; }
        double divisor = work[col][col];
        for (unsigned i = col; i < 5; i++) work[col][i] /= divisor;
        for (unsigned row = 0; row < 4; row++) if (row != col) {
            double multiplier = work[row][col];
            for (unsigned i = col; i < 5; i++) work[row][i] -= multiplier * work[col][i];
        }
    }
    for (unsigned row = 0; row < 4; row++) state->clip[plane][row] = (float)work[row][4];
    return 0;
}

static int texture_crop(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words,
    size_t count, brighton_gl_memory memory, void *owner) {
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    if (words[0] != GL_TEXTURE_2D) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    struct fixed_texture *texture = bound_texture(state);
    if (!texture) return BRIGHTON_GL_CAPACITY;
    GLint *crop = texture->crop;
    uint32_t raw[4];
    int query = slot == 126 || slot == 127 || slot == 859;
    if (query) {
        for (unsigned i = 0; i < 4; i++) {
            if (slot == 126) { float value = (float)crop[i]; memcpy(raw + i, &value, 4); }
            else raw[i] = slot == 859 ? (uint32_t)brighton_gl_fixed_value((float)crop[i]) : (uint32_t)crop[i];
        }
        return write_words(memory, owner, words[2], raw, 4);
    }
    if (slot != 303 && slot != 305 && slot != 879) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
    int result = read_words(memory, owner, words[2], raw, 4);
    if (!result) for (unsigned i = 0; i < 4; i++) {
        if (slot == 305) crop[i] = (GLint)raw[i];
        else {
            double value = slot == 303 ? word_float(raw[i]) : fixed_float(raw[i]);
            crop[i] = isnan(value) ? 0 : value >= INT32_MAX ? INT32_MAX : value <= INT32_MIN ? INT32_MIN : (GLint)llround(value);
        }
    }
    return result;
}

static int draw_texture(struct brighton_client_arrays *arrays, struct brighton_fixed *state, const float *rectangle) {
    for (unsigned i = 0; i < 5; i++) if (!isfinite(rectangle[i])) return BRIGHTON_GL_ARGUMENT;
    if (rectangle[3] <= 0 || rectangle[4] <= 0) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
    GLint viewport[4], active = 0, vao = 0, buffer = 0, program = 0;
    glGetIntegerv(GL_VIEWPORT, viewport);
    if (!viewport[2] || !viewport[3]) return 0;
    glGetIntegerv(GL_ACTIVE_TEXTURE, &active);
    float vertices[4][8] = {{0}};
    int result = 0;
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) if (state->cap[CAP_TEXTURE0 + unit]) {
        GLint width = 0, height = 0, level = 0;
        glActiveTexture(GL_TEXTURE0 + unit);
        struct fixed_texture *texture = fixed_texture_at(state, unit);
        if (!texture) { result = BRIGHTON_GL_CAPACITY; break; }
        glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, &level);
        if (texture->name) {
            glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_WIDTH, &width);
            glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_HEIGHT, &height);
        }
        const GLint *crop = texture->crop;
        for (unsigned i = 0; i < 4; i++) {
            vertices[i][4 + unit * 2] = ((float)crop[0] + (i & 1 ? (float)crop[2] : 0)) / (width ? (float)width : 1);
            vertices[i][5 + unit * 2] = ((float)crop[1] + (i & 2 ? (float)crop[3] : 0)) / (height ? (float)height : 1);
        }
    }
    glActiveTexture((GLenum)active);
    if (result) return result;
    for (unsigned i = 0; i < 4; i++) {
        vertices[i][0] = ((rectangle[0] - viewport[0]) + (i & 1 ? rectangle[3] : 0)) * 2 / viewport[2] - 1;
        vertices[i][1] = ((rectangle[1] - viewport[1]) + (i & 2 ? rectangle[4] : 0)) * 2 / viewport[3] - 1;
        vertices[i][2] = clamp01(rectangle[2]) * 2 - 1;
        vertices[i][3] = 1;
    }
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &vao);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &buffer);
    glGetIntegerv(GL_CURRENT_PROGRAM, &program);
    GLfloat current[8][4];
    for (unsigned i = 1; i < 8; i++) glGetVertexAttribfv(i, GL_CURRENT_VERTEX_ATTRIB, current[i]);
    GLboolean cull = glIsEnabled(GL_CULL_FACE), offset = glIsEnabled(GL_POLYGON_OFFSET_FILL);
    glDisable(GL_CULL_FACE);
    glDisable(GL_POLYGON_OFFSET_FILL);
    for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) if (state->cap[CAP_CLIP0 + i]) glDisable(GLF_CLIP_PLANE0 + i);
    if (!state->draw_texture_array) glGenVertexArrays(1, &state->draw_texture_array);
    if (!state->draw_texture_buffer) glGenBuffers(1, &state->draw_texture_buffer);
    glBindVertexArray(state->draw_texture_array);
    glBindBuffer(GL_ARRAY_BUFFER, state->draw_texture_buffer);
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STREAM_DRAW);
    glVertexAttribPointer(BRIGHTON_ATTRIB_POSITION, 4, GL_FLOAT, GL_FALSE, 8 * sizeof(float), NULL);
    glEnableVertexAttribArray(BRIGHTON_ATTRIB_POSITION);
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) {
        glVertexAttribPointer(BRIGHTON_ATTRIB_TEXCOORD0 + unit, 2, GL_FLOAT, GL_FALSE, 8 * sizeof(float), (const void *)(uintptr_t)((4 + unit * 2) * sizeof(float)));
        glEnableVertexAttribArray(BRIGHTON_ATTRIB_TEXCOORD0 + unit);
    }
    glVertexAttrib4fv(BRIGHTON_ATTRIB_COLOR, state->color);
    state->drawing_texture = 1;
    result = fixed_use_program(state, arrays);
    if (!result) glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    brighton_fixed_end(arrays);
    state->drawing_texture = 0;
    glUseProgram((GLuint)program);
    glBindVertexArray((GLuint)vao);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)buffer);
    for (unsigned i = 1; i < 8; i++) glVertexAttrib4fv(i, current[i]);
    if (cull) glEnable(GL_CULL_FACE);
    if (offset) glEnable(GL_POLYGON_OFFSET_FILL);
    for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) if (state->cap[CAP_CLIP0 + i]) glEnable(GLF_CLIP_PLANE0 + i);
    return result;
}

static int draw_texture_call(struct brighton_client_arrays *arrays, struct brighton_fixed *state, uint32_t slot,
    const uint32_t *words, size_t count, brighton_gl_memory memory, void *owner) {
    int vector = slot == 893 || slot == 894 || slot == 895 || slot == 897;
    if (count != (vector ? 1u : 5u)) return BRIGHTON_GL_ARGUMENT;
    uint32_t raw[5];
    int short_value = slot == 890 || slot == 893, fixed = slot == 892 || slot == 895, floating = slot == 896 || slot == 897;
    if (vector && short_value) {
        int16_t small[5];
        int result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[0], small, sizeof(small));
        if (result) return result;
        for (unsigned i = 0; i < 5; i++) raw[i] = (uint32_t)(int32_t)small[i];
    } else if (vector) {
        int result = read_words(memory, owner, words[0], raw, 5);
        if (result) return result;
    } else memcpy(raw, words, sizeof(raw));
    float rectangle[5];
    for (unsigned i = 0; i < 5; i++) rectangle[i] = fixed ? fixed_float(raw[i]) : floating ? word_float(raw[i]) : short_value ? (float)(int16_t)raw[i] : (float)(int32_t)raw[i];
    return draw_texture(arrays, state, rectangle);
}

int brighton_fixed_call(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, uint32_t *output) {
    if ((slot == 126 || slot == 127 || (slot >= 302 && slot <= 305) || slot == 878 || slot == 879 || slot == 859) &&
        count == 3 && words[1] == 0x8B9D) return texture_crop(arrays, slot, words, count, memory, owner);
    switch (slot) {
    case 63: case 72: case 143: {
        if (count != 1) return BRIGHTON_GL_UNSUPPORTED;
        if (slot == 143) {
            struct brighton_fixed *state = state_of(arrays);
            if (!state) return BRIGHTON_GL_CAPACITY;
            int attribute = array_attribute(state, words[0]);
            if (attribute >= 0) { *output = state->array_enabled[attribute]; return 0; }
        }
        return enable_cap(arrays, slot, words[0], output);
    }
    case 128: /* glHint of the targets es1 has and es2 lacks */
        if (count != 2 || (words[0] != 0xC50 && words[0] != 0xC51 && words[0] != 0xC52 && words[0] != 0xC54)) return BRIGHTON_GL_UNSUPPORTED;
        return 0;
    case 126: case 127: {
        if (count != 3 || words[1] != GLF_GENERATE_MIPMAP) return BRIGHTON_GL_UNSUPPORTED;
        struct brighton_fixed *state = state_of(arrays);
        if (!state) return BRIGHTON_GL_CAPACITY;
        if (words[0] != GL_TEXTURE_2D) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        struct fixed_texture *texture = bound_texture(state);
        if (!texture) return BRIGHTON_GL_CAPACITY;
        uint32_t value = texture->generate_mipmap;
        if (slot == 126) { float floating = (float)value; memcpy(&value, &floating, 4); }
        return write_words(memory, owner, words[2], &value, 1);
    }
    case 302: case 304: case 303: case 305: case 878: case 879: {
        /* GENERATE_MIPMAP is a texture parameter of es1, es2 has glGenerateMipmap for it */
        if (count != 3 || words[1] != GLF_GENERATE_MIPMAP) break;
        uint32_t value = words[2];
        if (slot == 303 || slot == 305 || slot == 879) {
            int result = brighton_gl_transfer(memory, owner, BRIGHTON_GL_READ, words[2], &value, 4);
            if (result) return result;
        }
        struct brighton_fixed *state = state_of(arrays);
        if (!state) return BRIGHTON_GL_CAPACITY;
        if (words[0] != GL_TEXTURE_2D) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        struct fixed_texture *texture = bound_texture(state);
        if (!texture) return BRIGHTON_GL_CAPACITY;
        const int on = (slot == 302 || slot == 303) ? word_float(value) != 0 : value != 0;
        texture->generate_mipmap = (uint8_t)on;
        return 0;
    }
    default: break;
    }
    if (!is_es1_slot(slot)) return BRIGHTON_GL_UNSUPPORTED;
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    float v[16];
    int result = 0;
    switch (slot) {
    case 890: case 891: case 892: case 893: case 894: case 895: case 896: case 897:
        return draw_texture_call(arrays, state, slot, words, count, memory, owner);
    case 844: case 845: case 853: case 854:
        if (count != 2 || words[0] < GLF_CLIP_PLANE0 || words[0] >= GLF_CLIP_PLANE0 + FIXED_CLIP_PLANES) return BRIGHTON_GL_ARGUMENT;
        if (slot == 853 || slot == 854) {
            uint32_t raw[4];
            for (unsigned i = 0; i < 4; i++) {
                float value = state->clip[words[0] - GLF_CLIP_PLANE0][i];
                if (slot == 854) raw[i] = (uint32_t)brighton_gl_fixed_value(value); else memcpy(&raw[i], &value, 4);
            }
            return write_words(memory, owner, words[1], raw, 4);
        }
        result = read_floats(memory, owner, words[1], v, 4, slot == 845);
        return result ? result : clip_equation(state, words[0] - GLF_CLIP_PLANE0, v);
    case 859: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        int checked = brighton_gl_transfer(memory, owner, BRIGHTON_GL_CHECK_WRITE, words[2], NULL, 4);
        if (checked) return checked;
        uint32_t value = 0;
        if (words[1] == GLF_GENERATE_MIPMAP) {
            if (words[0] != GL_TEXTURE_2D) return BRIGHTON_GL_ARGUMENT;
            struct fixed_texture *texture = bound_texture(state);
            if (!texture) return BRIGHTON_GL_CAPACITY;
            value = texture->generate_mipmap ? 65536 : 0;
        } else {
            switch (words[1]) {
            case GL_TEXTURE_MIN_FILTER: case GL_TEXTURE_MAG_FILTER: case GL_TEXTURE_WRAP_S: case GL_TEXTURE_WRAP_T:
                glGetTexParameteriv(words[0], words[1], (GLint *)&value); break;
            case GL_TEXTURE_MAX_ANISOTROPY_EXT: {
                float maximum = 0;
                glGetTexParameterfv(words[0], words[1], &maximum);
                value = (uint32_t)brighton_gl_fixed_value(maximum);
                break;
            }
            default: return BRIGHTON_GL_ARGUMENT;
            }
            arrays->extra.error = glGetError();
            if (arrays->extra.error) return 0;
        }
        return write_words(memory, owner, words[2], &value, 1);
    }
    case 855:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        return brighton_fixed_query(arrays, slot, words[0], words[1], memory, owner);
    case 856: case 857: case 858:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        return get_parameter(state, slot, words, memory, owner);
    case 886:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        if (words[0] >= FIXED_PALETTE_MATRICES) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
        state->palette_index = words[0];
        return 0;
    case 887:
        if (count) return BRIGHTON_GL_ARGUMENT;
        memcpy(state->palette[state->palette_index], state->modelview[state->modelview_top], 64);
        return 0;
    case 888: case 889:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        if (!words[0] || words[0] > FIXED_VERTEX_UNITS || (int32_t)words[2] < 0) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
        if (slot == 888 ? words[1] != GL_UNSIGNED_BYTE : words[1] != GL_FLOAT && words[1] != GL_FIXED) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        return set_pointer(arrays, state, slot == 888 ? BRIGHTON_ATTRIB_MATRIX_INDEX : BRIGHTON_ATTRIB_WEIGHT, words[0], words[1], words[2], words[3]);
    case 174:
        if (count != 1 || (words[0] != GLF_MODELVIEW && words[0] != GLF_PROJECTION && words[0] != GLF_TEXTURE && words[0] != 0x8840)) return BRIGHTON_GL_ARGUMENT;
        state->matrix_mode = words[0];
        return 0;
    case 157: identity(fixed_current_matrix(state)); return 0;
    case 159: case 865:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        result = read_floats(memory, owner, words[0], v, 16, slot == 865);
        if (!result) memcpy(fixed_current_matrix(state), v, 64);
        return result;
    case 176: case 868:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        result = read_floats(memory, owner, words[0], v, 16, slot == 868);
        if (!result) apply(state, v);
        return result;
    case 210: case 205:
        if (state->matrix_mode == 0x8840) { arrays->extra.error = GL_INVALID_OPERATION; return 0; }
        return slot == 210 ? push_matrix(state) : pop_matrix(state);
    case 309: return count == 3 ? apply_translate(state, word_float(words[0]), word_float(words[1]), word_float(words[2])) : BRIGHTON_GL_ARGUMENT;
    case 880: return count == 3 ? apply_translate(state, fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2])) : BRIGHTON_GL_ARGUMENT;
    case 250: return count == 3 ? apply_scale(state, word_float(words[0]), word_float(words[1]), word_float(words[2])) : BRIGHTON_GL_ARGUMENT;
    case 875: return count == 3 ? apply_scale(state, fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2])) : BRIGHTON_GL_ARGUMENT;
    case 248: return count == 4 ? apply_rotate(state, word_float(words[0]), word_float(words[1]), word_float(words[2]), word_float(words[3])) : BRIGHTON_GL_ARGUMENT;
    case 874: return count == 4 ? apply_rotate(state, fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2]), fixed_float(words[3])) : BRIGHTON_GL_ARGUMENT;
    case 851: return count == 6 ? apply_frustum(state, word_float(words[0]), word_float(words[1]), word_float(words[2]), word_float(words[3]), word_float(words[4]), word_float(words[5])) : BRIGHTON_GL_ARGUMENT;
    case 852: return count == 6 ? apply_frustum(state, fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2]), fixed_float(words[3]), fixed_float(words[4]), fixed_float(words[5])) : BRIGHTON_GL_ARGUMENT;
    case 870: return count == 6 ? apply_ortho(state, word_float(words[0]), word_float(words[1]), word_float(words[2]), word_float(words[3]), word_float(words[4]), word_float(words[5])) : BRIGHTON_GL_ARGUMENT;
    case 871: return count == 6 ? apply_ortho(state, fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2]), fixed_float(words[3]), fixed_float(words[4]), fixed_float(words[5])) : BRIGHTON_GL_ARGUMENT;
    case 37: case 846:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        for (int i = 0; i < 4; i++) state->color[i] = clamp01(slot == 37 ? word_float(words[i]) : fixed_float(words[i]));
        return 0;
    case 43:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        for (int i = 0; i < 4; i++) state->color[i] = (float)(words[i] & 0xFF) / 255.0f;
        return 0;
    case 182: case 869:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        for (int i = 0; i < 3; i++) state->normal[i] = slot == 182 ? word_float(words[i]) : fixed_float(words[i]);
        return 0;
    case 369: case 881:
        if (count != 5) return BRIGHTON_GL_ARGUMENT;
        for (int i = 0; i < 4; i++) v[i] = slot == 369 ? word_float(words[1 + i]) : fixed_float(words[1 + i]);
        return multi_texcoord(state, words[0], v);
    case 253:
        if (count != 1 || (words[0] != 0x1D00 && words[0] != 0x1D01)) return BRIGHTON_GL_ARGUMENT;
        state->shade_model = words[0];
        return 0;
    case 1: case 840:
        if (count != 2 || words[0] < 0x200 || words[0] > 0x207) return BRIGHTON_GL_ARGUMENT;
        state->alpha_func = words[0];
        state->alpha_ref = clamp01(slot == 1 ? word_float(words[1]) : fixed_float(words[1]));
        return 0;
    case 161:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        if (words[0] < 0x1500 || words[0] > 0x150F) { arrays->extra.error = GL_INVALID_ENUM; return 0; }
        state->logic_op = words[0];
        return 0;
    case 199: case 872:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        v[0] = slot == 199 ? word_float(words[0]) : fixed_float(words[0]);
        if (v[0] <= 0) return BRIGHTON_GL_ARGUMENT;
        state->point_size = v[0];
        return 0;
    case 540: case 541: case 883: case 884: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        int vector = slot == 541 || slot == 884;
        if (words[0] < 0x8126 || words[0] > 0x8129 || (words[0] == 0x8129 && !vector)) {
            arrays->extra.error = GL_INVALID_ENUM;
            return 0;
        }
        int result = parameter_call(state, 'p', words, count, memory, owner, vector, 0, slot == 883 || slot == 884);
        if (result == BRIGHTON_GL_ARGUMENT) { arrays->extra.error = GL_INVALID_VALUE; return 0; }
        return result;
    }
    case 91: return parameter_call(state, 'f', words, count, memory, owner, 0, 0, 0);
    case 849: return parameter_call(state, 'f', words, count, memory, owner, 0, 0, 1);
    case 92: return parameter_call(state, 'f', words, count, memory, owner, 1, 0, 0);
    case 850: return parameter_call(state, 'f', words, count, memory, owner, 1, 0, 1);
    case 146: return parameter_call(state, 'g', words, count, memory, owner, 0, 0, 0);
    case 860: return parameter_call(state, 'g', words, count, memory, owner, 0, 0, 1);
    case 147: return parameter_call(state, 'g', words, count, memory, owner, 1, 0, 0);
    case 861: return parameter_call(state, 'g', words, count, memory, owner, 1, 0, 1);
    case 150: return parameter_call(state, 'l', words, count, memory, owner, 0, 0, 0);
    case 862: return parameter_call(state, 'l', words, count, memory, owner, 0, 0, 1);
    case 151: return parameter_call(state, 'l', words, count, memory, owner, 1, 0, 0);
    case 863: return parameter_call(state, 'l', words, count, memory, owner, 1, 0, 1);
    case 170: return parameter_call(state, 'm', words, count, memory, owner, 0, 0, 0);
    case 866: return parameter_call(state, 'm', words, count, memory, owner, 0, 0, 1);
    case 171: return parameter_call(state, 'm', words, count, memory, owner, 1, 0, 0);
    case 867: return parameter_call(state, 'm', words, count, memory, owner, 1, 0, 1);
    case 290: return parameter_call(state, 'e', words, count, memory, owner, 0, 0, 0);
    case 876: return parameter_call(state, 'e', words, count, memory, owner, 0, 0, 1);
    case 292: return parameter_call(state, 'e', words, count, memory, owner, 0, 1, 0);
    case 291: return parameter_call(state, 'e', words, count, memory, owner, 1, 0, 0);
    case 877: return parameter_call(state, 'e', words, count, memory, owner, 1, 0, 1);
    case 293: return parameter_call(state, 'e', words, count, memory, owner, 1, 1, 0);
    case 105: case 110: case 118: case 119:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        return get_parameter(state, slot, words, memory, owner);
    case 73: case 64: {
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        const int attribute = array_attribute(state, words[0]);
        if (attribute < 0) return BRIGHTON_GL_ARGUMENT;
        state->array_enabled[attribute] = slot == 73;
        brighton_gl_attrib_enable(arrays, (uint32_t)attribute, slot == 73);
        if (slot == 73) glEnableVertexAttribArray((GLuint)attribute);
        else glDisableVertexAttribArray((GLuint)attribute);
        return 0;
    }
    case 341:
        if (count != 1 || words[0] < 0x84C0 || words[0] >= 0x84C0 + FIXED_UNITS) return BRIGHTON_GL_ARGUMENT;
        state->client_unit = words[0] - 0x84C0;
        return 0;
    case 334: case 51: case 289:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        return set_pointer(arrays, state, slot == 334 ? BRIGHTON_ATTRIB_POSITION : slot == 51 ? BRIGHTON_ATTRIB_COLOR :
            BRIGHTON_ATTRIB_TEXCOORD0 + (int)state->client_unit, words[0], words[1], words[2], words[3]);
    case 188:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        return set_pointer(arrays, state, BRIGHTON_ATTRIB_NORMAL, 3, words[0], words[1], words[2]);
    case 885:
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        return set_pointer(arrays, state, BRIGHTON_ATTRIB_POINT_SIZE, 1, words[0], words[1], words[2]);
    case 115: {
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        int attribute = -1;
        switch (words[0]) {
        case 0x808E: attribute = BRIGHTON_ATTRIB_POSITION; break;
        case 0x808F: attribute = BRIGHTON_ATTRIB_NORMAL; break;
        case 0x8090: attribute = BRIGHTON_ATTRIB_COLOR; break;
        case 0x8092: attribute = BRIGHTON_ATTRIB_TEXCOORD0 + (int)state->client_unit; break;
        case 0x8849: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; break;
        case 0x86AC: attribute = BRIGHTON_ATTRIB_WEIGHT; break;
        case 0x898C: attribute = BRIGHTON_ATTRIB_POINT_SIZE; break;
        default: return BRIGHTON_GL_ARGUMENT;
        }
        const uint32_t pointer = arrays->attrib[attribute].pointer;
        return write_words(memory, owner, words[1], &pointer, 1);
    }
    case 841:
        if (count != 4) return BRIGHTON_GL_ARGUMENT;
        glClearColor(fixed_float(words[0]), fixed_float(words[1]), fixed_float(words[2]), fixed_float(words[3]));
        return 0;
    case 843:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        glClearDepthf(fixed_float(words[0]));
        return 0;
    case 848:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        glDepthRangef(fixed_float(words[0]), fixed_float(words[1]));
        return 0;
    case 864:
        if (count != 1) return BRIGHTON_GL_ARGUMENT;
        glLineWidth(fixed_float(words[0]));
        return 0;
    case 873:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        glPolygonOffset(fixed_float(words[0]), fixed_float(words[1]));
        return 0;
    case 882:
        if (count != 2) return BRIGHTON_GL_ARGUMENT;
        glSampleCoverage(fixed_float(words[0]), (GLboolean)words[1]);
        return 0;
    case 878: case 879: {
        if (count != 3) return BRIGHTON_GL_ARGUMENT;
        GLenum name = words[1];
        if (name != GL_TEXTURE_MIN_FILTER && name != GL_TEXTURE_MAG_FILTER && name != GL_TEXTURE_WRAP_S &&
            name != GL_TEXTURE_WRAP_T && name != GL_TEXTURE_MAX_ANISOTROPY_EXT) {
            arrays->extra.error = GL_INVALID_ENUM;
            return 0;
        }
        uint32_t value = words[2];
        if (slot == 879) result = read_words(memory, owner, words[2], &value, 1);
        if (result) return result;
        /* anisotropy is numeric, while the es1 filter and wrap enums pass through unchanged */
        if (name == GL_TEXTURE_MAX_ANISOTROPY_EXT) glTexParameterf(words[0], name, fixed_float(value));
        else glTexParameteri(words[0], name, (GLint)value);
        return 0;
    }
    default:
        /* the x forms of calls es2 already has are translated here, the rest never reached the table */
        return BRIGHTON_GL_UNSUPPORTED;
    }
}

/* how many values a name only es1 has returns, zero for every other name */
static uint32_t query_width(uint32_t name) {
    if (cap_of(0, name) >= 0) return 1;
    switch (name) {
    case 0xB13: case 0xB23: return 1;
    case 0xB12: case 0xB22: return 2;
    case 0xBF0: case 0x8126: case 0x8127: case 0x8128: return 1;
    case 0x8129: return 3;
    case 0xBA6: case 0xBA7: case 0xBA8: return 16;
    case 0xB66: case 0xB00: case 0xB03: case 0xB53: return 4;
    case 0xB02: return 3;
    case 0xBA0: case 0xBA3: case 0xBA4: case 0xBA5: case 0xD36: case 0xD38: case 0xD39: case 0x84E2: case 0xD31: case 0x84E1:
    case 0xBC1: case 0xBC2: case 0xB65: case 0xB62: case 0xB63: case 0xB64: case 0xB54: case 0xB11: case 0xB52: case 0xD32: case 0x8842: case 0x8843: case 0x86A4: return 1;
    default: return 0;
    }
}

/* names only es1 has in glGet: the matrices, the stack sizes, the current values and the fixed function state */
static uint32_t query_values(struct brighton_fixed *state, uint32_t name, float *out) {
    int cap = cap_of(state->active_unit, name);
    if (cap >= 0) { out[0] = state->cap[cap]; return 1; }
    switch (name) {
    case 0xB13: case 0xB23: out[0] = 0.125f; return 1;
    case 0xB12: out[0] = 1; out[1] = state->smooth_point_max; return 2;
    case 0xB22: out[0] = 1; out[1] = state->geometry_supported ? 32 : 1; return 2;
    case 0x8126: out[0] = state->point_min; return 1;
    case 0x8127: out[0] = state->point_max; return 1;
    case 0x8128: out[0] = state->point_threshold; return 1;
    case 0x8129: memcpy(out, state->point_fade, 12); return 3;
    case 0xBF0: out[0] = (float)state->logic_op; return 1;
    case 0xBA6: memcpy(out, state->modelview[state->modelview_top], 64); return 16;
    case 0xBA7: memcpy(out, state->projection[state->projection_top], 64); return 16;
    case 0xBA8: memcpy(out, state->texture[state->active_unit][state->texture_top[state->active_unit]], 64); return 16;
    case 0xBA0: out[0] = (float)state->matrix_mode; return 1;
    case 0xBA3: out[0] = (float)state->modelview_top + 1; return 1;
    case 0xBA4: out[0] = (float)state->projection_top + 1; return 1;
    case 0xBA5: out[0] = (float)state->texture_top[state->active_unit] + 1; return 1;
    case 0xD36: out[0] = FIXED_MODELVIEW_DEPTH; return 1;
    case 0xD38: out[0] = FIXED_PROJECTION_DEPTH; return 1;
    case 0xD39: out[0] = FIXED_TEXTURE_DEPTH; return 1;
    case 0x84E2: out[0] = FIXED_UNITS; return 1;
    case 0xD31: out[0] = FIXED_LIGHTS; return 1;
    case 0x84E1: out[0] = (float)(0x84C0 + state->client_unit); return 1;
    case 0xBC1: out[0] = (float)state->alpha_func; return 1;
    case 0xBC2: out[0] = state->alpha_ref; return 1;
    case 0xB65: out[0] = (float)state->fog_mode; return 1;
    case 0xB62: out[0] = state->fog_density; return 1;
    case 0xB63: out[0] = state->fog_start; return 1;
    case 0xB64: out[0] = state->fog_end; return 1;
    case 0xB66: memcpy(out, state->fog_color, 16); return 4;
    case 0xB00: memcpy(out, state->color, 16); return 4;
    case 0xB02: memcpy(out, state->normal, 12); return 3;
    case 0xB03: memcpy(out, state->texcoord[state->client_unit], 16); return 4;
    case 0xB53: memcpy(out, state->model_ambient, 16); return 4;
    case 0x8842: out[0] = FIXED_PALETTE_MATRICES; return 1;
    case 0x8843: out[0] = (float)state->palette_index; return 1;
    case 0x86A4: out[0] = FIXED_VERTEX_UNITS; return 1;
    case 0xB52: out[0] = (float)state->light_model_two_side; return 1;
    case 0xD32: out[0] = state->clip_supported ? FIXED_CLIP_PLANES : 0; return 1;
    case 0xB54: out[0] = (float)state->shade_model; return 1;
    case 0xB11: out[0] = state->point_size; return 1;
    default: return 0;
    }
}

static int array_query(struct brighton_client_arrays *arrays, uint32_t slot, uint32_t name, uint32_t address,
    brighton_gl_memory memory, void *owner) {
    int attribute = -1, field = -1;
    switch (name) {
    case 0x8844: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; field = 0; break;
    case 0x8846: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; field = 1; break;
    case 0x8847: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; field = 2; break;
    case 0x8848: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; field = 3; break;
    case 0x8B9E: attribute = BRIGHTON_ATTRIB_MATRIX_INDEX; field = 4; break;
    case 0x86AD: attribute = BRIGHTON_ATTRIB_WEIGHT; field = 0; break;
    case 0x86AB: attribute = BRIGHTON_ATTRIB_WEIGHT; field = 1; break;
    case 0x86A9: attribute = BRIGHTON_ATTRIB_WEIGHT; field = 2; break;
    case 0x86AA: attribute = BRIGHTON_ATTRIB_WEIGHT; field = 3; break;
    case 0x889E: attribute = BRIGHTON_ATTRIB_WEIGHT; field = 4; break;
    default: return BRIGHTON_GL_UNSUPPORTED;
    }
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    const struct brighton_client_array *array = &arrays->attrib[attribute];
    GLint value = field == 0 ? state->array_enabled[attribute] : field == 1 ? (array->size ? array->size : 4) :
        field == 2 ? (array->type ? array->type : GL_FLOAT) : field == 3 ? (GLint)array->stride : (GLint)array->buffer;
    if (slot == 910) { int64_t wide = value; return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address, &wide, 8); }
    if (slot == 99) { uint8_t flag = value != 0; return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address, &flag, 1); }
    if (slot == 103) { float floating = (float)value; return write_words(memory, owner, address, &floating, 1); }
    if (slot == 855 && field != 2) value = brighton_gl_fixed_value((float)value);
    return write_words(memory, owner, address, &value, 1);
}

int brighton_fixed_query(struct brighton_client_arrays *arrays, uint32_t slot, uint32_t name, uint32_t address,
    brighton_gl_memory memory, void *owner) {
    int result = array_query(arrays, slot, name, address, memory, owner);
    if (result != BRIGHTON_GL_UNSUPPORTED) return result;
    if (!query_width(name)) return BRIGHTON_GL_UNSUPPORTED;
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    float values[16];
    const uint32_t width = query_values(state, name, values);
    if (slot == 910) {
        int64_t wide[16];
        for (uint32_t i = 0; i < width; i++) wide[i] = (int64_t)llroundf(values[i]);
        return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address, wide, width * 8);
    }
    uint32_t out[16];
    for (uint32_t i = 0; i < width; i++) {
        if (slot == 855) out[i] = name == 0xBA0 || name == 0xBC1 || name == 0xB65 || name == 0xB54 || name == 0xBF0 ? (uint32_t)values[i] : (uint32_t)brighton_gl_fixed_value(values[i]);
        else if (slot == 103) memcpy(&out[i], &values[i], 4);
        else if (slot == 104) {
            double value = values[i];
            if (name == 0xB00 || name == 0xB02 || name == 0xB66 || name == 0xB53) value *= INT32_MAX;
            out[i] = value >= INT32_MAX ? INT32_MAX : value <= INT32_MIN ? (uint32_t)INT32_MIN : (uint32_t)(int32_t)llround(value);
        }
        else out[i] = values[i] != 0;
    }
    if (slot == 99) {
        uint8_t flags[16];
        for (uint32_t i = 0; i < width; i++) flags[i] = (uint8_t)out[i];
        return brighton_gl_transfer(memory, owner, BRIGHTON_GL_WRITE, address, flags, width);
    }
    return write_words(memory, owner, address, out, width);
}

void brighton_fixed_observe(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner) {
    switch (slot) {
    case 342:
        if (count != 1 || words[0] < GL_TEXTURE0) return;
        arrays->active_unit = words[0] - GL_TEXTURE0;
        if (arrays->fixed) {
            arrays->fixed->native_unit = arrays->active_unit;
            if (arrays->active_unit < FIXED_UNITS) arrays->fixed->active_unit = arrays->active_unit;
        }
        return;
    case 5: {
        if (count != 2 || words[0] != GL_TEXTURE_2D) return;
        struct brighton_fixed *state = state_of(arrays);
        if (state) bind_texture(state, arrays->active_unit, words[1]);
        return;
    }
    case 59: {
        if (count != 2 || words[0] > FIXED_TEXTURE_NAMES) return;
        struct brighton_fixed_textures *textures = brighton_gl_fixed_textures(&arrays->extra);
        if (!textures) return;
        uint32_t names[FIXED_TEXTURE_NAMES];
        if (read_words(memory, owner, words[1], names, words[0])) return;
        for (uint32_t n = 0; n < words[0]; n++) if (names[n]) for (unsigned i = 0; i < FIXED_TEXTURE_NAMES; i++) {
            struct fixed_texture *texture = &textures->objects[i];
            if (!texture->live || texture->name != names[n]) continue;
            texture->live = 0;
            if (arrays->fixed) for (unsigned unit = 0; unit < arrays->fixed->binding_units; unit++) if (arrays->fixed->bound_texture[unit] == texture) {
                texture->references--;
                arrays->fixed->bound_texture[unit] = NULL;
                arrays->fixed->bound_names[unit] = 0;
            }
        }
        return;
    }
    case 301: case 307: case 54: case 56: case 380: case 383: {
        if ((slot == 301 || slot == 54) && count >= 3) brighton_gl_texture_note(arrays, words[0], (GLint)words[1], 0);
        if (!arrays->fixed || count < 3 || words[0] != GL_TEXTURE_2D || words[1] != 0) return;
        struct fixed_texture *texture = bound_texture(arrays->fixed);
        if (texture && texture->name && texture->generate_mipmap) glGenerateMipmap(GL_TEXTURE_2D);
        return;
    }
    default: return;
    }
}

int brighton_fixed_draw_ready(struct brighton_client_arrays *arrays) {
    struct brighton_fixed *state = arrays->fixed;
    return !state || !state->cap[CAP_PALETTE] || (state->array_enabled[BRIGHTON_ATTRIB_MATRIX_INDEX] && state->array_enabled[BRIGHTON_ATTRIB_WEIGHT]);
}

/* fixed-point overflow is undefined by ES1, but must not become a C conversion overflow */
int32_t brighton_gl_fixed_value(float value) {
    double scaled = (double)value * 65536.0;
    if (isnan(scaled)) return 0;
    if (scaled >= INT32_MAX) return INT32_MAX;
    if (scaled <= INT32_MIN) return INT32_MIN;
    return (int32_t)llround(scaled);
}

int brighton_fixed_begin(struct brighton_client_arrays *arrays, GLenum mode) {
    struct brighton_fixed *state = state_of(arrays);
    if (!state) return BRIGHTON_GL_CAPACITY;
    state->drawing_points = mode == GL_POINTS;
    state->drawing_lines = mode == GL_LINES || mode == GL_LINE_STRIP || mode == GL_LINE_LOOP;
    return fixed_use_program(state, arrays);
}

void brighton_fixed_end(struct brighton_client_arrays *arrays) {
    if (arrays->fixed && arrays->fixed->program_bound) {
        if (arrays->fixed->restore_blend) glEnable(GL_BLEND);
        if (arrays->fixed->restore_dither) glEnable(GL_DITHER);
        if (arrays->fixed->restore_cull) glEnable(GL_CULL_FACE);
        if (arrays->fixed->restore_offset) glEnable(GL_POLYGON_OFFSET_FILL);
        arrays->fixed->restore_cull = arrays->fixed->restore_offset = 0;
        arrays->fixed->restore_blend = arrays->fixed->restore_dither = 0;
        glUseProgram(arrays->ios_program);
        arrays->fixed->program_bound = 0;
    }
}
