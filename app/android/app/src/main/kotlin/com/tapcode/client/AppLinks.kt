package com.tapcode.client

import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 系統交來的 tapcode:// 網址（通知或 Webhook 帶的 appUrl，後端 server/src/push.rs 的 Message::app_link；瀏覽器裡點的連結也一樣），
 * 經平台通道 `tap-code/links` 交給 Dart（lib/platform/app_link_channel.dart），跟 iOS、macOS 的 AppLinks 同一套：
 * Dart 準備好之前先排著，Dart 用 `take` 一次拿走（冷啟動時點的那一則），之後每收到一個就呼叫 Dart 的 `open`。
 * 每個 Flutter 引擎一份：Activity 重建時引擎跟著重建，Dart 重新 `take`。
 * AndroidManifest.xml 關掉 Flutter 自己的深層連結（flutter_deeplinking_enabled），不然它把網址當成路由名稱交給 Navigator。
 */
internal class AppLinks(messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val waiting = mutableListOf<String>()
    private var ready = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "take") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            ready = true
            result.success(waiting.toList())
            waiting.clear()
        }
    }

    /** 只收 tapcode://（其他的照舊交給別的外掛）；收到了傳回 true。 */
    fun receive(intent: Intent?): Boolean {
        val url = link(intent) ?: return false
        if (ready) channel.invokeMethod("open", url) else waiting.add(url)
        return true
    }

    /** 引擎要拆掉了：不再接 Dart 的呼叫。 */
    fun detach() {
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL = "tap-code/links"

        /** intent 帶的 tapcode:// 網址；不是開網址的 intent 或別的協定時是 null。 */
        fun link(intent: Intent?): String? {
            if (intent?.action != Intent.ACTION_VIEW) return null
            val data = intent.data ?: return null
            if (!data.scheme.equals("tapcode", ignoreCase = true)) return null
            return data.toString()
        }
    }
}
