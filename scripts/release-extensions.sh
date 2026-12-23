#!/usr/bin/env bash
# 把預設插件或主題裡執行時用得到的檔案複製進發佈包（scripts/package-release.sh 用）；開發用的說明、原始碼
# 與建置設定不帶。
# - 插件：plugin.json 與 dist/（esbuild 建好的程式、build.json 另外複製的樣式與字型，不含 source map）。執行內核
#   照 plugin.json 的 entry 提供 dist/ 裡的檔（server/src/plugins.rs）；package.json、build.json、tsconfig.json、
#   src/、data/ 只在建置時用（scripts/build-plugins.mjs、app/tool/zhtw.mjs），README.md 不讀。
# - 主題：theme.json、根目錄的 *.css、fonts/*.woff2、assets/ 的圖片，也就是執行內核提供的檔案
#   （server/src/themes.rs 的 allowed）；README.md、REQUEST.md 不帶。
# - 兩種都保留授權檔（LICENSE*、COPYING*、NOTICE*、THIRD_PARTY_LICENSES*、*-OFL.txt、*.LEGAL.txt），在哪一層都留（例如
#   data/ 裡編進 dist/ 的詞庫的授權與出處），插件的 src/ 除外。
# 複製完核對每個插件的 entry 都在：清單指到白名單以外的檔時中止，不出一個打不開的包。
# 用法：scripts/release-extensions.sh plugins|themes <來源資料夾，例如 plugins/default> <目的資料夾>
set -euo pipefail
[[ $# -eq 3 && ($1 == plugins || $1 == themes) ]] || {
  echo "usage: scripts/release-extensions.sh plugins|themes SOURCE_DIR DEST_DIR" >&2
  exit 2
}
kind=$1
src=${2%/}
dest=${3%/}
[[ -d $src ]] || {
  echo "release-extensions: no such directory: $src" >&2
  exit 1
}

# 授權與第三方聲明：名稱比對，不分大小寫。
license() {
  local name=${1##*/} hit=1
  shopt -s nocasematch
  case $name in
    LICENSE | LICENSE.* | LICENSE-* | LICENCE | LICENCE.* | COPYING | COPYING.* | NOTICE | NOTICE.* | NOTICES | NOTICES.* | \
      THIRD_PARTY_LICENSES | THIRD_PARTY_LICENSES.* | OFL.txt | *-OFL.txt | OFL-*.txt | *.LEGAL.txt) hit=0 ;;
  esac
  shopt -u nocasematch
  return $hit
}

# $1 是一個插件或主題資料夾底下的相對路徑（不含插件或主題自己的資料夾名稱）。
wanted() {
  local rest=$1
  # 原始碼整個不帶：lang-convert 的 src/zhtw/opencc/ 裡的授權檔與 data/opencc/ 的是同一份。
  [[ $kind == plugins && $rest == src/* ]] && return 1
  license "$rest" && return 0
  if [[ $kind == plugins ]]; then
    case $rest in
      plugin.json) return 0 ;;
      *.map) return 1 ;;
      dist/*) return 0 ;;
    esac
  else
    [[ $rest == theme.json ]] && return 0
    # 跟執行內核一樣：資料夾名稱照原樣比，副檔名不分大小寫（assets/x.PNG 也提供）。
    local folder= ext
    case $rest in
      */*/*) return 1 ;;
      */*) folder=${rest%%/*} ;;
    esac
    [[ $rest == *.* ]] || return 1
    ext=$(printf '%s' "${rest##*.}" | tr '[:upper:]' '[:lower:]')
    case $folder:$ext in
      :css | fonts:woff2 | assets:png | assets:webp | assets:jpg | assets:jpeg | assets:svg) return 0 ;;
    esac
  fi
  return 1
}

kept=0
skipped=0
mkdir -p "$dest"
while IFS= read -r -d '' path; do
  rel=${path#"$src"/}
  rest=${rel#*/}
  # 隱藏檔（.DS_Store 之類）與 node_modules 一律不帶；直接放在來源資料夾根目錄的檔不屬於任何插件或主題。
  if [[ $rel != */* || /$rel/ == */.* || /$rel/ == */node_modules/* ]] || ! wanted "$rest"; then
    skipped=$((skipped + 1))
    continue
  fi
  mkdir -p "$dest/${rel%/*}"
  cp -p "$path" "$dest/$rel"
  kept=$((kept + 1))
done < <(find "$src" -type f -print0)

if [[ $kind == plugins ]]; then
  for manifest in "$dest"/*/plugin.json; do
    [[ -f $manifest ]] || continue
    entry=$(sed -n 's/^[[:space:]]*"entry":[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)
    [[ -n $entry && -f ${manifest%/plugin.json}/$entry ]] || {
      echo "release-extensions: ${manifest#"$dest"/} points to ${entry:-no entry}, which is not in the bundle (build the plugins first, or put it under dist/)" >&2
      exit 1
    }
  done
fi
echo "release-extensions: $kind kept $kept files, left out $skipped development files" >&2
