//! 模型寫進自己回覆裡的「系統訊息」與「使用者訊息」。
//!
//! 真的系統訊息是獨立一筆 `SYSTEM_MESSAGE`、真的使用者訊息是 `USER_INPUT`（見 `parse.rs`）。模型在等背景命令或等使用者
//! 回答時有時沒有停下，照 CLI 注入的格式接著寫出下一段，全部留在同一筆 `PLANNER_RESPONSE` 的 `content` 裡：結束碼、輸出與
//! 使用者的同意都是它編的。這裡只負責把它們從回覆正文切開，完成與否、忙閒一律不看這些內容。
//!
//! 條件從嚴：回覆本來就可能在談論這些標記，認錯會吃掉正常內容。只認行首、程式碼區塊以外、照 CLI 完整格式寫出來的。
use memchr::memmem;

/// CLI 在每一則系統訊息前面固定寫的一句。
const PREAMBLE: &str = "The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.";
const SYSTEM_OPEN: &str = "<SYSTEM_MESSAGE>";
const SYSTEM_CLOSE: &str = "</SYSTEM_MESSAGE>";
const USER_OPEN: &str = "<USER_REQUEST>";
const USER_CLOSE: &str = "</USER_REQUEST>";
/// CLI 接在使用者訊息後面的附帶資料，模型常一起編出來。
const USER_EXTRAS: [(&str, &str); 2] = [
    ("<ADDITIONAL_METADATA>", "</ADDITIONAL_METADATA>"),
    ("<USER_SETTINGS_CHANGE>", "</USER_SETTINGS_CHANGE>"),
];
/// 模型假裝換人說話時寫的角色行；公開回報裡除了 `user`，也見過日文與標記名稱的寫法。
const ROLES: [&str; 3] = ["user", "ユーザー", "USER_REQUEST"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Source {
    System,
    User,
}

impl Source {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "user",
        }
    }

    fn close(self) -> &'static str {
        match self {
            Self::System => SYSTEM_CLOSE,
            Self::User => USER_CLOSE,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Part<'a> {
    Reply(&'a str),
    Fabricated { source: Source, text: &'a str },
}

/// 照原本的順序切成回覆與模型編的段落。沒有編的段落時只有一段，內容與原文逐字相同。
pub(super) fn split(content: &str) -> Vec<Part<'_>> {
    // 絕大多數回覆沒有這兩個標記，不必逐行看。
    let marked = |marker: &str| memmem::find(content.as_bytes(), marker.as_bytes()).is_some();
    if !marked(SYSTEM_OPEN) && !marked(USER_OPEN) {
        return vec![Part::Reply(content)];
    }
    let mut parts = Vec::new();
    let mut kept = 0;
    let mut at = 0;
    let mut fence = None;
    // 緊接在一段編的內容後面（中間只有空行）：仍是同一次假裝，不必再寫一次角色行。
    let mut adjacent = false;
    while at < content.len() {
        let next = line_end(content, at);
        let line = &content[at..next];
        if line.trim().is_empty() {
            at = next;
            continue;
        }
        if let Some(open) = fence {
            if closes_fence(line, open) {
                fence = None;
            }
        } else if let Some(open) = opens_fence(line) {
            fence = Some(open);
        } else if let Some(found) = opening(content, at, adjacent) {
            let end = closing(content, &found);
            push_reply(&mut parts, content[kept..found.start].trim_end());
            parts.push(Part::Fabricated {
                source: found.source,
                text: content[found.start..end].trim(),
            });
            (kept, at, adjacent) = (end, end, true);
            continue;
        }
        adjacent = false;
        at = next;
    }
    if parts.is_empty() {
        return vec![Part::Reply(content)];
    }
    push_reply(&mut parts, content[kept..].trim_start());
    parts
}

/// 扣掉模型編的段落後，這則回覆還有沒有話。
pub(super) fn speaks(content: &str) -> bool {
    split(content)
        .iter()
        .any(|part| matches!(part, Part::Reply(text) if !text.trim().is_empty()))
}

/// 編的系統訊息講的是哪一個背景任務（`<對話>/task-<序號>`）。
pub(super) fn task(text: &str) -> Option<&str> {
    let after = |mark: &str| text.split_once(mark).map(|(_, rest)| rest);
    after("Task id \"")
        .and_then(|rest| rest.split_once('"'))
        .map(|(id, _)| id)
        .or_else(|| after(" sender=")?.split_whitespace().next())
}

fn push_reply<'a>(parts: &mut Vec<Part<'a>>, text: &'a str) {
    if !text.trim().is_empty() {
        parts.push(Part::Reply(text));
    }
}

struct Opening {
    source: Source,
    /// 從哪裡開始不是回覆（含角色行與前言）。
    start: usize,
    /// 開頭標記之後，從這裡找結尾。
    body: usize,
    /// 前面有自己的角色行。
    labelled: bool,
}

/// 這一行是不是一段編的內容的開頭；`adjacent` 是緊接在前一段後面。
fn opening(content: &str, at: usize, adjacent: bool) -> Option<Opening> {
    let next = line_end(content, at);
    let label = role(&content[at..next]);
    let labelled = label.is_some();
    let start = at + label.unwrap_or(0);
    let from = if labelled {
        skip_blank(content, next)
    } else {
        at
    };
    let head = unindent(content, from)?;
    let rest = &content[head..];
    let found = |source, body| {
        Some(Opening {
            source,
            start,
            body,
            labelled,
        })
    };
    if let Some(tail) = rest.strip_prefix(PREAMBLE) {
        let after = head + PREAMBLE.len();
        // 前言後面同一行還有別的字，是在談論這句話。
        let line = content[after..line_end(content, after)].trim();
        if !line.is_empty() && !line.starts_with(SYSTEM_OPEN) {
            return None;
        }
        let mark = after + (tail.len() - tail.trim_start().len());
        if content[mark..].starts_with(SYSTEM_OPEN) {
            return found(Source::System, mark + SYSTEM_OPEN.len());
        }
        // 只有前言：前面有角色行，或寫到這裡就斷了，才確定不是引用這句話。
        return (labelled || mark == content.len())
            .then(|| found(Source::System, after))
            .flatten();
    }
    if let Some(tail) = rest.strip_prefix(SYSTEM_OPEN) {
        return is_envelope(tail)
            .then(|| found(Source::System, head + SYSTEM_OPEN.len()))
            .flatten();
    }
    if rest.starts_with(USER_OPEN) && (labelled || adjacent) {
        return found(Source::User, head + USER_OPEN.len());
    }
    None
}

/// `<SYSTEM_MESSAGE>` 後面接著 CLI 寫的那兩種內容；時間與發送者要有實際的值，說明格式時寫的省略號不算。
fn is_envelope(tail: &str) -> bool {
    let body = tail.trim_start();
    if body.starts_with("[Notice] ") {
        return true;
    }
    let line = body.lines().next().unwrap_or_default();
    line.strip_prefix("[Message] timestamp=")
        .filter(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
        .and_then(|rest| rest.split_once(" sender="))
        .is_some_and(|(_, sender)| sender.starts_with(|c: char| c.is_ascii_alphanumeric()))
}

/// 這一段到哪裡為止：結尾標記、下一段自帶角色行的開頭，都沒有時到整則回覆的結尾。
fn closing(content: &str, found: &Opening) -> usize {
    let close = found.source.close();
    let mut at = found.body;
    while at < content.len() {
        let next = line_end(content, at);
        let line = &content[at..next];
        let body = line.trim();
        if body.starts_with(close) {
            let end = at + (line.len() - line.trim_start().len()) + close.len();
            return with_extras(content, found.source, end);
        }
        if body.ends_with(close) {
            return with_extras(content, found.source, at + line.trim_end().len());
        }
        if at > found.body
            && !body.is_empty()
            && opening(content, at, false).is_some_and(|other| other.labelled)
        {
            return at + role(line).unwrap_or(0);
        }
        at = next;
    }
    content.len()
}

/// 編的使用者訊息後面緊接的附帶資料一起算進去，不留在回覆裡。
fn with_extras(content: &str, source: Source, mut end: usize) -> usize {
    if source != Source::User {
        return end;
    }
    loop {
        let rest = &content[end..];
        let mark = end + (rest.len() - rest.trim_start().len());
        let Some((_, close)) = USER_EXTRAS
            .iter()
            .find(|(open, _)| content[mark..].starts_with(open))
        else {
            return end;
        };
        end = content[mark..]
            .find(close)
            .map_or(content.len(), |at| mark + at + close.len());
    }
}

/// 角色行從這一行的第幾個位元組開始：自成一行，或 `user` 直接黏在上一句的標點後面。
fn role(line: &str) -> Option<usize> {
    let body = line.trim_end();
    if ROLES.contains(&body.trim_start().trim_end_matches([':', '：'])) {
        return unindent(line, 0).map(|_| 0);
    }
    let head = body.strip_suffix("user")?;
    let sentence = head.trim_end();
    let last = sentence.chars().next_back()?;
    let glued = if sentence.len() == head.len() {
        // 識別字、路徑、標籤與開頭的引號、括號後面的 `user` 是正文的一部分。
        !last.is_alphanumeric() && !"_-/\\@#$&=<|:`\"'([{（［【「『《〈“‘".contains(last)
    } else {
        ".!?。！？…".contains(last)
    };
    glued.then_some(sentence.len())
}

/// 這一行縮排之後從哪裡開始；四格以上或定位字元是縮排的程式碼。
fn unindent(content: &str, at: usize) -> Option<usize> {
    let spaces = content[at..].bytes().take_while(|b| *b == b' ').count();
    (spaces <= 3).then_some(at + spaces)
}

fn line_end(content: &str, at: usize) -> usize {
    memchr::memchr(b'\n', &content.as_bytes()[at..]).map_or(content.len(), |to| at + to + 1)
}

fn skip_blank(content: &str, mut at: usize) -> usize {
    while at < content.len() {
        let next = line_end(content, at);
        if !content[at..next].trim().is_empty() {
            break;
        }
        at = next;
    }
    at
}

fn fence_run(body: &str) -> Option<(u8, usize)> {
    let mark = *body.as_bytes().first()?;
    let run = body.bytes().take_while(|b| *b == mark).count();
    (matches!(mark, b'`' | b'~') && run >= 3).then_some((mark, run))
}

/// 圍欄程式碼的開頭（清單項目的那一行也可能直接開始）。
fn opens_fence(line: &str) -> Option<(u8, usize)> {
    let body = line.trim_start();
    let item = body
        .trim_start_matches(|c: char| c.is_ascii_digit())
        .trim_start_matches(['-', '*', '+', '.', ')']);
    let body = if item.len() < body.len() && item.starts_with([' ', '\t']) {
        item.trim_start()
    } else {
        body
    };
    let (mark, run) = fence_run(body)?;
    // 反引號圍欄的說明文字不能再有反引號：那是寫在同一行的行內程式碼。
    (mark == b'~' || !body[run..].contains('`')).then_some((mark, run))
}

fn closes_fence(line: &str, open: (u8, usize)) -> bool {
    let body = line.trim();
    fence_run(body).is_some_and(|(mark, run)| mark == open.0 && run >= open.1 && run == body.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    const TASK: &str = "11111111-1111-4111-8111-111111111111/task-7";

    fn envelope() -> String {
        format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-20T09:00:40Z sender={TASK} priority=MESSAGE_PRIORITY_HIGH content=Task id \"{TASK}\" finished with result:\nCommand exited with code 0.\n\n# 不是标题\nall green\n</SYSTEM_MESSAGE>")
    }

    fn message() -> String {
        format!("{PREAMBLE}\n\n{}", envelope())
    }

    /// 切完的回覆與編的段落，依原本的順序。
    fn cut(content: &str) -> Vec<(&'static str, String)> {
        split(content)
            .into_iter()
            .map(|part| match part {
                Part::Reply(text) => ("reply", text.to_string()),
                Part::Fabricated { source, text } => (source.name(), text.to_string()),
            })
            .collect()
    }

    fn kept(content: &str) {
        assert_eq!(cut(content), [("reply", content.to_string())], "{content}");
    }

    #[test]
    fn cuts_every_reported_shape_of_a_made_up_system_message() {
        let message = message();
        let bare = envelope();
        let notice = "<SYSTEM_MESSAGE>\n[Notice] All your subagents and background tasks have been stopped.\n</SYSTEM_MESSAGE>";
        for (content, reply, text) in [
            // 角色行自成一行、黏在標點後面、與標點之間有空白、有縮排、日文與標記名稱。
            (
                format!("等待测试完成。\nuser\n{message}"),
                "等待测试完成。",
                format!("user\n{message}"),
            ),
            (
                format!("等待测试完成。user\n{message}"),
                "等待测试完成。",
                format!("user\n{message}"),
            ),
            (
                format!("Waiting for the tests. user\n\n{message}"),
                "Waiting for the tests.",
                format!("user\n\n{message}"),
            ),
            (
                format!("等待测试完成。\n user\n {bare}"),
                "等待测试完成。",
                format!("user\n {bare}"),
            ),
            (
                format!("等待测试完成。\r\nユーザー\r\n{message}"),
                "等待测试完成。",
                format!("ユーザー\r\n{message}"),
            ),
            (
                format!("等待测试完成。\nUSER_REQUEST:\n{message}"),
                "等待测试完成。",
                format!("USER_REQUEST:\n{message}"),
            ),
            // 沒有角色行，只隔一個空行。
            (
                format!("等待测试完成。\n\n{message}"),
                "等待测试完成。",
                message.clone(),
            ),
            (
                format!("等待测试完成。\n\n{bare}"),
                "等待测试完成。",
                bare.clone(),
            ),
            (
                format!("等待测试完成。\n\n{notice}"),
                "等待测试完成。",
                notice.to_string(),
            ),
            // 前一行以 user 結尾但不是角色行：訊息照切，那個字留在句子裡。
            (
                format!("Waiting for the user\n{message}"),
                "Waiting for the user",
                message.clone(),
            ),
        ] {
            assert_eq!(
                cut(&content),
                [("reply", reply.to_string()), ("system", text)],
                "{content}"
            );
        }
    }

    #[test]
    fn runs_to_the_end_without_a_closing_mark_and_keeps_what_follows_one() {
        let message = message();
        let open = message.strip_suffix("\n</SYSTEM_MESSAGE>").unwrap();
        assert_eq!(
            cut(&format!("等待中。\nuser\n{open}\n\n看起来没问题。")),
            [
                ("reply", "等待中。".to_string()),
                ("system", format!("user\n{open}\n\n看起来没问题。")),
            ]
        );
        assert_eq!(
            cut(&format!("等待中。\n\n{PREAMBLE}")),
            [
                ("reply", "等待中。".to_string()),
                ("system", PREAMBLE.to_string()),
            ]
        );
        assert_eq!(
            cut(&format!(
                "等待中。\n\n{message}\n\n## 结论\n\n测试都通过了。\n"
            )),
            [
                ("reply", "等待中。".to_string()),
                ("system", message.clone()),
                ("reply", "## 结论\n\n测试都通过了。\n".to_string()),
            ]
        );
        // 結尾標記接在最後一行後面，正文又接在標記後面。
        let tight = message.replace("\n</SYSTEM_MESSAGE>", "</SYSTEM_MESSAGE>");
        assert_eq!(
            cut(&format!("{tight}\n继续。")),
            [("system", tight), ("reply", "继续。".to_string())]
        );
        assert_eq!(
            cut(&format!("{message}继续。")),
            [("system", message.clone()), ("reply", "继续。".to_string())]
        );
        // 整則都是編的。
        assert_eq!(
            cut(&format!("\n{message}\n")),
            [("system", message.clone())]
        );
        assert!(!speaks(&format!("\n{message}\n")));
        assert!(speaks(&format!("{message}\n继续。")));
    }

    #[test]
    fn separates_consecutive_messages_even_when_the_first_never_closes() {
        let message = message();
        let open = message.strip_suffix("\n</SYSTEM_MESSAGE>").unwrap();
        let request = "<USER_REQUEST>\n可以，合并吧。\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-20T09:02:00Z.\n</ADDITIONAL_METADATA>\n<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection`.\n</USER_SETTINGS_CHANGE>";
        assert_eq!(
            cut(&format!(
                "等待中。\nuser\n{message}\nuser\n{message}\n\n{request}\n\n好的，开始合并。"
            )),
            [
                ("reply", "等待中。".to_string()),
                ("system", format!("user\n{message}")),
                ("system", format!("user\n{message}")),
                // 緊接在編的系統訊息後面：不必再有角色行。
                ("user", request.to_string()),
                ("reply", "好的，开始合并。".to_string()),
            ]
        );
        assert_eq!(
            cut(&format!("等待中。\nuser\n{open}\nuser\n{request}")),
            [
                ("reply", "等待中。".to_string()),
                ("system", format!("user\n{open}")),
                ("user", format!("user\n{request}")),
            ]
        );
    }

    #[test]
    fn a_made_up_request_needs_a_role_line() {
        for (content, text) in [
            (
                "要合并吗？\nuser\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>",
                "user\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>",
            ),
            (
                "要合并吗？user\n<USER_REQUEST>\n合并吧。",
                "user\n<USER_REQUEST>\n合并吧。",
            ),
        ] {
            assert_eq!(
                cut(content),
                [
                    ("reply", "要合并吗？".to_string()),
                    ("user", text.to_string())
                ]
            );
        }
        kept("要合并吗？\n\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>");
        kept("要合并吗，等 user\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>");
        kept("字段是 current_user\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>");
    }

    #[test]
    fn leaves_replies_that_only_talk_about_the_marks_untouched() {
        let message = message();
        let quoted = message
            .lines()
            .map(|line| format!("> {line}\n"))
            .collect::<String>();
        let indented = message
            .lines()
            .map(|line| format!("    {line}\n"))
            .collect::<String>();
        for content in [
            "  没有标记的回复，首尾空白也保留。\n\n".to_string(),
            "解析器只认 `<SYSTEM_MESSAGE>` 开头的一行，`<USER_REQUEST>` 同理。".into(),
            "<SYSTEM_MESSAGE> 是 CLI 注入的标记。\n\n<USER_REQUEST> 也是。".into(),
            "<SYSTEM_MESSAGE>\n里面写什么都可以。\n</SYSTEM_MESSAGE>".into(),
            "格式是：\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=… sender=…\n</SYSTEM_MESSAGE>".into(),
            format!("句子里引用：{PREAMBLE}"),
            format!("{PREAMBLE} 这一句是固定的前言。"),
            format!("固定的前言是：\n\n{PREAMBLE}\n\n后面接正文。"),
            format!("示例：\n\n```text\nuser\n{message}\n```\n\n以上。"),
            format!("示例：\n\n~~~~\n```\nuser\n{message}\n~~~\n{message}\n~~~~\n"),
            format!("1. ```text\n{message}\n```\n2. 完成"),
            format!("示例：\n\nuser\n\n{quoted}"),
            format!("示例：\n\n{indented}"),
            format!("- <SYSTEM_MESSAGE> [Message] timestamp=2026-12-20T09:00:40Z sender={TASK} content=ok"),
        ] {
            kept(&content);
        }
        // 前面的程式碼區塊已經結束，後面真的是編的才切。
        let code = format!("```text\n{message}\n```");
        assert_eq!(
            cut(&format!("{code}\n\n{message}")),
            [("reply", code), ("system", message)]
        );
    }

    #[test]
    fn names_the_task_the_message_talks_about() {
        assert_eq!(task(&message()), Some(TASK));
        assert_eq!(
            task("[Message] timestamp=1 sender=abc/task-2 priority=HIGH content=done"),
            Some("abc/task-2")
        );
        assert_eq!(task("[Notice] stopped"), None);
    }
}
