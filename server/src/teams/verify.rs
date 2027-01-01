//! 團隊驗證：先固定內容再排隊；SQLite 的寫入交易決定去重、順序與資源名額。
use super::*;
use std::{
    collections::BTreeMap,
    fs,
    path::{Path as FsPath, PathBuf},
    process::Command,
    time::Instant,
};
mod runner;
pub use runner::worker;

const DAY: u64 = 86_400_000;
pub(super) const HISTORY_AGE_MS: u64 = 7 * DAY;
pub(super) const HISTORY_LIMIT: usize = 200;
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Definition {
    name: String,
    command: String,
    group: String,
    timeout_minutes: Option<u64>,
}
#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    verify: Vec<Definition>,
    verify_groups: BTreeMap<String, usize>,
}
pub(crate) fn config(value: Value) -> Result<Config> {
    let cfg: Config = serde_json::from_value(value).context("验证配置格式有误")?;
    let mut seen = HashSet::new();
    let label = |s: &str| {
        !s.is_empty() && s.trim() == s && s.len() <= 200 && !s.chars().any(char::is_control)
    };
    for def in &cfg.verify {
        if !label(&def.name)
            || !label(&def.group)
            || def.command.trim().is_empty()
            || def.command.contains('\0')
            || !seen.insert(&def.name)
            || !matches!(def.timeout_minutes, None | Some(1..=1440))
        {
            bail!("验证名称与资源组不能为空或包含控制字符，名称不能重复，命令不能为空，超时须为 1–1440 分钟");
        }
    }
    if cfg
        .verify_groups
        .iter()
        .any(|(group, limit)| !label(group) || !(1..=32).contains(limit))
    {
        bail!("验证资源组名称有误，或并发数不在 1–32 之间");
    }
    Ok(cfg)
}
fn verify_name_matches(
    actual: &str,
    wanted: &str,
    lang_cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> bool {
    let needle = wanted.trim();
    if actual == needle {
        return true;
    }
    // 插件停用（`lang_cfg` 為 `None`）時跳過簡繁等價，不載入語言轉換引擎。
    let Some(cfg) = lang_cfg else {
        return false;
    };
    if !crate::lang_convert::has_han(needle) {
        return false;
    }
    if crate::lang_convert::fold_for_match_with(actual, Some(cfg))
        == crate::lang_convert::fold_for_match_with(needle, Some(cfg))
    {
        return true;
    }
    if !cfg.has_custom_rules() {
        return false;
    }
    crate::lang_convert::fold_for_match(actual) == crate::lang_convert::fold_for_match(needle)
}

/// 依驗證名稱查找項目：先精確比對（不載入語言轉換引擎）；僅在插件啟用（`lang_cfg` 為 `Some`）
/// 且精確比對不到時做簡繁等價，命中多筆則回錯並列出候選名稱，不默默取第一筆。
fn resolve_verify_def(
    defs: Vec<Definition>,
    wanted: &str,
    lang_cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<Definition> {
    let needle = wanted.trim();
    if needle.is_empty() {
        bail!("找不到此验证项目");
    }
    if let Some(pos) = defs.iter().position(|d| d.name == needle) {
        return Ok(defs.into_iter().nth(pos).unwrap());
    }
    let Some(cfg) = lang_cfg else {
        bail!("找不到此验证项目");
    };
    if !crate::lang_convert::has_han(needle) {
        bail!("找不到此验证项目");
    }
    let find_folded =
        |config: Option<&crate::lang_convert::LangConvertConfig>| -> Result<Option<usize>> {
            let folded = crate::lang_convert::fold_for_match_with(needle, config);
            let indices: Vec<usize> = defs
                .iter()
                .enumerate()
                .filter(|(_, d)| {
                    crate::lang_convert::fold_for_match_with(&d.name, config) == folded
                })
                .map(|(idx, _)| idx)
                .collect();
            match indices.as_slice() {
                [] => Ok(None),
                [only] => Ok(Some(*only)),
                many => {
                    let names: Vec<&str> =
                        many.iter().map(|&idx| defs[idx].name.as_str()).collect();
                    bail!(
                        "验证名称「{needle}」匹配到多个项目：{}，请改用原名",
                        names.join("、")
                    );
                }
            }
        };
    if let Some(idx) = find_folded(Some(cfg))? {
        return Ok(defs.into_iter().nth(idx).unwrap());
    }
    if !cfg.has_custom_rules() {
        bail!("找不到此验证项目");
    }
    let Some(idx) = find_folded(None)? else {
        bail!("找不到此验证项目");
    };
    Ok(defs.into_iter().nth(idx).unwrap())
}

fn read_config(dir: &FsPath) -> Result<Option<Config>> {
    let file = crate::agents::files::actions(dir);
    match fs::symlink_metadata(&file.path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
        Ok(_) => {}
    }
    let opened =
        crate::agents::files::read(&file, None).map_err(|e| anyhow::anyhow!(e.message()))?;
    if !opened.exists {
        bail!("无法读取项目根目录的 tap-code.json");
    }
    if opened.content.trim().is_empty() {
        return Ok(Some(Config::default()));
    }
    config(serde_json::from_str(&opened.content)?).map(Some)
}

fn snapshot_config(repo: &FsPath, tree: &str) -> Result<Config> {
    let object = format!("{tree}:tap-code.json");
    let size = git(repo, None, &["cat-file", "-s", &object])
        .context("项目根目录与当前快照均未配置验证项目")?
        .parse::<usize>()?;
    if size > 1024 * 1024 {
        bail!("tap-code.json 超过 1 MB");
    }
    config(serde_json::from_str(&git(repo, None, &["show", &object])?)?)
}

fn definition_hash(command: &str, group: &str) -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for field in [command, group] {
        hash.update((field.len() as u64).to_be_bytes());
        hash.update(field.as_bytes());
    }
    format!("{:x}", hash.finalize())
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Job {
    id: String,
    team: String,
    name: String,
    group: String,
    limit: usize,
    command: String,
    timeout_minutes: u64,
    commit: String,
    tree: String,
    #[serde(default)]
    definition_hash: String,
    repo: PathBuf,
    #[serde(default)]
    branch: Option<String>,
    snapshot: PathBuf,
    log_path: PathBuf,
    requesters: Vec<String>,
    status: String,
    queued_at: u64,
    started_at: Option<u64>,
    finished_at: Option<u64>,
    exit_code: Option<i32>,
    tail: String,
    #[serde(default)]
    pending_delivery: Vec<String>,
    #[serde(default)]
    notice_pending: bool,
    #[serde(default)]
    notice_staged: bool,
    // 保留空陣列以標示已掃描完成，避免後續 save 重新寫入時遺失該鍵導致下次啟動重掃。
    #[serde(default)]
    failed_tests: Vec<String>,
    /// 最近一次被要求的時刻（毫秒）：新建、加入排隊中的工作、沿用既有結果都更新成那一刻；排隊時間不變（沿用時是原工作的）。
    /// 加這個欄位之前的工作沒有，對外照排隊時間。
    #[serde(default)]
    requested_at: Option<u64>,
    /// 每位要求者最近一次要求的時刻（會話 ID → 毫秒；從頁面要求的記在 [`PAGE_REQUESTER`]）：頁面照它只看統籌那一次，
    /// 認出統籌在批次改成整合中之後要求（含沿用）的驗證。整體的 [`Job::requested_at`] 分不出是誰要求的，所以另外記。
    #[serde(default)]
    requests: BTreeMap<String, u64>,
    /// 統筹按批次要求（`team verify --batch`）時記下的批次與當時的整合輪次（批次編號 → 輪次）。
    /// 新建與沿用都照那一次的要求寫入；兩個批次共用同一份快照時各記各的，不互相覆蓋。沒有按批次要求過時是空的。
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    batches: BTreeMap<String, u64>,
}

/// 從頁面要求（沒有會話）的那一次記在 `requests` 的這個鍵；會話 ID 不會是這個值。
const PAGE_REQUESTER: &str = "page";
impl Job {
    fn log_header(&self) -> String {
        format!(
            "{}\n",
            source_text(&self.repo, self.branch.as_deref(), &self.commit)
        )
    }
    fn duration(&self) -> u64 {
        self.started_at.map_or(0, |start| {
            self.finished_at.unwrap_or_else(now).saturating_sub(start)
        })
    }
    fn view(&self) -> Value {
        json!({"jobId":self.id,"id":self.id,"name":self.name,"group":self.group,"sourceDir":self.repo,"branch":self.branch,"commit":self.commit,"contentHash":self.tree,"status":self.status,"requesters":self.requesters,"queuedAt":self.queued_at,"requestedAt":self.requested_at.unwrap_or(self.queued_at),"requests":self.requests,"startedAt":self.started_at,"finishedAt":self.finished_at,"exitCode":self.exit_code,"durationMs":self.duration(),"tail":self.tail,"logPath":self.log_path})
    }
    fn active(&self) -> bool {
        matches!(self.status.as_str(), "queued" | "running")
    }
    /// 團隊通知裡彙總的那一條（`1. [验证结果] …`）。
    fn result(&self) -> String {
        format!("[验证结果] {}", self.outcome())
    }
    /// 直接送給要求者的那一則：以 `headers::VERIFY` 開頭，統籌頁照來源記錄畫成驗證結果的卡片，
    /// 不畫成使用者的泡泡。
    fn delivered(&self) -> String {
        format!("{VERIFY_HEAD}{}", self.outcome())
    }
    fn delivered_markdown(&self) -> String {
        let mut text = self.delivered();
        if self.status != "passed" {
            let path = self.log_path.to_string_lossy();
            let footer = format!("\n\n日志：{}", notice_markdown::inline_code(&path));
            if !self.tail.is_empty() {
                let limit = crate::queue::TEXT_LIMIT
                    .saturating_sub(text.chars().count() + footer.chars().count() + 2);
                text.push_str("\n\n");
                text.push_str(&notice_markdown::literal_block(&self.tail, limit));
            }
            text.push_str(&footer);
        }
        text
    }
    fn outcome(&self) -> String {
        format!(
            "{} · {} · 用时 {} 分钟",
            self.name,
            match self.status.as_str() {
                "passed" => "通过",
                "interrupted" => "已中断",
                _ => "失败",
            },
            self.duration().div_ceil(60_000)
        )
    }
}
/// 驗證結果直接送給要求者時的開頭。
pub(crate) const VERIFY_HEAD: &str = super::headers::VERIFY;
fn save(db: &rusqlite::Connection, job: &Job) -> Result<()> {
    db.execute("INSERT INTO team_verify(id,team,name,tree,resource,status,finished,data) VALUES(?1,?2,?3,?4,?5,?6,?7,?8) ON CONFLICT(id) DO UPDATE SET status=excluded.status,finished=excluded.finished,data=excluded.data",params![job.id,job.team,job.name,job.tree,job.group,job.status,job.finished_at,serde_json::to_string(job)?])?;
    Ok(())
}
fn event(db: &rusqlite::Connection, job: &Job) -> Result<()> {
    insert_event(db, &job.team, "verify", None, None, job.view())?;
    Ok(())
}
/// 交易內保存每次要求，傳回是否需要通知團隊。短時間重複要求不新增動態；只有可能改變膠囊快照的要求才推摘要。
fn reuse(
    db: &rusqlite::Transaction<'_>,
    job: &mut Job,
    session: Option<&str>,
    at: u64,
    batch: Option<&(String, u64)>,
) -> Result<bool> {
    // 沿用時照這一次的要求更新這批的輪次（原結果、排隊時間不變），與只更新要求者、要求時刻的做法一致。
    if let Some((batch_id, round)) = batch {
        job.batches.insert(batch_id.clone(), *round);
    }
    if let Some(sid) = session {
        if !job.requesters.iter().any(|requester| requester == sid) {
            if !job.active() {
                job.pending_delivery.push(sid.to_string());
            }
            job.requesters.push(sid.to_string());
        }
    }
    job.requested_at = Some(at);
    let previous = job
        .requests
        .insert(session.unwrap_or(PAGE_REQUESTER).to_string(), at);
    save(db, job)?;
    if previous.is_none_or(|last| at.saturating_sub(last) > DEDUP_WINDOW_MS) {
        event(db, job)?;
        return Ok(true);
    }
    if let Some(sid) = session {
        // 依名冊的原始角色辨認統籌席位，包含休假代理；不以是否仍在當值決定。
        let role: Option<String> = db
            .query_row(
                "SELECT role FROM team_members WHERE team_id=?1 AND session_id=?2",
                params![job.team, sid],
                |row| row.get(0),
            )
            .optional()?;
        if !role.as_deref().is_some_and(leadership::is_leadership_seat) {
            return Ok(false);
        }
    }
    db.execute(
        "UPDATE teams SET verify_request_revision=verify_request_revision+1 WHERE id=?1",
        [&job.team],
    )?;
    Ok(true)
}

fn jobs(db: &rusqlite::Connection, sql: &str, args: impl rusqlite::Params) -> Result<Vec<Job>> {
    let mut stmt = db.prepare(sql)?;
    let rows = stmt.query_map(args, |r| r.get::<_, String>(0))?;
    rows.map(|r| Ok(serde_json::from_str(&r?)?)).collect()
}
fn job_keys(
    db: &rusqlite::Connection,
    sql: &str,
    args: impl rusqlite::Params,
) -> Result<Vec<(String, String)>> {
    let mut stmt = db.prepare(sql)?;
    let rows = stmt.query_map(args, |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

fn get(db: &rusqlite::Connection, team: &str, id: &str) -> Result<Job> {
    jobs(
        db,
        "SELECT data FROM team_verify WHERE team=?1 AND id=?2",
        params![team, id],
    )?
    .pop()
    .context("验证工作不存在")
}
pub(super) fn counts(store: &Store, team: &str) -> Result<(usize, usize)> {
    Ok(store.0.lock().unwrap().query_row("SELECT COUNT(*) FILTER(WHERE status='running'),COUNT(*) FILTER(WHERE status='queued') FROM team_verify WHERE team=?1 AND status IN ('queued','running')",[team],|r|Ok((r.get(0)?,r.get(1)?)))?)
}
/// 只讀仍在排隊或執行的工作，不掃描歷史結果，也不載入快照資訊與日誌。
pub(super) fn active_requesters(store: &Store, team: &str) -> Result<HashMap<String, u64>> {
    requesters_in_progress(store, team, true)
}

/// 看守只看尚未完成的驗證；通知仍沿用包含待投影結果的版本。
pub(super) fn working_requesters(store: &Store, team: &str) -> Result<HashMap<String, u64>> {
    requesters_in_progress(store, team, false)
}

fn requesters_in_progress(
    store: &Store,
    team: &str,
    include_unstaged: bool,
) -> Result<HashMap<String, u64>> {
    let db = store.0.lock().unwrap();
    let mut stmt = db.prepare_cached(
        "WITH RECURSIVE active(session, queued_at) AS (
             SELECT r.value, json_extract(j.data, '$.queuedAt')
             FROM team_verify j, json_each(CASE WHEN json_valid(j.data) THEN j.data ELSE '{}' END, '$.requesters') r
             WHERE j.team=?1 AND (j.status IN ('queued','running')
               OR CASE WHEN ?2 AND json_valid(j.data) THEN
                  (json_extract(j.data, '$.noticePending')=1 AND COALESCE(json_extract(j.data, '$.noticeStaged'), 0)=0) END)
         ), lineage(current, ancestor) AS (
             SELECT session_id, session_id FROM team_members WHERE team_id=?1
             UNION
             SELECT l.current, json_extract(s.data, '$.replaces') FROM lineage l
             JOIN sessions s ON s.id = l.ancestor
             WHERE json_extract(s.data, '$.replaces') IS NOT NULL
         )
         SELECT session, CASE WHEN ?2 THEN MIN(queued_at) ELSE MAX(queued_at) END FROM (
             SELECT * FROM active UNION ALL
             SELECT l.current, a.queued_at FROM active a JOIN lineage l ON l.ancestor = a.session
         ) GROUP BY session",
    )?;
    let rows = stmt.query_map(params![team, include_unstaged], |row| {
        Ok((row.get(0)?, row.get(1)?))
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

fn root(state: &AppState) -> Result<PathBuf> {
    let path = state
        .sessions
        .data_dir()
        .context("数据目录不可用")?
        .join("verify");
    fs::create_dir_all(&path)?;
    Ok(path.canonicalize()?)
}

fn git(repo: &FsPath, index: Option<&FsPath>, args: &[&str]) -> Result<String> {
    let mut cmd = Command::new("git");
    cmd.current_dir(repo)
        .args(["-c", "core.hooksPath=/dev/null"])
        .args(args)
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_DIR")
        .env_remove("GIT_COMMON_DIR")
        .env_remove("GIT_WORK_TREE");
    if let Some(index) = index {
        cmd.env("GIT_INDEX_FILE", index);
    }
    let out = cmd.output()?;
    if !out.status.success() {
        bail!(
            "无法建立验证快照：{}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(String::from_utf8(out.stdout)?.trim_end().into())
}
struct Index(PathBuf);
impl Drop for Index {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}
fn capture(repo: &FsPath, root: &FsPath, id: &str) -> Result<(String, String)> {
    let index = Index(root.join(format!("{id}.index")));
    let commit = git(repo, None, &["rev-parse", "--verify", "HEAD^{commit}"])?;
    git(repo, Some(&index.0), &["read-tree", &commit])?;
    let exclude = root
        .parent()
        .and_then(|dir| dir.strip_prefix(repo).ok())
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| format!(":(exclude,top,literal){}", p.display()));
    let mut add = vec!["add", "-A", "--", "."];
    if let Some(path) = exclude.as_deref() {
        add.push(path);
    }
    git(repo, Some(&index.0), &add)?;
    let tree = git(repo, Some(&index.0), &["write-tree"])?;
    Ok((commit, tree))
}
fn remove_snapshot(repo: &FsPath, path: &FsPath) {
    if path.exists() {
        let result = git(
            repo,
            None,
            &["worktree", "remove", "--force", path.to_str().unwrap_or("")],
        );
        if let Err(e) = result {
            crate::log_warn!("无法移除验证快照：{e:#}");
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Request {
    name: String,
    session_id: Option<String>,
    #[serde(default)]
    rerun: bool,
    /// 重新運行某筆歷史驗證時帶上原工作 ID：依原工作記錄的倉庫／工作樹目錄與分支核對，避免落回團隊主目錄產生假綠燈。
    #[serde(default)]
    rerun_of: Option<String>,
    /// 按批次驗證（`team verify --batch`）：只限統筹席位，批次要正在整合。
    #[serde(default)]
    batch: Option<String>,
}

/// 讀批次目前的整合輪次：批次要在這個團隊裡、正在整合。傳回正規化的批次編號與輪次。
fn integrating_batch(
    db: &rusqlite::Connection,
    team_id: &str,
    hint: &str,
) -> Result<(String, u64)> {
    let batches = super::dashboard::read_batches(db, team_id)?;
    let batch = super::dashboard::find_batch(&batches, hint)
        .with_context(|| format!("找不到批次 {}", hint.trim()))?;
    if batch.status != "integrating" {
        bail!(
            "批次 {id} 不在整合中（{}），不能按批次验证；请先用 team batch set --id {id} --status integrating 进入整合",
            super::dashboard::batch_status_text(&batch.status),
            id = batch.id
        );
    }
    Ok((batch.id.clone(), batch.integration_round))
}

/// 按批次驗證的回覆多一行，說明記在哪一批的第幾輪。
fn note_batch(result: &mut Value, bound: Option<&(String, u64)>) {
    if let Some((batch_id, round)) = bound {
        let text = format!(
            "{}\n已记为批次 {batch_id} 第 {round} 轮整合的验证",
            result["text"].as_str().unwrap_or_default()
        );
        result["text"] = json!(text);
    }
}
fn source(
    state: &AppState,
    team: &TeamRecord,
    project: &Project,
    session: Option<&str>,
) -> Result<(PathBuf, Option<String>, Option<PathBuf>)> {
    let mut path = PathBuf::from(&project.path);
    let mut resolved_session = None;
    let mut expected_root = None;
    if let Some(session) = session {
        let members = load_members(&state.store, &team.id)?;
        let Some(member) = requester(&state.store, &members, session) else {
            bail!("要求者不是本团队成员");
        };
        resolved_session = Some(member.session_id.clone());
        let info = current_info(&state.sessions, &state.store, &member.session_id)
            .or_else(|| current_info(&state.sessions, &state.store, session));
        if let Some(info) = info {
            if info.directory.is_none() {
                if let Some(wt) = &info.worktree {
                    expected_root = Some(PathBuf::from(&wt.path));
                }
            }
            path = crate::worktree::cli_dir(&info, std::slice::from_ref(project))
                .context("找不到工作目录")?
                .into();
            if !path.exists() {
                bail!("成员工作目录已不存在，无法运行验证");
            }
        } else if member.use_worktree && team.auto_worktree {
            bail!("该成员尚未建立工作树，无法按其工作目录运行验证");
        }
    }
    Ok((path, resolved_session, expected_root))
}

fn rerun_target(
    state: &AppState,
    team: &TeamRecord,
    project: &Project,
    job_id: &str,
    expected_name: &str,
    session: Option<&str>,
) -> Result<(PathBuf, Option<String>, Option<String>)> {
    let original = get(&state.store.0.lock().unwrap(), &team.id, job_id)?;
    let lang_cfg = state.plugins.lang_convert_active_config();
    if !verify_name_matches(&original.name, expected_name, lang_cfg.as_ref()) {
        bail!("原验证记录与当前验证项目不一致");
    }
    let resolved_session = if let Some(session) = session {
        let members = load_members(&state.store, &team.id)?;
        let Some(member) = requester(&state.store, &members, session) else {
            bail!("要求者不是本团队成员");
        };
        Some(member.session_id.clone())
    } else {
        None
    };
    if !original.repo.is_absolute() || !original.repo.exists() {
        bail!("原验证所在的工作目录已不存在，无法按原目标重新运行");
    }
    if common_dir(&original.repo).context("原验证所在目录不属于本团队的项目")?
        != common_dir(FsPath::new(&project.path)).context("无法确认团队项目所属的 Git 仓库")?
    {
        bail!("原验证所在目录不属于本团队的项目");
    }
    let toplevel = PathBuf::from(
        git(&original.repo, None, &["rev-parse", "--show-toplevel"])
            .context("原验证所在目录不是 Git 工作目录")?,
    );
    if toplevel.canonicalize()? != original.repo.canonicalize()? {
        bail!("原验证所在的工作树已失效，无法按原目标重新运行");
    }
    Ok((toplevel, original.branch, resolved_session))
}
fn common_dir(dir: &FsPath) -> Result<PathBuf> {
    let common = git(dir, None, &["rev-parse", "--git-common-dir"])?;
    Ok(dir.join(common).canonicalize()?)
}

fn source_text(repo: &FsPath, branch: Option<&str>, commit: &str) -> String {
    format!(
        "快照来源：{} · 分支：{} · 提交：{commit}",
        repo.display(),
        match branch {
            Some("HEAD") => "分离的 HEAD",
            None => "未记录",
            Some(name) => name,
        }
    )
}

fn request(
    state: &AppState,
    team: &TeamRecord,
    req: Request,
    cwd: Option<&FsPath>,
    route: Option<&leadership::Route>,
) -> Result<Value> {
    if team.status == "archived" {
        bail!("团队已归档");
    }
    let dir = root(state)?;
    let project = find_project(&state.store, &team.project_id)?;
    let rerun_of = req
        .rerun_of
        .as_deref()
        .map(str::trim)
        .filter(|id| !id.is_empty());
    let rerun = req.rerun || rerun_of.is_some();
    let batch_hint = req
        .batch
        .as_deref()
        .map(str::trim)
        .filter(|hint| !hint.is_empty())
        .map(str::to_string);
    if batch_hint.is_some() && route.is_none() {
        bail!("只有统筹可以按批次验证");
    }
    let (repo, expected_branch, session_id) = if let Some(cwd) = cwd {
        if !cwd.is_absolute()
            || common_dir(cwd).context("当前目录不属于本团队的项目")?
                != common_dir(FsPath::new(&project.path))
                    .context("无法确认团队项目所属的 Git 仓库")?
        {
            bail!("当前目录不属于本团队的项目");
        }
        let toplevel = PathBuf::from(
            git(cwd, None, &["rev-parse", "--show-toplevel"])
                .context("当前目录不是 Git 工作目录")?,
        );
        (toplevel, None, req.session_id)
    } else if let Some(orig_id) = rerun_of {
        rerun_target(
            state,
            team,
            &project,
            orig_id,
            &req.name,
            req.session_id.as_deref(),
        )?
    } else {
        let (source_dir, resolved_session, expected_root) =
            source(state, team, &project, req.session_id.as_deref())?;
        let toplevel = PathBuf::from(git(&source_dir, None, &["rev-parse", "--show-toplevel"])?);
        if let Some(expected_root) = expected_root {
            if !expected_root.exists()
                || toplevel.canonicalize()? != expected_root.canonicalize()?
            {
                bail!("成员工作树已失效，无法按其工作目录运行验证");
            }
        }
        (toplevel, None, resolved_session)
    };
    let id = Uuid::new_v4().to_string();
    let path = dir.join(format!("{id}.worktree"));
    let wanted = req.name;
    let locks = team_locks(&team.id);
    let _slow = hold(&locks.slow);
    if let Some(route) = route {
        let db = state.store.0.lock().unwrap();
        route.require(&db)?;
        // 先擋掉不在整合中的批次，免得白建快照；交易裡會再讀一次並綁定當下的輪次。
        if let Some(hint) = batch_hint.as_deref() {
            integrating_batch(&db, &team.id, hint)?;
        }
    }
    let branch = git(&repo, None, &["rev-parse", "--abbrev-ref", "HEAD"])?;
    if let Some(expected) = expected_branch
        .as_deref()
        .filter(|name| !name.is_empty() && *name != "HEAD")
    {
        if branch != expected {
            let current = if branch == "HEAD" {
                "分离的 HEAD"
            } else {
                branch.as_str()
            };
            bail!(
                "原验证分支为「{expected}」，当前目录位于「{current}」，请切回原分支后再重新运行"
            );
        }
    }
    let (commit, tree) = capture(&repo, &dir, &id)?;
    let cfg = match read_config(FsPath::new(&project.path))? {
        Some(cfg) => cfg,
        None => snapshot_config(&repo, &tree)?,
    };
    let lang_cfg = state.plugins.lang_convert_active_config();
    let def = resolve_verify_def(cfg.verify, &wanted, lang_cfg.as_ref())?;
    let limit = cfg.verify_groups.get(&def.group).copied().unwrap_or(1);
    let hash = definition_hash(&def.command, &def.group);
    {
        let mut db = state.store.0.lock().unwrap();
        let tx = db.transaction()?;
        if let Some(route) = route {
            route.require(&tx)?;
        }
        let matching = jobs(&tx,"SELECT data FROM team_verify WHERE team=?1 AND name=?2 AND tree=?3
             AND (status IN ('queued','running') OR (?4=0 AND finished>=?5 AND status IN ('passed','failed')))
             AND (json_extract(data,'$.definitionHash')=?6 OR
                  (COALESCE(json_extract(data,'$.definitionHash'),'')='' AND resource=?7 AND json_extract(data,'$.command')=?8))
             ORDER BY (status IN ('queued','running')) DESC,rowid DESC LIMIT 1",params![team.id,def.name,tree,rerun,now().saturating_sub(DAY),hash,def.group,def.command])?.pop();
        if let Some(mut job) = matching {
            let bound = batch_hint
                .as_deref()
                .map(|hint| integrating_batch(&tx, &team.id, hint))
                .transpose()?;
            let notify = reuse(&tx, &mut job, session_id.as_deref(), now(), bound.as_ref())?;
            let mut result = reply(&tx, &job, !job.active())?;
            result["source"] = json!({"sourceDir":repo,"branch":branch,"commit":commit});
            let requested = source_text(&repo, Some(&branch), &commit);
            result["text"] = json!(format!(
                "本次请求的{requested}\n{}",
                result["text"].as_str().unwrap_or_default()
            ));
            note_batch(&mut result, bound.as_ref());
            crate::log_info!("验证请求共用工作 {}，{requested}", job.id);
            tx.commit()?;
            if notify {
                // 統籌或頁面的要求即使沒有時間線事件，也會以摘要序號讓膠囊重讀。
                bump_revision();
            }
            return Ok(result);
        }
    }
    // 按批次要求時，寫入驗證記錄的那個交易裡綁定的批次與輪次（回覆多一行說明）。
    let mut bound = None;
    let job = {
        git(
            &repo,
            None,
            &[
                "worktree",
                "add",
                "--detach",
                "--no-checkout",
                path.to_str().context("快照路径有误")?,
                &commit,
            ],
        )?;
        let queued = now();
        let mut job = Job {
            id: id.clone(),
            team: team.id.clone(),
            name: def.name,
            group: def.group,
            limit,
            command: def.command,
            timeout_minutes: def.timeout_minutes.unwrap_or(60),
            commit,
            tree,
            definition_hash: hash,
            repo,
            branch: Some(branch),
            snapshot: path,
            log_path: dir.join(format!("{id}.log")),
            requesters: session_id.clone().into_iter().collect(),
            status: "queued".into(),
            queued_at: queued,
            started_at: None,
            finished_at: None,
            exit_code: None,
            tail: String::new(),
            pending_delivery: Vec::new(),
            notice_pending: false,
            notice_staged: false,
            failed_tests: Vec::new(),
            requested_at: Some(queued),
            requests: BTreeMap::from([(
                session_id.unwrap_or_else(|| PAGE_REQUESTER.to_string()),
                queued,
            )]),
            batches: BTreeMap::new(),
        };
        let mut persist = |job: &mut Job| -> Result<()> {
            git(
                &job.snapshot,
                None,
                &["read-tree", "--reset", "-u", &job.tree],
            )?;
            fs::write(&job.log_path, job.log_header())?;
            let mut db = state.store.0.lock().unwrap();
            let tx = db.transaction()?;
            if let Some(route) = route {
                route.require(&tx)?;
            }
            // 與寫入驗證記錄同一個交易讀輪次：途中批次離開整合中時這次要求被拒，不記錯的輪次。
            if let Some(hint) = batch_hint.as_deref() {
                let (batch_id, round) = integrating_batch(&tx, &team.id, hint)?;
                job.batches.insert(batch_id.clone(), round);
                bound = Some((batch_id, round));
            }
            save(&tx, job)?;
            event(&tx, job)?;
            tx.commit()?;
            Ok(())
        };
        if let Err(err) = persist(&mut job) {
            remove_snapshot(&job.repo, &job.snapshot);
            let _ = fs::remove_file(&job.log_path);
            return Err(err);
        }
        job
    };
    bump_revision();
    let db = state.store.0.lock().unwrap();
    let mut result = reply(&db, &get(&db, &team.id, &job.id)?, false)?;
    note_batch(&mut result, bound.as_ref());
    Ok(result)
}
fn reply(db: &rusqlite::Connection, job: &Job, cached: bool) -> Result<Value> {
    let position:usize=db.query_row("SELECT COUNT(*) FROM team_verify WHERE resource=?1 AND status='queued' AND rowid<=(SELECT rowid FROM team_verify WHERE id=?2)",params![job.group,job.id],|r|r.get(0))?;
    let text = match job.status.as_str() {
        "queued" => format!("已加入队列，第 {position} 位"),
        "running" => format!(
            "正在执行，已等待 {} 分钟",
            now().saturating_sub(job.queued_at) / 60000
        ),
        _ => format!(
            "已有结果：{}（{}）",
            match job.status.as_str() {
                "passed" => "通过",
                "interrupted" => "已中断",
                _ => "失败",
            },
            jiff::Timestamp::from_millisecond(job.finished_at.unwrap_or(0) as i64)?
        ),
    };
    let text = format!(
        "{text}\n工作的{}",
        source_text(&job.repo, job.branch.as_deref(), &job.commit)
    );
    Ok(
        json!({"ok":true,"job":job.view(),"source":{"sourceDir":job.repo,"branch":job.branch,"commit":job.commit},"cached":cached,"position":position,"text":text}),
    )
}

pub(super) async fn submit(
    State(state): State<Arc<AppState>>,
    Path(team): Path<String>,
    Json(req): Json<Request>,
) -> ApiResult<Json<Value>> {
    blocking(move || {
        let team = load_team(&state.store, &team)?.context("团队不存在")?;
        request(&state, &team, req, None, None).map(Json)
    })
    .await
}
/// 供面板彙總讀取專案 `tap-code.json` 宣告的驗證名稱順序（讀不到或沒設定時回空清單）。
pub(super) fn configured_names(dir: &FsPath) -> Vec<String> {
    read_config(dir)
        .ok()
        .flatten()
        .map(|cfg| cfg.verify.into_iter().map(|def| def.name).collect())
        .unwrap_or_default()
}

/// 單次失敗日誌最多留下的失敗測試名稱數。
const FAILED_TESTS_LIMIT: usize = 50;
/// 單份本機驗證日誌逐行解析的位元組上限（避免極端大檔佔用過多 I/O）。
const FAILED_TESTS_SCAN_BYTES: u64 = 4 * 1024 * 1024;

/// 從本機驗證日誌文字解析失敗的測試名稱（最多 50 項，去重並保留出現順序）。
/// 只看日誌文字內容，不讀任何專案路徑，也不讀遠端檔案。
/// 支援三種樣式：
/// 1. `^失败：(.+)$`（後端驗證腳本輸出的失敗摘要）
/// 2. `^test (\S+) \.\.\. FAILED$`（cargo 原始輸出）
/// 3. `^(\S+\.dart) :: (.+)$`（本倉庫 `app/tool/test_all.sh` 的失敗清單）
pub(crate) fn parse_failed_tests(log_text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for raw_line in log_text.lines() {
        if out.len() >= FAILED_TESTS_LIMIT {
            break;
        }
        let line = raw_line.trim_end_matches('\r').trim();
        let found = if let Some(rest) = line.strip_prefix("失败：") {
            let name = rest.trim();
            (!name.is_empty()).then(|| name.to_string())
        } else if let Some(rest) = line
            .strip_prefix("test ")
            .and_then(|s| s.strip_suffix(" ... FAILED"))
        {
            let name = rest.trim();
            (!name.is_empty() && !name.contains(char::is_whitespace)).then(|| name.to_string())
        } else if let Some((file, test_name)) = line.split_once(" :: ") {
            let file = file.trim();
            let test_name = test_name.trim();
            (file.ends_with(".dart")
                && !file.is_empty()
                && !file.contains(char::is_whitespace)
                && !test_name.is_empty())
            .then(|| format!("{file} :: {test_name}"))
        } else {
            None
        };
        if let Some(name) = found {
            if seen.insert(name.clone()) {
                out.push(name);
            }
        }
    }
    out
}

/// 逐行讀取本機驗證日誌並解析失敗測試名稱；檔案不存在或無法讀取時回空清單。
pub(crate) fn parse_failed_tests_file(path: &FsPath) -> Vec<String> {
    use std::io::{BufRead, BufReader, Read};
    let Ok(file) = fs::File::open(path) else {
        return Vec::new();
    };
    let mut reader = BufReader::new(file.take(FAILED_TESTS_SCAN_BYTES));
    let mut buf = String::new();
    let mut line = String::new();
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => buf.push_str(&line),
        }
    }
    parse_failed_tests(&buf)
}

/// 資料庫啟動升級時，為舊版尚未寫入 `data.failedTests` 的失敗驗證工作一次回填失敗測試名稱。
/// 解析不出名稱或本機日誌已不存在時亦寫入空陣列 `[]`，避免下次啟動重複掃描。
pub(crate) fn backfill_failed_tests(conn: &rusqlite::Connection) -> Result<()> {
    let mut stmt = conn.prepare(
        "SELECT id, json_extract(data, '$.logPath')
         FROM team_verify
         WHERE status = 'failed'
           AND json_valid(data)
           AND json_extract(data, '$.failedTests') IS NULL",
    )?;
    let pending: Vec<(String, Option<String>)> = stmt
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    drop(stmt);
    if pending.is_empty() {
        return Ok(());
    }
    let mut update = conn.prepare(
        "UPDATE team_verify SET data = json_set(data, '$.failedTests', json(?1)) WHERE id = ?2",
    )?;
    for (id, log_path) in pending {
        let tests = log_path
            .as_deref()
            .filter(|p| !p.trim().is_empty())
            .map(|p| parse_failed_tests_file(FsPath::new(p)))
            .unwrap_or_default();
        let encoded = serde_json::to_string(&tests)?;
        update.execute(params![encoded, id])?;
    }
    Ok(())
}

pub(super) async fn list(
    State(state): State<Arc<AppState>>,
    Path(team): Path<String>,
) -> ApiResult<Json<Value>> {
    blocking(move||{let team=load_team(&state.store,&team)?.context("团队不存在")?;let project=find_project(&state.store,&team.project_id)?;let cfg=read_config(FsPath::new(&project.path))?.unwrap_or_default();let db=state.store.0.lock().unwrap();let mut all=jobs(&db,"SELECT data FROM team_verify WHERE team=?1 AND status IN ('running','queued') ORDER BY rowid",[&team.id])?;all.extend(jobs(&db,"SELECT data FROM team_verify WHERE team=?1 AND finished IS NOT NULL ORDER BY finished DESC,rowid DESC LIMIT 50",[&team.id])?);Ok(Json(json!({"verify":cfg.verify,"verifyGroups":cfg.verify_groups,"jobs":all.iter().map(Job::view).collect::<Vec<_>>()})))}).await
}
#[derive(Deserialize)]
pub(super) struct LogQuery {
    tail: Option<usize>,
}
pub(super) async fn log(
    State(state): State<Arc<AppState>>,
    Path((team, id)): Path<(String, String)>,
    Query(query): Query<LogQuery>,
) -> ApiResult<String> {
    blocking(move || {
        let job = get(&state.store.0.lock().unwrap(), &team, &id)?;
        runner::read_log(&job.log_path, query.tail)
    })
    .await
}

pub(super) fn ipc(
    state: &AppState,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    if let Some(id) = req["jobId"].as_str() {
        let db = state.store.0.lock().unwrap();
        return reply(&db, &get(&db, &team.id, id)?, false);
    }
    // 誰能發起照團隊規則的 `verify.who`：`leader`（舊團隊與推薦值）時
    // 只有當值統籌（或當值代理統籌）能發起，成員不可（含 --rerun）；`anyone` 時成員也能發起。統籌席位一律
    // 要在當值期間、以職務身分發起。
    let route = if leadership::is_leadership_seat(&member.role) {
        Some(leadership::require_effective_caller(
            &state.store.0.lock().unwrap(),
            &team.id,
            &member.session_id,
        )?)
    } else if super::rules::load(&state.store, &team.id)?
        .rules
        .verify_leader_only()
    {
        bail!("验证由统筹在整合分支统一执行，成员不能要求验证");
    } else {
        None
    };
    request(
        state,
        team,
        Request {
            name: req["name"].as_str().context("缺少验证名称")?.into(),
            session_id: Some(member.session_id.clone()),
            rerun: req["rerun"].as_bool().unwrap_or(false),
            rerun_of: None,
            batch: req["batch"].as_str().map(str::to_string),
        },
        req.get("cwd")
            .map(|cwd| cwd.as_str().map(FsPath::new).context("当前目录格式有误"))
            .transpose()?,
        route.as_ref(),
    )
}
pub fn cli(
    data: &FsPath,
    team: Option<&str>,
    name: &str,
    rerun: bool,
    wait: u64,
    batch: Option<&str>,
) -> Result<()> {
    let mut resp = ipc_call(
        data,
        json!({"team":"verify","teamId":team,"name":name,"rerun":rerun,"batch":batch,"cwd":std::env::current_dir().context("无法读取当前工作目录")?}),
        "提交验证失败",
    )?;
    let id = resp["job"]["id"].clone();
    let deadline = Instant::now() + Duration::from_secs(wait.min(30) * 60);
    loop {
        println!(
            "{} · {} · {}",
            resp["text"].as_str().unwrap_or_default(),
            id.as_str().unwrap_or_default(),
            resp["job"]["logPath"].as_str().unwrap_or_default()
        );
        if !matches!(resp["job"]["status"].as_str(), Some("queued" | "running")) {
            if resp["job"]["status"] != "passed" {
                bail!("验证未通过");
            }
            break;
        }
        if Instant::now() >= deadline {
            break;
        }
        loop {
            std::thread::sleep(
                Duration::from_millis(500).min(deadline.saturating_duration_since(Instant::now())),
            );
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Ok(());
            }
            resp = crate::approvals::send_ipc_with_timeout(
                data,
                &json!({"team":"verify","teamId":team,"jobId":id}),
                remaining,
            )?;
            if resp["ok"] != true {
                bail!("{}", resp["error"].as_str().unwrap_or("读取验证结果失败"));
            }
            if !matches!(resp["job"]["status"].as_str(), Some("queued" | "running"))
                || Instant::now() >= deadline
            {
                break;
            }
        }
    }
    Ok(())
}

fn claim(store: &Store) -> Result<Vec<Job>> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let active = jobs(
        &tx,
        "SELECT data FROM team_verify WHERE status IN ('queued','running') ORDER BY rowid",
        [],
    )?;
    let mut used: HashMap<String, usize> = HashMap::new();
    let mut limits: HashMap<String, usize> = HashMap::new();
    for job in &active {
        limits
            .entry(job.group.clone())
            .and_modify(|n| *n = (*n).min(job.limit))
            .or_insert(job.limit);
        if job.status == "running" {
            *used.entry(job.group.clone()).or_default() += 1;
        }
    }
    let mut claimed = Vec::new();
    for mut job in active {
        if job.status != "queued" {
            continue;
        }
        let n = used.entry(job.group.clone()).or_default();
        if *n >= limits[&job.group] {
            continue;
        }
        *n += 1;
        job.status = "running".into();
        job.started_at = Some(now());
        save(&tx, &job)?;
        event(&tx, &job)?;
        claimed.push(job);
    }
    tx.commit()?;
    if !claimed.is_empty() {
        bump_revision();
    }
    Ok(claimed)
}

fn finish(
    state: &AppState,
    job: &Job,
    status: &str,
    code: Option<i32>,
    reason: Option<&str>,
) -> Result<()> {
    use std::io::Write;
    if let Some(reason) = reason {
        if let Ok(mut file) = fs::OpenOptions::new().append(true).open(&job.log_path) {
            if file.metadata()?.len() < 20 * 1024 * 1024 - 2048 {
                let _ = writeln!(file, "\n{}", reason.chars().take(400).collect::<String>());
            }
        }
    }
    let tail = runner::read_log(&job.log_path, Some(30)).unwrap_or_default();
    let header = job.log_header();
    let tail = if tail == header.trim_end_matches('\n') {
        ""
    } else {
        tail.strip_prefix(&header).unwrap_or(&tail)
    };
    let tail = tail
        .chars()
        .rev()
        .take(6000)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<String>();
    // 在全域資料庫鎖外解析失敗測試名稱（上限 4 MB），避免持鎖期間阻塞其他資料庫存取。
    let failed_tests = if status == "failed" {
        parse_failed_tests_file(&job.log_path)
    } else {
        Vec::new()
    };
    let mut db = state.store.0.lock().unwrap();
    let tx = db.transaction()?;
    let mut latest = get(&tx, &job.team, &job.id)?;
    if latest.status != "running" {
        return Ok(());
    }
    latest.status = status.into();
    latest.finished_at = Some(now());
    latest.exit_code = code;
    latest.tail = tail;
    latest.failed_tests = failed_tests;
    latest.pending_delivery = latest.requesters.clone();
    latest.notice_pending = true;
    latest.notice_staged = false;
    save(&tx, &latest)?;
    event(&tx, &latest)?;
    tx.commit()?;
    drop(db);
    bump_revision();
    remove_snapshot(&job.repo, &job.snapshot);
    Ok(())
}

/// 送達事件與驗證回報一併落盤；重啟時已送達的工作不再重建。
pub(super) fn acknowledge_notices(
    db: &rusqlite::Connection,
    team_id: &str,
    payload: &Value,
) -> Result<()> {
    for id in payload["entries"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|entry| entry["verifyJobId"].as_str())
    {
        clear_leader_notices(db, team_id, Some(id))?;
    }
    Ok(())
}

pub(super) fn clear_leader_notices(
    db: &rusqlite::Connection,
    team_id: &str,
    job_id: Option<&str>,
) -> Result<()> {
    db.execute(
        "UPDATE team_verify SET data=json_set(data,'$.noticePending',json('false'))
         WHERE team=?1 AND (?2 IS NULL OR id=?2)
           AND CASE WHEN json_valid(data) THEN json_extract(data,'$.noticePending')=1 END",
        params![team_id, job_id],
    )?;
    notice::clear_verification_buffer(db, team_id, job_id)?;
    Ok(())
}

pub(super) fn discard_leader_notice(store: &Store, team_id: &str, job_id: &str) -> Result<()> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    clear_leader_notices(&tx, team_id, Some(job_id))?;
    tx.commit()?;
    drop(db);
    notice::forget_verification_notice(team_id, job_id);
    Ok(())
}

pub(super) fn discard_team_leader_notices(store: &Store, team_id: &str) -> Result<()> {
    clear_leader_notices(&store.0.lock().unwrap(), team_id, None)
}

fn requester<'a>(
    store: &Store,
    members: &'a [TeamMemberRecord],
    sid: &str,
) -> Option<&'a TeamMemberRecord> {
    members.iter().find(|m| m.session_id == sid).or_else(|| {
        let replacement = latest_replacement(store, sid)?;
        members.iter().find(|m| m.session_id == replacement.id)
    })
}

fn direct_queued(store: &Store, job: &Job, route: &leadership::Route) -> Result<bool> {
    Ok(store.session_queue(&route.session_id)?.iter().any(|item| {
        item.team_notice.as_ref().is_some_and(|notice| {
            notice.team_id == job.team
                && notice.payload["directVerification"] == true
                && notice.payload["jobId"] == job.id
        }) && route.covers_queued(item.leader_route.as_ref())
    }))
}

/// 呼叫時持有團隊 write。結果仍記為待送；重啟時查既有佇列，沒有同一工作才補送。
fn stage_leader_notice(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    members: &[TeamMemberRecord],
    job: &Job,
    restoring: bool,
) -> Result<()> {
    if !job.notice_pending || (job.notice_staged && !restoring) {
        return Ok(());
    }
    let duty = leadership::load(store, &team.id)?;
    let leader = members.iter().find(|m| duty.is_effective(&m.session_id));
    if team.status == "archived"
        || !team.notify_leader
        || (leader.is_none() && !duty.is_frozen() && duty.leadership_epoch == 0)
    {
        discard_team_leader_notices(store, &team.id)?;
        notice::clear_notice_memory(&team.id);
        return Ok(());
    }
    let Some(leader) = leader else {
        return Ok(());
    };
    let requesters: Vec<_> = job
        .requesters
        .iter()
        .filter_map(|sid| requester(store, members, sid))
        .collect();
    // 只有實際入列到現任的直接回報可取代團隊通知。仍須直送時讓下方的寫入路徑負責記帳。
    if job.pending_delivery.iter().any(|sid| {
        requester(store, members, sid).is_some_and(|m| m.session_id == leader.session_id)
    }) {
        return Ok(());
    }
    let route = duty.route(&team.id).context("团队没有当值统筹")?;
    let direct = direct_queued(store, job, &route)?;
    let already_queued = if restoring && !direct {
        store.session_queue(&leader.session_id)?.iter().any(|item| {
            route.covers_queued(item.leader_route.as_ref())
                && item.team_notice.as_ref().is_some_and(|notice| {
                    notice.team_id == team.id
                        && notice.payload["entries"].as_array().is_some_and(|entries| {
                            entries.iter().any(|entry| entry["verifyJobId"] == job.id)
                        })
                })
        })
    } else {
        false
    };
    if !direct && !already_queued {
        let result = job.result();
        if requesters.is_empty() || restoring {
            let member = requesters
                .first()
                .copied()
                .or_else(|| {
                    members
                        .iter()
                        .find(|m| !leadership::is_leadership_seat(&m.role))
                })
                .unwrap_or(leader);
            queue_notice(
                store,
                team,
                member,
                Notice::verification(member, &job.id, &result, None),
            );
        } else {
            for member in requesters {
                let inactive = leadership::is_leadership_seat(&member.role)
                    || member.on_vacation()
                    || member.sleeping_at.is_some()
                    || running_runtime(sessions, &member.session_id).is_none();
                if !queue_notice(
                    store,
                    team,
                    member,
                    Notice::verification(member, &job.id, &result, Some(inactive)),
                ) {
                    // 這份共用結果已被淘汰，不再從其他請求者重建副本。
                    break;
                }
            }
        }
    }
    let db = store.0.lock().unwrap();
    let mut latest = get(&db, &job.team, &job.id)?;
    latest.notice_staged = true;
    // 已有現任的直接回報時，不再另外走團隊通知。
    latest.notice_pending &= !direct;
    save(&db, &latest)
}

fn restore_leader_notices(sessions: &Manager, store: &Store) -> Result<()> {
    let pending = job_keys(
        &store.0.lock().unwrap(),
        "SELECT team,id FROM team_verify WHERE finished>=?1
           AND CASE WHEN json_valid(data) THEN json_extract(data,'$.noticePending')=1 ELSE 1 END
         ORDER BY finished,rowid",
        [now().saturating_sub(HISTORY_AGE_MS)],
    )?;
    for (team_id, job_id) in pending {
        let locks = team_locks(&team_id);
        let _write = hold(&locks.write);
        let restore = || -> Result<()> {
            if let Some(team) = load_team(store, &team_id)? {
                let members = load_members(store, &team_id)?;
                let job = get(&store.0.lock().unwrap(), &team_id, &job_id)?;
                stage_leader_notice(sessions, store, &team, &members, &job, true)?;
            } else {
                discard_team_leader_notices(store, &team_id)?;
                notice::clear_notice_memory(&team_id);
            }
            Ok(())
        };
        if let Err(error) = restore() {
            crate::log_warn!("未能恢复验证通知 {job_id}：{error:#}");
        }
    }
    Ok(())
}

/// 單筆中斷工作無法還原時，不讓它佔用資源組或攔住別隊的驗證。
fn recover_running_jobs(state: &AppState) -> Result<()> {
    let abandoned = job_keys(
        &state.store.0.lock().unwrap(),
        "SELECT team,id FROM team_verify WHERE status='running' ORDER BY rowid",
        [],
    )?;
    for (team, id) in abandoned {
        let job = get(&state.store.0.lock().unwrap(), &team, &id);
        let result = job.and_then(|job| {
            finish(
                state,
                &job,
                "interrupted",
                None,
                Some("后端重新启动，验证已中断"),
            )
        });
        if let Err(error) = result {
            crate::log_warn!("未能恢复中断的验证工作 {id}：{error:#}");
            if let Err(error) = state.store.0.lock().unwrap().execute(
                "UPDATE team_verify SET status='interrupted', finished=?2,
                     data=CASE WHEN json_valid(data) THEN json_set(data,'$.status','interrupted','$.finishedAt',?2) ELSE data END
                 WHERE id=?1 AND status='running'",
                params![id, now()],
            ) {
                crate::log_warn!("未能释放中断的验证工作 {id} 的资源名额：{error:#}");
            }
        }
    }
    Ok(())
}

fn waiting_deliveries(store: &Store) -> Result<Vec<Job>> {
    let db = store.0.lock().unwrap();
    let mut stmt = db.prepare_cached(
        "SELECT data FROM team_verify WHERE finished IS NOT NULL AND CASE WHEN json_valid(data) THEN
            ((json_extract(data,'$.noticePending')=1 AND COALESCE(json_extract(data,'$.noticeStaged'),0)=0)
             OR json_array_length(data,'$.pendingDelivery')>0) END ORDER BY finished,rowid",
    )?;
    let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
    // 啟動還原已逐筆報告壞資料；避免輪詢時每半秒重複報告或攔住其他通知。
    Ok(rows
        .filter_map(|row| row.ok().and_then(|data| serde_json::from_str(&data).ok()))
        .collect())
}

fn notify(state: &AppState, job: &Job) -> Result<()> {
    let locks = team_locks(&job.team);
    let _slow = hold(&locks.slow);
    let Some(team) = load_team(&state.store, &job.team)? else {
        let db = state.store.0.lock().unwrap();
        let mut latest = get(&db, &job.team, &job.id)?;
        latest.notice_pending = false;
        latest.pending_delivery.clear();
        save(&db, &latest)?;
        return Ok(());
    };
    let members = load_members(&state.store, &job.team)?;
    let duty = leadership::load(&state.store, &job.team)?;
    let mut sent = Vec::new();
    let mut direct = None;
    // 先暫存結果再交給會話，避免成員完成下一輪時還找不到可以合併的通知。
    {
        let _write = hold(&locks.write);
        let latest = get(&state.store.0.lock().unwrap(), &job.team, &job.id)?;
        stage_leader_notice(
            &state.sessions,
            &state.store,
            &team,
            &members,
            &latest,
            false,
        )?;
    }
    let text = job.delivered_markdown();
    for sid in &job.pending_delivery {
        let Some(mut member) = requester(&state.store, &members, sid).cloned() else {
            sent.push(sid.clone());
            continue;
        };
        if team.status == "archived" {
            sent.push(sid.clone());
            continue;
        }
        if leadership::is_leadership_seat(&member.role) && duty.is_frozen() {
            let _write = hold(&locks.write);
            let mut db = state.store.0.lock().unwrap();
            let tx = db.transaction()?;
            if let Some(transfer) = leadership::handover::frozen(&tx, &job.team)? {
                let already = leadership::handover::staged(&tx, &transfer)?
                    .iter()
                    .any(|item| {
                        item.team_notice.as_ref().is_some_and(|notice| {
                            notice.payload["directVerification"] == true
                                && notice.payload["jobId"] == job.id
                        })
                    });
                if !already {
                    let payload = json!({"markdown":true,"directVerification":true,"jobId":job.id,"text":job.result(),"entries":[{"kind":"verify","detail":job.outcome()}]});
                    leadership::handover::enqueue_with_origins(
                        &tx,
                        &transfer,
                        &[text.clone()],
                        now(),
                        crate::queue::QueueOrigin::Team {
                            kind: crate::queue::TeamKind::Notice,
                        },
                        Some((
                            0,
                            crate::queue::TeamNoticeDelivery {
                                team_id: job.team.clone(),
                                payload,
                            },
                        )),
                        Some(&[crate::message_origin::QueuedOrigin::tapcode(
                            crate::message_origin::TapCodeKind::Verify,
                        )]),
                        |_, _| Ok(()),
                    )?;
                }
                let mut latest = get(&tx, &job.team, &job.id)?;
                latest.notice_staged = true;
                latest.notice_pending = false;
                latest.pending_delivery.retain(|requester| requester != sid);
                save(&tx, &latest)?;
                tx.commit()?;
                sent.push(sid.clone());
            }
            continue;
        }
        let route = duty
            .route(&job.team)
            .filter(|route| route.session_id == member.session_id);
        if leadership::is_leadership_seat(&member.role) && route.is_none() {
            // 任期交接中的職務驗證等到有收件人；原要求者仍保留在歷史。
            if duty.effective_leader_session_id.is_some() {
                sent.push(sid.clone());
            }
            continue;
        }
        if let Ok((id, _)) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut member)
        {
            let _write = hold(&locks.write);
            let route = match route
                .map(|route| route.after_wake(&state.store.0.lock().unwrap(), &id))
                .transpose()
            {
                Ok(route) => route,
                Err(error) => {
                    crate::log_warn!("验证 {} 暂未送给会话 {id}：{error:#}", job.id);
                    continue;
                }
            };
            if let Some(route) = route.as_ref() {
                match direct_queued(&state.store, job, route) {
                    Ok(true) => {
                        direct = Some(route.clone());
                        sent.push(sid.clone());
                        continue;
                    }
                    Ok(false) => {}
                    Err(error) => {
                        crate::log_warn!(
                            "未能核对验证 {} 在会话 {id} 的发送记录：{error:#}",
                            job.id
                        );
                        continue;
                    }
                }
            }
            let briefing =
                briefing_for_meta(&state.sessions, &state.store, &team, &members, &member)
                    .map(|b| b.without_user_line());
            // 這是要求者的直接結果，不是統籌的合批收據；不消費成員暫存的驗證通知。
            let payload = json!({"markdown":true,"directVerification":true,"jobId":job.id,
                "text":job.result(),"entries":[{"kind":"verify","detail":job.outcome()}]});
            if deliver_briefed_with_notice_guarded_meta(
                &state.sessions,
                &state.store,
                &job.team,
                briefing.as_ref(),
                &id,
                &text,
                Some((None, payload)),
                crate::queue::QueueOrigin::Team {
                    kind: crate::queue::TeamKind::Notice,
                },
                crate::message_origin::QueuedOrigin::tapcode(
                    crate::message_origin::TapCodeKind::Verify,
                ),
                None,
                route.as_ref(),
            )
            .is_ok()
            {
                if route.is_some() {
                    direct = route;
                }
                sent.push(sid.clone());
            }
        }
    }
    let _write = hold(&locks.write);
    let db = state.store.0.lock().unwrap();
    let mut latest = get(&db, &job.team, &job.id)?;
    if let Some(route) = direct {
        match route.require(&db) {
            Ok(()) => {
                latest.notice_staged = true;
                latest.notice_pending = false;
            }
            Err(error) => {
                crate::log_warn!("验证 {} 的统筹收件已变化，保留待送通知：{error:#}", job.id);
            }
        }
    }
    latest.pending_delivery.retain(|sid| !sent.contains(sid));
    save(&db, &latest)?;
    Ok(())
}

fn prune(store: &Store, log_dir: &FsPath, at: u64) -> Result<()> {
    // 待送結果套用同一個保存期限與筆數上限，失敗的持久化佇列項目也不能讓日誌永久留下。
    let old = job_keys(&store.0.lock().unwrap(),
        "SELECT team,id FROM team_verify WHERE finished IS NOT NULL AND (finished<?1 OR id IN (
             SELECT id FROM team_verify WHERE finished IS NOT NULL ORDER BY finished DESC,rowid DESC LIMIT -1 OFFSET ?2))",
        params![at.saturating_sub(HISTORY_AGE_MS), HISTORY_LIMIT])?;
    for (team, id) in old {
        let locks = team_locks(&team);
        let _write = hold(&locks.write);
        let remove = || -> Result<()> {
            discard_leader_notice(store, &team, &id)?;
            // 日誌名稱由工作 ID 決定；壞資料中的路徑不能阻擋整理或指向其他檔案。
            if Uuid::parse_str(&id).is_ok() {
                match fs::remove_file(log_dir.join(format!("{id}.log"))) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
            }
            store
                .0
                .lock()
                .unwrap()
                .execute("DELETE FROM team_verify WHERE id=?1", [&id])?;
            Ok(())
        };
        if let Err(error) = remove() {
            crate::log_warn!("未能清理验证工作 {id}：{error:#}");
        }
    }
    Ok(())
}

/// 入列前或結果落盤後遭強制結束，也要收回沒有工作會再使用的快照。
fn cleanup_snapshots(state: &AppState) -> Result<()> {
    let dir = root(state)?;
    if fs::read_dir(&dir)?.next().is_none() {
        return Ok(());
    }
    let known = {
        let db = state.store.0.lock().unwrap();
        let mut stmt = db.prepare("SELECT id,status FROM team_verify")?;
        let rows = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        rows.collect::<rusqlite::Result<HashMap<_, _>>>()?
    };
    for entry in fs::read_dir(&dir)? {
        let entry = entry?;
        let path = entry.path();
        let Some(id) = path
            .file_stem()
            .and_then(|s| s.to_str())
            .filter(|s| Uuid::parse_str(s).is_ok())
        else {
            continue;
        };
        let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("");
        if let Some(status) = known.get(id) {
            if !matches!(status.as_str(), "queued" | "running") && ext == "worktree" {
                remove_snapshot(&path, &path);
            }
            continue;
        }
        if ext == "worktree" && entry.file_type()?.is_dir() {
            remove_snapshot(&path, &path);
        }
        if matches!(ext, "index" | "log") && entry.file_type()?.is_file() {
            fs::remove_file(path)?;
        }
    }
    Ok(())
}

pub fn spawn(state: Arc<AppState>) {
    if let Err(err) = cleanup_snapshots(&state) {
        crate::log_warn!("验证快照清理失败：{err:#}");
    }
    std::thread::spawn(move || {
        let shutdown = state.shutdown.subscribe();
        let mut recovered = false;
        let mut retries = HashMap::new();
        let mut notifying = HashSet::new();
        let (done, completed) = std::sync::mpsc::channel();
        let mut maintenance = None;
        while !*shutdown.borrow() {
            let mut tick = || -> Result<()> {
                if !recovered {
                    recovered = true;
                    if let Err(error) = recover_running_jobs(&state) {
                        crate::log_warn!("检查中断的验证工作失败：{error:#}");
                    }
                    if let Err(error) =
                        root(&state).and_then(|dir| prune(&state.store, &dir, now()))
                    {
                        crate::log_warn!("启动时清理过期验证工作失败：{error:#}");
                    }
                    maintenance = Some(Instant::now());
                    if let Err(error) = restore_leader_notices(&state.sessions, &state.store) {
                        crate::log_warn!("读取待恢复的验证通知失败：{error:#}");
                    }
                }
                for job in claim(&state.store)? {
                    let state = state.clone();
                    std::thread::spawn(move || {
                        let result = runner::run(&state, &job);
                        let (status, code, reason) = match result {
                            Ok((s, c)) => (s, c, None),
                            Err(e) => ("failed".into(), None, Some(format!("启动验证失败：{e:#}"))),
                        };
                        if let Err(e) = finish(&state, &job, &status, code, reason.as_deref()) {
                            crate::log_error!("验证结果保存失败：{e:#}");
                        }
                    });
                }
                for id in completed.try_iter() {
                    notifying.remove(&id);
                }
                let pending = waiting_deliveries(&state.store)?;
                retries.retain(|id, _| pending.iter().any(|j| &j.id == id));
                for job in pending {
                    if retries
                        .get(&job.id)
                        .is_some_and(|at: &Instant| at.elapsed() < Duration::from_secs(10))
                    {
                        continue;
                    }
                    if notifying.len() >= 4 {
                        break;
                    }
                    if !notifying.insert(job.id.clone()) {
                        continue;
                    }
                    retries.insert(job.id.clone(), Instant::now());
                    let state = state.clone();
                    let done = done.clone();
                    std::thread::spawn(move || {
                        if let Err(err) = notify(&state, &job) {
                            crate::log_warn!("验证通知发送失败：{err:#}");
                        }
                        let _ = done.send(job.id);
                    });
                }
                if maintenance.is_none_or(|at: Instant| at.elapsed() >= Duration::from_secs(60)) {
                    maintenance = Some(Instant::now());
                    prune(&state.store, &root(&state)?, now())?;
                }
                Ok(())
            };
            if let Err(e) = tick() {
                crate::log_warn!("验证队列检查失败：{e:#}");
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    });
}

#[cfg(test)]
pub(super) fn notify_handover_fixture(
    state: &AppState,
    dir: &FsPath,
    team: &str,
    leader: &str,
) -> Result<()> {
    let mut job = tests::sample(dir, team, "验证", "cpu", 1);
    job.status = "passed".into();
    job.finished_at = Some(now());
    job.requesters = vec![leader.into()];
    job.pending_delivery = job.requesters.clone();
    job.notice_pending = true;
    save(&state.store.0.lock().unwrap(), &job)?;
    notify(state, &job)
}

#[cfg(test)]
mod tests {
    use super::*;
    pub(super) fn sample(dir: &FsPath, team: &str, name: &str, group: &str, limit: usize) -> Job {
        let id = Uuid::new_v4().to_string();
        let job = Job {
            id: id.clone(),
            team: team.into(),
            name: name.into(),
            group: group.into(),
            limit,
            command: "true".into(),
            timeout_minutes: 1,
            commit: "head".into(),
            tree: "tree".into(),
            definition_hash: definition_hash("true", group),
            repo: dir.into(),
            branch: None,
            snapshot: dir.join(&id),
            log_path: dir.join(format!("{id}.log")),
            requesters: vec![],
            status: "queued".into(),
            queued_at: now(),
            started_at: None,
            finished_at: None,
            exit_code: None,
            tail: String::new(),
            pending_delivery: vec![],
            notice_pending: false,
            notice_staged: false,
            failed_tests: Vec::new(),
            requested_at: None,
            requests: BTreeMap::new(),
            batches: BTreeMap::new(),
        };
        fs::write(&job.log_path, "").unwrap();
        job
    }

    fn notice_fixture(
        dir: &FsPath,
        id: &str,
    ) -> (Arc<Store>, Manager, TeamRecord, TeamMemberRecord) {
        let store = Arc::new(Store::open(dir).unwrap());
        let sessions = Manager::new(
            dir.join("replay"),
            store.clone(),
            Arc::new(crate::native::Native::new(
                dir.join("claude"),
                dir.join("codex"),
            )),
        );
        let team = super::super::tests::team(id);
        let leader =
            super::super::tests::sample_member(id, "pending:leader", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        (store, sessions, team, leader)
    }

    #[test]
    fn reused_verification_records_every_request_but_throttles_timeline_per_requester() {
        let dir = tempfile::tempdir().unwrap();
        let (store, _, team, leader) = notice_fixture(dir.path(), "verify-reuse");
        for (sid, role, order) in [("member", "member", 1), ("deputy", "acting_leader", 2)] {
            let member = super::super::tests::sample_member(&team.id, sid, sid, role, false, order);
            insert_member(&store, &member).unwrap();
        }
        let leader = leader.session_id.as_str();
        let mut job = sample(dir.path(), &team.id, "测试", "cpu", 1);
        let base = job.queued_at;
        job.requesters = vec![leader.into()];
        job.requested_at = Some(base);
        job.requests.insert(leader.into(), base);
        let mut db = store.0.lock().unwrap();
        save(&db, &job).unwrap();
        event(&db, &job).unwrap();

        for (who, offset, events, revision, notify) in [
            (Some(leader), 1, 1, 1, true),
            (Some(leader), DEDUP_WINDOW_MS + 1, 1, 2, true),
            (None, DEDUP_WINDOW_MS + 2, 2, 2, true),
            (None, DEDUP_WINDOW_MS + 3, 2, 3, true),
            (Some(leader), 2 * DEDUP_WINDOW_MS + 2, 3, 3, true),
            (Some("member"), 2 * DEDUP_WINDOW_MS + 3, 4, 3, true),
            (Some("member"), 2 * DEDUP_WINDOW_MS + 4, 4, 3, false),
            (Some("deputy"), 2 * DEDUP_WINDOW_MS + 5, 5, 3, true),
            (Some("deputy"), 2 * DEDUP_WINDOW_MS + 6, 5, 4, true),
        ] {
            let at = base + offset;
            let tx = db.transaction().unwrap();
            assert_eq!(reuse(&tx, &mut job, who, at, None).unwrap(), notify);
            tx.commit().unwrap();
            let view = get(&db, &team.id, &job.id).unwrap().view();
            assert_eq!(view["requestedAt"], at);
            assert_eq!(view["requests"][who.unwrap_or(PAGE_REQUESTER)], at);
            assert_eq!(view["queuedAt"], base);
            assert_eq!(
                db.query_row(
                    "SELECT COUNT(*) FROM team_events WHERE team_id=?1 AND kind='verify'",
                    [&team.id],
                    |row| row.get::<_, u64>(0),
                )
                .unwrap(),
                events,
            );
            assert_eq!(
                db.query_row(
                    "SELECT verify_request_revision FROM teams WHERE id=?1",
                    [&team.id],
                    |row| row.get::<_, u64>(0),
                )
                .unwrap(),
                revision,
            );
        }
        assert_eq!(job.requests[PAGE_REQUESTER], base + DEDUP_WINDOW_MS + 3);
    }

    fn finished_notice(dir: &FsPath, store: &Store, team: &str, at: u64) -> Job {
        let mut job = sample(dir, team, "测试", "cpu", 1);
        job.status = "passed".into();
        job.finished_at = Some(at);
        job.notice_pending = true;
        save(&store.0.lock().unwrap(), &job).unwrap();
        job
    }

    #[test]
    fn pending_verification_limit_prefers_unheld_and_disabling_does_not_restore_results() {
        let dir = tempfile::tempdir().unwrap();
        let (store, sessions, team, leader) = notice_fixture(dir.path(), "verification-cap");
        let member =
            super::super::tests::sample_member(&team.id, "worker", "成员", "member", false, 1);
        insert_member(&store, &member).unwrap();
        let at = now();
        let held = finished_notice(dir.path(), &store, &team.id, at - 2);
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, &held.id, "等待", Some(false)),
        );
        let oldest_unheld = finished_notice(dir.path(), &store, &team.id, at - 1);
        for job in std::iter::once(oldest_unheld.clone()).chain(
            (0..notice::NOTICE_KEEP).map(|_| finished_notice(dir.path(), &store, &team.id, at)),
        ) {
            stage_leader_notice(
                &sessions,
                &store,
                &team,
                std::slice::from_ref(&leader),
                &job,
                true,
            )
            .unwrap();
        }
        assert_eq!(notice::pending_notices(&team.id).len(), notice::NOTICE_KEEP);
        let still_pending = |job: &Job| {
            get(&store.0.lock().unwrap(), &team.id, &job.id)
                .unwrap()
                .notice_pending
        };
        assert!(still_pending(&held));
        assert!(!still_pending(&oldest_unheld));

        store
            .0
            .lock()
            .unwrap()
            .execute("UPDATE teams SET notify_leader=0 WHERE id=?1", [&team.id])
            .unwrap();
        forget_notices(&store, &team.id);
        assert!(!still_pending(&held));
        // 模擬重新啟用後重啟：原先已放棄的結果不復活。
        store
            .0
            .lock()
            .unwrap()
            .execute("UPDATE teams SET notify_leader=1 WHERE id=?1", [&team.id])
            .unwrap();
        restore_leader_notices(&sessions, &store).unwrap();
        assert!(notice::pending_notices(&team.id).is_empty());
        prune(&store, dir.path(), at + HISTORY_AGE_MS + 1).unwrap();
        assert!(!oldest_unheld.log_path.exists());
        assert!(get(&store.0.lock().unwrap(), &team.id, &oldest_unheld.id).is_err());
    }

    #[test]
    fn failed_queue_items_and_missing_leaders_do_not_pin_verification_history() {
        let dir = tempfile::tempdir().unwrap();
        let (store, sessions, team, leader) = notice_fixture(dir.path(), "verification-expiry");
        let at = now();
        let failed = finished_notice(dir.path(), &store, &team.id, at);
        let line = json!({"id":"item","text":"通知","at":at,"state":"failed","teamNotice":{
            "teamId":team.id,"payload":{"entries":[{"kind":"verify","verifyJobId":failed.id}]}
        }});
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO session_queues VALUES (?1,?2)",
                params![leader.session_id, json!([line]).to_string()],
            )
            .unwrap();
        restore_leader_notices(&sessions, &store).unwrap();
        assert!(notice::pending_notices(&team.id).is_empty());
        assert!(
            get(&store.0.lock().unwrap(), &team.id, &failed.id)
                .unwrap()
                .notice_pending
        );
        prune(&store, dir.path(), at + HISTORY_AGE_MS + 1).unwrap();
        assert!(!failed.log_path.exists());
        assert!(get(&store.0.lock().unwrap(), &team.id, &failed.id).is_err());

        let abandoned = finished_notice(dir.path(), &store, &team.id, at);
        store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM team_members WHERE team_id=?1", [&team.id])
            .unwrap();
        restore_leader_notices(&sessions, &store).unwrap();
        assert!(notice::pending_notices(&team.id).is_empty());
        assert!(
            !get(&store.0.lock().unwrap(), &team.id, &abandoned.id)
                .unwrap()
                .notice_pending
        );
    }

    #[test]
    fn restoration_skips_corrupt_finished_jobs_without_blocking_delivery_or_claim() {
        let dir = tempfile::tempdir().unwrap();
        let (store, sessions, team, _leader) =
            notice_fixture(dir.path(), "verification-corrupt-history");
        let at = now();
        let damaged = finished_notice(dir.path(), &store, &team.id, at - 1);
        let valid = finished_notice(dir.path(), &store, &team.id, at);
        let queued = sample(dir.path(), "other-team", "正常排队", "cpu", 1);
        let mut delivery = finished_notice(dir.path(), &store, &team.id, at);
        delivery.pending_delivery.push("member".into());
        {
            let db = store.0.lock().unwrap();
            db.execute("UPDATE team_verify SET data='{' WHERE id=?1", [&damaged.id])
                .unwrap();
            save(&db, &queued).unwrap();
            save(&db, &delivery).unwrap();
        }
        restore_leader_notices(&sessions, &store).unwrap();
        assert!(
            get(&store.0.lock().unwrap(), &team.id, &valid.id)
                .unwrap()
                .notice_staged
        );
        assert_eq!(notice::pending_notices(&team.id).len(), 2);
        assert_eq!(waiting_deliveries(&store).unwrap()[0].id, delivery.id);
        assert_eq!(claim(&store).unwrap()[0].id, queued.id);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn active_requesters_follow_replacement_chains_and_bridge_result_staging() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = super::super::tests::team("verify-chain");
        insert_member(
            &store,
            &super::super::tests::sample_member(&team.id, "current", "成员", "member", false, 1),
        )
        .unwrap();
        let mut job = sample(dir.path(), &team.id, "测试", "cpu", 1);
        job.requesters.push("original".into());
        {
            let db = store.0.lock().unwrap();
            db.execute("INSERT INTO sessions VALUES ('current','{\"replaces\":\"next\"}'),('next','{\"replaces\":\"original\"}')", []).unwrap();
            save(&db, &job).unwrap();
        }
        assert_eq!(
            active_requesters(&store, &team.id).unwrap()["current"],
            job.queued_at
        );
        job.status = "passed".into();
        job.finished_at = Some(now());
        job.notice_pending = true;
        save(&store.0.lock().unwrap(), &job).unwrap();
        assert!(active_requesters(&store, &team.id)
            .unwrap()
            .contains_key("current"));
        job.notice_staged = true;
        save(&store.0.lock().unwrap(), &job).unwrap();
        assert!(active_requesters(&store, &team.id).unwrap().is_empty());
    }

    #[test]
    fn missing_requesters_notify_once_and_restart_restores_only_unsent_results() {
        let dir = tempfile::tempdir().unwrap();
        let open = || Arc::new(Store::open(dir.path()).unwrap());
        let sessions = |store| {
            Manager::new(
                dir.path().join("replay"),
                store,
                Arc::new(crate::native::Native::new(
                    dir.path().join("claude"),
                    dir.path().join("codex"),
                )),
            )
        };
        let store = open();
        let team = super::super::tests::team("verify-missing-restart");
        insert_team(&store, &team).unwrap();
        insert_member(
            &store,
            &super::super::tests::sample_member(&team.id, "leader", "统筹", "leader", false, 0),
        )
        .unwrap();
        let members = load_members(&store, &team.id).unwrap();
        let mut job = sample(dir.path(), &team.id, "独立验证", "cpu", 1);
        job.requesters = vec!["deleted".into(), "removed".into()];
        job.status = "passed".into();
        job.finished_at = Some(now());
        job.notice_pending = true;
        save(&store.0.lock().unwrap(), &job).unwrap();
        stage_leader_notice(
            &sessions(store.clone()),
            &store,
            &team,
            &members,
            &job,
            false,
        )
        .unwrap();
        let batch = || notice::preview_pending(&store, &team, "tap").unwrap();
        assert_eq!(batch().shown.len(), 1);
        assert!(batch().text.contains("独立验证 · 通过"));
        let row = || get(&store.0.lock().unwrap(), &team.id, &job.id).unwrap();
        assert!(row().notice_pending && row().notice_staged);

        // 記憶體遺失後，用重新開啟的資料庫重建結果；未送達前不能清掉標記。
        notice::clear_notice_memory(&team.id);
        let reopened = open();
        restore_leader_notices(&sessions(reopened.clone()), &reopened).unwrap();
        let batch = batch();
        assert_eq!(batch.shown.len(), 1);
        let payload = notice::notice_payload(&batch.shown, true);
        let item = json!({"id":"item","text":batch.text,"at":1,"state":"pending","teamNotice":{"teamId":team.id,"payload":payload}});
        reopened
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO session_queues VALUES ('leader',?1)",
                [json!([item]).to_string()],
            )
            .unwrap();
        batch.enqueued(&team.id);
        assert!(row().notice_pending);
        notice::clear_notice_memory(&team.id);
        restore_leader_notices(&sessions(reopened.clone()), &reopened).unwrap();
        assert!(notice::pending_notices(&team.id).is_empty());
        notice_delivered(
            &reopened,
            "leader",
            "item",
            now(),
            &crate::queue::TeamNoticeDelivery {
                team_id: team.id.clone(),
                payload,
            },
        )
        .unwrap();
        assert!(!row().notice_pending);
        restore_leader_notices(&sessions(reopened.clone()), &reopened).unwrap();
        assert!(notice::pending_notices(&team.id).is_empty());
        assert_eq!(
            load_events(&store, &team.id, 0)
                .unwrap()
                .iter()
                .filter(|e| e.payload["entries"][0]["verifyJobId"] == job.id)
                .count(),
            1
        );
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn group_slots_are_shared_across_teams_and_expired_logs_are_removed() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let mut pending = Vec::new();
        for (team, name, group) in [
            ("a", "one", "cpu"),
            ("b", "two", "cpu"),
            ("a", "three", "cpu"),
            ("b", "four", "io"),
        ] {
            let job = sample(dir.path(), team, name, group, 2);
            save(&store.0.lock().unwrap(), &job).unwrap();
            pending.push(job);
        }
        let claimed = claim(&store).unwrap();
        assert_eq!(
            claimed.iter().map(|j| j.name.as_str()).collect::<Vec<_>>(),
            ["one", "two", "four"]
        );
        assert!(claim(&store).unwrap().is_empty());
        let mut old = claimed[0].clone();
        old.status = "passed".into();
        old.finished_at = Some(now() - 8 * DAY);
        save(&store.0.lock().unwrap(), &old).unwrap();
        prune(&store, dir.path(), now()).unwrap();
        assert!(!old.log_path.exists());
        assert!(pending[2].log_path.exists());
        assert_eq!(claim(&store).unwrap()[0].name, "three");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_stale_leader_route_does_not_requeue_other_verification_recipients() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        let mut team = team("verify-route-stale");
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        team.notify_leader = false;
        insert_team(&state.store, &team).unwrap();
        let create = |name: &str, role: &str, order: i64| {
            let mut m = sample_member(
                &team.id,
                &format!("pending:{name}"),
                name,
                role,
                false,
                order,
            );
            m.agent = "shell".into();
            insert_member(&state.store, &m).unwrap();
            ensure_member_running(&state.sessions, &state.store, &team, &mut m).unwrap();
            running_runtime(&state.sessions, &m.session_id)
                .unwrap()
                .wait_shell_ready();
            m.session_id
        };
        let primary = create("primary", "leader", 0);
        let first = create("first", "member", 1);
        let deputy = create("deputy", "acting_leader", 2);
        let last = create("last", "member", 3);
        let mut job = sample(dir.path(), &team.id, "测试", "cpu", 1);
        job.status = "passed".into();
        job.finished_at = Some(now());
        job.requesters = vec![first.clone(), deputy.clone(), last.clone()];
        job.pending_delivery = job.requesters.clone();
        {
            let db = state.store.0.lock().unwrap();
            db.execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at)
                VALUES('term',?1,?2,?3,'active',?3,1,'start',1)",params![team.id,primary,deputy]).unwrap();
            save(&db, &job).unwrap();
            // 第一次成功排入普通成員的結果後，讓相同通知輪次使用的 epoch 失效。
            db.execute_batch("CREATE TRIGGER stale_verification_route AFTER INSERT ON session_queues
                WHEN EXISTS(SELECT 1 FROM team_members WHERE session_id=NEW.id AND display_name='first' AND team_id='verify-route-stale')
                BEGIN UPDATE team_leader_terms SET epoch=2 WHERE team_id='verify-route-stale'; END;").unwrap();
        }
        let first_pass = notify(&state, &job);
        let count = |id: &str| {
            state
                .store
                .session_queue(id)
                .unwrap()
                .iter()
                .filter(|item| {
                    item.team_notice
                        .as_ref()
                        .is_some_and(|n| n.payload["jobId"] == job.id)
                })
                .count()
        };
        let latest = || get(&state.store.0.lock().unwrap(), &team.id, &job.id).unwrap();
        assert_eq!(
            latest().pending_delivery,
            vec![deputy.clone()],
            "{first_pass:?}"
        );
        first_pass.unwrap();
        assert_eq!((count(&first), count(&deputy), count(&last)), (1, 0, 1));
        notify(&state, &latest()).unwrap();
        assert!(latest().pending_delivery.is_empty());
        assert_eq!((count(&first), count(&deputy), count(&last)), (1, 1, 1));
    }

    #[test]
    fn empty_failed_tests_is_preserved_in_serialized_job() {
        let dir = tempfile::tempdir().unwrap();
        let job = Job {
            id: "v-empty".into(),
            team: "t1".into(),
            name: "后端测试".into(),
            group: "build-01".into(),
            limit: 1,
            command: "true".into(),
            timeout_minutes: 10,
            commit: "abc".into(),
            tree: "tr1".into(),
            definition_hash: "h1".into(),
            repo: dir.path().to_path_buf(),
            branch: None,
            snapshot: dir.path().to_path_buf(),
            log_path: dir.path().join("v-empty.log"),
            requesters: Vec::new(),
            status: "failed".into(),
            queued_at: 100,
            started_at: Some(110),
            finished_at: Some(120),
            exit_code: Some(1),
            tail: String::new(),
            pending_delivery: Vec::new(),
            notice_pending: false,
            notice_staged: false,
            failed_tests: Vec::new(),
            requested_at: None,
            requests: BTreeMap::new(),
            batches: BTreeMap::new(),
        };
        let encoded = serde_json::to_value(&job).unwrap();
        assert_eq!(encoded.get("failedTests"), Some(&json!([])));
    }

    #[test]
    fn only_effective_leader_may_request_verification_while_members_can_query_by_job_id() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(project.join("README.md"), "init\n").unwrap();
        fs::write(
            project.join("tap-code.json"),
            json!({"verify":[{"name":"检查","group":"rust","command":"true"}]}).to_string(),
        )
        .unwrap();
        git(&project, None, &["add", "."]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "init"]).unwrap();

        let mut team = team("verify-leader-only");
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();

        let leader = sample_member(&team.id, "s-leader", "统筹", "leader", false, 0);
        let worker = sample_member(&team.id, "s-worker", "后端", "member", false, 1);
        let deputy = sample_member(&team.id, "s-deputy", "代理统筹", "acting_leader", false, 2);
        for m in [&leader, &worker, &deputy] {
            insert_member(&state.store, m).unwrap();
        }

        // 普通成員要求新驗證與 --rerun 皆應被拒。
        for rerun in [false, true] {
            let err = ipc(
                &state,
                &team,
                &worker,
                &json!({"name":"检查","rerun":rerun,"cwd":project}),
            )
            .unwrap_err()
            .to_string();
            assert!(
                err.contains("验证由统筹在整合分支统一执行") && err.contains("成员不能要求验证"),
                "{err}"
            );
        }

        // 當值統籌可以要求驗證。
        let created = ipc(
            &state,
            &team,
            &leader,
            &json!({"name":"检查","rerun":false,"cwd":project}),
        )
        .unwrap();
        let job_id = created["job"]["id"].as_str().unwrap().to_string();
        assert_eq!(created["job"]["status"], "queued");

        // 普通成員以 jobId 查詢既有驗證結果仍被允許。
        let queried = ipc(&state, &team, &worker, &json!({"jobId": job_id})).unwrap();
        assert_eq!(queried["ok"], true);
        assert_eq!(queried["job"]["id"], job_id);
        assert_eq!(queried["job"]["name"], "检查");

        // 切換至代理統籌當值後：原統籌無法要求，當值代理統籌可以要求。
        {
            let db = state.store.0.lock().unwrap();
            db.execute(
                "INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at)
                 VALUES('term-1',?1,?2,?3,'active',?3,1,'req-1',1)",
                params![team.id, leader.session_id, deputy.session_id],
            )
            .unwrap();
        }
        assert!(
            ipc(
                &state,
                &team,
                &leader,
                &json!({"name":"检查","rerun":true,"cwd":project}),
            )
            .is_err(),
            "非当值统筹不应允许要求验证"
        );
        let deputy_res = ipc(
            &state,
            &team,
            &deputy,
            &json!({"name":"检查","rerun":false,"cwd":project}),
        )
        .unwrap();
        assert_eq!(deputy_res["ok"], true);
        assert_eq!(deputy_res["job"]["id"], job_id);

        // 清理建立的 worktree 快照，避免暫存目錄殘留子工作樹參照。
        let job = get(&state.store.0.lock().unwrap(), &team.id, &job_id).unwrap();
        remove_snapshot(&job.repo, &job.snapshot);
    }

    /// 誰能發起驗證照團隊規則的 `verify.who`：舊團隊（沒存過規則）照舊只限統籌；存成 `anyone` 後成員也能發起。
    #[test]
    fn verify_who_comes_from_the_team_rules() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(project.join("README.md"), "init\n").unwrap();
        fs::write(
            project.join("tap-code.json"),
            json!({"verify":[{"name":"检查","group":"rust","command":"true"}]}).to_string(),
        )
        .unwrap();
        git(&project, None, &["add", "."]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "init"]).unwrap();

        let mut team = team("verify-who-rules");
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let worker = sample_member(&team.id, "s-worker", "后端", "member", false, 1);
        insert_member(
            &state.store,
            &sample_member(&team.id, "s-leader", "统筹", "leader", false, 0),
        )
        .unwrap();
        insert_member(&state.store, &worker).unwrap();
        let request = json!({"name":"检查","rerun":false,"cwd":project});

        let refused = ipc(&state, &team, &worker, &request)
            .unwrap_err()
            .to_string();
        assert!(refused.contains("成员不能要求验证"), "{refused}");

        {
            let conn = state.store.0.lock().unwrap();
            crate::teams::rules::write(
                &conn,
                &team.id,
                &crate::teams::rules::parse(json!({"verify": {"who": "anyone"}})).unwrap(),
            )
            .unwrap();
        }
        let created = ipc(&state, &team, &worker, &request).unwrap();
        assert_eq!(created["job"]["status"], "queued");
        let job_id = created["job"]["id"].as_str().unwrap().to_string();
        let job = get(&state.store.0.lock().unwrap(), &team.id, &job_id).unwrap();
        remove_snapshot(&job.repo, &job.snapshot);
    }

    /// 按批次驗證：只限統筹、批次要正在整合；新建與沿用都記下批次當下的輪次，兩批共用一份快照時各記各的。
    #[test]
    fn batch_verify_records_the_batch_round_and_reuse_updates_it() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(project.join("README.md"), "init\n").unwrap();
        fs::write(
            project.join("tap-code.json"),
            json!({"verify":[{"name":"检查","group":"rust","command":"true"}]}).to_string(),
        )
        .unwrap();
        git(&project, None, &["add", "."]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "init"]).unwrap();

        let mut team = team("verify-batch-round");
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let leader = sample_member(&team.id, "s-leader", "统筹", "leader", false, 0);
        let worker = sample_member(&team.id, "s-worker", "后端", "member", false, 1);
        insert_member(&state.store, &leader).unwrap();
        insert_member(&state.store, &worker).unwrap();
        {
            let conn = state.store.0.lock().unwrap();
            crate::teams::rules::write(
                &conn,
                &team.id,
                &crate::teams::rules::parse(json!({"verify": {"who": "anyone"}})).unwrap(),
            )
            .unwrap();
        }
        let batch = |body: Value| {
            crate::teams::dashboard::ipc_batch(&state.store, &team, &leader, &body).unwrap()
        };
        let ask = |member: &TeamMemberRecord, batch: Option<&str>| {
            ipc(
                &state,
                &team,
                member,
                &json!({"name":"检查","rerun":false,"cwd":project,"batch":batch}),
            )
        };
        let error = |result: Result<Value>| result.unwrap_err().to_string();
        batch(json!({"action": "open", "title": "第一批"}));

        // 成員可以驗證，但不能按批次；批次要在這個團隊裡、正在整合。
        let refused = error(ask(&worker, Some("B1")));
        assert!(refused.contains("只有统筹可以按批次验证"), "{refused}");
        let missing = error(ask(&leader, Some("B9")));
        assert!(missing.contains("找不到批次 B9"), "{missing}");
        let running = error(ask(&leader, Some("B1")));
        assert!(
            running.contains("批次 B1 不在整合中（进行中）")
                && running.contains("team batch set --id B1 --status integrating"),
            "{running}"
        );

        batch(json!({"action": "set", "id": "B1", "status": "integrating"}));
        let first = ask(&leader, Some("b1")).unwrap();
        assert!(
            first["text"]
                .as_str()
                .unwrap()
                .ends_with("已记为批次 B1 第 1 轮整合的验证"),
            "{first}"
        );
        let job_id = first["job"]["id"].as_str().unwrap().to_string();
        let load = || get(&state.store.0.lock().unwrap(), &team.id, &job_id).unwrap();
        let job = load();
        assert_eq!(job.batches, BTreeMap::from([("B1".to_string(), 1)]));
        let queued_at = job.queued_at;

        // 轉回開發再整合是第 2 輪：同一份程序沿用原工作，輪次照這一次的要求更新，排隊時間不變。
        batch(json!({"action": "set", "id": "B1", "status": "running"}));
        batch(json!({"action": "set", "id": "B1", "status": "integrating"}));
        let again = ask(&leader, Some("B1")).unwrap();
        assert_eq!(again["job"]["id"], job_id.as_str());
        assert!(
            again["text"]
                .as_str()
                .unwrap()
                .ends_with("已记为批次 B1 第 2 轮整合的验证"),
            "{again}"
        );
        let job = load();
        assert_eq!(job.batches, BTreeMap::from([("B1".to_string(), 2)]));
        assert_eq!(job.queued_at, queued_at);

        // 另一個批次一起整合、用同一份快照：沿用同一筆，兩批各記各的輪次。
        batch(json!({"action": "open", "title": "第二批"}));
        batch(json!({"action": "set", "id": "B2", "status": "integrating"}));
        ask(&leader, Some("B2")).unwrap();
        // 不帶批次的要求照舊，不動已記的批次。
        let plain = ask(&leader, None).unwrap();
        assert!(!plain["text"].as_str().unwrap().contains("已记为批次"));
        let job = load();
        assert_eq!(
            job.batches,
            BTreeMap::from([("B1".to_string(), 2), ("B2".to_string(), 1)])
        );
        let stored: String = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT data FROM team_verify WHERE id = ?1",
                [&job_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&stored).unwrap()["batches"],
            json!({"B1": 2, "B2": 1})
        );
        remove_snapshot(&job.repo, &job.snapshot);
    }

    fn test_session_info(
        id: &str,
        project_id: &str,
        replaces: Option<&str>,
        worktree: Option<crate::worktree::Worktree>,
    ) -> crate::storage::SessionInfo {
        crate::storage::SessionInfo {
            context_window: None,
            id: id.into(),
            project_id: project_id.into(),
            title: "测试".into(),
            agent: "shell".into(),
            executable: "sh".into(),
            args: Vec::new(),
            created_at: 1000,
            status: "running".into(),
            exit_code: None,
            terminal_title: None,
            agent_session_id: None,
            replaces: replaces.map(str::to_string),
            worktree,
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
            team_id: None,
            team_name: None,
            member_name: None,
            owner_backend_id: None,
            owner_project_id: None,
            pool_share_id: None,
            pool_replica_id: None,
        }
    }

    #[test]
    fn rerun_of_preserves_original_worktree_and_blocks_missing_or_switched_branch() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(project.join("source.txt"), "main\n").unwrap();
        fs::write(
            project.join("tap-code.json"),
            json!({"verify":[{"name":"检查","group":"rust","command":"true"}]}).to_string(),
        )
        .unwrap();
        git(&project, None, &["add", "."]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "init"]).unwrap();
        let base_commit = git(&project, None, &["rev-parse", "HEAD"]).unwrap();

        let wt = project.join(".tap-code/worktrees/worker-a");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        git(
            &project,
            None,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "team/worker-a",
                wt.to_str().unwrap(),
            ],
        )
        .unwrap();
        fs::write(wt.join("source.txt"), "worker\n").unwrap();
        git(&wt, None, &["add", "source.txt"]).unwrap();
        git(&wt, None, &["commit", "-q", "-m", "worker change"]).unwrap();
        let worker_commit = git(&wt, None, &["rev-parse", "HEAD"]).unwrap();
        let wt_canonical = wt.canonicalize().unwrap();

        let mut team = team("verify-rerun-target");
        team.auto_worktree = true;
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let worker = sample_member(&team.id, "s-worker", "开发", "member", true, 1);
        insert_member(&state.store, &worker).unwrap();
        state
            .store
            .save_session(&test_session_info(
                &worker.session_id,
                &team.project_id,
                None,
                Some(crate::worktree::Worktree {
                    name: "worker-a".into(),
                    path: wt.to_string_lossy().into_owned(),
                    branch: "team/worker-a".into(),
                    base: "main".into(),
                    base_commit,
                    prefix: String::new(),
                    removed_at: None,
                    ..Default::default()
                }),
            ))
            .unwrap();

        // 首次驗證針對成員工作樹執行。
        let first = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: Some(worker.session_id.clone()),
                rerun: false,
                rerun_of: None,
                batch: None,
            },
            None,
            None,
        )
        .unwrap();
        let orig_id = first["job"]["id"].as_str().unwrap().to_string();
        assert_eq!(first["job"]["branch"], "team/worker-a");
        assert_eq!(
            FsPath::new(first["job"]["sourceDir"].as_str().unwrap())
                .canonicalize()
                .unwrap(),
            wt_canonical
        );
        {
            let db = state.store.0.lock().unwrap();
            let mut job = get(&db, &team.id, &orig_id).unwrap();
            remove_snapshot(&job.repo, &job.snapshot);
            job.status = "failed".into();
            job.finished_at = Some(now());
            save(&db, &job).unwrap();
        }

        // 未傳 sessionId、僅帶 rerunOf 重跑：必須保留原工作樹與分支，不得落回專案主目錄。
        let rerun_resp = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: None,
                rerun: true,
                rerun_of: Some(orig_id.clone()),
                batch: None,
            },
            None,
            None,
        )
        .unwrap();
        let rerun_id = rerun_resp["job"]["id"].as_str().unwrap().to_string();
        assert_ne!(rerun_id, orig_id);
        assert_eq!(rerun_resp["job"]["branch"], "team/worker-a");
        assert_eq!(rerun_resp["job"]["commit"], worker_commit);
        assert_eq!(
            FsPath::new(rerun_resp["job"]["sourceDir"].as_str().unwrap())
                .canonicalize()
                .unwrap(),
            wt_canonical
        );
        {
            let job = get(&state.store.0.lock().unwrap(), &team.id, &rerun_id).unwrap();
            remove_snapshot(&job.repo, &job.snapshot);
        }

        // 驗證名稱與原紀錄不一致時拒絕。
        let mismatch_name = request(
            &state,
            &team,
            Request {
                name: "其他验证".into(),
                session_id: None,
                rerun: true,
                rerun_of: Some(orig_id.clone()),
                batch: None,
            },
            None,
            None,
        )
        .unwrap_err()
        .to_string();
        assert!(
            mismatch_name.contains("原验证记录与当前验证项目不一致"),
            "{mismatch_name}"
        );

        // 原工作樹已切換到其他分支：拒絕重跑，防止對錯誤分支產生假綠燈。
        git(&wt, None, &["checkout", "-q", "-b", "other-branch"]).unwrap();
        let switched = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: None,
                rerun: true,
                rerun_of: Some(orig_id.clone()),
                batch: None,
            },
            None,
            None,
        )
        .unwrap_err()
        .to_string();
        assert!(
            switched.contains("原验证分支为「team/worker-a」") && switched.contains("other-branch"),
            "{switched}"
        );

        // 原工作樹已刪除：拒絕重跑，不靜默落回團隊主目錄。
        remove_snapshot(&project, &wt);
        let removed = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: None,
                rerun: true,
                rerun_of: Some(orig_id),
                batch: None,
            },
            None,
            None,
        )
        .unwrap_err()
        .to_string();
        assert!(
            removed.contains("原验证所在的工作目录已不存在"),
            "{removed}"
        );
    }

    #[test]
    fn source_follows_replacement_session_and_blocks_standby_worktree_fallback() {
        use crate::teams::tests::{sample_member, team};

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project = dir.path().join("project");
        fs::create_dir(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(project.join("README.md"), "init\n").unwrap();
        fs::write(
            project.join("tap-code.json"),
            json!({"verify":[{"name":"检查","group":"rust","command":"true"}]}).to_string(),
        )
        .unwrap();
        git(&project, None, &["add", "."]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "init"]).unwrap();
        let base_commit = git(&project, None, &["rev-parse", "HEAD"]).unwrap();

        let wt = project.join(".tap-code/worktrees/worker-b");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        git(
            &project,
            None,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "team/worker-b",
                wt.to_str().unwrap(),
            ],
        )
        .unwrap();
        let wt_canonical = wt.canonicalize().unwrap();

        let mut team = team("verify-source-guard");
        team.auto_worktree = true;
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let standby = sample_member(&team.id, "pending:standby", "待命", "member", true, 1);
        let replaced_member = sample_member(&team.id, "s-new", "开发", "member", true, 2);
        insert_member(&state.store, &standby).unwrap();
        insert_member(&state.store, &replaced_member).unwrap();
        state
            .store
            .save_session(&test_session_info(
                "s-new",
                &team.project_id,
                Some("s-old"),
                Some(crate::worktree::Worktree {
                    name: "worker-b".into(),
                    path: wt.to_string_lossy().into_owned(),
                    branch: "team/worker-b".into(),
                    base: "main".into(),
                    base_commit,
                    prefix: String::new(),
                    removed_at: None,
                    ..Default::default()
                }),
            ))
            .unwrap();

        // 尚未喚醒建立工作樹的待命成員：不得靜默落回主目錄。
        let standby_err = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: Some(standby.session_id.clone()),
                rerun: true,
                rerun_of: None,
                batch: None,
            },
            None,
            None,
        )
        .unwrap_err()
        .to_string();
        assert!(standby_err.contains("尚未建立工作树"), "{standby_err}");

        // 傳入已被接替的舊會話 ID：循 replaces 鏈解析到現任成員工作樹與會話 ID。
        let resp = request(
            &state,
            &team,
            Request {
                name: "检查".into(),
                session_id: Some("s-old".into()),
                rerun: true,
                rerun_of: None,
                batch: None,
            },
            None,
            None,
        )
        .unwrap();
        assert_eq!(resp["job"]["branch"], "team/worker-b");
        assert_eq!(
            FsPath::new(resp["job"]["sourceDir"].as_str().unwrap())
                .canonicalize()
                .unwrap(),
            wt_canonical
        );
        assert_eq!(resp["job"]["requesters"], json!(["s-new"]));
        let job_id = resp["job"]["id"].as_str().unwrap().to_string();
        let job = get(&state.store.0.lock().unwrap(), &team.id, &job_id).unwrap();
        remove_snapshot(&job.repo, &job.snapshot);
        remove_snapshot(&project, &wt);
    }

    #[test]
    fn resolve_verify_def_supports_exact_traditional_and_rejects_ambiguity() {
        let def = |name: &str| Definition {
            name: name.into(),
            command: "true".into(),
            group: "default".into(),
            timeout_minutes: None,
        };
        let defs = || {
            vec![
                def("后端测试"),
                def("Flutter 网页版"),
                def("信息检查"),
                def("资讯检查"),
            ]
        };

        let cfg = crate::lang_convert::LangConvertConfig::everyday();

        // 插件停用（None）時：只做精確比對，未命中（含打錯字與繁體）絕不觸碰語言轉換引擎。
        let before = crate::lang_convert::test_engine_lookups();
        assert_eq!(
            resolve_verify_def(defs(), "后端测试", None).unwrap().name,
            "后端测试"
        );
        assert!(resolve_verify_def(defs(), "不存在的验证", None).is_err());
        assert!(resolve_verify_def(defs(), "後端測試", None).is_err());
        assert!(!verify_name_matches("后端测试", "後端測試", None));
        assert_eq!(
            crate::lang_convert::test_engine_lookups(),
            before,
            "插件停用時驗證名稱查找不得觸碰語言轉換引擎"
        );

        // 插件啟用時：精確命中仍不觸碰引擎；比不到時再走簡繁等價命中簡體原名。
        assert_eq!(
            resolve_verify_def(defs(), "信息检查", Some(&cfg))
                .unwrap()
                .name,
            "信息检查"
        );
        assert_eq!(crate::lang_convert::test_engine_lookups(), before);
        assert_eq!(
            resolve_verify_def(defs(), "後端測試", Some(&cfg))
                .unwrap()
                .name,
            "后端测试"
        );
        assert_eq!(
            resolve_verify_def(defs(), "Flutter 網頁版", Some(&cfg))
                .unwrap()
                .name,
            "Flutter 网页版"
        );
        assert!(verify_name_matches("后端测试", "後端測試", Some(&cfg)));
        assert!(verify_name_matches(
            "Flutter 网页版",
            "Flutter 網頁版",
            Some(&cfg)
        ));
        // 簡繁等價命中多筆時回錯並列出候選。
        let err = resolve_verify_def(defs(), "資訊檢查", Some(&cfg))
            .err()
            .expect("ambiguous verify names must error")
            .to_string();
        assert!(
            err.contains("信息检查") && err.contains("资讯检查"),
            "{err}"
        );

        // 通知文字經投遞轉換後，驗證名稱仍照原文保留。
        let job = Job {
            id: "j1".into(),
            team: "t1".into(),
            name: "Flutter 网页版".into(),
            group: "default".into(),
            limit: 1,
            command: "true".into(),
            timeout_minutes: 10,
            commit: "abc".into(),
            tree: "tree".into(),
            definition_hash: "h".into(),
            repo: PathBuf::from("/tmp/repo"),
            branch: Some("main".into()),
            snapshot: PathBuf::from("/tmp/snap"),
            log_path: PathBuf::from("/tmp/1.log"),
            requesters: Vec::new(),
            status: "failed".into(),
            queued_at: 0,
            started_at: Some(0),
            finished_at: Some(120_000),
            exit_code: Some(1),
            tail: "断言失败：保存设置".into(),
            pending_delivery: Vec::new(),
            notice_pending: false,
            notice_staged: false,
            failed_tests: Vec::new(),
            requested_at: None,
            requests: BTreeMap::new(),
            batches: BTreeMap::new(),
        };
        let cfg = crate::lang_convert::LangConvertConfig::everyday();
        let ctx = crate::lang_convert::TeamMaskContext {
            member_names: Vec::new(),
            verify_names: vec!["Flutter 网页版".into()],
        };
        let converted_direct =
            crate::lang_convert::convert_team_text(&job.delivered_markdown(), &cfg, &ctx);
        assert!(converted_direct.starts_with("【验证结果】Flutter 网页版 · 失敗 · 用時 2 分鐘"));
        assert!(converted_direct.contains("断言失败：保存设置"));
        let converted_line = crate::lang_convert::convert_team_text(&job.result(), &cfg, &ctx);
        assert_eq!(
            converted_line,
            "[验证结果] Flutter 网页版 · 失敗 · 用時 2 分鐘"
        );
    }

    #[test]
    fn request_matches_traditional_verify_name_and_reuses_existing_job() {
        use crate::teams::tests::team;

        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().join("repo");
        fs::create_dir_all(&project).unwrap();
        git(&project, None, &["init", "-q", "-b", "main"]).unwrap();
        git(&project, None, &["config", "user.name", "test"]).unwrap();
        git(&project, None, &["config", "user.email", "t@example.com"]).unwrap();
        fs::write(
            project.join("tap-code.json"),
            r#"{"verify":[{"name":"后端测试","command":"echo ok","group":"default"}]}"#,
        )
        .unwrap();
        git(&project, None, &["add", "tap-code.json"]).unwrap();
        git(&project, None, &["commit", "-q", "-m", "add verify"]).unwrap();

        // 預先佈置預設停用的 lang-convert 插件，驗證停用時不載入引擎、啟用後繁體名稱可命中並複用。
        let lang_dir = dir.path().join("plugins/default/lang-convert");
        fs::create_dir_all(&lang_dir).unwrap();
        fs::write(
            lang_dir.join("plugin.json"),
            json!({
                "id": "lang-convert",
                "name": "语言转换",
                "version": "1.0.0",
                "apiVersion": 2,
                "preinstalled": true,
                "defaultEnabled": false,
                "entry": "dist/main.js"
            })
            .to_string(),
        )
        .unwrap();

        let state = AppState::for_test(dir.path());
        let mut team = team("verify-trad-match");
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();

        let before = crate::lang_convert::test_engine_lookups();
        assert!(request(
            &state,
            &team,
            Request {
                name: "後端測試".into(),
                session_id: None,
                rerun: false,
                rerun_of: None,
                batch: None,
            },
            Some(&project),
            None,
        )
        .is_err());
        assert_eq!(
            crate::lang_convert::test_engine_lookups(),
            before,
            "插件停用時 request 不得載入語言轉換引擎"
        );

        state.plugins.set_enabled("lang-convert", true).unwrap();

        let first = request(
            &state,
            &team,
            Request {
                name: "後端測試".into(),
                session_id: None,
                rerun: false,
                rerun_of: None,
                batch: None,
            },
            Some(&project),
            None,
        )
        .unwrap();
        assert_eq!(first["job"]["name"], "后端测试");
        let first_id = first["job"]["id"].as_str().unwrap().to_string();

        // 再次以繁體名稱查詢同一快照，應共用剛建立的簡體原名工作。
        let second = request(
            &state,
            &team,
            Request {
                name: "後端測試".into(),
                session_id: None,
                rerun: false,
                rerun_of: None,
                batch: None,
            },
            Some(&project),
            None,
        )
        .unwrap();
        assert_eq!(second["job"]["id"], first_id);

        let job = get(&state.store.0.lock().unwrap(), &team.id, &first_id).unwrap();
        remove_snapshot(&job.repo, &job.snapshot);
    }
}
