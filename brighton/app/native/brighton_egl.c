#include "brighton_egl.h"
#include "../../core/host/brighton_host_threads.h"

/* eglTerminate invalidates every context on a display, including other threads */
static brighton_mutex lock = BRIGHTON_MUTEX_INITIALIZER;
static EGLDisplay shared = EGL_NO_DISPLAY;
static unsigned owners;

#ifdef _WIN32
#include <EGL/eglext.h>
#include <stdlib.h>
#include <string.h>

/* ANGLE's Direct3D 11 renderer stops at OpenGL ES 3.0 and the guest's GL needs 3.1, so Windows
   asks for ANGLE's Vulkan renderer first and keeps the default display as the fallback.
   ANGLE_DEFAULT_PLATFORM, when set, still picks the renderer */
static EGLDisplay open_display(void) {
    char *chosen = NULL;
    size_t length = 0;
    int forced = !_dupenv_s(&chosen, &length, "ANGLE_DEFAULT_PLATFORM") && chosen && *chosen;
    free(chosen);
    PFNEGLGETPLATFORMDISPLAYEXTPROC platform_display =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
    if (!forced && platform_display) {
        const EGLint attributes[] = {0x3203 /* EGL_PLATFORM_ANGLE_TYPE_ANGLE */,
            0x3450 /* EGL_PLATFORM_ANGLE_TYPE_VULKAN_ANGLE */, EGL_NONE};
        EGLDisplay display = platform_display(0x3202 /* EGL_PLATFORM_ANGLE_ANGLE */, EGL_DEFAULT_DISPLAY, attributes);
        if (display != EGL_NO_DISPLAY && eglInitialize(display, NULL, NULL)) return display;
    }
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display != EGL_NO_DISPLAY && !eglInitialize(display, NULL, NULL)) display = EGL_NO_DISPLAY;
    return display;
}
#else
static EGLDisplay open_display(void) {
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display != EGL_NO_DISPLAY && !eglInitialize(display, NULL, NULL)) display = EGL_NO_DISPLAY;
    return display;
}
#endif

EGLDisplay brighton_egl_acquire(void) {
    brighton_mutex_lock(&lock);
    if (!owners) shared = open_display();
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
