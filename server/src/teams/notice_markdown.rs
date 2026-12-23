//! 統籌通知的 Markdown：原文片段保留縮排，外層項目再增加自己的縮排。

/// 只移除首尾空行；行首縮排、清單的空行與行末硬換行都應保留。
pub(super) fn trim_blank_lines(text: &str) -> &str {
    let start = text
        .find(|c: char| !c.is_whitespace())
        .unwrap_or(text.len());
    if start == text.len() {
        return "";
    }
    let line = text[..start].rfind('\n').map_or(0, |at| at + 1);
    let end = text.trim_end_matches(|c: char| c.is_whitespace()).len();
    let end = text[end..].find('\n').map_or(text.len(), |at| end + at);
    text.get(line..end).unwrap_or("")
}

fn unclosed_fence(text: &str) -> Option<(char, usize)> {
    let mut fence = None;
    for line in text.lines() {
        let inner = line.trim_start_matches(' ');
        if line.len() - inner.len() > 3 {
            continue;
        }
        let Some(marker) = inner.chars().next().filter(|c| matches!(c, '`' | '~')) else {
            continue;
        };
        let count = inner.chars().take_while(|c| *c == marker).count();
        if count < 3 {
            continue;
        }
        let rest = &inner[count..];
        match fence {
            Some((open, width)) if open == marker && count >= width && rest.trim().is_empty() => {
                fence = None;
            }
            None if marker != '`' || !rest.contains('`') => fence = Some((marker, count)),
            _ => {}
        }
    }
    fence
}

fn closed(text: &str) -> String {
    let Some((marker, width)) = unclosed_fence(text) else {
        return text.to_owned();
    };
    let closing: String = std::iter::repeat_n(marker, width).collect();
    format!("{text}\n{closing}")
}

/// 上限包含省略號與補上的圍欄。截斷時先嘗試在附近的完整行結束。
pub(super) fn excerpt(raw: &str, limit: usize) -> String {
    if limit == 0 {
        return String::new();
    }
    let raw = raw.replace("\r\n", "\n");
    let text = trim_blank_lines(&raw);
    if text.chars().count() <= limit {
        let complete = closed(text);
        if complete.chars().count() <= limit {
            return complete;
        }
    }
    let truncated_limit = limit - 1;
    let mut budget = truncated_limit;
    loop {
        let end = text
            .char_indices()
            .nth(budget)
            .map_or(text.len(), |(end, _)| end);
        let mut prefix = &text[..end];
        if end < text.len() && !text[end..].starts_with('\n') {
            if let Some(line) = prefix
                .rfind('\n')
                .filter(|&line| prefix[line..].chars().count() <= 40)
            {
                prefix = &prefix[..line];
            }
        }
        let fence = unclosed_fence(prefix);
        // 也不能把省略號接在完整的閉合圍欄後面，否則它會重新變成未閉合的程式碼。
        let ends_on_fence = prefix.lines().last().is_some_and(|line| {
            let line = line.trim_start();
            line.starts_with("```") || line.starts_with("~~~")
        });
        let overhead = fence.map_or(if ends_on_fence { 2 } else { 0 }, |(_, width)| width + 3);
        if prefix.chars().count() + overhead <= truncated_limit {
            return if fence.is_some() || ends_on_fence {
                format!("{}\n\n…", closed(prefix))
            } else {
                format!("{}…", prefix.trim_end())
            };
        }
        budget = budget.saturating_sub(overhead);
    }
}

/// 外層列表每個項目有自己的內容欄（10. 比 1. 多一格）。空行留空，不會進入內層的程式碼或清單。
pub(super) fn list_item(marker: &str, text: &str) -> String {
    let indent = " ".repeat(marker.len());
    let mut lines = text.split('\n');
    let mut out = format!("{marker}{}", lines.next().unwrap_or_default());
    for line in lines {
        out.push('\n');
        if !line.is_empty() {
            out.push_str(&indent);
            out.push_str(line);
        }
    }
    out
}

/// 日誌與外部工具輸出以純文字呈現；圍欄避開內容中可能出現的相同標記。
pub(super) fn literal_block(text: &str, limit: usize) -> String {
    let limit = limit.max(8);
    let mut tail = text;
    loop {
        let len = tail.chars().count();
        let marker = ['`', '~']
            .map(|ch| {
                let width = tail.split(|c| c != ch).map(str::len).max().unwrap_or(0) + 1;
                (width.max(3), ch)
            })
            .into_iter()
            .min()
            .unwrap();
        let excess = (len + marker.0 * 2 + 2).saturating_sub(limit);
        if excess == 0 {
            let fence: String = std::iter::repeat_n(marker.1, marker.0).collect();
            return format!("{fence}\n{tail}\n{fence}");
        }
        tail = &tail[tail
            .char_indices()
            .nth(excess.min(len))
            .map_or(tail.len(), |(at, _)| at)..];
    }
}

pub(super) fn inline_code(text: &str) -> String {
    let width = text.split(|ch| ch != '`').map(str::len).max().unwrap_or(0) + 1;
    let marker = "`".repeat(width);
    if text.starts_with('`') || text.ends_with('`') {
        format!("{marker} {text} {marker}")
    } else {
        format!("{marker}{text}{marker}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn excerpt_truncates_at_a_nearby_line_and_closes_code_before_ellipsis() {
        let head = "开始\n\n~~~sh\n  printf 'ok'";
        let raw = format!("{head}\n{}\n~~~\n结束", "长".repeat(90));
        assert_eq!(excerpt(&raw, 45), format!("{head}\n~~~\n\n…"));
        assert_eq!(
            excerpt("    indented code\n\nnormal", 100),
            "    indented code\n\nnormal"
        );
        let closed_then_more = format!("{head}\n~~~\n{}", "长".repeat(90));
        assert_eq!(
            excerpt(&closed_then_more, head.chars().count() + 8),
            format!("{head}\n~~~\n\n…")
        );
        for source in [&raw, &closed_then_more] {
            for limit in 0..80 {
                let text = excerpt(source, limit);
                assert!(text.chars().count() <= limit);
                assert!(unclosed_fence(&text).is_none(), "{text}");
            }
        }
    }

    #[test]
    fn excerpt_counts_the_ellipsis_only_when_truncated() {
        assert_eq!(excerpt("甲乙丙", 3), "甲乙丙");
        assert_eq!(excerpt("甲乙丙丁", 3), "甲乙…");
        assert_eq!(excerpt("甲乙丙丁", 1), "…");
        assert_eq!(excerpt("甲乙丙丁", 0), "");
    }

    #[test]
    fn verification_log_keeps_markdown_markers_literal_within_the_budget() {
        let raw = "~~~\n```\n| a | b |\n- error\n~~~";
        assert_eq!(literal_block(raw, 100), format!("````\n{raw}\n````"));
        assert!(literal_block(&"X".repeat(9000), 7000).chars().count() <= 7000);
    }
}
