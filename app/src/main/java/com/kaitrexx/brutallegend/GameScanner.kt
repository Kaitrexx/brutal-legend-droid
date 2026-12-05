package com.kaitrexx.brutallegend

import android.content.Context
import android.net.Uri
import androidx.documentfile.provider.DocumentFile
import java.io.File
import java.util.Locale

/** Oyun qovluğunu skan edir, Buddha.bin.x86-nı tapır və ELF analizini işə salır. */
object GameScanner {
    const val BINARY_NAME = "Buddha.bin.x86"

    data class Result(val found: Boolean, val summary: String)

    fun fallbackDir(ctx: Context): File? = ctx.getExternalFilesDir("game")

    fun formatSize(bytes: Long): String {
        val gb = bytes / (1024.0 * 1024.0 * 1024.0)
        return when {
            gb >= 1.0 -> String.format(Locale.US, "%.2f GB", gb)
            else -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
        }
    }

    /** Fon thread-dən çağırın. log() istənilən thread-dən çağırıla bilməlidir. */
    fun scan(ctx: Context, treeUri: Uri?, posixPath: String?, log: (String) -> Unit): Result {
        var last = Result(false, "Oyun qovluğu seçilməyib")
        var posixOk = false

        if (posixPath != null) {
            val dir = File(posixPath)
            if (dir.isDirectory && dir.list() != null) {
                posixOk = true
                log("Mənbə: seçilmiş qovluq, POSIX ($posixPath)")
                last = scanPosix(dir, "POSIX", log)
                if (last.found) return last
            } else {
                log("POSIX yola giriş yoxdur: $posixPath")
                log("Bütün fayllara giriş icazəsi verin (Mərhələ 3 üçün vacibdir).")
            }
        }

        if (!posixOk && treeUri != null) {
            log("Mənbə: seçilmiş qovluq, SAF ($treeUri)")
            last = scanSaf(ctx, treeUri, log)
            if (last.found) return last
        }

        val fb = fallbackDir(ctx)
        if (fb != null && fb.isDirectory) {
            log("Mənbə: app qovluğu (fallback) ${fb.absolutePath}")
            val r = scanPosix(fb, "fallback", log)
            if (r.found) return r
            if (posixPath == null && treeUri == null) last = r
        }
        return last
    }

    private fun scanPosix(root: File, label: String, log: (String) -> Unit): Result {
        var files = 0
        var bytes = 0L
        var bin: File? = null
        root.walkTopDown().onFail { _, _ -> }.forEach { f ->
            if (f.isFile) {
                files++
                bytes += f.length()
                if (bin == null && f.name == BINARY_NAME) bin = f
            }
        }
        log("[$label] $files fayl, ${formatSize(bytes)}")

        val found = bin
        if (found == null) {
            log("[$label] $BINARY_NAME tapılmadı")
            return Result(false, "$BINARY_NAME tapılmadı ($files fayl, ${formatSize(bytes)})")
        }
        log("Tapıldı: ${found.absolutePath} (${formatSize(found.length())})")
        if (!found.canRead()) {
            log("XƏTA: fayl oxuna bilmir (icazə yoxdur)")
            return Result(false, "$BINARY_NAME tapıldı, amma oxuna bilmir")
        }
        analyze(log) { NativeBridge.inspectElf(found.absolutePath) }
        return Result(true, "$BINARY_NAME tapıldı - $files fayl, ${formatSize(bytes)}")
    }

    private fun scanSaf(ctx: Context, uri: Uri, log: (String) -> Unit): Result {
        val root = DocumentFile.fromTreeUri(ctx, uri)
        if (root == null || !root.canRead()) {
            log("[SAF] qovluq oxuna bilmir (icazə itib? qovluğu yenidən seçin)")
            return Result(false, "SAF qovluğu oxuna bilmir")
        }
        var files = 0
        var bytes = 0L
        var bin: DocumentFile? = null

        fun walk(dir: DocumentFile) {
            for (c in dir.listFiles()) {
                if (c.isDirectory) {
                    walk(c)
                } else {
                    files++
                    bytes += c.length()
                    if (bin == null && c.name == BINARY_NAME) bin = c
                }
            }
        }
        walk(root)
        log("[SAF] $files fayl, ${formatSize(bytes)}")

        val found = bin
        if (found == null) {
            log("[SAF] $BINARY_NAME tapılmadı")
            return Result(false, "$BINARY_NAME tapılmadı ($files fayl, ${formatSize(bytes)})")
        }
        log("Tapıldı: ${found.uri} (${formatSize(found.length())})")
        analyze(log) {
            val pfd = ctx.contentResolver.openFileDescriptor(found.uri, "r")
            if (pfd == null) "XƏTA: fayl açılmadı" else pfd.use { NativeBridge.inspectElfFd(it.fd) }
        }
        return Result(true, "$BINARY_NAME tapıldı (SAF) - $files fayl, ${formatSize(bytes)}")
    }

    private fun analyze(log: (String) -> Unit, run: () -> String) {
        if (!NativeBridge.isLoaded) {
            log("ELF analizi mümkün deyil: native-lib yüklənməyib")
            return
        }
        log("ELF analizi:")
        val text = try {
            run()
        } catch (t: Throwable) {
            "XƏTA: ${t.message}"
        }
        text.lines().filter { it.isNotBlank() }.forEach { log("  $it") }
    }
}
