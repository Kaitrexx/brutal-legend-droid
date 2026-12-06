#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.gllibs-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/gllibs"

rm -rf "$OUT_DIR" "$WORK_DIR/native-gl"
mkdir -p "$WORK_DIR/native-gl" "$OUT_DIR"

# 1) Native Mesa Desktop OpenGL libGL.so.1 bridge (ARM64 glibc, EGL_OPENGL_API -> Mesa 24.2.8)
#    Bypasses GL4ES completely: native Desktop OpenGL 3.3 Compatibility Profile, native FBO/BlitFBO,
#    native YUV/LUMINANCE/R8 textures, native desktop GLSL, plus BLD EGL Pbuffer + IPC + Box32 32-bit string pool.
python3 - "$WORK_DIR/native-gl" << 'PYEOF'
import os, sys

out_dir = sys.argv[1]

# Symbols implemented directly in mesa_gl_bridge.c (excluded from ASM trampolines)
CUSTOM_SYMS = {
    "glHint", "glGetString", "glGetStringi",
    "glClear", "glDrawArrays", "glDrawElements", "glDrawRangeElements",
    "glCompileShader", "glLinkProgram", "glTexImage2D",
    "glTexParameteri", "glTexParameterf",
    "glBindFramebuffer", "glBindFramebufferEXT", "glFinish", "glEnable", "glGetError", "glMapBuffer", "glMapBufferARB", "glGetQueryObjectuiv", "glGetQueryObjectiv",
}

# Comprehensive OpenGL 1.1 - 3.3 + ARB/EXT symbol list for direct dlsym() / Box32 wrappedlibgl
GL_SYMS = sorted(set([
    # GL 1.0 / 1.1 core
    "glAccum", "glAlphaFunc", "glAreTexturesResident", "glArrayElement", "glBegin",
    "glBindTexture", "glBitmap", "glBlendFunc", "glCallList", "glCallLists",
    "glClearAccum", "glClearColor", "glClearDepth", "glClearIndex", "glClearStencil",
    "glClipPlane", "glColor3b", "glColor3bv", "glColor3d", "glColor3dv", "glColor3f",
    "glColor3fv", "glColor3i", "glColor3iv", "glColor3s", "glColor3sv", "glColor3ub",
    "glColor3ubv", "glColor3ui", "glColor3uiv", "glColor3us", "glColor3usv",
    "glColor4b", "glColor4bv", "glColor4d", "glColor4dv", "glColor4f", "glColor4fv",
    "glColor4i", "glColor4iv", "glColor4s", "glColor4sv", "glColor4ub", "glColor4ubv",
    "glColor4ui", "glColor4uiv", "glColor4us", "glColor4usv", "glColorMask",
    "glColorMaterial", "glColorPointer", "glCopyPixels", "glCopyTexImage1D",
    "glCopyTexImage2D", "glCopyTexSubImage1D", "glCopyTexSubImage2D", "glCullFace",
    "glDeleteLists", "glDeleteTextures", "glDepthFunc", "glDepthMask", "glDepthRange",
    "glDisable", "glDisableClientState", "glDrawBuffer", "glDrawPixels", "glEdgeFlag",
    "glEdgeFlagPointer", "glEdgeFlagv", "glEnable", "glEnableClientState", "glEnd",
    "glEndList", "glEvalCoord1d", "glEvalCoord1dv", "glEvalCoord1f", "glEvalCoord1fv",
    "glEvalCoord2d", "glEvalCoord2dv", "glEvalCoord2f", "glEvalCoord2fv",
    "glEvalMesh1", "glEvalMesh2", "glEvalPoint1", "glEvalPoint2", "glFeedbackBuffer",
    "glFinish", "glFlush", "glFogf", "glFogfv", "glFogi", "glFogiv", "glFrontFace",
    "glFrustum", "glGenLists", "glGenTextures", "glGetBooleanv", "glGetClipPlane",
    "glGetDoublev", "glGetError", "glGetFloatv", "glGetIntegerv", "glGetLightfv",
    "glGetLightiv", "glGetMapdv", "glGetMapfv", "glGetMapiv", "glGetMaterialfv",
    "glGetMaterialiv", "glGetPixelMapfv", "glGetPixelMapuiv", "glGetPixelMapusv",
    "glGetPointerv", "glGetPolygonStipple", "glGetTexEnvfv", "glGetTexEnviv",
    "glGetTexGendv", "glGetTexGenfv", "glGetTexGeniv", "glGetTexImage",
    "glGetTexLevelParameterfv", "glGetTexLevelParameteriv", "glGetTexParameterfv",
    "glGetTexParameteriv", "glIndexMask", "glIndexPointer", "glIndexd", "glIndexdv",
    "glIndexf", "glIndexfv", "glIndexi", "glIndexiv", "glIndexs", "glIndexsv",
    "glIndexub", "glIndexubv", "glInitNames", "glInterleavedArrays", "glIsEnabled",
    "glIsList", "glIsTexture", "glLightModelf", "glLightModelfv", "glLightModeli",
    "glLightModeliv", "glLightf", "glLightfv", "glLighti", "glLightiv", "glLineStipple",
    "glLineWidth", "glListBase", "glLoadIdentity", "glLoadMatrixd", "glLoadMatrixf",
    "glLoadName", "glLogicOp", "glMap1d", "glMap1f", "glMap2d", "glMap2f",
    "glMapGrid1d", "glMapGrid1f", "glMapGrid2d", "glMapGrid2f", "glMaterialf",
    "glMaterialfv", "glMateriali", "glMaterialiv", "glMatrixMode", "glMultMatrixd",
    "glMultMatrixf", "glNewList", "glNormal3b", "glNormal3bv", "glNormal3d",
    "glNormal3dv", "glNormal3f", "glNormal3fv", "glNormal3i", "glNormal3iv",
    "glNormal3s", "glNormal3sv", "glNormalPointer", "glOrtho", "glPassThrough",
    "glPixelMapfv", "glPixelMapuiv", "glPixelMapusv", "glPixelStoref", "glPixelStorei",
    "glPixelTransferf", "glPixelTransferi", "glPixelZoom", "glPointSize", "glPolygonMode",
    "glPolygonOffset", "glPolygonStipple", "glPopAttrib", "glPopClientAttrib",
    "glPopMatrix", "glPopName", "glPrioritizeTextures", "glPushAttrib",
    "glPushClientAttrib", "glPushMatrix", "glPushName", "glRasterPos2d", "glRasterPos2dv",
    "glRasterPos2f", "glRasterPos2fv", "glRasterPos2i", "glRasterPos2iv", "glRasterPos2s",
    "glRasterPos2sv", "glRasterPos3d", "glRasterPos3dv", "glRasterPos3f", "glRasterPos3fv",
    "glRasterPos3i", "glRasterPos3iv", "glRasterPos3s", "glRasterPos3sv", "glRasterPos4d",
    "glRasterPos4dv", "glRasterPos4f", "glRasterPos4fv", "glRasterPos4i", "glRasterPos4iv",
    "glRasterPos4s", "glRasterPos4sv", "glReadBuffer", "glReadPixels", "glRectd",
    "glRectdv", "glRectf", "glRectfv", "glRecti", "glRectiv", "glRects", "glRectsv",
    "glRenderMode", "glRotated", "glRotatef", "glScaled", "glScalef", "glScissor",
    "glSelectBuffer", "glShadeModel", "glStencilFunc", "glStencilMask", "glStencilOp",
    "glTexCoord1d", "glTexCoord1dv", "glTexCoord1f", "glTexCoord1fv", "glTexCoord1i",
    "glTexCoord1iv", "glTexCoord1s", "glTexCoord1sv", "glTexCoord2d", "glTexCoord2dv",
    "glTexCoord2f", "glTexCoord2fv", "glTexCoord2i", "glTexCoord2iv", "glTexCoord2s",
    "glTexCoord2sv", "glTexCoord3d", "glTexCoord3dv", "glTexCoord3f", "glTexCoord3fv",
    "glTexCoord3i", "glTexCoord3iv", "glTexCoord3s", "glTexCoord3sv", "glTexCoord4d",
    "glTexCoord4dv", "glTexCoord4f", "glTexCoord4fv", "glTexCoord4i", "glTexCoord4iv",
    "glTexCoord4s", "glTexCoord4sv", "glTexCoordPointer", "glTexEnvf", "glTexEnvfv",
    "glTexEnvi", "glTexEnviv", "glTexGend", "glTexGendv", "glTexGenf", "glTexGenfv",
    "glTexGeni", "glTexGeniv", "glTexImage1D",  "glTexParameterfv",
     "glTexParameteriv", "glTexSubImage1D", "glTexSubImage2D",
    "glTranslated", "glTranslatef", "glVertex2d", "glVertex2dv", "glVertex2f",
    "glVertex2fv", "glVertex2i", "glVertex2iv", "glVertex2s", "glVertex2sv",
    "glVertex3d", "glVertex3dv", "glVertex3f", "glVertex3fv", "glVertex3i",
    "glVertex3iv", "glVertex3s", "glVertex3sv", "glVertex4d", "glVertex4dv",
    "glVertex4f", "glVertex4fv", "glVertex4i", "glVertex4iv", "glVertex4s",
    "glVertex4sv", "glVertexPointer", "glViewport",
    # GL 1.2 - 1.5
    "glBlendColor", "glBlendEquation", "glTexImage3D", "glTexSubImage3D",
    "glCopyTexSubImage3D", "glActiveTexture", "glActiveTextureARB", "glClientActiveTexture",
    "glClientActiveTextureARB", "glSampleCoverage", "glCompressedTexImage3D",
    "glCompressedTexImage2D", "glCompressedTexImage1D", "glCompressedTexSubImage3D",
    "glCompressedTexSubImage2D", "glCompressedTexSubImage1D", "glGetCompressedTexImage",
    "glMultiTexCoord1f", "glMultiTexCoord2f", "glMultiTexCoord2fv", "glMultiTexCoord3f",
    "glMultiTexCoord4f", "glMultiTexCoord4fv", "glMultiTexCoord2fARB", "glMultiTexCoord4fARB",
    "glBlendFuncSeparate", "glMultiDrawArrays", "glMultiDrawElements", "glPointParameterf",
    "glPointParameterfv", "glPointParameteri", "glPointParameteriv", "glFogCoordf",
    "glFogCoordfv", "glFogCoordPointer", "glSecondaryColor3f", "glSecondaryColor3ub",
    "glSecondaryColorPointer", "glWindowPos2i", "glWindowPos2f", "glGenQueries",
    "glDeleteQueries", "glIsQuery", "glBeginQuery", "glEndQuery", "glGetQueryiv",
    "glGetQueryObjectiv", "glGetQueryObjectuiv", "glBindBuffer", "glDeleteBuffers",
    "glGenBuffers", "glIsBuffer", "glBufferData", "glBufferSubData", "glGetBufferSubData",
    "glMapBuffer", "glUnmapBuffer", "glGetBufferParameteriv", "glGetBufferPointerv",
    "glBindBufferARB", "glDeleteBuffersARB", "glGenBuffersARB", "glIsBufferARB",
    "glBufferDataARB", "glBufferSubDataARB", "glGetBufferSubDataARB", "glMapBufferARB",
    "glUnmapBufferARB", "glGetBufferParameterivARB", "glGetBufferPointervARB",
    # GL 2.0 - 2.1
    "glBlendEquationSeparate", "glDrawBuffers", "glDrawBuffersARB", "glStencilOpSeparate",
    "glStencilFuncSeparate", "glStencilMaskSeparate", "glAttachShader", "glBindAttribLocation",
    "glCreateProgram", "glCreateShader", "glDeleteProgram", "glDeleteShader",
    "glDetachShader", "glDisableVertexAttribArray", "glEnableVertexAttribArray",
    "glGetActiveAttrib", "glGetActiveUniform", "glGetAttachedShaders", "glGetAttribLocation",
    "glGetProgramiv", "glGetProgramInfoLog", "glGetShaderiv", "glGetShaderInfoLog",
    "glGetShaderSource", "glGetUniformLocation", "glGetUniformfv", "glGetUniformiv",
    "glGetVertexAttribdv", "glGetVertexAttribfv", "glGetVertexAttribiv",
    "glGetVertexAttribPointerv", "glIsProgram", "glIsShader", "glShaderSource",
    "glUseProgram", "glUniform1f", "glUniform2f", "glUniform3f", "glUniform4f",
    "glUniform1i", "glUniform2i", "glUniform3i", "glUniform4i", "glUniform1fv",
    "glUniform2fv", "glUniform3fv", "glUniform4fv", "glUniform1iv", "glUniform2iv",
    "glUniform3iv", "glUniform4iv", "glUniformMatrix2fv", "glUniformMatrix3fv",
    "glUniformMatrix4fv", "glUniformMatrix2x3fv", "glUniformMatrix3x2fv",
    "glUniformMatrix2x4fv", "glUniformMatrix4x2fv", "glUniformMatrix3x4fv",
    "glUniformMatrix4x3fv", "glValidateProgram", "glVertexAttrib1f", "glVertexAttrib2f",
    "glVertexAttrib3f", "glVertexAttrib4f", "glVertexAttrib4fv", "glVertexAttrib4ubv",
    "glVertexAttribPointer",
    # GL 3.0 - 3.3 + FBO / VAO / Sync / Instancing
    "glIsRenderbuffer", "glBindRenderbuffer", "glDeleteRenderbuffers", "glGenRenderbuffers",
    "glRenderbufferStorage", "glGetRenderbufferParameteriv", "glIsFramebuffer",
    "glBindFramebuffer", "glDeleteFramebuffers", "glGenFramebuffers",
    "glCheckFramebufferStatus", "glFramebufferTexture1D", "glFramebufferTexture2D",
    "glFramebufferTexture3D", "glFramebufferRenderbuffer",
    "glGetFramebufferAttachmentParameteriv", "glGenerateMipmap", "glBlitFramebuffer",
    "glRenderbufferStorageMultisample", "glFramebufferTextureLayer",
    "glIsRenderbufferEXT", "glBindRenderbufferEXT", "glDeleteRenderbuffersEXT",
    "glGenRenderbuffersEXT", "glRenderbufferStorageEXT", "glGetRenderbufferParameterivEXT",
    "glIsFramebufferEXT", "glBindFramebufferEXT", "glDeleteFramebuffersEXT",
    "glGenFramebuffersEXT", "glCheckFramebufferStatusEXT", "glFramebufferTexture1DEXT",
    "glFramebufferTexture2DEXT", "glFramebufferTexture3DEXT", "glFramebufferRenderbufferEXT",
    "glGetFramebufferAttachmentParameterivEXT", "glGenerateMipmapEXT",
    "glBlitFramebufferEXT", "glRenderbufferStorageMultisampleEXT",
    "glBindVertexArray", "glDeleteVertexArrays", "glGenVertexArrays", "glIsVertexArray",
    "glMapBufferRange", "glFlushMappedBufferRange", "glClearBufferiv", "glClearBufferuiv",
    "glClearBufferfv", "glClearBufferfi", "glColorMaski", "glGetBooleani_v",
    "glGetIntegeri_v", "glEnablei", "glDisablei", "glIsEnabledi", "glBeginTransformFeedback",
    "glEndTransformFeedback", "glBindBufferRange", "glBindBufferBase", "glClampColor",
    "glBeginConditionalRender", "glEndConditionalRender", "glVertexAttribIPointer",
    "glBindFragDataLocation", "glGetFragDataLocation", "glUniform1ui", "glUniform2ui",
    "glUniform3ui", "glUniform4ui", "glUniform1uiv", "glUniform2uiv", "glUniform3uiv",
    "glUniform4uiv", "glDrawArraysInstanced", "glDrawElementsInstanced", "glTexBuffer",
    "glPrimitiveRestartIndex", "glCopyBufferSubData", "glGetUniformIndices",
    "glGetActiveUniformsiv", "glGetUniformBlockIndex", "glGetActiveUniformBlockiv",
    "glGetActiveUniformBlockName", "glUniformBlockBinding", "glDrawElementsBaseVertex",
    "glDrawRangeElementsBaseVertex", "glDrawElementsInstancedBaseVertex",
    "glMultiDrawElementsBaseVertex", "glProvokingVertex", "glFenceSync", "glIsSync",
    "glDeleteSync", "glClientWaitSync", "glWaitSync", "glGetInteger64v", "glGetSynciv",
    "glTexImage2DMultisample", "glTexImage3DMultisample", "glGetMultisamplefv",
    "glSampleMaski", "glGenSamplers", "glDeleteSamplers", "glIsSampler", "glBindSampler",
    "glSamplerParameteri", "glSamplerParameterf", "glSamplerParameteriv",
    "glSamplerParameterfv", "glVertexAttribDivisor", "glQueryCounter",
    "glGetQueryObjecti64v", "glGetQueryObjectui64v",
    # ARB shader objects / program (old GL 2.0 games)
    "glDeleteObjectARB", "glGetHandleARB", "glDetachObjectARB", "glCreateShaderObjectARB",
    "glShaderSourceARB", "glCompileShaderARB", "glCreateProgramObjectARB",
    "glAttachObjectARB", "glLinkProgramARB", "glUseProgramObjectARB", "glValidateProgramARB",
    "glUniform1fARB", "glUniform2fARB", "glUniform3fARB", "glUniform4fARB",
    "glUniform1iARB", "glUniform2iARB", "glUniform3iARB", "glUniform4iARB",
    "glUniform1fvARB", "glUniform2fvARB", "glUniform3fvARB", "glUniform4fvARB",
    "glUniform1ivARB", "glUniform2ivARB", "glUniform3ivARB", "glUniform4ivARB",
    "glUniformMatrix2fvARB", "glUniformMatrix3fvARB", "glUniformMatrix4fvARB",
    "glGetObjectParameterfvARB", "glGetObjectParameterivARB", "glGetInfoLogARB",
    "glGetAttachedObjectsARB", "glGetUniformLocationARB", "glGetActiveUniformARB",
    "glGetUniformfvARB", "glGetUniformivARB", "glGetShaderSourceARB",
    "glBindAttribLocationARB", "glGetActiveAttribARB", "glGetAttribLocationARB",
    "glVertexAttribPointerARB", "glEnableVertexAttribArrayARB", "glDisableVertexAttribArrayARB",
    "glProgramStringARB", "glBindProgramARB", "glDeleteProgramsARB", "glGenProgramsARB",
    "glProgramEnvParameter4fARB", "glProgramEnvParameter4fvARB",
    "glProgramLocalParameter4fARB", "glProgramLocalParameter4fvARB",
    "glCompressedTexImage2DARB", "glCompressedTexSubImage2DARB",
]) - CUSTOM_SYMS)

asm_lines = [
    ".text",
    ".align 2",
    "_bld_lazy_resolve:",
    "    stp  x29, x30, [sp, #-240]!",
    "    mov  x29, sp",
    "    stp  x0,  x1,  [sp, #16]",
    "    stp  x2,  x3,  [sp, #32]",
    "    stp  x4,  x5,  [sp, #48]",
    "    stp  x6,  x7,  [sp, #64]",
    "    str  x8,       [sp, #80]",
    "    stp  q0,  q1,  [sp, #96]",
    "    stp  q2,  q3,  [sp, #128]",
    "    stp  q4,  q5,  [sp, #160]",
    "    stp  q6,  q7,  [sp, #192]",
    "    mov  x0,  x16",
    "    mov  x1,  x17",
    "    bl   bld_resolve_gl_sym",
    "    mov  x16, x0",
    "    ldp  q6,  q7,  [sp, #192]",
    "    ldp  q4,  q5,  [sp, #160]",
    "    ldp  q2,  q3,  [sp, #128]",
    "    ldp  q0,  q1,  [sp, #96]",
    "    ldr  x8,       [sp, #80]",
    "    ldp  x6,  x7,  [sp, #64]",
    "    ldp  x4,  x5,  [sp, #48]",
    "    ldp  x2,  x3,  [sp, #32]",
    "    ldp  x0,  x1,  [sp, #16]",
    "    ldp  x29, x30, [sp], #240",
    "    cbz  x16, 9f",
    "    br   x16",
    "9:  ret",
    "",
]

for sym in GL_SYMS:
    asm_lines.extend([
        f".globl {sym}",
        f".type {sym}, %function",
        f"{sym}:",
        f"    adrp x16, _p_{sym}",
        f"    ldr  x16, [x16, :lo12:_p_{sym}]",
        f"    cbz  x16, 1f",
        f"    br   x16",
        f"1:  adrp x16, _s_{sym}",
        f"    add  x16, x16, :lo12:_s_{sym}",
        f"    adrp x17, _p_{sym}",
        f"    add  x17, x17, :lo12:_p_{sym}",
        f"    b    _bld_lazy_resolve",
        f".size {sym}, .-{sym}",
    ])

asm_lines.append("")
asm_lines.append(".section .rodata")
for sym in GL_SYMS:
    asm_lines.append(f'_s_{sym}: .asciz "{sym}"')

asm_lines.append("")
asm_lines.append(".bss")
asm_lines.append(".align 3")
for sym in GL_SYMS:
    asm_lines.append(f".local _p_{sym}")
    asm_lines.append(f"_p_{sym}: .quad 0")

with open(os.path.join(out_dir, "mesa_gl_trampolines.S"), "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(asm_lines) + "\n")

c_src = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define BLD_HINT_INIT_CONTEXT    0xB1D00001u
#define BLD_HINT_SWAP_BUFFERS    0xB1D00002u
#define BLD_HINT_RELEASE_CONTEXT 0xB1D00003u

typedef void* (*pfn_eglGetDisplay)(void*);
typedef unsigned int (*pfn_eglInitialize)(void*, int*, int*);
typedef unsigned int (*pfn_eglBindAPI)(unsigned int);
typedef unsigned int (*pfn_eglChooseConfig)(void*, const int*, void**, int, int*);
typedef void* (*pfn_eglCreatePbufferSurface)(void*, void*, const int*);
typedef unsigned int (*pfn_eglDestroySurface)(void*, void*);
typedef void* (*pfn_eglCreateContext)(void*, void*, void*, const int*);
typedef unsigned int (*pfn_eglMakeCurrent)(void*, void*, void*, void*);
typedef unsigned int (*pfn_eglSwapBuffers)(void*, void*);
typedef int (*pfn_eglGetError)(void);
typedef void* (*pfn_eglGetProcAddress)(const char*);

typedef void (*pfn_glHint)(unsigned int, unsigned int);
typedef const unsigned char* (*pfn_glGetString)(unsigned int);
typedef const unsigned char* (*pfn_glGetStringi)(unsigned int, unsigned int);
typedef void (*pfn_glClear)(unsigned int);
typedef void (*pfn_glDrawArrays)(unsigned int, int, int);
typedef void (*pfn_glDrawElements)(unsigned int, int, unsigned int, const void*);
typedef void (*pfn_glDrawRangeElements)(unsigned int, unsigned int, unsigned int, int, unsigned int, const void*);
typedef void (*pfn_glCompileShader)(unsigned int);
typedef void (*pfn_glLinkProgram)(unsigned int);
typedef void (*pfn_glTexImage2D)(unsigned int, int, int, int, int, int, unsigned int, unsigned int, const void*);
typedef void (*pfn_glReadPixels)(int, int, int, int, unsigned int, unsigned int, void*);
typedef void (*pfn_glFinish)(void);
typedef void (*pfn_glFlush)(void);
typedef void (*pfn_glBindFramebuffer)(unsigned int, unsigned int);
typedef void (*pfn_glGetIntegerv)(unsigned int, int*);
typedef unsigned int (*pfn_glGetError)(void);
typedef void (*pfn_glGenFramebuffers)(int, unsigned int*);
typedef void (*pfn_glGenRenderbuffers)(int, unsigned int*);
typedef void (*pfn_glBindRenderbuffer)(unsigned int, unsigned int);
typedef void (*pfn_glRenderbufferStorage)(unsigned int, unsigned int, int, int);
typedef void (*pfn_glFramebufferRenderbuffer)(unsigned int, unsigned int, unsigned int, unsigned int);
typedef unsigned int (*pfn_glCheckFramebufferStatus)(unsigned int);
typedef void (*pfn_glBlitFramebuffer)(int, int, int, int, int, int, int, int, unsigned int, unsigned int);
typedef void (*pfn_glGenBuffers)(int, unsigned int*);
typedef void (*pfn_glBindBuffer)(unsigned int, unsigned int);
typedef void (*pfn_glBufferData)(unsigned int, ptrdiff_t, const void*, unsigned int);
typedef void* (*pfn_glMapBuffer)(unsigned int, unsigned int);
typedef unsigned char (*pfn_glUnmapBuffer)(unsigned int);
typedef void* (*pfn_glFenceSync)(unsigned int, unsigned int);
typedef unsigned int (*pfn_glClientWaitSync)(void*, unsigned int, uint64_t);
typedef void (*pfn_glDeleteSync)(void*);
typedef void (*pfn_glTexParameteri)(unsigned int, unsigned int, int);
typedef void (*pfn_glTexParameterf)(unsigned int, unsigned int, float);
typedef void (*pfn_glEnable)(unsigned int);
typedef void (*pfn_glGetQueryObjectuiv)(unsigned int, unsigned int, unsigned int*);
typedef void (*pfn_glGetQueryObjectiv)(unsigned int, unsigned int, int*);

static int bld_egl_ready = 0;
static int bld_egl_in_progress = 0;
static void* bld_egl_dpy = NULL;
static void* bld_egl_cfg = NULL;
static void* bld_egl_surf = NULL;
static void* bld_egl_ctx = NULL;
static pfn_eglCreatePbufferSurface bld_eglCreatePbufferSurface = NULL;
static pfn_eglDestroySurface bld_eglDestroySurface = NULL;
static pfn_eglMakeCurrent bld_eglMakeCurrent = NULL;
static pfn_eglSwapBuffers bld_eglSwapBuffers = NULL;
static pfn_eglGetProcAddress bld_eglGetProcAddress = NULL;

static pfn_glHint real_glHint = NULL;
static pfn_glGetString real_glGetString = NULL;
static pfn_glGetStringi real_glGetStringi = NULL;
static pfn_glClear real_glClear = NULL;
static pfn_glDrawArrays real_glDrawArrays = NULL;
static pfn_glDrawElements real_glDrawElements = NULL;
static pfn_glDrawRangeElements real_glDrawRangeElements = NULL;
static pfn_glCompileShader real_glCompileShader = NULL;
static pfn_glLinkProgram real_glLinkProgram = NULL;
static pfn_glTexImage2D real_glTexImage2D = NULL;
static pfn_glReadPixels bld_glReadPixels = NULL;
static pfn_glFinish bld_glFinish = NULL;
static pfn_glFlush bld_glFlush = NULL;
static pfn_glBindFramebuffer bld_glBindFramebuffer = NULL;
static pfn_glGetIntegerv bld_glGetIntegerv = NULL;
static pfn_glGetError bld_glGetError = NULL;
static pfn_glGenFramebuffers bld_glGenFramebuffers = NULL;
static pfn_glGenRenderbuffers bld_glGenRenderbuffers = NULL;
static pfn_glBindRenderbuffer bld_glBindRenderbuffer = NULL;
static pfn_glRenderbufferStorage bld_glRenderbufferStorage = NULL;
static pfn_glFramebufferRenderbuffer bld_glFramebufferRenderbuffer = NULL;
static pfn_glCheckFramebufferStatus bld_glCheckFramebufferStatus = NULL;
static pfn_glBlitFramebuffer bld_glBlitFramebuffer = NULL;
static pfn_glGenBuffers bld_glGenBuffers = NULL;
static pfn_glBindBuffer bld_glBindBuffer = NULL;
static pfn_glBufferData bld_glBufferData = NULL;
static pfn_glMapBuffer bld_glMapBuffer = NULL;
static pfn_glUnmapBuffer bld_glUnmapBuffer = NULL;
static pfn_glFenceSync bld_glFenceSync = NULL;
static pfn_glClientWaitSync bld_glClientWaitSync = NULL;
static pfn_glDeleteSync bld_glDeleteSync = NULL;
static pfn_glTexParameteri real_glTexParameteri = NULL;
static pfn_glTexParameterf real_glTexParameterf = NULL;
static pfn_glEnable real_glEnable = NULL;
static pfn_glGetQueryObjectuiv real_glGetQueryObjectuiv = NULL;
static pfn_glGetQueryObjectiv real_glGetQueryObjectiv = NULL;
static unsigned long bld_cnt_err = 0, bld_cnt_map = 0, bld_cnt_qry = 0;
static unsigned long bld_last_err = 0, bld_last_map = 0, bld_last_qry = 0;
static unsigned int bld_cur_draw_fbo = 0;
static unsigned int bld_cur_read_fbo = 0;
static int bld_fps_limit = -1;
static uint64_t bld_pace_next_ns = 0;
static unsigned int bld_zc_fbo = 0;
static unsigned int bld_zc_rbo = 0;
static void* bld_prev_sync = NULL;

static unsigned int bld_pbos[2] = { 0, 0 };
static int bld_pbo_idx = 0;
static int bld_pbo_primed = 0;
static size_t bld_pbo_bytes = 0;
static int bld_pbo_supported = -1;

/* Async background socket sender (decouples IPC from game render thread) */
static pthread_mutex_t bld_send_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t bld_send_cv = PTHREAD_COND_INITIALIZER;
static uint8_t* bld_send_buf = NULL;
static size_t bld_send_cap = 0;
static size_t bld_send_bytes = 0;
static int bld_send_w = 0;
static int bld_send_h = 0;
static int bld_send_ready = 0;
static int bld_send_thread_started = 0;

static uint64_t bld_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint64_t bld_prof_last_end_ns = 0;
static uint64_t bld_prof_sum_game_ns = 0;
static uint64_t bld_prof_sum_map_ns = 0;
static uint64_t bld_prof_sum_copy_ns = 0;
static uint64_t bld_prof_sum_total_ns = 0;
static unsigned long bld_prof_frames = 0;
static unsigned long bld_prof_last_draws = 0;
static uint64_t bld_ipc_sum_ns = 0;
static unsigned long bld_ipc_frames = 0;
static unsigned long bld_ipc_drops = 0;

static void* bld_ipc_sender_thread(void* arg) {
    (void)arg;
    int ipc_fd = -1;
    uint8_t* local_buf = NULL;
    size_t local_cap = 0;
    for (;;) {
        size_t bytes = 0;
        int w = 0, h = 0;
        pthread_mutex_lock(&bld_send_mu);
        while (!bld_send_ready) {
            pthread_cond_wait(&bld_send_cv, &bld_send_mu);
        }
        bytes = bld_send_bytes;
        w = bld_send_w;
        h = bld_send_h;
        if (bytes > local_cap) {
            free(local_buf);
            local_buf = (uint8_t*)malloc(bytes);
            local_cap = local_buf ? bytes : 0;
        }
        if (local_buf && bld_send_buf && bytes > 0) {
            memcpy(local_buf, bld_send_buf, bytes);
        }
        bld_send_ready = 0;
        pthread_mutex_unlock(&bld_send_mu);

        if (!local_buf || bytes == 0) continue;
        const char* sock_path = getenv("BLD_GPU_SOCK");
        if (!sock_path || !sock_path[0]) continue;
        if (ipc_fd < 0) {
            int fd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (fd >= 0) {
                struct sockaddr_un addr;
                memset(&addr, 0, sizeof(addr));
                addr.sun_family = AF_UNIX;
                strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
                if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) == 0) {
                    ipc_fd = fd;
                } else {
                    close(fd);
                }
            }
        }
        if (ipc_fd < 0) continue;
        uint64_t t_ipc0 = bld_now_ns();
        uint32_t hdr[2] = { (uint32_t)w, (uint32_t)h };
        if (send(ipc_fd, hdr, sizeof(hdr), MSG_NOSIGNAL) != (ssize_t)sizeof(hdr)) {
            close(ipc_fd); ipc_fd = -1; continue;
        }
        size_t sent = 0;
        while (sent < bytes) {
            ssize_t n = send(ipc_fd, local_buf + sent, bytes - sent, MSG_NOSIGNAL);
            if (n <= 0) { close(ipc_fd); ipc_fd = -1; break; }
            sent += (size_t)n;
        }
        if (sent == bytes) {
            bld_ipc_sum_ns += (bld_now_ns() - t_ipc0);
            bld_ipc_frames++;
        }
    }
    return NULL;
}

static void bld_submit_frame_async(const uint8_t* pixels, int w, int h, size_t bytes) {
    if (!pixels || bytes == 0) return;
    pthread_mutex_lock(&bld_send_mu);
    if (!bld_send_thread_started) {
        bld_send_thread_started = 1;
        pthread_t th;
        if (pthread_create(&th, NULL, bld_ipc_sender_thread, NULL) == 0) {
            pthread_detach(th);
        }
    }
    if (bytes > bld_send_cap) {
        free(bld_send_buf);
        bld_send_buf = (uint8_t*)malloc(bytes);
        bld_send_cap = bld_send_buf ? bytes : 0;
    }
    if (bld_send_buf) {
        memcpy(bld_send_buf, pixels, bytes);
        bld_send_bytes = bytes;
        bld_send_w = w;
        bld_send_h = h;
        if (bld_send_ready) bld_ipc_drops++;
        bld_send_ready = 1;
        pthread_cond_signal(&bld_send_cv);
    }
    pthread_mutex_unlock(&bld_send_mu);
}
static unsigned int bld_scale_fbo = 0;
static unsigned int bld_scale_rbo = 0;
static int bld_scale_w = 0;
static int bld_scale_h = 0;

static int bld_w = 1280;
static int bld_h = 720;
static int bld_sock_fd = -1;
static uint8_t* bld_frame_buf = NULL;
static size_t bld_frame_cap = 0;
static int bld_frames_sent = 0;
static int bld_stat_started = 0;
static volatile int bld_last_nonzero_fbo = 0;

static volatile unsigned long bld_cnt_clear = 0;
static volatile unsigned long bld_cnt_draw = 0;
static volatile unsigned long bld_cnt_shader = 0;
static volatile unsigned long bld_cnt_link = 0;
static volatile unsigned long bld_cnt_tex = 0;

/* Low-32-bit string pool for Box32: prevents SIGABRT on >4GB string pointers */
#define BLD_STR_POOL_SIZE (256 * 1024)
#define BLD_STR_CACHE_MAX 256
static char bld_str_bss_pool[BLD_STR_POOL_SIZE];
static char* bld_str_pool = NULL;
static size_t bld_str_used = 0;
static const char* bld_str_cache[BLD_STR_CACHE_MAX];
static int bld_str_cache_count = 0;

static char* bld_get_low_pool(void) {
    if (bld_str_pool) return bld_str_pool;
    if ((uintptr_t)bld_str_bss_pool + BLD_STR_POOL_SIZE <= 0xFFFFFFFFULL) {
        bld_str_pool = bld_str_bss_pool;
        return bld_str_pool;
    }
    static const uintptr_t hints[] = { 0x60000000ULL, 0x70000000ULL, 0x50000000ULL, 0x80000000ULL, 0x90000000ULL, 0x20000000ULL };
    for (size_t i = 0; i < sizeof(hints) / sizeof(hints[0]); i++) {
        void* p = mmap((void*)hints[i], BLD_STR_POOL_SIZE, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p != MAP_FAILED && (uintptr_t)p + BLD_STR_POOL_SIZE <= 0xFFFFFFFFULL) {
            bld_str_pool = (char*)p;
            return bld_str_pool;
        }
        if (p != MAP_FAILED) munmap(p, BLD_STR_POOL_SIZE);
    }
    return NULL;
}

static const unsigned char* bld_to_32bit_str(const unsigned char* s) {
    if (!s || (uintptr_t)s <= 0xFFFFFFFFULL) return s;
    const char* cs = (const char*)s;
    for (int i = 0; i < bld_str_cache_count; i++) {
        if (strcmp(bld_str_cache[i], cs) == 0) {
            return (const unsigned char*)bld_str_cache[i];
        }
    }
    char* pool = bld_get_low_pool();
    if (!pool) return s;
    size_t len = strlen(cs) + 1;
    if (bld_str_used + len > BLD_STR_POOL_SIZE) {
        bld_str_used = 0;
        bld_str_cache_count = 0;
    }
    char* dst = pool + bld_str_used;
    memcpy(dst, cs, len);
    bld_str_used += (len + 7u) & ~7u;
    if (bld_str_cache_count < BLD_STR_CACHE_MAX) {
        bld_str_cache[bld_str_cache_count++] = dst;
    }
    return (const unsigned char*)dst;
}

static void* bld_stat_thread(void* arg) {
    (void)arg;
    time_t t0 = time(NULL);
    while (1) {
        sleep(5);
        int dt = (int)(time(NULL) - t0);
        fprintf(stderr, "[bld-stat] +%ds | clear=%lu draw=%lu shader=%lu link=%lu tex=%lu swap=%d\n",
                dt, bld_cnt_clear, bld_cnt_draw, bld_cnt_shader, bld_cnt_link, bld_cnt_tex, bld_frames_sent);
        unsigned long pf = bld_prof_frames;
        if (pf > 0) {
            double inv = 1.0 / ((double)pf * 1e6);
            double tot_ms = (double)bld_prof_sum_total_ns * inv;
            double game_ms = (double)bld_prof_sum_game_ns * inv;
            double map_ms = (double)bld_prof_sum_map_ns * inv;
            double copy_ms = (double)bld_prof_sum_copy_ns * inv;
            double fps = tot_ms > 0.01 ? (1000.0 / tot_ms) : 0.0;
            unsigned long ddraws = bld_cnt_draw - bld_prof_last_draws;
            double dpf = (double)ddraws / (double)pf;
            unsigned long ipcf = bld_ipc_frames;
            double ipc_ms = ipcf > 0 ? ((double)bld_ipc_sum_ns / ((double)ipcf * 1e6)) : 0.0;
            unsigned long d_err = (bld_cnt_err - bld_last_err) / pf; bld_last_err = bld_cnt_err;
            unsigned long d_map = (bld_cnt_map - bld_last_map) / pf; bld_last_map = bld_cnt_map;
            unsigned long d_qry = (bld_cnt_qry - bld_last_qry) / pf; bld_last_qry = bld_cnt_qry;
            fprintf(stderr, "[bld-prof] fps=%.1f | total=%.1fms (game+gl=%.1fms, pbo_map=%.1fms, copy+flush=%.1fms) | ipc=%.1fms drops=%lu | draws/f=%.0f | sync(map=%lu qry=%lu err=%lu)\n",
                    fps, tot_ms, game_ms, map_ms, copy_ms, ipc_ms, bld_ipc_drops, dpf, d_map, d_qry, d_err);
            bld_prof_sum_total_ns = 0;
            bld_prof_sum_game_ns = 0;
            bld_prof_sum_map_ns = 0;
            bld_prof_sum_copy_ns = 0;
            bld_prof_frames = 0;
            bld_prof_last_draws = bld_cnt_draw;
            bld_ipc_sum_ns = 0;
            bld_ipc_frames = 0;
            bld_ipc_drops = 0;
        }
        fflush(stderr);
    }
    return NULL;
}

static void bld_egl_init_and_bind(unsigned int mode) {
    int req_w = (int)((mode >> 16) & 0xFFFFu);
    int req_h = (int)(mode & 0xFFFFu);
    int has_req = (req_w >= 160 && req_w <= 4096 && req_h >= 120 && req_h <= 4096);

    if (!bld_egl_ready) {
        if (bld_egl_in_progress) return;
        bld_egl_in_progress = 1;
        if (has_req) {
            bld_w = req_w;
            bld_h = req_h;
        }

        setvbuf(stdout, NULL, _IONBF, 0);
        const char* td = getenv("TMPDIR");
        if (td && td[0]) {
            char cdir[256];
            snprintf(cdir, sizeof(cdir), "%s/mesa_shader_cache", td);
            mkdir(cdir, 0777);
            setenv("MESA_SHADER_CACHE_DIR", cdir, 0);
            setenv("MESA_SHADER_CACHE_DISABLE", "false", 0);
        }

        dlopen("libglapi.so.0", RTLD_NOW | RTLD_GLOBAL);
        void* h_egl = dlopen("libEGL.so.1", RTLD_NOW | RTLD_GLOBAL);
        if (!h_egl) {
            fprintf(stderr, "[bld-gl] dlopen(libEGL.so.1) failed: %s\n", dlerror());
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        pfn_eglGetDisplay f_getDisplay = (pfn_eglGetDisplay)dlsym(h_egl, "eglGetDisplay");
        pfn_eglInitialize f_init = (pfn_eglInitialize)dlsym(h_egl, "eglInitialize");
        pfn_eglBindAPI f_bindAPI = (pfn_eglBindAPI)dlsym(h_egl, "eglBindAPI");
        pfn_eglChooseConfig f_choose = (pfn_eglChooseConfig)dlsym(h_egl, "eglChooseConfig");
        bld_eglCreatePbufferSurface = (pfn_eglCreatePbufferSurface)dlsym(h_egl, "eglCreatePbufferSurface");
        bld_eglDestroySurface = (pfn_eglDestroySurface)dlsym(h_egl, "eglDestroySurface");
        pfn_eglCreateContext f_ctx = (pfn_eglCreateContext)dlsym(h_egl, "eglCreateContext");
        pfn_eglGetError f_err = (pfn_eglGetError)dlsym(h_egl, "eglGetError");
        bld_eglMakeCurrent = (pfn_eglMakeCurrent)dlsym(h_egl, "eglMakeCurrent");
        bld_eglSwapBuffers = (pfn_eglSwapBuffers)dlsym(h_egl, "eglSwapBuffers");
        bld_eglGetProcAddress = (pfn_eglGetProcAddress)dlsym(h_egl, "eglGetProcAddress");

        if (!f_getDisplay || !f_init || !f_bindAPI || !f_choose || !bld_eglCreatePbufferSurface || !f_ctx || !bld_eglMakeCurrent || !bld_eglGetProcAddress) {
            fprintf(stderr, "[bld-gl] Missing core EGL symbols!\n");
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        bld_egl_dpy = f_getDisplay(NULL);
        int maj = 0, min = 0;
        if (!bld_egl_dpy || !f_init(bld_egl_dpy, &maj, &min)) {
            fprintf(stderr, "[bld-gl] eglInitialize failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        if (!f_bindAPI(0x30A2u)) { /* EGL_OPENGL_API */
            fprintf(stderr, "[bld-gl] eglBindAPI(EGL_OPENGL_API) failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        const int cfg_attrs_ds[] = {
            0x3033, 0x0001, /* EGL_SURFACE_TYPE, EGL_PBUFFER_BIT */
            0x3040, 0x0008, /* EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT */
            0x3024, 8,      /* EGL_RED_SIZE */
            0x3023, 8,      /* EGL_GREEN_SIZE */
            0x3022, 8,      /* EGL_BLUE_SIZE */
            0x3021, 8,      /* EGL_ALPHA_SIZE */
            0x3025, 24,     /* EGL_DEPTH_SIZE */
            0x3026, 8,      /* EGL_STENCIL_SIZE */
            0x3038
        };
        const int cfg_attrs_d[] = {
            0x3033, 0x0001,
            0x3040, 0x0008,
            0x3024, 8,
            0x3023, 8,
            0x3022, 8,
            0x3021, 8,
            0x3025, 24,
            0x3038
        };
        int num_cfg = 0;
        if (!f_choose(bld_egl_dpy, cfg_attrs_ds, &bld_egl_cfg, 1, &num_cfg) || num_cfg < 1) {
            if (!f_choose(bld_egl_dpy, cfg_attrs_d, &bld_egl_cfg, 1, &num_cfg) || num_cfg < 1) {
                fprintf(stderr, "[bld-gl] eglChooseConfig(EGL_OPENGL_BIT) failed (err=0x%x)\n", f_err ? f_err() : 0);
                fflush(stderr);
                bld_egl_in_progress = 0;
                return;
            }
        }

        const int pbuf_attrs[] = {
            0x3057, bld_w,
            0x3056, bld_h,
            0x3038
        };
        bld_egl_surf = bld_eglCreatePbufferSurface(bld_egl_dpy, bld_egl_cfg, pbuf_attrs);
        bld_egl_ctx = f_ctx(bld_egl_dpy, bld_egl_cfg, NULL, NULL);
        if (!bld_egl_surf || !bld_egl_ctx) {
            fprintf(stderr, "[bld-gl] surface/context creation failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        if (!bld_eglMakeCurrent(bld_egl_dpy, bld_egl_surf, bld_egl_surf, bld_egl_ctx)) {
            fprintf(stderr, "[bld-gl] eglMakeCurrent failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        real_glHint = (pfn_glHint)bld_eglGetProcAddress("glHint");
        real_glGetString = (pfn_glGetString)bld_eglGetProcAddress("glGetString");
        real_glGetStringi = (pfn_glGetStringi)bld_eglGetProcAddress("glGetStringi");
        real_glClear = (pfn_glClear)bld_eglGetProcAddress("glClear");
        real_glDrawArrays = (pfn_glDrawArrays)bld_eglGetProcAddress("glDrawArrays");
        real_glDrawElements = (pfn_glDrawElements)bld_eglGetProcAddress("glDrawElements");
        real_glDrawRangeElements = (pfn_glDrawRangeElements)bld_eglGetProcAddress("glDrawRangeElements");
        real_glCompileShader = (pfn_glCompileShader)bld_eglGetProcAddress("glCompileShader");
        real_glLinkProgram = (pfn_glLinkProgram)bld_eglGetProcAddress("glLinkProgram");
        real_glTexImage2D = (pfn_glTexImage2D)bld_eglGetProcAddress("glTexImage2D");
        bld_glReadPixels = (pfn_glReadPixels)bld_eglGetProcAddress("glReadPixels");
        bld_glFinish = (pfn_glFinish)bld_eglGetProcAddress("glFinish");
        bld_glFlush = (pfn_glFlush)bld_eglGetProcAddress("glFlush");
        bld_glBindFramebuffer = (pfn_glBindFramebuffer)bld_eglGetProcAddress("glBindFramebuffer");
        bld_glGetIntegerv = (pfn_glGetIntegerv)bld_eglGetProcAddress("glGetIntegerv");
        bld_glGetError = (pfn_glGetError)bld_eglGetProcAddress("glGetError");
        bld_glGenFramebuffers = (pfn_glGenFramebuffers)bld_eglGetProcAddress("glGenFramebuffers");
        bld_glGenRenderbuffers = (pfn_glGenRenderbuffers)bld_eglGetProcAddress("glGenRenderbuffers");
        bld_glBindRenderbuffer = (pfn_glBindRenderbuffer)bld_eglGetProcAddress("glBindRenderbuffer");
        bld_glRenderbufferStorage = (pfn_glRenderbufferStorage)bld_eglGetProcAddress("glRenderbufferStorage");
        bld_glFramebufferRenderbuffer = (pfn_glFramebufferRenderbuffer)bld_eglGetProcAddress("glFramebufferRenderbuffer");
        bld_glCheckFramebufferStatus = (pfn_glCheckFramebufferStatus)bld_eglGetProcAddress("glCheckFramebufferStatus");
        bld_glBlitFramebuffer = (pfn_glBlitFramebuffer)bld_eglGetProcAddress("glBlitFramebuffer");
        bld_glGenBuffers = (pfn_glGenBuffers)bld_eglGetProcAddress("glGenBuffers");
        bld_glBindBuffer = (pfn_glBindBuffer)bld_eglGetProcAddress("glBindBuffer");
        bld_glBufferData = (pfn_glBufferData)bld_eglGetProcAddress("glBufferData");
        bld_glMapBuffer = (pfn_glMapBuffer)bld_eglGetProcAddress("glMapBuffer");
        bld_glUnmapBuffer = (pfn_glUnmapBuffer)bld_eglGetProcAddress("glUnmapBuffer");
        bld_glFenceSync = (pfn_glFenceSync)bld_eglGetProcAddress("glFenceSync");
        bld_glClientWaitSync = (pfn_glClientWaitSync)bld_eglGetProcAddress("glClientWaitSync");
        bld_glDeleteSync = (pfn_glDeleteSync)bld_eglGetProcAddress("glDeleteSync");
        real_glTexParameteri = (pfn_glTexParameteri)bld_eglGetProcAddress("glTexParameteri");
        real_glTexParameterf = (pfn_glTexParameterf)bld_eglGetProcAddress("glTexParameterf");
        real_glEnable = (pfn_glEnable)bld_eglGetProcAddress("glEnable");
        real_glGetQueryObjectuiv = (pfn_glGetQueryObjectuiv)bld_eglGetProcAddress("glGetQueryObjectuiv");
        real_glGetQueryObjectiv = (pfn_glGetQueryObjectiv)bld_eglGetProcAddress("glGetQueryObjectiv");

        const char* ver = real_glGetString ? (const char*)real_glGetString(0x1F02u) : "?";
        const char* ren = real_glGetString ? (const char*)real_glGetString(0x1F01u) : "?";
        const char* glsl = real_glGetString ? (const char*)real_glGetString(0x8B8Cu) : "?";
        fprintf(stderr, "[bld-gl] NATIVE MESA OPENGL READY: EGL %d.%d | %dx%d | GL=%s | GLSL=%s | RENDERER=%s\n",
                maj, min, bld_w, bld_h, ver ? ver : "?", glsl ? glsl : "?", ren ? ren : "?");
        fflush(stderr);

        bld_egl_ready = 1;
        bld_egl_in_progress = 0;
        if (!bld_stat_started) {
            bld_stat_started = 1;
            pthread_t th;
            if (pthread_create(&th, NULL, bld_stat_thread, NULL) == 0) {
                pthread_detach(th);
            }
        }
        return;
    }

    if (has_req && (req_w != bld_w || req_h != bld_h) && bld_eglCreatePbufferSurface && bld_egl_cfg) {
        const int pbuf_attrs[] = { 0x3057, req_w, 0x3056, req_h, 0x3038 };
        void* new_surf = bld_eglCreatePbufferSurface(bld_egl_dpy, bld_egl_cfg, pbuf_attrs);
        if (new_surf && bld_eglMakeCurrent(bld_egl_dpy, new_surf, new_surf, bld_egl_ctx)) {
            if (bld_eglDestroySurface && bld_egl_surf) {
                bld_eglDestroySurface(bld_egl_dpy, bld_egl_surf);
            }
            bld_egl_surf = new_surf;
            bld_w = req_w;
            bld_h = req_h;
            fprintf(stderr, "[bld-gl] Resized Pbuffer to %dx%d\n", bld_w, bld_h);
            fflush(stderr);
            return;
        }
    }

    if (bld_eglMakeCurrent && bld_egl_dpy && bld_egl_surf && bld_egl_ctx) {
        if (!bld_eglMakeCurrent(bld_egl_dpy, bld_egl_surf, bld_egl_surf, bld_egl_ctx)) {
            fprintf(stderr, "[bld-gl] re-bind eglMakeCurrent FAILED!\n");
            fflush(stderr);
        }
    }
}

static void bld_egl_release_ctx(void) {
    if (bld_eglMakeCurrent && bld_egl_dpy) {
        bld_eglMakeCurrent(bld_egl_dpy, NULL, NULL, NULL);
    }
}

static void bld_egl_ensure_init(void) {
    if (!bld_egl_ready && !bld_egl_in_progress) {
        bld_egl_init_and_bind((1280u << 16) | 720u);
    }
}

void* bld_resolve_gl_sym(const char* name, void** slot) {
    bld_egl_ensure_init();
    if (!bld_eglGetProcAddress) return NULL;
    void* fn = bld_eglGetProcAddress(name);
    if (fn && slot) *slot = fn;
    return fn;
}

static void bld_ensure_scale_fbo(int target_w, int target_h) {
    if (bld_scale_fbo && bld_scale_w == target_w && bld_scale_h == target_h) return;
    if (!bld_glGenFramebuffers || !bld_glGenRenderbuffers || !bld_glBindRenderbuffer ||
        !bld_glRenderbufferStorage || !bld_glFramebufferRenderbuffer || !bld_glBlitFramebuffer ||
        !bld_glBindFramebuffer) return;

    int prev_draw = 0, prev_read = 0, prev_rbo = 0;
    if (bld_glGetIntegerv) {
        bld_glGetIntegerv(0x8CA6u, &prev_draw); /* GL_DRAW_FRAMEBUFFER_BINDING */
        bld_glGetIntegerv(0x8CAAu, &prev_read); /* GL_READ_FRAMEBUFFER_BINDING */
        bld_glGetIntegerv(0x8CA7u, &prev_rbo);  /* GL_RENDERBUFFER_BINDING */
    }
    if (!bld_scale_fbo) bld_glGenFramebuffers(1, &bld_scale_fbo);
    if (!bld_scale_rbo) bld_glGenRenderbuffers(1, &bld_scale_rbo);
    bld_glBindRenderbuffer(0x8D41u, bld_scale_rbo);
    bld_glRenderbufferStorage(0x8D41u, 0x8058u /* GL_RGBA8 */, target_w, target_h);
    bld_glBindFramebuffer(0x8D40u, bld_scale_fbo);
    bld_glFramebufferRenderbuffer(0x8D40u, 0x8CE0u /* GL_COLOR_ATTACHMENT0 */, 0x8D41u, bld_scale_rbo);
    unsigned int st = bld_glCheckFramebufferStatus ? bld_glCheckFramebufferStatus(0x8D40u) : 0x8CD5u;
    bld_glBindRenderbuffer(0x8D41u, (unsigned int)prev_rbo);
    bld_glBindFramebuffer(0x8CA9u, (unsigned int)prev_draw);
    bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
    if (st == 0x8CD5u) {
        bld_scale_w = target_w;
        bld_scale_h = target_h;
        fprintf(stderr, "[bld-gl] Hardware fast-blit readback active: %dx%d -> %dx%d (%.1fx less IPC)\n",
                bld_w, bld_h, target_w, target_h,
                (double)(bld_w * bld_h) / (double)(target_w * target_h));
        fflush(stderr);
    } else {
        bld_scale_w = 0;
        bld_scale_h = 0;
    }
}

static void bld_egl_swap_and_send(void) {
    if (!bld_egl_ready || !bld_glReadPixels) return;
    uint64_t t_enter = bld_now_ns();
    uint64_t t_map_ns = 0;
    uint64_t t_copy_ns = 0;

    /* Stage 2 Zero-Copy fast path: 1x1 pixel read triggers GPU-to-GPU AHardwareBuffer blit inside virgl_test_server! */
    static int bld_zc_mode = -1;
    if (bld_zc_mode < 0) {
        const char* zc = getenv("BLD_ZERO_COPY");
        bld_zc_mode = (zc && zc[0] == '1') ? 1 : 0;
    }
    if (bld_zc_mode == 1) {
        /* Tracked FBO bindings avoid 2x synchronous MESA_GLTHREAD glGetIntegerv stalls per frame! */
        int prev_draw = (int)bld_cur_draw_fbo;
        int prev_read = (int)bld_cur_read_fbo;
        if (!bld_zc_fbo && bld_glGenFramebuffers && bld_glGenRenderbuffers &&
            bld_glBindRenderbuffer && bld_glRenderbufferStorage &&
            bld_glFramebufferRenderbuffer && bld_glBindFramebuffer) {
            int prev_rbo = 0;
            if (bld_glGetIntegerv) bld_glGetIntegerv(0x8CA7u, &prev_rbo);
            bld_glGenFramebuffers(1, &bld_zc_fbo);
            bld_glGenRenderbuffers(1, &bld_zc_rbo);
            bld_glBindRenderbuffer(0x8D41u, bld_zc_rbo);
            bld_glRenderbufferStorage(0x8D41u, 0x8058u /* GL_RGBA8 */, 1, 1);
            bld_glBindFramebuffer(0x8D40u, bld_zc_fbo);
            bld_glFramebufferRenderbuffer(0x8D40u, 0x8CE0u, 0x8D41u, bld_zc_rbo);
            bld_glBindRenderbuffer(0x8D41u, (unsigned int)prev_rbo);
            bld_glBindFramebuffer(0x8CA9u, (unsigned int)prev_draw);
            bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
        }
        uint64_t t_m0 = bld_now_ns();
        if (bld_zc_fbo && bld_glBlitFramebuffer && bld_glBindFramebuffer) {
            /* Fire-and-forget 1x1 blit -> triggers ASYNC Zero-Copy AHB present inside virgl_test_server! */
            bld_glBindFramebuffer(0x8CA8u, 0u);
            bld_glBindFramebuffer(0x8CA9u, bld_zc_fbo);
            bld_glBlitFramebuffer(0, 0, 1, 1, 0, 0, 1, 1, 0x00004000u, 0x2600u /* GL_NEAREST */);
            bld_glBindFramebuffer(0x8CA9u, (unsigned int)prev_draw);
            bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
            if (bld_glFlush) bld_glFlush();
            /* No glFenceSync: VirGL vtest cannot export native fence FDs (err=-9 -> 5s deadlock!) */
        } else {
            if (prev_read != 0 && bld_glBindFramebuffer) bld_glBindFramebuffer(0x8CA8u, 0u);
            uint32_t dummy_px = 0;
            bld_glReadPixels(0, 0, 1, 1, 0x1908u, 0x1401u, &dummy_px);
            if (prev_read != 0 && bld_glBindFramebuffer) bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
            if (bld_glFlush) bld_glFlush();
        }
        uint64_t t_after_blit = bld_now_ns();
        t_map_ns = t_after_blit - t_m0;

        /* Precision FPS Lock Pacer (30 / 60 / 0=Unlimited via BLD_FPS_LIMIT) */
        if (bld_fps_limit < 0) {
            const char* fl = getenv("BLD_FPS_LIMIT");
            int v = (fl && fl[0]) ? atoi(fl) : 0;
            bld_fps_limit = (v >= 15 && v <= 240) ? v : 0;
            if (bld_fps_limit > 0) {
                fprintf(stderr, "[bld-gl] FPS Lock aktiv: %d FPS\n", bld_fps_limit);
                fflush(stderr);
            }
        }
        if (bld_fps_limit > 0) {
            uint64_t target_ns = 1000000000ULL / (uint64_t)bld_fps_limit;
            uint64_t now_ns = t_after_blit;
            if (bld_pace_next_ns == 0 || now_ns > bld_pace_next_ns + target_ns) {
                bld_pace_next_ns = now_ns + target_ns;
            } else {
                if (now_ns < bld_pace_next_ns) {
                    if (bld_pace_next_ns - now_ns > 500000ULL) {
                        uint64_t wake_ns = bld_pace_next_ns - 400000ULL;
                        struct timespec ts_wake;
                        ts_wake.tv_sec = (time_t)(wake_ns / 1000000000ULL);
                        ts_wake.tv_nsec = (long)(wake_ns % 1000000000ULL);
                        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts_wake, NULL);
                    }
                    while (bld_now_ns() < bld_pace_next_ns) { /* fine spin */ }
                }
                bld_pace_next_ns += target_ns;
            }
        }

        uint64_t t_end = bld_now_ns();
        if (bld_prof_last_end_ns > 0) {
            bld_prof_sum_game_ns += (t_enter - bld_prof_last_end_ns);
            bld_prof_sum_map_ns += t_map_ns;
            bld_prof_sum_copy_ns += 0;
            bld_prof_sum_total_ns += (t_end - bld_prof_last_end_ns);
            bld_prof_frames++;
        }
        bld_prof_last_end_ns = t_end;
        bld_frames_sent++;
        if (bld_frames_sent == 1 || bld_frames_sent == 2 || bld_frames_sent == 20 || (bld_frames_sent % 100 == 0)) {
            fprintf(stderr, "[bld-gl] Frame #%d Async Zero-Copy AHB (%dx%d)\n", bld_frames_sent, bld_w, bld_h);
            fflush(stderr);
        }
        return;
    }

    int out_w = bld_w;
    int out_h = bld_h;
    int max_w = 800;
    const char* env_w = getenv("BLD_READBACK_WIDTH");
    if (env_w && env_w[0]) {
        int v = atoi(env_w);
        if (v >= 320 && v <= 1920) max_w = v;
    }
    if (bld_w > max_w) {
        int tw = max_w;
        int th = (bld_h * tw / bld_w) & ~1;
        if (th >= 180) {
            bld_ensure_scale_fbo(tw, th);
            if (bld_scale_w == tw && bld_scale_h == th) {
                out_w = tw;
                out_h = th;
            }
        }
    }

    size_t bytes = (size_t)out_w * (size_t)out_h * 4u;
    int prev_draw = 0, prev_read = 0, prev_pbo = 0;
    if (bld_glGetIntegerv) {
        bld_glGetIntegerv(0x8CA6u, &prev_draw);
        bld_glGetIntegerv(0x8CAAu, &prev_read);
    }

    int use_scale = (out_w != bld_w && bld_scale_fbo && bld_glBlitFramebuffer && bld_glBindFramebuffer);
    if (use_scale) {
        bld_glBindFramebuffer(0x8CA8u /* GL_READ_FRAMEBUFFER */, 0u);
        bld_glBindFramebuffer(0x8CA9u /* GL_DRAW_FRAMEBUFFER */, bld_scale_fbo);
        bld_glBlitFramebuffer(0, 0, bld_w, bld_h, 0, 0, out_w, out_h, 0x00004000u, 0x2601u);
        bld_glBindFramebuffer(0x8CA8u /* GL_READ_FRAMEBUFFER */, bld_scale_fbo);
    } else if (prev_read != 0 && bld_glBindFramebuffer) {
        bld_glBindFramebuffer(0x8CA8u, 0u);
    }

    int did_pbo = 0;
    if (bld_pbo_supported != 0 && bld_glGenBuffers && bld_glBindBuffer &&
        bld_glBufferData && bld_glMapBuffer && bld_glUnmapBuffer) {
        if (bld_glGetIntegerv) bld_glGetIntegerv(0x88EDu /* GL_PIXEL_PACK_BUFFER_BINDING */, &prev_pbo);
        if (!bld_pbos[0]) {
            bld_glGenBuffers(2, bld_pbos);
            bld_pbo_bytes = 0;
            bld_pbo_primed = 0;
        }
        if (bld_pbos[0] && bld_pbos[1]) {
            if (bld_pbo_bytes != bytes) {
                for (int i = 0; i < 2; i++) {
                    bld_glBindBuffer(0x88EBu /* GL_PIXEL_PACK_BUFFER */, bld_pbos[i]);
                    bld_glBufferData(0x88EBu, (ptrdiff_t)bytes, NULL, 0x88E1u /* GL_STREAM_READ */);
                }
                bld_pbo_bytes = bytes;
                bld_pbo_primed = 0;
            }
            int cur = bld_pbo_idx;
            int nxt = cur ^ 1;
            /* Start async DMA readback for current frame into pbo[cur] */
            uint64_t t_m0 = bld_now_ns();
            bld_glBindBuffer(0x88EBu, bld_pbos[cur]);
            bld_glReadPixels(0, 0, out_w, out_h, 0x1908u, 0x1401u, (void*)0);

            /* Map previous frame from pbo[nxt] (already finished on GPU) */
            if (bld_pbo_primed) {
                bld_glBindBuffer(0x88EBu, bld_pbos[nxt]);
                void* mapped = bld_glMapBuffer(0x88EBu, 0x88B8u /* GL_READ_ONLY */);
                uint64_t t_m1 = bld_now_ns();
                t_map_ns = t_m1 - t_m0;
                if (mapped) {
                    bld_submit_frame_async((const uint8_t*)mapped, out_w, out_h, bytes);
                    bld_glUnmapBuffer(0x88EBu);
                    t_copy_ns = bld_now_ns() - t_m1;
                    did_pbo = 1;
                    bld_pbo_supported = 1;
                } else {
                    bld_pbo_supported = 0;
                }
            } else {
                bld_pbo_primed = 1;
                did_pbo = 1;
            }
            bld_pbo_idx = nxt;
            bld_glBindBuffer(0x88EBu, (unsigned int)prev_pbo);
        }
    }

    if (!did_pbo) {
        if (bytes > bld_frame_cap) {
            free(bld_frame_buf);
            bld_frame_buf = (uint8_t*)malloc(bytes);
            bld_frame_cap = bld_frame_buf ? bytes : 0;
        }
        if (bld_frame_buf) {
            bld_glReadPixels(0, 0, out_w, out_h, 0x1908u, 0x1401u, bld_frame_buf);
            bld_submit_frame_async(bld_frame_buf, out_w, out_h, bytes);
        }
    }

    if (use_scale) {
        bld_glBindFramebuffer(0x8CA9u, (unsigned int)prev_draw);
        bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
    } else if (prev_read != 0 && bld_glBindFramebuffer) {
        bld_glBindFramebuffer(0x8CA8u, (unsigned int)prev_read);
    }

    uint64_t t_f0 = bld_now_ns();
    if (bld_glFlush) bld_glFlush();
    uint64_t t_end = bld_now_ns();
    t_copy_ns += (t_end - t_f0);
    if (bld_prof_last_end_ns > 0) {
        bld_prof_sum_game_ns += (t_enter - bld_prof_last_end_ns);
        bld_prof_sum_map_ns += t_map_ns;
        bld_prof_sum_copy_ns += t_copy_ns;
        bld_prof_sum_total_ns += (t_end - bld_prof_last_end_ns);
        bld_prof_frames++;
    }
    bld_prof_last_end_ns = t_end;

    bld_frames_sent++;
    if (bld_frames_sent == 1 || bld_frames_sent == 2 || bld_frames_sent == 20 || (bld_frames_sent % 100 == 0)) {
        fprintf(stderr, "[bld-gl] Frame #%d sent (%dx%d -> %dx%d, pbo=%d)\n",
                bld_frames_sent, bld_w, bld_h, out_w, out_h, bld_pbo_supported == 1 ? 1 : 0);
        fflush(stderr);
    }
}

/* Custom intercepted GL entrypoints */
void glHint(unsigned int target, unsigned int mode) {
    if (target == BLD_HINT_INIT_CONTEXT) { bld_egl_init_and_bind(mode); return; }
    if (target == BLD_HINT_SWAP_BUFFERS) { bld_egl_swap_and_send(); return; }
    if (target == BLD_HINT_RELEASE_CONTEXT) { bld_egl_release_ctx(); return; }
    bld_egl_ensure_init();
    if (real_glHint) real_glHint(target, mode);
}

const unsigned char* glGetString(unsigned int name) {
    bld_egl_ensure_init();
    if (!real_glGetString) return NULL;
    return bld_to_32bit_str(real_glGetString(name));
}

const unsigned char* glGetStringi(unsigned int name, unsigned int index) {
    bld_egl_ensure_init();
    if (!real_glGetStringi) return NULL;
    return bld_to_32bit_str(real_glGetStringi(name, index));
}

void glClear(unsigned int mask) {
    bld_cnt_clear++;
    if (real_glClear) real_glClear(mask);
}

void glDrawArrays(unsigned int mode, int first, int count) {
    bld_cnt_draw++;
    if (real_glDrawArrays) real_glDrawArrays(mode, first, count);
}

void glDrawElements(unsigned int mode, int count, unsigned int type, const void* indices) {
    bld_cnt_draw++;
    if (real_glDrawElements) real_glDrawElements(mode, count, type, indices);
}

void glDrawRangeElements(unsigned int mode, unsigned int start, unsigned int end, int count, unsigned int type, const void* indices) {
    bld_cnt_draw++;
    if (real_glDrawRangeElements) real_glDrawRangeElements(mode, start, end, count, type, indices);
}

void glCompileShader(unsigned int shader) {
    bld_cnt_shader++;
    if (real_glCompileShader) real_glCompileShader(shader);
}

void glLinkProgram(unsigned int program) {
    bld_cnt_link++;
    if (real_glLinkProgram) real_glLinkProgram(program);
}

void glTexImage2D(unsigned int target, int level, int internalformat, int width, int height, int border, unsigned int format, unsigned int type, const void* data) {
    bld_cnt_tex++;
    if (real_glTexImage2D) real_glTexImage2D(target, level, internalformat, width, height, border, format, type, data);
}

void glTexParameterf(unsigned int target, unsigned int pname, float param) {
    if (pname == 0x84FEu /* GL_TEXTURE_MAX_ANISOTROPY_EXT */ && param > 1.0f) {
        param = 1.0f;
    }
    if (real_glTexParameterf) real_glTexParameterf(target, pname, param);
}

void glTexParameteri(unsigned int target, unsigned int pname, int param) {
    /* Mali-G52 fillrate boost: downgrade trilinear (GL_LINEAR_MIPMAP_LINEAR) -> GL_LINEAR_MIPMAP_NEAREST */
    if (pname == 0x2801u /* GL_TEXTURE_MIN_FILTER */ && param == 0x2703) {
        param = 0x2701;
    }
    if (real_glTexParameteri) real_glTexParameteri(target, pname, param);
}

void glBindFramebuffer(unsigned int target, unsigned int framebuffer) {
    if (target == 0x8D40u /* GL_FRAMEBUFFER */) {
        bld_cur_draw_fbo = framebuffer;
        bld_cur_read_fbo = framebuffer;
    } else if (target == 0x8CA9u /* GL_DRAW_FRAMEBUFFER */) {
        bld_cur_draw_fbo = framebuffer;
    } else if (target == 0x8CA8u /* GL_READ_FRAMEBUFFER */) {
        bld_cur_read_fbo = framebuffer;
    }
    if (bld_glBindFramebuffer) bld_glBindFramebuffer(target, framebuffer);
}

void glBindFramebufferEXT(unsigned int target, unsigned int framebuffer) {
    glBindFramebuffer(target, framebuffer);
}

void glFinish(void) {
    /* Non-blocking flush prevents guest mid-frame MESA_GLTHREAD + virpipe stalls */
    if (bld_glFlush) bld_glFlush();
}

void glEnable(unsigned int cap) {
    /* Skip heavy MSAA & smooth rasterization on Mali-G52 */
    if (cap == 0x809Du /* GL_MULTISAMPLE */ || cap == 0x0B20u /* GL_LINE_SMOOTH */ || cap == 0x0B41u /* GL_POLYGON_SMOOTH */) {
        return;
    }
    if (real_glEnable) real_glEnable(cap);
}

unsigned int glGetError(void) {
    bld_cnt_err++;
    /* Fast-path: MESA_NO_ERROR=1 is active; skip synchronous glthread error query! */
    return 0u;
}

void* glMapBuffer(unsigned int target, unsigned int access) {
    bld_cnt_map++;
    return bld_glMapBuffer ? bld_glMapBuffer(target, access) : NULL;
}

void* glMapBufferARB(unsigned int target, unsigned int access) {
    return glMapBuffer(target, access);
}

void glGetQueryObjectuiv(unsigned int id, unsigned int pname, unsigned int* params) {
    bld_cnt_qry++;
    if (real_glGetQueryObjectuiv) real_glGetQueryObjectuiv(id, pname, params);
}

void glGetQueryObjectiv(unsigned int id, unsigned int pname, int* params) {
    bld_cnt_qry++;
    if (real_glGetQueryObjectiv) real_glGetQueryObjectiv(id, pname, params);
}

/* GLX compatibility stubs for SDL2 & Box32 */
void* glXGetProcAddressARB(const unsigned char* procName) {
    if (!procName) return NULL;
    const char* name = (const char*)procName;
    if (strcmp(name, "glHint") == 0) return (void*)glHint;
    if (strcmp(name, "glGetString") == 0) return (void*)glGetString;
    if (strcmp(name, "glGetStringi") == 0) return (void*)glGetStringi;
    if (strcmp(name, "glClear") == 0) return (void*)glClear;
    if (strcmp(name, "glDrawArrays") == 0) return (void*)glDrawArrays;
    if (strcmp(name, "glDrawElements") == 0) return (void*)glDrawElements;
    if (strcmp(name, "glDrawRangeElements") == 0) return (void*)glDrawRangeElements;
    if (strcmp(name, "glCompileShader") == 0) return (void*)glCompileShader;
    if (strcmp(name, "glLinkProgram") == 0) return (void*)glLinkProgram;
    if (strcmp(name, "glTexImage2D") == 0) return (void*)glTexImage2D;
    if (strcmp(name, "glTexParameteri") == 0) return (void*)glTexParameteri;
    if (strcmp(name, "glTexParameterf") == 0) return (void*)glTexParameterf;
    if (strcmp(name, "glBindFramebuffer") == 0) return (void*)glBindFramebuffer;
    if (strcmp(name, "glBindFramebufferEXT") == 0) return (void*)glBindFramebufferEXT;
    if (strcmp(name, "glFinish") == 0) return (void*)glFinish;
    if (strcmp(name, "glEnable") == 0) return (void*)glEnable;
    if (strcmp(name, "glGetError") == 0) return (void*)glGetError;
    if (strcmp(name, "glMapBuffer") == 0) return (void*)glMapBuffer;
    if (strcmp(name, "glMapBufferARB") == 0) return (void*)glMapBufferARB;
    if (strcmp(name, "glGetQueryObjectuiv") == 0) return (void*)glGetQueryObjectuiv;
    if (strcmp(name, "glGetQueryObjectiv") == 0) return (void*)glGetQueryObjectiv;
    bld_egl_ensure_init();
    if (bld_eglGetProcAddress) {
        void* p = bld_eglGetProcAddress(name);
        if (p) return p;
    }
    return dlsym(RTLD_DEFAULT, name);
}

void* glXGetProcAddress(const unsigned char* procName) {
    return glXGetProcAddressARB(procName);
}

const char* glXGetClientString(void* dpy, int name) {
    (void)dpy; (void)name;
    return (const char*)bld_to_32bit_str((const unsigned char*)"Mesa");
}

const char* glXQueryServerString(void* dpy, int screen, int name) {
    (void)dpy; (void)screen; (void)name;
    return (const char*)bld_to_32bit_str((const unsigned char*)"Mesa");
}

const char* glXQueryExtensionsString(void* dpy, int screen) {
    (void)dpy; (void)screen;
    return (const char*)bld_to_32bit_str((const unsigned char*)"GLX_ARB_get_proc_address GLX_EXT_swap_control");
}

int glXQueryVersion(void* dpy, int* maj, int* min) {
    (void)dpy;
    if (maj) *maj = 1;
    if (min) *min = 4;
    return 1;
}

int glXQueryExtension(void* dpy, int* errb, int* evb) {
    (void)dpy;
    if (errb) *errb = 0;
    if (evb) *evb = 0;
    return 1;
}

void* glXGetCurrentContext(void) { return bld_egl_ready ? (void*)(uintptr_t)0x1u : NULL; }
unsigned long glXGetCurrentDrawable(void) { return bld_egl_ready ? 1ul : 0ul; }
void* glXGetCurrentDisplay(void) { return NULL; }
int glXMakeCurrent(void* dpy, unsigned long drawable, void* ctx) { (void)dpy; (void)drawable; (void)ctx; return 1; }
void glXSwapBuffers(void* dpy, unsigned long drawable) { (void)dpy; (void)drawable; bld_egl_swap_and_send(); }
void glXSwapIntervalEXT(void* dpy, unsigned long drawable, int interval) { (void)dpy; (void)drawable; (void)interval; }
int glXSwapIntervalMESA(unsigned int interval) { (void)interval; return 0; }
int glXSwapIntervalSGI(int interval) { (void)interval; return 0; }
'''

with open(os.path.join(out_dir, "mesa_gl_bridge.c"), "w", encoding="utf-8", newline="\n") as f:
    f.write(c_src)

print(f"Generated mesa_gl_bridge.c + mesa_gl_trampolines.S ({len(GL_SYMS)} GL trampolines)")
PYEOF

aarch64-linux-gnu-gcc -O2 -shared -fPIC \
  -Wl,-soname,libGL.so.1 \
  "$WORK_DIR/native-gl/mesa_gl_bridge.c" \
  "$WORK_DIR/native-gl/mesa_gl_trampolines.S" \
  -ldl -lpthread \
  -o "$OUT_DIR/libGL.so.1"
aarch64-linux-gnu-strip "$OUT_DIR/libGL.so.1" || true

# 2) GLU -> libGLU.so.1 (ARM64 glibc)
aarch64-linux-gnu-gcc -O2 -shared -fPIC \
  -Wl,-soname,libGLU.so.1 \
  "$ROOT_DIR/scripts/glu_shim.c" -lm \
  -o "$OUT_DIR/libGLU.so.1"
aarch64-linux-gnu-strip "$OUT_DIR/libGLU.so.1" || true

# 3) ALSA real-time PCM clock shim -> libasound.so.2 (ARM64 glibc, wrapped natively by Box32)
aarch64-linux-gnu-gcc -O2 -shared -fPIC \
  -Wl,-soname,libasound.so.2 \
  "$ROOT_DIR/scripts/asound_shim.c" \
  -o "$OUT_DIR/libasound.so.2"
aarch64-linux-gnu-strip "$OUT_DIR/libasound.so.2" || true

# 4) PulseAudio -> Android AudioTrack TCP bridge -> libpulse.so.0 (ARM64 glibc, wrapped natively by Box32)
aarch64-linux-gnu-gcc -O3 -shared -fPIC \
  -Wl,-soname,libpulse.so.0 \
  "$ROOT_DIR/scripts/pulse_shim.c" -lpthread -lm \
  -o "$OUT_DIR/libpulse.so.0"
aarch64-linux-gnu-strip "$OUT_DIR/libpulse.so.0" || true

ls -lh "$OUT_DIR"
