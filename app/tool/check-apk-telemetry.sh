#!/bin/bash
# 檢查 Android APK 合併後的 AndroidManifest.xml 沒有 Google datatransport（上傳到 firebaselogging）的回報元件。
# 用法：app/tool/check-apk-telemetry.sh [APK]（預設 app/build/app/outputs/flutter-apk/app-release.apk）
#
# - 掃 QR 碼的 ML Kit（mobile_scanner）帶著這些元件，android/app/src/main/AndroidManifest.xml 用 tools:node="remove"
#   拿掉。升級 ML Kit 或 mobile_scanner 後帶回新的元件（或改了名稱）時這裡失敗，列出元件，照著補進那份 manifest 的移除清單。
# - 比對的是 manifest 裡每個元素的屬性值（名稱、meta-data 的值…）：含 datatransport 或 firebaselogging（不分大小寫）就算。
# - 用 Android SDK 的 aapt2：AAPT2 指定路徑；沒有時用 ANDROID_HOME（或 ANDROID_SDK_ROOT）底下 build-tools 最新版的。
# - 結束碼：0 沒有回報元件；1 有；2 用法錯誤、找不到 APK 或 aapt2、aapt2 讀不了 manifest。
set -euo pipefail

usage() {
  echo "usage: app/tool/check-apk-telemetry.sh [APK]" >&2
  exit 2
}
[ $# -le 1 ] || usage
case "${1:-}" in
  -*) usage ;;
esac

app_dir=$(cd "$(dirname "$0")/.." && pwd)
apk=${1:-$app_dir/build/app/outputs/flutter-apk/app-release.apk}
if [ ! -f "$apk" ]; then
  echo "找不到 APK：$apk" >&2
  exit 2
fi

aapt2=${AAPT2:-}
if [ -z "$aapt2" ]; then
  sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
  if [ -z "$sdk" ]; then
    echo "请设置 ANDROID_HOME，或用 AAPT2 指定 aapt2 的路径。" >&2
    exit 2
  fi
  aapt2=$(ls -d "$sdk"/build-tools/*/aapt2 2>/dev/null | sort -V | tail -n 1 || true)
  if [ -z "$aapt2" ]; then
    echo "$sdk/build-tools 下没有 aapt2。" >&2
    exit 2
  fi
fi

if ! tree=$("$aapt2" dump xmltree --file AndroidManifest.xml "$apk"); then
  echo "aapt2 无法读取 $apk 的 AndroidManifest.xml。" >&2
  exit 2
fi
# 讀到的不是 manifest（輸出格式變了）時不能當成通過。
if ! grep -q '^ *E: application ' <<<"$tree"; then
  echo "aapt2 的输出里没有 application，无法检查：$apk" >&2
  exit 2
fi

# aapt2 的 xmltree：每個元素一行「E: <標籤> (line=…)」，底下的屬性一行一個「A: <命名空間>:<名稱>(<編號>)="<值>" (Raw: …)」。
# 屬性值含關鍵字的元素印成「<標籤> <android:name>」（沒有名稱時印那個值）。
found=$(awk '
  function flush() {
    if (hit) print "  " tag " " (name != "" ? name : matched)
    hit = 0
  }
  /^ *E: / { flush(); tag = $2; name = ""; matched = ""; next }
  /^ *A: / {
    value = ""
    if (match($0, /="[^"]*"/)) value = substr($0, RSTART + 2, RLENGTH - 3)
    if ($0 ~ /android:name\(/) name = value
    if (tolower(value) ~ /datatransport|firebaselogging/) {
      hit = 1
      if (matched == "") matched = value
    }
  }
  END { flush() }
' <<<"$tree")

if [ -n "$found" ]; then
  echo "APK 里有 Google datatransport 的上报组件（请在 android/app/src/main/AndroidManifest.xml 用 tools:node=\"remove\" 移除）：" >&2
  echo "$found" >&2
  echo "$apk" >&2
  exit 1
fi
echo "未发现上报组件：$apk"
