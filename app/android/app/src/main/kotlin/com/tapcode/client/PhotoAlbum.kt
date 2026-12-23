package com.tapcode.client

import android.Manifest
import android.content.ContentValues
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 將圖片寫入系統相簿（`Pictures/Tap Code`），平台通道 `tap-code/photo-album`（Dart 側見 `lib/platform/photo_album_native.dart`）。
 * - Android 10（API 29）起直接寫入 `MediaStore.Images.Media.EXTERNAL_CONTENT_URI`，以 `IS_PENDING` 原子提交，不需任何儲存權限。
 * - Android 9（API 28）寫入公開的 `Pictures/Tap Code` 並呼叫 `MediaScannerConnection.scanFile` 通知相簿更新。
 * 檔案寫入一律在背景執行緒進行，完成後回主執行緒回覆 Dart，避免阻塞畫面幀。
 */
internal class PhotoAlbum(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
) {
    private val context = activity.applicationContext
    private val resolver = context.contentResolver
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor()
    private var released = false
    private var pendingLegacyRequest: PendingSave? = null

    private class PendingSave(
        val bytes: ByteArray,
        val name: String,
        val mime: String,
        val result: MethodChannel.Result,
    )

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "saveImage" -> {
                    val args = call.arguments as? Map<*, *>
                    val bytes = args?.get("bytes") as? ByteArray
                    if (bytes == null || bytes.isEmpty()) {
                        result.error("invalid_args", "图片内容为空", null)
                        return@setMethodCallHandler
                    }
                    val rawName = (args["name"] as? String).orEmpty()
                    val mime = (args["mime"] as? String)?.takeIf { it.isNotBlank() } ?: "image/png"
                    val safeName = sanitizeName(rawName)
                    save(bytes, safeName, mime, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun save(bytes: ByteArray, name: String, mime: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingLegacyRequest?.result?.error("cancelled", "已被新的保存操作取代", null)
            pendingLegacyRequest = PendingSave(bytes, name, mime, result)
            activity.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), PERMISSION_REQUEST_CODE)
            return
        }
        enqueueWrite(bytes, name, mime, result)
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        val pending = pendingLegacyRequest ?: return true
        pendingLegacyRequest = null
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            enqueueWrite(pending.bytes, pending.name, pending.mime, pending.result)
        } else {
            pending.result.error("permission_denied", "没有权限保存到相册，请在系统设置中允许访问存储空间", null)
        }
        return true
    }

    private fun enqueueWrite(bytes: ByteArray, name: String, mime: String, result: MethodChannel.Result) {
        worker.execute {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    saveMediaStore(bytes, name, mime)
                } else {
                    saveLegacy(bytes, name, mime)
                }
                main.post {
                    if (!released) result.success(true)
                }
            } catch (error: Exception) {
                main.post {
                    if (!released) {
                        result.error("save_failed", error.message ?: "无法保存图片到系统相册", null)
                    }
                }
            }
        }
    }

    private fun saveMediaStore(bytes: ByteArray, name: String, mime: String) {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/$ALBUM_FOLDER")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("无法创建系统相册条目")
        try {
            val stream = resolver.openOutputStream(uri) ?: throw IOException("无法写入系统相册")
            stream.use {
                it.write(bytes)
                it.flush()
            }
            val done = ContentValues().apply {
                put(MediaStore.Images.Media.IS_PENDING, 0)
            }
            resolver.update(uri, done, null, null)
        } catch (error: Exception) {
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            throw error
        }
    }

    @Suppress("DEPRECATION")
    private fun saveLegacy(bytes: ByteArray, name: String, mime: String) {
        val pictures = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
        val dir = File(pictures, ALBUM_FOLDER)
        if (!dir.exists() && !dir.mkdirs()) {
            throw IOException("无法创建相册目录")
        }
        val target = uniqueFile(dir, name)
        FileOutputStream(target).use {
            it.write(bytes)
            it.fd.sync()
        }
        MediaScannerConnection.scanFile(context, arrayOf(target.absolutePath), arrayOf(mime), null)
    }

    private fun uniqueFile(dir: File, name: String): File {
        val first = File(dir, name)
        if (!first.exists()) return first
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        for (i in 2..9999) {
            val candidate = File(dir, "$stem $i$ext")
            if (!candidate.exists()) return candidate
        }
        throw IOException("相册目录中同名图片过多")
    }

    fun release() {
        released = true
        pendingLegacyRequest = null
        channel.setMethodCallHandler(null)
        worker.shutdownNow()
    }

    companion object {
        const val CHANNEL = "tap-code/photo-album"
        private const val ALBUM_FOLDER = "Tap Code"
        private const val PERMISSION_REQUEST_CODE = 0x5441

        private fun sanitizeName(raw: String): String {
            val cleaned = raw.replace(Regex("[/\\\\:\\u0000-\\u001f\\u007f]+"), "_").trim()
            return if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") "image.png" else cleaned
        }
    }
}
