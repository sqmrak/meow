#ifndef BRIGHTON_IOS_GL_H
#define BRIGHTON_IOS_GL_H

#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdint.h>
#include <stddef.h>
#include "brighton_gl_bridge.h"
#include "brighton_ios_gl_format.h"

enum brighton_gl_status {
    BRIGHTON_GL_OK = 0,
    BRIGHTON_GL_ARGUMENT = -1,
    BRIGHTON_GL_STALE = -2,
    BRIGHTON_GL_CAPACITY = -3,
    BRIGHTON_GL_THREAD = -4,
    BRIGHTON_GL_BUSY = -5,
    BRIGHTON_GL_EGL = -6,
    BRIGHTON_GL_GPU = -7,
    BRIGHTON_GL_UNSUPPORTED = -8,
    BRIGHTON_GL_MEMORY = -9
};

/* producer calls stay on the emulation thread; shared contexts share GL objects */
int brighton_ios_gl_create(uint32_t share, uint32_t *context);
int brighton_ios_gl_current(uint32_t context);
int brighton_ios_gl_destroy(uint32_t context);
int brighton_ios_gl_surface_create(uint32_t context, uint32_t width, uint32_t height, uint32_t *surface);
int brighton_ios_gl_surface_bind(uint32_t context, uint32_t surface);
int brighton_ios_gl_surface_destroy(uint32_t context, uint32_t surface);
int brighton_ios_gl_present(uint32_t context, uint32_t surface);
/* map ios framebuffer zero to this context-local FBO */
int brighton_ios_gl_framebuffer(uint32_t context, GLuint *framebuffer);
/* arguments exclude the hidden driver context; pointer calls are rejected
   GL errors remain in the current context for the ios glGetError call */
int brighton_ios_gl_scalar(uint32_t context, uint32_t slot, const uint32_t *words, size_t count, uint32_t *result);
int32_t brighton_ios_gl_execute(uint32_t context, uint32_t slot, const uint32_t *words,
    size_t count, brighton_gl_memory memory, void *owner, uint32_t *result);
/* storage keyed by a ios IOSurface id, shared by contexts and the display
   bind makes the texture currently bound to GL_TEXTURE_2D an alias of the image, creating it first
   present publishes the image through the same acquire and release path as surfaces
   images are evicted least recently bound first, the ios reports no surface release */
/* created is 1 when the image is new or was recreated, so its pixels are undefined */
int brighton_ios_gl_image_bind(uint32_t context, uint32_t key, uint32_t width, uint32_t height, uint32_t *created);
/* copy CPU-written pixels into the image bound to GL_TEXTURE_2D, the whole surface every time */
int brighton_ios_gl_image_upload(uint32_t context, uint32_t key, const uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format);
/* the pixels the gpu drew into an image, in the row order of an upload, for an ios cpu read of its IOSurface. BGRA only,
   stride a multiple of 4, read in `context`, which must be the one that drew so that its work is complete */
int brighton_ios_gl_image_read(uint32_t context, uint32_t key, uint8_t *pixels, uint32_t stride,
    uint32_t width, uint32_t height, int format);
int brighton_ios_gl_image_present(uint32_t context, uint32_t key);
int brighton_ios_gl_image_destroy(uint32_t key);
/* an EAGL drawable: the renderbuffer bound now becomes host storage of this size, drawn by the app
   attach creates RGBA8 storage, attach_rgb565 creates RGB565 storage with the same ABI
   both take the IOSurface key the layer will show, present copies the frame upside down into that image
   so that CoreAnimation, which reads IOSurface rows top first, samples it like a cpu-written surface
   storage survives presentation for EAGL retained backing, detach drops it */
enum { BRIGHTON_GL_DRAWABLE_ATTACH = 0, BRIGHTON_GL_DRAWABLE_PRESENT = 1, BRIGHTON_GL_DRAWABLE_DETACH = 2,
    BRIGHTON_GL_DRAWABLE_ATTACH_RGB565 = 3 };
int brighton_ios_gl_drawable(uint32_t context, uint32_t operation, uint32_t key, uint32_t width, uint32_t height);
/* argument words of an ES2 dispatch slot, or UNSUPPORTED for slots with no ES2 call */
int brighton_ios_gl_arity(uint32_t slot);
/* queue a ios-visible GL error, used when a slot has no ES2 equivalent */
int brighton_ios_gl_error(uint32_t context, uint32_t error);
/* the ios glGetString answers, NUL terminated; an unknown name is UNSUPPORTED (GL_INVALID_ENUM) */
int brighton_ios_gl_string(uint32_t context, uint32_t name, char *output, uint32_t capacity, uint32_t *length);
int brighton_ios_gl_has_frame(void);
/* shows the newest presented image again, after the display drew something else over it */
int brighton_ios_gl_repeat(void);
/* a dark-to-lit transition requires a fresh presentation before acquire or repeat can show pixels */
void brighton_ios_gl_panel_lit(int lit);

struct brighton_gl_frame {
    uint64_t lease;
    uint32_t width, height;
    /* 1 when row zero is the top row, as in ios IOSurface memory, 0 for GL's bottom-left origin */
    uint32_t top_origin;
};

/* the consumer must have its own ES context on the shared EGL display
   acquire imports a completed image into texture, BUSY leaves it queued
   release queues a consumer fence before allowing the producer to reuse it */
int brighton_ios_gl_acquire(GLuint texture, struct brighton_gl_frame *frame);
int brighton_ios_gl_release(uint64_t lease);

#endif
