#ifndef BRIGHTON_GL_BRIDGE_H
#define BRIGHTON_GL_BRIDGE_H
#include <stddef.h>
#include <stdint.h>

enum brighton_gl_memory_access {
    BRIGHTON_GL_READ = 0,
    BRIGHTON_GL_WRITE = 1,
    BRIGHTON_GL_CHECK_WRITE = 2,
    BRIGHTON_GL_CHECK_READ = 3,
    /* optional: bytes points to a const void* receiving a contiguous read-only RAM span
       valid until the native call returns; unsupported spans use ordinary READ */
    BRIGHTON_GL_READ_SPAN = 4
};

/* driver commands are outside every firmware dispatch table, plane ids never alias a whole IOSurface */
enum brighton_gl_command {
    BRIGHTON_GL_PLANE_BIND = 0x10000,
    BRIGHTON_GL_PLANE_UPLOAD = 0x10001,
    BRIGHTON_GL_PLANE_READ = 0x10002,
    BRIGHTON_GL_COPY_ATTRIBUTES = 0x10003
};

/* zero succeeds; writes validate every page before changing any byte
   callbacks run only inside one native call and must not execute ios code */
typedef int32_t (*brighton_gl_memory)(void *owner, uint32_t access, uint32_t address, void *bytes, uint32_t count);
typedef int32_t (*brighton_gl_execute)(uint32_t context, uint32_t slot, const uint32_t *words,
    size_t count, brighton_gl_memory memory, void *owner, uint32_t *result);

#endif
