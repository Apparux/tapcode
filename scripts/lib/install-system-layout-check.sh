#!/usr/bin/env bash
# 用隔離掛載測「沒有 TAP_CODE_PREFIX」的部署。每個寫入目標都被合成路徑覆蓋。
set -euo pipefail
src=$PWD bundle=$1 work=$2
mkdir -p "$work"/{bin,etc/systemd/system,usr-local,lib,lock,root,proc/self,user}
chmod 0755 "$work" "$work/bin"
printf 'root:x:0:0:root:%s/root:/bin/bash\nlayout:x:26000:26000:Layout:%s/user:/bin/bash\n' "$work" "$work" >"$work/etc/passwd"
printf 'root:x:0:\nlayout:x:26000:\nshared:x:26001:layout\n' >"$work/etc/group"
printf 'passwd: files\ngroup: files\n' >"$work/etc/nsswitch.conf"
printf '0::/system.slice/layout-core.service/child\n' >"$work/proc/self/cgroup"
chmod 0755 "$(dirname "$work")" "$bundle"
# 原始碼目錄可能是 0700，測試使用者讀不到：卸載腳本複製一份到工作目錄再執行。
install -m 0755 "$src/scripts/uninstall.sh" "$work/uninstall.sh"
chown 26000:26000 "$work/user"
# Debian 的 awk 透過 /etc/alternatives；掛上合成 /etc 前取得本機工具的實際路徑。
ln -s "$(readlink -f "$(command -v awk)")" "$work/bin/awk"
cat >"$work/bin/systemctl" <<'SH'
#!/bin/bash
set -eu
if [[ ${1:-} == --user ]]; then
  shift
  dir=$XDG_CONFIG_HOME/systemd/user
else
  [[ $EUID == 0 ]] || exit 99
  dir=/etc/systemd/system
fi
unit=$dir/${!#}
printf '%s\n' "$*" >>"$HOME/systemctl.log"
case $1 in
  show)
    if [[ ${2:-} == -p && ${3:-} == MainPID ]]; then cat "$HOME/main-pid" 2>/dev/null || echo 0; exit; fi
    argv=$(sed -n 's/^ExecStart=//p' "$unit")
    exe=${argv%% *}; exe=${exe//\"/}
    work=$(sed -n 's/^WorkingDirectory=//p' "$unit")
    env=$(sed -n 's/^EnvironmentFile=//p' "$unit")
    case ${LAYOUT_OVERRIDE:-} in
      argv) argv="$argv extra";;
      cwd) work=/wrong;;
      env) env=/wrong;;
    esac
    printf 'FragmentPath=%s\nExecStart={ path=%s ; argv[]=%s ; ignore_errors=no ; }\n' "$unit" "$exe" "${argv//\"/}"
    printf 'WorkingDirectory=%s\nEnvironmentFiles=%s\nUser=\nDropInPaths=%s\n' \
      "$work" "${env:+$env (ignore_errors=no)}" '/fixture/50-MemoryHigh.conf';;
  is-active) [[ ! -f $HOME/active ]] || { echo active; exit 0; }; echo inactive; exit 3;;
  is-enabled) [[ ! -f $HOME/enabled ]] || { echo enabled; exit 0; }; echo disabled; exit 1;;
  show-environment) ;;
  daemon-reload) [[ ${LAYOUT_FAIL_RELOAD:-} != 1 ]] || exit 6;;
  disable) rm -f "$HOME/active" "$HOME/enabled";;
  enable) touch "$HOME/enabled";;
  restart|start) touch "$HOME/active";;
  *) exit 99;;
esac
SH
for command in systemd-run journalctl loginctl; do
  printf '#!/bin/sh\nexit 99\n' >"$work/bin/$command"
done
# 健康檢查：有 $HOME/healthz 時當成這個位址有程序回應，內容就是回應本文。
printf '#!/bin/sh\ncat "$HOME/healthz" 2>/dev/null || exit 7\n' >"$work/bin/curl"
chmod 0755 "$work/bin/"*

unshare -m --propagation private bash -s -- "$src" "$bundle" "$work" <<'NS'
set -euo pipefail
src=$1 bundle=$2 work=$3
for pair in etc:/etc usr-local:/usr/local lib:/var/lib lock:/run/lock; do
  dest=${pair#*:}
  mount --bind "$dest" "$dest"
  mount -o remount,bind,ro "$dest"
  mount --bind "$work/${pair%%:*}" "$dest"
done
export PATH="$work/bin:/usr/bin:/bin" HOME=$work/root
export XDG_CONFIG_HOME=$HOME/config XDG_DATA_HOME=$HOME/share XDG_STATE_HOME=$HOME/state
unset TAP_CODE_PREFIX TAP_CODE_TEST_SERVICE_COMMAND
[[ $(command -v systemctl) == "$work/bin/systemctl" ]]
status_is() {
  local expected=$1 result=0
  shift
  "$@" >"$work/out" 2>"$work/err" || result=$?
  [[ $result == "$expected" ]] || { cat "$work/out" "$work/err"; echo "expected $expected, got $result"; exit 1; }
}
install=(bash "$bundle/tap-code" --name layout-core install --no-start)
uninstall=(bash "$work/uninstall.sh" --name layout-core --system)
LAYOUT_FAIL_RELOAD=1 status_is 1 bash "$bundle/tap-code" --name layout-failed install --no-start
(umask 002; status_is 0 "${install[@]}")
[[ -e /etc/systemd/system/layout-core.service && -x /usr/local/bin/layout-core && -d /var/lib/layout-core ]]
status_is 0 "${uninstall[@]}" --dry-run
for change in argv cwd env; do
  LAYOUT_OVERRIDE=$change status_is 1 "${uninstall[@]}" --dry-run
  LAYOUT_OVERRIDE=$change status_is 1 "${install[@]}"
done
# 同名稱但不同啟動目錄或環境檔的覆寫不能觸發停用。
! grep -q '^disable ' "$HOME/systemctl.log"
touch "$HOME/active"
python3 -I - <<'PY'
import sqlite3
with sqlite3.connect('/var/lib/layout-core/tap-code.sqlite3') as db:
    db.execute('CREATE TABLE sessions(data TEXT)')
    db.executemany('INSERT INTO sessions VALUES (?)', [(s,) for s in ('{"status":"running"}','{"status":"exited"}')])
PY
status_is 0 "${uninstall[@]}" --dry-run
grep -Fq '将结束的会话：1 个' "$work/out"
status_is 1 unshare -m --propagation private bash -c '
  mount --bind "$1" /proc || exit 99
  shift
  exec "$@"
' _ "$work/proc" "${uninstall[@]}" --yes --confirm-name layout-core
grep -Fq '请在要卸载的服务之外执行卸载。' "$work/err"
[[ -x /usr/local/bin/layout-core && -e "$HOME/active" ]]
status_is 2 bash "$work/uninstall.sh" --name layout-core --dry-run
# 使用外部工作真正持有的檔案描述符，且不在服務 cgroup 裡。
(
  exec 9<>/run/lock/layout-core-deploy.lock
  flock -n 9
  TAP_CODE_DEPLOY_LOCK_FD=9 LOCKED=1 status_is 0 /usr/local/bin/layout-core \
    --name layout-core uninstall --yes --confirm-name layout-core
)
[[ ! -e /etc/systemd/system/layout-core.service && ! -e /usr/local/bin/layout-core && -d /usr/local/lib/layout-core ]]
[[ -f /var/lib/layout-core-retained/data.json && ! -e "$HOME/active" ]]
(umask 002; status_is 0 "${install[@]}")
# 實例名稱等於舊 Manager 的名稱：單元、程式與狀態目錄都是 Manager 的，任何命令都不能寫入或停掉它。
mgr=/usr/local/lib/layout-core-manager
state=/var/lib/layout-core-manager
mkdir -p "$mgr/release.sample" "$state"
ln -s "$mgr/release.sample" "$mgr/current"
printf '[Service]\nExecStart="%s/current/tap-code-manager" --config "%s/manager.json"\n' "$mgr" "$state" \
  >/etc/systemd/system/layout-core-manager.service
: >"$HOME/systemctl.log"
for args in 'channel preview' 'stop' 'start' "apply $bundle" 'status' 'install --no-start'; do
  # shellcheck disable=SC2086
  status_is 2 bash "$bundle/tap-code" --name layout-core-manager $args
  grep -Fq '不是已安装的执行内核实例' "$work/err"
done
status_is 2 bash "$work/uninstall.sh" --name layout-core-manager --system --yes --confirm-name layout-core-manager
[[ ! -e $state/update-channel && ! -e /etc/layout-core-manager && $(readlink "$mgr/current") == "$mgr/release.sample" ]]
[[ ! -s $HOME/systemctl.log ]]
head -n 1 /etc/systemd/system/layout-core-manager.service | grep -q '^\[Service\]'
rm -rf /etc/systemd/system/layout-core-manager.service "$mgr" "$state"
# 健康檢查只認本服務的主程序：同一連接埠上別的程序回應（pid 不同）時不算成功，並說明連接埠被佔用。
health=(env TAP_CODE_HEALTH_WAIT=2 bash "$bundle/tap-code" --name layout-core start)
echo 222 >"$HOME/main-pid"
printf '{"ok":true,"pid":111}' >"$HOME/healthz"
status_is 1 "${health[@]}"
grep -Fq '已被其他程序占用，layout-core 未能启动' "$work/err"
printf '{"ok":true,"pid":222}' >"$HOME/healthz"
status_is 0 "${health[@]}"
# 舊版後端不回 pid：同一個主程序連續兩次都在運行且有回應才算。
printf '{"ok":true}' >"$HOME/healthz"
status_is 0 "${health[@]}"
rm -f "$HOME/healthz"
status_is 1 "${health[@]}"
! grep -Fq '已被其他程序占用' "$work/err"
rm -f "$HOME/main-pid"
# Manager 過早移除單元、task.json 尚未結案：只有查證服務停用且 MainPID=0 才能續作。
mgr=/usr/local/lib/layout-core-manager
state=/var/lib/layout-core-manager
mkdir -p "$mgr" "$state"
printf '{"name":"layout-core","system":true,"stateDir":"%s","assetsDir":"%s/current/manage","installer":"%s/current/install-backend.sh","coreDir":"/usr/local/lib/layout-core"}\n' "$state" "$mgr" "$mgr" >"$state/manager.json"
printf '{"job":{"state":"running"}}\n' >"$state/task.json"
touch "$HOME/active"
status_is 1 "${install[@]}"
[[ -e $state/task.json ]]
rm "$HOME/active" "$HOME/enabled"
status_is 0 "${install[@]}"
[[ ! -e $mgr && ! -e $state ]]

# 測試使用者不一定能進入原始碼目錄。
cd "$work"
export HOME=$work/user XDG_CONFIG_HOME=$work/user/config XDG_DATA_HOME=$work/user/share XDG_STATE_HOME=$work/user/state
export XDG_RUNTIME_DIR=$work/user/run
mkdir -p "$XDG_RUNTIME_DIR"
chown 26000:26000 "$XDG_RUNTIME_DIR"
as_user=(setpriv --reuid=26000 --regid=26000 --clear-groups)
status_is 0 "${as_user[@]}" "${install[@]}"
[[ -e $XDG_CONFIG_HOME/systemd/user/layout-core.service && -d $XDG_DATA_HOME/layout-core/data ]]
release=$(readlink -f "$XDG_DATA_HOME/layout-core/current")
chmod g+w "$release/release.json"
user_uninstall=("${as_user[@]}" bash "$work/uninstall.sh" --name layout-core)
status_is 0 "${user_uninstall[@]}" --dry-run
chgrp 26001 "$release/release.json"
status_is 1 "${user_uninstall[@]}" --dry-run
chgrp 26000 "$release/release.json"
status_is 2 "${user_uninstall[@]}" --system --dry-run
status_is 0 "${user_uninstall[@]}" --yes --confirm-name layout-core
[[ -f $XDG_STATE_HOME/layout-core-retained/data.json && ! -e $XDG_CONFIG_HOME/systemd/user/layout-core.service ]]
echo 'PASS 非前缀版面：system/user 路径、有效 systemd 字段、cgroup、继承部署锁、会话数量与私人群组权限'
NS
