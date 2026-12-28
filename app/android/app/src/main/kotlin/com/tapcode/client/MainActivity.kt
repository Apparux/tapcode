package com.tapcode.client

import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var links: AppLinks? = null
    private var speech: Speech? = null
    private var paste: PasteFiles? = null
    private var photoAlbum: PhotoAlbum? = null
    private var gestureExclusion: GestureExclusion? = null
    private var selfUpdater: SelfUpdater? = null
    private var displayListener: DisplayManager.DisplayListener? = null

    // App 自己的平台通道：每個 Flutter 引擎一份，引擎拆掉時（Activity 結束）一起拆。
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        links = AppLinks(messenger)
        speech = Speech(this, messenger)
        paste = PasteFiles(this, messenger)
        photoAlbum = PhotoAlbum(this, messenger)
        gestureExclusion = GestureExclusion(this, messenger)
        selfUpdater = SelfUpdater(this, messenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        links?.detach()
        links = null
        speech?.release()
        speech = null
        paste?.release()
        paste = null
        photoAlbum?.release()
        photoAlbum = null
        gestureExclusion?.detach()
        gestureExclusion = null
        selfUpdater?.detach()
        selfUpdater = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onResume() {
        super.onResume()
        applyHighRefreshRate()
        selfUpdater?.onResume()
    }

    override fun onPause() {
        selfUpdater?.onPause()
        super.onPause()
    }

    override fun onDestroy() {
        val listener = displayListener
        displayListener = null
        if (listener != null) {
            try {
                (getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager)
                    ?.unregisterDisplayListener(listener)
            } catch (_: Throwable) {
            }
        }
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        selfUpdater?.onWindowFocusChanged(hasFocus)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (photoAlbum?.onRequestPermissionsResult(requestCode, grantResults) == true) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // super.onCreate 裡建好引擎、呼叫 configureFlutterEngine，之後 links 才有值。
        super.onCreate(savedInstanceState)
        applyHighRefreshRate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && displayListener == null) {
            try {
                val manager = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                if (manager != null) {
                    val listener = object : DisplayManager.DisplayListener {
                        override fun onDisplayAdded(displayId: Int) = applyHighRefreshRate()
                        override fun onDisplayRemoved(displayId: Int) {}
                        override fun onDisplayChanged(displayId: Int) = applyHighRefreshRate()
                    }
                    manager.registerDisplayListener(listener, null)
                    displayListener = listener
                }
            } catch (_: Throwable) {
            }
        }
        // 冷啟動時點的那一則網址。被系統收掉後還原（savedInstanceState 有值）或從「最近使用」重新打開時，intent 還是
        // 當初那一則，不能再開一次。
        val fromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (savedInstanceState == null && !fromHistory) links?.receive(intent)
    }

    // 選用同一解析度下更新率最高的顯示模式，在支援 90/120Hz 的 Android 螢幕上解除 60Hz 預設限制。
    private fun applyHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            val d = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display
            } else {
                @Suppress("DEPRECATION")
                windowManager?.defaultDisplay
            } ?: return
            val active = d.mode ?: return
            val best = d.supportedModes
                ?.filter { it.physicalWidth == active.physicalWidth && it.physicalHeight == active.physicalHeight }
                ?.maxByOrNull { it.refreshRate }
                ?: return
            val attrs = window?.attributes ?: return
            if (best.modeId != attrs.preferredDisplayModeId && best.refreshRate > active.refreshRate - 0.5f) {
                window.attributes = attrs.apply { preferredDisplayModeId = best.modeId }
            }
        } catch (_: Throwable) {
        }
    }

    // launchMode 是 singleTask：App 已經開著時，點的網址都交到這裡，不會再開第二個 App（第二個引擎）。
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        links?.receive(intent)
    }
}
