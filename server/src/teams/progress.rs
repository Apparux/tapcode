//! 統籌按需查看成員進度（`team progress`）與成員完成回報的工作樹乾淨度核對。
//!
//! 鎖紀律：
//! - 只在極短的讀取區段內擷取資料庫與記憶體快照，絕不在持有團隊鎖（`locks.slow`／`locks.write`）
//!   或 SQLite 鎖（`store.0`）期間執行 `git` 子程序或讀取對話紀錄檔案；
//! - 資料僅取自既有時間線、記憶體狀態與唯讀 `git` 查詢，不讀終端畫面緩衝區，並遮蔽憑據與環境變數賦值。

use super::*;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// 指定單一成員或單一任務時，最近一則回覆顯示的字元上限。
pub(super) const PROGRESS_REPLY_MAX_CHARS: usize = 1_500;
/// 列出全部進行中任務時，單筆最近回覆的精簡字元上限（確保每位成員不超過 6 行）。
const COMPACT_REPLY_MAX_CHARS: usize = 120;
/// 單筆進度摘要的單行字元上限。
const PROGRESS_ITEM_MAX_CHARS: usize = 120;
/// `team progress` 唯讀 git 查詢的總逾時上限。
const PROGRESS_GIT_TIMEOUT: Duration = Duration::from_secs(5);
/// `team report --status done` 工作樹核對的 git 總逾時上限（10 秒）。
pub(super) const WORKTREE_CHECK_TIMEOUT: Duration = Duration::from_secs(10);
/// 工作樹不乾淨時退回訊息最多列出的檔案數。
const DIRTY_FILES_LIST_LIMIT: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum WorktreeCheckOutcome {
    /// 工作樹乾淨、找不到對應的非主目錄工作樹，或無須核對。
    CleanOrSkipped,
    /// 工作樹有未提交檔案，但成員已透過 `--allow-dirty` 說明原因。
    AllowedDirty { reason: String },
    /// `git` 逾時（超過 10 秒）或執行失敗：不阻擋回報，於結論註明「未核对工作树」。
    Unverified,
}

#[derive(Debug)]
struct GitOutput {
    success: bool,
    stdout: Vec<u8>,
}

/// 在剩餘時間上限內執行唯讀 `git` 命令；逾時立即結束子程序群組並回傳 `None`，避免卡住呼叫方。
fn run_git_until(
    git_bin: &Path,
    cwd: &Path,
    args: &[&str],
    deadline: Instant,
) -> Option<GitOutput> {
    let now_inst = Instant::now();
    if now_inst >= deadline {
        return None;
    }
    let mut cmd = Command::new(git_bin);
    cmd.arg("--no-optional-locks")
        .args(args)
        .current_dir(cwd)
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    let mut child = cmd.spawn().ok()?;
    let mut stdout_pipe = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout_pipe.read_to_end(&mut buf);
        buf
    });
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {
                if Instant::now() >= deadline {
                    #[cfg(unix)]
                    unsafe {
                        libc::kill(-(child.id() as i32), libc::SIGKILL);
                    }
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(15));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let stdout = reader.join().unwrap_or_default();
    status.map(|st| GitOutput {
        success: st.success(),
        stdout,
    })
}

fn canonical_or_normalized(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| {
        let mut out = PathBuf::new();
        for comp in path.components() {
            out.push(comp);
        }
        out
    })
}

#[derive(Debug, Clone)]
struct PorcelainWorktree {
    path: PathBuf,
    head: Option<String>,
}

/// 解析 `git worktree list --porcelain` 輸出（第一筆固定為 Git 主工作樹）。
fn parse_porcelain_worktrees(raw: &str) -> Vec<PorcelainWorktree> {
    let mut list = Vec::new();
    let mut current_path: Option<PathBuf> = None;
    let mut current_head: Option<String> = None;
    for line in raw.lines() {
        let line = line.trim_end_matches('\r');
        if line.is_empty() {
            if let Some(path) = current_path.take() {
                list.push(PorcelainWorktree {
                    path,
                    head: current_head.take(),
                });
            }
            current_head = None;
            continue;
        }
        if let Some(rest) = line.strip_prefix("worktree ") {
            if let Some(path) = current_path.take() {
                list.push(PorcelainWorktree {
                    path,
                    head: current_head.take(),
                });
            }
            current_path = Some(PathBuf::from(rest));
            current_head = None;
        } else if let Some(rest) = line.strip_prefix("HEAD ") {
            current_head = Some(rest.trim().to_ascii_lowercase());
        }
    }
    if let Some(path) = current_path {
        list.push(PorcelainWorktree {
            path,
            head: current_head,
        });
    }
    list
}

/// 解析 `git -c core.quotepath=false status --porcelain=v1 -z --untracked-files=normal` 的檔案清單。
pub(super) fn parse_porcelain_z_paths(raw: &[u8]) -> Vec<String> {
    let mut files = Vec::new();
    let mut parts = raw.split(|&b| b == 0);
    while let Some(entry) = parts.next() {
        if entry.len() < 4 {
            continue;
        }
        let x = entry[0];
        let path_bytes = &entry[3..];
        if matches!(x, b'R' | b'C') {
            // porcelain v1 -z 中改名或複製緊接著舊路徑（第二個 NUL 欄位），消耗掉以免多算一筆。
            let _ = parts.next();
        }
        let name = String::from_utf8_lossy(path_bytes).trim().to_string();
        if !name.is_empty() {
            files.push(name);
        }
    }
    files
}

/// 成員 `team report --status done` 時核對所報提交對應的工作樹是否乾淨（排除專案主目錄）。
/// 呼叫前不得持有任何團隊鎖或資料庫鎖。
pub(super) fn verify_done_worktree_cleanliness(
    work_dir: &Path,
    project_main_dir: &Path,
    resolved_full_commits: &[String],
    allow_dirty: Option<&str>,
) -> Result<WorktreeCheckOutcome> {
    verify_done_worktree_cleanliness_with(
        Path::new("git"),
        WORKTREE_CHECK_TIMEOUT,
        work_dir,
        project_main_dir,
        resolved_full_commits,
        allow_dirty,
    )
}

pub(super) fn verify_done_worktree_cleanliness_with(
    git_bin: &Path,
    timeout: Duration,
    work_dir: &Path,
    project_main_dir: &Path,
    resolved_full_commits: &[String],
    allow_dirty: Option<&str>,
) -> Result<WorktreeCheckOutcome> {
    if resolved_full_commits.is_empty() {
        return Ok(WorktreeCheckOutcome::CleanOrSkipped);
    }
    let deadline = Instant::now() + timeout;
    let Some(wt_out) = run_git_until(
        git_bin,
        work_dir,
        &["worktree", "list", "--porcelain"],
        deadline,
    )
    .filter(|o| o.success) else {
        return Ok(WorktreeCheckOutcome::Unverified);
    };
    let raw_wt = String::from_utf8_lossy(&wt_out.stdout);
    let worktrees = parse_porcelain_worktrees(&raw_wt);
    if worktrees.is_empty() {
        return Ok(WorktreeCheckOutcome::CleanOrSkipped);
    }

    let main_project_canon = canonical_or_normalized(project_main_dir);
    let wanted_heads: HashSet<String> = resolved_full_commits
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .collect();

    let mut matched_dirs = Vec::new();
    for (idx, wt) in worktrees.into_iter().enumerate() {
        // 第一筆為 Git 主工作樹（主目錄）；另明確比對專案主目錄，兩者一律排除。
        if idx == 0 {
            continue;
        }
        let wt_canon = canonical_or_normalized(&wt.path);
        if wt_canon == main_project_canon {
            continue;
        }
        if wt
            .head
            .as_deref()
            .is_some_and(|head| wanted_heads.contains(head))
            && wt.path.is_dir()
        {
            matched_dirs.push(wt.path);
        }
    }

    if matched_dirs.is_empty() {
        return Ok(match allow_dirty {
            Some(reason) => WorktreeCheckOutcome::AllowedDirty {
                reason: reason.to_string(),
            },
            None => WorktreeCheckOutcome::CleanOrSkipped,
        });
    }

    let mut dirty_files = Vec::new();
    let mut seen = HashSet::new();
    let mut dirty_worktree_names = Vec::new();
    let mut seen_wt_names = HashSet::new();
    for dir in &matched_dirs {
        let Some(st_out) = run_git_until(
            git_bin,
            dir,
            &[
                "-c",
                "core.quotepath=false",
                "status",
                "--porcelain=v1",
                "-z",
                "--untracked-files=normal",
            ],
            deadline,
        )
        .filter(|o| o.success) else {
            return Ok(WorktreeCheckOutcome::Unverified);
        };
        let parsed = parse_porcelain_z_paths(&st_out.stdout);
        if !parsed.is_empty() {
            let wt_name = dir
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("工作树")
                .to_string();
            if seen_wt_names.insert(wt_name.clone()) {
                dirty_worktree_names.push(wt_name);
            }
            for file in parsed {
                if seen.insert(file.clone()) {
                    dirty_files.push(file);
                }
            }
        }
    }

    if dirty_files.is_empty() {
        return Ok(match allow_dirty {
            Some(reason) => WorktreeCheckOutcome::AllowedDirty {
                reason: reason.to_string(),
            },
            None => WorktreeCheckOutcome::CleanOrSkipped,
        });
    }

    if let Some(reason) = allow_dirty {
        return Ok(WorktreeCheckOutcome::AllowedDirty {
            reason: reason.to_string(),
        });
    }

    let wt_labels = dirty_worktree_names
        .iter()
        .map(|name| format!("「{name}」"))
        .collect::<Vec<_>>()
        .join("、");
    let shown: Vec<&str> = dirty_files
        .iter()
        .take(DIRTY_FILES_LIST_LIMIT)
        .map(String::as_str)
        .collect();
    let extra = if dirty_files.len() > DIRTY_FILES_LIST_LIMIT {
        format!(" 等共 {} 个文件", dirty_files.len())
    } else {
        String::new()
    };
    bail!(
        "汇报提交所在的工作树{wt_labels}存在未提交或未追踪的文件（{}{}）。请先提交改动、还原或清理工作树后再汇报；确需保留时，请附加 --allow-dirty \"原因\" 说明后重新汇报",
        shown.join("、"),
        extra,
    )
}

/// 遮蔽常見憑據與環境變數賦值（如 `API_KEY=…`、`TOKEN=…`、`SECRET=…`、`PASSWORD=…`、`Bearer …`）。
pub(super) fn redact_progress_text(raw: &str) -> String {
    let base = handoff::redact_sensitive_text(raw);
    redact_env_assignments(&base)
}

fn is_sensitive_env_name(name: &str) -> bool {
    if name.len() < 2
        || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        || !name.bytes().any(|b| b.is_ascii_alphabetic())
    {
        return false;
    }
    let upper = name.to_ascii_uppercase();
    const KEYWORDS: &[&str] = &[
        "KEY",
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "PASSWD",
        "PWD",
        "CREDENTIAL",
        "AUTH",
        "COOKIE",
        "BEARER",
        "PRIVATE",
    ];
    const PREFIXES: &[&str] = &[
        "ANTHROPIC_",
        "OPENAI_",
        "GEMINI_",
        "GOOGLE_API_",
        "GITHUB_",
        "GH_",
        "GITLAB_",
        "AWS_",
        "TAP_CODE_TOKEN",
    ];
    KEYWORDS.iter().any(|kw| upper.contains(kw)) || PREFIXES.iter().any(|p| upper.starts_with(p))
}

fn redact_env_assignments(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let boundary = i == 0
            || !(bytes[i - 1].is_ascii_alphanumeric()
                || bytes[i - 1] == b'_'
                || bytes[i - 1] == b'-');
        if boundary && (bytes[i].is_ascii_alphabetic() || bytes[i] == b'_') {
            let mut end = i + 1;
            while end < bytes.len() && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_') {
                end += 1;
            }
            if end < bytes.len() && bytes[end] == b'=' {
                // `==` 比較運算子不是環境變數賦值。
                let is_eq_op = (end + 1 < bytes.len() && bytes[end + 1] == b'=')
                    || (i > 0 && bytes[i - 1] == b'=');
                let name = &input[i..end];
                if !is_eq_op && is_sensitive_env_name(name) {
                    out.push_str(name);
                    out.push_str("=[已隐去]");
                    let mut val_end = end + 1;
                    if val_end < bytes.len() && matches!(bytes[val_end], b'"' | b'\'') {
                        let quote = bytes[val_end];
                        val_end += 1;
                        while val_end < bytes.len()
                            && bytes[val_end] != quote
                            && bytes[val_end] != b'\n'
                        {
                            if bytes[val_end] == b'\\' && val_end + 1 < bytes.len() {
                                val_end += 2;
                            } else {
                                val_end += 1;
                            }
                        }
                        if val_end < bytes.len() && bytes[val_end] == quote {
                            val_end += 1;
                        }
                    } else {
                        while val_end < bytes.len()
                            && !bytes[val_end].is_ascii_whitespace()
                            && !matches!(bytes[val_end], b';' | b'|' | b'&' | b')' | b'`')
                        {
                            val_end += 1;
                        }
                    }
                    i = val_end;
                    continue;
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn format_duration_zh(ms: u64) -> String {
    let secs = ms / 1_000;
    if secs < 60 {
        return format!("{secs} 秒");
    }
    let mins = secs / 60;
    let rem_secs = secs % 60;
    if mins < 60 {
        if rem_secs == 0 {
            format!("{mins} 分钟")
        } else {
            format!("{mins} 分 {rem_secs} 秒")
        }
    } else {
        let hours = mins / 60;
        let rem_mins = mins % 60;
        if rem_mins == 0 {
            format!("{hours} 小时")
        } else {
            format!("{hours} 小时 {rem_mins} 分钟")
        }
    }
}

fn single_line_clipped(raw: &str, max_chars: usize) -> (String, bool) {
    let clean = redact_progress_text(raw);
    let collapsed = clean.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut chars = collapsed.chars();
    let taken: String = chars.by_ref().take(max_chars).collect();
    let truncated = chars.next().is_some();
    (taken, truncated)
}

fn multi_line_clipped(raw: &str, max_chars: usize) -> (String, bool) {
    let clean = redact_progress_text(raw.trim());
    let mut chars = clean.chars();
    let taken: String = chars.by_ref().take(max_chars).collect();
    let truncated = chars.next().is_some();
    (taken, truncated)
}

#[derive(Clone, Debug)]
struct ProgressEntryItem {
    at: u64,
    text: String,
}

#[derive(Clone)]
struct ProgressTargetSnapshot {
    task: Option<TeamTask>,
    member: Option<TeamMemberRecord>,
    attention: Option<watchdog::Attention>,
    recent_progress: Vec<ProgressEntryItem>,
    fallback_reply: Option<String>,
    stored_session: Option<SessionInfo>,
}

#[derive(Clone, Debug, Default)]
struct GitProgressSnapshot {
    branch: Option<String>,
    head_commit: Option<String>,
    dirty_count: Option<usize>,
}

fn inspect_work_dir_git(
    git_bin: &Path,
    dir: &Path,
    fallback_branch: Option<&str>,
) -> GitProgressSnapshot {
    let deadline = Instant::now() + PROGRESS_GIT_TIMEOUT;
    let branch = run_git_until(
        git_bin,
        dir,
        &["rev-parse", "--abbrev-ref", "HEAD"],
        deadline,
    )
    .filter(|o| o.success)
    .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    .filter(|s| !s.is_empty())
    .map(|b| {
        if b == "HEAD" {
            "游离 HEAD".to_string()
        } else {
            b
        }
    })
    .or_else(|| fallback_branch.map(str::to_string));
    let head_commit = run_git_until(git_bin, dir, &["log", "-1", "--format=%h %s"], deadline)
        .filter(|o| o.success)
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .map(|s| single_line_clipped(&s, 72).0);
    let dirty_count = run_git_until(
        git_bin,
        dir,
        &[
            "-c",
            "core.quotepath=false",
            "status",
            "--porcelain=v1",
            "-z",
            "--untracked-files=normal",
        ],
        deadline,
    )
    .filter(|o| o.success)
    .map(|o| parse_porcelain_z_paths(&o.stdout).len());

    GitProgressSnapshot {
        branch,
        head_commit,
        dirty_count,
    }
}

fn query_recent_progress_items(
    conn: &Connection,
    team_id: &str,
    task_id: Option<&str>,
    session_id: Option<&str>,
) -> Result<Vec<ProgressEntryItem>> {
    let rows: Vec<(String, String, u64)> = match task_id {
        Some(tid) => {
            let mut stmt = conn.prepare_cached(
                "SELECT kind, payload_json, created_at
                 FROM team_events
                 WHERE team_id = ?1 AND task_id = ?2
                   AND kind IN ('task_progress', 'member_update', 'task_blocked', 'task_done')
                 ORDER BY seq DESC LIMIT 12",
            )?;
            let mapped = stmt.query_map(params![team_id, tid], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?.max(0) as u64,
                ))
            })?;
            mapped.collect::<rusqlite::Result<Vec<_>>>()?
        }
        None => {
            let Some(sid) = session_id else {
                return Ok(Vec::new());
            };
            let mut stmt = conn.prepare_cached(
                "SELECT kind, payload_json, created_at
                 FROM team_events
                 WHERE team_id = ?1 AND session_id = ?2
                   AND kind IN ('task_progress', 'member_update')
                 ORDER BY seq DESC LIMIT 12",
            )?;
            let mapped = stmt.query_map(params![team_id, sid], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?.max(0) as u64,
                ))
            })?;
            mapped.collect::<rusqlite::Result<Vec<_>>>()?
        }
    };
    let mut items = Vec::new();
    for (_kind, raw, at) in rows {
        let Ok(payload) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let text = payload["summary"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| payload["text"].as_str())
            .unwrap_or_default()
            .trim();
        if text.is_empty() || text.starts_with("已将任务 ") {
            continue;
        }
        let (clipped, trunc) = single_line_clipped(text, PROGRESS_ITEM_MAX_CHARS);
        let display = if trunc {
            format!("{clipped}…")
        } else {
            clipped
        };
        items.push(ProgressEntryItem { at, text: display });
        if items.len() >= 3 {
            break;
        }
    }
    Ok(items)
}

fn query_latest_event_reply(
    conn: &Connection,
    team_id: &str,
    session_id: &str,
) -> Result<Option<String>> {
    let mut stmt = conn.prepare_cached(
        "SELECT payload_json FROM team_events
         WHERE team_id = ?1 AND session_id = ?2 AND kind IN ('reply', 'member_update')
         ORDER BY seq DESC LIMIT 8",
    )?;
    let rows = stmt
        .query_map(params![team_id, session_id], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for raw in rows {
        let Ok(payload) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let Some(text) = payload["text"].as_str().map(str::trim) else {
            continue;
        };
        if !text.is_empty() && !text.starts_with("已将任务 ") {
            return Ok(Some(text.to_string()));
        }
    }
    Ok(None)
}

fn resolve_work_dir_unlocked(
    info: Option<&SessionInfo>,
    project_path: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(info) = info {
        if let Some(wt) = info.worktree.as_ref().filter(|wt| wt.live() && wt.exists()) {
            let dir = wt.dir();
            if dir.is_dir() {
                return Some(dir);
            }
        }
        if let Some(dir) = info
            .directory
            .as_deref()
            .filter(|d| !d.trim().is_empty())
            .map(PathBuf::from)
            .filter(|d| d.is_dir())
        {
            return Some(dir);
        }
    }
    project_path.filter(|p| p.is_dir()).map(Path::to_path_buf)
}

/// 在不持鎖的情況下沿用既有對話檔尾端讀取器，補取記憶體與時間線尚未快取的最近一則助理回覆。
fn tail_read_latest_reply_unlocked(
    sessions: &Manager,
    info: &SessionInfo,
    work_dir: Option<&Path>,
) -> Option<String> {
    let conversation = info.agent_session_id.as_deref()?;
    let harness = sessions.native.harness(&info.agent)?;
    let cwd_str = work_dir.and_then(|p| p.to_str());
    let path = harness.find(conversation, cwd_str)?;
    let page = transcript::read_with(
        &path,
        transcript::Window::Tail,
        &transcript::Limits::default(),
        replies::ProjectionParser::new(harness.parser(cwd_str.map(str::to_string))),
    )
    .ok()?;
    page.events.into_iter().rev().find_map(|ev| match ev {
        transcript::Event::Assistant { text, .. } if !text.trim().is_empty() => Some(text),
        _ => None,
    })
}

pub(super) fn ipc_progress(
    state: &AppState,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let to_hint = req
        .get("to")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let task_hint = req
        .get("task")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let single_target = to_hint.is_some() || task_hint.is_some();
    let lang_cfg = state.plugins.lang_convert_active_config();

    // 第一階段：只取輕量資料庫快照並立刻釋放 SQLite 鎖；完全不拿團隊的 slow／write 鎖。
    let (project_path, targets) = {
        let conn = state.store.0.lock().unwrap();
        leadership::require_effective_caller(&conn, &team.id, &me.session_id)
            .context("只有当值统筹可以查看成员进度")?;
        let members = read_members(&conn, &team.id)?;
        let tasks = read_tasks(&conn, &team.id)?;
        let attention = watchdog::active(&conn, &team.id).unwrap_or_default();
        let project_path: Option<PathBuf> = conn
            .query_row(
                "SELECT path FROM projects WHERE id = ?1",
                params![team.project_id],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .map(PathBuf::from);

        let target_member = match to_hint {
            Some(to) => Some(
                resolve_member_by_target_with(&members, to, lang_cfg.as_ref())
                    .map_err(|err| err.into_error(to, true))?
                    .clone(),
            ),
            None => None,
        };
        let target_task = match task_hint {
            Some(th) => Some(
                tasks
                    .iter()
                    .find(|t| t.id == th || t.code.eq_ignore_ascii_case(th))
                    .with_context(|| format!("找不到任务 {th}"))?
                    .clone(),
            ),
            None => None,
        };
        if let (Some(member), Some(task)) = (&target_member, &target_task) {
            if task.assignee_session_id.as_deref() != Some(member.session_id.as_str()) {
                bail!(
                    "任务 {} 当前不归成员「{}」负责",
                    task.code,
                    member.display_name
                );
            }
        }

        let pairs: Vec<(Option<TeamTask>, Option<TeamMemberRecord>)> =
            match (target_task, target_member) {
                (Some(task), Some(member)) => vec![(Some(task), Some(member))],
                (Some(task), None) => {
                    let member = task
                        .assignee_session_id
                        .as_deref()
                        .and_then(|sid| members.iter().find(|m| m.session_id == sid).cloned());
                    vec![(Some(task), member)]
                }
                (None, Some(member)) => {
                    let active: Vec<TeamTask> = tasks
                        .iter()
                        .filter(|t| {
                            t.assignee_session_id.as_deref() == Some(member.session_id.as_str())
                                && matches!(t.status.as_str(), "running" | "waiting_approval")
                        })
                        .cloned()
                        .collect();
                    if !active.is_empty() {
                        active
                            .into_iter()
                            .map(|t| (Some(t), Some(member.clone())))
                            .collect()
                    } else {
                        let latest = tasks
                            .iter()
                            .rev()
                            .find(|t| {
                                t.assignee_session_id.as_deref() == Some(member.session_id.as_str())
                                    && t.status != "cancelled"
                            })
                            .cloned();
                        vec![(latest, Some(member))]
                    }
                }
                (None, None) => tasks
                    .iter()
                    .filter(|t| matches!(t.status.as_str(), "running" | "waiting_approval"))
                    .map(|t| {
                        let member = t
                            .assignee_session_id
                            .as_deref()
                            .and_then(|sid| members.iter().find(|m| m.session_id == sid).cloned());
                        (Some(t.clone()), member)
                    })
                    .collect(),
            };

        let mut snapshots = Vec::with_capacity(pairs.len());
        for (task, member) in pairs {
            let sid = member
                .as_ref()
                .map(|m| m.session_id.as_str())
                .or_else(|| task.as_ref().and_then(|t| t.assignee_session_id.as_deref()));
            let recent_progress = query_recent_progress_items(
                &conn,
                &team.id,
                task.as_ref().map(|t| t.id.as_str()),
                sid,
            )?;
            let fallback_reply = match sid.filter(|id| !is_pending_session(id)) {
                Some(id) => query_latest_event_reply(&conn, &team.id, id)?,
                None => None,
            };
            let stored_session = sid
                .filter(|id| !is_pending_session(id))
                .and_then(|id| {
                    conn.query_row("SELECT data FROM sessions WHERE id = ?1", [id], |r| {
                        r.get::<_, String>(0)
                    })
                    .optional()
                    .ok()
                    .flatten()
                })
                .and_then(|raw| serde_json::from_str::<SessionInfo>(&raw).ok());
            let att = task.as_ref().and_then(|t| attention.get(&t.id).cloned());
            snapshots.push(ProgressTargetSnapshot {
                task,
                member,
                attention: att,
                recent_progress,
                fallback_reply,
                stored_session,
            });
        }
        (project_path, snapshots)
    };

    if targets.is_empty() {
        return Ok(json!({
            "ok": true,
            "text": "当前没有进行中的任务。",
        }));
    }

    // 第二階段：只讀記憶體執行狀態並立即釋放記憶體鎖；後續 git 與對話尾端讀取均在無鎖下進行。
    let now_ms = now();
    let live_map = state.sessions.live.lock().unwrap().clone();
    let exhausted = state.quota.exhausted(now_ms);
    let mem_cache: HashMap<String, (Option<replies::Activity>, Option<Arc<str>>)> = {
        let cache = MEMBER_STATUS.lock().unwrap();
        targets
            .iter()
            .filter_map(|item| {
                let sid = item.member.as_ref()?.session_id.as_str();
                let entry = cache.get(sid)?;
                let act = entry
                    .activity
                    .current
                    .clone()
                    .or_else(|| entry.activity.visible.clone());
                let rep = entry
                    .latest_reply
                    .as_ref()
                    .map(|(_, text, _)| Arc::clone(text));
                Some((sid.to_string(), (act, rep)))
            })
            .collect()
    };

    let mut rendered_blocks = Vec::with_capacity(targets.len());
    for item in targets {
        let member = item.member.as_ref();
        let sid = member.map(|m| m.session_id.as_str()).or_else(|| {
            item.task
                .as_ref()
                .and_then(|t| t.assignee_session_id.as_deref())
        });
        let member_name = member.map(|m| m.display_name.as_str()).unwrap_or("未指定");
        let pending = sid.is_some_and(is_pending_session);
        let runtime = sid.filter(|_| !pending).and_then(|id| live_map.get(id));
        let info: Option<SessionInfo> = match runtime {
            Some(rt) => Some(rt.info.lock().unwrap().clone()),
            None => item.stored_session.clone(),
        };

        let (
            cli_state,
            turn_elapsed_text,
            detail_shells,
            detail_agents,
            approval_text,
            pending_approvals,
        ) = match runtime {
            Some(rt) => {
                let cli_pair = *rt.cli.lock().unwrap();
                let cli_state = cli_pair.map(|(s, _)| s).unwrap_or(CliState::Unknown);
                let detail = rt.cli_extra.lock().unwrap().detail;
                let turn_elapsed = match cli_pair {
                    Some((
                        st @ (CliState::Busy | CliState::Background | CliState::Waiting),
                        since,
                    )) => {
                        let working_since = rt
                            .streak
                            .lock()
                            .unwrap()
                            .map(|sk| sk.start.min(since).saturating_sub(sk.banked))
                            .unwrap_or(since);
                        let _ = st;
                        if working_since > 0 && now_ms >= working_since {
                            format_duration_zh(now_ms - working_since)
                        } else {
                            "刚启动".to_string()
                        }
                    }
                    Some((CliState::Idle, since)) if since > 0 && now_ms >= since => {
                        format!(
                            "未在轮次中（已空闲 {}）",
                            format_duration_zh(now_ms - since)
                        )
                    }
                    _ => "未在轮次中".to_string(),
                };
                let (ap_count, ap_desc) = {
                    let approvals = rt.approvals.lock().unwrap();
                    let open: Vec<_> = approvals.iter().filter(|a| a.open()).collect();
                    if open.is_empty() {
                        (0usize, None)
                    } else {
                        let has_q = open.iter().any(|a| !a.view.questions.is_empty());
                        let first_summary = open
                            .first()
                            .map(|a| single_line_clipped(&a.view.summary, 48).0)
                            .filter(|s| !s.is_empty());
                        let label = if has_q {
                            "等待回答"
                        } else {
                            "等待批准"
                        };
                        let desc = match first_summary {
                            Some(sum) if open.len() == 1 => format!("是（{label}：{sum}）"),
                            _ => format!("是（{} 项{label}）", open.len()),
                        };
                        (open.len(), Some(desc))
                    }
                };
                let agent_name = info
                    .as_ref()
                    .map(|i| i.agent.as_str())
                    .or_else(|| member.map(|m| m.agent.as_str()))
                    .unwrap_or_default();
                let quota_hit = quota::MemberQuota::of(&exhausted, agent_name).is_some();
                let ap_text = if let Some(desc) = ap_desc {
                    desc
                } else if cli_state == CliState::Waiting && !quota_hit {
                    "是（等待终端确认）".to_string()
                } else {
                    "否".to_string()
                };
                (
                    cli_state,
                    turn_elapsed,
                    detail.shells,
                    detail.agents,
                    ap_text,
                    ap_count,
                )
            }
            None => (
                CliState::Unknown,
                "未运行".to_string(),
                false,
                0,
                "否".to_string(),
                0,
            ),
        };

        let agent_id = info
            .as_ref()
            .map(|i| i.agent.as_str())
            .or_else(|| member.map(|m| m.agent.as_str()))
            .unwrap_or("claude");
        let session_status = info
            .as_ref()
            .map(|i| i.status.as_str())
            .unwrap_or(if pending { "standby" } else { "ended" });
        let quota_hit = quota::MemberQuota::of(&exhausted, agent_id).is_some();
        let live_state = member_live_state(
            cli_state,
            pending_approvals,
            member.is_some_and(TeamMemberRecord::on_vacation),
            quota_hit,
            pending,
            item.task.as_ref().map(|t| t.status.as_str()),
            session_status,
            member.is_some_and(|m| m.sleeping_at.is_some()),
        );
        let status_text = match &item.task {
            Some(t) => {
                let base = format!(
                    "{}（{}）",
                    task_status_text(&t.status),
                    member_state_text(live_state)
                );
                match &item.attention {
                    Some(att) if att.kind == watchdog::Kind::AwaitingInstruction => {
                        format!("{base}，等待统筹指示")
                    }
                    _ => base,
                }
            }
            None => member_state_text(live_state).to_string(),
        };

        let (cached_activity, cached_reply) = sid
            .and_then(|id| mem_cache.get(id))
            .map(|(a, r)| (a.clone(), r.clone()))
            .unwrap_or((None, None));

        let current_action = if let Some(act) = cached_activity {
            let (clipped, trunc) = single_line_clipped(act.summary_text(), 90);
            if trunc {
                format!("{clipped}…")
            } else {
                clipped
            }
        } else if detail_shells && detail_agents > 0 {
            format!("后台命令与 {} 个子代理运行中", detail_agents)
        } else if detail_shells {
            "后台命令运行中".to_string()
        } else if detail_agents > 0 {
            format!("等待 {} 个子代理", detail_agents)
        } else if matches!(cli_state, CliState::Busy) {
            "思考或生成回复中".to_string()
        } else {
            "无".to_string()
        };

        // 鎖外查核 Git 分支、最新提交與未提交檔案數，並在需要時尾端讀取最近回覆。
        let work_dir = resolve_work_dir_unlocked(info.as_ref(), project_path.as_deref());
        let fallback_branch = info
            .as_ref()
            .and_then(|i| i.worktree.as_ref().map(|w| w.branch.as_str()))
            .or_else(|| {
                item.task
                    .as_ref()
                    .and_then(|t| t.worktree_branch.as_deref())
            });
        let git_snap = match work_dir.as_deref() {
            Some(dir) => inspect_work_dir_git(Path::new("git"), dir, fallback_branch),
            None => GitProgressSnapshot {
                branch: fallback_branch.map(str::to_string),
                head_commit: None,
                dirty_count: None,
            },
        };
        let branch_commit_text = match (&git_snap.branch, &git_snap.head_commit) {
            (Some(b), Some(c)) => format!("{b} @ {c}"),
            (Some(b), None) => b.clone(),
            (None, Some(c)) => c.clone(),
            (None, None) => "未知".to_string(),
        };
        let dirty_text = match git_snap.dirty_count {
            Some(n) => format!("{n} 个"),
            None => "未知".to_string(),
        };

        let raw_reply: Option<String> = cached_reply
            .map(|arc| arc.to_string())
            .or(item.fallback_reply)
            .or_else(|| {
                let inf = info.as_ref()?;
                tail_read_latest_reply_unlocked(&state.sessions, inf, work_dir.as_deref())
            });

        let task_header = match &item.task {
            Some(t) => format!("[{}] {}", t.code, t.title),
            None => "[无进行中任务]".to_string(),
        };

        if single_target {
            let mut lines = vec![
                format!("{task_header}｜成员：{member_name}｜状态：{status_text}｜等批准：{approval_text}"),
                format!("  本轮已进行：{turn_elapsed_text}｜目前动作：{current_action}"),
                format!("  分支与最新提交：{branch_commit_text}｜未提交文件：{dirty_text}"),
            ];
            if item.recent_progress.is_empty() {
                lines.push("  最近 3 笔进度：暂无".to_string());
            } else {
                lines.push("  最近 3 笔进度：".to_string());
                for p in &item.recent_progress {
                    let ts = heartbeat::format_progress_time_utc(p.at)
                        .unwrap_or_else(|| "未知时间".to_string());
                    lines.push(format!("    - [{ts}] {}", p.text));
                }
            }
            match raw_reply.as_deref().filter(|s| !s.trim().is_empty()) {
                Some(reply) => {
                    let (clipped, truncated) = multi_line_clipped(reply, PROGRESS_REPLY_MAX_CHARS);
                    lines.push("  最近一则回复：".to_string());
                    for rline in clipped.lines() {
                        lines.push(format!("    {rline}"));
                    }
                    if truncated {
                        lines.push(format!(
                            "    （已截短，仅显示前 {PROGRESS_REPLY_MAX_CHARS} 字）"
                        ));
                    }
                }
                None => lines.push("  最近一则回复：暂无".to_string()),
            }
            rendered_blocks.push(lines.join("\n"));
        } else {
            let progress_one_line = if item.recent_progress.is_empty() {
                "暂无".to_string()
            } else {
                item.recent_progress
                    .iter()
                    .map(|p| {
                        let ts = heartbeat::format_progress_time_utc(p.at).unwrap_or_default();
                        if ts.is_empty() {
                            p.text.clone()
                        } else {
                            format!("[{ts}] {}", p.text)
                        }
                    })
                    .collect::<Vec<_>>()
                    .join("；")
            };
            let reply_one_line = match raw_reply.as_deref().filter(|s| !s.trim().is_empty()) {
                Some(reply) => {
                    let (clipped, truncated) = single_line_clipped(reply, COMPACT_REPLY_MAX_CHARS);
                    if truncated {
                        format!("{clipped}…（已截短）")
                    } else {
                        clipped
                    }
                }
                None => "暂无".to_string(),
            };
            // 全部成員模式：每筆固定 5 行（加上分隔空行也不超過每位 6 行）。
            let lines = [
                format!("{task_header}｜成员：{member_name}｜状态：{status_text}｜等批准：{approval_text}"),
                format!("  本轮已进行：{turn_elapsed_text}｜目前动作：{current_action}"),
                format!("  分支与最新提交：{branch_commit_text}｜未提交文件：{dirty_text}"),
                format!("  最近进度：{progress_one_line}"),
                format!("  最近回复：{reply_one_line}"),
            ];
            rendered_blocks.push(lines.join("\n"));
        }
    }

    Ok(json!({
        "ok": true,
        "text": rendered_blocks.join("\n\n"),
    }))
}

pub fn cli_progress(
    data_dir: &Path,
    team_id: Option<&str>,
    to: Option<&str>,
    task: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "progress",
            "teamId": team_id,
            "to": to,
            "task": task,
        }),
        "获取成员进度失败",
    )?;
    if let Some(text) = reply.get("text").and_then(Value::as_str) {
        println!("{text}");
    } else {
        println!("{}", serde_json::to_string_pretty(&reply)?);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, task, team};
    use tempfile::tempdir;

    fn git_run(dir: &Path, args: &[&str]) -> String {
        let out = Command::new("git")
            .args(args)
            .current_dir(dir)
            .env("GIT_AUTHOR_NAME", "tester")
            .env("GIT_AUTHOR_EMAIL", "tester@example.com")
            .env("GIT_COMMITTER_NAME", "tester")
            .env("GIT_COMMITTER_EMAIL", "tester@example.com")
            .env("GIT_TERMINAL_PROMPT", "0")
            .output()
            .expect("git command");
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    fn init_git_repo(dir: &Path) -> String {
        git_run(dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join(".gitignore"), "*.log\n.tap-code/\n").unwrap();
        std::fs::write(dir.join("README.md"), "init\n").unwrap();
        git_run(dir, &["add", ".gitignore", "README.md"]);
        git_run(dir, &["commit", "-qm", "initial commit"]);
        git_run(dir, &["rev-parse", "HEAD"])
    }

    #[test]
    fn running_report_while_still_in_background_or_verifying_stays_on_timeline_only() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(&project_dir).unwrap();
        init_git_repo(&project_dir);
        let project = state
            .store
            .add_project("测试项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-run-bg-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let mut dev = sample_member(&tm.id, "pending:dev", "后端", "member", false, 1);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev).unwrap();
        let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
        dev_rt.wait_shell_ready();

        let mut t1 = task(&tm.id, "t1", &dev_sid, "running");
        t1.code = "T01".into();
        {
            let db = state.store.0.lock().unwrap();
            write_task(&db, &t1, Some("q-t1")).unwrap();
            db.execute(
                "INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,written_at,confirmed_at)
                 VALUES('att-t1',?1,'t1',?2,'q-t1','assign','',1000,'written',1000,1100)",
                params![tm.id, dev_sid],
            )
            .unwrap();
        }

        // 情況 A：成員執行 team report --status running，且本輪結束時仍在 Background（後台命令仍在跑）。
        let mut detail = crate::harness::CliDetail::default();
        detail.shells = true;
        dev_rt.observe_cli(CliState::Background, detail, now());
        let res = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "编译机测试排队中"}),
        )
        .unwrap();
        assert_eq!(res["ok"], true);
        assert!(record_turn_with_work(
            &state.store,
            &tm,
            &dev,
            "已提交进度，后台编译继续运行",
            None,
            "reply-bg-after-running",
            true,
        ));
        let _ = poll_teams_with_returns(&state.sessions, &state.store, now());
        assert!(
            notice::pending_notices(&tm.id).is_empty(),
            "回报 running 后仍在 Background 时只写时间线，不得通知统筹"
        );
        let events = load_events(&state.store, &tm.id, 0).unwrap();
        assert!(events.iter().any(|e| e.kind == "task_progress"));
        assert!(events
            .iter()
            .any(|e| e.kind == "member_update" && e.payload["workKind"] == "progress"));

        // 情況 B：成員執行 team report --status running，且成員自己要求的驗證仍在排隊／執行。
        dev_rt.observe_cli(CliState::Idle, Default::default(), now());
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO team_verify VALUES ('v-job-1',?1,'检查','tree','backend','running',NULL,?2)",
                params![tm.id, json!({"requesters":[dev_sid],"queuedAt":now()}).to_string()],
            )
            .unwrap();
        let res2 = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "等待自身验证结果"}),
        )
        .unwrap();
        assert_eq!(res2["ok"], true);
        assert!(record_turn_with_work(
            &state.store,
            &tm,
            &dev,
            "自身验证仍在运行",
            None,
            "reply-verify-after-running",
            true,
        ));
        let _ = poll_teams_with_returns(&state.sessions, &state.store, now());
        assert!(
            notice::pending_notices(&tm.id).is_empty(),
            "回报 running 后自身验证仍在运行时不得通知统筹"
        );

        notice::clear_notice_memory(&tm.id);
    }

    #[test]
    fn running_report_followed_by_stopping_in_idle_notifies_leader_once() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(&project_dir).unwrap();
        init_git_repo(&project_dir);
        let project = state
            .store
            .add_project("测试项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-run-idle-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let mut dev = sample_member(&tm.id, "pending:dev", "后端", "member", false, 1);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev).unwrap();
        let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
        dev_rt.wait_shell_ready();

        let mut t1 = task(&tm.id, "t1", &dev_sid, "running");
        t1.code = "T01".into();
        {
            let db = state.store.0.lock().unwrap();
            write_task(&db, &t1, Some("q-t1")).unwrap();
            db.execute(
                "INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,written_at,confirmed_at)
                 VALUES('att-t1',?1,'t1',?2,'q-t1','assign','',1000,'written',1000,1100)",
                params![tm.id, dev_sid],
            )
            .unwrap();
        }

        // 子情況 1：成員執行 team report --status running 後寫出回覆並停在 Idle（無背景工作）→ 通知統籌。
        dev_rt.observe_cli(CliState::Idle, Default::default(), now());
        ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "已完成接口梳理，请确认字段"}),
        )
        .unwrap();
        assert!(record_turn_with_work(
            &state.store,
            &tm,
            &dev,
            "已完成接口梳理，等待统筹确认字段后再动手。",
            None,
            "reply-idle-stop",
            false,
        ));
        let pending = notice::pending_notices(&tm.id);
        assert_eq!(pending.len(), 1);
        assert!(pending[0].summary.contains("等待统筹确认字段"));
        notice::clear_notice_memory(&tm.id);

        // 子情況 2：成員執行 team report --status running 後，空閒 2 秒內最後回覆才寫入紀錄：
        // 寬限期內不提前補送，回覆讀到後只通知統籌一則，滿 5 秒後也不重複補送。
        std::thread::sleep(Duration::from_millis(5));
        let t_busy_race = now();
        dev_rt.observe_cli(CliState::Busy, Default::default(), t_busy_race);
        ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "已完成主体，即将写出收尾回复"}),
        )
        .unwrap();
        let t_idle_race = now();
        dev_rt.observe_cli(CliState::Idle, Default::default(), t_idle_race);
        // 空閒 1 秒時輪詢先看到 Idle，但回覆尚未刷盤：未滿 CONCLUSION_GRACE（5 秒），不提前補送。
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_idle_race + 1_000);
        assert!(
            notice::pending_notices(&tm.id).is_empty(),
            "空闲未满 5 秒前不应提前补送 running 进度"
        );
        // 空閒 2 秒時讀到最後回覆：正常投影一則結論通知。
        let late_reply = replies::Reply::new(
            Some("reply-2s-after-idle".into()),
            Some(t_idle_race + 2_000),
            "收尾回复已刷盘，请统筹确认下一步。",
        );
        assert!(replies::project(&state.store, &dev_sid, &[late_reply]).unwrap());
        {
            let mut cache = MEMBER_STATUS.lock().unwrap();
            let entry = cache.entry(dev_sid.clone()).or_default();
            entry.latest_reply = Some((
                "reply-2s-after-idle".into(),
                Arc::from("收尾回复已刷盘，请统筹确认下一步。"),
                t_idle_race + 2_000,
            ));
        }
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_idle_race + 2_000);
        assert_eq!(notice::pending_notices(&tm.id).len(), 1);
        // 越過 5 秒寬限期再次輪詢：因回覆結論已記下，不會再補送第二則，統籌總共只收到一則。
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_idle_race + 6_000);
        assert_eq!(
            notice::pending_notices(&tm.id).len(),
            1,
            "空闲 2 秒内读到回复后，满 5 秒不得重复通知"
        );
        assert!(
            notice::pending_notices(&tm.id)[0]
                .summary
                .contains("收尾回复已刷盘"),
            "应保留真实最后回复而非提前补送的进度"
        );
        notice::clear_notice_memory(&tm.id);
        MEMBER_STATUS.lock().unwrap().remove(&dev_sid);

        // 子情況 3：成員執行 team report --status running 後始終未再寫出新回覆，停在 Idle 滿 5 秒 → 輪詢補送一次且不重複。
        std::thread::sleep(Duration::from_millis(5));
        let t_busy_only = now();
        dev_rt.observe_cli(CliState::Busy, Default::default(), t_busy_only);
        ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "仅执行命令汇报并停住等待下一步指示"}),
        )
        .unwrap();
        let t_idle_only = now();
        dev_rt.observe_cli(CliState::Idle, Default::default(), t_idle_only);
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_idle_only + 2_000);
        assert!(notice::pending_notices(&tm.id).is_empty());
        let t_poll = t_idle_only + watchdog::CONCLUSION_GRACE;
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_poll);
        let pending2 = notice::pending_notices(&tm.id);
        assert_eq!(
            pending2.len(),
            1,
            "无后续回复但已停在 Idle 满 5 秒等待指示时仍应通知统筹"
        );
        assert!(pending2[0]
            .summary
            .contains("仅执行命令汇报并停住等待下一步指示"));
        // 再次輪詢不會重複入列。
        notice::clear_notice_memory(&tm.id);
        let _ = poll_teams_with_returns(&state.sessions, &state.store, t_poll + 1_000);
        assert!(notice::pending_notices(&tm.id).is_empty());

        // 看守仍將其識別為 AwaitingInstruction，而非異常 NoConclusion。
        watchdog::sweep(&state.sessions, &state.store, &tm, &[], t_poll + 10_000).unwrap();
        let active = watchdog::active(&state.store.0.lock().unwrap(), &tm.id).unwrap();
        assert_eq!(
            active.get("t1").map(|a| a.kind),
            Some(watchdog::Kind::AwaitingInstruction)
        );

        notice::clear_notice_memory(&tm.id);
    }

    #[test]
    fn idle_poll_with_thousand_finished_tasks_skips_task_list_and_write_lock() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(&project_dir).unwrap();
        let project = state
            .store
            .add_project("千项任务规模项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-1000-idle-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let mut dev = sample_member(&tm.id, "pending:dev", "后端", "member", false, 1);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev).unwrap();
        let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
        dev_rt.wait_shell_ready();

        let base = now();
        dev_rt.observe_cli(CliState::Idle, Default::default(), base);

        // 寫入 1,000 項已結束（done）任務（每項帶較長派工正文）。
        let big_prompt = "派工说明".repeat(400);
        {
            let mut db = state.store.0.lock().unwrap();
            let tx = db.transaction().unwrap();
            for i in 1..=1_000 {
                let mut t = task(&tm.id, &format!("done-{i}"), &dev_sid, "done");
                t.code = format!("T{i:04}");
                t.prompt = Some(big_prompt.clone());
                t.finished_at = Some(base);
                write_task(&tx, &t, None).unwrap();
            }
            tx.commit().unwrap();

            // 核對候選 SQL 查詢計畫命中 team_watchdog_active_tasks 索引，不掃描全部已結束任務。
            let mut eqp = db
                .prepare(&format!(
                    "EXPLAIN QUERY PLAN {}",
                    watchdog::SQL_UNNOTIFIED_RUNNING_CANDIDATE
                ))
                .unwrap();
            let plan_lines: Vec<String> = eqp
                .query_map(params![tm.id, dev_sid], |r| r.get::<_, String>(3))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
            let joined_plan = plan_lines.join(" | ");
            assert!(
                joined_plan.contains("team_watchdog_active_tasks"),
                "候选查询应走 team_watchdog_active_tasks 索引：{joined_plan}"
            );
        }

        let poll_at = base + watchdog::CONCLUSION_GRACE + 5_000;
        assert!(!watchdog::has_unnotified_running_candidate(
            &state.store,
            &tm.id,
            &dev_sid,
            base,
            poll_at,
        ));

        // 另一執行緒持有團隊 write 鎖時，空閒成員輪詢既不呼叫 read_tasks（0 次），也不爭搶 write 鎖。
        let team_id_for_lock = tm.id.clone();
        let (locked_tx, locked_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let lock_holder = std::thread::spawn(move || {
            let locks = team_locks(&team_id_for_lock);
            let _w = hold(&locks.write);
            locked_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        });
        locked_rx.recv().unwrap();

        READ_TASKS_CALLS.with(|c| c.set(0));
        let _ = poll_teams_with_returns(&state.sessions, &state.store, poll_at);
        let calls = READ_TASKS_CALLS.with(|c| c.get());

        release_tx.send(()).unwrap();
        lock_holder.join().unwrap();

        assert_eq!(
            calls, 0,
            "无候选时空闲成员轮询不得读取全部任务清单（实际调用 {calls} 次）"
        );
        notice::clear_notice_memory(&tm.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watchdog_notifies_leader_within_deadline_when_background_work_hangs() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(&project_dir).unwrap();
        let project = state
            .store
            .add_project("看守项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-bg-watchdog-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        tm.notify_leader = true;
        insert_team(&state.store, &tm).unwrap();

        let mut lead = sample_member(&tm.id, "pending:lead", "统筹", "leader", false, 0);
        lead.agent = "shell".into();
        let mut dev = sample_member(&tm.id, "pending:dev", "后端", "member", false, 1);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();

        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
        lead_rt.wait_shell_ready();
        dev_rt.wait_shell_ready();

        let base = now();
        set_briefed(&state.store, &tm.id, &lead_sid, Some(base)).unwrap();
        lead_rt.observe_cli(CliState::Idle, Default::default(), base);

        let mut t1 = task(&tm.id, "t-hang", &dev_sid, "running");
        t1.code = "T01".into();
        {
            let db = state.store.0.lock().unwrap();
            write_task(&db, &t1, Some("q-hang")).unwrap();
            db.execute(
                "INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,written_at,confirmed_at)
                 VALUES('att-hang',?1,'t-hang',?2,'q-hang','assign','',?3,'written',?3,?3)",
                params![tm.id, dev_sid, base],
            )
            .unwrap();
        }

        // 成員把工作放到背景後結束本輪：中途進度不喚醒統籌。
        let mut bg_detail = crate::harness::CliDetail::default();
        bg_detail.shells = true;
        dev_rt.observe_cli(CliState::Background, bg_detail, base + 1_000);
        assert!(record_turn_with_work(
            &state.store,
            &tm,
            &dev,
            "已在后台启动长任务",
            None,
            "bg-start",
            true,
        ));
        assert!(notice::pending_notices(&tm.id).is_empty());

        // 未滿 15 分鐘無進展期限前，不誤報 NoConclusion 或 NoProgress。
        let deadline = watchdog::Profile::Standard.no_progress_ms();
        watchdog::sweep(&state.sessions, &state.store, &tm, &[], base + deadline - 1).unwrap();
        assert!(watchdog::active(&state.store.0.lock().unwrap(), &tm.id)
            .unwrap()
            .is_empty());

        // 背景工作卡死滿 15 分鐘現有時限：看守開立 NoProgress 並在 5 秒聚合後排入統籌佇列。
        let stall_at = base + deadline;
        assert!(watchdog::sweep(&state.sessions, &state.store, &tm, &[], stall_at).unwrap());
        let active = watchdog::active(&state.store.0.lock().unwrap(), &tm.id).unwrap();
        assert_eq!(
            active.get("t-hang").map(|a| a.kind),
            Some(watchdog::Kind::NoProgress)
        );
        assert!(outbox::tick(&state, &tm, stall_at + 6_000).unwrap());
        let queued = lead_rt.queue.lock().unwrap().items().to_vec();
        assert_eq!(queued.len(), 1);
        assert!(queued[0].text.contains(headers::WATCHDOG));
        assert!(queued[0].text.contains("任务 T01：未记录到该任务的新进展"));

        notice::clear_notice_memory(&tm.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn assign_notify_progress_restores_midway_notices_for_that_task_and_persists_across_resume() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("project");
        std::fs::create_dir_all(&project_dir).unwrap();
        init_git_repo(&project_dir);
        let project = state
            .store
            .add_project("派工项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-optin-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let mut dev_a = sample_member(&tm.id, "pending:dev-a", "甲", "member", false, 1);
        let mut dev_b = sample_member(&tm.id, "pending:dev-b", "乙", "member", false, 2);
        dev_a.agent = "shell".into();
        dev_b.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev_a).unwrap();
        insert_member(&state.store, &dev_b).unwrap();

        // T01 帶 --notify-progress，T02 不帶。
        let r1 = ipc_assign(
            &state,
            &tm,
            &lead,
            &json!({
                "to": "甲",
                "title": "紧盯任务",
                "prompt": "跑迁移",
                "notifyProgress": true,
            }),
        )
        .unwrap();
        assert_eq!(r1["task"]["notifyProgress"], true);

        let r2 = ipc_assign(
            &state,
            &tm,
            &lead,
            &json!({
                "to": "乙",
                "title": "常规任务",
                "prompt": "写文档",
            }),
        )
        .unwrap();
        assert!(r2["task"].get("notifyProgress").is_none());

        // 續派 T01 與 T02 時都不帶 notifyProgress：各自沿用原本設定。
        let r1_cont = ipc_assign(
            &state,
            &tm,
            &lead,
            &json!({
                "task": "T01",
                "prompt": "继续第二步",
            }),
        )
        .unwrap();
        assert_eq!(r1_cont["task"]["notifyProgress"], true);

        let r2_cont = ipc_assign(
            &state,
            &tm,
            &lead,
            &json!({
                "task": "T02",
                "prompt": "继续补例子",
            }),
        )
        .unwrap();
        assert!(r2_cont["task"].get("notifyProgress").is_none());

        let tasks = load_tasks(&state.store, &tm.id).unwrap();
        let t01 = tasks.iter().find(|t| t.code == "T01").unwrap();
        let t02 = tasks.iter().find(|t| t.code == "T02").unwrap();
        assert!(t01.notify_progress);
        assert!(!t02.notify_progress);

        let members = load_members(&state.store, &tm.id).unwrap();
        let member_a = members.iter().find(|m| m.display_name == "甲").unwrap();
        let member_b = members.iter().find(|m| m.display_name == "乙").unwrap();
        for member in [member_a, member_b] {
            let rt = running_runtime(&state.sessions, &member.session_id).unwrap();
            let qids: Vec<String> = rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in qids {
                task_delivered(&state.store, &member.session_id, &qid).unwrap();
                rt.queue.lock().unwrap().finish(&qid, None).unwrap();
            }
        }

        // 兩位成員都在 Background 結束一輪：只有 T01 會排入統籌通知佇列。
        assert!(record_turn_with_work(
            &state.store,
            &tm,
            member_b,
            "乙后台构建中",
            None,
            "b-bg",
            true,
        ));
        assert!(notice::pending_notices(&tm.id).is_empty());

        assert!(record_turn_with_work(
            &state.store,
            &tm,
            member_a,
            "甲后台迁移中",
            None,
            "a-bg",
            true,
        ));
        let pending = notice::pending_notices(&tm.id);
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].task_code.as_deref(), Some("T01"));
        assert!(pending[0].summary.contains("甲后台迁移中"));

        notice::clear_notice_memory(&tm.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn team_progress_permissions_line_budget_truncation_redaction_and_lock_freedom() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project_dir = dir.path().join("repo");
        std::fs::create_dir_all(&project_dir).unwrap();
        init_git_repo(&project_dir);
        std::fs::write(project_dir.join("dirty_a.txt"), "untracked 1\n").unwrap();
        std::fs::write(project_dir.join("README.md"), "modified\n").unwrap();

        let project = state
            .store
            .add_project("进度查看项目", project_dir.to_str().unwrap())
            .unwrap();

        let mut tm = team(&format!("team-prog-cmd-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let mut dev1 = sample_member(&tm.id, "pending:d1", "后端", "member", false, 1);
        let mut dev2 = sample_member(&tm.id, "pending:d2", "前端", "member", false, 2);
        dev1.agent = "shell".into();
        dev2.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev1).unwrap();
        insert_member(&state.store, &dev2).unwrap();

        let (sid1, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev1).unwrap();
        let (sid2, _) =
            ensure_member_running(&state.sessions, &state.store, &tm, &mut dev2).unwrap();
        let rt1 = running_runtime(&state.sessions, &sid1).unwrap();
        let rt2 = running_runtime(&state.sessions, &sid2).unwrap();
        rt1.wait_shell_ready();
        rt2.wait_shell_ready();

        let now_ms = now();
        rt1.observe_cli(
            CliState::Busy,
            Default::default(),
            now_ms.saturating_sub(125_000),
        );
        let (mut prompt_ap, _rx) = crate::approvals::pending_for_test(
            "ap-1",
            json!({"tool_name":"Bash","tool_input":{"command":"cargo check"}}),
        );
        prompt_ap.view.summary = "Bash: OPENAI_API_KEY=sk-proj-1234567890abcdef cargo test".into();
        rt2.approvals.lock().unwrap().push(prompt_ap);
        rt2.observe_cli(
            CliState::Waiting,
            Default::default(),
            now_ms.saturating_sub(30_000),
        );

        let mut t1 = task(&tm.id, "t1", &sid1, "running");
        t1.code = "T01".into();
        t1.title = "实现静默通知".into();
        let mut t2 = task(&tm.id, "t2", &sid2, "waiting_approval");
        t2.code = "T02".into();
        t2.title = "调整构建脚本".into();
        insert_task(&state.store, &t1).unwrap();
        insert_task(&state.store, &t2).unwrap();

        // 寫入 4 筆進度，應只顯示最新 3 筆，且遮蔽環境變數與令牌。
        for n in 1..=4 {
            append_event(
                &state.store,
                &tm.id,
                "member_update",
                Some(&sid1),
                Some(&t1.id),
                json!({
                    "summary": format!("阶段 {n}：GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz1234 已处理"),
                    "text": format!("阶段 {n}"),
                }),
            )
            .unwrap();
        }
        let long_reply = format!(
            "开始分析 API_SECRET=\"topsecretvalue\" 与 Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9\n{}",
            "详".repeat(1_700)
        );
        {
            let mut cache = MEMBER_STATUS.lock().unwrap();
            let entry = cache.entry(sid1.clone()).or_default();
            let mut tracker = replies::ActivityTracker::default();
            tracker.observe(&transcript::Event::Tool {
                uuid: None,
                at: Some(now_ms),
                cwd: None,
                id: "tool-1".into(),
                name: "Bash".into(),
                summary: "TAP_CODE_TOKEN=secret123456 cargo test --lib".into(),
                detail: None,
                description: None,
                reads: None,
            });
            entry.activity = tracker;
            entry.latest_reply = Some(("k1".into(), Arc::from(long_reply.as_str()), now_ms));
        }

        // 1. 非當值統籌無權呼叫；跨團隊或未知成員／任務拒絕。
        let denied = ipc_progress(&state, &tm, &dev1, &json!({})).unwrap_err();
        assert!(denied.to_string().contains("只有当值统筹可以查看成员进度"));
        let bad_member =
            ipc_progress(&state, &tm, &lead, &json!({"to": "不存在成员"})).unwrap_err();
        assert!(bad_member.to_string().contains("找不到"));
        let bad_task = ipc_progress(&state, &tm, &lead, &json!({"task": "T99"})).unwrap_err();
        assert!(bad_task.to_string().contains("找不到任务 T99"));

        // 2. 鎖外執行驗證：另一執行緒同時持有團隊 slow 與 write 鎖時，ipc_progress 仍可無阻塞完成。
        let team_id_clone = tm.id.clone();
        let (locked_tx, locked_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let holder = std::thread::spawn(move || {
            let locks = team_locks(&team_id_clone);
            let _slow = hold(&locks.slow);
            let _write = hold(&locks.write);
            locked_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        });
        locked_rx.recv().unwrap();
        let all_res = ipc_progress(&state, &tm, &lead, &json!({})).unwrap();
        release_tx.send(()).unwrap();
        holder.join().unwrap();

        // 3. 全部成員模式：每位不超過 6 行，包含全部 10 項資訊且不洩漏任何憑據。
        let all_text = all_res["text"].as_str().unwrap();
        assert!(
            all_text.lines().count() <= 12,
            "2 项进行中任务总行数不得超过 12 行（每位 <= 6 行），实际 {} 行：\n{all_text}",
            all_text.lines().count()
        );
        assert!(all_text.contains("[T01] 实现静默通知｜成员：后端"));
        assert!(all_text.contains("[T02] 调整构建脚本｜成员：前端"));
        assert!(all_text.contains("本轮已进行：2 分"));
        assert!(all_text.contains("未提交文件：2 个"));
        assert!(all_text.contains("main @ "));
        assert!(all_text.contains("等批准：是（等待批准："));
        assert!(all_text.contains("阶段 4") && all_text.contains("阶段 2"));
        assert!(!all_text.contains("阶段 1"), "只应保留最近 3 笔进度");
        for leaked in [
            "topsecretvalue",
            "secret123456",
            "ghp_abcdefghijklmnopqrstuvwxyz1234",
            "sk-proj-1234567890abcdef",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
        ] {
            assert!(
                !all_text.contains(leaked),
                "泄露敏感内容 {leaked}：\n{all_text}"
            );
        }

        // 4. 指定單一成員／任務模式：印出最多 1,500 字回覆並明確註明已截短。
        let single_res = ipc_progress(&state, &tm, &lead, &json!({"to": "后端"})).unwrap();
        let single_text = single_res["text"].as_str().unwrap();
        assert!(
            single_text.contains("（已截短，仅显示前 1500 字）"),
            "{single_text}"
        );
        assert!(single_text.contains("API_SECRET=[已隐去]"), "{single_text}");
        assert!(!single_text.contains("topsecretvalue"));

        MEMBER_STATUS.lock().unwrap().remove(&sid1);
    }

    #[test]
    fn done_report_worktree_check_excludes_main_dir_limits_filenames_supports_allow_dirty_and_handles_git_timeout(
    ) {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());

        let main_dir = dir.path().join("main-repo");
        std::fs::create_dir_all(&main_dir).unwrap();
        let main_head = init_git_repo(&main_dir);
        let main_short = main_head[..8].to_string();

        // 在主目錄留下未提交與未追蹤檔案：核對時必須排除主目錄，不阻擋回報。
        std::fs::write(main_dir.join("main_dirty.txt"), "other session edit\n").unwrap();

        // 建立成員的獨立工作樹並提交一筆新改動。
        let wt_dir = dir.path().join("member-wt");
        git_run(
            &main_dir,
            &[
                "worktree",
                "add",
                "-qb",
                "team/feature-clean",
                wt_dir.to_str().unwrap(),
            ],
        );
        std::fs::write(wt_dir.join("feature.rs"), "pub fn ok() {}\n").unwrap();
        git_run(&wt_dir, &["add", "feature.rs"]);
        git_run(&wt_dir, &["commit", "-qm", "add feature"]);
        let wt_head = git_run(&wt_dir, &["rev-parse", "HEAD"]);
        let wt_short = wt_head[..8].to_string();

        let project = state
            .store
            .add_project("工作树核对项目", main_dir.to_str().unwrap())
            .unwrap();
        let mut tm = team(&format!("team-wt-check-{}", Uuid::new_v4()));
        tm.project_id = project.id;
        insert_team(&state.store, &tm).unwrap();
        let lead = sample_member(&tm.id, "s-lead", "统筹", "leader", false, 0);
        let dev = sample_member(&tm.id, "s-dev", "后端", "member", true, 1);
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();

        let mk_task = |idx: usize| {
            let mut t = task(&tm.id, &format!("tk-{idx}"), "s-dev", "running");
            t.code = format!("T{:02}", idx);
            insert_task(&state.store, &t).unwrap();
        };
        for i in 1..=6 {
            mk_task(i);
        }

        // 1. 回報主目錄 HEAD 提交：儘管主目錄有 main_dirty.txt，因排除專案主目錄而直接通過。
        let ok_main = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T01",
                "status": "done",
                "commits": [main_short],
                "changes": "主目录提交",
                "verification": "通过",
                "notes": "无",
            }),
        )
        .unwrap();
        assert_eq!(ok_main["ok"], true);

        // 2. 成員工作樹只有被 .gitignore 忽略的檔案（debug.log）：視為乾淨，正常通過。
        std::fs::write(wt_dir.join("debug.log"), "ignored log\n").unwrap();
        let ok_ignored = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T02",
                "status": "done",
                "commits": [wt_short],
                "changes": "新增 feature.rs",
                "verification": "通过",
                "notes": "无",
            }),
        )
        .unwrap();
        assert_eq!(ok_ignored["ok"], true);

        // 3. 成員工作樹留下 12 個未追蹤／未提交檔案：退回，最多列 10 個檔名並註明總數與處理方式，且不含被忽略的 debug.log。
        for i in 1..=11 {
            std::fs::write(wt_dir.join(format!("untracked_{i:02}.txt")), "temp\n").unwrap();
        }
        std::fs::write(wt_dir.join("feature.rs"), "pub fn dirty() {}\n").unwrap();
        let err = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T03",
                "status": "done",
                "commits": [wt_short],
                "changes": "新增 feature.rs",
                "verification": "通过",
                "notes": "无",
            }),
        )
        .unwrap_err()
        .to_string();
        assert!(
            err.contains("工作树「member-wt」存在未提交或未追踪的文件"),
            "{err}"
        );
        assert!(
            !err.contains(dir.path().to_str().unwrap()),
            "只应显示工作树最后一层文件夹名，不得泄露完整路径：{err}"
        );
        assert!(err.contains("等共 12 个文件"), "{err}");
        assert!(err.contains("--allow-dirty"), "{err}");
        assert!(!err.contains("debug.log"), "被忽略文件不应计入：{err}");
        assert!(
            !err.contains("untracked_11.txt"),
            "超过 10 个时第 12 个文件不应展开列出：{err}"
        );

        // 非成員會話自己的另一個工作樹若 HEAD 等於所報提交且不乾淨，同樣列出該工作樹資料夾名。
        let extra_wt = dir.path().join("other-worktree");
        git_run(
            &main_dir,
            &[
                "worktree",
                "add",
                "--detach",
                extra_wt.to_str().unwrap(),
                &wt_head,
            ],
        );
        std::fs::write(extra_wt.join("leftover.txt"), "extra\n").unwrap();
        let err_multi = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T03",
                "status": "done",
                "commits": [wt_short],
                "changes": "新增 feature.rs",
                "verification": "通过",
                "notes": "无",
            }),
        )
        .unwrap_err()
        .to_string();
        assert!(
            err_multi.contains("「member-wt」") && err_multi.contains("「other-worktree」"),
            "{err_multi}"
        );
        assert!(!err_multi.contains(dir.path().to_str().unwrap()));
        std::fs::remove_file(extra_wt.join("leftover.txt")).unwrap();

        // 4. `--commit 无` 時略過工作樹核對。
        let ok_none = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T04",
                "status": "done",
                "commits": ["无"],
                "changes": "纯调研",
                "verification": "已核对",
                "notes": "无代码改动",
            }),
        )
        .unwrap();
        assert_eq!(ok_none["ok"], true);

        // 5. 帶 `--allow-dirty "原因"` 時放行，並把原因寫進結論。
        let ok_allow = ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T05",
                "status": "done",
                "commits": [wt_short],
                "changes": "新增 feature.rs",
                "verification": "通过",
                "notes": "无额外事项",
                "allowDirty": "保留本地基准对比样本供下一批核对",
            }),
        )
        .unwrap();
        assert_eq!(ok_allow["ok"], true);
        let events = load_events(&state.store, &tm.id, 0).unwrap();
        let t05_done = events
            .iter()
            .find(|e| e.kind == "task_done" && e.payload["taskCode"] == "T05")
            .unwrap();
        let t05_text = t05_done.payload["text"].as_str().unwrap();
        assert!(
            t05_text.contains("工作树保留未提交文件说明：保留本地基准对比样本供下一批核对"),
            "{t05_text}"
        );

        // 非 done 狀態或空原因傳入 --allow-dirty 應明確拒絕。
        assert!(ipc_report(
            &state,
            &tm,
            &dev,
            &json!({"task": "T06", "status": "running", "summary": "进度", "allowDirty": "原因"})
        )
        .is_err());
        assert!(ipc_report(
            &state,
            &tm,
            &dev,
            &json!({
                "task": "T06",
                "status": "done",
                "commits": [wt_short],
                "changes": "a",
                "verification": "b",
                "notes": "c",
                "allowDirty": "   ",
            })
        )
        .is_err());

        // 6. git 逾時或失敗時不卡住、不阻擋，回傳 Unverified 供結論註明「未核对工作树」。
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let slow_git = dir.path().join("slow-git.sh");
            std::fs::write(&slow_git, "#!/bin/sh\nsleep 5\n").unwrap();
            std::fs::set_permissions(&slow_git, std::fs::Permissions::from_mode(0o755)).unwrap();
            let started = Instant::now();
            let outcome = verify_done_worktree_cleanliness_with(
                &slow_git,
                Duration::from_millis(120),
                &wt_dir,
                &main_dir,
                std::slice::from_ref(&wt_head),
                None,
            )
            .unwrap();
            assert_eq!(outcome, WorktreeCheckOutcome::Unverified);
            assert!(
                started.elapsed() < Duration::from_secs(2),
                "逾时后应立即结束子进程群组，实际耗时 {:?}",
                started.elapsed()
            );

            let fail_git = dir.path().join("fail-git.sh");
            std::fs::write(&fail_git, "#!/bin/sh\nexit 128\n").unwrap();
            std::fs::set_permissions(&fail_git, std::fs::Permissions::from_mode(0o755)).unwrap();
            let fail_outcome = verify_done_worktree_cleanliness_with(
                &fail_git,
                Duration::from_secs(1),
                &wt_dir,
                &main_dir,
                std::slice::from_ref(&wt_head),
                None,
            )
            .unwrap();
            assert_eq!(fail_outcome, WorktreeCheckOutcome::Unverified);
        }

        notice::clear_notice_memory(&tm.id);
    }

    #[test]
    fn updated_leader_and_member_prompts_include_new_guidance_without_increasing_length() {
        let cmd =
            "'/usr/local/lib/tap-code/current/tap-code-server' --data-dir '/var/lib/tap-code'";
        let members = vec![("后端".into(), "Codex".into(), true, "负责后端与测试".into())];
        let brief = leader_briefing("核心组", &members, cmd, Shell::Posix, true);
        assert!(brief.contains("不再通知中途进度，需要时用 team progress"));
        assert!(brief.contains("--notify-progress"));
        assert!(brief.contains("--allow-dirty"));
        assert!(brief.contains("git branch -D 删除已合入的来源与整合分支"));
        // 修改前同樣輸入的 leader_briefing 為 2,357 字元；確認常駐說明未超出原預算（現為 2,344 字元）。
        assert!(
            brief.chars().count() <= 2_357,
            "统筹常驻说明不应变长，当前 {} 字：\n{brief}",
            brief.chars().count()
        );

        let rules_block = rules::briefing_block(&rules::TeamRules::legacy(), Some("main"), false);
        let default_lines = rules::TeamRules::legacy().member_lines(Some("main"));
        let joined = default_lines.join("\n");
        assert!(joined.contains("工作树须无未提交文件"));
        // 修改前三條預設成員規則（含換行）合計 248 字元；確認未增加常駐長度（現為 238 字元）。
        assert!(
            joined.chars().count() <= 248,
            "成员常驻回报规则不应变长，当前 {} 字：\n{joined}",
            joined.chars().count()
        );
        let _ = rules_block;
    }
}
