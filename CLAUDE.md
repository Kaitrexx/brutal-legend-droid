# Brutal Legend Droid

Brutal Legend-in DRM-free itch.io Linux (x86-32, OpenGL, `Buddha.bin.x86`) versiyasını müasir Android ARM64 telefonlarda (zəif 4 GB RAM və güclü cihazlar) işlətmək üçün universal wrapper/launcher APK.

## Vacib qayda
**Oyunun öz fayllarını və ya binary-lərini heç vaxt repoya əlavə etmə.** Proqram onları telefonun yaddaşından oxuyur.

## Texniki əsas
- Kotlin + ViewBinding, `minSdk 26`, `targetSdk 34`, yalnız `arm64-v8a`, landscape kilidli
- C++ JNI körpüsü (`app/src/main/cpp`), CMake 3.22.1, NDK 26.1.10909125
- Build: GitHub Actions (`.github/workflows/build-apk.yml`) -> `app-debug.apk` artifact

## Yol xəritəsi

### Mərhələ 1 (tamamlandı)
Android Gradle + NDK/CMake skeleti, cihazın GPU/Vulkan versiyasını oxumaq (`dlopen("libvulkan.so")` ilə, Vulkan olmayan cihazda crash olmadan) və GitHub Actions ilə avtomatik APK yığımı.

### Mərhələ 2 (hazırkı, v0.2.0)
Oyun qovluğunu seçmək (SAF), `Buddha.bin.x86` faylını yoxlamaq və real vaxtda ekranda log (stdout/stderr) göstərmək.

Mərhələ 2 daxilində:
- SAF qovluq seçimi (`ACTION_OPEN_DOCUMENT_TREE`), `takePersistableUriPermission`, URI -> POSIX yol çevirməsi; qrafika rejimi və qovluq `SharedPreferences`-də saxlanır
- `MANAGE_EXTERNAL_STORAGE` (Android 11+) sorğusu; fallback: `Android/data/com.kaitrexx.brutallegend/files/game/`
- `Buddha.bin.x86` axtarışı, fayl sayı və ümumi ölçü
- C++ 32-bit ELF analizatoru (`inspectElf`): `EI_CLASS`, `e_machine`, `DT_NEEDED` siyahısı (Mərhələ 3 üçün lazım olan 32-bit kitabxanalar)
- stdout/stderr -> `pipe()` + `dup2()` -> arxa fon thread -> JNI callback -> log konsolu; "Təmizlə" və "Logu saxla" (`files/logs/`)

### Mərhələ 3
Box86 (x86-32 -> ARM64) + minimal 32-bit Linux kitabxanaları + ikili qrafika backend-i: **Vulkan 1.1+ (Zink)** və ehtiyat kimi **OpenGL ES 3.0+ (GL4ES)** (bütün telefonlarla uyğunluq üçün).

### Mərhələ 4
SDL2 üzərindən ekranda toxunma (touch) virtual gamepad və fiziki kontroller dəstəyi.

### Mərhələ 5
Cihaz səviyyəsinə görə optimallaşdırma: çözünürlük skeylinqi, shader cache, 4 GB RAM cihazlar üçün yaddaş idarəetməsi və qrafika backend seçimi.
