// eagl probe for ios 3.1: creates ES2 and ES1 contexts without a window and renders into textures
#import <Foundation/Foundation.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#include <stdio.h>
#include <string.h>
#include "probe.h"

int probe_failures;

static GLuint compile(GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint status = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &status);
    if (!status) {
        char log[512] = {0};
        glGetShaderInfoLog(shader, sizeof(log), NULL, log);
        printf("shader log: %s\n", log);
    }
    PROBE_CHECK(status);
    return shader;
}

static void es2(void) {
    EAGLContext *context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    printf("es2 context=%p\n", context);
    fflush(stdout);
    if (!context) { probe_failures++; return; }
    PROBE_CHECK([EAGLContext setCurrentContext:context]);
    printf("vendor=%s\nrenderer=%s\nversion=%s\nglsl=%s\nextensions=%s\n", glGetString(GL_VENDOR), glGetString(GL_RENDERER),
        glGetString(GL_VERSION), glGetString(GL_SHADING_LANGUAGE_VERSION), glGetString(GL_EXTENSIONS));
    fflush(stdout);
    GLuint texture, framebuffer;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    printf("framebuffer status=%x\n", glCheckFramebufferStatus(GL_FRAMEBUFFER));
    glViewport(0, 0, 16, 16);
    glClearColor(1.0f, 0.5f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    unsigned char pixel[4] = {0};
    glReadPixels(3, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    printf("clear pixel=%u,%u,%u,%u error=%x\n", pixel[0], pixel[1], pixel[2], pixel[3], glGetError());
    PROBE_CHECK(pixel[0] == 255 && pixel[1] >= 127 && pixel[1] <= 128 && pixel[2] == 0 && pixel[3] == 255);

    /* a shader program with client vertex arrays and a texture sampled by it */
    GLuint program = glCreateProgram();
    glAttachShader(program, compile(GL_VERTEX_SHADER, "attribute vec2 position; attribute vec2 coordinate; varying vec2 uv;\n"
        "void main() { gl_Position = vec4(position, 0.0, 1.0); uv = coordinate; }\n"));
    glAttachShader(program, compile(GL_FRAGMENT_SHADER, "precision mediump float; varying vec2 uv; uniform sampler2D image; uniform vec4 tint;\n"
        "void main() { gl_FragColor = texture2D(image, uv) * tint; }\n"));
    glBindAttribLocation(program, 0, "position");
    glBindAttribLocation(program, 1, "coordinate");
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    PROBE_CHECK(linked);
    glUseProgram(program);
    GLuint source;
    glGenTextures(1, &source);
    glBindTexture(GL_TEXTURE_2D, source);
    const unsigned char texels[16] = {200, 100, 50, 255, 200, 100, 50, 255, 200, 100, 50, 255, 200, 100, 50, 255};
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glUniform1i(glGetUniformLocation(program, "image"), 0);
    glUniform4f(glGetUniformLocation(program, "tint"), 1.0f, 1.0f, 1.0f, 1.0f);
    const GLfloat positions[8] = {-1, -1, 1, -1, -1, 1, 1, 1}, coordinates[8] = {0, 0, 1, 0, 0, 1, 1, 1};
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, positions);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 0, coordinates);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glReadPixels(8, 8, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    printf("draw pixel=%u,%u,%u,%u error=%x\n", pixel[0], pixel[1], pixel[2], pixel[3], glGetError());
    PROBE_CHECK(pixel[0] == 200 && pixel[1] == 100 && pixel[2] == 50 && pixel[3] == 255);
    glUniform4f(glGetUniformLocation(program, "tint"), 0.5f, 1.0f, 0.0f, 1.0f);
    const GLushort indices[4] = {0, 1, 2, 3};
    glDrawElements(GL_TRIANGLE_STRIP, 4, GL_UNSIGNED_SHORT, indices);
    glReadPixels(8, 8, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    printf("indexed pixel=%u,%u,%u,%u error=%x\n", pixel[0], pixel[1], pixel[2], pixel[3], glGetError());
    PROBE_CHECK(pixel[0] >= 99 && pixel[0] <= 101 && pixel[1] == 100 && pixel[2] == 0);
    PROBE_CHECK(glGetError() == GL_NO_ERROR);

    /* a second context in the same sharegroup sees the texture */
    EAGLContext *other = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2 sharegroup:context.sharegroup];
    printf("shared context=%p\n", other);
    PROBE_CHECK(other != nil);
    if (other) {
        [EAGLContext setCurrentContext:other];
        PROBE_CHECK(glIsTexture(source));
        [EAGLContext setCurrentContext:context];
        [other release];
    }
    [EAGLContext setCurrentContext:nil];
    [context release];
}

int main(void) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    printf("start\n");
    fflush(stdout);
    es2();
    probe_es1();
    probe_drawable();
    printf("completed=%d failures=%d\n", probe_failures == 0, probe_failures);
    [pool release];
    return probe_failures != 0;
}
