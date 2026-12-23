//! 原生 CLI 的對話歷史：列出各 CLI 的紀錄（Claude Code 的逐字稿、Codex 的 rollout…）的摘要，供使用者在
//! Tap-Code 中找回或恢復。要列哪些檔、檔首怎麼讀照各 CLI 的紀錄外掛（[`Harness::history_files`]、
//! [`Harness::head`]）。每個檔案只讀檔首與檔尾各 256 KiB，並依（路徑、長度、修改時間）快取在記憶體。

use crate::{
    harness::{Harness, Head},
    native::{modified_ms, Native},
    storage::Store,
    transcript::{keep_head, parse_timestamp, Event},
};
use anyhow::{bail, Result};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

pub(crate) const HEAD: u64 = 256 * 1024;
const TAIL: u64 = 256 * 1024;
const PROMPT: usize = 200;
const TITLE: usize = 200;
const PROJECT_LIMIT: usize = 200;
const ALL_LIMIT: usize = 300;

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub agent_session_id: String,
    pub cwd: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_at: Option<u64>,
    pub updated_at: u64,
    pub size: u64,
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
}

#[derive(Debug, Serialize)]
pub struct History {
    pub items: Vec<Item>,
    pub truncated: bool,
}

/// 附上來源 CLI（`claude` 或 `codex`）的歷史項目；`/history` 回傳的形狀。
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct AgentItem {
    pub agent: &'static str,
    #[serde(flatten)]
    pub item: Item,
}

#[derive(Debug, Serialize)]
pub struct AgentHistory {
    pub items: Vec<AgentItem>,
    pub truncated: bool,
}

#[derive(Clone, Default)]
struct Tail {
    title: Option<String>,
    updated_at: Option<u64>,
}

#[derive(Clone)]
struct Entry {
    len: u64,
    modified: u64,
    head: Head,
    tail: Tail,
}

#[derive(Default)]
pub struct Cache(Mutex<HashMap<PathBuf, Entry>>);

impl Cache {
    fn summary(&self, path: &Path, len: u64, modified: u64, harness: &dyn Harness) -> (Head, Tail) {
        let previous = self.0.lock().unwrap().get(path).cloned();
        if let Some(entry) = previous
            .as_ref()
            .filter(|entry| entry.head.settled && entry.len == len && entry.modified == modified)
        {
            return (entry.head.clone(), entry.tail.clone());
        }
        let head = match previous {
            Some(entry) if entry.head.settled && len >= entry.len => entry.head,
            _ => harness.head(path, len),
        };
        // 不會列出的紀錄（子代理、沒有提示詞）不必讀檔尾。
        let tail = if head.hidden || head.cwd.is_none() || head.prompt.is_none() {
            Tail::default()
        } else {
            read_tail(path, len, harness.titled())
        };
        let mut entries = self.0.lock().unwrap();
        if entries.len() >= 4096 {
            entries.clear();
        }
        entries.insert(
            path.to_path_buf(),
            Entry {
                len,
                modified,
                head: head.clone(),
                tail: tail.clone(),
            },
        );
        (head, tail)
    }
}

/// 依 CLI 列出歷史：`agent` 是 CLI 的 ID（`claude`、`codex`）；省略時合併所有讀得到紀錄的 CLI，依更新時間
/// 排序。專案不存在時傳回 `None`；讀不到這種 CLI 的紀錄時是錯誤。
pub fn list_agents(
    native: &Native,
    store: &Store,
    project_id: Option<&str>,
    agent: Option<&str>,
) -> Result<Option<AgentHistory>> {
    let harnesses: Vec<&dyn Harness> = match agent {
        Some(agent) => match native.harness(agent) {
            Some(harness) => vec![harness],
            None => bail!("不支持此 CLI"),
        },
        None => native.harnesses.all().collect(),
    };
    let mut items = Vec::new();
    let mut truncated = false;
    for harness in harnesses {
        let Some(history) = list_of(native, harness, store, project_id)? else {
            return Ok(None);
        };
        truncated |= history.truncated;
        let agent = harness.id();
        items.extend(
            history
                .items
                .into_iter()
                .map(|item| AgentItem { agent, item }),
        );
    }
    items.sort_by(|a, b| b.item.updated_at.cmp(&a.item.updated_at));
    Ok(Some(AgentHistory { items, truncated }))
}

/// 列出一種 CLI 的原生對話（`agent` 是 CLI 的 ID）；讀不到這種 CLI 的紀錄時是錯誤，專案不存在時傳回 `None`。
pub fn list(
    native: &Native,
    store: &Store,
    agent: &str,
    project_id: Option<&str>,
) -> Result<Option<History>> {
    let Some(harness) = native.harness(agent) else {
        bail!("不支持此 CLI");
    };
    list_of(native, harness, store, project_id)
}

/// 列出一種 CLI 的原生對話：最新的 300 個；指定專案時只取工作目錄在專案（與它的 worktree）裡的，最多 200 個。
/// 不是你自己開的（子代理、自動審查）與沒有提示詞的不列出。專案不存在時傳回 `None`。
fn list_of(
    native: &Native,
    harness: &dyn Harness,
    store: &Store,
    project_id: Option<&str>,
) -> Result<Option<History>> {
    let projects = store.projects()?;
    let (scope, limit) = match project_id {
        Some(id) => match projects.iter().find(|project| project.id == id) {
            Some(project) => (Some(project.path.as_str()), PROJECT_LIMIT),
            None => return Ok(None),
        },
        None => (None, ALL_LIMIT),
    };
    let mut files = harness
        .history_files(scope)
        .into_iter()
        .filter_map(|(path, id)| {
            let metadata = fs::metadata(&path)
                .ok()
                .filter(|metadata| metadata.is_file())?;
            let modified = modified_ms(&metadata).unwrap_or(0);
            Some((path, id, metadata.len(), modified))
        })
        .collect::<Vec<_>>();
    files.sort_by(|a, b| b.3.cmp(&a.3));
    let bound = bindings(store, harness.id())?;
    let mut items = Vec::new();
    let mut truncated = false;
    for (index, (path, id, len, modified)) in files.iter().enumerate() {
        let (head, tail) = native.history.summary(path, *len, *modified, harness);
        let (false, Some(cwd), Some(prompt)) = (head.hidden, head.cwd, head.prompt) else {
            continue;
        };
        if scope.is_some_and(|scope| !crate::worktree::within(scope, &cwd)) {
            continue;
        }
        let binding = bound.get(id);
        items.push(Item {
            project_id: crate::worktree::owner(&projects, &cwd).map(|project| project.id.clone()),
            tap_session_id: binding.map(|b| b.tap_session_id.clone()),
            team_id: binding.and_then(|b| b.team_id.clone()),
            team_name: binding.and_then(|b| b.team_name.clone()),
            member_name: binding.and_then(|b| b.member_name.clone()),
            agent_session_id: id.clone(),
            cwd,
            title: tail.title,
            prompt: Some(prompt),
            created_at: head.created_at,
            updated_at: tail.updated_at.unwrap_or(*modified),
            size: *len,
        });
        if items.len() >= limit {
            truncated = index + 1 < files.len();
            break;
        }
    }
    items.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    Ok(Some(History { items, truncated }))
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Binding {
    pub created_at: u64,
    pub tap_session_id: String,
    pub team_id: Option<String>,
    pub team_name: Option<String>,
    pub member_name: Option<String>,
    team_created_at: Option<u64>,
}

/// 同一原生對話可能被多個 Tap-Code 會話恢復過，取該 CLI 最近建立的一個，並附上所屬未歸檔團隊資訊。
/// 遇到舊資料欄位型別不符時記錄警告並按預設值處理（或略過無有效對話 ID 的紀錄），不中斷歷史與搜尋請求。
pub(crate) fn bindings(store: &Store, agent: &str) -> Result<HashMap<String, Binding>> {
    let mut bound = HashMap::<String, Binding>::new();
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare(
        "SELECT id,
                CASE WHEN json_type(data, '$.agentSessionId') = 'text' THEN json_extract(data, '$.agentSessionId') END,
                CASE
                    WHEN json_type(data, '$.createdAt') IN ('integer', 'real') THEN CAST(json_extract(data, '$.createdAt') AS INTEGER)
                    ELSE 0
                END,
                CASE WHEN json_type(data, '$.teamId') = 'text' THEN json_extract(data, '$.teamId') END,
                CASE WHEN json_type(data, '$.teamName') = 'text' THEN json_extract(data, '$.teamName') END,
                CASE WHEN json_type(data, '$.memberName') = 'text' THEN json_extract(data, '$.memberName') END,
                (
                    (json_type(data, '$.agentSessionId') IS NOT NULL AND json_type(data, '$.agentSessionId') != 'text')
                    OR (json_type(data, '$.createdAt') IS NOT NULL AND json_type(data, '$.createdAt') != 'integer')
                    OR (json_type(data, '$.teamId') IS NOT NULL AND json_type(data, '$.teamId') != 'text')
                    OR (json_type(data, '$.teamName') IS NOT NULL AND json_type(data, '$.teamName') != 'text')
                    OR (json_type(data, '$.memberName') IS NOT NULL AND json_type(data, '$.memberName') != 'text')
                ) AS malformed
         FROM sessions
         WHERE json_valid(data) = 1
           AND json_type(data, '$.agent') = 'text'
           AND json_extract(data, '$.agent') = ?1
           AND json_type(data, '$.agentSessionId') IS NOT NULL",
    )?;
    for row in stmt.query_map([agent], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, i64>(2)?.max(0) as u64,
            row.get::<_, Option<String>>(3)?,
            row.get::<_, Option<String>>(4)?,
            row.get::<_, Option<String>>(5)?,
            row.get::<_, bool>(6)?,
        ))
    })? {
        let (id, agent_session_id, created_at, team_id, team_name, member_name, malformed) =
            match row {
                Ok(parsed) => parsed,
                Err(error) => {
                    crate::log_warn!("读取会话历史绑定记录失败，已略过该笔记录：{error:#}");
                    continue;
                }
            };
        if malformed {
            crate::log_warn!("会话 {id} 的历史绑定字段类型异常，已按默认值处理");
        }
        let Some(agent_session_id) = agent_session_id.filter(|value| !value.is_empty()) else {
            continue;
        };
        let entry = bound.entry(agent_session_id).or_default();
        if entry.tap_session_id.is_empty() || created_at > entry.created_at {
            entry.created_at = created_at;
            entry.tap_session_id = id;
        }
        if team_id.is_some() && entry.team_created_at.is_none_or(|at| created_at >= at) {
            entry.team_created_at = Some(created_at);
            entry.team_id = team_id;
            entry.team_name = team_name;
            entry.member_name = member_name;
        }
    }
    Ok(bound)
}

pub(crate) fn first_prompt(events: &[Event]) -> Option<String> {
    events.iter().find_map(|event| match event {
        Event::User { text, .. } if !text.trim().is_empty() => Some(keep_head(text.trim(), PROMPT)),
        _ => None,
    })
}

/// 檔尾：最後的標題（`titles`：紀錄裡寫著標題的 CLI，例如 Claude Code）與最後一個時間；由後往前，只解析可能相關的行。
fn read_tail(path: &Path, len: u64, titles: bool) -> Tail {
    let mut tail = Tail::default();
    let start = len.saturating_sub(TAIL);
    let mut buffer = Vec::new();
    let read = File::open(path).and_then(|mut file| {
        file.seek(SeekFrom::Start(start))?;
        file.take(len - start).read_to_end(&mut buffer)
    });
    if read.is_err() {
        return tail;
    }
    let mut body = &buffer[..];
    if start > 0 {
        // 視窗起點落在某行中間，捨棄這段殘行。
        match body.iter().position(|&byte| byte == b'\n') {
            Some(index) => body = &body[index + 1..],
            None => return tail,
        }
    }
    // 只看以換行結尾的完整行。
    let Some(end) = body.iter().rposition(|&byte| byte == b'\n') else {
        return tail;
    };
    for line in body[..end].split(|&byte| byte == b'\n').rev() {
        if titles
            && tail.title.is_none()
            && (contains(line, b"\"ai-title\"") || contains(line, b"\"summary\""))
        {
            if let Ok(value) = serde_json::from_slice::<Value>(line) {
                let title = match value["type"].as_str() {
                    Some("ai-title") => value["aiTitle"].as_str(),
                    Some("summary") => value["summary"].as_str(),
                    _ => None,
                };
                tail.title = title
                    .map(str::trim)
                    .filter(|title| !title.is_empty())
                    .map(|title| keep_head(title, TITLE));
            }
        }
        if tail.updated_at.is_none() && contains(line, b"\"timestamp\"") {
            if let Ok(value) = serde_json::from_slice::<Value>(line) {
                tail.updated_at = value["timestamp"].as_str().and_then(parse_timestamp);
            }
        }
        if (!titles || tail.title.is_some()) && tail.updated_at.is_some() {
            break;
        }
    }
    tail
}

pub(crate) fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}
