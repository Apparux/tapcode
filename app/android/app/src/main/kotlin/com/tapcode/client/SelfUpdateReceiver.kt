package com.tapcode.client

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build

/**
 * 接收 `PackageInstaller.Session.commit` 的系統回報（非匯出元件，僅接收本應用建立之顯式 `PendingIntent`）：
 * - `STATUS_PENDING_USER_ACTION`：取出系統提供的安裝確認 `Intent`，交由前景 Activity 彈出系統安裝確認；
 * - 其餘完成、取消或失敗狀態：交由 [SelfUpdaterEngine] 清理暫存檔並更新 Dart 側狀態。
 */
class SelfUpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != SelfUpdaterEngine.ACTION_INSTALL_STATUS) return
        val sessionId = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val confirmIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_INTENT)
        }
        SelfUpdaterEngine.get(context.applicationContext).onInstallerBroadcast(
            sessionId = sessionId,
            status = status,
            confirmIntent = confirmIntent,
        )
    }
}
