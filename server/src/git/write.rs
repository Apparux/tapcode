//! git 的寫入操作：提交、放弃、解決衝突、切換與新建分支、合併、變基、刪除分支、獲取、拉取、推送、
//! 中止／繼續、贮藏、拣选、还原、重置、標籤、簽出提交。
//!
//! 每一個都先拿倉庫的鎖排隊；參數先驗證：分支名稱交給 check-ref-format，hash 只收十六進位，
//! 遠端只收 `git remote` 列出的，分支只收分支清單裡有的，路徑放在 `--` 後面而且必須在改動清單裡
//! （照字面比對，檔名裡的 `*` 不會被當成萬用字元）。

use super::cmd::{self, GitError, Kind, Opts, Repo};
use super::log::{self, Commit};
use super::refs::{self, Branches, LocalBranch};
use super::Status;
use serde::{Deserialize, Serialize};

/// 成功的結果：給人看的一句話，加上某些操作的補充。
#[derive(Serialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct Done {
    pub message: String,
    /// 拉取時本地與上游各有新的提交：要你選合併或變基。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub choice: Option<PullChoice>,
    /// 做完了但有後續要處理（提交成功、推送失敗；切換成功、恢復贮藏時有衝突）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<GitError>,
}

impl Done {
    fn says(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            ..Self::default()
        }
    }
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PullChoice {
    pub upstream: String,
    pub ahead: u32,
    pub behind: u32,
}

async fn read_status(repo: &Repo) -> Result<Status, GitError> {
    super::status(&repo.dir)
        .await
        .map_err(|error| GitError::new(Kind::Other, format!("读不到 git 状态：{error}")))
}

async fn branches(repo: &Repo) -> Result<Branches, GitError> {
    refs::list(repo).await
}

fn short(hash: &str) -> &str {
    &hash[..hash.len().min(7)]
}

/// 一個 `args` 陣列：固定的部分加上一串路徑。
fn with_paths(head: &[&str], paths: &[String]) -> Vec<String> {
    head.iter()
        .map(|arg| arg.to_string())
        .chain(paths.iter().cloned())
        .collect()
}

// ---------- 提交 ----------

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct CommitRequest {
    pub message: String,
    #[serde(default)]
    pub paths: Vec<String>,
    /// 修改上一次提交（--amend）：勾選的檔案併進上一次提交，說明換成這次的。
    #[serde(default)]
    pub amend: bool,
    /// 提交後接著推送。
    #[serde(default)]
    pub push: bool,
}

/// 只提交勾選的檔案要做的事：先 `git add` 的新檔，與交給 `git commit --only` 的路徑。
#[derive(Debug, Default, PartialEq)]
pub struct CommitPlan {
    pub add: Vec<String>,
    pub paths: Vec<String>,
}

/// 勾選的路徑必須在伺服器自己讀到的改動清單裡；改名的檔案連原路徑一起提交（不然原路徑的刪除
/// 不會進這次提交）。還有衝突的檔案不能提交。
pub fn commit_plan(status: &Status, selected: &[String]) -> Result<CommitPlan, GitError> {
    let mut plan = CommitPlan::default();
    let push = |paths: &mut Vec<String>, path: &String| {
        if !paths.contains(path) {
            paths.push(path.clone());
        }
    };
    for path in selected {
        let Some(file) = status.files.iter().find(|file| &file.path == path) else {
            return Err(GitError::invalid(format!(
                "「{path}」没有改动，可能已经提交了"
            )));
        };
        match file.kind {
            "conflicted" => {
                return Err(GitError::invalid(format!(
                    "「{path}」还有冲突，先解决再提交"
                )));
            }
            "untracked" => push(&mut plan.add, path),
            _ => {}
        }
        push(&mut plan.paths, path);
        if let Some(from) = &file.from {
            push(&mut plan.paths, from);
        }
    }
    Ok(plan)
}

/// 只提交勾選的檔案：未追蹤的先 `git add --`，再 `git commit --only -- <paths>`。`--only` 只拿
/// 這些路徑在工作目錄裡的內容，沒勾的檔案已經暫存的部分原封不動留在暫存區。
pub async fn commit(repo: &Repo, request: &CommitRequest) -> Result<Done, GitError> {
    let message = request.message.trim();
    if message.is_empty() {
        return Err(GitError::invalid("请填写提交说明"));
    }
    if request.paths.is_empty() && !request.amend {
        return Err(GitError::invalid("请至少勾选一个文件"));
    }
    let _guard = repo.exclusive().await;
    let status = read_status(repo).await?;
    if status.operation.is_some() {
        return Err(GitError::invalid(
            "正在合并或变基：请用上方的「继续」完成，或中止",
        ));
    }
    let plan = commit_plan(&status, &request.paths)?;
    if !plan.add.is_empty() {
        cmd::run(
            &repo.dir,
            with_paths(&["add", "--"], &plan.add),
            Opts::local().paths(),
        )
        .await?;
    }
    let mut args = vec!["commit", "--only", "-m", message];
    if request.amend {
        args.push("--amend");
    }
    args.push("--");
    if let Err(error) = cmd::run(
        &repo.dir,
        with_paths(&args, &plan.paths),
        Opts::slow().paths(),
    )
    .await
    {
        // 沒提交成（例如 hook 擋下）：剛加入的新檔退回未追蹤，暫存區和原來一樣。
        if !plan.add.is_empty() {
            let _ = cmd::run(
                &repo.dir,
                with_paths(&["rm", "--cached", "-q", "--"], &plan.add),
                Opts::local().paths(),
            )
            .await;
        }
        return Err(error);
    }
    let head = cmd::text(&repo.dir, ["rev-parse", "--short", "HEAD"], Opts::read())
        .await
        .unwrap_or_default();
    Ok(Done::says(if request.amend {
        format!("已修改上一次提交（{head}）")
    } else {
        format!("已提交 {} 个文件（{head}）", request.paths.len())
    }))
}

/// 提交，要的話接著推送。推送失敗時提交仍然算成功，推送的錯誤放在 warning。
pub async fn commit_and_push(repo: &Repo, request: &CommitRequest) -> Result<Done, GitError> {
    let mut done = commit(repo, request).await?;
    if request.push {
        match push(repo, &PushRequest::default()).await {
            Ok(pushed) => done.message = format!("{}，{}", done.message, pushed.message),
            Err(error) => done.warning = Some(error),
        }
    }
    Ok(done)
}

// ---------- 放弃、解決衝突 ----------

/// 放弃改動要做的事：追蹤中的檔案恢復成 HEAD（包括暫存區；新增的檔案會被移除，改名的連原路徑
/// 一起恢復），未追蹤的檔案刪除。
#[derive(Debug, Default, PartialEq)]
pub struct DiscardPlan {
    pub restore: Vec<String>,
    pub clean: Vec<String>,
}

pub fn discard_plan(status: &Status, selected: &[String]) -> Result<DiscardPlan, GitError> {
    let mut plan = DiscardPlan::default();
    for path in selected {
        let Some(file) = status.files.iter().find(|file| &file.path == path) else {
            return Err(GitError::invalid(format!("「{path}」没有改动")));
        };
        match file.kind {
            "conflicted" => {
                return Err(GitError::invalid(format!(
                    "「{path}」有冲突：请用「采用…」或「标记为已解决」"
                )))
            }
            "untracked" => plan.clean.push(path.clone()),
            _ => {
                plan.restore.push(path.clone());
                if let Some(from) = &file.from {
                    plan.restore.push(from.clone());
                }
            }
        }
    }
    Ok(plan)
}

pub async fn discard(repo: &Repo, paths: &[String]) -> Result<Done, GitError> {
    if paths.is_empty() {
        return Err(GitError::invalid("没有选择文件"));
    }
    let _guard = repo.exclusive().await;
    let plan = discard_plan(&read_status(repo).await?, paths)?;
    if !plan.restore.is_empty() {
        cmd::run(
            &repo.dir,
            with_paths(
                &["restore", "--source=HEAD", "--staged", "--worktree", "--"],
                &plan.restore,
            ),
            Opts::local().paths(),
        )
        .await?;
    }
    if !plan.clean.is_empty() {
        cmd::run(
            &repo.dir,
            with_paths(&["clean", "-f", "-q", "--"], &plan.clean),
            Opts::local().paths(),
        )
        .await?;
    }
    Ok(Done::says(match (paths.len(), plan.clean.len()) {
        (1, 1) => format!("已删除 {}", paths[0]),
        (1, _) => format!("已放弃 {} 的改动", paths[0]),
        (count, _) => format!("已放弃 {count} 个文件的改动"),
    }))
}

/// 「改动」裡撤銷一個檔案的其中一段：照畫面上看到的那一段（開頭行號與每一行），在目前對 HEAD 的
/// diff 裡找一模一樣的一段，只把這一段反向套用到工作目錄。找不到（檔案又改了、畫面上的 diff 被截斷）
/// 就不動，請你重新讀取再試。只限修改過的檔案；新檔、刪除與改名用整個檔案的「放弃更改」。
#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct HunkRequest {
    pub path: String,
    pub old_start: u32,
    pub old_lines: u32,
    pub new_start: u32,
    pub new_lines: u32,
    /// 這一段的每一行，含開頭的 +、-、空白記號（跟前端 parseUnifiedDiff 解析出來的一樣）。
    pub lines: Vec<String>,
}

/// `@@ -a,b +c,d @@`：省略的行數是 1。
fn hunk_numbers(line: &str) -> Option<(u32, u32, u32, u32)> {
    let (ranges, _) = line.strip_prefix("@@ -")?.split_once(" @@")?;
    let (old, new) = ranges.split_once(" +")?;
    let range = |text: &str| -> Option<(u32, u32)> {
        match text.split_once(',') {
            Some((start, count)) => Some((start.parse().ok()?, count.parse().ok()?)),
            None => Some((text.parse().ok()?, 1)),
        }
    };
    let (old_start, old_lines) = range(old)?;
    let (new_start, new_lines) = range(new)?;
    Some((old_start, old_lines, new_start, new_lines))
}

/// 從整份 diff 裡拿出要撤銷的那一段，組成只有這一段的 patch：檔頭照原樣，「檔尾沒有換行」的註記
/// 留著（反向套用要靠它）。比對時照前端的解析：註記不算，空行當成內容沒變的一行。
pub fn hunk_patch(diff: &str, request: &HunkRequest) -> Result<String, GitError> {
    let mut header: Vec<&str> = Vec::new();
    let mut hunks: Vec<Vec<&str>> = Vec::new();
    for line in diff.split('\n') {
        if line.starts_with("@@") {
            hunks.push(vec![line]);
        } else if let Some(hunk) = hunks.last_mut() {
            hunk.push(line);
        } else {
            header.push(line);
        }
    }
    if let Some(last) = hunks.last_mut() {
        while last.len() > 1 && last.last() == Some(&"") {
            last.pop();
        }
    }
    if hunks.is_empty() || header.iter().any(|line| line.starts_with("Binary files")) {
        return Err(GitError::invalid("这个文件没有可以撤销的文字改动"));
    }
    let wanted = (
        request.old_start,
        request.old_lines,
        request.new_start,
        request.new_lines,
    );
    let found = hunks.iter().find(|hunk| {
        hunk_numbers(hunk[0]) == Some(wanted)
            && hunk[1..]
                .iter()
                .filter(|line| !line.starts_with('\\'))
                .map(|line| if line.is_empty() { " " } else { *line })
                .eq(request.lines.iter().map(String::as_str))
    });
    let Some(hunk) = found else {
        return Err(GitError::invalid(
            "这一段已经变了（文件又改过），请重新读取再试",
        ));
    };
    Ok(format!("{}\n{}\n", header.join("\n"), hunk.join("\n")))
}

pub async fn revert_hunk(repo: &Repo, request: &HunkRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let status = read_status(repo).await?;
    let Some(file) = status.files.iter().find(|file| file.path == request.path) else {
        return Err(GitError::invalid(format!("「{}」没有改动", request.path)));
    };
    if file.kind != "modified" {
        return Err(GitError::invalid(
            "只有修改过的文件能撤销其中一段；整个文件请用「放弃更改」",
        ));
    }
    // 相對倉庫根目錄的路徑（不加 --relative），在根目錄套用。
    let diff = cmd::run(
        &repo.dir,
        [
            "diff",
            "--no-color",
            "--no-ext-diff",
            "HEAD",
            "--",
            request.path.as_str(),
        ],
        Opts::local().paths(),
    )
    .await?;
    let patch = hunk_patch(&String::from_utf8_lossy(&diff.stdout), request)?;
    let file = repo.git_dir.join("tap-code-revert-hunk.patch");
    std::fs::write(&file, patch)
        .map_err(|error| GitError::new(Kind::Other, format!("写不进暂存的补丁：{error}")))?;
    let applied = cmd::run(
        &repo.top,
        [
            std::ffi::OsStr::new("apply"),
            std::ffi::OsStr::new("-R"),
            std::ffi::OsStr::new("--whitespace=nowarn"),
            file.as_os_str(),
        ],
        Opts::local(),
    )
    .await;
    let _ = std::fs::remove_file(&file);
    applied?;
    Ok(Done::says(format!("已撤销 {} 的一段改动", request.path)))
}

#[derive(Deserialize, Debug, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Side {
    /// 用目前分支（HEAD）那一邊的版本。
    Ours,
    /// 用合併進來（或正在重放的提交）那一邊的版本。
    Theirs,
    /// 已經手動解決：標記為已解決（git add）。
    Mark,
}

#[derive(Deserialize, Debug)]
pub struct ResolveRequest {
    pub path: String,
    pub side: Side,
    /// 檔案裡還有衝突標記也照樣標記為已解決。
    #[serde(default)]
    pub force: bool,
}

/// 檔案裡還有沒解決的衝突標記（行首的 <<<<<<< 與 >>>>>>>）。
pub fn has_markers(text: &str) -> bool {
    let mut opened = false;
    for line in text.lines() {
        if line.starts_with("<<<<<<< ") || line == "<<<<<<<" {
            opened = true;
        } else if opened && (line.starts_with(">>>>>>> ") || line == ">>>>>>>") {
            return true;
        }
    }
    false
}

pub async fn resolve(repo: &Repo, request: &ResolveRequest) -> Result<Done, GitError> {
    let path = &request.path;
    let _guard = repo.exclusive().await;
    let status = read_status(repo).await?;
    if !status
        .files
        .iter()
        .any(|file| &file.path == path && file.kind == "conflicted")
    {
        return Err(GitError::invalid(format!("「{path}」没有冲突")));
    }
    let side = match request.side {
        Side::Ours => "--ours",
        Side::Theirs => "--theirs",
        Side::Mark => {
            let text = std::fs::read(repo.dir.join(path))
                .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
                .unwrap_or_default();
            if !request.force && has_markers(&text) {
                return Err(GitError::new(
                    Kind::Conflict,
                    format!("「{path}」里还有冲突标记（<<<<<<<）"),
                ));
            }
            cmd::run(&repo.dir, ["add", "-A", "--", path], Opts::local().paths()).await?;
            return Ok(Done::says(format!("已把 {path} 标记为已解决")));
        }
    };
    let output = cmd::output(
        &repo.dir,
        ["checkout", side, "--", path],
        Opts::local().paths(),
    )
    .await?;
    if !output.success {
        // 那一邊把檔案刪掉了：照那一邊，刪除它。
        if output.stderr.contains("does not have") {
            cmd::run(&repo.dir, ["rm", "-q", "--", path], Opts::local().paths()).await?;
            return Ok(Done::says(format!("已采用删除 {path} 的那一边")));
        }
        return Err(GitError::from_stderr(&output.stderr));
    }
    cmd::run(&repo.dir, ["add", "-A", "--", path], Opts::local().paths()).await?;
    Ok(Done::says(format!("已解决 {path} 的冲突")))
}

// ---------- 分支 ----------

fn local<'a>(branches: &'a Branches, name: &str) -> Result<&'a LocalBranch, GitError> {
    branches
        .local
        .iter()
        .find(|branch| branch.name == name)
        .ok_or_else(|| GitError::invalid(format!("没有叫「{name}」的本地分支")))
}

/// 分支清單裡的分支換成完整的參照（refs/heads/x、refs/remotes/origin/x），不會和標籤混淆。
fn reference(branches: &Branches, name: &str, remote: bool) -> Result<String, GitError> {
    if remote {
        branches
            .remote
            .iter()
            .find(|branch| branch.name == name)
            .map(|branch| format!("refs/remotes/{}", branch.name))
            .ok_or_else(|| GitError::invalid(format!("没有叫「{name}」的远程分支")))
    } else {
        local(branches, name).map(|branch| format!("refs/heads/{}", branch.name))
    }
}

/// 有改動擋住時先贮藏、做完再恢復（切換分支用；合併、變基用 git 自己的 --autostash）。
/// 恢復時有衝突：操作本身算成功，改動留在贮藏裡，錯誤放在 warning。
async fn stashing<F, Fut>(repo: &Repo, enabled: bool, step: F) -> Result<Option<GitError>, GitError>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Result<cmd::Output, GitError>>,
{
    if !enabled {
        step().await?;
        return Ok(None);
    }
    let before = stash_top(repo).await;
    cmd::run(
        &repo.dir,
        ["stash", "push", "-m", "Tap-Code 自动贮藏"],
        Opts::local(),
    )
    .await?;
    let created = stash_top(repo)
        .await
        .is_some_and(|top| Some(&top) != before.as_ref());
    if let Err(error) = step().await {
        if created {
            let _ = cmd::run(&repo.dir, ["stash", "pop", "--index"], Opts::local()).await;
        }
        return Err(error);
    }
    if created {
        if let Err(error) = cmd::run(&repo.dir, ["stash", "pop"], Opts::local()).await {
            return Ok(Some(error.with_message(
                "恢复贮藏的改动时有冲突：改动还在贮藏里，解决冲突后可以删除那条贮藏",
            )));
        }
    }
    Ok(None)
}

async fn stash_top(repo: &Repo) -> Option<String> {
    let output = cmd::output(
        &repo.dir,
        ["rev-parse", "-q", "--verify", "refs/stash"],
        Opts::read(),
    )
    .await
    .ok()?;
    output.success.then(|| output.text())
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct CheckoutRequest {
    pub branch: String,
    /// branch 是遠端分支（例如 origin/x）：切換到同名的本地分支，沒有就建一個追蹤它的。
    #[serde(default)]
    pub remote: bool,
    /// 有改動擋住時先贮藏、切過去再恢復。
    #[serde(default)]
    pub autostash: bool,
}

pub async fn checkout(repo: &Repo, request: &CheckoutRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    checkout_held(repo, request, false).await
}

/// 同 [`checkout`]；呼叫端已持有 [`Repo::exclusive`]，讓切換前的檢查與切換在同一次排隊裡完成。`keep_ignored`
/// 時，目標分支有與被忽略的檔案同名的檔案就不切換；git 預設會直接覆蓋它們。
pub(crate) async fn checkout_held(
    repo: &Repo,
    request: &CheckoutRequest,
    keep_ignored: bool,
) -> Result<Done, GitError> {
    let branches = branches(repo).await?;
    let (mut args, name): (Vec<String>, String) = if request.remote {
        let remote = branches
            .remote
            .iter()
            .find(|branch| branch.name == request.branch)
            .ok_or_else(|| GitError::invalid(format!("没有叫「{}」的远程分支", request.branch)))?;
        let name = remote.branch.clone();
        match branches.local.iter().find(|branch| branch.name == name) {
            Some(branch) if branch.current => return Ok(Done::says(format!("已经在 {name} 上"))),
            Some(_) => (
                vec!["switch".into(), "--no-guess".into(), name.clone()],
                name,
            ),
            None => {
                cmd::branch_name(&repo.dir, &name).await?;
                (
                    vec![
                        "switch".into(),
                        "-c".into(),
                        name.clone(),
                        "--track".into(),
                        format!("refs/remotes/{}", remote.name),
                    ],
                    name,
                )
            }
        }
    } else {
        let branch = local(&branches, &request.branch)?;
        if branch.current {
            return Ok(Done::says(format!("已经在 {} 上", branch.name)));
        }
        (
            vec!["switch".into(), "--no-guess".into(), branch.name.clone()],
            branch.name.clone(),
        )
    };
    if keep_ignored {
        args.insert(1, "--no-overwrite-ignore".into());
    }
    let warning = stashing(repo, request.autostash, || {
        cmd::run(&repo.dir, &args, Opts::slow())
    })
    .await?;
    Ok(Done {
        warning,
        ..Done::says(format!("已切换到 {name}"))
    })
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct BranchRequest {
    pub name: String,
    /// 從哪裡建：分支清單裡的分支或一個提交；省略時從目前的 HEAD。
    #[serde(default)]
    pub start: Option<String>,
    /// 建好就切換過去。
    #[serde(default)]
    pub checkout: bool,
}

pub async fn create_branch(repo: &Repo, request: &BranchRequest) -> Result<Done, GitError> {
    let name = cmd::branch_name(&repo.dir, request.name.trim()).await?;
    let _guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    if branches.local.iter().any(|branch| branch.name == name) {
        return Err(GitError::invalid(format!("已经有叫「{name}」的分支")));
    }
    let start = match request.start.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(start) => Some(
            if let Some(branch) = branches.local.iter().find(|branch| branch.name == start) {
                format!("refs/heads/{}", branch.name)
            } else if let Some(branch) = branches.remote.iter().find(|branch| branch.name == start)
            {
                format!("refs/remotes/{}", branch.name)
            } else {
                cmd::commit(&repo.dir, start).await?
            },
        ),
    };
    let mut args: Vec<String> = if request.checkout {
        vec!["switch".into(), "-c".into(), name.clone()]
    } else {
        vec!["branch".into(), name.clone()]
    };
    args.extend(start);
    cmd::run(&repo.dir, &args, Opts::slow()).await?;
    Ok(Done::says(if request.checkout {
        format!("已创建并切换到 {name}")
    } else {
        format!("已创建分支 {name}")
    }))
}

/// 合併時交給 git 的名稱：用短名稱，提交說明才會是 Merge branch 'x'；短名稱會解析到別的參照
/// （例如同名的標籤）時改用完整的參照。
async fn merge_name(repo: &Repo, full: &str, short: &str) -> String {
    let resolved = cmd::output(
        &repo.dir,
        ["rev-parse", "--symbolic-full-name", short],
        Opts::read(),
    )
    .await;
    match resolved {
        Ok(output) if output.success && output.text() == full => short.to_string(),
        _ => full.to_string(),
    }
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct MergeRequest {
    pub branch: String,
    #[serde(default)]
    pub remote: bool,
    #[serde(default)]
    pub autostash: bool,
}

/// 把分支合併到目前的分支。
pub async fn merge(repo: &Repo, request: &MergeRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    let full = reference(&branches, &request.branch, request.remote)?;
    if !request.remote && branches.current.as_deref() == Some(request.branch.as_str()) {
        return Err(GitError::invalid("不能把分支合并到它自己"));
    }
    let target = merge_name(repo, &full, &request.branch).await;
    let mut args = vec!["merge", "--no-edit"];
    if request.autostash {
        args.push("--autostash");
    }
    args.push(&target);
    let output = cmd::run(&repo.dir, &args, Opts::slow())
        .await
        .map_err(|error| match error.kind {
            Kind::Conflict => error.with_message(format!("合并 {} 时有冲突", request.branch)),
            _ => error,
        })?;
    let text = output.text();
    let into = branches.current.as_deref().unwrap_or("HEAD");
    Ok(Done::says(if text.contains("Already up to date") {
        format!("{into} 已经包含 {} 的提交", request.branch)
    } else if text.contains("Fast-forward") {
        format!("已把 {into} 快进到 {}", request.branch)
    } else {
        format!("已把 {} 合并到 {into}", request.branch)
    }))
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct RebaseRequest {
    pub onto: String,
    #[serde(default)]
    pub remote: bool,
    #[serde(default)]
    pub autostash: bool,
}

/// 把目前的分支變基到另一個分支上。
pub async fn rebase(repo: &Repo, request: &RebaseRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    let target = reference(&branches, &request.onto, request.remote)?;
    let current = branches
        .current
        .clone()
        .ok_or_else(|| GitError::invalid("游离 HEAD 不能变基：先切换到一个分支"))?;
    if !request.remote && current == request.onto {
        return Err(GitError::invalid("不能把分支变基到它自己"));
    }
    let mut args = vec!["rebase"];
    if request.autostash {
        args.push("--autostash");
    }
    args.push(&target);
    let output = cmd::run(&repo.dir, &args, Opts::slow())
        .await
        .map_err(|error| match error.kind {
            Kind::Conflict => error.with_message(format!("变基到 {} 时有冲突", request.onto)),
            _ => error,
        })?;
    Ok(Done::says(
        if format!("{}{}", output.text(), output.stderr).contains("is up to date") {
            format!("{current} 已经在 {} 之上", request.onto)
        } else {
            format!("已把 {current} 变基到 {}", request.onto)
        },
    ))
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct DeleteRequest {
    pub name: String,
    /// 刪除遠端分支（例如 origin/x）：從遠端倉庫移除。
    #[serde(default)]
    pub remote: bool,
    /// 還沒完全合併也刪除（git branch -D）。
    #[serde(default)]
    pub force: bool,
}

pub async fn delete_branch(repo: &Repo, request: &DeleteRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    if request.remote {
        let branch = branches
            .remote
            .iter()
            .find(|branch| branch.name == request.name)
            .ok_or_else(|| GitError::invalid(format!("没有叫「{}」的远程分支", request.name)))?;
        cmd::run(
            &repo.dir,
            [
                "push",
                &branch.remote,
                "--delete",
                &format!("refs/heads/{}", branch.branch),
            ],
            Opts::network(),
        )
        .await?;
        return Ok(Done::says(format!("已删除远程分支 {}", branch.name)));
    }
    let branch = local(&branches, &request.name)?;
    if branch.current {
        return Err(GitError::invalid("不能删除当前分支：先切换到别的分支"));
    }
    let flag = if request.force { "-D" } else { "-d" };
    cmd::run(
        &repo.dir,
        ["branch", flag, "--", &branch.name],
        Opts::local(),
    )
    .await
    .map_err(|error| match error.kind {
        Kind::NotMerged => error.with_message(format!("「{}」还没有完全合并", branch.name)),
        _ => error,
    })?;
    Ok(Done::says(format!("已删除分支 {}", branch.name)))
}

// ---------- 遠端：獲取、更新、拉取、推送 ----------

#[derive(Deserialize, Debug, Default)]
pub struct FetchRequest {
    /// 只獲取這個遠端；省略時獲取全部。
    #[serde(default)]
    pub remote: Option<String>,
}

pub async fn fetch(repo: &Repo, request: &FetchRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let args = match request.remote.as_deref() {
        Some(remote) => vec![
            "fetch".to_string(),
            "--prune".into(),
            cmd::remote(&repo.dir, remote).await?,
        ],
        None => {
            if cmd::remotes(&repo.dir).await?.is_empty() {
                return Err(GitError::invalid("没有配置远程仓库"));
            }
            vec!["fetch".into(), "--all".into(), "--prune".into()]
        }
    };
    cmd::run(&repo.dir, &args, Opts::network()).await?;
    Ok(Done::says("已获取远程的最新提交"))
}

#[derive(Deserialize, Debug)]
pub struct UpdateRequest {
    pub name: String,
}

/// 「更新」一個分支：目前的分支就是拉取；其他分支不必切換，直接從上游快轉（不能快轉時拒絕）。
pub async fn update_branch(repo: &Repo, request: &UpdateRequest) -> Result<Done, GitError> {
    let guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    let branch = local(&branches, &request.name)?;
    if branch.current {
        drop(guard);
        return pull(repo, &PullRequest::default()).await;
    }
    let Some((remote, upstream)) = refs::upstream(repo, &branch.name).await? else {
        return Err(GitError::new(
            Kind::NoUpstream,
            format!("「{}」没有上游分支", branch.name),
        ));
    };
    cmd::run(
        &repo.dir,
        [
            "fetch",
            &remote,
            &format!("{upstream}:refs/heads/{}", branch.name),
        ],
        Opts::network(),
    )
    .await
    .map_err(|error| match error.kind {
        Kind::Rejected => {
            error.with_message(format!("「{}」和上游分叉了，不能直接更新", branch.name))
        }
        _ => error,
    })?;
    Ok(Done::says(format!("已更新 {}", branch.name)))
}

#[derive(Deserialize, Debug, Default, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum PullMode {
    /// 能快轉就快轉；本地與上游各有新提交時不動手，回傳 choice 讓你選。
    #[default]
    Auto,
    Merge,
    Rebase,
}

#[derive(Deserialize, Debug, Default)]
pub struct PullRequest {
    #[serde(default)]
    pub mode: PullMode,
    #[serde(default)]
    pub autostash: bool,
}

async fn current_branch(repo: &Repo) -> Result<String, GitError> {
    let output = cmd::output(
        &repo.dir,
        ["symbolic-ref", "--short", "-q", "HEAD"],
        Opts::read(),
    )
    .await?;
    if !output.success {
        return Err(GitError::invalid("游离 HEAD：先切换到一个分支"));
    }
    Ok(output.text())
}

/// 拉取：先 fetch，能快轉就直接快轉；不能時依 mode 合併或變基（auto 時先問你）。有衝突就停下，
/// 交給「改动」頂部的橫幅處理。
pub async fn pull(repo: &Repo, request: &PullRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let branch = current_branch(repo).await?;
    let Some((remote, _)) = refs::upstream(repo, &branch).await? else {
        return Err(GitError::new(
            Kind::NoUpstream,
            format!("「{branch}」没有上游分支：先推送并设置上游"),
        ));
    };
    cmd::run(&repo.dir, ["fetch", &remote], Opts::network()).await?;
    let upstream = cmd::text(
        &repo.dir,
        ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
        Opts::read(),
    )
    .await?;
    let counts = cmd::text(
        &repo.dir,
        ["rev-list", "--left-right", "--count", "HEAD...@{u}"],
        Opts::read(),
    )
    .await?;
    let mut numbers = counts
        .split_whitespace()
        .map(|n| n.parse::<u32>().unwrap_or(0));
    let (ahead, behind) = (numbers.next().unwrap_or(0), numbers.next().unwrap_or(0));
    if behind == 0 {
        return Ok(Done::says(format!(
            "已经是最新的（{upstream} 没有新的提交）"
        )));
    }
    let conflict = |what: &'static str| {
        move |error: GitError| match error.kind {
            Kind::Conflict => error.with_message(format!("{what}上游时有冲突")),
            _ => error,
        }
    };
    let mut args = vec!["merge"];
    if ahead == 0 {
        args.push("--ff-only");
    } else {
        match request.mode {
            PullMode::Auto => {
                return Ok(Done {
                    choice: Some(PullChoice {
                        upstream,
                        ahead,
                        behind,
                    }),
                    ..Done::says("本地和上游各有新的提交：选择合并或变基")
                })
            }
            PullMode::Merge => args.push("--no-edit"),
            PullMode::Rebase => args[0] = "rebase",
        }
    }
    if request.autostash {
        args.push("--autostash");
    }
    args.push("@{u}");
    cmd::run(&repo.dir, &args, Opts::slow())
        .await
        .map_err(conflict(if args[0] == "rebase" {
            "变基到"
        } else {
            "合并"
        }))?;
    Ok(Done::says(match (ahead, request.mode) {
        (0, _) => format!("已快进 {behind} 个提交"),
        (_, PullMode::Rebase) => format!("已把本地的 {ahead} 个提交变基到 {upstream}"),
        _ => format!("已合并 {upstream} 的 {behind} 个提交"),
    }))
}

#[derive(Deserialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct PushRequest {
    /// 推送哪個本地分支；省略時是目前的分支。
    #[serde(default)]
    pub branch: Option<String>,
    /// --force-with-lease：遠端在你上次獲取之後沒有變過才覆蓋。
    #[serde(default)]
    pub force: bool,
    /// 沒有上游時推到哪個遠端；省略時用 origin（只有一個遠端時用它）。
    #[serde(default)]
    pub remote: Option<String>,
}

/// 推送的目標：遠端、遠端上的分支，以及要不要設成上游（還沒有上游的新分支）。
#[derive(Debug, PartialEq)]
struct Target {
    remote: String,
    reference: String,
    label: String,
    new: bool,
}

async fn push_target(
    repo: &Repo,
    branches: &Branches,
    branch: &LocalBranch,
    remote: Option<&str>,
) -> Result<Target, GitError> {
    if let Some((remote, reference)) = refs::upstream(repo, &branch.name).await? {
        let label = format!(
            "{remote}/{}",
            reference.strip_prefix("refs/heads/").unwrap_or(&reference)
        );
        return Ok(Target {
            remote,
            reference,
            label,
            new: false,
        });
    }
    let remote = match remote {
        Some(remote) => cmd::remote(&repo.dir, remote).await?,
        None => default_remote(&branches.remotes)?,
    };
    Ok(Target {
        label: format!("{remote}/{}", branch.name),
        reference: format!("refs/heads/{}", branch.name),
        remote,
        new: true,
    })
}

/// 沒有上游時推到哪個遠端：有 origin 用 origin，只有一個遠端時用它。
pub fn default_remote(remotes: &[String]) -> Result<String, GitError> {
    if remotes.iter().any(|remote| remote == "origin") {
        Ok("origin".into())
    } else if let [only] = remotes {
        Ok(only.clone())
    } else if remotes.is_empty() {
        Err(GitError::invalid("没有配置远程仓库"))
    } else {
        Err(GitError::invalid("有多个远程仓库：请选择推送到哪一个"))
    }
}

/// 要推送的提交：有上游時是 `<branch>@{u}..<branch>`；新分支是還不在那個遠端上的提交。
fn unpushed_range(branch: &LocalBranch, target: &Target) -> Vec<String> {
    let head = format!("refs/heads/{}", branch.name);
    if target.new || branch.gone {
        vec![head, "--not".into(), format!("--remotes={}", target.remote)]
    } else {
        vec![format!("{}@{{upstream}}..{head}", branch.name)]
    }
}

/// 組好的 push 參數：目標寫成完整的 refspec，上游分支名稱和本地不同時也推到對的地方。
fn push_args(branch: &str, target: &Target, force: bool) -> Vec<String> {
    let mut args = vec!["push".to_string()];
    if force {
        args.push("--force-with-lease".into());
    }
    if target.new {
        args.push("--set-upstream".into());
    }
    args.push(target.remote.clone());
    args.push(format!("refs/heads/{branch}:{}", target.reference));
    args
}

pub async fn push(repo: &Repo, request: &PushRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let branches = branches(repo).await?;
    let name = request
        .branch
        .clone()
        .or_else(|| branches.current.clone())
        .ok_or_else(|| GitError::invalid("游离 HEAD 不能推送：先新建一个分支"))?;
    let branch = local(&branches, &name)?;
    let target = push_target(repo, &branches, branch, request.remote.as_deref()).await?;
    let count = cmd::text(
        &repo.dir,
        with_paths(&["rev-list", "--count"], &unpushed_range(branch, &target)),
        Opts::read(),
    )
    .await
    .ok()
    .and_then(|count| count.parse::<u32>().ok())
    .unwrap_or(0);
    cmd::run(
        &repo.dir,
        push_args(&branch.name, &target, request.force),
        Opts::network(),
    )
    .await
    .map_err(|error| match error.kind {
        Kind::Rejected if request.force => {
            error.with_message("远程分支在你上次获取之后有了新的提交，强制推送被拒绝")
        }
        Kind::Rejected => error.with_message("远程有本地没有的提交，推送被拒绝"),
        _ => error,
    })?;
    Ok(Done::says(if target.new {
        format!("已推送到 {} 并设为上游", target.label)
    } else if count > 0 {
        format!("已推送 {count} 个提交到 {}", target.label)
    } else {
        format!("{} 已经是最新的", target.label)
    }))
}

#[derive(Serialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct PushPreview {
    pub branch: String,
    pub remote: String,
    /// 推到哪裡，例如 origin/main。
    pub target: String,
    /// 還沒有上游：推送時設成上游（--set-upstream）。
    pub new: bool,
    pub commits: Vec<Commit>,
    pub more: bool,
    pub remotes: Vec<String>,
}

/// 推送面板：要推送哪些提交、推到哪裡。
pub async fn push_preview(repo: &Repo, branch: Option<&str>) -> Result<PushPreview, GitError> {
    let branches = branches(repo).await?;
    let name = branch
        .map(str::to_string)
        .or_else(|| branches.current.clone())
        .ok_or_else(|| GitError::invalid("游离 HEAD 不能推送：先新建一个分支"))?;
    let local = local(&branches, &name)?;
    let target = push_target(repo, &branches, local, None).await?;
    let raw = cmd::run(
        &repo.dir,
        with_paths(
            &[
                "log",
                "-z",
                "--decorate=full",
                "--max-count=101",
                log::FORMAT,
            ],
            &unpushed_range(local, &target),
        ),
        Opts::read(),
    )
    .await
    .map(|output| output.stdout)
    .unwrap_or_default();
    let mut commits: Vec<Commit> = raw
        .split(|byte| *byte == 0)
        .filter_map(|record| log::parse_record(&String::from_utf8_lossy(record)))
        .collect();
    let more = commits.len() > 100;
    commits.truncate(100);
    Ok(PushPreview {
        branch: name,
        remote: target.remote,
        target: target.label,
        new: target.new,
        commits,
        more,
        remotes: branches.remotes,
    })
}

// ---------- 中止、繼續、跳過 ----------

fn operation_name(kind: &str) -> &'static str {
    match kind {
        "merge" => "合并",
        "rebase" => "变基",
        "cherry-pick" => "拣选",
        "revert" => "还原",
        _ => "操作",
    }
}

pub async fn abort(repo: &Repo) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let operation = super::operation(&repo.git_dir)
        .ok_or_else(|| GitError::invalid("没有进行中的合并、变基或拣选"))?;
    cmd::run(&repo.dir, [operation.kind, "--abort"], Opts::slow()).await?;
    Ok(Done::says(format!(
        "已中止{}",
        operation_name(operation.kind)
    )))
}

/// 繼續：還有沒解決的衝突時不動手。合併是提交（用 git 準備好的說明），其他是 `--continue`。
pub async fn proceed(repo: &Repo) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let operation = super::operation(&repo.git_dir)
        .ok_or_else(|| GitError::invalid("没有进行中的合并、变基或拣选"))?;
    let unmerged = cmd::run(
        &repo.dir,
        ["diff", "--name-only", "--diff-filter=U", "-z"],
        Opts::read(),
    )
    .await?
    .stdout
    .split(|byte| *byte == 0)
    .filter(|path| !path.is_empty())
    .count();
    if unmerged > 0 {
        return Err(GitError::new(
            Kind::Conflict,
            format!("还有 {unmerged} 个冲突文件没有解决"),
        ));
    }
    let args: &[&str] = match operation.kind {
        "merge" => &["commit", "--no-edit"],
        kind => &[kind, "--continue"],
    };
    let name = operation_name(operation.kind);
    cmd::run(&repo.dir, args, Opts::slow())
        .await
        .map_err(|error| match error.kind {
            Kind::Conflict => error.with_message(format!("继续{name}时又遇到冲突")),
            _ => error,
        })?;
    Ok(Done::says(match super::operation(&repo.git_dir) {
        Some(_) => format!("已继续{name}"),
        None => format!("已完成{name}"),
    }))
}

/// 跳過變基或拣选目前這一個提交（例如解決衝突後它變成空的）。
pub async fn skip(repo: &Repo) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let operation = super::operation(&repo.git_dir)
        .filter(|operation| matches!(operation.kind, "rebase" | "cherry-pick" | "revert"))
        .ok_or_else(|| GitError::invalid("只有变基、拣选或还原可以跳过"))?;
    cmd::run(&repo.dir, [operation.kind, "--skip"], Opts::slow()).await?;
    Ok(Done::says("已跳过这个提交"))
}

// ---------- 贮藏 ----------

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Stash {
    pub index: u32,
    pub message: String,
    pub at: i64,
    pub hash: String,
}

pub fn parse_stashes(raw: &str) -> Vec<Stash> {
    raw.lines()
        .filter_map(|line| {
            let mut fields = line.splitn(4, '\x1f');
            let name = fields.next()?;
            let index = name
                .strip_prefix("stash@{")?
                .strip_suffix('}')?
                .parse()
                .ok()?;
            Some(Stash {
                index,
                message: fields.next()?.to_string(),
                at: fields.next()?.parse().unwrap_or(0),
                hash: fields.next()?.to_string(),
            })
        })
        .collect()
}

pub async fn stashes(repo: &Repo) -> Result<Vec<Stash>, GitError> {
    let raw = cmd::text(
        &repo.dir,
        ["stash", "list", "--format=%gd%x1f%gs%x1f%ct%x1f%H"],
        Opts::read(),
    )
    .await?;
    Ok(parse_stashes(&raw))
}

#[derive(Deserialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct StashRequest {
    #[serde(default)]
    pub message: Option<String>,
    /// 連還沒加入 git 的新檔一起贮藏。
    #[serde(default)]
    pub untracked: bool,
}

pub async fn stash(repo: &Repo, request: &StashRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let before = stash_top(repo).await;
    let mut args = vec!["stash", "push"];
    if request.untracked {
        args.push("--include-untracked");
    }
    let message = request
        .message
        .as_deref()
        .map(str::trim)
        .unwrap_or_default();
    if !message.is_empty() {
        args.extend(["-m", message]);
    }
    cmd::run(&repo.dir, &args, Opts::local()).await?;
    if stash_top(repo).await == before {
        return Err(GitError::new(Kind::Nothing, "没有可以贮藏的改动"));
    }
    Ok(Done::says("已贮藏改动"))
}

#[derive(Deserialize, Debug, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum StashAction {
    /// 恢復並刪除那條贮藏。
    Pop,
    /// 恢復但保留。
    Apply,
    Drop,
}

#[derive(Deserialize, Debug)]
pub struct StashTarget {
    pub index: u32,
    pub action: StashAction,
}

pub async fn unstash(repo: &Repo, request: &StashTarget) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let list = stashes(repo).await?;
    let Some(entry) = list.iter().find(|stash| stash.index == request.index) else {
        return Err(GitError::invalid("这条贮藏已经不在了"));
    };
    let name = format!("stash@{{{}}}", entry.index);
    let action = match request.action {
        StashAction::Pop => "pop",
        StashAction::Apply => "apply",
        StashAction::Drop => "drop",
    };
    // 放回來時連暫存區一起恢復（--index）；暫存區恢復不了時 git 什麼都不動，改成不帶 --index 再試。
    if request.action != StashAction::Drop {
        let output = cmd::output(
            &repo.dir,
            ["stash", action, "--index", &name],
            Opts::local(),
        )
        .await?;
        if output.success {
            return Ok(Done::says("已取消贮藏"));
        }
        if !output.stderr.contains("without --index") {
            let error = GitError::from_stderr(&format!(
                "{}\n{}",
                output.stderr,
                String::from_utf8_lossy(&output.stdout)
            ));
            return Err(match error.kind {
                Kind::Conflict => error.with_message("取消贮藏时有冲突：改动还留在贮藏里"),
                _ => error,
            });
        }
    }
    cmd::run(&repo.dir, ["stash", action, &name], Opts::local())
        .await
        .map_err(|error| match error.kind {
            Kind::Conflict => error.with_message("取消贮藏时有冲突：改动还留在贮藏里"),
            _ => error,
        })?;
    Ok(Done::says(match request.action {
        StashAction::Drop => "已删除这条贮藏",
        _ => "已取消贮藏",
    }))
}

// ---------- 提交的動作：拣选、还原、重置、標籤、簽出 ----------

async fn parents(repo: &Repo, hash: &str) -> Result<usize, GitError> {
    Ok(
        cmd::text(&repo.dir, ["show", "-s", "--format=%P", hash], Opts::read())
            .await?
            .split_whitespace()
            .count(),
    )
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct HashRequest {
    pub hash: String,
    #[serde(default)]
    pub autostash: bool,
}

pub async fn cherry_pick(repo: &Repo, request: &HashRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let hash = cmd::commit(&repo.dir, &request.hash).await?;
    let mut args = vec!["cherry-pick"];
    // 合併提交：拣选它相對第一個 parent 的改動。
    if parents(repo, &hash).await? > 1 {
        args.extend(["-m", "1"]);
    }
    args.push(&hash);
    let output = cmd::output(&repo.dir, &args, Opts::slow()).await?;
    if !output.success {
        let said = format!(
            "{}\n{}",
            output.stderr,
            String::from_utf8_lossy(&output.stdout)
        );
        // 改動已經在目前的分支上：git 會停在一個空的拣选，直接中止，不留下半套狀態。
        if said.contains("is now empty") || said.contains("nothing to commit") {
            let _ = cmd::run(&repo.dir, ["cherry-pick", "--abort"], Opts::slow()).await;
            return Err(GitError::new(
                Kind::Nothing,
                format!("{} 的改动已经在当前分支上了", short(&hash)),
            ));
        }
        let error = GitError::from_stderr(&said);
        return Err(match error.kind {
            Kind::Conflict => error.with_message(format!("拣选 {} 时有冲突", short(&hash))),
            _ => error,
        });
    }
    Ok(Done::says(format!("已拣选 {}", short(&hash))))
}

pub async fn revert(repo: &Repo, request: &HashRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let hash = cmd::commit(&repo.dir, &request.hash).await?;
    let mut args = vec!["revert", "--no-edit"];
    if parents(repo, &hash).await? > 1 {
        args.extend(["-m", "1"]);
    }
    args.push(&hash);
    cmd::run(&repo.dir, &args, Opts::slow())
        .await
        .map_err(|error| match error.kind {
            Kind::Conflict => error.with_message(format!("还原 {} 时有冲突", short(&hash))),
            _ => error,
        })?;
    Ok(Done::says(format!("已还原 {}", short(&hash))))
}

#[derive(Deserialize, Debug, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum ResetMode {
    Soft,
    Mixed,
    Hard,
    Keep,
}

#[derive(Deserialize, Debug)]
pub struct ResetRequest {
    pub hash: String,
    pub mode: ResetMode,
}

pub async fn reset(repo: &Repo, request: &ResetRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let hash = cmd::commit(&repo.dir, &request.hash).await?;
    let flag = match request.mode {
        ResetMode::Soft => "--soft",
        ResetMode::Mixed => "--mixed",
        ResetMode::Hard => "--hard",
        ResetMode::Keep => "--keep",
    };
    cmd::run(&repo.dir, ["reset", "-q", flag, &hash], Opts::local())
        .await
        .map_err(|error| match (request.mode, error.kind) {
            (ResetMode::Keep, Kind::Other | Kind::Dirty) => error
                .with_message("有本地改动会被覆盖，--keep 不能重置：先提交或贮藏，或改用别的模式"),
            _ => error,
        })?;
    let branch = current_branch(repo).await.unwrap_or_else(|_| "HEAD".into());
    Ok(Done::says(format!(
        "已把 {branch} 重置到 {}（{flag}）",
        short(&hash)
    )))
}

#[derive(Deserialize, Debug, Default)]
#[serde(rename_all = "camelCase")]
pub struct TagRequest {
    pub name: String,
    pub hash: String,
    /// 有說明時建附註標籤（-a）。
    #[serde(default)]
    pub message: Option<String>,
    /// 新建後立即推送到遠端；推送失敗時標籤保留在本機並於 `warning` 回報錯誤。
    #[serde(default)]
    pub push: bool,
    /// 推送到哪個遠端；省略時用預設遠端（origin 或唯一遠端）。
    #[serde(default)]
    pub remote: Option<String>,
}

pub async fn tag(repo: &Repo, request: &TagRequest) -> Result<Done, GitError> {
    let name = cmd::tag_name(&repo.dir, request.name.trim()).await?;
    let _guard = repo.exclusive().await;
    let hash = cmd::commit(&repo.dir, &request.hash).await?;
    let exists = cmd::output(
        &repo.dir,
        [
            "rev-parse",
            "-q",
            "--verify",
            "--end-of-options",
            &format!("refs/tags/{name}"),
        ],
        Opts::read(),
    )
    .await?
    .success;
    if exists {
        return Err(GitError::invalid(format!("已存在标签「{name}」")));
    }
    let message = request
        .message
        .as_deref()
        .map(str::trim)
        .unwrap_or_default();
    let mut args = vec!["tag"];
    if !message.is_empty() {
        args.extend(["-a", "-m", message]);
    }
    args.extend(["--", name.as_str(), hash.as_str()]);
    cmd::run(&repo.dir, &args, Opts::local()).await?;
    if request.push {
        return Ok(
            match super::tags::push_locked(repo, &name, request.remote.as_deref()).await {
                Ok(remote) => Done::says(format!(
                    "已在 {} 上新建标签 {name}，已推送到 {remote}",
                    short(&hash)
                )),
                Err(error) => Done {
                    message: format!("已新建标签 {name}，推送失败：{}", error.message),
                    choice: None,
                    warning: Some(error),
                },
            },
        );
    }
    Ok(Done::says(format!(
        "已在 {} 上新建标签 {name}",
        short(&hash)
    )))
}

/// 簽出一個提交（游離 HEAD）。
pub async fn detach(repo: &Repo, request: &HashRequest) -> Result<Done, GitError> {
    let _guard = repo.exclusive().await;
    let hash = cmd::commit(&repo.dir, &request.hash).await?;
    let warning = stashing(repo, request.autostash, || {
        cmd::run(&repo.dir, ["switch", "--detach", &hash], Opts::slow())
    })
    .await?;
    Ok(Done {
        warning,
        ..Done::says(format!("已签出 {}（游离 HEAD）", short(&hash)))
    })
}

#[cfg(test)]
mod tests;
