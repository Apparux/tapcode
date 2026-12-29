package com.tapcode.client

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.net.URL
import java.nio.file.Files
import java.security.KeyStore
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream

class SelfUpdateVerifierTest {

    @Test
    fun `only HTTPS URLs without embedded credentials are accepted and HTTP downgrade redirect is rejected`() {
        assertTrue(SelfUpdateVerifier.isSecureUpdateUrl("https://github.com/tapaixx/Tap-Code/releases/download/app-0.2/Tap-Code-0.2-android-arm64.apk"))
        assertFalse(SelfUpdateVerifier.isSecureUpdateUrl("http://github.com/tapaixx/Tap-Code/a.apk"))
        assertFalse(SelfUpdateVerifier.isSecureUpdateUrl("https://token:secret@github.com/example/tap-code/a.apk"))
        assertFalse(SelfUpdateVerifier.isSecureUpdateUrl("file:///data/local/tmp/a.apk"))
        assertTrue(SelfUpdateVerifier.isSecureUpdateUrl("http://127.0.0.1:8080/a.apk", allowLoopbackHttp = true))
        assertFalse(SelfUpdateVerifier.isSecureUpdateUrl("http://192.168.1.2:8080/a.apk", allowLoopbackHttp = true))

        val origin = URL("https://api.github.com/repos/example/tap-code/releases/assets/123")
        val okHop = SelfUpdateVerifier.resolveRedirectTarget(
            origin,
            "https://release-assets.githubusercontent.com/github-production-release-asset/123?sp=r&sig=secret",
            hopCount = 0,
        )
        assertTrue(okHop is SelfUpdateVerifier.RedirectOutcome.Follow)

        val downgrade = SelfUpdateVerifier.resolveRedirectTarget(
            origin,
            "http://release-assets.githubusercontent.com/github-production-release-asset/123",
            hopCount = 0,
        )
        assertTrue(downgrade is SelfUpdateVerifier.RedirectOutcome.Rejected)
        assertEquals("insecureUrl", (downgrade as SelfUpdateVerifier.RedirectOutcome.Rejected).errorCode)
        assertFalse(downgrade.canRetry)

        val tooMany = SelfUpdateVerifier.resolveRedirectTarget(
            origin,
            "https://release-assets.githubusercontent.com/next",
            hopCount = SelfUpdateVerifier.MAX_REDIRECT_HOPS,
        )
        assertTrue(tooMany is SelfUpdateVerifier.RedirectOutcome.Rejected)
        assertEquals("downloadFailed", (tooMany as SelfUpdateVerifier.RedirectOutcome.Rejected).errorCode)
    }

    @Test
    fun `sensitive tokens and presigned query parameters are redacted from error messages`() {
        val raw = "Download failed for https://release-assets.githubusercontent.com/asset/99?sp=r&se=2026&sig=AbCdEf123 " +
            "with Authorization: Bearer ghp_1234567890abcdefABCDEF and github_pat_11AABBCCDD_secretTokenValue001122"
        val cleaned = SelfUpdateVerifier.redactSensitiveText(raw)
        assertFalse(cleaned.contains("AbCdEf123"))
        assertFalse(cleaned.contains("ghp_1234567890abcdefABCDEF"))
        assertFalse(cleaned.contains("github_pat_"))
        assertFalse(cleaned.contains("sp=r"))
        assertTrue(cleaned.contains("https://release-assets.githubusercontent.com/asset/99"))
    }

    @Test
    fun `sha256 file parser and file size plus checksum verification reject tampering`() {
        val name = "Tap-Code-pre-0.2.1-android-arm64.apk"
        val dir = Files.createTempDirectory("tap-android-verify-").toFile()
        try {
            val apk = File(dir, name)
            val payload = ByteArray(150_000) { (it * 31 and 0xff).toByte() }
            apk.writeBytes(payload)
            val expectedHex = SelfUpdateVerifier.sha256Hex(payload)

            assertEquals(expectedHex, SelfUpdateVerifier.parseSha256File("$expectedHex  $name\n", name))
            assertEquals(expectedHex, SelfUpdateVerifier.parseSha256File("${expectedHex.uppercase()} *$name", name))
            assertNull(SelfUpdateVerifier.parseSha256File("$expectedHex  Other-App.apk", name))
            assertNull(SelfUpdateVerifier.parseSha256File("not-a-sha256  $name", name))

            assertEquals(
                SelfUpdateVerifier.VerificationOutcome.Ok,
                SelfUpdateVerifier.verifyFileSizeAndSha256(apk, payload.size.toLong(), expectedHex),
            )

            // 大小不符
            val sizeBad = SelfUpdateVerifier.verifyFileSizeAndSha256(apk, payload.size.toLong() + 1L, expectedHex)
            assertTrue(sizeBad is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("checksumMismatch", (sizeBad as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)

            // 竄改 1 個位元組但大小不變
            payload[42] = (payload[42].toInt() xor 0x01).toByte()
            apk.writeBytes(payload)
            val shaBad = SelfUpdateVerifier.verifyFileSizeAndSha256(apk, payload.size.toLong(), expectedHex)
            assertTrue(shaBad is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("checksumMismatch", (shaBad as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `package name and versionCode checks enforce same package and strictly newer build except channel switch`() {
        // 正常升級
        assertEquals(
            SelfUpdateVerifier.VerificationOutcome.Ok,
            SelfUpdateVerifier.verifyApkPackageAndVersion(
                installedPackageName = "com.tapcode.client",
                installedVersionCode = 500L,
                archivePackageName = "com.tapcode.client",
                archiveVersionCode = 501L,
                expectedBuild = 501L,
                allowChannelSwitch = false,
            ),
        )

        // 套件名稱不同
        val wrongPkg = SelfUpdateVerifier.verifyApkPackageAndVersion(
            installedPackageName = "com.tapcode.client",
            installedVersionCode = 500L,
            archivePackageName = "com.tapcode.other",
            archiveVersionCode = 501L,
            expectedBuild = 501L,
            allowChannelSwitch = false,
        )
        assertTrue(wrongPkg is SelfUpdateVerifier.VerificationOutcome.Failed)
        assertEquals("bundleInvalid", (wrongPkg as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        assertFalse(wrongPkg.canRetry)

        // 一般更新不允許同版或降版
        for (target in listOf(500L, 499L)) {
            val notNewer = SelfUpdateVerifier.verifyApkPackageAndVersion(
                installedPackageName = "com.tapcode.client",
                installedVersionCode = 500L,
                archivePackageName = "com.tapcode.client",
                archiveVersionCode = target,
                expectedBuild = target,
                allowChannelSwitch = false,
            )
            assertTrue(notNewer is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("bundleInvalid", (notNewer as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        }

        // 切換頻道仍拒絕較低建置號（Android 系統不允許直接降版，須於下載前即攔截），只允許跨頻道更高建置號
        val downgradeOnSwitch = SelfUpdateVerifier.verifyApkPackageAndVersion(
            installedPackageName = "com.tapcode.client",
            installedVersionCode = 500L,
            archivePackageName = "com.tapcode.client",
            archiveVersionCode = 480L,
            expectedBuild = 480L,
            allowChannelSwitch = true,
        )
        assertTrue(downgradeOnSwitch is SelfUpdateVerifier.VerificationOutcome.Failed)
        assertEquals("downgradeNotSupported", (downgradeOnSwitch as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        assertFalse(downgradeOnSwitch.canRetry)

        val preDownloadDowngrade = SelfUpdateVerifier.verifyRequestParameters(
            build = 480L,
            ownBuild = 500L,
            name = "Tap-Code-0.1-android-arm64.apk",
            size = 20_000_000L,
            url = "https://github.com/tapaixx/Tap-Code/releases/download/app-0.1/Tap-Code-0.1-android-arm64.apk",
            sha256Url = "https://github.com/tapaixx/Tap-Code/releases/download/app-0.1/Tap-Code-0.1-android-arm64.apk.sha256",
            allowChannelSwitch = true,
        )
        assertTrue(preDownloadDowngrade is SelfUpdateVerifier.VerificationOutcome.Failed)
        assertEquals("downgradeNotSupported", (preDownloadDowngrade as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        assertFalse(preDownloadDowngrade.canRetry)

        assertEquals(
            SelfUpdateVerifier.VerificationOutcome.Ok,
            SelfUpdateVerifier.verifyApkPackageAndVersion(
                installedPackageName = "com.tapcode.client",
                installedVersionCode = 500L,
                archivePackageName = "com.tapcode.client",
                archiveVersionCode = 520L,
                expectedBuild = 520L,
                allowChannelSwitch = true,
            ),
        )
        val sameOnSwitch = SelfUpdateVerifier.verifyApkPackageAndVersion(
            installedPackageName = "com.tapcode.client",
            installedVersionCode = 500L,
            archivePackageName = "com.tapcode.client",
            archiveVersionCode = 500L,
            expectedBuild = 500L,
            allowChannelSwitch = true,
        )
        assertTrue(sameOnSwitch is SelfUpdateVerifier.VerificationOutcome.Failed)
    }

    @Test
    fun `pending install recovery keeps valid within TTL and purges expired or mismatched records`() {
        val sha = "a".repeat(64)
        val meta = SelfUpdateVerifier.PendingInstallMetadata(
            fileName = "Tap-Code-pre-0.1.4-android-arm64.apk",
            build = 440L,
            version = "pre-0.1.4",
            size = 23_068_672L,
            sha256Hex = sha,
            ownBuild = 439L,
            savedAtMs = 1_700_000_000_000L,
        )
        val encoded = SelfUpdateVerifier.encodePendingInstall(meta)

        // 1. 30 分鐘內、已安裝建置號未變、檔案存在且大小一致 → 保留並恢復。
        val recovered = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = encoded,
            currentOwnBuild = 439L,
            nowMs = 1_700_000_000_000L + 10 * 60 * 1000L,
            apkExists = true,
            apkLength = 23_068_672L,
        )
        assertTrue(recovered is SelfUpdateVerifier.PendingRecoveryOutcome.Recover)
        assertEquals(meta, (recovered as SelfUpdateVerifier.PendingRecoveryOutcome.Recover).metadata)

        // 2. 超過 30 分鐘過期 → 清除。
        val expired = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = encoded,
            currentOwnBuild = 439L,
            nowMs = 1_700_000_000_000L + SelfUpdateVerifier.PENDING_INSTALL_TTL_MS + 1L,
            apkExists = true,
            apkLength = 23_068_672L,
        )
        assertTrue(expired is SelfUpdateVerifier.PendingRecoveryOutcome.Purge)

        // 3. 目前安裝的建置號已改變（例如已手動安裝成功）→ 清除。
        val upgraded = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = encoded,
            currentOwnBuild = 440L,
            nowMs = 1_700_000_000_000L + 60_000L,
            apkExists = true,
            apkLength = 23_068_672L,
        )
        assertTrue(upgraded is SelfUpdateVerifier.PendingRecoveryOutcome.Purge)

        // 4. 檔案缺失或大小不符 → 清除。
        val missingFile = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = encoded,
            currentOwnBuild = 439L,
            nowMs = 1_700_000_000_000L + 60_000L,
            apkExists = false,
            apkLength = -1L,
        )
        assertTrue(missingFile is SelfUpdateVerifier.PendingRecoveryOutcome.Purge)

        val wrongSize = SelfUpdateVerifier.evaluatePendingInstallRecovery(
            rawProperties = encoded,
            currentOwnBuild = 439L,
            nowMs = 1_700_000_000_000L + 60_000L,
            apkExists = true,
            apkLength = 23_068_671L,
        )
        assertTrue(wrongSize is SelfUpdateVerifier.PendingRecoveryOutcome.Purge)
    }

    @Test
    fun `optional real public release APK matches pinned release-cert sha256 and fails on 1-byte tamper`() {
        val realApkPath = System.getenv("TAP_REAL_RELEASE_APK")?.trim().orEmpty()
        if (realApkPath.isEmpty()) return

        val realApk = File(realApkPath)
        assertTrue("真实发布 APK 不存在: $realApkPath", realApk.isFile)
        val shaPath = System.getenv("TAP_REAL_RELEASE_SHA256")?.trim().orEmpty()
        if (shaPath.isNotEmpty()) {
            val expectedSha = SelfUpdateVerifier.parseSha256File(File(shaPath).readText(Charsets.UTF_8), realApk.name)
            assertNotNull("无法解析真实发布 .sha256", expectedSha)
            assertEquals(
                SelfUpdateVerifier.VerificationOutcome.Ok,
                SelfUpdateVerifier.verifyFileSizeAndSha256(realApk, realApk.length(), expectedSha!!),
            )
        }

        val certFilePath = System.getenv("TAP_REAL_RELEASE_CERT_FILE")?.trim().orEmpty()
        val certFile = if (certFilePath.isNotEmpty()) File(certFilePath) else File("../release-cert.sha256")
        assertTrue("找不到发布证书指纹档: ${certFile.absolutePath}", certFile.isFile)
        val pinnedCertHex = certFile.readLines(Charsets.UTF_8)
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith("#") }
            .joinToString("")
            .replace(":", "")
            .replace(" ", "")
            .lowercase()

        val extracted = SelfUpdateVerifier.extractAndVerifyApkSigners(realApk, sdkInt = 28)
        assertEquals(setOf(pinnedCertHex), extracted)
        assertEquals(
            SelfUpdateVerifier.VerificationOutcome.Ok,
            SelfUpdateVerifier.verifyApkSigningCertificates(realApk, setOf(pinnedCertHex), sdkInt = 28),
        )

        val dir = Files.createTempDirectory("tap-real-apk-tamper-").toFile()
        try {
            val tampered = File(dir, realApk.name)
            val bytes = realApk.readBytes()
            val flipPos = bytes.size / 3
            bytes[flipPos] = (bytes[flipPos].toInt() xor 0x01).toByte()
            tampered.writeBytes(bytes)

            val tamperedOutcome = SelfUpdateVerifier.verifyApkSigningCertificates(tampered, setOf(pinnedCertHex), sdkInt = 28)
            assertTrue(tamperedOutcome is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("signatureInvalid", (tamperedOutcome as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `real apksigner v2 and v3 signed APK without v1 verifies matching cert and rejects wrong cert or tampering`() {
        val sdkRoot = System.getenv("ANDROID_HOME") ?: System.getenv("ANDROID_SDK_ROOT") ?: "/opt/android-sdk"
        val buildToolsRoot = File(sdkRoot, "build-tools")
        val apksigner = buildToolsRoot.listFiles()
            ?.sortedBy { it.name }
            ?.map { File(it, "apksigner") }
            ?.lastOrNull { it.canExecute() }
        val javaHome = System.getenv("JAVA_HOME") ?: System.getProperty("java.home")
        val keytool = File(File(javaHome, "bin"), "keytool")
        assertNotNull("测试环境需提供 Android SDK build-tools 中的 apksigner", apksigner)
        assertTrue("测试环境需提供 JDK keytool", keytool.canExecute())

        val dir = Files.createTempDirectory("tap-apksig-test-").toFile()
        try {
            val ksA = File(dir, "keyA.p12")
            val ksB = File(dir, "keyB.p12")
            generatePkcs12Key(keytool, ksA, "aliasA", "passA123", "CN=TapCodeTestA")
            generatePkcs12Key(keytool, ksB, "aliasB", "passB123", "CN=TapCodeTestB")

            val certADigest = readCertSha256(ksA, "aliasA", "passA123")
            val certBDigest = readCertSha256(ksB, "aliasB", "passB123")

            // 建立超過 1 MiB 的多段內容（classes.dex 未壓縮 STORED + lib/arm64-v8a/libapp.so 壓縮 DEFLATED），
            // 貼近正式版 useLegacyPackaging=true 的 APK 結構並覆蓋跨 1 MiB 分塊摘要計算。
            val unsignedApk = File(dir, "unsigned.apk")
            ZipOutputStream(FileOutputStream(unsignedApk)).use { zos ->
                zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
                zos.write("manifest-placeholder".toByteArray(Charsets.UTF_8))
                zos.closeEntry()

                val dexBytes = ByteArray(256_000) { idx -> ((idx * 13 + 7) and 0xff).toByte() }
                val dexCrc = CRC32().apply { update(dexBytes) }.value
                val dexEntry = ZipEntry("classes.dex").apply {
                    method = ZipEntry.STORED
                    size = dexBytes.size.toLong()
                    compressedSize = dexBytes.size.toLong()
                    crc = dexCrc
                }
                zos.putNextEntry(dexEntry)
                zos.write(dexBytes)
                zos.closeEntry()

                val soEntry = ZipEntry("lib/arm64-v8a/libapp.so").apply {
                    method = ZipEntry.DEFLATED
                }
                zos.putNextEntry(soEntry)
                val soBytes = ByteArray(1_350_000) { idx -> ((idx * 17 + (idx shr 7)) and 0xff).toByte() }
                zos.write(soBytes)
                zos.closeEntry()
            }
            ZipFile(unsignedApk).use { zf ->
                assertEquals(ZipEntry.STORED, zf.getEntry("classes.dex").method)
                val so = zf.getEntry("lib/arm64-v8a/libapp.so")
                assertEquals(ZipEntry.DEFLATED, so.method)
                assertTrue(so.compressedSize < so.size)
            }

            // 與正式建置相同：關閉 v1，只簽 v2 與 v3。
            val signedA = File(dir, "signedA.apk")
            runCommand(
                listOf(
                    apksigner!!.absolutePath,
                    "sign",
                    "--ks", ksA.absolutePath,
                    "--ks-type", "PKCS12",
                    "--ks-pass", "pass:passA123",
                    "--ks-key-alias", "aliasA",
                    "--v1-signing-enabled", "false",
                    "--v2-signing-enabled", "true",
                    "--v3-signing-enabled", "true",
                    "--min-sdk-version", "28",
                    "--out", signedA.absolutePath,
                    unsignedApk.absolutePath,
                ),
                javaHome,
            )

            // 1. 同一把憑證簽署：v3（API 28）驗證通過。
            assertEquals(
                SelfUpdateVerifier.VerificationOutcome.Ok,
                SelfUpdateVerifier.verifyApkSigningCertificates(signedA, setOf(certADigest), sdkInt = 28),
            )

            // 2. 只簽 v2（不含 v1 與 v3）時同樣驗證通過。
            val signedV2Only = File(dir, "signedV2Only.apk")
            runCommand(
                listOf(
                    apksigner.absolutePath,
                    "sign",
                    "--ks", ksA.absolutePath,
                    "--ks-type", "PKCS12",
                    "--ks-pass", "pass:passA123",
                    "--ks-key-alias", "aliasA",
                    "--v1-signing-enabled", "false",
                    "--v2-signing-enabled", "true",
                    "--v3-signing-enabled", "false",
                    "--min-sdk-version", "28",
                    "--out", signedV2Only.absolutePath,
                    unsignedApk.absolutePath,
                ),
                javaHome,
            )
            assertEquals(
                SelfUpdateVerifier.VerificationOutcome.Ok,
                SelfUpdateVerifier.verifyApkSigningCertificates(signedV2Only, setOf(certADigest), sdkInt = 28),
            )

            // 3. 另一把有效金鑰簽署（憑證與已安裝 App 不符）：必須拒絕。
            val mismatch = SelfUpdateVerifier.verifyApkSigningCertificates(signedA, setOf(certBDigest), sdkInt = 28)
            assertTrue(mismatch is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("signatureInvalid", (mismatch as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)

            // 4. 未簽章的純 ZIP：必須拒絕。
            val unsignedOutcome = SelfUpdateVerifier.verifyApkSigningCertificates(unsignedApk, setOf(certADigest), sdkInt = 28)
            assertTrue(unsignedOutcome is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("signatureInvalid", (unsignedOutcome as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)

            // 5. 簽完後竄改 ZIP 內容區 1 個位元組：密碼學摘要檢查必須攔截。
            val tampered = File(dir, "tampered.apk")
            val tamperedBytes = signedA.readBytes()
            tamperedBytes[256] = (tamperedBytes[256].toInt() xor 0xff).toByte()
            tampered.writeBytes(tamperedBytes)
            val tamperedOutcome = SelfUpdateVerifier.verifyApkSigningCertificates(tampered, setOf(certADigest), sdkInt = 28)
            assertTrue(tamperedOutcome is SelfUpdateVerifier.VerificationOutcome.Failed)
            assertEquals("signatureInvalid", (tamperedOutcome as SelfUpdateVerifier.VerificationOutcome.Failed).errorCode)
        } finally {
            dir.deleteRecursively()
        }
    }

    private fun generatePkcs12Key(keytool: File, store: File, alias: String, password: String, dn: String) {
        runCommand(
            listOf(
                keytool.absolutePath,
                "-genkeypair",
                "-keystore", store.absolutePath,
                "-storetype", "PKCS12",
                "-storepass", password,
                "-keypass", password,
                "-alias", alias,
                "-keyalg", "RSA",
                "-keysize", "2048",
                "-validity", "365",
                "-dname", dn,
            ),
            keytool.parentFile!!.parentFile!!.absolutePath,
        )
    }

    private fun readCertSha256(store: File, alias: String, password: String): String {
        val ks = KeyStore.getInstance("PKCS12")
        store.inputStream().use { ks.load(it, password.toCharArray()) }
        val cert = ks.getCertificate(alias)
        return SelfUpdateVerifier.sha256Hex(cert.encoded)
    }

    private fun runCommand(cmd: List<String>, javaHome: String) {
        val pb = ProcessBuilder(cmd)
        val env = pb.environment()
        env["JAVA_HOME"] = javaHome
        env["PATH"] = "$javaHome/bin:${env["PATH"].orEmpty()}"
        pb.redirectErrorStream(true)
        val proc = pb.start()
        val output = proc.inputStream.bufferedReader().readText()
        val exit = proc.waitFor()
        assertEquals("Command failed (${cmd.joinToString(" ")}): $output", 0, exit)
    }
}
