package com.kaitrexx.brutallegend

import android.content.Context
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.concurrent.atomic.AtomicReference

/** Box64 (ARM64 + BOX32) prosesini Android ucun patch olunmus glibc loader ile icra edir. */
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

    private fun extractAssetsOnce(assetSubdir: String, targetDir: File, log: (String) -> Unit) {
        val marker = File(targetDir, ".extracted_v4")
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
        extractAssetsOnce("glibc", glibcDir, log)
        extractAssetsOnce("x86lib", x86Dir, log)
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

    fun runGameTest(gameDir: File, log: (String) -> Unit, onDone: () -> Unit) {
        val binary = File(gameDir, GameScanner.BINARY_NAME)
        if (!binary.exists()) {
            log("[box64] XƏTA: ${binary.absolutePath} tapılmadı.")
            onDone()
            return
        }

        val gameLibDir = File(gameDir, "lib")
        if (gameLibDir.isDirectory) {
            val libs = gameLibDir.list()?.sorted() ?: emptyList()
            log("[game/lib] (${libs.size} fayl): ${libs.joinToString(", ")}")
        } else {
            log("[game/lib] qovluğu tapılmadı.")
        }

        val x86Dir = File(ctx.filesDir, "x86lib")
        val homeDir = File(ctx.filesDir, "home").apply { mkdirs() }
        val tmpDir = File(ctx.filesDir, "tmp").apply { mkdirs() }

        val env = mapOf(
            "HOME" to homeDir.absolutePath,
            "TMPDIR" to tmpDir.absolutePath,
            "BOX64_LOG" to "1",
            "BOX64_SHOWSEGV" to "1",
            "BOX64_SHOWBT" to "1",
            "BOX64_DYNAREC" to "1",
            "BOX64_BOX32" to "1",
            "BOX64_LD_LIBRARY_PATH" to "${gameLibDir.absolutePath}:${x86Dir.absolutePath}",
            "SDL_AUDIODRIVER" to "dummy",
            "SDL_VIDEODRIVER" to "dummy"
        )

        runCommand(
            workDir = gameDir,
            extraEnv = env,
            box64Args = listOf(binary.absolutePath),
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
            glibcDir.absolutePath,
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
