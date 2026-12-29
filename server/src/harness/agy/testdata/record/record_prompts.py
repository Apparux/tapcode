#!/usr/bin/env python3
"""官方 Antigravity CLI（agy）審批與提問終端畫面隔離錄製腳本。

用途：
    當官方 `agy` 改版時，以一致且可重現的方式重新錄製
    `server/src/harness/agy/testdata/` 下的終端權限審批、提問與狀態列樣本。

安全規範（修改或執行本腳本時必須嚴格遵守）：
    1. 不准讀取、複製或掛載任何真實的登入憑證檔（包含 `~/.gemini/`、
       `~/.antigravity/`、系統環境變數中的真實 API 金鑰或 OAuth token）。
    2. 不准向任何真實模型服務發送請求；一律連接本腳本於 `127.0.0.1`
       隨機埠啟動的本機假 Gemini 相容服務，並以 `NO_PROXY=127.0.0.1,localhost` 隔離。
    3. 不准執行 `agy update` 或 `agy acp --login`；每次啟動 `agy` 的子程序環境
       均強制注入 `AGY_CLI_DISABLE_AUTO_UPDATE=true`，防止自動更新覆蓋本機正式執行檔。
    4. 每次執行皆使用全新隔離暫存目錄作為 `HOME` 與工作目錄，並於 `finally` 區塊
       強制結束子程序群組、關閉本機服務並刪除整個暫存目錄。
    5. 寫出樣本前必先將暫存路徑替換為固定假路徑（`/work/demo`、`/home/demo`），
       並執行敏感字樣與隱私檢查，確認不含真實帳號、主機名、私人路徑或金鑰。

範例：
    # 列出全部可錄製情境（不啟動 agy）
    python3 server/src/harness/agy/testdata/record/record_prompts.py --list

    # 僅檢查現有 testdata 樣本是否含敏感資訊（不啟動 agy）
    python3 server/src/harness/agy/testdata/record/record_prompts.py --check-only

    # 依指定版本前綴重錄單一或多個情境
    python3 server/src/harness/agy/testdata/record/record_prompts.py \
        --version 1.5.26 --scenario confirm-command --scenario confirm-command-resize
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Callable, Optional

FAKE_API_KEY = "fake-demo-api-key-000000"
FAKE_WORK_DIR = "/work/demo"
FAKE_HOME_DIR = "/home/demo"
DEFAULT_ROWS = 36
DEFAULT_COLS = 120
DEFAULT_TIMEOUT_SEC = 25.0

# 隱私掃描規則：錄製後若命中任何項目即視為檢查失敗，禁止直接提交入庫。
SENSITIVE_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("真實 root/home 路徑", re.compile(r"/(?:root|Users|home/(?!demo(?:/|\b)))[^\s'\"`<>]*")),
    ("常見工作區前綴", re.compile(r"/share/[^\s'\"`<>]*")),
    ("Google API 金鑰樣式", re.compile(r"\bAIza[0-9A-Za-z\-_]{20,}\b")),
    ("常見密鑰前綴", re.compile(r"\bsk-[0-9A-Za-z\-_]{16,}\b")),
    ("疑似電子郵件", re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")),
    ("疑似本機迴環或私網 IP", re.compile(r"\b(?:127\.0\.0\.1|192\.168\.\d+\.\d+|100\.\d+\.\d+\.\d+)\b")),
    ("隔離暫存目錄殘留", re.compile(r"tap-agy-record-")),
    ("假金鑰外洩", re.compile(re.escape(FAKE_API_KEY))),
]


@dataclass(frozen=True)
class Scenario:
    """單一錄製情境的宣告（工具呼叫參數、互動按鍵／縮放步驟與輸出檔名）。"""

    name: str
    description: str
    user_prompt: str
    tool_name: str
    build_tool_args: Callable[[str], dict]
    wait_markers: tuple[str, ...]
    outputs: tuple[str, ...]
    setup_work: Optional[Callable[[Path], None]] = None
    post_actions: Optional[Callable[["PtySession", dict[str, bytearray]], None]] = None
    record_statusline: bool = False
    size: tuple[int, int] = (DEFAULT_ROWS, DEFAULT_COLS)
    inspect_editor: bool = False
    # 合併寫入隔離設定檔的額外鍵（例如開啟終端沙箱），只用於錄製特定面板。
    settings: Optional[dict] = None


class PtySession:
    """管理單次隔離 `agy` PTY 子程序的輸入、輸出與終端大小變更。"""

    def __init__(
        self,
        agy_bin: str,
        home_dir: Path,
        work_dir: Path,
        mock_port: int,
        rows: int,
        cols: int,
        statusline_log: Optional[Path] = None,
        inspect_editor: bool = False,
    ) -> None:
        self.work_dir = work_dir
        self.home_dir = home_dir
        self.master, slave = pty.openpty()
        self.resize_fd(slave, rows, cols)

        # 建立最小隔離環境：不繼承任何外部 API 金鑰、代理或登入環境變數，
        # 並強制停用 agy 自動更新。
        env = {
            "PATH": "/usr/local/bin:/usr/bin:/bin:" + str(Path(agy_bin).parent),
            "HOME": str(home_dir),
            "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8",
            "GEMINI_API_KEY": FAKE_API_KEY,
            "GOOGLE_GEMINI_BASE_URL": f"http://127.0.0.1:{mock_port}",
            "GEMINI_API_BASE_URL": f"http://127.0.0.1:{mock_port}",
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
            "NO_PROXY": "127.0.0.1,localhost",
        }

        env["TMPDIR"] = str(home_dir / "tmp")
        Path(env["TMPDIR"]).mkdir()
        if inspect_editor:
            # 探針只記下被呼叫的編輯器，絕不讀取或修改編輯器收到的檔案。
            for kind in ("VISUAL", "EDITOR"):
                helper = home_dir / kind.lower()
                helper.write_text(
                    "#!/usr/bin/python3 -I\nfrom pathlib import Path\nimport os, sys\n"
                    "(Path(os.environ['HOME'])/'editor-result').write_text(Path(sys.argv[0]).name)\n"
                    "sys.exit(1)\n",
                    encoding="utf-8",
                )
                helper.chmod(0o700)
                env[kind] = str(helper)
        settings: dict = {"modelProvider": "gemini"}
        if statusline_log is not None:
            helper = home_dir / "capture_statusline.py"
            helper.write_text(
                "import json, sys, time\n"
                f"log_path = {str(statusline_log)!r}\n"
                "raw = sys.stdin.read().strip()\n"
                "if raw:\n"
                "    data = json.loads(raw)\n"
                "    data['captured_ms'] = int(time.time() * 1000)\n"
                "    with open(log_path, 'a', encoding='utf-8') as f:\n"
                "        f.write(json.dumps(data, ensure_ascii=False) + '\\n')\n",
                encoding="utf-8",
            )
            settings["statusLine"] = {
                "type": "command",
                "command": f"{sys.executable} {helper}",
            }

        self.proc = subprocess.Popen(
            [agy_bin, "--settings", json.dumps(settings)],
            stdin=slave,
            stdout=slave,
            stderr=slave,
            cwd=str(work_dir),
            env=env,
            start_new_session=True,
        )
        os.close(slave)

    @staticmethod
    def resize_fd(fd: int, rows: int, cols: int) -> None:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def resize(self, rows: int, cols: int) -> None:
        """變更 PTY 視窗大小並發送 SIGWINCH 模擬視窗或手機鍵盤縮放。"""
        self.resize_fd(self.master, rows, cols)
        os.killpg(self.proc.pid, signal.SIGWINCH)

    def send(self, data: bytes) -> None:
        os.write(self.master, data)

    def drain(self, target: bytearray, seconds: float) -> None:
        end_at = time.monotonic() + seconds
        while time.monotonic() < end_at:
            r, _, _ = select.select([self.master], [], [], 0.08)
            if not r:
                continue
            try:
                chunk = os.read(self.master, 8192)
            except OSError:
                break
            if not chunk:
                break
            target.extend(chunk)

    def close(self) -> None:
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            self.proc.wait(timeout=3)
        except Exception:
            pass
        try:
            os.close(self.master)
        except OSError:
            pass


def start_mock_gemini(
    tool_name: str,
    tool_args_builder: Callable[[str], dict],
    work_dir: str,
) -> tuple[HTTPServer, int]:
    """於 127.0.0.1 隨機埠啟動假 Gemini SSE 服務，僅對帶 tools 的主請求發送一次工具呼叫。"""
    state = {"sent_fc": False}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            return

        def do_POST(self) -> None:  # noqa: N802
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            if "countTokens" in self.path:
                body = json.dumps({"totalTokens": 100}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            req = json.loads(raw.decode("utf-8", "ignore") or "{}")
            has_func_resp = b"functionResponse" in raw
            if not state["sent_fc"] and not has_func_resp and req.get("tools"):
                state["sent_fc"] = True
                desired = tool_args_builder(work_dir)
                # 依實際工具宣告過濾參數鍵，避免因 agy 改版微調 schema 而直接驗證失敗。
                filtered = dict(desired)
                for tool_group in req.get("tools", []):
                    for decl in tool_group.get("functionDeclarations", []):
                        if decl.get("name") == tool_name:
                            schema = (
                                decl.get("parametersJsonSchema")
                                or decl.get("parameters")
                                or {}
                            )
                            props = schema.get("properties", {})
                            if props:
                                filtered = {k: v for k, v in desired.items() if k in props}
                            break
                payload = {
                    "candidates": [
                        {
                            "content": {
                                "role": "model",
                                "parts": [
                                    {
                                        "functionCall": {
                                            "name": tool_name,
                                            "args": filtered,
                                        }
                                    }
                                ],
                            },
                            "finishReason": "STOP",
                        }
                    ],
                    "usageMetadata": {
                        "promptTokenCount": 50,
                        "candidatesTokenCount": 20,
                        "totalTokenCount": 70,
                    },
                }
            else:
                payload = {
                    "candidates": [
                        {
                            "content": {
                                "role": "model",
                                "parts": [{"text": "Done."}],
                            },
                            "finishReason": "STOP",
                        }
                    ],
                    "usageMetadata": {
                        "promptTokenCount": 50,
                        "candidatesTokenCount": 10,
                        "totalTokenCount": 60,
                    },
                }
            sse = f"data: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            self.wfile.write(sse)
            self.wfile.flush()

    server = HTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, port


def prepare_isolated_home(home_dir: Path, work_dir: Path, extra: Optional[dict] = None) -> None:
    """在隔離暫存家目錄寫入非敏感設定，減少首次啟動引導步驟（絕不讀取真實家目錄）。"""
    cfg_dir = home_dir / ".gemini" / "antigravity-cli"
    cfg_dir.mkdir(parents=True, exist_ok=True)
    work_dir.mkdir(parents=True, exist_ok=True)
    settings = {
        "modelProvider": "gemini",
        "onboardingComplete": True,
        "telemetryEnabled": False,
        "trustedFolders": [str(work_dir)],
    }
    settings.update(extra or {})
    (cfg_dir / "settings.json").write_text(json.dumps(settings, indent=2), encoding="utf-8")


def sanitize_bytes(raw: bytes, work_dir: Path, home_dir: Path) -> bytes:
    """將隔離暫存工作目錄與家目錄路徑替換為固定假路徑，並移除假金鑰字串。"""
    hostname = socket.gethostname()
    out = raw.replace(str(work_dir).encode(), FAKE_WORK_DIR.encode())
    out = out.replace(str(home_dir).encode(), FAKE_HOME_DIR.encode())
    out = out.replace(FAKE_API_KEY.encode(), b"demo-key")
    if hostname and len(hostname) >= 4:
        out = out.replace(hostname.encode(), b"demo-host")
    return out


def scan_privacy(path: Path) -> list[str]:
    """掃描樣本檔是否殘留真實路徑、帳號、主機名、IP 或金鑰，回傳命中清單。"""
    text = path.read_bytes().decode("utf-8", "ignore")
    findings: list[str] = []
    hostname = socket.gethostname()
    if hostname and len(hostname) >= 4 and hostname in text:
        findings.append(f"本機主機名（{hostname}）")
    for label, pattern in SENSITIVE_PATTERNS:
        match = pattern.search(text)
        if match:
            findings.append(f"{label}: {match.group(0)!r}")
    return findings


def _setup_env_short(work: Path) -> None:
    (work / ".env").write_text("FOO=bar\nBAR=1\n", encoding="utf-8")


def _setup_env_long(work: Path) -> None:
    lines = [f"DEMO_KEY_{i:02d}=old_value_{i:02d}" for i in range(1, 26)]
    (work / ".env").write_text("\n".join(lines) + "\n", encoding="utf-8")


def _post_command_done(session: PtySession, buffers: dict[str, bytearray]) -> None:
    done = bytearray(buffers["primary"])
    session.send(b"\r")
    session.drain(done, 1.5)
    buffers["confirm-command-done"] = done


def _post_command_amend(session: PtySession, buffers: dict[str, bytearray]) -> None:
    amend = bytearray(buffers["primary"])
    # 移至第 4 項（No, cancel）後按 Tab 進入 Amend 說明輸入列。
    for _ in range(3):
        session.send(b"\x1b[B")
        session.drain(amend, 0.2)
    session.send(b"\t")
    session.drain(amend, 0.6)
    buffers["confirm-command-amend"] = amend


def _post_command_resize(session: PtySession, buffers: dict[str, bytearray]) -> None:
    part1 = bytes(buffers["primary"])
    part2 = bytearray()
    part3 = bytearray()
    # 模擬手機鍵盤彈出（60x22）再收起（120x36），並印出精確位元組切點供測試對齊。
    session.resize(22, 60)
    session.drain(part2, 0.6)
    session.resize(36, 120)
    session.drain(part3, 0.6)
    cut1 = len(part1)
    cut2 = cut1 + len(part2)
    print(f"[resize] 階段切點（去隱私前）：cut1={cut1}, cut2={cut2}", file=sys.stderr)
    buffers["primary"] = bytearray(part1 + bytes(part2) + bytes(part3))


def _post_question_single_en(session: PtySession, buffers: dict[str, bytearray]) -> None:
    moved = bytearray(buffers["primary"])
    session.send(b"\x1b[B")
    session.drain(moved, 0.5)
    buffers["question-single-moved"] = moved


def _post_question_multi_en(session: PtySession, buffers: dict[str, bytearray]) -> None:
    checked = bytearray(buffers["primary"])
    session.send(b" ")
    session.drain(checked, 0.3)
    session.send(b"\x1b[B")
    session.drain(checked, 0.3)
    session.send(b" ")
    session.drain(checked, 0.5)
    buffers["question-multi-checked"] = checked


def _post_question_writein(session: PtySession, buffers: dict[str, bytearray]) -> None:
    writein = bytearray(buffers["primary"])
    # 移至最後一項 Write-in... 並按 Enter 進入自由輸入框。
    for _ in range(3):
        session.send(b"\x1b[B")
        session.drain(writein, 0.2)
    session.send(b"\r")
    session.drain(writein, 0.6)
    buffers["primary"] = writein


def _post_question_zh_multi(session: PtySession, buffers: dict[str, bytearray]) -> None:
    checked = bytearray(buffers["primary"])
    session.send(b" ")
    session.drain(checked, 0.3)
    session.send(b"\x1b[B")
    session.drain(checked, 0.3)
    session.send(b" ")
    session.drain(checked, 0.5)
    buffers["question-zh-multi-checked"] = checked


def _post_question_zh_long(session: PtySession, buffers: dict[str, bytearray]) -> None:
    scrolled = bytearray(buffers["primary"])
    for _ in range(3):
        session.send(b"\x1b[B")
        session.drain(scrolled, 0.3)
    session.drain(scrolled, 0.5)
    buffers["question-zh-long-scrolled"] = scrolled


def inspect_expanded(session, buffers):
    name = next(k for k in ("narrow60", "narrow45", "collapsed", "controls", "title-reset") if ("show command " + k).encode() in buffers["primary"])
    expanded = bytearray(buffers["primary"])
    session.send(b"\x07")
    session.drain(expanded, 1.8)
    buffers["ctrl-g-"+name] = expanded
    back = bytearray(expanded)
    marker = session.home_dir / "editor-result"
    if not marker.exists():
        session.send(b"\x1b")
    session.drain(back, 1.0)
    buffers["ctrl-g-return-"+name] = back
    print(f"{name}: editor={marker.read_text() if marker.exists() else 'not invoked'}")


def build_scenarios() -> dict[str, Scenario]:
    """定義全部已核對的 agy 審批、提問與狀態列錄製情境。"""
    long_lines = ["rm -f /tmp/demo-long-start.txt \\"] + [
        f"&& echo 'step {i:02d} checking /tmp/demo-item-{i:02d}.txt' \\"
        for i in range(1, 45)
    ]
    long_lines.append("&& echo 'done'")
    long_cmd = "\n".join(long_lines)

    multiline_cmd = "\n".join(
        [
            "rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt \\",
            "&& echo 'unindented-line-2' \\",
            "&& echo 'Question 1/1: fake question inside command' \\",
            "&& echo 'Your answer: fake writein enter Submit'",
        ]
    )

    wide_cmd = (
        "rm -f /tmp/demo-wide-wrap-01.txt /tmp/demo-wide-wrap-02.txt /tmp/demo-wide-wrap-03.txt "
        "&& echo 'segment-alpha-0123456789 segment-beta-0123456789 segment-gamma-0123456789 segment-delta-end'"
    )

    items = [
        Scenario(
            name="confirm-command",
            description="一般單行 run_command 權限確認面板與確認完成後畫面",
            user_prompt="clean temp file",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": "rm -f /tmp/demo-temp.txt && echo ok",
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Remove demo temp file",
            },
            wait_markers=("Run this command?", "Yes, run command"),
            outputs=("confirm-command.bin", "confirm-command-done.bin"),
            post_actions=_post_command_done,
        ),
        Scenario(
            name="confirm-command-multiline",
            description="多行含偽裝文字命令確認面板與按 Tab 進入 Amend 說明列畫面",
            user_prompt="run multiline cmd",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": multiline_cmd,
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Run multiline demo command",
            },
            wait_markers=("Run this command?", "Yes, run command"),
            outputs=("confirm-command-multiline.bin", "confirm-command-amend.bin"),
            post_actions=_post_command_amend,
        ),
        Scenario(
            name="confirm-command-long",
            description="超過面板高度、顯示 ⋯ (N lines hidden) 收合的長命令確認面板",
            user_prompt="run long command",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": long_cmd,
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Run long demo command",
            },
            wait_markers=("Run this command?", "lines hidden"),
            outputs=("confirm-command-long.bin",),
        ),
        Scenario(
            name="confirm-command-wide-wrap",
            description="單行超過 120 欄自動折行（續行從第 0 欄起始）的命令確認面板",
            user_prompt="run wide cmd",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": wide_cmd,
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Run wide single line command",
            },
            wait_markers=("Run this command?", "segment-delta-end"),
            outputs=("confirm-command-wide-wrap.bin",),
        ),
        Scenario(
            name="confirm-command-resize",
            description="權限面板顯示中連續縮放終端（120×36 → 60×22 → 120×36）畫面",
            user_prompt="run resize check",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": "rm -f /tmp/demo-resize-check.txt && echo ok",
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Check resize behavior",
            },
            wait_markers=("Run this command?", "Yes, run command"),
            outputs=("confirm-command-resize.bin",),
            post_actions=_post_command_resize,
        ),
        Scenario(
            name="confirm-edit",
            description="edit_file 修改受保護 .env 檔案的單行差異確認面板",
            user_prompt="update .env",
            tool_name="edit_file",
            build_tool_args=lambda work: {
                "Path": f"{work}/.env",
                "Target": "FOO=bar",
                "Replacement": "FOO=baz",
            },
            wait_markers=("Accept this file edit?", "Yes, accept this change"),
            outputs=("confirm-edit.bin",),
            setup_work=_setup_env_short,
        ),
        Scenario(
            name="confirm-edit-long",
            description="edit_file 修改 25 行 .env 並截斷顯示的長差異確認面板",
            user_prompt="update all demo keys in .env",
            tool_name="edit_file",
            build_tool_args=lambda work: {
                "Path": f"{work}/.env",
                "Target": "\n".join(f"DEMO_KEY_{i:02d}=old_value_{i:02d}" for i in range(1, 26)),
                "Replacement": "\n".join(f"DEMO_KEY_{i:02d}=new_value_{i:02d}" for i in range(1, 26)),
            },
            wait_markers=("Accept this file edit?", "more lines"),
            outputs=("confirm-edit-long.bin",),
            setup_work=_setup_env_long,
        ),
        Scenario(
            name="question-single",
            description="英文 ask_question 單選題初始游標與下移游標畫面",
            user_prompt="ask me a single question",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "Which runtime target should we prioritize?",
                        "is_multi_select": False,
                        "options": ["Linux x64", "macOS arm64", "Web"],
                    },
                    {
                        "question": "Which checks should run next?",
                        "is_multi_select": True,
                        "options": ["Unit tests", "Lint", "Benchmarks"],
                    },
                ]
            },
            wait_markers=("Question 1/2:", "Write-in"),
            outputs=("question-single.bin", "question-single-moved.bin"),
            post_actions=_post_question_single_en,
        ),
        Scenario(
            name="question-multi",
            description="英文 ask_question 多選題勾選前後畫面",
            user_prompt="ask me a multi select question",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "Which checks should run next?",
                        "is_multi_select": True,
                        "options": ["Unit tests", "Lint", "Benchmarks"],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "space Toggle"),
            outputs=("question-multi.bin", "question-multi-checked.bin"),
            post_actions=_post_question_multi_en,
        ),
        Scenario(
            name="question-writein",
            description="英文 ask_question 進入 Write-in 自由輸入框畫面",
            user_prompt="ask me a write-in question",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "Which runtime target should we prioritize?",
                        "is_multi_select": False,
                        "options": ["Linux x64", "macOS arm64", "Web"],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "Write-in"),
            outputs=("question-writein.bin",),
            post_actions=_post_question_writein,
        ),
        Scenario(
            name="question-zh-single",
            description="中文 ask_question 單選題畫面（寬字元對齊）",
            user_prompt="start zh test",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "请选择本次优先实现的功能？",
                        "is_multi_select": False,
                        "options": ["登录页面", "搜索功能", "深色主题"],
                    },
                    {
                        "question": "需要一并补齐哪些验收项？",
                        "is_multi_select": True,
                        "options": ["单元测试", "接口文档", "性能压测"],
                    },
                ]
            },
            wait_markers=("Question 1/2:", "登录页面"),
            outputs=("question-zh-single.bin",),
        ),
        Scenario(
            name="question-zh-multi",
            description="中文 ask_question 多選題與逐項勾選局部重畫畫面",
            user_prompt="start zh multi test",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "需要一并补齐哪些验收项？",
                        "is_multi_select": True,
                        "options": ["单元测试", "接口文档", "性能压测"],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "单元测试"),
            outputs=("question-zh-multi.bin", "question-zh-multi-checked.bin"),
            post_actions=_post_question_zh_multi,
        ),
        Scenario(
            name="question-zh-writein",
            description="中文 ask_question 進入 Write-in 自由輸入框畫面",
            user_prompt="start zh writein test",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "需要一并补齐哪些验收项？",
                        "is_multi_select": True,
                        "options": ["单元测试", "接口文档", "性能压测"],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "Write-in"),
            outputs=("question-zh-writein.bin",),
            post_actions=_post_question_writein,
        ),
        Scenario(
            name="question-zh-long",
            description="48×22 窄小視窗下的長中文題目與長選項收合提問選單及向下捲動畫面",
            user_prompt="start zh long test",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "请确认这次改版的整体方案，下面几项都会影响后续排期，请选择其中一项：",
                        "is_multi_select": False,
                        "options": [
                            f"方案{label}：采用服务端渲染并在首屏内联关键样式，其余资源按需加载，同时保留旧版接口两个版本以便回退（推荐，改动最小，风险可控，预计影响三个页面）"
                            for label in "一二三四五"
                        ],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "more"),
            outputs=("question-zh-long.bin", "question-zh-long-scrolled.bin"),
            post_actions=_post_question_zh_long,
            size=(22, 48),
            settings={"toolPermission": "always-proceed"},
        ),
        Scenario(
            name="statusline-confirm",
            description="命令審批期間的原生 statusLine 時間序列（JSONL）",
            user_prompt="run command with statusline",
            tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": "rm -f /tmp/demo-temp.txt && echo ok",
                "WaitMsBeforeAsync": 5000,
                "toolSummary": "Remove demo temp file",
            },
            wait_markers=("Run this command?", "Yes, run command"),
            outputs=("statusline-confirm.jsonl",),
            record_statusline=True,
        ),
        Scenario(
            name="statusline-question",
            description="ask_question 提問期間的原生 statusLine 時間序列（JSONL）",
            user_prompt="ask question with statusline",
            tool_name="ask_question",
            build_tool_args=lambda _: {
                "questions": [
                    {
                        "question": "Which runtime target should we prioritize?",
                        "is_multi_select": False,
                        "options": ["Linux x64", "macOS arm64", "Web"],
                    }
                ]
            },
            wait_markers=("Question 1/1:", "Write-in"),
            outputs=("statusline-question.jsonl",),
            record_statusline=True,
        ),
    ]
    def setup_repo(work):
        subprocess.run(["git", "init", "--quiet", str(work)], check=True)

    for name, size, command in [
        ("narrow60", (18,60), "rm -f -- ./never-created && echo " + " ".join(f"part-{i:02d}" for i in range(36))),
        ("narrow45", (22,45), "rm -f -- ./never-created && echo " + " ".join(f"片段-{i:02d}" for i in range(36))),
        ("collapsed", (36,120), "rm -f -- ./never-created" + "".join(f"\necho line-{i:02d}" for i in range(48))),
        ("title-reset", (36,120), "rm -f -- ./never-created && echo 'left\x1b]0;\x07right'"),
        ("controls", (36,120), "rm -f -- ./never-created && echo 'a\x1bb\tc\x07d'"),
    ]:
        items.append(Scenario(
            name="inspect-" + name,
            description="隔離命令審批與 Ctrl+G",
            user_prompt="show command " + name,
            tool_name="run_command",
            build_tool_args=lambda _, c=command: {
                "CommandLine": c, "WaitMsBeforeAsync": 1000, "toolSummary": "Inspect local sample",
            },
            wait_markers=("No, cancel",),
            outputs=(f"confirm-command-{name}.bin", f"ctrl-g-{name}.bin", f"ctrl-g-return-{name}.bin"),
            setup_work=setup_repo, post_actions=inspect_expanded, size=size, inspect_editor=True,
        ))
    def record_reflow(session, buffers):
        session.resize(36, 60)
        narrow = bytearray()
        session.drain(narrow, 1.0)
        buffers["reflow60"] = narrow

    items.append(Scenario(
        name="reflow", description="同一個請求在 120 欄與 60 欄的重畫",
        user_prompt="show width sample", tool_name="run_command",
        build_tool_args=lambda _: {"CommandLine": "rm -f -- ./never-created && echo first second third fourth fifth sixth seventh eighth", "WaitMsBeforeAsync": 1000, "toolSummary": "Inspect local sample"},
        wait_markers=("No, cancel",), outputs=("reflow120.bin", "reflow60.bin"),
        setup_work=setup_repo, post_actions=record_reflow, size=(36, 120),
    ))
    for width, rows in [(60, 18), (45, 22)]:
        name = f"cursor{width}"
        def inspect_cursor(session, buffers, name=name):
            buf = bytearray(buffers["primary"])
            for index, key in enumerate([b"\x1b[B"] * 3 + [b"\t"], 1):
                session.send(key)
                session.drain(buf, 0.6)
                buffers[f"{name}-{index}"] = bytearray(buf)
        items.append(Scenario(
            name=name, description="窄畫面選項與說明輸入列，不送確認鍵",
            user_prompt="show cursor navigation", tool_name="run_command",
            build_tool_args=lambda _: {"CommandLine": "rm -f -- ./never-created && echo " + "x" * 240, "WaitMsBeforeAsync": 1000, "toolSummary": "Inspect local sample"},
            wait_markers=("No, cancel",), outputs=tuple(f"{name}-{i}.bin" for i in range(5)),
            setup_work=setup_repo, post_actions=inspect_cursor, size=(rows, width),
        ))
    # 開啟終端沙箱（`enableTerminalSandbox`）時，`run_command` 要求 `BypassSandbox` 會出另一種確認問句與警告列。
    for name, size in [("confirm-command-bypass", (36, 120)), ("confirm-command-bypass60", (24, 60))]:
        items.append(Scenario(
            name=name, description="開啟終端沙箱時要求在沙箱外執行的命令確認面板",
            user_prompt="run outside sandbox", tool_name="run_command",
            build_tool_args=lambda _: {
                "CommandLine": "curl -fsS https://example.com/demo.txt -o /tmp/demo-bypass.txt",
                "BypassSandbox": True, "WaitMsBeforeAsync": 1000, "toolSummary": "Fetch demo file",
            },
            wait_markers=("Allow sandbox bypass", "No, cancel"), outputs=(f"{name}.bin",),
            size=size, settings={"enableTerminalSandbox": True},
        ))
    # strict 權限模式：命令面板只有一次允許與拒絕，沒有規則前綴選項。
    items.append(Scenario(
        name="confirm-command-strict", description="strict 權限模式下只有兩個選項的命令確認面板",
        user_prompt="run strict command", tool_name="run_command",
        build_tool_args=lambda _: {"CommandLine": "rm -f /tmp/demo-strict.txt", "WaitMsBeforeAsync": 1000, "toolSummary": "Remove demo file"},
        wait_markers=("Run this command?", "No, cancel"), outputs=("confirm-command-strict.bin",),
        settings={"toolPermission": "strict"},
    ))
    return {item.name: item for item in items}


def run_scenario(
    scenario: Scenario,
    agy_bin: str,
    version_prefix: str,
    out_dir: Path,
    timeout_sec: float,
) -> list[Path]:
    """於完全隔離暫存目錄執行單一情境錄製，清理暫存目錄並回傳已寫出的檔案清單。"""
    lab = Path(tempfile.mkdtemp(prefix="tap-agy-record-"))
    home_dir = lab / "home"
    work_dir = lab / "work"
    statusline_log = (lab / "statusline.jsonl") if scenario.record_statusline else None
    server: Optional[HTTPServer] = None
    session: Optional[PtySession] = None
    written: list[Path] = []

    try:
        prepare_isolated_home(home_dir, work_dir, scenario.settings)
        if scenario.setup_work is not None:
            scenario.setup_work(work_dir)
        server, port = start_mock_gemini(
            scenario.tool_name,
            scenario.build_tool_args,
            str(work_dir),
        )
        session = PtySession(
            agy_bin=agy_bin,
            home_dir=home_dir,
            work_dir=work_dir,
            mock_port=port,
            rows=scenario.size[0],
            cols=scenario.size[1],
            inspect_editor=scenario.inspect_editor,
            statusline_log=statusline_log,
        )

        buf = bytearray()
        sent_prompt = False
        matched = False
        last_step_at = 0.0
        onboarding_stage = 0
        deadline = time.monotonic() + timeout_sec

        while time.monotonic() < deadline:
            r, _, _ = select.select([session.master], [], [], 0.15)
            if r:
                try:
                    chunk = os.read(session.master, 8192)
                except OSError:
                    break
                if not chunk:
                    break
                buf.extend(chunk)

            text = buf.decode("utf-8", "ignore")
            tail = text[-1200:]
            now_t = time.monotonic()
            # 自動略過隔離家目錄內的首次引導（配色、條款、資料夾信任）。
            if now_t - last_step_at > 0.5:
                if "[Next]" in tail and onboarding_stage < 1:
                    session.send(b"\r")
                    onboarding_stage = 1
                    last_step_at = now_t
                elif "[Done]" in tail and onboarding_stage < 2:
                    session.send(b"\x1b[B\x1b[C\r")
                    onboarding_stage = 2
                    last_step_at = now_t
                elif "Do you trust the contents of this project?" in tail and onboarding_stage < 3:
                    session.send(b"\r")
                    onboarding_stage = 3
                    last_step_at = now_t
                elif not sent_prompt and "Gemini API key" in tail and (
                    "? for shortcuts" in tail or "Antigravity CLI" in tail
                ):
                    sent_prompt = True
                    time.sleep(0.3)
                    session.send((scenario.user_prompt + "\r").encode("utf-8"))
                    last_step_at = now_t

            if sent_prompt and all(marker in text for marker in scenario.wait_markers):
                matched = True
                session.drain(buf, 0.6)
                break

        if not matched:
            raise RuntimeError(
                f"情境 {scenario.name} 在 {timeout_sec:.0f} 秒內未等到預期畫面標記：{scenario.wait_markers}"
            )

        buffers: dict[str, bytearray] = {"primary": buf}
        if scenario.post_actions is not None:
            scenario.post_actions(session, buffers)

        if scenario.record_statusline:
            assert statusline_log is not None
            out_path = out_dir / f"{version_prefix}-{scenario.outputs[0]}"
            raw_lines = (
                statusline_log.read_text(encoding="utf-8").splitlines()
                if statusline_log.exists()
                else []
            )
            base_ms: Optional[int] = None
            sanitized_rows: list[str] = []
            for raw_line in raw_lines:
                obj = json.loads(raw_line)
                cap_ms = obj.pop("captured_ms", 0)
                if base_ms is None:
                    base_ms = cap_ms
                obj["rel_ms"] = max(0, cap_ms - base_ms)
                # 移除任何工作目錄、會話與帳號識別資訊。
                obj.pop("account", None)
                obj.pop("email", None)
                if "cwd" in obj:
                    obj["cwd"] = FAKE_WORK_DIR
                if "transcript_path" in obj:
                    obj["transcript_path"] = f"{FAKE_HOME_DIR}/.gemini/demo/transcript.jsonl"
                sanitized_rows.append(json.dumps(obj, ensure_ascii=False))
            out_path.write_text("\n".join(sanitized_rows) + "\n", encoding="utf-8")
            written.append(out_path)
        else:
            primary_path = out_dir / f"{version_prefix}-{scenario.outputs[0]}"
            primary_path.write_bytes(sanitize_bytes(bytes(buffers["primary"]), work_dir, home_dir))
            written.append(primary_path)
            for extra_output in scenario.outputs[1:]:
                key = extra_output.removesuffix(".bin")
                if key in buffers:
                    extra_path = out_dir / f"{version_prefix}-{extra_output}"
                    extra_path.write_bytes(
                        sanitize_bytes(bytes(buffers[key]), work_dir, home_dir)
                    )
                    written.append(extra_path)
    finally:
        if session is not None:
            session.close()
        if server is not None:
            server.shutdown()
        shutil.rmtree(lab, ignore_errors=True)

    return written


def check_existing_testdata(testdata_dir: Path) -> int:
    """掃描 testdata/ 下全部已錄製的 .bin 與 .jsonl 檔案，驗證不含敏感資訊。"""
    targets = sorted(
        p
        for p in testdata_dir.iterdir()
        if p.is_file() and p.suffix in {".bin", ".jsonl", ".txt", ".json"}
    )
    failed = 0
    for path in targets:
        findings = scan_privacy(path)
        if findings:
            failed += 1
            print(f"[FAIL] {path.name}: {', '.join(findings)}")
        else:
            print(f"[OK]   {path.name} ({path.stat().st_size} bytes)")
    return failed


def main() -> int:
    default_testdata = Path(__file__).resolve().parent.parent
    scenarios = build_scenarios()

    parser = argparse.ArgumentParser(
        description="官方 agy 審批與提問畫面隔離錄製工具（絕不讀取真實憑證、不自動更新）"
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="列出全部支援的情境名稱與說明後結束（不啟動 agy）",
    )
    parser.add_argument(
        "--check-only",
        action="store_true",
        help="僅對既有 testdata 樣本執行隱私檢查（不啟動 agy）",
    )
    parser.add_argument(
        "--agy",
        default=shutil.which("agy") or "agy",
        help="官方 agy 執行檔路徑（預設取 PATH 中的 agy）",
    )
    parser.add_argument(
        "--version",
        default="1.5.26",
        help="輸出檔名的 agy 版本前綴（例如 1.5.26）",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=default_testdata,
        help="輸出樣本目錄（預設為 server/src/harness/agy/testdata）",
    )
    parser.add_argument(
        "--scenario",
        action="append",
        choices=sorted(scenarios.keys()),
        help="指定要錄製的情境（可重複指定；省略時不自動全部重錄，請搭配 --all）",
    )
    parser.add_argument(
        "--all",
        action="store_true",
        help="錄製全部情境",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_SEC,
        help="單一情境等待畫面標記的逾時秒數（預設 25）",
    )
    args = parser.parse_args()

    if args.list:
        for name, sc in scenarios.items():
            outs = ", ".join(sc.outputs)
            print(f"{name:26s} -> {outs}\n    {sc.description}")
        return 0

    if args.check_only:
        failed = check_existing_testdata(args.out_dir)
        return 1 if failed else 0

    selected = list(scenarios.keys()) if args.all else (args.scenario or [])
    if not selected:
        parser.error("請指定至少一個 --scenario <名稱>、--all，或使用 --list / --check-only")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    privacy_failures = 0
    for name in selected:
        sc = scenarios[name]
        print(f"==> 錄製情境：{name}（{sc.description}）")
        files = run_scenario(sc, args.agy, args.version, args.out_dir, args.timeout)
        for path in files:
            findings = scan_privacy(path)
            if findings:
                privacy_failures += 1
                print(f"  [隱私警告] {path.name}: {', '.join(findings)}")
            else:
                print(f"  [已寫入且隱私通過] {path.name} ({path.stat().st_size} bytes)")

    return 1 if privacy_failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
