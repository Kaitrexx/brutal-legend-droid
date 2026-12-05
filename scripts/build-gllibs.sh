#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.gllibs-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/gllibs"

rm -rf "$OUT_DIR" "$WORK_DIR/gl4es-build"
mkdir -p "$WORK_DIR" "$OUT_DIR"

# 1) GL4ES -> libGL.so.1 (ARM64 glibc, NOX11 + NOEGL + GLX_STUBS + BLD EGL/IPC bridge)
if [ ! -d "$WORK_DIR/gl4es/.git" ]; then
  git clone --depth 1 https://github.com/ptitSeb/gl4es.git "$WORK_DIR/gl4es"
fi

# Patch gl4es/src/gl/hint.c + gl4es_glGetString with ARM64 native Mesa EGL Pbuffer + BLD_GPU_SOCK frame sender
python3 - "$WORK_DIR/gl4es/src/gl" << 'PYEOF'
import glob, os, re, sys

gl_dir = sys.argv[1]
hint_path = os.path.join(gl_dir, "hint.c")
with open(hint_path, "r", encoding="utf-8") as f:
    src = f.read()

if "BLD_HINT_INIT_CONTEXT" not in src:
    bridge = r'''
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>

#define BLD_HINT_INIT_CONTEXT 0xB1D00001u
#define BLD_HINT_SWAP_BUFFERS 0xB1D00002u

extern void initialize_gl4es(void);
extern void APIENTRY_GL4ES gl4es_glFlush(void);

typedef void* (*pfn_eglGetDisplay)(void*);
typedef unsigned int (*pfn_eglInitialize)(void*, int*, int*);
typedef unsigned int (*pfn_eglBindAPI)(unsigned int);
typedef unsigned int (*pfn_eglChooseConfig)(void*, const int*, void**, int, int*);
typedef void* (*pfn_eglCreatePbufferSurface)(void*, void*, const int*);
typedef void* (*pfn_eglCreateContext)(void*, void*, void*, const int*);
typedef unsigned int (*pfn_eglMakeCurrent)(void*, void*, void*, void*);
typedef unsigned int (*pfn_eglSwapBuffers)(void*, void*);
typedef int (*pfn_eglGetError)(void);
typedef void (*pfn_glReadPixels)(int, int, int, int, unsigned int, unsigned int, void*);
typedef void (*pfn_glFlush)(void);
typedef const unsigned char* (*pfn_glGetString)(unsigned int);

static int bld_egl_ready = 0;
static int bld_egl_in_progress = 0;
static void* bld_egl_dpy = NULL;
static void* bld_egl_surf = NULL;
static void* bld_egl_ctx = NULL;
static int bld_w = 1280;
static int bld_h = 720;
static pfn_eglMakeCurrent bld_eglMakeCurrent = NULL;
static pfn_eglSwapBuffers bld_eglSwapBuffers = NULL;
static pfn_glReadPixels bld_glReadPixels = NULL;
static pfn_glFlush bld_glFlush = NULL;
static int bld_sock_fd = -1;
static uint8_t* bld_frame_buf = NULL;
static size_t bld_frame_cap = 0;
static int bld_frames_sent = 0;

static void bld_egl_init_and_bind(unsigned int mode) {
    int req_w = (int)((mode >> 16) & 0xFFFFu);
    int req_h = (int)(mode & 0xFFFFu);
    if (req_w >= 160 && req_w <= 4096 && req_h >= 120 && req_h <= 4096) {
        bld_w = req_w;
        bld_h = req_h;
    }

    if (!bld_egl_ready) {
        if (bld_egl_in_progress) return;
        bld_egl_in_progress = 1;

        void* h_egl = dlopen("libEGL.so.1", RTLD_NOW | RTLD_GLOBAL);
        if (!h_egl) {
            fprintf(stderr, "[bld-egl] dlopen(libEGL.so.1) failed: %s\n", dlerror());
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }
        void* h_gles = dlopen("libGLESv2.so.2", RTLD_NOW | RTLD_GLOBAL);
        if (!h_gles) {
            fprintf(stderr, "[bld-egl] dlopen(libGLESv2.so.2) failed: %s\n", dlerror());
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        pfn_eglGetDisplay f_getDisplay = (pfn_eglGetDisplay)dlsym(h_egl, "eglGetDisplay");
        pfn_eglInitialize f_init = (pfn_eglInitialize)dlsym(h_egl, "eglInitialize");
        pfn_eglBindAPI f_bindAPI = (pfn_eglBindAPI)dlsym(h_egl, "eglBindAPI");
        pfn_eglChooseConfig f_choose = (pfn_eglChooseConfig)dlsym(h_egl, "eglChooseConfig");
        pfn_eglCreatePbufferSurface f_pbuf = (pfn_eglCreatePbufferSurface)dlsym(h_egl, "eglCreatePbufferSurface");
        pfn_eglCreateContext f_ctx = (pfn_eglCreateContext)dlsym(h_egl, "eglCreateContext");
        pfn_eglGetError f_err = (pfn_eglGetError)dlsym(h_egl, "eglGetError");
        bld_eglMakeCurrent = (pfn_eglMakeCurrent)dlsym(h_egl, "eglMakeCurrent");
        bld_eglSwapBuffers = (pfn_eglSwapBuffers)dlsym(h_egl, "eglSwapBuffers");
        bld_glReadPixels = (pfn_glReadPixels)dlsym(h_gles, "glReadPixels");
        bld_glFlush = (pfn_glFlush)dlsym(h_gles, "glFlush");
        pfn_glGetString f_getStr = (pfn_glGetString)dlsym(h_gles, "glGetString");

        if (!f_getDisplay || !f_init || !f_bindAPI || !f_choose || !f_pbuf || !f_ctx || !bld_eglMakeCurrent) {
            fprintf(stderr, "[bld-egl] Missing core EGL symbols!\n");
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        bld_egl_dpy = f_getDisplay(NULL);
        int maj = 0, min = 0;
        if (!bld_egl_dpy || !f_init(bld_egl_dpy, &maj, &min)) {
            fprintf(stderr, "[bld-egl] eglInitialize failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }
        f_bindAPI(0x30A0u); /* EGL_OPENGL_ES_API */

        const int cfg_attrs[] = {
            0x3033, 0x0001, /* EGL_SURFACE_TYPE, EGL_PBUFFER_BIT */
            0x3040, 0x0004, /* EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT */
            0x3024, 8,      /* EGL_RED_SIZE */
            0x3023, 8,      /* EGL_GREEN_SIZE */
            0x3022, 8,      /* EGL_BLUE_SIZE */
            0x3021, 8,      /* EGL_ALPHA_SIZE */
            0x3025, 24,     /* EGL_DEPTH_SIZE */
            0x3038          /* EGL_NONE */
        };
        void* cfg = NULL;
        int num_cfg = 0;
        if (!f_choose(bld_egl_dpy, cfg_attrs, &cfg, 1, &num_cfg) || num_cfg < 1) {
            fprintf(stderr, "[bld-egl] eglChooseConfig failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        const int pbuf_attrs[] = {
            0x3057, bld_w, /* EGL_WIDTH */
            0x3056, bld_h, /* EGL_HEIGHT */
            0x3038         /* EGL_NONE */
        };
        bld_egl_surf = f_pbuf(bld_egl_dpy, cfg, pbuf_attrs);
        const int ctx_attrs[] = {
            0x3098, 2, /* EGL_CONTEXT_CLIENT_VERSION, 2 */
            0x3038
        };
        bld_egl_ctx = f_ctx(bld_egl_dpy, cfg, NULL, ctx_attrs);
        if (!bld_egl_surf || !bld_egl_ctx) {
            fprintf(stderr, "[bld-egl] surface/context creation failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        if (!bld_eglMakeCurrent(bld_egl_dpy, bld_egl_surf, bld_egl_surf, bld_egl_ctx)) {
            fprintf(stderr, "[bld-egl] eglMakeCurrent failed (err=0x%x)\n", f_err ? f_err() : 0);
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        const char* ver = f_getStr ? (const char*)f_getStr(0x1F02u) : "?";
        const char* ren = f_getStr ? (const char*)f_getStr(0x1F01u) : "?";
        fprintf(stderr, "[bld-egl] READY: EGL %d.%d | %dx%d | GLES=%s | RENDERER=%s\n",
                maj, min, bld_w, bld_h, ver ? ver : "?", ren ? ren : "?");
        fflush(stderr);

        setenv("LIBGL_GLES", "libGLESv2.so.2", 0);
        setenv("LIBGL_EGL", "libEGL.so.1", 0);
        initialize_gl4es();
        bld_egl_ready = 1;
        bld_egl_in_progress = 0;
        return;
    }

    if (bld_eglMakeCurrent && bld_egl_dpy && bld_egl_surf && bld_egl_ctx) {
        bld_eglMakeCurrent(bld_egl_dpy, bld_egl_surf, bld_egl_surf, bld_egl_ctx);
    }
}

void bld_egl_ensure_init(void) {
    if (!bld_egl_ready && !bld_egl_in_progress) {
        bld_egl_init_and_bind((1280u << 16) | 720u);
    }
}

static void bld_egl_swap_and_send(void) {
    if (!bld_egl_ready || !bld_glReadPixels) return;
    gl4es_glFlush();
    if (bld_glFlush) bld_glFlush();
    if (bld_eglSwapBuffers) bld_eglSwapBuffers(bld_egl_dpy, bld_egl_surf);

    const char* sock_path = getenv("BLD_GPU_SOCK");
    if (!sock_path || !sock_path[0]) return;

    if (bld_sock_fd < 0) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd >= 0) {
            struct sockaddr_un addr;
            memset(&addr, 0, sizeof(addr));
            addr.sun_family = AF_UNIX;
            strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
            if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) == 0) {
                bld_sock_fd = fd;
            } else {
                close(fd);
            }
        }
    }
    if (bld_sock_fd < 0) return;

    size_t bytes = (size_t)bld_w * (size_t)bld_h * 4u;
    if (bytes > bld_frame_cap) {
        free(bld_frame_buf);
        bld_frame_buf = (uint8_t*)malloc(bytes);
        bld_frame_cap = bld_frame_buf ? bytes : 0;
    }
    if (!bld_frame_buf) return;

    bld_glReadPixels(0, 0, bld_w, bld_h, 0x1908u, 0x1401u, bld_frame_buf);

    uint32_t hdr[2] = { (uint32_t)bld_w, (uint32_t)bld_h };
    if (send(bld_sock_fd, hdr, sizeof(hdr), MSG_NOSIGNAL) != (ssize_t)sizeof(hdr)) {
        close(bld_sock_fd); bld_sock_fd = -1; return;
    }
    size_t sent = 0;
    while (sent < bytes) {
        ssize_t n = send(bld_sock_fd, bld_frame_buf + sent, bytes - sent, MSG_NOSIGNAL);
        if (n <= 0) { close(bld_sock_fd); bld_sock_fd = -1; return; }
        sent += (size_t)n;
    }
    if (bld_frames_sent == 0) {
        fprintf(stderr, "[bld-egl] First frame sent to GameActivity (%dx%d)!\n", bld_w, bld_h);
        fflush(stderr);
    }
    bld_frames_sent++;
}
'''

    m = re.search(r'(void\s+APIENTRY_GL4ES\s+gl4es_glHint\s*\([^)]*\)\s*\{)', src)
    assert m, "gl4es_glHint signature not found in hint.c!"
    intercept = (
        "\n    if (pname == BLD_HINT_INIT_CONTEXT) { bld_egl_init_and_bind(mode); return; }\n"
        "    if (pname == BLD_HINT_SWAP_BUFFERS) { bld_egl_swap_and_send(); return; }\n"
    )
    src = src[:m.start()] + bridge + "\n" + m.group(1) + intercept + src[m.end():]
    with open(hint_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print("Patched gl4es/src/gl/hint.c with BLD EGL/IPC bridge cleanly!")

# Also guard gl4es_glGetString so glstate can never be NULL on early GL queries
patched_getstr = False
for cpath in sorted(glob.glob(os.path.join(gl_dir, "*.c"))):
    with open(cpath, "r", encoding="utf-8", errors="ignore") as f:
        cs = f.read()
    m = re.search(r'(const\s+GLubyte\s*\*\s*(?:APIENTRY_GL4ES\s+)?gl4es_glGetString\s*\([^)]*\)\s*\{)', cs)
    if m:
        if "bld_egl_ensure_init" not in cs:
            cs = cs[:m.start()] + "extern void bld_egl_ensure_init(void);\n" + m.group(1) + "\n    bld_egl_ensure_init();\n" + cs[m.end():]
            with open(cpath, "w", encoding="utf-8", newline="\n") as f:
                f.write(cs)
            print(f"Patched {os.path.basename(cpath)} with bld_egl_ensure_init()!")
        patched_getstr = True
        break
assert patched_getstr, "gl4es_glGetString not found in gl4es/src/gl/*.c!"
PYEOF

mkdir -p "$WORK_DIR/gl4es-build"
cd "$WORK_DIR/gl4es-build"

cmake "$WORK_DIR/gl4es" \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
  -DCMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
  -DNOX11=ON \
  -DNOEGL=ON \
  -DNO_INIT_CONSTRUCTOR=ON \
  -DGLX_STUBS=ON \
  -DCMAKE_C_FLAGS="-Wno-int-conversion -Wno-return-mismatch -Wno-incompatible-pointer-types" \
  -DCMAKE_BUILD_TYPE=Release

make -j"$(nproc)"

GL_SO="$(find "$WORK_DIR" -name 'libGL.so.1' | head -n 1)"
if [ -z "$GL_SO" ]; then
  echo "XETA: gl4es libGL.so tapilmadi!" >&2
  exit 1
fi
cp -fL "$GL_SO" "$OUT_DIR/libGL.so.1"
aarch64-linux-gnu-strip "$OUT_DIR/libGL.so.1" || true

# 2) GLU -> libGLU.so.1 (ARM64 glibc)
aarch64-linux-gnu-gcc -O2 -shared -fPIC \
  -Wl,-soname,libGLU.so.1 \
  "$ROOT_DIR/scripts/glu_shim.c" -lm \
  -o "$OUT_DIR/libGLU.so.1"
aarch64-linux-gnu-strip "$OUT_DIR/libGLU.so.1" || true

ls -lh "$OUT_DIR"
