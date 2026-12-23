package com.tapcode.client

import android.app.KeyguardManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.SystemClock
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.lang.ref.WeakReference
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.net.ssl.SSLException

/**
 * Android 應用內更新平台通道橋接（`tap-code/self-update-android`）。
 * 實際下載、核對與 `PackageInstaller` 工作階段由程序級單例 [SelfUpdaterEngine] 持有；
 * 進入 `permissionRequired` 時落盤紀錄，讓 Android 11+ 因授予「安装未知应用」而重啟程序後可直接恢復並繼續安裝，無須重新下載。
 */
internal class SelfUpdater(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val engine = SelfUpdaterEngine.get(activity.applicationContext)

    init {
        engine.attach(activity, channel)
        channel.setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        when (call.method) {
            "preflight" -> result.success(engine.preflight(args))
            "getState" -> engine.getStateAsync(result)
            "getLastError" -> result.success(null)
            "clearLastError" -> result.success(null)
            "startUpdate" -> engine.startUpdate(args, result)
            "cancel", "discardStaged" -> result.success(engine.cancel())
            "openInstallSettings" -> result.success(engine.openInstallSettings())
            "applyAndRestart", "openInstaller" -> result.success(false)
            else -> result.notImplemented()
        }
    }

    fun onResume() {
        engine.onActivityResumed(activity)
    }

    fun onPause() {
        engine.onActivityPaused(activity)
    }

    fun onWindowFocusChanged(hasFocus: Boolean) {
        engine.onWindowFocusChanged(activity, hasFocus)
    }

    fun detach() {
        channel.setMethodCallHandler(null)
        engine.detach(activity, channel)
    }

    companion object {
        const val CHANNEL = "tap-code/self-update-android"
    }
}

internal class SelfUpdaterEngine private constructor(
    private val appContext: Context,
) {
    private data class UpdateStateSnapshot(
        val phase: String = "idle",
        val build: Long? = null,
        val version: String? = null,
        val name: String? = null,
        val receivedBytes: Long = 0L,
        val totalBytes: Long = 0L,
        val canOpenInstaller: Boolean = false,
        val canRetry: Boolean = false,
        val errorCode: String? = null,
        val message: String? = null,
        val requiredBytes: Long? = null,
    ) {
        val isActive: Boolean
            get() = phase == "checking" || phase == "downloading" || phase == "verifying" || phase == "staging"

        fun toMap(): Map<String, Any?> = mapOf(
            "phase" to phase,
            "build" to build,
            "version" to version,
            "name" to name,
            "receivedBytes" to receivedBytes,
            "totalBytes" to totalBytes,
            "canOpenInstaller" to false,
            "canRetry" to canRetry,
            "errorCode" to errorCode,
            "message" to message,
            "requiredBytes" to requiredBytes,
        )
    }

    private data class VerifiedApkRecord(
        val file: File,
        val sha256Hex: String,
        val build: Long,
        val version: String?,
        val name: String,
        val size: Long,
        val ownBuildAtCheck: Long,
    )

    private class DownloadToken {
        @Volatile
        var cancelled: Boolean = false

        @Volatile
        var currentConnection: HttpURLConnection? = null

        fun cancel() {
            cancelled = true
            try {
                currentConnection?.disconnect()
            } catch (_: Exception) {
            }
        }
    }

    private class InstallToken {
        @Volatile
        var cancelled: Boolean = false

        fun cancel() {
            cancelled = true
        }
    }

    private class UpdateFlowException(
        val errorCode: String,
        val userMessage: String,
        val canRetry: Boolean,
        val requiredBytes: Long? = null,
    ) : Exception(userMessage)

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor()
    private val cacheRoot = File(appContext.cacheDir, CACHE_DIR_NAME)
    private val pendingMetadataFile = File(cacheRoot, PENDING_METADATA_NAME)

    private var activityRef: WeakReference<FlutterActivity>? = null
    private var activeChannel: MethodChannel? = null

    @Volatile
    private var activityResumed: Boolean = false

    @Volatile
    private var state: UpdateStateSnapshot = UpdateStateSnapshot()

    private var activeDownload: DownloadToken? = null
    private var activeInstall: InstallToken? = null
    private var verifiedApk: VerifiedApkRecord? = null
    private var waitingForForegroundInstall: Boolean = false
    private var activeSessionId: Int = -1
    private var activeSessionTargetBuild: Long = 0L
    private var activeSessionOwnBuild: Long = 0L
    private var confirmationLaunchedForSession: Int = -1
    private var pendingConfirmIntent: Intent? = null

    init {
        // 冷啟動第一項背景工作：放棄殘留的未提交 PackageInstaller 工作階段，並評估是否恢復等待授權的已核對安裝包。
        // getStateAsync 排在同一條單執行緒佇列之後，確保 Dart 冷啟動首次查詢一定能拿到恢復後的狀態。
        runOnWorker {
            abandonAllMySessions()
            recoverOrPurgeOnColdStart()
        }
    }

    private fun runOnWorker(block: () -> Unit) {
        worker.execute {
            try {
                block()
            } catch (_: Throwable) {
                // 所有背景工作錯誤均在內部轉為狀態回報，絕不讓未捕捉例外終止執行緒或使應用崩潰。
            }
        }
    }

    fun attach(activity: FlutterActivity, channel: MethodChannel) {
        activityRef = WeakReference(activity)
        activeChannel = channel
    }

    fun detach(activity: FlutterActivity, channel: MethodChannel) {
        if (activeChannel === channel) {
            activeChannel = null
        }
        if (activityRef?.get() === activity) {
            activityRef = null
            activityResumed = false
        }
    }

    fun onActivityResumed(activity: FlutterActivity) {
        activityRef = WeakReference(activity)
        activityResumed = true
        resumePendingInteractiveStep()
        scheduleAbortedSessionCheckIfNeeded()
    }

    fun onActivityPaused(activity: FlutterActivity) {
        if (activityRef?.get() === activity) {
            activityResumed = false
        }
    }

    fun onWindowFocusChanged(activity: FlutterActivity, hasFocus: Boolean) {
        if (hasFocus && activityRef?.get() === activity && activityResumed) {
            resumePendingInteractiveStep()
        }
    }

    /**
     * 排入 [worker] 於冷啟動恢復檢查完成後回傳最新狀態快照，確保 Dart 冷啟動 `getState` 不與磁碟恢復競態。
     */
    fun getStateAsync(result: MethodChannel.Result) {
        runOnWorker {
            val snap = state.toMap()
            mainHandler.post {
                try {
                    result.success(snap)
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun recoverOrPurgeOnColdStart() {
        val currentOwnBuild = readInstalledVersionCode()
        val rawProps = try {
            if (pendingMetadataFile.isFile && pendingMetadataFile.length() <= 16 * 1024L) {
                pendingMetadataFile.readText(Charsets.UTF_8)
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }

        // 先試解析檔名與建置號以定位暫存 APK 路徑。
        val candidateMeta = when (
            val prelim = SelfUpdateVerifier.evaluatePendingInstallRecovery(
                rawProperties = rawProps,
                currentOwnBuild = currentOwnBuild,
                nowMs = System.currentTimeMillis(),
                apkExists = true,
                apkLength = parsePreliminarySize(rawProps),
            )
        ) {
            is SelfUpdateVerifier.PendingRecoveryOutcome.Recover -> prelim.metadata
            is SelfUpdateVerifier.PendingRecoveryOutcome.Purge -> {
                deleteCacheAll()
                return
            }
        }

        val apkFile = File(File(cacheRoot, candidateMeta.build.toString()), candidateMeta.fileName)
        val decision = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = rawProps,
            currentOwnBuild = currentOwnBuild,
            nowMs = System.currentTimeMillis(),
            apkExists = apkFile.isFile,
            apkLength = if (apkFile.isFile) apkFile.length() else -1L,
        )
        val meta = when (decision) {
            is SelfUpdateVerifier.PendingRecoveryOutcome.Recover -> decision.metadata
            is SelfUpdateVerifier.PendingRecoveryOutcome.Purge -> {
                deleteCacheAll()
                return
            }
        }

        // 完整重驗大小、SHA-256、套件名稱、versionCode 與 v2/v3 簽章憑證；任一不符即清除。
        if (verifyAllFiveChecksOnDisk(apkFile, meta.size, meta.sha256Hex, meta.build, currentOwnBuild) != null) {
            deleteCacheAll()
            return
        }

        val record = VerifiedApkRecord(
            file = apkFile,
            sha256Hex = meta.sha256Hex,
            build = meta.build,
            version = meta.version,
            name = meta.fileName,
            size = meta.size,
            ownBuildAtCheck = currentOwnBuild,
        )
        mainHandler.post {
            // 若使用者在極短時間內已手動發起新下載，不覆蓋新流程。
            if (activeDownload != null || activeInstall != null || state.isActive) return@post
            verifiedApk = record
            emitState(
                UpdateStateSnapshot(
                    phase = "permissionRequired",
                    build = record.build,
                    version = record.version,
                    name = record.name,
                    receivedBytes = record.size,
                    totalBytes = record.size,
                ),
            )
            // 若此次冷啟動正是使用者剛在系統設定開啟「安装未知应用」後返回，且目前已在前景解鎖狀態，直接接續安裝。
            if (appContext.packageManager.canRequestPackageInstalls() && isForegroundInteractive()) {
                beginInstallVerifiedApk(record)
            }
        }
    }

    private fun parsePreliminarySize(rawProps: String?): Long {
        if (rawProps.isNullOrBlank()) return -1L
        return rawProps.lineSequence()
            .map { it.trim() }
            .firstOrNull { it.startsWith("size=") }
            ?.substringAfter("size=")
            ?.trim()
            ?.toLongOrNull() ?: -1L
    }

    fun preflight(args: Map<*, *>?): Map<String, Any?> {
        val ownBuild = readInstalledVersionCode()
        val targetBuild = (args?.get("build") as? Number)?.toLong()
        val allowSwitch = args?.get("allowChannelSwitch") == true
        if (targetBuild != null) {
            if (allowSwitch && targetBuild in 1L until ownBuild) {
                return mapOf(
                    "supported" to true,
                    "canAutoUpdate" to false,
                    "ownBuild" to ownBuild,
                    "appPath" to appContext.packageCodePath,
                    "reasonCode" to "downgradeNotSupported",
                    "message" to DOWNGRADE_REJECT_MESSAGE,
                )
            }
            if (targetBuild <= ownBuild) {
                return mapOf(
                    "supported" to true,
                    "canAutoUpdate" to false,
                    "ownBuild" to ownBuild,
                    "appPath" to appContext.packageCodePath,
                    "reasonCode" to "invalidRequest",
                )
            }
        }
        return mapOf(
            "supported" to true,
            "canAutoUpdate" to true,
            "ownBuild" to ownBuild,
            "appPath" to appContext.packageCodePath,
        )
    }

    fun startUpdate(args: Map<*, *>?, result: MethodChannel.Result) {
        if (state.isActive) {
            result.error("busy", "更新正在进行中", null)
            return
        }
        if (args == null) {
            result.error("invalidRequest", "缺少更新参数", null)
            return
        }

        val build = (args["build"] as? Number)?.toLong() ?: 0L
        val version = (args["version"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
        val name = (args["name"] as? String)?.trim().orEmpty()
        val size = (args["size"] as? Number)?.toLong() ?: 0L
        val url = (args["url"] as? String)?.trim().orEmpty()
        val sha256Url = (args["sha256Url"] as? String)?.trim().orEmpty()
        val allowChannelSwitch = args["allowChannelSwitch"] == true
        val ownBuild = readInstalledVersionCode()

        val paramCheck = SelfUpdateVerifier.verifyRequestParameters(
            build = build,
            ownBuild = ownBuild,
            name = name,
            size = size,
            url = url,
            sha256Url = sha256Url,
            allowChannelSwitch = allowChannelSwitch,
        )
        if (paramCheck is SelfUpdateVerifier.VerificationOutcome.Failed) {
            cleanupRuntimeAndCacheAsync()
            val failed = UpdateStateSnapshot(
                phase = "failed",
                build = build.takeIf { it > 0L },
                version = version,
                name = name.takeIf { it.isNotEmpty() },
                totalBytes = size.coerceAtLeast(0L),
                canRetry = paramCheck.canRetry,
                errorCode = paramCheck.errorCode,
                message = paramCheck.message,
            )
            emitState(failed)
            result.success(failed.toMap())
            return
        }

        val requiredBytes = SelfUpdateVerifier.requiredStorageBytes(size)
        val availableBytes = availableCacheBytes()
        if (availableBytes in 0L until requiredBytes) {
            cleanupRuntimeAndCacheAsync()
            val failed = UpdateStateSnapshot(
                phase = "failed",
                build = build,
                version = version,
                name = name,
                totalBytes = size,
                canRetry = true,
                errorCode = "insufficientSpace",
                message = "设备可用存储空间不足（需至少 ${SelfUpdateVerifier.formatSpaceMegabytes(requiredBytes)}），请清理空间后点击「重试」。",
                requiredBytes = requiredBytes,
            )
            emitState(failed)
            result.success(failed.toMap())
            return
        }

        activeDownload?.cancel()
        activeInstall?.cancel()
        activeInstall = null
        verifiedApk = null
        waitingForForegroundInstall = false
        pendingConfirmIntent = null
        if (activeSessionId != -1) {
            val staleId = activeSessionId
            activeSessionId = -1
            confirmationLaunchedForSession = -1
            runOnWorker { abandonSessionQuietly(staleId) }
        }

        val token = DownloadToken()
        activeDownload = token
        val initial = UpdateStateSnapshot(
            phase = "downloading",
            build = build,
            version = version,
            name = name,
            receivedBytes = 0L,
            totalBytes = size,
        )
        emitState(initial)
        result.success(initial.toMap())

        runOnWorker {
            runDownloadAndVerify(
                token = token,
                build = build,
                ownBuild = ownBuild,
                version = version,
                name = name,
                size = size,
                url = url,
                sha256Url = sha256Url,
            )
        }
    }

    fun cancel(): Map<String, Any?> {
        activeDownload?.cancel()
        activeDownload = null
        activeInstall?.cancel()
        activeInstall = null
        verifiedApk = null
        waitingForForegroundInstall = false
        pendingConfirmIntent = null
        val sid = activeSessionId
        activeSessionId = -1
        confirmationLaunchedForSession = -1
        runOnWorker {
            if (sid != -1) abandonSessionQuietly(sid)
            deleteCacheAll()
        }
        val next = UpdateStateSnapshot(phase = "idle")
        emitState(next)
        return next.toMap()
    }

    fun openInstallSettings(): Boolean {
        if (appContext.packageManager.canRequestPackageInstalls()) {
            val record = verifiedApk
            if (record != null) {
                beginInstallVerifiedApk(record)
                return true
            }
        }
        val activity = activityRef?.get()
        val manageIntent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${appContext.packageName}"),
        )
        return try {
            if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
                activity.startActivity(manageIntent)
            } else {
                manageIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appContext.startActivity(manageIntent)
            }
            true
        } catch (_: Exception) {
            try {
                val fallback = Intent(Settings.ACTION_SECURITY_SETTINGS)
                if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
                    activity.startActivity(fallback)
                } else {
                    fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    appContext.startActivity(fallback)
                }
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    fun onInstallerBroadcast(sessionId: Int, status: Int, confirmIntent: Intent?) {
        mainHandler.post {
            if (sessionId == -1 || sessionId != activeSessionId) return@post
            val current = state
            when (status) {
                PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                    if (confirmIntent == null) {
                        failActiveSession(
                            sessionId = sessionId,
                            errorCode = "unknown",
                            message = "无法打开系统安装确认界面，请点击「重试」或前往发布页面手动下载。",
                            canRetry = true,
                        )
                        return@post
                    }
                    if (isForegroundInteractive()) {
                        launchSystemConfirmIntent(sessionId, confirmIntent)
                    } else {
                        pendingConfirmIntent = confirmIntent
                        emitState(
                            current.copy(
                                phase = "staging",
                                message = "安装包已准备就绪，返回应用并解锁屏幕后将打开系统安装确认…",
                            ),
                        )
                    }
                }

                PackageInstaller.STATUS_SUCCESS -> {
                    activeSessionId = -1
                    confirmationLaunchedForSession = -1
                    pendingConfirmIntent = null
                    cleanupRuntimeAndCacheAsync()
                    emitState(UpdateStateSnapshot(phase = "idle"))
                }

                PackageInstaller.STATUS_FAILURE_ABORTED -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "cancelled",
                        message = "已取消安装。可点击「重试」重新下载并安装。",
                        canRetry = true,
                    )
                }

                PackageInstaller.STATUS_FAILURE_STORAGE -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "insufficientSpace",
                        message = "设备可用存储空间不足，安装未能完成。请清理空间后点击「重试」。",
                        canRetry = true,
                    )
                }

                PackageInstaller.STATUS_FAILURE_CONFLICT -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "signatureInvalid",
                        message = "系统中已安装应用的签名证书冲突，无法覆盖安装。请前往发布页面核对版本。",
                        canRetry = false,
                    )
                }

                PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "bundleInvalid",
                        message = "此安装包与当前设备的系统版本或处理器架构不兼容。请前往发布页面核对版本。",
                        canRetry = false,
                    )
                }

                PackageInstaller.STATUS_FAILURE_BLOCKED -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "unknown",
                        message = "系统安全设置阻止此次安装，请检查系统设置后重试，或前往发布页面手动下载。",
                        canRetry = true,
                    )
                }

                PackageInstaller.STATUS_FAILURE_INVALID -> {
                    val isDowngrade = activeSessionTargetBuild in 1L until activeSessionOwnBuild
                    val msg = if (isDowngrade) {
                        DOWNGRADE_REJECT_MESSAGE
                    } else {
                        "系统校验安装包未通过，安装已中止。请前往发布页面核对版本。"
                    }
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = if (isDowngrade) "downgradeNotSupported" else "bundleInvalid",
                        message = msg,
                        canRetry = false,
                    )
                }

                else -> {
                    failActiveSession(
                        sessionId = sessionId,
                        errorCode = "unknown",
                        message = "系统未能完成安装，请点击「重试」或前往发布页面手动下载。",
                        canRetry = true,
                    )
                }
            }
        }
    }

    private fun failActiveSession(
        sessionId: Int,
        errorCode: String,
        message: String,
        canRetry: Boolean,
    ) {
        val current = state
        activeSessionId = -1
        confirmationLaunchedForSession = -1
        pendingConfirmIntent = null
        activeInstall = null
        runOnWorker {
            abandonSessionQuietly(sessionId)
            deleteCacheAll()
        }
        emitState(
            UpdateStateSnapshot(
                phase = "failed",
                build = current.build,
                version = current.version,
                name = current.name,
                totalBytes = current.totalBytes,
                canRetry = canRetry,
                errorCode = errorCode,
                message = message,
            ),
        )
    }

    private fun launchSystemConfirmIntent(sessionId: Int, confirmIntent: Intent) {
        pendingConfirmIntent = null
        confirmationLaunchedForSession = sessionId
        val current = state
        emitState(
            current.copy(
                phase = "staging",
                message = "请在系统安装界面确认安装…",
            ),
        )
        try {
            val activity = activityRef?.get()
            if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
                activity.startActivity(confirmIntent)
            } else {
                confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appContext.startActivity(confirmIntent)
            }
        } catch (_: Exception) {
            failActiveSession(
                sessionId = sessionId,
                errorCode = "unknown",
                message = "无法启动系统安装确认界面，请点击「重试」或前往发布页面手动下载。",
                canRetry = true,
            )
        }
    }

    private fun resumePendingInteractiveStep() {
        if (!isForegroundInteractive()) return

        val confirm = pendingConfirmIntent
        val sid = activeSessionId
        if (confirm != null && sid != -1) {
            launchSystemConfirmIntent(sid, confirm)
            return
        }

        val record = verifiedApk ?: return
        if (state.phase == "permissionRequired") {
            if (appContext.packageManager.canRequestPackageInstalls()) {
                beginInstallVerifiedApk(record)
            }
            return
        }

        if (waitingForForegroundInstall) {
            waitingForForegroundInstall = false
            onVerifiedApkReadyOnMain(record)
        }
    }

    private fun scheduleAbortedSessionCheckIfNeeded() {
        val launchedSid = confirmationLaunchedForSession
        if (launchedSid == -1 || launchedSid != activeSessionId) return
        mainHandler.postDelayed(
            {
                if (activeSessionId != launchedSid || confirmationLaunchedForSession != launchedSid) return@postDelayed
                if (!isForegroundInteractive()) return@postDelayed
                val info = try {
                    appContext.packageManager.packageInstaller.getSessionInfo(launchedSid)
                } catch (_: Exception) {
                    null
                }
                if (info == null) {
                    failActiveSession(
                        sessionId = launchedSid,
                        errorCode = "cancelled",
                        message = "已取消安装。可点击「重试」重新下载并安装。",
                        canRetry = true,
                    )
                }
            },
            1000L,
        )
    }

    /**
     * 執行全部五項安裝前核對（大小、SHA-256、套件名稱、versionCode、v2/v3 簽章憑證），通過回傳 null，否則回傳失敗資訊。
     */
    private fun verifyAllFiveChecksOnDisk(
        apkFile: File,
        expectedSize: Long,
        expectedSha: String,
        expectedBuild: Long,
        ownBuild: Long,
    ): SelfUpdateVerifier.VerificationOutcome.Failed? {
        when (val sizeAndSha = SelfUpdateVerifier.verifyFileSizeAndSha256(apkFile, expectedSize, expectedSha)) {
            is SelfUpdateVerifier.VerificationOutcome.Failed -> return sizeAndSha
            SelfUpdateVerifier.VerificationOutcome.Ok -> Unit
        }
        val archiveInfo = readArchivePackageInfo(apkFile.absolutePath)
        when (
            val pkgCheck = SelfUpdateVerifier.verifyApkPackageAndVersion(
                installedPackageName = appContext.packageName,
                installedVersionCode = ownBuild,
                archivePackageName = archiveInfo?.packageName,
                archiveVersionCode = archiveInfo?.longVersionCode ?: -1L,
                expectedBuild = expectedBuild,
                allowChannelSwitch = false,
            )
        ) {
            is SelfUpdateVerifier.VerificationOutcome.Failed -> return pkgCheck
            SelfUpdateVerifier.VerificationOutcome.Ok -> Unit
        }
        val installedCerts = readInstalledCertSha256Set()
        when (
            val certCheck = SelfUpdateVerifier.verifyApkSigningCertificates(
                apkFile = apkFile,
                installedCertSha256HexSet = installedCerts,
                sdkInt = Build.VERSION.SDK_INT,
            )
        ) {
            is SelfUpdateVerifier.VerificationOutcome.Failed -> return certCheck
            SelfUpdateVerifier.VerificationOutcome.Ok -> Unit
        }
        return null
    }

    private fun runDownloadAndVerify(
        token: DownloadToken,
        build: Long,
        ownBuild: Long,
        version: String?,
        name: String,
        size: Long,
        url: String,
        sha256Url: String,
    ) {
        val buildDir = File(cacheRoot, build.toString())
        val partFile = File(buildDir, "$name.part")
        val finalFile = File(buildDir, name)
        try {
            deleteCacheAll()
            if (!buildDir.mkdirs() && !buildDir.isDirectory) {
                throw UpdateFlowException(
                    errorCode = "downloadFailed",
                    userMessage = "无法创建应用缓存目录",
                    canRetry = true,
                )
            }

            val shaBytes = downloadToMemory(
                urlStr = sha256Url,
                maxBytes = SelfUpdateVerifier.MAX_SHA256_FILE_BYTES,
                token = token,
            )
            val shaText = shaBytes.toString(Charsets.UTF_8)
            val expectedSha = SelfUpdateVerifier.parseSha256File(shaText, name)
                ?: throw UpdateFlowException(
                    errorCode = "checksumMismatch",
                    userMessage = "安装包校验文件格式有误，已删除临时文件。请重试，或前往发布页面手动下载。",
                    canRetry = true,
                )

            var lastEmitTime = 0L
            var lastEmitBytes = 0L
            val stepBytes = (size / 100L).coerceAtLeast(128L * 1024L)
            downloadToFile(
                urlStr = url,
                targetFile = partFile,
                maxBytes = size,
                token = token,
                onProgress = { received ->
                    val now = SystemClock.elapsedRealtime()
                    if (received == size || received - lastEmitBytes >= stepBytes || now - lastEmitTime >= 120L) {
                        lastEmitTime = now
                        lastEmitBytes = received
                        postStateIfCurrentToken(
                            token,
                            UpdateStateSnapshot(
                                phase = "downloading",
                                build = build,
                                version = version,
                                name = name,
                                receivedBytes = received,
                                totalBytes = size,
                            ),
                        )
                    }
                },
            )
            if (token.cancelled) {
                deleteCacheAll()
                return
            }

            postStateIfCurrentToken(
                token,
                UpdateStateSnapshot(
                    phase = "verifying",
                    build = build,
                    version = version,
                    name = name,
                    receivedBytes = size,
                    totalBytes = size,
                ),
            )

            val checkFailed = verifyAllFiveChecksOnDisk(
                apkFile = partFile,
                expectedSize = size,
                expectedSha = expectedSha,
                expectedBuild = build,
                ownBuild = ownBuild,
            )
            if (checkFailed != null) {
                throw UpdateFlowException(
                    errorCode = checkFailed.errorCode,
                    userMessage = checkFailed.message,
                    canRetry = checkFailed.canRetry,
                )
            }

            if (finalFile.exists() && !finalFile.delete()) {
                throw UpdateFlowException(
                    errorCode = "downloadFailed",
                    userMessage = "无法准备更新安装包缓存文件",
                    canRetry = true,
                )
            }
            if (!partFile.renameTo(finalFile)) {
                throw UpdateFlowException(
                    errorCode = "downloadFailed",
                    userMessage = "无法完成更新安装包缓存写入",
                    canRetry = true,
                )
            }
            if (token.cancelled) {
                deleteCacheAll()
                return
            }

            val record = VerifiedApkRecord(
                file = finalFile,
                sha256Hex = expectedSha,
                build = build,
                version = version,
                name = name,
                size = size,
                ownBuildAtCheck = ownBuild,
            )

            mainHandler.post {
                if (activeDownload !== token || token.cancelled) {
                    cleanupRuntimeAndCacheAsync()
                    return@post
                }
                activeDownload = null
                verifiedApk = record
                onVerifiedApkReadyOnMain(record)
            }
        } catch (flowError: UpdateFlowException) {
            deleteCacheAll()
            if (token.cancelled) return
            mainHandler.post {
                if (activeDownload !== token) return@post
                activeDownload = null
                verifiedApk = null
                emitState(
                    UpdateStateSnapshot(
                        phase = "failed",
                        build = build,
                        version = version,
                        name = name,
                        totalBytes = size,
                        canRetry = flowError.canRetry,
                        errorCode = flowError.errorCode,
                        message = SelfUpdateVerifier.redactSensitiveText(flowError.userMessage),
                        requiredBytes = flowError.requiredBytes,
                    ),
                )
            }
        } catch (unexpected: Exception) {
            deleteCacheAll()
            if (token.cancelled) return
            val detail = SelfUpdateVerifier.redactSensitiveText(unexpected.message)
            mainHandler.post {
                if (activeDownload !== token) return@post
                activeDownload = null
                verifiedApk = null
                emitState(
                    UpdateStateSnapshot(
                        phase = "failed",
                        build = build,
                        version = version,
                        name = name,
                        totalBytes = size,
                        canRetry = true,
                        errorCode = "downloadFailed",
                        message = if (detail.isNotEmpty()) {
                            "下载失败：$detail。可点击「重试」重新下载。"
                        } else {
                            "下载失败：网络连接中断。可点击「重试」重新下载。"
                        },
                    ),
                )
            }
        }
    }

    private fun writePendingMetadataOnWorker(record: VerifiedApkRecord) {
        runOnWorker {
            try {
                if (!record.file.isFile) return@runOnWorker
                val encoded = SelfUpdateVerifier.encodePendingInstall(
                    SelfUpdateVerifier.PendingInstallMetadata(
                        fileName = record.name,
                        build = record.build,
                        version = record.version,
                        size = record.size,
                        sha256Hex = record.sha256Hex,
                        ownBuild = record.ownBuildAtCheck,
                        savedAtMs = System.currentTimeMillis(),
                    ),
                )
                val tmp = File(cacheRoot, "$PENDING_METADATA_NAME.tmp")
                FileOutputStream(tmp).use { out ->
                    out.write(encoded.toByteArray(Charsets.UTF_8))
                    out.flush()
                    out.fd.sync()
                }
                tmp.renameTo(pendingMetadataFile)
            } catch (_: Exception) {
            }
        }
    }

    private fun onVerifiedApkReadyOnMain(record: VerifiedApkRecord) {
        if (!appContext.packageManager.canRequestPackageInstalls()) {
            waitingForForegroundInstall = false
            writePendingMetadataOnWorker(record)
            emitState(
                UpdateStateSnapshot(
                    phase = "permissionRequired",
                    build = record.build,
                    version = record.version,
                    name = record.name,
                    receivedBytes = record.size,
                    totalBytes = record.size,
                ),
            )
            return
        }

        if (!isForegroundInteractive()) {
            waitingForForegroundInstall = true
            emitState(
                UpdateStateSnapshot(
                    phase = "staging",
                    build = record.build,
                    version = record.version,
                    name = record.name,
                    receivedBytes = record.size,
                    totalBytes = record.size,
                    message = "安装包已校验完成，返回应用并解锁屏幕后将继续安装…",
                ),
            )
            return
        }

        beginInstallVerifiedApk(record)
    }

    private fun beginInstallVerifiedApk(record: VerifiedApkRecord) {
        waitingForForegroundInstall = false
        activeInstall?.cancel()
        val installToken = InstallToken()
        activeInstall = installToken

        emitState(
            UpdateStateSnapshot(
                phase = "staging",
                build = record.build,
                version = record.version,
                name = record.name,
                receivedBytes = record.size,
                totalBytes = record.size,
                message = "正在调起系统安装确认…",
            ),
        )

        runOnWorker {
            if (installToken.cancelled) {
                deleteCacheAll()
                return@runOnWorker
            }

            // 提交至 PackageInstaller 前再次完整核對大小、SHA-256、套件名稱、versionCode 與簽章憑證。
            val currentOwnBuild = readInstalledVersionCode()
            val recheckFailed = verifyAllFiveChecksOnDisk(
                apkFile = record.file,
                expectedSize = record.size,
                expectedSha = record.sha256Hex,
                expectedBuild = record.build,
                ownBuild = currentOwnBuild,
            )
            if (installToken.cancelled) {
                deleteCacheAll()
                return@runOnWorker
            }
            if (recheckFailed != null) {
                deleteCacheAll()
                mainHandler.post {
                    if (activeInstall !== installToken || installToken.cancelled) return@post
                    activeInstall = null
                    verifiedApk = null
                    emitState(
                        UpdateStateSnapshot(
                            phase = "failed",
                            build = record.build,
                            version = record.version,
                            name = record.name,
                            totalBytes = record.size,
                            canRetry = recheckFailed.canRetry,
                            errorCode = recheckFailed.errorCode,
                            message = recheckFailed.message,
                        ),
                    )
                }
                return@runOnWorker
            }

            val installer = appContext.packageManager.packageInstaller
            var sessionId = -1
            try {
                // 先放棄先前未提交的工作階段，避免觸及系統單一應用的工作階段數量上限。
                abandonAllMySessions()
                if (installToken.cancelled) {
                    deleteCacheAll()
                    return@runOnWorker
                }

                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
                    setAppPackageName(appContext.packageName)
                    setSize(record.size)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
                    }
                }
                sessionId = installer.createSession(params)
                mainHandler.post {
                    if (activeInstall === installToken && !installToken.cancelled) {
                        activeSessionId = sessionId
                        activeSessionTargetBuild = record.build
                        activeSessionOwnBuild = currentOwnBuild
                        confirmationLaunchedForSession = -1
                    }
                }

                installer.openSession(sessionId).use { session ->
                    FileInputStream(record.file).use { input ->
                        session.openWrite("base.apk", 0L, record.size).use { out ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                if (installToken.cancelled) {
                                    break
                                }
                                val read = input.read(buffer)
                                if (read <= 0) break
                                out.write(buffer, 0, read)
                            }
                            if (!installToken.cancelled) {
                                session.fsync(out)
                            }
                        }
                    }

                    // commit 之前再次確認使用者未按下「取消」；已取消則立即放棄工作階段並清除快取。
                    if (installToken.cancelled) {
                        abandonSessionQuietly(sessionId)
                        deleteCacheAll()
                        return@runOnWorker
                    }

                    val callbackIntent = Intent(appContext, SelfUpdateReceiver::class.java).apply {
                        action = ACTION_INSTALL_STATUS
                        setPackage(appContext.packageName)
                    }
                    val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
                    } else {
                        PendingIntent.FLAG_UPDATE_CURRENT
                    }
                    val pending = PendingIntent.getBroadcast(
                        appContext,
                        sessionId,
                        callbackIntent,
                        pendingFlags,
                    )
                    session.commit(pending.intentSender)
                }

                // 成功提交至系統工作階段後即刻刪除本應用快取與等待授權紀錄檔。
                deleteCacheAll()
                mainHandler.post {
                    if (activeInstall === installToken) {
                        activeInstall = null
                    }
                    verifiedApk = null
                }
            } catch (error: Exception) {
                if (sessionId != -1) abandonSessionQuietly(sessionId)
                deleteCacheAll()
                if (installToken.cancelled) return@runOnWorker

                val (code, msg) = when (error) {
                    is IOException -> {
                        if (isNoSpaceException(error)) {
                            "insufficientSpace" to "设备可用存储空间不足，无法写入系统安装会话。请清理空间后点击「重试」。"
                        } else {
                            "unknown" to "无法写入系统安装会话，请点击「重试」或前往发布页面手动下载。"
                        }
                    }
                    is SecurityException -> {
                        "unknown" to "尚未获得安装未知应用权限，请在系统设置中开启后点击「重试」。"
                    }
                    else -> {
                        "unknown" to "无法建立系统安装会话，请稍后点击「重试」或前往发布页面手动下载。"
                    }
                }
                mainHandler.post {
                    if (activeInstall !== installToken || installToken.cancelled) return@post
                    activeInstall = null
                    verifiedApk = null
                    if (activeSessionId == sessionId) {
                        activeSessionId = -1
                        confirmationLaunchedForSession = -1
                    }
                    emitState(
                        UpdateStateSnapshot(
                            phase = "failed",
                            build = record.build,
                            version = record.version,
                            name = record.name,
                            totalBytes = record.size,
                            canRetry = true,
                            errorCode = code,
                            message = msg,
                        ),
                    )
                }
            }
        }
    }

    private fun downloadToMemory(
        urlStr: String,
        maxBytes: Int,
        token: DownloadToken,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        openVerifiedHttpsStream(urlStr, maxBytes.toLong(), token) { conn ->
            conn.inputStream.use { input ->
                val buffer = ByteArray(8 * 1024)
                var total = 0
                while (true) {
                    if (token.cancelled) throw UpdateFlowException("cancelled", "已取消下载", canRetry = true)
                    val read = input.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > maxBytes) {
                        throw UpdateFlowException(
                            errorCode = "checksumMismatch",
                            userMessage = "校验文件大小超过上限，已中止更新。请重试，或前往发布页面手动下载。",
                            canRetry = true,
                        )
                    }
                    out.write(buffer, 0, read)
                }
            }
        }
        return out.toByteArray()
    }

    private fun downloadToFile(
        urlStr: String,
        targetFile: File,
        maxBytes: Long,
        token: DownloadToken,
        onProgress: (Long) -> Unit,
    ) {
        openVerifiedHttpsStream(urlStr, maxBytes, token) { conn ->
            conn.inputStream.use { input ->
                FileOutputStream(targetFile).use { output ->
                    val buffer = ByteArray(32 * 1024)
                    var received = 0L
                    while (true) {
                        if (token.cancelled) throw UpdateFlowException("cancelled", "已取消下载", canRetry = true)
                        val read = input.read(buffer)
                        if (read < 0) break
                        received += read
                        if (received > maxBytes) {
                            throw UpdateFlowException(
                                errorCode = "checksumMismatch",
                                userMessage = "安装包实际大小超过发布信息，已删除文件。请重试，或前往发布页面手动下载。",
                                canRetry = true,
                            )
                        }
                        output.write(buffer, 0, read)
                        onProgress(received)
                    }
                    output.flush()
                    output.fd.sync()
                }
            }
        }
    }

    private fun openVerifiedHttpsStream(
        initialUrl: String,
        maxBytes: Long,
        token: DownloadToken,
        consume: (HttpURLConnection) -> Unit,
    ) {
        if (!SelfUpdateVerifier.isSecureUpdateUrl(initialUrl)) {
            throw UpdateFlowException(
                errorCode = "insecureUrl",
                userMessage = "更新地址未使用受保护的 HTTPS 连接，已中止更新。请前往发布页面手动下载。",
                canRetry = false,
            )
        }
        var current = URL(initialUrl)
        for (hop in 0..SelfUpdateVerifier.MAX_REDIRECT_HOPS) {
            if (token.cancelled) throw UpdateFlowException("cancelled", "已取消下载", canRetry = true)
            val conn = (current.openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                useCaches = false
                requestMethod = "GET"
                setRequestProperty("Accept-Encoding", "identity")
                setRequestProperty("User-Agent", "Tap-Code-Android")
            }
            token.currentConnection = conn
            try {
                val status = conn.responseCode
                if (status == HttpURLConnection.HTTP_MOVED_PERM ||
                    status == HttpURLConnection.HTTP_MOVED_TEMP ||
                    status == HttpURLConnection.HTTP_SEE_OTHER ||
                    status == 307 ||
                    status == 308
                ) {
                    val location = conn.getHeaderField("Location")
                    when (val verdict = SelfUpdateVerifier.resolveRedirectTarget(current, location, hop)) {
                        is SelfUpdateVerifier.RedirectOutcome.Follow -> {
                            current = verdict.nextUrl
                            continue
                        }
                        is SelfUpdateVerifier.RedirectOutcome.Rejected -> throw UpdateFlowException(
                            errorCode = verdict.errorCode,
                            userMessage = verdict.message,
                            canRetry = verdict.canRetry,
                        )
                    }
                }
                if (status != HttpURLConnection.HTTP_OK) {
                    throw UpdateFlowException(
                        errorCode = "downloadFailed",
                        userMessage = "下载失败：更新服务器返回 HTTP $status。可点击「重试」重新下载。",
                        canRetry = true,
                    )
                }
                val contentLength = conn.contentLengthLong
                if (contentLength > maxBytes) {
                    throw UpdateFlowException(
                        errorCode = "checksumMismatch",
                        userMessage = "安装包文件大小与发布信息不符，已中止下载。请重试，或前往发布页面手动下载。",
                        canRetry = true,
                    )
                }
                consume(conn)
                return
            } catch (flow: UpdateFlowException) {
                throw flow
            } catch (ioError: IOException) {
                if (token.cancelled) {
                    throw UpdateFlowException("cancelled", "已取消下载", canRetry = true)
                }
                throw classifyDownloadIoException(ioError)
            } finally {
                token.currentConnection = null
                try {
                    conn.disconnect()
                } catch (_: Exception) {
                }
            }
        }
        throw UpdateFlowException(
            errorCode = "downloadFailed",
            userMessage = "下载失败：下载地址重定向次数过多。可点击「重试」重新下载。",
            canRetry = true,
        )
    }

    private fun classifyDownloadIoException(error: IOException): UpdateFlowException {
        if (isNoSpaceException(error)) {
            return UpdateFlowException(
                errorCode = "insufficientSpace",
                userMessage = "设备可用存储空间不足，下载已中止并清理临时文件。请清理空间后点击「重试」。",
                canRetry = true,
            )
        }
        if (!isForegroundInteractive()) {
            return UpdateFlowException(
                errorCode = "downloadFailed",
                userMessage = "下载失败：应用处于后台或锁屏期间网络连接中断。可点击「重试」重新下载。",
                canRetry = true,
            )
        }
        val reason = when (error) {
            is UnknownHostException, is ConnectException, is NoRouteToHostException -> "无法连接更新服务器，请检查网络连接"
            is SocketTimeoutException -> "连接超时"
            is SSLException -> "安全连接建立失败"
            else -> "网络连接中断"
        }
        return UpdateFlowException(
            errorCode = "downloadFailed",
            userMessage = "下载失败：$reason。可点击「重试」重新下载。",
            canRetry = true,
        )
    }

    private fun isNoSpaceException(error: IOException): Boolean {
        val msg = error.message.orEmpty()
        if (msg.contains("ENOSPC", ignoreCase = true) || msg.contains("No space left", ignoreCase = true)) {
            return true
        }
        val free = availableCacheBytes()
        return free in 0L until (8L * 1024L * 1024L)
    }

    private fun isForegroundInteractive(): Boolean {
        val activity = activityRef?.get()
        if (!activityResumed || activity == null || activity.isFinishing || activity.isDestroyed) {
            return false
        }
        val keyguard = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        if (keyguard?.isKeyguardLocked == true) {
            return false
        }
        return true
    }

    private fun availableCacheBytes(): Long = try {
        val target = if (appContext.cacheDir.exists()) appContext.cacheDir else appContext.filesDir
        StatFs(target.absolutePath).availableBytes
    } catch (_: Exception) {
        -1L
    }

    private fun readInstalledVersionCode(): Long = try {
        val pm = appContext.packageManager
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(appContext.packageName, PackageManager.PackageInfoFlags.of(0L))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(appContext.packageName, 0)
        }
        info.longVersionCode
    } catch (_: Exception) {
        0L
    }

    private fun readArchivePackageInfo(apkPath: String): PackageInfo? = try {
        val pm = appContext.packageManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageArchiveInfo(apkPath, PackageManager.PackageInfoFlags.of(0L))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageArchiveInfo(apkPath, 0)
        }
    } catch (_: Exception) {
        null
    }

    private fun readInstalledCertSha256Set(): Set<String> = try {
        val pm = appContext.packageManager
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(
                appContext.packageName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
            )
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(appContext.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        }
        val signingInfo = info.signingInfo
        val signers = when {
            signingInfo == null -> emptyArray()
            signingInfo.hasMultipleSigners() -> signingInfo.apkContentsSigners.orEmpty()
            !signingInfo.apkContentsSigners.isNullOrEmpty() -> signingInfo.apkContentsSigners
            else -> signingInfo.signingCertificateHistory?.lastOrNull()?.let { arrayOf(it) }.orEmpty()
        }
        signers.map { SelfUpdateVerifier.sha256Hex(it.toByteArray()) }.toSet()
    } catch (_: Exception) {
        emptySet()
    }

    private fun postStateIfCurrentToken(token: DownloadToken, next: UpdateStateSnapshot) {
        mainHandler.post {
            if (activeDownload !== token || token.cancelled) return@post
            emitState(next)
        }
    }

    private fun emitState(next: UpdateStateSnapshot) {
        state = next
        val map = next.toMap()
        if (Looper.myLooper() == Looper.getMainLooper()) {
            activeChannel?.invokeMethod("stateChanged", map)
        } else {
            mainHandler.post {
                activeChannel?.invokeMethod("stateChanged", map)
            }
        }
    }

    private fun cleanupRuntimeAndCacheAsync() {
        runOnWorker { deleteCacheAll() }
    }

    private fun deleteCacheAll() {
        try {
            if (cacheRoot.exists()) {
                cacheRoot.deleteRecursively()
            }
        } catch (_: Exception) {
        }
    }

    private fun abandonSessionQuietly(sessionId: Int) {
        try {
            appContext.packageManager.packageInstaller.abandonSession(sessionId)
        } catch (_: Exception) {
        }
    }

    private fun abandonAllMySessions() {
        try {
            val installer = appContext.packageManager.packageInstaller
            for (info in installer.mySessions) {
                try {
                    installer.abandonSession(info.sessionId)
                } catch (_: Exception) {
                }
            }
        } catch (_: Exception) {
        }
    }

    companion object {
        const val ACTION_INSTALL_STATUS = "com.tapcode.client.SELF_UPDATE_INSTALL_STATUS"
        private const val CACHE_DIR_NAME = "self-update"
        private const val PENDING_METADATA_NAME = "pending-install.properties"
        private const val CONNECT_TIMEOUT_MS = 20_000
        private const val READ_TIMEOUT_MS = 30_000
        private const val DOWNGRADE_REJECT_MESSAGE =
            "Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。"

        @Volatile
        private var instance: SelfUpdaterEngine? = null

        fun get(appContext: Context): SelfUpdaterEngine =
            instance ?: synchronized(this) {
                instance ?: SelfUpdaterEngine(appContext.applicationContext).also { instance = it }
            }
    }
}
