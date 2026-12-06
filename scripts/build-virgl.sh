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
c_link_args = ['-L$SYSROOT/lib']
cpp_link_args = ['-L$SYSROOT/lib']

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
  -Dvenus=false \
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
ls -lh "$OUT_DIR/libvirgl_test_server.so"
