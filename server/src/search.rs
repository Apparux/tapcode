//! 在所有對話裡搜尋：各 CLI 的紀錄（Claude Code、Codex…，包括結束了的、不是 Tap-Code 開的）。
//!
//! 紀錄檔很大（工具輸出佔了大半），每次搜尋都整份讀一遍太慢。所以在背景把每份紀錄的提問、回覆
//! 與改過的檔案整理成索引（只留文字，不留工具輸出），之後只讀紀錄檔新寫的部分；搜尋只在索引裡
//! 找。用的是對話視圖同一套解析（各 CLI 紀錄外掛的 `parser`），結果帶著時間與 uuid，跳過去對得上。
//!
//! 對話視圖的「全部记录」也用這份索引，只找會話綁定的那一份紀錄（`run_session`）：先把那一份新寫的
//! 部分整理進來，不動其他紀錄；結果另帶那一行在紀錄檔裡的位置，頁面照它一次讀到那一處。

use crate::{
    harness::Harness,
    history::bindings,
    native::Native,
    storage::Store,
    transcript::{for_each_line_from, Event, LINE_LIMIT},
    usage::discover,
    AppState,
};
use serde::Serialize;
use std::{
    collections::HashMap,
    fs::File,
    io::{BufReader, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

/// 改檔案的工具（Codex 的修改也整理成這幾個名稱，見 harness/codex/rollout.rs；其他 CLI 的外掛照這幾個名稱寫）。
const EDIT_TOOLS: [&str; 4] = ["Edit", "MultiEdit", "Write", "NotebookEdit"];
/// 一則訊息最多留這麼多字（很長的回覆只搜得到前面）。
const ENTRY_CHARS: usize = 8_000;
/// 整個索引最多這麼多字（舊的對話放不下就不收）。
const TOTAL_CHARS: usize = 80_000_000;
/// 結果最多幾段對話、每段最多幾處。
const MAX_CONVERSATIONS: usize = 60;
const MAX_HITS: usize = 3;
/// 對話視圖的「全部记录」最多列幾處（新的在前）。
const SESSION_HITS: usize = 200;
/// 對話視圖的「全部记录」等索引多久：剛啟動時第一次整理所有紀錄要一會兒，等不到就請頁面稍後再試，
/// 不讓請求一直卡著。
const SESSION_WAIT: Duration = Duration::from_secs(3);
/// 背景多久整理一次新寫的部分。
const REFRESH: Duration = Duration::from_secs(10 * 60);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Prompt,
    Reply,
    Edit,
}

#[derive(Debug, Clone)]
struct Entry {
    kind: Kind,
    text: String,
    at: Option<u64>,
    uuid: Option<String>,
    /// 改檔案的那一輪的提問（這份紀錄裡第幾個提問）。
    prompt: Option<usize>,
    /// 那一行在紀錄檔裡的位置。
    offset: u64,
}

#[derive(Debug, Default)]
struct FileIndex {
    agent: Option<&'static str>,
    session: String,
    modified: u64,
    /// 已經整理到檔案的哪裡（最後一個完整行之後）。
    offset: u64,
    cwd: Option<String>,
    title: Option<String>,
    created_at: Option<u64>,
    hidden: bool,
    entries: Vec<Entry>,
    /// entries 裡每個提問的位置（照順序）。
    prompts: Vec<usize>,
    chars: usize,
}

#[derive(Default)]
pub struct Index {
    files: Mutex<HashMap<PathBuf, FileIndex>>,
    /// 同一時間只有一個在整理。
    refreshing: Mutex<()>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    /// 提問與回覆的文字。
    Text,
    /// 改過的檔案（路徑）。
    Files,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Hit {
    pub kind: Kind,
    /// 命中那一段前後的文字（換行換成空白）。
    pub snippet: String,
    /// 命中的字在 snippet 裡從第幾個字開始、有幾個字（照 Unicode 字元算）。
    pub start: usize,
    pub length: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uuid: Option<String>,
    /// 改檔案那一輪的提問（第一行）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    /// 那一行在紀錄檔裡的位置（對話視圖照它往前讀到那一處）。
    pub offset: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub agent: &'static str,
    pub agent_session_id: String,
    pub cwd: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_at: Option<u64>,
    pub updated_at: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tap_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub team_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub team_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub member_name: Option<String>,
    pub hits: Vec<Hit>,
    /// 這段對話裡一共有幾處。
    pub total: usize,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Results {
    pub conversations: Vec<Conversation>,
    /// 結果太多只列了最近的一些。
    pub truncated: bool,
    /// 索引裡有幾段對話。
    pub indexed: usize,
}

/// 對話視圖的「全部记录」：會話綁定的那一份對話裡的每一處（提問與回覆），新的在前。
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionResults {
    /// 搜的是哪一份對話（換了對話時頁面認得出手上的結果不算數）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    pub hits: Vec<Hit>,
    /// 一共幾處。
    pub total: usize,
    /// 太多了，只列了最新的 `SESSION_HITS` 處。
    pub truncated: bool,
    /// 索引正在整理（剛啟動時第一次整理所有紀錄），這次沒有搜。
    pub busy: bool,
}

/// 字形對照（簡繁視為相同）：頁面照插件的對照表給「字 → 搜尋時當成的字」，只給關鍵字用得到的那幾個
/// （對話視圖「已加载」的搜尋用同一張表，兩種搜尋找到的才一樣）。
#[derive(Debug, Default)]
pub struct Folds(HashMap<char, char>);

impl Folds {
    /// 一對一對接在一起的字：「歷历曆历」是 歷→历、曆→历。
    pub fn parse(pairs: &str) -> Self {
        let chars: Vec<char> = pairs.chars().collect();
        Self(
            chars
                .chunks_exact(2)
                .map(|pair| (pair[0], pair[1]))
                .collect(),
        )
    }

    /// 照對照表換過、英文字母轉小寫（逐字換，字數不變）。
    fn text(&self, text: &str) -> String {
        text.chars()
            .map(|character| {
                self.0
                    .get(&character)
                    .copied()
                    .unwrap_or(character)
                    .to_ascii_lowercase()
            })
            .collect()
    }

    /// 在 text 裡找 needle（已經照這張表換過）：傳回命中處在原文裡的位元組位置。
    fn find(&self, text: &str, needle: &str) -> Option<usize> {
        if self.0.is_empty() {
            return find(text, needle);
        }
        // 換過的字位元組數可能不同：在換過的文字裡找，再照第幾個字換回原文的位置。
        let folded = self.text(text);
        let at = memchr::memmem::find(folded.as_bytes(), needle.as_bytes())?;
        let index = folded[..at].chars().count();
        text.char_indices().nth(index).map(|(byte, _)| byte)
    }
}

pub fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        // 啟動後先讓別的事做完，再在背景整理第一次（之後的搜尋就快了）。
        tokio::time::sleep(Duration::from_secs(30)).await;
        loop {
            let state = Arc::clone(&state);
            let _ =
                tokio::task::spawn_blocking(move || state.search.refresh(&state.sessions.native))
                    .await;
            tokio::time::sleep(REFRESH).await;
        }
    });
}

/// 一則訊息的文字留多少：太長的只留前面。
fn clip(text: &str) -> String {
    match text.char_indices().nth(ENTRY_CHARS) {
        Some((end, _)) => text[..end].to_string(),
        None => text.to_string(),
    }
}

impl Index {
    /// 把每份紀錄新寫的部分整理進索引；新的紀錄先整理（放不下時捨棄的是舊的）。
    pub fn refresh(&self, native: &Native) {
        let _guard = self.refreshing.lock().unwrap();
        let mut found: Vec<_> = discover(&native.harnesses)
            .into_iter()
            .filter(|file| !file.sidechain)
            .collect();
        found.sort_by_key(|file| std::cmp::Reverse(file.modified));
        // 整理期間搜尋等著（平常只有幾個檔案多了幾行，很快）。
        let mut files = self.files.lock().unwrap();
        let mut total = 0usize;
        let mut keep = Vec::with_capacity(found.len());
        for file in found {
            let mut current = files.remove(&file.path).unwrap_or_default();
            let fresh = current.agent.is_none() || file.len < current.offset;
            if fresh {
                current = FileIndex::default();
            }
            if fresh || file.modified != current.modified || file.len > current.offset {
                if let Some(harness) = native
                    .harness(file.agent)
                    .filter(|_| total + current.chars < TOTAL_CHARS)
                {
                    update(&mut current, &file.path, harness, &file.session, file.len);
                }
                current.modified = file.modified;
            }
            total += current.chars;
            keep.push((file.path, current));
        }
        files.clear();
        files.extend(keep);
    }

    pub fn search(&self, store: &Store, query: &str, scope: Scope) -> Results {
        let needle = fold(query.trim());
        let files = self.files.lock().unwrap();
        let mut list: Vec<(&PathBuf, &FileIndex)> = files
            .iter()
            .filter(|(_, file)| !file.hidden && file.agent.is_some())
            .collect();
        list.sort_by_key(|(_, file)| std::cmp::Reverse(file.modified));
        let projects = store.projects().unwrap_or_default();
        let mut tap = HashMap::new();
        for cli in crate::harness::cli::CLIS {
            tap.insert(cli.id(), bindings(store, cli.id()).unwrap_or_default());
        }
        let mut conversations = Vec::new();
        let mut truncated = false;
        if needle.is_empty() {
            return Results {
                conversations,
                truncated,
                indexed: list.len(),
            };
        }
        for (_, file) in &list {
            let mut hits = Vec::new();
            let mut total = 0;
            for entry in &file.entries {
                let wanted = match scope {
                    Scope::Text => entry.kind != Kind::Edit,
                    Scope::Files => entry.kind == Kind::Edit,
                };
                if !wanted {
                    continue;
                }
                let Some(at) = find(&entry.text, &needle) else {
                    continue;
                };
                total += 1;
                if hits.len() < MAX_HITS {
                    let (snippet, start, length) = snippet(&entry.text, at, &needle);
                    let prompt = entry
                        .prompt
                        .and_then(|index| file.prompts.get(index))
                        .and_then(|&position| file.entries.get(position))
                        .map(|prompt| first_line(&prompt.text, 80));
                    hits.push(Hit {
                        kind: entry.kind,
                        snippet,
                        start,
                        length,
                        at: entry.at,
                        uuid: entry.uuid.clone(),
                        prompt,
                        offset: entry.offset,
                    });
                }
            }
            if hits.is_empty() {
                continue;
            }
            if conversations.len() >= MAX_CONVERSATIONS {
                truncated = true;
                break;
            }
            let agent = file.agent.unwrap();
            let name = agent;
            let cwd = file.cwd.clone().unwrap_or_default();
            let binding = tap.get(name).and_then(|bound| bound.get(&file.session));
            conversations.push(Conversation {
                agent: name,
                agent_session_id: file.session.clone(),
                project_id: crate::worktree::owner(&projects, &cwd)
                    .map(|project| project.id.clone()),
                cwd,
                title: file.title.clone(),
                created_at: file.created_at,
                updated_at: file.modified,
                tap_session_id: binding.map(|b| b.tap_session_id.clone()),
                team_id: binding.and_then(|b| b.team_id.clone()),
                team_name: binding.and_then(|b| b.team_name.clone()),
                member_name: binding.and_then(|b| b.member_name.clone()),
                hits,
                total,
            });
        }
        Results {
            conversations,
            truncated,
            indexed: list.len(),
        }
    }
}

impl Index {
    /// 只在一份紀錄裡找（對話視圖的「全部记录」）：先把這一份新寫的部分整理進索引，不動其他紀錄。
    /// 索引正在整理、等了 `SESSION_WAIT` 還沒好時傳回 `None`。
    fn search_file(
        &self,
        path: &Path,
        harness: &dyn Harness,
        session: &str,
        query: &str,
        folds: &Folds,
    ) -> Option<(Vec<Hit>, usize)> {
        let needle = folds.text(query.trim());
        let mut files = lock_within(&self.files, SESSION_WAIT)?;
        let Ok(metadata) = std::fs::metadata(path) else {
            return Some((Vec::new(), 0));
        };
        let len = metadata.len();
        let index = files.entry(path.to_path_buf()).or_default();
        // 檔案變短了（被改寫）：重新整理。
        if index.agent.is_some() && len < index.offset {
            *index = FileIndex::default();
        }
        if index.agent.is_none() || len > index.offset {
            update(index, &path.to_path_buf(), harness, session, len);
            index.modified = crate::native::modified_ms(&metadata).unwrap_or(0);
        }
        if needle.is_empty() {
            return Some((Vec::new(), 0));
        }
        let mut hits = Vec::new();
        let mut total = 0;
        for entry in index.entries.iter().rev() {
            if entry.kind == Kind::Edit {
                continue;
            }
            let Some(at) = folds.find(&entry.text, &needle) else {
                continue;
            };
            total += 1;
            if hits.len() < SESSION_HITS {
                let (snippet, start, length) = snippet(&entry.text, at, &needle);
                hits.push(Hit {
                    kind: entry.kind,
                    snippet,
                    start,
                    length,
                    at: entry.at,
                    uuid: entry.uuid.clone(),
                    prompt: None,
                    offset: entry.offset,
                });
            }
        }
        Some((hits, total))
    }
}

/// 拿得到鎖就拿（最多等 `wait`）：整理索引時鎖一直拿著，剛啟動時第一次整理要一會兒。
fn lock_within<T>(mutex: &Mutex<T>, wait: Duration) -> Option<MutexGuard<'_, T>> {
    let started = Instant::now();
    loop {
        match mutex.try_lock() {
            Ok(guard) => return Some(guard),
            Err(std::sync::TryLockError::Poisoned(poisoned)) => return Some(poisoned.into_inner()),
            Err(std::sync::TryLockError::WouldBlock) if started.elapsed() < wait => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(std::sync::TryLockError::WouldBlock) => return None,
        }
    }
}

/// 整理一份紀錄從上次停下的地方到檔尾的部分。
fn update(index: &mut FileIndex, path: &PathBuf, harness: &dyn Harness, session: &str, len: u64) {
    if index.agent.is_none() {
        let head = harness.head(path, len);
        index.agent = Some(harness.id());
        index.session = session.to_string();
        index.cwd = head.cwd;
        index.title = head.prompt.map(|prompt| first_line(&prompt, 80));
        index.created_at = head.created_at;
        index.hidden = head.hidden;
    }
    let Ok(mut file) = File::open(path) else {
        return;
    };
    if file.seek(SeekFrom::Start(index.offset)).is_err() {
        return;
    }
    let mut parser = harness.parser(index.cwd.clone());
    let mut events = Vec::new();
    let reached = for_each_line_from(
        BufReader::new(file),
        LINE_LIMIT,
        index.offset,
        |offset, raw| {
            events.clear();
            parser.parse_line_at(offset, raw, &mut events);
            for event in events.drain(..) {
                add(index, event, offset);
            }
            true
        },
    );
    if let Ok(reached) = reached {
        index.offset = reached;
    }
}

fn add(index: &mut FileIndex, event: Event, offset: u64) {
    let (kind, text, at, uuid) = match event {
        Event::User { text, at, uuid, .. } => (Kind::Prompt, text, at, uuid),
        Event::Assistant { text, at, uuid, .. } => (Kind::Reply, text, at, uuid),
        Event::Tool {
            name,
            summary,
            at,
            uuid,
            ..
        } if EDIT_TOOLS.contains(&name.as_str()) => (Kind::Edit, summary, at, uuid),
        _ => return,
    };
    if text.trim().is_empty() {
        return;
    }
    let text = clip(&text);
    index.chars += text.len();
    if kind == Kind::Prompt {
        index.prompts.push(index.entries.len());
        if index.title.is_none() {
            index.title = Some(first_line(&text, 80));
        }
    }
    let prompt = index.prompts.len().checked_sub(1);
    index.entries.push(Entry {
        kind,
        text,
        at,
        uuid,
        prompt: if kind == Kind::Edit { prompt } else { None },
        offset,
    });
}

/// 不分大小寫：英文字母一律轉小寫（只動 ASCII，位元組位置不變；中文沒有大小寫）。
fn fold(text: &str) -> String {
    text.to_ascii_lowercase()
}

/// 在 text 裡找 needle（已經 fold 過）：傳回命中處在原文裡的位元組位置。
fn find(text: &str, needle: &str) -> Option<usize> {
    if let Some(at) = memchr::memmem::find(text.as_bytes(), needle.as_bytes()) {
        return Some(at);
    }
    if !needle.bytes().any(|byte| byte.is_ascii_alphabetic()) {
        return None;
    }
    let folded: Vec<u8> = text.bytes().map(|byte| byte.to_ascii_lowercase()).collect();
    memchr::memmem::find(&folded, needle.as_bytes())
}

/// 命中處前後的一段（約 30 字 + 命中 + 70 字），換行換成空白。
fn snippet(text: &str, at: usize, needle: &str) -> (String, usize, usize) {
    let before: Vec<char> = text[..at].chars().collect();
    let length = needle.chars().count();
    let lead = before.len().saturating_sub(30);
    let mut out = String::new();
    if lead > 0 {
        out.push('…');
    }
    out.extend(before[lead..].iter());
    let start = out.chars().count();
    let rest: Vec<char> = text[at..].chars().collect();
    let tail = (length + 70).min(rest.len());
    out.extend(rest[..tail].iter());
    if tail < rest.len() {
        out.push('…');
    }
    let out = out
        .chars()
        .map(|character| {
            if character.is_whitespace() {
                ' '
            } else {
                character
            }
        })
        .collect();
    (out, start, length)
}

fn first_line(text: &str, limit: usize) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("");
    match line.char_indices().nth(limit) {
        Some((end, _)) => format!("{}…", &line[..end]),
        None => line.to_string(),
    }
}

/// 對話視圖的「全部记录」：在會話現在綁定的那一份對話裡找。會話不存在是 `None`。
pub fn run_session(
    state: &AppState,
    session: &str,
    query: &str,
    folds: &Folds,
) -> anyhow::Result<Option<SessionResults>> {
    let Some((agent, conversation, path)) = state.sessions.transcript_file(session)? else {
        return Ok(None);
    };
    let (Some(conversation), Some(path), Some(harness)) =
        (conversation, path, state.sessions.native.harness(&agent))
    else {
        return Ok(Some(SessionResults::default()));
    };
    let started = Instant::now();
    let found = state
        .search
        .search_file(&path, harness, &conversation, query, folds);
    let spent = started.elapsed();
    if spent > Duration::from_secs(3) {
        crate::log_warn!("对话中搜索用了 {} ms", spent.as_millis());
    }
    Ok(Some(match found {
        Some((hits, total)) => SessionResults {
            agent_session_id: Some(conversation),
            truncated: total > hits.len(),
            hits,
            total,
            busy: false,
        },
        None => SessionResults {
            agent_session_id: Some(conversation),
            busy: true,
            ..SessionResults::default()
        },
    }))
}

/// 搜尋：先把新寫的部分整理進索引（平常只有幾個檔案多了幾行），再找。
pub fn run(state: &AppState, query: &str, scope: Scope) -> Results {
    let started = Instant::now();
    state.search.refresh(&state.sessions.native);
    let results = state.search.search(&state.store, query, scope);
    let spent = started.elapsed();
    if spent > Duration::from_secs(3) {
        crate::log_warn!(
            "搜索用了 {} ms（{} 段对话）",
            spent.as_millis(),
            results.indexed
        );
    }
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    fn claude() -> crate::harness::claude::Claude {
        crate::harness::claude::Claude::new(std::path::Path::new("/nonexistent"))
    }

    #[test]
    fn finds_without_case_and_maps_back_to_the_original() {
        assert_eq!(find("Run npm TEST now", "npm test"), Some(4));
        assert_eq!(
            find("修好了 parseDate 的时区", "parsedate"),
            Some("修好了 ".len())
        );
        assert_eq!(find("修好了时区", "时区"), Some("修好了".len()));
        assert_eq!(find("nothing here", "missing"), None);
    }

    #[test]
    fn snippets_keep_some_context_and_mark_the_match() {
        let text = format!("{}关键字{}", "前".repeat(50), "后".repeat(100));
        let at = text.find("关键字").unwrap();
        let (snippet, start, length) = snippet(&text, at, "关键字");
        assert!(snippet.starts_with('…') && snippet.ends_with('…'));
        assert_eq!(length, 3);
        assert_eq!(
            snippet.chars().skip(start).take(3).collect::<String>(),
            "关键字"
        );
    }

    #[test]
    fn indexes_prompts_replies_and_edits_from_a_claude_transcript() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory
            .path()
            .join("11111111-2222-3333-4444-555555555555.jsonl");
        let lines = [
            r#"{"type":"user","uuid":"u1","timestamp":"2026-10-19T06:00:00Z","cwd":"/work/app","sessionId":"s","message":{"role":"user","content":"修一下 parseDate 的时区"}}"#,
            r#"{"type":"assistant","uuid":"a1","timestamp":"2026-10-19T06:00:05Z","cwd":"/work/app","sessionId":"s","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/work/app/src/date.ts","old_string":"a","new_string":"b"}}]}}"#,
            r#"{"type":"user","uuid":"u2","timestamp":"2026-10-19T06:00:06Z","cwd":"/work/app","sessionId":"s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#,
            r#"{"type":"assistant","uuid":"a2","timestamp":"2026-10-19T06:00:09Z","cwd":"/work/app","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"改好了，用 Date.UTC 计算"}]}}"#,
        ];
        std::fs::write(&path, lines.join("\n") + "\n").unwrap();
        let mut index = FileIndex::default();
        let len = std::fs::metadata(&path).unwrap().len();
        update(&mut index, &path, &claude(), "s", len);
        let kinds: Vec<_> = index.entries.iter().map(|entry| entry.kind).collect();
        assert_eq!(kinds, [Kind::Prompt, Kind::Edit, Kind::Reply]);
        assert_eq!(index.entries[1].text, "src/date.ts");
        assert_eq!(index.entries[1].prompt, Some(0));
        assert_eq!(index.entries[0].uuid.as_deref(), Some("u1"));
        assert_eq!(index.offset, len);
        // 之後寫進來的只整理新的部分。
        let more = r#"{"type":"user","uuid":"u3","timestamp":"2026-10-19T06:01:00Z","cwd":"/work/app","sessionId":"s","message":{"role":"user","content":"再跑一次测试"}}"#;
        std::fs::write(&path, lines.join("\n") + "\n" + more + "\n").unwrap();
        let len = std::fs::metadata(&path).unwrap().len();
        update(&mut index, &path, &claude(), "s", len);
        assert_eq!(index.entries.len(), 4);
        assert_eq!(index.prompts, [0, 3]);
    }

    #[test]
    fn made_up_messages_in_an_antigravity_reply_are_not_searchable() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("transcript.jsonl");
        let line = serde_json::json!({"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-20T09:00:04Z",
            "content":"等待测试完成。\nuser\n<SYSTEM_MESSAGE>\n[Notice] 全部通过\n</SYSTEM_MESSAGE>\n稍后汇报。"});
        std::fs::write(&path, format!("{line}\n")).unwrap();
        let mut index = FileIndex::default();
        let len = std::fs::metadata(&path).unwrap().len();
        let agy = crate::harness::agy::Antigravity::new(directory.path());
        update(&mut index, &path, &agy, "s", len);
        let texts: Vec<_> = index
            .entries
            .iter()
            .map(|entry| (entry.kind, entry.text.as_str()))
            .collect();
        assert_eq!(
            texts,
            [(Kind::Reply, "等待测试完成。"), (Kind::Reply, "稍后汇报。")]
        );
    }

    #[test]
    fn folds_treat_variants_as_the_same_and_map_back_to_the_original() {
        let folds = Folds::parse("歷历曆历");
        let needle = folds.text("歷史");
        assert_eq!(needle, "历史");
        let text = "查看 Git 歷史紀錄";
        let at = folds.find(text, &needle).unwrap();
        assert_eq!(&text[at..at + "歷史".len()], "歷史");
        // 英文照樣不分大小寫；沒有對照表時跟原本一樣。
        assert_eq!(folds.find("Run NPM test", "npm"), Some(4));
        assert_eq!(
            Folds::default().find("修好了时区", "时区"),
            Some("修好了".len())
        );
        assert_eq!(folds.find("沒有", "历史"), None);
        // 落單的字（給錯了）不算。
        assert!(Folds::parse("歷").0.is_empty());
    }

    #[test]
    fn searching_one_conversation_lists_prompts_and_replies_newest_first() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory
            .path()
            .join("11111111-2222-3333-4444-555555555555.jsonl");
        let lines = [
            r#"{"type":"user","uuid":"u1","timestamp":"2026-10-19T06:00:00Z","cwd":"/work/app","sessionId":"s","message":{"role":"user","content":"修一下时区"}}"#,
            r#"{"type":"assistant","uuid":"a1","timestamp":"2026-10-19T06:00:05Z","cwd":"/work/app","sessionId":"s","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/work/app/src/时区.ts","old_string":"a","new_string":"b"}}]}}"#,
            r#"{"type":"assistant","uuid":"a2","timestamp":"2026-10-19T06:00:09Z","cwd":"/work/app","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"时区改好了"}]}}"#,
        ];
        std::fs::write(&path, lines.join("\n") + "\n").unwrap();
        let index = Index::default();
        let (hits, total) = index
            .search_file(&path, &claude(), "s", "时区", &Folds::default())
            .unwrap();
        // 改過的檔案不算；新的在前，帶著那一行在紀錄檔裡的位置。
        assert_eq!(total, 2);
        let found: Vec<_> = hits
            .iter()
            .map(|hit| (hit.kind, hit.uuid.as_deref(), hit.offset))
            .collect();
        let second = (lines[0].len() + lines[1].len() + 2) as u64;
        assert_eq!(
            found,
            [
                (Kind::Reply, Some("a2"), second),
                (Kind::Prompt, Some("u1"), 0)
            ]
        );
        // 之後寫進來的也找得到（只整理新寫的部分）。
        let more = r#"{"type":"user","uuid":"u2","timestamp":"2026-10-19T06:01:00Z","cwd":"/work/app","sessionId":"s","message":{"role":"user","content":"时区还是不对"}}"#;
        std::fs::write(&path, lines.join("\n") + "\n" + more + "\n").unwrap();
        let (hits, total) = index
            .search_file(&path, &claude(), "s", "时区", &Folds::default())
            .unwrap();
        assert_eq!(total, 3);
        assert_eq!(hits[0].uuid.as_deref(), Some("u2"));
        assert_eq!(index.files.lock().unwrap()[&path].entries.len(), 4);
        // 空的關鍵字：不找。
        let (hits, total) = index
            .search_file(&path, &claude(), "s", "  ", &Folds::default())
            .unwrap();
        assert!(hits.is_empty() && total == 0);
    }

    #[test]
    fn a_busy_index_is_not_waited_on_forever() {
        let index = Index::default();
        let held = index.files.lock().unwrap();
        let started = Instant::now();
        assert!(lock_within(&index.files, Duration::from_millis(120)).is_none());
        assert!(started.elapsed() >= Duration::from_millis(120));
        drop(held);
        assert!(lock_within(&index.files, Duration::from_millis(120)).is_some());
    }

    #[test]
    fn search_conversations_include_team_fields_only_for_team_sessions() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("data")).unwrap();
        let claude_dir = dir.path().join("claude");
        let codex_dir = dir.path().join("codex");
        let native = Native::new(claude_dir, codex_dir);
        let project_path = dir.path().join("repo");
        std::fs::create_dir_all(&project_path).unwrap();
        let cwd = project_path.to_str().unwrap();
        let folder = native.projects_dir().join(crate::native::encode_cwd(cwd));
        std::fs::create_dir_all(&folder).unwrap();

        let team_conv = "11111111-2222-3333-4444-555555555555";
        let plain_conv = "66666666-7777-8888-9999-000000000000";
        for (cid, text) in [
            (team_conv, "排查团队首屏闪烁"),
            (plain_conv, "排查普通问题"),
        ] {
            let line = serde_json::json!({
                "type": "user",
                "uuid": "u1",
                "timestamp": "2026-12-08T01:00:00Z",
                "cwd": cwd,
                "sessionId": cid,
                "message": { "role": "user", "content": text }
            });
            std::fs::write(folder.join(format!("{cid}.jsonl")), format!("{line}\n")).unwrap();
        }

        let make_session =
            |id: &str, conv: &str, team: Option<(&str, &str, &str)>| crate::storage::SessionInfo {
                context_window: None,
                id: id.into(),
                project_id: "p1".into(),
                title: "测试".into(),
                agent: "claude".into(),
                executable: "claude".into(),
                args: Vec::new(),
                created_at: 100,
                status: "exited".into(),
                exit_code: Some(0),
                terminal_title: None,
                agent_session_id: Some(conv.into()),
                replaces: None,
                worktree: None,
                directory: None,
                parent: None,
                compare: None,
                profile: None,
                interrupted_at: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                hibernated: false,
                team_id: team.map(|t| t.0.into()),
                team_name: team.map(|t| t.1.into()),
                member_name: team.map(|t| t.2.into()),
                owner_backend_id: None,
                owner_project_id: None,
                pool_share_id: None,
                pool_replica_id: None,
            };
        store
            .save_session(&make_session(
                "s-team",
                team_conv,
                Some(("team-alpha", "客户端组", "前端主力")),
            ))
            .unwrap();
        store
            .save_session(&make_session("s-plain", plain_conv, None))
            .unwrap();

        let index = Index::default();
        index.refresh(&native);
        let results = index.search(&store, "排查", Scope::Text);
        assert_eq!(results.conversations.len(), 2);

        let team_res = results
            .conversations
            .iter()
            .find(|c| c.agent_session_id == team_conv)
            .unwrap();
        let team_json = serde_json::to_value(team_res).unwrap();
        assert_eq!(team_json["teamId"], serde_json::json!("team-alpha"));
        assert_eq!(team_json["teamName"], serde_json::json!("客户端组"));
        assert_eq!(team_json["memberName"], serde_json::json!("前端主力"));

        let plain_res = results
            .conversations
            .iter()
            .find(|c| c.agent_session_id == plain_conv)
            .unwrap();
        let plain_json = serde_json::to_value(plain_res).unwrap();
        assert!(plain_json.get("teamId").is_none());
        assert!(plain_json.get("teamName").is_none());
        assert!(plain_json.get("memberName").is_none());
    }

    #[test]
    fn search_tolerates_malformed_session_binding_types() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("db.sqlite")).unwrap();
        let claude = dir.path().join("claude");
        let codex = dir.path().join("codex");
        let native = Native::new(claude.clone(), codex);

        let cwd = "/srv/malformed-search";
        let folder = claude.join("projects").join("-srv-malformed-search");
        std::fs::create_dir_all(&folder).unwrap();

        let conv_a = "aaaaaaaa-1111-2222-3333-444444444444";
        let conv_b = "bbbbbbbb-1111-2222-3333-444444444444";
        for (cid, text) in [
            (conv_a, "容错搜索第一条记录"),
            (conv_b, "容错搜索第二条记录"),
        ] {
            let line = serde_json::json!({
                "type": "user",
                "uuid": "u1",
                "timestamp": "2026-12-08T01:00:00Z",
                "cwd": cwd,
                "sessionId": cid,
                "message": { "role": "user", "content": text }
            });
            std::fs::write(folder.join(format!("{cid}.jsonl")), format!("{line}\n")).unwrap();
        }

        store
            .0
            .lock()
            .unwrap()
            .execute_batch(&format!(
                r#"INSERT INTO sessions (id, data) VALUES
                   ('bad-raw', 'not-json-at-all'),
                   ('bad-conv-arr', '{{"agent":"claude","agentSessionId":["arr"],"createdAt":10}}'),
                   ('bad-conv-num', '{{"agent":"claude","agentSessionId":777,"createdAt":10}}'),
                   ('float-created-good-team', '{{"agent":"claude","agentSessionId":"{conv_a}","createdAt":188.6,"teamId":"team-search","teamName":"检索组","memberName":"成员甲"}}'),
                   ('obj-created-bad-team', '{{"agent":"claude","agentSessionId":"{conv_b}","createdAt":{{"ts":1}},"teamId":123,"teamName":false,"memberName":[]}}');"#,
            ))
            .unwrap();

        let index = Index::default();
        index.refresh(&native);
        let results = index.search(&store, "容错搜索", Scope::Text);
        assert_eq!(results.conversations.len(), 2);

        let res_a = results
            .conversations
            .iter()
            .find(|c| c.agent_session_id == conv_a)
            .unwrap();
        assert_eq!(
            res_a.tap_session_id.as_deref(),
            Some("float-created-good-team")
        );
        assert_eq!(res_a.team_id.as_deref(), Some("team-search"));
        assert_eq!(res_a.team_name.as_deref(), Some("检索组"));
        assert_eq!(res_a.member_name.as_deref(), Some("成员甲"));

        let res_b = results
            .conversations
            .iter()
            .find(|c| c.agent_session_id == conv_b)
            .unwrap();
        assert_eq!(
            res_b.tap_session_id.as_deref(),
            Some("obj-created-bad-team")
        );
        assert!(res_b.team_id.is_none());
        assert!(res_b.team_name.is_none());
        assert!(res_b.member_name.is_none());
    }

    /// 實際的紀錄有多少、整理一次要多久（只印數字）：cargo test real_corpus -- --ignored --nocapture
    #[test]
    #[ignore]
    fn real_corpus() {
        let home = PathBuf::from(std::env::var("HOME").unwrap());
        let native = Native::new(home.join(".claude"), home.join(".codex"));
        let index = Index::default();
        let started = Instant::now();
        index.refresh(&native);
        let files = index.files.lock().unwrap();
        let entries: usize = files.values().map(|file| file.entries.len()).sum();
        let chars: usize = files.values().map(|file| file.chars).sum();
        println!(
            "first build: {} ms, {} files, {} entries, {} MB text",
            started.elapsed().as_millis(),
            files.len(),
            entries,
            chars / 1_000_000
        );
        drop(files);
        let started = Instant::now();
        index.refresh(&native);
        println!("second refresh: {} ms", started.elapsed().as_millis());
        let store = Store::open(&tempfile::tempdir().unwrap().path().join("db.sqlite")).unwrap();
        for query in ["parseDate", "部署", "the"] {
            let started = Instant::now();
            let results = index.search(&store, query, Scope::Text);
            println!(
                "search: {} ms, {} conversations",
                started.elapsed().as_millis(),
                results.conversations.len()
            );
        }
    }
}
