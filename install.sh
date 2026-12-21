#!/usr/bin/env bash
# Linux 公開入口與 Mac 本機安裝副本共用下載驗證。
set -Eeuo pipefail
# 未由參數驗證處理的工具錯誤，一律是執行失敗。
trap 'exit 1' ERR
REPO=${TAP_CODE_REPO:-tapaixx/tap-code-releases}
die() { printf 'tap-code: %s\n' "$*" >&2; exit 1; }
invalid() { printf 'tap-code: %s\n' "$*" >&2; exit 2; }
usage() {
  cat <<'HELP'
用法：install.sh [--name NAME] [--preview | --dev] [--version VER] [--system] [--listen ADDR]
                  [--origin URL]… [--no-start] [--help]
默认安装 tap-code 正式版，以普通用户启动执行内核。默认监听 127.0.0.1:3001。
系统级安装需要 root 并明确指定 --system；Mac 使用客户端提供的本机安装副本。
--dev 安装私有仓库开发版（须通过 TAP_CODE_REPO 指定仓库，并配置 TAP_CODE_GITHUB_TOKEN 或登录 gh）。
--version 指定要安装的执行内核版本（例如 0.1、pre-0.1.3 或 dev-0.1.3），不查询发布列表。
--listen 接受 IP:PORT（IPv6 需加方括号）或 docker:NETWORK[:PORT]。--origin 可重复，不允许通配来源。
兼容选项：--adopt-existing、--with-core 无需再提供；--core-listen 是 --listen 的别名。
--app-listen 只接受 off；移除已有的第二个入口需要在终端确认。
HELP
}

validate_core_version() {
  local ver=$1
  if [[ $ver =~ ^(pre|dev)-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([1-9][0-9]*)$ ]]; then
    return 0
  fi
  if [[ $ver =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ && $ver != 0.0 ]]; then
    return 0
  fi
  return 1
}

channel=stable preview_set=0 dev_set=0 instance=tap-code scope=0 start=1 listen='' listen_flag='' app_off=0 help=0 no_app=0
name_set=0 version_set=0 target_version='' origins=()
while (($#)); do
  case $1 in
    --help|-h) help=1;;
    --preview) preview_set=1; channel=preview;;
    --dev) dev_set=1; channel=dev;;
    --system) scope=1;;
    --no-start) start=0;;
    --no-app) no_app=1;;
    --adopt-existing|--with-core) :;;
    --allow-all-origins|--workspace-url) invalid "$1 已停用；请用 --origin 明确指定反向代理来源。";;
    --name|--version|--listen|--core-listen|--app-listen|--origin)
      [[ $# -ge 2 && -n $2 && $2 != -* ]] || invalid "$1 需要参数。"
      case $1 in
        --name) (( !name_set )) || invalid '--name 只能指定一次。'; name_set=1; instance=$2;;
        --version) (( !version_set )) || invalid '--version 只能指定一次。'; version_set=1; target_version=$2;;
        --listen|--core-listen)
          [[ -z $listen_flag ]] || invalid '只能指定一个监听地址；旧版 --listen 曾指向服务管理器。'
          listen_flag=$1; listen=$2;;
        --origin) origins+=("$2");;
        --app-listen) [[ $2 == off ]] || invalid '不支持新增第二个入口，请改用 --listen。'; app_off=1;;
      esac
      shift;;
    *) invalid "不支持的参数：$1";;
  esac
  shift
done
(( !help )) || { usage; exit 0; }
(( !(preview_set && dev_set) )) || invalid '--preview 与 --dev 不能同时指定。'
if (( !preview_set && !dev_set )); then
  case ${TAP_CODE_CHANNEL:-} in
    preview) channel=preview;;
    dev) channel=dev;;
  esac
fi
[[ $instance =~ ^[a-z][a-z0-9-]{0,63}$ ]] || invalid '实例名称格式有误。'
[[ ! $instance =~ -(manager|retained|frontend)$ ]] || invalid '实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。'
[[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || invalid 'TAP_CODE_REPO 格式有误。'
if [[ -n $target_version ]]; then
  validate_core_version "$target_version" || invalid '版本号格式有误。请使用例如 0.1、pre-0.1.3 或 dev-0.1.3。'
  if [[ $target_version == dev-* ]]; then
    channel=dev
  elif [[ $target_version == pre-* && $channel != dev ]]; then
    channel=preview
  fi
fi
if [[ $channel == dev && $REPO == tapaixx/tap-code-releases ]]; then
  invalid '安装开发版须通过 TAP_CODE_REPO 指定私有仓库（所有者/仓库）。'
fi
case "$(uname -s):$(uname -m)" in
  Linux:x86_64|Linux:amd64)
    if (( EUID == 0 )); then
      (( scope )) || invalid '系统级安装需要明确指定 --system。建议以日常使用 CLI 的普通用户安装。'
    else
      (( !scope )) || invalid '--system 需要 root 权限。'
    fi
    platform=linux-x64; tools=(curl tar sha256sum systemctl python3);;
  Darwin:arm64)
    [[ ${0##*/} == install-local-service.sh ]] || die "请从 https://github.com/$REPO/releases 下载 macOS 客户端安装包（.dmg），再从客户端的“本机执行内核”安装。"
    tools_mac_perl=/usr/bin/perl
    (( EUID != 0 && !scope )) || invalid 'Mac 本机安装需要登录用户，不能使用 sudo 或 --system。'
    platform=macos-arm64; tools=(curl tar shasum launchctl osascript);;
  *) die '目前没有适用于此平台的安装包。';;
esac
for tool in "${tools[@]}"; do command -v "$tool" >/dev/null || die "请先安装 ${tool}。"; done
if [[ $platform == linux-x64 ]]; then
python3 -I - "$listen" ${origins[@]+"${origins[@]}"} <<'PY' || exit 2
import ipaddress, re, sys
from urllib.parse import urlsplit
addr, *origins = sys.argv[1:]
if addr:
    docker = re.fullmatch(r'docker:[A-Za-z0-9][A-Za-z0-9_.-]*(?::([0-9]{1,5}))?', addr)
    endpoint = re.fullmatch(r'(\[[0-9a-fA-F:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*):([0-9]{1,5})', addr)
    try:
        if docker:
            good = 1 <= int(docker[1] or 3001) <= 65535
        elif endpoint:
            host, port = endpoint.groups()
            ip = ipaddress.ip_address(host.strip('[]'))
            good = 1 <= int(port) <= 65535 and not ip.is_unspecified
        else:
            good = False
    except ValueError:
        good = False
    if not good:
        sys.exit('tap-code: 监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。')
for origin in origins:
    try:
        p = urlsplit(origin)
        good = (re.fullmatch(r'https?://(?:\[[0-9a-fA-F:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(?::[0-9]{1,5})?', origin)
                and p.hostname and (p.port is None or p.port > 0))
    except ValueError:
        good = False
    if not good:
        sys.exit('tap-code: --origin 需要明确的 HTTP 或 HTTPS 来源（不能包含路径或通配符）。')
PY
else
  # Mac 客戶端的本機助手原本不需要 Xcode 或 Python；這條入口先用 shell 檢查參數。
  if [[ -n $listen ]]; then
    [[ $listen =~ ^(\[[a-fA-F0-9:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*):([0-9]{1,5})$ &&
       $listen != 0.0.0.0:* && $listen != \[::\]:* ]] || invalid '监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。'
    port=${BASH_REMATCH[2]}
    "$tools_mac_perl" -MSocket=AF_INET,AF_INET6,inet_pton -e '
      my $h=$ARGV[0]; my $v=$h =~ s/^\[(.*)\]$/$1/ ? AF_INET6 : AF_INET;
      my $p=inet_pton($v,$h); exit(!defined($p) || $p !~ /[^\0]/);
    ' "${listen%:*}" || invalid '监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。'
    (( 10#$port >= 1 && 10#$port <= 65535 )) || invalid '监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。'
  fi
  for origin in ${origins[@]+"${origins[@]}"}; do
    [[ $origin =~ ^https?://(\[[a-fA-F0-9:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(:[0-9]{1,5})?$ ]] || invalid '来源格式有误。'
    if [[ $origin =~ :([0-9]{1,5})$ ]]; then
      (( 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535 )) || invalid '来源端口无效。'
    fi
  done
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
no_stable='尚未发布正式版。如需安装预览版，请加 --preview。'
rate_limited='GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。'
not_found='未能找到可安装的版本。'
private_auth_required="无法访问 ${REPO}：私有仓库需要登录。请在终端执行 gh auth login 后重试。"
private_token_denied="无法访问 ${REPO}：私有仓库访问被拒绝，请检查私有仓库名称与 GitHub 访问令牌权限。"

# 凭据隔离：公开仓（tapaixx/tap-code-releases）的正式版与预览版绝不发送 TAP_CODE_GITHUB_TOKEN。
auth_cfg=''
has_token=0
if [[ $channel == dev || $REPO != tapaixx/tap-code-releases ]]; then
  raw_token=${TAP_CODE_GITHUB_TOKEN:-}
  raw_token=${raw_token//$'\r'/}
  raw_token=${raw_token//$'\n'/}
  if [[ -n $raw_token ]]; then
    esc_token=${raw_token//\\/\\\\}
    esc_token=${esc_token//\"/\\\"}
    auth_cfg=$work/curl-auth.cfg
    (umask 077; printf 'header = "Authorization: Bearer %s"\n' "$esc_token" >"$auth_cfg")
    has_token=1
  fi
fi

header_value() {
  local file=$1 key=$2
  awk -v k="$key" '
    {
      sub(/\r$/, "", $0)
      pos = index($0, ":")
      if (pos > 0) {
        name = tolower(substr($0, 1, pos - 1))
        if (name == k) {
          val = substr($0, pos + 1)
          sub(/^[ \t]+/, "", val)
          sub(/[ \t]+$/, "", val)
          found = val
        }
      }
    }
    END { print found }
  ' "$file"
}

is_rate_limited_header() {
  local file=$1 rem
  rem=$(header_value "$file" 'x-ratelimit-remaining')
  [[ $rem == 0 ]]
}

# 匿名请求返回 401/404 时核对仓库端点，区分「私有仓库需要登录」与「公开仓库缺少该版本」。
check_anonymous_repo_access() {
  local repo_status=0
  repo_status=$(curl -sS -D "$work/repo_headers" -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com/repos/$REPO") || repo_status=0
  if [[ $repo_status == 403 ]] && is_rate_limited_header "$work/repo_headers"; then
    die "$rate_limited"
  fi
  if [[ $repo_status == 401 || $repo_status == 404 ]]; then
    die "$private_auth_required"
  fi
}

# 從 Release 清單（或單筆物件）挑出有本平台附件與 .sha256、且版本號最大（aa, bb, cc）的一版。
# 輸出兩行：第 1 行「tag version asset_name asset_api_url sha_api_url」（找不到時為空行）；第 2 行清單筆數。
pick_core_release_from_json() {
  local json_file=$1 mode=$2 plat=$3
  if [[ $platform == linux-x64 ]]; then
    python3 -I - "$json_file" "$mode" "$plat" <<'PY'
import json, re, sys

path, mode, plat = sys.argv[1:4]
with open(path, 'r', encoding='utf-8') as f:
    raw = json.load(f)
items = raw if isinstance(raw, list) else ([raw] if isinstance(raw, dict) else [])
best = None
for rel in items:
    if not isinstance(rel, dict) or rel.get('draft'):
        continue
    tag = str(rel.get('tag_name') or '')
    m_pre = re.fullmatch(r'core-(pre|dev)-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([1-9][0-9]*)', tag)
    m_st = re.fullmatch(r'core-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)', tag)
    if m_pre:
        if mode == 'stable':
            continue
        kind = m_pre.group(1)
        if mode == 'preview' and kind == 'dev':
            continue
        aa, bb, cc = int(m_pre.group(2)), int(m_pre.group(3)), int(m_pre.group(4))
        ver = f'{kind}-{aa}.{bb}.{cc}'
    elif m_st:
        aa, bb, cc = int(m_st.group(1)), int(m_st.group(2)), 0
        if aa == 0 and bb == 0:
            continue
        if mode == 'stable' and rel.get('prerelease'):
            continue
        ver = f'{aa}.{bb}'
    else:
        continue
    asset = f'tap-code-core-{ver}-{plat}.tar.gz'
    urls = {str(a.get('name') or ''): str(a.get('url') or '') for a in (rel.get('assets') or []) if isinstance(a, dict)}
    if asset not in urls or (asset + '.sha256') not in urls:
        continue
    key = (aa, bb, cc)
    if best is None or key > best[0]:
        best = (key, tag, ver, asset, urls[asset], urls[asset + '.sha256'])
if best is not None:
    print(f'{best[1]} {best[2]} {best[3]} {best[4]} {best[5]}')
else:
    print('')
print(len(items))
PY
  else
    osascript -l JavaScript - "$json_file" "$mode" "$plat" <<'JXA'
ObjC.import('Foundation');
function run(argv) {
  var path = argv[0], mode = argv[1], plat = argv[2];
  var ns = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null);
  var raw = JSON.parse(ObjC.unwrap(ns));
  var items = Array.isArray(raw) ? raw : (raw && typeof raw === 'object' ? [raw] : []);
  var best = null;
  var rePre = /^core-(pre|dev)-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([1-9][0-9]*)$/;
  var reSt = /^core-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/;
  for (var i = 0; i < items.length; i++) {
    var rel = items[i];
    if (!rel || rel.draft) continue;
    var tag = String(rel.tag_name || '');
    var mPre = rePre.exec(tag), mSt = reSt.exec(tag);
    var aa, bb, cc, ver;
    if (mPre) {
      if (mode === 'stable') continue;
      if (mode === 'preview' && mPre[1] === 'dev') continue;
      aa = parseInt(mPre[2], 10); bb = parseInt(mPre[3], 10); cc = parseInt(mPre[4], 10);
      ver = mPre[1] + '-' + aa + '.' + bb + '.' + cc;
    } else if (mSt) {
      aa = parseInt(mSt[1], 10); bb = parseInt(mSt[2], 10); cc = 0;
      if (aa === 0 && bb === 0) continue;
      if (mode === 'stable' && rel.prerelease) continue;
      ver = aa + '.' + bb;
    } else {
      continue;
    }
    var asset = 'tap-code-core-' + ver + '-' + plat + '.tar.gz';
    var assets = Array.isArray(rel.assets) ? rel.assets : [];
    var hasAsset = false, hasSha = false, assetUrl = '', shaUrl = '';
    for (var j = 0; j < assets.length; j++) {
      var n = assets[j] && assets[j].name;
      var u = (assets[j] && assets[j].url) ? String(assets[j].url) : '';
      if (n === asset) { hasAsset = true; assetUrl = u; }
      if (n === asset + '.sha256') { hasSha = true; shaUrl = u; }
    }
    if (!hasAsset || !hasSha) continue;
    var better = !best ||
      aa > best.aa ||
      (aa === best.aa && bb > best.bb) ||
      (aa === best.aa && bb === best.bb && cc > best.cc);
    if (better) best = { aa: aa, bb: bb, cc: cc, tag: tag, ver: ver, asset: asset, assetUrl: assetUrl, shaUrl: shaUrl };
  }
  return (best ? (best.tag + ' ' + best.ver + ' ' + best.asset + ' ' + best.assetUrl + ' ' + best.shaUrl) : '') + '\n' + items.length;
}
JXA
  fi
}

use_gh=0
if (( !has_token )) && [[ ${TAP_CODE_NO_GH:-0} != 1 ]] && command -v gh >/dev/null && gh auth status --hostname github.com >/dev/null 2>&1; then
  use_gh=1
fi

tag='' name='' resolved_version='' asset_api_url='' sha_api_url='' from_redirect=0

query_releases_api() {
  local mode=$1 page attempt status parsed line1 count best_tag='' best_ver='' best_name=''
  local err_text=''
  for page in 1 2 3; do
    if (( use_gh )); then
      local ok=0
      for attempt in 1 2 3; do
        if GH_PROMPT_DISABLED=1 gh api "repos/$REPO/releases?per_page=100&page=$page" >"$work/releases.json" 2>"$work/gh.err"; then
          ok=1
          break
        fi
        err_text=$(cat "$work/gh.err" 2>/dev/null || true)
        if [[ $err_text == *'HTTP 403'* && ( $err_text == *'rate limit'* || $err_text == *'API rate limit'* ) ]]; then
          die "$rate_limited"
        fi
        if [[ $err_text == *'HTTP 401'* || $err_text == *'HTTP 404'* ]]; then
          die "$private_auth_required"
        fi
      done
      (( ok )) || die "$not_found"
    else
      local ok=0
      for attempt in 1 2 3; do
        local curl_auth_args=()
        [[ -z $auth_cfg ]] || curl_auth_args=(-q -K "$auth_cfg")
        status=0
        status=$(curl -sS ${curl_auth_args[@]+"${curl_auth_args[@]}"} -D "$work/headers" -o "$work/releases.json" -w '%{http_code}' \
          -H 'Accept: application/vnd.github+json' \
          -H 'X-GitHub-Api-Version: 2022-11-28' \
          "https://api.github.com/repos/$REPO/releases?per_page=100&page=$page") || status=0
        if [[ $status == 403 ]] && is_rate_limited_header "$work/headers"; then
          die "$rate_limited"
        fi
        if [[ $status == 401 || $status == 404 ]]; then
          if (( has_token )); then die "$private_token_denied"; else die "$private_auth_required"; fi
        fi
        if [[ $status == 200 ]]; then
          ok=1
          break
        fi
      done
      (( ok )) || die "$not_found"
    fi
    parsed=$(pick_core_release_from_json "$work/releases.json" "$mode" "$platform") || die "$not_found"
    line1=$(printf '%s\n' "$parsed" | sed -n '1p')
    count=$(printf '%s\n' "$parsed" | sed -n '2p')
    if [[ -n $line1 ]]; then
      local best_asset_url='' best_sha_url=''
      read -r best_tag best_ver best_name best_asset_url best_sha_url <<<"$line1"
      tag=$best_tag
      resolved_version=$best_ver
      name=$best_name
      asset_api_url=$best_asset_url
      sha_api_url=$best_sha_url
      return 0
    fi
    if [[ ! $count =~ ^[0-9]+$ ]] || (( count < 100 )); then
      break
    fi
  done
  if [[ $mode == stable ]]; then
    die "$no_stable"
  fi
  die "$not_found"
}

resolve_stable_redirect() {
  local attempt status loc candidate
  for attempt in 1 2 3; do
    status=0
    status=$(curl -sS -I -D "$work/headers" -o /dev/null -w '%{http_code}' \
      "https://github.com/$REPO/releases/latest") || status=0
    if [[ $status == 403 ]] && is_rate_limited_header "$work/headers"; then
      die "$rate_limited"
    fi
    if [[ $status == 401 || $status == 404 ]]; then
      check_anonymous_repo_access
      die "$no_stable"
    fi
    if [[ $status == 301 || $status == 302 || $status == 303 || $status == 307 || $status == 308 ]]; then
      loc=$(header_value "$work/headers" 'location')
      if [[ $loc =~ /releases/tag/(core-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ ]]; then
        candidate=${BASH_REMATCH[1]}
        if [[ $candidate != core-0.0 ]]; then
          tag=$candidate
          resolved_version=${candidate#core-}
          name="tap-code-core-${resolved_version}-${platform}.tar.gz"
          from_redirect=1
          return 0
        fi
      fi
      die "$no_stable"
    fi
  done
  die "$not_found"
}

if [[ -n $target_version ]]; then
  tag="core-$target_version"
  resolved_version=$target_version
  name="tap-code-core-${target_version}-${platform}.tar.gz"
  if (( has_token && !use_gh )); then
    tag_status=0
    tag_status=$(curl -sS -q -K "$auth_cfg" -D "$work/headers" -o "$work/tag_release.json" -w '%{http_code}' \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "https://api.github.com/repos/$REPO/releases/tags/$tag") || tag_status=0
    if [[ $tag_status == 403 ]] && is_rate_limited_header "$work/headers"; then
      die "$rate_limited"
    fi
    if [[ $tag_status == 401 || $tag_status == 404 ]]; then
      die "$private_token_denied"
    fi
    [[ $tag_status == 200 ]] || die "$not_found"
    parsed=$(pick_core_release_from_json "$work/tag_release.json" "$channel" "$platform") || die "$not_found"
    line1=$(printf '%s\n' "$parsed" | sed -n '1p')
    [[ -n $line1 ]] || die "$not_found"
    read -r tag resolved_version name asset_api_url sha_api_url <<<"$line1"
  fi
elif [[ $channel == preview || $channel == dev ]]; then
  query_releases_api "$channel"
else
  if (( use_gh )); then
    gh_latest_ok=0
    for attempt in 1 2 3; do
      if GH_PROMPT_DISABLED=1 gh api "repos/$REPO/releases/latest" >"$work/latest.json" 2>"$work/gh.err"; then
        gh_latest_ok=1
        break
      fi
      gh_err=$(cat "$work/gh.err" 2>/dev/null || true)
      if [[ $gh_err == *'HTTP 404'* ]]; then
        die "$no_stable"
      fi
      if [[ $gh_err == *'HTTP 403'* && ( $gh_err == *'rate limit'* || $gh_err == *'API rate limit'* ) ]]; then
        die "$rate_limited"
      fi
    done
    if (( gh_latest_ok )); then
      parsed=$(pick_core_release_from_json "$work/latest.json" stable "$platform") || parsed=''
      line1=$(printf '%s\n' "$parsed" | sed -n '1p')
      if [[ -n $line1 ]]; then
        read -r tag resolved_version name asset_api_url sha_api_url <<<"$line1"
      fi
    fi
    if [[ -z $tag ]]; then
      query_releases_api stable
    fi
  elif (( has_token )); then
    query_releases_api stable
  else
    resolve_stable_redirect
  fi
fi

printf '==> 正在下载 Tap-Code %s 安装包（%s，版本 %s）\n' "$channel" "$REPO" "$resolved_version"
if (( use_gh )); then
  if ! GH_PROMPT_DISABLED=1 gh release download "$tag" --repo "$REPO" --dir "$work" \
    --pattern "$name" --pattern "$name.sha256"; then
    die 'GitHub CLI 未能下载安装包。'
  fi
elif (( has_token )) && [[ -n $asset_api_url && -n $sha_api_url ]]; then
  curl -q -K "$auth_cfg" -fL --retry 3 --progress-bar \
    -H 'Accept: application/octet-stream' -H 'X-GitHub-Api-Version: 2022-11-28' \
    -o "$work/$name" "$asset_api_url" || die '未能下载安装包。'
  curl -q -K "$auth_cfg" -fsSL --retry 3 \
    -H 'Accept: application/octet-stream' -H 'X-GitHub-Api-Version: 2022-11-28' \
    -o "$work/$name.sha256" "$sha_api_url" || die '未能下载校验文件。'
else
  url="https://github.com/$REPO/releases/download/$tag"
  dl_ok=1
  code=$(curl -fL --retry 3 --progress-bar -w '%{http_code}' -o "$work/$name" "$url/$name") || dl_ok=0
  if (( !dl_ok )); then
    if (( from_redirect )) && [[ $code == 404 ]]; then
      # 正式版轉址到的最新版本若意外缺本平台附件，依設計改查一次清單找有本平台附件的正式版。
      prev_tag=$tag
      query_releases_api stable
      if [[ $tag == "$prev_tag" ]]; then
        die '未能下载安装包。'
      fi
      url="https://github.com/$REPO/releases/download/$tag"
      curl -fL --retry 3 --progress-bar -o "$work/$name" "$url/$name" || die '未能下载安装包。'
    else
      if [[ $code == 401 || $code == 404 ]]; then
        check_anonymous_repo_access
      fi
      die '未能下载安装包。'
    fi
  fi
  curl -fsSL --retry 3 -o "$work/$name.sha256" "$url/$name.sha256" || die '未能下载校验文件。'
fi
expected=$(awk 'NR == 1 { print tolower($1) }' "$work/$name.sha256")
[[ $expected =~ ^[0-9a-f]{64}$ ]] || die '校验文件格式有误。'
if [[ $platform == macos-arm64 ]]; then actual=$(shasum -a 256 "$work/$name")
else actual=$(sha256sum "$work/$name"); fi
[[ ${actual%% *} == "$expected" ]] || die '安装包与校验文件不符，尚未更改本机。'
if [[ $platform == linux-x64 ]]; then
python3 -I - "$work/$name" <<'PY'
import sys, tarfile
try:
    with tarfile.open(sys.argv[1], 'r:gz') as archive:
        entries = {}
        for item in archive:
            name = item.name.rstrip('/')
            parts = name.split('/')
            if (parts[0] != 'tap-code' or any(p in ('', '.', '..') for p in parts)
                    or name in entries or not (item.isfile() or item.isdir())
                    or any(ord(c) < 32 for c in name)):
                raise ValueError()
            entries[name] = item
        if not all(entries['tap-code/'+name].isfile() for name in
                   ('tap-code', 'tap-code-server', 'release.json', 'app-web/index.html')):
            raise ValueError()
        if any(not entries['tap-code/'+name].mode & 0o111 for name in ('tap-code', 'tap-code-server')):
            raise ValueError()
        if not all(entries['tap-code/'+name].isdir() for name in ('plugins/default','themes/default')):
            raise ValueError()
except (OSError, tarfile.TarError, KeyError, ValueError):
    sys.exit('tap-code: 安装包结构有误，尚未更改本机。')
PY
else
  tar -tzf "$work/$name" >"$work/entries" || die '无法读取安装包。'
  LC_ALL=C awk '!/^tap-code(\/|$)/ || /(^|\/)\.{1,2}(\/|$)|\/\/|\\|[[:cntrl:]]/ || seen[$0]++ { exit 1 }' "$work/entries" || die '安装包路径有误。'
  tar -tvzf "$work/$name" | LC_ALL=C awk 'substr($0,1,1) !~ /^[-d]$/ { exit 1 }' || die '安装包包含不安全的文件类型。'
fi
tar -xzf "$work/$name" -C "$work" --no-same-owner --no-same-permissions || die '无法解开安装包。'
root=$work/tap-code
[[ -x $root/tap-code && -x $root/tap-code-server && -f $root/release.json && -f $root/app-web/index.html &&
   -d $root/plugins/default && -d $root/themes/default ]] || die '安装包缺少必需文件。'
# 頻道只在明示 --preview/--dev（或 --version pre-*/dev-*）時傳：新裝不帶時沿用安裝包自己的頻道（正式版），既有實例重跑也不會被提示切回正式版。
args=()
[[ $channel == stable ]] || args+=(--channel "$channel")
[[ -z $listen ]] || args+=(--listen "$listen")
for origin in ${origins[@]+"${origins[@]}"}; do args+=(--origin "$origin"); done
(( !app_off )) || args+=(--app-listen off)
(( start )) || args+=(--no-start)
(( !no_app )) || args+=(--no-app)
result=0
bash "$work/tap-code/tap-code" --name "$instance" install ${args[@]+"${args[@]}"} || result=$?
case $result in 0|2) exit "$result";; *) exit 1;; esac
