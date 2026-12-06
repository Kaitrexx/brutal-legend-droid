package com.kaitrexx.brutallegend

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

/** ALSA shim (libasound.so.2) tərəfindən 127.0.0.1 ilə göndərilən S16_LE PCM səsi Android AudioTrack-də səsləndirir. */
class AudioServer {

    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null

    @Volatile
    private var activeClient: Socket? = null

    @Volatile
    var port: Int = 0
        private set

    fun start(log: (String) -> Unit): Int {
        stop()
        return try {
            val ipv4Loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
            val ss = ServerSocket(0, 4, ipv4Loopback)
            serverSocket = ss
            port = ss.localPort
            running.set(true)
            acceptThread = Thread {
                acceptLoop(ss, log)
            }.apply {
                name = "BLAudioAccept"
                isDaemon = true
                start()
            }
            log("[audio] AudioTrack serveri hazırdır (127.0.0.1:$port)")
            port
        } catch (t: Throwable) {
            log("[audio] Server başlaya bilmədi: ${t.message}")
            0
        }
    }

    private fun acceptLoop(ss: ServerSocket, log: (String) -> Unit) {
        while (running.get()) {
            val client = try {
                ss.accept()
            } catch (_: Throwable) {
                break
            }
            // Close any previous client stream so a reconnect never blocks behind an old socket
            try { activeClient?.close() } catch (_: Throwable) {}
            activeClient = client
            Thread {
                handleClient(client, log)
            }.apply {
                name = "BLAudioStream"
                isDaemon = true
                start()
            }
        }
    }

    private fun handleClient(client: Socket, log: (String) -> Unit) {
        var track: AudioTrack? = null
        try {
            client.tcpNoDelay = true
            val dis = DataInputStream(client.getInputStream())
            val hdr = ByteArray(8)
            dis.readFully(hdr)
            val bb = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN)
            val rate = bb.int.coerceIn(8000, 96000)
            val channels = bb.int.coerceIn(1, 2)
            val chMask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minBuf = AudioTrack.getMinBufferSize(rate, chMask, AudioFormat.ENCODING_PCM_16BIT)
                .coerceAtLeast(8192)
            val bufSize = (minBuf * 2).coerceAtLeast(16384)

            track = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_GAME)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setSampleRate(rate)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(chMask)
                        .build()
                )
                .setBufferSizeInBytes(bufSize)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
            track.play()
            log("[audio] Canlı səs aktivdir: ${rate}Hz, ${channels}ch (buf=$bufSize)")

            val lenBuf = ByteArray(4)
            var pcmBuf = ByteArray(16384)
            while (running.get() && activeClient === client) {
                dis.readFully(lenBuf)
                val byteLen = ByteBuffer.wrap(lenBuf).order(ByteOrder.LITTLE_ENDIAN).int
                if (byteLen <= 0 || byteLen > 262144) break
                if (pcmBuf.size < byteLen) pcmBuf = ByteArray(byteLen)
                dis.readFully(pcmBuf, 0, byteLen)
                track.write(pcmBuf, 0, byteLen)
            }
        } catch (t: Throwable) {
            if (running.get()) {
                log("[audio] Axın dayandı: ${t.javaClass.simpleName}: ${t.message}")
            }
        } finally {
            try { track?.stop() } catch (_: Throwable) {}
            try { track?.release() } catch (_: Throwable) {}
            try { client.close() } catch (_: Throwable) {}
            if (activeClient === client) activeClient = null
        }
    }

    fun stop() {
        running.set(false)
        try { activeClient?.close() } catch (_: Throwable) {}
        activeClient = null
        try { serverSocket?.close() } catch (_: Throwable) {}
        serverSocket = null
        acceptThread?.interrupt()
        acceptThread = null
        port = 0
    }
}
