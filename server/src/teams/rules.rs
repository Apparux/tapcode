//! 團隊規則：每個團隊一份，存在 `teams.rules_json`，版本在
//! `teams.rules_version`。內核在檢查點（`team verify`、`team report`）照它判斷；其餘條目寫進成員的角色說明
//! （`briefing_block`）。只有使用者能在頁面上改（HTTP 路由要登入憑據），統籌的 `team rules` 只能看。
//!
//! 相容：結構與各組都以 `legacy()` 為預設並加 `#[serde(default)]`，存著的 JSON 缺了哪個欄位就照舊團隊的
//! 行為補，升級不會替既有團隊加上新的限制；認不得的欄位放進 `extra`，讀進來、存回去都不丟（新版寫的、
//! 回到上一版再存）。值是列舉的欄位存成字串、寫入時才驗證，同樣是為了讀得懂新版寫的值。

use crate::storage::Store;
use anyhow::{bail, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};

/// `git.protect` 裡代表「專案的預設分支」的寫法，產生角色說明時換成實際的分支名稱。
pub const DEFAULT_BRANCH: &str = "@default";
const NOTES_MAX_CHARS: usize = 3000;
const BRANCHES_MAX: usize = 20;
const TEXT_MAX_CHARS: usize = 200;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TeamRules {
    pub verify: VerifyRules,
    pub report: ReportRules,
    pub git: GitRules,
    pub batch: BatchRules,
    pub queue: QueueRules,
    pub heartbeat: HeartbeatRules,
    pub notes: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct VerifyRules {
    /// `leader`：只有當值統籌能發起驗證；`anyone`：成員也能發起。
    pub who: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReportRules {
    /// 成員回報完成時要填固定欄位（提交、改動、驗證、未覆蓋），並查核提交。
    pub structured: bool,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

/// git 一組只產生角色說明的條目，內核不檢查任何 git 操作。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct GitRules {
    pub protect: Vec<String>,
    pub no_push: bool,
    pub author: Option<GitAuthor>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitAuthor {
    pub name: String,
    pub email: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BatchRules {
    pub required: bool,
    /// `off`、`warn`、`reject`。
    pub file_ownership: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct QueueRules {
    pub detect_direct_ssh: bool,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HeartbeatRules {
    pub progress_minutes: Option<u32>,
    pub handoff_path: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for TeamRules {
    fn default() -> Self {
        Self::legacy()
    }
}

impl Default for VerifyRules {
    fn default() -> Self {
        Self {
            who: "leader".into(),
            extra: Map::new(),
        }
    }
}

impl Default for ReportRules {
    fn default() -> Self {
        Self {
            structured: true,
            extra: Map::new(),
        }
    }
}

impl Default for GitRules {
    fn default() -> Self {
        Self {
            protect: Vec::new(),
            no_push: false,
            author: None,
            extra: Map::new(),
        }
    }
}

impl Default for BatchRules {
    fn default() -> Self {
        Self {
            required: false,
            file_ownership: "off".into(),
            extra: Map::new(),
        }
    }
}

impl Default for QueueRules {
    fn default() -> Self {
        Self {
            detect_direct_ssh: false,
            extra: Map::new(),
        }
    }
}

impl Default for HeartbeatRules {
    fn default() -> Self {
        Self {
            progress_minutes: None,
            handoff_path: None,
            extra: Map::new(),
        }
    }
}

impl TeamRules {
    /// 舊團隊（`rules_json` 是空的）：與規則上線前的行為相同。驗證限統籌、固定欄位回報在規則之前就已
    /// 對所有團隊生效，所以這兩項是開著的。
    pub fn legacy() -> Self {
        Self {
            verify: VerifyRules::default(),
            report: ReportRules::default(),
            git: GitRules::default(),
            batch: BatchRules::default(),
            queue: QueueRules::default(),
            heartbeat: HeartbeatRules::default(),
            notes: String::new(),
            extra: Map::new(),
        }
    }

    /// 新團隊建立時、頁面按「启用推荐规则」時寫入的值。成員的記憶體上限改到執行內核層級之後，推薦值與
    /// `legacy()` 相同；仍分開寫，之後加的規則各自決定預設。
    pub fn recommended() -> Self {
        Self::legacy()
    }

    /// 新團隊建立時要寫入的規則。推薦值與 `legacy()` 相同時不寫：寫了就算「存過」，每位成員（含統籌）的
    /// 第一則訊息會多附規則段落，而內核檢查的結果完全一樣；使用者在頁面上存規則之後才附。
    pub fn initial_for_new_team() -> Option<Self> {
        let recommended = Self::recommended();
        (recommended != Self::legacy()).then_some(recommended)
    }

    /// 只有當值統籌能發起驗證。認不得的值照較嚴的處理。
    pub fn verify_leader_only(&self) -> bool {
        self.verify.who != "anyone"
    }

    /// 寫入前檢查；錯誤訊息給頁面看（簡體中文）。
    pub fn validate(&self) -> Result<()> {
        self.validate_with_previous(None)
    }

    /// 寫入前檢查；當提供舊規則 `previous` 時，舊團隊已存的不含 `{task}` 交接檔路徑只要本次未變更仍放行，
    /// 避免阻擋使用者修改其他規則。
    fn validate_with_previous(&self, previous: Option<&TeamRules>) -> Result<()> {
        if !matches!(self.verify.who.as_str(), "leader" | "anyone") {
            bail!("验证的发起人只能是统筹或任何成员");
        }
        if !matches!(
            self.batch.file_ownership.as_str(),
            "off" | "warn" | "reject"
        ) {
            bail!("文件归属的处理方式有误");
        }
        if self.git.protect.len() > BRANCHES_MAX {
            bail!("受保护的分支最多 {BRANCHES_MAX} 个");
        }
        for branch in &self.git.protect {
            if branch != DEFAULT_BRANCH && !valid_branch(branch) {
                bail!("分支名称格式有误：{branch}");
            }
        }
        if let Some(author) = &self.git.author {
            for (value, label) in [(&author.name, "作者名称"), (&author.email, "作者邮箱")]
            {
                if value.trim().is_empty() {
                    bail!("请输入{label}");
                }
                if value.chars().count() > TEXT_MAX_CHARS {
                    bail!("{label}不能超过 {TEXT_MAX_CHARS} 个字符");
                }
                if value
                    .chars()
                    .any(|c| c.is_control() || c == '<' || c == '>')
                {
                    bail!("{label}不能包含换行、控制字符或尖括号");
                }
            }
        }
        if let Some(minutes) = self.heartbeat.progress_minutes {
            if !(1..=1440).contains(&minutes) {
                bail!("汇报进度的间隔应为 1 至 1440 分钟");
            }
        }
        if let Some(path) = &self.heartbeat.handoff_path {
            if !valid_handoff_path(path) {
                bail!("交接文件应为工作树内的相对路径，不能包含 ..");
            }
            let handoff_changed = previous
                .is_none_or(|prev| prev.heartbeat.handoff_path.as_deref() != Some(path.as_str()));
            if handoff_changed && !path.contains("{task}") {
                bail!("交接档路径必须包含 {{task}}");
            }
        }
        if self.notes.chars().count() > NOTES_MAX_CHARS {
            bail!("团队守则不能超过 {NOTES_MAX_CHARS} 个字符");
        }
        Ok(())
    }

    /// 改了哪幾組（時間線上的「已更新团队规则：…」）。
    pub fn changed_groups(&self, before: &TeamRules) -> Vec<&'static str> {
        let mut groups = Vec::new();
        if self.verify != before.verify {
            groups.push("验证");
        }
        if self.report != before.report {
            groups.push("汇报");
        }
        if self.git != before.git {
            groups.push("Git");
        }
        if self.batch != before.batch {
            groups.push("分批");
        }
        if self.queue != before.queue {
            groups.push("编译机排队");
        }
        if self.heartbeat != before.heartbeat {
            groups.push("进度与交接");
        }
        if self.notes != before.notes {
            groups.push("团队守则");
        }
        if self.extra != before.extra {
            groups.push("其他");
        }
        groups
    }

    /// 給頁面看的生效值：`@default` 換成專案實際的預設分支（找不到時保留原樣）。
    pub fn effective(&self, default_branch: Option<&str>) -> TeamRules {
        let mut rules = self.clone();
        if let Some(branch) = default_branch {
            for name in &mut rules.git.protect {
                if name == DEFAULT_BRANCH {
                    *name = branch.to_string();
                }
            }
        }
        rules
    }

    /// 寫進角色說明的條目（一條一行，不含標題）。標「（执行内核会检查）」的只有內核真的會擋的兩項；
    /// git 一組只是提示。`queue.detectDirectSsh` 要等 `team run` 與偵測上線才寫。
    pub fn member_lines(&self, default_branch: Option<&str>) -> Vec<String> {
        let mut lines = Vec::new();
        if self.verify_leader_only() {
            lines.push(
                "不要发起验证（team verify）：由统筹在整合分支统一验证。（执行内核会检查）"
                    .to_string(),
            );
        }
        if self.report.structured {
            lines.push(
                "完成任务时用 team report --status done 汇报，并填写 --commit、--changes、--verification、--notes。（执行内核会检查）"
                    .to_string(),
            );
            lines.push(
                "任务受阻时用 team report --status blocked --waiting-on user|leader|member|external|resource 汇报；只有确实需要用户决定或操作时才用 user。"
                    .to_string(),
            );
        }
        if !self.git.protect.is_empty() {
            let names = self
                .git
                .protect
                .iter()
                .map(|name| {
                    if name == DEFAULT_BRANCH {
                        default_branch.unwrap_or("默认").to_string()
                    } else {
                        name.clone()
                    }
                })
                .collect::<Vec<_>>()
                .join("、");
            lines.push(format!(
                "不要更新 {names} 分支：在自己的分支提交，由统筹合并。"
            ));
        }
        if self.git.no_push {
            lines.push("不要推送到远程仓库：由统筹或用户推送。".to_string());
        }
        if let Some(author) = &self.git.author {
            lines.push(format!(
                "提交的作者使用 {} <{}>。",
                author.name.trim(),
                author.email.trim()
            ));
        }
        if self.batch.file_ownership != "off" {
            lines.push(
                "只修改派工写明负责的文件；确需改动其他文件时，在汇报中写明改了哪些文件及原因。"
                    .to_string(),
            );
        }
        if let Some(minutes) = self.heartbeat.progress_minutes {
            lines.push(format!(
                "工作期间每 {minutes} 分钟用 team report --status running 汇报当前进度。"
            ));
        }
        if let Some(path) = &self.heartbeat.handoff_path {
            let task = if path.contains("{task}") {
                "（{task} 替换为任务编号）"
            } else {
                ""
            };
            lines.push(format!("在工作树的 {path} 记录当前进度与交接内容{task}。"));
        }
        lines
    }
}

/// 一個團隊存著的規則。
#[derive(Clone, Debug, PartialEq)]
pub struct Stored {
    /// 生效的規則：沒有存過時是 `legacy()`。
    pub rules: TeamRules,
    /// 使用者在頁面上存過（`rules_json` 不是空的）。只有存過的團隊才把規則寫進角色說明，舊團隊的
    /// 角色說明與規則上線前相同。
    pub explicit: bool,
    pub version: u64,
}

/// 檢查點每次都讀（一列，便宜），不快取：使用者改了立刻生效。讀不到或格式壞掉時照舊團隊處理。
pub fn load(store: &Store, team_id: &str) -> Result<Stored> {
    read(&store.0.lock().unwrap(), team_id)
}

pub fn read(conn: &Connection, team_id: &str) -> Result<Stored> {
    let row: Option<(Option<String>, i64)> = conn
        .query_row(
            "SELECT rules_json, rules_version FROM teams WHERE id = ?1",
            params![team_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let Some((raw, version)) = row else {
        return Ok(Stored {
            rules: TeamRules::legacy(),
            explicit: false,
            version: 0,
        });
    };
    let parsed = raw.as_deref().map(serde_json::from_str::<TeamRules>);
    Ok(match parsed {
        Some(Ok(rules)) => Stored {
            rules,
            explicit: true,
            version: version.max(0) as u64,
        },
        Some(Err(error)) => {
            crate::log_warn!("团队规则无法解析，按默认规则处理：{error}");
            Stored {
                rules: TeamRules::legacy(),
                explicit: false,
                version: version.max(0) as u64,
            }
        }
        None => Stored {
            rules: TeamRules::legacy(),
            explicit: false,
            version: version.max(0) as u64,
        },
    })
}

/// 寫入規則並把版本加一（成員下一次收到任務或訊息時重送）。回傳新的版本。
pub fn write(conn: &Connection, team_id: &str, rules: &TeamRules) -> Result<u64> {
    let json = serde_json::to_string(rules)?;
    conn.execute(
        "UPDATE teams SET rules_json = ?1, rules_version = rules_version + 1 WHERE id = ?2",
        params![json, team_id],
    )?;
    Ok(conn.query_row(
        "SELECT rules_version FROM teams WHERE id = ?1",
        params![team_id],
        |row| row.get::<_, i64>(0),
    )? as u64)
}

/// 新團隊的初始規則：寫入但不加版本（第一次的說明本來就會帶）。
pub fn write_initial(conn: &Connection, team_id: &str, rules: &TeamRules) -> Result<()> {
    conn.execute(
        "UPDATE teams SET rules_json = ?1 WHERE id = ?2",
        params![serde_json::to_string(rules)?, team_id],
    )?;
    Ok(())
}

/// 頁面送來的規則：格式錯誤或驗證不過時回給頁面看的訊息。
pub fn parse(value: Value) -> Result<TeamRules> {
    if !value.is_object() {
        bail!("团队规则格式有误");
    }
    let rules: TeamRules = match serde_json::from_value(value) {
        Ok(rules) => rules,
        Err(_) => bail!("团队规则格式有误"),
    };
    rules.validate()?;
    Ok(rules)
}

/// 在 JSON 層把頁面送來的物件逐鍵遞迴覆蓋到已存規則上，再反序列化與驗證：
/// 物件遞迴合併，陣列、純量與 `null` 整值覆蓋；舊版頁面省略的已知或未知欄位一律保留已存值。
pub fn merge_and_parse(incoming: Value, stored: &TeamRules) -> Result<TeamRules> {
    if !incoming.is_object() {
        bail!("团队规则格式有误");
    }
    let mut base = serde_json::to_value(stored).map_err(|_| anyhow::anyhow!("团队规则格式有误"))?;
    merge_json_value(&mut base, incoming);
    let rules: TeamRules = match serde_json::from_value(base) {
        Ok(rules) => rules,
        Err(_) => bail!("团队规则格式有误"),
    };
    rules.validate_with_previous(Some(stored))?;
    Ok(rules)
}

fn merge_json_value(base: &mut Value, incoming: Value) {
    match (base, incoming) {
        (Value::Object(base_map), Value::Object(in_map)) => {
            for (key, value) in in_map {
                match base_map.get_mut(&key) {
                    Some(existing) => merge_json_value(existing, value),
                    None => {
                        base_map.insert(key, value);
                    }
                }
            }
        }
        (slot, replacement) => *slot = replacement,
    }
}

/// 角色說明裡的規則段落。`updated` 是規則改過之後重送；沒有任何條目時，第一次不附，改過之後寫明已清除。
pub fn briefing_block(
    rules: &TeamRules,
    default_branch: Option<&str>,
    updated: bool,
) -> Option<String> {
    let lines = rules.member_lines(default_branch);
    let notes = rules.notes.trim();
    let head = if updated {
        super::headers::RULES_UPDATED
    } else {
        super::headers::RULES
    };
    if lines.is_empty() && notes.is_empty() {
        return updated.then(|| format!("{head}\n团队规则已清除。\n\n"));
    }
    let mut text = String::from(head);
    for line in &lines {
        text.push_str("\n- ");
        text.push_str(line);
    }
    if !notes.is_empty() {
        text.push('\n');
        text.push_str(notes);
    }
    text.push_str("\n\n");
    Some(text)
}

/// 統籌說明裡的規則摘要：讓統籌知道哪些已經寫進成員的角色說明、哪些由內核把關、以及哪些預設限制已放寬，派工時不必重複。
pub fn leader_block(
    rules: &TeamRules,
    default_branch: Option<&str>,
    updated: bool,
) -> Option<String> {
    let mut lines = rules.member_lines(default_branch);
    if !rules.verify_leader_only() {
        lines.push("成员也可以发起验证（team verify）。".to_string());
    }
    if !rules.report.structured {
        lines.push("成员汇报完成时可以只写 --summary。".to_string());
    }
    if rules.batch.required {
        lines.push("派工时指定批次。".to_string());
    }
    let head = if updated {
        super::headers::RULES_UPDATED
    } else {
        super::headers::RULES
    };
    if lines.is_empty() && rules.notes.trim().is_empty() {
        return updated.then(|| format!("{head}\n团队规则已清除。\n\n"));
    }
    lines.push(
        "分派带需求的新任务时必须注明阶段（执行内核会检查：--stage 方案|开发|审查|整合验证|交付|其他；审查用 --review-of <T>，返工默认沿用原阶段；存在未决方案确认或连续退回达上限时须先完成对应流程关卡）。"
            .to_string(),
    );
    let mut text = format!(
        "{head}\n以下规则已写入成员的角色说明；标有「执行内核会检查」的由执行内核执行，派工时无须重复。"
    );
    for line in &lines {
        text.push_str("\n- ");
        text.push_str(line);
    }
    if !rules.notes.trim().is_empty() {
        text.push_str("\n- 团队守则已附在成员的角色说明中。");
    }
    text.push_str("\n\n");
    Some(text)
}

/// `team rules` 印出的文字（唯讀）。
pub fn describe(stored: &Stored, default_branch: Option<&str>) -> String {
    let mut text = if stored.explicit {
        format!(
            "团队规则（第 {} 版），仅用户可在页面上修改：",
            stored.version
        )
    } else {
        "当前团队沿用默认规则，仅用户可在页面上修改：".to_string()
    };
    let lines = stored.rules.member_lines(default_branch);
    if lines.is_empty() {
        text.push_str("\n- 无");
    }
    for line in lines {
        text.push_str("\n- ");
        text.push_str(&line);
    }
    if stored.rules.batch.required {
        text.push_str("\n- 派工时指定批次。");
    }
    let notes = stored.rules.notes.trim();
    if !notes.is_empty() {
        text.push_str("\n团队守则：\n");
        text.push_str(notes);
    }
    text
}

/// 專案的預設分支名稱（給 `@default`）：遠端 HEAD 指向的分支，否則本地的 main、master。結果快取一分鐘：
/// 團隊摘要很常重建，不每次都跑 git。
pub fn default_branch(project_dir: &Path) -> Option<String> {
    static CACHE: LazyLock<Mutex<HashMap<PathBuf, (Instant, Option<String>)>>> =
        LazyLock::new(|| Mutex::new(HashMap::new()));
    const TTL: Duration = Duration::from_secs(60);
    if let Some((at, value)) = CACHE.lock().unwrap().get(project_dir) {
        if at.elapsed() < TTL {
            return value.clone();
        }
    }
    let value = find_default_branch(project_dir);
    let mut cache = CACHE.lock().unwrap();
    if cache.len() > 256 {
        cache.clear();
    }
    cache.insert(project_dir.to_path_buf(), (Instant::now(), value.clone()));
    value
}

fn find_default_branch(dir: &Path) -> Option<String> {
    let git = |args: &[&str]| {
        std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output()
            .ok()
            .filter(|out| out.status.success())
            .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
    };
    if let Some(remote) = git(&["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) {
        if let Some((_, branch)) = remote.split_once('/') {
            if !branch.is_empty() {
                return Some(branch.to_string());
            }
        }
    }
    ["main", "master"].into_iter().find_map(|name| {
        git(&["rev-parse", "--verify", "-q", &format!("refs/heads/{name}")])
            .map(|_| name.to_string())
    })
}

/// 分支名稱照 `git check-ref-format --branch` 的主要規則檢查（不跑 git）。
fn valid_branch(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= TEXT_MAX_CHARS
        && !name.starts_with(['-', '/', '.'])
        && !name.ends_with(['/', '.'])
        && !name.ends_with(".lock")
        && !name.contains("..")
        && !name.contains("//")
        && !name.contains("@{")
        && name != "@"
        && !name
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || "~^:?*[\\".contains(c))
        && !name
            .split('/')
            .any(|part| part.starts_with('.') || part.ends_with(".lock"))
}

fn valid_handoff_path(path: &str) -> bool {
    let trimmed = path.trim();
    !trimmed.is_empty()
        && trimmed.chars().count() <= TEXT_MAX_CHARS
        && !trimmed.starts_with('/')
        && !trimmed.starts_with('~')
        && !trimmed.contains('\\')
        && !trimmed.chars().any(char::is_control)
        && !trimmed.split('/').any(|part| part == "..")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn legacy_and_missing_fields_keep_the_behaviour_before_rules() {
        let legacy = TeamRules::legacy();
        assert!(legacy.verify_leader_only());
        assert!(legacy.report.structured);
        assert!(
            legacy.git.protect.is_empty() && !legacy.git.no_push && legacy.git.author.is_none()
        );
        assert_eq!(legacy.batch.file_ownership, "off");
        assert!(!legacy.queue.detect_direct_ssh);
        assert_eq!(legacy.heartbeat.progress_minutes, None);
        // 推薦值目前與舊團隊相同；git 一組是空的（git 規則僅作提示詞，由團隊自行填寫）。
        assert_eq!(TeamRules::recommended(), legacy);
        // 值相同時新團隊不寫入規則：說明與規則上線前相同。
        assert_eq!(TeamRules::initial_for_new_team(), None);
        // 整份、整組或單一欄位缺漏時一律照 legacy() 補。
        assert_eq!(
            serde_json::from_value::<TeamRules>(json!({})).unwrap(),
            legacy
        );
        let partial: TeamRules =
            serde_json::from_value(json!({"git": {"noPush": true}, "verify": {}})).unwrap();
        assert!(partial.git.no_push);
        assert!(partial.git.protect.is_empty());
        assert_eq!(partial.verify.who, "leader");
        assert!(partial.report.structured);
    }

    #[test]
    fn json_contract_matches_section_1_2() {
        let value = serde_json::to_value(TeamRules::recommended()).unwrap();
        assert_eq!(
            value,
            json!({
                "verify": {"who": "leader"},
                "report": {"structured": true},
                "git": {"protect": [], "noPush": false, "author": null},
                "batch": {"required": false, "fileOwnership": "off"},
                "queue": {"detectDirectSsh": false},
                "heartbeat": {"progressMinutes": null, "handoffPath": null},
                "notes": ""
            })
        );
        // 成員記憶體上限改到執行內核層級：團隊規則裡沒有 resources。
        assert!(value.get("resources").is_none());
    }

    #[test]
    fn unknown_and_omitted_known_fields_survive_json_merge() {
        let newer = json!({
            "verify": {"who": "leader", "quorum": 2},
            "git": {"protect": ["main"], "noPush": true, "signoff": true},
            "batch": {"required": true, "fileOwnership": "warn"},
            "heartbeat": {"progressMinutes": 30, "handoffPath": ".tap-code/handoff/{task}.md"},
            "future": {"x": 1},
            "notes": "n"
        });
        let rules: TeamRules = serde_json::from_value(newer).unwrap();
        let back = serde_json::to_value(&rules).unwrap();
        assert_eq!(back["verify"]["quorum"], 2);
        assert_eq!(back["git"]["signoff"], true);
        assert_eq!(back["future"], json!({"x": 1}));

        // 舊版頁面送來的只帶它認得的部分欄位，省略了既有的已知欄位（git.noPush、batch、notes）與未知欄位：
        // 在 JSON 層合併後，兩者都應保留原值，陣列與顯式 null 則按新值覆蓋。
        let merged_rules = merge_and_parse(
            json!({
                "git": {"protect": ["dev"]},
                "heartbeat": {"progressMinutes": null}
            }),
            &rules,
        )
        .unwrap();
        let merged = serde_json::to_value(&merged_rules).unwrap();
        assert_eq!(merged["git"]["protect"], json!(["dev"]));
        assert_eq!(merged["git"]["noPush"], true);
        assert_eq!(merged["git"]["signoff"], true);
        assert_eq!(merged["batch"]["required"], true);
        assert_eq!(merged["batch"]["fileOwnership"], "warn");
        assert_eq!(merged["heartbeat"]["progressMinutes"], Value::Null);
        assert_eq!(
            merged["heartbeat"]["handoffPath"],
            ".tap-code/handoff/{task}.md"
        );
        assert_eq!(merged["verify"]["quorum"], 2);
        assert_eq!(merged["future"], json!({"x": 1}));
        assert_eq!(merged["notes"], "n");

        // 顯式傳空字串可清空純量欄位。
        let cleared_notes = merge_and_parse(json!({"notes": ""}), &rules).unwrap();
        assert_eq!(cleared_notes.notes, "");

        // 認不得的列舉值讀得進來，照較嚴的處理；寫入時才拒絕。
        let odd: TeamRules = serde_json::from_value(json!({"verify": {"who": "owners"}})).unwrap();
        assert!(odd.verify_leader_only());
        assert!(odd.validate().is_err());

        // 非物件輸入應回格式錯誤。
        assert_eq!(
            merge_and_parse(json!(["bad"]), &rules)
                .unwrap_err()
                .to_string(),
            "团队规则格式有误"
        );
    }

    #[test]
    fn validation_rejects_bad_values_with_page_messages() {
        let ok = |value: Value| parse(value).is_ok();
        assert!(ok(json!({"verify": {"who": "anyone"}})));
        assert!(!ok(json!({"verify": {"who": "everyone"}})));
        assert!(!ok(json!({"batch": {"fileOwnership": "strict"}})));
        assert!(ok(json!({"git": {"protect": ["@default", "release/1.x"]}})));
        for bad in [
            "", "-x", "a..b", "a b", "x.lock", "a//b", "a@{1}", "/x", "x/", ".x", "a/.b",
        ] {
            assert!(!ok(json!({"git": {"protect": [bad]}})), "{bad}");
        }
        assert!(!ok(
            json!({"git": {"author": {"name": "a\nb", "email": "x@y"}}})
        ));
        assert!(!ok(
            json!({"git": {"author": {"name": "", "email": "x@y"}}})
        ));
        assert!(ok(
            json!({"git": {"author": {"name": "dev-bot", "email": "dev@example.com"}}})
        ));
        assert!(!ok(json!({"heartbeat": {"progressMinutes": 0}})));
        assert!(ok(
            json!({"heartbeat": {"progressMinutes": 30, "handoffPath": ".tap-code/handoff/{task}.md"}})
        ));
        for bad in [
            "../x",
            "/etc/x",
            "~/x",
            "a/../b",
            "a\\b",
            ".tap-code/handoff.md",
        ] {
            assert!(!ok(json!({"heartbeat": {"handoffPath": bad}})), "{bad}");
        }
        assert_eq!(
            parse(json!({"heartbeat": {"handoffPath": ".tap-code/handoff.md"}}))
                .unwrap_err()
                .to_string(),
            "交接档路径必须包含 {task}"
        );
        // 舊團隊已存不含 {task} 的交接檔路徑：修改其他欄位時不阻擋；變更交接檔路徑本身時照常檢查。
        let mut legacy_handoff = TeamRules::legacy();
        legacy_handoff.heartbeat.handoff_path = Some(".tap-code/handoff.md".into());
        let updated_notes = merge_and_parse(json!({"notes": "更新守则"}), &legacy_handoff).unwrap();
        assert_eq!(updated_notes.notes, "更新守则");
        assert_eq!(
            updated_notes.heartbeat.handoff_path.as_deref(),
            Some(".tap-code/handoff.md")
        );
        let changed_err = merge_and_parse(
            json!({"heartbeat": {"handoffPath": ".tap-code/other.md"}}),
            &legacy_handoff,
        )
        .unwrap_err()
        .to_string();
        assert_eq!(changed_err, "交接档路径必须包含 {task}");
        let fixed = merge_and_parse(
            json!({"heartbeat": {"handoffPath": ".tap-code/handoff/{task}.md"}}),
            &legacy_handoff,
        )
        .unwrap();
        assert_eq!(
            fixed.heartbeat.handoff_path.as_deref(),
            Some(".tap-code/handoff/{task}.md")
        );
        assert!(!ok(json!({"notes": "字".repeat(3001)})));
        assert!(ok(json!({"notes": "字".repeat(3000)})));
        assert_eq!(
            parse(json!({"verify": "leader"})).unwrap_err().to_string(),
            "团队规则格式有误"
        );
    }

    #[test]
    fn briefing_text_snapshot() {
        let rules = parse(json!({
            "git": {
                "protect": ["@default", "release"],
                "noPush": true,
                "author": {"name": "dev-bot", "email": "dev@example.com"}
            },
            "batch": {"required": true, "fileOwnership": "warn"},
            "heartbeat": {"progressMinutes": 30, "handoffPath": ".tap-code/handoff/{task}.md"},
            "notes": "预览脚本最多调整两轮。"
        }))
        .unwrap();
        assert_eq!(
            briefing_block(&rules, Some("main"), false).unwrap(),
            "【团队规则】\n\
             - 不要发起验证（team verify）：由统筹在整合分支统一验证。（执行内核会检查）\n\
             - 完成任务时用 team report --status done 汇报，并填写 --commit、--changes、--verification、--notes。（执行内核会检查）\n\
             - 任务受阻时用 team report --status blocked --waiting-on user|leader|member|external|resource 汇报；只有确实需要用户决定或操作时才用 user。\n\
             - 不要更新 main、release 分支：在自己的分支提交，由统筹合并。\n\
             - 不要推送到远程仓库：由统筹或用户推送。\n\
             - 提交的作者使用 dev-bot <dev@example.com>。\n\
             - 只修改派工写明负责的文件；确需改动其他文件时，在汇报中写明改了哪些文件及原因。\n\
             - 工作期间每 30 分钟用 team report --status running 汇报当前进度。\n\
             - 在工作树的 .tap-code/handoff/{task}.md 记录当前进度与交接内容（{task} 替换为任务编号）。\n\
             预览脚本最多调整两轮。\n\n"
        );
        let leader = leader_block(&rules, Some("main"), true).unwrap();
        assert!(leader.starts_with("【团队规则已更新】\n以下规则已写入成员的角色说明"));
        assert!(leader.contains("\n- 派工时指定批次。"));
        assert!(leader.contains("\n- 团队守则已附在成员的角色说明中。"));
        // 找不到預設分支時寫「默认分支」。
        assert!(briefing_block(&rules, None, false)
            .unwrap()
            .contains("不要更新 默认、release 分支"));
    }

    #[test]
    fn empty_rules_add_nothing_first_and_say_cleared_after_a_change() {
        let mut rules = TeamRules::legacy();
        rules.verify.who = "anyone".into();
        rules.report.structured = false;
        assert_eq!(briefing_block(&rules, None, false), None);
        assert_eq!(
            briefing_block(&rules, None, true).unwrap(),
            "【团队规则已更新】\n团队规则已清除。\n\n"
        );
        // 統籌說明中仍需明確告知已放寬的條目，避免與內核規則矛盾。
        let leader = leader_block(&rules, None, false).unwrap();
        assert!(
            leader.contains("\n- 成员也可以发起验证（team verify）。"),
            "{leader}"
        );
        assert!(
            leader.contains("\n- 成员汇报完成时可以只写 --summary。"),
            "{leader}"
        );
    }

    #[test]
    fn effective_rules_resolve_the_default_branch() {
        let rules = parse(json!({"git": {"protect": ["@default", "dev"]}})).unwrap();
        assert_eq!(rules.effective(Some("trunk")).git.protect, ["trunk", "dev"]);
        assert_eq!(rules.effective(None).git.protect, ["@default", "dev"]);
        let before = TeamRules::legacy();
        assert_eq!(rules.changed_groups(&before), ["Git"]);
    }

    #[test]
    fn describe_is_read_only_text() {
        let stored = Stored {
            rules: TeamRules::legacy(),
            explicit: false,
            version: 0,
        };
        let text = describe(&stored, None);
        assert!(text.starts_with("当前团队沿用默认规则，仅用户可在页面上修改："));
        assert!(text.contains("不要发起验证"));
    }

    #[test]
    fn default_branch_follows_origin_head_then_local_branches() {
        let dir = tempfile::tempdir().unwrap();
        let run = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .arg("-C")
                .arg(dir.path())
                .args(args)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@t")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@t")
                .output()
                .unwrap();
            assert!(status.status.success(), "{args:?}");
        };
        run(&["init", "-q", "-b", "trunk"]);
        assert_eq!(find_default_branch(dir.path()), None);
        run(&["commit", "-q", "--allow-empty", "-m", "x"]);
        run(&["branch", "master"]);
        assert_eq!(find_default_branch(dir.path()).as_deref(), Some("master"));
        run(&["update-ref", "refs/remotes/origin/trunk", "HEAD"]);
        run(&[
            "symbolic-ref",
            "refs/remotes/origin/HEAD",
            "refs/remotes/origin/trunk",
        ]);
        assert_eq!(find_default_branch(dir.path()).as_deref(), Some("trunk"));
    }
}
