#include "brighton_ios_gl_fixed_state.h"
#include "brighton_ios_gl_log.h"
#include "brighton_stats.h"
#include <GLES3/gl31.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SOURCE_CAPACITY (24 * 1024)

/* text of a generated shader, a failed append marks the whole text invalid */
struct text {
    char *bytes;
    size_t length, capacity;
    int failed;
};

static void put(struct text *text, const char *format, ...) {
    if (text->failed) return;
    va_list arguments;
    va_start(arguments, format);
    int written = vsnprintf(text->bytes + text->length, text->capacity - text->length, format, arguments);
    va_end(arguments);
    if (written < 0 || (size_t)written >= text->capacity - text->length) text->failed = 1;
    else text->length += (size_t)written;
}

void fixed_matrix_multiply(float *result, const float *left, const float *right) {
    float product[16];
    for (int column = 0; column < 4; column++) for (int row = 0; row < 4; row++) {
        float sum = 0;
        for (int k = 0; k < 4; k++) sum += left[k * 4 + row] * right[column * 4 + k];
        product[column * 4 + row] = sum;
    }
    memcpy(result, product, sizeof(product));
}

float *fixed_current_matrix(struct brighton_fixed *state) {
    switch (state->matrix_mode) {
    case GLF_PROJECTION: return state->projection[state->projection_top];
    case 0x8840: return state->palette[state->palette_index];
    case GLF_TEXTURE: return state->texture[state->active_unit][state->texture_top[state->active_unit]];
    default: return state->modelview[state->modelview_top];
    }
}

/* the inverse transpose of the upper 3 by 3 of the modelview matrix, which is what moves a normal to eye space */
static void normal_matrix(const float *m, float *out) {
    const float a = m[0], b = m[4], c = m[8], d = m[1], e = m[5], f = m[9], g = m[2], h = m[6], i = m[10];
    const float determinant = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
    if (fabsf(determinant) < 1e-12f) {
        for (int k = 0; k < 9; k++) out[k] = k % 4 == 0 ? 1.0f : 0.0f;
        return;
    }
    const float inverse = 1.0f / determinant;
    /* the cofactor matrix over the determinant is the inverse transpose, stored column major */
    out[0] = (e * i - f * h) * inverse;
    out[1] = -(b * i - c * h) * inverse;
    out[2] = (b * f - c * e) * inverse;
    out[3] = -(d * i - f * g) * inverse;
    out[4] = (a * i - c * g) * inverse;
    out[5] = -(a * f - c * d) * inverse;
    out[6] = (d * h - e * g) * inverse;
    out[7] = -(a * h - b * g) * inverse;
    out[8] = (a * e - b * d) * inverse;
}

static const char *combine_source(uint32_t source, int unit) {
    static char names[FIXED_UNITS][8];
    switch (source) {
    case 0x1702: snprintf(names[unit], sizeof(names[unit]), "t%d", unit); return names[unit];
    case 0x8576: snprintf(names[unit], sizeof(names[unit]), "k%d", unit); return names[unit];
    case 0x8577: return "primary";
    default: return "c";
    }
}

/* one argument of a combiner, source and operand as GLSL */
static void combine_argument(struct text *text, const char *name, uint32_t source, uint32_t operand, int unit, int alpha) {
    const char *value = combine_source(source, unit);
    const char *swizzle = alpha ? ".a" : operand == 0x302 || operand == 0x303 ? ".aaa" : ".rgb";
    const int inverted = operand == 0x301 || operand == 0x303;
    put(text, "    %s %s = %s%s%s%s;\n", alpha ? "float" : "vec3", name, inverted ? "(1.0 - " : "", value, swizzle, inverted ? ")" : "");
}

static void combine_function(struct text *text, uint32_t function, const char *a0, const char *a1, const char *a2, const char *target, int alpha) {
    const char *type = alpha ? "float" : "vec3";
    switch (function) {
    case 0x2100: put(text, "    %s %s = %s * %s;\n", type, target, a0, a1); break;
    case 0x104: put(text, "    %s %s = %s + %s;\n", type, target, a0, a1); break;
    case 0x8574: put(text, "    %s %s = %s + %s - 0.5;\n", type, target, a0, a1); break;
    case 0x8575: put(text, "    %s %s = %s * %s + %s * (1.0 - %s);\n", type, target, a0, a2, a1, a2); break;
    case 0x84E7: put(text, "    %s %s = %s - %s;\n", type, target, a0, a1); break;
    default: put(text, "    %s %s = %s;\n", type, target, a0); break;
    }
}

/* the colour and alpha of one texture unit folded into `c` */
static void unit_code(struct text *text, const struct fixed_key *key, int unit) {
    const struct fixed_key_unit *u = &key->unit[unit];
    if (!(key->caps >> (CAP_TEXTURE0 + unit) & 1)) return;
    if (u->coord_replace) put(text, "    vec4 t%d = texture(u_tex%d, gl_PointCoord);\n", unit, unit);
    else put(text, "    vec4 t%d = textureProj(u_tex%d, v_tc%d);\n", unit, unit, unit);
    put(text, "    vec4 k%d = u_env_color%d;\n", unit, unit);
    switch (u->mode) {
    case 0x1E01: /* GL_REPLACE */
        if (u->alpha_only) put(text, "    c.a = t%d.a;\n", unit);
        else if (u->rgb_only) put(text, "    c.rgb = t%d.rgb;\n", unit);
        else put(text, "    c = t%d;\n", unit);
        break;
    case 0x2100: /* GL_MODULATE */
        if (u->alpha_only) put(text, "    c.a *= t%d.a;\n", unit);
        else put(text, "    c *= t%d;\n", unit);
        break;
    case 0x2101: /* GL_DECAL */
        if (u->rgb_only) put(text, "    c.rgb = t%d.rgb;\n", unit);
        else put(text, "    c.rgb = mix(c.rgb, t%d.rgb, t%d.a);\n", unit, unit);
        break;
    case 0x0104: /* GL_ADD */
        if (!u->alpha_only) put(text, "    c.rgb += t%d.rgb;\n", unit);
        put(text, "    c.a *= t%d.a;\n", unit);
        break;
    case 0x0BE2: /* GL_BLEND */
        if (!u->alpha_only) put(text, "    c.rgb = c.rgb * (1.0 - t%d.rgb) + k%d.rgb * t%d.rgb;\n", unit, unit, unit);
        put(text, "    c.a *= t%d.a;\n", unit);
        break;
    case 0x8570: { /* GL_COMBINE */
        put(text, "    {\n");
        const char *names[3] = {"r0", "r1", "r2"}, *alpha_names[3] = {"s0", "s1", "s2"};
        for (int i = 0; i < 3; i++) combine_argument(text, names[i], u->source_rgb[i], u->operand_rgb[i], unit, 0);
        for (int i = 0; i < 3; i++) combine_argument(text, alpha_names[i], u->source_alpha[i], u->operand_alpha[i], unit, 1);
        if (u->combine_rgb == 0x86AE || u->combine_rgb == 0x86AF) {
            put(text, "    float dot3 = 4.0 * dot(r0 - 0.5, r1 - 0.5);\n    vec3 rgb = vec3(dot3);\n");
        } else combine_function(text, u->combine_rgb, "r0", "r1", "r2", "rgb", 0);
        if (u->combine_rgb == 0x86AF) put(text, "    float a = dot3;\n");
        else combine_function(text, u->combine_alpha, "s0", "s1", "s2", "a", 1);
        put(text, "    c = vec4(clamp(rgb * %d.0, 0.0, 1.0), clamp(a * %d.0, 0.0, 1.0));\n  }\n", u->scale_rgb, u->scale_alpha);
        break;
    }
    default: break;
    }
}

static int build_shaders(const struct fixed_key *key, struct text *vertex, struct text *fragment) {
    const int lighting = key->caps >> CAP_LIGHTING & 1, fog = key->caps >> CAP_FOG & 1, material = key->caps >> CAP_COLOR_MATERIAL & 1;
    const int normalize = key->caps >> CAP_NORMALIZE & 1, alpha_test = key->caps >> CAP_ALPHA_TEST & 1;
    put(vertex, key->line_smooth ? "#version 310 es\n" : "#version 300 es\n");
    if (!key->line_smooth && ((key->caps >> CAP_CLIP0) & ((1u << FIXED_CLIP_PLANES) - 1))) put(vertex, "#extension GL_EXT_clip_cull_distance : require\nout highp float gl_ClipDistance[6];\nuniform vec4 u_clip[6];\n");
    if (key->line_smooth) {
        put(vertex, "uniform vec4 u_clip[6];\n");
        for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) if (key->caps >> (CAP_CLIP0 + i) & 1)
            put(vertex, "out float v_clip_%u;\n", i);
    }
    put(vertex, "in vec4 a_position;\nin vec3 a_normal;\nin vec4 a_color;\nin vec4 a_texcoord0;\n"
        "in vec4 a_texcoord1;\nin float a_pointsize;\nin vec3 a_matrix_index;\nin vec3 a_weight;\nuniform mat4 u_projection;\nuniform mat4 u_palette[9];\nuniform mat3 u_palette_normal[9];\nuniform mat4 u_mvp;\nuniform mat4 u_mv;\nuniform mat3 u_normal_matrix;\nuniform float u_normal_scale;\n"
        "uniform mat4 u_texmat0;\nuniform mat4 u_texmat1;\nuniform vec4 u_point;\nuniform vec3 u_point_attenuation;\n"
        "out vec3 v_tc0;\nout vec3 v_tc1;\nout float v_fog;\n");
    put(vertex, "%sout vec4 v_color;\n%sout vec4 v_back_color;\n", key->flat ? "flat " : "", key->flat ? "flat " : "");
    if (key->point_smooth) put(vertex, "uniform vec4 u_viewport;\nflat out vec3 v_disk;\n");
    if (key->point_fade) put(vertex, "out float v_point_fade;\n");
    if (lighting) put(vertex, "uniform vec4 u_light_position[8];\nuniform vec4 u_light_ambient[8];\nuniform vec4 u_light_diffuse[8];\n"
        "uniform vec4 u_light_specular[8];\nuniform vec3 u_light_direction[8];\nuniform vec4 u_light_attenuation[8];\nuniform vec2 u_light_spot[8];\n"
        "uniform vec4 u_mat_ambient;\nuniform vec4 u_mat_diffuse;\nuniform vec4 u_mat_specular;\nuniform vec4 u_mat_emission;\n"
        "uniform float u_mat_shininess;\nuniform vec4 u_model_ambient;\n");
    if (lighting) {
        put(vertex, "vec4 light_color(vec3 n, vec3 eye, vec4 ma, vec4 md) {\n  vec3 sum = u_mat_emission.rgb + u_model_ambient.rgb * ma.rgb;\n");
        for (int i = 0; i < FIXED_LIGHTS; i++) {
            if (!(key->light_mask >> i & 1)) continue;
            put(vertex, "  {\n    vec3 l;\n    float att = 1.0;\n    if (u_light_position[%d].w == 0.0) l = normalize(u_light_position[%d].xyz);\n    else {\n"
                "      l = u_light_position[%d].xyz - eye;\n      float d = length(l);\n      l = l / d;\n"
                "      att = 1.0 / (u_light_attenuation[%d].x + u_light_attenuation[%d].y * d + u_light_attenuation[%d].z * d * d);\n"
                "      if (u_light_spot[%d].y > -1.0) {\n        float sd = dot(-l, u_light_direction[%d]);\n"
                "        if (sd < u_light_spot[%d].y) att = 0.0; else att *= pow(sd, u_light_spot[%d].x);\n      }\n    }\n",
                i, i, i, i, i, i, i, i, i, i);
            put(vertex, "    float ndl = max(dot(n, l), 0.0);\n    vec3 h = normalize(l + vec3(0.0, 0.0, 1.0));\n"
                "    float spec = ndl > 0.0 ? pow(max(dot(n, h), 0.0), u_mat_shininess) : 0.0;\n"
                "    sum += att * (u_light_ambient[%d].rgb * ma.rgb + ndl * u_light_diffuse[%d].rgb * md.rgb + spec * u_light_specular[%d].rgb * u_mat_specular.rgb);\n  }\n",
                i, i, i);
        }
        put(vertex, "  return vec4(clamp(sum, 0.0, 1.0), clamp(md.a, 0.0, 1.0));\n}\n");
    }
    put(vertex, "void main() {\n  vec4 eye4 = u_mv * a_position;\n  vec3 n = u_normal_matrix * a_normal;\n");
    if (key->vertex_units) {
        put(vertex, "  eye4 = vec4(0.0);\n  n = vec3(0.0);\n");
        for (unsigned i = 0; i < key->vertex_units; i++) put(vertex, "  {\n    int index = clamp(int(a_matrix_index[%u]), 0, 8);\n    eye4 += a_weight[%u] * (u_palette[index] * a_position);\n    n += a_weight[%u] * (u_palette_normal[index] * a_normal);\n  }\n", i, i, i);
    }
    put(vertex, "  gl_Position = %s;\n", key->draw_texture ? "a_position" : key->vertex_units ? "u_projection * eye4" : "u_mvp * a_position");
    for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) {
        if (!(key->caps >> (CAP_CLIP0 + i) & 1)) continue;
        if (key->line_smooth) put(vertex, "  v_clip_%u = dot(u_clip[%u], eye4);\n", i, i);
        else put(vertex, "  gl_ClipDistance[%u] = dot(u_clip[%u], eye4);\n", i, i);
    }
    if (lighting) {
        put(vertex, "  vec3 eye = eye4.xyz / eye4.w;\n");
        if (!normalize && (key->caps >> CAP_RESCALE_NORMAL & 1)) put(vertex, key->vertex_units ? "  n = normalize(n);\n" : "  n *= u_normal_scale;\n");
        if (normalize) put(vertex, "  n = normalize(n);\n");
        put(vertex, "  vec4 ma = %s;\n  vec4 md = %s;\n", material ? "a_color" : "u_mat_ambient", material ? "a_color" : "u_mat_diffuse");
        put(vertex, "  v_color = light_color(n, eye, ma, md);\n");
        if (key->two_side) put(vertex, "  v_back_color = light_color(-n, eye, ma, md);\n");
        else put(vertex, "  v_back_color = v_color;\n");
    } else put(vertex, "  v_color = a_color;\n  v_back_color = a_color;\n");
    if (key->draw_texture) put(vertex, "  v_tc0 = vec3(a_texcoord0.xy, a_texcoord0.w);\n  v_tc1 = vec3(a_texcoord1.xy, a_texcoord1.w);\n");
    else put(vertex, "  vec4 t0 = u_texmat0 * a_texcoord0;\n  v_tc0 = vec3(t0.x, t0.y, t0.w);\n  vec4 t1 = u_texmat1 * a_texcoord1;\n  v_tc1 = vec3(t1.x, t1.y, t1.w);\n");
    if (fog && !key->draw_texture) put(vertex, "  v_fog = abs(eye4.z);\n");
    else put(vertex, "  v_fog = 0.0;\n");
    /* the point size uniform is the size, the array replaces it; fade factors shrink it with the eye distance */
    put(vertex, "  float size = %s;\n", key->point_size_array ? "a_pointsize" : "u_point.x");
    if (key->point_attenuation) put(vertex, "  float dist = length(eye4.xyz);\n"
        "  size = size * sqrt(1.0 / (u_point_attenuation.x + u_point_attenuation.y * dist + u_point_attenuation.z * dist * dist));\n");
    put(vertex, "  size = clamp(size, u_point.y, u_point.z);\n");
    if (key->point_fade) put(vertex, "  v_point_fade = min(1.0, (size / u_point.w) * (size / u_point.w));\n  size = max(size, u_point.w);\n");
    if (key->point_smooth) put(vertex, "  size = floor(clamp(size, 1.0, %u.0) * 8.0 + 0.5) / 8.0;\n  v_disk = vec3((gl_Position.xy / gl_Position.w * 0.5 + 0.5) * u_viewport.zw + u_viewport.xy, size * 0.5);\n  size = ceil(size) + 2.0;\n", key->smooth_max);
    put(vertex, "  gl_PointSize = size;\n}\n");

    put(fragment, key->line_smooth ? "#version 310 es\n#define v_color g_color\n#define v_back_color g_back_color\n#define v_tc0 g_tc0\n#define v_tc1 g_tc1\n#define v_fog g_fog\n" : "#version 300 es\n");
    if (key->caps >> CAP_COLOR_LOGIC_OP & 1) put(fragment, "#extension GL_EXT_shader_framebuffer_fetch : require\n");
    put(fragment, "precision highp float;\n%s in vec4 v_color;\n%s in vec4 v_back_color;\n", key->flat ? "flat" : "", key->flat ? "flat" : "");
    if (key->point_fade) put(fragment, "in float v_point_fade;\n");
    if (key->caps >> CAP_COLOR_LOGIC_OP & 1) put(fragment, "layout(location = 0) inout highp vec4 out_color;\nuniform highp uvec4 u_logic_max;\n");
    else put(fragment, "out vec4 out_color;\n");
    if (key->point_smooth) put(fragment,
        "flat in vec3 v_disk;\n"
        "float edge_area(vec2 a,vec2 b,float r){\n"
        " vec2 d=b-a;float aa=dot(d,d),bb=2.0*dot(a,d),cc=dot(a,a)-r*r;\n"
        " float cuts[4];cuts[0]=0.0;int n=1;float disc=bb*bb-4.0*aa*cc;\n"
        " if(disc>0.0&&aa>0.0){float v=sqrt(disc);float t=(-bb-v)/(2.0*aa);if(t>0.0&&t<1.0)cuts[n++]=t;\n"
        " t=(-bb+v)/(2.0*aa);if(t>0.0&&t<1.0)cuts[n++]=t;}cuts[n++]=1.0;float area=0.0;\n"
        " for(int i=0;i<3;i++){if(i+1>=n)break;vec2 p=a+d*cuts[i],q=a+d*cuts[i+1],m=(p+q)*0.5;\n"
        " float cross=p.x*q.y-p.y*q.x;area+=dot(m,m)<=r*r?cross: r*r*atan(cross,dot(p,q));}return area*0.5;}\n"
        "float coverage(){vec2 p=gl_FragCoord.xy-v_disk.xy;float r=v_disk.z;\n"
        " vec2 a=p+vec2(-0.5,-0.5),b=p+vec2(0.5,-0.5),c=p+vec2(0.5,0.5),d=p+vec2(-0.5,0.5);\n"
        " return clamp(abs(edge_area(a,b,r)+edge_area(b,c,r)+edge_area(c,d,r)+edge_area(d,a,r)),0.0,1.0);}\n");
    if (key->line_smooth) put(fragment,
        "flat in vec2 g_line_a;flat in vec2 g_line_b;uniform float u_line_width;\n"
        "float coverage(){vec2 d=g_line_b-g_line_a;float len=length(d);if(len==0.0)return 0.0;\n"
        " vec2 n=vec2(-d.y,d.x)/len*(u_line_width*0.5);vec2 poly[8];vec2 next_poly[8];\n"
        " poly[0]=g_line_a+n-gl_FragCoord.xy;poly[1]=g_line_a-n-gl_FragCoord.xy;\n"
        " poly[2]=g_line_b-n-gl_FragCoord.xy;poly[3]=g_line_b+n-gl_FragCoord.xy;int count=4;\n"
        " for(int edge=0;edge<4;edge++){int out_count=0;vec2 prev=poly[count-1];\n"
        " float dp=edge==0?prev.x+0.5:edge==1?0.5-prev.x:edge==2?prev.y+0.5:0.5-prev.y;\n"
        " for(int i=0;i<8;i++){if(i>=count)break;vec2 cur=poly[i];\n"
        " float dc=edge==0?cur.x+0.5:edge==1?0.5-cur.x:edge==2?cur.y+0.5:0.5-cur.y;\n"
        " if((dp>=0.0)!=(dc>=0.0)){if(out_count>=8)return 0.0;next_poly[out_count++]=mix(prev,cur,dp/(dp-dc));}\n"
        " if(dc>=0.0){if(out_count>=8)return 0.0;next_poly[out_count++]=cur;}prev=cur;dp=dc;}\n"
        " count=out_count;if(count<3)return 0.0;for(int i=0;i<8;i++){if(i>=count)break;poly[i]=next_poly[i];}}\n"
        " float area=0.0;vec2 prev=poly[count-1];for(int i=0;i<8;i++){if(i>=count)break;vec2 cur=poly[i];area+=prev.x*cur.y-prev.y*cur.x;prev=cur;}\n"
        " return clamp(abs(area)*0.5,0.0,1.0);}\n");
    put(fragment, "in vec3 v_tc0;\nin vec3 v_tc1;\nin float v_fog;\nuniform sampler2D u_tex0;\nuniform sampler2D u_tex1;\n"
        "uniform vec4 u_env_color0;\nuniform vec4 u_env_color1;\nuniform vec4 u_fog;\nuniform vec4 u_fog_color;\nuniform float u_alpha_ref;\n"
        "void main() {\n  vec4 primary = %s;\n  vec4 c = primary;\n", key->two_side ? "gl_FrontFacing ? v_color : v_back_color" : "v_color");
    for (int unit = 0; unit < FIXED_UNITS; unit++) unit_code(fragment, key, unit);
    if (fog) {
        switch (key->fog_mode) {
        case 0x0801: put(fragment, "  float f = exp(-(u_fog.x * v_fog) * (u_fog.x * v_fog));\n"); break;
        case 0x0800: put(fragment, "  float f = exp(-u_fog.x * v_fog);\n"); break;
        default: put(fragment, "  float f = (u_fog.z - v_fog) / (u_fog.z - u_fog.y);\n"); break;
        }
        put(fragment, "  c.rgb = mix(u_fog_color.rgb, c.rgb, clamp(f, 0.0, 1.0));\n");
    }
    if (key->point_smooth || key->line_smooth) put(fragment, "  float cov=coverage();if(cov<=0.0)discard;c.a*=cov;\n");
    if (key->point_fade) put(fragment, "  c.a *= v_point_fade;\n");
    if (alpha_test) {
        static const char *const tests[8] = {"false", "c.a < u_alpha_ref", "c.a == u_alpha_ref", "c.a <= u_alpha_ref",
            "c.a > u_alpha_ref", "c.a != u_alpha_ref", "c.a >= u_alpha_ref", "true"};
        put(fragment, "  if (!(%s)) discard;\n", tests[key->alpha_func & 7]);
    }
    if (key->caps >> CAP_COLOR_LOGIC_OP & 1) {
        static const char *const operations[] = {"uvec4(0u)", "s & d", "s & ~d", "s", "~s & d", "d", "s ^ d", "s | d",
            "~(s | d)", "~(s ^ d)", "~d", "s | ~d", "~s", "~s | d", "~(s & d)", "u_logic_max"};
        if (key->logic_dither) put(fragment, "  const int bayer[16] = int[16](0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5);\n"
            "  float threshold = (float(bayer[(int(gl_FragCoord.y) & 3) * 4 + (int(gl_FragCoord.x) & 3)]) + 0.5) / 16.0;\n");
        else put(fragment, "  float threshold = 0.0;\n");
        put(fragment, "  uvec4 s = min(uvec4(floor(clamp(c, 0.0, 1.0) * vec4(u_logic_max + 1u) + threshold)), u_logic_max);\n"
            "  uvec4 d = uvec4(floor(clamp(out_color, 0.0, 1.0) * vec4(u_logic_max) + 0.5));\n"
            "  c = vec4((%s) & u_logic_max) / vec4(max(u_logic_max, uvec4(1u)));\n", operations[key->logic_op & 15]);
    }
    put(fragment, "  out_color = c;\n}\n");
    return vertex->failed || fragment->failed ? BRIGHTON_GL_CAPACITY : 0;
}

static void build_geometry(const struct fixed_key *key, struct text *geometry) {
    put(geometry, "#version 310 es\n#extension GL_EXT_geometry_shader : require\nprecision highp float;\n"
        "layout(lines) in;layout(triangle_strip,max_vertices=4) out;\n"
        "%sin vec4 v_color[];%sin vec4 v_back_color[];%sout vec4 g_color;%sout vec4 g_back_color;\n"
        "in vec3 v_tc0[];in vec3 v_tc1[];in float v_fog[];out vec3 g_tc0;out vec3 g_tc1;out float g_fog;\n"
        "flat out vec2 g_line_a;flat out vec2 g_line_b;uniform vec4 u_viewport;uniform float u_line_width;\n",
        key->flat ? "flat " : "",key->flat ? "flat " : "",key->flat ? "flat " : "",key->flat ? "flat " : "");
    for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) if (key->caps >> (CAP_CLIP0 + i) & 1)
        put(geometry, "in float v_clip_%u[];\n", i);
    put(geometry, "void main(){vec4 a=gl_in[0].gl_Position,b=gl_in[1].gl_Position;float lo=0.0,hi=1.0;\n"
        "for(int plane=0;plane<6;plane++){int axis=plane/2;float fa=a.w+(plane%2==0?a[axis]:-a[axis]);\n"
        "float fb=b.w+(plane%2==0?b[axis]:-b[axis]);if(fa<0.0&&fb<0.0)return;\n"
        "if((fa<0.0)!=(fb<0.0)){float t=fa/(fa-fb);if(fa<0.0)lo=max(lo,t);else hi=min(hi,t);}}\n"
        "");
    for (unsigned i = 0; i < FIXED_CLIP_PLANES; i++) if (key->caps >> (CAP_CLIP0 + i) & 1)
        put(geometry, "{float fa=v_clip_%u[0],fb=v_clip_%u[1];if(fa<0.0&&fb<0.0)return;\n"
            "if((fa<0.0)!=(fb<0.0)){float t=fa/(fa-fb);if(fa<0.0)lo=max(lo,t);else hi=min(hi,t);}}\n", i, i);
    put(geometry, "if(lo>=hi)return;vec4 pa=mix(a,b,lo),pb=mix(a,b,hi);if(pa.w<=0.0||pb.w<=0.0)return;\n"
        "vec2 sa=(pa.xy/pa.w*0.5+0.5)*u_viewport.zw+u_viewport.xy;\n"
        "vec2 sb=(pb.xy/pb.w*0.5+0.5)*u_viewport.zw+u_viewport.xy;vec2 d=sb-sa;float len=length(d);if(len==0.0)return;\n"
        "vec2 n=vec2(-d.y,d.x)/len*(u_line_width*0.5+1.0);vec2 cap=d/len;\n"
        "for(int i=0;i<4;i++){bool end_point=i>=2;float t=end_point?hi:lo;vec4 p=end_point?pb:pa;\n"
        "vec2 offset=(i%2==0?n:-n)+(end_point?cap:-cap);p.xy+=offset*2.0/u_viewport.zw*p.w;gl_Position=p;\n"
        "g_line_a=sa;g_line_b=sb;g_color=%s;g_back_color=%s;\n"
        "g_tc0=mix(v_tc0[0],v_tc0[1],t);g_tc1=mix(v_tc1[0],v_tc1[1],t);g_fog=mix(v_fog[0],v_fog[1],t);EmitVertex();}EndPrimitive();}\n",
        key->flat ? "v_color[1]" : "mix(v_color[0],v_color[1],t)",key->flat ? "v_back_color[1]" : "mix(v_back_color[0],v_back_color[1],t)");
}

static GLuint compile(GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    GLint compiled = 0;
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (compiled) return shader;
    char log[512] = {0};
    glGetShaderInfoLog(shader, sizeof(log) - 1, NULL, log);
    BRIGHTON_GL_LOG("fixed function shader failed: %s", log);
    glDeleteShader(shader);
    return 0;
}

static int link_program(struct fixed_program *program, const struct fixed_key *key) {
    char *bytes = malloc(3 * SOURCE_CAPACITY);
    if (!bytes) return BRIGHTON_GL_CAPACITY;
    struct text vertex = {bytes, 0, SOURCE_CAPACITY, 0}, fragment = {bytes + SOURCE_CAPACITY, 0, SOURCE_CAPACITY, 0};
    struct text geometry = {bytes + 2 * SOURCE_CAPACITY, 0, SOURCE_CAPACITY, 0};
    if (key->line_smooth) build_geometry(key, &geometry);
    int result = geometry.failed ? BRIGHTON_GL_CAPACITY : build_shaders(key, &vertex, &fragment);
    GLuint vs = 0, fs = 0, gs = 0, id = 0;
    if (!result) {
        vs = compile(GL_VERTEX_SHADER, vertex.bytes);
        fs = compile(GL_FRAGMENT_SHADER, fragment.bytes);
        if (key->line_smooth) gs = compile(GL_GEOMETRY_SHADER_EXT, geometry.bytes);
        id = glCreateProgram();
        if (!vs || !fs || (key->line_smooth && !gs)) result = BRIGHTON_GL_GPU;
    }
    free(bytes);
    if (!result) {
        static const char *const attributes[] = {"a_position", "a_normal", "a_color", "a_texcoord0", "a_texcoord1", "a_pointsize", "a_matrix_index", "a_weight"};
        glAttachShader(id, vs);
        glAttachShader(id, fs);
        if (gs) glAttachShader(id, gs);
        for (GLuint i = 0; i < 8; i++) glBindAttribLocation(id, i, attributes[i]);
        glLinkProgram(id);
        GLint linked = 0;
        glGetProgramiv(id, GL_LINK_STATUS, &linked);
        if (!linked) {
            char log[512] = {0};
            glGetProgramInfoLog(id, sizeof(log) - 1, NULL, log);
            BRIGHTON_GL_LOG("fixed function program failed to link: %s", log);
            result = BRIGHTON_GL_GPU;
        }
    }
    if (vs) glDeleteShader(vs);
    if (fs) glDeleteShader(fs);
    if (gs) glDeleteShader(gs);
    if (result) {
        if (id) glDeleteProgram(id);
        return result;
    }
    program->key = *key;
    program->id = id;
#define LOCATION(field, name) program->field = glGetUniformLocation(id, name)
    LOCATION(projection, "u_projection"); LOCATION(palette, "u_palette[0]"); LOCATION(palette_normal, "u_palette_normal[0]");
    LOCATION(mvp, "u_mvp"); LOCATION(mv, "u_mv"); LOCATION(normal, "u_normal_matrix");
    LOCATION(texmat[0], "u_texmat0"); LOCATION(texmat[1], "u_texmat1");
    LOCATION(texture[0], "u_tex0"); LOCATION(texture[1], "u_tex1");
    LOCATION(env_color[0], "u_env_color0"); LOCATION(env_color[1], "u_env_color1");
    LOCATION(light_position, "u_light_position[0]"); LOCATION(light_ambient, "u_light_ambient[0]");
    LOCATION(light_diffuse, "u_light_diffuse[0]"); LOCATION(light_specular, "u_light_specular[0]");
    LOCATION(light_direction, "u_light_direction[0]"); LOCATION(light_attenuation, "u_light_attenuation[0]");
    LOCATION(light_spot, "u_light_spot[0]");
    LOCATION(mat_ambient, "u_mat_ambient"); LOCATION(mat_diffuse, "u_mat_diffuse"); LOCATION(mat_specular, "u_mat_specular");
    LOCATION(mat_emission, "u_mat_emission"); LOCATION(mat_shininess, "u_mat_shininess"); LOCATION(model_ambient, "u_model_ambient");
    LOCATION(fog, "u_fog"); LOCATION(fog_color, "u_fog_color"); LOCATION(alpha_ref, "u_alpha_ref");
    LOCATION(normal_scale, "u_normal_scale"); LOCATION(logic_max, "u_logic_max");
    LOCATION(clip, "u_clip[0]");
    LOCATION(viewport, "u_viewport"); LOCATION(line_width, "u_line_width");
    LOCATION(point, "u_point"); LOCATION(point_attenuation, "u_point_attenuation");
#undef LOCATION
    glUseProgram(id);
    if (program->texture[0] >= 0) glUniform1i(program->texture[0], 0);
    if (program->texture[1] >= 0) glUniform1i(program->texture[1], 1);
    return 0;
}

static void make_key(struct brighton_fixed *state, struct fixed_key *key) {
    memset(key, 0, sizeof(*key));
    for (unsigned cap = 0; cap < CAP_COUNT; cap++) if (state->cap[cap]) key->caps |= 1u << cap;
    /* switches that do not change the shader are left out so that they do not split the cache */
    key->caps &= ~(1u << CAP_LINE_SMOOTH | 1u << CAP_POINT_SMOOTH | 1u << CAP_MULTISAMPLE | 1u << CAP_SAMPLE_ALPHA_TO_ONE);
    key->logic_op = state->cap[CAP_COLOR_LOGIC_OP] ? state->logic_op : 0;
    key->logic_dither = state->cap[CAP_COLOR_LOGIC_OP] && glIsEnabled(GL_DITHER);
    key->draw_texture = state->drawing_texture;
    if (key->draw_texture) key->caps &= ~(1u << CAP_LIGHTING | 1u << CAP_COLOR_MATERIAL | 1u << CAP_NORMALIZE | 1u << CAP_PALETTE |
        1u << CAP_POINT_SPRITE | ((1u << FIXED_CLIP_PLANES) - 1) << CAP_CLIP0);
    key->vertex_units = key->caps >> CAP_PALETTE & 1 ? FIXED_VERTEX_UNITS : 0;
    key->flat = state->shade_model == 0x1D00;
    key->two_side = (key->caps >> CAP_LIGHTING & 1) && state->light_model_two_side;
    key->fog_mode = state->cap[CAP_FOG] ? state->fog_mode : 0;
    key->alpha_func = state->cap[CAP_ALPHA_TEST] ? state->alpha_func - 0x200 : 0;
    if (key->caps >> CAP_LIGHTING & 1) {
        for (unsigned i = 0; i < FIXED_LIGHTS; i++) if (state->cap[CAP_LIGHT0 + i]) key->light_mask |= 1u << i;
    } else key->caps &= ~(1u << CAP_NORMALIZE | 1u << CAP_RESCALE_NORMAL | 1u << CAP_COLOR_MATERIAL);
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) {
        if (!state->cap[CAP_TEXTURE0 + unit]) continue;
        const struct fixed_env *env = &state->env[unit];
        key->unit[unit].mode = env->mode;
        GLint format = fixed_texture_format(state, unit);
        key->unit[unit].alpha_only = format == GL_ALPHA || format == GL_ALPHA8_EXT;
        key->unit[unit].rgb_only = format == GL_RGB || format == GL_RGB8 || format == GL_RGB565 || format == GL_RGB16F ||
            format == GL_RGB32F || format == GL_LUMINANCE || format == GL_LUMINANCE8_EXT;
        key->unit[unit].coord_replace = !key->draw_texture && state->cap[CAP_POINT_SPRITE] && env->coord_replace;
        if (env->mode != 0x8570) continue;
        key->unit[unit].combine_rgb = env->combine_rgb;
        key->unit[unit].combine_alpha = env->combine_alpha;
        memcpy(key->unit[unit].source_rgb, env->source_rgb, sizeof(env->source_rgb));
        memcpy(key->unit[unit].operand_rgb, env->operand_rgb, sizeof(env->operand_rgb));
        memcpy(key->unit[unit].source_alpha, env->source_alpha, sizeof(env->source_alpha));
        memcpy(key->unit[unit].operand_alpha, env->operand_alpha, sizeof(env->operand_alpha));
        key->unit[unit].scale_rgb = (uint8_t)env->scale_rgb;
        key->unit[unit].scale_alpha = (uint8_t)env->scale_alpha;
    }
    int multisampled = state->cap[CAP_MULTISAMPLE] && fixed_samples(state) > 0;
    key->point_smooth = !key->draw_texture && state->drawing_points && state->cap[CAP_POINT_SMOOTH] && !state->cap[CAP_POINT_SPRITE] && !multisampled;
    key->line_smooth = !key->draw_texture && state->drawing_lines && state->cap[CAP_LINE_SMOOTH] && !multisampled;
    key->smooth_max = key->point_smooth ? (uint32_t)state->smooth_point_max : 0;
    if (key->line_smooth) key->two_side = 0;
    key->point_fade = !key->draw_texture && state->drawing_points && state->cap[CAP_MULTISAMPLE] && state->point_threshold > 0 && fixed_samples(state) > 0;
    key->point_size_array = state->array_enabled[BRIGHTON_ATTRIB_POINT_SIZE];
    key->point_attenuation = state->point_fade[0] != 1.0f || state->point_fade[1] != 0.0f || state->point_fade[2] != 0.0f;
}

static struct fixed_program *find_program(struct brighton_fixed *state, const struct fixed_key *key, int *result) {
    for (unsigned i = 0; i < state->program_count; i++) {
        if (state->programs[i].id && !memcmp(&state->programs[i].key, key, sizeof(*key))) {
            state->programs[i].used = ++state->sequence;
            return &state->programs[i];
        }
    }
    struct fixed_program *slot = NULL;
    for (unsigned i = 0; i < state->program_count; i++) if (!state->programs[i].id) { slot = &state->programs[i]; break; }
    if (!slot) {
        if (state->program_count < FIXED_PROGRAMS) slot = &state->programs[state->program_count++];
        else {
            /* the least recently used one goes, the app has more state combinations than the cache holds */
            slot = &state->programs[0];
            for (unsigned i = 1; i < FIXED_PROGRAMS; i++) if (state->programs[i].used < slot->used) slot = &state->programs[i];
            glUseProgram(0);
            glDeleteProgram(slot->id);
            memset(slot, 0, sizeof(*slot));
        }
    }
    *result = link_program(slot, key);
    if (*result) {
        memset(slot, 0, sizeof(*slot));
        return NULL;
    }
    slot->used = ++state->sequence;
    return slot;
}

static void upload_lights(struct brighton_fixed *state, const struct fixed_program *program) {
    float position[FIXED_LIGHTS][4], ambient[FIXED_LIGHTS][4], diffuse[FIXED_LIGHTS][4], specular[FIXED_LIGHTS][4];
    float direction[FIXED_LIGHTS][3], attenuation[FIXED_LIGHTS][4], spot[FIXED_LIGHTS][2];
    for (int i = 0; i < FIXED_LIGHTS; i++) {
        const struct fixed_light *light = &state->light[i];
        memcpy(position[i], light->position, 16);
        memcpy(ambient[i], light->ambient, 16);
        memcpy(diffuse[i], light->diffuse, 16);
        memcpy(specular[i], light->specular, 16);
        memcpy(direction[i], light->direction, 12);
        attenuation[i][0] = light->constant;
        attenuation[i][1] = light->linear;
        attenuation[i][2] = light->quadratic;
        attenuation[i][3] = 0;
        spot[i][0] = light->exponent;
        /* a cutoff of 180 degrees is no spot, its cosine -1 is what the shader tests for */
        spot[i][1] = light->cutoff >= 180.0f ? -1.0f : cosf(light->cutoff * 3.14159265358979f / 180.0f);
    }
    if (program->light_position >= 0) glUniform4fv(program->light_position, FIXED_LIGHTS, position[0]);
    if (program->light_ambient >= 0) glUniform4fv(program->light_ambient, FIXED_LIGHTS, ambient[0]);
    if (program->light_diffuse >= 0) glUniform4fv(program->light_diffuse, FIXED_LIGHTS, diffuse[0]);
    if (program->light_specular >= 0) glUniform4fv(program->light_specular, FIXED_LIGHTS, specular[0]);
    if (program->light_direction >= 0) glUniform3fv(program->light_direction, FIXED_LIGHTS, direction[0]);
    if (program->light_attenuation >= 0) glUniform4fv(program->light_attenuation, FIXED_LIGHTS, attenuation[0]);
    if (program->light_spot >= 0) glUniform2fv(program->light_spot, FIXED_LIGHTS, spot[0]);
}

enum uniform_group {
    UNIFORM_MODELVIEW, UNIFORM_PROJECTION, UNIFORM_PALETTE, UNIFORM_TEXTURE0, UNIFORM_TEXTURE1,
    UNIFORM_ENV0, UNIFORM_ENV1, UNIFORM_LIGHTS, UNIFORM_MATERIAL, UNIFORM_AMBIENT, UNIFORM_CLIP,
    UNIFORM_FOG, UNIFORM_FOG_COLOR, UNIFORM_ALPHA, UNIFORM_POINT, UNIFORM_POINT_FADE, UNIFORM_VIEWPORT, UNIFORM_LINE_WIDTH
};

static int uniform_changed(struct fixed_program *program, enum uniform_group group, void *previous,
    const void *value, size_t bytes) {
    uint32_t bit = 1u << group;
    if ((program->uniform_valid & bit) && !memcmp(previous, value, bytes)) return 0;
    memcpy(previous, value, bytes);
    program->uniform_valid |= bit;
    if (brighton_stats_on()) brighton_stats_add(BRIGHTON_STAT_FIXED_UNIFORM_GROUPS, 1);
    return 1;
}

int fixed_use_program(struct brighton_fixed *state, struct brighton_client_arrays *arrays) {
    if (!state->cap[CAP_MULTISAMPLE] && !state->multisample_supported) {
        if (fixed_samples(state)) return BRIGHTON_GL_UNSUPPORTED;
    }
    struct fixed_key key;
    make_key(state, &key);
    if (key.vertex_units) key.vertex_units = (uint8_t)arrays->attrib[BRIGHTON_ATTRIB_MATRIX_INDEX].size;
    int result = 0;
    struct fixed_program *program = find_program(state, &key, &result);
    if (!program) return result;
    glUseProgram(program->id);
    state->program_bound = 1;
    if (key.line_smooth) {
        state->restore_cull = glIsEnabled(GL_CULL_FACE);
        state->restore_offset = glIsEnabled(GL_POLYGON_OFFSET_FILL);
        glDisable(GL_CULL_FACE);
        glDisable(GL_POLYGON_OFFSET_FILL);
    }
    struct fixed_uniform_values *values = &program->uniforms;
    const float *mv = state->modelview[state->modelview_top];
    const float *projection = state->projection[state->projection_top];
    int modelview_changed = uniform_changed(program, UNIFORM_MODELVIEW, values->modelview, mv, 16 * sizeof(float));
    int projection_changed = uniform_changed(program, UNIFORM_PROJECTION, values->projection, projection, 16 * sizeof(float));
    if (projection_changed && program->projection >= 0) glUniformMatrix4fv(program->projection, 1, GL_FALSE, projection);
    if ((program->palette >= 0 || program->palette_normal >= 0) &&
        uniform_changed(program, UNIFORM_PALETTE, values->palette, state->palette, sizeof(values->palette))) {
        if (program->palette >= 0) glUniformMatrix4fv(program->palette, FIXED_PALETTE_MATRICES, GL_FALSE, state->palette[0]);
        if (program->palette_normal >= 0) {
            float matrices[FIXED_PALETTE_MATRICES][9];
            for (unsigned i = 0; i < FIXED_PALETTE_MATRICES; i++) normal_matrix(state->palette[i], matrices[i]);
            glUniformMatrix3fv(program->palette_normal, FIXED_PALETTE_MATRICES, GL_FALSE, matrices[0]);
        }
    }
    if ((modelview_changed || projection_changed) && program->mvp >= 0) {
        float mvp[16];
        fixed_matrix_multiply(mvp, projection, mv);
        glUniformMatrix4fv(program->mvp, 1, GL_FALSE, mvp);
    }
    if (modelview_changed && program->mv >= 0) glUniformMatrix4fv(program->mv, 1, GL_FALSE, mv);
    if (modelview_changed && (program->normal >= 0 || program->normal_scale >= 0)) {
        float normal[9];
        normal_matrix(mv, normal);
        if (program->normal >= 0) glUniformMatrix3fv(program->normal, 1, GL_FALSE, normal);
        float length = sqrtf(normal[6] * normal[6] + normal[7] * normal[7] + normal[8] * normal[8]);
        if (program->normal_scale >= 0) glUniform1f(program->normal_scale, length ? 1 / length : 0);
    }
    if (key.caps >> CAP_COLOR_LOGIC_OP & 1) {
        GLint framebuffer = 0, type = GL_UNSIGNED_NORMALIZED;
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &framebuffer);
        if (framebuffer) {
            GLint object = GL_NONE;
            glGetFramebufferAttachmentParameteriv(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &object);
            if (object != GL_NONE) glGetFramebufferAttachmentParameteriv(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE, &type);
        }
        if (type != GL_UNSIGNED_NORMALIZED) return BRIGHTON_GL_UNSUPPORTED;
        const GLenum names[] = {GL_RED_BITS, GL_GREEN_BITS, GL_BLUE_BITS, GL_ALPHA_BITS};
        GLuint maximum[4];
        for (unsigned i = 0; i < 4; i++) {
            GLint bits = 0;
            glGetIntegerv(names[i], &bits);
            maximum[i] = bits > 0 && bits <= 16 ? (1u << bits) - 1 : 0;
        }
        if (program->logic_max >= 0) glUniform4uiv(program->logic_max, 1, maximum);
        state->restore_blend = glIsEnabled(GL_BLEND);
        state->restore_dither = glIsEnabled(GL_DITHER);
        glDisable(GL_BLEND);
        glDisable(GL_DITHER);
    }
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) {
        const float *matrix = state->texture[unit][state->texture_top[unit]];
        if (program->texmat[unit] >= 0 && uniform_changed(program, UNIFORM_TEXTURE0 + unit,
            values->texmat[unit], matrix, sizeof(values->texmat[unit])))
            glUniformMatrix4fv(program->texmat[unit], 1, GL_FALSE, matrix);
        if (program->env_color[unit] >= 0 && uniform_changed(program, UNIFORM_ENV0 + unit,
            values->env_color[unit], state->env[unit].color, sizeof(values->env_color[unit])))
            glUniform4fv(program->env_color[unit], 1, state->env[unit].color);
    }
    if (key.caps >> CAP_LIGHTING & 1) {
        if (uniform_changed(program, UNIFORM_LIGHTS, values->light, state->light, sizeof(values->light))) upload_lights(state, program);
        if (uniform_changed(program, UNIFORM_MATERIAL, &values->material, &state->material, sizeof(values->material))) {
            if (program->mat_ambient >= 0) glUniform4fv(program->mat_ambient, 1, state->material.ambient);
            if (program->mat_diffuse >= 0) glUniform4fv(program->mat_diffuse, 1, state->material.diffuse);
            if (program->mat_specular >= 0) glUniform4fv(program->mat_specular, 1, state->material.specular);
            if (program->mat_emission >= 0) glUniform4fv(program->mat_emission, 1, state->material.emission);
            if (program->mat_shininess >= 0) glUniform1f(program->mat_shininess, state->material.shininess);
        }
        if (program->model_ambient >= 0 && uniform_changed(program, UNIFORM_AMBIENT, values->model_ambient,
            state->model_ambient, sizeof(values->model_ambient))) glUniform4fv(program->model_ambient, 1, state->model_ambient);
    }
    if (program->clip >= 0 && uniform_changed(program, UNIFORM_CLIP, values->clip, state->clip, sizeof(values->clip)))
        glUniform4fv(program->clip, FIXED_CLIP_PLANES, state->clip[0]);
    const float fog[4] = {state->fog_density, state->fog_start, state->fog_end, 0};
    if (program->fog >= 0 && uniform_changed(program, UNIFORM_FOG, values->fog, fog, sizeof(fog)))
        glUniform4fv(program->fog, 1, fog);
    if (program->fog_color >= 0 && uniform_changed(program, UNIFORM_FOG_COLOR, values->fog_color,
        state->fog_color, sizeof(values->fog_color))) glUniform4fv(program->fog_color, 1, state->fog_color);
    if (program->alpha_ref >= 0 && uniform_changed(program, UNIFORM_ALPHA, &values->alpha_ref, &state->alpha_ref, sizeof(float)))
        glUniform1f(program->alpha_ref, state->alpha_ref);
    if (program->viewport >= 0) {
        GLfloat viewport[4];
        glGetFloatv(GL_VIEWPORT, viewport);
        if (uniform_changed(program, UNIFORM_VIEWPORT, values->viewport, viewport, sizeof(viewport))) glUniform4fv(program->viewport, 1, viewport);
    }
    if (program->line_width >= 0) {
        GLfloat width = 1;
        glGetFloatv(GL_LINE_WIDTH, &width);
        width = floorf(fminf(32, fmaxf(1, width)) * 8 + 0.5f) / 8;
        if (uniform_changed(program, UNIFORM_LINE_WIDTH, &values->line_width, &width, sizeof(width))) glUniform1f(program->line_width, width);
    }
    const float point[4] = {state->point_size, state->point_min, state->point_max, state->point_threshold};
    if (program->point >= 0 && uniform_changed(program, UNIFORM_POINT, values->point, point, sizeof(point)))
        glUniform4fv(program->point, 1, point);
    if (program->point_attenuation >= 0 && uniform_changed(program, UNIFORM_POINT_FADE, values->point_fade,
        state->point_fade, sizeof(values->point_fade))) glUniform3fv(program->point_attenuation, 1, state->point_fade);
    /* an array the app has not enabled is the constant of its current value */
    if (!state->array_enabled[BRIGHTON_ATTRIB_NORMAL]) glVertexAttrib3fv(BRIGHTON_ATTRIB_NORMAL, state->normal);
    if (!state->array_enabled[BRIGHTON_ATTRIB_COLOR]) glVertexAttrib4fv(BRIGHTON_ATTRIB_COLOR, state->color);
    for (unsigned unit = 0; unit < FIXED_UNITS; unit++) {
        if (!key.draw_texture && !state->array_enabled[BRIGHTON_ATTRIB_TEXCOORD0 + unit]) glVertexAttrib4fv(BRIGHTON_ATTRIB_TEXCOORD0 + unit, state->texcoord[unit]);
    }
    if (!state->array_enabled[BRIGHTON_ATTRIB_POINT_SIZE]) glVertexAttrib1f(BRIGHTON_ATTRIB_POINT_SIZE, state->point_size);
    (void)arrays;
    return 0;
}

void fixed_release_programs(struct brighton_fixed *state) {
    for (unsigned i = 0; i < state->program_count; i++) if (state->programs[i].id) glDeleteProgram(state->programs[i].id);
    state->program_count = 0;
}
