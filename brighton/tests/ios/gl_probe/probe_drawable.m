// the drawable half of the probe: a CAEAGLLayer without a window, rendered and presented through EAGL
#import <Foundation/Foundation.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdint.h>
#include "probe.h"

// IOSurface is a private framework in this SDK: look up what the render server would composite
typedef void *(*SurfaceLookup)(uint32_t);
typedef size_t (*SurfaceSize)(void *);
typedef void *(*SurfaceBase)(void *);
typedef uint32_t (*SurfaceFormat)(void *);
typedef int32_t (*SurfaceLock)(void *, uint32_t, uint32_t *);

static void inspect_surfaces(unsigned expected_oriented, unsigned expected_green) {
    void *library = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
    SurfaceLookup lookup = library ? (SurfaceLookup)dlsym(library, "IOSurfaceLookup") : NULL;
    SurfaceSize width = library ? (SurfaceSize)dlsym(library, "IOSurfaceGetWidth") : NULL;
    SurfaceSize height = library ? (SurfaceSize)dlsym(library, "IOSurfaceGetHeight") : NULL;
    SurfaceSize row_bytes = library ? (SurfaceSize)dlsym(library, "IOSurfaceGetBytesPerRow") : NULL;
    SurfaceBase base = library ? (SurfaceBase)dlsym(library, "IOSurfaceGetBaseAddress") : NULL;
    SurfaceFormat format = library ? (SurfaceFormat)dlsym(library, "IOSurfaceGetPixelFormat") : NULL;
    SurfaceLock lock = library ? (SurfaceLock)dlsym(library, "IOSurfaceLock") : NULL;
    SurfaceLock unlock = library ? (SurfaceLock)dlsym(library, "IOSurfaceUnlock") : NULL;
    PROBE_CHECK(lookup && width && height && row_bytes && base && format && lock && unlock);
    if (!(lookup && width && height && row_bytes && base && format && lock && unlock)) return;
    unsigned found = 0, oriented = 0, green = 0;
    for (uint32_t id = 1; id < 40; id++) {
        void *surface = lookup(id);
        if (!surface) continue;
        const size_t w = width(surface), h = height(surface), stride = row_bytes(surface);
        if (w != 64 || h != 32 || format(surface) != 0x42475241 || stride < w * 4) { CFRelease(surface); continue; }
        // a GPU-backed surface becomes readable only after a successful CPU read lock
        int32_t locked = lock(surface, 1, NULL);
        PROBE_CHECK(locked == 0);
        if (locked != 0) { CFRelease(surface); continue; }
        const uint8_t *pixels = base(surface);
        PROBE_CHECK(pixels != NULL);
        if (!pixels) { PROBE_CHECK(unlock(surface, 1, NULL) == 0); CFRelease(surface); continue; }
        const uint8_t *last = pixels + (h - 1) * stride;
        printf("surface %u %zux%zu format %08x top %02x %02x %02x %02x bottom %02x %02x %02x %02x\n", id, w, h, format(surface),
            pixels[0], pixels[1], pixels[2], pixels[3], last[0], last[1], last[2], last[3]);
        found++;
        /* BGRA: blue on the top row, red on the bottom one */
        if (pixels[0] == 255 && pixels[1] == 0 && pixels[2] == 0 && pixels[3] == 255 && last[0] == 0 && last[1] == 0 && last[2] == 255 && last[3] == 255) oriented++;
        if (w == 64 && pixels[0] == 0 && pixels[1] == 255 && pixels[2] == 0 && pixels[3] == 255 && last[1] == 255) green++;
        PROBE_CHECK(unlock(surface, 1, NULL) == 0);
        CFRelease(surface);
    }
    PROBE_CHECK(found > 0);
    PROBE_CHECK(oriented == expected_oriented);
    PROBE_CHECK(green == expected_green);
}

void probe_drawable(void) {
    CAEAGLLayer *layer = [CAEAGLLayer layer];
    layer.frame = CGRectMake(0, 0, 64, 32);
    layer.opaque = YES;
    layer.drawableProperties = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithBool:NO], kEAGLDrawablePropertyRetainedBacking, kEAGLColorFormatRGBA8, kEAGLDrawablePropertyColorFormat, nil];
    printf("layer=%p\n", layer);
    fflush(stdout);
    EAGLContext *context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    PROBE_CHECK(context != nil && [EAGLContext setCurrentContext:context]);
    if (!context) return;
    GLuint framebuffer, renderbuffer;
    glGenFramebuffers(1, &framebuffer);
    glGenRenderbuffers(1, &renderbuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
    BOOL storage = [context renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
    printf("renderbufferStorage=%d\n", storage);
    fflush(stdout);
    PROBE_CHECK(storage);
    if (storage) {
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer);
        GLint width = 0, height = 0;
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &width);
        glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &height);
        printf("drawable %dx%d status=%x\n", width, height, glCheckFramebufferStatus(GL_FRAMEBUFFER));
        glViewport(0, 0, width, height);
        /* blue everywhere, red in the bottom half: the surface keeps GL's bottom rows last */
        glClearColor(0.0f, 0.0f, 1.0f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glEnable(GL_SCISSOR_TEST);
        glScissor(0, 0, width, height / 2);
        glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glDisable(GL_SCISSOR_TEST);
        BOOL presented = [context presentRenderbuffer:GL_RENDERBUFFER];
        printf("presentRenderbuffer=%d error=%x\n", presented, glGetError());
        PROBE_CHECK(presented);
        inspect_surfaces(1, 0);
        /* the second frame goes to the other buffer and leaves the first one alone */
        glClearColor(0.0f, 1.0f, 0.0f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        presented = [context presentRenderbuffer:GL_RENDERBUFFER];
        printf("second presentRenderbuffer=%d\n", presented);
        PROBE_CHECK(presented);
        inspect_surfaces(1, 1);
    }
    [EAGLContext setCurrentContext:nil];
    [context release];
}
