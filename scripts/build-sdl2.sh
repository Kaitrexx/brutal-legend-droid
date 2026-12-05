#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.sdl2-build"
OUT_DIR="$ROOT_DIR/app/src/main/assets/sdl2"

rm -rf "$OUT_DIR"
mkdir -p "$WORK_DIR" "$OUT_DIR"

if [ ! -d "$WORK_DIR/SDL/.git" ]; then
  git clone --depth 1 --branch release-2.30.10 https://github.com/libsdl-org/SDL.git "$WORK_DIR/SDL"
fi

mkdir -p "$WORK_DIR/build"
cd "$WORK_DIR/build"

cmake "$WORK_DIR/SDL" \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER=aarch64-linux-gnu-gcc \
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
if [ -z "$SDL_SO" ]; then
  echo "XETA: libSDL2-2.0.so.0 tapilmadi!" >&2
  exit 1
fi

cp -fL "$SDL_SO" "$OUT_DIR/libSDL2-2.0.so.0"
aarch64-linux-gnu-strip "$OUT_DIR/libSDL2-2.0.so.0" || true
ls -lh "$OUT_DIR"
