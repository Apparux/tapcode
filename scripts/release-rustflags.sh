#!/usr/bin/env bash
# 印出發佈建置要加的 rustc 旗標（CARGO_ENCODED_RUSTFLAGS 的格式，以 \x1f 分隔，路徑有空白也不會被切開）：
# 把建置機上的路徑換成中性的前綴，執行檔裡不留家目錄、使用者名稱與工作目錄。
# panic 訊息、file!() 與除錯資訊裡的原始碼路徑會照這裡換：
# - 相依套件（CARGO_HOME 的 registry、git）→ /cargo
# - Rust 工具鏈（RUSTUP_HOME）→ /rustup（官方發佈的標準庫本來就是 /rustc/<雜湊>）
# - 其餘家目錄底下的 → ~（不換成 /home，免得看起來像另一個使用者的家目錄）
# - 倉庫根目錄 → /src；另外指定的建置目錄（CARGO_TARGET_DIR、CARGO_BUILD_BUILD_DIR，build.rs 產生的檔在裡面）→ /target、/build；暫存目錄 → /tmp
# Cargo 的 trim-paths 在 1.99 仍要 -Z（feature `trim-paths` is required），所以用 rustc 穩定的 --remap-path-prefix。
# 用法（分兩行，這支失敗時才會中止；macOS 流程先把這支複製出來再切換提交）：
#   CARGO_ENCODED_RUSTFLAGS=$(scripts/release-rustflags.sh)
#   export CARGO_ENCODED_RUSTFLAGS
#   cargo build --release …
# cargo 有 CARGO_ENCODED_RUSTFLAGS 時不看 RUSTFLAGS，也不看 cargo 設定檔裡的 build.rustflags 與
# target.<平台>.rustflags：已設的 RUSTFLAGS 照空白拆開接在前面，設定檔裡的要另外寫進 RUSTFLAGS。
# 這支也在 macOS 的 bash 3.2 與 Windows 的 Git Bash（MSYS/MINGW）跑。
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# 倉庫根目錄也可以另外指定（macOS、Windows 流程從暫存目錄呼叫這支，建置的是工作目錄裡的倉庫）。
repo=${TAP_CODE_RELEASE_SRC:-$repo}
cargo_home=${CARGO_HOME:-${HOME%/}/.cargo}
rustup_home=${RUSTUP_HOME:-${HOME%/}/.rustup}
use_cygpath=0
if command -v cygpath >/dev/null 2>&1; then
  use_cygpath=1
fi
flags=()
push_remap() {
  local from=$1 to=$2
  [[ -n $from && $from != / && $from != "$to" ]] || return 0
  local existing="--remap-path-prefix=$from=$to" item
  for item in ${flags[@]+"${flags[@]}"}; do
    [[ $item != "$existing" ]] || return 0
  done
  flags+=("$existing")
}
add_win() {
  local path=$1 to=$2 win mixed
  [[ $use_cygpath == 1 && -n $path ]] || return 0
  # Windows 的 rustc（x86_64-pc-windows-msvc）看的是磁碟機路徑（反斜線與部分工具產生的正斜線），
  # Git Bash 傳進來的 /c/...、/d/... 須經 cygpath 轉成兩種寫法一併對應。
  win=$(cygpath -w "$path" 2>/dev/null || true)
  mixed=$(cygpath -m "$path" 2>/dev/null || true)
  win=${win%\\}
  mixed=${mixed%/}
  [[ -z $win || $win =~ ^[A-Za-z]:$ ]] || push_remap "$win" "$to"
  [[ -z $mixed || $mixed =~ ^[A-Za-z]:$ ]] || push_remap "$mixed" "$to"
}
add() {
  # 同一個路徑只加一次；實際路徑（解開符號連結）與給的路徑都加，編譯器看到的是哪一種都換得到。
  local from=$1 to=$2 real
  [[ -n $from && $from != / && $from != "$to" ]] || return 0
  push_remap "$from" "$to"
  add_win "$from" "$to"
  real=$(cd "$from" 2>/dev/null && pwd -P || true)
  if [[ -n $real && $real != "$from" ]]; then
    push_remap "$real" "$to"
    add_win "$real" "$to"
  fi
}
# rustc 照最後一個符合的對應換：越具體的放越後面。
# macOS 的 TMPDIR 以 / 結尾（/var/folders/…/T/）：拿掉，不然換出來會是 /tmpfoo。
tmp=${TMPDIR:-${TEMP:-${TMP:-/tmp}}}
add "${tmp%/}" /tmp
add "$HOME" "~"
if [[ $use_cygpath == 1 && -n ${USERPROFILE:-} ]]; then
  add "${USERPROFILE%\\}" "~"
fi
add "$rustup_home" /rustup
add "$cargo_home" /cargo
add "$repo" /src
add "${CARGO_TARGET_DIR:-}" /target
add "${CARGO_BUILD_BUILD_DIR:-}" /build
all=()
set -f
for flag in ${RUSTFLAGS:-}; do
  all+=("$flag")
done
all+=(${flags[@]+"${flags[@]}"})
(IFS=$'\x1f'; printf '%s\n' "${all[*]}")
