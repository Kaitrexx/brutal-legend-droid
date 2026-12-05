package com.kaitrexx.brutallegend

import android.content.Context
import android.system.Os
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.concurrent.atomic.AtomicReference

/** Box64 (ARM64 + BOX32) prosesini glibc + Mesa + x86 SDL2 (BLD_GPU_SOCK) ilə icra edir. */
class Box64Runner(private val ctx: Context) {

    private val currentProcess = AtomicReference<Process?>(null)

    fun isRunning(): Boolean = currentProcess.get()?.isAlive == true

    fun stop(log: (String) -> Unit) {
        val p = currentProcess.getAndSet(null)
        if (p != null) {
            p.destroy()
            try {
                p.destroyForcibly()
            } catch (_: Throwable) {
            }
            log("[box64] Proses dayandırıldı.")
        }
    }

    private fun isSymlink(f: File): Boolean = try {
        Os.lstat(f.absolutePath)
        true
    } catch (_: Throwable) {
        false
    }

    private fun apkStamp(): String = try {
        val info = ctx.packageManager.getPackageInfo(ctx.packageName, 0)
        "apk_${info.lastUpdateTime}"
    } catch (_: Throwable) {
        "apk_v10"
    }

    private fun copyAssetRecursive(assetPath: String, target: File): Int {
        val children = ctx.assets.list(assetPath) ?: emptyArray()
        if (children.isNotEmpty()) {
            target.mkdirs()
            var total = 0
            for (c in children) {
                total += copyAssetRecursive("$assetPath/$c", File(target, c))
            }
            return total
        }
        target.parentFile?.mkdirs()
        ctx.assets.open(assetPath).use { input ->
            target.outputStream().use { output -> input.copyTo(output) }
        }
        target.setReadable(true, false)
        return 1
    }

    private fun extractAssetsOnce(assetSubdir: String, targetDir: File, log: (String) -> Unit) {
        val stamp = apkStamp()
        val marker = File(targetDir, ".extracted_stamp")
        if (marker.exists() && marker.readText().trim() == stamp) return
        if (targetDir.exists()) targetDir.deleteRecursively()
        targetDir.mkdirs()
        val count = copyAssetRecursive(assetSubdir, targetDir)
        marker.writeText(stamp)
        log("[runtime] $assetSubdir çıxarıldı: $count fayl -> ${targetDir.absolutePath}")
    }

    private fun stageExecutable(src: File, dst: File, force: Boolean = false, log: (String) -> Unit): Boolean {
        dst.parentFile?.mkdirs()
        val needCopy = force || !dst.exists() || dst.length() != src.length() || dst.lastModified() < src.lastModified()
        if (needCopy) {
            log("[stage] Kopyalanır (+x): ${src.name} (${src.length() / (1024 * 1024)} MB) -> ${dst.absolutePath}")
            src.inputStream().use { input ->
                dst.outputStream().use { output -> input.copyTo(output, 1024 * 1024) }
            }
        }
        dst.setReadable(true, false)
        dst.setExecutable(true, false)
        return dst.canExecute()
    }

    fun prepareRuntime(log: (String) -> Unit): Triple<File, File, File>? {
        val nativeDir = File(ctx.applicationInfo.nativeLibraryDir)
        val ldSo = File(nativeDir, "libld_glibc.so")
        val box64 = File(nativeDir, "libbox64.so")

        if (!ldSo.exists() || !box64.exists()) {
            log("[box64] XƏTA: libld_glibc.so və ya libbox64.so tapılmadı (${nativeDir.absolutePath})")
            return null
        }

        val glibcDir = File(ctx.filesDir, "glibc")
        val x86Dir = File(ctx.filesDir, "x86lib")
        val glDir = File(ctx.filesDir, "gllibs")
        val sdlDir = File(ctx.filesDir, "sdl2")
        val mesaDir = File(ctx.filesDir, "mesa")
        extractAssetsOnce("glibc", glibcDir, log)
        extractAssetsOnce("x86lib", x86Dir, log)
        extractAssetsOnce("gllibs", glDir, log)
        extractAssetsOnce("sdl2", sdlDir, log)
        extractAssetsOnce("mesa", mesaDir, log)
        return Triple(ldSo, box64, glibcDir)
    }

    fun runVersionTest(log: (String) -> Unit, onDone: () -> Unit) {
        runCommand(
            workDir = ctx.filesDir,
            extraEnv = emptyMap(),
            box64Args = listOf("--version"),
            log = log,
            onDone = onDone
        )
    }

    fun runGameTest(
        gameDir: File,
        extraEnvOverrides: Map<String, String> = emptyMap(),
        log: (String) -> Unit,
        onDone: () -> Unit
    ) {
        // Əvvəlcə runtime fayllarını (xüsusilə yeni sdl2, gllibs, mesa) APK-dan çıxarırıq
        if (prepareRuntime(log) == null) {
            onDone()
            return
        }

        val srcBinary = File(gameDir, GameScanner.BINARY_NAME)
        if (!srcBinary.exists()) {
            log("[box64] XƏTA: ${srcBinary.absolutePath} tapılmadı.")
            onDone()
            return
        }

        val binDir = File(ctx.filesDir, "bin").apply { mkdirs() }
        val stagedBin = File(binDir, GameScanner.BINARY_NAME)
        if (!stageExecutable(srcBinary, stagedBin, false, log)) {
            log("[box64] XƏTA: ${stagedBin.absolutePath} icra icazəsi (+x) ala bilmədi.")
            onDone()
            return
        }

        val sdlDir = File(ctx.filesDir, "sdl2")
        val customSdl = File(sdlDir, "libSDL2-2.0.so.0")

        val stagedLibDir = File(binDir, "lib").apply { mkdirs() }
        val srcLibDir = File(gameDir, "lib")
        if (srcLibDir.isDirectory) {
            val libs = srcLibDir.listFiles()?.filter { it.isFile }?.sortedBy { it.name } ?: emptyList()
            log("[game/lib] (${libs.size} fayl): ${libs.joinToString(", ") { it.name }}")
            for (lib in libs) {
                if (lib.name == "libSDL2-2.0.so.0" && customSdl.exists()) continue
                stageExecutable(lib, File(stagedLibDir, lib.name), false, log)
            }
        } else {
            log("[game/lib] qovluğu tapılmadı.")
        }

        // Öz 32-bit x86 SDL2 (offscreen + libGL.so.1 körpüsü) faylımızı bin/lib-ə qoyuruq
        if (customSdl.exists()) {
            stageExecutable(customSdl, File(stagedLibDir, "libSDL2-2.0.so.0"), false, log)
        }

        var linked = 0
        gameDir.listFiles()?.forEach { item ->
            if (item.name == GameScanner.BINARY_NAME || item.name == "lib" || item.name == "log") return@forEach
            val link = File(binDir, item.name)
            try {
                if (link.exists() || isSymlink(link)) link.delete()
                Os.symlink(item.absolutePath, link.absolutePath)
                linked++
            } catch (t: Throwable) {
                log("[stage] symlink xətası (${item.name}): ${t.message}")
            }
        }
        log("[stage] $linked oyun fayl/qovluğu bin/ içinə symlink edildi.")

        val x86Dir = File(ctx.filesDir, "x86lib")
        val mesaDir = File(ctx.filesDir, "mesa")
        val homeDir = File(ctx.filesDir, "home").apply { mkdirs() }
        val tmpDir = File(ctx.filesDir, "tmp").apply { mkdirs() }

        val env = linkedMapOf(
            "HOME" to homeDir.absolutePath,
            "TMPDIR" to tmpDir.absolutePath,
            "BOX64_LOG" to "1",
            "BOX64_SHOWSEGV" to "1",
            "BOX64_SHOWBT" to "1",
            "BOX64_DYNAREC" to "1",
            "BOX64_BOX32" to "1",
            "BOX64_ALLOWMISSINGLIBS" to "1",
            "BOX64_EMULATED_LIBS" to "libSDL2-2.0.so.0",
            "BOX64_LD_LIBRARY_PATH" to "${sdlDir.absolutePath}:${stagedLibDir.absolutePath}:${x86Dir.absolutePath}",
            "SDL_AUDIODRIVER" to "dummy",
            "SDL_VIDEODRIVER" to "offscreen",
            "EGL_PLATFORM" to "surfaceless",
            "GALLIUM_DRIVER" to "softpipe",
            "LIBGL_ALWAYS_SOFTWARE" to "1",
            "LIBGL_DRIVERS_PATH" to File(mesaDir, "dri").absolutePath,
            "MESA_GL_VERSION_OVERRIDE" to "3.3COMPAT",
            "MESA_GLSL_VERSION_OVERRIDE" to "330"
        )
        env.putAll(extraEnvOverrides)

        runCommand(
            workDir = binDir,
            extraEnv = env,
            box64Args = listOf(stagedBin.absolutePath),
            log = log,
            onDone = onDone
        )
    }

    private fun runCommand(
        workDir: File,
        extraEnv: Map<String, String>,
        box64Args: List<String>,
        log: (String) -> Unit,
        onDone: () -> Unit
    ) {
        if (isRunning()) {
            log("[box64] Artıq bir proses işləyir.")
            onDone()
            return
        }
        val prep = prepareRuntime(log)
        if (prep == null) {
            onDone()
            return
        }
        val (ldSo, box64, glibcDir) = prep

        val mesaDir = File(ctx.filesDir, "mesa")
        val glDir = File(ctx.filesDir, "gllibs")
        val cmd = mutableListOf(
            ldSo.absolutePath,
            "--library-path",
            "${glibcDir.absolutePath}:${mesaDir.absolutePath}:${glDir.absolutePath}",
            box64.absolutePath
        )
        cmd.addAll(box64Args)

        log("[box64] Başladılır: ${cmd.joinToString(" ")}")

        try {
            val pb = ProcessBuilder(cmd)
            pb.directory(workDir)
            pb.redirectErrorStream(true)
            val env = pb.environment()
            env.remove("LD_PRELOAD")
            env.remove("LD_LIBRARY_PATH")
            env["GLIBC_TUNABLES"] = "glibc.pthread.rseq=0"
            env.putAll(extraEnv)

            val process = pb.start()
            currentProcess.set(process)

            BufferedReader(InputStreamReader(process.inputStream)).use { reader ->
                var line: String?
                while (reader.readLine().also { line = it } != null) {
                    log("[box64] $line")
                }
            }
            val code = process.waitFor()
            log("[box64] Proses bitdi (exit code: $code)")
        } catch (t: Throwable) {
            log("[box64] XƏTA: ${t.javaClass.simpleName}: ${t.message}")
        } finally {
            currentProcess.set(null)
            onDone()
        }
    }
}
