package com.kaitrexx.brutallegend

import android.content.Context

/** Qrafika rejimi, log ayarı və seçilmiş oyun qovluğu üçün SharedPreferences. */
class Prefs(context: Context) {
    private val sp = context.getSharedPreferences("bldroid_prefs", Context.MODE_PRIVATE)

    /** 0 = Auto, 1 = Vulkan 1.1+, 2 = GLES */
    var graphicsMode: Int
        get() = sp.getInt(KEY_MODE, 0)
        set(value) = sp.edit().putInt(KEY_MODE, value).apply()

    var treeUri: String?
        get() = sp.getString(KEY_TREE_URI, null)
        set(value) = sp.edit().putString(KEY_TREE_URI, value).apply()

    var posixPath: String?
        get() = sp.getString(KEY_POSIX_PATH, null)
        set(value) = sp.edit().putString(KEY_POSIX_PATH, value).apply()

    var logOnGameLaunch: Boolean
        get() = sp.getBoolean(KEY_LOG_ON_LAUNCH, true)
        set(value) = sp.edit().putBoolean(KEY_LOG_ON_LAUNCH, value).apply()

    /** 30 = 30 FPS lock, 60 = 60 FPS lock, 0 = Limitsiz */
    var fpsLimit: Int
        get() = sp.getInt(KEY_FPS_LIMIT, 30)
        set(value) = sp.edit().putInt(KEY_FPS_LIMIT, value).apply()

    /** 0 = 1024x768, 1 = 960x540 (16:9), 2 = 854x480 (16:9) */
    var resMode: Int
        get() = sp.getInt(KEY_RES_MODE, 0)
        set(value) = sp.edit().putInt(KEY_RES_MODE, value).apply()

    private companion object {
        const val KEY_MODE = "graphics_mode"
        const val KEY_TREE_URI = "game_tree_uri"
        const val KEY_POSIX_PATH = "game_posix_path"
        const val KEY_LOG_ON_LAUNCH = "log_on_game_launch"
        const val KEY_FPS_LIMIT = "fps_limit"
        const val KEY_RES_MODE = "res_mode"
    }
}
