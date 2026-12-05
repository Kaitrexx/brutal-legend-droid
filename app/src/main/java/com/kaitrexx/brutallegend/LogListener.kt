package com.kaitrexx.brutallegend

/** Native thread-dən (stdout/stderr pipe) gələn sətirlər üçün JNI callback. */
interface LogListener {
    fun onNativeLog(line: String)
}
