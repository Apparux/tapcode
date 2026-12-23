#!/usr/bin/env python3
"""把 record_codex.sh 錄到的 rollout 精簡成測試資料，並做隱私檢查。

只拿掉與子代理判斷無關、體積大的部分（session_meta 的 base_instructions、developer 指示、world_state、
turn_context、token 用量），其餘照原樣保留（含 ordinal 與時間）；暫存目錄換成 /work/demo、/home/demo，
假服務的埠號換成 0。輸出檔名照子代理版本與父子：0.170.0-v1-parent.jsonl … （版本號照 cli_version）。
用法：python3 -I trim_rollouts.py <錄到的目錄> <testdata 目錄>
"""
import glob
import json
import os
import re
import socket
import sys

src, dst = sys.argv[1], sys.argv[2]
DROP_TYPES = {"world_state", "turn_context", "token_usage_record"}
DROP_EVENTS = {"token_count", "thread_settings_applied"}
LAB = re.compile(r"/var/tmp/t501cx\.[A-Za-z0-9]+/(work|home|codex)")
PLACE = {"work": "/work/demo", "home": "/home/demo", "codex": "/home/demo/.codex"}


def clean(text):
    text = LAB.sub(lambda m: PLACE[m.group(1)], text)
    return re.sub(r"127\.0\.0\.1:\d+", "127.0.0.1:0", text)


written = []
for path in sorted(glob.glob(os.path.join(src, "*.jsonl"))):
    lines = [json.loads(line) for line in open(path, encoding="utf-8")]
    meta = lines[0]["payload"]
    version = meta.get("cli_version", "unknown")
    multi = meta.get("multi_agent_version") or "v1"
    role = "child" if meta.get("parent_thread_id") else "parent"
    out = []
    for d in lines:
        t = d.get("type")
        p = d.get("payload") if isinstance(d.get("payload"), dict) else {}
        if t in DROP_TYPES or (t == "event_msg" and p.get("type") in DROP_EVENTS):
            continue
        if t == "response_item" and p.get("type") == "message" and p.get("role") == "developer":
            continue
        if t == "session_meta":
            p.pop("base_instructions", None)
            p.pop("dynamic_tools", None)
        out.append(clean(json.dumps(d, ensure_ascii=False, separators=(",", ":"))))
    target = os.path.join(dst, f"{version}-{multi}-{role}.jsonl")
    with open(target, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    written.append(target)
    print(target, len(out), "lines")

# 隱私檢查：真實路徑、暫存目錄、主機名、內網位址、電子郵件、金鑰。`</root>` 與 `/root/<任務>` 是 codex 的標籤與代理路徑，
# 不是檔案路徑。
host = socket.gethostname()
bad = re.compile(r"/root/|/share/|/var/tmp|t501cx|192\.168\.|100\.\d+\.\d+\.\d+|sk-[A-Za-z0-9]{8,}|AIza")
failed = False
for target in written:
    text = open(target, encoding="utf-8").read().replace("</root>", "").replace("/root/probe_task", "")
    hits = [m for m in bad.findall(text) if m]
    if len(host) >= 4 and host in text:
        hits.append(host)
    print("privacy", os.path.basename(target), "OK" if not hits else hits[:5])
    failed |= bool(hits)
sys.exit(1 if failed else 0)
