#include "brighton_egl.h"
#include "../../core/host/brighton_host_threads.h"

/* eglTerminate invalidates every context on a display, including other threads */
static brighton_mutex lock = BRIGHTON_MUTEX_INITIALIZER;
static EGLDisplay shared = EGL_NO_DISPLAY;
static unsigned owners;

EGLDisplay brighton_egl_acquire(void) {
    brighton_mutex_lock(&lock);
    if (!owners) {
        shared = eglGetDisplay(EGL_DEFAULT_DISPLAY);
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
