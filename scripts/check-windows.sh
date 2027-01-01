#!/usr/bin/env bash
# 對 Windows（x86_64-pc-windows-msvc）編譯與 clippy 檢查平台層 server/src/system/。
# 整個後端包含 sqlite 與 ring 的 C 程式，在 Linux 上無法直接連結 MSVC 目標；平台層只依賴 anyhow、
# windows-sys、tokio 與 portable-pty，可透過獨立檢查 crate 在幾秒內核對所有 #[cfg(windows)] Win32 呼叫與型別。
# 需要先裝目標：rustup target add x86_64-pc-windows-msvc。用法：scripts/limit.sh -- scripts/check-windows.sh
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TARGET=x86_64-pc-windows-msvc
WORK=${TMPDIR:-/var/tmp}/tap-code-windows-check

rustup target list --installed | grep -qx "$TARGET" ||
  { echo "check-windows: 先执行 rustup target add $TARGET" >&2; exit 1; }

anyhow=$(awk '/^name = "anyhow"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
tokio=$(awk '/^name = "tokio"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
pty=$(awk '/^name = "portable-pty"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
uuid=$(awk '/^name = "uuid"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
winsys=$(awk '/^name = "windows-sys"$/ { getline; gsub(/version = |"/, ""); if ($0 ~ /^0\.61\./) { print; exit } }' "$REPO/server/Cargo.lock")

mkdir -p "$WORK/src"
cat >"$WORK/Cargo.toml" <<EOF
[package]
name = "tap-code-windows-check"
version = "0.0.0"
edition = "2021"

[dependencies]
anyhow = "=$anyhow"
tokio = { version = "=$tokio", features = ["net", "io-util", "time"] }
portable-pty = "=$pty"
uuid = { version = "=$uuid", features = ["v4"] }
windows-sys = { version = "=$winsys", features = [
    "Wdk_Foundation",
    "Wdk_Storage_FileSystem",
    "Win32_Foundation",
    "Win32_NetworkManagement_IpHelper",
    "Win32_Networking_WinSock",
    "Win32_Security",
    "Win32_Security_Authorization",
    "Win32_Storage_FileSystem",
    "Win32_System_Console",
    "Win32_System_Diagnostics_ToolHelp",
    "Win32_System_IO",
    "Win32_System_JobObjects",
    "Win32_System_LibraryLoader",
    "Win32_System_Pipes",
    "Win32_System_ProcessStatus",
    "Win32_System_Registry",
    "Win32_System_SystemInformation",
    "Win32_System_SystemServices",
    "Win32_System_Threading",
] }
EOF
cat >"$WORK/src/lib.rs" <<EOF
#![allow(dead_code)]
#[path = "$REPO/server/src/system/mod.rs"]
pub mod system;
EOF

cd "$WORK"
: >"$WORK/check.log"
failed=0
for step in "check" "clippy"; do
  echo "== cargo $step --target $TARGET"
  # shellcheck disable=SC2086
  cargo $step --target "$TARGET" 2>&1 | tee -a "$WORK/check.log" || failed=1
done
if [[ $failed -ne 0 ]] || grep -qE '^(error|warning)' "$WORK/check.log"; then
  echo "check-windows: 有错误或警告（见上方）" >&2
  exit 1
fi
echo "check-windows: 平台层在 $TARGET 上编译通过（程序与 clippy）"
