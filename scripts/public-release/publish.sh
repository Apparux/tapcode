#!/usr/bin/env bash
# 發佈一條線：在已推送的標籤上建草稿、上傳附件、逐件核對後轉為已發佈，再匿名下載核對。
# 用法：scripts/public-release/publish.sh <core|app> <附件的資料夾>
# 環境變數：GH_TOKEN（contents: write，用戶端另要 actions: read）、GITHUB_REPOSITORY、VERSION、RELEASE_COMMIT、CHANNEL、
#   SINCE、FILES_DIGEST（要發佈的檔案清單的雜湊：執行內核由 review.sh、用戶端由 sign.sh 輸出，不符就停止）；
#   執行內核另有 CORE_FORMAT，用戶端另有 APP_BUILD、APP_MIN_CORE；REPO_PRIVATE（私有倉庫為 true：略過匿名下載）；
#   CORE_WAIT_SECONDS、CORE_WAIT_INTERVAL、CORE_GRACE_SECONDS 給測試縮短等待。
# - 用戶端先確認需要的執行內核已發佈，還在進行就等，有上限。
# - 公開之前失敗：刪掉這次建立、而且確認仍是草稿的 Release，人推送的標籤留著。送出公開的請求之後不再刪除任何東西。
# - 重新執行同一個標籤：沿用同一個提交留下的草稿；已公開的只核對附件。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
fail() { echo "::error::$*" >&2; exit 1; }
. "$here/files.sh"
. "$here/state.sh"
[[ $# -eq 2 && ($1 == core || $1 == app) && -d $2 ]] || { echo "usage: publish.sh core|app DIR" >&2; exit 2; }
line=$1
dist=$(cd "$2" && pwd -P)
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${VERSION:?}" "${RELEASE_COMMIT:?}" "${CHANNEL:?}"
tag=$line-$VERSION
repo_api=${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY
[[ ${REPO_PRIVATE:-false} == true ]] || export TAP_CODE_PUBLIC_NOTES=1

work=$(mktemp -d)
created_id=''
# api <方法> <路徑>：回應放在 $work/response，印出 HTTP 狀態碼；連不上時是 000。
api() {
  curl -q -sS --connect-timeout 30 --retry 3 --retry-delay "${TAP_CODE_RETRY_DELAY:-3}" -X "$1" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN") \
    -H 'Accept: application/vnd.github+json' -o "$work/response" -w '%{http_code}' "$repo_api/$2" || true
}
# field <路徑>：上一個回應裡的一個值，例如 object.sha。
field() {
  node -e '
    const value = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    console.log(process.argv[2].split(".").reduce((v, key) => v?.[key], value) ?? "");' "$work/response" "$1"
}
# release_state <編號>：draft、published；查不到時是 unknown。
release_state() {
  local draft=''
  [[ $(api GET "releases/$1") != 200 || $(field tag_name) != "$tag" ]] || draft=$(field draft)
  case $draft in true) echo draft ;; false) echo published ;; *) echo unknown ;; esac
}
cleanup() {
  local status=$?
  if [[ $status -ne 0 && -n $created_id ]]; then
    if [[ $(release_state "$created_id") == draft ]]; then
      echo "Removing the unfinished draft of $tag: HTTP $(api DELETE "releases/$created_id")" >&2
    else
      echo "::warning::无法确认 $tag 仍是草稿，不会删除" >&2
    fi
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# 標籤由人推送，等待核准或等待執行內核期間可能被移動或刪除：查遠端的標籤（附註標籤解到提交），不看取出原始碼時的那一份。
check_tag() {
  local code sha kind
  code=$(api GET "git/ref/tags/$tag")
  [[ $code != 404 ]] || fail "标签 $tag 已被移动或删除，不会发布"
  [[ $code == 200 ]] || fail "无法读取标签 ${tag}（HTTP ${code}），不会发布"
  kind=$(field object.type) sha=$(field object.sha)
  while [[ $kind == tag ]]; do
    [[ $(api GET "git/tags/$sha") == 200 ]] || fail "无法读取标签 ${tag}，不会发布"
    kind=$(field object.type) sha=$(field object.sha)
  done
  [[ $sha == "$RELEASE_COMMIT" ]] || fail "标签 $tag 已被移动或删除，不会发布"
}

# 用戶端需要的執行內核要先能下載。同時推送兩個標籤時它可能還在建置：等到它發出；它的執行失敗、沒有執行或逾時就停止。
# 剛推送時執行紀錄可能還查不到，分不到機器而失敗的執行稍後會自動重跑：連續幾分鐘都是這樣才停止。
wait_for_core() {
  local core=core-$1 start=$SECONDS idle='' code status finished=0 found want
  while :; do
    code=$(api GET "releases/tags/$core")
    [[ $code != 200 ]] || break
    # 執行剛結束時再看一次 Release，避免正好在兩次查詢之間發出。
    [[ $finished == 0 ]] || fail "$core 没有发布成功：请先重新执行它的发布，再重新执行这次发布"
    if [[ $code == 404 && $(api GET "actions/runs?event=push&head_sha=$RELEASE_COMMIT&per_page=100") == 200 ]]; then
      status=$(CORE=$core node -e '
        const runs = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).workflow_runs ?? [];
        console.log(runs.find((run) => run.head_branch === process.env.CORE)?.status ?? "missing");' "$work/response")
      if [[ $status == completed || $status == missing ]]; then
        idle=${idle:-$SECONDS}
        if ((SECONDS - idle >= ${CORE_GRACE_SECONDS:-180})); then
          finished=1
          continue
        fi
      else
        idle=''
      fi
    fi
    ((SECONDS - start < ${CORE_WAIT_SECONDS:-3600})) || fail "等待 $core 发布超时：请确认它已发布，再重新执行这次发布"
    echo "Waiting for $core to be published"
    sleep "${CORE_WAIT_INTERVAL:-20}"
  done
  found=$(scripts/release-number.sh find-for-commit core --tag "$core")
  want=$(scripts/release-version.sh "$RELEASE_COMMIT" | sed -n 's/^core_tree=//p')
  grep -qx 'draft=false' <<<"$found" || fail "$core 仍是草稿"
  [[ -n $want ]] && grep -qx "core_tree=$want" <<<"$found" || fail "$core 的内容与这次发布需要的执行内核不同"
}

# 草稿上的附件要正好是這一份：名稱、大小與 GitHub 計算的 SHA-256。用戶端的描述檔由取號時建立，只看有沒有。
# compare_assets extra：印出不在清單裡的附件編號；compare_assets check：有任何不符就失敗。
compare_assets() {
  [[ $(api GET "releases/$release_id/assets?per_page=100") == 200 ]] || fail "无法读取 $tag 的附件"
  META=$([[ $line == core ]] || echo "Tap-Code-$VERSION-release.json") node -e '
    const fs = require("fs");
    const [response, dist, mode] = process.argv.slice(1);
    const assets = JSON.parse(fs.readFileSync(response, "utf8"));
    const wanted = new Set(fs.readdirSync(dist));
    const { META } = process.env;
    if (mode === "extra") {
      for (const a of assets) if (!wanted.has(a.name) && a.name !== META) console.log(a.id);
      process.exit(0);
    }
    const hash = (name) => `sha256:${require("crypto").createHash("sha256").update(fs.readFileSync(`${dist}/${name}`)).digest("hex")}`;
    const names = [...wanted, ...(META ? [META] : [])].sort();
    const wrong = assets.filter((a) => a.state !== "uploaded" ||
      (wanted.has(a.name) && (a.size !== fs.statSync(`${dist}/${a.name}`).size || (a.digest && a.digest !== hash(a.name)))));
    if (wrong.length || JSON.stringify(assets.map((a) => a.name).sort()) !== JSON.stringify(names)) {
      console.error(`unexpected assets: ${assets.map((a) => `${a.name} ${a.size}`).join(", ")}`);
      process.exit(1);
    }' "$work/response" "$dist" "$1"
}

if [[ $line == core ]]; then expected_core_files "$VERSION" "${CORE_FORMAT:?}"; else expected_app_files "$VERSION"; fi |
  require_files "$dist" "$tag" || fail "附件不完整"
[[ $(files_digest "$dist") == "${FILES_DIGEST:-}" ]] || fail "$tag 的附件与核准的清单不同，不会发布"
for file in "$dist"/*.sha256; do
  (cd "$dist" && sha256sum --quiet --strict -c "${file##*/}") || fail "校验码不符：${file##*/}"
done
check_tag

load_state "$CHANNEL" "$RELEASE_COMMIT"
if published "$line" "$VERSION" "$RELEASE_COMMIT"; then
  echo "$tag is already published from this commit"
  "$here/check-published.sh" "$line" "$VERSION" "${CORE_FORMAT:-}" "$dist"
  exit 0
fi
args=(reserve "$line" "$CHANNEL" "$RELEASE_COMMIT" --version "$VERSION" --pushed-tag)
[[ -z ${SINCE:-} ]] || args+=(--since-commit "$SINCE")
if [[ $line == app ]]; then
  : "${APP_BUILD:?}" "${APP_MIN_CORE:?}"
  wait_for_core "$APP_MIN_CORE"
  check_tag
  args+=(--min-core "$APP_MIN_CORE")
fi
reserved=$(scripts/release-number.sh "${args[@]}") || fail "无法为 $tag 建立草稿"
release_id=$(sed -n 's/^release_id=//p' <<<"$reserved")
! grep -qx 'reused=false' <<<"$reserved" || created_id=$release_id
[[ $(release_state "$release_id") == draft ]] || fail "$tag 已不是草稿，不会改动它的附件"
extra=$(compare_assets extra)
for id in $extra; do
  [[ $(api DELETE "releases/assets/$id") == 204 ]] || fail "无法移除草稿里多余的附件"
done
for file in "$dist"/*; do
  name=${file##*/} label=${file##*/}
  # 後端檢查更新時從附件標籤「<檔名> (build N)」讀建置號，沒有標籤的平台會被略過。
  case $line:$name in
    app:*.ipa | app:*.dmg | app:*.apk | app:*.exe | app:*.zip) label="$name (build $APP_BUILD)" ;;
  esac
  scripts/release-asset.sh upload "$release_id" "$file" "$name" "$label"
done
compare_assets check || fail "$tag 草稿里的附件与要发布的文件不同"
check_tag

# 從這裡起不再自動刪除：請求可能已經生效、有人開始下載。沒有收到回應時重新查詢，不當成失敗。
created_id=''
scripts/release-number.sh publish "$line" "$tag" --commit "$RELEASE_COMMIT" || echo "Checking whether $tag was published" >&2
case $(release_state "$release_id") in
  published) ;;
  draft) fail "$tag 仍是草稿，未能发布；重新执行时会沿用这份草稿" ;;
  *) fail "无法确认 $tag 是否已发布，请重新执行" ;;
esac
"$here/check-published.sh" "$line" "$VERSION" "${CORE_FORMAT:-}" "$dist"
if [[ $CHANNEL != stable ]]; then
  scripts/release-number.sh prune "$line" --keep "${TAP_CODE_KEEP_PREVIEWS:-20}" || echo "::warning::未能清理旧的预览版" >&2
fi
