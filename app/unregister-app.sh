#!/usr/bin/env bash
# 取消系統（LaunchServices）對建置資料夾裡的 App 的登記。App 在 Info.plist 登記 tapcode://（點通知打開會話）；
# Xcode 建好 App 時會把它登記成能打開這種網址的 App。發佈建置完成後，macOS 版的
# 「Tap Code.app」與 IPA 的 xcarchive 裡的 Runner.app 仍會留在登記表，點 tapcode:// 時系統可能誤開建置目錄裡的那一份，
# 而非已安裝的客户端。build-macos.sh、build-ipa.sh 打包完呼叫這支。
# 只取消登記，不刪檔案（之後的步驟可能還要用）。找不到 lsregister（不在 macOS 上）、找不到 App 或取消失敗時記一行，
# 仍以 0 結束，不擋發佈。
# 用法：unregister-app.sh <App>…；TAP_LSREGISTER 可換掉 lsregister（測試用）。能用 macOS 的 bash 3.2 跑。
set -uo pipefail
lsregister=${TAP_LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}
if [[ ! -x $lsregister ]]; then
  echo "找不到 lsregister（${lsregister}），不取消 App 的登記" >&2
  exit 0
fi
for app in "$@"; do
  if [[ ! -d $app ]]; then
    echo "找不到 ${app}，不取消登記" >&2
  elif "$lsregister" -u "$app"; then
    echo "已取消系統對 $app 的登記"
  else
    echo "取消系統對 $app 的登記失敗（不影響發佈）" >&2
  fi
done
exit 0
