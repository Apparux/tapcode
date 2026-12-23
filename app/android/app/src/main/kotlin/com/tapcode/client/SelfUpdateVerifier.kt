package com.tapcode.client

import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream
import java.io.RandomAccessFile
import java.net.URI
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.MGF1ParameterSpec
import java.security.spec.PSSParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.io.StringReader
import java.io.StringWriter
import java.util.Locale
import java.util.Properties

/**
 * Android 應用內更新的純 JVM 核對與過濾規則（零 `android.*` 相依，可直接於 JVM 單元測試驗證）：
 * - 下載網址與轉址檢查：僅接受 HTTPS，禁止轉址降級為 HTTP 或夾帶使用者憑據，限制轉址次數與檔案大小上限；
 * - 敏感資訊遮罩：清除錯誤訊息中的查詢參數、GitHub 權杖與預簽名簽章參數，防止權杖寫入日誌或畫面錯誤訊息；
 * - `.sha256` 解析與檔案大小、串流 SHA-256 校驗；
 * - 套件名稱、`versionCode`（一般升級嚴格遞增、明確切換頻道時允許不同建置號）核對；
 * - APK Signature Scheme v2（0x7109871a）與 v3（0xf05368c0）區塊密碼學驗簽與簽署者 X.509 憑證指紋比對，
 *   避免 Android 9–12 `PackageManager.getPackageArchiveInfo` 在無 v1 簽章時取不到 `signingInfo` 或跳過整包雜湊驗證。
 */
internal object SelfUpdateVerifier {
    const val MAX_APK_BYTES: Long = 512L * 1024L * 1024L
    const val MAX_SHA256_FILE_BYTES: Int = 64 * 1024
    const val MAX_REDIRECT_HOPS: Int = 5
    const val MIN_FREE_SPACE_BUFFER_BYTES: Long = 64L * 1024L * 1024L
    const val PENDING_INSTALL_TTL_MS: Long = 30L * 60L * 1000L
    private const val CLOCK_SKEW_TOLERANCE_MS: Long = 60L * 1000L

    private const val CHUNK_SIZE_BYTES: Int = 1024 * 1024
    private const val ZIP_EOCD_MAGIC: Int = 0x06054b50
    private const val ZIP64_LOCATOR_MAGIC: Int = 0x07064b50
    private const val ZIP_EOCD_MIN_SIZE: Int = 22
    private const val ZIP_EOCD_MAX_COMMENT: Int = 0xffff
    private const val APK_SIG_BLOCK_MIN_SIZE: Int = 32
    private const val APK_SIG_BLOCK_MAX_SIZE: Long = 32L * 1024L * 1024L
    private const val APK_SIG_SCHEME_V2_ID: Int = 0x7109871a
    private const val APK_SIG_SCHEME_V3_ID: Int = -0x0fac9740 // 0xf05368c0

    private const val SIG_RSA_PSS_WITH_SHA256: Int = 0x0101
    private const val SIG_RSA_PSS_WITH_SHA512: Int = 0x0102
    private const val SIG_RSA_PKCS1_V1_5_WITH_SHA256: Int = 0x0103
    private const val SIG_RSA_PKCS1_V1_5_WITH_SHA512: Int = 0x0104
    private const val SIG_ECDSA_WITH_SHA256: Int = 0x0201
    private const val SIG_ECDSA_WITH_SHA512: Int = 0x0202
    private const val SIG_DSA_WITH_SHA256: Int = 0x0301

    private const val DIGEST_SHA256: Int = 1
    private const val DIGEST_SHA512: Int = 2

    private val APK_SIG_BLOCK_MAGIC: ByteArray = "APK Sig Block 42".toByteArray(Charsets.US_ASCII)
    private val SAFE_APK_NAME = Regex("^[A-Za-z0-9][A-Za-z0-9._-]*\\.apk$")
    private val HEX_64 = Regex("^[0-9a-f]{64}$")
    private val WHITESPACE = Regex("\\s+")

    private val URL_WITH_QUERY_OR_AUTH = Regex(
        "(?i)\\bhttps?://(?:[^/\\s:@]+(?::[^/\\s@]*)?@)?([^/\\s?#]+)(/[^\\s?#]*)?(?:\\?[^\\s#]*)?(?:#[^\\s]*)?",
    )
    private val GITHUB_TOKEN_PATTERN = Regex("\\b(?:gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{20,})\\b")
    private val BEARER_PATTERN = Regex("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]+")
    private val SENSITIVE_KV_PATTERN = Regex(
        "(?i)\\b(token|access_token|authorization|sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|sp|sv|se)=([^&\\s]+)",
    )

    sealed class VerificationOutcome {
        data object Ok : VerificationOutcome()

        data class Failed(
            val errorCode: String,
            val message: String,
            val canRetry: Boolean,
        ) : VerificationOutcome()
    }

    sealed class RedirectOutcome {
        data class Follow(val nextUrl: URL) : RedirectOutcome()

        data class Rejected(
            val errorCode: String,
            val message: String,
            val canRetry: Boolean,
        ) : RedirectOutcome()
    }

    data class PendingInstallMetadata(
        val fileName: String,
        val build: Long,
        val version: String?,
        val size: Long,
        val sha256Hex: String,
        val ownBuild: Long,
        val savedAtMs: Long,
    )

    sealed class PendingRecoveryOutcome {
        data class Recover(val metadata: PendingInstallMetadata) : PendingRecoveryOutcome()

        data class Purge(val reason: String) : PendingRecoveryOutcome()
    }

    fun encodePendingInstall(meta: PendingInstallMetadata): String {
        val props = Properties()
        props.setProperty("fileName", meta.fileName)
        props.setProperty("build", meta.build.toString())
        if (!meta.version.isNullOrBlank()) {
            props.setProperty("version", meta.version)
        }
        props.setProperty("size", meta.size.toString())
        props.setProperty("sha256Hex", meta.sha256Hex.lowercase(Locale.US))
        props.setProperty("ownBuild", meta.ownBuild.toString())
        props.setProperty("savedAtMs", meta.savedAtMs.toString())
        val writer = StringWriter()
        props.store(writer, null)
        return writer.toString()
    }

    /**
     * 冷啟動時評估是否保留上次因等待「安装未知应用」授權（Android 11+ 變更權限會結束原程序）而暫存的已核對安裝包：
     * 紀錄必須格式完整、未超過 [ttlMs]（預設 30 分鐘）、目前安裝的 `ownBuild` 未變、目標 `build > ownBuild`，
     * 且快取檔案實際存在、大小相符；任一不符即回傳 [PendingRecoveryOutcome.Purge] 清除整個快取目錄。
     */
    fun evaluatePendingInstallRecovery(
        rawProperties: String?,
        currentOwnBuild: Long,
        nowMs: Long,
        apkExists: Boolean,
        apkLength: Long,
        ttlMs: Long = PENDING_INSTALL_TTL_MS,
    ): PendingRecoveryOutcome {
        if (rawProperties.isNullOrBlank()) {
            return PendingRecoveryOutcome.Purge("missing_metadata")
        }
        val props = Properties()
        try {
            props.load(StringReader(rawProperties))
        } catch (_: Exception) {
            return PendingRecoveryOutcome.Purge("malformed_metadata")
        }
        val fileName = props.getProperty("fileName")?.trim().orEmpty()
        val build = props.getProperty("build")?.trim()?.toLongOrNull() ?: -1L
        val version = props.getProperty("version")?.trim()?.takeIf { it.isNotEmpty() }
        val size = props.getProperty("size")?.trim()?.toLongOrNull() ?: -1L
        val sha256Hex = props.getProperty("sha256Hex")?.trim()?.lowercase(Locale.US).orEmpty()
        val ownBuild = props.getProperty("ownBuild")?.trim()?.toLongOrNull() ?: -1L
        val savedAtMs = props.getProperty("savedAtMs")?.trim()?.toLongOrNull() ?: -1L

        if (!isValidApkFileName(fileName) ||
            build <= 0L ||
            size <= 0L ||
            size > MAX_APK_BYTES ||
            !HEX_64.matches(sha256Hex) ||
            ownBuild <= 0L ||
            savedAtMs <= 0L
        ) {
            return PendingRecoveryOutcome.Purge("invalid_fields")
        }
        if (ownBuild != currentOwnBuild || build <= currentOwnBuild) {
            return PendingRecoveryOutcome.Purge("installed_build_changed")
        }
        val ageMs = nowMs - savedAtMs
        if (ageMs < -CLOCK_SKEW_TOLERANCE_MS || ageMs > ttlMs) {
            return PendingRecoveryOutcome.Purge("expired")
        }
        if (!apkExists || apkLength != size) {
            return PendingRecoveryOutcome.Purge("apk_missing_or_size_mismatch")
        }
        return PendingRecoveryOutcome.Recover(
            PendingInstallMetadata(
                fileName = fileName,
                build = build,
                version = version,
                size = size,
                sha256Hex = sha256Hex,
                ownBuild = ownBuild,
                savedAtMs = savedAtMs,
            ),
        )
    }

    fun isValidApkFileName(name: String): Boolean = SAFE_APK_NAME.matches(name)

    fun requiredStorageBytes(apkSize: Long): Long {
        val safeSize = if (apkSize > 0L) apkSize else 0L
        return safeSize * 2L + MIN_FREE_SPACE_BUFFER_BYTES
    }

    fun formatSpaceMegabytes(bytes: Long): String {
        if (bytes <= 0L) return "0 MB"
        val mb = bytes.toDouble() / (1024.0 * 1024.0)
        if (mb >= 1024.0) {
            return String.format(Locale.US, "%.1f GB", mb / 1024.0)
        }
        val rounded = kotlin.math.ceil(mb).toLong().coerceAtLeast(1L)
        return "$rounded MB"
    }

    fun isSecureUpdateUrl(raw: String, allowLoopbackHttp: Boolean = false): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return false
        val uri = try {
            URI(trimmed)
        } catch (_: Exception) {
            return false
        }
        val scheme = uri.scheme?.lowercase(Locale.US) ?: return false
        val host = uri.host?.lowercase(Locale.US) ?: return false
        if (host.isBlank() || uri.userInfo != null) return false
        if (scheme == "https") return true
        if (allowLoopbackHttp && scheme == "http" && (host == "127.0.0.1" || host == "localhost")) {
            return true
        }
        return false
    }

    fun resolveRedirectTarget(
        currentUrl: URL,
        locationHeader: String?,
        hopCount: Int,
        allowLoopbackHttp: Boolean = false,
    ): RedirectOutcome {
        if (hopCount >= MAX_REDIRECT_HOPS) {
            return RedirectOutcome.Rejected(
                errorCode = "downloadFailed",
                message = "下载地址重定向次数过多",
                canRetry = true,
            )
        }
        val location = locationHeader?.trim().orEmpty()
        if (location.isEmpty()) {
            return RedirectOutcome.Rejected(
                errorCode = "downloadFailed",
                message = "更新服务器未返回有效的重定向地址",
                canRetry = true,
            )
        }
        val resolved = try {
            URL(currentUrl, location)
        } catch (_: Exception) {
            return RedirectOutcome.Rejected(
                errorCode = "downloadFailed",
                message = "更新服务器返回的重定向地址格式无效",
                canRetry = true,
            )
        }
        if (!isSecureUpdateUrl(resolved.toString(), allowLoopbackHttp = allowLoopbackHttp)) {
            return RedirectOutcome.Rejected(
                errorCode = "insecureUrl",
                message = "更新地址重定向至不受保护的非 HTTPS 连接，已中止更新。请前往发布页面手动下载。",
                canRetry = false,
            )
        }
        return RedirectOutcome.Follow(resolved)
    }

    /**
     * 移除錯誤訊息中可能出現的網址查詢字串、使用者憑據、Bearer 標頭與 GitHub 訪問權杖。
     */
    fun redactSensitiveText(raw: String?): String {
        if (raw.isNullOrBlank()) return ""
        var text = raw.trim()
        text = URL_WITH_QUERY_OR_AUTH.replace(text) { match ->
            val host = match.groupValues[1]
            val path = match.groupValues[2]
            val scheme = if (match.value.lowercase(Locale.US).startsWith("https://")) "https://" else "http://"
            "$scheme$host$path"
        }
        text = BEARER_PATTERN.replace(text, "Bearer [已隐藏]")
        text = GITHUB_TOKEN_PATTERN.replace(text, "[已隐藏]")
        text = SENSITIVE_KV_PATTERN.replace(text) { match -> "${match.groupValues[1]}=[已隐藏]" }
        return text
    }

    /**
     * 解析 `.sha256` 內容（格式 `<64位十六進位>  <檔名>` 或僅 `<64位十六進位>`）；若帶檔名則須與 [expectedFileName] 一致。
     */
    fun parseSha256File(content: String, expectedFileName: String): String? {
        val firstLine = content.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() } ?: return null
        val parts = firstLine.split(WHITESPACE)
        if (parts.isEmpty()) return null
        val hex = parts[0].lowercase(Locale.US)
        if (!HEX_64.matches(hex)) return null
        if (parts.size >= 2) {
            val rawName = parts[1].removePrefix("*")
            if (rawName != expectedFileName) return null
        }
        return hex
    }

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return toHex(digest)
    }

    fun sha256Hex(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buf)
                if (read <= 0) break
                md.update(buf, 0, read)
            }
        }
        return toHex(md.digest())
    }

    fun verifyRequestParameters(
        build: Long,
        ownBuild: Long,
        name: String,
        size: Long,
        url: String,
        sha256Url: String,
        allowChannelSwitch: Boolean,
        allowLoopbackHttp: Boolean = false,
    ): VerificationOutcome {
        if (!isSecureUpdateUrl(url, allowLoopbackHttp) || !isSecureUpdateUrl(sha256Url, allowLoopbackHttp)) {
            return VerificationOutcome.Failed(
                errorCode = "insecureUrl",
                message = "更新地址未使用受保护的 HTTPS 连接，已中止更新。请前往发布页面手动下载。",
                canRetry = false,
            )
        }
        if (!isValidApkFileName(name) || build <= 0L || size <= 0L || size > MAX_APK_BYTES) {
            return VerificationOutcome.Failed(
                errorCode = "invalidRequest",
                message = "安装包发布信息无效，无法在应用内更新。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
        if (allowChannelSwitch && build < ownBuild) {
            return VerificationOutcome.Failed(
                errorCode = "downgradeNotSupported",
                message = "Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。",
                canRetry = false,
            )
        }
        if (build <= ownBuild) {
            return VerificationOutcome.Failed(
                errorCode = "invalidRequest",
                message = "当前客户端已是该版本或更新版本。",
                canRetry = false,
            )
        }
        return VerificationOutcome.Ok
    }

    fun verifyFileSizeAndSha256(
        apkFile: File,
        expectedSize: Long,
        expectedSha256Hex: String,
    ): VerificationOutcome {
        if (!apkFile.isFile || expectedSize <= 0L || expectedSize > MAX_APK_BYTES) {
            return VerificationOutcome.Failed(
                errorCode = "checksumMismatch",
                message = "安装包文件不存在或大小无效，已删除临时文件。请重试，或前往发布页面手动下载。",
                canRetry = true,
            )
        }
        val actualSize = apkFile.length()
        if (actualSize != expectedSize) {
            return VerificationOutcome.Failed(
                errorCode = "checksumMismatch",
                message = "安装包文件大小与发布信息不符，已删除损坏的文件。请重试，或前往发布页面手动下载。",
                canRetry = true,
            )
        }
        val normalizedExpected = expectedSha256Hex.trim().lowercase(Locale.US)
        if (!HEX_64.matches(normalizedExpected)) {
            return VerificationOutcome.Failed(
                errorCode = "checksumMismatch",
                message = "安装包校验码格式无效，已删除临时文件。请重试，或前往发布页面手动下载。",
                canRetry = true,
            )
        }
        val actualHex = sha256Hex(apkFile)
        val equal = MessageDigest.isEqual(
            actualHex.toByteArray(Charsets.US_ASCII),
            normalizedExpected.toByteArray(Charsets.US_ASCII),
        )
        if (!equal) {
            return VerificationOutcome.Failed(
                errorCode = "checksumMismatch",
                message = "安装包 SHA-256 校验未通过，已删除损坏的文件。请重试，或前往发布页面手动下载。",
                canRetry = true,
            )
        }
        return VerificationOutcome.Ok
    }

    fun verifyApkPackageAndVersion(
        installedPackageName: String,
        installedVersionCode: Long,
        archivePackageName: String?,
        archiveVersionCode: Long,
        expectedBuild: Long,
        allowChannelSwitch: Boolean,
    ): VerificationOutcome {
        if (archivePackageName.isNullOrBlank()) {
            return VerificationOutcome.Failed(
                errorCode = "bundleInvalid",
                message = "安装包无法解析，已中止更新并删除文件。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
        if (archivePackageName != installedPackageName) {
            return VerificationOutcome.Failed(
                errorCode = "bundleInvalid",
                message = "安装包应用标识与当前客户端不一致，已中止更新并删除文件。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
        if (archiveVersionCode <= 0L || (expectedBuild > 0L && archiveVersionCode != expectedBuild)) {
            return VerificationOutcome.Failed(
                errorCode = "bundleInvalid",
                message = "安装包构建号与发布信息不一致，已中止更新并删除文件。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
        if (allowChannelSwitch && archiveVersionCode < installedVersionCode) {
            return VerificationOutcome.Failed(
                errorCode = "downgradeNotSupported",
                message = "Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。",
                canRetry = false,
            )
        }
        if (archiveVersionCode <= installedVersionCode) {
            return VerificationOutcome.Failed(
                errorCode = "bundleInvalid",
                message = "安装包构建号不高于当前已安装版本，已中止更新并删除文件。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
        return VerificationOutcome.Ok
    }

    /**
     * 解析並完整驗證 APK Signature Scheme v3／v2 簽章區塊與全檔 1 MiB 分段雜湊，並比對簽署者憑證 SHA-256 指紋集合與目前已安裝的 App 完全相同。
     */
    fun verifyApkSigningCertificates(
        apkFile: File,
        installedCertSha256HexSet: Set<String>,
        sdkInt: Int = 28,
    ): VerificationOutcome {
        val normalizedInstalled = installedCertSha256HexSet
            .map { it.trim().lowercase(Locale.US) }
            .filter { HEX_64.matches(it) }
            .toSet()
        if (normalizedInstalled.isEmpty()) {
            return VerificationOutcome.Failed(
                errorCode = "signatureInvalid",
                message = "无法读取当前应用的签名证书，已中止更新并删除文件。请前往发布页面手动下载。",
                canRetry = false,
            )
        }

        return try {
            val extracted = extractAndVerifyApkSigners(apkFile, sdkInt)
            if (extracted != normalizedInstalled) {
                VerificationOutcome.Failed(
                    errorCode = "signatureInvalid",
                    message = "安装包签名证书与当前已安装客户端不一致，已中止更新并删除文件。请前往发布页面核对版本。",
                    canRetry = false,
                )
            } else {
                VerificationOutcome.Ok
            }
        } catch (error: ApkSignatureException) {
            VerificationOutcome.Failed(
                errorCode = "signatureInvalid",
                message = error.userMessage,
                canRetry = false,
            )
        } catch (_: Exception) {
            VerificationOutcome.Failed(
                errorCode = "signatureInvalid",
                message = "安装包数字签名校验失败，已中止更新并删除文件。请前往发布页面核对版本。",
                canRetry = false,
            )
        }
    }

    private class ApkSignatureException(val userMessage: String) : Exception(userMessage)

    private class VerifiedSignerRecord(
        val digestKind: Int,
        val expectedDigest: ByteArray,
        val certSha256Hex: String,
    )

    internal fun extractAndVerifyApkSigners(apkFile: File, sdkInt: Int = 28): Set<String> {
        if (!apkFile.isFile) {
            throw ApkSignatureException("安装包文件不存在，已中止更新。")
        }
        RandomAccessFile(apkFile, "r").use { raf ->
            val channel = raf.channel
            val fileSize = channel.size()
            if (fileSize < ZIP_EOCD_MIN_SIZE + APK_SIG_BLOCK_MIN_SIZE || fileSize > MAX_APK_BYTES) {
                throw ApkSignatureException("安装包结构无效，已中止更新并删除文件。请前往发布页面核对版本。")
            }

            val (eocdOffset, cdOffset, eocdBytes) = locateZipSections(channel, fileSize)
            val (sigBlockOffset, pairsBuffer) = locateApkSigningBlock(channel, cdOffset)

            var v2Block: ByteBuffer? = null
            var v3Block: ByteBuffer? = null
            while (pairsBuffer.hasRemaining()) {
                if (pairsBuffer.remaining() < 12) {
                    throw ApkSignatureException("安装包签名区块损坏，已中止更新并删除文件。请前往发布页面核对版本。")
                }
                val pairLenLong = pairsBuffer.long
                if (pairLenLong < 4L || pairLenLong > pairsBuffer.remaining().toLong()) {
                    throw ApkSignatureException("安装包签名区块长度异常，已中止更新并删除文件。请前往发布页面核对版本。")
                }
                val pairLen = pairLenLong.toInt()
                val nextPos = pairsBuffer.position() + pairLen
                val id = pairsBuffer.int
                val value = sliceLittleEndian(pairsBuffer, pairLen - 4)
                pairsBuffer.position(nextPos)
                when (id) {
                    APK_SIG_SCHEME_V3_ID -> v3Block = value
                    APK_SIG_SCHEME_V2_ID -> v2Block = value
                }
            }

            // Android 9（API 28）起優先驗證 v3 簽章，無 v3 時驗證 v2 簽章。
            val signers = when {
                v3Block != null -> verifySchemeSigners(v3Block, isV3 = true, sdkInt = sdkInt)
                v2Block != null -> verifySchemeSigners(v2Block, isV3 = false, sdkInt = sdkInt)
                else -> throw ApkSignatureException("安装包缺少 APK v2/v3 数字签名，已中止更新并删除文件。请前往发布页面核对版本。")
            }

            val neededDigestKinds = signers.map { it.digestKind }.toSet()
            val computedDigests = computeApkContentDigests(
                channel = channel,
                sigBlockOffset = sigBlockOffset,
                cdOffset = cdOffset,
                eocdOffset = eocdOffset,
                originalEocdBytes = eocdBytes,
                digestKinds = neededDigestKinds,
            )

            for (signer in signers) {
                val actual = computedDigests[signer.digestKind]
                    ?: throw ApkSignatureException("安装包摘要算法不受支持，已中止更新并删除文件。")
                if (!MessageDigest.isEqual(actual, signer.expectedDigest)) {
                    throw ApkSignatureException("安装包数字签名校验未通过，已中止更新并删除文件。请前往发布页面核对版本。")
                }
            }

            return signers.map { it.certSha256Hex }.toSet()
        }
    }

    private fun locateZipSections(channel: FileChannel, fileSize: Long): Triple<Long, Long, ByteArray> {
        val searchSize = minOf(fileSize, (ZIP_EOCD_MIN_SIZE + ZIP_EOCD_MAX_COMMENT).toLong()).toInt()
        val tailStart = fileSize - searchSize
        val tail = readExact(channel, tailStart, searchSize)
        tail.order(ByteOrder.LITTLE_ENDIAN)

        var eocdPosInTail = -1
        val maxComment = searchSize - ZIP_EOCD_MIN_SIZE
        for (commentLen in 0..maxComment) {
            val candidate = searchSize - ZIP_EOCD_MIN_SIZE - commentLen
            if (tail.getInt(candidate) == ZIP_EOCD_MAGIC) {
                val recordedCommentLen = tail.getShort(candidate + 20).toInt() and 0xffff
                if (recordedCommentLen == commentLen) {
                    eocdPosInTail = candidate
                    break
                }
            }
        }
        if (eocdPosInTail < 0) {
            throw ApkSignatureException("安装包不是有效的 APK 压缩结构，已中止更新并删除文件。请前往发布页面核对版本。")
        }

        val eocdOffset = tailStart + eocdPosInTail
        if (eocdOffset >= 20L) {
            val locatorBuf = readExact(channel, eocdOffset - 20L, 4)
            locatorBuf.order(ByteOrder.LITTLE_ENDIAN)
            if (locatorBuf.getInt(0) == ZIP64_LOCATOR_MAGIC) {
                throw ApkSignatureException("安装包采用不支持的 ZIP64 格式，已中止更新并删除文件。")
            }
        }

        val diskNumber = tail.getShort(eocdPosInTail + 4).toInt() and 0xffff
        val cdDiskNumber = tail.getShort(eocdPosInTail + 6).toInt() and 0xffff
        if (diskNumber != 0 || cdDiskNumber != 0) {
            throw ApkSignatureException("安装包分卷结构无效，已中止更新并删除文件。")
        }

        val cdSize = tail.getInt(eocdPosInTail + 12).toLong() and 0xffffffffL
        val cdOffset = tail.getInt(eocdPosInTail + 16).toLong() and 0xffffffffL
        if (cdOffset < APK_SIG_BLOCK_MIN_SIZE || cdOffset + cdSize != eocdOffset) {
            throw ApkSignatureException("安装包目录偏移无效，已中止更新并删除文件。请前往发布页面核对版本。")
        }

        val eocdLen = (fileSize - eocdOffset).toInt()
        val eocdBytes = ByteArray(eocdLen)
        tail.position(eocdPosInTail)
        tail.get(eocdBytes)
        return Triple(eocdOffset, cdOffset, eocdBytes)
    }

    private fun locateApkSigningBlock(channel: FileChannel, cdOffset: Long): Pair<Long, ByteBuffer> {
        val footer = readExact(channel, cdOffset - 24L, 24)
        footer.order(ByteOrder.LITTLE_ENDIAN)
        val sizeInFooter = footer.getLong(0)
        val magicBytes = ByteArray(16)
        footer.position(8)
        footer.get(magicBytes)
        if (!magicBytes.contentEquals(APK_SIG_BLOCK_MAGIC)) {
            throw ApkSignatureException("安装包缺少签名区块，已中止更新并删除文件。请前往发布页面核对版本。")
        }
        if (sizeInFooter < 24L || sizeInFooter > APK_SIG_BLOCK_MAX_SIZE || sizeInFooter > cdOffset - 8L) {
            throw ApkSignatureException("安装包签名区块大小无效，已中止更新并删除文件。请前往发布页面核对版本。")
        }
        val totalSize = sizeInFooter + 8L
        val sigBlockOffset = cdOffset - totalSize
        if (sigBlockOffset < 0L || sigBlockOffset > Int.MAX_VALUE.toLong()) {
            throw ApkSignatureException("安装包签名区块位置无效，已中止更新并删除文件。")
        }
        val block = readExact(channel, sigBlockOffset, totalSize.toInt())
        block.order(ByteOrder.LITTLE_ENDIAN)
        val sizeInHeader = block.getLong(0)
        if (sizeInHeader != sizeInFooter) {
            throw ApkSignatureException("安装包签名区块头尾不一致，已中止更新并删除文件。请前往发布页面核对版本。")
        }
        block.position(8)
        val pairs = sliceLittleEndian(block, (sizeInFooter - 24L).toInt())
        return Pair(sigBlockOffset, pairs)
    }

    private fun verifySchemeSigners(block: ByteBuffer, isV3: Boolean, sdkInt: Int): List<VerifiedSignerRecord> {
        val signersSlice = getLengthPrefixedSlice(block)
        if (!signersSlice.hasRemaining()) {
            throw ApkSignatureException("安装包未包含任何签署者，已中止更新并删除文件。")
        }
        val results = mutableListOf<VerifiedSignerRecord>()
        val certFactory = CertificateFactory.getInstance("X.509")
        while (signersSlice.hasRemaining()) {
            val signer = getLengthPrefixedSlice(signersSlice)
            val signedData = getLengthPrefixedSlice(signer)
            var minSdk = 0
            var maxSdk = Int.MAX_VALUE
            if (isV3) {
                if (signer.remaining() < 8) {
                    throw ApkSignatureException("安装包 v3 签署者格式损坏，已中止更新并删除文件。")
                }
                minSdk = signer.int
                maxSdk = signer.int
            }
            val signaturesSlice = getLengthPrefixedSlice(signer)
            val publicKeyBytes = readLengthPrefixedBytes(signer)

            if (isV3 && (sdkInt < minSdk || sdkInt > maxSdk)) {
                continue
            }

            var bestAlgo = -1
            var bestSigBytes: ByteArray? = null
            while (signaturesSlice.hasRemaining()) {
                val sigEntry = getLengthPrefixedSlice(signaturesSlice)
                if (sigEntry.remaining() < 4) {
                    throw ApkSignatureException("安装包签名条目损坏，已中止更新并删除文件。")
                }
                val algo = sigEntry.int
                val sigBytes = readLengthPrefixedBytes(sigEntry)
                if (isSupportedSigAlgorithm(algo)) {
                    if (bestAlgo == -1 || compareSigAlgorithm(algo, bestAlgo) > 0) {
                        bestAlgo = algo
                        bestSigBytes = sigBytes
                    }
                }
            }
            if (bestAlgo == -1 || bestSigBytes == null) {
                throw ApkSignatureException("安装包采用不受支持的签名算法，已中止更新并删除文件。")
            }

            val signedBytes = ByteArray(signedData.remaining())
            signedData.mark()
            signedData.get(signedBytes)
            signedData.reset()

            val publicKey = KeyFactory.getInstance(keyAlgorithmOf(bestAlgo))
                .generatePublic(X509EncodedKeySpec(publicKeyBytes))
            val verifier = createSignatureVerifier(bestAlgo)
            verifier.initVerify(publicKey)
            verifier.update(signedBytes)
            if (!verifier.verify(bestSigBytes)) {
                throw ApkSignatureException("安装包数字签名校验失败，已中止更新并删除文件。请前往发布页面核对版本。")
            }

            val digestsSlice = getLengthPrefixedSlice(signedData)
            val certsSlice = getLengthPrefixedSlice(signedData)
            if (isV3) {
                if (signedData.remaining() < 8) {
                    throw ApkSignatureException("安装包 v3 签名数据损坏，已中止更新并删除文件。")
                }
                val signedMinSdk = signedData.int
                val signedMaxSdk = signedData.int
                if (signedMinSdk != minSdk || signedMaxSdk != maxSdk) {
                    throw ApkSignatureException("安装包 v3 系统版本范围不匹配，已中止更新并删除文件。")
                }
            }

            var matchedDigest: ByteArray? = null
            while (digestsSlice.hasRemaining()) {
                val digestEntry = getLengthPrefixedSlice(digestsSlice)
                if (digestEntry.remaining() < 4) {
                    throw ApkSignatureException("安装包摘要条目损坏，已中止更新并删除文件。")
                }
                val digestSigAlgo = digestEntry.int
                val digestBytes = readLengthPrefixedBytes(digestEntry)
                if (digestSigAlgo == bestAlgo) {
                    matchedDigest = digestBytes
                }
            }
            if (matchedDigest == null) {
                throw ApkSignatureException("安装包签名摘要与签名算法不匹配，已中止更新并删除文件。")
            }

            if (!certsSlice.hasRemaining()) {
                throw ApkSignatureException("安装包未包含签名证书，已中止更新并删除文件。")
            }
            val firstCertDer = readLengthPrefixedBytes(certsSlice)
            val x509 = certFactory.generateCertificate(ByteArrayInputStream(firstCertDer)) as X509Certificate
            val certKeyMatches = x509.publicKey.encoded?.contentEquals(publicKeyBytes) == true ||
                x509.publicKey == publicKey
            if (!certKeyMatches) {
                throw ApkSignatureException("安装包签名证书与签名公钥不一致，已中止更新并删除文件。")
            }

            results.add(
                VerifiedSignerRecord(
                    digestKind = contentDigestKindOf(bestAlgo),
                    expectedDigest = matchedDigest,
                    certSha256Hex = sha256Hex(firstCertDer),
                ),
            )
        }

        if (results.isEmpty()) {
            throw ApkSignatureException("安装包没有适用于当前系统版本的有效签名，已中止更新并删除文件。")
        }
        return results
    }

    private fun computeApkContentDigests(
        channel: FileChannel,
        sigBlockOffset: Long,
        cdOffset: Long,
        eocdOffset: Long,
        originalEocdBytes: ByteArray,
        digestKinds: Set<Int>,
    ): Map<Int, ByteArray> {
        val modifiedEocd = originalEocdBytes.copyOf()
        // 依 APK Signature Scheme v2 規格：計算摘要時將 EOCD 內 Central Directory 偏移替換為 Signing Block 偏移。
        ByteBuffer.wrap(modifiedEocd).order(ByteOrder.LITTLE_ENDIAN).putInt(16, sigBlockOffset.toInt())

        val section1Chunks = chunkCountOf(sigBlockOffset)
        val section2Len = eocdOffset - cdOffset
        val section2Chunks = chunkCountOf(section2Len)
        val section3Chunks = chunkCountOf(modifiedEocd.size.toLong())
        val totalChunks = section1Chunks + section2Chunks + section3Chunks

        val sortedKinds = digestKinds.toList()
        val digestWidths = IntArray(sortedKinds.size) { digestOutputBytesOf(sortedKinds[it]) }
        val chunkDigestBuffers = Array(sortedKinds.size) { idx ->
            val out = ByteArray(5 + totalChunks * digestWidths[idx])
            out[0] = 0x5a.toByte()
            ByteBuffer.wrap(out, 1, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(totalChunks)
            out
        }
        val mds = Array(sortedKinds.size) { idx -> MessageDigest.getInstance(jcaDigestNameOf(sortedKinds[idx])) }

        val chunkHeader = ByteArray(5)
        chunkHeader[0] = 0xa5.toByte()
        val chunkBuf = ByteBuffer.allocate(CHUNK_SIZE_BYTES)
        var chunkIndex = 0

        fun feedFileRange(startOffset: Long, length: Long) {
            var remaining = length
            var pos = startOffset
            while (remaining > 0L) {
                val size = minOf(remaining, CHUNK_SIZE_BYTES.toLong()).toInt()
                ByteBuffer.wrap(chunkHeader, 1, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(size)
                chunkBuf.clear()
                chunkBuf.limit(size)
                while (chunkBuf.hasRemaining()) {
                    val read = channel.read(chunkBuf, pos + chunkBuf.position())
                    if (read < 0) throw ApkSignatureException("读取安装包内容失败，已中止更新。")
                }
                for (i in sortedKinds.indices) {
                    val md = mds[i]
                    md.reset()
                    md.update(chunkHeader)
                    chunkBuf.flip()
                    md.update(chunkBuf)
                    val outOffset = 5 + chunkIndex * digestWidths[i]
                    val written = md.digest(chunkDigestBuffers[i], outOffset, digestWidths[i])
                    if (written != digestWidths[i]) {
                        throw ApkSignatureException("计算安装包摘要失败，已中止更新。")
                    }
                }
                pos += size
                remaining -= size
                chunkIndex++
            }
        }

        fun feedMemorySection(bytes: ByteArray) {
            var offset = 0
            while (offset < bytes.size) {
                val size = minOf(bytes.size - offset, CHUNK_SIZE_BYTES)
                ByteBuffer.wrap(chunkHeader, 1, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(size)
                for (i in sortedKinds.indices) {
                    val md = mds[i]
                    md.reset()
                    md.update(chunkHeader)
                    md.update(bytes, offset, size)
                    val outOffset = 5 + chunkIndex * digestWidths[i]
                    val written = md.digest(chunkDigestBuffers[i], outOffset, digestWidths[i])
                    if (written != digestWidths[i]) {
                        throw ApkSignatureException("计算安装包摘要失败，已中止更新。")
                    }
                }
                offset += size
                chunkIndex++
            }
        }

        feedFileRange(0L, sigBlockOffset)
        feedFileRange(cdOffset, section2Len)
        feedMemorySection(modifiedEocd)

        val out = HashMap<Int, ByteArray>(sortedKinds.size)
        for (i in sortedKinds.indices) {
            val md = mds[i]
            md.reset()
            out[sortedKinds[i]] = md.digest(chunkDigestBuffers[i])
        }
        return out
    }

    private fun chunkCountOf(length: Long): Int =
        if (length <= 0L) 0 else ((length + CHUNK_SIZE_BYTES - 1L) / CHUNK_SIZE_BYTES).toInt()

    private fun isSupportedSigAlgorithm(algo: Int): Boolean = when (algo) {
        SIG_RSA_PSS_WITH_SHA256,
        SIG_RSA_PSS_WITH_SHA512,
        SIG_RSA_PKCS1_V1_5_WITH_SHA256,
        SIG_RSA_PKCS1_V1_5_WITH_SHA512,
        SIG_ECDSA_WITH_SHA256,
        SIG_ECDSA_WITH_SHA512,
        SIG_DSA_WITH_SHA256 -> true
        else -> false
    }

    private fun contentDigestKindOf(sigAlgo: Int): Int = when (sigAlgo) {
        SIG_RSA_PSS_WITH_SHA512,
        SIG_RSA_PKCS1_V1_5_WITH_SHA512,
        SIG_ECDSA_WITH_SHA512 -> DIGEST_SHA512
        else -> DIGEST_SHA256
    }

    private fun compareSigAlgorithm(a: Int, b: Int): Int =
        contentDigestRank(contentDigestKindOf(a)).compareTo(contentDigestRank(contentDigestKindOf(b)))

    private fun contentDigestRank(kind: Int): Int = when (kind) {
        DIGEST_SHA512 -> 2
        DIGEST_SHA256 -> 1
        else -> 0
    }

    private fun jcaDigestNameOf(kind: Int): String = when (kind) {
        DIGEST_SHA512 -> "SHA-512"
        else -> "SHA-256"
    }

    private fun digestOutputBytesOf(kind: Int): Int = when (kind) {
        DIGEST_SHA512 -> 64
        else -> 32
    }

    private fun keyAlgorithmOf(sigAlgo: Int): String = when (sigAlgo) {
        SIG_RSA_PSS_WITH_SHA256,
        SIG_RSA_PSS_WITH_SHA512,
        SIG_RSA_PKCS1_V1_5_WITH_SHA256,
        SIG_RSA_PKCS1_V1_5_WITH_SHA512 -> "RSA"
        SIG_ECDSA_WITH_SHA256,
        SIG_ECDSA_WITH_SHA512 -> "EC"
        SIG_DSA_WITH_SHA256 -> "DSA"
        else -> throw ApkSignatureException("不支持的签名密钥算法")
    }

    private fun createSignatureVerifier(sigAlgo: Int): Signature = when (sigAlgo) {
        SIG_RSA_PSS_WITH_SHA256 -> Signature.getInstance("SHA256withRSA/PSS").apply {
            setParameter(PSSParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA256, 32, 1))
        }
        SIG_RSA_PSS_WITH_SHA512 -> Signature.getInstance("SHA512withRSA/PSS").apply {
            setParameter(PSSParameterSpec("SHA-512", "MGF1", MGF1ParameterSpec.SHA512, 64, 1))
        }
        SIG_RSA_PKCS1_V1_5_WITH_SHA256 -> Signature.getInstance("SHA256withRSA")
        SIG_RSA_PKCS1_V1_5_WITH_SHA512 -> Signature.getInstance("SHA512withRSA")
        SIG_ECDSA_WITH_SHA256 -> Signature.getInstance("SHA256withECDSA")
        SIG_ECDSA_WITH_SHA512 -> Signature.getInstance("SHA512withECDSA")
        SIG_DSA_WITH_SHA256 -> Signature.getInstance("SHA256withDSA")
        else -> throw ApkSignatureException("不支持的签名算法")
    }

    private fun readExact(channel: FileChannel, offset: Long, length: Int): ByteBuffer {
        val buf = ByteBuffer.allocate(length)
        var pos = offset
        while (buf.hasRemaining()) {
            val read = channel.read(buf, pos)
            if (read < 0) {
                throw ApkSignatureException("读取安装包失败，已中止更新并删除文件。")
            }
            pos += read
        }
        buf.flip()
        return buf
    }

    private fun sliceLittleEndian(source: ByteBuffer, length: Int): ByteBuffer {
        if (length < 0 || length > source.remaining()) {
            throw ApkSignatureException("安装包签名数据结构越界，已中止更新并删除文件。")
        }
        val oldLimit = source.limit()
        val start = source.position()
        source.limit(start + length)
        val slice = source.slice().order(ByteOrder.LITTLE_ENDIAN)
        source.limit(oldLimit)
        return slice
    }

    private fun getLengthPrefixedSlice(source: ByteBuffer): ByteBuffer {
        if (source.remaining() < 4) {
            throw ApkSignatureException("安装包签名字段长度不足，已中止更新并删除文件。")
        }
        val len = source.int
        if (len < 0 || len > source.remaining()) {
            throw ApkSignatureException("安装包签名字段长度异常，已中止更新并删除文件。")
        }
        val slice = sliceLittleEndian(source, len)
        source.position(source.position() + len)
        return slice
    }

    private fun readLengthPrefixedBytes(source: ByteBuffer): ByteArray {
        val slice = getLengthPrefixedSlice(source)
        val bytes = ByteArray(slice.remaining())
        slice.get(bytes)
        return bytes
    }

    private fun toHex(bytes: ByteArray): String {
        val chars = CharArray(bytes.size * 2)
        val hexDigits = "0123456789abcdef"
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xff
            chars[i * 2] = hexDigits[v ushr 4]
            chars[i * 2 + 1] = hexDigits[v and 0x0f]
        }
        return String(chars)
    }
}
