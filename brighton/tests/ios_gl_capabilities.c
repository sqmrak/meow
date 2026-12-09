#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const GLubyte *__real_glGetString(GLenum name);

/* hide optional capabilities from the driver without changing Mesa's required EGL image and sync extensions */
const GLubyte *__wrap_glGetString(GLenum name) {
    const GLubyte *original = __real_glGetString(name);
    const char *hidden = getenv("BRIGHTON_TEST_GL_HIDE");
    if (name != GL_EXTENSIONS || !original || !hidden) return original;
    static const char *const optional[] = {"GL_EXT_copy_image", "GL_KHR_debug", "GL_EXT_separate_shader_objects", "GL_EXT_geometry_shader"};
    unsigned i = 0;
    while (i < sizeof(optional) / sizeof(optional[0]) && strcmp(hidden, optional[i])) i++;
    if (i == sizeof(optional) / sizeof(optional[0])) {
        fputs("unknown test capability\n", stderr);
        return NULL;
    }
    /* each capability case runs on one thread, separate from the concurrent GPU lease tests */
    static char filtered[32768];
    size_t used = 0;
    for (const char *at = (const char *)original; *at;) {
        while (*at == ' ') at++;
        const char *end = strchr(at, ' ');
        size_t length = end ? (size_t)(end - at) : strlen(at);
        if (length && (length != strlen(hidden) || memcmp(at, hidden, length))) {
            if (length + (used != 0) >= sizeof(filtered) - used) {
                fputs("host extension list exceeds test capacity\n", stderr);
                return NULL;
            }
            if (used) filtered[used++] = ' ';
            memcpy(filtered + used, at, length);
            used += length;
        }
        at += length;
    }
    filtered[used] = 0;
    return (const GLubyte *)filtered;
}
