#!/usr/bin/env bash
# 在 GitHub Release 上找 Release、換掉一個附件，以及為無 node/gh 的 App runner 提供查版與發佈更新（只用 curl 與 python3 -I）。
#
# 用法：
#   scripts/release-asset.sh id TAG
#     印出這個標籤的 Release id（只認已發佈的 Release，找不到時失敗）。
#   scripts/release-asset.sh upload RELEASE_ID FILE NAME LABEL
#     預檢大小寫衝突、刪掉同名舊附件（等同 gh release upload --clobber），再把 FILE 以 NAME 上傳、
#     標籤寫 LABEL，並核對 GitHub 回的名稱、標籤與大小。
#   scripts/release-asset.sh find-app COMMIT [--tag TAG] [--platform PLAT]
#     依提交或指定標籤查對應的 app-* Release（含 draft），印出 found/should_build/tag/version/build_name/release_id/build 等欄位。
#   scripts/release-asset.sh publish-app TAG [--commit SHA]
#     核對實際已上傳的 App 平台附件（主檔與 .sha256），呼叫 scripts/release-notes.sh 更新說明，
#     依規則轉正（預覽版等待同提交 core draft 發出後轉 prerelease；正式版全平台齊全才轉正），預覽版並清理超過 20 版。
#   scripts/release-asset.sh fetch-web APP_TAG OUT_DIR
#     查找指定 app-* Release（含 draft），下載 Tap-Code-<ver>-web.tar.gz 與 .sha256，核對 SHA-256 後
#     以 Python 逐項安全解開至 <OUT_DIR>/tap-code-web，並核對網頁包必需檔案。
#
# 環境變數：GH_TOKEN（必填）、TAP_CODE_TARGET_REPO（owner/repo，沒設時用 GITHUB_REPOSITORY）；
# GITHUB_API_URL、GITHUB_UPLOADS_URL 可換成測試用伺服器；TAP_CODE_HTTP_RETRIES（預設 3）、
# TAP_CODE_RETRY_DELAY（秒，預設 2）、TAP_CODE_KEEP_PREVIEWS（預設 20）。
# 權杖：在 umask 077 下以 bash 內建的 printf 寫進 0600 的暫存 curl 設定檔（建在 RUNNER_TEMP，沒有時退回 TMPDIR
# 或 /tmp），每個 curl 以 -q 略過 ~/.curlrc、以 -K 讀取，結束時由 trap 刪除；不放進任何命令列、不 echo、不開 set -x。
# 寫完就從環境變數清掉，curl 與 python3 都不繼承。
# 退出碼：0 成功；1 GitHub 回了錯誤（重試用完也一樣）；2 用法或輸入不對。
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  echo "usage: scripts/release-asset.sh id TAG | upload RELEASE_ID FILE NAME LABEL | find-app COMMIT [--tag TAG] [--platform PLAT] | publish-app TAG [--commit SHA] | fetch-web APP_TAG OUT_DIR" >&2
  exit 2
}
fail() {
  echo "release-asset: $*" >&2
  exit 1
}
bad_input() {
  echo "release-asset: $*" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
command=$1
shift
case $command in
  id) [[ $# -eq 1 ]] || usage ;;
  upload) [[ $# -eq 4 ]] || usage ;;
  find-app) [[ $# -ge 1 ]] || usage ;;
  publish-app) [[ $# -ge 1 ]] || usage ;;
  fetch-web) [[ $# -eq 2 ]] || usage ;;
  *) usage ;;
esac

[[ -n ${GH_TOKEN:-} ]] || bad_input "GH_TOKEN is not set"
[[ $GH_TOKEN =~ ^[A-Za-z0-9_.-]+$ ]] || bad_input "GH_TOKEN has unexpected characters"
REPO=${TAP_CODE_TARGET_REPO:-${GITHUB_REPOSITORY:-}}
[[ $REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad_input "TAP_CODE_TARGET_REPO or GITHUB_REPOSITORY must be owner/repo"
API=${GITHUB_API_URL:-https://api.github.com}
UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}
HTTP_RETRIES=${TAP_CODE_HTTP_RETRIES:-3}
RETRY_DELAY=${TAP_CODE_RETRY_DELAY:-2}
KEEP_PREVIEWS=${TAP_CODE_KEEP_PREVIEWS:-20}
[[ $HTTP_RETRIES =~ ^[1-9][0-9]*$ ]] || bad_input "TAP_CODE_HTTP_RETRIES must be a positive number"
[[ $RETRY_DELAY =~ ^[0-9]+$ ]] || bad_input "TAP_CODE_RETRY_DELAY must be a number of seconds"

TMP_BASE=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
if type cygpath >/dev/null 2>&1; then
  TMP_BASE=$(cygpath -u "$TMP_BASE")
fi
native_path() {
  if type cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s\n' "$1"
  fi
}

WORK=$(mktemp -d "${TMP_BASE%/}/release-asset.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
RESPONSE=$WORK/response
AUTH_CFG=$WORK/curl-auth.cfg
(
  umask 077
  printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)
unset GH_TOKEN
AUTH_CFG=$(native_path "$AUTH_CFG")
RESPONSE=$(native_path "$RESPONSE")
WORK_NATIVE=$(native_path "$WORK")
HERE_NATIVE=$(native_path "$HERE")
BASH_BIN=${BASH:-bash}
if type cygpath >/dev/null 2>&1; then
  if [[ -f "${BASH_BIN}.exe" ]]; then
    BASH_BIN="${BASH_BIN}.exe"
  fi
  BASH_BIN=$(cygpath -w "$BASH_BIN")
fi

STATUS=000
request() {
  local method=$1 url=$2
  shift 2
  STATUS=$(curl -q -sS -o "$RESPONSE" -w '%{http_code}' -X "$method" -K "$AUTH_CFG" \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    --connect-timeout 20 "$@" "$url") || STATUS=000
}
is_transient() {
  [[ $STATUS == 000 || $STATUS == 429 || $STATUS -ge 500 ]]
}
pause() {
  [[ $RETRY_DELAY == 0 ]] || sleep "$RETRY_DELAY"
}
with_retry() {
  local attempt=1
  while :; do
    "$@"
    if ! is_transient || ((attempt >= HTTP_RETRIES)); then
      return 0
    fi
    echo "release-asset: $2 ${3%%\?*} got $STATUS (attempt $attempt/$HTTP_RETRIES), retrying" >&2
    pause
    attempt=$((attempt + 1))
  done
}
py() {
  local code=$1
  shift
  python3 -I -c "$code" "$RESPONSE" "$@"
}

find_release() {
  local tag=$1 id
  [[ $tag =~ ^[A-Za-z0-9._-]+$ ]] || bad_input "unexpected release tag"
  with_retry request GET "$API/repos/$REPO/releases/tags/$tag" --max-time 60
  case $STATUS in
    200) ;;
    404) fail "no published release with tag $tag in $REPO" ;;
    *) fail "cannot read the release $tag in $REPO ($STATUS)" ;;
  esac
  id=$(py '
import json, sys
value = json.load(open(sys.argv[1]))
release_id = value.get("id") if isinstance(value, dict) else None
if type(release_id) is not int:
    sys.exit(1)
print(release_id)') || fail "the release $tag has no id"
  printf '%s\n' "$id"
}

delete_same_name() {
  local page=1 listed count asset conflict
  local doomed=()
  while :; do
    with_retry request GET "$API/repos/$REPO/releases/$release_id/assets?per_page=100&page=$page" --max-time 60
    [[ $STATUS == 200 ]] || fail "cannot list the assets of release $release_id ($STATUS)"
    listed=$(py '
import json, sys
assets = json.load(open(sys.argv[1]))
if not isinstance(assets, list):
    sys.exit(1)
name = sys.argv[2]
name_l = name.lower()
conflict = ""
ids = []
for asset in assets:
    if not isinstance(asset, dict):
        continue
    aname = asset.get("name") or ""
    if aname == name and type(asset.get("id")) is int:
        ids.append(str(asset["id"]))
    elif aname.lower() == name_l and aname != name and not conflict:
        conflict = aname
print(f"{len(assets)}\t{conflict}")
for i in ids:
    print(i)' "$name") || fail "unexpected asset list of release $release_id"
    local header=${listed%%$'\n'*}
    count=${header%%$'\t'*}
    conflict=${header#*$'\t'}
    if [[ -n $conflict ]]; then
      fail "cannot upload $name: release $release_id already has asset $conflict differing only in letter case; refusing to delete unrelated asset"
    fi
    while read -r asset; do
      [[ -z $asset ]] || doomed+=("$asset")
    done < <(printf '%s\n' "${listed#"$header"}")
    ((count >= 100)) || break
    page=$((page + 1))
  done
  for asset in "${doomed[@]}"; do
    with_retry request DELETE "$API/repos/$REPO/releases/assets/$asset" --max-time 60
    [[ $STATUS == 204 || $STATUS == 404 ]] || fail "cannot delete the old $name ($STATUS)"
    echo "Deleted the old $name"
  done
}

upload_asset() {
  local file=$1 query attempt=1 file_native
  [[ $release_id =~ ^[0-9]+$ ]] || bad_input "RELEASE_ID must be a number"
  [[ -f $file ]] || bad_input "no such file: $file"
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || bad_input "unexpected asset name"
  [[ -n $label && $label != *$'\n'* ]] || bad_input "the label must be one non-empty line"
  file_native=$(native_path "$file")
  query=$(python3 -I -c '
import sys, urllib.parse
print(urllib.parse.urlencode({"name": sys.argv[1], "label": sys.argv[2]}, quote_via=urllib.parse.quote))' \
    "$name" "$label")
  while :; do
    delete_same_name
    request POST "$UPLOADS/repos/$REPO/releases/$release_id/assets?$query" \
      -H 'Content-Type: application/octet-stream' --data-binary "@$file_native" --max-time 1800
    if [[ $STATUS == 201 ]]; then
      break
    fi
    if ! is_transient || ((attempt >= HTTP_RETRIES)); then
      fail "cannot upload $name ($STATUS)"
    fi
    echo "release-asset: uploading $name got $STATUS (attempt $attempt/$HTTP_RETRIES), retrying" >&2
    pause
    attempt=$((attempt + 1))
  done
  py '
import json, os, sys
asset = json.load(open(sys.argv[1]))
expected = {"name": sys.argv[2], "label": sys.argv[3], "size": os.path.getsize(sys.argv[4])}
problems = [key for key, value in expected.items() if not isinstance(asset, dict) or asset.get(key) != value]
if isinstance(asset, dict) and asset.get("state", "uploaded") != "uploaded":
    problems.append("state")
if problems:
    print("release-asset: the uploaded asset has a different " + ", ".join(problems), file=sys.stderr)
    sys.exit(1)' "$name" "$label" "$file_native" || exit 1
  echo "Uploaded $name ($label)"
}

# Python 實作的 find-app 與 publish-app：完全不依賴 gh/node/jq，只用 curl -q -K "$AUTH_CFG_NATIVE" 與本機 git/release-notes.sh。
run_app_helper() {
  local sub=$1
  shift
  python3 -I - "$sub" "$API" "$REPO" "$AUTH_CFG" "$WORK_NATIVE" "$HERE_NATIVE" "$BASH_BIN" "$KEEP_PREVIEWS" "$HTTP_RETRIES" "$RETRY_DELAY" "$@" <<'PY'
from datetime import date, datetime, timedelta, timezone
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time

sub, api_base, repo, auth_cfg, work_dir, here_dir, bash_bin, keep_str, retries_str, delay_str = sys.argv[1:11]
args = sys.argv[11:]
api_base = api_base.rstrip("/")
keep_previews = max(1, int(keep_str))
http_retries = max(1, int(retries_str))
retry_delay = max(0, int(delay_str))

APP_PLATFORMS = ["web", "ios", "macos", "android", "windows"]
CLIENT_FILES = {
    "ios": "ios-unsigned.ipa",
    "macos": "macos-unsigned.dmg",
    "android": "android-arm64.apk",
    "windows": "windows-x64-unsigned.zip",
}

# 跟隨轉址時權杖不能帶到別的主機：curl 7.58.0 起轉到別的主機、7.83.0 起轉到同主機的別的埠或協定，都不再送
# -H 與 -K 設定檔裡的 Authorization（CVE-2018-1000007、CVE-2022-27776）。不用 --location-trusted。
MIN_CURL_FOR_REDIRECTS = (7, 83, 0)
curl_checked = False
def require_curl_for_redirects():
    global curl_checked
    if curl_checked:
        return
    text = ""
    try:
        text = subprocess.run(["curl", "-q", "--version"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode("utf-8", "replace")
    except OSError:
        pass
    m = re.match(r"curl (\d+)\.(\d+)\.(\d+)", text)
    have = tuple(int(x) for x in m.groups()) if m else None
    if have is None or have < MIN_CURL_FOR_REDIRECTS:
        shown = ".".join(str(x) for x in have) if have else "(unknown version)"
        need = ".".join(str(x) for x in MIN_CURL_FOR_REDIRECTS)
        fail(f"curl {shown} may send the token to the asset download host; need {need} or newer")
    curl_checked = True

seq = 0
def curl_req(method, url, body=None, accept="application/vnd.github+json", follow=False, max_time=90):
    global seq
    seq += 1
    out_path = os.path.join(work_dir, f"py-resp-{seq}")
    cmd = ["curl", "-q", "-sS", "-o", out_path, "-w", "%{http_code}"]
    if follow:
        # 只有 GET 下載附件會跟隨轉址（GitHub 的附件網址加 octet-stream 會回 302 轉到物件儲存）。
        if method != "GET":
            fail(f"refusing to follow redirects for {method} {url}")
        require_curl_for_redirects()
        cmd.extend(["-L", "--max-redirs", "5"])
    else:
        cmd.extend(["-X", method])
    cmd += [
        "-K", auth_cfg,
        "-H", f"Accept: {accept}",
        "-H", "X-GitHub-Api-Version: 2022-11-28",
        "--connect-timeout", "20", "--max-time", str(max_time),
    ]
    body_path = None
    if body is not None:
        body_path = os.path.join(work_dir, f"py-body-{seq}")
        with open(body_path, "w", encoding="utf-8") as fp:
            json.dump(body, fp)
        cmd.extend(["-H", "Content-Type: application/json", "--data-binary", f"@{body_path}"])
    cmd.append(url)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    raw_status = proc.stdout.decode("utf-8", "replace").strip()
    status = int(raw_status) if raw_status.isdigit() else 0
    data = b""
    if os.path.exists(out_path):
        with open(out_path, "rb") as fp:
            data = fp.read()
        try:
            os.unlink(out_path)
        except OSError:
            pass
    if body_path:
        try:
            os.unlink(body_path)
        except OSError:
            pass
    return status, data

# 下載一個附件，回 (狀態碼, 內容)。連不上、429、5xx 時重試，次數與間隔同 bash 的 request。
def download_asset(url, max_time=90):
    st, data = 0, b""
    for attempt in range(1, http_retries + 1):
        st, data = curl_req("GET", url, accept="application/octet-stream", follow=True, max_time=max_time)
        transient = st == 0 or st == 429 or st >= 500
        if not transient or attempt == http_retries:
            break
        sys.stderr.write(f"release-asset: downloading {url} got HTTP {st} (attempt {attempt}/{http_retries}), retrying\n")
        time.sleep(retry_delay)
    return st, data

def http_status_text(st):
    return f"HTTP {st}" if st else "no HTTP response"

def api_json(method, path, body=None):
    st, data = curl_req(method, f"{api_base}{path}", body=body)
    obj = None
    if data:
        try:
            obj = json.loads(data.decode("utf-8"))
        except Exception:
            obj = None
    return st, obj

def fail(msg):
    sys.stderr.write(f"release-asset: {msg}\n")
    sys.exit(1)

def parse_num(s):
    if not re.match(r"^(0|[1-9][0-9]*)$", s):
        return None
    return int(s)

def parse_ver(text):
    if not isinstance(text, str):
        return None
    if text.startswith("pre-") or text.startswith("dev-"):
        kind = "dev" if text.startswith("dev-") else "preview"
        parts = text[4:].split(".")
        if len(parts) != 3:
            return None
        nums = [parse_num(p) for p in parts]
        if any(x is None for x in nums) or nums[2] <= 0:
            return None
        return (nums[0], nums[1], True, nums[2], text, kind)
    parts = text.split(".")
    if len(parts) != 2:
        return None
    nums = [parse_num(p) for p in parts]
    if any(x is None for x in nums) or (nums[0] == 0 and nums[1] == 0):
        return None
    return (nums[0], nums[1], False, 0, text, "stable")

def parse_tag(tag):
    if not isinstance(tag, str):
        return None
    for line in ("core", "app"):
        if tag.startswith(f"{line}-"):
            v = parse_ver(tag[len(line) + 1:])
            if v:
                return (line, v, tag)
    return None

def ver_key(v):
    # 2.4: pre-aa.bb.cc > aa.bb
    return (v[0], v[1], 1 if v[2] else 0, v[3])

def build_name_of(v):
    return f"{v[0]}.{v[1]}.{v[3]}" if v[2] else f"{v[0]}.{v[1]}.0"

def list_releases():
    out = []
    for page in range(1, 4):
        st, items = api_json("GET", f"/repos/{repo}/releases?per_page=100&page={page}")
        if st != 200 or not isinstance(items, list):
            fail(f"cannot list releases on {repo} ({st})")
        out.extend(items)
        if len(items) < 100:
            break
    return out

def find_asset(rel, name):
    for a in rel.get("assets") or []:
        if isinstance(a, dict) and a.get("name") == name:
            return a
    return None

def has_asset(rel, name):
    return find_asset(rel, name) is not None

def app_meta_name(ver):
    return f"Tap-Code-{ver}-release.json"

def core_meta_name(ver):
    return f"tap-code-core-{ver}-release.json"

def app_plat_file(ver, plat):
    if plat == "web":
        return f"Tap-Code-{ver}-web.tar.gz"
    return f"Tap-Code-{ver}-{CLIENT_FILES[plat]}"

def has_app_plat(rel, ver, plat):
    fn = app_plat_file(ver, plat)
    return has_asset(rel, app_meta_name(ver)) and has_asset(rel, fn) and has_asset(rel, f"{fn}.sha256")

# 讀 Release 的描述檔。Release 上沒有描述檔（或還沒傳完）時回 None；有描述檔卻下載不到或不是 JSON 時直接失敗，
# 不當成「找不到」：否則晚到的平台會默默略過建置。
meta_cache = {}
def read_meta(line, rel, ver):
    key = (rel.get("id"), line, ver)
    if key in meta_cache:
        return meta_cache[key]
    name = core_meta_name(ver) if line == "core" else app_meta_name(ver)
    a = find_asset(rel, name)
    if not a or not a.get("url") or a.get("state", "uploaded") != "uploaded":
        meta_cache[key] = None
        return None
    st, data = download_asset(a["url"])
    if st != 200:
        fail(f"cannot download {name} from {rel.get('tag_name')} ({http_status_text(st)})")
    parsed = None
    try:
        parsed = json.loads(data.decode("utf-8"))
    except Exception:
        parsed = None
    if not isinstance(parsed, dict):
        fail(f"{name} on {rel.get('tag_name')} is not a JSON object (HTTP 200, {len(data)} bytes)")
    meta_cache[key] = parsed
    return parsed

def read_legacy_preview_commit(releases):
    legacy = next((r for r in releases if isinstance(r, dict) and not r.get("draft") and r.get("tag_name") == "preview"), None)
    if not legacy:
        return ""
    asset = None
    for a in legacy.get("assets") or []:
        if (
            isinstance(a, dict)
            and isinstance(a.get("name"), str)
            and re.match(r"^tap-code-.+-release\.json$", a["name"])
            and a.get("url")
            and a.get("state", "uploaded") == "uploaded"
        ):
            asset = a
            break
    if not asset:
        return ""
    key = (legacy.get("id"), "legacy", asset["name"])
    if key not in meta_cache:
        st, data = download_asset(asset["url"])
        if st != 200:
            meta_cache[key] = None
            return ""
        parsed = None
        try:
            parsed = json.loads(data.decode("utf-8"))
        except Exception:
            parsed = None
        meta_cache[key] = parsed if isinstance(parsed, dict) else None
    meta = meta_cache.get(key)
    c = meta.get("commit") if isinstance(meta, dict) else ""
    return c if isinstance(c, str) else ""

UTC8 = timezone(timedelta(hours=8))
TITLE_DATE_PREFIX_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})\s+")

def parse_iso_utc8_date(iso):
    if not isinstance(iso, str):
        return ""
    s = iso.strip()
    if not s:
        return ""
    if s.endswith(("Z", "z")):
        s = s[:-1] + "+00:00"
    # 相容 Python 3.7–3.10 對非 3/6 位小數秒的限制。
    s = re.sub(r"\.(\d+)", lambda m: "." + (m.group(1) + "000000")[:6], s)
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return ""
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(UTC8).strftime("%Y-%m-%d")

def current_utc8_date():
    from_env = parse_iso_utc8_date(os.environ.get("TAP_CODE_RELEASE_NOW", ""))
    if from_env:
        return from_env
    return datetime.now(UTC8).strftime("%Y-%m-%d")

def extract_title_date(name):
    if not isinstance(name, str):
        return ""
    m = TITLE_DATE_PREFIX_RE.match(name.strip())
    if not m:
        return ""
    y, mo, d = int(m.group(1)), int(m.group(2)), int(m.group(3))
    try:
        date(y, mo, d)
    except ValueError:
        return ""
    return f"{m.group(1)}-{m.group(2)}-{m.group(3)}"

# 與 scripts/release-number.sh 共用同一條標題日期規則：
# 轉正或補傳刷新說明時沿用原標題日期；舊標題沒有日期時以 created_at 換算成 UTC+8 日期。
def resolve_release_date(rel):
    if isinstance(rel, dict):
        from_name = extract_title_date(rel.get("name"))
        if from_name:
            return from_name
        from_created = parse_iso_utc8_date(rel.get("created_at"))
        if from_created:
            return from_created
    return current_utc8_date()

def release_title(line, channel, ver, date_str=None):
    d = date_str or current_utc8_date()
    kind_label = "Tap Code Core" if line == "core" else "Tap Code"
    ch_label = "正式版" if channel == "stable" else ("开发版" if channel == "dev" else "预览版")
    shown_ver = re.sub(r"^(?:pre|dev)-", "", str(ver)) if channel == "dev" else ver
    return f"{d} {kind_label} {ch_label} {shown_ver}"

def commit_matches(meta_commit, full_sha):
    if not meta_commit or not isinstance(meta_commit, str):
        return False
    return meta_commit == full_sha[:12] or meta_commit == full_sha or full_sha.startswith(meta_commit)

def parse_opts(argv):
    pos = []
    opts = {}
    i = 0
    while i < len(argv):
        if argv[i].startswith("--"):
            k = argv[i][2:]
            if i + 1 < len(argv) and not argv[i + 1].startswith("--"):
                opts[k] = argv[i + 1]
                i += 2
            else:
                opts[k] = "true"
                i += 1
        else:
            pos.append(argv[i])
            i += 1
    return pos, opts

pos, opts = parse_opts(args)

if sub == "find-app":
    commit_in = pos[0] if pos else ""
    explicit_tag = opts.get("tag", "")
    plat = opts.get("platform", "")
    releases = list_releases()
    target = None
    meta = None
    if explicit_tag:
        pt = parse_tag(explicit_tag)
        if not pt or pt[0] != "app":
            fail(f"unexpected app release tag: {explicit_tag}")
        for r in releases:
            if isinstance(r, dict) and r.get("tag_name") == explicit_tag:
                target = (r, pt)
                meta = read_meta("app", r, pt[1][4])
                break
    else:
        if not commit_in:
            fail("commit is required when --tag is not given")
        app_items = []
        for r in releases:
            if not isinstance(r, dict):
                continue
            pt = parse_tag(r.get("tag_name"))
            if pt and pt[0] == "app":
                app_items.append((r, pt))
        app_items.sort(key=lambda x: ver_key(x[1][1]), reverse=True)
        for r, pt in app_items:
            m = read_meta("app", r, pt[1][4])
            if m and commit_matches(m.get("commit"), commit_in):
                target = (r, pt)
                meta = m
                break
    if not target or not meta:
        print("found=false")
        print("should_build=false")
        sys.exit(0)
    r, pt = target
    v = pt[1]
    ver = v[4]
    planned = meta.get("platforms") if isinstance(meta.get("platforms"), list) else []
    should_build = True
    if plat and not explicit_tag and planned and plat not in planned:
        should_build = False
    out = {
        "found": "true",
        "should_build": "true" if should_build else "false",
        "tag": r.get("tag_name", ""),
        "version": ver,
        "build_name": build_name_of(v),
        "release_id": str(r.get("id", "")),
        "draft": "true" if r.get("draft") else "false",
        "channel": str(meta.get("channel") or v[5]),
        "commit": str(meta.get("commit") or ""),
        "build": str(meta.get("build") or ""),
        "platforms": ",".join(planned),
        "min_core": str(meta.get("minCore") or ""),
    }
    for k, val in out.items():
        print(f"{k}={val}")
    sys.exit(0)

if sub == "publish-app":
    if not pos:
        fail("usage: release-asset.sh publish-app TAG [--commit SHA]")
    tag = pos[0]
    pt = parse_tag(tag)
    if not pt or pt[0] != "app":
        fail(f"invalid app tag: {tag}")
    v = pt[1]
    ver = v[4]
    releases = list_releases()
    rel = next((r for r in releases if isinstance(r, dict) and r.get("tag_name") == tag), None)
    if not rel:
        sys.stderr.write(f"Release {tag} no longer exists (reclaimed or pruned); skipping publish\n")
        print(f"tag={tag}")
        print("published=false")
        sys.exit(0)
    meta = read_meta("app", rel, ver) or {}
    channel = str(meta.get("channel") or v[5])
    actual = [p for p in APP_PLATFORMS if has_app_plat(rel, ver, p)]
    commit_for_notes = opts.get("commit") or meta.get("commit") or "HEAD"
    since_commit = meta.get("sinceCommit") or ""
    if not since_commit:
        prevs = []
        for r in releases:
            if not isinstance(r, dict) or r.get("draft"):
                continue
            rpt = parse_tag(r.get("tag_name"))
            if rpt and rpt[0] == "app":
                if channel == "stable" and rpt[1][2]:
                    continue
                if ver_key(rpt[1]) < ver_key(v):
                    prevs.append((r, rpt))
        prevs.sort(key=lambda x: ver_key(x[1][1]), reverse=True)
        if prevs:
            pm = read_meta("app", prevs[0][0], prevs[0][1][1][4])
            if pm and pm.get("commit"):
                since_commit = str(pm["commit"])
        elif channel != "stable":
            lc = read_legacy_preview_commit(releases)
            if lc and not commit_matches(lc, str(commit_for_notes)):
                since_commit = lc
    # 這一版還沒有附件的平台：比這一版舊、已發出、有這個平台檔案的最新一版（正式版只找正式版），
    # 給「下载哪个」表附上檔名與連結（一行「平台 版本 檔名 網址」，同 release-number.sh 的 fallbackLines）。
    older = []
    for r in releases:
        if not isinstance(r, dict) or r.get("draft") or r.get("id") == rel.get("id"):
            continue
        rpt = parse_tag(r.get("tag_name"))
        if not rpt or rpt[0] != "app" or (channel == "stable" and rpt[1][2]):
            continue
        if ver_key(rpt[1]) < ver_key(v):
            older.append((r, rpt))
    older.sort(key=lambda x: ver_key(x[1][1]), reverse=True)
    fallback_lines = []
    for p in APP_PLATFORMS:
        if p in actual:
            continue
        for r, rpt in older:
            pver = rpt[1][4]
            if has_app_plat(r, pver, p):
                fn = app_plat_file(pver, p)
                url = (find_asset(r, fn) or {}).get("browser_download_url") or ""
                if re.match(r"^https?://\S+$", url):
                    fallback_lines.append(f"{p} {pver} {fn} {url}")
                break
    def is_git_repo(p):
        if not p or not os.path.isdir(p):
            return False
        res = subprocess.run(
            ["git", "-C", p, "rev-parse", "--is-inside-work-tree"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return res.returncode == 0

    def has_git_commit(repo_path, rev):
        res = subprocess.run(
            ["git", "-C", repo_path, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return res.returncode == 0

    repo_root = ""
    explicit_src = os.environ.get("TAP_CODE_RELEASE_SRC", "")
    if explicit_src:
        repo_root = explicit_src
    else:
        for cand in (os.path.dirname(here_dir), os.environ.get("GITHUB_WORKSPACE", ""), os.getcwd()):
            if is_git_repo(cand):
                repo_root = os.path.realpath(cand)
                break
        if not repo_root:
            repo_root = os.path.dirname(here_dir)

    if commit_for_notes != "HEAD" and is_git_repo(repo_root) and not has_git_commit(repo_root, commit_for_notes) and has_git_commit(repo_root, "HEAD"):
        sys.stderr.write(
            f"release-asset: commit {commit_for_notes} not found in {repo_root} (shallow checkout?); falling back to HEAD for release notes\n"
        )
        commit_for_notes = "HEAD"
        since_commit = ""

    notes_env = dict(os.environ)
    notes_env.update({
        "TAP_CODE_RELEASE_SRC": repo_root,
        "TAP_CODE_RELEASE_LINE": "app",
        "TAP_CODE_RELEASE_VERSION": ver,
        "TAP_CODE_RELEASE_CHANNEL": channel,
        "TAP_CODE_RELEASE_PLATFORMS": ",".join(actual),
        "TAP_CODE_RELEASE_FALLBACKS": "\n".join(fallback_lines),
        "TAP_CODE_PUBLIC_REPO": repo,
        "TAP_CODE_SINCE_COMMIT": since_commit,
    })
    notes_script = os.path.join(here_dir, "release-notes.sh").replace("\\", "/")
    notes_proc = subprocess.run(
        [bash_bin, notes_script, commit_for_notes],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=notes_env,
    )
    if notes_proc.returncode != 0:
        err = notes_proc.stderr.decode("utf-8", "replace").strip()
        if not err:
            err = notes_proc.stdout.decode("utf-8", "replace").strip()
        fail(f"release-notes.sh failed (rc={notes_proc.returncode}): {err}")
    body = notes_proc.stdout.decode("utf-8", "replace")

    ready = False
    waiting = ""
    if channel != "stable":
        has_any = len(actual) > 0 and has_asset(rel, app_meta_name(ver))
        core_draft_wait = None
        if meta.get("commit"):
            for r in releases:
                if not isinstance(r, dict) or not r.get("draft"):
                    continue
                cpt = parse_tag(r.get("tag_name"))
                if cpt and cpt[0] == "core":
                    cm = read_meta("core", r, cpt[1][4])
                    if cm and commit_matches(cm.get("commit"), str(meta["commit"])):
                        core_draft_wait = r.get("tag_name")
                        break
        if not has_any:
            waiting = "waiting for first app platform asset"
        elif core_draft_wait:
            waiting = f"waiting for core release {core_draft_wait} to be published"
        else:
            ready = True
    else:
        missing = [p for p in APP_PLATFORMS if p not in actual]
        ready = len(missing) == 0 and has_asset(rel, app_meta_name(ver))
        if not ready:
            waiting = f"waiting for formal release platforms: {', '.join(missing)}"

    title = release_title("app", channel, ver, resolve_release_date(rel))
    patch = {
        "name": title,
        "body": body,
        "prerelease": channel != "stable",
        "draft": False if ready else bool(rel.get("draft")),
        "make_latest": "false",
    }
    st, _ = api_json("PATCH", f"/repos/{repo}/releases/{rel['id']}", body=patch)
    if st != 200:
        fail(f"cannot update release {tag} ({st})")
    if ready:
        sys.stderr.write(f"Published {tag} ({', '.join(actual)})\n")
    else:
        sys.stderr.write(f"Updated {tag} ({waiting})\n")

    # 預覽版／開發版轉正後順手執行保留最近 20 版清理（保護各平台最新可用版、正式版與凍結 preview）。
    if ready and channel != "stable":
        fresh = list_releases()
        app_pub = []
        for r in fresh:
            if not isinstance(r, dict) or r.get("draft"):
                continue
            rpt = parse_tag(r.get("tag_name"))
            if rpt and rpt[0] == "app":
                app_pub.append((r, rpt))
        app_pub.sort(key=lambda x: ver_key(x[1][1]), reverse=True)
        previews = [(r, rpt) for (r, rpt) in app_pub if rpt[1][2] and r.get("prerelease")]
        protected = {r["id"] for (r, _) in previews[:keep_previews]}
        for p in APP_PLATFORMS:
            for r, rpt in app_pub:
                if has_app_plat(r, rpt[1][4], p):
                    protected.add(r["id"])
                    break
        for r, rpt in previews:
            if r["id"] in protected:
                continue
            t = r.get("tag_name", "")
            if t == "preview" or not rpt[1][2]:
                continue
            st1, _ = api_json("DELETE", f"/repos/{repo}/releases/{r['id']}")
            if st1 not in (204, 404):
                fail(f"cannot delete old preview release {t} ({st1})")
            st2, _ = api_json("DELETE", f"/repos/{repo}/git/refs/tags/{t}")
            if st2 not in (204, 404):
                fail(f"cannot delete old preview tag {t} ({st2})")
            sys.stderr.write(f"Pruned old preview release and tag {t}\n")

    print(f"tag={tag}")
    print(f"published={'true' if ready else 'false'}")
    print(f"actual_platforms={','.join(actual)}")
    sys.exit(0)

if sub == "fetch-web":
    if len(pos) != 2:
        fail("usage: release-asset.sh fetch-web APP_TAG OUT_DIR")
    tag, out_dir = pos[0], pos[1]
    pt = parse_tag(tag)
    if not pt or pt[0] != "app":
        fail(f"invalid app tag: {tag}")
    ver = pt[1][4]
    releases = list_releases()
    rel = next((r for r in releases if isinstance(r, dict) and r.get("tag_name") == tag), None)
    if not rel:
        fail(f"no app release with tag {tag} in {repo}")
    bundle_name = f"Tap-Code-{ver}-web.tar.gz"
    sha_name = f"{bundle_name}.sha256"
    bundle_asset = find_asset(rel, bundle_name)
    sha_asset = find_asset(rel, sha_name)
    if not bundle_asset or not bundle_asset.get("url") or bundle_asset.get("state", "uploaded") != "uploaded":
        fail(f"missing uploaded asset {bundle_name} on release {tag}")
    if not sha_asset or not sha_asset.get("url") or sha_asset.get("state", "uploaded") != "uploaded":
        fail(f"missing uploaded asset {sha_name} on release {tag}")
    st_sha, sha_bytes = download_asset(sha_asset["url"])
    if st_sha != 200:
        fail(f"cannot download {sha_name} from {tag} ({http_status_text(st_sha)})")
    sha_tokens = sha_bytes.decode("utf-8", "replace").strip().split()
    expected_sha = sha_tokens[0].lower() if sha_tokens else ""
    if not re.match(r"^[0-9a-f]{64}$", expected_sha):
        fail(f"unexpected SHA-256 format in {sha_name}")
    st_tar, tar_bytes = download_asset(bundle_asset["url"], max_time=600)
    if st_tar != 200:
        fail(f"cannot download {bundle_name} from {tag} ({http_status_text(st_tar)})")
    actual_sha = hashlib.sha256(tar_bytes).hexdigest().lower()
    if actual_sha != expected_sha:
        fail(f"SHA-256 mismatch for {bundle_name}: expected {expected_sha}, got {actual_sha}")

    stage_root = os.path.join(work_dir, "web-extract")
    if os.path.lexists(stage_root):
        shutil.rmtree(stage_root)
    os.makedirs(stage_root, exist_ok=True)
    real_stage = os.path.realpath(stage_root)
    seen_files = set()
    total_bytes = 0
    max_bytes = 512 * 1024 * 1024
    max_entries = 20000
    try:
        tf = tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz")
    except Exception as exc:
        fail(f"cannot open {bundle_name} as tar.gz: {exc}")
    with tf:
        try:
            members = tf.getmembers()
        except Exception as exc:
            fail(f"corrupt tar archive {bundle_name}: {exc}")
        if not members:
            fail(f"empty tar archive {bundle_name}")
        if len(members) > max_entries:
            fail(f"{bundle_name} exceeds maximum entry count ({len(members)})")
        for member in members:
            raw = member.name
            if not isinstance(raw, str) or not raw:
                fail(f"empty entry path in {bundle_name}")
            if raw.startswith("/") or "\\" in raw or ":" in raw or any(ord(c) < 32 for c in raw):
                fail(f"unsafe entry path in {bundle_name}: {raw}")
            trimmed = raw
            while trimmed.startswith("./"):
                trimmed = trimmed[2:]
            trimmed = trimmed.rstrip("/")
            if not trimmed:
                continue
            parts = trimmed.split("/")
            if any(p in ("", ".", "..") for p in parts) or parts[0] != "tap-code-web":
                fail(f"unsafe or unexpected entry path in {bundle_name}: {raw}")
            if parts[-1] == ".preview-only":
                fail(f"{bundle_name} contains preview-only marker (.preview-only)")
            if member.issym() or member.islnk() or not (member.isfile() or member.isdir()):
                fail(f"disallowed tar entry type in {bundle_name}: {raw}")
            norm_rel = "/".join(parts)
            dest = os.path.join(real_stage, *parts)
            parent_real = os.path.realpath(os.path.dirname(dest))
            if parent_real != real_stage and not parent_real.startswith(real_stage + os.sep):
                fail(f"path escapes extraction root in {bundle_name}: {raw}")
            if member.isdir():
                os.makedirs(dest, mode=0o755, exist_ok=True)
            else:
                if norm_rel in seen_files:
                    fail(f"duplicate file entry in {bundle_name}: {norm_rel}")
                seen_files.add(norm_rel)
                if member.size < 0 or total_bytes + member.size > max_bytes:
                    fail(f"{bundle_name} exceeds extracted size limit")
                total_bytes += member.size
                os.makedirs(os.path.dirname(dest), mode=0o755, exist_ok=True)
                src_fp = tf.extractfile(member)
                if src_fp is None:
                    fail(f"cannot extract file entry from {bundle_name}: {raw}")
                with src_fp, open(dest, "wb") as out_fp:
                    shutil.copyfileobj(src_fp, out_fp)
                if os.path.getsize(dest) != member.size:
                    fail(f"truncated file entry in {bundle_name}: {raw}")
                os.chmod(dest, 0o644)

    extracted = os.path.join(real_stage, "tap-code-web")
    for rel_file in (
        ("app-web", "index.html"),
        ("app-web", "flutter_bootstrap.js"),
        ("bridge", "tap-bridge.js"),
        ("web-release.json",),
    ):
        if not os.path.isfile(os.path.join(extracted, *rel_file)):
            fail(f"{bundle_name} is missing tap-code-web/{'/'.join(rel_file)}")
    for rel_dir in (("plugins", "default"), ("themes", "default")):
        if not os.path.isdir(os.path.join(extracted, *rel_dir)):
            fail(f"{bundle_name} is missing directory tap-code-web/{'/'.join(rel_dir)}")
    try:
        with open(os.path.join(extracted, "web-release.json"), "r", encoding="utf-8") as fp:
            wmeta = json.load(fp)
    except Exception:
        wmeta = None
    if not isinstance(wmeta, dict) or wmeta.get("version") != ver:
        fail(f"web-release.json version mismatch in {bundle_name} (expected {ver})")

    os.makedirs(out_dir, exist_ok=True)
    final_dir = os.path.join(out_dir, "tap-code-web")
    if os.path.lexists(final_dir):
        shutil.rmtree(final_dir)
    shutil.move(extracted, final_dir)
    sys.stdout.write(f"web_version={ver}\nweb_dir={final_dir}\n")
    sys.stderr.write(f"Fetched and verified {bundle_name} -> {final_dir}\n")
    sys.exit(0)
PY
}

case $command in
  id) find_release "$1" ;;
  upload)
    release_id=$1
    name=$3
    label=$4
    upload_asset "$2"
    ;;
  find-app)
    run_app_helper find-app "$@"
    ;;
  publish-app)
    run_app_helper publish-app "$@"
    ;;
  fetch-web)
    [[ $1 =~ ^app-(pre-[0-9]+\.[0-9]+\.[0-9]+|dev-[0-9]+\.[0-9]+\.[0-9]+|(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ && $1 != "app-0.0" ]] ||
      bad_input "unexpected app release tag: $1"
    [[ -n $2 ]] || bad_input "OUT_DIR must not be empty"
    mkdir -p "$2"
    run_app_helper fetch-web "$1" "$(native_path "$2")"
    ;;
esac
