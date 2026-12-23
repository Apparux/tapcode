#!/usr/bin/env bash
# 發佈前掃描，另外擋提交者的信箱。用法：scripts/public-release/audit.sh <安裝包或資料夾>...
set -euo pipefail
scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RELEASE_AUDIT_EXTRA_DENY=$("$scripts/release-committers.sh")
export RELEASE_AUDIT_EXTRA_DENY
exec "$scripts/release-audit.sh" "$@"
