#!/usr/bin/env bash
# 在 Windows 的 Git Bash 建置並執行更新助手的原生測試（需要 Visual Studio 或 Build Tools 的 C++ 工具）。
#
# 用法：
#   app/windows/updater/tests/run-tests.sh <輸出資料夾> [--installer] [--flutter-wrapper <cpp_client_wrapper 所在資料夾>]
#
#   預設：以 MSVC 建出更新助手（與發佈相同的旗標、靜態 C 執行階段、嵌入 asInvoker 資訊清單）、假客户端與
#         假安裝檔，跑 updater_tests.exe：單元測試與合成新舊版本目錄的替換、換回、各種中止情況。
#   --installer：另以固定版本的 Inno Setup 建出兩版測試安裝檔，實際跑靜默安裝、AppMutex 阻擋、靜默升級、
#         真安裝檔的 App 內更新（成功與新版當掉後換回）與卸載，檢查安裝位置、開始菜单捷徑、
#         「應用程式與功能」登記與卸載後的殘留。會動到目前使用者的 Tap-Code 安裝：只在乾淨的驗收環境執行。
#   --flutter-wrapper：另以 runner 的旗標編譯檢查 runner/self_update_channel.cpp 與 flutter_window.cpp
#         （<資料夾> 內要有 flutter_windows.h 與 cpp_client_wrapper/include）。
set -euo pipefail

[ $# -ge 1 ] || { echo "用法：run-tests.sh <输出资料夹> [--installer] [--flutter-wrapper <资料夹>]" >&2; exit 2; }
out=$1
shift
installer=false
wrapper=''
while [ $# -gt 0 ]; do
  case $1 in
    --installer) installer=true; shift ;;
    --flutter-wrapper) wrapper=$2; shift 2 ;;
    *) echo "未知选项：$1" >&2; exit 2 ;;
  esac
done

tests=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
updater=$(cd "$tests/.." && pwd)
windows=$(cd "$updater/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

win() {
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$@"
}
w() {
  cygpath -w "$1"
}

vcvars=''
vswhere='/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe'
if [ -x "$vswhere" ]; then
  found=$(win "$vswhere" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 \
    -find 'VC\Auxiliary\Build\vcvars64.bat' | tr -d '\r' | head -n 1)
  [ -z "$found" ] || vcvars=$(cygpath -u "$found")
fi
[ -n "$vcvars" ] || vcvars=/c/BuildTools/VC/Auxiliary/Build/vcvars64.bat
[ -f "$vcvars" ] || { echo "找不到 vcvars64.bat" >&2; exit 2; }

# 與 app/windows/CMakeLists.txt 的 APPLY_STANDARD_SETTINGS 及 runner 的 /utf-8、NOMINMAX 相同。
std_flags='/nologo /std:c++17 /W4 /WX /wd4100 /EHsc /DUNICODE /D_UNICODE /DNOMINMAX /utf-8 /O2'
libs='advapi32.lib bcrypt.lib ole32.lib shell32.lib version.lib user32.lib'

cmd_file="$out/build.cmd"
{
  echo '@echo off'
  echo "call \"$(w "$vcvars")\" >nul || exit /b 1"
  echo "cd /d \"$(w "$out")\" || exit /b 1"
  echo 'if not exist obj-helper mkdir obj-helper'
  echo 'if not exist obj-tests mkdir obj-tests'
  echo 'if not exist obj-fake mkdir obj-fake'
  for build in 10 11; do
    echo "rc /nologo /DFAKE_BUILD=$build /fo fake$build.res \"$(w "$tests/fake_version.rc")\" || exit /b 1"
    echo "cl $std_flags /MT /DFAKE_BUILD=$build /Foobj-fake\\ \"$(w "$tests/fake_app.cpp")\" fake$build.res /Fe:fake_app_$build.exe /link /SUBSYSTEM:WINDOWS shell32.lib || exit /b 1"
  done
  echo "cl $std_flags /MT /DFAKE_BUILD=11 /Foobj-fake\\ \"$(w "$tests/fake_setup.cpp")\" fake11.res /Fe:fake_setup_11.exe /link /SUBSYSTEM:WINDOWS advapi32.lib shell32.lib || exit /b 1"
  echo "rc /nologo /fo updater.res \"$(w "$updater/updater.rc")\" || exit /b 1"
  echo "cl $std_flags /MT /D_HAS_EXCEPTIONS=0 /Foobj-helper\\ \"$(w "$updater/updater_main.cpp")\" \"$(w "$updater/update_core.cpp")\" updater.res /Fe:tap-code-updater.exe /link /SUBSYSTEM:WINDOWS /MANIFEST:EMBED \"/MANIFESTINPUT:$(w "$updater/updater.exe.manifest")\" /MANIFESTUAC:NO $libs || exit /b 1"
  echo "mt /nologo \"-inputresource:tap-code-updater.exe;#1\" -out:tap-code-updater.manifest.xml || exit /b 1"
  echo "dumpbin /nologo /dependents tap-code-updater.exe > tap-code-updater.dependents.txt || exit /b 1"
  echo "cl $std_flags /MT /Foobj-tests\\ \"$(w "$tests/updater_tests.cpp")\" \"$(w "$updater/update_core.cpp")\" /Fe:updater_tests.exe /link $libs || exit /b 1"
  if [ -n "$wrapper" ]; then
    echo 'if not exist obj-runner mkdir obj-runner'
    echo "cl $std_flags /MD /D_HAS_EXCEPTIONS=0 /c /Foobj-runner\\ /I \"$(w "$windows")\" /I \"$(w "$wrapper")\" /I \"$(w "$wrapper/cpp_client_wrapper/include")\" \"$(w "$windows/runner/self_update_channel.cpp")\" \"$(w "$windows/runner/flutter_window.cpp")\" \"$(w "$updater/update_core.cpp")\" || exit /b 1"
  fi
} >"$cmd_file"

echo "== 建置（MSVC）"
win cmd.exe /d /c "$(w "$cmd_file")"

echo "== 更新助手的資訊清單與相依"
grep -q 'level="asInvoker"' "$out/tap-code-updater.manifest.xml" || { echo "更新助手没有 asInvoker 资讯清单" >&2; exit 1; }
if grep -qi -E 'vcruntime|msvcp' "$out/tap-code-updater.dependents.txt"; then
  echo "更新助手依赖 MSVC 执行阶段 DLL（应静态链接）" >&2
  exit 1
fi
tr -d '\r' <"$out/tap-code-updater.dependents.txt" | grep -i '\.dll' | sed 's/^ */  /'

echo "== 原生測試"
# 工作資料夾不能在 %TEMP% 底下（預檢會把那裡當成從壓縮包直接執行）。
win "$out/updater_tests.exe" "$(w "$out")" "$(w "$out/work")"

$installer || exit 0

# ---- 真的安裝檔 ----
key='HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\{7C3E2A51-5B8D-4E0F-9A61-2F4D8B6C1E93}_is1'
key_exists() { win reg.exe query "$key" >/dev/null 2>&1; }
key_value() {
  win reg.exe query "$key" /v "$1" 2>/dev/null | tr -d '\r' |
    awk -v name="$1" '{ line=$0; sub(/^ +/, "", line); if (index(line, name " ") == 1) { sub(/^.*REG_[A-Z_]+ +/, "", line); print line } }'
}
file_build() {
  win powershell.exe -NoProfile -Command "(Get-Item -LiteralPath '$(w "$1")').VersionInfo.FilePrivatePart" | tr -d '\r'
}
fail() { echo "检查未通过：$*" >&2; exit 1; }
wait_gone() {
  local i=0
  while [ -e "$1" ] && [ "$i" -lt "$2" ]; do sleep 1; i=$((i + 1)); done
  [ ! -e "$1" ]
}

key_exists && fail "当前用户已安装 Tap-Code，请在干净的环境执行 --installer"
inno="$tests/../../installer/inno.sh"
echo "== 下載並安裝固定版本的 Inno Setup"
iscc=$(bash "$inno" fetch "$out/inno-work" | tail -n 1)
echo "ISCC: $iscc"

for build in 10 11; do
  payload="$out/payload-$build"
  rm -rf "$payload"
  mkdir -p "$payload/data/flutter_assets" "$payload/data/web-bundle/app-web"
  cp "$out/fake_app_$build.exe" "$payload/tap_code.exe"
  cp "$out/tap-code-updater.exe" "$payload/tap-code-updater.exe"
  cp "$out/tap-code-updater.exe" "$payload/flutter_windows.dll"
  echo "build $build" >"$payload/data/app.txt"
  echo "asset $build" >"$payload/data/flutter_assets/asset-$build.txt"
  echo "<html>web-$build</html>" >"$payload/data/web-bundle/app-web/bundle-$build.html"
  echo "== 建置測試安裝檔 $build"
  bash "$inno" build --iscc "$iscc" --source "$payload" --version "pre-1.0.$build" --build-name 1.0.0 \
    --build "$build" --output "$out/setup/Tap-Code-pre-1.0.$build-windows-x64-setup.exe"
  [ "$(file_build "$out/setup/Tap-Code-pre-1.0.$build-windows-x64-setup.exe")" = "$build" ] ||
    fail "安装档的 FILEVERSION 第四段不是 $build"
done
setup10="$out/setup/Tap-Code-pre-1.0.10-windows-x64-setup.exe"
setup11="$out/setup/Tap-Code-pre-1.0.11-windows-x64-setup.exe"
ls -l "$out/setup"

echo "== inno.sh verify：安裝到暫存位置、逐檔核對、卸載"
bash "$inno" verify --setup "$setup11" --source "$out/payload-11" --work "$out/verify"

local_appdata=$(cygpath -u "$LOCALAPPDATA")
install_dir="$local_appdata/Programs/Tap-Code"
exe="$install_dir/tap_code.exe"
  desktop_raw=$(win powershell.exe -NoProfile -Command "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory, [Environment+SpecialFolderOption]::DoNotVerify)" | tr -d '\r')
  [ -n "$desktop_raw" ] || fail "无法读取桌面路径"
  shortcut="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Tap Code.lnk"
  desktop_shortcut="$(cygpath -u "$desktop_raw")/Tap Code.lnk"

echo "== 靜默安裝（預設位置，只為目前使用者）"
win "$setup10" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/LOG=$(w "$out/install10.log")" ||
  fail "静默安装失败"
[ -f "$exe" ] || fail "没有安装到 $install_dir"
[ "$(file_build "$exe")" = 10 ] || fail "安装的不是建置 10"
[ -f "$shortcut" ] || fail "没有开始菜单捷径"
[ -f "$desktop_shortcut" ] || fail "没有默认创建桌面捷径"
key_exists || fail "没有「应用和功能」登记"
[ "$(key_value DisplayName)" = 'Tap Code' ] || fail "DisplayName：$(key_value DisplayName)"
[ "$(key_value DisplayVersion)" = 'pre-1.0.10' ] || fail "DisplayVersion：$(key_value DisplayVersion)"
[ "$(cygpath -u "$(key_value 'Inno Setup: App Path')")" = "$install_dir" ] || fail "登记的安装位置不对"
key_value UninstallString | grep -qi 'unins000.exe' || fail "UninstallString：$(key_value UninstallString)"
if win reg.exe query "HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{7C3E2A51-5B8D-4E0F-9A61-2F4D8B6C1E93}_is1" >/dev/null 2>&1; then
  fail "登记写到了 HKLM（应只为当前用户）"
fi
echo "安装位置：$(w "$install_dir")"
echo "开始菜单捷径：$(w "$shortcut")"
echo "桌面捷径：$(w "$desktop_shortcut")"
for name in DisplayName DisplayVersion Publisher InstallLocation UninstallString DisplayIcon; do
  echo "  $name = $(key_value "$name")"
done

echo "== 客户端執行中時安裝檔不覆蓋（AppMutex）"
win "$exe" --mode parent:20000 &
running=$!
sleep 2
if win "$setup11" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/LOG=$(w "$out/install-mutex.log")"; then
  fail "客户端执行中时静默安装仍然成功"
fi
[ "$(file_build "$exe")" = 10 ] || fail "客户端执行中时文件被覆盖"
wait "$running" || true
echo "已拒绝安装，原版本未被改动"

echo "== 靜默升級（已裝 10，再裝 11）"
win "$setup11" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/LOG=$(w "$out/install11.log")" ||
  fail "静默升级失败"
[ "$(file_build "$exe")" = 11 ] || fail "升级后不是建置 11"
[ "$(key_value DisplayVersion)" = 'pre-1.0.11' ] || fail "升级后 DisplayVersion：$(key_value DisplayVersion)"
[ ! -e "$install_dir/data/flutter_assets/asset-10.txt" ] || fail "升级后留下旧的 flutter_assets"
[ ! -e "$install_dir/data/web-bundle/app-web/bundle-10.html" ] || fail "升级后留下旧的 data/web-bundle"
[ -f "$install_dir/data/web-bundle/app-web/bundle-11.html" ] || fail "升级后缺少新的 data/web-bundle"
[ -f "$desktop_shortcut" ] || fail "静默升级后桌面捷径丢失"
[ "$(win reg.exe query 'HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall' /s /f 'Tap Code' /d | tr -d '\r' | grep -c 'DisplayName')" = 1 ] ||
  fail "「应用和功能」里不只一笔 Tap Code"

echo "== 使用者取消桌面捷徑時，後續靜默升級沿用取消狀態"
rm -f "$desktop_shortcut"
win "$setup10" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- '/TASKS=!desktopicon' "/LOG=$(w "$out/install10-nodesktop.log")" ||
  fail "取消桌面捷径安装失败"
[ ! -e "$desktop_shortcut" ] || fail "指定 !desktopicon 仍创建了桌面捷径"
win "$setup11" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/LOG=$(w "$out/install11-nodesktop.log")" ||
  fail "取消桌面捷径后的静默升级失败"
[ ! -e "$desktop_shortcut" ] || fail "静默升级未沿用上次取消桌面捷径的选择"

echo "== 模擬從尚無 Tasks 紀錄的舊版透過 App 內更新升上新版（自動補建桌面捷徑）"
win "$setup10" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- '/TASKS=desktopicon' "/LOG=$(w "$out/install10b.log")" || fail "重新安装 10 失败"
rm -f "$desktop_shortcut"
win reg.exe delete "$key" /v 'Inno Setup: Selected Tasks' /f >/dev/null 2>&1 || true
win reg.exe delete "$key" /v 'Inno Setup: Deselected Tasks' /f >/dev/null 2>&1 || true
[ "$(file_build "$exe")" = 10 ] || fail "没有换回建置 10"

echo "== App 內更新：新版一啟動就結束，換回舊版"
win "$out/updater_tests.exe" real-update "$(w "$exe")" "$(w "$setup11")" 11 --expect-rollback
echo "== App 內更新：成功"
win "$out/updater_tests.exe" real-update "$(w "$exe")" "$(w "$setup11")" 11
[ -f "$shortcut" ] || fail "App 内更新后缺少开始菜单捷径"
[ -f "$desktop_shortcut" ] || fail "从旧版 App 内更新后未自动创建桌面捷径"
echo "--- updater.log"
tr -d '\r' <"$local_appdata/Tap-Code/logs/updater.log" | tail -n 40

echo "== 靜默卸載"
win "$install_dir/unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART || fail "静默卸载失败"
wait_gone "$install_dir" 120 || fail "卸载后仍留有 $install_dir"
wait_gone "$shortcut" 30 || fail "卸载后仍留有开始菜单捷径"
wait_gone "$desktop_shortcut" 30 || fail "卸载后仍留有桌面捷径"
i=0
while key_exists && [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done
key_exists && fail "卸载后仍留有「应用和功能」登记"
[ ! -e "$local_appdata/Tap-Code/updates" ] || fail "卸载后仍留有更新快取"
[ ! -e "$local_appdata/Tap-Code/last-update-error.json" ] || fail "卸载后仍留有 last-update-error.json"
leftover=$(ls -A "$local_appdata/Programs" 2>/dev/null | grep -i 'tap-code' || true)
[ -z "$leftover" ] || fail "Programs 底下仍有：$leftover"
echo "卸载后已无安装目录、捷径、登记与更新快取"
ls -A "$local_appdata/Tap-Code" 2>/dev/null | sed 's/^/  仍保留（使用者资料）：/' || true
echo "== 全部通過"
