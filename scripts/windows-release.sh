#!/usr/bin/env bash
# Windows x64 的執行內核發佈包打包、沿用、審計與上傳（對齊 scripts/macos-release.sh）：
# - 新格式（標籤 core-pre-* / core-*）：
#   產出 tap-code-core-<版本>-windows-x64.zip（純執行內核是 tap-code-kernel-…，跟著 Linux 包）與 .sha256（不再產出固定別名），上傳至對應 Release（支援 draft），
#   並呼叫 release-number.sh publish 刷新「下载哪个」說明與正式版轉正。
# - 舊格式（標籤 preview / vX.Y.Z，過渡相容保留）：沿用原有 tap-code-<版本>-windows-x64.zip 與固定別名。
# - reuse 比對後端內容指紋（serverTree）與版本號（serverVersion），優先從已發出的新格式 core-* Release 尋找，
#   尚未有新格式包時過渡退回查凍結的 preview／latest。
# - 共享文件夹的原生 git helper（git-remote-tap-pool.exe）與執行內核同一次建置：package 在執行檔旁邊找到它就
#   一起打包；reuse 時上一包有它就一起沿用。較早的包沒有它，安裝與更新照常。
#
# 用法：scripts/windows-release.sh info|reuse|prune-legacy-client <標籤>
#       scripts/windows-release.sh package <標籤> <tap-code-server.exe> [預期版本] [預期提交]
#       scripts/windows-release.sh check-reuse <server_tree> <server_version> [標籤] [版本]
# 環境：GH_TOKEN、TAP_CODE_TARGET_REPO（跨倉優先）或 GITHUB_REPOSITORY；
#       GITHUB_API_URL、GITHUB_UPLOADS_URL 可換成測試用伺服器；TAP_CODE_RELEASE_AUDIT 可指定審計腳本。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
caller_pwd=$PWD
AUDIT=${TAP_CODE_RELEASE_AUDIT:-$here/release-audit.sh}
TAP_PS1=${TAP_CODE_WINDOWS_PS1:-$here/tap-code.ps1}
TAP_CMD=${TAP_CODE_WINDOWS_CMD:-$here/tap-code.cmd}
UNINSTALL_PS1=${TAP_CODE_WINDOWS_UNINSTALL_PS1:-$here/uninstall.ps1}
# 流程複製到暫存目錄（如 $RUNNER_TEMP/release-tools）執行時，$here/.. 不是 git 倉：
# 明確定位真實 git 倉庫並以 TAP_CODE_RELEASE_SRC 傳給 release-number.sh / release-notes.sh。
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
  fi
}
REPO_ROOT=$(resolve_repo_root)
if [[ -n $REPO_ROOT ]]; then
  export TAP_CODE_RELEASE_SRC=$REPO_ROOT
fi
mode=${1:-}
tag=${2:-}
case $mode in
  info | reuse | prune-legacy-client) [[ $# -eq 2 ]] ;;
  package) [[ $# -ge 3 && $# -le 5 ]] ;;
  check-reuse) [[ $# -ge 3 && $# -le 5 ]] ;;
  *) false ;;
esac || {
  echo "usage: scripts/windows-release.sh info|reuse|prune-legacy-client TAG | package TAG BINARY.exe [EXPECTED_VERSION] [EXPECTED_COMMIT] | check-reuse SERVER_TREE SERVER_VERSION [TAG] [VERSION]" >&2
  exit 2
}
REPO=${TAP_CODE_TARGET_REPO:-${GITHUB_REPOSITORY:-}}
: "${GH_TOKEN:?}" "${REPO:?}"
API=${GITHUB_API_URL:-https://api.github.com}
UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}
PLATFORM=windows-x64
LEGACY_CLIENT_ASSET=Tap-Code-windows-x64.zip

IS_NEW_FORMAT=0
if [[ $mode != check-reuse && $tag == core-* ]]; then
  IS_NEW_FORMAT=1
elif [[ $mode == check-reuse && ${4:-} == core-* ]]; then
  IS_NEW_FORMAT=1
fi

# Windows Git Bash 的 RUNNER_TEMP 是帶磁碟機代號與反斜線的 Windows 路徑；GNU tar 會把含冒號的路徑當成遠端主機，
# 有 cygpath 時統一轉成 POSIX 路徑供 mktemp／tar 等 MSYS2 工具使用，再由 native_path() 轉給原生 Win32 程式。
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
work=$(mktemp -d "${TMP_BASE%/}/windows-release.XXXXXX")
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

AUTH_CFG=$work/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)
AUTH_CFG=$(native_path "$AUTH_CFG")

fail() {
  echo "windows-release: $*" >&2
  exit 1
}
api() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' "$API/repos/$REPO/$1"
}
download() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/octet-stream' -o "$(native_path "$2")" "$1"
}
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    python3 -I -B -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$(native_path "$1")"
  fi
}
pick() {
  node -e '
    const v = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "null") || {};
    const out = new Function("v", "return " + process.argv[2])(v);
    if (out !== undefined && out !== null) console.log(out);' "$(native_path "$1")" "$2"
}
asset_url() { pick "$1" "(v.assets || []).filter((a) => a.name === '$2').map((a) => a.url)[0]"; }
asset_id() { pick "$1" "(v.assets || []).filter((a) => a.name === '$2').map((a) => a.id)[0]"; }
case_conflict_asset() {
  pick "$1" "(v.assets || []).filter((a) => a.name !== '$2' && a.name.toLowerCase() === '$2'.toLowerCase()).map((a) => a.name)[0]"
}

fetch_release_optional() {
  local target_tag=$1 out=$2
  if api "releases/tags/$target_tag" >"$out" 2>/dev/null; then
    return 0
  fi
  api "releases?per_page=100" >"$work/all-releases.json" 2>/dev/null || return 1
  TAG=$target_tag node -e '
    const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
    const found = (Array.isArray(list) ? list : []).find((r) => r && r.tag_name === process.env.TAG);
    if (!found) process.exit(1);
    require("fs").writeFileSync(process.argv[2], JSON.stringify(found));
  ' "$(native_path "$work/all-releases.json")" "$(native_path "$out")" 2>/dev/null
}
fetch_release() {
  fetch_release_optional "$tag" "$1" || fail "no release $tag"
}

meta_asset_name() {
  if [[ $IS_NEW_FORMAT == 1 ]]; then
    echo "tap-code-core-$1-release.json"
  else
    echo "tap-code-$1-release.json"
  fi
}
# 新格式的執行內核包用哪一種檔名：純執行內核是 tap-code-kernel-…（舊的更新器與安裝腳本不認得，會停在最近的過渡
# 版本），過渡格式與更早的是 tap-code-core-…。照 Release 上 Linux 包的檔名決定（$1 是 Release 的 JSON、$2 是版本），
# 這個平台的包跟著用同一種；兩種都有時用純執行內核。
FAMILY=core
core_family() {
  if [[ -n $(asset_url "$1" "tap-code-kernel-$2-linux-x64.tar.gz") ]]; then echo kernel; else echo core; fi
}
linux_asset_name() {
  if [[ $IS_NEW_FORMAT == 1 ]]; then
    echo "tap-code-$FAMILY-$1-linux-x64.tar.gz"
  else
    echo "tap-code-$1-linux-x64.tar.gz"
  fi
}
platform_asset_name() {
  if [[ $IS_NEW_FORMAT == 1 ]]; then
    echo "tap-code-$FAMILY-$1-$PLATFORM.zip"
  else
    echo "tap-code-$1-$PLATFORM.zip"
  fi
}

current_version() {
  if [[ $IS_NEW_FORMAT == 1 ]]; then
    local v=${tag#core-}
    if [[ -n $(asset_url "$1" "tap-code-core-$v-release.json") &&
      -n $(asset_url "$1" "tap-code-$(core_family "$1" "$v")-$v-linux-x64.tar.gz") ]]; then
      echo "$v"
    fi
    return 0
  fi
  pick "$1" '(v.assets || [])
    .map((a) => [a.id, (a.name.match(/^tap-code-(.+)-release\.json$/) || [])[1]])
    .filter(([, version]) => version && (v.assets || []).some((a) => a.name === "tap-code-" + version + "-linux-x64.tar.gz"))
    .sort((a, b) => b[0] - a[0]).map(([, version]) => version)[0]'
}

load_info() {
  fetch_release "$work/release.json"
  VERSION=$(current_version "$work/release.json")
  [[ -n $VERSION ]] || fail "release $tag has no complete version"
  [[ $IS_NEW_FORMAT == 0 ]] || FAMILY=$(core_family "$work/release.json" "$VERSION")
  local mname url
  mname=$(meta_asset_name "$VERSION")
  url=$(asset_url "$work/release.json" "$mname")
  download "$url" "$work/meta.json" || fail "cannot download $mname"
  COMMIT=$(pick "$work/meta.json" 'v.commit')
  SERVER_VERSION=$(pick "$work/meta.json" 'v.serverVersion')
  SERVER_TREE=$(pick "$work/meta.json" 'v.serverTree')
  [[ -n $COMMIT && -n $SERVER_VERSION && -n $SERVER_TREE ]] || fail "incomplete $mname for $VERSION"
}
print_info() {
  echo "version=$VERSION"
  echo "commit=$COMMIT"
  echo "server_version=$SERVER_VERSION"
  echo "server_tree=$SERVER_TREE"
}

# 照 release.json 記的格式核對重新打包的結果（scripts/core-bundle-check.sh；過渡格式另確認舊的安裝腳本與更新器都
# 收得下）。工作流把它跟這支腳本複製在一起；更早的提交沒有它時略過，Linux 包上傳前已核對過。
check_format() {
  local format=pure
  if [[ ! -f $here/core-bundle-check.sh ]]; then
    echo "windows-release: no core-bundle-check.sh next to this script; skipped the format check" >&2
    return 0
  fi
  if grep -q '"coreFormat": *"transition"' "$work/bundle/tap-code/release.json"; then format=transition; fi
  bash "$here/core-bundle-check.sh" "$format" "$1" >&2 || fail "the Windows bundle does not match the $format format"
}

package_with() {
  local binary=$1 lname url name
  [[ -f $TAP_PS1 && -f $TAP_CMD && -f $UNINSTALL_PS1 ]] || fail "missing tap-code.ps1, tap-code.cmd, or uninstall.ps1 next to $here"
  lname=$(linux_asset_name "$VERSION")
  url=$(asset_url "$work/release.json" "$lname")
  [[ -n $url ]] || fail "no linux bundle $lname for $VERSION"
  download "$url" "$work/linux.tar.gz" || fail "cannot download $lname"
  rm -rf "$work/bundle" "$work/out"
  mkdir -p "$work/bundle" "$work/out"
  tar -xzf "$work/linux.tar.gz" -C "$work/bundle"
  [[ -f $work/bundle/tap-code/release.json ]] || fail "the linux bundle has no tap-code/release.json"
  rm -f "$work/bundle/tap-code/tap-code-server" "$work/bundle/tap-code/tap-code" "$work/bundle/tap-code/git-remote-tap-pool"
  rm -rf "$work/bundle/tap-code/macos" "$work/bundle/tap-code/web" "$work/bundle/tap-code/app-web/manage"
  # 過渡格式（release.json 的 coreFormat 是 transition）照 Linux 包留著網頁版、預設插件與主題：舊版 Windows 用戶端內附的
  # install.ps1 與舊的 tap-code.ps1、更新器要求包裡有它們。純執行內核包一律拿掉。
  if ! grep -q '"coreFormat": *"transition"' "$work/bundle/tap-code/release.json"; then
    rm -rf "$work/bundle/tap-code/app-web" "$work/bundle/tap-code/bridge" "$work/bundle/tap-code/plugins" \
      "$work/bundle/tap-code/themes" "$work/bundle/tap-code/web-release.json"
  fi
  cp "$binary" "$work/bundle/tap-code/tap-code-server.exe"
  # 共享文件夹的原生 git helper：與執行內核同一次建置，放在執行檔旁邊時一起打包（較早的建置沒有它）。
  if [[ -f $(dirname "$binary")/git-remote-tap-pool.exe ]]; then
    cp "$(dirname "$binary")/git-remote-tap-pool.exe" "$work/bundle/tap-code/git-remote-tap-pool.exe"
  fi
  cp "$TAP_PS1" "$work/bundle/tap-code/tap-code.ps1"
  cp "$TAP_CMD" "$work/bundle/tap-code/tap-code.cmd"
  cp "$UNINSTALL_PS1" "$work/bundle/tap-code/uninstall.ps1"
  sed 's/"platform": *"[^"]*"/"platform": "'"$PLATFORM"'"/' "$work/bundle/tap-code/release.json" >"$work/release.tmp"
  mv "$work/release.tmp" "$work/bundle/tap-code/release.json"
  grep -q "\"platform\": \"$PLATFORM\"" "$work/bundle/tap-code/release.json" || fail "cannot set the platform"
  find "$work/bundle" \( -name '._*' -o -name .DS_Store \) -exec rm -f {} +
  name=$(platform_asset_name "$VERSION")
  python3 -I -B - "$(native_path "$work/bundle")" "$(native_path "$work/out/$name")" <<'PY'
import os, sys, zipfile
root, out_zip = sys.argv[1], sys.argv[2]
# ZipInfo 預設不帶權限：在 Linux 打包時解壓出來是 000，不是 root 就讀不了（發版前的掃描因此失敗）。
DIR_ATTR, FILE_ATTR = 0o040755 << 16 | 0x10, 0o100644 << 16
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for base, dirs, files in os.walk(root):
        dirs.sort()
        files.sort()
        rel_base = os.path.relpath(base, root).replace("\\", "/")
        for d in dirs:
            rel_d = d if rel_base == "." else f"{rel_base}/{d}"
            zi = zipfile.ZipInfo(rel_d + "/")
            zi.date_time = (2026, 1, 1, 0, 0, 0)
            zi.external_attr = DIR_ATTR
            zf.writestr(zi, b"")
        for f in files:
            full = os.path.join(base, f)
            rel_f = f if rel_base == "." else f"{rel_base}/{f}"
            zi = zipfile.ZipInfo(rel_f)
            zi.date_time = (2026, 1, 1, 0, 0, 0)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = FILE_ATTR
            with open(full, "rb") as fp:
                zf.writestr(zi, fp.read())
PY
  check_format "$(native_path "$work/out/$name")"
  (cd "$work/out" && sha256 "$name" | awk -v name="$name" '{ print $1 "  " name }' >"$name.sha256")
  if [[ $IS_NEW_FORMAT == 0 ]]; then
    cp "$work/out/$name" "$work/out/tap-code-$PLATFORM.zip"
    (cd "$work/out" && sha256 "tap-code-$PLATFORM.zip" | awk '{ print $1 "  tap-code-'"$PLATFORM"'.zip" }' >"tap-code-$PLATFORM.zip.sha256")
  fi
}

audit_all() {
  local status=0 name targets=()
  [[ -f $AUDIT ]] || fail "no release audit at $AUDIT; not uploading"
  name=$(platform_asset_name "$VERSION")
  targets=("$work/out/$name")
  if [[ $IS_NEW_FORMAT == 0 ]]; then
    targets+=("$work/out/tap-code-$PLATFORM.zip")
  fi
  bash "$AUDIT" "${targets[@]}" >&2 || status=$?
  case $status in
    0) ;;
    1) fail "the release audit found problems in the Windows bundle; not uploading" ;;
    *) fail "the release audit could not run (exit $status; are its rule files next to $AUDIT?); not uploading" ;;
  esac
}

upload_all() {
  local release_id file name id status conflict pname
  pname=$(platform_asset_name "$VERSION")
  local files=(
    "$work/out/$pname"
    "$work/out/$pname.sha256"
  )
  if [[ $IS_NEW_FORMAT == 0 ]]; then
    files+=(
      "$work/out/tap-code-$PLATFORM.zip"
      "$work/out/tap-code-$PLATFORM.zip.sha256"
    )
  fi
  if ! fetch_release_optional "$tag" "$work/now.json"; then
    echo "Release $tag no longer exists (reclaimed or pruned); not uploading" >&2
    return 0
  fi
  [[ $(current_version "$work/now.json") == "$VERSION" ]] || {
    echo "Release $tag moved past $VERSION; not uploading" >&2
    return 0
  }
  for file in "${files[@]}"; do
    name=${file##*/}
    conflict=$(case_conflict_asset "$work/now.json" "$name")
    if [[ -n $conflict ]]; then
      if [[ $conflict == "$LEGACY_CLIENT_ASSET" ]]; then
        fail "cannot upload $name: release $tag still has legacy Windows client asset $conflict (GitHub asset names are case-insensitive); wait for the client job to upload Tap-Code-windows-x64-unsigned.zip and remove $conflict, then retry"
      fi
      fail "cannot upload $name: release $tag already has asset $conflict differing only in letter case (GitHub asset names are case-insensitive); refusing to delete unrelated asset"
    fi
  done
  release_id=$(pick "$work/now.json" 'v.id')
  for file in "${files[@]}"; do
    name=${file##*/}
    id=$(asset_id "$work/now.json" "$name")
    if [[ -n $id ]]; then
      curl -q -fsS -X DELETE -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json' \
        "$API/repos/$REPO/releases/assets/$id" >/dev/null || fail "cannot remove the old $name"
    fi
    status=$(curl -q -sS -o /dev/null -w '%{http_code}' -X POST -K "$AUTH_CFG" \
      -H 'Content-Type: application/octet-stream' --data-binary "@$(native_path "$file")" \
      "$UPLOADS/repos/$REPO/releases/$release_id/assets?name=$name") || status=0
    [[ $status == 201 ]] || fail "cannot upload $name ($status)"
    echo "Uploaded $name" >&2
  done
  if [[ $IS_NEW_FORMAT == 1 && -x $here/release-number.sh ]]; then
    "$here/release-number.sh" publish core "$tag" --commit "$COMMIT" >&2
  fi
}

reuse_backend() {
  local out=$1 source meta url tree version candidate_tag candidate_url
  if api "releases?per_page=100" >"$work/releases.json" 2>/dev/null; then
    while IFS=$'\t' read -r candidate_tag candidate_url; do
      candidate_url=${candidate_url%$'\r'}
      [[ -n $candidate_url ]] || continue
      rm -rf "$work/reuse"
      mkdir -p "$work/reuse"
      download "$candidate_url" "$work/reuse/bundle.zip" || continue
      python3 -I -B - "$(native_path "$work/reuse/bundle.zip")" "$(native_path "$work/reuse")" <<'PY' || continue
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    for member in ("tap-code/release.json", "tap-code/tap-code-server.exe"):
        data = zf.read(member)
        dest = os.path.join(sys.argv[2], member)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as fp:
            fp.write(data)
PY
      meta=$work/reuse/tap-code/release.json
      tree=$(pick "$meta" 'v.serverTree')
      version=$(pick "$meta" 'v.serverVersion')
      [[ $tree == "$SERVER_TREE" && $version == "$SERVER_VERSION" ]] || continue
      cp "$work/reuse/tap-code/tap-code-server.exe" "$out"
      echo "Reusing the Windows backend from $candidate_tag (serverTree $tree, version $version)" >&2
      return 0
    done < <(PLATFORM=$PLATFORM node -e '
      const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
      const plat = process.env.PLATFORM;
      const parseNum = (s) => (/^(0|[1-9][0-9]*)$/.test(s) ? Number.parseInt(s, 10) : null);
      const parseVer = (t) => {
        if (t.startsWith("pre-") || t.startsWith("dev-")) {
          const p = t.slice(4).split(".");
          if (p.length !== 3) return null;
          const [a, b, c] = p.map(parseNum);
          if (a === null || b === null || c === null || c <= 0) return null;
          return { a, b, pre: c, isPreview: true, t };
        }
        const p = t.split(".");
        if (p.length !== 2) return null;
        const [a, b] = p.map(parseNum);
        if (a === null || b === null || (a === 0 && b === 0)) return null;
        return { a, b, pre: null, isPreview: false, t };
      };
      const cmp = (x, y) => {
        if (x.a !== y.a) return x.a - y.a;
        if (x.b !== y.b) return x.b - y.b;
        if (x.isPreview !== y.isPreview) return x.isPreview ? 1 : -1;
        if (x.isPreview && y.isPreview) return x.pre - y.pre;
        return 0;
      };
      const items = (Array.isArray(list) ? list : [])
        .filter((r) => r && !r.draft && typeof r.tag_name === "string" && r.tag_name.startsWith("core-"))
        .map((r) => ({ r, v: parseVer(r.tag_name.slice(5)) }))
        .filter((x) => x.v)
        .sort((x, y) => cmp(y.v, x.v));
      for (const { r, v } of items) {
        // 兩種檔名都可沿用（純執行內核的 tap-code-kernel-… 優先）。
        const names = [`tap-code-kernel-${v.t}-${plat}.zip`, `tap-code-core-${v.t}-${plat}.zip`];
        const asset = names.map((n) => (r.assets || []).find((a) => a && a.name === n)).find(Boolean);
        if (asset && asset.url) console.log(`${r.tag_name}\t${asset.url}`);
      }
    ' "$(native_path "$work/releases.json")")
  fi
  for source in "releases/tags/preview" "releases/latest"; do
    api "$source" >"$work/source.json" 2>/dev/null || continue
    url=$(asset_url "$work/source.json" "tap-code-$PLATFORM.zip")
    [[ -n $url ]] || continue
    rm -rf "$work/reuse"
    mkdir -p "$work/reuse"
    download "$url" "$work/reuse/bundle.zip" || continue
    python3 -I -B - "$(native_path "$work/reuse/bundle.zip")" "$(native_path "$work/reuse")" <<'PY' || continue
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    names = set(zf.namelist())
    members = ["tap-code/release.json", "tap-code/tap-code-server.exe"]
    # 共享文件夹的原生 git helper 與執行內核同一次建置：有就一起沿用，較早的包沒有它。
    if "tap-code/git-remote-tap-pool.exe" in names:
        members.append("tap-code/git-remote-tap-pool.exe")
    for member in members:
        data = zf.read(member)
        dest = os.path.join(sys.argv[2], member)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as fp:
            fp.write(data)
PY
    meta=$work/reuse/tap-code/release.json
    tree=$(pick "$meta" 'v.serverTree')
    version=$(pick "$meta" 'v.serverVersion')
    [[ $tree == "$SERVER_TREE" && $version == "$SERVER_VERSION" ]] || continue
    cp "$work/reuse/tap-code/tap-code-server.exe" "$out"
    rm -f "$(dirname "$out")/git-remote-tap-pool.exe"
    if [[ -f $work/reuse/tap-code/git-remote-tap-pool.exe ]]; then
      cp "$work/reuse/tap-code/git-remote-tap-pool.exe" "$(dirname "$out")/git-remote-tap-pool.exe"
    fi
    echo "Reusing the Windows backend from $source (serverTree $tree, version $version)" >&2
    return 0
  done
  return 1
}

if [[ $mode == prune-legacy-client ]]; then
  fetch_release "$work/prune.json"
  legacy_id=$(asset_id "$work/prune.json" "$LEGACY_CLIENT_ASSET")
  if [[ -n $legacy_id ]]; then
    curl -q -fsS -X DELETE -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json' \
      "$API/repos/$REPO/releases/assets/$legacy_id" >/dev/null || fail "cannot remove legacy asset $LEGACY_CLIENT_ASSET"
    echo "Removed legacy Windows client asset $LEGACY_CLIENT_ASSET from release $tag" >&2
  fi
  exit 0
fi

if [[ $mode == check-reuse ]]; then
  SERVER_TREE=$2
  SERVER_VERSION=$3
  check_tag=${4:-}
  check_version=${5:-}
  if [[ -n $check_tag && -n $check_version ]]; then
    if fetch_release_optional "$check_tag" "$work/check.json"; then
      FAMILY=$(core_family "$work/check.json" "$check_version")
      expected_asset=$(platform_asset_name "$check_version")
      if [[ -n $(asset_url "$work/check.json" "$expected_asset") ]]; then
        echo "Release $check_tag already has the Windows bundle for $check_version" >&2
        echo "need_compile=false"
        exit 0
      fi
    fi
  fi
  if reuse_backend "$work/tap-code-server.exe"; then
    echo "need_compile=false"
  else
    echo "No reusable Windows backend found (serverTree $SERVER_TREE, version $SERVER_VERSION); Windows compile required" >&2
    echo "need_compile=true"
  fi
  exit 0
fi

load_info
case $mode in
  info)
    print_info
    ;;
  reuse)
    pname=$(platform_asset_name "$VERSION")
    if [[ -n $(asset_url "$work/release.json" "$pname") && -n $(asset_url "$work/release.json" "$pname.sha256") ]]; then
      echo "Release $tag already has the Windows bundle for $VERSION" >&2
      echo "need_compile=false"
    elif reuse_backend "$work/tap-code-server.exe"; then
      package_with "$work/tap-code-server.exe"
      audit_all
      upload_all
      echo "need_compile=false"
    else
      echo "The backend of $VERSION has no Windows build yet (serverTree $SERVER_TREE); it will be built on windows-latest" >&2
      echo "need_compile=true"
    fi
    print_info
    ;;
  package)
    binary=$3
    expected_version=${4:-}
    expected_commit=${5:-}
    [[ -f $binary ]] || fail "no backend at $binary"
    if [[ -n $expected_version && $VERSION != "$expected_version" ]]; then
      fail "release $tag is at version $VERSION, not expected $expected_version; refusing to package mismatched Windows backend"
    fi
    if [[ -n $expected_commit ]]; then
      expected_short=${expected_commit:0:12}
      if [[ $COMMIT != "$expected_short" && ${expected_commit#"$COMMIT"} == "$expected_commit" ]]; then
        fail "release $tag is at commit $COMMIT, not expected $expected_short; refusing to package mismatched Windows backend"
      fi
    fi
    case "$(uname -s)" in
      MINGW* | MSYS* | CYGWIN*)
        actual_ver=$("$binary" --version 2>/dev/null | tr -d '\r')
        [[ $actual_ver == "tap-code-server $SERVER_VERSION" ]] ||
          fail "the backend reports $actual_ver, not $SERVER_VERSION"
        ;;
    esac
    package_with "$binary"
    audit_all
    upload_all
    ;;
esac
