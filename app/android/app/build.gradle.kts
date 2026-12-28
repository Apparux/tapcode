plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 發佈金鑰：發佈流程（.github/workflows/release-android.yml）把金鑰解碼到暫存目錄，經環境變數交來路徑、密碼與別名。
// - TAP_ANDROID_KEYSTORE：PKCS12 金鑰檔的路徑；TAP_ANDROID_KEYSTORE_PASSWORD：密碼（PKCS12 的金鑰與金鑰庫同一個）；
//   TAP_ANDROID_KEY_ALIAS：別名。
// - 密碼只從環境變數讀，不經 -P 或 gradle.properties：flutter build -v 會印出 Gradle 的參數，ps 也看得到命令列。
//   configuration cache 也不開（gradle.properties），讀到的值不會存進 .gradle/。
// - 沒有 TAP_ANDROID_KEYSTORE 時用這台的 debug 金鑰（~/.android/debug.keystore）：本機建置照常，建出的 APK 跟正式版
//   不能互相覆蓋安裝。
// - TAP_ANDROID_REQUIRE_RELEASE_KEY=1（發佈流程設）時沒有金鑰就失敗，不會用 debug 金鑰出版。
// 錯誤訊息只寫變數名稱，不寫路徑與值。
class ReleaseKey(val store: File, val password: String, val alias: String)

val releaseKey: ReleaseKey? =
    System.getenv("TAP_ANDROID_KEYSTORE")?.takeIf { it.isNotBlank() }?.let { path ->
        val password = System.getenv("TAP_ANDROID_KEYSTORE_PASSWORD").orEmpty()
        val alias = System.getenv("TAP_ANDROID_KEY_ALIAS").orEmpty()
        val missing =
            listOfNotNull(
                "TAP_ANDROID_KEYSTORE_PASSWORD".takeIf { password.isEmpty() },
                "TAP_ANDROID_KEY_ALIAS".takeIf { alias.isEmpty() },
            )
        if (missing.isNotEmpty()) {
            throw GradleException("设置了 TAP_ANDROID_KEYSTORE，但缺少 ${missing.joinToString("、")}。")
        }
        val store = file(path)
        if (!store.isFile) throw GradleException("TAP_ANDROID_KEYSTORE 指向的密钥文件不存在。")
        ReleaseKey(store, password, alias)
    }
if (releaseKey == null && System.getenv("TAP_ANDROID_REQUIRE_RELEASE_KEY") == "1") {
    throw GradleException("设置了 TAP_ANDROID_REQUIRE_RELEASE_KEY=1，但没有 TAP_ANDROID_KEYSTORE（发布密钥）。")
}

android {
    // applicationId 發佈後不能改（改了就是另一個 App，舊的不能覆蓋安裝）。Android 的套件名稱不能有連字號，所以不是
    // iOS、macOS 的 com.tap-code.*。Kotlin 的套件路徑跟著（src/main/kotlin/com/tapcode/client/）。
    namespace = "com.tapcode.client"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.tapcode.client"
        // 最低 Android 9（API 28）：外掛的下限都在 24 以下，原生程式碼最高用到 API 28 的 ImageDecoder（PasteFiles.kt）與
        // API 26 的 AudioFocusRequest／自適應圖示；Android 12 的啟動畫面底色放在 values-v31，dataExtractionRules 僅於 12+ 生效。
        minSdk = 28
        targetSdk = flutter.targetSdkVersion
        // 建置號（--build-number）就是 versionCode：只出一種 ABI，不加 Flutter 分 ABI 時的倍數。
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk {
            // 只出 arm64-v8a。Flutter 外掛套用時先放了 armeabi-v7a、arm64-v8a、x86_64（這個區塊在它之後執行），
            // 不清掉的話第三方的 .so（ML Kit、jni）還會帶另外兩種，32 位元的手機裝得上、一打開就閃退。
            // 不能再加 --split-per-abi（AGP 不准 abiFilters 與分 ABI 同時設定）。
            abiFilters.clear()
            abiFilters += "arm64-v8a"
        }
    }

    signingConfigs {
        releaseKey?.let { key ->
            create("release") {
                storeFile = key.store
                storeType = "pkcs12"
                storePassword = key.password
                keyAlias = key.alias
                keyPassword = key.password
                // 最低 Android 9（API 28）：Android 9 起有 v3 就先驗 v3，v3 已經足夠，也留著日後換金鑰（金鑰輪換）的路；v2 一併
                // 簽上，相容只認 v2 的工具。v1（JAR 簽章）只有 Android 7.0 以前用得到。不寫時的預設值文件沒寫，所以
                // 明確設定。app/build-apk.sh 建完用 apksigner 核對，照 API 24 驗，v2、v3 都驗得到（照 28 驗時有了 v3
                // 就不驗 v2）。
                enableV1Signing = false
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (releaseKey != null) "release" else "debug")
            // 不把 git 的提交與倉庫位置寫進 APK（META-INF/version-control-info.textproto）。
            vcsInfo.include = false
        }
    }

    // 相依清單只給 Google Play 看，不上架就不帶（加密過的檔，掃描看不到內容）。
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }

    // 原生程式庫（lib/arm64-v8a/*.so）改為壓縮存放以縮小 APK 下載體積；AGP 會同步在合併後的 AndroidManifest.xml
    // 寫入 android:extractNativeLibs="true"，安裝時由系統解開至應用目錄（安裝後佔用空間會多出解開的 .so）。
    // classes.dex 維持現狀不壓縮，不設定 dex.useLegacyPackaging。
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
