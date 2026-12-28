#!/usr/bin/env bash
# 簽章工作唯一執行的腳本：核對建置產物、簽名、再核對簽章，輸出可以直接發佈的附件。不建置、不下載、不連網路。
# 只有用戶端的附件要簽。用法：scripts/public-release/sign.sh <用戶端的建置產物> <輸出資料夾>
#   建置產物裡各平台一個資料夾，其中的 APK 是未簽名的 Tap-Code-<版本>-android-arm64-unsigned.apk。
# 環境變數：APP_VERSION；FILES_DIGEST（review.sh 列給核准的人看的那一份清單的雜湊，不符就不簽）；ANDROID_RELEASE_KEYSTORE_BASE64、ANDROID_RELEASE_KEYSTORE_PASSWORD、ANDROID_RELEASE_KEY_ALIAS
#   （PKCS#12）、CLIENT_UPDATE_SIGNING_KEY_BASE64；JAVA_HOME、ANDROID_HOME（apksigner）。
#   測試用自己的金鑰時，以 TAP_ANDROID_CERT_FILE、TAP_CLIENT_UPDATE_PUBKEYS 換掉憑證指紋與公鑰清單。
# 金鑰只解到權限 0700 的暫存資料夾，結束時刪除；密碼經環境變數交給 apksigner，不放進命令列。任何一項不符就不留下輸出。
# 簽好的檔案清單的雜湊（digest）寫進 GITHUB_OUTPUT，發佈時照它核對。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
. "$here/files.sh"
fail() { echo "::error::$*" >&2; exit 1; }
[[ $# -eq 2 ]] || { echo "usage: sign.sh BUILD_DIR OUT_DIR" >&2; exit 2; }
source=$1 out=$2
app_version=${APP_VERSION:?}

# 金鑰先收進一般變數，不留在環境裡給子程序。
keystore_base64=${ANDROID_RELEASE_KEYSTORE_BASE64:-}
keystore_password=${ANDROID_RELEASE_KEYSTORE_PASSWORD:-}
key_alias=${ANDROID_RELEASE_KEY_ALIAS:-}
update_key=${CLIENT_UPDATE_SIGNING_KEY_BASE64:-}
unset ANDROID_RELEASE_KEYSTORE_BASE64 ANDROID_RELEASE_KEYSTORE_PASSWORD ANDROID_RELEASE_KEY_ALIAS \
  CLIENT_UPDATE_SIGNING_KEY_BASE64

umask 077
keys=$(mktemp -d "${RUNNER_TEMP:-/var/tmp}/release-signing.XXXXXX")
done_ok=0
cleanup() {
  rm -rf "$keys"
  [[ $done_ok == 1 ]] || rm -rf "$out"
}
trap cleanup EXIT
rm -rf "$out"

missing=()
[[ -n $keystore_base64 ]] || missing+=(ANDROID_RELEASE_KEYSTORE_BASE64)
[[ -n $keystore_password ]] || missing+=(ANDROID_RELEASE_KEYSTORE_PASSWORD)
[[ -n $key_alias ]] || missing+=(ANDROID_RELEASE_KEY_ALIAS)
[[ -n $update_key ]] || missing+=(CLIENT_UPDATE_SIGNING_KEY_BASE64)
[[ ${#missing[@]} -eq 0 ]] || fail "release 环境缺少签名密钥：${missing[*]}"

apk=Tap-Code-$app_version-android-arm64
dmg=Tap-Code-$app_version-macos-unsigned.dmg
setup=Tap-Code-$app_version-windows-x64-setup.exe
build=$keys/build
mkdir "$build"
merge_files "$source" "$build" || fail "客户端的构建产物有重复的文件"
expected_unsigned_app_files "$app_version" | require_files "$build" "app" || fail "客户端的构建产物不完整"
[[ $(files_digest "$build") == "${FILES_DIGEST:-}" ]] || fail "待签名的文件与核准的清单不同，不会签名"
cp -R "$build" "$out"
rm "$out/$apk-unsigned.apk" "$out/$apk-unsigned.apk.sha256"

apksigner=$(find "${ANDROID_HOME:?}/build-tools" -mindepth 2 -maxdepth 2 -name apksigner | sort -V | tail -n 1)
[[ -x $apksigner && -x ${JAVA_HOME:?}/bin/java ]] || fail "找不到 apksigner 或 JDK"
zipalign="${apksigner%/*}/zipalign"
[[ -x $zipalign ]] || fail "找不到 zipalign（缺少 Android build-tools 对齐核对工具）"
# apksigner 的包裝腳本執行 PATH 裡的 java。
export PATH="$JAVA_HOME/bin:$PATH"
unsigned=$build/$apk-unsigned.apk
signed=$out/$apk.apk
if "$apksigner" verify --min-sdk-version 24 "$unsigned" >/dev/null 2>&1; then
  fail "待签名的 APK 已带有签名"
fi
printf '%s' "$keystore_base64" | tr -d ' \t\r\n' | base64 -d >"$keys/release.p12" 2>/dev/null ||
  fail "ANDROID_RELEASE_KEYSTORE_BASE64 不是有效的 base64"
# 簽章方式與 app/android/app/build.gradle.kts 相同：只簽 v2、v3。
if ! SIGNING_PASSWORD=$keystore_password "$apksigner" sign --ks "$keys/release.p12" --ks-type PKCS12 \
  --ks-key-alias "$key_alias" --ks-pass env:SIGNING_PASSWORD --key-pass env:SIGNING_PASSWORD \
  --min-sdk-version 24 --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true \
  --v4-signing-enabled false --alignment-preserved true --out "$signed" "$unsigned" >"$keys/apksigner.log" 2>&1; then
  # apksigner 的訊息可能帶著別名或路徑，只說結果。
  fail "APK 签名失败，请检查 release 环境的 Android 签名密钥、密码与别名"
fi
rm -f "$keys/release.p12"
unset keystore_base64 keystore_password key_alias

# 核對：只有 v2、v3，只有一位簽署者，憑證指紋等於倉庫裡釘選的那一把（規則與 app/build-apk.sh 相同）。
cert_file=${TAP_ANDROID_CERT_FILE:-$repo/app/android/release-cert.sha256}
expected=$({ grep -v -e '^#' -e '^[[:space:]]*$' "$cert_file" || true; } | tr -d ':[:space:]' | tr 'A-F' 'a-f')
[[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "$cert_file 里应只有一行 SHA-256 指纹"
report=$("$apksigner" verify --min-sdk-version 24 --verbose --print-certs "$signed") || fail "APK 的签名验证失败"
for line in \
  'Verified using v1 scheme (JAR signing): false' \
  'Verified using v2 scheme (APK Signature Scheme v2): true' \
  'Verified using v3 scheme (APK Signature Scheme v3): true' \
  'Number of signers: 1'; do
  grep -qxF "$line" <<<"$report" || fail "APK 的签名不符合要求，应为「${line}」"
done
actual=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' <<<"$report")
[[ $actual == "$expected" ]] || fail "APK 的签名证书不符：应为 ${expected}，实际为 ${actual:-（无）}"
"$zipalign" -c 4 "$signed" >/dev/null 2>&1 || fail "签名后的 APK 未通过 4 字节对齐核对"
# 簽名前後的壓縮檔內容要逐項相同，且包內 .so 維持壓縮存放、classes.dex 維持未壓縮存放。
python3 -I -B - "$unsigned" "$signed" <<'PY'
import re, sys, zipfile
def entries(path):
    with zipfile.ZipFile(path) as zf:
        return sorted((i.filename, i.CRC, i.file_size, i.compress_size, i.compress_type) for i in zf.infolist())
before = entries(sys.argv[1])
after = entries(sys.argv[2])
if before != after:
    sys.stderr.write("::error::签名后的 APK 内容与构建产物不同\n")
    raise SystemExit(1)
bad_so = [
    name
    for name, _, _, _, ctype in after
    if name.startswith("lib/") and name.endswith(".so") and ctype != zipfile.ZIP_DEFLATED
]
if bad_so:
    sys.stderr.write(f"::error::APK 里的 .so 程序文件必须为压缩存放：{', '.join(bad_so)}\n")
    raise SystemExit(1)
bad_dex = [
    name
    for name, _, _, _, ctype in after
    if re.fullmatch(r"classes\d*\.dex", name) and ctype != zipfile.ZIP_STORED
]
if bad_dex:
    sys.stderr.write(f"::error::APK 里的 classes.dex 应维持未压缩存放：{', '.join(bad_dex)}\n")
    raise SystemExit(1)
PY

CLIENT_UPDATE_SIGNING_KEY_BASE64=$update_key "$repo/scripts/sign-client-artifact.sh" --platform macos "$out/$dmg"
CLIENT_UPDATE_SIGNING_KEY_BASE64=$update_key "$repo/scripts/sign-client-artifact.sh" --platform windows "$out/$setup"
unset update_key
(cd "$out" && sha256sum "$apk.apk" >"$apk.apk.sha256")
expected_app_files "$app_version" | require_files "$out" "app" || fail "签名后的客户端附件不完整"

for file in "$out"/*.sha256; do
  (cd "$out" && sha256sum --quiet --strict -c "${file##*/}") || fail "校验码不符：${file##*/}"
done
chmod -R u=rwX,go=rX "$out"
echo "digest=$(files_digest "$out")" >>"${GITHUB_OUTPUT:-/dev/null}"
done_ok=1
echo "Signed and verified $app_version:"
ls -l "$out"
