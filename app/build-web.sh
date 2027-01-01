#!/bin/bash
# 建 Flutter 網頁版：由執行內核在主監聽位址提供（docs/deployment.md）。
# 用法：app/build-web.sh [--fast] [輸出的資料夾]（預設 app/build/web）
#
# - 支援 WasmGC 的瀏覽器使用 Dart WebAssembly 與 Skwasm；其他瀏覽器由 Flutter 載入 JavaScript／CanvasKit 後備版。
# - 兩種渲染器都用頁面自己帶的（--no-web-resources-cdn），不向 Google 的 CDN 要。
# - 後備字型向後端要（web/flutter_bootstrap.js 的 fontFallbackBaseUrl）；後端只代下載 fonts.txt 列的，
#   清單從這一版 Flutter 的網頁引擎抄出來，換 Flutter 版本時跟著變。
# - --fast（僅供開發預覽）：跳過 tool/fonts/web_optimize.py 的預壓縮、字型抽離與內容雜湊，並寫入
#   build/web/.preview-only 標記；發佈與部署腳本遇到該標記會拒絕使用。
set -euo pipefail
cd "$(dirname "$0")"

fast=0
out=''
while [ $# -gt 0 ]; do
  case "$1" in
    --fast)
      fast=1
      ;;
    -*)
      echo "usage: app/build-web.sh [--fast] [OUT_DIR]" >&2
      exit 2
      ;;
    *)
      if [ -n "$out" ]; then
        echo "usage: app/build-web.sh [--fast] [OUT_DIR]" >&2
        exit 2
      fi
      out=$1
      ;;
  esac
  shift
done

. ./check-sdk.sh
app_root=$PWD
pubspec_ver=$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)
# 對外顯示版本（如 pre-0.0.1 或 0.1）；未設時退回 pubspec.yaml。
client_version=${TAP_CODE_CLIENT_VERSION:-$pubspec_ver}
if [ -n "${TAP_CODE_BUILD_NAME:-}" ]; then
  build_name=$TAP_CODE_BUILD_NAME
elif [[ $client_version =~ ^(pre|dev)-([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  build_name=${BASH_REMATCH[2]}
elif [[ $client_version =~ ^([0-9]+\.[0-9]+)$ ]]; then
  build_name="${BASH_REMATCH[1]}.0"
else
  build_name=$pubspec_ver
fi
# 網頁客戶端也使用 app/ 自己的建置號，不借用執行內核或整份發佈版本。同一個號碼編進頁面（TAP_CODE_CLIENT_BUILD）、寫進
# version.json 的 build_number：開著的頁面跟後端給的 version.json 比，不同就是部署了新版（lib/state/client_update.dart）。
number=${TAP_CODE_CLIENT_BUILD:-$(git rev-list --count --first-parent HEAD -- . 2>/dev/null || echo 0)}
repo=${TAP_CODE_REPO:-tapaixx/Tap-Code}
client_channel=${TAP_CODE_CLIENT_CHANNEL:-}
# 網頁只打包固定的 WOFF2；原生保留原本的字型與選擇，不暫改共用的 pubspec 或鎖定檔。
python3 tool/fonts/web_profile.py "$app_root" "$app_root/build/web-project"
cd "$app_root/build/web-project"
"$TAP_FLUTTER_BIN" pub get
cmp pubspec.lock "$app_root/pubspec.lock"
rm -rf "$app_root/build/web"
"$TAP_FLUTTER_BIN" build web --release --wasm --enable-wasm-deferred-loading --no-web-resources-cdn --output "$app_root/build/web" \
  --build-name="$build_name" --build-number="$number" \
  --dart-define=TAP_CODE_CLIENT_VERSION="$client_version" --dart-define=TAP_CODE_CLIENT_BUILD="$number" \
  --dart-define=TAP_CODE_CLIENT_CHANNEL="$client_channel" --dart-define=TAP_CODE_REPO="$repo"
cd "$app_root"
# 舊服務管理器已退役，確認輸出目錄不包含 /manage/ 靜態頁。
rm -rf build/web/manage
test ! -e build/web/manage

root=$TAP_FLUTTER_ROOT
data="$root/bin/cache/flutter_web_sdk/lib/ui/src/engine/font_fallback_data.dart"
grep -oE "[a-z0-9]+/v[0-9]+/[A-Za-z0-9_.-]+\.(woff2|ttf|otf)" "$data" | sort -u >build/web/fonts.txt
count=$(wc -l <build/web/fonts.txt)
if [ "$count" -lt 100 ]; then
  echo "The font list from $data looks wrong ($count entries)" >&2
  exit 1
fi
grep -q "fontFallbackBaseUrl" build/web/flutter_bootstrap.js
grep -q "\"build_number\":\"$number\"" build/web/version.json
# 只管推送與點通知的 service worker（web/sw.js）。
test -f build/web/sw.js
# 核對這一版 Flutter 的 flutter.js 渲染檔選擇條件未偏離 web_optimize.py 的預先載入判斷（升級 SDK 後不相符即中止建置）。
python3 tool/fonts/web_optimize.py --check-loader "$app_root/build/web"
if [ "$fast" -eq 1 ]; then
  # 預覽快速模式：跳過 web_optimize.py 的預壓縮（Brotli／Gzip）、字型抽離與內容雜湊，
  # 僅替換 flutter_bootstrap.js 內的啟動佔位符並寫入 .preview-only 防誤發佈標記。
  python3 - "$app_root/build/web/flutter_bootstrap.js" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding='utf-8')
text = text.replace('__TAP_WASM_MODULE_MAP__', '{}')
text = text.replace('__TAP_CANVASKIT_BASE_URL__', 'canvaskit/')
p.write_text(text, encoding='utf-8')
PY
  ! grep -qE '__TAP_WASM_MODULE_MAP__|__TAP_CANVASKIT_BASE_URL__' build/web/flutter_bootstrap.js
  test -f build/web/main.dart.wasm
  test -f build/web/main.dart.mjs
  test -f build/web/main.dart.js
  test -n "$(find build/web/canvaskit -name 'canvaskit.wasm' -print -quit)"
  test -n "$(find build/web/canvaskit -name 'skwasm.wasm' -print -quit)"
  test -n "$(find build/web/canvaskit -name 'skwasm_heavy.wasm' -print -quit)"
  printf 'preview-only (--fast): do not package or deploy\n' >build/web/.preview-only
else
  # 網頁建置後優化：抽離 20 個 KaTeX 公式字型為按需載入、為固定字型與 canvaskit/ 加入內容雜湊以啟用 immutable 快取、
  # 移除除錯符號檔，並對大檔同時預壓縮 Brotli-11（.br）與 Gzip-9（.gz）。
  python3 tool/fonts/web_optimize.py "$app_root/build/web"
  grep -q "canvaskit/[0-9a-f]\{8\}/" build/web/flutter_bootstrap.js
  test -f build/web/assets/math_fonts.json
  test -n "$(find build/web/canvaskit -name 'canvaskit.wasm' -print -quit)"
  test -n "$(find build/web/canvaskit -name 'skwasm.wasm' -print -quit)"
  test -n "$(find build/web/canvaskit -name 'skwasm_heavy.wasm' -print -quit)"
  test -n "$(find build/web -maxdepth 1 -name 'main.dart.*.wasm.br' -print -quit)"
  test -n "$(find build/web -maxdepth 1 -name 'main.dart.*.wasm.gz' -print -quit)"
  test -n "$(find build/web -maxdepth 1 -name 'main.dart.*.mjs.br' -print -quit)"
  test -n "$(find build/web -maxdepth 1 -name 'main.dart.*.mjs.gz' -print -quit)"
  test -n "$(find build/web -maxdepth 1 -name 'main.dart_module*.wasm.br' -print -quit)"
  test -f build/web/main.dart.js.br
  test -f build/web/main.dart.js.gz
  test ! -e build/web/.preview-only
fi

if [ -n "$out" ]; then
  rm -rf "$out"
  mkdir -p "$(dirname "$out")"
  cp -a build/web "$out"
fi
if [ "$fast" -eq 1 ]; then
  echo "Built the web app in fast preview mode ($count fallback fonts listed)"
else
  echo "Built the web app ($count fallback fonts listed)"
fi
