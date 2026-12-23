#!/usr/bin/env bash
# macOS 的按需後端載荷（arm64）：
# - 新格式（標籤 core-pre-* / core-*）：
#   產出 tap-code-core-<版本>-macos-arm64.tar.gz（純執行內核是 tap-code-kernel-…，跟著 Linux 包）與 .sha256（不再產出固定別名），上傳至對應 Release（支援 draft），
#   並呼叫 release-number.sh publish 刷新「下载哪个」說明與正式版轉正。
# - 舊格式（標籤 preview / vX.Y.Z，過渡相容保留）：沿用原有 tap-code-<版本>-macos-arm64.tar.gz 與固定別名。
# - reuse 比對後端指紋（serverTree）與版本（serverVersion），優先從已發出的新格式 core-* Release 找可沿用的
#   macOS 執行檔，尚未有新格式包時過渡退回查凍結的 preview／latest。
#
# 用法：scripts/macos-release.sh info|reuse <標籤>
#       scripts/macos-release.sh package <標籤> <後端> [預期版本] [預期提交]
#       scripts/macos-release.sh check-reuse <server_tree> <server_version> [標籤] [版本]
# 環境：GH_TOKEN、TAP_CODE_TARGET_REPO（跨倉優先）或 GITHUB_REPOSITORY；GITHUB_API_URL、GITHUB_UPLOADS_URL 可換成測試用伺服器；
#       TAP_CODE_RELEASE_AUDIT 可指定審計腳本，RELEASE_AUDIT_ALLOW 照樣傳給審計。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
caller_pwd=$PWD
AUDIT=${TAP_CODE_RELEASE_AUDIT:-$here/release-audit.sh}
# 流程複製到暫存目錄（如 $RUNNER_TEMP/release-tools）執行時，$here/.. 不是 git 倉：
# 明確定位真實 git 倉庫並以 TAP_CODE_RELEASE_SRC 傳給 release-number.sh / release-notes.sh。
resolve_repo_root() {
  local cand=''
  if [[ -n ${TAP_CODE_RELEASE_SRC:-} ]]; then
    cand=$TAP_CODE_RELEASE_SRC
  elif git -C "$here/.." rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$here/..
  elif [[ -n ${GITHUB_WORKSPACE:-} ]] && git -C "$GITHUB_WORKSPACE" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$GITHUB_WORKSPACE
  elif git -C "$caller_pwd" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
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
  info | reuse) [[ $# -eq 2 ]] ;;
  package) [[ $# -ge 3 && $# -le 5 ]] ;;
  check-reuse) [[ $# -ge 3 && $# -le 5 ]] ;;
  *) false ;;
esac || {
  echo "usage: scripts/macos-release.sh info|reuse TAG | package TAG BINARY [EXPECTED_VERSION] [EXPECTED_COMMIT] | check-reuse SERVER_TREE SERVER_VERSION [TAG] [VERSION]" >&2
  exit 2
}
REPO=${TAP_CODE_TARGET_REPO:-${GITHUB_REPOSITORY:-}}
: "${GH_TOKEN:?}" "${REPO:?}"
API=${GITHUB_API_URL:-https://api.github.com}
UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}
PLATFORM=macos-arm64
work=$(mktemp -d)
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

IS_NEW_FORMAT=0
if [[ $mode != check-reuse && $tag == core-* ]]; then
  IS_NEW_FORMAT=1
elif [[ $mode == check-reuse && ${4:-} == core-* ]]; then
  IS_NEW_FORMAT=1
fi

# 認證標頭透過 0600 暫存設定檔傳給 curl，不放進命令列參數。
AUTH_CFG=$work/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)

fail() {
  echo "macos-release: $*" >&2
  exit 1
}
api() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' "$API/repos/$REPO/$1"
}
download() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/octet-stream' -o "$2" "$1"
}
sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi
}
pick() {
  node -e '
    const v = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "null") || {};
    const out = new Function("v", "return " + process.argv[2])(v);
    if (out !== undefined && out !== null) console.log(out);' "$1" "$2"
}
asset_url() { pick "$1" "(v.assets || []).filter((a) => a.name === '$2').map((a) => a.url)[0]"; }
asset_id() { pick "$1" "(v.assets || []).filter((a) => a.name === '$2').map((a) => a.id)[0]"; }
case_conflict_asset() {
  pick "$1" "(v.assets || []).filter((a) => a.name !== '$2' && a.name.toLowerCase() === '$2'.toLowerCase()).map((a) => a.name)[0]"
}

# 查目標標籤的 Release（支援 draft Release：/releases/tags/<tag> 不回傳 draft，改從 releases 清單比對）。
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
  ' "$work/all-releases.json" "$out" 2>/dev/null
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
    echo "tap-code-$FAMILY-$1-$PLATFORM.tar.gz"
  else
    echo "tap-code-$1-$PLATFORM.tar.gz"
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
    echo "macos-release: no core-bundle-check.sh next to this script; skipped the format check" >&2
    return 0
  fi
  if grep -q '"coreFormat": *"transition"' "$work/bundle/tap-code/release.json"; then format=transition; fi
  bash "$here/core-bundle-check.sh" "$format" "$1" >&2 || fail "the macOS bundle does not match the $format format"
}

# 沿用 Linux 包的目錄與部署工具，換上 macOS 後端。
package_with() {
  local binary=$1 lname url name
  lname=$(linux_asset_name "$VERSION")
  url=$(asset_url "$work/release.json" "$lname")
  [[ -n $url ]] || fail "no linux bundle $lname for $VERSION"
  download "$url" "$work/linux.tar.gz" || fail "cannot download $lname"
  rm -rf "$work/bundle" "$work/out"
  mkdir -p "$work/bundle" "$work/out"
  tar -xzf "$work/linux.tar.gz" -C "$work/bundle"
  [[ -f $work/bundle/tap-code/release.json ]] || fail "the linux bundle has no tap-code/release.json"
  rm -f "$work/bundle/tap-code/git-remote-tap-pool"
  install -m 0755 "$binary" "$work/bundle/tap-code/tap-code-server"
  if [[ -x $(dirname "$binary")/git-remote-tap-pool ]]; then
    install -m 0755 "$(dirname "$binary")/git-remote-tap-pool" "$work/bundle/tap-code/git-remote-tap-pool"
  fi
  rm -rf "$work/bundle/tap-code/macos" "$work/bundle/tap-code/web" "$work/bundle/tap-code/app-web/manage"
  # 過渡格式（release.json 的 coreFormat 是 transition）照 Linux 包留著網頁版、預設插件與主題：舊版 Mac 用戶端內附的
  # 安裝腳本與舊的更新器要求包裡有它們。純執行內核包一律拿掉。
  if ! grep -q '"coreFormat": *"transition"' "$work/bundle/tap-code/release.json"; then
    rm -rf "$work/bundle/tap-code/app-web" "$work/bundle/tap-code/bridge" "$work/bundle/tap-code/plugins" \
      "$work/bundle/tap-code/themes" "$work/bundle/tap-code/web-release.json"
  fi
  sed 's/"platform": *"[^"]*"/"platform": "'"$PLATFORM"'"/' "$work/bundle/tap-code/release.json" >"$work/release.tmp"
  mv "$work/release.tmp" "$work/bundle/tap-code/release.json"
  grep -q "\"platform\": \"$PLATFORM\"" "$work/bundle/tap-code/release.json" || fail "cannot set the platform"
  name=$(platform_asset_name "$VERSION")
  find "$work/bundle" \( -name '._*' -o -name .DS_Store \) -exec rm -f {} +
  if tar --version 2>/dev/null | grep -q GNU; then
    tar -C "$work/bundle" --owner=0 --group=0 -czf "$work/out/$name" tap-code
  else
    local plain=() option
    mkdir -p "$work/probe"
    for option in --no-mac-metadata --no-xattrs; do
      if COPYFILE_DISABLE=1 tar "$option" -C "$work" -cf /dev/null probe 2>/dev/null; then
        plain+=("$option")
      fi
    done
    COPYFILE_DISABLE=1 tar ${plain[@]+"${plain[@]}"} -C "$work/bundle" --uid 0 --gid 0 -czf "$work/out/$name" tap-code
  fi
  tar -tzf "$work/out/$name" >"$work/members.txt"
  if grep -qE '(^|/)\._' "$work/members.txt"; then
    fail "the macOS bundle still has AppleDouble (._) files"
  fi
  check_format "$work/out/$name"
  (cd "$work/out" && sha256 "$name" | awk -v name="$name" '{ print $1 "  " name }' >"$name.sha256")
  if [[ $IS_NEW_FORMAT == 0 ]]; then
    cp "$work/out/$name" "$work/out/tap-code-$PLATFORM.tar.gz"
    (cd "$work/out" && sha256 "tap-code-$PLATFORM.tar.gz" | awk '{ print $1 "  tap-code-'"$PLATFORM"'.tar.gz" }' >"tap-code-$PLATFORM.tar.gz.sha256")
  fi
}

audit_all() {
  local status=0 name targets=()
  [[ -f $AUDIT ]] || fail "no release audit at $AUDIT; not uploading"
  name=$(platform_asset_name "$VERSION")
  targets=("$work/out/$name")
  if [[ $IS_NEW_FORMAT == 0 ]]; then
    targets+=("$work/out/tap-code-$PLATFORM.tar.gz")
  fi
  bash "$AUDIT" "${targets[@]}" >&2 || status=$?
  case $status in
    0) ;;
    1) fail "the release audit found problems in the macOS bundle; not uploading" ;;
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
      "$work/out/tap-code-$PLATFORM.tar.gz"
      "$work/out/tap-code-$PLATFORM.tar.gz.sha256"
    )
  fi
  # 上傳前再確認目標 Release 仍在且版本相符；被收回或已移動時安靜不傳（2.3 第 6 條）。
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
      -H 'Content-Type: application/octet-stream' --data-binary @"$file" \
      "$UPLOADS/repos/$REPO/releases/$release_id/assets?name=$name") || status=0
    [[ $status == 201 ]] || fail "cannot upload $name ($status)"
    echo "Uploaded $name" >&2
  done
  if [[ $IS_NEW_FORMAT == 1 && -x $here/release-number.sh ]]; then
    "$here/release-number.sh" publish core "$tag" --commit "$COMMIT" >&2
  fi
}

# 優先從已發出的新格式 core-* Release（依 2.4 版本排序最新在前）尋找相同 serverTree 與 serverVersion 的 macOS 包；
# 過渡期尚無新格式 macOS 包時，退回查凍結的 preview 與 releases/latest 的舊固定名。
reuse_backend() {
  local out=$1 source meta url tree version candidate_tag candidate_url
  if api "releases?per_page=100" >"$work/releases.json" 2>/dev/null; then
    while IFS=$'\t' read -r candidate_tag candidate_url; do
      [[ -n $candidate_url ]] || continue
      rm -rf "$work/reuse"
      mkdir -p "$work/reuse"
      download "$candidate_url" "$work/reuse/bundle.tar.gz" || continue
      tar -xzf "$work/reuse/bundle.tar.gz" -C "$work/reuse" tap-code/release.json tap-code/tap-code-server 2>/dev/null || continue
      meta=$work/reuse/tap-code/release.json
      tree=$(pick "$meta" 'v.serverTree')
      version=$(pick "$meta" 'v.serverVersion')
      [[ $tree == "$SERVER_TREE" && $version == "$SERVER_VERSION" ]] || continue
      install -m 0755 "$work/reuse/tap-code/tap-code-server" "$out"
      echo "Reusing the macOS backend from $candidate_tag (serverTree $tree, version $version)" >&2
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
        const names = [`tap-code-kernel-${v.t}-${plat}.tar.gz`, `tap-code-core-${v.t}-${plat}.tar.gz`];
        const asset = names.map((n) => (r.assets || []).find((a) => a && a.name === n)).find(Boolean);
        if (asset && asset.url) console.log(`${r.tag_name}\t${asset.url}`);
      }
    ' "$work/releases.json")
  fi
  for source in "releases/tags/preview" "releases/latest"; do
    api "$source" >"$work/source.json" 2>/dev/null || continue
    url=$(asset_url "$work/source.json" "tap-code-$PLATFORM.tar.gz")
    [[ -n $url ]] || continue
    rm -rf "$work/reuse"
    mkdir -p "$work/reuse"
    download "$url" "$work/reuse/bundle.tar.gz" || continue
    tar -xzf "$work/reuse/bundle.tar.gz" -C "$work/reuse" tap-code/release.json tap-code/tap-code-server 2>/dev/null || continue
    meta=$work/reuse/tap-code/release.json
    tree=$(pick "$meta" 'v.serverTree')
    version=$(pick "$meta" 'v.serverVersion')
    [[ $tree == "$SERVER_TREE" && $version == "$SERVER_VERSION" ]] || continue
    install -m 0755 "$work/reuse/tap-code/tap-code-server" "$out"
    echo "Reusing the macOS backend from $source (serverTree $tree, version $version)" >&2
    return 0
  done
  return 1
}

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
        echo "Release $check_tag already has the macOS bundle for $check_version" >&2
        echo "need_compile=false"
        exit 0
      fi
    fi
  fi
  if reuse_backend "$work/tap-code-server"; then
    echo "need_compile=false"
  else
    echo "No reusable macOS backend found (serverTree $SERVER_TREE, version $SERVER_VERSION); Mac compile required" >&2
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
      echo "Release $tag already has the macOS bundle for $VERSION" >&2
      echo "need_compile=false"
    elif reuse_backend "$work/tap-code-server"; then
      package_with "$work/tap-code-server"
      audit_all
      upload_all
      echo "need_compile=false"
    else
      echo "The backend of $VERSION has no macOS build yet (serverTree $SERVER_TREE); it will be built on the Mac" >&2
      echo "need_compile=true"
    fi
    print_info
    ;;
  package)
    binary=$3
    expected_version=${4:-}
    expected_commit=${5:-}
    [[ -x $binary ]] || fail "no backend at $binary"
    if [[ -n $expected_version && $VERSION != "$expected_version" ]]; then
      fail "release $tag is at version $VERSION, not expected $expected_version; refusing to package mismatched macOS backend"
    fi
    if [[ -n $expected_commit ]]; then
      expected_short=${expected_commit:0:12}
      if [[ $COMMIT != "$expected_short" && ${expected_commit#"$COMMIT"} == "$expected_commit" ]]; then
        fail "release $tag is at commit $COMMIT, not expected $expected_short; refusing to package mismatched macOS backend"
      fi
    fi
    if [[ $(uname -s) == Darwin ]]; then
      [[ $("$binary" --version 2>/dev/null) == "tap-code-server $SERVER_VERSION" ]] ||
        fail "the backend reports $("$binary" --version 2>/dev/null), not $SERVER_VERSION"
    fi
    package_with "$binary"
    audit_all
    upload_all
    ;;
esac
