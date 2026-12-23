#!/usr/bin/env bash
# 匿名下載一個已發佈版本的附件並核對，只讀不寫；不符時只回報失敗，不動已公開的 Release。
# 用法：scripts/public-release/check-published.sh <core|app> <版本> <執行內核格式，用戶端留空> [附件的資料夾]
# 有附件的資料夾時逐件比對內容；沒有時（重跑已發佈的標籤，不再建置）照一起發佈的 .sha256 核對。
# 環境變數：GITHUB_REPOSITORY；REPO_PRIVATE（私有倉庫為 true：不能匿名下載，略過）；DOWNLOAD_RETRIES 給測試縮短等待。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/files.sh"
fail() { echo "::error::$*" >&2; exit 1; }
[[ $# -ge 3 && ($1 == core || $1 == app) ]] || { echo "usage: check-published.sh core|app VERSION CORE_FORMAT [DIR]" >&2; exit 2; }
line=$1 version=$2 dist=${4:-}
tag=$line-$version
if [[ ${REPO_PRIVATE:-false} == true ]]; then
  echo "Private repository: skipping the anonymous download check of $tag"
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ $line == core ]]; then names=$(expected_core_files "$version" "$3"); else names=$(expected_app_files "$version"); fi
for name in $names; do
  # 剛發出時下載網址可能晚幾秒生效。
  curl -q -fsSL --retry "${DOWNLOAD_RETRIES:-5}" --retry-delay "${TAP_CODE_RETRY_DELAY:-3}" --retry-all-errors --connect-timeout 30 \
    -o "$work/$name" "${GITHUB_WEB_URL:-https://github.com}/${GITHUB_REPOSITORY:?}/releases/download/$tag/$name" ||
    fail "$tag 已公开，但无法匿名下载 $name"
  if [[ -n $dist ]]; then
    cmp -s "$work/$name" "$dist/$name" || fail "$tag 已公开，但 $name 与构建的文件不同"
    rm "$work/$name"
  fi
done
for file in "$work"/*.sha256; do
  [[ -f $file ]] || continue
  (cd "$work" && sha256sum --quiet --strict -c "${file##*/}") || fail "$tag 已公开，但校验码不符：${file##*/}"
done
echo "Verified anonymous downloads of $tag"
