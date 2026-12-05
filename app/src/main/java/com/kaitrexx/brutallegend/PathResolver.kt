package com.kaitrexx.brutallegend

import android.net.Uri
import android.os.Environment
import android.provider.DocumentsContract

object PathResolver {
    private const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"

    /**
     * SAF tree URI-ni real POSIX yoluna çevirir (məs. /storage/emulated/0/Games/BL).
     * Yalnız daxili yaddaş və SD kart üçün işləyir; digər provayderlər üçün null qaytarır.
     */
    fun toPosixPath(uri: Uri): String? {
        if (uri.authority != EXTERNAL_STORAGE_AUTHORITY) return null
        val docId = try {
            DocumentsContract.getTreeDocumentId(uri)
        } catch (e: Exception) {
            return null
        }
        val parts = docId.split(":", limit = 2)
        val volume = parts[0]
        val relative = parts.getOrElse(1) { "" }
        val base = if (volume.equals("primary", ignoreCase = true)) {
            Environment.getExternalStorageDirectory().absolutePath
        } else {
            "/storage/$volume"
        }
        return if (relative.isEmpty()) base else "$base/$relative"
    }
}
