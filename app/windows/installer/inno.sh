#!/usr/bin/env bash
# Windows 用戶端安裝檔的建置與檢查（在 Windows 的 Git Bash 執行：發佈流程的 windows-latest、驗收用的虛擬機）。
#
# 用法：
#   app/windows/installer/inno.sh fetch <工作資料夾>
#       下載固定版本的 Inno Setup、核對大小與 SHA-256，以目前使用者、免系統管理員權限的方式裝到
#       <工作資料夾>/inno，最後一行印出 ISCC.exe 的路徑（Unix 形式）。
#   app/windows/installer/inno.sh build --iscc <ISCC.exe> --source <Release 資料夾> --version <對外版本>
#       --build-name <a.b.c> --build <建置號> --output <setup.exe 路徑>
#       以 tap-code.iss 編譯安裝檔；安裝檔的 FILEVERSION 為 a.b.c.<建置號>。
#   app/windows/installer/inno.sh verify --setup <setup.exe> --source <Release 資料夾> --work <暫存資料夾>
#       靜默安裝到暫存資料夾，逐檔核對安裝出來的內容與 <Release 資料夾> 相同（安裝檔自己的 unins000.* 除外），
#       確認開始菜单與桌面捷徑、「應用程式與功能」的登記，再靜默卸載並確認沒有殘留。只在乾淨的環境執行：
#       目前使用者已裝有 Tap-Code 時拒絕執行，不改寫既有的安裝。
#
# 退出碼：0 成功；1 檢查未通過；2 參數或環境有誤。
set -euo pipefail

# 固定版本：升級時同時更新網址、大小與 SHA-256（取自 GitHub 發行頁附件的 digest）。
INNO_VERSION=7.1.1
INNO_URL="https://github.com/jrsoftware/issrc/releases/download/is-7_1_1/innosetup-7.1.1-x64.exe"
INNO_SIZE=14336568
INNO_SHA256=8a5a6711c3766a6e5fb74f280ba0e3551e719ce94538d901fdbd1f8f9920b3f0

# 與 tap-code.iss 的 AppId 相同。
UNINSTALL_KEY='HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\{7C3E2A51-5B8D-4E0F-9A61-2F4D8B6C1E93}_is1'

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() {
  echo "inno.sh: $*" >&2
  exit 2
}

fail() {
  echo "inno.sh: 检查未通过：$*" >&2
  exit 1
}

# Git Bash 會把開頭是 / 的參數當成路徑改寫（例如 /VERYSILENT），呼叫 Windows 程式時關閉這個轉換。
win() {
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$@"
}

winpath() {
  cygpath -w "$1"
}

desktop_dir() {
  local raw
  raw=$(win powershell.exe -NoProfile -Command "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory, [Environment+SpecialFolderOption]::DoNotVerify)" | tr -d '\r')
  [ -n "$raw" ] || fail "无法读取当前用户的桌面路径"
  cygpath -u "$raw"
}

key_exists() {
  win reg.exe query "$UNINSTALL_KEY" >/dev/null 2>&1
}

key_value() {
  # reg query 的輸出：    <名稱>    REG_SZ    <值>
  win reg.exe query "$UNINSTALL_KEY" /v "$1" 2>/dev/null | tr -d '\r' |
    awk -v name="$1" '{ line=$0; sub(/^ +/, "", line); if (index(line, name " ") == 1) { sub(/^.*REG_[A-Z_]+ +/, "", line); print line } }'
}

cmd_fetch() {
  [ $# -eq 1 ] || die "用法：inno.sh fetch <工作資料夾>"
  local work=$1
  mkdir -p "$work"
  work=$(cd "$work" && pwd)
  local installer="$work/innosetup-$INNO_VERSION-x64.exe"
  local dest="$work/inno"
  if [ ! -f "$dest/ISCC.exe" ]; then
    rm -f "$installer"
    curl -fsSL --retry 3 -o "$installer" "$INNO_URL"
    local size sum
    size=$(wc -c <"$installer" | tr -d ' ')
    sum=$(sha256sum "$installer" | awk '{print $1}')
    if [ "$size" != "$INNO_SIZE" ] || [ "$sum" != "$INNO_SHA256" ]; then
      rm -f "$installer"
      fail "Inno Setup 安装包的大小或 SHA-256 与固定值不符（size=$size sha256=${sum}）"
    fi
    rm -rf "$dest"
    # /CURRENTUSER：不要求系統管理員權限；/PORTABLE=1：不建立捷徑、不寫「應用程式與功能」登記與檔案關聯。
    win "$installer" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /CURRENTUSER /PORTABLE=1 \
      "/DIR=$(winpath "$dest")" "/LOG=$(winpath "$work/inno-install.log")"
    rm -f "$installer"
  fi
  [ -f "$dest/ISCC.exe" ] || fail "安装 Inno Setup 后未找到 ISCC.exe"
  [ -f "$dest/Languages/ChineseSimplified.isl" ] || fail "Inno Setup 未带 ChineseSimplified.isl"
  echo "$dest/ISCC.exe"
}

cmd_build() {
  local iscc='' source='' version='' build_name='' build='' output=''
  while [ $# -gt 0 ]; do
    case $1 in
      --iscc) iscc=$2; shift 2 ;;
      --source) source=$2; shift 2 ;;
      --version) version=$2; shift 2 ;;
      --build-name) build_name=$2; shift 2 ;;
      --build) build=$2; shift 2 ;;
      --output) output=$2; shift 2 ;;
      *) die "未知选项：$1" ;;
    esac
  done
  [ -n "$iscc" ] && [ -n "$source" ] && [ -n "$version" ] && [ -n "$build_name" ] && [ -n "$build" ] && [ -n "$output" ] ||
    die "build 需要 --iscc --source --version --build-name --build --output"
  [[ $build_name =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--build-name 应为三段数字：$build_name"
  # FILEVERSION 每段最多 65535。
  [[ $build =~ ^[0-9]+$ ]] && [ "$build" -ge 1 ] && [ "$build" -le 65535 ] || die "--build 应为 1–65535 的整数：$build"
  [[ $version =~ ^[A-Za-z0-9.-]+$ ]] || die "--version 只能包含字母、数字、点与连字符：$version"
  [ -f "$source/tap_code.exe" ] || die "Release 资料夹中没有 tap_code.exe：$source"
  [ -f "$source/tap-code-updater.exe" ] || die "Release 资料夹中没有 tap-code-updater.exe：$source"
  # App 內自更新只替換第一層是 data\、*.exe、*.dll 的安裝目錄（updater/update_core.cpp 的
  # HasOnlyKnownTopLevelEntries）；發佈內容多了別的檔案時在這裡就失敗，免得裝好後每個人都無法自動更新。
  local entry
  for entry in "$source"/* "$source"/.[!.]*; do
    [ -e "$entry" ] || continue
    local base
    base=$(basename "$entry")
    if [ -d "$entry" ]; then
      [ "$base" = data ] || fail "Release 资料夹第一层有自动更新不认得的资料夹：$base"
    else
      case ${base,,} in
        *.exe | *.dll) ;;
        *) fail "Release 资料夹第一层有自动更新不认得的文件：$base" ;;
      esac
    fi
  done
  local out_dir out_name
  mkdir -p "$(dirname "$output")"
  out_dir=$(cd "$(dirname "$output")" && pwd)
  out_name=$(basename "$output")
  [[ $out_name == *.exe ]] || die "--output 应以 .exe 结尾：$output"
  rm -f "$output"
  win "$iscc" /Q \
    "/DSourceDir=$(winpath "$(cd "$source" && pwd)")" \
    "/DAppVersion=$version" \
    "/DVersionNumber=$build_name.$build" \
    "/DOutputDir=$(winpath "$out_dir")" \
    "/DOutputBaseName=${out_name%.exe}" \
    "$(winpath "$here/tap-code.iss")"
  [ -f "$output" ] || fail "ISCC 未产出 $output"
}

# 列出資料夾內所有檔案的相對路徑與 SHA-256（排序後），用於逐檔比對。
manifest() {
  (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s  %s\n' "$(sha256sum "$f" | awk '{print $1}')" "${f#./}"
  done)
}

wait_gone() {
  local path=$1 seconds=$2
  local i=0
  while [ -e "$path" ] && [ "$i" -lt "$seconds" ]; do
    sleep 1
    i=$((i + 1))
  done
  [ ! -e "$path" ]
}

cmd_verify() {
  local setup='' source='' work=''
  while [ $# -gt 0 ]; do
    case $1 in
      --setup) setup=$2; shift 2 ;;
      --source) source=$2; shift 2 ;;
      --work) work=$2; shift 2 ;;
      *) die "未知选项：$1" ;;
    esac
  done
  [ -f "$setup" ] && [ -d "$source" ] && [ -n "$work" ] || die "verify 需要 --setup --source --work"
  if key_exists; then
    die "当前用户已安装 Tap-Code（已有「應用程式與功能」登记），verify 会改写它；请在干净的环境执行"
  fi
  mkdir -p "$work"
  work=$(cd "$work" && pwd)
  local install="$work/install"
  rm -rf "$install"
  local shortcut desktop_shortcut
  shortcut="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Tap Code.lnk"
  desktop_shortcut="$(desktop_dir)/Tap Code.lnk"

  win "$setup" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- \
    "/DIR=$(winpath "$install")" "/LOG=$(winpath "$work/install.log")" ||
    fail "静默安装失败（退出码 $?）"

  [ -f "$install/unins000.exe" ] || fail "安装后没有 unins000.exe"
  manifest "$source" >"$work/source.list"
  manifest "$install" | grep -v -E '  unins[0-9]{3}\.(exe|dat|msg)$' >"$work/install.list" || true
  if ! cmp -s "$work/source.list" "$work/install.list"; then
    diff "$work/source.list" "$work/install.list" >&2 || true
    fail "安装出来的文件与 Release 资料夹不一致"
  fi
  key_exists || fail "安装后没有「應用程式與功能」登记"
  local app_path
  app_path=$(key_value 'Inno Setup: App Path')
  [ "$(cygpath -u "$app_path" 2>/dev/null)" = "$install" ] ||
    fail "「應用程式與功能」登记的安装位置不是 ${install}：$app_path"
  [ -f "$shortcut" ] || fail "没有开始菜单捷径：$shortcut"
  [ -f "$desktop_shortcut" ] || fail "没有桌面捷径：$desktop_shortcut"

  win "$install/unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART ||
    fail "静默卸载失败（退出码 $?）"
  # 卸載程式會先複製到暫存資料夾再執行，原來的程序立刻結束：照結果等待。
  wait_gone "$install" 120 || fail "卸载后仍留有 $install"
  wait_gone "$shortcut" 30 || fail "卸载后仍留有开始菜单捷径"
  wait_gone "$desktop_shortcut" 30 || fail "卸载后仍留有桌面捷径"
  local i=0
  while key_exists && [ "$i" -lt 30 ]; do
    sleep 1
    i=$((i + 1))
  done
  key_exists && fail "卸载后仍留有「應用程式與功能」登记"
  echo "inno.sh: 安装、逐文件核对与卸载均已通过（$(wc -l <"$work/source.list" | tr -d ' ') 个文件）"
}

[ $# -ge 1 ] || die "用法：inno.sh fetch|build|verify …"
sub=$1
shift
case $sub in
  fetch) cmd_fetch "$@" ;;
  build) cmd_build "$@" ;;
  verify) cmd_verify "$@" ;;
  *) die "未知子命令：$sub" ;;
esac
