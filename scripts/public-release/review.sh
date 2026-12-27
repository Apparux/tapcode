#!/usr/bin/env bash
# 核對建置產物齊全，列出版本與雜湊給核准的人看（工作流的摘要頁）；演練到這裡為止。
# 用法：scripts/public-release/review.sh <建置產物的資料夾>；環境變數：CORE_VERSION、CORE_FORMAT、APP_VERSION
#（沒有建的那條線留空）、DRY_RUN、RELEASE_COMMIT、APP_BUILD、SERVER_VERSION、APP_MIN_CORE。
# 執行內核的產物在 <資料夾>/core，用戶端各平台的產物各在 <資料夾>/app 底下自己的資料夾。
# 把兩條線檔案清單的雜湊（core_digest、app_digest）寫進 GITHUB_OUTPUT，簽章與發佈照它確認拿到的是同一份。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/files.sh"
[[ $# -eq 1 ]] || { echo "usage: review.sh BUILD_DIR" >&2; exit 2; }
build=$1
fail() { echo "::error::$*" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
core_digest='' app_digest=''
if [[ -n ${CORE_VERSION:-} ]]; then
  expected_core_files "$CORE_VERSION" "${CORE_FORMAT:?}" | require_files "$build/core" core || fail "执行内核的构建产物不完整"
  core_digest=$(files_digest "$build/core")
fi
if [[ -n ${APP_VERSION:-} ]]; then
  merge_files "$build/app" "$work" || fail "客户端的构建产物有重复的文件"
  expected_unsigned_app_files "$APP_VERSION" | require_files "$work" app || fail "客户端的构建产物不完整"
  app_digest=$(files_digest "$work")
fi
while IFS= read -r file; do
  (cd "$(dirname "$file")" && sha256sum --quiet --strict -c "$(basename "$file")") || fail "校验码不符：$(basename "$file")"
done < <(find "$build" -name '*.sha256' | LC_ALL=C sort)
{
  if [[ ${DRY_RUN:-true} == false ]]; then
    echo "## 待发布的文件"
    echo
    if [[ -n ${APP_VERSION:-} ]]; then
      echo "客户端需要签名：核准 release 环境后才会签名并发布，拒绝核准不会创建 Release。"
    else
      echo "执行内核不需要签名，接着直接发布。"
    fi
  else
    echo "## 演练结果"
    echo
    echo "构建与扫描均已完成。演练不使用签名密钥，不创建标签或 Release，也不写入 main。"
  fi
  echo
  echo "- 来源提交：\`${RELEASE_COMMIT:?}\`"
  [[ -z ${CORE_VERSION:-} ]] || echo "- 执行内核：core-${CORE_VERSION}（内部版本 ${SERVER_VERSION:-}）"
  [[ -z ${APP_VERSION:-} ]] || echo "- 客户端：app-${APP_VERSION}（构建号 ${APP_BUILD:-}，需要执行内核 ${APP_MIN_CORE:-}）"
  [[ -z $core_digest ]] || echo "- 执行内核文件清单的 SHA-256：\`$core_digest\`"
  [[ -z $app_digest ]] || echo "- 客户端待签名文件清单的 SHA-256：\`$app_digest\`"
  echo
  echo "| 文件 | 大小 | SHA-256 |"
  echo "| --- | ---: | --- |"
  while IFS= read -r file; do
    echo "| $(basename "$file") | $(stat -c %s "$file") | \`$(sha256sum <"$file" | cut -d' ' -f1)\` |"
  done < <(find "$build" -type f ! -name '*.sha256' | LC_ALL=C sort)
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
printf 'core_digest=%s\napp_digest=%s\n' "$core_digest" "$app_digest" >>"${GITHUB_OUTPUT:-/dev/null}"
