package com.kaitrexx.brutallegend

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.os.PerformanceHintManager
import android.os.Process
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

/** Tam ekranlı Hardware GPU SurfaceView + VirGL/Box64 + Tam Multi-Touch Virtual Gamepad (Mərhələ 4D). */
class GameActivity : AppCompatActivity(), SurfaceHolder.Callback {

    private lateinit var surfaceView: SurfaceView
    private lateinit var touchOverlay: TouchControllerView
    private lateinit var hudText: TextView
    private lateinit var logOverlayScroll: ScrollView
    private lateinit var logOverlayText: TextView
    private lateinit var box64Runner: Box64Runner
    private val audioServer = AudioServer()
    private lateinit var perfMonitor: PerfMonitor

    private val gameExecutor = Executors.newSingleThreadExecutor()
    private val rendering = AtomicBoolean(false)
    private val gameStarted = AtomicBoolean(false)
    private var renderThread: Thread? = null

    private var gpuInfoLine: String = "GPU hazırlanır..."
    private var graphicsMode: String = "Auto"
    private var gameDirPath: String? = null
    private var autoLogEnabled: Boolean = true
    private var fpsLimit: Int = 30
    private var gameW: Int = 1024
    private var gameH: Int = 768
    private var inputSockPath: String = ""
    private var logWriter: BufferedWriter? = null
    private val logLock = Any()
    private val recentLogs = ArrayDeque<String>(120)

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        box64Runner = Box64Runner(this)
        perfMonitor = PerfMonitor(this)
        try {
            window.setSustainedPerformanceMode(true)
        } catch (_: Throwable) {
        }

        graphicsMode = intent.getStringExtra(EXTRA_GRAPHICS_MODE) ?: "Auto"
        gameDirPath = intent.getStringExtra(EXTRA_GAME_DIR)
        autoLogEnabled = intent.getBooleanExtra(EXTRA_AUTO_LOG, true)
        fpsLimit = intent.getIntExtra(EXTRA_FPS_LIMIT, 30)
        gameW = intent.getIntExtra(EXTRA_GAME_W, 1024)
        gameH = intent.getIntExtra(EXTRA_GAME_H, 768)
        val tmpDir = File(filesDir, "tmp").apply { mkdirs() }
        inputSockPath = File(tmpDir, "bld_input.sock").absolutePath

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

        // Vahid tam multi-touch qatı: eyni anda bir neçə düymə + kamera sürüşdürmə (sıfır bloklama!)
        touchOverlay = TouchControllerView(this) { type, code, value ->
            sendInput(type, code, value)
        }
        root.addView(
            touchOverlay,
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
                touchOverlay.showButtons = !touchOverlay.showButtons
                touchOverlay.invalidate()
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

            try {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
            } catch (_: Throwable) {
            }
            var hintSession: PerformanceHintManager.Session? = null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                try {
                    val phm = getSystemService(PerformanceHintManager::class.java)
                    val targetNs = if (fpsLimit == 60) 16_666_666L else 33_333_333L
                    hintSession = phm?.createHintSession(intArrayOf(Process.myTid()), targetNs)
                    if (hintSession != null) {
                        appendGameLog("[perf] ADPF PerformanceHintSession aktiv (hədəf=${targetNs / 1_000_000L}ms)")
                    }
                } catch (_: Throwable) {
                }
            }

            var uiFrames = 0
            var secTicks = 0
            var lastGameFrames = NativeBridge.getGameFrameCount()
            var lastTime = System.nanoTime()
            while (rendering.get()) {
                val t0 = System.nanoTime()
                if (!NativeBridge.renderGpuFrame()) break
                val t1 = System.nanoTime()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && hintSession != null) {
                    try {
                        hintSession.reportActualWorkDuration((t1 - t0).coerceAtLeast(1_000_000L))
                    } catch (_: Throwable) {
                    }
                }
                uiFrames++
                val dtNs = t1 - lastTime
                if (dtNs >= 1_000_000_000L) {
                    val curGameFrames = NativeBridge.getGameFrameCount()
                    val gameFps = (curGameFrames - lastGameFrames) * 1_000_000_000.0 / dtNs
                    lastGameFrames = curGameFrames
                    val uiFps = uiFrames
                    uiFrames = 0
                    lastTime = t1
                    secTicks++

                    val snap = perfMonitor.sample(box64Runner.getBox64Pid(), box64Runner.getVirglPid())
                    if (secTicks % 5 == 0) {
                        appendGameLog(snap.logLine())
                    }
                    val gameFpsStr = String.format(Locale.US, "%.1f", gameFps)
                    val sysStr = snap.hudSuffix()
                    runOnUiThread {
                        if (!isFinishing) {
                            val limTag = if (fpsLimit > 0) "/$fpsLimit" else ""
                            hudText.text = "$gameFpsStr$limTag FPS | $sysStr"
                        }
                    }
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                try {
                    hintSession?.close()
                } catch (_: Throwable) {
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
            "BLD_READBACK_WIDTH" to "1024",
            "BLD_FPS_LIMIT" to fpsLimit.toString(),
            "BLD_GAME_W" to gameW.toString(),
            "BLD_GAME_H" to gameH.toString(),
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
        renderThread?.join(1500)
        renderThread = null
    }

    /** Eyni anda sınırsız barmaqla düymə + kamera sürüşdürməni dəstəkləyən vahid toxunma qatı. */
    private class TouchControllerView(
        context: Context,
        private val onEvent: (type: Int, code: Int, value: Int) -> Unit
    ) : View(context) {

        private data class PadBtn(
            val label: String,
            val code: Int,
            val isMouse: Boolean,
            val isDpad: Boolean,
            val color: Int,
            val rect: RectF = RectF(),
            var holdCount: Int = 0
        )

        var showButtons: Boolean = true

        private val density = resources.displayMetrics.density
        private fun dp(v: Float): Float = v * density

        private val buttons = listOf(
            PadBtn("W ↑", SC_W, false, true, 0x66222222),
            PadBtn("A ←", SC_A, false, true, 0x66222222),
            PadBtn("S ↓", SC_S, false, true, 0x66222222),
            PadBtn("D →", SC_D, false, true, 0x66222222),
            PadBtn("SHIFT", SC_LSHIFT, false, false, 0x66222222),
            PadBtn("ESC", SC_ESCAPE, false, false, 0x77552222),
            PadBtn("E", SC_E, false, false, 0x77334466),
            PadBtn("ENTER", SC_RETURN, false, false, 0x88226633.toInt()),
            PadBtn("BALTA", 1, true, false, 0x88772222.toInt()),
            PadBtn("GİTARA", 3, true, false, 0x88664411.toInt()),
            PadBtn("SPACE", SC_SPACE, false, false, 0x77224466)
        )

        // pointerId -> button index (0..buttons.lastIndex) və ya -1 (kamera sürüşdürmə)
        private val pointerMap = HashMap<Int, Int>()
        private val lookLastX = HashMap<Int, Float>()
        private val lookLastY = HashMap<Int, Float>()
        private var accumDx = 0f
        private var accumDy = 0f
        private var lastLookFlushMs = 0L

        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = dp(1.5f)
        }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = dp(12f)
            typeface = Typeface.DEFAULT_BOLD
            textAlign = Paint.Align.CENTER
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            val fw = w.toFloat()
            val fh = h.toFloat()
            val gap = dp(8f)
            val kw = dp(58f)
            val kh = dp(50f)
            val padL = dp(16f)
            val padR = dp(16f)
            val padB = dp(18f)

            // Sol D-Pad + SHIFT/ESC
            val lowH = dp(42f)
            val yLow = fh - padB - lowH
            val yMid = yLow - gap - kh
            val yTop = yMid - gap - kh

            // A, S, D
            buttons[1].rect.set(padL, yMid, padL + kw, yMid + kh)
            buttons[2].rect.set(padL + kw + gap, yMid, padL + 2 * kw + gap, yMid + kh)
            buttons[3].rect.set(padL + 2 * (kw + gap), yMid, padL + 3 * kw + 2 * gap, yMid + kh)
            // W (S-in üstündə)
            buttons[0].rect.set(padL + kw + gap, yTop, padL + 2 * kw + gap, yTop + kh)
            // SHIFT & ESC
            val shW = dp(86f)
            val escW = dp(68f)
            buttons[4].rect.set(padL + dp(6f), yLow, padL + dp(6f) + shW, yLow + lowH)
            buttons[5].rect.set(padL + dp(6f) + shW + gap, yLow, padL + dp(6f) + shW + gap + escW, yLow + lowH)

            // Sağ fəaliyyət düymələri
            val spW = dp(74f)
            val gtW = dp(74f)
            val blW = dp(70f)
            val entW = dp(78f)
            val eW = dp(58f)

            val yBotR = fh - padB - kh
            val yTopR = yBotR - gap - kh

            val xSpace = fw - padR - spW
            val xGit = xSpace - gap - gtW
            val xBalta = xGit - gap - blW
            buttons[10].rect.set(xSpace, yBotR, xSpace + spW, yBotR + kh)
            buttons[9].rect.set(xGit, yBotR, xGit + gtW, yBotR + kh)
            buttons[8].rect.set(xBalta, yBotR, xBalta + blW, yBotR + kh)

            val xEnt = fw - padR - entW
            val xE = xEnt - gap - eW
            buttons[7].rect.set(xEnt, yTopR, xEnt + entW, yTopR + kh)
            buttons[6].rect.set(xE, yTopR, xE + eW, yTopR + kh)
        }

        override fun onDraw(canvas: Canvas) {
            if (!showButtons) return
            val r = dp(12f)
            val fm = textPaint.fontMetrics
            val textOffY = -(fm.ascent + fm.descent) * 0.5f
            for (b in buttons) {
                val pressed = b.holdCount > 0
                fillPaint.color = if (pressed) 0xAAFF5522.toInt() else b.color
                strokePaint.color = if (pressed) 0xFFFFFFFF.toInt() else 0x88FFFFFF.toInt()
                canvas.drawRoundRect(b.rect, r, r, fillPaint)
                canvas.drawRoundRect(b.rect, r, r, strokePaint)
                canvas.drawText(b.label, b.rect.centerX(), b.rect.centerY() + textOffY, textPaint)
            }
        }

        private fun hitTestButton(x: Float, y: Float, dpadOnly: Boolean = false): Int {
            if (!showButtons) return -1
            val slop = dp(6f)
            for (i in buttons.indices) {
                if (dpadOnly && !buttons[i].isDpad) continue
                val rc = buttons[i].rect
                if (x >= rc.left - slop && x <= rc.right + slop &&
                    y >= rc.top - slop && y <= rc.bottom + slop) {
                    return i
                }
            }
            return -1
        }

        private fun pressButton(idx: Int) {
            val b = buttons[idx]
            if (b.holdCount == 0) {
                onEvent(if (b.isMouse) EVT_MOUSE_BTN_DOWN else EVT_KEY_DOWN, b.code, 0)
            }
            b.holdCount++
            invalidate()
        }

        private fun releaseButton(idx: Int) {
            val b = buttons[idx]
            if (b.holdCount > 0) {
                b.holdCount--
                if (b.holdCount == 0) {
                    onEvent(if (b.isMouse) EVT_MOUSE_BTN_UP else EVT_KEY_UP, b.code, 0)
                }
                invalidate()
            }
        }

        private fun flushLook(force: Boolean) {
            val now = System.currentTimeMillis()
            if (!force && now - lastLookFlushMs < 16L) return
            val dx = accumDx.toInt()
            val dy = accumDy.toInt()
            if (dx != 0 || dy != 0) {
                onEvent(EVT_MOUSE_REL, dx, dy)
                accumDx -= dx
                accumDy -= dy
                lastLookFlushMs = now
            }
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(ev: MotionEvent): Boolean {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                    val idx = ev.actionIndex
                    val pid = ev.getPointerId(idx)
                    val x = ev.getX(idx)
                    val y = ev.getY(idx)
                    val hit = hitTestButton(x, y)
                    if (hit >= 0) {
                        pointerMap[pid] = hit
                        pressButton(hit)
                    } else {
                        pointerMap[pid] = -1
                        lookLastX[pid] = x
                        lookLastY[pid] = y
                    }
                }
                MotionEvent.ACTION_MOVE -> {
                    var movedLook = false
                    for (i in 0 until ev.pointerCount) {
                        val pid = ev.getPointerId(i)
                        val target = pointerMap[pid] ?: continue
                        val x = ev.getX(i)
                        val y = ev.getY(i)
                        if (target == -1) {
                            val lx = lookLastX[pid] ?: x
                            val ly = lookLastY[pid] ?: y
                            accumDx += (x - lx) * 2.4f
                            accumDy += (y - ly) * 2.4f
                            lookLastX[pid] = x
                            lookLastY[pid] = y
                            movedLook = true
                        } else if (buttons[target].isDpad) {
                            // Sol barmağı D-Pad üstündə sürüşdürəndə W/A/S/D arası rahat keçid
                            val newHit = hitTestButton(x, y, dpadOnly = true)
                            if (newHit >= 0 && newHit != target) {
                                releaseButton(target)
                                pointerMap[pid] = newHit
                                pressButton(newHit)
                            }
                        }
                    }
                    if (movedLook) flushLook(false)
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                    val idx = ev.actionIndex
                    val pid = ev.getPointerId(idx)
                    val target = pointerMap.remove(pid)
                    if (target != null && target >= 0) {
                        releaseButton(target)
                    } else if (target == -1) {
                        lookLastX.remove(pid)
                        lookLastY.remove(pid)
                        flushLook(true)
                    }
                }
                MotionEvent.ACTION_CANCEL -> {
                    for ((_, target) in pointerMap) {
                        if (target >= 0) releaseButton(target)
                    }
                    pointerMap.clear()
                    lookLastX.clear()
                    lookLastY.clear()
                    flushLook(true)
                }
            }
            return true
        }
    }

    companion object {
        const val EXTRA_GRAPHICS_MODE = "graphics_mode"
        const val EXTRA_GAME_DIR = "game_dir"
        const val EXTRA_AUTO_LOG = "auto_log"
        const val EXTRA_FPS_LIMIT = "fps_limit"
        const val EXTRA_GAME_W = "game_w"
        const val EXTRA_GAME_H = "game_h"

        private const val EVT_KEY_DOWN = 1
        private const val EVT_KEY_UP = 2
        private const val EVT_MOUSE_REL = 3
        private const val EVT_MOUSE_BTN_DOWN = 4
        private const val EVT_MOUSE_BTN_UP = 5

        // SDL2 USB HID scancodes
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
