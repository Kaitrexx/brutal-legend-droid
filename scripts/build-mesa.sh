#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.mesa-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/mesa"

rm -rf "$OUT_DIR" "$WORK_DIR/build"
mkdir -p "$WORK_DIR" "$OUT_DIR/dri"

if [ ! -d "$WORK_DIR/mesa/.git" ]; then
  git clone --depth 1 --branch mesa-24.2.8 https://gitlab.freedesktop.org/mesa/mesa.git "$WORK_DIR/mesa"
fi

cat > "$WORK_DIR/aarch64-cross.txt" << 'CROSS'
[binaries]
c = 'aarch64-linux-gnu-gcc'
cpp = 'aarch64-linux-gnu-g++'
ar = 'aarch64-linux-gnu-ar'
strip = 'aarch64-linux-gnu-strip'
pkg-config = 'false'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
CROSS

cd "$WORK_DIR/mesa"
meson setup "$WORK_DIR/build" \
  --cross-file "$WORK_DIR/aarch64-cross.txt" \
  --wrap-mode=forcefallback \
  -Dbuildtype=release \
  -Dplatforms= \
  -Dgallium-drivers=swrast,virgl \
  -Dvulkan-drivers= \
  -Dglx=disabled \
  -Dglvnd=disabled \
  -Degl=enabled \
  -Dopengl=true \
  -Dgles1=disabled \
  -Dgles2=enabled \
  -Dshared-glapi=enabled \
  -Dosmesa=true \
  -Dllvm=disabled \
  -Dzstd=disabled \
  -Dlibunwind=disabled \
  -Dlmsensors=disabled \
  -Dvalgrind=disabled \
  -Dselinux=false

ninja -C "$WORK_DIR/build" -j"$(nproc)"

# Copy libEGL.so.1, libglapi.so.0, libOSMesa.so.8 (and alias as libGL.so.1), and DRI driver
EGL_SO="$(find "$WORK_DIR/build/src/egl" -name 'libEGL.so.1.*' -type f | head -n 1)"
GLAPI_SO="$(find "$WORK_DIR/build/src/mapi" -name 'libglapi.so.0.*' -type f | head -n 1)"
OSMESA_SO="$(find "$WORK_DIR/build/src/gallium/targets/osmesa" -name 'libOSMesa.so.8.*' -type f | head -n 1)"
DRI_SO="$(find "$WORK_DIR/build/src/gallium/targets/dri" -name 'libgallium_dri.so' -type f | head -n 1)"

cp -fL "$EGL_SO" "$OUT_DIR/libEGL.so.1"
cp -fL "$GLAPI_SO" "$OUT_DIR/libglapi.so.0"
cp -fL "$OSMESA_SO" "$OUT_DIR/libOSMesa.so.8"
cp -fL "$OSMESA_SO" "$OUT_DIR/libGL.so.1"
cp -fL "$DRI_SO" "$OUT_DIR/dri/swrast_dri.so"
cp -fL "$DRI_SO" "$OUT_DIR/dri/kms_swrast_dri.so"
cp -fL "$DRI_SO" "$OUT_DIR/dri/virtio_gpu_dri.so"

# Copy any fallback subproject libs (zlib, expat) if built as shared
find "$WORK_DIR/build/subprojects" -name '*.so*' -type f -exec cp -fL {} "$OUT_DIR/" \; 2>/dev/null || true

aarch64-linux-gnu-strip "$OUT_DIR/"*.so* "$OUT_DIR/dri/"*.so* 2>/dev/null || true
ls -lh "$OUT_DIR" "$OUT_DIR/dri"
