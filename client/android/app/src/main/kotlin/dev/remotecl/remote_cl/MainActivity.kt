package dev.remotecl.remote_cl

import android.annotation.TargetApi
import android.content.ContentValues
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.IOException

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "remote_cl/downloads")
            .setMethodCallHandler { call, result ->
                if (call.method != "save") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val name = call.argument<String>("name")
                val bytes = call.argument<ByteArray>("bytes")
                if (name == null || bytes == null) {
                    result.error("save", "name and bytes are required", null)
                    return@setMethodCallHandler
                }
                // Before Android 10 the public Downloads folder takes a
                // storage permission: the app asks where to save instead.
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                    result.success(null)
                    return@setMethodCallHandler
                }
                Thread {
                    try {
                        val saved = saveToDownloads(name, bytes)
                        runOnUiThread { result.success(saved) }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("save", e.message ?: e.toString(), null) }
                    }
                }.start()
            }
    }

    // Writes bytes as name into the Downloads collection, returning the name
    // it got there (MediaStore renames what is already taken).
    @TargetApi(Build.VERSION_CODES.Q)
    private fun saveToDownloads(name: String, bytes: ByteArray): String {
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.Downloads.IS_PENDING, 1)
            // Left out, Android 10 files it as a binary and may add ".bin".
            val ext = name.substringAfterLast('.', "").lowercase()
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.let {
                put(MediaStore.Downloads.MIME_TYPE, it)
            }
        }
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("Downloads 폴더에 파일을 만들 수 없습니다")
        try {
            (contentResolver.openOutputStream(uri) ?: throw IOException("Downloads 폴더에 쓸 수 없습니다"))
                .use { it.write(bytes) }
            contentResolver.update(
                uri,
                ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) },
                null,
                null,
            )
        } catch (e: Exception) {
            // Not half a file left in Downloads.
            contentResolver.delete(uri, null, null)
            throw e
        }
        contentResolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) return it.getString(0) ?: name
        }
        return name
    }
}
