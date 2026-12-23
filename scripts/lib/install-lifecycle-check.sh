#!/usr/bin/env bash
# 全程採用隔離服務命令、假 HOME 與合成 Manager。只用真正 Core 測憑據及資料庫。
set -euo pipefail
if [[ ${TAP_CODE_TEST_WITHOUT_TTY:-} != 1 ]]; then
  export TAP_CODE_TEST_WITHOUT_TTY=1
  exec setsid --wait bash "$0" "$@" </dev/null
fi
unset TAP_CODE_SESSION
binary=$1 bundle=$2
# 測試會發佈含除錯版後端（數百 MB）的發佈包：暫存放在磁碟上的 /var/tmp，不放 tmpfs 的 /tmp。
work=$(mktemp -d "${TAP_CODE_TEST_TMP:-/var/tmp}/tap-code-lifecycle.XXXXXX")
trap 'rm -rf "$work"' EXIT
export HOME=$work/home
mkdir -p "$HOME" "$work/bin"
export XDG_CONFIG_HOME=$HOME/config XDG_DATA_HOME=$HOME/share XDG_STATE_HOME=$HOME/state
source scripts/manager/fixtures/layout.sh
ok() { printf 'PASS %s\n' "$1"; }
status_is() {
  local expected=$1 actual=0
  shift
  "$@" >"$work/out" 2>"$work/err" || actual=$?
  if [[ $actual != "$expected" ]]; then
    printf 'expected %s, got %s\n' "$expected" "$actual" >&2
    cat "$work/out" "$work/err" >&2
    exit 1
  fi
}
new_prefix() { export TAP_CODE_PREFIX=$work/$1; mkdir -p "$TAP_CODE_PREFIX"; }
install_core() { bash "$bundle/tap-code" --name tap-code install "$@"; }
uninstall() { bash scripts/uninstall.sh "$@"; }
confirm=(--name tap-code --yes --confirm-name tap-code)

new_prefix absent
status_is 0 uninstall --dry-run
grep -q '未发现此实例' "$work/out"
[[ -z $(ls -A "$TAP_CODE_PREFIX") ]]
status_is 2 uninstall --yes --confirm-name tap-code
status_is 2 uninstall --name tap-code --yes --confirm-name other
ok '无安装与错误的非交互确认均不改变文件'

new_prefix with-core
P=$TAP_CODE_PREFIX
status_is 0 install_core --no-start --listen 127.0.0.1:3998
current=$(readlink "$P/tap-code/current")
printf '# 既有设置\nTAP_CODE_APP_LISTEN=127.0.0.1:3997\nTAP_CODE_MANAGER_STATE_ROOT=/fixture\n' >> "$P/conf/server.env"
manager_fixture "$P" tap-code user
manager_fixture "$P" tap-code system
: >"$P/systemctl.log"
status_is 0 install_core --listen 127.0.0.1:4000 --origin https://ignored.invalid
grep -Fq '未应用 --listen 或 --origin' "$work/err"
[[ $(readlink "$P/tap-code/current") == "$current" && ! -e $P/systemd/tap-code-manager.service ]]
[[ -f $P/systemd-system/tap-code-manager.service && -f $P/manager-lib/tap-code-frontend/index.html ]]
grep -Fxq 'TAP_CODE_LISTEN=127.0.0.1:3998' "$P/conf/server.env"
grep -Fxq 'TAP_CODE_APP_LISTEN=127.0.0.1:3997' "$P/conf/server.env"
! grep -q '^TAP_CODE_MANAGER_STATE_ROOT=' "$P/conf/server.env"
! grep -q 'restart tap-code.service\|enable --quiet tap-code.service' "$P/systemctl.log"
status_is 2 install_core --app-listen off --no-start
grep -Fxq 'TAP_CODE_APP_LISTEN=127.0.0.1:3997' "$P/conf/server.env"
# 確認只能來自控制終端，清理時保留原權限與註解。
python3 -I - "$bundle/tap-code" "$P" <<'PY'
import errno, os, pty, select, signal, sys, time
from pathlib import Path
prefix=Path(sys.argv[2])
env=prefix/'conf/server.env'
old='TAP_CODE_APP_LISTEN=127.0.0.1:3997\n'
def close_old(flags, answer, expected):
    pid,fd=pty.fork()
    if pid==0:
        os.execvp('bash',['bash',sys.argv[1],'--name','tap-code','install','--app-listen','off',*flags])
    sent=False; output=b''; end=time.monotonic()+15
    try:
        while select.select([fd],[],[],max(0,end-time.monotonic()))[0]:
            try:
                block=os.read(fd,4096)
            except OSError as e:
                if e.errno==errno.EIO:
                    break
                raise
            if not block or time.monotonic()>=end:
                break
            output+=block
            if not sent and '关闭旧入口'.encode() in output:
                os.write(fd,answer); sent=True
        done,status=os.waitpid(pid,os.WNOHANG)
        while not done and time.monotonic()<end:
            time.sleep(.02)
            done,status=os.waitpid(pid,os.WNOHANG)
        assert done and sent and os.waitstatus_to_exitcode(status)==expected, output.decode(errors='replace')
    finally:
        os.close(fd)
        try:
            if os.waitpid(pid,os.WNOHANG)[0]==0:
                os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
        except ChildProcessError:
            pass
close_old([],b'other\n',2)
assert old in env.read_text()
close_old(['--no-start'],b'tap-code\n',0)
assert old not in env.read_text()
with env.open('a') as stream:
    stream.write(old)
sentinel=prefix/'old-listener'; sentinel.touch()
close_old([],b'tap-code\n',1)
assert old in env.read_text()
sentinel.unlink()
close_old([],b'tap-code\n',0)
PY
! grep -q '^TAP_CODE_APP_LISTEN=' "$P/conf/server.env"
grep -Fxq '# 既有设置' "$P/conf/server.env"
[[ $(stat -c %a "$P/conf/server.env") == 600 ]]
ok '既有或接管的 Core 不重启，不变更入口；另一个 scope 与旧网页代理保留'

new_prefix manager-only
P=$TAP_CODE_PREFIX
manager_fixture "$P" tap-code user
touch "$P/unhealthy"
status_is 1 install_core
[[ -e $P/systemd/tap-code-manager.service && -e $P/manager-state/tap-code-manager/token ]]
status_is 1 install_core
[[ -e $P/conf/.install-pending && -e $P/systemd/tap-code-manager.service ]]
rm "$P/unhealthy"
status_is 0 install_core --no-start
[[ -e $P/systemd/tap-code-manager.service && -e $P/conf/.install-pending ]]
grep -Fxq '执行内核未运行，暂时保留旧服务管理器。请执行 tap-code start，确认可访问后再次运行安装脚本。' "$work/out"
status_is 0 install_core
[[ ! -e $P/systemd/tap-code-manager.service && -e $P/systemd/tap-code.service ]]
[[ ! -e $P/conf/.install-pending ]]
! grep -q '3199\|not-imported.invalid\|TAP_CODE_MANAGER_STATE_ROOT' "$P/conf/server.env"
ok '只有 Manager 时失败保留旧服务，恢复健康后继续迁移'

new_prefix busy
P=$TAP_CODE_PREFIX
manager_fixture "$P" tap-code user
printf '{"job":{"state":"running"}}\n' >"$P/manager-state/tap-code-manager/task.json"
status_is 1 install_core
status_is 1 uninstall "${confirm[@]}"
[[ ! -e $P/tap-code && -e $P/systemd/tap-code-manager.service && ! -e $P/systemctl.log ]]
printf '{"job":{"state":"done"}}\n' >"$P/manager-state/tap-code-manager/task.json"
touch "$P/manager-state/tap-code-manager/foreign"
status_is 1 uninstall "${confirm[@]}"
[[ ! -e $P/systemctl.log ]]
rm "$P/manager-state/tap-code-manager/foreign" "$P/manager-lib/tap-code-manager/current"
ln -s "$HOME" "$P/manager-lib/tap-code-manager/current"
status_is 1 uninstall "${confirm[@]}"
[[ ! -e $P/systemctl.log ]]
ok '拒绝忙碌、未知文件与不符合的链接'

new_prefix identity
P=$TAP_CODE_PREFIX
manager_fixture "$P" tap-code user
cat >"$P/fake-systemctl" <<'SH'
#!/bin/sh
case "$1" in
  show)
    printf 'FragmentPath=%s/foreign.service\nExecStart={ path=/unrelated ; }\n' "$TAP_CODE_PREFIX";;
  *) touch "$TAP_CODE_PREFIX/changed";;
esac
SH
chmod +x "$P/fake-systemctl"
TAP_CODE_TEST_SERVICE_COMMAND="$P/fake-systemctl" status_is 1 uninstall "${confirm[@]}"
[[ -f $P/systemd/tap-code-manager.service && ! -e $P/changed ]]
ok '磁盘单元与实际 systemd 定义不符时不执行卸载'

new_prefix scope
P=$TAP_CODE_PREFIX
manager_fixture "$P" tap-code user
manager_fixture "$P" tap-code system
status_is 0 uninstall "${confirm[@]}" --system
[[ ! -e $P/systemd-system/tap-code-manager.service && -e $P/systemd/tap-code-manager.service ]]
status_is 0 uninstall "${confirm[@]}"
[[ ! -e $P/systemd/tap-code-manager.service && -e $P/manager-lib/tap-code-frontend/index.html ]]
ok '只有 Manager 时公开卸载器可按 scope 清理'

new_prefix parallel
P=$TAP_CODE_PREFIX
install_core --no-start >"$work/install.a" 2>&1 & pa=$!
install_core --no-start >"$work/install.b" 2>&1 & pb=$!
wait "$pa"
wait "$pb"
[[ $(find "$P/tap-code/releases" -mindepth 1 -maxdepth 1 -type d | wc -l) == 1 ]]
[[ ! -e $P/data/tap-code.sqlite3 ]]
ok '并行安装只发布一次；无控制终端不创建数据库或凭据'

new_prefix interrupted
P=$TAP_CODE_PREFIX
status_is 0 install_core --no-start
current=$(readlink "$P/tap-code/current")
rm "$P/systemd/tap-code.service" "$P/bin/tap-code"
touch "$P/conf/.install-pending"
status_is 0 install_core --no-start
[[ -e $P/systemd/tap-code.service && -L $P/bin/tap-code && ! -e $P/conf/.install-pending ]]
[[ $(readlink "$P/tap-code/current") == "$current" ]]
ok '发布完成、服务尚未登记时中断，可接续而不再发布'

new_prefix retain
P=$TAP_CODE_PREFIX
status_is 0 install_core --no-start
custom=$P/custom-data
mv "$P/data" "$custom"
printf 'TAP_CODE_DATA_DIR=%s\n' "$custom" >>"$P/conf/server.env"
sed -i "s|$P/data|$custom|g" "$P/systemd/tap-code.service"
"$binary" --data-dir "$custom" token list >/dev/null
mkdir -p "$P/project"
touch "$P/project/sentinel" "$custom/plugins/sentinel"
: >"$P/systemctl.log"
status_is 0 uninstall --dry-run
[[ ! -s $P/systemctl.log && ! -e $P/state ]]
grep -Fq "$custom" "$work/out"
status_is 2 uninstall
# 沒有終端只說明這一點，不接著說「确认不符」。
grep -Fq '没有控制终端，未更改本机。' "$work/err"
! grep -Fq '确认不符' "$work/err"
# 有終端但輸入不符：只說「确认不符」，不改本機。
python3 -I - "$PWD/scripts/uninstall.sh" <<'PY'
import errno, os, pty, select, signal, sys, time
pid,fd=pty.fork()
if pid==0:
    os.execvp('bash',['bash',sys.argv[1]])
sent=False; output=b''; end=time.monotonic()+15
try:
    while select.select([fd],[],[],max(0,end-time.monotonic()))[0]:
        try:
            block=os.read(fd,4096)
        except OSError as e:
            if e.errno==errno.EIO:
                break
            raise
        if not block:
            break
        output+=block
        if not sent and '以确认'.encode() in output:
            os.write(fd,b'other\n'); sent=True
    done,status=os.waitpid(pid,os.WNOHANG)
    while not done and time.monotonic()<end:
        time.sleep(.02)
        done,status=os.waitpid(pid,os.WNOHANG)
    text=output.decode(errors='replace')
    assert done and sent and os.waitstatus_to_exitcode(status)==2, text
    assert '确认不符，未更改本机。' in text and '没有控制终端' not in text, text
finally:
    os.close(fd)
    try:
        if os.waitpid(pid,os.WNOHANG)[0]==0:
            os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
    except ChildProcessError:
        pass
PY
[[ ! -s $P/systemctl.log && -e $P/systemd/tap-code.service ]]
status_is 2 bash "$P/bin/tap-code" uninstall --yes --confirm-name tap-code
# 宣稱借用部署鎖卻沒有 fd 9：給出說明，不印原始錯誤，不改本機。
(
  exec 9>&-
  TAP_CODE_DEPLOY_LOCK_FD=9 LOCKED=1 status_is 1 bash "$P/bin/tap-code" --name tap-code uninstall --yes --confirm-name tap-code
)
grep -Fq '未收到继承的部署锁（文件描述符 9），未更改本机。' "$work/err"
! grep -q 'Errno' "$work/err"
[[ -e $P/systemd/tap-code.service && -e $P/conf/server.env ]]
# 與 Linux 外部工作同樣持有 fd 9，確認卸載執行器與工作共用同一把部署鎖。
(
  exec 9<>"$P/tap-code-deploy.lock"
  flock -n 9
  TAP_CODE_DEPLOY_LOCK_FD=9 LOCKED=1 status_is 0 bash "$P/bin/tap-code" --name tap-code uninstall --yes --confirm-name tap-code
)
receipt=$P/state/tap-code-retained/data.json
[[ ! -e $P/systemd/tap-code.service && ! -e $P/conf/server.env && ! -e $P/bin/tap-code ]]
[[ -f $custom/plugins/sentinel && -f $receipt && $(stat -c %a "$receipt") == 600 ]]
status_is 0 install_core --no-start
grep -Fxq "TAP_CODE_DATA_DIR=$custom" "$P/conf/server.env"
status_is 0 uninstall "${confirm[@]}"
ln -s "$P/project" "$custom/outside"
status_is 1 uninstall "${confirm[@]}" --purge
rm "$custom/outside"
mkdir -p "$P/other"
printf 'UNRELATED=1\n' >"$P/other/server.env"
chmod 0666 "$P/other/server.env"
status_is 0 uninstall "${confirm[@]}" --purge --dry-run
printf 'TAP_CODE_DATA_DIR=%s\n' "$custom" >"$P/other/server.env"
status_is 1 uninstall "${confirm[@]}" --purge
rm "$P/other/server.env"
mv "$custom" "$custom.old"; mkdir "$custom"
status_is 1 uninstall "${confirm[@]}" --purge
rmdir "$custom"; mv "$custom.old" "$custom"
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $custom && ! -e $receipt && -e $P/project/sentinel ]]
status_is 0 uninstall "${confirm[@]}" --purge
ok '只列计划、拒绝无终端、重装定位、拒绝共用与替换、确认后只清除本实例数据'

new_prefix receipts
P=$TAP_CODE_PREFIX
(umask 002; status_is 0 install_core --no-start)
"$binary" --data-dir "$P/data" token list >/dev/null
operation=$P/tap-code/service-operations/$(printf '%064x' 1)
install -d -m 0700 "${operation%/*}" "$operation"
mkdir -p "$P/tap-code/pending/.0.1.1.tmp" "$P/tap-code/releases/.20261209T000000Z-0.1.1"
touch "$P/tap-code/pending/.0.1.1.tar.gz"
for name in request binding admitted state abort release unit live.lock worker; do
  (umask 077; : >"$operation/$name")
done
chmod 0755 "$operation"
status_is 1 uninstall --dry-run
chmod 0700 "$operation"
chmod 0755 "${operation%/*}"
status_is 1 install_core --no-start
chmod 0700 "${operation%/*}"
# 外部工作與 Core 寫到一半的暫存照精確名稱接受，其他名稱仍然阻擋。
failed=.failed-0123abcd-4567-89ab-cdef-0123456789ab
(umask 077; touch "$operation/state.new" "$operation/$failed")
touch "$operation/foreign" "$operation/.failed-123"
status_is 1 uninstall --dry-run
grep -Fq "$operation/foreign" "$work/err"
grep -Fq "$operation/.failed-123" "$work/err"
! grep -Fq "$operation/state.new" "$work/err"
! grep -Fq "$operation/$failed" "$work/err"
status_is 1 install_core --no-start
rm "$operation/foreign" "$operation/.failed-123"
status_is 0 uninstall --dry-run
grep -Fxq "  $operation/state.new" "$work/out"
grep -Fxq "  $operation/$failed" "$work/out"
status_is 0 install_core --no-start
rm "$operation/state"
ln -s "$HOME" "$operation/state"
status_is 1 uninstall "${confirm[@]}" --purge
rm "$operation/state"
touch "$operation/state"
status_is 0 uninstall "${confirm[@]}"
grep -Fq '用于通过 SSH 查看停止或卸载的结果' "$work/out"
[[ -f $operation/state && ! -e $P/tap-code/pending && ! -e $P/tap-code/releases ]]
[[ ! -e $operation/state.new && ! -e $operation/$failed && -f $operation/request ]]
(umask 002; status_is 0 install_core --no-start)
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $P/tap-code/service-operations ]]
install -d -m 0700 "${operation%/*}" "$operation"
touch "$operation/state"
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $P/tap-code/service-operations ]]
ok 'umask 002 可卸载及重装；只清理受管暂存，按精确白名单保留或清除维护收据'

new_prefix params
status_is 2 uninstall --name '' --dry-run
status_is 2 bash "$bundle/tap-code" --name '' uninstall --dry-run
# 保留結尾只擋新裝；不存在的這類實例卸載時無事可做，已存在的仍可操作。
for name in name-manager name-retained name-frontend; do
  status_is 0 uninstall --name "$name" --dry-run
  grep -q '未发现此实例' "$work/out"
  status_is 0 bash "$bundle/tap-code" --name "$name" uninstall --dry-run
  status_is 2 bash "$bundle/tap-code" --name "$name" install --no-start
  grep -Fq '不能以 -manager、-retained、-frontend 结尾' "$work/err"
  [[ ! -e $TAP_CODE_PREFIX/$name && ! -e $TAP_CODE_PREFIX/systemd/$name.service ]]
done
status_is 2 uninstall --name a --name b --dry-run
status_is 2 bash "$bundle/tap-code" --name a --name b uninstall --dry-run
status_is 2 install_core --listen localhost:3001
grep -Fxq 'tap-code: 监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。' "$work/err"
for listen in 0.0.0.0:3001 '[::]:3001' 127.0.0.1:70000 docker:-bad; do
  status_is 2 install_core --listen "$listen"
  grep -Fxq 'tap-code: 监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。' "$work/err"
done
status_is 0 bash "$bundle/tap-code" uninstall --help
grep -q '^用法：tap-code uninstall ' "$work/out"
! grep -q '\[--name\|--system' "$work/out"
mkdir "$work/shadow"
printf 'raise RuntimeError("shadowed")\n' >"$work/shadow/argparse.py"
(cd "$work/shadow"; status_is 0 bash "$OLDPWD/scripts/uninstall.sh" --help)
ok '名称、地址与退出码相符，CLI 卸载说明及隔离的 Python 模块导入'

new_prefix reserved
P=$TAP_CODE_PREFIX
# 相撞：以舊服務管理器的名稱執行其他命令，一律退出 2，不改任何檔案、不呼叫服務管理。
manager_fixture "$P" tap-code user
# 只測腳本行為：用假後端的小發佈包，不複製數百 MB 的真後端；apply 用另一個版本號，不與 install
# 在同一秒發佈出相同的版本 ID。
small_bundle() {
  mkdir -p "$1"
  find "$bundle" -mindepth 1 -maxdepth 1 ! -name tap-code-server -exec cp -a {} "$1/" \;
  printf '#!/bin/sh\necho "tap-code-server %s"\n' "$2" >"$1/tap-code-server"
  chmod 755 "$1/tap-code-server"
  python3 -I - "$1/release.json" "$2" <<'PY'
import json, sys
path, version = sys.argv[1:]
with open(path) as f:
    release = json.load(f)
release['version'] = version
with open(path, 'w') as f:
    json.dump(release, f, indent=2)
PY
}
small_bundle "$work/apply-bundle" 9.9.2
: >"$P/systemctl.log"
snapshot() { (cd "$P" && find . -path ./systemctl.log -prune -o -printf '%p %y %m %s %l\n' | sort; find . -type f ! -name systemctl.log -exec sha256sum {} + | sort); }
before=$(snapshot)
for args in 'channel preview' 'channel' "apply $work/apply-bundle" 'stop' 'start' 'restart' 'status' 'logs' 'token list' 'install --no-start' 'uninstall --dry-run'; do
  # shellcheck disable=SC2086
  status_is 2 bash "$bundle/tap-code" --name tap-code-manager $args
  grep -Fq '名称 tap-code-manager 不是已安装的执行内核实例' "$work/err" || { echo "$args"; cat "$work/err"; exit 1; }
done
status_is 2 uninstall --name tap-code-manager --dry-run
status_is 2 uninstall --name tap-code-manager --yes --confirm-name tap-code-manager
grep -Fq '名称 tap-code-manager 不是已安装的执行内核实例' "$work/err"
[[ "$(snapshot)" == "$before" && ! -s $P/systemctl.log ]]
# 正向：已存在、帶保留結尾的執行內核實例（舊版允許時安裝）仍可操作。
small_bundle "$work/old-bundle" 9.9.1
sed 's/^check_reserved_name "\$command"$/:/' "$bundle/tap-code" >"$work/old-bundle/tap-code"
! grep -q '^check_reserved_name "\$command"$' "$work/old-bundle/tap-code"
status_is 0 bash "$work/old-bundle/tap-code" --name keep-manager install --no-start
for args in 'status' 'channel preview' 'channel' "apply $work/apply-bundle" 'stop' 'install --no-start' 'uninstall --dry-run'; do
  # shellcheck disable=SC2086
  status_is 0 bash "$bundle/tap-code" --name keep-manager $args
done
[[ $(cat "$P/data/update-channel") == preview ]]
status_is 0 uninstall --name keep-manager --yes --confirm-name keep-manager
[[ ! -e $P/systemd/keep-manager.service && -f $P/state/keep-manager-retained/data.json ]]
[[ -f $P/systemd/tap-code-manager.service ]]
ok '保留结尾：旧服务管理器的名称一律拒绝且不改文件，已有的执行内核实例仍可操作'

# Mac（launchd 分支）的保留名稱核對：前綴模式走不到，改用假 uname、假 launchctl 與假 HOME，以非 root 執行。
mac=$work/mac-reserved
mkdir -p "$mac/bin"
printf '#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; *) echo Darwin;; esac\n' >"$mac/bin/uname"
printf '#!/bin/sh\necho "launchctl $*" >>"$HOME/launchctl.log"\nexit 1\n' >"$mac/bin/launchctl"
install -m 0755 "$bundle/tap-code" "$mac/tap-code"
chmod 0755 "$mac/bin/uname" "$mac/bin/launchctl"
mac_case() { # $1 marked|unmarked
  local home=$mac/$1 link
  link=$home/.local/bin/keep-manager
  mkdir -p "$home/Library/LaunchAgents" "$home/.local/share/keep-manager/releases/v1" "$home/.local/bin"
  printf '{\n  "version": "0.1.0",\n  "channel": "stable"\n}\n' >"$home/.local/share/keep-manager/releases/v1/release.json"
  ln -s releases/v1 "$home/.local/share/keep-manager/current"
  ln -s "$mac/tap-code" "$link"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    [[ $1 != marked ]] || echo '<!-- Managed by tap-code (keep-manager); install and update rewrite this file. -->'
    echo '<plist version="1.0"><dict><key>Label</key><string>com.tap-code.keep-manager</string>'
    echo "<key>ProgramArguments</key><array><string>/bin/bash</string><string>$link</string><string>--name</string><string>keep-manager</string><string>run</string></array>"
    echo '</dict></plist>'
  } >"$home/Library/LaunchAgents/com.tap-code.keep-manager.plist"
}
mac_case marked
mac_case unmarked
as_mac=()
if [[ $EUID -eq 0 ]]; then
  command -v setpriv >/dev/null && as_mac=(setpriv --reuid=65534 --regid=65534 --clear-groups)
  chmod 0755 "$work"
  chown -R 65534:65534 "$mac"
fi
if [[ $EUID -ne 0 || ${#as_mac[@]} -gt 0 ]]; then
  for variant in marked unmarked; do
    expected=0; [[ $variant == marked ]] || expected=2
    (
      unset TAP_CODE_PREFIX
      export HOME=$mac/$variant XDG_CONFIG_HOME= XDG_DATA_HOME= XDG_STATE_HOME= PATH="$mac/bin:$PATH"
      status_is "$expected" ${as_mac[@]+"${as_mac[@]}"} bash "$mac/tap-code" --name keep-manager channel
    )
    if [[ $variant == marked ]]; then
      grep -Fxq stable "$work/out"
    else
      grep -Fq '名称 keep-manager 不是已安装的执行内核实例' "$work/err"
    fi
    [[ ! -e $mac/$variant/launchctl.log ]]
  done
  ok 'Mac 本机部署：有标记的 LaunchAgent 可操作，没有标记的保留名称拒绝'
else
  echo '已略过 Mac 保留名称检查（root 下需要 setpriv）。'
fi

new_prefix port
P=$TAP_CODE_PREFIX
# 健康檢查的回應來自別的程序（連接埠被佔用）：新裝回 1、說明原因、不發首次憑據；換一個 --listen 重跑才完成。
touch "$P/foreign"
status_is 1 install_core
grep -Fq '监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。请重新运行安装并用 --listen 指定其他地址' "$work/err"
! grep -q '凭据\|未通过健康检查。请检查' "$work/out" "$work/err"
[[ -e $P/conf/.install-pending && ! -e $P/data/tap-code.sqlite3 ]]
rm "$P/foreign"
status_is 0 install_core --listen 127.0.0.1:3061
grep -Fq '此实例尚未成功启动，已应用新的 --listen 或 --origin。' "$work/out"
grep -Fxq 'TAP_CODE_LISTEN=127.0.0.1:3061' "$P/conf/server.env"
[[ ! -e $P/conf/.install-pending ]]
ok '端口被占用时安装失败且不发首次凭据，换地址重跑可完成'

new_prefix purge-wal
P=$TAP_CODE_PREFIX
# 停機後仍留著 WAL（舊版執行內核正常停止時不寫回）：卸載引擎自己寫回再清除，只刪本實例的資料。
leave_wal() {
  python3 -I - "$1/tap-code.sqlite3" <<'PY'
import os, sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute('PRAGMA journal_mode=WAL')
conn.execute('PRAGMA wal_autocheckpoint=0')
for index in range(200):
    conn.execute('INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)', (f'wal.{index}', 'x'*2000))
conn.commit()
# 不關閉連線就結束，WAL 留在磁碟上。
os._exit(0)
PY
  (( $(stat -c %s "$1/tap-code.sqlite3-wal") > 32 ))
}
mkdir -p "$P/project" "$P/other-data"
touch "$P/project/sentinel" "$P/other-data/sentinel"
status_is 0 install_core --no-start
"$binary" --data-dir "$P/data" token list >/dev/null
leave_wal "$P/data"
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $P/data && ! -e $P/state/tap-code-retained && ! -e $P/tap-code && ! -e $P/tap-code-deploy.lock ]]
[[ -f $P/project/sentinel && -f $P/other-data/sentinel ]]
# 先一般卸載（留下 WAL 與定位記錄），再 purge。
status_is 0 install_core --no-start
"$binary" --data-dir "$P/data" token list >/dev/null
leave_wal "$P/data"
status_is 0 uninstall "${confirm[@]}"
! grep -Fq "$P/tap-code/pending" "$work/out"
[[ -f $P/state/tap-code-retained/data.json && -s $P/data/tap-code.sqlite3-wal ]]
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $P/data && ! -e $P/state/tap-code-retained && ! -e $P/tap-code && -f $P/other-data/sentinel ]]
# 寫回失敗（另一個程序開著讀取交易）時拒絕刪除、恢復服務，也不多留一份定位記錄。
status_is 0 install_core --no-start
"$binary" --data-dir "$P/data" token list >/dev/null
leave_wal "$P/data"
python3 -I - "$P/data/tap-code.sqlite3" "$work/reader.ready" <<'PY' &
import sqlite3, sys, time, pathlib
conn = sqlite3.connect(sys.argv[1], isolation_level=None)
conn.execute('BEGIN')
conn.execute('SELECT COUNT(*) FROM settings').fetchone()
pathlib.Path(sys.argv[2]).touch()
time.sleep(60)
PY
reader=$!
for _ in $(seq 1 100); do [[ -e $work/reader.ready ]] && break; sleep 0.1; done
status_is 1 uninstall "${confirm[@]}" --purge
kill "$reader"; wait "$reader" 2>/dev/null || true
grep -Fq '数据库仍有待保存的记录，未能写回主数据库' "$work/err"
[[ -f $P/data/tap-code.sqlite3 && -f $P/systemd/tap-code.service && ! -e $P/state/tap-code-retained ]]
status_is 0 uninstall "${confirm[@]}" --purge
[[ ! -e $P/data && ! -e $P/tap-code ]]
ok '停机后留有 WAL 时，一次 purge 与先卸载再 purge 都能完成；写回失败时恢复且不多留定位记录'

new_prefix holder
P=$TAP_CODE_PREFIX
status_is 0 install_core --no-start
python3 -I - "$P" "$PWD/scripts/uninstall.sh" "$binary" <<'PY'
import hashlib, json, os, select, signal, socket, subprocess, sys, threading
from pathlib import Path
prefix, script, binary = sys.argv[1:]
data = Path(prefix)/'data'; unit = Path(prefix)/'systemd/tap-code.service'
folder = data/'holders'; folder.mkdir()
sid = '00000000-0000-4000-8000-000000000001'
path = folder/(sid+'.sock')
if len(os.fsencode(path)) > 107:
    path = Path('/tmp')/f'tap-code-{os.getuid()}'/hashlib.sha256(os.fsencode(folder)).hexdigest()[:16]/path.name
command = ['bash',script,'--name','tap-code','--yes','--confirm-name','tap-code']
# 不相容的 socket 應在停用前拒絕，不能靠複製卸載器的訊框來證明成功路徑。
path.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
with socket.socket(socket.AF_UNIX) as sock:
    sock.settimeout(5); sock.bind(str(path)); sock.listen()
    def invalid():
        conn,_ = sock.accept()
        with conn:
            conn.recv(128)
    thread=threading.Thread(target=invalid)
    thread.start()
    result=subprocess.run(command,capture_output=True,timeout=10)
    thread.join(6)
    assert result.returncode==1 and unit.exists()
    assert b'disable --now' not in (Path(prefix)/'systemctl.log').read_bytes()
path.unlink()
# 真正的 holder 讀自己的 spec、建立 PTY 並回應；只在失敗時才用 PID 清理這次啟動的測試程序。
spec={'program':'/bin/sleep','args':['3171'],'cwd':prefix,'env':[],'env_remove':[],'cols':80,'rows':24,'meta':None}
proc=subprocess.Popen([binary,'--data-dir',str(data),'hold',sid],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
child=None
try:
    proc.stdin.write(json.dumps(spec).encode()); proc.stdin.close()
    assert select.select([proc.stdout],[],[],10)[0],'保管程序未就緒'
    child=int(proc.stdout.readline().split()[1]); assert path.is_socket()
    result=subprocess.run(command,capture_output=True,timeout=25)
    assert result.returncode==0, result.stderr.decode()
    assert proc.wait(timeout=5)==0 and not path.exists() and not unit.exists()
    try:
        os.kill(child,0)
    except ProcessLookupError:
        child=None
    assert child is None,'测试会话仍在运行'
finally:
    if child:
        try: os.kill(child,signal.SIGKILL)
        except ProcessLookupError: pass
    if proc.poll() is None:
        proc.kill(); proc.wait(timeout=5)
    path.unlink(missing_ok=True)
    if path.parent != folder:
        path.parent.rmdir()
assert data.is_dir()
PY
ok '以真实保管程序验证退出；协议身份不符时不停止服务'

new_prefix mac
P=$TAP_CODE_PREFIX
cat >"$work/bin/uname" <<'SH'
#!/bin/sh
case "$1" in -s) echo Darwin;; -m) echo arm64;; esac
SH
chmod +x "$work/bin/uname"
mkdir -p "$P/LaunchAgents" "$P/bin" "$P/tap-code/releases/v1" "$P/conf" "$P/data"
cp "$bundle/release.json" "$P/tap-code/releases/v1/release.json"
for name in tap-code tap-code-server; do
  printf '#!/bin/sh\nexit 0\n' >"$P/tap-code/releases/v1/$name"
  chmod +x "$P/tap-code/releases/v1/$name"
done
ln -s releases/v1 "$P/tap-code/current"
ln -s "$P/tap-code/current/tap-code" "$P/bin/tap-code"
python3 -I - "$P" <<'PY'
from pathlib import Path
import plistlib, sys
p=Path(sys.argv[1]); label='com.tap-code.tap-code'
(p/'LaunchAgents'/(label+'.plist')).write_bytes(plistlib.dumps({'Label':label,'WorkingDirectory':str(p/'data'),'ProgramArguments':['/bin/bash',str(p/'bin/tap-code'),'--name','tap-code','run']}))
PY
export PATH="$work/bin:$PATH"
status_is 2 uninstall "${confirm[@]}" --system
# 舊 App 記號存在時，不能當普通 LaunchAgent 刪除。
touch "$P/conf/service-app"
status_is 1 uninstall "${confirm[@]}"
rm "$P/conf/service-app"
cat >"$P/fake-launchctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$TAP_CODE_PREFIX/launchctl.log"
case "$1" in
  print) if [ ! -f "$TAP_CODE_PREFIX/stopped" ]; then exit 0; fi; echo 'Could not find service' >&2; exit 113;;
  bootout) touch "$TAP_CODE_PREFIX/stopped";;
  *) exit 1;;
esac
SH
chmod +x "$P/fake-launchctl"
TAP_CODE_TEST_SERVICE_COMMAND="$P/fake-launchctl" status_is 0 uninstall "${confirm[@]}"
grep -q '^bootout gui/' "$P/launchctl.log"
[[ ! -e $P/LaunchAgents/com.tap-code.tap-code.plist && -d $P/data ]]
ok 'Mac 模拟 LaunchAgent 可卸载，拒绝系统级和旧 App 托管'

# launchctl bootout 回來後工作還要一下才消失（實測約 0.5 秒）：卸載要等到消失，不能立刻判成失敗。
mac_agent() {
  rm -f "$P/stopped" "$P/prints" "$P/launchctl.log"
  mkdir -p "$P/tap-code/releases/v1"
  cp "$bundle/release.json" "$P/tap-code/releases/v1/release.json"
  for name in tap-code tap-code-server; do
    printf '#!/bin/sh\nexit 0\n' >"$P/tap-code/releases/v1/$name"
    chmod +x "$P/tap-code/releases/v1/$name"
  done
  ln -sfn releases/v1 "$P/tap-code/current"
  ln -sfn "$P/tap-code/current/tap-code" "$P/bin/tap-code"
  mkdir -p "$P/conf"
  python3 -I - "$P" <<'PY'
from pathlib import Path
import plistlib, sys
p=Path(sys.argv[1]); label='com.tap-code.tap-code'
(p/'LaunchAgents'/(label+'.plist')).write_bytes(plistlib.dumps({'Label':label,'WorkingDirectory':str(p/'data'),'ProgramArguments':['/bin/bash',str(p/'bin/tap-code'),'--name','tap-code','run']}))
PY
}
# $1：bootout 之後 print 還回報存在幾次（never 表示一直存在）；$2：回報存在時是否寫 state = running。
cat >"$P/fake-launchctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$TAP_CODE_PREFIX/launchctl.log"
case "$1" in
  print)
    if [ -f "$TAP_CODE_PREFIX/stopped" ]; then
      count=$(cat "$TAP_CODE_PREFIX/prints" 2>/dev/null || echo 0)
      if [ "$LINGER" != never ] && [ "$count" -ge "$LINGER" ]; then echo 'Could not find service' >&2; exit 113; fi
      echo $((count + 1)) >"$TAP_CODE_PREFIX/prints"
    fi
    [ "$RUNNING" = no ] || echo '	state = running'
    exit 0;;
  bootout) touch "$TAP_CODE_PREFIX/stopped";;
  bootstrap) rm -f "$TAP_CODE_PREFIX/stopped";;
  *) exit 1;;
esac
SH
chmod +x "$P/fake-launchctl"
mac_agent
LINGER=3 RUNNING=yes TAP_CODE_TEST_SERVICE_COMMAND="$P/fake-launchctl" status_is 0 uninstall "${confirm[@]}"
[[ ! -e $P/LaunchAgents/com.tap-code.tap-code.plist && $(cat "$P/prints") == 3 ]]
# 一直卸不下：退出 1，恢復後確認真的在運行才說「已恢复」；確認不到就照實說明。失敗訊息都以 tap-code: 開頭。
mac_agent
LINGER=never RUNNING=yes TAP_CODE_TEST_SERVICE_WAIT=1 TAP_CODE_TEST_SERVICE_COMMAND="$P/fake-launchctl" status_is 1 uninstall "${confirm[@]}"
grep -Fxq 'tap-code: 卸载未完成；已恢复原服务的启用和运行状态。' "$work/err"
grep -Fxq 'tap-code: 无法确认 LaunchAgent 已卸载。' "$work/err"
[[ -f $P/LaunchAgents/com.tap-code.tap-code.plist ]]
LINGER=never RUNNING=no TAP_CODE_TEST_SERVICE_WAIT=1 TAP_CODE_TEST_SERVICE_COMMAND="$P/fake-launchctl" status_is 1 uninstall "${confirm[@]}"
grep -Fq 'tap-code: 卸载未完成；未能自动恢复服务，请通过 SSH 检查：' "$work/err"
! grep -Fq '已恢复' "$work/err"
ok 'Mac：bootout 之后等工作消失；恢复后确认运行才报告已恢复，失败说明以 tap-code: 开头'

# 真正的控制終端與重跑：不把任何憑據回顯到測試輸出。
python3 -I - "$binary" "$work" <<'PY'
import hashlib, os, pty, sqlite3, subprocess, sys
from pathlib import Path
binary,work = sys.argv[1:]
data=Path(work)/'tty-data'
cmd=[binary,'--data-dir',str(data),'bootstrap-credential','--instance','tap-code']
no_tty=subprocess.run(cmd,start_new_session=True,capture_output=True,check=True)
assert not no_tty.stdout and not data.exists()
for expected, replay in ((0,True),(1,False),(0,False)):
    pid,fd=pty.fork()
    if pid==0:
        if replay: os.environ['TAP_CODE_SESSION']='fixture'
        with open(Path(work)/'bootstrap.stdout','wb') as output:
            os.dup2(output.fileno(),1)
            os.dup2(output.fileno(),2)
        os.execv(binary,cmd)
    chunks=[]
    try:
        while block:=os.read(fd,4096):
            chunks.append(block)
    except OSError as e:
        if e.errno!=5:
            raise
    finally:
        os.close(fd)
    assert os.waitpid(pid,0)[1]==0
    output=b''.join(chunks)
    label='首次访问凭据：'.encode()
    assert output.count(label)==expected, '交付次数有误'
    ordinary=(Path(work)/'bootstrap.stdout').read_bytes()
    assert (label not in ordinary and not data.exists()) if replay else not ordinary, '普通输出不可包含首次凭据'
    if expected:
        issued=output.split(label,1)[1].splitlines()[0]
with sqlite3.connect(data/'tap-code.sqlite3') as db:
    assert db.execute('SELECT COUNT(*) FROM tokens').fetchone()[0]==1
    assert db.execute('SELECT EXISTS(SELECT 1 FROM tokens WHERE hash=?)',(hashlib.sha256(issued).digest(),)).fetchone()==(1,)
PY
ok '首次凭据只向控制终端交付一次'
