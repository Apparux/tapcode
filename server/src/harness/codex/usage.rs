//! Codex 的用量與對話名稱：每次回應後寫一個 token_count 事件（逐筆加總 `last_token_usage`），模型看最近一個
//! turn_context；子代理與自動審查另開 rollout，記著父對話（彙整時併入最上層的對話，見 usage.rs）。

use crate::{
    native::{modified_ms, session_uuid},
    pricing,
    transcript::{for_each_line, keep_head, parse_timestamp},
    usage::{
        count, identifier, key_of, object, text, type_at, Clock, Found, Record, Source, Tokens,
        TITLE_TEXT,
    },
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::BufReader,
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 所有的紀錄檔：`sessions/YYYY/MM/DD/rollout-*.jsonl` 與 `archived_sessions/` 下的同名檔案。
pub fn files(dir: &Path) -> Vec<Found> {
    let mut found = Vec::new();
    for root in ["sessions", "archived_sessions"] {
        let mut paths = Vec::new();
        rollouts(&dir.join(root), 4, &mut paths);
        for path in paths {
            let session = file_id(&path);
            found.extend(Found::of(path, "codex", session, false));
        }
    }
    found
}

fn rollouts(directory: &Path, depth: u32, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            if depth > 1 {
                rollouts(&path, depth - 1, out);
            }
            continue;
        }
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name.starts_with("rollout-") && name.ends_with(".jsonl") {
            out.push(path);
        }
    }
}

/// Codex 檔名結尾的對話 ID（`rollout-<時間>-<uuid>.jsonl`）；不是 UUID 時用整個檔名。
fn file_id(path: &Path) -> String {
    let stem = path
        .file_stem()
        .map(|stem| stem.to_string_lossy().into_owned())
        .unwrap_or_default();
    stem.char_indices()
        .rev()
        .nth(35)
        .and_then(|(index, _)| session_uuid(&stem[index..]))
        .unwrap_or(stem)
}

/// 只看行首決定要不要整行：每行依序是時間、序號、型別，然後才是內容；只需要這三種行。
pub fn wanted(prefix: &[u8]) -> bool {
    match type_at(prefix, 0) {
        Some((b"session_meta" | b"turn_context" | b"token_count", _)) => true,
        Some((b"event_msg", end)) => {
            type_at(prefix, end).is_none_or(|(kind, _)| kind == b"token_count")
        }
        Some(_) => false,
        None => true,
    }
}

/// 一行 rollout：用量、模型、工作目錄、父對話。
pub fn line(source: &mut Source, line: &[u8], fallback: u64, clock: &mut Clock) {
    let Ok(parsed) = serde_json::from_slice::<CodexLine>(line) else {
        return;
    };
    let Some(payload) = parsed.payload else {
        return;
    };
    match parsed.kind.as_deref() {
        Some("session_meta") if !source.meta => {
            source.meta = true;
            if let Some(id) = identifier(payload.id) {
                source.session = id;
            }
            if let Some(cwd) = payload.cwd.filter(|cwd| !cwd.is_empty()) {
                source.cwd = Some(cwd);
            }
            source.parent = identifier(payload.parent_thread_id);
        }
        Some("turn_context") => {
            if let Some(model) = payload.model.filter(|model| !model.is_empty()) {
                source.model = Some(source.model_index(&model));
            }
            if source.cwd.is_none() {
                source.cwd = payload.cwd.filter(|cwd| !cwd.is_empty());
            }
        }
        Some("event_msg") if payload.kind.as_deref() == Some("token_count") => {
            add(
                source,
                &payload.info,
                parsed.timestamp.as_deref(),
                fallback,
                clock,
            );
        }
        _ => {}
    }
}

/// Codex 每次回應後寫一個 token_count 事件：`last_token_usage` 是這次的用量，
/// `total_token_usage` 是累計。累計會因多個執行緒交錯寫入而忽大忽小，不能拿來相減；
/// 這裡逐筆加總 `last_token_usage`，累計與上一筆完全相同的事件（例如只更新額度）視為重送而略過。
fn add(
    source: &mut Source,
    info: &Value,
    timestamp: Option<&str>,
    fallback: u64,
    clock: &mut Clock,
) {
    let last = &info["last_token_usage"];
    if !last.is_object() {
        return;
    }
    let fields = |usage: &Value| {
        [
            "input_tokens",
            "cached_input_tokens",
            "cache_write_input_tokens",
            "output_tokens",
            "reasoning_output_tokens",
        ]
        .map(|key| count(&usage[key]))
    };
    let total = info["total_token_usage"]
        .is_object()
        .then(|| fields(&info["total_token_usage"]));
    if total.is_some() {
        if total == source.previous {
            return;
        }
        source.previous = total;
    }
    let usage = fields(last);
    let tokens = tokens(last);
    if tokens.is_zero() {
        return;
    }
    let at = timestamp
        .and_then(parse_timestamp)
        .unwrap_or_else(|| source.time_or(fallback));
    let key = key_of(("codex", timestamp, total, usage));
    let model = match source.model {
        Some(model) => model,
        None => source.model_index(""),
    };
    let cost = pricing::codex_request(&source.models[model as usize], last);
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

/// Codex 一次請求的 `last_token_usage`：`input_tokens` 已含快取讀取與寫入，這裡扣掉；
/// `output_tokens` 已含推理。
pub fn tokens(last: &Value) -> Tokens {
    let cached = count(&last["cached_input_tokens"]);
    let written = count(&last["cache_write_input_tokens"]);
    Tokens {
        input: count(&last["input_tokens"])
            .saturating_sub(cached)
            .saturating_sub(written),
        output: count(&last["output_tokens"]),
        cache_read: cached,
        cache_write: written,
    }
}

/// Codex 的對話名稱（`session_index.jsonl`）。
#[derive(Default)]
pub struct Titles {
    len: u64,
    modified: u64,
    names: HashMap<String, String>,
}

/// 對話的名稱（`session_index.jsonl`，同一對話改名時會再寫一行，以最後一行為準）。索引檔沒變就沿用上次讀的。
pub fn names(dir: &Path, cache: &Mutex<Titles>) -> HashMap<String, String> {
    let mut titles = cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    refresh_titles(&mut titles, dir);
    titles.names.clone()
}

fn refresh_titles(titles: &mut Titles, codex_home: &Path) {
    let path = codex_home.join("session_index.jsonl");
    let Ok(metadata) = fs::metadata(&path) else {
        *titles = Titles::default();
        return;
    };
    let modified = modified_ms(&metadata).unwrap_or(0);
    if metadata.len() == titles.len && modified == titles.modified {
        return;
    }
    let mut names = HashMap::new();
    if let Ok(file) = File::open(&path) {
        // 同一對話改名時會再寫一行，以最後一行為準。
        let _ = for_each_line(BufReader::new(file), 64 * 1024, |line| {
            if let Ok(value) = serde_json::from_slice::<Value>(line) {
                let name = value["thread_name"].as_str().map(str::trim).unwrap_or("");
                if let (Some(id), false) = (value["id"].as_str(), name.is_empty()) {
                    names.insert(id.to_string(), keep_head(name, TITLE_TEXT));
                }
            }
            true
        });
    }
    *titles = Titles {
        len: metadata.len(),
        modified,
        names,
    };
}

/// Codex rollout 的一行：`{"timestamp":…,"type":…,"payload":{…}}`。
#[derive(Deserialize, Default)]
#[serde(default)]
struct CodexLine {
    #[serde(deserialize_with = "text")]
    timestamp: Option<String>,
    #[serde(rename = "type", deserialize_with = "text")]
    kind: Option<String>,
    #[serde(deserialize_with = "object")]
    payload: Option<CodexPayload>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct CodexPayload {
    #[serde(rename = "type", deserialize_with = "text")]
    kind: Option<String>,
    #[serde(deserialize_with = "text")]
    id: Option<String>,
    #[serde(deserialize_with = "text")]
    cwd: Option<String>,
    #[serde(deserialize_with = "text")]
    model: Option<String>,
    #[serde(deserialize_with = "text")]
    parent_thread_id: Option<String>,
    info: Value,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_token_counts_are_read_for_usage_in_0_166_0() {
        // 真實紀錄（已去除內容）：token_usage_record 的數字與緊接著的 token_count 相同，只讀後者，
        // 每次回應才不會算兩次；world_state 不讀。
        let text = include_str!("testdata/0.166.0-parent.jsonl");
        let mut wanted_kinds = Vec::new();
        for raw in text.lines() {
            let line: Value = serde_json::from_str(raw).unwrap();
            let kind = match line["type"].as_str().unwrap() {
                "event_msg" => line["payload"]["type"].as_str().unwrap(),
                kind => kind,
            };
            if wanted(&raw.as_bytes()[..raw.len().min(crate::usage::PEEK)]) {
                wanted_kinds.push(kind.to_string());
            }
        }
        let counts = |kind: &str| wanted_kinds.iter().filter(|found| *found == kind).count();
        assert_eq!(counts("session_meta"), 1);
        assert_eq!(counts("turn_context"), 1);
        assert_eq!(counts("token_count"), 5);
        assert_eq!(counts("token_usage_record"), 0);
        assert_eq!(counts("world_state"), 0);
        assert_eq!(wanted_kinds.len(), 7);
    }

    #[test]
    fn raw_response_completed_is_not_wanted_for_usage_in_0_177_3() {
        let text = include_str!("testdata/0.177.3.jsonl");
        let mut wanted_kinds = Vec::new();
        for raw in text.lines() {
            let value: Value = serde_json::from_str(raw).unwrap();
            let kind = match value["type"].as_str().unwrap() {
                "event_msg" => value["payload"]["type"].as_str().unwrap(),
                kind => kind,
            };
            if wanted(&raw.as_bytes()[..raw.len().min(crate::usage::PEEK)]) {
                wanted_kinds.push(kind.to_string());
            }
        }
        let counts = |kind: &str| wanted_kinds.iter().filter(|found| *found == kind).count();
        assert_eq!(counts("session_meta"), 1);
        assert_eq!(counts("turn_context"), 1);
        assert_eq!(counts("token_count"), 1);
        assert_eq!(counts("raw_response_completed"), 0);
        assert_eq!(counts("configuration_update"), 0);
        assert_eq!(wanted_kinds.len(), 3);
    }
}
