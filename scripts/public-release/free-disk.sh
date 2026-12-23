#!/usr/bin/env bash
# 騰出 GitHub 標準機器的磁碟：刪掉映像裡這個流程用不到的工具。只在用完就丟的 GitHub 標準機器上執行，其他機器略過，什麼都不刪。
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || {
  echo "Not a GitHub-hosted runner; nothing removed"
  exit 0
}
df -h / | tail -n 1
case $(uname -s) in
  Linux)
    sudo rm -rf /usr/local/lib/android /usr/share/dotnet /usr/share/swift /opt/ghc /usr/local/.ghcup \
      /opt/hostedtoolcache/CodeQL
    ;;
  Darwin)
    # 只留選用中的 Xcode；其他名稱多半是連到它的連結，比對實際路徑。
    selected=$(cd "$(xcode-select -p)/../.." && pwd -P)
    for app in /Applications/Xcode*.app; do
      [[ $(cd "$app" && pwd -P) == "$selected" ]] || sudo rm -rf "$app"
    done
    ;;
esac
df -h / | tail -n 1
