#ifndef BRIGHTON_IOS_GL_FIXED_H
#define BRIGHTON_IOS_GL_FIXED_H

#include "brighton_ios_gl_transfer.h"

/* the ES1.1 fixed pipeline runs generated GLSL on host ES3.1, with ios memory streamed by the ES2 paths
   hardware clipping requires EXT_clip_cull_distance, logic ops require coherent EXT_shader_framebuffer_fetch
   smooth lines require EXT_geometry_shader, multisample switches require EXT_multisample_compatibility */

struct brighton_fixed;

/* vertex attribute of each ES1 client array, the es2 draw paths see them as ordinary attributes */
enum { BRIGHTON_ATTRIB_POSITION = 0, BRIGHTON_ATTRIB_NORMAL = 1, BRIGHTON_ATTRIB_COLOR = 2,
       BRIGHTON_ATTRIB_TEXCOORD0 = 3, BRIGHTON_ATTRIB_TEXCOORD1 = 4, BRIGHTON_ATTRIB_POINT_SIZE = 5,
       BRIGHTON_ATTRIB_MATRIX_INDEX = 6, BRIGHTON_ATTRIB_WEIGHT = 7 };

/* slots the ES1 api owns, glEnable family and queries that carry es1 names; UNSUPPORTED hands the slot on */
int brighton_fixed_call(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, uint32_t *output);

/* glGetFloatv, glGetIntegerv and glGetBooleanv of a name only es1 has: UNSUPPORTED when it is not one */
int brighton_fixed_query(struct brighton_client_arrays *arrays, uint32_t slot, uint32_t name, uint32_t address,
    brighton_gl_memory memory, void *owner);

/* a slot that changed state the fixed pipeline mirrors, called after the host call succeeded */
void brighton_fixed_observe(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner);

/* storage changes invalidate the shared base-level format, format 0 asks the host once at the next draw */
void brighton_gl_texture_note(struct brighton_client_arrays *arrays, GLenum target, GLint level, GLint format);
/* restoring a deleted name binds its live replacement, the deleted native object cannot be rebound */
void brighton_gl_texture_restore(struct brighton_client_arrays *arrays, uint32_t unit);
void brighton_fixed_samples_invalidate(struct brighton_client_arrays *arrays);

/* before and after a draw made with no program bound: the host gets the generated program and its uniforms */
int brighton_fixed_draw_ready(struct brighton_client_arrays *arrays);
int32_t brighton_gl_fixed_value(float value);
int brighton_fixed_begin(struct brighton_client_arrays *arrays, GLenum mode);
void brighton_fixed_end(struct brighton_client_arrays *arrays);

int brighton_fixed_prepare(struct brighton_client_arrays *arrays);
int brighton_fixed_copy_attributes(struct brighton_client_arrays *destination, const struct brighton_client_arrays *source);
int brighton_fixed_copy_texture_parameters(struct brighton_client_arrays *destination, const struct brighton_client_arrays *source, unsigned unit);
void brighton_fixed_release(struct brighton_client_arrays *arrays);

#endif
