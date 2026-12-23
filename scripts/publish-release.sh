#!/usr/bin/env bash
# 將已打包並通過發佈前掃描的帶版本附件上傳到指定的 GitHub Release（core-pre-* / core-* / app-pre-* / app-*），
# 接著呼叫 scripts/release-number.sh publish 更新「下载哪个」說明並依規則轉正，最後呼叫 prune 保留最近 20 個預覽版。
# 不再操作凍結的舊 preview Release，也不上傳任何不帶版本號的固定別名。
#
# 用法：scripts/publish-release.sh <core|app> <tag> <ASSET_DIR>
# 環境變數：GH_TOKEN、GITHUB_REPOSITORY、TAP_CODE_SOURCE_SHA（預設 GITHUB_SHA）、
#           TAP_CODE_TARGET_REPO（跨倉優先）、TAP_CODE_ALLOW_NON_HEAD=1、
#           TAP_CODE_PUBLIC_NOTES=1、TAP_CODE_RELEASE_SUMMARY、
#           GITHUB_API_URL、GITHUB_UPLOADS_URL、TAP_CODE_KEEP_PREVIEWS（預設 20）。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/.."

# 過渡相容：2 參數呼叫 preview|stable <DIR> 時走舊格式發佈；3 參數 core|app <TAG> <DIR> 走新格式雙線獨立 tag。
if [[ $# -eq 2 && ($1 == preview || $1 == stable) ]]; then
  kind=$1
  dir=$2
  SOURCE_SHA=${TAP_CODE_SOURCE_SHA:-${GITHUB_SHA:-}}
  : "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${SOURCE_SHA:?}"
  API=${GITHUB_API_URL:-https://api.github.com}
  UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}
  REPO=${TAP_CODE_TARGET_REPO:-$GITHUB_REPOSITORY}
  CROSS_REPO=0
  [[ $REPO == "$GITHUB_REPOSITORY" ]] || CROSS_REPO=1
  eval "$(scripts/release-version.sh "$SOURCE_SHA")"

  WORK=$(mktemp -d)
  chmod 700 "$WORK"
  RESPONSE=$WORK/response
  # GitHub 上預覽版現在的說明：新的一版接在它前面。
  BEFORE=$WORK/before
  # 認證標頭透過 0600 暫存設定檔交給 curl，不放進命令列參數（避免 /proc/<pid>/cmdline 洩漏 token）。
  AUTH_CFG=$WORK/curl-auth.cfg
  (
    umask 077
    node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
    chmod 600 "$AUTH_CFG"
  )
  STAGED_IDS=()
  cleanup() {
    local sid
    if [[ ${#STAGED_IDS[@]} -gt 0 && -f $AUTH_CFG ]]; then
      for sid in "${STAGED_IDS[@]}"; do
        [[ -n $sid ]] || continue
        curl -sS -o /dev/null -X DELETE -K "$AUTH_CFG" \
          -H 'Accept: application/vnd.github+json' \
          -H 'X-GitHub-Api-Version: 2022-11-28' \
          "$API/repos/$REPO/releases/assets/$sid" >/dev/null 2>&1 || true
      done
    fi
    rm -rf "$WORK"
  }
  trap cleanup EXIT
  STATUS=0
  HTTP_RETRIES=${TAP_CODE_HTTP_RETRIES:-3}
  RETRY_DELAY=${TAP_CODE_RETRY_DELAY:-1}
  is_transient_status() {
    local code=$1
    [[ $code == 0 || $code == 000 || ($code =~ ^[0-9]+$ && $code -ge 500) ]]
  }
  # 呼叫 GitHub API：回應寫進 $RESPONSE，狀態碼記在 STATUS（不要放在 $(…) 裡呼叫，STATUS 會留在子殼層）。
  api() {
    local method=$1 path=$2 args
    args=(-sS -o "$RESPONSE" -w '%{http_code}' -X "$method"
      -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json'
      -H 'X-GitHub-Api-Version: 2022-11-28')
    [[ $# -lt 3 ]] || args+=(-H 'Content-Type: application/json' --data-binary "$3")
    STATUS=$(curl "${args[@]}" "$API$path") || STATUS=0
  }
  # 切換階段（刪除舊附件與改名暫存附件）專用有界重試：遇 5xx 或連線中斷自動重試，降低切換中斷導致 404 的機率。
  api_retry() {
    local attempt=1
    while (( attempt <= HTTP_RETRIES )); do
      api "$@"
      if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
        return 0
      fi
      echo "Transient API error ($STATUS) on $1 $2 (attempt $attempt/$HTTP_RETRIES); retrying" >&2
      [[ $RETRY_DELAY == 0 ]] || sleep "$RETRY_DELAY"
      attempt=$((attempt + 1))
    done
  }
  fail() {
    echo "publish-release: $*" >&2
    exit 1
  }
  # 回應裡的一項：json '.id'、json '.map(a => a.name).join("\n")'。
  json() {
    node -e '
      const value = new Function("v", "return v" + process.argv[1])(
        JSON.parse(require("fs").readFileSync(process.argv[2], "utf8") || "null"),
      );
      if (value !== undefined && value !== null) console.log(value);' "$1" "$RESPONSE"
  }
  # 建 Release 或改名稱、說明時送的 JSON（說明有引號、換行，交給 node 編碼）。
  fields() {
    TAG=$1 NAME=$2 BODY=$3 PRE=$4 DRAFT=${5:-false} LATEST=${6:-auto} node -e '
      const pre = process.env.PRE === "true";
      const draft = process.env.DRAFT === "true";
      const latest = process.env.LATEST === "auto" ? (pre ? "false" : "true") : process.env.LATEST;
      console.log(JSON.stringify({
        tag_name: process.env.TAG,
        name: process.env.NAME,
        body: process.env.BODY,
        prerelease: pre,
        draft,
        make_latest: latest,
      }));'
  }
  # 按版本分段的更新说明（见 scripts/release-notes.sh）：后端照正在用的版本只留比它新的那几段。
  notes() {
    TAP_CODE_PREVIOUS_NOTES=$BEFORE TAP_CODE_PUBLIC_REPO=$REPO scripts/release-notes.sh "$SOURCE_SHA"
  }
  # 跨倉發佈時，目標倉（無源碼）不存在源碼倉的 $SOURCE_SHA：改取目標倉預設分支目前的提交作為標籤指向。
  # 若目標倉為全新空倉（尚無預設分支），只建立一筆佔位 README.md 初始提交，不提前放入 install.sh／uninstall.sh。
  TAG_SHA=$SOURCE_SHA
  resolve_tag_sha() {
    if [[ $CROSS_REPO == 0 ]]; then
      TAG_SHA=$SOURCE_SHA
      return 0
    fi
    local branch init_payload
    api GET "/repos/$REPO"
    [[ $STATUS == 200 ]] || fail "cannot read target repository $REPO ($STATUS)"
    branch=$(json '.default_branch')
    branch=${branch:-main}
    api GET "/repos/$REPO/git/ref/heads/$branch"
    if [[ $STATUS == 404 || $STATUS == 409 ]]; then
      echo "Target repository $REPO has no $branch branch yet; creating placeholder README.md" >&2
      init_payload=$(BRANCH=$branch node -e '
        const content = Buffer.from(
          "# Tap-Code Releases\n\n初始化发布仓库占位说明，待发布完成后自动同步完整说明与安装脚本。\n",
          "utf8",
        ).toString("base64");
        console.log(JSON.stringify({
          message: "Initialize release repository",
          content,
          branch: process.env.BRANCH,
        }));
      ')
      api PUT "/repos/$REPO/contents/README.md" "$init_payload"
      if [[ $STATUS == 200 || $STATUS == 201 ]]; then
        TAG_SHA=$(json '.commit.sha')
        [[ -n $TAG_SHA ]] && return 0
      fi
      # 併發初始化時再讀一次分支 HEAD。
      api GET "/repos/$REPO/git/ref/heads/$branch"
    fi
    [[ $STATUS == 200 ]] || fail "target repository $REPO has no branch $branch ($STATUS); initialize it first"
    TAG_SHA=$(json '.object.sha')
    [[ -n $TAG_SHA ]] || fail "cannot resolve head sha of $REPO/$branch"
  }
  point_tag() {
    local name=$1 sha=$2
    api PATCH "/repos/$REPO/git/refs/tags/$name" "{\"sha\":\"$sha\",\"force\":true}"
    if [[ $STATUS != 200 ]]; then
      api POST "/repos/$REPO/git/refs" "{\"ref\":\"refs/tags/$name\",\"sha\":\"$sha\"}"
      [[ $STATUS == 201 ]] || fail "cannot point the tag $name at $sha ($STATUS)"
    fi
  }

  # GitHub 依標籤查 Release 不回傳 draft：新建前先列出 Release 清單找同標籤的既有 draft 沿用，
  # 若發現多個殘留 draft 則保留最新一個並刪除其餘孤兒 draft，避免失敗重跑累積 draft。
  DRAFT_ID=''
  find_or_clean_draft_release() {
    local tag=$1 ids kept orphan
    DRAFT_ID=''
    api GET "/repos/$REPO/releases?per_page=100"
    [[ $STATUS == 200 ]] || fail "cannot list releases on $REPO ($STATUS)"
    ids=$(TAG=$tag node -e '
      const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
      const drafts = (Array.isArray(list) ? list : [])
        .filter((r) => r && r.draft === true && r.tag_name === process.env.TAG)
        .sort((a, b) => Number(b.id) - Number(a.id));
      for (const r of drafts) console.log(r.id);
    ' "$RESPONSE")
    [[ -n $ids ]] || return 0
    kept=$(printf '%s\n' "$ids" | sed -n '1p')
    while read -r orphan; do
      [[ -n $orphan && $orphan != "$kept" ]] || continue
      api DELETE "/repos/$REPO/releases/$orphan"
      echo "Removed stale draft release $orphan for $tag" >&2
    done < <(printf '%s\n' "$ids" | sed -n '2,$p')
    DRAFT_ID=$kept
  }

  stable_created_draft=0
  if [[ $kind == stable ]]; then
    [[ $channel == stable ]] || fail "$SOURCE_SHA has no vX.Y.Z tag"
    tag=v$version
    api GET "/repos/$REPO/releases/tags/$tag"
    if [[ $STATUS == 404 ]]; then
      if [[ $CROSS_REPO == 1 ]]; then
        resolve_tag_sha
        point_tag "$tag" "$TAG_SHA"
      fi
      stable_draft_payload=$(fields "$tag" "Tap-Code $version" "$(notes)" false true false)
      find_or_clean_draft_release "$tag"
      if [[ -n $DRAFT_ID ]]; then
        # 沿用上一次失敗殘留的 draft，並刷新其名稱與說明。
        api PATCH "/repos/$REPO/releases/$DRAFT_ID" "$stable_draft_payload"
        [[ $STATUS == 200 ]] || fail "cannot reuse draft release $DRAFT_ID for $tag ($STATUS)"
      else
        # 先以 draft 建立且不設為 latest，等全部附件與 .sha256 就緒後再一次公開並切為 latest。
        api POST "/repos/$REPO/releases" "$stable_draft_payload"
        [[ $STATUS == 201 ]] || fail "cannot create the release $tag ($STATUS)"
      fi
      stable_created_draft=1
    elif [[ $STATUS != 200 ]]; then
      fail "cannot read the release $tag ($STATUS)"
    fi
  else
    # 後面又推了新的提交：交給那一次發佈（跨倉手動發佈指定提交時不擋）。
    # 經 GitHub API（GH_TOKEN）讀取 main，不依賴 checkout 留在 .git/config 的憑據；讀不到時照舊繼續，不中止發佈。
    if [[ $CROSS_REPO == 0 && ${TAP_CODE_ALLOW_NON_HEAD:-0} != 1 ]]; then
      head=''
      api GET "/repos/$REPO/git/ref/heads/main"
      if [[ $STATUS == 200 ]]; then
        head=$(json '.object.sha' 2>/dev/null || true)
      fi
      if [[ -n $head && $head != "$SOURCE_SHA" ]]; then
        echo "main is at ${head:0:12} now; leaving the preview to that build"
        exit 0
      fi
    fi
    tag=preview
    api GET "/repos/$REPO/releases/tags/$tag"
    [[ $STATUS == 200 || $STATUS == 404 ]] || fail "cannot read the preview release ($STATUS)"
    if [[ $STATUS == 200 ]]; then
      json '.body' >"$BEFORE"
      shown=$(json '.name' | sed -n 's/^.* \([0-9][^ ]*\)$/\1/p')
      if [[ -n $shown && $shown != "$version" &&
        $(printf '%s\n%s\n' "$shown" "$version" | sort -V | tail -n 1) == "$shown" ]]; then
        echo "The preview on GitHub ($shown) is newer than $version; leaving it"
        exit 0
      fi
    fi
    exists=$STATUS
    preview_notes=$(notes)
    preview=$(fields "$tag" "预览版 $version" "$preview_notes" true false false)
    # 標籤移到對應提交（同倉為源碼提交，跨倉為目標倉預設分支最新提交）。
    resolve_tag_sha
    point_tag "$tag" "$TAG_SHA"
    if [[ $exists == 404 ]]; then
      preview_draft_payload=$(fields "$tag" "预览版 $version" "$preview_notes" true true false)
      find_or_clean_draft_release "$tag"
      if [[ -n $DRAFT_ID ]]; then
        api PATCH "/repos/$REPO/releases/$DRAFT_ID" "$preview_draft_payload"
        [[ $STATUS == 200 ]] || fail "cannot reuse draft preview release $DRAFT_ID ($STATUS)"
      else
        # 首次建立 preview 先以 draft 建立，等附件齊全後再公開，避免首次發佈期間出現空 Release。
        api POST "/repos/$REPO/releases" "$preview_draft_payload"
        [[ $STATUS == 201 ]] || fail "cannot create the preview release ($STATUS)"
      fi
    else
      api GET "/repos/$REPO/releases/tags/$tag"
      [[ $STATUS == 200 ]] || fail "cannot read the preview release ($STATUS)"
    fi
  fi

  id=$(json '.id')
  [[ -n $id ]] || fail "no release id"
  # 附件的「ID 名稱」一行一個。
  assets() {
    api GET "/repos/$REPO/releases/$id/assets?per_page=100"
    [[ $STATUS == 200 ]] || fail "cannot list the assets ($STATUS)"
    json '.map((a) => a.id + " " + a.name).join("\n")'
  }
  upload_raw() {
    local file=$1 upload_name=$2
    STATUS=$(curl -sS -o "$RESPONSE" -w '%{http_code}' -X POST \
      -K "$AUTH_CFG" -H 'Content-Type: application/octet-stream' \
      --data-binary @"$file" "$UPLOADS/repos/$REPO/releases/$id/assets?name=$upload_name") || STATUS=0
    [[ $STATUS == 201 ]] || fail "cannot upload $upload_name ($STATUS)"
  }
  rename_asset() {
    local asset_id=$1 final_name=$2 payload
    payload=$(NAME=$final_name node -e 'console.log(JSON.stringify({ name: process.env.NAME }));')
    api_retry PATCH "/repos/$REPO/releases/assets/$asset_id" "$payload"
    [[ $STATUS == 200 ]] || fail "cannot rename staged asset $asset_id to $final_name ($STATUS)"
  }
  # 兩階段上傳：若目標名稱尚不存在，直接上傳；若已存在，先以 tap-code-staging-* 暫名上傳（不以句點開頭，
  # 避免 GitHub 改寫檔名，且下次發佈清理的 tap-code-* 規則可收掉任何殘留）。待本批全部上傳成功後，先移出暫存清除清單、
  # 先刪除本批所有舊檔再依序改名，消除「新包配舊 .sha256」錯配窗口與改名失敗時 trap 連帶刪掉新檔的風險。
  stage_seq=0
  upload_batch() {
    local current file name existing staged_name new_id
    local swap_final=() swap_old=() swap_new=()
    current=$(assets)
    for file in "$@"; do
      name=${file##*/}
      existing=$(printf '%s\n' "$current" | awk -v name="$name" '$2 == name { print $1 }')
      if [[ -z $existing ]]; then
        upload_raw "$file" "$name"
        echo "Uploaded $name"
      else
        stage_seq=$((stage_seq + 1))
        staged_name="tap-code-staging-$$-${stage_seq}-${name}"
        upload_raw "$file" "$staged_name"
        new_id=$(json '.id')
        [[ -n $new_id ]] || fail "no asset id for staged upload $staged_name"
        STAGED_IDS+=("$new_id")
        swap_final+=("$name")
        swap_old+=("$existing")
        swap_new+=("$new_id")
      fi
    done
    # 進入切換階段前先清空暫存清除清單：一旦開始刪舊檔，即使後續改名失敗也不讓 trap 刪掉已上傳的新檔。
    STAGED_IDS=()
    local i
    for i in "${!swap_final[@]}"; do
      api_retry DELETE "/repos/$REPO/releases/assets/${swap_old[$i]}"
      [[ $STATUS == 204 || $STATUS == 404 ]] || fail "cannot remove previous asset ${swap_final[$i]} ($STATUS)"
    done
    for i in "${!swap_final[@]}"; do
      rename_asset "${swap_new[$i]}" "${swap_final[$i]}"
      echo "Uploaded ${swap_final[$i]}"
    done
  }

  shopt -s nullglob
  versioned=("$dir"/tap-code-"$version"-*)
  [[ ${#versioned[@]} -gt 0 ]] || fail "no assets for $version in $dir"
  # 第一批：帶版本附件；第二批：固定別名（包本體與 .sha256 同批先暫名上傳完畢，再緊接著依序切換正式名稱）。
  upload_batch "${versioned[@]}"
  upload_batch "$dir"/tap-code-linux-x64.tar.gz "$dir"/tap-code-linux-x64.tar.gz.sha256

  if [[ $kind == preview ]]; then
    # 新的附件都在了，才換名稱與說明。
    api PATCH "/repos/$REPO/releases/$id" "$preview"
    [[ $STATUS == 200 ]] || fail "cannot update the preview release ($STATUS)"
  elif [[ $stable_created_draft == 1 ]]; then
    # stable 全部附件已就緒，一次公開並切換為 latest。
    api PATCH "/repos/$REPO/releases/$id" '{"draft":false,"make_latest":"true"}'
    [[ $STATUS == 200 ]] || fail "cannot publish the stable release $tag ($STATUS)"
  fi
  # 別的版本留下的附件。固定名稱的 macOS 與 Windows 包（tap-code-macos-*、tap-code-windows-*）留著：
  # 下一版只改前端時，scripts/macos-release.sh 與 scripts/windows-release.sh 拿它們的後端打包這一版的包。
  while read -r asset name; do
    case $name in
      tap-code-"$version"-* | tap-code-linux-x64.tar.gz | tap-code-linux-x64.tar.gz.sha256 | tap-code-macos-* | tap-code-windows-*) ;;
      tap-code-*)
        api DELETE "/repos/$REPO/releases/assets/$asset"
        echo "Removed $name"
        ;;
    esac
  done < <(assets)
  echo "Published $version ($kind) as $tag"
  exit 0
fi

[[ $# -eq 3 && ($1 == core || $1 == app) ]] || {
  echo "usage: scripts/publish-release.sh <core|app> <TAG> <ASSET_DIR>" >&2
  exit 2
}
line=$1
tag=$2
dir=$3
SOURCE_SHA=${TAP_CODE_SOURCE_SHA:-${GITHUB_SHA:-}}
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${SOURCE_SHA:?}"
API=${GITHUB_API_URL:-https://api.github.com}
UPLOADS=${GITHUB_UPLOADS_URL:-https://uploads.github.com}
REPO=${TAP_CODE_TARGET_REPO:-$GITHUB_REPOSITORY}
CROSS_REPO=0
[[ $REPO == "$GITHUB_REPOSITORY" ]] || CROSS_REPO=1

case $line in
  core)
    [[ $tag == core-* ]] || { echo "publish-release: core tag must start with core-: $tag" >&2; exit 2; }
    version=${tag#core-}
    ;;
  app)
    [[ $tag == app-* ]] || { echo "publish-release: app tag must start with app-: $tag" >&2; exit 2; }
    version=${tag#app-}
    ;;
esac
is_preview=0
[[ $version == pre-* || $version == dev-* ]] && is_preview=1

WORK=$(mktemp -d)
chmod 700 "$WORK"
RESPONSE=$WORK/response
AUTH_CFG=$WORK/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)
STAGED_IDS=()
cleanup() {
  local sid
  if [[ ${#STAGED_IDS[@]} -gt 0 && -f $AUTH_CFG ]]; then
    for sid in "${STAGED_IDS[@]}"; do
      [[ -n $sid ]] || continue
      curl -q -sS -o /dev/null -X DELETE -K "$AUTH_CFG" \
        -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2022-11-28' \
        "$API/repos/$REPO/releases/assets/$sid" >/dev/null 2>&1 || true
    done
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

STATUS=0
HTTP_RETRIES=${TAP_CODE_HTTP_RETRIES:-3}
RETRY_DELAY=${TAP_CODE_RETRY_DELAY:-1}
is_transient_status() {
  local code=$1
  [[ $code == 0 || $code == 000 || ($code =~ ^[0-9]+$ && $code -ge 500) ]]
}
api() {
  local method=$1 path=$2 args
  args=(-q -sS -o "$RESPONSE" -w '%{http_code}' -X "$method"
    -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  [[ $# -lt 3 ]] || args+=(-H 'Content-Type: application/json' --data-binary "$3")
  STATUS=$(curl "${args[@]}" "$API$path") || STATUS=0
}
api_retry() {
  local attempt=1
  while (( attempt <= HTTP_RETRIES )); do
    api "$@"
    if ! is_transient_status "$STATUS" || (( attempt == HTTP_RETRIES )); then
      return 0
    fi
    echo "Transient API error ($STATUS) on $1 $2 (attempt $attempt/$HTTP_RETRIES); retrying" >&2
    [[ $RETRY_DELAY == 0 ]] || sleep "$RETRY_DELAY"
    attempt=$((attempt + 1))
  done
}
fail() {
  echo "publish-release: $*" >&2
  exit 1
}
json() {
  node -e '
    const value = new Function("v", "return v" + process.argv[1])(
      JSON.parse(require("fs").readFileSync(process.argv[2], "utf8") || "null"),
    );
    if (value !== undefined && value !== null) console.log(value);' "$1" "$RESPONSE"
}

# 2.3 第 3 步：同倉預覽版若 main 已往前推，把發佈交給更新的那次推送（已收回的 draft 不再發出）。
if [[ $is_preview == 1 && $CROSS_REPO == 0 && ${TAP_CODE_ALLOW_NON_HEAD:-0} != 1 ]]; then
  head=''
  api GET "/repos/$REPO/git/ref/heads/main"
  if [[ $STATUS == 200 ]]; then
    head=$(json '.object.sha' 2>/dev/null || true)
  fi
  if [[ -n $head && $head != "$SOURCE_SHA" ]]; then
    echo "main is at ${head:0:12} now; leaving the preview release $tag to the newer build"
    exit 0
  fi
fi

# 從 Release 清單找目標 tag（支援 draft Release，GitHub 的 /releases/tags/<tag> 不回傳 draft）。
api GET "/repos/$REPO/releases?per_page=100"
[[ $STATUS == 200 ]] || fail "cannot list releases on $REPO ($STATUS)"
id=$(TAG=$tag node -e '
  const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
  const found = (Array.isArray(list) ? list : []).find((r) => r && r.tag_name === process.env.TAG);
  if (found && found.id) console.log(found.id);
' "$RESPONSE")
[[ -n $id ]] || fail "release $tag not found on $REPO (run release-number.sh reserve first)"

assets() {
  api GET "/repos/$REPO/releases/$id/assets?per_page=100"
  [[ $STATUS == 200 ]] || fail "cannot list the assets of $tag ($STATUS)"
  json '.map((a) => a.id + " " + a.name).join("\n")'
}
upload_raw() {
  local file=$1 upload_name=$2
  STATUS=$(curl -q -sS -o "$RESPONSE" -w '%{http_code}' -X POST \
    -K "$AUTH_CFG" -H 'Content-Type: application/octet-stream' \
    --data-binary @"$file" "$UPLOADS/repos/$REPO/releases/$id/assets?name=$upload_name") || STATUS=0
  [[ $STATUS == 201 ]] || fail "cannot upload $upload_name ($STATUS)"
}
rename_asset() {
  local asset_id=$1 final_name=$2 payload
  payload=$(NAME=$final_name node -e 'console.log(JSON.stringify({ name: process.env.NAME }));')
  api_retry PATCH "/repos/$REPO/releases/assets/$asset_id" "$payload"
  [[ $STATUS == 200 ]] || fail "cannot rename staged asset $asset_id to $final_name ($STATUS)"
}

# 兩階段暫名上傳 + 集中切換，並預檢大小寫衝突（絕不刪別的附件）。
stage_seq=0
upload_batch() {
  local current file name existing staged_name new_id conflict
  local swap_final=() swap_old=() swap_new=()
  current=$(assets)
  for file in "$@"; do
    name=${file##*/}
    conflict=$(printf '%s\n' "$current" | awk -v name="$name" 'tolower($2) == tolower(name) && $2 != name { print $2; exit }')
    if [[ -n $conflict ]]; then
      fail "cannot upload $name: release $tag already has asset $conflict differing only in letter case; refusing to delete unrelated asset"
    fi
  done
  for file in "$@"; do
    name=${file##*/}
    existing=$(printf '%s\n' "$current" | awk -v name="$name" '$2 == name { print $1 }')
    if [[ -z $existing ]]; then
      upload_raw "$file" "$name"
      echo "Uploaded $name"
    else
      stage_seq=$((stage_seq + 1))
      staged_name="tap-code-staging-$$-${stage_seq}-${name}"
      upload_raw "$file" "$staged_name"
      new_id=$(json '.id')
      [[ -n $new_id ]] || fail "no asset id for staged upload $staged_name"
      STAGED_IDS+=("$new_id")
      swap_final+=("$name")
      swap_old+=("$existing")
      swap_new+=("$new_id")
    fi
  done
  STAGED_IDS=()
  local i
  for i in "${!swap_final[@]}"; do
    api_retry DELETE "/repos/$REPO/releases/assets/${swap_old[$i]}"
    [[ $STATUS == 204 || $STATUS == 404 ]] || fail "cannot remove previous asset ${swap_final[$i]} ($STATUS)"
  done
  for i in "${!swap_final[@]}"; do
    rename_asset "${swap_new[$i]}" "${swap_final[$i]}"
    echo "Uploaded ${swap_final[$i]}"
  done
}

shopt -s nullglob
if [[ $line == core ]]; then
  # 過渡格式與描述檔是 tap-code-core-…，純執行內核的包是 tap-code-kernel-…。
  files=("$dir"/tap-code-core-"$version"-* "$dir"/tap-code-kernel-"$version"-*)
else
  files=("$dir"/Tap-Code-"$version"-*)
fi
[[ ${#files[@]} -gt 0 ]] || fail "no $line assets for $version in $dir"
upload_batch "${files[@]}"

# 清理可能因先前失敗遺留在本版上的 tap-code-staging-* 暫存附件。
while read -r asset name; do
  case $name in
    tap-code-staging-*)
      api DELETE "/repos/$REPO/releases/assets/$asset"
      echo "Removed stale staging asset $name"
      ;;
  esac
done < <(assets)

scripts/release-number.sh publish "$line" "$tag" --commit "$SOURCE_SHA"
if [[ $is_preview == 1 ]]; then
  scripts/release-number.sh prune "$line" --keep "${TAP_CODE_KEEP_PREVIEWS:-20}"
fi
echo "Published $line $version as $tag"
