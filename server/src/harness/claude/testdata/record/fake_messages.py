#!/usr/bin/env python3
"""本機假 Anthropic Messages API（只聽 127.0.0.1）：供官方 Claude Code 在隔離環境錄製真實對話紀錄。

不連任何真實模型服務，也不讀取使用者憑據。依請求裡的工具清單與對話進度回傳串流 SSE：
- 子代理請求（工具清單不含 Agent/Task，或輸入提示命中子代理標記）：回覆思考與簡短文字。
- 主對話第 1 輪：依序呼叫 Bash（執行命令）→ Edit（修改檔案）→ Agent/Task（開子代理）→ 回覆完成。
- 主對話第 2 輪（--resume 恢復）：呼叫 Read 讀取修改後的檔案 → 回覆總結。

用法：python3 -I fake_messages.py <LOG> <寫入埠號的檔案>；由 record_claude.sh 啟動。
"""
import json
import socketserver
import sys
import threading
from http.server import BaseHTTPRequestHandler

LOG = sys.argv[1]
PORT_FILE = sys.argv[2]
LOCK = threading.Lock()
STATE = {"n": 0}


def tool_names(req):
    out = {}
    for tool in req.get("tools") or []:
        if isinstance(tool, dict) and isinstance(tool.get("name"), str):
            props = (tool.get("input_schema") or {}).get("properties") or {}
            out[tool["name"]] = sorted(props.keys())
    return out


def msg_history_summary(req):
    """擷取本輪已呼叫過的工具名稱與最後一則純文字使用者訊息。"""
    called = []
    last_user_text = ""
    user_turns = 0
    for msg in req.get("messages") or []:
        role = msg.get("role")
        content = msg.get("content")
        if role == "assistant" and isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "tool_use":
                    called.append(block.get("name", ""))
        elif role == "user":
            if isinstance(content, str):
                user_turns += 1
                last_user_text = content
            elif isinstance(content, list):
                has_tool_result = any(
                    isinstance(b, dict) and b.get("type") == "tool_result" for b in content
                )
                if not has_tool_result:
                    user_turns += 1
                    texts = [
                        b.get("text", "")
                        for b in content
                        if isinstance(b, dict) and b.get("type") == "text"
                    ]
                    if texts:
                        last_user_text = "\n".join(texts)
    return called, last_user_text, user_turns


def sse_response(handler, msg_id, model, blocks, stop_reason, input_tokens=120, output_tokens=24):
    events = [
        (
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": msg_id,
                    "type": "message",
                    "role": "assistant",
                    "content": [],
                    "model": model,
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": {
                        "input_tokens": input_tokens,
                        "cache_creation_input_tokens": 0,
                        "cache_read_input_tokens": 0,
                        "output_tokens": 1,
                    },
                },
            },
        )
    ]
    for idx, block in enumerate(blocks):
        kind = block["type"]
        if kind == "thinking":
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": idx,
                        "content_block": {"type": "thinking", "thinking": ""},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": idx,
                        "delta": {"type": "thinking_delta", "thinking": block["thinking"]},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": idx,
                        "delta": {"type": "signature_delta", "signature": "sig_demo_01"},
                    },
                )
            )
            events.append(("content_block_stop", {"type": "content_block_stop", "index": idx}))
        elif kind == "text":
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": idx,
                        "content_block": {"type": "text", "text": ""},
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": idx,
                        "delta": {"type": "text_delta", "text": block["text"]},
                    },
                )
            )
            events.append(("content_block_stop", {"type": "content_block_stop", "index": idx}))
        elif kind == "tool_use":
            events.append(
                (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": idx,
                        "content_block": {
                            "type": "tool_use",
                            "id": block["id"],
                            "name": block["name"],
                            "input": {},
                        },
                    },
                )
            )
            events.append(
                (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": idx,
                        "delta": {
                            "type": "input_json_delta",
                            "partial_json": json.dumps(block["input"], ensure_ascii=False),
                        },
                    },
                )
            )
            events.append(("content_block_stop", {"type": "content_block_stop", "index": idx}))
    events.append(
        (
            "message_delta",
            {
                "type": "message_delta",
                "delta": {"stop_reason": stop_reason, "stop_sequence": None},
                "usage": {"output_tokens": output_tokens},
            },
        )
    )
    events.append(("message_stop", {"type": "message_stop"}))

    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Cache-Control", "no-cache")
    handler.end_headers()
    for ev_name, payload in events:
        handler.wfile.write(
            f"event: {ev_name}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8")
        )
        handler.wfile.flush()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def do_GET(self):
        body = b"{}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            req = json.loads(raw.decode("utf-8", "ignore") or "{}")
        except Exception:  # noqa: BLE001
            req = {}

        if "/count_tokens" in self.path:
            resp = b'{"input_tokens": 42}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return

        if "/v1/messages" not in self.path:
            resp = b"{}"
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return

        with LOCK:
            STATE["n"] += 1
            n = STATE["n"]

        model = req.get("model") or "claude-sonnet-4-6"
        tools = tool_names(req)
        called, last_user, user_turns = msg_history_summary(req)
        agent_tool = "Agent" if "Agent" in tools else ("Task" if "Task" in tools else None)
        is_subagent = (
            "PROBE_SUBAGENT_TASK" in last_user
            or (agent_tool is None and len(tools) > 0)
        )
        is_helper_call = len(tools) == 0

        if is_helper_call:
            # 標題生成／內部輔助請求（不帶工具宣告）。
            kind = "helper"
            blocks = [{"type": "text", "text": "Demo check session"}]
            stop_reason = "end_turn"
        elif is_subagent:
            kind = "subagent-reply"
            blocks = [
                {"type": "thinking", "thinking": "Inspecting subagent request."},
                {"type": "text", "text": "Subagent check OK."},
            ]
            stop_reason = "end_turn"
        elif "RESUME_ROUND_CHECK" in last_user:
            if "Read" not in called and "Read" in tools:
                kind = "resume-read"
                blocks = [
                    {
                        "type": "tool_use",
                        "id": f"toolu_read_{n}",
                        "name": "Read",
                        "input": {"file_path": "README.md"},
                    }
                ]
                stop_reason = "tool_use"
            else:
                kind = "resume-reply"
                blocks = [
                    {"type": "thinking", "thinking": "Summarizing resumed turn."},
                    {"type": "text", "text": "Resume check complete."},
                ]
                stop_reason = "end_turn"
        elif "<task-notification>" in last_user:
            kind = "main-subagent-ack"
            blocks = [
                {"type": "thinking", "thinking": "Subagent finished cleanly."},
                {"type": "text", "text": "Subagent finished and reported OK."},
            ]
            stop_reason = "end_turn"
        else:
            # 主對話第 1 輪：Bash → Edit → Agent/Task → 最終回覆。
            if "Bash" not in called and "Bash" in tools:
                kind = "main-bash"
                blocks = [
                    {"type": "thinking", "thinking": "Run a shell command first."},
                    {
                        "type": "tool_use",
                        "id": f"toolu_bash_{n}",
                        "name": "Bash",
                        "input": {"command": "echo hello-21347", "description": "Print marker"},
                    },
                ]
                stop_reason = "tool_use"
            elif "Edit" not in called and "Edit" in tools:
                kind = "main-edit"
                blocks = [
                    {
                        "type": "tool_use",
                        "id": f"toolu_edit_{n}",
                        "name": "Edit",
                        "input": {
                            "file_path": "README.md",
                            "old_string": "demo-line-1",
                            "new_string": "demo-line-updated",
                        },
                    }
                ]
                stop_reason = "tool_use"
            elif agent_tool and agent_tool not in called:
                kind = f"main-{agent_tool.lower()}"
                props = tools[agent_tool]
                agent_input = {
                    "description": "Subagent check",
                    "prompt": "PROBE_SUBAGENT_TASK: reply with Subagent check OK.",
                }
                if "subagent_type" in props:
                    agent_input["subagent_type"] = "general-purpose"
                blocks = [
                    {
                        "type": "tool_use",
                        "id": f"toolu_agent_{n}",
                        "name": agent_tool,
                        "input": agent_input,
                    }
                ]
                stop_reason = "tool_use"
            else:
                kind = "main-reply"
                blocks = [
                    {"type": "thinking", "thinking": "All steps succeeded."},
                    {"type": "text", "text": "Completed command, edit, and subagent checks."},
                ]
                stop_reason = "end_turn"

        with open(LOG, "a", encoding="utf-8") as log:
            log.write(
                json.dumps(
                    {
                        "n": n,
                        "path": self.path,
                        "kind": kind,
                        "model": model,
                        "tools": sorted(tools.keys()),
                        "called": called,
                        "user_turns": user_turns,
                    },
                    ensure_ascii=False,
                )
                + "\n"
            )

        if req.get("stream") is False:
            payload = {
                "id": f"msg_demo_{n:02d}",
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": blocks,
                "stop_reason": stop_reason,
                "stop_sequence": None,
                "usage": {"input_tokens": 100, "output_tokens": 20},
            }
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            sse_response(self, f"msg_demo_{n:02d}", model, blocks, stop_reason)


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


server = Server(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w", encoding="utf-8") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
