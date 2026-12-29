//! Antigravity CLI 的子代理（`invoke_subagent` 啟動的背景子對話）。
//!
//! 原生結構（由 `agy 1.5.26` 隔離實測核對）：
//! - 父對話 `PLANNER_RESPONSE` 的 `tool_calls` 寫入 `invoke_subagent`（帶 `TypeName`、`Role`、`Prompt`），
//!   主對話事件將其正規化為 `Event::Tool { name: "Agent", id: "step-N-tool-M", .. }`。
//! - 緊接的 `GENERIC` 結果在 `"Created the following subagent:\n{...}"` 中帶回子代理的 `conversationId`；
//!   同時 `brain/<parent>/.system_generated/subagents/<child>.json` 記錄 `subagentDescriptor`、`state`
//!   （`SUBAGENT_STATE_ALIVE`／`SUBAGENT_STATE_KILLED`）與 `spawnStepIndex`。
//! - 子代理完成回合進入閒置時，父對話收到 `SYSTEM_MESSAGE`：`Subagent <uuid> has gone idle...`；
//!   父對話亦可用 `send_message` 再次喚醒子代理執行後續回合，或用 `manage_subagents`（`kill`／`kill_all`）終止。
//! - 子代理自身的對話紀錄位於 `brain/<child>/.system_generated/logs/transcript_full.jsonl`（回退 `transcript.jsonl`），
//!   父對話傳入的任務提示與後續訊息皆以 `sender=<parent>` 的 `SYSTEM_MESSAGE` 寫入該檔。

use super::{fabricated, parse};
use crate::{
    native::session_uuid,
    subagents::{event_at, now_ms, valid_id, Subagent, STALE_MS},
    transcript::{self, Event, Limits, Page, Window},
};
use rusqlite::{Connection, ErrorCode, OpenFlags};
use serde_json::{Map, Value};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};

/// 首次掃描大型父對話時最多往回讀的位元組數（之後變長時只增量往後讀），同 Claude Code 外掛。
const PARENT_TAIL: u64 = 4 * 1024 * 1024;
/// 子代理紀錄、狀態檔快取的上限（超過就整份清掉重來），同 Claude Code 外掛。
const CHILD_LIMIT: usize = 2048;
/// 父對話與資料庫查詢快取的上限。
const PARENT_LIMIT: usize = 256;

#[derive(Debug, Clone)]
struct Spawn {
    tool_use_id: String,
    generic_step: Option<u64>,
    child_id: Option<String>,
    type_name: String,
    role: String,
    prompt: String,
    spawned_at: Option<u64>,
    updated_at: Option<u64>,
    idle_notified: bool,
    reported_at: Option<u64>,
    killed: bool,
    stopped_by_restart: bool,
}

#[derive(Debug, Clone)]
enum PendingOp {
    Invoke {
        tool_use_id: String,
        type_name: String,
        role: String,
        prompt: String,
        at: Option<u64>,
    },
    Message {
        recipient: String,
        at: Option<u64>,
    },
    KillAll {
        at: Option<u64>,
    },
    Kill {
        ids: Vec<String>,
        at: Option<u64>,
    },
    Other,
}

#[derive(Default)]
struct ParentIndex {
    scanned: u64,
    pending: std::collections::VecDeque<PendingOp>,
    spawns: Vec<Spawn>,
}

/// 子代理紀錄算出來的部分。
#[derive(Debug, Clone, Default)]
struct ChildStats {
    started_at: Option<u64>,
    updated_at: Option<u64>,
    tools: u32,
    /// 最後一個有意義的事件是一輪結束（`Turn`，或沒有待辦的空白收尾）。最後是錯誤（429 這類會重試的）不算結束（見 `parse.rs` 的
    /// `is_error_message`）：仍照最近活動時間判斷。
    turn_settled: bool,
}

/// 子代理紀錄的增量掃描：記住讀到哪裡與解析器的狀態，紀錄變長時只讀新寫的完整行（每秒的忙閒判斷也會用到，
/// 不能每次整份重讀）。
struct ChildScan {
    len: u64,
    scanned: u64,
    parser: parse::Parser,
    stats: ChildStats,
    fallback_mtime: Option<u64>,
}

impl ChildScan {
    fn new(parent_id: &str) -> Self {
        Self {
            len: 0,
            scanned: 0,
            parser: parse::Parser::subagent(None, Some(parent_id.to_string())),
            stats: ChildStats::default(),
            fallback_mtime: None,
        }
    }

    /// 從上次讀到的地方讀到 `len`，只處理完整的行；傳回讀了多少位元組。
    fn advance(&mut self, path: &Path, len: u64) -> io::Result<u64> {
        let mut file = File::open(path)?;
        file.seek(SeekFrom::Start(self.scanned))?;
        let reader = BufReader::with_capacity(64 * 1024, file.take(len - self.scanned));
        let mut events = Vec::new();
        let stats = &mut self.stats;
        let parser = &mut self.parser;
        let end = transcript::for_each_line_from(
            reader,
            transcript::LINE_LIMIT,
            self.scanned,
            |_, raw| {
                let mut empty_final = false;
                if let Ok(value) = serde_json::from_slice::<Value>(raw) {
                    match value["type"].as_str() {
                        Some("PLANNER_RESPONSE") if value["status"] == "DONE" => {
                            let no_calls = value.get("tool_calls").is_none_or(|calls| {
                                calls.is_null() || calls.as_array().is_some_and(Vec::is_empty)
                            });
                            empty_final = no_calls
                                && !value["content"].as_str().is_some_and(fabricated::speaks);
                            if !no_calls {
                                stats.turn_settled = false;
                            }
                        }
                        Some("GENERIC" | "USER_INPUT" | "ERROR_MESSAGE") => {
                            stats.turn_settled = false
                        }
                        _ => {}
                    }
                    if let Some(at) = parse::at(&value) {
                        stats.started_at = stats.started_at.or(Some(at));
                        stats.updated_at = Some(at);
                    }
                }
                events.clear();
                transcript::LineParser::parse_line(parser, raw, &mut events);
                for event in &events {
                    match event {
                        // 模型自己編的訊息不表示還在做，也不表示做完了。
                        Event::Status(_) | Event::Fabricated { .. } => {}
                        Event::Tool { .. } => {
                            stats.tools += 1;
                            stats.turn_settled = false;
                        }
                        Event::Turn { .. } => stats.turn_settled = true,
                        _ => stats.turn_settled = false,
                    }
                }
                if empty_final && !parser.has_pending_background_work() {
                    stats.turn_settled = true;
                }
                true
            },
        )?;
        let read = end - self.scanned;
        self.scanned = end;
        self.len = len;
        Ok(read)
    }

    fn stats(&self) -> ChildStats {
        let mut stats = self.stats.clone();
        stats.updated_at = stats.updated_at.or(self.fallback_mtime);
        stats
    }
}

#[derive(Debug, Clone, Default)]
struct NativeDescriptor {
    type_name: String,
    role: String,
    killed: bool,
    spawn_step_index: Option<u64>,
}

#[derive(Debug, Clone, Default)]
struct DbChildState {
    /// 摘要資料庫的 `status` 是 `CASCADE_RUN_STATUS_RUNNING`。資料庫可能延遲或殘留，不能壓過父對話明確的閒置通知。
    running: bool,
}

/// 狀態檔（`subagents/<id>.json`）的快取：檔案長度與修改時間沒變就沿用上次讀出的內容。
type DescriptorEntry = (u64, Option<SystemTime>, Option<(String, NativeDescriptor)>);
/// 摘要資料庫與它的 WAL 的長度、修改時間：沒變就沿用上次查到的結果。
type DbStamp = (
    Option<(u64, Option<SystemTime>)>,
    Option<(u64, Option<SystemTime>)>,
);

#[derive(Default)]
struct DbCache {
    stamp: Option<DbStamp>,
    by_parent: HashMap<String, HashMap<String, DbChildState>>,
}

/// 子代理清單用到的快取。每秒的忙閒判斷（`statusline_live`、`state`）也會走 `running_count`：父對話、子代理紀錄
/// 都只增量往後讀，狀態檔與資料庫照長度與修改時間沿用，沒有變化時只剩幾次 `stat`。
#[derive(Default)]
pub struct Cache {
    parents: Mutex<HashMap<PathBuf, ParentIndex>>,
    children: Mutex<HashMap<PathBuf, ChildScan>>,
    descriptors: Mutex<HashMap<PathBuf, DescriptorEntry>>,
    db: Mutex<DbCache>,
    /// 測試用：子代理紀錄實際讀了多少位元組、列了幾次清單。
    #[cfg(test)]
    child_bytes: std::sync::atomic::AtomicU64,
    #[cfg(test)]
    listed: std::sync::atomic::AtomicU64,
}

impl Cache {
    pub fn clear(&self) {
        self.parents.lock().unwrap().clear();
        self.children.lock().unwrap().clear();
        self.descriptors.lock().unwrap().clear();
        *self.db.lock().unwrap() = DbCache::default();
    }

    /// 列出指定父對話啟動的全部子代理，按啟動時間由新到舊排序。
    pub fn list(&self, parent_path: &Path, agy_dir: &Path, live: bool) -> Vec<Subagent> {
        #[cfg(test)]
        self.listed
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let parent_file = prefer_full_path(parent_path);
        let Some(parent_id) = parent_id_of(&parent_file) else {
            return Vec::new();
        };
        let mut spawns = self.spawns(&parent_file);
        let descriptors = self.descriptors(agy_dir, &parent_id);
        let db_states = self.db_children(agy_dir, &parent_id);

        // 若父對話讀取到的是截斷紀錄導致 GENERIC 未帶回 conversationId，或父對話尚未刷出而原生 subagents/<id>.json 已寫出，補齊關聯。
        for (cid, desc) in &descriptors {
            if spawns.iter().any(|s| s.child_id.as_deref() == Some(cid)) {
                continue;
            }
            let paired = desc.spawn_step_index.and_then(|step| {
                spawns
                    .iter_mut()
                    .find(|s| s.child_id.is_none() && s.generic_step == Some(step))
            });
            if let Some(unpaired) = paired {
                unpaired.child_id = Some(cid.clone());
                if unpaired.type_name.is_empty() {
                    unpaired.type_name = desc.type_name.clone();
                }
                if unpaired.role.is_empty() {
                    unpaired.role = desc.role.clone();
                }
            } else {
                spawns.push(Spawn {
                    tool_use_id: String::new(),
                    generic_step: desc.spawn_step_index,
                    child_id: Some(cid.clone()),
                    type_name: desc.type_name.clone(),
                    role: desc.role.clone(),
                    prompt: String::new(),
                    spawned_at: None,
                    updated_at: None,
                    idle_notified: false,
                    reported_at: None,
                    killed: desc.killed,
                    stopped_by_restart: false,
                });
            }
        }

        let now = now_ms();
        let mut list = Vec::new();
        for spawn in spawns {
            let Some(child_id) = spawn.child_id.clone() else {
                continue;
            };
            let desc = descriptors.get(&child_id);
            let db_state = db_states.get(&child_id);
            let stats = locate_child(agy_dir, &child_id)
                .and_then(|path| self.child_stats(&path, &parent_id));

            let killed = spawn.killed || desc.is_some_and(|d| d.killed);
            let db_running = db_state.is_some_and(|d| d.running);
            let reawakened = !spawn.idle_notified
                && spawn
                    .updated_at
                    .zip(stats.as_ref().and_then(|s| s.updated_at))
                    .is_some_and(|(parent_at, child_at)| parent_at > child_at);
            let turn_settled = !reawakened && stats.as_ref().is_some_and(|s| s.turn_settled);

            let started_at = stats
                .as_ref()
                .and_then(|s| s.started_at)
                .or(spawn.spawned_at);
            let updated_at = stats
                .as_ref()
                .and_then(|s| s.updated_at)
                .max(spawn.reported_at)
                .or(spawn.updated_at)
                .or(spawn.spawned_at);

            // 順序：明確的終止 → 父對話明確的閒置通知（資料庫延遲或殘留的 RUNNING 不能壓過它）→ 一輪已結束 →
            // 資料庫顯示執行中 → 最近仍有活動。最後是錯誤（429 這類會重試的）不算中斷，照最近活動時間判斷。
            let state =
                if killed || (spawn.stopped_by_restart && !turn_settled && !spawn.idle_notified) {
                    "stopped"
                } else if spawn.idle_notified || (turn_settled && !db_running) {
                    "done"
                } else if live
                    && (db_running || updated_at.is_none_or(|at| now.saturating_sub(at) < STALE_MS))
                {
                    "running"
                } else {
                    "stopped"
                };

            let raw_type = if !spawn.type_name.is_empty() {
                spawn.type_name.clone()
            } else {
                desc.map(|d| d.type_name.clone()).unwrap_or_default()
            };
            let agent_type = if raw_type.trim().is_empty() {
                "default".into()
            } else {
                raw_type
            };

            let role = if !spawn.role.is_empty() {
                spawn.role.clone()
            } else {
                desc.map(|d| d.role.clone()).unwrap_or_default()
            };
            let nickname = (!role.trim().is_empty() && role.trim() != agent_type)
                .then(|| role.trim().to_string());
            let first_prompt = transcript::first_line(&spawn.prompt);
            let description = if !first_prompt.trim().is_empty() {
                first_prompt
            } else {
                role.trim().to_string()
            };

            list.push(Subagent {
                id: child_id,
                tool_use_id: (!spawn.tool_use_id.is_empty()).then_some(spawn.tool_use_id),
                agent_type,
                description,
                background: true,
                started_at,
                updated_at,
                tools: stats.map_or(0, |s| s.tools),
                state,
                nickname,
                cli: "agy",
            });
        }
        list.sort_by_key(|agent| std::cmp::Reverse(agent.started_at.unwrap_or(0)));
        list
    }

    /// 計算指定父對話目前仍在背景執行中的子代理數量，供會話忙閒與「等子代理」狀態使用。
    pub fn running_count(&self, parent_path: &Path, agy_dir: &Path, live: bool) -> u64 {
        self.list(parent_path, agy_dir, live)
            .into_iter()
            .filter(|agent| agent.state == "running")
            .count() as u64
    }

    /// 驗證 `child_id` 屬於 `parent_path` 開出的子代理，並傳回其紀錄檔路徑。
    pub fn file(&self, parent_path: &Path, agy_dir: &Path, child_id: &str) -> Option<PathBuf> {
        let child_id = session_uuid(child_id)?;
        if !valid_id(&child_id) {
            return None;
        }
        let parent_file = prefer_full_path(parent_path);
        let parent_id = parent_id_of(&parent_file)?;
        let belongs = self
            .spawns(&parent_file)
            .iter()
            .any(|s| s.child_id.as_deref() == Some(child_id.as_str()))
            || self
                .descriptors(agy_dir, &parent_id)
                .contains_key(&child_id);
        if !belongs {
            return None;
        }
        locate_child(agy_dir, &child_id).or_else(|| {
            Some(
                agy_dir
                    .join("brain")
                    .join(child_id)
                    .join(".system_generated/logs/transcript_full.jsonl"),
            )
        })
    }

    /// 讀取子代理自身的執行過程；若首頁尚無父對話傳入的訊息則補上啟動時的 `Prompt`。
    pub fn read(
        &self,
        parent_path: &Path,
        agy_dir: &Path,
        child_id: &str,
        window: Window,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        let child_uuid = session_uuid(child_id).ok_or(io::ErrorKind::NotFound)?;
        if !valid_id(&child_uuid) {
            return Err(io::ErrorKind::NotFound.into());
        }
        let parent_file = prefer_full_path(parent_path);
        let parent_id = parent_id_of(&parent_file).ok_or(io::ErrorKind::NotFound)?;
        let spawns = self.spawns(&parent_file);
        let matched = spawns
            .iter()
            .find(|s| s.child_id.as_deref() == Some(child_uuid.as_str()));
        let belongs = matched.is_some()
            || self
                .descriptors(agy_dir, &parent_id)
                .contains_key(&child_uuid);
        if !belongs {
            return Err(io::ErrorKind::NotFound.into());
        }
        let child_path = locate_child(agy_dir, &child_uuid).ok_or(io::ErrorKind::NotFound)?;
        let mut page = transcript::read_with(
            &child_path,
            window,
            &Limits::default(),
            parse::Parser::subagent(cwd.map(String::from), Some(parent_id)),
        )?;
        if !page.more {
            let has_user = page
                .events
                .iter()
                .any(|event| matches!(event, Event::User { .. }));
            if !has_user {
                if let Some(prompt) = matched.map(|s| s.prompt.trim()).filter(|p| !p.is_empty()) {
                    let at = page
                        .events
                        .iter()
                        .find_map(event_at)
                        .or_else(|| matched.and_then(|s| s.spawned_at));
                    page.events.insert(
                        0,
                        Event::User {
                            uuid: None,
                            at,
                            text: transcript::keep_head(prompt, transcript::PROMPT_TEXT),
                            images: None,
                            origin: None,
                        },
                    );
                    page.offsets.insert(0, None);
                }
            }
        }
        Ok(page)
    }

    fn spawns(&self, parent_file: &Path) -> Vec<Spawn> {
        let Ok(mut parents) = self.parents.lock() else {
            return Vec::new();
        };
        if parents.len() >= PARENT_LIMIT && !parents.contains_key(parent_file) {
            parents.clear();
        }
        let index = parents.entry(parent_file.to_path_buf()).or_default();
        let len = parent_file.metadata().map_or(0, |meta| meta.len());
        if len < index.scanned {
            *index = ParentIndex::default();
        }
        if len > index.scanned {
            let _ = scan_parent(parent_file, index);
        }
        index.spawns.clone()
    }

    /// 子代理紀錄的統計：長度沒變就沿用；變長時只讀新寫的完整行（記住位置與解析器狀態）；變短（重寫）時從頭讀。
    fn child_stats(&self, path: &Path, parent_id: &str) -> Option<ChildStats> {
        let meta = path.metadata().ok()?;
        let len = meta.len();
        let mut scan = {
            let mut children = self.children.lock().ok()?;
            if let Some(hit) = children.get(path).filter(|scan| scan.len == len) {
                return Some(hit.stats());
            }
            // 拿出來讀，讀的時候不鎖著整份快取（別的子代理照樣查得到）。
            children
                .remove(path)
                .unwrap_or_else(|| ChildScan::new(parent_id))
        };
        if len < scan.scanned {
            scan = ChildScan::new(parent_id);
        }
        scan.fallback_mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64);
        let _read = scan.advance(path, len).ok()?;
        #[cfg(test)]
        self.child_bytes
            .fetch_add(_read, std::sync::atomic::Ordering::Relaxed);
        let stats = scan.stats();
        if let Ok(mut children) = self.children.lock() {
            if children.len() >= CHILD_LIMIT && !children.contains_key(path) {
                children.clear();
            }
            children.insert(path.to_path_buf(), scan);
        }
        Some(stats)
    }

    /// 父對話的狀態檔（`brain/<父>/.system_generated/subagents/<子>.json`）：每個檔案照長度與修改時間沿用上次讀出的
    /// 內容，只有變了的才重讀。
    fn descriptors(&self, agy_dir: &Path, parent_id: &str) -> HashMap<String, NativeDescriptor> {
        let mut out = HashMap::new();
        let dir = agy_dir
            .join("brain")
            .join(parent_id)
            .join(".system_generated/subagents");
        let Ok(entries) = fs::read_dir(dir) else {
            return out;
        };
        let Ok(mut cache) = self.descriptors.lock() else {
            return out;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("json") {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let (len, modified) = (meta.len(), meta.modified().ok());
            let hit = cache
                .get(&path)
                .filter(|(l, m, _)| *l == len && *m == modified)
                .map(|(_, _, parsed)| parsed.clone());
            let parsed = match hit {
                Some(parsed) => parsed,
                None => {
                    let parsed = read_descriptor(&path);
                    if cache.len() >= CHILD_LIMIT && !cache.contains_key(&path) {
                        cache.clear();
                    }
                    cache.insert(path, (len, modified, parsed.clone()));
                    parsed
                }
            };
            if let Some((cid, desc)) = parsed {
                out.insert(cid, desc);
            }
        }
        out
    }

    /// 摘要資料庫裡這個父對話的子代理：資料庫與 WAL 的長度、修改時間都沒變時沿用上次查到的結果，不重新開檔查詢。
    /// 若查詢因資料庫忙碌（busy）或鎖定而失敗，絕不把空結果寫入快取，也不更新該時間戳，確保下次呼叫能重試。
    fn db_children(&self, agy_dir: &Path, parent_id: &str) -> HashMap<String, DbChildState> {
        let stamp_of = |path: PathBuf| {
            path.metadata()
                .ok()
                .map(|meta| (meta.len(), meta.modified().ok()))
        };
        let stamp = (
            stamp_of(agy_dir.join("conversation_summaries.db")),
            stamp_of(agy_dir.join("conversation_summaries.db-wal")),
        );
        if let Ok(cache) = self.db.lock() {
            if cache.stamp == Some(stamp) {
                if let Some(hit) = cache.by_parent.get(parent_id) {
                    return hit.clone();
                }
            }
        }
        // 在鎖外執行 SQLite 查詢（內含 busy_timeout），且僅在查詢成功時寫入快取。
        let Some(found) = query_db_children(agy_dir, parent_id) else {
            return HashMap::new();
        };
        if let Ok(mut cache) = self.db.lock() {
            if cache.stamp != Some(stamp) {
                cache.stamp = Some(stamp);
                cache.by_parent.clear();
            }
            if cache.by_parent.len() >= PARENT_LIMIT {
                cache.by_parent.clear();
            }
            cache.by_parent.insert(parent_id.to_string(), found.clone());
        }
        found
    }
}

fn prefer_full_path(path: &Path) -> PathBuf {
    if path.file_name().and_then(|s| s.to_str()) == Some("transcript.jsonl") {
        let full = path.with_file_name("transcript_full.jsonl");
        if full.is_file() {
            return full;
        }
    }
    path.to_path_buf()
}

pub(super) fn parent_id_of(path: &Path) -> Option<String> {
    path.ancestors()
        .nth(3)?
        .file_name()?
        .to_str()
        .and_then(session_uuid)
}

pub(super) fn locate_child(agy_dir: &Path, child_id: &str) -> Option<PathBuf> {
    let id = session_uuid(child_id)?;
    let logs = agy_dir
        .join("brain")
        .join(id)
        .join(".system_generated/logs");
    let full = logs.join("transcript_full.jsonl");
    if full.is_file() {
        return Some(full);
    }
    let compact = logs.join("transcript.jsonl");
    if compact.is_file() {
        return Some(compact);
    }
    None
}

fn scan_parent(path: &Path, index: &mut ParentIndex) -> io::Result<()> {
    let parent_id = parent_id_of(path);
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    // 第一次讀很長的父對話：只讀檔尾一段（更早開的子代理多半早已結束），從那裡的下一個完整行開始。
    let mut start = index.scanned;
    let mut skip_partial = false;
    if start == 0 && len > PARENT_TAIL {
        start = len - PARENT_TAIL;
        skip_partial = true;
    }
    file.seek(SeekFrom::Start(start))?;
    let mut reader = BufReader::with_capacity(256 * 1024, file.take(u64::MAX));
    let mut line = Vec::new();
    let mut at = start;
    if skip_partial {
        at += reader.read_until(b'\n', &mut line)? as u64;
    }
    loop {
        line.clear();
        let read = reader.read_until(b'\n', &mut line)?;
        if read == 0 || line.last() != Some(&b'\n') {
            break;
        }
        at += read as u64;
        if line.len() > transcript::LINE_LIMIT {
            continue;
        }
        let has_pending = !index.pending.is_empty();
        let interesting = (has_pending
            && (memchr::memmem::find(&line, b"GENERIC").is_some()
                || memchr::memmem::find(&line, b"PLANNER_RESPONSE").is_some()))
            || memchr::memmem::find(&line, b"invoke_subagent").is_some()
            || memchr::memmem::find(&line, b"send_message").is_some()
            || memchr::memmem::find(&line, b"manage_subagents").is_some()
            || memchr::memmem::find(&line, b"SYSTEM_MESSAGE").is_some()
            || memchr::memmem::find(&line, b"subagents and background tasks have been stopped")
                .is_some();
        if !interesting {
            continue;
        }
        let Ok(value) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let kind = value["type"].as_str().unwrap_or_default();
        let status = value["status"].as_str().unwrap_or_default();
        let line_at = parse::at(&value);

        if kind == "PLANNER_RESPONSE" && status == "DONE" {
            index.pending.clear();
            let Some(calls) = value["tool_calls"].as_array() else {
                continue;
            };
            let touches_subagent = calls.iter().any(|c| {
                matches!(
                    c["name"].as_str(),
                    Some("invoke_subagent" | "send_message" | "manage_subagents")
                )
            });
            if !touches_subagent {
                continue;
            }
            let anchor = parse::anchor(&value, at.saturating_sub(read as u64));
            for (idx, call) in calls.iter().enumerate() {
                let raw_name = call["name"].as_str().unwrap_or_default();
                let args = call["args"]
                    .as_object()
                    .map(|fields| {
                        fields
                            .iter()
                            .map(|(k, v)| (k.clone(), parse::argument(v)))
                            .collect::<Map<String, Value>>()
                    })
                    .unwrap_or_default();
                let str_field = |key: &str| {
                    args.get(key)
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or_default()
                        .to_string()
                };
                let op = match raw_name {
                    "invoke_subagent" => PendingOp::Invoke {
                        tool_use_id: format!("{anchor}-tool-{idx}"),
                        type_name: str_field("TypeName"),
                        role: str_field("Role"),
                        prompt: str_field("Prompt"),
                        at: line_at,
                    },
                    "send_message" => match session_uuid(&str_field("Recipient")) {
                        Some(recipient) => PendingOp::Message {
                            recipient,
                            at: line_at,
                        },
                        None => PendingOp::Other,
                    },
                    "manage_subagents" => match str_field("Action").as_str() {
                        "kill_all" => PendingOp::KillAll { at: line_at },
                        "kill" => {
                            let ids = args
                                .get("ConversationIds")
                                .and_then(Value::as_array)
                                .into_iter()
                                .flatten()
                                .filter_map(Value::as_str)
                                .filter_map(session_uuid)
                                .collect::<Vec<_>>();
                            PendingOp::Kill { ids, at: line_at }
                        }
                        _ => PendingOp::Other,
                    },
                    _ => PendingOp::Other,
                };
                index.pending.push_back(op);
            }
        } else if kind == "GENERIC"
            && (status == "DONE" || status == "ERROR" || status == "RUNNING")
        {
            let Some(op) = index.pending.pop_front() else {
                continue;
            };
            if status != "DONE" {
                continue;
            }
            let content = value["content"].as_str().unwrap_or_default();
            let generic_step = value["step_index"].as_u64();
            match op {
                PendingOp::Invoke {
                    tool_use_id,
                    type_name,
                    role,
                    prompt,
                    at: spawned_at,
                } => {
                    let child_id = parse::created_subagent_id(content);
                    index.spawns.push(Spawn {
                        tool_use_id,
                        generic_step,
                        child_id,
                        type_name,
                        role,
                        prompt,
                        spawned_at: spawned_at.or(line_at),
                        updated_at: line_at.or(spawned_at),
                        idle_notified: false,
                        reported_at: None,
                        killed: false,
                        stopped_by_restart: false,
                    });
                }
                PendingOp::Message { recipient, at } => {
                    if parse::send_message_succeeded(content) {
                        if let Some(spawn) = index
                            .spawns
                            .iter_mut()
                            .find(|s| s.child_id.as_deref() == Some(recipient.as_str()))
                        {
                            spawn.reported_at = None;
                            spawn.idle_notified = false;
                            spawn.stopped_by_restart = false;
                            spawn.updated_at = line_at.or(at).or(spawn.updated_at);
                        }
                    }
                }
                PendingOp::KillAll { at } => {
                    for spawn in &mut index.spawns {
                        spawn.killed = true;
                        spawn.updated_at = line_at.or(at).or(spawn.updated_at);
                    }
                }
                PendingOp::Kill { ids, at } => {
                    for spawn in &mut index.spawns {
                        if spawn
                            .child_id
                            .as_deref()
                            .is_some_and(|cid| ids.iter().any(|k| k == cid))
                        {
                            spawn.killed = true;
                            spawn.updated_at = line_at.or(at).or(spawn.updated_at);
                        }
                    }
                }
                PendingOp::Other => {}
            }
        } else if kind == "SYSTEM_MESSAGE" && status == "DONE" {
            if let Some(child) =
                parse::system_message_from(&value).and_then(|(sender, _)| session_uuid(sender))
            {
                if parent_id.as_deref() != Some(&child) {
                    if let Some(spawn) = index
                        .spawns
                        .iter_mut()
                        .find(|s| s.child_id.as_deref() == Some(&child))
                    {
                        spawn.reported_at = line_at;
                    }
                }
                continue;
            }
            let Some(body) = parse::system_message_body(&value) else {
                continue;
            };
            if body
                .starts_with("[Notice] All your subagents and background tasks have been stopped")
            {
                for spawn in &mut index.spawns {
                    if !spawn.idle_notified {
                        spawn.stopped_by_restart = true;
                        spawn.updated_at = line_at.or(spawn.updated_at);
                    }
                }
            } else if let Some(sub_id) = parse::subagent_idle_id(body) {
                if let Some(spawn) = index
                    .spawns
                    .iter_mut()
                    .find(|s| s.child_id.as_deref() == Some(sub_id.as_str()))
                {
                    spawn.idle_notified = true;
                    spawn.updated_at = line_at.or(spawn.updated_at);
                }
            }
        }
    }
    index.scanned = at;
    Ok(())
}

/// 讀一個狀態檔：子代理的對話 ID、類型、角色、是否已終止、在父對話哪一步開出來。
fn read_descriptor(path: &Path) -> Option<(String, NativeDescriptor)> {
    let bytes = fs::read(path).ok()?;
    let val = serde_json::from_slice::<Value>(&bytes).ok()?;
    let cid = val["conversationId"].as_str().and_then(session_uuid)?;
    let state = val["state"].as_str().unwrap_or_default();
    Some((
        cid,
        NativeDescriptor {
            type_name: val["subagentDescriptor"]["typeName"]
                .as_str()
                .unwrap_or_default()
                .to_string(),
            role: val["subagentDescriptor"]["role"]
                .as_str()
                .unwrap_or_default()
                .to_string(),
            killed: state.contains("KILLED") || state.contains("STOPPED"),
            spawn_step_index: val["spawnStepIndex"].as_u64(),
        },
    ))
}

fn is_db_busy(err: &rusqlite::Error) -> bool {
    matches!(
        err,
        rusqlite::Error::SqliteFailure(inner, _)
            if matches!(inner.code, ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked)
    )
}

/// 查摘要資料庫裡這個父對話的子代理是否執行中。只讀 `status`：`killed` 欄在 1.5.26 找不到證據，不查。
/// 僅在遇到 `DatabaseBusy`／`DatabaseLocked` 時回傳 `None` 交由呼叫方跳過快取；
/// 檔案不存在、表不存在等永久錯誤照舊回 `Some(空表)` 快取，單列轉型失敗只略過該列。
fn query_db_children(agy_dir: &Path, parent_id: &str) -> Option<HashMap<String, DbChildState>> {
    let mut out = HashMap::new();
    let db_path = agy_dir.join("conversation_summaries.db");
    if !db_path.is_file() {
        return Some(out);
    }
    let conn = match Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        Ok(conn) => conn,
        Err(err) if is_db_busy(&err) => return None,
        Err(_) => return Some(out),
    };
    let _ = conn.busy_timeout(std::time::Duration::from_millis(50));
    let mut stmt = match conn.prepare(
        "SELECT conversation_id, status FROM conversation_summaries WHERE parent_conversation_id = ?1",
    ) {
        Ok(stmt) => stmt,
        Err(err) if is_db_busy(&err) => return None,
        Err(_) => return Some(out),
    };
    let rows = match stmt.query_map([parent_id], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1).unwrap_or_default(),
        ))
    }) {
        Ok(rows) => rows,
        Err(err) if is_db_busy(&err) => return None,
        Err(_) => return Some(out),
    };
    for row in rows {
        match row {
            Ok((cid, status)) => {
                if let Some(cid) = session_uuid(&cid) {
                    out.insert(
                        cid,
                        DbChildState {
                            running: status == "CASCADE_RUN_STATUS_RUNNING",
                        },
                    );
                }
            }
            Err(err) if is_db_busy(&err) => return None,
            Err(_) => continue,
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::harness::{agy::Antigravity, Harness, Probe, Watch};
    use crate::queue::CliState;
    use serde_json::json;

    const PARENT_ID: &str = "84788d30-16c9-41dc-a3a0-2762af0ffec0";
    const CHILD_ID: &str = "2f75816b-60e1-4cf6-a5b1-7b4563610ef9";
    const OTHER_ID: &str = "11111111-2222-4333-8444-555555555555";

    fn write_log(dir: &Path, id: &str, content: &str) -> PathBuf {
        let path = dir
            .join("brain")
            .join(id)
            .join(".system_generated/logs/transcript_full.jsonl");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, content).unwrap();
        path
    }

    #[test]
    fn official_subagent_fixture_pairs_list_transcript_pause_and_security_boundaries() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let parent_path = write_log(
            dir.path(),
            PARENT_ID,
            include_str!("testdata/1.5.26-subagent-parent.jsonl"),
        );
        let child_path = write_log(
            dir.path(),
            CHILD_ID,
            include_str!("testdata/1.5.26-subagent-child.jsonl"),
        );
        write_log(
            dir.path(),
            OTHER_ID,
            include_str!("testdata/1.5.17-text.jsonl"),
        );

        let list = harness.subagents(&parent_path, false);
        assert_eq!(list.len(), 1);
        let item = &list[0];
        assert_eq!(item.id, CHILD_ID);
        assert_eq!(item.tool_use_id.as_deref(), Some("step-1-tool-0"));
        assert_eq!(item.agent_type, "research");
        assert_eq!(item.nickname.as_deref(), Some("Codebase Researcher"));
        assert_eq!(item.description, "Read demo.txt and summarize its lines.");
        assert!(item.background);
        assert_eq!(item.tools, 1);
        assert_eq!(item.state, "done");
        assert_eq!(item.cli, "agy");

        // 主對話解析：啟動時產生 Agent 卡片步驟，等待子代理期間發 Pause（不提早發 Turn），回報後才發 Turn。
        let parent_page = harness
            .read(
                &parent_path,
                Window::Tail,
                &Limits::default(),
                Some("/work/demo"),
            )
            .unwrap();
        assert!(parent_page.events.iter().any(|e| matches!(
            e,
            Event::Tool { id, name, summary, .. }
            if id == "step-1-tool-0" && name == "Agent" && summary == "Codebase Researcher"
        )));
        assert!(parent_page.events.iter().any(|e| matches!(
            e,
            Event::Pause {
                agents: Some(1),
                workflows: None,
                ..
            }
        )));
        assert_eq!(
            parent_page
                .events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );

        // 子代理過程：父對話透過 SYSTEM_MESSAGE 傳入的任務顯示為首則 User 訊息，工具與回覆完整呈現。
        let child_page = harness
            .subagent(&parent_path, CHILD_ID, Window::Tail, Some("/work/demo"))
            .unwrap();
        assert!(matches!(
            &child_page.events[0],
            Event::User { text, .. } if text == "Read demo.txt and summarize its lines."
        ));
        assert!(child_page.events.iter().any(|e| matches!(
            e,
            Event::Tool { name, summary, .. } if name == "Read" && summary == "demo.txt"
        )));
        assert!(child_page.events.iter().any(|e| matches!(
            e,
            Event::Assistant { text, .. } if text.contains("demo.txt contains 2 lines")
        )));
        assert_eq!(
            harness.subagent_file(&parent_path, CHILD_ID).as_deref(),
            Some(child_path.as_path())
        );

        // 安全邊界：拒絕跨會話讀取非本父對話啟動的 UUID，亦拒絕路徑穿越。
        assert!(harness
            .subagent(&parent_path, OTHER_ID, Window::Tail, None)
            .is_err());
        assert!(harness.subagent_file(&parent_path, OTHER_ID).is_none());
        assert!(harness
            .subagent(&child_path, PARENT_ID, Window::Tail, None)
            .is_err());
        assert!(harness
            .subagent(&parent_path, "../secret", Window::Tail, None)
            .is_err());
    }

    #[test]
    fn running_and_killed_subagents_drive_background_state_and_watch_targets() {
        struct IdleProbe(String);
        impl Probe for IdleProbe {
            fn pid(&self) -> u32 {
                1
            }
            fn created_at(&self) -> u64 {
                100
            }
            fn bound(&self) -> Option<String> {
                Some(self.0.clone())
            }
            fn registered(&mut self) {}
            fn statusline(&self) -> Option<Value> {
                Some(json!({
                    "product": "antigravity",
                    "at": 200,
                    "conversation_id": self.0,
                    "agent_state": "idle"
                }))
            }
            fn startup_prompt(&mut self) -> Option<crate::startup::Prompt> {
                None
            }
            fn program_state(&mut self) -> Option<String> {
                None
            }
            fn paused(&mut self, _: &str) -> Option<transcript::Paused> {
                None
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now_iso = jiff::Timestamp::now().to_string();

        // 第一階段：父對話剛開出子代理並進入等待（前 4 行），子代理檔案尚只有初始指令與工具呼叫，應為 running。
        let fixture_lines: Vec<String> = include_str!("testdata/1.5.26-subagent-parent.jsonl")
            .lines()
            .take(4)
            .map(|l| l.replace("2026-12-11T02:23:06Z", &now_iso))
            .collect();
        let parent_path = write_log(dir.path(), PARENT_ID, &(fixture_lines.join("\n") + "\n"));
        let child_partial: Vec<String> = include_str!("testdata/1.5.26-subagent-child.jsonl")
            .lines()
            .take(2)
            .map(|l| l.replace("2026-12-11T02:23:06Z", &now_iso))
            .collect();
        write_log(dir.path(), CHILD_ID, &(child_partial.join("\n") + "\n"));

        let list = harness.subagents(&parent_path, true);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].state, "running");

        // 父對話模型雖 idle，仍有執行中的子代理時會話忙閒回報 Background 且 detail.agents == 1。
        let (state, detail) = harness.state(&mut IdleProbe(PARENT_ID.into()));
        assert_eq!(state, CliState::Background);
        assert_eq!(detail.agents, 1);
        assert!(!detail.shells);

        // watch 應一併監看執行中子代理的紀錄檔。
        let mut targets = crate::follow::Targets::default();
        harness.watch(
            &Watch {
                pid: Some(1),
                created_at: 100,
                running: true,
                conversation: Some(PARENT_ID),
                cwd: None,
                agents: &list,
            },
            &mut targets,
        );
        assert!(targets
            .files
            .iter()
            .any(|p| p.to_string_lossy().contains(CHILD_ID)));

        // 第二階段：父對話呼叫 manage_subagents kill_all，子代理應轉為 stopped，父會話回到 Idle。
        let kill_lines = format!(
            "{}\n{}\n",
            json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": now_iso,
                "tool_calls": [{"name": "manage_subagents", "args": {"Action": "kill_all"}}]
            }),
            json!({
                "step_index": 5,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": now_iso,
                "content": "Successfully killed 1 subagent(s) and their descendants."
            })
        );
        let mut appended = fs::read_to_string(&parent_path).unwrap();
        appended.push_str(&kill_lines);
        fs::write(&parent_path, appended).unwrap();

        let after_kill = harness.subagents(&parent_path, true);
        assert_eq!(after_kill[0].state, "stopped");
        let (state_after, detail_after) = harness.state(&mut IdleProbe(PARENT_ID.into()));
        assert_eq!(state_after, CliState::Idle);
        assert_eq!(detail_after.agents, 0);
    }

    // ───── 以下是合成的測試：狀態檔、摘要資料庫、重新喚醒、重啟通知、可重試錯誤在 1.5.26 尚無實錄，照實錄的欄位
    // 與已確認的文字（`1.5.26-subagent-parent.jsonl`、`1.5.17-errors.jsonl`）組出來。 ─────

    /// 實錄樣本的前 `take` 行，時間換成 `now`（判斷「最近仍有活動」用）。
    fn fixture_at(fixture: &str, take: usize, now: &str) -> String {
        fixture
            .lines()
            .take(take)
            .map(|l| {
                l.replace("2026-12-11T02:23:06Z", now)
                    .replace("2026-12-11T02:23:07Z", now)
            })
            .collect::<Vec<_>>()
            .join("\n")
            + "\n"
    }

    /// 合成的一行（照 1.5.26 實錄的欄位）。
    fn synthetic_line(step: u64, kind: &str, at: &str, extra: Value) -> String {
        let mut value = json!({
            "step_index": step,
            "source": "MODEL",
            "type": kind,
            "status": "DONE",
            "created_at": at,
        });
        for (key, field) in extra.as_object().unwrap() {
            value[key] = field.clone();
        }
        format!("{value}\n")
    }

    /// 合成的父對話系統訊息（封套照實錄）。
    fn synthetic_system(step: u64, at: &str, body: &str) -> String {
        synthetic_line(
            step,
            "SYSTEM_MESSAGE",
            at,
            json!({
                "source": "SYSTEM",
                "content": format!(
                    "The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n{body}\n</SYSTEM_MESSAGE>"
                ),
            }),
        )
    }

    fn idle_body(at: &str) -> String {
        format!(
            "[Message] timestamp={at} sender=system priority=MESSAGE_PRIORITY_HIGH content=Subagent {CHILD_ID} has gone idle. This was the subagent's most recent response: done."
        )
    }

    fn append(path: &Path, text: &str) {
        let mut all = fs::read_to_string(path).unwrap();
        all.push_str(text);
        fs::write(path, all).unwrap();
    }

    fn iso(offset_ms: i64) -> String {
        (jiff::Timestamp::now() + jiff::SignedDuration::from_millis(offset_ms)).to_string()
    }

    const PARENT_FIXTURE: &str = include_str!("testdata/1.5.26-subagent-parent.jsonl");
    const CHILD_FIXTURE: &str = include_str!("testdata/1.5.26-subagent-child.jsonl");

    /// 合成：父對話的 GENERIC 沒帶回 conversationId（截斷）時，照狀態檔的 `spawnStepIndex` 配對；狀態檔改成 KILLED 就是中斷。
    #[test]
    fn synthetic_descriptor_pairs_spawn_and_killed_state_stops() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        let mut parent = fixture_at(PARENT_FIXTURE, 2, &now);
        parent.push_str(&synthetic_line(
            2,
            "GENERIC",
            &now,
            json!({"content": format!("Created At: {now}\nCompleted At: {now}\n(output truncated)")}),
        ));
        let parent_path = write_log(dir.path(), PARENT_ID, &parent);
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 2, &now));
        let states = dir
            .path()
            .join("brain")
            .join(PARENT_ID)
            .join(".system_generated/subagents");
        fs::create_dir_all(&states).unwrap();
        let descriptor = |state: &str| {
            json!({
                "conversationId": CHILD_ID,
                "subagentDescriptor": {"typeName": "research", "role": "Codebase Researcher"},
                "state": state,
                "spawnStepIndex": 2,
            })
            .to_string()
        };
        fs::write(
            states.join(format!("{CHILD_ID}.json")),
            descriptor("SUBAGENT_STATE_ALIVE"),
        )
        .unwrap();
        let list = harness.subagents(&parent_path, true);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, CHILD_ID);
        assert_eq!(list[0].tool_use_id.as_deref(), Some("step-1-tool-0"));
        assert_eq!(list[0].state, "running");

        fs::write(
            states.join(format!("{CHILD_ID}.json")),
            descriptor("SUBAGENT_STATE_KILLED"),
        )
        .unwrap();
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "stopped");
    }

    /// 合成：摘要資料庫顯示 RUNNING（延遲或殘留）時，父對話明確的閒置通知仍算完成；沒有閒置通知、活動已久時，資料庫的
    /// RUNNING 才讓它算執行中。
    #[test]
    fn synthetic_db_running_does_not_override_idle_notice() {
        let create_db = |dir: &Path| {
            let conn = Connection::open(dir.join("conversation_summaries.db")).unwrap();
            conn.execute_batch(&format!(
                "CREATE TABLE conversation_summaries (conversation_id TEXT, status TEXT, parent_conversation_id TEXT);
                 INSERT INTO conversation_summaries VALUES ('{CHILD_ID}', 'CASCADE_RUN_STATUS_RUNNING', '{PARENT_ID}');"
            ))
            .unwrap();
        };
        // 有閒置通知：完成。
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 6, &now));
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 4, &now));
        create_db(dir.path());
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "done");

        // 沒有閒置通知、子代理一段時間沒寫：沒有資料庫時是中斷，資料庫寫著 RUNNING 時是執行中。
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let parent_path = write_log(
            dir.path(),
            PARENT_ID,
            &fixture_at(PARENT_FIXTURE, 4, "2026-12-11T02:23:06Z"),
        );
        write_log(
            dir.path(),
            CHILD_ID,
            &fixture_at(CHILD_FIXTURE, 2, "2026-12-11T02:23:06Z"),
        );
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "stopped");
        create_db(dir.path());
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "running");
        // 會話不在跑：資料庫的 RUNNING 不算。
        assert_eq!(harness.subagents(&parent_path, false)[0].state, "stopped");
    }

    #[test]
    fn child_report_requires_a_settled_turn_before_parent_is_idle() {
        // 整則都是模型編的訊息時，跟空白的收尾一樣算這一輪結束。
        let made_up = "user\n<USER_REQUEST>\n继续。\n</USER_REQUEST>";
        for (text, db_running) in [
            ("", false),
            ("finished", false),
            (made_up, false),
            ("", true),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let harness = Antigravity::new(dir.path());
            let t = iso(-1000);
            let later = iso(0);
            let parent = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 4, &t));
            let child = write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 2, &t));
            let conn = Connection::open(dir.path().join("conversation_summaries.db")).unwrap();
            conn.execute_batch("CREATE TABLE conversation_summaries(conversation_id TEXT,status TEXT,parent_conversation_id TEXT)").unwrap();
            conn.execute(
                "INSERT INTO conversation_summaries VALUES(?1,?2,?3)",
                [
                    CHILD_ID,
                    if db_running {
                        "CASCADE_RUN_STATUS_RUNNING"
                    } else {
                        "CASCADE_RUN_STATUS_IDLE"
                    },
                    PARENT_ID,
                ],
            )
            .unwrap();
            append(
                &child,
                &synthetic_line(
                    2,
                    "PLANNER_RESPONSE",
                    &t,
                    json!({"tool_calls":[{"name":"send_message","args":{"Recipient":PARENT_ID,"Message":"report"}}]}),
                ),
            );
            append(&parent,&synthetic_system(4,&t,&format!("[Message] timestamp={t} sender={CHILD_ID} priority=MESSAGE_PRIORITY_HIGH content=report")));
            append(
                &child,
                &synthetic_line(
                    3,
                    "PLANNER_RESPONSE",
                    &later,
                    json!({"tool_calls":[{"name":"read_file","args":{}}]}),
                ),
            );
            assert_eq!(harness.subagents(&parent, true)[0].state, "running");
            append(
                &child,
                &synthetic_line(
                    4,
                    "PLANNER_RESPONSE",
                    &later,
                    json!({"tool_calls":[],"content":text}),
                ),
            );
            assert_eq!(
                harness.subagents(&parent, true)[0].state,
                if db_running { "running" } else { "done" }
            );
            assert_eq!(
                harness.subagents.running_count(&parent, dir.path(), true),
                u64::from(db_running)
            );
            assert_eq!(
                harness.state(&mut IdleParent).0,
                if db_running {
                    CliState::Background
                } else {
                    CliState::Idle
                }
            );
        }
    }
    /// 合成：已閒置的子代理被 `send_message` 重新喚醒時回到執行中，再次收到閒置通知才完成。
    #[test]
    fn synthetic_send_message_reawakens_idle_subagent() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(-5_000);
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 6, &now));
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 4, &now));
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "done");

        let later = iso(0);
        append(
            &parent_path,
            &(synthetic_line(
                6,
                "PLANNER_RESPONSE",
                &later,
                json!({"tool_calls": [{"name": "send_message", "args": {"Recipient": CHILD_ID, "Message": "Count the words too."}}]}),
            ) + &synthetic_line(
                7,
                "GENERIC",
                &later,
                json!({"content": format!("Message sent to \"{CHILD_ID}\".")}),
            )),
        );
        let list = harness.subagents(&parent_path, true);
        assert_eq!(list[0].state, "running");
        let (state, detail) = harness.state(&mut IdleParent);
        assert_eq!(state, CliState::Background);
        assert_eq!(detail.agents, 1);

        append(
            &parent_path,
            &synthetic_system(8, &later, &idle_body(&later)),
        );
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "done");
        assert_eq!(harness.state(&mut IdleParent).0, CliState::Idle);
    }

    /// 合成：CLI 重啟（`[Notice] All your subagents and background tasks have been stopped…`）時，一輪還沒結束的子代理算中斷。
    #[test]
    fn synthetic_restart_notice_stops_unsettled_subagent() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        let mut parent = fixture_at(PARENT_FIXTURE, 4, &now);
        parent.push_str(&synthetic_system(
            4,
            &now,
            "[Notice] All your subagents and background tasks have been stopped because the session was restarted.",
        ));
        let parent_path = write_log(dir.path(), PARENT_ID, &parent);
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 2, &now));
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "stopped");
    }

    /// 合成：子代理最後一行是會重試的錯誤（429，照 `1.5.17-errors.jsonl`）時不算中斷，照最近活動時間仍是執行中。
    #[test]
    fn synthetic_retryable_error_keeps_subagent_running() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 4, &now));
        let mut child = fixture_at(CHILD_FIXTURE, 2, &now);
        child.push_str(&synthetic_line(
            3,
            "ERROR_MESSAGE",
            &now,
            json!({"source": "SYSTEM", "error": "API error (attempt 1): Error 429, Message: Isolated quota exhausted, Status: RESOURCE_EXHAUSTED, Details: []"}),
        ));
        write_log(dir.path(), CHILD_ID, &child);
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "running");
        let (state, detail) = harness.state(&mut IdleParent);
        assert_eq!(state, CliState::Background);
        assert_eq!(detail.agents, 1);
    }

    /// 子代理紀錄只讀新寫的部分：沒變就不讀，變長時只讀新增的位元組，結果與整份讀相同。
    #[test]
    fn child_log_is_read_incrementally() {
        use std::sync::atomic::Ordering;
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 4, &now));
        let head = fixture_at(CHILD_FIXTURE, 2, &now);
        let child_path = write_log(dir.path(), CHILD_ID, &head);
        let bytes = || harness.subagents.child_bytes.load(Ordering::Relaxed);

        assert_eq!(harness.subagents(&parent_path, true)[0].state, "running");
        assert_eq!(bytes(), head.len() as u64);
        for _ in 0..3 {
            harness.subagents(&parent_path, true);
        }
        assert_eq!(bytes(), head.len() as u64, "沒變就不重讀");

        let full = fixture_at(CHILD_FIXTURE, 4, &now);
        fs::write(&child_path, &full).unwrap();
        let list = harness.subagents(&parent_path, true);
        assert_eq!(bytes(), full.len() as u64, "只讀新增的部分");
        // 解析器的狀態接著用：工具呼叫數與「一輪已結束」跟整份讀一樣。
        assert_eq!(list[0].tools, 1);
        assert_eq!(list[0].state, "done");
        let fresh = Antigravity::new(dir.path());
        let whole = fresh.subagents(&parent_path, true);
        assert_eq!(whole[0].tools, list[0].tools);
        assert_eq!(whole[0].state, list[0].state);
    }

    /// 每秒的 statusLine：模型工作中、有背景命令或在等確認時不列子代理清單；閒置時才看還有沒有子代理在跑。
    #[test]
    fn statusline_only_counts_subagents_when_idle() {
        use std::sync::atomic::Ordering;
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(0);
        write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 4, &now));
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 2, &now));
        let listed = || harness.subagents.listed.load(Ordering::Relaxed);
        let status = |extra: Value| {
            let mut value =
                json!({"product": "antigravity", "at": 1, "conversation_id": PARENT_ID});
            for (key, field) in extra.as_object().unwrap() {
                value[key] = field.clone();
            }
            harness
                .statusline_live(&value, 0)
                .and_then(|live| live.status)
        };
        for busy in [
            json!({"agent_state": "working"}),
            json!({"agent_state": "tool_use", "tool_confirmation_pending": true}),
            json!({"agent_state": "idle", "task_count": 2}),
        ] {
            status(busy);
        }
        assert_eq!(listed(), 0, "工作中、等確認、有背景命令時不列清單");
        assert_eq!(
            status(json!({"agent_state": "idle"})).as_deref(),
            Some("background")
        );
        assert_eq!(listed(), 1);
    }

    /// 合成：`send_message` 失敗文字（即使 `status: "DONE"` 且不帶 `Error:` 前綴）不可把已完成子代理誤判回執行中。
    #[test]
    fn synthetic_send_message_error_does_not_reawaken_idle_subagent() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let now = iso(-5_000);
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 6, &now));
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 4, &now));
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "done");

        let later = iso(0);
        append(
            &parent_path,
            &(synthetic_line(
                6,
                "PLANNER_RESPONSE",
                &later,
                json!({"tool_calls": [{"name": "send_message", "args": {"Recipient": CHILD_ID, "Message": "Ping"}}]}),
            ) + &synthetic_line(
                7,
                "GENERIC",
                &later,
                json!({"content": format!("recipient \"{CHILD_ID}\" not found")}),
            )),
        );
        assert_eq!(harness.subagents(&parent_path, true)[0].state, "done");
        let (state, detail) = harness.state(&mut IdleParent);
        assert_eq!(state, CliState::Idle);
        assert_eq!(detail.agents, 0);
    }

    /// 合成：摘要資料庫忙碌（`SQLITE_BUSY`）時不可把空結果寫入快取；鎖釋放後即使檔案大小與修改時間未變，
    /// 下次查詢必須重新讀取並取得 `CASCADE_RUN_STATUS_RUNNING`。
    #[test]
    fn synthetic_busy_db_does_not_cache_empty_result() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let old = "2026-12-11T02:23:06Z";
        let parent_path = write_log(dir.path(), PARENT_ID, &fixture_at(PARENT_FIXTURE, 4, old));
        write_log(dir.path(), CHILD_ID, &fixture_at(CHILD_FIXTURE, 2, old));

        let db_path = dir.path().join("conversation_summaries.db");
        let writer = Connection::open(&db_path).unwrap();
        writer
            .execute_batch(&format!(
                "CREATE TABLE conversation_summaries (conversation_id TEXT, status TEXT, parent_conversation_id TEXT);
                 INSERT INTO conversation_summaries VALUES ('{CHILD_ID}', 'CASCADE_RUN_STATUS_RUNNING', '{PARENT_ID}');"
            ))
            .unwrap();

        // 以排他交易鎖住資料庫，使唯讀連線在 50ms busy_timeout 後失敗（SQLITE_BUSY）。
        writer.execute_batch("BEGIN EXCLUSIVE;").unwrap();
        let meta_before = fs::metadata(&db_path).unwrap();
        assert_eq!(
            harness.subagents(&parent_path, true)[0].state,
            "stopped",
            "数据库忙碌时暂时读不到 RUNNING，应回退为 stopped"
        );

        // ROLLBACK 釋放鎖（不變更資料庫檔案長度與修改時間）。
        writer.execute_batch("ROLLBACK;").unwrap();
        let meta_after = fs::metadata(&db_path).unwrap();
        assert_eq!(meta_before.len(), meta_after.len());
        assert_eq!(meta_before.modified().ok(), meta_after.modified().ok());

        // 忙碌時的空結果未被快取，釋放後立刻讀到 RUNNING。
        assert_eq!(
            harness.subagents(&parent_path, true)[0].state,
            "running",
            "锁释放后即使 stamp 未变，也应重新查到 RUNNING"
        );
    }

    /// 合成：非忙碌／鎖定的永久資料庫錯誤（例如缺少 `conversation_summaries` 表）仍寫入快取，
    /// 避免每秒重開檔查詢；單列欄位轉型失敗（如 `conversation_id` 為 NULL）僅略過該列並保留其餘正常列。
    #[test]
    fn synthetic_permanent_db_error_is_cached_and_bad_row_is_skipped() {
        // 1) 永久錯誤（no such table）應寫入快取。
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("conversation_summaries.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch("CREATE TABLE other (x TEXT);").unwrap();
        drop(conn);
        let cache = Cache::default();
        assert!(cache.db_children(dir.path(), PARENT_ID).is_empty());
        assert!(
            cache.db.lock().unwrap().by_parent.contains_key(PARENT_ID),
            "永久错误（no such table）应写入缓存，避免每次重新开档"
        );

        // 2) 單列轉型失敗（conversation_id 為 NULL）只略過該列，不作廢整批且正常快取。
        let dir2 = tempfile::tempdir().unwrap();
        let db2 = dir2.path().join("conversation_summaries.db");
        let conn2 = Connection::open(&db2).unwrap();
        conn2
            .execute_batch(&format!(
                "CREATE TABLE conversation_summaries (conversation_id TEXT, status TEXT, parent_conversation_id TEXT);
                 INSERT INTO conversation_summaries VALUES (NULL, 'CASCADE_RUN_STATUS_RUNNING', '{PARENT_ID}');
                 INSERT INTO conversation_summaries VALUES ('{CHILD_ID}', 'CASCADE_RUN_STATUS_RUNNING', '{PARENT_ID}');"
            ))
            .unwrap();
        drop(conn2);
        let cache2 = Cache::default();
        let states = cache2.db_children(dir2.path(), PARENT_ID);
        assert!(
            states.get(CHILD_ID).is_some_and(|s| s.running),
            "单列转型失败不应作废整批：{states:?}"
        );
        assert!(cache2.db.lock().unwrap().by_parent.contains_key(PARENT_ID));
    }

    /// 合成的閒置父對話（statusLine 回報 idle）。
    struct IdleParent;
    impl Probe for IdleParent {
        fn pid(&self) -> u32 {
            1
        }
        fn created_at(&self) -> u64 {
            100
        }
        fn bound(&self) -> Option<String> {
            Some(PARENT_ID.into())
        }
        fn registered(&mut self) {}
        fn statusline(&self) -> Option<Value> {
            Some(json!({
                "product": "antigravity",
                "at": 200,
                "conversation_id": PARENT_ID,
                "agent_state": "idle"
            }))
        }
        fn startup_prompt(&mut self) -> Option<crate::startup::Prompt> {
            None
        }
        fn program_state(&mut self) -> Option<String> {
            None
        }
        fn paused(&mut self, _: &str) -> Option<transcript::Paused> {
            None
        }
    }
}
