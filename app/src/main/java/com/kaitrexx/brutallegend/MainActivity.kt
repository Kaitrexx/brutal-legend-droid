package com.kaitrexx.brutallegend

import android.app.ActivityManager
import android.content.Context
import android.os.Bundle
import androidx.appcompat.app.AppCompatActivity
import com.kaitrexx.brutallegend.databinding.ActivityMainBinding

class MainActivity : AppCompatActivity() {

    private lateinit var binding: ActivityMainBinding

    private var vulkanMajor = 0
    private var vulkanMinor = 0
    private var glesMajor = 0
    private var glesMinor = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)

        binding.titleText.text = getString(R.string.app_name)
        log("${getString(R.string.app_name)} v${BuildConfigInfo.versionName(this)} - Mərhələ 1")

        detectGraphics()

        binding.graphicsModeGroup.setOnCheckedChangeListener { _, _ ->
            log("Qrafika rejimi: ${selectedModeLabel()} (hələlik yalnız placeholder)")
            logAutoRecommendation()
        }
        binding.pickFolderButton.setOnClickListener {
            log("Oyun qovluğu seçimi (SAF) Mərhələ 2-də əlavə olunacaq.")
        }
    }

    private fun detectGraphics() {
        val abiText = if (NativeBridge.isLoaded) {
            try {
                NativeBridge.getAbiInfo()
            } catch (t: Throwable) {
                "JNI xətası: ${t.message}"
            }
        } else {
            "native-lib yüklənmədi"
        }

        var vulkanText = "Vulkan: dəstəklənmir"
        if (NativeBridge.isLoaded) {
            try {
                val v = NativeBridge.getVulkanApiVersion()
                val detail = NativeBridge.getVulkanDetail()
                if (v != 0) {
                    vulkanMajor = v ushr 22
                    vulkanMinor = (v ushr 12) and 0x3FF
                    vulkanText = "Vulkan: $vulkanMajor.$vulkanMinor ($detail)"
                } else {
                    vulkanText = "Vulkan: dəstəklənmir ($detail)"
                }
            } catch (t: Throwable) {
                vulkanText = "Vulkan yoxlanışı xətası: ${t.message}"
            }
        }

        val am = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val reqGles = am.deviceConfigurationInfo.reqGlEsVersion
        glesMajor = reqGles ushr 16
        glesMinor = reqGles and 0xFFFF
        val glesText = "OpenGL ES: $glesMajor.$glesMinor"

        binding.statusText.text = "$abiText\n$vulkanText\n$glesText"
        log(abiText)
        log(vulkanText)
        log(glesText)
        logAutoRecommendation()
    }

    private fun vulkanAtLeast11() =
        vulkanMajor > 1 || (vulkanMajor == 1 && vulkanMinor >= 1)

    private fun logAutoRecommendation() {
        val rec = when {
            vulkanAtLeast11() -> "Vulkan 1.1+ (Zink)"
            glesMajor >= 3 -> "OpenGL ES 3.0+ (GL4ES)"
            else -> "uyğun backend tapılmadı"
        }
        log("Auto rejimdə seçiləcək backend: $rec")
    }

    private fun selectedModeLabel(): String = when (binding.graphicsModeGroup.checkedRadioButtonId) {
        R.id.modeVulkan -> getString(R.string.mode_vulkan)
        R.id.modeGles -> getString(R.string.mode_gles)
        else -> getString(R.string.mode_auto)
    }

    private fun log(message: String) {
        binding.logText.append("> $message\n")
        binding.logScroll.post { binding.logScroll.fullScroll(android.view.View.FOCUS_DOWN) }
    }
}

private object BuildConfigInfo {
    fun versionName(context: Context): String = try {
        context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "?"
    } catch (e: Exception) {
        "?"
    }
}
