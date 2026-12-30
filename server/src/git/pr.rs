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
/// 讀取 GitHub Issues 的逾時上限。
const GH_ISSUES_TIMEOUT: Duration = Duration::from_secs(15);
/// CI 失敗日誌回傳上限：最後 200 行且不超過 16 KB UTF-8 位元組。
const CHECK_LOG_MAX_LINES: usize = 200;
const CHECK_LOG_MAX_BYTES: usize = 16_384;
/// 上游追蹤分支 reflog 最後更新距今多久內視為「剛推送」（5 分鐘）。
const RECENT_PUSH_WINDOW_SECS: i64 = 5 * 60;
const RUN_JSON_FIELDS: &str =
    "name,workflowName,status,conclusion,url,createdAt,startedAt,updatedAt";
const PR_VIEW_JSON_FIELDS: &str =
    "number,title,body,url,state,isDraft,reviewDecision,baseRefName,headRefName,mergeStateStatus,statusCheckRollup";
const PR_VIEW_LEGACY_JSON_FIELDS: &str =
    "number,title,url,state,isDraft,reviewDecision,statusCheckRollup";

#[derive(Serialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct PullInfo {
    pub available: bool,
    /// 用不了的原因（gh 沒裝、沒登入、遠端不在 GitHub）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// 預設分支（建 PR 時合進哪裡；會話在有效 worktree 時優先採用 worktree.base）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    /// 建議的目標基礎分支（與 `base` 一致，優先取會話 worktree 的 base 分支）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_base: Option<String>,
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
    #[serde(default)]
    pub body: String,
    pub url: String,
    /// open / closed / merged
    pub state: String,
    pub draft: bool,
    /// approved / changes_requested / review_required；沒有要求審查時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub head_ref: Option<String>,
    /// CLEAN / DIRTY / BLOCKED / BEHIND / UNSTABLE / DRAFT 等合併就緒狀態。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_state: Option<String>,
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
    gh_with_program(Path::new("gh"), dir, args, GH_TIMEOUT).await
}

async fn gh_with_timeout(
    dir: &Path,
    args: &[&str],
    limit: Duration,
) -> Option<(bool, String, String)> {
    gh_with_program(Path::new("gh"), dir, args, limit).await
}

async fn gh_with_program(
    program: &Path,
    dir: &Path,
    args: &[&str],
    limit: Duration,
) -> Option<(bool, String, String)> {
    let mut attempts = 0u8;
    let child = loop {
        let mut cmd = tokio::process::Command::new(program);
        cmd.args(args)
            .current_dir(dir)
            .env("GH_PROMPT_DISABLED", "1")
            .env("GH_NO_UPDATE_NOTIFIER", "1")
            .env("GH_SPINNER_DISABLED", "1")
            .env("GH_PAGER", "cat")
            .env("NO_COLOR", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        match cmd.spawn() {
            Ok(child) => break child,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return None,
            // Linux 上剛寫完假 gh 腳本立即執行可能短暫回 ETXTBSY（errno 26），重試數次避免偶發失敗。
            Err(error) if error.raw_os_error() == Some(26) && attempts < 20 => {
                attempts += 1;
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            Err(error) => return Some((false, String::new(), error.to_string())),
        }
    };
    let output = match tokio::time::timeout(limit, child.wait_with_output()).await {
        Ok(Ok(output)) => output,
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
        body: text("body"),
        url: text("url"),
        state: text("state").to_ascii_lowercase(),
        draft: value["isDraft"].as_bool().unwrap_or(false),
        review: value["reviewDecision"]
            .as_str()
            .filter(|review| !review.is_empty())
            .map(str::to_ascii_lowercase),
        base_ref: non_empty_str(&value["baseRefName"]),
        head_ref: non_empty_str(&value["headRefName"]),
        merge_state: non_empty_str(&value["mergeStateStatus"]),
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

/// 解析 GitHub 遠端網址（支援 HTTPS、SSH、GitHub SSH 別名如 `github.com-work`／`github-work` 及 `GH_HOST`），
/// 傳回 `(正規化主機名, owner, repo)`。
pub(crate) fn parse_github_remote(
    url: &str,
    gh_host_env: Option<&str>,
) -> Option<(String, String, String)> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (raw_host, raw_path) = if let Some((_, rest)) = trimmed.split_once("://") {
        let slash = rest.find('/')?;
        let authority = &rest[..slash];
        let host_port = authority.rsplit_once('@').map_or(authority, |(_, hp)| hp);
        let host = host_port.split(':').next()?;
        (host, &rest[slash + 1..])
    } else if !trimmed.starts_with('/') && !crate::winpath::is_absolute(trimmed) {
        let (before_colon, path) = trimmed.split_once(':')?;
        if before_colon.contains('/') {
            return None;
        }
        let host = before_colon
            .rsplit_once('@')
            .map_or(before_colon, |(_, h)| h);
        (host, path)
    } else {
        return None;
    };

    let host_lower = raw_host.trim().to_ascii_lowercase();
    if host_lower.is_empty() {
        return None;
    }
    let env_host = gh_host_env
        .map(|h| h.trim().to_ascii_lowercase())
        .filter(|h| !h.is_empty());
    let is_dotcom_or_alias = host_lower == "github.com"
        || host_lower.ends_with(".github.com")
        || host_lower.starts_with("github.com-")
        || host_lower.starts_with("github.com_")
        || host_lower.starts_with("github-")
        || host_lower.starts_with("github_");
    let matches_env = env_host.as_deref() == Some(host_lower.as_str());
    if !is_dotcom_or_alias && !matches_env {
        return None;
    }
    let canonical_host = if matches_env {
        host_lower
    } else {
        "github.com".to_string()
    };

    let clean = raw_path.trim_matches('/');
    let clean = clean
        .strip_suffix(".git")
        .unwrap_or(clean)
        .trim_end_matches('/');
    let mut parts = clean.split('/');
    let owner = parts.next()?.trim();
    let repo = parts.next()?.trim();
    if parts.next().is_some() || owner.is_empty() || repo.is_empty() {
        return None;
    }
    Some((canonical_host, owner.to_string(), repo.to_string()))
}

/// 解析 GitHub PR 網址（`https://<host>/<owner>/<repo>/pull/<number>`），傳回 `(正規化主機名, owner, repo)`。
pub(crate) fn parse_github_pr_url(
    url: &str,
    gh_host_env: Option<&str>,
) -> Option<(String, String, String)> {
    let trimmed = url.trim();
    let without_fragment = trimmed.split('#').next().unwrap_or(trimmed);
    let without_query = without_fragment
        .split('?')
        .next()
        .unwrap_or(without_fragment);
    let rest = without_query
        .strip_prefix("https://")?
        .trim_end_matches('/');
    let parts: Vec<&str> = rest.split('/').collect();
    let [host, owner, repo, "pull", number] = parts.as_slice() else {
        return None;
    };
    if !is_digits_1_20(number) {
        return None;
    }
    parse_github_remote(&format!("https://{host}/{owner}/{repo}.git"), gh_host_env)
}

/// 列出倉庫目前已設定的所有 GitHub 遠端：保留優先順序（目前分支追蹤的遠端、`origin`、其餘遠端），傳回 `(遠端名稱, (host, owner, repo))`。
pub(crate) async fn configured_github_remotes(
    dir: &Path,
) -> Vec<(String, (String, String, String))> {
    if !dir.is_dir() {
        return Vec::new();
    }
    let gh_host = std::env::var("GH_HOST").ok();
    let mut out: Vec<(String, (String, String, String))> = Vec::new();
    let mut push_unique = |name: String, parsed: (String, String, String)| {
        if !out.iter().any(|(existing_name, existing_repo)| {
            existing_name == &name
                && existing_repo.0.eq_ignore_ascii_case(&parsed.0)
                && existing_repo.1.eq_ignore_ascii_case(&parsed.1)
                && existing_repo.2.eq_ignore_ascii_case(&parsed.2)
        }) {
            out.push((name, parsed));
        }
    };

    let primary = current_remote_name(dir).await;
    let mut check_named = Vec::with_capacity(2);
    check_named.push(primary.clone());
    if primary != "origin" {
        check_named.push("origin".to_string());
    }
    for name in check_named {
        if let Ok(url) =
            super::cmd::text(dir, ["remote", "get-url", &name], super::cmd::Opts::read()).await
        {
            if let Some(parsed) = parse_github_remote(&url, gh_host.as_deref()) {
                push_unique(name, parsed);
            }
        }
    }

    if let Ok(raw) = super::cmd::output(
        dir,
        [
            "config",
            "--null",
            "--get-regexp",
            r"^remote\..*\.(url|pushurl)$",
        ],
        super::cmd::Opts::read(),
    )
    .await
    {
        if raw.success {
            for entry in raw.stdout.split(|&b| b == 0) {
                if entry.is_empty() {
                    continue;
                }
                let text = String::from_utf8_lossy(entry);
                let Some((key, url)) = text.split_once('\n') else {
                    continue;
                };
                let Some(rest) = key.trim().strip_prefix("remote.") else {
                    continue;
                };
                let Some(name) = rest
                    .strip_suffix(".url")
                    .or_else(|| rest.strip_suffix(".pushurl"))
                    .filter(|n| !n.is_empty())
                else {
                    continue;
                };
                if let Some(parsed) = parse_github_remote(url, gh_host.as_deref()) {
                    push_unique(name.to_string(), parsed);
                }
            }
        }
    }

    out
}

/// 優先查詢目前分支設定的遠端名稱，否則退回 `origin`。
async fn current_remote_name(dir: &Path) -> String {
    if let Ok(branch) = super::cmd::text(
        dir,
        ["symbolic-ref", "--quiet", "--short", "HEAD"],
        super::cmd::Opts::read(),
    )
    .await
    {
        let branch = branch.trim();
        if !branch.is_empty() {
            if let Ok(remote) = super::cmd::text(
                dir,
                ["config", "--get", &format!("branch.{branch}.remote")],
                super::cmd::Opts::read(),
            )
            .await
            {
                let remote = remote.trim();
                if !remote.is_empty() && remote != "." {
                    return remote.to_string();
                }
            }
        }
    }
    "origin".to_string()
}

/// 遠端在不在 GitHub。
async fn on_github(dir: &Path) -> bool {
    !configured_github_remotes(dir).await.is_empty()
}

/// 執行 gh（owned 參數版本，方便測試替換為假實作）。
async fn gh_owned(dir: PathBuf, args: Vec<String>) -> Option<(bool, String, String)> {
    let refs: Vec<&str> = args.iter().map(String::as_str).collect();
    gh(&dir, &refs).await
}

async fn gh_program_owned(
    program: PathBuf,
    dir: PathBuf,
    args: Vec<String>,
) -> Option<(bool, String, String)> {
    let refs: Vec<&str> = args.iter().map(String::as_str).collect();
    gh_with_program(&program, &dir, &refs, GH_TIMEOUT).await
}

/// 用得了 gh 嗎：不行時是原因。
async fn usable(dir: &Path) -> Result<(), String> {
    usable_with(dir, gh_owned).await
}

async fn usable_with_program(dir: &Path, program: &Path) -> Result<(), String> {
    let prog = program.to_path_buf();
    usable_with(dir, move |d, a| gh_program_owned(prog.clone(), d, a)).await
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

/// 列出供查詢遠端追蹤分支的遠端名稱（優先已設定的 GitHub 遠端，無設定時退回目前分支遠端與 `origin`）。
async fn remote_names_for_refs(dir: &Path) -> Vec<String> {
    let mut names = Vec::new();
    for (name, _) in configured_github_remotes(dir).await {
        if !names.contains(&name) {
            names.push(name);
        }
    }
    if names.is_empty() {
        let primary = current_remote_name(dir).await;
        names.push(primary.clone());
        if primary != "origin" {
            names.push("origin".to_string());
        }
    }
    names
}

/// 查詢指定遠端的預設分支名稱（不帶 `<remote>/` 前綴）；讀不到時退回倉庫預設分支。
async fn remote_default_branch(dir: &Path, remote: &str) -> Option<String> {
    let sym = format!("refs/remotes/{remote}/HEAD");
    if let Ok(out) = super::cmd::text(
        dir,
        ["symbolic-ref", "--quiet", "--short", &sym],
        super::cmd::Opts::read(),
    )
    .await
    {
        let trimmed = out.trim();
        let prefix = format!("{remote}/");
        let name = trimmed.strip_prefix(&prefix).unwrap_or(trimmed);
        if !name.is_empty() && name != "HEAD" {
            return Some(name.to_string());
        }
    }
    for candidate in ["main", "master"] {
        let reference = format!("refs/remotes/{remote}/{candidate}");
        if super::cmd::output(
            dir,
            ["rev-parse", "--verify", "--quiet", &reference],
            super::cmd::Opts::read(),
        )
        .await
        .is_ok_and(|o| o.success)
        {
            return Some(candidate.to_string());
        }
    }
    base_name(dir).await
}

/// PR 的目標基礎分支必須已存在於遠端（未推送的本機分支不可作為 GitHub PR 目標）。
async fn branch_ref_exists(dir: &Path, branch: &str) -> bool {
    let branch = branch.trim();
    if branch.is_empty() || branch == "HEAD" {
        return false;
    }
    for remote in remote_names_for_refs(dir).await {
        let candidate = format!("refs/remotes/{remote}/{branch}");
        if super::cmd::output(
            dir,
            ["rev-parse", "--verify", "--quiet", &candidate],
            super::cmd::Opts::read(),
        )
        .await
        .is_ok_and(|out| out.success)
        {
            return true;
        }
    }
    false
}

async fn valid_base_branch(
    dir: &Path,
    candidate: Option<&str>,
    current: Option<&str>,
) -> Option<String> {
    let name = candidate?.trim();
    if name.is_empty() || Some(name) == current {
        return None;
    }
    let valid_fmt = super::cmd::output(
        dir,
        ["check-ref-format", "--branch", name],
        super::cmd::Opts::read(),
    )
    .await
    .is_ok_and(|out| out.success && out.text() == name);
    if !valid_fmt {
        return None;
    }
    branch_ref_exists(dir, name).await.then(|| name.to_string())
}

pub async fn info(repo: &Repo, status: &Status) -> PullInfo {
    info_for_session(repo, status, None).await
}

pub async fn info_for_session(
    repo: &Repo,
    status: &Status,
    worktree_base: Option<&str>,
) -> PullInfo {
    info_with_base(repo, status, worktree_base, gh_owned).await
}

#[cfg(test)]
async fn info_with<F, Fut>(repo: &Repo, status: &Status, run_gh: F) -> PullInfo
where
    F: Fn(PathBuf, Vec<String>) -> Fut,
    Fut: Future<Output = Option<(bool, String, String)>>,
{
    info_with_base(repo, status, None, run_gh).await
}

async fn info_with_base<F, Fut>(
    repo: &Repo,
    status: &Status,
    worktree_base: Option<&str>,
    run_gh: F,
) -> PullInfo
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
    let repo_base = base_name(&repo.dir).await;
    let wt_base = valid_base_branch(&repo.dir, worktree_base, status.branch.as_deref()).await;
    let effective_base = wt_base.or_else(|| repo_base.clone());
    info.base = effective_base.clone();
    info.default_base = effective_base;
    let upstream = resolve_upstream(&repo.dir, status, info.base.as_deref()).await;
    let upstream_sha = if let Some((name, sha, ahead, behind)) = upstream {
        info.upstream = Some(name);
        info.ahead = ahead;
        info.behind = behind;
        Some(sha)
    } else {
        None
    };
    let feature = status.branch.as_deref().is_some_and(|branch| {
        Some(branch) != repo_base.as_deref()
            || info.base.as_deref().is_some_and(|base| base != branch)
    });
    if feature {
        let primary_out = run_gh(
            repo.dir.clone(),
            ["pr", "view", "--json", PR_VIEW_JSON_FIELDS]
                .into_iter()
                .map(String::from)
                .collect(),
        )
        .await;
        let view_stdout = match primary_out {
            Some((true, stdout, _)) => Some(stdout),
            Some((false, _, stderr))
                if stderr.to_ascii_lowercase().contains("unknown json field") =>
            {
                match run_gh(
                    repo.dir.clone(),
                    ["pr", "view", "--json", PR_VIEW_LEGACY_JSON_FIELDS]
                        .into_iter()
                        .map(String::from)
                        .collect(),
                )
                .await
                {
                    Some((true, stdout, _)) => Some(stdout),
                    _ => None,
                }
            }
            _ => None,
        };
        if let Some(stdout) = view_stdout {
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
#[serde(rename_all = "camelCase")]
pub struct CreateRequest {
    pub title: String,
    #[serde(default)]
    pub body: String,
    /// 先建成草稿。
    #[serde(default)]
    pub draft: bool,
    /// 指定的目標基礎分支；省略時優先取會話 worktree.base，其次取倉庫預設分支。
    #[serde(default)]
    pub base: Option<String>,
}

/// 在功能分支上建立 PR：合進指定基礎分支（或 worktree.base／預設分支）；還沒推送先推送。
pub async fn create(
    repo: &Repo,
    status: &Status,
    request: &CreateRequest,
) -> Result<Done, GitError> {
    create_with_base(repo, status, request, None).await
}

pub async fn create_with_base(
    repo: &Repo,
    status: &Status,
    request: &CreateRequest,
    worktree_base: Option<&str>,
) -> Result<Done, GitError> {
    let title = request.title.trim();
    if title.is_empty() {
        return Err(GitError::invalid("PR 要有标题"));
    }
    if title.contains(['\0', '\r', '\n']) || title.chars().count() > 256 {
        return Err(GitError::invalid("PR 标题格式有误或超过 256 个字符"));
    }
    if request.body.contains('\0') || request.body.chars().count() > 65536 {
        return Err(GitError::invalid("PR 描述格式有误或超过长度限制"));
    }
    usable(&repo.dir).await.map_err(GitError::invalid)?;
    let Some(branch) = status.branch.clone() else {
        return Err(GitError::invalid("游离 HEAD 不能建 PR：先新建一个分支"));
    };
    let chosen_base = if let Some(explicit) = request
        .base
        .as_deref()
        .map(str::trim)
        .filter(|b| !b.is_empty())
    {
        if explicit == branch {
            return Err(GitError::invalid("目标基础分支不能与当前分支相同"));
        }
        valid_base_branch(&repo.dir, Some(explicit), Some(&branch))
            .await
            .ok_or_else(|| GitError::invalid(format!("基础分支 {explicit} 不存在")))?
    } else if let Some(wt_base) = valid_base_branch(&repo.dir, worktree_base, Some(&branch)).await {
        wt_base
    } else {
        base_name(&repo.dir)
            .await
            .ok_or_else(|| GitError::invalid("找不到默认分支，不知道要合进哪里"))?
    };
    if branch == chosen_base {
        return Err(GitError::invalid(format!(
            "现在在默认分支 {chosen_base} 上：新建一个分支、提交之后再建 PR"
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
        &chosen_base,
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

/// 建立 PR 表單的預填資料。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Prefill {
    pub branch: Option<String>,
    pub base: String,
    pub bases: Vec<String>,
    pub commit_count: usize,
    pub title: String,
    pub body: String,
}

fn meaningful_session_title(raw: Option<&str>) -> Option<String> {
    let text = raw?;
    let single_line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let trimmed = single_line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let generic = matches!(
        trimmed.to_ascii_lowercase().as_str(),
        "claude"
            | "claude code"
            | "codex"
            | "agy"
            | "antigravity"
            | "gemini"
            | "gemini cli"
            | "qwen"
            | "qwen code"
            | "opencode"
            | "aider"
            | "shell"
            | "terminal"
            | "bash"
            | "zsh"
            | "sh"
            | "pwsh"
            | "powershell"
            | "cmd"
            | "新会话"
            | "终端"
    );
    (!generic).then(|| trimmed.to_string())
}

fn humanize_branch_name(branch: Option<&str>) -> String {
    let Some(raw) = branch.map(str::trim).filter(|b| !b.is_empty()) else {
        return String::new();
    };
    let stripped = raw.strip_prefix("tap/").unwrap_or(raw);
    stripped
        .replace(['-', '_'], " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

async fn candidate_base_branches(dir: &Path, current_branch: Option<&str>) -> Vec<String> {
    let remotes = remote_names_for_refs(dir).await;
    let mut args = vec![
        "for-each-ref".to_string(),
        "--sort=-committerdate".to_string(),
        "--format=%(refname)".to_string(),
    ];
    for remote in &remotes {
        args.push(format!("refs/remotes/{remote}"));
    }
    let raw = super::cmd::text(dir, &args, super::cmd::Opts::read())
        .await
        .unwrap_or_default();
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for line in raw.lines() {
        let line = line.trim();
        let Some(name) = remotes.iter().find_map(|remote| {
            let prefix = format!("refs/remotes/{remote}/");
            line.strip_prefix(&prefix)
        }) else {
            continue;
        };
        if name.is_empty() || name == "HEAD" || Some(name) == current_branch {
            continue;
        }
        if seen.insert(name.to_string()) {
            out.push(name.to_string());
            if out.len() >= 200 {
                break;
            }
        }
    }
    out
}

pub async fn prefill(
    repo: &Repo,
    status: &Status,
    query_base: Option<&str>,
    worktree_base: Option<&str>,
    session_title: Option<&str>,
) -> Result<Prefill, GitError> {
    let current = status.branch.clone();
    let mut bases = candidate_base_branches(&repo.dir, current.as_deref()).await;
    let repo_default = base_name(&repo.dir).await;

    let chosen_base = if let Some(qb) =
        valid_base_branch(&repo.dir, query_base, current.as_deref()).await
    {
        qb
    } else if let Some(wb) = valid_base_branch(&repo.dir, worktree_base, current.as_deref()).await {
        wb
    } else if let Some(def) = repo_default
        .as_deref()
        .filter(|def| Some(*def) != current.as_deref())
    {
        def.to_string()
    } else if let Some(first) = bases.first() {
        first.clone()
    } else {
        repo_default.unwrap_or_else(|| "main".to_string())
    };

    if Some(chosen_base.as_str()) != current.as_deref() {
        bases.retain(|b| b != &chosen_base);
        bases.insert(0, chosen_base.clone());
    }

    let mut base_ref = None;
    for remote in remote_names_for_refs(&repo.dir).await {
        let remote_ref = format!("refs/remotes/{remote}/{chosen_base}");
        if super::cmd::output(
            &repo.dir,
            ["rev-parse", "--verify", "--quiet", &remote_ref],
            super::cmd::Opts::read(),
        )
        .await
        .is_ok_and(|o| o.success)
        {
            base_ref = Some(remote_ref);
            break;
        }
    }
    if base_ref.is_none() {
        let local_ref = format!("refs/heads/{chosen_base}");
        if super::cmd::output(
            &repo.dir,
            ["rev-parse", "--verify", "--quiet", &local_ref],
            super::cmd::Opts::read(),
        )
        .await
        .is_ok_and(|o| o.success)
        {
            base_ref = Some(local_ref);
        }
    }

    struct CommitEntry {
        subject: String,
        body: String,
    }

    let mut commit_count: usize = 0;
    let mut commits: Vec<CommitEntry> = Vec::new();
    if let Some(base_ref) = base_ref {
        if status.head.is_some() && current.as_deref() != Some(chosen_base.as_str()) {
            let range = format!("{base_ref}..HEAD");
            commit_count = super::cmd::text(
                &repo.dir,
                ["rev-list", "--count", &range],
                super::cmd::Opts::read(),
            )
            .await
            .ok()
            .and_then(|out| out.trim().parse::<usize>().ok())
            .unwrap_or(0);
            if commit_count > 0 {
                if let Ok(raw_log) = super::cmd::text(
                    &repo.dir,
                    [
                        "log",
                        "--reverse",
                        "-n",
                        "30",
                        "--format=%H%x1f%s%x1f%b%x1e",
                        &range,
                    ],
                    super::cmd::Opts::read(),
                )
                .await
                {
                    for record in raw_log.split('\x1e') {
                        let record = record.trim_matches(['\r', '\n']);
                        if record.is_empty() {
                            continue;
                        }
                        let mut parts = record.splitn(3, '\x1f');
                        let _hash = parts.next().unwrap_or_default();
                        let subject = parts.next().unwrap_or_default().trim().to_string();
                        let body = parts.next().unwrap_or_default().trim().to_string();
                        if !subject.is_empty() {
                            commits.push(CommitEntry { subject, body });
                        }
                    }
                }
            }
        }
    }

    let (title, body) = if commit_count == 1 && !commits.is_empty() {
        (commits[0].subject.clone(), commits[0].body.clone())
    } else if commit_count > 1 && !commits.is_empty() {
        let title =
            meaningful_session_title(session_title).unwrap_or_else(|| commits[0].subject.clone());
        let body = commits
            .iter()
            .map(|c| format!("- {}", c.subject))
            .collect::<Vec<_>>()
            .join("\n");
        (title, body)
    } else {
        let title = meaningful_session_title(session_title)
            .unwrap_or_else(|| humanize_branch_name(current.as_deref()));
        (title, String::new())
    };

    Ok(Prefill {
        branch: current,
        base: chosen_base,
        bases,
        commit_count,
        title,
        body,
    })
}

#[derive(Deserialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct UpdatePullRequest {
    pub title: Option<String>,
    pub body: Option<String>,
    pub draft: Option<bool>,
    pub number: Option<u64>,
}

/// 編輯 PR 標題／描述，或切換草稿與可合併狀態。
pub async fn update_pull(repo: &Repo, request: &UpdatePullRequest) -> Result<String, GitError> {
    if request.title.is_none() && request.body.is_none() && request.draft.is_none() {
        return Err(GitError::invalid("未指定要更新的 PR 内容"));
    }
    let trimmed_title = match &request.title {
        Some(raw) => {
            if raw.contains(['\0', '\r', '\n']) {
                return Err(GitError::invalid("PR 标题不能包含换行或空字符"));
            }
            let t = raw.trim();
            if t.is_empty() {
                return Err(GitError::invalid("PR 标题不能为空"));
            }
            if t.chars().count() > 256 {
                return Err(GitError::invalid("PR 标题不能超过 256 个字符"));
            }
            Some(t)
        }
        None => None,
    };
    if let Some(body) = &request.body {
        if body.contains('\0') || body.chars().count() > 65536 {
            return Err(GitError::invalid("PR 描述包含无效字符或超过长度限制"));
        }
    }
    usable(&repo.dir).await.map_err(GitError::invalid)?;
    let selector = request.number.map(|n| n.to_string());

    if trimmed_title.is_some() || request.body.is_some() {
        let mut args: Vec<&str> = vec!["pr", "edit"];
        if let Some(num) = selector.as_deref() {
            args.push(num);
        }
        if let Some(t) = trimmed_title {
            args.extend(["--title", t]);
        }
        if let Some(b) = request.body.as_deref() {
            args.extend(["--body", b]);
        }
        match gh(&repo.dir, &args).await {
            Some((true, _, _)) => {}
            Some((false, _, stderr)) => {
                return Err(GitError::new(
                    Kind::Other,
                    format!(
                        "更新 PR 失败：{}",
                        stderr.lines().last().unwrap_or("未知错误")
                    ),
                ))
            }
            None => return Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
        }
    }

    if let Some(draft) = request.draft {
        let mut args: Vec<&str> = vec!["pr", "ready"];
        if let Some(num) = selector.as_deref() {
            args.push(num);
        }
        if draft {
            args.push("--undo");
        }
        match gh(&repo.dir, &args).await {
            Some((true, _, _)) => {}
            Some((false, _, stderr)) => {
                return Err(GitError::new(
                    Kind::Other,
                    format!(
                        "切换 PR 草稿状态失败：{}",
                        stderr.lines().last().unwrap_or("未知错误")
                    ),
                ))
            }
            None => return Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
        }
    }

    let message = match (
        trimmed_title.is_some() || request.body.is_some(),
        request.draft,
    ) {
        (false, Some(false)) => "已标记为可合并",
        (false, Some(true)) => "已转为草稿",
        _ => "已更新 PR",
    };
    Ok(message.to_string())
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct MergePullRequest {
    pub method: String,
    #[serde(default)]
    pub delete_branch: bool,
    pub number: Option<u64>,
}

enum BranchDeletePlan {
    /// 不需刪除（未要求刪除、PR 來自 fork、或來源分支即預設分支／PR 目標分支）。
    Skip,
    /// 合併成功後對確認屬於該 PR 來源倉庫的遠端刪除該分支。
    Delete { remote: String, branch: String },
    /// 無法安全刪除遠端分支，合併成功後於回傳訊息寫明原因。
    CannotDelete(String),
}

fn is_remote_ref_already_absent(stderr: &str) -> bool {
    stderr
        .to_ascii_lowercase()
        .contains("remote ref does not exist")
}

fn format_delete_branch_failure(stderr: &str) -> String {
    let classified = GitError::from_stderr(stderr);
    match classified.kind {
        Kind::Auth | Kind::Network | Kind::Locked | Kind::Timeout => classified.message,
        _ => {
            let scrubbed = super::cmd::scrub(stderr.trim());
            scrubbed
                .lines()
                .map(str::trim)
                .filter(|line| !line.is_empty() && !line.starts_with("hint:"))
                .find_map(|line| {
                    line.strip_prefix("error: ")
                        .or_else(|| line.strip_prefix("fatal: "))
                        .or_else(|| line.strip_prefix("! "))
                })
                .or_else(|| {
                    scrubbed
                        .lines()
                        .map(str::trim)
                        .find(|line| !line.is_empty() && !line.starts_with("hint:"))
                })
                .map(|line| line.chars().take(200).collect::<String>())
                .filter(|line| !line.is_empty())
                .unwrap_or_else(|| "远端拒绝删除".to_string())
        }
    }
}

async fn verify_remote_push_urls(
    dir: &Path,
    remote_name: &str,
    gh_host: Option<&str>,
    head_owner: &str,
    expected_repo: Option<&str>,
    expected_host: Option<&str>,
) -> Result<(), &'static str> {
    let Ok(out) = super::cmd::output(
        dir,
        ["remote", "get-url", "--push", "--all", "--", remote_name],
        super::cmd::Opts::read(),
    )
    .await
    else {
        return Err("无法读取远端推送地址");
    };
    if !out.success {
        return Err("无法读取远端推送地址");
    }
    let text = out.text();
    let urls: Vec<&str> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if urls.is_empty() {
        return Err("无法读取远端推送地址");
    }
    for url in urls {
        let Some((p_host, p_owner, p_repo)) = parse_github_remote(url, gh_host) else {
            return Err("远端推送地址与 PR 来源仓库不一致");
        };
        let matches = p_owner.eq_ignore_ascii_case(head_owner)
            && expected_repo.is_none_or(|er| p_repo.eq_ignore_ascii_case(er))
            && expected_host.is_none_or(|eh| p_host.eq_ignore_ascii_case(eh));
        if !matches {
            return Err("远端推送地址与 PR 来源仓库不一致");
        }
    }
    Ok(())
}

async fn plan_remote_branch_deletion(
    dir: &Path,
    selector: Option<&str>,
    gh_program: &Path,
) -> BranchDeletePlan {
    const VIEW_FIELDS: &str =
        "headRefName,baseRefName,isCrossRepository,headRepositoryOwner,headRepository,url";
    let mut view_args = vec!["pr", "view"];
    if let Some(num) = selector {
        view_args.push(num);
    }
    view_args.extend(["--json", VIEW_FIELDS]);

    let Some((true, stdout, _)) = gh_with_program(gh_program, dir, &view_args, GH_TIMEOUT).await
    else {
        return BranchDeletePlan::CannotDelete("无法确认 PR 来源分支".into());
    };
    let Ok(v) = serde_json::from_str::<Value>(&stdout) else {
        return BranchDeletePlan::CannotDelete("无法解析 PR 分支信息".into());
    };

    let Some(is_cross_repo) = v["isCrossRepository"].as_bool() else {
        return BranchDeletePlan::CannotDelete("无法确认 PR 是否来自 fork".into());
    };
    if is_cross_repo {
        return BranchDeletePlan::Skip;
    }

    let Some(head) = non_empty_str(&v["headRefName"]) else {
        return BranchDeletePlan::CannotDelete("无法确认 PR 来源分支".into());
    };
    if head == "HEAD" || head.starts_with('-') {
        return BranchDeletePlan::Skip;
    }

    let Some(head_owner) = non_empty_str(&v["headRepositoryOwner"]["login"])
        .or_else(|| non_empty_str(&v["headRepositoryOwner"]))
    else {
        return BranchDeletePlan::CannotDelete("无法确认 PR 来源仓库拥有者".into());
    };

    let gh_host = std::env::var("GH_HOST").ok();
    let pr_url_repo =
        non_empty_str(&v["url"]).and_then(|u| parse_github_pr_url(&u, gh_host.as_deref()));
    if let Some((_, ref base_owner, _)) = pr_url_repo {
        if !head_owner.eq_ignore_ascii_case(base_owner) {
            return BranchDeletePlan::Skip;
        }
    }

    let Some(base_ref) = non_empty_str(&v["baseRefName"]) else {
        return BranchDeletePlan::CannotDelete("无法确认 PR 目标分支".into());
    };
    if head == base_ref {
        return BranchDeletePlan::Skip;
    }

    let expected_repo = non_empty_str(&v["headRepository"]["name"])
        .or_else(|| pr_url_repo.as_ref().map(|(_, _, r)| r.clone()));
    let expected_host = pr_url_repo.as_ref().map(|(h, _, _)| h.as_str());

    let remotes = configured_github_remotes(dir).await;
    let mut candidate_names: Vec<String> = Vec::new();
    for (name, (r_host, r_owner, r_repo)) in &remotes {
        let matched = r_owner.eq_ignore_ascii_case(&head_owner)
            && expected_repo
                .as_deref()
                .is_none_or(|er| r_repo.eq_ignore_ascii_case(er))
            && expected_host.is_none_or(|eh| r_host.eq_ignore_ascii_case(eh));
        if matched && !candidate_names.contains(name) {
            candidate_names.push(name.clone());
        }
    }
    if candidate_names.is_empty() {
        return BranchDeletePlan::CannotDelete("本地远端与 PR 来源仓库不一致".into());
    }

    let mut remote_name = None;
    let mut push_err = "本地远端与 PR 来源仓库不一致";
    for candidate in candidate_names {
        match verify_remote_push_urls(
            dir,
            &candidate,
            gh_host.as_deref(),
            &head_owner,
            expected_repo.as_deref(),
            expected_host,
        )
        .await
        {
            Ok(()) => {
                remote_name = Some(candidate);
                break;
            }
            Err(reason) => {
                push_err = reason;
            }
        }
    }
    let Some(remote_name) = remote_name else {
        return BranchDeletePlan::CannotDelete(push_err.into());
    };

    if let Some(default_branch) = remote_default_branch(dir, &remote_name).await {
        if head == default_branch {
            return BranchDeletePlan::Skip;
        }
    }
    if let Some(repo_default) = base_name(dir).await {
        if head == repo_default {
            return BranchDeletePlan::Skip;
        }
    }

    BranchDeletePlan::Delete {
        remote: remote_name,
        branch: head,
    }
}

/// 在 worktree 安全模式下合併 PR：絕不傳 `--delete-branch` 給 `gh pr merge`（避免 gh 在子工作樹嘗試切換至主工作樹佔用的 base 分支而失敗）；
/// 若要求刪除遠端分支，先核對非 fork PR、遠端擁有者一致且非預設或目標分支，於合併成功後另以 `git push <remote> --delete` 清理。
pub async fn merge_pull(
    repo: &Repo,
    status: &Status,
    request: &MergePullRequest,
) -> Result<String, GitError> {
    merge_pull_with_program(repo, status, request, Path::new("gh")).await
}

async fn merge_pull_with_program(
    repo: &Repo,
    status: &Status,
    request: &MergePullRequest,
    gh_program: &Path,
) -> Result<String, GitError> {
    let flag = match request.method.trim() {
        "merge" => "--merge",
        "squash" => "--squash",
        "rebase" => "--rebase",
        _ => return Err(GitError::invalid("合并方式无效")),
    };
    if status.ahead > 0 {
        return Err(GitError::new(
            Kind::Other,
            "本地还有未推送的提交，请先推送更新再合并 PR",
        ));
    }
    usable_with_program(&repo.dir, gh_program)
        .await
        .map_err(GitError::invalid)?;
    let selector = request.number.map(|n| n.to_string());

    let delete_plan = if request.delete_branch {
        plan_remote_branch_deletion(&repo.dir, selector.as_deref(), gh_program).await
    } else {
        BranchDeletePlan::Skip
    };

    let mut args: Vec<&str> = vec!["pr", "merge"];
    if let Some(num) = selector.as_deref() {
        args.push(num);
    }
    args.push(flag);

    match gh_with_program(gh_program, &repo.dir, &args, GH_TIMEOUT).await {
        Some((true, _, _)) => {}
        Some((false, _, stderr)) => {
            return Err(GitError::new(
                Kind::Other,
                format!(
                    "合并 PR 失败：{}",
                    stderr.lines().last().unwrap_or("未知错误")
                ),
            ))
        }
        None => return Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
    }

    match delete_plan {
        BranchDeletePlan::Skip => Ok("已合并 PR".to_string()),
        BranchDeletePlan::CannotDelete(reason) => {
            Ok(format!("已合并 PR，未能删除远端分支：{reason}"))
        }
        BranchDeletePlan::Delete { remote, branch } => {
            match super::cmd::output(
                &repo.dir,
                ["push", &remote, "--delete", "--", &branch],
                super::cmd::Opts::network(),
            )
            .await
            {
                // 倉庫開啟「合併後自動刪除分支」時 GitHub 已先移除該分支，git 回報 remote ref does not exist 亦視為成功。
                Ok(out) if out.success || is_remote_ref_already_absent(&out.stderr) => {
                    Ok("已合并 PR".to_string())
                }
                Ok(out) => {
                    let reason = format_delete_branch_failure(&out.stderr);
                    Ok(format!("已合并 PR，未能删除远端分支：{reason}"))
                }
                Err(err) => Ok(format!("已合并 PR，未能删除远端分支：{}", err.message)),
            }
        }
    }
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct PullStateRequest {
    pub action: String,
    pub number: Option<u64>,
}

/// 關閉或重新開啟 PR。
pub async fn change_state(repo: &Repo, request: &PullStateRequest) -> Result<String, GitError> {
    let (subcmd, msg) = match request.action.trim() {
        "close" => ("close", "已关闭 PR"),
        "reopen" => ("reopen", "已重新开启 PR"),
        _ => return Err(GitError::invalid("操作无效")),
    };
    usable(&repo.dir).await.map_err(GitError::invalid)?;
    let selector = request.number.map(|n| n.to_string());
    let mut args: Vec<&str> = vec!["pr", subcmd];
    if let Some(num) = selector.as_deref() {
        args.push(num);
    }
    match gh(&repo.dir, &args).await {
        Some((true, _, _)) => Ok(msg.to_string()),
        Some((false, _, stderr)) => Err(GitError::new(
            Kind::Other,
            format!(
                "{}失败：{}",
                if subcmd == "close" {
                    "关闭 PR "
                } else {
                    "重新开启 PR "
                },
                stderr.lines().last().unwrap_or("未知错误")
            ),
        )),
        None => Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
    }
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CheckLog {
    pub name: Option<String>,
    pub run_id: String,
    pub job_id: Option<String>,
    pub log: String,
    pub truncated: bool,
}

fn is_digits_1_20(text: &str) -> bool {
    (1..=20).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_digit())
}

/// 拆解 `https://<host>/<owner>/<repo>/actions/runs/<run_id>[/job/<job_id>]`。
pub(crate) fn split_actions_run_url(
    url: &str,
) -> Option<(String, String, String, String, Option<String>)> {
    let trimmed = url.trim();
    let without_fragment = trimmed.split('#').next().unwrap_or(trimmed);
    if without_fragment.contains('?') {
        return None;
    }
    let rest = without_fragment
        .strip_prefix("https://")?
        .trim_end_matches('/');
    let parts: Vec<&str> = rest.split('/').collect();
    let (host, owner, repo, run_id, job_id) = match parts.as_slice() {
        [host, owner, repo, "actions", "runs", run_id] => (*host, *owner, *repo, *run_id, None),
        [host, owner, repo, "actions", "runs", run_id, "job", job_id] => {
            (*host, *owner, *repo, *run_id, Some(*job_id))
        }
        _ => return None,
    };
    if host.is_empty()
        || owner.is_empty()
        || repo.is_empty()
        || host.chars().any(char::is_control)
        || owner.chars().any(char::is_control)
        || repo.chars().any(char::is_control)
    {
        return None;
    }
    if !is_digits_1_20(run_id) {
        return None;
    }
    if let Some(jid) = job_id {
        if !is_digits_1_20(jid) {
            return None;
        }
    }
    Some((
        host.to_string(),
        owner.to_string(),
        repo.to_string(),
        run_id.to_string(),
        job_id.map(str::to_string),
    ))
}

/// 嚴格解析 `https://<host>/<owner>/<repo>/actions/runs/<run_id>[/job/<job_id>]`，並核對與預期倉庫一致。
#[cfg(test)]
pub(crate) fn parse_actions_run_url(
    url: &str,
    expected_host: &str,
    expected_owner: &str,
    expected_repo: &str,
) -> Option<(String, Option<String>)> {
    let (host, owner, repo, run_id, job_id) = split_actions_run_url(url)?;
    if !host.eq_ignore_ascii_case(expected_host)
        || !owner.eq_ignore_ascii_case(expected_owner)
        || !repo.eq_ignore_ascii_case(expected_repo)
    {
        return None;
    }
    Some((run_id, job_id))
}

/// 組裝傳給 `gh -R` 的倉庫識別字串（`github.com` 用 `owner/repo`，企業版主機帶 `host/owner/repo`）。
fn gh_repo_selector(host: &str, owner: &str, repo: &str) -> String {
    if host.eq_ignore_ascii_case("github.com") {
        format!("{owner}/{repo}")
    } else {
        format!("{host}/{owner}/{repo}")
    }
}

/// 剝離 ANSI 色彩與控制序列，並將 `\r\n` 正規化為 `\n`。
pub(crate) fn strip_ansi(input: &str) -> String {
    let normalized = input.replace("\r\n", "\n");
    let bytes = normalized.as_bytes();
    let mut out = String::with_capacity(normalized.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == 0x1b {
            i += 1;
            if i >= bytes.len() {
                break;
            }
            match bytes[i] {
                b'[' => {
                    i += 1;
                    while i < bytes.len() && (0x20..=0x3f).contains(&bytes[i]) {
                        i += 1;
                    }
                    if i < bytes.len() && (0x40..=0x7e).contains(&bytes[i]) {
                        i += 1;
                    }
                }
                b']' => {
                    i += 1;
                    while i < bytes.len() {
                        if bytes[i] == 0x07 {
                            i += 1;
                            break;
                        }
                        if bytes[i] == 0x1b && i + 1 < bytes.len() && bytes[i + 1] == b'\\' {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                }
                _ => {
                    // 跳過單一 ESC 控制字元（僅限 ASCII 範圍，避免切斷 UTF-8 多位元組字元）。
                    if bytes[i].is_ascii() {
                        i += 1;
                    }
                }
            }
        } else {
            let ch = normalized[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

/// 保留最後 `max_lines` 行且不超過 `max_bytes` UTF-8 位元組（確保落在合法字元邊界上）。
pub(crate) fn tail_log(cleaned: &str, max_lines: usize, max_bytes: usize) -> (String, bool) {
    let lines: Vec<&str> = cleaned.lines().collect();
    let mut truncated = false;
    let slice = if lines.len() > max_lines {
        truncated = true;
        &lines[lines.len() - max_lines..]
    } else {
        &lines[..]
    };
    let joined = slice.join("\n");
    if joined.len() <= max_bytes {
        return (joined, truncated);
    }
    truncated = true;
    let mut start = joined.len() - max_bytes;
    while start < joined.len() && !joined.is_char_boundary(start) {
        start += 1;
    }
    (joined[start..].to_string(), truncated)
}

/// 讀取 PR 所在倉庫或任一已設定 GitHub 遠端對應的 GitHub Actions run／job 失敗日誌（空白時退回完整摘要輸出）。
pub async fn check_log(repo: &Repo, url: &str, name: Option<String>) -> Result<CheckLog, GitError> {
    check_log_with_program(repo, url, name, Path::new("gh")).await
}

async fn check_log_with_program(
    repo: &Repo,
    url: &str,
    name: Option<String>,
    gh_program: &Path,
) -> Result<CheckLog, GitError> {
    const URL_ERROR: &str = "仅支持读取当前仓库或所属 PR 仓库的 GitHub Actions 失败日志";
    let (url_host, url_owner, url_repo, run_id, job_id) =
        split_actions_run_url(url).ok_or_else(|| GitError::invalid(URL_ERROR))?;

    let configured = configured_github_remotes(&repo.dir).await;
    if configured.is_empty() {
        return Err(GitError::invalid("远程仓库不在 GitHub"));
    }
    usable_with_program(&repo.dir, gh_program)
        .await
        .map_err(GitError::invalid)?;

    let matches_repo = |(h, o, r): &(String, String, String)| {
        h.eq_ignore_ascii_case(&url_host)
            && o.eq_ignore_ascii_case(&url_owner)
            && r.eq_ignore_ascii_case(&url_repo)
    };

    let mut matched = configured
        .into_iter()
        .map(|(_, parsed)| parsed)
        .find(matches_repo);

    if matched.is_none() {
        let gh_host = std::env::var("GH_HOST").ok();
        if let Some((true, stdout, _)) = gh_with_program(
            gh_program,
            &repo.dir,
            &["pr", "view", "--json", "url"],
            GH_TIMEOUT,
        )
        .await
        {
            if let Some(pr_repo) = serde_json::from_str::<Value>(&stdout)
                .ok()
                .and_then(|v| non_empty_str(&v["url"]))
                .and_then(|pr_url| parse_github_pr_url(&pr_url, gh_host.as_deref()))
            {
                if matches_repo(&pr_repo) {
                    matched = Some(pr_repo);
                }
            }
        }
    }

    let (target_host, target_owner, target_repo) =
        matched.ok_or_else(|| GitError::invalid(URL_ERROR))?;
    let repo_flag = gh_repo_selector(&target_host, &target_owner, &target_repo);

    let mut failed_args: Vec<&str> = vec!["run", "view", &run_id, "-R", &repo_flag];
    if let Some(jid) = job_id.as_deref() {
        failed_args.extend(["--job", jid]);
    }
    failed_args.push("--log-failed");

    let primary = gh_with_program(gh_program, &repo.dir, &failed_args, GH_TIMEOUT).await;
    let raw_output = match primary {
        Some((true, stdout, _)) if !stdout.trim().is_empty() => stdout,
        None => return Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
        _ => {
            let mut fallback_args: Vec<&str> = vec!["run", "view", &run_id, "-R", &repo_flag];
            if let Some(jid) = job_id.as_deref() {
                fallback_args.extend(["--job", jid]);
            }
            match gh_with_program(gh_program, &repo.dir, &fallback_args, GH_TIMEOUT).await {
                Some((true, stdout, _)) => stdout,
                Some((false, _, stderr)) => {
                    return Err(GitError::new(
                        Kind::Other,
                        format!(
                            "读取 Actions 日志失败：{}",
                            stderr.lines().last().unwrap_or("未知错误")
                        ),
                    ))
                }
                None => return Err(GitError::invalid("服务器上没有 gh（GitHub CLI）")),
            }
        }
    };

    let stripped = strip_ansi(&raw_output);
    let (log, truncated) = tail_log(&stripped, CHECK_LOG_MAX_LINES, CHECK_LOG_MAX_BYTES);
    Ok(CheckLog {
        name: name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty()),
        run_id,
        job_id,
        log,
        truncated,
    })
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct IssueLabel {
    pub name: String,
    pub color: String,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct IssueItem {
    pub number: u64,
    pub title: String,
    pub body: String,
    pub url: String,
    pub state: String,
    pub labels: Vec<IssueLabel>,
    pub author: String,
    pub updated_at: String,
}

#[derive(Serialize, Debug, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct IssuesResponse {
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub issues: Vec<IssueItem>,
}

pub fn parse_issues(value: &Value) -> Vec<IssueItem> {
    let Some(items) = value.as_array() else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            let number = item["number"].as_u64()?;
            let labels = item["labels"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|label| {
                            let name = label["name"].as_str()?.trim();
                            if name.is_empty() {
                                return None;
                            }
                            Some(IssueLabel {
                                name: name.to_string(),
                                color: label["color"].as_str().unwrap_or_default().to_string(),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            let author = item["author"]["login"]
                .as_str()
                .or_else(|| item["author"].as_str())
                .unwrap_or_default()
                .to_string();
            Some(IssueItem {
                number,
                title: item["title"].as_str().unwrap_or_default().to_string(),
                body: item["body"].as_str().unwrap_or_default().to_string(),
                url: item["url"].as_str().unwrap_or_default().to_string(),
                state: item["state"].as_str().unwrap_or_default().to_string(),
                labels,
                author,
                updated_at: item["updatedAt"].as_str().unwrap_or_default().to_string(),
            })
        })
        .collect()
}

/// 列出專案對應 GitHub 倉庫的 Issues；`gh` 未安裝、未登入或非 GitHub 倉庫時回 `available: false` 與原因。
pub async fn list_issues(
    project_dir: &Path,
    state: &str,
    search: Option<&str>,
    limit: usize,
) -> Result<IssuesResponse, GitError> {
    let run_gh = |dir: PathBuf, args: Vec<String>| async move {
        let refs: Vec<&str> = args.iter().map(String::as_str).collect();
        gh_with_timeout(&dir, &refs, GH_ISSUES_TIMEOUT).await
    };
    if let Err(reason) = usable_with(project_dir, run_gh).await {
        return Ok(IssuesResponse {
            available: false,
            reason: Some(reason),
            issues: Vec::new(),
        });
    }
    let limit_str = limit.to_string();
    let mut args: Vec<&str> = vec![
        "issue",
        "list",
        "--state",
        state,
        "--limit",
        &limit_str,
        "--json",
        "number,title,body,url,state,labels,author,updatedAt",
    ];
    let trimmed_q = search.map(str::trim).filter(|q| !q.is_empty());
    if let Some(q) = trimmed_q {
        args.extend(["--search", q]);
    }
    match gh_with_timeout(project_dir, &args, GH_ISSUES_TIMEOUT).await {
        Some((true, stdout, _)) => {
            let parsed: Value = serde_json::from_str(&stdout).map_err(|err| {
                GitError::new(Kind::Other, format!("解析 Issues 列表失败：{err}"))
            })?;
            Ok(IssuesResponse {
                available: true,
                reason: None,
                issues: parse_issues(&parsed),
            })
        }
        Some((false, _, stderr)) => Err(GitError::new(
            Kind::Other,
            format!(
                "读取 GitHub Issues 失败：{}",
                stderr.lines().last().unwrap_or("未知错误")
            ),
        )),
        None => Ok(IssuesResponse {
            available: false,
            reason: Some("服务器上没有 gh（GitHub CLI）".into()),
            issues: Vec::new(),
        }),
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
        let (dir, wt_base) = tokio::task::spawn_blocking({
            let (state, session) = (std::sync::Arc::clone(&state), session.clone());
            move || {
                let dir = state.sessions.work_dir(&session).ok().flatten();
                let wt_base = state
                    .sessions
                    .live
                    .lock()
                    .unwrap()
                    .get(&session)
                    .map(|rt| rt.info.lock().unwrap().clone())
                    .or_else(|| state.store.session(&session).ok())
                    .and_then(|info| info.worktree)
                    .filter(crate::worktree::Worktree::live)
                    .map(|wt| wt.base);
                (dir, wt_base)
            }
        })
        .await
        .unwrap_or((None, None));
        let next_wait = if let Some(dir) = dir {
            if let Ok(repo) = Repo::open(&dir).await {
                if let Ok(status) = super::status(&repo.dir).await {
                    let mut current = info_for_session(&repo, &status, wt_base.as_deref()).await;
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

    #[test]
    fn parses_extended_pull_fields_github_remotes_actions_urls_ansi_and_issues() {
        // 1. Pull 新欄位與舊版省略欄位的相容性。
        let rich = json!({
            "number": 88,
            "title": "支持 worktree 依赖共享",
            "body": "## 改动\n- 共享 node_modules",
            "url": "https://github.com/tapaixx/Tap-Code/pull/88",
            "state": "OPEN",
            "isDraft": true,
            "reviewDecision": "APPROVED",
            "baseRefName": "develop",
            "headRefName": "tap/wt-88",
            "mergeStateStatus": "CLEAN",
            "statusCheckRollup": []
        });
        let pull = parse_pull(&rich).unwrap();
        assert_eq!(pull.body, "## 改动\n- 共享 node_modules");
        assert_eq!(pull.base_ref.as_deref(), Some("develop"));
        assert_eq!(pull.head_ref.as_deref(), Some("tap/wt-88"));
        assert_eq!(pull.merge_state.as_deref(), Some("CLEAN"));
        assert!(pull.draft);

        // 2. GitHub 遠端網址（含 SSH 別名與 GH_HOST）。
        assert_eq!(
            parse_github_remote("https://github.com/Owner/Repo.git", None),
            Some(("github.com".into(), "Owner".into(), "Repo".into()))
        );
        assert_eq!(
            parse_github_remote("git@github.com-work:Owner/Repo.git", None),
            Some(("github.com".into(), "Owner".into(), "Repo".into()))
        );
        assert_eq!(
            parse_github_remote("git@github-personal:Owner/Repo", None),
            Some(("github.com".into(), "Owner".into(), "Repo".into()))
        );
        assert_eq!(
            parse_github_remote(
                "ssh://git@ghe.corp.internal:2222/Team/App.git",
                Some("ghe.corp.internal")
            ),
            Some(("ghe.corp.internal".into(), "Team".into(), "App".into()))
        );
        assert_eq!(
            parse_github_remote("https://gitlab.com/Owner/Repo.git", None),
            None
        );

        // 3. Actions URL 嚴格核對（拒絕跨倉庫與非 Actions 路徑）。
        assert_eq!(
            parse_actions_run_url(
                "https://github.com/owner/repo/actions/runs/123456/job/7890#step:3:1",
                "github.com",
                "Owner",
                "Repo"
            ),
            Some(("123456".into(), Some("7890".into())))
        );
        assert_eq!(
            parse_actions_run_url(
                "https://github.com/Owner/Repo/actions/runs/123456",
                "github.com",
                "Owner",
                "Repo"
            ),
            Some(("123456".into(), None))
        );
        assert_eq!(
            parse_actions_run_url(
                "https://github.com/Other/Repo/actions/runs/123456",
                "github.com",
                "Owner",
                "Repo"
            ),
            None
        );
        assert_eq!(
            parse_actions_run_url(
                "https://github.com/Owner/Repo/pull/12",
                "github.com",
                "Owner",
                "Repo"
            ),
            None
        );

        // 4. ANSI 剝離與 UTF-8 字元邊界安全截斷。
        let ansi = "\x1b[31merror[E0308]\x1b[0m: 类型不匹配\r\n\x1b]0;title\x07第二行";
        assert_eq!(strip_ansi(ansi), "error[E0308]: 类型不匹配\n第二行");

        let many_lines = (1..=250)
            .map(|i| format!("第 {i} 行日志"))
            .collect::<Vec<_>>()
            .join("\n");
        let (tailed, trunc_lines) = tail_log(&many_lines, 200, 16_384);
        assert!(trunc_lines);
        assert_eq!(tailed.lines().count(), 200);
        assert!(tailed.starts_with("第 51 行日志\n"));

        let huge_cjk = "错".repeat(8000); // 24000 bytes UTF-8
        let (tailed_bytes, trunc_bytes) = tail_log(&huge_cjk, 200, 16_384);
        assert!(trunc_bytes);
        assert!(tailed_bytes.len() <= 16_384);
        assert_eq!(tailed_bytes.len() % 3, 0);

        // 5. GitHub Issues JSON 解析。
        let issues = parse_issues(&json!([
            {
                "number": 42,
                "title": "修复登录超时",
                "body": "复现步骤…",
                "url": "https://github.com/Owner/Repo/issues/42",
                "state": "OPEN",
                "labels": [{"name": "bug", "color": "d73a4a"}],
                "author": {"login": "octocat"},
                "updatedAt": "2026-12-29T10:00:00Z"
            }
        ]));
        assert_eq!(issues.len(), 1);
        assert_eq!(issues[0].number, 42);
        assert_eq!(issues[0].author, "octocat");
        assert_eq!(issues[0].labels[0].name, "bug");
        assert_eq!(issues[0].labels[0].color, "d73a4a");
    }

    #[cfg(unix)]
    fn write_fake_gh(path: &Path, body: &str) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(path, body).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[tokio::test]
    async fn unpushed_local_branches_are_never_used_as_pr_targets() {
        let (dir, _) = make_synced_repo("https://github.com/Owner/Repo.git");
        let path = dir.path();

        // 建立已推送到遠端的 develop 分支，以及僅存在於本機、尚未推送的 local-only 分支。
        git_sync(path, &["checkout", "-b", "develop"]);
        std::fs::write(path.join("dev.txt"), "dev\n").unwrap();
        git_sync(path, &["add", "dev.txt"]);
        git_sync(path, &["commit", "-m", "develop commit"]);
        let dev_sha = git_sync(path, &["rev-parse", "HEAD"]);
        git_sync(
            path,
            &["update-ref", "refs/remotes/origin/develop", &dev_sha],
        );

        git_sync(path, &["checkout", "-b", "local-only", "main"]);
        std::fs::write(path.join("local.txt"), "unpushed\n").unwrap();
        git_sync(path, &["add", "local.txt"]);
        git_sync(path, &["commit", "-m", "local only commit"]);

        git_sync(path, &["checkout", "-b", "tap/feature", "local-only"]);
        std::fs::write(path.join("feat.txt"), "feature\n").unwrap();
        git_sync(path, &["add", "feat.txt"]);
        git_sync(path, &["commit", "-m", "feature commit"]);

        assert!(branch_ref_exists(path, "main").await);
        assert!(branch_ref_exists(path, "develop").await);
        assert!(!branch_ref_exists(path, "local-only").await);
        assert!(!branch_ref_exists(path, "HEAD").await);

        assert_eq!(
            valid_base_branch(path, Some("develop"), Some("tap/feature")).await,
            Some("develop".into())
        );
        assert_eq!(
            valid_base_branch(path, Some("local-only"), Some("tap/feature")).await,
            None
        );

        let candidates = candidate_base_branches(path, Some("tap/feature")).await;
        assert!(candidates.contains(&"main".to_string()), "{candidates:?}");
        assert!(
            candidates.contains(&"develop".to_string()),
            "{candidates:?}"
        );
        assert!(
            !candidates.contains(&"local-only".to_string()),
            "未推送的本機分支不得出現在候選目標清單：{candidates:?}"
        );

        let repo = Repo::open(path).await.unwrap();
        let status = crate::git::status(path).await.unwrap();

        // worktree.base 與查詢參數均指向未推送本機分支時，prefill 與 info 皆退回倉庫預設分支 main。
        let prefill_res = prefill(
            &repo,
            &status,
            Some("local-only"),
            Some("local-only"),
            Some("测试功能"),
        )
        .await
        .unwrap();
        assert_eq!(prefill_res.base, "main");
        assert!(!prefill_res.bases.contains(&"local-only".to_string()));

        let pull_info = info_with_base(
            &repo,
            &status,
            Some("local-only"),
            |_dir, args| async move {
                if args == ["auth", "token"] {
                    return Some((true, "tok".into(), String::new()));
                }
                if args.first().map(String::as_str) == Some("pr") {
                    return Some((false, String::new(), "no pull requests".into()));
                }
                Some((true, "[]".into(), String::new()))
            },
        )
        .await;
        assert_eq!(pull_info.base.as_deref(), Some("main"));
        assert_eq!(pull_info.default_base.as_deref(), Some("main"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn merge_pull_skips_fork_and_protected_branches_and_reports_delete_failures() {
        let scratch = tempfile::tempdir().unwrap();
        let bare = scratch.path().join("remote.git");
        let other_bare = scratch.path().join("other-remote.git");
        let work = scratch.path().join("work");
        let state_file = scratch.path().join("pr_view.json");
        let gh_bin = scratch.path().join("fake-gh");
        let ssh_bin = scratch.path().join("fake-ssh");
        std::fs::create_dir_all(&bare).unwrap();
        std::fs::create_dir_all(&other_bare).unwrap();
        std::fs::create_dir_all(&work).unwrap();

        git_sync(&bare, &["init", "--bare"]);
        git_sync(&other_bare, &["init", "--bare"]);
        write_fake_gh(
            &ssh_bin,
            &format!(
                "#!/bin/sh\nset -eu\nshift\ncmd=$(printf '%s' \"$1\" | cut -d' ' -f1)\ncase \"$1\" in\n  *Upstream/Repo.git*) exec \"$cmd\" '{}' ;;\n  *) exec \"$cmd\" '{}' ;;\nesac\n",
                bare.to_str().unwrap(),
                other_bare.to_str().unwrap()
            ),
        );

        git_sync(&work, &["init", "-b", "main"]);
        git_sync(
            &work,
            &["config", "core.sshCommand", ssh_bin.to_str().unwrap()],
        );
        git_sync(
            &work,
            &[
                "remote",
                "add",
                "origin",
                "git@github.com:Upstream/Repo.git",
            ],
        );
        std::fs::write(work.join("README.md"), "init\n").unwrap();
        git_sync(&work, &["add", "README.md"]);
        git_sync(&work, &["commit", "-m", "init"]);
        git_sync(&work, &["push", "-u", "origin", "main"]);
        git_sync(
            &other_bare,
            &[
                "fetch",
                bare.to_str().unwrap(),
                "+refs/heads/*:refs/heads/*",
            ],
        );
        git_sync(
            &work,
            &[
                "symbolic-ref",
                "refs/remotes/origin/HEAD",
                "refs/remotes/origin/main",
            ],
        );

        // 在上游遠端建立與 fork 同名的分支 shared-branch、目標分支 develop、可刪除分支 tap/clean-me 與受保護分支 tap/hook-protected。
        for br in [
            "shared-branch",
            "develop",
            "tap/clean-me",
            "tap/hook-protected",
        ] {
            git_sync(&work, &["checkout", "-b", br, "main"]);
            std::fs::write(work.join(format!("{}.txt", br.replace('/', "_"))), br).unwrap();
            git_sync(&work, &["add", "."]);
            git_sync(&work, &["commit", "-m", br]);
            git_sync(&work, &["push", "-u", "origin", br]);
        }
        git_sync(
            &other_bare,
            &[
                "fetch",
                bare.to_str().unwrap(),
                "+refs/heads/*:refs/heads/*",
            ],
        );

        write_fake_gh(
            &gh_bin,
            &format!(
                "#!/bin/sh\nset -eu\nif [ \"${{1:-}}\" = \"auth\" ]; then echo tok; exit 0; fi\nif [ \"${{1:-}}\" = \"pr\" ] && [ \"${{2:-}}\" = \"view\" ]; then cat '{}'; exit 0; fi\nif [ \"${{1:-}}\" = \"pr\" ] && [ \"${{2:-}}\" = \"merge\" ]; then exit 0; fi\nexit 1\n",
                state_file.to_str().unwrap()
            ),
        );

        let repo = Repo::open(&work).await.unwrap();
        let status = crate::git::status(&work).await.unwrap();
        let req = MergePullRequest {
            method: "squash".into(),
            delete_branch: true,
            number: Some(12),
        };

        // 1. 來自 fork 的 PR（isCrossRepository = true）：不得刪除上游同名分支 shared-branch。
        std::fs::write(
            &state_file,
            json!({
                "headRefName": "shared-branch",
                "baseRefName": "main",
                "isCrossRepository": true,
                "headRepositoryOwner": {"login": "ForkContributor"},
                "headRepository": {"name": "Repo"},
                "url": "https://github.com/Upstream/Repo/pull/12"
            })
            .to_string(),
        )
        .unwrap();
        let msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert_eq!(msg, "已合并 PR");
        assert!(
            !git_sync(&bare, &["branch", "--list", "shared-branch"]).is_empty(),
            "fork PR 不得刪除上游同名分支"
        );

        // 2. headRepositoryOwner 與本地遠端不一致：不得刪除上游同名分支。
        std::fs::write(
            &state_file,
            json!({
                "headRefName": "shared-branch",
                "baseRefName": "main",
                "isCrossRepository": false,
                "headRepositoryOwner": {"login": "OtherOwner"},
                "headRepository": {"name": "Repo"}
            })
            .to_string(),
        )
        .unwrap();
        let mismatch_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert!(
            mismatch_msg.starts_with("已合并 PR，未能删除远端分支："),
            "{mismatch_msg}"
        );
        assert!(!git_sync(&bare, &["branch", "--list", "shared-branch"]).is_empty());

        // 3. 預設分支（main）與 PR 目標分支（develop）均不得被刪除。
        for (head, base) in [("main", "develop"), ("develop", "develop")] {
            std::fs::write(
                &state_file,
                json!({
                    "headRefName": head,
                    "baseRefName": base,
                    "isCrossRepository": false,
                    "headRepositoryOwner": {"login": "Upstream"},
                    "headRepository": {"name": "Repo"},
                    "url": "https://github.com/Upstream/Repo/pull/12"
                })
                .to_string(),
            )
            .unwrap();
            let protected_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
                .await
                .unwrap();
            assert_eq!(protected_msg, "已合并 PR");
            assert!(!git_sync(&bare, &["branch", "--list", head]).is_empty());
        }

        // 4. 屬於同一來源倉庫的一般功能分支 tap/clean-me：正常刪除遠端分支。
        std::fs::write(
            &state_file,
            json!({
                "headRefName": "tap/clean-me",
                "baseRefName": "main",
                "isCrossRepository": false,
                "headRepositoryOwner": {"login": "Upstream"},
                "headRepository": {"name": "Repo"},
                "url": "https://github.com/Upstream/Repo/pull/12"
            })
            .to_string(),
        )
        .unwrap();
        let ok_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert_eq!(ok_msg, "已合并 PR");
        assert!(git_sync(&bare, &["branch", "--list", "tap/clean-me"]).is_empty());

        // 5. 倉庫開啟「合併後自動刪除分支」時，遠端分支已不存在（remote ref does not exist）：應直接回傳「已合并 PR」。
        let already_deleted_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert_eq!(
            already_deleted_msg, "已合并 PR",
            "遠端分支已先被自動刪除時應回傳已合并 PR"
        );

        // 6. 遠端 url 指向 PR 來源倉庫，但 pushurl（或其中一個額外推送網址）指向其他倉庫時：不得刪除並寫明原因。
        git_sync(
            &work,
            &[
                "remote",
                "set-url",
                "--push",
                "origin",
                "git@github.com:ForkContributor/Repo.git",
            ],
        );
        std::fs::write(
            &state_file,
            json!({
                "headRefName": "shared-branch",
                "baseRefName": "main",
                "isCrossRepository": false,
                "headRepositoryOwner": {"login": "Upstream"},
                "headRepository": {"name": "Repo"},
                "url": "https://github.com/Upstream/Repo/pull/12"
            })
            .to_string(),
        )
        .unwrap();
        let pushurl_mismatch_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert!(
            pushurl_mismatch_msg.contains("未能删除远端分支")
                && pushurl_mismatch_msg.contains("远端推送地址与 PR 来源仓库不一致"),
            "{pushurl_mismatch_msg}"
        );
        assert!(
            !git_sync(&other_bare, &["branch", "--list", "shared-branch"]).is_empty(),
            "pushurl 指向其他倉庫時不得誤刪對方的同名分支"
        );

        // 多筆 --push 網址中有一筆屬於 Upstream/Repo、另一筆屬於 MirrorOrg/Repo 時，同樣拒絕刪除。
        git_sync(
            &work,
            &[
                "remote",
                "set-url",
                "--push",
                "origin",
                "git@github.com:Upstream/Repo.git",
            ],
        );
        git_sync(
            &work,
            &[
                "remote",
                "set-url",
                "--add",
                "--push",
                "origin",
                "git@github.com:MirrorOrg/Repo.git",
            ],
        );
        let multi_push_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert!(
            multi_push_msg.contains("远端推送地址与 PR 来源仓库不一致"),
            "{multi_push_msg}"
        );
        assert!(!git_sync(&bare, &["branch", "--list", "shared-branch"]).is_empty());
        assert!(!git_sync(&other_bare, &["branch", "--list", "shared-branch"]).is_empty());

        // 恢復單一正確推送網址後，若遠端拒絕刪除（例如受保護分支 pre-receive hook 攔下），仍回傳合併成功並附原因。
        git_sync(&work, &["config", "--unset-all", "remote.origin.pushurl"]);
        let hook_path = bare.join("hooks/pre-receive");
        write_fake_gh(
            &hook_path,
            "#!/bin/sh\necho 'protected branch hook declined' >&2\nexit 1\n",
        );
        std::fs::write(
            &state_file,
            json!({
                "headRefName": "tap/hook-protected",
                "baseRefName": "main",
                "isCrossRepository": false,
                "headRepositoryOwner": {"login": "Upstream"},
                "headRepository": {"name": "Repo"},
                "url": "https://github.com/Upstream/Repo/pull/12"
            })
            .to_string(),
        )
        .unwrap();
        let fail_delete_msg = merge_pull_with_program(&repo, &status, &req, &gh_bin)
            .await
            .unwrap();
        assert!(
            fail_delete_msg.starts_with("已合并 PR，未能删除远端分支："),
            "{fail_delete_msg}"
        );
        assert!(!git_sync(&bare, &["branch", "--list", "tap/hook-protected"]).is_empty());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn check_log_allows_pr_repo_and_configured_github_remotes_and_rejects_others() {
        let scratch = tempfile::tempdir().unwrap();
        let work = scratch.path().join("fork-clone");
        let gh_log = scratch.path().join("gh.log");
        let gh_bin = scratch.path().join("fake-gh");
        std::fs::create_dir_all(&work).unwrap();
        std::fs::write(&gh_log, "").unwrap();

        // 本地只有 origin = ForkUser/Repo，尚未加 upstream 遠端；但目前分支的 PR 位於 Upstream/Repo。
        git_sync(&work, &["init", "-b", "feat-fork"]);
        git_sync(
            &work,
            &[
                "remote",
                "add",
                "origin",
                "https://github.com/ForkUser/Repo.git",
            ],
        );
        std::fs::write(work.join("a.txt"), "1\n").unwrap();
        git_sync(&work, &["add", "a.txt"]);
        git_sync(&work, &["commit", "-m", "fork commit"]);

        write_fake_gh(
            &gh_bin,
            &format!(
                "#!/bin/sh\nset -eu\nprintf '%s\\n' \"$*\" >> '{}'\nif [ \"${{1:-}}\" = \"auth\" ]; then echo tok; exit 0; fi\nif [ \"${{1:-}}\" = \"pr\" ] && [ \"${{2:-}}\" = \"view\" ]; then echo '{{\"url\":\"https://github.com/Upstream/Repo/pull/99\"}}'; exit 0; fi\nif [ \"${{1:-}}\" = \"run\" ] && [ \"${{2:-}}\" = \"view\" ]; then printf '\\033[31mFAIL\\033[0m from %s\\n' \"$*\"; exit 0; fi\nexit 1\n",
                gh_log.to_str().unwrap()
            ),
        );

        let repo = Repo::open(&work).await.unwrap();

        // 1. 透過 PR 所在倉庫（Upstream/Repo）核對通過，並帶 `-R Upstream/Repo` 呼叫 gh run view。
        let upstream_log = check_log_with_program(
            &repo,
            "https://github.com/Upstream/Repo/actions/runs/888999/job/111222",
            Some("CI / test".into()),
            &gh_bin,
        )
        .await
        .unwrap();
        assert_eq!(upstream_log.run_id, "888999");
        assert_eq!(upstream_log.job_id.as_deref(), Some("111222"));
        assert!(upstream_log
            .log
            .contains("run view 888999 -R Upstream/Repo --job 111222 --log-failed"));

        // 2. 新增另一個已配置的 GitHub 遠端 mirror = MirrorOrg/Repo，亦允許讀取並帶 `-R MirrorOrg/Repo`。
        git_sync(
            &work,
            &[
                "remote",
                "add",
                "mirror",
                "https://github.com/MirrorOrg/Repo.git",
            ],
        );
        let mirror_log = check_log_with_program(
            &repo,
            "https://github.com/MirrorOrg/Repo/actions/runs/333444",
            None,
            &gh_bin,
        )
        .await
        .unwrap();
        assert_eq!(mirror_log.run_id, "333444");
        assert!(mirror_log
            .log
            .contains("run view 333444 -R MirrorOrg/Repo --log-failed"));

        // 3. 不屬於 PR 所在倉庫或任何已配置遠端的第三方網址必須拒絕，且不得呼叫 gh run view。
        let err = check_log_with_program(
            &repo,
            "https://github.com/UnrelatedOrg/OtherRepo/actions/runs/555666",
            None,
            &gh_bin,
        )
        .await
        .unwrap_err();
        assert_eq!(err.kind, Kind::Invalid);
        let invocations = std::fs::read_to_string(&gh_log).unwrap();
        assert!(!invocations.contains("555666"), "{invocations}");
    }
}
