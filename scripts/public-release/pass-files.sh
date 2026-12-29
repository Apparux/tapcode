#!/usr/bin/env bash
# 私有倉庫的發佈工作之間傳遞檔案：打包成工作目錄裡的 .pass-files/<名稱>/，由 Actions 快取帶到下一個工作，核對後解開。
# 由 .github/actions/pass-files 與 take-files 呼叫；公開倉庫用 artifact，不經過這裡。
# 用法：scripts/public-release/pass-files.sh prepare <名稱> | pack <名稱> <檔案或資料夾> | unpack <名稱> <目的地> | clean <名稱>
#   資料夾傳的是裡面的內容，檔案傳的是檔案本身（與 upload-artifact 相同）。
# 環境變數：RUNNER_TEMP、GITHUB_PATH。Linux（機器與容器）、macOS、Windows（Git Bash）都要能執行。
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
usage() { echo "usage: pass-files.sh prepare|clean NAME | pack NAME PATH | unpack NAME DIR" >&2; exit 2; }
[[ $# -ge 2 && $2 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || usage
command=$1 name=$2 box=$PWD/.pass-files/$2
windows=0
[[ $(uname -s) != MINGW* && $(uname -s) != MSYS* ]] || windows=1
# macOS 的 tar 會替帶有延伸屬性的檔案多放一個 ._ 開頭的檔案。
export COPYFILE_DISABLE=1

local_path() { if [[ $windows == 1 ]]; then cygpath -u "$1"; else printf '%s\n' "$1"; fi; }
checksum() {
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi <"$1" | cut -d' ' -f1
}

# 快取的識別碼包含壓縮方式：機器上有 zstd 就用它，沒有（容器裡）就用 gzip，兩邊不同便互相找不到。放一個不回報版本的
# zstd 在 PATH 最前面，每台機器都用 gzip。
same_compression() {
  local bin
  bin=$(local_path "${RUNNER_TEMP:?}")/pass-files-bin
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 0\n' >"$bin/zstd"
  chmod +x "$bin/zstd"
  if [[ $windows == 1 ]]; then
    printf '@exit /b 0\r\n' >"$bin/zstd.cmd"
    bin=$(cygpath -w "$bin")
  fi
  printf '%s\n' "$bin" >>"${GITHUB_PATH:?}"
}

case $command in
  prepare)
    [[ $# -eq 2 ]] || usage
    rm -rf "$box"
    same_compression
    ;;
  pack)
    [[ $# -eq 3 ]] || usage
    source=$(local_path "$3")
    rm -rf "$box"
    mkdir -p "$box"
    if [[ -d $source ]]; then
      [[ -n $(find "$source" -type f | head -n 1) ]] || fail "没有可以传递的文件：$name"
      (cd "$source" && tar -cf - .) >"$box/files.tar"
    else
      [[ -f $source ]] || fail "没有可以传递的文件：$name"
      (cd "$(dirname "$source")" && tar -cf - "./$(basename "$source")") >"$box/files.tar"
    fi
    checksum "$box/files.tar" >"$box/files.tar.sha256"
    same_compression
    echo "$name: $(($(wc -c <"$box/files.tar"))) bytes, sha256 $(cat "$box/files.tar.sha256")"
    ;;
  unpack)
    [[ $# -eq 3 ]] || usage
    [[ -s $box/files.tar && -s $box/files.tar.sha256 ]] || fail "没有收到之前的任务交出的文件：$name"
    [[ $(checksum "$box/files.tar") == "$(tr -d '\r\n' <"$box/files.tar.sha256")" ]] || fail "收到的文件与交出时不同：$name"
    target=$(local_path "$3")
    mkdir -p "$target"
    # 容器以 root 執行：不沿用打包那台機器的使用者。
    (cd "$target" && tar --no-same-owner -xf -) <"$box/files.tar"
    echo "$name: $(find "$target" -type f | wc -l | tr -d ' ') files, sha256 $(cat "$box/files.tar.sha256")"
    rm -rf "$box"
    ;;
  clean)
    [[ $# -eq 2 ]] || usage
    rm -rf "$box"
    ;;
  *) usage ;;
esac
