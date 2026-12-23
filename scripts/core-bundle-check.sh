#!/usr/bin/env bash
# 核對一份執行內核發佈包（Linux／macOS 的 .tar.gz、Windows 的 .zip）照格式帶了該帶的、沒帶不該帶的：
#   scripts/core-bundle-check.sh transition|pure <發佈包>
# transition 另照純執行內核之前各處的舊檢查逐條看一遍：已安裝的舊後端下載更新時的 check_bundle、舊部署腳本
# 的 check_bundle、舊 install.sh 的結構檢查、舊 install.ps1 的 Test-TapZipArchiveStructure 都要收得下，既有安裝
# 才升得上來（見 docs/deployment.md 的「过渡版本」）。檔名照 tap-code-<core|kernel>-… 命名時一併核對：過渡格式沿用
# 舊程式認得的 tap-code-core-…，純執行內核用舊程式不認得的 tap-code-kernel-…。發佈流程上傳前與
# scripts/release-check.mjs 都用它。
set -euo pipefail
[[ $# -eq 2 && ( $1 == transition || $1 == pure ) && -f $2 ]] || {
  echo "usage: scripts/core-bundle-check.sh transition|pure BUNDLE" >&2
  exit 2
}
python3 -I - "$1" "$2" <<'PY'
import io, json, os, re, sys, tarfile, zipfile

fmt, path = sys.argv[1:3]
problems = []


def bad(message):
    problems.append(message)


base = os.path.basename(path)
if base.startswith('tap-code-core-') and fmt == 'pure':
    bad('a pure core bundle must be named tap-code-kernel-…, not tap-code-core-… (old updaters would take it)')
if base.startswith('tap-code-kernel-') and fmt == 'transition':
    bad('a transition core bundle must keep the name tap-code-core-… (old updaters only know that name)')

# 讀出每一項：名稱（去掉結尾的 /）→ (種類, 可執行, 保留)
entries = {}
windows = path.endswith('.zip')
if windows:
    with zipfile.ZipFile(path) as archive:
        for info in archive.infolist():
            raw = info.filename.replace('\\', '/')
            name = raw.rstrip('/')
            kind = 'dir' if raw.endswith('/') else 'file'
            if name in entries and kind == 'file':
                bad(f'duplicate entry: {name}')
            entries.setdefault(name, (kind, False, None))
        release = archive.read('tap-code/release.json') if 'tap-code/release.json' in archive.namelist() else b''
else:
    with tarfile.open(path, 'r:gz') as archive:
        for item in archive:
            name = item.name.rstrip('/')
            if name in entries:
                bad(f'duplicate entry: {name}')
            if item.isfile():
                kind = 'file'
            elif item.isdir():
                kind = 'dir'
            else:
                kind = 'other'
            entries[name] = (kind, bool(item.mode & 0o111), None)
        member = archive.getmember('tap-code/release.json') if 'tap-code/release.json' in entries else None
        release = archive.extractfile(member).read() if member else b''

names = set(entries)


def is_file(name):
    return entries.get('tap-code/' + name, ('',))[0] == 'file'


def is_dir(name):
    # zip 不一定有資料夾那一項：底下有檔案也算。
    full = 'tap-code/' + name
    return entries.get(full, ('',))[0] == 'dir' or any(n.startswith(full + '/') for n in names)


def executable(name):
    return entries.get('tap-code/' + name, ('', False))[1]


# 共通：都在 tap-code/ 底下、沒有 . 與 ..、控制字元、連結或特殊檔、已退役的 Manager 與預覽用的建置。
for name, (kind, _, _) in entries.items():
    parts = name.split('/')
    if parts[0] != 'tap-code' or any(p in ('', '.', '..') for p in parts) or any(ord(c) < 32 for c in name):
        bad(f'unsafe path: {name!r}')
    if kind == 'other':
        bad(f'not a plain file or folder: {name}')
    if re.search(r'(^|/)manage(/|$)|tap-code-manager|\.preview-only$', name):
        bad(f'retired or preview-only file: {name}')

script, server = ('tap-code.ps1', 'tap-code-server.exe') if windows else ('tap-code', 'tap-code-server')
for required in (script, server, 'release.json'):
    if not is_file(required):
        bad(f'missing tap-code/{required}')
if windows and not is_file('tap-code.cmd'):
    bad('missing tap-code/tap-code.cmd')
if not windows and not (executable('tap-code') and executable('tap-code-server')):
    bad('tap-code and tap-code-server must be executable')

text = release.decode('utf-8', 'replace')
try:
    meta = json.loads(text)
except ValueError:
    meta = {}
    bad('release.json is not valid JSON')
if not str(meta.get('version') or ''):
    bad('release.json has no version')

web_parts = ('app-web', 'web', 'bridge', 'plugins', 'themes')
if fmt == 'pure':
    for name in names:
        rest = name[len('tap-code/'):]
        if rest.split('/')[0] in web_parts or rest == 'web-release.json':
            bad(f'a pure core bundle must not carry {name}')
    if meta.get('coreFormat') != 'pure':
        bad('release.json must record "coreFormat": "pure"')
    if meta.get('webVersion'):
        bad('a pure core bundle must not record webVersion')
else:
    if meta.get('coreFormat') != 'transition':
        bad('release.json must record "coreFormat": "transition"')
    if not str(meta.get('webVersion') or '') or not str(meta.get('webMinCore') or ''):
        bad('release.json must record webVersion and webMinCore')
    for required in ('app-web/index.html', 'bridge/tap-bridge.js', 'bridge/tap-bridge-early.js', 'web-release.json'):
        if not is_file(required):
            bad(f'missing tap-code/{required}')
    for required in ('plugins/default', 'themes/default'):
        if not is_dir(required):
            bad(f'missing tap-code/{required}/')
    # 舊後端（已安裝的執行內核下載更新時）的 check_bundle：部署腳本、執行檔、plugins/default、themes/default
    # 都在，web/index.html 或 app-web/index.html 至少一份。
    if not ((is_file(script) or is_dir(script)) and is_file(server) and is_dir('plugins/default')
            and is_dir('themes/default') and (is_file('web/index.html') or is_file('app-web/index.html'))):
        bad('the old backend check_bundle would refuse it')
    if windows:
        # 舊 install.ps1 的 Test-TapZipArchiveStructure 與舊 tap-code.ps1 的 Test-TapBundleComplete。
        need = ('tap-code-server.exe', 'tap-code.ps1', 'tap-code.cmd', 'release.json', 'app-web/index.html')
        if not all(is_file(n) for n in need) or not any(
                n.startswith('tap-code/plugins/default') for n in names) or not any(
                n.startswith('tap-code/themes/default') for n in names):
            bad('the old install.ps1 would refuse it')
    else:
        # 舊部署腳本的 check_bundle：有網頁、plugins/default、themes/default，tap-code-server 可執行。
        if not ((is_file('web/index.html') or is_file('app-web/index.html')) and is_dir('plugins/default')
                and is_dir('themes/default') and executable('tap-code-server')):
            bad('the old deploy script check_bundle would refuse it')
        # 舊 install.sh（Linux）：每一項都是一般檔案或資料夾；這幾個是檔案、兩個可執行；plugins/default 與
        # themes/default 要有自己那一項（tarfile 照名稱查）。
        if not (all(is_file(n) for n in ('tap-code', 'tap-code-server', 'release.json', 'app-web/index.html'))
                and executable('tap-code') and executable('tap-code-server')
                and entries.get('tap-code/plugins/default', ('',))[0] == 'dir'
                and entries.get('tap-code/themes/default', ('',))[0] == 'dir'):
            bad('the old install.sh would refuse it')

if problems:
    for message in problems:
        print(f'core-bundle-check: {path}: {message}', file=sys.stderr)
    sys.exit(1)
print(f'core-bundle-check: {path}: {fmt} OK')
PY
