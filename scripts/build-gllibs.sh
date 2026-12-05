#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.gllibs-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/gllibs"

rm -rf "$OUT_DIR"
mkdir -p "$WORK_DIR" "$OUT_DIR"

# 1) GL4ES -> libGL.so.1 (ARM64 glibc, NOX11 + NOEGL + GLX_STUBS)
if [ ! -d "$WORK_DIR/gl4es/.git" ]; then
  git clone --depth 1 https://github.com/ptitSeb/gl4es.git "$WORK_DIR/gl4es"
fi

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

GL_SO="$(find "$WORK_DIR/gl4es-build" -name 'libGL.so*' -type f | head -n 1)"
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
