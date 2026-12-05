# Brutal Legend Droid

Brutal Legend-in DRM-free itch.io Linux (x86-32, OpenGL, `Buddha.bin.x86`) versiyasını müasir Android ARM64 telefonlarda (zəif 4 GB RAM və güclü cihazlar) işlətmək üçün universal wrapper/launcher APK.

## Vacib qayda
**Oyunun öz fayllarını və ya binary-lərini heç vaxt repoya əlavə etmə.** Proqram onları telefonun yaddaşından oxuyur.

## Texniki əsas
- Kotlin + ViewBinding, `minSdk 26`, `targetSdk 34`, yalnız `arm64-v8a`, landscape kilidli
- C++ JNI körpüsü (`app/src/main/cpp`), CMake 3.22.1, NDK 26.1.10909125
- Runtime: Box64 (`BOX32=ON`, `aarch64-linux-gnu-gcc`) + daxili ARM64 glibc loader (`libld_glibc.so`)
- Build: GitHub Actions (`.github/workflows/build-apk.yml`) -> `app-debug.apk` artifact

## Yol xəritəsi

### Mərhələ 1 (tamamlandı)
Android Gradle + NDK/CMake skeleti, GPU/Vulkan yoxlanışı və GitHub Actions APK yığımı.

### Mərhələ 2 (tamamlandı)
Oyun qovluğu seçimi (SAF + POSIX + MANAGE_EXTERNAL_STORAGE), `Buddha.bin.x86` ELF analizatoru və real vaxtda native stdout/stderr log konsolu.

### Mərhələ 3A (hazırkı - v0.3.0)
Box64 (ARM64 + BOX32) + glibc loader inteqrasiyası, `Box64 --version` testi və `Buddha.bin.x86` ilkin işəsalma testi.

### Mərhələ 3B
SDL2 Android + ikili qrafika backend-i (**Vulkan 1.1+ / Zink** və **OpenGL ES 3.0+ / GL4ES**) + səs körpüsü.

### Mərhələ 4
SDL2 üzərindən ekranda toxunma (touch) virtual gamepad və fiziki kontroller dəstəyi.

### Mərhələ 5
Çözünürlük skeylinqi, shader cache, 4 GB RAM cihazlar üçün yaddaş idarəetməsi və qrafika backend seçimi.
