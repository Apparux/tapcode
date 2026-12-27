#!/usr/bin/env bash
# 將公開發佈倉的五個根檔案（install.sh、uninstall.sh、install.ps1、uninstall.ps1、README.md）與說明配圖（assets/*，來源 docs/assets/）同步至目標倉預設分支：
# - 來源預設依序為 scripts/install.sh、scripts/uninstall.sh、scripts/install.ps1、scripts/uninstall.ps1、docs/release-readme.zh-SG.md，以及 docs/assets/ 下的配圖（若存在）。
# - 共用 Contents API 比對與 CAS：內容一致略過不產生多餘提交；寫入遇 409（SHA 不符）或 422（建檔競寫缺 SHA）時
#   重讀最新狀態再試，達上限有界失敗；遇 5xx 或連線中斷亦做有界重試。
# - 只有腳本檔（install.sh、uninstall.sh、install.ps1、uninstall.ps1）套用預設倉庫取代，README.md 原樣同步不套用取代。
# - 帶 --verify-release <TAG> 時，以 install.sh 實際使用的匿名下載網址驗證附件與校驗碼可匿名下載且雜湊相符：
#   - 新格式 core-*：核對帶版本執行內核包與 .sha256（正式版 core-aa.bb 須三平台齊全且 releases/latest 轉址指向該 tag），不核對固定別名；
#   - 過渡舊格式（preview、vX.Y.Z）：保留舊別名與帶版本 .sha256 核對，待公開倉切換完成。
# - 防回退保護：在提交訊息記錄來源提交 SHA；若目標檔已由較新的後代提交同步，較舊 ref 自動略過並提示，不回退公開檔。
#
# 用法：
#   scripts/sync-install-script.sh [選項] <目標倉 owner/repo> [單一目標路徑]
# 選項：
#   --verify-release <TAG>   同步前先驗證對應 Release（preview 或 vX.Y.Z）的匿名下載附件與 checksum
#   --release-version <VER>  配合 --verify-release 指定本次版本，精確核對 tap-code-<VER>-linux-x64.tar.gz.sha256
#   --verify-commit          配合 --verify-release 核對該 Release 的 release.json.commit 與 --source-commit 一致
#   --source-commit <SHA>    標記來源提交 SHA（預設自動讀取目前 git HEAD，供防回退比對）
#   --allow-unordered        略過來源提交先後順序檢查（僅在上次來源提交已刪除或分支分叉時手動恢復使用）
#   --install-src <PATH>      覆寫 install.sh 來源路徑（預設 scripts/install.sh）
#   --uninstall-src <PATH>    覆寫 uninstall.sh 來源路徑（預設 scripts/uninstall.sh）
#   --install-ps1-src <PATH>  覆寫 install.ps1 來源路徑（預設 scripts/install.ps1）
#   --uninstall-ps1-src <PATH> 覆寫 uninstall.ps1 來源路徑（預設 scripts/uninstall.ps1）
#   --readme-src <PATH>       覆寫 README.md 來源路徑（預設 docs/release-readme.zh-SG.md）
#   --assets-dir <DIR>        覆寫 assets/* 配圖來源目錄（預設 docs/assets；目錄不存在時略過配圖）
#   --file <REMOTE_PATH>      只同步指定目標路徑（可重複：install.sh、uninstall.sh、install.ps1、uninstall.ps1、README.md、assets/<檔名>）
#   --max-attempts <N>       Contents API 遇 409/422 重試次數上限（預設 5）
# 環境：GH_TOKEN；可選 GITHUB_API_URL、GITHUB_WEB_URL（供測試換成假伺服器）、
# TAP_CODE_HTTP_RETRIES（預設 3）、TAP_CODE_RETRY_DELAY（秒，預設 1）。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

VERIFY_TAG=''
VERIFY_VERSION=''
VERIFY_COMMIT=0
SOURCE_COMMIT=''
EXPLICIT_SOURCE_COMMIT=0
ALLOW_UNORDERED=0
INSTALL_SRC='scripts/install.sh'
UNINSTALL_SRC='scripts/uninstall.sh'
INSTALL_PS1_SRC='scripts/install.ps1'
UNINSTALL_PS1_SRC='scripts/uninstall.ps1'
README_SRC='docs/release-readme.zh-SG.md'
ASSETS_DIR='docs/assets'
MAX_ATTEMPTS=5
FILES=()
POSITIONAL=()

while [[ $# -gt 0 ]]; do
  case $1 in
    --verify-release)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --verify-release requires a tag" >&2; exit 2; }
      VERIFY_TAG=$2
      shift 2
      ;;
    --release-version)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --release-version requires a version" >&2; exit 2; }
      VERIFY_VERSION=$2
      shift 2
      ;;
    --verify-commit)
      VERIFY_COMMIT=1
      shift
      ;;
    --source-commit)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --source-commit requires a commit SHA" >&2; exit 2; }
      SOURCE_COMMIT=$2
      EXPLICIT_SOURCE_COMMIT=1
      shift 2
      ;;
    --allow-unordered)
      ALLOW_UNORDERED=1
      shift
      ;;
    --install-src)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --install-src requires a path" >&2; exit 2; }
      INSTALL_SRC=$2
      shift 2
      ;;
    --uninstall-src)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --uninstall-src requires a path" >&2; exit 2; }
      UNINSTALL_SRC=$2
      shift 2
      ;;
    --install-ps1-src)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --install-ps1-src requires a path" >&2; exit 2; }
      INSTALL_PS1_SRC=$2
      shift 2
      ;;
    --uninstall-ps1-src)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --uninstall-ps1-src requires a path" >&2; exit 2; }
      UNINSTALL_PS1_SRC=$2
      shift 2
      ;;
    --readme-src)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --readme-src requires a path" >&2; exit 2; }
      README_SRC=$2
      shift 2
      ;;
    --assets-dir)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --assets-dir requires a directory path" >&2; exit 2; }
      ASSETS_DIR=$2
      shift 2
      ;;
    --file)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --file requires a remote path" >&2; exit 2; }
      FILES+=("$2")
      shift 2
      ;;
    --max-attempts)
      [[ $# -ge 2 ]] || { echo "sync-install-script: --max-attempts requires a positive integer" >&2; exit 2; }
      MAX_ATTEMPTS=$2
      shift 2
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do POSITIONAL+=("$1"); shift; done
      ;;
    -*)
      echo "sync-install-script: unknown option: $1" >&2
      exit 2
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

[[ ${#POSITIONAL[@]} -ge 1 && ${#POSITIONAL[@]} -le 2 ]] || {
  echo "usage: scripts/sync-install-script.sh [OPTIONS] TARGET_REPO [REMOTE_PATH]" >&2
  exit 2
}
[[ $MAX_ATTEMPTS =~ ^[1-9][0-9]*$ ]] || {
  echo "sync-install-script: invalid --max-attempts: $MAX_ATTEMPTS" >&2
  exit 2
}

REPO=${POSITIONAL[0]}
if [[ ${#POSITIONAL[@]} -eq 2 ]]; then
  FILES+=("${POSITIONAL[1]}")
fi
if [[ ${#FILES[@]} -eq 0 ]]; then
  FILES=(install.sh uninstall.sh install.ps1 uninstall.ps1 README.md)
  if [[ -n $ASSETS_DIR && -d $ASSETS_DIR ]]; then
    while IFS= read -r -d '' asset_file; do
      rel_asset=${asset_file#"$ASSETS_DIR"/}
      FILES+=("assets/$rel_asset")
    done < <(find "$ASSETS_DIR" -maxdepth 1 -type f \( -name '*.png' -o -name '*.webp' -o -name '*.svg' -o -name '*.jpg' \) -print0 | sort -z)
  fi
fi

if [[ -z $SOURCE_COMMIT ]] && command -v git >/dev/null 2>&1; then
  SOURCE_COMMIT=$(git rev-parse HEAD 2>/dev/null || true)
fi
if [[ $EXPLICIT_SOURCE_COMMIT == 1 && ! $SOURCE_COMMIT =~ ^[0-9a-f]{40}$ ]]; then
  echo "sync-install-script: invalid --source-commit (expected 40-char hex SHA): $SOURCE_COMMIT" >&2
  exit 2
fi

: "${GH_TOKEN:?}"
API=${GITHUB_API_URL:-https://api.github.com}
WEB=${GITHUB_WEB_URL:-https://github.com}
HTTP_RETRIES=${TAP_CODE_HTTP_RETRIES:-3}
RETRY_DELAY=${TAP_CODE_RETRY_DELAY:-1}
[[ $HTTP_RETRIES =~ ^[1-9][0-9]*$ ]] || {
  echo "sync-install-script: invalid TAP_CODE_HTTP_RETRIES: $HTTP_RETRIES" >&2
  exit 2
}

WORK=$(mktemp -d)
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
RESPONSE=$WORK/response
# 認證標頭經 0600 暫存設定檔傳入 curl，避免 token 出現在 /proc/<pid>/cmdline。
AUTH_CFG=$WORK/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)
STATUS=0

is_transient_status() {
  local code=$1
  [[ $code == 0 || $code == 000 || ($code =~ ^[0-9]+$ && $code -ge 500) ]]
}

retry_sleep() {
  [[ $RETRY_DELAY == 0 ]] || sleep "$RETRY_DELAY"
}

api() {
  local method=$1 path=$2 args attempt=1
  args=(-sS -o "$RESPONSE" -w '%{http_code}' -X "$method"
    -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  [[ $# -lt 3 ]] || args+=(-H 'Content-Type: application/json' --data-binary "@$3")
  while (( attempt <= HTTP_RETRIES )); do
    STATUS=$(curl "${args[@]}" "$API$path") || STATUS=0
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "Transient API error ($STATUS) on $method $path (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    retry_sleep
    attempt=$((attempt + 1))
  done
}

fail() {
  echo "sync-install-script: $*" >&2
  exit 1
}

# 純匿名下載（不帶 Authorization 標頭），比照公開使用者以 install.sh 實際下載的路徑，並對 5xx／斷線做有界重試。
download_anonymous() {
  local url=$1 dest=$2 attempt=1
  while (( attempt <= HTTP_RETRIES )); do
    rm -f "$dest"
    STATUS=$(curl -sS -L -o "$dest" -w '%{http_code}' "$url") || STATUS=0
    if [[ $STATUS == 200 && -s $dest ]]; then
      return 0
    fi
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "Transient download error ($STATUS) on $url (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    retry_sleep
    attempt=$((attempt + 1))
  done
}

verify_release_downloadable() {
  local tag=$1
  api GET "/repos/$REPO/releases/tags/$tag"
  [[ $STATUS == 200 ]] || fail "release $tag on $REPO is not readable ($STATUS)"

  if [[ $tag == core-* ]]; then
    local ver=${tag#core-} is_stable=1
    [[ $ver != pre-* ]] || is_stable=0
    if [[ -n $VERIFY_VERSION && $VERIFY_VERSION != "$ver" ]]; then
      fail "--release-version ($VERIFY_VERSION) does not match tag $tag"
    fi

    local meta is_draft present_bundles missing_msg
    meta=$(VER=$ver IS_STABLE=$is_stable node -e '
      const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}");
      const ver = process.env.VER;
      const isStable = process.env.IS_STABLE === "1";
      const names = new Set((r.assets || []).map((a) => a.name));
      // 每個平台的包：純執行內核是 tap-code-kernel-…，過渡格式與更早的是 tap-code-core-…（兩種都有時核對前者）。
      const plats = [["linux-x64", "tar.gz"], ["macos-arm64", "tar.gz"], ["windows-x64", "zip"]];
      const missing = [];
      if (!names.has(`tap-code-core-${ver}-release.json`)) {
        missing.push(`tap-code-core-${ver}-release.json`);
      }
      const present = [];
      for (const [plat, ext] of plats) {
        const cands = [`tap-code-kernel-${ver}-${plat}.${ext}`, `tap-code-core-${ver}-${plat}.${ext}`];
        const b = cands.find((n) => names.has(n) || names.has(n + ".sha256"));
        const required = isStable || plat === "linux-x64";
        if (!b) {
          if (required) missing.push(`${cands[0]} (or ${cands[1]})`);
          continue;
        }
        const hasB = names.has(b);
        const hasS = names.has(b + ".sha256");
        if (!hasB) missing.push(b);
        if (!hasS) missing.push(b + ".sha256");
        if (hasB && hasS) present.push(b);
      }
      console.log(r.draft ? "1" : "0");
      console.log(missing.join(", "));
      console.log(present.join(" "));
    ' "$RESPONSE")
    is_draft=$(printf '%s\n' "$meta" | sed -n '1p')
    missing_msg=$(printf '%s\n' "$meta" | sed -n '2p')
    present_bundles=$(printf '%s\n' "$meta" | sed -n '3p')
    [[ $is_draft == 0 ]] || fail "release $tag on $REPO is still a draft"
    [[ -z $missing_msg ]] || fail "release $tag on $REPO is missing required assets: $missing_msg"

    if (( is_stable )); then
      local latest_tag redir_status loc
      api GET "/repos/$REPO/releases/latest"
      [[ $STATUS == 200 ]] || fail "latest release on $REPO is not readable ($STATUS)"
      latest_tag=$(node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}"); console.log(r.tag_name || "");' "$RESPONSE")
      [[ $latest_tag == "$tag" ]] || fail "latest release on $REPO points to $latest_tag instead of $tag"

      redir_status=$(curl -sS -I -D "$WORK/latest-hdr" -o /dev/null -w '%{http_code}' "$WEB/$REPO/releases/latest") || redir_status=0
      if [[ $redir_status == 301 || $redir_status == 302 || $redir_status == 303 || $redir_status == 307 || $redir_status == 308 ]]; then
        loc=$(awk '{ sub(/\r$/, "", $0); pos = index($0, ":"); if (pos > 0 && tolower(substr($0, 1, pos - 1)) == "location") { val = substr($0, pos + 1); sub(/^[ \t]+/, "", val); sub(/[ \t]+$/, "", val); found = val } } END { print found }' "$WORK/latest-hdr")
        [[ $loc == */releases/tag/"$tag" ]] || fail "$WEB/$REPO/releases/latest redirects to '$loc' instead of /releases/tag/$tag"
      else
        fail "$WEB/$REPO/releases/latest did not redirect to $tag (HTTP $redir_status)"
      fi
    fi

    local dl_base="$WEB/$REPO/releases/download/$tag"
    local vdir="$WORK/verify"
    mkdir -p "$vdir"
    local bundle
    for bundle in $present_bundles; do
      download_anonymous "$dl_base/$bundle" "$vdir/$bundle"
      [[ $STATUS == 200 && -s "$vdir/$bundle" ]] ||
        fail "cannot anonymously download $bundle from $dl_base ($STATUS)"
      download_anonymous "$dl_base/$bundle.sha256" "$vdir/$bundle.sha256"
      [[ $STATUS == 200 && -s "$vdir/$bundle.sha256" ]] ||
        fail "cannot anonymously download $bundle.sha256 from $dl_base ($STATUS)"
      (cd "$vdir" && sha256sum -c "$bundle.sha256" >/dev/null) ||
        fail "checksum verification failed for $bundle on $tag"
    done

    if [[ $VERIFY_COMMIT == 1 ]]; then
      [[ $SOURCE_COMMIT =~ ^[0-9a-f]{40}$ ]] ||
        fail "--verify-commit requires a valid 40-char --source-commit"
      local release_json_name="tap-code-core-${ver}-release.json"
      download_anonymous "$dl_base/$release_json_name" "$vdir/$release_json_name"
      [[ $STATUS == 200 && -s "$vdir/$release_json_name" ]] ||
        fail "cannot anonymously download $release_json_name from $dl_base ($STATUS)"
      local published_commit
      published_commit=$(node -e '
        const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}");
        if (m.commit) console.log(String(m.commit));
      ' "$vdir/$release_json_name")
      [[ -n $published_commit ]] ||
        fail "published $release_json_name on $tag has no commit field"
      if [[ ${SOURCE_COMMIT#"$published_commit"} == "$SOURCE_COMMIT" ]]; then
        fail "source commit ${SOURCE_COMMIT:0:12} does not match published release commit $published_commit on $tag; please set ref to $published_commit"
      fi
    fi
    echo "Verified downloadable Core bundles ($present_bundles) and checksums on $REPO ($tag)"
    return 0
  fi

  local meta is_draft has_alias has_alias_sha versioned_sha versioned_count
  meta=$(VERIFY_VERSION=$VERIFY_VERSION node -e '
    const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}");
    const assets = r.assets || [];
    const has = (name) => assets.some((a) => a.name === name) ? "1" : "0";
    const wantVer = process.env.VERIFY_VERSION || "";
    let versioned = "";
    let count = 0;
    if (wantVer) {
      const exact = `tap-code-${wantVer}-linux-x64.tar.gz.sha256`;
      if (assets.some((a) => a.name === exact)) {
        versioned = exact;
        count = 1;
      }
    } else {
      const matches = assets
        .filter((a) => /^tap-code-.+-linux-x64\.tar\.gz\.sha256$/.test(a.name))
        .map((a) => a.name);
      count = matches.length;
      if (count === 1) versioned = matches[0];
    }
    console.log(r.draft ? "1" : "0");
    console.log(has("tap-code-linux-x64.tar.gz"));
    console.log(has("tap-code-linux-x64.tar.gz.sha256"));
    console.log(versioned);
    console.log(String(count));
  ' "$RESPONSE")
  is_draft=$(printf '%s\n' "$meta" | sed -n '1p')
  has_alias=$(printf '%s\n' "$meta" | sed -n '2p')
  has_alias_sha=$(printf '%s\n' "$meta" | sed -n '3p')
  versioned_sha=$(printf '%s\n' "$meta" | sed -n '4p')
  versioned_count=$(printf '%s\n' "$meta" | sed -n '5p')
  [[ $is_draft == 0 ]] || fail "release $tag on $REPO is still a draft"
  [[ $has_alias == 1 ]] || fail "release $tag on $REPO is missing tap-code-linux-x64.tar.gz"
  [[ $has_alias_sha == 1 ]] || fail "release $tag on $REPO is missing tap-code-linux-x64.tar.gz.sha256"
  if [[ -n $VERIFY_VERSION ]]; then
    [[ -n $versioned_sha ]] ||
      fail "release $tag on $REPO is missing tap-code-${VERIFY_VERSION}-linux-x64.tar.gz.sha256"
  elif [[ $versioned_count -gt 1 ]]; then
    fail "release $tag on $REPO has $versioned_count versioned linux checksum files; pass --release-version to select the current version"
  else
    [[ -n $versioned_sha ]] || fail "release $tag on $REPO is missing versioned tap-code-<version>-linux-x64.tar.gz.sha256"
  fi

  local dl_base latest_tag
  if [[ $tag == preview ]]; then
    dl_base="$WEB/$REPO/releases/download/preview"
  else
    api GET "/repos/$REPO/releases/latest"
    [[ $STATUS == 200 ]] || fail "latest release on $REPO is not readable ($STATUS)"
    latest_tag=$(node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}"); console.log(r.tag_name || "");' "$RESPONSE")
    [[ $latest_tag == "$tag" ]] || fail "latest release on $REPO points to $latest_tag instead of $tag"
    dl_base="$WEB/$REPO/releases/latest/download"
  fi

  local vdir="$WORK/verify"
  mkdir -p "$vdir"
  download_anonymous "$dl_base/tap-code-linux-x64.tar.gz" "$vdir/tap-code-linux-x64.tar.gz"
  [[ $STATUS == 200 && -s "$vdir/tap-code-linux-x64.tar.gz" ]] ||
    fail "cannot anonymously download tap-code-linux-x64.tar.gz from $dl_base ($STATUS)"
  download_anonymous "$dl_base/tap-code-linux-x64.tar.gz.sha256" "$vdir/tap-code-linux-x64.tar.gz.sha256"
  [[ $STATUS == 200 && -s "$vdir/tap-code-linux-x64.tar.gz.sha256" ]] ||
    fail "cannot anonymously download tap-code-linux-x64.tar.gz.sha256 from $dl_base ($STATUS)"
  download_anonymous "$dl_base/$versioned_sha" "$vdir/$versioned_sha"
  [[ $STATUS == 200 && -s "$vdir/$versioned_sha" ]] ||
    fail "cannot anonymously download $versioned_sha from $dl_base ($STATUS)"

  (cd "$vdir" && sha256sum -c tap-code-linux-x64.tar.gz.sha256 >/dev/null) ||
    fail "checksum verification failed for tap-code-linux-x64.tar.gz on $tag"

  local alias_hash versioned_hash
  alias_hash=$(awk 'NR == 1 { print $1 }' "$vdir/tap-code-linux-x64.tar.gz.sha256")
  versioned_hash=$(awk 'NR == 1 { print $1 }' "$vdir/$versioned_sha")
  [[ -n $alias_hash && $alias_hash == "$versioned_hash" ]] ||
    fail "alias checksum ($alias_hash) does not match versioned checksum ($versioned_hash) on $tag"

  if [[ $VERIFY_COMMIT == 1 ]]; then
    [[ $SOURCE_COMMIT =~ ^[0-9a-f]{40}$ ]] ||
      fail "--verify-commit requires a valid 40-char --source-commit"
    local release_json_name="${versioned_sha%-linux-x64.tar.gz.sha256}-release.json"
    download_anonymous "$dl_base/$release_json_name" "$vdir/$release_json_name"
    [[ $STATUS == 200 && -s "$vdir/$release_json_name" ]] ||
      fail "cannot anonymously download $release_json_name from $dl_base ($STATUS)"
    local published_commit
    published_commit=$(node -e '
      const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}");
      if (m.commit) console.log(String(m.commit));
    ' "$vdir/$release_json_name")
    [[ -n $published_commit ]] ||
      fail "published $release_json_name on $tag has no commit field"
    if [[ ${SOURCE_COMMIT#"$published_commit"} == "$SOURCE_COMMIT" ]]; then
      fail "source commit ${SOURCE_COMMIT:0:12} does not match published release commit $published_commit on $tag; please set ref to $published_commit"
    fi
  fi
  echo "Verified downloadable Linux Core bundle and checksum on $REPO ($tag)"
}

# 準備本地要同步的檔案：僅腳本套用 REPO 預設值取代，README 原樣保留。
prepare_file() {
  local remote_path=$1 out=$2 src='' mode=''
  case $remote_path in
    install.sh)
      src=$INSTALL_SRC
      mode=script_required_repo
      ;;
    uninstall.sh)
      src=$UNINSTALL_SRC
      mode=script_optional_repo
      ;;
    install.ps1)
      src=$INSTALL_PS1_SRC
      mode=ps1_required_repo
      ;;
    uninstall.ps1)
      src=$UNINSTALL_PS1_SRC
      mode=ps1_optional_repo
      ;;
    README.md)
      src=$README_SRC
      mode=raw
      ;;
    assets/*)
      local asset_name=${remote_path#assets/}
      if [[ -z $asset_name || $asset_name == */* || $asset_name == .* || $asset_name == *..* ]]; then
        fail "unsupported sync target: $remote_path"
      fi
      src="$ASSETS_DIR/$asset_name"
      mode=raw
      ;;
    *)
      fail "unsupported sync target: $remote_path"
      ;;
  esac
  [[ -f $src && -s $src ]] || fail "missing or empty source file for $remote_path: $src"
  case $mode in
    script_required_repo)
      sed "s|^REPO=\${TAP_CODE_REPO:-[^}]*}|REPO=\${TAP_CODE_REPO:-$REPO}|" "$src" >"$out"
      grep -qF "REPO=\${TAP_CODE_REPO:-$REPO}" "$out" ||
        fail "cannot render REPO default for $remote_path ($REPO)"
      ;;
    script_optional_repo)
      if grep -qE '^REPO=\$\{TAP_CODE_REPO:-[^}]*\}' "$src"; then
        sed "s|^REPO=\${TAP_CODE_REPO:-[^}]*}|REPO=\${TAP_CODE_REPO:-$REPO}|" "$src" >"$out"
        grep -qF "REPO=\${TAP_CODE_REPO:-$REPO}" "$out" ||
          fail "cannot render REPO default for $remote_path ($REPO)"
      else
        cp "$src" "$out"
      fi
      ;;
    ps1_required_repo)
      sed "s|^\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '[^']*' }|\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '$REPO' }|" "$src" >"$out"
      grep -qF "\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '$REPO' }" "$out" ||
        fail "cannot render REPO default for $remote_path ($REPO)"
      ;;
    ps1_optional_repo)
      if grep -qE "^\\\$Repo = if \\(\\\$env:TAP_CODE_REPO\\) \\{ \\\$env:TAP_CODE_REPO \\} else \\{ '[^']*' \\}" "$src"; then
        sed "s|^\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '[^']*' }|\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '$REPO' }|" "$src" >"$out"
        grep -qF "\$Repo = if (\$env:TAP_CODE_REPO) { \$env:TAP_CODE_REPO } else { '$REPO' }" "$out" ||
          fail "cannot render REPO default for $remote_path ($REPO)"
      else
        cp "$src" "$out"
      fi
      ;;
    raw)
      cp "$src" "$out"
      ;;
  esac
}

# 防回退檢查（fail-closed）：遠端檔案已存在且內容不同時，核對最近一次同步紀錄的來源提交 SHA。
# - 帶 --allow-unordered 時略過檢查並印出提示（用於上次來源提交已被清理或分支分叉時的手動恢復）。
# - 本次為嚴格祖先（較舊 ref）：印出提示並回傳 0（略過覆寫）。
# - 本次為同提交或嚴格後代、或遠端舊提交尚未記錄 (source: ...)：回傳 1（允許覆寫）。
# - 無法判斷（commits API 失敗、本機找不到提交、git 拒絕讀取、或兩分支分叉互不為祖先）：明確失敗標紅並提示恢復方法。
check_source_ordering() {
  local remote_path=$1 prev_src=''
  local hint='To recover without rebuilding or re-uploading release assets, rerun sync-install-script.sh with --allow-unordered after verifying this ref is intentional.'
  if [[ $ALLOW_UNORDERED == 1 ]]; then
    echo "Warning: --allow-unordered enabled; skipping source commit ordering check for $REPO/$remote_path" >&2
    return 1
  fi
  if [[ -z $SOURCE_COMMIT ]]; then
    if [[ $EXPLICIT_SOURCE_COMMIT == 1 ]]; then
      fail "missing --source-commit; refusing to overwrite $REPO/$remote_path. $hint"
    fi
    return 1
  fi
  [[ $SOURCE_COMMIT =~ ^[0-9a-f]{40}$ ]] ||
    fail "invalid source commit $SOURCE_COMMIT; refusing to overwrite $REPO/$remote_path. $hint"

  api GET "/repos/$REPO/commits?path=$remote_path&sha=$BRANCH&per_page=1"
  [[ $STATUS == 200 ]] ||
    fail "cannot read commit history for $REPO/$remote_path ($STATUS); refusing to overwrite without ordering check. $hint"
  prev_src=$(node -e '
    const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
    const msg = Array.isArray(list) ? (list[0]?.commit?.message || "") : "";
    const m = msg.match(/\(source:\s*([0-9a-f]{40})\)/);
    if (m) console.log(m[1]);
  ' "$RESPONSE")
  [[ -n $prev_src ]] || return 1
  [[ $prev_src != "$SOURCE_COMMIT" ]] || return 1

  command -v git >/dev/null 2>&1 ||
    fail "git is unavailable to verify commit ordering for $REPO/$remote_path (already synced from $prev_src); refusing to overwrite. $hint"
  git rev-parse --git-dir >/dev/null 2>&1 ||
    fail "git cannot read this repository (check safe.directory) while verifying $REPO/$remote_path; refusing to overwrite. $hint"
  git cat-file -e "$SOURCE_COMMIT^{commit}" 2>/dev/null ||
    fail "source commit $SOURCE_COMMIT not found locally while verifying $REPO/$remote_path; refusing to overwrite. $hint"
  # 公開倉庫自己發佈時（來源提交帶著 release-source.json），歷史是完整的、main 也不准改寫：上一次的來源不在這裡，表示那是
  # 改由公開倉庫發佈之前、從開發倉庫同步的紀錄，之後每次都會記公開倉庫的提交。
  if ! git cat-file -e "$prev_src^{commit}" 2>/dev/null &&
    git cat-file -e "$SOURCE_COMMIT:release-source.json" 2>/dev/null &&
    [[ $(git rev-parse --is-shallow-repository 2>/dev/null) == false ]]; then
    echo "$REPO/$remote_path was last synced from a commit outside this repository; updating it from ${SOURCE_COMMIT:0:12}"
    return 1
  fi
  git cat-file -e "$prev_src^{commit}" 2>/dev/null ||
    fail "previously synced source commit $prev_src not found locally while verifying $REPO/$remote_path; refusing to overwrite. $hint"

  if git merge-base --is-ancestor "$SOURCE_COMMIT" "$prev_src" 2>/dev/null; then
    echo "Skipping $REPO/$remote_path: source ${SOURCE_COMMIT:0:12} is older than already synced ${prev_src:0:12}"
    return 0
  fi
  if git merge-base --is-ancestor "$prev_src" "$SOURCE_COMMIT" 2>/dev/null; then
    return 1
  fi
  fail "diverged history for $REPO/$remote_path: source ${SOURCE_COMMIT:0:12} and already synced ${prev_src:0:12} are not ancestor/descendant; refusing to overwrite. $hint"
}

is_conflict_422() {
  node -e '
    try {
      const body = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}");
      const msg = String(body.message || "");
      process.exit(/\bsha\b/i.test(msg) ? 0 : 1);
    } catch {
      process.exit(1);
    }
  ' "$RESPONSE"
}

# 共用 Contents API 比對與 CAS：內容一致略過；遇 409 或缺 sha 的 422 競寫重讀再試，超過上限有界失敗。
sync_one() {
  local remote_path=$1 rendered=$2 attempt=1 existing_sha same payload
  while (( attempt <= MAX_ATTEMPTS )); do
    api GET "/repos/$REPO/contents/$remote_path?ref=$BRANCH"
    existing_sha=''
    if [[ $STATUS == 200 ]]; then
      same=$(node -e '
        const fs = require("fs");
        const remote = JSON.parse(fs.readFileSync(process.argv[1], "utf8") || "{}");
        const want = fs.readFileSync(process.argv[2]);
        const have = Buffer.from((remote.content || "").replace(/\s+/g, ""), "base64");
        // 超過 1 MB 的檔案不回傳內容（encoding 為 none），改以 git blob 的 sha 比對，否則每次都會多一筆沒有改動的提交。
        const blob = require("crypto").createHash("sha1").update("blob " + want.length + "\0").update(want).digest("hex");
        const same = Buffer.compare(have, want) === 0 || (remote.encoding === "none" && remote.sha === blob);
        console.log(same ? "1" : "0");
        if (remote.sha) process.stderr.write(remote.sha);
      ' "$RESPONSE" "$rendered" 2>"$WORK/sha")
      existing_sha=$(cat "$WORK/sha")
      if [[ $same == 1 ]]; then
        echo "$REPO/$remote_path is already up to date"
        return 0
      fi
      if check_source_ordering "$remote_path"; then
        return 0
      fi
    elif [[ $STATUS != 404 ]]; then
      fail "cannot read $REPO/$remote_path ($STATUS)"
    fi

    RENDERED=$rendered BRANCH=$BRANCH EXISTING_SHA=$existing_sha REMOTE_PATH=$remote_path SOURCE_COMMIT=$SOURCE_COMMIT node -e '
      const fs = require("fs");
      const suffix = /^[0-9a-f]{40}$/.test(process.env.SOURCE_COMMIT || "")
        ? " (source: " + process.env.SOURCE_COMMIT + ")"
        : "";
      const body = {
        message: "Sync " + process.env.REMOTE_PATH + suffix,
        content: fs.readFileSync(process.env.RENDERED).toString("base64"),
        branch: process.env.BRANCH,
      };
      if (process.env.EXISTING_SHA) body.sha = process.env.EXISTING_SHA;
      fs.writeFileSync(process.argv[1], JSON.stringify(body));
    ' "$WORK/payload.json"
    api PUT "/repos/$REPO/contents/$remote_path" "$WORK/payload.json"
    if [[ $STATUS == 200 || $STATUS == 201 ]]; then
      echo "Synced $remote_path to $REPO ($BRANCH)"
      return 0
    elif [[ $STATUS == 409 ]] || { [[ $STATUS == 422 ]] && is_conflict_422; }; then
      if (( attempt == MAX_ATTEMPTS )); then
        fail "conflict persisting $REPO/$remote_path after $MAX_ATTEMPTS attempts ($STATUS)"
      fi
      echo "Conflict updating $REPO/$remote_path ($STATUS, attempt $attempt/$MAX_ATTEMPTS); rereading" >&2
      attempt=$((attempt + 1))
      continue
    else
      fail "cannot update $REPO/$remote_path ($STATUS)"
    fi
  done
}

# 先驗本地來源檔齊全、格式合法，再檢查遠端 Release 與執行同步。
RENDER_DIR="$WORK/rendered"
mkdir -p "$RENDER_DIR"
for idx in "${!FILES[@]}"; do
  prepare_file "${FILES[$idx]}" "$RENDER_DIR/$idx"
done

if [[ -n $VERIFY_TAG ]]; then
  verify_release_downloadable "$VERIFY_TAG"
fi

api GET "/repos/$REPO"
[[ $STATUS == 200 ]] || fail "cannot read target repository $REPO ($STATUS)"
BRANCH=$(node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "{}"); console.log(r.default_branch || "main");' "$RESPONSE")

for idx in "${!FILES[@]}"; do
  sync_one "${FILES[$idx]}" "$RENDER_DIR/$idx"
done
