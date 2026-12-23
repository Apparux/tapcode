#!/usr/bin/env bash
# 印出發佈前掃描要另外擋的字樣（RELEASE_AUDIT_EXTRA_DENY 的格式，一行一項）：已設的 RELEASE_AUDIT_EXTRA_DENY，
# 接著這個提交的作者與提交者信箱，去掉重複的。執行檔與網頁裡出現提交者的信箱，多半是建置時帶進去的個人資訊；
# 掃描對執行檔裡的信箱只擋個人信箱服務商的網域與這裡列的字樣。
# - GitHub 代為提交時的官方服務信箱（GitHub noreply 與 [bot] noreply）不是個人的，不列。
# - 不列 runner 的使用者名稱：/Users/<名稱> 已有通用規則，短字樣容易誤中。
# 用法（在要掃描的那份倉庫裡執行；分兩行，這支失敗時才會中止）：
#   RELEASE_AUDIT_EXTRA_DENY=$(scripts/release-committers.sh [提交，預設 HEAD])
#   export RELEASE_AUDIT_EXTRA_DENY
# 能用 macOS 的 bash 3.2 跑。
set -euo pipefail
rev=${1:-HEAD}
if [[ -n ${TAP_CODE_RELEASE_SRC:-} ]]; then
  repo_src=$TAP_CODE_RELEASE_SRC
  if command -v cygpath >/dev/null 2>&1; then
    case $repo_src in
      [A-Za-z]:/* | [A-Za-z]:\\*) repo_src=$(cygpath -u "$repo_src") ;;
    esac
  fi
  emails=$(git -C "$repo_src" log -1 --format='%ae%n%ce' "$rev")
else
  emails=$(git log -1 --format='%ae%n%ce' "$rev")
fi
{
  printf '%s\n' "${RELEASE_AUDIT_EXTRA_DENY:-}"
  printf '%s\n' "$emails" | grep -viE '^(noreply@github\.com|[^@]*\[bot\]@users\.noreply\.github\.com)$' || true
} | awk 'NF && !seen[$0]++'
