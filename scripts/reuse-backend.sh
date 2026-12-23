#!/usr/bin/env bash
# CI 優化（.github/workflows/release.yml）：後端內容（serverTree）跟已發佈的某一版一樣時，直接沿用那一版的
# tap-code-server，省掉 cargo build 與還原 server/target 快取。
# 優先從 core 版本線（core-pre-* / core-*）列出有 linux-x64 附件且 serverTree 相同的最新一版；
# 切換過渡期尚未有任何新格式 core Release 時，退回查凍結的舊 preview Release。
# 放到 <out-binary>，用上了退出 0，沒找到退出 1（CI 照常 cargo build）。只讀 GitHub，不寫。
# 用法：scripts/reuse-backend.sh <server_tree> <server_version> <out-binary>
# 環境：GH_TOKEN、TAP_CODE_TARGET_REPO（跨倉發佈時優先）或 GITHUB_REPOSITORY；GITHUB_API_URL 可換成測試伺服器。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
target_tree=${1:?server_tree}
target_version=${2:?server_version}
out=${3:?out-binary}
REPO=${TAP_CODE_TARGET_REPO:-${GITHUB_REPOSITORY:-}}
: "${GH_TOKEN:?}" "${REPO:?}"
API=${GITHUB_API_URL:-https://api.github.com}
work=$(mktemp -d)
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

AUTH_CFG=$work/curl-auth.cfg
(
  umask 077
  node -e 'process.stdout.write("header = " + JSON.stringify("Authorization: Bearer " + process.env.GH_TOKEN) + "\n");' >"$AUTH_CFG"
  chmod 600 "$AUTH_CFG"
)

api() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' "$API/repos/$REPO/$1"
}
download() {
  curl -q -fsSL -K "$AUTH_CFG" -H 'Accept: application/octet-stream' -o "$2" "$1"
}

try_pair() {
  local label=$1 meta_url=$2 bundle_url=$3 tree
  download "$meta_url" "$work/release.json" || return 1
  tree=$(node -e 'try{console.log((JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).serverTree)||"")}catch{console.log("")}' "$work/release.json")
  [[ -n $tree && $tree == "$target_tree" ]] || return 1
  download "$bundle_url" "$work/bundle.tar.gz" || return 1
  rm -rf "$work/tap-code"
  tar -xzf "$work/bundle.tar.gz" -C "$work" tap-code/tap-code-server 2>/dev/null || return 1
  chmod +x "$work/tap-code/tap-code-server"
  [[ $("$work/tap-code/tap-code-server" --version 2>/dev/null) == "tap-code-server $target_version" ]] || return 1
  install -D -m 0755 "$work/tap-code/tap-code-server" "$out"
  echo "Reusing the backend from $label (serverTree $target_tree, version $target_version)" >&2
  return 0
}

# 1) 優先查新格式 core-* Release（依 2.4 版本排序，最新在前）。
api "releases?per_page=100" >"$work/releases.json" 2>/dev/null || echo '[]' >"$work/releases.json"
while IFS=$'\t' read -r tag meta_url bundle_url; do
  [[ -n $tag && -n $meta_url && -n $bundle_url ]] || continue
  if try_pair "$tag" "$meta_url" "$bundle_url"; then
    exit 0
  fi
done < <(node -e '
  const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
  const parseNum = (s) => (/^(0|[1-9][0-9]*)$/.test(s) ? Number.parseInt(s, 10) : null);
  const parseCore = (tag) => {
    if (typeof tag !== "string" || !tag.startsWith("core-")) return null;
    const text = tag.slice(5);
    if (text.startsWith("pre-") || text.startsWith("dev-")) {
      const p = text.slice(4).split(".");
      if (p.length !== 3) return null;
      const [a, b, c] = p.map(parseNum);
      if (a === null || b === null || c === null || c <= 0) return null;
      return { a, b, pre: 1, c, text };
    }
    const p = text.split(".");
    if (p.length !== 2) return null;
    const [a, b] = p.map(parseNum);
    if (a === null || b === null || (a === 0 && b === 0)) return null;
    return { a, b, pre: 0, c: 0, text };
  };
  const cmp = (x, y) => (x.a - y.a) || (x.b - y.b) || (x.pre - y.pre) || (x.c - y.c);
  const items = (Array.isArray(list) ? list : [])
    .filter((r) => r && !r.draft)
    .map((r) => ({ r, v: parseCore(r.tag_name) }))
    .filter((x) => x.v)
    .sort((x, y) => cmp(y.v, x.v));
  for (const { r, v } of items) {
    const assets = r.assets || [];
    const meta = assets.find((a) => a.name === `tap-code-core-${v.text}-release.json`);
    // 純執行內核的包是 tap-code-kernel-…，過渡格式與更早的是 tap-code-core-…（兩種都有時用前者）。
    const bundle = [`tap-code-kernel-${v.text}-linux-x64.tar.gz`, `tap-code-core-${v.text}-linux-x64.tar.gz`]
      .map((n) => assets.find((a) => a.name === n))
      .find(Boolean);
    if (meta && bundle) console.log(`${r.tag_name}\t${meta.url}\t${bundle.url}`);
  }
' "$work/releases.json")

# 2) 切換過渡期退路：尚未有任何新格式 core Release 時，檢查凍結的舊 preview Release。
legacy_pair=$(node -e '
  const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
  const prev = (Array.isArray(list) ? list : []).find((r) => r && !r.draft && r.tag_name === "preview");
  if (!prev) process.exit(0);
  const assets = prev.assets || [];
  const meta = assets.find((a) => /^tap-code-.+-release\.json$/.test(a.name));
  const bundle = assets.find((a) => a.name === "tap-code-linux-x64.tar.gz");
  if (meta && bundle) console.log(`preview\t${meta.url}\t${bundle.url}`);
' "$work/releases.json")
if [[ -n $legacy_pair ]]; then
  IFS=$'\t' read -r tag meta_url bundle_url <<<"$legacy_pair"
  if try_pair "$tag" "$meta_url" "$bundle_url"; then
    exit 0
  fi
fi

echo "The backend content changed (serverTree $target_tree); it will be built" >&2
exit 1
