//! Codex 的子代理（`spawn_agent` 開出來的）：子代理是另一段對話（自己的 rollout，第一行記著父對話與從
//! 第幾行開始是它自己的內容，前面是從父對話複製來的上下文）。父對話裡 `spawn_agent` 的呼叫帶著
//! 任務名稱、類型與指示，緊接著「子代理開始」（SubAgentActivity；multi_agent_v1 是 spawn_agent 的
//! CollabAgentToolCall）的紀錄把這次呼叫對到子代理的對話；子代理那邊收到的指示是加密的，預覽用父對話
//! 裡的明文。
//!
//! 以 0.170.0 實錄核對（`testdata/0.170.0-v{1,2}-{parent,child}.jsonl`，隔離 CODEX_HOME 連本機假模型錄的）：
//! - v1（`multi_agent_v1`）：完成時父對話收到 `<subagent_notification>`（`agent_path` 是子代理的對話 ID、
//!   `status` 是 `{"completed": …}`）；`send_input`（參數 `target`）再次派工後，子代理寫新的 `task_started`。
//! - v2（`collaboration`）：沒有 `<subagent_notification>`；`SubAgentActivity` 依序寫 `started`、`completed`，
//!   `followup_task` 再派工時寫 `interacted`，子代理接著寫新的 `task_started`。
//! - 父對話的完成或停止訊號只在子代理之後沒有新的 `task_started` 時才算數：v1 鼓勵用 `send_input` 重用完成的
//!   子代理，否則再次派工的那一輪會一直顯示「完成」。

use crate::{
    subagents::{event_at, now_ms, valid_id, Subagent, STALE_MS},
    transcript::{self, Event, Limits, Page, Window},
};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 子代理紀錄檔首指紋長度（偵測原地截斷重寫或整檔替換）。
const HEAD_SAMPLE_BYTES: usize = 128;
/// 子代理與父對話快取的檔案數上限。
const CHILD_LIMIT: usize = 2048;
const PARENT_LIMIT: usize = 256;

/// Codex 父對話裡的一次 `spawn_agent`。
#[derive(Debug, Clone, Default)]
struct Spawn {
    call_id: String,
    task_name: String,
    agent_type: String,
    message: String,
    /// 主對話叫 spawn_agent 的時刻（子代理自己的紀錄找不到時，拿來當開始與最近活動的時間）
    spawned_at: Option<u64>,
    /// 子代理的對話（「子代理開始」的紀錄才知道）
    thread: Option<String>,
    /// v2 的代理路徑（`/root/<任務>`，SubAgentActivity 帶的）
    agent_path: Option<String>,
    /// 父對話說子代理完成了（v1 的完成通知、v2 的 SubAgentActivity `completed`）
    completed: bool,
    /// 父對話明確關閉了子代理（v1 的 `close_agent`）
    stopped: bool,
    /// 上面兩個訊號的時間：子代理在這之後又開始新的一輪（`task_started`）就不算數。
    signal_at: Option<u64>,
}

/// 掃過的 Codex 父對話：記到哪裡、開過哪些子代理。對話一直在變長，每次只往後讀新寫的部分。
#[derive(Default)]
struct Parent {
    scanned: u64,
    spawns: Vec<Spawn>,
}

/// Codex 子代理的紀錄算出來的部分。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct CodexStats {
    nickname: Option<String>,
    role: Option<String>,
    started_at: Option<u64>,
    updated_at: Option<u64>,
    tools: u32,
    finished: bool,
    aborted: bool,
    /// 子代理自己最後一次 `task_started` 的時間（再次派工後會更新）。
    last_started_at: Option<u64>,
    /// 子代理是否曾完成過至少一輪（供追蹤最後一次 `task_complete` 之後是否又開啟新一輪）。
    has_completed: bool,
    /// 子代理在最後一次 `task_complete` 之後已出現 `task_started`（`turn_aborted` 不清除，下一次 `task_complete` 才清除）。
    started_after_complete: bool,
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum MaybeU64 {
    Num(u64),
    Other(serde::de::IgnoredAny),
}

/// 略過從父對話繼承的前段上下文（`ordinal < start`）時只串流讀取 `ordinal`，不為數十 MB 的工具輸出建立 `Value` DOM。
#[derive(serde::Deserialize)]
struct OrdinalOnly {
    #[serde(default)]
    ordinal: Option<MaybeU64>,
}

/// 單一 Codex 子代理 rollout 的增量掃描器：保存解析器去重狀態、位移與檔首指紋，變長時只讀新追加的完整行。
struct CodexChildScan {
    len: u64,
    scanned: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    head: [u8; HEAD_SAMPLE_BYTES],
    head_len: usize,
    initialized: bool,
    start: u64,
    past_fork_prefix: bool,
    parser: super::rollout::Parser,
    stats: CodexStats,
}

impl Default for CodexChildScan {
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
            initialized: false,
            start: 0,
            past_fork_prefix: false,
            parser: super::rollout::Parser::subagent(None, 0),
            stats: CodexStats::default(),
        }
    }
}

impl CodexChildScan {
    fn matches_meta(&self, meta: &fs::Metadata) -> bool {
        if !self.initialized {
            return false;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if self.dev != meta.dev() || self.ino != meta.ino() {
                return false;
            }
        }
        self.len == meta.len() && self.modified == meta.modified().ok()
    }

    /// 驗證檔首指紋並從 `scanned` 增量讀取至 `meta.len()` 的完整行；首行 `session_meta` 尚未寫完時傳回 `None`。
    fn advance(
        &mut self,
        path: &Path,
        meta: &fs::Metadata,
        #[cfg(test)] value_parses: &std::sync::atomic::AtomicU64,
    ) -> Option<u64> {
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
        if !self.initialized {
            let session_meta = read_complete_session_meta(&mut file, len)?;
            let start = session_meta["subagent_history_start_ordinal"]
                .as_u64()
                .unwrap_or(0);
            self.start = start;
            self.past_fork_prefix = start == 0;
            self.parser = super::rollout::Parser::subagent(None, start);
            self.stats = CodexStats {
                nickname: session_meta["agent_nickname"].as_str().map(String::from),
                role: session_meta["agent_role"].as_str().map(String::from),
                ..CodexStats::default()
            };
            self.initialized = true;
        }
        if sample_len > self.head_len {
            self.head[..sample_len].copy_from_slice(&current_head[..sample_len]);
            self.head_len = sample_len;
        }
        let prev_scanned = self.scanned;
        if len > self.scanned {
            file.seek(SeekFrom::Start(self.scanned)).ok()?;
            let reader = BufReader::with_capacity(64 * 1024, file.take(len - self.scanned));
            let start = self.start;
            let past_fork_prefix = &mut self.past_fork_prefix;
            let parser = &mut self.parser;
            let stats = &mut self.stats;
            let mut events = Vec::new();
            let end = transcript::for_each_line_from(
                reader,
                transcript::LINE_LIMIT,
                self.scanned,
                |_, raw| {
                    if start > 0 && !*past_fork_prefix {
                        let Ok(probe) = serde_json::from_slice::<OrdinalOnly>(raw) else {
                            return true;
                        };
                        if matches!(probe.ordinal, Some(MaybeU64::Num(ordinal)) if ordinal < start)
                        {
                            return true;
                        }
                        *past_fork_prefix = true;
                    }
                    let Ok(value) = serde_json::from_slice::<Value>(raw) else {
                        return true;
                    };
                    #[cfg(test)]
                    value_parses.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    if value["ordinal"]
                        .as_u64()
                        .is_some_and(|ordinal| ordinal < start)
                    {
                        return true;
                    }
                    let at = value["timestamp"]
                        .as_str()
                        .and_then(transcript::parse_timestamp);
                    if let Some(at) = at {
                        stats.started_at = stats.started_at.or(Some(at));
                        stats.updated_at = Some(at);
                    }
                    if value["type"] == "event_msg" {
                        match value["payload"]["type"].as_str() {
                            Some("task_started") => {
                                stats.finished = false;
                                stats.aborted = false;
                                stats.last_started_at = at.or(stats.last_started_at);
                                if stats.has_completed {
                                    stats.started_after_complete = true;
                                }
                            }
                            Some("task_complete") => {
                                stats.finished = true;
                                stats.aborted = false;
                                stats.has_completed = true;
                                stats.started_after_complete = false;
                            }
                            Some("turn_aborted") => {
                                stats.aborted = true;
                            }
                            _ => {}
                        }
                    }
                    events.clear();
                    parser.value(&value, &mut events);
                    stats.tools += events
                        .iter()
                        .filter(|event| matches!(event, Event::Tool { .. }))
                        .count() as u32;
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

/// 從已開啟的 rollout 讀取第一行完整 `session_meta`（若檔案只有未換行的半行，視為尚未寫完回 `None`，下次重試）。
fn read_complete_session_meta(file: &mut File, len: u64) -> Option<Value> {
    file.seek(SeekFrom::Start(0)).ok()?;
    let mut line = Vec::new();
    BufReader::new((&mut *file).take(len.min(1024 * 1024)))
        .read_until(b'\n', &mut line)
        .ok()?;
    if line.last() != Some(&b'\n') {
        return None;
    }
    let value = serde_json::from_slice::<Value>(&line).ok()?;
    (value["type"].as_str() == Some("session_meta")).then(|| value["payload"].clone())
}

/// 掃過的父對話與子代理的紀錄，檔案沒變就沿用，變長時只增量往後讀。
#[derive(Default)]
pub struct Cache {
    parents: Mutex<HashMap<PathBuf, Parent>>,
    codex: Mutex<HashMap<PathBuf, CodexChildScan>>,
    #[cfg(test)]
    child_bytes: std::sync::atomic::AtomicU64,
    #[cfg(test)]
    value_parses: std::sync::atomic::AtomicU64,
}

impl Cache {
    /// 清除解析快取：全部重新計算。
    pub fn clear(&self) {
        self.parents.lock().unwrap().clear();
        self.codex.lock().unwrap().clear();
    }

    /// Codex 父對話（rollout）開過的子代理，新的在前。
    pub fn list(&self, parent: &Path, codex_home: &Path, live: bool) -> Vec<Subagent> {
        let spawns = self.spawns(parent);
        let now = now_ms();
        let mut list = Vec::new();
        for spawn in spawns {
            let Some(thread) = spawn.thread.clone() else {
                continue;
            };
            let stats = super::rollout::locate(codex_home, &thread)
                .and_then(|path| self.codex_stats(&path));
            // 父對話的完成或停止訊號之後，子代理又開始新的一輪（再次派工）：照子代理自己的紀錄判斷。
            let restarted = stats
                .as_ref()
                .and_then(|stats| stats.last_started_at)
                .zip(spawn.signal_at)
                .is_some_and(|(started, signal)| started > signal);
            // 父對話在子代理進行中排隊 send_input，子代理完成第一輪後立刻開第二輪；
            // 第一輪的完成通知抵達時間可能晚於第二輪 task_started。只要子代理在最後一次
            // task_complete 之後已出現 task_started（含後續 turn_aborted），父對話遲到的完成訊號即不算數。
            let turn_after_complete = stats
                .as_ref()
                .is_some_and(|stats| stats.started_after_complete);
            let finished = (spawn.completed && !restarted && !turn_after_complete)
                || stats.as_ref().is_some_and(|stats| stats.finished);
            let aborted =
                (spawn.stopped && !restarted) || stats.as_ref().is_some_and(|stats| stats.aborted);
            let updated_at = stats
                .as_ref()
                .and_then(|stats| stats.updated_at)
                .or(spawn.spawned_at);
            let state = if finished {
                "done"
            } else if aborted {
                "stopped"
            } else if live && updated_at.is_some_and(|at| now.saturating_sub(at) < STALE_MS) {
                "running"
            } else {
                "stopped"
            };
            let agent_type = Some(spawn.agent_type.clone())
                .filter(|kind| !kind.is_empty())
                .or_else(|| stats.as_ref().and_then(|stats| stats.role.clone()))
                .unwrap_or_else(|| "default".into());
            let description = Some(spawn.task_name.clone())
                .filter(|name| !name.trim().is_empty())
                .unwrap_or_else(|| transcript::first_line(&spawn.message));
            list.push(Subagent {
                id: thread,
                tool_use_id: Some(spawn.call_id.clone()),
                agent_type,
                description,
                background: true,
                started_at: stats
                    .as_ref()
                    .and_then(|stats| stats.started_at)
                    .or(spawn.spawned_at),
                updated_at,
                tools: stats.as_ref().map_or(0, |stats| stats.tools),
                state,
                nickname: stats.and_then(|stats| stats.nickname),
                cli: "codex",
            });
        }
        list.sort_by_key(|agent| std::cmp::Reverse(agent.started_at.unwrap_or(0)));
        list
    }

    /// 父對話開過的子代理（往後讀新寫的部分，再整份傳回）。
    fn spawns(&self, parent: &Path) -> Vec<Spawn> {
        let Ok(mut parents) = self.parents.lock() else {
            return Vec::new();
        };
        if parents.len() >= PARENT_LIMIT && !parents.contains_key(parent) {
            parents.clear();
        }
        let index = parents.entry(parent.to_path_buf()).or_default();
        let len = parent.metadata().map_or(0, |meta| meta.len());
        if len < index.scanned {
            *index = Parent::default();
        }
        if len > index.scanned {
            let _ = scan_parent(parent, index);
        }
        index.spawns.clone()
    }

    fn codex_stats(&self, path: &Path) -> Option<CodexStats> {
        let meta = path.metadata().ok()?;
        let mut scan = {
            let mut guard = self.codex.lock().ok()?;
            if let Some(hit) = guard.get(path).filter(|scan| scan.matches_meta(&meta)) {
                return Some(hit.stats.clone());
            }
            guard.remove(path).unwrap_or_default()
        };
        let _read = scan.advance(
            path,
            &meta,
            #[cfg(test)]
            &self.value_parses,
        )?;
        #[cfg(test)]
        self.child_bytes
            .fetch_add(_read, std::sync::atomic::Ordering::Relaxed);
        let stats = scan.stats.clone();
        if let Ok(mut guard) = self.codex.lock() {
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

    /// 確認 `thread` 是否為該父對話開出的子代理。
    pub(super) fn has_subagent(&self, parent: &Path, thread: &str) -> bool {
        self.spawns(parent)
            .iter()
            .any(|spawn| spawn.thread.as_deref() == Some(thread))
    }

    /// Codex 子代理的指示（父對話裡 `spawn_agent` 帶的明文）。
    pub(super) fn codex_message(&self, parent: &Path, thread: &str) -> Option<String> {
        self.spawns(parent)
            .into_iter()
            .find(|spawn| spawn.thread.as_deref() == Some(thread))
            .map(|spawn| spawn.message)
    }
}

/// 從上次讀到的地方往後讀父對話，找 `spawn_agent` 的呼叫與「子代理開始／完成」。
fn scan_parent(path: &Path, index: &mut Parent) -> std::io::Result<()> {
    let mut file = File::open(path)?;
    file.seek(SeekFrom::Start(index.scanned))?;
    let mut reader = BufReader::with_capacity(256 * 1024, file.take(u64::MAX));
    let mut line = Vec::new();
    let mut at = index.scanned;
    loop {
        line.clear();
        let read = reader.read_until(b'\n', &mut line)?;
        if read == 0 || line.last() != Some(&b'\n') {
            break;
        }
        at += read as u64;
        let interesting = memchr::memmem::find(&line, b"spawn_agent").is_some()
            || memchr::memmem::find(&line, b"SubAgentActivity").is_some()
            || memchr::memmem::find(&line, b"CollabAgentToolCall").is_some()
            || memchr::memmem::find(&line, b"subagent_notification").is_some();
        if !interesting || line.len() > transcript::LINE_LIMIT {
            continue;
        }
        let Ok(value) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let payload = &value["payload"];
        match (value["type"].as_str(), payload["type"].as_str()) {
            (Some("response_item"), Some("function_call")) if payload["name"] == "spawn_agent" => {
                let arguments: Value = payload["arguments"]
                    .as_str()
                    .and_then(|text| serde_json::from_str(text).ok())
                    .unwrap_or_default();
                let text = |key: &str| arguments[key].as_str().unwrap_or_default().to_string();
                let mut message = text("message");
                if message.trim().is_empty() {
                    message = super::rollout::spawn_items_text(&arguments["items"]);
                }
                index.spawns.push(Spawn {
                    call_id: payload["call_id"].as_str().unwrap_or_default().into(),
                    task_name: text("task_name"),
                    agent_type: text("agent_type"),
                    message,
                    spawned_at: value["timestamp"]
                        .as_str()
                        .and_then(transcript::parse_timestamp),
                    ..Spawn::default()
                });
            }
            (Some("response_item"), Some("message")) if payload["role"] == "user" => {
                let at = value["timestamp"]
                    .as_str()
                    .and_then(transcript::parse_timestamp);
                for part in payload["content"].as_array().into_iter().flatten() {
                    let Some(raw) = part["text"].as_str() else {
                        continue;
                    };
                    let Some(inner) = raw
                        .trim()
                        .strip_prefix("<subagent_notification>")
                        .and_then(|s| s.strip_suffix("</subagent_notification>"))
                    else {
                        continue;
                    };
                    let Ok(note) = serde_json::from_str::<Value>(inner.trim()) else {
                        continue;
                    };
                    let Some(target) = note["agent_path"]
                        .as_str()
                        .or_else(|| note["agent_id"].as_str())
                    else {
                        continue;
                    };
                    let Some(spawn) = index.spawns.iter_mut().find(|s| {
                        s.thread.as_deref() == Some(target)
                            || s.agent_path.as_deref() == Some(target)
                    }) else {
                        continue;
                    };
                    // 實錄只見過 `completed`；其他結局（錯誤、中斷）照子代理自己的紀錄（`turn_aborted`）判斷，不猜。
                    let status = &note["status"];
                    if status.get("completed").is_some() || status.as_str() == Some("completed") {
                        spawn.completed = true;
                        spawn.stopped = false;
                        spawn.signal_at = at;
                    }
                }
            }
            (Some("event_msg"), Some("item_completed")) => {
                let item = &payload["item"];
                let at = value["timestamp"]
                    .as_str()
                    .and_then(transcript::parse_timestamp);
                // multi_agent_v1 不寫 SubAgentActivity：子代理的對話 ID 記在 spawn_agent 完成的那一項。
                if item["type"] == "CollabAgentToolCall" {
                    match item["tool"].as_str() {
                        Some("spawn_agent") => {
                            let id = item["id"].as_str().unwrap_or_default();
                            let thread = item["receiver_thread_ids"][0]
                                .as_str()
                                .or_else(|| item["receiver_agents"][0]["thread_id"].as_str());
                            if let (Some(spawn), Some(thread)) = (
                                index.spawns.iter_mut().find(|spawn| spawn.call_id == id),
                                thread,
                            ) {
                                spawn.thread.get_or_insert_with(|| thread.to_string());
                            }
                        }
                        Some("close_agent") => {
                            for target in item["receiver_thread_ids"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .filter_map(Value::as_str)
                            {
                                if let Some(spawn) = index
                                    .spawns
                                    .iter_mut()
                                    .find(|s| s.thread.as_deref() == Some(target))
                                {
                                    spawn.stopped = true;
                                    spawn.signal_at = at;
                                }
                            }
                        }
                        // v1 再次派工（實錄的參數是 `target`）：之前的完成訊號不再算數。
                        Some("send_input") => {
                            for target in item["receiver_thread_ids"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .filter_map(Value::as_str)
                            {
                                if let Some(spawn) = index
                                    .spawns
                                    .iter_mut()
                                    .find(|s| s.thread.as_deref() == Some(target))
                                {
                                    spawn.completed = false;
                                    spawn.stopped = false;
                                }
                            }
                        }
                        Some("resume_agent") => {
                            for target in item["receiver_thread_ids"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .filter_map(Value::as_str)
                            {
                                if let Some(spawn) = index
                                    .spawns
                                    .iter_mut()
                                    .find(|s| s.thread.as_deref() == Some(target))
                                {
                                    spawn.stopped = false;
                                }
                            }
                        }
                        _ => {}
                    }
                    continue;
                }
                if item["type"] != "SubAgentActivity" {
                    continue;
                }
                let thread = item["agent_thread_id"].as_str().map(String::from);
                let path = item["agent_path"].as_str().map(String::from);
                let same = |spawn: &&mut Spawn| spawn.thread.is_some() && spawn.thread == thread;
                // 實錄見過的 `started`、`completed`、`interacted`（followup_task 再派工）；沒見過的種類不猜，照子代理
                // 自己的紀錄判斷。
                match item["kind"].as_str() {
                    Some("started") => {
                        let id = item["id"].as_str().unwrap_or_default();
                        if let Some(spawn) =
                            index.spawns.iter_mut().find(|spawn| spawn.call_id == id)
                        {
                            spawn.thread = thread.clone();
                            spawn.agent_path = path.clone();
                            spawn.stopped = false;
                        }
                    }
                    Some("completed") => {
                        if let Some(spawn) = index.spawns.iter_mut().find(same) {
                            spawn.completed = true;
                            spawn.stopped = false;
                            spawn.signal_at = at;
                        }
                    }
                    Some("interacted") => {
                        if let Some(spawn) = index.spawns.iter_mut().find(same) {
                            spawn.completed = false;
                            spawn.stopped = false;
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }
    index.scanned = at;
    Ok(())
}

/// 讀 Codex 子代理的過程：跳過從父對話複製來的上下文；從頭讀時，最前面放父對話給它的指示。
pub fn read(
    agents: &Cache,
    parent: &Path,
    codex_home: &Path,
    thread: &str,
    window: Window,
    cwd: Option<&str>,
) -> std::io::Result<Page> {
    if !valid_id(thread) || !agents.has_subagent(parent, thread) {
        return Err(std::io::ErrorKind::NotFound.into());
    }
    let path = super::rollout::locate(codex_home, thread).ok_or(std::io::ErrorKind::NotFound)?;
    let start = super::rollout::session_meta(&path)
        .and_then(|meta| meta["subagent_history_start_ordinal"].as_u64())
        .unwrap_or(0);
    let mut page = transcript::read_with(
        &path,
        window,
        &Limits::default(),
        super::rollout::Parser::subagent(cwd.map(String::from), start),
    )?;
    if !page.more {
        // 子代理自己的第一則訊息已是明文的指示（multi_agent_v1 不複製父對話的上下文）時不重複。
        let first = page.events.iter().find_map(|event| match event {
            Event::User { text, .. } => Some(text.trim()),
            _ => None,
        });
        if let Some(message) = agents
            .codex_message(parent, thread)
            .filter(|message| !message.trim().is_empty() && first != Some(message.trim()))
        {
            let at = page.events.iter().find_map(event_at);
            page.events.insert(
                0,
                Event::User {
                    uuid: None,
                    at,
                    text: message,
                    images: None,
                    origin: None,
                },
            );
            page.offsets.insert(0, None);
        }
    }
    Ok(page)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;

    fn write(path: &Path, lines: &[Value]) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        fs::write(path, text).unwrap();
    }

    #[test]
    fn codex_subagents_come_from_spawns_in_the_parent() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/17");
        fs::create_dir_all(&day).unwrap();
        let parent_id = "01a14a04-3c14-7d92-91e2-84385a2b8a3f";
        let child_id = "01a14a06-0b10-7271-b083-d5e92aabb0c3";
        let parent = day.join(format!("rollout-2026-10-17T06-20-00-{parent_id}.jsonl"));
        let child = day.join(format!("rollout-2026-10-17T06-21-12-{child_id}.jsonl"));
        let t = "2026-10-17T13:21:12.540Z";
        write(
            &parent,
            &[
                json!({"timestamp":t,"type":"session_meta","payload":{"id":parent_id,"cwd":"/work/app"}}),
                json!({"timestamp":t,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","namespace":"collaboration","call_id":"call_1","arguments":"{\"task_name\":\"找入口\",\"agent_type\":\"explorer\",\"message\":\"找到 main 函数在哪\"}"}}),
                json!({"timestamp":t,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"call_1","kind":"started","agent_thread_id":child_id,"agent_path":"/root/find_entry"}}}),
            ],
        );
        write(
            &child,
            &[
                json!({"timestamp":t,"ordinal":0,"type":"session_meta","payload":{"id":child_id,"parent_thread_id":parent_id,"cwd":"/work/app","source":{"subagent":{"thread_spawn":{"parent_thread_id":parent_id,"depth":1}}},"thread_source":"subagent","agent_nickname":"Heisenberg","agent_role":"default","subagent_history_start_ordinal":2}}),
                json!({"timestamp":t,"ordinal":1,"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"父对话的上下文"}]}}),
                json!({"timestamp":t,"ordinal":2,"type":"event_msg","payload":{"type":"task_started"}}),
                json!({"timestamp":t,"ordinal":3,"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"s1","arguments":"{\"command\":[\"bash\",\"-lc\",\"rg main\"]}"}}),
                json!({"timestamp":t,"ordinal":4,"type":"response_item","payload":{"type":"function_call_output","call_id":"s1","output":"{\"output\":\"src/main.rs\",\"metadata\":{\"exit_code\":0}}"}}),
                json!({"timestamp":t,"ordinal":5,"type":"event_msg","payload":{"type":"agent_message","message":"main 在 src/main.rs"}}),
                json!({"timestamp":t,"ordinal":6,"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"main 在 src/main.rs"}}),
            ],
        );
        let agents = Cache::default();
        let list = agents.list(&parent, home.path(), true);
        assert_eq!(list.len(), 1);
        use crate::harness::Harness;
        let harness = super::super::Codex::new(home.path());
        assert_eq!(
            harness.subagent_file(&parent, child_id).as_deref(),
            Some(child.as_path())
        );
        assert!(harness.subagent_file(&child, parent_id).is_none());
        let agent = &list[0];
        assert_eq!(agent.id, child_id);
        assert_eq!(agent.tool_use_id.as_deref(), Some("call_1"));
        assert_eq!(agent.agent_type, "explorer");
        assert_eq!(agent.description, "找入口");
        assert_eq!(agent.nickname.as_deref(), Some("Heisenberg"));
        assert_eq!(agent.state, "done");
        assert_eq!(agent.tools, 1);

        let page = read(&agents, &parent, home.path(), child_id, Window::Tail, None).unwrap();
        let events = serde_json::to_value(&page.events).unwrap();
        let events = events.as_array().unwrap();
        assert_eq!(events[0]["kind"], "user");
        assert_eq!(
            events[0]["text"], "找到 main 函数在哪",
            "最前面是父对话给的指示"
        );
        assert!(
            !events.iter().any(|event| event["text"] == "父对话的上下文"),
            "从父对话复制来的上下文不显示"
        );
        assert!(events.iter().any(|event| event["kind"] == "assistant"));
        assert!(read(&agents, &parent, home.path(), "../x", Window::Tail, None).is_err());
    }

    #[test]
    fn multi_agent_v1_spawns_pair_through_the_collab_tool_call() {
        // 0.166.0 的真實紀錄（已去除內容）：沒有 SubAgentActivity，子代理的對話 ID 在 spawn_agent 的
        // CollabAgentToolCall；子代理沒有複製父對話的上下文，也沒有任務名稱與類型。
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/30");
        fs::create_dir_all(&day).unwrap();
        let parent_id = "01a18b16-ef65-7583-af1f-94c852be21a9";
        let child_id = "01a18b17-47e7-79f2-aa6f-ef913f09431f";
        let parent = day.join(format!("rollout-2026-10-30T04-34-58-{parent_id}.jsonl"));
        fs::write(&parent, include_str!("testdata/0.166.0-parent.jsonl")).unwrap();
        fs::write(
            day.join(format!("rollout-2026-10-30T04-35-21-{child_id}.jsonl")),
            include_str!("testdata/0.166.0-child.jsonl"),
        )
        .unwrap();
        let agents = Cache::default();
        let list = agents.list(&parent, home.path(), false);
        assert_eq!(list.len(), 1);
        let agent = &list[0];
        assert_eq!(agent.id, child_id);
        assert_eq!(
            agent.tool_use_id.as_deref(),
            Some("call_BYpXSHei6q1iiaPTgoYP8UuQ")
        );
        assert_eq!(agent.agent_type, "default");
        assert_eq!(
            agent.description,
            "請在目前工作目錄讀取 note.txt，計算並回報它的總行數。不要修改任何檔案。"
        );
        assert_eq!(agent.nickname.as_deref(), Some("Poincare"));
        assert_eq!(agent.state, "done");
        assert_eq!(agent.tools, 1);

        // 子代理自己收到的就是明文的指示：不再從父對話補一次。
        let page = read(&agents, &parent, home.path(), child_id, Window::Tail, None).unwrap();
        let events = serde_json::to_value(&page.events).unwrap();
        let events: Vec<&Value> = events
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] != "status")
            .collect();
        let kinds: Vec<&str> = events
            .iter()
            .filter_map(|event| event["kind"].as_str())
            .collect();
        assert_eq!(
            kinds,
            [
                "user",
                "thinking",
                "assistant",
                "tool",
                "result",
                "assistant",
                "turn"
            ]
        );
        assert_eq!(events[0]["text"], agent.description);
    }

    #[test]
    fn codex_subagent_without_its_own_rollout_starts_at_the_spawn() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/17");
        fs::create_dir_all(&day).unwrap();
        let parent_id = "01a14a04-3c14-7d92-91e2-84385a2b8a3f";
        let child_id = "01a14a06-0b10-7271-b083-d5e92aabb0c3";
        let parent = day.join(format!("rollout-2026-10-17T06-20-00-{parent_id}.jsonl"));
        let spawned = "2026-10-17T13:21:12.540Z";
        write(
            &parent,
            &[
                json!({"timestamp":"2026-10-17T13:20:00.000Z","type":"session_meta","payload":{"id":parent_id,"cwd":"/work/app"}}),
                json!({"timestamp":spawned,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call_1","arguments":"{\"task_name\":\"找入口\"}"}}),
                json!({"timestamp":"2026-10-17T13:21:13.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"call_1","kind":"started","agent_thread_id":child_id}}}),
            ],
        );
        let list = Cache::default().list(&parent, home.path(), true);
        assert_eq!(list.len(), 1);
        assert!(list[0].started_at.is_some());
        assert_eq!(list[0].started_at, transcript::parse_timestamp(spawned));
    }

    #[test]
    fn multi_agent_v2_inherited_context_stays_running_on_spawn_and_handles_abort_and_isolation() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/11");
        fs::create_dir_all(&day).unwrap();
        let parent_id = "01a262e8-6c28-7091-a81a-e551f8156e4a";
        let child_id = "01a262e8-72ff-79f3-a10f-47d39080e1af";
        let stranger_id = "01a262e8-9999-7000-8000-000000000001";
        let parent = day.join(format!("rollout-2026-12-11T02-22-09-{parent_id}.jsonl"));
        let child = day.join(format!("rollout-2026-12-11T02-22-10-{child_id}.jsonl"));
        let stranger = day.join(format!("rollout-2026-12-11T02-22-11-{stranger_id}.jsonl"));
        let now_iso = jiff::Timestamp::now().to_string();

        write(
            &parent,
            &[
                json!({"timestamp":&now_iso,"type":"session_meta","payload":{"id":parent_id,"cwd":"/work/app"}}),
                json!({"timestamp":&now_iso,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","namespace":"collaboration","call_id":"call_v2","arguments":"{\"message\":\"检查 note.txt 行数\",\"task_name\":\"line_counter\"}"}}),
                json!({"timestamp":&now_iso,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"call_v2","kind":"started","agent_thread_id":child_id,"agent_path":"/root/line_counter"}}}),
            ],
        );
        // 子代理剛建立時只有繼承的父對話上下文（ordinal < subagent_history_start_ordinal），尚未寫出第一筆自身事件：
        // live 為 true 時應顯示為 running，不能誤判為 stopped。
        write(
            &child,
            &[
                json!({"timestamp":&now_iso,"ordinal":0,"type":"session_meta","payload":{"id":child_id,"parent_thread_id":parent_id,"cwd":"/work/app","agent_nickname":"Peirce","agent_path":"/root/line_counter","subagent_history_start_ordinal":5}}),
                json!({"timestamp":&now_iso,"ordinal":1,"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"父对话的旧消息"}]}}),
            ],
        );
        write(
            &stranger,
            &[
                json!({"timestamp":&now_iso,"ordinal":0,"type":"session_meta","payload":{"id":stranger_id,"cwd":"/work/app"}}),
                json!({"timestamp":&now_iso,"ordinal":1,"type":"event_msg","payload":{"type":"user_message","message":"无关会话"}}),
            ],
        );

        let agents = Cache::default();
        let list = agents.list(&parent, home.path(), true);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].state, "running");
        assert_eq!(list[0].description, "line_counter");
        assert_eq!(
            agents.codex_message(&parent, child_id).as_deref(),
            Some("检查 note.txt 行数")
        );

        // 拒絕透過子代理過程接口讀取非該父對話啟動的其他會話。
        assert!(read(
            &agents,
            &parent,
            home.path(),
            stranger_id,
            Window::Tail,
            None
        )
        .is_err());

        // 子代理寫入 turn_aborted 後，即使仍在 15 分鐘內也立即顯示為 stopped。
        let mut raw_child = fs::read_to_string(&child).unwrap();
        raw_child.push_str(&format!(
            "{}\n",
            json!({"timestamp":&now_iso,"ordinal":6,"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}})
        ));
        fs::write(&child, raw_child).unwrap();

        let after_abort = agents.list(&parent, home.path(), true);
        assert_eq!(after_abort[0].state, "stopped");
    }

    /// 0.170.0 實錄（隔離 CODEX_HOME、本機假模型，見 `testdata/README.md`）：只留 ordinal 不超過 `upto` 的行，時間整體平移
    /// `shift_ms`（判斷「最近仍有活動」用）。
    fn recorded(text: &str, upto: u64, shift_ms: i64) -> Vec<Value> {
        text.lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .filter(|value| {
                value["ordinal"]
                    .as_u64()
                    .is_none_or(|ordinal| ordinal <= upto)
            })
            .map(|mut value| {
                if let Some(at) = value["timestamp"]
                    .as_str()
                    .and_then(transcript::parse_timestamp)
                {
                    let moved = jiff::Timestamp::from_millisecond(at as i64 + shift_ms).unwrap();
                    value["timestamp"] = json!(moved.to_string());
                }
                value
            })
            .collect()
    }

    /// 把實錄截到（父對話 ordinal、子代理 ordinal）那一刻，傳回子代理的狀態。
    fn recorded_state(
        parent_text: &str,
        child_text: &str,
        ids: (&str, &str),
        upto: (u64, u64),
    ) -> Subagent {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/11");
        let parent = day.join(format!("rollout-2026-12-11T04-52-25-{}.jsonl", ids.0));
        let child = day.join(format!("rollout-2026-12-11T04-52-25-{}.jsonl", ids.1));
        // 實錄最後一行在 04:52:26.5 左右：整體移到現在。
        let shift = now_ms() as i64
            - transcript::parse_timestamp("2026-12-11T04:52:26.500Z").unwrap() as i64;
        write(&parent, &recorded(parent_text, upto.0, shift));
        write(&child, &recorded(child_text, upto.1, shift));
        let list = Cache::default().list(&parent, home.path(), true);
        assert_eq!(list.len(), 1, "{upto:?}");
        list.into_iter().next().unwrap()
    }

    /// 實錄 v1：完成通知之後用 `send_input` 再次派工，子代理開始新的一輪時回到執行中，做完才是完成。
    #[test]
    fn recorded_v1_send_input_redispatch_returns_subagent_to_running() {
        let parent = include_str!("testdata/0.170.0-v1-parent.jsonl");
        let child = include_str!("testdata/0.170.0-v1-child.jsonl");
        let ids = (
            "01a26372-0107-73b2-9e3e-2278115a848a",
            "01a26372-019a-76c3-9d56-47f7491f639c",
        );
        let at = |upto| recorded_state(parent, child, ids, upto);
        let first = at((12, 1));
        assert_eq!(first.state, "running");
        assert_eq!(first.nickname.as_deref(), Some("McClintock"));
        // 第一輪做完、父對話收到 <subagent_notification>（agent_path 是子代理的對話 ID）。
        assert_eq!(at((20, 13)).state, "done");
        // send_input 之後子代理開始第二輪。
        assert_eq!(at((24, 14)).state, "running");
        // 父對話還沒讀到 send_input，子代理已開始第二輪：完成通知早於新的一輪，不算數。
        assert_eq!(at((20, 14)).state, "running");
        assert_eq!(at((35, 22)).state, "done");
    }

    /// 實錄 v2：`followup_task` 再次派工（SubAgentActivity `interacted`）後回到執行中，第二次 `completed` 才是完成。
    #[test]
    fn recorded_v2_followup_task_returns_subagent_to_running() {
        let parent = include_str!("testdata/0.170.0-v2-parent.jsonl");
        let child = include_str!("testdata/0.170.0-v2-child.jsonl");
        let ids = (
            "01a26372-0389-74a0-bb8c-c58d497886d5",
            "01a26372-03f2-7c41-bb8f-0ea2b8a356ef",
        );
        let at = |upto| recorded_state(parent, child, ids, upto);
        let first = at((14, 16));
        assert_eq!(first.state, "running");
        assert_eq!(first.description, "probe_task");
        assert_eq!(at((20, 25)).state, "done");
        assert_eq!(at((28, 26)).state, "running");
        assert_eq!(at((20, 26)).state, "running");
        assert_eq!(at((33, 34)).state, "done");
        // v2 沒有 <subagent_notification>：完成靠 SubAgentActivity。
        assert!(!parent.contains("subagent_notification"));
    }

    /// 基於 0.170.0 v1 實錄重現：父對話在子代理第一輪進行中排隊 `send_input`，子代理結束第一輪（`task_complete`）後
    /// 立刻開始第二輪（`task_started`），而父對話收到第一輪 `<subagent_notification>` 的時間晚於第二輪 `task_started`。
    /// 第二輪進行中必須維持 `running`（含同毫秒情境），第二輪完成後才轉 `done`，中途被 `close_agent` 關閉仍轉 `stopped`。
    #[test]
    fn recorded_v1_queued_send_input_late_completion_notice_stays_running() {
        let parent_text = include_str!("testdata/0.170.0-v1-parent.jsonl");
        let child_text = include_str!("testdata/0.170.0-v1-child.jsonl");
        let parent_id = "01a26372-0107-73b2-9e3e-2278115a848a";
        let child_id = "01a26372-019a-76c3-9d56-47f7491f639c";
        let shift = now_ms() as i64
            - transcript::parse_timestamp("2026-12-11T04:52:26.500Z").unwrap() as i64;
        let ts = |iso: &str| {
            let base = transcript::parse_timestamp(iso).unwrap() as i64;
            jiff::Timestamp::from_millisecond(base + shift)
                .unwrap()
                .to_string()
        };

        // 取出 0.170.0 v1 實錄中與本情境對應的真實行，僅調整順序與時間戳模擬「排隊 send_input → 遲到的第一輪完成通知」。
        let mut parent_lines: Vec<Value> = recorded(parent_text, 35, shift);
        let spawn_prefix: Vec<Value> = parent_lines
            .iter()
            .filter(|v| v["ordinal"].as_u64().is_some_and(|o| o <= 12))
            .cloned()
            .collect();
        let mut send_input_call = parent_lines
            .iter()
            .find(|v| v["ordinal"].as_u64() == Some(21))
            .unwrap()
            .clone();
        let mut send_input_item = parent_lines
            .iter()
            .find(|v| v["ordinal"].as_u64() == Some(23))
            .unwrap()
            .clone();
        let mut send_input_out = parent_lines
            .iter()
            .find(|v| v["ordinal"].as_u64() == Some(24))
            .unwrap()
            .clone();
        let mut first_done_notice = parent_lines
            .iter()
            .find(|v| v["ordinal"].as_u64() == Some(20))
            .unwrap()
            .clone();
        // 父對話在第一輪進行中（.685Z）就排隊送出 send_input；
        // 第一輪完成通知遲至 .790Z 才寫入父對話（明顯晚於子代理第二輪 task_started 的 .720Z／.753Z）。
        send_input_call["timestamp"] = json!(ts("2026-12-11T04:52:25.685Z"));
        send_input_item["timestamp"] = json!(ts("2026-12-11T04:52:25.688Z"));
        send_input_out["timestamp"] = json!(ts("2026-12-11T04:52:25.690Z"));
        first_done_notice["timestamp"] = json!(ts("2026-12-11T04:52:25.790Z"));

        parent_lines = spawn_prefix;
        parent_lines.push(send_input_call);
        parent_lines.push(send_input_item);
        parent_lines.push(send_input_out);
        parent_lines.push(first_done_notice);

        // 子代理實錄截到第二輪 task_started（ordinal 14，.753Z；第一輪 task_complete 在 ordinal 13，.720Z），
        // 並另外測同毫秒（第二輪 task_started 與第一輪 task_complete 同為 .720Z）。
        for second_started_iso in ["2026-12-11T04:52:25.753Z", "2026-12-11T04:52:25.720Z"] {
            let home = tempfile::tempdir().unwrap();
            let day = home.path().join("sessions/2026/12/11");
            let parent = day.join(format!("rollout-2026-12-11T04-52-25-{parent_id}.jsonl"));
            let child = day.join(format!("rollout-2026-12-11T04-52-25-{child_id}.jsonl"));

            let mut child_lines = recorded(child_text, 14, shift);
            child_lines.last_mut().unwrap()["timestamp"] = json!(ts(second_started_iso));
            write(&parent, &parent_lines);
            write(&child, &child_lines);

            let cache = Cache::default();
            let running = cache.list(&parent, home.path(), true);
            assert_eq!(running.len(), 1);
            assert_eq!(
                running[0].state, "running",
                "第一轮完成通知晚于第二轮 task_started（{second_started_iso}）时，第二轮必须维持 running"
            );

            // 子代理第二輪完成（ordinal 22，task_complete）後轉為 done。
            let mut full_child = recorded(child_text, 22, shift);
            for line in &mut full_child {
                if line["ordinal"].as_u64() == Some(14) {
                    line["timestamp"] = json!(ts(second_started_iso));
                }
            }
            write(&child, &full_child);
            let done = cache.list(&parent, home.path(), true);
            assert_eq!(done[0].state, "done");
        }

        // 若第二輪進行中父對話明確呼叫 close_agent（時間晚於第二輪 task_started），仍應顯示 stopped。
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/11");
        let parent = day.join(format!("rollout-2026-12-11T04-52-25-{parent_id}.jsonl"));
        let child = day.join(format!("rollout-2026-12-11T04-52-25-{child_id}.jsonl"));
        let mut closed_parent = parent_lines;
        closed_parent.push(json!({
            "timestamp": ts("2026-12-11T04:52:25.810Z"),
            "ordinal": 40,
            "type": "event_msg",
            "payload": {
                "type": "item_completed",
                "item": {
                    "type": "CollabAgentToolCall",
                    "id": "call_close_1",
                    "tool": "close_agent",
                    "status": "completed",
                    "receiver_thread_ids": [child_id]
                }
            }
        }));
        write(&parent, &closed_parent);
        write(&child, &recorded(child_text, 14, shift));
        let stopped = Cache::default().list(&parent, home.path(), true);
        assert_eq!(stopped[0].state, "stopped");
    }

    /// 排隊 `send_input` 且第一輪完成通知晚於第二輪開始後，第二輪寫入 `turn_aborted`（使用者中斷，或 `close_agent` 之後
    /// 子代理寫入的中斷）必須顯示為 `stopped`，不得被遲到的第一輪完成通知誤判為 `done`。
    #[test]
    fn synthetic_v1_late_notice_then_second_turn_aborted_is_stopped() {
        let parent_text = include_str!("testdata/0.170.0-v1-parent.jsonl");
        let child_text = include_str!("testdata/0.170.0-v1-child.jsonl");
        let parent_id = "01a26372-0107-73b2-9e3e-2278115a848a";
        let child_id = "01a26372-019a-76c3-9d56-47f7491f639c";
        let shift = now_ms() as i64
            - transcript::parse_timestamp("2026-12-11T04:52:26.500Z").unwrap() as i64;
        let ts = |iso: &str| {
            let base = transcript::parse_timestamp(iso).unwrap() as i64;
            jiff::Timestamp::from_millisecond(base + shift)
                .unwrap()
                .to_string()
        };
        let all = recorded(parent_text, 35, shift);
        let pick = |o: u64| {
            all.iter()
                .find(|v| v["ordinal"].as_u64() == Some(o))
                .unwrap()
                .clone()
        };
        let mut parent_lines: Vec<Value> = all
            .iter()
            .filter(|v| v["ordinal"].as_u64().is_some_and(|o| o <= 12))
            .cloned()
            .collect();
        for (o, iso) in [
            (21, "2026-12-11T04:52:25.685Z"),
            (23, "2026-12-11T04:52:25.688Z"),
            (24, "2026-12-11T04:52:25.690Z"),
            (20, "2026-12-11T04:52:25.790Z"),
        ] {
            let mut line = pick(o);
            line["timestamp"] = json!(ts(iso));
            parent_lines.push(line);
        }
        let aborted = |at: &str| {
            json!({
                "timestamp": ts(at),
                "ordinal": 20,
                "type": "event_msg",
                "payload": {"type": "turn_aborted", "reason": "interrupted"}
            })
        };

        // 情境 A：第二輪進行中被中斷（寫入 turn_aborted）。
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/11");
        let parent = day.join(format!("rollout-2026-12-11T04-52-25-{parent_id}.jsonl"));
        let child = day.join(format!("rollout-2026-12-11T04-52-25-{child_id}.jsonl"));
        write(&parent, &parent_lines);
        let mut child_lines = recorded(child_text, 19, shift);
        child_lines.push(aborted("2026-12-11T04:52:25.800Z"));
        write(&child, &child_lines);
        assert_eq!(
            Cache::default().list(&parent, home.path(), true)[0].state,
            "stopped",
            "第二轮中断时不得被迟到的第一轮完成通知判为 done"
        );

        // 情境 B：父對話以 close_agent 關閉第二輪，子代理隨後寫入 turn_aborted。
        let mut closed = parent_lines;
        closed.push(json!({
            "timestamp": ts("2026-12-11T04:52:25.810Z"),
            "ordinal": 40,
            "type": "event_msg",
            "payload": {
                "type": "item_completed",
                "item": {
                    "type": "CollabAgentToolCall",
                    "id": "call_close_1",
                    "tool": "close_agent",
                    "status": "completed",
                    "receiver_thread_ids": [child_id]
                }
            }
        }));
        write(&parent, &closed);
        let mut child_lines = recorded(child_text, 19, shift);
        child_lines.push(aborted("2026-12-11T04:52:25.812Z"));
        write(&child, &child_lines);
        assert_eq!(
            Cache::default().list(&parent, home.path(), true)[0].state,
            "stopped",
            "close_agent 后写入 turn_aborted 时不得判为 done"
        );
    }

    #[test]
    fn incremental_codex_child_scan_skips_forked_prefix_dom_and_matches_full_scan() {
        use std::io::Write;
        use std::sync::atomic::Ordering;

        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/11");
        fs::create_dir_all(&day).unwrap();
        let parent_id = "01a26372-0389-74a0-bb8c-c58d497886d5";
        let child_id = "01a26372-03f2-7c41-bb8f-0ea2b8a356ef";
        let parent = day.join(format!("rollout-2026-12-11T04-52-25-{parent_id}.jsonl"));
        let child = day.join(format!("rollout-2026-12-11T04-52-25-{child_id}.jsonl"));

        let now_iso = jiff::Timestamp::now().to_string();
        write(
            &parent,
            &[
                json!({"timestamp":&now_iso,"type":"session_meta","payload":{"id":parent_id,"cwd":"/work/app"}}),
                json!({"timestamp":&now_iso,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","namespace":"collaboration","call_id":"call_inc","arguments":"{\"task_name\":\"inc_probe\",\"agent_type\":\"explorer\",\"message\":\"增量核对\"}"}}),
                json!({"timestamp":&now_iso,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"call_inc","kind":"started","agent_thread_id":child_id,"agent_path":"/agent/inc_probe"}}}),
            ],
        );

        // 建立 25 筆繼承自父對話的上下文（ordinal 0..25，含大型工具輸出）與子代理自身兩輪事件（ordinal 25..32）。
        let mut lines = Vec::new();
        lines.push(json!({
            "timestamp": &now_iso,
            "ordinal": 0,
            "type": "session_meta",
            "payload": {
                "id": child_id,
                "parent_thread_id": parent_id,
                "cwd": "/work/app",
                "agent_nickname": "Noether",
                "agent_role": "explorer",
                "subagent_history_start_ordinal": 25
            }
        }));
        let big_output = "y".repeat(16 * 1024);
        for ord in 1..25u64 {
            lines.push(json!({
                "timestamp": &now_iso,
                "ordinal": ord,
                "type": "response_item",
                "payload": {
                    "type": "function_call_output",
                    "call_id": format!("parent_call_{ord}"),
                    "output": &big_output
                }
            }));
        }
        let own_start_idx = lines.len();
        lines.extend([
            json!({"timestamp":&now_iso,"ordinal":25,"type":"event_msg","payload":{"type":"task_started"}}),
            json!({"timestamp":&now_iso,"ordinal":26,"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c_dup_1","arguments":"{\"command\":[\"bash\",\"-lc\",\"ls\"]}"}}),
            // 同一 call_id 在另一條流重複寫入：跨增量批次仍須由同一個 Parser 去重，只計 1 次工具呼叫。
            json!({"timestamp":&now_iso,"ordinal":27,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"c_dup_1","command":"ls","status":"completed","exit_code":0,"aggregated_output":"a\n"}}}),
            json!({"timestamp":&now_iso,"ordinal":28,"type":"response_item","payload":{"type":"function_call_output","call_id":"c_dup_1","output":"{\"output\":\"a\\n\",\"metadata\":{\"exit_code\":0}}"}}),
            json!({"timestamp":&now_iso,"ordinal":29,"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"第一轮完成"}}),
            json!({"timestamp":&now_iso,"ordinal":30,"type":"event_msg","payload":{"type":"task_started"}}),
            json!({"timestamp":&now_iso,"ordinal":31,"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c_2","arguments":"{\"command\":[\"bash\",\"-lc\",\"pwd\"]}"}}),
        ]);
        let own_line_count = (lines.len() - own_start_idx) as u64;

        let incremental = Cache::default();
        fs::write(&child, "").unwrap();
        // 首行 session_meta 尚未寫出時為 None 且不快取壞狀態。
        assert!(incremental.codex_stats(&child).is_none());

        let mut total_bytes = 0u64;
        for (idx, line) in lines.iter().enumerate() {
            let text = format!("{line}\n");
            let bytes = text.as_bytes();
            if idx >= own_start_idx {
                let mid = bytes.len() / 2;
                let prev = incremental.codex_stats(&child).unwrap();
                {
                    let mut f = fs::OpenOptions::new().append(true).open(&child).unwrap();
                    f.write_all(&bytes[..mid]).unwrap();
                }
                assert_eq!(incremental.codex_stats(&child).unwrap(), prev);
                {
                    let mut f = fs::OpenOptions::new().append(true).open(&child).unwrap();
                    f.write_all(&bytes[mid..]).unwrap();
                }
            } else {
                let mut f = fs::OpenOptions::new().append(true).open(&child).unwrap();
                f.write_all(bytes).unwrap();
            }
            total_bytes += bytes.len() as u64;

            let inc_stats = incremental.codex_stats(&child).unwrap();
            let full_stats = Cache::default().codex_stats(&child).unwrap();
            assert_eq!(inc_stats, full_stats, "step {idx}");
            assert_eq!(
                serde_json::to_value(incremental.list(&parent, home.path(), true)).unwrap(),
                serde_json::to_value(Cache::default().list(&parent, home.path(), true)).unwrap(),
                "list at step {idx}"
            );
        }

        // 25 筆 ordinal < 25 的父對話上下文皆由零配置 OrdinalOnly 略過，只有子代理自身 7 行進入 Value 解析。
        assert_eq!(
            incremental.value_parses.load(Ordering::Relaxed),
            own_line_count,
            "ordinal < start 的继承行不应构建 serde_json::Value DOM"
        );
        assert_eq!(incremental.child_bytes.load(Ordering::Relaxed), total_bytes);
        assert_eq!(incremental.codex_stats(&child).unwrap().tools, 2);

        // 截斷或原地覆寫重設：工具數與狀態回到新檔結果。
        write(
            &child,
            &[
                json!({"timestamp":&now_iso,"ordinal":0,"type":"session_meta","payload":{"id":child_id,"parent_thread_id":parent_id,"cwd":"/work/app","agent_nickname":"Emmy","subagent_history_start_ordinal":1}}),
                json!({"timestamp":&now_iso,"ordinal":1,"type":"event_msg","payload":{"type":"task_started"}}),
                json!({"timestamp":&now_iso,"ordinal":2,"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"重置后完成"}}),
            ],
        );
        let reset = incremental.codex_stats(&child).unwrap();
        assert_eq!(reset, Cache::default().codex_stats(&child).unwrap());
        assert_eq!(reset.nickname.as_deref(), Some("Emmy"));
        assert_eq!(reset.tools, 0);
        assert!(reset.finished);
    }
}
