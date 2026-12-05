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

# Patch SDL_offscreenopengles.c cleanly: headers/helper at top, call inside SwapWindow
python3 - "$WORK_DIR/SDL/src/video/offscreen/SDL_offscreenopengles.c" << 'PYEOF'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    src = f.read()

if "BLD_GPU_SOCK" not in src:
    hook = """
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef void (*bld_glReadPixels_fn)(int, int, int, int, unsigned int, unsigned int, void*);
static int bld_sock_fd = -1;
static uint8_t* bld_frame_buf = NULL;
static size_t bld_frame_cap = 0;

static void bld_send_frame(SDL_VideoDevice* _this, SDL_Window* window) {
    const char* sock_path;
    int w, h;
    size_t bytes, sent;
    uint32_t hdr[2];
    static bld_glReadPixels_fn pReadPixels = NULL;

    sock_path = getenv("BLD_GPU_SOCK");
    if (!sock_path || !sock_path[0]) return;
    w = window->w;
    h = window->h;
    if (w <= 0 || h <= 0 || w > 4096 || h > 4096) return;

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

    if (!pReadPixels) {
        pReadPixels = (bld_glReadPixels_fn)SDL_GL_GetProcAddress("glReadPixels");
    }
    if (!pReadPixels) return;

    bytes = (size_t)w * (size_t)h * 4u;
    if (bytes > bld_frame_cap) {
        free(bld_frame_buf);
        bld_frame_buf = (uint8_t*)malloc(bytes);
        bld_frame_cap = bld_frame_buf ? bytes : 0;
    }
    if (!bld_frame_buf) return;

    pReadPixels(0, 0, w, h, 0x1908u, 0x1401u, bld_frame_buf);

    hdr[0] = (uint32_t)w;
    hdr[1] = (uint32_t)h;
    if (send(bld_sock_fd, hdr, sizeof(hdr), MSG_NOSIGNAL) != (ssize_t)sizeof(hdr)) {
        close(bld_sock_fd); bld_sock_fd = -1; return;
    }
    sent = 0;
    while (sent < bytes) {
        ssize_t n = send(bld_sock_fd, bld_frame_buf + sent, bytes - sent, MSG_NOSIGNAL);
        if (n <= 0) { close(bld_sock_fd); bld_sock_fd = -1; return; }
        sent += (size_t)n;
    }
}
"""
    inc = '#include "SDL_offscreenopengles.h"'
    assert inc in src, "header include not found!"
    src = src.replace(inc, inc + "\n" + hook, 1)

    swap_call = "return SDL_EGL_SwapBuffers(_this, offscreen_wind->egl_surface);"
    assert swap_call in src, "SDL_EGL_SwapBuffers call not found!"
    src = src.replace(swap_call, "bld_send_frame(_this, window);\n    " + swap_call, 1)

    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print("Patched SDL_offscreenopengles.c cleanly!")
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
