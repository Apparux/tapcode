//! 統筹記下的流程記錄：任務階段、計畫步驟與明確依賴。
//!
//! - 只寫記錄、不影響排程：admission、佇列與看守都不讀 `team_tasks.stage`、`team_flow_steps`、`team_dependencies`。
//! - 命令都限當值統筹（頁面派工帶的階段沿用頁面的派工權限）；寫完 `bump_revision`，不寫時間線事件。
//! - 這裡只驗證引用、存下記錄；步驟的狀態與依賴滿足與否由 `flow.rs` 在讀取時算。
//! - 依賴不成環：看記下的依賴，也看接到任務的步驟與返工、需求的工作範圍（`graph`）。

use super::dashboard::{
    find_requirement, next_prefixed_id, parse_prefixed_number, read_batches, read_requirements,
};
use super::*;

mod graph;
use graph::{check_link, check_reassign, notes_suffix, task_key, PlanGraph};

/// 階段原名最多幾個字。
const STAGE_NAME_MAX_CHARS: usize = 40;
/// 步驟名稱最多幾個字。
const STEP_NAME_MAX_CHARS: usize = 80;

/// 六個階段，也是「下一步」的排序。
pub(super) const STAGE_ORDER: [&str; 6] =
    ["plan", "develop", "review", "verify", "deliver", "other"];

/// 誰在寫：命令列（錯誤訊息可以提命令參數）或頁面（經 HTTP 回給頁面，不寫命令參數）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::teams) enum Caller {
    Command,
    Page,
}

/// 命令與頁面寫的階段：英文不分大小寫，也接受中文。
pub(super) fn parse_stage(raw: &str, caller: Caller) -> Result<&'static str> {
    let text = raw.trim();
    let stage = match text.to_ascii_lowercase().as_str() {
        "plan" | "方案" | "计划" | "計畫" | "計劃" => "plan",
        "develop" | "dev" | "开发" | "開發" | "实现" | "實現" | "實作" => "develop",
        "review" | "审查" | "審查" | "评审" | "評審" => "review",
        "verify" | "整合验证" | "整合驗證" | "验证" | "驗證" | "测试" | "測試" => {
            "verify"
        }
        "deliver" | "交付" | "合入" | "发布" | "發布" | "發佈" => "deliver",
        "other" | "其他" | "其它" => "other",
        _ => match caller {
            Caller::Command => bail!(
                "未知的阶段「{text}」：可用 方案（plan）、开发（develop）、审查（review）、整合验证（verify）、交付（deliver）、其他（other）；原名可写在 --stage-name，例如 --stage 方案 --stage-name 调研"
            ),
            // 頁面照介面文字：不寫英文代碼與命令參數。
            Caller::Page => bail!(
                "无法识别阶段「{text}」。可选择：方案、开发、审查、整合验证、交付、其他；其他名称可记为阶段原名"
            ),
        },
    };
    Ok(stage)
}

/// 存下來的階段：只認六個英文值，認不得的（例如之後的核心寫的）當成沒記。
pub(super) fn stored_stage(raw: Option<&str>) -> Option<&'static str> {
    let raw = raw?.trim();
    STAGE_ORDER.iter().copied().find(|stage| *stage == raw)
}

/// 命令回覆裡的階段名稱。
pub(super) fn stage_label(stage: &str) -> &'static str {
    match stage {
        "plan" => "方案",
        "develop" => "开发",
        "review" => "审查",
        "verify" => "整合验证",
        "deliver" => "交付",
        _ => "其他",
    }
}

fn step_state_label(state: &str) -> &'static str {
    match state {
        "done" => "已完成",
        "skipped" => "不适用",
        "cancelled" => "已取消",
        _ => "计划中",
    }
}

fn when_label(when: &str) -> &'static str {
    match when {
        "passed" => "通过",
        "merged" => "合入",
        "decided" => "决定",
        _ => "完成",
    }
}

// ───────────────────────────── 資料列 ─────────────────────────────

/// 一個計畫步驟（`team_flow_steps`）。
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct StepRow {
    pub id: String,
    pub requirement_id: String,
    pub stage: String,
    pub name: Option<String>,
    /// 記錄的狀態：planned、skipped、done、cancelled。
    pub state: String,
    /// 接到的任務編號。
    pub task_code: Option<String>,
    pub created_by: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

/// 一筆依賴（`team_dependencies`）：`after` 要等 `before` 達到 `when_cond`。
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct DependencyRow {
    pub id: String,
    pub before_ref: String,
    pub after_ref: String,
    pub kind: String,
    pub when_cond: String,
    pub created_by: Option<String>,
    pub created_at: u64,
    pub removed_at: Option<u64>,
}

fn number_order(id: &str, prefix: char) -> (u64, String) {
    (
        parse_prefixed_number(id, prefix).unwrap_or(u64::MAX),
        id.to_string(),
    )
}

/// 團隊的計畫步驟，照編號的數字排。
pub(super) fn read_steps(conn: &Connection, team_id: &str) -> Result<Vec<StepRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, requirement_id, stage, name, state, task_code, created_by, created_at, updated_at
         FROM team_flow_steps WHERE team_id = ?1",
    )?;
    let mut rows = stmt
        .query_map([team_id], |row| {
            Ok(StepRow {
                id: row.get(0)?,
                requirement_id: row.get(1)?,
                stage: row.get(2)?,
                name: row.get(3)?,
                state: row.get(4)?,
                task_code: row.get(5)?,
                created_by: row.get(6)?,
                created_at: row.get::<_, i64>(7)?.max(0) as u64,
                updated_at: row.get::<_, i64>(8)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    rows.sort_by_cached_key(|row| number_order(&row.id, 'S'));
    Ok(rows)
}

/// 團隊的依賴，照編號的數字排；`include_removed` 為假時只回還沒移除的。
pub(super) fn read_dependencies(
    conn: &Connection,
    team_id: &str,
    include_removed: bool,
) -> Result<Vec<DependencyRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, before_ref, after_ref, kind, when_cond, created_by, created_at, removed_at
         FROM team_dependencies WHERE team_id = ?1 AND (?2 OR removed_at IS NULL)",
    )?;
    let mut rows = stmt
        .query_map(params![team_id, include_removed], |row| {
            Ok(DependencyRow {
                id: row.get(0)?,
                before_ref: row.get(1)?,
                after_ref: row.get(2)?,
                kind: row.get(3)?,
                when_cond: row.get(4)?,
                created_by: row.get(5)?,
                created_at: row.get::<_, i64>(6)?.max(0) as u64,
                removed_at: row.get::<_, Option<i64>>(7)?.map(|at| at.max(0) as u64),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    rows.sort_by_cached_key(|row| number_order(&row.id, 'L'));
    Ok(rows)
}

/// 成員換了會話（首次喚醒、接替、刪除後重開）時，步驟、依賴、共同等待與交付的記錄者跟著換，與審查、團隊事件相同；
/// 不然 `createdBy` 指向已不在成員名單裡的舊會話，畫面認不出是誰記的。
pub(super) fn replace_session(
    conn: &Connection,
    team_id: &str,
    old_session_id: &str,
    new_session_id: &str,
) -> Result<()> {
    for sql in [
        "UPDATE team_flow_steps SET created_by = ?1 WHERE team_id = ?2 AND created_by = ?3",
        "UPDATE team_dependencies SET created_by = ?1 WHERE team_id = ?2 AND created_by = ?3",
        "UPDATE team_dependencies SET removed_by = ?1 WHERE team_id = ?2 AND removed_by = ?3",
        "UPDATE team_waits SET source_session_id = ?1 WHERE team_id = ?2 AND source_session_id = ?3",
        "UPDATE team_waits SET resolved_by = ?1 WHERE team_id = ?2 AND resolved_by = ?3",
        "UPDATE team_deliveries SET created_by = ?1 WHERE team_id = ?2 AND created_by = ?3",
    ] {
        conn.execute(sql, params![new_session_id, team_id, old_session_id])?;
    }
    Ok(())
}

/// 寫入時要看的任務欄位。
#[derive(Debug, Clone)]
struct TaskHead {
    id: String,
    code: String,
    status: String,
    requirement_id: Option<String>,
    stage: Option<String>,
    stage_name: Option<String>,
    rework_of: Option<String>,
    batch_id: Option<String>,
    review_of: Option<String>,
}

fn read_task_heads(conn: &Connection, team_id: &str) -> Result<Vec<TaskHead>> {
    let mut stmt = conn.prepare(
        "SELECT id, code, status, requirement_id, stage, stage_name, rework_of, batch_id, review_of FROM team_tasks
         WHERE team_id = ?1 ORDER BY rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TaskHead {
                id: row.get(0)?,
                code: row.get(1)?,
                status: row.get(2)?,
                requirement_id: row.get(3)?,
                stage: row.get(4)?,
                stage_name: row.get(5)?,
                rework_of: row.get(6)?,
                batch_id: row.get(7)?,
                review_of: row.get(8)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 照任務 ID、編號（不分大小寫）或編號裡的數字（T1 與 T01 相同）找任務，與 `team task set` 相同。
fn find_task<'a>(tasks: &'a [TaskHead], hint: &str) -> Option<&'a TaskHead> {
    let hint = hint.trim();
    if hint.is_empty() {
        return None;
    }
    tasks
        .iter()
        .find(|task| task.id == hint || task.code.eq_ignore_ascii_case(hint))
        .or_else(|| {
            let num = parse_prefixed_number(hint, 'T')?;
            tasks
                .iter()
                .find(|task| parse_prefixed_number(&task.code, 'T') == Some(num))
        })
}

fn find_step<'a>(steps: &'a [StepRow], hint: &str) -> Option<&'a StepRow> {
    let hint = hint.trim();
    if hint.is_empty() {
        return None;
    }
    steps
        .iter()
        .find(|step| step.id.eq_ignore_ascii_case(hint))
        .or_else(|| {
            let num = parse_prefixed_number(hint, 'S')?;
            steps
                .iter()
                .find(|step| parse_prefixed_number(&step.id, 'S') == Some(num))
        })
}

fn find_dependency<'a>(deps: &'a [DependencyRow], hint: &str) -> Option<&'a DependencyRow> {
    let hint = hint.trim();
    deps.iter()
        .find(|dep| dep.id.eq_ignore_ascii_case(hint))
        .or_else(|| {
            let num = parse_prefixed_number(hint, 'L')?;
            deps.iter()
                .find(|dep| parse_prefixed_number(&dep.id, 'L') == Some(num))
        })
}

// ───────────────────────────── 引用 ─────────────────────────────

/// 依賴兩端的種類。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RefKind {
    Task,
    Step,
    Requirement,
    /// 共同等待。
    Wait,
}

impl RefKind {
    fn prefix(self) -> &'static str {
        match self {
            Self::Task => "task",
            Self::Step => "step",
            Self::Requirement => "requirement",
            Self::Wait => "wait",
        }
    }
}

/// 拆開存下來的引用（`task:T41`）；格式不對時是 `None`。
pub(super) fn split_ref(stored: &str) -> Option<(RefKind, &str)> {
    let (kind, id) = stored.trim().split_once(':')?;
    let kind = match kind.trim().to_ascii_lowercase().as_str() {
        "task" => RefKind::Task,
        "step" => RefKind::Step,
        "requirement" => RefKind::Requirement,
        "wait" => RefKind::Wait,
        _ => return None,
    };
    let id = id.trim();
    (!id.is_empty()).then_some((kind, id))
}

/// 命令寫的引用：`task:T41`，或只寫 `T41`、`S3`、`R12`、`D17`（照開頭的字母）。
fn parse_ref_input(raw: &str) -> Result<(RefKind, &str)> {
    let text = raw.trim();
    let unknown = || {
        anyhow::anyhow!(
            "无法识别的引用「{text}」：请写 task:T41、step:S3、requirement:R12 或 wait:D17（也可以只写 T41、S3、R12、D17）"
        )
    };
    if text.contains(':') {
        return split_ref(text).ok_or_else(unknown);
    }
    let kind = match text.chars().next().map(|c| c.to_ascii_uppercase()) {
        Some('T') => RefKind::Task,
        Some('S') => RefKind::Step,
        Some('R') => RefKind::Requirement,
        Some('D') => RefKind::Wait,
        _ => return Err(unknown()),
    };
    Ok((kind, text))
}

/// 寫依賴與共同等待目標時查引用用的團隊資料：只有這個團隊的，指到別的團隊的編號一律找不到。
pub(super) struct RefIndex {
    tasks: Vec<TaskHead>,
    steps: Vec<StepRow>,
    requirements: Vec<dashboard::TeamRequirement>,
    batches: Vec<dashboard::TeamBatch>,
    waits: Vec<super::flow_waits::WaitRow>,
}

impl RefIndex {
    pub(super) fn load(conn: &Connection, team_id: &str) -> Result<Self> {
        Ok(Self {
            tasks: read_task_heads(conn, team_id)?,
            steps: read_steps(conn, team_id)?,
            requirements: read_requirements(conn, team_id)?,
            batches: read_batches(conn, team_id)?,
            waits: super::flow_waits::read_waits(conn, team_id)?,
        })
    }

    /// 這個團隊的依賴圖；`unlink` 是要當成還沒接任務的步驟。
    fn graph(&self, deps: &[DependencyRow], unlink: Option<&str>) -> PlanGraph {
        PlanGraph::build(&self.tasks, &self.steps, &self.batches, deps, unlink)
    }

    /// 把命令寫的引用換成存下來的寫法（`task:<編號>`、`step:<步驟 ID>`、`requirement:<需求 ID>`、`wait:<等待 ID>`）。
    pub(super) fn resolve(&self, raw: &str) -> Result<String> {
        let (kind, id) = parse_ref_input(raw)?;
        let canonical = match kind {
            RefKind::Task => find_task(&self.tasks, id)
                .map(|task| task.code.clone())
                .with_context(|| format!("找不到任务 {id}"))?,
            RefKind::Step => find_step(&self.steps, id)
                .map(|step| step.id.clone())
                .with_context(|| format!("找不到步骤 {id}"))?,
            RefKind::Requirement => find_requirement(&self.requirements, id)
                .map(|req| req.id.clone())
                .with_context(|| format!("找不到需求 {id}"))?,
            RefKind::Wait => super::flow_waits::find_wait(&self.waits, id)
                .map(|wait| wait.id.clone())
                .with_context(|| format!("找不到共同等待 {id}"))?,
        };
        Ok(format!("{}:{canonical}", kind.prefix()))
    }
}

fn ref_key(stored: &str) -> String {
    stored.trim().to_ascii_uppercase()
}

/// 新依賴寫入前的檢查結果。
#[derive(Debug, PartialEq)]
enum NewDependency<'a> {
    /// 同一對、同一條件已經記過：回原編號。
    Existing(&'a DependencyRow),
    Insert,
}

/// 新依賴的檢查（引用已換成存下來的寫法）：不自環、同一對不重複、不等自己的工作、加入後不成環。
/// 只看還沒移除的依賴；`graph` 由同一份 `deps` 建出。
fn check_new_dependency<'a>(
    graph: &PlanGraph,
    deps: &'a [DependencyRow],
    before: &str,
    after: &str,
    when: &str,
) -> Result<NewDependency<'a>> {
    if ref_key(before) == ref_key(after) {
        bail!("依赖的前后两端不能相同（{before}）");
    }
    let live: Vec<&DependencyRow> = deps.iter().filter(|dep| dep.removed_at.is_none()).collect();
    if let Some(dup) = live.iter().find(|dep| {
        ref_key(&dep.before_ref) == ref_key(before) && ref_key(&dep.after_ref) == ref_key(after)
    }) {
        if dup.when_cond == when {
            return Ok(NewDependency::Existing(dup));
        }
        bail!(
            "已有依赖 {}（{} 等 {} {}）；要改条件请先 team depend remove --id {}",
            dup.id,
            dup.after_ref,
            dup.before_ref,
            when_label(&dup.when_cond),
            dup.id
        );
    }
    // 接到任務的步驟與那個任務是同一件工作。
    let (b, a) = (graph.unit(before), graph.unit(after));
    if b == a {
        let linked = if graph.display(before) != before.trim() {
            graph.display(before)
        } else {
            graph.display(after)
        };
        bail!("依赖的前后两端是同一件工作：{linked}");
    }
    // 加入 before → after 之後成環：從 after 沿既有的邊（含返工與所屬需求）走得到 before。
    // 走到 before 只靠隱含的邊時，就是等自己的工作（返工任務等原任務、任務等自己所屬的需求）。
    if let Some(path) = graph.path(&a, &b) {
        let mut cycle = vec![graph.display(before), graph.display(after)];
        cycle.extend(
            path.nodes[1..path.nodes.len() - 1]
                .iter()
                .map(|key| graph.name(key)),
        );
        cycle.push(graph.display(before));
        bail!(
            "加入后会形成依赖环：{}{}",
            cycle.join(" → "),
            notes_suffix(&graph.notes(&path, Caller::Command))
        );
    }
    Ok(NewDependency::Insert)
}

/// 改任務的歸屬（`team task set` 的 `--rework-of`、`--requirement`、`--batch`，續派帶的需求與批次）前的檢查
/// ：照改了之後的歸屬重建依賴圖，新多出來的返工、所屬需求兩種隱含的邊與既有的路徑接成環
/// （含等自己的工作）就拒絕並列出環。值是改了之後的完整歸屬；沒有改動時不建圖。
pub(in crate::teams) fn check_task_reassign(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
    requirement_id: Option<&str>,
    batch_id: Option<&str>,
    rework_of: Option<&str>,
    caller: Caller,
) -> Result<()> {
    let before = read_task_heads(conn, team_id)?;
    let Some(i) = before.iter().position(|task| task.id == task_id) else {
        return Ok(());
    };
    let value = |raw: Option<&str>| {
        raw.map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    let mut after = before.clone();
    let task = &mut after[i];
    task.requirement_id = value(requirement_id);
    task.batch_id = value(batch_id);
    task.rework_of = value(rework_of);
    let current = &before[i];
    if (
        &current.requirement_id,
        &current.batch_id,
        &current.rework_of,
    ) == (&task.requirement_id, &task.batch_id, &task.rework_of)
    {
        return Ok(());
    }
    let what = match caller {
        Caller::Command => format!("改动任务 {} 的归属", current.code),
        Caller::Page => format!("更改任务 {} 的归属", current.code),
    };
    let batches = read_batches(conn, team_id)?;
    check_reassign_in(
        conn,
        team_id,
        (&before, &after),
        (&batches, &batches),
        &what,
        caller,
    )
}

/// 改批次的需求（`team batch set --requirement`）前的檢查：沒有自己需求的任務照批次的需求歸屬，
/// 所以同樣照改了之後的歸屬重建依賴圖，成環就拒絕。
pub(in crate::teams) fn check_batch_requirement(
    conn: &Connection,
    team_id: &str,
    batch_id: &str,
    requirement_id: Option<&str>,
) -> Result<()> {
    let before = read_batches(conn, team_id)?;
    let Some(i) = before.iter().position(|batch| batch.id == batch_id) else {
        return Ok(());
    };
    let next = requirement_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    if before[i].requirement_id == next {
        return Ok(());
    }
    let mut after = before.clone();
    after[i].requirement_id = next;
    let tasks = read_task_heads(conn, team_id)?;
    let what = format!("改动批次 {batch_id} 的需求");
    check_reassign_in(
        conn,
        team_id,
        (&tasks, &tasks),
        (&before, &after),
        &what,
        Caller::Command,
    )
}

/// 照改之前與改了之後的任務、批次各建一張圖，交給 [`check_reassign`]；沒有記下的依賴時不會成環，不建圖。
fn check_reassign_in(
    conn: &Connection,
    team_id: &str,
    tasks: (&[TaskHead], &[TaskHead]),
    batches: (&[dashboard::TeamBatch], &[dashboard::TeamBatch]),
    what: &str,
    caller: Caller,
) -> Result<()> {
    let deps = read_dependencies(conn, team_id, false)?;
    if deps.iter().all(|dep| dep.removed_at.is_some()) {
        return Ok(());
    }
    let steps = read_steps(conn, team_id)?;
    let before = PlanGraph::build(tasks.0, &steps, batches.0, &deps, None);
    let after = PlanGraph::build(tasks.1, &steps, batches.1, &deps, None);
    check_reassign(&before, &after, what, caller)
}

fn parse_when(raw: &str) -> Result<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "" | "done" => Ok("done"),
        "passed" => Ok("passed"),
        "merged" => Ok("merged"),
        "decided" => Ok("decided"),
        other => {
            bail!("未知的依赖条件「{other}」：可用 done（完成）、passed（通过）、merged（合入）、decided（决定）")
        }
    }
}

// ───────────────────────────── 任務的階段與步驟 ─────────────────────────────

/// 改階段的參數：`None` 不改，`Some(None)` 清除，`Some(Some(階段))` 改成那個階段。
type StageArg = Option<Option<&'static str>>;
/// 改名稱的參數：`None` 不改，`Some(None)` 清除。
type NameArg = Option<Option<String>>;

fn stage_arg(raw: Option<&str>, allow_clear: bool, caller: Caller) -> Result<StageArg> {
    match raw.map(str::trim) {
        None => Ok(None),
        Some("") => Ok(allow_clear.then_some(None)),
        Some(text) => Ok(Some(Some(parse_stage(text, caller)?))),
    }
}

fn name_arg(raw: Option<&str>, label: &str, max: usize) -> Result<NameArg> {
    match raw.map(str::trim) {
        None => Ok(None),
        Some("") => Ok(Some(None)),
        Some(text) if text.chars().count() > max => bail!("{label}最多 {max} 字"),
        Some(text) => Ok(Some(Some(text.to_string()))),
    }
}

/// 寫入後的（階段, 原名）：換了階段又沒給原名時清掉舊的原名（原名屬於舊的階段）。
fn combine_stage(
    current: (Option<String>, Option<String>),
    stage: StageArg,
    name: NameArg,
    caller: Caller,
) -> Result<(Option<String>, Option<String>)> {
    let next_stage = match stage {
        None => current.0.clone(),
        Some(stage) => stage.map(str::to_string),
    };
    let changed = next_stage != current.0;
    let next_name = match name {
        Some(name) => name,
        None if changed => None,
        None => current.1,
    };
    if next_stage.is_none() && next_name.is_some() {
        match caller {
            Caller::Command => bail!("任务还没有阶段：--stage-name 需要配合 --stage"),
            Caller::Page => bail!("任务尚未设置阶段，填写阶段原名时须同时选择阶段"),
        }
    }
    Ok((next_stage, next_name))
}

/// `team task set` 的 `--stage`、`--stage-name`（`--stage ""` 清除階段與原名）；兩個都沒給時是 `None`。
pub(super) fn task_set_stage(
    current: (Option<String>, Option<String>),
    stage: Option<&str>,
    name: Option<&str>,
) -> Result<Option<(Option<String>, Option<String>)>> {
    let stage = stage_arg(stage, true, Caller::Command)?;
    let name = name_arg(name, "阶段原名", STAGE_NAME_MAX_CHARS)?;
    if stage.is_none() && name.is_none() {
        return Ok(None);
    }
    combine_stage(current, stage, name, Caller::Command).map(Some)
}

/// 剝除可選的 `task:` 前綴（不分大小寫）。
pub(super) fn strip_task_prefix(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some((prefix, rest)) = trimmed.split_once(':') {
        if prefix.trim().eq_ignore_ascii_case("task") {
            return rest.trim();
        }
    }
    trimmed
}

/// 允許的受阻等待對象；認不得的回傳錯誤。
pub(super) fn parse_waiting_on(raw: &str, caller: Caller) -> Result<&'static str> {
    let text = raw.trim();
    match text.to_ascii_lowercase().as_str() {
        "user" => Ok("user"),
        "leader" => Ok("leader"),
        "member" => Ok("member"),
        "external" => Ok("external"),
        "resource" => Ok("resource"),
        _ => match caller {
            Caller::Command => bail!(
                "未知的等待对象「{text}」：可用 user（用户）、leader（统筹）、member（其他成员）、external（外部条件）、resource（资源）"
            ),
            Caller::Page => bail!(
                "无法识别等待对象「{text}」。可选择：用户、统筹、其他成员、外部条件、资源"
            ),
        },
    }
}

/// 存下來的受阻等待對象：只認五個英文值，其餘當成未分類。
pub(super) fn stored_waiting_on(raw: &str) -> Option<&'static str> {
    match raw.trim() {
        "user" => Some("user"),
        "leader" => Some("leader"),
        "member" => Some("member"),
        "external" => Some("external"),
        "resource" => Some("resource"),
        _ => None,
    }
}

/// `team task set --review-of` 解析與核對：`""` 清除；同團隊存在且不能審自己。
pub(super) fn task_set_review_of(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
    task_code: &str,
    raw: Option<&str>,
) -> Result<Option<Option<String>>> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Some(None));
    }
    let tasks = read_task_heads(conn, team_id)?;
    let hint = strip_task_prefix(trimmed);
    let found = find_task(&tasks, hint).with_context(|| format!("找不到被审任务 {trimmed}"))?;
    if found.id == task_id {
        bail!("任务 {task_code} 不能审查自己");
    }
    Ok(Some(Some(found.code.clone())))
}

/// 派工請求裡的階段、步驟與審查對象（`team assign --stage/--stage-name/--step/--review-of`、頁面的 `stage`、`stageName`、`step`、`reviewOf`）。
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct PlanHints {
    pub stage: Option<String>,
    pub stage_name: Option<String>,
    pub step: Option<String>,
    pub review_of: Option<String>,
}

impl PlanHints {
    fn is_empty(&self) -> bool {
        let blank = |value: &Option<String>| value.as_deref().is_none_or(|v| v.trim().is_empty());
        blank(&self.stage)
            && self.stage_name.is_none()
            && blank(&self.step)
            && blank(&self.review_of)
    }

    pub(super) fn from_request(req: &Value) -> Self {
        let field = |key: &str| req.get(key).and_then(Value::as_str).map(str::to_string);
        Self {
            stage: field("stage"),
            stage_name: field("stageName"),
            step: field("step"),
            review_of: field("reviewOf"),
        }
    }
}

/// 派工要一起寫下的階段、步驟與審查對象。
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct TaskPlan {
    /// 寫入後的（階段, 原名）；`None` 表示不改。
    pub stage: Option<(Option<String>, Option<String>)>,
    /// 要接到這個任務的步驟 ID。
    pub step: Option<String>,
    /// 寫入後的審查對象編號（被審任務 `code`）；`None` 表示不改。
    pub review_of: Option<Option<String>>,
}

impl TaskPlan {
    pub(super) fn is_empty(&self) -> bool {
        self.stage.is_none() && self.step.is_none() && self.review_of.is_none()
    }

    /// 回覆給命令的摘要；沒有要寫的時是 null。
    pub(super) fn to_json(&self) -> Value {
        if self.is_empty() {
            return Value::Null;
        }
        let (stage, name) = self.stage.clone().unwrap_or_default();
        let review_of = self.review_of.clone().flatten();
        json!({"stage": stage, "stageName": name, "step": self.step, "reviewOf": review_of})
    }
}

/// 派工時的階段、步驟與審查對象：驗證後傳回要寫的內容。`requirement_id` 是已解析的 `--requirement`，沒給時沿用步驟或被審任務的需求；
/// `rework_of` 是返工來源的編號（沒給階段或審查對象時沿用上一輪的）；`existing` 是續派的原任務 ID。
/// 接上步驟會讓步驟與任務成為同一件工作，所以也檢查這樣會不會成環。
pub(super) fn resolve_task_plan(
    conn: &Connection,
    team_id: &str,
    hints: &PlanHints,
    requirement_id: &mut Option<String>,
    rework_of: Option<&str>,
    existing: Option<&str>,
    caller: Caller,
) -> Result<TaskPlan> {
    let mut stage = stage_arg(hints.stage.as_deref(), false, caller)?;
    let mut name = name_arg(
        hints.stage_name.as_deref(),
        "阶段原名",
        STAGE_NAME_MAX_CHARS,
    )?;
    let step_hint = hints
        .step
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let review_of_hint = hints
        .review_of
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if stage.is_none()
        && name.is_none()
        && step_hint.is_none()
        && review_of_hint.is_none()
        && rework_of.is_none()
    {
        return Ok(TaskPlan::default());
    }
    let tasks = read_task_heads(conn, team_id)?;
    let current_task = existing.and_then(|id| tasks.iter().find(|task| task.id == id));
    let mut review_of: Option<Option<String>> = None;
    if let Some(raw) = review_of_hint {
        let hint = strip_task_prefix(raw);
        let found = find_task(&tasks, hint).ok_or_else(|| match caller {
            Caller::Command => anyhow::anyhow!("找不到被审任务 {raw}"),
            Caller::Page => anyhow::anyhow!("找不到要审查的任务 {raw}"),
        })?;
        if let Some(cur) = current_task {
            if found.id == cur.id {
                bail!("任务 {} 不能审查自己", cur.code);
            }
        }
        // 沒指定需求且原任務無需求時，沿用被審任務（或其批次）的需求，讓審查任務歸在同一個需求列。
        if requirement_id.is_none() && current_task.is_none_or(|task| task.requirement_id.is_none())
        {
            let target_req = found
                .requirement_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .or_else(|| {
                    let bid = found.batch_id.as_deref()?.trim();
                    let batches = read_batches(conn, team_id).ok()?;
                    batches
                        .into_iter()
                        .find(|b| b.id == bid)
                        .and_then(|b| b.requirement_id)
                        .filter(|r| !r.trim().is_empty())
                });
            if target_req.is_some() {
                *requirement_id = target_req;
            }
        }
        review_of = Some(Some(found.code.clone()));
    }
    let mut step = None;
    if let Some(hint) = step_hint {
        let steps = read_steps(conn, team_id)?;
        let row = find_step(&steps, hint).with_context(|| format!("找不到步骤 {hint}"))?;
        match row.state.as_str() {
            "cancelled" => bail!("步骤 {} 已取消", row.id),
            "skipped" => bail!("步骤 {} 已标为不适用", row.id),
            _ => {}
        }
        let linked = row
            .task_code
            .as_deref()
            .and_then(|code| find_task(&tasks, code));
        let same = linked
            .zip(current_task)
            .is_some_and(|(linked, current)| linked.id == current.id);
        if let Some(linked) = linked.filter(|task| !same && task.status != "cancelled") {
            let (id, code) = (&row.id, &linked.code);
            // 已經帶了返工來源、又帶已接到那個任務的步驟：步驟本來就照原任務與它的返工算，拿掉步驟即可。
            let rework_here = rework_of
                .and_then(|hint| find_task(&tasks, hint))
                .is_some_and(|source| source.id == linked.id);
            match (caller, rework_here) {
                (Caller::Command, true) => bail!(
                    "步骤 {id} 已接到任务 {code}；返工任务不用再带 --step，去掉即可（步骤的状态会照 {code} 与它的返工算）"
                ),
                (Caller::Command, false) if rework_of.is_some() => {
                    bail!("步骤 {id} 已接到任务 {code}；要改接请用 team step set --id {id} --task")
                }
                (Caller::Command, false) => bail!(
                    "步骤 {id} 已接到任务 {code}；返工请用 --rework-of {code}，改接请用 team step set --id {id} --task"
                ),
                (Caller::Page, true) => bail!(
                    "步骤 {id} 已关联任务 {code}。返工任务无需选择步骤，步骤状态按任务 {code} 及其返工计算"
                ),
                (Caller::Page, false) => bail!("步骤 {id} 已关联任务 {code}，不能再关联新任务"),
            }
        }
        let own = requirement_id
            .clone()
            .or_else(|| current_task.and_then(|task| task.requirement_id.clone()));
        if let Some(own) = own.filter(|own| !own.eq_ignore_ascii_case(&row.requirement_id)) {
            bail!(
                "步骤 {} 属于需求 {}，与任务的需求 {own} 不同",
                row.id,
                row.requirement_id
            );
        }
        if requirement_id.is_none() && current_task.is_none_or(|task| task.requirement_id.is_none())
        {
            *requirement_id = Some(row.requirement_id.clone());
        }
        let step_stage = stored_stage(Some(&row.stage)).unwrap_or("other");
        match stage {
            Some(Some(given)) if given != step_stage => {
                let (id, own, given) = (&row.id, stage_label(step_stage), stage_label(given));
                match caller {
                    Caller::Command => bail!("步骤 {id} 属于{own}，与 --stage {given} 不同"),
                    Caller::Page => bail!("步骤 {id} 属于{own}，与所选阶段{given}不同"),
                }
            }
            _ => stage = Some(Some(step_stage)),
        }
        if !same {
            let deps = read_dependencies(conn, team_id, false)?;
            let batches = read_batches(conn, team_id)?;
            let mut graph = PlanGraph::build(&tasks, &steps, &batches, &deps, Some(&row.id));
            let key = match current_task {
                Some(task) => task_key(&task.code),
                None => {
                    let key = "TASK:#NEW".to_string();
                    let source = rework_of
                        .and_then(|hint| find_task(&tasks, hint))
                        .map(|task| task.code.as_str());
                    graph.add_task(&key, "新任务", source, requirement_id.as_deref());
                    key
                }
            };
            check_link(&graph, &row.id, &key, caller)?;
        }
        step = Some(row.id.clone());
    }
    // 返工任務沒給階段或審查對象時沿用上一輪的（寫入時記成明確的值，投影不推斷）。
    if current_task.is_none() {
        if let Some(previous) = rework_of.and_then(|code| find_task(&tasks, code)) {
            if stage.is_none() {
                if let Some(previous_stage) = stored_stage(previous.stage.as_deref()) {
                    stage = Some(Some(previous_stage));
                    if name.is_none() {
                        name = Some(previous.stage_name.clone());
                    }
                }
            }
            if review_of.is_none() {
                if let Some(prev_target) = previous
                    .review_of
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    review_of = Some(Some(prev_target.to_string()));
                }
            }
        }
    }
    // 審查任務（指定了 review_of，或續派的任務本身有 review_of 且本次改階段）的階段只能是 review；
    // 未指定階段時自動設為 review，讓審查任務明確落在審查欄。
    let has_review_target = review_of.as_ref().is_some_and(Option::is_some)
        || (review_of.is_none()
            && current_task.is_some_and(|task| {
                task.review_of
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
            }));
    if has_review_target {
        match stage {
            Some(Some(other)) if other != "review" => match caller {
                Caller::Command => bail!(
                    "指定了 --review-of 的审查任务阶段只能是审查（review），不能是{}",
                    stage_label(other)
                ),
                Caller::Page => bail!("指定了审查对象的任务阶段只能为审查"),
            },
            None if review_of.is_some() => stage = Some(Some("review")),
            _ => {}
        }
    }
    if stage.is_none() && name.is_none() {
        return Ok(TaskPlan {
            stage: None,
            step,
            review_of,
        });
    }
    let current = current_task
        .map(|task| (task.stage.clone(), task.stage_name.clone()))
        .unwrap_or_default();
    Ok(TaskPlan {
        stage: Some(combine_stage(current, stage, name, caller)?),
        step,
        review_of,
    })
}

/// 在寫任務的同一個交易裡寫下階段、步驟與審查對象。
pub(super) fn apply_task_plan(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
    task_code: &str,
    plan: &TaskPlan,
    at: u64,
) -> Result<()> {
    if let Some((stage, name)) = &plan.stage {
        conn.execute(
            "UPDATE team_tasks SET stage = ?1, stage_name = ?2 WHERE team_id = ?3 AND id = ?4",
            params![stage, name, team_id, task_id],
        )?;
    }
    if let Some(review_of) = &plan.review_of {
        conn.execute(
            "UPDATE team_tasks SET review_of = ?1 WHERE team_id = ?2 AND id = ?3",
            params![review_of, team_id, task_id],
        )?;
    }
    if let Some(step) = &plan.step {
        conn.execute(
            "UPDATE team_flow_steps SET task_code = ?1, updated_at = ?2 WHERE team_id = ?3 AND id = ?4",
            params![task_code, at as i64, team_id, step],
        )?;
    }
    Ok(())
}

/// 重複的派工命令：這次要寫的階段、步驟與審查對象是不是已經是這樣（不是時回覆提示「归类未更改」）。
fn plan_matches(
    conn: &Connection,
    team_id: &str,
    task: &TeamTask,
    plan: &TaskPlan,
) -> Result<bool> {
    if let Some(wanted) = &plan.stage {
        let stored: (Option<String>, Option<String>) = conn.query_row(
            "SELECT stage, stage_name FROM team_tasks WHERE team_id = ?1 AND id = ?2",
            params![team_id, task.id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        if &stored != wanted {
            return Ok(false);
        }
    }
    if let Some(wanted) = &plan.review_of {
        let stored: Option<String> = conn.query_row(
            "SELECT review_of FROM team_tasks WHERE team_id = ?1 AND id = ?2",
            params![team_id, task.id],
            |row| row.get(0),
        )?;
        if &stored != wanted {
            return Ok(false);
        }
    }
    if let Some(step) = &plan.step {
        let linked: Option<String> = conn
            .query_row(
                "SELECT task_code FROM team_flow_steps WHERE team_id = ?1 AND id = ?2",
                params![team_id, step],
                |row| row.get(0),
            )
            .optional()?
            .flatten();
        if !linked.is_some_and(|code| code.eq_ignore_ascii_case(&task.code)) {
            return Ok(false);
        }
    }
    Ok(true)
}

/// 重複的派工命令（已分派、還沒結束）：這次帶的階段與步驟和任務現有的不同時為真，回覆提示「归类未更改」。
pub(super) fn plan_differs(
    conn: &Connection,
    team_id: &str,
    hints: &PlanHints,
    task: &TeamTask,
) -> Result<bool> {
    if hints.is_empty() {
        return Ok(false);
    }
    let mut requirement = task.requirement_id.clone();
    match resolve_task_plan(
        conn,
        team_id,
        hints,
        &mut requirement,
        None,
        Some(&task.id),
        Caller::Command,
    ) {
        Ok(plan) => Ok(!plan_matches(conn, team_id, task, &plan)?),
        Err(_) => Ok(true),
    }
}

/// 命令回覆裡的「阶段 开发（调研），步骤 S3」。
pub(super) fn plan_text(plan: &Value) -> Option<String> {
    let mut parts = Vec::new();
    if let Some(stage) = plan["stage"].as_str() {
        match plan["stageName"].as_str() {
            Some(name) => parts.push(format!("阶段 {}（{name}）", stage_label(stage))),
            None => parts.push(format!("阶段 {}", stage_label(stage))),
        }
    }
    if let Some(step) = plan["step"].as_str() {
        parts.push(format!("步骤 {step}"));
    }
    if let Some(review_of) = plan["reviewOf"].as_str() {
        parts.push(format!("审查 {review_of}"));
    }
    (!parts.is_empty()).then(|| parts.join("，"))
}

// ───────────────────────────── 命令（伺服器端） ─────────────────────────────

pub(super) fn require_leader(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    denied: &'static str,
) -> Result<leadership::Route> {
    leadership::require_effective_caller(&store.0.lock().unwrap(), &team.id, &me.session_id)
        .context(denied)
}

pub(super) fn ensure_active_team(store: &Store, team_id: &str) -> Result<()> {
    load_team(store, team_id)?
        .filter(|team| team.status != "archived")
        .context("团队不存在或已归档")?;
    Ok(())
}

pub(super) fn str_field<'a>(req: &'a Value, key: &str) -> Option<&'a str> {
    req.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn parse_step_state(raw: &str) -> Result<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "planned" => Ok("planned"),
        "done" => Ok("done"),
        "skipped" => Ok("skipped"),
        "cancelled" | "canceled" => Ok("cancelled"),
        other => bail!("步骤状态只能是 planned、done、skipped 或 cancelled（收到「{other}」）"),
    }
}

fn step_json(step: &StepRow) -> Value {
    json!({
        "id": step.id,
        "requirementId": step.requirement_id,
        "stage": step.stage,
        "name": step.name,
        "state": step.state,
        "taskCode": step.task_code,
    })
}

fn dependency_json(dep: &DependencyRow) -> Value {
    json!({
        "id": dep.id,
        "before": dep.before_ref,
        "after": dep.after_ref,
        "when": dep.when_cond,
        "removed": dep.removed_at.is_some(),
    })
}

fn write_step(conn: &Connection, team_id: &str, step: &StepRow, insert: bool) -> Result<()> {
    if insert {
        conn.execute(
            "INSERT INTO team_flow_steps (team_id, id, requirement_id, stage, name, state, task_code, created_by, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                team_id,
                step.id,
                step.requirement_id,
                step.stage,
                step.name,
                step.state,
                step.task_code,
                step.created_by,
                step.created_at as i64,
                step.updated_at as i64,
            ],
        )?;
    } else {
        conn.execute(
            "UPDATE team_flow_steps SET stage = ?1, name = ?2, state = ?3, task_code = ?4, updated_at = ?5
             WHERE team_id = ?6 AND id = ?7",
            params![
                step.stage,
                step.name,
                step.state,
                step.task_code,
                step.updated_at as i64,
                team_id,
                step.id,
            ],
        )?;
    }
    Ok(())
}

/// `team step add|skip|set`。
pub(super) fn ipc_step(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以记录计划步骤")?;
    let action = str_field(req, "action").context("缺少 step 子命令")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let now_ms = now();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let steps = read_steps(&tx, &team.id)?;
    let (step, repeated) = match action {
        "add" | "skip" => {
            let skip = action == "skip";
            let hint = str_field(req, "requirement").context("请指定需求编号（--requirement）")?;
            let requirements = read_requirements(&tx, &team.id)?;
            let requirement = find_requirement(&requirements, hint)
                .with_context(|| format!("找不到需求 {hint}"))?;
            if requirement.status != "open" {
                bail!("需求 {} 已结束，不能再记录步骤", requirement.id);
            }
            let stage = parse_stage(
                str_field(req, "stage").context("请指定阶段（--stage）")?,
                Caller::Command,
            )?;
            let name = name_arg(
                req.get("name").and_then(Value::as_str),
                "步骤名称",
                STEP_NAME_MAX_CHARS,
            )?
            .flatten();
            if !skip && name.is_none() {
                bail!("请指定步骤名称（--name）");
            }
            // 同一需求、同一階段：同名的計畫步驟、或已有的不適用記錄（沒取消的）就是同一筆。
            let dup = steps.iter().find(|step| {
                step.requirement_id == requirement.id
                    && step.stage == stage
                    && if skip {
                        step.state == "skipped"
                    } else {
                        !matches!(step.state.as_str(), "skipped" | "cancelled") && step.name == name
                    }
            });
            match dup {
                Some(dup) => (dup.clone(), true),
                None => {
                    let row = StepRow {
                        id: next_prefixed_id(steps.iter().map(|step| &step.id), 'S'),
                        requirement_id: requirement.id.clone(),
                        stage: stage.to_string(),
                        name,
                        state: if skip { "skipped" } else { "planned" }.to_string(),
                        task_code: None,
                        created_by: Some(me.session_id.clone()),
                        created_at: now_ms,
                        updated_at: now_ms,
                    };
                    write_step(&tx, &team.id, &row, true)?;
                    (row, false)
                }
            }
        }
        "set" => {
            let hint = str_field(req, "id").context("请指定步骤编号（--id）")?;
            let mut row = find_step(&steps, hint)
                .cloned()
                .with_context(|| format!("找不到步骤 {hint}"))?;
            let name = name_arg(
                req.get("name").and_then(Value::as_str),
                "步骤名称",
                STEP_NAME_MAX_CHARS,
            )?;
            let stage = match req.get("stage").and_then(Value::as_str).map(str::trim) {
                None => None,
                Some("") => bail!("步骤必须有阶段"),
                Some(text) => Some(parse_stage(text, Caller::Command)?),
            };
            let state = req
                .get("state")
                .and_then(Value::as_str)
                .map(parse_step_state)
                .transpose()?;
            let task = req.get("task").and_then(Value::as_str).map(str::trim);
            if name.is_none() && stage.is_none() && state.is_none() && task.is_none() {
                bail!("请至少指定 --name、--stage、--state 或 --task 中的一项");
            }
            if let Some(name) = name {
                row.name = name;
            }
            if let Some(stage) = stage {
                row.stage = stage.to_string();
            }
            if let Some(state) = state {
                row.state = state.to_string();
            }
            match task {
                None => {}
                Some("") => row.task_code = None,
                Some(hint) => {
                    let tasks = read_task_heads(&tx, &team.id)?;
                    let found =
                        find_task(&tasks, hint).with_context(|| format!("找不到任务 {hint}"))?;
                    if let Some(other) = found
                        .requirement_id
                        .as_deref()
                        .filter(|r| !r.eq_ignore_ascii_case(&row.requirement_id))
                    {
                        bail!(
                            "任务 {} 属于需求 {other}，与步骤 {} 的需求 {} 不同",
                            found.code,
                            row.id,
                            row.requirement_id
                        );
                    }
                    // 接上後步驟與任務是同一件工作：兩者之間已有依賴的路徑就會成環。
                    let already = row
                        .task_code
                        .as_deref()
                        .and_then(|code| find_task(&tasks, code))
                        .is_some_and(|task| task.id == found.id);
                    if !already {
                        let deps = read_dependencies(&tx, &team.id, false)?;
                        let batches = read_batches(&tx, &team.id)?;
                        let graph =
                            PlanGraph::build(&tasks, &steps, &batches, &deps, Some(&row.id));
                        check_link(&graph, &row.id, &task_key(&found.code), Caller::Command)?;
                    }
                    row.task_code = Some(found.code.clone());
                }
            }
            row.updated_at = now_ms;
            write_step(&tx, &team.id, &row, false)?;
            (row, false)
        }
        other => bail!("未知的 step 子命令：{other}"),
    };
    tx.commit()?;
    drop(conn);
    if !repeated {
        bump_revision();
    }
    Ok(json!({"ok": true, "step": step_json(&step), "repeated": repeated}))
}

/// `team depend add|remove`。
pub(super) fn ipc_depend(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以记录依赖")?;
    let action = str_field(req, "action").context("缺少 depend 子命令")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let now_ms = now();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let deps = read_dependencies(&tx, &team.id, true)?;
    let (dep, repeated) = match action {
        "add" => {
            let before_raw = str_field(req, "before").context("请指定前置（--before）")?;
            let after_raw = str_field(req, "after").context("请指定后续（--after）")?;
            let explicit_when = req
                .get("when")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let index = RefIndex::load(&tx, &team.id)?;
            let before = index.resolve(before_raw)?;
            let after = index.resolve(after_raw)?;
            if matches!(split_ref(&after), Some((RefKind::Wait, _))) {
                bail!("共同等待不能作为依赖的后续（{after}）");
            }
            let before_is_wait = matches!(split_ref(&before), Some((RefKind::Wait, _)));
            let when = match (before_is_wait, explicit_when) {
                (true, None) => "decided",
                (true, Some(raw)) => {
                    let parsed = parse_when(raw)?;
                    if parsed != "decided" {
                        bail!("共同等待的依赖条件只能是 decided（决定），不能是 {parsed}");
                    }
                    parsed
                }
                (false, None) => "done",
                (false, Some(raw)) => {
                    let parsed = parse_when(raw)?;
                    if parsed == "decided" {
                        bail!("decided 条件只用于共同等待（例如 wait:D17），不能用于 {before}");
                    }
                    parsed
                }
            };
            let graph = index.graph(&deps, None);
            match check_new_dependency(&graph, &deps, &before, &after, when)? {
                NewDependency::Existing(dup) => (dup.clone(), true),
                NewDependency::Insert => {
                    let row = DependencyRow {
                        id: next_prefixed_id(deps.iter().map(|dep| &dep.id), 'L'),
                        before_ref: before,
                        after_ref: after,
                        kind: "requires".to_string(),
                        when_cond: when.to_string(),
                        created_by: Some(me.session_id.clone()),
                        created_at: now_ms,
                        removed_at: None,
                    };
                    tx.execute(
                        "INSERT INTO team_dependencies (team_id, id, before_ref, after_ref, kind, when_cond, created_by, created_at)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                        params![
                            team.id,
                            row.id,
                            row.before_ref,
                            row.after_ref,
                            row.kind,
                            row.when_cond,
                            row.created_by,
                            row.created_at as i64,
                        ],
                    )?;
                    (row, false)
                }
            }
        }
        "remove" => {
            let hint = str_field(req, "id").context("请指定依赖编号（--id）")?;
            let mut row = find_dependency(&deps, hint)
                .cloned()
                .with_context(|| format!("找不到依赖 {hint}"))?;
            if row.removed_at.is_some() {
                (row, true)
            } else {
                tx.execute(
                    "UPDATE team_dependencies SET removed_at = ?1, removed_by = ?2 WHERE team_id = ?3 AND id = ?4",
                    params![now_ms as i64, me.session_id, team.id, row.id],
                )?;
                row.removed_at = Some(now_ms);
                (row, false)
            }
        }
        other => bail!("未知的 depend 子命令：{other}"),
    };
    tx.commit()?;
    drop(conn);
    if !repeated {
        bump_revision();
    }
    Ok(json!({"ok": true, "dependency": dependency_json(&dep), "repeated": repeated}))
}

// ───────────────────────────── 命令（命令列端） ─────────────────────────────

fn step_line(step: &Value) -> String {
    let id = step["id"].as_str().unwrap_or("S?");
    let requirement = step["requirementId"].as_str().unwrap_or("R?");
    let stage = stage_label(step["stage"].as_str().unwrap_or("other"));
    let mut line = format!("步骤 {id}（{requirement} · {stage}）");
    if let Some(name) = step["name"].as_str() {
        line.push_str(&format!("：{name}"));
    }
    line
}

pub fn cli_step_add(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    requirement: &str,
    stage: &str,
    name: &str,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "step", "action": "add", "teamId": team_id,
               "requirement": requirement, "stage": stage, "name": name}),
        "记录步骤失败",
    )?;
    let line = step_line(&reply["step"]);
    if reply["repeated"] == true {
        println!("{line} 已存在，未重复记录");
    } else {
        println!("已记录{line}");
    }
    Ok(())
}

pub fn cli_step_skip(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    requirement: &str,
    stage: &str,
    name: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "step", "action": "skip", "teamId": team_id,
               "requirement": requirement, "stage": stage, "name": name}),
        "记录不适用失败",
    )?;
    let step = &reply["step"];
    let id = step["id"].as_str().unwrap_or("S?");
    let requirement = step["requirementId"].as_str().unwrap_or(requirement);
    let stage = stage_label(step["stage"].as_str().unwrap_or("other"));
    if reply["repeated"] == true {
        println!("{requirement} 的{stage}已标为不适用（{id}），未重复记录");
    } else {
        println!("已记录 {requirement} 的{stage}不适用（{id}）");
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_step_set(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    name: Option<&str>,
    stage: Option<&str>,
    state: Option<&str>,
    task: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "step", "action": "set", "teamId": team_id, "id": id,
               "name": name, "stage": stage, "state": state, "task": task}),
        "更新步骤失败",
    )?;
    let step = &reply["step"];
    let mut line = format!(
        "已更新{}，{}",
        step_line(step),
        step_state_label(step["state"].as_str().unwrap_or("planned"))
    );
    if let Some(code) = step["taskCode"].as_str() {
        line.push_str(&format!("，任务 {code}"));
    }
    println!("{line}");
    Ok(())
}

pub fn cli_depend_add(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    before: &str,
    after: &str,
    when: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "depend", "action": "add", "teamId": team_id,
               "before": before, "after": after, "when": when}),
        "记录依赖失败",
    )?;
    let dep = &reply["dependency"];
    let text = format!(
        "{} 等 {} {}",
        dep["after"].as_str().unwrap_or(after),
        dep["before"].as_str().unwrap_or(before),
        when_label(dep["when"].as_str().unwrap_or("done"))
    );
    let id = dep["id"].as_str().unwrap_or("L?");
    if reply["repeated"] == true {
        println!("依赖 {id} 已存在，未重复记录：{text}");
    } else {
        println!("已记录依赖 {id}：{text}");
    }
    Ok(())
}

pub fn cli_depend_remove(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "depend", "action": "remove", "teamId": team_id, "id": id}),
        "移除依赖失败",
    )?;
    let saved = reply["dependency"]["id"].as_str().unwrap_or(id);
    if reply["repeated"] == true {
        println!("依赖 {saved} 已移除");
    } else {
        println!("已移除依赖 {saved}");
    }
    Ok(())
}

#[cfg(test)]
mod tests;
