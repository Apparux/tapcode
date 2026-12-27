#!/usr/bin/env bash
# 打包執行內核發佈包（Linux x64）或用戶端網頁版更新包：
#
# 模式 1（預設，執行內核包）：
#   scripts/package-release.sh [--core-format transition|pure] [--web-dir <已解開的 tap-code-web 目錄>] <輸出資料夾>
#   輸出（一律帶版本號，不再產出固定別名）：
#   - transition：tap-code-core-<版本>-linux-x64.tar.gz 與 .sha256（舊的更新器與安裝腳本認得的檔名）
#   - pure：tap-code-kernel-<版本>-linux-x64.tar.gz 與 .sha256（舊程式不認得，會停在最近的過渡版本）
#   - tap-code-core-<版本>-release.json（兩種格式都用這個名稱，coreFormat 記著是哪一種）
#   包內為 tap-code/：tap-code、tap-code-server、git-remote-tap-pool（若有）與 release.json；transition 格式另帶
#   app-web/、bridge/、plugins/default、themes/default 與 web-release.json（網頁版來自 --web-dir，未給時用本機的建置）。
#   scripts/package-release.sh --print-core-format：只印出這一次會用的格式（發佈流程與檢查腳本照它決定要不要準備網頁版）。
#
# 模式 2（用戶端網頁版更新包）：
#   scripts/package-release.sh --web <輸出資料夾>
#   輸出：
#   - Tap-Code-<版本>-web.tar.gz 與 .sha256
#   包內為 tap-code-web/：app-web/、bridge/、plugins/default、themes/default 與 web-release.json。app-web/ 的大檔只存 .br
#   （scripts/web-bundle.mjs pack），要能提供它們的執行內核才裝得上；--web-dir 帶進執行內核包時還原成原檔（unpack）。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# 執行內核發佈包的格式（唯一的開關，見 docs/deployment.md 的「更新」）：
# - pure（預設）：純執行內核（只有 tap-code、tap-code-server、git-remote-tap-pool 與 release.json），附件名為 tap-code-kernel-…；
#   舊程式只認舊檔名，會略過純執行內核的版本、停在最近的過渡版本，升上去之後再由新程式更新到最新版。
# - transition：純執行內核之外再帶一份網頁版、預設插件與主題，沿用舊的附件檔名（tap-code-core-…），供舊更新器與舊安裝腳本
#   平滑過渡；各倉庫各平台都已有過渡版本後切換為 pure，release-number.sh 仍會檢查並永久保留各平台最新的過渡版本。
# TAP_CODE_CORE_FORMAT 與 --core-format 只給測試與單次覆寫用。
CORE_FORMAT_DEFAULT=pure

usage() {
  echo "usage: scripts/package-release.sh [--web | --core-format transition|pure | --web-dir DIR] OUT_DIR | --print-core-format" >&2
  exit 2
}

mode=core
web_dir=''
out=''
core_format=${TAP_CODE_CORE_FORMAT:-$CORE_FORMAT_DEFAULT}
print_format=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --web)
      mode=web
      shift
      ;;
    --web-dir)
      [[ $# -ge 2 ]] || usage
      web_dir=$2
      shift 2
      ;;
    --core-format)
      [[ $# -ge 2 ]] || usage
      core_format=$2
      shift 2
      ;;
    --print-core-format)
      print_format=1
      shift
      ;;
    -*) usage ;;
    *)
      [[ -z $out ]] || usage
      out=$1
      shift
      ;;
  esac
done
[[ $core_format == transition || $core_format == pure ]] || {
  echo "package-release: unknown core format: $core_format (use transition or pure)" >&2
  exit 2
}
if ((print_format)); then
  echo "$core_format"
  exit 0
fi
[[ -n $out ]] || usage

eval "$(scripts/release-version.sh)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 讀取執行內核與用戶端的雙向相容等級宣告（唯一來源：server/src/compat.rs 與 app/lib/logic/compat.dart）。
compat_client_level=1
compat_min_core_level=1
compat_min_core_ver=0.1
if [[ -f app/lib/logic/compat.dart ]]; then
  compat_client_level=$(sed -n 's/^const int ownClientApiLevel = \([0-9][0-9]*\);/\1/p' app/lib/logic/compat.dart | head -n 1)
  compat_min_core_level=$(sed -n 's/^const int ownMinCoreLevel = \([0-9][0-9]*\);/\1/p' app/lib/logic/compat.dart | head -n 1)
  compat_min_core_ver=$(sed -n "s/^const String ownMinCoreVersion = '\\([^']*\\)';/\\1/p" app/lib/logic/compat.dart | head -n 1)
  compat_client_level=${compat_client_level:-1}
  compat_min_core_level=${compat_min_core_level:-1}
  compat_min_core_ver=${compat_min_core_ver:-0.1}
fi

if [[ $mode == web ]]; then
  app_ver=${TAP_CODE_APP_VERSION:?TAP_CODE_APP_VERSION is required for --web}
  app_min_core=${TAP_CODE_APP_MIN_CORE:?TAP_CODE_APP_MIN_CORE is required for --web}
  build_num=${TAP_CODE_APP_BUILD:-$app_build}
  [[ -f app/build/web/index.html ]] || { echo "package-release: build Flutter web app first" >&2; exit 1; }
  [[ ! -e app/build/web/.preview-only ]] || {
    echo "package-release: app/build/web was built with --fast (preview only); rebuild with app/build-web.sh" >&2
    exit 1
  }
  grep -qF "\"build_number\":\"$build_num\"" app/build/web/version.json || {
    echo "package-release: app/build/web was not built as build $build_num (set TAP_CODE_CLIENT_BUILD)" >&2
    exit 1
  }
  [[ -f bridge/dist/tap-bridge.js && -f bridge/dist/tap-bridge-early.js ]] || {
    echo "package-release: build the annotation script first (npm run build)" >&2
    exit 1
  }
  root=$work/tap-code-web
  install -d "$root/bridge" "$root/plugins" "$root/themes"
  install -m 0644 bridge/dist/tap-bridge.js bridge/dist/tap-bridge-early.js "$root/bridge/"
  cp -a app/build/web "$root/app-web"
  rm -rf "$root/app-web/manage"
  scripts/release-extensions.sh plugins plugins/default "$root/plugins/default"
  scripts/release-extensions.sh themes themes/default "$root/themes/default"
  web_channel=${TAP_CODE_CHANNEL:-$channel}
  cat >"$root/web-release.json" <<EOF
{
  "version": "$app_ver",
  "channel": "$web_channel",
  "build": "$build_num",
  "commit": "$commit",
  "webTree": "$web_tree",
  "minCore": "$app_min_core",
  "clientApiLevel": $compat_client_level,
  "minCoreLevel": $compat_min_core_level,
  "minCoreVersion": "$compat_min_core_ver"
}
EOF
  node scripts/web-bundle.mjs pack "$root"
  install -d "$out"
  name="Tap-Code-$app_ver-web.tar.gz"
  tar -C "$work" --owner=0 --group=0 -czf "$out/$name" tap-code-web
  (cd "$out" && sha256sum "$name" >"$name.sha256")
  echo "Packaged web $app_ver (build $build_num, minCore $app_min_core) -> $out/$name"
  exit 0
fi

# 執行內核包（Linux x64）。設了 TAP_CODE_CORE_VERSION 或 --web-dir 時走新格式（只出帶版本號附件、無固定別名）；
# 未設時為過渡期舊格式（供尚未切換第 6 批前的 release-public.yml 使用）。
platform=linux-x64
legacy_mode=0
if [[ -z ${TAP_CODE_CORE_VERSION:-} && -z $web_dir ]]; then
  legacy_mode=1
fi
# 舊格式的檔名（tap-code-<版本>-…與固定別名 tap-code-linux-x64.tar.gz）是更早的更新器認得的：純執行內核不能用。
if [[ $legacy_mode == 1 && $core_format == pure ]]; then
  echo "package-release: a pure core bundle needs TAP_CODE_CORE_VERSION (the legacy names would be taken by old updaters)" >&2
  exit 1
fi
core_ver=${TAP_CODE_CORE_VERSION:-$version}
core_channel=${TAP_CODE_CHANNEL:-$channel}
srv_ver=${TAP_CODE_SERVER_VERSION:-$server_version}
binary=${CARGO_TARGET_DIR:-server/target}/release/tap-code-server
[[ -x $binary ]] || {
  echo "package-release: build the backend first" >&2
  exit 1
}
[[ $("$binary" --version) == "tap-code-server $srv_ver" ]] || {
  echo "package-release: the backend was not built as $srv_ver (set TAP_CODE_SERVER_VERSION)" >&2
  exit 1
}
parsers=$("$binary" parsers)
[[ $parsers =~ ^[a-z0-9_:,-]+$ ]] || {
  echo "package-release: the backend reports no parser versions" >&2
  exit 1
}

if [[ $core_format == pure && -n $web_dir ]]; then
  echo "package-release: note: --web-dir is ignored for pure Core packaging" >&2
fi

root=$work/tap-code
install -d "$root"
install -m 0755 scripts/tap-code.sh "$root/tap-code"
install -m 0755 "$binary" "$root/tap-code-server"
pool_helper="$(dirname "$binary")/git-remote-tap-pool"
if [[ -x $pool_helper ]]; then
  install -m 0755 "$pool_helper" "$root/git-remote-tap-pool"
fi

compat_core_level=1
compat_min_client_level=1
compat_min_client_ver=0.1
if [[ -f server/src/compat.rs ]]; then
  compat_core_level=$(sed -n 's/^pub const CORE_API_LEVEL: u32 = \([0-9][0-9]*\);/\1/p' server/src/compat.rs | head -n 1)
  compat_min_client_level=$(sed -n 's/^pub const MIN_CLIENT_LEVEL: u32 = \([0-9][0-9]*\);/\1/p' server/src/compat.rs | head -n 1)
  compat_min_client_ver=$(sed -n 's/^pub const MIN_CLIENT_VERSION: &str = "\([^"]*\)";/\1/p' server/src/compat.rs | head -n 1)
  compat_core_level=${compat_core_level:-1}
  compat_min_client_level=${compat_min_client_level:-1}
  compat_min_client_ver=${compat_min_client_ver:-0.1}
fi

# 過渡格式：再帶一份網頁版、標注腳本與預設的插件、主題（改成純執行內核之前的一體包就是這樣），另附網頁版自己的
# web-release.json（新的部署腳本照它在 web-client/ 建一份網頁版）。舊的檢查只看這幾個檔與資料夾在不在、
# 都是一般檔案或資料夾（包裡不得有連結）。
web_fields='  "coreFormat": "pure",
'
if [[ $core_format == transition ]]; then
  install -d "$root/bridge" "$root/plugins" "$root/themes"
  if [[ -n $web_dir ]]; then
    [[ -d $web_dir/app-web && -f $web_dir/app-web/index.html && -f $web_dir/web-release.json &&
      -f $web_dir/bridge/tap-bridge.js && -f $web_dir/bridge/tap-bridge-early.js &&
      -d $web_dir/plugins/default && -d $web_dir/themes/default ]] || {
      echo "package-release: invalid --web-dir: $web_dir" >&2
      exit 1
    }
    [[ ! -e $web_dir/app-web/.preview-only ]] || {
      echo "package-release: $web_dir/app-web was built with --fast (preview only)" >&2
      exit 1
    }
    cp -a "$web_dir/app-web" "$root/app-web"
    install -m 0644 "$web_dir/bridge/tap-bridge.js" "$web_dir/bridge/tap-bridge-early.js" "$root/bridge/"
    cp -a "$web_dir/plugins/default" "$root/plugins/default"
    cp -a "$web_dir/themes/default" "$root/themes/default"
    install -m 0644 "$web_dir/web-release.json" "$root/web-release.json"
    # 過渡格式給舊的安裝升級：舊程式只認原檔。
    node scripts/web-bundle.mjs unpack "$root"
    eval "$(node -e '
      const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      const esc = (v) => String(v ?? "").replace(/[^A-Za-z0-9._+-]/g, "");
      console.log(`bundle_web_version=${esc(m.version)}`);
      console.log(`bundle_web_build=${esc(m.build)}`);
      console.log(`bundle_web_tree=${esc(m.webTree)}`);
      console.log(`bundle_web_min_core=${esc(m.minCore)}`);
      console.log(`bundle_web_client_level=${esc(m.clientApiLevel)}`);
    ' "$web_dir/web-release.json")"
    [[ -n $bundle_web_version && -n $bundle_web_min_core ]] || {
      echo "package-release: $web_dir/web-release.json has no version or minCore" >&2
      exit 1
    }
  else
    [[ -f app/build/web/index.html ]] || {
      echo "package-release: build the Flutter web app first (or pass --web-dir) for a transition core bundle" >&2
      exit 1
    }
    [[ ! -e app/build/web/.preview-only ]] || {
      echo "package-release: app/build/web was built with --fast (preview only); rebuild with app/build-web.sh" >&2
      exit 1
    }
    bundle_web_build=${TAP_CODE_WEB_BUILD:-$app_build}
    grep -qF "\"build_number\":\"$bundle_web_build\"" app/build/web/version.json || {
      echo "package-release: app/build/web was not built as build $bundle_web_build (set TAP_CODE_CLIENT_BUILD)" >&2
      exit 1
    }
    [[ -f bridge/dist/tap-bridge.js && -f bridge/dist/tap-bridge-early.js ]] || {
      echo "package-release: build the annotation script first (npm run build)" >&2
      exit 1
    }
    install -m 0644 bridge/dist/tap-bridge.js bridge/dist/tap-bridge-early.js "$root/bridge/"
    cp -a app/build/web "$root/app-web"
    scripts/release-extensions.sh plugins plugins/default "$root/plugins/default"
    scripts/release-extensions.sh themes themes/default "$root/themes/default"
    bundle_web_version=${TAP_CODE_WEB_VERSION:-$web_version}
    bundle_web_tree=$web_tree
    bundle_web_min_core=${TAP_CODE_WEB_MIN_CORE:-$core_ver}
    bundle_web_client_level=$compat_client_level
    [[ $legacy_mode == 0 ]] || bundle_web_version=$bundle_web_build
    cat >"$root/web-release.json" <<EOF
{
  "version": "$bundle_web_version",
  "channel": "$core_channel",
  "build": "$bundle_web_build",
  "commit": "$commit",
  "webTree": "$bundle_web_tree",
  "minCore": "$bundle_web_min_core",
  "clientApiLevel": $compat_client_level,
  "minCoreLevel": $compat_min_core_level,
  "minCoreVersion": "$compat_min_core_ver"
}
EOF
    chmod 0644 "$root/web-release.json"
  fi
  rm -rf "$root/app-web/manage"
  # 網頁版的用戶端相容等級低於這一版執行內核要的：包在一起也開不了，直接失敗。
  if [[ $bundle_web_client_level =~ ^[0-9]+$ ]] && ((bundle_web_client_level < compat_min_client_level)); then
    echo "package-release: web $bundle_web_version (client level $bundle_web_client_level) is too old for this core (needs $compat_min_client_level)" >&2
    exit 1
  fi
  web_fields="  \"coreFormat\": \"transition\",
  \"webVersion\": \"$bundle_web_version\",
  \"webBuild\": \"$bundle_web_build\",
  \"webTree\": \"$bundle_web_tree\",
  \"webMinCore\": \"$bundle_web_min_core\",
"
fi

# 一行一項（部署腳本不用 JSON 工具，照行讀）。
cat >"$root/release.json" <<EOF
{
  "version": "$core_ver",
  "channel": "$core_channel",
  "commit": "$commit",
  "coreTree": "$core_tree",
  "coreApiLevel": "$compat_core_level",
  "minClientLevel": "$compat_min_client_level",
  "minClientVersion": "$compat_min_client_ver",
${web_fields}  "serverVersion": "$srv_ver",
  "serverTree": "$server_tree",
  "parsers": "$parsers",
  "platform": "$platform",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF

install -d "$out"
if [[ $legacy_mode == 1 ]]; then
  name="tap-code-$core_ver-$platform.tar.gz"
  tar -C "$work" --owner=0 --group=0 -czf "$out/$name" tap-code
  (cd "$out" && sha256sum "$name" >"$name.sha256")
  cp "$out/$name" "$out/tap-code-$platform.tar.gz"
  (cd "$out" && sha256sum "tap-code-$platform.tar.gz" >"tap-code-$platform.tar.gz.sha256")
  cp "$root/release.json" "$out/tap-code-$core_ver-release.json"
  echo "Packaged $core_ver ($core_channel, $core_format): server $srv_ver -> $out/$name"
else
  # 純執行內核換一個舊程式不認得的檔名（見 CORE_FORMAT_DEFAULT）。
  if [[ $core_format == pure ]]; then
    name="tap-code-kernel-$core_ver-$platform.tar.gz"
  else
    name="tap-code-core-$core_ver-$platform.tar.gz"
  fi
  tar -C "$work" --owner=0 --group=0 -czf "$out/$name" tap-code
  (cd "$out" && sha256sum "$name" >"$name.sha256")
  cp "$root/release.json" "$out/tap-code-core-$core_ver-release.json"
  echo "Packaged core $core_ver ($core_channel, $core_format): server $srv_ver -> $out/$name"
fi
