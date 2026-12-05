package com.kaitrexx.brutallegend

import android.graphics.Color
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
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/** Tam ekranlı Hardware GPU SurfaceView (Mərhələ 3B-2A). */
class GameActivity : AppCompatActivity(), SurfaceHolder.Callback {

    private lateinit var surfaceView: SurfaceView
    private lateinit var hudText: TextView

    private val rendering = AtomicBoolean(false)
    private var renderThread: Thread? = null
    private var gpuInfoLine: String = "GPU hazırlanır..."
    private var graphicsMode: String = "Auto"

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        graphicsMode = intent.getStringExtra(EXTRA_GRAPHICS_MODE) ?: "Auto"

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
            setPadding(24, 16, 24, 16)
            setBackgroundColor(0x99000000.toInt())
            gravity = Gravity.CENTER_VERTICAL
        }

        hudText = TextView(this).apply {
            setTextColor(0xFF80FF80.toInt())
            textSize = 12f
            text = "Brutal Legend Droid | Rejim: $graphicsMode | $gpuInfoLine"
        }

        val exitBtn = Button(this).apply {
            text = "Çıx"
            textSize = 12f
            setOnClickListener { finish() }
        }

        hudBar.addView(
            hudText,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        )
        hudBar.addView(
            exitBtn,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        root.addView(
            hudBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            )
        )

        setContentView(root)
        enableImmersiveMode()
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
            runOnUiThread {
                hudText.text = "3B-2A GPU Surface | $graphicsMode | $gpuInfoLine"
            }
            if (!info.startsWith("OK|")) {
                rendering.set(false)
                return@Thread
            }
            var frames = 0
            var lastTime = System.nanoTime()
            while (rendering.get()) {
                if (!NativeBridge.renderGpuFrame()) break
                frames++
                val now = System.nanoTime()
                if (now - lastTime >= 1_000_000_000L) {
                    val fps = frames
                    frames = 0
                    lastTime = now
                    runOnUiThread {
                        if (!isFinishing) {
                            hudText.text = "FPS: $fps | $graphicsMode | $gpuInfoLine"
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

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        // Növbəti addımda (3B-2B) resize hadisəsi GPU körpüsünə ötürüləcək
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        stopRenderThread()
    }

    override fun onDestroy() {
        stopRenderThread()
        super.onDestroy()
    }

    private fun stopRenderThread() {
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
    }
}
