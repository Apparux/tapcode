#!/bin/bash
# Codex 子代理 rollout 的隔離錄製：全新的 CODEX_HOME、HOME 與拋棄式工作區，模型改連本機假 Responses 服務
# （fake_responses.py，只聽 127.0.0.1）。不讀、不複製使用者的設定或憑據，不連真實模型服務，不用額度。
# 先跑 v1（預設的 multi_agent），再跑 v2（-c features.multi_agent_v2=true），錄完把 rollout 複製到 OUT，刪掉暫存目錄。
#
# 用法（在倉庫根目錄）：
#   SCENARIO=redispatch bash server/src/harness/codex/testdata/record/record_codex.sh <輸出目錄>
#   python3 -I server/src/harness/codex/testdata/record/trim_rollouts.py <輸出目錄> server/src/harness/codex/testdata
# 暫存目錄放在 /var/tmp（路徑短，去隱私時好替換；本機的 /tmp 是記憶體盤）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?請指定輸出目錄}
SCENARIO=${SCENARIO:-redispatch}
LAB=$(mktemp -d /var/tmp/t501cx.XXXX)
mkdir -p "$OUT" "$LAB/home" "$LAB/codex" "$LAB/work"
cleanup() { [ -n "${FAKE:-}" ] && kill "$FAKE" 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT
SCENARIO=$SCENARIO python3 -I "$HERE/fake_responses.py" "$OUT/requests.log" "$LAB/port" &
FAKE=$!
for _ in $(seq 50); do [ -s "$LAB/port" ] && break; sleep 0.1; done
PORT=$(cat "$LAB/port")
cat > "$LAB/codex/config.toml" <<CONFIG
model = "probe-model"
model_provider = "probe"
[model_providers.probe]
name = "probe"
base_url = "http://127.0.0.1:$PORT/v1"
wire_api = "responses"
env_key = "PROBE_API_KEY"
CONFIG
git -C "$LAB/work" init -q && echo demo > "$LAB/work/README.md"
run() {
  local name=$1; shift
  ( cd "$LAB/work" && env -i PATH="$PATH" HOME="$LAB/home" CODEX_HOME="$LAB/codex" PROBE_API_KEY=probe-key \
      NO_PROXY=127.0.0.1,localhost LANG=C.UTF-8 TERM=dumb \
      timeout 90 codex exec --skip-git-repo-check -s read-only "$@" \
      "Delegate the probe task to a subagent and report." < /dev/null ) > "$OUT/$name.out" 2>&1
  echo "$name exit=$?"
}
run v1
run v2 -c features.multi_agent_v2=true
find "$LAB/codex/sessions" -name '*.jsonl' -exec cp {} "$OUT/" \;
ls "$OUT"
