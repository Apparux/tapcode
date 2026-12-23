#!/bin/bash
# 整套 Flutter 測試合成幾個入口、只編譯一次（做法與參數見 tool/test_all.dart）。用法：
#   cd app && ./tool/test_all.sh
# 失敗的「檔案路徑 :: 測試名稱」寫在 build/test_all/failures.txt；照舊逐檔跑（對照用）加 --per-file。
set -eu
cd "$(dirname "$0")/.."
# 非互動的 ssh 不讀 profile，補上常見的 /opt/flutter 路徑。
if [ -d /opt/flutter/bin ]; then PATH=/opt/flutter/bin:$PATH; fi
exec dart tool/test_all.dart "$@"
