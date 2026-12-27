#!/usr/bin/env bash
# 發佈前掃描，規則與放行的項目見 audit-env.sh。用法：scripts/public-release/audit.sh <安裝包或資料夾>...
# 環境變數：REPO_PRIVATE（私有倉庫為 true）。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/audit-env.sh"
exec "$here/../release-audit.sh" "$@"
