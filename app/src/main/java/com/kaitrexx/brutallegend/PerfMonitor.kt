package com.kaitrexx.brutallegend

import android.app.ActivityManager
import android.content.Context
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.util.Locale

/** Real-vaxt CPU (0-100%), GPU (0-100%) və RAM istifadəsini ölçür (non-root Android 8-15 uyğun). */
class PerfMonitor(private val ctx: Context) {

    data class Snapshot(
        val box64CpuPct: Int,
        val virglCpuPct: Int,
        val totalProcCpuPct: Int, // 0-100% (bütün nüvələrə normallaşdırılmış)
        val cpuMaxMhz: Int,
        val gpuPct: Int,          // 0-100% (sysfs və ya VirGL/Mali GPU pipeline yükü)
        val gpuFromSysfs: Boolean,
        val appRssMb: Int,
        val sysUsedMb: Int,
        val sysTotalMb: Int,
        val sysFreeMb: Int
    ) {
        fun hudSuffix(): String {
            val freqPart = if (cpuMaxMhz > 0) " ${String.format(Locale.US, "%.1fG", cpuMaxMhz / 1000.0)}" else ""
            val freeGb = String.format(Locale.US, "%.1fG", sysFreeMb / 1024.0)
            return "CPU:${totalProcCpuPct}%$freqPart | GPU:${gpuPct}% | RAM:${appRssMb}M(${freeGb} boş)"
        }

        fun logLine(): String {
            val freqStr = if (cpuMaxMhz > 0) "${cpuMaxMhz}MHz" else "N/A"
            val gpuSrc = if (gpuFromSysfs) "hw" else "virgl"
            return "[sys-mon] CPU: ${totalProcCpuPct}% (box64=${box64CpuPct}%, virgl=${virglCpuPct}%, maxFreq=$freqStr) | GPU: ${gpuPct}%($gpuSrc) | RAM: app=${appRssMb}MB, sys=${sysUsedMb}/${sysTotalMb}MB (free=${sysFreeMb}MB)"
        }
    }

    private val numCores: Int = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)
    private val clkTck: Long = try {
        Os.sysconf(OsConstants._SC_CLK_TCK).coerceAtLeast(1L)
    } catch (_: Throwable) {
        100L
    }
    private val pageSize: Long = try {
        Os.sysconf(OsConstants._SC_PAGESIZE).coerceAtLeast(4096L)
    } catch (_: Throwable) {
        4096L
    }

    private var lastWallNs: Long = 0L
    private var lastBox64Ticks: Long = -1L
    private var lastVirglTicks: Long = -1L
    private var lastBox64Pid: Long = -1L
    private var lastVirglPid: Long = -1L

    private var cachedGpuPath: String? = null
    private var gpuProbed: Boolean = false

    fun sample(box64Pid: Long, virglPid: Long): Snapshot {
        val nowNs = System.nanoTime()
        val dtSec = if (lastWallNs > 0L) (nowNs - lastWallNs) / 1_000_000_000.0 else 0.0
        lastWallNs = nowNs

        if (box64Pid != lastBox64Pid) {
            lastBox64Pid = box64Pid
            lastBox64Ticks = -1L
        }
        if (virglPid != lastVirglPid) {
            lastVirglPid = virglPid
            lastVirglTicks = -1L
        }

        val curBoxTicks = if (box64Pid > 0L) readProcCpuTicks(box64Pid) else -1L
        val curVirglTicks = if (virglPid > 0L) readProcCpuTicks(virglPid) else -1L

        val boxCorePct = if (dtSec > 0.05 && curBoxTicks >= 0L && lastBox64Ticks >= 0L) {
            (((curBoxTicks - lastBox64Ticks).coerceAtLeast(0L).toDouble() / clkTck) / dtSec * 100.0).toInt()
        } else 0
        val virglCorePct = if (dtSec > 0.05 && curVirglTicks >= 0L && lastVirglTicks >= 0L) {
            (((curVirglTicks - lastVirglTicks).coerceAtLeast(0L).toDouble() / clkTck) / dtSec * 100.0).toInt()
        } else 0

        if (curBoxTicks >= 0L) lastBox64Ticks = curBoxTicks
        if (curVirglTicks >= 0L) lastVirglTicks = curVirglTicks

        // 0-100% arası normallaşdırılmış sistem CPU faizi (bütün nüvələrə nisbətən)
        val boxNorm = (boxCorePct / numCores).coerceIn(0, 100)
        val virglNorm = (virglCorePct / numCores).coerceIn(0, 100)
        val totalNorm = ((boxCorePct + virglCorePct) / numCores).coerceIn(0, 100)

        val maxMhz = readMaxCpuFreqMhz()
        val hwGpu = readGpuUtilPct()
        val gpuFromSysfs = hwGpu >= 0
        // Android SELinux sysfs-i bloklayanda VirGL/Mali GPU pipeline yükünü (0-100%) göstər
        val gpuPct = if (gpuFromSysfs) hwGpu else virglCorePct.coerceIn(0, 100)

        val selfRss = readProcRssMb(android.os.Process.myPid().toLong())
        val boxRss = if (box64Pid > 0L) readProcRssMb(box64Pid) else 0
        val virglRss = if (virglPid > 0L) readProcRssMb(virglPid) else 0
        val appRssMb = selfRss + boxRss + virglRss

        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val mi = ActivityManager.MemoryInfo()
        am.getMemoryInfo(mi)
        val totalMb = (mi.totalMem / (1024L * 1024L)).toInt()
        val freeMb = (mi.availMem / (1024L * 1024L)).toInt()
        val usedMb = (totalMb - freeMb).coerceAtLeast(0)

        return Snapshot(
            box64CpuPct = boxNorm,
            virglCpuPct = virglNorm,
            totalProcCpuPct = totalNorm,
            cpuMaxMhz = maxMhz,
            gpuPct = gpuPct,
            gpuFromSysfs = gpuFromSysfs,
            appRssMb = appRssMb,
            sysUsedMb = usedMb,
            sysTotalMb = totalMb,
            sysFreeMb = freeMb
        )
    }

    private fun readProcCpuTicks(pid: Long): Long = try {
        val text = File("/proc/$pid/stat").readText()
        val rparen = text.lastIndexOf(')')
        if (rparen < 0) -1L else {
            val fields = text.substring(rparen + 2).trim().split(Regex("\\s+"))
            if (fields.size > 12) {
                (fields[11].toLongOrNull() ?: 0L) + (fields[12].toLongOrNull() ?: 0L)
            } else -1L
        }
    } catch (_: Throwable) {
        -1L
    }

    private fun readProcRssMb(pid: Long): Int = try {
        val parts = File("/proc/$pid/statm").readText().trim().split(Regex("\\s+"))
        val rssPages = if (parts.size > 1) parts[1].toLongOrNull() ?: 0L else 0L
        ((rssPages * pageSize) / (1024L * 1024L)).toInt()
    } catch (_: Throwable) {
        0
    }

    private fun readMaxCpuFreqMhz(): Int {
        var maxKhz = 0
        for (i in 0 until numCores) {
            try {
                val f = File("/sys/devices/system/cpu/cpu$i/cpufreq/scaling_cur_freq")
                if (f.canRead()) {
                    val khz = f.readText().trim().toIntOrNull() ?: 0
                    if (khz > maxKhz) maxKhz = khz
                }
            } catch (_: Throwable) {
            }
        }
        return if (maxKhz > 0) maxKhz / 1000 else 0
    }

    private fun readGpuUtilPct(): Int {
        if (!gpuProbed) {
            gpuProbed = true
            val candidates = listOf(
                "/sys/module/ged/parameters/gpu_loading",
                "/proc/mali/utilization",
                "/sys/class/misc/mali0/device/utilization",
                "/sys/devices/platform/13040000.mali/utilization",
                "/sys/devices/platform/13000000.mali/utilization",
                "/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage"
            )
            for (p in candidates) {
                try {
                    val f = File(p)
                    if (f.exists() && f.canRead() && parseFirstInt(f.readText()) >= 0) {
                        cachedGpuPath = p
                        break
                    }
                } catch (_: Throwable) {
                }
            }
        }
        val path = cachedGpuPath ?: return -1
        return try {
            parseFirstInt(File(path).readText()).coerceIn(0, 100)
        } catch (_: Throwable) {
            -1
        }
    }

    private fun parseFirstInt(s: String): Int {
        val m = Regex("\\d+").find(s) ?: return -1
        return m.value.toIntOrNull() ?: -1
    }
}
