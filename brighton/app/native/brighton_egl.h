#ifndef BRIGHTON_EGL_H
#define BRIGHTON_EGL_H
#include <EGL/egl.h>
EGLDisplay brighton_egl_acquire(void);
int brighton_egl_release(EGLDisplay display);
#endif
