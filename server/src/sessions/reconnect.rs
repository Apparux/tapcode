//! 重新連接：設定 → Agent 改了程序路徑、環境變數或啟動參數之後，正在跑的會話還在用舊的設定
//! （CLI 只在啟動時讀）。重新連接是結束這個 CLI，用新的設定接著同一段對話重新啟動（Claude Code
//! 的 `--resume`、Codex 的 `resume`），跟「恢復」一樣取代原會話：名稱、置頂、目標、worktree 與
//! 附屬終端跟過去，排隊的訊息照原本的狀態帶過去，還沒看的回覆照樣算沒看。
//!
//! 正在工作的不打斷：工作中、停下來等子代理、等你回應時只排定，這一輪做完（CLI 空著、沒有在送的
//! 訊息、最近沒有輸入）才由後端自己做，頁面關著也照做。只剩背景命令在跑（開發伺服器之類）、或 CLI
//! 的輸入框裡還有沒送出的字時，排定的也先等著：重新連接會一起結束、丟掉它們，要你自己按。
//!
//! CLI 更新了（執行檔換了：設定 → Agent 的「更新」、npm、CLI 自己的自動更新都算）也一樣：正在跑的會話還在用
//! 舊版本，標出來提示重新連接。打開設定 → Agent 時（頁面送 `POST /agents/programs`）與讀 CLI 狀態時比對執行檔的大小
//! 與修改時間，不讀內容，也不在背景定時比對。
use super::{
    occupied, reuse_session, set_window_args, window_arg, Launch, LaunchOptions, LaunchPhase,
    Manager, Runtime, SESSION_LIMIT,
};
use crate::{
    agents::{self, defs::Kind},
    queue::{CliState, Queue},
    sessions::CliDetail,
    storage::{now, SessionInfo},
    transcript::{Event, Transcript, Window},
};
use anyhow::{bail, Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    sync::{atomic::Ordering, Arc, Mutex, Weak},
    time::Duration,
};

/// CLI 要連續空著這麼多次（每秒看一次）才自己重新連接：剛結束的一輪可能還在收尾。
const SETTLE: u8 = 2;
/// 最近這麼久裡有輸入（在終端裡打字、送了訊息）時不自己重新連接，免得把打到一半的字丟掉。
const QUIET_MS: u64 = 10_000;
/// 拿到輸入的入口之後再看一次：這麼久裡剛有輸入（例如頁面剛送出一則，CLI 還沒開始忙）就先不做。
const RECENT_MS: u64 = 3_000;
/// 新的 CLI 開起來之後最多觀察這麼久：一啟動就結束的（啟動參數寫錯之類）不算換好了。
const HEALTH_MS: u64 = 2_000;
/// 最短崩潰偵測寬限期：攔截 100–300 毫秒內因參數或設定錯誤退出的替換程序。
const HEALTH_MIN_MS: u64 = 400;
/// 收到首筆終端輸出後仍持續存活滿此時間時，視為啟動就緒並提前完成健康檢查。
const HEALTH_OUTPUT_MS: u64 = 600;
/// 送了結束的信號之後等它結束多久；還沒結束就強制結束，再等一下。
const STOP_MS: u64 = 10_000;
const KILL_MS: u64 = 3_000;

pub(super) fn uses_account_generation(agent: &str) -> bool {
    Kind::of(agent)
        .cli()
        .is_some_and(|cli| cli.profile_accounts().is_some())
}

fn with_account_generation(base: String, generation: u64) -> String {
    if generation == 0 {
        base
    } else {
        format!("{base}-acct{generation}")
    }
}

fn fingerprint_generation(config: &str) -> u64 {
    config
        .rsplit_once("-acct")
        .and_then(|(_, value)| value.parse().ok())
        .unwrap_or(0)
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AccountReconnectProgress {
    pub old_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub new_id: Option<String>,
    pub status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

pub(crate) type AccountReconnectRow = Arc<Mutex<AccountReconnectProgress>>;

fn account_row(id: String, status: &'static str, reason: Option<String>) -> AccountReconnectRow {
    Arc::new(Mutex::new(AccountReconnectProgress {
        old_id: id,
        new_id: None,
        status,
        reason,
    }))
}

#[derive(Debug)]
struct AccountReconnect {
    expected: String,
    generation: u64,
    profile: String,
    rows: Vec<Weak<Mutex<AccountReconnectProgress>>>,
}

impl AccountReconnect {
    fn report(&self, status: &'static str, new_id: Option<&str>, reason: Option<&str>) {
        let mut changed = false;
        for row in self.rows.iter().filter_map(Weak::upgrade) {
            let mut row = row.lock().unwrap();
            row.status = status;
            row.new_id = new_id.map(str::to_owned);
            row.reason = reason.map(str::to_owned);
            changed = true;
        }
        if changed {
            crate::accounts::http::bump_switches();
        }
    }
}

const SUPERSEDED: &str = "本次重新连接已被后续切换取代";

/// 執行檔的大小與修改時間（毫秒，解析連結之後那個檔案的）：更新 CLI 會換掉這個檔案。
type Stamp = (u64, Option<u64>);

fn stamp(path: &Path) -> Option<Stamp> {
    std::fs::metadata(path)
        .ok()
        .map(|meta| (meta.len(), crate::native::modified_ms(&meta)))
}

/// 程序啟動時用的執行檔與那時的版本。
#[derive(Debug, Clone)]
pub struct Program {
    path: PathBuf,
    stamp: Option<Stamp>,
    version: Option<String>,
}

impl Program {
    pub fn of(path: &Path, version: Option<String>) -> Self {
        Self {
            path: path.to_path_buf(),
            stamp: stamp(path),
            version,
        }
    }

    pub fn version(&self) -> Option<&str> {
        self.version.as_deref()
    }

    /// 交給保管程序記著（後端重啟、接回這個 CLI 時照它判斷）。
    pub fn meta(&self) -> Value {
        json!({
            "path": self.path,
            "size": self.stamp.map(|stamp| stamp.0),
            "modified": self.stamp.and_then(|stamp| stamp.1),
            "version": self.version,
        })
    }

    /// 接回保管程序拿著的 CLI 時用哪一份：保管程序記著的；更早的保管程序沒記（這一版之前開的會話）時，
    /// 以接回這一刻的執行檔（`current`）為準，之後 CLI 更新了照樣提示。接回之前就更新過的看不出來，也不知道
    /// 它啟動時的版本。
    pub fn held(meta: &Value, current: impl FnOnce() -> Option<PathBuf>) -> Option<Self> {
        Self::from_meta(meta).or_else(|| current().map(|path| Self::of(&path, None)))
    }

    /// 保管程序記著的那一份；更早的保管程序沒記時是 None。
    pub fn from_meta(meta: &Value) -> Option<Self> {
        Some(Self {
            path: PathBuf::from(meta["path"].as_str()?),
            stamp: meta["size"]
                .as_u64()
                .map(|size| (size, meta["modified"].as_u64())),
            version: meta["version"].as_str().map(String::from),
        })
    }
}

/// CLI 更新了：啟動時的版本、現在的版本（問不出來時是 None）與看到的那個執行檔。
#[derive(Debug, Clone, PartialEq)]
pub struct Updated {
    pub from: Option<String>,
    pub to: Option<String>,
    stamp: Stamp,
}

/// 一個程序是用什麼設定啟動的，與重新連接走到哪裡（隨會話快照送給頁面）。
#[derive(Debug, Default)]
pub struct State {
    /// 這個程序啟動時的設定（`agents::fingerprint`）；終端與讀紀錄用的唯讀會話沒有。
    pub config: Option<String>,
    /// 這次啟動另外帶上的啟動參數（`agents::preset`），接在 `args` 前面。
    pub preset: Vec<String>,
    /// 設定改了、跟啟動時的不一樣：現在的設定（頁面照它記住忽略的是哪一次）。
    pub stale: Option<String>,
    /// 啟動時用的執行檔；終端與讀紀錄用的唯讀會話沒有。
    pub program: Option<Program>,
    /// CLI 更新了，這個程序還在用舊版本。
    pub updated: Option<Updated>,
    /// 排定了：這一輪做完就重新連接。
    pub pending: bool,
    /// 正在重新連接（結束這個程序、開新的）。
    pub running: bool,
    /// 重新連接好了：這是被取代的舊執行。
    pub done: bool,
    /// 上一次沒成功的原因。
    pub error: Option<String>,
    /// 下一次重新連接改用的工作目錄；舊程序結束前不改它的檔案與 Git 範圍。
    pub directory: Option<PathBuf>,
    /// 下一次重新連接改用的模型、強度（頁面的「切换模型」）。
    pub picked: Option<Picked>,
    window: Option<Option<u64>>,
    /// 連續幾次看到時候到了（每秒看一次）。
    settle: u8,
    account: Option<AccountReconnect>,
    /// 重啟後沒有操作可查，仍須等確定原對話才停止舊程序。
    account_recovery: bool,
}

impl State {
    pub(super) fn recover_account_reconnect(&mut self) {
        self.account_recovery = true;
        self.pending = true;
    }

    fn schedule(&mut self, current: &str) -> bool {
        self.refresh(current);
        if self.running {
            return true;
        }
        if self.stale.is_none() && !self.account_recovery {
            return false;
        }
        if !self.pending {
            self.pending = true;
            self.settle = 0;
        }
        self.error = None;
        true
    }

    pub fn launched(config: Option<String>, preset: Vec<String>) -> Self {
        Self {
            config,
            preset,
            ..Self::default()
        }
    }

    /// 記下啟動時的執行檔（看得出之後 CLI 更新了沒有）。
    pub fn with_program(self, program: Option<Program>) -> Self {
        Self { program, ..self }
    }

    /// 執行檔換了、還沒標過這一次：傳回要問版本的執行檔與現在的指紋。檔案這一刻不在（正在更新）時不算。
    fn program_changed(&self) -> Option<(PathBuf, Stamp)> {
        let program = self.program.as_ref()?;
        let now = stamp(&program.path)?;
        if Some(now) == program.stamp
            || self
                .updated
                .as_ref()
                .is_some_and(|updated| updated.stamp == now)
        {
            return None;
        }
        Some((program.path.clone(), now))
    }

    /// 標出 CLI 更新了（`to` 是新的版本）。
    fn mark_updated(&mut self, to: Option<String>, stamp: Stamp) {
        self.updated = Some(Updated {
            from: self
                .program
                .as_ref()
                .and_then(|program| program.version.clone()),
            to,
            stamp,
        });
        // 又更新了一次：上一次沒成功的原因不再算數。
        self.error = None;
    }

    /// 現在的設定是 `current`：跟啟動時不一樣就是還在用舊的；改回原本的就不必重新連接了。
    /// 變了傳回 true。
    pub fn refresh(&mut self, current: &str) -> bool {
        let stale = self
            .config
            .as_deref()
            .filter(|config| *config != current)
            .map(|_| current.to_string());
        if stale == self.stale {
            return false;
        }
        // 設定改回原本的：不必為了設定重新連接（CLI 更新了的、排定換模型的照樣要）。
        if stale.is_none()
            && self.updated.is_none()
            && self.directory.is_none()
            && self.picked.is_none()
            && self.window.is_none()
            && self.account.is_none()
            && !self.account_recovery
        {
            self.pending = false;
            self.settle = 0;
        }
        // 設定又變了：上一次沒成功的原因不再算數。
        self.error = None;
        self.stale = stale;
        true
    }

    /// 還在用舊的設定、排定了或正在做：頁面上有提示，相關的變化要通知頁面。
    pub fn active(&self) -> bool {
        self.stale.is_some() || self.updated.is_some() || self.pending || self.running
    }

    /// 程序自己結束了（不是重新連接結束的）：排定的、還在用舊設定的都不用了。
    pub fn exited(&mut self) {
        if !self.running {
            if let Some(account) = self.account.take() {
                account.report("nextLaunch", None, None);
            }
            self.account_recovery = false;
            self.stale = None;
            self.updated = None;
            self.pending = false;
            self.directory = None;
            self.window = None;
            self.settle = 0;
        }
    }

    /// 這一秒該不該開始重新連接。`ready`：這一輪做完了（CLI 空著、沒有背景命令、沒有在送的訊息、
    /// 最近沒有輸入）。排定了、連續 `SETTLE` 次都做完了才開始；看著的時候先擋住佇列（`Hold`），
    /// 排隊的訊息等重新連接之後送給新的 CLI。
    fn tick(&mut self, ready: bool) -> Tick {
        if self.running {
            return Tick::Hold;
        }
        if !self.pending || !ready {
            self.settle = 0;
            return Tick::Idle;
        }
        self.settle += 1;
        if self.settle < SETTLE {
            return Tick::Hold;
        }
        self.settle = 0;
        self.running = true;
        if let Some(account) = &self.account {
            account.report("reconnecting", None, None);
        }
        Tick::Start
    }

    pub fn snapshot(&self) -> Option<Value> {
        if self.stale.is_none()
            && self.updated.is_none()
            && !self.pending
            && !self.running
            && !self.done
            && self.error.is_none()
        {
            return None;
        }
        let mut value = json!({});
        if let Some(config) = &self.stale {
            value["config"] = Value::from(config.as_str());
        }
        if let Some(updated) = &self.updated {
            value["updated"] = json!({ "from": updated.from, "to": updated.to });
        }
        for (key, on) in [
            ("pending", self.pending),
            ("running", self.running),
            ("done", self.done),
        ] {
            if on {
                value[key] = Value::from(true);
            }
        }
        if let Some(error) = &self.error {
            value["error"] = Value::from(error.as_str());
        }
        if let Some(directory) = &self.directory {
            value["directory"] = Value::from(directory.to_string_lossy().as_ref());
        }
        if let Some(picked) = &self.picked {
            if let Some(model) = &picked.model {
                value["model"] = Value::from(model.as_str());
            }
            if let Some(effort) = &picked.effort {
                value["effort"] = Value::from(effort.as_str());
            }
        }
        Some(value)
    }
}

/// 每秒的迴圈（queue.rs）問的：沒排定（`Idle`，佇列照常）、時候快到了或正在做（`Hold`，佇列先不送）、
/// 現在開始（`Start`，已經標成正在做，呼叫端在背景呼叫 `Manager::run_reconnect`）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tick {
    Idle,
    Hold,
    Start,
}

/// 排定的重新連接這一秒該不該開始（見 `State::tick`）：這一輪做完了、沒有背景命令，沒有在送的
/// 訊息、最近沒有輸入、輸入框裡也沒有還沒送出的字。
pub fn tick(runtime: &Runtime, cli: CliState, detail: CliDetail, at: u64) -> Tick {
    let Ok(_input) = runtime.input_gate.try_lock() else {
        return Tick::Hold;
    };
    if runtime.queue.lock().unwrap().input_frozen() {
        return Tick::Hold;
    }
    let quiet = runtime.sending.load(Ordering::Relaxed) == 0
        && at.saturating_sub(runtime.input_at.load(Ordering::Relaxed)) >= QUIET_MS
        && !runtime.typing.load(Ordering::Relaxed)
        && runtime.queue.lock().unwrap().at_rest(at);
    let ready = cli == CliState::Idle && !detail.shells && quiet;
    runtime.reconnect.lock().unwrap().tick(ready)
}

/// 這段對話最後用的設定：恢復時帶回去，在會話裡改過的模型、審批模式、思考強度不會變回開始時的。
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Last {
    pub model: Option<String>,
    pub mode: Option<String>,
    pub effort: Option<String>,
    /// 模型與強度是頁面剛選的（「重新连接以切换模型」），不是照紀錄或狀態列推回來的：外掛照它優先。
    pub picked: bool,
}

impl Last {
    /// 頁面選的模型、強度蓋過這段對話最後用的；選了模型沒選強度時不沿用舊的強度（新模型可能沒有那一檔）。
    pub fn with_picked(self, picked: Option<&Picked>) -> Self {
        let Some(picked) = picked else {
            return self;
        };
        Self {
            effort: picked.effort.clone().or(if picked.model.is_some() {
                None
            } else {
                self.effort
            }),
            model: picked.model.clone().or(self.model),
            mode: if picked.auto_mode {
                Some("auto".into())
            } else {
                self.mode
            },
            picked: picked.model.is_some() || picked.effort.is_some(),
        }
    }
}

/// 頁面要求重新連接時順便換的模型、強度（只作用於這個會話：照啟動參數帶給 CLI，不改它的共用設定檔）。
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Picked {
    pub(crate) auto_mode: bool,
    pub model: Option<String>,
    pub effort: Option<String>,
}

impl Picked {
    /// 頁面送來的值：模型名稱不能是空的、太長、帶控制字元或以 `-` 開頭（會被當成旗標）；強度另外照 CLI 檢查。
    pub fn checked(model: Option<String>, effort: Option<String>) -> Result<Option<Self>> {
        let clean = |value: Option<String>, max: usize| -> Result<Option<String>> {
            let Some(value) = value.map(|value| value.trim().to_owned()) else {
                return Ok(None);
            };
            if value.is_empty()
                || value.len() > max
                || value.starts_with('-')
                || value.chars().any(char::is_control)
            {
                bail!("模型或思考强度格式有误");
            }
            Ok(Some(value))
        };
        let model = clean(model, 240)?;
        let effort = clean(effort, 16)?;
        Ok((model.is_some() || effort.is_some()).then_some(Self {
            model,
            effort,
            auto_mode: false,
        }))
    }
}

/// 重新連接時的參數（跟前端恢復時的 `recovery` 一樣，照 CLI：harness/ 的 `Cli::resume_args`）：原本啟動時
/// 帶的照樣帶，模型、審批模式、思考強度換成這段對話最後用的，接著 `conversation` 那段對話。還沒有對話
/// （一句話都還沒說）時直接重新開始，不用「接著最近的對話」（那可能是別的）。
pub fn resume_args(
    agent: &str,
    args: &[String],
    conversation: Option<&str>,
    last: &Last,
) -> Vec<String> {
    match Kind::of(agent).cli() {
        Some(cli) => cli.resume_args(args, conversation, last),
        None => args.to_vec(),
    }
}

/// 試一次的結果：換好了，或這一刻還不能做（有訊息在送、CLI 開始忙了），等下一次。
enum Attempt {
    Done(Box<SessionInfo>),
    Busy,
}

/// 能重新連接的會話：執行中、接得回原來對話的 CLI（Claude Code、Codex；附屬終端、終端與其他 CLI
/// 不算）。`agent` 只看那個 CLI。
fn reconnectable(runtime: &Runtime, agent: Option<&str>) -> bool {
    let info = runtime.info.lock().unwrap();
    info.status == "running"
        && info.parent.is_none()
        && runtime.pid.is_some()
        && Kind::of(&info.agent).resumes()
        && agent.is_none_or(|agent| info.agent == agent)
}

/// 等讀輸出的執行緒記下程序結束了（最多 `limit` 毫秒）。
fn wait_exit(runtime: &Runtime, limit: u64) -> bool {
    let start = now();
    loop {
        if runtime.info.lock().unwrap().status != "running" {
            return true;
        }
        if now().saturating_sub(start) >= limit {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

impl Manager {
    /// 這個 CLI 用那一組配置（刪掉了就是預設的）現在的設定（程序、環境變數、啟動參數，以及 CLI
    /// 自己的設定檔）的指紋。
    fn current_config(&self, agent: &str, profile: Option<&str>) -> Result<String> {
        let resolved = self.agent(agent)?;
        let profiles = self.profiles(agent)?;
        let profile = profiles.pick(profile);
        self.launch_fingerprint(agent, &resolved.executable, profile)
    }

    /// 啟動時的設定指紋：程序、這一組配置的環境變數與參數，加上 CLI 自己的設定檔（settings.json、
    /// CLAUDE.md、config.toml…）現在的內容。之後哪一樣改了，這個程序就還在用舊的。
    pub(super) fn launch_fingerprint(
        &self,
        agent: &str,
        executable: &str,
        profile: &agents::Profile,
    ) -> Result<String> {
        let base = format!(
            "{}-{}",
            agents::fingerprint(executable, &profile.env, &profile.args),
            agents::files::stamp(&self.config_files(agent))
        );
        let base = match self.agent_no_tui(agent) {
            Some(true) => format!("{base}-nt1"),
            Some(false) => format!("{base}-nt0"),
            None => base,
        };
        // 只在打開時多一段：沒開的會話部署後指紋不變，不會誤判成要重新連接。
        let base = if self.agent_task_tools(agent) == Some(true) {
            format!("{base}-tt1")
        } else {
            base
        };
        Ok(with_account_generation(
            base,
            self.account_generation(agent)?,
        ))
    }

    fn account_generation(&self, agent: &str) -> Result<u64> {
        if uses_account_generation(agent) {
            Ok(self
                .store
                .agent_account_slot(agent)?
                .map_or(0, |slot| slot.generation))
        } else {
            Ok(0)
        }
    }

    pub(super) fn held_fingerprint(&self, agent: &str, meta: &Value) -> (Option<String>, bool) {
        let saved = meta["config"].as_str().map(String::from);
        if !uses_account_generation(agent) {
            return (saved, false);
        }
        let pending = match self.account_generation(agent) {
            Ok(0) => saved
                .as_deref()
                .is_some_and(|config| fingerprint_generation(config) != 0),
            Ok(generation) => {
                meta["accountFingerprint"] != true
                    || !saved
                        .as_ref()
                        .is_some_and(|config| config.ends_with(&format!("-acct{generation}")))
            }
            Err(error) => {
                crate::log_warn!("无法读取 {agent} 账号世代，将核对原对话后重新连接：{error:#}");
                true
            }
        };
        (saved, pending)
    }

    /// 設定 → Agent 改了：正在跑的這個 CLI 的會話照它那一組配置現在的設定標出還在用舊的（改回原本的
    /// 就取消）。
    pub(super) fn config_changed(&self, agent: &str) {
        let mut touched = false;
        for runtime in self.live_runtimes() {
            if !reconnectable(&runtime, Some(agent)) {
                continue;
            }
            let profile = runtime.info.lock().unwrap().profile.clone();
            let Ok(current) = self.current_config(agent, profile.as_deref()) else {
                continue;
            };
            if runtime.reconnect.lock().unwrap().refresh(&current) {
                runtime.touch();
                touched = true;
            }
        }
        if touched {
            self.changed.notify_waiters();
        }
    }

    /// CLI 更新了（執行檔換了）：正在跑的會話標出還在用舊版本，頁面提示重新連接；傳回這次新標出的會話數。
    /// 只看執行檔的大小與修改時間；換了才問一次新版本（`cli_version` 照檔案記著）。打開設定 → Agent、讀 CLI
    /// 狀態時才比對，不在背景定時看。
    pub fn check_programs(&self) -> usize {
        let mut marked = 0;
        let search = self.native.search_list();
        let home = self
            .native
            .home
            .clone()
            .filter(|p| p.is_dir())
            .unwrap_or_else(std::env::temp_dir);
        for runtime in self.live_runtimes() {
            if !reconnectable(&runtime, None) {
                continue;
            }
            let Some((path, now)) = runtime.reconnect.lock().unwrap().program_changed() else {
                continue;
            };
            let version =
                super::cli_version(&path, agents::child_path(&path, &search).as_ref(), &home);
            runtime.reconnect.lock().unwrap().mark_updated(version, now);
            runtime.touch();
            marked += 1;
        }
        if marked > 0 {
            self.changed.notify_waiters();
        }
        marked
    }

    fn reconnect_target(&self, id: &str) -> Result<Arc<Runtime>> {
        let runtime = self
            .live
            .lock()
            .unwrap()
            .get(id)
            .cloned()
            .context("会话不在运行，用「恢复」接着做")?;
        if !reconnectable(&runtime, None) {
            bail!("只有运行中、可恢复对话的 CLI 会话能重新连接");
        }
        Ok(runtime)
    }

    /// 頁面按了「重新连接」：這一輪做完了（CLI 空著、沒有在送的訊息）就現在做，傳回新的會話；
    /// 還在工作就排定，做完再由後端自己做（傳回 `None`）。只剩背景命令在跑、或輸入框裡還有沒送出
    /// 的字時照樣現在做（是你按的，頁面上寫明它們會一起結束、丟掉）。
    pub fn reconnect(&self, id: &str) -> Result<Option<SessionInfo>> {
        self.reconnect_window(id, None)
    }
    pub(super) fn reconnect_window(
        &self,
        id: &str,
        window: Option<Option<u64>>,
    ) -> Result<Option<SessionInfo>> {
        let runtime = self.reconnect_target(id)?;
        let idle = matches!(
            self.cli_state(&runtime),
            CliState::Idle | CliState::Background
        ) && runtime.sending.load(Ordering::Relaxed) == 0;
        {
            let mut state = runtime.reconnect.lock().unwrap();
            if state.running {
                bail!("正在重新连接");
            }
            if window.is_some() {
                state.window = window;
            }
            state.error = None;
            state.settle = 0;
            if idle {
                state.running = true;
                state.pending = false;
                if let Some(account) = &state.account {
                    account.report("reconnecting", None, None);
                }
            } else {
                state.pending = true;
            }
        }
        runtime.touch();
        self.changed.notify_waiters();
        if !idle {
            return Ok(None);
        }
        self.finish(&runtime, self.attempt(&runtime, true))
    }

    /// 重新連接並換模型、強度（只作用於這個會話）：新的程序照啟動參數用它們，CLI 共用設定檔裡的預設不動，
    /// 其他會話與之後開的新會話不受影響。強度照 CLI 檢查；這一輪還沒做完時跟一般重新連接一樣排定。
    pub fn reconnect_with(&self, id: &str, picked: Option<Picked>) -> Result<Option<SessionInfo>> {
        let Some(picked) = picked else {
            return self.reconnect(id);
        };
        let runtime = self.reconnect_target(id)?;
        let agent = runtime.info.lock().unwrap().agent.clone();
        if let Some(cli) = Kind::of(&agent).cli() {
            cli.check_profile(picked.effort.as_deref(), None)?;
        }
        {
            let mut state = runtime.reconnect.lock().unwrap();
            if state.running {
                bail!("正在重新连接，请稍后重试");
            }
            let mut picked = picked;
            if let Some(previous) = state.picked.as_ref() {
                if picked.auto_mode {
                    picked.model = previous.model.clone();
                    picked.effort = previous.effort.clone();
                }
                picked.auto_mode |= previous.auto_mode;
            }
            state.picked = Some(picked);
        }
        self.reconnect(id)
    }

    /// 換目錄與一般重新連接共用輸入鎖、閒置判斷與排隊訊息交接；驗證失敗時不動舊程序。
    pub fn change_directory(
        &self,
        id: &str,
        path: &str,
    ) -> Result<(Option<SessionInfo>, bool, PathBuf)> {
        let runtime = self.reconnect_target(id)?;
        let current = self.work_dir(id)?.context("工作目录不存在")?;
        let target = super::directory::resolve(&current, path, self.native.home.as_deref())?;
        let info = runtime.info.lock().unwrap().clone();
        super::directory::within_worktree(&info, &target)?;
        {
            let mut state = runtime.reconnect.lock().unwrap();
            if state.running {
                bail!("正在重新连接，请稍后重试");
            }
            if target
                == crate::winpath::strip_verbatim_path(
                    std::fs::canonicalize(&current).unwrap_or(current),
                )
            {
                state.directory = None;
                // 排定中的換模型照樣要做：只有為了換目錄而排定的才取消。
                if state.stale.is_none()
                    && state.updated.is_none()
                    && state.picked.is_none()
                    && state.window.is_none()
                {
                    state.pending = false;
                }
                state.error = None;
                drop(state);
                runtime.touch();
                return Ok((None, false, target));
            }
            state.directory = Some(target.clone());
        }
        let next = self.reconnect(id)?;
        let pending = next.is_none();
        Ok((next, pending, target))
    }

    /// 會話換一組配置：記下新的那一組（恢復、分叉也照它）。環境變數或啟動參數跟現在跑的不一樣，就跟
    /// 改了設定一樣要重新連接：這一輪做完了就現在做（傳回 `Some`，新的會話），還在工作就排定（`None`，
    /// `pending` 為真）；一樣的只是換個名字，不必重開。
    pub fn switch_profile(&self, id: &str, profile: &str) -> Result<(Option<SessionInfo>, bool)> {
        let runtime = self.reconnect_target(id)?;
        let agent = runtime.info.lock().unwrap().agent.clone();
        if !self.profiles(&agent)?.has(profile) {
            bail!("没有这组配置");
        }
        let info = {
            let mut info = runtime.info.lock().unwrap();
            info.profile = Some(profile.to_string());
            info.clone()
        };
        self.store.save_session(&info)?;
        let current = self.current_config(&agent, Some(profile))?;
        let stale = {
            let mut state = runtime.reconnect.lock().unwrap();
            state.refresh(&current);
            state.stale.is_some()
        };
        runtime.touch();
        self.changed.notify_waiters();
        if !stale {
            return Ok((None, false));
        }
        let replaced = self.reconnect(id)?;
        let pending = replaced.is_none();
        Ok((replaced, pending))
    }

    /// 取消排定的重新連接。
    pub fn cancel_reconnect(&self, id: &str) -> Result<()> {
        let runtime = self.reconnect_target(id)?;
        let mut state = runtime.reconnect.lock().unwrap();
        if state.running {
            bail!("已经在重新连接了");
        }
        state.pending = false;
        if let Some(account) = state.account.take() {
            account.report("failed", None, Some("已取消重新连接"));
        }
        state.account_recovery = false;
        state.directory = None;
        state.picked = None;
        state.window = None;
        state.settle = 0;
        drop(state);
        runtime.touch();
        self.changed.notify_waiters();
        Ok(())
    }

    /// 設定頁的「重新连接」：這個 CLI 還在用舊設定的會話全部排定（空著的一兩秒內就做，工作中的
    /// 做完這一輪再做，只剩背景命令在跑、輸入框裡還有字的等你在會話裡按）；傳回排定了幾個。
    pub fn reconnect_stale(&self, agent: &str) -> Result<usize> {
        if !Kind::of(agent).resumes() {
            bail!("不支持此 CLI");
        }
        let mut count = 0;
        for runtime in self.live_runtimes() {
            if !reconnectable(&runtime, Some(agent)) {
                continue;
            }
            let mut state = runtime.reconnect.lock().unwrap();
            if (state.stale.is_none() && state.updated.is_none()) || state.running {
                continue;
            }
            count += 1;
            if !state.pending {
                state.pending = true;
                state.error = None;
                drop(state);
                runtime.touch();
            }
        }
        self.changed.notify_waiters();
        Ok(count)
    }

    /// 設定 → Agent 的「将正在运行的 N 个会话切换到此配置」：這個 CLI 正在跑的會話全部記下新的那一組，
    /// 設定不一樣的只排定、不現在做，交給每秒的迴圈（`tick`）：空著而且安靜的一兩秒內就做，工作中的做完這一輪，
    /// 只剩背景命令在跑、輸入框裡還有字的等你在會話裡按（不像會話裡按「切换配置」那樣現在就結束程序）。團隊
    /// 成員的會話一樣切換。傳回每個會話的結果：`scheduled`（排定了）、`same`（設定一樣，不必重開）、`skipped`
    /// （接不回原來的對話：附屬終端、終端、其他 CLI、沒有程序的）。
    pub fn apply_profile(&self, agent: &str, profile: &str) -> Result<Vec<(String, &'static str)>> {
        if !self.profiles(agent)?.has(profile) {
            bail!("没有这组配置");
        }
        let current = self.current_config(agent, Some(profile))?;
        let mut results = Vec::new();
        for runtime in self.live_runtimes() {
            let info = runtime.info.lock().unwrap().clone();
            if info.agent != agent || info.status != "running" || info.parent.is_some() {
                continue;
            }
            if !reconnectable(&runtime, Some(agent)) {
                results.push((info.id, "skipped"));
                continue;
            }
            self.set_reconnect_profile(&runtime, profile)?;
            let mut state = runtime.reconnect.lock().unwrap();
            if state
                .account
                .as_ref()
                .is_some_and(|account| account.expected != current || account.profile != profile)
            {
                state
                    .account
                    .take()
                    .unwrap()
                    .report("failed", None, Some(SUPERSEDED));
                state.account_recovery = true;
            }
            let scheduled = state.schedule(&current);
            drop(state);
            runtime.touch();
            results.push((info.id, if scheduled { "scheduled" } else { "same" }));
        }
        self.changed.notify_waiters();
        Ok(results)
    }

    fn set_reconnect_profile(&self, runtime: &Runtime, profile: &str) -> Result<()> {
        let mut info = runtime.info.lock().unwrap();
        let mut updated = info.clone();
        updated.profile = Some(profile.to_owned());
        anyhow::ensure!(self.store.update_session(&updated)?, "会话已不存在");
        *info = updated;
        Ok(())
    }

    /// 換號沿用一鍵切換排程；未指定配置時，各會話維持自己的配置。每個操作持有自己的結果，執行只留弱參照。
    pub(crate) fn schedule_account_reconnect(
        &self,
        agent: &str,
        profile: Option<&str>,
        generation: u64,
    ) -> Result<Vec<AccountReconnectRow>> {
        self.schedule_account_reconnect_before_register(agent, profile, generation, |_| {})
    }

    fn schedule_account_reconnect_before_register(
        &self,
        agent: &str,
        profile: Option<&str>,
        generation: u64,
        before_register: impl Fn(&Runtime),
    ) -> Result<Vec<AccountReconnectRow>> {
        let sleeping = {
            let db = self.store.0.lock().unwrap();
            let mut stmt = db.prepare(
                "SELECT session_id FROM team_members WHERE agent=?1 AND sleeping_at IS NOT NULL",
            )?;
            let rows = stmt.query_map([agent], |row| row.get(0))?;
            rows.collect::<rusqlite::Result<HashSet<String>>>()?
        };
        let mut results = sleeping
            .iter()
            .cloned()
            .map(|id| account_row(id, "nextLaunch", None))
            .collect::<Vec<_>>();
        let current_generation = self.account_generation(agent);
        for runtime in self.live_runtimes() {
            let info = runtime.info.lock().unwrap().clone();
            if info.agent != agent
                || info.parent.is_some()
                || sleeping.contains(&info.id)
                || (info.status != "running" && !runtime.reconnect.lock().unwrap().running)
            {
                continue;
            }
            if runtime.pid.is_none() || !Kind::of(agent).resumes() {
                results.push(account_row(info.id, "nextLaunch", None));
                continue;
            }
            let prepare = || -> Result<(String, String)> {
                anyhow::ensure!(
                    current_generation
                        .as_ref()
                        .is_ok_and(|current| *current == generation),
                    "无法确认本次切换的账号世代"
                );
                let profiles = self.profiles(agent)?;
                if profile.is_some_and(|profile| !profiles.has(profile)) {
                    bail!("所选配置已不存在");
                }
                let wanted = &profiles.pick(profile.or(info.profile.as_deref())).id;
                let current = self.current_config(agent, Some(wanted))?;
                anyhow::ensure!(
                    fingerprint_generation(&current) == generation,
                    "本次切换的账号世代已变化"
                );
                if let Some(profile) = profile {
                    self.set_reconnect_profile(&runtime, profile)?;
                }
                Ok((current, wanted.clone()))
            };
            let mut state = runtime.reconnect.lock().unwrap();
            if state
                .account
                .as_ref()
                .is_some_and(|account| account.generation != generation)
            {
                state
                    .account
                    .take()
                    .unwrap()
                    .report("failed", None, Some(SUPERSEDED));
                state.account_recovery = state.pending || state.running;
            }
            drop(state);
            let prepared = prepare();
            before_register(&runtime);

            // 退出先更新 info.status，再持 reconnect 鎖清理。登記期間保留兩把鎖：
            // 已退出就不新排定；若退出在登記之後，exited() 會收尾這筆結果。
            let latest = runtime.info.lock().unwrap();
            let mut state = runtime.reconnect.lock().unwrap();
            // 一鍵切換可能已為了重連停止舊程序，此時仍由進行中的重連回報結果。
            if latest.status != "running" && !state.running {
                results.push(account_row(info.id, "nextLaunch", None));
                continue;
            }

            let (current, wanted) = match prepared {
                Ok(current) => current,
                Err(error) => {
                    drop(state);
                    drop(latest);
                    crate::log_warn!("无法为会话 {} 排定账号切换后的重新连接：{error:#}", info.id);
                    results.push(account_row(
                        info.id,
                        "failed",
                        Some("无法为该会话保存或核对重新连接配置".into()),
                    ));
                    continue;
                }
            };
            if state
                .account
                .as_ref()
                .is_some_and(|account| account.expected != current || account.profile != wanted)
            {
                state
                    .account
                    .take()
                    .unwrap()
                    .report("failed", None, Some(SUPERSEDED));
                state.account_recovery = state.pending || state.running;
            }
            if state.schedule(&current) {
                let row = account_row(
                    info.id,
                    if state.running {
                        "reconnecting"
                    } else {
                        "scheduled"
                    },
                    None,
                );
                let account = state.account.get_or_insert_with(|| AccountReconnect {
                    expected: current,
                    generation,
                    profile: wanted,
                    rows: Vec::new(),
                });
                account.rows.retain(|row| row.strong_count() > 0);
                account.rows.push(Arc::downgrade(&row));
                results.push(row);
            }
            drop(state);
            drop(latest);
            runtime.touch();
        }
        self.changed.notify_waiters();
        Ok(results)
    }

    /// 每秒的迴圈裡排定了、時候到了的（`tick` 傳回 `Start`，已經標成正在做）：在背景執行緒裡做。
    pub fn run_reconnect(&self, runtime: &Arc<Runtime>) {
        let _ = self.finish(runtime, self.attempt(runtime, false));
    }

    fn statusline_ready(&self, id: &str, since: u64) -> bool {
        let Some(line) = self.statusline(id) else {
            return false;
        };
        if !line["at"].as_u64().is_some_and(|at| at >= since) {
            return false;
        }
        match self.agent_of(id).and_then(|agent| Kind::of(&agent).cli()) {
            Some(cli) => cli.statusline_ready(&line),
            None => line.is_object(),
        }
    }

    /// 記下這一次的結果並通知各頁面：換好了（舊的這個標成已取代），還不能做就照舊排定，
    /// 失敗了寫明原因（不再自己重試）。
    fn finish(
        &self,
        runtime: &Arc<Runtime>,
        result: Result<Attempt>,
    ) -> Result<Option<SessionInfo>> {
        let old_conversation = runtime.info.lock().unwrap().agent_session_id.clone();
        let actual_config = match &result {
            Ok(Attempt::Done(info)) => self
                .live_runtime(&info.id)
                .and_then(|next| next.reconnect.lock().unwrap().config.clone()),
            _ => None,
        };
        let mut state = runtime.reconnect.lock().unwrap();
        state.running = false;
        state.settle = 0;
        let outcome = match result {
            Ok(Attempt::Done(info)) => {
                if let Some(account) = state.account.take() {
                    if actual_config.as_deref() == Some(account.expected.as_str())
                        && info.profile.as_deref() == Some(account.profile.as_str())
                        && old_conversation.is_some()
                        && old_conversation == info.agent_session_id
                    {
                        account.report("reconnected", Some(&info.id), None);
                    } else {
                        account.report(
                            "failed",
                            None,
                            Some("接替会话未使用本次切换的账号世代、配置或原对话"),
                        );
                    }
                }
                state.account_recovery = false;
                state.window = None;
                state.done = true;
                state.pending = false;
                state.stale = None;
                state.directory = None;
                Ok(Some(*info))
            }
            Ok(Attempt::Busy) => {
                if let Some(account) = &state.account {
                    account.report("scheduled", None, None);
                }
                state.pending = true;
                Ok(None)
            }
            Err(error) => {
                if let Some(account) = state.account.take() {
                    account.report("failed", None, Some(&error.to_string()));
                }
                state.account_recovery = false;
                state.pending = false;
                // 換模型沒成功：原因寫在提示條上（`error`），選的模型不留著，之後無關的重新連接（CLI 更新、換號）
                // 不會套用它。
                state.picked = None;
                state.window = None;
                state.error = Some(error.to_string());
                Err(error)
            }
        };
        drop(state);
        // 重新連接途中換了配置（一鍵切換碰上正在重新連接的會話）：新的會話照開始時讀到的那一組開，跟原會話現在
        // 記的不一樣時，新的會話跟著記下那一組並排定，由每秒的迴圈再重新連接一次。
        if let Ok(Some(next)) = &outcome {
            let wanted = runtime.info.lock().unwrap().profile.clone();
            if let Some(wanted) =
                wanted.filter(|wanted| next.profile.as_deref() != Some(wanted.as_str()))
            {
                let _ = self.follow_profile(&next.id, &wanted);
            }
        }
        runtime.touch();
        self.changed.notify_waiters();
        outcome
    }

    /// 換好的新會話改記 [profile] 這一組：設定跟它開起來的不一樣就排定（交給每秒的迴圈，不現在結束程序）。
    fn follow_profile(&self, id: &str, profile: &str) -> Result<()> {
        let runtime = self.reconnect_target(id)?;
        let agent = runtime.info.lock().unwrap().agent.clone();
        if !self.profiles(&agent)?.has(profile) {
            return Ok(());
        }
        let info = {
            let mut info = runtime.info.lock().unwrap();
            info.profile = Some(profile.to_string());
            info.clone()
        };
        self.store.save_session(&info)?;
        let current = self.current_config(&agent, Some(profile))?;
        {
            let mut state = runtime.reconnect.lock().unwrap();
            state.refresh(&current);
            if state.stale.is_some() && !state.running {
                state.pending = true;
                state.settle = 0;
            }
        }
        runtime.touch();
        Ok(())
    }

    /// 這段對話最後用的模型、審批模式與思考強度：Claude Code 先看 statusLine（最新），再看紀錄；
    /// Codex 看它的紀錄。
    fn last_settings(&self, info: &SessionInfo, page: Option<&Transcript>) -> Last {
        let status = page
            .into_iter()
            .flat_map(|page| page.events.iter().rev())
            .find_map(|event| match event {
                Event::Status(status) => Some(status.clone()),
                _ => None,
            })
            .unwrap_or_default();
        // 照 CLI（harness/ 的 `Cli::last`：Claude Code 的 statusLine 比紀錄新）。
        match Kind::of(&info.agent).cli() {
            Some(cli) => cli.last(status, self.statusline(&info.id).as_ref()),
            None => Last {
                model: status.model,
                mode: None,
                effort: status.effort,
                picked: false,
            },
        }
    }

    /// 結束這個程序並等它真的結束：先送 SIGHUP（跟「结束」一樣，CLI 會把紀錄寫好），太久沒結束才
    /// 強制結束。
    fn stop(&self, runtime: &Runtime) -> Result<()> {
        runtime.ending.store(true, Ordering::Relaxed);
        if let Some(killer) = runtime.killer.lock().unwrap().as_mut() {
            let _ = killer.kill();
        }
        if wait_exit(runtime, STOP_MS) {
            return Ok(());
        }
        // 照 PID 強制結束（Unix 的 SIGKILL）。沒有訊號的系統（Windows）不照 PID 結束：再結束一次就是強制結束
        // 這個會話的 Job（第一次是關掉 ConPTY，見 `holder::Hangup`；保管程序拿著的也一樣）。
        if let Some(pid) = runtime.pid {
            let sent = crate::system::process::signal(pid, crate::system::process::Signal::Kill);
            if sent.is_err_and(|error| error.kind() == std::io::ErrorKind::Unsupported) {
                if let Some(killer) = runtime.killer.lock().unwrap().as_mut() {
                    let _ = killer.kill();
                }
            }
        }
        if wait_exit(runtime, KILL_MS) {
            return Ok(());
        }
        bail!("CLI 迟迟没有结束，没能重新连接")
    }

    /// 恢復一個已經結束的會話（後端重啟停掉的、自己結束的）：照這段對話最後用的模型、審批模式、
    /// 思考強度接著同一段對話開新的，跟頁面上按「恢复」一樣取代原會話（名稱、置頂、目標、worktree
    /// 跟過去），配置照原本那一組（刪掉了就用預設的）。已經有接替它的新會話（例如另一台剛按過、
    /// 一鍵恢復按了兩次）就給那一個，不重複開。
    pub fn restore(&self, id: &str) -> Result<SessionInfo> {
        self.restore_with_policy(id, Vec::new(), None, true)
    }

    /// 同 [`Self::restore`]，但允許附加額外的環境變數（例如團隊協作注入的 `TAP_CODE_TEAM_ID`／`TAP_CODE_TEAM_ROLE`）。
    pub fn restore_with_env(
        &self,
        id: &str,
        extra_env: Vec<(String, String)>,
    ) -> Result<SessionInfo> {
        self.restore_with_policy(id, extra_env, None, false)
    }

    pub(crate) fn resume_handoff_seat(
        &self,
        id: &str,
        extra_env: Vec<(String, String)>,
        target: String,
    ) -> Result<SessionInfo> {
        self.restore_with_policy(id, extra_env, Some(target), false)
    }

    fn restore_with_policy(
        &self,
        id: &str,
        extra_env: Vec<(String, String)>,
        reserved_id: Option<String>,
        reuse_native: bool,
    ) -> Result<SessionInfo> {
        let same_conversation = reserved_id.is_some();
        uuid::Uuid::parse_str(id).context("会话不存在")?;
        anyhow::ensure!(
            !self.store.leader_input_frozen(id)?,
            "统筹交接期间不能唤醒此会话"
        );
        let info = self.store.session(id).context("会话不存在")?;
        if info.status == "running" {
            bail!("会话还在运行，不用恢复");
        }
        if let Some(next) = self.running_replacement(id)? {
            if same_conversation {
                if reserved_id.as_deref() != Some(next.id.as_str()) {
                    return Err(self.native_conflict(&next));
                }
                anyhow::ensure!(
                    info.agent_session_id.is_some()
                        && next.agent_session_id == info.agent_session_id,
                    "无法接回原统筹的原生对话"
                );
                return Ok(next);
            }
            return Ok(reuse_session(next));
        }
        if let Some(next) = self
            .store
            .sessions()?
            .into_iter()
            .filter(|session| {
                session.replaces.as_deref() == Some(id) && session.status != "running"
            })
            .max_by_key(|session| session.created_at)
        {
            anyhow::ensure!(!same_conversation, "无法接回原统筹的原生对话");
            return Ok(next);
        }
        if same_conversation {
            anyhow::ensure!(
                self.work_dir(id)?.is_some_and(|path| path.is_dir()),
                "原统筹工作目录不可用"
            );
        }
        // 先讀這段對話：跟上 CLI 在裡面 /clear、/resume 之後換的對話，也拿到最後的設定。
        let page = self.transcript(id, Window::Tail)?;
        let info = self.store.session(id).context("会话不存在")?;
        let conversation = page
            .as_ref()
            .filter(|page| page.available)
            .and(info.agent_session_id.clone());
        if same_conversation {
            anyhow::ensure!(
                conversation.as_deref().is_some_and(|id| !id.is_empty()),
                "无法接回原统筹的原生对话"
            );
        }
        let last = self.last_settings(&info, page.as_ref());
        let args = resume_args(&info.agent, &info.args, conversation.as_deref(), &last);
        let profile = if same_conversation {
            // 回程只接回休假前的配置；配置不存在時不能改用預設帳號。
            if let Some(profile) = info.profile.as_deref() {
                anyhow::ensure!(
                    self.profiles(&info.agent)?.has(profile),
                    "原统筹的启动配置已不存在"
                );
            }
            info.profile.clone()
        } else {
            self.profiles(&info.agent)
                .ok()
                .zip(info.profile.clone())
                .filter(|(profiles, id)| profiles.has(id))
                .map(|(_, id)| id)
        };
        self.create_with_options(
            Launch {
                project_id: info.project_id.clone(),
                agent: info.agent.clone(),
                args,
                title: None,
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(info.id.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                profile,
                owner_backend_id: info.owner_backend_id.clone(),
                owner_project_id: info.owner_project_id.clone(),
                pool_share_id: info.pool_share_id.clone(),
                pool_replica_id: info.pool_replica_id.clone(),
            },
            LaunchOptions {
                extra_env,
                reserved_id,
                reuse_native,
                ..LaunchOptions::default()
            },
        )
    }

    /// 結束舊的 CLI、用現在的設定接著同一段對話開新的。拿到輸入的入口之後再確認一次這一刻能做：
    /// 有訊息在送或等著送、剛有輸入（頁面剛送出的，CLI 可能還沒開始忙）、CLI 不空著，就先不做
    /// （`Busy`）。新的開不了的情況（找不到 CLI、會話已達上限）先擋下，不先結束舊的。
    fn attempt(&self, runtime: &Arc<Runtime>, allow_background: bool) -> Result<Attempt> {
        let (id, agent, project_id) = {
            let info = runtime.info.lock().unwrap();
            (info.id.clone(), info.agent.clone(), info.project_id.clone())
        };
        if self.is_project_removing(&project_id) {
            bail!("所属项目正在移除");
        }
        if !self.agent(&agent)?.available {
            bail!("执行机器上找不到 CLI，先在「设置 → Agent」改好程序路径");
        }
        self.launch_config(&agent)?;
        if occupied(&self.live.lock().unwrap(), Some(&id)) >= SESSION_LIMIT {
            bail!("会话已达上限，先结束或断开部分会话再重新连接");
        }
        // 先讀這段對話：順便跟上 CLI 在裡面 /clear、/resume 之後換的對話，也拿到最後的設定。
        let page = self.transcript(&id, Window::Tail)?;
        let info = runtime.info.lock().unwrap().clone();
        if info.status != "running" {
            bail!("会话已经结束，用「恢复」接着做");
        }
        let conversation = page
            .as_ref()
            .filter(|page| page.available)
            .and(info.agent_session_id.clone());
        // 頁面選的模型、強度（「切换模型」）蓋過這段對話最後用的。
        let picked = runtime.reconnect.lock().unwrap().picked.clone();
        let last = self
            .last_settings(&info, page.as_ref())
            .with_picked(picked.as_ref());
        let mut args = resume_args(&info.agent, &info.args, conversation.as_deref(), &last);
        let window = runtime.reconnect.lock().unwrap().window;
        if let Some(target) = window {
            set_window_args(&info.agent, &mut args, target);
        }
        let directory = runtime.reconnect.lock().unwrap().directory.clone();
        // 等待期間目錄可能被移除；在結束舊程序之前重新確認。
        let directory = directory
            .map(|path| super::directory::resolve(&path, ".", None))
            .transpose()?;
        if let Some(directory) = &directory {
            super::directory::within_worktree(&info, directory)?;
        }
        let ticket = runtime.handover_ticket();
        let idle = || {
            let state = self.cli_state(runtime);
            (state == CliState::Idle || (allow_background && state == CliState::Background))
                && runtime.sending.load(Ordering::Relaxed) == 0
                && now().saturating_sub(runtime.input_at.load(Ordering::Relaxed)) >= RECENT_MS
        };
        if !idle() || !runtime.queue.lock().unwrap().at_rest(now()) {
            return Ok(Attempt::Busy);
        }
        let (cols, rows) = *runtime.size.lock().unwrap();
        let request = Launch {
            project_id: info.project_id.clone(),
            agent: info.agent.clone(),
            args,
            title: None,
            cols: Some(cols),
            rows: Some(rows),
            initial_prompt: None,
            replaces: Some(info.id.clone()),
            worktree: None,
            fork_of: None,
            parent: None,
            compare: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            profile: self
                .profiles(&info.agent)
                .ok()
                .zip(info.profile.clone())
                .filter(|(profiles, id)| profiles.has(id))
                .map(|(_, id)| id),
            owner_backend_id: info.owner_backend_id.clone(),
            owner_project_id: info.owner_project_id.clone(),
            pool_share_id: info.pool_share_id.clone(),
            pool_replica_id: info.pool_replica_id.clone(),
        };
        let options = LaunchOptions {
            context_window: window,
            directory,
            phase: LaunchPhase::ReconnectStart,
            ..LaunchOptions::default()
        };
        // 預檢共用實際啟動的規則。等輸入鎖、停止程序都不能佔著全域 launch；啟動時重新核對。
        self.create_in_phase(
            request.clone(),
            LaunchOptions {
                phase: LaunchPhase::ReconnectCheck,
                ..options.clone()
            },
        )?;
        let gate = runtime.input_gate.lock().unwrap();
        if runtime.require_handover_input(ticket).is_err() || !idle() {
            crate::log_info!("会话 {id} 正在使用，已推迟重新连接");
            return Ok(Attempt::Busy);
        }
        let strict = {
            let state = runtime.reconnect.lock().unwrap();
            state.account.is_some() || state.account_recovery
        };
        if strict {
            self.account_generation(&agent)
                .context("无法读取账号世代，原会话仍在运行")?;
            let latest = runtime.info.lock().unwrap().agent_session_id.clone();
            anyhow::ensure!(
                conversation
                    .as_deref()
                    .and_then(crate::native::session_uuid)
                    .is_some()
                    && conversation == latest,
                "无法确认原对话，原会话仍在运行；请在对话记录可读后重试"
            );
        }
        // 這一段工作做了多久、這次執行裡忙過沒有（統籌會話等各方案做完時看）：新的執行接著算。
        let work = (
            runtime.worked.load(Ordering::Relaxed),
            *runtime.streak.lock().unwrap(),
            runtime.entered.load(Ordering::Relaxed),
        );
        // 還沒看的回覆：新的執行照樣算沒看（不然一換就像看過了）。
        let unread = {
            let cli = *runtime.cli.lock().unwrap();
            let seen = *runtime.seen.lock().unwrap();
            match (cli, seen) {
                (Some((CliState::Idle | CliState::Background, since)), Some(seen))
                    if since > seen =>
                {
                    Some(seen)
                }
                _ => None,
            }
        };
        let carried = {
            let mut queue = runtime.queue.lock().unwrap();
            if !queue.at_rest(now()) {
                crate::log_info!("会话 {id} 正在使用，已推迟重新连接");
                return Ok(Attempt::Busy);
            }
            queue.take_unsent()
        };
        if let Err(error) = self.stop(runtime) {
            runtime.queue.lock().unwrap().restore(carried)?;
            return Err(error);
        }
        drop(gate);
        let launch_started = now();
        let created = match self.create_with_options(request, options) {
            Ok(created) => created,
            Err(error) => {
                // 沒開成：還沒送出的不悄悄丟掉，標成失敗留在原會話，恢復時帶過去。
                let mut failed = Queue::carried(carried);
                failed.exited();
                runtime
                    .queue
                    .lock()
                    .unwrap()
                    .restore(failed.take_unsent())?;
                return Err(error);
            }
        };
        let next = self.live.lock().unwrap().get(&created.id).cloned();
        if let Some(next) = &next {
            // 排隊的放在最前面（結束舊的那段時間裡才加進來的，開新的時已經跟過來，接在後面）。
            next.queue.lock().unwrap().restore(carried)?;
            if let Some(seen) = unread {
                *next.seen.lock().unwrap() = Some(seen);
            }
            let (worked, streak, entered) = work;
            next.worked.fetch_or(worked, Ordering::Relaxed);
            if let Some(streak) = streak {
                next.streak.lock().unwrap().get_or_insert(streak);
            }
            next.entered.fetch_max(entered, Ordering::Relaxed);
            next.touch();
        }
        // 新的一啟動就結束（啟動參數、環境變數寫錯之類）：照實說，不當成換好了。它的終端裡有 CLI
        // 說的原因，改好設定後用「恢复」接著做。
        let start = now();
        let mut first_output_at = None;
        while let Some(next) = &next {
            let mut exited = {
                let info = next.info.lock().unwrap();
                (info.status != "running").then_some(info.exit_code)
            };
            if exited.is_none() && !next.process_running() {
                let _ = wait_exit(next, KILL_MS);
                let info = next.info.lock().unwrap();
                exited = Some(if info.status != "running" {
                    info.exit_code
                } else {
                    next.reaped_exit().flatten()
                });
            }
            if let Some(code) = exited {
                if window.is_some() {
                    // 接替程序啟動即退出：保留診斷紀錄，但「恢復」不能再次套上失敗的覆寫。
                    let mut failed = next.info.lock().unwrap();
                    set_window_args(
                        &info.agent,
                        &mut failed.args,
                        window_arg(&info.agent, &info.args),
                    );
                    failed.context_window = info.context_window;
                    self.store.update_session(&failed)?;
                }
                let code = code
                    .map(|code| format!("（退出码 {code}）"))
                    .unwrap_or_default();
                if strict {
                    bail!("切换账号后无法接续原对话{code}，请查看终端日志或在新账号下开启新会话");
                }
                bail!("新的 CLI 一启动就结束了{code}，到它的终端看看原因，改好 Agent 设置后用「恢复」接着做");
            }
            let current = now();
            let elapsed = current.saturating_sub(start);
            if elapsed >= HEALTH_MS {
                if next.process_running() {
                    break;
                }
                continue;
            }
            let has_output = next
                .activity
                .lock()
                .unwrap()
                .last_output_at
                .is_some_and(|at| at > 0);
            if has_output && first_output_at.is_none() {
                first_output_at = Some(current);
            }
            if elapsed >= HEALTH_MIN_MS {
                let stable_output = first_output_at
                    .is_some_and(|first| current.saturating_sub(first) >= HEALTH_OUTPUT_MS);
                if self.statusline_ready(&created.id, launch_started) || stable_output {
                    if next.process_running() {
                        break;
                    }
                    continue;
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        Ok(Attempt::Done(Box::new(created)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    fn last(model: Option<&str>, mode: Option<&str>, effort: Option<&str>) -> Last {
        Last {
            model: model.map(String::from),
            mode: mode.map(String::from),
            effort: effort.map(String::from),
            picked: false,
        }
    }

    #[test]
    fn claude_keeps_the_original_args_and_takes_the_last_settings() {
        // 跟前端 sessionActions.test.ts 的 recovery 一樣。
        let original = args(&[
            "--permission-mode",
            "plan",
            "--model",
            "sonnet",
            "--add-dir",
            "/x",
            "--session-id",
            "abc",
            "--settings",
            "{\"statusLine\":{\"command\":\"tap statusline s1\"}}",
            "--effort",
            "low",
        ]);
        assert_eq!(
            resume_args(
                "claude",
                &original,
                Some("abc"),
                &last(Some("opus"), Some("acceptEdits"), Some("high"))
            ),
            args(&[
                "--resume",
                "abc",
                "--add-dir",
                "/x",
                "--model",
                "opus",
                "--permission-mode",
                "acceptEdits",
                "--effort",
                "high"
            ])
        );
        // 沒記到最後的設定就沿用原本的；回到預設模式就不帶；-c 不吃掉下一個參數；不認得的強度不帶。
        assert_eq!(
            resume_args(
                "claude",
                &args(&["--model", "sonnet", "-c", "--verbose", "--effort", "max"]),
                Some("abc"),
                &Last::default()
            ),
            args(&[
                "--resume",
                "abc",
                "--model",
                "sonnet",
                "--verbose",
                "--effort",
                "max"
            ])
        );
        assert_eq!(
            resume_args(
                "claude",
                &args(&["--permission-mode", "plan"]),
                Some("abc"),
                &last(None, Some("default"), Some("huge"))
            ),
            args(&["--resume", "abc"])
        );
        // 分叉出來的會話接著它自己那段對話，不再分叉一次。
        assert_eq!(
            resume_args(
                "claude",
                &args(&["--resume", "old", "--fork-session", "--session-id", "new"]),
                Some("new"),
                &Last::default()
            ),
            args(&["--resume", "new"])
        );
    }

    #[test]
    fn claude_bypass_mode_needs_the_dangerous_flag_and_a_blank_session_starts_over() {
        assert_eq!(
            resume_args(
                "claude",
                &[],
                Some("abc"),
                &last(None, Some("bypassPermissions"), None)
            ),
            args(&["--resume", "abc"])
        );
        assert_eq!(
            resume_args(
                "claude",
                &args(&["--dangerously-skip-permissions"]),
                Some("abc"),
                &last(None, Some("bypassPermissions"), None)
            ),
            args(&[
                "--resume",
                "abc",
                "--dangerously-skip-permissions",
                "--permission-mode",
                "bypassPermissions"
            ])
        );
        // 一句話都還沒說：沒有對話可以接，重新開始（不用 --continue，那可能接到別段）。
        assert_eq!(
            resume_args(
                "claude",
                &args(&["--session-id", "abc", "--model", "opus"]),
                None,
                &Last::default()
            ),
            args(&["--model", "opus"])
        );
    }

    #[test]
    fn codex_puts_options_before_resume() {
        assert_eq!(
            resume_args(
                "codex",
                &args(&[
                    "--sandbox",
                    "read-only",
                    "-m",
                    "old",
                    "-c",
                    "model_reasoning_effort=\"low\""
                ]),
                Some("abc"),
                &last(Some("gpt-x"), None, Some("high"))
            ),
            args(&[
                "--sandbox",
                "read-only",
                "-m",
                "gpt-x",
                "-c",
                "model_reasoning_effort=\"high\"",
                "resume",
                "abc"
            ])
        );
        assert_eq!(
            resume_args(
                "codex",
                &args(&["-m", "gpt-x", "fork", "old"]),
                Some("new"),
                &Last::default()
            ),
            args(&["-m", "gpt-x", "resume", "new"])
        );
        // 還沒開始第一輪：重新開始，不用 resume --last。
        assert_eq!(
            resume_args("codex", &args(&["--search"]), None, &Last::default()),
            args(&["--search"])
        );
    }

    #[test]
    fn a_replaced_program_marks_the_session_as_updated_once() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("claude");
        std::fs::write(&path, b"old").unwrap();
        let mut state = State::launched(Some("a".into()), Vec::new())
            .with_program(Some(Program::of(&path, Some("2.1.310".into()))));
        // 執行檔沒換：不算。
        assert_eq!(state.program_changed(), None);
        assert_eq!(state.snapshot(), None);
        // 換了（大小不同）：標出還在用舊版本，頁面照它提示重新連接。
        std::fs::write(&path, b"new version").unwrap();
        let (found, now) = state.program_changed().unwrap();
        assert_eq!(found, path);
        state.mark_updated(Some("2.1.321".into()), now);
        assert!(state.active());
        assert_eq!(
            state.snapshot(),
            Some(json!({"updated": {"from": "2.1.310", "to": "2.1.321"}}))
        );
        // 同一個新檔案不再標一次。
        assert_eq!(state.program_changed(), None);
        // 設定改了又改回原本的：CLI 更新了的照樣要重新連接，排定的不取消。
        state.pending = true;
        assert!(state.refresh("b"));
        assert!(state.refresh("a"));
        assert!(state.pending);
        // 程序自己結束了：不用再提示。
        state.exited();
        assert_eq!(state.snapshot(), None);
        // 執行檔這一刻不在（正在更新）：先不算。
        let mut state = State::launched(Some("a".into()), Vec::new())
            .with_program(Some(Program::of(&path, None)));
        std::fs::remove_file(&path).unwrap();
        assert_eq!(state.program_changed(), None);
        // 終端與唯讀的會話沒有記執行檔。
        state.program = None;
        assert_eq!(state.program_changed(), None);
    }

    #[test]
    fn a_scheduled_model_switch_is_not_cancelled_when_the_config_changes_back() {
        // 排定中的換模型：設定改了又改回原本的，不悄悄取消。
        let mut state = State::launched(Some("a".into()), Vec::new());
        state.picked = Picked::checked(Some("Gemini 4 Neon (Low)".into()), None).unwrap();
        state.pending = true;
        assert!(state.refresh("b"));
        assert!(state.refresh("a"));
        assert!(state.pending);
        // 沒有換模型的照舊取消。
        state.picked = None;
        assert!(state.refresh("b"));
        assert!(state.refresh("a"));
        assert!(!state.pending);
    }

    #[test]
    fn the_program_survives_a_backend_restart_through_the_holder() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("codex");
        std::fs::write(&path, b"v1").unwrap();
        let program = Program::of(&path, Some("0.166.0".into()));
        let back = Program::from_meta(&program.meta()).unwrap();
        assert_eq!(back.path, program.path);
        assert_eq!(back.stamp, program.stamp);
        assert_eq!(back.version, program.version);
        // 更早的保管程序沒記。
        assert!(Program::from_meta(&Value::Null).is_none());
        // 接回時照保管程序記著的，不另外找執行檔。
        let held = Program::held(&program.meta(), || panic!("不該另外找執行檔")).unwrap();
        assert_eq!(held.version.as_deref(), Some("0.166.0"));
    }

    #[test]
    fn a_session_from_an_older_holder_counts_updates_from_when_it_was_reattached() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("claude");
        std::fs::write(&path, b"2.1.321").unwrap();
        // 這一版之前開的會話：保管程序沒記執行檔，以接回這一刻的為準，看不出啟動時的版本。
        let program = Program::held(&Value::Null, || Some(path.clone())).unwrap();
        assert_eq!(program.path, path);
        assert_eq!(program.version, None);
        let mut state = State::launched(None, Vec::new()).with_program(Some(program));
        assert_eq!(state.program_changed(), None);
        // 之後 CLI 更新了：照樣標出來，頁面寫「仍在使用旧版本」。
        std::fs::write(&path, b"2.1.322 build").unwrap();
        let (_, now) = state.program_changed().unwrap();
        state.mark_updated(Some("2.1.322".into()), now);
        assert_eq!(
            state.snapshot(),
            Some(json!({"updated": {"from": null, "to": "2.1.322"}}))
        );
        // 找不到執行檔（終端、唯讀的會話不找）：沒有。
        assert!(Program::held(&Value::Null, || None).is_none());
    }

    #[test]
    fn stale_state_follows_the_current_config() {
        let mut state = State::launched(Some("a".into()), Vec::new());
        assert_eq!(state.snapshot(), None);
        assert!(!state.refresh("a"));
        assert!(state.refresh("b"));
        assert_eq!(state.snapshot(), Some(json!({"config": "b"})));
        // 又改了一次：記下最新的。
        state.error = Some("找不到 CLI".into());
        assert!(state.refresh("c"));
        assert_eq!(state.stale.as_deref(), Some("c"));
        assert_eq!(state.error, None);
        state.pending = true;
        // 改回啟動時的：不必重新連接了，排定的也取消。
        assert!(state.refresh("a"));
        assert_eq!(state.snapshot(), None);
        // 終端與唯讀的會話沒有啟動時的設定，永遠不算舊的。
        let mut shell = State::default();
        assert!(!shell.refresh("b"));
    }

    #[test]
    fn a_pending_reconnect_waits_for_the_turn_to_finish() {
        let mut state = State::launched(Some("a".into()), Vec::new());
        state.refresh("b");
        // 沒排定：不管做沒做完都不動，佇列照常。
        assert_eq!(state.tick(true), Tick::Idle);
        state.pending = true;
        // 還在工作：等著，佇列照常（CLI 忙著本來就不送）。
        assert_eq!(state.tick(false), Tick::Idle);
        // 做完了：連續兩次才開始，中間先擋住佇列。
        assert_eq!(state.tick(true), Tick::Hold);
        assert_eq!(state.tick(false), Tick::Idle);
        assert_eq!(state.tick(true), Tick::Hold);
        assert_eq!(state.tick(true), Tick::Start);
        assert!(state.running);
        // 正在做的時候一直擋住。
        assert_eq!(state.tick(true), Tick::Hold);
        assert_eq!(
            state.snapshot(),
            Some(json!({"config": "b", "pending": true, "running": true}))
        );
        // 程序在重新連接時結束：不清掉（重新連接自己會記下結果）。
        state.exited();
        assert!(state.pending && state.stale.is_some());
        state.running = false;
        // 自己結束的：排定的、還在用舊設定的都不用了。
        state.exited();
        assert_eq!(state.snapshot(), None);
    }

    #[test]
    fn a_scheduled_directory_change_survives_unrelated_config_refreshes() {
        let mut state = State::launched(Some("original".into()), Vec::new());
        state.directory = Some(PathBuf::from("/work/nodeseek"));
        state.pending = true;
        state.refresh("changed");
        state.refresh("original");
        assert!(state.pending);
        assert_eq!(
            state.directory.as_deref(),
            Some(Path::new("/work/nodeseek"))
        );
        assert_eq!(state.tick(false), Tick::Idle);
        assert_eq!(state.tick(true), Tick::Hold);
        assert_eq!(state.tick(true), Tick::Start);
    }
}

#[cfg(all(test, target_os = "linux"))]
mod process_tests {
    use super::*;
    use crate::{
        agents::{EnvVar, LaunchConfig},
        native::{encode_cwd, Native},
        storage::Store,
    };
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        path::{Path, PathBuf},
    };

    /// 假的 Claude Code：把收到的參數與環境變數寫下來，照 --session-id／--resume 寫一份閒著的
    /// 程序登記，接著等輸入（收到 SIGHUP 就結束）。路徑由 Agent 的環境變數帶進來。
    const FAKE: &str = r#"#!/bin/sh
if [ "$1" = "--version" ]; then echo '2.1.310 (Claude Code)'; exit 0; fi
case " $* " in *" --die "*) echo "unknown option --die" >&2; exit 3;; esac
printf '%s\n' "$@" > "$FAKE_OUT/args-$$"
env > "$FAKE_OUT/env-$$"
pwd > "$FAKE_OUT/cwd-$$"
id=""
previous=""
for arg in "$@"; do
  if [ "$previous" = "--session-id" ] || [ "$previous" = "--resume" ]; then id="$arg"; fi
  previous="$arg"
done
mkdir -p "$FAKE_CLAUDE/sessions"
if [ -n "$FAKE_WAIT_REGISTER" ]; then
  while [ ! -f "$FAKE_WAIT_REGISTER" ]; do sleep 0.02; done
fi
if [ -n "$FAKE_WAIT_EXIT" ]; then
  trap 'trap "" HUP; : > "$FAKE_WAIT_EXIT.stopping"; while [ ! -f "$FAKE_WAIT_EXIT" ]; do sleep 0.02; done; exit 0' HUP
fi
printf '{"pid":%s,"sessionId":"%s","status":"idle"}' "$$" "$id" > "$FAKE_CLAUDE/sessions/$$.json"
while read -r line; do :; done
"#;

    struct Fixture {
        directory: tempfile::TempDir,
        manager: Manager,
        project: String,
        cwd: String,
    }

    #[test]
    fn account_generation_only_marks_supported_cli_and_preserves_old_fingerprints() {
        let dir = tempfile::tempdir().unwrap();
        let native = Arc::new(
            Native::new(dir.path().join("claude"), dir.path().join("codex"))
                .with_agy_dir(dir.path().join("agy"))
                .with_search(Some(dir.path().to_path_buf()), None),
        );
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let manager = Manager::new(dir.path().join("replay"), store.clone(), native);
        let profile = agents::Profile::default();
        let fingerprint = |cli| manager.launch_fingerprint(cli, "/fake", &profile).unwrap();
        let original_agy = fingerprint("agy");
        let original_claude = fingerprint("claude");
        let set_generation = |cli: &str, generation| {
            store
                .upsert_agent_account_slot(&crate::storage::AgentAccountSlotRow {
                    cli: cli.into(),
                    active_account_id: None,
                    generation,
                    last_fingerprint: None,
                    updated_at: now(),
                })
                .unwrap();
        };
        set_generation("agy", 0);
        assert_eq!(fingerprint("agy"), original_agy);
        set_generation("claude", 17);
        assert_eq!(fingerprint("claude"), original_claude);
        set_generation("agy", 2);
        let current = fingerprint("agy");
        assert_eq!(current, format!("{original_agy}-acct2"));
        let old_holder = json!({"config": original_agy});
        assert_eq!(
            manager.held_fingerprint("agy", &old_holder),
            (Some(original_agy.clone()), true)
        );
        let zero_holder = json!({"config": original_agy, "accountFingerprint": true});
        assert_eq!(
            manager.held_fingerprint("agy", &zero_holder),
            (Some(original_agy.clone()), true)
        );
        let current_holder = json!({"config": current, "accountFingerprint": true});
        assert_eq!(
            manager.held_fingerprint("agy", &current_holder),
            (Some(current.clone()), false)
        );
        let mut state = State::launched(Some(current), Vec::new());
        assert!(!state.refresh(&fingerprint("agy")));
        set_generation("agy", 3);
        assert!(state.refresh(&fingerprint("agy")));
        store
            .0
            .lock()
            .unwrap()
            .execute("DROP TABLE agent_account_slots", [])
            .unwrap();
        assert!(manager
            .launch_fingerprint("agy", "/fake", &profile)
            .is_err());
        assert!(manager.held_fingerprint("agy", &old_holder).1);
        assert_eq!(fingerprint("claude"), original_claude);
    }

    #[test]
    fn an_agy_session_exiting_before_account_reconnect_registration_is_next_launch() {
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }

        let fixture = fixture();
        let manager = &fixture.manager;
        let _stop = Stop(manager);
        let fake = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake,
            "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.18; exit; fi\nexec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();
        let session = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .unwrap();
        let runtime = fixture.runtime(&session.id);
        manager
            .store
            .upsert_agent_account_slot(&crate::storage::AgentAccountSlotRow {
                cli: "agy".into(),
                active_account_id: None,
                generation: 1,
                last_fingerprint: None,
                updated_at: now(),
            })
            .unwrap();

        let rows = manager
            .schedule_account_reconnect_before_register("agy", None, 1, |runtime| {
                assert_eq!(runtime.info.lock().unwrap().status, "running");
                // 用 pending 確認已跑完 exited()，而非只等 status 更新。
                runtime.reconnect.lock().unwrap().pending = true;
                manager.terminate(&session.id).unwrap();
                let started = std::time::Instant::now();
                while runtime.reconnect.lock().unwrap().pending {
                    assert!(started.elapsed() < Duration::from_secs(5), "退出清理未完成");
                    std::thread::sleep(Duration::from_millis(10));
                }
            })
            .unwrap();

        assert_eq!(rows.len(), 1);
        let row = rows[0].lock().unwrap();
        assert_eq!(row.old_id, session.id);
        assert_eq!(row.status, "nextLaunch");
        assert!(row.new_id.is_none());
        drop(row);
        let state = runtime.reconnect.lock().unwrap();
        assert!(!state.pending);
        assert!(state.account.is_none());
    }

    /// 在 Tap-Code 裡換 agy 的模型只作用於那個會話。換模型照啟動參數重新連接，不送 agy 的 /model（它會把
    /// 選擇寫進全機共用的 settings.json，之後開的、重新連接的會話全部跟著換）；舊的參數（含強度的標籤再加
    /// --effort，agy 會拒絕整個 --model）重新開時改成收得下的寫法。
    #[test]
    fn switching_an_agy_model_reconnects_only_that_session_and_never_touches_the_shared_settings() {
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }

        let fixture = fixture();
        let manager = &fixture.manager;
        let _stop = Stop(manager);
        // 假的 agy：回版本；其他時候把參數一行一行寫下來，接著等輸入（不開真的 agy）。
        let fake = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake,
            "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.18; exit; fi\n\
             for arg in \"$@\"; do printf '%s\\n' \"$arg\"; done > \"$FAKE_OUT/args-$$.tmp\"\n\
             mv \"$FAKE_OUT/args-$$.tmp\" \"$FAKE_OUT/args-$$\"\nexec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();
        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![EnvVar {
                        name: "FAKE_OUT".into(),
                        value: fixture.out().to_string_lossy().into_owned(),
                    }],
                    args: vec![],
                },
            )
            .unwrap();
        // 共用設定檔：其他欄位與格式都要原樣留著。
        let shared = fixture.directory.path().join("agy/settings.json");
        fs::create_dir_all(shared.parent().unwrap()).unwrap();
        let original = "{\n  \"model\": \"Gemini 4 Carbon (High)\",\n  \"theme\": \"dark\",\n  \"permissions\": {\"allow\": [\"Bash(ls)\"]}\n}\n";
        fs::write(&shared, original).unwrap();
        let launched = |pid: u32| -> Vec<String> {
            let path = fixture.out().join(format!("args-{pid}"));
            let started = std::time::Instant::now();
            while !path.exists() {
                assert!(
                    started.elapsed() < Duration::from_secs(30),
                    "假的 agy 沒有寫下參數"
                );
                std::thread::sleep(Duration::from_millis(25));
            }
            fs::read_to_string(&path)
                .unwrap()
                .lines()
                .map(String::from)
                .collect()
        };
        let model_of = |args: &[String]| {
            args.iter()
                .position(|arg| arg == "--model")
                .map(|at| args[at + 1].clone())
        };
        // agy 的狀態列（statusLine hook 寫進資料目錄的那一份）：空著、這一刻用的模型。
        let status = |id: &str, model: &str| {
            let dir = fixture.directory.path().join("statusline");
            fs::create_dir_all(&dir).unwrap();
            let line = json!({"product": "antigravity", "agent_state": "idle", "at": now(),
                "model": {"id": model, "display_name": model}});
            fs::write(dir.join(format!("{id}.json")), line.to_string()).unwrap();
        };
        let reconnect = |id: &str, picked: Option<Picked>| -> SessionInfo {
            fixture.runtime(id).input_at.store(0, Ordering::Relaxed);
            manager
                .reconnect_with(id, picked)
                .unwrap()
                .expect("空著就現在做")
        };
        let start = |args: &[&str]| {
            manager
                .create(Launch {
                    agent: "agy".into(),
                    args: args.iter().map(|arg| arg.to_string()).collect(),
                    ..launch_request(&fixture)
                })
                .unwrap()
        };

        // A：舊的寫法（含強度的標籤再加 --effort）；B：只有標籤。
        let a = start(&["--model", "Gemini 4 Neon (High)", "--effort", "high"]);
        let b = start(&["--model", "Gemini 4 Neon (Medium)"]);
        let a_args = launched(fixture.runtime(&a.id).pid.unwrap());
        assert_eq!(model_of(&a_args).as_deref(), Some("Gemini 4 Neon (High)"));
        assert!(
            !a_args.iter().any(|arg| arg.starts_with("--effort")),
            "{a_args:?}"
        );
        launched(fixture.runtime(&b.id).pid.unwrap());

        // A 的 --model 被拒絕過，狀態列寫的是共用設定檔的 Carbon；B 照自己的 Neon (Medium)。
        status(&a.id, "Gemini 4 Carbon (High)");
        status(&b.id, "Gemini 4 Neon (Medium)");

        // A 換成 Neon (Low)：照啟動參數重新連接 A。
        let picked = Picked::checked(Some("Gemini 4 Neon (Low)".into()), None)
            .unwrap()
            .unwrap();
        let a2 = reconnect(&a.id, Some(picked));
        let a2_args = launched(fixture.runtime(&a2.id).pid.unwrap());
        assert_eq!(model_of(&a2_args).as_deref(), Some("Gemini 4 Neon (Low)"));
        assert!(
            !a2_args.iter().any(|arg| arg.starts_with("--effort")),
            "{a2_args:?}"
        );

        // B 重新連接：照它自己的模型，不跟著 A。
        let b2 = reconnect(&b.id, None);
        let b2_args = launched(fixture.runtime(&b2.id).pid.unwrap());
        assert_eq!(
            model_of(&b2_args).as_deref(),
            Some("Gemini 4 Neon (Medium)")
        );

        // 舊參數的會話直接重新連接（沒有選模型）：回到它原本要的 Neon (High)，不沿用被拒絕後的 Carbon。
        let d = start(&["--model", "Gemini 4 Neon (High)", "--effort", "high"]);
        launched(fixture.runtime(&d.id).pid.unwrap());
        status(&d.id, "Gemini 4 Carbon (High)");
        let d2 = reconnect(&d.id, None);
        let d2_args = launched(fixture.runtime(&d2.id).pid.unwrap());
        assert_eq!(model_of(&d2_args).as_deref(), Some("Gemini 4 Neon (High)"));
        assert!(
            !d2_args.iter().any(|arg| arg.starts_with("--effort")),
            "{d2_args:?}"
        );

        // 新會話沒指定模型：不帶 --model，照 agy 自己的預設。
        let c = start(&[]);
        let c_args = launched(fixture.runtime(&c.id).pid.unwrap());
        assert_eq!(model_of(&c_args), None);

        // 換模型沒成功：原因留在提示條上，選的模型不留著（之後無關的重新連接不套用它）。
        let runtime = fixture.runtime(&b2.id);
        runtime.reconnect.lock().unwrap().picked =
            Picked::checked(Some("Gemini 4 Neon (Low)".into()), None).unwrap();
        assert!(manager
            .finish(&runtime, Err(anyhow::anyhow!("会话已达上限")))
            .is_err());
        {
            let state = runtime.reconnect.lock().unwrap();
            assert!(state.picked.is_none());
            assert_eq!(state.error.as_deref(), Some("会话已达上限"));
        }
        // 共用設定檔一個字都沒動。
        assert_eq!(fs::read_to_string(&shared).unwrap(), original);
        // 頁面送來的值先檢查：以 - 開頭（會被當成旗標）、帶換行的不收；什麼都沒給時是一般的重新連接。
        assert!(Picked::checked(Some("--print".into()), None).is_err());
        assert!(Picked::checked(Some("a\nb".into()), None).is_err());
        assert!(Picked::checked(None, None).unwrap().is_none());
        assert!(manager
            .reconnect_with(&b2.id, Picked::checked(None, Some("HIGH".into())).unwrap())
            .is_err());
    }

    impl Fixture {
        fn out(&self) -> PathBuf {
            self.directory.path().join("out")
        }
        fn claude(&self) -> PathBuf {
            self.directory.path().join("claude")
        }
        fn launch(&self, mode: &str) -> LaunchConfig {
            let var = |name: &str, value: &Path| EnvVar {
                name: name.into(),
                value: value.to_string_lossy().into_owned(),
            };
            LaunchConfig {
                env: vec![
                    var("FAKE_OUT", &self.out()),
                    var("FAKE_CLAUDE", &self.claude()),
                    EnvVar {
                        name: "TAP_TEST_MODE".into(),
                        value: mode.into(),
                    },
                ],
                args: vec!["--add-dir".into(), "/x".into()],
            }
        }
        /// 等那個程序把參數與環境變數寫下來。
        fn written(&self, pid: u32) -> (Vec<String>, String) {
            let args = self.out().join(format!("args-{pid}"));
            let env = self.out().join(format!("env-{pid}"));
            let registry = self.claude().join(format!("sessions/{pid}.json"));
            for _ in 0..200 {
                if args.exists() && env.exists() && registry.exists() {
                    std::thread::sleep(Duration::from_millis(50));
                    let args = fs::read_to_string(&args).unwrap();
                    return (
                        args.lines().map(String::from).collect(),
                        fs::read_to_string(&env).unwrap(),
                    );
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            panic!("假的 CLI 沒有寫下參數");
        }
        fn registry(&self, pid: u32, session: &str, status: &str) {
            fs::write(
                self.claude().join(format!("sessions/{pid}.json")),
                json!({"pid": pid, "sessionId": session, "status": status}).to_string(),
            )
            .unwrap();
        }
        fn runtime(&self, id: &str) -> Arc<Runtime> {
            self.manager.live.lock().unwrap()[id].clone()
        }
    }

    fn fixture() -> Fixture {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        fs::create_dir_all(&app).unwrap();
        fs::create_dir_all(directory.path().join("out")).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let fake = directory.path().join("bin/claude");
        fs::create_dir_all(fake.parent().unwrap()).unwrap();
        fs::write(&fake, FAKE).unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        // 假的 CLI 要用到 env、mkdir：子程序的 PATH 照這裡的。
        // agy 的設定目錄也放在暫存資料夾：測試不讀、不寫本機真正的 ~/.gemini。
        let native = Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        )
        .with_agy_dir(directory.path().join("agy"))
        .with_search(None, std::env::var_os("PATH"));
        let manager = Manager::new(directory.path().join("replay"), store, Arc::new(native));
        manager
            .set_executable("claude", Some(fake.to_str().unwrap()))
            .unwrap();
        Fixture {
            manager,
            project: project.id,
            cwd: project.path,
            directory,
        }
    }

    fn start(fixture: &Fixture) -> SessionInfo {
        fixture
            .manager
            .create(Launch {
                project_id: fixture.project.clone(),
                agent: "claude".into(),
                args: vec![],
                title: None,
                cols: Some(100),
                rows: Some(30),
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                profile: None,
                ..Default::default()
            })
            .unwrap()
    }

    /// 這段對話已經說過話：寫一份紀錄（最後用 claude-test-model、acceptEdits）。
    fn converse(fixture: &Fixture, session: &str) {
        let directory = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.cwd));
        fs::create_dir_all(&directory).unwrap();
        let lines = [
            json!({"type":"user","uuid":"u1","timestamp":"2026-10-23T00:00:05Z","cwd":fixture.cwd,"sessionId":session,"permissionMode":"acceptEdits","message":{"role":"user","content":"看看这个项目"}}),
            json!({"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-10-23T00:00:09Z","cwd":fixture.cwd,"sessionId":session,"message":{"role":"assistant","id":"m1","model":"claude-test-model","content":[{"type":"text","text":"好了。"}],"usage":{"input_tokens":10,"output_tokens":5}}}),
        ];
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        fs::write(directory.join(format!("{session}.jsonl")), text).unwrap();
    }

    fn snapshot(fixture: &Fixture, id: &str) -> Value {
        fixture.runtime(id).snapshot()
    }

    #[test]
    fn changing_directory_keeps_the_conversation_and_does_not_move_other_sessions() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (args, _) = fixture.written(first.pid.unwrap());
        let conversation =
            args[args.iter().position(|arg| arg == "--session-id").unwrap() + 1].clone();
        converse(&fixture, &conversation);
        let other = start(&fixture);
        let target = Path::new(&fixture.cwd).join("nodeseek");
        fs::create_dir(&target).unwrap();
        first.input_at.store(0, Ordering::Relaxed);
        first
            .queue
            .lock()
            .unwrap()
            .push("接着检查文件", now())
            .unwrap();
        let (next, pending, path) = manager.change_directory(&info.id, "nodeseek").unwrap();
        assert!(!pending);
        let next = next.unwrap();
        assert_eq!(path, target);
        assert_eq!(
            next.agent_session_id.as_deref(),
            Some(conversation.as_str())
        );
        assert_eq!(next.replaces.as_deref(), Some(info.id.as_str()));
        assert_eq!(manager.work_dir(&next.id).unwrap(), Some(target.clone()));
        assert_eq!(
            manager.work_dir(&other.id).unwrap(),
            Some(PathBuf::from(&fixture.cwd))
        );
        assert_eq!(manager.store.projects().unwrap()[0].path, fixture.cwd);
        let running = fixture.runtime(&next.id);
        fixture.written(running.pid.unwrap());
        assert_eq!(
            fs::read_to_string(fixture.out().join(format!("cwd-{}", running.pid.unwrap())))
                .unwrap()
                .trim(),
            target.to_str().unwrap()
        );
        assert_eq!(
            running.queue.lock().unwrap().items()[0].text,
            "接着检查文件"
        );
        assert!(
            manager
                .transcript(&next.id, Window::Tail)
                .unwrap()
                .unwrap()
                .available
        );
        let shell = manager
            .open_shell(&next.id, None, None, None, None, None)
            .unwrap();
        assert_eq!(manager.work_dir(&shell.id).unwrap(), Some(target));
        assert_eq!(
            manager.store.session(&next.id).unwrap().directory,
            next.directory
        );
        manager.shutdown();
    }

    #[test]
    fn a_directory_change_waits_for_the_turn_and_revalidates_before_stopping() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (args, _) = fixture.written(first.pid.unwrap());
        let conversation =
            args[args.iter().position(|arg| arg == "--session-id").unwrap() + 1].clone();
        fixture.registry(first.pid.unwrap(), &conversation, "busy");
        let target = Path::new(&fixture.cwd).join("nodeseek");
        fs::create_dir(&target).unwrap();
        let (next, pending, _) = manager.change_directory(&info.id, "nodeseek").unwrap();
        assert!(next.is_none() && pending);
        assert_eq!(
            manager.work_dir(&info.id).unwrap(),
            Some(PathBuf::from(&fixture.cwd))
        );
        assert_eq!(
            snapshot(&fixture, &info.id)["reconnect"]["directory"],
            target.to_str().unwrap()
        );
        fs::remove_dir(&target).unwrap();
        fixture.registry(first.pid.unwrap(), &conversation, "idle");
        first.input_at.store(0, Ordering::Relaxed);
        manager.run_reconnect(&first);
        assert_eq!(first.info.lock().unwrap().status, "running");
        assert!(snapshot(&fixture, &info.id)["reconnect"]["error"].is_string());
        assert!(!first.reconnect.lock().unwrap().pending);
        assert!(manager.change_directory(&info.id, "missing").is_err());
        fs::write(Path::new(&fixture.cwd).join("file"), "text").unwrap();
        assert!(manager.change_directory(&info.id, "file").is_err());
        manager.shutdown();
    }

    #[test]
    fn directory_requests_can_be_cancelled_without_changing_the_running_directory() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        first.input_at.store(now(), Ordering::Relaxed);
        fs::create_dir(Path::new(&fixture.cwd).join("nodeseek")).unwrap();
        assert!(manager.change_directory(&info.id, "nodeseek").unwrap().1);
        manager.cancel_reconnect(&info.id).unwrap();
        assert!(first.reconnect.lock().unwrap().directory.is_none());
        assert_eq!(
            manager.work_dir(&info.id).unwrap(),
            Some(PathBuf::from(&fixture.cwd))
        );
        manager.shutdown();
    }

    #[test]
    fn a_worktree_directory_replaced_by_an_outside_symlink_does_not_stop_the_cli() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        let tree = crate::worktree::Worktree {
            name: "test".into(),
            path: fixture.cwd.clone(),
            branch: "test".into(),
            base: "main".into(),
            base_commit: "abc".into(),
            prefix: String::new(),
            removed_at: None,
            ..Default::default()
        };
        fs::write(Path::new(&fixture.cwd).join(".git"), "gitdir: /unused").unwrap();
        let mut stored = info.clone();
        stored.worktree = Some(tree.clone());
        manager.store.save_session(&stored).unwrap();
        first.info.lock().unwrap().worktree = Some(tree);
        let target = Path::new(&fixture.cwd).join("nodeseek");
        fs::create_dir(&target).unwrap();
        first.input_at.store(now(), Ordering::Relaxed);
        assert!(manager.change_directory(&info.id, "nodeseek").unwrap().1);
        fs::remove_dir(&target).unwrap();
        std::os::unix::fs::symlink(fixture.directory.path(), &target).unwrap();
        first.input_at.store(0, Ordering::Relaxed);
        manager.run_reconnect(&first);
        assert_eq!(first.info.lock().unwrap().status, "running");
        assert!(snapshot(&fixture, &info.id)["reconnect"]["error"]
            .as_str()
            .unwrap()
            .contains("worktree"));
        assert!(!first.reconnect.lock().unwrap().pending);
        manager.shutdown();
    }

    #[test]
    fn the_agent_settings_reach_the_cli_and_a_finished_turn_reconnects_with_the_new_ones() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (sent, env) = fixture.written(first.pid.unwrap());
        // 啟動參數接在前面，Tap-Code 自己的參數（對話 ID、statusLine）照舊；環境變數交給 CLI。
        assert_eq!(&sent[..3], ["--add-dir", "/x", "--session-id"]);
        let session = sent[3].clone();
        assert!(env.lines().any(|line| line == "TAP_TEST_MODE=one"), "{env}");
        // 啟動參數不放進會話的 args（恢復時照當時的設定重新帶），另外記著。
        assert_eq!(
            info.args[..2],
            ["--session-id".to_string(), session.clone()]
        );
        assert_eq!(first.reconnect.lock().unwrap().preset, ["--add-dir", "/x"]);
        assert!(snapshot(&fixture, &info.id).get("reconnect").is_none());
        // 資料庫裡的值是加密的（裡面常有 API Key），存在幾組配置的那一個鍵。
        let stored = manager
            .store
            .setting(&agents::profiles_key("claude"))
            .unwrap()
            .unwrap();
        assert!(!stored.contains("TAP_TEST_MODE"));

        // 改了設定：這個會話還在用舊的。
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        let stale = snapshot(&fixture, &info.id)["reconnect"].clone();
        assert!(stale["config"].is_string(), "{stale}");
        // 改回原本的：不必重新連接。
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        assert!(snapshot(&fixture, &info.id).get("reconnect").is_none());
        manager.set_launch("claude", fixture.launch("two")).unwrap();

        // 之前排隊送過一則：送出去、佇列空了之後佇列不再記著它，照樣能重新連接。
        {
            let mut queue = first.queue.lock().unwrap();
            let past = now() - 60_000;
            queue.push("先看看", past).unwrap();
            queue.next(CliState::Idle, past);
            let item = queue.next(CliState::Idle, past + 1_000).unwrap();
            queue.finish(&item.id, None).unwrap();
        }
        // 說過話了，正在工作：按了只排定。
        converse(&fixture, &session);
        fixture.registry(first.pid.unwrap(), &session, "busy");
        assert!(manager.reconnect(&info.id).unwrap().is_none());
        assert_eq!(snapshot(&fixture, &info.id)["reconnect"]["pending"], true);
        let tick_now = |runtime: &Arc<Runtime>| {
            let (cli, detail) = manager.cli_view(runtime);
            tick(runtime, cli, detail, now())
        };
        for _ in 0..3 {
            assert_eq!(tick_now(&first), Tick::Idle);
        }
        // 做完了，可是在終端裡打了字還沒送出：先等著，頁面上看得到為什麼。
        fixture.registry(first.pid.unwrap(), &session, "idle");
        *first.controller.lock().unwrap() = Some("me".into());
        first.input("me", b"\x1b[Aabc").unwrap();
        first.input_at.store(0, Ordering::Relaxed);
        assert_eq!(tick_now(&first), Tick::Idle);
        assert_eq!(snapshot(&fixture, &info.id)["reconnect"]["typing"], true);
        // 按了回車（或 Ctrl+C 清掉）：沒有了。
        first.input("me", b"\r").unwrap();
        first.input_at.store(0, Ordering::Relaxed);
        assert!(snapshot(&fixture, &info.id)["reconnect"]
            .get("typing")
            .is_none());
        // 連續兩次看到做完了才開始。
        assert_eq!(tick_now(&first), Tick::Hold);
        assert_eq!(tick_now(&first), Tick::Start);
        // 排隊的訊息帶過去（照原本的狀態，待發送的照樣會送）；這一段做了多久、忙過沒有也接著算。
        first.queue.lock().unwrap().push("接着做", now()).unwrap();
        first.worked.store(true, Ordering::Relaxed);
        *first.streak.lock().unwrap() = Some(super::super::Streak {
            start: 1_000,
            last: 61_000,
            banked: 5_000,
        });
        manager.run_reconnect(&first);

        let state = snapshot(&fixture, &info.id)["reconnect"].clone();
        assert_eq!(state, json!({"done": true}));
        assert_eq!(first.info.lock().unwrap().status, "exited");
        let next = manager
            .live_runtimes()
            .into_iter()
            .find(|runtime| runtime.info.lock().unwrap().replaces.as_deref() == Some(&info.id))
            .expect("新的執行取代原會話");
        let (sent, env) = fixture.written(next.pid.unwrap());
        // 接著同一段對話，帶上最後的模型與審批模式，用新的設定。
        assert_eq!(
            &sent[..8],
            [
                "--add-dir",
                "/x",
                "--resume",
                session.as_str(),
                "--model",
                "claude-test-model",
                "--permission-mode",
                "acceptEdits"
            ]
        );
        assert!(env.lines().any(|line| line == "TAP_TEST_MODE=two"), "{env}");
        assert_eq!(
            next.info.lock().unwrap().agent_session_id.as_deref(),
            Some(session.as_str())
        );
        assert_eq!(next.queue.lock().unwrap().items()[0].text, "接着做");
        assert!(next.worked.load(Ordering::Relaxed));
        assert_eq!(
            next.streak.lock().unwrap().map(|streak| streak.worked()),
            Some(65_000)
        );
        assert!(next.snapshot().get("reconnect").is_none());
        manager.shutdown();
    }

    #[test]
    fn an_ended_session_restores_once_with_its_last_settings() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (sent, _) = fixture.written(first.pid.unwrap());
        assert_eq!(sent[2], "--session-id");
        let session = sent[3].clone();
        converse(&fixture, &session);
        // 還在跑：不用恢復。
        assert!(manager.restore(&info.id).is_err());
        manager.stop(&first).unwrap();
        for _ in 0..200 {
            if first.info.lock().unwrap().status != "running" {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        // 接著同一段對話，帶上最後的模型與審批模式，取代原會話。
        let next = manager.restore(&info.id).unwrap();
        assert_eq!(next.replaces.as_deref(), Some(info.id.as_str()));
        let (sent, _) = fixture.written(fixture.runtime(&next.id).pid.unwrap());
        assert_eq!(
            &sent[..8],
            [
                "--add-dir",
                "/x",
                "--resume",
                session.as_str(),
                "--model",
                "claude-test-model",
                "--permission-mode",
                "acceptEdits"
            ]
        );
        // 再按一次（另一台、一鍵恢復按了兩次）：給同一個，不重複開。
        assert_eq!(manager.restore(&info.id).unwrap().id, next.id);
        let outcome = manager.batch(super::super::BatchAction::Restore, &[info.id.clone()]);
        assert_eq!(outcome.done, [info.id.clone()]);
        let successors = manager
            .live_runtimes()
            .into_iter()
            .filter(|runtime| runtime.info.lock().unwrap().replaces.as_deref() == Some(&info.id))
            .count();
        assert_eq!(successors, 1);
        // 沒有這個會話：照實說。
        let missing = manager.batch(
            super::super::BatchAction::Restore,
            &["00000000-0000-4000-8000-000000000000".to_string()],
        );
        assert_eq!(missing.failed[0].error, "会话不存在");
        manager.shutdown();
    }

    struct ShutdownOnDrop<'a>(&'a Manager);

    impl Drop for ShutdownOnDrop<'_> {
        fn drop(&mut self) {
            self.0.shutdown();
            for runtime in self.0.live_runtimes() {
                let _ = wait_exit(&runtime, 5_000);
            }
        }
    }

    fn wait_until(mut condition: impl FnMut() -> bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(30);
        while !condition() {
            assert!(std::time::Instant::now() < deadline, "等待測試程序就緒逾時");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn wait_for_registry(f: &Fixture, id: &str) -> u32 {
        let pid = f.runtime(id).pid.unwrap();
        let path = f.claude().join(format!("sessions/{pid}.json"));
        wait_until(|| {
            fs::read(&path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                .is_some()
        });
        pid
    }

    /// 失敗時也讓受控的假 CLI 繼續並退出，避免留下等待旗標的殼層。
    struct ReleaseFile(PathBuf);

    impl Drop for ReleaseFile {
        fn drop(&mut self) {
            let _ = fs::write(&self.0, []);
        }
    }

    fn reserve_return(f: &Fixture, previous: &str) -> String {
        let reserved = uuid::Uuid::new_v4().to_string();
        let db = f.manager.store.0.lock().unwrap();
        db.execute(
            "INSERT INTO team_leader_terms (term_id,team_id,primary_session_id,phase,epoch,start_request_id,created_at)
             VALUES ('term','team',?1,'returning',1,'start',1)",
            [previous],
        ).unwrap();
        db.execute_batch(
            "INSERT INTO team_leader_transfers VALUES ('operation','team','term','inbound','deputy',1,1,0,'return','fp','frozen',1);",
        ).unwrap();
        db.execute(
            "INSERT INTO team_leader_leave_work (operation_id,team_id,target_session_id,started_at,target_owned)
             VALUES ('operation','team',?1,1,1)",
            [&reserved],
        ).unwrap();
        reserved
    }

    #[test]
    fn concurrent_restores_reuse_the_running_team_session_but_handoff_refuses_it() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        manager.set_launch("claude", f.launch("one")).unwrap();
        let previous = saved_session(&f, "interrupted", "claude", None).id;
        let store = &manager.store;
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "INSERT INTO teams (id,name,project_id,created_at,updated_at) VALUES ('team','测试组',?1,1,1)",
                [&f.project],
            ).unwrap();
            db.execute(
                "INSERT INTO team_members (team_id,session_id,display_name,role) VALUES ('team',?1,'统筹','leader')",
                [&previous],
            ).unwrap();
        }
        let request = || Launch {
            // 即使啟動前不知道 CLI 會選哪段原生對話，也能依 replaces 去重。
            args: vec!["--continue".into()],
            replaces: Some(previous.clone()),
            ..launch_request(&f)
        };
        let start = std::sync::Barrier::new(3);
        let (first, second, batch) = std::thread::scope(|scope| {
            let first = scope.spawn(|| {
                start.wait();
                manager.create_from_http(request()).unwrap()
            });
            let second = scope.spawn(|| {
                start.wait();
                manager.create_from_http(request()).unwrap()
            });
            start.wait();
            let batch = manager.batch(super::super::BatchAction::Restore, &[previous.clone()]);
            (first.join().unwrap(), second.join().unwrap(), batch)
        });
        assert_eq!(batch.done, [previous.clone()]);
        assert_eq!(first.id, second.id);
        for info in [&first, &second, &store.session(&first.id).unwrap()] {
            assert_eq!(info.status, "running");
            assert_eq!(info.replaces.as_deref(), Some(previous.as_str()));
            assert_eq!(info.team_id.as_deref(), Some("team"));
            assert_eq!(info.team_name.as_deref(), Some("测试组"));
            assert_eq!(info.member_name.as_deref(), Some("统筹"));
        }
        assert_eq!(manager.live_runtimes().len(), 1);
        assert!(f.runtime(&first.id).pid.is_some());

        let reserved = reserve_return(&f, &previous);
        let error = manager
            .create_handoff_candidate(
                request(),
                PathBuf::from(&f.cwd),
                vec![],
                reserved.clone(),
                None,
            )
            .err()
            .expect("歸還交接應拒絕其他操作已恢復的會話");
        assert_eq!(
            error.to_string(),
            format!("该对话已在会话「{}」中运行，请先结束该会话", first.title)
        );
        assert!(!store.has_session(&reserved).unwrap());
        assert_eq!(manager.live_runtimes().len(), 1);
    }

    #[test]
    fn history_launch_reuses_the_same_native_conversation_across_replacements() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        manager.set_launch("claude", f.launch("one")).unwrap();
        let first = start(&f);
        let conversation = first.agent_session_id.unwrap();
        let older = saved_session(&f, "exited", "claude", Some(&conversation)).id;

        for replaces in [None, Some(older.clone())] {
            let resumed = manager
                .create_from_http(Launch {
                    args: vec!["--resume".into(), conversation.clone()],
                    replaces,
                    ..launch_request(&f)
                })
                .unwrap();
            assert_eq!(resumed.id, first.id);
            assert!(resumed.replaces.is_none());
        }
        assert_eq!(manager.live_runtimes().len(), 1);
        assert_eq!(manager.store.sessions().unwrap().len(), 2);

        // 分叉的參數引用原對話，但新程序會開自己的對話。
        let fork = manager
            .create_from_http(Launch {
                args: vec!["--resume".into(), conversation, "--fork-session".into()],
                fork_of: Some(first.id.clone()),
                ..launch_request(&f)
            })
            .unwrap();
        assert_ne!(fork.id, first.id);
        assert_eq!(manager.live_runtimes().len(), 2);
    }

    #[test]
    fn concurrent_history_launches_reuse_before_the_cli_can_register() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let release = ReleaseFile(f.out().join("register"));
        let mut config = f.launch("one");
        config.env.push(EnvVar {
            name: "FAKE_WAIT_REGISTER".into(),
            value: release.0.display().to_string(),
        });
        manager.set_launch("claude", config).unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        let launch = || Launch {
            args: vec!["--resume".into(), id.clone()],
            ..launch_request(&f)
        };
        let barrier = std::sync::Barrier::new(2);
        let (first, second) = std::thread::scope(|scope| {
            let first = scope.spawn(|| {
                barrier.wait();
                manager.create_from_http(launch()).unwrap()
            });
            barrier.wait();
            let second = manager.create_from_http(launch()).unwrap();
            (first.join().unwrap(), second)
        });
        assert_eq!(first.id, second.id);
        assert_eq!(manager.live_runtimes().len(), 1);
        let pid = f.runtime(&first.id).pid.unwrap();
        assert!(!f.claude().join(format!("sessions/{pid}.json")).exists());
        drop(release);
        wait_for_registry(&f, &first.id);
    }

    #[test]
    fn reconnect_releases_launch_while_stopping_then_rechecks_the_native_conversation() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let release = ReleaseFile(f.out().join("exit"));
        let mut config = f.launch("one");
        config.env.push(EnvVar {
            name: "FAKE_WAIT_EXIT".into(),
            value: release.0.display().to_string(),
        });
        manager.set_launch("claude", config).unwrap();
        let first = start(&f);
        wait_for_registry(&f, &first.id);
        let conversation = first.agent_session_id.as_deref().unwrap();
        converse(&f, conversation);
        manager.set_launch("claude", f.launch("two")).unwrap();
        let runtime = f.runtime(&first.id);
        let stopping = release.0.with_extension("stopping");
        let (result, other) = std::thread::scope(|scope| {
            let reconnect = scope.spawn(|| manager.reconnect(&first.id));
            // 若斷言失敗，先解除假程序的等待，再讓 scope 等重新連接的執行緒收尾。
            let release = release;
            wait_until(|| stopping.is_file());
            let (tx, rx) = std::sync::mpsc::channel();
            let request = launch_request(&f);
            scope.spawn(move || {
                let _ = tx.send(manager.create(request));
            });
            let other = rx
                .recv_timeout(Duration::from_secs(5))
                .expect("停止舊 CLI 時無關的啟動不應等待")
                .unwrap();
            assert_eq!(runtime.info.lock().unwrap().status, "running");
            let pid = wait_for_registry(&f, &other.id);
            f.registry(pid, conversation, "idle");
            manager.bind_handoff_source(&other.id).unwrap();
            drop(release);
            (reconnect.join().unwrap(), other)
        });
        let error = result.err().expect("真正啟動前應再次核對對話");
        assert!(error.is::<super::super::NativeConflict>());
        assert_eq!(runtime.info.lock().unwrap().status, "exited");
        assert_eq!(f.runtime(&other.id).info.lock().unwrap().status, "running");
    }

    #[test]
    fn reconnect_conflict_leaves_the_original_process_and_queue_running() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        manager.set_launch("claude", f.launch("one")).unwrap();
        let original = start(&f);
        let other = start(&f);
        wait_for_registry(&f, &original.id);
        let pid = wait_for_registry(&f, &other.id);
        let conversation = original.agent_session_id.as_deref().unwrap();
        converse(&f, conversation);
        // 模擬另一程序在 CLI 裡切到同一段對話。兩個執行期都已看到這段綁定。
        f.registry(pid, conversation, "idle");
        manager.bind_handoff_source(&other.id).unwrap();
        manager
            .rename(&other.id, Some("另一条运行中的会话"))
            .unwrap();
        manager.set_launch("claude", f.launch("two")).unwrap();
        let runtime = f.runtime(&original.id);
        runtime
            .queue
            .lock()
            .unwrap()
            .push("保留这条消息", now())
            .unwrap();
        let error = manager
            .reconnect(&original.id)
            .err()
            .expect("應拒絕重新連接");
        assert_eq!(
            error.to_string(),
            "该对话已在会话「另一条运行中的会话」中运行，请先结束该会话"
        );
        assert_eq!(runtime.info.lock().unwrap().status, "running");
        assert!(!runtime.ending.load(Ordering::Relaxed));
        assert_eq!(
            runtime.queue.lock().unwrap().items()[0].text,
            "保留这条消息"
        );
        assert_eq!(manager.live_runtimes().len(), 2);
        // 接替者可能已切到另一段原生對話；錯誤應說明接替關係。
        f.registry(pid, other.agent_session_id.as_deref().unwrap(), "idle");
        manager.bind_handoff_source(&other.id).unwrap();
        let successor = {
            let runtime = f.runtime(&other.id);
            let mut info = runtime.info.lock().unwrap();
            info.replaces = Some(original.id.clone());
            info.clone()
        };
        manager.store.save_session(&successor).unwrap();
        let error = manager.reconnect(&original.id).err().unwrap();
        assert_eq!(
            error.to_string(),
            "此会话已由「另一条运行中的会话」接替，请在该会话中操作"
        );
        assert!(!runtime.ending.load(Ordering::Relaxed));
    }

    #[test]
    fn bulk_restore_reuses_the_native_conversation_but_team_launches_refuse_it() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        manager.set_launch("claude", f.launch("one")).unwrap();
        let active = start(&f);
        wait_for_registry(&f, &active.id);
        let conversation = active.agent_session_id.as_deref().unwrap();
        converse(&f, conversation);
        let mut prior = saved_session(&f, "interrupted", "claude", Some(conversation));
        prior.interrupted_at = Some(100);
        manager.store.save_session(&prior).unwrap();
        manager
            .rename(&active.id, Some("正在执行的原生对话"))
            .unwrap();

        let outcome = manager.batch(
            super::super::BatchAction::Restore,
            std::slice::from_ref(&prior.id),
        );
        assert!(outcome.failed.is_empty());
        assert_eq!(outcome.done, [prior.id.clone()]);
        assert_eq!(manager.restore(&prior.id).unwrap().id, active.id);
        let kept = manager.store.session(&prior.id).unwrap();
        assert_eq!(kept.status, "interrupted");
        assert!(kept.interrupted_at.is_none());
        let mut single = saved_session(&f, "interrupted", "claude", Some(conversation));
        single.interrupted_at = Some(100);
        manager.store.save_session(&single).unwrap();
        let mut untouched = saved_session(&f, "interrupted", "claude", None);
        untouched.interrupted_at = Some(100);
        manager.store.save_session(&untouched).unwrap();
        assert_eq!(
            manager
                .create_from_http(Launch {
                    args: vec!["--resume".into(), conversation.into()],
                    replaces: Some(single.id.clone()),
                    ..launch_request(&f)
                })
                .unwrap()
                .id,
            active.id
        );
        assert_eq!(
            manager.store.session(&single.id).unwrap().interrupted_at,
            None
        );
        assert_eq!(
            manager.store.session(&untouched.id).unwrap().interrupted_at,
            Some(100)
        );
        assert!(manager
            .store
            .session(&active.id)
            .unwrap()
            .replaces
            .is_none());

        let message = "该对话已在会话「正在执行的原生对话」中运行，请先结束该会话";
        let error = manager
            .restore_with_env(&prior.id, vec![("TAP_CODE_TEAM_ID".into(), "team".into())])
            .err()
            .unwrap();
        assert_eq!(error.to_string(), message);
        let reserved = reserve_return(&f, &prior.id);
        let error = manager
            .resume_handoff_seat(&prior.id, Vec::new(), reserved.clone())
            .err()
            .unwrap();
        assert_eq!(error.to_string(), message);
        assert!(!manager.store.has_session(&reserved).unwrap());
        assert_eq!(manager.live_runtimes().len(), 1);
    }

    #[test]
    fn history_does_not_reuse_a_conversation_after_the_cli_switches_or_loses_its_binding() {
        for switched in [true, false] {
            let f = fixture();
            let manager = &f.manager;
            let _shutdown = ShutdownOnDrop(manager);
            manager.set_launch("claude", f.launch("one")).unwrap();
            let first = start(&f);
            let pid = wait_for_registry(&f, &first.id);
            let old = first.agent_session_id.unwrap();
            // 先確定後端觀察過登記；移除後不可再用備援的啟動參數。
            manager.bind_handoff_source(&first.id).unwrap();
            if switched {
                f.registry(pid, &uuid::Uuid::new_v4().to_string(), "idle");
            } else {
                fs::remove_file(f.claude().join(format!("sessions/{pid}.json"))).unwrap();
            }
            // 沒有開過舊會話的逐字稿，資料庫仍保存舊的綁定。
            assert_eq!(
                manager
                    .store
                    .session(&first.id)
                    .unwrap()
                    .agent_session_id
                    .as_deref(),
                Some(old.as_str())
            );
            let resumed = manager
                .create_from_http(Launch {
                    args: vec!["--resume".into(), old],
                    ..launch_request(&f)
                })
                .unwrap();
            assert_ne!(resumed.id, first.id);
            assert_eq!(manager.live_runtimes().len(), 2);
        }
    }

    #[test]
    fn replacement_reuse_prefers_the_team_then_the_first_and_skips_stale_running_rows() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        manager.set_launch("claude", f.launch("one")).unwrap();
        let prior = saved_session(&f, "interrupted", "claude", None);
        let mut first = start(&f);
        let mut team = start(&f);
        let mut latest = start(&f);
        for next in [&mut first, &mut team, &mut latest] {
            wait_for_registry(&f, &next.id);
            next.replaces = Some(prior.id.clone());
            f.runtime(&next.id).info.lock().unwrap().replaces = next.replaces.clone();
            manager.store.save_session(next).unwrap();
        }
        {
            let db = manager.store.0.lock().unwrap();
            db.execute("INSERT INTO teams (id,name,project_id,created_at,updated_at) VALUES ('team','测试组',?1,1,1)", [&f.project]).unwrap();
            db.execute("INSERT INTO team_members (team_id,session_id,display_name,role) VALUES ('team',?1,'统筹','leader')", [&team.id]).unwrap();
        }
        let request = || Launch {
            replaces: Some(prior.id.clone()),
            ..launch_request(&f)
        };
        assert_eq!(manager.create_from_http(request()).unwrap().id, team.id);
        assert_eq!(manager.restore(&prior.id).unwrap().id, team.id);

        let stopped = f.runtime(&team.id);
        manager.terminate(&team.id).unwrap();
        assert!(wait_exit(&stopped, 30_000));
        // 模擬退出時 SQLite 寫入失敗：持久列仍為 running，但執行期已結束。
        manager.store.save_session(&team).unwrap();
        assert_eq!(manager.create_from_http(request()).unwrap().id, first.id);
        assert_eq!(manager.restore(&prior.id).unwrap().id, first.id);
        for next in [&first, &latest] {
            let stopped = f.runtime(&next.id);
            manager.terminate(&next.id).unwrap();
            assert!(wait_exit(&stopped, 30_000));
            manager.store.save_session(next).unwrap();
        }
        let restored = manager.restore(&prior.id).unwrap();
        assert_eq!(restored.replaces.as_deref(), Some(prior.id.as_str()));
        assert!([first.id, team.id, latest.id]
            .iter()
            .all(|old| *old != restored.id));
    }

    #[test]
    fn codex_history_reuses_an_explicit_or_last_conversation_only_with_a_live_rollout() {
        let f = fixture();
        let manager = &f.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let conversation = "01a00000-0000-7000-8000-000000000001";
        let dir = manager.native.codex_dir.join("sessions/2026/12/09");
        fs::create_dir_all(&dir).unwrap();
        let rollout = dir.join(format!("rollout-2026-12-09T00-00-01-{conversation}.jsonl"));
        let state =
            rusqlite::Connection::open(manager.native.codex_dir.join("state_5.sqlite")).unwrap();
        state.execute_batch("CREATE TABLE threads(id TEXT PRIMARY KEY,cwd TEXT,source TEXT,archived INTEGER,updated_at INTEGER)").unwrap();
        state
            .execute(
                "INSERT INTO threads VALUES (?1,?2,'cli',0,1)",
                rusqlite::params![conversation, f.cwd],
            )
            .unwrap();
        drop(state);
        let fake = f.directory.path().join("bin/codex");
        fs::write(
            &fake,
            r#"#!/bin/sh
if [ "$1" = "--version" ]; then echo 'codex-cli 0.174.0'; exit 0; fi
exec 9>>"$TEST_CODEX_ROLLOUT"
printf '%s\n' '{"type":"session_meta","payload":{"source":"cli"}}' >&9
while read -r line; do :; done
"#,
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("codex", fake.to_str()).unwrap();
        manager
            .set_launch(
                "codex",
                LaunchConfig {
                    args: vec![],
                    env: vec![EnvVar {
                        name: "TEST_CODEX_ROLLOUT".into(),
                        value: rollout.to_string_lossy().into_owned(),
                    }],
                },
            )
            .unwrap();
        let request = |arg: &str| Launch {
            agent: "codex".into(),
            args: vec!["resume".into(), arg.into()],
            ..launch_request(&f)
        };
        let first = manager.create_from_http(request(conversation)).unwrap();
        wait_until(|| rollout.exists());
        for arg in [conversation, "--last"] {
            assert_eq!(manager.create_from_http(request(arg)).unwrap().id, first.id);
        }
        assert_eq!(manager.live_runtimes().len(), 1);
    }

    #[test]
    fn sessions_stopped_by_a_backend_shutdown_count_as_interrupted_next_boot() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let kept = start(&fixture);
        let ended = start(&fixture);
        let (kept_runtime, ended_runtime) = (fixture.runtime(&kept.id), fixture.runtime(&ended.id));
        fixture.written(kept_runtime.pid.unwrap());
        fixture.written(ended_runtime.pid.unwrap());
        // 你自己結束的：馬上記成結束。
        manager.terminate(&ended.id).unwrap();
        for _ in 0..200 {
            if ended_runtime.info.lock().unwrap().status != "running" {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert_eq!(manager.store.session(&ended.id).unwrap().status, "exited");
        // 後端要關了（部署、重啟）：被它結束的不記成結束。
        manager.shutdown();
        for _ in 0..200 {
            if kept_runtime.info.lock().unwrap().status != "running" {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert_eq!(kept_runtime.info.lock().unwrap().status, "interrupted");
        assert_eq!(manager.store.session(&kept.id).unwrap().status, "running");
        // 下次啟動：標成這次重啟停掉的。
        manager.store.recover().unwrap();
        let recovered = manager.store.session(&kept.id).unwrap();
        assert_eq!(recovered.status, "interrupted");
        assert_eq!(recovered.interrupted_at, Some(crate::storage::booted_at()));
        assert_eq!(
            manager.store.session(&ended.id).unwrap().interrupted_at,
            None
        );
    }

    #[test]
    fn the_latest_step_follows_the_transcript() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let runtime = fixture.runtime(&info.id);
        let (sent, _) = fixture.written(runtime.pid.unwrap());
        let session = sent[3].clone();
        // 還沒有紀錄：什麼都沒有。
        assert!(!manager.observe_step(&runtime));
        converse(&fixture, &session);
        let (cli, detail) = manager.cli_view(&runtime);
        runtime.observe_cli(cli, detail, now());
        // 說了「好了。」：最新一步是那句話。
        assert!(manager.observe_step(&runtime));
        assert_eq!(runtime.snapshot()["cli"]["step"], json!({"text": "好了。"}));
        // 檔案沒變：不再讀、不再推。
        assert!(!manager.observe_step(&runtime));
        // 開始跑命令：寫命令，還沒有結果。
        let path = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.cwd))
            .join(format!("{session}.jsonl"));
        let line = json!({"type":"assistant","uuid":"a2","parentUuid":"a1","timestamp":"2026-10-23T00:00:12Z","cwd":fixture.cwd,"sessionId":session,"message":{"role":"assistant","id":"m2","model":"claude-test-model","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"npm test"}}]}});
        let mut text = fs::read_to_string(&path).unwrap();
        text.push_str(&format!("{line}\n"));
        fs::write(&path, text).unwrap();
        assert!(manager.observe_step(&runtime));
        assert_eq!(
            runtime.snapshot()["cli"]["step"],
            json!({"tool": "Bash", "text": "npm test", "open": true})
        );
        manager.shutdown();
    }

    #[test]
    fn saving_the_cli_settings_file_marks_running_sessions_as_stale() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        first.input_at.store(0, Ordering::Relaxed);
        assert!(snapshot(&fixture, &info.id).get("reconnect").is_none());
        // 還沒有 settings.json：新建。CLI 只在啟動時讀它，這個會話還在用舊的。
        let opened = manager.agent_file("claude", "settings").unwrap();
        assert!(!opened.exists);
        let etag = manager
            .save_agent_file("claude", "settings", "{\"model\": \"opus\"}\n", "", false)
            .unwrap();
        assert!(snapshot(&fixture, &info.id)["reconnect"]["config"].is_string());
        assert_eq!(
            fs::read_to_string(fixture.directory.path().join("claude/settings.json")).unwrap(),
            "{\"model\": \"opus\"}\n"
        );
        // 寫壞的不存；清單寫著有這個檔。
        assert!(manager
            .save_agent_file("claude", "settings", "{", &etag, false)
            .is_err());
        let listed = manager.agent_files("claude").unwrap();
        assert!(listed[0].exists && !listed[1].exists);
        // 重新連接之後的程序用的是新的設定，不再標出。
        let created = manager.reconnect(&info.id).unwrap().expect("空著就現在做");
        assert!(snapshot(&fixture, &created.id).get("reconnect").is_none());
        // 沒有的檔、終端都沒有設定檔可以改。
        assert!(manager.agent_file("claude", "nope").is_err());
        assert!(manager.agent_files("shell").is_err());
        manager.shutdown();
    }

    #[test]
    fn an_updated_cli_marks_running_sessions_and_reconnecting_uses_the_new_one() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        first.input_at.store(0, Ordering::Relaxed);
        assert_eq!(manager.check_programs(), 0);
        assert!(snapshot(&fixture, &info.id).get("reconnect").is_none());
        // 更新了 CLI（執行檔換了，例如 npm 裝了新版），打開設定 → Agent 時比對：還在跑的會話標出還在用舊版本，
        // 設定頁的「全部重新连接」也算它。再比對一次不重複標。
        let fake = fixture.directory.path().join("bin/claude");
        fs::write(&fake, format!("{FAKE}\n# 新版\n")).unwrap();
        assert_eq!(manager.check_programs(), 1);
        assert_eq!(manager.check_programs(), 0);
        let reconnect = snapshot(&fixture, &info.id)["reconnect"].clone();
        assert!(reconnect["updated"].is_object(), "{reconnect}");
        assert!(reconnect.get("config").is_none());
        assert_eq!(manager.reconnect_stale("claude").unwrap(), 1);
        // 重新連接之後的程序用的就是新的執行檔，不再標出。
        let created = manager.reconnect(&info.id).unwrap().expect("空著就現在做");
        assert_eq!(manager.check_programs(), 0);
        assert!(snapshot(&fixture, &created.id).get("reconnect").is_none());
        manager.shutdown();
    }

    #[test]
    fn session_settings_list_the_project_files_and_the_rules_given_in_this_session() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let runtime = fixture.runtime(&info.id);
        fixture.written(runtime.pid.unwrap());
        let settings = manager.session_settings(&info.id).unwrap();
        assert_eq!(settings["running"], true);
        assert_eq!(settings["granted"], json!([]));
        assert_eq!(settings["files"][0]["label"], ".claude/settings.local.json");
        assert_eq!(settings["files"][0]["exists"], false);
        // 網頁上選「本会话都允许」：交給 CLI 的規則記在這個會話上。
        let (pending, mut decided) = crate::approvals::pending_for_test(
            "p1",
            json!({
                "tool_name": "Bash",
                "tool_input": { "command": "npm ci" },
                "permission_suggestions": [{ "type": "addRules", "rules": [{ "toolName": "Bash", "ruleContent": "npm ci:*" }], "behavior": "allow", "destination": "localSettings" }],
            }),
        );
        runtime.approvals.lock().unwrap().push(pending);
        crate::approvals::answer(
            &runtime,
            "p1",
            crate::approvals::Decision::AllowSession,
            None,
            None,
        )
        .unwrap();
        let sent = decided.try_recv().unwrap().unwrap();
        assert_eq!(sent["updatedPermissions"][0]["destination"], "session");
        // 怎麼收場的記在請求上：等著的 hook 收尾時照它把團隊時間線上的審批卡標成已處理。
        assert_eq!(
            runtime.approvals.lock().unwrap()[0].outcome(),
            Some(&crate::approvals::Outcome::Decided {
                decision: crate::approvals::Decision::AllowSession,
                message: None,
            })
        );
        assert_eq!(
            manager.session_settings(&info.id).unwrap()["granted"],
            json!(["Bash(npm ci:*)"])
        );
        // 專案裡只給自己的設定：新建、讀回來，寫壞的不存。
        let etag = manager
            .save_session_file(
                &info.id,
                "local",
                "{\"permissions\": {\"allow\": [\"Bash(npm test:*)\"]}}\n",
                "",
                false,
            )
            .unwrap();
        assert!(fs::read_to_string(
            PathBuf::from(&fixture.cwd).join(".claude/settings.local.json")
        )
        .unwrap()
        .contains("npm test"));
        assert_eq!(manager.session_file(&info.id, "local").unwrap().etag, etag);
        assert!(manager
            .save_session_file(&info.id, "local", "{", &etag, false)
            .is_err());
        // 專案動作（狀態列的「动作」）：專案根目錄的 tap-code.json，同一套讀寫（格式不對的不存），
        // 但不列在「项目里的设置文件」裡。
        let actions = manager.session_file(&info.id, "actions").unwrap();
        assert!(actions.path.ends_with("tap-code.json") && !actions.exists);
        let content = "{\n  \"actions\": [{ \"name\": \"测试\", \"command\": \"npm test\" }]\n}\n";
        let saved = manager
            .save_session_file(&info.id, "actions", content, "", false)
            .unwrap();
        assert_eq!(
            fs::read_to_string(PathBuf::from(&fixture.cwd).join("tap-code.json")).unwrap(),
            content
        );
        assert!(manager
            .save_session_file(&info.id, "actions", "{", &saved, false)
            .is_err());
        assert!(!manager.session_settings(&info.id).unwrap()["files"]
            .as_array()
            .unwrap()
            .iter()
            .any(|file| file["label"] == "tap-code.json"));
        // 重新連接之後是新的程序：本會話給過的規則清掉了。
        runtime.input_at.store(0, Ordering::Relaxed);
        let created = manager.reconnect(&info.id).unwrap().expect("空著就現在做");
        assert_eq!(
            manager.session_settings(&created.id).unwrap()["granted"],
            json!([])
        );
        manager.shutdown();
    }

    #[test]
    fn a_codex_question_card_closes_once_answered_on_the_page() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let runtime = fixture.runtime(&info.id);
        runtime
            .approvals
            .lock()
            .unwrap()
            .push(crate::approvals::drive_for_test(
                "q1",
                json!({
                    "tool_name": "request_user_input",
                    "tool_input": { "questions": [{ "id": "color", "header": "Color", "question": "Which color?", "options": [{ "label": "Red", "description": "" }] }] },
                }),
            ));
        assert_eq!(snapshot(&fixture, &info.id)["approval"]["id"], "q1");
        // 快照帶著啟動時加上的 Tap-Code hook（設定頁照它列出還沒套用的會話）。
        assert!(snapshot(&fixture, &info.id)["hooks"].is_array());
        let before = runtime.revision.load(Ordering::Relaxed);
        // 網頁已經在終端替你選好：收起卡片，並記一筆變動（不然網頁收不到新的快照，卡片一直在）。
        crate::approvals::answer(
            &runtime,
            "q1",
            crate::approvals::Decision::Terminal,
            None,
            None,
        )
        .unwrap();
        assert!(runtime.approvals.lock().unwrap().is_empty());
        assert!(runtime.revision.load(Ordering::Relaxed) > before);
        assert!(snapshot(&fixture, &info.id).get("approval").is_none());
        manager.shutdown();
    }

    #[test]
    fn an_idle_session_reconnects_right_away_and_a_blank_one_starts_over() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (sent, _) = fixture.written(first.pid.unwrap());
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        // 剛有輸入（例如頁面剛送出一則，CLI 還沒開始忙）：不打斷它，排定。
        first.input_at.store(now(), Ordering::Relaxed);
        assert!(manager.reconnect(&info.id).unwrap().is_none());
        assert_eq!(snapshot(&fixture, &info.id)["reconnect"]["pending"], true);
        assert_eq!(first.info.lock().unwrap().status, "running");
        first.input_at.store(0, Ordering::Relaxed);
        // 空著：現在就換，傳回新的會話。一句話都還沒說，沒有對話可以接：重新開始。
        let created = manager.reconnect(&info.id).unwrap().expect("空著就現在做");
        assert_eq!(created.replaces.as_deref(), Some(info.id.as_str()));
        let next = fixture.runtime(&created.id);
        let (again, env) = fixture.written(next.pid.unwrap());
        assert_eq!(&again[..3], ["--add-dir", "/x", "--session-id"]);
        assert_ne!(again[3], sent[3]);
        assert!(env.lines().any(|line| line == "TAP_TEST_MODE=two"));
        // 已經結束的不能重新連接；取消排定也要在執行中。
        assert!(manager.reconnect(&info.id).is_err());
        assert!(manager.cancel_reconnect(&info.id).is_err());
        manager.shutdown();
    }

    #[test]
    fn window_overrides_remove_every_spelling_but_preserve_other_options_and_prompts() {
        for (agent, forms) in [
            (
                "claude",
                vec![
                    vec!["--autocompact=500000"],
                    vec!["--autocompact", "500000"],
                ],
            ),
            (
                "codex",
                vec![
                    vec!["--config=model_context_window=500000"],
                    vec!["-c", "model_context_window = '500_000'"],
                    vec!["--config", "\"model_context_window=500000\""],
                    vec!["-c", "model_context_window=\"500000\""],
                ],
            ),
        ] {
            let mut args = Vec::new();
            for form in forms {
                args.extend(form.into_iter().map(str::to_owned));
                assert_eq!(window_arg(agent, &args), Some(500000));
            }
            args.push(
                if agent == "claude" {
                    "--autocompact=bad"
                } else {
                    "--config=model_context_window=bad"
                }
                .into(),
            );
            let tail = vec![
                "resume",
                "--",
                "--autocompact=123",
                "--config=model_context_window=123",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect::<Vec<_>>();
            args.extend(tail.clone());
            set_window_args(agent, &mut args, Some(600000));
            assert_eq!(window_arg(agent, &args), Some(600000));
            set_window_args(agent, &mut args, None);
            assert_eq!(args, tail);
        }
    }
    #[test]
    fn reconnect_applies_context_window_only_to_successor_args() {
        let f = fixture();
        let m = &f.manager;
        m.set_launch("claude", f.launch("one")).unwrap();
        let s = start(&f);
        let rt = f.runtime(&s.id);
        f.written(rt.pid.unwrap());
        rt.input_at.store(now(), Ordering::Relaxed);
        assert_eq!(
            m.set_context_window(&s.id, Some(500000), true).unwrap()["pendingReconnect"],
            true
        );
        assert_eq!(m.store.session(&s.id).unwrap().args, s.args);
        assert_eq!(m.store.session(&s.id).unwrap().context_window, None);
        m.change_directory(&s.id, ".").unwrap();
        {
            let mut state = rt.reconnect.lock().unwrap();
            let config = state.config.clone().unwrap();
            state.refresh("changed");
            state.refresh(&config);
            assert!(state.pending);
        }
        m.cancel_reconnect(&s.id).unwrap();
        assert_eq!(rt.reconnect.lock().unwrap().window, None);
        rt.reconnect.lock().unwrap().running = true;
        assert!(m.set_context_window(&s.id, Some(900000), true).is_err());
        assert_eq!(m.store.session(&s.id).unwrap().context_window, None);
        rt.reconnect.lock().unwrap().running = false;
        m.set_context_window(&s.id, Some(500000), true).unwrap();
        rt.input_at.store(0, Ordering::Relaxed);
        let next = m.reconnect(&s.id).unwrap().unwrap();
        assert_eq!(next.context_window, Some(500000));
        let (args, _) = f.written(f.runtime(&next.id).pid.unwrap());
        assert!(args.windows(2).any(|p| p == ["--autocompact", "500000"]));
        f.runtime(&next.id).input_at.store(0, Ordering::Relaxed);
        let cleared = m.set_context_window(&next.id, None, true).unwrap();
        assert_eq!(cleared["reconnected"], true);
        assert!(cleared["session"].get("contextWindow").is_none());
        assert!(!cleared["session"]["args"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "--autocompact"));
        m.shutdown();
    }

    #[test]
    fn failed_context_reconnect_restores_saved_args_and_ended_session_can_change_them() {
        let f = fixture();
        let m = &f.manager;
        m.set_launch("claude", f.launch("one")).unwrap();
        let old = start(&f);
        let rt = f.runtime(&old.id);
        f.written(rt.pid.unwrap());
        rt.input_at.store(0, Ordering::Relaxed);
        let mut bad = f.launch("one");
        bad.args.push("--die".into());
        m.set_launch("claude", bad).unwrap();
        assert!(m.set_context_window(&old.id, Some(600000), true).is_err());
        assert_eq!(rt.reconnect.lock().unwrap().window, None);
        let failed = m
            .store
            .sessions()
            .unwrap()
            .into_iter()
            .find(|s| s.replaces.as_deref() == Some(&old.id))
            .unwrap();
        assert_eq!(failed.context_window, None);
        assert_eq!(window_arg(&failed.agent, &failed.args), None);
        m.set_launch("claude", f.launch("one")).unwrap();
        let updated = m
            .set_context_window(&failed.id, Some(400000), true)
            .unwrap();
        assert_eq!(updated["reconnected"], false);
        let restored = m.restore(&failed.id).unwrap();
        assert_eq!(restored.context_window, Some(400000));
        let (args, _) = f.written(f.runtime(&restored.id).pid.unwrap());
        assert_eq!(window_arg(&restored.agent, &args), Some(400000));
        m.shutdown();
    }
    #[test]
    fn a_reconnected_team_member_keeps_its_place_and_its_team_env() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        crate::teams::add_member_for_test(&manager.store, "team-r", &info.id, "leader");
        first.input_at.store(0, Ordering::Relaxed);
        // 更改配置、CLI 更新之後重新連接：新的程序帶著團隊的環境變數，團隊改指新的會話（確保後續訊息、審批投影與單輪摘要都送到接替的新會話）。
        let created = manager.reconnect(&info.id).unwrap().expect("空著就現在做");
        let next = fixture.runtime(&created.id);
        let (_, env) = fixture.written(next.pid.unwrap());
        assert!(env.lines().any(|line| line == "TAP_CODE_TEAM_ID=team-r"));
        assert!(env.lines().any(|line| line == "TAP_CODE_TEAM_ROLE=leader"));
        assert_eq!(
            crate::teams::load_members(&manager.store, "team-r").unwrap()[0].session_id,
            created.id
        );
        manager.shutdown();
    }

    #[test]
    fn a_session_starts_with_the_chosen_profile_and_can_switch_to_another() {
        let fixture = fixture();
        let manager = &fixture.manager;
        // 預設的那一組照舊版的寫法存下（轉成「默认」），再加一組中轉站：自己的環境變數，預設 Opus、Max。
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let relay_launch = fixture.launch("relay");
        let (relay, agent) = manager
            .add_profile(
                "claude",
                agents::Profile {
                    name: "中转站".into(),
                    env: relay_launch.env.clone(),
                    model: Some("opus".into()),
                    effort: Some("max".into()),
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        assert_eq!(agent.profiles.len(), 2);
        assert_eq!(
            agent.default_profile.as_deref(),
            Some(agents::DEFAULT_PROFILE)
        );
        // 環境變數的值不在清單裡（編輯時另外讀）。
        assert_eq!(
            agent.profiles[1].env,
            ["FAKE_OUT", "FAKE_CLAUDE", "TAP_TEST_MODE"]
        );
        assert_eq!(
            manager.profile("claude", &relay).unwrap().env[2].value,
            "relay"
        );

        // 用中轉站開：它的環境變數，預設的模型與思考強度接在前面；會話記著用的是哪一組。
        let info = manager
            .create(Launch {
                profile: Some(relay.clone()),
                ..launch_request(&fixture)
            })
            .unwrap();
        assert_eq!(info.profile.as_deref(), Some(relay.as_str()));
        let first = fixture.runtime(&info.id);
        let (sent, env) = fixture.written(first.pid.unwrap());
        assert_eq!(
            &sent[..5],
            ["--model", "opus", "--effort", "max", "--session-id"]
        );
        assert!(
            env.lines().any(|line| line == "TAP_TEST_MODE=relay"),
            "{env}"
        );
        assert_eq!(snapshot(&fixture, &info.id)["profile"], relay.as_str());
        // 指定了不存在的配置：不開。
        assert!(manager
            .create(Launch {
                profile: Some("gone".into()),
                ..launch_request(&fixture)
            })
            .is_err());

        // 改了另一組（預設的）不影響它；改了它自己的這一組就還在用舊的。
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        assert!(snapshot(&fixture, &info.id).get("reconnect").is_none());
        manager
            .update_profile(
                "claude",
                agents::Profile {
                    id: relay.clone(),
                    name: "中转站".into(),
                    env: fixture.launch("relay2").env,
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        assert!(snapshot(&fixture, &info.id)["reconnect"]["config"].is_string());

        // 換成預設的那一組：設定不一樣，空著就現在重新連接，新的會話照預設的那一組。
        let (created, pending) = manager
            .switch_profile(&info.id, agents::DEFAULT_PROFILE)
            .unwrap();
        assert!(!pending);
        let created = created.expect("空著就現在做");
        assert_eq!(created.profile.as_deref(), Some(agents::DEFAULT_PROFILE));
        let next = fixture.runtime(&created.id);
        let (_, env) = fixture.written(next.pid.unwrap());
        assert!(env.lines().any(|line| line == "TAP_TEST_MODE=two"), "{env}");
        assert!(manager.switch_profile(&created.id, "gone").is_err());

        // 換預設的、刪掉一組；至少留一組。
        let agent = manager.set_default_profile("claude", &relay).unwrap();
        assert_eq!(agent.default_profile.as_deref(), Some(relay.as_str()));
        let agent = manager.delete_profile("claude", &relay).unwrap();
        assert_eq!(
            agent.default_profile.as_deref(),
            Some(agents::DEFAULT_PROFILE)
        );
        assert!(manager
            .delete_profile("claude", agents::DEFAULT_PROFILE)
            .is_err());
        manager.shutdown();
    }

    #[test]
    fn changing_the_default_profile_leaves_running_sessions_alone() {
        // 「使用此配置」只改新會話預設用哪一組，配置的內容都沒變；正在跑的會話不該被標成還在用舊的，
        // 包括還沒記下配置的舊會話（多組配置之前開的，照預設那一組算）。
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let (relay, _) = manager
            .add_profile(
                "claude",
                agents::Profile {
                    name: "中转站".into(),
                    env: fixture.launch("relay").env,
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let current = start(&fixture);
        let legacy = start(&fixture);
        let first = fixture.runtime(&current.id);
        let old = fixture.runtime(&legacy.id);
        fixture.written(first.pid.unwrap());
        fixture.written(old.pid.unwrap());
        old.info.lock().unwrap().profile = None;
        let pids = (first.pid, old.pid);

        let agent = manager.set_default_profile("claude", &relay).unwrap();
        assert_eq!(agent.default_profile.as_deref(), Some(relay.as_str()));
        for id in [&current.id, &legacy.id] {
            assert!(snapshot(&fixture, id).get("reconnect").is_none(), "{id}");
        }
        assert_eq!(
            (
                fixture.runtime(&current.id).pid,
                fixture.runtime(&legacy.id).pid
            ),
            pids
        );
        assert_eq!(
            snapshot(&fixture, &current.id)["profile"],
            agents::DEFAULT_PROFILE
        );
        manager.shutdown();
    }

    #[test]
    fn applying_a_profile_schedules_running_sessions_without_ending_their_background_work() {
        // 設定 → Agent 的一鍵切換只排定，交給每秒的迴圈（tick）做：空著而且安靜的一兩秒內就做；背景命令在跑、
        // 輸入框裡還有字的一直等著（不像會話裡按「切换配置」那樣現在就結束程序）；接不回對話的略過。
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let (relay, _) = manager
            .add_profile(
                "claude",
                agents::Profile {
                    name: "中转站".into(),
                    env: fixture.launch("relay").env,
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let quiet = start(&fixture);
        let shells = start(&fixture);
        let typing = start(&fixture);
        let legacy = start(&fixture);
        for id in [&quiet.id, &shells.id, &typing.id, &legacy.id] {
            let runtime = fixture.runtime(id);
            fixture.written(runtime.pid.unwrap());
            runtime.input_at.store(0, Ordering::Relaxed);
        }

        // 多組配置之前開的（沒記下配置）：換預設時固定成原本的那一組，之後別組的內容改了也不標成還在用舊的。
        fixture.runtime(&legacy.id).info.lock().unwrap().profile = None;
        manager.set_default_profile("claude", &relay).unwrap();
        assert_eq!(
            snapshot(&fixture, &legacy.id)["profile"],
            agents::DEFAULT_PROFILE
        );
        manager
            .update_profile(
                "claude",
                agents::Profile {
                    id: relay.clone(),
                    name: "中转站".into(),
                    env: fixture.launch("relay2").env,
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        assert!(snapshot(&fixture, &legacy.id).get("reconnect").is_none());

        // 一鍵切換：全部記下中转站、排定，程序都還在。
        let pids: Vec<_> = [&quiet.id, &shells.id, &typing.id, &legacy.id]
            .iter()
            .map(|id| fixture.runtime(id).pid)
            .collect();
        let results = manager.apply_profile("claude", &relay).unwrap();
        for id in [&quiet.id, &shells.id, &typing.id, &legacy.id] {
            assert!(
                results.contains(&(id.to_string(), "scheduled")),
                "{id} {results:?}"
            );
            assert_eq!(snapshot(&fixture, id)["profile"], relay.as_str());
            assert_eq!(snapshot(&fixture, id)["reconnect"]["pending"], true);
        }
        let now_pids: Vec<_> = [&quiet.id, &shells.id, &typing.id, &legacy.id]
            .iter()
            .map(|id| fixture.runtime(id).pid)
            .collect();
        assert_eq!(now_pids, pids);

        // 空著而且安靜：連續兩次看到做完了才開始，接著重新連接。
        let idle = CliDetail::default();
        let first = fixture.runtime(&quiet.id);
        assert_eq!(tick(&first, CliState::Idle, idle, now()), Tick::Hold);
        assert_eq!(tick(&first, CliState::Idle, idle, now()), Tick::Start);
        manager.run_reconnect(&first);
        assert_eq!(snapshot(&fixture, &quiet.id)["reconnect"]["done"], true);

        // 背景命令在跑、輸入框裡有字：一直等著，程序不結束。
        let busy = CliDetail {
            shells: true,
            ..CliDetail::default()
        };
        let waiting = fixture.runtime(&shells.id);
        let drafting = fixture.runtime(&typing.id);
        drafting.typing.store(true, Ordering::Relaxed);
        for _ in 0..5 {
            assert_eq!(tick(&waiting, CliState::Idle, busy, now()), Tick::Idle);
            assert_eq!(tick(&drafting, CliState::Idle, idle, now()), Tick::Idle);
        }
        for id in [&shells.id, &typing.id] {
            assert_eq!(snapshot(&fixture, id)["reconnect"]["pending"], true);
            assert_eq!(fixture.runtime(id).info.lock().unwrap().status, "running");
        }

        // 已經用這一組開的：設定一樣，不必重開。
        let fresh = start(&fixture);
        fixture.written(fixture.runtime(&fresh.id).pid.unwrap());
        let again = manager.apply_profile("claude", &relay).unwrap();
        assert!(again.contains(&(fresh.id.clone(), "same")), "{again:?}");
        assert!(manager.apply_profile("claude", "gone").is_err());

        // 接不回原來對話的 CLI（加進來的自訂 CLI）：略過，不動它。
        let tool = fixture.directory.path().join("bin/tool");
        fs::write(&tool, "#!/bin/sh\nexec /bin/cat\n").unwrap();
        fs::set_permissions(&tool, fs::Permissions::from_mode(0o755)).unwrap();
        let added = manager
            .add_agent(&crate::agents::defs::AddRequest {
                name: Some("工具".into()),
                command: Some(tool.to_string_lossy().into()),
                ..Default::default()
            })
            .unwrap();
        manager
            .set_launch(&added.id, agents::LaunchConfig::default())
            .unwrap();
        let other = manager
            .create(Launch {
                agent: added.id.clone(),
                ..launch_request(&fixture)
            })
            .unwrap();
        let skipped = manager
            .apply_profile(&added.id, agents::DEFAULT_PROFILE)
            .unwrap();
        assert_eq!(skipped, vec![(other.id.clone(), "skipped")]);
        manager.shutdown();
    }

    #[test]
    fn a_session_reconnecting_while_the_profile_is_switched_follows_it_afterwards() {
        // 一鍵切換碰上正在重新連接的會話：這一次照開始時讀到的那一組開，完成時新的會話跟上新的那一組、排定再
        // 重新連接一次，不會一直停在舊的配置。
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let (relay, _) = manager
            .add_profile(
                "claude",
                agents::Profile {
                    name: "中转站".into(),
                    env: fixture.launch("relay").env,
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        first.reconnect.lock().unwrap().running = true;
        let results = manager.apply_profile("claude", &relay).unwrap();
        assert!(
            results.contains(&(info.id.clone(), "scheduled")),
            "{results:?}"
        );
        // 開始時已經讀過配置：新的會話照預設那一組開（模擬 attempt 讀到的是切換前的）。
        let created = manager
            .create(Launch {
                replaces: Some(info.id.clone()),
                profile: Some(agents::DEFAULT_PROFILE.into()),
                ..launch_request(&fixture)
            })
            .unwrap();
        fixture.written(fixture.runtime(&created.id).pid.unwrap());
        let next = manager
            .finish(&first, Ok(Attempt::Done(Box::new(created.clone()))))
            .unwrap()
            .expect("換好了");
        assert_eq!(next.id, created.id);
        assert_eq!(snapshot(&fixture, &created.id)["profile"], relay.as_str());
        assert_eq!(
            snapshot(&fixture, &created.id)["reconnect"]["pending"],
            true
        );
        manager.shutdown();
    }

    fn launch_request(fixture: &Fixture) -> Launch {
        Launch {
            project_id: fixture.project.clone(),
            agent: "claude".into(),
            args: vec![],
            title: None,
            cols: Some(100),
            rows: Some(30),
            initial_prompt: None,
            replaces: None,
            worktree: None,
            fork_of: None,
            parent: None,
            compare: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            profile: None,
            ..Default::default()
        }
    }

    fn saved_session(
        fixture: &Fixture,
        status: &str,
        agent: &str,
        conversation: Option<&str>,
    ) -> SessionInfo {
        let info = SessionInfo {
            context_window: None,
            directory: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            hibernated: false,
            team_id: None,
            team_name: None,
            member_name: None,
            owner_backend_id: None,
            owner_project_id: None,
            pool_share_id: None,
            pool_replica_id: None,
            id: uuid::Uuid::new_v4().to_string(),
            project_id: fixture.project.clone(),
            title: "占位".into(),
            agent: agent.into(),
            executable: agent.into(),
            args: vec![],
            created_at: now(),
            status: status.into(),
            exit_code: None,
            terminal_title: None,
            agent_session_id: conversation.map(str::to_owned),
            replaces: None,
            worktree: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
        };
        fixture.manager.store.save_session(&info).unwrap();
        info
    }

    /// 佔一個名額的會話（只有紀錄，沒有程序）。
    fn filler(fixture: &Fixture) -> String {
        let info = saved_session(fixture, "running", "shell", None);
        let runtime = fixture.manager.find(&info.id).unwrap();
        fixture
            .manager
            .live
            .lock()
            .unwrap()
            .insert(info.id.clone(), runtime);
        info.id
    }

    #[test]
    fn a_full_house_or_a_cli_that_dies_on_start_is_reported() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        fixture.written(first.pid.unwrap());
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        // 別的會話已經佔滿名額（新的接替它，不另外算）：先擋下，不先結束舊的。
        let fillers = (0..16).map(|_| filler(&fixture)).collect::<Vec<_>>();
        let error = manager
            .reconnect(&info.id)
            .err()
            .expect("要報錯")
            .to_string();
        assert!(error.contains("上限"), "{error}");
        assert_eq!(first.info.lock().unwrap().status, "running");
        assert_eq!(snapshot(&fixture, &info.id)["reconnect"]["error"], error);
        manager.live.lock().unwrap().remove(&fillers[0]);
        // 啟動參數寫錯，新的一啟動就結束：照實說，不當成換好了。
        let mut broken = fixture.launch("two");
        broken.args.push("--die".into());
        manager.set_launch("claude", broken).unwrap();
        let error = manager
            .reconnect(&info.id)
            .err()
            .expect("要報錯")
            .to_string();
        assert!(error.contains("一启动就结束了（退出码 3）"), "{error}");
        let state = snapshot(&fixture, &info.id)["reconnect"].clone();
        assert!(state.get("done").is_none(), "{state}");
        manager.shutdown();
    }

    #[test]
    fn settings_reconnect_schedules_every_stale_session_of_that_cli() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let a = start(&fixture);
        let b = start(&fixture);
        for id in [&a.id, &b.id] {
            fixture.written(fixture.runtime(id).pid.unwrap());
        }
        assert_eq!(manager.reconnect_stale("claude").unwrap(), 0);
        // 程序換了也算還在用舊的；換回原本的就不算。
        let fake = fixture.directory.path().join("bin/claude");
        let copy = fixture.directory.path().join("bin/claude-next");
        fs::copy(&fake, &copy).unwrap();
        manager
            .set_executable("claude", Some(copy.to_str().unwrap()))
            .unwrap();
        assert!(snapshot(&fixture, &a.id)["reconnect"]["config"].is_string());
        manager
            .set_executable("claude", Some(fake.to_str().unwrap()))
            .unwrap();
        assert!(snapshot(&fixture, &a.id).get("reconnect").is_none());
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        assert_eq!(manager.reconnect_stale("codex").unwrap(), 0);
        assert_eq!(manager.reconnect_stale("claude").unwrap(), 2);
        for id in [&a.id, &b.id] {
            assert_eq!(snapshot(&fixture, id)["reconnect"]["pending"], true);
        }
        manager.cancel_reconnect(&a.id).unwrap();
        assert!(snapshot(&fixture, &a.id)["reconnect"]
            .get("pending")
            .is_none());
        assert!(manager.reconnect_stale("shell").is_err());
        manager.shutdown();
    }

    #[test]
    fn reconnect_aborted_by_project_removal_never_drops_queued_messages() {
        let fixture = fixture();
        let manager = &fixture.manager;
        manager.set_launch("claude", fixture.launch("one")).unwrap();
        let info = start(&fixture);
        let first = fixture.runtime(&info.id);
        let (args, _) = fixture.written(first.pid.unwrap());
        let conversation =
            args[args.iter().position(|arg| arg == "--session-id").unwrap() + 1].clone();
        converse(&fixture, &conversation);
        manager.set_launch("claude", fixture.launch("two")).unwrap();
        first.input_at.store(0, Ordering::Relaxed);
        first
            .queue
            .lock()
            .unwrap()
            .push("排队消息不丢失", now())
            .unwrap();

        // 1) 結束舊程序前項目已標記正在移除：直接拒絕且不動舊程序與排隊訊息。
        manager
            .removing_projects
            .lock()
            .unwrap()
            .insert(info.project_id.clone());
        let err = manager.reconnect(&info.id).err().unwrap().to_string();
        assert!(err.contains("所属项目正在移除"), "{err}");
        assert_eq!(first.info.lock().unwrap().status, "running");
        assert_eq!(first.queue.lock().unwrap().items().len(), 1);
        assert_eq!(
            first.queue.lock().unwrap().items()[0].text,
            "排队消息不丢失"
        );
        manager
            .removing_projects
            .lock()
            .unwrap()
            .remove(&info.project_id);

        // 2) 項目移除與重新連接同時發生：取得 launch 後要先檢查，不能結束舊程序或取走排隊訊息。
        let project_id = info.project_id.clone();
        let locked = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let _launch = manager.launch.lock().unwrap();
                locked.wait();
                manager.removing_projects.lock().unwrap().insert(project_id);
            });
            locked.wait();
            manager.run_reconnect(&first);
        });

        let recon_err = snapshot(&fixture, &info.id)["reconnect"]["error"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        assert!(recon_err.contains("所属项目正在移除"), "{recon_err}");
        assert_eq!(first.info.lock().unwrap().status, "running");
        let kept = first.queue.lock().unwrap().items().to_vec();
        assert_eq!(kept.len(), 1, "queued message must be preserved: {kept:?}");
        assert_eq!(kept[0].text, "排队消息不丢失");

        manager
            .removing_projects
            .lock()
            .unwrap()
            .remove(&info.project_id);
        manager.shutdown();
    }

    #[test]
    fn agy_profile_launch_injects_flag_env_and_default_omits_flag() {
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }

        let fixture = fixture();
        let manager = &fixture.manager;
        let _stop = Stop(manager);
        let default_root = fixture.directory.path().join("agy");
        let default_gemini = default_root.parent().unwrap();
        fs::create_dir_all(default_root.join("brain")).unwrap();
        fs::write(default_gemini.join("AGENTS.md"), "# shared").unwrap();
        fs::write(default_root.join("settings.json"), r#"{"theme":"dark"}"#).unwrap();

        let fake = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             if [ \"$1\" = --gemini_dir ] && [ \"$3\" = conversations ] && [ \"$4\" = list ]; then exit 0; fi\n\
             {\n\
               printf 'FORCE=%s\\n' \"$AGY_CLI_FORCE_FILE_TOKEN_STORAGE\"\n\
               printf 'SETTINGS=%s\\n' \"$TAP_CODE_AGY_SETTINGS_PATH\"\n\
               printf 'ACCOUNT=%s\\n' \"$TAP_CODE_ACCOUNT_ID\"\n\
               printf 'GEN=%s\\n' \"$TAP_CODE_ACCOUNT_GENERATION\"\n\
               for arg in \"$@\"; do printf 'ARG=%s\\n' \"$arg\"; done\n\
             } > \"$FAKE_OUT/launch-$$.tmp\"\n\
             mv \"$FAKE_OUT/launch-$$.tmp\" \"$FAKE_OUT/launch-$$\"\n\
             exec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();
        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![EnvVar {
                        name: "FAKE_OUT".into(),
                        value: fixture.out().to_string_lossy().into_owned(),
                    }],
                    args: vec![],
                },
            )
            .unwrap();

        let read_dump = |pid: u32| -> String {
            let path = fixture.out().join(format!("launch-{pid}"));
            let started = std::time::Instant::now();
            while !path.exists() {
                assert!(
                    started.elapsed() < Duration::from_secs(30),
                    "未寫出啟動紀錄"
                );
                std::thread::sleep(Duration::from_millis(20));
            }
            fs::read_to_string(&path).unwrap()
        };

        // 1) 預設帳號（storage_mode = default）：不帶 --gemini_dir。
        let ts = now();
        manager
            .store
            .insert_agent_account(&crate::storage::AgentAccountRow {
                id: "acct-default".into(),
                cli: "agy".into(),
                name: "默认账号".into(),
                identity_key: None,
                format_version: 2,
                status: "active".into(),
                storage_mode: "default".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            })
            .unwrap();
        manager
            .store
            .upsert_agent_account_slot(&crate::storage::AgentAccountSlotRow {
                cli: "agy".into(),
                active_account_id: Some("acct-default".into()),
                generation: 1,
                last_fingerprint: None,
                updated_at: ts,
            })
            .unwrap();

        let s1 = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .unwrap();
        let dump1 = read_dump(fixture.runtime(&s1.id).pid.unwrap());
        assert!(!dump1.contains("ARG=--gemini_dir"), "{dump1}");
        assert!(dump1.contains("ACCOUNT=acct-default\n"), "{dump1}");
        assert!(dump1.contains("GEN=1\n"), "{dump1}");
        assert!(
            dump1.contains(&format!(
                "SETTINGS={}\n",
                default_root.join("settings.json").display()
            )),
            "{dump1}"
        );
        manager.terminate(&s1.id).unwrap();

        // 2) 獨立設定檔帳號（storage_mode = profile）：帶 --gemini_dir <profile> 與檔案令牌環境變數。
        manager
            .store
            .insert_agent_account(&crate::storage::AgentAccountRow {
                id: "acct-work".into(),
                cli: "agy".into(),
                name: "工作账号".into(),
                identity_key: None,
                format_version: 2,
                status: "active".into(),
                storage_mode: "profile".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            })
            .unwrap();
        manager
            .store
            .upsert_agent_account_slot(&crate::storage::AgentAccountSlotRow {
                cli: "agy".into(),
                active_account_id: Some("acct-work".into()),
                generation: 2,
                last_fingerprint: None,
                updated_at: ts,
            })
            .unwrap();

        let s2 = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .unwrap();
        let dump2 = read_dump(fixture.runtime(&s2.id).pid.unwrap());
        let expected_profile = fixture
            .directory
            .path()
            .join("accounts/agy/acct-work/profile");
        assert!(
            dump2.contains(&format!(
                "ARG=--gemini_dir\nARG={}\n",
                expected_profile.display()
            )),
            "{dump2}"
        );
        assert!(dump2.contains("FORCE=1\n"), "{dump2}");
        assert!(dump2.contains("ACCOUNT=acct-work\n"), "{dump2}");
        assert!(dump2.contains("GEN=2\n"), "{dump2}");
        assert!(
            dump2.contains(&format!(
                "SETTINGS={}\n",
                expected_profile
                    .join("antigravity-cli/settings.json")
                    .display()
            )),
            "{dump2}"
        );
        assert!(
            fs::symlink_metadata(expected_profile.join("antigravity-cli/brain"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert!(
            !fs::symlink_metadata(expected_profile.join("antigravity-cli/settings.json"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        manager.terminate(&s2.id).unwrap();
    }

    #[test]
    fn agy_profile_probe_rejects_unsupported_binary() {
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }

        let fixture = fixture();
        let manager = &fixture.manager;
        let _stop = Stop(manager);
        let fake = fixture.directory.path().join("bin/agy-old");
        fs::write(
            &fake,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             echo 'flag provided but not defined: -gemini_dir' >&2\n\
             exit 2\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();

        let ts = now();
        manager
            .store
            .insert_agent_account(&crate::storage::AgentAccountRow {
                id: "acct-profile".into(),
                cli: "agy".into(),
                name: "独立账号".into(),
                identity_key: None,
                format_version: 2,
                status: "active".into(),
                storage_mode: "profile".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            })
            .unwrap();
        manager
            .store
            .upsert_agent_account_slot(&crate::storage::AgentAccountSlotRow {
                cli: "agy".into(),
                active_account_id: Some("acct-profile".into()),
                generation: 1,
                last_fingerprint: None,
                updated_at: ts,
            })
            .unwrap();

        let err = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .err()
            .expect("不支援 --gemini_dir 必須明確拒絕，不可靜默退回預設目錄")
            .to_string();
        assert!(err.contains("--gemini_dir"), "{err}");
    }

    #[test]
    fn user_initiated_reconnect_runs_immediately_during_background_tasks_while_auto_tick_waits() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let fake = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             for arg in \"$@\"; do printf '%s\\n' \"$arg\"; done > \"$FAKE_OUT/args-$$.tmp\"\n\
             mv \"$FAKE_OUT/args-$$.tmp\" \"$FAKE_OUT/args-$$\"\n\
             printf 'ready\\n'\n\
             exec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();
        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![EnvVar {
                        name: "FAKE_OUT".into(),
                        value: fixture.out().to_string_lossy().into_owned(),
                    }],
                    args: vec![],
                },
            )
            .unwrap();

        let session = manager
            .create(Launch {
                agent: "agy".into(),
                args: vec!["--model".into(), "Gemini 4 Neon (High)".into()],
                ..launch_request(&fixture)
            })
            .unwrap();
        let runtime = fixture.runtime(&session.id);
        runtime.input_at.store(0, Ordering::Relaxed);

        // 模擬當前回合已完成但仍有背景命令執行中（CliState::Background）。
        let status_dir = fixture.directory.path().join("statusline");
        fs::create_dir_all(&status_dir).unwrap();
        let line = json!({
            "product": "antigravity",
            "agent_state": "idle",
            "task_count": 1,
            "at": now(),
            "model": {
                "id": "Gemini 4 Neon (High)",
                "display_name": "Gemini 4 Neon (High)"
            }
        });
        fs::write(
            status_dir.join(format!("{}.json", session.id)),
            line.to_string(),
        )
        .unwrap();

        let (cli, detail) = manager.cli_view(&runtime);
        assert_eq!(cli, CliState::Background);
        assert!(detail.shells);

        // 背景自動排定仍須等待背景命令結束，不自動中斷。
        runtime.reconnect.lock().unwrap().pending = true;
        assert_eq!(tick(&runtime, cli, detail, now()), Tick::Idle);
        runtime.reconnect.lock().unwrap().pending = false;

        // 使用者主動切換模型／點按「现在重新连接」：即使有背景命令也立即重連，不再卡在排定中。
        let picked = Picked::checked(Some("Gemini 4 Neon (Low)".into()), None)
            .unwrap()
            .unwrap();
        let started = std::time::Instant::now();
        let created = manager
            .reconnect_with(&session.id, Some(picked))
            .unwrap()
            .expect("使用者主動重連在 Background 狀態下應立即執行");
        assert!(
            started.elapsed() < Duration::from_millis(1_600),
            "有輸出且穩定存活應提前結束 2 秒等待：{:?}",
            started.elapsed()
        );
        assert_eq!(created.replaces.as_deref(), Some(session.id.as_str()));

        let next_pid = fixture.runtime(&created.id).pid.unwrap();
        let args_path = fixture.out().join(format!("args-{next_pid}"));
        wait_until(|| args_path.is_file());
        let next_args: Vec<String> = fs::read_to_string(&args_path)
            .unwrap()
            .lines()
            .map(String::from)
            .collect();
        let pos = next_args.iter().position(|a| a == "--model").unwrap();
        assert_eq!(next_args[pos + 1], "Gemini 4 Neon (Low)");
    }

    #[test]
    fn delayed_startup_crash_within_grace_window_is_still_caught_and_reported() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let fake = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             case \" $* \" in *\" --crash-200ms \"*) printf 'booting...\\n'; sleep 0.2; exit 4;; esac\n\
             exec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        manager.set_executable("agy", fake.to_str()).unwrap();
        let session = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .unwrap();
        fixture
            .runtime(&session.id)
            .input_at
            .store(0, Ordering::Relaxed);

        let status_dir = fixture.directory.path().join("statusline");
        fs::create_dir_all(&status_dir).unwrap();
        fs::write(
            status_dir.join(format!("{}.json", session.id)),
            json!({"product": "antigravity", "agent_state": "idle", "at": now()}).to_string(),
        )
        .unwrap();

        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![],
                    args: vec!["--crash-200ms".into()],
                },
            )
            .unwrap();
        let error = manager
            .reconnect(&session.id)
            .err()
            .expect("200ms 後崩潰的替換程序必須被寬限期攔截")
            .to_string();
        assert!(
            error.contains("一启动就结束了（退出码 4）"),
            "unexpected error: {error}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn agy_context_window_env_applies_across_all_launch_reconnect_restore_and_team_paths() {
        use crate::harness::agy::cli::AUTO_COMPACT_OVERRIDE_ENV;
        use std::os::unix::fs::PermissionsExt;

        let inherited_mode =
            std::env::var("TAP_CODE_TEST_AGY_INHERITED_OVERRIDE").as_deref() == Ok("1");
        if !inherited_mode && std::env::var_os(AUTO_COMPACT_OVERRIDE_ENV).is_some() {
            agents::rerun_exact_test_with_env(
                "sessions::reconnect::process_tests::agy_context_window_env_applies_across_all_launch_reconnect_restore_and_team_paths",
                &[],
                &[AUTO_COMPACT_OVERRIDE_ENV],
            );
            return;
        }

        let fixture = fixture();
        let manager = &fixture.manager;

        let fake_agy = fixture.directory.path().join("bin/agy");
        fs::write(
            &fake_agy,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.6.4; exit 0; fi\n\
             {\n\
               printf 'SET=%s\\n' \"${AGY_CLI_AUTO_COMPACT_OVERRIDE+1}\"\n\
               printf 'VAL=%s\\n' \"$AGY_CLI_AUTO_COMPACT_OVERRIDE\"\n\
               printf 'TEAM=%s\\n' \"$TAP_CODE_TEAM_ID\"\n\
               for arg in \"$@\"; do printf 'ARG=%s\\n' \"$arg\"; done\n\
             } > \"$FAKE_OUT/agy-$$.tmp\"\n\
             mv \"$FAKE_OUT/agy-$$.tmp\" \"$FAKE_OUT/agy-$$\"\n\
             exec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake_agy, fs::Permissions::from_mode(0o755)).unwrap();
        let ready_deadline = std::time::Instant::now() + Duration::from_secs(10);
        while let Err(err) = std::process::Command::new(&fake_agy)
            .arg("--version")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            if err.kind() != std::io::ErrorKind::ExecutableFileBusy
                || std::time::Instant::now() >= ready_deadline
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        manager.set_executable("agy", fake_agy.to_str()).unwrap();
        let out_env = EnvVar {
            name: "FAKE_OUT".into(),
            value: fixture.out().to_string_lossy().into_owned(),
        };
        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![out_env.clone()],
                    args: vec![],
                },
            )
            .unwrap();

        let read_agy = |pid: u32| -> String {
            let path = fixture.out().join(format!("agy-{pid}"));
            let started = std::time::Instant::now();
            while !path.exists() {
                assert!(
                    started.elapsed() < Duration::from_secs(30),
                    "未寫出 agy 啟動環境紀錄 {}",
                    path.display()
                );
                std::thread::sleep(Duration::from_millis(20));
            }
            fs::read_to_string(&path).unwrap()
        };

        let terminate_and_wait = |id: &str| {
            manager.terminate(id).unwrap();
            let started = std::time::Instant::now();
            while manager.store.session(id).unwrap().status == "running" {
                assert!(
                    started.elapsed() < Duration::from_secs(10),
                    "會話未在時限內結束：{id}"
                );
                std::thread::sleep(Duration::from_millis(20));
            }
        };

        let conv = "11111111-2222-4333-8444-555555555555";
        let mark_idle = |id: &str| {
            let rt = fixture.runtime(id);
            rt.input_at.store(0, Ordering::Relaxed);
            let status_dir = fixture.directory.path().join("statusline");
            fs::create_dir_all(&status_dir).unwrap();
            fs::write(
                status_dir.join(format!("{id}.json")),
                json!({
                    "product": "antigravity",
                    "conversation_id": conv,
                    "agent_state": "idle",
                    "at": now()
                })
                .to_string(),
            )
            .unwrap();
        };

        if inherited_mode {
            assert_eq!(std::env::var(AUTO_COMPACT_OVERRIDE_ENV).unwrap(), "80%");
            let auto_sess = manager
                .launch_with_window(
                    Launch {
                        agent: "agy".into(),
                        ..launch_request(&fixture)
                    },
                    None,
                )
                .unwrap();
            let auto_dump = read_agy(fixture.runtime(&auto_sess.id).pid.unwrap());
            assert!(auto_dump.contains("SET=1\nVAL=80%\n"), "{auto_dump}");

            let chosen = manager
                .launch_with_window(
                    Launch {
                        agent: "agy".into(),
                        args: vec!["--conversation".into(), conv.into()],
                        ..launch_request(&fixture)
                    },
                    Some(500_000),
                )
                .unwrap();
            let chosen_dump = read_agy(fixture.runtime(&chosen.id).pid.unwrap());
            assert!(chosen_dump.contains("SET=1\nVAL=500000\n"), "{chosen_dump}");

            mark_idle(&chosen.id);
            let back_to_auto = manager.set_context_window(&chosen.id, None, true).unwrap();
            assert_eq!(back_to_auto["reconnected"], true);
            let next_id = back_to_auto["session"]["id"].as_str().unwrap();
            let back_dump = read_agy(fixture.runtime(next_id).pid.unwrap());
            assert!(back_dump.contains("SET=1\nVAL=80%\n"), "{back_dump}");
            manager.shutdown();
            return;
        }

        // 1) 「自动」時不注入變數。
        let auto_session = manager
            .launch_with_window(
                Launch {
                    agent: "agy".into(),
                    ..launch_request(&fixture)
                },
                None,
            )
            .unwrap();
        assert_eq!(auto_session.context_window, None);
        let auto_dump = read_agy(fixture.runtime(&auto_session.id).pid.unwrap());
        assert!(auto_dump.contains("SET=\nVAL=\n"), "{auto_dump}");
        terminate_and_wait(&auto_session.id);

        // 2) 使用者配置（profile.env）原有的值在「自动」時保留，選了上限時以選的為準，改回「自动」後恢復配置原值。
        let (user_profile_id, _) = manager
            .add_profile(
                "agy",
                agents::Profile {
                    name: "自订压缩比例".into(),
                    env: vec![
                        out_env.clone(),
                        EnvVar {
                            name: AUTO_COMPACT_OVERRIDE_ENV.into(),
                            value: "75%".into(),
                        },
                    ],
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let prof_auto = manager
            .launch_with_window(
                Launch {
                    agent: "agy".into(),
                    profile: Some(user_profile_id.clone()),
                    ..launch_request(&fixture)
                },
                None,
            )
            .unwrap();
        let prof_auto_dump = read_agy(fixture.runtime(&prof_auto.id).pid.unwrap());
        assert!(
            prof_auto_dump.contains("SET=1\nVAL=75%\n"),
            "{prof_auto_dump}"
        );
        terminate_and_wait(&prof_auto.id);

        let prof_override = manager
            .launch_with_window(
                Launch {
                    agent: "agy".into(),
                    profile: Some(user_profile_id),
                    args: vec!["--conversation".into(), conv.into()],
                    ..launch_request(&fixture)
                },
                Some(200_000),
            )
            .unwrap();
        let prof_override_dump = read_agy(fixture.runtime(&prof_override.id).pid.unwrap());
        assert!(
            prof_override_dump.contains("SET=1\nVAL=200000\n"),
            "{prof_override_dump}"
        );
        mark_idle(&prof_override.id);
        let prof_cleared = manager
            .set_context_window(&prof_override.id, None, true)
            .unwrap();
        assert_eq!(prof_cleared["reconnected"], true);
        let prof_cleared_id = prof_cleared["session"]["id"].as_str().unwrap();
        let prof_cleared_dump = read_agy(fixture.runtime(prof_cleared_id).pid.unwrap());
        assert!(
            prof_cleared_dump.contains("SET=1\nVAL=75%\n"),
            "{prof_cleared_dump}"
        );
        terminate_and_wait(prof_cleared_id);

        // 3) 新建（含副本會話欄位）、換模型重連、忙碌排定更改上限、空閒立即更改上限、恢復、「全部恢復」、改回自動移除。
        let replica_session = manager
            .launch_with_window(
                Launch {
                    agent: "agy".into(),
                    args: vec!["--conversation".into(), conv.into()],
                    owner_backend_id: Some("owner-b1".into()),
                    owner_project_id: Some("proj-owner".into()),
                    pool_share_id: Some("share-1".into()),
                    pool_replica_id: Some("replica-1".into()),
                    ..launch_request(&fixture)
                },
                Some(200_000),
            )
            .unwrap();
        assert_eq!(replica_session.context_window, Some(200_000));
        assert_eq!(
            replica_session.pool_replica_id.as_deref(),
            Some("replica-1")
        );
        let rep_dump = read_agy(fixture.runtime(&replica_session.id).pid.unwrap());
        assert!(rep_dump.contains("SET=1\nVAL=200000\n"), "{rep_dump}");

        // 換模型重連：沿用 200000 與副本歸屬。
        mark_idle(&replica_session.id);
        let model_switched = manager
            .reconnect_with(
                &replica_session.id,
                Some(Picked {
                    model: Some("Gemini 4 Neon (High)".into()),
                    effort: None,
                    auto_mode: false,
                }),
            )
            .unwrap()
            .unwrap();
        assert_eq!(model_switched.context_window, Some(200_000));
        assert_eq!(model_switched.pool_replica_id.as_deref(), Some("replica-1"));
        let model_dump = read_agy(fixture.runtime(&model_switched.id).pid.unwrap());
        assert!(model_dump.contains("SET=1\nVAL=200000\n"), "{model_dump}");
        assert!(
            model_dump.contains("ARG=--model\nARG=Gemini 4 Neon (High)\n"),
            "{model_dump}"
        );

        // 忙碌中更改上限為 500000：排定重連（pendingReconnect = true），回合結束後重連套用。
        fixture
            .runtime(&model_switched.id)
            .input_at
            .store(now(), Ordering::Relaxed);
        let pending_res = manager
            .set_context_window(&model_switched.id, Some(500_000), true)
            .unwrap();
        assert_eq!(pending_res["pendingReconnect"], true);
        assert_eq!(
            manager
                .store
                .session(&model_switched.id)
                .unwrap()
                .context_window,
            Some(200_000)
        );
        mark_idle(&model_switched.id);
        let after_busy = manager.reconnect(&model_switched.id).unwrap().unwrap();
        assert_eq!(after_busy.context_window, Some(500_000));
        let busy_dump = read_agy(fixture.runtime(&after_busy.id).pid.unwrap());
        assert!(busy_dump.contains("SET=1\nVAL=500000\n"), "{busy_dump}");

        // 空閒中更改上限為 1000000：立即重連套用。
        mark_idle(&after_busy.id);
        let immediate = manager
            .set_context_window(&after_busy.id, Some(1_000_000), true)
            .unwrap();
        assert_eq!(immediate["reconnected"], true);
        let one_m_id = immediate["session"]["id"].as_str().unwrap().to_string();
        assert_eq!(immediate["session"]["contextWindow"], 1_000_000);
        let one_m_dump = read_agy(fixture.runtime(&one_m_id).pid.unwrap());
        assert!(one_m_dump.contains("SET=1\nVAL=1000000\n"), "{one_m_dump}");

        // 結束後單獨「恢復」與重啟後「全部恢復」（BatchAction::Restore）均保留 1000000。
        terminate_and_wait(&one_m_id);
        let restored = manager.restore(&one_m_id).unwrap();
        assert_eq!(restored.context_window, Some(1_000_000));
        let restored_dump = read_agy(fixture.runtime(&restored.id).pid.unwrap());
        assert!(
            restored_dump.contains("SET=1\nVAL=1000000\n"),
            "{restored_dump}"
        );

        terminate_and_wait(&restored.id);
        let batch = manager.batch(
            super::super::BatchAction::Restore,
            std::slice::from_ref(&restored.id),
        );
        assert_eq!(batch.done.len(), 1);
        assert!(batch.failed.is_empty());
        let batch_restored = manager
            .store
            .sessions()
            .unwrap()
            .into_iter()
            .find(|s| s.replaces.as_deref() == Some(restored.id.as_str()))
            .unwrap();
        assert_eq!(batch_restored.context_window, Some(1_000_000));
        let batch_dump = read_agy(fixture.runtime(&batch_restored.id).pid.unwrap());
        assert!(batch_dump.contains("SET=1\nVAL=1000000\n"), "{batch_dump}");

        // 改回「自动」：重連後移除 AGY_CLI_AUTO_COMPACT_OVERRIDE。
        mark_idle(&batch_restored.id);
        let reset_auto = manager
            .set_context_window(&batch_restored.id, None, true)
            .unwrap();
        assert_eq!(reset_auto["reconnected"], true);
        assert!(reset_auto["session"].get("contextWindow").is_none());
        let reset_id = reset_auto["session"]["id"].as_str().unwrap();
        let reset_dump = read_agy(fixture.runtime(reset_id).pid.unwrap());
        assert!(reset_dump.contains("SET=\nVAL=\n"), "{reset_dump}");
        terminate_and_wait(reset_id);

        // 4) 團隊成員：首次啟動與休眠後喚醒皆帶上 AGY_CLI_AUTO_COMPACT_OVERRIDE 與團隊環境變數。
        let team_session = manager
            .create_team_session_with_window(
                Launch {
                    agent: "agy".into(),
                    args: vec!["--conversation".into(), conv.into()],
                    ..launch_request(&fixture)
                },
                vec![
                    ("TAP_CODE_TEAM_ID".into(), "team-agy-ctx".into()),
                    ("TAP_CODE_TEAM_ROLE".into(), "member".into()),
                ],
                crate::teams::SessionTeam {
                    team_id: "team-agy-ctx".into(),
                    team_name: "上下文测试组".into(),
                    member_name: "成员甲".into(),
                },
                Some(500_000),
            )
            .unwrap();
        assert_eq!(team_session.context_window, Some(500_000));
        let team_dump = read_agy(fixture.runtime(&team_session.id).pid.unwrap());
        assert!(
            team_dump.contains("SET=1\nVAL=500000\nTEAM=team-agy-ctx\n"),
            "{team_dump}"
        );
        terminate_and_wait(&team_session.id);
        let woken = manager
            .restore_with_env(
                &team_session.id,
                vec![
                    ("TAP_CODE_TEAM_ID".into(), "team-agy-ctx".into()),
                    ("TAP_CODE_TEAM_ROLE".into(), "member".into()),
                ],
            )
            .unwrap();
        assert_eq!(woken.context_window, Some(500_000));
        let woken_dump = read_agy(fixture.runtime(&woken.id).pid.unwrap());
        assert!(
            woken_dump.contains("SET=1\nVAL=500000\nTEAM=team-agy-ctx\n"),
            "{woken_dump}"
        );
        terminate_and_wait(&woken.id);

        // 5) Claude Code 與 Codex 維持以參數設定上限、不注入 AGY_CLI_AUTO_COMPACT_OVERRIDE。
        assert_eq!(Kind::of("claude").cli().unwrap().context_window_env(), None);
        assert_eq!(
            Kind::of("claude").cli().unwrap().context_window_flag(),
            Some(("--autocompact", ""))
        );
        assert_eq!(Kind::of("codex").cli().unwrap().context_window_env(), None);
        assert_eq!(
            Kind::of("codex").cli().unwrap().context_window_flag(),
            Some(("-c", "model_context_window="))
        );
        assert_eq!(
            Kind::of("agy").cli().unwrap().context_window_env(),
            Some(AUTO_COMPACT_OVERRIDE_ENV)
        );
        assert_eq!(Kind::of("agy").cli().unwrap().context_window_flag(), None);

        for (other_agent, expected_pair) in [
            ("claude", ["--autocompact", "500000"]),
            ("codex", ["-c", "model_context_window=500000"]),
        ] {
            let fake_other = fixture.directory.path().join(format!("bin/{other_agent}"));
            fs::write(
                &fake_other,
                "#!/bin/sh\n\
                 if [ \"$1\" = --version ]; then echo 1.0.0; exit 0; fi\n\
                 {\n\
                   printf 'SET=%s\\n' \"${AGY_CLI_AUTO_COMPACT_OVERRIDE+1}\"\n\
                   for arg in \"$@\"; do printf 'ARG=%s\\n' \"$arg\"; done\n\
                 } > \"$FAKE_OUT/other-$$.tmp\"\n\
                 mv \"$FAKE_OUT/other-$$.tmp\" \"$FAKE_OUT/other-$$\"\n\
                 exec /bin/cat\n",
            )
            .unwrap();
            fs::set_permissions(&fake_other, fs::Permissions::from_mode(0o755)).unwrap();
            manager
                .set_executable(other_agent, fake_other.to_str())
                .unwrap();
            manager
                .set_launch(
                    other_agent,
                    LaunchConfig {
                        env: vec![out_env.clone()],
                        args: vec![],
                    },
                )
                .unwrap();
            let other = manager
                .launch_with_window(
                    Launch {
                        agent: other_agent.into(),
                        ..launch_request(&fixture)
                    },
                    Some(500_000),
                )
                .unwrap();
            let other_pid = fixture.runtime(&other.id).pid.unwrap();
            let other_path = fixture.out().join(format!("other-{other_pid}"));
            let started = std::time::Instant::now();
            while !other_path.exists() {
                assert!(started.elapsed() < Duration::from_secs(30));
                std::thread::sleep(Duration::from_millis(20));
            }
            let other_dump = fs::read_to_string(&other_path).unwrap();
            assert!(other_dump.starts_with("SET=\n"), "{other_dump}");
            assert!(
                other_dump.contains(&format!(
                    "ARG={}\nARG={}\n",
                    expected_pair[0], expected_pair[1]
                )),
                "{other_dump}"
            );
            terminate_and_wait(&other.id);
        }

        manager.shutdown();

        // 6) 在隔離子測試程序中驗證父環境原有的 AGY_CLI_AUTO_COMPACT_OVERRIDE=80% 在「自动」與改回「自动」後均保留。
        agents::rerun_exact_test_with_env(
            "sessions::reconnect::process_tests::agy_context_window_env_applies_across_all_launch_reconnect_restore_and_team_paths",
            &[
                ("TAP_CODE_TEST_AGY_INHERITED_OVERRIDE", "1"),
                (AUTO_COMPACT_OVERRIDE_ENV, "80%"),
            ],
            &[],
        );
    }

    #[cfg(unix)]
    #[test]
    fn exited_replacement_before_status_settles_is_caught_with_exit_code() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let fake = fixture.directory.path().join("bin/agy");
        // 300ms 崩潰加上本機終端 500ms 停機觀察窗會超過首筆輸出後 600ms 的穩定存活門檻；
        // 健康檢查必須向子程序／收屍紀錄覆核仍在執行，不得在 info.status 尚未改為 exited 前誤判成功。
        fs::write(
            &fake,
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             case \" $* \" in *\" --crash-300ms \"*) printf 'booting...\\n'; sleep 0.3; exit 4;; esac\n\
             exec /bin/cat\n",
        )
        .unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        let ready_deadline = std::time::Instant::now() + Duration::from_secs(10);
        while let Err(err) = std::process::Command::new(&fake)
            .arg("--version")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            if err.kind() != std::io::ErrorKind::ExecutableFileBusy
                || std::time::Instant::now() >= ready_deadline
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        manager.set_executable("agy", fake.to_str()).unwrap();
        let session = manager
            .create(Launch {
                agent: "agy".into(),
                ..launch_request(&fixture)
            })
            .unwrap();
        fixture
            .runtime(&session.id)
            .input_at
            .store(0, Ordering::Relaxed);

        let status_dir = fixture.directory.path().join("statusline");
        fs::create_dir_all(&status_dir).unwrap();
        fs::write(
            status_dir.join(format!("{}.json", session.id)),
            json!({"product": "antigravity", "agent_state": "idle", "at": now()}).to_string(),
        )
        .unwrap();

        manager
            .set_launch(
                "agy",
                LaunchConfig {
                    env: vec![],
                    args: vec!["--crash-300ms".into()],
                },
            )
            .unwrap();
        let error = manager
            .reconnect(&session.id)
            .err()
            .expect("已退出的替換程序即使 info.status 尚在停機觀察窗內也不得被誤判為重連成功")
            .to_string();
        assert!(
            error.contains("一启动就结束了（退出码 4）"),
            "unexpected error: {error}"
        );
    }

    #[test]
    fn statusline_ready_requires_timestamp_not_older_than_replacement_launch() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let _shutdown = ShutdownOnDrop(manager);
        let session = start(&fixture);
        let status_dir = fixture.directory.path().join("statusline");
        fs::create_dir_all(&status_dir).unwrap();
        let path = status_dir.join(format!("{}.json", session.id));

        fs::write(&path, json!({"model": {"id": "opus"}}).to_string()).unwrap();
        assert!(
            !manager.statusline_ready(&session.id, 1_000),
            "缺少時間戳的狀態檔不可視為新程序已就緒"
        );

        fs::write(
            &path,
            json!({"model": {"id": "opus"}, "at": 999}).to_string(),
        )
        .unwrap();
        assert!(
            !manager.statusline_ready(&session.id, 1_000),
            "早於替換程序啟動時刻的舊狀態檔不可視為已就緒"
        );

        fs::write(
            &path,
            json!({"model": {"id": "opus"}, "at": 1_000}).to_string(),
        )
        .unwrap();
        assert!(manager.statusline_ready(&session.id, 1_000));
    }
}
