/* counts the host gl calls the driver makes, for tests/ios_gl_bench.c linked with --wrap on these names: a draw that asks
   the host forty questions costs forty times what a tracked state would. brighton_count_print lists what was called since
   the last print */
#include <GLES3/gl31.h>
#include <stdio.h>

#define LIST(X) \
    X(glGetIntegerv) X(glGetFloatv) X(glGetVertexAttribiv) X(glGetVertexAttribfv) X(glGetVertexAttribPointerv) X(glGetBufferParameteriv) \
    X(glGetTexParameteriv) X(glGetTexParameterfv) X(glGetTexLevelParameteriv) X(glGetProgramiv) X(glGetShaderiv) X(glGetError) \
    X(glGetUniformLocation) X(glGetAttribLocation) X(glGetString) X(glGetStringi) X(glFinish) X(glFlush) X(glBindBuffer) X(glBindTexture) \
    X(glBindVertexArray) X(glUseProgram) X(glActiveTexture) X(glBufferData) X(glBufferSubData) X(glVertexAttribPointer) \
    X(glEnableVertexAttribArray) X(glDisableVertexAttribArray) X(glDrawArrays) X(glDrawElements) X(glUniform1i) X(glUniform4fv) \
    X(glUniformMatrix4fv) X(glIsEnabled) X(glReadPixels) X(glFenceSync) X(glClientWaitSync)

enum {
#define ID(name) ID_##name,
    LIST(ID)
#undef ID
    COUNT
};
static unsigned long counts[COUNT];
static const char *const names[COUNT] = {
#define NAME(name) #name,
    LIST(NAME)
#undef NAME
};

void __real_glGetIntegerv(GLenum, GLint *);
void __wrap_glGetIntegerv(GLenum a, GLint *b) { counts[ID_glGetIntegerv]++; __real_glGetIntegerv(a, b); }
void __real_glGetFloatv(GLenum, GLfloat *);
void __wrap_glGetFloatv(GLenum a, GLfloat *b) { counts[ID_glGetFloatv]++; __real_glGetFloatv(a, b); }
void __real_glGetVertexAttribiv(GLuint, GLenum, GLint *);
void __wrap_glGetVertexAttribiv(GLuint a, GLenum b, GLint *c) { counts[ID_glGetVertexAttribiv]++; __real_glGetVertexAttribiv(a, b, c); }
void __real_glGetVertexAttribfv(GLuint, GLenum, GLfloat *);
void __wrap_glGetVertexAttribfv(GLuint a, GLenum b, GLfloat *c) { counts[ID_glGetVertexAttribfv]++; __real_glGetVertexAttribfv(a, b, c); }
void __real_glGetVertexAttribPointerv(GLuint, GLenum, void **);
void __wrap_glGetVertexAttribPointerv(GLuint a, GLenum b, void **c) { counts[ID_glGetVertexAttribPointerv]++; __real_glGetVertexAttribPointerv(a, b, c); }
void __real_glGetBufferParameteriv(GLenum, GLenum, GLint *);
void __wrap_glGetBufferParameteriv(GLenum a, GLenum b, GLint *c) { counts[ID_glGetBufferParameteriv]++; __real_glGetBufferParameteriv(a, b, c); }
void __real_glGetTexParameteriv(GLenum, GLenum, GLint *);
void __wrap_glGetTexParameteriv(GLenum a, GLenum b, GLint *c) { counts[ID_glGetTexParameteriv]++; __real_glGetTexParameteriv(a, b, c); }
void __real_glGetTexParameterfv(GLenum, GLenum, GLfloat *);
void __wrap_glGetTexParameterfv(GLenum a, GLenum b, GLfloat *c) { counts[ID_glGetTexParameterfv]++; __real_glGetTexParameterfv(a, b, c); }
void __real_glGetTexLevelParameteriv(GLenum, GLint, GLenum, GLint *);
void __wrap_glGetTexLevelParameteriv(GLenum a, GLint b, GLenum c, GLint *d) { counts[ID_glGetTexLevelParameteriv]++; __real_glGetTexLevelParameteriv(a, b, c, d); }
void __real_glGetProgramiv(GLuint, GLenum, GLint *);
void __wrap_glGetProgramiv(GLuint a, GLenum b, GLint *c) { counts[ID_glGetProgramiv]++; __real_glGetProgramiv(a, b, c); }
void __real_glGetShaderiv(GLuint, GLenum, GLint *);
void __wrap_glGetShaderiv(GLuint a, GLenum b, GLint *c) { counts[ID_glGetShaderiv]++; __real_glGetShaderiv(a, b, c); }
GLenum __real_glGetError(void);
GLenum __wrap_glGetError(void) { counts[ID_glGetError]++; return __real_glGetError(); }
GLint __real_glGetUniformLocation(GLuint, const GLchar *);
GLint __wrap_glGetUniformLocation(GLuint a, const GLchar *b) { counts[ID_glGetUniformLocation]++; return __real_glGetUniformLocation(a, b); }
GLint __real_glGetAttribLocation(GLuint, const GLchar *);
GLint __wrap_glGetAttribLocation(GLuint a, const GLchar *b) { counts[ID_glGetAttribLocation]++; return __real_glGetAttribLocation(a, b); }
const GLubyte *__real_glGetString(GLenum);
const GLubyte *__wrap_glGetString(GLenum a) { counts[ID_glGetString]++; return __real_glGetString(a); }
const GLubyte *__real_glGetStringi(GLenum, GLuint);
const GLubyte *__wrap_glGetStringi(GLenum a, GLuint b) { counts[ID_glGetStringi]++; return __real_glGetStringi(a, b); }
void __real_glFinish(void);
void __wrap_glFinish(void) { counts[ID_glFinish]++; __real_glFinish(); }
void __real_glFlush(void);
void __wrap_glFlush(void) { counts[ID_glFlush]++; __real_glFlush(); }
void __real_glBindBuffer(GLenum, GLuint);
void __wrap_glBindBuffer(GLenum a, GLuint b) { counts[ID_glBindBuffer]++; __real_glBindBuffer(a, b); }
void __real_glBindTexture(GLenum, GLuint);
void __wrap_glBindTexture(GLenum a, GLuint b) { counts[ID_glBindTexture]++; __real_glBindTexture(a, b); }
void __real_glBindVertexArray(GLuint);
void __wrap_glBindVertexArray(GLuint a) { counts[ID_glBindVertexArray]++; __real_glBindVertexArray(a); }
void __real_glUseProgram(GLuint);
void __wrap_glUseProgram(GLuint a) { counts[ID_glUseProgram]++; __real_glUseProgram(a); }
void __real_glActiveTexture(GLenum);
void __wrap_glActiveTexture(GLenum a) { counts[ID_glActiveTexture]++; __real_glActiveTexture(a); }
void __real_glBufferData(GLenum, GLsizeiptr, const void *, GLenum);
void __wrap_glBufferData(GLenum a, GLsizeiptr b, const void *c, GLenum d) { counts[ID_glBufferData]++; __real_glBufferData(a, b, c, d); }
void __real_glBufferSubData(GLenum, GLintptr, GLsizeiptr, const void *);
void __wrap_glBufferSubData(GLenum a, GLintptr b, GLsizeiptr c, const void *d) { counts[ID_glBufferSubData]++; __real_glBufferSubData(a, b, c, d); }
void __real_glVertexAttribPointer(GLuint, GLint, GLenum, GLboolean, GLsizei, const void *);
void __wrap_glVertexAttribPointer(GLuint a, GLint b, GLenum c, GLboolean d, GLsizei e, const void *f) { counts[ID_glVertexAttribPointer]++; __real_glVertexAttribPointer(a, b, c, d, e, f); }
void __real_glEnableVertexAttribArray(GLuint);
void __wrap_glEnableVertexAttribArray(GLuint a) { counts[ID_glEnableVertexAttribArray]++; __real_glEnableVertexAttribArray(a); }
void __real_glDisableVertexAttribArray(GLuint);
void __wrap_glDisableVertexAttribArray(GLuint a) { counts[ID_glDisableVertexAttribArray]++; __real_glDisableVertexAttribArray(a); }
void __real_glDrawArrays(GLenum, GLint, GLsizei);
void __wrap_glDrawArrays(GLenum a, GLint b, GLsizei c) { counts[ID_glDrawArrays]++; __real_glDrawArrays(a, b, c); }
void __real_glDrawElements(GLenum, GLsizei, GLenum, const void *);
void __wrap_glDrawElements(GLenum a, GLsizei b, GLenum c, const void *d) { counts[ID_glDrawElements]++; __real_glDrawElements(a, b, c, d); }
void __real_glUniform1i(GLint, GLint);
void __wrap_glUniform1i(GLint a, GLint b) { counts[ID_glUniform1i]++; __real_glUniform1i(a, b); }
void __real_glUniform4fv(GLint, GLsizei, const GLfloat *);
void __wrap_glUniform4fv(GLint a, GLsizei b, const GLfloat *c) { counts[ID_glUniform4fv]++; __real_glUniform4fv(a, b, c); }
void __real_glUniformMatrix4fv(GLint, GLsizei, GLboolean, const GLfloat *);
void __wrap_glUniformMatrix4fv(GLint a, GLsizei b, GLboolean c, const GLfloat *d) { counts[ID_glUniformMatrix4fv]++; __real_glUniformMatrix4fv(a, b, c, d); }
GLboolean __real_glIsEnabled(GLenum);
GLboolean __wrap_glIsEnabled(GLenum a) { counts[ID_glIsEnabled]++; return __real_glIsEnabled(a); }
void __real_glReadPixels(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *);
void __wrap_glReadPixels(GLint a, GLint b, GLsizei c, GLsizei d, GLenum e, GLenum f, void *g) { counts[ID_glReadPixels]++; __real_glReadPixels(a, b, c, d, e, f, g); }
GLsync __real_glFenceSync(GLenum, GLbitfield);
GLsync __wrap_glFenceSync(GLenum a, GLbitfield b) { counts[ID_glFenceSync]++; return __real_glFenceSync(a, b); }
GLenum __real_glClientWaitSync(GLsync, GLbitfield, GLuint64);
GLenum __wrap_glClientWaitSync(GLsync a, GLbitfield b, GLuint64 c) { counts[ID_glClientWaitSync]++; return __real_glClientWaitSync(a, b, c); }

/* the host calls since the last print, per iteration of a bench row */
void brighton_count_print(unsigned iterations) {
    static unsigned long printed[COUNT];
    int any = 0;
    for (int index = 0; index < COUNT; index++) {
        unsigned long delta = counts[index] - printed[index];
        printed[index] = counts[index];
        if (!delta) continue;
        printf("%s%s %.1f", any ? ", " : "    host calls per iteration: ", names[index], (double)delta / iterations);
        any = 1;
    }
    if (any) putchar('\n');
}

void brighton_count_reset(void) {
    static unsigned long printed[COUNT];
    (void)printed;
}
