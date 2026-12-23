#!/usr/bin/env bash
# 兩條版本線（core 執行內核、app 用戶端）的規劃、取號、查版、轉正發佈與保留清理。
#
# 子命令：
#   scripts/release-number.sh plan <commit> [--ref-type branch|tag] [--ref-name NAME] [--line core|app|both] [--channel preview|dev|stable]
#   scripts/release-number.sh plan <commit> --status [text|kv] [--channel preview|dev|stable]
#     只讀：列出兩條線最新已發佈的版本、有沒有未發佈的改動、建議的下一個標籤（kv 給腳本讀）。
#   scripts/release-number.sh reserve <core|app> <preview|stable> <commit> [--version VER] [--platforms CSV] [--min-core VER] [--since-commit SHA] [--meta-out PATH] [--pushed-tag]
#   scripts/release-number.sh find-for-commit <core|app> <commit> [--tag TAG] [--platform PLAT]
#   scripts/release-number.sh fetch-web <tag|auto> <out_dir> [--channel preview|stable]
#   scripts/release-number.sh publish <core|app> <tag> [--commit SHA]
#   scripts/release-number.sh prune <core|app> [--keep N]
#
# 版本號已由推送的標籤決定時，以 reserve --version 指定（預覽版與正式版都可以），已存在的標籤不改。
# 另加 --pushed-tag 時標籤必須已由人推送，不補建；同名的草稿要是同一個提交建立的才沿用。
# 提交帶著 release-source.json（公開倉庫）時，plan 另核對建置號與後端版本號沒有倒退。
#
# 環境：GH_TOKEN、GITHUB_REPOSITORY、TAP_CODE_TARGET_REPO（跨倉優先）、
#       GITHUB_API_URL、GITHUB_UPLOADS_URL（測試用假伺服器）。
# 認證與代理：全程透過 curl -q -K <0600 權杖檔> 呼叫 GitHub API（正確解碼代理 %40，不把權杖放進命令列參數）。
# 下載附件：API 的附件網址加 Accept: application/octet-stream 時 GitHub 回 302 轉到物件儲存，只有這種下載跟隨轉址
# （-L --max-redirs 5）；權杖在 -K 設定檔的 header 裡，curl 不會帶到轉址後的主機或埠（要 curl 7.83.0 以上，啟動下載前檢查）。
# 一般 API 呼叫不跟隨轉址，免得 POST、PATCH 被轉址後重送。描述檔在 Release 上卻讀不到時一律失敗並印出 HTTP 狀態碼。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
caller_pwd=$PWD
posix_path() {
  local p=$1
  if command -v cygpath >/dev/null 2>&1; then
    case $p in
      [A-Za-z]:/* | [A-Za-z]:\\*) p=$(cygpath -u "$p") ;;
    esac
  fi
  printf '%s\n' "$p"
}
resolve_repo_root() {
  local cand=''
  if [[ -n ${TAP_CODE_RELEASE_SRC:-} ]]; then
    cand=$(posix_path "$TAP_CODE_RELEASE_SRC")
  elif git -C "$here/.." rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$here/..
  elif [[ -n ${GITHUB_WORKSPACE:-} ]]; then
    local ws
    ws=$(posix_path "$GITHUB_WORKSPACE")
    if git -C "$ws" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      cand=$ws
    fi
  fi
  if [[ -z $cand ]] && git -C "$caller_pwd" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$caller_pwd
  fi
  if [[ -n $cand ]]; then
    (cd "$cand" 2>/dev/null && pwd -P) || printf '%s\n' "$cand"
  else
    printf '%s\n' "$here/.."
  fi
}
REPO_ROOT=$(resolve_repo_root)
cd "$REPO_ROOT"

REPO=${TAP_CODE_TARGET_REPO:-${GITHUB_REPOSITORY:-}}
: "${GH_TOKEN:?}" "${REPO:?}"
API=${GITHUB_API_URL:-https://api.github.com}
UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}

TMP_BASE=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
if command -v cygpath >/dev/null 2>&1; then
  TMP_BASE=$(cygpath -u "$TMP_BASE")
fi
native_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s\n' "$1"
  fi
}
WORK=$(mktemp -d "${TMP_BASE%/}/release-number.XXXXXX")
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

AUTH_CFG=$WORK/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)
AUTH_CFG=$(native_path "$AUTH_CFG")
WORK_NATIVE=$(native_path "$WORK")
HERE_NATIVE=$(native_path "$here")
BASH_BIN=${BASH:-bash}
if command -v cygpath >/dev/null 2>&1; then
  if [[ -f "${BASH_BIN}.exe" ]]; then
    BASH_BIN="${BASH_BIN}.exe"
  fi
  BASH_BIN=$(cygpath -w "$BASH_BIN")
fi

export TAP_RN_REPO="$REPO"
export TAP_RN_SOURCE_REPO="${GITHUB_REPOSITORY:-$REPO}"
export TAP_RN_API="$API"
export TAP_RN_UPLOADS="$UPLOADS"
export TAP_RN_AUTH_CFG="$AUTH_CFG"
export TAP_RN_WORK="$WORK_NATIVE"
export TAP_RN_HERE="$HERE_NATIVE"
export TAP_RN_BASH="$BASH_BIN"
export TAP_RN_REPO_ROOT="$(native_path "$REPO_ROOT")"
export TAP_CODE_RELEASE_SRC="$REPO_ROOT"

# 不用 exec：bash 要留著，結束時由上面的 trap 刪掉放權杖設定檔的暫存目錄（exec 之後 trap 就不會執行）。
node - "$@" <<'NODE'
'use strict';
const { execFileSync } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const REPO = process.env.TAP_RN_REPO;
const SOURCE_REPO = process.env.TAP_RN_SOURCE_REPO;
const CROSS_REPO = REPO !== SOURCE_REPO;
const API = process.env.TAP_RN_API.replace(/\/+$/, '');
const UPLOADS = process.env.TAP_RN_UPLOADS.replace(/\/+$/, '');
const AUTH_CFG = process.env.TAP_RN_AUTH_CFG;
const WORK = process.env.TAP_RN_WORK;
const HERE = process.env.TAP_RN_HERE;
const BASH_BIN = process.env.TAP_RN_BASH || 'bash';
const REPO_ROOT = process.env.TAP_RN_REPO_ROOT;

const CORE_PLATFORMS = ['linux-x64', 'macos-arm64', 'windows-x64'];
const APP_PLATFORMS = ['web', 'ios', 'macos', 'android', 'windows'];
const CLIENT_FILES = {
  ios: 'ios-unsigned.ipa',
  macos: 'macos-unsigned.dmg',
  android: 'android-arm64.apk',
  windows: 'windows-x64-unsigned.zip',
};

function fail(msg) {
  process.stderr.write(`release-number: ${msg}\n`);
  process.exit(1);
}

// 跟隨轉址時權杖不能帶到別的主機：curl 7.58.0 起轉到別的主機、7.83.0 起轉到同主機的別的埠或協定，都不再送
// -H 與 -K 設定檔裡的 Authorization（CVE-2018-1000007、CVE-2022-27776）。不用 --location-trusted。
const MIN_CURL_FOR_REDIRECTS = [7, 83, 0];
let curlChecked = false;
function requireCurlForRedirects() {
  if (curlChecked) return;
  let text = '';
  try {
    text = execFileSync('curl', ['-q', '--version'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  } catch {}
  const m = /^curl (\d+)\.(\d+)\.(\d+)/.exec(text);
  const have = m ? m.slice(1, 4).map(Number) : null;
  const older = (a, b) => a[0] - b[0] || a[1] - b[1] || a[2] - b[2];
  if (!have || older(have, MIN_CURL_FOR_REDIRECTS) < 0) {
    fail(
      `curl ${have ? have.join('.') : '(unknown version)'} may send the token to the asset download host; ` +
        `need ${MIN_CURL_FOR_REDIRECTS.join('.')} or newer`,
    );
  }
  curlChecked = true;
}

let reqSeq = 0;
function curlRequest(method, url, { body, file, accept = 'application/vnd.github+json', contentType, follow = false } = {}) {
  const outPath = path.join(WORK, `resp-${++reqSeq}`);
  const args = ['-q', '-sS', '-o', outPath, '-w', '%{http_code}'];
  if (follow) {
    // 只有 GET 下載附件會跟隨轉址。
    if (method !== 'GET') fail(`refusing to follow redirects for ${method} ${url}`);
    requireCurlForRedirects();
    args.push('-L', '--max-redirs', '5');
  } else {
    args.push('-X', method);
  }
  args.push(
    '-K', AUTH_CFG,
    '-H', `Accept: ${accept}`,
    '-H', 'X-GitHub-Api-Version: 2022-11-28',
    '--connect-timeout', '15',
    '--max-time', '120',
  );
  let bodyPath = null;
  if (contentType) {
    args.push('-H', `Content-Type: ${contentType}`);
  }
  if (body !== undefined) {
    bodyPath = path.join(WORK, `body-${reqSeq}`);
    fs.writeFileSync(bodyPath, typeof body === 'string' ? body : JSON.stringify(body));
    args.push('--data-binary', `@${bodyPath}`);
  } else if (file) {
    args.push('--data-binary', `@${file}`);
  }
  args.push(url);
  let status = 0;
  try {
    const raw = execFileSync('curl', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
    status = Number.parseInt(raw, 10) || 0;
  } catch (e) {
    // curl 失敗（例如轉址超過 --max-redirs）時 -w 仍印出最後一跳的狀態碼；連不上是 000。
    status = Number.parseInt(String((e && e.stdout) || '').trim(), 10) || 0;
  }
  const buf = fs.existsSync(outPath) ? fs.readFileSync(outPath) : Buffer.alloc(0);
  try { fs.unlinkSync(outPath); } catch {}
  if (bodyPath) { try { fs.unlinkSync(bodyPath); } catch {} }
  return { status, buf, text: buf.toString('utf8') };
}

function api(method, apiPath, body) {
  const url = `${API}${apiPath}`;
  const res = curlRequest(method, url, {
    body,
    contentType: body !== undefined ? 'application/json' : undefined,
  });
  let json = null;
  if (res.text) {
    try { json = JSON.parse(res.text); } catch {}
  }
  return { status: res.status, json, text: res.text };
}

// 下載一個附件（跟隨 GitHub 轉到物件儲存的 302）。回 { status, buf }：status 是最後一跳的 HTTP 狀態碼，連不上是 0。
// 連不上、429、5xx 時重試（TAP_CODE_HTTP_RETRIES 次，預設 3；間隔 TAP_CODE_RETRY_DELAY 秒，預設 2）。
const HTTP_RETRIES = Math.max(1, Number.parseInt(process.env.TAP_CODE_HTTP_RETRIES || '3', 10) || 3);
const RETRY_DELAY = Math.max(0, Number.parseInt(process.env.TAP_CODE_RETRY_DELAY ?? '2', 10) || 0);
function sleepSeconds(sec) {
  if (sec > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, sec * 1000);
}
function downloadAsset(assetUrl) {
  let res = null;
  for (let attempt = 1; attempt <= HTTP_RETRIES; attempt++) {
    res = curlRequest('GET', assetUrl, { accept: 'application/octet-stream', follow: true });
    const transient = res.status === 0 || res.status === 429 || res.status >= 500;
    if (!transient || attempt === HTTP_RETRIES) break;
    process.stderr.write(`release-number: downloading ${assetUrl} got HTTP ${res.status} (attempt ${attempt}/${HTTP_RETRIES}), retrying\n`);
    sleepSeconds(RETRY_DELAY);
  }
  return res;
}
function httpStatusText(status) {
  return status ? `HTTP ${status}` : 'no HTTP response';
}

function parseNumber(text) {
  if (!/^(0|[1-9][0-9]*)$/.test(text)) return null;
  return Number.parseInt(text, 10);
}

// 解析新格式版本號（對齊 server/src/update/releases.rs::Numbered::parse）：
// 正式版 aa.bb（排除 0.0）、預覽版 pre-aa.bb.cc、開發版 dev-aa.bb.cc（cc >= 1）。
function parseVersion(text) {
  if (typeof text !== 'string') return null;
  if (text.startsWith('pre-') || text.startsWith('dev-')) {
    const kind = text.startsWith('dev-') ? 'dev' : 'preview';
    const parts = text.slice(4).split('.');
    if (parts.length !== 3) return null;
    const major = parseNumber(parts[0]);
    const minor = parseNumber(parts[1]);
    const pre = parseNumber(parts[2]);
    if (major === null || minor === null || pre === null || pre <= 0) return null;
    return { major, minor, pre, isPreview: true, kind, base: `${major}.${minor}`, text };
  }
  const parts = text.split('.');
  if (parts.length !== 2) return null;
  const major = parseNumber(parts[0]);
  const minor = parseNumber(parts[1]);
  if (major === null || minor === null || (major === 0 && minor === 0)) return null;
  return { major, minor, pre: null, isPreview: false, kind: 'stable', base: `${major}.${minor}`, text };
}

function parseTag(tag) {
  if (typeof tag !== 'string') return null;
  for (const line of ['core', 'app']) {
    if (tag.startsWith(`${line}-`)) {
      const ver = parseVersion(tag.slice(line.length + 1));
      if (ver) return { line, ver, tag };
    }
  }
  return null;
}

// 2.4 排序：回傳正數表示 a > b。
function cmpVer(a, b) {
  if (a.major !== b.major) return a.major - b.major;
  if (a.minor !== b.minor) return a.minor - b.minor;
  if (a.isPreview !== b.isPreview) return a.isPreview ? 1 : -1;
  if (a.isPreview && b.isPreview) return a.pre - b.pre;
  return 0;
}

function buildNameOf(versionText) {
  const v = parseVersion(versionText);
  if (!v) return '0.1.0';
  return v.isPreview ? `${v.major}.${v.minor}.${v.pre}` : `${v.major}.${v.minor}.0`;
}

function coreMetaName(ver) { return `tap-code-core-${ver}-release.json`; }
// 執行內核包的檔名：純執行內核是 tap-code-kernel-…（family=kernel），過渡格式與更早的是 tap-code-core-…。舊的更新器
// 與安裝腳本只認後者，會略過純執行內核、停在最近的過渡版本（見 scripts/package-release.sh 的 CORE_FORMAT_DEFAULT）。
function coreBundleName(ver, plat, family = 'core') {
  const ext = plat === 'windows-x64' ? 'zip' : 'tar.gz';
  return `tap-code-${family}-${ver}-${plat}.${ext}`;
}
function appMetaName(ver) { return `Tap-Code-${ver}-release.json`; }
function webBundleName(ver) { return `Tap-Code-${ver}-web.tar.gz`; }
function clientAssetName(ver, plat) {
  if (plat === 'web') return webBundleName(ver);
  return `Tap-Code-${ver}-${CLIENT_FILES[plat]}`;
}

function hasAsset(release, name) {
  return (release.assets || []).some((a) => a && a.name === name);
}
function findAsset(release, name) {
  return (release.assets || []).find((a) => a && a.name === name) || null;
}
// 這個平台在 Release 上完整（包與校驗碼都在）的執行內核包檔名，兩種都有時取純執行內核；都不完整時 null。
function corePlatformBundle(release, ver, plat) {
  for (const family of ['kernel', 'core']) {
    const b = coreBundleName(ver, plat, family);
    if (hasAsset(release, b) && hasAsset(release, `${b}.sha256`)) return b;
  }
  return null;
}
function hasPlatformAsset(line, release, ver, plat) {
  if (line === 'core') {
    return hasAsset(release, coreMetaName(ver)) && corePlatformBundle(release, ver, plat) !== null;
  }
  const f = clientAssetName(ver, plat);
  return hasAsset(release, appMetaName(ver)) && hasAsset(release, f) && hasAsset(release, `${f}.sha256`);
}

function listReleases(maxPages = 3) {
  const all = [];
  for (let page = 1; page <= maxPages; page++) {
    const res = api('GET', `/repos/${REPO}/releases?per_page=100&page=${page}`);
    if (res.status !== 200 || !Array.isArray(res.json)) {
      fail(`cannot list releases on ${REPO} (page ${page}, status ${res.status})`);
    }
    all.push(...res.json);
    if (res.json.length < 100) break;
  }
  return all;
}

function listLineTags(line) {
  const res = api('GET', `/repos/${REPO}/git/matching-refs/tags/${line}-`);
  if (res.status === 404) return [];
  if (res.status !== 200 || !Array.isArray(res.json)) {
    fail(`cannot list tags for ${line} on ${REPO} (${res.status})`);
  }
  return res.json
    .map((r) => (r && typeof r.ref === 'string' && r.ref.startsWith('refs/tags/') ? r.ref.slice('refs/tags/'.length) : null))
    .filter(Boolean);
}

// 讀 Release 的描述檔。Release 上沒有描述檔（或還沒傳完）時回 null；有描述檔卻下載不到或不是 JSON 時直接失敗，
// 不當成「找不到」：否則晚到的平台會默默略過、plan 會看錯指紋。
const metaCache = new Map();
function readReleaseMeta(line, release, ver) {
  const key = `${release.id}:${line}:${ver}`;
  if (metaCache.has(key)) return metaCache.get(key);
  const name = line === 'core' ? coreMetaName(ver) : appMetaName(ver);
  const asset = findAsset(release, name);
  if (!asset || !asset.url || (asset.state && asset.state !== 'uploaded')) {
    metaCache.set(key, null);
    return null;
  }
  const res = downloadAsset(asset.url);
  if (res.status !== 200) {
    fail(`cannot download ${name} from ${release.tag_name} (${httpStatusText(res.status)})`);
  }
  let parsed = null;
  try { parsed = JSON.parse(res.buf.toString('utf8')); } catch {}
  if (!parsed || typeof parsed !== 'object') {
    fail(`${name} on ${release.tag_name} is not a JSON object (HTTP 200, ${res.buf.length} bytes)`);
  }
  metaCache.set(key, parsed);
  return parsed;
}

// 首次由舊版單一 preview 標籤切換為雙線（core-pre-*／app-pre-*）時，尚無已發佈的 core-* 或 app-* Release；
// 若目標倉有凍結的舊 preview Release，讀取其 release.json 記錄的來源提交作為首版更新日誌起點。
function readLegacyPreviewCommit(releases) {
  const legacy = releases.find((r) => r && !r.draft && r.tag_name === 'preview');
  if (!legacy) return '';
  const asset = (legacy.assets || []).find(
    (a) =>
      a &&
      typeof a.name === 'string' &&
      /^tap-code-.+-release\.json$/.test(a.name) &&
      a.url &&
      (!a.state || a.state === 'uploaded'),
  );
  if (!asset) return '';
  const key = `${legacy.id}:legacy:${asset.name}`;
  if (!metaCache.has(key)) {
    const res = downloadAsset(asset.url);
    if (res.status !== 200) {
      metaCache.set(key, null);
      return '';
    }
    let parsed = null;
    try { parsed = JSON.parse(res.buf.toString('utf8')); } catch {}
    metaCache.set(key, parsed && typeof parsed === 'object' ? parsed : null);
  }
  const meta = metaCache.get(key);
  return typeof meta?.commit === 'string' ? meta.commit : '';
}

function runReleaseVersion(commit) {
  const scriptPath = path.join(HERE, 'release-version.sh').replace(/\\/g, '/');
  const out = execFileSync(BASH_BIN, [scriptPath, commit], {
    encoding: 'utf8',
    env: { ...process.env, TAP_CODE_RELEASE_SRC: REPO_ROOT },
  });
  const map = {};
  for (const line of out.split(/\r?\n/)) {
    const idx = line.indexOf('=');
    if (idx > 0) map[line.slice(0, idx)] = line.slice(idx + 1);
  }
  return map;
}

function checkFormalTagLocal(tag, commit) {
  const scriptPath = path.join(HERE, 'release-version.sh').replace(/\\/g, '/');
  execFileSync(BASH_BIN, [scriptPath, '--check-tag', tag, commit], {
    stdio: ['ignore', 'pipe', 'inherit'],
    env: { ...process.env, TAP_CODE_RELEASE_SRC: REPO_ROOT },
  });
}

// 透過 scripts/release-version.sh --filter-files 過濾屬於指定指紋種類的路徑（含已刪除路徑，共用唯一路徑定義）。
function filterFingerprintFiles(kindsCsv, relPaths) {
  if (!Array.isArray(relPaths) || relPaths.length === 0) return new Set();
  if (relPaths.some((p) => p.includes('\n') || p.includes('\r') || p.includes('\t'))) {
    throw new Error('unexpected control character in path');
  }
  const scriptPath = path.join(HERE, 'release-version.sh').replace(/\\/g, '/');
  const out = execFileSync(BASH_BIN, [scriptPath, '--filter-files', kindsCsv], {
    input: `${relPaths.join('\n')}\n`,
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
    env: { ...process.env, TAP_CODE_RELEASE_SRC: REPO_ROOT },
  });
  const matched = new Set();
  for (const line of out.split(/\r?\n/)) {
    if (line) matched.add(line);
  }
  return matched;
}

// 只認提交訊息最後一段的 git trailer `Release-Skip: true`（值不分大小寫；正文同文字或其他值皆不算）。
const releaseSkipCache = new Map();
function commitHasReleaseSkipTrailer(commitSha) {
  if (releaseSkipCache.has(commitSha)) return releaseSkipCache.get(commitSha);
  const msg = execFileSync('git', ['-C', REPO_ROOT, 'log', '-1', '--format=%B', commitSha], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
  });
  const trailers = execFileSync('git', ['-C', REPO_ROOT, 'interpret-trailers', '--parse'], {
    input: msg,
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'ignore'],
  });
  const values = [];
  for (const raw of trailers.split(/\r?\n/)) {
    const m = /^release-skip:\s*(.*)$/i.exec(raw);
    if (m) values.push(m[1].trim().toLowerCase());
  }
  const ok = values.length > 0 && values.every((v) => v === 'true');
  releaseSkipCache.set(commitSha, ok);
  return ok;
}

// 私有倉開發版（--channel dev）判斷某條線自最新已發佈基準提交至本次提交間，所有改到該線指紋檔案的提交是否都帶 Release-Skip: true。
// 找不到基準、基準非祖先、列不出指紋提交或任一 git 命令失敗時一律回傳 { skip: false }，照現狀發佈。
function checkLineReleaseSkip(baseCommitRaw, headCommitFull, kindsCsv) {
  try {
    if (!baseCommitRaw || typeof baseCommitRaw !== 'string') return { skip: false };
    const trimmedBase = baseCommitRaw.trim();
    if (!/^[0-9a-f]{7,40}$/i.test(trimmedBase)) return { skip: false };
    const baseFull = execFileSync(
      'git',
      ['-C', REPO_ROOT, 'rev-parse', '--verify', '--quiet', `${trimmedBase}^{commit}`],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
    ).trim();
    if (!baseFull || baseFull === headCommitFull) return { skip: false };
    execFileSync('git', ['-C', REPO_ROOT, 'merge-base', '--is-ancestor', baseFull, headCommitFull], {
      stdio: 'ignore',
    });

    const revOut = execFileSync(
      'git',
      ['-C', REPO_ROOT, 'rev-list', '--parents', `${baseFull}..${headCommitFull}`],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
    ).trim();
    if (!revOut) return { skip: false };

    const commitOrder = [];
    const pathToCommits = new Map();
    for (const row of revOut.split(/\r?\n/)) {
      if (!row) continue;
      const parts = row.trim().split(/\s+/);
      const sha = parts[0];
      const parents = parts.slice(1);
      commitOrder.push(sha);
      const diffArgs =
        parents.length >= 2
          ? ['-C', REPO_ROOT, 'diff-tree', '-c', '--no-commit-id', '--name-only', '-r', '-z', sha]
          : ['-C', REPO_ROOT, 'diff-tree', '--no-commit-id', '--name-only', '-r', '--root', '-z', sha];
      const rawPaths = execFileSync('git', diffArgs, {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      for (const p of rawPaths.split('\0')) {
        if (!p) continue;
        let set = pathToCommits.get(p);
        if (!set) {
          set = new Set();
          pathToCommits.set(p, set);
        }
        set.add(sha);
      }
    }
    if (pathToCommits.size === 0) return { skip: false };

    const matchedPaths = filterFingerprintFiles(kindsCsv, [...pathToCommits.keys()]);
    if (matchedPaths.size === 0) return { skip: false };

    const touchedSet = new Set();
    for (const p of matchedPaths) {
      for (const sha of pathToCommits.get(p) || []) touchedSet.add(sha);
    }
    const touchedCommits = commitOrder.filter((sha) => touchedSet.has(sha));
    if (touchedCommits.length === 0) return { skip: false };

    for (const sha of touchedCommits) {
      if (!commitHasReleaseSkipTrailer(sha)) return { skip: false };
    }
    return { skip: true, count: touchedCommits.length };
  } catch {
    return { skip: false };
  }
}

function resolveTagSha(sourceCommit) {
  if (!CROSS_REPO) return sourceCommit;
  const repoInfo = api('GET', `/repos/${REPO}`);
  if (repoInfo.status !== 200) fail(`cannot read target repository ${REPO} (${repoInfo.status})`);
  const branch = (repoInfo.json && repoInfo.json.default_branch) || 'main';
  let ref = api('GET', `/repos/${REPO}/git/ref/heads/${branch}`);
  if (ref.status === 404 || ref.status === 409) {
    const content = Buffer.from(
      '# Tap-Code Releases\n\n初始化发布仓库占位说明，待发布完成后自动同步完整说明与安装脚本。\n',
      'utf8',
    ).toString('base64');
    const initRes = api('PUT', `/repos/${REPO}/contents/README.md`, {
      message: 'Initialize release repository',
      content,
      branch,
    });
    if ((initRes.status === 200 || initRes.status === 201) && initRes.json?.commit?.sha) {
      return initRes.json.commit.sha;
    }
    ref = api('GET', `/repos/${REPO}/git/ref/heads/${branch}`);
  }
  if (ref.status !== 200 || !ref.json?.object?.sha) {
    fail(`target repository ${REPO} has no branch ${branch} (${ref.status})`);
  }
  return ref.json.object.sha;
}

function uploadMetaAsset(releaseId, release, fileName, jsonObj) {
  const existing = findAsset(release, fileName);
  if (existing) {
    const del = api('DELETE', `/repos/${REPO}/releases/assets/${existing.id}`);
    if (del.status !== 204 && del.status !== 404) {
      fail(`cannot delete old ${fileName} (${del.status})`);
    }
  }
  const tmpFile = path.join(WORK, `meta-${++reqSeq}.json`);
  fs.writeFileSync(tmpFile, JSON.stringify(jsonObj, null, 2) + '\n');
  const url = `${UPLOADS}/repos/${REPO}/releases/${releaseId}/assets?name=${encodeURIComponent(fileName)}`;
  const res = curlRequest('POST', url, { file: tmpFile, contentType: 'application/json' });
  try { fs.unlinkSync(tmpFile); } catch {}
  if (res.status !== 201) {
    fail(`cannot upload ${fileName} to release ${releaseId} (${res.status})`);
  }
}

const UTC8_OFFSET_MS = 8 * 3600 * 1000;
const TITLE_DATE_PREFIX_RE = /^(\d{4})-(\d{2})-(\d{2})\s+/;

function utc8DateFromMs(ms) {
  const d = new Date(ms + UTC8_OFFSET_MS);
  const y = String(d.getUTCFullYear()).padStart(4, '0');
  const m = String(d.getUTCMonth() + 1).padStart(2, '0');
  const day = String(d.getUTCDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

function parseIsoUtc8Date(iso) {
  if (typeof iso !== 'string') return '';
  let s = iso.trim();
  if (!s) return '';
  // 無時區標記的 ISO 時間一律按 UTC 解讀，避免受執行機器本地 TZ 影響。
  if (/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?$/.test(s)) s += 'Z';
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) return '';
  return utc8DateFromMs(ms);
}

function currentUtc8Date() {
  const fromEnv = parseIsoUtc8Date(process.env.TAP_CODE_RELEASE_NOW || '');
  return fromEnv || utc8DateFromMs(Date.now());
}

function extractTitleDate(name) {
  if (typeof name !== 'string') return '';
  const m = TITLE_DATE_PREFIX_RE.exec(name.trim());
  if (!m) return '';
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const day = Number(m[3]);
  const check = new Date(Date.UTC(y, mo - 1, day));
  if (check.getUTCFullYear() !== y || check.getUTCMonth() + 1 !== mo || check.getUTCDate() !== day) {
    return '';
  }
  return `${m[1]}-${m[2]}-${m[3]}`;
}

// 轉正或刷新說明時保留原標題的日期；舊標題沒有日期時以該 Release 的 created_at 換算成 UTC+8 日期。
function resolveReleaseDate(rel) {
  if (rel && typeof rel === 'object') {
    const fromName = extractTitleDate(rel.name);
    if (fromName) return fromName;
    const fromCreated = parseIsoUtc8Date(rel.created_at);
    if (fromCreated) return fromCreated;
  }
  return currentUtc8Date();
}

function releaseTitle(line, channel, ver, dateStr) {
  const date = dateStr || currentUtc8Date();
  const kindLabel = line === 'core' ? 'Tap Code Core' : 'Tap Code';
  const chLabel = channel === 'stable' ? '正式版' : (channel === 'dev' ? '开发版' : '预览版');
  const shownVer = channel === 'dev' ? String(ver).replace(/^(?:pre|dev)-/, '') : ver;
  return `${date} ${kindLabel} ${chLabel} ${shownVer}`;
}

function parseOpts(argv) {
  const pos = [];
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      const k = a.slice(2);
      const v = argv[i + 1];
      if (v === undefined || v.startsWith('--')) {
        opts[k] = 'true';
      } else {
        opts[k] = v;
        i++;
      }
    } else {
      pos.push(a);
    }
  }
  return { pos, opts };
}

function emit(obj) {
  for (const [k, v] of Object.entries(obj)) {
    process.stdout.write(`${k}=${v === undefined || v === null ? '' : v}\n`);
  }
}

function publishedOfLine(releases, line, { stableOnly = false } = {}) {
  return releases
    .filter((r) => r && !r.draft)
    .map((r) => ({ release: r, parsed: parseTag(r.tag_name) }))
    .filter((x) => x.parsed && x.parsed.line === line && (!stableOnly || !x.parsed.ver.isPreview))
    .sort((a, b) => cmpVer(b.parsed.ver, a.parsed.ver));
}

// 過渡版本：這個平台有舊檔名（tap-code-core-…）的完整包，描述檔記著 coreFormat=transition。舊的更新器與安裝腳本只
// 認舊檔名，會停在最近的過渡版本再由新程式升上來：清理時一定留著，發佈純執行內核前各平台也要先有一個。
function isCoreTransition(release, ver, plat) {
  const b = coreBundleName(ver, plat, 'core');
  if (!hasAsset(release, coreMetaName(ver)) || !hasAsset(release, b) || !hasAsset(release, `${b}.sha256`)) return false;
  const meta = readReleaseMeta('core', release, ver);
  return Boolean(meta) && meta.coreFormat === 'transition';
}
function hasOldCoreName(release, ver, plat) {
  const b = coreBundleName(ver, plat, 'core');
  return hasAsset(release, b) && hasAsset(release, `${b}.sha256`);
}
function latestCoreTransition(releases, plat, { stableOnly = false } = {}) {
  return publishedOfLine(releases, 'core', { stableOnly })
    .find((x) => isCoreTransition(x.release, x.parsed.ver.text, plat)) || null;
}

// 發佈純執行內核前的防呆：這個倉庫的每個平台都要已有發出的過渡版本（預覽版與正式版都算，舊的預覽頻道也看正式版）；
// 已有舊格式的正式版時，還要有過渡的正式版（舊的正式頻道只看正式版）。不然舊安裝找不到升得上去的版本。
function guardPureCore(releases) {
  const problems = [];
  for (const plat of CORE_PLATFORMS) {
    if (!latestCoreTransition(releases, plat)) {
      problems.push(`${plat}: no published transition core release`);
      continue;
    }
    const oldStable = publishedOfLine(releases, 'core', { stableOnly: true })
      .some((x) => hasOldCoreName(x.release, x.parsed.ver.text, plat));
    if (oldStable && !latestCoreTransition(releases, plat, { stableOnly: true })) {
      problems.push(`${plat}: stable releases use the old format but none is a transition release`);
    }
  }
  if (problems.length > 0) {
    fail(
      `refusing to publish a pure core release on ${REPO} (${problems.join('; ')}). ` +
        'Old updaters and install scripts only know the tap-code-core-… bundles and would have nothing to upgrade to: ' +
        'publish a transition release first (CORE_FORMAT_DEFAULT=transition in scripts/package-release.sh).',
    );
  }
}

function allOfLine(releases, line) {
  return releases
    .filter((r) => r)
    .map((r) => ({ release: r, parsed: parseTag(r.tag_name) }))
    .filter((x) => x.parsed && x.parsed.line === line)
    .sort((a, b) => cmpVer(b.parsed.ver, a.parsed.ver));
}

function commitMatches(metaCommit, fullSha, shortSha) {
  if (!metaCommit || typeof metaCommit !== 'string') return false;
  return metaCommit === shortSha || metaCommit === fullSha || fullSha.startsWith(metaCommit);
}

// ---------------------------------------------------------------------------
// 公開倉庫的 release-source.json：同步原始碼時由開發倉庫產生，記著建置號與後端版本號（公開倉庫的提交數不同，不能自己數）。
// ---------------------------------------------------------------------------
function hasLocalCommit(rev) {
  if (typeof rev !== 'string' || !/^[0-9a-f]{7,40}$/.test(rev)) return false;
  try {
    execFileSync('git', ['-C', REPO_ROOT, 'cat-file', '-e', `${rev}^{commit}`], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

function hasReleaseSource(commitFull) {
  try {
    execFileSync('git', ['-C', REPO_ROOT, 'cat-file', '-e', `${commitFull}:release-source.json`], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

// 核對這次的數字沒有比已發佈的小；用戶端內容變了時建置號要更大（不然已安裝的用戶端看不到更新）。沒有 release-source.json
// 時不檢查。最新一版的來源提交不在這裡的歷史裡，表示是改由公開倉庫發佈之前的版本：匯出會讓指紋不同，不能拿來判斷
// 內容有沒有變，這時只比大小。
function guardReleaseSource(commitFull, info, releases, publishApp) {
  if (!hasReleaseSource(commitFull)) return;
  const metas = (line) => publishedOfLine(releases, line)
    .map((x) => ({ tag: x.release.tag_name, meta: readReleaseMeta(line, x.release, x.parsed.ver.text) }))
    .filter((x) => x.meta);
  const cores = metas('core');
  const apps = metas('app');
  const highest = (items, field) => items.reduce((best, x) => {
    const value = parseNumber(String(x.meta[field] ?? ''));
    return value !== null && (!best || value > best.value) ? { tag: x.tag, value } : best;
  }, null);
  const appBuild = Number(info.app_build);
  const serverVersion = Number(info.server_version);
  const topApp = highest(apps, 'build');
  const topCore = highest(cores, 'serverVersion');
  if (topApp && appBuild < topApp.value) {
    fail(`release-source.json: appBuild ${appBuild} is lower than ${topApp.value} already published in ${topApp.tag}; sync the source again`);
  }
  if (topCore && serverVersion < topCore.value) {
    fail(`release-source.json: serverVersion ${serverVersion} is lower than ${topCore.value} already published in ${topCore.tag}; sync the source again`);
  }
  if (publishApp && apps[0] && topApp && hasLocalCommit(apps[0].meta.commit)) {
    const trees = apps[0].meta.trees || {};
    const changed = APP_PLATFORMS.filter((plat) => trees[plat] !== info[`${plat}_tree`]);
    if (changed.length > 0 && appBuild <= topApp.value) {
      fail(
        `release-source.json: the client changed since ${apps[0].tag} (${changed.join(', ')}) but appBuild is still ${appBuild}; ` +
          'installed clients would not see the update. Sync the source again',
      );
    }
  }
}

// 一條線的發佈狀態。內容有沒有改動以內容指紋跟最新已發佈的一版比；發正式版時跟最新的正式版比（同樣的內容可以由預覽版
// 轉成正式版）。沒有可比的一版、或它的來源提交不在這裡的歷史裡（改由公開倉庫發佈之前的版本），都當成有改動。
function lineStatus(line, releases, info, channel) {
  const stable = channel === 'stable';
  const platforms = line === 'core' ? CORE_PLATFORMS : APP_PLATFORMS;
  const all = publishedOfLine(releases, line);
  const target = publishedOfLine(releases, line, { stableOnly: stable })[0];
  const metaOf = (x) => (x ? readReleaseMeta(line, x.release, x.parsed.ver.text) : null);
  const meta = metaOf(target);
  const known = Boolean(meta) && hasLocalCommit(meta.commit);
  const same = line === 'core'
    ? meta?.coreTree === info.core_tree
    : platforms.every((plat) => (meta?.trees?.[plat] || (plat === 'web' ? meta?.webTree : '')) === info[`${plat}_tree`]);
  const base = all.find((x) => !x.parsed.ver.isPreview)?.parsed.ver.base || '0.0';
  const [major, minor] = base.split('.').map(Number);
  // 失敗過的標籤會留著，建議的號碼要避開。
  const used = [...listLineTags(line), ...all.map((x) => x.release.tag_name)].map((t) => parseTag(t)?.ver).filter(Boolean);
  const top = (list) => Math.max(0, ...list);
  const next = stable
    ? `${major}.${top([minor, ...used.filter((v) => !v.isPreview && v.major === major).map((v) => v.minor)]) + 1}`
    : `${channel === 'dev' ? 'dev' : 'pre'}-${base}.${top(used.filter((v) => v.isPreview && v.base === base).map((v) => v.pre)) + 1}`;
  return {
    newest: all[0]?.release.tag_name || '',
    newest_commit: metaOf(all[0])?.commit || '',
    latest: target?.release.tag_name || '',
    changed: known && same ? 'false' : 'true',
    missing: target ? platforms.filter((plat) => !hasPlatformAsset(line, target.release, target.parsed.ver.text, plat)).join(',') : '',
    since: known ? meta.commit : '',
    base,
    next: `${line}-${next}`,
  };
}

function printStatus(releases, info, channel, format) {
  const lines = ['core', 'app'].map((line) => [line, lineStatus(line, releases, info, channel)]);
  if (format === 'kv') {
    for (const [line, status] of lines) {
      emit(Object.fromEntries(Object.entries(status).map(([key, value]) => [`${line}_${key}`, value])));
    }
    return;
  }
  console.log(`| 版本线 | 最新已发布的${channel === 'stable' ? '正式版' : '版本'} | 未发布的改动 | 建议的标签 |\n| --- | --- | --- | --- |`);
  for (const [line, status] of lines) {
    const changed = status.changed === 'true' ? '有' : (status.missing ? `没有，但缺少 ${status.missing} 的附件` : '没有');
    const next = status.changed === 'true' || status.missing ? `\`${status.next}\`` : '无需发布';
    console.log(`| ${line === 'core' ? '执行内核' : '客户端'} | ${status.latest || '尚未发布'} | ${changed} | ${next} |`);
  }
}

// ---------------------------------------------------------------------------
// plan：決定這次提交要發哪些線、哪些平台、網頁來源與 minCore。
// ---------------------------------------------------------------------------
function cmdPlan(pos, opts) {
  const commitInput = pos[0] || 'HEAD';
  const commitFull = execFileSync('git', ['-C', REPO_ROOT, 'rev-parse', '--verify', `${commitInput}^{commit}`], { encoding: 'utf8' }).trim();
  const info = runReleaseVersion(commitFull);
  const commitShort = info.commit;
  const refType = opts['ref-type'] || 'branch';
  const refName = opts['ref-name'] || '';
  const requestedLine = opts.line || 'both';
  const requestedChannel = opts.channel || (refType === 'tag' ? 'stable' : 'preview');
  const forcePublish = opts.force === 'true';
  const allowedCorePlatforms = opts['only-core-platforms']
    ? CORE_PLATFORMS.filter((p) => opts['only-core-platforms'].split(',').map((s) => s.trim()).includes(p))
    : [...CORE_PLATFORMS];
  const allowedAppPlatforms = opts['only-app-platforms']
    ? APP_PLATFORMS.filter((p) => opts['only-app-platforms'].split(',').map((s) => s.trim()).includes(p))
    : [...APP_PLATFORMS];

  const releases = listReleases(3);
  const pubCore = publishedOfLine(releases, 'core', { stableOnly: requestedChannel === 'stable' });
  const pubCoreAll = publishedOfLine(releases, 'core', { stableOnly: false });
  const pubCoreStable = publishedOfLine(releases, 'core', { stableOnly: true });
  const pubApp = publishedOfLine(releases, 'app', { stableOnly: requestedChannel === 'stable' });
  const pubAppAll = publishedOfLine(releases, 'app', { stableOnly: false });
  const pubAppStable = publishedOfLine(releases, 'app', { stableOnly: true });

  if (opts.status) {
    printStatus(releases, info, requestedChannel, opts.status);
    return;
  }

  // 跨倉發佈使用目標倉自己的正式版基準號（aa.bb），不受來源倉本機 git tag 影響。
  const effectiveCoreBase = CROSS_REPO ? (pubCoreStable[0]?.parsed.ver.base || '0.0') : info.core_base;
  const effectiveAppBase = CROSS_REPO ? (pubAppStable[0]?.parsed.ver.base || '0.0') : info.app_base;

  // 若先前最新已發出 core 的 serverTree 與本次相同，沿用其 serverVersion，避免無謂重編。
  let serverVersion = info.server_version;
  for (const item of pubCoreAll) {
    const meta = readReleaseMeta('core', item.release, item.parsed.ver.text);
    if (meta && meta.serverTree === info.server_tree && /^\d+$/.test(String(meta.serverVersion || ''))) {
      serverVersion = String(meta.serverVersion);
      break;
    }
  }

  let publishCore = false;
  let publishApp = false;
  let corePlatforms = [];
  let appPlatforms = [];
  let coreFormalVer = '';
  let appFormalVer = '';
  let coreSinceCommit = '';
  let appSinceCommit = '';

  if (requestedChannel === 'stable') {
    if (refType === 'tag' && refName) {
      checkFormalTagLocal(refName, commitFull);
      const pt = parseTag(refName);
      if (!pt || pt.ver.isPreview) fail(`invalid formal tag: ${refName}`);
      if (pt.line === 'core') {
        publishCore = true;
        coreFormalVer = pt.ver.text;
        corePlatforms = [...CORE_PLATFORMS];
        // 若同一個提交也打了 app-aa.bb 正式版標籤，一併標記。
        if (info.app_exact) {
          appFormalVer = info.app_exact.slice('app-'.length);
        }
      } else {
        publishApp = true;
        appFormalVer = pt.ver.text;
        appPlatforms = [...APP_PLATFORMS];
      }
    } else {
      // 手動跨倉（如 release-public.yml）指定 --channel stable --line core|app|both --core-version / --app-version。
      if (requestedLine === 'core' || requestedLine === 'both') {
        coreFormalVer = opts['core-version'] || (info.core_exact ? info.core_exact.slice('core-'.length) : '');
        if (!parseVersion(coreFormalVer) || parseVersion(coreFormalVer).isPreview) {
          fail(`stable core release requires formal version aa.bb (got: ${coreFormalVer})`);
        }
        publishCore = true;
        corePlatforms = [...allowedCorePlatforms];
      }
      if (requestedLine === 'app' || requestedLine === 'both') {
        appFormalVer = opts['app-version'] || (info.app_exact ? info.app_exact.slice('app-'.length) : '');
        if (!parseVersion(appFormalVer) || parseVersion(appFormalVer).isPreview) {
          fail(`stable app release requires formal version aa.bb (got: ${appFormalVer})`);
        }
        publishApp = true;
        appPlatforms = [...allowedAppPlatforms];
      }
    }
    if (pubCore.length > 0) {
      const m = readReleaseMeta('core', pubCore[0].release, pubCore[0].parsed.ver.text);
      coreSinceCommit = m?.commit || '';
    }
    if (pubApp.length > 0) {
      const m = readReleaseMeta('app', pubApp[0].release, pubApp[0].parsed.ver.text);
      appSinceCommit = m?.commit || '';
    }
  } else {
    // 預覽版／開發版：照設計 2.2 比對「各自最新一版」的指紋。
    const wantCore = requestedLine === 'core' || requestedLine === 'both';
    const wantApp = requestedLine === 'app' || requestedLine === 'both';
    // Release-Skip: true 只適用私有倉分支推送的開發版（--channel dev），正式版、跨倉、強制發佈與同提交重跑一律忽略。
    const allowReleaseSkip = !CROSS_REPO && refType === 'branch' && requestedChannel === 'dev' && !forcePublish;
    let coreSkippedByMarker = false;
    let coreSkipCount = 0;
    let appSkippedByMarker = false;
    let appSkipCount = 0;

    // 先看同提交是否已有 draft／Release（同一提交重跑時沿用）。
    const existingCoreSameCommit = allOfLine(releases, 'core').find((x) => {
      const m = readReleaseMeta('core', x.release, x.parsed.ver.text);
      return m && commitMatches(m.commit, commitFull, commitShort);
    });
    const existingAppSameCommit = allOfLine(releases, 'app').find((x) => {
      const m = readReleaseMeta('app', x.release, x.parsed.ver.text);
      return m && commitMatches(m.commit, commitFull, commitShort);
    });

    if (wantCore) {
      const latestCoreWithLinux = pubCoreAll.find((x) => hasPlatformAsset('core', x.release, x.parsed.ver.text, 'linux-x64'));
      const latestCoreMeta = latestCoreWithLinux
        ? readReleaseMeta('core', latestCoreWithLinux.release, latestCoreWithLinux.parsed.ver.text)
        : null;
      if (latestCoreMeta && !commitMatches(latestCoreMeta.commit, commitFull, commitShort)) {
        coreSinceCommit = latestCoreMeta.commit || '';
      } else if (pubCoreAll.length > 1) {
        const prevM = readReleaseMeta('core', pubCoreAll[1].release, pubCoreAll[1].parsed.ver.text);
        coreSinceCommit = prevM?.commit || '';
      } else if (pubCoreAll.length === 0) {
        const legacyCommit = readLegacyPreviewCommit(releases);
        if (legacyCommit && !commitMatches(legacyCommit, commitFull, commitShort)) {
          coreSinceCommit = legacyCommit;
        }
      }
      if (existingCoreSameCommit) {
        publishCore = true;
        corePlatforms = [...allowedCorePlatforms];
      } else if (forcePublish) {
        publishCore = true;
        corePlatforms = [...allowedCorePlatforms];
      } else {
        // 任一執行內核平台缺少與當前 coreTree 相符的已發佈附件時，一併重發新版補齊（2.2 節）。
        const missingCorePlatform = allowedCorePlatforms.some((plat) => {
          const latestForPlat = pubCoreAll.find((x) => hasPlatformAsset('core', x.release, x.parsed.ver.text, plat));
          if (!latestForPlat) return true;
          const m = readReleaseMeta('core', latestForPlat.release, latestForPlat.parsed.ver.text);
          return !m || m.coreTree !== info.core_tree;
        });
        if (!latestCoreMeta || latestCoreMeta.coreTree !== info.core_tree || missingCorePlatform) {
          const latestPubCore = pubCoreAll[0] || null;
          const latestPubCoreMeta = latestPubCore
            ? readReleaseMeta('core', latestPubCore.release, latestPubCore.parsed.ver.text)
            : null;
          const baselineCoreComplete =
            Boolean(latestPubCoreMeta?.coreTree) &&
            allowedCorePlatforms.every((plat) => {
              const latestForPlat = pubCoreAll.find((x) => hasPlatformAsset('core', x.release, x.parsed.ver.text, plat));
              if (!latestForPlat) return false;
              const m = readReleaseMeta('core', latestForPlat.release, latestForPlat.parsed.ver.text);
              return Boolean(m && m.coreTree === latestPubCoreMeta.coreTree);
            });
          const skipRes =
            allowReleaseSkip &&
            baselineCoreComplete &&
            latestPubCoreMeta.coreTree !== info.core_tree
              ? checkLineReleaseSkip(latestPubCoreMeta.commit, commitFull, 'core')
              : { skip: false };
          if (skipRes.skip) {
            coreSkippedByMarker = true;
            coreSkipCount = skipRes.count;
          } else {
            publishCore = true;
            corePlatforms = [...allowedCorePlatforms];
          }
        }
      }
    }

    if (wantApp) {
      if (pubAppAll.length > 0) {
        const latestAppMeta = readReleaseMeta('app', pubAppAll[0].release, pubAppAll[0].parsed.ver.text);
        if (latestAppMeta && !commitMatches(latestAppMeta.commit, commitFull, commitShort)) {
          appSinceCommit = latestAppMeta.commit || '';
        } else if (pubAppAll.length > 1) {
          const prevM = readReleaseMeta('app', pubAppAll[1].release, pubAppAll[1].parsed.ver.text);
          appSinceCommit = prevM?.commit || '';
        }
      } else {
        const legacyCommit = readLegacyPreviewCommit(releases);
        if (legacyCommit && !commitMatches(legacyCommit, commitFull, commitShort)) {
          appSinceCommit = legacyCommit;
        }
      }
      if (existingAppSameCommit) {
        const m = readReleaseMeta('app', existingAppSameCommit.release, existingAppSameCommit.parsed.ver.text);
        publishApp = true;
        const basePlats = Array.isArray(m?.platforms) && m.platforms.length > 0 ? m.platforms : [...allowedAppPlatforms];
        appPlatforms = basePlats.filter((p) => allowedAppPlatforms.includes(p));
        if (appPlatforms.length === 0) appPlatforms = [...allowedAppPlatforms];
      } else if (forcePublish) {
        publishApp = true;
        appPlatforms = [...allowedAppPlatforms];
      } else {
        // 用戶端是同一套程式碼：任何一個平台的指紋跟「有它附件的最新一版」不同（或還沒有任何一版有它的附件），
        // 這一版就五個平台都建，Release 頁不會只有部分平台。各平台的指紋照舊寫進描述檔，只用來判斷要不要出版。
        const changed = allowedAppPlatforms.some((plat) => {
          const latestForPlat = pubAppAll.find((x) => hasPlatformAsset('app', x.release, x.parsed.ver.text, plat));
          if (!latestForPlat) return true;
          const m = readReleaseMeta('app', latestForPlat.release, latestForPlat.parsed.ver.text);
          const prevTree = m?.trees?.[plat] || (plat === 'web' ? m?.webTree : null);
          return !prevTree || prevTree !== info[`${plat}_tree`];
        });
        if (changed) {
          const latestPubApp = pubAppAll[0] || null;
          const latestPubAppMeta = latestPubApp
            ? readReleaseMeta('app', latestPubApp.release, latestPubApp.parsed.ver.text)
            : null;
          const appTreeOf = (meta, plat) => meta?.trees?.[plat] || (plat === 'web' ? meta?.webTree : null);
          const baselineAppComplete =
            Boolean(latestPubAppMeta) &&
            allowedAppPlatforms.every((plat) => {
              const baseTree = appTreeOf(latestPubAppMeta, plat);
              if (!baseTree) return false;
              const latestForPlat = pubAppAll.find((x) => hasPlatformAsset('app', x.release, x.parsed.ver.text, plat));
              if (!latestForPlat) return false;
              const pm = readReleaseMeta('app', latestForPlat.release, latestForPlat.parsed.ver.text);
              return appTreeOf(pm, plat) === baseTree;
            });
          const appFingerprintChanged =
            Boolean(latestPubAppMeta) &&
            allowedAppPlatforms.some((plat) => appTreeOf(latestPubAppMeta, plat) !== info[`${plat}_tree`]);
          const skipRes =
            allowReleaseSkip && baselineAppComplete && appFingerprintChanged
              ? checkLineReleaseSkip(latestPubAppMeta.commit, commitFull, allowedAppPlatforms.join(','))
              : { skip: false };
          if (skipRes.skip) {
            appSkippedByMarker = true;
            appSkipCount = skipRes.count;
          } else {
            appPlatforms = [...allowedAppPlatforms];
          }
        }
        publishApp = appPlatforms.length > 0;
      }
    }

    // 用戶端線要發佈，但目前 coreTree 尚無相符的已發佈執行內核時，執行內核必須一起發佈，否則 minCore 無法解析。
    if (coreSkippedByMarker && publishApp) {
      const matchingCore = pubCoreAll.find((x) => {
        const m = readReleaseMeta('core', x.release, x.parsed.ver.text);
        return m && m.coreTree === info.core_tree;
      });
      if (!matchingCore) {
        coreSkippedByMarker = false;
        publishCore = true;
        corePlatforms = [...allowedCorePlatforms];
        process.stderr.write(
          `release-number: publishing core dev release together with app (no published core release matches coreTree ${info.core_tree})\n`,
        );
      }
    }
    if (coreSkippedByMarker) {
      process.stderr.write(
        `release-number: skipping core dev release (${coreSkipCount} commit(s) marked Release-Skip: true)\n`,
      );
    }
    if (appSkippedByMarker) {
      process.stderr.write(
        `release-number: skipping app dev release (${appSkipCount} commit(s) marked Release-Skip: true)\n`,
      );
    }
  }

  // 計算 app 的 minCore（4.3、2.5 與 3.6 公開倉換號）：
  let appMinCore = '';
  if (publishApp) {
    if (requestedChannel === 'stable') {
      // 2.5／3.6：優先使用本次同發的 coreFormalVer 或目標倉已有相同 coreTree 的正式版 core；
      // 只有同倉同提交雙標籤（refType=tag 且非跨倉）才退回本機 core_exact。
      if (publishCore && coreFormalVer) {
        appMinCore = coreFormalVer;
      } else {
        const matchingStableCore = pubCoreStable.find((x) => {
          const m = readReleaseMeta('core', x.release, x.parsed.ver.text);
          return m && m.coreTree === info.core_tree;
        });
        if (matchingStableCore) {
          appMinCore = matchingStableCore.parsed.ver.text;
        } else if (!CROSS_REPO && refType === 'tag' && info.core_exact) {
          appMinCore = info.core_exact.slice('core-'.length);
        } else {
          fail(
            `formal app release on ${REPO} requires a formal core release with matching coreTree (${info.core_tree}); publish core first`,
          );
        }
      }
    } else if (publishCore) {
      appMinCore = 'PENDING_CORE';
    } else {
      const matchingCore = pubCoreAll.find((x) => {
        const m = readReleaseMeta('core', x.release, x.parsed.ver.text);
        return m && m.coreTree === info.core_tree;
      });
      if (!matchingCore) {
        fail(
          `no published core release on ${REPO} matches coreTree ${info.core_tree}; publish core first before publishing app`,
        );
      }
      appMinCore = matchingCore.parsed.ver.text;
    }
  }

  // 執行內核包的格式（scripts/package-release.sh 的開關）：transition 包再帶一份網頁版（3.4 與 2.5），pure 是純內核。
  const coreFormat = readCoreFormat();
  const buildWeb = publishApp && appPlatforms.includes('web');
  let coreWebSource = 'none';
  let coreWebTag = '';
  let coreWebVersion = '';
  if (publishCore) {
    // 安裝腳本裝正式版時只找正式版的網頁包，預覽版找同一頻道的：執行內核包不帶網頁版（pure），或要沿用已發出的
    // 網頁版（transition）時，同一頻道都要已經有一份網頁包，不然全新安裝找不到可裝的網頁版。
    const webCandidates = requestedChannel === 'stable'
      ? publishedOfLine(releases, 'app', { stableOnly: true })
      : pubAppAll;
    const latestWeb = buildWeb
      ? null
      : webCandidates.find((x) => hasPlatformAsset('app', x.release, x.parsed.ver.text, 'web'));
    if (coreFormat === 'transition') {
      if (buildWeb) {
        coreWebSource = 'current';
      } else if (latestWeb) {
        coreWebSource = 'reuse';
        coreWebTag = latestWeb.release.tag_name;
        coreWebVersion = latestWeb.parsed.ver.text;
      } else if (requestedChannel === 'stable') {
        fail(`stable core release requires an existing formal app web bundle (or publish the app line with web in the same run)`);
      } else {
        // 預覽版尚無可沿用的網頁包：這一次另建一份放進執行內核包。
        coreWebSource = 'current';
      }
    } else if (!buildWeb && !latestWeb) {
      fail(
        requestedChannel === 'stable'
          ? `stable core release requires an existing formal app web bundle on ${REPO} (or publish the app line with web in the same run): install.sh installs the web client separately`
          : `core release requires a published app web bundle on ${REPO} (or publish the app line with web in the same run): install.sh installs the web client separately`,
      );
    }
  }

  if (publishCore && coreFormat === 'pure') guardPureCore(releases);

  guardReleaseSource(commitFull, info, releases, publishApp);

  emit({
    commit_full: commitFull,
    commit: commitShort,
    channel: requestedChannel,
    publish_core: publishCore ? 'true' : 'false',
    publish_app: publishApp ? 'true' : 'false',
    build_web: (buildWeb || coreWebSource === 'current') ? 'true' : 'false',
    core_format: coreFormat,
    core_platforms: corePlatforms.join(','),
    app_platforms: appPlatforms.join(','),
    core_formal_version: coreFormalVer,
    app_formal_version: appFormalVer,
    core_base: effectiveCoreBase,
    app_base: effectiveAppBase,
    core_tree: info.core_tree,
    server_tree: info.server_tree,
    server_version: serverVersion,
    app_build: info.app_build,
    web_tree: info.web_tree,
    ios_tree: info.ios_tree,
    macos_tree: info.macos_tree,
    android_tree: info.android_tree,
    windows_tree: info.windows_tree,
    app_min_core: appMinCore,
    core_web_source: coreWebSource,
    core_web_tag: coreWebTag,
    core_web_version: coreWebVersion,
    core_since_commit: coreSinceCommit,
    app_since_commit: appSinceCommit,
  });
}

// ---------------------------------------------------------------------------
// reserve：取號（2.3）並建立 draft Release 與初始版本資訊 JSON。
// ---------------------------------------------------------------------------
function cmdReserve(pos, opts) {
  const line = pos[0];
  const channel = pos[1];
  const commitInput = pos[2];
  if (!['core', 'app'].includes(line) || !['preview', 'dev', 'stable'].includes(channel) || !commitInput) {
    fail('usage: release-number.sh reserve <core|app> <preview|dev|stable> <commit> [options]');
  }
  const commitFull = execFileSync('git', ['-C', REPO_ROOT, 'rev-parse', '--verify', `${commitInput}^{commit}`], { encoding: 'utf8' }).trim();
  const info = runReleaseVersion(commitFull);
  const commitShort = info.commit;
  const platforms = (opts.platforms || (line === 'core' ? CORE_PLATFORMS.join(',') : APP_PLATFORMS.join(',')))
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const minCore = opts['min-core'] || '';
  const sinceCommit = opts['since-commit'] || '';
  const base = opts.base || (line === 'core' ? info.core_base : info.app_base);
  const pushedTag = opts['pushed-tag'] === 'true';
  if (pushedTag && !opts.version) fail('--pushed-tag requires --version');

  for (let attempt = 1; attempt <= 5; attempt++) {
    const releases = listReleases(3);
    const lineReleases = allOfLine(releases, line);
    if (pushedTag && !listLineTags(line).includes(`${line}-${opts.version}`)) fail(`tag ${line}-${opts.version} does not exist on ${REPO}`);

    // 計算 serverVersion（沿用相同 serverTree 的數字）。
    let serverVersion = info.server_version;
    if (line === 'core') {
      for (const item of publishedOfLine(releases, 'core')) {
        const m = readReleaseMeta('core', item.release, item.parsed.ver.text);
        if (m && m.serverTree === info.server_tree && /^\d+$/.test(String(m.serverVersion || ''))) {
          serverVersion = String(m.serverVersion);
          break;
        }
      }
    }

    // 第 2 步：若已有同線 Release（含 draft）的 commit 是這個提交，沿用它的號。
    const sameCommit = lineReleases.find((x) => {
      if (channel === 'stable' && x.parsed.ver.isPreview) return false;
      if (channel !== 'stable' && !x.parsed.ver.isPreview) return false;
      if (opts.version && x.parsed.ver.text !== opts.version) return false;
      const m = readReleaseMeta(line, x.release, x.parsed.ver.text);
      return m && commitMatches(m.commit, commitFull, commitShort);
    });
    if (sameCommit) {
      const ver = sameCommit.parsed.ver.text;
      const tag = sameCommit.release.tag_name;
      const prevMeta = readReleaseMeta(line, sameCommit.release, ver) || {};
      const effMinCore = minCore || prevMeta.minCore || '';
      const effSince = sinceCommit || prevMeta.sinceCommit || '';
      const meta = buildInitialMeta(line, channel, ver, commitShort, info, serverVersion, platforms, effMinCore, effSince);
      if (sameCommit.release.draft) {
        uploadMetaAsset(sameCommit.release.id, sameCommit.release, line === 'core' ? coreMetaName(ver) : appMetaName(ver), meta);
      }
      if (opts['meta-out']) fs.writeFileSync(opts['meta-out'], JSON.stringify(meta, null, 2) + '\n');
      emit({
        line,
        tag,
        version: ver,
        build_name: buildNameOf(ver),
        release_id: sameCommit.release.id,
        reused: 'true',
      });
      return;
    }

    let ver = '';
    let tag = '';
    if (channel === 'stable' || opts.version) {
      ver = opts.version || (line === 'core' ? info.core_exact.slice('core-'.length) : info.app_exact.slice('app-'.length));
      const pv = parseVersion(ver);
      if (!pv || pv.isPreview !== (channel !== 'stable')) fail(`invalid ${channel === 'stable' ? 'formal' : 'preview'} version: ${ver}`);
      tag = `${line}-${ver}`;
      // 若同 tag 已有 draft（例如上次建 draft 但尚未寫進 meta），直接沿用。
      const existingDraft = releases.find((r) => r && r.draft && r.tag_name === tag);
      if (existingDraft) {
        // 到這裡表示描述檔記的不是這個提交，或上次還沒上傳描述檔就中斷；後者看建立草稿時記的提交。
        if (pushedTag && (readReleaseMeta(line, existingDraft, ver) || existingDraft.target_commitish !== commitFull)) {
          fail(`the draft release ${tag} was not created from ${commitShort}; delete it first`);
        }
        const meta = buildInitialMeta(line, channel, ver, commitShort, info, serverVersion, platforms, minCore, sinceCommit);
        uploadMetaAsset(existingDraft.id, existingDraft, line === 'core' ? coreMetaName(ver) : appMetaName(ver), meta);
        if (opts['meta-out']) fs.writeFileSync(opts['meta-out'], JSON.stringify(meta, null, 2) + '\n');
        emit({ line, tag, version: ver, build_name: buildNameOf(ver), release_id: existingDraft.id, reused: 'true' });
        return;
      }
      // 跨倉或尚未建 tag 時建立 tag（不覆蓋已存在）。
      const existingTags = listLineTags(line);
      if (!existingTags.includes(tag)) {
        const sha = resolveTagSha(commitFull);
        const mkTag = api('POST', `/repos/${REPO}/git/refs`, { ref: `refs/tags/${tag}`, sha });
        if (mkTag.status !== 201 && mkTag.status !== 422) {
          fail(`cannot create tag ${tag} (${mkTag.status})`);
        }
      }
    } else {
      // 預覽版：掃描這條線這個 base（aa.bb）底下的所有 tag 與 Release。
      const lineTags = listLineTags(line);
      const ccMap = new Map(); // cc -> { tag, releases: [], hasTag: bool }
      const addCc = (t) => {
        const pt = parseTag(t);
        if (!pt || pt.line !== line || !pt.ver.isPreview || pt.ver.base !== base) return null;
        if (!ccMap.has(pt.ver.pre)) ccMap.set(pt.ver.pre, { tag: t, releases: [], hasTag: false });
        return ccMap.get(pt.ver.pre);
      };
      for (const t of lineTags) {
        const e = addCc(t);
        if (e) e.hasTag = true;
      }
      for (const item of lineReleases) {
        const e = addCc(item.release.tag_name);
        if (e) e.releases.push(item.release);
      }

      let nextCc = 1;
      if (ccMap.size > 0) {
        const maxCc = Math.max(...ccMap.keys());
        const top = ccMap.get(maxCc);
        const hasPublished = top.releases.some((r) => !r.draft);
        if (!hasPublished) {
          // 第 3 步：最大號尚未發出（只有 draft 或只有孤兒 tag）且不是本提交 → 收回！絕不刪已發出版本。
          for (const dr of top.releases) {
            if (dr.draft) {
              const delR = api('DELETE', `/repos/${REPO}/releases/${dr.id}`);
              if (delR.status !== 204 && delR.status !== 404) {
                fail(`cannot reclaim draft release ${dr.id} (${delR.status})`);
              }
              process.stderr.write(`Reclaimed unpublished draft release ${dr.id} for ${top.tag}\n`);
            }
          }
          if (top.hasTag) {
            const delT = api('DELETE', `/repos/${REPO}/git/refs/tags/${top.tag}`);
            if (delT.status !== 204 && delT.status !== 404) {
              fail(`cannot reclaim tag ${top.tag} (${delT.status})`);
            }
            process.stderr.write(`Reclaimed unpublished tag ${top.tag}\n`);
          }
          nextCc = maxCc;
        } else {
          nextCc = maxCc + 1;
        }
      }
      // 標籤與附件檔名維持 pre-aa.bb.cc 線路格式（同时计入历史 dev-aa.bb.cc 序号），使所有已部署的旧版执行内核与
      // tap-code 部署脚本无需重装即可直接检测并一键更新；频道身份由 release.json 的 channel: "dev" 标记，标题与界面显示为「开发版 aa.bb.cc」。
      ver = `pre-${base}.${nextCc}`;
      tag = `${line}-${ver}`;

      // 第 4 步：建立不可覆蓋的 tag（被併發搶先回 422 時回到第 1 步重讀）。
      const sha = resolveTagSha(commitFull);
      const mkTag = api('POST', `/repos/${REPO}/git/refs`, { ref: `refs/tags/${tag}`, sha });
      if (mkTag.status === 422) {
        process.stderr.write(`Tag ${tag} was taken concurrently (attempt ${attempt}/5); rereading\n`);
        continue;
      }
      if (mkTag.status !== 201) {
        fail(`cannot create tag ${tag} (${mkTag.status})`);
      }
    }

    const createRes = api('POST', `/repos/${REPO}/releases`, {
      tag_name: tag,
      name: releaseTitle(line, channel, ver),
      body: '',
      prerelease: channel !== 'stable',
      draft: true,
      make_latest: 'false',
      ...(pushedTag ? { target_commitish: commitFull } : {}),
    });
    if (createRes.status !== 201 || !createRes.json?.id) {
      fail(`cannot create draft release for ${tag} (${createRes.status})`);
    }
    const meta = buildInitialMeta(line, channel, ver, commitShort, info, serverVersion, platforms, minCore, sinceCommit);
    uploadMetaAsset(createRes.json.id, createRes.json, line === 'core' ? coreMetaName(ver) : appMetaName(ver), meta);
    if (opts['meta-out']) fs.writeFileSync(opts['meta-out'], JSON.stringify(meta, null, 2) + '\n');
    emit({
      line,
      tag,
      version: ver,
      build_name: buildNameOf(ver),
      release_id: createRes.json.id,
      reused: 'false',
    });
    return;
  }
  fail(`could not reserve a number for ${line} after 5 attempts due to concurrent updates`);
}

// 執行內核包的格式：問 package-release.sh（唯一的開關在那裡，TAP_CODE_CORE_FORMAT 可單次覆寫）。
function readCoreFormat() {
  const out = execFileSync('bash', [path.join(REPO_ROOT, 'scripts/package-release.sh'), '--print-core-format'], {
    encoding: 'utf8',
    cwd: REPO_ROOT,
  }).trim();
  if (out !== 'transition' && out !== 'pure') fail(`unknown core format from package-release.sh: ${out}`);
  return out;
}

function readCompatConstants() {
  const readFileSafe = (rel) => {
    try { return fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8'); } catch { return ''; }
  };
  const coreSrc = readFileSafe('server/src/compat.rs');
  const appSrc = readFileSafe('app/lib/logic/compat.dart');
  const num = (src, re, fallback) => {
    const m = src.match(re);
    return m ? Number(m[1]) : fallback;
  };
  const str = (src, re, fallback) => {
    const m = src.match(re);
    return m ? m[1] : fallback;
  };
  return {
    coreApiLevel: num(coreSrc, /pub const CORE_API_LEVEL:\s*u32\s*=\s*(\d+);/, 1),
    minClientLevel: num(coreSrc, /pub const MIN_CLIENT_LEVEL:\s*u32\s*=\s*(\d+);/, 1),
    minClientVersion: str(coreSrc, /pub const MIN_CLIENT_VERSION:\s*&str\s*=\s*"([^"]+)";/, '0.1'),
    clientApiLevel: num(appSrc, /const int ownClientApiLevel\s*=\s*(\d+);/, 1),
    minCoreLevel: num(appSrc, /const int ownMinCoreLevel\s*=\s*(\d+);/, 1),
    minCoreVersion: str(appSrc, /const String ownMinCoreVersion\s*=\s*'([^']+)';/, '0.1'),
  };
}

function buildInitialMeta(line, channel, ver, commitShort, info, serverVersion, platforms, minCore, sinceCommit) {
  const compat = readCompatConstants();
  if (line === 'app') {
    return {
      version: ver,
      channel,
      build: String(info.app_build),
      commit: commitShort,
      platforms,
      trees: {
        web: info.web_tree,
        ios: info.ios_tree,
        macos: info.macos_tree,
        android: info.android_tree,
        windows: info.windows_tree,
      },
      webTree: info.web_tree,
      minCore: minCore || undefined,
      clientApiLevel: compat.clientApiLevel,
      minCoreLevel: compat.minCoreLevel,
      minCoreVersion: compat.minCoreVersion,
      sinceCommit: sinceCommit || undefined,
    };
  }
  return {
    version: ver,
    channel,
    commit: commitShort,
    coreTree: info.core_tree,
    coreApiLevel: compat.coreApiLevel,
    minClientLevel: compat.minClientLevel,
    minClientVersion: compat.minClientVersion,
    serverVersion: String(serverVersion),
    serverTree: info.server_tree,
    // 發佈時換成包裡的 release.json（同樣記著）；草稿階段先照這一次的開關記下。
    coreFormat: readCoreFormat(),
    platforms,
    sinceCommit: sinceCommit || undefined,
  };
}

// ---------------------------------------------------------------------------
// find-for-commit：給晚到的平台 workflow 查所屬 Release 與是否該建置。
// ---------------------------------------------------------------------------
function cmdFindForCommit(pos, opts) {
  const line = pos[0];
  const commitInput = pos[1] || '';
  if (!['core', 'app'].includes(line)) {
    fail('usage: release-number.sh find-for-commit <core|app> [commit] [--tag TAG] [--platform PLAT]');
  }
  const explicitTag = opts.tag || '';
  const platform = opts.platform || '';
  const releases = listReleases(3);
  let target = null;
  let meta = null;

  if (explicitTag) {
    const pt = parseTag(explicitTag);
    if (!pt || pt.line !== line) {
      fail(`unexpected ${line} release tag: ${explicitTag}`);
    }
    const rel = releases.find((r) => r && r.tag_name === explicitTag);
    if (rel) {
      target = { release: rel, parsed: pt };
      meta = readReleaseMeta(line, rel, pt.ver.text);
    }
  } else {
    if (!commitInput) fail('commit is required when --tag is not given');
    const shortSha = commitInput.slice(0, 12);
    for (const item of allOfLine(releases, line)) {
      const m = readReleaseMeta(line, item.release, item.parsed.ver.text);
      if (m && commitMatches(m.commit, commitInput, shortSha)) {
        target = item;
        meta = m;
        break;
      }
    }
  }

  if (!target || !meta) {
    emit({ found: 'false', should_build: 'false' });
    return;
  }
  const ver = target.parsed.ver.text;
  const planned = Array.isArray(meta.platforms) ? meta.platforms : [];
  let shouldBuild = true;
  if (platform && !explicitTag && planned.length > 0 && !planned.includes(platform)) {
    shouldBuild = false;
  }
  emit({
    found: 'true',
    should_build: shouldBuild ? 'true' : 'false',
    tag: target.release.tag_name,
    version: ver,
    build_name: buildNameOf(ver),
    release_id: target.release.id,
    draft: target.release.draft ? 'true' : 'false',
    channel: meta.channel || target.parsed.ver.kind,
    commit: meta.commit || '',
    build: meta.build || '',
    server_version: meta.serverVersion || '',
    server_tree: meta.serverTree || '',
    core_tree: meta.coreTree || '',
    platforms: planned.join(','),
    min_core: meta.minCore || '',
  });
}

// ---------------------------------------------------------------------------
// fetch-web：下載用戶端網頁版包、核對 sha256 並解開至 out_dir（給只改 server/ 的 core 打包用）。
// ---------------------------------------------------------------------------
function cmdFetchWeb(pos, opts) {
  const tagOrAuto = pos[0];
  const outDir = pos[1];
  const channel = opts.channel || 'preview';
  if (!tagOrAuto || !outDir) fail('usage: release-number.sh fetch-web <tag|auto> <out_dir> [--channel preview|stable]');

  const releases = listReleases(3);
  let target = null;
  if (tagOrAuto === 'auto') {
    const cands = publishedOfLine(releases, 'app', { stableOnly: channel === 'stable' });
    target = cands.find((x) => hasPlatformAsset('app', x.release, x.parsed.ver.text, 'web')) || null;
  } else {
    const pt = parseTag(tagOrAuto);
    const rel = releases.find((r) => r && r.tag_name === tagOrAuto);
    if (pt && pt.line === 'app' && rel) target = { release: rel, parsed: pt };
  }
  if (!target) fail(`no app release with web bundle found (${tagOrAuto})`);
  const ver = target.parsed.ver.text;
  const bundleAsset = findAsset(target.release, webBundleName(ver));
  const shaAsset = findAsset(target.release, `${webBundleName(ver)}.sha256`);
  const metaAsset = findAsset(target.release, appMetaName(ver));
  if (!bundleAsset || !shaAsset || !metaAsset) {
    fail(`incomplete web assets on ${target.release.tag_name}`);
  }
  const download = (asset) => {
    const res = downloadAsset(asset.url);
    if (res.status !== 200) {
      fail(`cannot download ${asset.name} from ${target.release.tag_name} (${httpStatusText(res.status)})`);
    }
    return res.buf;
  };
  const bundleBuf = download(bundleAsset);
  const shaBuf = download(shaAsset);
  const metaBuf = download(metaAsset);

  const expectedSha = shaBuf.toString('utf8').trim().split(/\s+/)[0].toLowerCase();
  const actualSha = crypto.createHash('sha256').update(bundleBuf).digest('hex');
  if (!/^[0-9a-f]{64}$/.test(expectedSha) || actualSha !== expectedSha) {
    fail(`sha256 mismatch for ${webBundleName(ver)} (expected ${expectedSha}, got ${actualSha})`);
  }
  const releaseMeta = JSON.parse(metaBuf.toString('utf8'));
  const tgzPath = path.join(WORK, 'web.tar.gz');
  fs.writeFileSync(tgzPath, bundleBuf);
  fs.rmSync(outDir, { recursive: true, force: true });
  fs.mkdirSync(outDir, { recursive: true });
  execFileSync('tar', ['-xzf', tgzPath, '-C', outDir]);
  const webRoot = path.join(outDir, 'tap-code-web');
  const innerMetaPath = path.join(webRoot, 'web-release.json');
  if (!fs.existsSync(innerMetaPath) || !fs.existsSync(path.join(webRoot, 'app-web', 'index.html'))) {
    fail(`invalid web bundle layout in ${webBundleName(ver)}`);
  }
  const innerMeta = JSON.parse(fs.readFileSync(innerMetaPath, 'utf8'));
  if (innerMeta.version !== ver || innerMeta.version !== releaseMeta.version) {
    fail(`web-release.json version mismatch (${innerMeta.version} vs ${ver})`);
  }
  emit({
    web_tag: target.release.tag_name,
    web_version: innerMeta.version,
    web_build: String(innerMeta.build || releaseMeta.build || ''),
    web_tree: innerMeta.webTree || releaseMeta.webTree || '',
    web_min_core: innerMeta.minCore || releaseMeta.minCore || '',
  });
}

// 這一版還沒有附件的平台（晚到或建置失敗）：找比這一版舊、已發出、有這個平台檔案的最新一版，給「下载哪个」表
// 附上檔名與下載連結（release-notes.sh 的 TAP_CODE_RELEASE_FALLBACKS，一行「平台 版本 檔名 網址」）。
// 正式版只找正式版。
function fallbackLines(line, releases, rel, ver, channel, actualPlatforms) {
  const allPlats = line === 'core' ? CORE_PLATFORMS : APP_PLATFORMS;
  const older = publishedOfLine(releases, line, { stableOnly: channel === 'stable' })
    .filter((x) => x.release.id !== rel.id && cmpVer(x.parsed.ver, ver) < 0);
  const out = [];
  for (const plat of allPlats) {
    if (actualPlatforms.includes(plat)) continue;
    const prev = older.find((x) => hasPlatformAsset(line, x.release, x.parsed.ver.text, plat));
    if (!prev) continue;
    const file = line === 'core'
      ? corePlatformBundle(prev.release, prev.parsed.ver.text, plat)
      : clientAssetName(prev.parsed.ver.text, plat);
    const url = findAsset(prev.release, file)?.browser_download_url || '';
    if (/^https?:\/\/\S+$/.test(url)) out.push(`${plat} ${prev.parsed.ver.text} ${file} ${url}`);
  }
  return out.join('\n');
}

// ---------------------------------------------------------------------------
// publish：檢查轉正條件、刷新雙語更新日誌、必要時轉正 Release。
// ---------------------------------------------------------------------------
function cmdPublish(pos, opts) {
  const line = pos[0];
  const tag = pos[1];
  if (!['core', 'app'].includes(line) || !tag) {
    fail('usage: release-number.sh publish <core|app> <tag> [--commit SHA]');
  }
  const pt = parseTag(tag);
  if (!pt || pt.line !== line) fail(`invalid ${line} tag: ${tag}`);
  const ver = pt.ver.text;
  const releases = listReleases(3);
  const rel = releases.find((r) => r && r.tag_name === tag);
  if (!rel) fail(`release ${tag} not found on ${REPO}`);
  const meta = readReleaseMeta(line, rel, ver) || {};
  const channel = meta.channel || pt.ver.kind;
  const allPlats = line === 'core' ? CORE_PLATFORMS : APP_PLATFORMS;
  const actualPlatforms = allPlats.filter((p) => hasPlatformAsset(line, rel, ver, p));
  const fallbacks = fallbackLines(line, releases, rel, pt.ver, channel, actualPlatforms);

  // 生成最新 Release 說明（對照表與實際附件 100% 一致）。
  // 若本地是淺層 checkout 而缺少目標提交，改退回以 HEAD 產生說明，避免附件已上傳卻因歷史深度不足中斷整個工作流。
  let commitForNotes = opts.commit || meta.commit || 'HEAD';
  let sinceCommit = meta.sinceCommit || '';
  if (!sinceCommit) {
    const prevCandidates = publishedOfLine(releases, line, { stableOnly: channel === 'stable' })
      .filter((x) => cmpVer(x.parsed.ver, pt.ver) < 0);
    if (prevCandidates.length > 0) {
      const pm = readReleaseMeta(line, prevCandidates[0].release, prevCandidates[0].parsed.ver.text);
      if (pm && pm.commit) sinceCommit = pm.commit;
    } else if (channel !== 'stable') {
      const legacyCommit = readLegacyPreviewCommit(releases);
      if (legacyCommit && !commitMatches(legacyCommit, commitForNotes, String(commitForNotes).slice(0, 12))) {
        sinceCommit = legacyCommit;
      }
    }
  }
  const hasGitCommit = (rev) => {
    try {
      execFileSync('git', ['-C', REPO_ROOT, 'rev-parse', '--verify', '--quiet', `${rev}^{commit}`], {
        stdio: 'ignore',
      });
      return true;
    } catch {
      return false;
    }
  };
  if (commitForNotes !== 'HEAD' && !hasGitCommit(commitForNotes) && hasGitCommit('HEAD')) {
    process.stderr.write(
      `release-number: commit ${commitForNotes} not found in ${REPO_ROOT} (shallow checkout?); falling back to HEAD for release notes\n`,
    );
    commitForNotes = 'HEAD';
    sinceCommit = '';
  }
  const notesEnv = {
    ...process.env,
    TAP_CODE_RELEASE_SRC: REPO_ROOT,
    TAP_CODE_RELEASE_LINE: line,
    TAP_CODE_RELEASE_VERSION: ver,
    TAP_CODE_RELEASE_CHANNEL: channel,
    TAP_CODE_RELEASE_PLATFORMS: actualPlatforms.join(','),
    TAP_CODE_RELEASE_FALLBACKS: fallbacks,
    TAP_CODE_PUBLIC_REPO: REPO,
    TAP_CODE_SINCE_COMMIT: sinceCommit,
  };
  let body = '';
  try {
    const notesPath = path.join(HERE, 'release-notes.sh').replace(/\\/g, '/');
    body = execFileSync(BASH_BIN, [notesPath, commitForNotes], {
      encoding: 'utf8',
      env: notesEnv,
    });
  } catch (err) {
    fail(`release-notes.sh failed for ${tag}: ${err.message}`);
  }

  let ready = false;
  let waitingReason = '';
  if (channel !== 'stable') {
    if (line === 'core') {
      ready = hasPlatformAsset('core', rel, ver, 'linux-x64');
      if (!ready) waitingReason = 'waiting for linux-x64 bundle';
    } else {
      const hasAny = actualPlatforms.length > 0 && hasAsset(rel, appMetaName(ver));
      // 2.3 第 5 步：若同提交也發執行內核，等執行內核的 Release 發出後用戶端才轉成 prerelease。
      const coreDraftSameCommit = meta.commit
        ? allOfLine(releases, 'core').find((x) => {
            if (!x.release.draft) return false;
            const cm = readReleaseMeta('core', x.release, x.parsed.ver.text);
            return cm && commitMatches(cm.commit, meta.commit, meta.commit.slice(0, 12));
          })
        : null;
      if (!hasAny) {
        waitingReason = 'waiting for first app platform asset';
      } else if (coreDraftSameCommit) {
        waitingReason = `waiting for core release ${coreDraftSameCommit.release.tag_name} to be published`;
      } else {
        ready = true;
      }
    }
  } else {
    // 2.5：正式版所有平台全齊才轉正。
    const missing = allPlats.filter((p) => !actualPlatforms.includes(p));
    ready = missing.length === 0 && hasAsset(rel, line === 'core' ? coreMetaName(ver) : appMetaName(ver));
    if (!ready) waitingReason = `waiting for formal release platforms: ${missing.join(', ')}`;
  }

  const patchBody = {
    name: releaseTitle(line, channel, ver, resolveReleaseDate(rel)),
    body,
    prerelease: channel !== 'stable',
  };
  if (ready) {
    patchBody.draft = false;
    patchBody.make_latest = (channel === 'stable' && line === 'core') ? 'true' : 'false';
  } else {
    patchBody.draft = rel.draft;
    patchBody.make_latest = 'false';
  }
  const patched = api('PATCH', `/repos/${REPO}/releases/${rel.id}`, patchBody);
  if (patched.status !== 200) {
    fail(`cannot update release ${tag} (${patched.status})`);
  }
  if (ready) {
    process.stderr.write(`Published ${tag} (${actualPlatforms.join(', ')})\n`);
  } else {
    process.stderr.write(`Updated ${tag} (${waitingReason})\n`);
  }
  emit({
    tag,
    published: ready ? 'true' : 'false',
    actual_platforms: actualPlatforms.join(','),
  });
}

// ---------------------------------------------------------------------------
// prune：每條線保留最近 20 個已發出預覽版，保護各平台最新可用版、執行內核各平台最新的過渡版本、正式版與凍結
// preview（3.5）。
// ---------------------------------------------------------------------------
function cmdPrune(pos, opts) {
  const line = pos[0];
  const keep = Number.parseInt(opts.keep || '20', 10);
  if (!['core', 'app'].includes(line) || !Number.isFinite(keep) || keep < 1) {
    fail('usage: release-number.sh prune <core|app> [--keep N]');
  }
  const releases = listReleases(3);
  const previews = publishedOfLine(releases, line, { stableOnly: false })
    .filter((x) => x.parsed.ver.isPreview && x.release.prerelease);
  const plats = line === 'core' ? CORE_PLATFORMS : APP_PLATFORMS;

  const protectedIds = new Set();
  // 1) 最近 keep 個預覽版（包含號最大的那一版）。
  for (const item of previews.slice(0, keep)) {
    protectedIds.add(item.release.id);
  }
  // 2) 每個平台「有自己附件的最新一版」一律保護（即使超過 20 版）。
  for (const p of plats) {
    const latestForPlat = publishedOfLine(releases, line, { stableOnly: false })
      .find((x) => hasPlatformAsset(line, x.release, x.parsed.ver.text, p));
    if (latestForPlat) protectedIds.add(latestForPlat.release.id);
  }
  // 3) 執行內核每個平台最新的過渡版本永久保護：舊的更新器與安裝腳本只認得它，刪掉之後舊安裝就升不上來。
  if (line === 'core') {
    for (const p of plats) {
      const transition = latestCoreTransition(releases, p);
      if (transition) protectedIds.add(transition.release.id);
    }
  }

  const removed = [];
  for (const item of previews) {
    if (protectedIds.has(item.release.id)) continue;
    const tag = item.release.tag_name;
    // 防呆：絕不刪正式版或凍結的 preview。
    if (tag === 'preview' || !item.parsed.ver.isPreview) continue;
    const delR = api('DELETE', `/repos/${REPO}/releases/${item.release.id}`);
    if (delR.status !== 204 && delR.status !== 404) {
      fail(`cannot delete old preview release ${tag} (${delR.status})`);
    }
    const delT = api('DELETE', `/repos/${REPO}/git/refs/tags/${tag}`);
    if (delT.status !== 204 && delT.status !== 404) {
      fail(`cannot delete old preview tag ${tag} (${delT.status})`);
    }
    removed.push(tag);
    process.stderr.write(`Pruned old preview release and tag ${tag}\n`);
  }
  emit({ pruned: removed.join(','), pruned_count: removed.length });
}

const sub = process.argv[2];
const { pos, opts } = parseOpts(process.argv.slice(3));
switch (sub) {
  case 'plan': cmdPlan(pos, opts); break;
  case 'reserve': cmdReserve(pos, opts); break;
  case 'find-for-commit': cmdFindForCommit(pos, opts); break;
  case 'fetch-web': cmdFetchWeb(pos, opts); break;
  case 'publish': cmdPublish(pos, opts); break;
  case 'prune': cmdPrune(pos, opts); break;
  default:
    fail('usage: release-number.sh plan|reserve|find-for-commit|fetch-web|publish|prune ...');
}
NODE
