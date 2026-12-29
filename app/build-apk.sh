#!/usr/bin/env bash
# 建 Android 的 APK（只有 arm64-v8a，在 Linux 上跑）。用法：build-apk.sh <輸出的 .apk>
# 版本號是 pubspec.yaml 的 version（+ 前面那一段），建置號是 TAP_CODE_ANDROID_BUILD（發佈流程給改過 app/ 的提交數），
# 也就是 versionCode：只出一種 ABI、不加 --split-per-abi（android/app/build.gradle.kts 的 abiFilters），versionCode
# 不乘上 ABI 的倍數。這個算法不能換：系統拒絕 versionCode 變小的安裝。
# 簽章照 android/app/build.gradle.kts：有 TAP_ANDROID_KEYSTORE、TAP_ANDROID_KEYSTORE_PASSWORD、TAP_ANDROID_KEY_ALIAS
# 時用發佈金鑰，沒有時用這台的 debug 金鑰；TAP_ANDROID_REQUIRE_RELEASE_KEY=1（發佈流程設）時沒有金鑰就失敗。
# 建完檢查，沒過就不輸出：
# - lib/ 底下只有 arm64-v8a/，且所有 .so 皆為壓縮存放（Deflate），classes*.dex 維持未壓縮存放（Stored）；
# - 合併後的 AndroidManifest.xml 帶有 android:extractNativeLibs="true"，且沒有 ML Kit 的回報元件（tool/check-apk-telemetry.sh）；
# - 用發佈金鑰時：apksigner 驗得過、只簽 v2 與 v3（沒有 v1）、只有一位簽署者，憑證指紋等於
#   android/release-cert.sha256（格式與比對方式寫在那個檔的開頭）。TAP_ANDROID_CERT_FILE 可換成別的指紋檔，只給
#   用測試金鑰驗證這支腳本時用。
# 要 JAVA_HOME（JDK 17，Gradle 與 apksigner 都用它）與 ANDROID_HOME（apksigner、aapt2 取 build-tools 最新的一版；
# APKSIGNER、AAPT2 可指定）。
# Flutter 版本照 sdk-version.env，由 check-sdk.sh 核對；FLUTTER_BIN 可指定另一份 SDK。
set -euo pipefail
cd "$(dirname "$0")"
[[ $# -eq 1 ]] || { echo "usage: build-apk.sh OUTPUT.apk" >&2; exit 2; }
out=$1
# Gradle 也會擋（android/app/build.gradle.kts）；這裡先擋，不用等到編完 Dart。
if [[ ${TAP_ANDROID_REQUIRE_RELEASE_KEY:-} == 1 && -z ${TAP_ANDROID_KEYSTORE:-} ]]; then
  echo "设置了 TAP_ANDROID_REQUIRE_RELEASE_KEY=1，但没有 TAP_ANDROID_KEYSTORE（发布密钥）。" >&2
  exit 1
fi
# 發佈流程設 TAP_CODE_NEUTRAL_ROOT：複製到中性的路徑重跑這支，APK 裡不留 runner 的工作目錄
# （見 scripts/release-neutral-build.sh）；沒設時照原地建置。
. ../scripts/release-neutral-build.sh android "${0##*/}" "$out"
. ./check-sdk.sh

# 用發佈金鑰簽的 APK：只簽 v2、v3；只有一位簽署者；憑證指紋等於指紋檔。照 Android 7.0（API 24，v2 的第一版）驗：
# 照實際的最低版本（Android 9，API 28）驗時，apksigner 找到 v3 就不驗 v2，v2 一律印 false。
verify_release_signature() {
  local apk=$1 apksigner cert_file expected report line actual
  apksigner=${APKSIGNER:-}
  if [[ -z $apksigner ]]; then
    apksigner=$(ls -d "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -n 1 || true)
  fi
  if [[ -z $apksigner ]]; then
    echo "找不到 apksigner：请设置 ANDROID_HOME，或用 APKSIGNER 指定路径。" >&2
    exit 2
  fi
  cert_file=${TAP_ANDROID_CERT_FILE:-android/release-cert.sha256}
  expected=$({ grep -v -e '^#' -e '^[[:space:]]*$' "$cert_file" || true; } | tr -d ':[:space:]' | tr 'A-F' 'a-f')
  if [[ ! $expected =~ ^[0-9a-f]{64}$ ]]; then
    echo "$cert_file 里应只有一行 SHA-256 指纹。" >&2
    exit 1
  fi
  # apksigner 的包裝腳本直接執行 PATH 裡的 java、不看 JAVA_HOME：跟 Gradle 用同一份 JDK。
  if ! report=$(PATH="${JAVA_HOME:+$JAVA_HOME/bin:}$PATH" "$apksigner" verify --min-sdk-version 24 --verbose \
    --print-certs "$apk"); then
    echo "apksigner 验证签名失败：$apk" >&2
    exit 1
  fi
  for line in \
    'Verified using v1 scheme (JAR signing): false' \
    'Verified using v2 scheme (APK Signature Scheme v2): true' \
    'Verified using v3 scheme (APK Signature Scheme v3): true' \
    'Number of signers: 1'; do
    if ! grep -qxF "$line" <<<"$report"; then
      echo "APK 的签名不符合要求，应为「${line}」；apksigner 的结果：" >&2
      grep -E '^(Verified using|Number of signers)' <<<"$report" >&2 || true
      exit 1
    fi
  done
  actual=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' <<<"$report")
  if [[ $actual != "$expected" ]]; then
    echo "APK 的签名证书与 $cert_file 不符：应为 ${expected}，实际为 ${actual:-（无）}。" >&2
    exit 1
  fi
}

pubspec_ver=$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)
client_version=${TAP_CODE_CLIENT_VERSION:-$pubspec_ver}
if [[ -n ${TAP_CODE_BUILD_NAME:-} ]]; then
  build_name=$TAP_CODE_BUILD_NAME
elif [[ $client_version =~ ^(pre|dev)-([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  build_name=${BASH_REMATCH[2]}
elif [[ $client_version =~ ^([0-9]+\.[0-9]+)$ ]]; then
  build_name="${BASH_REMATCH[1]}.0"
else
  build_name=$pubspec_ver
fi
number=${TAP_CODE_ANDROID_BUILD:-1}
repo=${TAP_CODE_REPO:-tapaixx/Tap-Code}
client_channel=${TAP_CODE_CLIENT_CHANNEL:-}
"$TAP_FLUTTER_BIN" pub get >/dev/null
"$TAP_FLUTTER_BIN" build apk --release --target-platform android-arm64 --build-name "$build_name" --build-number "$number" \
  --dart-define=TAP_CODE_CLIENT_VERSION="$client_version" --dart-define=TAP_CODE_CLIENT_BUILD="$number" \
  --dart-define=TAP_CODE_CLIENT_CHANNEL="$client_channel" --dart-define=TAP_CODE_REPO="$repo"
apk=build/app/outputs/flutter-apk/app-release.apk
[[ -f $apk ]] || { echo "找不到 $apk" >&2; exit 1; }

verify_apk_packaging() {
  local apk=$1 aapt2 sdk tree
  python3 -I -B - "$apk" <<'PY'
import re, sys, zipfile

apk_path = sys.argv[1]
with zipfile.ZipFile(apk_path, "r") as zf:
    infos = zf.infolist()

abis = sorted({
    parts[1]
    for i in infos
    for parts in [i.filename.split("/")]
    if len(parts) > 2 and parts[0] == "lib"
})
if abis != ["arm64-v8a"]:
    actual = " ".join(abis) if abis else "（无）"
    sys.stderr.write(f"APK 的 lib/ 里应只有 arm64-v8a，实际为：{actual}\n")
    raise SystemExit(1)

so_infos = [i for i in infos if i.filename.startswith("lib/") and i.filename.endswith(".so")]
if not so_infos:
    sys.stderr.write("APK 的 lib/arm64-v8a/ 里没有 .so 程序文件。\n")
    raise SystemExit(1)

uncompressed_so = [i.filename for i in so_infos if i.compress_type != zipfile.ZIP_DEFLATED]
if uncompressed_so:
    sys.stderr.write(
        f"APK 里的 .so 程序文件必须为压缩存放（Deflate），发现未压缩项：{', '.join(uncompressed_so)}\n"
    )
    raise SystemExit(1)

compressed_dex = [
    i.filename
    for i in infos
    if re.fullmatch(r"classes\d*\.dex", i.filename) and i.compress_type != zipfile.ZIP_STORED
]
if compressed_dex:
    sys.stderr.write(
        f"APK 里的 classes.dex 应维持未压缩存放（Stored），发现已压缩项：{', '.join(compressed_dex)}\n"
    )
    raise SystemExit(1)
PY

  aapt2=${AAPT2:-}
  if [[ -z $aapt2 ]]; then
    sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
    if [[ -z $sdk ]]; then
      echo "请设置 ANDROID_HOME，或用 AAPT2 指定 aapt2 的路径。" >&2
      exit 2
    fi
    aapt2=$(ls -d "$sdk"/build-tools/*/aapt2 2>/dev/null | sort -V | tail -n 1 || true)
    if [[ -z $aapt2 ]]; then
      echo "$sdk/build-tools 下没有 aapt2。" >&2
      exit 2
    fi
  fi
  if ! tree=$("$aapt2" dump xmltree --file AndroidManifest.xml "$apk"); then
    echo "aapt2 无法读取 $apk 的 AndroidManifest.xml。" >&2
    exit 2
  fi
  if ! awk '
    /^ *E: application / { in_app = 1; next }
    in_app && /^ *E: / { in_app = 0 }
    in_app && /^ *A: / && /:extractNativeLibs\(/ {
      if ($0 ~ /=true([[:space:]]|$)/ || $0 ~ /="true"/ || $0 ~ /\)0xffffffff([[:space:]]|$)/) ok = 1
    }
    END { exit(ok ? 0 : 1) }
  ' <<<"$tree"; then
    echo "APK 的 AndroidManifest.xml 缺少 android:extractNativeLibs=\"true\"（压缩 .so 需要开启，请检查 packaging.jniLibs.useLegacyPackaging）。" >&2
    exit 1
  fi
}

# 只有 arm64-v8a：32 位元與 x86 的手機裝得上就會一打開就閃退，不如裝不上。
# 同時核對所有 .so 皆為壓縮存放、classes.dex 維持未壓縮且 extractNativeLibs="true"。
verify_apk_packaging "$apk"
tool/check-apk-telemetry.sh "$apk" >&2
if [[ -n ${TAP_ANDROID_KEYSTORE:-} ]]; then
  verify_release_signature "$apk"
fi

case $out in /*) ;; *) out="$PWD/$out" ;; esac
cp "$apk" "$out"
echo "$out"
