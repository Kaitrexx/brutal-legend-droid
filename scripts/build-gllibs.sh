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

# Patch gl4es/src/gl + gl4es/src/glx with:
# - ARM64 native Mesa EGL Pbuffer + BLD_GPU_SOCK frame sender (glFinish + glReadPixels BEFORE eglSwapBuffers!)
# - Multi-threaded EGL context release (BLD_HINT_RELEASE_CONTEXT)
# - Low-32-bit string pool for glGetString*, glXGetClientString, glXQueryServerString, glXQueryExtensionsString
# - 5-second [bld-stat] heartbeat + stall thread/fd inspector
python3 - "$WORK_DIR/gl4es/src" << 'PYEOF'
import glob, os, re, sys

src_root = sys.argv[1]
gl_dir = os.path.join(src_root, "gl")
glx_dir = os.path.join(src_root, "glx")
hint_path = os.path.join(gl_dir, "hint.c")
with open(hint_path, "r", encoding="utf-8") as f:
    src = f.read()

if "BLD_HINT_INIT_CONTEXT" not in src:
    bridge = r'''
#include <dirent.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>

#define BLD_HINT_INIT_CONTEXT    0xB1D00001u
#define BLD_HINT_SWAP_BUFFERS    0xB1D00002u
#define BLD_HINT_RELEASE_CONTEXT 0xB1D00003u

extern void initialize_gl4es(void);
extern void APIENTRY_GL4ES gl4es_glFlush(void);
extern void APIENTRY_GL4ES gl4es_glFinish(void);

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
typedef void (*pfn_glReadPixels)(int, int, int, int, unsigned int, unsigned int, void*);
typedef void (*pfn_glFinish)(void);
typedef void (*pfn_glFlush)(void);
typedef const unsigned char* (*pfn_glGetString)(unsigned int);
typedef void (*pfn_glBindFramebuffer)(unsigned int, unsigned int);
typedef void (*pfn_glGetIntegerv)(unsigned int, int*);
typedef unsigned int (*pfn_glGetError)(void);

static int bld_egl_ready = 0;
static int bld_egl_in_progress = 0;
static void* bld_egl_dpy = NULL;
static void* bld_egl_cfg = NULL;
static void* bld_egl_surf = NULL;
static void* bld_egl_ctx = NULL;
static int bld_w = 1280;
static int bld_h = 720;
static pfn_eglCreatePbufferSurface bld_eglCreatePbufferSurface = NULL;
static pfn_eglDestroySurface bld_eglDestroySurface = NULL;
static pfn_eglMakeCurrent bld_eglMakeCurrent = NULL;
static pfn_eglSwapBuffers bld_eglSwapBuffers = NULL;
static pfn_glReadPixels bld_glReadPixels = NULL;
static pfn_glFinish bld_glFinish = NULL;
static pfn_glFlush bld_glFlush = NULL;
static pfn_glBindFramebuffer bld_glBindFramebuffer = NULL;
static pfn_glGetIntegerv bld_glGetIntegerv = NULL;
static pfn_glGetError bld_glGetError = NULL;
static int bld_sock_fd = -1;
static uint8_t* bld_frame_buf = NULL;
static size_t bld_frame_cap = 0;
static int bld_frames_sent = 0;

volatile unsigned long bld_cnt_clear = 0;
volatile unsigned long bld_cnt_draw = 0;
volatile unsigned long bld_cnt_shader = 0;
volatile unsigned long bld_cnt_link = 0;
volatile unsigned long bld_cnt_tex = 0;
static int bld_stat_started = 0;

static void bld_dump_stall_info(void) {
    fprintf(stderr, "[bld-stall] === THREADS (/proc/self/task) ===\n");
    DIR* d = opendir("/proc/self/task");
    if (d) {
        struct dirent* de;
        while ((de = readdir(d)) != NULL) {
            if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
            char p_stat[128], p_wchan[128], buf[256], wchan[128];
            snprintf(p_stat, sizeof(p_stat), "/proc/self/task/%s/stat", de->d_name);
            snprintf(p_wchan, sizeof(p_wchan), "/proc/self/task/%s/wchan", de->d_name);
            buf[0] = 0; wchan[0] = 0;
            FILE* f = fopen(p_stat, "r");
            if (f) { if (fgets(buf, sizeof(buf), f)) {} fclose(f); }
            f = fopen(p_wchan, "r");
            if (f) { if (fgets(wchan, sizeof(wchan), f)) {} fclose(f); }
            char* rp = strrchr(buf, ')');
            char state = '?';
            unsigned long utime = 0, stime = 0;
            if (rp) {
                char st_ch = '?';
                unsigned long dummy = 0;
                sscanf(rp + 2, "%c %lu %lu %lu %lu %lu %lu %lu %lu %lu %lu %lu %lu",
                       &st_ch, &dummy, &dummy, &dummy, &dummy, &dummy, &dummy,
                       &dummy, &dummy, &dummy, &dummy, &utime, &stime);
                state = st_ch;
            }
            fprintf(stderr, "[bld-stall] tid=%s state=%c utime=%lu stime=%lu wchan=%s\n",
                    de->d_name, state, utime, stime, wchan[0] ? wchan : "?");
        }
        closedir(d);
    }
    fprintf(stderr, "[bld-stall] === OPEN FDS (/proc/self/fd) ===\n");
    d = opendir("/proc/self/fd");
    if (d) {
        struct dirent* de;
        while ((de = readdir(d)) != NULL) {
            if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
            char p_fd[128], target[256];
            snprintf(p_fd, sizeof(p_fd), "/proc/self/fd/%s", de->d_name);
            ssize_t n = readlink(p_fd, target, sizeof(target) - 1);
            if (n > 0) {
                target[n] = 0;
                fprintf(stderr, "[bld-stall] fd=%s -> %s\n", de->d_name, target);
            }
        }
        closedir(d);
    }
    fflush(stderr);
}

static void* bld_stat_thread(void* arg) {
    (void)arg;
    time_t t0 = time(NULL);
    unsigned long prev_sig = 0;
    int stall_ticks = 0;
    int dumped = 0;
    while (1) {
        sleep(5);
        int dt = (int)(time(NULL) - t0);
        unsigned long cur_sig = bld_cnt_clear + bld_cnt_draw + bld_cnt_shader + bld_cnt_link + bld_cnt_tex + (unsigned long)bld_frames_sent;
        fprintf(stderr, "[bld-stat] +%ds | clear=%lu draw=%lu shader=%lu link=%lu tex=%lu swap=%d\n",
                dt, bld_cnt_clear, bld_cnt_draw, bld_cnt_shader, bld_cnt_link, bld_cnt_tex, bld_frames_sent);
        fflush(stderr);
        if (bld_cnt_tex >= 100 && cur_sig == prev_sig) {
            stall_ticks++;
            if (stall_ticks == 3 && !dumped) {
                dumped = 1;
                bld_dump_stall_info();
            } else if (stall_ticks == 6) {
                bld_dump_stall_info();
            }
        } else {
            stall_ticks = 0;
        }
        prev_sig = cur_sig;
    }
    return NULL;
}

/* Low-32-bit string pool for Box32: libGL.so.1 .bss is mapped < 4GB, with low-mmap fallback */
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

const unsigned char* bld_to_32bit_str(const unsigned char* s) {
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

        const char* td = getenv("TMPDIR");
        if (td && td[0]) {
            char cdir[256];
            snprintf(cdir, sizeof(cdir), "%s/mesa_shader_cache", td);
            mkdir(cdir, 0777);
            setenv("MESA_SHADER_CACHE_DIR", cdir, 0);
            setenv("MESA_SHADER_CACHE_DISABLE", "false", 0);
        }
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
        bld_eglCreatePbufferSurface = (pfn_eglCreatePbufferSurface)dlsym(h_egl, "eglCreatePbufferSurface");
        bld_eglDestroySurface = (pfn_eglDestroySurface)dlsym(h_egl, "eglDestroySurface");
        pfn_eglCreateContext f_ctx = (pfn_eglCreateContext)dlsym(h_egl, "eglCreateContext");
        pfn_eglGetError f_err = (pfn_eglGetError)dlsym(h_egl, "eglGetError");
        bld_eglMakeCurrent = (pfn_eglMakeCurrent)dlsym(h_egl, "eglMakeCurrent");
        bld_eglSwapBuffers = (pfn_eglSwapBuffers)dlsym(h_egl, "eglSwapBuffers");
        bld_glReadPixels = (pfn_glReadPixels)dlsym(h_gles, "glReadPixels");
        bld_glFinish = (pfn_glFinish)dlsym(h_gles, "glFinish");
        bld_glFlush = (pfn_glFlush)dlsym(h_gles, "glFlush");
        bld_glBindFramebuffer = (pfn_glBindFramebuffer)dlsym(h_gles, "glBindFramebuffer");
        bld_glGetIntegerv = (pfn_glGetIntegerv)dlsym(h_gles, "glGetIntegerv");
        bld_glGetError = (pfn_glGetError)dlsym(h_gles, "glGetError");
        pfn_glGetString f_getStr = (pfn_glGetString)dlsym(h_gles, "glGetString");

        if (!f_getDisplay || !f_init || !f_bindAPI || !f_choose || !bld_eglCreatePbufferSurface || !f_ctx || !bld_eglMakeCurrent) {
            fprintf(stderr, "[bld-egl] Missing core EGL symbols!\n");
            fflush(stderr);
            bld_egl_in_progress = 0;
            return;
        }

        /* Run GL4ES hardware probe FIRST: GetHardwareExtensions() calls eglTerminate()
           on EGL_DEFAULT_DISPLAY, which would destroy our Pbuffer/context if created earlier! */
        setvbuf(stdout, NULL, _IONBF, 0);
        setenv("LIBGL_GLES", "libGLESv2.so.2", 0);
        setenv("LIBGL_EGL", "libEGL.so.1", 0);
        setenv("LIBGL_ES", "2", 0);
        setenv("LIBGL_GL", "21", 0);
        setenv("LIBGL_NPOT", "2", 0);
        setenv("LIBGL_FBO", "1", 0);
        setenv("LIBGL_BLITSWAP", "0", 0);
        setenv("LIBGL_LOGSHADERERROR", "1", 0);
        initialize_gl4es();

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
        int num_cfg = 0;
        if (!f_choose(bld_egl_dpy, cfg_attrs, &bld_egl_cfg, 1, &num_cfg) || num_cfg < 1) {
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
        bld_egl_surf = bld_eglCreatePbufferSurface(bld_egl_dpy, bld_egl_cfg, pbuf_attrs);
        const int ctx_attrs[] = {
            0x3098, 2, /* EGL_CONTEXT_CLIENT_VERSION, 2 */
            0x3038
        };
        bld_egl_ctx = f_ctx(bld_egl_dpy, bld_egl_cfg, NULL, ctx_attrs);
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
            fprintf(stderr, "[bld-egl] Resized Pbuffer to %dx%d\n", bld_w, bld_h);
            fflush(stderr);
            return;
        }
    }

    if (bld_eglMakeCurrent && bld_egl_dpy && bld_egl_surf && bld_egl_ctx) {
        if (!bld_eglMakeCurrent(bld_egl_dpy, bld_egl_surf, bld_egl_surf, bld_egl_ctx)) {
            fprintf(stderr, "[bld-egl] re-bind eglMakeCurrent FAILED!\n");
            fflush(stderr);
        }
    }
}

static void bld_egl_release_ctx(void) {
    if (bld_eglMakeCurrent && bld_egl_dpy) {
        bld_eglMakeCurrent(bld_egl_dpy, NULL, NULL, NULL);
    }
}

void bld_egl_ensure_init(void) {
    if (!bld_egl_ready && !bld_egl_in_progress) {
        bld_egl_init_and_bind((1280u << 16) | 720u);
    }
}

static volatile int bld_last_nonzero_fbo = 0;
static volatile int bld_trace_count = 0;

void bld_trace_event(const char* tag) {
    if (!bld_egl_ready || !bld_glGetIntegerv) return;
    int fbo = 0;
    if (tag[0] == 'D') { /* DrawArrays / DrawElements / DrawRangeElements */
        bld_glGetIntegerv(0x8CA6u, &fbo);
        if (fbo != 0) bld_last_nonzero_fbo = fbo;
    }
    if (bld_frames_sent != 4 && bld_frames_sent != 5) return;
    if (bld_trace_count >= 45) return;
    int prog = 0, vp[4] = {0, 0, 0, 0}, sc = 0, blend = 0;
    if (tag[0] != 'D') bld_glGetIntegerv(0x8CA6u, &fbo);
    bld_glGetIntegerv(0x8B8Du, &prog);  /* GL_CURRENT_PROGRAM */
    bld_glGetIntegerv(0x0BA2u, vp);     /* GL_VIEWPORT */
    bld_glGetIntegerv(0x0C11u, &sc);    /* GL_SCISSOR_TEST */
    bld_glGetIntegerv(0x0BE2u, &blend); /* GL_BLEND */
    unsigned int err = bld_glGetError ? bld_glGetError() : 0;
    int idx = ++bld_trace_count;
    fprintf(stderr, "[bld-xray #%d F%d] %s | fbo=%d prog=%d vp=(%d,%d,%d,%d) sc=%d blend=%d err=0x%x\n",
            idx, bld_frames_sent + 1, tag, fbo, prog, vp[0], vp[1], vp[2], vp[3], sc, blend, err);
    fflush(stderr);
}

static void bld_egl_swap_and_send(void) {
    if (!bld_egl_ready || !bld_glReadPixels) return;

    gl4es_glFinish();
    if (bld_glFinish) bld_glFinish();
    else if (bld_glFlush) bld_glFlush();

    size_t bytes = (size_t)bld_w * (size_t)bld_h * 4u;
    if (bytes > bld_frame_cap) {
        free(bld_frame_buf);
        bld_frame_buf = (uint8_t*)malloc(bytes);
        bld_frame_cap = bld_frame_buf ? bytes : 0;
    }

    int cur_fbo = 0;
    int src_fbo = 0;
    unsigned int gl_err = 0;
    size_t non_black = 0;
    uint8_t mr = 0, mg = 0, mb = 0, ma = 0;
    size_t px_count = (size_t)bld_w * (size_t)bld_h;

    if (bld_frame_buf) {
        if (bld_glGetIntegerv) bld_glGetIntegerv(0x8CA6u, &cur_fbo);
        if (cur_fbo != 0 && bld_glBindFramebuffer) {
            bld_glBindFramebuffer(0x8D40u, 0u);
        }
        bld_glReadPixels(0, 0, bld_w, bld_h, 0x1908u, 0x1401u, bld_frame_buf);
        if (bld_glGetError) gl_err = bld_glGetError();

        for (size_t i = 0; i < px_count; i += 16) {
            const uint8_t* p = bld_frame_buf + i * 4u;
            if (p[0] > mr) mr = p[0];
            if (p[1] > mg) mg = p[1];
            if (p[2] > mb) mb = p[2];
            if (p[3] > ma) ma = p[3];
            if (p[0] > 4 || p[1] > 4 || p[2] > 4) non_black++;
        }

        /* Fallback: if GL4ES BlitFBO left default FBO#0 black while game rendered into FBO#N, read FBO#N directly! */
        if (non_black == 0 && bld_last_nonzero_fbo != 0 && bld_glBindFramebuffer) {
            bld_glBindFramebuffer(0x8D40u, (unsigned int)bld_last_nonzero_fbo);
            bld_glReadPixels(0, 0, bld_w, bld_h, 0x1908u, 0x1401u, bld_frame_buf);
            unsigned int ferr = bld_glGetError ? bld_glGetError() : 0;
            if (ferr == 0) {
                src_fbo = bld_last_nonzero_fbo;
                mr = mg = mb = ma = 0;
                for (size_t i = 0; i < px_count; i += 16) {
                    const uint8_t* p = bld_frame_buf + i * 4u;
                    if (p[0] > mr) mr = p[0];
                    if (p[1] > mg) mg = p[1];
                    if (p[2] > mb) mb = p[2];
                    if (p[3] > ma) ma = p[3];
                    if (p[0] > 4 || p[1] > 4 || p[2] > 4) non_black++;
                }
            }
        }

        if (bld_glBindFramebuffer) {
            bld_glBindFramebuffer(0x8D40u, (unsigned int)cur_fbo);
        }
    }

    if (bld_eglSwapBuffers) bld_eglSwapBuffers(bld_egl_dpy, bld_egl_surf);

    if (!bld_frame_buf) return;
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
    bld_frames_sent++;
    if (bld_frames_sent == 1 || bld_frames_sent == 2 || bld_frames_sent == 5 || (bld_frames_sent % 10 == 0)) {
        fprintf(stderr, "[bld-egl] Frame #%d (%dx%d) srcFBO=%d nonBlk=%zu px0=(%u,%u,%u,%u) max=(%u,%u,%u,%u) err=0x%x\n",
                bld_frames_sent, bld_w, bld_h, src_fbo, non_black,
                bld_frame_buf[0], bld_frame_buf[1], bld_frame_buf[2], bld_frame_buf[3],
                mr, mg, mb, ma, gl_err);
        fflush(stderr);
    }
}
'''

    m = re.search(r'(void\s+APIENTRY_GL4ES\s+gl4es_glHint\s*\([^)]*\)\s*\{)', src)
    assert m, "gl4es_glHint signature not found in hint.c!"
    intercept = (
        "\n    if (pname == BLD_HINT_INIT_CONTEXT) { bld_egl_init_and_bind(mode); return; }\n"
        "    if (pname == BLD_HINT_SWAP_BUFFERS) { bld_egl_swap_and_send(); return; }\n"
        "    if (pname == BLD_HINT_RELEASE_CONTEXT) { bld_egl_release_ctx(); return; }\n"
    )
    src = src[:m.start()] + bridge + "\n" + m.group(1) + intercept + src[m.end():]
    with open(hint_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print("Patched gl4es/src/gl/hint.c cleanly!")

# Helper to wrap any string-returning GL or GLX function with bld_to_32bit_str()
def wrap_str_func(cs, ret_type_re, func_name, call_ensure_init=False):
    pat = re.compile(
        r'((' + ret_type_re + r')\s*(?:APIENTRY_GL4ES\s+)?)' + re.escape(func_name) + r'(\s*\([^)]*\)\s*\{)'
    )
    m = pat.search(cs)
    if not m or (func_name + "_impl") in cs:
        return cs, False
    full_ret = m.group(1)
    base_ret = m.group(2).strip()
    sig = m.group(3)
    params_str = sig[sig.find("(")+1:sig.rfind(")")]
    arg_names = []
    for p in params_str.split(","):
        p = p.strip()
        if not p or p == "void":
            continue
        arg_names.append(p.split()[-1].lstrip("*"))
    args_call = ", ".join(arg_names)
    init_line = "    bld_egl_ensure_init();\n" if call_ensure_init else ""
    decl = (
        "extern void bld_egl_ensure_init(void);\n"
        "extern const unsigned char* bld_to_32bit_str(const unsigned char* s);\n"
        f"static {base_ret} {func_name}_impl({params_str});\n"
        f"{full_ret}{func_name}({params_str}) {{\n"
        f"{init_line}"
        f"    return ({base_ret})bld_to_32bit_str((const unsigned char*){func_name}_impl({args_call}));\n"
        "}\n"
        f"static {base_ret} {func_name}_impl{sig}"
    )
    cs = cs[:m.start()] + decl + cs[m.end():]
    return cs, True

patched_getstr = False
for cpath in sorted(glob.glob(os.path.join(gl_dir, "*.c"))):
    with open(cpath, "r", encoding="utf-8", errors="ignore") as f:
        cs = f.read()
    changed = False
    for fn in ("gl4es_glGetString", "gl4es_glGetStringi"):
        cs, ok = wrap_str_func(cs, r'const\s+GLubyte\s*\*', fn, call_ensure_init=True)
        if ok:
            print(f"Wrapped {fn} in {os.path.basename(cpath)}!")
            changed = True
            if fn == "gl4es_glGetString":
                patched_getstr = True
    if changed:
        with open(cpath, "w", encoding="utf-8", newline="\n") as f:
            f.write(cs)

assert patched_getstr, "gl4es_glGetString not found in gl4es/src/gl/*.c!"

glx_targets = (
    "gl4es_glXGetClientString", "glXGetClientString",
    "gl4es_glXQueryServerString", "glXQueryServerString",
    "gl4es_glXQueryExtensionsString", "glXQueryExtensionsString",
)
glx_wrapped = 0
for cpath in sorted(glob.glob(os.path.join(glx_dir, "*.c"))):
    with open(cpath, "r", encoding="utf-8", errors="ignore") as f:
        cs = f.read()
    changed = False
    for fn in glx_targets:
        cs, ok = wrap_str_func(cs, r'const\s+char\s*\*', fn, call_ensure_init=False)
        if ok:
            print(f"Wrapped {fn} in glx/{os.path.basename(cpath)}!")
            changed = True
            glx_wrapped += 1
    if changed:
        with open(cpath, "w", encoding="utf-8", newline="\n") as f:
            f.write(cs)
print(f"Total GLX string functions wrapped: {glx_wrapped}")

stat_hooks = {
    "gl4es_glClear": ("bld_cnt_clear", "Clear"),
    "gl4es_glDrawElements": ("bld_cnt_draw", "DrawElements"),
    "gl4es_glDrawArrays": ("bld_cnt_draw", "DrawArrays"),
    "gl4es_glDrawRangeElements": ("bld_cnt_draw", "DrawRangeElements"),
    "gl4es_glCompileShader": ("bld_cnt_shader", None),
    "gl4es_glLinkProgram": ("bld_cnt_link", None),
    "gl4es_glTexImage2D": ("bld_cnt_tex", None),
    "gl4es_glBlitFramebuffer": (None, "BlitFBO"),
}
hooked = set()
for cpath in sorted(glob.glob(os.path.join(gl_dir, "*.c"))):
    with open(cpath, "r", encoding="utf-8", errors="ignore") as f:
        cs = f.read()
    changed = False
    for fn, (var, trace_tag) in stat_hooks.items():
        if fn in hooked:
            continue
        m = re.search(r'(void\s+(?:APIENTRY_GL4ES\s+)?' + re.escape(fn) + r'\s*\([^)]*\)\s*\{)', cs)
        if m:
            decls = ""
            body = ""
            if var and var not in cs[m.start():m.end()+80]:
                decls += f"extern volatile unsigned long {var};\n"
                body += f"\n    {var}++;"
            if trace_tag and "bld_trace_event" not in cs[m.start():m.end()+120]:
                decls += "extern void bld_trace_event(const char* tag);\n"
                body += f'\n    bld_trace_event("{trace_tag}");'
            if body:
                cs = cs[:m.start()] + decls + m.group(1) + body + "\n" + cs[m.end():]
                hooked.add(fn)
                changed = True
                print(f"Hooked {fn} -> var={var} trace={trace_tag} in {os.path.basename(cpath)}")
    if changed:
        with open(cpath, "w", encoding="utf-8", newline="\n") as f:
            f.write(cs)
print(f"Total stat hooks installed: {len(hooked)}")

PYEOF

mkdir -p "$WORK_DIR/gl4es-build"
cd "$WORK_DIR/gl4es-build"

cmake "$WORK_DIR/gl4es" \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
  -DCMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
  -DNOX11=ON \
  -DNOEGL=OFF \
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

# 3) ALSA real-time PCM clock shim -> libasound.so.2 (ARM64 glibc, wrapped natively by Box32)
aarch64-linux-gnu-gcc -O2 -shared -fPIC \
  -Wl,-soname,libasound.so.2 \
  "$ROOT_DIR/scripts/asound_shim.c" \
  -o "$OUT_DIR/libasound.so.2"
aarch64-linux-gnu-strip "$OUT_DIR/libasound.so.2" || true

ls -lh "$OUT_DIR"
