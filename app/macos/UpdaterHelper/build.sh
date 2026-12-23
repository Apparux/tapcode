#!/usr/bin/env bash
# 編譯獨立的 macOS 自更新小程序（Contents/Helpers/tap-code-updater）：
# 只建 arm64（macOS 12.0+）、零第三方依賴、臨時簽名。
# 在中性路徑內以相對檔名編譯並移除除錯路徑，避免執行檔殘留建置者路徑而觸發發佈審計。
# 相容 macOS 內建 bash 3.2。
# 用法：build.sh <輸出執行檔路徑>
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: build.sh OUTPUT_BINARY" >&2; exit 2; }
out=$1
case $out in /*) ;; *) out="$PWD/$out" ;; esac

script_dir=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$(dirname "$out")"

(
  cd "$script_dir"
  xcrun swiftc \
    -O \
    -target arm64-apple-macos12.0 \
    -o "$out" \
    main.swift
)

chmod 0755 "$out"
# 移除本地符號表中的路徑殘留（保留動態符號），確保 release-audit.sh 為 0 問題。
strip -x "$out" 2>/dev/null || true
codesign --force --sign - "$out"
codesign --verify --strict "$out"
archs=$(lipo -archs "$out")
[[ $archs == arm64 ]] || { echo "$out 的架構是「${archs}」，應該只有 arm64" >&2; exit 1; }
