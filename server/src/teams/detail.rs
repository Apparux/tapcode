//! 團隊詳情的精簡讀取：常用的資料（摘要、未結束的任務、開放的需求與批次、這一頁時間線）每次給，不常用的（已結束的
//! 任務、角色說明、評語）各自獨立，頁面要用時才讀。
//!
//! 原本每次更新都給全部任務，團隊用久了絕大多數是早已結束、不會再變的任務，一則回覆也要重新查詢、組裝與傳送整份。
//!
//! - 頁面以 `slim=1` 表示看得懂；沒帶的是舊頁面，照舊拿到完整的任務、角色說明與評價。
//! - 未結束的任務只回跟頁面手上不同的：頁面把上次拿到的 `tasksRev` 原樣帶回來，後端逐項比對內容指紋。指紋是整份任務
//!   JSON 的雜湊，看守異常、驗收輪數、等待原因、進度、交接檔與審查結果都算在內，不必逐一記得更新 `updated_at`。
//! - 時間線提到的已結束任務附上精簡對照（`taskRefs`），頁面仍能顯示名稱與狀態。

use super::*;
use std::{collections::BTreeMap, hash::Hasher};

/// 已結束的任務一頁幾項，與一次最多可以要幾項。
const TASK_PAGE: usize = 50;
const TASK_PAGE_MAX: usize = 100;
/// 打開團隊時先給幾則最新的事件：時間線佔首次打開的大半，往前翻與增量讀取仍是一頁 [`EVENT_PAGE`] 則。
const FIRST_EVENT_PAGE: usize = 120;
/// 版本標記逐項列出時最多幾項（標記放在網址裡）；更多時改用整體的雜湊，有變動就全量。
const REV_ITEMS_MAX: usize = 200;
/// 角色說明預覽（第一個非空行）最多幾個字。
const ROLE_PREVIEW_MAX: usize = 160;

/// 這次啟動的識別：寫在版本標記裡，後端重新啟動後舊標記一律視為過期、回全量。
static BOOT: LazyLock<String> = LazyLock::new(|| {
    let mut id = Uuid::new_v4().simple().to_string();
    id.truncate(8);
    id
});

fn flag(value: &Option<String>) -> bool {
    matches!(value.as_deref(), Some("1" | "true"))
}

fn ended(status: &str) -> bool {
    matches!(status, "done" | "cancelled")
}

#[derive(Debug, Default, Deserialize)]
pub(super) struct ListQuery {
    #[serde(default)]
    slim: Option<String>,
}

impl ListQuery {
    pub(super) fn slim(&self) -> bool {
        flag(&self.slim)
    }
}

/// 各狀態的任務數：進度與歷史任務數都取這裡，不靠手上有哪些任務去數。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct TaskCounts {
    pub open: usize,
    pub done: usize,
    pub cancelled: usize,
}

impl TaskCounts {
    pub(super) fn read(db: &Connection, team: &str) -> Result<Self> {
        Ok(db.query_row(
            "SELECT COUNT(*), COALESCE(SUM(status='done'),0), COALESCE(SUM(status='cancelled'),0)
             FROM team_tasks WHERE team_id=?1",
            [team],
            |row| {
                let (all, done, cancelled): (usize, usize, usize) =
                    (row.get(0)?, row.get(1)?, row.get(2)?);
                Ok(Self {
                    open: all - done - cancelled,
                    done,
                    cancelled,
                })
            },
        )?)
    }

    /// 進度的分母：不含已取消。
    pub(super) fn total(&self) -> usize {
        self.open + self.done
    }
}

/// 讀未結束的任務，加上每位成員最近送達的一項（可能已結束：[`turn_task`] 要看它是否等待驗收），照建立順序。
pub(super) fn read_open_tasks(
    db: &Connection,
    team: &str,
    members: &[TeamMemberRecord],
) -> Result<Vec<TeamTask>> {
    let mut found: BTreeMap<(u64, i64), TeamTask> = BTreeMap::new();
    let mut keep = |row: &rusqlite::Row| -> rusqlite::Result<()> {
        let task = task_of(row)?;
        found.insert((task.created_at, row.get("rowid")?), task);
        Ok(())
    };
    let mut open = db.prepare_cached(&format!(
        "SELECT {TASK_COLUMNS_LIGHT} FROM team_tasks
         WHERE team_id=?1 AND status IN ('pending','running','waiting_approval','blocked')"
    ))?;
    let mut rows = open.query([team])?;
    while let Some(row) = rows.next()? {
        keep(row)?;
    }
    // 排序與 `turn_task` 相同：最後送達的在前，同一時刻取後建立的。
    // 索引 `idx_team_tasks_member` 只含 `status<>'pending'` 的列，條件要寫得一樣才用得到；其他照成員找未結束任務的查詢不會改走它。
    let mut latest = db.prepare_cached(&format!(
        "SELECT {TASK_COLUMNS_LIGHT} FROM team_tasks
         WHERE team_id=?1 AND assignee_session_id=?2 AND status<>'pending'
         ORDER BY COALESCE(delivered_at,created_at) DESC, created_at DESC, rowid DESC LIMIT 1"
    ))?;
    for member in members {
        let mut rows = latest.query([team, member.session_id.as_str()])?;
        if let Some(row) = rows.next()? {
            keep(row)?;
        }
    }
    let mut tasks: Vec<TeamTask> = found.into_values().collect();
    for task in &mut tasks {
        task.latest_review_result = dashboard::latest_task_review(db, team, &task.id)?;
    }
    Ok(tasks)
}

/// 任務的檢視：加上看守異常、驗收輪數、等待原因、最近進度與交接檔。`tasks` 是全部或其中一部分，查詢量只隨它增加。
/// 沒有讀派工全文的任務不帶 `prompt`。
pub(super) fn task_views(
    state: &AppState,
    team: &TeamRecord,
    rules: &rules::HeartbeatRules,
    attention: &HashMap<String, watchdog::Attention>,
    tasks: &[TeamTask],
) -> Result<Vec<Value>> {
    let views = tasks
        .iter()
        .map(|task| {
            let mut view = serde_json::to_value(task)?;
            if task.prompt.is_none() {
                view.as_object_mut().map(|object| object.remove("prompt"));
            }
            Ok(view)
        })
        .collect::<serde_json::Result<Vec<_>>>()?;
    let views = watchdog::task_views(&state.store, &team.id, tasks, attention, views)?;
    let views = with_wait_reasons(&state.store, &team.id, views)?;
    heartbeat::with_task_heartbeat(&state.sessions, &state.store, team, rules, tasks, views)
}

fn trimmed(value: &Option<String>) -> Option<&str> {
    value.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

/// 任務實際屬於哪個需求，與流程圖的「等你处理」同一個規則（`flow/diagram.rs`）：自己標的、所屬批次的，都沒有時沿返工來源
/// 走到最前一輪，照那一輪的。來源多半已結束、不在頁面手上，所以由後端算好。
fn effective_requirement(db: &Connection, team: &str, task: &TeamTask) -> Result<Option<String>> {
    let direct = |requirement: Option<&str>, batch: Option<&str>| -> Result<Option<String>> {
        if let Some(id) = requirement {
            return Ok(Some(id.to_string()));
        }
        let Some(batch) = batch else {
            return Ok(None);
        };
        let found: Option<Option<String>> = db
            .prepare_cached(
                "SELECT requirement_id FROM team_batches WHERE team_id=?1 AND id=?2 COLLATE NOCASE LIMIT 1",
            )?
            .query_row([team, batch], |row| row.get(0))
            .optional()?;
        Ok(trimmed(&found.flatten()).map(str::to_string))
    };
    let own = direct(trimmed(&task.requirement_id), trimmed(&task.batch_id))?;
    if own.is_some() {
        return Ok(own);
    }
    let mut seen = HashSet::from([task.id.clone()]);
    let mut source = trimmed(&task.rework_of).map(str::to_string);
    let mut first: Option<(Option<String>, Option<String>)> = None;
    let mut parent = db.prepare_cached(
        "SELECT id, requirement_id, batch_id, rework_of FROM team_tasks
         WHERE team_id=?1 AND code=?2 COLLATE NOCASE ORDER BY created_at DESC, rowid DESC LIMIT 1",
    )?;
    while let Some(code) = source.take() {
        type Parent = (String, Option<String>, Option<String>, Option<String>);
        let row: Option<Parent> = parent
            .query_row([team, code.as_str()], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .optional()?;
        let Some((id, requirement, batch, rework_of)) = row else {
            break;
        };
        if !seen.insert(id) {
            break;
        }
        first = Some((requirement, batch));
        source = trimmed(&rework_of).map(str::to_string);
    }
    match first {
        Some((requirement, batch)) => direct(trimmed(&requirement), trimmed(&batch)),
        None => Ok(None),
    }
}

/// 已結束任務的精簡對照：時間線提到時顯示名稱、狀態與負責人；四個時間供任務卡片計算用時。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
struct TaskRef {
    id: String,
    code: String,
    title: String,
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    assignee_session_id: Option<String>,
    created_at: u64,
    updated_at: u64,
    delivered_at: Option<u64>,
    finished_at: Option<u64>,
}

fn read_ref(db: &Connection, team: &str, by_code: bool, key: &str) -> Result<Option<TaskRef>> {
    let filter = if by_code {
        "code=?2 COLLATE NOCASE"
    } else {
        "id=?2"
    };
    Ok(db
        .prepare_cached(&format!(
            "SELECT id, code, title, status, assignee_session_id, created_at, updated_at, delivered_at, finished_at
             FROM team_tasks WHERE team_id=?1 AND {filter} ORDER BY created_at DESC, rowid DESC LIMIT 1"
        ))?
        .query_row([team, key], |row| {
            Ok(TaskRef {
                id: row.get(0)?,
                code: row.get(1)?,
                title: row.get(2)?,
                status: row.get(3)?,
                assignee_session_id: row.get(4)?,
                created_at: row.get::<_, i64>(5)? as u64,
                updated_at: row.get::<_, i64>(6)? as u64,
                delivered_at: row.get::<_, Option<i64>>(7)?.map(|at| at as u64),
                finished_at: row.get::<_, Option<i64>>(8)?.map(|at| at as u64),
            })
        })
        .optional()?)
}

/// 這一頁事件提到的任務編號：事件本身的，與內容裡的（`taskId`、`workTaskId`、通知的 `entries[].taskId`、升級團隊時的 `assignments[].taskId`）。
fn mentioned(events: &[TeamEvent]) -> HashSet<String> {
    let mut ids = HashSet::new();
    let mut add = |id: Option<&str>| {
        if let Some(id) = id.filter(|id| !id.is_empty()) {
            if !ids.contains(id) {
                ids.insert(id.to_string());
            }
        }
    };
    for event in events {
        add(event.task_id.as_deref());
        add(event.payload["taskId"].as_str());
        add(event.payload["workTaskId"].as_str());
        for list in ["entries", "assignments"] {
            for entry in event.payload[list].as_array().into_iter().flatten() {
                add(entry["taskId"].as_str());
            }
        }
    }
    ids
}

/// 對照清單：`ids` 與 `codes` 裡已結束的任務，照編號排序去重。未結束的不列：它們在 `tasks` 裡。
fn read_refs(
    db: &Connection,
    team: &str,
    ids: impl IntoIterator<Item = String>,
    codes: impl IntoIterator<Item = String>,
) -> Result<Vec<TaskRef>> {
    let mut found = BTreeMap::new();
    let keys = ids
        .into_iter()
        .map(|id| (false, id))
        .chain(codes.into_iter().map(|code| (true, code)));
    for (by_code, key) in keys {
        if let Some(task) = read_ref(db, team, by_code, &key)?.filter(|t| ended(&t.status)) {
            found.insert(task.id.clone(), task);
        }
    }
    Ok(found.into_values().collect())
}

/// 一項任務的內容指紋：整份檢視的雜湊，任何一個欄位（包含讀取時才算的）改了都不同。
fn fingerprint(view: &Value) -> String {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    hasher.write(view.to_string().as_bytes());
    format!("{:010x}", hasher.finish() & 0xff_ffff_ffff)
}

/// 任務的版本標記，頁面原樣帶回、不解讀：`<啟動編號>-<編號>.<指紋>,…`；放不下時是 `<啟動編號>=<整體雜湊>`。
#[derive(Debug, PartialEq, Eq)]
enum Rev<'a> {
    /// 逐項的指紋。`current` 是這次啟動給的；上一次啟動給的只用來認出頁面手上有哪些任務。
    Items {
        current: bool,
        items: HashMap<&'a str, &'a str>,
    },
    Whole {
        current: bool,
        hash: &'a str,
    },
}

fn rev_of(boot: &str, prints: &[(String, String)]) -> String {
    let plain = |code: &str| {
        !code.is_empty()
            && code
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
    };
    let unique: HashSet<&str> = prints.iter().map(|(code, _)| code.as_str()).collect();
    if prints.len() <= REV_ITEMS_MAX
        && unique.len() == prints.len()
        && prints.iter().all(|(code, _)| plain(code))
    {
        let items: Vec<String> = prints
            .iter()
            .map(|(c, hash)| format!("{c}.{hash}"))
            .collect();
        return format!("{boot}-{}", items.join(","));
    }
    format!("{boot}={}", fingerprint(&json!(prints)))
}

/// 認不得的標記是 `None`（照沒帶處理，回全量）。
fn parse_rev<'a>(boot: &str, raw: &'a str) -> Option<Rev<'a>> {
    let at = raw.find(['-', '='])?;
    let current = &raw[..at] == boot;
    let body = &raw[at + 1..];
    if raw.as_bytes()[at] == b'=' {
        return Some(Rev::Whole {
            current,
            hash: body,
        });
    }
    let items = body
        .split(',')
        .filter(|item| !item.is_empty())
        .map(|item| item.split_once('.'))
        .collect::<Option<HashMap<_, _>>>()?;
    Some(Rev::Items { current, items })
}

/// 照頁面帶來的標記挑出要回的任務。
#[derive(Debug, PartialEq, Eq)]
struct Delta {
    /// 這次只含有變動的；`false` 時 `send` 是全部，頁面整份取代。
    delta: bool,
    /// `prints` 裡要回的位置。
    send: Vec<usize>,
    /// 頁面手上有、但已不在未結束清單的任務編號。
    gone: Vec<String>,
}

fn delta_of(boot: &str, known: Option<&str>, prints: &[(String, String)]) -> Delta {
    let full = |gone| Delta {
        delta: false,
        send: (0..prints.len()).collect(),
        gone,
    };
    match known.and_then(|raw| parse_rev(boot, raw)) {
        None => full(Vec::new()),
        Some(Rev::Whole { current, hash }) => {
            let same = current
                && rev_of(boot, prints)
                    .split_once('=')
                    .is_some_and(|(_, now)| now == hash);
            if !same {
                return full(Vec::new());
            }
            Delta {
                delta: true,
                send: Vec::new(),
                gone: Vec::new(),
            }
        }
        Some(Rev::Items { current, items }) => {
            let open: HashSet<&str> = prints.iter().map(|(code, _)| code.as_str()).collect();
            let mut gone: Vec<String> = items
                .keys()
                .filter(|code| !open.contains(*code))
                .take(REV_ITEMS_MAX)
                .map(|code| code.to_string())
                .collect();
            gone.sort();
            if !current {
                return full(gone);
            }
            Delta {
                delta: true,
                send: prints
                    .iter()
                    .enumerate()
                    .filter(|(_, (code, hash))| items.get(code.as_str()) != Some(&hash.as_str()))
                    .map(|(index, _)| index)
                    .collect(),
                gone,
            }
        }
    }
}

/// 開放批次的進度（不含已取消）：任務清單的「本批」照它寫，頁面手上沒有那一批已完成的任務。
fn batch_progress(db: &Connection, team: &str, batches: &[dashboard::TeamBatch]) -> Result<Value> {
    let mut out = serde_json::Map::new();
    let mut stmt = db.prepare_cached(
        "SELECT COALESCE(SUM(status='done'),0), COALESCE(SUM(status<>'cancelled'),0)
         FROM team_tasks WHERE team_id=?1 AND batch_id=?2",
    )?;
    for batch in batches {
        let (done, total): (usize, usize) = stmt.query_row([team, batch.id.as_str()], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })?;
        out.insert(batch.id.clone(), json!({"done": done, "total": total}));
    }
    Ok(Value::Object(out))
}

/// 精簡的團隊摘要：成員不帶角色說明全文與評語，只留第一行預覽，並標明省略；要全文走
/// `GET /teams/{id}/members/{session_id}` 與 `GET /teams/{id}/reviews`。
pub(super) fn slim_summary(summary: &TeamSummary) -> Result<Value> {
    let mut value = serde_json::to_value(summary)?;
    value["slim"] = json!(true);
    for member in value["members"].as_array_mut().into_iter().flatten() {
        let Some(object) = member.as_object_mut() else {
            continue;
        };
        let prompt = object.remove("rolePrompt");
        let preview = prompt
            .as_ref()
            .and_then(Value::as_str)
            .and_then(|text| text.lines().map(str::trim).find(|line| !line.is_empty()))
            .map(|line| line.chars().take(ROLE_PREVIEW_MAX).collect::<String>());
        object.insert("rolePromptOmitted".into(), json!(true));
        object.insert("rolePromptPreview".into(), json!(preview));
        // 內容的指紋：編輯頁開著時，照它看出別處改過說明，再讀一次全文。
        let rev = prompt.filter(|text| !text.is_null());
        object.insert("rolePromptRev".into(), json!(rev.as_ref().map(fingerprint)));
        if let Some(review) = object
            .get_mut("latestReview")
            .and_then(Value::as_object_mut)
        {
            review.remove("comment");
            review.insert("commentOmitted".into(), json!(true));
        }
    }
    Ok(value)
}

/// 團隊詳情的回應。
#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(super) enum Reply {
    /// 精簡的詳情，或只有事件的一頁。
    Slim(Value),
    /// 給還沒表示支援精簡的頁面。
    Full(Box<TeamDetail>),
}

pub(super) fn reply(state: &AppState, team: TeamRecord, query: &DetailQuery) -> Result<Reply> {
    let window = EventWindow::of(query);
    if flag(&query.events_only) {
        return Ok(Reply::Slim(events_only(state, &team, window, query)?));
    }
    if flag(&query.slim) {
        let known = query.tasks_rev.as_deref();
        return Ok(Reply::Slim(slim_detail(state, team, window, &BOOT, known)?));
    }
    Ok(Reply::Full(Box::new(build_detail(state, team, window)?)))
}

/// 只要這一頁事件：成員會話頁只看使用者的訊息，往前翻頁時摘要與任務也沒有變。
fn events_only(
    state: &AppState,
    team: &TeamRecord,
    window: EventWindow,
    query: &DetailQuery,
) -> Result<Value> {
    let kind = query.kind.as_deref().filter(|kind| !kind.is_empty());
    // 序號先讀：只看某一種事件的頁面拿它當「已看到哪裡」，後讀的話讀取途中才寫入的那一則會被略過。
    let last_seq = last_event_seq(&state.store, &team.id)?;
    let page = load_event_page_of(&state.store, &team.id, window, EVENT_PAGE, kind)?;
    let refs = {
        let db = state.store.0.lock().unwrap();
        read_refs(&db, &team.id, mentioned(&page.events), Vec::new())?
    };
    Ok(json!({
        "id": team.id,
        "lastSeq": last_seq,
        "events": page.events,
        "taskRefs": refs,
        "hasOlder": page.has_older,
        "hasMore": page.has_more,
    }))
}

/// 精簡的詳情。`boot` 做成參數，測試才能模擬重新啟動。
fn slim_detail(
    state: &AppState,
    team: TeamRecord,
    window: EventWindow,
    boot: &str,
    known: Option<&str>,
) -> Result<Value> {
    // 事件先讀：讀完之後才發生的變動，`lastSeq` 會比這一頁最後一筆大，頁面知道還要再讀一次；反過來讀時，
    // 頁面會拿到新的事件配舊的任務，而且以為自己是最新的。
    let limit = match window {
        EventWindow::Latest => FIRST_EVENT_PAGE,
        _ => EVENT_PAGE,
    };
    let page = load_event_page(&state.store, &team.id, window, limit)?;
    let snapshot = TaskSnapshot::load(&state.store, &team.id, TaskScope::Open)?;
    let summary = summary_from_tasks(state, team.clone(), &snapshot)?;
    let open: Vec<TeamTask> = snapshot
        .tasks
        .iter()
        .filter(|task| !ended(&task.status))
        .cloned()
        .collect();
    let mut views = task_views(
        state,
        &team,
        &summary.effective_rules.heartbeat,
        &snapshot.attention,
        &open,
    )?;
    let (requirements, batches) = {
        let db = state.store.0.lock().unwrap();
        let requirements = open
            .iter()
            .map(|task| effective_requirement(&db, &team.id, task))
            .collect::<Result<Vec<_>>>()?;
        (
            requirements,
            batch_progress(&db, &team.id, &snapshot.batches)?,
        )
    };
    for (view, requirement) in views.iter_mut().zip(requirements) {
        view["effectiveRequirementId"] = json!(requirement);
    }
    let prints: Vec<(String, String)> = open
        .iter()
        .zip(&views)
        .map(|(task, view)| (task.code.clone(), fingerprint(view)))
        .collect();
    let delta = delta_of(boot, known, &prints);
    let refs = {
        let mut ids = mentioned(&page.events);
        ids.extend(summary.members.iter().filter_map(|m| m.task_id.clone()));
        for task in &open {
            ids.remove(&task.id);
        }
        let db = state.store.0.lock().unwrap();
        read_refs(&db, &team.id, ids, delta.gone)?
    };
    let mut value = slim_summary(&summary)?;
    value["tasksDelta"] = json!(delta.delta);
    value["tasksRev"] = json!(rev_of(boot, &prints));
    value["taskIds"] = open.iter().map(|task| json!(task.id)).collect();
    value["tasks"] = delta.send.iter().map(|&i| views[i].take()).collect();
    value["taskRefs"] = serde_json::to_value(refs)?;
    value["endedCounts"] = json!({
        "done": snapshot.counts.done,
        "cancelled": snapshot.counts.cancelled,
    });
    value["batchTasks"] = batches;
    value["events"] = serde_json::to_value(page.events)?;
    value["hasOlder"] = json!(page.has_older);
    value["hasMore"] = json!(page.has_more);
    Ok(value)
}

// ---------------------------------------------------------------------------------------------------------------------
// 不常用的資料：頁面要用時才讀

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TasksQuery {
    /// `done` 或 `cancelled`；沒給時兩種都要。
    #[serde(default)]
    status: Option<String>,
    #[serde(default)]
    batch: Option<String>,
    /// 屬於這個需求的（自己標的，或所屬批次的）。
    #[serde(default)]
    requirement: Option<String>,
    /// 編號、名稱、批次或負責成員含有這段文字（不分大小寫）。
    #[serde(default)]
    q: Option<String>,
    /// `exclude`：不含開放批次的任務，它們已列在「本批」。
    #[serde(default)]
    open_batches: Option<String>,
    /// 上一頁回的 `next`。
    #[serde(default)]
    before: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
}

/// 已結束的任務，由新到舊一頁一頁讀。
pub(super) async fn ended_tasks(
    State(state): State<Arc<AppState>>,
    Path(team): Path<String>,
    Query(query): Query<TasksQuery>,
) -> ApiResult<Json<Value>> {
    let page = blocking(move || {
        let Some(team) = load_team(&state.store, &team)? else {
            return Ok(None);
        };
        ended_page(&state, &team, &query).map(Some)
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(page))
}

fn ended_page(state: &AppState, team: &TeamRecord, query: &TasksQuery) -> Result<Value> {
    let given = |value: &Option<String>| trimmed(value).map(str::to_string);
    let status = given(&query.status);
    if status.as_deref().is_some_and(|status| !ended(status)) {
        bail!("任务状态只能是 done 或 cancelled");
    }
    let before = match trimmed(&query.before) {
        None => None,
        Some(raw) => Some(
            raw.split_once('-')
                .and_then(|(at, row)| Some((at.parse::<i64>().ok()?, row.parse::<i64>().ok()?)))
                .context("翻页位置无效，请刷新后重试")?,
        ),
    };
    let limit = query.limit.unwrap_or(TASK_PAGE).clamp(1, TASK_PAGE_MAX);
    // SQLite 的 `lower` 只處理英文字母，這裡也只轉英文字母，兩邊才對得上。
    let needle = given(&query.q).map(|q| q.to_ascii_lowercase());
    let (batch, requirement) = (given(&query.batch), given(&query.requirement));
    let exclude_open = query.open_batches.as_deref() == Some("exclude");
    let from = "FROM team_tasks t
         LEFT JOIN team_batches b ON b.team_id=t.team_id AND b.id=t.batch_id
         LEFT JOIN team_members m ON m.team_id=t.team_id AND m.session_id=t.assignee_session_id
         WHERE t.team_id=?1 AND t.status IN ('done','cancelled')
           AND (?2 IS NULL OR t.status=?2)
           AND (?3 IS NULL OR t.batch_id=?3 COLLATE NOCASE)
           AND (?4 IS NULL OR COALESCE(NULLIF(TRIM(t.requirement_id),''), b.requirement_id)=?4 COLLATE NOCASE)
           AND (?5 IS NULL OR instr(lower(t.code),?5)>0 OR instr(lower(t.title),?5)>0
                OR instr(lower(t.batch_id),?5)>0 OR instr(lower(b.title),?5)>0
                OR instr(lower(m.display_name),?5)>0)
           AND (?6=0 OR b.status IS NULL OR b.status NOT IN ('running','integrating'))";
    let db = state.store.0.lock().unwrap();
    let total: usize = db
        .prepare_cached(&format!("SELECT COUNT(*) {from}"))?
        .query_row(
            params![team.id, status, batch, requirement, needle, exclude_open],
            |row| row.get(0),
        )?;
    // 先挑出這一頁的列，再讀內容：排序時不必帶著整列。
    let keys = db
        .prepare_cached(&format!(
            "SELECT t.created_at, t.rowid {from}
               AND (?7 IS NULL OR t.created_at<?7 OR (t.created_at=?7 AND t.rowid<?8))
             ORDER BY t.created_at DESC, t.rowid DESC LIMIT ?9"
        ))?
        .query_map(
            params![
                team.id,
                status,
                batch,
                requirement,
                needle,
                exclude_open,
                before.map(|(at, _)| at),
                before.map(|(_, row)| row),
                (limit + 1) as i64
            ],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
        )?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    // 多讀一筆：讀得到就是還有下一頁。
    let next = (keys.len() > limit).then(|| format!("{}-{}", keys[limit - 1].0, keys[limit - 1].1));
    let mut tasks = Vec::with_capacity(limit);
    {
        let mut stmt = db.prepare_cached(&format!(
            "SELECT {TASK_COLUMNS_LIGHT} FROM team_tasks WHERE rowid=?1"
        ))?;
        for (_, row) in keys.iter().take(limit) {
            let mut task = stmt.query_row([row], task_of)?;
            task.latest_review_result = dashboard::latest_task_review(&db, &team.id, &task.id)?;
            tasks.push(task);
        }
    }
    let wanted: HashSet<&str> = tasks.iter().filter_map(|t| trimmed(&t.batch_id)).collect();
    let batches: Vec<_> = if wanted.is_empty() {
        Vec::new()
    } else {
        dashboard::read_batches(&db, &team.id)?
            .into_iter()
            .filter(|batch| wanted.contains(batch.id.as_str()))
            .collect()
    };
    drop(db);
    // 已結束的任務沒有看守異常，也不讀交接檔。
    let views = task_views(
        state,
        team,
        &rules::HeartbeatRules::default(),
        &HashMap::new(),
        &tasks,
    )?;
    Ok(json!({"tasks": views, "batches": batches, "total": total, "next": next}))
}

/// 單一任務的完整內容，含派工全文。
pub(super) async fn task_detail(
    State(state): State<Arc<AppState>>,
    Path((team, id)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    let task = blocking(move || {
        let Some(team) = load_team(&state.store, &team)? else {
            return Ok(None);
        };
        let (task, attention, requirement) = {
            let db = state.store.0.lock().unwrap();
            let task = read_task_by_id(&db, &team.id, &id)?;
            let Some(mut task) = task else {
                return Ok(None);
            };
            task.latest_review_result = dashboard::latest_task_review(&db, &team.id, &task.id)?;
            let requirement = effective_requirement(&db, &team.id, &task)?;
            (task, watchdog::active(&db, &team.id)?, requirement)
        };
        let stored = rules::load(&state.store, &team.id)?;
        let rules = effective_rules(&state.store, &team, &stored.rules).heartbeat;
        let mut view = task_views(&state, &team, &rules, &attention, &[task])?.remove(0);
        view["effectiveRequirementId"] = json!(requirement);
        Ok(Some(view))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "未找到团队或任务".into()))?;
    Ok(Json(json!({ "task": task })))
}

/// 成員的角色說明全文與最近一則評價（含評語）：打開成員詳情或編輯角色說明時才讀。
pub(super) async fn member_profile(
    State(state): State<Arc<AppState>>,
    Path((team, session)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    let profile = blocking(move || {
        let member = load_members(&state.store, &team)?
            .into_iter()
            .find(|member| member.session_id == session);
        let Some(member) = member else {
            return Ok(None);
        };
        let review = reviews::member_summaries(&state.store, &team)?
            .remove(&member.session_id)
            .and_then(|reviews| reviews.latest_review);
        Ok(Some(json!({
            "sessionId": member.session_id,
            "displayName": member.display_name,
            "rolePrompt": member.role_prompt,
            "latestReview": review,
        })))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "未找到该成员".into()))?;
    Ok(Json(profile))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, session_info, task as sample_task, team};

    struct Fixture {
        dir: tempfile::TempDir,
        state: Arc<AppState>,
        team: TeamRecord,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            self.state.sessions.shutdown();
        }
    }

    impl Fixture {
        /// 一個有兩位成員的團隊；成員的工作目錄是暫存目錄裡的 `project`，規則要讀交接檔。
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let state = AppState::for_test(dir.path());
            let project_dir = dir.path().join("project");
            std::fs::create_dir_all(project_dir.join("handoff")).unwrap();
            let project = state
                .store
                .add_project("项目", project_dir.to_str().unwrap())
                .unwrap();
            let mut team = team(&Uuid::new_v4().to_string());
            team.project_id = project.id;
            insert_team(&state.store, &team).unwrap();
            for (index, id) in ["s-1", "s-2"].iter().enumerate() {
                let mut member = sample_member(
                    &team.id,
                    id,
                    &format!("成员{id}"),
                    "member",
                    false,
                    index as i64,
                );
                member.role_prompt = Some(format!("\n  负责 {id}  \n第二行说明"));
                insert_member(&state.store, &member).unwrap();
                let mut info = session_info(id, None, 1000);
                info.project_id = team.project_id.clone();
                info.directory = Some(project_dir.to_string_lossy().into_owned());
                info.status = "ended".into();
                state.store.save_session(&info).unwrap();
            }
            let fixture = Self { dir, state, team };
            fixture.sql(
                "UPDATE teams SET rules_json=?2 WHERE id=?1",
                &[&json!({"heartbeat": {"handoffPath": "handoff/{task}.md"}}).to_string()],
            );
            fixture
        }

        fn sql(&self, sql: &str, rest: &[&dyn rusqlite::ToSql]) {
            let mut args: Vec<&dyn rusqlite::ToSql> = vec![&self.team.id];
            args.extend(rest);
            self.state
                .store
                .0
                .lock()
                .unwrap()
                .execute(sql, args.as_slice())
                .unwrap();
        }

        fn add(&self, code: &str, status: &str, at: u64, change: impl FnOnce(&mut TeamTask)) {
            let mut task = sample_task(&self.team.id, &format!("id-{code}"), "s-1", status);
            task.code = code.into();
            task.title = format!("任务 {code}");
            task.prompt = Some(format!("{code} 的派工全文"));
            task.created_at = at;
            task.updated_at = at;
            change(&mut task);
            insert_task(&self.state.store, &task).unwrap();
        }

        fn read(&self, window: EventWindow, rev: Option<&str>) -> Value {
            slim_detail(&self.state, self.team.clone(), window, "boot", rev).unwrap()
        }

        fn full(&self) -> Value {
            serde_json::to_value(
                build_detail(&self.state, self.team.clone(), EventWindow::Latest).unwrap(),
            )
            .unwrap()
        }

        fn ended(&self, query: TasksQuery) -> Value {
            ended_page(&self.state, &self.team, &query).unwrap()
        }
    }

    fn codes(value: &Value) -> Vec<&str> {
        let list = value.as_array().unwrap();
        list.iter().map(|t| t["code"].as_str().unwrap()).collect()
    }

    fn rev(value: &Value) -> String {
        value["tasksRev"].as_str().unwrap().to_string()
    }

    #[test]
    fn slim_pages_get_open_items_and_older_pages_still_get_everything() {
        let f = Fixture::new();
        f.sql("INSERT INTO team_requirements(team_id,id,title,quote,status,created_at,updated_at) VALUES(?1,'R1','旧需求','原话','done',1,1),(?1,'R2','新需求','原话','open',2,2)", &[]);
        f.sql("INSERT INTO team_batches(team_id,id,requirement_id,title,status,started_at,updated_at) VALUES(?1,'B1','R1','旧批次','merged',1,1),(?1,'B2','R2','新批次','running',2,2)", &[]);
        f.sql("INSERT INTO team_reviews(id,team_id,member_session_id,reviewer_session_id,score,comment,created_at) VALUES('r',?1,'s-1','s-2',88,'评语全文',5)", &[]);
        f.add("T1", "done", 1, |t| t.batch_id = Some("B1".into()));
        f.add("T2", "cancelled", 2, |t| t.batch_id = Some("B2".into()));
        f.add("T3", "done", 3, |t| t.batch_id = Some("B2".into()));
        f.add("T4", "running", 4, |t| t.batch_id = Some("B2".into()));
        f.add("T5", "blocked", 5, |t| t.assignee_session_id = None);

        let slim = f.read(EventWindow::Latest, None);
        assert_eq!(codes(&slim["tasks"]), ["T4", "T5"]);
        assert_eq!(slim["taskIds"], json!(["id-T4", "id-T5"]));
        assert_eq!(
            (&slim["slim"], &slim["tasksDelta"]),
            (&json!(true), &json!(false))
        );
        assert_eq!(slim["endedCounts"], json!({"done": 2, "cancelled": 1}));
        assert_eq!(slim["batchTasks"], json!({"B2": {"done": 1, "total": 2}}));
        assert_eq!(
            (&slim["stats"]["totalTasks"], &slim["stats"]["doneTasks"]),
            (&json!(4), &json!(2))
        );
        assert_eq!(slim["requirements"].as_array().unwrap().len(), 1);
        assert_eq!(slim["batches"][0]["id"], "B2");
        assert!(slim["tasks"][0].get("prompt").is_none());
        let member = &slim["members"][0];
        assert_eq!(member["rolePromptPreview"], "负责 s-1");
        assert_eq!(member["rolePromptOmitted"], json!(true));
        let prompt_rev = member["rolePromptRev"].clone();
        assert!(prompt_rev.is_string() && prompt_rev != slim["members"][1]["rolePromptRev"]);
        assert!(member.get("rolePrompt").is_none());
        assert_eq!(member["latestReview"]["score"], 88);
        assert_eq!(member["latestReview"]["commentOmitted"], json!(true));
        assert!(member["latestReview"].get("comment").is_none());

        let full = f.full();
        assert_eq!(codes(&full["tasks"]), ["T1", "T2", "T3", "T4", "T5"]);
        assert_eq!(full["requirements"][0]["quote"], "原话");
        assert_eq!(full["batches"].as_array().unwrap().len(), 2);
        assert_eq!(
            full["members"][0]["rolePrompt"],
            "\n  负责 s-1  \n第二行说明"
        );
        assert_eq!(full["members"][0]["latestReview"]["comment"], "评语全文");
        for key in ["slim", "tasksRev", "taskRefs", "taskIds"] {
            assert!(full.get(key).is_none(), "{key}");
        }
        assert!(full["tasks"][0].get("prompt").is_none());
        // 兩種讀取範圍算出的摘要相同（修訂號是全程序共用的，不比）。
        let mut open =
            serde_json::to_value(build_summary(&f.state, f.team.clone()).unwrap()).unwrap();
        for key in [
            "tasks",
            "events",
            "hasOlder",
            "hasMore",
            "requirements",
            "batches",
        ] {
            open.as_object_mut().unwrap().remove(key);
        }
        for (key, value) in open.as_object().unwrap() {
            if key != "revision" {
                assert_eq!(&full[key], value, "{key}");
            }
        }
    }

    #[test]
    fn every_kind_of_change_is_sent_even_when_updated_at_stays_the_same() {
        let fixture = Fixture::new();
        let f = &fixture;
        f.sql("INSERT INTO team_batches(team_id,id,requirement_id,title,status,started_at,updated_at) VALUES(?1,'B1','R1','批次','merged',1,1)", &[]);
        f.add("T1", "done", 1, |_| {});
        f.add("T2", "running", 2, |t| t.rework_of = Some("t1".into()));
        f.add("T3", "running", 3, |t| {
            t.assignee_session_id = Some("s-2".into())
        });
        let store = &f.state.store;
        f.sql("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at) VALUES('a-2',?1,'id-T2','s-1','q','assign','',1)", &[]);

        let mut known = rev(&f.read(EventWindow::Latest, None));
        type Change<'a> = (
            &'static str,
            Box<dyn Fn() + 'a>,
            Box<dyn Fn(&Value) -> bool>,
        );
        let mut changes: Vec<Change> = Vec::new();
        let set = |sql: &'static str| -> Box<dyn Fn() + '_> {
            Box::new(move || {
                f.sql(
                    &format!("UPDATE team_tasks SET {sql} WHERE team_id=?1 AND id='id-T2'"),
                    &[],
                )
            })
        };
        changes.push((
            "狀態",
            set("status='blocked'"),
            Box::new(|t| t["status"] == "blocked"),
        ));
        changes.push((
            "標題",
            set("title='新标题'"),
            Box::new(|t| t["title"] == "新标题"),
        ));
        changes.push((
            "負責人",
            set("assignee_session_id='s-2'"),
            Box::new(|t| t["assigneeSessionId"] == "s-2"),
        ));
        changes.push((
            "改回負責人",
            set("assignee_session_id='s-1', status='running'"),
            Box::new(|t| t["assigneeSessionId"] == "s-1"),
        ));
        changes.push((
            "送達",
            set("delivered_at=9"),
            Box::new(|t| t["deliveredAt"] == 9),
        ));
        changes.push((
            "等待原因",
            set("wait_reason='等待资源：额度'"),
            Box::new(|t| t["waitReason"] == "等待资源：额度"),
        ));
        changes.push((
            "恢復中途通知",
            set("notify_progress=1"),
            Box::new(|t| t["notifyProgress"] == true),
        ));
        changes.push((
            "來源任務改屬批次，需求跟著變",
            Box::new(|| {
                f.sql(
                    "UPDATE team_tasks SET batch_id='B1' WHERE team_id=?1 AND id='id-T1'",
                    &[],
                )
            }),
            Box::new(|t| t["effectiveRequirementId"] == "R1"),
        ));
        changes.push((
            "改屬需求",
            set("requirement_id='R9'"),
            Box::new(|t| t["requirementId"] == "R9" && t["effectiveRequirementId"] == "R9"),
        ));
        changes.push((
            "改屬批次",
            set("batch_id='B1'"),
            Box::new(|t| t["batchId"] == "B1"),
        ));
        changes.push((
            "看守異常",
            Box::new(|| {
                f.sql("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES('i',?1,'id-T2','a-2','noProgress',1,?2)", &[&json!({"id":"i","taskId":"id-T2","attemptId":"a-2","sessionId":"s-1","kind":"noProgress","since":1,"lastProgressAt":null,"evidenceLevel":"unknown","deliveryState":"none","reason":"无进展","actions":[],"approvalId":null,"replyKey":null}).to_string()])
            }),
            Box::new(|t| t["attention"]["kind"] == "noProgress")));
        changes.push((
            "看守異常解除",
            Box::new(|| {
                f.sql(
                    "UPDATE team_watchdog_incidents SET resolved_at=2 WHERE team_id=?1",
                    &[],
                )
            }),
            Box::new(|t| t["attention"].is_null()),
        ));
        changes.push((
            "驗收輪數",
            Box::new(|| {
                f.sql("INSERT INTO team_notice_round_receipts(team_id,task_id,cycle_id,queue_id,conclusion_key,delivered_at) VALUES(?1,'id-T2','a-2','q1','k',1)", &[])
            }),
            Box::new(|t| t["noticeRounds"]["used"] == 1)));
        for (index, text) in ["第一次进度", "第二次进度"].into_iter().enumerate() {
            changes.push((
                "進度",
                Box::new(move || {
                    let mut db = store.0.lock().unwrap();
                    let tx = db.transaction().unwrap();
                    let mut task = sample_task(&f.team.id, "id-T2", "s-1", "running");
                    task.code = "T2".into();
                    heartbeat::replace_task_progress_event(
                        &tx,
                        &f.team.id,
                        "s-1",
                        &task,
                        text,
                        &json!({}),
                        true,
                    )
                    .unwrap();
                    // 時間相同也要看得出是新的一則。
                    tx.execute("UPDATE team_events SET created_at=7", [])
                        .unwrap();
                    tx.commit().unwrap();
                }),
                Box::new(move |t| {
                    t["latestProgress"]["text"] == ["第一次进度", "第二次进度"][index]
                }),
            ));
        }
        changes.push((
            "交接檔",
            Box::new(|| {
                std::fs::write(
                    f.dir.path().join("project/handoff/T2.md"),
                    "# 交接第一行\n内容\n",
                )
                .unwrap()
            }),
            Box::new(|t| t["handoff"].to_string().contains("交接第一行")),
        ));
        for (id, must) in [("v1", 2), ("v2", 0)] {
            changes.push((
                "審查結果",
                Box::new(move || {
                    f.sql("INSERT INTO team_task_reviews(id,team_id,task_id,must_count,should_count,optional_count,verdict,created_at) VALUES(?2,?1,'id-T2',?3,0,0,'x',7)", &[&id, &must])
                }),
                Box::new(move |t| t["latestReviewResult"]["must"] == must)));
        }
        for (name, apply, seen) in &changes {
            apply();
            let next = f.read(EventWindow::Latest, Some(&known));
            assert_eq!(next["tasksDelta"], json!(true), "{name}");
            assert_eq!(codes(&next["tasks"]), ["T2"], "{name}");
            assert!(seen(&next["tasks"][0]), "{name}：{}", next["tasks"][0]);
            assert_eq!(next["tasks"][0]["updatedAt"], 2, "{name}");
            assert_eq!(next["taskIds"], json!(["id-T2", "id-T3"]), "{name}");
            known = rev(&next);
            let again = f.read(EventWindow::Latest, Some(&known));
            assert_eq!(
                codes(&again["tasks"]),
                Vec::<&str>::new(),
                "{name}：沒有再變"
            );
            assert_eq!(rev(&again), known, "{name}");
        }
    }

    #[test]
    fn finished_tasks_leave_with_a_reference_and_new_ones_arrive() {
        let f = Fixture::new();
        f.add("T1", "running", 1, |_| {});
        f.add("T2", "running", 2, |t| {
            t.assignee_session_id = Some("s-2".into())
        });
        let known = rev(&f.read(EventWindow::Latest, None));
        f.sql("UPDATE team_tasks SET status='done', finished_at=9, delivered_at=3 WHERE team_id=?1 AND id='id-T1'", &[]);
        f.add("T3", "pending", 3, |_| {});
        let next = f.read(EventWindow::After(0), Some(&known));
        assert_eq!(next["taskIds"], json!(["id-T2", "id-T3"]));
        assert_eq!(codes(&next["tasks"]), ["T3"]);
        assert_eq!(
            next["taskRefs"],
            json!([{"id":"id-T1","code":"T1","title":"任务 T1","status":"done","assigneeSessionId":"s-1",
                "createdAt":1,"updatedAt":1,"deliveredAt":3,"finishedAt":9}])
        );
        assert_eq!(next["endedCounts"]["done"], 1);
        // 重新打開（重試）：回到未結束清單，不再列在對照。
        let known = rev(&next);
        f.sql("UPDATE team_tasks SET status='running', finished_at=NULL WHERE team_id=?1 AND id='id-T1'", &[]);
        let next = f.read(EventWindow::Latest, Some(&known));
        assert_eq!(codes(&next["tasks"]), ["T1"]);
        assert_eq!(next["taskIds"], json!(["id-T1", "id-T2", "id-T3"]));
        assert_eq!(next["taskRefs"], json!([]));
    }

    #[test]
    fn restarts_and_unknown_marks_fall_back_to_everything() {
        let f = Fixture::new();
        f.add("T1", "running", 1, |_| {});
        f.add("T2", "running", 2, |_| {});
        let first = f.read(EventWindow::Latest, None);
        let known = rev(&first);
        f.sql(
            "UPDATE team_tasks SET status='done' WHERE team_id=?1 AND id='id-T1'",
            &[],
        );
        let restarted = slim_detail(
            &f.state,
            f.team.clone(),
            EventWindow::Latest,
            "other",
            Some(&known),
        )
        .unwrap();
        assert_eq!(restarted["tasksDelta"], json!(false));
        assert_eq!(codes(&restarted["tasks"]), ["T2"]);
        // 重新啟動期間結束的任務仍附上對照。
        assert_eq!(codes(&restarted["taskRefs"]), ["T1"]);
        for unknown in ["", "x", "boot", "boot-T2", "boot-T2.1,,x", "boot=1"] {
            let reply = f.read(EventWindow::Latest, Some(unknown));
            assert_eq!(reply["tasksDelta"], json!(false), "{unknown}");
            assert_eq!(codes(&reply["tasks"]), ["T2"], "{unknown}");
        }
    }

    #[test]
    fn marks_switch_to_one_hash_when_items_cannot_be_listed() {
        let prints = |codes: &[&str]| -> Vec<(String, String)> {
            codes
                .iter()
                .map(|c| (c.to_string(), "aa".to_string()))
                .collect()
        };
        assert_eq!(rev_of("b", &[]), "b-");
        assert_eq!(rev_of("b", &prints(&["T1", "T2"])), "b-T1.aa,T2.aa");
        let empty = delta_of("b", Some("b-"), &prints(&["T1"]));
        assert_eq!((empty.delta, empty.send), (true, vec![0]));
        let many: Vec<String> = (0..=REV_ITEMS_MAX).map(|n| format!("T{n}")).collect();
        for list in [
            vec!["T1", "T1"],
            vec!["甲"],
            vec!["a.b"],
            many.iter().map(String::as_str).collect(),
        ] {
            let mut items = prints(&list);
            let mark = rev_of("b", &items);
            assert!(mark.starts_with("b=") && mark.len() < 40, "{mark}");
            let same = delta_of("b", Some(&mark), &items);
            assert_eq!((same.delta, same.send.len()), (true, 0));
            items[0].1 = "bb".into();
            let changed = delta_of("b", Some(&mark), &items);
            assert_eq!((changed.delta, changed.send.len()), (false, items.len()));
            assert!(!delta_of("c", Some(&mark), &items).delta);
        }
    }

    #[test]
    fn events_bring_names_of_the_ended_tasks_they_mention() {
        let f = Fixture::new();
        for (index, code) in ["T1", "T2", "T3", "T4", "T5"].into_iter().enumerate() {
            f.add(code, "done", index as u64 + 1, |t| {
                t.assignee_session_id = None
            });
        }
        f.add("T6", "running", 9, |_| {});
        let store = &f.state.store;
        append_event(
            store,
            &f.team.id,
            "member_update",
            Some("s-1"),
            Some("id-T1"),
            json!({"text":"a"}),
        )
        .unwrap();
        append_event(
            store,
            &f.team.id,
            "user_msg",
            None,
            None,
            json!({"text":"b","taskId":"id-T2"}),
        )
        .unwrap();
        append_event(
            store,
            &f.team.id,
            "system",
            None,
            Some("id-T6"),
            json!({"entries":[{"taskId":"id-T3"},{"taskId":"没有"}]}),
        )
        .unwrap();
        let seq = append_event(
            store,
            &f.team.id,
            "reply",
            Some("s-1"),
            None,
            json!({"workTaskId":"id-T4"}),
        )
        .unwrap()
        .seq;
        let slim = f.read(EventWindow::Latest, None);
        assert_eq!(codes(&slim["taskRefs"]), ["T1", "T2", "T3", "T4"]);
        // 增量讀取只附這一頁事件提到的。
        let slim = f.read(EventWindow::After(seq - 1), None);
        assert_eq!(codes(&slim["taskRefs"]), ["T4"]);

        let query = DetailQuery {
            events_only: Some("1".into()),
            kind: Some("user_msg".into()),
            ..Default::default()
        };
        let Reply::Slim(page) = reply(&f.state, f.team.clone(), &query).unwrap() else {
            panic!("應只回事件");
        };
        assert_eq!(page["events"].as_array().unwrap().len(), 1);
        assert_eq!(page["events"][0]["kind"], "user_msg");
        assert_eq!(page["lastSeq"], seq);
        assert_eq!(codes(&page["taskRefs"]), ["T2"]);
        assert!(page.get("members").is_none() && page.get("tasks").is_none());
    }

    #[test]
    fn the_first_page_of_events_is_shorter_and_older_ones_follow_without_gaps() {
        let f = Fixture::new();
        for n in 1..=300 {
            f.sql("INSERT INTO team_events(team_id,kind,payload_json,created_at) VALUES(?1,'system',?2,?3)", &[&json!({"text": format!("第 {n} 条")}).to_string(), &n]);
        }
        let seqs = |value: &Value| -> Vec<i64> {
            let list = value["events"].as_array().unwrap();
            list.iter().map(|e| e["seq"].as_i64().unwrap()).collect()
        };
        let first = f.read(EventWindow::Latest, None);
        let shown = seqs(&first);
        assert_eq!(shown.len(), FIRST_EVENT_PAGE);
        assert_eq!(first["lastSeq"].as_i64(), shown.last().copied());
        assert_eq!(
            (&first["hasOlder"], &first["hasMore"]),
            (&json!(true), &json!(false))
        );
        // 往前翻接著第一頁，離開很久再回來的增量一次仍給滿一頁。
        let query = DetailQuery::default();
        let older = events_only(&f.state, &f.team, EventWindow::Before(shown[0]), &query).unwrap();
        assert_eq!(seqs(&older).len(), 180);
        assert_eq!(seqs(&older).last().unwrap() + 1, shown[0]);
        assert_eq!(older["hasOlder"], json!(false));
        let newer = f.read(EventWindow::After(seqs(&older)[0]), None);
        assert_eq!(seqs(&newer).len(), EVENT_PAGE);
        assert_eq!(newer["hasMore"], json!(true));
    }

    #[test]
    fn a_member_waiting_for_review_still_resolves_its_last_task() {
        let f = Fixture::new();
        f.add("T1", "done", 1, |t| {
            t.delivered_at = Some(5);
            t.finished_at = Some(6);
        });
        f.add("T2", "done", 2, |t| t.delivered_at = Some(4));
        // 成員回報完成、統籌還沒驗收時，成員列仍寫著這一項（`turn_task`）。
        let seq = append_event(
            &f.state.store,
            &f.team.id,
            "task_done",
            Some("s-1"),
            Some("id-T1"),
            json!({}),
        )
        .unwrap()
        .seq;
        // 這一頁沒有提到它的事件，也要附上對照。
        let slim = f.read(EventWindow::After(seq), None);
        assert_eq!(slim["events"], json!([]));
        assert_eq!(slim["members"][0]["taskId"], "id-T1");
        assert_eq!(slim["tasks"], json!([]));
        assert_eq!(codes(&slim["taskRefs"]), ["T1"]);
        assert_eq!(f.full()["members"][0]["taskId"], "id-T1");
    }

    #[test]
    fn effective_requirement_follows_batches_and_rework_sources() {
        let f = Fixture::new();
        f.sql("INSERT INTO team_batches(team_id,id,requirement_id,title,status,started_at,updated_at) VALUES(?1,'B1',' R1 ','批次','merged',1,1),(?1,'B2',NULL,'批次','running',1,1)", &[]);
        f.add("T1", "done", 1, |t| t.batch_id = Some("b1".into()));
        f.add("T2", "done", 2, |t| t.rework_of = Some("T1".into()));
        f.add("T3", "running", 3, |t| t.rework_of = Some(" t2 ".into()));
        f.add("T4", "running", 4, |t| {
            t.rework_of = Some("T2".into());
            t.requirement_id = Some("R4".into());
        });
        f.add("T5", "running", 5, |t| t.batch_id = Some("B2".into()));
        // 互相指向時不可無限往回找。
        f.add("T6", "running", 6, |t| t.rework_of = Some("T7".into()));
        f.add("T7", "running", 7, |t| t.rework_of = Some("T6".into()));
        f.add("T8", "running", 8, |t| t.rework_of = Some("T404".into()));
        let slim = f.read(EventWindow::Latest, None);
        let found: Vec<_> = slim["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| {
                (
                    t["code"].as_str().unwrap(),
                    t["effectiveRequirementId"].as_str(),
                )
            })
            .collect();
        assert_eq!(
            found,
            [
                ("T3", Some("R1")),
                ("T4", Some("R4")),
                ("T5", None),
                ("T6", None),
                ("T7", None),
                ("T8", None)
            ]
        );
    }

    #[test]
    fn ended_tasks_page_without_gaps_and_can_be_searched() {
        let f = Fixture::new();
        f.sql("INSERT INTO team_batches(team_id,id,requirement_id,title,status,started_at,updated_at) VALUES(?1,'B1','R1','登录改版','merged',1,1),(?1,'B2','R2','首页','running',1,1)", &[]);
        // 建立時間都相同：翻頁要靠第二鍵才不會重複或漏掉。
        for n in 1..=120 {
            f.add(
                &format!("T{n}"),
                if n % 10 == 0 { "cancelled" } else { "done" },
                7,
                |t| {
                    t.batch_id = (n <= 5)
                        .then(|| "B1".into())
                        .or((n <= 8).then(|| "B2".into()));
                    t.requirement_id = (n == 9).then(|| "R1".into());
                    if n == 11 {
                        t.title = "修正 Login 页面".into();
                        t.assignee_session_id = Some("s-2".into());
                    }
                },
            );
        }
        f.add("T121", "running", 8, |_| {});
        let mut seen = Vec::new();
        let mut before = None;
        let mut pages = 0;
        loop {
            let page = f.ended(TasksQuery {
                before: before.clone(),
                ..Default::default()
            });
            assert_eq!(page["total"], 120);
            seen.extend(codes(&page["tasks"]).iter().map(|c| c.to_string()));
            pages += 1;
            match page["next"].as_str() {
                Some(next) => before = Some(next.to_string()),
                None => break,
            }
        }
        assert_eq!(pages, 3);
        assert_eq!(
            seen,
            (1..=120).rev().map(|n| format!("T{n}")).collect::<Vec<_>>()
        );

        let text = |value: &str| Some(value.to_string());
        let find = |query: TasksQuery| {
            let page = f.ended(query);
            let codes: Vec<String> = codes(&page["tasks"])
                .iter()
                .map(|c| c.to_string())
                .collect();
            assert_eq!(page["total"], codes.len());
            codes
        };
        assert_eq!(
            find(TasksQuery {
                q: text(" LOGIN "),
                ..Default::default()
            }),
            ["T11"]
        );
        assert_eq!(
            find(TasksQuery {
                q: text("成员s-2"),
                ..Default::default()
            }),
            ["T11"]
        );
        assert_eq!(
            find(TasksQuery {
                q: text("登录"),
                ..Default::default()
            }),
            ["T5", "T4", "T3", "T2", "T1"]
        );
        assert_eq!(
            find(TasksQuery {
                q: text("t12"),
                ..Default::default()
            }),
            ["T120", "T12"]
        );
        assert_eq!(
            find(TasksQuery {
                q: text("%"),
                ..Default::default()
            }),
            Vec::<String>::new()
        );
        assert_eq!(
            find(TasksQuery {
                batch: text("b2"),
                ..Default::default()
            }),
            ["T8", "T7", "T6"]
        );
        assert_eq!(
            find(TasksQuery {
                requirement: text("R1"),
                ..Default::default()
            }),
            ["T9", "T5", "T4", "T3", "T2", "T1"]
        );
        let cancelled = f.ended(TasksQuery {
            status: text("cancelled"),
            limit: Some(5),
            ..Default::default()
        });
        assert_eq!(cancelled["total"], 12);
        assert_eq!(
            codes(&cancelled["tasks"]),
            ["T120", "T110", "T100", "T90", "T80"]
        );
        let done = f.ended(TasksQuery {
            status: text("done"),
            open_batches: text("exclude"),
            ..Default::default()
        });
        assert_eq!(done["total"], 105);
        let batch = f.ended(TasksQuery {
            batch: text("B1"),
            ..Default::default()
        });
        assert_eq!(batch["batches"].as_array().unwrap().len(), 1);
        assert_eq!(batch["batches"][0]["title"], "登录改版");
        for bad in [
            TasksQuery {
                before: text("x"),
                ..Default::default()
            },
            TasksQuery {
                status: text("running"),
                ..Default::default()
            },
        ] {
            assert!(ended_page(&f.state, &f.team, &bad).is_err());
        }
    }

    #[test]
    fn reads_for_open_tasks_do_not_scan_finished_ones() {
        let f = Fixture::new();
        let db = f.state.store.0.lock().unwrap();
        let plan = |sql: &str| {
            let mut stmt = db.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
            let lines: Vec<String> = stmt
                .query_map([], |row| row.get(3))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            lines.join("；")
        };
        for (sql, index) in [
            ("SELECT id FROM team_tasks WHERE team_id='t' AND status IN ('pending','running','waiting_approval','blocked')", "team_watchdog_active_tasks"),
            ("SELECT id FROM team_tasks WHERE team_id='t' AND assignee_session_id='s' AND status<>'pending' ORDER BY COALESCE(delivered_at,created_at) DESC, created_at DESC, rowid DESC LIMIT 1", "idx_team_tasks_member"),
            ("SELECT id FROM team_tasks WHERE team_id='t' AND code='T1' COLLATE NOCASE ORDER BY created_at DESC, rowid DESC LIMIT 1", "idx_team_tasks_code"),
            ("SELECT COUNT(*) FROM team_tasks WHERE team_id='t' AND batch_id='B1' AND status='done'", "idx_team_tasks_batch"),
        ] {
            let found = plan(sql);
            assert!(found.contains(index), "{index}：{found}");
        }
        let latest = plan("SELECT id FROM team_tasks WHERE team_id='t' AND assignee_session_id='s' AND status<>'pending' ORDER BY COALESCE(delivered_at,created_at) DESC, created_at DESC, rowid DESC LIMIT 1");
        assert!(!latest.contains("TEMP B-TREE"), "{latest}");
        // 照成員找未結束任務的查詢不走這個索引：它含該成員全部已結束的任務。
        for status in [
            "='running'",
            "IN ('running','waiting_approval')",
            "='pending'",
        ] {
            let found = plan(&format!("SELECT id FROM team_tasks WHERE team_id='t' AND assignee_session_id='s' AND status {status}"));
            assert!(
                !found.contains("idx_team_tasks_member"),
                "{status}：{found}"
            );
        }
    }
}
