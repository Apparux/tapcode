//! Claude Code 的回退（`/rewind`）與一輪的開頭（掃描與存檔見 rewinds.rs）：紀錄是一棵訊息樹，同一則
//! 訊息底下第二次出現提問，就是回退到那裡重問。只看真正的提問（不看工具結果、meta、壓縮摘要），平行工具
//! 呼叫造成的分叉不會被誤判。沒有父訊息的提問不算：測試與合成的紀錄常常每一行都沒有父訊息，回退到第一則
//! 提問之前也比較少見（多半直接開新會話）。

use crate::{
    rewinds::Lines,
    transcript::{for_each_line_from, LINE_LIMIT},
};
use memchr::memmem;
use serde_json::Value;
use std::{
    fs::File,
    io::{self, BufReader},
    path::Path,
};

/// `Lines::flags` 這一位：最後看到的是工作（工具呼叫、思考、工具結果），這時的提問是工作中插入的話。
const WORKING: u8 = 1;

/// 助手這一行是在工作（不是回答的文字）。
const WORK: [&[u8]; 3] = [
    br#""type":"tool_use""#,
    br#""type":"thinking""#,
    br#""type":"redacted_thinking""#,
];

/// 一行紀錄：記下回退與一輪的開頭。和對話裡一樣，提問前面最後的內容是工作（步驟、思考）時，它是工作中
/// 插入的話，不是新的一輪（見前端 transcript.ts 的 startsTurn）。
pub fn line(lines: &mut Lines, offset: u64, raw: &[u8]) {
    if memmem::find(raw, br#""isSidechain":true"#).is_some() {
        return;
    }
    if let Some(prompt) = prompt_line(raw) {
        let rewound = prompt
            .parent
            .is_some_and(|parent| lines.branch(parent, offset));
        match prompt.shown {
            // 回退後的提問回到一輪的開頭：丟掉的那段最後在做什麼不算。
            Shown::Prompt => {
                if rewound || lines.flags & WORKING == 0 {
                    lines.round(offset);
                }
                lines.flags &= !WORKING;
            }
            Shown::Command => lines.flags &= !WORKING,
            Shown::Aside => {}
        }
        return;
    }
    let working = if memmem::find(raw, br#""type":"assistant""#).is_some() {
        Some(
            WORK.iter()
                .any(|needle| memmem::find(raw, needle).is_some()),
        )
    } else if memmem::find(raw, br#""tool_use_id""#).is_some()
        && memmem::find(raw, br#""type":"user""#).is_some()
    {
        Some(true)
    } else if memmem::find(raw, br#""subtype":"local_command""#).is_some() {
        Some(false)
    } else {
        None
    };
    match working {
        Some(true) => lines.flags |= WORKING,
        Some(false) => lines.flags &= !WORKING,
        None => {}
    }
}

/// 紀錄裡有沒有任何一則真正的提問（新會話是不是一句話都還沒說）；找到第一則就停。
pub fn has_prompt(path: &Path) -> io::Result<bool> {
    let file = File::open(path)?;
    let mut found = false;
    for_each_line_from(BufReader::new(file), LINE_LIMIT, 0, |_, line| {
        found = is_prompt(line);
        !found
    })?;
    Ok(found)
}

/// 真正的提問（不是工具結果、meta、壓縮摘要）。
fn is_prompt(raw: &[u8]) -> bool {
    if memmem::find(raw, br#""type":"user""#).is_none()
        || memmem::find(raw, br#""tool_use_id""#).is_some()
    {
        return false;
    }
    let Ok(line) = serde_json::from_slice::<Value>(raw) else {
        return false;
    };
    line["type"] == "user"
        && ![
            "isSidechain",
            "isMeta",
            "isCompactSummary",
            "isVisibleInTranscriptOnly",
        ]
        .iter()
        .any(|key| line[*key] == true)
        && match &line["message"]["content"] {
            Value::String(text) => !text.trim().is_empty(),
            Value::Array(blocks) => {
                blocks.iter().all(|block| block["type"] != "tool_result")
                    && blocks
                        .iter()
                        .any(|block| matches!(block["type"].as_str(), Some("text" | "image")))
            }
            _ => false,
        }
}

/// 真正的提問行（不是工具結果、meta、壓縮摘要）。
struct Prompt {
    /// 父訊息；沒有父訊息的（第一則、合成的）是 None。
    parent: Option<String>,
    shown: Shown,
}

/// 提問行在對話裡顯示成什麼（照 `parse.rs` 的 user_text）。
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Shown {
    /// 你的提問（文字或圖片）。
    Prompt,
    /// 斜杠命令、`!` 命令與它們的輸出。
    Command,
    /// 通知（背景任務、中斷標記），或什麼都不顯示。
    Aside,
}

fn prompt_line(raw: &[u8]) -> Option<Prompt> {
    // 先用字串篩掉絕大多數的行，剩下的才解析 JSON。
    if memmem::find(raw, br#""type":"user""#).is_none()
        || memmem::find(raw, br#""tool_use_id""#).is_some()
    {
        return None;
    }
    let line: Value = serde_json::from_slice(raw).ok()?;
    if line["type"] != "user"
        || [
            "isSidechain",
            "isMeta",
            "isCompactSummary",
            "isVisibleInTranscriptOnly",
        ]
        .iter()
        .any(|key| line[*key] == true)
    {
        return None;
    }
    line["uuid"].as_str()?;
    let content = &line["message"]["content"];
    let real = match content {
        Value::String(text) => !text.is_empty(),
        Value::Array(blocks) => {
            blocks.iter().all(|block| block["type"] != "tool_result")
                && blocks
                    .iter()
                    .any(|block| matches!(block["type"].as_str(), Some("text" | "image")))
        }
        _ => false,
    };
    real.then(|| Prompt {
        parent: line["parentUuid"]
            .as_str()
            .filter(|parent| !parent.is_empty())
            .map(String::from),
        shown: shown(content),
    })
}

pub(super) fn shown(content: &Value) -> Shown {
    let texts: Vec<&str> = match content {
        Value::String(text) => vec![text],
        Value::Array(blocks) => {
            if blocks.iter().any(|block| block["type"] == "image") {
                return Shown::Prompt;
            }
            blocks
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect()
        }
        _ => return Shown::Aside,
    };
    let mut shown = Shown::Aside;
    for text in texts {
        match shown_text(text) {
            Shown::Prompt => return Shown::Prompt,
            Shown::Command => shown = Shown::Command,
            Shown::Aside => {}
        }
    }
    shown
}

fn shown_text(raw: &str) -> Shown {
    const COMMANDS: [&str; 5] = [
        "<local-command-stdout>",
        "<local-command-stderr>",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
    ];
    let cleaned = crate::transcript::strip_reminders(raw);
    let (stripped, starts_with_block) = super::parse::unwrap_pasted_content_checked(&cleaned);
    let text = stripped.trim_start();
    if starts_with_block {
        return if text.is_empty() {
            Shown::Aside
        } else {
            Shown::Prompt
        };
    }
    if (text.starts_with("<command-") || text.starts_with("<local-command-caveat>"))
        && text.contains("<command-name>")
        || COMMANDS.iter().any(|prefix| text.starts_with(prefix))
    {
        Shown::Command
    } else if text.is_empty()
        || text.starts_with("<local-command-caveat>")
        || text.starts_with("<task-notification>")
        || text.starts_with("[Request interrupted by user")
    {
        Shown::Aside
    } else {
        Shown::Prompt
    }
}
