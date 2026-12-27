#!/usr/bin/env bash
# 发版前安装包审计关卡：检查压缩包（.tar.gz/.tgz/.zip/.ipa/.apk/.dmg）或已解压目录的文件层与内容层合规性。
#
# 用法：
#   scripts/release-audit.sh <安装包或目录>...
#
# 环境变量：
#   RELEASE_AUDIT_EXTRA_DENY  以换行分隔的追加禁止字样（如 runner 用户名、仓库拥有者、开发者邮箱等）
#   RELEASE_AUDIT_ALLOW       以换行分隔的逐项放行规则，每行格式为 "<包内路径>:<规则名>"；
#                             仅放行该路径的该规则（精确路径比对，不支持通配符），放行记录与未命中提示
#                             均输出至 stderr；格式有误或尝试放行错误类规则时以 2 结束。
#                             可放行规则名（以规则文件的 allow_policy 为准）：
#                               内容规则：users_path、win_users_path、home_path、root_path、
#                                         runner_work_path、pub_cache_path、cargo_registry_path、
#                                         tailscale_domain、tailscale_ip、email、
#                                         extra_deny（或 extra_deny:<字样>）及补充规则文件中的规则名
#                               文件规则：forbidden_dir、forbidden_filename、appledouble、
#                                         env_file、forbidden_suffix、markdown、symlink_escape
#                             禁止放行的错误类规则（代表文件未完成扫描，传入即以 2 拒绝）：
#                                         precompressed_error、unreadable、archive_error、png_error
#   RELEASE_AUDIT_RULES       自定义基础规则配置文件路径（默认同目录 release-audit-rules.json）
#   RELEASE_AUDIT_EXTRA_RULES 自定义补充规则配置文件路径（未设且使用默认基础规则时，若同目录存在
#                             release-audit-rules.private.json 则自动合并）
#
# 退出码：
#   0  全部干净，无违规项
#   1  发现至少一项违规（逐行输出 "<安装包>:<包内路径>:<原因>"，末行输出总数）
#   2  参数有误、规则配置或 RELEASE_AUDIT_ALLOW 格式有误、文件不存在、格式不支持、顶层压缩包损坏或缺少解压工具

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "用法：scripts/release-audit.sh <安装包或目录>..." >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "错误：未找到 python3，无法执行发版前审计。" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTRA_RULES_FILE=""
if [[ -n "${RELEASE_AUDIT_RULES:-}" ]]; then
  echo "提示：使用自定义审计规则文件：$RELEASE_AUDIT_RULES" >&2
  RULES_FILE="$RELEASE_AUDIT_RULES"
else
  RULES_FILE="$SCRIPT_DIR/release-audit-rules.json"
  if [[ -f "$SCRIPT_DIR/release-audit-rules.private.json" ]]; then
    EXTRA_RULES_FILE="$SCRIPT_DIR/release-audit-rules.private.json"
  fi
fi

if [[ -n "${RELEASE_AUDIT_EXTRA_RULES:-}" ]]; then
  EXTRA_RULES_FILE="$RELEASE_AUDIT_EXTRA_RULES"
  if [[ ! -f "$EXTRA_RULES_FILE" ]]; then
    echo "错误：未找到补充审计规则文件：$EXTRA_RULES_FILE" >&2
    exit 2
  fi
fi

if [[ ! -f "$RULES_FILE" ]]; then
  echo "错误：未找到审计规则文件：$RULES_FILE" >&2
  exit 2
fi

exec python3 -I -B - "$RULES_FILE" "$EXTRA_RULES_FILE" "$@" <<'PY'
import bz2
import fnmatch
import gzip
import hashlib
import json
import lzma
import os
import posixpath
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(errors="backslashreplace")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(errors="backslashreplace")

CHUNK_SIZE = 4 * 1024 * 1024
OVERLAP_SIZE = 512
BINARY_PROBE_SIZE = 8192
MAX_EXAMPLES_PER_FINDING = 3
MAX_BINARY_EMAIL_HINTS_PER_FILE = 3
MAX_ARCHIVE_DEPTH = 5
MAX_PNG_TEXT_BYTES = 32 * 1024 * 1024

# 以 '@' 為中心提取郵箱兩側，避免大檔全量左端量詞回溯；網域段允許數字開頭（如 163.com/126.com/139.com/189.cn），頂級網域僅英文字母。
EMAIL_LEFT_RE = re.compile(rb"[A-Za-z0-9][A-Za-z0-9._%+-]{0,63}$")
EMAIL_RIGHT_RE = re.compile(rb"^((?:[A-Za-z0-9][A-Za-z0-9-]{0,62}\.)+[A-Za-z]{2,12})(?![A-Za-z0-9.-])")
DART_PRIV_SYM_DOMAIN_RE = re.compile(r"^[0-9]{6,}\.[A-Za-z0-9_]+$")
JS_UNICODE_PREFIX_RE = re.compile(r"^u[0-9a-fA-F]{4}")
UTF16LE_RE = re.compile(rb"(?:[\x20-\x7e]\x00){4,}")
UTF16BE_RE = re.compile(rb"(?:\x00[\x20-\x7e]){4,}")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"

DISALLOWED_ERROR_RULE_IDS = {
    "precompressed_error",
    "unreadable",
    "archive_error",
    "png_error",
}

BUILTIN_ALLOWABLE_RULE_IDS = {
    "forbidden_dir",
    "forbidden_filename",
    "appledouble",
    "env_file",
    "forbidden_suffix",
    "markdown",
    "symlink_escape",
    "email",
    "extra_deny",
}

_PARTIAL_FINDINGS = []
_BROTLI_HELPER = None


def flush_partial_findings():
    if _PARTIAL_FINDINGS:
        for target, rel_path, reason in _PARTIAL_FINDINGS:
            sys.stdout.write(f"{target}:{rel_path}:{reason}\n")
        sys.stdout.write(f"共发现 {len(_PARTIAL_FINDINGS)} 项问题\n")
        sys.stdout.flush()
        _PARTIAL_FINDINGS.clear()


def err_exit(msg):
    flush_partial_findings()
    sys.stderr.write(f"错误：{msg}\n")
    sys.exit(2)


def safe_text(s):
    """將可能含 surrogateescape 的非 UTF-8 檔名轉為可安全輸出的字串。"""
    try:
        s.encode("utf-8")
        return s
    except UnicodeEncodeError:
        return s.encode("utf-8", "surrogateescape").decode("utf-8", "backslashreplace")


def norm_rel(path_str):
    # 先把 Windows 反斜線轉為 '/'，再將非 UTF-8 轉義為 \xNN，避免把 \xe9 誤改成 /xe9。
    p = safe_text(path_str.replace("\\", "/")).strip()
    while p.startswith("./"):
        p = p[2:]
    p = p.lstrip("/")
    if not p:
        return ""
    return p.rstrip("/")


_GLOB_CACHE = {}


def _glob_to_regex(pat):
    cached = _GLOB_CACHE.get(pat)
    if cached is not None:
        return cached
    i = 0
    n = len(pat)
    out = ["^"]
    while i < n:
        c = pat[i]
        if c == "*":
            if i + 1 < n and pat[i + 1] == "*":
                if i + 2 < n and pat[i + 2] == "/":
                    out.append("(?:.*/)?")
                    i += 3
                else:
                    out.append(".*")
                    i += 2
            else:
                out.append("[^/]*")
                i += 1
        elif c == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(c))
            i += 1
    out.append("$")
    rx = re.compile("".join(out))
    _GLOB_CACHE[pat] = rx
    return rx


def path_matches_glob(rel_path, pattern):
    """支援 ** 與單段 * 的相對路徑 glob 比對（相容 Python 3.8+）。"""
    rel = rel_path.replace("\\", "/")
    pat = pattern.replace("\\", "/")
    if "/" in pat or "**" in pat:
        return _glob_to_regex(pat).match(rel) is not None
    return fnmatch.fnmatchcase(rel, pat) or fnmatch.fnmatchcase(posixpath.basename(rel), pat)


def is_license_file(basename, license_globs):
    for g in license_globs:
        if fnmatch.fnmatchcase(basename, g):
            return True
    return False


def make_temp_dir(prefix="release-audit."):
    """依序嘗試 TMPDIR、RUNNER_TEMP、TEMP、TMP、/var/tmp（磁碟，不佔本機記憶體盤）、/tmp 建立暫存目錄。"""
    candidates = []
    for env_key in ("TMPDIR", "RUNNER_TEMP", "TEMP", "TMP"):
        val = os.environ.get(env_key, "").strip()
        if val:
            candidates.append(val)
    candidates.extend(["/var/tmp", "/tmp", tempfile.gettempdir()])
    seen = set()
    last_err = None
    for base in candidates:
        if base in seen or not os.path.isdir(base):
            continue
        seen.add(base)
        try:
            return tempfile.mkdtemp(prefix=prefix, dir=base)
        except OSError as exc:
            last_err = exc
    err_exit(f"无法创建临时解压目录：{last_err}")


def probe_file_head(file_path, size=BINARY_PROBE_SIZE):
    with open(file_path, "rb") as fp:
        return fp.read(size)


def is_binary_head(head, rel_path):
    lower = rel_path.lower()
    if lower.endswith((
        ".wasm", ".so", ".dylib", ".dll", ".exe", ".o", ".a", ".bin", ".node",
        ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".icns", ".car", ".pdf",
        ".ttf", ".otf", ".woff", ".woff2", ".mp3", ".wav", ".ogg",
    )):
        return True
    if not head:
        return False
    if b"\x00" in head:
        return True
    if head.startswith((
        b"\x7fELF", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf",
        b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe",
        b"\x00asm", PNG_MAGIC,
    )):
        return True
    return False


def extract_printable_string(data, start, end):
    """從二進位緩衝區以 [start, end) 為中心向左右延伸提取連續可印 ASCII 字串（同 strings）。"""
    n = len(data)
    lo = start
    while lo > 0 and 0x20 <= data[lo - 1] <= 0x7E:
        lo -= 1
    hi = end
    while hi < n and 0x20 <= data[hi] <= 0x7E:
        hi += 1
    return lo, hi, data[lo:hi]


def parse_allow_env(allowable_rule_ids, disallowed_error_rules):
    """解析 RELEASE_AUDIT_ALLOW（每行 '<包內路徑>:<規則名>'）；格式無效、未知規則或錯誤類規則皆回退出碼 2。"""
    raw = os.environ.get("RELEASE_AUDIT_ALLOW", "")
    allow_set = set()
    for lineno, line in enumerate(raw.splitlines(), 1):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m_extra = re.match(r"^(.+):(extra_deny:.+)$", s)
        if m_extra:
            rel_raw, rule_id = m_extra.group(1), m_extra.group(2)
        else:
            if ":" not in s:
                err_exit(f"RELEASE_AUDIT_ALLOW 第 {lineno} 行格式有误（应为 <包内路径>:<规则名>）：{s}")
            rel_raw, rule_id = s.rsplit(":", 1)
        rel = norm_rel(rel_raw)
        rule_id = rule_id.strip()
        if not rel or not rule_id:
            err_exit(f"RELEASE_AUDIT_ALLOW 第 {lineno} 行路径或规则名为空：{s}")
        base_rule = "extra_deny" if rule_id.startswith("extra_deny:") else rule_id
        if base_rule in disallowed_error_rules:
            reason = disallowed_error_rules[base_rule]
            err_exit(f"RELEASE_AUDIT_ALLOW 第 {lineno} 行禁止放行错误类规则 '{rule_id}'（{reason}）")
        if base_rule not in allowable_rule_ids:
            valid = "、".join(sorted(allowable_rule_ids))
            err_exit(f"RELEASE_AUDIT_ALLOW 第 {lineno} 行包含未知或不可放行规则名 '{rule_id}'（可放行规则名：{valid}）")
        allow_set.add((rel, rule_id))
    return allow_set


def merge_rule_configs(base_cfg, extra_cfg):
    """合并基础规则与可选补充规则配置（不修改原对象）。"""
    if not extra_cfg:
        return base_cfg
    merged = json.loads(json.dumps(base_cfg))

    base_ap = merged.setdefault("allow_policy", {})
    extra_ap = extra_cfg.get("allow_policy") or {}
    if extra_ap.get("allowable_rules"):
        allow_list = list(base_ap.get("allowable_rules") or [])
        seen = set(allow_list)
        for rid in extra_ap["allowable_rules"]:
            if rid not in seen:
                allow_list.append(rid)
                seen.add(rid)
        base_ap["allowable_rules"] = allow_list
    if extra_ap.get("disallowed_error_rules"):
        err_list = list(base_ap.get("disallowed_error_rules") or [])
        seen = {item.get("rule") for item in err_list if isinstance(item, dict)}
        for item in extra_ap["disallowed_error_rules"]:
            if isinstance(item, dict) and item.get("rule") not in seen:
                err_list.append(item)
                seen.add(item.get("rule"))
        base_ap["disallowed_error_rules"] = err_list

    base_fr = merged.setdefault("file_rules", {})
    extra_fr = extra_cfg.get("file_rules") or {}
    for list_key in (
        "forbidden_dir_names",
        "forbidden_exact_filenames",
        "forbidden_filename_prefixes",
        "forbidden_filename_suffixes",
        "markdown_extensions",
        "license_file_globs",
        "file_exceptions",
    ):
        if extra_fr.get(list_key):
            base_fr[list_key] = list(base_fr.get(list_key) or []) + list(extra_fr[list_key])

    base_cr = merged.setdefault("content_rules", {})
    extra_cr = extra_cfg.get("content_rules") or {}
    for list_key in ("email_skip_extensions", "allowed_public_strings", "third_party_email_skip_path_globs"):
        if extra_cr.get(list_key):
            base_cr[list_key] = list(base_cr.get(list_key) or []) + list(extra_cr[list_key])

    rules_list = list(base_cr.get("rules") or [])
    by_id = {r.get("id"): r for r in rules_list if isinstance(r, dict) and r.get("id")}
    for ext in extra_cr.get("rule_extensions") or []:
        rid = ext.get("id")
        target = by_id.get(rid)
        if not target:
            err_exit(f"补充规则配置中的 rule_extensions 引用了未知规则：{rid}")
        if ext.get("anchors"):
            anchors = list(target.get("anchors") or [])
            seen_a = set(anchors)
            for a in ext["anchors"]:
                if a not in seen_a:
                    anchors.append(a)
                    seen_a.add(a)
            target["anchors"] = anchors
        if ext.get("pattern_alt"):
            target["pattern"] = f"{target['pattern']}|{ext['pattern_alt']}"
        if ext.get("binary_pattern_alt"):
            base_bp = target.get("binary_pattern") or target["pattern"]
            target["binary_pattern"] = f"{base_bp}|{ext['binary_pattern_alt']}"
        if ext.get("allow_values"):
            target["allow_values"] = list(target.get("allow_values") or []) + list(ext["allow_values"])

    for r in extra_cr.get("rules") or []:
        rid = r.get("id") if isinstance(r, dict) else None
        if rid and rid in by_id:
            err_exit(f"补充规则配置包含重复的规则 ID：{rid}")
        rules_list.append(r)
        if rid:
            by_id[rid] = r
    base_cr["rules"] = rules_list

    extra_email = extra_cr.get("email_rule") or {}
    if extra_email:
        base_email = base_cr.setdefault("email_rule", {})
        for list_key in (
            "allow_domains",
            "allow_domain_suffixes",
            "ignore_domain_patterns",
            "allow_emails",
            "binary_personal_domains",
        ):
            if extra_email.get(list_key):
                base_email[list_key] = list(base_email.get(list_key) or []) + list(extra_email[list_key])

    return merged


def compile_rules(rules_path, extra_rules_path=""):
    try:
        with open(rules_path, "r", encoding="utf-8") as fp:
            cfg = json.load(fp)
    except Exception as exc:
        err_exit(f"无法读取规则配置文件 {rules_path}：{exc}")

    if extra_rules_path:
        try:
            with open(extra_rules_path, "r", encoding="utf-8") as fp:
                extra_cfg = json.load(fp)
        except Exception as exc:
            err_exit(f"无法读取补充规则配置文件 {extra_rules_path}：{exc}")
        cfg = merge_rule_configs(cfg, extra_cfg)

    file_cfg = cfg.get("file_rules", {})
    content_cfg = cfg.get("content_rules", {})
    allow_policy_cfg = cfg.get("allow_policy", {})

    forbidden_dirs = {item["name"].lower(): item["reason"] for item in file_cfg.get("forbidden_dir_names", [])}
    forbidden_exact = {item["name"]: item["reason"] for item in file_cfg.get("forbidden_exact_filenames", [])}
    forbidden_prefixes = []
    discovered_rule_ids = set(BUILTIN_ALLOWABLE_RULE_IDS)
    for item in file_cfg.get("forbidden_filename_prefixes", []):
        allow = {a["name"] for a in item.get("allow_names", [])}
        rid = item.get("rule_id") or "forbidden_filename"
        discovered_rule_ids.add(rid)
        forbidden_prefixes.append((
            item["prefix"],
            rid,
            item["reason"],
            allow,
            bool(item.get("stop_further_checks", False)),
        ))
    forbidden_suffixes = [(item["suffix"].lower(), item["reason"]) for item in file_cfg.get("forbidden_filename_suffixes", [])]
    md_exts = tuple(e.lower() for e in file_cfg.get("markdown_extensions", [".md", ".markdown", ".mdx"]))
    license_globs = [item["glob"] for item in file_cfg.get("license_file_globs", [])]
    md_reason = file_cfg.get("markdown_forbidden_reason", "禁止包含非授权白名单的 Markdown 文档")
    file_exceptions = [item["path_glob"] for item in file_cfg.get("file_exceptions", [])]

    email_skip_exts = tuple(item["ext"].lower() for item in content_cfg.get("email_skip_extensions", []))
    allowed_public_strings = [item["value"].encode("utf-8") for item in content_cfg.get("allowed_public_strings", [])]
    third_party_email_globs = [item["glob"] for item in content_cfg.get("third_party_email_skip_path_globs", [])]

    compiled_content_rules = []
    need_lower_chunk = False
    for item in content_cfg.get("rules", []):
        rid = item["id"]
        discovered_rule_ids.add(rid)
        ignore_case = bool(item.get("ignore_case"))
        flags = re.IGNORECASE if ignore_case else 0
        pat_bytes = item["pattern"].encode("utf-8")
        rx = re.compile(pat_bytes, flags)
        bin_pat_str = item.get("binary_pattern")
        bin_rx = re.compile(bin_pat_str.encode("utf-8"), flags) if bin_pat_str else rx
        raw_anchors = item.get("anchors") or []
        anchors = [
            a.lower().encode("utf-8") if ignore_case else a.encode("utf-8")
            for a in raw_anchors
            if a
        ]
        if ignore_case and anchors:
            need_lower_chunk = True
        allow_vals = {a["value"] for a in item.get("allow_values", [])}
        allow_vals_lower = {v.lower() for v in allow_vals} if ignore_case else set()
        compiled_content_rules.append({
            "id": rid,
            "reason": item["reason"],
            "rx": rx,
            "bin_rx": bin_rx,
            "ignore_case": ignore_case,
            "anchors": anchors,
            "window_radius": int(item.get("window_radius") or 0),
            "allow_values": allow_vals,
            "allow_values_lower": allow_vals_lower,
        })

    email_cfg = content_cfg.get("email_rule", {})
    email_enabled = bool(email_cfg.get("enabled", True))
    email_reason = email_cfg.get("reason", "包含电子邮箱地址")
    email_allow_domains = {a["domain"].lower() for a in email_cfg.get("allow_domains", [])}
    email_allow_domain_suffixes = tuple(a["suffix"].lower() for a in email_cfg.get("allow_domain_suffixes", []))
    email_ignore_domain_rxs = tuple(
        re.compile(a["pattern"], re.IGNORECASE)
        for a in email_cfg.get("ignore_domain_patterns", [])
        if a.get("pattern")
    )
    email_allow_emails = {a["email"].lower() for a in email_cfg.get("allow_emails", [])}
    email_binary_personal_domains = tuple(
        a["domain"].lower() for a in email_cfg.get("binary_personal_domains", [])
    )

    # 追加禁止字樣（來自環境變數 RELEASE_AUDIT_EXTRA_DENY，以換行分隔）：
    # - 文字檔：含 '@' 信箱完整比對；英數字單字加前後非英數字邊界，並排除法文撇號與 JS 跳脫撇號（避免縮寫後半段被誤拆為獨立詞）。
    # - 二進位檔：含 '@' 信箱與長度 >= 5 字樣直接子字串比對以抓到 Rust .rodata 無分隔拼接；<= 4 短字樣維持邊界避免誤報。
    extra_deny_rules = []
    raw_extra = os.environ.get("RELEASE_AUDIT_EXTRA_DENY", "")
    for line in raw_extra.splitlines():
        term = line.strip()
        if not term:
            continue
        term_bytes = term.encode("utf-8")
        esc = re.escape(term_bytes)
        if "@" in term:
            text_pat = rb"(?:(?<![A-Za-z0-9._%+-])|(?<=\\u[0-9a-fA-F]{4}))" + esc + rb"(?![A-Za-z0-9.-])"
            bin_pat = esc
            is_short = False
        elif term.isascii() and all(c.isalnum() or c in "_-" for c in term):
            text_pat = (
                rb"(?:(?<![A-Za-z0-9])|(?<=\\u[0-9a-fA-F]{4}))"
                rb"(?<![A-Za-z]')(?<![A-Za-z]\\')"
                + esc
                + rb"(?![A-Za-z0-9])"
            )
            is_short = len(term) <= 4
            bin_pat = text_pat if is_short else esc
        else:
            text_pat = esc
            bin_pat = esc
            is_short = False
        text_rx = re.compile(text_pat, re.IGNORECASE)
        bin_rx = re.compile(bin_pat, re.IGNORECASE)
        need_lower_chunk = True
        extra_deny_rules.append({
            "id": f"extra_deny:{term}",
            "term": term,
            "anchor_lower": term.lower().encode("utf-8"),
            "reason": "包含追加禁止字样",
            "rx": text_rx,
            "bin_rx": bin_rx,
            "is_short": is_short,
        })

    disallowed_error_rules = {
        rid: "错误类规则代表文件未完成扫描，禁止放行" for rid in DISALLOWED_ERROR_RULE_IDS
    }
    for item in allow_policy_cfg.get("disallowed_error_rules", []):
        if item.get("rule"):
            disallowed_error_rules[item["rule"]] = item.get("reason") or "错误类规则代表文件未完成扫描，禁止放行"
    if allow_policy_cfg.get("allowable_rules"):
        allowable_rule_ids = set(allow_policy_cfg["allowable_rules"]) - set(disallowed_error_rules)
    else:
        allowable_rule_ids = discovered_rule_ids - set(disallowed_error_rules)

    allow_overrides = parse_allow_env(allowable_rule_ids, disallowed_error_rules)

    # 依長度由長到短排序公開倉允許字串，並加上尾端邊界：
    # - 文字檔禁止後接英數字、底線或連字號（避免將帶後綴的另一個倉庫名誤遮罩掉前半段）。
    # - 二進位檔（含 Rust .rodata 無分隔字串拼接）禁止後接「連字號／底線＋英數字」，既保留無分隔拼接遮罩，也不漏掉帶後綴的倉庫名。
    sorted_public = sorted([s for s in allowed_public_strings if s], key=len, reverse=True)
    public_mask_text_rxs = [
        (re.compile(re.escape(s) + rb"(?![A-Za-z0-9_-])", re.IGNORECASE), b" " * len(s))
        for s in sorted_public
    ]
    public_mask_bin_rxs = [
        (re.compile(re.escape(s) + rb"(?![-_][A-Za-z0-9])", re.IGNORECASE), b" " * len(s))
        for s in sorted_public
    ]
    public_mask_anchors_lower = tuple(dict.fromkeys(s.lower() for s in sorted_public))
    if public_mask_anchors_lower:
        need_lower_chunk = True

    return {
        "forbidden_dirs": forbidden_dirs,
        "forbidden_exact": forbidden_exact,
        "forbidden_prefixes": forbidden_prefixes,
        "forbidden_suffixes": forbidden_suffixes,
        "md_exts": md_exts,
        "license_globs": license_globs,
        "md_reason": md_reason,
        "file_exceptions": file_exceptions,
        "email_skip_exts": email_skip_exts,
        "public_mask_text_rxs": public_mask_text_rxs,
        "public_mask_bin_rxs": public_mask_bin_rxs,
        "public_mask_anchors_lower": public_mask_anchors_lower,
        "third_party_email_globs": third_party_email_globs,
        "content_rules": compiled_content_rules,
        "need_lower_chunk": need_lower_chunk,
        "email_enabled": email_enabled,
        "email_reason": email_reason,
        "email_allow_domains": email_allow_domains,
        "email_allow_domain_suffixes": email_allow_domain_suffixes,
        "email_ignore_domain_rxs": email_ignore_domain_rxs,
        "email_allow_emails": email_allow_emails,
        "email_binary_personal_domains": email_binary_personal_domains,
        "extra_deny_rules": extra_deny_rules,
        "allow_overrides": allow_overrides,
    }


def is_file_excepted(rel_path, rules):
    for g in rules["file_exceptions"]:
        if path_matches_glob(rel_path, g):
            return True
    return False


def format_hits(rel_path, hits_by_rule):
    out = []
    for rid, (reason, vals) in hits_by_rule.items():
        sorted_vals = sorted(vals)
        preview = "、".join(sorted_vals[:MAX_EXAMPLES_PER_FINDING])
        if len(sorted_vals) > MAX_EXAMPLES_PER_FINDING:
            preview += f" 等 {len(sorted_vals)} 处"
        out.append((rel_path, rid, f"{reason}（{preview}）"))
    return out


def check_path_entry(rel_path, is_dir, rules):
    """檢查單一檔案或目錄路徑是否違反檔案層規則、內容規則或追加禁止字樣。回傳 [(rel_path, rule_id, reason)]。"""
    if not rel_path or (not is_dir and is_file_excepted(rel_path, rules)):
        return []
    findings = []
    parts = rel_path.split("/")
    base = parts[-1]
    base_lower = base.lower()

    if parts[0].lower() == "__macosx":
        if len(parts) == 1:
            findings.append((rel_path, "forbidden_dir", rules["forbidden_dirs"]["__macosx"]))
        return findings

    stop_more = False
    if is_dir:
        if base_lower in rules["forbidden_dirs"]:
            findings.append((rel_path, "forbidden_dir", rules["forbidden_dirs"][base_lower]))
    else:
        for prefix, rid, reason, allow_names, stop_flag in rules["forbidden_prefixes"]:
            if base.startswith(prefix) and base not in allow_names:
                findings.append((rel_path, rid, reason))
                if stop_flag:
                    stop_more = True
        if not stop_more:
            # 只留 .br 的檔（原檔不在包裡）照還原後的檔名再檢查一次，換了副檔名也不能帶進不該有的檔。
            for name in (base, base[:-3]) if base_lower.endswith(".br") else (base,):
                lower = name.lower()
                before = len(findings)
                if name in rules["forbidden_exact"]:
                    findings.append((rel_path, "forbidden_filename", rules["forbidden_exact"][name]))
                for suffix, reason in rules["forbidden_suffixes"]:
                    if lower.endswith(suffix):
                        findings.append((rel_path, "forbidden_suffix", reason))
                        break
                if lower.endswith(rules["md_exts"]) and not is_license_file(name, rules["license_globs"]):
                    findings.append((rel_path, "markdown", rules["md_reason"]))
                if len(findings) > before:
                    break

    # 檔名與目錄路徑本身亦套用內容規則與 RELEASE_AUDIT_EXTRA_DENY（以 "/" + rel_path 比對 Users/<user>/... 等）。
    if not stop_more:
        path_bytes = ("/" + rel_path).encode("utf-8", "replace")
        hits = {}
        scan_chunk(path_bytes, False, is_license_file(base, rules["license_globs"]), rules, hits, None)
        for _rp, rid, reason in format_hits(rel_path, hits):
            findings.append((rel_path, rid, f"路径{reason}"))

    return findings


DMG_FS_META_DIRS = {
    ".fseventsd",
    ".trashes",
    ".spotlight-v100",
    ".hfs+ private directory data\r",
    ".hfs+ private file data",
    ".documentrevisions-v100",
    ".temporaryitems",
}


def is_dmg_applications_link(rel_path, norm_t, is_hardlink, in_dmg):
    """DMG 根目錄（或 7z 解出單一卷宗目錄下）指向 /Applications 的拖曳安裝符號連結屬於合法格式，不判為逃逸。"""
    if not in_dmg or is_hardlink or norm_t != "/Applications":
        return False
    parts = rel_path.split("/")
    if len(parts) == 1 and parts[0] == "Applications":
        return True
    if len(parts) == 2 and parts[1] == "Applications":
        return True
    return False


def check_symlink_target(rel_path, link_target, rules, is_hardlink=False, in_dmg=False):
    """檢查符號連結／硬連結目標：禁止指向絕對路徑或跳出根目錄，並套用內容規則。"""
    findings = []
    if not link_target:
        return findings
    target_txt = safe_text(link_target)
    norm_t = target_txt.replace("\\", "/")

    is_escape = False
    if norm_t.startswith("/"):
        if not is_dmg_applications_link(rel_path, norm_t, is_hardlink, in_dmg):
            is_escape = True
    else:
        # tar 硬連結的 linkname 以封存檔根目錄為基準；符號連結則以連結所在目錄為基準。
        if is_hardlink:
            resolved = posixpath.normpath(norm_t)
        else:
            parent = posixpath.dirname(rel_path)
            resolved = posixpath.normpath(posixpath.join(parent, norm_t)) if parent else posixpath.normpath(norm_t)
        if resolved == ".." or resolved.startswith("../"):
            is_escape = True
    if is_escape:
        label = "硬链接" if is_hardlink else "符号链接"
        findings.append((rel_path, "symlink_escape", f"{label}指向包外或绝对路径（{target_txt}）"))

    target_bytes = (target_txt if norm_t.startswith("/") else "/" + target_txt).encode("utf-8", "replace")
    hits = {}
    scan_chunk(target_bytes, False, False, rules, hits, None)
    for _rp, rid, reason in format_hits(rel_path, hits):
        findings.append((rel_path, rid, f"链接目标{reason}"))
    return findings


def is_under_skipped_meta_dir(rel_path):
    parts = rel_path.split("/")
    if not parts:
        return False
    if parts[0].lower() == "__macosx":
        return True
    base = parts[-1]
    if base.startswith("._") or base == ".DS_Store":
        return True
    if any(p.lower() == ".git" for p in parts):
        return True
    return False


def iter_rule_matches(data, data_lower, cr, rx):
    """回傳該規則在 data 中的匹配位置 (start, end, val_bytes)。支援 window_radius 錨點窗口掃描以消除回溯。"""
    radius = cr["window_radius"]
    anchors = cr["anchors"]
    if radius > 0 and anchors:
        hay = data_lower if cr["ignore_case"] else data
        n = len(data)
        seen_pos = set()
        for a in anchors:
            alen = len(a)
            pos = hay.find(a, 0)
            while pos != -1:
                wlo = max(0, pos - radius)
                whi = min(n, pos + alen + radius)
                win = data[wlo:whi]
                for m in rx.finditer(win):
                    abs_s = wlo + m.start()
                    abs_e = wlo + m.end()
                    key = (abs_s, abs_e)
                    if key not in seen_pos:
                        seen_pos.add(key)
                        yield abs_s, abs_e, m.group(0)
                pos = hay.find(a, pos + 1)
    else:
        for m in rx.finditer(data):
            yield m.start(), m.end(), m.group(0)


def email_is_allowed(local_l, domain_l, is_bin, rules):
    full_l = f"{local_l}@{domain_l}"
    if domain_l in rules["email_allow_domains"] or full_l in rules["email_allow_emails"]:
        return True
    if any(domain_l.endswith(suf) for suf in rules["email_allow_domain_suffixes"]):
        return True
    if any(rx.match(domain_l) for rx in rules["email_ignore_domain_rxs"]):
        return True
    if is_bin:
        for d in rules["email_allow_domains"]:
            if domain_l.startswith(d):
                return True
        for ae in rules["email_allow_emails"]:
            if full_l.startswith(ae):
                return True
    return False


def email_is_personal_provider(domain_l, rules):
    """判斷網域是否為常見個人信箱服務商（二進位下以精確／前綴／子網域比對以抗無分隔字串拼接）。"""
    for p in rules["email_binary_personal_domains"]:
        if domain_l == p or domain_l.startswith(p) or ("." + p) in ("." + domain_l):
            return True
    return False


def scan_chunk(data, is_bin, skip_email, rules, hits_by_rule, bin_email_hints):
    """以 C 層級錨點預檢加速分塊掃描：僅在錨點存在時才執行對應規則正則。"""
    if not data:
        return
    data_lower = data.lower() if rules["need_lower_chunk"] else None
    masked = data
    masked_lower = data_lower
    pub_anchors = rules["public_mask_anchors_lower"]
    if pub_anchors and any(a in data_lower for a in pub_anchors):
        mask_rxs = rules["public_mask_bin_rxs"] if is_bin else rules["public_mask_text_rxs"]
        for prx, repl in mask_rxs:
            if prx.search(masked):
                masked = prx.sub(repl, masked)
        if masked is not data:
            masked_lower = masked.lower()

    # 1. 一般內容規則（先遮罩合法公開倉字串，再以 anchors 做零回溯 C memmem 預篩）
    for cr in rules["content_rules"]:
        anchors = cr["anchors"]
        if anchors:
            hay = masked_lower if cr["ignore_case"] else masked
            if not any(a in hay for a in anchors):
                continue
        rx = cr["bin_rx"] if is_bin else cr["rx"]
        if is_bin:
            seen_spans = set()
            for ms, me, _raw in iter_rule_matches(masked, masked_lower, cr, rx):
                lo, hi, s = extract_printable_string(masked, ms, me)
                if len(s) < 4:
                    continue
                span_key = (lo, hi)
                if span_key in seen_spans:
                    continue
                seen_spans.add(span_key)
                for m2 in rx.finditer(s):
                    val = m2.group(0).decode("utf-8", "replace")
                    if cr["ignore_case"]:
                        if val.lower() in cr["allow_values_lower"]:
                            continue
                    elif val in cr["allow_values"]:
                        continue
                    hits_by_rule.setdefault(cr["id"], (cr["reason"], set()))[1].add(val)
        else:
            for _ms, _me, raw in iter_rule_matches(masked, masked_lower, cr, rx):
                val = raw.decode("utf-8", "replace")
                if cr["ignore_case"]:
                    if val.lower() in cr["allow_values_lower"]:
                        continue
                elif val in cr["allow_values"]:
                    continue
                hits_by_rule.setdefault(cr["id"], (cr["reason"], set()))[1].add(val)

    # 2. 電子郵件規則（兩層設計：文字檔全擋，二進位僅個人信箱服務商計入問題，其餘候選寫至 stderr 提示）
    if rules["email_enabled"] and not skip_email:
        n = len(data)
        pos = data.find(b"@", 0)
        while pos != -1:
            if pos > 0 and pos + 4 < n:
                rm = EMAIL_RIGHT_RE.match(data[pos + 1 : min(n, pos + 130)])
                if rm:
                    left_start = max(0, pos - 64)
                    lm = EMAIL_LEFT_RE.search(data[left_start:pos])
                    if lm:
                        abs_l = left_start + lm.start()
                        abs_r = pos + 1 + rm.end()
                        ok = True
                        if is_bin:
                            _lo, _hi, s = extract_printable_string(data, abs_l, abs_r)
                            if len(s) < 6:
                                ok = False
                        if ok:
                            local = lm.group(0).decode("ascii", "replace")
                            domain = rm.group(1).decode("ascii", "replace")
                            if abs_l >= 1 and data[abs_l - 1 : abs_l] == b"\\":
                                cleaned = JS_UNICODE_PREFIX_RE.sub("", local)
                                if cleaned:
                                    local = cleaned
                            domain_l = domain.lower()
                            local_l = local.lower()
                            if not email_is_allowed(local_l, domain_l, is_bin, rules):
                                email_str = f"{local}@{domain}"
                                if is_bin:
                                    if email_is_personal_provider(domain_l, rules):
                                        hits_by_rule.setdefault("email", (rules["email_reason"], set()))[1].add(email_str)
                                    elif (
                                        bin_email_hints is not None
                                        and not (len(local) <= 1 and len(domain) <= 4)
                                        and not DART_PRIV_SYM_DOMAIN_RE.match(domain_l)
                                    ):
                                        bin_email_hints.add(email_str)
                                else:
                                    hits_by_rule.setdefault("email", (rules["email_reason"], set()))[1].add(email_str)
            pos = data.find(b"@", pos + 1)

    # 3. 追加禁止字樣（來自 RELEASE_AUDIT_EXTRA_DENY，使用上方已遮罩合法公開倉字串的 masked）
    if rules["extra_deny_rules"]:
        active_extra = [er for er in rules["extra_deny_rules"] if er["anchor_lower"] in masked_lower]
        if active_extra:
            for er in active_extra:
                erx = er["bin_rx"] if is_bin else er["rx"]
                if is_bin:
                    for m in erx.finditer(masked):
                        _lo, _hi, s = extract_printable_string(masked, m.start(), m.end())
                        if er["is_short"] and len(s) < 4:
                            continue
                        m2 = erx.search(s)
                        if m2:
                            val = m2.group(0).decode("utf-8", "replace")
                            hits_by_rule.setdefault(er["id"], (er["reason"], set()))[1].add(val)
                            break
                else:
                    m = erx.search(masked)
                    if m:
                        val = m.group(0).decode("utf-8", "replace")
                        hits_by_rule.setdefault(er["id"], (er["reason"], set()))[1].add(val)


def scan_utf16_in_chunk(data, skip_email, rules, hits_by_rule, bin_email_hints):
    """抽取二進位塊中的 UTF-16LE 與 UTF-16BE 可印 ASCII 連續字串，解碼後套用完整內容規則。"""
    if b"\x00" not in data:
        return
    le_parts = [m.group(0)[0::2] for m in UTF16LE_RE.finditer(data)]
    if le_parts:
        scan_chunk(b"\n".join(le_parts), True, skip_email, rules, hits_by_rule, bin_email_hints)
    be_parts = [m.group(0)[1::2] for m in UTF16BE_RE.finditer(data)]
    if be_parts:
        scan_chunk(b"\n".join(be_parts), True, skip_email, rules, hits_by_rule, bin_email_hints)


def bounded_zlib_decompress(payload, max_bytes):
    """以 zlib.decompressobj 限制解壓上限，避免預先配置過大緩衝或解壓炸彈。"""
    dobj = zlib.decompressobj()
    out = dobj.decompress(payload, max_bytes + 1)
    if len(out) > max_bytes or dobj.unconsumed_tail:
        raise ValueError(f"解压后大小超过上限（{max_bytes} 字节）")
    tail = dobj.flush()
    if len(out) + len(tail) > max_bytes:
        raise ValueError(f"解压后大小超过上限（{max_bytes} 字节）")
    return out + tail


def scan_png_text_chunks(file_path, rel_path, skip_email, rules, hits_by_rule, extra_errors):
    """解析 PNG 的 tEXt、zTXt 與 iTXt 中繼資料區塊並解壓掃描。"""
    try:
        with open(file_path, "rb") as fp:
            sig = fp.read(8)
            if sig != PNG_MAGIC:
                return
            while True:
                hdr = fp.read(8)
                if len(hdr) < 8:
                    break
                length, ctype = struct.unpack(">I4s", hdr)
                if ctype in (b"tEXt", b"zTXt", b"iTXt"):
                    if length > MAX_PNG_TEXT_BYTES:
                        extra_errors.append((rel_path, "png_error", f"PNG 元数据块过大（{ctype.decode('ascii', 'replace')}，{length} 字节）"))
                        fp.seek(length + 4, os.SEEK_CUR)
                        continue
                    payload = fp.read(length)
                    fp.read(4)  # CRC
                    if ctype == b"tEXt":
                        scan_chunk(payload, False, skip_email, rules, hits_by_rule, None)
                    elif ctype == b"zTXt":
                        nul = payload.find(b"\x00")
                        if nul != -1 and nul + 2 <= len(payload):
                            comp_method = payload[nul + 1]
                            if comp_method == 0:
                                try:
                                    text = bounded_zlib_decompress(payload[nul + 2 :], MAX_PNG_TEXT_BYTES)
                                    scan_chunk(payload[:nul] + b"\n" + text, False, skip_email, rules, hits_by_rule, None)
                                except (zlib.error, ValueError) as exc:
                                    extra_errors.append((rel_path, "png_error", f"PNG zTXt 文本块解压失败（{exc}）"))
                    elif ctype == b"iTXt":
                        nul1 = payload.find(b"\x00")
                        if nul1 != -1 and nul1 + 3 <= len(payload):
                            comp_flag = payload[nul1 + 1]
                            comp_method = payload[nul1 + 2]
                            rest = payload[nul1 + 3 :]
                            nul2 = rest.find(b"\x00")
                            if nul2 != -1:
                                rest2 = rest[nul2 + 1 :]
                                nul3 = rest2.find(b"\x00")
                                if nul3 != -1:
                                    text_raw = rest2[nul3 + 1 :]
                                    if comp_flag == 1 and comp_method == 0:
                                        try:
                                            text = bounded_zlib_decompress(text_raw, MAX_PNG_TEXT_BYTES)
                                        except (zlib.error, ValueError) as exc:
                                            extra_errors.append((rel_path, "png_error", f"PNG iTXt 文本块解压失败（{exc}）"))
                                            continue
                                    else:
                                        text = text_raw
                                    scan_chunk(payload[:nul1] + b"\n" + text, False, skip_email, rules, hits_by_rule, None)
                else:
                    fp.seek(length + 4, os.SEEK_CUR)
                if ctype == b"IEND":
                    break
    except OSError as exc:
        extra_errors.append((rel_path, "unreadable", f"无法读取 PNG 元数据（{exc.strerror or exc}）"))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        while True:
            buf = fp.read(CHUNK_SIZE)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


class BrotliDecompressor:
    """依序嘗試 Python brotli/brotlicffi、brotli CLI、Node zlib 串流解壓 .br；三者皆無則結束碼 2。"""

    def __init__(self):
        self.mode = None
        self.py_mod = None
        self.node_proc = None

    def _init_backend(self):
        if self.mode is not None:
            return
        for mod_name in ("brotli", "brotlicffi"):
            try:
                self.py_mod = __import__(mod_name)
                self.mode = "python"
                return
            except ImportError:
                pass
        if shutil.which("brotli"):
            self.mode = "cli"
            return
        if shutil.which("node"):
            js = (
                "const fs=require('fs'),zlib=require('zlib'),crypto=require('crypto'),rl=require('readline');"
                "const i=rl.createInterface({input:process.stdin,crlfDelay:Infinity});"
                "i.on('line',line=>{"
                "  let req; try{req=JSON.parse(line);}catch(e){console.log(JSON.stringify({ok:false,err:String(e)}));return;}"
                "  const h=crypto.createHash('sha256');"
                "  const src=fs.createReadStream(req.src);"
                "  const dec=zlib.createBrotliDecompress();"
                "  const out=fs.createWriteStream(req.dst);"
                "  let done=false;"
                "  const fail=e=>{if(done)return;done=true;out.destroy();console.log(JSON.stringify({ok:false,err:String(e.message||e)}));};"
                "  src.on('error',fail); dec.on('error',fail); out.on('error',fail);"
                "  dec.on('data',c=>h.update(c));"
                "  out.on('finish',()=>{if(done)return;done=true;console.log(JSON.stringify({ok:true,sha:h.digest('hex')}));});"
                "  src.pipe(dec).pipe(out);"
                "});"
            )
            self.node_proc = subprocess.Popen(
                ["node", "-e", js],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
            self.mode = "node"
            return
        err_exit("发现 .br 预压缩文件，但环境中未找到可用的 brotli 解压工具（python brotli / brotli 命令 / node）")

    def decompress_to_file(self, src_path, dst_path):
        self._init_backend()
        if self.mode == "python":
            dec = self.py_mod.Decompressor()
            h = hashlib.sha256()
            with open(src_path, "rb") as fin, open(dst_path, "wb") as fout:
                while True:
                    chunk = fin.read(256 * 1024)
                    if not chunk:
                        break
                    out = dec.process(chunk)
                    if out:
                        h.update(out)
                        fout.write(out)
                if hasattr(dec, "is_finished") and not dec.is_finished():
                    raise ValueError("brotli 数据流不完整")
            return h.hexdigest()
        if self.mode == "cli":
            h = hashlib.sha256()
            proc = subprocess.Popen(["brotli", "-dc", src_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            with open(dst_path, "wb") as fout:
                while True:
                    chunk = proc.stdout.read(256 * 1024)
                    if not chunk:
                        break
                    h.update(chunk)
                    fout.write(chunk)
            stderr_txt = proc.stderr.read().decode("utf-8", "replace").strip()
            rc = proc.wait()
            if rc != 0:
                raise ValueError(stderr_txt or f"brotli 退出码 {rc}")
            return h.hexdigest()
        self.node_proc.stdin.write(json.dumps({"src": src_path, "dst": dst_path}) + "\n")
        self.node_proc.stdin.flush()
        resp_line = self.node_proc.stdout.readline()
        if not resp_line:
            err_txt = self.node_proc.stderr.read().strip() if self.node_proc.stderr else ""
            raise ValueError(f"node brotli 辅助进程异常退出：{err_txt}")
        resp = json.loads(resp_line)
        if not resp.get("ok"):
            raise ValueError(resp.get("err") or "brotli 解压失败")
        return resp["sha"]

    def close(self):
        if self.node_proc is not None:
            try:
                if self.node_proc.stdin:
                    self.node_proc.stdin.close()
                self.node_proc.wait(timeout=3)
            except Exception:
                self.node_proc.kill()
            self.node_proc = None


def get_brotli_helper():
    global _BROTLI_HELPER
    if _BROTLI_HELPER is None:
        _BROTLI_HELPER = BrotliDecompressor()
    return _BROTLI_HELPER


def decompress_stream_to_file(opener, src_path, dst_path):
    h = hashlib.sha256()
    with opener(src_path, "rb") as fin, open(dst_path, "wb") as fout:
        while True:
            chunk = fin.read(256 * 1024)
            if not chunk:
                break
            h.update(chunk)
            fout.write(chunk)
    return h.hexdigest()


def scan_plain_file(target_label, file_path, report_rel, effective_rel, rules):
    """掃描單一未壓縮實體檔案內容（文字／二進位 ASCII + UTF-16LE/BE + PNG 壓縮中繼資料）。"""
    lower = effective_rel.lower()
    base = posixpath.basename(effective_rel)
    skip_email = is_license_file(base, rules["license_globs"])
    if not skip_email and lower.endswith(rules["email_skip_exts"]):
        skip_email = True
    if not skip_email:
        for g in rules["third_party_email_globs"]:
            if path_matches_glob(effective_rel, g):
                skip_email = True
                break

    try:
        head = probe_file_head(file_path)
    except OSError as exc:
        return [(report_rel, "unreadable", f"无法读取文件内容（{exc.strerror or exc}）")]

    is_bin = is_binary_head(head, effective_rel)
    hits_by_rule = {}
    extra_errors = []
    bin_email_hints = set() if (is_bin and not skip_email) else None

    try:
        with open(file_path, "rb") as fp:
            prev = b""
            while True:
                buf = fp.read(CHUNK_SIZE)
                if not buf:
                    break
                data = prev + buf
                scan_chunk(data, is_bin, skip_email, rules, hits_by_rule, bin_email_hints)
                if is_bin:
                    scan_utf16_in_chunk(data, skip_email, rules, hits_by_rule, bin_email_hints)
                prev = data[-OVERLAP_SIZE:] if len(data) > OVERLAP_SIZE else data
    except OSError as exc:
        return [(report_rel, "unreadable", f"无法读取文件内容（{exc.strerror or exc}）")]

    if head.startswith(PNG_MAGIC) or lower.endswith(".png"):
        scan_png_text_chunks(file_path, report_rel, skip_email, rules, hits_by_rule, extra_errors)

    if bin_email_hints:
        sorted_hints = sorted(bin_email_hints)
        preview = "、".join(sorted_hints[:MAX_BINARY_EMAIL_HINTS_PER_FILE])
        if len(sorted_hints) > MAX_BINARY_EMAIL_HINTS_PER_FILE:
            preview += f" 等 {len(sorted_hints)} 处"
        sys.stderr.write(f"提示：二进制疑似邮箱候选（不计入失败）：{target_label}:{report_rel}（{preview}）\n")

    return format_hits(report_rel, hits_by_rule) + extra_errors


def scan_file_content(target_label, file_path, rel_path, rules, plain_sha_cache):
    """掃描單一檔案；若為預壓縮資產（.gz / .br / .bz2 / .xz）則解壓並與原檔雜湊比對。"""
    if is_under_skipped_meta_dir(rel_path):
        return []

    lower = rel_path.lower()
    if lower.endswith(".gz") and not lower.endswith(".tar.gz"):
        return scan_precompressed_asset(target_label, file_path, rel_path, "gz", 3, rules, plain_sha_cache)
    if lower.endswith(".br"):
        return scan_precompressed_asset(target_label, file_path, rel_path, "br", 3, rules, plain_sha_cache)
    if lower.endswith(".bz2") and not lower.endswith(".tar.bz2"):
        return scan_precompressed_asset(target_label, file_path, rel_path, "bz2", 4, rules, plain_sha_cache)
    if lower.endswith(".xz") and not lower.endswith(".tar.xz"):
        return scan_precompressed_asset(target_label, file_path, rel_path, "xz", 3, rules, plain_sha_cache)

    return scan_plain_file(target_label, file_path, rel_path, rel_path, rules)


def scan_precompressed_asset(target_label, file_path, rel_path, comp_kind, ext_len, rules, plain_sha_cache):
    inner_rel = rel_path[:-ext_len]
    plain_path = file_path[:-ext_len]
    tmp_dir = make_temp_dir(prefix="release-audit-comp.")
    dst_path = os.path.join(tmp_dir, "decoded")
    try:
        try:
            if comp_kind == "gz":
                dec_sha = decompress_stream_to_file(gzip.open, file_path, dst_path)
            elif comp_kind == "bz2":
                dec_sha = decompress_stream_to_file(bz2.open, file_path, dst_path)
            elif comp_kind == "xz":
                dec_sha = decompress_stream_to_file(lzma.open, file_path, dst_path)
            else:
                dec_sha = get_brotli_helper().decompress_to_file(file_path, dst_path)
        except (EOFError, OSError, zlib.error, lzma.LZMAError, ValueError) as exc:
            return [(rel_path, "precompressed_error", f"预压缩文件解压失败（{exc}）")]

        if os.path.isfile(plain_path) and not os.path.islink(plain_path):
            plain_sha = plain_sha_cache.get(plain_path)
            if plain_sha is None:
                try:
                    plain_sha = sha256_file(plain_path)
                    plain_sha_cache[plain_path] = plain_sha
                except OSError:
                    plain_sha = ""
            if plain_sha and plain_sha == dec_sha:
                return []

        return scan_plain_file(target_label, dst_path, rel_path, inner_rel, rules)
    finally:
        safe_rmtree(tmp_dir)


def tar_open_mode(kind):
    return {
        "tar_gz": "r:gz",
        "tar_bz2": "r:bz2",
        "tar_xz": "r:xz",
        "tar_plain": "r:",
    }[kind]


def list_archive_members(archive_path, kind, is_nested=False):
    """直接從封存檔中繼資料讀取所有成員（含符號連結／硬連結目標），防 macOS 吞 ._* 並檢查路徑穿越。"""
    members = []
    try:
        if kind.startswith("tar_"):
            with tarfile.open(archive_path, tar_open_mode(kind)) as tf:
                for info in tf.getmembers():
                    raw_orig = info.name.replace("\\", "/")
                    raw_disp = safe_text(raw_orig)
                    if raw_orig.startswith("/") or ".." in raw_orig.split("/"):
                        msg = f"压缩包包含非法路径成员：{archive_path} -> {raw_disp}"
                        if is_nested:
                            raise ValueError(msg)
                        err_exit(msg)
                    rel = norm_rel(raw_orig)
                    if not rel:
                        continue
                    is_sym = info.issym()
                    is_hard = info.islnk()
                    link_target = info.linkname if (is_sym or is_hard) else None
                    members.append((rel, info.isdir(), link_target, is_hard))
        elif kind == "zip":
            with zipfile.ZipFile(archive_path, "r") as zf:
                for info in zf.infolist():
                    raw = info.filename
                    if not (info.flag_bits & 0x800):
                        try:
                            raw = raw.encode("cp437").decode("utf-8")
                        except (UnicodeEncodeError, UnicodeDecodeError):
                            pass
                    raw_orig = raw.replace("\\", "/")
                    raw_disp = safe_text(raw_orig)
                    if raw_orig.startswith("/") or ".." in raw_orig.split("/"):
                        msg = f"压缩包包含非法路径成员：{archive_path} -> {raw_disp}"
                        if is_nested:
                            raise ValueError(msg)
                        err_exit(msg)
                    is_dir = raw_orig.endswith("/")
                    rel = norm_rel(raw_orig)
                    if not rel:
                        continue
                    link_target = None
                    mode = (info.external_attr >> 16) & 0xFFFF
                    if stat.S_ISLNK(mode):
                        try:
                            link_target = zf.read(info).decode("utf-8", "surrogateescape")
                        except Exception:
                            link_target = ""
                    members.append((rel, is_dir, link_target, False))
    except (tarfile.TarError, zipfile.BadZipFile, OSError, EOFError, zlib.error, lzma.LZMAError) as exc:
        msg = f"无法读取压缩包 {archive_path}：{exc}"
        if is_nested:
            raise ValueError(msg)
        err_exit(msg)
    return members


def extract_archive(archive_path, kind, dest_dir, is_nested=False):
    if kind.startswith("tar_"):
        flag = {"tar_gz": "-xzf", "tar_bz2": "-xjf", "tar_xz": "-xJf", "tar_plain": "-xf"}[kind]
        # 不使用 text=True，避免 macOS bsdtar 對非 UTF-8 檔名輸出原始位元組時觸發 UnicodeDecodeError。
        res = subprocess.run(
            ["tar", flag, archive_path, "-C", dest_dir],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            err_txt = res.stderr.decode("utf-8", "replace").strip()
            msg = f"解压 tar 归档失败（{archive_path}）：{err_txt}"
            if is_nested:
                raise ValueError(msg)
            err_exit(msg)
    elif kind == "zip":
        if shutil.which("unzip"):
            res = subprocess.run(
                ["unzip", "-qq", "-o", archive_path, "-d", dest_dir],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            if res.returncode not in (0, 1):
                err_txt = res.stderr.decode("utf-8", "replace").strip()
                msg = f"解压 zip/ipa/apk 失败（{archive_path}）：{err_txt}"
                if is_nested:
                    raise ValueError(msg)
                err_exit(msg)
        else:
            try:
                with zipfile.ZipFile(archive_path, "r") as zf:
                    zf.extractall(dest_dir)
            except (zipfile.BadZipFile, OSError, EOFError, zlib.error) as exc:
                msg = f"解压 zip/ipa/apk 失败（{archive_path}）：{exc}"
                if is_nested:
                    raise ValueError(msg)
                err_exit(msg)


def safe_rmtree(path):
    if not path or not os.path.exists(path):
        return
    for root, dirs, files in os.walk(path):
        for d in dirs:
            p = os.path.join(root, d)
            if not os.path.islink(p):
                try:
                    os.chmod(p, stat.S_IRWXU)
                except OSError:
                    pass
        for f in files:
            p = os.path.join(root, f)
            if not os.path.islink(p):
                try:
                    os.chmod(p, stat.S_IRUSR | stat.S_IWUSR)
                except OSError:
                    pass
    shutil.rmtree(path, ignore_errors=True)


def detect_target_kind(target):
    if not os.path.exists(target):
        err_exit(f"目标不存在：{target}")
    if os.path.isdir(target):
        return "dir"
    if not os.path.isfile(target):
        err_exit(f"目标既不是目录也不是常规文件：{target}")
    lower = target.lower()
    if lower.endswith((".tar.gz", ".tgz")):
        return "tar_gz"
    if lower.endswith((".zip", ".ipa", ".apk")):
        return "zip"
    if lower.endswith(".dmg"):
        return "dmg"
    err_exit(f"不支持的目标格式（仅支持 .tar.gz、.tgz、.zip、.ipa、.apk、.dmg 或目录）：{target}")


def detect_nested_archive_kind(rel_path):
    lower = rel_path.lower()
    if lower.endswith((".tar.gz", ".tgz")):
        return "tar_gz"
    if lower.endswith(".tar.bz2"):
        return "tar_bz2"
    if lower.endswith(".tar.xz"):
        return "tar_xz"
    if lower.endswith(".tar"):
        return "tar_plain"
    if lower.endswith((".zip", ".ipa", ".apk", ".jar")):
        return "zip"
    if lower.endswith(".dmg"):
        return "dmg"
    return None


def mount_or_extract_dmg(dmg_path, is_nested=False):
    """在 macOS 以 hdiutil 唯讀掛載 DMG，無 hdiutil 時改用 7zz/7z 解包；兩者皆無時拒絕放行。"""
    hdiutil = shutil.which("hdiutil")
    if hdiutil:
        mount_dir = make_temp_dir(prefix="release-audit-dmg.")
        res = subprocess.run(
            [hdiutil, "attach", "-nobrowse", "-readonly", "-mountpoint", mount_dir, dmg_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            err_txt = res.stderr.decode("utf-8", "replace").strip()
            safe_rmtree(mount_dir)
            msg = f"挂载 DMG 失败（{dmg_path}）：{err_txt}"
            if is_nested:
                raise ValueError(msg)
            err_exit(msg)
        return mount_dir, True

    seven_zip = shutil.which("7zz") or shutil.which("7z")
    if seven_zip:
        tmp_dir = make_temp_dir(prefix="release-audit-dmg.")
        res = subprocess.run(
            [seven_zip, "x", "-y", f"-o{tmp_dir}", dmg_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            err_txt = res.stderr.decode("utf-8", "replace").strip()
            safe_rmtree(tmp_dir)
            msg = f"解压 DMG 失败（{dmg_path}）：{err_txt}"
            if is_nested:
                raise ValueError(msg)
            err_exit(msg)
        return tmp_dir, False

    msg = f"发现 .dmg 安装包（{dmg_path}），但环境中未找到 hdiutil 或 7z，无法检查内部文件"
    if is_nested:
        raise ValueError(msg)
    err_exit(msg)


def detach_dmg(mount_dir):
    hdiutil = shutil.which("hdiutil")
    detached = False
    if hdiutil:
        res = subprocess.run(
            [hdiutil, "detach", mount_dir, "-quiet"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if res.returncode == 0:
            detached = True
        else:
            res2 = subprocess.run(
                [hdiutil, "detach", mount_dir, "-force", "-quiet"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            detached = res2.returncode == 0
    if detached:
        try:
            os.rmdir(mount_dir)
        except OSError:
            pass


def audit_tree_or_archive(target_label, fs_path, kind, rules, add_finding, prefix="", depth=0):
    """掃描單一目錄或封存檔，支援遞迴展開巢狀封存檔並以 prefix!<inner> 標示包內路徑。"""
    def qualify(rel):
        return f"{prefix}!{rel}" if prefix else rel

    tmp_dir = None
    dmg_mounted = False
    in_dmg = kind == "dmg"
    try:
        if kind == "dir":
            scan_root = fs_path
        elif kind == "dmg":
            is_nested = depth > 0
            if is_nested:
                try:
                    tmp_dir, dmg_mounted = mount_or_extract_dmg(fs_path, is_nested=True)
                except ValueError as exc:
                    add_finding(prefix or ".", "archive_error", f"嵌套 DMG 无法打开（{exc}）")
                    return
            else:
                tmp_dir, dmg_mounted = mount_or_extract_dmg(fs_path, is_nested=False)
            scan_root = tmp_dir
        else:
            is_nested = depth > 0
            if is_nested:
                try:
                    members = list_archive_members(fs_path, kind, is_nested=True)
                except ValueError as exc:
                    add_finding(prefix or ".", "archive_error", f"嵌套压缩包无法读取或包含非法路径（{exc}）")
                    return
            else:
                members = list_archive_members(fs_path, kind, is_nested=False)

            seen_dirs = set()
            for rel, is_dir, link_target, is_hard in members:
                parts = rel.split("/")
                for idx in range(1, len(parts)):
                    anc = "/".join(parts[:idx])
                    if anc not in seen_dirs:
                        seen_dirs.add(anc)
                        for fp, rid, reason in check_path_entry(anc, True, rules):
                            add_finding(qualify(fp), rid, reason)
                if is_dir:
                    if rel not in seen_dirs:
                        seen_dirs.add(rel)
                        for fp, rid, reason in check_path_entry(rel, True, rules):
                            add_finding(qualify(fp), rid, reason)
                else:
                    for fp, rid, reason in check_path_entry(rel, False, rules):
                        add_finding(qualify(fp), rid, reason)
                if link_target is not None:
                    for fp, rid, reason in check_symlink_target(rel, link_target, rules, is_hardlink=is_hard):
                        add_finding(qualify(fp), rid, reason)

            tmp_dir = make_temp_dir(prefix="release-audit.")
            if members:
                if is_nested:
                    try:
                        extract_archive(fs_path, kind, tmp_dir, is_nested=True)
                    except ValueError as exc:
                        add_finding(prefix or ".", "archive_error", f"嵌套压缩包解压失败（{exc}）")
                        return
                else:
                    extract_archive(fs_path, kind, tmp_dir, is_nested=False)
            scan_root = tmp_dir

        plain_sha_cache = {}

        def on_walk_error(err):
            bad_p = getattr(err, "filename", None) or ""
            rel_bad = safe_text(os.path.relpath(bad_p, scan_root).replace("\\", "/")) if bad_p else "."
            add_finding(qualify(rel_bad), "unreadable", f"无法访问目录（{err.strerror or err}）")

        for root, dirs, files in os.walk(scan_root, followlinks=False, onerror=on_walk_error):
            dirs.sort()
            files.sort()
            rel_root = os.path.relpath(root, scan_root)
            rel_root = "" if rel_root == "." else safe_text(rel_root.replace("\\", "/"))

            kept_dirs = []
            for d in dirs:
                full_d = os.path.join(root, d)
                d_safe = safe_text(d)
                rel_d = f"{rel_root}/{d_safe}" if rel_root else d_safe
                if in_dmg and not rel_root and d.lower() in DMG_FS_META_DIRS:
                    continue
                for fp, rid, reason in check_path_entry(rel_d, True, rules):
                    add_finding(qualify(fp), rid, reason)
                # 目錄模式下若子目錄本身為符號連結，亦須檢查其目標是否指向包外或含敏感字樣。
                if os.path.islink(full_d):
                    try:
                        link_target = os.readlink(full_d)
                    except OSError as exc:
                        add_finding(qualify(rel_d), "unreadable", f"无法读取符号链接目标（{exc.strerror or exc}）")
                    else:
                        for fp, rid, reason in check_symlink_target(
                            rel_d, link_target, rules, is_hardlink=False, in_dmg=in_dmg
                        ):
                            add_finding(qualify(fp), rid, reason)
                    continue
                if d_safe.lower() == "__macosx" and not rel_root:
                    continue
                kept_dirs.append(d)
            dirs[:] = kept_dirs

            for f in files:
                full = os.path.join(root, f)
                f_safe = safe_text(f)
                rel_f = f"{rel_root}/{f_safe}" if rel_root else f_safe
                for fp, rid, reason in check_path_entry(rel_f, False, rules):
                    add_finding(qualify(fp), rid, reason)

                if os.path.islink(full):
                    try:
                        link_target = os.readlink(full)
                    except OSError as exc:
                        add_finding(qualify(rel_f), "unreadable", f"无法读取符号链接目标（{exc.strerror or exc}）")
                        continue
                    for fp, rid, reason in check_symlink_target(
                        rel_f, link_target, rules, is_hardlink=False, in_dmg=in_dmg
                    ):
                        add_finding(qualify(fp), rid, reason)
                    continue

                nested_kind = detect_nested_archive_kind(rel_f)
                if nested_kind is not None and not is_under_skipped_meta_dir(rel_f):
                    if depth >= MAX_ARCHIVE_DEPTH:
                        add_finding(qualify(rel_f), "archive_error", f"嵌套压缩包层级超过上限（>{MAX_ARCHIVE_DEPTH}），拒绝放行")
                    else:
                        audit_tree_or_archive(
                            target_label,
                            full,
                            nested_kind,
                            rules,
                            add_finding,
                            prefix=qualify(rel_f),
                            depth=depth + 1,
                        )
                    continue

                for fp, rid, reason in scan_file_content(target_label, full, rel_f, rules, plain_sha_cache):
                    add_finding(qualify(fp), rid, reason)
    finally:
        if tmp_dir is not None:
            if dmg_mounted:
                detach_dmg(tmp_dir)
            else:
                safe_rmtree(tmp_dir)


def audit_target(target, rules, all_findings, used_allows):
    kind = detect_target_kind(target)
    seen = set()
    logged_allows = set()
    allow_overrides = rules["allow_overrides"]

    def matched_allow_key(rel_path, rule_id):
        if not allow_overrides:
            return None
        if (rel_path, rule_id) in allow_overrides:
            return (rel_path, rule_id)
        if rule_id.startswith("extra_deny:") and (rel_path, "extra_deny") in allow_overrides:
            return (rel_path, "extra_deny")
        return None

    def add_finding(rel_path, rule_id, reason):
        akey_matched = matched_allow_key(rel_path, rule_id)
        if akey_matched is not None:
            used_allows.add(akey_matched)
            akey = (rel_path, rule_id, reason)
            if akey not in logged_allows:
                logged_allows.add(akey)
                sys.stderr.write(f"已按 RELEASE_AUDIT_ALLOW 放行：{target}:{rel_path}:{rule_id}（{reason}）\n")
            return
        key = (rel_path, reason)
        if key not in seen:
            seen.add(key)
            all_findings.append((target, rel_path, reason))

    audit_tree_or_archive(target, target, kind, rules, add_finding, prefix="", depth=0)


def main():
    def _handle_sig(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, _handle_sig)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, _handle_sig)

    try:
        rules_path = sys.argv[1]
        extra_rules_path = sys.argv[2]
        targets = sys.argv[3:]
        if not targets:
            err_exit("请至少指定一个安装包文件或目录。")
        rules = compile_rules(rules_path, extra_rules_path)

        for t in targets:
            detect_target_kind(t)

        used_allows = set()
        for t in targets:
            audit_target(t, rules, _PARTIAL_FINDINGS, used_allows)

        unused_allows = sorted(rules["allow_overrides"] - used_allows)
        for rel, rid in unused_allows:
            sys.stderr.write(
                f"提示：RELEASE_AUDIT_ALLOW 中的放行项未命中任何问题：{rel}:{rid}（路径仅支持精确字面匹配，不支持通配符）\n"
            )

        if _PARTIAL_FINDINGS:
            flush_partial_findings()
            sys.exit(1)

        sys.stdout.write(f"审计通过：共检查 {len(targets)} 个目标，发现 0 项问题\n")
        sys.exit(0)
    except SystemExit:
        raise
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as exc:
        err_exit(f"审计执行发生未预期错误：{exc}")
    finally:
        if _BROTLI_HELPER is not None:
            _BROTLI_HELPER.close()


if __name__ == "__main__":
    main()
PY
