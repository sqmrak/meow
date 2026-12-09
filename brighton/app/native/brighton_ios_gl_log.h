#ifndef BRIGHTON_IOS_GL_LOG_H
#define BRIGHTON_IOS_GL_LOG_H

#include <stdio.h>

/* stderr of an android app is discarded, logcat is the only place a host gpu driver failure can be read */
#ifdef __ANDROID__
#include <android/log.h>
#define BRIGHTON_GL_LOG(...) ((void)__android_log_print(ANDROID_LOG_ERROR, "Brighton", __VA_ARGS__))
#else
#define BRIGHTON_GL_LOG(...) ((void)(fprintf(stderr, __VA_ARGS__), fputc('\n', stderr)))
#endif

#endif
