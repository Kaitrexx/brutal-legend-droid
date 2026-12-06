#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.virgl-build"
SYSROOT="$WORK_DIR/sysroot"
OUT_DIR="$ROOT_DIR/app/src/main/virgl-stage/arm64-v8a"

rm -rf "$OUT_DIR" "$WORK_DIR/drm-build" "$WORK_DIR/epoxy-build" "$WORK_DIR/virgl-build" "$SYSROOT"
mkdir -p "$WORK_DIR" "$SYSROOT/lib/pkgconfig" "$OUT_DIR"

# Locate Android NDK 26
NDK="${ANDROID_NDK_HOME:-}"
if [ -z "$NDK" ]; then
  for base in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "/usr/local/lib/android/sdk"; do
    if [ -n "$base" ] && [ -d "$base/ndk/26.1.10909125" ]; then
      NDK="$base/ndk/26.1.10909125"
      break
    elif [ -n "$base" ] && [ -d "$base/ndk" ]; then
      NDK="$(find "$base/ndk" -maxdepth 1 -mindepth 1 -type d | sort -V | tail -n 1)"
      [ -n "$NDK" ] && break
    fi
  done
fi
if [ -z "$NDK" ] || [ ! -d "$NDK" ]; then
  echo "XETA: Android NDK tapilmadi!" >&2
  exit 1
fi

TC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"
API=26
CC="$TC/aarch64-linux-android${API}-clang"
CXX="$TC/aarch64-linux-android${API}-clang++"
NDK_SYSROOT="$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot"

echo "=== Building Android VirGL server (Mali/Adreno GLES 3.2 host) with NDK: $NDK ==="

# Minimal pkg-config files for Android NDK EGL & GLESv2
cat > "$SYSROOT/lib/pkgconfig/egl.pc" << PC
prefix=$NDK_SYSROOT/usr
includedir=\${prefix}/include
libdir=\${prefix}/lib/aarch64-linux-android/$API

Name: egl
Description: Android NDK EGL
Version: 1.5
Libs: -lEGL
Cflags: -I\${includedir}
PC

cat > "$SYSROOT/lib/pkgconfig/glesv2.pc" << PC
prefix=$NDK_SYSROOT/usr
includedir=\${prefix}/include
libdir=\${prefix}/lib/aarch64-linux-android/$API

Name: glesv2
Description: Android NDK GLESv2/3
Version: 3.2
Libs: -lGLESv2
Cflags: -I\${includedir}
PC

cat > "$WORK_DIR/android-pkg-config" << PCW
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_PATH=""
export PKG_CONFIG_LIBDIR="$SYSROOT/lib/pkgconfig:$SYSROOT/share/pkgconfig"
exec pkg-config "\$@"
PCW
chmod +x "$WORK_DIR/android-pkg-config"

cat > "$WORK_DIR/android-arm64-cross.txt" << CROSS
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$TC/llvm-ar'
strip = '$TC/llvm-strip'
ranlib = '$TC/llvm-ranlib'
pkg-config = '$WORK_DIR/android-pkg-config'

[built-in options]
c_args = ['-I$SYSROOT/include', '-fPIC', '-Wno-error=gnu-offsetof-extensions']
cpp_args = ['-I$SYSROOT/include', '-fPIC']
c_link_args = ['-L$SYSROOT/lib', '-landroid']
cpp_link_args = ['-L$SYSROOT/lib', '-landroid']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
CROSS

# 1) Static libdrm (headers + libdrm.a for virglrenderer)
if [ ! -d "$WORK_DIR/drm/.git" ]; then
  git clone --depth 1 --branch libdrm-2.4.123 https://gitlab.freedesktop.org/mesa/drm.git "$WORK_DIR/drm"
fi
meson setup "$WORK_DIR/drm-build" "$WORK_DIR/drm" \
  --cross-file "$WORK_DIR/android-arm64-cross.txt" \
  --prefix="$SYSROOT" \
  --libdir=lib \
  --default-library=static \
  -Dbuildtype=release \
  -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled \
  -Dvmwgfx=disabled -Domap=disabled -Dexynos=disabled -Dfreedreno=disabled \
  -Dtegra=disabled -Dvc4=disabled -Detnaviv=disabled \
  -Dcairo-tests=disabled -Dman-pages=disabled -Dvalgrind=disabled \
  -Dtests=false -Dudev=false -Dinstall-test-programs=false
ninja -C "$WORK_DIR/drm-build" -j"$(nproc)" install

# 2) Static libepoxy (EGL + GLES, no X11/GLX)
if [ ! -d "$WORK_DIR/libepoxy/.git" ]; then
  git clone --depth 1 --branch 1.5.10 https://github.com/anholt/libepoxy.git "$WORK_DIR/libepoxy"
fi
meson setup "$WORK_DIR/epoxy-build" "$WORK_DIR/libepoxy" \
  --cross-file "$WORK_DIR/android-arm64-cross.txt" \
  --prefix="$SYSROOT" \
  --libdir=lib \
  --default-library=static \
  -Dbuildtype=release \
  -Degl=yes \
  -Dglx=no \
  -Dx11=false \
  -Dtests=false \
  -Ddocs=false
ninja -C "$WORK_DIR/epoxy-build" -j"$(nproc)" install

# 3) Android virglrenderer + virgl_test_server (static libvirglrenderer -> standalone Bionic binary)
if [ ! -d "$WORK_DIR/virglrenderer/.git" ]; then
  git clone --depth 1 https://github.com/Container-On-Android/virglrenderer.git "$WORK_DIR/virglrenderer"
fi

# Defensive patches for Android GLES host:
# - GBM optional (Android EGL surfaceless + GLES needs no GBM)
# - Non-fatal dispatch errors (EINVAL=22, ENOTRECOVERABLE=131, etc.) in vrend_decode.c & vtest_renderer.c
#   never drop the client Unix socket connection on Mali GLES 3.2
python3 - "$WORK_DIR/virglrenderer/meson.build" << 'PYEOF'
import os
import re
import sys

p = sys.argv[1]
with open(p, "r", encoding="utf-8") as f:
    src = f.read()
orig = src
src = re.sub(
    r"gbm_dep\s*=\s*dependency\(([^)]*?)required\s*:\s*require_egl",
    r"gbm_dep = dependency(\1required : false",
    src,
)
if src != orig:
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print("Patched virglrenderer/meson.build: gbm_dep required=false")
else:
    print("virglrenderer/meson.build already has optional gbm_dep")

# Patch vrend_decode.c: suppress non-fatal GLES dispatch errors (EINVAL=22, ENOTRECOVERABLE=131, etc.)
root_dir = os.path.dirname(p)
dec_path = None
for r, _, fs in os.walk(root_dir):
    if "vrend_decode.c" in fs:
        dec_path = os.path.join(r, "vrend_decode.c")
        break
assert dec_path, "vrend_decode.c not found in virglrenderer!"
print("Found vrend_decode.c at:", dec_path)

with open(dec_path, "r", encoding="utf-8") as f:
    dsrc = f.read()

m = re.search(r'(if\s*\(\s*ret\s*\)\s*\{[^{}]*failed to dispatch[^{}]*\})', dsrc, re.S)
assert m, "failed to dispatch block not found in vrend_decode.c!"

if "BLD_NONFATAL_DISPATCH" not in dsrc:
    guard = (
        "if (ret != 0 && ret != ENOMEM && ret != -ENOMEM) {\n"
        "         static int _bld_skip_cnt = 0;\n"
        "         if (_bld_skip_cnt < 25) {\n"
        "            fprintf(stderr, \"[virgl-skip] non-fatal dispatch ret=%d (suppressed)\\n\", ret);\n"
        "            _bld_skip_cnt++;\n"
        "         }\n"
        "         ret = 0; /* BLD_NONFATAL_DISPATCH */\n"
        "      }\n      "
    )
    dsrc = dsrc[:m.start()] + guard + dsrc[m.start():]
    with open(dec_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(dsrc)
    print("Patched vrend_decode.c: non-fatal dispatch guard inserted!")

# Patch vrend_renderer.c: never permanently poison ctx->in_error on Mali GLES 3.2 warnings
# (otherwise a single GL_INVALID_ENUM=1280 makes every future DRAW_VBO return ENOTRECOVERABLE=131 forever!)
rend_path = ""
for r, _, fs in os.walk(root_dir):
    if "vrend_renderer.c" in fs:
        rend_path = os.path.join(r, "vrend_renderer.c")
        break
assert rend_path, "vrend_renderer.c not found in virglrenderer!"
print("Found vrend_renderer.c at:", rend_path)
with open(rend_path, "r", encoding="utf-8") as f:
    rsrc = f.read()
if "BLD_NO_PERMANENT_IN_ERROR" not in rsrc:
    rsrc2, n_err = re.subn(
        r"\bctx->in_error\s*=\s*true\s*;",
        "ctx->in_error = false; /* BLD_NO_PERMANENT_IN_ERROR */",
        rsrc,
    )
    assert n_err > 0, "ctx->in_error = true not found in vrend_renderer.c!"
    rsrc2, n_rep = re.subn(
        r"(void\s+vrend_report_context_error_internal\s*\([^{]*\)\s*\{)",
        r"\1\n   static int _bld_err_cnt = 0;\n   if (++_bld_err_cnt > 25) return;",
        rsrc2,
        count=1,
    )
    with open(rend_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(rsrc2)
    print(f"Patched vrend_renderer.c: neutralized {n_err} ctx->in_error poisons, rate-limited reporter ({n_rep})")

# Stage 2: Zero-Copy AHardwareBuffer GPU-to-GPU present hook in vrend_renderer.c
# Intercepts 1x1 FROM_HOST trigger on FBO texture -> GPU glBlitFramebuffer into shared AHardwareBuffer -> 8-byte notify!
with open(rend_path, "r", encoding="utf-8") as f:
    rsrc = f.read()

if "BLD_AHB_ZERO_COPY" not in rsrc:
    ahb_helper = """
/* === BLD_AHB_ZERO_COPY (Stage 2: Android NDK API 26+ Zero-Copy GPU Present) === */
#include <android/hardware_buffer.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <time.h>
#include <epoxy/egl.h>

#ifndef EGL_NATIVE_BUFFER_ANDROID
#define EGL_NATIVE_BUFFER_ANDROID 0x3140
#endif
#ifndef EGL_IMAGE_PRESERVED_KHR
#define EGL_IMAGE_PRESERVED_KHR 0x30D2
#endif

typedef EGLClientBuffer (*bld_pfn_eglGetNativeClientBufferANDROID)(const struct AHardwareBuffer *buffer);
typedef EGLImageKHR (*bld_pfn_eglCreateImageKHR)(EGLDisplay dpy, EGLContext ctx, EGLenum target, EGLClientBuffer buffer, const EGLint *attrib_list);
typedef EGLBoolean (*bld_pfn_eglDestroyImageKHR)(EGLDisplay dpy, EGLImageKHR image);
typedef void (*bld_pfn_glEGLImageTargetTexture2DOES)(GLenum target, void *image);

static int bld_ahb_fd = -1;
static int bld_ahb_w = 0, bld_ahb_h = 0, bld_ahb_cur = 0, bld_ahb_ready = 0;
static AHardwareBuffer *bld_ahb_bufs[3] = { NULL, NULL, NULL };
static EGLImageKHR bld_ahb_imgs[3] = { EGL_NO_IMAGE_KHR, EGL_NO_IMAGE_KHR, EGL_NO_IMAGE_KHR };
static GLuint bld_ahb_texs[3] = { 0, 0, 0 };
static GLuint bld_ahb_fbos[3] = { 0, 0, 0 };
static GLsync bld_ahb_sync[3] = { NULL, NULL, NULL };
static int bld_ahb_pending[3] = { 0, 0, 0 };
static GLuint bld_ahb_src_fbo = 0;

static bld_pfn_eglGetNativeClientBufferANDROID bld_eglGetNativeClientBufferANDROID = NULL;
static bld_pfn_eglCreateImageKHR bld_eglCreateImageKHR = NULL;
static bld_pfn_eglDestroyImageKHR bld_eglDestroyImageKHR = NULL;
static bld_pfn_glEGLImageTargetTexture2DOES bld_glEGLImageTargetTexture2DOES = NULL;

static int bld_send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static void bld_ahb_cleanup(EGLDisplay dpy) {
    for (int i = 0; i < 3; i++) {
        if (bld_ahb_sync[i]) { glDeleteSync(bld_ahb_sync[i]); bld_ahb_sync[i] = NULL; }
        bld_ahb_pending[i] = 0;
        if (bld_ahb_fbos[i]) { glDeleteFramebuffers(1, &bld_ahb_fbos[i]); bld_ahb_fbos[i] = 0; }
        if (bld_ahb_texs[i]) { glDeleteTextures(1, &bld_ahb_texs[i]); bld_ahb_texs[i] = 0; }
        if (bld_ahb_imgs[i] != EGL_NO_IMAGE_KHR && bld_eglDestroyImageKHR && dpy != EGL_NO_DISPLAY) {
            bld_eglDestroyImageKHR(dpy, bld_ahb_imgs[i]);
            bld_ahb_imgs[i] = EGL_NO_IMAGE_KHR;
        }
        if (bld_ahb_bufs[i]) { AHardwareBuffer_release(bld_ahb_bufs[i]); bld_ahb_bufs[i] = NULL; }
    }
    bld_ahb_w = 0; bld_ahb_h = 0; bld_ahb_ready = 0;
}

static int bld_ahb_present_texture(GLuint src_tex, int w, int h) {
    const char *sock_path = getenv("BLD_AHB_SOCK");
    if (!sock_path || !sock_path[0]) return 0;

    EGLDisplay dpy = eglGetCurrentDisplay();
    if (dpy == EGL_NO_DISPLAY) dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (dpy == EGL_NO_DISPLAY) {
        static int _e1 = 0; if (!_e1++) { fprintf(stderr, "[virgl-ahb] EGL_NO_DISPLAY\\n"); fflush(stderr); }
        return 0;
    }

    if (!bld_eglGetNativeClientBufferANDROID) {
        bld_eglGetNativeClientBufferANDROID = (bld_pfn_eglGetNativeClientBufferANDROID)eglGetProcAddress("eglGetNativeClientBufferANDROID");
        bld_eglCreateImageKHR = (bld_pfn_eglCreateImageKHR)eglGetProcAddress("eglCreateImageKHR");
        bld_eglDestroyImageKHR = (bld_pfn_eglDestroyImageKHR)eglGetProcAddress("eglDestroyImageKHR");
        bld_glEGLImageTargetTexture2DOES = (bld_pfn_glEGLImageTargetTexture2DOES)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    }
    if (!bld_eglGetNativeClientBufferANDROID || !bld_eglCreateImageKHR || !bld_glEGLImageTargetTexture2DOES) {
        return 0;
    }

    if (bld_ahb_fd < 0) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return 0;
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            static int _ec = 0; if (_ec++ < 3) { fprintf(stderr, "[virgl-ahb] connect(%s) failed errno=%d\\n", sock_path, errno); fflush(stderr); }
            close(fd);
            return 0;
        }
        bld_ahb_fd = fd;
    }

    if (!bld_ahb_ready || bld_ahb_w != w || bld_ahb_h != h) {
        bld_ahb_cleanup(dpy);
        GLint prev_tex = 0, prev_fbo = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev_tex);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_fbo);

        AHardwareBuffer_Desc desc;
        memset(&desc, 0, sizeof(desc));
        desc.width = (uint32_t)w;
        desc.height = (uint32_t)h;
        desc.layers = 1;
        desc.format = AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM;
        desc.usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE | AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT;

        const EGLint attrs[] = { EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE };
        int ok = 1;
        for (int i = 0; i < 3; i++) {
            if (AHardwareBuffer_allocate(&desc, &bld_ahb_bufs[i]) != 0 || !bld_ahb_bufs[i]) { ok = 0; break; }
            EGLClientBuffer cb = bld_eglGetNativeClientBufferANDROID(bld_ahb_bufs[i]);
            if (!cb) { ok = 0; break; }
            bld_ahb_imgs[i] = bld_eglCreateImageKHR(dpy, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID, cb, attrs);
            if (bld_ahb_imgs[i] == EGL_NO_IMAGE_KHR) { ok = 0; break; }
            glGenTextures(1, &bld_ahb_texs[i]);
            glBindTexture(GL_TEXTURE_2D, bld_ahb_texs[i]);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            bld_glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, bld_ahb_imgs[i]);

            glGenFramebuffers(1, &bld_ahb_fbos[i]);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, bld_ahb_fbos[i]);
            glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, bld_ahb_texs[i], 0);
            if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { ok = 0; break; }

            uint32_t hdr[4] = { 0x41484231u, (uint32_t)i, (uint32_t)w, (uint32_t)h };
            if (bld_send_all(bld_ahb_fd, hdr, sizeof(hdr)) != 0 ||
                AHardwareBuffer_sendHandleToUnixSocket(bld_ahb_bufs[i], bld_ahb_fd) != 0) {
                ok = 0; break;
            }
        }
        glBindTexture(GL_TEXTURE_2D, (GLuint)prev_tex);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prev_fbo);
        if (!ok) {
            fprintf(stderr, "[virgl-ahb] AHB setup failed for %dx%d\\n", w, h);
            bld_ahb_cleanup(dpy);
            close(bld_ahb_fd); bld_ahb_fd = -1;
            return 0;
        }
        if (!bld_ahb_src_fbo) glGenFramebuffers(1, &bld_ahb_src_fbo);
        bld_ahb_w = w; bld_ahb_h = h; bld_ahb_cur = 0; bld_ahb_ready = 1;
        fprintf(stderr, "[virgl-ahb] Zero-Copy AHardwareBuffer active: %dx%d (3x pipelined GLsync triple-buffer)\\n", w, h);
        fflush(stderr);
    }

    GLint prev_read = 0, prev_draw = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prev_read);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_draw);

    GLboolean prev_scissor = glIsEnabled(GL_SCISSOR_TEST);
    if (prev_scissor) glDisable(GL_SCISSOR_TEST);

    glBindFramebuffer(GL_READ_FRAMEBUFFER, bld_ahb_src_fbo);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, src_tex, 0);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, bld_ahb_fbos[bld_ahb_cur]);
    glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);

    if (prev_scissor) glEnable(GL_SCISSOR_TEST);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)prev_read);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prev_draw);

    /* Stage 4: 1-frame CPU+GPU pipelining via native Mali GLES 3.2 GLsync (eliminates serial glFinish stall!) */
    int cur = bld_ahb_cur;
    if (bld_ahb_sync[cur]) {
        glClientWaitSync(bld_ahb_sync[cur], GL_SYNC_FLUSH_COMMANDS_BIT, 200000000ULL);
        glDeleteSync(bld_ahb_sync[cur]);
        bld_ahb_sync[cur] = NULL;
    }
    bld_ahb_sync[cur] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    bld_ahb_pending[cur] = 1;
    glFlush();

    /* Wait ONLY on previous frame (cur+2)%3 which rendered on Mali while CPU decoded current frame */
    int prev = (cur + 2) % 3;
    if (bld_ahb_pending[prev]) {
        struct timespec _ts0, _ts1;
        clock_gettime(CLOCK_MONOTONIC, &_ts0);
        if (bld_ahb_sync[prev]) {
            glClientWaitSync(bld_ahb_sync[prev], GL_SYNC_FLUSH_COMMANDS_BIT, 500000000ULL);
            glDeleteSync(bld_ahb_sync[prev]);
            bld_ahb_sync[prev] = NULL;
        }
        clock_gettime(CLOCK_MONOTONIC, &_ts1);
        double _fin_ms = ((double)(_ts1.tv_sec - _ts0.tv_sec) * 1000.0) + ((double)(_ts1.tv_nsec - _ts0.tv_nsec) / 1e6);
        if (_fin_ms > 500.0) {
            static int _slow_cnt = 0;
            if (_slow_cnt++ < 15) {
                fprintf(stderr, "[virgl-ahb] SLOW GPU SYNC: %.1fms (glErr=0x%x)\\n", _fin_ms, (unsigned int)glGetError());
                fflush(stderr);
            }
        }
        static double _vp_sum_sync = 0.0, _vp_sum_dt = 0.0;
        static int _vp_cnt = 0;
        static struct timespec _vp_last = { 0, 0 };
        if (_vp_last.tv_sec != 0) {
            double _dt = ((double)(_ts1.tv_sec - _vp_last.tv_sec) * 1000.0) + ((double)(_ts1.tv_nsec - _vp_last.tv_nsec) / 1e6);
            _vp_sum_sync += _fin_ms;
            _vp_sum_dt += _dt;
            if (++_vp_cnt >= 100) {
                fprintf(stderr, "[virgl-prof] 100f avg: gpu_sync_wait=%.1fms / frame_dt=%.1fms (%.1f FPS)\\n",
                        _vp_sum_sync / _vp_cnt, _vp_sum_dt / _vp_cnt, 1000.0 / (_vp_sum_dt / _vp_cnt));
                fflush(stderr);
                _vp_sum_sync = 0.0; _vp_sum_dt = 0.0; _vp_cnt = 0;
            }
        }
        _vp_last = _ts1;
        bld_ahb_pending[prev] = 0;
        uint32_t prst[2] = { 0x50525354u, (uint32_t)prev };
        if (bld_send_all(bld_ahb_fd, prst, sizeof(prst)) != 0) {
            close(bld_ahb_fd); bld_ahb_fd = -1; bld_ahb_ready = 0;
            return 0;
        }
    }
    bld_ahb_cur = (cur + 1) % 3;
    return 1;
}
/* === END BLD_AHB_ZERO_COPY === */
"""
    m_fn = re.search(
        r'(static\s+int\s+vrend_renderer_transfer_send_iov\s*\([^{]*\)\s*\{)',
        rsrc,
        re.S,
    )
    assert m_fn, "vrend_renderer_transfer_send_iov not found in vrend_renderer.c!"
    hook = (
        "\n   if (info && info->box && info->box->width == 1 && info->box->height == 1 && "
        "res && res->gl_id != 0 && res->base.width0 >= 320 && res->base.height0 >= 240) {\n"
        "      static int _ahb_hits = 0;\n"
        "      if (_ahb_hits < 3) { fprintf(stderr, \"[virgl-ahb] hook hit #%d: gl_id=%u target=0x%x %ux%u box=(%d,%d %dx%d)\\n\", "
        "++_ahb_hits, res->gl_id, res->target, res->base.width0, res->base.height0, info->box->x, info->box->y, info->box->width, info->box->height); fflush(stderr); }\n"
        "      if (bld_ahb_present_texture(res->gl_id, (int)res->base.width0, (int)res->base.height0)) return 0;\n"
        "   }\n"
    )
    rsrc = rsrc[:m_fn.start()] + ahb_helper + "\n" + m_fn.group(1) + hook + rsrc[m_fn.end():]
    # Also hook vrend_renderer_blit_gl for 100% ASYNC fire-and-forget 1x1 blit trigger (zero CPU stall!)
    m_bl = re.search(
        r'(void\s+vrend_renderer_blit\s*\([^)]*\)\s*\{[^{}]*?dst_res\s*=\s*[^;]+;)',
        rsrc,
        re.S,
    )
    if m_bl:
        blit_hook = (
            "\n   if (dst_res && src_res && dst_res->base.width0 == 1 && dst_res->base.height0 == 1 && "
            "src_res->gl_id != 0 && src_res->base.width0 >= 320 && src_res->base.height0 >= 240) {\n"
            "      static int _ahb_bhits = 0;\n"
            "      if (_ahb_bhits < 3) { fprintf(stderr, \"[virgl-ahb] ASYNC blit hit #%d: gl_id=%u %ux%u\\n\", "
            "++_ahb_bhits, src_res->gl_id, src_res->base.width0, src_res->base.height0); fflush(stderr); }\n"
            "      if (bld_ahb_present_texture(src_res->gl_id, (int)src_res->base.width0, (int)src_res->base.height0)) return;\n"
            "   }\n"
        )
        rsrc = rsrc[:m_bl.end()] + blit_hook + rsrc[m_bl.end():]
        print("Patched vrend_renderer.c: ASYNC 1x1 blit Zero-Copy hook inserted!")
    else:
        print("WARNING: vrend_renderer_blit pattern not found, keeping transfer_send_iov hook only")
    with open(rend_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(rsrc)
    print("Patched vrend_renderer.c: Stage 2 Zero-Copy AHardwareBuffer present hook inserted!")

# Stage 2E: Keep fragment shaders at safe 32-bit highp by default (prevents Mali-G52 5000ms JS_HARD_STOP GPU hangs on PC shaders).
# Opt-in FP16 testing remains available via BLD_MALI_FP16=1 at runtime.
sh_path = ""
for r, _, fs in os.walk(root_dir):
    if "vrend_shader.c" in fs:
        sh_path = os.path.join(r, "vrend_shader.c")
        break
assert sh_path, "vrend_shader.c not found!"
with open(sh_path, "r", encoding="utf-8") as f:
    shsrc = f.read()
if "BLD_MALI_FP16_OPTIN" not in shsrc:
    rep_fp16 = 'emit_hdr(glsl_strbufs, (ctx->prog_type == TGSI_PROCESSOR_FRAGMENT && getenv("BLD_MALI_FP16") && getenv("BLD_MALI_FP16")[0] == \'1\') ? "precision mediump float;\\n" : "precision highp float;\\n"); /* BLD_MALI_FP16_OPTIN */'
    shsrc2, n_fp16 = re.subn(
        r'emit_hdr\s*\(\s*glsl_strbufs\s*,\s*"precision highp float;\\n"\s*\)\s*;',
        lambda _m: rep_fp16,
        shsrc,
    )
    if n_fp16 == 0:
        rep_fp16_2 = '((ctx->prog_type == TGSI_PROCESSOR_FRAGMENT && getenv("BLD_MALI_FP16") && getenv("BLD_MALI_FP16")[0] == \'1\') ? "precision mediump float;\\n" : "precision highp float;\\n") /* BLD_MALI_FP16_OPTIN */'
        shsrc2, n_fp16 = re.subn(
            r'"precision highp float;\\n"',
            lambda _m: rep_fp16_2,
            shsrc,
            count=1,
        )
    assert n_fp16 > 0, "precision highp float not found in vrend_shader.c!"
    with open(sh_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(shsrc2)
    print(f"Patched vrend_shader.c: safe highp default restored (opt-in BLD_MALI_FP16=1) ({n_fp16})!")

# Silence virgl_fence_set_fd / export fence sync spam
for r, _, fs in os.walk(root_dir):
    for fn in fs:
        if not fn.endswith(".c"):
            continue
        fp = os.path.join(r, fn)
        with open(fp, "r", encoding="utf-8", errors="ignore") as f:
            txt = f.read()
        if "virgl_fence_set_fd: failed" in txt or "failed to export fence sync object" in txt:
            txt2 = re.sub(r'[A-Za-z0-9_]+\s*\([^;]*virgl_fence_set_fd: failed[^;]*\)\s*;', '/* BLD: silenced fence fd spam */', txt, flags=re.S)
            txt2 = re.sub(r'[A-Za-z0-9_]+\s*\([^;]*failed to export fence sync object[^;]*\)\s*;', '/* BLD: silenced fence export spam */', txt2, flags=re.S)
            if txt2 != txt:
                with open(fp, "w", encoding="utf-8", newline="\n") as f:
                    f.write(txt2)
                print("Silenced fence fd log spam in:", fp)

# Also ensure vtest_submit_cmd NEVER kills the client socket on non-fatal submit_cmd errors
vtest_path = ""
for r, _, fs in os.walk(root_dir):
    if "vtest_renderer.c" in fs:
        vtest_path = os.path.join(r, "vtest_renderer.c")
        break
if vtest_path and os.path.exists(vtest_path):
    with open(vtest_path, "r", encoding="utf-8") as f:
        vsrc = f.read()
    if "BLD_NONFATAL_VTEST" not in vsrc:
        vsrc2 = re.sub(
            r'return\s+virgl_renderer_submit_cmd\(([^;]+)\);',
            lambda mm: (
                "{ int _r = virgl_renderer_submit_cmd(" + mm.group(1) + "); "
                "if (_r != 0) { static int _vc = 0; if (_vc < 25) { "
                "fprintf(stderr, \"[virgl-vtest] submit_cmd ret=%d -> continuing\\n\", _r); _vc++; } } "
                "return 0; /* BLD_NONFATAL_VTEST */ }"
            ),
            vsrc,
        )
        if vsrc2 != vsrc:
            with open(vtest_path, "w", encoding="utf-8", newline="\n") as f:
                f.write(vsrc2)
            print("Patched vtest_renderer.c: non-fatal submit_cmd in vtest_submit_cmd!")
PYEOF

EXTRA_VIRGL_OPTS=()
if grep -q "check-gl-errors" "$WORK_DIR/virglrenderer/meson_options.txt" "$WORK_DIR/virglrenderer/meson.options" 2>/dev/null; then
  EXTRA_VIRGL_OPTS+=("-Dcheck-gl-errors=false")
  echo "VirGL meson option enabled: -Dcheck-gl-errors=false"
fi

meson setup "$WORK_DIR/virgl-build" "$WORK_DIR/virglrenderer" \
  "${EXTRA_VIRGL_OPTS[@]}" \
  --cross-file "$WORK_DIR/android-arm64-cross.txt" \
  --prefix="$SYSROOT" \
  --libdir=lib \
  --default-library=static \
  -Dbuildtype=release \
  -Dplatforms=egl \
  -Dvenus=true \
  -Drender-server-worker=thread \
  -Dminigbm_allocation=false \
  -Dtests=false \
  -Dfuzzer=false

ninja -C "$WORK_DIR/virgl-build" -j"$(nproc)"

VTEST_BIN="$(find "$WORK_DIR/virgl-build" -name 'virgl_test_server' -type f | head -n 1)"
if [ -z "$VTEST_BIN" ]; then
  echo "XETA: virgl_test_server binary tapilmadi!" >&2
  exit 1
fi

cp -f "$VTEST_BIN" "$OUT_DIR/libvirgl_test_server.so"
"$TC/llvm-strip" "$OUT_DIR/libvirgl_test_server.so" || true
chmod 755 "$OUT_DIR/libvirgl_test_server.so"

RSERV_BIN="$(find "$WORK_DIR/virgl-build" -name 'virgl_render_server' -type f | head -n 1 || true)"
if [ -n "$RSERV_BIN" ]; then
  cp -f "$RSERV_BIN" "$OUT_DIR/libvirgl_render_server.so"
  "$TC/llvm-strip" "$OUT_DIR/libvirgl_render_server.so" || true
  chmod 755 "$OUT_DIR/libvirgl_render_server.so"
else
  echo "WARNING: virgl_render_server tapilmadi!" >&2
fi
ls -lh "$OUT_DIR/"*.so
