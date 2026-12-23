//! 審查報告檔案讀取與固定格式結論行解析。

use anyhow::{bail, Result};
use std::io::Read;
use std::path::{Path, PathBuf};

/// 單份審查報告允許讀取的位元組上限（64 KiB）。
pub(crate) const MAX_REPORT_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ParsedVerdict {
    pub verdict: &'static str,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
}

/// 依專案目錄解析審查報告路徑：絕對路徑原樣使用，相對路徑相對於專案目錄。
pub(crate) fn resolve_report_path(project_dir: Option<&str>, raw: &str) -> PathBuf {
    let path = Path::new(raw);
    if path.is_absolute() {
        return path.to_path_buf();
    }
    match project_dir {
        Some(dir) => Path::new(dir).join(path),
        None => path.to_path_buf(),
    }
}

/// CLI 端將相對報告路徑展開為絕對路徑，避免後端程序與呼叫端工作目錄不同而找不到檔案。
pub(crate) fn absolutize_cli_report_path(raw: Option<&str>) -> Option<String> {
    let trimmed = raw.map(str::trim).filter(|s| !s.is_empty())?;
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Some(trimmed.to_string());
    }
    let path = Path::new(trimmed);
    if path.is_absolute() {
        return Some(trimmed.to_string());
    }
    match std::env::current_dir() {
        Ok(cwd) => Some(cwd.join(path).to_string_lossy().into_owned()),
        Err(_) => Some(trimmed.to_string()),
    }
}

/// 安全讀取審查報告：僅接受一般檔案、不超過 64 KiB、嚴格 UTF-8。
pub(crate) fn read_report_file(path: &Path) -> Result<String> {
    let display = path.display();
    let meta = std::fs::metadata(path).map_err(|err| match err.kind() {
        std::io::ErrorKind::NotFound => anyhow::anyhow!("找不到审查报告：{display}"),
        std::io::ErrorKind::PermissionDenied => anyhow::anyhow!("无权读取审查报告：{display}"),
        _ => anyhow::anyhow!("无法读取审查报告 {display}：{err}"),
    })?;
    if !meta.is_file() {
        bail!("审查报告 {display} 不是常规文件，无法读取");
    }
    if meta.len() > MAX_REPORT_BYTES {
        bail!("审查报告 {display} 超过 64 KB 上限，无法读取");
    }
    let file = std::fs::File::open(path)
        .map_err(|err| anyhow::anyhow!("无法读取审查报告 {display}：{err}"))?;
    let opened_meta = file
        .metadata()
        .map_err(|err| anyhow::anyhow!("无法读取审查报告 {display}：{err}"))?;
    if !opened_meta.is_file() {
        bail!("审查报告 {display} 不是常规文件，无法读取");
    }
    let mut buf = Vec::with_capacity(opened_meta.len().min(MAX_REPORT_BYTES) as usize);
    file.take(MAX_REPORT_BYTES + 1)
        .read_to_end(&mut buf)
        .map_err(|err| anyhow::anyhow!("无法读取审查报告 {display}：{err}"))?;
    if buf.len() as u64 > MAX_REPORT_BYTES {
        bail!("审查报告 {display} 超过 64 KB 上限，无法读取");
    }
    String::from_utf8(buf)
        .map_err(|_| anyhow::anyhow!("审查报告 {display} 不是有效的 UTF-8 文本，无法读取"))
}

/// 格式化附在返工派工正文後的審查報告段落。
pub(crate) fn format_attached_report(path: &str, content: &str) -> String {
    format!("审查报告原文（{path}）\n\n{content}")
}

/// 解析審查報告中的固定格式結論行（簡繁皆認）；找不到、格式不全或多條結論行不一致時回傳 `None`，不猜測。
///
/// 報告中任一非程式碼區塊行同時含有：
/// - 結論：`结论：通过` 或 `结论：返工`（亦認 `結論`、`通過`，全形或半形冒號，周圍可有空白）；
/// - 條數：`必修 N`、`应修 N`、`可选 N`（亦認 `應修`、`可選`，數字與字之間可有空白，數字後可接 `条`/`條`，
///   三項之間可用 `，、,；;` 或空白分隔）。
///
/// 會跳過 ```` ``` ````／`~~~` 程式碼圍欄區塊；若正文出現多條結論行且內容完全相同則採用，
/// 有任何差異則回傳 `None`。
pub(crate) fn parse_verdict_line(content: &str) -> Option<ParsedVerdict> {
    let content = content.strip_prefix('\u{feff}').unwrap_or(content);
    let mut fence: Option<(char, usize)> = None;
    let mut found: Option<ParsedVerdict> = None;
    for line in content.lines() {
        if let Some((f_ch, f_len)) = fence {
            if let Some((ch, len, rest)) = fence_marker(line) {
                if ch == f_ch && len >= f_len && rest.trim().is_empty() {
                    fence = None;
                }
            }
            continue;
        }
        if let Some((ch, len, rest)) = fence_marker(line) {
            if ch == '~' || !rest.contains('`') {
                fence = Some((ch, len));
                continue;
            }
        }
        if let Some(parsed) = parse_single_line(line) {
            if let Some(prev) = &found {
                if *prev != parsed {
                    return None;
                }
            } else {
                found = Some(parsed);
            }
        }
    }
    found
}

fn fence_marker(line: &str) -> Option<(char, usize, &str)> {
    let trimmed = line.trim_start_matches([' ', '\t']);
    let first = trimmed.chars().next()?;
    if first != '`' && first != '~' {
        return None;
    }
    let count = trimmed.chars().take_while(|&c| c == first).count();
    if count < 3 {
        return None;
    }
    Some((first, count, &trimmed[count..]))
}

fn is_leading_boundary(ch: char) -> bool {
    ch.is_whitespace()
        || matches!(
            ch,
            '，' | '、'
                | ','
                | '；'
                | ';'
                | '：'
                | ':'
                | '（'
                | '('
                | '['
                | '【'
                | '-'
                | '*'
                | '#'
                | '>'
                | '|'
                | '｜'
                | '。'
        )
}

fn is_trailing_boundary(ch: char) -> bool {
    ch.is_whitespace()
        || matches!(
            ch,
            '，' | '、'
                | ','
                | '；'
                | ';'
                | '。'
                | '('
                | '（'
                | ')'
                | '）'
                | '['
                | '【'
                | ']'
                | '】'
                | '*'
                | '|'
                | '｜'
        )
}

fn trim_leading_ws(s: &str) -> &str {
    s.trim_start_matches(char::is_whitespace)
}

fn strip_prefix_any<'a>(s: &'a str, prefixes: &[&str]) -> Option<&'a str> {
    for prefix in prefixes {
        if let Some(rest) = s.strip_prefix(prefix) {
            return Some(rest);
        }
    }
    None
}

fn parse_verdict_after_label(after_label: &str) -> Option<(&'static str, usize)> {
    let orig_len = after_label.len();
    let rest = after_label.trim_start_matches('*');
    let rest = trim_leading_ws(rest);
    let rest = strip_prefix_any(rest, &["：", ":"])?;
    let rest = trim_leading_ws(rest);
    let rest = rest.trim_start_matches('*');
    let (verdict, rest) = if let Some(r) = strip_prefix_any(rest, &["通过", "通過"]) {
        ("pass", r)
    } else if let Some(r) = rest.strip_prefix("返工") {
        ("rework", r)
    } else {
        return None;
    };
    let rest = rest.trim_start_matches('*');
    if let Some(next) = rest.chars().next() {
        if !is_trailing_boundary(next) {
            return None;
        }
    }
    Some((verdict, orig_len - rest.len()))
}

fn parse_count_after_label(after_label: &str) -> Option<(u64, usize)> {
    let orig_len = after_label.len();
    let rest = after_label.trim_start_matches('*');
    let rest = trim_leading_ws(rest);
    let digits_end = rest
        .char_indices()
        .take_while(|(_, ch)| ch.is_ascii_digit())
        .last()
        .map(|(idx, ch)| idx + ch.len_utf8())?;
    let value: i64 = rest[..digits_end].parse().ok()?;
    let value = value as u64;
    let after_digits = &rest[digits_end..];
    // 僅在空白之後確實緊接「条／條」時才消耗該空白，避免吞掉作為欄位分隔的空白。
    let rest =
        if let Some(after_unit) = strip_prefix_any(trim_leading_ws(after_digits), &["条", "條"]) {
            after_unit
        } else {
            after_digits
        };
    let rest = rest.trim_start_matches('*');
    if let Some(next) = rest.chars().next() {
        if !is_trailing_boundary(next) {
            return None;
        }
    }
    Some((value, orig_len - rest.len()))
}

fn parse_single_line(line: &str) -> Option<ParsedVerdict> {
    let mut verdict: Option<&'static str> = None;
    let mut must: Option<u64> = None;
    let mut should: Option<u64> = None;
    let mut optional: Option<u64> = None;

    let mut pos = 0usize;
    let mut prev_char: Option<char> = None;

    while pos < line.len() {
        let rest = &line[pos..];
        let at_boundary = prev_char.is_none_or(is_leading_boundary);
        if at_boundary {
            if let Some(after) = strip_prefix_any(rest, &["结论", "結論"]) {
                if let Some((parsed, consumed_after)) = parse_verdict_after_label(after) {
                    if verdict.is_some() {
                        return None;
                    }
                    verdict = Some(parsed);
                    let advance = (rest.len() - after.len()) + consumed_after;
                    prev_char = rest[..advance].chars().next_back();
                    pos += advance;
                    continue;
                }
            }
            if let Some(after) = rest.strip_prefix("必修") {
                if let Some((count, consumed_after)) = parse_count_after_label(after) {
                    if must.is_some() {
                        return None;
                    }
                    must = Some(count);
                    let advance = (rest.len() - after.len()) + consumed_after;
                    prev_char = rest[..advance].chars().next_back();
                    pos += advance;
                    continue;
                }
            }
            if let Some(after) = strip_prefix_any(rest, &["应修", "應修"]) {
                if let Some((count, consumed_after)) = parse_count_after_label(after) {
                    if should.is_some() {
                        return None;
                    }
                    should = Some(count);
                    let advance = (rest.len() - after.len()) + consumed_after;
                    prev_char = rest[..advance].chars().next_back();
                    pos += advance;
                    continue;
                }
            }
            if let Some(after) = strip_prefix_any(rest, &["可选", "可選"]) {
                if let Some((count, consumed_after)) = parse_count_after_label(after) {
                    if optional.is_some() {
                        return None;
                    }
                    optional = Some(count);
                    let advance = (rest.len() - after.len()) + consumed_after;
                    prev_char = rest[..advance].chars().next_back();
                    pos += advance;
                    continue;
                }
            }
        }
        let ch = rest.chars().next()?;
        prev_char = Some(ch);
        pos += ch.len_utf8();
    }

    Some(ParsedVerdict {
        verdict: verdict?,
        must: must?,
        should: should?,
        optional: optional?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use tempfile::tempdir;

    #[test]
    fn parses_simplified_and_traditional_verdict_lines() {
        assert_eq!(
            parse_verdict_line("结论：通过；必修 0，应修 0，可选 0"),
            Some(ParsedVerdict {
                verdict: "pass",
                must: 0,
                should: 0,
                optional: 0,
            })
        );
        assert_eq!(
            parse_verdict_line("結論：返工；必修 2 條、應修 1 條、可選 3 條"),
            Some(ParsedVerdict {
                verdict: "rework",
                must: 2,
                should: 1,
                optional: 3,
            })
        );
        assert_eq!(
            parse_verdict_line("結論: 通過, 必修0 應修4 可選12"),
            Some(ParsedVerdict {
                verdict: "pass",
                must: 0,
                should: 4,
                optional: 12,
            })
        );
    }

    #[test]
    fn parses_various_separators_markdown_and_multiline_reports() {
        let report = "\
# 审查报告

## 概述
检查通过大部分逻辑，仍有问题需修正。

- **结论：返工**（必修 1 条；应修 2 条; 可选 3 条）

## 必修
1. 修复空指针
";
        assert_eq!(
            parse_verdict_line(report),
            Some(ParsedVerdict {
                verdict: "rework",
                must: 1,
                should: 2,
                optional: 3,
            })
        );

        assert_eq!(
            parse_verdict_line("可选 5，必修 1，应修 2；结论: 返工"),
            Some(ParsedVerdict {
                verdict: "rework",
                must: 1,
                should: 2,
                optional: 5,
            })
        );
    }

    #[test]
    fn returns_none_when_incomplete_ambiguous_or_invalid() {
        // 缺少可選
        assert_eq!(parse_verdict_line("结论：返工；必修 1，应修 2"), None);
        // 缺少結論
        assert_eq!(parse_verdict_line("必修 1，应修 2，可选 0"), None);
        // 分散在不同行
        assert_eq!(
            parse_verdict_line("结论：返工\n必修 1，应修 2，可选 0"),
            None
        );
        // 負數不猜
        assert_eq!(
            parse_verdict_line("结论：返工；必修 -1，应修 2，可选 0"),
            None
        );
        // 小數不猜
        assert_eq!(
            parse_verdict_line("结论：返工；必修 1.5，应修 2，可选 0"),
            None
        );
        // 結論值不在通過／返工範圍內
        assert_eq!(
            parse_verdict_line("结论：待定；必修 0，应修 0，可选 0"),
            None
        );
        assert_eq!(
            parse_verdict_line("结论：有条件通过；必修 0，应修 0，可选 0"),
            None
        );
        assert_eq!(
            parse_verdict_line("结论：返工中；必修 1，应修 0，可选 0"),
            None
        );
        // 關鍵字嵌在詞中不誤判
        assert_eq!(
            parse_verdict_line("无结论：通过；非必修 0，应修 0，可选 0"),
            None
        );
        // 同一行重複出現衝突欄位不猜
        assert_eq!(
            parse_verdict_line("结论：通过；必修 0，必修 1，应修 0，可选 0"),
            None
        );
        // 數字溢位 u64 不猜
        assert_eq!(
            parse_verdict_line("结论：返工；必修 99999999999999999999999，应修 0，可选 0"),
            None
        );
    }

    #[test]
    fn skips_fenced_code_blocks_and_rejects_conflicting_verdict_lines() {
        // 1. ``` 程式碼區塊裡的範例不應被誤認，應取正文真正結論行。
        let with_code_block = "\
# 审查报告

示例格式如下：
```markdown
结论：通过；必修 0，应修 0，可选 0
```

~~~text
结论：通过；必修 0，应修 0，可选 0
~~~

实际结论：
结论：返工；必修 2，应修 1，可选 0
";
        assert_eq!(
            parse_verdict_line(with_code_block),
            Some(ParsedVerdict {
                verdict: "rework",
                must: 2,
                should: 1,
                optional: 0,
            })
        );

        // 2. 兩條互相矛盾的結論行：回傳 None，不默默取第一條。
        let conflicting = "\
# 审查报告
结论：返工；必修 3，应修 0，可选 0

## 复查更新
结论：通过；必修 0，应修 0，可选 1
";
        assert_eq!(parse_verdict_line(conflicting), None);

        // 3. 條數不同的兩條同結論行：同樣回傳 None。
        let conflicting_counts = "\
结论：返工；必修 2，应修 1，可选 0
结论：返工；必修 1，应修 1，可选 0
";
        assert_eq!(parse_verdict_line(conflicting_counts), None);

        // 4. 兩條完全一致的結論行：可正常採用；開頭 UTF-8 BOM 亦不影響首行解析。
        let duplicate_consistent =
            "\u{feff}结论：返工；必修 1，应修 2，可选 0\n\n摘要重申：\n结论：返工；必修 1，应修 2，可选 0\n";
        assert_eq!(
            parse_verdict_line(duplicate_consistent),
            Some(ParsedVerdict {
                verdict: "rework",
                must: 1,
                should: 2,
                optional: 0,
            })
        );
    }

    #[test]
    fn read_report_file_enforces_regular_file_size_and_utf8() {
        let dir = tempdir().unwrap();

        // 正常讀取（剛好 64 KiB）
        let exact = dir.path().join("exact.md");
        let exact_content = "a".repeat(MAX_REPORT_BYTES as usize);
        std::fs::write(&exact, &exact_content).unwrap();
        assert_eq!(read_report_file(&exact).unwrap(), exact_content);

        // 超過 64 KiB
        let too_big = dir.path().join("big.md");
        std::fs::write(&too_big, "a".repeat(MAX_REPORT_BYTES as usize + 1)).unwrap();
        let err = read_report_file(&too_big).unwrap_err().to_string();
        assert!(err.contains("超过 64 KB 上限"), "{err}");

        // 不存在
        let missing = dir.path().join("missing.md");
        let err = read_report_file(&missing).unwrap_err().to_string();
        assert!(err.contains("找不到审查报告"), "{err}");

        // 目錄不是一般檔案
        let err = read_report_file(dir.path()).unwrap_err().to_string();
        assert!(err.contains("不是常规文件"), "{err}");

        // 非 UTF-8
        let invalid_utf8 = dir.path().join("bin.md");
        let mut f = std::fs::File::create(&invalid_utf8).unwrap();
        f.write_all(&[0xff, 0xfe, 0x00, 0x01]).unwrap();
        let err = read_report_file(&invalid_utf8).unwrap_err().to_string();
        assert!(err.contains("不是有效的 UTF-8 文本"), "{err}");
    }
}
