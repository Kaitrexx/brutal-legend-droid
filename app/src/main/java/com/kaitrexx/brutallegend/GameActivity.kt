package com.kaitrexx.brutallegend

import android.annotation.SuppressLint
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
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

/** Tam ekranlı Hardware GPU SurfaceView + VirGL/Box64 + Virtual Gamepad + Real FPS (Mərhələ 4A). */
class GameActivity : AppCompatActivity(), SurfaceHolder.Callback {

    private lateinit var surfaceView: SurfaceView
    private lateinit var hudText: TextView
    private lateinit var logOverlayScroll: ScrollView
    private lateinit var logOverlayText: TextView
    private lateinit var gamepadOverlay: FrameLayout
    private lateinit var box64Runner: Box64Runner
    private val audioServer = AudioServer()

    private val gameExecutor = Executors.newSingleThreadExecutor()
    private val rendering = AtomicBoolean(false)
    private val gameStarted = AtomicBoolean(false)
    private var renderThread: Thread? = null

    private var gpuInfoLine: String = "GPU hazırlanır..."
    private var graphicsMode: String = "Auto"
    private var gameDirPath: String? = null
    private var autoLogEnabled: Boolean = true
    private var inputSockPath: String = ""
    private var logWriter: BufferedWriter? = null
    private val logLock = Any()

    private var lastTouchX = 0f
    private var lastTouchY = 0f
    private var lookPointerId = -1
    private var accumLookX = 0f
    private var accumLookY = 0f
    private var lastLookSendMs = 0L
    private val recentLogs = ArrayDeque<String>(120)

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        box64Runner = Box64Runner(this)

        graphicsMode = intent.getStringExtra(EXTRA_GRAPHICS_MODE) ?: "Auto"
        gameDirPath = intent.getStringExtra(EXTRA_GAME_DIR)
        autoLogEnabled = intent.getBooleanExtra(EXTRA_AUTO_LOG, true)
        val tmpDir = File(filesDir, "tmp").apply { mkdirs() }
        inputSockPath = File(tmpDir, "bld_input.sock").absolutePath

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        surfaceView = SurfaceView(this)
        surfaceView.holder.addCallback(this)
        // Ekranda barmaq sürüşdürmə = kamera (mouse look, 20ms birləşdirilmiş, gecikməsiz)
        surfaceView.setOnTouchListener { _, ev ->
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                    if (lookPointerId == -1) {
                        val idx = ev.actionIndex
                        lookPointerId = ev.getPointerId(idx)
                        lastTouchX = ev.getX(idx)
                        lastTouchY = ev.getY(idx)
                        accumLookX = 0f
                        accumLookY = 0f
                        lastLookSendMs = 0L
                    }
                }
                MotionEvent.ACTION_MOVE -> {
                    if (lookPointerId != -1) {
                        val idx = ev.findPointerIndex(lookPointerId)
                        if (idx >= 0) {
                            val nx = ev.getX(idx)
                            val ny = ev.getY(idx)
                            accumLookX += (nx - lastTouchX) * 2.2f
                            accumLookY += (ny - lastTouchY) * 2.2f
                            lastTouchX = nx
                            lastTouchY = ny
                            val now = System.currentTimeMillis()
                            if (now - lastLookSendMs >= 20L) {
                                val dx = accumLookX.toInt()
                                val dy = accumLookY.toInt()
                                if (dx != 0 || dy != 0) {
                                    sendInput(EVT_MOUSE_REL, dx, dy)
                                    accumLookX -= dx
                                    accumLookY -= dy
                                    lastLookSendMs = now
                                }
                            }
                        }
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_CANCEL -> {
                    val idx = ev.actionIndex
                    if (ev.actionMasked == MotionEvent.ACTION_CANCEL || ev.getPointerId(idx) == lookPointerId) {
                        val dx = accumLookX.toInt()
                        val dy = accumLookY.toInt()
                        if (dx != 0 || dy != 0) sendInput(EVT_MOUSE_REL, dx, dy)
                        accumLookX = 0f
                        accumLookY = 0f
                        lookPointerId = -1
                    }
                }
            }
            true
        }
        root.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        // Virtual toxunma idarəetmə qatı
        gamepadOverlay = buildGamepadOverlay()
        root.addView(
            gamepadOverlay,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        val hudBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(16, 8, 16, 8)
            setBackgroundColor(0x99000000.toInt())
            gravity = Gravity.CENTER_VERTICAL
        }

        hudText = TextView(this).apply {
            setTextColor(0xFF80FF80.toInt())
            textSize = 11.5f
            text = "Brutal Legend Droid | $graphicsMode | $gpuInfoLine"
        }

        val togglePadBtn = Button(this).apply {
            text = "Pad"
            textSize = 11f
            setOnClickListener {
                gamepadOverlay.visibility =
                    if (gamepadOverlay.visibility == View.VISIBLE) View.GONE else View.VISIBLE
            }
        }

        val toggleLogBtn = Button(this).apply {
            text = "Log"
            textSize = 11f
            setOnClickListener {
                val show = logOverlayScroll.visibility != View.VISIBLE
                logOverlayScroll.visibility = if (show) View.VISIBLE else View.GONE
                if (show) {
                    val snap = synchronized(logLock) { recentLogs.joinToString("\n") }
                    logOverlayText.text = if (snap.isEmpty()) "" else "$snap\n"
                    logOverlayScroll.post { logOverlayScroll.fullScroll(View.FOCUS_DOWN) }
                }
            }
        }

        val exitBtn = Button(this).apply {
            text = "Çıx"
            textSize = 11f
            setOnClickListener { finish() }
        }

        hudBar.addView(hudText, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        hudBar.addView(togglePadBtn, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT))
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
            textSize = 10.5f
            typeface = Typeface.MONOSPACE
            setPadding(14, 8, 14, 8)
        }
        logOverlayScroll = ScrollView(this).apply {
            setBackgroundColor(0xA0000000.toInt())
            visibility = View.GONE
            addView(logOverlayText)
        }
        root.addView(
            logOverlayScroll,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                220,
                Gravity.BOTTOM
            )
        )

        setContentView(root)
        enableImmersiveMode()
        openAutoLogFile()
        appendGameLog("GameActivity açıldı (rejim=$graphicsMode, autoLog=$autoLogEnabled)")
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    @SuppressLint("ClickableViewAccessibility")
    private fun makePadKey(
        label: String,
        scancode: Int,
        isMouseBtn: Boolean = false,
        bgColor: Int = 0x66222222,
        wDp: Int = 56,
        hDp: Int = 48
    ): TextView {
        val bgNormal = GradientDrawable().apply {
            setColor(bgColor)
            cornerRadius = dp(12).toFloat()
            setStroke(dp(1), 0x88FFFFFF.toInt())
        }
        val bgPressed = GradientDrawable().apply {
            setColor(0xAAFF5522.toInt())
            cornerRadius = dp(12).toFloat()
            setStroke(dp(2), 0xFFFFFFFF.toInt())
        }
        return TextView(this).apply {
            text = label
            setTextColor(Color.WHITE)
            textSize = 12f
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            background = bgNormal
            layoutParams = LinearLayout.LayoutParams(dp(wDp), dp(hDp)).apply {
                setMargins(dp(4), dp(4), dp(4), dp(4))
            }
            setOnTouchListener { v, ev ->
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        v.background = bgPressed
                        if (isMouseBtn) sendInput(EVT_MOUSE_BTN_DOWN, scancode, 0)
                        else sendInput(EVT_KEY_DOWN, scancode, 0)
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        v.background = bgNormal
                        if (isMouseBtn) sendInput(EVT_MOUSE_BTN_UP, scancode, 0)
                        else sendInput(EVT_KEY_UP, scancode, 0)
                    }
                }
                true
            }
        }
    }

    private fun buildGamepadOverlay(): FrameLayout {
        val overlay = FrameLayout(this)

        // Sol tərəf: WASD / Hərəkət & Menyu D-Pad
        val leftCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(14), 0, 0, dp(18))
        }
        val rowTop = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        rowTop.addView(makePadKey("W ↑", SC_W))
        val rowMid = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        rowMid.addView(makePadKey("A ←", SC_A))
        rowMid.addView(makePadKey("S ↓", SC_S))
        rowMid.addView(makePadKey("D →", SC_D))
        val rowLow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        rowLow.addView(makePadKey("SHIFT", SC_LSHIFT, wDp = 82, hDp = 40))
        rowLow.addView(makePadKey("ESC", SC_ESCAPE, bgColor = 0x77552222, wDp = 64, hDp = 40))
        leftCol.addView(rowTop)
        leftCol.addView(rowMid)
        leftCol.addView(rowLow)

        overlay.addView(
            leftCol,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.START
            )
        )

        // Sağ tərəf: Enter (Skip/OK), Space (Tullan), Balta (LMB), Gitara (RMB), E (Fəaliyyət)
        val rightCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.END
            setPadding(0, 0, dp(14), dp(18))
        }
        val actTop = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.END }
        actTop.addView(makePadKey("E", SC_E, bgColor = 0x77334466))
        actTop.addView(makePadKey("ENTER", SC_RETURN, bgColor = 0x88226633.toInt(), wDp = 76))
        val actBot = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.END }
        actBot.addView(makePadKey("BALTA", 1, isMouseBtn = true, bgColor = 0x88772222.toInt(), wDp = 68))
        actBot.addView(makePadKey("GİTARA", 3, isMouseBtn = true, bgColor = 0x88664411.toInt(), wDp = 72))
        actBot.addView(makePadKey("SPACE", SC_SPACE, bgColor = 0x77224466, wDp = 72))
        rightCol.addView(actTop)
        rightCol.addView(actBot)

        overlay.addView(
            rightCol,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.END
            )
        )

        return overlay
    }

    private fun sendInput(type: Int, code: Int, value: Int) {
        if (NativeBridge.isLoaded && inputSockPath.isNotEmpty()) {
            NativeBridge.sendInputEvent(inputSockPath, type, code, value)
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val sc = when (event.keyCode) {
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_W -> SC_W
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_S -> SC_S
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_A -> SC_A
            KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_D -> SC_D
            KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_BUTTON_START -> SC_RETURN
            KeyEvent.KEYCODE_SPACE -> SC_SPACE
            KeyEvent.KEYCODE_BUTTON_B, KeyEvent.KEYCODE_ESCAPE -> SC_ESCAPE
            KeyEvent.KEYCODE_BUTTON_Y, KeyEvent.KEYCODE_E -> SC_E
            KeyEvent.KEYCODE_BUTTON_L1, KeyEvent.KEYCODE_SHIFT_LEFT -> SC_LSHIFT
            KeyEvent.KEYCODE_BUTTON_X -> {
                if (event.action == KeyEvent.ACTION_DOWN) sendInput(EVT_MOUSE_BTN_DOWN, 1, 0)
                else if (event.action == KeyEvent.ACTION_UP) sendInput(EVT_MOUSE_BTN_UP, 1, 0)
                return true
            }
            else -> 0
        }
        if (sc != 0) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                sendInput(EVT_KEY_DOWN, sc, 0)
            } else if (event.action == KeyEvent.ACTION_UP) {
                sendInput(EVT_KEY_UP, sc, 0)
            }
            return true
        }
        return super.dispatchKeyEvent(event)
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
            if (recentLogs.size >= 120) recentLogs.removeFirst()
            recentLogs.addLast(line)
            try {
                logWriter?.apply {
                    write(line)
                    newLine()
                    flush()
                }
            } catch (_: Throwable) {
            }
        }
        if (::logOverlayScroll.isInitialized && logOverlayScroll.visibility == View.VISIBLE) {
            runOnUiThread {
                if (isFinishing || logOverlayScroll.visibility != View.VISIBLE) return@runOnUiThread
                logOverlayText.append("$line\n")
                if (logOverlayText.length() > 24_000) {
                    logOverlayText.text = logOverlayText.text.takeLast(16_000)
                }
                logOverlayScroll.post { logOverlayScroll.fullScroll(View.FOCUS_DOWN) }
            }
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
        val audioPort = audioServer.start { msg -> appendGameLog(msg) }
        val extra = mutableMapOf(
            "BLD_GPU_SOCK" to sockPath,
            "BLD_INPUT_SOCK" to inputSockPath,
            "BLD_READBACK_WIDTH" to "512",
            "BLD_GRAPHICS_MODE" to graphicsMode,
            "BLD_WIDTH" to surfaceView.width.coerceAtLeast(640).toString(),
            "BLD_HEIGHT" to surfaceView.height.coerceAtLeast(360).toString()
        )
        if (audioPort > 0) extra["BLD_AUDIO_PORT"] = audioPort.toString()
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
        audioServer.stop()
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

        private const val EVT_KEY_DOWN = 1
        private const val EVT_KEY_UP = 2
        private const val EVT_MOUSE_REL = 3
        private const val EVT_MOUSE_BTN_DOWN = 4
        private const val EVT_MOUSE_BTN_UP = 5

        // SDL2 Scancodes
        private const val SC_A = 4
        private const val SC_D = 7
        private const val SC_E = 8
        private const val SC_S = 22
        private const val SC_W = 26
        private const val SC_RETURN = 40
        private const val SC_ESCAPE = 41
        private const val SC_SPACE = 44
        private const val SC_LSHIFT = 225
    }
}
