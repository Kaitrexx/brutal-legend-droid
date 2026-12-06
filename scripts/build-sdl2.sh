#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.sdl2-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/sdl2"

rm -rf "$OUT_DIR" "$WORK_DIR/build"
mkdir -p "$WORK_DIR" "$OUT_DIR"

if [ ! -d "$WORK_DIR/SDL/.git" ]; then
  git clone --depth 1 --branch release-2.30.10 https://github.com/libsdl-org/SDL.git "$WORK_DIR/SDL"
fi

python3 - "$WORK_DIR/SDL/src/video/offscreen" << 'PYEOF'
import os, re, sys

off_dir = sys.argv[1]

# 1. SDL_offscreenopengles.c -> libGL.so.1 bridge
gles_c = os.path.join(off_dir, "SDL_offscreenopengles.c")
with open(gles_c, "w", encoding="utf-8", newline="\n") as f:
    f.write(r'''#include "../../SDL_internal.h"

#if SDL_VIDEO_DRIVER_OFFSCREEN && SDL_VIDEO_OPENGL_EGL

#include "SDL_offscreenopengles.h"
#include "SDL_offscreenvideo.h"
#include "SDL_offscreenwindow.h"
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

#define BLD_HINT_INIT_CONTEXT    0xB1D00001u
#define BLD_HINT_SWAP_BUFFERS    0xB1D00002u
#define BLD_HINT_RELEASE_CONTEXT 0xB1D00003u

typedef void (*bld_glHint_fn)(unsigned int, unsigned int);
typedef void* (*bld_glXGetProcAddress_fn)(const unsigned char*);

static void* bld_gl_handle = NULL;
static bld_glHint_fn bld_glHint = NULL;
static bld_glXGetProcAddress_fn bld_glXGetProc = NULL;
static int bld_swap_interval = 0;
static int bld_logged_swap = 0;

int OFFSCREEN_GLES_LoadLibrary(_THIS, const char *path)
{
    (void)_this;
    (void)path;
    if (!bld_gl_handle) {
        bld_gl_handle = dlopen("libGL.so.1", RTLD_LAZY | RTLD_GLOBAL);
        if (!bld_gl_handle) {
            fprintf(stderr, "[bld-sdl] dlopen(libGL.so.1) failed: %s\n", dlerror());
            fflush(stderr);
            return SDL_SetError("BLD: dlopen(libGL.so.1) failed: %s", dlerror());
        }
        bld_glHint = (bld_glHint_fn)dlsym(bld_gl_handle, "glHint");
        bld_glXGetProc = (bld_glXGetProcAddress_fn)dlsym(bld_gl_handle, "glXGetProcAddress");
        if (!bld_glXGetProc) {
            bld_glXGetProc = (bld_glXGetProcAddress_fn)dlsym(bld_gl_handle, "glXGetProcAddressARB");
        }
        fprintf(stderr, "[bld-sdl] LoadLibrary OK (glHint=%p, glXGetProc=%p)\n",
                (void*)bld_glHint, (void*)bld_glXGetProc);
        fflush(stderr);
        if (bld_glHint) {
            bld_glHint(BLD_HINT_INIT_CONTEXT, (1280u << 16) | 720u);
        }
    }
    return 0;
}

void *OFFSCREEN_GLES_GetProcAddress(_THIS, const char *proc)
{
    void *sym = NULL;
    (void)_this;
    if (!proc) return NULL;
    if (!bld_gl_handle) OFFSCREEN_GLES_LoadLibrary(_this, NULL);
    if (bld_glXGetProc) sym = bld_glXGetProc((const unsigned char*)proc);
    if (!sym && bld_gl_handle) sym = dlsym(bld_gl_handle, proc);
    return sym;
}

void OFFSCREEN_GLES_UnloadLibrary(_THIS) { (void)_this; }

SDL_GLContext OFFSCREEN_GLES_CreateContext(_THIS, SDL_Window *window)
{
    unsigned int w = 1280u, h = 720u;
    if (!bld_gl_handle && OFFSCREEN_GLES_LoadLibrary(_this, NULL) < 0) return NULL;
    if (window && window->w > 0 && window->h > 0) {
        w = (unsigned int)window->w;
        h = (unsigned int)window->h;
    }
    fprintf(stderr, "[bld-sdl] CreateContext %ux%u\n", w, h);
    fflush(stderr);
    if (bld_glHint) {
        bld_glHint(BLD_HINT_INIT_CONTEXT, ((w & 0xFFFFu) << 16) | (h & 0xFFFFu));
    }
    return (SDL_GLContext)(uintptr_t)1;
}

static int bld_mc_logs = 0;
int OFFSCREEN_GLES_MakeCurrent(_THIS, SDL_Window *window, SDL_GLContext context)
{
    (void)_this;
    if (bld_mc_logs < 8) {
        fprintf(stderr, "[bld-sdl] MakeCurrent(ctx=%p, win=%p)\n", context, (void*)window);
        fflush(stderr);
        bld_mc_logs++;
    }
    if (!bld_glHint) return 0;
    if (context) {
        unsigned int w = (window && window->w > 0) ? (unsigned int)window->w : 1280u;
        unsigned int h = (window && window->h > 0) ? (unsigned int)window->h : 720u;
        bld_glHint(BLD_HINT_INIT_CONTEXT, ((w & 0xFFFFu) << 16) | (h & 0xFFFFu));
    } else {
        bld_glHint(BLD_HINT_RELEASE_CONTEXT, 0u);
    }
    return 0;
}

int OFFSCREEN_GLES_SwapWindow(_THIS, SDL_Window *window)
{
    (void)_this;
    (void)window;
    if (!bld_logged_swap) {
        fprintf(stderr, "[bld-sdl] First SwapWindow called!\n");
        fflush(stderr);
        bld_logged_swap = 1;
    }
    if (bld_glHint) {
        bld_glHint(BLD_HINT_SWAP_BUFFERS, 0u);
    }
    return 0;
}

void OFFSCREEN_GLES_DeleteContext(_THIS, SDL_GLContext context) { (void)_this; (void)context; }
int OFFSCREEN_GLES_SetSwapInterval(_THIS, int interval) { (void)_this; bld_swap_interval = interval; return 0; }
int OFFSCREEN_GLES_GetSwapInterval(_THIS) { (void)_this; return bld_swap_interval; }

#endif /* SDL_VIDEO_DRIVER_OFFSCREEN && SDL_VIDEO_OPENGL_EGL */
''')

# 2. SDL_offscreenopengles.h
gles_h = os.path.join(off_dir, "SDL_offscreenopengles.h")
with open(gles_h, "r", encoding="utf-8") as f:
    hsrc = f.read()

decls = """
extern void *OFFSCREEN_GLES_GetProcAddress(_THIS, const char *proc);
extern void OFFSCREEN_GLES_UnloadLibrary(_THIS);
extern void OFFSCREEN_GLES_DeleteContext(_THIS, SDL_GLContext context);
extern int OFFSCREEN_GLES_SetSwapInterval(_THIS, int interval);
extern int OFFSCREEN_GLES_GetSwapInterval(_THIS);
"""
hsrc = re.sub(r'^\s*#\s*define\s+OFFSCREEN_GLES_(GetProcAddress|UnloadLibrary|DeleteContext|SetSwapInterval|GetSwapInterval)\b.*$', '', hsrc, flags=re.M)
if "extern void *OFFSCREEN_GLES_GetProcAddress" not in hsrc:
    idx = hsrc.find("OFFSCREEN_GLES_SwapWindow")
    assert idx != -1
    nl = hsrc.find("\n", idx)
    hsrc = hsrc[:nl+1] + decls + hsrc[nl+1:]
with open(gles_h, "w", encoding="utf-8", newline="\n") as f:
    f.write(hsrc)

# 3. SDL_offscreenvideo.c
vid_c = os.path.join(off_dir, "SDL_offscreenvideo.c")
with open(vid_c, "r", encoding="utf-8") as f:
    vsrc = f.read()
for old, new in [
    ("SDL_EGL_GetProcAddress", "OFFSCREEN_GLES_GetProcAddress"),
    ("SDL_EGL_UnloadLibrary", "OFFSCREEN_GLES_UnloadLibrary"),
    ("SDL_EGL_DeleteContext", "OFFSCREEN_GLES_DeleteContext"),
    ("SDL_EGL_SetSwapInterval", "OFFSCREEN_GLES_SetSwapInterval"),
    ("SDL_EGL_GetSwapInterval", "OFFSCREEN_GLES_GetSwapInterval"),
]:
    vsrc = vsrc.replace(old, new)
# Use configurable 16:9 widescreen resolution (default 800x450 = 2.2x fewer pixels than 1024x768)
vsrc = re.sub(
    r'mode\.w\s*=\s*1024\s*;\s*mode\.h\s*=\s*768\s*;',
    'mode.w = (getenv("BLD_GAME_W") && atoi(getenv("BLD_GAME_W")) >= 320) ? atoi(getenv("BLD_GAME_W")) : 800;\n'
    '    mode.h = (getenv("BLD_GAME_H") && atoi(getenv("BLD_GAME_H")) >= 240) ? atoi(getenv("BLD_GAME_H")) : 450;',
    vsrc,
)
with open(vid_c, "w", encoding="utf-8", newline="\n") as f:
    f.write(vsrc)

# 4. SDL_offscreenwindow.c: bypass EGL guard + grant focus so game accepts input
win_c = os.path.join(off_dir, "SDL_offscreenwindow.c")
with open(win_c, "r", encoding="utf-8") as f:
    wsrc = f.read()
wsrc = re.sub(r'if\s*\(\s*!_this->egl_data\s*\)', 'if (0 /* BLD: EGL in ARM64 libGL.so.1 */)', wsrc)
wsrc = re.sub(
    r'offscreen_window->egl_surface\s*=\s*SDL_EGL_CreateOffscreenSurface\([^;]*\);',
    'offscreen_window->egl_surface = (EGLSurface)(uintptr_t)1;',
    wsrc,
)
wsrc = re.sub(r'SDL_EGL_DestroySurface\([^;]*\);', '/* BLD */', wsrc)
if "SDL_WINDOW_INPUT_FOCUS" not in wsrc:
    wsrc = wsrc.replace(
        "window->driverdata = offscreen_window;",
        "window->driverdata = offscreen_window;\n"
        "    window->flags |= SDL_WINDOW_SHOWN | SDL_WINDOW_INPUT_FOCUS | SDL_WINDOW_MOUSE_FOCUS;"
    )
with open(win_c, "w", encoding="utf-8", newline="\n") as f:
    f.write(wsrc)

# 5. SDL_offscreenevents.c: receive real keyboard/mouse/gamepad events over BLD_INPUT_SOCK
ev_c = os.path.join(off_dir, "SDL_offscreenevents.c")
with open(ev_c, "w", encoding="utf-8", newline="\n") as f:
    f.write(r'''#include "../../SDL_internal.h"

#if SDL_VIDEO_DRIVER_OFFSCREEN

#include "../../events/SDL_events_c.h"
#include "SDL_offscreenevents_c.h"
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

typedef struct {
    int32_t type;   /* 1=KEY_DOWN, 2=KEY_UP, 3=MOUSE_REL, 4=MOUSE_BTN_DOWN, 5=MOUSE_BTN_UP */
    int32_t code;   /* SDL_Scancode or dx or SDL_BUTTON_* */
    int32_t value;  /* dy or 0 */
} BldInputEvent;

static int bld_input_fd = -1;
static int bld_input_tried = 0;
static int bld_focus_set = 0;
static unsigned long bld_pump_count = 0;

static void bld_input_init(void)
{
    if (bld_input_tried) return;
    bld_input_tried = 1;
    const char *path = getenv("BLD_INPUT_SOCK");
    if (!path || !path[0]) return;

    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    unlink(path);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        bld_input_fd = fd;
        fprintf(stderr, "[bld-sdl] Input socket ready: %s\n", path);
        fflush(stderr);
    } else {
        close(fd);
    }
}

void OFFSCREEN_PumpEvents(_THIS)
{
    bld_pump_count++;
    if (bld_pump_count == 1 || bld_pump_count == 10 || bld_pump_count == 100 || (bld_pump_count % 2000 == 0)) {
        fprintf(stderr, "[bld-sdl] PumpEvents #%lu\n", bld_pump_count);
        fflush(stderr);
    }

    if (!bld_focus_set && _this && _this->windows) {
        SDL_SetKeyboardFocus(_this->windows);
        SDL_SetMouseFocus(_this->windows);
        bld_focus_set = 1;
    }

    if (bld_input_fd < 0) bld_input_init();
    if (bld_input_fd < 0) return;

    SDL_Window *win = _this ? _this->windows : NULL;
    BldInputEvent ev;
    int budget = 512;
    int sum_dx = 0, sum_dy = 0;
    while (budget-- > 0) {
        ssize_t n = recv(bld_input_fd, &ev, sizeof(ev), MSG_DONTWAIT);
        if (n != (ssize_t)sizeof(ev)) break;
        if (ev.type == 3) {
            sum_dx += ev.code;
            sum_dy += ev.value;
            continue;
        }
        if ((sum_dx != 0 || sum_dy != 0) && win) {
            SDL_SendMouseMotion(win, 0, 1, sum_dx, sum_dy);
            sum_dx = 0;
            sum_dy = 0;
        }
        if (ev.type == 1) {
            SDL_SendKeyboardKey(SDL_PRESSED, (SDL_Scancode)ev.code);
        } else if (ev.type == 2) {
            SDL_SendKeyboardKey(SDL_RELEASED, (SDL_Scancode)ev.code);
        } else if (ev.type == 4 && win) {
            SDL_SendMouseButton(win, 0, SDL_PRESSED, (Uint8)ev.code);
        } else if (ev.type == 5 && win) {
            SDL_SendMouseButton(win, 0, SDL_RELEASED, (Uint8)ev.code);
        }
    }
    if ((sum_dx != 0 || sum_dy != 0) && win) {
        SDL_SendMouseMotion(win, 0, 1, sum_dx, sum_dy);
    }
}

#endif /* SDL_VIDEO_DRIVER_OFFSCREEN */
''')

print("Patched SDL2 offscreen backend with BLD_INPUT_SOCK input bridge cleanly!")
PYEOF

mkdir -p "$WORK_DIR/build"
cd "$WORK_DIR/build"

cmake "$WORK_DIR/SDL" \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=i686 \
  -DCMAKE_C_COMPILER=i686-linux-gnu-gcc \
  -DCMAKE_BUILD_TYPE=Release \
  -DSDL_SHARED=ON \
  -DSDL_STATIC=OFF \
  -DSDL_TEST=OFF \
  -DSDL_OFFSCREEN=ON \
  -DSDL_DUMMYVIDEO=ON \
  -DSDL_DUMMYAUDIO=ON \
  -DSDL_OPENGL=ON \
  -DSDL_OPENGLES=ON \
  -DSDL_VULKAN=OFF \
  -DSDL_X11=OFF \
  -DSDL_WAYLAND=OFF \
  -DSDL_KMSDRM=OFF \
  -DSDL_ALSA=OFF \
  -DSDL_PULSEAUDIO=OFF \
  -DSDL_PIPEWIRE=OFF \
  -DSDL_JACK=OFF \
  -DSDL_SNDIO=OFF \
  -DSDL_DBUS=OFF \
  -DSDL_IBUS=OFF \
  -DSDL_UDEV=OFF \
  -DSDL_LIBUSB=OFF \
  -DSDL_HIDAPI=OFF

make -j"$(nproc)"

SDL_SO="$(find "$WORK_DIR/build" -maxdepth 2 -name 'libSDL2-2.0.so.0.*' -type f | head -n 1)"
if [ -z "$SDL_SO" ]; then
  SDL_SO="$(find "$WORK_DIR/build" -maxdepth 2 -name 'libSDL2-2.0.so.0' | head -n 1)"
fi
cp -fL "$SDL_SO" "$OUT_DIR/libSDL2-2.0.so.0"
i686-linux-gnu-strip "$OUT_DIR/libSDL2-2.0.so.0" || true
ls -lh "$OUT_DIR"
