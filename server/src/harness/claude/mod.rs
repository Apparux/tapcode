//! Claude Code 的紀錄外掛。
//!
//! - 對話：`<設定目錄>/projects/<工作目錄編碼>/<對話 ID>.jsonl`，一行一筆；解析見 `parse.rs`，回退（/rewind）
//!   丟掉的分支不顯示（`rewinds.rs`）。
//! - 程序登記：`<設定目錄>/sessions/<pid>.json`，寫著程序現在的對話與狀態（idle、busy、waiting、shell）。
//! - 子代理：`<對話>/subagents/agent-<id>.jsonl`（`subagents.rs`）；用量：assistant 行的 usage（`usage.rs`）。
//! - 圖片：依紀錄行的 uuid 找（`images.rs`）；歷史：專案目錄底下的逐字稿（`history.rs`）。

pub mod auth;
pub mod census;
pub mod cli;
pub mod current;
pub mod history;
pub mod images;
pub mod launch;
pub mod limits;
pub mod models;
pub mod parse;
mod plugin_commands;
pub mod probe;
pub mod rewinds;
pub mod startup;
pub mod subagents;
pub mod usage;

use super::{
    compact::{CompactCache, ScanLimits},
    About, CliDetail, CompactSummary, Harness, Head, ImageRequest, Kinds, LimitHit, Live, Probe,
    Watch, ABILITIES,
};
use crate::{
    follow::Targets,
    images::Image,
    native::{encode_cwd, session_uuid},
    queue::CliState,
    rewinds::Lines,
    subagents::{valid_id, Subagent},
    transcript::{Background, Limits, LineParser, Page, Paused, Window},
    usage::{Clock, Found, Source},
};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{self, BufReader},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// Claude Code 2.1 的程序登記（`sessions/<pid>.json`）中與綁定相關的欄位。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Registry {
    pub session_id: Option<String>,
    pub status: Option<String>,
    pub status_at: Option<u64>,
    pub started_at: Option<u64>,
}

/// 這個 pid 現在是不是 claude 程序。舊登記的 pid 可能已經被別的程式重用；
/// 若重用的是新的 claude 程序，它會覆寫同名的登記檔。
fn claude_alive(pid: u32) -> bool {
    crate::system::name(pid).is_some_and(|name| name == "claude")
}

pub struct Claude {
    /// 設定目錄（`CLAUDE_CONFIG_DIR` 或 `~/.claude`）。
    dir: PathBuf,
    /// 已找到的逐字稿位置（對話 ID → 檔案）。
    paths: Mutex<HashMap<String, PathBuf>>,
    subagents: subagents::Cache,
    images: images::Lookup,
    compact: CompactCache,
}

impl Claude {
    pub fn new(dir: &Path) -> Self {
        Self {
            dir: dir.to_path_buf(),
            paths: Mutex::new(HashMap::new()),
            subagents: subagents::Cache::default(),
            images: images::Lookup::default(),
            compact: CompactCache::default(),
        }
    }

    /// 逐字稿放在這底下，一個工作目錄一個資料夾（名稱見 `native::encode_cwd`）。
    pub fn projects_dir(&self) -> PathBuf {
        self.dir.join("projects")
    }

    /// 某個程序的登記檔（`sessions/<pid>.json`）。
    pub fn registry_path(&self, pid: u32) -> PathBuf {
        self.dir.join("sessions").join(format!("{pid}.json"))
    }

    /// 讀取執行中 Claude Code 的程序登記；檔案可能在程序結束後殘留，由呼叫端判斷是否過期（見 `own_registry`）。
    pub fn registry(&self, pid: u32) -> Option<Registry> {
        let path = self.registry_path(pid);
        let file = File::open(path).ok()?;
        if file.metadata().ok()?.len() > 256 * 1024 {
            return None;
        }
        let value: Value = serde_json::from_reader(BufReader::new(file)).ok()?;
        if value["pid"]
            .as_u64()
            .is_some_and(|found| found != u64::from(pid))
        {
            return None;
        }
        Some(Registry {
            session_id: value["sessionId"].as_str().and_then(session_uuid),
            status: value["status"]
                .as_str()
                .map(str::trim)
                .filter(|status| !status.is_empty())
                .map(|status| status.chars().take(40).collect()),
            status_at: value["statusUpdatedAt"].as_u64(),
            started_at: value["startedAt"].as_u64(),
        })
    }

    /// 同一段對話在別的程序裡的登記（例如同時開在 codeg 或另一個終端機）：只算還在跑的 claude 程序。
    pub fn session_registries(&self, session_id: &str, except: u32) -> Vec<Registry> {
        self.registries_of(session_id, except, claude_alive)
    }

    fn registries_of(
        &self,
        session_id: &str,
        except: u32,
        alive: impl Fn(u32) -> bool,
    ) -> Vec<Registry> {
        let Ok(entries) = std::fs::read_dir(self.dir.join("sessions")) else {
            return Vec::new();
        };
        entries
            .filter_map(|entry| {
                let name = entry.ok()?.file_name();
                let pid: u32 = name.to_str()?.strip_suffix(".json")?.parse().ok()?;
                (pid != except && alive(pid)).then_some(pid)
            })
            .filter_map(|pid| self.registry(pid))
            .filter(|registry| registry.session_id.as_deref() == Some(session_id))
            .collect()
    }

    /// 這個會話自己的程序登記：開始的時間要跟會話差不多（比會話早很多的是上一個用同一個 pid 的程序留下的）。
    fn own_registry(&self, pid: u32, created_at: u64) -> Option<Registry> {
        self.registry(pid).filter(|registry| {
            registry
                .started_at
                .is_none_or(|started| started.saturating_add(10_000) >= created_at)
        })
    }

    /// 依存活程序的登記（`sessions/<pid>.json`）判斷該逐字稿所屬主對話此刻是忙碌或閒置。
    fn registry_state_for_transcript(
        &self,
        path: &Path,
        alive: impl Fn(u32) -> bool,
    ) -> subagents::RegistryState {
        let Some(session_id) = path
            .file_stem()
            .and_then(|stem| stem.to_str())
            .and_then(session_uuid)
        else {
            return subagents::RegistryState::Unknown;
        };
        let registries = self.registries_of(&session_id, 0, alive);
        if registries.is_empty() {
            return subagents::RegistryState::Unknown;
        }
        let is_busy =
            |registry: &Registry| matches!(registry.status.as_deref(), Some("busy" | "waiting"));
        if registries.iter().any(is_busy) {
            let started_at = registries
                .iter()
                .filter(|registry| is_busy(registry))
                .filter_map(|registry| registry.started_at)
                .min();
            subagents::RegistryState::Busy { started_at }
        } else if registries
            .iter()
            .any(|registry| matches!(registry.status.as_deref(), Some("idle" | "shell")))
        {
            subagents::RegistryState::Idle
        } else {
            subagents::RegistryState::Unknown
        }
    }

    /// 在 `projects/*/<id>.jsonl` 中尋找逐字稿；先看專案目錄，找到後記在記憶體。
    fn locate(&self, agent_session_id: &str, cwd: Option<&str>) -> Option<PathBuf> {
        let id = session_uuid(agent_session_id)?;
        if let Some(path) = self.paths.lock().unwrap().get(&id) {
            if path.is_file() {
                return Some(path.clone());
            }
        }
        let name = format!("{id}.jsonl");
        let projects = self.projects_dir();
        let found = cwd
            .map(|cwd| projects.join(encode_cwd(cwd)).join(&name))
            .filter(|path| path.is_file())
            .or_else(|| {
                fs::read_dir(&projects)
                    .ok()?
                    .flatten()
                    .map(|entry| entry.path().join(&name))
                    .find(|path| path.is_file())
            })?;
        let mut paths = self.paths.lock().unwrap();
        if paths.len() >= 1024 {
            paths.clear();
        }
        paths.insert(id, found.clone());
        Some(found)
    }
}

impl Harness for Claude {
    fn id(&self) -> &'static str {
        "claude"
    }

    fn about(&self) -> About {
        // 改為外掛時，以 2.1.308、2.1.310 寫入的真實紀錄逐位元組比對過；v2 依 2.1.310 的體檢補上四種紀錄，
        // v3 補上模型中途回退，v4 不再截掉消息裡沒閉合的 <system-reminder> 之後的字，v5 工作中插入的消息
        // 附的圖顯示成縮圖，v6 照游標往後讀、往前分頁時也補上沒寫結束的那一輪（網頁與 App 手上少收尾列的
        // 對話，照新的版本號整份重讀）。只把種類加進 census.rs 的略過清單時讀取方式不變，不加版本（加版本時網頁
        // 會整份重讀）。2.1.321 以真實子代理紀錄核對對話與用量，新增的兩種內部紀錄只補上略過原因。v11 只改子代理
        // 清單的完成與逾時判斷，雖未更動對話事件格式，仍遞增版本號以納入發佈變更紀錄並讓連線中的用戶端重新讀取。
        About {
            version: 14,
            checked: "2.1.354",
            abilities: ABILITIES,
            changes: &[
                (
                    14,
                    "粘贴多段内容时不再混在一起，长消息读取更快，保留原有换行；粘贴的命令或通知按原文显示为消息",
                ),
                (
                    13,
                    "Claude Code 2.1.321 起粘贴的消息按原文显示，不再显示「<pasted_content>」标签，团队通知可正确识别",
                ),
                (12,"按当前请求统计上下文占用，并识别模型的实际上下文大小"),
                (
                    11,
                    "正在输出工具调用或等待模型响应的子代理保持为进行中，因额度或错误中止的子代理显示为中断",
                ),
                (10, "识别并显示定时任务触发提示（system / scheduled_task_fire）"),
                (9, "按工具调用与结束原因标记过程旁白与最终回复，避免过程说明混入结果输出"),
                (8, "上下文压缩后显示压缩后的用量，清除压缩前的用量明细"),
                (7, "团队记录保留回复全文，超长内容标记截断；会话显示规则保持不变"),
                (
                    6,
                    "未记录本轮结束的对话（例如通过 SDK 运行的会话），在接收新消息或向前翻页时同样显示上一轮的收尾",
                ),
                (5, "工作中插入的消息附带的图片显示为缩略图，不再只显示文件路径"),
                (4, "消息里贴进「<system-reminder>」这样的字样时，后面的文字不再被截掉"),
                (3, "显示模型中途回退（从一个模型切换到另一个）"),
                (
                    2,
                    "显示模型拒绝回答且未切换模型的提示；略过自动模式说明、审批 hook 的决定与后台任务状态",
                ),
                (
                    1,
                    "改为外挂：对话、子代理、用量、额度、图片、历史对话与回退的读取集中于此目录",
                ),
            ],
        }
    }

    fn census(
        &self,
        line: &serde_json::Value,
        version: &mut Option<String>,
        add: &mut dyn FnMut(String),
    ) {
        census::census(line, version, add);
    }

    fn kinds(&self) -> Kinds {
        census::KINDS
    }

    fn statusline_limits(&self, value: &serde_json::Value) -> Vec<crate::transcript::Limit> {
        if value["product"].is_null() {
            crate::statusline::limits(&value["rate_limits"])
        } else {
            Vec::new()
        }
    }

    fn statusline_status(&self, value: &Value) -> Option<crate::transcript::Status> {
        if !value["product"].is_null() {
            return None;
        }
        let context = &value["context_window"];
        let usage = &context["current_usage"];
        let parts = usage.is_object().then(|| crate::transcript::ContextUsage {
            input: usage["input_tokens"].as_u64().unwrap_or(0),
            cache_read: usage["cache_read_input_tokens"].as_u64().unwrap_or(0),
            cache_write: usage["cache_creation_input_tokens"].as_u64().unwrap_or(0),
            output: usage["output_tokens"].as_u64().unwrap_or(0),
        });
        let limits = self.statusline_limits(value);
        let status = crate::transcript::Status {
            model: value["model"]["id"].as_str().map(String::from),
            model_name: value["model"]["display_name"].as_str().map(String::from),
            effort: value["effort"]["level"].as_str().map(String::from),
            context_tokens: parts
                .as_ref()
                .map(|p| {
                    p.input
                        .saturating_add(p.cache_read)
                        .saturating_add(p.cache_write)
                })
                .filter(|n| *n > 0)
                .or_else(|| {
                    let size = context["context_window_size"].as_u64().filter(|n| *n > 0)?;
                    if let Some(p) = context["used_percentage"]
                        .as_f64()
                        .filter(|p| p.is_finite() && *p >= 0.0)
                    {
                        return (p > 0.0).then(|| (p * size as f64 / 100.0).round() as u64);
                    }
                    context["total_input_tokens"]
                        .as_u64()
                        .filter(|n| *n > 0 && *n <= size)
                }),
            context_window: context["context_window_size"]
                .as_u64()
                .filter(|size| *size > 0),
            context_usage: parts,
            limits: (!limits.is_empty()).then_some(limits),
            ..Default::default()
        };
        (status != crate::transcript::Status::default()).then_some(status)
    }

    fn roots(&self) -> Vec<PathBuf> {
        vec![self.projects_dir()]
    }

    fn forget(&self) {
        crate::transcript::clear_shared_cache();
        self.paths.lock().unwrap().clear();
        self.subagents.clear();
        self.images.clear();
        self.compact.clear();
    }

    fn find(&self, conversation: &str, cwd: Option<&str>) -> Option<PathBuf> {
        self.locate(conversation, cwd)
    }

    fn expected(&self, conversation: &str, cwd: Option<&str>) -> Option<PathBuf> {
        Some(
            self.projects_dir()
                .join(encode_cwd(cwd?))
                .join(format!("{conversation}.jsonl")),
        )
    }

    fn files(&self) -> Vec<Found> {
        usage::files(&self.dir)
    }

    fn history_files(&self, project: Option<&str>) -> Vec<(PathBuf, String)> {
        history::files(&self.projects_dir(), project)
    }

    fn head(&self, path: &Path, len: u64) -> Head {
        history::head(path, len)
    }

    fn titled(&self) -> bool {
        true
    }

    fn recent_cwds(&self) -> Vec<(String, u64)> {
        history::recent_cwds(&self.projects_dir())
    }

    fn live(&self, pid: u32, created_at: u64) -> Option<Live> {
        let registry = self.own_registry(pid, created_at)?;
        Some(Live {
            conversation: registry.session_id,
            path: None,
            status: registry.status,
            status_at: registry.status_at,
        })
    }

    fn tracks_state(&self) -> bool {
        true
    }

    fn state(&self, probe: &mut dyn Probe) -> (CliState, CliDetail) {
        let mut detail = CliDetail::default();
        let pid = probe.pid();
        let own = self.own_registry(pid, probe.created_at());
        // 還沒有程序登記：CLI 還在啟動。停在啟動時的選擇畫面（信任這個資料夾⋯）就是在等你選，
        // 這時貼進去的訊息會被畫面吃掉（見 startup.rs）。
        let startup = match own {
            Some(_) => {
                probe.registered();
                None
            }
            None => probe.startup_prompt(),
        };
        if let Some(prompt) = startup {
            detail.prompt = Some(prompt);
            return (CliState::Waiting, detail);
        }
        let state = match own.as_ref().and_then(|registry| registry.status.as_deref()) {
            Some("idle") => CliState::Idle,
            // 模型閒著、只剩背景命令在跑（例如開著的開發伺服器，2.1.300 起）：照 CLI 自己的
            // 判斷算空著，不然背景開著伺服器就一直「工作中」，排隊的訊息也送不出去。
            Some("shell") => {
                detail.shells = true;
                CliState::Idle
            }
            Some("busy") => CliState::Busy,
            Some("waiting") => CliState::Waiting,
            // 認不得的狀態不當成「等你」：琥珀色只留給真的卡在你身上的會話。
            _ => CliState::Unknown,
        };
        // 同一段對話也可能正在別處跑（例如 codeg，或另一個終端機的 claude --resume）：
        // 這裡的程序閒著，但對話在忙，送出的訊息要排隊，不能直接插進那一輪。
        let session = own
            .and_then(|registry| registry.session_id)
            .or_else(|| probe.bound());
        let elsewhere = state != CliState::Waiting
            && session.as_deref().is_some_and(|session| {
                self.session_registries(session, pid)
                    .iter()
                    .any(|other| matches!(other.status.as_deref(), Some("busy" | "waiting")))
            });
        let state = if elsewhere {
            CliState::Busy
        } else if state == CliState::Busy {
            // Claude Code 把在跑的子代理也算成忙：這一輪可能已經停下來等它們。
            match session.and_then(|session| probe.paused(&session)) {
                Some(paused) => {
                    detail.agents = paused.agents;
                    detail.workflows = paused.workflows;
                    CliState::Background
                }
                None => CliState::Busy,
            }
        } else {
            state
        };
        (state, detail)
    }

    fn paused(&self, path: &Path) -> Option<Paused> {
        parse::paused(path)
    }

    fn backgrounds(&self, path: &Path) -> Vec<Background> {
        parse::backgrounds(path)
    }

    fn watch(&self, watch: &Watch, targets: &mut Targets) -> Option<String> {
        // 執行中的程序：盯它的登記（忙閒、/clear 後換的對話），對話照登記的為準。
        let mut bound = watch.conversation.map(String::from);
        if let Some(pid) = watch.pid.filter(|_| watch.running) {
            targets.file(self.registry_path(pid));
            if let Some(registry) = self.own_registry(pid, watch.created_at) {
                bound = registry.session_id.or(bound);
            }
        }
        let bound = bound?;
        // 紀錄檔（還沒建立時它會出現的位置）與子代理的紀錄。
        if let Some(path) = self
            .find(&bound, watch.cwd)
            .or_else(|| self.expected(&bound, watch.cwd))
        {
            targets.folder(subagents::folder(&path));
            targets.file(path);
        }
        Some(bound)
    }

    fn parser(&self, cwd: Option<String>) -> Box<dyn LineParser> {
        Box::new(parse::Parser::new(cwd))
    }

    fn read(
        &self,
        path: &Path,
        window: Window,
        limits: &Limits,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        parse::read(path, window, limits, cwd)
    }

    fn rounds_line(&self, lines: &mut Lines, offset: u64, raw: &[u8]) {
        rewinds::line(lines, offset, raw);
    }

    fn blank(&self, conversation: Option<&str>, cwd: Option<&str>) -> io::Result<bool> {
        let Some(conversation) = conversation else {
            return Ok(true);
        };
        match self.find(conversation, cwd) {
            None => Ok(true),
            Some(path) => Ok(!rewinds::has_prompt(&path)?),
        }
    }

    fn cwds(&self, path: &Path) -> Vec<PathBuf> {
        parse::cwds(path)
    }

    fn cwd_at(&self, path: &Path, anchor: &str) -> Option<PathBuf> {
        parse::cwd_of(path, anchor)
    }

    fn image(&self, path: &Path, request: &ImageRequest) -> Option<Image> {
        match request.src {
            Some(src) => self
                .images
                .markdown(path, request.anchor, src, request.project),
            None => self.images.get(
                path,
                request.anchor,
                request.tool,
                request.index,
                request.project,
            ),
        }
    }

    fn subagents(&self, path: &Path, live: bool) -> Vec<Subagent> {
        let registry = if live {
            self.registry_state_for_transcript(path, claude_alive)
        } else {
            subagents::RegistryState::Unknown
        };
        self.subagents.list_with(path, live, registry)
    }

    fn subagent(
        &self,
        path: &Path,
        id: &str,
        window: Window,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        subagents::read(path, id, window, cwd)
    }

    fn subagent_file(&self, path: &Path, id: &str) -> Option<PathBuf> {
        valid_id(id).then(|| subagents::folder(path).join(format!("agent-{id}.jsonl")))
    }

    fn usage_wanted(&self, prefix: &[u8]) -> bool {
        usage::wanted(prefix)
    }

    fn usage_line(&self, source: &mut Source, line: &[u8], fallback: u64, clock: &mut Clock) {
        usage::line(source, line, fallback, clock);
    }

    fn quota_record_root(&self) -> Option<PathBuf> {
        Some(self.projects_dir())
    }

    fn limit_hits(&self, path: &Path, len: u64) -> Vec<LimitHit> {
        limits::hits(path, len)
    }

    fn latest_compact_summary(&self, path: &Path) -> CompactSummary {
        parse::latest_compact_summary(path, &self.compact, ScanLimits::default())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn context_measures_current_input_not_lifetime_usage() {
        use super::{Claude, Harness};
        let c = Claude::new(std::path::Path::new("/unused"));
        let mut ctx = serde_json::json!({"total_input_tokens":900000,"context_window_size":200000,"used_percentage":12.5,"current_usage":{"input_tokens":100,"cache_read_input_tokens":400,"cache_creation_input_tokens":16}});
        let used = |ctx: &serde_json::Value| {
            c.statusline_status(&serde_json::json!({"context_window":ctx}))
                .unwrap()
                .context_tokens
        };
        assert_eq!(used(&ctx), Some(516));
        ctx["current_usage"] = serde_json::json!({});
        assert_eq!(used(&ctx), Some(25000));
        ctx["used_percentage"] = 0.into();
        assert_eq!(used(&ctx), None);
        ctx["total_input_tokens"] = 100.into();
        assert_eq!(used(&ctx), None);
        ctx.as_object_mut().unwrap().remove("used_percentage");
        assert_eq!(used(&ctx), Some(100));
    }

    use super::*;

    const ID: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
    const OTHER: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";

    #[test]
    fn finds_the_same_conversation_running_in_other_live_processes() {
        let directory = tempfile::tempdir().unwrap();
        let claude = Claude::new(&directory.path().join("claude"));
        let sessions = claude.dir.join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        let write = |pid: u32, id: &str, status: &str| {
            fs::write(
                sessions.join(format!("{pid}.json")),
                format!(r#"{{"pid":{pid},"sessionId":"{id}","status":"{status}"}}"#),
            )
            .unwrap();
        };
        // 1 與 2 還在跑；3 已經結束，留下舊登記。
        write(1, ID, "idle");
        write(2, ID, "busy");
        write(3, ID, "busy");
        let statuses = |except: u32| {
            claude
                .registries_of(ID, except, |pid| pid != 3)
                .into_iter()
                .map(|registry| registry.status)
                .collect::<Vec<_>>()
        };
        // 排除自己；已經不在的程序不算。
        assert_eq!(statuses(1), [Some("busy".to_string())]);
        assert_eq!(statuses(2), [Some("idle".to_string())]);
        // 別的對話不算。
        write(1, OTHER, "busy");
        assert!(statuses(2).is_empty());
    }

    #[test]
    fn registry_and_locate_read_the_config_directory() {
        let directory = tempfile::tempdir().unwrap();
        let claude = Claude::new(&directory.path().join("claude"));
        let sessions = claude.dir.join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::write(
            sessions.join("4242.json"),
            format!(r#"{{"pid":4242,"sessionId":"{ID}","status":"busy","statusUpdatedAt":1700000000123,"startedAt":1700000000000}}"#),
        )
        .unwrap();
        fs::write(sessions.join("4343.json"), r#"{"pid":1,"sessionId":"x"}"#).unwrap();
        assert_eq!(
            claude.registry(4242),
            Some(Registry {
                session_id: Some(ID.into()),
                status: Some("busy".into()),
                status_at: Some(1_700_000_000_123),
                started_at: Some(1_700_000_000_000),
            })
        );
        assert_eq!(claude.registry(4343), None, "PID 不符的登記不採用");
        assert_eq!(claude.registry(4444), None);

        let elsewhere = claude.projects_dir().join("-somewhere-else");
        fs::create_dir_all(&elsewhere).unwrap();
        fs::write(elsewhere.join(format!("{ID}.jsonl")), "{}\n").unwrap();
        assert_eq!(
            claude.find(ID, Some("/project")),
            Some(elsewhere.join(format!("{ID}.jsonl")))
        );
        assert_eq!(claude.find(OTHER, None), None);
        assert_eq!(claude.find("../../etc/passwd", None), None);
    }

    #[test]
    fn registry_state_reads_busy_idle_and_ignores_dead_processes() {
        let directory = tempfile::tempdir().unwrap();
        let claude = Claude::new(&directory.path().join("claude"));
        let sessions = claude.dir.join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        let transcript = claude
            .projects_dir()
            .join("-work-app")
            .join(format!("{ID}.jsonl"));
        fs::create_dir_all(transcript.parent().unwrap()).unwrap();
        fs::write(&transcript, "").unwrap();

        // 無任何登記時為 Unknown。
        assert_eq!(
            claude.registry_state_for_transcript(&transcript, |_| true),
            subagents::RegistryState::Unknown
        );

        // 只有已結束的程序留下 busy 登記時不採用，仍為 Unknown。
        fs::write(
            sessions.join("1001.json"),
            format!(
                r#"{{"pid":1001,"sessionId":"{ID}","status":"busy","startedAt":1700000000000}}"#
            ),
        )
        .unwrap();
        assert_eq!(
            claude.registry_state_for_transcript(&transcript, |pid| pid != 1001),
            subagents::RegistryState::Unknown
        );

        // 存活程序登記為 idle 或 shell 時為 Idle。
        fs::write(
            sessions.join("1002.json"),
            format!(
                r#"{{"pid":1002,"sessionId":"{ID}","status":"idle","startedAt":1700000010000}}"#
            ),
        )
        .unwrap();
        assert_eq!(
            claude.registry_state_for_transcript(&transcript, |pid| pid == 1002),
            subagents::RegistryState::Idle
        );

        // 存活程序登記為 busy 時回傳 Busy 與最早啟動時刻。
        fs::write(
            sessions.join("1002.json"),
            format!(
                r#"{{"pid":1002,"sessionId":"{ID}","status":"busy","startedAt":1700000010000}}"#
            ),
        )
        .unwrap();
        assert_eq!(
            claude.registry_state_for_transcript(&transcript, |pid| pid == 1002),
            subagents::RegistryState::Busy {
                started_at: Some(1_700_000_010_000)
            }
        );
    }

    #[test]
    fn real_2_1_347_sample_checks_transcript_subagents_usage_and_census() {
        use crate::harness::Harnesses;
        use crate::transcript::{Event, Limits, Window};
        use crate::usage::{session_report, Shared, Zone};

        let root = tempfile::tempdir().unwrap();
        let claude = Claude::new(root.path());
        let about = claude.about();
        assert_eq!(about.checked, "2.1.354");
        assert_eq!(about.version, 14);

        // 建立主對話與對應子代理檔（來自隔離環境實錄的官方 2.1.347 去識別化樣本）。
        const SESSION: &str = "00000000-0000-4000-8000-000000000001";
        let project = root.path().join("projects").join("-workspace-demo");
        let sub_dir = project.join(SESSION).join("subagents");
        fs::create_dir_all(&sub_dir).unwrap();
        let main_path = project.join(format!("{SESSION}.jsonl"));
        let sub_path = sub_dir.join("agent-a7ae3085e3f99f264.jsonl");
        let sub_meta = sub_dir.join("agent-a7ae3085e3f99f264.meta.json");
        let main_raw = include_str!("testdata/2.1.347.jsonl");
        let sub_raw = include_str!("testdata/2.1.347-subagent.jsonl");
        fs::write(&main_path, main_raw).unwrap();
        fs::write(&sub_path, sub_raw).unwrap();
        fs::write(
            &sub_meta,
            r#"{"agentType":"general-purpose","isBuiltIn":true,"launchedWithDefaults":true,"description":"Subagent check","toolUseId":"toolu_agent_3","spawnDepth":1,"requestShape":"background","requestNonInteractive":true,"model":"claude-sonnet-4-6","modelNotNamed":true,"pickedEffortModel":"claude-sonnet-4-6","finished":true}"#,
        )
        .unwrap();

        // 1. 對話解析：核對兩輪提問、Bash／Edit／Agent／Read 工具與結果、回覆與 cost-state，
        //    且 api-request-route 不會產生事件或干擾輪次／輸出速度。
        let page = claude
            .read(
                &main_path,
                Window::Tail,
                &Limits::default(),
                Some("/workspace/demo"),
            )
            .unwrap();
        let user_texts: Vec<&str> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::User { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(
            user_texts,
            vec![
                "Run a shell command, edit README.md, and delegate a quick subagent check.",
                "RESUME_ROUND_CHECK: read README.md and summarize.",
            ]
        );
        let tools: Vec<&str> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::Tool { name, .. } => Some(name.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(tools, vec!["Bash", "Edit", "Agent", "Read"]);
        let replies: Vec<&str> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::Assistant { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert!(replies.contains(&"Completed command, edit, and subagent checks."));
        assert!(replies.contains(&"Subagent finished and reported OK."));
        assert!(replies.contains(&"Resume check complete."));
        assert!(page.events.iter().any(|ev| matches!(
            ev,
            Event::Cost {
                added: Some(1),
                removed: Some(1),
                ..
            }
        )));
        assert!(page
            .events
            .iter()
            .any(|ev| matches!(ev, Event::Notice { .. })));

        // 2. 子代理：清單識別出 a7ae3085e3f99f264 為已完成，子代理對話可讀出思考與回覆，
        //    且在子代理紀錄中混入 api-request-route 不會誤改為等待模型（running）。
        let list = claude.subagents(&main_path, false);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "a7ae3085e3f99f264");
        assert_eq!(list[0].state, "done");
        assert_eq!(list[0].agent_type, "general-purpose");
        assert_eq!(list[0].description, "Subagent check");
        assert_eq!(list[0].tool_use_id.as_deref(), Some("toolu_agent_3"));
        assert!(list[0].background);
        let sub_page = claude
            .subagent(
                &main_path,
                "a7ae3085e3f99f264",
                Window::Tail,
                Some("/workspace/demo"),
            )
            .unwrap();
        assert!(sub_page.events.iter().any(|ev| matches!(
            ev,
            Event::Assistant { text, .. } if text == "Subagent check OK."
        )));
        let sub_with_extra = format!(
            concat!(
                "{}",
                "{{\"type\":\"api-request-route\",\"provider\":\"customEndpoint\",\"credential\":\"key\",\"sessionId\":\"{session}\"}}\n",
                "{{\"parentUuid\":\"00000000-0000-4000-8000-000000000215\",\"isSidechain\":true,\"agentId\":\"a7ae3085e3f99f264\",\"attachment\":{{\"type\":\"hook_additional_context\",\"content\":[\"context\"],\"hookEvent\":\"PostToolUse\",\"hookName\":\"hook-demo\",\"toolUseID\":\"toolu_sub_1\"}},\"rendered\":[{{\"content\":\"<system-reminder>context</system-reminder>\"}}],\"renderedRole\":\"system\",\"sessionId\":\"{session}\",\"timestamp\":\"2026-12-15T16:15:30.000Z\",\"type\":\"attachment\",\"uuid\":\"00000000-0000-4000-8000-000000000299\",\"version\":\"2.1.347\"}}\n",
                "{{\"type\":\"relocated\",\"sessionId\":\"{session}\",\"relocatedCwd\":\"/workspace/demo/.claude/worktrees/wt-1\"}}\n",
                "{{\"type\":\"worktree-state\",\"sessionId\":\"{session}\",\"worktreeSession\":{{\"enteredExisting\":true,\"originalCwd\":\"/workspace/demo\",\"preEnterOriginalCwd\":\"/workspace/demo\",\"sessionId\":\"{session}\",\"worktreeBranch\":\"worktree-wt-1\",\"worktreeName\":\"wt-1\",\"worktreePath\":\"/workspace/demo/.claude/worktrees/wt-1\"}}}}\n"
            ),
            sub_raw,
            session = SESSION
        );
        fs::write(&sub_path, &sub_with_extra).unwrap();
        let list_after_extra = claude.subagents(&main_path, true);
        assert_eq!(
            list_after_extra[0].state, "done",
            "api-request-route、hook_additional_context、relocated 與 worktree-state 不得改寫子代理完成狀態"
        );
        let sub_page_after_extra = claude
            .subagent(
                &main_path,
                "a7ae3085e3f99f264",
                Window::Tail,
                Some("/workspace/demo"),
            )
            .unwrap();
        assert_eq!(sub_page_after_extra.events, sub_page.events);
        fs::write(&sub_path, sub_raw).unwrap();

        // 3. 用量：經 session_report 彙整主對話（7 則）與子代理（1 則）共 8 則回覆，
        //    且 6 行 api-request-route 不計入任何用量。
        let empty = tempfile::tempdir().unwrap();
        let harnesses = Harnesses::new(root.path(), empty.path());
        let cache = Shared::default();
        let report = session_report(
            Zone::Fixed(0),
            &harnesses,
            &[("claude", SESSION.to_string())],
            1_800_000_000_000,
            &cache,
        );
        assert_eq!(report.conversations.len(), 1);
        assert_eq!(report.total.tokens.input, 8 * 120);
        assert_eq!(report.total.tokens.output, 8 * 24);
        assert!(report.total.cost_usd.is_some_and(|usd| usd > 0.0));

        // 4. 體檢：所有種類均在 read 或 skipped 之中，無未識別種類。
        let mut version = None;
        let mut kinds = Vec::new();
        for text in [main_raw, sub_raw] {
            for raw in text.lines() {
                let v: Value = serde_json::from_str(raw).unwrap();
                claude.census(&v, &mut version, &mut |k| kinds.push(k));
            }
        }
        assert_eq!(version.as_deref(), Some("2.1.347"));
        let known = claude.kinds();
        assert!(known.skipped.contains(&"api-request-route"));
        for k in &kinds {
            assert!(
                known.read.contains(&k.as_str()) || known.skipped.contains(&k.as_str()),
                "未識別：{k}"
            );
        }
    }

    #[test]
    fn real_2_1_354_sample_checks_transcript_subagents_usage_and_census() {
        use crate::harness::Harnesses;
        use crate::transcript::{Event, Limits, Window};
        use crate::usage::{session_report, Shared, Zone};

        let root = tempfile::tempdir().unwrap();
        let claude = Claude::new(root.path());
        let about = claude.about();
        assert_eq!(about.checked, "2.1.354");
        assert_eq!(about.version, 14);

        const SESSION: &str = "00000000-0000-4000-8000-000000000001";
        let project = root.path().join("projects").join("-workspace-demo");
        let sub_dir = project.join(SESSION).join("subagents");
        fs::create_dir_all(&sub_dir).unwrap();
        let main_path = project.join(format!("{SESSION}.jsonl"));
        let sub_path = sub_dir.join("agent-aeb702a698afb5264.jsonl");
        let sub_meta = sub_dir.join("agent-aeb702a698afb5264.meta.json");
        let main_raw = include_str!("testdata/2.1.354.jsonl");
        let sub_raw = include_str!("testdata/2.1.354-subagent.jsonl");
        fs::write(&main_path, main_raw).unwrap();
        fs::write(&sub_path, sub_raw).unwrap();
        fs::write(
            &sub_meta,
            r#"{"agentType":"general-purpose","isBuiltIn":true,"launchedWithDefaults":true,"description":"Subagent check","toolUseId":"toolu_agent_3","spawnDepth":1,"requestShape":"background","requestNonInteractive":true,"model":"claude-sonnet-4-6","modelNotNamed":true,"pickedEffortModel":"claude-sonnet-4-6","finished":true}"#,
        )
        .unwrap();

        // 1. 對話解析：call-started 即使早於佇列緩衝寫入檔首，也不得重複產生工具事件或干擾輪次與背景任務判讀。
        let page = claude
            .read(
                &main_path,
                Window::Tail,
                &Limits::default(),
                Some("/workspace/demo"),
            )
            .unwrap();
        let user_texts: Vec<&str> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::User { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(
            user_texts,
            vec![
                "Run a shell command, edit README.md, and delegate a quick subagent check.",
                "RESUME_ROUND_CHECK: read README.md and summarize.",
            ]
        );
        let tools: Vec<&str> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::Tool { name, .. } => Some(name.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(tools, vec!["Bash", "Edit", "Agent", "Read"]);
        assert!(claude.backgrounds(&main_path).is_empty());
        assert_eq!(claude.paused(&main_path), None);

        // 2. 子代理：清單識別出 aeb702a698afb5264 為已完成，子代理紀錄末尾追加 call-started 不得改寫完成狀態。
        let list = claude.subagents(&main_path, false);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "aeb702a698afb5264");
        assert_eq!(list[0].state, "done");
        let sub_page = claude
            .subagent(
                &main_path,
                "aeb702a698afb5264",
                Window::Tail,
                Some("/workspace/demo"),
            )
            .unwrap();
        assert!(sub_page.events.iter().any(|ev| matches!(
            ev,
            Event::Assistant { text, .. } if text == "Subagent check OK."
        )));
        let sub_with_call = format!(
            "{sub_raw}{{\"type\":\"call-started\",\"sessionId\":\"{SESSION}\",\"timestamp\":\"2026-12-22T05:24:49.380Z\",\"toolUseId\":\"toolu_sub_bash\",\"name\":\"Bash\",\"input\":{{\"command\":\"echo ok\",\"description\":\"demo\"}},\"promptUuid\":\"00000000-0000-4000-8000-000000000046\",\"lastRowUuid\":\"00000000-0000-4000-8000-000000000057\"}}\n"
        );
        fs::write(&sub_path, &sub_with_call).unwrap();
        let list_after_call = claude.subagents(&main_path, true);
        assert_eq!(list_after_call[0].state, "done");
        let sub_page_after_call = claude
            .subagent(
                &main_path,
                "aeb702a698afb5264",
                Window::Tail,
                Some("/workspace/demo"),
            )
            .unwrap();
        assert_eq!(sub_page_after_call.events, sub_page.events);
        fs::write(&sub_path, sub_raw).unwrap();

        // 3. 用量與體檢：主對話（7 則）與子代理（1 則）共 8 則回覆，call-started 不計入用量，體檢無未識別種類。
        let empty = tempfile::tempdir().unwrap();
        let harnesses = Harnesses::new(root.path(), empty.path());
        let cache = Shared::default();
        let report = session_report(
            Zone::Fixed(0),
            &harnesses,
            &[("claude", SESSION.to_string())],
            1_800_000_000_000,
            &cache,
        );
        assert_eq!(report.conversations.len(), 1);
        assert_eq!(report.total.tokens.input, 8 * 120);
        assert_eq!(report.total.tokens.output, 8 * 24);

        let mut version = None;
        let mut kinds = Vec::new();
        for text in [main_raw, sub_raw] {
            for raw in text.lines() {
                let v: Value = serde_json::from_str(raw).unwrap();
                claude.census(&v, &mut version, &mut |k| kinds.push(k));
            }
        }
        assert_eq!(version.as_deref(), Some("2.1.354"));
        let known = claude.kinds();
        assert!(known.skipped.contains(&"call-started"));
        for k in &kinds {
            assert!(
                known.read.contains(&k.as_str()) || known.skipped.contains(&k.as_str()),
                "未識別：{k}"
            );
        }
    }
}
