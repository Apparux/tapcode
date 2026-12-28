#!/usr/bin/env bash
# Tap-Code 的安裝、更新與維運：一支腳本、一種版面（docs/deployment.md）。
# - 用 root 執行：系統服務，程式在 /usr/local/lib/<名稱>，資料在 /var/lib/<名稱>，設定在 /etc/<名稱>。
# - 用普通使用者執行：systemd --user 服務，程式與資料在 ~/.local/share/<名稱>，設定在 ~/.config/<名稱>。
# - macOS：launchd 的使用者服務（~/Library/LaunchAgents，登入後常駐），版面跟 Linux 的普通使用者一樣。
#   這支腳本要能用 macOS 內建的 bash 3.2 跑（launchd 用 /bin/bash 啟動服務）：不用 mapfile、關聯陣列，
#   開著 set -u 時不展開可能是空的陣列。
# 這支腳本有兩個地方：發佈包裡的 tap-code（旁邊是建好的後端、前端、預設插件與主題，解開就能安裝，不需要
# git、Rust 與 Node），與倉庫裡的 scripts/tap-code.sh（在本機建置用）。
# 每次部署是 releases/<版本>/ 裡完整的一份（後端、前端、預設插件與主題，以及這支腳本），current 連到正在用
# 的那份，換版本只換這個連結。後端沒改時只換前端，不重啟服務，正在跑的 CLI 不受影響。更新從 GitHub
# Releases 下載（正式版或預覽版，見 server/src/update.rs）。自己做的插件與主題放在資料目錄的 plugins/、
# themes/，換版本不受影響。
set -Eeuo pipefail
# 發佈版本與命令要讓其他使用者讀得到（避免 umask 002 建出群組可寫的檔案）。直接執行 Core 的路徑
# （cmd_run、token、首次憑據）另外改回 077，見各處。
umask 022
# tap-code-capability: uninstall-inherited-lock-v1

SELF=$(readlink -f "${BASH_SOURCE[0]}")
HERE=$(dirname "$SELF")
# 從哪裡執行：發佈包（或裝好的一份發佈版本）裡，旁邊有 release.json 與後端；不然是倉庫的 scripts/。
if [[ -f $HERE/release.json && -x $HERE/tap-code-server ]]; then
  BUNDLE=$HERE
  REPO=''
else
  BUNDLE=''
  REPO=$(cd "$HERE/.." && pwd -P)
fi
# 本機建置用的原始碼：平常就是倉庫；倉庫有還沒提交的修改時，改成最新提交的另一份（見 prepare_source）。
SRC=$REPO
NAME=${TAP_CODE_INSTANCE:-tap-code}
# 用 --name 裝的部署，命令以部署的名稱命名（連到這支腳本，見 register）：照命令的名稱找那一份部署，
# 不必再寫 --name（安裝完的提示也這樣寫）。
if [[ -z ${TAP_CODE_INSTANCE:-} && -L $0 && $(basename "$0") =~ ^[a-z][a-z0-9-]*$ ]]; then
  NAME=$(basename "$0")
fi
OS=$(uname -s)
# 保留幾份發佈版本（回到上一版用；只換前端的版本與前一份共用同一個後端檔，不多佔空間）。
KEEP=5
# 本機建置每一步的記憶體上限（不准用 swap）：超過只結束建置，正在用的版本照舊跑。不設上限時 Rust 編譯曾讓
# 5.8 GB 的機器換頁到經 Tailscale 連不上；後端的正式版本建置量過約 1.6 GB。
BUILD_MEMORY=${TAP_CODE_BUILD_MEMORY:-2500M}
# 測試用：所有路徑放在這個資料夾底下，不碰 systemd（scripts/deploy-check.sh、更新的預覽）。
PREFIX=${TAP_CODE_PREFIX:-}

die() {
  echo "tap-code: $*" >&2
  exit 1
}

invalid() {
  echo "tap-code: $*" >&2
  exit 2
}

# 監聽地址的規則只用這一句說明（install.sh 另有一份相同的文字）。
LISTEN_RULE='监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。'

# 舊服務管理器要等執行內核確實在運行才移除；新裝加 --no-start、續作或重跑時都用同一句說明。
keep_manager_notice() {
  echo "执行内核未运行，暂时保留旧服务管理器。请执行 $NAME start，确认可访问后再次运行安装脚本。"
}

# 給人看的部署範圍（status、doctor）。
mode_label() {
  case $MODE in
    system) echo 系统级 ;;
    user) echo 当前用户 ;;
    *) echo 测试 ;;
  esac
}

# GitHub Actions 的工作狀態（queued、in_progress 等）照中文顯示。
run_status_label() {
  case ${1:-} in
    queued | requested | pending | waiting) echo 排队中 ;;
    in_progress) echo 进行中 ;;
    '') echo 等待中 ;;
    *) echo "$1" ;;
  esac
}

config_hint() {
  printf '请编辑 %s 中的 TAP_CODE_LISTEN 或 TAP_CODE_ORIGINS，然后执行：%s restart\n' "$ENV_FILE" "$NAME"
  # docker:NETWORK 只在安裝時由 --listen 換成網關地址；server.env 裡的值原樣交給 Core。
  echo 'TAP_CODE_LISTEN 只接受 IP:PORT；使用 Docker 网络时请填写该网络的网关 IP。'
}

warn() {
  echo "tap-code: warning: $*" >&2
}

usage() {
  local result=${1:-2}
  [[ $result == 0 ]] || exec 1>&2
  cat <<'EOF'
用法：tap-code [--name NAME] <命令>

  install [--listen IP:PORT|docker:NETWORK[:PORT]] [--origin URL]…
          [--channel stable|preview|dev] [--web-bundle DIR] [--no-start] [--no-build] [--app-listen off]
          安装执行内核。从源代码安装时默认先构建；--no-build 沿用已有构建。
          已有部署保持原状；修改监听地址或来源请编辑 server.env 后重启，切换频道用 channel。
          --app-listen off 须在控制终端确认；Mac 本机使用 LaunchAgent。
  update [--channel stable|preview|dev] [--local-build]   检查并应用更新
  apply DIR [--web WEBDIR]   应用已下载的版本；--web 换上已下载的网页客户端（不重启）
  channel [stable|preview|dev]   查看或设置更新频道
  rollback [--web]       回退到上一版本；--web 只将网页客户端换回上一版（不重启）
  status | doctor | logs | start | stop | restart | run
  token create [--label NAME] | token list | token revoke ID
  uninstall [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]
                         默认保留数据；非交互操作须在卸载命令前明确指定 --name
  migrate-launch-agent   迁移旧 Mac 托管部署
  retire-app [APP]       迁移完成后移除旧托管应用
  app-service APP        旧 Mac 托管应用的兼容入口

Linux 普通用户使用用户级服务；root 直接运行此工具时使用系统级服务。
Mac 请以登录用户运行。IPv6 监听地址须加方括号。
EOF
  exit "$result"
}

# 測試時代替 systemctl、systemd-run 與 journalctl：記下呼叫，重啟時執行 TAP_CODE_TEST_RESTART。
fake_ctl() {
  echo "systemctl $*" >>"$PREFIX/systemctl.log"
  if [[ ${1:-} == restart && -n ${TAP_CODE_TEST_RESTART:-} ]]; then
    bash -c "$TAP_CODE_TEST_RESTART"
  fi
  return 0
}
fake_run() {
  while [[ $# -gt 0 && $1 != -- ]]; do shift; done
  shift
  # 重跑的那一份已在服務外面（systemd-run 也只帶 PATH 與 HOME）。
  env -u TAP_CODE_TEST_INSIDE_SERVICE "$@"
}
fake_log() {
  return 0
}

# macOS：launchctl 代替這支腳本用到的幾個 systemctl 子命令（只有這一個服務：$LABEL）。服務由 Tap-Code.app
# 註冊時（$SERVICE_APP），載入、重開、卸下改請 App 做（見 app_agent）。
launchd_ctl() {
  local domain target
  domain=gui/$(id -u)
  target=$domain/$LABEL
  case $1 in
    daemon-reload)
      # 改了 plist：先卸下，下一次 enable、restart 照新的載入。App 註冊的服務沒有這個檔。
      [[ -n $SERVICE_APP ]] || launchctl bootout "$target" 2>/dev/null || true
      ;;
    enable)
      if [[ -n $SERVICE_APP ]]; then
        app_agent --register
      else
        launchctl enable "$target" 2>/dev/null || true
        launchctl print "$target" >/dev/null 2>&1 || launchctl bootstrap "$domain" "$UNIT"
      fi
      ;;
    restart)
      # 還沒載入時載入就會啟動（RunAtLoad），已經載入的重開。App 註冊的由 App 重開：起不來（例如 App
      # 換了版本，launchd 照註冊時的簽名啟動）時它會重新註冊。
      if [[ -n $SERVICE_APP ]]; then
        app_agent --restart
      elif launchctl print "$target" >/dev/null 2>&1; then
        launchctl kickstart -k "$target"
      else
        launchctl enable "$target" 2>/dev/null || true
        launchctl bootstrap "$domain" "$UNIT"
      fi
      ;;
    stop)
      if [[ -n $SERVICE_APP ]]; then
        if launchctl print "$target" >/dev/null 2>&1; then app_agent --unregister; fi
      elif launchctl print "$target" >/dev/null 2>&1; then
        launchctl bootout "$target"
      fi
      local attempt
      for ((attempt = 0; attempt < 40; attempt++)); do
        if ! launchctl print "$target" >/dev/null 2>&1; then return 0; fi
        sleep 0.25
      done
      die "服务仍处于加载状态：$target"
      ;;
    is-active)
      launchctl print "$target" 2>/dev/null | grep -qE '^[[:space:]]*state = running'
      ;;
    status)
      launchctl print "$target" 2>/dev/null |
        grep -E '^[[:space:]]*(state|pid|last exit code|runs) =' || echo "$LABEL 未加载"
      launchd_log -n 5
      ;;
    disable)
      if [[ -n $SERVICE_APP ]]; then
        "$SERVICE_APP/Contents/MacOS/Tap-Code" --unregister "$NAME" >/dev/null 2>&1 || true
        launchctl bootout "$target" 2>/dev/null || true
      else
        launchctl bootout "$target" 2>/dev/null || true
        launchctl disable "$target" 2>/dev/null || true
      fi
      ;;
    *) die "launchd_ctl 不支持此命令：$1" ;;
  esac
}

# App 註冊的服務另用一個名稱：跟這支腳本寫的 LaunchAgent 同名時，launchd 的啟用紀錄與背景項目的舊登記會讓
# App 註冊不了（Operation not permitted）。
app_label() {
  LABEL=com.tap-code.app.$NAME
  UNIT_NAME="LaunchAgent $LABEL (Tap-Code.app)"
}

# Tap-Code.app 的命令列模式（見 macos/Sources/TapCode/AgentService.swift）：--register 註冊並啟動後端的
# LaunchAgent（plist 在 App 裡，登入項目顯示 Tap-Code），--restart 重開。
app_agent() {
  local binary=$SERVICE_APP/Contents/MacOS/Tap-Code status=0
  [[ -x $binary ]] || die "Tap-Code.app 已不在 ${SERVICE_APP}。请打开 Tap-Code.app 重新接管服务。"
  "$binary" "$1" "$NAME" >/dev/null || status=$?
  case $status in
    0) ;;
    3) die "请在“系统设置 → 通用 → 登录项”中允许 Tap-Code 在后台运行，然后执行：$NAME restart" ;;
    *) die "Tap-Code.app 未能完成服务操作（${1#--}）。" ;;
  esac
}

# macOS：journalctl 的代替，讀服務的紀錄檔（-f 跟著印，-n 最後幾行）。
launchd_log() {
  local follow=0 lines=30
  while [[ $# -gt 0 ]]; do
    case $1 in
      -f | -fu) follow=1 ;;
      -n) lines=$2; shift ;;
    esac
    shift
  done
  [[ -f $SERVICE_LOG ]] || { echo "尚无日志：$SERVICE_LOG"; return 0; }
  if [[ $follow -eq 1 ]]; then
    tail -n "$lines" -F "$SERVICE_LOG"
  else
    tail -n "$lines" "$SERVICE_LOG"
  fi
}

# 放進 plist 的字：XML 的特殊字元換掉。
xml() {
  local text=${1//&/&amp;}
  text=${text//</&lt;}
  echo "${text//>/&gt;}"
}

# 系統服務或使用者服務的路徑與命令。
setup() {
  SERVICE_APP=''
  if [[ -n $PREFIX ]]; then
    MODE=test
    # 跟正式環境一樣用部署的名稱（後端照這個資料夾的名稱叫部署腳本，見 update.rs 的 Layout）。
    APP=$PREFIX/$NAME
    DATA=$PREFIX/data
    CONF=$PREFIX/conf
    UNIT=$PREFIX/systemd/$NAME.service
    LINK=$PREFIX/bin/$NAME
    CTL=(fake_ctl)
    RUN=(fake_run)
    LOG=(fake_log)
    LOCK=$PREFIX/$NAME-deploy.lock
    SERVICE=systemd
  elif [[ $OS == Darwin ]]; then
    [[ $EUID -ne 0 ]] || die "在 Mac 上请以登录用户运行 ${NAME}，不要使用 sudo。"
    local data=${XDG_DATA_HOME:-$HOME/.local/share} config=${XDG_CONFIG_HOME:-$HOME/.config}
    MODE=user
    SERVICE=launchd
    APP=$data/$NAME
    DATA=$APP/data
    CONF=$config/$NAME
    LABEL=com.tap-code.$NAME
    UNIT=$HOME/Library/LaunchAgents/$LABEL.plist
    UNIT_NAME="LaunchAgent $LABEL"
    # 服務由 Tap-Code.app 註冊時（plist 在 App 裡，系統設定的登入項目顯示 Tap-Code；見 cmd_app_service），
    # 這個檔記著 App 在哪，沒有 $UNIT。
    SERVICE_APP=$(cat "$CONF/service-app" 2>/dev/null || true)
    [[ -z $SERVICE_APP ]] || app_label
    LINK=$HOME/.local/bin/$NAME
    CTL=(launchd_ctl)
    # 不需要在服務外面另外跑（見 inside_service），建置也不另外限制記憶體（見 capped）。
    RUN=(false)
    LOG=(launchd_log)
    LOCK=${TMPDIR:-/tmp}/$NAME-$EUID-deploy.lock
  elif [[ $EUID -eq 0 ]]; then
    MODE=system
    APP=/usr/local/lib/$NAME
    DATA=/var/lib/$NAME
    CONF=/etc/$NAME
    UNIT=/etc/systemd/system/$NAME.service
    LINK=/usr/local/bin/$NAME
    CTL=(systemctl)
    RUN=(systemd-run)
    LOG=(journalctl)
    LOCK=/run/lock/$NAME-deploy.lock
    SERVICE=systemd
  else
    local data=${XDG_DATA_HOME:-$HOME/.local/share} config=${XDG_CONFIG_HOME:-$HOME/.config}
    MODE=user
    APP=$data/$NAME
    DATA=$APP/data
    CONF=$config/$NAME
    UNIT=$config/systemd/user/$NAME.service
    LINK=$HOME/.local/bin/$NAME
    CTL=(systemctl --user)
    RUN=(systemd-run --user)
    LOG=(journalctl --user)
    LOCK=${XDG_RUNTIME_DIR:-/tmp}/$NAME-$EUID-deploy.lock
    SERVICE=systemd
  fi
  # 給人看的服務名稱。
  [[ $SERVICE == launchd ]] || UNIT_NAME=$NAME.service
  ENV_FILE=$CONF/server.env
  RELEASES=$APP/releases
  CURRENT=$APP/current
  WEB_CLIENT=$APP/web-client
  WEB_RELEASES=$WEB_CLIENT/releases
  WEB_CURRENT=$WEB_CLIENT/current
  # 下載好、還沒換過去的發佈版本（見 server/src/update.rs）。
  PENDING=$APP/pending
  # 更新從哪個頻道來（stable 或 preview；設定頁與 tap-code channel 改的是同一個檔）。
  CHANNEL_FILE=$DATA/update-channel
  # 以前的設定檔指定過資料目錄就照用（換了目錄等於看不到原本的會話與凭据）。
  local configured
  configured=$(env_value TAP_CODE_DATA_DIR)
  [[ -z $configured ]] || DATA=$configured
  # macOS：服務的輸出寫在這裡（沒有 journald）。
  SERVICE_LOG=$DATA/logs/server.log
  CHANNEL_FILE=$DATA/update-channel
}

check_repo() {
  [[ -n $REPO ]] || die "此命令从源代码构建，请在 Tap-Code 的 Git 仓库中执行。"
  local root
  root=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null) ||
    die "找不到 Git 仓库：$REPO"
  [[ "$(readlink -f "$root")" == "$REPO" ]] ||
    die "此脚本须位于仓库的 scripts 目录中。"
  [[ -f $REPO/server/Cargo.toml && -f $REPO/app/pubspec.yaml ]] ||
    die "不是 Tap-Code 仓库：$REPO"
}

# 保留結尾（-manager、-retained、-frontend）的名稱可能正好是舊服務管理器的單元、程式與狀態目錄：
# 只有單元確實由這支工具為同名執行內核寫出（首行標記、ExecStart 指向 $CURRENT/tap-code-server）才算數。
reserved_core() {
  local first='' line
  [[ -f $UNIT && ! -L $UNIT ]] || { [[ -n $SERVICE_APP && -e $CURRENT ]]; return; }
  if [[ $SERVICE == launchd ]]; then
    grep -Fq "Managed by tap-code ($NAME);" "$UNIT" && grep -Fq "<string>$LINK</string>" "$UNIT"
    return
  fi
  IFS= read -r first <"$UNIT" || true
  [[ $first == "# Managed by tap-code ($NAME)"* ]] || return 1
  while IFS= read -r line; do
    case $line in
      "ExecStart=\"$CURRENT/tap-code-server\" "* | "ExecStart=$CURRENT/tap-code-server "*) return 0 ;;
    esac
  done <"$UNIT"
  return 1
}

# 名稱帶保留結尾時，新裝一律拒絕；其他命令（含重跑 install）只對已核對的執行內核實例放行，不改動
# 不屬於它的檔案與服務。
check_reserved_name() {
  [[ $NAME =~ -(manager|retained|frontend)$ ]] || return 0
  reserved_core && return 0
  if [[ $1 == install && ! -e $UNIT && ! -L $UNIT ]]; then
    invalid '实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。'
  fi
  invalid "名称 $NAME 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。"
}

# 還沒裝過時：普通使用者忘了 sudo 的話，提醒系統服務在哪裡。
check_installed() {
  [[ -f $UNIT ]] && return 0
  # Tap-Code.app 註冊的服務沒有 $UNIT。
  [[ -n $SERVICE_APP && -e $CURRENT ]] && return 0
  if [[ $MODE == user && -f /etc/systemd/system/$NAME.service ]]; then
    die "$NAME 已安装为系统服务，请使用 sudo 执行此命令。"
  fi
  die "$NAME 尚未安装。请执行：$SELF$([[ $NAME == tap-code ]] || echo " --name $NAME") install"
}

# 同時只跑一個部署：兩個同時跑會互相弄壞發佈版本（本機建置時還有 node_modules）。
lock_deploy() {
  [[ -z ${LOCKED:-} ]] || return 0
  # 鎖放在共用的資料夾（/run/lock、$XDG_RUNTIME_DIR、macOS 的 $TMPDIR）：用 mkdir -p，install -d 會把已經
  # 有的資料夾改成 755（/run/lock 原本是 1777，改了以後別的使用者就建不了鎖）。
  mkdir -p "$(dirname "$LOCK")"
  if command -v flock >/dev/null 2>&1; then
    [[ ! -L $LOCK && ( ! -e $LOCK || ( -f $LOCK && -O $LOCK ) ) ]] || die '部署锁的位置或所有者不符合。'
    (umask 077; set -C; : >"$LOCK") 2>/dev/null || true
    [[ -f $LOCK && ! -L $LOCK && -O $LOCK ]] || die '无法确认部署锁。'
    exec 9<>"$LOCK"
    flock -w 1200 9 || die "$NAME 的另一项部署仍在进行（已等待 20 分钟）。"
  else
    # macOS 沒有 flock：建得起這個資料夾的拿到鎖；拿著鎖的程序已經不在就清掉重來。
    local waited=0 owner
    until mkdir "$LOCK.d" 2>/dev/null; do
      [[ -d $LOCK.d && ! -L $LOCK.d && -O $LOCK.d && ! -L $LOCK.d/pid ]] || die '部署锁的位置或所有者不符合。'
      owner=$(cat "$LOCK.d/pid" 2>/dev/null || true)
      if [[ $owner =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$owner" 2>/dev/null; then
        rm -f "$LOCK.d/pid" && rmdir "$LOCK.d" || die '无法清除已失效的部署锁。'
        continue
      fi
      ((waited < 1200)) || die "$NAME 的另一项部署仍在进行（已等待 20 分钟）。"
      sleep 1
      waited=$((waited + 1))
    done
    echo $$ >"$LOCK.d/pid"
    UNLOCK=$LOCK.d
  fi
  LOCKED=1
}

# 結束時放開 mkdir 的鎖（flock 的鎖跟著程序結束自己放開）；prepare_source 另外有 EXIT 的 trap，一起叫這個。
unlock_deploy() {
  if [[ -n ${UNLOCK:-} ]]; then
    rm -f "$UNLOCK/pid"
    rmdir "$UNLOCK"
  fi
  UNLOCK=''
}
trap unlock_deploy EXIT

# 這支腳本是不是在服務裡面跑（例如在 Tap-Code 的終端裡）：重啟服務會把它一起結束。
# macOS 不必：launchd 重啟服務只結束後端本身（plist 設了 AbandonProcessGroup，見 launchd_plist），在
# Tap-Code 終端裡跑的這支腳本照樣跑完。
inside_service() {
  # 測試（TAP_CODE_PREFIX）裡以 TAP_CODE_TEST_INSIDE_SERVICE=1 假裝在服務裡面，走 relaunch（fake_run 在外面重跑）。
  [[ $MODE != test ]] || { [[ ${TAP_CODE_TEST_INSIDE_SERVICE:-} == 1 ]]; return; }
  [[ $SERVICE == systemd ]] && grep -qs "/$NAME\.service\$" /proc/self/cgroup
}

# 要重啟服務、自己又在服務裡面時，改在服務外面（systemd-run 的臨時單元）重跑同一個命令；
# 這個終端會在服務重啟時斷開，部署照樣做完。
relaunch() {
  local unit follower status=0 env=(--setenv=PATH="$PATH" --setenv=HOME="$HOME")
  unit="$NAME-job-$(date +%Y%m%d%H%M%S)"
  [[ -z ${CARGO_TARGET_DIR:-} ]] || env+=(--setenv=CARGO_TARGET_DIR="$CARGO_TARGET_DIR")
  exec 9>&-
  LOCKED=''
  echo "正在 $NAME.service 之外以 $unit 运行；重启期间会话保持运行。"
  echo "正在显示其日志直至完成（也可在其他终端执行：${LOG[*]} -fu ${unit}）"
  # 跟著印進度，做完就停：journalctl -f 自己不會停，在 Tap-Code 的終端或 CLI 裡跑會一直掛著。
  "${LOG[@]}" -fu "$unit" -n 0 --no-hostname &
  follower=$!
  "${RUN[@]}" --unit="$unit" --collect --quiet --wait "${env[@]}" \
    --working-directory="${REPO:-$DATA}" -- "$SELF" --name "$NAME" "$@" || status=$?
  # 讓最後幾行印出來再停。
  sleep 1
  # 跟著印的 journalctl 可能已自己結束（例如讀不到日誌）：不讓它的狀態蓋過工作的結果。
  kill "$follower" 2>/dev/null || true
  wait "$follower" 2>/dev/null || true
  ((status == 0)) || warn "$unit 已退出，状态码 ${status}。日志：${LOG[*]} -u $unit"
  case $status in 0|2) exit "$status";; *) exit 1;; esac
}

env_value() {
  [[ -r ${ENV_FILE:-} ]] || return 0
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

# 設定檔裡的一項：有就換掉，沒有就加在最後。
set_env() {
  local tmp
  tmp=$(mktemp "$CONF/.server.env.XXXXXX")
  KEY=$1 VALUE=$2 awk '
    $0 ~ "^" ENVIRON["KEY"] "=" { print ENVIRON["KEY"] "=" ENVIRON["VALUE"]; done = 1; next }
    { print }
    END { if (!done) print ENVIRON["KEY"] "=" ENVIRON["VALUE"] }
  ' "$ENV_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
}

# 拿掉設定檔裡的一項（install --app-listen off）。
unset_env() {
  local tmp mode
  tmp=$(mktemp "$CONF/.server.env.XXXXXX")
  KEY=$1 awk '$0 !~ "^" ENVIRON["KEY"] "=" { print }' "$ENV_FILE" >"$tmp"
  if [[ $OS == Darwin ]]; then mode=$(stat -f %Lp "$ENV_FILE"); else mode=$(stat -c %a "$ENV_FILE"); fi
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$ENV_FILE"
}

# 前端、插件與主題的位置改由服務單元的參數指定；舊設定檔裡的這幾項會指到舊的位置，標成註解。
retire_env() {
  local key tmp changed=0
  for key in TAP_CODE_STATIC_DIR TAP_CODE_WEB_DIR TAP_CODE_PLUGINS_DIR TAP_CODE_THEMES_DIR; do
    grep -q "^$key=" "$ENV_FILE" && changed=1
  done
  [[ $changed -eq 1 ]] || return 0
  tmp=$(mktemp "$CONF/.server.env.XXXXXX")
  sed -E 's/^(TAP_CODE_(STATIC|WEB|PLUGINS|THEMES)_DIR=.*)$/# \1  (set by the service unit now)/' \
    "$ENV_FILE" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
  echo "已将网页、插件与主题路径从 $ENV_FILE 移入服务单元。"
}

# --listen 的值：docker:網路[:連接埠] 換成那個 Docker 網路的閘道（反向代理在 Docker 裡時，
# Tap-Code 聽這個位址就連得到，不必聽 0.0.0.0）。
resolve_listen() {
  local value=$1 network port gateway
  if [[ $value == docker:* ]]; then
    network=${value#docker:}
    port=3001
    if [[ $network == *:* ]]; then
      port=${network##*:}
      network=${network%:*}
    fi
    [[ $network =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && $port =~ ^[0-9]{1,5}$ ]] &&
      (( 10#$port >= 1 && 10#$port <= 65535 )) || invalid "$LISTEN_RULE"
    gateway=$(docker network inspect "$network" \
      --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' 2>/dev/null | awk '{print $1}') ||
      true
    [[ -n $gateway ]] || die "找不到 Docker 网络 $network 的网关。"
    [[ $gateway != *:* ]] || gateway=[$gateway]
    value=$gateway:$port
  fi
  case $value in
    0.0.0.0:* | \[::\]:* | :*)
      invalid "$LISTEN_RULE" ;;
    *)
      [[ $value =~ ^(\[[a-fA-F0-9:.]+\]|[0-9.]+):([0-9]{1,5})$ ]] || invalid "$LISTEN_RULE"
      port=${BASH_REMATCH[2]}
      (( 10#$port >= 1 && 10#$port <= 65535 )) || invalid "$LISTEN_RULE"
      if [[ $OS == Darwin ]]; then
        /usr/bin/perl -MSocket=AF_INET,AF_INET6,inet_pton -e '
          my $h=$ARGV[0]; my $v=$h =~ s/^\[(.*)\]$/$1/ ? AF_INET6 : AF_INET;
          my $p=inet_pton($v,$h); exit(!defined($p) || $p !~ /[^\0]/);
        ' "${value%:*}" || invalid "$LISTEN_RULE"
      else
        command -v python3 >/dev/null || die '请先安装 Python 3。'
        python3 -I -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1].strip("[]")); sys.exit(ip.is_unspecified)' "${value%:*}" 2>/dev/null || invalid "$LISTEN_RULE"
      fi;;
  esac
  echo "$value"
}

ensure_env() {
  install -d -m 0700 "$CONF"
  if [[ ! -f $ENV_FILE ]]; then
    (
      umask 077
      cat >"$ENV_FILE" <<EOF
# Tap-Code service settings (created by $NAME install; run $NAME restart after editing).
# Listen on 127.0.0.1 or a private address only; reach it through an HTTPS reverse proxy,
# Tailscale or an SSH tunnel. Edit TAP_CODE_LISTEN here (IP:PORT only; for a Docker network
# use its gateway IP), then run $NAME restart.
TAP_CODE_LISTEN=127.0.0.1:3001
# Browser origins besides the proxied Host, comma-separated (your https URL behind a proxy).
# TAP_CODE_ORIGINS=https://tap.example.com
# Web Push contact (mailto: or https URL); defaults to the URL Tap-Code was opened from.
# TAP_CODE_PUSH_SUBJECT=mailto:you@example.com
# The CLIs (claude, codex) are found through this PATH; edit it after installing new ones.
PATH=$PATH
EOF
    )
    echo "已创建 $ENV_FILE"
  fi
  retire_env
}

listen_address() {
  local listen
  listen=$(env_value TAP_CODE_LISTEN)
  echo "${listen:-127.0.0.1:3001}"
}

health_url() {
  local listen host
  listen=$(listen_address)
  host=${listen%:*}
  case $host in
    0.0.0.0 | '') host=127.0.0.1 ;;
    '[::]') host='[::1]' ;;
  esac
  echo "http://$host:${listen##*:}/healthz"
}

# 服務目前的主程序（systemd 的 MainPID、launchd 的 pid）；沒有在跑時為空或 0。
service_pid() {
  if [[ $SERVICE == launchd ]]; then
    launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }'
  else
    "${CTL[@]}" show -p MainPID --value "$NAME.service" 2>/dev/null || true
  fi
}

# 健康檢查回應裡的 pid（舊版後端可能未提供）。
answer_pid() {
  sed -n 's/.*"pid":\([0-9][0-9]*\).*/\1/p' <<<"$1"
}

# 這個位址上回應健康檢查的是不是別的程序（例如另一個實例佔著同一個連接埠）。測試時有 foreign 這個檔就當成是。
foreign_listener() {
  local body answered
  if [[ $MODE == test ]]; then
    [[ -e $PREFIX/foreign ]]
    return
  fi
  body=$(curl --noproxy '*' -fsS --max-time 3 "$(health_url)" 2>/dev/null) || return 1
  answered=$(answer_pid "$body")
  [[ -n $answered && $answered != "$(service_pid)" ]]
}

# 等這個服務自己回應健康檢查，最多 $1 秒（TAP_CODE_HEALTH_WAIT 給測試縮短）。只看「有沒有人回 /healthz」會被
# 同一連接埠上的另一個實例騙過：回應的 pid 必須是本服務的主程序。舊版後端不回 pid 時，改看同一個主程序
# 連續兩次都在運行且有回應（綁埠失敗的程序一啟動就結束，等著重啟時不算運行中）。測試時有 unhealthy 或
# foreign 這兩個檔就當成起不來。
healthy() {
  local url n body answered main previous='' limit=${TAP_CODE_HEALTH_WAIT:-${1:-30}}
  if [[ $MODE == test ]]; then
    [[ ! -e $PREFIX/unhealthy && ! -e $PREFIX/foreign ]]
    return
  fi
  url=$(health_url)
  for ((n = 0; n < limit; n++)); do
    if "${CTL[@]}" is-active --quiet "$NAME.service" &&
      body=$(curl --noproxy '*' -fsS --max-time 3 "$url" 2>/dev/null); then
      main=$(service_pid)
      answered=$(answer_pid "$body")
      if [[ -n $answered ]]; then
        [[ $answered != "$main" ]] || return 0
      elif [[ $main =~ ^[1-9][0-9]*$ && $main == "$previous" ]]; then
        return 0
      else
        previous=$main
      fi
    else
      previous=''
    fi
    sleep 1
  done
  return 1
}

# 健康檢查沒過時的說明：連接埠被別的程序佔著時明確說出來，建議改用 --listen。
port_taken_hint() {
  foreign_listener || return 1
  if [[ -f $CONF/.install-pending ]]; then
    echo "监听地址 $(listen_address) 已被其他程序占用，$NAME 未能启动。请重新运行安装并用 --listen 指定其他地址，或停止占用该端口的程序。"
  else
    echo "监听地址 $(listen_address) 已被其他程序占用，$NAME 未能启动。请编辑 $ENV_FILE 中的 TAP_CODE_LISTEN 改用其他地址后执行：$NAME restart；或停止占用该端口的程序。"
  fi
}

warn_listen() {
  case $(listen_address) in
    0.0.0.0:* | \[::\]:* | :*)
      warn "正在监听所有接口 ($(listen_address))。请改用回环地址或受信任的私有地址。"
      config_hint >&2
      ;;
  esac
}

# 這台的發佈包平台（跟後端的 update.rs 同一套名稱）。
platform() {
  local os=linux arch=x64
  [[ $OS != Darwin ]] || os=macos
  case $(uname -m) in arm64 | aarch64) arch=arm64 ;; esac
  echo "$os-$arch"
}

server_binary() {
  echo "${CARGO_TARGET_DIR:-$SRC/server/target}/release/tap-code-server"
}

# 倉庫有還沒提交的修改（例如別的會話正在改）時，照最新的提交在 .tap-code/deploy 另開一份 worktree 來建：
# 沒提交的修改不部署出去，也不必等它們提交才能更新。.tap-code/ 裡放一個只有 * 的 .gitignore（與工作樹、
# 上傳的檔案同一個地方）；它在倉庫底下，跟倉庫共用同一份 cargo 建置設定與快取。
prepare_source() {
  SRC=$REPO
  [[ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]] || return 0
  local root=$REPO/.tap-code
  install -d -m 0755 "$root"
  [[ -f $root/.gitignore ]] || printf '%s\n' '*' >"$root/.gitignore"
  SRC=$root/deploy
  # 上次沒收掉的。
  drop_source
  git -C "$REPO" worktree add --detach --quiet "$SRC" HEAD ||
    die "无法检出已提交的版本进行构建。"
  trap 'drop_source; unlock_deploy' EXIT
  echo "==> 未提交的更改不参与构建：在 $SRC 构建提交 $(git -C "$SRC" rev-parse --short=12 HEAD)"
}

drop_source() {
  [[ $SRC != "$REPO" ]] || return 0
  git -C "$REPO" worktree remove --force "$SRC" 2>/dev/null || rm -rf "$SRC"
  git -C "$REPO" worktree prune 2>/dev/null || true
}

# 吃記憶體的建置步驟放進有上限的臨時 scope（見 BUILD_MEMORY）；建不了 scope（沒有 systemd、使用者服務
# 沒有記憶體控制器）時照舊直接跑。
capped() {
  local limits=(-p MemoryMax="$BUILD_MEMORY" -p MemorySwapMax=0)
  if [[ $MODE != test ]] && command -v systemd-run >/dev/null 2>&1 &&
    "${RUN[@]}" --scope --quiet --collect "${limits[@]}" -- true >/dev/null 2>&1; then
    "${RUN[@]}" --scope --quiet --collect "${limits[@]}" --nice=10 -- "$@"
  else
    nice -n 10 "$@"
  fi
}

build_web() {
  echo "==> 正在构建 Flutter 网页版、标注脚本与默认插件"
  (cd "$SRC" && capped npm ci --no-audit --no-fund && capped npm run build && capped app/build-web.sh)
  [[ -f $SRC/app/build/web/index.html && -f $SRC/app/build/web/version.json && ! -e $SRC/app/build/web/.preview-only ]] ||
    die "Flutter 网页版构建不完整。"
  [[ -f $SRC/bridge/dist/tap-bridge.js && -f $SRC/bridge/dist/tap-bridge-early.js ]] ||
    die "标注脚本未构建（bridge/dist）。"
}

build_server() {
  echo "==> 正在构建执行内核"
  (cd "$SRC" && CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-2} \
    capped cargo build --release --locked --manifest-path server/Cargo.toml) ||
    die "执行内核构建失败（每个构建步骤最多使用 $BUILD_MEMORY 内存，可通过 TAP_CODE_BUILD_MEMORY 调整）。"
  [[ -x $(server_binary) ]] || die "执行内核构建失败。"
}

# release.json 裡的一項（一行一項，自己寫的，不必用 JSON 工具）。$1 是資料夾。
release_field() {
  sed -n -e "s/^  \"$2\": \"\\([^\"]*\\)\".*/\\1/p" -e "s/^  \"$2\": \\([0-9][0-9]*\\)[,}[:space:]]*.*/\\1/p" "$1/release.json" 2>/dev/null | head -n 1 || true
}

current_release() {
  [[ -L $CURRENT ]] || return 1
  basename "$(readlink "$CURRENT")"
}

# 舊版一體包是否內含網頁資源（React 的 web/ 或 Flutter 的 app-web/）。
has_pages() {
  [[ -f $1/web/index.html || -f $1/app-web/index.html ]]
}

# 完整的執行內核發佈版本：具備可執行的 tap-code-server 與 release.json（純內核不再要求內嵌網頁）。
complete_release() {
  [[ -x $RELEASES/$1/tap-code-server && -f $RELEASES/$1/release.json ]]
}

# 比 $1 早的發佈版本裡最新的那一份（完整的才算）。名稱照位元組比較，跟設定頁（update.rs）一樣。
previous_release() {
  local name found='' LC_ALL=C
  while IFS= read -r name; do
    [[ $name < $1 ]] && complete_release "$name" && found=$name
  done < <(release_names)
  [[ -n $found ]] && echo "$found"
}

release_names() {
  [[ -d $RELEASES ]] || return 0
  # 不用 find -printf（GNU 才有）：macOS 也要能跑。
  (cd "$RELEASES" && find . -mindepth 1 -maxdepth 1 -type d ! -name '.*') | sed 's|^\./||' | LC_ALL=C sort
}

# 把 $1 改名成 $2：$2 是連到資料夾的連結時換掉連結本身（GNU mv 的 -T，macOS 的 mv 是 -h）。
rename_onto() {
  if [[ $OS == Darwin ]]; then
    mv -fh "$1" "$2"
  else
    mv -Tf "$1" "$2"
  fi
}

switch_to() {
  ln -sfn "releases/$1" "$APP/.current.next"
  rename_onto "$APP/.current.next" "$CURRENT"
}

# 開著的頁面可能還要讀舊版的程式片段（換成新版之前點開的功能）：最近幾版各自建出來的檔案一起帶過去。
# 每一版在 web-assets.list 記下自己建出來的檔案，更舊的不帶，版本目錄不會越帶越大；頁面讀不到
# 更舊的片段時自己重新載入成新版（見 web/src/staleChunks.ts）。
KEEP_BUILDS=3
keep_old_assets() {
  local target=$1 name dir list file count=0
  while IFS= read -r name; do
    ((count < KEEP_BUILDS)) || break
    dir=$RELEASES/$name/web/assets
    [[ -d $dir ]] || continue
    count=$((count + 1))
    list=$RELEASES/$name/web-assets.list
    if [[ -f $list ]]; then
      while IFS= read -r file; do
        [[ -n $file && $file != */* && -f $dir/$file && ! -e $target/$file ]] || continue
        cp -p "$dir/$file" "$target/"
      done <"$list"
    else
      # 還沒有清單的舊版本：帶它一天內建出來的。
      while IFS= read -r -d '' file; do
        [[ -e $target/${file##*/} ]] || cp -p "$file" "$target/"
      done < <(find "$dir" -maxdepth 1 -type f -mtime -1 -print0)
    fi
  done < <(release_names | LC_ALL=C sort -r)
}

# 自己做的插件與主題放在資料目錄的 plugins/、themes/（每個一個資料夾），每一份發佈版本的
# plugins/custom、themes/custom 連到那裡。以前放在倉庫的 plugins/custom、themes/custom：資料目錄
# 還沒有這兩個資料夾時，照正在用的版本連到的地方搬一份過來（原本的不動）。
custom_dirs() {
  local part target old
  install -d -m 0700 "$DATA"
  for part in plugins themes; do
    target=$DATA/$part
    [[ -d $target ]] && continue
    install -d -m 0755 "$target"
    old=$(readlink -f "$CURRENT/$part/custom" 2>/dev/null || true)
    if [[ -n $old && -d $old && $old != "$(readlink -f "$target")" ]]; then
      cp -a "$old/." "$target/"
      echo "已将自建的 $part 从 $old 复制到 $target"
    fi
  done
}

# 要裝的那一份（純執行內核包、下載好的或本機建好的資料夾，裡面是 tap-code-server、tap-code 與 release.json；
# 舊版一體包另可能附帶 app-web/、bridge/、plugins/default、themes/default）是不是完整、能在本機運行。
check_bundle() {
  local dir=$1 version
  [[ -f $dir/release.json ]] || die "$dir 缺少 release.json。"
  version=$(release_field "$dir" version)
  [[ -n $version ]] || die "$dir/release.json 缺少版本号。"
  [[ -f $dir/tap-code ]] || die "$dir 中的发布版本不完整。"
  [[ ! -e $dir/app-web/.preview-only ]] || die "$dir 中的网页客户端为预览快速构建产物，不可用于部署。"
  [[ -x $dir/tap-code-server ]] || die "$dir 缺少执行内核。"
  # macOS：App 裡帶的那一份從網路下載時有隔離屬性，沒有公證的後端執行不了。
  [[ $OS != Darwin ]] || xattr -dr com.apple.quarantine "$dir" 2>/dev/null || true
  "$dir/tap-code-server" --version >/dev/null 2>&1 ||
    die "$version 的执行内核无法在本机运行。"
}

# 換到這一份要不要重啟：後端的內容（serverTree）跟正在用的一樣、正在用的後端還在，就只換前端。macOS 上服務由
# Tap-Code.app 代管、這一份帶的 App 跟它不一樣時也要重啟：換了 App 要重新註冊服務（臨時簽名，launchd 照註冊時的
# 簽名啟動），後端會重開一次（見 sync_app）。設定頁的「关于与更新」照同樣的規則說要不要重啟（server/src/update.rs）。
backend_kind() {
  local dir=$1 tree
  tree=$(release_field "$dir" serverTree)
  if [[ -n $tree && -x $CURRENT/tap-code-server &&
    $(release_field "$CURRENT" serverTree) == "$tree" ]] && ! app_changes "$dir"; then
    echo web
  else
    echo full
  fi
}

# macOS：一個 Tap-Code.app 記著的 macos/ 內容指紋（macos/assemble-app.sh 寫進 Info.plist；更早建的沒有）。
app_tree_of() {
  /usr/libexec/PlistBuddy -c 'Print :TapCodeAppTree' "$1/Contents/Info.plist" 2>/dev/null || true
}

# 一份發佈版本（$1）帶著 Tap-Code.app 的材料（macos/，見 macos/payload.sh），而且跟代管服務的那個 App 不一樣。
# 服務不是 App 代管的（這支腳本寫的 LaunchAgent）時不換：那時沒有 App 要跟著更新。
app_changes() {
  local dir=$1 tree
  [[ -n $SERVICE_APP && -x $dir/macos/Tap-Code && -f $dir/macos/assemble-app.sh ]] || return 1
  tree=$(release_field "$dir" appTree)
  [[ -n $tree && $(app_tree_of "$SERVICE_APP") != "$tree" ]]
}

# 組 App 時寫的版本：App 自己的版本號（appVersion，見 scripts/release-version.sh 的 part_version）。更早的發佈
# 版本沒記時寫 0.0.0（跟自己建的一樣），不拿整份的版本號頂替：會被當成 App 自己的版本。
app_version() {
  local version
  version=$(release_field "$1" appVersion)
  echo "${version:-0.0.0}"
}

# 正在跑的 Tap-Code.app（視窗那一個，不是服務）的程序：命令列剛好是 App 的執行檔、沒有參數。
app_pid() {
  local pid command
  while read -r pid command; do
    if [[ $command == "$1/Contents/MacOS/Tap-Code" ]]; then
      echo "$pid"
      return
    fi
  done < <(ps -axo pid=,command=)
}

# 換掉代管服務的 Tap-Code.app：用 $1 帶的材料照這份部署組一個新的（同一個磁碟上組好再搬過去），放到原本的位置。
# 之後重啟服務時，新的 App 發現簽名跟註冊時不同會重新註冊（AgentService.register）。組不出來時留著原本的 App、
# 照常更新。換掉了就把更新前開著的 App 的程序記在 REOPEN_APP，重啟後照新的 App 再打開（見 reopen_app）。
REOPEN_APP=''
sync_app() {
  local dir=$1 app=$SERVICE_APP work
  app_changes "$dir" || return 0
  work=$(dirname "$app")/.tap-code-app.$$
  rm -rf "$work"
  mkdir -p "$work"
  if ! bash "$dir/macos/assemble-app.sh" "$dir/macos" "$work/Tap-Code.app" --instance "$NAME" \
    --version "$(app_version "$dir")" --tree "$(release_field "$dir" appTree)" \
    --script "$dir/tap-code" >"$work/assemble.log" 2>&1; then
    warn "未能从 $dir 构建 Tap-Code.app，保留 ${app}（$(tail -n 1 "$work/assemble.log")）"
    rm -rf "$work"
    return 0
  fi
  REOPEN_APP=$(app_pid "$app")
  mv "$app" "$work/previous.app" || die "无法替换 $app"
  if ! mv "$work/Tap-Code.app" "$app"; then
    mv "$work/previous.app" "$app"
    die "无法替换 $app"
  fi
  rm -rf "$work"
  echo "已将 Tap-Code.app（${app}）更新至应用版本 $(app_version "$dir")"
}

# 換掉 App 之前開著的那一個（sync_app 記下的程序）：結束它、打開新的（頁面跟著換成新版）。
reopen_app() {
  local pid=$REOPEN_APP
  REOPEN_APP=''
  [[ -n $pid ]] || return 0
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  open "$SERVICE_APP" 2>/dev/null || warn "请打开 $SERVICE_APP 以使用新的 Tap-Code.app"
}

# 新格式的版本號（aa.bb、pre-aa.bb.cc、pre-aa.bb.cc-local.N）排序用的鍵：
# 依序比 aa、bb、cc，正式版的 cc 算 0（同一個 aa.bb 的預覽版比正式版新），本機建置照它的 cc 算。舊格式（semver、
# 整數的建置號）與看不懂的沒有鍵（傳回 1）。
numbered_key() {
  local major minor pre=0
  if [[ $1 =~ ^(pre|dev)-(0|[1-9][0-9]{0,11})\.(0|[1-9][0-9]{0,11})\.([1-9][0-9]{0,11})(-local\.[1-9][0-9]{0,11})?$ ]]; then
    major=${BASH_REMATCH[2]} minor=${BASH_REMATCH[3]} pre=${BASH_REMATCH[4]}
  elif [[ $1 =~ ^(0|[1-9][0-9]{0,11})\.(0|[1-9][0-9]{0,11})$ && $1 != 0.0 ]]; then
    major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
  else
    return 1
  fi
  printf '%012d%012d%012d\n' "$major" "$minor" "$pre"
}

# $1 比 $2 新（兩個都是新格式）。
numbered_newer() {
  local a b LC_ALL=C
  a=$(numbered_key "$1") && b=$(numbered_key "$2") && [[ $a > $b ]]
}

# 執行內核 $2 夠不夠新、能不能提供需要 $1（minCore）的網頁版：舊格式的執行內核一律不夠，$1 看不懂也不算夠。
# 後端（server/src/update/web.rs 的 core_satisfies）照同樣的規則。
core_satisfies() {
  local min core LC_ALL=C
  min=$(numbered_key "$1") && core=$(numbered_key "$2") && [[ ! $core < $min ]]
}

# 網頁版的包帶的 web-release.json 裡的一項（格式不一定是一行一項）：只認字串或數字的值，而且只收版本號、建置號、
# 提交與指紋用得到的字元（寫進 release.json 不必跳脫）。$1 是資料夾。
web_field() {
  tr -d '\n\r' <"$1/web-release.json" 2>/dev/null |
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([A-Za-z0-9._+-]*\)[\",}[:space:]].*/\\1/p" | head -n 1
}

# 硬連結一個檔或一整個資料夾（同一份內容，不多佔空間）；做不到（不同的磁碟、macOS 的 cp 沒有 -l）時複製。
link_copy() {
  if [[ -d $1 ]]; then
    cp -al "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -a "$1" "$2"; }
  else
    ln "$1" "$2" 2>/dev/null || cp -p "$1" "$2"
  fi
}

# Mac 換執行內核時不讓舊版一體包裡的網頁版變舊：僅在目標包本身仍帶網頁資源
# （舊版一體包、過渡格式的執行內核包）時比較。Linux 的網頁版放在 web-client/（見 adopt_web）。
keeps_web() {
  local from=$1 served bundled
  has_pages "$from" || return 1
  [[ -f $CURRENT/release.json ]] || return 1
  served=$(release_field "$CURRENT" webVersion)
  bundled=$(release_field "$from" webVersion)
  numbered_key "$served" >/dev/null || return 1
  if numbered_key "$bundled" >/dev/null; then
    numbered_newer "$served" "$bundled" || return 1
  fi
  core_satisfies "$(release_field "$CURRENT" webMinCore)" "$(release_field "$from" version)" || return 1
  [[ -f $CURRENT/app-web/index.html && -d $CURRENT/plugins/default && -d $CURRENT/themes/default ]]
}

served_web_version() {
  local v=''
  if [[ -f $WEB_CURRENT/web-release.json ]]; then
    v=$(web_field "$WEB_CURRENT" version)
  fi
  if [[ -z $v && -f $CURRENT/release.json ]]; then
    v=$(release_field "$CURRENT" webVersion)
  fi
  printf '%s' "$v"
}

web_release_names() {
  [[ -d $WEB_RELEASES ]] || return 0
  (cd "$WEB_RELEASES" && find . -mindepth 1 -maxdepth 1 -type d ! -name '.*') | sed 's|^\./||' | LC_ALL=C sort
}

current_web_release() {
  [[ -L $WEB_CURRENT ]] || return 1
  basename "$(readlink "$WEB_CURRENT")"
}

switch_web_to() {
  ln -sfn "releases/$1" "$WEB_CLIENT/.current.next"
  rename_onto "$WEB_CLIENT/.current.next" "$WEB_CURRENT"
}

# web-client/installed.json 裡的一項（後端的網頁端更新器寫同一份，見 server/src/update/web.rs）。
web_receipt_field() {
  sed -n "s/^  \"$1\": \"\\([^\"]*\\)\".*/\\1/p" "$WEB_CLIENT/installed.json" 2>/dev/null | head -n 1 || true
}

# 換上 web-client/releases/$1 之後寫收據：版本、頻道與換之前的那一份 $2（rollback --web 回到它，清理時留著它）。
write_web_receipt() {
  local folder=$1 previous=$2 channel tmp
  channel=$(web_field "$WEB_RELEASES/$folder" channel)
  tmp=$WEB_CLIENT/.installed.json.tmp$$
  {
    echo '{'
    echo "  \"version\": \"$(web_field "$WEB_RELEASES/$folder" version)\","
    case $channel in stable | preview | dev) echo "  \"channel\": \"$channel\"," ;; esac
    [[ -z $previous || $previous == "$folder" ]] || echo "  \"previous\": \"$previous\","
    echo "  \"installedAt\": $(($(date +%s) * 1000))"
    echo '}'
  } >"$tmp"
  chmod 0600 "$tmp"
  mv -f "$tmp" "$WEB_CLIENT/installed.json"
}

# web-client/releases 裡配得上執行內核 $1（release.json 所在的資料夾）、版本最新的一份；都配不上時傳回 1。
fitting_web_release() {
  local name key best='' best_key='' LC_ALL=C
  while IFS= read -r name; do
    [[ -f $WEB_RELEASES/$name/app-web/index.html ]] && web_fits "$WEB_RELEASES/$name" "$1" || continue
    key=$(numbered_key "$(web_version_of "$WEB_RELEASES/$name")") || key=0
    [[ -z $best || $key > $best_key ]] || continue
    best=$name best_key=$key
  done < <(web_release_names)
  [[ -n $best ]] && printf '%s\n' "$best"
}

# 只留最新的幾份網頁版，正在用的與收據記的上一份一定留著；還能回退到的執行內核配不上正在用的網頁版時，另留一份配得上的
# （fit_web_to 換回它）。
prune_web() {
  local current previous name excess core kept=' '
  current=$(current_web_release || true)
  previous=$(web_receipt_field previous)
  while IFS= read -r core; do
    [[ -z $current ]] || ! web_fits "$WEB_RELEASES/$current" "$RELEASES/$core" || continue
    ! name=$(fitting_web_release "$RELEASES/$core") || kept+="$name "
  done < <(release_names)
  excess=$(($(web_release_names | wc -l) - KEEP))
  while IFS= read -r name; do
    ((excess > 0)) || break
    [[ $name == "$current" || $name == "$previous" || $kept == *" $name "* ]] && continue
    rm -rf "${WEB_RELEASES:?}/$name"
    excess=$((excess - 1))
  done < <(web_release_names)
}

# 舊版一體包（與缺 web-release.json 的過渡格式包）照 release.json 的 web* 幾項寫一份 web-release.json：更早的沒有
# 介面等級，照 1 算。$1 是資料夾。
legacy_web_release() {
  local from=$1 wver wbuild wmin wcommit
  wver=$(release_field "$from" webVersion)
  [[ -n $wver ]] || wver=$(release_field "$from" version)
  [[ -n $wver ]] || wver=legacy
  wbuild=$(release_field "$from" webBuild)
  wmin=$(release_field "$from" webMinCore)
  wcommit=$(release_field "$from" web)
  [[ -n $wcommit ]] || wcommit=$(release_field "$from" commit)
  cat <<EOF
{
  "version": "$wver",
  "build": "${wbuild:-0}",
  "commit": "$wcommit",
  "webTree": "$(release_field "$from" webTree)",
  "minCore": "${wmin:-0.1}",
  "clientApiLevel": 1,
  "minCoreLevel": 1,
  "minCoreVersion": "0.1"
}
EOF
}

# 一份網頁版（$1 是帶 app-web/ 的資料夾）的版本號。
web_version_of() {
  local version
  if [[ -f $1/web-release.json ]]; then
    web_field "$1" version
    return
  fi
  version=$(release_field "$1" webVersion)
  [[ -n $version ]] || version=$(release_field "$1" version)
  printf '%s\n' "$version"
}

# 一份網頁版（$1 是帶 app-web/ 的資料夾）配不配得上執行內核 $2（release.json 所在的資料夾）：照介面等級比（後端的
# core_satisfies_compat 同樣的規則），沒有等級時照 minCore 比版本號（舊格式版本號的執行內核無從比較，不擋）；網頁版的
# 介面等級也不能低於執行內核要求的。
web_fits() {
  local dir=$1 core=$2 min level client core_level core_version min_client
  if [[ -f $dir/web-release.json ]]; then
    min=$(web_field "$dir" minCore)
    level=$(web_field "$dir" minCoreLevel)
    client=$(web_field "$dir" clientApiLevel)
  else
    min=$(release_field "$dir" webMinCore)
    min=${min:-0.1} level=1 client=1
  fi
  core_level=$(release_field "$core" coreApiLevel)
  core_version=$(release_field "$core" version)
  if [[ $level =~ ^[0-9]+$ && $core_level =~ ^[0-9]+$ ]]; then
    ((core_level >= level)) || return 1
  elif numbered_key "$core_version" >/dev/null; then
    core_satisfies "$min" "$core_version" || return 1
  fi
  min_client=$(release_field "$core" minClientLevel)
  [[ ! $client =~ ^[0-9]+$ || ! $min_client =~ ^[0-9]+$ ]] || ((client >= min_client))
}

# 做出一份 web-client/releases/<版本> 並換過去（PLACED_WEB 記下資料夾名稱）：$1 是帶 app-web/ 的資料夾（獨立的網頁包、
# 過渡格式的執行內核包或舊版一體包的發佈版本），bridge/、plugins/default、themes/default 有就一起帶；web-release.json
# 有就照抄，沒有時照 release.json 補一份。網頁版的檔案只當靜態檔：複製內容，不保留執行權限。
PLACED_WEB=''
place_web() {
  local from=$1 stage id old_stage='' previous part
  install -d -m 0755 "$APP" "$WEB_CLIENT" "$WEB_RELEASES"
  # 上次沒做完的暫存。
  find "$WEB_RELEASES" -mindepth 1 -maxdepth 1 -name '.*' -exec rm -rf {} +
  stage=$WEB_RELEASES/.stage.$$
  install -d -m 0755 "$stage"
  cp -R "$from/app-web" "$stage/app-web"
  rm -rf "$stage/app-web/manage"
  if [[ -d $from/bridge ]]; then
    cp -R "$from/bridge" "$stage/bridge"
  else
    install -d -m 0755 "$stage/bridge"
  fi
  chmod -R a-x,u+rwX,go+rX "$stage/app-web" "$stage/bridge"
  custom_dirs
  for part in plugins themes; do
    install -d -m 0755 "$stage/$part"
    if [[ -d $from/$part/default ]]; then
      cp -R "$from/$part/default" "$stage/$part/default"
      chmod -R a-x,u+rwX,go+rX "$stage/$part/default"
    else
      install -d -m 0755 "$stage/$part/default"
    fi
    ln -s "$DATA/$part" "$stage/$part/custom"
  done
  if [[ -f $from/web-release.json ]]; then
    cp "$from/web-release.json" "$stage/web-release.json"
  else
    legacy_web_release "$from" >"$stage/web-release.json"
  fi
  chmod 0644 "$stage/web-release.json"
  id=$(printf '%s' "$(web_field "$stage" version)" | tr -c 'A-Za-z0-9._-' '-')
  if [[ -z $id ]]; then
    rm -rf "$stage"
    die "$from 中网页客户端的版本号无法识别。"
  fi
  previous=$(current_web_release || true)
  if [[ -e $WEB_RELEASES/$id ]]; then
    old_stage=$WEB_RELEASES/.prev-$id.$$
    mv "$WEB_RELEASES/$id" "$old_stage"
  fi
  mv "$stage" "$WEB_RELEASES/$id"
  switch_web_to "$id"
  [[ -z $old_stage ]] || rm -rf "$old_stage"
  write_web_receipt "$id" "$previous"
  prune_web
  PLACED_WEB=$id
}

# Linux 換執行內核（$1 是要換上的那一份）時把網頁版放進 web-client/：在這一份帶的（過渡格式的執行內核包與舊版一體包）、
# 正在用的舊版一體包帶的（含回退到舊版後由舊後端單獨換上的「+web-」版本）與已裝的（web-client/current）之中，取配得上
# 新執行內核、版本最新的一份。版本號看不懂（舊格式）時排在最後，彼此照這個順序取；版本號一樣時留著已裝的。已裝的只換成
# 配得上的；沒裝過而都配不上時照最新的一份放進去（總比打不開網頁好），並提醒更新。換之前的那一份記在 WEB_BEFORE：
# 新版本起不來而換回去時一起換回（restore_web）。
WEB_BEFORE=''
adopt_web() {
  local from=$1 kind dir version key fit best='' best_dir='' best_key='' best_version='' best_fit=0 installed='' kept
  local bundled='' LC_ALL=C
  WEB_BEFORE=$(current_web_release || true)
  for kind in bundle running installed; do
    case $kind in
      bundle) [[ -f $from/app-web/index.html ]] || continue; dir=$from ;;
      running) [[ -f $CURRENT/app-web/index.html ]] || continue; dir=$CURRENT ;;
      installed) [[ -L $WEB_CURRENT && -f $WEB_CURRENT/app-web/index.html ]] || continue; dir=$WEB_CURRENT ;;
    esac
    version=$(web_version_of "$dir")
    case $kind in bundle) bundled=$version ;; installed) installed=$version ;; esac
    fit=0
    ! web_fits "$dir" "$from" || fit=1
    key=$(numbered_key "$version") || key=0
    key=$fit$key
    if [[ -z $best || $key > $best_key || ( $kind == installed && $key == "$best_key" && $version == "$best_version" ) ]]; then
      best=$kind best_dir=$dir best_key=$key best_version=$version best_fit=$fit
    fi
  done
  [[ -n $best ]] || return 0
  # 都配不上（換到較舊的執行內核）：之前用過的網頁版裡有配得上的就換回它。
  if ((!best_fit)) && [[ -n $installed ]] && kept=$(fitting_web_release "$from"); then
    use_kept_web "$kept"
    return 0
  fi
  if [[ $best == installed ]] || { ((!best_fit)) && [[ -n $installed ]]; }; then
    if [[ -n $bundled && $bundled != "$installed" ]] && ((best_fit)); then
      echo "保留已安装的网页客户端 ${installed}（比更新包带的 $bundled 新）"
    fi
    ((best_fit)) ||
      warn "网页客户端 ${installed} 可能与执行内核 $(release_field "$from" version) 不兼容；请在“设置 → 版本与更新”中更新网页客户端。"
    return 0
  fi
  place_web "$best_dir"
  if [[ $best == bundle ]]; then
    echo "网页客户端：换上更新包带的 $(web_field "$WEB_RELEASES/$PLACED_WEB" version)"
  else
    echo "网页客户端：将正在提供的 $(web_field "$WEB_RELEASES/$PLACED_WEB" version) 移入 $WEB_CLIENT"
  fi
  ((best_fit)) ||
    warn "网页客户端 $(web_field "$WEB_RELEASES/$PLACED_WEB" version) 可能与执行内核 $(release_field "$from" version) 不兼容；请在“设置 → 版本与更新”中更新网页客户端。"
}

# 換到 web-client/releases/$1（配得上換過之後的執行內核），原本的記在收據。
use_kept_web() {
  local before
  before=$(current_web_release || true)
  switch_web_to "$1"
  write_web_receipt "$1" "$before"
  echo "网页客户端已换回与该执行内核兼容的 $(web_version_of "$WEB_CURRENT")（原 $(web_version_of "$WEB_RELEASES/$before")）"
}

# 執行內核要回退到 $1（release.json 所在的資料夾）：正在提供的網頁版它提供不了（大檔只存 .br 的網頁版，舊執行內核在
# http 的區域網路位址上找不到原檔）時，換成配得上的一份：先找之前用過的，再用那一版自己帶的。都沒有時提醒。
fit_web_to() {
  local core=$1 name
  WEB_BEFORE=$(current_web_release || true)
  [[ $SERVICE != launchd && -f $WEB_CURRENT/app-web/index.html ]] || return 0
  ! web_fits "$WEB_CURRENT" "$core" || return 0
  if name=$(fitting_web_release "$core"); then
    use_kept_web "$name"
  elif [[ -f $core/app-web/index.html ]] && web_fits "$core" "$core"; then
    place_web "$core"
    echo "网页客户端：换上该版本自带的 $(web_field "$WEB_RELEASES/$PLACED_WEB" version)"
  else
    warn "网页客户端 $(web_version_of "$WEB_CURRENT") 与执行内核 $(release_field "$core" version) 不兼容，且没有可换回的版本；请执行 $NAME update 更新执行内核与网页客户端。"
  fi
}

# 新版本未通過健康檢查而換回上一版時，網頁版也換回 adopt_web 換之前的那一份（新的網頁版可能配不上舊的執行內核）。
restore_web() {
  local now
  [[ -n $WEB_BEFORE && -f $WEB_RELEASES/$WEB_BEFORE/app-web/index.html ]] || return 0
  now=$(current_web_release || true)
  [[ $now != "$WEB_BEFORE" ]] || return 0
  switch_web_to "$WEB_BEFORE"
  write_web_receipt "$WEB_BEFORE" "$now"
  echo "网页客户端已换回 $(web_version_of "$WEB_RELEASES/$WEB_BEFORE")"
}

# 一份發佈版本：從 $2（check_bundle 看過的資料夾）做出 releases/<時間>-<版本>，換過去。$1 是 full（用這份的
# 後端）或 web（沿用正在用的後端，只換前端、插件、主題與這支腳本）。
publish() {
  local kind=$1 from=$2 id stage version backend key value web_from shown_web is_mac=0 persisted_stamp=''
  version=$(release_field "$from" version)
  if [[ $SERVICE == launchd || ( $MODE == test && ${TAP_CODE_TEST_SERVICE:-} == launchd ) ]]; then
    is_mac=1
  fi
  web_from=''
  if ((is_mac)); then
    # Mac：網頁版、標注腳本與預設的插件、主題跟著發佈版本（只有舊版一體包與過渡格式的包帶著）；正在提供的比較新時
    # 沿用它（keeps_web）。
    web_from=$from
    if keeps_web "$from"; then
      web_from=$CURRENT
      echo "保留正在提供的网页客户端 $(release_field "$CURRENT" webVersion)（比更新包带的 $(release_field "$from" webVersion) 新）"
    fi
    # 桌面用戶端掛上後會將較新的預設插件與主題保存到資料目錄 web-defaults/<stamp>/（見 server/src/app_site.rs）。
    if [[ -f $DATA/web-defaults/current ]]; then
      persisted_stamp=$(LC_ALL=C tr -d ' \t\r\n' <"$DATA/web-defaults/current" 2>/dev/null || true)
      case $persisted_stamp in
        '' | .* | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*) persisted_stamp='' ;;
      esac
      (( ${#persisted_stamp} <= 160 )) || persisted_stamp=''
    fi
  else
    # Linux：網頁版只放在 web-client/（後端先找那裡），發佈版本不另帶一份，release.json 也不記網頁版的幾項：網頁版
    # 之後由後端單獨更新，記在這裡的會過時。
    adopt_web "$from"
  fi
  id="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%s' "$version" | tr -c 'A-Za-z0-9._-' '-')"
  stage=$RELEASES/.$id
  install -d -m 0755 "$APP" "$RELEASES"
  # 上次沒做完的暫存。
  find "$RELEASES" -mindepth 1 -maxdepth 1 -name '.*' -exec rm -rf {} +
  install -d -m 0755 "$stage"
  if [[ $kind == full ]]; then
    install -m 0755 "$from/tap-code-server" "$stage/tap-code-server"
    [[ ! -x $from/git-remote-tap-pool ]] || install -m 0755 "$from/git-remote-tap-pool" "$stage/git-remote-tap-pool"
    backend=$(release_field "$from" commit)
  else
    ln "$CURRENT/tap-code-server" "$stage/tap-code-server" 2>/dev/null ||
      cp -p "$CURRENT/tap-code-server" "$stage/tap-code-server"
    if [[ -x $CURRENT/git-remote-tap-pool ]]; then
      ln "$CURRENT/git-remote-tap-pool" "$stage/git-remote-tap-pool" 2>/dev/null ||
        cp -p "$CURRENT/git-remote-tap-pool" "$stage/git-remote-tap-pool"
    fi
    backend=$(release_field "$CURRENT" backend)
  fi
  [[ ! -f $from/tap-code ]] || install -m 0755 "$from/tap-code" "$stage/tap-code"
  # macOS 的包帶的 Tap-Code.app 材料：留著，回到這一版時照它換回這一版的 App。
  [[ ! -d $from/macos ]] || cp -R "$from/macos" "$stage/macos"
  if [[ -z $web_from ]]; then
    :
  elif [[ $web_from == "$CURRENT" ]]; then
    # 沿用正在提供的網頁版：同一份內容（硬連結），React 網頁端（web/）已經不在新格式的包裡。
    [[ ! -d $CURRENT/app-web ]] || link_copy "$CURRENT/app-web" "$stage/app-web"
    [[ ! -d $CURRENT/bridge ]] || link_copy "$CURRENT/bridge" "$stage/bridge"
  else
    # React 網頁端：以後的發佈包可能不帶（只帶 Flutter 網頁版，或純執行內核包完全不帶）。
    if [[ -d $from/web ]]; then
      cp -a "$from/web" "$stage/web"
      # 這一版自己建出來的前端檔案（下一版照它決定要帶哪些舊檔）。
      (cd "$stage/web/assets" && find . -maxdepth 1 -type f) | sed 's|^\./||' | LC_ALL=C sort >"$stage/web-assets.list"
      keep_old_assets "$stage/web/assets"
    fi
    # Flutter 網頁版（舊版一體包才有；純執行內核包不含 app-web/ 與 bridge/）。
    [[ ! -d $from/app-web ]] || cp -a "$from/app-web" "$stage/app-web"
    [[ ! -d $from/bridge ]] || cp -a "$from/bridge" "$stage/bridge"
  fi
  # 自建的插件與主題在資料目錄（即使純執行內核包也建立 $DATA/plugins 與 $DATA/themes 並掛好 custom 連結）。
  custom_dirs
  for part in plugins themes; do
    install -d -m 0755 "$stage/$part"
    if [[ -z $web_from ]]; then
      :
    elif [[ $web_from == "$CURRENT" && -d $CURRENT/$part/default ]]; then
      link_copy "$CURRENT/$part/default" "$stage/$part/default"
    elif [[ -d $from/$part/default ]]; then
      tar -C "$from/$part" --exclude=node_modules -cf - default | tar -C "$stage/$part" -xf -
    elif ((is_mac)) && [[ -d $CURRENT/$part/default ]] &&
      ! { [[ -n $persisted_stamp && -d $DATA/web-defaults/$persisted_stamp/$part/default ]]; }; then
      # 純執行內核包不含預設插件與主題：若資料目錄尚未保存桌面用戶端提供的一份（web-defaults/），
      # 從正在使用的發佈版本沿用（含連續更新與回退後再更新），避免只用手機更新時預設插件與主題消失；
      # 已有保存的那一份時不沿用，避免舊版本覆蓋較新的預設資源。
      link_copy "$CURRENT/$part/default" "$stage/$part/default"
    fi
    ln -s "$DATA/$part" "$stage/$part/custom"
  done
  # 版本資訊照抄要裝的那一份，再加上這一份自己的（舊的設定頁讀 backend、web 這兩項）；網頁版的幾項照網頁版的來源。
  {
    echo '{'
    echo "  \"id\": \"$id\","
    echo "  \"kind\": \"$kind\","
    for key in version channel commit coreApiLevel minClientLevel minClientVersion webVersion webBuild webTree webMinCore serverVersion serverTree coreTree appVersion appTree parsers platform builtAt; do
      case $key in
        web*)
          [[ -n $web_from ]] || continue
          value=$(release_field "$web_from" "$key")
          ;;
        *) value=$(release_field "$from" "$key") ;;
      esac
      [[ -z $value ]] || echo "  \"$key\": \"$value\","
    done
    echo "  \"backend\": \"$backend\","
    if [[ -n $web_from ]] && has_pages "$web_from"; then
      if [[ $web_from == "$CURRENT" ]]; then
        echo "  \"web\": \"$(release_field "$CURRENT" web)\","
      else
        echo "  \"web\": \"$(release_field "$from" commit)\","
      fi
    fi
    echo "  \"deployedAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\""
    echo '}'
  } >"$stage/release.json"
  # macOS：從網路下載的 App 裡帶的檔案有隔離屬性，照原樣複製出來的後端不能直接執行（沒有公證）。
  [[ $OS != Darwin ]] || xattr -dr com.apple.quarantine "$stage" 2>/dev/null || true
  [[ ! -e $RELEASES/$id ]] || die "$RELEASES 中已有发布版本 $id"
  mv "$stage" "$RELEASES/$id"
  switch_to "$id"
  shown_web=$(release_field "$RELEASES/$id" webVersion)
  [[ -n $shown_web ]] || shown_web=$(served_web_version)
  if [[ -n $shown_web ]]; then
    echo "发布版本 ${id}（${kind}）：Tap-Code ${version}，网页 ${shown_web}，执行内核 $(release_field "$RELEASES/$id" serverVersion)"
  else
    echo "发布版本 ${id}（${kind}）：Tap-Code ${version}，执行内核 $(release_field "$RELEASES/$id" serverVersion)"
  fi
  prune
}

# 網頁版的包解開的資料夾（後端下載、核對、解開在 pending/web-<版本>/）是不是完整、安全、這個執行內核提供得了：只有
# app-web/、bridge/、plugins/default/、themes/default/ 與 web-release.json，沒有連結、特殊檔與多處連結的檔（只當靜態
# 檔提供），版本號與需要的執行內核（minCore）讀得懂，而且正在用的執行內核夠新。
# $2 是要配的執行內核（release.json 所在的資料夾），預設是正在用的；全新安裝時先拿要裝的那一份檢查，不合就什麼都不建。
check_web_bundle() {
  local dir=$1 against=${2:-$CURRENT} version min core
  [[ -d $dir && -f $dir/web-release.json ]] || die "$dir 缺少 web-release.json。"
  version=$(web_field "$dir" version)
  min=$(web_field "$dir" minCore)
  numbered_key "$version" >/dev/null || die "$dir/web-release.json 的版本号无法识别。"
  numbered_key "$min" >/dev/null || die "$dir/web-release.json 缺少需要的执行内核版本（minCore）。"
  [[ -f $dir/app-web/index.html && -d $dir/bridge && -d $dir/plugins/default && -d $dir/themes/default ]] ||
    die "$dir 中的网页客户端不完整。"
  [[ -z $(find "$dir" -mindepth 1 -maxdepth 1 ! -name app-web ! -name bridge ! -name plugins ! -name themes \
    ! -name web-release.json -print -quit) &&
    -z $(find "$dir/plugins" "$dir/themes" -mindepth 1 -maxdepth 1 ! -name default -print -quit) ]] ||
    die "$dir 中含有网页客户端以外的文件，已拒绝。"
  [[ -z $(find "$dir" \( ! -type f ! -type d \) -print -quit) && -z $(find "$dir" -type f -links +1 -print -quit) ]] ||
    die "$dir 中含有链接或特殊文件，已拒绝。"
  core=$(release_field "$against" version)
  local min_level core_level min_ver
  min_level=$(web_field "$dir" minCoreLevel)
  core_level=$(release_field "$against" coreApiLevel)
  if [[ $min_level =~ ^[0-9]+$ && $core_level =~ ^[0-9]+$ ]]; then
    min_ver=$(web_field "$dir" minCoreVersion)
    (( core_level >= min_level )) ||
      die "网页客户端 ${version} 需要执行内核 ${min_ver:-$min} 或更新版本，请先更新执行内核（当前 ${core:-未知}）。"
  else
    core_satisfies "$min" "$core" ||
      die "网页客户端 ${version} 需要执行内核 ${min} 或更新版本，请先更新执行内核（当前 ${core:-未知}）。"
  fi
}

# 安裝或換上獨立網頁用戶端（純執行內核部署寫入 <app_root>/web-client/releases/<ver> 與 <app_root>/web-client/current -> releases/<ver>，
# 不改動執行內核版本目錄；若當前仍為內建 app-web/ 的舊版一體包，保留過渡期 +web-<ver> 版本目錄以相容舊版回退與 CLI 檢查）。
publish_web_legacy_combined() {
  local from=$1 base id n=2 stage core version key value part
  core=$(release_field "$CURRENT" version)
  version=$(web_field "$from" version)
  base="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%s+web-%s' "$core" "$version" | tr -c 'A-Za-z0-9._+-' '-')"
  id=$base
  while [[ -e $RELEASES/$id ]]; do
    id=$base-$n
    n=$((n + 1))
  done
  stage=$RELEASES/.$id
  install -d -m 0755 "$APP" "$RELEASES"
  find "$RELEASES" -mindepth 1 -maxdepth 1 -name '.*' -exec rm -rf {} +
  install -d -m 0755 "$stage"
  ln "$CURRENT/tap-code-server" "$stage/tap-code-server" 2>/dev/null ||
    cp -p "$CURRENT/tap-code-server" "$stage/tap-code-server"
  if [[ -x $CURRENT/git-remote-tap-pool ]]; then
    ln "$CURRENT/git-remote-tap-pool" "$stage/git-remote-tap-pool" 2>/dev/null ||
      cp -p "$CURRENT/git-remote-tap-pool" "$stage/git-remote-tap-pool"
  fi
  [[ ! -f $CURRENT/tap-code ]] ||
    ln "$CURRENT/tap-code" "$stage/tap-code" 2>/dev/null ||
    install -m 0755 "$CURRENT/tap-code" "$stage/tap-code"
  [[ ! -d $CURRENT/macos ]] || cp -R "$CURRENT/macos" "$stage/macos"
  cp -R "$from/app-web" "$stage/app-web"
  rm -rf "$stage/app-web/manage"
  cp -R "$from/bridge" "$stage/bridge"
  # release.json 沒有網頁版的介面等級：帶著它自己的描述檔，之後換執行內核時才判斷得出配不配得上（web_fits）。
  install -m 0644 "$from/web-release.json" "$stage/web-release.json"
  chmod -R a-x,u+rwX,go+rX "$stage/app-web" "$stage/bridge"
  custom_dirs
  for part in plugins themes; do
    install -d -m 0755 "$stage/$part"
    cp -R "$from/$part/default" "$stage/$part/default"
    chmod -R a-x,u+rwX,go+rX "$stage/$part/default"
    ln -s "$DATA/$part" "$stage/$part/custom"
  done
  {
    echo '{'
    echo "  \"id\": \"$id\","
    echo '  "kind": "web",'
    for key in version channel commit coreApiLevel minClientLevel minClientVersion serverVersion serverTree coreTree appVersion appTree parsers platform builtAt; do
      value=$(release_field "$CURRENT" "$key")
      [[ -z $value ]] || echo "  \"$key\": \"$value\","
    done
    echo "  \"webVersion\": \"$version\","
    for pair in webBuild:build webTree:webTree webMinCore:minCore; do
      value=$(web_field "$from" "${pair#*:}")
      [[ -z $value ]] || echo "  \"${pair%:*}\": \"$value\","
    done
    echo "  \"backend\": \"$(release_field "$CURRENT" backend)\","
    echo "  \"web\": \"$(web_field "$from" commit)\","
    echo "  \"deployedAt\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\""
    echo '}'
  } >"$stage/release.json"
  [[ $OS != Darwin ]] || xattr -dr com.apple.quarantine "$stage" 2>/dev/null || true
  mv "$stage" "$RELEASES/$id"
  switch_to "$id"
  echo "发布版本 ${id}（web）：Tap-Code ${core}，网页客户端 ${version}，执行内核 $(release_field "$RELEASES/$id" serverVersion)"
  prune
}

publish_web() {
  local from=$1
  if [[ -L $CURRENT ]] && has_pages "$CURRENT"; then
    publish_web_legacy_combined "$from"
    return
  fi
  place_web "$from"
  echo "网页客户端版本 ${PLACED_WEB}（web）：网页客户端 $(web_field "$WEB_RELEASES/$PLACED_WEB" version)，执行内核沿用 $(release_field "$CURRENT" version || true)"
}

# 換上一份網頁版（$1，check_web_bundle 看過的資料夾）：不重啟，開著的頁面自己換新。$2 是 1 時做完刪掉那個資料夾。
apply_web() {
  local dir=$1 drop=${2:-0}
  lock_deploy
  check_web_bundle "$dir"
  publish_web "$dir"
  healthy 10 || warn "$NAME 未响应健康检查（$(health_url)）"
  echo "网页客户端已更新到 $(web_field "$dir" version)，未重启 ${NAME}；已打开的页面会自动切换。"
  if ((drop)); then
    rm -rf "$dir"
  fi
}

# 只留最新的幾份，正在用的那份一定留著。
prune() {
  local current name excess
  current=$(current_release || true)
  excess=$(($(release_names | wc -l) - KEEP))
  while IFS= read -r name; do
    ((excess > 0)) || break
    [[ $name == "$current" ]] && continue
    rm -rf "${RELEASES:?}/$name"
    excess=$((excess - 1))
  done < <(release_names)
}

# macOS 的 LaunchAgent：登入後常駐、掛掉 3 秒後重開；後端由這支腳本的 run 啟動（讀設定檔、寫紀錄檔）。
# AbandonProcessGroup：重啟（部署、更新）只結束後端本身，跟 systemd 的 KillMode=process 一樣，會話的保管
# 程序照樣跑（它們本來就另開程序群組，這裡再保險一次）。
launchd_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Managed by tap-code ($(xml "$NAME")); install and update rewrite this file. -->
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml "$LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml "$LINK")</string>
    <string>--name</string>
    <string>$(xml "$NAME")</string>
    <string>run</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$(xml "$DATA")</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>3</integer>
  <key>AbandonProcessGroup</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>Umask</key>
  <integer>63</integer>
</dict>
</plist>
EOF
}

# 服務單元：路徑都寫在參數裡（比設定檔優先），設定檔只放監聽位址、來源與 PATH 這些。
register() {
  local tmp
  # Tap-Code.app 註冊的服務：plist 在 App 裡，只確定註冊了。
  if [[ -n $SERVICE_APP ]]; then
    "${CTL[@]}" enable --quiet "$NAME.service"
    link_command
    return
  fi
  tmp=$(mktemp)
  if [[ $SERVICE == launchd ]]; then
    launchd_plist >"$tmp"
  else
    {
      echo "# Managed by tap-code ($NAME); install and update rewrite this file."
      echo '[Unit]'
      echo "Description=Tap Code Core ($NAME)"
      if [[ $MODE == system ]]; then
        echo 'Wants=network-online.target'
        # 聽 Docker 網路的閘道時，要等 Docker 建好網路；起不來就一直重試。
        echo 'After=network-online.target docker.service'
      else
        echo 'After=network-online.target'
      fi
      echo 'StartLimitIntervalSec=0'
      echo
      echo '[Service]'
      echo 'Type=simple'
      # 服務在資料目錄裡跑：不依賴原始碼的倉庫（發佈包裝的根本沒有倉庫）。
      echo "WorkingDirectory=$DATA"
      [[ $MODE == system ]] && echo "Environment=HOME=$HOME"
      # 執行內核版本目錄以環境變數與參數提供（舊版執行檔亦支援 TAP_CODE_RELEASE_DIR）；不設 TAP_CODE_APP_DIR，
      # 由執行內核自動從 <app_root>/web-client/current 提供獨立網頁用戶端（舊版回退時仍可從 --web-dir 同層找 app-web）。
      echo "Environment=\"TAP_CODE_RELEASE_DIR=$CURRENT\""
      echo "EnvironmentFile=$ENV_FILE"
      echo "ExecStart=\"$CURRENT/tap-code-server\" --data-dir \"$DATA\" serve --release-dir \"$CURRENT\" --web-dir \"$CURRENT/web\" --plugins-dir \"$CURRENT/plugins\" --themes-dir \"$CURRENT/themes\""
      echo 'Restart=always'
      echo 'RestartSec=3'
      # 重啟（部署、更新）只結束後端本身：會話的 CLI 由各自的保管程序（tap-code-server hold）拿著，
      # 照樣跑，新的後端起來就接回去（見 server/src/holder.rs）。
      echo 'KillMode=process'
      echo 'TimeoutStopSec=30'
      # 新建的檔案（資料、回放、上傳）只有自己讀得到。
      echo 'UMask=0077'
      # 記憶體吃緊時先從別的程式（建置、瀏覽器）收回，後端與會話的 CLI 留在記憶體裡。
      echo 'MemoryLow=1G'
      echo
      echo '[Install]'
      if [[ $MODE == system ]]; then
        echo 'WantedBy=multi-user.target'
      else
        echo 'WantedBy=default.target'
      fi
    } >"$tmp"
  fi
  if [[ $MODE == user && $SERVICE == systemd ]] && ! systemctl --user show-environment >/dev/null 2>&1; then
    rm -f "$tmp"
    die "当前会话没有 systemd 用户服务管理器。请以 $(id -un) 正常登录（不要使用 su）后重试。"
  fi
  if [[ -f $UNIT ]] && cmp -s "$tmp" "$UNIT"; then
    rm -f "$tmp"
  else
    if [[ -f $UNIT ]] && ! grep -qE '(^# |<!-- )Managed by (tap-code|Tap-Code standalone)' "$UNIT"; then
      cp -p "$UNIT" "$UNIT.before-tap-code"
      echo "原服务单元已另存为 $UNIT.before-tap-code"
    fi
    mkdir -p "$(dirname "$UNIT")"
    install -m 0644 "$tmp" "$UNIT"
    rm -f "$tmp"
    "${CTL[@]}" daemon-reload
    echo "已写入 $UNIT"
  fi
  "${CTL[@]}" enable --quiet "$NAME.service"
  link_command
}

# tap-code 命令跟著正在用的版本（裡面有這支腳本）；更早的版本沒有時連到現在執行的這一支。
link_command() {
  mkdir -p "$(dirname "$LINK")"
  if [[ -f $CURRENT/tap-code ]]; then
    ln -sfn "$CURRENT/tap-code" "$LINK"
  else
    ln -sfn "$SELF" "$LINK"
  fi
}

# macOS：服務改由 Tap-Code.app（$1）註冊：plist 在 App 裡，系統設定的登入項目顯示 Tap-Code（這支腳本自己
# 寫的 LaunchAgent 是由 /bin/bash 啟動的，顯示成「bash」）。記下 App 在哪，之後的載入、卸下都請 App 做。
take_over() {
  local app
  app=$(cd "$1" 2>/dev/null && pwd -P) || die "找不到应用：$1"
  [[ -x $app/Contents/MacOS/Tap-Code && -f $app/Contents/Library/LaunchAgents/com.tap-code.app.$NAME.plist ]] ||
    die "$app 不是 $NAME 的 Tap-Code.app（缺少 com.tap-code.app.$NAME.plist）。"
  install -d -m 0700 "$CONF"
  printf '%s\n' "$app" >"$CONF/service-app"
  SERVICE_APP=$app
  app_label
}

# Tap-Code.app 打開時叫這個：已經裝好的部署，服務改由它註冊。原本這支腳本寫的 LaunchAgent 先卸下（後端
# 停止，會話由保管程序拿著），App 註冊好就啟動新的後端接回去；註冊不了就換回原本的。
cmd_app_service() {
  local previous legacy=0 status=0
  [[ $# -eq 1 ]] || usage
  [[ $SERVICE == launchd ]] || die "app-service 仅用于 Mac。"
  check_installed
  lock_deploy
  # 拿到鎖之後再讀一次：正在遷移時打開舊 App，等到的是遷移完的部署。
  setup
  # 已遷移到 LaunchAgent 的部署不交回舊 App（舊 App 打開時叫這個命令，這段字顯示在它的提示框裡）。
  [[ -n $SERVICE_APP ]] || die "此部署已迁移到系统服务（LaunchAgent），旧版托管应用不再管理执行内核。请改用「Tap Code」。"
  previous=$SERVICE_APP
  if [[ -f $UNIT ]]; then
    legacy=1
    launchctl bootout "gui/$(id -u)/com.tap-code.$NAME" 2>/dev/null || true
  fi
  take_over "$1"
  # 換了位置（App 搬過）：先取消原本的註冊，照新的位置再註冊。
  if [[ -n $previous && $previous != "$SERVICE_APP" ]]; then
    "$SERVICE_APP/Contents/MacOS/Tap-Code" --unregister "$NAME" >/dev/null 2>&1 || true
  fi
  (app_agent --register) || status=$?
  if ((status)); then
    if ((legacy)); then
      rm -f "$CONF/service-app"
      launchctl bootstrap "gui/$(id -u)" "$UNIT" 2>/dev/null || true
    fi
    exit "$status"
  fi
  rm -f "$UNIT"
  # 留著的發佈版本裡，部署腳本可能還不認得 App 註冊的服務（tap-code 命令與「回到上一版」用的是正在用的
  # 那一版裡的腳本）：換成這一支。之後的版本本來就帶著。
  local release
  for release in "$RELEASES"/*/; do
    if [[ -f ${release}tap-code ]] && ! grep -q 'service-app' "${release}tap-code"; then
      install -m 0755 "$SELF" "${release}tap-code"
    fi
  done
  link_command
  healthy 30 || die "$NAME 未通过健康检查（$(health_url)），请查看：$SERVICE_LOG"
  echo "$NAME 正在运行（$(health_url)）；现由 Tap-Code.app 运行服务（${SERVICE_APP}）。"
}

# 舊 Tap-Code.app（macos/）的遷移與退役：未遷移的部署在更新前自動遷移，遷移後自動移除舊 App。服務換成這支
# 腳本寫的 LaunchAgent 之後，結束舊 App、撤銷它的登入、移到废纸篓、刪它的偏好設定與頁面資料。只動這個部署的
# 那一份（legacy_app_of）：Flutter 客户端（com.tap-code.client）與別的部署的 App 都對不上。

# 這個部署的舊 App 的 bundle ID（macos/assemble-app.sh：預設的 tap-code 是 com.tap-code.app，其他是
# com.tap-code.app.<名稱>）。偏好設定、頁面資料與快取都照它命名。
legacy_app_id() {
  if [[ $NAME == tap-code ]]; then
    echo com.tap-code.app
  else
    echo "com.tap-code.app.$NAME"
  fi
}

# $1 是不是管這個部署的舊 App：bundle ID、Info.plist 的 TapCodeInstance 與 App 裡的服務 plist 都對得上
# （TapCodeInstance 與 service-app 是同一次加的，代管過服務的 App 都有）。
legacy_app_of() {
  local app=$1 info=$1/Contents/Info.plist
  [[ $app == /*.app && -d $app && ! -L $app && -x $app/Contents/MacOS/Tap-Code &&
    -f $app/Contents/Library/LaunchAgents/com.tap-code.app.$NAME.plist ]] || return 1
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null) == "$(legacy_app_id)" &&
    $(/usr/libexec/PlistBuddy -c 'Print :TapCodeInstance' "$info" 2>/dev/null) == "$NAME" ]]
}

# 把舊 App 代管的服務換成這支腳本寫的 LaunchAgent：沿用版本、資料、憑據與 server.env，會話由保管程序拿著；原本
# 在跑的照常啟動，已停止的維持停止；新服務起不來時換回舊 App 的註冊。成功後在設定資料夾的 legacy-app 記下舊 App
# 的位置（退役做完才刪，retire-app 照它再做一次）。沿用現有指令、資料及版本連結，完全不執行安裝／解除安裝。
migrate_service() {
  [[ -r $CURRENT/tap-code && -x $CURRENT/tap-code-server && -d $DATA ]] || die "旧版部署不完整"
  [[ ! -e $UNIT && ! -L $UNIT ]] || die "系统服务文件已存在，请先检查原有部署"
  local domain=gui/$(id -u) old=$SERVICE_APP old_label=$LABEL new_label=com.tap-code.$NAME
  local binary=$old/Contents/MacOS/Tap-Code old_state loaded=0
  [[ -x $binary && -f $old/Contents/Library/LaunchAgents/$old_label.plist ]] || die "未找到旧版托管应用，请先将其恢复至原位置"
  ! launchctl print "$domain/$new_label" >/dev/null 2>&1 || die "系统服务已加载，请先检查原有部署"
  old_state=$("$binary" --service-status "$NAME") || die "无法确认旧版托管应用的服务注册状态，请检查系统登录项"
  case $old_state in enabled) loaded=1 ;; not-registered) ;; *) die "暂时无法迁移此系统登录项" ;; esac
  if launchctl print "$domain/$old_label" >/dev/null 2>&1; then loaded=1; fi
  mkdir -p "$(dirname "$UNIT")"
  (
    local tmp marker=$CONF/service-app changed=0 registered=0 removed=0
    tmp=$(mktemp "$UNIT.XXXXXX")
    rollback_migration() {
      local result=$?
      rm -f "$tmp"
      if ((result != 0 && changed)); then
        if launchctl print "$domain/$new_label" >/dev/null 2>&1; then
          launchctl bootout "$domain/$new_label" || { warn "系统服务仍在运行，请检查登录项"; return; }
        fi
        if ((registered)); then rm -f "$UNIT"; fi
        if ((removed)); then printf '%s\n' "$old" >"$marker"; fi
        if ((loaded)); then "$binary" --register "$NAME" >/dev/null || warn "未能为旧版托管应用重新注册服务"; fi
      fi
    }
    trap rollback_migration EXIT
    trap 'exit 1' HUP INT TERM
    LABEL=$new_label
    launchd_plist >"$tmp"
    plutil -lint "$tmp" >/dev/null
    link_command
    changed=1
    if ((loaded)); then
      LABEL=$old_label
      app_agent --unregister
      local attempt
      for ((attempt = 0; attempt < 40; attempt++)); do
        launchctl print "$domain/$old_label" >/dev/null 2>&1 || break
        sleep 0.25
      done
      ! launchctl print "$domain/$old_label" >/dev/null 2>&1 || die "旧版托管应用的服务未停止"
    fi
    LABEL=$new_label
    SERVICE_APP=''
    rm "$marker"
    removed=1
    chmod 644 "$tmp"
    mv "$tmp" "$UNIT"
    registered=1
    if ((loaded)); then
      launchctl enable "$domain/$LABEL"
      launchctl bootstrap "$domain" "$UNIT"
      healthy 30 || die "系统服务未通过健康检查。"
    else
      launchctl disable "$domain/$LABEL"
    fi
    changed=0
  )
  printf '%s\n' "$old" >"$CONF/legacy-app"
}

# migrate-launch-agent：僅在使用者明確要求時（命令列、客户端的「迁移至 LaunchAgent」）交接既有服務，接著退役舊 App。
# 已遷移的不再做（舊 App 沒移乾淨時用 retire-app）。
cmd_migrate_launch_agent() {
  local old
  [[ $SERVICE == launchd ]] || die "迁移仅适用于 macOS"
  lock_deploy
  setup
  [[ -n $SERVICE_APP ]] || { [[ -f $UNIT ]] && return 0; die "未找到由旧版托管应用管理的执行内核"; }
  old=$SERVICE_APP
  migrate_service
  setup
  retire_legacy_app "$old" || true
  echo "已迁移到系统服务，请使用「Tap Code」维护。${RETIRE_NOTE}"
}

# apply 之前（apply_dir）：還由舊 App 代管的部署先遷移、退役舊 App，再換版本。換版本的是新下載那一份帶的這支腳本
# （設定的「关于与更新」經 server/src/update.rs 的 start_apply、tap-code update、客户端的「更新内核」都一樣），所以
# 換到帶這一段的版本時就會遷移。遷移失敗時不換版本，照舊由舊 App 代管。遷移在子殼層裡照常 set -e：放在 if、|| 裡時
# bash 會停用 set -e，失敗的命令不會停下來。
MIGRATED=''
migrate_before_apply() {
  local old=$SERVICE_APP status=0
  echo "==> 此部署仍由旧版托管应用管理，更新前先迁移到系统服务（LaunchAgent）"
  set +e
  (
    set -e
    migrate_service
  )
  status=$?
  set -e
  setup
  ((status == 0)) ||
    die "未能迁移到系统服务，未更新；执行内核仍由旧版托管应用管理。请按上方提示处理后重新更新，或执行：$NAME migrate-launch-agent"
  retire_legacy_app "$old" || true
  MIGRATED="已迁移到系统服务，请使用「Tap Code」维护。${RETIRE_NOTE}"
  echo "$MIGRATED"
}

# 移到废纸篓，印出放到哪裡。macOS 15 起有 /usr/bin/trash（跟 Finder 一樣，同名時加上時間）；更早的系統搬進
# ~/.Trash。LaunchServices 不打開废纸篓裡的 App（「登录时打开」與手動打開都一樣）。TAP_CODE_TRASH 給測試用：搬進
# 那個資料夾。
to_trash() {
  local item=$1 trash=${TAP_CODE_TRASH:-} output target
  if [[ -z $trash && -x /usr/bin/trash ]]; then
    output=$(/usr/bin/trash -v -s "$item" 2>&1) && [[ ! -e $item ]] || return 1
    # 印的是「# Moved "<原位置>" to "<废纸篓裡的位置>"」。
    target=${output##*\" to \"}
    target=${target%\"}
    [[ -e $target ]] || target=$HOME/.Trash
    echo "$target"
    return 0
  fi
  trash=${trash:-$HOME/.Trash}
  target=$trash/$(basename "$item")
  [[ ! -e $target ]] || target="$trash/$(basename "$item" .app) $(date +%H-%M-%S)-$$.app"
  mkdir -p "$trash" && mv "$item" "$target" && echo "$target"
}

# 退役舊 App（$1：遷移時記下的位置，或 retire-app 找到的；已不在時只清它留下的）：結束開著的，撤銷它建的訪問凭据
# （偏好設定裡記的 LoginToken.<名稱>，與名稱是「Tap-Code 应用」的：只有舊 App 用這個名稱，客户端的是
# 「Mac · Tap Code」；撤銷時它底下的裝置一起登出），移到废纸篓，再照 bundle ID 刪它的偏好設定、頁面資料與快取。
# 移不走時換上這支部署腳本（disarm_app），之後被打開也不收回服務。每一步做不成只提醒、不影響已完成的遷移，傳回 1；
# 都做完才刪掉 legacy-app。「登录时打开」（SMAppService.mainApp）只有 App 自己能取消，最後一行請使用者到系統設定移除。
# 結果寫在 RETIRE_NOTE（一行，呼叫的地方印出來）。用 `retire_legacy_app … || true` 呼叫：每一步自己看結果。
RETIRE_NOTE=''
retire_legacy_app() {
  local app=$1 id pid n failed=0 target='' tokens='' list token output count=0 item
  local login='如曾开启旧版托管应用的「登录时打开」，请在「系统设置 → 通用 → 登录项与扩展」中移除 Tap-Code。'
  id=$(legacy_app_id)
  if [[ -e $app ]] && ! legacy_app_of "$app"; then
    warn "${app} 不是此部署的旧版托管应用，未移除"
    failed=1
    app=''
  fi
  if [[ -n $app && -d $app ]]; then
    pid=$(app_pid "$app")
    if [[ -n $pid ]]; then
      kill "$pid" 2>/dev/null
      for ((n = 0; n < 20; n++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null
        sleep 1
      fi
      if kill -0 "$pid" 2>/dev/null; then
        warn "未能退出旧版托管应用（进程 ${pid}）"
        failed=1
      else
        echo "已退出旧版托管应用"
      fi
    fi
  fi
  # 訪問凭据：先讀偏好設定裡記的（下面就刪掉），再找名稱是「Tap-Code 应用」的。
  tokens=$(defaults read "$id" "LoginToken.$NAME" 2>/dev/null)
  if list=$("$CURRENT/tap-code-server" --data-dir "$DATA" token list 2>/dev/null); then
    tokens="$tokens
$(printf '%s\n' "$list" | awk -F'"' '$2 == "id" { id = $4 } $2 == "label" && $4 == "Tap-Code 应用" { print id }')"
    for token in $(printf '%s\n' "$tokens" | sort -u); do
      [[ $token =~ ^[A-Za-z0-9-]+$ ]] || continue
      if output=$("$CURRENT/tap-code-server" --data-dir "$DATA" token revoke "$token" 2>/dev/null); then
        [[ $output != *'"revoked": true'* ]] || count=$((count + 1))
      else
        warn "未能撤销旧版托管应用的访问凭据（${token}）"
        failed=1
      fi
    done
    ((count == 0)) || echo "已撤销旧版托管应用的访问凭据 ${count} 项（其下登记的设备一并失效）"
  else
    warn "未能读取访问凭据，旧版托管应用的访问凭据尚未撤销"
    failed=1
  fi
  if [[ -n $app && -d $app ]]; then
    if target=$(to_trash "$app"); then
      echo "已将旧版托管应用移至废纸篓：${target}"
    else
      target=''
      failed=1
      if disarm_app "$app"; then
        warn "未能将旧版托管应用（${app}）移至废纸篓；已停用其中的部署工具，再次打开时不会接管执行内核"
      else
        warn "未能将旧版托管应用（${app}）移至废纸篓，也未能停用其中的部署工具；请勿再打开它"
      fi
    fi
  fi
  # 偏好設定（登入用的 token、註冊時的簽名）、頁面資料與快取：只照這個部署的 bundle ID。
  defaults delete "$id" >/dev/null 2>&1
  for item in "$HOME/Library/Preferences/$id.plist" "$HOME/Library/WebKit/$id" "$HOME/Library/Caches/$id" \
    "$HOME/Library/HTTPStorages/$id" "$HOME/Library/HTTPStorages/$id.binarycookies" \
    "$HOME/Library/Saved Application State/$id.savedState"; do
    [[ -e $item ]] || continue
    rm -rf "$item" || { warn "未能删除 ${item}"; failed=1; }
  done
  if ((failed)); then
    RETIRE_NOTE="旧版托管应用未能完全移除（见上方提示），请勿再打开它；处理后可执行：$NAME retire-app。${login}"
    return 1
  fi
  rm -f "$CONF/legacy-app"
  if [[ -n $target ]]; then
    RETIRE_NOTE="旧版托管应用已移至废纸篓，其访问凭据与应用数据已清除。${login}"
  else
    RETIRE_NOTE="旧版托管应用已不在原位置，其访问凭据与应用数据已清除。${login}"
  fi
}

# retire-app：已遷移的部署移除舊 App（7bd65ae 起到這一版之間遷移的部署沒有自動做，或自動移除有一步沒做成）。$1 是
# App 的位置；沒給時照遷移時記下的（legacy-app），再找安裝時放的位置（~/Applications/Tap-Code.app、
# 「Tap-Code (<名稱>).app」，與 /Applications 的同名）。只接受管這個部署的那一份（legacy_app_of）。
cmd_retire_app() {
  local app='' candidate recorded
  [[ $SERVICE == launchd ]] || die "retire-app 仅适用于 macOS"
  [[ $# -le 1 ]] || usage
  check_installed
  lock_deploy
  setup
  [[ -z $SERVICE_APP ]] ||
    die "此部署仍由旧版托管应用管理执行内核，请先执行：$NAME migrate-launch-agent（迁移完成后将自动移除旧版托管应用）"
  recorded=$(cat "$CONF/legacy-app" 2>/dev/null || true)
  if [[ $# -eq 1 ]]; then
    app=$(cd "$1" 2>/dev/null && pwd -P) || die "未找到 $1"
    legacy_app_of "$app" || die "${app} 不是此部署的旧版托管应用（标识符应为 $(legacy_app_id)）"
  elif [[ -n $recorded ]]; then
    # 記下的已經不在（已手動刪除）時，只清它留下的訪問凭据與資料。
    app=$recorded
    [[ ! -e $app ]] || legacy_app_of "$app" || die "${app} 不是此部署的旧版托管应用（标识符应为 $(legacy_app_id)）"
  else
    for candidate in "$HOME/Applications/Tap-Code.app" "$HOME/Applications/Tap-Code ($NAME).app" \
      "/Applications/Tap-Code.app" "/Applications/Tap-Code ($NAME).app"; do
      if legacy_app_of "$candidate"; then
        app=$candidate
        break
      fi
    done
    [[ -n $app ]] || die "未找到此部署的旧版托管应用。如位于其他位置，请执行：$NAME retire-app <应用的位置>"
  fi
  local status=0
  retire_legacy_app "$app" || status=$?
  echo "$RETIRE_NOTE"
  return "$status"
}

# 退役時舊 App 移不到废纸篓的退路：之後再打開（手動、登入時打開）會用它自己帶的部署腳本執行 app-service。那一份
# 停在最後一次組 App 時的版本（7bd65ae 起發佈包不帶 App 的材料，sync_app 不再換），沒有擋已遷移的部署：會卸下
# LaunchAgent、把服務收回去。換成這一支（拒絕 app-service），照 assemble-app.sh 重新臨時簽名；舊 App 的視窗照舊
# 能顯示頁面。同一個磁碟上組好再換過去（跟 sync_app 一樣，開著的舊 App 不受影響）。做不成時傳回 1。
disarm_app() {
  local app=$1 work script found=0 failed=1
  work=$(dirname "$app")/.tap-code-app.$$
  rm -rf "$work"
  if mkdir -p "$work" && cp -Rp "$app" "$work/Tap-Code.app"; then
    failed=0
    # 從部署腳本裝的 App 帶 Resources/tap-code；build-app.sh --bundle 建的帶整份發佈版本，用裡面那一支。
    for script in "$work/Tap-Code.app/Contents/Resources/tap-code" "$work/Tap-Code.app/Contents/Resources/release/tap-code"; do
      [[ -f $script ]] || continue
      found=1
      install -m 0755 "$SELF" "$script" || failed=1
    done
  fi
  if ((failed == 0 && found == 1)); then
    if codesign --force --sign - "$work/Tap-Code.app" >/dev/null 2>&1 && mv "$app" "$work/previous.app"; then
      if ! mv "$work/Tap-Code.app" "$app"; then
        failed=1
        # 換不過去就放回原本的；放不回去時留著暫存的資料夾，不刪掉原本的 App。
        mv "$work/previous.app" "$app" || work=''
      fi
    else
      failed=1
    fi
  fi
  [[ -z $work ]] || rm -rf "$work"
  ((failed == 0))
}

# 重啟服務並等它起來；新版本起不來時換回 $1 那一版再起一次。
restart_checked() {
  local fallback=${1:-}
  echo "==> 正在重启 $UNIT_NAME"
  # 重開本身失敗也照常檢查、起不來就換回去：Tap-Code.app 代管時，新的後端一直起不來會讓 App 的 --restart 失敗
  # （app_agent 在子殼層裡停下，不會連這支腳本一起結束）。
  ("${CTL[@]}" restart "$NAME.service") || warn "重启 $NAME 未成功，正在检查运行状态。"
  if healthy 30; then
    echo "$NAME 正在运行（$(health_url)）"
    return 0
  fi
  "${LOG[@]}" -u "$NAME.service" -n 30 --no-pager >&2 || true
  if [[ -n $fallback ]] && complete_release "$fallback"; then
    warn "新版本未通过健康检查，正在回退到 $fallback"
    switch_to "$fallback"
    restore_web
    sync_app "$RELEASES/$fallback"
    ("${CTL[@]}" restart "$NAME.service") || true
    if healthy 30; then
      die "已回退到 ${fallback}。未通过检查的版本保留在 $RELEASES 中，供排查。"
    fi
  fi
  local log="${LOG[*]} -u $NAME.service" taken
  [[ $SERVICE != launchd ]] || log=$SERVICE_LOG
  if taken=$(port_taken_hint); then die "$taken"; fi
  die "$NAME 未通过健康检查（$(health_url)），请查看：$log"
}

# 舊版部署（單一執行檔加上 /usr/local/share 的前端）換成發佈版本之後，清掉留下的檔案。
cleanup_legacy() {
  local item
  for item in "$APP/tap-code-server" "$APP/tap-code-server.previous" "$APP/backend-commit"; do
    [[ -e $item ]] && rm -f "$item" && echo "已移除旧文件 $item"
  done
  if [[ $MODE == system && -L /usr/local/share/$NAME/web ]]; then
    rm -rf "/usr/local/share/${NAME:?}"
    echo "已移除旧目录 /usr/local/share/$NAME"
  fi
  return 0
}

# 更新從哪個頻道來：改過就照改的；沒改過照正在用的版本（更早的部署方式是 main 的每個提交，算預覽版）。
current_channel() {
  local channel
  channel=$(cat "$CHANNEL_FILE" 2>/dev/null || true)
  case $channel in
    stable | preview | dev) echo "$channel"; return ;;
  esac
  channel=$(release_field "$CURRENT" channel)
  case $channel in
    stable | preview | dev) echo "$channel" ;;
    '') [[ -n $(release_field "$CURRENT" version) ]] && echo stable || echo preview ;;
    *) echo stable ;;
  esac
}

set_channel() {
  case $1 in
    stable | preview | dev) ;;
    *) invalid '更新频道须为 stable、preview 或 dev。' ;;
  esac
  install -d -m 0700 "$DATA"
  printf '%s\n' "$1" >"$CHANNEL_FILE"
}

summary() {
  local release web_ver
  release=$(current_release || echo none)
  web_ver=$(served_web_version)
  if [[ -n $web_ver ]]; then
    echo "版本：Tap-Code $(release_field "$CURRENT" version || true)（网页 ${web_ver}，执行内核 $(release_field "$CURRENT" serverVersion)）；更新频道：$(current_channel)"
  else
    echo "版本：Tap-Code $(release_field "$CURRENT" version || true)（执行内核 $(release_field "$CURRENT" serverVersion)）；更新频道：$(current_channel)"
  fi
  echo "发布版本：$release"
  echo "服务：${UNIT_NAME}（$(mode_label)），监听 $(listen_address)"
  echo "数据：${DATA}（自建插件与主题：$DATA/plugins、$DATA/themes）"
  echo "设置：$ENV_FILE"
}

# 換到一份要裝的（check_bundle 看過的資料夾）：後端沒改只換前端；要重啟時在服務裡面就改到外面做，
# 起不來就換回原本的那一版。$2 是 1 時做完刪掉那個資料夾（下載好的）。
apply_dir() {
  local dir=$1 drop=${2:-0} kind previous
  check_bundle "$dir"
  # macOS：還由舊 Tap-Code.app 代管的先遷移到 LaunchAgent（失敗就停在這裡，不換版本），之後照 LaunchAgent 換。
  if [[ -n $SERVICE_APP ]]; then
    lock_deploy
    migrate_before_apply
  fi
  kind=$(backend_kind "$dir")
  if [[ $kind == full ]] && inside_service; then
    relaunch apply "$dir" ${APPLY_WEB:+--web "$APPLY_WEB"}
  fi
  lock_deploy
  previous=$(current_release || true)
  publish "$kind" "$dir"
  register
  sync_app "$dir"
  if [[ $kind == web ]]; then
    healthy 10 || warn "$NAME 未响应健康检查（$(health_url)）"
    echo "网页已更新，未重启 ${NAME}；已打开的页面会自动切换。"
  else
    restart_checked "$previous"
    cleanup_legacy
    reopen_app
  fi
  if ((drop)); then
    rm -rf "$dir"
  fi
  warn_listen
  # 換版本前遷移過：最後一行再寫一次結果與要使用者自己做的事（登录项）。
  [[ -z $MIGRATED ]] || echo "$MIGRATED"
}

# 舊 Manager 清理與卸載使用同一份實例辨認及白名單。
managed_scope() {
  local action=$1 scope=()
  shift
  if [[ $MODE == system || ( $MODE == test && ${TAP_CODE_TEST_SCOPE:-user} == system ) ]]; then
    scope=(--system)
  fi
  managed_instances "$action" --name "$NAME" ${scope[@]+"${scope[@]}"} "$@"
}

bootstrap_credential() {
  # 不讓 shell 取得明文，Core 自行開控制終端；工具輸出不可被捕獲成憑據。在資料目錄建的檔照 077。
  (umask 077; exec "$CURRENT/tap-code-server" --data-dir "$DATA" bootstrap-credential --instance "$NAME")
}

confirm_single_listener() (
  local answer
  { exec 8<>/dev/tty; } 2>/dev/null || return 1
  printf '确认已迁移代理和书签后，请输入实例名称「%s」关闭旧入口：' "$NAME" >&8
  IFS= read -r answer <&8 && [[ $answer == "$NAME" ]]
)

install_summary() {
  local address host scope='当前用户' status=$1
  address=$(listen_address)
  host=${address%:*}
  [[ $MODE != system && ( $MODE != test || ${TAP_CODE_TEST_SCOPE:-user} != system ) ]] || scope='系统级'
  printf '实例：%s（%s）\n状态：%s\n部署命令：%s\n' "$NAME" "$scope" "$status" "$LINK"
  case $host in
    ''|0.0.0.0|'[::]'|'*') host=127.0.0.1;;
  esac
  printf '本机工作区：http://%s:%s\n' "$host" "${address##*:}"
  [[ $status != 已安装，未启动 ]] || printf '请执行：%s start\n' "$NAME"
  web_missing_hint
  printf '远程连接请使用 SSH 隧道或 HTTPS 反向代理。请勿通过不受信任的网络发送访问凭据。\n'
}

# Linux 沒有網頁版時（手動裝了純執行內核包）說明網頁打不開與補裝的方法：update 會補裝，連不上 GitHub 時自己下載。
web_missing_hint() {
  [[ $SERVICE != launchd ]] || return 0
  [[ ! -f $WEB_CURRENT/app-web/index.html && ! -f $CURRENT/app-web/index.html ]] || return 0
  printf '网页客户端：尚未安装，暂时无法打开网页。\n'
  printf '补装网页客户端：执行 %s update。无法下载时，请将 Tap-Code-<版本>-web.tar.gz 传到本机并解压，再执行：%s apply --web <解压出的 tap-code-web 目录>\n' "$NAME" "$NAME"
}

finish_manager_migration() {
  managed_scope migration-finish
  if [[ -n $(env_value TAP_CODE_MANAGER_STATE_ROOT) ]]; then
    unset_env TAP_CODE_MANAGER_STATE_ROOT
  fi
  rm -f "$CONF/.manager-migration-pending"
}

verify_single_listener() {
  local old=$1 address result=0
  [[ -z $(env_value TAP_CODE_APP_LISTEN) ]] || return 1
  [[ $old != "$(listen_address)" ]] || return 0
  if [[ $MODE == test ]]; then
    [[ ! -e $PREFIX/old-listener ]]
    return
  fi
  # 不依照舊設定裡未驗證的 URL 送請求；萬用位址則以同協定的回環位址確認。
  case $old in 0.0.0.0:*) old=127.0.0.1:${old##*:};; \[::\]:*) old=[::1]:${old##*:};; esac
  [[ $old != docker:* ]] || return 1
  address=$(resolve_listen "$old" 2>/dev/null) || return 1
  curl --noproxy '*' -sS --max-time 2 "http://$address/healthz" >/dev/null 2>&1 || result=$?
  # 逾時還不能確認監聽已移除；須確定連線未建立。
  [[ $result -eq 7 ]]
}

start_install() {
  if ! (restart_checked "$@"); then
    # 連接埠被佔用時 restart_checked 已說明原因；不發首次憑據。
    ! foreign_listener || exit 1
    die "执行内核未通过健康检查。请检查 $NAME logs，修复后执行 $NAME start 或重新运行安装。"
  fi
}

cmd_install() {
  local listen='' origins='' channel='' build=1 start=1 previous args=("$@") from app_off=0 web_bundle=''
  local plan retained old_app status='已安装，未启动'
  while [[ $# -gt 0 ]]; do
    case $1 in
      --app)
        # 舊托管程式可指原來的 App，不能接管新部署。
        [[ $# -ge 2 && $SERVICE == launchd && -n $SERVICE_APP && $2 == "$SERVICE_APP" ]] ||
          invalid '新的 Mac 部署使用 LaunchAgent。'
        shift ;;
      --no-app) : ;;
      --listen) [[ $# -ge 2 && -n $2 && -z $listen ]] || usage; listen=$2; shift ;;
      --app-listen)
        [[ ${2:-} == off ]] || invalid '不支持新增第二个入口，请改用 --listen。'
        app_off=1; shift ;;
      --origin)
        [[ $# -ge 2 && $2 =~ ^https?://(\[[a-fA-F0-9:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(:[0-9]{1,5})?$ ]] ||
          invalid '--origin 需要明确的 HTTP 或 HTTPS 来源。'
        if [[ $2 =~ :([0-9]{1,5})$ ]]; then
          (( 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535 )) || invalid '来源端口无效。'
        fi
        case ,$origins, in *",$2,"*) ;; *) origins=${origins:+$origins,}$2;; esac
        shift ;;
      --channel) [[ ${2:-} == stable || ${2:-} == preview || ${2:-} == dev ]] || usage; channel=$2; shift ;;
      --web-bundle)
        [[ $# -ge 2 && -n $2 && -z $web_bundle ]] || usage
        web_bundle=$(cd "$2" 2>/dev/null && pwd -P) || die "找不到网页客户端目录：$2"
        shift ;;
      --no-build) build=0 ;;
      --no-start) start=0 ;;
      *) usage ;;
    esac
    shift
  done
  if [[ -n $listen ]]; then
    listen=$(resolve_listen "$listen") || exit "$?"
  fi
  if [[ $start -eq 1 ]] && inside_service; then
    relaunch install "${args[@]}"
  fi
  lock_deploy
  # 取得鎖前另一個安裝可能剛提交部署或收據，重新定位。
  setup
  retained=''
  if [[ $SERVICE == launchd && ! -e ${XDG_STATE_HOME:-$HOME/.local/state}/$NAME-retained/data.json ]]; then
    # Mac 新裝不要求 Xcode Command Line Tools；沒有保留收據時不必執行 Python。
    [[ ! -L $APP && ! -L $CONF && ! -L $ENV_FILE && ! -L $UNIT ]] || die '安装路径包含不符合预期的链接。'
    if [[ -f $UNIT || -n $SERVICE_APP ]]; then
      [[ -x $CURRENT/tap-code-server && -x $CURRENT/tap-code && $(readlink "$CURRENT") == releases/* ]] ||
        die '无法辨认已有的 Mac 部署。'
      plan=core
    else
      [[ ! -e $CURRENT && ! -L $CURRENT && ! -e $RELEASES && ! -e $PENDING ]] || die '已有部署文件，但缺少 LaunchAgent。'
      plan=none
    fi
  else
    command -v python3 >/dev/null || die '请先安装 Python 3。'
    retained=$(managed_scope install-data)
    plan=$(managed_scope migration-check)
  fi
  old_app=$(env_value TAP_CODE_APP_LISTEN)
  if [[ -n $old_app && $old_app != off ]]; then
    if [[ $old_app =~ ^(\[[a-fA-F0-9:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*):[0-9]{1,5}$ ]]; then
      printf '旧入口：http://%s。请先更新反向代理和设备书签。\n' "$old_app"
    else
      echo '发现旧入口设置，请先核对旧网址并更新反向代理和设备书签。'
    fi
    if [[ $app_off -eq 1 ]] && ! confirm_single_listener; then
      invalid '未关闭旧入口；请在控制终端重新确认。'
    fi
  fi
  if [[ $plan == installing* ]]; then
    if [[ -n $web_bundle && $SERVICE != launchd && ! -L $WEB_CURRENT ]]; then
      check_web_bundle "$web_bundle"
      publish_web "$web_bundle"
    fi
    register
    if [[ $start -eq 1 ]]; then start_install; status='运行中'; fi
    bootstrap_credential
    rm -f "$CONF/.install-pending"
    if [[ $plan == *+manager ]]; then
      if [[ $start -eq 1 ]]; then finish_manager_migration; else keep_manager_notice; fi
    fi
    install_summary "$status"
    return 0
  fi
  if [[ $plan == core* ]]; then
    if [[ -n $web_bundle && $SERVICE != launchd && ! -L $WEB_CURRENT && ! -f $CURRENT/app-web/index.html ]]; then
      check_web_bundle "$web_bundle"
      publish_web "$web_bundle"
    fi
    if [[ -f $CONF/.install-pending && ( -n $listen || -n $origins ) ]]; then
      # 安裝後從未成功啟動（例如連接埠被佔用）：重跑時照新的參數寫入，再試著啟動。
      [[ -z $listen ]] || set_env TAP_CODE_LISTEN "$listen"
      [[ -z $origins ]] || set_env TAP_CODE_ORIGINS "$origins"
      echo '此实例尚未成功启动，已应用新的 --listen 或 --origin。'
    elif [[ -n $listen || -n $origins ]]; then
      echo '未应用 --listen 或 --origin：此实例已安装。' >&2
      config_hint >&2
    fi
    if [[ -n $channel && $channel != "$(current_channel)" ]]; then
      echo "未应用 --channel：此实例已安装。请执行：$NAME channel $channel" >&2
    fi
    if [[ -f $CONF/.install-pending ]]; then
      if [[ $start -eq 1 ]]; then
        healthy 1 || start_install
        status='运行中'
      fi
      if [[ $start -eq 1 ]]; then
        bootstrap_credential
        rm -f "$CONF/.install-pending"
      fi
    elif [[ $MODE != test ]] && "${CTL[@]}" is-active --quiet "$NAME.service"; then
      status='运行中'
    elif [[ $MODE == test ]]; then
      status='已安装'
    fi
    # 既有 Core 不透過重新安裝或遷移隱式更新；明示 off 仍必須從控制終端確認。
    if [[ -n $old_app && $old_app != off && $app_off -eq 1 ]]; then
      if [[ $start -eq 1 ]] && "${CTL[@]}" is-active --quiet "$NAME.service"; then
        local env_backup
        env_backup=$(mktemp "$CONF/.server.env.XXXXXX")
        cp -p "$ENV_FILE" "$env_backup"
        unset_env TAP_CODE_APP_LISTEN
        if ! (restart_checked) || ! verify_single_listener "$old_app"; then
          mv -f "$env_backup" "$ENV_FILE"
          (restart_checked) || true
          die '无法确认仅保留主入口，已恢复旧入口设置。'
        fi
        rm -f "$env_backup"
      else
        unset_env TAP_CODE_APP_LISTEN
        echo "已更新设置；下次启动时只使用主入口。"
      fi
    elif [[ -n $old_app && $old_app != off ]]; then
      echo "确认迁移后请在终端执行：$NAME install --app-listen off"
    fi
    echo '执行内核已安装；保留现有版本、设置和运行状态。'
    if [[ $plan == *+manager ]]; then
      if [[ -f $CONF/.manager-migration-pending ]] && { [[ $start -eq 0 ]] || ! healthy 1; }; then
        keep_manager_notice
      else
        finish_manager_migration
      fi
    fi
    install_summary "$status"
    return 0
  fi
  if [[ -n $BUNDLE ]]; then
    from=$BUNDLE
  else
    check_repo
    from=$(local_build "$build" full)
  fi
  check_bundle "$from"
  # 網頁版先照要裝的執行內核檢查：不合就在建立任何東西之前停下，不留下裝到一半的部署。
  local install_web='' staged_web=''
  if [[ $SERVICE != launchd ]]; then
    if [[ -n $web_bundle ]]; then
      install_web=$web_bundle
    elif [[ -z $BUNDLE ]]; then
      staged_web="$PENDING/local-web-$(release_field "$from" commit)"
      [[ ! -d $staged_web ]] || install_web=$staged_web
    fi
    [[ -z $install_web ]] || check_web_bundle "$install_web" "$from"
  fi
  [[ -n $channel ]] || channel=$(release_field "$from" channel)
  ensure_env
  [[ -z $retained ]] || set_env TAP_CODE_DATA_DIR "$retained"
  [[ -z $listen ]] || set_env TAP_CODE_LISTEN "$listen"
  [[ -z $origins ]] || set_env TAP_CODE_ORIGINS "$origins"
  if [[ $plan == none+manager ]]; then
    (umask 077; : >"$CONF/.manager-migration-pending")
  fi
  (umask 077; : >"$CONF/.install-pending")
  setup
  install -d -m 0700 "$DATA"
  case $channel in stable|preview|dev) set_channel "$channel";; esac
  if [[ $channel == dev && ${TAP_CODE_REPO:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    local dev_tok=${TAP_CODE_GITHUB_TOKEN:-}
    dev_tok=${dev_tok//$'\r'/}
    dev_tok=${dev_tok//$'\n'/}
    dev_tok=${dev_tok//\\/\\\\}
    dev_tok=${dev_tok//\"/\\\"}
    (
      umask 077
      printf '{\n  "enabled": true,\n  "repo": "%s",\n  "token": "%s"\n}\n' "$TAP_CODE_REPO" "$dev_tok" >"$DATA/update-dev.json.tmp"
      mv -f "$DATA/update-dev.json.tmp" "$DATA/update-dev.json"
    )
  fi
  previous=$(current_release || true)
  publish full "$from"
  if [[ -n $install_web ]]; then
    publish_web "$install_web"
    [[ $install_web != "$staged_web" ]] || rm -rf "$staged_web"
  fi
  register
  [[ -n $BUNDLE ]] || rm -rf "$from"
  if [[ $start -eq 1 ]]; then start_install "$previous"; status='运行中'; fi
  bootstrap_credential
  rm -f "$CONF/.install-pending"
  if [[ $plan == none+manager ]]; then
    if [[ $start -eq 1 ]]; then
      finish_manager_migration
    else
      keep_manager_notice
    fi
  fi
  install_summary "$status"
  if [[ $MODE == user && $SERVICE == launchd ]]; then
    echo "登录此 Mac 时运行；日志：$SERVICE_LOG"
    [[ :$PATH: == *":$(dirname "$LINK"):"* ]] || echo "请将 $(dirname "$LINK") 加入 PATH。"
  elif [[ $MODE == user ]]; then
    # 已啟用 linger 時不再提示（loginctl 讀不到時照舊提示）。
    if [[ $(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null) != yes ]]; then
      echo "如需在退出登录后继续运行：loginctl enable-linger $(id -un)"
    fi
    [[ :$PATH: == *":$(dirname "$LINK"):"* ]] || echo "请将 $(dirname "$LINK") 加入 PATH。"
  fi
  warn_listen
}

# 一個後端帶的各 CLI 對話解析的版本（「claude:4,codex:4」，見 scripts/package-release.sh）；更早的後端沒有這個
# 命令時是空的。
parser_versions() {
  local text
  text=$("$1" parsers 2>/dev/null) || return 0
  [[ ! $text =~ ^[a-z0-9_:,-]+$ ]] || echo "$text"
}

# 在本機建倉庫最新的提交，排成純執行內核發佈包的樣子放在 pending/ 底下（Linux 另於 pending/local-web-<commit> 準備獨立網頁包），
# 印出執行內核資料夾。$1 是 0 時不建、用倉庫裡已經建好的；$2 是 web 時沿用正在用的後端（後端內容沒變），full 時一定建後端。
local_build() {
  local build=$1 want=$2 dir wdir version channel commit core_tree web_version app_build web_tree server_version server_tree
  local core_base app_base local_wver local_min_core prev_wver
  local compat_core_level=1 compat_min_client_level=1 compat_min_client_ver=0.1
  local compat_client_level=1 compat_min_core_level=1 compat_min_core_ver=0.1
  # 進度印到 stderr：stdout 只交出資料夾。
  prepare_source >&2
  # 版本接著正在用的那一版（本機建的排在它與下一個發佈的版本之間，見 scripts/release-version.sh），
  # 頻道寫成 local。
  if [[ -f $CURRENT/release.json ]]; then
    eval "$(TAP_CODE_PREVIOUS=$CURRENT/release.json TAP_CODE_BUILD=local "$SRC/scripts/release-version.sh")"
  else
    eval "$("$SRC/scripts/release-version.sh")"
  fi
  if [[ -f $SRC/server/src/compat.rs ]]; then
    compat_core_level=$(sed -n 's/^pub const CORE_API_LEVEL: u32 = \([0-9][0-9]*\);/\1/p' "$SRC/server/src/compat.rs" | head -n 1)
    compat_min_client_level=$(sed -n 's/^pub const MIN_CLIENT_LEVEL: u32 = \([0-9][0-9]*\);/\1/p' "$SRC/server/src/compat.rs" | head -n 1)
    compat_min_client_ver=$(sed -n 's/^pub const MIN_CLIENT_VERSION: &str = "\([^"]*\)";/\1/p' "$SRC/server/src/compat.rs" | head -n 1)
    compat_core_level=${compat_core_level:-1}
    compat_min_client_level=${compat_min_client_level:-1}
    compat_min_client_ver=${compat_min_client_ver:-0.1}
  fi
  if [[ -f $SRC/app/lib/logic/compat.dart ]]; then
    compat_client_level=$(sed -n 's/^const int ownClientApiLevel = \([0-9][0-9]*\);/\1/p' "$SRC/app/lib/logic/compat.dart" | head -n 1)
    compat_min_core_level=$(sed -n 's/^const int ownMinCoreLevel = \([0-9][0-9]*\);/\1/p' "$SRC/app/lib/logic/compat.dart" | head -n 1)
    compat_min_core_ver=$(sed -n "s/^const String ownMinCoreVersion = '\\([^']*\\)';/\\1/p" "$SRC/app/lib/logic/compat.dart" | head -n 1)
    compat_client_level=${compat_client_level:-1}
    compat_min_core_level=${compat_min_core_level:-1}
    compat_min_core_ver=${compat_min_core_ver:-0.1}
  fi
  dir=$PENDING/local-$commit
  wdir=$PENDING/local-web-$commit
  rm -rf "$dir" "$wdir"
  install -d -m 0755 "$dir"
  if [[ $want == web && -x $CURRENT/tap-code-server && $(release_field "$CURRENT" serverTree) == "$server_tree" ]]; then
    want=web
  else
    want=full
  fi
  if ((build)); then
    [[ $SERVICE == launchd ]] || TAP_CODE_CLIENT_BUILD=${app_build:-$web_version} build_web >&2
    [[ $want == web ]] || TAP_CODE_SERVER_VERSION=$server_version build_server >&2
  fi
  if [[ $want == web ]]; then
    ln "$CURRENT/tap-code-server" "$dir/tap-code-server" 2>/dev/null ||
      cp -p "$CURRENT/tap-code-server" "$dir/tap-code-server"
    if [[ -x $CURRENT/git-remote-tap-pool ]]; then
      ln "$CURRENT/git-remote-tap-pool" "$dir/git-remote-tap-pool" 2>/dev/null ||
        cp -p "$CURRENT/git-remote-tap-pool" "$dir/git-remote-tap-pool"
    fi
  else
    [[ -x $(server_binary) ]] || die "未找到执行内核的构建结果，请不带 --no-build 重新执行。"
    install -m 0755 "$(server_binary)" "$dir/tap-code-server"
    local pool_bin
    pool_bin="$(dirname "$(server_binary)")/git-remote-tap-pool"
    [[ ! -x $pool_bin ]] || install -m 0755 "$pool_bin" "$dir/git-remote-tap-pool"
  fi
  install -m 0755 "$SRC/scripts/tap-code.sh" "$dir/tap-code"
  cat >"$dir/release.json" <<EOF
{
  "version": "$version",
  "channel": "local",
  "commit": "$commit",
  "coreTree": "${core_tree:-}",
  "coreApiLevel": "$compat_core_level",
  "minClientLevel": "$compat_min_client_level",
  "minClientVersion": "$compat_min_client_ver",
  "serverVersion": "$server_version",
  "serverTree": "$server_tree",
  "parsers": "$(parser_versions "$dir/tap-code-server")",
  "platform": "$(platform)",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
  if [[ $SERVICE != launchd ]]; then
    [[ -f $SRC/app/build/web/index.html ]] || die "未找到 Flutter 网页版的构建结果，请不带 --no-build 重新执行。"
    [[ ! -e $SRC/app/build/web/.preview-only ]] ||
      die "app/build/web 为预览快速构建产物，不可用于部署；请不带 --fast 重新构建或去掉 --no-build。"
    [[ -f $SRC/bridge/dist/tap-bridge.js ]] || die "未找到标注脚本的构建结果，请不带 --no-build 重新执行。"
    install -d -m 0755 "$wdir/bridge" "$wdir/plugins" "$wdir/themes"
    cp -R "$SRC/app/build/web" "$wdir/app-web"
    rm -rf "$wdir/app-web/manage"
    cp "$SRC/bridge/dist/tap-bridge.js" "$SRC/bridge/dist/tap-bridge-early.js" "$wdir/bridge/"
    tar -C "$SRC/plugins" --exclude=node_modules -cf - default | tar -C "$wdir/plugins" -xf -
    tar -C "$SRC/themes" --exclude=node_modules -cf - default | tar -C "$wdir/themes" -xf -
    chmod -R a-x,u+rwX,go+rX "$wdir/app-web" "$wdir/bridge" "$wdir/plugins/default" "$wdir/themes/default"
    prev_wver=$(served_web_version)
    if numbered_key "$web_version" >/dev/null; then
      local_wver=$web_version
    elif [[ $prev_wver =~ ^(pre-[0-9]+\.[0-9]+\.[0-9]+)-local\.([0-9]+)$ ]]; then
      local_wver="${BASH_REMATCH[1]}-local.$((10#${BASH_REMATCH[2]} + 1))"
    elif [[ $prev_wver =~ ^(pre-[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
      local_wver="${BASH_REMATCH[1]}-local.1"
    elif [[ $prev_wver =~ ^([0-9]+\.[0-9]+)$ && $prev_wver != 0.0 ]]; then
      local_wver="pre-${BASH_REMATCH[1]}.1-local.1"
    else
      local_wver="pre-${app_base:-0.0}.1-local.1"
    fi
    if numbered_key "$version" >/dev/null; then
      local_min_core=$version
    else
      local_min_core="pre-${core_base:-0.0}.1"
    fi
    cat >"$wdir/web-release.json" <<EOF
{
  "version": "$local_wver",
  "channel": "local",
  "build": "${app_build:-0}",
  "commit": "$commit",
  "webTree": "$web_tree",
  "minCore": "$local_min_core",
  "clientApiLevel": $compat_client_level,
  "minCoreLevel": $compat_min_core_level,
  "minCoreVersion": "$compat_min_core_ver"
}
EOF
    chmod 0644 "$wdir/web-release.json"
  fi
  drop_source
  echo "$dir"
}

# 從更早的部署方式換過來：正在用的後端還不會從 GitHub Releases 下載（沒有 update 這個子命令）。照舊下載
# GitHub Actions 為倉庫最新的提交建好的產物（release.yml 在過渡期照舊上傳，還在建置時最多等 GITHUB_WAIT
# 秒），排成發佈包的樣子放在 pending/，印出那個資料夾。測試時 TAP_CODE_LEGACY_BUILD 指向解開好的產物。
GITHUB_WAIT=${TAP_CODE_GITHUB_WAIT:-1200}
legacy_build() {
  local sha short slug run id='' status='' conclusion url='' waited=0 name dir bundle
  local version channel commit web_version web_tree server_version server_tree app_version app_tree previous
  sha=$(git -C "$REPO" rev-parse HEAD)
  short=${sha:0:12}
  if [[ -n ${TAP_CODE_LEGACY_BUILD:-} ]]; then
    dir=$TAP_CODE_LEGACY_BUILD
  else
    command -v gh >/dev/null 2>&1 || die "下载 $short 的构建结果需要 GitHub CLI（gh）。"
    slug=$(git -C "$REPO" remote get-url origin 2>/dev/null |
      sed -E 's#^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)##; s#\.git$##')
    [[ $slug == */* ]] || die "origin 不是 GitHub 仓库。"
    git -C "$REPO" fetch --quiet origin 2>/dev/null || warn "无法连接 GitHub，未能确认 $short 是否已推送。"
    [[ -n $(git -C "$REPO" branch -r --contains "$sha" 2>/dev/null) ]] ||
      die "提交 $short 尚未推送到 GitHub，请先推送（发布版本由 GitHub Actions 构建）。"
    name="tap-code-$sha"
    echo "==> 正在从 GitHub Actions 下载 $short 的构建结果（${slug}）" >&2
    while :; do
      run=$(gh run list --repo "$slug" --workflow release.yml --commit "$sha" --limit 1 \
        --json databaseId,status,conclusion,url \
        --jq '.[0] // empty | [.databaseId, .status, .conclusion, .url] | @tsv' 2>/dev/null || true)
      if [[ -n $run ]]; then
        IFS=$'\t' read -r id status conclusion url <<<"$run"
        if [[ $status == completed ]]; then
          [[ $conclusion == success ]] || die "$short 的 GitHub 构建未成功（${conclusion}）：$url"
          break
        fi
        echo "    GitHub Actions：$(run_status_label "$status")（${waited} 秒）" >&2
      else
        # 推送後幾秒才出現；3 分鐘還沒有，多半是這個提交上沒有 workflow，或 Actions 停用了。
        ((waited < 180)) ||
          die "GitHub Actions 尚未开始构建 ${short}。请检查 .github/workflows/release.yml，并确认已启用 Actions。"
        echo "    正在等待 GitHub Actions 开始构建（${waited} 秒）" >&2
      fi
      ((waited < GITHUB_WAIT)) ||
        die "$((GITHUB_WAIT / 60)) 分钟后，$short 的 GitHub 构建仍为$(run_status_label "${status:-}")（请确认构建机在线）：$url"
      sleep 15
      waited=$((waited + 15))
    done
    dir=$PENDING/.legacy-$short
    rm -rf "$dir"
    install -d -m 0700 "$dir"
    gh run download "$id" --repo "$slug" --name "$name" --dir "$dir" >&2 ||
      die "无法从 GitHub 下载 ${name}（构建结果保留 30 天）。"
    tar -xzf "$dir/$name.tar.gz" -C "$dir" || die "下载的构建结果已损坏。"
    rm -f "$dir/$name.tar.gz"
    [[ $(cat "$dir/commit" 2>/dev/null) == "$sha" ]] || die "下载的构建结果不属于 ${short}。"
  fi
  grep -qs "\"commit\":\"$short\"" "$dir/web/dist/version.json" || die "下载的网页不属于 ${short}。"
  eval "$("$REPO/scripts/release-version.sh" "$sha")"
  bundle=$PENDING/local-$short
  rm -rf "$bundle"
  install -d -m 0755 "$bundle/plugins" "$bundle/themes"
  install -m 0755 "$dir/tap-code-server" "$bundle/tap-code-server"
  cp -a "$dir/web/dist" "$bundle/web"
  cp -a "$dir/plugins/default" "$bundle/plugins/default"
  cp -a "$dir/themes/default" "$bundle/themes/default"
  install -m 0755 "$REPO/scripts/tap-code.sh" "$bundle/tap-code"
  cat >"$bundle/release.json" <<EOF
{
  "version": "$version",
  "channel": "$channel",
  "commit": "$commit",
  "webVersion": "$web_version",
  "webTree": "$web_tree",
  "serverVersion": "$server_version",
  "serverTree": "$server_tree",
  "parsers": "$(parser_versions "$bundle/tap-code-server")",
  "platform": "linux-x64",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
  [[ -n ${TAP_CODE_LEGACY_BUILD:-} ]] || rm -rf "$dir"
  echo "$bundle"
}

cmd_update() {
  local channel='' local_build=0 output line ready='' latest='' dir ready_web='' web='' web_blocked=''
  while [[ $# -gt 0 ]]; do
    case $1 in
      --channel) [[ ${2:-} == stable || ${2:-} == preview || ${2:-} == dev ]] || usage; channel=$2; shift ;;
      --local-build) local_build=1 ;;
      # 以前的選項：現在照後端有沒有改自己決定，留著不報錯。
      --web | h5 | --full | --no-pull) ;;
      *) usage ;;
    esac
    shift
  done
  check_installed
  ensure_env
  if ((local_build)); then
    check_repo
    lock_deploy
    dir=$(local_build 1 web)
    local staged_web="$PENDING/local-web-$(release_field "$dir" commit)"
    # 記在 APPLY_WEB：要重啟而改到服務外面重跑時（apply_dir 的 relaunch）照樣帶著，換過執行內核再換網頁版。
    [[ $SERVICE == launchd || ! -d $staged_web ]] || APPLY_WEB=$staged_web
    apply_dir "$dir" 1
    [[ -z $APPLY_WEB ]] || apply_web "$APPLY_WEB" 1
    return
  fi
  if ! "$CURRENT/tap-code-server" update --help >/dev/null 2>&1; then
    # 正在用的後端還是更早的部署方式（不會從 GitHub Releases 下載）：照舊下載倉庫最新提交的建置換過去，
    # 之後就照新的方式更新。
    [[ -n $REPO ]] || die "已安装的执行内核无法下载发布版本。请下载发布包后执行 ./tap-code install。"
    check_repo
    lock_deploy
    dir=$(legacy_build)
    apply_dir "$dir" 1
    return
  fi
  [[ -z $channel ]] || set_channel "$channel"
  channel=$(current_channel)
  echo "==> 正在检查 GitHub 上的 $channel 频道"
  # 下載與核對交給後端（跟設定頁的「下载更新」同一段程式）：比正在用的新才下載，解開在 pending/。
  output=$("$CURRENT/tap-code-server" --data-dir "$DATA" update fetch --app "$APP" --channel "$channel") ||
    die "无法下载更新（见上方说明）。本机无法访问 GitHub 时，请在仓库中执行：$NAME update --local-build"
  while IFS= read -r line; do
    case $line in
      ready=*) ready=${line#ready=} ;;
      ready_web=*) ready_web=${line#ready_web=} ;;
      latest=*) latest=${line#latest=} ;;
      web=*) web=${line#web=} ;;
      web_blocked=*) web_blocked=${line#web_blocked=} ;;
    esac
  done <<<"$output"
  if [[ -z $ready && -z $ready_web ]]; then
    register
    echo "已是最新版本（Tap-Code $(release_field "$CURRENT" version)，$channel 频道最新：${latest:-无}）"
    [[ -z $web_blocked ]] || warn "网页客户端 ${web} 需要执行内核 ${web_blocked} 或更新版本，请先更新执行内核。"
    web_missing_hint
    return 0
  fi
  [[ -z $ready ]] || echo "    已下载 Tap-Code $(release_field "$ready" version)"
  [[ -z $ready_web ]] || echo "    已下载网页客户端 $(web_field "$ready_web" version)"
  if [[ -z $ready ]]; then
    # 只有網頁版：照這支腳本換，不重啟。
    apply_web "$ready_web" 1
    return
  fi
  # 換版本交給下載的那一份帶的部署腳本（跟設定頁的「重新启动以应用」一樣，見 update.rs 的 start_apply）：新版本
  # 才會做的事（例如換掉 Tap-Code.app）照新的腳本做，不必等到下一次更新。網頁版也有新的時，換過執行內核再換它。
  if [[ -f $ready/tap-code ]]; then
    exec bash "$ready/tap-code" --name "$NAME" apply "$ready" ${ready_web:+--web "$ready_web"}
  fi
  apply_dir "$ready" 1
  [[ -z $ready_web ]] || apply_web "$ready_web" 1
}

# 換到別的版本時要不要一起換網頁版（apply DIR --web WEBDIR）：要在服務外面重跑時照樣帶著（見 apply_dir）。
APPLY_WEB=''
# 下載好的（pending/ 底下）是 1，做完就刪掉；別的地方的留著。
downloaded() {
  if [[ $1 == "$(readlink -f "$PENDING" 2>/dev/null || echo "$PENDING")"/* ]]; then echo 1; else echo 0; fi
}

# apply DIR：換到 DIR 的版本；apply --web WEBDIR：只換網頁版、不重啟；apply DIR --web WEBDIR：先換執行內核再換網頁版
# （網頁版照換過之後的執行內核比 minCore）。
cmd_apply() {
  local dir=''
  while [[ $# -gt 0 ]]; do
    case $1 in
      --web) [[ -n ${2:-} && -z $APPLY_WEB ]] || usage; APPLY_WEB=$(readlink -f "$2") || usage; shift ;;
      -*) usage ;;
      *) [[ -z $dir ]] || usage; dir=$(readlink -f "$1") || usage ;;
    esac
    shift
  done
  [[ -n $dir || -n $APPLY_WEB ]] || usage
  check_installed
  ensure_env
  if [[ -n $dir ]]; then
    apply_dir "$dir" "$(downloaded "$dir")"
  fi
  if [[ -n $APPLY_WEB ]]; then
    apply_web "$APPLY_WEB" "$(downloaded "$APPLY_WEB")"
  fi
}

cmd_channel() {
  # 頻道寫在資料目錄：先確認這個名稱真的有安裝，不在別的服務的目錄裡建檔。
  check_installed
  if [[ $# -eq 0 ]]; then
    current_channel
    return
  fi
  [[ $# -eq 1 ]] || usage
  set_channel "$1"
  echo "已切换到 $1 频道。请执行：$NAME update"
}

# rollback --web：網頁版回到 web-client/releases 裡的上一份（收據記的換之前那一份；收據不是這一版寫的時取其餘最近
# 改過的一份），不重啟；再執行一次就換回來。給 SSH 救援用：網頁打不開時不必經過網頁。
rollback_web() {
  local current target='' name
  check_installed
  [[ $SERVICE != launchd ]] || die "Mac 上的网页客户端随桌面客户端提供，无需单独回退。"
  current=$(current_web_release) || die "尚未安装独立的网页客户端（${WEB_CURRENT}）。"
  if [[ $(web_receipt_field version) == "$(web_field "$WEB_CURRENT" version)" ]]; then
    target=$(web_receipt_field previous)
  fi
  if [[ -z $target || $target == "$current" || ! -f $WEB_RELEASES/$target/app-web/index.html ]]; then
    target=''
    while IFS= read -r name; do
      [[ $name != "$current" && $name != .* && -f $WEB_RELEASES/$name/app-web/index.html ]] || continue
      target=$name
      break
    done < <(cd "$WEB_RELEASES" && ls -1t)
  fi
  [[ -n $target ]] || die "没有可回退的上一版网页客户端。"
  web_fits "$WEB_RELEASES/$target" "$CURRENT" ||
    die "网页客户端 $(web_version_of "$WEB_RELEASES/$target") 与执行内核 $(release_field "$CURRENT" version) 不兼容，未回退。"
  lock_deploy
  switch_web_to "$target"
  write_web_receipt "$target" "$current"
  healthy 10 || warn "$NAME 未响应健康检查（$(health_url)）"
  echo "网页客户端已回退到 $(web_version_of "$WEB_RELEASES/$target")（原 $(web_version_of "$WEB_RELEASES/$current")），未重启 ${NAME}；已打开的页面会自动切换。"
}

cmd_rollback() {
  local current target
  if [[ ${1:-} == --web ]]; then
    rollback_web
    return
  fi
  check_installed
  current=$(current_release) || die "尚未部署任何版本。"
  target=$(previous_release "$current") || die "没有可回退的上一版本。"
  # 後端是同一個檔案（只換前端的版本共用後端）或內容一樣就不必重啟（設定裡的「回到上一版」照同樣的規則
  # 告訴你會不會重啟）。那一版帶的 App 跟代管服務的不一樣時要重啟：換回那一版的 App、重新註冊服務。
  if app_changes "$RELEASES/$target"; then
    lock_deploy
    fit_web_to "$RELEASES/$target"
    switch_to "$target"
    sync_app "$RELEASES/$target"
    echo "已回退到 $target"
    restart_checked "$current"
    reopen_app
    return 0
  fi
  if [[ $RELEASES/$target/tap-code-server -ef $CURRENT/tap-code-server ]] || {
    [[ -n $(release_field "$CURRENT" serverTree) ]] &&
      [[ $(release_field "$RELEASES/$target" serverTree) == "$(release_field "$CURRENT" serverTree)" ]]
  } || {
    [[ -z $(release_field "$CURRENT" serverTree) && -n $(release_field "$CURRENT" backend) ]] &&
      [[ $(release_field "$RELEASES/$target" backend) == "$(release_field "$CURRENT" backend)" ]]
  }; then
    lock_deploy
    fit_web_to "$RELEASES/$target"
    switch_to "$target"
    echo "已回退到 ${target}（执行内核相同，未重启）；已打开的页面会自动切换。"
    return 0
  fi
  inside_service && relaunch rollback
  lock_deploy
  # 先換網頁版再換執行內核：正在執行的新執行內核兩份都能提供，中間不會有打不開的時候。
  fit_web_to "$RELEASES/$target"
  switch_to "$target"
  echo "已回退到 $target"
  restart_checked "$current"
}

cmd_restart() {
  check_installed
  inside_service && relaunch restart
  lock_deploy
  restart_checked
}

cmd_start() {
  check_installed
  lock_deploy
  "${CTL[@]}" enable --quiet "$NAME.service"
  if [[ $SERVICE != launchd ]]; then "${CTL[@]}" start "$NAME.service"; fi
  local taken
  healthy 30 && return 0
  if taken=$(port_taken_hint); then die "$taken"; fi
  die "$NAME 未通过健康检查，请执行：$NAME logs"
}

cmd_stop() {
  check_installed
  inside_service && relaunch stop
  lock_deploy
  "${CTL[@]}" stop "$NAME.service"
  echo "已停止 ${UNIT_NAME}（部署与会话保管程序保留）"
}

cmd_status() {
  check_installed
  summary
  if healthy 1; then
    echo "健康检查：正常（$(health_url)）"
  else
    echo "健康检查：无响应（$(health_url)）"
  fi
  "${CTL[@]}" status "$NAME.service" --no-pager --lines=5 || true
  warn_listen
}

cmd_doctor() {
  local path tool version problems=0 release tools
  check_installed
  echo "模式：$(mode_label)（$(id -un)）"
  summary
  release=$(current_release || true)
  [[ -n $release ]] || { echo "  ! 尚未部署任何版本"; problems=$((problems + 1)); }
  if healthy 1; then
    echo "健康检查：正常"
  else
    echo "  ! 无响应：$(health_url)"
    problems=$((problems + 1))
  fi
  # CLI 是照服務的 PATH 找的。
  path=$(env_value PATH)
  for tool in claude codex; do
    if version=$(PATH=${path:-$PATH} "$tool" --version 2>/dev/null | head -n 1) && [[ -n $version ]]; then
      echo "CLI：$tool $version"
    else
      echo "  - 服务的 PATH 中找不到 $tool"
    fi
  done
  local tools=(curl tar)
  [[ $SERVICE == launchd ]] || tools+=(flock)
  for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || {
      echo "  ! 找不到 $tool"
      problems=$((problems + 1))
    }
  done
  [[ $MODE == system ]] && echo "  - 以 root 运行：持有访问凭据即可在本机执行任何操作"
  case $(listen_address) in
    0.0.0.0:* | \[::\]:* | :*)
      echo "  ! 正在监听所有接口。建议使用 127.0.0.1:3001。"
      config_hint
      problems=$((problems + 1))
      ;;
  esac
  [[ -n $(env_value TAP_CODE_ORIGINS) ]] ||
    echo "  - 未设置 TAP_CODE_ORIGINS（反向代理保留 Host 标头时无需设置）"
  if [[ $problems -gt 0 ]]; then
    echo "发现 $problems 个问题"
    return 1
  fi
  echo "未发现问题"
}

# launchd 啟動服務用（macOS 的 LaunchAgent 執行這一個）：照 systemd 的 EnvironmentFile 讀設定檔（一行一個
# KEY=值，原樣匯出、不經 shell 展開），輸出寫到 logs/server.log（超過 10 MB 先改名成 server.log.1），再換成
# 後端本身（跟 systemd 單元同一組參數）。
cmd_run() {
  local line
  # 全域的 022 是給發佈與註冊用的；Core 及它開出的保管程序、CLI 要照 LaunchAgent 的 Umask 63（077）
  # 與 systemd 服務的預設建檔，不能被這支腳本放寬。
  umask 077
  if [[ -r $ENV_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
      export "${line%%=*}=${line#*=}"
    done <"$ENV_FILE"
  fi
  install -d -m 0700 "$(dirname "$SERVICE_LOG")"
  if [[ -f $SERVICE_LOG && $(wc -c <"$SERVICE_LOG") -gt 10485760 ]]; then
    mv -f "$SERVICE_LOG" "$SERVICE_LOG.1"
  fi
  exec >>"$SERVICE_LOG" 2>&1
  echo "== $(date -u +%Y-%m-%dT%H:%M:%SZ) 正在启动 ${NAME}（$(current_release || echo '无发布版本')）"
  # 服務由 Tap-Code.app 代管：後端照它判斷換版本時 App 會不會跟著換（「关于与更新」說要不要重啟）。
  [[ -z $SERVICE_APP ]] || export TAP_CODE_SERVICE_APP=$SERVICE_APP
  # macOS 本機執行內核只提供 API 與 WebSocket，不提供靜態網頁；以 TAP_CODE_RELEASE_DIR 指向當前版本目錄。
  export TAP_CODE_RELEASE_DIR=$CURRENT
  exec "$CURRENT/tap-code-server" --data-dir "$DATA" serve --release-dir "$CURRENT" \
    --plugins-dir "$CURRENT/plugins" --themes-dir "$CURRENT/themes"
}

# BEGIN MANAGED UNINSTALL ENGINE
# 公開入口與離線部署工具內嵌同一段；不依賴已安裝的 tap-code。
managed_instances() {
  python3 -I - "$@" <<'PY'
import argparse
import contextlib
import errno
import fcntl
import functools
import grp
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import shlex
import shutil
import socket
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import time


class Rejected(Exception):
    pass


class ScopeError(Rejected):
    pass


def require(ok, message):
    if not ok:
        raise Rejected(message)


def present(path):
    return os.path.lexists(path)


def absolute(path):
    p = Path(path)
    require(p.is_absolute() and str(p) == os.path.normpath(str(p)) and
            not any(ord(c) < 32 for c in str(p)), f'不是有效的绝对路径：{p}')
    return p


def overlaps(a, b):
    return a == b or a in b.parents or b in a.parents


@functools.lru_cache(maxsize=None)
def private_group(uid, gid):
    try:
        owner, group = pwd.getpwuid(uid), grp.getgrgid(gid)
        return (uid != 0 and group.gr_name == owner.pw_name and owner.pw_gid == gid
                and all(name == owner.pw_name for name in group.gr_mem)
                and all(user.pw_uid == uid for user in pwd.getpwall() if user.pw_gid == gid))
    except KeyError:
        return False


def writable_by_others(info):
    return bool(info.st_mode & 0o002 or (info.st_mode & 0o020 and not private_group(info.st_uid, info.st_gid)))


def checked(path, kind=None):
    # 即使最後一層不存在，也不能沿著意外的父層連結建立檔案。
    require(path.resolve() == path, f'不接受符号链接路径：{path}')
    if not present(path):
        return None
    info = path.lstat()
    require(info.st_uid == os.geteuid() and not stat.S_ISLNK(info.st_mode)
            and not writable_by_others(info), f'路径所有者或权限不符合：{path}')
    if kind is not None:
        require(kind(info.st_mode), f'路径类型不符合：{path}')
    return info


def read_text(path):
    require(checked(path, stat.S_ISREG), f'缺少受管文件：{path}')
    with path.open(encoding='utf-8') as handle:
        text = handle.read(2 * 1024 * 1024 + 1)
    require(len(text) <= 2 * 1024 * 1024, f'文件过大：{path}')
    return text


def config(path):
    try:
        value = json.loads(read_text(path))
    except (ValueError, UnicodeError):
        raise Rejected(f'受管文件格式有误：{path}') from None
    require(isinstance(value, dict), f'受管文件格式有误：{path}')
    return value


def service_args(path):
    lines = [v.split('=', 1)[1] for v in read_text(path).splitlines() if v.startswith('ExecStart=')]
    require(len(lines) == 1, f'无法确认服务命令：{path}')
    try:
        return shlex.split(lines[0].replace('%%', '%'))
    except ValueError:
        raise Rejected(f'无法确认服务命令：{path}') from None


def effective_argv(value, expected):
    # systemctl show 的 ExecStart 是結構體陣列；拒絕多個命令，核對有效執行檔及所有參數。
    match = re.fullmatch(r'\{ path=(.*?) ; argv\[\]=(.*?) ;(?: [^{}]*)?\s*\}', value)
    if not match or match[1] != expected[0]:
        return False
    # 只採信能還原出同一組參數的顯示，拒絕無法區分參數邊界的路徑。
    try:
        return shlex.split(match[2]) == expected
    except ValueError:
        return False


def env_data(path, default):
    if not present(path):
        return default
    result = default
    for line in read_text(path).splitlines():
        if line.strip().startswith(('#', ';')) or '=' not in line:
            continue
        key, value = line.split('=', 1)
        if key.strip() == 'TAP_CODE_DATA_DIR':
            # 只接受部署工具寫出的字面絕對路徑，避免解讀 systemd 的續行或展開。
            require(value.strip() == value and not any(c in value for c in "\\\"'$"),
                    f'无法安全读取数据目录设置：{path}')
            result = absolute(value)
    return result


TEMPORARY_RECEIPT = re.compile(r'state\.new|\.failed-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')


def ls(path):
    return sorted(path.iterdir()) if checked(path, stat.S_ISDIR) else []


def select_link(path, predicate):
    if not present(path):
        return None
    require(path.parent.resolve() == path.parent and path.is_symlink()
            and path.lstat().st_uid == os.geteuid(), f'不符合预期的链接：{path}')
    target = path.parent / os.readlink(path)
    target = Path(os.path.normpath(target))
    require(predicate(target), f'链接不指向本实例：{path}')
    return target


def wait_until(check, seconds=10):
    # 服務管理的狀態有時要過一下才跟上（launchctl bootout 之後、systemctl start 之後）：輪詢到成立或逾時。
    deadline = time.monotonic() + float(os.environ.get('TAP_CODE_TEST_SERVICE_WAIT', seconds))
    while True:
        if check():
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.25)


def identities(items):
    result = []
    for p in items:
        if present(p):
            s = p.lstat()
            result.append((str(p), s.st_dev, s.st_ino, s.st_mtime_ns, s.st_mode,
                           os.readlink(p) if p.is_symlink() else None))
        else:
            result.append((str(p), None))
    return result


class Instance:
    def __init__(self, name, system, testing, internal=False):
        self.name = name
        self.system = system
        self.os = subprocess.check_output(['uname', '-s'], text=True).strip()
        self.uid = os.geteuid()
        self.prefix = absolute(testing) if testing else None
        require(self.os in ('Linux', 'Darwin'), '当前系统不支持卸载。')
        if self.os == 'Darwin' and system:
            raise ScopeError('Mac 本机部署不支持 --system。')
        # 測試覆寫只適用於所有路徑皆被限制在暫存根、且服務命令不會接觸真實服務的情況。
        if not self.prefix:
            if (self.uid == 0) != system:
                raise ScopeError('系统级操作需要 root 并明确指定 --system；普通用户不能指定 --system。')
        home_value = os.environ.get('HOME')
        if not home_value and system:
            home_value = pwd.getpwuid(self.uid).pw_dir
        require(home_value, '未设置 HOME，无法定位当前用户的部署。')
        home = absolute(home_value)
        state = absolute(os.environ.get('XDG_STATE_HOME') or str(home/'.local/state'))
        cfg = absolute(os.environ.get('XDG_CONFIG_HOME') or str(home/'.config'))
        datahome = absolute(os.environ.get('XDG_DATA_HOME') or str(home/'.local/share'))
        self.home = home
        if self.prefix:
            p = self.prefix
            checked(p, stat.S_ISDIR)
            self.app, self.default_data, self.conf = p/name, p/'data', p/'conf'
            self.state = p/'state'
            self.unit = p/'systemd'/f'{name}.service'
            if self.os == 'Darwin':
                self.unit = p/'LaunchAgents'/f'com.tap-code.{name}.plist'
            self.link, self.lock = p/'bin'/name, p/f'{name}-deploy.lock'
            suffix = '-system' if system else ''
            self.mgr, self.mstate = p/f'manager-lib{suffix}'/f'{name}-manager', p/f'manager-state{suffix}'/f'{name}-manager'
            self.legacy = p/'manager-lib'/f'{name}-frontend'
        elif system:
            lib = Path('/usr/local/lib')
            self.app, self.default_data, self.conf = lib/name, Path('/var/lib')/name, Path('/etc')/name
            self.state = Path('/var/lib')
            self.unit = Path('/etc/systemd/system')/f'{name}.service'
            self.link, self.lock = Path('/usr/local/bin')/name, Path('/run/lock')/f'{name}-deploy.lock'
            self.mgr, self.mstate = lib/f'{name}-manager', self.state/f'{name}-manager'
            self.legacy = lib/f'{name}-frontend'
        else:
            self.app, self.conf, self.state = datahome/name, cfg/name, state
            self.default_data, self.link = self.app/'data', home/'.local/bin'/name
            self.unit = cfg/'systemd/user'/f'{name}.service'
            if self.os == 'Darwin':
                self.unit = home/'Library/LaunchAgents'/f'com.tap-code.{name}.plist'
                lock_root = absolute(os.environ.get('TMPDIR') or '/tmp').resolve()
            else:
                lock_root = absolute(os.environ.get('XDG_RUNTIME_DIR') or '/tmp')
            self.lock = lock_root/f'{name}-{self.uid}-deploy.lock'
            self.mgr, self.mstate = home/'.local/lib'/f'{name}-manager', state/f'{name}-manager'
            self.legacy = home/'.local/lib'/f'{name}-frontend'
        self.munit = (self.prefix/'systemd-system' if self.prefix and system else self.unit.parent)/f'{name}-manager.service'
        self.receipt = self.state/f'{name}-retained'/'data.json'
        self.job = f'gui/{self.uid}/com.tap-code.{name}'
        self.env = self.conf/'server.env'
        self.current, self.releases, self.pending, self.web_client = [
            self.app/p for p in ('current','releases','pending','web-client')
        ]
        self.operations = self.app/'service-operations'
        self.data = env_data(self.env, self.default_data)
        if not present(self.env) and present(self.receipt):
            self.data = self.saved_identity()
        require(not self.prefix or self.prefix in self.data.parents,
                f'测试数据目录超出隔离范围：{self.data}')
        self.internal = internal

    def reserved_conflict(self):
        # 保留結尾的名稱可能就是舊服務管理器的單元、程式與狀態目錄。有任何部署痕跡時，單元必須確實是
        # 這支工具為同名執行內核寫出的，否則不碰。
        if not self.name.endswith(('-manager','-retained','-frontend')):
            return False
        if not any(present(p) for p in (self.unit,self.current,self.releases,self.pending,self.web_client,self.env,self.link)):
            return False
        if not present(self.unit) or self.unit.is_symlink() or not self.unit.is_file():
            return True
        try:
            text = self.unit.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return True
        if self.os == 'Darwin':
            return f'Managed by tap-code ({self.name});' not in text or f'<string>{self.link}</string>' not in text
        lines = text.splitlines()
        return not (lines and lines[0].startswith(f'# Managed by tap-code ({self.name})') and any(
            l.startswith((f'ExecStart="{self.current}/tap-code-server" ', f'ExecStart={self.current}/tap-code-server '))
            for l in lines))

    def ctl(self, args):
        # 測試前綴預設只記錄操作。需要測服務身分時可給隔離的假執行檔。
        if self.prefix:
            fake = os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND')
            if not fake:
                with (self.prefix/'systemctl.log').open('a') as out:
                    print(('launchctl' if self.os == 'Darwin' else 'systemctl'), *args, file=out)
                return subprocess.CompletedProcess(args, 3 if args[0] in ('is-active','is-enabled','print') else 0, '', '')
            require(self.prefix in absolute(fake).resolve().parents, '测试服务工具必须位于隔离目录内。')
            cmd = [fake]
        elif self.os == 'Darwin':
            cmd = ['launchctl']
        else:
            cmd = ['systemctl'] + ([] if self.system else ['--user'])
        return subprocess.run(cmd+args, capture_output=True, text=True)

    def run_ctl(self, args):
        require(self.ctl(args).returncode == 0, f'服务操作失败：{args[0]} {args[-1]}')

    def stop_member_slice(self, data):
        # 成員會話的記憶體上限：執行內核把成員的保管程序放進自己的 slice（server/src/teams/member_limits.rs 的
        # slice_name：資料目錄 realpath 的 sha256 前 8 碼）。保管程序停掉後 scope 自行收掉，這裡收掉這個實例
        # 空下來的 slice；同機其他實例的不碰。slice 不存在時不呼叫 systemctl。
        if self.os != 'Linux':
            return
        digest = hashlib.sha256(os.path.realpath(str(data)).encode()).hexdigest()[:8]
        name = f'tapcode-members-{digest}.slice'
        root = Path('/sys/fs/cgroup')
        if not self.system:
            root = root/f'user.slice/user-{self.uid}.slice/user@{self.uid}.service'
        if (root/'tapcode.slice'/'tapcode-members.slice'/name).is_dir():
            self.ctl(['stop', name])

    def verify_systemd(self, unit, args, working=None, environment=None):
        if self.prefix and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND'):
            return
        q = self.ctl(['show', '-p', 'FragmentPath', '-p', 'ExecStart', '-p', 'WorkingDirectory', '-p', 'EnvironmentFiles', '-p', 'User', unit.name])
        fields = dict(s.split('=',1) for s in q.stdout.splitlines() if '=' in s)
        require(q.returncode == 0 and fields.get('FragmentPath') == str(unit)
                and effective_argv(fields.get('ExecStart',''), args)
                and (working is None or fields.get('WorkingDirectory') == str(working))
                and fields.get('EnvironmentFiles','') == (f'{environment} (ignore_errors=no)' if environment else '')
                and fields.get('User','') in ('',str(self.uid),pwd.getpwuid(self.uid).pw_name),
                f'运行中的服务定义与受管单元不符：{unit}')

    def manager(self):
        if self.os != 'Linux' or not any(present(p) for p in (self.munit,self.mgr,self.mstate)):
            return []
        if not present(self.munit) and not self.prefix:
            # 單元檔被取走後，systemd 仍可能留著正在執行的服務。
            self.inactive(self.munit)
            self.not_enabled(self.munit)
        exe = self.mgr/'current/tap-code-manager'
        cfg = self.mstate/'manager.json'
        args = [str(exe), '--config', str(cfg)]
        # 同時接受刪除中斷後只剩單元或設定的狀態；沒有任何身分證據則不靠名稱猜測。
        if not present(self.munit) and not present(cfg):
            require(not ls(self.mgr) and not ls(self.mstate), '无法确认旧服务管理器的实例身份。')
            return [p for p in (self.mgr,self.mstate) if present(p)]
        if present(self.munit):
            require(service_args(self.munit) == args, f'旧服务管理器的单元身份不符：{self.munit}')
            self.verify_systemd(self.munit, args)
        if present(cfg):
            saved = config(cfg)
            require(saved.get('name') == self.name and saved.get('system') is self.system
                    and saved.get('stateDir') == str(self.mstate)
                    and saved.get('assetsDir') == str(self.mgr/'current/manage')
                    and saved.get('installer') == str(self.mgr/'current/install-backend.sh')
                    and saved.get('coreDir') == str(self.app),
                    f'旧服务管理器的配置身份不符：{cfg}')
        for task in (self.mstate/'task.json', self.mstate/'task.new'):
            if present(task):
                job = config(task).get('job')
                if isinstance(job, dict) and job.get('state') == 'running' and not self.prefix:
                    self.inactive(self.munit)
                    self.not_enabled(self.munit)
                    pid = self.ctl(['show','-p','MainPID','--value',self.munit.name])
                    require(pid.returncode == 0 and pid.stdout.strip() == '0', '旧服务管理器仍有未完成的维护工作。')
                else:
                    require(job is None or (isinstance(job, dict) and job.get('state') in ('succeeded','failed','done','success')),
                            '旧服务管理器有未完成的维护工作，请稍后重试。')
        for p in (self.mgr, self.mstate):
            require(not any(overlaps(p, q) for q in (self.app, self.data, self.conf, self.legacy, self.receipt.parent)),
                    f'旧服务管理器路径与必须保留的文件重叠：{p}')
        releases = []
        statefiles = []
        for path in ls(self.mgr):
            if path.name == 'current' or re.fullmatch(r'\.next\.\d+', path.name):
                select_link(path, lambda target: target.parent == self.mgr and re.fullmatch(r'release\.[A-Za-z0-9]+', target.name))
                releases.append(path)
            else:
                require(re.fullmatch(r'release\.[A-Za-z0-9]+',path.name), f'旧服务管理器有未知文件：{path}')
                for asset in ls(path):
                    if asset.name == 'manage':
                        for web in ls(asset):
                            require(web.name in ('index.html','manager.css','manager.js'), f'旧服务管理器有未知文件：{web}')
                            checked(web, stat.S_ISREG)
                    else:
                        require(asset.name in ('tap-code-manager','install-backend.sh'), f'旧服务管理器有未知文件：{asset}')
                        checked(asset, stat.S_ISREG)
                safe_tree(path)
                releases.append(path)
        for path in ls(self.mstate):
            require(path.name in ('manager.json','token','task.json','task.new','listening.json')
                    or re.fullmatch(r'\.listening-[A-Za-z0-9]+', path.name), f'旧服务管理器有未知文件：{path}')
            checked(path, stat.S_ISREG)
            statefiles.append(path)
        # 留到最後才刪身分證據，讓停用後中斷可以重驗並繼續清理。
        return releases + [p for p in statefiles if p != cfg] + [self.munit, cfg]

    def stop_manager(self):
        if not present(self.munit):
            return
        self.run_ctl(['disable','--now',self.munit.name])
        self.inactive(self.munit)
        self.not_enabled(self.munit)

    def is_inactive(self, unit):
        q = self.ctl(['is-active',unit.name])
        return q.returncode in (3,4) and (q.stdout.strip() in ('inactive','failed','unknown')
                                         or (self.prefix is not None and not q.stdout.strip()))

    def inactive(self, unit):
        require(self.is_inactive(unit), f'无法确认服务已停止：{unit}')

    def not_enabled(self, unit):
        q = self.ctl(['is-enabled',unit.name])
        require(q.stdout.strip() in ('disabled','not-found','static')
                or (self.prefix and not q.stdout.strip() and q.returncode != 0),
                f'无法确认服务已停用：{unit}')

    def core(self, cleanup=True):
        checked(self.app,stat.S_ISDIR)
        checked(self.conf,stat.S_ISDIR)
        checked(self.data,stat.S_ISDIR)
        if present(self.conf/'service-app'):
            require(not cleanup and self.os == 'Darwin', '此部署仍由旧应用托管，请先运行 migrate-launch-agent。')
            require(present(self.current/'tap-code-server'), '找不到旧版应用托管的执行内核。')
            return [self.conf/'service-app']
        if not present(self.unit):
            if not cleanup:
                checked(self.unit.parent,stat.S_ISDIR)
                select_link(self.link,lambda p:p == self.current/'tap-code')
                require(not any(overlaps(self.data,p) for p in (self.conf,self.releases,self.current,self.pending,
                                                               self.web_client,self.mgr,self.mstate,self.legacy,self.receipt.parent)),
                        f'数据目录与部署文件重叠：{self.data}')
            # 發佈後、寫入服務單元前中斷：只在有本工具的安裝標記且 current 可辨認時續作。
            if not cleanup and present(self.conf/'.install-pending') and present(self.current):
                checked(self.conf/'.install-pending', stat.S_ISREG)
                self.complete_current()
                return [self.current]
            if not cleanup and present(self.conf/'.install-pending') and not present(self.current):
                checked(self.conf/'.install-pending', stat.S_ISREG)
                return []
            require(not any(present(p) for p in (self.current, self.releases, self.pending, self.web_client))
                    and (not cleanup or not present(self.env)),
                    f'有部署文件但缺少可辨认的服务单元：{self.unit}')
            return []
        require(checked(self.unit, stat.S_ISREG), f'找不到服务单元：{self.unit}')
        if self.os == 'Darwin':
            try:
                p = plistlib.loads(read_text(self.unit).encode())
            except (ValueError, TypeError, plistlib.InvalidFileException):
                raise Rejected(f'无法辨认 LaunchAgent：{self.unit}') from None
            require(isinstance(p, dict) and p.get('Label') == self.job.split('/')[-1]
                    and p.get('ProgramArguments') == ['/bin/bash', str(self.link), '--name', self.name, 'run']
                    and p.get('WorkingDirectory') == str(self.data), f'LaunchAgent 身份不符：{self.unit}')
        else:
            lines = read_text(self.unit).splitlines()
            args = service_args(self.unit)
            require(args[:4] == [str(self.current/'tap-code-server'), '--data-dir', str(self.data), 'serve']
                    and [l for l in lines if l.startswith('EnvironmentFile=')] == [f'EnvironmentFile={self.env}']
                    and f'WorkingDirectory={self.data}' in lines, f'执行内核单元身份不符：{self.unit}')
            self.verify_systemd(self.unit, args, self.data, self.env)
        select_link(self.current, lambda p: p.parent == self.releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*',p.name))
        if not cleanup:
            self.complete_current()
            return [self.unit]
        if present(self.current) and self.current.exists():
            self.complete_current()
        selected = [self.current]
        if present(self.link):
            if self.link.is_symlink() and os.path.normpath(self.link.parent/os.readlink(self.link)) == str(self.current/'tap-code'):
                select_link(self.link, lambda p: p == self.current/'tap-code')
                selected.append(self.link)
            else:
                print(f'将保留：不指向本实例的命令 {self.link}')
        blockers = []
        for base in (self.releases,self.pending):
            for release in ls(base):
                try:
                    temporary = release.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._-]*', release.name)
                    if temporary and base == self.pending and release.name.endswith('.tar.gz'):
                        checked(release, stat.S_ISREG)
                    else:
                        checked(release, stat.S_ISDIR)
                        # pending/ 另有後端下載的網頁版（web-<版本>）與本機建置留下的網頁版（local-web-<提交>）。
                        valid_meta = checked(release/'release.json', stat.S_ISREG) or (
                            base == self.pending and release.name.startswith(('web-', 'local-web-'))
                            and checked(release/'web-release.json', stat.S_ISREG)
                        )
                        require(temporary or valid_meta, f'无法辨认发布版本：{release}')
                        safe_tree(release)
                except Rejected as exc:
                    blockers.append(str(exc))
            # 不存在的目錄不列入計畫（例如從未下載過更新的 pending）。
            if present(base):
                selected.append(base)
        if present(self.web_client):
            try:
                checked(self.web_client, stat.S_ISDIR)
                web_releases = self.web_client/'releases'
                web_pending = self.web_client/'pending'
                for entry in ls(self.web_client):
                    if entry.name in ('current', '.current.next') or re.fullmatch(r'\.current-[0-9a-f-]+', entry.name):
                        select_link(entry, lambda p: p.parent == web_releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]*', p.name))
                    elif entry.name in ('installed.json', 'current.txt') or re.fullmatch(r'\.(?:installed\.json|current\.txt|tmp)[A-Za-z0-9._-]*', entry.name):
                        checked(entry, stat.S_ISREG)
                    elif entry.name == 'releases':
                        checked(web_releases, stat.S_ISDIR)
                        for wrel in ls(web_releases):
                            wtemp = wrel.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._+-]*', wrel.name)
                            checked(wrel, stat.S_ISDIR)
                            require(wtemp or checked(wrel/'web-release.json', stat.S_ISREG), f'无法辨认网页客户端版本：{wrel}')
                            safe_tree(wrel)
                    elif entry.name == 'pending':
                        checked(web_pending, stat.S_ISDIR)
                        for wp in ls(web_pending):
                            wptemp = wp.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._+-]*', wp.name)
                            if wptemp and wp.name.endswith('.tar.gz'):
                                checked(wp, stat.S_ISREG)
                            else:
                                checked(wp, stat.S_ISDIR)
                                require(wptemp or (wp.name.startswith('web-') and checked(wp/'web-release.json', stat.S_ISREG)),
                                        f'无法辨认待应用的网页客户端：{wp}')
                                safe_tree(wp)
                    else:
                        raise Rejected(f'网页客户端目录中有未知文件：{entry}')
                selected.append(self.web_client)
            except Rejected as exc:
                blockers.append(str(exc))
        for path in ls(self.conf):
            try:
                require(path.name in ('server.env','legacy-app','.manager-migration-pending','.install-pending'), f'部署设置中有未知文件：{path}')
                checked(path, stat.S_ISREG)
                selected.append(path)
            except Rejected as exc:
                blockers.append(str(exc))
        require(not blockers, '\n'.join(blockers))
        require(not any(overlaps(p,self.data) for p in selected), f'数据目录与部署文件重叠：{self.data}')
        seen_data_meta = set()
        for meta_name in (
            'update-channel',
            'web-update-channel',
            'web-update-dev.json',
            'web-update-download.json',
            'web-update-check.json',
        ):
            meta_path = self.data/meta_name
            if present(meta_path):
                checked(meta_path, stat.S_ISREG)
                selected.append(meta_path)
                seen_data_meta.add(meta_path)
        if present(self.data):
            for meta_path in sorted(self.data.glob('web-update-check-*.json')):
                if meta_path not in seen_data_meta and re.fullmatch(r'web-update-check-[A-Za-z0-9._-]+\.json', meta_path.name):
                    checked(meta_path, stat.S_ISREG)
                    selected.append(meta_path)
                    seen_data_meta.add(meta_path)
        return selected+[self.unit]

    def operation_receipts(self, temporaries=None):
        # temporaries：收集維護工作與 Core 寫到一半的暫存（不列入身分比對）。
        if not present(self.operations):
            return []
        def private_directory(path):
            info = checked(path,stat.S_ISDIR)
            require(info and stat.S_IMODE(info.st_mode) == 0o700, f'维护收据目录权限不符合：{path}')

        private_directory(self.operations)
        allowed = {'request','binding','admitted','state','abort','release','unit','live.lock','worker'}
        blockers = []
        paths = [self.operations]
        for operation in ls(self.operations):
            try:
                require(re.fullmatch(r'[a-f0-9]{64}',operation.name), f'无法辨认维护操作目录：{operation}')
                private_directory(operation)
                paths.append(operation)
                for path in ls(operation):
                    try:
                        if TEMPORARY_RECEIPT.fullmatch(path.name):
                            # 外部工作寫 state.new、Core 寫 .failed-<uuid> 後才改名；中途被終止會留下，
                            # Core 運行中也可能短暫出現。照精確名稱接受，停機後清除。
                            if checked(path,stat.S_ISREG) and temporaries is not None:
                                temporaries.append(path)
                            continue
                        require(path.name in allowed, f'维护收据中有未知文件：{path}')
                        checked(path,stat.S_ISREG)
                        paths.append(path)
                    except Rejected as exc:
                        blockers.append(str(exc))
            except Rejected as exc:
                blockers.append(str(exc))
        require(not blockers, '\n'.join(blockers))
        safe_tree(self.operations,purge=True)
        return paths

    def complete_current(self):
        release = select_link(self.current, lambda p: p.parent == self.releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*',p.name))
        require(release and checked(release/'release.json',stat.S_ISREG) and all(
            checked(release/name,stat.S_ISREG) and (release/name).stat().st_mode & 0o111
            for name in ('tap-code-server','tap-code')), f'找不到完整的执行内核部署：{self.current}')

    def recording(self):
        # 測試前綴沒有給假服務工具時只記錄操作，查不到真正的狀態。
        return self.prefix is not None and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND')

    def job_gone(self):
        q = self.ctl(['print',self.job])
        return q.returncode != 0 and ('Could not find service' in q.stderr
                                      or (self.prefix is not None and q.returncode in (3,113)))

    def job_running(self):
        q = self.ctl(['print',self.job])
        return q.returncode == 0 and re.search(r'^\s*state = running\s*$', q.stdout, re.M) is not None

    def stop_core(self):
        if self.os == 'Darwin':
            if self.ctl(['print',self.job]).returncode == 0:
                self.run_ctl(['bootout',self.job])
            # bootout 回來時 launchd 可能還在收工作（實測約 0.5 秒後才查不到）：等它消失，最多 10 秒。
            require(wait_until(self.job_gone), '无法确认 LaunchAgent 已卸载。')
        else:
            self.run_ctl(['disable','--now',self.unit.name])
            require(wait_until(lambda: self.is_inactive(self.unit)), f'无法确认服务已停止：{self.unit}')
            self.not_enabled(self.unit)

    def core_state(self):
        if self.os == 'Darwin':
            return (self.ctl(['print',self.job]).returncode == 0, False)
        # 不讀取環境內容；暫存啟用與持久啟用分開還原。
        active = self.ctl(['is-active',self.unit.name])
        enabled = self.ctl(['is-enabled',self.unit.name]).stdout.strip()
        require(active.returncode in (0,3,4), f'无法确认服务当前状态：{self.unit}')
        return (active.returncode == 0, enabled)

    def restore_core(self, state):
        active, enabled = state
        try:
            if self.os == 'Darwin':
                if active:
                    # 先等剛卸下的工作消失再載入；載入後確認真的在運行，不憑 print 的結束碼宣稱已恢復。
                    wait_until(self.job_gone)
                    if self.ctl(['print',self.job]).returncode != 0:
                        self.run_ctl(['bootstrap',f'gui/{self.uid}',str(self.unit)])
                    require(self.recording() or wait_until(self.job_running), '服务未恢复运行。')
            else:
                if enabled in ('enabled','enabled-runtime'):
                    self.run_ctl(['enable'] + (['--runtime'] if enabled == 'enabled-runtime' else []) + [self.unit.name])
                if active:
                    self.run_ctl(['start',self.unit.name])
                    require(self.recording() or wait_until(lambda: self.ctl(['is-active',self.unit.name]).returncode == 0),
                            '服务未恢复运行。')
            print('tap-code: 卸载未完成；已恢复原服务的启用和运行状态。',file=sys.stderr)
        except Rejected:
            print(f'tap-code: 卸载未完成；未能自动恢复服务，请通过 SSH 检查：{self.unit}',file=sys.stderr)

    def saved_identity(self):
        if not present(self.receipt):
            return None
        parent = checked(self.receipt.parent, stat.S_ISDIR)
        mode = checked(self.receipt, stat.S_ISREG).st_mode
        require(not parent.st_mode & 0o077 and stat.S_IMODE(mode) == 0o600,
                f'数据定位记录权限不符合：{self.receipt}')
        value = config(self.receipt)
        require(value.get('name') == self.name and value.get('system') is self.system,
                f'数据定位记录的实例不符：{self.receipt}')
        data = absolute(value.get('data',''))
        require(not self.prefix or self.prefix in data.parents, '数据定位记录超出测试范围。')
        current = checked(data, stat.S_ISDIR)
        # purge 已完成但腳本中斷時，保留相同定位證據，允許確認後清除收據。
        if current:
            require([current.st_dev,current.st_ino] == value.get('identity'), f'数据目录已被替换：{data}')
        return data

    def save_receipt(self, data):
        s = checked(data, stat.S_ISDIR)
        if not s:
            return
        self.receipt.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
        parent = checked(self.receipt.parent, stat.S_ISDIR)
        require(not parent.st_mode & 0o077, f'记录目录权限不符合：{self.receipt.parent}')
        fd, staged = tempfile.mkstemp(prefix='.data-',dir=self.receipt.parent)
        try:
            with os.fdopen(fd,'w') as stream:
                json.dump({'name':self.name,'system':self.system,'data':str(data),'identity':[s.st_dev,s.st_ino]},stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(staged,self.receipt)
        finally:
            Path(staged).unlink(missing_ok=True)


def safe_tree(path, purge=False):
    root = checked(path, stat.S_ISDIR)
    if not root:
        return
    require(shutil.rmtree.avoids_symlink_attacks, '本机无法安全递归删除文件。')
    if os.path.ismount(path):
        raise Rejected(f'目录是挂载点：{path}')
    if Path('/proc/self/mountinfo').is_file():
        with open('/proc/self/mountinfo', encoding='utf-8') as mounts:
            for line in mounts:
                token = line.split()[4]
                point = Path(re.sub(r'\\([0-7]{3})',lambda m:chr(int(m[1],8)),token))
                require(point != path and path not in point.parents, f'目录包含挂载点：{point}')
    def fail(e):
        raise e
    for folder, dirs, files in os.walk(path, followlinks=False, onerror=fail):
        for name in dirs+files:
            item = Path(folder)/name
            entry = item.lstat()
            require(entry.st_dev == root.st_dev and entry.st_uid == os.geteuid(), f'目录包含其他所有者或文件系统：{item}')
            if stat.S_ISLNK(entry.st_mode):
                if purge:
                    target = item.resolve()
                    require(target == path or path in target.parents, f'数据包含指向外部的符号链接：{item}')
            elif stat.S_ISDIR(entry.st_mode):
                require(not os.path.ismount(item) and not writable_by_others(entry),
                        f'目录包含挂载点或可由其他用户写入的路径：{item}')


def checkpoint(db):
    # 只在確認服務與保管程序都已停止後呼叫；失敗時回傳原因，由呼叫端拒絕刪除。
    try:
        with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=rw',uri=True,timeout=2)) as conn:
            busy, _, _ = conn.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()
            return '数据库正被其他程序使用' if busy else ''
    except sqlite3.Error as exc:
        return str(exc)


def purge_check(instance, data, after_stop=False):
    require(data not in (instance.home, instance.home.parent, instance.default_data.parent)
            and len(data.parts) >= 3 and Path('/tmp') != data and Path('/var/tmp') != data,
            f'数据目录不是实例专用路径：{data}')
    protected = [instance.home, instance.conf, instance.mgr, instance.mstate, instance.receipt.parent, instance.legacy]
    require(instance.home not in data.parents or data == instance.default_data or
            (data.parts[len(instance.home.parts)] not in ('.ssh','.config','.claude','.codex','.gemini','Library')),
            f'数据目录在受保护的位置：{data}')
    require(not any(data == p or data in p.parents for p in protected), f'数据目录与保留位置重叠：{data}')
    if present(data):
        safe_tree(data, purge=True)
        db = data/'tap-code.sqlite3'
        require(checked(db, stat.S_ISREG), f'未找到可验证的执行内核数据库：{db}')
        walpath = db.with_name(db.name+'-wal')
        wal = checked(walpath,stat.S_ISREG)
        if wal and wal.st_size > 32:
            # immutable 避免列計畫時 SQLite 建立共享記憶體；有 WAL 就等停機後再核對，不讀過期專案清單。
            if not after_stop:
                return
            # 執行內核與保管程序都已退出：自己把 WAL 寫回主資料庫（舊版執行內核停止時不寫回），再核對專案。
            reason = checkpoint(db)
            wal = checked(walpath,stat.S_ISREG)
            require(not (wal and wal.st_size > 32),
                    f'数据库仍有待保存的记录，未能写回主数据库（{reason or "仍有其他连接"}）；未删除数据。')
        try:
            with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=ro&immutable=1',uri=True,timeout=2)) as conn:
                for (project,) in conn.execute('SELECT path FROM projects'):
                    if Path(project).is_absolute():
                        require(not overlaps(data, Path(project).resolve()), f'数据目录与项目重叠：{project}')
        except sqlite3.Error:
            raise Rejected(f'无法核对执行内核数据库与项目目录：{db}') from None


def session_count(instance, data):
    if instance.prefix and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND'):
        return None
    db = data/'tap-code.sqlite3'
    try:
        if not instance.core_state()[0]:
            return None
        if not checked(db,stat.S_ISREG):
            return None
        # WAL/SHM 已存在時唯讀查目前資料；缺 SHM 就不能開有待保存的 WAL，避免預演建立檔案。
        wal = checked(db.with_name(db.name+'-wal'),stat.S_ISREG)
        shm = checked(db.with_name(db.name+'-shm'),stat.S_ISREG)
        if wal and wal.st_size > 32 and not shm:
            return None
        mode = '?mode=ro' if wal and shm else '?mode=ro&immutable=1'
        with contextlib.closing(sqlite3.connect(db.as_uri()+mode,uri=True,timeout=1)) as conn:
            return conn.execute("SELECT COUNT(*) FROM sessions WHERE json_extract(data,'$.status')='running'").fetchone()[0]
    except (sqlite3.Error,Rejected,OSError):
        return None
def exclusive_data(instance, data):
    # 其他已知实例的设置及定位收据不可指向同一目录或父子目录。
    paths = set(instance.conf.parent.glob('*/server.env'))
    paths.update(instance.state.glob('*-retained/data.json'))
    if not instance.prefix:
        paths.update(Path('/etc').glob('*/server.env'))
        paths.update(Path('/var/lib').glob('*-retained/data.json'))
        paths.update((instance.home/'.config').glob('*/server.env'))
        paths.update((instance.home/'.local/state').glob('*-retained/data.json'))
    blockers = []
    for path in sorted(paths - {instance.env, instance.receipt}):
        if path.name == 'server.env':
            name = path.parent.name
            system = Path('/etc') in path.parents and not instance.prefix
            default = Path('/var/lib')/name if system else instance.app.parent/name/'data'
            unit_dir = Path('/etc/systemd/system') if system else path.parent.parent/'systemd/user'
            peer = present(unit_dir/f'{name}.service') or overlaps(data,default)
            possible_overlap = False
            try:
                # 只辨認可能相關的鍵，不印其他設定。不安全的檔案僅在可能重疊時拒絕。
                if not peer:
                    s = path.lstat()
                    if not stat.S_ISREG(s.st_mode) or s.st_size > 2 * 1024 * 1024:
                        continue
                    with path.open(encoding='utf-8') as source:
                        assignments = [line.partition('=')[2].strip().strip('\"\'') for line in source
                                       if re.match(r'^\s*TAP_CODE_DATA_DIR\s*=',line)]
                    possible_overlap = any(Path(v).is_absolute() and overlaps(data,Path(v).resolve()) for v in assignments)
                    if not possible_overlap:
                        continue
                other = env_data(path, default)
            except (Rejected,OSError,UnicodeError):
                if peer or possible_overlap:
                    blockers.append(f'无法核对可能共用的数据目录：{path}')
                continue
        else:
            try:
                other = absolute(config(path).get('data',''))
            except (Rejected,OSError,UnicodeError):
                continue
        if overlaps(data, other):
            blockers.append(f'数据目录与其他实例共用：{path}')
    require(not blockers, '\n'.join(blockers))


def holders(data, platform):
    checked(data, stat.S_ISDIR)
    folder = data/'holders'
    out = []
    # 保管程序對過長的路徑使用同一個雜湊目錄；只看本資料目錄對應的那一個。
    fitted = Path('/tmp')/f'tap-code-{os.getuid()}'/hashlib.sha256(os.fsencode(folder)).hexdigest()[:16]
    limit = 103 if platform == 'Darwin' else 107
    if len(os.fsencode(folder/('0'*36+'.sock'))) > limit and present(fitted):
        for p in (fitted.parent,fitted):
            p = checked(p,stat.S_ISDIR)
            require(not p.st_mode & 0o077, '保管程序套接字目录权限不符合。')
    for parent in (folder,fitted) if len(os.fsencode(folder/('0'*36+'.sock'))) > limit else (folder,):
        for path in ls(parent):
            require(re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.sock',path.name),
                    f'无法辨认保管程序套接字：{path}')
            checked(path, stat.S_ISSOCK)
            out.append(path)
    return out


def stop_holders(sockets, probe=False):
    def read(stream, size):
        blocks = bytearray()
        while len(blocks) < size:
            block = stream.recv(size-len(blocks))
            if not block:
                raise OSError('closed')
            blocks.extend(block)
        return bytes(blocks)
    def send(stream, kind, body=b''):
        stream.sendall(struct.pack('>BI',kind,len(body))+body)
    def receive(stream):
        kind, length = struct.unpack('>BI',read(stream,5))
        if length > 8*1024*1024:
            raise OSError('oversize')
        return kind,read(stream,length)
    for path in sockets:
        try:
            with socket.socket(socket.AF_UNIX) as stream:
                stream.settimeout(1)
                try:
                    stream.connect(str(path))
                except OSError as e:
                    if e.errno in (errno.ENOENT,errno.ECONNREFUSED):
                        continue
                    raise
                # 不相容版本的 HELLO 仍會收到 WELCOME，但 holder 不會換掉目前接著的 Core。
                version = 0 if probe else 1
                send(stream,1,json.dumps({'version':version,'from':18446744073709551615}).encode())
                kind, raw = receive(stream)
                require(kind == 101 and json.loads(raw).get('version') == 1, f'无法核对保管程序：{path}')
                if probe:
                    continue
                send(stream,4)
                until = time.monotonic()+12
                while time.monotonic() < until:
                    try:
                        kind,_ = receive(stream)
                    except socket.timeout:
                        continue
                    if kind == 103:
                        send(stream,6)
                        break
                else:
                    raise OSError('timeout')
            until = time.monotonic()+3
            while present(path) and time.monotonic() < until:
                time.sleep(.05)
            require(not present(path), f'无法确认保管程序已退出：{path}')
        except (OSError,ValueError,AttributeError):
            verb = '身份' if probe else '已退出'
            raise Rejected(f'无法确认保管程序{verb}：{path}') from None


@contextlib.contextmanager
def deploy_lock(instance):
    path = instance.lock
    require(path.parent.resolve() == path.parent, f'部署锁位置不符合：{path}')
    path.parent.mkdir(parents=True,exist_ok=True)
    if not shutil.which('flock') and not instance.prefix:
        directory = path.with_suffix(path.suffix+'.d')
        try:
            directory.mkdir(mode=0o700)
        except FileExistsError:
            checked(directory,stat.S_ISDIR)
            owner = directory/'pid'
            if not present(owner):
                raise Rejected(f'已有部署工作，请稍后重试：{path}') from None
            text = read_text(owner).strip()
            require(re.fullmatch(r'[1-9][0-9]{0,8}',text), '部署锁的程序标识有误。')
            try:
                os.kill(int(text),0)
            except ProcessLookupError:
                owner.unlink()
                directory.rmdir()
                directory.mkdir(mode=0o700)
            else:
                raise Rejected(f'已有部署工作，请稍后重试：{path}') from None
        try:
            (directory/'pid').write_text(f'{os.getpid()}\n')
            yield
        finally:
            (directory/'pid').unlink(missing_ok=True)
            directory.rmdir()
    else:
        # Linux 外部工作可能已持有部署鎖的 fd 9。只在同一個正式鎖檔身分吻合時沿用，仍要實際取得 flock。
        inherited = os.environ.get('TAP_CODE_DEPLOY_LOCK_FD') == '9' and os.environ.get('LOCKED') == '1'
        if inherited:
            checked(path,stat.S_ISREG)
            try:
                held = os.fstat(9)
            except OSError:
                raise Rejected('未收到继承的部署锁（文件描述符 9），未更改本机。') from None
            require(present(path) and os.path.samestat(held,path.lstat()),'继承的部署锁不属于此实例。')
        fd = 9 if inherited else os.open(path,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
        try:
            s = os.fstat(fd)
            require(stat.S_ISREG(s.st_mode) and s.st_uid == os.geteuid() and s.st_nlink == 1,
                    f'部署锁身份不符合：{path}')
            try:
                fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:
                raise Rejected('已有部署工作，请稍后重试。') from None
            yield
        finally:
            if not inherited:
                os.close(fd)


def remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def remove_manager(instance, paths):
    if not paths:
        return
    instance.stop_manager()
    fd = None
    try:
        if present(instance.mstate):
            fd = os.open(instance.mstate,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
            try:
                fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:
                raise Rejected('无法确认旧服务管理器已停止。') from None
        require(instance.manager() == paths, '旧服务管理器已变化，请重试。')
        for path in paths:
            remove(path)
        for directory in (instance.mgr,instance.mstate):
            if present(directory):
                directory.rmdir()
        instance.run_ctl(['daemon-reload'])
        print(f'已移除旧服务管理器：{instance.munit}')
    finally:
        if fd is not None:
            os.close(fd)


def snapshot(instance, purge):
    core, manager = instance.core(), instance.manager()
    saved = instance.saved_identity()
    data = instance.data if core else (saved if saved else instance.default_data)
    if core and saved:
        require(data == saved, '部署与数据定位记录不一致。')
    if core or saved:
        exclusive_data(instance,data)
    require(not purge or core or saved or not present(data), f'没有足够证据删除数据：{data}')
    if purge and (core or saved) and present(data):
        purge_check(instance,data)
    if manager:
        require(not any(overlaps(data,p) for p in manager), f'数据与旧服务管理器路径重叠：{data}')
    paths = holders(data,instance.os) if (core or saved) and present(data) else []
    signature = identities(core+manager+[data,instance.receipt,instance.mstate/'task.json'])
    return core,manager,saved,data,paths,signature


def confirm(instance, args):
    if args.yes:
        return True
    try:
        with os.fdopen(os.open('/dev/tty', os.O_RDWR), 'r', encoding='utf-8') as tty:
            expected = f'删除数据 {instance.name}' if args.purge else instance.name
            os.write(tty.fileno(),f'请输入「{expected}」以确认：'.encode())
            return tty.readline().rstrip('\r\n') == expected
    except OSError:
        # 沒有終端不算輸入不符：只印這一句，呼叫端不再接「确认不符」。
        print('tap-code: 没有控制终端，未更改本机。自动化须同时指定 --name、--yes 和 --confirm-name。',file=sys.stderr)
        return None


def main(argv):
    class Parser(argparse.ArgumentParser):
        def error(self, _message):
            self.exit(2,'tap-code: 卸载参数有误，请执行 --help 查看用法。\n')

    parser = Parser(prog='uninstall.sh', add_help=False, allow_abbrev=False)
    parser.add_argument('action',choices=['uninstall','migration-check','migration-finish','install-data'])
    parser.add_argument('--name',action='append')
    parser.add_argument('--system',action='store_true')
    parser.add_argument('--purge',action='store_true')
    parser.add_argument('--yes',action='store_true')
    parser.add_argument('--confirm-name')
    parser.add_argument('--dry-run',action='store_true')
    parser.add_argument('--help',action='store_true')
    args = parser.parse_args(argv)
    if args.help:
        print('用法：uninstall.sh [--name NAME] [--system] [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]\n默认实例：tap-code。默认保留数据；--purge 也删除此实例的数据。\n--system 仅支持 Linux 系统级安装，需要 root；Mac 仅支持本用户的 LaunchAgent。\n--dry-run 只列计划；非交互操作须同时指定 --name、--yes 和完全相同的 --confirm-name。')
        return 0
    if args.name and len(args.name) != 1:
        parser.error('duplicate name')
    name = args.name[0] if args.name else 'tap-code'
    # 保留結尾只在新裝時拒絕；已存在的這類實例仍可卸載，身分由服務單元與檔案核對。
    if not re.fullmatch(r'[a-z][a-z0-9-]{0,63}',name) or ((args.yes or args.confirm_name is not None) and
            (not args.yes or args.name is None or args.confirm_name != name)):
        print('tap-code: 实例名称或非交互确认参数有误。',file=sys.stderr)
        return 2
    prefix = os.environ.get('TAP_CODE_PREFIX')
    instance = Instance(name,args.system,prefix,args.action != 'uninstall')
    if args.action == 'uninstall' and instance.reserved_conflict():
        print(f'tap-code: 名称 {name} 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。',file=sys.stderr)
        return 2
    if args.action == 'uninstall' and instance.os == 'Darwin':
        if instance.uid == 0 and not instance.prefix:
            raise ScopeError('Mac 本机部署须由登录用户卸载。')
    if args.action == 'install-data':
        data = instance.saved_identity()
        if data:
            require(not present(instance.env) or instance.data == data, '部署与数据定位记录不一致。')
            require(not any(overlaps(data,p) for p in (instance.mgr,instance.mstate,instance.conf,instance.legacy)),
                    '定位记录与部署文件重叠。')
            exclusive_data(instance,data)
            print(data)
        return 0
    if args.action != 'uninstall':
        paths = instance.manager()
        core = instance.core(cleanup=False)
        instance.operation_receipts()
        if args.action == 'migration-finish':
            require(core and core != [instance.current], '执行内核尚未完整安装，保留旧服务管理器。')
            remove_manager(instance,paths)
        else:
            if instance.os == 'Linux' and present(instance.legacy):
                print(f'保留旧网页代理：{instance.legacy}。确认代理已切换后请另行处理。',file=sys.stderr)
            print(('installing' if core == [instance.current] else 'core' if core else 'none') + ('+manager' if paths else ''))
        return 0
    before = snapshot(instance,args.purge)
    core,manager,saved,data,paths,_ = before
    temporaries = []
    receipts = instance.operation_receipts(temporaries)
    receipts_identity = identities(receipts)
    if not core and not manager and not saved and not receipts:
        print('未发现此实例，无需卸载。')
        return 0
    print(f'实例：{name}（{"系统级" if args.system else "当前用户"}）')
    if core or saved or paths:
        count = session_count(instance, data) if core else None
        print(f'将结束的会话：{count} 个；所有设备将断开连接。' if count is not None else
              '将结束的会话：无法确认会话数量；将结束此实例的会话并断开所有设备。')
    else:
        print('将结束的会话：没有待停止的执行内核服务。')
    print('即将移除：')
    for path in core+manager+([] if args.purge else temporaries):
        print(f'  {path}')
    if core or saved:
        if args.purge:
            print(f'  {data}\n  {instance.receipt}')
        else:
            print(f'将保留：{data}\n数据定位记录：{instance.receipt}')
    if receipts:
        if args.purge:
            print(f'  {instance.operations}')
        else:
            print(f'将保留：{instance.operations}（用于通过 SSH 查看停止或卸载的结果）。')
    print('将保留：项目源代码、其他实例及客户端。')
    if core and instance.system:
        print(f'将保留：{instance.app}（保留外部维护工作及操作记录）。')
    if manager and present(instance.legacy):
        print(f'将保留旧网页代理：{instance.legacy}。确认代理已切换后请另行处理。')
    if args.dry_run or (not core and not manager and not args.purge):
        return 0
    sys.stdout.flush()
    if instance.os == 'Linux' and not instance.prefix:
        with open('/proc/self/cgroup',encoding='utf-8') as cgroups:
            own = {instance.unit.name, instance.munit.name}
            require(not any(own.intersection(line.rstrip().split('/')) for line in cgroups),
                    '请在要卸载的服务之外执行卸载。')
    confirmed = confirm(instance,args)
    if not confirmed:
        if confirmed is not None:
            print('tap-code: 确认不符，未更改本机。',file=sys.stderr)
        return 2
    with deploy_lock(instance):
        # 重新讀 scope、實際 DATA、服務與檔案身分；確認時看過的計畫不能改成另一份。
        fresh = Instance(name,args.system,prefix)
        after = snapshot(fresh,args.purge)
        require(before[:4] == after[:4] and before[5] == after[5], '卸载计划已变化，请重新检查并确认。')
        if args.purge:
            require(identities(fresh.operation_receipts()) == receipts_identity, '维护收据已变化，请重新检查并确认。')
            require(not overlaps(fresh.operations,data), f'维护收据与数据目录重叠：{fresh.operations}')
        if core or saved:
            stop_holders(holders(data,fresh.os),probe=True)
        created_receipt = False
        if core:
            # 先保留定位資料；排除停機／刪除一半後失去自訂 DATA 路徑的情況。
            created_receipt = not present(fresh.receipt)
            fresh.save_receipt(data)
        original = fresh.core_state() if core else None
        leftovers = []
        try:
            if core:
                fresh.stop_core()
            if core or saved:
                stop_holders(holders(data,fresh.os))
                fresh.stop_member_slice(data)
            if receipts and not args.purge:
                # 服務停止後、刪任何檔案前先核對收據並收集暫存：有新的未知檔就在這裡停下並恢復服務，
                # 不會刪了一半才失敗。
                fresh.operation_receipts(leftovers)
            if args.purge and (core or saved) and present(data):
                require(fresh.saved_identity() == data, '数据定位记录已变化。')
                purge_check(fresh,data,after_stop=True)
                exclusive_data(fresh,data)
        except (Rejected,OSError):
            if original is not None:
                fresh.restore_core(original)
                # 還沒移除任何部署檔案，設定仍指向資料目錄：這次才建的定位記錄不必留下。
                if created_receipt:
                    fresh.receipt.unlink(missing_ok=True)
                    with contextlib.suppress(OSError):
                        fresh.receipt.parent.rmdir()
            raise
        if manager:
            remove_manager(fresh,manager)
        if core:
            for path in core:
                remove(path)
            if fresh.os == 'Linux':
                fresh.run_ctl(['daemon-reload'])
            if present(fresh.conf):
                fresh.conf.rmdir()
        if args.purge and (core or saved):
            if present(data):
                require(fresh.saved_identity() == data, '数据定位记录已变化。')
                purge_check(fresh,data,after_stop=True)
                exclusive_data(fresh,data)
                remove(data)
            fresh.receipt.unlink(missing_ok=True)
            if present(fresh.receipt.parent):
                fresh.receipt.parent.rmdir()
        if args.purge and receipts:
            require(identities(fresh.operation_receipts()) == receipts_identity, '维护收据已变化，未删除维护记录。')
            remove(fresh.operations)
        else:
            # 保留收據時只清除停機後核對過的暫存；服務已停止，不會再有寫到一半的檔案。
            for path in leftovers:
                path.unlink(missing_ok=True)
        if args.purge:
            # 只清自己建立、已經空了的實例目錄（rmdir 不刪有內容的目錄），以及本實例的部署鎖檔。
            # 沿用外部工作的鎖時不刪，鎖檔仍由它持有。
            # 卸載已完成，清理失敗不影響結果。
            with contextlib.suppress(Rejected, OSError):
                if checked(fresh.app, stat.S_ISDIR):
                    fresh.app.rmdir()
            with contextlib.suppress(Rejected, OSError):
                if os.environ.get('TAP_CODE_DEPLOY_LOCK_FD') != '9' and checked(fresh.lock, stat.S_ISREG):
                    fresh.lock.unlink()
        print('卸载已完成。')
    return 0


try:
    sys.exit(main(sys.argv[1:]))
except ScopeError as exc:
    print(f'tap-code: {exc}',file=sys.stderr)
    sys.exit(2)
except (Rejected, OSError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
    print(f'tap-code: {exc}',file=sys.stderr)
    sys.exit(1)
PY
}
# END MANAGED UNINSTALL ENGINE

cmd_uninstall() {
  local arg scope=() flags=()
  if [[ $OS == Linux && ( $EUID -eq 0 && -z $PREFIX || -n $PREFIX && ${TAP_CODE_TEST_SCOPE:-user} == system ) ]]; then
    scope=(--system)
  fi
  for arg in "$@"; do
    case $arg in
      --help|-h)
        printf '%s\n' '用法：tap-code uninstall [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]' \
          '默认保留数据。非交互操作须在 uninstall 前明确指定实例名，并提供一致的确认名称。'
        return;;
      --yes) [[ $NAME_EXPLICIT == 1 ]] || { echo 'tap-code: 非交互卸载需要明确指定 --name。' >&2; return 2; };;
      --system) [[ ${scope[0]:-} == --system ]] || { echo 'tap-code: --system 需要 Linux 系统级部署。' >&2; return 2; }; continue;;
      --name|--name=*) echo 'tap-code: 请将 --name 放在 uninstall 前。' >&2; return 2;;
    esac
    flags+=("$arg")
  done
  command -v python3 >/dev/null || die '请先安装 Python 3。'
  managed_instances uninstall --name "$NAME" ${scope[@]+"${scope[@]}"} ${flags[@]+"${flags[@]}"}
}

# API 已將固定版本的腳本複製到私有操作目錄。路徑與服務名稱一律從已驗證實例推導。
service_operation_dir() {
  [[ $1 =~ ^[0-9a-f]{64}$ ]] || die '操作编号格式有误。'
  OP=$APP/service-operations/$1
  [[ -d $OP && ! -L $OP && ! -L $APP/service-operations && -O $OP && -f $OP/request && ! -L $OP/request ]] || die '未找到此实例的操作记录。'
}
service_state() {
  printf '%s\n' "$1" >"$OP/state.new" && mv -f -- "$OP/state.new" "$OP/state" || return 1
  printf '维护操作状态：%s\n' "$1" >&2
  case $1 in busy|failed|cancelled|completed) rm -f -- "$OP/worker" ;; esac
}
cmd_service_enqueue() {
  [[ $# == 1 && $SERVICE == systemd ]] || die '此部署不支持外部维护工作。'
  service_operation_dir "$1"
  [[ $SELF == "$OP/worker" ]] || die '必须从私有操作副本启动。'
  local runner=/usr/bin/systemd-run extra=() key
  if [[ $MODE == test ]]; then runner=$PREFIX/bin/systemd-run; extra+=("--setenv=TAP_CODE_PREFIX=$PREFIX"); fi
  [[ $MODE != user ]] || extra+=(--user)
  for key in HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR; do
    [[ -z ${!key:-} ]] || extra+=("--setenv=$key=${!key}")
  done
  local unit="$NAME-maint-${1:0:16}.service"
  printf '%s\n' "$unit" >"$OP/unit"
  exec "$runner" "${extra[@]}" --quiet --collect --property=Type=exec --property=UMask=0077 --unit="$unit" -- /bin/bash "$OP/worker" --name "$NAME" service-worker "$1"
}
cmd_service_worker() {
  [[ $# == 1 && $SERVICE == systemd ]] || die '维护工作参数有误。'
  umask 077
  service_operation_dir "$1"
  [[ $SELF == "$OP/worker" && ! -e $OP/state ]] || die '维护工作已提交。'
  # 系統部署鎖可能位於共用目錄。不能用 shell 重導向截斷既有路徑或跟隨連結。
  mkdir -p "$(dirname "$LOCK")"
  /usr/bin/python3 -I - "$LOCK" "$SELF" "$NAME" "$1" <<'PYLOCK' || { local status=$?; if [[ $status == 75 ]]; then service_state busy; else service_state failed; fi; return "$status"; }
import fcntl, os, stat, sys
lock, tool, name, key = sys.argv[1:]
fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
s = os.fstat(fd)
if not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or s.st_nlink != 1:
    sys.exit(1)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(75)
if fd != 9:
    os.dup2(fd, 9)
    os.close(fd)
os.set_inheritable(9, True)
os.execv('/bin/bash', ['bash', tool, '--name', name, 'service-locked-worker', key])
PYLOCK
}
cmd_service_locked_worker() {
  [[ $# == 1 && $SERVICE == systemd ]] || die '维护工作参数有误。'
  umask 077; service_operation_dir "$1"
  [[ $SELF == "$OP/worker" && ! -e $OP/state && /proc/self/fd/9 -ef $LOCK ]] && flock -n 9 || die '部署锁无效。'
  trap 'service_state failed' EXIT
  local key instance version action junk i
  { IFS= read -r key && IFS= read -r instance && IFS= read -r version && IFS= read -r action && ! IFS= read -r junk; } <"$OP/request" || die '操作记录无效。'
  [[ $key == "$1" && $instance == "$NAME" && -n $version && $version != */* && $version != . && $version != .. && $(readlink -f "$CURRENT") == "$RELEASES/$version" ]] || die '部署版本或实例已变化。'
  [[ $action == stop || $action == uninstall ]] || die '维护动作无效。'
  [[ -x $CURRENT/tap-code && -f $UNIT ]] || die '执行内核未安装。'
  exec 8>"$OP/live.lock"; flock -n 8 || die '无法登记维护工作。'
  service_state ready
  # HTTP 回應中斷或後端先退出：沒有交付記號就不執行，絕不靠逾時放行。
  for ((i=0;i<150;i++)); do [[ ! -e $OP/abort && ! -f $OP/release ]] || break; sleep 0.1; done
  if [[ -e $OP/abort || ! -f $OP/release ]]; then service_state cancelled; trap - EXIT; return 0; fi
  service_state running
  if [[ $action == stop ]]; then
    "${CTL[@]}" stop "$NAME.service"
  else
    # 子命令繼承已鎖住的 fd 9，不重入同一部署鎖。使用目前 release 的完整 A 卸載引擎。
    TAP_CODE_DEPLOY_LOCK_FD=9 LOCKED=1 /bin/bash "$CURRENT/tap-code" --name "$NAME" uninstall --yes --confirm-name "$NAME"
  fi
  service_state completed; trap - EXIT
}
cmd_service_result() {
  [[ $# == 1 ]] || die '请指定操作编号。'; service_operation_dir "$1"
  [[ -f $OP/state ]] || die '尚无操作结果。'; cat "$OP/state"
}

NAME_EXPLICIT=0
if [[ ${1:-} == --name ]]; then
  [[ $# -ge 2 && $2 =~ ^[a-z][a-z0-9-]*$ ]] || usage
  [[ ${3:-} != --name ]] || invalid '--name 只能指定一次。'
  NAME=$2
  NAME_EXPLICIT=1
  shift 2
fi
# 保留結尾（-manager、-retained、-frontend）只在新裝時拒絕（cmd_install）：已存在的這類實例仍要能
# 查看、更新與卸載。
[[ $NAME =~ ^[a-z][a-z0-9-]{0,63}$ ]] || usage
command=${1:-}
if [[ $command == --help || $command == -h ]]; then usage 0; fi
[[ -n $command ]] || usage
shift
if [[ $command == install && $# -eq 1 && ( $1 == --help || $1 == -h ) ]]; then usage 0; fi
if [[ $command == uninstall ]]; then
  cmd_uninstall "$@"
  exit $?
fi
# 沒有被明確處理的子程序錯誤不能被當成參數錯誤。卸載引擎已有固定的退出碼。
trap 'exit 1' ERR
if [[ -z ${HOME:-} ]]; then
  if [[ $OS == Linux && $EUID -eq 0 ]]; then
    HOME=$(getent passwd 0 | cut -d: -f6)
    export HOME
  fi
  [[ -n ${HOME:-} ]] || die '未设置 HOME，无法定位当前用户的部署。'
fi
ENV_FILE=''
setup
check_reserved_name "$command"

case $command in
  service-enqueue) cmd_service_enqueue "$@" ;;
  service-worker) cmd_service_worker "$@" ;;
  service-locked-worker) cmd_service_locked_worker "$@" ;;
  service-result) cmd_service_result "$@" ;;
  install) cmd_install "$@" ;;
  update) cmd_update "$@" ;;
  apply) cmd_apply "$@" ;;
  channel) cmd_channel "$@" ;;
  rollback) [[ $# -eq 0 || ( $# -eq 1 && $1 == --web ) ]] || usage; cmd_rollback "$@" ;;
  migrate-launch-agent) [[ $# -eq 0 ]] || usage; cmd_migrate_launch_agent ;;
  retire-app) cmd_retire_app "$@" ;;
  app-service) cmd_app_service "$@" ;;
  start) [[ $# -eq 0 ]] || usage; cmd_start ;;
  stop) [[ $# -eq 0 ]] || usage; cmd_stop ;;
  restart) [[ $# -eq 0 ]] || usage; cmd_restart ;;
  status) [[ $# -eq 0 ]] || usage; cmd_status ;;
  doctor) [[ $# -eq 0 ]] || usage; cmd_doctor ;;
  logs) [[ $# -eq 0 ]] || usage; check_installed; "${LOG[@]}" -fu "$NAME.service" ;;
  run) [[ $# -eq 0 ]] || usage; cmd_run ;;
  token)
    case ${1:-} in
      --help|-h) printf '%s\n' '用法：tap-code token create [--label NAME] | token list | token revoke ID'; exit 0;;
      create|list|revoke) ;;
      *) usage;;
    esac
    check_installed
    umask 077
    exec "$CURRENT/tap-code-server" --data-dir "$DATA" token "$@"
    ;;
  *) usage ;;
esac
exit 0
