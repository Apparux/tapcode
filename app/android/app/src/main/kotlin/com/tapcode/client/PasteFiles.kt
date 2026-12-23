package com.tapcode.client

import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 在輸入卡貼上截圖或檔案（Dart 那邊見 lib/platform/paste_files.dart），平台通道 `tap-code/paste`，格式跟 iOS、macOS 的
 * PasteFiles 一樣：`read` 傳回 `{text, types, files: [{name, type, data?, error?}]}`，Dart 照 logic/composer.dart 的
 * pastedFiles 決定上傳還是貼文字。只在使用者貼上時才讀（鍵盤上方工具列的「粘贴」鍵、實體鍵盤的 Ctrl＋V）。
 *
 * 先只看剪貼簿的類型（不碰內容，不跳系統的「已貼上」提示）：沒有檔案時傳回空的，Dart 照常貼文字。有檔案時才讀內容，
 * 檔案在背景執行緒讀，讀完回主執行緒回覆。
 *
 * 只做 `read`：Android 長按的選單是 Flutter 自己畫的，原生攔不到系統的「粘贴」，所以 iOS 的 `paste`、macOS 的 `menuPaste`
 * 這裡用不到；`accept`（輸入卡能不能收檔案）也只是回覆。
 */
internal class PasteFiles(context: Context, messenger: BinaryMessenger) {
    private val context = context.applicationContext
    private val resolver: ContentResolver = this.context.contentResolver
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor()
    private var released = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "accept" -> result.success(null)
                "read" -> read(result)
                else -> result.notImplemented()
            }
        }
    }

    private fun read(result: MethodChannel.Result) {
        val clipboard = context.getSystemService(ClipboardManager::class.java)
        val description = clipboard?.primaryClipDescription
        val types = description?.let { d -> (0 until d.mimeTypeCount).map { d.getMimeType(it) } } ?: emptyList()
        if (types.none(::isFile)) {
            result.success(EMPTY)
            return
        }
        val clip = clipboard?.primaryClip
        if (clip == null) {
            result.success(EMPTY)
            return
        }
        val items = (0 until clip.itemCount).map { clip.getItemAt(it) }
        val text = items.firstNotNullOfOrNull { item -> item.text?.toString()?.takeIf { it.isNotEmpty() } } ?: ""
        val uris = items.mapNotNull { it.uri }
        worker.execute {
            val files = uris.mapNotNull(::file)
            main.post {
                if (!released) result.success(mapOf("text" to text, "types" to types, "files" to files))
            }
        }
    }

    /**
     * 剪貼簿裡的一個檔案：圖片優先照原樣（PNG、JPEG、GIF、WebP），HEIC 這類 CLI 讀不了的轉成 PNG；其他檔案照原樣。名稱照
     * 來源給的（沒有時圖片叫 image），補上副檔名。超過後端上傳上限的不帶內容（Dart 寫「文件太大」）。不是檔案的跳過。
     */
    private fun file(uri: Uri): Map<String, Any>? {
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) return null
        val type = try {
            resolver.getType(uri)
        } catch (_: Exception) {
            null
        }?.lowercase(Locale.ROOT) ?: "application/octet-stream"
        if (!isFile(type)) return null
        val image = type.startsWith("image/")
        var name = if (image) "image" else "file"
        try {
            val (shown, size) = query(uri)
            if (!shown.isNullOrBlank()) name = shown
            if (image && type !in KEPT) {
                val converted = withExtension(name, "image/png", replace = true)
                // 解不開的跳過（跟 iOS 一樣）；記憶體放不下的當成太大。
                val png = try {
                    png(uri)
                } catch (_: OutOfMemoryError) {
                    return entry(converted, "image/png", null)
                } ?: return null
                return entry(converted, "image/png", png.takeIf { it.size <= LIMIT })
            }
            name = withExtension(name, type, replace = false)
            if (size != null && size > LIMIT) return entry(name, type, null)
            return entry(name, type, readCapped(uri))
        } catch (_: Exception) {
            // 沒有讀取權限、來源刪掉了、來源的 App 出錯：照實寫讀不了。這裡在背景執行緒，沒接住的例外會讓 App 當掉。
            return failed(name, type)
        }
    }

    /** 來源給的名稱與大小（不知道時是 null）。 */
    private fun query(uri: Uri): Pair<String?, Long?> {
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        resolver.query(uri, columns, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return null to null
            val nameAt = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val sizeAt = cursor.getColumnIndex(OpenableColumns.SIZE)
            val name = if (nameAt >= 0 && !cursor.isNull(nameAt)) cursor.getString(nameAt) else null
            val size = if (sizeAt >= 0 && !cursor.isNull(sizeAt)) cursor.getLong(sizeAt) else null
            return name to size
        }
        return null to null
    }

    /** 讀出內容；超過上限時讀到一半就停，傳回 null（大小不知道的來源也一樣）。 */
    private fun readCapped(uri: Uri): ByteArray? {
        val input = resolver.openInputStream(uri) ?: throw FileNotFoundException(uri.toString())
        input.use {
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0
            while (true) {
                val count = it.read(buffer)
                if (count < 0) break
                total += count
                if (total > LIMIT) return null
                out.write(buffer, 0, count)
            }
            return out.toByteArray()
        }
    }

    /** 解開圖片再存成 PNG；解不開時傳回 null。 */
    private fun png(uri: Uri): ByteArray? {
        val bitmap = try {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, _, _ ->
                // 要讀得到像素才能存成 PNG：不用只放在顯示卡上的點陣圖。
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
        } catch (_: IOException) {
            return null
        }
        try {
            val out = ByteArrayOutputStream()
            return if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) out.toByteArray() else null
        } finally {
            bitmap.recycle()
        }
    }

    private fun entry(name: String, type: String, data: ByteArray?): Map<String, Any> =
        if (data == null) mapOf("name" to name, "type" to type) else mapOf("name" to name, "type" to type, "data" to data)

    private fun failed(name: String, type: String): Map<String, Any> =
        mapOf("name" to name, "type" to type, "error" to "无法读取剪贴板里的文件")

    /** 引擎要拆掉了（Activity 結束）：不再接 Dart 的呼叫，讀到一半的不回覆。 */
    fun release() {
        released = true
        channel.setMethodCallHandler(null)
        worker.shutdownNow()
    }

    companion object {
        const val CHANNEL = "tap-code/paste"

        /** 後端上傳的上限（server/src/uploads.rs 的 LIMIT）：超過的不讀內容，Dart 照後端的回應寫「文件太大」。 */
        const val LIMIT = 25 * 1024 * 1024

        /** 照原樣上傳的圖片；其他圖片轉成 PNG。 */
        val KEPT = setOf("image/png", "image/jpeg", "image/gif", "image/webp")

        /** 剪貼簿裡文字、網址、intent 的類型；其他的（圖片、PDF、影片…）是檔案。 */
        private val TEXT = setOf("text/plain", "text/html", "text/uri-list", "text/vnd.android.intent")

        private val EMPTY = mapOf("text" to "", "files" to emptyList<Any>())

        fun isFile(type: String): Boolean = type.lowercase(Locale.ROOT) !in TEXT

        /**
         * [name] 補上 [type] 的副檔名：已經是這個類型的副檔名時不動（photo.jpeg 不會變成 photo.jpeg.jpg）；[replace] 時換掉
         * 原本的（轉檔後 IMG_1.heic 變成 IMG_1.png）。
         */
        fun withExtension(name: String, type: String, replace: Boolean): String {
            val map = MimeTypeMap.getSingleton()
            val ext = map.getExtensionFromMimeType(type) ?: return name
            val dot = name.lastIndexOf('.')
            val current = if (dot > 0) name.substring(dot + 1).lowercase(Locale.ROOT) else ""
            if (current == ext || (current.isNotEmpty() && map.getMimeTypeFromExtension(current) == type)) return name
            val base = if (replace && dot > 0) name.substring(0, dot) else name
            return "$base.$ext"
        }
    }
}
