package com.kaitrexx.brutallegend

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

    /** 32-bit x86 ELF analizi (yol ilə). Çoxsətirli mətn qaytarır. */
    external fun inspectElf(path: String): String

    /** Eyni analiz, açıq fayl deskriptoru ilə (SAF üçün). */
    external fun inspectElfFd(fd: Int): String

    /** stdout/stderr-i pipe-a yönləndirir və hər sətri listener-ə ötürür. */
    external fun startLogPipe(listener: LogListener): Boolean
    external fun stopLogPipe()

    /** printf/fprintf(stderr) ilə pipe-ı yoxlayır. */
    external fun runPipeSelfTest()
}
