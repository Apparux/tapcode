package com.tapcode.client

import android.app.Activity
import android.graphics.Rect
import android.os.Build
import android.view.View
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Android 10（API 29）起透過 `View.setSystemGestureExclusionRects` 向系統申請左右邊緣手勢排除區，
 * 讓主工作區在單側 200dp 上限內可從螢幕最邊緣直接拉出左抽屜與右側欄，而在抽屜、右側欄、彈窗或二級頁開啟時
 * 立即清空排除區，恢復系統全高邊緣返回手勢。
 */
internal class GestureExclusion(
    private val activity: Activity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private var rects: List<Rect> = emptyList()
    private var detached = false
    private var listeningView: View? = null

    private val layoutListener =
        View.OnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
            if (!detached && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                view.systemGestureExclusionRects = rects
            }
        }

    init {
        channel.setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setRects" -> {
                rects = parseRects(call.arguments)
                apply()
                result.success(null)
            }
            "clear" -> {
                rects = emptyList()
                apply()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun apply() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val decor = activity.window?.decorView ?: return
        if (listeningView !== decor) {
            listeningView?.removeOnLayoutChangeListener(layoutListener)
            listeningView = null
        }
        if (rects.isNotEmpty() && !detached) {
            if (listeningView === null) {
                decor.addOnLayoutChangeListener(layoutListener)
                listeningView = decor
            }
            decor.systemGestureExclusionRects = rects
            if (!decor.isLaidOut) {
                val snapshot = rects
                decor.post {
                    if (!detached && rects === snapshot) {
                        decor.systemGestureExclusionRects = snapshot
                    }
                }
            }
        } else {
            listeningView?.removeOnLayoutChangeListener(layoutListener)
            listeningView = null
            decor.systemGestureExclusionRects = emptyList()
        }
    }

    fun detach() {
        detached = true
        channel.setMethodCallHandler(null)
        rects = emptyList()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            listeningView?.removeOnLayoutChangeListener(layoutListener)
            listeningView = null
            activity.window?.decorView?.systemGestureExclusionRects = emptyList()
        }
    }

    companion object {
        const val CHANNEL = "tap-code/gesture-exclusion"

        private fun parseRects(raw: Any?): List<Rect> {
            val items = raw as? List<*> ?: return emptyList()
            val out = ArrayList<Rect>(items.size)
            for (item in items) {
                val map = item as? Map<*, *> ?: continue
                val left = (map["left"] as? Number)?.toInt() ?: continue
                val top = (map["top"] as? Number)?.toInt() ?: continue
                val right = (map["right"] as? Number)?.toInt() ?: continue
                val bottom = (map["bottom"] as? Number)?.toInt() ?: continue
                if (right > left && bottom > top) {
                    out.add(Rect(left, top, right, bottom))
                }
            }
            return out
        }
    }
}
