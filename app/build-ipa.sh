#!/usr/bin/env bash
# 建未簽名的 iOS IPA（在 Mac 上跑）：flutter build ipa --no-codesign 建出 .xcarchive，再把裡面的 Runner.app
# 包成 Payload/ 的 zip。未簽名的 IPA 不能直接安裝，使用者用自己的憑證重新簽名。
# 用法：build-ipa.sh <輸出的 .ipa>
# 版本號是 pubspec.yaml 的 version（+ 前面那一段），建置號是 TAP_CODE_IOS_BUILD（發佈流程給改過 app/ 的提交數）。
# Flutter 版本照 sdk-version.env，由 check-sdk.sh 核對；FLUTTER_BIN 可指定另一份 SDK。能用 macOS 的 bash 3.2 跑。
set -euo pipefail
cd "$(dirname "$0")"
[[ $# -eq 1 ]] || { echo "usage: build-ipa.sh OUTPUT.ipa" >&2; exit 2; }
out=$1
# 發佈流程設 TAP_CODE_NEUTRAL_ROOT：複製到中性的路徑重跑這支，執行檔裡不留 runner 的家目錄與使用者名稱
# （見 scripts/release-neutral-build.sh）；沒設時照原地建置。
. ../scripts/release-neutral-build.sh ios "${0##*/}" "$out"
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
number=${TAP_CODE_IOS_BUILD:-1}
repo=${TAP_CODE_REPO:-tapaixx/Tap-Code}
client_channel=${TAP_CODE_CLIENT_CHANNEL:-}
"$TAP_FLUTTER_BIN" pub get >/dev/null
"$TAP_FLUTTER_BIN" build ipa --release --no-codesign --build-name "$build_name" --build-number "$number" \
  --dart-define=TAP_CODE_CLIENT_VERSION="$client_version" --dart-define=TAP_CODE_CLIENT_BUILD="$number" \
  --dart-define=TAP_CODE_CLIENT_CHANNEL="$client_channel" --dart-define=TAP_CODE_REPO="$repo"
app=build/ios/archive/Runner.xcarchive/Products/Applications/Runner.app
[[ -d $app ]] || { echo "找不到 $app" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Payload"
cp -R "$app" "$work/Payload/"
case $out in /*) ;; *) out="$PWD/$out" ;; esac
rm -f "$out"
(cd "$work" && zip -qry "$out" Payload)
# 包好之後取消系統對 xcarchive 裡這一份的登記：不然在 Mac 上點 tapcode:// 時可能打開它（見 unregister-app.sh）。
./unregister-app.sh "$app"
echo "$out"
