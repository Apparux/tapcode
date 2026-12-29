#!/usr/bin/env bash
# 建 macOS 版（在 Mac 上跑，只有 Apple 晶片）：flutter build macos --release，把「Tap Code.app」與指向
# /Applications 的連結用 hdiutil 壓成 UDZO 格式的 DMG（打開後可拖進「应用程序」）。App 的名稱照
# macos/Runner/Configs/AppInfo.xcconfig 的 PRODUCT_NAME（跟舊托管服務的 Tap-Code.app 分開）；
# DMG 的檔名由呼叫的地方給，發佈流程用 Tap-Code-<ver>-macos-unsigned.dmg。
# Xcode 臨時簽名、未公證。直接發佈的 macOS 版需要以登入使用者的身分管理本機服務，因此不使用 App 沙盒。
# 用法：build-macos.sh <輸出的 .dmg>
# 對外版本號由 TAP_CODE_CLIENT_VERSION（pre-aa.bb.cc／aa.bb）決定，預設退回 pubspec.yaml；
# 建置號是 TAP_CODE_MACOS_BUILD（發佈流程給改過 app/ 的提交數）。
# Flutter 版本照 sdk-version.env，由 check-sdk.sh 核對；FLUTTER_BIN 可指定另一份 SDK。能用 macOS 的 bash 3.2 跑。
set -euo pipefail
caller_pwd=$PWD
cd "$(dirname "$0")"
[[ $# -eq 1 ]] || { echo "usage: build-macos.sh OUTPUT.dmg" >&2; exit 2; }
out=$1
if [[ -n ${TAP_CODE_WEB_BUNDLE_DIR:-} ]]; then
  case $TAP_CODE_WEB_BUNDLE_DIR in
    /*) ;;
    *) TAP_CODE_WEB_BUNDLE_DIR="$caller_pwd/$TAP_CODE_WEB_BUNDLE_DIR" ;;
  esac
  export TAP_CODE_WEB_BUNDLE_DIR
fi
# 發佈流程設 TAP_CODE_NEUTRAL_ROOT：複製到中性的路徑重跑這支，執行檔裡不留 runner 的家目錄與使用者名稱
# （見 scripts/release-neutral-build.sh）；沒設時照原地建置。
. ../scripts/release-neutral-build.sh macos "${0##*/}" "$out"
. ./check-sdk.sh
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
number=${TAP_CODE_MACOS_BUILD:-1}
repo=${TAP_CODE_REPO:-tapaixx/Tap-Code}
client_channel=${TAP_CODE_CLIENT_CHANNEL:-}
"$TAP_FLUTTER_BIN" pub get >/dev/null
# 依倉庫公鑰清單產生內嵌於主執行檔的 32 位元組 Ed25519 公鑰常數（受 codesign 封印，不含路徑或註解）。
# SDK 門檻測試（scripts/flutter-sdk-check.mjs）不複製 macos/ 目錄並於 flutter build 提前退出，僅於專案目錄存在時執行；
# 正式建置完成後於下方強制以 --check 複驗。
if [[ -d macos/Runner ]]; then
  ./macos/scripts/gen-update-pubkeys.sh
fi
# 只建 Apple 晶片（arm64）的版本（跟後端的 macOS 包一樣）。Flutter 的 release 預設是同時含 Intel 的通用版；
# FLUTTER_MACOS_ARM64_ONLY 是 Flutter 自己的開關（等同 flutter config --enable-macos-arm64-only），
# 用環境變數只對這次建置生效，不改 Mac 上 Flutter 的全域設定（發佈的 runner 與使用者共用同一份 Flutter）。
FLUTTER_MACOS_ARM64_ONLY=true "$TAP_FLUTTER_BIN" build macos --release --build-name "$build_name" --build-number "$number" \
  --dart-define=TAP_CODE_CLIENT_VERSION="$client_version" --dart-define=TAP_CODE_CLIENT_BUILD="$number" \
  --dart-define=TAP_CODE_CLIENT_CHANNEL="$client_channel" --dart-define=TAP_CODE_REPO="$repo"
# 檔名有空白（「Tap Code.app」）：路徑一律加引號。改名之前建的舊 .app 可能還留在同一個資料夾，
# 照名稱找、不用萬用字元。
product=$(sed -n 's/^PRODUCT_NAME *= *//p' macos/Runner/Configs/AppInfo.xcconfig)
[[ -n $product ]] || { echo "macos/Runner/Configs/AppInfo.xcconfig 裡沒有 PRODUCT_NAME" >&2; exit 1; }
app="build/macos/Build/Products/Release/$product.app"
[[ -d $app ]] || { echo "找不到 $app" >&2; exit 1; }
# 安裝程式隨用戶端發佈，不依賴服務在線，也不用從網路下載一支未經此包簽名的腳本。
sed "s|^REPO=\${TAP_CODE_REPO:-[^}]*}|REPO=\${TAP_CODE_REPO:-$repo}|" ../scripts/install.sh >"$app/Contents/Resources/install-local-service.sh"
chmod 0644 "$app/Contents/Resources/install-local-service.sh"
# 舊版部署沒有遷移命令，必須帶已簽名的工具；後端執行檔與舊托管 App 都不能隨客戶端發佈。
[[ -f $app/Contents/Resources/tap-code.sh ]] || { echo "缺少本機服務部署工具" >&2; exit 1; }
# 建置獨立的退出後原子替換小程序至 Contents/Helpers/tap-code-updater（在中性路徑內建置並簽名）。
./macos/scripts/gen-update-pubkeys.sh --check
./macos/UpdaterHelper/build.sh "$app/Contents/Helpers/tap-code-updater"
[[ -x $app/Contents/Helpers/tap-code-updater ]] || { echo "缺少自更新助手程式" >&2; exit 1; }
if [[ -n $(find "$app" \( -name tap-code-server -o -name 'Tap-Code.app' \) -print -quit) ]]; then
  echo "客戶端不可包含後端或舊托管 App" >&2
  exit 1
fi
if [[ ${TAP_CODE_REQUIRE_WEB_BUNDLE:-0} == 1 && -z ${TAP_CODE_WEB_BUNDLE_DIR:-} ]]; then
  echo "缺少 TAP_CODE_WEB_BUNDLE_DIR（发布构建要求内嵌 web-bundle）" >&2
  exit 1
fi
if [[ -n ${TAP_CODE_WEB_BUNDLE_DIR:-} ]]; then
  [[ -d $TAP_CODE_WEB_BUNDLE_DIR ]] || { echo "找不到网页资源目录：${TAP_CODE_WEB_BUNDLE_DIR}" >&2; exit 1; }
  [[ -f $TAP_CODE_WEB_BUNDLE_DIR/app-web/index.html && -f $TAP_CODE_WEB_BUNDLE_DIR/app-web/flutter_bootstrap.js ]] || {
    echo "网页资源目录缺少 app-web/index.html 或 app-web/flutter_bootstrap.js：${TAP_CODE_WEB_BUNDLE_DIR}" >&2
    exit 1
  }
  [[ ! -e $TAP_CODE_WEB_BUNDLE_DIR/app-web/.preview-only ]] || {
    echo "网页资源目录带有 --fast 预览标记（.preview-only），禁止打包发布" >&2
    exit 1
  }
  rm -rf "$app/Contents/Resources/web-bundle"
  mkdir -p "$app/Contents/Resources/web-bundle"
  cp -R "$TAP_CODE_WEB_BUNDLE_DIR/." "$app/Contents/Resources/web-bundle/"
  rm -rf "$app/Contents/Resources/web-bundle/app-web/manage"
  find "$app/Contents/Resources/web-bundle" \( -name '._*' -o -name '.DS_Store' \) -exec rm -f {} +
  [[ -f $app/Contents/Resources/web-bundle/app-web/index.html && -f $app/Contents/Resources/web-bundle/app-web/flutter_bootstrap.js ]] || {
    echo "内嵌 Contents/Resources/web-bundle 不完整" >&2
    exit 1
  }
  # 用戶端附帶的網頁版只留原檔：任何版本的本機執行內核都能提供，也不重複佔 DMG 與安裝後的空間。
  node ../scripts/web-bundle.mjs unpack "$app/Contents/Resources/web-bundle"
elif [[ -f build/web/index.html && -f build/web/flutter_bootstrap.js && ! -e build/web/.preview-only ]]; then
  rm -rf "$app/Contents/Resources/web-bundle"
  mkdir -p "$app/Contents/Resources/web-bundle"
  cp -R build/web "$app/Contents/Resources/web-bundle/app-web"
  rm -rf "$app/Contents/Resources/web-bundle/app-web/manage"
  if [[ -f ../bridge/dist/tap-bridge.js && -f ../bridge/dist/tap-bridge-early.js ]]; then
    mkdir -p "$app/Contents/Resources/web-bundle/bridge"
    install -m 0644 ../bridge/dist/tap-bridge.js ../bridge/dist/tap-bridge-early.js "$app/Contents/Resources/web-bundle/bridge/"
  fi
  if [[ -d ../plugins/default ]]; then
    mkdir -p "$app/Contents/Resources/web-bundle/plugins"
    ../scripts/release-extensions.sh plugins ../plugins/default "$app/Contents/Resources/web-bundle/plugins/default" 2>/dev/null || true
  fi
  if [[ -d ../themes/default ]]; then
    mkdir -p "$app/Contents/Resources/web-bundle/themes"
    ../scripts/release-extensions.sh themes ../themes/default "$app/Contents/Resources/web-bundle/themes/default" 2>/dev/null || true
  fi
  find "$app/Contents/Resources/web-bundle" \( -name '._*' -o -name '.DS_Store' \) -exec rm -f {} +
  node ../scripts/web-bundle.mjs unpack "$app/Contents/Resources/web-bundle"
fi
codesign --force --sign - --entitlements macos/Runner/Release.entitlements "$app"
# 簽名要完整（框架、資源都在封印裡），從 DMG 拖進「应用程序」後才打得開。
codesign --verify --deep --strict "$app"
# 確認裡面的執行檔與框架都只有 arm64：Flutter 換了開關的名稱或行為時，在這裡失敗，不會悄悄發出通用版。執行檔的名稱
# 照 Info.plist（AppInfo.xcconfig 的 EXECUTABLE_NAME）。
executable=$("${TAP_PLIST_BUDDY:-/usr/libexec/PlistBuddy}" -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
for binary in "$app/Contents/MacOS/$executable" "$app/Contents/Helpers/tap-code-updater" \
  "$app/Contents/Frameworks/App.framework/App" \
  "$app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS"; do
  archs=$(lipo -archs "$binary")
  [[ $archs == arm64 ]] || { echo "$binary 的架構是「${archs}」，應該只有 arm64" >&2; exit 1; }
done
case $out in /*) ;; *) out="$PWD/$out" ;; esac
mkdir -p "$(dirname "$out")"
rm -f "$out"

dmg_work=$(mktemp -d)
mount_dir=""
cleanup_dmg() {
  if [[ -n $mount_dir && -d $mount_dir ]]; then
    ./unregister-app.sh "$mount_dir/$product.app" >/dev/null 2>&1 || true
    hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || hdiutil detach "$mount_dir" -force -quiet >/dev/null 2>&1 || true
  fi
  rm -rf "$dmg_work"
}
trap cleanup_dmg EXIT

dmg_stage="$dmg_work/stage"
mkdir -p "$dmg_stage"
# 不帶延伸屬性、資源分支與 ACL：避免產生 ._ 開頭的 AppleDouble；保留 bundle 結構、簽名與符號連結。
ditto --norsrc --noextattr --noacl "$app" "$dmg_stage/$product.app"
find "$dmg_stage" \( -name '._*' -o -name '.DS_Store' \) -exec rm -f {} +
ln -s /Applications "$dmg_stage/Applications"

tmp_dmg="$dmg_work/Tap-Code.dmg"
hdiutil create -volname "Tap Code" -srcfolder "$dmg_stage" -ov -format UDZO -fs HFS+ "$tmp_dmg" >/dev/null
mv "$tmp_dmg" "$out"

# 驗證 DMG 能掛載、內容與符號連結正確、裡面的 App 簽名完整，最後卸載。
mount_dir="$dmg_work/mount"
mkdir -p "$mount_dir"
hdiutil attach -nobrowse -readonly -mountpoint "$mount_dir" "$out" >/dev/null
[[ -d "$mount_dir/$product.app" ]] || { echo "掛載 DMG 後找不到 ${product}.app" >&2; exit 1; }
[[ -L "$mount_dir/Applications" ]] || { echo "掛載 DMG 後缺少 Applications 符號連結" >&2; exit 1; }
apps_target=$(readlink "$mount_dir/Applications")
[[ $apps_target == /Applications ]] || { echo "DMG 的 Applications 符號連結指向「${apps_target}」，應為 /Applications" >&2; exit 1; }
if [[ -n $(find "$mount_dir/$product.app" \( -name '._*' -o -name '.DS_Store' \) -print -quit) ]]; then
  echo "$out 帶著 ._ 或 .DS_Store 檔" >&2
  exit 1
fi
links=$(find "$app" -type l | wc -l | tr -d ' ')
dmg_links=$(find "$mount_dir/$product.app" -type l | wc -l | tr -d ' ')
[[ $dmg_links == "$links" ]] || { echo "DMG 裡 App 的符號連結有 ${dmg_links} 個，原本 App 裡有 ${links} 個" >&2; exit 1; }
codesign --verify --deep --strict "$mount_dir/$product.app"
# 取消掛載點內 App 可能的系統登記，再卸載。
./unregister-app.sh "$mount_dir/$product.app" >/dev/null 2>&1 || true
hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || hdiutil detach "$mount_dir" -force -quiet >/dev/null 2>&1
mount_dir=""

# 壓好之後取消系統對建置資料夾裡這一份的登記：不然點 tapcode:// 時可能打開它，而不是裝好的客户端（見 unregister-app.sh）。
./unregister-app.sh "$app"
echo "$out"
