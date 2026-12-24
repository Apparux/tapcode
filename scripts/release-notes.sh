#!/usr/bin/env bash
# 生成 GitHub Release 說明（執行內核 core 與用戶端 app 共用）：
# - 不輸出安裝命令或「下载哪个」使用說明（使用與安裝說明統一放在公開倉 README.md，即 docs/release-readme.zh-SG.md）；
# - 僅輸出獨立英文段落「### Changelog」（有中文時摺疊）與獨立簡體中文段落「### 更新日志」（各含「## <版本> · <日期>」，供後端與用戶端按版本段與語言解析）；
# - 更新日誌來源是提交訊息最後一段的 Release-Note-zh／Release-Note-en trailer（沒寫的提交不列）；
# - 對外公開模式（TAP_CODE_PUBLIC_NOTES=1）不輸出原始提交標題：有對外摘要（TAP_CODE_RELEASE_SUMMARY）時照用，
#   沒有時改列上一版之後的 trailer，都沒有時寫雙語預設句。
# - 提交的根目錄有 release-source.json 時（公開倉庫，同步原始碼時產生），沒填對外摘要就用它的 notes；公開倉庫的提交沒有
#   trailer。每次同步只記到最近一次公開發佈為止，兩條線分開發版時，由這條線上一版（TAP_CODE_SINCE_COMMIT）之後的各次同步合起來。
#
# 環境變數：
#   TAP_CODE_RELEASE_LINE      core 或 app（必填於新格式；未設時依舊介面推導）
#   TAP_CODE_RELEASE_VERSION   版本號（如 pre-0.0.1、0.1）
#   TAP_CODE_RELEASE_CHANNEL   preview 或 stable（未設時依版本號是否 pre- 開頭推導）
#   TAP_CODE_SINCE_COMMIT      上一版來源提交（列這之後的該線提交的 trailer）
#   TAP_CODE_PUBLIC_NOTES      設為 1 時輸出公開說明，不列原始提交標題
#   TAP_CODE_RELEASE_SUMMARY   公開倉更新摘要（多行，每行一條；「 | 」前是簡體中文、後是英文）
#   TAP_CODE_NOTES_LIMIT       新格式最多列幾條更新記錄（舊格式是幾個提交；預設 40）
# 用法：scripts/release-notes.sh [提交，預設 HEAD]
set -euo pipefail
NOTES_HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CALLER_PWD=$PWD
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
  elif git -C "$NOTES_HERE/.." rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$NOTES_HERE/..
  elif [[ -n ${GITHUB_WORKSPACE:-} ]]; then
    local ws
    ws=$(posix_path "$GITHUB_WORKSPACE")
    if git -C "$ws" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      cand=$ws
    fi
  fi
  if [[ -z $cand ]] && git -C "$CALLER_PWD" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$CALLER_PWD
  fi
  if [[ -n $cand ]]; then
    (cd "$cand" 2>/dev/null && pwd -P) || printf '%s\n' "$cand"
  else
    printf '%s\n' "$NOTES_HERE/.."
  fi
}
REPO_ROOT=$(resolve_repo_root)
cd "$REPO_ROOT"
VERSION_SCRIPT="$NOTES_HERE/release-version.sh"
[[ -f $VERSION_SCRIPT ]] || VERSION_SCRIPT="scripts/release-version.sh"
rev=$(git rev-parse --verify --quiet "${1:-HEAD}^{commit}") || {
  echo "release-notes: not a commit: ${1:-HEAD}" >&2
  exit 1
}
# 過渡相容（第 3 批未切公開倉 release-public.yml 前）：未設 TAP_CODE_RELEASE_LINE 時沿用舊版滾動說明格式。
if [[ -z ${TAP_CODE_RELEASE_LINE:-} ]]; then
LIMIT=${TAP_CODE_NOTES_LIMIT:-40}
# 限筆數一律交給 git log --max-count，不接 head：pipefail 下 head 先結束時 git log 會收到 SIGPIPE（141）。

# 这个提交看得到的正式版标签（vX.Y.Z，不含预发布），新的在前。
mapfile -t tags < <(git tag --list 'v*' --merged "$rev" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV)
exact=$(git tag --points-at "$rev" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV | head -n 1 || true)

# MM月DD日。
day() { printf '%d月%d日' "$((10#${1:5:2}))" "$((10#${1:8:2}))"; }

# 对外发布摘要：按行输出项目符号，未填时使用默认说明（不输出原始提交记录）。
public_summary() {
  local fallback=$1 raw=${TAP_CODE_RELEASE_SUMMARY:-} printed=0 line
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [[ -n $line ]] || continue
    case $line in
      '- '* | '* '*) printf '%s\n' "$line" ;;
      *) printf -- '- %s\n' "$line" ;;
    esac
    printed=1
  done <<<"$raw"
  [[ $printed == 1 ]] || printf -- '- %s\n' "$fallback"
}

if [[ ${TAP_CODE_PUBLIC_NOTES:-0} == 1 ]]; then
  date=$(git log -1 --format=%cI "$rev")
  if [[ -n $exact ]]; then
    printf '## %s · %s\n' "${exact#v}" "$(day "$date")"
    public_summary '正式版构建发布，包含服务端、网页端与客户端组件。'
    exit 0
  fi
  eval "$(TAP_CODE_RELEASE_SRC=$REPO_ROOT bash "$VERSION_SCRIPT" "$rev")"
  last=''
  if [[ -n ${TAP_CODE_PREVIOUS:-} && -f $TAP_CODE_PREVIOUS ]]; then
    last=$(sed -n 's/^  "version": "\([^"]*\)".*/\1/p' "$TAP_CODE_PREVIOUS" | head -n 1)
  fi
  if [[ $version != "$last" ]]; then
    printf '## %s · %s\n' "$version" "$(day "$date")"
    public_summary '预览版构建更新，包含服务端、网页端与客户端组件。'
    limit=$((LIMIT - 1))
  else
    limit=$LIMIT
  fi
  if [[ -n ${TAP_CODE_PREVIOUS_NOTES:-} && -f $TAP_CODE_PREVIOUS_NOTES ]]; then
    awk -v skip="$version" -v limit="$limit" -v fresh="$([[ $version != "$last" ]] && echo 1 || echo 0)" '
      /^## / {
        split(substr($0, 4), words, " ")
        keep = !(fresh && words[1] == skip) && ++sections <= limit
      }
      keep && sections' "$TAP_CODE_PREVIOUS_NOTES"
  fi
  exit 0
fi

if [[ -n $exact ]]; then
  # 正式版：这一版一段，列从上一个正式版以来的提交。
  older=()
  for tag in "${tags[@]}"; do [[ $tag == "$exact" ]] || older+=("$tag"); done
  base=${older[0]:-}
  date=$(git log -1 --format=%cI "$rev")
  printf '## %s · %s\n' "${exact#v}" "$(day "$date")"
  git log --no-merges --max-count="$LIMIT" --format='- %s' "${base:+$base..}$rev"
  exit 0
fi
base=${tags[0]:-}

if [[ -n ${TAP_CODE_PREVIOUS:-} ]]; then
  eval "$(TAP_CODE_RELEASE_SRC=$REPO_ROOT bash "$VERSION_SCRIPT" "$rev")"
  field() { sed -n "s/^  \"$1\": \"\\([^\"]*\\)\".*/\\1/p" "$TAP_CODE_PREVIOUS" | head -n 1; }
  last=$(field version)
  if [[ $version != "$last" ]]; then
    # 上一版之后的提交；上一版不在这个提交的历史里（改写过历史）时从上一个正式版算起。
    since=$(field commit)
    if [[ -n $since ]] && git merge-base --is-ancestor "$since" "$rev" 2>/dev/null; then
      range="$since..$rev"
    else
      range="${base:+$base..}$rev"
    fi
    printf '## %s · %s\n' "$version" "$(day "$(git log -1 --format=%cI "$rev")")"
    git log --no-merges --max-count="$LIMIT" --format='- %s' "$range"
    limit=$((LIMIT - 1))
  else
    limit=$LIMIT
  fi
  # 上一版的说明：只留「## 」开头的各段（不重复这一版），连这一段最多 LIMIT 段。
  if [[ -n ${TAP_CODE_PREVIOUS_NOTES:-} && -f $TAP_CODE_PREVIOUS_NOTES ]]; then
    awk -v skip="$version" -v limit="$limit" -v fresh="$([[ $version != "$last" ]] && echo 1 || echo 0)" '
      /^## / {
        split(substr($0, 4), words, " ")
        keep = !(fresh && words[1] == skip) && ++sections <= limit
      }
      keep && sections' "$TAP_CODE_PREVIOUS_NOTES"
  fi
  exit 0
fi

# 没有上一版：一个提交一段，版本号 = 前缀.计数（从上一个正式版算起；没有正式版时从头算，照 Cargo.toml 的版本）。
if [[ -n $base ]]; then
  IFS=. read -r major minor patch <<<"${base#v}"
  prefix="$major.$minor.$((patch + 1))-preview"
else
  cargo=$(git show "$rev:server/Cargo.toml" 2>/dev/null | sed -n 's/^version = "\([0-9.]*\)".*/\1/p' | head -n 1)
  prefix="${cargo:-0.1.0}-preview"
fi
git log --no-merges --max-count="$LIMIT" --format='%H%x09%cI%x09%s' "${base:+$base..}$rev" |
  while IFS=$'\t' read -r sha date subject; do
    count=$(git rev-list --count "${base:+$base..}$sha")
    printf '## %s · %s\n- %s\n' "$prefix.$count" "$(day "$date")" "$subject"
  done
exit 0
fi

LIMIT=${TAP_CODE_NOTES_LIMIT:-40}
LINE=${TAP_CODE_RELEASE_LINE:-core}
VERSION=${TAP_CODE_RELEASE_VERSION:-}
CHANNEL=${TAP_CODE_RELEASE_CHANNEL:-}
SINCE=${TAP_CODE_SINCE_COMMIT:-}
if [[ -z $SINCE && -z ${TAP_CODE_RELEASE_LINE:-} && -n ${TAP_CODE_PREVIOUS:-} && -f ${TAP_CODE_PREVIOUS:-} ]]; then
  SINCE=$(sed -n 's/^  "commit": "\([^"]*\)".*/\1/p' "$TAP_CODE_PREVIOUS" | head -n 1)
fi

if [[ -z $VERSION ]]; then
  eval "$(TAP_CODE_RELEASE_SRC=$REPO_ROOT bash "$VERSION_SCRIPT" "$rev")"
  VERSION=$version
fi
if [[ -z $CHANNEL ]]; then
  if [[ $VERSION == dev-* ]]; then
    CHANNEL=dev
  elif [[ $VERSION == pre-* ]]; then
    CHANNEL=preview
  else
    CHANNEL=stable
  fi
fi

# MM月DD日 / Mon DD。
day() { printf '%d月%d日' "$((10#${1:5:2}))" "$((10#${1:8:2}))"; }
day_en() {
  local months=(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  local m=$((10#${1:5:2})) d=$((10#${1:8:2}))
  printf '%s %d' "${months[$((m - 1))]}" "$d"
}

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  printf '%s' "${s%"${s##*[![:space:]]}"}"
}

# 公開倉的對外摘要：每行一條；含「 | 」時前面是簡體中文、後面是英文；不含分隔符時依是否含非 ASCII 字元歸入中文或英文。
# $1 為目標語言（zh 或 en）。
summary_notes_lang() {
  local want=$1 line padded zh en
  while IFS= read -r line; do
    line=$(trim "$line")
    case $line in
      '- '* | '* '*) line=$(trim "${line:2}") ;;
    esac
    [[ -n $line ]] || continue
    padded=" $line "
    if [[ $padded == *' | '* ]]; then
      zh=$(trim "${padded%% | *}")
      en=$(trim "${padded#* | }")
    elif LC_ALL=C printf '%s' "$line" | grep -q '[^ -~]'; then
      zh=$line
      en=''
    else
      zh=''
      en=$line
    fi
    if [[ $want == zh && -n $zh ]]; then
      printf -- '- %s\n' "$zh"
    elif [[ $want == en && -n $en ]]; then
      printf -- '- %s\n' "$en"
    fi
  done <<<"${TAP_CODE_RELEASE_SUMMARY:-}"
}

# 提交訊息最後一段的 Release-Note-zh／Release-Note-en trailer（git 只認最後一段全是 trailer 的段落）：同一個
# 提交裡 zh 後面緊接的 en 配成一條邏輯項目，新的提交在前，最多 LIMIT 條邏輯項目；$1 為目標語言（zh 或 en），只輸出該語言條目。
trailer_notes_lang() {
  local want=$1
  shift
  git log --no-merges --format='%x1e%(trailers:key=Release-Note-zh,key=Release-Note-en,unfold)' "$@" |
    awk -v limit="$LIMIT" -v want="$want" -v sep="$(printf '\036')" '
      function emit(zh, en) {
        if (count >= limit) return
        count++
        if (want == "zh" && zh != "") {
          print "- " zh
        } else if (want == "en" && en != "") {
          print "- " en
        }
      }
      {
        line = $0
        sub(/\r$/, "", line)
        if (index(line, sep) == 1) {
          if (pending != "") emit(pending, "")
          pending = ""
          line = substr(line, 2)
        }
        low = tolower(line)
        if (!match(low, /^release-note-(zh|en):/)) next
        lang = substr(low, 14, 2)
        value = substr(line, RLENGTH + 1)
        gsub(/^[ \t]+|[ \t]+$/, "", value)
        if (value == "") next
        if (lang == "zh") {
          if (pending != "") emit(pending, "")
          pending = value
        } else {
          emit(pending, value)
          pending = ""
        }
      }
      END { if (pending != "") emit(pending, "") }'
}

date_iso=$(git log -1 --format=%cI "$rev")

# 只列該條線自上一版以來的提交。
range=''
if [[ -n $SINCE ]] && git merge-base --is-ancestor "$SINCE" "$rev" 2>/dev/null; then
  range="$SINCE..$rev"
fi

if [[ $LINE == app ]]; then
  pathspecs=(app bridge plugins themes package.json package-lock.json scripts/build-plugins.mjs scripts/release-extensions.sh scripts/theme-check scripts/release-neutral-build.sh scripts/install.sh scripts/tap-code.sh)
else
  pathspecs=(server app/web/icons/icon-192.png app/assets/zhtw/zhtw.json scripts/release-rustflags.sh scripts/tap-code.sh scripts/tap-code.ps1 scripts/tap-code.cmd scripts/uninstall.ps1 scripts/package-release.sh scripts/macos-release.sh scripts/windows-release.sh)
fi

# 這條線的 trailer：範圍裡有改到該線路徑的提交時只看那些；一個都沒有時（只改了指紋裡、路徑表外的檔）看整個
# 範圍；沒有上一版或範圍是空的時只看這一個提交。$1 為語言（zh 或 en）。
line_notes_lang() {
  local want=$1
  local scope=()
  if [[ -n $range ]]; then
    if [[ -n $(git rev-list --no-merges --max-count=1 "$range" -- "${pathspecs[@]}" 2>/dev/null || true) ]]; then
      scope=("$range" -- "${pathspecs[@]}")
    elif [[ -n $(git rev-list --no-merges --max-count=1 "$range" 2>/dev/null || true) ]]; then
      scope=("$range")
    fi
  fi
  [[ ${#scope[@]} -gt 0 ]] || scope=(--max-count=1 "$rev")
  trailer_notes_lang "$want" "${scope[@]}" 2>/dev/null || true
}

# release-source.json 的 notes（$1 為語言，zh 或 en），一條一行、最多 LIMIT 條，新的同步在前、重複的只列一次。換行與控制
# 字元換成空白，一條不會變成兩條，也不會被認成標題。一條帶著 lines（core、app）時只列在它寫的那幾條線，沒有時兩條線都列。執行這支腳本的機器有 node 或 python3 其中一種。
source_notes_lang() {
  local want=$1 source_rev revs=''
  if [[ -n ${TAP_CODE_SINCE_COMMIT:-} ]] && git merge-base --is-ancestor "$TAP_CODE_SINCE_COMMIT" "$rev" 2>/dev/null; then
    revs=$(git log --format=%H "$TAP_CODE_SINCE_COMMIT..$rev" -- release-source.json)
  fi
  for source_rev in ${revs:-$rev}; do
    git cat-file -e "$source_rev:release-source.json" 2>/dev/null || continue
    git show "$source_rev:release-source.json" | source_notes_of "$want"
  done | awk -v limit="$LIMIT" '!seen[$0]++ && ++printed <= limit'
}
source_notes_of() {
  if command -v node >/dev/null 2>&1; then
    WANT=$1 LINE=$LINE node -e '
      const notes = JSON.parse(require("fs").readFileSync(0, "utf8")).notes ?? [];
      if (!Array.isArray(notes)) throw new Error("release-source.json: notes must be an array");
      for (const note of notes) {
        if (Array.isArray(note?.lines) && !note.lines.includes(process.env.LINE)) continue;
        const text = typeof note?.[process.env.WANT] === "string" ? note[process.env.WANT] : "";
        const line = text.replace(/[\u0000-\u001f\u007f\s]+/g, " ").trim();
        if (line) console.log(`- ${line}`);
      }'
  else
    WANT=$1 LINE=$LINE python3 -I -c '
import json, os, re, sys
notes = json.loads(sys.stdin.buffer.read().decode("utf-8")).get("notes") or []
if not isinstance(notes, list):
    raise SystemExit("release-source.json: notes must be an array")
for note in notes:
    lines = note.get("lines") if isinstance(note, dict) else None
    if isinstance(lines, list) and os.environ["LINE"] not in lines:
        continue
    text = note.get(os.environ["WANT"]) if isinstance(note, dict) else None
    line = re.sub(r"[\x00-\x1f\x7f\s]+", " ", text).strip() if isinstance(text, str) else ""
    if line:
        sys.stdout.buffer.write(("- " + line + "\n").encode("utf-8"))
'
  fi
}

en_notes=''
zh_notes=''
if [[ ${TAP_CODE_PUBLIC_NOTES:-0} == 1 ]]; then
  en_notes=$(summary_notes_lang en)
  zh_notes=$(summary_notes_lang zh)
  if [[ -z $en_notes && -z $zh_notes ]] && git cat-file -e "$rev:release-source.json" 2>/dev/null; then
    en_notes=$(source_notes_lang en)
    zh_notes=$(source_notes_lang zh)
  fi
  if [[ -z $en_notes && -z $zh_notes ]]; then
    en_notes=$(line_notes_lang en)
    zh_notes=$(line_notes_lang zh)
  fi
  if [[ -z $en_notes && -z $zh_notes ]]; then
    if [[ $LINE == app && $CHANNEL == stable ]]; then
      zh_notes='- 客户端正式版发布。'
      en_notes='- Client stable release.'
    elif [[ $LINE == app ]]; then
      zh_notes='- 客户端预览版更新。'
      en_notes='- Client preview update.'
    elif [[ $CHANNEL == stable ]]; then
      zh_notes='- 执行内核正式版发布。'
      en_notes='- Core stable release.'
    else
      zh_notes='- 执行内核预览版更新。'
      en_notes='- Core preview update.'
    fi
  fi
else
  en_notes=$(line_notes_lang en)
  zh_notes=$(line_notes_lang zh)
  if [[ -z $en_notes && -z $zh_notes ]]; then
    zh_notes='- 常规改进与修复。'
    en_notes='- General improvements and fixes.'
  fi
fi

# 英文更新日誌獨立在前，簡體中文更新日誌獨立在後（不再中英交錯混排）。兩種都有時英文摺疊起來，GitHub 上先看到中文。
# 後端與 App 從「### 」標題讀到下一個「### 」：摺疊裡最後放一個看不見的標題，讓結尾的標記不算進英文內容；已安裝的舊版也照這個規則讀。
if [[ -n $en_notes ]]; then
  [[ -z $zh_notes ]] || printf '<details>\n<summary>English</summary>\n\n'
  echo "### Changelog"
  echo ""
  printf '## %s · %s\n' "$VERSION" "$(day_en "$date_iso")"
  printf '%s\n' "$en_notes"
  [[ -z $zh_notes ]] || printf '\n### <!-- end -->\n\n</details>\n\n'
fi
if [[ -n $zh_notes ]]; then
  echo "### 更新日志"
  echo ""
  printf '## %s · %s\n' "$VERSION" "$(day "$date_iso")"
  printf '%s\n' "$zh_notes"
fi
