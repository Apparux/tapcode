#!/usr/bin/env bash
# 發佈前的檢查與規劃，只讀不寫，任何一項不符就在建置之前停止：
# - 推送的標籤就是 Release 的標籤，一個標籤只發一條線：core-pre-0.0.4、core-0.1、app-pre-0.0.4、app-0.1。
#   倉庫接受哪一種由 TAG_KIND 決定：public（預設）是預覽版與正式版，dev 只收開發版（core-dev-0.0.4、app-dev-0.0.4）。
# - 提交要在 main 上；版本號沒有用過，也不比已發佈的舊；release-source.json 的數字沒有倒退。同一個標籤的重跑不算用過。
# - 這條線的內容要跟上一版不同，避免推錯邊；補齊上一版缺少的平台附件不算。確實要重發同樣的內容時，用附註標籤，
#   訊息裡單獨一行寫 Release-Force: true。只收開發版的倉庫不擋，只提醒。
# - 用戶端需要的執行內核：同一個提交上有執行內核的標籤就用它的版本號，否則用已發佈、內容相符的那一版，都沒有就停止。
# - 純執行內核包（預設格式）不附帶網頁版；僅在覆寫為過渡格式時沿用最新已發佈的網頁版，不等同時推送的用戶端標籤。
# 環境變數：GH_TOKEN（唯讀即可）、GITHUB_REPOSITORY、GITHUB_EVENT_NAME、GITHUB_REF、LINE（工作流負責的版本線：core 或 app）、
#   TAG_KIND、REPO_PRIVATE（私有倉庫為 true：建置號照提交數計算，不要求 release-source.json）。
# 結果以「名稱=值」印到標準輸出，工作流把它接進 GITHUB_OUTPUT；兩條線的狀態與提醒寫進執行摘要，停止時也看得到。
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
fail() { echo "::error::$*" >&2; exit 1; }
. "$here/state.sh"
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}"
commit=$(git rev-parse 'HEAD^{commit}')
plan_error=$(mktemp)
trap 'rm -f "$plan_error"' EXIT

number='(0|[1-9][0-9]*)'
stable_re="$number\.$number"
case ${TAG_KIND:-public} in
  public) channel=preview prefix=pre examples='预览版如 core-pre-0.0.4、app-pre-0.0.4，正式版如 core-0.1、app-0.1' ;;
  dev) channel=dev prefix=dev examples='开发版如 core-dev-0.0.4、app-dev-0.0.4' ;;
  *) fail "仓库变量 RELEASE_TAG_KIND 只能是 public 或 dev：$TAG_KIND" ;;
esac
numbered_re="$prefix-$number\.$number\.[1-9][0-9]*"
core_version='' app_version='' tag=''
line=${LINE:-}
[[ $line == core || $line == app ]] || fail "LINE 只能是 core 或 app：${line:-未设置}"
case ${GITHUB_EVENT_NAME:-} in
  push)
    rehearsal=false
    tag=${GITHUB_REF#refs/tags/}
    [[ ${GITHUB_REF:-} == refs/tags/* && $tag =~ ^(core|app)-($stable_re|(pre|dev)-$number\.$number\.[1-9][0-9]*)$ && $tag != *-0.0 ]] ||
      fail "版本标签格式不正确：${GITHUB_REF:-未知}（${examples}）"
    # 兩個工作流各收自己的標籤；觸發條件寫錯時在這裡停止，不發到另一條線。
    [[ ${tag%%-*} == "$line" ]] || fail "标签 $tag 不属于这个工作流，它只发布 $line-…"
    version=${tag#*-}
    if [[ ! $version =~ ^$numbered_re$ ]]; then
      [[ $prefix == pre && $version =~ ^$stable_re$ ]] || fail "这个仓库不接受标签 ${tag}（${examples}）"
      channel=stable
    fi
    printf -v "${line}_version" '%s' "$version"
    [[ $(git rev-parse --verify --quiet "refs/tags/$tag^{commit}") == "$commit" ]] || fail "标签 $tag 已不指向 $commit"
    ;;
  workflow_dispatch)
    rehearsal=true
    ;;
  *) fail "只能由版本标签触发发布，或手动执行演练" ;;
esac
git merge-base --is-ancestor "$commit" refs/remotes/origin/main || fail "要发布的提交不在 main 上：$commit"
[[ -f release-source.json || ${REPO_PRIVATE:-false} == true ]] || fail "缺少 release-source.json：请先同步源代码"

load_state "$channel" "$commit"
next_version() { state "$1_next" | sed "s/^$1-//"; }
[[ $rehearsal == false ]] || printf -v "${line}_version" '%s' "$(next_version "$line")"
name_of() { if [[ $1 == core ]]; then echo 执行内核; else echo 客户端; fi; }
# has_changes <core|app>：內容跟上一版不同，或上一版還缺平台的附件。
has_changes() { [[ $(state "$1_changed") == true || -n $(state "$1_missing") ]]; }
forced() {
  [[ $(git cat-file -t "refs/tags/$1" 2>/dev/null) == tag ]] &&
    git for-each-ref --format='%(contents)' "refs/tags/$1" | grep -qixE 'Release-Force:[[:space:]]*true'
}
# same_commit <core|app>：同一個提交上這條線的標籤的版本號，新的在前；發正式版時只看正式版。
same_commit() {
  local re="$stable_re"
  [[ $channel == stable ]] || re="($stable_re|$numbered_re)"
  { git tag --points-at "$commit" --list "$1-*" | grep -xE "$1-$re" || true; } | sed "s/^$1-//" |
    awk -v prefix="$prefix-" '{ key = $0; sub("^" prefix, "", key); print key, $0 }' | sort -rV | cut -d' ' -f2
}
# core_available <版本>：同一個提交上的這個執行內核標籤已經發出，或接下來會發出。號碼不能用、推錯邊的標籤不會發出，不能等它。
core_available() {
  local found
  found=$(scripts/release-number.sh find-for-commit core --tag "core-$1") || fail "无法读取 core-$1"
  ! grep -qx 'found=true' <<<"$found" || return 0
  has_changes core || forced "core-$1" || return 1
  # published 認為號碼不能用時會直接結束子程序（結束碼也是 1），所以另外印出記號。
  [[ $( (published core "$1" "$commit" || echo usable) 2>/dev/null) == usable ]]
}
# plan <core|app|both> [執行內核版本] [用戶端版本]：規劃的結果放在 PLAN；失敗時回非 0，原因在 ${plan_error}。
plan() {
  local args=(plan "$commit" --channel "$channel" --line "$1" --force)
  [[ $channel != stable || -z ${2:-} ]] || args+=(--core-version "$2")
  [[ $channel != stable || -z ${3:-} ]] || args+=(--app-version "$3")
  PLAN=$(scripts/release-number.sh "${args[@]}" 2>"$plan_error")
}
plan_failed() {
  cat "$plan_error" >&2
  fail "$1"
}
value() { sed -n "s/^$1=//p" <<<"$PLAN" | tail -n 1; }

other='' publish=true
if [[ $rehearsal == false ]]; then
  other=app
  [[ $line == core ]] || other=core
  if published "$line" "$version" "$commit"; then
    publish=false
    echo "::notice::$tag 已由这个提交发布，不再重复构建" >&2
  fi
fi

{
  echo "## 版本状态"
  echo
  scripts/release-number.sh plan "$commit" --channel "$channel" --status
  if [[ -n $other && $publish == true ]] && has_changes "$other" && [[ -z $(same_commit "$other") ]]; then
    echo
    echo "> [!WARNING]"
    echo "> 这次只发布$(name_of "$line")；$(name_of "$other")也有尚未发布的改动，建议标签 \`$(state "${other}_next")\`。"
    echo
    echo "$(name_of "$other")尚未发布的更新记录："
    echo
    TAP_CODE_PUBLIC_NOTES=1 TAP_CODE_RELEASE_LINE=$other TAP_CODE_RELEASE_VERSION=$(next_version "$other") \
      TAP_CODE_SINCE_COMMIT=$(state "${other}_since") scripts/release-notes.sh "$commit" |
      sed -n '/^### 更新日志/,$p' | grep '^- ' || echo "- 没有可列出的更新记录"
    echo "::warning::$(name_of "$other")也有尚未发布的改动，建议标签 $(state "${other}_next")" >&2
  fi
} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"

if [[ $rehearsal == false && $publish == true ]] && ! has_changes "$line" && ! forced "$tag"; then
  message="$(name_of "$line")没有改动，内容与 $(state "${line}_latest") 相同"
  if has_changes "$other"; then
    message+="；有未发布改动的是$(name_of "$other")，建议标签 $(state "${other}_next")"
  else
    message+="；$(name_of "$other")也没有未发布的改动"
  fi
  [[ $prefix == dev ]] || fail "$message"
  echo "::warning::$message" >&2
fi

publish_core=false publish_app=false build_web=false
since='' web_version='' min_core='' web_source='' web_tag=''
if [[ -n $core_version ]]; then
  publish_core=$publish
  if ! plan core "$core_version"; then
    # 第一個正式版：還沒有正式版的網頁包可以沿用。同一個提交也要發用戶端正式版時，這裡自己建一份，不等對方。
    [[ $channel == stable ]] && web_version=$(same_commit app | sed -n 1p) && [[ -n $web_version ]] &&
      plan both "$core_version" "$web_version" || plan_failed "无法规划执行内核的发布"
  fi
  since=$(value core_since_commit) web_source=$(value core_web_source) web_tag=$(value core_web_tag)
  [[ $web_source != current || $publish_core == false ]] || build_web=true
  web_version=${web_version:-$core_version}
fi
if [[ -n $app_version ]]; then
  publish_app=$publish
  if [[ $rehearsal == false ]]; then
    for candidate in $(same_commit core); do
      ! core_available "$candidate" || { min_core=$candidate; break; }
    done
  fi
  if [[ -n $min_core ]]; then
    plan both "$min_core" "$app_version" || plan_failed "无法规划客户端的发布"
  elif plan app '' "$app_version"; then
    min_core=$(value app_min_core)
  elif grep -q 'publish core first' "$plan_error"; then
    [[ $rehearsal == true ]] ||
      fail "客户端需要尚未发布的执行内核：请先发布执行内核（在同一个提交上推送标签 $(state core_next)），再重新执行"
    min_core=$(next_version core)
    plan both || plan_failed "无法规划客户端的发布"
    echo "::warning::客户端需要尚未发布的执行内核，演练假设它是 core-$min_core" >&2
  else
    plan_failed "无法规划客户端的发布"
  fi
  since=$(value app_since_commit) web_version=$app_version
  [[ $publish_app == false ]] || build_web=true
fi
# 用戶端的簽章要經 release 環境核准：公開倉庫查不到環境或沒有設核准人時，在建置之前停止。只收開發版的倉庫與演練只提醒。
if [[ $publish_app == true ]]; then
  reviewers=$(curl -q -sS --connect-timeout 30 -K <(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN") \
    -H 'Accept: application/vnd.github+json' "${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/environments/release" |
    node -e '
      const rules = JSON.parse(require("fs").readFileSync(0, "utf8")).protection_rules ?? [];
      console.log(rules.some((r) => r.type === "required_reviewers" && r.reviewers?.length > 0));') || reviewers=unknown
  if [[ $reviewers != true ]]; then
    message="release 环境没有设置核准人，或无法读取它的设置（Settings → Environments → release → Required reviewers）"
    [[ $rehearsal == true || $prefix == dev ]] || fail "$message"
    echo "::warning::$message" >&2
  fi
fi

# 改由公開倉庫發佈之前的來源提交在這裡查不到，不當成更新說明的起點。
[[ -n $since ]] && git cat-file -e "$since^{commit}" 2>/dev/null || since=''

build_name=${app_version#"$prefix"-}
[[ ! $app_version =~ ^$stable_re$ ]] || build_name=$app_version.0
cat <<END
line=$line
commit=$commit
channel=$channel
version=${core_version:-$app_version}
publish_core=$publish_core
publish_app=$publish_app
core_version=$core_version
app_version=$app_version
app_build_name=$build_name
app_min_core=$min_core
app_build=$(value app_build)
server_version=$(value server_version)
core_format=$(value core_format)
core_web_source=$web_source
core_web_tag=$web_tag
build_web=$build_web
web_version=$web_version
since=$since
END
