#!/usr/bin/env bash
# 計算兩條版本線（執行內核 core、用戶端 app）的內容指紋、正式版基準與本機建置版本：
# - 指紋路徑清單只寫在本檔一處，發佈流程與測試共用：
#   - serverTree：編進執行檔的內容，決定套用時要不要重啟、以及能否沿用上一版執行檔。
#   - coreTree：執行內核包內容（serverTree 加上部署與打包腳本），決定執行內核要不要出版。
#   - webTree / iosTree / macosTree / androidTree / windowsTree：各用戶端平台內容，決定哪些平台要建。
# - 正式版標籤格式為 core-aa.bb 與 app-aa.bb（十進位、不補零，至少 0.1）；舊 vX.Y.Z 標籤規則已退役。
# - 本機建置（TAP_CODE_BUILD=local）兩條線各自編號：pre-<aa.bb.cc>-local.N。
# - 本檔也在 macOS bash 3.2 執行（tap-code update --local-build），不使用 bash 4 語法。
# 用法：scripts/release-version.sh [提交，預設 HEAD]
#       scripts/release-version.sh --check-tag <core-aa.bb|app-aa.bb> [提交，預設 HEAD] [基準分支，預設 main]
#       scripts/release-version.sh --list-files <core|server|web|ios|macos|android|windows|app> [提交，預設 HEAD]
#       scripts/release-version.sh --filter-files <種類[,種類...]>   （從標準輸入過濾屬於該指紋的路徑，含已刪除路徑）
# - 那個提交的根目錄有 release-source.json 時（公開倉庫，同步原始碼時產生），用戶端建置號與後端版本號用它記的數字：
#   公開倉庫的提交歷史跟開發倉庫不同，數提交數會變小。沒有這個檔時照提交數計算。
set -euo pipefail
VER_HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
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
  elif git -C "$VER_HERE/.." rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    cand=$VER_HERE/..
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
    printf '%s\n' "$VER_HERE/.."
  fi
}
cd "$(resolve_repo_root)"

# 編進執行檔的內容：server/、內嵌網頁圖示與繁體詞庫、去路徑旗標腳本。
SERVER_PATHS=(server app/web/icons/icon-192.png app/assets/zhtw/zhtw.json scripts/release-rustflags.sh)
# 執行內核包另含的部署與打包腳本：只改這裡時會出執行內核新版，但 serverTree 不變，套用不重啟。
CORE_EXTRA_PATHS=(scripts/tap-code.sh scripts/tap-code.ps1 scripts/tap-code.cmd scripts/uninstall.ps1 scripts/package-release.sh scripts/macos-release.sh scripts/windows-release.sh)
CORE_PATHS=("${SERVER_PATHS[@]}" "${CORE_EXTRA_PATHS[@]}")
# 網頁版另含的共享資源與建置腳本（app/ 以外）。
WEB_EXTRA_PATHS=(bridge plugins/default themes/default plugins/tap-plugin.d.ts package.json package-lock.json scripts/build-plugins.mjs scripts/release-extensions.sh scripts/web-bundle.mjs scripts/theme-check)
# 各原生 App 建置時讀取的 app/ 以外檔案（與 app/build-*.sh 對應）。
IOS_EXTRA_PATHS=(scripts/release-neutral-build.sh)
MACOS_EXTRA_PATHS=(scripts/release-neutral-build.sh scripts/install.sh scripts/tap-code.sh)
ANDROID_EXTRA_PATHS=(scripts/release-neutral-build.sh)
# Windows 用戶端附上 install.ps1（app/windows/CMakeLists.txt），用來在本機安裝執行內核。
WINDOWS_EXTRA_PATHS=(scripts/install.ps1)

# 十進位、不補零正式版號 aa.bb（排除 0.0）。
is_stable_ver() {
  local v=$1
  [[ $v =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ && $v != "0.0" ]]
}

# 比較兩個 aa.bb：回傳 0 表示 $1 > $2。
ver_gt() {
  local a_maj=${1%%.*} a_min=${1#*.} b_maj=${2%%.*} b_min=${2#*.}
  if ((10#$a_maj != 10#$b_maj)); then
    ((10#$a_maj > 10#$b_maj))
  else
    ((10#$a_min > 10#$b_min))
  fi
}

validate_tree_kinds() {
  local raw=$1 part
  local old_ifs=$IFS
  IFS=,
  set -f
  for part in $raw; do
    case $part in
      server | core | web | ios | macos | android | windows | app) ;;
      *)
        IFS=$old_ifs
        set +f
        echo "release-version: unknown tree kind: $part" >&2
        exit 2
        ;;
    esac
  done
  IFS=$old_ifs
  set +f
}

# 過濾路徑（純路徑行，或 git ls-tree 的「<meta>\t<path>」行）：與 tree_entries 共用唯一一份路徑規則，
# 供 --filter-files 判斷提交增刪改的檔案是否屬於該線指紋（包含已刪除的檔案）。
filter_kind_entries() {
  local kinds=$1
  validate_tree_kinds "$kinds"
  local server_p core_p web_p ios_p macos_p android_p windows_p
  server_p=$(IFS='|'; printf '%s' "${SERVER_PATHS[*]}")
  core_p=$(IFS='|'; printf '%s' "${CORE_PATHS[*]}")
  web_p=$(IFS='|'; printf '%s' "${WEB_EXTRA_PATHS[*]}")
  ios_p=$(IFS='|'; printf '%s' "${IOS_EXTRA_PATHS[*]}")
  macos_p=$(IFS='|'; printf '%s' "${MACOS_EXTRA_PATHS[*]}")
  android_p=$(IFS='|'; printf '%s' "${ANDROID_EXTRA_PATHS[*]}")
  windows_p=$(IFS='|'; printf '%s' "${WINDOWS_EXTRA_PATHS[*]}")
  awk -F'\t' \
    -v kinds=",$kinds," \
    -v server_p="$server_p" \
    -v core_p="$core_p" \
    -v web_p="$web_p" \
    -v ios_p="$ios_p" \
    -v macos_p="$macos_p" \
    -v android_p="$android_p" \
    -v windows_p="$windows_p" '
    function load_list(raw, arr,   n, i, tmp, cnt) {
      cnt = 0
      if (raw == "") return 0
      n = split(raw, tmp, "|")
      for (i = 1; i <= n; i++) {
        if (tmp[i] != "") arr[++cnt] = tmp[i]
      }
      return cnt
    }
    function in_list(p, arr, n,   i, item) {
      for (i = 1; i <= n; i++) {
        item = arr[i]
        if (p == item || index(p, item "/") == 1) return 1
      }
      return 0
    }
    function match_web(p) {
      if (index(p, "app/") == 1) {
        if (p ~ /^app\/(ios|macos|android|windows|test|integration_test)\//) return 0
        if (p ~ /^app\/(AGENTS|README)\.md$/) return 0
        if (p ~ /^app\/(build-ipa|build-macos|build-apk|unregister-app)\.sh$/) return 0
        if (p ~ /^app\/tool\// && p !~ /^app\/tool\/fonts\/.*\.py$/) return 0
        return 1
      }
      return in_list(p, a_web, n_web)
    }
    function match_ios(p) {
      if (index(p, "app/") == 1) {
        if (p ~ /^app\/(web|macos|android|windows|test|integration_test|tool)\//) return 0
        if (p ~ /^app\/(AGENTS|README)\.md$/) return 0
        if (p ~ /^app\/(build-web|build-macos|build-apk)\.sh$/) return 0
        return 1
      }
      return in_list(p, a_ios, n_ios)
    }
    function match_macos(p) {
      if (index(p, "app/") == 1) {
        if (p ~ /^app\/(web|ios|android|windows|test|integration_test|tool)\//) return 0
        if (p ~ /^app\/(AGENTS|README)\.md$/) return 0
        if (p ~ /^app\/(build-web|build-ipa|build-apk)\.sh$/) return 0
        return 1
      }
      return in_list(p, a_macos, n_macos)
    }
    function match_android(p) {
      if (index(p, "app/") == 1) {
        if (p ~ /^app\/(web|ios|macos|windows|test|integration_test)\//) return 0
        if (p ~ /^app\/(AGENTS|README)\.md$/) return 0
        if (p ~ /^app\/(build-web|build-ipa|build-macos|unregister-app)\.sh$/) return 0
        if (p ~ /^app\/tool\// && p != "app/tool/check-apk-telemetry.sh") return 0
        return 1
      }
      return in_list(p, a_android, n_android)
    }
    function match_windows(p) {
      if (index(p, "app/") == 1) {
        if (p ~ /^app\/(web|ios|macos|android|test|integration_test|tool)\//) return 0
        if (p ~ /^app\/(AGENTS|README)\.md$/) return 0
        if (p ~ /^app\/(build-web|build-ipa|build-macos|build-apk|unregister-app)\.sh$/) return 0
        return 1
      }
      return in_list(p, a_windows, n_windows)
    }
    BEGIN {
      if (index(kinds, ",app,") > 0) {
        kinds = kinds "web,ios,macos,android,windows,"
      }
      want_server = index(kinds, ",server,") > 0
      want_core = index(kinds, ",core,") > 0
      want_web = index(kinds, ",web,") > 0
      want_ios = index(kinds, ",ios,") > 0
      want_macos = index(kinds, ",macos,") > 0
      want_android = index(kinds, ",android,") > 0
      want_windows = index(kinds, ",windows,") > 0
      n_server = load_list(server_p, a_server)
      n_core = load_list(core_p, a_core)
      n_web = load_list(web_p, a_web)
      n_ios = load_list(ios_p, a_ios)
      n_macos = load_list(macos_p, a_macos)
      n_android = load_list(android_p, a_android)
      n_windows = load_list(windows_p, a_windows)
    }
    {
      p = $NF
      if (p == "") next
      if ((want_server && in_list(p, a_server, n_server)) ||
          (want_core && in_list(p, a_core, n_core)) ||
          (want_web && match_web(p)) ||
          (want_ios && match_ios(p)) ||
          (want_macos && match_macos(p)) ||
          (want_android && match_android(p)) ||
          (want_windows && match_windows(p))) {
        print $0
      }
    }
  '
}

# 列出某個指紋在指定提交所涵蓋的所有檔案與 blob 雜湊（固定排序，排除測試、文件與無關平台殼層）。
tree_entries() {
  local rev=$1 kind=$2
  case $kind in
    server)
      git ls-tree -r "$rev" -- "${SERVER_PATHS[@]}" | filter_kind_entries server | LC_ALL=C sort -k4
      ;;
    core)
      git ls-tree -r "$rev" -- "${CORE_PATHS[@]}" | filter_kind_entries core | LC_ALL=C sort -k4
      ;;
    web)
      git ls-tree -r "$rev" -- app "${WEB_EXTRA_PATHS[@]}" | filter_kind_entries web | LC_ALL=C sort -u -k4
      ;;
    ios)
      git ls-tree -r "$rev" -- app "${IOS_EXTRA_PATHS[@]}" | filter_kind_entries ios | LC_ALL=C sort -u -k4
      ;;
    macos)
      git ls-tree -r "$rev" -- app "${MACOS_EXTRA_PATHS[@]}" | filter_kind_entries macos | LC_ALL=C sort -u -k4
      ;;
    android)
      git ls-tree -r "$rev" -- app "${ANDROID_EXTRA_PATHS[@]}" | filter_kind_entries android | LC_ALL=C sort -u -k4
      ;;
    windows)
      if [[ ${#WINDOWS_EXTRA_PATHS[@]} -gt 0 ]]; then
        git ls-tree -r "$rev" -- app "${WINDOWS_EXTRA_PATHS[@]}" | filter_kind_entries windows | LC_ALL=C sort -u -k4
      else
        git ls-tree -r "$rev" -- app | filter_kind_entries windows | LC_ALL=C sort -u -k4
      fi
      ;;
    app)
      git ls-tree -r "$rev" -- app "${WEB_EXTRA_PATHS[@]}" "${IOS_EXTRA_PATHS[@]}" "${MACOS_EXTRA_PATHS[@]}" "${ANDROID_EXTRA_PATHS[@]}" ${WINDOWS_EXTRA_PATHS[@]+"${WINDOWS_EXTRA_PATHS[@]}"} |
        filter_kind_entries app | LC_ALL=C sort -u -k4
      ;;
    *)
      echo "release-version: unknown tree kind: $kind" >&2
      exit 2
      ;;
  esac
}

tree_hash() {
  tree_entries "$1" "$2" | git hash-object --stdin | cut -c1-12
}

# 列出某條線已合併至 $rev 的正式版標籤（依 aa.bb 降序，最新在前）。
sorted_stable_tags() {
  local prefix=$1 rev=$2 tag ver
  local found=()
  while IFS= read -r tag; do
    [[ -n $tag ]] || continue
    ver=${tag#"$prefix"}
    if is_stable_ver "$ver"; then
      found+=("$ver $tag")
    fi
  done < <(git tag --list "${prefix}*" --merged "$rev" || true)
  if [[ ${#found[@]} -gt 0 ]]; then
    printf '%s\n' "${found[@]}" | sort -t. -k1,1nr -k2,2nr | awk '{print $2}'
  fi
}

# 指向 $rev 的正式版標籤（若有）。
exact_stable_tag() {
  local prefix=$1 rev=$2 tag ver
  local found=()
  while IFS= read -r tag; do
    [[ -n $tag ]] || continue
    ver=${tag#"$prefix"}
    if is_stable_ver "$ver"; then
      found+=("$ver $tag")
    fi
  done < <(git tag --points-at "$rev" --list "${prefix}*" || true)
  if [[ ${#found[@]} -gt 0 ]]; then
    printf '%s\n' "${found[@]}" | sort -t. -k1,1nr -k2,2nr | head -n 1 | awk '{print $2}'
  fi
}

if [[ ${1:-} == --filter-files ]]; then
  kinds=${2:?usage: scripts/release-version.sh --filter-files KINDS}
  filter_kind_entries "$kinds"
  exit 0
fi

if [[ ${1:-} == --list-files ]]; then
  kind=${2:?usage: scripts/release-version.sh --list-files KIND [REV]}
  rev=$(git rev-parse --verify --quiet "${3:-HEAD}^{commit}") || {
    echo "release-version: not a commit: ${3:-HEAD}" >&2
    exit 1
  }
  tree_entries "$rev" "$kind" | awk -F'\t' '{print $2}'
  exit 0
fi

if [[ ${1:-} == --check-tag ]]; then
  tag=${2:?usage: scripts/release-version.sh --check-tag TAG [REV] [MAIN_REF]}
  rev=$(git rev-parse --verify --quiet "${3:-HEAD}^{commit}") || {
    echo "release-version: not a commit: ${3:-HEAD}" >&2
    exit 1
  }
  main_ref=${4:-main}
  line=''
  ver=''
  case $tag in
    core-*)
      line=core
      ver=${tag#core-}
      ;;
    app-*)
      line=app
      ver=${tag#app-}
      ;;
    *)
      echo "release-version: formal tag must start with core- or app-: $tag" >&2
      exit 1
      ;;
  esac
  is_stable_ver "$ver" || {
    echo "release-version: invalid formal version in tag $tag (expected aa.bb >= 0.1)" >&2
    exit 1
  }
  tag_commit=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}" || true)
  if [[ -n $tag_commit && $tag_commit != "$rev" ]]; then
    echo "release-version: tag $tag points to $tag_commit, not $rev" >&2
    exit 1
  fi
  # 2.5：標籤必須在 main 的第一父線上（存在對應 ref 時檢查）。
  main_tip=''
  for candidate in "$main_ref" "refs/heads/$main_ref" "refs/remotes/origin/$main_ref"; do
    main_tip=$(git rev-parse --verify --quiet "$candidate^{commit}" || true)
    [[ -n $main_tip ]] && break
  done
  if [[ -n $main_tip ]]; then
    if ! git rev-list --first-parent "$main_tip" | awk -v target="$rev" '$0 == target { found = 1 } END { exit(found ? 0 : 1) }'; then
      echo "release-version: commit $rev for tag $tag is not on the first-parent history of $main_ref" >&2
      exit 1
    fi
  fi
  # 2.5：必須比這條線所有其他正式版標籤都大。
  while IFS= read -r other; do
    [[ -n $other && $other != "$tag" ]] || continue
    other_ver=${other#"${line}-"}
    is_stable_ver "$other_ver" || continue
    if ! ver_gt "$ver" "$other_ver"; then
      echo "release-version: formal tag $tag must be greater than existing formal tag $other" >&2
      exit 1
    fi
  done < <(git tag --list "${line}-*" || true)
  echo "line=$line"
  echo "version=$ver"
  exit 0
fi

rev=$(git rev-parse --verify --quiet "${1:-HEAD}^{commit}") || {
  echo "release-version: not a commit: ${1:-HEAD}" >&2
  exit 1
}
PREVIOUS=${TAP_CODE_PREVIOUS:-}
[[ -z $PREVIOUS || -f $PREVIOUS ]] || {
  echo "release-version: no such release.json: $PREVIOUS" >&2
  exit 1
}

before() {
  [[ -n $PREVIOUS ]] || return 0
  sed -n "s/^  \"$1\": \"\\([^\"]*\\)\".*/\\1/p" "$PREVIOUS" | head -n 1
}

commit=$(git rev-parse --short=12 "$rev")
core_exact=$(exact_stable_tag "core-" "$rev")
app_exact=$(exact_stable_tag "app-" "$rev")

core_tags=()
while IFS= read -r t; do
  [[ -n $t ]] && core_tags+=("$t")
done < <(sorted_stable_tags "core-" "$rev")

app_tags=()
while IFS= read -r t; do
  [[ -n $t ]] && app_tags+=("$t")
done < <(sorted_stable_tags "app-" "$rev")

core_base='0.0'
core_previous_stable=''
for t in ${core_tags[@]+"${core_tags[@]}"}; do
  if [[ -n $core_exact && $t == "$core_exact" ]]; then
    continue
  fi
  core_previous_stable=$t
  break
done
if [[ -n $core_exact ]]; then
  core_base=${core_exact#core-}
elif [[ ${#core_tags[@]} -gt 0 ]]; then
  core_base=${core_tags[0]#core-}
fi

app_base='0.0'
app_previous_stable=''
for t in ${app_tags[@]+"${app_tags[@]}"}; do
  if [[ -n $app_exact && $t == "$app_exact" ]]; then
    continue
  fi
  app_previous_stable=$t
  break
done
if [[ -n $app_exact ]]; then
  app_base=${app_exact#app-}
elif [[ ${#app_tags[@]} -gt 0 ]]; then
  app_base=${app_tags[0]#app-}
fi

core_tree=$(tree_hash "$rev" core)
server_tree=$(tree_hash "$rev" server)
web_tree=$(tree_hash "$rev" web)
ios_tree=$(tree_hash "$rev" ios)
macos_tree=$(tree_hash "$rev" macos)
android_tree=$(tree_hash "$rev" android)
windows_tree=$(tree_hash "$rev" windows)

# release-source.json 的一個數字欄位（$1 是檔案內容、$2 是欄位名稱）。部署腳本的本機建置也會跑到這裡，那些機器不一定有
# node 或 python3，所以只用 tr 與 sed：更新記錄文字裡的引號在 JSON 裡一定寫成 \"，不會被認成欄位名稱。
source_number() {
  printf '%s' "$1" | tr -d '\r\n' |
    sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*\([1-9][0-9]*\)[[:space:]]*[,}].*/\1/p'
}
source_app_build=''
source_server_version=''
if git cat-file -e "$rev:release-source.json" 2>/dev/null; then
  source_json=$(git show "$rev:release-source.json")
  if [[ $(source_number "$source_json" version) != 1 ]]; then
    echo "release-version: unsupported release-source.json (expected version 1)" >&2
    exit 1
  fi
  source_app_build=$(source_number "$source_json" appBuild)
  source_server_version=$(source_number "$source_json" serverVersion)
  if [[ -z $source_app_build || -z $source_server_version ]]; then
    echo "release-version: release-source.json needs positive integers in appBuild and serverVersion" >&2
    exit 1
  fi
fi

app_build=${source_app_build:-$(git rev-list --count --first-parent "$rev" -- app)}

part_version() {
  local id=$1 kind=$2 found
  shift 2
  found=$(before "${kind}Version")
  if [[ $(before "${kind}Tree") == "$id" && $found =~ ^[0-9]+$ ]]; then
    echo "$found"
  elif [[ $kind == server && -n $source_server_version ]]; then
    echo "$source_server_version"
  else
    git rev-list --count --first-parent "$rev" -- "$@"
  fi
}

server_version=$(part_version "$server_tree" server "${SERVER_PATHS[@]}")

# 本機建置的版本號算法：依 2.1 與 2.4，pre-aa.bb.cc-local.N。
next_local_version() {
  local last=$1 fallback_base=$2
  if [[ $last =~ ^(pre-[0-9]+\.[0-9]+\.[0-9]+)-local\.([0-9]+)$ ]]; then
    printf '%s-local.%d\n' "${BASH_REMATCH[1]}" "$((10#${BASH_REMATCH[2]} + 1))"
  elif [[ $last =~ ^(pre-[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    printf '%s-local.1\n' "${BASH_REMATCH[1]}"
  elif [[ $last =~ ^([0-9]+\.[0-9]+)$ && $last != "0.0" ]]; then
    printf 'pre-%s.1-local.1\n' "${BASH_REMATCH[1]}"
  else
    printf 'pre-%s.1-local.1\n' "$fallback_base"
  fi
}

# 過渡相容：當未設 TAP_CODE_CORE_VERSION 且無新格式 core-aa.bb 正式版標籤時，依舊 vX.Y.Z 標籤或 TAP_CODE_PREVIOUS 推導舊版 version 欄位；
# 新格式呼叫者（release-number.sh）一律讀 core_base/app_base/*_tree/app_build 等新欄位，不受影響。
legacy_exact=''
legacy_tags=()
if [[ -z ${TAP_CODE_CORE_VERSION:-} && ${#core_tags[@]} -eq 0 ]]; then
  while IFS= read -r t; do
    [[ -n $t ]] && legacy_tags+=("$t")
  done < <(git tag --list 'v*' --merged "$rev" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV || true)
  legacy_exact=$(git tag --points-at "$rev" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV | head -n 1 || true)
fi

legacy_previous=''
if [[ -n ${TAP_CODE_CORE_VERSION:-} ]]; then
  version=$TAP_CODE_CORE_VERSION
  channel=${TAP_CODE_CHANNEL:-$([[ $version == pre-* ]] && echo preview || echo stable)}
elif [[ ${TAP_CODE_BUILD:-} == local ]]; then
  channel=local
  last_core=$(before version)
  if [[ -n $last_core && ${#core_tags[@]} -eq 0 && $last_core =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    if [[ $(before channel) == local && $last_core =~ ^(.+)\.([0-9]+)$ ]]; then
      version="${BASH_REMATCH[1]}.$((10#${BASH_REMATCH[2]} + 1))"
    elif [[ $last_core == *-* ]]; then
      version="$last_core.1"
    else
      IFS=. read -r major minor patch <<<"$last_core"
      version="$major.$minor.$((patch + 1))-local.1"
    fi
  else
    version=$(next_local_version "$last_core" "$core_base")
  fi
elif [[ -n $core_exact ]]; then
  version=${core_exact#core-}
  channel=stable
elif [[ -n $legacy_exact ]]; then
  version=${legacy_exact#v}
  channel=stable
  for t in ${legacy_tags[@]+"${legacy_tags[@]}"}; do
    if [[ $t != "$legacy_exact" ]]; then
      legacy_previous=$t
      break
    fi
  done
elif [[ ${#core_tags[@]} -eq 0 ]]; then
  channel=preview
  if [[ ${#legacy_tags[@]} -gt 0 ]]; then
    legacy_previous=${legacy_tags[0]}
    IFS=. read -r major minor patch <<<"${legacy_tags[0]#v}"
    prefix="$major.$minor.$((patch + 1))-preview"
  else
    base_pkg=$(git show "$rev:server/Cargo.toml" 2>/dev/null | sed -n 's/^version = "\([0-9.]*\)".*/\1/p' | head -n 1)
    prefix="${base_pkg:-0.1.0}-preview"
  fi
  last_core=$(before version)
  if [[ -n $PREVIOUS ]]; then
    number=${last_core#"$prefix".}
    if [[ $last_core != "$prefix".* || ! $number =~ ^[0-9]+$ ]]; then
      version="$prefix.1"
    elif [[ $(before commit) == "$commit" ]]; then
      version=$last_core
    else
      version="$prefix.$((10#$number + 1))"
    fi
  else
    if [[ -n $legacy_previous ]]; then
      cnt=$(git rev-list --count "$legacy_previous..$rev")
    else
      cnt=$(git rev-list --count "$rev")
    fi
    version="$prefix.$cnt"
  fi
else
  channel=preview
  version="pre-${core_base}.1"
fi

if [[ -n ${TAP_CODE_WEB_VERSION:-} ]]; then
  web_version=$TAP_CODE_WEB_VERSION
elif [[ ${TAP_CODE_BUILD:-} == local ]]; then
  last_web=$(before webVersion)
  if [[ -n $last_web && $last_web =~ ^[0-9]+$ ]]; then
    web_version=$app_build
  else
    web_version=$(next_local_version "$last_web" "$app_base")
  fi
elif [[ -n $app_exact ]]; then
  web_version=${app_exact#app-}
else
  web_version=$app_build
fi

echo "version=$version"
echo "channel=$channel"
echo "commit=$commit"
echo "core_tree=$core_tree"
echo "server_version=$server_version"
echo "server_tree=$server_tree"
echo "web_version=$web_version"
echo "app_build=$app_build"
echo "web_tree=$web_tree"
echo "ios_tree=$ios_tree"
echo "macos_tree=$macos_tree"
echo "android_tree=$android_tree"
echo "windows_tree=$windows_tree"
echo "core_base=$core_base"
echo "app_base=$app_base"
echo "core_exact=$core_exact"
echo "app_exact=$app_exact"
echo "core_previous_stable=$core_previous_stable"
echo "app_previous_stable=$app_previous_stable"
echo "previous=${core_previous_stable:-$legacy_previous}"
