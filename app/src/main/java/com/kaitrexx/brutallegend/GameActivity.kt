package com.kaitrexx.brutallegend

import android.graphics.Color
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.io.BufferedWriter
import java.io.File
import java.io.FileWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** Tam ekranlı Hardware GPU SurfaceView + Box64 oyun başladıcısı + avtomatik log (Mərhələ 3B-2B). */
class GameActivity : AppCompatActivity(), SurfaceHolder.Callback {

    private lateinit var surfaceView: SurfaceView
    private lateinit var hudText: TextView
    private lateinit var logOverlayScroll: ScrollView
    private lateinit var logOverlayText: TextView
    private lateinit var box64Runner: Box64Runner

    private val gameExecutor = Executors.newSingleThreadExecutor()
    private val rendering = AtomicBoolean(false)
    private val gameStarted = AtomicBoolean(false)
    private var renderThread: Thread? = null

    private var gpuInfoLine: String = "GPU hazırlanır..."
    private var graphicsMode: String = "Auto"
    private var gameDirPath: String? = null
    private var autoLogEnabled: Boolean = true
    private var logWriter: BufferedWriter? = null
    private val logLock = Any()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        box64Runner = Box64Runner(this)

        graphicsMode = intent.getStringExtra(EXTRA_GRAPHICS_MODE) ?: "Auto"
        gameDirPath = intent.getStringExtra(EXTRA_GAME_DIR)
        autoLogEnabled = intent.getBooleanExtra(EXTRA_AUTO_LOG, true)

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        surfaceView = SurfaceView(this)
        surfaceView.holder.addCallback(this)
        root.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val hudBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(20, 12, 20, 12)
            setBackgroundColor(0x99000000.toInt())
            gravity = Gravity.CENTER_VERTICAL
        }

        hudText = TextView(this).apply {
            setTextColor(0xFF80FF80.toInt())
            textSize = 12f
            text = "Brutal Legend Droid | $graphicsMode | $gpuInfoLine"
        }

        val toggleLogBtn = Button(this).apply {
            text = "Log"
            textSize = 11f
            setOnClickListener {
                logOverlayScroll.visibility =
                    if (logOverlayScroll.visibility == View.VISIBLE) View.GONE else View.VISIBLE
            }
        }

        val exitBtn = Button(this).apply {
            text = "Çıx"
            textSize = 11f
            setOnClickListener { finish() }
        }

        hudBar.addView(hudText, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        hudBar.addView(toggleLogBtn, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))
        hudBar.addView(exitBtn, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        root.addView(
            hudBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            )
        )

        logOverlayText = TextView(this).apply {
            setTextColor(0xFFCCFFCC.toInt())
            textSize = 11f
            typeface = Typeface.MONOSPACE
            setPadding(16, 10, 16, 10)
        }
        logOverlayScroll = ScrollView(this).apply {
            setBackgroundColor(0xB0000000.toInt())
            visibility = if (autoLogEnabled) View.VISIBLE else View.GONE
            addView(logOverlayText)
        }
        root.addView(
            logOverlayScroll,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                320,
                Gravity.BOTTOM
            )
        )

        setContentView(root)
        enableImmersiveMode()
        openAutoLogFile()
        appendGameLog("GameActivity açıldı (rejim=$graphicsMode, autoLog=$autoLogEnabled)")
    }

    private fun openAutoLogFile() {
        if (!autoLogEnabled) return
        val baseDir = gameDirPath?.let { File(it) }?.takeIf { it.isDirectory }
            ?: GameScanner.fallbackDir(this)
            ?: getExternalFilesDir("logs")
            ?: return
        try {
            val logDir = File(baseDir, "log").apply { mkdirs() }
            val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
            val logFile = File(logDir, "game_$stamp.txt")
            synchronized(logLock) {
                logWriter = BufferedWriter(FileWriter(logFile, true))
            }
            appendGameLog("Avtomatik log faylı: ${logFile.absolutePath}")
        } catch (t: Throwable) {
            appendGameLog("Avtomatik log faylı açıla bilmədi: ${t.message}")
        }
    }

    private fun appendGameLog(msg: String) {
        val time = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        val line = "$time > $msg"
        synchronized(logLock) {
            try {
                logWriter?.apply {
                    write(line)
                    newLine()
                    flush()
                }
            } catch (_: Throwable) {
            }
        }
        runOnUiThread {
            if (isFinishing || !::logOverlayText.isInitialized) return@runOnUiThread
            logOverlayText.append("$line\n")
            if (logOverlayText.length() > 40_000) {
                logOverlayText.text = logOverlayText.text.takeLast(30_000)
            }
            logOverlayScroll.post { logOverlayScroll.fullScroll(View.FOCUS_DOWN) }
        }
    }

    private fun enableImmersiveMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { c ->
                c.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                c.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
            )
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (!NativeBridge.isLoaded) {
            hudText.text = "XƏTA: native-lib yüklənməyib"
            return
        }
        val tmpDir = File(filesDir, "tmp").apply { mkdirs() }
        val sockPath = File(tmpDir, "bld_gpu.sock").absolutePath

        rendering.set(true)
        renderThread = Thread {
            val info = NativeBridge.initGpuSurface(holder.surface, sockPath)
            gpuInfoLine = info
            appendGameLog("GPU Surface: $info")
            runOnUiThread {
                hudText.text = "$graphicsMode | $gpuInfoLine"
            }
            if (!info.startsWith("OK|")) {
                rendering.set(false)
                return@Thread
            }

            if (gameStarted.compareAndSet(false, true)) {
                launchGameProcess(sockPath)
            }

            var uiFrames = 0
            var lastGameFrames = NativeBridge.getGameFrameCount()
            var lastTime = System.nanoTime()
            while (rendering.get()) {
                if (!NativeBridge.renderGpuFrame()) break
                uiFrames++
                val now = System.nanoTime()
                val dtNs = now - lastTime
                if (dtNs >= 1_000_000_000L) {
                    val curGameFrames = NativeBridge.getGameFrameCount()
                    val gameFps = (curGameFrames - lastGameFrames) * 1_000_000_000.0 / dtNs
                    lastGameFrames = curGameFrames
                    val uiFps = uiFrames
                    uiFrames = 0
                    lastTime = now
                    val gameFpsStr = String.format(Locale.US, "%.1f", gameFps)
                    runOnUiThread {
                        if (!isFinishing) {
                            hudText.text = "Game: $gameFpsStr FPS (UI: $uiFps) | $graphicsMode | $gpuInfoLine"
                        }
                    }
                }
            }
            NativeBridge.destroyGpuSurface()
        }.apply {
            name = "BLGpuRenderThread"
            start()
        }
    }

    private fun launchGameProcess(sockPath: String) {
        val dirPath = gameDirPath ?: GameScanner.fallbackDir(this)?.absolutePath
        if (dirPath == null) {
            appendGameLog("Oyun qovluğu seçilməyib — əsas ekrandan seçin.")
            return
        }
        val extra = mapOf(
            "BLD_GPU_SOCK" to sockPath,
            "BLD_GRAPHICS_MODE" to graphicsMode,
            "BLD_WIDTH" to surfaceView.width.coerceAtLeast(640).toString(),
            "BLD_HEIGHT" to surfaceView.height.coerceAtLeast(360).toString()
        )
        gameExecutor.execute {
            box64Runner.runGameTest(
                gameDir = File(dirPath),
                extraEnvOverrides = extra,
                log = { msg -> appendGameLog(msg) },
                onDone = { appendGameLog("Oyun prosesi sonlandı.") }
            )
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        appendGameLog("Surface ölçüsü: ${width}x${height}")
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        stopAll()
    }

    override fun onDestroy() {
        stopAll()
        synchronized(logLock) {
            try {
                logWriter?.close()
            } catch (_: Throwable) {
            }
            logWriter = null
        }
        gameExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun stopAll() {
        box64Runner.stop { msg -> appendGameLog(msg) }
        rendering.set(false)
        try {
            renderThread?.join(1000)
        } catch (_: InterruptedException) {
        }
        renderThread = null
    }

    companion object {
        const val EXTRA_GRAPHICS_MODE = "graphics_mode"
        const val EXTRA_GAME_DIR = "game_dir"
        const val EXTRA_AUTO_LOG = "auto_log"
    }
}
