#!/usr/bin/env python3
"""將 record_claude.sh 錄到的主對話與子代理 JSONL 去識別化、精簡並執行隱私掃描。

用法：
  python3 -I server/src/harness/claude/testdata/record/trim_transcripts.py <錄製輸出目錄> server/src/harness/claude/testdata
"""
import glob
import json
import os
import re
import socket
import sys

src, dst = sys.argv[1], sys.argv[2]

LAB_RE = re.compile(r"/tmp/claude-rec\.[A-Za-z0-9]+/(work|home|cfg)")
LAB_ENCODED_RE = re.compile(r"-tmp-claude-rec-[A-Za-z0-9]+-(work|home|cfg)")
CLAUDE_TMP_RE = re.compile(r"/tmp/claude-\d+/[A-Za-z0-9_-]+/")
PLACE = {"work": "/workspace/demo", "home": "/home/demo", "cfg": "/home/demo/.claude"}
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")

uuid_map = {}


def stable_uuid(raw):
    if raw not in uuid_map:
        idx = len(uuid_map) + 1
        uuid_map[raw] = f"00000000-0000-4000-8000-{idx:012d}"
    return uuid_map[raw]


def sanitize_str(s):
    s = LAB_RE.sub(lambda m: PLACE[m.group(1)], s)
    s = LAB_ENCODED_RE.sub(lambda m: f"-workspace-demo", s)
    s = CLAUDE_TMP_RE.sub("/tmp/claude-demo/", s)
    s = re.sub(r"127\.0\.0\.1:\d+", "127.0.0.1:0", s)
    s = re.sub(r"sk-ant-[A-Za-z0-9_-]+", "sk-ant-demo", s)
    s = UUID_RE.sub(lambda m: stable_uuid(m.group(0)), s)
    return s


def sanitize_obj(obj):
    if isinstance(obj, str):
        return sanitize_str(obj)
    if isinstance(obj, list):
        return [sanitize_obj(x) for x in obj]
    if isinstance(obj, dict):
        return {k: sanitize_obj(v) for k, v in obj.items()}
    return obj


def trim_record(rec):
    """保留全部種類與結構欄位，僅縮減體積龐大的純內部上下文／二進位負載。"""
    t = rec.get("type")
    if t == "api-request-blob":
        rec = dict(rec)
        for key in ("message", "content", "payload", "block", "data"):
            if key in rec:
                rec[key] = "…"
    elif t == "api-request-shape":
        rec = dict(rec)
        for key in ("tools", "system", "messages", "shape", "data"):
            if key in rec:
                rec[key] = []
    elif t == "api-request":
        rec = dict(rec)
        for key in ("params", "tail", "thread", "keep"):
            if key in rec:
                rec[key] = {}
    elif t == "attachment":
        att = rec.get("attachment")
        if isinstance(att, dict):
            att = dict(att)
            att_type = att.get("type")
            if att_type != "model":
                for k in list(att.keys()):
                    if k == "type":
                        continue
                    v = att[k]
                    if isinstance(v, str) and len(v) > 80:
                        att[k] = v[:40] + "…"
                    elif isinstance(v, (list, dict)) and len(json.dumps(v)) > 200:
                        att[k] = [] if isinstance(v, list) else {}
            rec = dict(rec)
            rec["attachment"] = att
        if isinstance(rec.get("rendered"), list):
            rec = dict(rec)
            rec["rendered"] = [{"content": "…"}]
    elif t == "file-history-snapshot":
        rec = dict(rec)
        if isinstance(rec.get("snapshot"), dict):
            snap = dict(rec["snapshot"])
            snap["trackedFileBackups"] = {}
            rec["snapshot"] = snap
    return sanitize_obj(rec)


def process_file(in_path, out_path):
    version = None
    out_lines = []
    kinds = set()
    with open(in_path, encoding="utf-8") as fh:
        for raw in fh:
            raw = raw.strip()
            if not raw:
                continue
            rec = json.loads(raw)
            if not version and isinstance(rec.get("version"), str):
                version = rec["version"]
            t = rec.get("type")
            if t:
                kinds.add(t)
                if t == "system" and rec.get("subtype"):
                    kinds.add(f"system / {rec['subtype']}")
                elif t == "attachment" and isinstance(rec.get("attachment"), dict):
                    at = rec["attachment"].get("type")
                    if at:
                        kinds.add(f"attachment / {at}")
            out_lines.append(
                json.dumps(trim_record(rec), ensure_ascii=False, separators=(",", ":"))
            )
    with open(out_path, "w", encoding="utf-8") as out:
        out.write("\n".join(out_lines) + "\n")
    return version, len(out_lines), sorted(kinds)


main_in = os.path.join(src, "main.jsonl")
if not os.path.isfile(main_in):
    sys.exit(f"找不到主對話紀錄：{main_in}")

# 先讀版本號以命名輸出檔。
ver = None
with open(main_in, encoding="utf-8") as fh:
    for line in fh:
        obj = json.loads(line)
        if isinstance(obj.get("version"), str):
            ver = obj["version"]
            break
ver = ver or "unknown"

written = []
main_out = os.path.join(dst, f"{ver}.jsonl")
_, n_main, main_kinds = process_file(main_in, main_out)
written.append(main_out)
print(f"{main_out}: {n_main} lines, kinds={main_kinds}")

sub_files = sorted(glob.glob(os.path.join(src, "subagents", "*.jsonl")))
for idx, sf in enumerate(sub_files):
    suffix = "" if idx == 0 else f"-{idx + 1}"
    sub_out = os.path.join(dst, f"{ver}-subagent{suffix}.jsonl")
    _, n_sub, sub_kinds = process_file(sf, sub_out)
    written.append(sub_out)
    print(f"{sub_out}: {n_sub} lines, kinds={sub_kinds}")

# 隱私檢查：目前使用者家目錄、工作目錄、暫存目錄、主機名、內網位址、金鑰。
host = socket.gethostname()
home = os.path.expanduser("~")
cwd = os.getcwd()
bad = re.compile(
    r"/root/|/var/tmp|/tmp/claude-rec|192\.168\.|100\.\d+\.\d+\.\d+|sk-ant-[A-Za-z0-9]{10,}|AIza"
)
failed = False
for target in written:
    text = open(target, encoding="utf-8").read()
    hits = [m for m in bad.findall(text) if m]
    for token in (host, home, cwd):
        if len(token) >= 4 and token in text:
            hits.append(token)
    print("privacy", os.path.basename(target), "OK" if not hits else hits[:5])
    failed |= bool(hits)
sys.exit(1 if failed else 0)
