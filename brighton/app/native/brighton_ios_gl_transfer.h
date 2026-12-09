#ifndef BRIGHTON_IOS_GL_TRANSFER_H
#define BRIGHTON_IOS_GL_TRANSFER_H
#include "brighton_ios_gl.h"
#include <EGL/eglext.h>
#include <GLES2/gl2ext.h>

#define BRIGHTON_CLIENT_ATTRIBS 16

/* what glVertexAttribPointer last set for an attribute: an ios client array (active), mapped or staged for the host
   draw and streamed only under a vertex array object, or an offset into `buffer`. a size of 0 was never pointed */
struct brighton_client_array {
    uint32_t pointer, stride;
    GLuint buffer;
    uint16_t size, type;
    uint8_t normalized, active;
};

/* ES2 cannot read a buffer back, so the draw that scans indices for the vertex range and the buffer reads
   of the ios keep the bytes uploaded to each buffer, up to a total. the copies are of the share group, buffers are
   shared by its contexts, and there is one for every live buffer: a game makes hundreds (cocos2d gives every particle
   system two), a draw whose index buffer has no copy is refused */
#define BRIGHTON_SHADOW_LIMIT (32u * 1024u * 1024u)

#define BRIGHTON_INDEX_RANGES 8
struct brighton_index_range {
    uint32_t offset, count, width, minimum, maximum;
};

struct brighton_element_shadow {
    GLuint buffer;
    /* the size of the host buffer, kept when the total has no room for its bytes: the draw checks need it */
    uint32_t size;
    uint8_t *data;
    /* an element buffer, which the draws need, is kept over an array buffer when the total is full */
    uint8_t element;
    uint64_t used;
    /* every upload drops these ranges, including writes through another target or shared context */
    struct brighton_index_range ranges[BRIGHTON_INDEX_RANGES];
    unsigned range_count, range_next;
    struct brighton_element_shadow *next;
};

/* chained by buffer name, grown with the count */
struct brighton_shadow_table {
    struct brighton_element_shadow **slots;
    uint32_t capacity, count;
    uint64_t bytes, tick;
};
void brighton_gl_shadow_table_release(struct brighton_shadow_table *table);

/* ios names never expose host EGL handles */
#define BRIGHTON_EXTRA_NAMES 256

struct brighton_extra_state {
    uint8_t fences[BRIGHTON_EXTRA_NAMES];
    EGLSyncKHR fence_syncs[BRIGHTON_EXTRA_NAMES];
    GLuint queries[BRIGHTON_EXTRA_NAMES];
    GLenum query_targets[BRIGHTON_EXTRA_NAMES];
    GLuint active_query;
    uint8_t active_query_deleted;
    GLenum active_query_target, error;
    EGLDisplay display;
    struct brighton_sync_group *sync_group;
    PFNGLGENQUERIESEXTPROC gen_queries;
    PFNGLDELETEQUERIESEXTPROC delete_queries;
    PFNGLBEGINQUERYEXTPROC begin_query;
    PFNGLENDQUERYEXTPROC end_query;
    PFNGLGETQUERYOBJECTUIVEXTPROC query_result;
    PFNGLLABELOBJECTEXTPROC label_object;
    PFNGLGETOBJECTLABELEXTPROC get_label;
    PFNGLDISCARDFRAMEBUFFEREXTPROC discard_framebuffer;
    PFNGLCOPYIMAGESUBDATAEXTPROC copy_image;
    PFNGLDEBUGMESSAGEINSERTKHRPROC insert_marker;
    PFNGLPUSHDEBUGGROUPKHRPROC push_marker;
    PFNGLPOPDEBUGGROUPKHRPROC pop_marker;
    uint32_t marker_depth, marker_limit, marker_length;
    GLuint texture_fetch[6], texture_fetch_buffer, texture_fetch_sampler;
};

struct brighton_vao_state {
    uint64_t enabled;
    struct brighton_client_array attrib[BRIGHTON_CLIENT_ATTRIBS];
};

struct brighton_client_arrays {
    struct brighton_client_array attrib[BRIGHTON_CLIENT_ATTRIBS];
    /* a draw under a vertex array object uploads its client vertices and indices to one stream buffer each */
    GLuint stream, stream_elements;
    /* the ios keeps attribute pointers and enables per vertex array object. `attrib` and `attrib_enabled` are the bound
       one's, the others are kept here by name while they are not bound, the default one (name 0) included */
    GLuint vao;
    struct brighton_vao_state *saved;
    /* the name of each saved record, apart from the records: a game has hundreds and every bind searches them */
    GLuint *saved_names;
    uint32_t saved_count, saved_capacity;
    uint8_t *vertex_scratch, *index_scratch;
    uint32_t vertex_scratch_capacity, index_scratch_capacity;
    /* APPLE_row_bytes: the ios glPixelStorei rows, 0 keeps the alignment rule. ES2 has no row length */
    uint32_t unpack_row_bytes, pack_row_bytes;
    /* the renderbuffer of an EAGL drawable is a host texture, so framebuffer attachments and size queries of
       that name are answered from it */
    struct brighton_extra_state extra;
    /* the es1 pipeline, made when the app first calls it */
    struct brighton_fixed *fixed;
    /* the program the ios asked for, the host holds another one while a fixed function draw runs */
    GLuint ios_program, ios_pipeline;
    /* the unit glActiveTexture selected, es1 enables and sets the environment of that unit */
    uint32_t active_unit;
    GLuint drawable_renderbuffer, drawable_texture;
    uint32_t drawable_width, drawable_height, drawable_format;
    /* validate_vertices result kept while no call changed the host vertex arrays or buffers, see brighton_gl_vertex_note */
    uint64_t vertex_generation;
    uint32_t vertex_last;
    /* attributes that glEnableVertexAttribArray and the es1 client states switched on in the bound vertex array
       object, and the ones the current draw streamed from client memory. the draw checks read these records and
       never the host: a glGetVertexAttrib cost several microseconds on adreno 830 and a draw made 20 to 40 */
    uint64_t attrib_enabled;
    uint16_t attrib_streamed;
};

/* every call goes through here before it runs: one that is not known to leave the host attribute arrays and buffer
   sizes alone ends the validity of the draw checks, in every context because buffers are shared */
void brighton_gl_vertex_note(struct brighton_client_arrays *arrays, uint32_t slot, const uint32_t *words, size_t count);

/* glBindVertexArrayOES and glDeleteVertexArraysOES went through: the attribute records follow the bound object.
   `name` is the binding the host has after the call, a refused bind leaves the records where they were.
   CAPACITY when the records of the object that was bound cannot be kept, they stay current then */
int brighton_gl_vao_bound(struct brighton_client_arrays *arrays, GLuint name);
void brighton_gl_vaos_deleted(struct brighton_client_arrays *arrays, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner);

/* the es1 client states reach the host through the fixed pipeline, this keeps the enabled mask in step */
void brighton_gl_attrib_enable(struct brighton_client_arrays *arrays, uint32_t index, int enabled);

void brighton_client_arrays_release(struct brighton_client_arrays *arrays);

/* glVertexAttribPointer for a client array or a buffer offset, the draw paths stream what is client memory */
int brighton_gl_attrib_pointer(struct brighton_client_arrays *arrays, uint32_t index, uint32_t size, uint32_t type,
    uint32_t normalized, uint32_t stride, uint32_t pointer);

/* ios memory access of the transfer layer, for the modules that share its limits */
int brighton_gl_transfer(brighton_gl_memory memory, void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count);

struct brighton_pixel_store {
    GLint alignment, row_length, skip_rows, skip_pixels, buffer;
};

void brighton_gl_pixel_store_begin(int read, GLint alignment, GLint row_length, struct brighton_pixel_store *saved);
void brighton_gl_pixel_store_end(int read, const struct brighton_pixel_store *saved);

/* called with the producer context current, under the driver's lock */
int brighton_ios_gl_extra_initialize(struct brighton_extra_state *state, EGLDisplay display,
    struct brighton_extra_state *share, const char *extensions);
int brighton_ios_gl_extra_release(struct brighton_extra_state *state);
struct brighton_fixed_textures *brighton_gl_fixed_textures(struct brighton_extra_state *state);
struct brighton_shadow_table *brighton_gl_shadow_table(struct brighton_extra_state *state);
/* glDeleteBuffers went through: the copies of those buffers go too, and the bound vertex array object lets go of them */
void brighton_gl_buffers_deleted(struct brighton_client_arrays *arrays, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner);
void brighton_gl_storage_deleted(struct brighton_extra_state *state, const GLuint *names, uint32_t count);
int brighton_gl_has_extension(const char *list, const char *name);
/* the sampler swizzle of the texture bound to target, a BRIGHTON_SWIZZLE_* kind */
void brighton_gl_texture_swizzle(GLenum target, unsigned kind);

/* errors of emulated calls stay in state->error until the owning context queues them */
int brighton_ios_gl_extra(uint32_t slot, const uint32_t *words, size_t count, brighton_gl_memory memory, void *owner,
    struct brighton_extra_state *state, GLuint default_framebuffer, uint32_t *output);

int brighton_ios_gl_pointer(uint32_t slot, const uint32_t *words, size_t count,
    brighton_gl_memory memory, void *owner, GLuint default_framebuffer, struct brighton_client_arrays *arrays, uint32_t *result);
#endif
