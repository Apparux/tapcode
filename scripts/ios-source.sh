#!/usr/bin/env bash
# 由公開發佈倉的 app-* Release 資訊產生並同步 AltStore／SideStore iOS 訂閱來源 JSON（只用 curl 與 python3 -I）。
#
# 正式版與預覽版分為兩個來源檔置於公開倉根目錄：
# - 正式版（channel=stable）：ios-source.json（只收錄非 draft、非 prerelease 的 app-aa.bb）
# - 預覽版（channel=preview）：ios-source-preview.json（只收錄非 draft 的 app-pre-aa.bb.cc）
# 兩條頻道共用同一個 bundleIdentifier（com.tap-code.ios），AltStore／SideStore 禁止同一來源重複 bundleIdentifier，
# 且永遠以 versions[0]（第一個相容版本）作為最新版推送更新，因此必須分檔。
#
# 用法：
#   scripts/ios-source.sh generate [選項]
#     產生來源 JSON 至 --out <PATH>（未給時輸出至標準輸出）。
#   scripts/ios-source.sh sync [選項] <TARGET_REPO>
#     驗證指定標籤的 IPA 可匿名下載與校驗碼相符，經 scripts/release-audit.sh 掃描無問題後，
#     先同步 assets/app-icon.png 並確認可匿名存取，最後以 Contents API CAS 寫入公開倉根目錄來源檔。
#
# 共同選項：
#   --channel <stable|preview>  目標頻道（預設 stable）
#   --repo <owner/repo>         目標公開倉（預設取腳本唯一常數 DEFAULT_PUBLIC_REPO）
#   --branch <BRANCH>           公開倉預設分支名稱，供組合 iconURL（generate 預設 main；sync 自動讀取目標倉 default_branch）
#   --ios-dir <DIR>             iOS 專案目錄，讀取 bundleIdentifier、minOSVersion、entitlements 與 privacy（預設 app/ios）
#   --icon-src <PATH>           圖示 PNG 來源路徑（預設 <ios-dir>/Runner/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png）
#   --releases-file <PATH>      改讀本機 JSON 檔案作為 Release 清單（測試用，不呼叫 GitHub Releases API）
#   --verify-tag <TAG>          必含且完整匿名下載校驗 SHA-256 與大小之目標標籤（sync 必填）
#   --verify-downloads          對全部候選版本做純匿名可下載驗證，失效歷史版本自動略過（sync 預設啟用）
#   --audit                     以 scripts/release-audit.sh 檢查輸出（sync 預設啟用）
#   --limit <N>                 最多收錄版本數（預設 20）
#   --out <PATH>                generate 輸出檔案路徑（預設標準輸出）
#   --remote-path <PATH>        sync 覆寫公開倉目標路徑（預設依頻道為 ios-source.json 或 ios-source-preview.json）
#   --max-attempts <N>          Contents API 遇 409/422 重試次數上限（預設 5）
#
# 環境變數：
#   GH_TOKEN                    sync 必填；generate 讀線上 API 時選填（避免匿名限流；匿名下載驗證一律不送憑據）
#   TAP_CODE_TARGET_REPO        未傳 --repo 時覆寫預設公開倉
#   GITHUB_API_URL              預設 https://api.github.com（測試可換成假伺服器）
#   GITHUB_WEB_URL              預設 https://github.com（測試可換成假伺服器）
#   GITHUB_RAW_URL              預設 https://raw.githubusercontent.com（測試可換成假伺服器）
#   TAP_CODE_HTTP_RETRIES       預設 3
#   TAP_CODE_RETRY_DELAY        預設 1（秒）
#   RELEASE_AUDIT_EXTRA_DENY    可選，原樣交給 scripts/release-audit.sh
#
# 退出碼：0 成功；1 驗證、審計或 GitHub 操作失敗；2 參數或輸入有誤。
set -euo pipefail

# 公開發佈倉名稱唯一預設定義；改名公開倉時同步調整此處與工作流 TARGET_REPO 即可。
DEFAULT_PUBLIC_REPO='tapaixx/Tap-Code'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

usage() {
  cat >&2 <<'EOF'
usage:
  scripts/ios-source.sh generate [--channel stable|preview] [--repo OWNER/REPO] [--branch BRANCH]
                                 [--ios-dir DIR] [--icon-src FILE] [--releases-file FILE]
                                 [--verify-tag TAG] [--verify-downloads] [--audit] [--limit N] [--out FILE]
  scripts/ios-source.sh sync     --channel stable|preview --verify-tag TAG [OPTIONS] [TARGET_REPO]
EOF
  exit 2
}

fail() {
  echo "ios-source: $*" >&2
  exit 1
}

bad_input() {
  echo "ios-source: $*" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
CMD=$1
shift
case $CMD in
  generate | sync) ;;
  *) usage ;;
esac

CHANNEL='stable'
REPO=${TAP_CODE_TARGET_REPO:-$DEFAULT_PUBLIC_REPO}
BRANCH=''
IOS_DIR="$REPO_ROOT/app/ios"
ICON_SRC=''
RELEASES_FILE=''
VERIFY_TAG=''
VERIFY_DOWNLOADS=0
DO_AUDIT=0
LIMIT=20
OUT_PATH=''
REMOTE_PATH=''
MAX_ATTEMPTS=5
POSITIONAL=()

while [[ $# -gt 0 ]]; do
  case $1 in
    --channel)
      [[ $# -ge 2 ]] || bad_input "--channel requires stable or preview"
      CHANNEL=$2
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || bad_input "--repo requires owner/repo"
      REPO=$2
      shift 2
      ;;
    --branch)
      [[ $# -ge 2 ]] || bad_input "--branch requires a branch name"
      BRANCH=$2
      shift 2
      ;;
    --ios-dir)
      [[ $# -ge 2 ]] || bad_input "--ios-dir requires a directory path"
      IOS_DIR=$2
      shift 2
      ;;
    --icon-src)
      [[ $# -ge 2 ]] || bad_input "--icon-src requires a file path"
      ICON_SRC=$2
      shift 2
      ;;
    --releases-file)
      [[ $# -ge 2 ]] || bad_input "--releases-file requires a file path"
      RELEASES_FILE=$2
      shift 2
      ;;
    --verify-tag)
      [[ $# -ge 2 ]] || bad_input "--verify-tag requires a release tag"
      VERIFY_TAG=$2
      shift 2
      ;;
    --verify-downloads)
      VERIFY_DOWNLOADS=1
      shift
      ;;
    --audit)
      DO_AUDIT=1
      shift
      ;;
    --limit)
      [[ $# -ge 2 ]] || bad_input "--limit requires a positive integer"
      LIMIT=$2
      shift 2
      ;;
    --out)
      [[ $# -ge 2 ]] || bad_input "--out requires a file path"
      OUT_PATH=$2
      shift 2
      ;;
    --remote-path)
      [[ $# -ge 2 ]] || bad_input "--remote-path requires a path"
      REMOTE_PATH=$2
      shift 2
      ;;
    --max-attempts)
      [[ $# -ge 2 ]] || bad_input "--max-attempts requires a positive integer"
      MAX_ATTEMPTS=$2
      shift 2
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do POSITIONAL+=("$1"); shift; done
      ;;
    -*)
      bad_input "unknown option: $1"
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

case $CHANNEL in
  stable | preview) ;;
  *) bad_input "invalid --channel: $CHANNEL (expected stable or preview)" ;;
esac

if [[ $CMD == sync ]]; then
  if [[ ${#POSITIONAL[@]} -eq 1 ]]; then
    REPO=${POSITIONAL[0]}
  elif [[ ${#POSITIONAL[@]} -gt 1 ]]; then
    usage
  fi
  [[ -n $VERIFY_TAG ]] || bad_input "sync requires --verify-tag"
  VERIFY_DOWNLOADS=1
  DO_AUDIT=1
else
  [[ ${#POSITIONAL[@]} -eq 0 ]] || usage
fi

[[ $REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad_input "invalid repo: $REPO"
[[ $LIMIT =~ ^[1-9][0-9]*$ ]] || bad_input "invalid --limit: $LIMIT"
[[ $MAX_ATTEMPTS =~ ^[1-9][0-9]*$ ]] || bad_input "invalid --max-attempts: $MAX_ATTEMPTS"

if [[ -z $REMOTE_PATH ]]; then
  if [[ $CHANNEL == stable ]]; then
    REMOTE_PATH='ios-source.json'
  else
    REMOTE_PATH='ios-source-preview.json'
  fi
fi

if [[ -z $ICON_SRC ]]; then
  ICON_SRC="$IOS_DIR/Runner/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
fi
[[ -d $IOS_DIR ]] || bad_input "missing --ios-dir: $IOS_DIR"
[[ -f $ICON_SRC && -s $ICON_SRC ]] || bad_input "missing or empty icon file: $ICON_SRC"

API=${GITHUB_API_URL:-https://api.github.com}
WEB=${GITHUB_WEB_URL:-https://github.com}
RAW=${GITHUB_RAW_URL:-https://raw.githubusercontent.com}
HTTP_RETRIES=${TAP_CODE_HTTP_RETRIES:-3}
RETRY_DELAY=${TAP_CODE_RETRY_DELAY:-1}
[[ $HTTP_RETRIES =~ ^[1-9][0-9]*$ ]] || bad_input "invalid TAP_CODE_HTTP_RETRIES: $HTTP_RETRIES"
[[ $RETRY_DELAY =~ ^[0-9]+$ ]] || bad_input "invalid TAP_CODE_RETRY_DELAY: $RETRY_DELAY"

command -v curl >/dev/null 2>&1 || fail "curl is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"

TMP_BASE=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
WORK=$(mktemp -d "${TMP_BASE%/}/ios-source.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

AUTH_CFG=''
if [[ -n ${GH_TOKEN:-} ]]; then
  [[ $GH_TOKEN =~ ^[A-Za-z0-9_.-]+$ ]] || bad_input "GH_TOKEN has unexpected characters"
  AUTH_CFG="$WORK/curl-auth.cfg"
  (
    umask 077
    printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" >"$AUTH_CFG"
    chmod 600 "$AUTH_CFG"
  )
  unset GH_TOKEN
elif [[ $CMD == sync ]]; then
  bad_input "GH_TOKEN is required for sync"
fi

RESPONSE="$WORK/response"
HEADERS="$WORK/headers"
STATUS=0

is_transient_status() {
  local code=$1
  [[ $code == 0 || $code == 000 || ($code =~ ^[0-9]+$ && $code -ge 500) ]]
}

retry_sleep() {
  [[ $RETRY_DELAY == 0 ]] || sleep "$RETRY_DELAY"
}

# 存取 GitHub REST API（有 AUTH_CFG 時經 -K 帶憑據，無時匿名存取）。
api() {
  local method=$1 path=$2 payload=${3:-} attempt=1
  local url
  if [[ $path == http://* || $path == https://* ]]; then
    url=$path
  else
    url="${API%/}$path"
  fi
  local args=(-q -sS --connect-timeout 15 --max-time 60 -D "$HEADERS" -o "$RESPONSE" -w '%{http_code}' -X "$method"
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  [[ -z $AUTH_CFG ]] || args+=(-K "$AUTH_CFG")
  [[ -z $payload ]] || args+=(-H 'Content-Type: application/json' --data-binary "@$payload")
  while (( attempt <= HTTP_RETRIES )); do
    rm -f "$RESPONSE" "$HEADERS"
    STATUS=$(curl "${args[@]}" "$url") || STATUS=0
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "ios-source: transient API error ($STATUS) on $method $url (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    retry_sleep
    attempt=$((attempt + 1))
  done
}

# 純匿名下載：絕不帶 Authorization 標頭，並以 -L 跟隨 GitHub 302 轉址至物件儲存。
download_anonymous() {
  local url=$1 dest=$2 attempt=1
  while (( attempt <= HTTP_RETRIES )); do
    rm -f "$dest"
    STATUS=$(curl -q -sS --connect-timeout 15 --max-time 300 -L -o "$dest" -w '%{http_code}' "$url") || STATUS=0
    if [[ $STATUS == 200 && -s $dest ]]; then
      return 0
    fi
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "ios-source: transient anonymous download error ($STATUS) on $url (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    retry_sleep
    attempt=$((attempt + 1))
  done
}

# 純匿名可存取性探測：以 HEAD -L 驗證跟隨轉址後為 HTTP 200；不支援 HEAD（405/501）時改以 1-byte Range GET 驗證。
probe_anonymous() {
  local url=$1 attempt=1
  while (( attempt <= HTTP_RETRIES )); do
    STATUS=$(curl -q -sS --connect-timeout 15 --max-time 30 -L -I -o /dev/null -w '%{http_code}' "$url") || STATUS=0
    if [[ $STATUS == 200 ]]; then
      return 0
    fi
    if [[ $STATUS == 405 || $STATUS == 501 ]]; then
      STATUS=$(curl -q -sS --connect-timeout 15 --max-time 30 -L -r 0-0 -o /dev/null -w '%{http_code}' "$url") || STATUS=0
      if [[ $STATUS == 200 || $STATUS == 206 ]]; then
        STATUS=200
        return 0
      fi
    fi
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "ios-source: transient anonymous probe error ($STATUS) on $url (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    retry_sleep
    attempt=$((attempt + 1))
  done
}

# 分頁拉取目標倉的 Release 清單並存成單一 JSON 陣列檔。
fetch_releases_json() {
  local dest=$1
  local next_url="${API%/}/repos/$REPO/releases?per_page=100"
  local page_dir="$WORK/pages"
  mkdir -p "$page_dir"
  local page_idx=0
  while [[ -n $next_url ]]; do
    page_idx=$((page_idx + 1))
    api GET "$next_url"
    [[ $STATUS == 200 ]] || fail "cannot list releases on $REPO ($STATUS)"
    cp "$RESPONSE" "$page_dir/$(printf '%04d.json' "$page_idx")"
    # 依標準 GitHub Link 標頭取得 rel="next" 網址；沒有時停止分頁。
    next_url=$(python3 -I - "$HEADERS" <<'PY'
import re, sys
with open(sys.argv[1], 'r', encoding='utf-8', errors='replace') as f:
    for line in f:
        if line.lower().startswith('link:'):
            m = re.search(r'<([^>]+)>\s*;\s*rel="next"', line)
            if m:
                print(m.group(1))
                sys.exit(0)
PY
    )
    if (( page_idx >= 50 )); then
      break
    fi
  done
  python3 -I - "$page_dir" "$dest" <<'PY'
import glob, json, os, sys
page_dir, dest = sys.argv[1], sys.argv[2]
merged = []
for path in sorted(glob.glob(os.path.join(page_dir, '*.json'))):
    with open(path, 'r', encoding='utf-8') as f:
        data = json.load(f)
    if not isinstance(data, list):
        raise SystemExit(f'ios-source: unexpected releases payload in {path}')
    merged.extend(data)
with open(dest, 'w', encoding='utf-8') as f:
    json.dump(merged, f, ensure_ascii=False)
PY
}

# 決定目標倉預設分支名稱。
if [[ -z $BRANCH ]]; then
  if [[ $CMD == sync ]]; then
    api GET "/repos/$REPO"
    [[ $STATUS == 200 ]] || fail "cannot read target repository $REPO ($STATUS)"
    BRANCH=$(python3 -I - "$RESPONSE" <<'PY'
import json, sys
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    data = json.load(f)
print(data.get('default_branch') or 'main')
PY
    )
  else
    BRANCH='main'
  fi
fi

# 準備 Release 清單檔。
RELEASES_JSON="$WORK/releases.json"
if [[ -n $RELEASES_FILE ]]; then
  [[ -f $RELEASES_FILE ]] || bad_input "missing --releases-file: $RELEASES_FILE"
  cp "$RELEASES_FILE" "$RELEASES_JSON"
else
  fetch_releases_json "$RELEASES_JSON"
fi

# 由 Python 解析 app/ios 中繼資料與篩選候選版本，輸出候選清單供下載驗證使用。
CANDIDATES_JSON="$WORK/candidates.json"
META_JSON="$WORK/ios-meta.json"
python3 -I - "$IOS_DIR" "$RELEASES_JSON" "$CHANNEL" "$REPO" "$WEB" "$RAW" "$BRANCH" "$LIMIT" "$VERIFY_TAG" "$META_JSON" "$CANDIDATES_JSON" <<'PY'
import json
import os
import plistlib
import re
import sys

(
    ios_dir,
    releases_path,
    channel,
    repo,
    web_base,
    raw_base,
    branch,
    limit_str,
    verify_tag,
    meta_out,
    cands_out,
) = sys.argv[1:12]
limit = int(limit_str)
web_base = web_base.rstrip('/')
raw_base = raw_base.rstrip('/')

def die(msg, code=1):
    sys.stderr.write(f'ios-source: {msg}\n')
    sys.exit(code)

# 1. 從 app/ios 讀取 bundleIdentifier、minOSVersion、entitlements 與 privacy，不另外寫死。
pbx_path = os.path.join(ios_dir, 'Runner.xcodeproj', 'project.pbxproj')
plist_path = os.path.join(ios_dir, 'Runner', 'Info.plist')
if not os.path.isfile(pbx_path):
    die(f'missing {pbx_path}', 2)
if not os.path.isfile(plist_path):
    die(f'missing {plist_path}', 2)

with open(pbx_path, 'r', encoding='utf-8') as f:
    pbx_text = f.read()

def strip_pbx_val(raw):
    val = raw.strip()
    if len(val) >= 2 and val[0] == '"' and val[-1] == '"':
        val = val[1:-1]
    return val.strip()

bundle_ids = set()
for m in re.finditer(r'^\s*PRODUCT_BUNDLE_IDENTIFIER\s*=\s*([^;]+);', pbx_text, re.MULTILINE):
    val = strip_pbx_val(m.group(1))
    if not val or val.endswith('.RunnerTests') or val.endswith('Tests'):
        continue
    bundle_ids.add(val)

if len(bundle_ids) != 1:
    die(f'expected exactly 1 Runner PRODUCT_BUNDLE_IDENTIFIER in {pbx_path}, found {sorted(bundle_ids)}')
bundle_id = next(iter(bundle_ids))

min_os_vals = set()
for m in re.finditer(r'^\s*IPHONEOS_DEPLOYMENT_TARGET\s*=\s*([^;]+);', pbx_text, re.MULTILINE):
    val = strip_pbx_val(m.group(1))
    if val:
        min_os_vals.add(val)

if not min_os_vals:
    die(f'IPHONEOS_DEPLOYMENT_TARGET not found in {pbx_path}')
if len(min_os_vals) != 1:
    die(f'inconsistent IPHONEOS_DEPLOYMENT_TARGET values in {pbx_path}: {sorted(min_os_vals)}')
min_os_version = next(iter(min_os_vals))

# 若有設定 CODE_SIGN_ENTITLEMENTS，解析該 plist 的全部權限鍵；未設定則為空陣列。
# 排除 AltStore 官方說明不須列出的固定系統權限。
IGNORED_ENTITLEMENTS = {
    'application-identifier',
    'com.apple.developer.team-identifier',
}
entitlements_set = set()
ent_paths = set()
for m in re.finditer(r'^\s*CODE_SIGN_ENTITLEMENTS\s*=\s*([^;]+);', pbx_text, re.MULTILINE):
    val = strip_pbx_val(m.group(1))
    if val:
        ent_paths.add(val)
for rel_ent in sorted(ent_paths):
    full_ent = os.path.join(ios_dir, rel_ent)
    if not os.path.isfile(full_ent):
        die(f'CODE_SIGN_ENTITLEMENTS file not found: {full_ent}')
    with open(full_ent, 'rb') as ef:
        ent_data = plistlib.load(ef)
    if isinstance(ent_data, dict):
        for k, v in ent_data.items():
            if k in IGNORED_ENTITLEMENTS:
                continue
            if k == 'get-task-allow' and v is False:
                continue
            entitlements_set.add(str(k))

with open(plist_path, 'rb') as pf:
    info_plist = plistlib.load(pf)

app_name = str(info_plist.get('CFBundleDisplayName') or info_plist.get('CFBundleName') or '').strip()
if not app_name:
    die(f'CFBundleDisplayName / CFBundleName missing in {plist_path}')

privacy = {}
for k in sorted(info_plist.keys()):
    if isinstance(k, str) and k.endswith('UsageDescription'):
        val = str(info_plist[k]).strip()
        if val:
            privacy[k] = val

meta = {
    'appName': app_name,
    'bundleIdentifier': bundle_id,
    'minOSVersion': min_os_version,
    'entitlements': sorted(entitlements_set),
    'privacy': privacy,
    'iconURL': f'{raw_base}/{repo}/{branch}/assets/app-icon.png',
    'website': f'{web_base}/{repo}',
}
with open(meta_out, 'w', encoding='utf-8') as f:
    json.dump(meta, f, ensure_ascii=False, indent=2)

# 2. 解析公開倉 app-* Release。
STABLE_TAG_RE = re.compile(r'^app-([0-9]+)\.([0-9]+)$')
PREVIEW_TAG_RE = re.compile(r'^app-pre-([0-9]+)\.([0-9]+)\.([0-9]+)$')
BUILD_LABEL_RE = re.compile(r'\(build\s+([0-9]+)\)')

def parse_app_tag(tag):
    if not isinstance(tag, str):
        return None
    m = STABLE_TAG_RE.match(tag)
    if m:
        major, minor = int(m.group(1)), int(m.group(2))
        if major == 0 and minor == 0:
            return None
        ext_ver = f'{major}.{minor}'
        cf_ver = f'{major}.{minor}.0'
        return {
            'channel': 'stable',
            'externalVersion': ext_ver,
            'cfVersion': cf_ver,
            'sortTuple': (major, minor, 0),
        }
    m = PREVIEW_TAG_RE.match(tag)
    if m:
        a, b, c = int(m.group(1)), int(m.group(2)), int(m.group(3))
        ext_ver = f'pre-{a}.{b}.{c}'
        cf_ver = f'{a}.{b}.{c}'
        return {
            'channel': 'preview',
            'externalVersion': ext_ver,
            'cfVersion': cf_ver,
            'sortTuple': (a, b, c),
        }
    return None

def extract_zh_notes(body, ch):
    text = (body or '').replace('\r\n', '\n').replace('\r', '\n')
    # 優先擷取公開倉雙語說明中的簡體中文段落（### 更新日志 / ### 更新记录）。
    sec_match = re.search(r'^###\s*(?:更新日志|更新记录)\s*$', text, re.MULTILINE)
    if sec_match:
        rest = text[sec_match.end():]
        next_sec = re.search(r'^###\s+', rest, re.MULTILINE)
        section = rest[:next_sec.start()] if next_sec else rest
        lines = []
        for raw_line in section.splitlines():
            s = raw_line.strip()
            if not s or s.startswith('## '):
                continue
            lines.append(s)
        if lines:
            return '\n'.join(lines)

    # 若輸入直接含 Release-Note-zh 標記（例如測試資料或原始提交說明），依序擷取。
    zh_trailers = []
    for raw_line in text.splitlines():
        m = re.match(r'^\s*Release-Note-zh\s*:\s*(.+?)\s*$', raw_line, re.IGNORECASE)
        if m:
            zh_trailers.append(f'- {m.group(1).strip()}')
    if zh_trailers:
        return '\n'.join(zh_trailers)

    # 退回英文 Changelog（若有）或預設簡體中文說明。
    en_match = re.search(r'^###\s*Changelog\s*$', text, re.MULTILINE)
    if en_match:
        rest = text[en_match.end():]
        next_sec = re.search(r'^###\s+', rest, re.MULTILINE)
        section = rest[:next_sec.start()] if next_sec else rest
        lines = [ln.strip() for ln in section.splitlines() if ln.strip() and not ln.strip().startswith('## ')]
        if lines:
            return '\n'.join(lines)

    return 'Tap Code 正式版更新。' if ch == 'stable' else 'Tap Code 预览版更新。'

with open(releases_path, 'r', encoding='utf-8') as f:
    releases = json.load(f)
if not isinstance(releases, list):
    die('releases input must be a JSON array', 2)

candidates = []
verify_found = False
for rel in releases:
    if not isinstance(rel, dict):
        continue
    tag = rel.get('tag_name') or ''
    if verify_tag and tag == verify_tag:
        verify_found = True
        if rel.get('draft'):
            die(f'release {verify_tag} is still a draft')
        if channel == 'stable' and rel.get('prerelease'):
            die(f'release {verify_tag} is marked prerelease, cannot publish to stable channel')
    if rel.get('draft'):
        continue
    parsed = parse_app_tag(tag)
    if not parsed or parsed['channel'] != channel:
        continue
    if channel == 'stable' and rel.get('prerelease'):
        continue

    ext_ver = parsed['externalVersion']
    ipa_name = f'Tap-Code-{ext_ver}-ios-unsigned.ipa'
    sha_name = f'{ipa_name}.sha256'
    meta_name = f'Tap-Code-{ext_ver}-release.json'
    assets = rel.get('assets') or []
    assets_by_name = {a.get('name'): a for a in assets if isinstance(a, dict) and a.get('name')}
    ipa_asset = assets_by_name.get(ipa_name)
    if not ipa_asset:
        if verify_tag and tag == verify_tag:
            die(f'release {verify_tag} is missing required asset {ipa_name}')
        continue

    sha_asset = assets_by_name.get(sha_name)
    if verify_tag and tag == verify_tag and not sha_asset:
        die(f'release {verify_tag} is missing required asset {sha_name}')

    size_val = ipa_asset.get('size')
    if not isinstance(size_val, int) or size_val <= 0:
        if verify_tag and tag == verify_tag:
            die(f'release {verify_tag} has invalid size for {ipa_name}: {size_val}')
        continue

    label = str(ipa_asset.get('label') or '')
    build_num = ''
    bm = BUILD_LABEL_RE.search(label)
    if bm:
        build_num = bm.group(1)

    date_str = str(rel.get('published_at') or rel.get('created_at') or '').strip()
    if not date_str:
        if verify_tag and tag == verify_tag:
            die(f'release {verify_tag} is missing published_at/created_at')
        continue

    dl_base = f'{web_base}/{repo}/releases/download/{tag}'
    candidates.append({
        'tag': tag,
        'externalVersion': ext_ver,
        'version': parsed['cfVersion'],
        'buildVersion': build_num,
        'sortTuple': list(parsed['sortTuple']),
        'date': date_str,
        'localizedDescription': extract_zh_notes(rel.get('body') or '', channel),
        'ipaName': ipa_name,
        'downloadURL': f'{dl_base}/{ipa_name}',
        'shaURL': f'{dl_base}/{sha_name}' if sha_asset else '',
        'releaseMetaURL': f'{dl_base}/{meta_name}' if meta_name in assets_by_name else '',
        'size': size_val,
        'sha256': str(ipa_asset.get('sha256') or '').strip().lower(),
    })

if verify_tag and not verify_found:
    die(f'release {verify_tag} not found on {repo}')

# 依版本號由新到舊排序（AltStore/SideStore 只以 versions[0] 判斷最新版本）。
candidates.sort(key=lambda c: (tuple(c['sortTuple']), int(c['buildVersion']) if c['buildVersion'].isdigit() else 0, c['date']), reverse=True)

with open(cands_out, 'w', encoding='utf-8') as f:
    json.dump(candidates, f, ensure_ascii=False, indent=2)
PY

# 3. 逐項驗證下載連結（若啟用 --verify-downloads 或指定 --verify-tag）並補齊 buildVersion／sha256。
VERIFIED_JSON="$WORK/verified-versions.json"
VDIR="$WORK/verify"
mkdir -p "$VDIR"

# 使用非空白字元 \x1f 作為欄位分隔，避免 bash read 合併連續 Tab 導致空欄位錯位。
python3 -I - "$CANDIDATES_JSON" >"$WORK/candidates.usv" <<'PY'
import json, sys
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    cands = json.load(f)
for idx, c in enumerate(cands):
    fields = [
        str(idx),
        c['tag'],
        c['ipaName'],
        c['downloadURL'],
        c['shaURL'],
        c['releaseMetaURL'],
        c['buildVersion'],
        str(c['size']),
    ]
    print('\x1f'.join(fields))
PY

RESULTS_FILE="$WORK/verify-results.jsonl"
: >"$RESULTS_FILE"
KEEP_COUNT=0
VERIFY_TAG_OK=0

while IFS=$'\x1f' read -r idx tag ipa_name dl_url sha_url meta_url build_ver expected_size; do
  [[ -n $tag ]] || continue
  is_target=0
  if [[ -n $VERIFY_TAG && $tag == "$VERIFY_TAG" ]]; then
    is_target=1
  fi
  if (( KEEP_COUNT >= LIMIT && is_target == 0 )); then
    continue
  fi

  actual_sha=''
  actual_size=$expected_size
  resolved_build=$build_ver

  # 若附件 label 沒有 build 號，嘗試匿名讀取同 Release 的 Tap-Code-<ver>-release.json 補齊。
  if [[ -z $resolved_build && -n $meta_url ]]; then
    meta_file="$VDIR/meta-$idx.json"
    download_anonymous "$meta_url" "$meta_file"
    if [[ $STATUS == 200 && -s $meta_file ]]; then
      resolved_build=$(python3 -I - "$meta_file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], 'r', encoding='utf-8') as f:
        d = json.load(f)
    b = str(d.get('build') or '').strip()
    if b.isdigit():
        print(b)
except Exception:
    pass
PY
      )
    fi
  fi

  if [[ -z $resolved_build ]]; then
    if (( is_target )); then
      fail "cannot determine buildVersion for target release $tag"
    fi
    echo "ios-source: skipping $tag (missing buildVersion)" >&2
    continue
  fi

  if (( is_target )); then
    # 目標標籤必做完整匿名下載＋SHA-256 與檔案大小核對。
    [[ -n $sha_url ]] || fail "missing .sha256 URL for target release $tag"
    ipa_file="$VDIR/$ipa_name"
    sha_file="$VDIR/$ipa_name.sha256"
    download_anonymous "$dl_url" "$ipa_file"
    [[ $STATUS == 200 && -s $ipa_file ]] || fail "cannot anonymously download $dl_url (HTTP $STATUS)"
    download_anonymous "$sha_url" "$sha_file"
    [[ $STATUS == 200 && -s $sha_file ]] || fail "cannot anonymously download $sha_url (HTTP $STATUS)"

    check_out=$(python3 -I - "$ipa_file" "$sha_file" "$expected_size" <<'PY'
import hashlib, os, re, sys
ipa_file, sha_file, exp_size_str = sys.argv[1:4]
exp_size = int(exp_size_str)
actual_size = os.path.getsize(ipa_file)
if actual_size != exp_size:
    sys.stderr.write(f'ios-source: downloaded size mismatch ({actual_size} != {exp_size})\n')
    sys.exit(1)
with open(sha_file, 'r', encoding='utf-8', errors='replace') as f:
    first = f.readline().strip()
m = re.match(r'^([0-9a-fA-F]{64})(?:\s+|$)', first)
if not m:
    sys.stderr.write(f'ios-source: invalid sha256 file format: {first!r}\n')
    sys.exit(1)
expected_hash = m.group(1).lower()
h = hashlib.sha256()
with open(ipa_file, 'rb') as f:
    while True:
        chunk = f.read(1024 * 1024)
        if not chunk:
            break
        h.update(chunk)
actual_hash = h.hexdigest().lower()
if actual_hash != expected_hash:
    sys.stderr.write(f'ios-source: sha256 mismatch ({actual_hash} != {expected_hash})\n')
    sys.exit(1)
print(f'{actual_hash}\t{actual_size}')
PY
    ) || fail "integrity check failed for $tag ($ipa_name)"
    actual_sha=${check_out%%$'\t'*}
    actual_size=${check_out#*$'\t'}
    rm -f "$ipa_file" "$sha_file"
    VERIFY_TAG_OK=1
  elif (( VERIFY_DOWNLOADS )); then
    # 歷史版本做純匿名可存取探測，失效連結（404 等）自動略過不收錄。
    probe_anonymous "$dl_url"
    if [[ $STATUS != 200 ]]; then
      echo "ios-source: skipping $tag (anonymous probe returned HTTP $STATUS for $dl_url)" >&2
      continue
    fi
    if [[ -n $sha_url ]]; then
      sha_file="$VDIR/sha-$idx.txt"
      download_anonymous "$sha_url" "$sha_file"
      if [[ $STATUS == 200 && -s $sha_file ]]; then
        actual_sha=$(python3 -I - "$sha_file" <<'PY'
import re, sys
with open(sys.argv[1], 'r', encoding='utf-8', errors='replace') as f:
    first = f.readline().strip()
m = re.match(r'^([0-9a-fA-F]{64})(?:\s+|$)', first)
if m:
    print(m.group(1).lower())
PY
        )
      fi
      rm -f "$sha_file"
    fi
  fi

  python3 -I - "$idx" "$resolved_build" "$actual_size" "$actual_sha" >>"$RESULTS_FILE" <<'PY'
import json, sys
print(json.dumps({
    'idx': int(sys.argv[1]),
    'buildVersion': sys.argv[2],
    'size': int(sys.argv[3]),
    'sha256': sys.argv[4],
}))
PY
  KEEP_COUNT=$((KEEP_COUNT + 1))
done <"$WORK/candidates.usv"

if [[ -n $VERIFY_TAG && $VERIFY_TAG_OK != 1 ]]; then
  fail "target release $VERIFY_TAG was not verified"
fi

# 4. 組合最終 AltStore／SideStore 來源 JSON。
RENDERED_JSON="$WORK/$REMOTE_PATH"
mkdir -p "$(dirname "$RENDERED_JSON")"
python3 -I - "$META_JSON" "$CANDIDATES_JSON" "$RESULTS_FILE" "$CHANNEL" "$LIMIT" "$RENDERED_JSON" <<'PY'
import json, sys

meta_path, cands_path, res_path, channel, limit_str, out_path = sys.argv[1:7]
limit = int(limit_str)

with open(meta_path, 'r', encoding='utf-8') as f:
    meta = json.load(f)
with open(cands_path, 'r', encoding='utf-8') as f:
    cands = json.load(f)

results_by_idx = {}
with open(res_path, 'r', encoding='utf-8') as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        item = json.loads(line)
        results_by_idx[item['idx']] = item

versions = []
seen_ver_build = set()
for idx, c in enumerate(cands):
    res = results_by_idx.get(idx)
    if not res:
        continue
    build_ver = res['buildVersion']
    key = (c['version'], build_ver)
    if key in seen_ver_build:
        continue
    seen_ver_build.add(key)

    entry = {
        'version': c['version'],
        'buildVersion': build_ver,
        'marketingVersion': f"{c['externalVersion']} ({build_ver})",
        'date': c['date'],
        'localizedDescription': c['localizedDescription'],
        'downloadURL': c['downloadURL'],
        'size': res['size'],
        'minOSVersion': meta['minOSVersion'],
    }
    sha = res.get('sha256') or c.get('sha256') or ''
    if sha:
        entry['sha256'] = sha
    versions.append(entry)
    if len(versions) >= limit:
        break

if not versions:
    sys.stderr.write(f'ios-source: no valid verified iOS releases found for channel={channel}\n')
    sys.exit(1)

if channel == 'stable':
    source_name = meta['appName']
    source_desc = f"{meta['appName']} 官方 iOS 订阅源（正式版）。添加到 SideStore 或 AltStore 后，可直接在签名工具内获取并重新签名更新。"
else:
    source_name = f"{meta['appName']}（预览版）"
    source_desc = f"{meta['appName']} 官方 iOS 订阅源（预览版）。添加到 SideStore 或 AltStore 后，可直接在签名工具内获取并重新签名更新预览版。"

source = {
    'name': source_name,
    'subtitle': '在手机上继续操作电脑上的 AI CLI 与终端会话',
    'description': source_desc,
    'iconURL': meta['iconURL'],
    'website': meta['website'],
    'tintColor': '#111827',
    'apps': [
        {
            'name': meta['appName'],
            'bundleIdentifier': meta['bundleIdentifier'],
            'developerName': meta['appName'],
            'subtitle': '在手机上继续操作电脑上的 AI CLI 与终端会话',
            'localizedDescription': '在手机上随时查看与继续执行机器上的 AI CLI 与终端会话，支持实时输出、工具审批、文件预览与快捷操作。',
            'iconURL': meta['iconURL'],
            'tintColor': '#111827',
            'category': 'developer',
            'versions': versions,
            'appPermissions': {
                'entitlements': meta['entitlements'],
                'privacy': meta['privacy'],
            },
        }
    ],
    'news': [],
}

with open(out_path, 'w', encoding='utf-8') as f:
    json.dump(source, f, ensure_ascii=False, indent=2)
    f.write('\n')
PY

# 5. 若啟用審計（sync 預設啟用），經 scripts/release-audit.sh 嚴格掃描（不設 RELEASE_AUDIT_ALLOW）。
if (( DO_AUDIT )); then
  AUDIT_DIR="$WORK/audit-stage"
  mkdir -p "$AUDIT_DIR/assets"
  cp "$RENDERED_JSON" "$AUDIT_DIR/$(basename "$REMOTE_PATH")"
  cp "$ICON_SRC" "$AUDIT_DIR/assets/app-icon.png"
  if ! env -u RELEASE_AUDIT_ALLOW bash "$SCRIPT_DIR/release-audit.sh" "$AUDIT_DIR" >&2; then
    fail "release-audit check failed for generated iOS source"
  fi
fi

if [[ $CMD == generate ]]; then
  if [[ -n $OUT_PATH ]]; then
    out_dir=$(dirname "$OUT_PATH")
    mkdir -p "$out_dir"
    tmp_out=$(mktemp "${out_dir%/}/.ios-source.XXXXXX")
    cp "$RENDERED_JSON" "$tmp_out"
    chmod 644 "$tmp_out"
    mv "$tmp_out" "$OUT_PATH"
  else
    cat "$RENDERED_JSON"
  fi
  exit 0
fi

# 6. sync 模式：先同步圖示 assets/app-icon.png 並確認可匿名存取，最後以 CAS 寫入來源檔。
is_conflict_422() {
  python3 -I - "$RESPONSE" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], 'r', encoding='utf-8') as f:
        body = json.load(f)
    msg = str(body.get('message') or '')
    sys.exit(0 if re.search(r'\bsha\b', msg, re.IGNORECASE) else 1)
except Exception:
    sys.exit(1)
PY
}

sync_contents_file() {
  local remote_file=$1 local_file=$2 commit_msg=$3 attempt=1 existing_sha same
  while (( attempt <= MAX_ATTEMPTS )); do
    api GET "/repos/$REPO/contents/$remote_file?ref=$BRANCH"
    existing_sha=''
    if [[ $STATUS == 200 ]]; then
      same=$(python3 -I - "$RESPONSE" "$local_file" "$WORK/remote-sha" <<'PY'
import base64, json, sys
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    remote = json.load(f)
with open(sys.argv[2], 'rb') as f:
    want = f.read()
have = base64.b64decode((remote.get('content') or '').encode('ascii'))
sha = str(remote.get('sha') or '')
with open(sys.argv[3], 'w', encoding='utf-8') as f:
    f.write(sha)
print('1' if have == want else '0')
PY
      )
      existing_sha=$(cat "$WORK/remote-sha")
      if [[ $same == 1 ]]; then
        echo "$REPO/$remote_file is already up to date"
        return 0
      fi
    elif [[ $STATUS != 404 ]]; then
      fail "cannot read $REPO/$remote_file ($STATUS)"
    fi

    python3 -I - "$local_file" "$BRANCH" "$existing_sha" "$commit_msg" "$WORK/put-payload.json" <<'PY'
import base64, json, sys
local_file, branch, existing_sha, msg, out = sys.argv[1:6]
with open(local_file, 'rb') as f:
    b64 = base64.b64encode(f.read()).decode('ascii')
body = {
    'message': msg,
    'content': b64,
    'branch': branch,
}
if existing_sha:
    body['sha'] = existing_sha
with open(out, 'w', encoding='utf-8') as f:
    json.dump(body, f, ensure_ascii=False)
PY
    api PUT "/repos/$REPO/contents/$remote_file" "$WORK/put-payload.json"
    if [[ $STATUS == 200 || $STATUS == 201 ]]; then
      echo "Synced $remote_file to $REPO ($BRANCH)"
      return 0
    elif [[ $STATUS == 409 ]] || { [[ $STATUS == 422 ]] && is_conflict_422; }; then
      if (( attempt == MAX_ATTEMPTS )); then
        fail "conflict persisting $REPO/$remote_file after $MAX_ATTEMPTS attempts ($STATUS)"
      fi
      echo "ios-source: conflict updating $REPO/$remote_file ($STATUS, attempt $attempt/$MAX_ATTEMPTS); rereading" >&2
      attempt=$((attempt + 1))
      continue
    else
      fail "cannot update $REPO/$remote_file ($STATUS)"
    fi
  done
}

sync_contents_file "assets/app-icon.png" "$ICON_SRC" "Sync assets/app-icon.png"

ICON_URL="${RAW%/}/$REPO/$BRANCH/assets/app-icon.png"
icon_attempt=1
while (( icon_attempt <= HTTP_RETRIES )); do
  probe_anonymous "$ICON_URL"
  if [[ $STATUS == 200 ]]; then
    break
  fi
  if (( icon_attempt == HTTP_RETRIES )); then
    fail "iconURL is not anonymously reachable ($STATUS): $ICON_URL"
  fi
  echo "ios-source: waiting for iconURL propagation ($STATUS, attempt $icon_attempt/$HTTP_RETRIES)" >&2
  retry_sleep
  icon_attempt=$((icon_attempt + 1))
done

sync_contents_file "$REMOTE_PATH" "$RENDERED_JSON" "Update $REMOTE_PATH for $VERIFY_TAG"
