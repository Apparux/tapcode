//! Claude Code 的用量與標題：assistant 那一行的 `usage`（串流回覆會以同一個訊息 ID 寫好幾行，每則訊息
//! 只算一次、取最後一行），標題是 ai-title／summary。彙整見 usage.rs。

use crate::{
    native::session_uuid,
    pricing,
    transcript::parse_timestamp,
    usage::{
        contains, count, key_of, object, text, type_at, Clock, Found, Record, Source, Tokens, PEEK,
    },
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    fs,
    path::{Path, PathBuf},
};

/// 所有的紀錄檔：`projects/<目錄>/<對話 ID>.jsonl` 與子代理的 `projects/<目錄>/<對話 ID>/subagents/*.jsonl`。
pub fn files(dir: &Path) -> Vec<Found> {
    let mut found = Vec::new();
    for project in directories(&dir.join("projects")) {
        let Ok(entries) = fs::read_dir(&project) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                let Some(session) = session_uuid(&name) else {
                    continue;
                };
                let Ok(agents) = fs::read_dir(path.join("subagents")) else {
                    continue;
                };
                for agent in agents.flatten() {
                    let path = agent.path();
                    if path
                        .extension()
                        .is_some_and(|extension| extension == "jsonl")
                    {
                        found.extend(Found::of(path, "claude", session.clone(), true));
                    }
                }
            } else if let Some(session) = name.strip_suffix(".jsonl").and_then(session_uuid) {
                found.extend(Found::of(path, "claude", session, false));
            }
        }
    }
    found
}

fn directories(root: &Path) -> Vec<PathBuf> {
    fs::read_dir(root)
        .map(|entries| {
            entries
                .flatten()
                .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
                .map(|entry| entry.path())
                .collect()
        })
        .unwrap_or_default()
}

/// 只看行首決定要不要整行：使用者行（提示詞與工具輸出）佔了逐字稿大部分的位元組，而且不含用量；
/// 這種行的頂層 type 寫在 message 之前，行首就看得到。
pub fn wanted(prefix: &[u8]) -> bool {
    type_at(prefix, 0).is_none_or(|(kind, _)| kind != b"user")
}

/// 一行逐字稿：用量、標題、工作目錄。
pub fn line(source: &mut Source, line: &[u8], fallback: u64, clock: &mut Clock) {
    // 先依行首與內容粗篩，只有可能有用的行才解析 JSON。
    let candidate = match type_at(&line[..line.len().min(PEEK)], 0) {
        Some((b"assistant" | b"message" | b"ai-title" | b"summary", _)) => true,
        _ => contains(line, b"\"usage\""),
    };
    if !candidate {
        return;
    }
    let Ok(parsed) = serde_json::from_slice::<ClaudeLine>(line) else {
        return;
    };
    if source.cwd.is_none() {
        source.cwd = parsed.cwd.filter(|cwd| !cwd.is_empty());
    }
    match parsed.kind.as_deref() {
        Some("assistant") => {
            if let Some(message) = parsed.message {
                let at = parsed.timestamp.as_deref().and_then(parse_timestamp);
                add(source, message, parsed.request_id, at, fallback, clock);
            }
        }
        Some("ai-title") => source.set_title(parsed.ai_title),
        Some("summary") => source.set_title(parsed.summary),
        _ => {}
    }
}

fn add(
    source: &mut Source,
    message: ClaudeMessage,
    request: Option<String>,
    at: Option<u64>,
    fallback: u64,
    clock: &mut Clock,
) {
    let model = message.model.unwrap_or_default();
    // CLI 自己合成的訊息（本機指令、錯誤提示）沒有呼叫 API。
    if model == "<synthetic>" {
        return;
    }
    let usage = &message.usage;
    let tokens = tokens(usage);
    if tokens.is_zero() {
        return;
    }
    let cost = pricing::claude_message(&model, usage);
    let at = at.unwrap_or_else(|| source.time_or(fallback));
    // 串流回覆會以同一個訊息 ID 寫好幾行、用量逐行更新：每則訊息只算一次，取最後一行。
    let key = message
        .id
        .or(request)
        .filter(|id| !id.is_empty())
        .map_or(0, |id| key_of(("claude", id)));
    let model = source.model_index(&model);
    source.put(Record {
        key,
        day: clock.day(at),
        at,
        model,
        tokens,
        cost,
    });
    source.last_at = source.last_at.max(at);
}

/// Claude 一則回覆的 `usage`：`input_tokens` 本來就不含快取。
pub fn tokens(usage: &Value) -> Tokens {
    Tokens {
        input: count(&usage["input_tokens"]),
        output: count(&usage["output_tokens"]),
        cache_read: count(&usage["cache_read_input_tokens"]),
        cache_write: count(&usage["cache_creation_input_tokens"]),
    }
}

/// Claude Code 逐字稿裡與用量有關的欄位。每個欄位都寬鬆解析：型別不符時當作沒有，
/// 不讓單一欄位讓整行作廢；訊息內容（可能很大）不建立任何結構，只略過。
#[derive(Deserialize, Default)]
#[serde(default)]
struct ClaudeLine {
    #[serde(rename = "type", deserialize_with = "text")]
    kind: Option<String>,
    #[serde(deserialize_with = "text")]
    cwd: Option<String>,
    #[serde(deserialize_with = "text")]
    timestamp: Option<String>,
    #[serde(rename = "requestId", deserialize_with = "text")]
    request_id: Option<String>,
    #[serde(deserialize_with = "object")]
    message: Option<ClaudeMessage>,
    #[serde(rename = "aiTitle", deserialize_with = "text")]
    ai_title: Option<String>,
    #[serde(deserialize_with = "text")]
    summary: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ClaudeMessage {
    #[serde(deserialize_with = "text")]
    id: Option<String>,
    #[serde(deserialize_with = "text")]
    model: Option<String>,
    usage: Value,
}
