#include "brighton_egl.h"
#include "../../core/host/brighton_host_threads.h"
#ifdef _WIN32
#include <EGL/eglext.h>
#endif

/* eglTerminate invalidates every context on a display, including other threads */
static brighton_mutex lock = BRIGHTON_MUTEX_INITIALIZER;
static EGLDisplay shared = EGL_NO_DISPLAY;
static unsigned owners;

EGLDisplay brighton_egl_acquire(void) {
    brighton_mutex_lock(&lock);
    if (!owners) {
#if defined(_WIN32) && defined(EGL_ANGLE_platform_angle_vulkan)
        /* ANGLE's D3D11 backend stops at ES 3.0 and WGL lacks EGLImage and
           fence sharing. Both the iOS renderer and the display need Vulkan. */
        const EGLAttrib attributes[] = {EGL_PLATFORM_ANGLE_TYPE_ANGLE, EGL_PLATFORM_ANGLE_TYPE_VULKAN_ANGLE, EGL_NONE};
        shared = eglGetPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE, EGL_DEFAULT_DISPLAY, attributes);
#else
        shared = eglGetDisplay(EGL_DEFAULT_DISPLAY);
#endif
        if (shared != EGL_NO_DISPLAY && !eglInitialize(shared, NULL, NULL)) shared = EGL_NO_DISPLAY;
    }
    EGLDisplay result = shared;
    if (result != EGL_NO_DISPLAY) owners++;
    brighton_mutex_unlock(&lock);
    return result;
}

int brighton_egl_release(EGLDisplay display) {
    int status = 0;
    brighton_mutex_lock(&lock);
    if (!owners || shared != display) status = -7;
    else if (--owners == 0) {
        if (!eglTerminate(shared)) status = -7;
        shared = EGL_NO_DISPLAY;
    }
    brighton_mutex_unlock(&lock);
    return status;
}
