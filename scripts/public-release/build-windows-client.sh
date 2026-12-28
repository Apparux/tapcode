#!/usr/bin/env bash
# 建 Windows 用戶端：便攜版壓縮檔與安裝程式，都掃描過；安裝程式另實際靜默安裝，逐檔核對內容後卸載。
# 用法（Git Bash，在 windows-2025）：scripts/public-release/build-windows-client.sh <網頁包解開的 tap-code-web> <輸出資料夾>
# 環境變數：TAP_CODE_REPO（空的時候用跟其他平台相同的預設值）、TAP_CODE_CLIENT_VERSION、TAP_CODE_BUILD_NAME、TAP_CODE_WINDOWS_BUILD、RUNNER_TEMP。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
[[ $# -eq 2 ]] || { echo "usage: build-windows-client.sh WEB_DIR OUT_DIR" >&2; exit 2; }
web=$(cygpath -u "$1") out=$(cygpath -u "$2")
: "${TAP_CODE_CLIENT_VERSION:?}" "${TAP_CODE_BUILD_NAME:?}" "${TAP_CODE_WINDOWS_BUILD:?}"
tmp=$(cygpath -u "${RUNNER_TEMP:?}")
test -f "$web/app-web/index.html"
test -f "$web/app-web/flutter_bootstrap.js"
repo=${TAP_CODE_REPO:-$(sed -n 's/^repo=${TAP_CODE_REPO:-\(.*\)}$/\1/p' app/build-web.sh)}
[[ $repo == */* ]] || { echo "build-windows-client: app/build-web.sh has no default repository" >&2; exit 1; }
bash app/check-sdk.sh
iscc=$(bash app/windows/installer/inno.sh fetch "$tmp/inno" | tail -n 1)

# 在中性的路徑建置，執行檔裡不留 runner 的工作目錄。
stage=/c/tap-code-build/windows
rm -rf "$stage"
mkdir -p "$stage" "$out"
git archive HEAD app scripts | tar -xf - -C "$stage"
(
  cd "$stage/app"
  flutter pub get
  flutter build windows --release --build-name "$TAP_CODE_BUILD_NAME" --build-number "$TAP_CODE_WINDOWS_BUILD" \
    --dart-define=TAP_CODE_CLIENT_VERSION="$TAP_CODE_CLIENT_VERSION" \
    --dart-define=TAP_CODE_CLIENT_BUILD="$TAP_CODE_WINDOWS_BUILD" \
    --dart-define=TAP_CODE_REPO="$repo"
)
release="$stage/app/build/windows/x64/runner/Release"
rm -rf "$release/data/web-bundle"
cp -R "$web" "$release/data/web-bundle"
# 用戶端附帶的網頁版只留原檔：任何版本的本機執行內核都能提供，也不重複佔安裝檔與安裝後的空間。
node scripts/web-bundle.mjs unpack "$release/data/web-bundle"
test -f "$release/data/web-bundle/app-web/index.html"
"$here/audit.sh" "$release"

zip_name="Tap-Code-$TAP_CODE_CLIENT_VERSION-windows-x64-unsigned.zip"
python3 -I -B - "$(cygpath -w "$release")" "$(cygpath -w "$out/$zip_name")" <<'PY'
import os, sys, zipfile
source, output = sys.argv[1:]
with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
    for folder, dirs, files in os.walk(source):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(folder, name)
            zf.write(path, os.path.relpath(path, source).replace('\\', '/'))
PY

setup_name="Tap-Code-$TAP_CODE_CLIENT_VERSION-windows-x64-setup.exe"
bash app/windows/installer/inno.sh build --iscc "$iscc" --source "$release" --version "$TAP_CODE_CLIENT_VERSION" \
  --build-name "$TAP_CODE_BUILD_NAME" --build "$TAP_CODE_WINDOWS_BUILD" --output "$out/$setup_name"
bash app/windows/installer/inno.sh verify --setup "$out/$setup_name" --source "$release" --work "$tmp/setup-verify"
# 掃描只接受壓縮檔或資料夾：輸出資料夾裡就是壓縮檔與安裝程式。
"$here/audit.sh" "$out"
(cd "$out" && for name in "$zip_name" "$setup_name"; do sha256sum "$name" | sed 's/ \*/  /' >"$name.sha256"; done)
rm -rf "$stage" "$tmp/setup-verify" "$tmp/inno"
