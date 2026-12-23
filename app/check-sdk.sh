#!/usr/bin/env bash
# 三種建置共用的版本關卡：先核對 SDK，再下載套件或更動建置產物。可直接執行，也可由建置腳本載入。
# FLUTTER_BIN 可指定獨立安裝的 flutter；未指定時照 PATH，最後才用 Mac 的預設位置。
tap_check_flutter_sdk() {
  local sdk_dir sdk_info actual_flutter actual_dart candidate
  sdk_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  . "$sdk_dir/sdk-version.env"
  candidate=${FLUTTER_BIN:-flutter}
  TAP_FLUTTER_BIN=$(command -v "$candidate" 2>/dev/null || true)
  if [[ -z $TAP_FLUTTER_BIN && -z ${FLUTTER_BIN:-} && -x $HOME/development/flutter/bin/flutter ]]; then
    TAP_FLUTTER_BIN=$HOME/development/flutter/bin/flutter
  fi
  if [[ -z $TAP_FLUTTER_BIN ]]; then
    echo "找不到 Flutter ${TAP_FLUTTER_VERSION}（Dart ${TAP_DART_VERSION}）。请安装对应 SDK，或用 FLUTTER_BIN 指定 flutter 执行文件。" >&2
    return 1
  fi
  if ! sdk_info=$("$TAP_FLUTTER_BIN" --version --machine); then
    echo "无法读取 Flutter SDK 版本：${TAP_FLUTTER_BIN}" >&2
    return 1
  fi
  actual_flutter=$(printf '%s\n' "$sdk_info" | sed -n 's/^[[:space:]]*"frameworkVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  actual_dart=$(printf '%s\n' "$sdk_info" | sed -n 's/^[[:space:]]*"dartSdkVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  TAP_FLUTTER_ROOT=$(printf '%s\n' "$sdk_info" | sed -n 's/^[[:space:]]*"flutterRoot"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [[ $actual_flutter != "$TAP_FLUTTER_VERSION" || $actual_dart != "$TAP_DART_VERSION" ]]; then
    echo "SDK 版本不符：需要 Flutter ${TAP_FLUTTER_VERSION}、Dart ${TAP_DART_VERSION}；当前为 Flutter ${actual_flutter:-未知}、Dart ${actual_dart:-未知}。" >&2
    echo "请安装 app/sdk-version.env 指定的 SDK，或用 FLUTTER_BIN 指定对应的 flutter 执行文件。" >&2
    return 1
  fi
  if [[ -z $TAP_FLUTTER_ROOT ]]; then
    echo "无法读取 Flutter SDK 目录：${TAP_FLUTTER_BIN}" >&2
    return 1
  fi
  echo "Flutter ${actual_flutter} · Dart ${actual_dart} · ${TAP_FLUTTER_BIN}"
}

tap_check_flutter_sdk
