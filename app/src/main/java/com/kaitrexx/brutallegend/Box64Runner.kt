package com.kaitrexx.brutallegend

import android.content.Context
import android.system.Os
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.concurrent.atomic.AtomicReference

/** Box64 (ARM64 + BOX32) prosesini Android üçün patch olunmuş glibc loader ilə icra edir. */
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

    private fun extractAssetsOnce(assetSubdir: String, targetDir: File, log: (String) -> Unit) {
        val marker = File(targetDir, ".extracted_v6")
        if (marker.exists()) return
        if (targetDir.exists()) targetDir.deleteRecursively()
        targetDir.mkdirs()
        val list = ctx.assets.list(assetSubdir) ?: emptyArray()
        var count = 0
        for (name in list) {
            val outFile = File(targetDir, name)
            ctx.assets.open("$assetSubdir/$name").use { input ->
                outFile.outputStream().use { output -> input.copyTo(output) }
            }
            outFile.setReadable(true, false)
            count++
        }
        marker.writeText("ok")
        log("[runtime] $assetSubdir çıxarıldı: $count fayl -> ${targetDir.absolutePath}")
    }

    private fun stageExecutable(src: File, dst: File, log: (String) -> Unit): Boolean {
        dst.parentFile?.mkdirs()
        val needCopy = !dst.exists() || dst.length() != src.length()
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
        extractAssetsOnce("glibc", glibcDir, log)
        extractAssetsOnce("x86lib", x86Dir, log)
        extractAssetsOnce("gllibs", glDir, log)
        extractAssetsOnce("sdl2", sdlDir, log)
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
        val srcBinary = File(gameDir, GameScanner.BINARY_NAME)
        if (!srcBinary.exists()) {
            log("[box64] XƏTA: ${srcBinary.absolutePath} tapılmadı.")
            onDone()
            return
        }

        val binDir = File(ctx.filesDir, "bin").apply { mkdirs() }
        val stagedBin = File(binDir, GameScanner.BINARY_NAME)
        if (!stageExecutable(srcBinary, stagedBin, log)) {
            log("[box64] XƏTA: ${stagedBin.absolutePath} icra icazəsi (+x) ala bilmədi.")
            onDone()
            return
        }

        val stagedLibDir = File(binDir, "lib").apply { mkdirs() }
        val srcLibDir = File(gameDir, "lib")
        if (srcLibDir.isDirectory) {
            val libs = srcLibDir.listFiles()?.filter { it.isFile }?.sortedBy { it.name } ?: emptyList()
            log("[game/lib] (${libs.size} fayl): ${libs.joinToString(", ") { it.name }}")
            for (lib in libs) {
                stageExecutable(lib, File(stagedLibDir, lib.name), log)
            }
        } else {
            log("[game/lib] qovluğu tapılmadı.")
        }

        // Buddha.bin.x86 /proc/self/exe qovluğundan data fayllarını axtardığı üçün
        // oyun qovluğundakı bütün top-level fayl/qovluqları bin/ içinə symlink edirik (0 bayt)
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
            "BOX64_LD_LIBRARY_PATH" to "${stagedLibDir.absolutePath}:${x86Dir.absolutePath}",
            "SDL_AUDIODRIVER" to "dummy",
            "SDL_VIDEODRIVER" to "dummy",
            "LIBGL_NOBANNER" to "0",
            "LIBGL_LOGSHADERERROR" to "1"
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

        val cmd = mutableListOf(
            ldSo.absolutePath,
            "--library-path",
            "${glibcDir.absolutePath}:${File(ctx.filesDir, "gllibs").absolutePath}:${File(ctx.filesDir, "sdl2").absolutePath}",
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
