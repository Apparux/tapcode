#!/usr/bin/env bash
# 以 Linux 的執行內核包為底，換上 macOS 與 Windows 的執行檔，組出另外兩個平台的包（在 Linux 執行）。
# 用法：scripts/public-release/assemble-core.sh <Linux 包的資料夾> <macOS 執行檔> <Windows 執行檔> <輸出資料夾>
#   Linux 包的資料夾是 package-release.sh 的輸出；Windows 執行檔旁邊有 git-remote-tap-pool.exe 時一起打包。
# 環境變數：CORE_VERSION、RELEASE_COMMIT（完整提交）、GITHUB_REPOSITORY、REPO_PRIVATE（私有倉庫為 true）。
# 打包、格式核對與掃描都由 macos-release.sh、windows-release.sh 做，跟其他發佈流程是同一套；它們要的 Release 由
# staging-server.mjs 在本機提供。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
scripts=$(cd "$here/.." && pwd)
[[ $# -eq 4 ]] || { echo "usage: assemble-core.sh LINUX_DIR MACOS_BINARY WINDOWS_BINARY OUT_DIR" >&2; exit 2; }
linux=$1 macos=$2 windows=$3 out=$4
: "${CORE_VERSION:?}" "${RELEASE_COMMIT:?}" "${GITHUB_REPOSITORY:?}"
. "$here/audit-env.sh"

rm -rf "$out"
mkdir -p "$out"
cp "$linux"/* "$out/"
work=$(mktemp -d)
server=''
cleanup() {
  [[ -z $server ]] || kill "$server" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

node "$here/staging-server.mjs" "core-$CORE_VERSION" "$out" "$work/url" &
server=$!
for _ in $(seq 100); do
  [[ ! -f $work/url ]] || break
  kill -0 "$server" 2>/dev/null || break
  sleep 0.1
done
[[ -f $work/url ]] || { echo "assemble-core: the local release server did not start" >&2; exit 1; }
url=$(<"$work/url")

# 換掉 API 的位址與權杖：這兩支腳本在這裡碰不到 GitHub。
for item in "macos $macos" "windows $windows"; do
  env -u http_proxy -u HTTP_PROXY -u all_proxy -u ALL_PROXY \
    GH_TOKEN=local-staging TAP_CODE_TARGET_REPO="$GITHUB_REPOSITORY" GITHUB_API_URL="$url" GITHUB_UPLOADS_URL="$url" \
    TAP_CODE_PUBLIC_NOTES=1 \
    "$scripts/${item%% *}-release.sh" package "core-$CORE_VERSION" "${item#* }" "$CORE_VERSION" "$RELEASE_COMMIT"
done
