#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$ROOT_DIR/.box64-build"
JNI_DIR="$ROOT_DIR/app/src/main/jniLibs/arm64-v8a"
GLIBC_ASSETS="$ROOT_DIR/app/src/main/assets/glibc"
X86_ASSETS="$ROOT_DIR/app/src/main/assets/x86lib"

rm -rf "$GLIBC_ASSETS" "$X86_ASSETS"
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
  -DWINLATOR_GLIBC=ON \
  -DCMAKE_BUILD_TYPE=Release

make -j"$(nproc)"

cp -f "$WORK_DIR/build/box64" "$JNI_DIR/libbox64.so"
aarch64-linux-gnu-gcc -O2 -static "$ROOT_DIR/scripts/b32wrap.c" -o "$JNI_DIR/libb32wrap.so"
aarch64-linux-gnu-strip "$JNI_DIR/libb32wrap.so" || true
aarch64-linux-gnu-strip "$JNI_DIR/libbox64.so" || true

# Android seccomp (SIGSYS / exit 159) problemini hell etmek ucun
# Termux-un Android ucun patch olunmus resmi aarch64 glibc paketini endiririk
TG_DIR="$WORK_DIR/termux-glibc"
rm -rf "$TG_DIR"
mkdir -p "$TG_DIR"

python3 - "$TG_DIR" << 'PYEOF'
import gzip, lzma, os, sys, urllib.request

out_dir = sys.argv[1]
base = "https://packages-cf.termux.dev/apt/termux-glibc"
idx_text = None
for suffix, mode in [
    ("dists/glibc/stable/binary-aarch64/Packages.xz", "xz"),
    ("dists/glibc/stable/binary-aarch64/Packages.gz", "gz"),
    ("dists/glibc/stable/binary-aarch64/Packages", "plain"),
]:
    url = f"{base}/{suffix}"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "BrutalLegendDroid-CI/1.0"})
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
        if mode == "xz":
            idx_text = lzma.decompress(raw).decode("utf-8", errors="replace")
        elif mode == "gz":
            idx_text = gzip.decompress(raw).decode("utf-8", errors="replace")
        else:
            idx_text = raw.decode("utf-8", errors="replace")
        print("Loaded index:", url)
        break
    except Exception as e:
        print("Skip index", url, ":", e)

if not idx_text:
    raise SystemExit("Termux glibc Packages index yuklenmedi!")

filename = None
for stanza in idx_text.split("\n\n"):
    pkg = None
    fn = None
    for line in stanza.splitlines():
        if line.startswith("Package: "):
            pkg = line.split(": ", 1)[1].strip()
        elif line.startswith("Filename: "):
            fn = line.split(": ", 1)[1].strip()
    if pkg == "glibc" and fn:
        filename = fn
        break

if not filename:
    raise SystemExit("Packages indeksinde 'Package: glibc' tapilmadi!")

deb_url = f"{base}/{filename}"
deb_path = os.path.join(out_dir, "glibc.deb")
print("Downloading:", deb_url)
req = urllib.request.Request(deb_url, headers={"User-Agent": "BrutalLegendDroid-CI/1.0"})
with urllib.request.urlopen(req, timeout=60) as r, open(deb_path, "wb") as f:
    f.write(r.read())
print("Downloaded:", deb_path, os.path.getsize(deb_path), "bytes")
PYEOF

dpkg-deb -x "$TG_DIR/glibc.deb" "$TG_DIR/root"

LD_PATH="$(find "$TG_DIR/root" -name 'ld-linux-aarch64.so.1' | head -n 1)"
if [ -z "$LD_PATH" ]; then
  echo "XETA: Termux glibc icinde ld-linux-aarch64.so.1 tapilmadi!" >&2
  exit 1
fi
TG_LIB_DIR="$(dirname "$LD_PATH")"
echo "Termux glibc lib dir: $TG_LIB_DIR"

cp -fL "$LD_PATH" "$JNI_DIR/libld_glibc.so"

for lib in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libresolv.so.2 libutil.so.1; do
  if [ -e "$TG_LIB_DIR/$lib" ]; then
    cp -fL "$TG_LIB_DIR/$lib" "$GLIBC_ASSETS/$lib"
  fi
done

# C/C++ runtime kitabxanalari (gcc-aarch64-linux-gnu-dan)
SYS_LIB="/usr/aarch64-linux-gnu/lib"
for lib in libgcc_s.so.1 libstdc++.so.6; do
  if [ -e "$SYS_LIB/$lib" ]; then
    cp -fL "$SYS_LIB/$lib" "$GLIBC_ASSETS/$lib"
  fi
done

# Box64-un daxili 32-bit x86 komekci kitabxanalari
if [ -d "$WORK_DIR/box64/x86lib" ]; then
  cp -fL "$WORK_DIR/box64/x86lib/"*.so* "$X86_ASSETS/" 2>/dev/null || true
fi

ls -lh "$JNI_DIR" "$GLIBC_ASSETS" "$X86_ASSETS"
