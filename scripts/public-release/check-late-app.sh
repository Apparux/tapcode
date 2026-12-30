#!/usr/bin/env bash
# 只發執行內核並已公開之後的最後一步唯讀複檢：
# 涵蓋「寫入前檢查通過之後、執行內核公開完成之前」這段短暫時間內才在同一提交補推 app-* 標籤的情況。
# 放在公開文件同步與快取清理之後執行，不影響它們；發現尚未公開且可發出的 app-* 時讓本次運行失敗並提示重新執行該 app-* 運行；
# 查詢本身失敗時發出提醒（因為執行內核與公開文件皆已完成，不可靜默當作沒有）。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
fail() { echo "::error::$*" >&2; exit 1; }
. "$here/state.sh"
: "${CHANNEL:?}" "${RELEASE_COMMIT:?}" "${CORE_VERSION:?}"

late_app=''
rc=0
late_app=$(find_unplanned_app "$CHANNEL" "$RELEASE_COMMIT") || rc=$?
if [[ $rc -eq 0 && -n $late_app ]]; then
  {
    echo
    echo "> [!CAUTION]"
    echo "> 执行内核 \`core-$CORE_VERSION\` 已公开，但同一提交上后推送了 \`$late_app\` 且尚未发布：请重新执行 \`$late_app\` 的运行。"
  } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  fail "执行内核 core-$CORE_VERSION 已公开，请重新执行 $late_app 的运行"
elif [[ $rc -ne 1 ]]; then
  message="无法检查同一提交上是否有后推送的客户端标签，请到 Actions 与 Releases 页面确认客户端是否已发布"
  {
    echo
    echo "> [!WARNING]"
    echo "> ${message}。"
  } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "::warning::$message" >&2
fi
