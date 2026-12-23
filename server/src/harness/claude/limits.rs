//! Claude Code 紀錄裡的額度：用完額度時，CLI 在逐字稿寫一則 API 錯誤（`isApiErrorMessage`、`rate_limit`），
//! 那一句寫著是哪個時間窗、什麼時候重設（解析見 limit_message.rs）。平常的額度百分比由 statusLine 的 hook
//! 回報（quota.rs），不在紀錄裡。

use crate::harness::LimitHit;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::Path,
};

/// 找「用完額度」那一句只讀紀錄檔最後這麼多。
const HIT_TAIL: u64 = 256 * 1024;

/// 檔尾每個時間窗最新的「用完額度」。
pub fn hits(path: &Path, len: u64) -> Vec<LimitHit> {
    let mut bytes = Vec::new();
    let read = File::open(path).and_then(|mut file| {
        file.seek(SeekFrom::Start(len.saturating_sub(HIT_TAIL)))?;
        file.take(HIT_TAIL).read_to_end(&mut bytes)
    });
    if read.is_err() {
        return Vec::new();
    }
    let mut found: HashMap<String, LimitHit> = HashMap::new();
    for line in bytes.split(|byte| *byte == b'\n') {
        if memchr::memmem::find(line, b"\"isApiErrorMessage\":true").is_none()
            || memchr::memmem::find(line, b"hit your").is_none()
        {
            continue;
        }
        let Ok(value) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if value["error"] != "rate_limit" {
            continue;
        }
        let Some(at) = value["timestamp"]
            .as_str()
            .and_then(crate::transcript::parse_timestamp)
        else {
            continue;
        };
        let text = match &value["message"]["content"] {
            Value::String(text) => text.clone(),
            Value::Array(parts) => parts
                .iter()
                .filter_map(|part| part["text"].as_str())
                .collect::<Vec<_>>()
                .join(" "),
            _ => continue,
        };
        let Some(hit) = crate::limit_message::parse(&text, at) else {
            continue;
        };
        if found.get(&hit.kind).is_none_or(|known| at >= known.at) {
            found.insert(
                hit.kind.clone(),
                LimitHit {
                    kind: hit.kind,
                    resets_at: hit.resets_at,
                    at,
                },
            );
        }
    }
    found.into_values().collect()
}
