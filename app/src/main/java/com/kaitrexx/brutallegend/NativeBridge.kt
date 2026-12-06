package com.kaitrexx.brutallegend

import android.view.Surface

/** JNI körpüsü (native-lib). Kitabxana yüklənməsə proqram crash vermir. */
object NativeBridge {
    val isLoaded: Boolean = try {
        System.loadLibrary("native-lib")
        true
    } catch (e: UnsatisfiedLinkError) {
        false
    }

    external fun getAbiInfo(): String
    external fun getVulkanApiVersion(): Int
    external fun getVulkanDetail(): String

    external fun inspectElf(path: String): String
    external fun inspectElfFd(fd: Int): String

    external fun startLogPipe(listener: LogListener): Boolean
    external fun stopLogPipe()
    external fun runPipeSelfTest()

    /** Mərhələ 3B/3C/4A: Hardware EGL/GLES3 Surface + IPC + real oyun FPS + input körpüsü. */
    external fun initGpuSurface(surface: Surface, socketPath: String): String
    external fun renderGpuFrame(): Boolean
    external fun getGameFrameCount(): Long
    external fun sendInputEvent(socketPath: String, type: Int, code: Int, value: Int)
    external fun destroyGpuSurface()
}
