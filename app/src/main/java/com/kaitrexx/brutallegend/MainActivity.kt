package com.kaitrexx.brutallegend

import android.Manifest
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.Settings
import android.view.View
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.kaitrexx.brutallegend.databinding.ActivityMainBinding
import java.io.File
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : AppCompatActivity() {

    private lateinit var binding: ActivityMainBinding
    private lateinit var prefs: Prefs
    private lateinit var box64Runner: Box64Runner
    private val executor = Executors.newSingleThreadExecutor()
    private val runnerExecutor = Executors.newSingleThreadExecutor()

    private var vulkanMajor = 0
    private var vulkanMinor = 0
    private var glesMajor = 0
    private var glesMinor = 0

    private var lastAccess: Boolean? = null
    private var lastSummary: String = "hələ yoxlanılmayıb"
    private var scanning = false
    private var logPipeStarted = false

    private val nativeListener = object : LogListener {
        override fun onNativeLog(line: String) {
            runOnUiThread { if (!isFinishing) log("[native] $line") }
        }
    }

    private val treePicker = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        if (uri != null) onFolderPicked(uri) else log("Qovluq seçimi ləğv edildi.")
    }

    private val permissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
            onAccessMaybeChanged()
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)
        prefs = Prefs(this)

        binding.titleText.text = getString(R.string.app_name)
        box64Runner = Box64Runner(this)
        log("${getString(R.string.app_name)} v${versionName()} - Mərhələ 3B-2B")

        startNativeLogPipe()
        restoreGraphicsMode()
        restoreFpsLimit()
        restoreResMode()
        detectGraphics()

        binding.graphicsModeGroup.setOnCheckedChangeListener { _, checkedId ->
            prefs.graphicsMode = modeIndex(checkedId)
            log("Qrafika rejimi: ${selectedModeLabel()} (yadda saxlanıldı)")
            logAutoRecommendation()
        }
        binding.fpsLimitGroup.setOnCheckedChangeListener { _, checkedId ->
            val lim = fpsFromRadioId(checkedId)
            prefs.fpsLimit = lim
            log("FPS limiti: ${if (lim > 0) "$lim FPS" else "Limitsiz"} (yadda saxlanıldı)")
        }
        binding.resModeGroup.setOnCheckedChangeListener { _, checkedId ->
            val rm = resFromRadioId(checkedId)
            prefs.resMode = rm
            val (rw, rh) = resDimensions(rm)
            log("Çözünürlük: ${rw}x${rh} (yadda saxlanıldı)")
        }
        binding.pickFolderButton.setOnClickListener { treePicker.launch(null) }
        binding.grantAccessButton.setOnClickListener { requestAllFilesAccess() }
        binding.rescanButton.setOnClickListener { scanGame() }
        binding.logOnLaunchCheck.isChecked = prefs.logOnGameLaunch
        binding.logOnLaunchCheck.setOnCheckedChangeListener { _, isChecked ->
            prefs.logOnGameLaunch = isChecked
            log("Oyuna girəndə avtomatik log: ${if (isChecked) "AÇIQ" else "BAĞLI"}")
        }
        binding.openGameScreenButton.setOnClickListener {
            val intent = Intent(this, GameActivity::class.java).apply {
                putExtra(GameActivity.EXTRA_GRAPHICS_MODE, selectedModeLabel())
                putExtra(GameActivity.EXTRA_GAME_DIR, prefs.posixPath)
                putExtra(GameActivity.EXTRA_AUTO_LOG, prefs.logOnGameLaunch)
                putExtra(GameActivity.EXTRA_FPS_LIMIT, prefs.fpsLimit)
                val (rw, rh) = resDimensions(prefs.resMode)
                putExtra(GameActivity.EXTRA_GAME_W, rw)
                putExtra(GameActivity.EXTRA_GAME_H, rh)
            }
            startActivity(intent)
        }
        binding.box64TestButton.setOnClickListener { runBox64VersionTest() }
        binding.launchGameButton.setOnClickListener { runGame3ATest() }
        binding.stopProcessButton.setOnClickListener { box64Runner.stop { msg -> runOnUiThread { log(msg) } } }
        binding.clearLogButton.setOnClickListener { binding.logText.text = "" }
        binding.saveLogButton.setOnClickListener { saveLog() }

        val fb = GameScanner.fallbackDir(this)
        log("Fallback oyun qovluğu: ${fb?.absolutePath ?: "əlçatan deyil"}")
        log("Fayl girişi (MANAGE_EXTERNAL_STORAGE): ${if (hasAllFilesAccess()) "VAR" else "YOXDUR"}")

        refreshGameInfo()
        scanGame()
    }

    override fun onResume() {
        super.onResume()
        val now = hasAllFilesAccess()
        val before = lastAccess
        lastAccess = now
        binding.grantAccessButton.visibility = if (now) View.GONE else View.VISIBLE
        if (before != null && before != now) onAccessMaybeChanged()
    }

    override fun onDestroy() {
        super.onDestroy()
        box64Runner.stop {}
        executor.shutdown()
        runnerExecutor.shutdownNow()
        if (logPipeStarted) {
            try {
                NativeBridge.stopLogPipe()
            } catch (t: Throwable) {
                // ignore
            }
        }
    }

    // ---------------------------------------------------------------- native log

    private fun startNativeLogPipe() {
        if (!NativeBridge.isLoaded) {
            log("Native log pipe işə düşmədi: native-lib yüklənməyib")
            return
        }
        try {
            logPipeStarted = NativeBridge.startLogPipe(nativeListener)
            if (logPipeStarted) {
                log("Native stdout/stderr pipe aktivdir. Test:")
                NativeBridge.runPipeSelfTest()
            } else {
                log("Native log pipe başladıla bilmədi")
            }
        } catch (t: Throwable) {
            log("Native log pipe xətası: ${t.message}")
        }
    }

    // ---------------------------------------------------------------- graphics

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
            glesMajor >= 3 -> "OpenGL ES $glesMajor.$glesMinor (VirGL Zero-Copy — ən sürətli və stabil)"
            vulkanAtLeast11() -> "Vulkan $vulkanMajor.$vulkanMinor (Zink + Venus)"
            else -> "uyğun backend tapılmadı"
        }
        log("Auto cihaz analizi: $rec")
    }

    private fun modeIndex(checkedId: Int): Int = when (checkedId) {
        R.id.modeVulkan -> 1
        R.id.modeGles -> 2
        else -> 0
    }

    private fun restoreGraphicsMode() {
        val id = when (prefs.graphicsMode) {
            1 -> R.id.modeVulkan
            2 -> R.id.modeGles
            else -> R.id.modeAuto
        }
        binding.graphicsModeGroup.check(id)
        log("Yadda saxlanmış qrafika rejimi: ${selectedModeLabel()}")
    }

    private fun selectedModeLabel(): String = when (binding.graphicsModeGroup.checkedRadioButtonId) {
        R.id.modeVulkan -> getString(R.string.mode_vulkan)
        R.id.modeGles -> getString(R.string.mode_gles)
        else -> getString(R.string.mode_auto)
    }

    private fun fpsFromRadioId(checkedId: Int): Int = when (checkedId) {
        R.id.fps60 -> 60
        R.id.fpsUnlimited -> 0
        else -> 30
    }

    private fun restoreFpsLimit() {
        val id = when (prefs.fpsLimit) {
            60 -> R.id.fps60
            0 -> R.id.fpsUnlimited
            else -> R.id.fps30
        }
        binding.fpsLimitGroup.check(id)
        val lim = prefs.fpsLimit
        log("Yadda saxlanmış FPS limiti: ${if (lim > 0) "$lim FPS" else "Limitsiz"}")
    }

    private fun resFromRadioId(checkedId: Int): Int = when (checkedId) {
        R.id.res960 -> 1
        R.id.res854 -> 2
        else -> 0
    }

    private fun resDimensions(mode: Int): Pair<Int, Int> = when (mode) {
        1 -> 960 to 540
        2 -> 854 to 480
        else -> 1024 to 768
    }

    private fun restoreResMode() {
        val id = when (prefs.resMode) {
            1 -> R.id.res960
            2 -> R.id.res854
            else -> R.id.res1024
        }
        binding.resModeGroup.check(id)
        val (rw, rh) = resDimensions(prefs.resMode)
        log("Yadda saxlanmış çözünürlük: ${rw}x${rh}")
    }

    // ---------------------------------------------------------------- storage access

    private fun hasAllFilesAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            ContextCompat.checkSelfPermission(this, Manifest.permission.READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }

    private fun requestAllFilesAccess() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.parse("package:$packageName")
                    )
                )
            } catch (e: Exception) {
                try {
                    startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                } catch (e2: Exception) {
                    log("İcazə ekranı açılmadı: ${e2.message}")
                }
            }
        } else {
            permissionLauncher.launch(
                arrayOf(
                    Manifest.permission.READ_EXTERNAL_STORAGE,
                    Manifest.permission.WRITE_EXTERNAL_STORAGE
                )
            )
        }
    }

    private fun onAccessMaybeChanged() {
        val now = hasAllFilesAccess()
        lastAccess = now
        binding.grantAccessButton.visibility = if (now) View.GONE else View.VISIBLE
        log("Fayl girişi: ${if (now) "VAR" else "YOXDUR"}")
        refreshGameInfo()
        scanGame()
    }

    // ---------------------------------------------------------------- game folder

    private fun onFolderPicked(uri: Uri) {
        try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
            log("Qalıcı SAF icazəsi alındı.")
        } catch (e: SecurityException) {
            try {
                contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                log("Qalıcı SAF icazəsi alındı (yalnız oxuma).")
            } catch (e2: SecurityException) {
                log("Qalıcı SAF icazəsi alına bilmədi: ${e2.message}")
            }
        }
        val posix = PathResolver.toPosixPath(uri)
        prefs.treeUri = uri.toString()
        prefs.posixPath = posix
        log("Seçilən qovluq: $uri")
        log("POSIX yolu: ${posix ?: "çıxarıla bilmədi (SAF ilə oxunacaq)"}")
        refreshGameInfo()
        scanGame()
    }

    private fun refreshGameInfo() {
        val selected = prefs.posixPath ?: prefs.treeUri?.let { "SAF: $it" } ?: "seçilməyib"
        val fb = GameScanner.fallbackDir(this)?.absolutePath ?: "əlçatan deyil"
        val access = if (hasAllFilesAccess()) "VAR" else "YOXDUR"
        binding.gameInfoText.text =
            "Seçilmiş: $selected\nFallback: $fb\nBütün fayllara giriş: $access\n$lastSummary"
    }

    private fun scanGame() {
        if (scanning) return
        scanning = true
        binding.rescanButton.isEnabled = false
        log("Oyun qovluğu yoxlanılır...")
        val tree = prefs.treeUri?.let { Uri.parse(it) }
        val posix = prefs.posixPath
        try {
            executor.execute {
                val result = try {
                    GameScanner.scan(this, tree, posix) { msg -> runOnUiThread { log(msg) } }
                } catch (t: Throwable) {
                    runOnUiThread { log("Skan xətası: ${t.message}") }
                    GameScanner.Result(false, "Skan xətası: ${t.message}")
                }
                runOnUiThread {
                    scanning = false
                    lastSummary = result.summary
                    binding.rescanButton.isEnabled = true
                    refreshGameInfo()
                    log("Yoxlama bitdi: ${result.summary}")
                }
            }
        } catch (e: Exception) {
            scanning = false
            binding.rescanButton.isEnabled = true
        }
    }

    // ---------------------------------------------------------------- box64 (Mərhələ 3A)

    private fun setRunningUi(running: Boolean) {
        binding.box64TestButton.isEnabled = !running
        binding.launchGameButton.isEnabled = !running
        binding.stopProcessButton.isEnabled = running
    }

    private fun runBox64VersionTest() {
        setRunningUi(true)
        runnerExecutor.execute {
            box64Runner.runVersionTest(
                log = { msg -> runOnUiThread { if (!isFinishing) log(msg) } },
                onDone = { runOnUiThread { if (!isFinishing) setRunningUi(false) } }
            )
        }
    }

    private fun runGame3ATest() {
        val posix = prefs.posixPath ?: GameScanner.fallbackDir(this)?.absolutePath
        if (posix == null) {
            log("Əvvəlcə oyun qovluğunu seçin.")
            return
        }
        setRunningUi(true)
        runnerExecutor.execute {
            box64Runner.runGameTest(
                gameDir = File(posix),
                log = { msg -> runOnUiThread { if (!isFinishing) log(msg) } },
                onDone = { runOnUiThread { if (!isFinishing) setRunningUi(false) } }
            )
        }
    }

    // ---------------------------------------------------------------- console

    private fun saveLog() {
        val gamePosix = prefs.posixPath
        val dir = if (gamePosix != null && File(gamePosix).isDirectory) {
            File(gamePosix, "log")
        } else {
            getExternalFilesDir("logs")
        }
        if (dir == null) {
            log("Log qovluğu əlçatan deyil.")
            return
        }
        try {
            dir.mkdirs()
            val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
            val file = File(dir, "log_$stamp.txt")
            file.writeText(binding.logText.text.toString())
            log("Log saxlanıldı: ${file.absolutePath}")
            Toast.makeText(this, "Log saxlanıldı", Toast.LENGTH_SHORT).show()
        } catch (e: IOException) {
            log("Log saxlanıla bilmədi: ${e.message}")
        }
    }

    private fun log(message: String) {
        val time = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        binding.logText.append("$time > $message\n")
        if (binding.logText.length() > MAX_LOG_CHARS) {
            binding.logText.text = binding.logText.text.takeLast(MAX_LOG_CHARS * 3 / 4)
        }
        binding.logScroll.post { binding.logScroll.fullScroll(View.FOCUS_DOWN) }
    }

    private fun versionName(): String = try {
        packageManager.getPackageInfo(packageName, 0).versionName ?: "?"
    } catch (e: Exception) {
        "?"
    }

    private companion object {
        const val MAX_LOG_CHARS = 200_000
    }
}
