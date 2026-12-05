#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.mesa-build"
SYSROOT="$WORK_DIR/sysroot"
STAGE="$WORK_DIR/stage"
OUT_DIR="$ROOT_DIR/app/src/main/assets/mesa"

rm -rf "$OUT_DIR" "$WORK_DIR/drm-build" "$WORK_DIR/build" "$SYSROOT" "$STAGE"
mkdir -p "$WORK_DIR" "$SYSROOT" "$STAGE" "$OUT_DIR/dri"

# Isolated pkg-config wrapper that ONLY searches our aarch64 cross sysroot
cat > "$WORK_DIR/aarch64-pkg-config" << EOF
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_PATH=""
export PKG_CONFIG_LIBDIR="$SYSROOT/lib/pkgconfig:$SYSROOT/share/pkgconfig"
exec pkg-config "\$@"
EOF
chmod +x "$WORK_DIR/aarch64-pkg-config"

cat > "$WORK_DIR/aarch64-cross.txt" << EOF
[binaries]
c = 'aarch64-linux-gnu-gcc'
cpp = 'aarch64-linux-gnu-g++'
ar = 'aarch64-linux-gnu-ar'
strip = 'aarch64-linux-gnu-strip'
pkg-config = '$WORK_DIR/aarch64-pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

# 1. Build minimal ARM64 libdrm (required by Mesa EGL/DRI/VirGL)
if [ ! -d "$WORK_DIR/drm/.git" ]; then
  git clone --depth 1 --branch libdrm-2.4.123 https://gitlab.freedesktop.org/mesa/drm.git "$WORK_DIR/drm"
fi

cd "$WORK_DIR/drm"
meson setup "$WORK_DIR/drm-build" \
  --cross-file "$WORK_DIR/aarch64-cross.txt" \
  --prefix="$SYSROOT" \
  --libdir=lib \
  -Dbuildtype=release \
  -Dintel=disabled \
  -Dradeon=disabled \
  -Damdgpu=disabled \
  -Dnouveau=disabled \
  -Dvmwgfx=disabled \
  -Domap=disabled \
  -Dexynos=disabled \
  -Dfreedreno=disabled \
  -Dtegra=disabled \
  -Dvc4=disabled \
  -Detnaviv=disabled \
  -Dcairo-tests=disabled \
  -Dman-pages=disabled \
  -Dvalgrind=disabled \
  -Dtests=false \
  -Dudev=false \
  -Dinstall-test-programs=false

ninja -C "$WORK_DIR/drm-build" -j"$(nproc)" install

# 2. Build lightweight ARM64 Mesa (EGL + GLES2 + softpipe + virgl, no LLVM/X11/Wayland)
if [ ! -d "$WORK_DIR/mesa/.git" ]; then
  git clone --depth 1 --branch mesa-24.2.8 https://gitlab.freedesktop.org/mesa/mesa.git "$WORK_DIR/mesa"
fi

cd "$WORK_DIR/mesa"
meson setup "$WORK_DIR/build" \
  --cross-file "$WORK_DIR/aarch64-cross.txt" \
  --wrap-mode=forcefallback \
  --prefix=/usr \
  --libdir=lib \
  -Dbuildtype=release \
  -Dplatforms= \
  -Dgallium-drivers=softpipe,virgl \
  -Dvulkan-drivers= \
  -Dglx=disabled \
  -Dgbm=disabled \
  -Dglvnd=disabled \
  -Degl=enabled \
  -Dopengl=true \
  -Dgles1=disabled \
  -Dgles2=enabled \
  -Dshared-glapi=enabled \
  -Dosmesa=false \
  -Dllvm=disabled \
  -Dzstd=disabled \
  -Dlibunwind=disabled \
  -Dlmsensors=disabled \
  -Dvalgrind=disabled \
  -Dselinux=false

DESTDIR="$STAGE" ninja -C "$WORK_DIR/build" -j"$(nproc)" install

# 3. Stage runtime shared libraries with exact SONAMEs (dereferencing symlinks for Android assets)
cp -fL "$SYSROOT/lib/libdrm.so.2" "$OUT_DIR/libdrm.so.2"

for soname in libEGL.so.1 libGLESv2.so.2 libglapi.so.0; do
  if [ -e "$STAGE/usr/lib/$soname" ]; then
    cp -fL "$STAGE/usr/lib/$soname" "$OUT_DIR/$soname"
  fi
done

# Copy Mesa 24.2 megadriver (libgallium-*.so) and any shared subproject libs (e.g. libexpat, libz)
for lib in "$STAGE/usr/lib/"libgallium*.so* "$STAGE/usr/lib/"libexpat.so.1 "$STAGE/usr/lib/"libz.so.1; do
  if [ -e "$lib" ]; then
    cp -fL "$lib" "$OUT_DIR/$(basename "$lib")"
  fi
done

# Copy DRI driver files (swrast_dri.so, kms_swrast_dri.so, virtio_gpu_dri.so, etc.)
if [ -d "$STAGE/usr/lib/dri" ]; then
  for drv in "$STAGE/usr/lib/dri/"*.so; do
    [ -e "$drv" ] || continue
    cp -fL "$drv" "$OUT_DIR/dri/$(basename "$drv")"
  done
fi

aarch64-linux-gnu-strip "$OUT_DIR/"*.so* "$OUT_DIR/dri/"*.so* 2>/dev/null || true
ls -lh "$OUT_DIR" "$OUT_DIR/dri"
