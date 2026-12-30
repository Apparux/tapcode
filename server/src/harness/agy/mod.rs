//! Antigravity CLI 的原生紀錄：JSONL 讀對話，SQLite 摘要只讀取目錄、標題與狀態。
mod auto_mode;
mod backgrounds;
mod choices;
pub mod cli;
mod fabricated;
mod images;
mod models;
pub mod parse;
pub mod profile;
pub mod prompt;
mod startup;
pub mod statusline;
mod subagents;

use super::{
    compact::{CompactCache, ScanLimits},
    About, CliDetail, CompactSummary, Harness, Head, ImageRequest, Kinds, Live, Probe, Watch,
};
use crate::{
    follow::Targets,
    native::session_uuid,
    queue::CliState,
    rewinds::Lines,
    subagents::Subagent,
    transcript::{self, LineParser, Page, Status, Window},
    usage,
};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::Value;
use std::{
    fs::File,
    io::{self, BufReader, Read},
    path::{Path, PathBuf},
};

pub struct Antigravity {
    dir: PathBuf,
    /// `<data_dir>/accounts/agy`：供讀取各獨立設定檔目錄各自重建的 `conversation_summaries.db`。
    profiles_root: Option<PathBuf>,
    images: images::Lookup,
    backgrounds: backgrounds::Lookup,
    subagents: subagents::Cache,
    compact: CompactCache,
    summaries: SummaryCache,
}
impl Antigravity {
    pub fn new(dir: &Path) -> Self {
        Self::with_profiles_root(dir, None)
    }
    pub fn with_profiles_root(dir: &Path, profiles_root: Option<&Path>) -> Self {
        Self {
            dir: dir.into(),
            profiles_root: profiles_root.map(Path::to_path_buf),
            images: images::Lookup::default(),
            backgrounds: backgrounds::Lookup::default(),
            subagents: subagents::Cache::default(),
            compact: CompactCache::default(),
            summaries: SummaryCache::default(),
        }
    }
    fn full_path(&self, id: &str) -> Option<PathBuf> {
        Some(
            self.dir
                .join("brain")
                .join(session_uuid(id)?)
                .join(".system_generated/logs/transcript_full.jsonl"),
        )
    }
    fn compact_path(&self, id: &str) -> Option<PathBuf> {
        Some(
            self.dir
                .join("brain")
                .join(session_uuid(id)?)
                .join(".system_generated/logs/transcript.jsonl"),
        )
    }
    /// 優先讀取完整無截斷的 transcript_full.jsonl；僅在該檔不存在且有精簡版時回退 transcript.jsonl。
    fn path(&self, id: &str) -> Option<PathBuf> {
        let full = self.full_path(id)?;
        if full.is_file() {
            return Some(full);
        }
        let compact = self.compact_path(id)?;
        if compact.is_file() {
            return Some(compact);
        }
        Some(full)
    }
    /// 收集所有存在的 `conversation_summaries.db`（涵蓋預設目錄與各獨立帳號設定檔目錄），
    /// 依修改時間由新到舊排序，使跨設定檔目錄新建的對話仍能查到工作目錄與標題。
    fn summary_db_paths(&self) -> Vec<PathBuf> {
        let mut found: Vec<(u64, PathBuf)> = Vec::new();
        let mut push_if_file = |path: PathBuf| {
            if let Ok(meta) = std::fs::metadata(&path) {
                if meta.is_file() {
                    let mtime = crate::native::modified_ms(&meta)
                        .max(
                            std::fs::metadata(path.with_file_name("conversation_summaries.db-wal"))
                                .ok()
                                .as_ref()
                                .and_then(crate::native::modified_ms),
                        )
                        .unwrap_or(0);
                    found.push((mtime, path));
                }
            }
        };
        push_if_file(self.dir.join("conversation_summaries.db"));
        if let Some(root) = &self.profiles_root {
            if let Ok(entries) = std::fs::read_dir(root) {
                for entry in entries.flatten() {
                    let db = entry
                        .path()
                        .join("profile/antigravity-cli/conversation_summaries.db");
                    push_if_file(db);
                }
            }
        }
        found.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        found.into_iter().map(|(_, path)| path).collect()
    }
    fn open_summary_db(path: &Path) -> Option<Connection> {
        let connection = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .ok()?;
        connection
            .busy_timeout(std::time::Duration::from_millis(50))
            .ok()?;
        Some(connection)
    }
    /// 自癒會放行佇列，不能把別的帳號留下的閒置紀錄當成本次回合的證據。
    fn confirmed_idle(&self, id: &str, account: Option<&str>) -> bool {
        let status = |path: &Path| -> Option<Option<String>> {
            match self
                .summaries
                .query(path, SummaryQuery::Status(id.into()), |db| {
                    db.query_row(
                        "SELECT status FROM conversation_summaries WHERE conversation_id=?1",
                        [id],
                        |row| row.get(0),
                    )
                    .optional()
                    .ok()
                    .map(SummaryAnswer::Status)
                })? {
                SummaryAnswer::Status(status) => Some(status),
                _ => None,
            }
        };
        if let (Some(root), Some(account)) = (&self.profiles_root, account) {
            if account.is_empty()
                || account.len() > 128
                || matches!(account, "." | "..")
                || !account
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
            {
                return false;
            }
            let path = root
                .join(account)
                .join("profile/antigravity-cli/conversation_summaries.db");
            match path.try_exists() {
                Ok(true) => {
                    return status(&path).flatten().as_deref() == Some("CASCADE_RUN_STATUS_IDLE")
                }
                Err(_) => return false,
                Ok(false) => {}
            }
        }
        let mut idle = false;
        for path in self.summary_db_paths() {
            match status(&path) {
                Some(Some(s)) if s == "CASCADE_RUN_STATUS_IDLE" => idle = true,
                Some(None) => {}
                _ => return false,
            }
        }
        idle
    }
    fn summary(&self, id: &str) -> Option<Summary> {
        for path in self.summary_db_paths() {
            let answer = self.summaries.query(&path, SummaryQuery::Summary(id.into()), |db| {
                // 查詢出錯（例如這個庫沒有這些欄位）跟沒有這筆一樣往下一個庫找，照舊不記下來。
                db.query_row(
                    "SELECT preview,workspace_uris,status,parent_conversation_id FROM conversation_summaries WHERE conversation_id=?1",
                    [id],
                    |row| {
                        Ok(Summary {
                            prompt: row.get(0)?,
                            uris: row.get(1)?,
                            status: row.get(2)?,
                            parent: row.get(3)?,
                        })
                    },
                )
                .optional()
                .ok()
                .map(SummaryAnswer::Summary)
            });
            if let Some(SummaryAnswer::Summary(Some(summary))) = answer {
                return Some(summary);
            }
        }
        None
    }
}
/// 對摘要庫問的問題（用來記下答案）。
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum SummaryQuery {
    Status(String),
    Summary(String),
    Names,
}

#[derive(Clone, Debug, PartialEq)]
enum SummaryAnswer {
    Status(Option<String>),
    Summary(Option<Summary>),
    Names(Vec<(String, String)>),
}

/// 一個摘要庫最多記幾個答案；超過就全部丟掉重記。
const SUMMARY_ANSWERS: usize = 512;
/// 庫或 WAL 在查詢前這麼久之內改過的，答案不沿用（見 [`SummaryCache`]）。
const SUMMARY_SETTLE: std::time::Duration = std::time::Duration::from_secs(1);

#[derive(Default)]
struct SummaryEntry {
    stamp: SummaryStamp,
    /// 這批答案是從什麼時候開始查的（取戳記之前的時間）。
    checked: Option<std::time::SystemTime>,
    answers: std::collections::HashMap<SummaryQuery, SummaryAnswer>,
}

impl SummaryEntry {
    /// 戳記沒變，而且查詢時庫已經靜下來：答案可以沿用。
    fn current(&self, stamp: &SummaryStamp) -> bool {
        let Some(checked) = self.checked else {
            return false;
        };
        let settled = |part: &Option<(u64, Option<std::time::SystemTime>)>| match part {
            None => true,
            Some((_, Some(modified))) => *modified + SUMMARY_SETTLE <= checked,
            Some((_, None)) => false,
        };
        self.stamp == *stamp && settled(&stamp.0) && settled(&stamp.1)
    }
}

/// 庫與 WAL 的（長度、修改時間），比照 subagents.rs 的 `db_children`。
type SummaryStamp = (
    Option<(u64, Option<std::time::SystemTime>)>,
    Option<(u64, Option<std::time::SystemTime>)>,
);

/// 摘要庫查過的答案：庫與 WAL 的長度、修改時間都沒變時沿用，不重新開庫。開庫本身就有代價：SQLite 以 root
/// 開 WAL 庫時會對 -wal、-shm 做 fchown，頁面盯著這兩個檔，每次開庫都會多一個屬性變化事件（follow.rs 已不把它
/// 當成變化）；用量統計、子代理清單與對話讀取每次都要標題與狀態，不必每次都開庫。查詢失敗（庫忙、鎖住、沒有
/// 欄位）不記，下次再試。
///
/// 修改時間的精度有限（核心以時鐘滴答記，同一個滴答裡改兩次、長度又沒變時看不出來）：庫在查詢前
/// [`SUMMARY_SETTLE`] 之內才改過的，答案不沿用，等它靜下來再記（同 git 索引處理「剛改過」的檔案的做法）。
#[derive(Default)]
struct SummaryCache {
    entries: std::sync::Mutex<std::collections::HashMap<PathBuf, SummaryEntry>>,
    /// 實際開了幾次庫（測試用）。
    opens: std::sync::atomic::AtomicUsize,
}

impl SummaryCache {
    fn stamp(path: &Path) -> SummaryStamp {
        let of = |path: PathBuf| {
            path.metadata()
                .ok()
                .map(|meta| (meta.len(), meta.modified().ok()))
        };
        (
            of(path.to_path_buf()),
            of(path.with_file_name("conversation_summaries.db-wal")),
        )
    }

    /// 照戳記取記下的答案；沒有或庫變了才開庫問（`ask` 傳回 None 表示查詢失敗，不記）。
    fn query(
        &self,
        path: &Path,
        question: SummaryQuery,
        ask: impl FnOnce(&Connection) -> Option<SummaryAnswer>,
    ) -> Option<SummaryAnswer> {
        // 先記時間、取戳記，再開庫：查詢期間庫若又變了，記下的是舊戳記，下次一定重查。
        let checked = std::time::SystemTime::now();
        let stamp = Self::stamp(path);
        if let Some(entry) = self.entries.lock().unwrap().get(path) {
            if entry.current(&stamp) {
                if let Some(answer) = entry.answers.get(&question) {
                    return Some(answer.clone());
                }
            }
        }
        // 開庫、查詢都在鎖外。
        self.opens
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let answer = ask(&Antigravity::open_summary_db(path)?)?;
        let mut entries = self.entries.lock().unwrap();
        let entry = entries.entry(path.to_path_buf()).or_default();
        if !entry.current(&stamp) {
            *entry = SummaryEntry {
                stamp,
                checked: Some(checked),
                answers: std::collections::HashMap::new(),
            };
        }
        if entry.answers.len() >= SUMMARY_ANSWERS {
            entry.answers.clear();
        }
        entry.answers.insert(question, answer.clone());
        Some(answer)
    }
}

#[derive(Clone, Debug, PartialEq)]
struct Summary {
    prompt: String,
    uris: String,
    status: String,
    parent: String,
}
impl Summary {
    fn cwd(&self) -> Option<String> {
        let uris: Vec<String> = serde_json::from_str(&self.uris).ok()?;
        uris.into_iter().find_map(|uri| {
            // URI 依標準解碼，不能把 file:// 前綴或百分號編碼當成真正的工作目錄。
            reqwest::Url::parse(&uri)
                .ok()?
                .to_file_path()
                .ok()?
                .to_str()
                .map(String::from)
        })
    }
}
impl Harness for Antigravity {
    fn question_record(
        &self,
        info: &crate::storage::SessionInfo,
        line: Option<&Value>,
    ) -> Option<PathBuf> {
        let id = line
            .filter(|v| {
                v["product"] == "antigravity"
                    && v["at"].as_u64().is_some_and(|t| t >= info.created_at)
            })
            .and_then(|v| v["conversation_id"].as_str())
            .filter(|s| !s.is_empty())
            .or(info.agent_session_id.as_deref());
        id.and_then(|s| self.path(s))
    }
    fn uses_question_record(&self) -> bool {
        true
    }
    fn read_question_record_tail(&self, path: &Path) -> Option<Value> {
        prompt::read_active_ask_question_row(path)
    }
    fn resolve_question_card(
        &self,
        record: Option<&Value>,
        card: &mut crate::approvals::ScreenPrompt,
    ) -> bool {
        prompt::resolve_from_record_row(record, card)
    }
    fn id(&self) -> &'static str {
        "agy"
    }
    fn about(&self) -> About {
        About {
            version: 21,
            checked: "1.6.4",
            abilities: &[
                "conversation",
                "thinking",
                "state",
                "backgrounds",
                "subagents",
                "usage",
                "limits",
                "images",
                "history",
                "titles",
            ],
            changes: &[
                (21, "支持 1.6.4 长题目、长选项换行与折叠提问菜单的完整显示和作答；未能识别提问选项时保持等待状态，阻止排队或插入消息误触发选择"),
                (20, "识别模型自行写入回复的系统消息与用户消息，从正文中分开并标示未经证实，不再作为回复、结论或通知"),
                (19, "识别长回复后产物待审阅的完成画面，避免误报等待回应"),
                (18, "按程序实际回报显示 Auto 审批模式"),
                (17, "识别产物待审阅时的主输入框，并核对残留的工作状态"),
                (16,"识别子代理通过消息提交的回报，及时结束等待状态"),
                (15, "支持 1.5.30 命令审批 Reason 说明、后台任务主输入框与终端画面状态校验，修正作答后长时间停在等待状态的问题"),
                (14, "支持查看子代理列表、运行状态与执行过程；等待后台子代理回报时保持会话工作中并显示等待状态"),
                (13, "强化终端审批画面结构识别、宽字符与多选校验；等待确认宽限期严守输入闸门，仅交由页面延迟提示"),
                (12, "解析工具审批与提问终端画面并支持在对话与统筹页直接作答，稳定等待状态消除切换闪烁"),
                (11, "区分过程旁白与最终结果输出；修正后台任务或计时器结束后导致正式回复被折叠进过程的问题"),
                (10, "团队成员状态同步当前会话的模型、上下文窗口大小、用量与额度"),
                (9, "团队记录保留回复全文，超长内容标记截断；会话显示规则保持不变"),
                (8, "原生状态显示空闲但仍有后台任务时保持工作中；后台结束后清除历史残留。"),
                (7, "补充 Gemini 等 Antigravity 模型内置与同步标价，逐轮与用量报表按模型估算花费；修正后台任务取消或结束后残留提示的问题。"),
                (6, "后台命令显示执行说明、命令与已运行时间；多个任务可展开查看，并按原生完成通知逐项移除。"),
                (5, "显示上传图片、原生工具结果及回复引用的图片；根据 CLI 回报显示后台命令仍在运行，结束后清除提示。"),
                (4, "优先读取完整的 transcript_full.jsonl，不再出现截断占位；规范化工具步骤与结果配对，去除重复时间戳和成功退出码噪音。"),
                (3, "显示订阅账号各模型的5小时及每周额度、已用比例与重置时间。"),
                (2, "显示会话恢复时的原生系统通知及 API 重试错误；识别首次启动的选择与初始化状态。"),
                (1, "接入 Antigravity CLI 的原生对话、思考、工具步骤、用量与会话恢复；权限确认在终端中处理。"),
            ],
        }
    }
    fn kinds(&self) -> Kinds {
        Kinds {
            read: &[
                "USER_INPUT",
                "PLANNER_RESPONSE",
                "GENERIC",
                "SYSTEM_MESSAGE",
                "ERROR_MESSAGE",
                "CHECKPOINT",
            ],
            skipped: &[],
        }
    }

    fn forget(&self) {
        crate::transcript::clear_shared_cache();
        self.images.clear();
        self.backgrounds.clear();
        self.subagents.clear();
        self.compact.clear();
    }

    fn backgrounds(&self, path: &Path) -> Vec<crate::transcript::Background> {
        self.backgrounds.get(path)
    }

    fn reconcile_backgrounds(
        &self,
        list: Vec<crate::transcript::Background>,
        statusline: Option<&Value>,
        created_at: u64,
    ) -> Vec<crate::transcript::Background> {
        let Some(value) = statusline.filter(|value| {
            value["product"] == "antigravity"
                && value["at"].as_u64().is_some_and(|at| at >= created_at)
        }) else {
            return list;
        };
        if !matches!(value["agent_state"].as_str(), Some("idle" | "reviewing"))
            || value["task_count"].as_u64().is_some_and(|count| count > 0)
        {
            return list;
        }
        // 剛啟動的背景工作可能早於下一次 statusLine，保留 3 秒寬限。
        let at = value["at"].as_u64().unwrap_or(0);
        list.into_iter()
            .filter(|task| task.started_at.saturating_add(3000) > at)
            .collect()
    }

    fn image(&self, path: &Path, request: &ImageRequest) -> Option<crate::images::Image> {
        self.images.get(path, request)
    }

    fn statusline_limits(&self, value: &Value) -> Vec<crate::transcript::Limit> {
        if value["product"] == "antigravity" {
            // 舊會話保管程序仍可能交回未正規化的原始 quota，沿用同一份讀法。
            crate::statusline::limits(&statusline::rates(value, value["at"].as_u64().unwrap_or(0)))
        } else {
            Vec::new()
        }
    }

    fn statusline_status(&self, value: &Value) -> Option<Status> {
        if value["product"] != "antigravity" {
            return None;
        }
        let text = |field: &Value| {
            field
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
        };
        let mut normalized_ctx;
        let context = if value["context_window"].is_object()
            && value["context_window"]
                .get("raw_context_window_size")
                .is_none()
        {
            normalized_ctx = serde_json::json!({
                "product": value["product"],
                "context_window": value["context_window"],
            });
            statusline::normalize_context_window(&mut normalized_ctx);
            &normalized_ctx["context_window"]
        } else {
            &value["context_window"]
        };
        let usage = &context["current_usage"];
        let parts = usage.is_object().then(|| crate::transcript::ContextUsage {
            input: usage["input_tokens"].as_u64().unwrap_or(0),
            cache_read: usage["cache_read_input_tokens"].as_u64().unwrap_or(0),
            cache_write: usage["cache_creation_input_tokens"].as_u64().unwrap_or(0),
            output: usage["output_tokens"].as_u64().unwrap_or(0),
        });
        let authenticating = value["agent_state"] == "authenticating";
        let limits = self.statusline_limits(value);
        let status = Status {
            model: (!authenticating)
                .then(|| text(&value["model"]["id"]))
                .flatten(),
            model_name: (!authenticating)
                .then(|| text(&value["model"]["display_name"]))
                .flatten(),
            effort: (!authenticating)
                .then(|| {
                    text(&value["effort"]["level"]).or_else(|| text(&value["model"]["effort"]))
                })
                .flatten(),
            permission_mode: text(&value["cycle_mode"]).or_else(|| text(&value["permission_mode"])),
            // 認證與初始化期間的 statusLine 會送出 0，不覆蓋紀錄中已有的上下文用量。
            context_tokens: context["total_input_tokens"]
                .as_u64()
                .filter(|tokens| *tokens > 0)
                .or_else(|| {
                    parts
                        .as_ref()
                        .map(|p| p.input + p.cache_read + p.cache_write)
                        .filter(|tokens| *tokens > 0)
                }),
            context_window: context["context_window_size"]
                .as_u64()
                .filter(|size| *size > 0),
            context_usage: parts,
            limits: (!limits.is_empty()).then_some(limits),
            ..Default::default()
        };
        (status != Status::default()).then_some(status)
    }
    fn roots(&self) -> Vec<PathBuf> {
        vec![self.dir.join("brain")]
    }
    fn find(&self, id: &str, _cwd: Option<&str>) -> Option<PathBuf> {
        self.path(id).filter(|p| p.is_file())
    }
    fn expected(&self, id: &str, _cwd: Option<&str>) -> Option<PathBuf> {
        self.path(id)
    }
    fn files(&self) -> Vec<usage::Found> {
        let Ok(entries) = std::fs::read_dir(self.dir.join("brain")) else {
            return vec![];
        };
        entries
            .flatten()
            .filter_map(|entry| {
                let id = entry.file_name().to_str().and_then(session_uuid)?;
                let path = self.path(&id)?;
                let hidden = self.summary(&id).is_some_and(|s| !s.parent.is_empty());
                usage::Found::of(path, "agy", id, hidden)
            })
            .collect()
    }
    fn history_files(&self, _project: Option<&str>) -> Vec<(PathBuf, String)> {
        self.files()
            .into_iter()
            .filter(|f| !f.sidechain)
            .map(|f| (f.path, f.session))
            .collect()
    }
    fn head(&self, path: &Path, _len: u64) -> Head {
        let id = path
            .ancestors()
            .nth(3)
            .and_then(Path::file_name)
            .and_then(|s| s.to_str());
        let summary = id.and_then(|id| self.summary(id));
        // 互動式 CLI 的摘要 preview 可能一直為空；首句與建立時間以原生 USER_INPUT 為準。
        let mut head = Head {
            cwd: summary.as_ref().and_then(Summary::cwd),
            hidden: summary.as_ref().is_some_and(|s| !s.parent.is_empty()),
            ..Head::default()
        };
        if let Ok(file) = File::open(path) {
            let _ = transcript::for_each_line(
                BufReader::new(file.take(transcript::LINE_LIMIT as u64 + 1)),
                transcript::LINE_LIMIT,
                |line| {
                    if let Ok(value) = serde_json::from_slice::<Value>(line) {
                        if let Some(prompt) = parse::prompt(&value) {
                            head.prompt = Some(transcript::keep_head(prompt, 200));
                            head.created_at = parse::at(&value);
                            head.settled = true;
                            return false;
                        }
                    }
                    true
                },
            );
        }
        if head.prompt.is_none() {
            head.prompt = summary
                .filter(|s| !s.prompt.is_empty())
                .map(|s| transcript::keep_head(&s.prompt, 200));
        }
        head.settled = head.prompt.is_some() && head.cwd.is_some();
        head
    }
    fn titled(&self) -> bool {
        true
    }
    fn names(&self) -> Option<std::collections::HashMap<String, String>> {
        let paths = self.summary_db_paths();
        if paths.is_empty() {
            return None;
        }
        // 由舊到新套入，讓較新的摘要資料庫覆蓋舊標題。
        let mut merged = std::collections::HashMap::new();
        let mut opened_any = false;
        for path in paths.into_iter().rev() {
            let answer = self.summaries.query(&path, SummaryQuery::Names, |db| {
                let mut statement = db.prepare(
                    "SELECT conversation_id,title FROM conversation_summaries WHERE title <> '' AND parent_conversation_id = ''",
                ).ok()?;
                let rows = statement
                    .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                    .ok()?;
                Some(SummaryAnswer::Names(rows.flatten().collect()))
            });
            let Some(SummaryAnswer::Names(rows)) = answer else {
                continue;
            };
            opened_any = true;
            for (cid, title) in rows {
                merged.insert(cid, title);
            }
        }
        opened_any.then_some(merged)
    }
    fn statusline_without_conversation(&self, value: &Value, created_at: u64) -> bool {
        value["product"] == "antigravity"
            && value["at"].as_u64().is_some_and(|at| at >= created_at)
            && value["conversation_id"].as_str() == Some("")
    }

    fn statusline_live(&self, value: &Value, created_at: u64) -> Option<Live> {
        if value["product"] != "antigravity" || value["at"].as_u64()? < created_at {
            return None;
        }
        let id = session_uuid(value["conversation_id"].as_str()?)?;
        let path = self.path(&id);
        // 每秒都會來：只有模型閒置、沒有背景命令、不在等確認時，才需要看還有沒有子代理在跑（工作中不算）。
        let idle_without_tasks =
            matches!(value["agent_state"].as_str(), Some("idle" | "reviewing"))
                && value["task_count"].as_u64().is_none_or(|count| count == 0)
                && value["tool_confirmation_pending"] != true;
        let has_running_subagents = idle_without_tasks
            && path
                .as_deref()
                .filter(|p| p.is_file())
                .is_some_and(|p| self.subagents.running_count(p, &self.dir, true) > 0);
        Some(Live {
            conversation: Some(id),
            path,
            status: if value["tool_confirmation_pending"] == true {
                Some("waiting".into())
            } else {
                value["agent_state"].as_str().map(|state| {
                    match state {
                        "idle" | "reviewing"
                            if value["task_count"].as_u64().is_some_and(|count| count > 0)
                                || has_running_subagents =>
                        {
                            "background"
                        }
                        "working" | "tool_use" => "busy",
                        "reviewing" => "idle",
                        "authenticating" => "waiting",
                        other => other,
                    }
                    .into()
                })
            },
            status_at: value["at"].as_u64(),
        })
    }
    fn tracks_state(&self) -> bool {
        true
    }
    fn state(&self, probe: &mut dyn Probe) -> (CliState, CliDetail) {
        /// `tool_confirmation_pending` 比終端確認面板早到時，供前端延後顯示「去终端处理」的寬限；
        /// 後端狀態仍一律維持 `CliState::Waiting`，嚴格擋住插入當前回合與 `team assign --now`。
        const CONFIRM_SCREEN_WAIT_MS: u64 = 1_200;
        /// 本次程序啟動初期 `agy` 會連發數筆 `authenticating`，寬限期內同樣維持 `Waiting` 擋插入，
        /// 並以 `wait_grace_since` 讓前端延後顯示登入提示。
        const AUTH_GRACE_MS: u64 = 3_000;
        /// CLI 已明確進入 `idle` 超過此時間且無開啟中的畫面審批時，忽略殘留畫面避免鎖死排隊發送。
        const IDLE_SCREEN_IGNORE_MS: u64 = 3_000;

        if let Some(prompt) = probe.startup_prompt() {
            return (
                CliState::Waiting,
                CliDetail {
                    prompt: Some(prompt),
                    ..CliDetail::default()
                },
            );
        }
        let value = probe.statusline();
        let current = value.as_ref().filter(|v| {
            v["product"] == "antigravity"
                && v["at"].as_u64().is_some_and(|at| at >= probe.created_at())
        });
        let now_ms = probe.now_ms();
        let shells = current
            .is_some_and(|value| value["task_count"].as_u64().is_some_and(|count| count > 0));
        let mut detail = CliDetail {
            shells,
            ..CliDetail::default()
        };

        // 正向確認終端畫面已回到 agy 主輸入框（不含任何選項面板）。
        // 僅有正向確認為主輸入框時才允許退出 Waiting；未錄製面板、重放錯位殘片或空畫面均不得降為 Busy。
        let is_main_input = |wait: Option<&crate::approvals::ScreenWait>| {
            wait.is_some_and(|w| !w.text && w.choices.is_none())
        };

        let reviewing = current.is_some_and(|v| v["agent_state"] == "reviewing");
        let review_wait = reviewing.then(|| probe.screen_wait()).flatten();
        let review_main = is_main_input(review_wait.as_ref());
        let review_idle = review_main
            && review_wait.as_ref().is_some_and(|wait| {
                prompt::is_idle_screen(&wait.lines) || prompt::artifact_input(&wait.lines)
            });
        let is_idle =
            current.is_some_and(|v| v["agent_state"].as_str() == Some("idle")) || review_idle;
        let confirm_pending = current.is_some_and(|v| v["tool_confirmation_pending"] == true);
        let idle_settled = is_idle
            && current
                .and_then(|v| v["at"].as_u64())
                .is_some_and(|at| now_ms.saturating_sub(at) >= IDLE_SCREEN_IGNORE_MS);

        // 終端畫面已解析出確認或提問面板（包含 ask_question，此時 statusLine 只報 tool_use 不設
        // tool_confirmation_pending）：優先判定為 Waiting，並清除顯示寬限。
        if (!idle_settled || probe.has_open_screen_approval()) && probe.screen_prompt().is_some() {
            let _ = probe.confirm_wait_since(false, now_ms);
            probe.registered();
            return (CliState::Waiting, detail);
        }

        // 尚有未收場的終端畫面審批（短暫重畫去抖期間）且 CLI 未進入 idle：維持 Waiting 避免閃回 Busy。
        if probe.has_open_screen_approval() && !is_idle {
            let _ = probe.confirm_wait_since(false, now_ms);
            probe.registered();
            return (CliState::Waiting, detail);
        }

        if !confirm_pending {
            let _ = probe.confirm_wait_since(false, now_ms);
        }

        let state = match current {
            Some(_) if confirm_pending => {
                // 以終端畫面驗證 statusLine 的 tool_confirmation_pending：
                // - 已讀出選項面板時立即維持 Waiting 並清除顯示寬限；
                // - 僅當畫面正向確認回到 agy 主輸入框（!text && choices.is_none()）且持續超過 1.2 秒時，
                //   才退出 Waiting 改回 Idle／Busy，避免作答後 statusLine 未清而長期卡在「在等你」；
                // - 認不出面板但也不是主輸入框（未錄製面板、缺提示列、檔尾中途重放錯位、空畫面等）時，
                //   超過 1.2 秒只清除 wait_grace_since（讓前端顯示「未能识别选项」），後端一律維持 Waiting，
                //   絕不放行插入當前回合與 team assign --now。
                let wait = probe.screen_wait();
                if wait.as_ref().is_some_and(|w| w.choices.is_some()) {
                    let _ = probe.confirm_wait_since(false, now_ms);
                    probe.registered();
                    CliState::Waiting
                } else if is_main_input(wait.as_ref()) {
                    if let Some(first_at) = probe.confirm_wait_since(true, now_ms) {
                        if now_ms.saturating_sub(first_at) < CONFIRM_SCREEN_WAIT_MS {
                            detail.wait_grace_since = Some(first_at);
                            CliState::Waiting
                        } else if is_idle {
                            probe.registered();
                            CliState::Idle
                        } else {
                            probe.registered();
                            CliState::Busy
                        }
                    } else {
                        CliState::Waiting
                    }
                } else {
                    if let Some(first_at) = probe.confirm_wait_since(true, now_ms) {
                        if now_ms.saturating_sub(first_at) < CONFIRM_SCREEN_WAIT_MS {
                            detail.wait_grace_since = Some(first_at);
                        }
                    }
                    CliState::Waiting
                }
            }
            Some(value) => match value["agent_state"].as_str() {
                Some("idle") => {
                    probe.registered();
                    CliState::Idle
                }
                Some("initializing") => {
                    if probe.screen_wait().as_ref().is_some_and(|w| {
                        w.choices.is_some() || prompt::has_waiting_panel_signal(&w.lines)
                    }) {
                        probe.registered();
                        CliState::Waiting
                    } else {
                        CliState::Busy
                    }
                }
                Some("reviewing") => {
                    probe.registered();
                    if review_idle {
                        CliState::Idle
                    } else if review_main
                        && prompt::is_working_status_screen(&review_wait.as_ref().unwrap().lines)
                    {
                        CliState::Busy
                    } else {
                        if review_wait
                            .as_ref()
                            .is_none_or(|wait| wait.choices.is_none())
                        {
                            detail.wait_notice = Some("已生成文件，请在终端中查看");
                        }
                        CliState::Waiting
                    }
                }
                Some("working" | "tool_use") => {
                    const STALE_WORKING_MS: u64 = 5_000;
                    probe.registered();
                    let wait = probe.screen_wait();
                    // 提問期間 statusLine 只報 tool_use；畫面最下方若有面板提示列或狀態列 needs you（且非主輸入框），
                    // 即使選項尚未讀出或紀錄尚未寫完也必須維持 Waiting，禁止回報 Busy 導致排隊或插入訊息誤按選項。
                    if wait.as_ref().is_some_and(|w| {
                        w.choices.is_some() || prompt::has_waiting_panel_signal(&w.lines)
                    }) {
                        CliState::Waiting
                    } else {
                        let since = value["at"]
                            .as_u64()
                            .unwrap_or(0)
                            .max(probe.last_entered_at());
                        // 畫面與最後送出時間先過關，才查原生摘要；缺任何一項都不能放行佇列。
                        let settled = now_ms.saturating_sub(since) >= STALE_WORKING_MS
                            && wait.as_ref().is_some_and(|w| {
                                is_main_input(Some(w)) && prompt::is_idle_screen(&w.lines)
                            })
                            && value["conversation_id"]
                                .as_str()
                                .and_then(session_uuid)
                                .or_else(|| probe.bound().as_deref().and_then(session_uuid))
                                .is_some_and(|id| {
                                    self.confirmed_idle(&id, value["account_id"].as_str())
                                });
                        if settled {
                            CliState::Idle
                        } else {
                            CliState::Busy
                        }
                    }
                }
                Some("authenticating") => {
                    // 以本次程序啟動時間計算前端顯示寬限，但狀態一律維持 Waiting。
                    let started = probe.started_at();
                    if started > 0 && now_ms.saturating_sub(started) < AUTH_GRACE_MS {
                        detail.wait_grace_since = Some(started);
                    }
                    CliState::Waiting
                }
                _ => {
                    // 未列出的狀態值（如官方的 error 或新版新增狀態）：
                    // 僅在畫面正向確認回到主輸入框且狀態列明確為閒置或工作中時離開 Waiting；
                    // 其餘情況（未錄製面板、重放殘片、空畫面等）一律維持 Waiting。
                    let wait = probe.screen_wait();
                    if is_main_input(wait.as_ref()) {
                        let lines = &wait.as_ref().unwrap().lines;
                        if prompt::is_idle_screen(lines) {
                            CliState::Idle
                        } else if prompt::is_working_status_screen(lines) {
                            CliState::Busy
                        } else {
                            CliState::Waiting
                        }
                    } else {
                        CliState::Waiting
                    }
                }
            },
            None => {
                // 尚無本會話有效 statusLine 時，僅在畫面正向確認回到主輸入框且狀態列明確標示閒置或工作中時
                // 回報 Idle／Busy（避免啟動信任畫面或重連後因暫無 statusLine 而長期沿用 Waiting）；其餘維持 Unknown。
                let wait = probe.screen_wait();
                if is_main_input(wait.as_ref()) {
                    let lines = &wait.as_ref().unwrap().lines;
                    if prompt::is_idle_screen(lines) {
                        CliState::Idle
                    } else if prompt::is_working_status_screen(lines) {
                        CliState::Busy
                    } else {
                        CliState::Unknown
                    }
                } else {
                    CliState::Unknown
                }
            }
        };
        // 模型已閒置不代表背景命令或背景子代理結束；沿用原生計數與子代理狀態。
        if state == CliState::Idle {
            let conv = current
                .and_then(|v| v["conversation_id"].as_str())
                .and_then(session_uuid)
                .or_else(|| probe.bound());
            if let Some(path) = conv.and_then(|id| self.find(&id, None)) {
                let running_agents = self.subagents.running_count(&path, &self.dir, true);
                if running_agents > 0 {
                    detail.agents = running_agents;
                }
            }
        }
        (
            if state == CliState::Idle && (shells || detail.agents > 0) {
                CliState::Background
            } else {
                state
            },
            detail,
        )
    }
    fn turn_running(&self, path: &Path) -> Option<bool> {
        let id = path.ancestors().nth(3)?.file_name()?.to_str()?;
        let status = self.summary(id)?.status;
        match status.as_str() {
            "CASCADE_RUN_STATUS_IDLE" => Some(false),
            "CASCADE_RUN_STATUS_RUNNING" => Some(true),
            _ => None,
        }
    }
    fn cwds(&self, path: &Path) -> Vec<PathBuf> {
        path.ancestors()
            .nth(3)
            .and_then(Path::file_name)
            .and_then(|s| s.to_str())
            .and_then(|id| self.summary(id))
            .and_then(|s| s.cwd())
            .map(PathBuf::from)
            .into_iter()
            .collect()
    }
    fn watch(&self, watch: &Watch, targets: &mut Targets) -> Option<String> {
        if let Some(id) = watch.conversation {
            if let Some(full) = self.full_path(id) {
                targets.file(full);
            }
            if let Some(compact) = self.compact_path(id) {
                targets.file(compact);
            }
            if let Some(uid) = session_uuid(id) {
                targets.folder(
                    self.dir
                        .join("brain")
                        .join(uid)
                        .join(".system_generated/subagents"),
                );
            }
        } else if watch.running {
            targets.tree(self.dir.join("brain"));
        }
        for agent in watch.agents.iter().filter(|agent| agent.state == "running") {
            if let Some(full) = self.full_path(&agent.id) {
                targets.file(full);
            }
            if let Some(compact) = self.compact_path(&agent.id) {
                targets.file(compact);
            }
        }
        targets.file(self.dir.join("conversation_summaries.db"));
        targets.file(self.dir.join("conversation_summaries.db-wal"));
        watch.conversation.map(String::from)
    }
    fn subagents(&self, path: &Path, live: bool) -> Vec<Subagent> {
        self.subagents.list(path, &self.dir, live)
    }
    fn subagent(
        &self,
        path: &Path,
        id: &str,
        window: Window,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        self.subagents.read(path, &self.dir, id, window, cwd)
    }
    fn subagent_file(&self, path: &Path, id: &str) -> Option<PathBuf> {
        self.subagents.file(path, &self.dir, id)
    }
    fn parser(&self, cwd: Option<String>) -> Box<dyn LineParser> {
        Box::new(parse::Parser::new(cwd))
    }
    fn rounds_line(&self, lines: &mut Lines, offset: u64, raw: &[u8]) {
        if memchr::memmem::find(raw, b"USER_INPUT").is_none() {
            return;
        }
        if serde_json::from_slice::<Value>(raw)
            .ok()
            .is_some_and(|v| parse::prompt(&v).is_some())
        {
            lines.round(offset)
        }
    }
    fn blank(&self, conversation: Option<&str>, cwd: Option<&str>) -> io::Result<bool> {
        let Some(path) = conversation.and_then(|id| self.find(id, cwd)) else {
            return Ok(true);
        };
        Ok(self.head(&path, 0).prompt.is_none())
    }
    fn defaults(&self, args: &[String]) -> Option<Status> {
        let mut status = Status::default();
        for (index, arg) in args.iter().enumerate() {
            if arg == "--" {
                break;
            }
            let (flag, inline) = arg
                .split_once('=')
                .map_or((arg.as_str(), None), |(a, b)| (a, Some(b)));
            let value = inline.or_else(|| args.get(index + 1).map(String::as_str));
            match flag {
                "--model" => status.model = value.map(String::from),
                "--effort" => status.effort = value.map(String::from),
                // Auto 是啟動意圖；帳號或沙箱限制可能讓原生 CLI 拒絕套用，以實際狀態列為準。
                "--mode" => {
                    status.permission_mode = value.filter(|v| *v != "auto").map(String::from)
                }
                _ => {}
            }
        }
        if status.effort.is_none() {
            if let Some((_, effort)) = status.model.as_deref().and_then(models::label_effort) {
                status.effort = Some(effort.to_string());
            }
        }
        Some(status)
    }
    fn usage_line(
        &self,
        source: &mut usage::Source,
        line: &[u8],
        fallback: u64,
        clock: &mut usage::Clock,
    ) {
        if memchr::memmem::find(line, b"PLANNER_RESPONSE").is_none() {
            return;
        }
        let Ok(value) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        if value["type"] != "PLANNER_RESPONSE" || value["status"] != "DONE" {
            return;
        }
        let tokens = parse::tokens(&value);
        if tokens.total() == 0 {
            return;
        }
        let at = parse::at(&value).unwrap_or(fallback);
        let model_name = value["model"].as_str().unwrap_or("");
        let model = source.model_index(model_name);
        let key = usage::key_of(("agy", value["step_index"].as_u64(), at));
        source.put(usage::Record {
            key,
            day: clock.day(at),
            at,
            model,
            tokens,
            cost: crate::pricing::agy_message(model_name, &tokens),
        });
        source.last_at = source.last_at.max(at);
        if source.cwd.is_none() {
            source.cwd = self.summary(&source.session).and_then(|s| s.cwd());
        }
    }

    fn latest_compact_summary(&self, path: &Path) -> CompactSummary {
        let target = if path.file_name().and_then(|s| s.to_str()) == Some("transcript.jsonl") {
            let full = path.with_file_name("transcript_full.jsonl");
            if full.is_file() {
                full
            } else {
                path.to_path_buf()
            }
        } else {
            path.to_path_buf()
        };
        parse::latest_compact_summary(&target, &self.compact, ScanLimits::default())
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    const ID: &str = "1dbc9ca4-b808-4fb0-a8a1-bc4f9e41e596";
    #[test]
    fn reviewing_reconciles_old_backgrounds_only_when_no_tasks_remain() {
        let d = tempfile::tempdir().unwrap();
        let h = Antigravity::new(d.path());
        let task = |started_at| crate::transcript::Background {
            started_at,
            command: "test".into(),
            description: None,
            output: None,
        };
        for (state, count, expected) in [
            ("reviewing", 0, 1),
            ("idle", 0, 1),
            ("reviewing", 1, 2),
            ("working", 0, 2),
        ] {
            let v = serde_json::json!({"product":"antigravity","at":6000,"agent_state":state,"task_count":count});
            let tasks = h.reconcile_backgrounds(vec![task(1), task(5999)], Some(&v), 0);
            assert_eq!(tasks.len(), expected);
            assert_eq!(tasks.last().unwrap().started_at, 5999);
        }
    }
    #[test]
    fn binding_uses_reported_id_only_and_rejects_stale_or_foreign_reports() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let value = serde_json::json!({"product":"antigravity","at":100,"conversation_id":ID,"agent_state":"idle"});
        assert_eq!(
            harness
                .statusline_live(&value, 100)
                .unwrap()
                .conversation
                .as_deref(),
            Some(ID)
        );
        assert!(harness.statusline_live(&value, 101).is_none());
        let mut invalid = value.clone();
        invalid["conversation_id"] = serde_json::json!("../../secret");
        assert!(harness.statusline_live(&invalid, 0).is_none());
        invalid = value;
        invalid["product"] = serde_json::json!("claude");
        assert!(harness.statusline_live(&invalid, 0).is_none());
        assert!(harness.find("../../secret", None).is_none());
        assert!(!dir.path().join("conversation_summaries.db").exists());
        assert!(harness.summary(ID).is_none());
        assert!(!dir.path().join("conversation_summaries.db").exists());
    }
    #[test]
    fn official_status_callbacks_bind_the_cli_directory_and_report_busy_then_idle() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let rows: Vec<Value> = include_str!("testdata/1.5.17-statusline.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        for state in ["idle", "working"] {
            assert!(rows.iter().any(|v| v["agent_state"] == state));
        }
        for mut row in rows {
            row["at"] = serde_json::json!(100);
            if let Some(live) = harness.statusline_live(&row, 100) {
                assert!(live.path.unwrap().starts_with(dir.path().join("brain")));
                if row["agent_state"] == "working" {
                    assert_eq!(live.status.as_deref(), Some("busy"));
                }
            }
        }
    }
    #[test]
    fn permission_pending_takes_priority_over_tool_use_and_does_not_take_queued_input() {
        struct Pending(Value);
        impl Probe for Pending {
            fn pid(&self) -> u32 {
                0
            }
            fn created_at(&self) -> u64 {
                100
            }
            fn bound(&self) -> Option<String> {
                None
            }
            fn registered(&mut self) {}
            fn statusline(&self) -> Option<Value> {
                Some(self.0.clone())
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
        let rows: Vec<Value> = include_str!("testdata/1.5.17-waiting.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert!(!rows.is_empty());
        for mut row in rows {
            row["at"] = serde_json::json!(100);
            assert_eq!(
                harness
                    .statusline_live(&row, 100)
                    .unwrap()
                    .status
                    .as_deref(),
                Some("waiting")
            );
            let (state, _) = harness.state(&mut Pending(row));
            assert_eq!(state, CliState::Waiting);
            assert!(!state.takes_input());
        }
        // 初始化只能阻擋排隊輸入；收到 idle 後立即恢復，不把 Busy 鎖存在外掛內。
        let mut probe = Pending(
            serde_json::json!({"product":"antigravity","at":100,"agent_state":"initializing"}),
        );
        assert_eq!(harness.state(&mut probe).0, CliState::Busy);
        probe.0["agent_state"] = serde_json::json!("idle");
        assert_eq!(harness.state(&mut probe).0, CliState::Idle);
        // 只剩背景命令時仍可接收新輸入；原生計數清除或變為零後立即移除提示。
        probe.0["task_count"] = serde_json::json!(1);
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Background);
        assert!(state.takes_input());
        assert!(detail.shells);
        probe.0["task_count"] = serde_json::json!(0);
        assert_eq!(harness.state(&mut probe).0, CliState::Idle);
        assert!(!harness.state(&mut probe).1.shells);
        probe.0.as_object_mut().unwrap().remove("task_count");
        assert!(!harness.state(&mut probe).1.shells);
        probe.0["task_count"] = serde_json::json!(2);
        probe.0["at"] = serde_json::json!(99);
        assert!(!harness.state(&mut probe).1.shells);
    }

    struct ScriptProbe {
        created: u64,
        started: u64,
        now: u64,
        sl: Option<Value>,
        prompt: Option<crate::approvals::ScreenPrompt>,
        wait: Option<crate::approvals::ScreenWait>,
        open_screen: bool,
        confirm_since: Option<u64>,
    }
    impl Probe for ScriptProbe {
        fn pid(&self) -> u32 {
            0
        }
        fn created_at(&self) -> u64 {
            self.created
        }
        fn last_entered_at(&self) -> u64 {
            self.sl
                .as_ref()
                .and_then(|v| v["testEntered"].as_u64())
                .unwrap_or(0)
        }
        fn started_at(&self) -> u64 {
            self.started
        }
        fn confirm_wait_since(&mut self, pending: bool, at: u64) -> Option<u64> {
            if pending {
                Some(*self.confirm_since.get_or_insert(at))
            } else {
                self.confirm_since = None;
                None
            }
        }
        fn bound(&self) -> Option<String> {
            None
        }
        fn registered(&mut self) {}
        fn statusline(&self) -> Option<Value> {
            self.sl.clone()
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
        fn screen_prompt(&mut self) -> Option<crate::approvals::ScreenPrompt> {
            self.prompt.clone()
        }
        fn screen_wait(&mut self) -> Option<crate::approvals::ScreenWait> {
            self.wait.clone()
        }
        fn has_open_screen_approval(&self) -> bool {
            self.open_screen
        }
        fn now_ms(&self) -> u64 {
            self.now
        }
    }

    pub(crate) fn reviewing_screen(raw: &str) -> (CliState, CliDetail) {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let mut screen = crate::startup::Screen::new(60, 174);
        screen.feed(raw.as_bytes());
        let lines = screen.lines();
        let mut probe = ScriptProbe {
            created: 1,
            started: 1,
            now: 100,
            sl: Some(
                serde_json::json!({"product":"antigravity","agent_state":"reviewing","at":99,"cycle_mode":"auto"}),
            ),
            prompt: prompt::parse_lines(&lines),
            wait: prompt::wait_region(&lines)
                .map(|r| crate::approvals::ScreenWait::new(r, 174, prompt::RAW_KEYS)),
            open_screen: false,
            confirm_since: None,
        };
        harness.state(&mut probe)
    }
    pub(crate) const REVIEW_DONE: &str = concat!(
        "1. First point\r\n2. Second point\r\n",
        "                 6 artifacts · /artifact to review\r\n",
        "────────────────────────────────────────────────────────────\r\n> \r\n",
        "────────────────────────────────────────────────────────────\r\n",
        "? for shortcuts             auto · Test model · high",
    );

    #[test]
    fn reviewing_bell_distinguishes_main_box_panels_and_fragments() {
        let menu = "Artifact Review\r\n> 1. Open\r\n  2. Back\r\n  ↑/↓ Navigate";
        let (state, detail) = reviewing_screen(menu);
        assert_eq!(state, CliState::Waiting);
        assert_eq!(detail.wait_notice, None);
        let (state, detail) = reviewing_screen(include_str!("testdata/1.5.26-confirm-command.bin"));
        assert_eq!(state, CliState::Waiting);
        assert_eq!(detail.wait_notice, None);
        for raw in ["partial redraw","1 artifact · /artifact to review\r\n──────\r\n> draft\r\n──────\r\nenter submit · esc cancel"] {
            let (state,detail)=reviewing_screen(raw);
            assert_eq!(state,CliState::Waiting);assert!(!state.takes_input());
            assert_eq!(detail.wait_notice,Some("已生成文件，请在终端中查看"));
        }
        let exit = REVIEW_DONE.replace("? for shortcuts", "press ctrl+c again to exit");
        assert_eq!(reviewing_screen(&exit).0, CliState::Idle);
        assert_eq!(reviewing_screen(REVIEW_DONE).0, CliState::Idle);
    }

    #[test]
    fn waiting_state_is_stable_across_real_confirm_and_question_sequences() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let cmd_prompt = prompt::parse(
            include_bytes!("testdata/1.5.26-confirm-command.bin"),
            36,
            120,
        )
        .unwrap();
        let ask_prompt = prompt::parse(
            include_bytes!("testdata/1.5.26-question-single.bin"),
            36,
            120,
        )
        .unwrap();

        // 1. 讀入真實連續審批 statusLine 序列：啟動前 3 秒的 authenticating 維持 Waiting（不放行插入），
        //    同時以 wait_grace_since 交給前端延後顯示登入提示；並以 started_at（非 created_at）計算。
        let confirm_rows: Vec<Value> = include_str!("testdata/1.5.26-statusline-confirm.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        let base = 10_000u64;
        let reconnected_start = 50_000u64;
        for row in &confirm_rows {
            if row["agent_state"] == "authenticating" {
                let rel = row["rel_ms"].as_u64().unwrap();
                let mut sl = row.clone();
                sl["at"] = serde_json::json!(reconnected_start + rel);
                let mut p = ScriptProbe {
                    created: base,
                    started: reconnected_start,
                    now: reconnected_start + rel,
                    sl: Some(sl),
                    prompt: None,
                    wait: None,
                    open_screen: false,
                    confirm_since: None,
                };
                let (st, detail) = harness.state(&mut p);
                assert_eq!(st, CliState::Waiting);
                assert_eq!(detail.wait_grace_since, Some(reconnected_start));
            }
        }
        // 超過啟動寬限 3 秒仍卡在 authenticating：維持 Waiting 且清除 wait_grace_since。
        let mut stuck_auth = ScriptProbe {
            created: base,
            started: reconnected_start,
            now: reconnected_start + 3_500,
            sl: Some(serde_json::json!({
                "product": "antigravity",
                "at": reconnected_start + 3_500,
                "agent_state": "authenticating",
                "conversation_id": ""
            })),
            prompt: None,
            wait: None,
            open_screen: false,
            confirm_since: None,
        };
        let (st, detail) = harness.state(&mut stuck_auth);
        assert_eq!(st, CliState::Waiting);
        assert_eq!(detail.wait_grace_since, None);

        // 2. tool_confirmation_pending 先到但終端面板還沒畫出：1.2 秒寬限內維持 Waiting（擋插入與轉向）並標 wait_grace_since；
        //    僅當畫面正向確認回到主輸入框（!text && choices.is_none()）超過 1.2 秒才改回 Busy／Idle；
        //    未錄製面板、缺提示列面板、檔尾中途重放讀不出面板或空畫面即使超過 1.2 秒一律維持 Waiting。
        let make_wait = |bytes: &[u8], rows: usize, cols: usize| {
            let mut s = crate::startup::Screen::new(rows, cols);
            s.feed(bytes);
            let region = prompt::wait_region(&s.lines()).unwrap();
            crate::approvals::ScreenWait::new(region, cols, prompt::RAW_KEYS)
        };
        let working_wait = make_wait(
            include_bytes!("testdata/1.5.30-working-task-row.bin"),
            56,
            132,
        );
        assert!(
            !working_wait.text && working_wait.choices.is_none(),
            "工作中的主輸入框加背景工作列必須被正向確認為主輸入框"
        );
        let idle_wait = make_wait(
            concat!(
                "● Ran (echo ok)\r\n",
                "  ⎿  ok\r\n\r\n",
                "────────────────────────────────────────────────────────────────────────────────\r\n",
                "> \r\n",
                "────────────────────────────────────────────────────────────────────────────────\r\n",
                "  ? for shortcuts\r\n",
            )
            .as_bytes(),
            24,
            100,
        );
        assert!(
            !idle_wait.text
                && idle_wait.choices.is_none()
                && prompt::is_idle_screen(&idle_wait.lines),
            "閒置主輸入框加 ? for shortcuts 狀態列必須被正向確認為閒置主輸入框"
        );
        let plain_box_wait = make_wait(
            include_bytes!("testdata/1.5.26-confirm-command-done.bin"),
            36,
            120,
        );
        assert!(
            !plain_box_wait.text && plain_box_wait.choices.is_none(),
            "無狀態列的主輸入框畫面應確認為主輸入框"
        );
        let unrecorded_nav_wait = make_wait(
            b"Allow calling external tool?\r\n> 1. Allow once\r\n  2. Deny\r\n\r\n  \xe2\x86\x91/\xe2\x86\x93 Navigate\r\n",
            24,
            100,
        );
        assert!(unrecorded_nav_wait.choices.is_some());
        // 未錄製的面板，提示列不含 Navigate（如 enter select · esc cancel）。
        let unrecorded_other_hint_wait = make_wait(
            b"Allow calling external tool?\r\n> 1. Allow once\r\n  2. Deny\r\n\r\n  enter select \xc2\xb7 esc cancel\r\n",
            24,
            100,
        );
        assert!(
            unrecorded_other_hint_wait.text && unrecorded_other_hint_wait.choices.is_none(),
            "未錄製面板（無 Navigate 提示列）不應被當成主輸入框，也尚未解析出選項"
        );
        // 缺提示列的命令面板，以及從中途位元組重放讀不出面板的殘片。
        let headless_cmd_wait = make_wait(
            concat!(
                "Command\r\n",
                "────────────────────────────────────────────\r\n",
                "Requesting permission for:\r\n",
                "  rm -rf ./tmp-preview\r\n",
                "Run this command?\r\n",
                "> 1. Yes, allow once\r\n",
                "  2. No\r\n",
            )
            .as_bytes(),
            24,
            100,
        );
        assert!(headless_cmd_wait.text && headless_cmd_wait.choices.is_none());
        let cursor60 = include_bytes!("testdata/1.5.26-cursor60-2.bin");
        // 模擬 64 KB 檔尾起點落在相對游標重畫中途：在已錄製樣本中找出所有「讀不出卡片與選項、且非主輸入框」的中途重放殘片。
        let mid_replays: Vec<crate::approvals::ScreenWait> = (1..40)
            .filter_map(|step| {
                let offset = cursor60.len() * step / 40;
                let slice = &cursor60[offset..];
                if prompt::parse(slice, 24, 60).is_some() {
                    return None;
                }
                let mut s = crate::startup::Screen::new(24, 60);
                s.feed(slice);
                let region = prompt::wait_region(&s.lines())?;
                if region.choices.is_some() || !region.text {
                    return None;
                }
                Some(crate::approvals::ScreenWait::new(
                    region,
                    60,
                    prompt::RAW_KEYS,
                ))
            })
            .collect();
        assert!(
            !mid_replays.is_empty(),
            "應能在 1.5.26-cursor60-2.bin 中途起點重現讀不出面板且非主輸入框的殘片"
        );
        let mid_replay_wait = mid_replays[0].clone();

        let pending_sl = serde_json::json!({
            "product": "antigravity",
            "at": base + 2_000,
            "agent_state": "tool_use",
            "tool_confirmation_pending": true,
            "conversation_id": ID,
        });
        let mut early = ScriptProbe {
            created: base,
            started: base,
            now: base + 2_300,
            sl: Some(pending_sl.clone()),
            prompt: None,
            wait: Some(working_wait.clone()),
            open_screen: false,
            confirm_since: None,
        };
        let (st, detail) = harness.state(&mut early);
        assert_eq!(st, CliState::Waiting, "寬限期內絕不可降為 Busy 放行插入");
        assert_eq!(detail.wait_grace_since, Some(base + 2_300));
        // 重複回報較新的 statusLine 時間戳，寬限起點仍固定於首次到達時間（base + 2_300）；超過 1.2 秒且畫面確認為主輸入框 → 改回 Busy。
        let mut later_sl = pending_sl.clone();
        later_sl["at"] = serde_json::json!(base + 3_600);
        early.sl = Some(later_sl.clone());
        early.now = base + 3_600;
        let (st, detail) = harness.state(&mut early);
        assert_eq!(st, CliState::Busy);
        assert_eq!(detail.wait_grace_since, None);

        // 各種非主輸入框畫面即使超過 1.2 秒都必須維持 Waiting（不放行插入與轉向），且超過寬限後清除 wait_grace_since。
        for (label, wait_case) in [
            ("有選項的未錄製面板", Some(unrecorded_nav_wait.clone())),
            (
                "提示列為 enter select · esc cancel 的未錄製面板",
                Some(unrecorded_other_hint_wait.clone()),
            ),
            ("缺提示列的命令面板", Some(headless_cmd_wait.clone())),
            ("中途位元組重放殘片", Some(mid_replay_wait.clone())),
            ("尚無畫面內容", None),
        ] {
            let mut probe = ScriptProbe {
                created: base,
                started: base,
                now: base + 2_300,
                sl: Some(pending_sl.clone()),
                prompt: None,
                wait: wait_case,
                open_screen: false,
                confirm_since: None,
            };
            let (st_early, _) = harness.state(&mut probe);
            assert_eq!(st_early, CliState::Waiting, "{label} 初期必須為 Waiting");
            probe.sl = Some(later_sl.clone());
            probe.now = base + 3_600;
            let (st_late, detail_late) = harness.state(&mut probe);
            assert_eq!(
                st_late,
                CliState::Waiting,
                "{label} 超過 1.2 秒後仍必須維持 Waiting，不得降回 Busy"
            );
            assert_eq!(detail_late.wait_grace_since, None);
        }
        for (idx, replay_wait) in mid_replays.iter().enumerate() {
            let mut probe = ScriptProbe {
                created: base,
                started: base,
                now: base + 2_300,
                sl: Some(pending_sl.clone()),
                prompt: None,
                wait: Some(replay_wait.clone()),
                open_screen: false,
                confirm_since: None,
            };
            assert_eq!(harness.state(&mut probe).0, CliState::Waiting);
            probe.sl = Some(later_sl.clone());
            probe.now = base + 3_600;
            let (st_late, detail_late) = harness.state(&mut probe);
            assert_eq!(
                st_late,
                CliState::Waiting,
                "中途重放殘片 #{idx} 超過 1.2 秒後仍必須維持 Waiting"
            );
            assert_eq!(detail_late.wait_grace_since, None);
        }

        // 終端畫面一出現結構化面板立刻維持 Waiting 且清除顯示寬限。
        early.wait = Some(working_wait.clone());
        early.prompt = Some(cmd_prompt);
        let (st, detail) = harness.state(&mut early);
        assert_eq!(st, CliState::Waiting);
        assert_eq!(detail.wait_grace_since, None);

        // reviewing 要由主輸入框與頁尾區分模型完成和使用者正在審閱。
        let mut reviewing_probe = ScriptProbe {
            created: base,
            started: base,
            now: base + 4_000,
            sl: Some(serde_json::json!({
                "product": "antigravity",
                "at": base + 4_000,
                "agent_state": "reviewing",
                "conversation_id": ID,
            })),
            prompt: None,
            wait: None,
            open_screen: false,
            confirm_since: None,
        };
        assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Waiting);
        assert_eq!(
            harness
                .statusline_live(
                    &serde_json::json!({
                        "product": "antigravity",
                        "at": base + 4_000,
                        "agent_state": "reviewing",
                        "conversation_id": ID,
                    }),
                    base,
                )
                .unwrap()
                .status
                .as_deref(),
            Some("idle")
        );

        for footer in [
            "? for shortcuts",
            "1 artifact · /artifact to review",
            "2 artifacts · /artifact to review",
            "  ● [00:00:01] task\r\n────────────────────\r\n2 artifacts · /artifact to review",
            "ESC to Cancel",
            "Esc to Interrupt",
        ] {
            let bytes =
                format!("────────────────────\r\n> \r\n────────────────────\r\n{footer}\r\n");
            reviewing_probe.wait = Some(make_wait(bytes.as_bytes(), 24, 100));
            let working = footer.to_ascii_lowercase().starts_with("esc");
            reviewing_probe.open_screen = !working;
            let state = harness.state(&mut reviewing_probe).0;
            assert_eq!(
                state,
                if working {
                    CliState::Busy
                } else {
                    CliState::Idle
                },
                "{footer}"
            );
        }
        reviewing_probe.wait = Some(idle_wait.clone());
        reviewing_probe.sl.as_mut().unwrap()["task_count"] = 1.into();
        assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Background);
        assert!(harness.state(&mut reviewing_probe).0.takes_input());
        assert_eq!(
            harness
                .statusline_live(reviewing_probe.sl.as_ref().unwrap(), base)
                .unwrap()
                .status
                .as_deref(),
            Some("background")
        );
        for w in [
            &unrecorded_nav_wait,
            &unrecorded_other_hint_wait,
            &mid_replay_wait,
        ] {
            reviewing_probe.wait = Some(w.clone());
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Waiting);
            assert!(!harness.state(&mut reviewing_probe).0.takes_input());
        }
        let feedback=make_wait("Artifact Review — plan.md\r\n────────\r\n> fix section 2\r\n────────\r\nenter submit · esc cancel\r\n".as_bytes(),24,100);
        let single=make_wait("Artifact Review (1/1)\r\n────────\r\n> 1. plan.md\r\n────────\r\n↑/↓ Navigate · enter Open · esc Back\r\n".as_bytes(),24,100);
        let command="Command\r\n────────────────────────────────────────────\r\nRequesting permission for:\r\n────────\r\n> \r\n────────\r\n1 artifact · /artifact to review\r\nRun this command?\r\n> 1. Yes, allow once\r\n  2. No\r\n  ↑/↓ Navigate\r\n";
        let embedded = make_wait(command.as_bytes(), 24, 100);
        for open in [false, true] {
            reviewing_probe.open_screen = open;
            for w in [&feedback, &single, &plain_box_wait, &embedded] {
                reviewing_probe.wait = Some(w.clone());
                let state = harness.state(&mut reviewing_probe).0;
                assert_eq!(state, CliState::Waiting);
                assert!(!state.takes_input());
            }
        }
        reviewing_probe.open_screen = false;
        reviewing_probe.wait = Some(idle_wait.clone());
        reviewing_probe.now = base + 10000;
        for label in ["working", "tool_use"] {
            reviewing_probe.sl = Some(
                serde_json::json!({"at":base,"product":"antigravity","conversation_id":ID,"agent_state":label}),
            );
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Busy);
        }
        let db = Connection::open(dir.path().join("conversation_summaries.db")).unwrap();
        db.execute_batch("CREATE TABLE conversation_summaries(conversation_id TEXT,preview TEXT,workspace_uris TEXT,status TEXT,parent_conversation_id TEXT)").unwrap();
        db.execute(
            "INSERT INTO conversation_summaries VALUES(?1,'','[]','CASCADE_RUN_STATUS_RUNNING','')",
            [ID],
        )
        .unwrap();
        assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Busy);
        db.execute(
            "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'",
            [],
        )
        .unwrap();
        for label in ["working", "tool_use"] {
            reviewing_probe.sl.as_mut().unwrap()["agent_state"] = label.into();
            reviewing_probe.now = base + 4999;
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Busy);
            reviewing_probe.now = base + 5000;
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Idle);
            reviewing_probe.sl.as_mut().unwrap()["testEntered"] = (base + 1).into();
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Busy);
            reviewing_probe.sl.as_mut().unwrap()["testEntered"] = 0.into();
            reviewing_probe.wait = Some(working_wait.clone());
            assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Busy);
            reviewing_probe.wait = Some(idle_wait.clone());
        }
        let profiles = dir.path().join("accounts");
        let account = profiles.join("second/profile/antigravity-cli");
        std::fs::create_dir_all(&account).unwrap();
        let other = Connection::open(account.join("conversation_summaries.db")).unwrap();
        other.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY,status TEXT)").unwrap();
        other
            .execute(
                "INSERT INTO conversation_summaries VALUES(?1,'CASCADE_RUN_STATUS_IDLE')",
                [ID],
            )
            .unwrap();
        other
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")
            .unwrap();
        other
            .execute(
                "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING'",
                [],
            )
            .unwrap();
        let multi = Antigravity::with_profiles_root(dir.path(), Some(&profiles));
        for account_id in [Value::Null, "second".into(), "../outside".into()] {
            reviewing_probe.sl.as_mut().unwrap()["account_id"] = account_id;
            assert_eq!(multi.state(&mut reviewing_probe).0, CliState::Busy);
        }
        other
            .execute(
                "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'",
                [],
            )
            .unwrap();
        reviewing_probe.sl.as_mut().unwrap()["account_id"] = "second".into();
        assert_eq!(multi.state(&mut reviewing_probe).0, CliState::Idle);
        db.execute(
            "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING'",
            [],
        )
        .unwrap();
        assert_eq!(multi.state(&mut reviewing_probe).0, CliState::Idle);
        reviewing_probe.sl.as_mut().unwrap()["account_id"] = Value::Null;
        assert_eq!(multi.state(&mut reviewing_probe).0, CliState::Busy);
        db.execute(
            "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'",
            [],
        )
        .unwrap();
        // 模型回合結束與背景子代理是兩件事；狀態列與膠囊都要保留後者。
        let logs = dir
            .path()
            .join("brain")
            .join(ID)
            .join(".system_generated/logs");
        std::fs::create_dir_all(&logs).unwrap();
        let mut parent = String::new();
        for raw in include_str!("testdata/1.5.26-subagent-parent.jsonl")
            .lines()
            .take(4)
        {
            let mut row: Value = serde_json::from_str(raw).unwrap();
            row["created_at"] = jiff::Timestamp::now().to_string().into();
            parent.push_str(&row.to_string());
            parent.push('\n');
        }
        std::fs::write(logs.join("transcript.jsonl"), parent).unwrap();
        assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Background);
        reviewing_probe.sl.as_mut().unwrap()["agent_state"] = "reviewing".into();
        assert_eq!(harness.state(&mut reviewing_probe).0, CliState::Background);
        assert_eq!(
            harness
                .statusline_live(reviewing_probe.sl.as_ref().unwrap(), base)
                .unwrap()
                .status
                .as_deref(),
            Some("background")
        );
        std::fs::remove_file(logs.join("transcript.jsonl")).unwrap();
        // 未列出的 agent_state（error、future_state）：僅於正向主輸入框且狀態列明確時回 Idle／Busy，其餘一律維持 Waiting。
        for unknown_state in ["error", "future_state"] {
            let sl_unknown = serde_json::json!({
                "product": "antigravity",
                "at": base + 4_000,
                "agent_state": unknown_state,
                "conversation_id": ID,
            });
            for (label, wait_case, expected) in [
                (
                    "主輸入框＋工作狀態列",
                    Some(working_wait.clone()),
                    CliState::Busy,
                ),
                (
                    "主輸入框＋閒置狀態列",
                    Some(idle_wait.clone()),
                    CliState::Idle,
                ),
                (
                    "無狀態列主輸入框",
                    Some(plain_box_wait.clone()),
                    CliState::Waiting,
                ),
                (
                    "未錄製面板",
                    Some(unrecorded_other_hint_wait.clone()),
                    CliState::Waiting,
                ),
                (
                    "缺提示列面板",
                    Some(headless_cmd_wait.clone()),
                    CliState::Waiting,
                ),
                (
                    "中途位元組殘片",
                    Some(mid_replay_wait.clone()),
                    CliState::Waiting,
                ),
                ("無畫面", None, CliState::Waiting),
            ] {
                let mut probe = ScriptProbe {
                    created: base,
                    started: base,
                    now: base + 4_000,
                    sl: Some(sl_unknown.clone()),
                    prompt: None,
                    wait: wait_case,
                    open_screen: false,
                    confirm_since: None,
                };
                assert_eq!(
                    harness.state(&mut probe).0,
                    expected,
                    "{unknown_state} 在「{label}」應回 {expected:?}"
                );
            }
        }

        // 無本會話有效 statusLine（None）：僅於正向主輸入框且狀態列明確時回 Idle／Busy，其餘維持 Unknown。
        for (label, wait_case, expected) in [
            (
                "主輸入框＋工作狀態列",
                Some(working_wait.clone()),
                CliState::Busy,
            ),
            (
                "主輸入框＋閒置狀態列",
                Some(idle_wait.clone()),
                CliState::Idle,
            ),
            (
                "無狀態列主輸入框",
                Some(plain_box_wait.clone()),
                CliState::Unknown,
            ),
            (
                "未錄製面板",
                Some(unrecorded_other_hint_wait.clone()),
                CliState::Unknown,
            ),
            (
                "中途位元組殘片",
                Some(mid_replay_wait.clone()),
                CliState::Unknown,
            ),
            ("無畫面", None, CliState::Unknown),
        ] {
            let mut probe = ScriptProbe {
                created: base,
                started: base,
                now: base + 4_000,
                sl: None,
                prompt: None,
                wait: wait_case,
                open_screen: false,
                confirm_since: None,
            };
            assert_eq!(
                harness.state(&mut probe).0,
                expected,
                "無 statusLine 在「{label}」應回 {expected:?}"
            );
        }

        // 3. 讀入真實 ask_question 序列：statusLine 只報 tool_use 且未設 tool_confirmation_pending，
        // 只要畫面存在提問面板就穩定回報 Waiting。
        let ask_rows: Vec<Value> = include_str!("testdata/1.5.26-statusline-question.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        let tool_use_row = ask_rows
            .iter()
            .find(|r| r["agent_state"] == "tool_use")
            .cloned()
            .unwrap();
        assert!(tool_use_row.get("tool_confirmation_pending").is_none());
        let mut sl = tool_use_row;
        sl["at"] = serde_json::json!(base + 2_000);
        let mut ask_probe = ScriptProbe {
            created: base,
            started: base,
            now: base + 2_100,
            sl: Some(sl.clone()),
            prompt: Some(ask_prompt),
            wait: None,
            open_screen: true,
            confirm_since: None,
        };
        assert_eq!(harness.state(&mut ask_probe).0, CliState::Waiting);
        // 終端短暫重畫半幀（prompt=None 但去抖期 open_screen=true）：維持 Waiting 不閃回 Busy。
        ask_probe.prompt = None;
        assert_eq!(harness.state(&mut ask_probe).0, CliState::Waiting);
        // 收到 idle 後立即離開 Waiting。
        sl["agent_state"] = serde_json::json!("idle");
        ask_probe.sl = Some(sl);
        assert_eq!(harness.state(&mut ask_probe).0, CliState::Idle);
    }
    #[test]
    fn incremental_reads_keep_tool_pairing_and_turn_time_from_the_previous_page() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let fixture = include_str!("testdata/1.5.17-tools.jsonl");
        let lines: Vec<&str> = fixture.lines().collect();
        let cursor = (lines[0].len() + lines[1].len() + 2) as u64;
        let mut written = String::new();
        for (i, line) in lines.iter().enumerate() {
            written.push_str(&if i == 3 {
                line.replace("13:59:27Z", "13:59:29Z")
            } else {
                line.to_string()
            });
            written.push('\n');
        }
        let path = harness.path(ID).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, written).unwrap();
        let page = harness
            .read(
                &path,
                transcript::Window::After(cursor),
                &transcript::Limits::default(),
                None,
            )
            .unwrap();
        assert!(page
            .events
            .iter()
            .any(|e| matches!(e,transcript::Event::Result{id,ok:true,..} if id=="step-1-tool-0")));
        assert!(page
            .events
            .iter()
            .any(|e| matches!(e, transcript::Event::Turn { ms: 2000, .. })));
        assert!(!page.events.iter().any(|e| matches!(
            e,
            transcript::Event::User { .. } | transcript::Event::Tool { .. }
        )));
    }

    #[test]
    fn a_long_first_prompt_is_not_mistaken_for_an_unused_session() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let path = harness.path(ID).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let line = serde_json::json!({"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-25T13:56:42Z","content":format!("<USER_REQUEST>\n{}\n</USER_REQUEST>","測".repeat(24000))});
        std::fs::write(&path, format!("{line}\n")).unwrap();
        assert!(harness.head(&path, 0).prompt.is_some());
        assert_eq!(harness.blank(Some(ID), None).unwrap(), false);
    }

    #[test]
    fn history_recovers_when_native_summary_arrives_after_the_transcript() {
        let dir = tempfile::tempdir().unwrap();
        let native =
            crate::native::Native::new(dir.path().join("claude"), dir.path().join("codex"))
                .with_agy_dir(dir.path().join("agy"));
        let store = crate::storage::Store::open(&dir.path().join("data")).unwrap();
        let harness = Antigravity::new(&native.agy_dir);
        let path = harness.path(ID).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, include_str!("testdata/1.5.17-text.jsonl")).unwrap();
        assert!(crate::history::list(&native, &store, "agy", None)
            .unwrap()
            .unwrap()
            .items
            .is_empty());
        let db = Connection::open(native.agy_dir.join("conversation_summaries.db")).unwrap();
        db.execute_batch("CREATE TABLE conversation_summaries (conversation_id TEXT,title TEXT,preview TEXT,workspace_uris TEXT,status TEXT,last_user_input_time TEXT,parent_conversation_id TEXT);").unwrap();
        db.execute("INSERT INTO conversation_summaries VALUES (?1,'','','[\"file:///tmp/agy-project\"]','CASCADE_RUN_STATUS_IDLE','','')",[ID]).unwrap();
        drop(db);
        let items = crate::history::list(&native, &store, "agy", None)
            .unwrap()
            .unwrap()
            .items;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].cwd, "/tmp/agy-project");
        assert_eq!(items[0].prompt.as_deref(), Some("请回复隔离验收文字"));
    }

    /// 摘要庫沒變時，狀態、摘要與標題照上次的答案，不重新開庫（開 WAL 庫本身會讓盯著 -wal 的頁面收到屬性變化）；
    /// 庫寫進新資料後查到新的值；剛改過（一秒之內）的庫不沿用，避免同一個時鐘滴答裡又改了一次卻看不出來。
    #[test]
    fn summary_answers_are_reused_until_the_database_changes() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("conversation_summaries.db");
        let writer = Connection::open(&path).unwrap();
        writer.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE conversation_summaries (conversation_id TEXT,title TEXT,preview TEXT,workspace_uris TEXT,status TEXT,last_user_input_time TEXT,parent_conversation_id TEXT);").unwrap();
        writer.execute("INSERT INTO conversation_summaries VALUES (?1,'标题','原文','[]','CASCADE_RUN_STATUS_RUNNING','','')", [ID]).unwrap();
        // 庫與 WAL 都是兩秒前改的：已經靜下來，答案可以沿用。
        let past = std::time::SystemTime::now() - std::time::Duration::from_secs(2);
        for file in [
            path.clone(),
            path.with_file_name("conversation_summaries.db-wal"),
        ] {
            std::fs::File::options()
                .write(true)
                .open(file)
                .unwrap()
                .set_modified(past)
                .unwrap();
        }
        let harness = Antigravity::new(dir.path());
        let opens = || {
            harness
                .summaries
                .opens
                .load(std::sync::atomic::Ordering::Relaxed)
        };
        for _ in 0..5 {
            assert_eq!(
                harness.summary(ID).unwrap().status,
                "CASCADE_RUN_STATUS_RUNNING"
            );
            assert_eq!(harness.names().unwrap()[ID], "标题");
            assert!(!harness.confirmed_idle(ID, None));
        }
        assert_eq!(opens(), 3, "三種查詢各開一次庫，之後都沿用");
        writer
            .execute(
                "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE', title='新标题'",
                [],
            )
            .unwrap();
        assert_eq!(
            harness.summary(ID).unwrap().status,
            "CASCADE_RUN_STATUS_IDLE"
        );
        assert_eq!(harness.names().unwrap()[ID], "新标题");
        assert!(harness.confirmed_idle(ID, None));
        let before = opens();
        assert_eq!(
            harness.summary(ID).unwrap().status,
            "CASCADE_RUN_STATUS_IDLE"
        );
        assert_eq!(opens(), before + 1, "剛改過的庫每次都重查");
    }

    #[test]
    fn prefers_full_transcript_over_truncated_compact_transcript_with_fallback() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let compact = harness.compact_path(ID).unwrap();
        let full = harness.full_path(ID).unwrap();
        std::fs::create_dir_all(compact.parent().unwrap()).unwrap();
        let truncated = serde_json::json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "前段\n<truncated 7904 bytes>\n後段",
            "truncated_fields": ["content"]
        });
        std::fs::write(&compact, format!("{truncated}\n")).unwrap();
        // 尚未寫出完整檔時可回退讀取精簡版。
        assert_eq!(harness.find(ID, None).as_deref(), Some(compact.as_path()));
        let complete = serde_json::json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "完整無截斷的長回覆內容"
        });
        std::fs::write(&full, format!("{complete}\n")).unwrap();
        // 完整檔存在後一律優先讀取 transcript_full.jsonl。
        assert_eq!(harness.find(ID, None).as_deref(), Some(full.as_path()));
        let page = harness
            .read(
                &full,
                transcript::Window::Tail,
                &transcript::Limits::default(),
                None,
            )
            .unwrap();
        assert!(page.events.iter().any(|e| matches!(
            e,
            transcript::Event::Assistant { text, .. }
            if text == "完整無截斷的長回覆內容" && !text.contains("<truncated")
        )));
    }

    #[test]
    fn history_reads_working_directory_without_writing_native_database() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let db = Connection::open(dir.path().join("conversation_summaries.db")).unwrap();
        db.execute_batch("CREATE TABLE conversation_summaries (conversation_id TEXT,title TEXT,preview TEXT,workspace_uris TEXT,status TEXT,last_user_input_time TEXT,parent_conversation_id TEXT);").unwrap();
        db.execute("INSERT INTO conversation_summaries VALUES (?1,'验收','真实原文','[\"file:///tmp/test%20workspace\"]','CASCADE_RUN_STATUS_IDLE','2026-11-25T13:56:42Z','')",[ID]).unwrap();
        drop(db);
        let path = harness.path(ID).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, include_str!("testdata/1.5.17-text.jsonl")).unwrap();
        let head = harness.head(&path, 0);
        assert_eq!(head.cwd.as_deref(), Some("/tmp/test workspace"));
        assert_eq!(head.prompt.as_deref(), Some("请回复隔离验收文字"));
        assert_eq!(harness.history_files(None).len(), 1);
        assert_eq!(harness.turn_running(&path), Some(false));
        assert_eq!(harness.names().unwrap()[ID], "验收");
        let db = Connection::open(dir.path().join("conversation_summaries.db")).unwrap();
        db.execute("UPDATE conversation_summaries SET preview=''", [])
            .unwrap();
        assert_eq!(
            harness.head(&path, 0).prompt.as_deref(),
            Some("请回复隔离验收文字")
        );
        std::fs::write(&path, "").unwrap();
        assert!(!harness.head(&path, 0).settled);
    }

    #[test]
    fn usage_and_turn_events_compute_model_prices_and_preserve_input_tokens() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let path = harness.path(ID).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let lines = [
            serde_json::json!({
                "step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
                "created_at": "2026-11-26T10:00:00Z",
                "content": "<USER_REQUEST>\n检查价格\n</USER_REQUEST>"
            }),
            serde_json::json!({
                "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                "created_at": "2026-11-26T10:00:05Z",
                "model": "gemini-4-neon-high",
                "input_tokens": 10_000,
                "cache_read_tokens": 200_000,
                "output_tokens": 2_000,
                "content": "完成。"
            }),
        ];
        std::fs::write(&path, format!("{}\n{}\n", lines[0], lines[1])).unwrap();
        // parse::tokens 不應把 input_tokens 減去 cache_read_tokens。
        let parsed = parse::tokens(&lines[1]);
        assert_eq!(
            (parsed.input, parsed.cache_read, parsed.output),
            (10_000, 200_000, 2_000)
        );
        // 單輪 Turn 應算出估算費用（10k×$3 + 200k×$0.15 + 2k×$15 = $0.09）。
        let page = harness
            .read(
                &path,
                transcript::Window::Tail,
                &transcript::Limits::default(),
                None,
            )
            .unwrap();
        let turn = page.events.iter().find_map(|e| match e {
            transcript::Event::Turn { cost, tokens, .. } => Some((*cost, tokens.clone())),
            _ => None,
        });
        let (cost, tokens) = turn.expect("應產出帶費用與用量的 Turn");
        assert!((cost.unwrap() - 0.09).abs() < 1e-6, "cost={cost:?}");
        assert_eq!(tokens.unwrap().tokens.input, 10_000);
        // 用量報表亦應為 Antigravity 填上估算費用。
        let harnesses = crate::harness::Harnesses::new(dir.path(), dir.path()).with_agy(dir.path());
        let shared = usage::Shared::default();
        let report = usage::session_report(
            usage::Zone::Fixed(0),
            &harnesses,
            &[("agy", ID.to_string())],
            1_795_687_205_000,
            &shared,
        );
        assert!(
            (report.total.cost_usd.unwrap() - 0.09).abs() < 1e-6,
            "cost={:?}",
            report.total.cost_usd
        );
        assert_eq!(report.total.tokens.input, 10_000);
        assert_eq!(report.total.tokens.cache_read, 200_000);
        assert!(!report.cost_partial);
    }

    #[test]
    fn statusline_status_reads_model_context_window_usage_and_ignores_foreign_or_empty_reports() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let rows: Vec<Value> = include_str!("testdata/1.5.17-statusline.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();

        // 認證中尚無模型與視窗大小（或夾帶全域預設模型）時不覆蓋既有狀態。
        assert_eq!(harness.statusline_status(&rows[0]), None);
        assert_eq!(
            harness.statusline_status(&serde_json::json!({
                "product": "antigravity",
                "agent_state": "authenticating",
                "model": {
                    "id": "Gemini Carbon (Medium)",
                    "display_name": "Gemini Carbon (Medium)",
                    "effort": "medium"
                }
            })),
            None
        );

        // 啟動參數經 labelled() 移除 --effort 後，defaults 仍直接從模型標籤提取強度。
        let defaults = harness
            .defaults(&[
                "--model".to_owned(),
                "Gemini 4 Neon (Medium)".to_owned(),
                "--mode".to_owned(),
                "plan".to_owned(),
            ])
            .unwrap();
        assert_eq!(defaults.model.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(defaults.effort.as_deref(), Some("medium"));
        assert_eq!(defaults.permission_mode.as_deref(), Some("plan"));

        // 初始化階段已有模型與 1M 視窗，但用量為 0 時不寫入 0 蓋掉紀錄。
        let init = harness.statusline_status(&rows[3]).unwrap();
        assert_eq!(init.model.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(init.model_name.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(init.effort.as_deref(), Some("medium"));
        assert_eq!(init.context_window, Some(1_048_576));
        assert_eq!(init.context_tokens, None);
        assert_eq!(init.context_usage, None);

        // 執行中與閒置的原生回報帶完整模型、視窗大小與上下文組成。
        let live = harness.statusline_status(&rows[16]).unwrap();
        assert_eq!(live.model.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(live.model_name.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(live.effort.as_deref(), Some("medium"));
        assert_eq!(live.context_tokens, Some(13_679));
        assert_eq!(live.context_window, Some(1_048_576));
        assert_eq!(
            live.context_usage,
            Some(crate::transcript::ContextUsage {
                input: 100,
                cache_read: 0,
                cache_write: 0,
                output: 15,
            })
        );

        // 經 statusline::pick 保存後的格式（含 effort.level、permission_mode、quota）同樣可完整讀取。
        let picked = statusline::pick(&serde_json::json!({
            "product": "antigravity",
            "cycle_mode": "auto",
            "model": {
                "id": "Gemini 4 Neon (High)",
                "display_name": "Gemini 4 Neon (High)",
                "effort": "high"
            },
            "context_window": {
                "total_input_tokens": 460_522,
                "context_window_size": 1_048_576,
                "current_usage": {
                    "input_tokens": 2_411,
                    "cache_read_input_tokens": 434_814,
                    "cache_creation_input_tokens": 0,
                    "output_tokens": 3_047
                }
            },
            "quota": {
                "gemini-5h": { "remaining_fraction": 0.8, "reset_in_seconds": 3600 }
            }
        }));
        let parsed = harness.statusline_status(&picked).unwrap();
        assert_eq!(parsed.model.as_deref(), Some("Gemini 4 Neon (High)"));
        assert_eq!(parsed.model_name.as_deref(), Some("Gemini 4 Neon (High)"));
        assert_eq!(parsed.effort.as_deref(), Some("high"));
        assert_eq!(parsed.permission_mode.as_deref(), Some("auto"));
        assert_eq!(parsed.context_tokens, Some(460_522));
        assert_eq!(parsed.context_window, Some(1_048_576));
        assert_eq!(
            parsed.context_usage,
            Some(crate::transcript::ContextUsage {
                input: 2_411,
                cache_read: 434_814,
                cache_write: 0,
                output: 3_047,
            })
        );
        assert_eq!(parsed.limits.as_ref().map(Vec::len), Some(1));

        // 沒有 total_input_tokens 時回退以 current_usage 的輸入總和計算。
        let fallback_tokens = harness
            .statusline_status(&serde_json::json!({
                "product": "antigravity",
                "context_window": {
                    "context_window_size": 1_048_576,
                    "current_usage": {
                        "input_tokens": 1_200,
                        "cache_read_input_tokens": 30_000,
                        "cache_creation_input_tokens": 800,
                        "output_tokens": 50
                    }
                }
            }))
            .unwrap();
        assert_eq!(fallback_tokens.context_tokens, Some(32_000));
        assert_eq!(fallback_tokens.context_window, Some(1_048_576));

        // 非 antigravity（例如 Claude Code）的 statusLine 一律忽略。
        let foreign = serde_json::json!({
            "model": { "id": "claude-opus-5-5", "display_name": "Opus 5.5" },
            "context_window": { "total_input_tokens": 50_000, "context_window_size": 1_000_000 }
        });
        assert_eq!(harness.statusline_status(&foreign), None);
    }

    #[test]
    fn profile_summary_db_resolves_titles_and_cwd_with_shared_brain() {
        let dir = tempfile::tempdir().unwrap();
        let default_agy = dir.path().join("home/.gemini/antigravity-cli");
        let profiles_root = dir.path().join("data/accounts/agy");
        let profile_agy = profiles_root.join("acct-1/profile/antigravity-cli");
        std::fs::create_dir_all(default_agy.join("brain")).unwrap();
        std::fs::create_dir_all(&profile_agy).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(default_agy.join("brain"), profile_agy.join("brain")).unwrap();
        // 模擬獨立設定檔目錄透過共用符號連結寫入對話紀錄。
        let log_dir = profile_agy
            .join("brain")
            .join(ID)
            .join(".system_generated/logs");
        std::fs::create_dir_all(&log_dir).unwrap();
        std::fs::write(log_dir.join("transcript_full.jsonl"), "{}\n").unwrap();

        let db_path = profile_agy.join("conversation_summaries.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, workspace_uris TEXT, status TEXT, parent_conversation_id TEXT)",
            [],
        )
        .unwrap();
        let project = dir.path().join("workspace");
        std::fs::create_dir_all(&project).unwrap();
        let uri = reqwest::Url::from_file_path(&project).unwrap().to_string();
        conn.execute(
            "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, ?4, 'idle', '')",
            rusqlite::params![
                ID,
                "来自独立配置目录的会话标题",
                "来自独立配置目录的首句预览",
                serde_json::json!([uri]).to_string()
            ],
        )
        .unwrap();
        drop(conn);

        let harness = Antigravity::with_profiles_root(&default_agy, Some(&profiles_root));
        let summary = harness
            .summary(ID)
            .expect("应读取独立配置目录中的摘要数据库");
        assert_eq!(summary.prompt, "来自独立配置目录的首句预览");
        assert_eq!(
            summary.cwd().as_deref(),
            Some(project.to_string_lossy().as_ref())
        );
        let names = harness.names().expect("应读出独立配置目录中的标题清单");
        assert_eq!(
            names.get(ID).map(String::as_str),
            Some("来自独立配置目录的会话标题")
        );
        assert!(harness.find(ID, None).is_some());
    }

    #[test]
    fn byte_prefiltered_rounds_and_usage_lines_preserve_exact_semantics() {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let logs = dir
            .path()
            .join("brain")
            .join(ID)
            .join(".system_generated/logs");
        std::fs::create_dir_all(&logs).unwrap();
        let transcript = logs.join("transcript_full.jsonl");

        let rows = [
            serde_json::json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-11T02:23:06Z",
                "content": "<USER_REQUEST>\n第一轮提问\n</USER_REQUEST>"
            }),
            // 非 USER_EXPLICIT 或不含 <USER_REQUEST> 封套的 USER_INPUT 不計入輪次。
            serde_json::json!({
                "step_index": 1,
                "source": "SYSTEM",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-11T02:23:06Z",
                "content": "<USER_REQUEST>\n系统注入\n</USER_REQUEST>"
            }),
            // 工具結果文字中同時出現 USER_INPUT 與 PLANNER_RESPONSE 字樣：預篩通過後仍由 JSON 結構精確排除。
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-11T02:23:07Z",
                "input_tokens": 999,
                "output_tokens": 999,
                "content": "grep matched USER_INPUT and PLANNER_RESPONSE in <USER_REQUEST>\ntext\n</USER_REQUEST>"
            }),
            // 未完成（非 DONE）的 PLANNER_RESPONSE 不計入用量。
            serde_json::json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "IN_PROGRESS",
                "created_at": "2026-12-11T02:23:07Z",
                "model": "gemini-3.1-pro-low",
                "input_tokens": 500,
                "output_tokens": 100,
                "content": "streaming"
            }),
            serde_json::json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-11T02:23:08Z",
                "model": "gemini-3.1-pro-low",
                "input_tokens": 120,
                "cache_read_tokens": 30,
                "output_tokens": 45,
                "content": "第一轮回答"
            }),
            serde_json::json!({
                "step_index": 5,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-11T02:23:10Z",
                "content": "<USER_REQUEST>\n第二轮提问\n</USER_REQUEST>"
            }),
        ];

        let mut text = String::new();
        let mut expected_offsets = Vec::new();
        let mut lines = Lines::default();
        for (idx, row) in rows.iter().enumerate() {
            let offset = text.len() as u64;
            let encoded = serde_json::to_string(row).unwrap();
            if idx == 0 || idx == 5 {
                expected_offsets.push(offset);
            }
            harness.rounds_line(&mut lines, offset, encoded.as_bytes());
            text.push_str(&encoded);
            text.push('\n');
        }
        std::fs::write(&transcript, &text).unwrap();

        let _ = crate::rewinds::scan(&transcript, &|l, off, raw| harness.rounds_line(l, off, raw))
            .unwrap();
        assert_eq!(
            crate::rewinds::round_starts(&transcript, u64::MAX, &[]),
            expected_offsets
        );

        let harnesses = crate::harness::Harnesses::new(dir.path(), dir.path()).with_agy(dir.path());
        let shared = usage::Shared::default();
        let report = usage::session_report(
            usage::Zone::Fixed(0),
            &harnesses,
            &[("agy", ID.to_string())],
            1_797_000_000_000,
            &shared,
        );
        assert_eq!(report.total.tokens.input, 120);
        assert_eq!(report.total.tokens.cache_read, 30);
        assert_eq!(report.total.tokens.output, 45);
    }

    #[test]
    fn unreadable_or_unflushed_question_panel_reports_waiting_under_tool_use_without_flickering_working_frames(
    ) {
        let dir = tempfile::tempdir().unwrap();
        let harness = Antigravity::new(dir.path());
        let make_wait = |bytes: &[u8], rows: usize, cols: usize| {
            let mut s = crate::startup::Screen::new(rows, cols);
            s.feed(bytes);
            let region = prompt::wait_region(&s.lines()).unwrap();
            crate::approvals::ScreenWait::new(region, cols, prompt::RAW_KEYS)
        };
        let sl = serde_json::json!({
            "product": "antigravity",
            "at": 2_000,
            "agent_state": "tool_use",
            "conversation_id": ID,
        });

        // 1. 實錄 1.6.4 收合提問面板在尚未建出結構化卡片（prompt == None）且無 tool_confirmation_pending 時必須回報 Waiting。
        let collapsed_wait = make_wait(
            include_bytes!("testdata/1.6.4-question-zh-long.bin"),
            22,
            48,
        );
        let mut probe = ScriptProbe {
            created: 1_000,
            started: 1_000,
            now: 2_500,
            sl: Some(sl.clone()),
            prompt: None,
            wait: Some(collapsed_wait),
            open_screen: false,
            confirm_since: None,
        };
        assert_eq!(harness.state(&mut probe).0, CliState::Waiting);

        // 2. 讀不出選項但底部有提示列，或狀態列帶 needs you 且非主輸入框時，均回報 Waiting。
        for raw in [
            "Question\r\n────────────────────────────────────────\r\nCustom broken options\r\n  ↑/↓ Navigate · enter Select · esc Skip\r\n",
            "Unparsed custom prompt\r\nesc to cancel       ⚑ 1 needs you · alt+[ agents\r\n",
        ] {
            probe.wait = Some(make_wait(raw.as_bytes(), 22, 60));
            assert_eq!(harness.state(&mut probe).0, CliState::Waiting, "{raw}");
        }

        // 3. 一般工作中的重畫半幀（既非主輸入框、也無底部提示列或 needs you）維持 Busy，不因「不是主輸入框」而閃動成 Waiting。
        for working_half_frame in [
            "● Running command...\r\n  ⎿  compiling crate 12/40\r\n",
            "⣻ Generating response...\r\nesc to cancel               Gemini 4 Neon · high\r\n",
        ] {
            probe.wait = Some(make_wait(working_half_frame.as_bytes(), 22, 60));
            assert_eq!(
                harness.state(&mut probe).0,
                CliState::Busy,
                "{working_half_frame}"
            );
        }
    }
}
