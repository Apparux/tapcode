#!/usr/bin/env bash
# 發佈執行內核與／或用戶端：在已推送的標籤上建草稿、上傳附件、逐件核對，全部齊全後才轉為已公開，再做匿名下載核對與舊版清理。
# 用法：
#   1) 單線：scripts/public-release/publish.sh <core|app> <附件的資料夾>
#      環境變數：VERSION、FILES_DIGEST、SINCE；core 另要 CORE_FORMAT，app 另要 APP_BUILD、APP_MIN_CORE。
#   2) 依規劃一次發佈一邊或兩邊：scripts/public-release/publish.sh plan <core 附件資料夾> <app 附件資料夾>
#      環境變數：PUBLISH_CORE、PUBLISH_APP、CORE_VERSION、CORE_FILES_DIGEST、CORE_SINCE、CORE_FORMAT、
#                APP_VERSION、APP_FILES_DIGEST、APP_SINCE、APP_BUILD、APP_MIN_CORE。
# 共用環境變數：GH_TOKEN（contents: write，發用戶端時另要 actions: read）、GITHUB_REPOSITORY、RELEASE_COMMIT、CHANNEL、
#   REPO_PRIVATE（私有倉庫為 true：略過匿名下載）；CORE_WAIT_SECONDS、CORE_WAIT_INTERVAL、CORE_GRACE_SECONDS 給測試縮短等待。
# - 兩邊同發時：兩邊都先建立草稿、上傳並逐件核對完畢，才依序公開（先執行內核、緊接著用戶端，中間不做耗時工作）。
# - 公開之前任何一邊失敗：兩邊都不公開，只刪除這次新建立且確認仍是草稿的 Release，人推送的標籤保留。
# - 執行內核已公開、用戶端公開失敗時：不刪除任何東西，重新執行即可沿用草稿補完用戶端。
# - 只發用戶端且所需的執行內核尚未公開時，等待執行內核發出並核對 coreTree，有時間上限。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
fail() { echo "::error::$*" >&2; exit 1; }
. "$here/files.sh"
. "$here/state.sh"

mode=${1:-}
case $mode in
  core)
    [[ $# -eq 2 && -d $2 ]] || { echo "usage: publish.sh core|app DIR | publish.sh plan CORE_DIR APP_DIR" >&2; exit 2; }
    PUBLISH_CORE=true
    PUBLISH_APP=false
    core_dist=$(cd "$2" && pwd -P)
    app_dist=''
    CORE_VERSION=${VERSION:?}
    CORE_FILES_DIGEST=${FILES_DIGEST:-}
    CORE_SINCE=${SINCE:-}
    ;;
  app)
    [[ $# -eq 2 && -d $2 ]] || { echo "usage: publish.sh core|app DIR | publish.sh plan CORE_DIR APP_DIR" >&2; exit 2; }
    PUBLISH_CORE=false
    PUBLISH_APP=true
    core_dist=''
    app_dist=$(cd "$2" && pwd -P)
    APP_VERSION=${VERSION:?}
    APP_FILES_DIGEST=${FILES_DIGEST:-}
    APP_SINCE=${SINCE:-}
    ;;
  plan)
    [[ $# -eq 3 ]] || { echo "usage: publish.sh plan CORE_DIR APP_DIR" >&2; exit 2; }
    : "${PUBLISH_CORE:=false}" "${PUBLISH_APP:=false}"
    [[ $PUBLISH_CORE == true || $PUBLISH_APP == true ]] || { echo "publish.sh plan: nothing to publish" >&2; exit 2; }
    core_dist=''
    app_dist=''
    if [[ $PUBLISH_CORE == true ]]; then
      [[ -d $2 ]] || fail "找不到执行内核的待发布目录：$2"
      core_dist=$(cd "$2" && pwd -P)
    fi
    if [[ $PUBLISH_APP == true ]]; then
      [[ -d $3 ]] || fail "找不到客户端的待发布目录：$3"
      app_dist=$(cd "$3" && pwd -P)
    fi
    ;;
  *)
    echo "usage: publish.sh core|app DIR | publish.sh plan CORE_DIR APP_DIR" >&2
    exit 2
    ;;
esac

: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${RELEASE_COMMIT:?}" "${CHANNEL:?}"
repo_api=${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY
[[ ${REPO_PRIVATE:-false} == true ]] || export TAP_CODE_PUBLIC_NOTES=1

work=$(mktemp -d)
created_core_id=''
created_app_id=''
created_core_tag=''
created_app_tag=''

# api <方法> <路徑>：回應放在 $work/response，印出 HTTP 狀態碼；連不上時是 000。
api() {
  curl -q -sS --connect-timeout 30 --retry 3 --retry-delay "${TAP_CODE_RETRY_DELAY:-3}" -X "$1" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN") \
    -H 'Accept: application/vnd.github+json' -o "$work/response" -w '%{http_code}' "$repo_api/$2" || true
}
field() {
  node -e '
    const value = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    console.log(process.argv[2].split(".").reduce((v, key) => v?.[key], value) ?? "");' "$work/response" "$1"
}
# release_state <標籤> <編號>：draft、published；查不到時是 unknown。
release_state() {
  local want_tag=$1 rel_id=$2 draft=''
  [[ $(api GET "releases/$rel_id") != 200 || $(field tag_name) != "$want_tag" ]] || draft=$(field draft)
  case $draft in true) echo draft ;; false) echo published ;; *) echo unknown ;; esac
}
cleanup() {
  local status=$?
  if [[ $status -ne 0 ]]; then
    if [[ -n $created_core_id ]]; then
      if [[ $(release_state "$created_core_tag" "$created_core_id") == draft ]]; then
        echo "Removing the unfinished draft of $created_core_tag: HTTP $(api DELETE "releases/$created_core_id")" >&2
      else
        echo "::warning::无法确认 $created_core_tag 仍是草稿，不会删除" >&2
      fi
    fi
    if [[ -n $created_app_id ]]; then
      if [[ $(release_state "$created_app_tag" "$created_app_id") == draft ]]; then
        echo "Removing the unfinished draft of $created_app_tag: HTTP $(api DELETE "releases/$created_app_id")" >&2
      else
        echo "::warning::无法确认 $created_app_tag 仍是草稿，不会删除" >&2
      fi
    fi
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# 標籤由人推送，等待核准或等待執行內核期間可能被移動或刪除：查遠端的標籤（附註標籤解到提交），不看取出原始碼時的那一份。
check_tag() {
  local target_tag=$1 code sha kind
  code=$(api GET "git/ref/tags/$target_tag")
  [[ $code != 404 ]] || fail "标签 $target_tag 已被移动或删除，不会发布"
  [[ $code == 200 ]] || fail "无法读取标签 ${target_tag}（HTTP ${code}），不会发布"
  kind=$(field object.type) sha=$(field object.sha)
  while [[ $kind == tag ]]; do
    [[ $(api GET "git/tags/$sha") == 200 ]] || fail "无法读取标签 ${target_tag}，不会发布"
    kind=$(field object.type) sha=$(field object.sha)
  done
  [[ $sha == "$RELEASE_COMMIT" ]] || fail "标签 $target_tag 已被移动或删除，不会发布"
}

# 只發用戶端而所需的執行內核尚未公開時（例如執行內核標籤推在較早的提交上且仍在建置），等待它發出並核對 coreTree。
wait_for_core() {
  local core=core-$1 start=$SECONDS idle='' code status finished=0 found want core_sha
  core_sha=$(remote_tag_commit "$core" 2>/dev/null || printf '%s' "$RELEASE_COMMIT")
  while :; do
    code=$(api GET "releases/tags/$core")
    [[ $code != 200 ]] || break
    [[ $finished == 0 ]] || fail "$core 没有发布成功：请先重新执行它的发布，再重新执行这次发布"
    if [[ $code == 404 && $(api GET "actions/runs?event=push&head_sha=$core_sha&per_page=100") == 200 ]]; then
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

# compare_assets <core|app> <版本> <標籤> <release_id> <資料夾> <extra|check>
compare_assets() {
  local line=$1 ver=$2 target_tag=$3 rel_id=$4 dist=$5 op=$6
  [[ $(api GET "releases/$rel_id/assets?per_page=100") == 200 ]] || fail "无法读取 $target_tag 的附件"
  META=$([[ $line == core ]] || echo "Tap-Code-$ver-release.json") node -e '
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
    }' "$work/response" "$dist" "$op"
}

verify_local_files() {
  local line=$1 ver=$2 dist=$3 expected_digest=$4 target_tag="$1-$2" file
  if [[ $line == core ]]; then
    expected_core_files "$ver" "${CORE_FORMAT:?}"
  else
    expected_app_files "$ver"
  fi | require_files "$dist" "$target_tag" || fail "附件不完整"
  [[ $(files_digest "$dist") == "$expected_digest" ]] || fail "$target_tag 的附件与核准的清单不同，不会发布"
  for file in "$dist"/*.sha256; do
    (cd "$dist" && sha256sum --quiet --strict -c "${file##*/}") || fail "校验码不符：${file##*/}"
  done
  check_tag "$target_tag"
}

stage_draft() {
  local line=$1 ver=$2 dist=$3 since_val=$4 target_tag="$1-$2"
  local args=(reserve "$line" "$CHANNEL" "$RELEASE_COMMIT" --version "$ver" --pushed-tag)
  local reserved rel_id extra id file name label
  [[ -z $since_val ]] || args+=(--since-commit "$since_val")
  if [[ $line == app ]]; then
    args+=(--min-core "$APP_MIN_CORE")
  fi
  reserved=$(scripts/release-number.sh "${args[@]}") || fail "无法为 $target_tag 建立草稿"
  rel_id=$(sed -n 's/^release_id=//p' <<<"$reserved")
  if grep -qx 'reused=false' <<<"$reserved"; then
    if [[ $line == core ]]; then
      created_core_id=$rel_id
      created_core_tag=$target_tag
    else
      created_app_id=$rel_id
      created_app_tag=$target_tag
    fi
  fi
  [[ $(release_state "$target_tag" "$rel_id") == draft ]] || fail "$target_tag 已不是草稿，不会改动它的附件"
  extra=$(compare_assets "$line" "$ver" "$target_tag" "$rel_id" "$dist" extra)
  for id in $extra; do
    [[ $(api DELETE "releases/assets/$id") == 204 ]] || fail "无法移除草稿里多余的附件"
  done
  for file in "$dist"/*; do
    name=${file##*/} label=${file##*/}
    # 後端檢查更新時從附件標籤「<檔名> (build N)」讀建置號，沒有標籤的平台會被略過。
    case $line:$name in
      app:*.ipa | app:*.dmg | app:*.apk | app:*.exe | app:*.zip) label="$name (build $APP_BUILD)" ;;
    esac
    scripts/release-asset.sh upload "$rel_id" "$file" "$name" "$label"
  done
  compare_assets "$line" "$ver" "$target_tag" "$rel_id" "$dist" check || fail "$target_tag 草稿里的附件与要发布的文件不同"
  check_tag "$target_tag"
  if [[ $line == core ]]; then
    core_release_id=$rel_id
  else
    app_release_id=$rel_id
  fi
}

flip_public() {
  local line=$1 ver=$2 rel_id=$3 target_tag="$1-$2"
  scripts/release-number.sh publish "$line" "$target_tag" --commit "$RELEASE_COMMIT" ||
    echo "Checking whether $target_tag was published" >&2
  case $(release_state "$target_tag" "$rel_id") in
    published) ;;
    draft) fail "$target_tag 仍是草稿，未能发布；重新执行时会沿用这份草稿" ;;
    *) fail "无法确认 $target_tag 是否已发布，请重新执行" ;;
  esac
}

# 1. 寫入任何東西之前，先完整核對兩邊本機產物、核准清單摘要、校驗碼與遠端標籤。
if [[ $PUBLISH_CORE == true ]]; then
  : "${CORE_VERSION:?}" "${CORE_FORMAT:?}"
  verify_local_files core "$CORE_VERSION" "$core_dist" "${CORE_FILES_DIGEST:-}"
fi
if [[ $PUBLISH_APP == true ]]; then
  : "${APP_VERSION:?}" "${APP_BUILD:?}" "${APP_MIN_CORE:?}"
  verify_local_files app "$APP_VERSION" "$app_dist" "${APP_FILES_DIGEST:-}"
fi

# 2. 檢查哪些邊尚未公開（重跑時已公開的那一邊只核對下載與檔案一致，不再重傳）。
load_state "$CHANNEL" "$RELEASE_COMMIT"
need_core=false
need_app=false
if [[ $PUBLISH_CORE == true ]]; then
  if published core "$CORE_VERSION" "$RELEASE_COMMIT"; then
    echo "core-$CORE_VERSION is already published from this commit"
    "$here/check-published.sh" core "$CORE_VERSION" "$CORE_FORMAT" "$core_dist"
  else
    need_core=true
  fi
fi
if [[ $PUBLISH_APP == true ]]; then
  if published app "$APP_VERSION" "$RELEASE_COMMIT"; then
    echo "app-$APP_VERSION is already published from this commit"
    "$here/check-published.sh" app "$APP_VERSION" '' "$app_dist"
  else
    need_app=true
  fi
fi
if [[ $need_core == false && $need_app == false ]]; then
  exit 0
fi

# 2b. 只發執行內核且尚未公開時，寫入任何東西前再核對一次同一提交是否補推了可發出的 app-* 標籤（涵蓋等待核准期間補推）。
if [[ $need_core == true && $PUBLISH_APP == false ]]; then
  guard_unplanned_app_before_publish "$CHANNEL" "$RELEASE_COMMIT"
fi

# 3. 只發用戶端（或執行內核早已在別處處理）時，確認所需的執行內核已公開；同一次發兩邊時在下一步一起建立草稿。
if [[ $need_app == true ]]; then
  if [[ $need_core == true ]]; then
    [[ $APP_MIN_CORE == "$CORE_VERSION" ]] ||
      fail "客户端需要的执行内核（core-${APP_MIN_CORE}）与本次发布的执行内核（core-${CORE_VERSION}）不一致"
  else
    wait_for_core "$APP_MIN_CORE"
    check_tag "app-$APP_VERSION"
  fi
fi

# 4. 兩邊都先建立草稿、上傳全部附件並逐件核對；這一步任何一處失敗，兩邊都不公開，EXIT trap 會刪除這次新建立的草稿。
core_release_id=''
app_release_id=''
if [[ $need_core == true ]]; then
  stage_draft core "$CORE_VERSION" "$core_dist" "${CORE_SINCE:-}"
fi
if [[ $need_app == true ]]; then
  stage_draft app "$APP_VERSION" "$app_dist" "${APP_SINCE:-}"
fi
# 公開前最後一次同時確認兩邊遠端標籤仍指向這個提交。
[[ $need_core == false ]] || check_tag "core-$CORE_VERSION"
[[ $need_app == false ]] || check_tag "app-$APP_VERSION"

# 5. 全部齊全後才開始公開：從這裡起不再自動刪除任何草稿（請求可能已生效，或執行內核公開後用戶端失敗需保留草稿供重跑補完）。
#    先公開執行內核、緊接著公開用戶端，中間不做匿名下載重試或舊版清理等耗時工作。
created_core_id=''
created_app_id=''
if [[ $need_core == true ]]; then
  flip_public core "$CORE_VERSION" "$core_release_id"
fi
if [[ $need_app == true ]]; then
  flip_public app "$APP_VERSION" "$app_release_id"
fi

# 6. 公開完成後再核對匿名下載與清理舊預覽版／開發版。
if [[ $need_core == true ]]; then
  "$here/check-published.sh" core "$CORE_VERSION" "$CORE_FORMAT" "$core_dist"
fi
if [[ $need_app == true ]]; then
  "$here/check-published.sh" app "$APP_VERSION" '' "$app_dist"
fi
if [[ $CHANNEL != stable ]]; then
  if [[ $need_core == true ]]; then
    scripts/release-number.sh prune core --keep "${TAP_CODE_KEEP_PREVIEWS:-20}" || echo "::warning::未能清理旧的预览版" >&2
  fi
  if [[ $need_app == true ]]; then
    scripts/release-number.sh prune app --keep "${TAP_CODE_KEEP_PREVIEWS:-20}" || echo "::warning::未能清理旧的预览版" >&2
  fi
fi
