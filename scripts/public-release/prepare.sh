#!/usr/bin/env bash
# 發佈前的檢查與規劃，只讀不寫，任何一項不符就在建置之前停止：
# - 單一發佈工作流同時接受 core-* 與 app-* 標籤，標籤仍是各自獨立的 GitHub Release 標籤：
#   core-pre-0.0.4、core-0.1、app-pre-0.0.4、app-0.1；TAG_KIND=dev 時只收開發版 core-dev-0.0.4、app-dev-0.0.4。
# - 同一個提交同時有可發佈的 core-* 與 app-* 標籤時，統一由 core-* 的那次執行一併打包、經一次核准後同時公開兩邊；
#   app-* 的那次執行在 Plan 直接成功結束並在摘要寫明由哪一次處理。只依據遠端標籤與 Release 狀態判斷，不依據時間先後。
# - 兩個標籤分開推送時：先發完一邊再推另一邊，第二邊看到第一邊已公開，就只發自己；先推 app-* 因缺執行內核停止後再補推 core-*，
#   core-* 會把同一提交上尚未公開的 app-* 一併打包並同時公開，不重複也不漏發。
# - 提交要在 main 上；版本號沒有用過，也不比已發佈的舊；release-source.json 的數字沒有倒退。同一個標籤的重跑不算用過。
# - 這條線的內容要跟上一版不同，避免推錯邊；補齊上一版缺少的平台附件不算。確實要重發同樣的內容時，用附註標籤，
#   訊息裡單獨一行寫 Release-Force: true。只收開發版的倉庫不擋，只提醒。
# - 所有實際發佈（兩邊同發、只發執行內核、只發用戶端）都經 release 環境一次核准：公開倉庫未設定核准人時在建置前停止。
# - 手動執行（workflow_dispatch）為演練：兩邊所有平台完整建置與掃描，不簽章、不建立 Release、不寫入 main。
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
core_version='' app_version='' tag='' trigger_line=''
if [[ -n ${LINE:-} && $LINE != core && $LINE != app && $LINE != both ]]; then
  fail "LINE 只能是 core、app 或 both：$LINE"
fi

case ${GITHUB_EVENT_NAME:-} in
  push)
    rehearsal=false
    tag=${GITHUB_REF#refs/tags/}
    [[ ${GITHUB_REF:-} == refs/tags/* && $tag =~ ^(core|app)-($stable_re|(pre|dev)-$number\.$number\.[1-9][0-9]*)$ && $tag != *-0.0 ]] ||
      fail "版本标签格式不正确：${GITHUB_REF:-未知}（${examples}）"
    trigger_line=${tag%%-*}
    if [[ -n ${LINE:-} && $LINE != both && $LINE != "$trigger_line" ]]; then
      fail "标签 $tag 不属于这个工作流，它只发布 $LINE-…"
    fi
    version=${tag#*-}
    if [[ ! $version =~ ^$numbered_re$ ]]; then
      [[ $prefix == pre && $version =~ ^$stable_re$ ]] || fail "这个仓库不接受标签 ${tag}（${examples}）"
      channel=stable
    fi
    tag_sha=$(remote_tag_commit "$tag") || fail "标签 $tag 已不指向 $commit"
    [[ $tag_sha == "$commit" ]] || fail "标签 $tag 已不指向 $commit"
    ;;
  workflow_dispatch)
    rehearsal=true
    trigger_line=${LINE:-both}
    ;;
  *) fail "只能由版本标签触发发布，或手动执行演练" ;;
esac
if ! git merge-base --is-ancestor "$commit" refs/remotes/origin/main; then
  [[ $rehearsal == true ]] || fail "要发布的提交不在 main 上：$commit"
  echo "::warning::演练的提交不在 main 上（${commit}）；推送标签正式发布时提交必须在 main 上" >&2
fi
[[ -f release-source.json || ${REPO_PRIVATE:-false} == true ]] || fail "缺少 release-source.json：请先同步源代码"

load_state "$channel" "$commit"
next_version() { state "$1_next" | sed "s/^$1-//"; }
name_of() { if [[ $1 == core ]]; then echo 执行内核; else echo 客户端; fi; }
forced() {
  local rc=0
  remote_tag_forced "$1" || rc=$?
  [[ $rc -ne 2 ]] || fail "无法读取远端标签 $1"
  [[ $rc -eq 0 ]]
}
# same_commit <core|app>：先存進變數再逐一處理，查詢失敗時整個規劃停止；直接寫在 for 的清單裡會被當作沒有標籤。
same_commit() {
  local out
  out=$(remote_same_commit "$1" "$channel" "$commit") || fail "无法读取同一提交上的远端标签"
  [[ -z $out ]] || printf '%s\n' "$out"
}
will_publish() {
  local rc=0
  tag_will_publish "$1" "$2" "$channel" "$commit" || rc=$?
  [[ $rc -ne 2 ]] || fail "无法读取 $1-$2 的发布状态"
  [[ $rc -eq 0 ]]
}
tag_published() {
  local rc=0
  is_tag_published "$@" || rc=$?
  [[ $rc -ne 2 ]] || fail "无法读取 $1-$2 的发布状态"
  [[ $rc -eq 0 ]]
}

# find_pending_ancestor_core：只發用戶端而同一提交沒有 core-* 標籤時，看遠端是否有指向祖先提交、core_tree 完全相同且即將發出的 core-* 標籤。
find_pending_ancestor_core() {
  local spec re want_tree raw t sha ver cand_tree pub_rc
  spec=$(channel_tag_re "$channel") || return 1
  re=${spec#*$'\t'}
  want_tree=$(scripts/release-version.sh "$commit" | sed -n 's/^core_tree=//p')
  [[ -n $want_tree ]] || return 1
  raw=$(remote_line_tags core) || fail "无法读取远端标签列表"
  [[ -n $raw ]] || return 1
  while IFS=$'\t' read -r t sha; do
    [[ $sha != "$commit" && $t =~ ^core-$re$ && $t != *-0.0 ]] || continue
    git cat-file -e "$sha^{commit}" 2>/dev/null || continue
    git merge-base --is-ancestor "$sha" "$commit" 2>/dev/null || continue
    git merge-base --is-ancestor "$sha" refs/remotes/origin/main 2>/dev/null || continue
    ver=${t#core-}
    cand_tree=$(scripts/release-version.sh "$sha" | sed -n 's/^core_tree=//p')
    [[ $cand_tree == "$want_tree" ]] || continue
    pub_rc=0
    is_tag_published core "$ver" || pub_rc=$?
    [[ $pub_rc -ne 2 ]] || fail "无法读取 core-$ver 的发布状态"
    if [[ $pub_rc -ne 0 ]] && version_usable core "$ver"; then
      printf '%s\n' "$ver"
      return 0
    fi
  done <<<"$raw"
  return 1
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
check_unchanged_line() {
  local target_line=$1 target_tag=$2 other_line=app message
  [[ $target_line == core ]] || other_line=core
  if [[ $channel != stable ]] && ! has_changes "$target_line" && ! forced "$target_tag"; then
    message="$(name_of "$target_line")没有改动，内容与 $(state "${target_line}_latest") 相同"
    if has_changes "$other_line"; then
      message+="；有未发布改动的是$(name_of "$other_line")，建议标签 $(state "${other_line}_next")"
    else
      message+="；$(name_of "$other_line")也没有未发布的改动"
    fi
    [[ $prefix == dev ]] || fail "$message"
    echo "::warning::$message" >&2
  fi
}

publish_core=false publish_app=false sync_core=false sync_app=false build_web=false
delegated_to='' line=$trigger_line PLAN=''
core_since='' app_since='' web_version='' min_core='' web_source='' web_tag='' candidates=''

if [[ $rehearsal == true ]]; then
  if [[ $trigger_line == core || $trigger_line == both ]]; then
    publish_core=true
    core_version=$(next_version core)
  fi
  if [[ $trigger_line == app || $trigger_line == both ]]; then
    publish_app=true
    app_version=$(next_version app)
  fi
elif [[ $trigger_line == core ]]; then
  core_version=$version
  if published core "$core_version" "$commit"; then
    publish_core=false
    sync_core=true
    echo "::notice::$tag 已由这个提交发布，不再重复构建" >&2
    candidates=$(same_commit app)
    for candidate in $candidates; do
      if tag_published app "$candidate" "$commit"; then
        app_version=$candidate
        sync_app=true
        line=both
        break
      elif will_publish app "$candidate"; then
        # 執行內核已公開、同一提交的用戶端上次公開失敗時，重跑執行內核標籤也能補完用戶端。
        app_version=$candidate
        publish_app=true
        sync_app=true
        min_core=$core_version
        line=both
        echo "::notice::核心 $tag 已公开，继续补完同一提交尚未公开的客户端 app-$candidate" >&2
        break
      fi
    done
  else
    check_unchanged_line core "$tag"
    publish_core=true
    sync_core=true
    candidates=$(same_commit app)
    for candidate in $candidates; do
      if tag_published app "$candidate" "$commit"; then
        echo "::notice::同一提交上的 app-$candidate 已发布，本次只发布 $tag" >&2
        break
      elif will_publish app "$candidate"; then
        app_version=$candidate
        publish_app=true
        sync_app=true
        min_core=$core_version
        line=both
        break
      else
        echo "::warning::忽略同一提交上无法发布的标签 app-$candidate" >&2
      fi
    done
  fi
else
  app_version=$version
  if published app "$app_version" "$commit"; then
    publish_app=false
    sync_app=true
    echo "::notice::$tag 已由这个提交发布，不再重复构建" >&2
  else
    check_unchanged_line app "$tag"
    sibling_core=''
    candidates=$(same_commit core)
    for candidate in $candidates; do
      if will_publish core "$candidate"; then
        sibling_core=$candidate
        break
      elif tag_published core "$candidate"; then
        min_core=$candidate
        break
      fi
    done
    if [[ -n $sibling_core ]]; then
      # 核對兩邊一起發時 release-source.json 等條件也成立；不成立時兩次運行都明確報錯，不會一邊綠一邊紅。
      plan both "$sibling_core" "$app_version" || plan_failed "无法规划客户端的发布"
      delegated_to="core-$sibling_core"
      core_version=$sibling_core
      publish_core=false
      publish_app=false
      sync_core=false
      sync_app=false
      echo "::notice::同一个提交上已有标签 ${delegated_to}，本次 $tag 由 $delegated_to 的运行一并打包、核准并同时公开" >&2
    else
      publish_app=true
      sync_app=true
    fi
  fi
fi

# 寫入執行摘要：停止前也要留有兩條線的狀態，讓發版的人看得到該補推什麼或由哪一次運行處理。
{
  echo "## 版本状态"
  echo
  scripts/release-number.sh plan "$commit" --channel "$channel" --status table
  if [[ -n $delegated_to ]]; then
    echo
    echo "> [!NOTE]"
    echo "> 同一个提交上已有标签 \`$delegated_to\`，本次 \`$tag\` 与 \`$delegated_to\` 由 \`$delegated_to\` 的运行一并构建、核准并同时公开；本次运行在 Plan 结束，不重复构建。若 \`$delegated_to\` 的运行提示需要重新执行，请照它的提示处理。"
  elif [[ $publish_core == true && $publish_app == true && $rehearsal == false ]]; then
    echo
    echo "> [!NOTE]"
    echo "> 本次运行一并构建 \`core-$core_version\` 与 \`app-$app_version\`，全部平台通过汇总后经一次核准同时公开。"
  elif [[ $rehearsal == false ]]; then
    only_line='' other_line=''
    if [[ $publish_core == true && $publish_app == false ]]; then
      only_line=core other_line=app
    elif [[ $publish_app == true && $publish_core == false ]]; then
      only_line=app other_line=core
    fi
    candidates=''
    [[ -z $only_line ]] || candidates=$(same_commit "$other_line")
    if [[ -n $only_line && -z $candidates ]] && has_changes "$other_line"; then
      echo
      echo "> [!WARNING]"
      echo "> 这次只发布$(name_of "$only_line")；$(name_of "$other_line")也有尚未发布的改动，建议标签 \`$(state "${other_line}_next")\`。"
      echo
      echo "$(name_of "$other_line")尚未发布的更新记录："
      echo
      TAP_CODE_PUBLIC_NOTES=1 TAP_CODE_RELEASE_LINE=$other_line TAP_CODE_RELEASE_VERSION=$(next_version "$other_line") \
        TAP_CODE_SINCE_COMMIT=$(state "${other_line}_since") scripts/release-notes.sh "$commit" |
        sed -n '/^### 更新日志/,$p' | grep '^- ' || echo "- 没有可列出的更新记录"
      echo "::warning::$(name_of "$other_line")也有尚未发布的改动，建议标签 $(state "${other_line}_next")" >&2
    fi
  fi
} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"

if [[ -z $delegated_to ]]; then
  if [[ $publish_core == true && $publish_app == true ]]; then
    min_core=$core_version
    if ! plan both "$core_version" "$app_version"; then
      if [[ $rehearsal == true ]] && grep -q 'publish core first' "$plan_error"; then
        plan_failed "无法规划演练的发布"
      fi
      plan_failed "无法规划执行内核与客户端的发布"
    fi
    core_since=$(value core_since_commit)
    app_since=$(value app_since_commit)
    web_source=$(value core_web_source)
    web_tag=$(value core_web_tag)
    build_web=true
    web_version=$app_version
  elif [[ -n $core_version && $publish_app == false ]]; then
    if ! plan core "$core_version"; then
      plan_failed "无法规划执行内核的发布"
    fi
    core_since=$(value core_since_commit)
    web_source=$(value core_web_source)
    web_tag=$(value core_web_tag)
    [[ $web_source != current || $publish_core == false ]] || build_web=true
    web_version=$core_version
  elif [[ -n $app_version ]]; then
    if [[ -z $min_core && $rehearsal == false ]]; then
      candidates=$(same_commit core)
      for candidate in $candidates; do
        if tag_published core "$candidate" || will_publish core "$candidate"; then
          min_core=$candidate
          break
        fi
      done
    fi
    if [[ -n $min_core ]]; then
      plan both "$min_core" "$app_version" || plan_failed "无法规划客户端的发布"
    elif plan app '' "$app_version"; then
      min_core=$(value app_min_core)
    elif grep -q 'publish core first' "$plan_error"; then
      if [[ $rehearsal == false ]] && pending_core=$(find_pending_ancestor_core); then
        min_core=$pending_core
        plan both "$min_core" "$app_version" || plan_failed "无法规划客户端的发布"
      elif [[ $rehearsal == true ]]; then
        min_core=$(next_version core)
        plan both "$min_core" "$app_version" || plan_failed "无法规划客户端的发布"
        echo "::warning::客户端需要尚未发布的执行内核，演练假设它是 core-$min_core" >&2
      else
        fail "客户端需要尚未发布的执行内核：请先发布执行内核（在同一个提交上推送标签 $(state core_next)），再重新执行"
      fi
    else
      plan_failed "无法规划客户端的发布"
    fi
    app_since=$(value app_since_commit)
    web_version=$app_version
    [[ $publish_app == false ]] || build_web=true
  fi
fi

# 所有實際發佈（兩邊同發、只發執行內核、只發用戶端，包含讓位給同一提交 core-* 的 app-* 運行）都核對 release 環境核准人：
# 公開倉庫未設核准人時兩邊都在建置前停止，不會一邊紅一邊綠；只收開發版的倉庫與演練只提醒。
if [[ $rehearsal == true || $publish_core == true || $publish_app == true || -n $delegated_to ]]; then
  env_json=$(mktemp)
  env_code=$(gh_api GET "environments/release" "$env_json")
  reviewers=unknown
  custom_policies=false
  if [[ $env_code == 200 ]]; then
    read -r reviewers custom_policies < <(node -e '
      const env = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      const rules = env.protection_rules ?? [];
      const hasRev = rules.some((r) => r.type === "required_reviewers" && r.reviewers?.length > 0);
      const custom = Boolean(env.deployment_branch_policy?.custom_branch_policies);
      console.log(hasRev, custom);' "$env_json" 2>/dev/null || echo "unknown false")
  fi
  rm -f "$env_json"
  if [[ $reviewers != true ]]; then
    message="release 环境没有设置核准人，或无法读取它的设置（Settings → Environments → release → Required reviewers）"
    [[ $rehearsal == true || $prefix == dev ]] || fail "$message"
    echo "::warning::$message" >&2
  fi
  if [[ $rehearsal == false && -n $tag && $custom_policies == true ]]; then
    pol_json=$(mktemp)
    pol_code=$(gh_api GET "environments/release/deployment-branch-policies" "$pol_json")
    allowed=unknown
    if [[ $pol_code == 200 ]]; then
      allowed=$(node -e '
        const fs = require("fs");
        const tag = process.argv[2];
        const parsed = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (!Array.isArray(parsed?.branch_policies)) process.exit(1);
        const tags = parsed.branch_policies.filter((p) => !p.type || p.type === "tag").map((p) => String(p.name || ""));
        if (tags.length === 0) { console.log("false"); process.exit(0); }
        const glob = (pat) => new RegExp("^" + pat.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*").replace(/\?/g, ".") + "$");
        console.log(tags.some((p) => glob(p).test(tag)));' "$pol_json" "$tag" 2>/dev/null || echo unknown)
    fi
    rm -f "$pol_json"
    if [[ $allowed == false ]]; then
      fail "release 环境的标签规则未允许 ${tag}（请在 Settings → Environments → release → Deployment branches and tags 同时允许 core-* 与 app-*）"
    elif [[ $allowed != true ]]; then
      echo "::warning::无法确认 release 环境的标签规则是否允许 ${tag}（HTTP ${pol_code}）；若环境未允许该标签，核准步骤会被 GitHub 拒绝" >&2
    fi
  fi
fi

# 改由公開倉庫發佈之前的來源提交在這裡查不到，不當成更新說明的起點。
[[ -n $core_since ]] && git cat-file -e "$core_since^{commit}" 2>/dev/null || core_since=''
[[ -n $app_since ]] && git cat-file -e "$app_since^{commit}" 2>/dev/null || app_since=''

app_build_val=$(value app_build)
server_version_val=$(value server_version)
core_format_val=$(value core_format)
if [[ -z $app_build_val || -z $server_version_val ]]; then
  ver_info=$(scripts/release-version.sh "$commit")
  [[ -n $app_build_val ]] || app_build_val=$(sed -n 's/^app_build=//p' <<<"$ver_info" | tail -n 1)
  [[ -n $server_version_val ]] || server_version_val=$(sed -n 's/^server_version=//p' <<<"$ver_info" | tail -n 1)
fi
[[ -n $core_format_val ]] || core_format_val=$(scripts/package-release.sh --print-core-format)

build_name=''
if [[ -n $app_version ]]; then
  build_name=${app_version#"$prefix"-}
  [[ ! $app_version =~ ^$stable_re$ ]] || build_name=$app_version.0
fi
primary_version=${core_version:-$app_version}
[[ $trigger_line != app || -z $app_version ]] || primary_version=$app_version
primary_since=${core_since:-$app_since}
[[ $trigger_line != app || -z $app_version ]] || primary_since=$app_since

cat <<END
line=$line
commit=$commit
channel=$channel
version=$primary_version
publish_core=$publish_core
publish_app=$publish_app
sync_core=$sync_core
sync_app=$sync_app
delegated_to=$delegated_to
core_version=$core_version
core_since=$core_since
app_version=$app_version
app_since=$app_since
app_build_name=$build_name
app_min_core=$min_core
app_build=$app_build_val
server_version=$server_version_val
core_format=$core_format_val
core_web_source=$web_source
core_web_tag=$web_tag
build_web=$build_web
web_version=$web_version
since=$primary_since
END
