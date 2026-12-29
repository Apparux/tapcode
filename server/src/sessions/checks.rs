//! 設定 → Agent 的狀態與檢查接到哪個 CLI、哪一組配置：版本與登入狀態（照預設那一組的環境變數）、
//! 有沒有新版本（上網查，記一小時）、更新（在背景跑，頁面來問跑到哪裡）、用某一組配置測試連線（不送
//! 內容給模型，見 agents/probe.rs），以及 CLI 自己的設定檔現在寫了什麼。命令怎麼跑、輸出怎麼讀在
//! agents/checks.rs，查新版本在 agents/releases.rs，讀設定檔在 agents/current.rs。

use super::Manager;
use crate::{
    agents::{
        self,
        checks::{self, Test},
        current::Current,
        defs::{self, Kind, Update},
        files::{self, ConfigFile},
        install::{self, Install, Method, Requirement},
        probe::{self, Target},
        releases::{self, Found},
        Agent,
    },
    harness::cli::Cli,
    storage::now,
};
use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    cmp::Ordering,
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering as AtomicOrdering},
        Arc,
    },
    time::{Duration, Instant},
};

/// 對話解析體檢與核對狀態的修訂號：事件連線照它推送最新的 `/parsers` 摘要。
static PARSERS_REVISION: AtomicU64 = AtomicU64::new(0);

pub fn parsers_revision() -> u64 {
    PARSERS_REVISION.load(AtomicOrdering::Relaxed)
}

fn bump_parsers() {
    PARSERS_REVISION.fetch_add(1, AtomicOrdering::Relaxed);
    crate::events::notify();
}

/// CLI 更新、安裝與 Node.js 下載工作狀態的修訂號：事件連線按需推送。
static AGENT_JOBS_REVISION: AtomicU64 = AtomicU64::new(0);

pub fn agent_jobs_revision() -> u64 {
    AGENT_JOBS_REVISION.load(AtomicOrdering::Relaxed)
}

fn bump_agent_jobs() {
    AGENT_JOBS_REVISION.fetch_add(1, AtomicOrdering::Relaxed);
    crate::events::notify();
}

/// 看版本、登入狀態最多等多久。
const QUICK: Duration = Duration::from_secs(15);
/// 更新最多等多久。
const UPDATE: Duration = Duration::from_secs(600);
/// 更新的輸出留多少字給頁面看。
const UPDATE_OUTPUT: usize = 4000;
/// 下載 Node.js 的工作在 `updates` 裡用這個鍵（CLI 的 ID 不會是這樣）。
const NODE_JOB: &str = "@node";
/// 下載 Node.js 最多等多久（壓縮包約 50 MB）。
const NODE_DOWNLOAD: Duration = Duration::from_secs(900);

/// 一次更新跑到哪裡（頁面輪流來問）。
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateJob {
    pub running: bool,
    /// 這次是安裝（CLI 找不到時的「安装」、下載 Node.js），不是更新。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub install: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ok: Option<bool>,
    /// 更新命令最後的輸出（失敗時寫錯在哪裡）。
    #[serde(skip_serializing_if = "String::is_empty")]
    pub output: String,
    /// 更新前後的版本。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub after: Option<String>,
    pub started_at: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<u64>,
}

/// 必備的元件缺了時給頁面看的原因。
fn missing_text(missing: &Requirement) -> String {
    match missing.name {
        "node" => match (&missing.version, missing.need) {
            (Some(version), Some(need)) => {
                format!("Node.js 版本过旧：需要 {need} 或更新的版本，当前为 {version}")
            }
            (None, Some(need)) if missing.path.is_some() => {
                format!("无法读取 Node.js 的版本（需要 {need} 或更新的版本）")
            }
            (_, Some(need)) => format!("执行机器上没有 Node.js（需要 {need} 或更新的版本）"),
            _ => "执行机器上没有 Node.js".into(),
        },
        "curl" => "执行机器上没有 curl 或 wget".into(),
        name => format!("执行机器上没有 {name}"),
    }
}

/// 專案目錄的備份放在以目錄算出的名稱底下（不同專案的同名檔不會混在一起）。
fn etag_of_path(dir: &std::path::Path) -> String {
    crate::edit::etag_of(dir.to_string_lossy().as_bytes())
}

/// 查新版本的結果記多久：查到的一小時，查不到的五分鐘（「重新检查」不管這個）。
const RELEASE_FRESH: Duration = Duration::from_secs(3600);
const RELEASE_RETRY: Duration = Duration::from_secs(300);
/// 更新說明最多給幾版（落後很多版時其餘看完整的更新說明）。
const RELEASE_NOTES: usize = 12;

/// 查過一次新版本。
#[derive(Clone, Debug)]
pub struct ReleaseCheck {
    at: Instant,
    checked_at: u64,
    result: std::result::Result<Found, String>,
}

impl ReleaseCheck {
    fn fresh(&self) -> bool {
        self.at.elapsed()
            < if self.result.is_ok() {
                RELEASE_FRESH
            } else {
                RELEASE_RETRY
            }
    }
}

/// 跑一個 CLI 的命令要用的：程序、子程序的 PATH、環境變數、工作目錄。
struct Runner {
    program: PathBuf,
    path: Option<std::ffi::OsString>,
    env: Vec<(String, String)>,
    cwd: PathBuf,
}

impl Runner {
    fn run(&self, args: &[&str], timeout: Duration) -> Result<checks::Run> {
        let args: Vec<String> = args.iter().map(|arg| arg.to_string()).collect();
        self.run_owned(&args, timeout)
    }

    fn run_owned(&self, args: &[String], timeout: Duration) -> Result<checks::Run> {
        checks::run(
            &self.program,
            args,
            &self.env,
            self.path.as_ref(),
            &self.cwd,
            timeout,
        )
    }

    fn version(&self) -> Option<String> {
        let run = self.run(&["--version"], QUICK).ok()?;
        run.ok()
            .then(|| checks::version_of(&format!("{}\n{}", run.stdout, run.stderr)))
            .flatten()
    }
}

impl Manager {
    /// 跑檢查命令的工作目錄（資料目錄下的 checks；不在任何專案裡，CLI 不會讀到專案的設定）。
    fn check_dir(&self) -> Result<PathBuf> {
        let dir = self
            .root
            .parent()
            .map_or_else(|| self.root.join("checks"), |data| data.join("checks"));
        std::fs::create_dir_all(&dir)?;
        Ok(dir)
    }

    /// 照這一組配置的環境變數跑這個 CLI 的命令（環境變數讀不出來時不帶）。
    fn runner(&self, agent: &Agent, profile: Option<&agents::Profile>) -> Result<Runner> {
        let program = PathBuf::from(&agent.executable);
        Ok(Runner {
            path: agents::child_path(&program, &self.native.search_list()),
            env: profile
                .map(|profile| {
                    profile
                        .env
                        .iter()
                        .map(|var| (var.name.clone(), var.value.clone()))
                        .collect()
                })
                .unwrap_or_default(),
            cwd: self.check_dir()?,
            program,
        })
    }

    /// 怎麼更新這個 CLI：它自己的命令，或用同一份 node 的 npm 重裝；沒有時是 `None`。
    fn update_command(&self, agent: &Agent) -> Option<(PathBuf, Vec<String>)> {
        let program = PathBuf::from(&agent.executable);
        match defs::update_of(&agent.id, &self.added_agents()) {
            Update::Own(args) => Some((program, args.iter().map(|arg| arg.to_string()).collect())),
            Update::Npm(package) => {
                let npm = program
                    .parent()
                    .map(|dir| dir.join("npm"))
                    .filter(|path| agents::is_executable(path))
                    .or_else(|| agents::find("npm", &self.native.search_list()))?;
                Some((
                    npm,
                    vec!["install".into(), "-g".into(), format!("{package}@latest")],
                ))
            }
            Update::None => None,
        }
    }

    /// 只查記憶體中已量過的版本（絕不為查模型清單另起 `--version` 子程序），供 `model-manifest.json` 過濾 `minCliVersion`。
    pub fn cached_cli_version(&self, id: &str) -> Option<String> {
        let agent = self.agent(id).ok()?;
        if !agent.available {
            return None;
        }
        let path = PathBuf::from(&agent.executable);
        self.versions
            .lock()
            .ok()?
            .get(&path)
            .map(|(_, version)| version.clone())
            .or_else(|| super::cached_cli_version_of(&path))
    }

    /// 這個 CLI 的狀態：找不找得到、版本、登入狀態（照預設那一組配置的環境變數跑它自己的命令）、
    /// 能不能更新、更新進度，以及對話解析（該 CLI 的紀錄外掛）的版本。
    pub fn agent_status(&self, id: &str) -> Result<Value> {
        let kind = self.configurable(id)?;
        // 剛在這裡按了更新（頁面接著讀這個狀態）：正在跑的會話立即標出還在用舊版本。
        self.check_programs();
        let agent = self.agent(id)?;
        let job = self.updates.lock().unwrap().get(id).cloned();
        let mut value = json!({
            "available": agent.available,
            "updatable": agent.available && self.update_command(&agent).is_some(),
        });
        if let Some(job) = job {
            value["update"] = serde_json::to_value(job)?;
        }
        // 對話解析：外掛版本與已核對的 CLI 版本（取內建版本與設定頁核對版本中較新者）；讀取已安裝的版本後
        // 再比較新舊。
        let about = self.native.harness(id).map(|harness| harness.about());
        let checked = about.map(|about| self.parser_checked(id, &about));
        if let (Some(about), Some(checked)) = (about, &checked) {
            value["parser"] = about.status(checked, None);
        }
        if !agent.available {
            return Ok(value);
        }
        let profiles = self.profiles(id).ok();
        let profile = profiles
            .as_ref()
            .map(|profiles| profiles.pick(None).clone());
        let runner = self.runner(&agent, profile.as_ref())?;
        // 版本與登入狀態一起跑（各要起一次 node，一起跑快一點）。
        let (version, auth) = std::thread::scope(|scope| {
            let version = scope.spawn(|| runner.version());
            // 登入狀態問 CLI 自己（harness/ 的 `Cli::auth_args`、`Cli::auth`；Codex 照配置選的供應者）。
            let auth = kind.cli().and_then(|cli| {
                if cli.auth_args().is_empty() {
                    return None;
                }
                let run = runner.run(cli.auth_args(), QUICK).ok()?;
                let args = profile
                    .as_ref()
                    .map(|profile| profile.args.clone())
                    .unwrap_or_default();
                cli.auth(&self.native, &run.stdout, &run.stderr, Some(&args))
            });
            (version.join().ok().flatten(), auth)
        });
        if let (Some(about), Some(checked), Some(version)) = (about, &checked, version.as_deref()) {
            value["parser"] = about.status(checked, Some(version));
        }
        if let Some(version) = version {
            value["version"] = Value::from(version);
        }
        if let Some(auth) = auth {
            value["auth"] = serde_json::to_value(auth)?;
        }
        Ok(value)
    }

    /// 裝著的版本（`--version`）：照程序檔的修改時間記著，更新後自己重查。
    async fn installed_version(&self, agent: &Agent) -> Option<String> {
        let path = PathBuf::from(&agent.executable);
        let stamp = std::fs::metadata(&path)
            .and_then(|meta| meta.modified())
            .ok();
        if let Some((at, version)) = self.versions.lock().unwrap().get(&path).cloned() {
            if Some(at) == stamp {
                return Some(version);
            }
        }
        let runner = self.runner(agent, None).ok()?;
        let version = tokio::task::spawn_blocking(move || runner.version())
            .await
            .ok()
            .flatten()?;
        if let Some(stamp) = stamp {
            self.versions
                .lock()
                .unwrap()
                .insert(path, (stamp, version.clone()));
        }
        Some(version)
    }

    /// 查新版本走的代理：預設那一組配置寫了代理就照它（跟 CLI 自己查更新一樣），不然照服務的。
    fn release_proxy(&self, id: &str) -> Option<String> {
        let profiles = self.profiles(id).ok()?;
        let profile = profiles.pick(None);
        [
            "HTTPS_PROXY",
            "https_proxy",
            "ALL_PROXY",
            "all_proxy",
            "HTTP_PROXY",
            "http_proxy",
        ]
        .iter()
        .find_map(|name| {
            profile
                .env
                .iter()
                .find(|var| var.name == *name && !var.value.trim().is_empty())
                .map(|var| var.value.trim().to_string())
        })
    }

    /// 這個 CLI 有沒有新版本：裝著的、這個頻道最新的、中間每一版的更新說明（新的在前）。查到的
    /// 記一小時（`refresh` 時重查）；查不到時照實寫原因。沒有公開版本的 CLI 是 `supported: false`。
    pub async fn agent_release(&self, id: &str, refresh: bool) -> Result<Value> {
        let kind = self.configurable(id)?;
        let agent = self.agent(id)?;
        let Some(source) = defs::release_of(id, &self.added_agents()) else {
            return Ok(json!({ "supported": false }));
        };
        // 有頻道的照它（Claude Code 照 settings.json 的 autoUpdatesChannel），其他的是 latest。
        let own_channel = kind.cli().and_then(|cli| cli.release_channel(&self.native));
        let channel = own_channel.clone().unwrap_or_else(|| "latest".to_string());
        let current = if agent.available {
            self.installed_version(&agent).await
        } else {
            None
        };
        let key = format!("{id}:{channel}");
        let cached = if refresh {
            None
        } else {
            self.releases
                .lock()
                .unwrap()
                .get(&key)
                .filter(|check| check.fresh())
                .cloned()
        };
        let check = match cached {
            Some(check) => check,
            None => {
                let result = match releases::client(self.release_proxy(id).as_deref()) {
                    Ok(client) => releases::fetch(
                        &client,
                        &releases::Endpoints::public(self.native.home.as_deref()),
                        &source,
                        &channel,
                        std::env::consts::OS,
                    )
                    .await
                    .map_err(|error| error.to_string()),
                    Err(error) => Err(error.to_string()),
                };
                let check = ReleaseCheck {
                    at: Instant::now(),
                    checked_at: now(),
                    result,
                };
                self.releases.lock().unwrap().insert(key, check.clone());
                check
            }
        };
        let mut value = json!({
            "supported": true,
            "url": source.notes.page(),
            "checkedAt": check.checked_at,
        });
        if own_channel.is_some() {
            value["channel"] = Value::from(channel);
        }
        if let Some(current) = &current {
            value["current"] = Value::from(current.clone());
        }
        match &check.result {
            Ok(found) => {
                value["latest"] = Value::from(found.latest.clone());
                value["newer"] = Value::from(current.as_deref().is_some_and(|current| {
                    releases::compare(&found.latest, current) == Ordering::Greater
                }));
                let notes = releases::between(&found.notes, current.as_deref(), &found.latest);
                value["more"] = Value::from(notes.len().saturating_sub(RELEASE_NOTES));
                value["notes"] = serde_json::to_value(
                    notes.into_iter().take(RELEASE_NOTES).collect::<Vec<_>>(),
                )?;
                if let Some(error) = &found.notes_error {
                    value["notesError"] = Value::from(error.clone());
                }
            }
            Err(error) => value["error"] = Value::from(error.clone()),
        }
        Ok(value)
    }

    /// 這個 CLI 自己的設定檔（settings.json、CLAUDE.md、config.toml…，見 agents/files.rs）。
    pub(super) fn config_files(&self, id: &str) -> Vec<ConfigFile> {
        files::list(id, &self.added_agents(), &self.native)
    }

    /// 設定檔的清單：在不在、多大、什麼時候改的（不帶內容）。
    pub fn agent_files(&self, id: &str) -> Result<Vec<files::Entry>> {
        self.configurable(id)?;
        let home = self.native.home.as_deref();
        Ok(self
            .config_files(id)
            .iter()
            .map(|file| files::entry(file, home))
            .collect())
    }

    fn config_file(&self, id: &str, file: &str) -> std::result::Result<ConfigFile, files::Error> {
        self.configurable(id)
            .map_err(|error| files::Error::Other(error.to_string()))?;
        self.config_files(id)
            .into_iter()
            .find(|item| item.id == file)
            .ok_or_else(|| files::Error::Other("没有这个设置文件".into()))
    }

    /// 讀一個設定檔的原文（還沒有時是空的）。
    pub fn agent_file(
        &self,
        id: &str,
        file: &str,
    ) -> std::result::Result<files::Opened, files::Error> {
        let file = self.config_file(id, file)?;
        files::read(&file, self.native.home.as_deref())
    }

    /// 存回一個設定檔（檢查格式、比對版本、先備份，見 files::write）。存好了就像改了設定 → Agent：
    /// 之前開的、還在跑的會話標出還在用舊的設定，等著重新連接。
    pub fn save_agent_file(
        &self,
        id: &str,
        file: &str,
        content: &str,
        etag: &str,
        force: bool,
    ) -> std::result::Result<String, files::Error> {
        let config = self.config_file(id, file)?;
        let backups = self
            .root
            .parent()
            .map_or_else(|| self.root.join("backups"), |data| data.join("backups"))
            .join("agent-files")
            .join(id);
        let etag = files::write(&config, content, etag, force, &backups)?;
        self.config_changed(id);
        Ok(etag)
    }

    /// 一個會話所在專案的設定檔（會話等級：只管這個專案），與那個目錄。
    fn session_files(
        &self,
        id: &str,
    ) -> std::result::Result<(String, PathBuf, Vec<ConfigFile>), files::Error> {
        let other = |error: anyhow::Error| files::Error::Other(error.to_string());
        let runtime = self.find(id).map_err(other)?;
        let agent = runtime.info.lock().unwrap().agent.clone();
        let dir = self
            .work_dir(id)
            .map_err(other)?
            .ok_or_else(|| files::Error::Other("找不到这个会话的项目目录".into()))?;
        let list = files::project(&agent, &dir);
        Ok((agent, dir, list))
    }

    /// 會話等級的設定：這個會話的專案目錄、那裡的設定檔，與在網頁上選「本会话都允许」交給 CLI 的
    /// 規則（只在這個程序裡有效）。
    pub fn session_settings(&self, id: &str) -> Result<Value> {
        let (agent, dir, list) = self
            .session_files(id)
            .map_err(|error| anyhow::anyhow!(error.message()))?;
        let home = self.native.home.as_deref();
        let granted = self
            .live
            .lock()
            .unwrap()
            .get(id)
            .map(|runtime| runtime.granted.lock().unwrap().clone());
        Ok(json!({
            "agent": agent,
            "dir": files::shown(&dir, home),
            "running": granted.is_some(),
            "granted": granted.unwrap_or_default(),
            "files": list.iter().map(|file| files::entry(file, home)).collect::<Vec<_>>(),
        }))
    }

    /// 這個會話專案裡的一個設定檔與那個目錄：CLI 的（`files::project`），與 Tap-Code 自己的
    /// tap-code.json（`files::ACTIONS`，專案動作）。
    fn session_config(
        &self,
        id: &str,
        file: &str,
    ) -> std::result::Result<(PathBuf, ConfigFile), files::Error> {
        let (_, dir, list) = self.session_files(id)?;
        let found = if file == files::ACTIONS {
            Some(files::actions(&dir))
        } else {
            list.into_iter().find(|item| item.id == file)
        };
        let found = found.ok_or_else(|| files::Error::Other("没有这个设置文件".into()))?;
        Ok((dir, found))
    }

    /// 讀這個會話專案裡的一個設定檔。
    pub fn session_file(
        &self,
        id: &str,
        file: &str,
    ) -> std::result::Result<files::Opened, files::Error> {
        let (_, file) = self.session_config(id, file)?;
        files::read(&file, self.native.home.as_deref())
    }

    pub(crate) fn project_backups_dir(&self, dir: &std::path::Path) -> std::path::PathBuf {
        let key = etag_of_path(dir);
        self.root
            .parent()
            .map_or_else(|| self.root.join("backups"), |data| data.join("backups"))
            .join("project-files")
            .join(key)
    }

    /// 存回這個會話專案裡的一個設定檔（檢查格式、比對版本、先備份）。不自己標出要重新連接：CLI
    /// 自己也會寫這些檔（選「不再询问」時寫 settings.local.json），由你在會話裡按重新連接。
    pub fn save_session_file(
        &self,
        id: &str,
        file: &str,
        content: &str,
        etag: &str,
        force: bool,
    ) -> std::result::Result<String, files::Error> {
        let (dir, file) = self.session_config(id, file)?;
        let backups = self.project_backups_dir(&dir);
        files::write(&file, content, etag, force, &backups)
    }

    /// CLI 自己的設定檔現在寫了什麼（Claude Code 的 settings.json、Codex 的 config.toml），加上
    /// 服務的環境變數裡跟它有關的幾個。其他 CLI 沒有讀得懂的設定檔，只列環境變數。
    pub fn agent_current(&self, id: &str) -> Result<Current> {
        let kind = self.configurable(id)?;
        match kind.cli().and_then(|cli| cli.current(&self.native)) {
            Some(current) => Ok(current),
            None => bail!("这个 CLI 没有 Tap-Code 读得懂的设置文件"),
        }
    }

    /// 開始更新這個 CLI（在背景跑，最多十分鐘）；已經在更新就不再開一次。傳回現在的狀態。正在跑的
    /// 會話照舊用舊的版本，重新連接或新開的才用新的。
    pub fn start_update(&self, id: &str) -> Result<Value> {
        self.configurable(id)?;
        let agent = self.agent(id)?;
        if !agent.available {
            bail!("执行机器上找不到这个 CLI");
        }
        let Some((program, args)) = self.update_command(&agent) else {
            bail!("这个 CLI 没有可以在这里跑的更新命令");
        };
        let runner = self.runner(&agent, None)?;
        {
            let mut updates = self.updates.lock().unwrap();
            if updates.get(id).is_some_and(|job| job.running) {
                bail!("正在更新");
            }
            updates.insert(
                id.to_string(),
                UpdateJob {
                    running: true,
                    started_at: now(),
                    ..UpdateJob::default()
                },
            );
        }
        bump_agent_jobs();
        let updates = std::sync::Arc::clone(&self.updates);
        let key = id.to_string();
        std::thread::spawn(move || {
            let before = runner.version();
            let result = checks::run(
                &program,
                &args,
                &runner.env,
                runner.path.as_ref(),
                &runner.cwd,
                UPDATE,
            );
            let after = runner.version();
            let (ok, output) = match result {
                Ok(run) => (run.ok(), {
                    let text = run.tail(UPDATE_OUTPUT);
                    if run.timed_out {
                        format!("{text}\n等太久没有结束，已经停下")
                    } else {
                        text
                    }
                }),
                Err(error) => (false, error.to_string()),
            };
            updates.lock().unwrap().insert(
                key,
                UpdateJob {
                    running: false,
                    install: false,
                    ok: Some(ok),
                    output,
                    before,
                    after,
                    started_at: now(),
                    finished_at: Some(now()),
                },
            );
            bump_agent_jobs();
        });
        self.agent_status(id)
    }

    /// 「安装」：這個 CLI 可以怎麼裝、這台機器缺什麼（`needs` 是 npm 上各套件要求的 Node.js 主版本，問得到的
    /// 才有），用哪一個 Node.js，以及安裝與下載 Node.js 的工作跑到哪裡。
    pub fn install_plan(&self, id: &str, needs: &HashMap<String, u32>) -> Result<Value> {
        let kind = self.configurable(id)?;
        let installs = kind
            .cli()
            .map_or(&[][..], |cli| cli.installs_for(cfg!(windows)));
        let agent = self.agent(id)?;
        let search = self.native.search_list();
        let cwd = self.check_dir()?;
        let node = install::node(&search, self.native.node_home().as_deref(), &cwd);
        let methods: Vec<install::Plan> = installs
            .iter()
            .map(|item| self.install_way(item, &search, &cwd, node.as_ref(), needs))
            .collect();
        let jobs = self.updates.lock().unwrap();
        Ok(json!({
            "available": agent.available,
            "methods": methods,
            "node": node,
            "job": jobs.get(id).filter(|job| job.install),
            "nodeJob": jobs.get(NODE_JOB),
        }))
    }

    /// 一種安裝方式在這台機器上：缺什麼、會跑什麼命令。
    fn install_way(
        &self,
        item: &Install,
        search: &[PathBuf],
        cwd: &Path,
        node: Option<&install::NodeInfo>,
        needs: &HashMap<String, u32>,
    ) -> install::Plan {
        let (need, prefix) = match item {
            Install::Npm { package, node } => (
                needs.get(*package).copied().unwrap_or(*node),
                self.npm_target(search, cwd),
            ),
            Install::Script { .. } | Install::PowerShell { .. } => (0, None),
        };
        let requirements = install::requirements(item, search, node, need);
        install::Plan {
            method: item.method(),
            command: install::command_text(item, prefix.as_deref()),
            ready: requirements.iter().all(|requirement| requirement.ok),
            requirements,
        }
    }

    /// npm 裝全域套件要不要改裝到使用者的 ~/.local：全域目錄寫不進去（系統的 Node，要管理員權限）時是。
    fn npm_target(&self, search: &[PathBuf], cwd: &Path) -> Option<PathBuf> {
        let npm = agents::find("npm", search)?;
        let prefix = install::npm_prefix(&npm, search, cwd)?;
        if install::npm_writable(&prefix) {
            return None;
        }
        self.native.home.as_ref().map(|home| {
            // Windows 的 npm 把全域執行檔直接放在 prefix，不另加 bin。
            home.join(if cfg!(windows) {
                ".local/bin"
            } else {
                ".local"
            })
        })
    }

    /// 開始安裝這個 CLI（在背景跑，最多十分鐘）：照選的方式，必備的元件不齊時不開始。裝好之後找得到它，
    /// 頁面重新讀 CLI 清單就好。
    pub fn start_install(
        &self,
        id: &str,
        method: Method,
        needs: &HashMap<String, u32>,
    ) -> Result<Value> {
        let kind = self.configurable(id)?;
        let item = *kind
            .cli()
            .and_then(|cli| {
                cli.installs_for(cfg!(windows))
                    .iter()
                    .find(|item| item.method() == method)
            })
            .ok_or_else(|| anyhow!("这个 CLI 不能这样安装"))?;
        if self.agent(id)?.available {
            bail!("执行机器上已经有这个 CLI");
        }
        let search = self.native.search_list();
        let cwd = self.check_dir()?;
        let node = install::node(&search, self.native.node_home().as_deref(), &cwd);
        let way = self.install_way(&item, &search, &cwd, node.as_ref(), needs);
        if let Some(missing) = way.requirements.iter().find(|requirement| !requirement.ok) {
            bail!(missing_text(missing));
        }
        let (program, args) = match item {
            Install::Script { url } => {
                let curl = agents::find("curl", &search).is_some();
                let bash = agents::find("bash", &search).context("执行机器上没有 bash")?;
                (
                    bash,
                    vec!["-c".to_string(), install::script_line(url, curl)],
                )
            }
            Install::PowerShell { url } => (
                agents::find("powershell.exe", &search).context("执行机器上没有 PowerShell")?,
                install::powershell_args(url),
            ),
            Install::Npm { package, .. } => {
                let npm = agents::find("npm", &search).context("执行机器上没有 npm")?;
                let target = self.npm_target(&search, &cwd);
                (npm, install::npm_args(package, target.as_deref()))
            }
        };
        {
            let mut updates = self.updates.lock().unwrap();
            if updates.get(id).is_some_and(|job| job.running) {
                bail!("正在安装");
            }
            updates.insert(
                id.to_string(),
                UpdateJob {
                    running: true,
                    install: true,
                    started_at: now(),
                    ..UpdateJob::default()
                },
            );
        }
        bump_agent_jobs();
        let updates = Arc::clone(&self.updates);
        let native = Arc::clone(&self.native);
        let key = id.to_string();
        let command = defs::builtin_command(id).unwrap_or(id).to_string();
        let path = agents::child_path(&program, &search);
        std::thread::spawn(move || {
            let result = checks::run(&program, &args, &[], path.as_ref(), &cwd, UPDATE);
            // 裝好之後照新的搜尋清單找（裝到 ~/.local/bin、Tap-Code 的 Node.js 底下都算）。
            let search = native.search_list();
            let after = agents::find(&command, &search)
                .and_then(|program| install::version(&program, &search, &cwd));
            let (ok, output) = match result {
                Ok(run) => (run.ok() && after.is_some(), {
                    let text = run.tail(UPDATE_OUTPUT);
                    if run.timed_out {
                        format!("{text}\n等太久没有结束，已经停下")
                    } else if run.ok() && after.is_none() {
                        format!("{text}\n安装命令已结束，但执行机器上仍找不到 {command}")
                    } else {
                        text
                    }
                }),
                Err(error) => (false, error.to_string()),
            };
            updates.lock().unwrap().insert(
                key,
                UpdateJob {
                    running: false,
                    install: true,
                    ok: Some(ok),
                    output,
                    after,
                    started_at: now(),
                    finished_at: Some(now()),
                    ..UpdateJob::default()
                },
            );
            bump_agent_jobs();
        });
        self.install_plan(id, needs)
    }

    /// 下載官方的 Node.js LTS 到資料目錄的 tools/node（在背景跑）：系統的 Node 沒有或太舊、你決定讓 Tap-Code
    /// 自己裝一份時。傳回工作的狀態。
    pub fn start_node_install(&self) -> Result<Value> {
        let tools = self.native.tools.clone().context("没有放工具的文件夹")?;
        let runtime = tokio::runtime::Handle::try_current().context("后端还没准备好")?;
        {
            let mut updates = self.updates.lock().unwrap();
            if updates.get(NODE_JOB).is_some_and(|job| job.running) {
                bail!("正在下载 Node.js");
            }
            updates.insert(
                NODE_JOB.to_string(),
                UpdateJob {
                    running: true,
                    install: true,
                    started_at: now(),
                    ..UpdateJob::default()
                },
            );
        }
        bump_agent_jobs();
        let updates = Arc::clone(&self.updates);
        runtime.spawn(async move {
            let progress = {
                let updates = Arc::clone(&updates);
                let last = std::sync::Mutex::new(Instant::now() - Duration::from_secs(1));
                move |line: &str| {
                    if let Some(job) = updates.lock().unwrap().get_mut(NODE_JOB) {
                        job.output = line.to_string();
                    }
                    let mut guard = last.lock().unwrap();
                    if guard.elapsed() >= Duration::from_millis(300) {
                        *guard = Instant::now();
                        drop(guard);
                        bump_agent_jobs();
                    }
                }
            };
            let client = crate::net_proxy::apply_env_proxy(
                reqwest::Client::builder()
                    .connect_timeout(Duration::from_secs(15))
                    .timeout(NODE_DOWNLOAD)
                    .user_agent(concat!("Tap-Code/", env!("CARGO_PKG_VERSION"))),
            )
            .build();
            let result = match client {
                Ok(client) => {
                    install::install_node(&client, &install::node_dist(), &tools, progress).await
                }
                Err(error) => Err(error.into()),
            };
            let (ok, output, after) = match result {
                Ok(version) => (true, format!("已安装 Node.js {version}"), Some(version)),
                Err(error) => (false, format!("{error:#}"), None),
            };
            updates.lock().unwrap().insert(
                NODE_JOB.to_string(),
                UpdateJob {
                    running: false,
                    install: true,
                    ok: Some(ok),
                    output,
                    after,
                    started_at: now(),
                    finished_at: Some(now()),
                    ..UpdateJob::default()
                },
            );
            bump_agent_jobs();
        });
        Ok(json!({ "nodeJob": self.updates.lock().unwrap().get(NODE_JOB) }))
    }

    /// 所有進行中或已結束的 CLI 更新、安裝與 Node.js 下載工作快照。
    pub fn agent_jobs_snapshot(&self) -> Value {
        let updates = self.updates.lock().unwrap();
        serde_json::to_value(&*updates).unwrap_or_else(|_| json!({}))
    }

    /// 「检测本机的 Agent」：每個認得的 CLI（接好的 Claude Code、Codex 與加 CLI 的範本）在這台機器上找得到幾份、
    /// 各是什麼版本，Tap-Code 現在用哪一份，範本加過了沒有，能不能直接安裝。
    pub fn detect_agents(&self) -> Result<Vec<Value>> {
        let search = self.native.search_list();
        let cwd = self.check_dir()?;
        let added = self.added_agents();
        let mut entries = Vec::new();
        for cli in crate::harness::cli::CLIS {
            let agent = self.agent(cli.id())?;
            entries.push(json!({
                "id": cli.id(),
                "name": cli.name(),
                "command": cli.id(),
                "builtin": true,
                "added": true,
                "using": agent.available.then_some(agent.executable),
                "installable": !cli.installs_for(cfg!(windows)).is_empty(),
            }));
        }
        for preset in defs::PRESETS {
            let used = added
                .iter()
                .any(|item| item.id == preset.id)
                .then(|| self.agent(preset.id).ok())
                .flatten();
            entries.push(json!({
                "id": preset.id,
                "name": preset.name,
                "command": preset.command,
                "builtin": false,
                "added": used.is_some(),
                "using": used.filter(|agent| agent.available).map(|agent| agent.executable),
                "install": preset.install,
            }));
        }
        // 每個命令各自找、問版本（一起問：每一份都要起一次程序）。
        let found: Vec<Vec<install::Found>> = std::thread::scope(|scope| {
            let asks: Vec<_> = entries
                .iter()
                .map(|entry| {
                    let command = entry["command"].as_str().unwrap_or_default().to_string();
                    let (search, cwd) = (&search, &cwd);
                    scope.spawn(move || install::found(&command, search, cwd))
                })
                .collect();
            asks.into_iter()
                .map(|ask| ask.join().unwrap_or_default())
                .collect()
        });
        for (entry, found) in entries.iter_mut().zip(found) {
            entry["found"] = json!(found);
        }
        Ok(entries)
    }

    /// 用存著的這一組配置實際跑一次（見 `test_with`）。
    pub fn test_profile(&self, id: &str, profile: &str) -> Result<Test> {
        self.configurable(id)?;
        let profiles = self.profiles(id)?;
        if !profiles.has(profile) {
            bail!("没有这组配置");
        }
        let profile = profiles.pick(Some(profile)).clone();
        self.test_with(id, &profile)
    }

    /// 還沒保存的配置（編輯中）先試一次：照樣檢查寫法，不存。
    pub fn test_draft(&self, id: &str, profile: agents::Profile) -> Result<Test> {
        self.configurable(id)?;
        let profile = agents::validate_profile(id, profile)?;
        self.test_with(id, &profile)
    }

    /// 用這一組配置測試連線，不送任何內容給模型（見 `agents::probe`）：Claude Code、Codex 指向非官方中轉或
    /// 自訂供應者時問模型清單；指向官方網域時略過後端直連探測（僅查 CLI 登入狀態與模型清單）。其他 CLI
    /// 看程序起不起得來。
    fn test_with(&self, id: &str, profile: &agents::Profile) -> Result<Test> {
        let kind = self.configurable(id)?;
        let agent = self.agent(id)?;
        if !agent.available {
            bail!("执行机器上找不到这个 CLI");
        }
        let profile = profile.clone();
        let runner = self.runner(&agent, Some(&profile))?;
        Ok(match kind {
            Kind::Cli(cli) => self.probe(cli, &agent, &profile, &runner),
            Kind::Terminal => {
                let run = runner.run(&["--version"], QUICK)?;
                let version = checks::version_of(&format!("{}\n{}", run.stdout, run.stderr));
                Test {
                    ok: run.ok(),
                    text: match (run.ok(), version) {
                        (true, Some(version)) => format!("可以启动，版本 {version}"),
                        (true, None) => "可以启动".into(),
                        (false, _) => checks::failure(&run),
                    },
                    ms: run.ms,
                    ..Test::default()
                }
            }
            Kind::Shell => bail!("终端没有配置"),
        })
    }

    /// 接好的 CLI 的測試（見 `test_with`；照 harness/ 的 `Cli`）。
    fn probe(
        &self,
        cli: &dyn Cli,
        _agent: &Agent,
        profile: &agents::Profile,
        runner: &Runner,
    ) -> Test {
        // CLI 啟動時看到的環境變數：配置的蓋過服務的；CLI 自己的設定再蓋過兩者（Claude Code 的 settings.json
        // env，見 current.rs）。
        let settings = cli.settings_env(&self.native);
        let lookup = |name: &str| -> Option<String> {
            settings
                .iter()
                .find(|(key, value)| key == name && !value.trim().is_empty())
                .map(|(_, value)| value.clone())
                .or_else(|| {
                    profile
                        .env
                        .iter()
                        .find(|var| var.name == name)
                        .map(|var| var.value.clone())
                })
                .or_else(|| std::env::var(name).ok())
        };
        let target = cli.probe_target(&self.native, &profile.args, &lookup);
        let client = probe::client(lookup);
        let runtime = tokio::runtime::Handle::current();
        // 用帳號登入的：登入狀態問 CLI 自己（不送內容；不看供應者）。
        let login = || {
            if cli.auth_args().is_empty() {
                return None;
            }
            let run = runner.run(cli.auth_args(), QUICK).ok()?;
            cli.auth(&self.native, &run.stdout, &run.stderr, None)
        };
        let mut test = match target {
            Target::Listing {
                api,
                base,
                key,
                headers,
                query,
            } => {
                let listed = if probe::is_official_host(&base) {
                    probe::Listed {
                        ok: true,
                        text: "已跳过官方直连探测".into(),
                        ms: 0,
                        models: Vec::new(),
                        warning: Some(
                            "为降低风控，后端不直接探测官方接口，请使用中转地址或在会话中由 CLI 连接"
                                .into(),
                        ),
                    }
                } else {
                    runtime.block_on(probe::list(&client, api, &base, &key, &headers, &query))
                };
                Test {
                    ok: listed.ok,
                    text: listed.text,
                    ms: listed.ms,
                    endpoint: Some(probe::host(&base)),
                    models: listed.models,
                    warning: listed.warning,
                }
            }
            Target::Account { base } => {
                let auth = login();
                // 僅讀取本機檔案、持久化與公開清單中的模型（不啟動無頭 CLI 子程序，不直連官方）。
                let models = crate::models::merge_catalog(
                    crate::models::load_cached(&self.store, cli.id()).models,
                    cli.cached_models(&self.native),
                    crate::models::load_observed(&self.store, cli.id()),
                    crate::models::manifest_models(cli.id(), None),
                    &crate::models::load_custom(&self.store, cli.id()),
                );
                let endpoint = Some(probe::host(&base));
                if probe::is_official_host(&base) {
                    match auth {
                        Some(auth) if !auth.ok => Test {
                            ok: false,
                            text: auth.text,
                            endpoint,
                            ..Test::default()
                        },
                        auth => Test {
                            ok: true,
                            text: auth
                                .map_or_else(|| "已跳过官方直连探测".into(), |auth| auth.text),
                            endpoint,
                            models: models.into_iter().map(|model| model.name).collect(),
                            warning: Some("为降低风控，后端不直接探测官方接口".into()),
                            ..Test::default()
                        },
                    }
                } else {
                    let reached = runtime.block_on(probe::reach(&client, &base));
                    match (auth, reached) {
                        (Some(auth), _) if !auth.ok => Test {
                            ok: false,
                            text: auth.text,
                            endpoint,
                            ..Test::default()
                        },
                        (_, Err(text)) => Test {
                            ok: false,
                            text,
                            endpoint,
                            ..Test::default()
                        },
                        (auth, Ok(ms)) => Test {
                            ok: true,
                            text: auth.map_or_else(
                                || "已连上".into(),
                                |auth| format!("{}，已连上", auth.text),
                            ),
                            ms,
                            endpoint,
                            models: models.into_iter().map(|model| model.name).collect(),
                            warning: None,
                        },
                    }
                }
            }
            Target::ThirdParty(name) => {
                let auth = login();
                Test {
                    ok: auth.as_ref().is_some_and(|auth| auth.ok),
                    text: auth.map_or_else(|| "未能读取登录状态".into(), |auth| auth.text),
                    warning: Some(format!("经 {name} 连接，此处不测试连接")),
                    ..Test::default()
                }
            }
            Target::Broken(text) => Test {
                ok: false,
                text,
                ..Test::default()
            },
        };
        // 供應者給了清單，配置要用的模型卻不在裡面：提醒（Claude Code 的別名不比）。
        let wanted = profile
            .model
            .clone()
            .or_else(|| cli.configured_model(&self.native, &profile.args));
        if test.ok && test.warning.is_none() && !test.models.is_empty() {
            if let Some(model) = wanted.filter(|model| {
                cli.listed_name(model) && !test.models.iter().any(|listed| listed == model)
            }) {
                test.warning = Some(format!("列表中没有要使用的模型 {model}，请确认名称"));
            }
        }
        test
    }
}

/// 在設定頁核對的版本（「核对当前版本」，存於設定表）。
#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct Verified {
    pub version: String,
    pub at: u64,
}

// 對話解析（各 CLI 的紀錄外掛）的維護：設定 → Agent → 各 CLI 的「对话解析」（見 checkup.rs、http.rs）。
impl Manager {
    fn verified(&self, id: &str) -> Option<Verified> {
        let text = self
            .store
            .setting(&format!("parser.{id}.verified"))
            .ok()??;
        serde_json::from_str(&text).ok()
    }

    /// 已核對的 CLI 版本：取外掛內建版本與設定頁核對版本中較新者。
    pub fn parser_checked(&self, id: &str, about: &crate::harness::About) -> String {
        match self.verified(id) {
            Some(verified)
                if releases::compare(&verified.version, about.checked) == Ordering::Greater =>
            {
                verified.version
            }
            _ => about.checked.to_string(),
        }
    }

    /// 清除解析快取的次數（存於設定表，並保留在記憶體中，因為每個逐字稿請求都會用到）。
    fn epoch(&self, id: &str) -> u32 {
        let mut epochs = self.epochs.lock().unwrap();
        if let Some(epoch) = epochs.get(id) {
            return *epoch;
        }
        let epoch = self
            .store
            .setting(&format!("parser.{id}.epoch"))
            .ok()
            .flatten()
            .and_then(|text| text.parse().ok())
            .unwrap_or(0);
        epochs.insert(id.to_string(), epoch);
        epoch
    }

    /// 逐字稿的解析版本號：合併事件格式（`transcript::PARSER`）、外掛版本與清除快取的次數；任一項改變時，頁面
    /// 捨棄已有的事件並重新讀取（只影響該 CLI 的會話）。
    pub fn parser_mark(&self, agent: &str) -> u32 {
        let version = self
            .native
            .harness(agent)
            .map_or(0, |harness| harness.about().version);
        crate::transcript::PARSER * 1_000_000
            + (version % 1_000) * 1_000
            + self.epoch(agent) % 1_000
    }

    fn parser_harness(&self, id: &str) -> Result<&dyn crate::harness::Harness> {
        match self.native.harness(id) {
            Some(harness) => Ok(harness),
            None => bail!("该 CLI 不支持对话解析"),
        }
    }

    /// 「对话解析」頁所需的資料：版本、已核對版本、支援的內容、更新記錄、紀錄位置與數量、最近一次體檢，
    /// 以及外掛原始碼在 Tap-Code 中的位置。
    pub fn parser_info(&self, id: &str) -> Result<Value> {
        let harness = self.parser_harness(id)?;
        let about = harness.about();
        let source = format!("server/src/harness/{id}");
        Ok(json!({
            "version": about.version,
            "checked": self.parser_checked(id, &about),
            "builtin": about.checked,
            "verified": self.verified(id),
            "abilities": crate::harness::ABILITIES
                .iter()
                .map(|key| json!({ "key": key, "has": about.abilities.contains(key) }))
                .collect::<Vec<_>>(),
            "changes": about
                .changes
                .iter()
                .map(|(version, text)| json!({ "version": version, "text": text }))
                .collect::<Vec<_>>(),
            "records": crate::checkup::records(harness),
            "census": self.censuses.lock().unwrap().get(id),
            "source": source,
        }))
    }

    /// 體檢本機的真實紀錄（由新到舊），結果保留給「对话解析」頁顯示。
    pub fn parser_check(&self, id: &str) -> Result<crate::checkup::Census> {
        let harness = self.parser_harness(id)?;
        let census = crate::checkup::census(harness, now());
        self.censuses
            .lock()
            .unwrap()
            .insert(id.to_string(), census.clone());
        bump_parsers();
        Ok(census)
    }

    /// 「核对当前版本」：重新體檢；已安裝版本寫入的紀錄中沒有未識別的種類時，將該版本記為已核對（版本卡不再
    /// 提醒）。尚無該版本的紀錄或存在未識別的種類時，傳回原因。
    pub fn parser_verify(&self, id: &str) -> Result<Value> {
        let harness = self.parser_harness(id)?;
        let about = harness.about();
        let agent = self.agent(id)?;
        if !agent.available {
            bail!("执行机器上未找到 {}", agent.name);
        }
        let Some(installed) = self.runner(&agent, None)?.version() else {
            bail!("无法读取已安装的 {} 版本", agent.name);
        };
        let checked = self.parser_checked(id, &about);
        if releases::compare(&installed, &checked) != Ordering::Greater {
            bail!("已核对至 {checked}，无需核对 {installed}");
        }
        let census = self.parser_check(id)?;
        if let Some(reason) = crate::checkup::verdict(&census, &installed) {
            bail!(reason);
        }
        let verified = Verified {
            version: installed,
            at: now(),
        };
        self.store.set_setting(
            &format!("parser.{id}.verified"),
            Some(&serde_json::to_string(&verified)?),
        )?;
        bump_parsers();
        self.parser_info(id)
    }

    /// 「清除解析缓存」：清除外掛自身的快取與回退掃描的存檔，清除次數加一（頁面隨之重新讀取事件）。
    /// 用量快取位於 AppState，由 http.rs 一併清除。傳回刪除的回退存檔數。
    pub fn parser_reset(&self, id: &str) -> Result<usize> {
        let harness = self.parser_harness(id)?;
        harness.forget();
        crate::transcript::clear_shared_cache();
        let paths: Vec<PathBuf> = harness
            .files()
            .into_iter()
            .map(|found| found.path)
            .collect();
        let index = crate::rewinds::forget(&paths);
        self.bump_epoch(id)?;
        bump_parsers();
        Ok(index)
    }

    /// 清除次數加一：頁面看到解析標記變了，就重新讀取對話事件。
    fn bump_epoch(&self, id: &str) -> Result<()> {
        let next = self.epoch(id).wrapping_add(1);
        self.store
            .set_setting(&format!("parser.{id}.epoch"), Some(&next.to_string()))?;
        self.epochs.lock().unwrap().insert(id.to_string(), next);
        Ok(())
    }

    /// 模型價格換了（同步、恢復成內置的）：已解析的事件帶著照舊價算的費用，清除各外掛自身的快取、
    /// 清除次數加一（頁面隨之重新讀取事件）。回退掃描的存檔不含費用，保留。用量快取由 http.rs 清除。
    pub fn prices_changed(&self) -> Result<()> {
        crate::transcript::clear_shared_cache();
        for harness in self.native.harnesses.all() {
            harness.forget();
            self.bump_epoch(harness.id())?;
        }
        Ok(())
    }

    /// 會話欄底部的提示與設定第一層的摘要：每個 CLI 的外掛版本、最近一次體檢的時間與其中未識別的種類
    /// （尚未體檢時沒有時間）。
    pub fn parser_summaries(&self) -> Vec<Value> {
        let censuses = self.censuses.lock().unwrap();
        self.native
            .harnesses
            .all()
            .map(|harness| {
                let id = harness.id();
                let census = censuses.get(id);
                let unknown: Vec<Value> = census
                    .map(|census| {
                        census
                            .kinds
                            .iter()
                            .filter(|kind| kind.state == crate::checkup::State::Unknown)
                            .map(|kind| {
                                json!({ "name": kind.name, "lines": kind.lines, "versions": kind.versions })
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                json!({
                    "agent": id,
                    "version": harness.about().version,
                    "at": census.map(|census| census.at),
                    "unknown": unknown,
                })
            })
            .collect()
    }

    /// 自動體檢（見 checkup::spawn_watch）：逐一體檢每個 CLI 的紀錄，結果與手動體檢相同，對話解析頁看得到。
    pub fn parser_census_all(&self) {
        let ids: Vec<&'static str> = self
            .native
            .harnesses
            .all()
            .map(|harness| harness.id())
            .collect();
        for id in ids {
            let _ = self.parser_check(id);
        }
    }
}

// 測試裡的 CLI、node、npm 都是 /bin/sh 腳本（Windows 沒有）。
#[cfg(test)]
#[cfg(unix)]
mod tests {
    use super::*;
    use crate::{sessions::Native, storage::Store};
    use std::{os::unix::fs::PermissionsExt, sync::Arc};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    /// 假的供應者：收一個請求，記下請求的內容，回模型清單。
    async fn provider(body: &'static str) -> (String, tokio::task::JoinHandle<String>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let served = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = vec![0u8; 8192];
            let read = socket.read(&mut request).await.unwrap();
            let reply = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(reply.as_bytes()).await.unwrap();
            String::from_utf8_lossy(&request[..read]).into_owned()
        });
        (format!("http://{address}"), served)
    }

    /// 一個假的程序（sh 腳本）。
    fn script(dir: &std::path::Path, name: &str, body: &str) {
        std::fs::create_dir_all(dir).unwrap();
        let path = dir.join(name);
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    /// 只看得到 `bin` 的 Manager（家目錄是空的，搜尋清單裡沒有別的 CLI）。
    fn bare(root: &std::path::Path, bin: &std::path::Path) -> Manager {
        let store = Arc::new(Store::open(&root.join("data")).unwrap());
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        let path = std::env::join_paths([
            bin,
            std::path::Path::new("/usr/bin"),
            std::path::Path::new("/bin"),
        ])
        .unwrap();
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home), Some(path))
            .with_tools(root.join("tools"));
        Manager::new(root.join("replay"), store, Arc::new(native))
    }

    #[test]
    fn a_missing_cli_is_installed_with_npm_once_its_tools_are_there() {
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("bin");
        let global = root.path().join("global");
        std::fs::create_dir_all(global.join("lib/node_modules")).unwrap();
        script(&bin, "node", "echo v20.11.0");
        // 假的 npm：問全域目錄時回 global，安裝時把 codex 放進全域目錄（或 --prefix 給的）的 bin。
        script(
            &bin,
            "npm",
            &format!(
                "if [ \"$1\" = prefix ]; then echo {global}; exit 0; fi\n\
                 dest={global}; [ \"$3\" = --prefix ] && dest=\"$4\"\n\
                 mkdir -p \"$dest/bin\"\n\
                 printf '#!/bin/sh\\necho codex-cli 0.167.0\\n' > \"$dest/bin/codex\"\n\
                 chmod 755 \"$dest/bin/codex\"\necho added 1 package",
                global = global.display()
            ),
        );
        // 裝好的 codex 在全域目錄的 bin：搜尋清單要看得到它（實際上 nvm、Homebrew 的 bin 本來就在）。
        let bin_path = std::env::join_paths([
            bin.clone(),
            global.join("bin"),
            std::path::PathBuf::from("/usr/bin"),
            std::path::PathBuf::from("/bin"),
        ])
        .unwrap();
        let store = Arc::new(Store::open(&root.path().join("data")).unwrap());
        let home = root.path().join("home");
        std::fs::create_dir_all(&home).unwrap();
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home), Some(bin_path))
            .with_tools(root.path().join("tools"));
        let manager = Manager::new(root.path().join("replay"), store, Arc::new(native));
        assert!(!manager.agent("codex").unwrap().available);

        let plan = manager.install_plan("codex", &HashMap::new()).unwrap();
        assert_eq!(plan["methods"][0]["method"], "npm");
        assert_eq!(plan["methods"][0]["ready"], true);
        assert_eq!(
            plan["methods"][0]["command"],
            "npm install -g @openai/codex"
        );
        assert_eq!(plan["node"]["version"], "20.11.0");
        assert_eq!(plan["node"]["managed"], false);
        // npm 上要求的 Node.js 比裝著的新：不能裝，寫清楚差在哪裡。
        let newer = HashMap::from([("@openai/codex".to_string(), 22)]);
        let plan = manager.install_plan("codex", &newer).unwrap();
        assert_eq!(plan["methods"][0]["ready"], false);
        assert_eq!(plan["methods"][0]["requirements"][0]["need"], 22);
        let error = manager
            .start_install("codex", Method::Npm, &newer)
            .unwrap_err();
        assert_eq!(
            error.to_string(),
            "Node.js 版本过旧：需要 22 或更新的版本，当前为 20.11.0"
        );
        // Codex 只能用 npm 裝。
        assert!(manager
            .start_install("codex", Method::Script, &HashMap::new())
            .is_err());

        manager
            .start_install("codex", Method::Npm, &HashMap::new())
            .unwrap();
        let mut job = Value::Null;
        for _ in 0..100 {
            job = manager.install_plan("codex", &HashMap::new()).unwrap()["job"].clone();
            if job["running"] == false {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        assert_eq!(job["ok"], true, "{job}");
        assert_eq!(job["install"], true);
        assert_eq!(job["after"], "0.167.0");
        assert!(manager.agent("codex").unwrap().available);
        // 已經裝好了：不再裝一次。
        assert!(manager
            .start_install("codex", Method::Npm, &HashMap::new())
            .is_err());
    }

    #[test]
    fn claude_code_offers_its_installer_and_npm() {
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("bin");
        script(&bin, "curl", "exit 0");
        let manager = bare(root.path(), &bin);
        let plan = manager.install_plan("claude", &HashMap::new()).unwrap();
        let methods = plan["methods"].as_array().unwrap();
        assert_eq!(methods.len(), 2);
        assert_eq!(methods[0]["method"], "script");
        assert_eq!(
            methods[0]["command"],
            "curl -fsSL https://claude.ai/install.sh | bash"
        );
        // curl 是假的、bash 在 /bin：安裝程式能用；這台的 /usr/bin 裡沒有 Node.js 時 npm 不能用。
        assert_eq!(methods[0]["ready"], true);
        assert_eq!(methods[1]["method"], "npm");
        assert_eq!(methods[1]["requirements"][0]["need"], 22);
    }

    #[test]
    fn detection_lists_every_known_cli_with_its_versions() {
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("bin");
        script(&bin, "codex", "echo codex-cli 0.167.0");
        script(&bin, "gemini", "echo 0.21.0");
        let manager = bare(root.path(), &bin);
        let list = manager.detect_agents().unwrap();
        let entry = |id: &str| list.iter().find(|entry| entry["id"] == id).unwrap().clone();
        let codex = entry("codex");
        assert_eq!(codex["builtin"], true);
        assert_eq!(codex["found"][0]["version"], "0.167.0");
        assert_eq!(codex["using"], codex["found"][0]["path"]);
        let claude = entry("claude");
        assert_eq!(claude["installable"], true);
        assert_eq!(claude["using"], Value::Null);
        let gemini = entry("gemini");
        assert_eq!(gemini["builtin"], false);
        assert_eq!(gemini["added"], false);
        assert_eq!(gemini["found"][0]["version"], "0.21.0");
        assert!(gemini["install"]
            .as_str()
            .unwrap()
            .contains("npm install -g"));
        assert_eq!(entry("opencode")["found"], json!([]));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_profile_test_lists_models_without_sending_a_prompt() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let home = directory.path().join("home");
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home.clone()), Some(std::ffi::OsString::new()));
        let manager = Arc::new(Manager::new(
            directory.path().join("replay"),
            Arc::clone(&store),
            Arc::new(native),
        ));
        // 假的 Claude Code：被叫去回話就記下來（測試不該走到這裡）。
        let called = directory.path().join("called");
        let program = directory.path().join("bin/claude");
        std::fs::create_dir_all(program.parent().unwrap()).unwrap();
        std::fs::write(
            &program,
            format!(
                "#!/bin/sh\necho \"$@\" >> '{}'\necho '2.1.310 (Claude Code)'\n",
                called.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        manager
            .set_executable("claude", Some(&program.to_string_lossy()))
            .unwrap();

        let (base, served) = provider(
            r#"{"data":[{"type":"model","id":"claude-opus-5-5"},{"type":"model","id":"claude-haiku-5-5"}]}"#,
        )
        .await;
        let profile = agents::Profile {
            name: "中转".into(),
            env: vec![
                agents::EnvVar {
                    name: "ANTHROPIC_BASE_URL".into(),
                    value: base.clone(),
                },
                agents::EnvVar {
                    name: "ANTHROPIC_AUTH_TOKEN".into(),
                    value: "relay-token".into(),
                },
            ],
            model: Some("claude-sonnet-5-5".into()),
            ..agents::Profile::default()
        };
        let tested = {
            let manager = Arc::clone(&manager);
            tokio::task::spawn_blocking(move || manager.test_draft("claude", profile))
                .await
                .unwrap()
                .unwrap()
        };
        let request = served.await.unwrap();
        assert!(tested.ok, "{tested:?}");
        assert_eq!(tested.models, ["claude-opus-5-5", "claude-haiku-5-5"]);
        assert_eq!(
            tested.endpoint.as_deref(),
            Some(probe::host(&base).as_str())
        );
        // 配置要用的模型不在清單裡：提醒，不算失敗。
        assert_eq!(
            tested.warning.as_deref(),
            Some("列表中没有要使用的模型 claude-sonnet-5-5，请确认名称")
        );
        // 只問模型清單（GET，帶著令牌），沒有送任何內容；CLI 也沒有被叫去回話。
        assert!(
            request.starts_with("GET /v1/models?limit=1000 HTTP/1.1"),
            "{request}"
        );
        assert!(request
            .to_ascii_lowercase()
            .contains("authorization: bearer relay-token"));
        assert!(!std::fs::read_to_string(&called)
            .unwrap_or_default()
            .contains("-p"));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn official_endpoints_skip_direct_backend_http_probes() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let home = directory.path().join("home");
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home.clone()), Some(std::ffi::OsString::new()));
        let manager = Arc::new(Manager::new(
            directory.path().join("replay"),
            Arc::clone(&store),
            Arc::new(native),
        ));

        let seen_proxy = directory.path().join("seen-proxy");
        let fake_claude = directory.path().join("bin/claude");
        std::fs::create_dir_all(fake_claude.parent().unwrap()).unwrap();
        std::fs::write(
            &fake_claude,
            format!(
                "#!/bin/sh\n\
                 if [ \"$1 $2\" = \"auth status\" ]; then\n\
                   echo '{{\"loggedIn\":true,\"authMethod\":\"claude.ai\",\"subscriptionType\":\"max\"}}'\n\
                   exit 0\n\
                 fi\n\
                 if [ \"$1\" = \"-p\" ]; then\n\
                   printf '%s' \"$HTTPS_PROXY\" > '{}'\n\
                   read _line\n\
                   echo '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"tap-code-models\",\"response\":{{\"models\":[{{\"value\":\"opus\",\"displayName\":\"Opus\"}}]}}}}}}'\n\
                   cat >/dev/null\n\
                   exit 0\n\
                 fi\n\
                 echo '2.1.310 (Claude Code)'\n",
                seen_proxy.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&fake_claude, std::fs::Permissions::from_mode(0o755)).unwrap();
        manager
            .set_executable("claude", Some(&fake_claude.to_string_lossy()))
            .unwrap();

        let fake_codex = directory.path().join("bin/codex");
        std::fs::write(&fake_codex, "#!/bin/sh\necho 'codex-cli 0.170.0'\n").unwrap();
        std::fs::set_permissions(&fake_codex, std::fs::Permissions::from_mode(0o755)).unwrap();
        manager
            .set_executable("codex", Some(&fake_codex.to_string_lossy()))
            .unwrap();

        // 1. Claude 官方 API 金鑰：不發起 reqwest 直連，直接略過並給風控提醒。
        let api_profile = agents::Profile {
            name: "官方金鑰".into(),
            env: vec![
                agents::EnvVar {
                    name: "ANTHROPIC_API_KEY".into(),
                    value: "sk-ant-test".into(),
                },
                agents::EnvVar {
                    name: "HTTPS_PROXY".into(),
                    value: "http://127.0.0.1:9".into(),
                },
            ],
            ..agents::Profile::default()
        };
        let tested = {
            let manager = Arc::clone(&manager);
            tokio::task::spawn_blocking(move || manager.test_draft("claude", api_profile))
                .await
                .unwrap()
                .unwrap()
        };
        assert!(tested.ok, "{tested:?}");
        assert_eq!(tested.text, "已跳过官方直连探测");
        assert_eq!(tested.endpoint.as_deref(), Some("api.anthropic.com"));
        assert!(tested
            .warning
            .as_deref()
            .unwrap_or_default()
            .contains("风控"));

        // 2. Claude 帳號登入：不呼叫 probe::reach，也不啟動無頭 `claude -p`，模型來自本地與內建清單。
        let account_profile = agents::Profile {
            name: "官方帳號".into(),
            env: vec![agents::EnvVar {
                name: "HTTPS_PROXY".into(),
                value: "http://127.0.0.1:17890".into(),
            }],
            ..agents::Profile::default()
        };
        let tested = {
            let manager = Arc::clone(&manager);
            tokio::task::spawn_blocking(move || manager.test_draft("claude", account_profile))
                .await
                .unwrap()
                .unwrap()
        };
        assert!(tested.ok, "{tested:?}");
        assert_eq!(tested.endpoint.as_deref(), Some("api.anthropic.com"));
        assert!(
            tested.models.iter().any(|m| m == "Opus"),
            "{:?}",
            tested.models
        );
        assert_eq!(
            tested.warning.as_deref(),
            Some("为降低风控，后端不直接探测官方接口")
        );
        assert!(
            !seen_proxy.exists(),
            "測試官方配置時不得啟動無頭 claude -p 子程序"
        );

        // 3. Codex 官方 API 金鑰：同樣略過後端直連探測。
        let codex_profile = agents::Profile {
            name: "官方 Codex".into(),
            env: vec![
                agents::EnvVar {
                    name: "OPENAI_API_KEY".into(),
                    value: "sk-openai-test".into(),
                },
                agents::EnvVar {
                    name: "HTTPS_PROXY".into(),
                    value: "http://127.0.0.1:9".into(),
                },
            ],
            ..agents::Profile::default()
        };
        let tested = {
            let manager = Arc::clone(&manager);
            tokio::task::spawn_blocking(move || manager.test_draft("codex", codex_profile))
                .await
                .unwrap()
                .unwrap()
        };
        assert!(tested.ok, "{tested:?}");
        assert_eq!(tested.text, "已跳过官方直连探测");
        assert_eq!(tested.endpoint.as_deref(), Some("api.openai.com"));
        assert!(tested
            .warning
            .as_deref()
            .unwrap_or_default()
            .contains("风控"));
    }

    #[test]
    fn agy_probes_and_manual_update_carry_disable_auto_update_and_respect_profile_override() {
        if std::env::var_os(agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some() {
            agents::rerun_exact_test_with_env(
                "sessions::checks::tests::agy_probes_and_manual_update_carry_disable_auto_update_and_respect_profile_override",
                &[],
                &[agents::AGY_DISABLE_AUTO_UPDATE_ENV],
            );
            return;
        }
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("bin");
        let ver_file = root.path().join("agy-ver.txt");
        let calls_file = root.path().join("agy-calls.txt");
        std::fs::write(&ver_file, "agy 1.5.25\n").unwrap();

        script(
            &bin,
            "agy",
            &format!(
                "printf '%s|%s\\n' \"$1\" \"$AGY_CLI_DISABLE_AUTO_UPDATE\" >> '{calls}'\n\
                 if [ \"$1\" = \"--version\" ]; then\n\
                   cat '{ver}'\n\
                   exit 0\n\
                 fi\n\
                 if [ \"$1\" = \"update\" ]; then\n\
                   printf 'agy 1.5.26\\n' > '{ver}'\n\
                   echo 'updated to 1.5.26'\n\
                   exit 0\n\
                 fi\n\
                 exit 0",
                calls = calls_file.display(),
                ver = ver_file.display()
            ),
        );
        let fake_agy = bin.join("agy");
        let start = std::time::Instant::now();
        while let Err(err) = std::process::Command::new(&fake_agy)
            .arg("--help")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            if err.kind() != std::io::ErrorKind::ExecutableFileBusy
                || start.elapsed() > std::time::Duration::from_secs(10)
            {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let _ = std::fs::remove_file(&calls_file);

        let manager = bare(root.path(), &bin);
        let agy_agent = manager.agent("agy").unwrap();
        assert!(agy_agent.available);

        // 手動更新命令照常產生：<agy> update。
        let (update_prog, update_args) = manager.update_command(&agy_agent).unwrap();
        assert_eq!(update_prog, fake_agy);
        assert_eq!(update_args, vec!["update".to_string()]);

        // 被動狀態探測（--version）預設帶上 AGY_CLI_DISABLE_AUTO_UPDATE=true。
        let status = manager.agent_status("agy").unwrap();
        assert_eq!(status["version"], "1.5.25");
        let calls = std::fs::read_to_string(&calls_file).unwrap();
        assert!(
            calls.lines().any(|line| line == "--version|true"),
            "{calls}"
        );

        // 使用者在預設配置明確設定 AGY_CLI_DISABLE_AUTO_UPDATE=false 時，探測尊重原值不覆蓋。
        manager
            .update_profile(
                "agy",
                agents::Profile {
                    id: agents::DEFAULT_PROFILE.into(),
                    name: "默认".into(),
                    env: vec![agents::EnvVar {
                        name: agents::AGY_DISABLE_AUTO_UPDATE_ENV.into(),
                        value: "false".into(),
                    }],
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let status_override = manager.agent_status("agy").unwrap();
        assert_eq!(status_override["version"], "1.5.25");
        let calls = std::fs::read_to_string(&calls_file).unwrap();
        assert!(
            calls.lines().any(|line| line == "--version|false"),
            "配置顯式設定後應保留原值：{calls}"
        );

        // 點擊「更新」按鈕執行手動更新（start_update）：照常執行 agy update 並完成升級。
        manager.start_update("agy").unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut update_job = Value::Null;
        while std::time::Instant::now() < deadline {
            update_job = manager.agent_status("agy").unwrap()["update"].clone();
            if update_job["running"] == false {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert_eq!(update_job["running"], false, "{update_job}");
        assert_eq!(update_job["ok"], true, "{update_job}");
        assert_eq!(update_job["before"], "1.5.25");
        assert_eq!(update_job["after"], "1.5.26");
        let calls = std::fs::read_to_string(&calls_file).unwrap();
        assert!(calls.lines().any(|line| line == "update|true"), "{calls}");
    }
}
