//! 衝突處理：HTTP 只接受使用者看過的版本；持久計畫交給同一套寫回與崩潰恢復。
use super::{
    branch::Guard,
    frame,
    history::{ObservedSource, Target},
    journal::{self, Artifacts, Blob, Item, Journal, Phase},
    receive::{self, Blobs},
    recover, retention,
    shadow::{self, FolderLockGuard, SharePaths, DEFAULT_LOCK_TIMEOUT},
    shares::{self, ShareRecord},
    snapshot,
    tree_io::{self as tree, Lookup, Root},
    writeback, Limits, PoolError,
};
use crate::AppState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(super) enum Action {
    Retry,
    ApplyB,
    KeepA,
    Restore,
}
impl Action {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Retry => "retry",
            Self::ApplyB => "apply_b",
            Self::KeepA => "keep_a",
            Self::Restore => "restore",
        }
    }
    fn snapshots(self) -> bool {
        matches!(self, Self::KeepA | Self::Restore)
    }
}

#[derive(Deserialize)]
pub(super) struct Input {
    pub action: Action,
    /// 看過的版本。只有「重试」接著做等待切換或沒做完的寫回時可以不給。
    #[serde(default)]
    pub seen: Option<String>,
    /// 逐個檔案選擇：「保留本机的版本」時，這些衝突的項目改為採用 B 的版本。
    #[serde(default)]
    pub theirs: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Step {
    Applying,
    Snapshot,
    Stopped,
}

#[derive(Serialize, Deserialize)]
struct Resolution {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,

    id: String,
    action: Action,
    head: String,
    items: Vec<Item>,
    skipped: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    theirs: Vec<String>,
    step: Step,
}
impl Resolution {
    /// 會取代 A 目前的檔案：被移走的版本要保存。
    fn replaces(&self) -> bool {
        self.action == Action::ApplyB || !self.theirs.is_empty()
    }
}

pub(super) fn conflict_changed() -> PoolError {
    PoolError::conflict("conflict_changed", "冲突内容已变化，请重新查看")
}
pub(super) fn not_found() -> PoolError {
    PoolError::new(
        axum::http::StatusCode::NOT_FOUND,
        "transaction_not_found",
        "找不到写回记录",
    )
}

pub(super) fn lock(
    state: &AppState,
    id: &str,
    tx: &str,
) -> Result<(ShareRecord, SharePaths, FolderLockGuard), PoolError> {
    if !frame::valid_id(id) || shares::load_share(&state.store, id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    if !frame::valid_id(tx) {
        return Err(not_found());
    }
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    if retention::checked_dir(&paths, &paths.state_dir)?.is_none() {
        return Err(PoolError::not_shared());
    }
    let guard = shadow::acquire_existing_folder_lock(id, &paths, DEFAULT_LOCK_TIMEOUT)?;
    let share = shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)?;
    Ok((share, paths, guard))
}

fn current_file(root: &Root<'_>, path: &str) -> Result<Option<Blob>, PoolError> {
    match root.lookup(path)? {
        Lookup::File(_) => {
            let parent = root.parent(path, None)?;
            #[cfg(unix)]
            let mut file =
                tree::open_regular(&parent, &parent.name).map_err(PoolError::internal)?;
            #[cfg(windows)]
            let mut file =
                tree::open_regular(&parent.dir, &parent.name).map_err(PoolError::internal)?;
            // 超大檔案原本不在快照內，不能用強制套用取代。
            if tree::meta_len(&tree::file_meta(&file).map_err(PoolError::internal)?)
                > Limits::from_env().max_file_bytes
            {
                return Err(root.changed(path));
            }
            let (oid, meta) = tree::digest(&mut file, None).map_err(PoolError::internal)?;
            Ok(Some(Blob {
                mode: root.file_mode(path, &meta),
                oid,
                bytes: tree::meta_len(&meta),
            }))
        }
        _ => Ok(None), // 結構性變更仍由共用 check_batch 整批核對。
    }
}

fn root<'a>(
    state: &AppState,
    share: &'a ShareRecord,
    paths: &SharePaths,
    local: &'a str,
) -> Result<Root<'a>, PoolError> {
    shares::check_share_boundary(&state.store, Path::new(&share.path))?;
    Root::open_with_modes(
        Path::new(&share.path),
        share.identity(),
        local,
        Some(&paths.modes_file),
    )
}

/// 上一次選擇、還沒做完的處理方式（中斷、停止或切換到別的分支）。
fn unfinished(artifacts: &Artifacts, j: &Journal) -> Result<Option<Resolution>, PoolError> {
    let file = plan_file(artifacts);
    // 已放棄的一律不續做；計畫檔可能還沒封存。
    if j.phase == Phase::Abandoned || !file.try_exists().map_err(PoolError::internal)? {
        return Ok(None);
    }
    Ok(Some(load_plan(&file, j)?).filter(|plan| plan.step != Step::Stopped))
}

pub(super) fn unfinished_action(
    artifacts: &Artifacts,
    j: &Journal,
) -> Result<Option<Action>, PoolError> {
    Ok(unfinished(artifacts, j)?.map(|plan| plan.action))
}

/// 這筆事務停在可以接著做的地方時，回接著做需不需要來源在它的分支上；一般衝突與已結束的事務是 `None`。已決定放棄、
/// 還沒收尾的只剩記帳。
pub(super) fn resumable(
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &Journal,
) -> Result<Option<bool>, PoolError> {
    if j.unblock.is_some() {
        return Ok(Some(false));
    }
    if let Some(plan) = unfinished(artifacts, j)? {
        return touches_source(paths, j, &plan).map(Some);
    }
    Ok((j.phase == Phase::RecoveryRequired && j.waiting()).then_some(true))
}

/// 只剩記帳（結果已寫入，或引用已前進）時不需要來源在那個分支上。
fn touches_source(paths: &SharePaths, j: &Journal, plan: &Resolution) -> Result<bool, PoolError> {
    Ok(!(j.finished() && j.resolution.is_some())
        && (plan.step == Step::Applying
            || plan.action.snapshots()
                && recover::read_head(paths, j.branch_name())?.as_deref() == Some(&plan.head)))
}

/// 只回項目狀態、大小與 mtime；內容雜湊參與 seen，但不需要把目前 A 的檔案內容交給頁面。
fn preview(
    root: &Root<'_>,
    j: &Journal,
    artifacts: &Artifacts,
    head: Option<&str>,
    // 沒有記錄分支的舊事務：使用者確認的是寫到目前這個分支，換了分支就要重新查看。
    adopting: Option<&str>,
) -> Result<(String, Vec<Value>), PoolError> {
    let mut hash = Sha256::new();
    if let Some(branch) = adopting {
        hash.update(serde_json::to_vec(branch).map_err(PoolError::internal)?);
    }
    hash.update(
        serde_json::to_vec(&(
            j.id.as_str(),
            j.phase,
            j.updated_at,
            j.identity,
            j.epoch,
            head,
            &j.completed,
            // 來源目前的分支已確認與這裡相同；切換過而檔案沒有變化的，切換回來仍是同一個版本。
            (j.branch_name(), j.versioned),
        ))
        .map_err(PoolError::internal)?,
    );
    let after = writeback::after_paths(root, &j.items);
    let conflicts: HashSet<_> = writeback::conflicts(root, &j.items).into_iter().collect();
    let completed = completed(j, artifacts)?;
    let mut entries = Vec::with_capacity(j.items.len());
    for item in &j.items {
        let observation = root.lookup(&item.path);
        let mut reason = None;
        let mut size = None;
        let mut mtime = None;
        match &observation {
            Ok(Lookup::File(st)) => {
                size = Some(tree::stat_size(st));
                mtime = Some(tree::stat_mtime_ms(st));
            }
            Ok(Lookup::Missing | Lookup::Directory | Lookup::FileParent(_)) => (),
            Err(error) => reason = Some(error.message.clone()),
        }
        let blob = current_file(root, &item.path);
        let shape = match &observation {
            Ok(Lookup::File(st)) => tree::stat_shape_json(st),
            Ok(Lookup::Directory) => {
                let parent = root.parent(&item.path, None)?;
                tree::dir_shape_json(&parent, &parent.name)?
            }
            Ok(Lookup::Missing) => json!(["missing"]),
            Ok(Lookup::FileParent(path)) => json!(["file_parent", path]),
            Err(error) => json!(["unavailable", error.code]),
        };
        // 不以 atime 當版本：讀出 seen 本身可能更新 atime。
        hash.update(
            serde_json::to_vec(&(&item.path, shape, blob.as_ref().ok()))
                .map_err(PoolError::internal)?,
        );
        let applied = completed.contains(item.path.as_str());
        let status = if applied && after.contains(&item.path) {
            "applied"
        } else if applied || conflicts.contains(&item.path) {
            "conflict"
        } else {
            "pending"
        };
        // 能不能單獨改為採用 B 的版本：已寫入的不能再覆蓋，連結、資料夾與過大的檔案也不能。
        let selectable = status == "conflict"
            && !applied
            && blob.is_ok()
            && matches!(&observation, Ok(Lookup::File(_) | Lookup::Missing));
        if status == "conflict" && reason.is_none() {
            reason = Some(root.changed(&item.path).message);
        }
        entries.push(
            json!({"path":item.path,"before":item.before,"after":item.after,"state":status,
            "reason":reason,"currentBytes":size,"currentModifiedAt":mtime,"selectable":selectable}),
        );
    }
    Ok((format!("{:x}", hash.finalize()), entries))
}

pub(super) fn inspect(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    j: &Journal,
    artifacts: &Artifacts,
) -> Result<(Option<String>, Vec<Value>), PoolError> {
    if j.phase != Phase::RecoveryRequired {
        return Ok((None, Vec::new()));
    }
    let local = super::local_name(state);
    let root = root(state, share, paths, &local)?;
    let source = recover::source_now(state, share, paths, j).0;
    let adopting = source.branch.as_deref().filter(|_| j.unconfirmed(&source));
    let (seen, items) = preview(
        &root,
        j,
        artifacts,
        recover::read_head(paths, j.branch_name())?.as_deref(),
        adopting,
    )?;
    Ok((Some(seen), items))
}

/// 看不到來源目前內容時的項目清單：只說哪些已寫入，不提目前的檔案。
pub(super) fn progress(j: &Journal, artifacts: &Artifacts) -> Result<Vec<Value>, PoolError> {
    let done = completed(j, artifacts)?;
    Ok(j.items
        .iter()
        .map(|item| {
            let state = if done.contains(&item.path) {
                "applied"
            } else {
                "pending"
            };
            json!({"path":item.path,"before":item.before,"after":item.after,"state":state})
        })
        .collect())
}

/// 寫回停下時留在共享資料夾裡的暫存檔，附原本的路徑。資料夾不在或看不到時是 `None`：不能說成沒有留下。
pub(super) fn leftovers(
    state: &AppState,
    share: &ShareRecord,
    artifacts: &Artifacts,
    j: &Journal,
) -> Option<Vec<writeback::Leftover>> {
    let local = super::local_name(state);
    let root = Root::open(Path::new(&share.path), j.identity, &local).ok()?;
    let mut found = writeback::leftovers(&root, &j.id, &j.items).ok()?;
    for file in [
        plan_file(artifacts),
        super::abandon::archived_plan(artifacts),
    ] {
        if file.try_exists().ok()? {
            let plan = load_plan(&file, j).ok()?;
            found.extend(writeback::leftovers(&root, &plan.id, &plan.items).ok()?);
        }
    }
    Some(found)
}

fn completed(j: &Journal, artifacts: &Artifacts) -> Result<HashSet<String>, PoolError> {
    let mut paths: HashSet<_> = j.completed.iter().cloned().collect();
    for idx in writeback::progress_indices(artifacts, j.items.len())? {
        paths.insert(j.items[idx].path.clone());
    }
    Ok(paths)
}

fn attempt(artifacts: &Artifacts, id: &str) -> Artifacts {
    Artifacts {
        root: artifacts.root.join("attempts").join(id),
    }
}
pub(super) fn plan_file(artifacts: &Artifacts) -> PathBuf {
    artifacts.root.join("resolution.json")
}

/// 原本的寫回先刪除、再發布；反向計畫倒轉此順序。共用引擎遇到檔案和目錄互換仍先清除阻礙。
fn reverse(items: &[Item]) -> impl Iterator<Item = &Item> {
    items
        .iter()
        .rev()
        .filter(|x| x.after.is_some())
        .chain(items.iter().rev().filter(|x| x.after.is_none()))
}

fn select(
    root: &Root<'_>,
    j: &Journal,
    artifacts: &Artifacts,
    action: Action,
    theirs: &[String],
) -> Result<(Vec<Item>, Vec<String>), PoolError> {
    let done = completed(j, artifacts)?;
    let after = writeback::after_paths(root, &j.items);
    if !theirs.is_empty() {
        let conflicts = writeback::conflicts(root, &j.items);
        if action != Action::KeepA
            || theirs
                .iter()
                .any(|path| done.contains(path) || !conflicts.contains(path))
        {
            return Err(PoolError::bad(
                "invalid_request",
                "只能为尚未写入的冲突文件逐个选择版本",
            ));
        }
    }
    let mut skipped = Vec::new();
    let mut items = Vec::new();
    if action == Action::Restore {
        for item in reverse(&j.items).filter(|i| done.contains(&i.path)) {
            if after.contains(&item.path) {
                items.push(Item {
                    native_name: item.native_name.clone(),
                    path: item.path.clone(),
                    before: item.after.clone(),
                    after: item.before.clone(),
                });
            } else {
                skipped.push(item.path.clone());
            }
        }
    } else {
        for item in &j.items {
            if done.contains(&item.path) {
                if !after.contains(&item.path) {
                    skipped.push(item.path.clone());
                }
                continue;
            }
            let mut item = item.clone();
            if action == Action::ApplyB || theirs.contains(&item.path) {
                item.before = current_file(root, &item.path)?;
                if item.before == item.after {
                    if item.before.is_none() && !after.contains(&item.path) {
                        return Err(root.changed(&item.path));
                    }
                    continue;
                }
            }
            items.push(item);
        }
        if !skipped.is_empty() && matches!(action, Action::Retry | Action::ApplyB) {
            // 已經寫入的項目後來又變了（例如強制切換分支時丟掉了改動）：這兩種方式都不能覆蓋它。
            return Err(PoolError::conflict(
                "file_changed",
                format!(
                    "「{}」上的文件在写回后又被更改：{}，无法重试或采用对方的版本。请选择“保留本机的版本”或“撤销这次推送”",
                    root.local, skipped[0]
                ),
            ));
        }
    }
    if matches!(action, Action::KeepA | Action::Restore) {
        // 篩掉衝突後重新檢查剩餘的結構相依項；不能因同一個檔/目錄轉換有一項衝突而動另一項。
        loop {
            let mut reject = writeback::conflicts(root, &items);
            reject.extend(
                items
                    .iter()
                    .filter(|item| skipped.iter().any(|path| related(&item.path, path)))
                    .map(|i| i.path.clone()),
            );
            if reject.is_empty() {
                break;
            }
            let rejected: HashSet<_> = reject.iter().collect();
            items.retain(|item| !rejected.contains(&item.path));
            skipped.extend(reject);
        }
        // 檔案與資料夾互換的幾項只能一起處理，不能只採用其中一項。
        if let Some(path) = theirs.iter().find(|path| skipped.contains(path)) {
            return Err(PoolError::conflict(
                "file_changed",
                format!("“{path}”与另一个保留本机版本的项目位置冲突，请为它们选择同一方的版本"),
            ));
        }
    }
    skipped.sort();
    skipped.dedup();
    writeback::check_batch(root, &items)?;
    Ok((items, skipped))
}

fn related(a: &str, b: &str) -> bool {
    let (a, b) = (receive::folded_path(a), receive::folded_path(b));
    a == b
        || a.strip_prefix(&b)
            .is_some_and(|suffix| suffix.starts_with('/'))
        || b.strip_prefix(&a)
            .is_some_and(|suffix| suffix.starts_with('/'))
}

pub(super) fn resolve(
    state: &AppState,
    id: &str,
    tx: &str,
    input: Input,
) -> Result<Value, PoolError> {
    resolve_with_hook(state, id, tx, input, |_, _| Ok(()))
}

pub(super) fn resolve_with_hook(
    state: &AppState,
    id: &str,
    tx: &str,
    input: Input,
    hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
) -> Result<Value, PoolError> {
    let (share, paths, _folder) = lock(state, id, tx)?;
    let _receive = receive::receive_lock(&paths, Duration::ZERO)?;
    let artifacts = Artifacts::new(&paths, tx);
    if retention::checked_dir(&paths, &artifacts.root)?.is_none() {
        return Err(not_found());
    }
    let mut j = Journal::validated(&artifacts, id, tx)?;
    let blocked = share.state == "blocked" || recover::has_block_marker(&paths);
    let plan = unfinished(&artifacts, &j)?;
    if blocked && input.action == Action::Retry && resumable(&paths, &artifacts, &j)?.is_some() {
        return match recover::carry_on(state, &share, &paths, &artifacts, tx) {
            Ok(Some(j)) if j.finished() => Ok(outcome(&j)),
            Ok(Some(j)) if j.waiting() => Err(recover::waiting(state, &j)),
            // 已轉成一般衝突：是哪個檔案變化寫在詳情裡，請使用者重新查看。
            Ok(_) => Err(conflict_changed()),
            Err(error) if error.code == "file_changed" => Err(conflict_changed()),
            Err(error) => Err(error),
        };
    }
    if !blocked
        || j.phase != Phase::RecoveryRequired
        || share.epoch != j.epoch
        || share.identity() != j.identity
    {
        return Err(conflict_changed());
    }
    if plan.is_some() {
        // 不能換成另一種方式：上一次的已經移動或寫入了一部分。
        return Err(PoolError::conflict(
            "resolution_unfinished",
            "上次选择的处理方式尚未完成，请选择“重试”继续",
        ));
    }
    let local = super::local_name(state);
    let root = root(state, &share, &paths, &local)?;
    // 預覽、清理與寫入都在同一把鎖內；來源不在這個事務的分支上時一項都不寫。
    let bound = j.adopted.is_some();
    let guard = match recover::claim(state, &share, &paths, &artifacts, &mut j, true) {
        Ok(guard) => guard,
        // 倉庫換了：記下新的倉庫，請使用者重新查看之後再決定。
        Err(error) if error.code == recover::REPLACED => {
            j.reason = None;
            j.transition(&artifacts, Phase::RecoveryRequired, Some(error.message))?;
            j.project(state, None, false)?;
            return Err(conflict_changed());
        }
        Err(error) => return Err(error),
    };
    let head = recover::read_head(&paths, j.branch_name())?;
    let adopting = j.adopted.as_deref().filter(|_| !bound);
    let (seen, _) = preview(&root, &j, &artifacts, head.as_deref(), adopting)?;
    if input.seen.as_ref() != Some(&seen) || head.as_ref() != Some(&j.new) {
        return Err(conflict_changed());
    }
    if adopting.is_some() {
        // 動到來源之前先記下確認的分支與倉庫：之後中斷，只在同一個分支上接著做。
        j.save(&artifacts)?;
        receive::at("adopted");
    }
    let file = plan_file(&artifacts);
    if file.try_exists().map_err(PoolError::internal)? {
        let previous = load_plan(&file, &j)?;
        writeback::clear_plan(
            &guard,
            &root,
            &attempt(&artifacts, &previous.id),
            &previous.id,
            &previous.items,
        )?;
    }
    // 先整批核對這次的計畫，再處理上一輪留下的精確 .new/.old；清理後再次核對。
    let (_, skipped) = select(&root, &j, &artifacts, input.action, &input.theirs)?;
    writeback::clear_plan_for_resolution(&guard, &root, &artifacts, &j.id, &j.items, &skipped)?;
    let (items, skipped) = select(&root, &j, &artifacts, input.action, &input.theirs)?;
    begin(
        state,
        &share,
        &paths,
        &artifacts,
        &mut j,
        &root,
        guard,
        input.action,
        items,
        skipped,
        input.theirs,
        hook,
    )?;
    Ok(outcome(&j))
}

/// 備份來源目前的版本、存下計畫，再執行到底。
#[allow(clippy::too_many_arguments)]
fn begin(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
    root: &Root<'_>,
    guard: Guard,
    action: Action,
    mut items: Vec<Item>,
    skipped: Vec<String>,
    theirs: Vec<String>,
    hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    let file = plan_file(artifacts);
    writeback::remember_spellings(root, &mut items)?;
    let plan = Resolution {
        branch: j.branch.clone(),
        versioned: j.versioned,
        id: uuid::Uuid::new_v4().to_string(),
        action,
        head: j.new.clone(),
        items,
        skipped,
        theirs,
        step: Step::Applying,
    };
    let work = attempt(artifacts, &plan.id);
    shadow::ensure_dir_0700(&artifacts.root.join("attempts"))?;
    shadow::ensure_dir_0700(&work.root)?;
    writeback::preflight_space(root, &work, &plan.items)?;
    if action == Action::Restore {
        for item in &plan.items {
            if let Some(blob) = &item.after {
                writeback::copy_backup(artifacts, item, blob, &mut std::io::sink())?;
            }
        }
    }
    writeback::back_up(root, &work, &plan.items)?;
    // 備份已刷盤；也讓 attempts 的目錄項目先持久化，再提交指向它的計畫。
    shadow::fsync_dir(work.root.parent().unwrap()).map_err(PoolError::internal)?;
    journal::save_json(&file, &plan)?;
    execute(
        state,
        share,
        paths,
        artifacts,
        j,
        plan,
        false,
        Some(guard),
        hook,
    )
}

/// 寫回停在等待切換、還沒選過處理方式：來源回到原來的分支後，照中斷的寫回續做。已是後像的不再寫；有任何一項
/// 既不是前像也不是後像就一項都不寫，轉成一般衝突由使用者選擇。
pub(super) fn finish_writeback(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
) -> Result<(), PoolError> {
    let result = (|| {
        let guard = recover::claim(state, share, paths, artifacts, j, false)?;
        receive::at("claimed");
        if recover::read_head(paths, j.branch_name())?.as_ref() != Some(&j.new)
            || share.epoch != j.epoch
            || share.identity() != j.identity
        {
            return Err(PoolError::internal("共享分支或目录已变化"));
        }
        let local = super::local_name(state);
        let root = root(state, share, paths, &local)?;
        writeback::check_interrupted(&root, artifacts, &j.id, &j.items, None)?;
        writeback::clear_interrupted(&guard, &root, artifacts, j)?;
        let written = writeback::after_paths(&root, &j.items);
        let items: Vec<_> = j
            .items
            .iter()
            .filter(|item| !written.contains(&item.path))
            .cloned()
            .collect();
        writeback::check_batch(&root, &items)?;
        begin(
            state,
            share,
            paths,
            artifacts,
            j,
            &root,
            guard,
            Action::Retry,
            items,
            Vec::new(),
            Vec::new(),
            checkpoint,
        )
    })();
    let Err(error) = result else { return Ok(()) };
    if recover::off_branch(&error) {
        return park(state, artifacts, j, &error);
    }
    if recover::resumable(&error) || j.finished() {
        return Err(error);
    }
    j.reason = None;
    j.transition(artifacts, Phase::RecoveryRequired, Some(error.message))?;
    j.project(state, None, false)
}

fn checkpoint(_point: writeback::Point, _: usize) -> Result<(), PoolError> {
    #[cfg(test)]
    receive::at(&format!("{_point:?}"));
    Ok(())
}

fn outcome(j: &Journal) -> Value {
    json!({"id":j.id,"state":j.phase.name(),"resolution":j.resolution,"head":j.resolved_head,"skipped":j.skipped,"theirs":j.theirs})
}

fn load_plan(file: &Path, j: &Journal) -> Result<Resolution, PoolError> {
    let plan: Resolution = journal::read_json(file)?;
    let valid_blob = |b: &Blob| [0o100644, 0o100755].contains(&b.mode) && tree::valid_oid(&b.oid);
    if !frame::valid_id(&plan.id)
        || plan.head != j.new
        || plan
            .branch
            .as_ref()
            .is_some_and(|branch| branch != j.branch_name())
        || plan.items.iter().any(|i| {
            !tree::valid_path(&i.path)
                || !i.valid_spelling()
                || !j.items.iter().any(|old| old.path == i.path)
                || i.before.as_ref().is_some_and(|b| !valid_blob(b))
                || i.after.as_ref().is_some_and(|b| !valid_blob(b))
        })
    {
        return Err(PoolError::internal("冲突处理记录格式有误"));
    }
    Ok(plan)
}

pub(super) fn resume(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
) -> Result<bool, PoolError> {
    let Some(mut plan) = unfinished(artifacts, j)? else {
        return Ok(false);
    };
    let guard = if touches_source(paths, j, &plan)? {
        match recover::claim(state, share, paths, artifacts, j, false) {
            Ok(guard) => Some(guard),
            // 計畫與已移開的版本都留著，一項都不寫。
            Err(error) if recover::off_branch(&error) => {
                park(state, artifacts, j, &error)?;
                return Ok(true);
            }
            // 別人的 Git 正在操作：由啟動的等待重試接手，計畫不變。
            Err(error) if error.code == frame::codes::BUSY => return Err(error),
            // 倉庫換了，或舊計畫沒有記錄分支：原來的計畫不能套到現在的倉庫。走到這裡時引用確定還沒前進，可以改記為
            // 停下，由使用者重新選擇。
            Err(error) if [recover::REPLACED, recover::LEGACY_SOURCE].contains(&error.code) => {
                plan.step = Step::Applying;
                stop(state, artifacts, j, plan, error)?;
                return Ok(true);
            }
            Err(error) => return Err(stop(state, artifacts, j, plan, error)?),
        }
    } else {
        None
    };
    match execute(
        state, share, paths, artifacts, j, plan, true, guard, checkpoint,
    ) {
        // 續做途中又切走：已記成等待。
        Err(error) if !recover::off_branch(&error) => Err(error),
        _ => Ok(true),
    }
}

/// 來源不在事務的分支上：計畫原封不動，只記下在等什麼。切換回去之後接著做同一份計畫。
fn park(
    state: &AppState,
    artifacts: &Artifacts,
    j: &mut Journal,
    error: &PoolError,
) -> Result<(), PoolError> {
    if !j.waiting() {
        let (reason, message) = recover::stopped(state, j, error);
        j.reason = reason;
        j.transition(artifacts, Phase::RecoveryRequired, Some(message))?;
    }
    j.project(state, None, false)
}

/// 記下停在哪裡，讓使用者重新選擇；回傳要交給呼叫者的錯誤。
fn stop(
    state: &AppState,
    artifacts: &Artifacts,
    j: &mut Journal,
    mut plan: Resolution,
    error: PoolError,
) -> Result<PoolError, PoolError> {
    if error.code == super::flows::HALTED {
        return Ok(error);
    } // 執行內核要結束了，計畫留給下次啟動接著做。
    if j.finished() {
        return Ok(error);
    } // 終態已寫入但投影失敗，保留計畫給下次重啟。
    if recover::off_branch(&error) {
        park(state, artifacts, j, &error)?;
        return Ok(recover::waiting(state, j));
    }
    if plan.step == Step::Snapshot {
        // 引用可能已更新，不能改回未完成；原因已不是等待切換時，不再顯示請使用者切換。
        if j.waiting() {
            j.reason = None;
            j.transition(
                artifacts,
                Phase::RecoveryRequired,
                Some(error.message.clone()),
            )?;
            j.project(state, None, false)?;
        }
        return Ok(error);
    }
    if plan.action != Action::Restore {
        j.completed.extend(
            writeback::progress_indices(&attempt(artifacts, &plan.id), plan.items.len())?
                .into_iter()
                .map(|i| plan.items[i].path.clone()),
        );
        j.completed.sort();
        j.completed.dedup();
    }
    let (reason, message) = recover::stopped(state, j, &error);
    j.reason = reason;
    j.transition(artifacts, Phase::RecoveryRequired, Some(message))?;
    j.project(state, None, false)?;
    plan.step = Step::Stopped;
    journal::save_json(&plan_file(artifacts), &plan)?;
    Ok(error)
}

#[allow(clippy::too_many_arguments)]
fn execute(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
    mut plan: Resolution,
    resume: bool,
    mut guard: Option<Guard>,
    hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    let work = attempt(artifacts, &plan.id);
    let file = plan_file(artifacts);
    let local = super::local_name(state);
    let result = (|| {
        if share.epoch != j.epoch || share.identity() != j.identity {
            return Err(conflict_changed());
        }
        if j.finished() && j.resolution.is_some() {
            return finish(state, paths, artifacts, j);
        }
        let unproven = || PoolError::internal("缺少来源分支的确认");
        if plan.step == Step::Applying {
            let guard = guard.as_ref().ok_or_else(unproven)?;
            let root = root(state, share, paths, &local)?;
            if recover::read_head(paths, j.branch_name())?.as_deref() != Some(&plan.head) {
                return Err(conflict_changed());
            }
            let replaced = artifacts.root.join("replaced").join(&plan.id);
            let kept = plan.replaces().then_some(replaced.as_path());
            if resume {
                writeback::check_interrupted(&root, &work, &plan.id, &plan.items, kept)?;
                writeback::clear_plan(guard, &root, &work, &plan.id, &plan.items)?;
            }
            let mut blobs = Blobs::open(paths)?;
            writeback::apply_using(
                guard,
                &root,
                &work,
                &plan.id,
                &plan.items,
                resume,
                kept,
                |item, blob, dst| {
                    if plan.action == Action::Restore {
                        writeback::copy_backup(artifacts, item, blob, dst)
                    } else {
                        blobs.copy(&blob.oid, dst)
                    }
                },
                hook,
            )?;
            guard.verify()?;
            plan.step = Step::Snapshot;
            journal::save_json(&file, &plan)?;
        }
        let head = if plan.action.snapshots() {
            let head = recover::read_head(paths, j.branch_name())?.ok_or_else(conflict_changed)?;
            if head == plan.head {
                let guard = guard.as_ref().ok_or_else(unproven)?;
                guard.verify()?;
                // 憑證已確認來源在事務的分支上。沒有記錄分支的舊事務，提交在影子倉庫的 `main`。
                let source = guard
                    .observation()
                    .map(|seen| ObservedSource::from_observation(seen, Some(paths)))
                    .transpose()?;
                let target = match &source {
                    Some(source) if j.branch.is_some() => {
                        source.target(&share.id, share.epoch).ok_or_else(unproven)?
                    }
                    _ => Target::main(&share.id, share.epoch),
                };
                snapshot::resolution_snapshot(
                    target,
                    Path::new(&share.path),
                    share.identity(),
                    &share.excludes,
                    share.use_gitignore,
                    paths,
                    &shares::snapshot_author(state),
                    &local,
                    Limits::from_env(),
                    &|| guard.verify_branch(),
                )?
                .head
                .ok_or_else(conflict_changed)?
            } else {
                let intent: snapshot::SnapshotIntent = journal::read_json(&paths.snapshot_intent)?;
                if intent.old.as_deref() != Some(&plan.head) || intent.new != head {
                    return Err(conflict_changed());
                }
                head
            }
        } else {
            if recover::read_head(paths, j.branch_name())?.as_deref() != Some(&plan.head) {
                return Err(conflict_changed());
            }
            plan.head.clone()
        };
        verify_ancestor(paths, &plan.head, &head)?;
        j.resolution = Some(plan.action);
        j.resolved_head = Some(head);
        j.skipped = plan.skipped.clone();
        j.theirs = plan.theirs.clone();
        j.reason = None;
        // 先放開來源的鎖再記帳與通知；放不開的由下一次接收或啟動清理。
        if let Some(guard) = guard.take() {
            if guard.release().is_err() {
                crate::log_warn!("无法清除来源仓库的锁，稍后重试：共享 {}", share.id);
            }
        }
        j.transition(
            artifacts,
            if plan.action.snapshots() {
                Phase::Resolved
            } else {
                Phase::Synced
            },
            None,
        )?;
        finish(state, paths, artifacts, j)
    })();
    result.or_else(|error| Err(stop(state, artifacts, j, plan, error)?))
}

fn verify_ancestor(paths: &SharePaths, old: &str, new: &str) -> Result<(), PoolError> {
    if old == new || super::transactions::ancestor(paths, old, new) {
        Ok(())
    } else {
        Err(conflict_changed())
    }
}

fn finish(
    state: &AppState,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &Journal,
) -> Result<(), PoolError> {
    let head = j.resolved_head.as_deref().ok_or_else(conflict_changed)?;
    // 只解除自己這筆事務的封鎖；之後又有別的事務停下時，封鎖是它的，引用也已經前進。
    if recover::other_unresolved(state, j)? {
        j.project(state, None, false)?;
    } else {
        if recover::read_head(paths, j.branch_name())?.as_deref() != Some(head) {
            return Err(conflict_changed());
        }
        verify_ancestor(paths, &j.new, head)?;
        let prior = recover::restored_state_after_block(paths, "");
        j.project_state(state, Some(head), true, Some(prior))?;
        recover::snapshot_committed(paths)?;
        recover::lift_and_announce(state, paths)?;
    }
    fs::remove_file(plan_file(artifacts)).map_err(PoolError::internal)?;
    shadow::fsync_dir(&artifacts.root).map_err(PoolError::internal)
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::writeback::{tests::Test, Point};
    use super::*;
    use std::{
        os::unix::{fs::PermissionsExt, process::ExitStatusExt},
        process::{Command, Stdio},
    };

    fn pending(partial: bool) -> Test {
        let t = Test::new();
        if partial {
            t.settle(|p, i| {
                if p == Point::AfterItem && i == 1 {
                    return Err(PoolError::internal("模拟写回中止"));
                }
                Ok(())
            });
        } else {
            fs::write(t.source().join("nested/b.txt"), "local b").unwrap();
            t.settle(|_, _| Ok(()));
        }
        t
    }

    fn input(
        state: &AppState,
        share: &ShareRecord,
        paths: &SharePaths,
        tx: &str,
        action: Action,
    ) -> Input {
        let artifacts = Artifacts::new(paths, tx);
        let j = Journal::validated(&artifacts, &share.id, tx).unwrap();
        let (seen, _) = inspect(state, share, paths, &j, &artifacts).unwrap();
        Input {
            action,
            seen,
            theirs: Vec::new(),
        }
    }

    #[test]
    fn restore_only_reverts_previously_applied_matching_postimages() {
        let t = pending(true);
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"new a");
        fs::set_permissions(
            t.source().join("nested/b.txt"),
            fs::Permissions::from_mode(0o755),
        )
        .unwrap();
        let r = resolve(
            &t.state,
            &t.share.id,
            &t.j.id,
            input(&t.state, &t.share, &t.paths, &t.j.id, Action::Restore),
        )
        .unwrap();
        assert_eq!(r["state"], "resolved");
        assert_eq!(r["skipped"], json!(["nested/b.txt"]));
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"old a");
        assert_eq!(fs::read(t.source().join("nested/b.txt")).unwrap(), b"new b");
        assert_ne!(
            fs::metadata(t.source().join("nested/b.txt"))
                .unwrap()
                .permissions()
                .mode()
                & 0o100,
            0
        );
        assert!(!t.source().join("z.txt").exists());
        assert!(super::super::transactions::ancestor(
            &t.paths,
            &t.j.new,
            r["head"].as_str().unwrap()
        ));
    }

    #[test]
    fn resolution_crash_worker() {
        let Some(root) = std::env::var_os("TAP_CODE_TEST_RESOLVE_ROOT") else {
            return;
        };
        let root = PathBuf::from(root);
        let state = AppState::for_test(&root);
        let share = shares::load_all_shares(&state.store)
            .unwrap()
            .pop()
            .unwrap();
        let tx = fs::read_to_string(root.join("test-tx")).unwrap();
        let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &share.id);
        let (action, point, theirs): (Action, String, Vec<String>) =
            serde_json::from_slice(&fs::read(root.join("test-action")).unwrap()).unwrap();
        resolve_with_hook(
            &state,
            &share.id,
            &tx,
            Input {
                theirs,
                ..input(&state, &share, &paths, &tx, action)
            },
            |p, _| {
                if format!("{p:?}") == point {
                    // SAFETY：此子程序專為故障注入而啟動，只對自己送 SIGKILL。
                    unsafe {
                        libc::raise(libc::SIGKILL);
                    }
                    unreachable!();
                }
                Ok(())
            },
        )
        .unwrap();
        panic!("测试工作必须在指定位置中断");
    }

    #[test]
    fn each_resolution_resumes_a_durable_plan_after_sigkill() {
        for (action, point, theirs) in [
            (Action::Retry, "OldMoved", None),
            (Action::ApplyB, "AfterItem", None),
            (Action::KeepA, "OldMoved", None),
            (Action::Restore, "OldMoved", None),
            // 逐檔選擇：A 的版本剛移開、已保存到恢復區之後中斷。
            (Action::KeepA, "OldMoved", Some("nested/b.txt")),
            (Action::KeepA, "AfterItem", Some("nested/b.txt")),
        ] {
            let t = pending(action == Action::Restore);
            if action == Action::Retry {
                fs::write(t.source().join("nested/b.txt"), "old b").unwrap();
            }
            fs::write(t.dir.path().join("test-tx"), &t.j.id).unwrap();
            fs::write(
                t.dir.path().join("test-action"),
                serde_json::to_vec(&(action, point, Vec::from_iter(theirs))).unwrap(),
            )
            .unwrap();
            let status = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "pool::resolve::tests::resolution_crash_worker"])
                .env("TAP_CODE_TEST_RESOLVE_ROOT", t.dir.path())
                .stdout(Stdio::null())
                .status()
                .unwrap();
            assert_eq!(status.signal(), Some(libc::SIGKILL), "{action:?}");
            let j = t.settle(|_, _| Ok(()));
            assert_eq!(
                j.phase,
                if action.snapshots() {
                    Phase::Resolved
                } else {
                    Phase::Synced
                }
            );
            assert_eq!(j.resolution, Some(action));
            assert!(!plan_file(&t.artifacts).exists());
            assert_eq!(
                shares::load_share(&t.state.store, &t.share.id)
                    .unwrap()
                    .unwrap()
                    .state,
                "active"
            );
            assert!(super::super::transactions::ancestor(
                &t.paths,
                &t.j.new,
                j.resolved_head.as_deref().unwrap()
            ));
            assert!(t.artifacts.backup("a.txt").is_file());
            if let Some(path) = theirs {
                assert_eq!(fs::read(t.source().join(path)).unwrap(), b"new b");
                assert_eq!((j.theirs, j.skipped), (vec![path.to_string()], Vec::new()));
                let kept = fs::read_dir(t.artifacts.root.join("replaced"))
                    .unwrap()
                    .map(|dir| fs::read(dir.unwrap().path().join(path)).unwrap());
                assert!(kept.into_iter().any(|bytes| bytes == b"local b"));
            }
        }
    }
}
