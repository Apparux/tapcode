#!/bin/bash
# Claude Code 對話與子代理紀錄的隔離錄製：全新的 HOME、CLAUDE_CONFIG_DIR 與拋棄式 git 工作區，
# 模型改連本機假 Anthropic Messages API（fake_messages.py，只聽 127.0.0.1）。
# 嚴禁讀取或複製使用者的 ~/.claude、憑據或真實對話紀錄；不連真實模型服務、不執行登入或更新。
#
# 涵蓋情境：執行命令（Bash）、修改檔案（Edit）、開子代理（Agent/Task）、恢復一輪（--resume + Read）。
#
# 用法（在倉庫根目錄，建議經 scripts/limit.sh --outside 限制記憶體並隔離會話環境）：
#   scripts/limit.sh --outside -- bash server/src/harness/claude/testdata/record/record_claude.sh <輸出目錄>
#   python3 -I server/src/harness/claude/testdata/record/trim_transcripts.py <輸出目錄> server/src/harness/claude/testdata
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?請指定輸出目錄}
CLAUDE_BIN=${CLAUDE_BIN:-$(command -v claude)}
LAB=$(mktemp -d /tmp/claude-rec.XXXXXX)
mkdir -p "$OUT" "$LAB/home" "$LAB/cfg" "$LAB/work"

cleanup() {
  if [ -n "${FAKE:-}" ]; then
    kill "$FAKE" 2>/dev/null || true
    wait "$FAKE" 2>/dev/null || true
  fi
  rm -rf "$LAB"
}
trap cleanup EXIT

python3 -I "$HERE/fake_messages.py" "$OUT/requests.log" "$LAB/port" &
FAKE=$!
for _ in $(seq 50); do
  [ -s "$LAB/port" ] && break
  sleep 0.1
done
PORT=$(cat "$LAB/port")

git -C "$LAB/work" init -q
git -C "$LAB/work" config user.name "Demo User"
git -C "$LAB/work" config user.email "demo@example.invalid"
printf 'demo-line-1\ndemo-line-2\n' > "$LAB/work/README.md"
git -C "$LAB/work" add README.md
git -C "$LAB/work" commit -q -m "init"

# 寫入最小隔離設定，跳過首次引導與資料夾信任對話框，並放行測試工具呼叫。
python3 - "$LAB/home/.claude.json" "$LAB/cfg/.claude.json" "$LAB/cfg/settings.json" "$LAB/work" <<'PY'
import json, sys
home_cj, cfg_cj, settings_path, work = sys.argv[1:5]
cj = {
    "hasCompletedOnboarding": True,
    "numStartups": 1,
    "projects": {
        work: {
            "hasTrustDialogAccepted": True,
            "allowedTools": ["Bash", "Edit", "Read", "Write", "Agent", "Task"],
        }
    },
}
for p in (home_cj, cfg_cj):
    with open(p, "w", encoding="utf-8") as f:
        json.dump(cj, f)
with open(settings_path, "w", encoding="utf-8") as f:
    json.dump(
        {"permissions": {"allow": ["Bash", "Edit", "Read", "Write", "Agent", "Task"]}},
        f,
    )
PY

SESSION_ID="11111111-1111-4111-8111-111111111111"

run_claude() {
  local name=$1
  shift
  (
    cd "$LAB/work" && env -i \
      PATH="$PATH" \
      HOME="$LAB/home" \
      CLAUDE_CONFIG_DIR="$LAB/cfg" \
      ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT" \
      ANTHROPIC_API_KEY="sk-ant-demo-000000000000000000000000" \
      NO_PROXY="127.0.0.1,localhost" \
      LANG="C.UTF-8" \
      TERM="xterm-256color" \
      DISABLE_AUTOUPDATER="1" \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1" \
      timeout 120 "$CLAUDE_BIN" "$@" < /dev/null
  ) > "$OUT/$name.out" 2>&1 || echo "$name exit=$?"
}

echo "Claude version: $("$CLAUDE_BIN" --version)" | tee "$OUT/version.txt"

# 第 1 輪：執行命令（Bash）＋修改檔案（Edit）＋開子代理（Agent/Task）。
run_claude round1 -p --model claude-sonnet-4-6 --session-id "$SESSION_ID" \
  "Run a shell command, edit README.md, and delegate a quick subagent check."

# 第 2 輪：以 --resume 恢復同一對話並讀取修改後的檔案（Read）。
run_claude round2 -p --model claude-sonnet-4-6 --resume "$SESSION_ID" \
  "RESUME_ROUND_CHECK: read README.md and summarize."

mkdir -p "$OUT/subagents"
find "$LAB/cfg/projects" -maxdepth 2 -name "$SESSION_ID.jsonl" -exec cp {} "$OUT/main.jsonl" \;
find "$LAB/cfg/projects" -maxdepth 4 -path "*/$SESSION_ID/subagents/*" -type f \( -name "*.jsonl" -o -name "*.meta.json" \) -exec cp {} "$OUT/subagents/" \;
ls -la "$OUT" "$OUT/subagents"
