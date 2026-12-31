package dev.remotecl.remote_cl

import android.annotation.TargetApi
import android.content.ClipData
import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.OutputStream

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "remote_cl/update")
            .setMethodCallHandler { call, result ->
                val path = call.argument<String>("path")
                if (call.method != "install" || path == null) {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val uri = FileProvider.getUriForFile(this, "$packageName.updates", File(path))
                    startActivity(
                        Intent(Intent.ACTION_VIEW)
                            .setDataAndType(uri, "application/vnd.android.package-archive")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                    result.success(null)
                } catch (e: Exception) {
                    result.error("install", e.message ?: e.toString(), null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "remote_cl/downloads")
            .setMethodCallHandler { call, result ->
                if (call.method == "share") {
                    try {
                        val uri = Uri.parse(call.argument<String>("uri")!!)
                        val mime = contentResolver.getType(uri)
                        val send = Intent(Intent.ACTION_SEND).apply {
                            type = mime?.takeUnless { it == "application/octet-stream" } ?: "*/*"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri(null, uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(Intent.createChooser(send, null))
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("share", e.message ?: e.toString(), null)
                    }
                    return@setMethodCallHandler
                }
                // "save" takes the bytes themselves; "saveFile" the path of
                // a file of the app's own, copied stream to stream: a large
                // download does not fit in memory, let alone twice.
                if (call.method != "save" && call.method != "saveFile") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val name = call.argument<String>("name")
                val bytes = call.argument<ByteArray>("bytes")
                val path = call.argument<String>("path")
                if (name == null || (bytes == null && path == null)) {
                    result.error("save", "name and bytes or path are required", null)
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
                        val saved = saveToDownloads(name) { out ->
                            if (bytes != null) {
                                out.write(bytes)
                            } else {
                                File(path!!).inputStream().use { input -> input.copyTo(out, 1 shl 16) }
                            }
                        }
                        runOnUiThread { result.success(saved) }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("save", e.message ?: e.toString(), null) }
                    }
                }.start()
            }
    }

    // Writes what write puts out as name into the Downloads collection,
    // returning the name it got there (MediaStore renames what is already
    // taken).
    @TargetApi(Build.VERSION_CODES.Q)
    private fun saveToDownloads(name: String, write: (OutputStream) -> Unit): Map<String, String> {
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
                .use { write(it) }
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
        val savedName = contentResolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        return mapOf("name" to (savedName ?: name), "uri" to uri.toString())
    }
}
