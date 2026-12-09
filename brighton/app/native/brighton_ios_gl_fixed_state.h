#ifndef BRIGHTON_IOS_GL_FIXED_STATE_H
#define BRIGHTON_IOS_GL_FIXED_STATE_H

#include "brighton_ios_gl_fixed.h"
#include <GLES2/gl2ext.h>

#define FIXED_CLIP_PLANES 6
#define FIXED_PALETTE_MATRICES 9
#define FIXED_VERTEX_UNITS 3
#define FIXED_LIGHTS 8
#define FIXED_UNITS 2
#define FIXED_MODELVIEW_DEPTH 32
#define FIXED_PROJECTION_DEPTH 4
#define FIXED_TEXTURE_DEPTH 4
#define FIXED_PROGRAMS 48
#define FIXED_TEXTURE_NAMES 4096

/* names of the es1 api that es2 headers do not carry */
#define GLF_MODELVIEW 0x1700
#define GLF_PROJECTION 0x1701
#define GLF_TEXTURE 0x1702
#define GLF_LIGHTING 0x0B50
#define GLF_LIGHT0 0x4000
#define GLF_FOG 0x0B60
#define GLF_ALPHA_TEST 0x0BC0
#define GLF_COLOR_MATERIAL 0x0B57
#define GLF_NORMALIZE 0x0BA1
#define GLF_RESCALE_NORMAL 0x803A
#define GLF_POINT_SPRITE 0x8861
#define GLF_LINE_SMOOTH 0x0B20
#define GLF_POINT_SMOOTH 0x0B10
#define GLF_MULTISAMPLE 0x809D
#define GLF_SAMPLE_ALPHA_TO_ONE 0x809F
#define GLF_COLOR_LOGIC_OP 0x0BF2
#define GLF_CLIP_PLANE0 0x3000
#define GLF_VERTEX_ARRAY 0x8074
#define GLF_NORMAL_ARRAY 0x8075
#define GLF_COLOR_ARRAY 0x8076
#define GLF_TEXTURE_COORD_ARRAY 0x8078
#define GLF_POINT_SIZE_ARRAY 0x8B9C
#define GLF_TEXTURE_ENV 0x2300
#define GLF_TEXTURE_ENV_MODE 0x2200
#define GLF_TEXTURE_ENV_COLOR 0x2201
#define GLF_POINT_SPRITE_COORD_REPLACE 0x8862
#define GLF_FILTER_CONTROL 0x8500
#define GLF_GENERATE_MIPMAP 0x8191

enum fixed_cap {
    CAP_TEXTURE0, CAP_TEXTURE1, CAP_LIGHTING, CAP_LIGHT0, CAP_LIGHT7 = CAP_LIGHT0 + 7, CAP_FOG, CAP_ALPHA_TEST,
    CAP_COLOR_MATERIAL, CAP_NORMALIZE, CAP_POINT_SPRITE,
    /* ES1 switches absent from the host API are checked before accepting a state change */
    CAP_LINE_SMOOTH, CAP_POINT_SMOOTH, CAP_MULTISAMPLE, CAP_SAMPLE_ALPHA_TO_ONE, CAP_COLOR_LOGIC_OP,
    CAP_CLIP0, CAP_CLIP5 = CAP_CLIP0 + FIXED_CLIP_PLANES - 1, CAP_PALETTE, CAP_RESCALE_NORMAL, CAP_COUNT
};

struct fixed_light {
    float ambient[4], diffuse[4], specular[4];
    /* eye space values at the time of the call, as es1 stores them */
    float position[4], direction[3];
    float exponent, cutoff, constant, linear, quadratic;
};

struct fixed_material {
    float ambient[4], diffuse[4], specular[4], emission[4], shininess;
};

struct fixed_env {
    uint32_t mode;
    float color[4];
    uint32_t combine_rgb, combine_alpha;
    uint32_t source_rgb[3], operand_rgb[3], source_alpha[3], operand_alpha[3];
    float scale_rgb, scale_alpha;
    uint8_t coord_replace;
};

struct fixed_key_unit {
    uint32_t mode, combine_rgb, combine_alpha;
    uint32_t source_rgb[3], operand_rgb[3], source_alpha[3], operand_alpha[3];
    uint8_t scale_rgb, scale_alpha, alpha_only, rgb_only, coord_replace;
};

/* everything that changes the text of the generated shader, compared as bytes */
struct fixed_key {
    uint32_t caps;
    uint32_t fog_mode, alpha_func;
    uint32_t light_mask;
    struct fixed_key_unit unit[FIXED_UNITS];
    uint8_t point_size_array, point_attenuation, point_fade, point_smooth, line_smooth, flat, two_side, vertex_units, draw_texture, logic_dither;
    uint32_t logic_op, smooth_max;
};

/* each generated program keeps the values it received, switching programs does not make them current */
struct fixed_uniform_values {
    float modelview[16], projection[16], palette[FIXED_PALETTE_MATRICES][16];
    float texmat[FIXED_UNITS][16], env_color[FIXED_UNITS][4];
    struct fixed_light light[FIXED_LIGHTS];
    struct fixed_material material;
    float model_ambient[4], clip[FIXED_CLIP_PLANES][4];
    float fog[4], fog_color[4], alpha_ref, point[4], point_fade[3], viewport[4], line_width;
};

struct fixed_program {
    struct fixed_key key;
    GLuint id;
    uint32_t used, uniform_valid;
    struct fixed_uniform_values uniforms;
    GLint mvp, mv, normal, texmat[FIXED_UNITS], texture[FIXED_UNITS], env_color[FIXED_UNITS];
    GLint light_position, light_ambient, light_diffuse, light_specular, light_direction, light_attenuation, light_spot;
    GLint mat_ambient, mat_diffuse, mat_specular, mat_emission, mat_shininess, model_ambient;
    GLint fog, fog_color, alpha_ref, point, point_attenuation, clip, projection, palette, palette_normal, normal_scale, logic_max, viewport, line_width;
};

/* ES1 texture parameters belong to the sharegroup, like the native texture object */
struct fixed_texture {
    GLuint name;
    uint32_t references;
    GLint crop[4], format;
    uint8_t live, generate_mipmap, format_known;
};

struct brighton_fixed_textures {
    uint64_t sample_generation;
    struct fixed_texture objects[FIXED_TEXTURE_NAMES];
};

struct brighton_fixed {
    uint32_t matrix_mode;
    float modelview[FIXED_MODELVIEW_DEPTH][16], projection[FIXED_PROJECTION_DEPTH][16], texture[FIXED_UNITS][FIXED_TEXTURE_DEPTH][16];
    unsigned modelview_top, projection_top, texture_top[FIXED_UNITS];
    float color[4], normal[3], texcoord[FIXED_UNITS][4];
    uint8_t cap[CAP_COUNT];
    unsigned active_unit, client_unit;
    uint8_t array_enabled[8];
    struct fixed_light light[FIXED_LIGHTS];
    float model_ambient[4];
    struct fixed_material material;
    uint32_t fog_mode, alpha_func;
    float fog_density, fog_start, fog_end, fog_color[4], alpha_ref;
    struct fixed_env env[FIXED_UNITS];
    float point_size, point_min, point_max, point_threshold, point_fade[3];
    uint32_t shade_model, light_model_two_side;
    float clip[FIXED_CLIP_PLANES][4];
    uint8_t clip_supported, logic_supported, multisample_supported, geometry_supported, restore_blend, restore_dither, restore_cull, restore_offset;
    uint32_t logic_op;
    float smooth_point_max;
    struct brighton_fixed_textures *textures;
    struct fixed_texture **bound_texture, default_texture;
    GLuint *bound_names;
    unsigned binding_units, native_unit;
    GLint samples;
    uint8_t samples_known;
    uint64_t sample_generation;
    float palette[FIXED_PALETTE_MATRICES][16];
    unsigned palette_index;
    GLuint draw_texture_buffer, draw_texture_array;
    uint8_t drawing_texture, drawing_points, drawing_lines;
    struct fixed_program programs[FIXED_PROGRAMS];
    unsigned program_count;
    uint32_t sequence;
    int program_bound;
};

/* the shader side, fixed_program.c */
int fixed_use_program(struct brighton_fixed *state, struct brighton_client_arrays *arrays);
void fixed_release_programs(struct brighton_fixed *state);
struct fixed_texture *fixed_texture_at(struct brighton_fixed *state, unsigned unit);
GLint fixed_texture_format(struct brighton_fixed *state, unsigned unit);
GLint fixed_samples(struct brighton_fixed *state);

void fixed_matrix_multiply(float *result, const float *left, const float *right);
float *fixed_current_matrix(struct brighton_fixed *state);

#endif
