//! Claude Code 的子代理（Agent／Task 工具開出來的）：每個子代理的紀錄放在主對話的
//! `<會話>/subagents/agent-<id>.jsonl`，旁邊的 `agent-<id>.meta.json` 記著類型、說明，以及主對話
//! 裡是哪一次工具呼叫開的（toolUseId）。

use super::parse::{self, Parser};
use crate::{
    subagents::{now_ms, valid_id, Subagent, STALE_MS},
    transcript::{self, Limits, Page, Window},
};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 首次掃描大型主對話時最多往回讀的位元組數（後續變長時只增量往後讀）。
const PARENT_TAIL: u64 = 4 * 1024 * 1024;
/// 子代理紀錄檔首指紋長度（偵測原地截斷重寫或整檔替換）。
const HEAD_SAMPLE_BYTES: usize = 128;
/// 子代理紀錄快取的檔案數上限。
const CHILD_LIMIT: usize = 2048;

/// 主對話從程序登記（`sessions/<pid>.json`）讀到的忙閒狀態。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum RegistryState {
    /// 無對應的存活程序登記（例如舊版 CLI 或未建程序登記檔）：只靠 `paused` 待回數判斷是否在等背景子代理。
    #[default]
    Unknown,
    /// 程序登記顯示閒置（`idle` 或 `shell`）：主對話明確不在執行，也不在等子代理。
    Idle,
    /// 程序登記顯示忙碌（`busy` 或 `waiting`），附最早存活程序的啟動時刻（選填）。
    Busy { started_at: Option<u64> },
}

/// 子代理的紀錄裡算出來的部分。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct Stats {
    started_at: Option<u64>,
    updated_at: Option<u64>,
    tools: u32,
    finished: bool,
    /// 已有明確中止證據（CLI 合成錯誤、模型拒絕或其他終止原因、使用者中斷標記）。
    aborted: bool,
    /// 最後一行顯示仍在等待模型回應或仍在串流輸出區塊。
    waiting_model: bool,
}

/// 單一子代理紀錄檔的增量掃描狀態：記住最後一個完整行之後的位移與檔首指紋，檔案變長時只讀新追加的完整行，
/// 截斷或改寫時自動從頭重掃。
#[derive(Debug, Clone)]
struct ChildScan {
    len: u64,
    scanned: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    head: [u8; HEAD_SAMPLE_BYTES],
    head_len: usize,
    stats: Stats,
}

impl Default for ChildScan {
    fn default() -> Self {
        Self {
            len: 0,
            scanned: 0,
            modified: None,
            #[cfg(unix)]
            dev: 0,
            #[cfg(unix)]
            ino: 0,
            head: [0u8; HEAD_SAMPLE_BYTES],
            head_len: 0,
            stats: Stats::default(),
        }
    }
}

impl ChildScan {
    fn matches_meta(&self, meta: &fs::Metadata) -> bool {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if self.dev != meta.dev() || self.ino != meta.ino() {
                return false;
            }
        }
        self.len == meta.len() && self.modified == meta.modified().ok()
    }

    /// 驗證檔首指紋並從 `scanned` 增量讀取至 `meta.len()` 的完整換行結尾行，傳回本次新掃描的位元組數。
    fn advance(&mut self, path: &Path, meta: &fs::Metadata) -> Option<u64> {
        let len = meta.len();
        let mut file = File::open(path).ok()?;
        let sample_len = (len as usize).min(HEAD_SAMPLE_BYTES);
        let mut current_head = [0u8; HEAD_SAMPLE_BYTES];
        if sample_len > 0 && file.read_exact(&mut current_head[..sample_len]).is_err() {
            return None;
        }
        let inode_changed = {
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                self.scanned > 0 && (self.dev != meta.dev() || self.ino != meta.ino())
            }
            #[cfg(not(unix))]
            {
                false
            }
        };
        let head_changed = self.head_len > 0
            && (sample_len < self.head_len
                || current_head[..self.head_len] != self.head[..self.head_len]);
        if len < self.scanned || inode_changed || head_changed {
            *self = Self::default();
        }
        if sample_len > self.head_len {
            self.head[..sample_len].copy_from_slice(&current_head[..sample_len]);
            self.head_len = sample_len;
        }
        let prev_scanned = self.scanned;
        if len > self.scanned {
            file.seek(SeekFrom::Start(self.scanned)).ok()?;
            let reader = BufReader::with_capacity(64 * 1024, file.take(len - self.scanned));
            let stats = &mut self.stats;
            let end = transcript::for_each_line_from(
                reader,
                transcript::LINE_LIMIT,
                self.scanned,
                |_, raw| {
                    apply_child_line(raw, stats);
                    true
                },
            )
            .ok()?;
            self.scanned = end;
        }
        self.len = len;
        self.modified = meta.modified().ok();
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            self.dev = meta.dev();
            self.ino = meta.ino();
        }
        Some(self.scanned.saturating_sub(prev_scanned))
    }
}

/// 主對話逐字稿增量整理出的結清與停止狀態，搭配 `parse::paused` 按檔案長度快取。
#[derive(Debug, Clone, Default)]
struct ParentState {
    len: u64,
    scanned: u64,
    paused_agents: u64,
    /// 最近一次結清（`turn_duration` 待回子代理數為 0，或主對話使用者中斷）的時間戳。
    last_settled_at: Option<u64>,
    /// 主對話對某個任務 ID 呼叫 `TaskStop`／`KillShell`／`KillBash` 或收到失敗／被殺通知的最後時間戳。
    stopped_tasks: HashMap<String, Option<u64>>,
}

/// 子代理的紀錄與主對話狀態快取，檔案未變時沿用，變長時只增量往後讀。
#[derive(Default)]
pub struct Cache {
    cache: Mutex<HashMap<PathBuf, ChildScan>>,
    parents: Mutex<HashMap<PathBuf, ParentState>>,
    #[cfg(test)]
    child_bytes: std::sync::atomic::AtomicU64,
}

/// 主對話的紀錄（`<會話>.jsonl`）→ 它的子代理資料夾（`<會話>/subagents/`）。
pub fn folder(transcript: &Path) -> PathBuf {
    transcript.with_extension("").join("subagents")
}

impl Cache {
    /// 清除解析快取：全部重新計算。
    pub fn clear(&self) {
        self.cache.lock().unwrap().clear();
        self.parents.lock().unwrap().clear();
    }

    /// 主對話開過的子代理（未提供程序登記時只依 `parse::paused` 待回數放寬逾時）。
    pub fn list(&self, transcript: &Path, live: bool) -> Vec<Subagent> {
        self.list_with(transcript, live, RegistryState::Unknown)
    }

    /// 主對話開過的子代理，新的在前。`live` 表示主對話的 CLI 還在跑；`registry` 為程序登記的忙閒狀態。
    pub fn list_with(
        &self,
        transcript: &Path,
        live: bool,
        registry: RegistryState,
    ) -> Vec<Subagent> {
        let dir = folder(transcript);
        let Ok(items) = fs::read_dir(&dir) else {
            return Vec::new();
        };
        let parent = if live {
            self.parent_state(transcript)
        } else {
            ParentState::default()
        };
        let main_executing = live
            && match registry {
                RegistryState::Busy { .. } => true,
                RegistryState::Idle => false,
                RegistryState::Unknown => parent.paused_agents > 0,
            };
        let proc_started_at = match registry {
            RegistryState::Busy { started_at } => started_at,
            _ => None,
        };
        let now = now_ms();
        let mut list = Vec::new();
        for item in items.flatten() {
            let name = item.file_name().into_string().unwrap_or_default();
            let Some(id) = name
                .strip_prefix("agent-")
                .and_then(|rest| rest.strip_suffix(".meta.json"))
                .filter(|id| valid_id(id))
            else {
                continue;
            };
            let meta: Value = fs::read(item.path())
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            let Some(stats) = self.stats(&dir.join(format!("agent-{id}.jsonl"))) else {
                continue;
            };
            let tool_use_id = meta["toolUseId"].as_str().map(String::from);
            let background = meta["requestShape"] == "background";
            let stop_entry = parent.stopped_tasks.get(id).or_else(|| {
                tool_use_id
                    .as_deref()
                    .and_then(|tid| parent.stopped_tasks.get(tid))
            });
            let stopped_by_parent =
                stop_entry.is_some_and(|stop_at| match (stats.updated_at, *stop_at) {
                    (Some(u_at), Some(s_at)) => u_at <= s_at.saturating_add(1_000),
                    _ => true,
                });
            let before_current_proc = match (stats.updated_at, proc_started_at) {
                (Some(u_at), Some(p_at)) => u_at < p_at,
                _ => false,
            };
            let after_last_settle = match (stats.updated_at, parent.last_settled_at) {
                (Some(u_at), Some(s_at)) => u_at > s_at,
                (None, Some(_)) => false,
                (_, None) => true,
            };
            let fresh = stats
                .updated_at
                .is_some_and(|at| now.saturating_sub(at) < STALE_MS);
            let state = if stats.finished {
                "done"
            } else if !live || stats.aborted || stopped_by_parent || before_current_proc {
                "stopped"
            } else if fresh || (main_executing && after_last_settle && stats.waiting_model) {
                "running"
            } else {
                "stopped"
            };
            list.push(Subagent {
                id: id.into(),
                tool_use_id,
                agent_type: meta["agentType"]
                    .as_str()
                    .filter(|kind| !kind.is_empty())
                    .unwrap_or("general-purpose")
                    .into(),
                description: meta["description"].as_str().unwrap_or_default().into(),
                background,
                started_at: stats.started_at,
                updated_at: stats.updated_at,
                tools: stats.tools,
                state,
                nickname: None,
                cli: "claude",
            });
        }
        list.sort_by_key(|agent| std::cmp::Reverse(agent.started_at.unwrap_or(0)));
        list
    }

    fn stats(&self, path: &Path) -> Option<Stats> {
        let meta = path.metadata().ok()?;
        let mut scan = {
            let mut guard = self.cache.lock().ok()?;
            if let Some(hit) = guard.get(path).filter(|scan| scan.matches_meta(&meta)) {
                return Some(hit.stats.clone());
            }
            guard.remove(path).unwrap_or_default()
        };
        let _read = scan.advance(path, &meta)?;
        #[cfg(test)]
        self.child_bytes
            .fetch_add(_read, std::sync::atomic::Ordering::Relaxed);
        let stats = scan.stats.clone();
        if let Ok(mut guard) = self.cache.lock() {
            let keep_existing = guard.get(path).is_some_and(|existing| {
                existing.matches_meta(&meta) && existing.scanned >= scan.scanned
            });
            if !keep_existing {
                if guard.len() >= CHILD_LIMIT && !guard.contains_key(path) {
                    guard.clear();
                }
                guard.insert(path.to_path_buf(), scan);
            }
        }
        Some(stats)
    }

    fn parent_state(&self, transcript: &Path) -> ParentState {
        let Ok(meta) = transcript.metadata() else {
            return ParentState::default();
        };
        let len = meta.len();
        let mut entry = self
            .parents
            .lock()
            .ok()
            .and_then(|guard| guard.get(transcript).cloned())
            .unwrap_or_default();
        if entry.len == len && entry.scanned == len {
            return entry;
        }
        if len < entry.scanned {
            entry = ParentState::default();
        }
        if len > entry.scanned {
            advance_parent_scan(transcript, len, &mut entry);
        }
        entry.len = len;
        entry.paused_agents = parse::paused(transcript).map_or(0, |paused| paused.agents);
        if let Ok(mut guard) = self.parents.lock() {
            if guard.len() >= 256 && !guard.contains_key(transcript) {
                guard.clear();
            }
            guard.insert(transcript.to_path_buf(), entry.clone());
        }
        entry
    }
}

/// 處理子代理紀錄的單一完整行：更新開始與最後時間、工具呼叫次數、是否正常完成、是否明確中止、是否仍在等模型或輸出中。
fn apply_child_line(line: &[u8], stats: &mut Stats) {
    if line.len() > transcript::LINE_LIMIT {
        return;
    }
    let Ok(value) = serde_json::from_slice::<Value>(line) else {
        return;
    };
    let kind = value["type"].as_str();
    let at = value["timestamp"]
        .as_str()
        .and_then(transcript::parse_timestamp);
    match kind {
        Some("assistant") => {
            if let Some(at) = at {
                stats.started_at = stats.started_at.or(Some(at));
                stats.updated_at = Some(at);
            }
            if value["isApiErrorMessage"].as_bool() == Some(true) {
                stats.finished = false;
                stats.aborted = true;
                stats.waiting_model = false;
                return;
            }
            let blocks = value["message"]["content"].as_array();
            let calls: Vec<&str> = blocks
                .into_iter()
                .flatten()
                .filter(|block| block["type"] == "tool_use")
                .map(|block| block["name"].as_str().unwrap_or_default())
                .collect();
            stats.tools += calls
                .iter()
                .filter(|name| **name != "SubagentHandback")
                .count() as u32;
            if !calls.is_empty() {
                stats.finished = false;
                stats.aborted = false;
                stats.waiting_model = false;
                return;
            }
            let text = blocks
                .into_iter()
                .flatten()
                .any(|block| block["type"] == "text");
            let thinking = blocks.into_iter().flatten().any(|block| {
                matches!(
                    block["type"].as_str(),
                    Some("thinking" | "redacted_thinking")
                )
            });
            match value["message"]["stop_reason"].as_str() {
                // 僅有文字或 thinking、且 stop_reason 為 tool_use：後續大型工具呼叫仍在輸出中。
                Some("tool_use") => {
                    stats.finished = false;
                    stats.aborted = false;
                    stats.waiting_model = text || thinking;
                }
                // 僅有 thinking 的 end_turn 行仍在輸出文字；寫出文字（或無 thinking）後本輪完成。
                Some("end_turn") => {
                    let still_streaming = thinking && !text;
                    stats.finished = !still_streaming;
                    stats.aborted = false;
                    stats.waiting_model = still_streaming;
                }
                // 相容未寫 stop_reason 欄位的舊版紀錄。
                None => {
                    stats.finished = text;
                    stats.aborted = false;
                    stats.waiting_model = thinking && !text;
                }
                // refusal、stop_sequence、max_tokens 等其他結束原因視為本輪已中止結束。
                Some(_) => {
                    stats.finished = false;
                    stats.aborted = true;
                    stats.waiting_model = false;
                }
            }
        }
        Some("user") => {
            if let Some(at) = at {
                stats.started_at = stats.started_at.or(Some(at));
                stats.updated_at = Some(at);
            }
            if value["toolEndsTurn"] == true {
                stats.finished = true;
                stats.aborted = false;
                stats.waiting_model = false;
            } else if is_user_interrupt(&value) {
                stats.finished = false;
                stats.aborted = true;
                stats.waiting_model = false;
            } else {
                stats.finished = false;
                stats.aborted = false;
                stats.waiting_model = true;
            }
        }
        Some("api-request") => {
            if let Some(at) = at {
                stats.started_at = stats.started_at.or(Some(at));
                stats.updated_at = Some(at);
            }
            stats.finished = false;
            stats.aborted = false;
            stats.waiting_model = true;
        }
        Some("system") => {
            if value["subtype"] == "api_error" {
                if let Some(at) = at {
                    stats.started_at = stats.started_at.or(Some(at));
                    stats.updated_at = Some(at);
                }
                stats.waiting_model = value["retryInMs"].is_number();
            } else if value["subtype"] == "turn_duration" {
                stats.waiting_model = false;
            }
        }
        _ => {}
    }
}

fn is_user_interrupt(line: &Value) -> bool {
    match &line["message"]["content"] {
        Value::String(text) => text.starts_with("[Request interrupted by user"),
        Value::Array(blocks) => blocks.iter().any(|block| {
            block["type"] == "text"
                && block["text"]
                    .as_str()
                    .is_some_and(|text| text.starts_with("[Request interrupted by user"))
        }),
        _ => false,
    }
}

/// 增量讀取主對話新寫入的片段，記錄歸零的 `turn_duration`、使用者中斷與 `TaskStop` 等停止紀錄。
fn advance_parent_scan(path: &Path, len: u64, entry: &mut ParentState) {
    let read_slice = if entry.scanned == 0 && len > PARENT_TAIL {
        parse::read_tail_bytes(path, PARENT_TAIL).map(|(start, bytes)| (start, bytes, start > 0))
    } else {
        File::open(path).ok().and_then(|mut file| {
            let start = entry.scanned;
            file.seek(SeekFrom::Start(start)).ok()?;
            let mut bytes = Vec::new();
            file.take(len.saturating_sub(start))
                .read_to_end(&mut bytes)
                .ok()?;
            Some((start, bytes, false))
        })
    };
    let Some((start, bytes, skip_partial_head)) = read_slice else {
        return;
    };
    if bytes.is_empty() {
        return;
    }
    let (complete, trailing) = match bytes.iter().rposition(|&b| b == b'\n') {
        Some(last_nl) => (&bytes[..=last_nl], &bytes[last_nl + 1..]),
        None => (&[][..], &bytes[..]),
    };
    let mut skipped_head = !skip_partial_head;
    if !complete.is_empty() {
        for raw in complete.split(|&b| b == b'\n') {
            if !skipped_head {
                skipped_head = true;
                continue;
            }
            inspect_parent_line(raw, entry);
        }
        entry.scanned = start + complete.len() as u64;
    }
    if !trailing.is_empty() && skipped_head && serde_json::from_slice::<Value>(trailing).is_ok() {
        inspect_parent_line(trailing, entry);
        entry.scanned = start + bytes.len() as u64;
    }
}

fn inspect_parent_line(raw: &[u8], entry: &mut ParentState) {
    if raw.is_empty()
        || raw.len() > transcript::LINE_LIMIT
        || memchr::memmem::find(raw, b"\"api-request-blob\"").is_some()
    {
        return;
    }
    let has_turn = memchr::memmem::find(raw, b"\"turn_duration\"").is_some();
    let has_stop_tool = memchr::memmem::find(raw, b"TaskStop").is_some()
        || memchr::memmem::find(raw, b"KillShell").is_some()
        || memchr::memmem::find(raw, b"KillBash").is_some();
    let has_notif = memchr::memmem::find(raw, b"<task-notification>").is_some();
    let has_interrupt = memchr::memmem::find(raw, b"[Request interrupted by user").is_some();
    if !(has_turn || has_stop_tool || has_notif || has_interrupt) {
        return;
    }
    let Ok(line) = serde_json::from_slice::<Value>(raw) else {
        return;
    };
    if line["isSidechain"].as_bool() == Some(true) {
        return;
    }
    let at = line["timestamp"]
        .as_str()
        .and_then(transcript::parse_timestamp);
    match line["type"].as_str() {
        Some("system") if line["subtype"] == "turn_duration" => {
            if transcript::number(&line["pendingBackgroundAgentCount"]).unwrap_or(0) == 0 {
                entry.last_settled_at = at.or(entry.last_settled_at);
            }
        }
        Some("assistant") if has_stop_tool => {
            for block in line["message"]["content"].as_array().into_iter().flatten() {
                if block["type"] != "tool_use" {
                    continue;
                }
                let name = block["name"].as_str().unwrap_or_default();
                if matches!(name, "TaskStop" | "KillShell" | "KillBash") {
                    for key in ["task_id", "shell_id", "bash_id"] {
                        if let Some(target) = block["input"][key].as_str().filter(|s| !s.is_empty())
                        {
                            entry.stopped_tasks.insert(target.to_string(), at);
                        }
                    }
                }
            }
        }
        Some("user") => {
            if is_user_interrupt(&line) {
                entry.last_settled_at = at.or(entry.last_settled_at);
            }
            if has_notif {
                if let Some(text) = parse::result_text(&line["message"]["content"]) {
                    record_terminal_notifications(&text, at, entry);
                }
            }
        }
        Some("attachment") if has_notif => {
            if let Some(text) = line["attachment"]["prompt"].as_str() {
                record_terminal_notifications(text, at, entry);
            }
        }
        Some("queue-operation") if has_notif => {
            if let Some(text) = line["content"].as_str() {
                record_terminal_notifications(text, at, entry);
            }
        }
        _ => {}
    }
}

fn record_terminal_notifications(text: &str, at: Option<u64>, entry: &mut ParentState) {
    for (task, status) in parse::notifications(text) {
        if matches!(status.as_str(), "killed" | "stopped" | "failed") {
            entry.stopped_tasks.insert(task, at);
        }
    }
}

/// 讀子代理的過程（跟主對話一樣依視窗讀，事件的樣子也一樣）。
pub fn read(
    transcript: &Path,
    id: &str,
    window: Window,
    cwd: Option<&str>,
) -> std::io::Result<Page> {
    if !valid_id(id) {
        return Err(std::io::ErrorKind::NotFound.into());
    }
    let path = folder(transcript).join(format!("agent-{id}.jsonl"));
    transcript::read_with(
        &path,
        window,
        &Limits::default(),
        Parser::subagent(cwd.map(String::from)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn write(path: &Path, lines: &[Value]) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        fs::write(path, text).unwrap();
    }

    #[test]
    fn lists_running_done_and_stopped_subagents() {
        let directory = tempfile::tempdir().unwrap();
        let main = directory.path().join("s1.jsonl");
        fs::write(&main, "").unwrap();
        let dir = folder(&main);
        let now = now_ms();
        let at = |ms: u64| {
            let seconds = (ms / 1000) as i64;
            chrono_like(seconds)
        };
        // 做完：最後交回結果
        write(
            &dir.join("agent-a1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 60_000),"message":{"role":"user","content":"找出解析器"}}),
                json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 50_000),"message":{"content":[{"type":"tool_use","id":"t1","name":"Grep","input":{"pattern":"fn parse"}}]}}),
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 49_000),"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"src/a.rs"}]}}),
                json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 40_000),"message":{"content":[{"type":"tool_use","id":"t2","name":"SubagentHandback","input":{"message":"## 結果\n\n在 src/a.rs"}}]}}),
                json!({"type":"user","isSidechain":true,"toolEndsTurn":true,"timestamp":at(now - 39_000),"message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"ok"}]}}),
            ],
        );
        fs::write(
            dir.join("agent-a1.meta.json"),
            r#"{"agentType":"Explore","description":"找解析器","toolUseId":"toolu_1","requestShape":"background"}"#,
        )
        .unwrap();
        // 還在做：最後一行是工具呼叫，剛寫的
        write(
            &dir.join("agent-b2.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 20_000),"message":{"role":"user","content":"跑測試"}}),
                json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 5_000),"message":{"content":[{"type":"tool_use","id":"t3","name":"Bash","input":{"command":"cargo test"}}]}}),
            ],
        );
        fs::write(
            dir.join("agent-b2.meta.json"),
            r#"{"agentType":"general-purpose","description":"跑測試","toolUseId":"toolu_2"}"#,
        )
        .unwrap();
        let agents = Cache::default();
        let list = agents.list(&main, true);
        assert_eq!(list.len(), 2);
        assert_eq!(
            (list[0].id.as_str(), list[0].state, list[0].tools),
            ("b2", "running", 1)
        );
        assert_eq!(
            (list[1].id.as_str(), list[1].state, list[1].tools),
            ("a1", "done", 1)
        );
        assert!(list[1].background);
        assert_eq!(list[1].agent_type, "Explore");
        assert_eq!(list[1].tool_use_id.as_deref(), Some("toolu_1"));
        // 主對話的 CLI 不在跑：沒做完的算中斷
        assert_eq!(agents.list(&main, false)[0].state, "stopped");

        // 過程：交回的結果是最後一則回覆
        let page = read(&main, "a1", Window::Tail, None).unwrap();
        let events = serde_json::to_value(&page.events).unwrap();
        let kinds: Vec<&str> = events
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|event| event["kind"].as_str())
            .collect();
        assert!(kinds.contains(&"user"), "{kinds:?}");
        assert_eq!(kinds.last(), Some(&"assistant"), "{kinds:?}");
        assert!(read(&main, "../x", Window::Tail, None).is_err());
    }

    #[test]
    fn text_block_with_tool_use_stop_reason_is_still_running() {
        // 真實 2.1.321 子代理紀錄截段（已去除私人內容，與 testdata/2.1.321.jsonl 第 1–3 行及
        // 串流大型 Write 參數時的紀錄結構相同）：同一 message.id 先寫出 thinking 與 text 區塊行，
        // stop_reason 為 "tool_use"，約一至兩分鐘後才寫出 apiBlockIndex: 2 的 Write tool_use 行。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000100.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        let sample: Vec<Value> = include_str!("testdata/2.1.321.jsonl")
            .lines()
            .take(3)
            .map(|raw| serde_json::from_str::<Value>(raw).unwrap())
            .collect();
        let mut agent_lines = sample;
        agent_lines[0]["timestamp"] = json!(at(now - 95_000));
        agent_lines[1]["timestamp"] = json!(at(now - 82_000));
        agent_lines[2]["timestamp"] = json!(at(now - 80_000));
        assert_eq!(agent_lines[2]["message"]["stop_reason"], "tool_use");
        assert_eq!(agent_lines[2]["message"]["content"][0]["type"], "text");

        let agent_path = dir.join("agent-a4523609eded42c18.jsonl");
        write(&agent_path, &agent_lines);
        fs::write(
            dir.join("agent-a4523609eded42c18.meta.json"),
            r#"{"agentType":"general-purpose","description":"撰写验证报告","toolUseId":"toolu_write_1","requestShape":"background"}"#,
        )
        .unwrap();

        write(
            &main,
            &[
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(now - 100_000),"message":{"role":"user","content":"开始批次检查"}}),
                json!({"type":"assistant","isSidechain":false,"version":"2.1.321","timestamp":at(now - 96_000),"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已启动子代理。"}]}}),
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(now - 95_000),"durationMs":4_000,"pendingBackgroundAgentCount":1,"pendingWorkflowCount":0}),
            ],
        );

        let cache = Cache::default();
        let list = cache.list(&main, true);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "a4523609eded42c18");
        assert_eq!(list[0].state, "running");
        assert_eq!(list[0].tools, 0);

        // 80 秒後大型 Write 的 tool_use 區塊寫出，狀態維持 running，工具呼叫次數變為 1。
        let mut write_block = agent_lines[2].clone();
        write_block["apiBlockIndex"] = json!(2);
        write_block["timestamp"] = json!(at(now - 1_000));
        write_block["message"]["content"] = json!([{
            "type": "tool_use",
            "id": "toolu_01write",
            "name": "Write",
            "input": {"file_path": "/work/app/report.md", "content": "示例报告内容"}
        }]);
        agent_lines.push(write_block);
        write(&agent_path, &agent_lines);

        let list = cache.list(&main, true);
        assert_eq!(list[0].state, "running");
        assert_eq!(list[0].tools, 1);
    }

    #[test]
    fn assistant_text_ending_with_end_turn_is_done() {
        // 真實 2.1.321 結構：以純文字 stop_reason: "end_turn" 結束（未呼叫 SubagentHandback）的子代理算已完成；
        // 先寫出純 thinking 區塊行時尚未完成，待 text 區塊行寫出後才轉為 done。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000101.jsonl");
        fs::write(&main, "").unwrap();
        let dir = folder(&main);
        let now = now_ms();
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        let agent_path = dir.join("agent-a3a2e16c8b1d867c6.jsonl");
        let mut lines = vec![
            json!({
                "parentUuid": null,
                "isSidechain": true,
                "agentId": "a3a2e16c8b1d867c6",
                "type": "user",
                "timestamp": at(now - 30_000),
                "version": "2.1.321",
                "message": {"role": "user", "content": "检查配置项"}
            }),
            json!({
                "parentUuid": "u1",
                "isSidechain": true,
                "agentId": "a3a2e16c8b1d867c6",
                "type": "assistant",
                "apiBlockIndex": 0,
                "timestamp": at(now - 10_000),
                "version": "2.1.321",
                "message": {
                    "id": "msg_01end",
                    "type": "message",
                    "role": "assistant",
                    "stop_reason": "end_turn",
                    "content": [{"type": "thinking", "thinking": "核对完成", "signature": "sig"}]
                }
            }),
        ];
        write(&agent_path, &lines);
        fs::write(
            dir.join("agent-a3a2e16c8b1d867c6.meta.json"),
            r#"{"agentType":"Explore","description":"检查配置项","toolUseId":"toolu_end_1","requestShape":"background"}"#,
        )
        .unwrap();

        let cache = Cache::default();
        assert_eq!(cache.list(&main, true)[0].state, "running");

        lines.push(json!({
            "parentUuid": "u2",
            "isSidechain": true,
            "agentId": "a3a2e16c8b1d867c6",
            "type": "assistant",
            "apiBlockIndex": 1,
            "timestamp": at(now - 9_000),
            "version": "2.1.321",
            "message": {
                "id": "msg_01end",
                "type": "message",
                "role": "assistant",
                "stop_reason": "end_turn",
                "content": [{"type": "text", "text": "配置项均符合要求。"}]
            }
        }));
        // CLI 在回合結尾追加的內部統計行不得覆蓋已完成狀態。
        lines.push(json!({
            "type": "tools-used",
            "tools": [],
            "sessionId": "00000000-0000-4000-8000-000000000101"
        }));
        write(&agent_path, &lines);

        assert_eq!(cache.list(&main, true)[0].state, "done");
        assert_eq!(cache.list(&main, false)[0].state, "done");

        // 相容未寫 stop_reason 欄位的舊版紀錄：無工具呼叫且有文字時仍視為已完成。
        write(
            &dir.join("agent-legacy1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 20_000),"message":{"role":"user","content":"旧版检查"}}),
                json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 15_000),"message":{"role":"assistant","content":[{"type":"text","text":"已完成检查。"}]}}),
            ],
        );
        fs::write(
            dir.join("agent-legacy1.meta.json"),
            r#"{"agentType":"Explore","description":"旧版检查","toolUseId":"toolu_legacy"}"#,
        )
        .unwrap();
        let by_id: HashMap<String, String> = cache
            .list(&main, true)
            .into_iter()
            .map(|a| (a.id, a.state.to_string()))
            .collect();
        assert_eq!(by_id["legacy1"], "done");
    }

    #[test]
    fn waiting_for_model_past_stale_limit_stays_running_while_main_waits() {
        // 真實 2.1.321 結構（重現兩個背景子代理送出 tool_result 與 api-request 後等待模型回應 18.6 分鐘、
        // 超過 STALE_MS 15 分鐘，期間主對話停在 turn_duration pendingBackgroundAgentCount: 2 的情境）：
        // 兩個仍在等模型回應的子代理皆保持 running，不因超過 15 分鐘而誤判為 stopped。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000102.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let nineteen_min_ago = now - (19 * 60 * 1000);
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        // 子代理一：最後一行為 tool_result 後接 api-request，距今 19 分鐘。
        write(
            &dir.join("agent-a7360252de319a7be.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"a7360252de319a7be","version":"2.1.321","timestamp":at(nineteen_min_ago - 20_000),"message":{"role":"user","content":"分析模块依赖"}}),
                json!({"type":"assistant","isSidechain":true,"agentId":"a7360252de319a7be","version":"2.1.321","apiBlockIndex":0,"timestamp":at(nineteen_min_ago - 10_000),"message":{"id":"msg_1","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_r1","name":"Read","input":{"file_path":"/work/app/lib.rs"}}]}}),
                json!({"type":"user","isSidechain":true,"agentId":"a7360252de319a7be","version":"2.1.321","timestamp":at(nineteen_min_ago - 2_000),"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_r1","content":"pub mod core;"}]}}),
                json!({"type":"api-request","id":"req_01","sessionId":"00000000-0000-4000-8000-000000000102","timestamp":at(nineteen_min_ago)}),
            ],
        );
        fs::write(
            dir.join("agent-a7360252de319a7be.meta.json"),
            r#"{"agentType":"Explore","description":"分析模块依赖","toolUseId":"toolu_bg_a","requestShape":"background"}"#,
        )
        .unwrap();

        // 子代理二：最後一行為 tool_result（後接內部 read_truncation_notice 附件），距今 19 分鐘。
        write(
            &dir.join("agent-a89f76cd48f02f25b.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"a89f76cd48f02f25b","version":"2.1.321","timestamp":at(nineteen_min_ago - 25_000),"message":{"role":"user","content":"核对接口定义"}}),
                json!({"type":"assistant","isSidechain":true,"agentId":"a89f76cd48f02f25b","version":"2.1.321","apiBlockIndex":0,"timestamp":at(nineteen_min_ago - 15_000),"message":{"id":"msg_2","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_r2","name":"Read","input":{"file_path":"/work/app/api.rs"}}]}}),
                json!({"type":"user","isSidechain":true,"agentId":"a89f76cd48f02f25b","version":"2.1.321","timestamp":at(nineteen_min_ago - 1_000),"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_r2","content":"pub struct Api;"}]}}),
                json!({"type":"attachment","isSidechain":true,"agentId":"a89f76cd48f02f25b","version":"2.1.321","timestamp":at(nineteen_min_ago - 1_000),"attachment":{"type":"read_truncation_notice","banner":"[Truncated]","toolUseID":"toolu_r2"}}),
            ],
        );
        fs::write(
            dir.join("agent-a89f76cd48f02f25b.meta.json"),
            r#"{"agentType":"Explore","description":"核对接口定义","toolUseId":"toolu_bg_b","requestShape":"background"}"#,
        )
        .unwrap();

        write(
            &main,
            &[
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(nineteen_min_ago - 30_000),"message":{"role":"user","content":"并行检查两个模块"}}),
                json!({"type":"assistant","isSidechain":false,"version":"2.1.321","timestamp":at(nineteen_min_ago - 26_000),"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已启动两个后台子代理。"}]}}),
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(nineteen_min_ago - 25_000),"durationMs":4_000,"pendingBackgroundAgentCount":2,"pendingWorkflowCount":0}),
            ],
        );

        assert_eq!(
            parse::paused(&main),
            Some(crate::transcript::Paused {
                agents: 2,
                workflows: 0,
            })
        );

        let cache = Cache::default();
        let list = cache.list(&main, true);
        assert_eq!(list.len(), 2);
        assert!(
            list.iter().all(|agent| agent.state == "running"),
            "{list:?}"
        );
    }

    #[test]
    fn inactive_main_conversation_falls_back_to_time_based_judgment() {
        // 主對話已不在執行時依原有時間規則判斷：
        // 1. 主對話 CLI 程序已結束（live == false）：未完成的子代理（即使最後一行是 api-request）皆為 stopped；
        // 2. CLI 程序仍開著（live == true），但程序登記為 Idle（或主對話無待回子代理）：
        //    超過 STALE_MS 的未完成子代理判為 stopped，STALE_MS 內的仍依時間判為 running。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000103.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let twenty_min_ago = now - (20 * 60 * 1000);
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        write(
            &dir.join("agent-stale1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"stale1","version":"2.1.321","timestamp":at(twenty_min_ago - 10_000),"message":{"role":"user","content":"旧任务"}}),
                json!({"type":"api-request","id":"req_stale","sessionId":"00000000-0000-4000-8000-000000000103","timestamp":at(twenty_min_ago)}),
            ],
        );
        fs::write(
            dir.join("agent-stale1.meta.json"),
            r#"{"agentType":"Explore","description":"旧任务","toolUseId":"toolu_stale","requestShape":"background"}"#,
        )
        .unwrap();

        write(
            &dir.join("agent-fresh1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"fresh1","version":"2.1.321","timestamp":at(now - 30_000),"message":{"role":"user","content":"近期任务"}}),
                json!({"type":"assistant","isSidechain":true,"agentId":"fresh1","version":"2.1.321","timestamp":at(now - 10_000),"message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t_f1","name":"Bash","input":{"command":"ls"}}]}}),
            ],
        );
        fs::write(
            dir.join("agent-fresh1.meta.json"),
            r#"{"agentType":"general-purpose","description":"近期任务","toolUseId":"toolu_fresh"}"#,
        )
        .unwrap();

        write(
            &main,
            &[
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(twenty_min_ago - 15_000),"message":{"role":"user","content":"启动检查"}}),
                json!({"type":"assistant","isSidechain":false,"version":"2.1.321","timestamp":at(now - 5_000),"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"本轮已结束。"}]}}),
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(now - 4_000),"durationMs":10_000,"pendingBackgroundAgentCount":0,"pendingWorkflowCount":0}),
            ],
        );

        let cache = Cache::default();
        let offline = cache.list(&main, false);
        assert!(offline.iter().all(|a| a.state == "stopped"), "{offline:?}");

        let idle = cache.list_with(&main, true, RegistryState::Idle);
        let by_id: HashMap<&str, &Subagent> = idle.iter().map(|a| (a.id.as_str(), a)).collect();
        assert_eq!(by_id["stale1"].state, "stopped");
        assert_eq!(by_id["fresh1"].state, "running");
    }

    #[test]
    fn synthetic_api_error_and_refusal_end_as_stopped() {
        // 以 testdata/2.1.321-subagents.jsonl 的真實去敏結構驗證：
        // 1. CLI 合成的額度錯誤（isApiErrorMessage: true、stop_reason: "stop_sequence"）直接算結束（stopped），
        //    即使剛發生在 15 分鐘內且主對話忙碌／等待其他子代理也不算執行中；後續以 SendMessage 續用後自動恢復 running。
        // 2. stop_reason 為 "refusal"（僅含 thinking）及其他非 tool_use、非 end_turn 的 stop_reason 亦算結束（stopped）。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000104.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        let samples: Vec<Value> = include_str!("testdata/2.1.321-subagents.jsonl")
            .lines()
            .map(|raw| serde_json::from_str::<Value>(raw).unwrap())
            .collect();
        let mut rate_limit_line = samples[0].clone();
        rate_limit_line["timestamp"] = json!(at(now - 10_000));
        let mut refusal_line = samples[1].clone();
        refusal_line["timestamp"] = json!(at(now - 8_000));

        let quota_path = dir.join("agent-a905d3f77f9833f01.jsonl");
        let mut quota_lines = vec![
            json!({"type":"user","isSidechain":true,"agentId":"a905d3f77f9833f01","version":"2.1.321","timestamp":at(now - 30_000),"message":{"role":"user","content":"执行检查"}}),
            json!({"type":"api-request","id":"req_q1","sessionId":"00000000-0000-4000-8000-000000000104","timestamp":at(now - 29_000)}),
            rate_limit_line,
        ];
        write(&quota_path, &quota_lines);
        fs::write(
            dir.join("agent-a905d3f77f9833f01.meta.json"),
            r#"{"agentType":"general-purpose","description":"额度中止任务","toolUseId":"toolu_q1","requestShape":"background"}"#,
        )
        .unwrap();

        write(
            &dir.join("agent-refusal1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"refusal1","version":"2.1.321","timestamp":at(now - 25_000),"message":{"role":"user","content":"评估样本"}}),
                refusal_line,
            ],
        );
        fs::write(
            dir.join("agent-refusal1.meta.json"),
            r#"{"agentType":"Explore","description":"拒绝回答任务","toolUseId":"toolu_ref1","requestShape":"background"}"#,
        )
        .unwrap();

        write(
            &dir.join("agent-maxtok1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"maxtok1","version":"2.1.321","timestamp":at(now - 20_000),"message":{"role":"user","content":"长输出"}}),
                json!({"type":"assistant","isSidechain":true,"agentId":"maxtok1","version":"2.1.321","timestamp":at(now - 5_000),"message":{"id":"msg_mt","role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"截断内容"}]}}),
            ],
        );
        fs::write(
            dir.join("agent-maxtok1.meta.json"),
            r#"{"agentType":"general-purpose","description":"超长截断任务","toolUseId":"toolu_mt1"}"#,
        )
        .unwrap();

        write(
            &main,
            &[
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(now - 40_000),"message":{"role":"user","content":"开始"}}),
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(now - 5_000),"durationMs":3_000,"pendingBackgroundAgentCount":1,"pendingWorkflowCount":0}),
            ],
        );

        let cache = Cache::default();
        let busy = RegistryState::Busy {
            started_at: Some(now - 100_000),
        };
        let list = cache.list_with(&main, true, busy);
        let by_id: HashMap<&str, &Subagent> = list.iter().map(|a| (a.id.as_str(), a)).collect();
        assert_eq!(by_id["a905d3f77f9833f01"].state, "stopped");
        assert_eq!(by_id["refusal1"].state, "stopped");
        assert_eq!(by_id["maxtok1"].state, "stopped");

        // 額度恢復後以 SendMessage 續用該子代理，寫入新提示與 api-request 後恢復為 running。
        quota_lines.push(json!({"type":"user","isSidechain":true,"agentId":"a905d3f77f9833f01","version":"2.1.321","timestamp":at(now - 2_000),"message":{"role":"user","content":"继续完成剩余步骤"}}));
        quota_lines.push(json!({"type":"api-request","id":"req_q2","sessionId":"00000000-0000-4000-8000-000000000104","timestamp":at(now - 1_000)}));
        write(&quota_path, &quota_lines);

        let list = cache.list_with(&main, true, busy);
        let by_id: HashMap<&str, &Subagent> = list.iter().map(|a| (a.id.as_str(), a)).collect();
        assert_eq!(by_id["a905d3f77f9833f01"].state, "running");
    }

    #[test]
    fn main_waiting_for_subagents_does_not_revive_interrupted_or_stopped_ones() {
        // 主對話停在待回數 1 時，只有最後一行仍在等模型／輸出中的本次執行子代理保持 running；
        // 五小時前被使用者中斷、兩小時前額度中止、一分鐘前被 TaskStop 結束、以及三小時前停在工具呼叫的背景子代理皆為 stopped。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000105.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let hour = 60 * 60 * 1000;
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        let samples: Vec<Value> = include_str!("testdata/2.1.321-subagents.jsonl")
            .lines()
            .map(|raw| serde_json::from_str::<Value>(raw).unwrap())
            .collect();

        // 五小時前被使用者中斷的背景子代理
        let mut interrupted = samples[2].clone();
        interrupted["timestamp"] = json!(at(now - 5 * hour));
        write(
            &dir.join("agent-int1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"int1","version":"2.1.321","timestamp":at(now - 5 * hour - 30_000),"message":{"role":"user","content":"旧检索"}}),
                interrupted,
            ],
        );
        fs::write(
            dir.join("agent-int1.meta.json"),
            r#"{"agentType":"Explore","description":"已中断子代理","toolUseId":"toolu_int1","requestShape":"background"}"#,
        )
        .unwrap();

        // 兩小時前因額度中止的背景子代理
        let mut rate_err = samples[0].clone();
        rate_err["timestamp"] = json!(at(now - 2 * hour));
        write(
            &dir.join("agent-quota1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"quota1","version":"2.1.321","timestamp":at(now - 2 * hour - 20_000),"message":{"role":"user","content":"旧构建"}}),
                rate_err,
            ],
        );
        fs::write(
            dir.join("agent-quota1.meta.json"),
            r#"{"agentType":"general-purpose","description":"额度中止子代理","toolUseId":"toolu_quota1","requestShape":"background"}"#,
        )
        .unwrap();

        // 一分鐘前被主對話 TaskStop 結束的背景子代理（雖然時間在 15 分鐘內且最後一行為 api-request，仍應立即算 stopped）
        write(
            &dir.join("agent-killed1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"killed1","version":"2.1.321","timestamp":at(now - 90_000),"message":{"role":"user","content":"被停止的任务"}}),
                json!({"type":"api-request","id":"req_k1","sessionId":"00000000-0000-4000-8000-000000000105","timestamp":at(now - 85_000)}),
            ],
        );
        fs::write(
            dir.join("agent-killed1.meta.json"),
            r#"{"agentType":"general-purpose","description":"被 TaskStop 停止","toolUseId":"toolu_killed1","requestShape":"background"}"#,
        )
        .unwrap();

        // 三小時前停在工具呼叫（非等模型／非輸出中）的背景子代理
        write(
            &dir.join("agent-oldtool1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"oldtool1","version":"2.1.321","timestamp":at(now - 3 * hour - 10_000),"message":{"role":"user","content":"旧命令"}}),
                json!({"type":"assistant","isSidechain":true,"agentId":"oldtool1","version":"2.1.321","timestamp":at(now - 3 * hour),"message":{"id":"msg_ot","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t_ot","name":"Bash","input":{"command":"./hang.sh"}}]}}),
            ],
        );
        fs::write(
            dir.join("agent-oldtool1.meta.json"),
            r#"{"agentType":"general-purpose","description":"旧工具卡住","toolUseId":"toolu_ot1","requestShape":"background"}"#,
        )
        .unwrap();

        // 當前真正正在等待模型回應（20 分鐘前送出 api-request）的背景子代理
        write(
            &dir.join("agent-active1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"active1","version":"2.1.321","timestamp":at(now - 20 * 60 * 1000 - 5_000),"message":{"role":"user","content":"当前深度核对"}}),
                json!({"type":"api-request","id":"req_act1","sessionId":"00000000-0000-4000-8000-000000000105","timestamp":at(now - 20 * 60 * 1000)}),
            ],
        );
        fs::write(
            dir.join("agent-active1.meta.json"),
            r#"{"agentType":"Explore","description":"当前深度核对","toolUseId":"toolu_act1","requestShape":"background"}"#,
        )
        .unwrap();

        let mut task_stop_line = samples[3].clone();
        task_stop_line["timestamp"] = json!(at(now - 60_000));
        write(
            &main,
            &[
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(now - hour),"durationMs":5_000,"pendingBackgroundAgentCount":0,"pendingWorkflowCount":0}),
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(now - 21 * 60 * 1000),"message":{"role":"user","content":"启动新一轮核对"}}),
                task_stop_line,
                json!({"type":"assistant","isSidechain":false,"version":"2.1.321","timestamp":at(now - 55_000),"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已停止多余任务，继续等待当前核对。"}]}}),
                json!({"type":"system","subtype":"turn_duration","isSidechain":false,"version":"2.1.321","timestamp":at(now - 54_000),"durationMs":10_000,"pendingBackgroundAgentCount":1,"pendingWorkflowCount":0}),
            ],
        );

        let cache = Cache::default();
        let list = cache.list_with(
            &main,
            true,
            RegistryState::Busy {
                started_at: Some(now - 6 * hour),
            },
        );
        let by_id: HashMap<&str, &Subagent> = list.iter().map(|a| (a.id.as_str(), a)).collect();
        assert_eq!(by_id["active1"].state, "running");
        assert_eq!(by_id["int1"].state, "stopped");
        assert_eq!(by_id["quota1"].state, "stopped");
        assert_eq!(by_id["killed1"].state, "stopped");
        assert_eq!(by_id["oldtool1"].state, "stopped");
        assert_eq!(
            list.iter().filter(|a| a.state == "running").count(),
            1,
            "清單中執行中的子代理數應與待回數一致"
        );
    }

    #[test]
    fn idle_main_without_turn_duration_does_not_keep_six_hour_old_request_running() {
        // 主對話最後一筆是六小時前的 end_turn（未寫 turn_duration），子代理六小時前停在 api-request：
        // 1. 無程序登記（Unknown）且無 paused 待回子代理時，判為 stopped（不再只因最後一筆是 assistant 誤判在執行）；
        // 2. 程序登記為 Idle 時，判為 stopped；
        // 3. 程序登記為 Busy 時，本輪超過 15 分鐘等模型的新子代理為 running，但早於本次 CLI 啟動時刻的舊子代理仍為 stopped。
        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000106.jsonl");
        let dir = folder(&main);
        let now = now_ms();
        let hour = 60 * 60 * 1000;
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        write(
            &dir.join("agent-sixhr1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"sixhr1","version":"2.1.321","timestamp":at(now - 6 * hour - 10_000),"message":{"role":"user","content":"六小时前请求"}}),
                json!({"type":"api-request","id":"req_6h","sessionId":"00000000-0000-4000-8000-000000000106","timestamp":at(now - 6 * hour)}),
            ],
        );
        fs::write(
            dir.join("agent-sixhr1.meta.json"),
            r#"{"agentType":"Explore","description":"六小时前请求","toolUseId":"toolu_6h"}"#,
        )
        .unwrap();

        write(
            &main,
            &[
                json!({"type":"user","isSidechain":false,"version":"2.1.321","timestamp":at(now - 6 * hour - 20_000),"message":{"role":"user","content":"旧对话"}}),
                json!({"type":"assistant","isSidechain":false,"version":"2.1.321","timestamp":at(now - 6 * hour + 5_000),"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已完成回复。"}]}}),
            ],
        );

        let cache = Cache::default();
        assert_eq!(
            cache.list_with(&main, true, RegistryState::Unknown)[0].state,
            "stopped"
        );
        assert_eq!(
            cache.list_with(&main, true, RegistryState::Idle)[0].state,
            "stopped"
        );

        // CLI 在 1 小時前重啟並正在忙新一輪，20 分鐘前新開的前景子代理正在等模型回應：
        // 六小時前舊程序留下的 sixhr1 仍為 stopped，新子代理 curfg1 為 running。
        write(
            &dir.join("agent-curfg1.jsonl"),
            &[
                json!({"type":"user","isSidechain":true,"agentId":"curfg1","version":"2.1.321","timestamp":at(now - 20 * 60 * 1000 - 5_000),"message":{"role":"user","content":"本轮前景分析"}}),
                json!({"type":"api-request","id":"req_fg","sessionId":"00000000-0000-4000-8000-000000000106","timestamp":at(now - 20 * 60 * 1000)}),
            ],
        );
        fs::write(
            dir.join("agent-curfg1.meta.json"),
            r#"{"agentType":"Explore","description":"本轮前景分析","toolUseId":"toolu_fg"}"#,
        )
        .unwrap();

        let list = cache.list_with(
            &main,
            true,
            RegistryState::Busy {
                started_at: Some(now - hour),
            },
        );
        let by_id: HashMap<&str, &Subagent> = list.iter().map(|a| (a.id.as_str(), a)).collect();
        assert_eq!(by_id["sixhr1"].state, "stopped");
        assert_eq!(by_id["curfg1"].state, "running");
    }

    #[test]
    fn incremental_child_scan_matches_full_scan_across_appends_partial_lines_and_truncation() {
        use std::io::Write;
        use std::sync::atomic::Ordering;

        let directory = tempfile::tempdir().unwrap();
        let main = directory
            .path()
            .join("00000000-0000-4000-8000-000000000199.jsonl");
        fs::write(&main, "").unwrap();
        let dir = folder(&main);
        fs::create_dir_all(&dir).unwrap();
        let now = now_ms();
        let at = |ms: u64| chrono_like((ms / 1000) as i64);

        let agent_path = dir.join("agent-inc1.jsonl");
        fs::write(
            dir.join("agent-inc1.meta.json"),
            r#"{"agentType":"Explore","description":"增量扫描核对","toolUseId":"toolu_inc","requestShape":"background"}"#,
        )
        .unwrap();

        let steps = [
            json!({"type":"user","isSidechain":true,"timestamp":at(now - 50_000),"message":{"role":"user","content":"逐步执行"}}),
            json!({"type":"api-request","id":"r1","timestamp":at(now - 49_000)}),
            json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 45_000),"message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/work/a.rs"}}]}}),
            json!({"type":"user","isSidechain":true,"timestamp":at(now - 40_000),"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"fn a() {}"}]}}),
            json!({"type":"system","subtype":"api_error","retryInMs":1000,"timestamp":at(now - 35_000)}),
            json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 30_000),"message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t2","name":"Grep","input":{"pattern":"main"}}]}}),
            json!({"type":"user","isSidechain":true,"timestamp":at(now - 25_000),"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"src/main.rs"}]}}),
            json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 20_000),"message":{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"整理中","signature":"s"}]}}),
            json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 10_000),"message":{"stop_reason":"end_turn","content":[{"type":"text","text":"已完成全部核对。"}]}}),
        ];

        let incremental = Cache::default();
        fs::write(&agent_path, "").unwrap();
        let mut expected_total_bytes = 0u64;

        for step in &steps {
            let full_line = format!("{step}\n");
            let bytes = full_line.as_bytes();
            let mid = bytes.len() / 2;

            // 先追加未帶換行的半截 JSON：不得破壞既有狀態，也不應提前推進游標。
            let stats_before_partial = incremental.stats(&agent_path).unwrap();
            {
                let mut f = fs::OpenOptions::new()
                    .append(true)
                    .open(&agent_path)
                    .unwrap();
                f.write_all(&bytes[..mid]).unwrap();
            }
            assert_eq!(
                incremental.stats(&agent_path).unwrap(),
                stats_before_partial
            );

            // 補齊後半行與換行後，增量結果必須與全新 Cache 從頭完整掃描完全一致。
            {
                let mut f = fs::OpenOptions::new()
                    .append(true)
                    .open(&agent_path)
                    .unwrap();
                f.write_all(&bytes[mid..]).unwrap();
            }
            expected_total_bytes += bytes.len() as u64;

            let inc_stats = incremental.stats(&agent_path).unwrap();
            let fresh_stats = Cache::default().stats(&agent_path).unwrap();
            assert_eq!(inc_stats, fresh_stats);
            assert_eq!(
                serde_json::to_value(incremental.list(&main, true)).unwrap(),
                serde_json::to_value(Cache::default().list(&main, true)).unwrap()
            );
        }

        // 每個完整位元組只被掃描一次；檔案未變時重複查詢讀 0 位元組。
        assert_eq!(
            incremental.child_bytes.load(Ordering::Relaxed),
            expected_total_bytes
        );
        let _ = incremental.list(&main, true);
        assert_eq!(
            incremental.child_bytes.load(Ordering::Relaxed),
            expected_total_bytes
        );

        // 1) 截斷重寫為較短內容：自動重置狀態並與全新掃描一致。
        write(
            &agent_path,
            &[
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 5_000),"message":{"role":"user","content":"重开短记录"}}),
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 4_000),"message":{"role":"user","content":"[Request interrupted by user]"}}),
            ],
        );
        assert_eq!(
            incremental.stats(&agent_path),
            Cache::default().stats(&agent_path)
        );
        assert_eq!(incremental.list(&main, true)[0].state, "stopped");

        // 2) 原地覆寫為比先前更長但檔首不同的新紀錄：依檔首指紋偵測並從頭重掃，工具數不累加舊紀錄。
        let padded = "x".repeat((expected_total_bytes as usize) + 256);
        write(
            &agent_path,
            &[
                json!({"type":"user","isSidechain":true,"timestamp":at(now - 3_000),"message":{"role":"user","content":padded}}),
                json!({"type":"assistant","isSidechain":true,"timestamp":at(now - 2_000),"message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t_new","name":"Bash","input":{"command":"pwd"}}]}}),
            ],
        );
        let reset_stats = incremental.stats(&agent_path).unwrap();
        assert_eq!(reset_stats, Cache::default().stats(&agent_path).unwrap());
        assert_eq!(reset_stats.tools, 1);
        assert_eq!(incremental.list(&main, true)[0].state, "running");
    }

    /// 測試用：秒數 → RFC 3339 時間（UTC）。
    fn chrono_like(seconds: i64) -> String {
        let days = seconds.div_euclid(86_400);
        let rest = seconds.rem_euclid(86_400);
        let (h, m, s) = (rest / 3600, rest % 3600 / 60, rest % 60);
        // 1970-01-01 起算的日期（Howard Hinnant 的 civil_from_days）
        let z = days + 719_468;
        let era = z.div_euclid(146_097);
        let doe = z.rem_euclid(146_097);
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        let y = yoe + era * 400;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let d = doy - (153 * mp + 2) / 5 + 1;
        let mo = if mp < 10 { mp + 3 } else { mp - 9 };
        let y = if mo <= 2 { y + 1 } else { y };
        format!("{y:04}-{mo:02}-{d:02}T{h:02}:{m:02}:{s:02}.000Z")
    }
}
