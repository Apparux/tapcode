# 已發佈的狀態與遠端標籤查詢（以 source 引用；呼叫的腳本要先定義 fail）：準備、匯總、發佈與公開後複檢共用同一套遠端標籤與 Release 判斷。
# load_state <頻道> <提交>：讀一次，之後以 state <名稱> 取值，例如 state core_changed。
load_state() {
  STATE=$(scripts/release-number.sh plan "$2" --channel "$1" --status kv) || fail "无法读取已发布的版本"
}
state() { sed -n "s/^$1=//p" <<<"$STATE"; }
# has_changes <core|app>：內容跟上一版不同，或上一版還缺平台的附件。
has_changes() { [[ $(state "$1_changed") == true || -n $(state "$1_missing") ]]; }

# gh_api <方法> <路徑> <輸出檔>：呼叫目標倉庫的 GitHub REST API，印出 HTTP 狀態碼；連不上時是 000。
gh_api() {
  local repo_api=${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:?}
  curl -q -sS --connect-timeout 30 --retry 3 --retry-delay "${TAP_CODE_RETRY_DELAY:-3}" -X "$1" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "${GH_TOKEN:?}") \
    -H 'Accept: application/vnd.github+json' -o "$3" -w '%{http_code}' "$repo_api/$2" || true
}

# json_field <檔案> <路徑>：取出 JSON 物件欄位，例如 object.sha。
json_field() {
  node -e '
    const value = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    console.log(process.argv[2].split(".").reduce((v, key) => v?.[key], value) ?? "");' "$1" "$2"
}

# remote_tag_info <標籤>：查詢遠端標籤（附註標籤一路解到提交），成功時印出「<提交 SHA>\t<附註訊息 base64>」，
# 找不到（404）回退出碼 4，查詢失敗或格式異常回退出碼 2。
remote_tag_info() {
  local tag=$1 tmp code kind sha msg=''
  tmp=$(mktemp)
  code=$(gh_api GET "git/ref/tags/$tag" "$tmp")
  if [[ $code == 404 ]]; then
    rm -f "$tmp"
    return 4
  fi
  if [[ $code != 200 ]]; then
    rm -f "$tmp"
    return 2
  fi
  kind=$(json_field "$tmp" object.type 2>/dev/null || true)
  sha=$(json_field "$tmp" object.sha 2>/dev/null || true)
  while [[ $kind == tag && -n $sha ]]; do
    if [[ $(gh_api GET "git/tags/$sha" "$tmp") != 200 ]]; then
      rm -f "$tmp"
      return 2
    fi
    msg=$(node -e '
      const msg = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).message ?? "";
      console.log(Buffer.from(String(msg), "utf8").toString("base64"));' "$tmp" 2>/dev/null) || {
      rm -f "$tmp"
      return 2
    }
    kind=$(json_field "$tmp" object.type 2>/dev/null || true)
    sha=$(json_field "$tmp" object.sha 2>/dev/null || true)
  done
  rm -f "$tmp"
  [[ $kind == commit && $sha =~ ^[0-9a-f]{40}$ ]] || return 2
  printf '%s\t%s\n' "$sha" "$msg"
}

# remote_tag_commit <標籤>：印出遠端標籤指向的完整提交 SHA；找不到回 4，查詢失敗回 2。
remote_tag_commit() {
  local info rc=0
  info=$(remote_tag_info "$1") || rc=$?
  [[ $rc -eq 0 ]] || return $rc
  printf '%s\n' "${info%%$'\t'*}"
}

# remote_tag_forced <標籤>：附註標籤（遠端 API 或本機已取出的同名標籤）單獨一行寫 Release-Force: true 時回 0；
# 未帶強制標記回 1；遠端 API 查詢失敗（非 404）回 2。
remote_tag_forced() {
  local tag=$1 info msg rc=0
  info=$(remote_tag_info "$tag") || rc=$?
  if [[ $rc -eq 2 ]]; then
    return 2
  elif [[ $rc -eq 0 ]]; then
    msg=${info#*$'\t'}
    if [[ -n $msg ]] && node -e '
      const text = Buffer.from(process.argv[1], "base64").toString("utf8");
      process.exit(/^[ \t]*Release-Force:[ \t]*true[ \t]*$/im.test(text) ? 0 : 1);' "$msg"; then
      return 0
    fi
  fi
  if [[ $(git cat-file -t "refs/tags/$tag" 2>/dev/null) == tag ]] &&
    git for-each-ref --format='%(contents)' "refs/tags/$tag" | grep -qixE 'Release-Force:[[:space:]]*true'; then
    return 0
  fi
  return 1
}

# remote_line_tags <core|app>：從遠端列出這條線的所有標籤，每行「<標籤>\t<提交 SHA>」；查詢失敗時回 2（絕不當作空清單）。
remote_line_tags() {
  local line=$1 tmp code entries tag kind sha resolved rc
  tmp=$(mktemp)
  code=$(gh_api GET "git/matching-refs/tags/$line-" "$tmp")
  if [[ $code == 404 ]]; then
    rm -f "$tmp"
    return 0
  fi
  if [[ $code != 200 ]]; then
    rm -f "$tmp"
    echo "无法读取远端标签列表（HTTP ${code}）" >&2
    return 2
  fi
  entries=$(node -e '
    const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    if (!Array.isArray(list)) process.exit(1);
    for (const r of list) {
      const ref = typeof r?.ref === "string" && r.ref.startsWith("refs/tags/") ? r.ref.slice(10) : "";
      if (!ref) continue;
      const o = r.object || {};
      console.log(`${ref}\t${o.type || ""}\t${o.sha || ""}`);
    }' "$tmp" 2>/dev/null) || {
    rm -f "$tmp"
    echo "无法解析远端标签列表" >&2
    return 2
  }
  rm -f "$tmp"
  [[ -n $entries ]] || return 0
  while IFS=$'\t' read -r tag kind sha; do
    [[ -n $tag ]] || continue
    if [[ $kind == commit && $sha =~ ^[0-9a-f]{40}$ ]]; then
      printf '%s\t%s\n' "$tag" "$sha"
    else
      rc=0
      resolved=$(remote_tag_commit "$tag") || rc=$?
      if [[ $rc -eq 0 ]]; then
        printf '%s\t%s\n' "$tag" "$resolved"
      elif [[ $rc -eq 4 ]]; then
        continue
      else
        echo "无法读取远端标签 $tag" >&2
        return 2
      fi
    fi
  done <<<"$entries"
}

# channel_tag_re <preview|dev|stable>：印出該頻道允許的版本號正則與前綴「<prefix>\t<regex>」。
channel_tag_re() {
  local ch=$1 num='(0|[1-9][0-9]*)'
  case $ch in
    stable) printf 'pre\t%s\.%s\n' "$num" "$num" ;;
    dev) printf 'dev\tdev-%s\.%s\.[1-9][0-9]*\n' "$num" "$num" ;;
    preview) printf 'pre\tpre-%s\.%s\.[1-9][0-9]*\n' "$num" "$num" ;;
    *) return 2 ;;
  esac
}

# remote_same_commit <core|app> <頻道> <提交>：遠端指向這個提交、且與指定頻道一致的標籤版本號，新的在前；查詢失敗時回 2。
remote_same_commit() {
  local line=$1 ch=$2 target_commit=$3 spec prefix re raw t sha
  spec=$(channel_tag_re "$ch") || return 2
  prefix=${spec%%$'\t'*}
  re=${spec#*$'\t'}
  raw=$(remote_line_tags "$line") || return $?
  [[ -n $raw ]] || return 0
  while IFS=$'\t' read -r t sha; do
    [[ $sha == "$target_commit" && $t =~ ^$line-$re$ && $t != *-0.0 ]] || continue
    printf '%s\n' "${t#"$line-"}"
  done <<<"$raw" |
    awk -v prefix="$prefix-" '{ key = $0; sub("^" prefix, "", key); print key, $0 }' | sort -rV | cut -d' ' -f2
}

# find_release_tag <core|app> <版本>：呼叫 release-number.sh find-for-commit --tag，將鍵值印到標準輸出；失敗回 2。
find_release_tag() {
  scripts/release-number.sh find-for-commit "$1" --tag "$1-$2" || return 2
}

# is_tag_published <core|app> <版本> [提交]：這一個標籤已有正式公開（非草稿）的 Release 時回 0，未公開回 1，查詢失敗回 2。
is_tag_published() {
  local line=$1 version=$2 want=${3:-} found from
  found=$(find_release_tag "$line" "$version") || return 2
  grep -qx 'found=true' <<<"$found" && grep -qx 'draft=false' <<<"$found" || return 1
  if [[ -n $want ]]; then
    from=$(sed -n 's/^commit=//p' <<<"$found" | tail -n 1)
    [[ $from =~ ^[0-9a-f]{7,40}$ && $want == "$from"* ]] || return 1
  fi
  return 0
}

# published <core|app> <版本> <提交>：這個提交已發出這一版時回 0（同一個標籤的重跑）；還沒發出且號碼可用時回 1；
# 號碼被別的提交用掉、比已發佈的舊，或預覽版不是接在最近的正式版之後時直接呼叫 fail 停止。
published() {
  local line=$1 version=$2 commit=$3 newest from top base kind rc=0
  is_tag_published "$line" "$version" || rc=$?
  [[ $rc -ne 2 ]] || fail "无法读取 $line-$version"
  if [[ $rc -eq 0 ]]; then
    is_tag_published "$line" "$version" "$commit" || fail "$line-$version 已由其他提交发布，请使用新的版本号"
    return 0
  fi
  newest=$(state "${line}_newest")
  newest=${newest#"$line-"}
  if [[ -n $newest && $newest == "$version" ]]; then
    from=$(state "${line}_newest_commit")
    [[ $from =~ ^[0-9a-f]{7,40}$ && $commit == "$from"* ]] || fail "$line-$version 已由其他提交发布，请使用新的版本号"
    return 0
  fi
  if [[ -n $newest ]]; then
    top=$(printf '%s\n' "$newest" "$version" | sed -E 's/^(pre|dev)-//' | sort -V | tail -n 1)
    [[ ${newest#*-} != "${version#*-}" ]] || fail "$line-$version 的号码已由 $line-$newest 使用，请使用新的版本号"
    [[ $version =~ ^((pre|dev)-)?"$top"$ ]] || fail "$line-$version 比已发布的 $line-$newest 旧"
  fi
  # pre-0.1.1 比 0.1 新：先發了它，正式版 0.1 就再也發不出去。
  if [[ $version =~ ^(pre|dev)- ]]; then
    kind=${BASH_REMATCH[1]}
    base=$(state "${line}_base")
    [[ $version == "$kind-$base."* ]] || fail "$line-$version 应以 $kind-$base. 开头（$base 是最近的正式版，尚未发布正式版时为 0.0）"
  fi
  return 1
}

# version_usable <core|app> <版本>：檢查尚未公開的版本號是否可用（大於最新已發佈版、未撞號、預覽版接在最近正式版後），不退出子程序。
version_usable() {
  local line=$1 version=$2 newest top base kind
  newest=$(state "${line}_newest")
  newest=${newest#"$line-"}
  if [[ -n $newest ]]; then
    [[ $newest != "$version" && ${newest#*-} != "${version#*-}" ]] || return 1
    top=$(printf '%s\n' "$newest" "$version" | sed -E 's/^(pre|dev)-//' | sort -V | tail -n 1)
    [[ $version =~ ^((pre|dev)-)?"$top"$ ]] || return 1
  fi
  if [[ $version =~ ^(pre|dev)- ]]; then
    kind=${BASH_REMATCH[1]}
    base=$(state "${line}_base")
    [[ $version == "$kind-$base."* ]] || return 1
  fi
  return 0
}

# tag_will_publish <core|app> <版本> <頻道> <提交>：這個遠端標籤尚未公開，且符合版本順序與變更要求、接下來能實際發出時回 0；
# 已公開、沒有改動或號碼不能用時回 1；查詢失敗時回 2。
tag_will_publish() {
  local line=$1 ver=$2 ch=$3 at_commit=$4 pub_rc=0 force_rc=0
  is_tag_published "$line" "$ver" || pub_rc=$?
  if [[ $pub_rc -eq 2 ]]; then
    return 2
  elif [[ $pub_rc -eq 0 ]]; then
    return 1
  fi
  if [[ $ch != stable && $ch != dev ]]; then
    if ! has_changes "$line"; then
      remote_tag_forced "$line-$ver" || force_rc=$?
      if [[ $force_rc -eq 2 ]]; then
        return 2
      elif [[ $force_rc -ne 0 ]]; then
        return 1
      fi
    fi
  fi
  version_usable "$line" "$ver" || return 1
  return 0
}

# find_unplanned_app <頻道> <提交>：只發執行內核時，檢查同一提交上是否出現了「接下來能發出、但這次沒有包含」的 app-* 標籤。
# 找到時印出「app-<版本>」並回 0；確認沒有時回 1；查詢失敗或缺少參數時回 2（絕不把查詢失敗當作沒有）。
find_unplanned_app() {
  local ch=${1:-} target_commit=${2:-} candidates cand rc
  if [[ -z ${GH_TOKEN:-} || -z ${GITHUB_REPOSITORY:-} || -z $ch || -z $target_commit ]]; then
    echo "缺少检查远端客户端标签所需的环境变量" >&2
    return 2
  fi
  STATE=$(scripts/release-number.sh plan "$target_commit" --channel "$ch" --status kv) || {
    echo "无法读取已发布的版本状态" >&2
    return 2
  }
  candidates=$(remote_same_commit app "$ch" "$target_commit") || return 2
  for cand in $candidates; do
    rc=0
    tag_will_publish app "$cand" "$ch" "$target_commit" || rc=$?
    if [[ $rc -eq 0 ]]; then
      printf 'app-%s\n' "$cand"
      return 0
    elif [[ $rc -eq 2 ]]; then
      return 2
    fi
  done
  return 1
}

# guard_unplanned_app_before_publish <頻道> <提交>：公開之前（Review 與 Publish 寫入前）呼叫；發現補推的 app-* 或查詢失敗都立即停止。
guard_unplanned_app_before_publish() {
  local ch=${1:-} target_commit=${2:-} late_app='' rc=0
  late_app=$(find_unplanned_app "$ch" "$target_commit") || rc=$?
  if [[ $rc -eq 0 && -n $late_app ]]; then
    fail "同一提交上又推送了 ${late_app}，请对这次运行选择「Re-run all jobs」（不要选 Re-run failed jobs），重跑后两边会一起打包、核准一次并同时公开"
  elif [[ $rc -ne 1 ]]; then
    fail "无法检查同一提交上是否有后推送的客户端标签，已停止发布"
  fi
}
