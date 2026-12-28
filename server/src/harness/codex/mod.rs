//! Codex 的紀錄外掛。
//!
//! - 對話：`<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<時間>-<對話 ID>.jsonl`（rollout），解析見 `rollout.rs`；
//!   Codex 沒有程序登記，執行中的程序以寫入模式開著哪一份 rollout，就是它現在的對話，忙閒看 rollout
//!   最後一輪結束了沒有。
//! - 子代理：另一段對話（自己的 rollout，`subagents.rs`）；用量：token_count 事件（`usage.rs`）；
//!   對話名稱：`session_index.jsonl`；額度：rate_limits（`rollout::latest_limits`）。

pub mod auth;
pub mod census;
pub mod cli;
pub mod current;
pub mod history;
pub mod images;
pub mod models;
pub mod probe;
pub mod providers;
pub mod rollout;
mod skill_commands;
pub mod startup;
pub mod subagents;
pub mod usage;

use super::{
    compact::{CompactCache, ScanLimits},
    About, CliDetail, CompactSummary, Harness, Head, ImageRequest, Kinds, Live, Probe, Watch,
};
use crate::{
    follow::Targets,
    images::Image,
    queue::CliState,
    rewinds::Lines,
    subagents::{valid_id, Subagent},
    transcript::{Limit, Limits, LineParser, Page, Status, Window},
    usage::{Clock, Found, Source},
};
use std::{
    collections::HashMap,
    io,
    path::{Path, PathBuf},
    sync::Mutex,
    time::SystemTime,
};

/// `Lines::flags`：在一輪裡（`task_started` 之後）、這一輪已經有你的訊息。
const TURN: u8 = 1;
const PROMPTED: u8 = 2;
/// 舊版或未來寫入 rollout 的 `stream_error` 重連備援時效（毫秒）：超過 60 秒無新重連也無新項目時清除，避免殘留。
const ROLLOUT_RECONNECTING_TTL_MS: u64 = 60_000;

pub struct Codex {
    /// 設定目錄（`CODEX_HOME` 或 `~/.codex`）。
    dir: PathBuf,
    subagents: subagents::Cache,
    titles: Mutex<usage::Titles>,
    compact: CompactCache,
}

impl Codex {
    pub fn new(dir: &Path) -> Self {
        Self {
            dir: dir.to_path_buf(),
            subagents: subagents::Cache::default(),
            titles: Mutex::new(usage::Titles::default()),
            compact: CompactCache::default(),
        }
    }
}

/// 一輪的開頭（見 rewinds.rs）：一輪裡你的第一則訊息是這一輪的開頭，之後的是工作中插入的話（steer），
/// 和 `rollout.rs` 的 Parser 一樣。Codex 沒有回退。
pub fn rounds_line(lines: &mut Lines, offset: u64, raw: &[u8]) {
    let has = |needle: &[u8]| memchr::memmem::find(raw, needle).is_some();
    if has(br#""type":"task_started""#) {
        lines.flags = TURN;
    } else if has(br#""type":"task_complete""#) {
        lines.flags &= !TURN;
    } else if has(br#""type":"turn_aborted""#) {
        lines.flags = 0;
    } else if rollout::shown_user_message(raw) {
        if lines.flags & (TURN | PROMPTED) != TURN | PROMPTED {
            lines.round(offset);
        }
        lines.flags |= PROMPTED;
    }
}

/// 事件的 uuid 寫成那一行的位置（`@位置`）。
fn offset_of(anchor: &str) -> Option<u64> {
    anchor.strip_prefix('@')?.parse().ok()
}

impl Harness for Codex {
    fn id(&self) -> &'static str {
        "codex"
    }

    fn about(&self) -> About {
        // 改為外掛時，以 0.163.0、0.164.0 寫入的真實 rollout 逐位元組比對過；第 2 版以 0.166.0 寫入的對話、
        // 子代理、續接的第二輪核對過（測試資料在 testdata/）；第 3 版的速度以 0.166.0 的 /fast 開關寫入的
        // 設定事件核對過；第 4 版的等你以 0.166.0 在終端送出的 OSC 7501 狀態（tmux 裡實測）核對過；第 5 版插入的
        // 話（steer）也帶圖片與這一行的位置；第 6 版依 0.170.0 的真實紀錄讀取工具搜尋並核對上下文用量；
        // 第 11 版依 0.177.3 對話解析報告核對 Extension 網頁搜尋與開啟網頁、略過自動審查重複用量與設定更新，
        // 並依公開原始碼確認 0.177.3 不將 stream_error 持久化至 rollout，改由終端畫面狀態列判讀重連並保留 rollout 備援。
        // Codex 沒有程序
        // 登記，無法判斷等待子代理與後台命令；也沒有回退。
        About {
            version: 11,
            checked: "0.177.3",
            abilities: &[
                "conversation",
                "thinking",
                "subagents",
                "state",
                "usage",
                "limits",
                "images",
                "history",
                "titles",
            ],
            changes: &[
                (11, "按 0.177.3 记录格式核对：网页搜索与打开网页显示为对应步骤，可展开查看结果标题与网站；自动审查的用量由其自身记录统计，不重复计算；与模型服务的连接中断后重新连接时，会话显示正在重新连接"),
                (10, "按 0.170.0 实际记录核对 v1 与 v2 子代理：v1 的完成通知与再次派工、v2 的开始、完成与追加任务；修复继承上下文的子代理刚启动时误判为中断，以及再次派工后仍显示已完成"),
                (9, "读取原生 phase 标记，明确区分过程旁白（commentary）与最终结果（final_answer）"),
                (8, "团队记录保留回复全文，超长内容标记截断；会话显示规则保持不变"),
                (7, "权限请求处理后，长时间运行的命令显示为工作中，终端上的新提问仍显示为等待回应"),
                (6, "显示工具搜索及找到的工具；识别子代理活动，略过代理间内部通信"),
                (5, "工作中插入的消息附带的图片显示为缩略图"),
                (
                    4,
                    "判断是否在等你：按 Codex 在终端回报的状态，停在审批或提问的选单上才算，一轮结束时的响铃不再算；启动时询问是否信任新的 hook 也算在等你",
                ),
                (3, "读取速度：/fast 开启时选项栏的模型后面显示快速模式的标记"),
                (
                    2,
                    "按 0.166.0 的记录核对：通过命令修改文件时显示为成功并附上改动；以新方式创建的子代理可在子代理列表中查看；不显示每次回复的用量与发给模型的背景信息",
                ),
                (
                    1,
                    "改为外挂：对话、子代理、用量、额度、图片与历史对话的读取集中于此目录",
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

    fn roots(&self) -> Vec<PathBuf> {
        vec![
            self.dir.join("sessions"),
            self.dir.join("archived_sessions"),
        ]
    }

    fn forget(&self) {
        crate::transcript::clear_shared_cache();
        self.subagents.clear();
        *self.titles.lock().unwrap() = usage::Titles::default();
        self.compact.clear();
    }

    fn find(&self, conversation: &str, _cwd: Option<&str>) -> Option<PathBuf> {
        rollout::locate(&self.dir, conversation)
    }

    fn files(&self) -> Vec<Found> {
        usage::files(&self.dir)
    }

    fn history_files(&self, _project: Option<&str>) -> Vec<(PathBuf, String)> {
        rollout::rollouts(&self.dir)
    }

    fn head(&self, path: &Path, len: u64) -> Head {
        history::head(path, len)
    }

    fn recent_cwds(&self) -> Vec<(String, u64)> {
        history::recent_cwds(&self.dir.join("sessions"))
    }

    fn live(&self, pid: u32, created_at: u64) -> Option<Live> {
        // 沒有程序登記：Unix 看它的程序樹以寫入模式開著哪一份 rollout；Windows 照 SessionStart hook 交來的。
        let (conversation, path) = rollout::live_rollout(pid, created_at, None, &self.dir)?;
        Some(Live {
            conversation: Some(conversation),
            path: Some(path),
            status: None,
            status_at: None,
        })
    }

    fn tracks_state(&self) -> bool {
        true
    }

    // Windows：SessionStart hook 交來這個 CLI 寫的紀錄（見 rollout.rs 的 `bind`）。
    fn session_started(&self, pid: u32, input: &serde_json::Value) -> bool {
        input["transcript_path"]
            .as_str()
            .is_some_and(|path| rollout::bind(pid, &self.dir, path, crate::storage::now()))
    }

    fn state(&self, probe: &mut dyn Probe) -> (CliState, CliDetail) {
        let mut detail = CliDetail::default();
        let bound = probe.bound();
        let state = match rollout::live_rollout(
            probe.pid(),
            probe.created_at(),
            bound.as_deref(),
            &self.dir,
        ) {
            // 還沒開 rollout：第一輪還沒開始，CLI 在等你輸入；停在啟動時的選擇畫面（要不要信任 Tap-Code
            // 掛的 hook）就是在等你選，這時貼進去的訊息會被畫面吃掉（見 startup.rs）。
            None => match probe.startup_prompt() {
                Some(prompt) => {
                    detail.prompt = Some(prompt);
                    CliState::Waiting
                }
                None => {
                    if let Some(reconnecting) = probe.screen_reconnecting() {
                        detail.reconnecting = Some(reconnecting);
                        CliState::Busy
                    } else {
                        CliState::Idle
                    }
                }
            },
            Some((_, path)) => {
                // 第一輪開始了：之後不再看啟動畫面。
                probe.registered();
                // 終端的審批與提問優先；hook 已處理的權限選單不再等人，改看 rollout 與終端狀態列的進度。
                if probe.program_state().as_deref() == Some("blocked") {
                    CliState::Waiting
                } else {
                    let screen_reconnecting = probe.screen_reconnecting();
                    let activity = rollout::turn_activity(&path);
                    let rollout_reconnecting = activity.reconnecting.filter(|_| {
                        activity.reconnecting_at.is_none_or(|at| {
                            probe.now_ms().saturating_sub(at) <= ROLLOUT_RECONNECTING_TTL_MS
                        })
                    });
                    match activity.running {
                        Some(true) => {
                            detail.reconnecting = screen_reconnecting.or(rollout_reconnecting);
                            CliState::Busy
                        }
                        Some(false) => CliState::Idle,
                        // 一輪的輸出多到輪次事件不在檔尾：畫面顯示正在重連時明確判為工作中，其餘先不送。
                        None => {
                            if let Some(reconnecting) = screen_reconnecting {
                                detail.reconnecting = Some(reconnecting);
                                CliState::Busy
                            } else {
                                CliState::Unknown
                            }
                        }
                    }
                }
            }
        };
        (state, detail)
    }

    fn turn_running(&self, path: &Path) -> Option<bool> {
        rollout::turn_running(path)
    }

    fn watch(&self, watch: &Watch, targets: &mut Targets) -> Option<String> {
        match watch
            .conversation
            .and_then(|bound| rollout::locate(&self.dir, bound))
        {
            Some(path) => {
                // 同一個程序換了一份 rollout（/new）：同一天的目錄裡會出現新檔案。
                if let Some(dir) = path.parent().filter(|_| watch.running) {
                    targets.dirs.push(dir.to_path_buf());
                }
                targets.files.push(path);
            }
            // 還沒對上紀錄：等第一份 rollout（新的 CODEX_HOME 連 sessions/ 都還沒有，先盯它的上層）。
            None if watch.running => targets.tree(self.dir.join("sessions")),
            None => {}
        }
        // 還在跑的子代理各自的 rollout。
        for agent in watch.agents.iter().filter(|agent| agent.state == "running") {
            targets.files.extend(rollout::locate(&self.dir, &agent.id));
        }
        watch.conversation.map(String::from)
    }

    fn parser(&self, cwd: Option<String>) -> Box<dyn LineParser> {
        Box::new(rollout::Parser::new(cwd))
    }

    fn read(
        &self,
        path: &Path,
        window: Window,
        limits: &Limits,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        rollout::read(path, window, limits, cwd)
    }

    fn rounds_line(&self, lines: &mut Lines, offset: u64, raw: &[u8]) {
        rounds_line(lines, offset, raw);
    }

    fn defaults(&self, args: &[String]) -> Option<Status> {
        rollout::defaults(&self.dir, args)
    }

    fn cwds(&self, path: &Path) -> Vec<PathBuf> {
        rollout::cwds(path)
    }

    fn cwd_at(&self, path: &Path, anchor: &str) -> Option<PathBuf> {
        rollout::cwd_at(path, offset_of(anchor)?)
    }

    fn image(&self, path: &Path, request: &ImageRequest) -> Option<Image> {
        let offset = offset_of(request.anchor)?;
        match request.src {
            Some(src) => images::markdown_image(path, offset, src, request.project),
            None => images::image(path, offset, request.index, request.project),
        }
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
        subagents::read(&self.subagents, path, &self.dir, id, window, cwd)
    }

    fn subagent_file(&self, parent: &Path, id: &str) -> Option<PathBuf> {
        if !valid_id(id) || !self.subagents.has_subagent(parent, id) {
            return None;
        }
        rollout::locate(&self.dir, id)
    }

    fn usage_wanted(&self, prefix: &[u8]) -> bool {
        usage::wanted(prefix)
    }

    fn usage_line(&self, source: &mut Source, line: &[u8], fallback: u64, clock: &mut Clock) {
        usage::line(source, line, fallback, clock);
    }

    fn names(&self) -> Option<HashMap<String, String>> {
        Some(usage::names(&self.dir, &self.titles))
    }

    fn limits(&self, path: &Path) -> Option<(u64, Vec<Limit>)> {
        rollout::latest_limits(path)
    }

    fn quota_record_root(&self) -> Option<PathBuf> {
        Some(self.dir.join("sessions"))
    }

    fn recent(&self) -> Vec<PathBuf> {
        recent_rollouts(&self.dir)
    }

    fn latest_compact_summary(&self, path: &Path) -> CompactSummary {
        rollout::latest_compact_summary(path, &self.compact, ScanLimits::default())
    }
}

/// 最近寫過的幾個 Codex 紀錄檔（`sessions/年/月/日/`，有紀錄的最近兩天裡最新的三個）。
fn recent_rollouts(codex_home: &Path) -> Vec<PathBuf> {
    let newest_first = |directory: &Path| -> Vec<PathBuf> {
        let mut found: Vec<PathBuf> = std::fs::read_dir(directory)
            .into_iter()
            .flatten()
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| path.is_dir())
            .collect();
        found.sort();
        found.reverse();
        found
    };
    let mut files: Vec<(SystemTime, PathBuf)> = Vec::new();
    let mut days = 0;
    'scan: for year in newest_first(&codex_home.join("sessions")) {
        for month in newest_first(&year) {
            for day in newest_first(&month) {
                let found: Vec<(SystemTime, PathBuf)> = std::fs::read_dir(&day)
                    .into_iter()
                    .flatten()
                    .flatten()
                    .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "jsonl"))
                    .filter_map(|entry| {
                        Some((entry.metadata().ok()?.modified().ok()?, entry.path()))
                    })
                    .collect();
                if found.is_empty() {
                    continue;
                }
                files.extend(found);
                days += 1;
                if days == 2 {
                    break 'scan;
                }
            }
        }
    }
    files.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    files.into_iter().take(3).map(|(_, path)| path).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[tokio::test]
    async fn the_first_rollout_is_found_when_written_before_watching_starts() {
        use std::{fs, io::Write, time::Duration};

        const ID: &str = "0199e3a1-5d55-7c1d-9a39-2f1f0e3b7a11";
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/11/13");
        fs::create_dir_all(&day).unwrap();
        let harness = Codex::new(home.path());
        let pid = std::process::id();
        // 停在啟動選單時尚未有紀錄，後端先決定要監看整個 sessions 目錄樹。
        assert!(harness.live(pid, 0).is_none());
        let mut targets = Targets::default();
        harness.watch(
            &Watch {
                pid: Some(pid),
                created_at: 0,
                conversation: None,
                cwd: None,
                running: true,
                agents: &[],
            },
            &mut targets,
        );
        assert_eq!(targets.trees, [home.path().join("sessions")]);

        // 選完後 CLI 已送出首句並寫完回覆，監看此時才裝好，之後沒有新寫入。
        let path = day.join(format!("rollout-2026-11-13T10-00-00-{ID}.jsonl"));
        let mut writer = fs::File::create(&path).unwrap();
        for value in [
            serde_json::json!({"type":"session_meta","payload":{"id":ID,"source":"cli"}}),
            serde_json::json!({"type":"event_msg","payload":{"type":"task_started"}}),
            serde_json::json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"检查项目"}]}}}),
            serde_json::json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"a1","phase":"commentary","content":[{"type":"Text","text":"正在检查项目"}]}}}),
        ] {
            writeln!(writer, "{value}").unwrap();
        }
        let follows = crate::follow::Follows::new();
        let mut changes = follows.subscribe();
        follows.follow("t:first", targets);
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(3), changes.recv())
                .await
                .unwrap()
                .unwrap(),
            "t:first"
        );
        let live = harness.live(pid, 0).unwrap();
        assert_eq!(live.conversation.as_deref(), Some(ID));
        let page = harness
            .read(&live.path.unwrap(), Window::Tail, &Limits::default(), None)
            .unwrap();
        let events = serde_json::to_value(page.events).unwrap();
        assert!(events
            .as_array()
            .unwrap()
            .iter()
            .any(|event| { event["kind"] == "user" && event["text"] == "检查项目" }));
        assert!(events.as_array().unwrap().iter().any(|event| {
            event["kind"] == "assistant" && event["text"] == "正在检查项目"
        }));
    }

    #[test]
    fn recent_codex_rollouts_skip_empty_days() {
        let home = tempfile::tempdir().unwrap();
        let day = |path: &str| {
            let directory = home.path().join("sessions").join(path);
            std::fs::create_dir_all(&directory).unwrap();
            directory
        };
        day("2099/01/01");
        std::fs::write(day("2026/10/19").join("rollout-a.jsonl"), "{}").unwrap();
        std::fs::write(day("2026/10/18").join("rollout-b.jsonl"), "{}").unwrap();
        std::fs::write(day("2026/09/30").join("rollout-c.jsonl"), "{}").unwrap();
        let found: Vec<String> = recent_rollouts(home.path())
            .iter()
            .map(|path| path.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        let mut sorted = found.clone();
        sorted.sort();
        assert_eq!(sorted, ["rollout-a.jsonl", "rollout-b.jsonl"]);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn codex_state_reports_and_clears_reconnecting() {
        use crate::harness::{CliReconnecting, Paused};
        use std::{fs, io::Write};

        struct DummyProbe {
            pid: u32,
            program_state: Option<String>,
            screen_reconnecting: Option<CliReconnecting>,
            now: u64,
        }
        impl Probe for DummyProbe {
            fn pid(&self) -> u32 {
                self.pid
            }
            fn created_at(&self) -> u64 {
                0
            }
            fn bound(&self) -> Option<String> {
                None
            }
            fn registered(&mut self) {}
            fn startup_prompt(&mut self) -> Option<crate::startup::Prompt> {
                None
            }
            fn program_state(&mut self) -> Option<String> {
                self.program_state.clone()
            }
            fn paused(&mut self, _conversation: &str) -> Option<Paused> {
                None
            }
            fn screen_reconnecting(&mut self) -> Option<CliReconnecting> {
                self.screen_reconnecting
            }
            fn now_ms(&self) -> u64 {
                self.now
            }
        }

        const ID: &str = "019d5000-0000-7000-8000-000000000999";
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/12/12");
        fs::create_dir_all(&day).unwrap();
        let path = day.join(format!("rollout-2026-12-12T10-00-00-{ID}.jsonl"));
        let mut writer = fs::File::create(&path).unwrap();
        for value in [
            serde_json::json!({"timestamp":"2026-12-12T10:00:00.000Z","type":"session_meta","payload":{"id":ID,"source":"cli"}}),
            serde_json::json!({"timestamp":"2026-12-12T10:00:01.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}),
        ] {
            writeln!(writer, "{value}").unwrap();
        }
        writer.flush().unwrap();

        let harness = Codex::new(home.path());
        let base_ms = crate::transcript::parse_timestamp("2026-12-12T10:00:02.000Z").unwrap();
        let mut probe = DummyProbe {
            pid: std::process::id(),
            program_state: None,
            screen_reconnecting: Some(CliReconnecting {
                attempt: Some(2),
                max_attempts: Some(5),
            }),
            now: base_ms,
        };
        // 0.177.3 主路徑：rollout 不含 stream_error，仍由終端畫面狀態列回報重連 2/5。
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Busy);
        assert_eq!(
            detail.reconnecting,
            Some(CliReconnecting {
                attempt: Some(2),
                max_attempts: Some(5),
            })
        );

        // 重連成功、畫面狀態列恢復為 Working 後立即清除，不等下一筆 rollout 事件。
        probe.screen_reconnecting = None;
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Busy);
        assert_eq!(detail.reconnecting, None);

        // 備援路徑：舊版或未來 rollout 若寫入 stream_error，60 秒內照樣顯示，超過 60 秒自動清除仍維持 Busy。
        writeln!(
            writer,
            "{}",
            serde_json::json!({"timestamp":"2026-12-12T10:00:02.000Z","type":"event_msg","payload":{"type":"stream_error","message":"Reconnecting... 3/5"}})
        )
        .unwrap();
        writer.flush().unwrap();
        probe.now = base_ms + 10_000;
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Busy);
        assert_eq!(
            detail.reconnecting,
            Some(CliReconnecting {
                attempt: Some(3),
                max_attempts: Some(5),
            })
        );
        probe.now = base_ms + ROLLOUT_RECONNECTING_TTL_MS + 1;
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Busy);
        assert_eq!(detail.reconnecting, None);

        // 回合結束後轉為空閒且無重連狀態。
        writeln!(
            writer,
            "{}",
            serde_json::json!({"timestamp":"2026-12-12T10:02:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}})
        )
        .unwrap();
        writer.flush().unwrap();
        let (state, detail) = harness.state(&mut probe);
        assert_eq!(state, CliState::Idle);
        assert_eq!(detail.reconnecting, None);
    }
}
