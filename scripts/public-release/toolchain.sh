#!/usr/bin/env bash
# 下載發佈要用的工具（固定版本，核對 SHA-256），裝到指定的資料夾。清單在 versions.env。
# - 資料夾名稱帶著清單的雜湊，裝好才搬進去：同一版已在就略過（自架機器），清單換了就另外裝一份。
# - 不用機器上來路不明的同名工具：它們沒有核對過雜湊。
# - 同一台機器上的兩個工作共用資料夾時輪流安裝（有 flock 的系統；鎖檔放在資料夾旁邊）。
# 用法：scripts/public-release/toolchain.sh <資料夾> <flutter|rust|jdk|android-sdk|build-tools>...
# 在 GitHub Actions 裡會把執行檔的位置寫進 GITHUB_PATH、環境變數寫進 GITHUB_ENV，給後面的步驟用。
# 在 Linux、macOS（bash 3.2）與 Windows（Git Bash）執行。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
versions=${TAP_CODE_TOOL_VERSIONS:-$here/versions.env}
RUST_VERSION=1.99.1

[[ $# -ge 2 ]] || { echo "usage: toolchain.sh DIR flutter|rust|jdk|android-sdk|build-tools ..." >&2; exit 2; }
root=$1
shift
case $(uname -s) in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  MINGW* | MSYS* | CYGWIN*) os=windows ;;
  *) echo "toolchain: unsupported system: $(uname -s)" >&2; exit 2 ;;
esac
[[ -d $root ]] || mkdir -p "$root"
root=$(cd "$root" && pwd -P)
if command -v flock >/dev/null 2>&1; then
  exec 9>"$root.lock"
  flock 9
fi
work=''
trap '[[ -z $work ]] || rm -rf "$work"' EXIT
# 要下載時才建暫存資料夾：放在同一個磁碟，裝好直接改名。
new_work() { [[ -n $work ]] || work=$(mktemp -d "$root/.download.XXXXXX"); }
hash_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -c1-12; }
# locate <名稱> <清單裡的項目>...：這一版的資料夾放在 DEST；已經裝好時回 0。
locate() {
  local name=$1 id
  shift
  id=$(for item in "$@"; do awk -v name="$item" '$1 == name { print $1, $2 }' "$versions"; done | hash_of)
  DEST=$root/$name-$id
  [[ -d $DEST ]] || return 1
  echo "Using $DEST"
}
# git 不讀別人擁有的倉庫。檔案本來就屬於目前的使用者時不必設定：自架機器的使用者設定會一直留著。
trust() {
  [[ $os == windows || ! -O $1 ]] || return 0
  git config --global --get-all safe.directory | grep -qxF "$1" || git config --global --add safe.directory "$1"
}

# GITHUB_PATH、GITHUB_ENV 在 Windows 要寫磁碟機路徑。
native() { if [[ $os == windows ]]; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }
add_path() { [[ -z ${GITHUB_PATH:-} ]] || native "$1" >>"$GITHUB_PATH"; }
add_env() { [[ -z ${GITHUB_ENV:-} ]] || printf '%s=%s\n' "$1" "$2" >>"$GITHUB_ENV"; }

# fetch <名稱>：下載並核對，檔案位置放在 FETCHED。
fetch() {
  local want url actual
  new_work
  read -r want url < <(awk -v name="$1" '$1 == name { print $2, $3 }' "$versions" | tr -d '\r') || true
  [[ ${want:-} =~ ^[0-9a-f]{64}$ && ${url:-} == https://* ]] || {
    echo "toolchain: no pinned download for $1 in $versions" >&2
    exit 1
  }
  FETCHED=$work/${url##*/}
  curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 30 -o "$FETCHED" "$url"
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum <"$FETCHED")
  else
    actual=$(shasum -a 256 <"$FETCHED")
  fi
  actual=${actual%% *}
  [[ $actual == "$want" ]] || {
    echo "toolchain: SHA-256 mismatch for $1: expected $want, got $actual" >&2
    exit 1
  }
  echo "Verified $1 ($actual)"
}

# unpack <壓縮檔> <目的地>：壓縮檔最外層只有一個資料夾，把它改名成目的地。解完就刪掉壓縮檔，標準機器的磁碟不大。
unpack() {
  local archive=$1 dest=$2 tmp inner
  tmp=$(mktemp -d "$work/unpack.XXXXXX")
  case $archive in
    *.zip)
      if [[ $os == windows ]]; then
        # 系統內建的 bsdtar 讀得懂 zip，也比 Git Bash 的 unzip 快得多。
        /c/Windows/System32/tar.exe -xf "$(cygpath -w "$archive")" -C "$(cygpath -w "$tmp")"
      else
        unzip -q "$archive" -d "$tmp"
      fi
      ;;
    *) tar -xf "$archive" -C "$tmp" ;;
  esac
  rm -f "$archive"
  inner=$(ls -A "$tmp")
  [[ -n $inner && $inner != *$'\n'* && -d $tmp/$inner ]] || {
    echo "toolchain: unexpected layout in ${archive##*/}" >&2
    exit 1
  }
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  mv "$tmp/$inner" "$dest"
}

install_build_tools() {
  fetch android-build-tools
  unpack "$FETCHED" "$1/build-tools/36.0.0"
}
# 整份 SDK 裝在 $1，全部完成才搬到定位。
install_android_sdk() {
  local sdk=$1 api
  install_build_tools "$sdk"
  fetch android-platform-tools
  unpack "$FETCHED" "$sdk/platform-tools"
  for api in 34 35 36; do
    fetch "android-platform-$api"
    unpack "$FETCHED" "$sdk/platforms/android-$api"
  done
  fetch android-ndk
  unpack "$FETCHED" "$sdk/ndk/28.2.13676358"
  # CMake 的壓縮檔沒有外層資料夾。
  fetch android-cmake
  mkdir -p "$sdk/cmake/3.22.1"
  unzip -q "$FETCHED" -d "$sdk/cmake/3.22.1"
  rm -f "$FETCHED"
  # Android SDK 授權條款的雜湊（公開的固定值，等同以 sdkmanager --licenses 接受）；Gradle 缺元件時才會用到。
  mkdir -p "$sdk/licenses"
  printf '\n24333f8a63b6825ea9c5514f83c2829b004d1fee\n' >"$sdk/licenses/android-sdk-license"
}

for tool in "$@"; do
  case $tool in
    flutter)
      wanted=$(sed -n 's/^TAP_FLUTTER_VERSION=//p' "$here/../../app/sdk-version.env" | tr -d "\"'\r")
      grep -q "^flutter-$os .*_${wanted}-stable\\." "$versions" || {
        echo "toolchain: versions.env does not pin Flutter $wanted (app/sdk-version.env)" >&2
        exit 1
      }
      if ! locate flutter "flutter-$os"; then
        fetch "flutter-$os"
        unpack "$FETCHED" "$DEST"
      fi
      if [[ $os == windows ]]; then trust "$(cygpath -m "$DEST")"; else trust "$DEST"; fi
      "$DEST/bin/flutter" config --no-analytics >/dev/null
      mkdir -p "$root/pub-packages"
      add_path "$DEST/bin"
      add_env PUB_CACHE "$(native "$root/pub-packages")"
      ;;
    rust)
      # rustup 把路徑寫進設定，不能裝好再搬：完成的記號是 ready 檔。
      rust=$root/rust-$RUST_VERSION
      if [[ -f $rust/ready ]]; then
        echo "Using $rust"
      else
        fetch "rustup-$os"
        chmod +x "$FETCHED"
        # rustup 看的是磁碟機路徑；release-rustflags.sh 照這兩個變數換掉執行檔裡的路徑。
        CARGO_HOME=$(native "$rust/cargo") RUSTUP_HOME=$(native "$rust/rustup") \
          "$FETCHED" -y --no-modify-path --profile minimal --default-toolchain "$RUST_VERSION"
        touch "$rust/ready"
      fi
      add_path "$rust/cargo/bin"
      add_env CARGO_HOME "$(native "$rust/cargo")"
      add_env RUSTUP_HOME "$(native "$rust/rustup")"
      add_env RUSTUP_TOOLCHAIN "$RUST_VERSION"
      ;;
    jdk)
      if ! locate jdk "jdk-$os"; then
        fetch "jdk-$os"
        unpack "$FETCHED" "$DEST"
      fi
      add_env JAVA_HOME "$(native "$DEST")"
      ;;
    build-tools)
      if ! locate android-build-tools android-build-tools; then
        new_work
        install_build_tools "$work/build-tools-only"
        mv "$work/build-tools-only" "$DEST"
      fi
      add_env ANDROID_HOME "$(native "$DEST")"
      ;;
    android-sdk)
      if ! locate android-sdk android-build-tools android-platform-tools android-platform-34 android-platform-35 \
        android-platform-36 android-ndk android-cmake; then
        new_work
        install_android_sdk "$work/sdk"
        mv "$work/sdk" "$DEST"
      fi
      add_env ANDROID_HOME "$DEST"
      add_env ANDROID_SDK_ROOT "$DEST"
      ;;
    *)
      echo "toolchain: unknown tool: $tool" >&2
      exit 2
      ;;
  esac
done
