#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.box64-build"
JNI_DIR="$ROOT_DIR/app/src/main/jniLibs/arm64-v8a"
GLIBC_ASSETS="$ROOT_DIR/app/src/main/assets/glibc"
X86_ASSETS="$ROOT_DIR/app/src/main/assets/x86lib"

mkdir -p "$WORK_DIR" "$JNI_DIR" "$GLIBC_ASSETS" "$X86_ASSETS"

if [ ! -d "$WORK_DIR/box64/.git" ]; then
  git clone --depth 1 https://github.com/ptitSeb/box64.git "$WORK_DIR/box64"
fi

mkdir -p "$WORK_DIR/build"
cd "$WORK_DIR/build"

cmake "$WORK_DIR/box64" \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
  -DCMAKE_CXX_COMPILER=aarch64-linux-gnu-g++ \
  -DARM_DYNAREC=ON \
  -DBOX32=ON \
  -DBOX32_BINFMT=OFF \
  -DBAD_SIGNAL=ON \
  -DNOLOADADDR=ON \
  -DCMAKE_BUILD_TYPE=Release

make -j"$(nproc)"

# Android yalniz nativeLibraryDir icindeki lib*.so fayllarini execve() ile icra etmeye icaze verir
cp -f "$WORK_DIR/build/box64" "$JNI_DIR/libbox64.so"
aarch64-linux-gnu-strip "$JNI_DIR/libbox64.so" || true

SYS_LIB="/usr/aarch64-linux-gnu/lib"
cp -fL "$SYS_LIB/ld-linux-aarch64.so.1" "$JNI_DIR/libld_glibc.so"

# Minimal ARM64 glibc kitabxanalari (APK assets -> ilk acilisda filesDir/glibc qovluguna cixarilir)
for lib in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libresolv.so.2 libgcc_s.so.1 libstdc++.so.6; do
  if [ -e "$SYS_LIB/$lib" ]; then
    cp -fL "$SYS_LIB/$lib" "$GLIBC_ASSETS/$lib"
  fi
done

# Box64-un daxili 32-bit x86 komekci kitabxanalari
if [ -d "$WORK_DIR/box64/x86lib" ]; then
  cp -fL "$WORK_DIR/box64/x86lib/"*.so* "$X86_ASSETS/" 2>/dev/null || true
fi

ls -lh "$JNI_DIR" "$GLIBC_ASSETS" "$X86_ASSETS"
