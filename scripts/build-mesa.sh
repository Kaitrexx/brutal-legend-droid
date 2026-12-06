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


# 1b. Build ARM64 Vulkan-Headers + Vulkan-Loader (libvulkan.so.1 for Mesa Zink + Virtio Venus ICD)
if [ ! -d "$WORK_DIR/Vulkan-Headers/.git" ]; then
  git clone --depth 1 --branch v1.3.296 https://github.com/KhronosGroup/Vulkan-Headers.git "$WORK_DIR/Vulkan-Headers"
fi
cmake -S "$WORK_DIR/Vulkan-Headers" -B "$WORK_DIR/vk-headers-build" \
  -DCMAKE_INSTALL_PREFIX="$SYSROOT" \
  -DVULKAN_HEADERS_ENABLE_MODULE=OFF
cmake --install "$WORK_DIR/vk-headers-build"

if [ ! -d "$WORK_DIR/Vulkan-Loader/.git" ]; then
  git clone --depth 1 --branch v1.3.296 https://github.com/KhronosGroup/Vulkan-Loader.git "$WORK_DIR/Vulkan-Loader"
fi
rm -rf "$WORK_DIR/vk-loader-build"
cmake -S "$WORK_DIR/Vulkan-Loader" -B "$WORK_DIR/vk-loader-build" \
  -G Ninja \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
  -DCMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
  -DCMAKE_INSTALL_PREFIX="$SYSROOT" \
  -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_BUILD_TYPE=Release \
  -DVULKAN_HEADERS_INSTALL_DIR="$SYSROOT" \
  -DBUILD_WSI_XCB_SUPPORT=OFF \
  -DBUILD_WSI_XLIB_SUPPORT=OFF \
  -DBUILD_WSI_WAYLAND_SUPPORT=OFF \
  -DBUILD_WSI_DIRECTFB_SUPPORT=OFF \
  -DBUILD_TESTS=OFF \
  -DUSE_GAS=OFF
ninja -C "$WORK_DIR/vk-loader-build" -j"$(nproc)" install

# 2. Build lightweight ARM64 Mesa (EGL + GLES2 + softpipe + virgl, no LLVM/X11/Wayland)
if [ ! -d "$WORK_DIR/mesa/.git" ]; then
  git clone --depth 1 --branch mesa-24.2.8 https://gitlab.freedesktop.org/mesa/mesa.git "$WORK_DIR/mesa"
fi

# Upstream Mesa MR 38298 fix: glibc 2.43+ defines once_flag/call_once in <stdlib.h>
python3 - "$WORK_DIR/mesa" << 'PY'
import os, re, sys

mesa = sys.argv[1]
th_h = os.path.join(mesa, "src/c11/threads.h")
th_c = os.path.join(mesa, "src/c11/impl/threads_posix.c")

with open(th_h, "r") as f:
    src = f.read()

if "__once_flag_defined" not in src:
    src, n1 = re.subn(
        r'(typedef\s+pthread_once_t\s+once_flag;\s*\n#\s*define\s+ONCE_FLAG_INIT\s+PTHREAD_ONCE_INIT)',
        r'#ifndef __once_flag_defined\n\1\n#endif',
        src,
        count=1,
    )
    src, n2 = re.subn(
        r'(void\s+call_once\s*\(\s*once_flag\s*\*\s*,\s*void\s*\(\*\)\(void\)\s*\)\s*;)',
        r'#ifndef __once_flag_defined\n\1\n#endif',
        src,
        count=1,
    )
    assert n1 == 1 and n2 == 1, f"Failed patching threads.h (n1={n1}, n2={n2})"
    with open(th_h, "w") as f:
        f.write(src)

with open(th_c, "r") as f:
    src = f.read()

if "__once_flag_defined" not in src:
    src, n3 = re.subn(
        r'(void\s*\n\s*call_once\s*\(\s*once_flag\s*\*\s*flag\s*,\s*void\s*\(\*\s*func\s*\)\s*\(\s*void\s*\)\s*\)\s*\{[^}]*\})',
        r'#ifndef __once_flag_defined\n\1\n#endif',
        src,
        count=1,
    )
    assert n3 == 1, f"Failed patching threads_posix.c (n3={n3})"
    with open(th_c, "w") as f:
        f.write(src)

print("Patched Mesa c11/threads for glibc 2.43 cleanly!")
PY

cd "$WORK_DIR/mesa"
meson setup "$WORK_DIR/build" \
  --cross-file "$WORK_DIR/aarch64-cross.txt" \
  --wrap-mode=forcefallback \
  --prefix=/usr \
  --libdir=lib \
  -Dbuildtype=release \
  -Dplatforms= \
  -Dgallium-drivers=softpipe,virgl,zink \
  -Dvulkan-drivers=virtio \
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
if [ -e "$SYSROOT/lib/libvulkan.so.1" ]; then
  cp -fL "$SYSROOT/lib/libvulkan.so.1" "$OUT_DIR/libvulkan.so.1"
fi
if [ -e "$STAGE/usr/lib/libvulkan_virtio.so" ]; then
  cp -fL "$STAGE/usr/lib/libvulkan_virtio.so" "$OUT_DIR/libvulkan_virtio.so"
fi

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
