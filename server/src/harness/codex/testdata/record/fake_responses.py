#!/usr/bin/env python3
"""本機假 Responses API（只聽 127.0.0.1）：讓 codex 在隔離的 CODEX_HOME 裡跑子代理，錄真實的 rollout 寫法。

不連任何真實模型服務，也不叫子代理做任何命令或檔案操作。照請求內容決定回應：
- 子代理（請求裡沒有 spawn_agent 工具）：回覆文字 OK。
- 父對話：spawn_agent 開一個子代理 → wait_agent →（`SCENARIO=redispatch` 時）v1 的 send_input／v2 的 followup_task
  再派一次 → wait_agent → 回覆文字結束。
每一次請求的工具宣告與輸入摘要寫到 LOG（JSON 一行一筆），供核對參數名稱（例如 v1 send_input 的 `target`）。
用法：`python3 -I fake_responses.py <LOG> <寫入埠號的檔案>`；由 record_codex.sh 啟動。
"""
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

LOG = sys.argv[1]
PORT_FILE = sys.argv[2]
TASK = "probe-subagent-task: reply with the single word OK"
state = {"n": 0}
lock = threading.Lock()


def tools_of(req):
    out = {}
    for tool in req.get("tools") or []:
        if tool.get("type") == "function":
            out[tool.get("name")] = tool.get("parameters", {}).get("properties", {}).keys()
        elif tool.get("type") == "namespace":
            for inner in tool.get("tools") or []:
                out[f"{tool.get('name')}.{inner.get('name')}"] = (inner.get("parameters") or {}).get("properties", {}).keys()
        else:
            out[str(tool.get("type")) + ":" + str(tool.get("name"))] = []
    return {k: sorted(v) for k, v in out.items()}


def text_of(req):
    parts = []
    for item in req.get("input") or []:
        if isinstance(item, dict):
            content = item.get("content")
            if isinstance(content, list):
                for c in content:
                    if isinstance(c, dict) and isinstance(c.get("text"), str):
                        parts.append(c["text"])
            if isinstance(item.get("output"), str):
                parts.append(item["output"])
            if item.get("type") in ("function_call", "function_call_output"):
                parts.append(f"<{item.get('type')}:{item.get('name') or item.get('call_id')}>")
    return "\n".join(parts)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        return

    def do_GET(self):
        body = b'{"object":"list","data":[]}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0") or 0))
        try:
            req = json.loads(raw.decode("utf-8", "ignore") or "{}")
        except Exception:  # noqa: BLE001
            req = {}
        tools = tools_of(req)
        text = text_of(req)
        with lock:
            state["n"] += 1
            n = state["n"]
        def tool(name):
            return next((k for k in tools if k.split(".")[-1] == name), None)

        def call(full, args):
            item = {"type": "function_call", "id": f"fc_{n}", "call_id": f"call_{full.split('.')[-1]}_{n}",
                    "status": "completed", "name": full.split(".")[-1], "arguments": json.dumps(args)}
            if "." in full:
                item["namespace"] = full.split(".")[0]
            return item

        spawn = tool("spawn_agent")
        wait = tool("wait_agent")
        again = tool("send_input") or tool("followup_task")
        waits = text.count("<function_call:wait_agent>")
        sent_again = again is not None and f"<function_call:{again.split('.')[-1]}>" in text
        agent_id = None
        for line in text.splitlines():
            if line.startswith("{") and ('"agent_id"' in line or '"task_name"' in line):
                try:
                    out = json.loads(line)
                    agent_id = out.get("agent_id") or out.get("task_name")
                except Exception:  # noqa: BLE001
                    pass
        if spawn is None:
            item = {"type": "message", "role": "assistant", "id": f"msg_{n}", "status": "completed",
                    "content": [{"type": "output_text", "text": "OK", "annotations": []}]}
            kind = "child-text"
        elif "<function_call:spawn_agent>" not in text:
            props = tools[spawn]
            args = {"message": TASK}
            if "task_name" in props:
                args["task_name"] = "probe_task"
            item = call(spawn, args)
            kind = "spawn"
        elif wait and waits == 0:
            props = tools[wait]
            args = {"timeout_ms": 30000}
            if "targets" in props and agent_id:
                args["targets"] = [agent_id]
            item = call(wait, args)
            kind = "wait-1"
        elif again and agent_id and not sent_again and os.environ.get("SCENARIO") == "redispatch":
            item = call(again, {"target": agent_id, "message": "probe-second-task: reply with OK again"})
            kind = "redispatch"
        elif wait and sent_again and waits == 1:
            props = tools[wait]
            args = {"timeout_ms": 30000}
            if "targets" in props and agent_id:
                args["targets"] = [agent_id]
            item = call(wait, args)
            kind = "wait-2"
        else:
            item = {"type": "message", "role": "assistant", "id": f"msg_{n}", "status": "completed",
                    "content": [{"type": "output_text", "text": "Done.", "annotations": []}]}
            kind = "parent-text"
        with open(LOG, "a", encoding="utf-8") as log:
            log.write(json.dumps({"n": n, "path": self.path, "kind": kind, "tools": tools,
                                  "text_tail": text[-400:]}, ensure_ascii=False) + "\n")
        rid = f"resp_{n}"
        usage = {"input_tokens": 10, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 2,
                 "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 12}
        events = [
            {"type": "response.created", "response": {"id": rid, "status": "in_progress", "output": []}},
            {"type": "response.output_item.added", "output_index": 0, "item": item},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {"id": rid, "status": "completed", "output": [item], "usage": usage}},
        ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for ev in events:
            self.wfile.write(f"event: {ev['type']}\ndata: {json.dumps(ev)}\n\n".encode())
        self.wfile.flush()


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
