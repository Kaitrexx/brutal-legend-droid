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
}
