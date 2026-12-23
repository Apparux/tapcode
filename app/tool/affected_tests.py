#!/usr/bin/env python3
"""依 Dart 的 import／export／part 依賴關係，由改動檔案反查受影響的 Flutter 測試檔。

用法：
  python3 app/tool/affected_tests.py --base main
  python3 app/tool/affected_tests.py --base <rev1> --head <rev2>
  python3 app/tool/affected_tests.py --files app/lib/pages/sidebar.dart
  python3 app/tool/affected_tests.py --base main --json

模式（mode）：
  - none   ：改動不涉及 app/、plugins/、themes/（純 app/AGENTS.md 亦忽略），不需跑測試
  - subset ：可精準挑出受影響的測試檔清單（路徑相對 app/，例如 test/team_page_test.dart）
  - all    ：改動涉及全域檔（pubspec、analysis_options、共用測試輔助、主題／字型、外掛等），退回整套
"""

import argparse
from collections import defaultdict, deque
import json
import os
from pathlib import Path
import posixpath
import re
import subprocess
import sys

# 改動這些明確檔案或前綴時，直接退回整套測試。
GLOBAL_EXACT_FILES = {
    "app/pubspec.yaml": "依赖与资源清单变动",
    "app/pubspec.lock": "依赖锁定文件变动",
    "app/analysis_options.yaml": "静态分析规则变动",
    "app/sdk-version.env": "Flutter SDK 版本配置变动",
    "app/tool/test_all.dart": "整套测试入口工具变动",
    "app/tool/test_all.sh": "整套测试脚本变动",
    "app/tool/test_all_group.dart": "整套测试分组辅助变动",
    "app/tool/test_all_exclude.txt": "整套测试排除清单变动",
    "app/test/flutter_test_config.dart": "全局测试配置变动",
}

GLOBAL_PREFIXES = (
    ("app/lib/theme/", "主题或字体代码变动"),
    ("app/assets/fonts/", "字体资源变动"),
    ("app/assets/", "应用资源变动"),
    ("themes/", "内置主题目录变动"),
    ("plugins/", "内置插件目录变动"),
)

# 純說明或與 Linux Flutter 測試無關的路徑（仍在 app/ 下但不影響 flutter test）。
NON_TEST_AFFECTING_FILES = {
    "app/AGENTS.md",
    "app/README.md",
    "app/.gitignore",
    "app/.metadata",
}

# 不由 `flutter test` 直接執行的原生殼層、簽章公鑰與平台建置腳本：
# 預設不影響 Flutter 單元／元件測試（找不到測試引用時選零個測試、不退回整套），
# 但若有 Dart 測試在程式碼字串常值中讀取其路徑或檔名，會只選出那些測試並寫入 reasons。
NATIVE_OR_SIGNING_PREFIXES = (
    "app/signing/",
    "app/macos/",
    "app/ios/",
    "app/android/",
    "app/windows/",
    "app/linux/",
)

PLATFORM_BUILD_SCRIPTS = {
    "app/build-macos.sh",
    "app/build-ipa.sh",
    "app/build-apk.sh",
    "app/build-web.sh",
    "app/check-sdk.sh",
    "app/unregister-app.sh",
}

NATIVE_INTERP_HINTS = (
    "signing/",
    "macos/",
    "ios/",
    "android/",
    "windows/",
    "linux/",
    ".plist",
    ".entitlements",
    ".pbxproj",
    ".xcconfig",
    ".swift",
    ".xml",
    ".kt",
    ".gradle",
    ".kts",
    ".cpp",
    ".h",
    ".cmake",
    ".rc",
    ".sh",
    ".sha256",
    "Manifest",
)

# Dart 編譯單元指令：僅匹配行首的 import / export / part / part of（含多行與條件匯入），
# 避免把程式碼中的變數名（如 var part = ...;）誤認為指令。
DIRECTIVE_RE = re.compile(
    r"^[ \t]*(import|export|part\s+of|part)\s+([^;]+);",
    re.MULTILINE | re.DOTALL,
)
STRING_URI_RE = re.compile(r"""(['"])([^'"\n]+)\1""")
PKG_NAME_RE = re.compile(r"^\s*name\s*:\s*([a-zA-Z0-9_]+)\s*$", re.MULTILINE)
ALNUM_RE = re.compile(r"[A-Za-z0-9]")


def strip_dart_comments(text):
    """以單次掃描移除 Dart 行註解與可巢狀區塊註解，保留字串常值與換行對齊。"""
    n = len(text)
    i = 0
    out = []
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "/":
                nl = text.find("\n", i + 2)
                if nl == -1:
                    break
                out.append("\n")
                i = nl + 1
                continue
            if nxt == "*":
                end = _skip_block_comment(text, i)
                newlines = text.count("\n", i, end)
                out.append("\n" * newlines if newlines else " ")
                i = end
                continue
        if ch in ("'", '"'):
            is_raw = i > 0 and text[i - 1] == "r" and (i < 2 or not (text[i - 2].isalnum() or text[i - 2] == "_"))
            end, _ = _scan_dart_string(text, i, is_raw)
            out.append(text[i:end])
            i = end
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def read_package_name(repo_root):
    pubspec = repo_root / "app" / "pubspec.yaml"
    if not pubspec.is_file():
        return "tap_code"
    match = PKG_NAME_RE.search(pubspec.read_text(encoding="utf-8", errors="replace"))
    return match.group(1) if match else "tap_code"


def normalize_rel(path_str):
    p = path_str.replace("\\", "/").strip()
    while p.startswith("./"):
        p = p[2:]
    return posixpath.normpath(p)


def resolve_dart_uri(source_rel, uri, pkg_name):
    """將 Dart directive URI 解析為相對 repo_root 的路徑（如 app/lib/... 或 app/test/...）。"""
    if not uri or uri.startswith("dart:"):
        return None
    if uri.startswith("package:"):
        rest = uri[len("package:") :]
        prefix = f"{pkg_name}/"
        if not rest.startswith(prefix):
            return None
        return posixpath.normpath(f"app/lib/{rest[len(prefix):]}")
    if "://" in uri:
        return None
    parent = posixpath.dirname(source_rel)
    resolved = posixpath.normpath(posixpath.join(parent, uri))
    if resolved.startswith(".."):
        return None
    return resolved


def parse_dart_directives(file_path, rel_path, pkg_name):
    """解析單一 Dart 檔的所有站內相依：回傳 (deps, part_targets, part_of_targets)。"""
    try:
        text = file_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return set(), set(), set()
    cleaned = strip_dart_comments(text)
    deps = set()
    part_targets = set()
    part_of_targets = set()
    for match in DIRECTIVE_RE.finditer(cleaned):
        kind = " ".join(match.group(1).split())
        body = match.group(2)
        for uri_match in STRING_URI_RE.finditer(body):
            target = resolve_dart_uri(rel_path, uri_match.group(2), pkg_name)
            if not target:
                continue
            deps.add(target)
            if kind == "part":
                part_targets.add(target)
            elif kind == "part of":
                part_of_targets.add(target)
    return deps, part_targets, part_of_targets


def scan_dart_files(repo_root):
    """列出 app/lib 與 app/test 下所有 Dart 檔（排除臨時合成入口 _test_all_*.dart）。"""
    dart_files = []
    for sub in ("app/lib", "app/test"):
        base = repo_root / sub
        if not base.is_dir():
            continue
        for root_dir, _dirs, files in os.walk(base):
            for name in files:
                if not name.endswith(".dart"):
                    continue
                if sub == "app/test" and name.startswith("_test_all_"):
                    continue
                full = Path(root_dir) / name
                rel = full.relative_to(repo_root).as_posix()
                dart_files.append((rel, full))
    dart_files.sort(key=lambda item: item[0])
    return dart_files


def build_reverse_graph(repo_root, pkg_name):
    """建立反向依賴圖 rev[dep] -> set(dependents)、part 宿主表與所有現存測試檔集合。"""
    dart_files = scan_dart_files(repo_root)
    rev = defaultdict(set)
    part_owners = defaultdict(set)
    all_tests = []
    test_contents = {}
    for rel, full in dart_files:
        if rel.startswith("app/test/") and rel.endswith("_test.dart"):
            all_tests.append(rel)
            try:
                test_contents[rel] = full.read_text(encoding="utf-8", errors="replace")
            except OSError:
                test_contents[rel] = ""
        deps, part_targets, part_of_targets = parse_dart_directives(full, rel, pkg_name)
        for target in deps:
            # target 改動會影響 rel
            rev[target].add(rel)
        for part_file in part_targets:
            part_owners[part_file].add(rel)
        for owner in part_of_targets:
            # part 與主 library 屬同一編譯單元，雙向相依
            rev[rel].add(owner)
            part_owners[rel].add(owner)
    return rev, part_owners, set(all_tests), test_contents


def _scan_dart_string(text, i, is_raw):
    """從字串起始引號位置掃描一個完整的 Dart 字串常值。

    正確處理單／雙／三引號、raw 字串、反斜線跳脫，以及 ${...} 內含巢狀大括號與引號的插值表達式。
    回傳 (next_index, segments)，segments 為文字片段(str)與插值佔位(None)組成的清單。
    """
    n = len(text)
    q = text[i]
    if text[i : i + 3] == q * 3:
        delim = q * 3
        i += 3
    else:
        delim = q
        i += 1
    dlen = len(delim)
    segments = []
    buf = []

    def flush():
        if buf:
            segments.append("".join(buf))
            buf.clear()

    while i < n:
        if text[i : i + dlen] == delim:
            flush()
            return i + dlen, segments
        ch = text[i]
        if not is_raw and ch == "\\":
            if i + 1 < n:
                buf.append(text[i + 1])
                i += 2
            else:
                i += 1
            continue
        if not is_raw and ch == "$":
            if i + 1 < n and text[i + 1] == "{":
                flush()
                segments.append(None)
                i += 2
                depth = 1
                while i < n and depth > 0:
                    c = text[i]
                    if c in ("'", '"'):
                        raw_inner = i > 0 and text[i - 1] == "r" and (i < 2 or not (text[i - 2].isalnum() or text[i - 2] == "_"))
                        i, _ = _scan_dart_string(text, i, raw_inner)
                        continue
                    if c == "/" and i + 1 < n and text[i + 1] == "/":
                        nl = text.find("\n", i + 2)
                        i = n if nl == -1 else nl + 1
                        continue
                    if c == "/" and i + 1 < n and text[i + 1] == "*":
                        i = _skip_block_comment(text, i)
                        continue
                    if c == "{":
                        depth += 1
                    elif c == "}":
                        depth -= 1
                    i += 1
                continue
            if i + 1 < n and (text[i + 1].isalpha() or text[i + 1] == "_"):
                flush()
                segments.append(None)
                i += 2
                while i < n and (text[i].isalnum() or text[i] == "_"):
                    i += 1
                continue
        buf.append(ch)
        i += 1
    flush()
    return n, segments


def _skip_block_comment(text, i):
    """跳過 Dart 可巢狀的 /* ... */ 區塊註解。"""
    n = len(text)
    i += 2
    depth = 1
    while i < n and depth > 0:
        if text[i : i + 2] == "/*":
            depth += 1
            i += 2
        elif text[i : i + 2] == "*/":
            depth -= 1
            i += 2
        else:
            i += 1
    return i


def extract_resource_patterns(text):
    """從 Dart 測試原始碼中提取所有引用 goldens/ 或 fixtures/ 的字串樣式。

    回傳 (exact_strings, specific_regexes, generic_regexes)。
    檔名段落去除尾端副檔名後不含任何固定英數字元者歸為 generic_regexes（例如
    'goldens/$name.png'、'test/fixtures/$name.png'）：有其他具體引用時仍一併納入候選，
    只有「全部都是泛用配中」或無配中時才退回整套。
    """
    n = len(text)
    i = 0
    exact_strings = []
    specific_regexes = []
    generic_regexes = []
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "/":
                nl = text.find("\n", i + 2)
                i = n if nl == -1 else nl + 1
                continue
            if nxt == "*":
                i = _skip_block_comment(text, i)
                continue
        if ch in ("'", '"'):
            is_raw = i > 0 and text[i - 1] == "r" and (i < 2 or not (text[i - 2].isalnum() or text[i - 2] == "_"))
            i, segs = _scan_dart_string(text, i, is_raw)
            if not segs:
                continue
            literal_joined = "".join(s for s in segs if s is not None)
            if "goldens/" not in literal_joined and "fixtures/" not in literal_joined:
                continue
            if all(s is not None for s in segs):
                exact_strings.append(literal_joined)
                continue
            # 依最後一個 '/' 之後的檔名段落判定具體或泛用：扣除固定副檔名後含英數字元者為具體樣式。
            fname_segs = []
            for seg in reversed(segs):
                if seg is None:
                    fname_segs.append(None)
                else:
                    if "/" in seg:
                        tail = seg.rsplit("/", 1)[1]
                        if tail:
                            fname_segs.append(tail)
                        break
                    fname_segs.append(seg)
            fname_segs.reverse()
            fixed_parts = []
            for idx, seg in enumerate(fname_segs):
                if seg is None:
                    continue
                part = seg
                if idx == len(fname_segs) - 1:
                    part = re.sub(r"\.[A-Za-z0-9]+$", "", part)
                fixed_parts.append(part)
            is_specific = bool(ALNUM_RE.search("".join(fixed_parts)))
            pat_parts = []
            for seg in segs:
                if seg is None:
                    pat_parts.append("[^/]+")
                else:
                    pat_parts.append(re.escape(seg))
            pattern_str = "".join(pat_parts)
            # 相容同時從 'test/' 或從 'goldens/'/'fixtures/' 起算的相對路徑。
            compiled = re.compile(f"(?:^|/){pattern_str}$")
            if is_specific:
                specific_regexes.append(compiled)
            else:
                generic_regexes.append(compiled)
            continue
        i += 1
    return exact_strings, specific_regexes, generic_regexes


def resource_pattern_matches(patterns, sub_rel, app_rel, basename):
    """比對測試檔提取出的資源樣式，回傳 'specific'、'generic' 或 None。"""
    exact_strings, specific_regexes, generic_regexes = patterns
    for s in exact_strings:
        if s == sub_rel or s == app_rel or s.endswith(f"/{sub_rel}") or s.endswith(f"/{basename}") or s == basename:
            return "specific"
    for rx in specific_regexes:
        if rx.search(sub_rel) or rx.search(app_rel):
            return "specific"
    for rx in generic_regexes:
        if rx.search(sub_rel) or rx.search(app_rel):
            return "generic"
    return None


def _strip_leading_rel_prefix(path_str):
    """正規化測試字串中的路徑：統一使用 '/' 並剝除前導 '/'、'./' 與 '../'。"""
    p = path_str.replace("\\", "/")
    while True:
        if p.startswith("./"):
            p = p[2:]
        elif p.startswith("../"):
            p = p[3:]
        elif p.startswith("/"):
            p = p[1:]
        else:
            break
    return p


def extract_native_ref_patterns(text):
    """從 Dart 測試原始碼中提取可能引用原生檔、公鑰或平台建置腳本的字串常值。

    與 extract_resource_patterns 採用相同詞法掃描（自動跳過 // 與可巢狀 /* ... */ 註解），
    避免註解中的說明文字誤觸發測試；回傳 (exact_refs_set, interp_regexes)。
    """
    n = len(text)
    i = 0
    exact_refs = set()
    interp_regexes = []
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "/":
                nl = text.find("\n", i + 2)
                i = n if nl == -1 else nl + 1
                continue
            if nxt == "*":
                i = _skip_block_comment(text, i)
                continue
        if ch in ("'", '"'):
            is_raw = i > 0 and text[i - 1] == "r" and (i < 2 or not (text[i - 2].isalnum() or text[i - 2] == "_"))
            i, segs = _scan_dart_string(text, i, is_raw)
            if not segs:
                continue
            if all(s is not None for s in segs):
                joined = "".join(segs)
                if not joined or "\n" in joined or "\r" in joined:
                    continue
                norm = _strip_leading_rel_prefix(joined)
                if norm:
                    exact_refs.add(norm)
                continue
            literal_joined = "".join(s for s in segs if s is not None)
            if "\n" in literal_joined or "\r" in literal_joined:
                continue
            if not any(hint in literal_joined for hint in NATIVE_INTERP_HINTS):
                continue
            # 防止過度泛用的插值樣式（如 '$name.sh'、'$x.xml'）誤配所有同副檔名原生檔：
            # 要求檔名段扣除副檔名後含固定英數字元（如 'build-$p.sh'），或具備至少兩層固定原生目錄前綴（如 'macos/Runner/$f.entitlements'）。
            fname_segs = []
            for seg in reversed(segs):
                if seg is None:
                    fname_segs.append(None)
                else:
                    s_norm = seg.replace("\\", "/")
                    if "/" in s_norm:
                        tail = s_norm.rsplit("/", 1)[1]
                        if tail:
                            fname_segs.append(tail)
                        break
                    fname_segs.append(s_norm)
            fname_segs.reverse()
            fixed_fname = []
            for fidx, seg in enumerate(fname_segs):
                if seg is None:
                    continue
                part = re.sub(r"\.[A-Za-z0-9]+$", "", seg) if fidx == len(fname_segs) - 1 else seg
                fixed_fname.append(part)
            has_specific_fname = bool(ALNUM_RE.search("".join(fixed_fname)))
            has_deep_native_dir = bool(
                re.search(r"(?:^|/)(?:signing|macos|ios|android|windows|linux)/[^/]+/", literal_joined.replace("\\", "/"))
            )
            if not has_specific_fname and not has_deep_native_dir:
                continue
            # 組裝插值路徑正則：開頭插值緊接 '/'（如 '$root/macos/Runner/Info.plist'）允許多層前綴，
            # 其餘插值位限定單一檔名／目錄段 [^/]+，避免跨目錄誤配。
            pat_parts = []
            for idx, seg in enumerate(segs):
                if seg is None:
                    if idx == 0 and len(segs) > 1 and isinstance(segs[1], str) and segs[1].startswith("/"):
                        pat_parts.append("(?:.+/)?")
                    else:
                        pat_parts.append("[^/]+")
                else:
                    part = seg.replace("\\", "/")
                    if idx == 1 and segs[0] is None and part.startswith("/"):
                        part = part[1:]
                    pat_parts.append(re.escape(part))
            pattern_str = "".join(pat_parts)
            if pattern_str.startswith("(?:.+/)?"):
                compiled = re.compile(f"^{pattern_str}$")
            else:
                compiled = re.compile(f"(?:^|/){pattern_str}$")
            interp_regexes.append(compiled)
            continue
        i += 1
    return exact_refs, interp_regexes


def is_native_or_build_path(rel):
    return rel in PLATFORM_BUILD_SCRIPTS or rel.startswith(NATIVE_OR_SIGNING_PREFIXES)


def native_ref_matches(patterns, repo_rel):
    """比對測試檔提取出的原生引用樣式是否命中 repo_rel（如 app/macos/Runner/Info.plist）。"""
    exact_refs, interp_regexes = patterns
    parts = repo_rel.split("/")
    basename = parts[-1]
    # 帶路徑的字串必須精確匹配 repo_rel 的路徑元件後綴（如 'macos/Runner/Info.plist' 不會誤配 ios/Runner/Info.plist）；
    # 純檔名（不含 '/'）要求長度 >= 3，避免極短檔名與普通單字元字串碰撞。
    for idx in range(len(parts)):
        suffix = "/".join(parts[idx:])
        if idx == len(parts) - 1 and len(basename) < 3:
            continue
        if suffix in exact_refs:
            return True
    app_rel = repo_rel[len("app/") :] if repo_rel.startswith("app/") else repo_rel
    for rx in interp_regexes:
        if rx.search(repo_rel) or rx.search(app_rel):
            return True
    return False


def is_relevant_repo_path(rel):
    if rel in NON_TEST_AFFECTING_FILES:
        return False
    return rel.startswith("app/") or rel.startswith("plugins/") or rel.startswith("themes/")


def check_global_fallback(rel):
    if rel in GLOBAL_EXACT_FILES:
        return f"{rel}（{GLOBAL_EXACT_FILES[rel]}）"
    for prefix, reason in GLOBAL_PREFIXES:
        if rel.startswith(prefix):
            return f"{rel}（{reason}）"
    # app/test/ 底下所有非 *_test.dart 的 Dart 共用輔助檔，改動時退回整套。
    if rel.startswith("app/test/") and rel.endswith(".dart") and not rel.endswith("_test.dart"):
        return f"{rel}（app/test 共用辅助文件变动）"
    return None


def git_changed_files(repo_root, base_rev, head_rev=None):
    changed = set()
    if head_rev:
        cmd = ["git", "-C", str(repo_root), "diff", "--name-only", "--no-renames", base_rev, head_rev]
        out = subprocess.check_output(cmd, text=True)
        for line in out.splitlines():
            if line.strip():
                changed.add(normalize_rel(line))
    else:
        # 比較 base_rev 與目前工作樹（包含已提交與未提交改動），再補未追蹤檔案。
        out = subprocess.check_output(
            ["git", "-C", str(repo_root), "diff", "--name-only", "--no-renames", base_rev], text=True
        )
        for line in out.splitlines():
            if line.strip():
                changed.add(normalize_rel(line))
        untracked = subprocess.check_output(
            ["git", "-C", str(repo_root), "ls-files", "--others", "--exclude-standard"], text=True
        )
        for line in untracked.splitlines():
            if line.strip():
                changed.add(normalize_rel(line))
    return sorted(changed)


def select_affected_tests(repo_root, changed_files, direct=False):
    changed_norm = sorted({normalize_rel(p) for p in changed_files if p and normalize_rel(p) != "."})
    relevant = [p for p in changed_norm if is_relevant_repo_path(p)]
    if not relevant:
        return {
            "mode": "none",
            "changed": changed_norm,
            "relevant": [],
            "tests": [],
            "reasons": {},
            "fallback_reasons": [],
        }

    fallback_reasons = []
    for rel in relevant:
        fb = check_global_fallback(rel)
        if fb:
            fallback_reasons.append(fb)

    if fallback_reasons:
        return {
            "mode": "all",
            "changed": changed_norm,
            "relevant": relevant,
            "tests": [],
            "reasons": {},
            "fallback_reasons": fallback_reasons,
        }

    pkg_name = read_package_name(repo_root)
    rev, part_owners, existing_tests, test_contents = build_reverse_graph(repo_root, pkg_name)

    # BFS 記錄每個受影響節點的最短觸發鏈（direct=True 時只展開一層直接引用它的測試檔）。
    visited_chain = {}
    queue = deque()

    def seed(node, chain):
        if node not in visited_chain:
            visited_chain[node] = chain
            queue.append(node)

    asset_unmatched = []
    resource_pattern_cache = {}
    native_ref_cache = {}
    for rel in relevant:
        if rel.startswith("app/lib/") and rel.endswith(".dart"):
            seed(rel, [rel])
        elif rel.startswith("app/test/") and rel.endswith("_test.dart"):
            seed(rel, [rel])
        elif rel.startswith("app/test/goldens/") or rel.startswith("app/test/fixtures/"):
            # 比對測試檔中是否引用該截圖／fixture（含正確解析括號與引號的 Dart 插值）：
            # 泛用寫法配中時仍將該測試納入候選，只有完全沒有具體引用（全為泛用配中或無配中）時才退回整套。
            sub_rel = rel[len("app/test/") :]
            app_rel = rel[len("app/") :]
            basename = posixpath.basename(rel)
            matched_specific = False
            matched_generic = []
            for test_rel, content in test_contents.items():
                if test_rel not in resource_pattern_cache:
                    resource_pattern_cache[test_rel] = extract_resource_patterns(content)
                kind = resource_pattern_matches(resource_pattern_cache[test_rel], sub_rel, app_rel, basename)
                if kind == "specific":
                    seed(test_rel, [rel, test_rel])
                    matched_specific = True
                elif kind == "generic":
                    matched_generic.append(test_rel)
            if matched_specific:
                for test_rel in matched_generic:
                    seed(test_rel, [rel, test_rel])
            elif matched_generic:
                asset_unmatched.append(f"{rel}（仅存在泛用样式引用，无具体引用）")
            else:
                asset_unmatched.append(f"{rel}（未找到具体引用此测试资源的文件）")
        elif is_native_or_build_path(rel):
            # 簽章公鑰、各平台原生殼層與平台建置腳本不直接由 flutter test 執行：
            # 僅在測試檔程式碼字串常值明確引用其路徑或檔名時納入該測試並記錄 reasons；找不到引用時選零個測試，不退回整套。
            parts = rel.split("/")
            basename = parts[-1]
            top_dir_hint = f"{parts[1]}/" if len(parts) >= 3 else ""
            dot = basename.rfind(".")
            ext_hint = basename[dot:] if dot > 0 else ""
            for test_rel, content in test_contents.items():
                # C 層級快速預篩：純檔名／路徑後綴必含 basename；插值正則必含所屬原生目錄或副檔名，皆不存在時可跳過詞法掃描。
                if (
                    basename not in content
                    and (not top_dir_hint or top_dir_hint not in content)
                    and (not ext_hint or ext_hint not in content)
                ):
                    continue
                if test_rel not in native_ref_cache:
                    native_ref_cache[test_rel] = extract_native_ref_patterns(content)
                if native_ref_matches(native_ref_cache[test_rel], rel):
                    seed(test_rel, [rel, test_rel])
        elif rel.startswith(("app/web/", "app/test_driver/", "app/integration_test/")):
            # 網頁入口／整合測試與 Linux flutter test 無直接相依，不強制觸發整套。
            continue
        elif rel.endswith(".sh") or rel.endswith(".md") or rel.startswith("app/tool/"):
            continue
        else:
            asset_unmatched.append(f"{rel}（无法静态判定测试影响范围）")

    if asset_unmatched:
        return {
            "mode": "all",
            "changed": changed_norm,
            "relevant": relevant,
            "tests": [],
            "reasons": {},
            "fallback_reasons": asset_unmatched,
        }

    if direct:
        # 僅查一層直接 import／export／part 改動檔的測試檔，加上改動到的測試檔本身。
        # 若改動的是 part of 檔，測試檔無法直接 import part，須先對應至所屬主 library（同一編譯單元）再查一層。
        seeds = list(queue)
        expanded = []
        for cur in seeds:
            cur_chain = visited_chain[cur]
            expanded.append((cur, cur_chain))
            for owner in sorted(part_owners.get(cur, ())):
                if owner not in visited_chain:
                    visited_chain[owner] = cur_chain + [owner]
                    expanded.append((owner, visited_chain[owner]))
        for cur, cur_chain in expanded:
            for nxt in sorted(rev.get(cur, ())):
                if nxt in existing_tests and nxt not in visited_chain:
                    visited_chain[nxt] = cur_chain + [nxt]
    else:
        while queue:
            cur = queue.popleft()
            cur_chain = visited_chain[cur]
            for nxt in sorted(rev.get(cur, ())):
                if nxt not in visited_chain:
                    visited_chain[nxt] = cur_chain + [nxt]
                    queue.append(nxt)

    selected = {}
    for node, chain in visited_chain.items():
        if node in existing_tests:
            app_rel = node[len("app/") :]
            selected[app_rel] = chain

    sorted_tests = sorted(selected.keys())
    return {
        "mode": "subset",
        "changed": changed_norm,
        "relevant": relevant,
        "tests": sorted_tests,
        "reasons": {k: selected[k] for k in sorted_tests},
        "fallback_reasons": [],
    }


def main():
    parser = argparse.ArgumentParser(description="依 Dart 依賴圖反查受影響的 Flutter 測試檔")
    parser.add_argument("--root", default=None, help="倉庫根目錄（預設由腳本位置自動推算）")
    parser.add_argument("--base", default=None, help="比對基準 git 提交（例如 main）")
    parser.add_argument("--head", default=None, help="比對目標 git 提交（省略時為目前工作樹含未追蹤檔）")
    parser.add_argument("--files", nargs="*", default=None, help="直接指定改動檔案路徑（相對倉庫根目錄）")
    parser.add_argument("positional_files", nargs="*", help="直接指定改動檔案路徑（等同 --files）")
    parser.add_argument("--files-from", default=None, help="從檔案讀取改動清單（一行一個，或 -z 時以 NUL 分隔）")
    parser.add_argument("-z", "--null", action="store_true", help="--files-from 以 NUL 分隔")
    parser.add_argument("--direct", action="store_true", help="只列出直接 import／export／part 改動檔的測試檔（一層）與改動到的測試檔本身")
    parser.add_argument("--json", action="store_true", help="以 JSON 格式輸出結果")
    args = parser.parse_args()

    repo_root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[2]

    changed = []
    if args.files is not None:
        changed.extend(args.files)
    if args.positional_files:
        changed.extend(args.positional_files)
    if args.files_from:
        raw = Path(args.files_from).read_bytes()
        if args.null:
            changed.extend(p.decode("utf-8", errors="replace") for p in raw.split(b"\x00") if p)
        else:
            changed.extend(line.strip() for line in raw.decode("utf-8", errors="replace").splitlines() if line.strip())
    if args.base:
        changed.extend(git_changed_files(repo_root, args.base, args.head))
    if args.files is None and not args.positional_files and not args.files_from and not args.base:
        parser.error("必须提供 --base、--files、--files-from 或改动文件路径")

    result = select_affected_tests(repo_root, changed, direct=args.direct)
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return

    mode = result["mode"]
    print(f"模式：{mode}")
    print(f"相关改动文件：{len(result['relevant'])} 个")
    if mode == "none":
        print("改动不涉及 app/、plugins/、themes/，无需运行 Flutter 测试。")
        return
    if mode == "all":
        print("已退回整套测试，原因：")
        for reason in result["fallback_reasons"]:
            print(f"  - {reason}")
        return
    print(f"已选出受影响测试文件：{len(result['tests'])} 个")
    for test_rel in result["tests"]:
        chain = " -> ".join(result["reasons"][test_rel])
        print(f"  - {test_rel}  ({chain})")


if __name__ == "__main__":
    main()
