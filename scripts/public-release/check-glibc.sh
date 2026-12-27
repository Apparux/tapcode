#!/usr/bin/env bash
# 確認 Linux 執行檔能在較舊的系統上執行：需要的 GLIBC 版本不可超過上限。
# 用法：scripts/public-release/check-glibc.sh <執行檔> <上限，例如 2.39>
set -euo pipefail
[[ $# -eq 2 && $2 =~ ^[0-9]+\.[0-9]+$ ]] || { echo "usage: check-glibc.sh BINARY MAX_VERSION" >&2; exit 2; }
symbols=$(objdump -T "$1") || { echo "::error::无法读取 $1 的动态符号" >&2; exit 1; }
needed=$(grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' <<<"$symbols" | sed 's/^GLIBC_//' | sort -Vu | tail -n 1 || true)
[[ -n $needed ]] || { echo "::error::$1 没有 GLIBC 版本符号，无法确认能在哪些系统上运行" >&2; exit 1; }
[[ $(printf '%s\n' "$needed" "$2" | sort -V | tail -n 1) == "$2" ]] || {
  echo "::error::$1 需要 GLIBC ${needed}，超过上限 $2：请在较旧的系统上构建" >&2
  exit 1
}
echo "$1 needs GLIBC $needed (limit $2)"
