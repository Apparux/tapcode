#!/usr/bin/env bash
# 對 macOS（Apple 晶片，aarch64-apple-darwin）編譯檢查平台層 server/src/system/：程式、測試與 clippy。
# 整個後端在 Linux 上建不成 macOS 版（sqlite、ring 的 C 程式要 macOS 的編譯器與 SDK）；平台層只依賴 libc、
# tokio（本機通訊的非同步那一半，見 system/ipc.rs）與 portable-pty（自己開的子程序，見 system/process.rs），另建
# 一個小 crate 用 #[path] 引入它來檢查。只檢查編譯，真的跑要在 Mac 上。
# 需要先裝目標：rustup target add aarch64-apple-darwin。用法：scripts/limit.sh -- scripts/check-macos.sh
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TARGET=aarch64-apple-darwin
WORK=${TMPDIR:-/tmp}/tap-code-macos-check

rustup target list --installed | grep -qx "$TARGET" ||
  { echo "check-macos: 先执行 rustup target add $TARGET" >&2; exit 1; }

# 跟後端用同一版 anyhow、libc、tokio（Cargo.lock 裡記的）。
anyhow=$(awk '/^name = "anyhow"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
libc=$(awk '/^name = "libc"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
tokio=$(awk '/^name = "tokio"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
tempfile=$(awk '/^name = "tempfile"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
pty=$(awk '/^name = "portable-pty"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO/server/Cargo.lock")
mkdir -p "$WORK/src"
cat >"$WORK/Cargo.toml" <<EOF
[package]
name = "tap-code-macos-check"
version = "0.0.0"
edition = "2021"

[dependencies]
anyhow = "=$anyhow"
libc = "=$libc"
tokio = { version = "=$tokio", features = ["net", "io-util"] }
portable-pty = "=$pty"

[dev-dependencies]
tempfile = "=$tempfile"
tokio = { version = "=$tokio", features = ["rt", "macros"] }
EOF
cat >"$WORK/src/lib.rs" <<EOF
#[path = "$REPO/server/src/system/mod.rs"]
pub mod system;
EOF

cd "$WORK"
: >"$WORK/check.log"
failed=0
for step in "check" "check --tests" "clippy --tests"; do
  echo "== cargo $step --target $TARGET"
  # shellcheck disable=SC2086
  cargo $step --target "$TARGET" 2>&1 | tee -a "$WORK/check.log" || failed=1
done
if [[ $failed -ne 0 ]] || grep -qE '^(error|warning)' "$WORK/check.log"; then
  echo "check-macos: 有错误或警告（见上方）" >&2
  exit 1
fi
echo "check-macos: 平台层在 $TARGET 上编译通过（程序、测试与 clippy）"
