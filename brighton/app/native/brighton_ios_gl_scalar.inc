/* measured 10b500 slots, scalar GLES 2 calls use soft-float argument words */
case 342: /* glActiveTexture */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glActiveTexture((GLenum)words[0]);
    return 0;
case 598: /* glAttachShader */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glAttachShader((GLuint)words[0], (GLuint)words[1]);
    return 0;
case 642: /* glBindBuffer */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    if (words[0] != GL_ARRAY_BUFFER && words[0] != GL_ELEMENT_ARRAY_BUFFER) return BRIGHTON_GL_UNSUPPORTED;
    glBindBuffer((GLenum)words[0], (GLuint)words[1]);
    return 0;
case 672: /* glBindFramebuffer */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    if (words[0] != GL_FRAMEBUFFER && words[0] != GL_READ_FRAMEBUFFER && words[0] != GL_DRAW_FRAMEBUFFER) return BRIGHTON_GL_UNSUPPORTED;
    glBindFramebuffer((GLenum)words[0], words[1] ? words[1] : default_framebuffer);
    return 0;
case 666: /* glBindRenderbuffer */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    if (words[0] != GL_RENDERBUFFER) return BRIGHTON_GL_UNSUPPORTED;
    glBindRenderbuffer((GLenum)words[0], (GLuint)words[1]);
    return 0;
case 5: /* glBindTexture */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glBindTexture((GLenum)words[0], (GLuint)words[1]);
    return 0;
case 337: /* glBlendColor */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glBlendColor(word_float(words[0]), word_float(words[1]), word_float(words[2]), word_float(words[3]));
    return 0;
case 338: /* glBlendEquation */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glBlendEquation((GLenum)words[0]);
    return 0;
case 458: /* glBlendEquationSeparate */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glBlendEquationSeparate((GLenum)words[0], (GLenum)words[1]);
    return 0;
case 7: /* glBlendFunc */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glBlendFunc((GLenum)words[0], (GLenum)words[1]);
    return 0;
case 336: /* glBlendFuncSeparate */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glBlendFuncSeparate((GLenum)words[0], (GLenum)words[1], (GLenum)words[2], (GLenum)words[3]);
    return 0;
case 675: /* glCheckFramebufferStatus */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glCheckFramebufferStatus((GLenum)words[0]);
    return 0;
case 10: /* glClear */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glClear((GLbitfield)words[0]);
    return 0;
case 12: /* glClearColor */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glClearColor(word_float(words[0]), word_float(words[1]), word_float(words[2]), word_float(words[3]));
    return 0;
case 842: /* glClearDepthf */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glClearDepthf(word_float(words[0]));
    return 0;
case 15: /* glClearStencil */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glClearStencil((GLint)words[0]);
    return 0;
case 49: /* glColorMask */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glColorMask((GLboolean)words[0], (GLboolean)words[1], (GLboolean)words[2], (GLboolean)words[3]);
    return 0;
case 596: /* glCompileShader */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glCompileShader((GLuint)words[0]);
    return 0;
case 54: /* glCopyTexImage2D */
    if (count != 8) return BRIGHTON_GL_ARGUMENT;
    glCopyTexImage2D((GLenum)words[0], (GLint)words[1], (GLenum)words[2], (GLint)words[3], (GLint)words[4], (GLsizei)words[5], (GLsizei)words[6], (GLint)words[7]);
    return 0;
case 56: /* glCopyTexSubImage2D */
    if (count != 8) return BRIGHTON_GL_ARGUMENT;
    glCopyTexSubImage2D((GLenum)words[0], (GLint)words[1], (GLint)words[2], (GLint)words[3], (GLint)words[4], (GLint)words[5], (GLsizei)words[6], (GLsizei)words[7]);
    return 0;
case 597: /* glCreateProgram */
    if (count != 0) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glCreateProgram();
    return 0;
case 594: /* glCreateShader */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glCreateShader((GLenum)words[0]);
    return 0;
case 57: /* glCullFace */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glCullFace((GLenum)words[0]);
    return 0;
case 591: /* glDeleteProgram */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    if (glIsShader(words[0])) glDeleteShader(words[0]); else glDeleteProgram(words[0]);
    return 0;
case 60: /* glDepthFunc */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glDepthFunc((GLenum)words[0]);
    return 0;
case 61: /* glDepthMask */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glDepthMask((GLboolean)words[0]);
    return 0;
case 847: /* glDepthRangef */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glDepthRangef(word_float(words[0]), word_float(words[1]));
    return 0;
case 593: /* glDetachShader */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glDetachShader((GLuint)words[0], (GLuint)words[1]);
    return 0;
case 63: /* glDisable */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glDisable((GLenum)words[0]);
    return 0;
case 513: /* glDisableVertexAttribArray */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glDisableVertexAttribArray((GLuint)words[0]);
    return 0;
case 65: /* glDrawArrays */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glDrawArrays((GLenum)words[0], (GLint)words[1], (GLsizei)words[2]);
    return 0;
case 72: /* glEnable */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glEnable((GLenum)words[0]);
    return 0;
case 512: /* glEnableVertexAttribArray */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glEnableVertexAttribArray((GLuint)words[0]);
    return 0;
case 89: /* glFinish */
    if (count != 0) return BRIGHTON_GL_ARGUMENT;
    return defer_finish(context);
case 470: /* glFinishObjectAPPLE */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    if (words[0] == 0x8A0B) return BRIGHTON_GL_UNSUPPORTED;
    if (words[0] != 0x1702 || (words[1] && !glIsTexture(words[1]))) {
        queue_error(context, GL_INVALID_OPERATION);
        return 0;
    }
    /* finishing all work also completes the named texture's pending use */
    return defer_finish(context);
case 90: /* glFlush */
    if (count != 0) return BRIGHTON_GL_ARGUMENT;
    glFlush();
    return 0;
case 679: /* glFramebufferRenderbuffer */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glFramebufferRenderbuffer((GLenum)words[0], (GLenum)words[1], (GLenum)words[2], (GLuint)words[3]);
    return 0;
case 677: /* glFramebufferTexture2D */
    if (count != 5) return BRIGHTON_GL_ARGUMENT;
    glFramebufferTexture2D((GLenum)words[0], (GLenum)words[1], (GLenum)words[2], (GLuint)words[3], (GLint)words[4]);
    return 0;
case 95: /* glFrontFace */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glFrontFace((GLenum)words[0]);
    return 0;
case 681: /* glGenerateMipmap */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glGenerateMipmap((GLenum)words[0]);
    return 0;
case 102: /* glGetError */
    if (count != 0) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glGetError();
    return 0;
case 128: /* glHint */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glHint((GLenum)words[0], (GLenum)words[1]);
    return 0;
case 645: /* glIsBuffer */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsBuffer((GLuint)words[0]);
    return 0;
case 143: /* glIsEnabled */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsEnabled((GLenum)words[0]);
    return 0;
case 671: /* glIsFramebuffer */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsFramebuffer((GLuint)words[0]);
    return 0;
case 656: /* glIsProgram */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsProgram((GLuint)words[0]);
    return 0;
case 665: /* glIsRenderbuffer */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsRenderbuffer((GLuint)words[0]);
    return 0;
case 655: /* glIsShader */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsShader((GLuint)words[0]);
    return 0;
case 145: /* glIsTexture */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = (uint32_t)glIsTexture((GLuint)words[0]);
    return 0;
case 155: /* glLineWidth */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glLineWidth(word_float(words[0]));
    return 0;
case 599: /* glLinkProgram */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glLinkProgram((GLuint)words[0]);
    return 0;
case 195: /* glPixelStorei */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    /* an ES3 host row length would overrun an ES2 transfer buffer */
    if (words[0] != GL_PACK_ALIGNMENT && words[0] != GL_UNPACK_ALIGNMENT) return BRIGHTON_GL_UNSUPPORTED;
    glPixelStorei((GLenum)words[0], (GLint)words[1]);
    return 0;
case 201: /* glPolygonOffset */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glPolygonOffset(word_float(words[0]), word_float(words[1]));
    return 0;
case 900: /* glReleaseShaderCompiler */
    if (count != 0) return BRIGHTON_GL_ARGUMENT;
    glReleaseShaderCompiler();
    return 0;
case 669: /* glRenderbufferStorage */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glRenderbufferStorage((GLenum)words[0], (GLenum)words[1], (GLsizei)words[2], (GLsizei)words[3]);
    return 0;
case 459: /* glSampleCoverage */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glSampleCoverage(word_float(words[0]), (GLboolean)words[1]);
    return 0;
case 251: /* glScissor */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glScissor((GLint)words[0], (GLint)words[1], (GLsizei)words[2], (GLsizei)words[3]);
    return 0;
case 254: /* glStencilFunc */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glStencilFunc((GLenum)words[0], (GLint)words[1], (GLuint)words[2]);
    return 0;
case 661: /* glStencilFuncSeparate */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glStencilFuncSeparate((GLenum)words[0], (GLenum)words[1], (GLint)words[2], (GLuint)words[3]);
    return 0;
case 255: /* glStencilMask */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glStencilMask((GLuint)words[0]);
    return 0;
case 662: /* glStencilMaskSeparate */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glStencilMaskSeparate((GLenum)words[0], (GLuint)words[1]);
    return 0;
case 256: /* glStencilOp */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glStencilOp((GLenum)words[0], (GLenum)words[1], (GLenum)words[2]);
    return 0;
case 586: /* glStencilOpSeparate */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glStencilOpSeparate((GLenum)words[0], (GLenum)words[1], (GLenum)words[2], (GLenum)words[3]);
    return 0;
case 302: /* glTexParameterf */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glTexParameterf((GLenum)words[0], (GLenum)words[1], word_float(words[2]));
    return 0;
case 304: /* glTexParameteri */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glTexParameteri((GLenum)words[0], (GLenum)words[1], (GLint)words[2]);
    return 0;
case 602: /* glUniform1f */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glUniform1f((GLint)words[0], word_float(words[1]));
    return 0;
case 606: /* glUniform1i */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glUniform1i((GLint)words[0], (GLint)words[1]);
    return 0;
case 603: /* glUniform2f */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glUniform2f((GLint)words[0], word_float(words[1]), word_float(words[2]));
    return 0;
case 607: /* glUniform2i */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glUniform2i((GLint)words[0], (GLint)words[1], (GLint)words[2]);
    return 0;
case 604: /* glUniform3f */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glUniform3f((GLint)words[0], word_float(words[1]), word_float(words[2]), word_float(words[3]));
    return 0;
case 608: /* glUniform3i */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glUniform3i((GLint)words[0], (GLint)words[1], (GLint)words[2], (GLint)words[3]);
    return 0;
case 605: /* glUniform4f */
    if (count != 5) return BRIGHTON_GL_ARGUMENT;
    glUniform4f((GLint)words[0], word_float(words[1]), word_float(words[2]), word_float(words[3]), word_float(words[4]));
    return 0;
case 609: /* glUniform4i */
    if (count != 5) return BRIGHTON_GL_ARGUMENT;
    glUniform4i((GLint)words[0], (GLint)words[1], (GLint)words[2], (GLint)words[3], (GLint)words[4]);
    return 0;
case 821: case 822: case 823: case 824: case 825: case 826: case 827: case 828: {
    unsigned width = (slot - 821) % 4 + 1;
    if (count != width + 2) return BRIGHTON_GL_ARGUMENT;
    GLuint program = words[0];
    GLint location = (GLint)words[1];
    switch (slot) {
    case 821: glProgramUniform1i(program, location, (GLint)words[2]); break;
    case 822: glProgramUniform2i(program, location, (GLint)words[2], (GLint)words[3]); break;
    case 823: glProgramUniform3i(program, location, (GLint)words[2], (GLint)words[3], (GLint)words[4]); break;
    case 824: glProgramUniform4i(program, location, (GLint)words[2], (GLint)words[3], (GLint)words[4], (GLint)words[5]); break;
    case 825: glProgramUniform1f(program, location, word_float(words[2])); break;
    case 826: glProgramUniform2f(program, location, word_float(words[2]), word_float(words[3])); break;
    case 827: glProgramUniform3f(program, location, word_float(words[2]), word_float(words[3]), word_float(words[4])); break;
    case 828: glProgramUniform4f(program, location, word_float(words[2]), word_float(words[3]), word_float(words[4]), word_float(words[5])); break;
    }
    return 0;
}
case 811:
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    if (words[1] != GL_ALL_SHADER_BITS && (words[1] & ~(GL_VERTEX_SHADER_BIT | GL_FRAGMENT_SHADER_BIT))) {
        queue_error(context, GL_INVALID_VALUE);
        return 0;
    }
    glUseProgramStages(words[0], words[1] == GL_ALL_SHADER_BITS ? GL_VERTEX_SHADER_BIT | GL_FRAGMENT_SHADER_BIT : words[1], words[2]);
    return 0;
case 812:
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glActiveShaderProgram(words[0], words[1]);
    return 0;
case 814: {
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glBindProgramPipeline(words[0]);
    GLint bound = 0;
    glGetIntegerv(GL_PROGRAM_PIPELINE_BINDING, &bound);
    context->arrays.ios_pipeline = (GLuint)bound;
    return 0;
}
case 817:
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    *output = glIsProgramPipeline(words[0]);
    return 0;
case 819:
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glValidateProgramPipeline(words[0]);
    return 0;
case 768: { /* glBindVertexArrayOES */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    if (!bind_vertex_array) return BRIGHTON_GL_UNSUPPORTED;
    bind_vertex_array((GLuint)words[0]);
    /* the host refuses a name it never made and keeps its binding, the attribute records follow what it has */
    GLint bound = 0;
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &bound);
    int result = brighton_gl_vao_bound(&context->arrays, (GLuint)bound);
    if (result) bind_vertex_array(context->arrays.vao);
    return result;
}
case 771: { /* glIsVertexArrayOES */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    if (!is_vertex_array) return BRIGHTON_GL_UNSUPPORTED;
    *output = is_vertex_array((GLuint)words[0]);
    return 0;
}
case 600: /* glUseProgram */ {
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glUseProgram((GLuint)words[0]);
    GLint bound = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &bound);
    context->arrays.ios_program = (GLuint)bound;
    return 0;
}
case 601: /* glValidateProgram */
    if (count != 1) return BRIGHTON_GL_ARGUMENT;
    glValidateProgram((GLuint)words[0]);
    return 0;
case 476: /* glVertexAttrib1f */
    if (count != 2) return BRIGHTON_GL_ARGUMENT;
    glVertexAttrib1f((GLuint)words[0], word_float(words[1]));
    return 0;
case 479: /* glVertexAttrib2f */
    if (count != 3) return BRIGHTON_GL_ARGUMENT;
    glVertexAttrib2f((GLuint)words[0], word_float(words[1]), word_float(words[2]));
    return 0;
case 482: /* glVertexAttrib3f */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glVertexAttrib3f((GLuint)words[0], word_float(words[1]), word_float(words[2]), word_float(words[3]));
    return 0;
case 485: /* glVertexAttrib4f */
    if (count != 5) return BRIGHTON_GL_ARGUMENT;
    glVertexAttrib4f((GLuint)words[0], word_float(words[1]), word_float(words[2]), word_float(words[3]), word_float(words[4]));
    return 0;
case 335: /* glViewport */
    if (count != 4) return BRIGHTON_GL_ARGUMENT;
    glViewport((GLint)words[0], (GLint)words[1], (GLsizei)words[2], (GLsizei)words[3]);
    return 0;
