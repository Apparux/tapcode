//! GitHub 的 PR 與 CI：用伺服器上的 gh（你在終端裡 gh auth login 登入的帳號）。目前分支的 PR 與
//! 它的檢查（CI）結果；沒有 PR 時（例如在預設分支上）看最新提交的 GitHub Actions。在功能分支上可以
//! 建立 PR：還沒推送的先推送，再交給 gh pr create。gh 沒裝、沒登入、遠端不在 GitHub 時傳回
//! available: false 與原因，Git 面板其他部分照常。

use super::cmd::{GitError, Kind, Repo};
use super::write::{self, Done, PushRequest};
use super::Status;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// 一次 gh 最多等多久（要連 GitHub）。
const GH_TIMEOUT: Duration = Duration::from_secs(20);
/// 上游追蹤分支 reflog 最後更新距今多久內視為「剛推送」（5 分鐘）。
const RECENT_PUSH_WINDOW_SECS: i64 = 5 * 60;
const RUN_JSON_FIELDS: &str =
    "name,workflowName,status,conclusion,url,createdAt,startedAt,updatedAt";

#[derive(Serialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct PullInfo {
    pub available: bool,
    /// 用不了的原因（gh 沒裝、沒登入、遠端不在 GitHub）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// 預設分支（建 PR 時合進哪裡）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr: Option<Pull>,
    /// 沒有 PR 時：最新提交（本機 HEAD 沒有紀錄時改看上游分支最新提交）的 GitHub Actions。
    pub checks: Vec<Check>,
    /// `checks` 對應的提交（完整 hash）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    /// `checks` 對應的提交來源：`"head"`（本機 HEAD）或 `"upstream"`（上游最新提交）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commit_source: Option<&'static str>,
    /// 上游分支名稱（例如 `origin/main`）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstream: Option<String>,
    /// 本機領先上游幾個提交。
    pub ahead: u32,
    /// 本機落後上游幾個提交。
    pub behind: u32,
    /// 本機 HEAD 已與上游同步但尚無 Actions 紀錄（例如剛推送後 GitHub 尚未建立 run），前端應短時間重試。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub waiting_for_runs: bool,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Pull {
    pub number: u64,
    pub title: String,
    pub url: String,
    /// open / closed / merged
    pub state: String,
    pub draft: bool,
    /// approved / changes_requested / review_required；沒有要求審查時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review: Option<String>,
    pub checks: Vec<Check>,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Check {
    pub name: String,
    /// pass / fail / pending / skip（排隊中的工作仍回 pending，另以 `queued: true` 區分以相容舊版用戶端）。
    pub state: &'static str,
    /// 是否仍在排隊等待執行（`queued`、`waiting`、`requested`、`expected`）。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub queued: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// 排隊建立時間（UTC ISO 字串）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
    /// 實際開始執行時間（UTC ISO 字串）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<String>,
    /// 最後更新或結束時間（UTC ISO 字串）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

/// 執行 gh：不問任何問題、不分頁、不上色；傳回成功與否、標準輸出、標準錯誤。沒裝 gh 是 None。
async fn gh(dir: &Path, args: &[&str]) -> Option<(bool, String, String)> {
    let child = tokio::process::Command::new("gh")
        .args(args)
        .current_dir(dir)
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .env("GH_SPINNER_DISABLED", "1")
        .env("GH_PAGER", "cat")
        .env("NO_COLOR", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .output();
    let output = match tokio::time::timeout(GH_TIMEOUT, child).await {
        Ok(Ok(output)) => output,
        Ok(Err(error)) if error.kind() == std::io::ErrorKind::NotFound => return None,
        Ok(Err(error)) => return Some((false, String::new(), error.to_string())),
        Err(_) => return Some((false, String::new(), "连接 GitHub 超时".into())),
    };
    Some((
        output.status.success(),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).trim().to_string(),
    ))
}

/// 檢查的狀態：GitHub 的大寫（PR 的 statusCheckRollup）與小寫（gh run list）都認得。
/// 回傳 `(state, queued)`：排隊中的工作仍回 `"pending"` 以相容舊版用戶端，另設 `queued = true` 供新版區分顯示。
fn state_of(status: Option<&str>, conclusion: Option<&str>) -> (&'static str, bool) {
    let status = status.unwrap_or_default().to_ascii_lowercase();
    let conclusion = conclusion.unwrap_or_default().to_ascii_lowercase();
    // 外部的狀態（StatusContext）只有一個 state；排隊中的工作維持 pending 並額外標記 queued。
    match status.as_str() {
        "success" => return ("pass", false),
        "failure" | "error" => return ("fail", false),
        "queued" | "waiting" | "requested" | "expected" => return ("pending", true),
        "pending" => return ("pending", false),
        _ => {}
    }
    if !status.is_empty() && status != "completed" {
        return ("pending", false);
    }
    let state = match conclusion.as_str() {
        "success" => "pass",
        "neutral" | "skipped" => "skip",
        "" => "pending",
        _ => "fail",
    };
    (state, false)
}

fn non_empty_str(value: &Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string)
}

/// 名稱：「工作流程 / 工作」，兩個一樣或沒有工作流程時只寫一個。
fn check_name(workflow: &str, name: &str) -> String {
    if workflow.is_empty() || workflow == name {
        name.to_string()
    } else if name.is_empty() {
        workflow.to_string()
    } else {
        format!("{workflow} / {name}")
    }
}

/// `gh pr view --json number,title,url,state,isDraft,reviewDecision,statusCheckRollup` 的結果。
pub fn parse_pull(value: &Value) -> Option<Pull> {
    let text = |key: &str| value[key].as_str().unwrap_or_default().to_string();
    let checks = value["statusCheckRollup"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .map(|item| {
                    let context = item["__typename"].as_str() == Some("StatusContext");
                    let (state, queued) = if context {
                        state_of(item["state"].as_str(), None)
                    } else {
                        state_of(item["status"].as_str(), item["conclusion"].as_str())
                    };
                    Check {
                        name: if context {
                            item["context"].as_str().unwrap_or_default().to_string()
                        } else {
                            check_name(
                                item["workflowName"].as_str().unwrap_or_default(),
                                item["name"].as_str().unwrap_or_default(),
                            )
                        },
                        state,
                        queued,
                        url: item["detailsUrl"]
                            .as_str()
                            .or_else(|| item["targetUrl"].as_str())
                            .filter(|url| !url.is_empty())
                            .map(str::to_string),
                        created_at: if context {
                            non_empty_str(&item["startedAt"])
                                .or_else(|| non_empty_str(&item["createdAt"]))
                        } else {
                            non_empty_str(&item["createdAt"])
                        },
                        started_at: if context {
                            None
                        } else {
                            non_empty_str(&item["startedAt"])
                        },
                        updated_at: if context {
                            None
                        } else {
                            non_empty_str(&item["completedAt"])
                                .or_else(|| non_empty_str(&item["updatedAt"]))
                        },
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    Some(Pull {
        number: value["number"].as_u64()?,
        title: text("title"),
        url: text("url"),
        state: text("state").to_ascii_lowercase(),
        draft: value["isDraft"].as_bool().unwrap_or(false),
        review: value["reviewDecision"]
            .as_str()
            .filter(|review| !review.is_empty())
            .map(str::to_ascii_lowercase),
        checks,
    })
}

/// `gh run list --json name,workflowName,status,conclusion,url,createdAt,startedAt,updatedAt` 的結果。
pub fn parse_runs(value: &Value) -> Vec<Check> {
    value
        .as_array()
        .map(|runs| {
            runs.iter()
                .map(|run| {
                    let (state, queued) =
                        state_of(run["status"].as_str(), run["conclusion"].as_str());
                    Check {
                        name: check_name(
                            run["workflowName"].as_str().unwrap_or_default(),
                            run["name"].as_str().unwrap_or_default(),
                        ),
                        state,
                        queued,
                        url: non_empty_str(&run["url"]),
                        created_at: non_empty_str(&run["createdAt"]),
                        started_at: non_empty_str(&run["startedAt"]),
                        updated_at: non_empty_str(&run["updatedAt"]),
                    }
                })
                .collect()
        })
        .unwrap_or_default()
}

/// 預設分支的名稱（不帶 origin/）。
async fn base_name(dir: &Path) -> Option<String> {
    let base = super::base_branch(dir).await?;
    Some(base.strip_prefix("origin/").unwrap_or(&base).to_string())
}

/// 遠端在不在 GitHub。
async fn on_github(dir: &Path) -> bool {
    super::cmd::text(
        dir,
        ["remote", "get-url", "origin"],
        super::cmd::Opts::read(),
    )
    .await
    .is_ok_and(|url| url.contains("github.com"))
}

/// 執行 gh（owned 參數版本，方便測試替換為假實作）。
async fn gh_owned(dir: PathBuf, args: Vec<String>) -> Option<(bool, String, String)> {
    let refs: Vec<&str> = args.iter().map(String::as_str).collect();
    gh(&dir, &refs).await
}

/// 用得了 gh 嗎：不行時是原因。
async fn usable(dir: &Path) -> Result<(), String> {
    usable_with(dir, gh_owned).await
}

async fn usable_with<F, Fut>(dir: &Path, run_gh: F) -> Result<(), String>
where
    F: Fn(PathBuf, Vec<String>) -> Fut,
    Fut: Future<Output = Option<(bool, String, String)>>,
{
    if !on_github(dir).await {
        return Err("远程仓库不在 GitHub".into());
    }
    match run_gh(
        dir.to_path_buf(),
        vec!["auth".to_string(), "token".to_string()],
    )
    .await
    {
        None => Err("服务器上没有 gh（GitHub CLI）".into()),
        Some((false, _, _)) => Err("服务器上的 gh 尚未登录：请在终端中执行 gh auth login".into()),
        Some(_) => Ok(()),
    }
}

/// HEAD 內是否有 GitHub Actions 工作流程檔（`.github/workflows/` 下的 `.yml` 或 `.yaml`）。
async fn has_workflows_in_head(dir: &Path) -> bool {
    super::cmd::text(
        dir,
        ["ls-tree", "--name-only", "HEAD", "--", ".github/workflows/"],
        super::cmd::Opts::read(),
    )
    .await
    .is_ok_and(|out| {
        out.lines().any(|line| {
            let lower = line.trim().to_ascii_lowercase();
            lower.ends_with(".yml") || lower.ends_with(".yaml")
        })
    })
}

/// 從 `git log -g -1 --date=unix --format=%gd <upstream>` 的輸出（如 `origin/main@{1796312785}`）
/// 解析 reflog 條目的 Unix 秒數。
fn parse_reflog_unix(output: &str) -> Option<i64> {
    let line = output.lines().next()?.trim();
    let start = line.rfind("@{")? + 2;
    let end = line[start..].find('}')? + start;
    line[start..end].parse::<i64>().ok()
}

/// 上游追蹤分支的 reflog 最後一筆是否在近期（5 分鐘內）更新過：相較於 HEAD 提交時間，reflog 時間能反映
/// 實際 `git push` 或同步遠端指標的時刻（舊提交剛推送也會命中，很久前已同步的倉庫則不會誤判）。
async fn upstream_recently_updated(dir: &Path, upstream: &str) -> bool {
    let Ok(out) = super::cmd::text(
        dir,
        ["log", "-g", "-1", "--date=unix", "--format=%gd", upstream],
        super::cmd::Opts::read(),
    )
    .await
    else {
        return false;
    };
    let Some(updated_at) = parse_reflog_unix(&out) else {
        return false;
    };
    let Ok(now) = SystemTime::now().duration_since(UNIX_EPOCH) else {
        return false;
    };
    let age = now.as_secs() as i64 - updated_at;
    (-60..=RECENT_PUSH_WINDOW_SECS).contains(&age)
}

/// 取得上游分支名稱、上游最新提交 SHA 與本機相對於上游的領先／落後提交數。
async fn resolve_upstream(
    dir: &Path,
    status: &Status,
    base: Option<&str>,
) -> Option<(String, String, u32, u32)> {
    let rev_parse = |reference: String| async move {
        super::cmd::text(
            dir,
            ["rev-parse", "--verify", &reference],
            super::cmd::Opts::read(),
        )
        .await
        .ok()
        .map(|sha| sha.trim().to_string())
        .filter(|sha| !sha.is_empty())
    };
    let (name, sha, use_status_counts) = if let Some(upstream) = status.upstream.as_deref() {
        let sha = rev_parse(upstream.to_string()).await?;
        (upstream.to_string(), sha, true)
    } else {
        // 未設定追蹤上游時，嘗試同名遠端分支（例如 origin/main 或 origin/<branch>）。
        let candidate = status
            .branch
            .as_deref()
            .or(base)
            .map(|branch| format!("origin/{branch}"))?;
        let sha = rev_parse(candidate.clone()).await?;
        (candidate, sha, false)
    };
    let (ahead, behind) = if use_status_counts {
        (status.ahead, status.behind)
    } else if status.head.is_some() {
        let range = format!("HEAD...{name}");
        match super::cmd::text(
            dir,
            ["rev-list", "--left-right", "--count", &range],
            super::cmd::Opts::read(),
        )
        .await
        {
            Ok(out) => {
                let mut parts = out.split_whitespace();
                let ahead = parts.next().and_then(|n| n.parse().ok()).unwrap_or(0);
                let behind = parts.next().and_then(|n| n.parse().ok()).unwrap_or(0);
                (ahead, behind)
            }
            Err(_) => (0, 0),
        }
    } else {
        (0, 0)
    };
    Some((name, sha, ahead, behind))
}

pub async fn info(repo: &Repo, status: &Status) -> PullInfo {
    info_with(repo, status, gh_owned).await
}

async fn info_with<F, Fut>(repo: &Repo, status: &Status, run_gh: F) -> PullInfo
where
    F: Fn(PathBuf, Vec<String>) -> Fut,
    Fut: Future<Output = Option<(bool, String, String)>>,
{
    let mut info = PullInfo {
        branch: status.branch.clone(),
        upstream: status.upstream.clone(),
        ahead: status.ahead,
        behind: status.behind,
        ..PullInfo::default()
    };
    if let Err(reason) = usable_with(&repo.dir, &run_gh).await {
        info.reason = Some(reason);
        return info;
    }
    info.available = true;
    info.base = base_name(&repo.dir).await;
    let upstream = resolve_upstream(&repo.dir, status, info.base.as_deref()).await;
    let upstream_sha = if let Some((name, sha, ahead, behind)) = upstream {
        info.upstream = Some(name);
        info.ahead = ahead;
        info.behind = behind;
        Some(sha)
    } else {
        None
    };
    let feature = status
        .branch
        .as_deref()
        .is_some_and(|branch| Some(branch) != info.base.as_deref());
    if feature {
        if let Some((true, stdout, _)) = run_gh(
            repo.dir.clone(),
            [
                "pr",
                "view",
                "--json",
                "number,title,url,state,isDraft,reviewDecision,statusCheckRollup",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        )
        .await
        {
            info.pr = serde_json::from_str::<Value>(&stdout)
                .ok()
                .and_then(|value| parse_pull(&value));
        }
    }
    if info.pr.is_none() {
        let fetch_runs = |commit: &str| {
            let run_gh = &run_gh;
            let dir = repo.dir.clone();
            let args: Vec<String> = [
                "run",
                "list",
                "--commit",
                commit,
                "--limit",
                "20",
                "--json",
                RUN_JSON_FIELDS,
            ]
            .into_iter()
            .map(String::from)
            .collect();
            async move {
                match run_gh(dir, args).await {
                    Some((true, stdout, _)) => serde_json::from_str::<Value>(&stdout)
                        .map(|value| parse_runs(&value))
                        .unwrap_or_default(),
                    _ => Vec::new(),
                }
            }
        };
        if let Some(head) = status.head.as_deref() {
            if info.ahead > 0 {
                if let Some(up_sha) = upstream_sha {
                    // 本機領先上游時，HEAD 尚未推送不會有遠端紀錄，直接查上游省去一次多餘查詢。
                    info.checks = fetch_runs(&up_sha).await;
                    info.commit = Some(up_sha);
                    info.commit_source = Some("upstream");
                } else {
                    info.checks = fetch_runs(head).await;
                    info.commit = Some(head.to_string());
                    info.commit_source = Some("head");
                }
            } else {
                let runs = fetch_runs(head).await;
                if !runs.is_empty() {
                    info.checks = runs;
                    info.commit = Some(head.to_string());
                    info.commit_source = Some("head");
                } else if let Some(up_sha) = upstream_sha.as_deref().filter(|sha| *sha != head) {
                    // 本機未領先但落後上游且本機 HEAD 尚無紀錄時，改讀上游分支最新提交。
                    info.checks = fetch_runs(up_sha).await;
                    info.commit = Some(up_sha.to_string());
                    info.commit_source = Some("upstream");
                } else {
                    info.commit = Some(head.to_string());
                    info.commit_source = Some("head");
                    // 僅在 HEAD 含工作流程檔且上游剛同步（5 分鐘內）時標明等待建立，避免無 Actions 或久未推送的倉庫誤顯示等待。
                    if upstream_sha.as_deref() == Some(head) {
                        if let Some(upstream_name) = info.upstream.as_deref() {
                            if has_workflows_in_head(&repo.dir).await
                                && upstream_recently_updated(&repo.dir, upstream_name).await
                            {
                                info.waiting_for_runs = true;
                            }
                        }
                    }
                }
            }
        } else if let Some(up_sha) = upstream_sha {
            info.checks = fetch_runs(&up_sha).await;
            info.commit = Some(up_sha);
            info.commit_source = Some("upstream");
        }
    }
    info
}

#[derive(Deserialize, Debug)]
pub struct CreateRequest {
    pub title: String,
    #[serde(default)]
    pub body: String,
    /// 先建成草稿。
    #[serde(default)]
    pub draft: bool,
}

/// 在功能分支上建立 PR：合進預設分支；還沒推送（沒有上游、或有沒推的提交）先推送。
pub async fn create(
    repo: &Repo,
    status: &Status,
    request: &CreateRequest,
) -> Result<Done, GitError> {
    let title = request.title.trim();
    if title.is_empty() {
        return Err(GitError::invalid("PR 要有标题"));
    }
    usable(&repo.dir).await.map_err(GitError::invalid)?;
    let Some(branch) = status.branch.clone() else {
        return Err(GitError::invalid("游离 HEAD 不能建 PR：先新建一个分支"));
    };
    let Some(base) = base_name(&repo.dir).await else {
        return Err(GitError::invalid("找不到默认分支，不知道要合进哪里"));
    };
    if branch == base {
        return Err(GitError::invalid(format!(
            "现在在默认分支 {base} 上：新建一个分支、提交之后再建 PR"
        )));
    }
    if status.upstream.is_none() || status.ahead > 0 {
        write::push(
            repo,
            &PushRequest {
                branch: None,
                force: false,
                remote: None,
            },
        )
        .await?;
    }
    let mut args = vec![
        "pr",
        "create",
        "--title",
        title,
        "--body",
        &request.body,
        "--base",
        &base,
        "--head",
        &branch,
    ];
    if request.draft {
        args.push("--draft");
    }
    match gh(&repo.dir, &args).await {
        Some((true, stdout, _)) => {
            let url = stdout.lines().last().unwrap_or_default().trim().to_string();
            Ok(Done {
                message: format!("已建立 PR：{url}"),
                ..Done::default()
            })
        }
        Some((false, _, stderr)) => Err(GitError::new(
            Kind::Other,
            format!(
                "gh 没能建立 PR：{}",
                stderr.lines().last().unwrap_or("未知错误")
            ),
        )),
        None => Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
    }
}

/// 進行中 CI 的後端集中重查間隔（多端共享單一排程）。
const PR_ACTIVE_EVERY: Duration = Duration::from_secs(30);
/// 剛推送後等待 GitHub Actions 建立的重查間隔與上限次數（最長約 2 分鐘）。
const PR_WAITING_EVERY: Duration = Duration::from_secs(15);
const PR_MAX_WAITING_RETRIES: u32 = 8;
/// 快取新鮮期：新訂閱者連入時直接回傳既有結果，避免重複呼叫 gh。
const PR_FRESH_WINDOW: Duration = Duration::from_secs(15);

struct PrEntry {
    watchers: std::sync::atomic::AtomicUsize,
    force: std::sync::atomic::AtomicBool,
    wake: tokio::sync::Notify,
    tx: tokio::sync::watch::Sender<Option<std::sync::Arc<Value>>>,
    updated_at: std::sync::Mutex<Option<std::time::Instant>>,
    last_signature: std::sync::Mutex<Option<String>>,
}

/// 依會話共享的 PR 與 CI 按需監視廣播器：無訂閱者零消耗，多面板與多裝置共享單一查詢排程。
#[derive(Clone, Default)]
pub struct PrFeed(
    std::sync::Arc<std::sync::Mutex<std::collections::HashMap<String, std::sync::Arc<PrEntry>>>>,
);

pub struct PrWatch {
    entry: std::sync::Arc<PrEntry>,
    rx: tokio::sync::watch::Receiver<Option<std::sync::Arc<Value>>>,
}

impl PrWatch {
    /// 若已有新鮮快取且未要求強制重查，立即回傳並標記為已讀。
    pub fn take_fresh(&mut self) -> Option<std::sync::Arc<Value>> {
        if self.entry.force.load(std::sync::atomic::Ordering::Relaxed) {
            return None;
        }
        let fresh = self
            .entry
            .updated_at
            .lock()
            .unwrap()
            .is_some_and(|at| at.elapsed() < PR_FRESH_WINDOW);
        if fresh {
            self.rx.borrow_and_update().clone()
        } else {
            None
        }
    }

    pub async fn next(&mut self) -> Option<std::sync::Arc<Value>> {
        loop {
            self.rx.changed().await.ok()?;
            if let Some(value) = self.rx.borrow_and_update().clone() {
                return Some(value);
            }
        }
    }
}

impl Drop for PrWatch {
    fn drop(&mut self) {
        if self
            .entry
            .watchers
            .fetch_sub(1, std::sync::atomic::Ordering::Relaxed)
            == 1
        {
            self.entry.wake.notify_one();
        }
    }
}

impl PrFeed {
    /// 訂閱指定會話的 PR 與 CI 狀態；`refresh` 為 true 時立即重查一次。
    pub fn watch(
        &self,
        state: std::sync::Arc<crate::AppState>,
        session: String,
        refresh: bool,
    ) -> PrWatch {
        let mut map = self.0.lock().unwrap();
        let (entry, spawn) = if let Some(existing) = map.get(&session) {
            existing
                .watchers
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            (std::sync::Arc::clone(existing), false)
        } else {
            let entry = std::sync::Arc::new(PrEntry {
                watchers: std::sync::atomic::AtomicUsize::new(1),
                force: std::sync::atomic::AtomicBool::new(false),
                wake: tokio::sync::Notify::new(),
                tx: tokio::sync::watch::channel(None).0,
                updated_at: std::sync::Mutex::new(None),
                last_signature: std::sync::Mutex::new(None),
            });
            map.insert(session.clone(), std::sync::Arc::clone(&entry));
            (entry, true)
        };
        let rx = entry.tx.subscribe();
        drop(map);
        if spawn {
            tokio::spawn(run_pr_watch(
                self.clone(),
                state,
                session,
                std::sync::Arc::clone(&entry),
            ));
        } else if refresh {
            entry
                .force
                .store(true, std::sync::atomic::Ordering::Relaxed);
            entry.wake.notify_one();
        }
        PrWatch { entry, rx }
    }

    /// 會話執行 git 寫入或建立 PR 後，立即喚醒該會話的監視器重查。
    pub fn kick(&self, session: &str) {
        if let Some(entry) = self.0.lock().unwrap().get(session).cloned() {
            if entry.watchers.load(std::sync::atomic::Ordering::Relaxed) > 0 {
                entry
                    .force
                    .store(true, std::sync::atomic::Ordering::Relaxed);
                entry.wake.notify_one();
            }
        }
    }
}

async fn run_pr_watch(
    feed: PrFeed,
    state: std::sync::Arc<crate::AppState>,
    session: String,
    entry: std::sync::Arc<PrEntry>,
) {
    let mut shutdown = state.shutdown.subscribe();
    let mut waiting_commit: Option<String> = None;
    let mut waiting_retries: u32 = 0;
    loop {
        if entry.watchers.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            break;
        }
        let forced = entry
            .force
            .swap(false, std::sync::atomic::Ordering::Relaxed);
        let dir = tokio::task::spawn_blocking({
            let (state, session) = (std::sync::Arc::clone(&state), session.clone());
            move || state.sessions.work_dir(&session)
        })
        .await
        .ok()
        .and_then(|res| res.ok())
        .flatten();
        let next_wait = if let Some(dir) = dir {
            if let Ok(repo) = Repo::open(&dir).await {
                if let Ok(status) = super::status(&repo.dir).await {
                    let mut current = info(&repo, &status).await;
                    let has_active = current
                        .pr
                        .as_ref()
                        .is_some_and(|p| p.checks.iter().any(|c| c.state == "pending"))
                        || current.checks.iter().any(|c| c.state == "pending");
                    let wait = if has_active {
                        waiting_commit = None;
                        waiting_retries = 0;
                        Some(PR_ACTIVE_EVERY)
                    } else if current.waiting_for_runs {
                        let same_commit = !forced && waiting_commit == current.commit;
                        if same_commit {
                            waiting_retries = waiting_retries.saturating_add(1);
                        } else {
                            waiting_commit = current.commit.clone();
                            waiting_retries = 0;
                        }
                        if waiting_retries < PR_MAX_WAITING_RETRIES {
                            Some(PR_WAITING_EVERY)
                        } else {
                            current.waiting_for_runs = false;
                            None
                        }
                    } else {
                        waiting_commit = None;
                        waiting_retries = 0;
                        None
                    };
                    if let Ok(value) = serde_json::to_value(&current) {
                        let signature = value.to_string();
                        let changed = {
                            let mut last = entry.last_signature.lock().unwrap();
                            if forced || last.as_deref() != Some(signature.as_str()) {
                                *last = Some(signature);
                                true
                            } else {
                                false
                            }
                        };
                        if changed {
                            let _ = entry.tx.send(Some(std::sync::Arc::new(value)));
                        }
                        *entry.updated_at.lock().unwrap() = Some(std::time::Instant::now());
                    }
                    wait
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };
        if entry.watchers.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            break;
        }
        match next_wait {
            Some(wait) => {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = entry.wake.notified() => {}
                    _ = tokio::time::sleep(wait) => {}
                }
            }
            None => {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = entry.wake.notified() => {}
                }
            }
        }
    }
    let mut map = feed.0.lock().unwrap();
    if let Some(current) = map.get(&session) {
        if std::sync::Arc::ptr_eq(current, &entry)
            && entry.watchers.load(std::sync::atomic::Ordering::Relaxed) == 0
        {
            map.remove(&session);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_pull_request_reads_with_its_checks() {
        let value = json!({
            "number": 12,
            "title": "登录后读用户资料",
            "url": "https://github.com/o/r/pull/12",
            "state": "OPEN",
            "isDraft": false,
            "reviewDecision": "CHANGES_REQUESTED",
            "statusCheckRollup": [
                {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "detailsUrl": "https://ci/1", "startedAt": "2026-12-03T08:00:00Z", "completedAt": "2026-12-03T08:01:23Z"},
                {"__typename": "CheckRun", "name": "lint", "workflowName": "lint", "status": "IN_PROGRESS", "conclusion": "", "detailsUrl": "", "startedAt": "2026-12-03T08:02:00Z"},
                {"__typename": "CheckRun", "name": "ios", "workflowName": "release-ios", "status": "QUEUED", "conclusion": ""},
                {"__typename": "CheckRun", "name": "docs", "workflowName": "", "status": "COMPLETED", "conclusion": "SKIPPED"},
                {"__typename": "StatusContext", "context": "ci/circleci", "state": "SUCCESS", "targetUrl": "https://circle/2", "startedAt": "2026-12-03T08:00:10Z"}
            ]
        });
        let pull = parse_pull(&value).unwrap();
        assert_eq!(
            (pull.number, pull.state.as_str(), pull.draft),
            (12, "open", false)
        );
        assert_eq!(pull.review.as_deref(), Some("changes_requested"));
        assert_eq!(
            pull.checks,
            vec![
                Check {
                    name: "CI / test".into(),
                    state: "fail",
                    queued: false,
                    url: Some("https://ci/1".into()),
                    created_at: None,
                    started_at: Some("2026-12-03T08:00:00Z".into()),
                    updated_at: Some("2026-12-03T08:01:23Z".into()),
                },
                Check {
                    name: "lint".into(),
                    state: "pending",
                    queued: false,
                    url: None,
                    created_at: None,
                    started_at: Some("2026-12-03T08:02:00Z".into()),
                    updated_at: None,
                },
                Check {
                    name: "release-ios / ios".into(),
                    state: "pending",
                    queued: true,
                    url: None,
                    created_at: None,
                    started_at: None,
                    updated_at: None,
                },
                Check {
                    name: "docs".into(),
                    state: "skip",
                    queued: false,
                    url: None,
                    created_at: None,
                    started_at: None,
                    updated_at: None,
                },
                Check {
                    name: "ci/circleci".into(),
                    state: "pass",
                    queued: false,
                    url: Some("https://circle/2".into()),
                    created_at: Some("2026-12-03T08:00:10Z".into()),
                    started_at: None,
                    updated_at: None,
                },
            ]
        );
        // 排隊中項目序列化為 state: "pending" 且帶 queued: true（相容舊版用戶端）；非排隊省略 queued。
        let serialized = serde_json::to_value(&pull.checks).unwrap();
        assert_eq!(serialized[1]["state"], "pending");
        assert!(serialized[1].get("queued").is_none());
        assert_eq!(serialized[2]["state"], "pending");
        assert_eq!(serialized[2]["queued"], true);
        // 沒有 PR 編號的不算。
        assert_eq!(parse_pull(&json!({ "title": "x" })), None);
    }

    #[test]
    fn workflow_runs_of_a_commit_read_as_checks() {
        let runs = json!([
            {"name": "CI", "workflowName": "CI", "status": "completed", "conclusion": "success", "url": "https://run/1", "createdAt": "2026-12-03T08:00:00Z", "startedAt": "2026-12-03T08:00:05Z", "updatedAt": "2026-12-03T08:02:10Z"},
            {"name": "deploy", "workflowName": "release", "status": "queued", "conclusion": "", "url": "https://run/2", "createdAt": "2026-12-03T08:03:00Z"},
            {"name": "build", "workflowName": "release-macos", "status": "in_progress", "conclusion": "", "url": "https://run/3", "createdAt": "2026-12-03T08:03:10Z", "startedAt": "2026-12-03T08:03:20Z"},
            {"name": "nightly", "workflowName": "nightly", "status": "completed", "conclusion": "cancelled", "url": "https://run/4"},
            {"name": "optional", "workflowName": "optional", "status": "completed", "conclusion": "skipped", "url": "https://run/5"}
        ]);
        let parsed = parse_runs(&runs);
        let states: Vec<_> = parsed
            .iter()
            .map(|check| (check.name.clone(), check.state, check.queued))
            .collect();
        assert_eq!(
            states,
            [
                ("CI".to_string(), "pass", false),
                ("release / deploy".to_string(), "pending", true),
                ("release-macos / build".to_string(), "pending", false),
                ("nightly".to_string(), "fail", false),
                ("optional".to_string(), "skip", false),
            ]
        );
        assert_eq!(
            parsed[0].created_at.as_deref(),
            Some("2026-12-03T08:00:00Z")
        );
        assert_eq!(
            parsed[0].started_at.as_deref(),
            Some("2026-12-03T08:00:05Z")
        );
        assert_eq!(
            parsed[0].updated_at.as_deref(),
            Some("2026-12-03T08:02:10Z")
        );
        assert_eq!(
            parsed[1].created_at.as_deref(),
            Some("2026-12-03T08:03:00Z")
        );
        assert_eq!(
            parsed[2].started_at.as_deref(),
            Some("2026-12-03T08:03:20Z")
        );
    }

    fn git_sync_env(dir: &Path, args: &[&str], extra_env: &[(&str, &str)]) -> String {
        let mut cmd = std::process::Command::new("git");
        cmd.arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "Tester")
            .env("GIT_AUTHOR_EMAIL", "tester@example.com")
            .env("GIT_COMMITTER_NAME", "Tester")
            .env("GIT_COMMITTER_EMAIL", "tester@example.com");
        for (k, v) in extra_env {
            cmd.env(k, v);
        }
        let out = cmd.output().unwrap();
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    fn git_sync(dir: &Path, args: &[&str]) -> String {
        git_sync_env(dir, args, &[])
    }

    fn make_synced_repo_with(
        remote_url: &str,
        workflow_file: Option<&str>,
        commit_date: Option<&str>,
        reflog_date: Option<&str>,
    ) -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        git_sync(path, &["init", "-b", "main"]);
        git_sync(path, &["remote", "add", "origin", remote_url]);
        std::fs::write(path.join("a.txt"), "base\n").unwrap();
        if let Some(name) = workflow_file {
            let wf_dir = path.join(".github").join("workflows");
            std::fs::create_dir_all(&wf_dir).unwrap();
            std::fs::write(wf_dir.join(name), "name: CI\n").unwrap();
        }
        git_sync(path, &["add", "."]);
        let commit_env: Vec<(&str, &str)> = commit_date
            .map(|d| vec![("GIT_AUTHOR_DATE", d), ("GIT_COMMITTER_DATE", d)])
            .unwrap_or_default();
        git_sync_env(path, &["commit", "-m", "base"], &commit_env);
        let head_sha = git_sync(path, &["rev-parse", "HEAD"]);
        let reflog_env: Vec<(&str, &str)> = reflog_date
            .map(|d| vec![("GIT_COMMITTER_DATE", d)])
            .unwrap_or_default();
        git_sync_env(
            path,
            &[
                "update-ref",
                "--create-reflog",
                "-m",
                "push",
                "refs/remotes/origin/main",
                &head_sha,
            ],
            &reflog_env,
        );
        git_sync(
            path,
            &[
                "symbolic-ref",
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/main",
            ],
        );
        git_sync(path, &["branch", "--set-upstream-to=origin/main", "main"]);
        (dir, head_sha)
    }

    fn make_synced_repo(remote_url: &str) -> (tempfile::TempDir, String) {
        make_synced_repo_with(remote_url, Some("ci.yml"), None, None)
    }

    fn make_repo(remote_url: &str) -> (tempfile::TempDir, String, String) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        git_sync(path, &["init", "-b", "main"]);
        git_sync(path, &["remote", "add", "origin", remote_url]);
        std::fs::write(path.join("a.txt"), "base\n").unwrap();
        git_sync(path, &["add", "a.txt"]);
        git_sync(path, &["commit", "-m", "base"]);
        let base_sha = git_sync(path, &["rev-parse", "HEAD"]);
        // 模擬上游 origin/main 額外有一筆提交（本機落後 1），本機再多兩筆提交（本機領先 2）。
        git_sync(path, &["checkout", "-b", "remote-tip"]);
        std::fs::write(path.join("remote.txt"), "from remote\n").unwrap();
        git_sync(path, &["add", "remote.txt"]);
        git_sync(path, &["commit", "-m", "remote commit"]);
        let upstream_sha = git_sync(path, &["rev-parse", "HEAD"]);
        git_sync(
            path,
            &["update-ref", "refs/remotes/origin/main", &upstream_sha],
        );
        git_sync(
            path,
            &[
                "symbolic-ref",
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/main",
            ],
        );
        git_sync(path, &["checkout", "main"]);
        git_sync(path, &["branch", "-D", "remote-tip"]);
        git_sync(path, &["branch", "--set-upstream-to=origin/main", "main"]);
        std::fs::write(path.join("local1.txt"), "1\n").unwrap();
        git_sync(path, &["add", "local1.txt"]);
        git_sync(path, &["commit", "-m", "local 1"]);
        std::fs::write(path.join("local2.txt"), "2\n").unwrap();
        git_sync(path, &["add", "local2.txt"]);
        git_sync(path, &["commit", "-m", "local 2"]);
        let head_sha = git_sync(path, &["rev-parse", "HEAD"]);
        assert_ne!(base_sha, head_sha);
        (dir, head_sha, upstream_sha)
    }

    #[tokio::test]
    async fn info_reads_head_runs_when_head_has_actions() {
        let (dir, head_sha) = make_synced_repo("https://github.com/o/tap-code.git");
        let repo = Repo::open(dir.path()).await.unwrap();
        let status = crate::git::status(dir.path()).await.unwrap();
        let head_copy = head_sha.clone();
        let info = info_with(&repo, &status, move |_dir, args| {
            let head_copy = head_copy.clone();
            async move {
                if args == ["auth", "token"] {
                    return Some((true, "tok".into(), String::new()));
                }
                if args.starts_with(&["run".into(), "list".into(), "--commit".into(), head_copy]) {
                    let payload = json!([{
                        "name": "release",
                        "workflowName": "release",
                        "status": "completed",
                        "conclusion": "success",
                        "url": "https://github.com/o/tap-code/actions/runs/10",
                        "createdAt": "2026-12-03T09:00:00Z",
                        "startedAt": "2026-12-03T09:00:10Z",
                        "updatedAt": "2026-12-03T09:01:40Z"
                    }]);
                    return Some((true, payload.to_string(), String::new()));
                }
                Some((true, "[]".into(), String::new()))
            }
        })
        .await;
        assert!(info.available);
        assert_eq!(info.commit.as_deref(), Some(head_sha.as_str()));
        assert_eq!(info.commit_source, Some("head"));
        assert_eq!(info.upstream.as_deref(), Some("origin/main"));
        assert_eq!((info.ahead, info.behind), (0, 0));
        assert!(!info.waiting_for_runs);
        assert_eq!(info.checks.len(), 1);
        assert_eq!(info.checks[0].name, "release");
        assert_eq!(info.checks[0].state, "pass");
        assert!(!info.checks[0].queued);
        assert_eq!(
            info.checks[0].started_at.as_deref(),
            Some("2026-12-03T09:00:10Z")
        );
        assert_eq!(
            info.checks[0].updated_at.as_deref(),
            Some("2026-12-03T09:01:40Z")
        );
    }

    #[tokio::test]
    async fn info_queries_only_upstream_once_when_ahead_of_upstream() {
        let (dir, _head_sha, upstream_sha) = make_repo("https://github.com/o/tap-code.git");
        let repo = Repo::open(dir.path()).await.unwrap();
        let status = crate::git::status(dir.path()).await.unwrap();
        let up_copy = upstream_sha.clone();
        let queried = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let queried_log = queried.clone();
        let info = info_with(&repo, &status, move |_dir, args| {
            let up_copy = up_copy.clone();
            let queried_log = queried_log.clone();
            async move {
                if args == ["auth", "token"] {
                    return Some((true, "tok".into(), String::new()));
                }
                if args.len() >= 4 && args[0] == "run" && args[1] == "list" && args[2] == "--commit"
                {
                    queried_log.lock().unwrap().push(args[3].clone());
                    if args[3] == up_copy {
                        let payload = json!([
                            {"name": "release", "workflowName": "release", "status": "completed", "conclusion": "success", "url": "https://github.com/o/tap-code/actions/runs/1", "createdAt": "2026-12-03T08:00:00Z", "startedAt": "2026-12-03T08:00:05Z", "updatedAt": "2026-12-03T08:02:05Z"},
                            {"name": "release-macos", "workflowName": "release-macos", "status": "in_progress", "conclusion": "", "url": "https://github.com/o/tap-code/actions/runs/2", "createdAt": "2026-12-03T08:02:10Z", "startedAt": "2026-12-03T08:02:20Z"},
                            {"name": "release-ios", "workflowName": "release-ios", "status": "queued", "conclusion": "", "url": "https://github.com/o/tap-code/actions/runs/3", "createdAt": "2026-12-03T08:02:15Z"}
                        ]);
                        return Some((true, payload.to_string(), String::new()));
                    }
                }
                Some((false, String::new(), "unexpected".into()))
            }
        })
        .await;
        // ahead > 0 時應直接查上游提交，只發一次 gh run list，不查未推送的本機 HEAD。
        assert_eq!(*queried.lock().unwrap(), vec![upstream_sha.clone()]);
        assert!(info.available);
        assert_eq!(info.commit.as_deref(), Some(upstream_sha.as_str()));
        assert_eq!(info.commit_source, Some("upstream"));
        assert_eq!(info.upstream.as_deref(), Some("origin/main"));
        assert_eq!((info.ahead, info.behind), (2, 1));
        assert!(!info.waiting_for_runs);
        assert_eq!(info.checks.len(), 3);
        assert_eq!(
            (info.checks[0].state, info.checks[0].queued),
            ("pass", false)
        );
        assert_eq!(
            (info.checks[1].state, info.checks[1].queued),
            ("pending", false)
        );
        assert_eq!(
            (info.checks[2].state, info.checks[2].queued),
            ("pending", true)
        );
    }

    #[tokio::test]
    async fn info_sets_waiting_for_runs_only_when_head_has_workflows_and_recently_pushed() {
        let empty_gh = |_dir: PathBuf, args: Vec<String>| async move {
            if args == ["auth", "token"] {
                return Some((true, "tok".into(), String::new()));
            }
            if args.len() >= 4 && args[0] == "run" && args[1] == "list" && args[2] == "--commit" {
                return Some((true, "[]".into(), String::new()));
            }
            Some((false, String::new(), "unexpected".into()))
        };

        // 1. 沒有 .github/workflows/ 的倉庫：即使剛推送也不設 waiting_for_runs。
        let (no_wf_dir, no_wf_head) =
            make_synced_repo_with("https://github.com/o/tap-code.git", None, None, None);
        let no_wf_repo = Repo::open(no_wf_dir.path()).await.unwrap();
        let no_wf_status = crate::git::status(no_wf_dir.path()).await.unwrap();
        let no_wf = info_with(&no_wf_repo, &no_wf_status, empty_gh).await;
        assert!(no_wf.available);
        assert!(no_wf.checks.is_empty());
        assert_eq!(no_wf.commit.as_deref(), Some(no_wf_head.as_str()));
        assert!(!no_wf.waiting_for_runs);
        assert!(serde_json::to_value(&no_wf)
            .unwrap()
            .get("waitingForRuns")
            .is_none());

        // 2. 有工作流程檔，但上游追蹤分支最後更新超過 5 分鐘（例如 10 分鐘前）：不設 waiting_for_runs。
        let old_secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64
            - 600;
        let old_date = format!("{old_secs} +0000");
        let (stale_dir, _) = make_synced_repo_with(
            "https://github.com/o/tap-code.git",
            Some("release.yml"),
            Some(&old_date),
            Some(&old_date),
        );
        let stale_repo = Repo::open(stale_dir.path()).await.unwrap();
        let stale_status = crate::git::status(stale_dir.path()).await.unwrap();
        let stale = info_with(&stale_repo, &stale_status, empty_gh).await;
        assert!(stale.available);
        assert!(stale.checks.is_empty());
        assert!(!stale.waiting_for_runs);

        // 3. 有工作流程檔（.yaml 亦支援）且剛推送（即使 commit 本身是 1 天前寫的）：設 waiting_for_runs = true。
        let day_ago = format!("{} +0000", old_secs - 86_400);
        let (fresh_dir, head_sha) = make_synced_repo_with(
            "https://github.com/o/tap-code.git",
            Some("release.yaml"),
            Some(&day_ago),
            None,
        );
        let fresh_repo = Repo::open(fresh_dir.path()).await.unwrap();
        let fresh_status = crate::git::status(fresh_dir.path()).await.unwrap();
        let queried = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let queried_log = queried.clone();
        let info = info_with(&fresh_repo, &fresh_status, move |_dir, args| {
            let queried_log = queried_log.clone();
            async move {
                if args == ["auth", "token"] {
                    return Some((true, "tok".into(), String::new()));
                }
                if args.len() >= 4 && args[0] == "run" && args[1] == "list" && args[2] == "--commit"
                {
                    queried_log.lock().unwrap().push(args[3].clone());
                    return Some((true, "[]".into(), String::new()));
                }
                Some((false, String::new(), "unexpected".into()))
            }
        })
        .await;
        assert_eq!(*queried.lock().unwrap(), vec![head_sha.clone()]);
        assert!(info.available);
        assert!(info.checks.is_empty());
        assert_eq!(info.commit.as_deref(), Some(head_sha.as_str()));
        assert_eq!(info.commit_source, Some("head"));
        assert_eq!((info.ahead, info.behind), (0, 0));
        assert!(info.waiting_for_runs);
        let serialized = serde_json::to_value(&info).unwrap();
        assert_eq!(serialized["waitingForRuns"], true);
    }

    #[tokio::test]
    async fn info_reports_unavailable_when_gh_missing_unauthenticated_or_not_github() {
        let (gh_dir, _, _) = make_repo("https://github.com/o/tap-code.git");
        let gh_repo = Repo::open(gh_dir.path()).await.unwrap();
        let gh_status = crate::git::status(gh_dir.path()).await.unwrap();

        let missing = info_with(&gh_repo, &gh_status, |_dir, _args| async { None }).await;
        assert!(!missing.available);
        assert!(missing.reason.as_deref().unwrap().contains("没有 gh"));

        let unauth = info_with(&gh_repo, &gh_status, |_dir, _args| async {
            Some((false, String::new(), "not logged in".into()))
        })
        .await;
        assert!(!unauth.available);
        assert!(unauth.reason.as_deref().unwrap().contains("尚未登录"));

        let (gitlab_dir, _, _) = make_repo("https://gitlab.com/o/tap-code.git");
        let gitlab_repo = Repo::open(gitlab_dir.path()).await.unwrap();
        let gitlab_status = crate::git::status(gitlab_dir.path()).await.unwrap();
        let not_github = info_with(&gitlab_repo, &gitlab_status, |_dir, _args| async {
            Some((true, "tok".into(), String::new()))
        })
        .await;
        assert!(!not_github.available);
        assert!(not_github
            .reason
            .as_deref()
            .unwrap()
            .contains("不在 GitHub"));
    }
}
