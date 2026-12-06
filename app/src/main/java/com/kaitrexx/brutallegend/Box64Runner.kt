package com.kaitrexx.brutallegend

import android.content.Context
import android.system.Os
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.concurrent.atomic.AtomicReference

/** Box64 (ARM64 + BOX32) prosesini glibc + Mesa (Hardware VirGL / Softpipe fallback) + x86 SDL2 ilə icra edir. */
class Box64Runner(private val ctx: Context) {

    private val currentProcess = AtomicReference<Process?>(null)
    private val virglProcess = AtomicReference<Process?>(null)

    fun isRunning(): Boolean = currentProcess.get()?.isAlive == true

    fun getBox64Pid(): Long = extractPid(currentProcess.get())
    fun getVirglPid(): Long = extractPid(virglProcess.get())

    private fun extractPid(p: Process?): Long {
        if (p == null || !p.isAlive) return -1L
        val m = Regex("pid=(\\d+)").find(p.toString())
        return m?.groupValues?.getOrNull(1)?.toLongOrNull() ?: -1L
    }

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
        stopVirglServer(log)
    }

    private fun stopVirglServer(log: (String) -> Unit) {
        val vp = virglProcess.getAndSet(null)
        if (vp != null) {
            vp.destroy()
            try {
                vp.destroyForcibly()
            } catch (_: Throwable) {
            }
            log("[virgl] Server dayandırıldı.")
        }
    }

    private fun startVirglServer(sockFile: File, ahbSockPath: String?, enableVenus: Boolean, log: (String) -> Unit): Boolean {
        stopVirglServer(log)
        val nativeDir = File(ctx.applicationInfo.nativeLibraryDir)
        val virglBin = File(nativeDir, "libvirgl_test_server.so")
        if (!virglBin.exists()) {
            log("[virgl] libvirgl_test_server.so tapılmadı, softpipe işlədiləcək.")
            return false
        }
        if (sockFile.exists()) sockFile.delete()
        val cmd = mutableListOf(
            virglBin.absolutePath,
            "--no-fork",
            "--use-egl-surfaceless",
            "--use-gles",
            "--socket-path=${sockFile.absolutePath}"
        )
        if (enableVenus) {
            cmd.add("--venus")
        }
        log("[virgl] Başladılır: ${cmd.joinToString(" ")}")
        return try {
            val pb = ProcessBuilder(cmd)
            pb.directory(sockFile.parentFile)
            pb.redirectErrorStream(true)
            if (!ahbSockPath.isNullOrEmpty()) {
                pb.environment()["BLD_AHB_SOCK"] = ahbSockPath
            }
            val rservBin = File(nativeDir, "libvirgl_render_server.so")
            if (rservBin.exists()) {
                pb.environment()["RENDER_SERVER_EXEC_PATH"] = rservBin.absolutePath
            }
            val proc = pb.start()
            virglProcess.set(proc)
            Thread {
                try {
                    BufferedReader(InputStreamReader(proc.inputStream)).use { reader ->
                        var line: String?
                        while (reader.readLine().also { line = it } != null) {
                            log("[virgl] $line")
                        }
                    }
                } catch (_: Throwable) {
                }
            }.apply {
                isDaemon = true
                name = "VirglLogReader"
                start()
            }
            val deadline = System.currentTimeMillis() + 2500L
            while (System.currentTimeMillis() < deadline) {
                if (!proc.isAlive) {
                    log("[virgl] Server erkən dayandı (exit=${proc.exitValue()}), softpipe-a keçilir.")
                    stopVirglServer(log)
                    return false
                }
                if (sockFile.exists()) {
                    log("[virgl] Hardware Mali/GLES VirGL hazırdır -> ${sockFile.absolutePath}")
                    return true
                }
                Thread.sleep(50)
            }
            log("[virgl] Soket 2.5s ərzində yaranmadı, softpipe-a keçilir.")
            stopVirglServer(log)
            false
        } catch (t: Throwable) {
            log("[virgl] XƏTA: ${t.javaClass.simpleName}: ${t.message}")
            stopVirglServer(log)
            false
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
        "apk_v11"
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
        // Force 1024x768 & vsync=false in screen.dat (removes 4:3 pillarboxes)
        try {
            val cfgDir = File(homeDir, ".local/share/doublefine/brutallegend").apply { mkdirs() }
            val screenDat = File(cfgDir, "screen.dat")
            val gw = extraEnvOverrides["BLD_GAME_W"]?.toIntOrNull() ?: 1024
            val gh = extraEnvOverrides["BLD_GAME_H"]?.toIntOrNull() ?: 768
            screenDat.writeText("fullscreen = true\nwidth = $gw\nheight = $gh\nrefreshrate = 60\nvsync = false\n")
        } catch (_: Throwable) {
        }
        val tmpDir = File(ctx.filesDir, "tmp").apply { mkdirs() }

        // Check if user selected Vulkan 1.1+ (Zink + Venus) vs Auto/GLES (VirGL GLES 3.2 Zero-Copy)
        val reqMode = extraEnvOverrides["BLD_GRAPHICS_MODE"] ?: "Auto"
        val hasVenusIcd = File(mesaDir, "libvulkan_virtio.so").exists() && File(mesaDir, "libvulkan.so.1").exists()
        val wantVulkan = reqMode.contains("Vulkan", ignoreCase = true) && hasVenusIcd
        if (reqMode.contains("Vulkan", ignoreCase = true) && !hasVenusIcd) {
            log("[vulkan] libvulkan_virtio.so tapılmadı, VirGL GLES istifadə olunur.")
        }

        val virglSock = File(tmpDir, ".virgl_test")
        val useVirgl = startVirglServer(virglSock, extraEnvOverrides["BLD_GPU_SOCK"], wantVulkan, log)
        val useVulkan = useVirgl && wantVulkan

        val env = linkedMapOf(
            "HOME" to homeDir.absolutePath,
            "TMPDIR" to tmpDir.absolutePath,
            "BOX64_LOG" to "0",
            "BOX64_SHOWSEGV" to "1",
            "BOX64_SHOWBT" to "1",
            "BOX64_DYNAREC" to "1",
            "BOX64_DYNAREC_STRONGMEM" to "0",
            "BOX64_DYNAREC_WEAKBARRIER" to "2",
            "BOX64_DYNAREC_BIGBLOCK" to "3",
            "BOX64_DYNAREC_SAFEFLAGS" to "0",
            "BOX64_DYNAREC_FASTNAN" to "1",
            "BOX64_DYNAREC_FASTROUND" to "1",
            "BOX64_DYNAREC_CALLRET" to "2",
            "BOX64_DYNAREC_X87DOUBLE" to "0",
            "BOX64_DYNAREC_WAIT" to "1",
            "BOX64_DYNAREC_NATIVEFLAGS" to "1",
            "BOX64_DYNAREC_ALIGNED_ATOMICS" to "0",
            "BOX64_DYNAREC_VOLATILE_METADATA" to "1",
            "BOX64_DYNAREC_DIRTY" to "1",
            "BOX64_DYNAREC_PAUSE" to "1",
            "BOX64_DYNAREC_DIV0" to "0",
            "BOX64_RDTSC_1GHZ" to "1",
            "BOX64_MAXCPU" to "2",
            "BLD_GAME_W" to "1024",
            "BLD_GAME_H" to "768",
            "BOX64_BOX32" to "1",
            "BOX64_ALLOWMISSINGLIBS" to "1",
            "BOX64_EMULATED_LIBS" to "libSDL2-2.0.so.0",
            "BOX64_LD_LIBRARY_PATH" to "${sdlDir.absolutePath}:${stagedLibDir.absolutePath}:${x86Dir.absolutePath}",
            "SDL_AUDIODRIVER" to "dummy",
            "SDL_VIDEODRIVER" to "offscreen",
            "EGL_PLATFORM" to "surfaceless",
            "GALLIUM_DRIVER" to (if (useVulkan) "zink" else if (useVirgl) "virpipe" else "softpipe"),
            "LIBGL_ALWAYS_SOFTWARE" to "1",
            "LIBGL_DRIVERS_PATH" to File(mesaDir, "dri").absolutePath
        )
        if (useVulkan) {
            val icdJson = File(tmpDir, "virtio_icd.aarch64.json")
            val virtioPath = File(mesaDir, "libvulkan_virtio.so").absolutePath
            icdJson.writeText("{\"file_format_version\":\"1.0.0\",\"ICD\":{\"library_path\":\"$virtioPath\",\"api_version\":\"1.3.0\"}}")
            env["VTEST_SOCKET_NAME"] = virglSock.absolutePath
            env["VN_DEBUG"] = "vtest"
            env["VK_DRIVER_FILES"] = icdJson.absolutePath
            env["VK_ICD_FILENAMES"] = icdJson.absolutePath
            env["MESA_LOADER_DRIVER_OVERRIDE"] = "zink"
            env["MESA_NO_ERROR"] = "1"
            env["MESA_GLTHREAD"] = "false"
            env["BLD_ZERO_COPY"] = "0"
            log("[vulkan] Vulkan 1.1+ (Mesa Zink + Venus) aktivdir -> $virtioPath")
        } else if (useVirgl) {
            env["VTEST_SOCKET_NAME"] = virglSock.absolutePath
            env["MESA_NO_ERROR"] = "1"
            env["MESA_GLTHREAD"] = "false"
            if (!extraEnvOverrides["BLD_GPU_SOCK"].isNullOrEmpty()) {
                env["BLD_ZERO_COPY"] = "1"
            }
        } else {
            env["MESA_GL_VERSION_OVERRIDE"] = "3.3COMPAT"
            env["MESA_GLSL_VERSION_OVERRIDE"] = "330"
        }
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
            stopVirglServer(log)
            onDone()
        }
    }
}
