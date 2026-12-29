//! 結論卡與驗證結果照常寫進時間線；這裡決定哪些進展、何時另外送到統籌的佇列。
//!
//! - 成員有自己要求的驗證仍在排隊或執行時，暫存這一輪結論。同一個任務只留最新一輪。
//! - 成員的驗證結果跟著同一位成員的下一則結論送；受阻、會話結束、額度或休假等通知仍可帶上暫存。
//!   所有驗證結束後，成員不在執行就恢復通知；若還在執行，等它下一輪，連續 5 分鐘沒有開始就送。
//!   驗證排隊或執行超過 60 分鐘，或驗證結束滿 15 分鐘時也恢復通知。統籌自己要求的驗證直接回報。
//! - 成員進展不附在使用者訊息前。使用者訊息待送、CLI 接手或回覆期間先暫存，這輪完成後另外送。
//!   統籌處於 Idle 或 Background（停在輸入框可接收輸入，但仍有背景命令、背景工作或等待背景子代理，新的一輪結束後）皆可接收自動通知；
//!   Busy 與 Waiting（等待使用者批准、回答或啟動選項）暫存。
//!   佇列一次只放一則自動通知；自動派送受失敗項目阻擋時，下一批留在暫存，等使用者處理。
//!   停止、拒絕或刪除等進展平時等下一則自動通知；使用者回合結束後也可另外補送。
//!   舊資料的休眠統籌仍可喚醒；待啟動或已結束的統籌等使用者恢復後才通知。
//! - 不設團隊連續自動通知次數上限；成員處於 Background 或仍有進行中的驗證工作時寫出的中間回報只當進度送給統籌，不計輪數也不觸發暫停。
//!   同一任務的可驗收結論最多自動通知 3 輪，再次產生可驗收結論時寫入提示，並將仍在進行中（`running`）的任務標為已暫停、列入使用者待處理；
//!   統籌回報 `running` 或使用者在頁面重試、轉派該任務時，僅將該項任務計數歸零並恢復自動通知。舊合併通知仍計任務次數，佇列中的項目先保留名額。
//!   每隊最多暫存 30 條；重啟只還原仍在保留期限且待送的驗證結果。時間線可用 replyKey 避免重複投影結論。

use super::*;

/// 最後一條進來後等這麼久才送：差不多同時做完的成員合成一則。
pub(super) const NOTICE_SETTLE_MS: u64 = 5_000;
/// 第一條進來後最多等這麼久：一直有人做完時也會送。
pub(super) const NOTICE_MAX_WAIT_MS: u64 = 30_000;
/// 同一個任務一輪做完的最多自動通知幾次。
pub(super) const TASK_NOTICE_LIMIT: u32 = 3;
/// 一則通知最多列幾條，其他的寫「另有 N 条」。
const NOTICE_MAX_ITEMS: usize = 10;
/// 每條一般結論最多幾個字。
const NOTICE_SUMMARY_CHARS: usize = 300;
/// 成員回報完成（`task_done`）並合併本輪回覆後的結論文字上限（留足篇幅保留兩邊重點，同時避免多則同時送出時超出佇列 8000 字上限）。
const DONE_NOTICE_SUMMARY_CHARS: usize = 1_500;
/// 成員回報完成（`team report --status done`）後等待本輪結束回覆合併的最長時間；超時即照原樣送出。
pub(super) const DONE_TURN_WAIT_MS: u64 = 60_000;
/// 送不進統籌的佇列（佇列滿了、喚醒失敗）時多久再試。
const NOTICE_RETRY_MS: u64 = 60_000;
/// 驗證結束後先留時間讓成員讀取結果、開始下一輪。
const VERIFY_IDLE_MS: u64 = 5 * 60_000;
/// 排隊或執行超過一小時，先讓統籌知道目前進展。
const VERIFY_WAIT_MS: u64 = 60 * 60_000;
/// 即使 CLI 一直等回應或仍有背景工作，也不能無限延後通知。
const VERIFY_FOLLOWUP_MS: u64 = 15 * 60_000;
/// 最多暫存幾條（暫停、統籌不在跑時只留最新的）。
pub(super) const NOTICE_KEEP: usize = 30;
/// 團隊或角色說明的最後一行；成員進展不再使用這個分隔。
pub(super) const USER_LINE: &str = "以下是用户的消息：";

/// 一條進展是什麼事。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum NoticeKind {
    /// 有進行中任務的成員做完一輪（任務還沒驗收）。
    Turn,
    /// 任務進行中成員的會話結束，任務已暫停。
    Ended,
    /// 成員自己回報任務受阻（`team report --status blocked`）。
    Blocked,
    /// 你停止了任務。
    Stopped,
    Cancelled,
    /// 你拒絕了成員的權限請求（沒附說明），任務已暫停。
    Denied,
    /// 你刪除了成員的會話，任務已暫停。
    Deleted,
    /// 帳號時間窗已用完，任務不改狀態。
    QuotaExhausted,
    /// 之前用完的時間窗已重設。
    QuotaReset,
    Verify,
    RoleUpdated,
    /// 成員開始休假（或更新回歸時間），若有擱置的排隊任務一併通知統籌。
    VacationStarted,
    /// 成員已銷假（到期自動回歸或手動銷假）。
    VacationEnded,
    /// 喚醒前檢查未通過，成員暫緩喚醒（同一段等待只通知統籌一次）。
    WakeDelayed,
    /// 成員會話的程序超過記憶體上限、被核心結束（`member_limits::tick`）。
    MemoryLimit,
    /// 成員改了名稱（`summary` 是舊名稱，`member` 是新名稱）：統籌分派時要用新名稱。不急，跟著下一則一起送。
    Renamed,
    /// 使用者在流程頁處理了共同等待（`summary` 是問題、選中項目與影響範圍）：通知統籌決定下一步。
    WaitResolved,
    /// 成員不帶任務的團隊回報（`team report` 未指定 `--task` 且非狀態／進度更新）。
    MemberReport,
}

impl NoticeKind {
    /// 自己就要送出、開統籌的一輪。你自己做的（停止、拒絕、刪除）你已經知道，不為它花額度、也不讓統籌自動改派，
    /// 跟著下一則一起送。
    fn urgent(self) -> bool {
        matches!(
            self,
            Self::Turn
                | Self::Ended
                | Self::Blocked
                | Self::QuotaExhausted
                | Self::QuotaReset
                | Self::Verify
                | Self::RoleUpdated
                | Self::VacationStarted
                | Self::VacationEnded
                | Self::MemoryLimit
                | Self::WaitResolved
                | Self::MemberReport
        )
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Turn => "turn",
            Self::Ended => "ended",
            Self::Blocked => "blocked",
            Self::Stopped => "stopped",
            Self::Cancelled => "cancelled",
            Self::Denied => "denied",
            Self::Deleted => "deleted",
            Self::QuotaExhausted => "quota_exhausted",
            Self::QuotaReset => "quota_reset",
            Self::Verify => "verify",
            Self::RoleUpdated => "role_updated",
            Self::VacationStarted => "vacation_started",
            Self::VacationEnded => "vacation_ended",
            Self::WakeDelayed => "wake_delayed",
            Self::MemoryLimit => "memory_limit",
            Self::Renamed => "renamed",
            Self::WaitResolved => "wait_resolved",
            Self::MemberReport => "member_report",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
struct VerifyHold {
    inactive_at_finish: bool,
    idle_since: Option<u64>,
    finished_since: Option<u64>,
    released: bool,
}

/// 要通知統籌的一條成員進展。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct Notice {
    /// 記下時給的序號：送出後照它移除（送的同時又進來的留著）。
    #[serde(skip)]
    id: u64,
    #[serde(skip)]
    durable_id: Option<String>,
    verify_hold: Option<VerifyHold>,
    verify_job: Option<String>,
    deferred: bool,
    /// 這條在使用者發訊息時已暫存，等它完成該輪後可獨立補送。
    after_user: bool,
    /// 成員仍有背景命令／背景工作或進行中的驗證時寫出的中間回報：只作進度通知，不計入每任務輪數上限。
    progress: bool,
    /// 受阻或中間進度仍可通知統籌，但不提示把任務標成完成。
    reviewable: bool,
    /// 此通知來自成員回報完成（`team report --status done`），或已與同一輪結束的回覆合併。
    #[serde(default)]
    reported_done: bool,
    /// 回報完成後等待本輪結束回覆合併的截止時間（毫秒）；到期自動放行。
    #[serde(default)]
    hold_until: Option<u64>,
    /// 此通知是成員回報完成後第一個有結論的回合（沿用同次派送的收據鍵；若回報已送達且本輪有實質內容則轉為補充通知）。
    #[serde(default)]
    done_followup: bool,
    /// 此通知是對已送達完成回報的補充說明：不計輪數、不帶「验收通过」命令。
    #[serde(default)]
    supplement: bool,
    /// 所屬任務是否由統籌以 `--notify-progress` 指定恢復中途進度自動通知。
    #[serde(default)]
    task_notify_progress: bool,
    conclusion: Option<Conclusion>,
    pub(super) session_id: String,
    pub(super) member: String,
    pub(super) task_id: Option<String>,
    pub(super) task_code: Option<String>,
    pub(super) task_title: Option<String>,
    pub(super) kind: NoticeKind,
    /// 保留換行的結論摘錄，或角色更新的全文。
    pub(super) summary: String,
    /// 無任務回報（`MemberReport`）的完整內容指紋：用於合併與連續相同內容去重，避免截斷後誤判長文相同。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    report_digest: Option<String>,
    /// 改動的檔案數與範圍（見 `turn_files`）。
    #[serde(deserialize_with = "read_files")]
    pub(super) files: Option<(usize, &'static str)>,
    pub(super) quota: Option<crate::quota::Exhaustion>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Conclusion {
    attempt: String,
    cycle: String,
    key: String,
}

fn read_files<'de, D: serde::Deserializer<'de>>(
    value: D,
) -> std::result::Result<Option<(usize, &'static str)>, D::Error> {
    Ok(
        Option::<(usize, String)>::deserialize(value)?.and_then(|(count, scope)| {
            match scope.as_str() {
                "turn" => Some((count, "turn")),
                "branch" => Some((count, "branch")),
                _ => None,
            }
        }),
    )
}

impl Notice {
    pub(super) fn role_updated(member: &TeamMemberRecord, prompt: &str) -> Self {
        Self {
            summary: prompt.to_string(),
            ..Self::new(NoticeKind::RoleUpdated, member, None)
        }
    }

    /// 成員改名：[member] 是改名後的紀錄，[old] 是原本的名稱。
    pub(super) fn renamed(member: &TeamMemberRecord, old: &str) -> Self {
        Self {
            summary: old.to_string(),
            ..Self::new(NoticeKind::Renamed, member, None)
        }
    }

    pub(super) fn vacation(member: &TeamMemberRecord, kind: NoticeKind, summary: String) -> Self {
        Self {
            summary,
            ..Self::new(kind, member, None)
        }
    }

    pub(super) fn wake_delayed(member: &TeamMemberRecord, summary: String) -> Self {
        Self {
            summary,
            ..Self::new(NoticeKind::WakeDelayed, member, None)
        }
    }

    pub(super) fn wait_resolved(member: &TeamMemberRecord, summary: String) -> Self {
        Self {
            summary,
            ..Self::new(NoticeKind::WaitResolved, member, None)
        }
    }

    /// 成員不帶任務的團隊回報：沿用既有摘要長度上限與截斷，並記下完整內容指紋供連續重複去重。
    pub(super) fn member_report(member: &TeamMemberRecord, summary: &str) -> Self {
        let mut notice = Self::new(NoticeKind::MemberReport, member, None).summary(summary);
        notice.reviewable = false;
        notice.report_digest = Some(member_report_digest(summary));
        notice
    }

    pub(super) fn verification(
        member: &TeamMemberRecord,
        job: &str,
        result: &str,
        hold: Option<bool>,
    ) -> Self {
        let mut notice = Self::new(NoticeKind::Verify, member, None).summary(result);
        notice.verify_job = Some(job.to_string());
        // 驗證回報可能會喚醒請求者；保留喚醒前是否已停止，供保底判斷。
        notice.verify_hold = hold.map(|inactive_at_finish| VerifyHold {
            inactive_at_finish,
            idle_since: None,
            finished_since: None,
            released: false,
        });
        notice
    }

    fn held(&self) -> bool {
        self.verify_hold.is_some_and(|hold| !hold.released)
    }

    /// 正在等待同輪回覆合併的 `task_done` 通知（未滿延後期限前暫不出隊）。
    fn turn_held(&self, now_ms: u64) -> bool {
        self.hold_until.is_some_and(|until| now_ms < until)
    }

    /// 已到期、可立刻送出的 `task_done` 延後通知。
    fn expired_turn_hold(&self, now_ms: u64) -> bool {
        self.urgent() && self.hold_until.is_some_and(|until| now_ms >= until)
    }

    fn urgent(&self) -> bool {
        !self.held() && (self.after_user || (!self.deferred && self.kind.urgent()))
    }

    fn ready_urgent(&self, now_ms: u64) -> bool {
        self.urgent() && !self.turn_held(now_ms)
    }

    fn counts_toward_limit(&self) -> bool {
        self.kind == NoticeKind::Turn && !self.progress
    }

    pub(super) fn new(
        kind: NoticeKind,
        member: &TeamMemberRecord,
        task: Option<&TeamTask>,
    ) -> Self {
        Self {
            id: 0,
            durable_id: None,
            verify_hold: None,
            verify_job: None,
            deferred: false,
            after_user: false,
            progress: false,
            reviewable: true,
            reported_done: false,
            hold_until: None,
            done_followup: false,
            supplement: false,
            task_notify_progress: task.is_some_and(|t| t.notify_progress),
            conclusion: None,
            session_id: member.session_id.clone(),
            member: member.display_name.clone(),
            task_id: task.map(|t| t.id.clone()),
            task_code: task.map(|t| t.code.clone()),
            task_title: task.map(|t| t.title.clone()),
            kind,
            summary: String::new(),
            report_digest: None,
            files: None,
            quota: None,
        }
    }

    pub(super) fn classified(mut self, work: &Value) -> Self {
        if work["workTaskId"].as_str() == self.task_id.as_deref() {
            if let (Some(attempt), Some(cycle), Some(key)) = (
                work["attemptId"].as_str(),
                work["cycleId"].as_str(),
                work["conclusionKey"].as_str(),
            ) {
                self.conclusion = Some(Conclusion {
                    attempt: attempt.into(),
                    cycle: cycle.into(),
                    key: key.into(),
                });
            }
        }
        self
    }

    pub(super) fn reported_done(mut self, hold_until: Option<u64>) -> Self {
        self.reported_done = true;
        self.hold_until = hold_until;
        self
    }

    pub(super) fn done_followup(mut self) -> Self {
        self.done_followup = true;
        self
    }

    fn into_supplement(&mut self) {
        self.supplement = true;
        self.progress = true;
        self.reviewable = false;
        self.reported_done = false;
        self.done_followup = false;
        self.hold_until = None;
        self.conclusion = None;
    }

    pub(super) fn in_progress(mut self, progress: bool) -> Self {
        self.progress = progress;
        if progress {
            self.reviewable = false;
        }
        self
    }

    pub(super) fn summary(mut self, text: &str) -> Self {
        self.summary = notice_markdown::excerpt(text, NOTICE_SUMMARY_CHARS);
        self
    }

    /// 保留完整結論文字（上限 `DONE_NOTICE_SUMMARY_CHARS` 字，供 `task_done` 與同輪結束回覆合併使用，不只截 300 字）。
    pub(super) fn full_summary(mut self, text: &str) -> Self {
        self.summary = notice_markdown::excerpt(text, DONE_NOTICE_SUMMARY_CHARS);
        self
    }

    pub(super) fn files(mut self, files: Option<(usize, &'static str)>) -> Self {
        self.files = files;
        self
    }

    pub(super) fn quota(mut self, quota: crate::quota::Exhaustion) -> Self {
        self.quota = Some(quota);
        self
    }
}

/// 一個團隊暫存的進展與各任務自動通知計數。
#[derive(Debug, Default)]
struct NoticeBox {
    pending: Vec<Notice>,
    /// 第一條可立即送出的（`ready_urgent`）進來的時間：最多等 `NOTICE_MAX_WAIT_MS`。
    first_at: u64,
    /// 最後一條進來的時間：等 `NOTICE_SETTLE_MS` 沒有新的才送。
    last_at: u64,
    /// 各任務一輪做完的自動通知過幾次。
    per_task: HashMap<String, u32>,
    /// 到上限、已寫入提示並暫停過的任務。
    capped: HashSet<String>,
    /// 統籌不在跑、時間線已寫過「已暂存」（送出後清掉）。
    held_noted: bool,
    /// 送不進去、時間線已寫過原因（送出後清掉）。
    failure_noted: bool,
    /// 正在背景喚醒統籌再送。
    waking: bool,
    wake_route: Option<leadership::Route>,
    /// 送失敗之後，到這個時間再試。
    retry_at: u64,
    /// 讀驗證狀態失敗時不在每次輪詢重複寫警告。
    verify_warning_at: Option<u64>,
    /// 每位成員最近一次已受理的無任務回報內容指紋：連續送出相同內容時不重複通知。
    last_member_report: HashMap<String, String>,
}

impl NoticeBox {
    /// 該送了：有可送出的通知、沒有正在喚醒，而且最後一條進來後安靜了一陣、等得夠久，或延後期限已到。
    fn ready(&self, now_ms: u64) -> bool {
        self.pending.iter().any(|n| n.ready_urgent(now_ms))
            && !self.waking
            && now_ms >= self.retry_at
            && (now_ms.saturating_sub(self.last_at) >= NOTICE_SETTLE_MS
                || now_ms.saturating_sub(self.first_at) >= NOTICE_MAX_WAIT_MS
                || self.pending.iter().any(|n| n.expired_turn_hold(now_ms)))
    }
}

static NOTICES: LazyLock<Mutex<HashMap<String, NoticeBox>>> = LazyLock::new(Default::default);
static NOTICE_SEQ: AtomicU64 = AtomicU64::new(1);

fn boxes() -> MutexGuard<'static, HashMap<String, NoticeBox>> {
    NOTICES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 時間線上一句跟通知有關的系統提示（帶 `notice`：「待处理」不算它）。
fn note(store: &Store, team_id: &str, session_id: Option<&str>, text: String) {
    if append_event(
        store,
        team_id,
        "system",
        session_id,
        None,
        json!({ "text": text, "notice": true }),
    )
    .is_ok()
    {
        bump_revision();
    }
}

/// 任務最後一次標成完成的是哪個會話（`task_done` 事件）。
fn done_by(store: &Store, team_id: &str, task_id: &str) -> Option<String> {
    let conn = store.0.lock().unwrap();
    conn.query_row(
        "SELECT session_id FROM team_events
         WHERE team_id = ?1 AND task_id = ?2 AND kind = 'task_done'
         ORDER BY seq DESC LIMIT 1",
        params![team_id, task_id],
        |row| row.get::<_, Option<String>>(0),
    )
    .optional()
    .ok()
    .flatten()
    .flatten()
}

/// 任務已經驗收過：標成完成的不是負責的成員自己（統籌、你，或升級成團隊時就已結束的子會話）。成員自己回報完成的
/// 還要統籌驗收。
pub(super) fn reviewed(store: &Store, task: &TeamTask) -> bool {
    task.status == "done"
        && done_by(store, &task.team_id, &task.id).as_deref() != task.assignee_session_id.as_deref()
}

/// 成員已收到、尚未完成驗收的任務中最後送達的那一個。排隊中的任務不參與；舊資料以建立時間相容排序。
/// 1. 先看最後送達的一項非排隊任務：若它是進行中（`running`、`waiting_approval`），或剛由成員回報完成
///    且尚未驗收（`done` 且 `!reviewed`，且沒有在該任務結束之後才更新為 `blocked` 的任務），直接回傳它。
/// 2. 否則（最後送達任務已受阻、已取消或已驗收），只考慮仍處於進行中（`running`、`waiting_approval`）的
///    任務，絕不往回落到更早已完成（即便尚未驗收）或已取消的舊任務；找不到時回傳 `None`。
pub(super) fn turn_task<'a>(
    store: &Store,
    tasks: &'a [TeamTask],
    session_id: &str,
) -> Option<&'a TeamTask> {
    let mut delivered: Vec<_> = tasks
        .iter()
        .rev()
        .filter(|task| task.assignee_session_id.as_deref() == Some(session_id))
        .filter(|task| task.status != "pending")
        .collect();
    delivered.sort_by_key(|task| std::cmp::Reverse(task.delivered_at.unwrap_or(task.created_at)));
    if let Some(latest) = delivered.first().copied() {
        if matches!(latest.status.as_str(), "running" | "waiting_approval") {
            return Some(latest);
        }
        if latest.status == "done" && !reviewed(store, latest) {
            let latest_done_at = latest.finished_at.unwrap_or(latest.updated_at);
            if !delivered
                .iter()
                .any(|task| task.status == "blocked" && task.updated_at > latest_done_at)
            {
                return Some(latest);
            }
        }
    }
    delivered
        .into_iter()
        .find(|task| matches!(task.status.as_str(), "running" | "waiting_approval"))
}

/// 折疊連續空白為單一空白，僅用於檢查兩段文字是否嚴格相等或一方嚴格包含另一方。
fn normalize_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// 去除空白、標點與常見 Markdown 格式符後轉小寫，僅用於判定是否為空或固定純客套收尾。
fn strip_punct_lower(text: &str) -> String {
    text.chars()
        .filter(|ch| {
            !ch.is_whitespace()
                && !matches!(
                    ch,
                    '`' | '*'
                        | '_'
                        | '#'
                        | '>'
                        | '-'
                        | '|'
                        | '['
                        | ']'
                        | '('
                        | ')'
                        | '~'
                        | '.'
                        | ','
                        | ':'
                        | ';'
                        | '!'
                        | '?'
                        | '"'
                        | '\''
                        | '/'
                        | '\\'
                        | '，'
                        | '。'
                        | '、'
                        | '：'
                        | '；'
                        | '！'
                        | '？'
                        | '「'
                        | '」'
                        | '『'
                        | '』'
                        | '（'
                        | '）'
                        | '【'
                        | '】'
                        | '—'
                        | '…'
                )
        })
        .flat_map(char::to_lowercase)
        .collect()
}

/// 判斷完成回報送達後、同輪最後回覆是否具有實質內容可作為補充通知送出。
/// 僅過濾空回覆、純標點與固定純客套短語，絕不使用文字相似度或字數門檻，避免誤吞短新結論。
pub(super) fn has_substantive_supplement(text: &str) -> bool {
    let stripped = strip_punct_lower(text);
    if stripped.is_empty() {
        return false;
    }
    !matches!(
        stripped.as_str(),
        "好的"
            | "收到"
            | "明白"
            | "了解"
            | "瞭解"
            | "完成"
            | "已完成"
            | "已汇报"
            | "已回报"
            | "已彙報"
            | "已匯報"
            | "已回報"
            | "已完成并汇报"
            | "已完成并回报"
            | "已完成並彙報"
            | "已完成並匯報"
            | "已完成並回報"
            | "已完成并向统筹汇报"
            | "已完成并向统筹回报"
            | "已完成並向統籌彙報"
            | "已完成並向統籌匯報"
            | "已完成並向統籌回報"
            | "已向统筹汇报"
            | "已向统筹回报"
            | "已向統籌彙報"
            | "已向統籌匯報"
            | "已向統籌回報"
            | "ok"
            | "okay"
            | "done"
            | "completed"
            | "reported"
            | "alldone"
    )
}

/// 合併 `task_done` 與同一輪結束回覆的結論文字：
/// - 若本輪最後回覆為空或僅純客套，保留 `task_done` 摘要；
/// - 若正規化空白後一方嚴格包含另一方，保留較長的一邊；
/// - 其餘情況兩邊都保留並各自先截斷，避免長回報吃掉本輪回覆結尾的新資訊。
fn merge_done_summary(done_summary: &str, reply_summary: &str) -> String {
    let done = done_summary.trim();
    let reply = reply_summary.trim();
    if reply.is_empty() || (!done.is_empty() && !has_substantive_supplement(reply)) {
        return notice_markdown::excerpt(done, DONE_NOTICE_SUMMARY_CHARS);
    }
    if done.is_empty() {
        return notice_markdown::excerpt(reply, DONE_NOTICE_SUMMARY_CHARS);
    }
    let done_norm = normalize_whitespace(done);
    let reply_norm = normalize_whitespace(reply);
    if reply_norm.contains(&done_norm) {
        return notice_markdown::excerpt(reply, DONE_NOTICE_SUMMARY_CHARS);
    }
    if done_norm.contains(&reply_norm) {
        return notice_markdown::excerpt(done, DONE_NOTICE_SUMMARY_CHARS);
    }
    // 標頭「回报：\n...\n\n本轮最后回复：\n...」固定佔 14 個字元。
    const HEADER_CHARS: usize = 14;
    let budget = DONE_NOTICE_SUMMARY_CHARS.saturating_sub(HEADER_CHARS);
    let done_len = done.chars().count();
    let reply_len = reply.chars().count();
    let (done_part, reply_part) = if done_len + reply_len <= budget {
        (done.to_string(), reply.to_string())
    } else {
        // 以本輪最後回覆為主並保底留足篇幅，回報最多佔 550 字（若回覆很短則把餘額全給回報）。
        let reply_reserve = reply_len.min(budget.saturating_sub(550).max(500));
        let done_budget = budget
            .saturating_sub(reply_reserve)
            .min(done_len)
            .max(300.min(done_len));
        let reply_budget = budget.saturating_sub(done_budget);
        (
            notice_markdown::excerpt(done, done_budget),
            notice_markdown::excerpt(reply, reply_budget),
        )
    };
    format!("回报：\n{done_part}\n\n本轮最后回复：\n{reply_part}")
}

fn should_merge_done_notice(new: &Notice, old: &Notice) -> bool {
    new.kind == NoticeKind::Turn
        && old.kind == NoticeKind::Turn
        && old.reported_done
        && new.session_id == old.session_id
        && (new.done_followup
            || matches!((&old.conclusion, &new.conclusion), (Some(a), Some(b)) if a == b))
}

/// 將被取代的舊通知欄位併入新通知（僅在同輪 `done_followup` 或兩邊 `conclusion` 相同時按完成通知合併；
/// 新通知沒有 `conclusion` 時絕不繼承舊週期的鍵，避免退回後的下一輪被舊鍵判失效或發生標頭巢狀）。
fn merge_replaced_notice(new: &mut Notice, old: &Notice) {
    new.after_user |= old.after_user;
    if should_merge_done_notice(new, old) {
        if new.durable_id.is_none() && old.durable_id.is_some() {
            new.durable_id = old.durable_id.clone();
        }
        new.reported_done = true;
        // 本輪結束回覆的 `hold_until` 本身就是 `None`，直接沿用即可解除延後；
        // 若是成員再次執行 `team report --status done` 則自然沿用新期限。
        new.reviewable = true;
        new.progress = false;
        new.done_followup = false;
        new.supplement = false;
        if new.files.is_none() {
            new.files = old.files;
        }
        new.summary = merge_done_summary(&old.summary, &new.summary);
    }
}

fn member_report_digest(summary: &str) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(summary.as_bytes());
    format!("{:x}", hasher.finalize())
}

fn member_report_key(notice: &Notice) -> &str {
    notice.report_digest.as_deref().unwrap_or(&notice.summary)
}

fn replaces_notice(new: &Notice, old: &Notice) -> bool {
    // 改名與共同等待處理結果每一次都留著，不合成一條，統籌才看得到每一筆決策或每次改名。
    new.kind != NoticeKind::Renamed
        && new.kind != NoticeKind::WaitResolved
        && (new.kind != NoticeKind::Verify
            || (new.verify_job.is_some()
                && old.verify_job == new.verify_job
                && old.session_id == new.session_id))
        && old.kind == new.kind
        && old.task_id == new.task_id
        && (new.kind != NoticeKind::MemberReport
            || (old.session_id == new.session_id
                && member_report_key(old) == member_report_key(new)))
        && (!matches!(
            new.kind,
            NoticeKind::RoleUpdated
                | NoticeKind::VacationStarted
                | NoticeKind::VacationEnded
                | NoticeKind::WakeDelayed
                | NoticeKind::MemoryLimit
        ) || old.session_id == new.session_id)
        && (new.quota.is_none()
            || (old.session_id == new.session_id
                && old.quota.as_ref().map(|q| &q.kind) == new.quota.as_ref().map(|q| &q.kind)))
}

fn durable_notices(db: &rusqlite::Connection, team: &str) -> Result<Vec<(u64, Notice)>> {
    let mut query = db.prepare_cached(
        "SELECT at,id,data FROM team_leader_notice_buffer WHERE team_id=?1 ORDER BY rowid",
    )?;
    let rows = query.query_map([team], |row| {
        Ok((
            row.get::<_, u64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
        ))
    })?;
    rows.map(|row| {
        let (at, id, data) = row?;
        let mut notice: Notice = serde_json::from_str(&data)?;
        notice.durable_id = Some(id);
        Ok((at, notice))
    })
    .collect()
}

enum HandoverPersist {
    NotFrozen,
    Stored,
    Ignored,
}

fn persist_during_handover(
    store: &Store,
    team: &str,
    notice: &mut Notice,
    at: u64,
) -> Result<HandoverPersist> {
    let mut db = store.0.lock().unwrap();
    let frozen = leadership::handover::frozen(&db, team)?.is_some();
    if !frozen {
        return Ok(HandoverPersist::NotFrozen);
    }
    let tx = db.transaction()?;
    let mut pending = durable_notices(&tx, team)?;
    // 已有待合併的 `task_done` 通知時，本輪中途進度不可覆蓋或沖淡它。
    if notice.kind == NoticeKind::Turn
        && notice.progress
        && !notice.reported_done
        && !notice.supplement
        && pending.iter().any(|(_, old)| {
            old.reported_done && replaces_notice(notice, old) && old.session_id == notice.session_id
        })
    {
        return Ok(HandoverPersist::Ignored);
    }
    let mut removed = vec![];
    pending.retain(|(_, old)| {
        if replaces_notice(notice, old) {
            merge_replaced_notice(notice, old);
            removed.extend(old.durable_id.clone());
            false
        } else {
            true
        }
    });
    if pending.len() >= NOTICE_KEEP {
        let i = pending.iter().position(|(_, old)| !old.held()).unwrap_or(0);
        let (_, old) = pending.remove(i);
        removed.extend(old.durable_id);
        if let Some(job) = old.verify_job {
            removed.extend(
                pending
                    .iter()
                    .filter(|(_, item)| item.verify_job.as_ref() == Some(&job))
                    .filter_map(|(_, item)| item.durable_id.clone()),
            );
            verify::clear_leader_notices(&tx, team, Some(&job))?;
        }
    }
    for id in removed {
        tx.execute("DELETE FROM team_leader_notice_buffer WHERE id=?1", [id])?;
    }
    tx.execute(
        "INSERT INTO team_leader_notice_buffer VALUES (?1,?2,?3,?4)",
        params![
            Uuid::new_v4().to_string(),
            team,
            at,
            serde_json::to_string(notice)?
        ],
    )?;
    tx.commit()?;
    Ok(HandoverPersist::Stored)
}

/// 同步持久化延後等待中的通知（複用 `team_leader_notice_buffer`，避免後端重啟遺失 60 秒內的完成回報）。
fn sync_durable_notices(
    store: &Store,
    team: &str,
    at: u64,
    upserts: &[(String, Notice)],
    deletes: &[String],
) -> Result<()> {
    if upserts.is_empty() && deletes.is_empty() {
        return Ok(());
    }
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    for id in deletes {
        tx.execute("DELETE FROM team_leader_notice_buffer WHERE id=?1", [id])?;
    }
    for (id, notice) in upserts {
        let data = serde_json::to_string(notice)?;
        tx.execute(
            "INSERT INTO team_leader_notice_buffer(id,team_id,at,data) VALUES (?1,?2,?3,?4)
             ON CONFLICT(id) DO UPDATE SET at=excluded.at, data=excluded.data",
            params![id, team, at, data],
        )?;
    }
    tx.commit()?;
    Ok(())
}

// 持有團隊 write 才可讀取並投影，避免清理完成後再將較早讀出的副本放回記憶體。
// 尚未入列不消費磁碟副本。
fn load_released_notices(store: &Store, team: &str) -> Result<()> {
    let pending = {
        let db = store.0.lock().unwrap();
        if leadership::handover::frozen(&db, team)?.is_some() {
            return Ok(());
        }
        durable_notices(&db, team)?
    };
    let mut all = boxes();
    if pending.is_empty() && !all.contains_key(team) {
        return Ok(());
    }
    let entry = all.entry(team.to_owned()).or_default();
    entry.pending.retain(|notice| {
        notice.durable_id.as_ref().is_none_or(|id| {
            pending
                .iter()
                .any(|(_, n)| n.durable_id.as_ref() == Some(id))
        })
    });
    for (at, mut notice) in pending {
        if entry
            .pending
            .iter()
            .any(|n| n.durable_id == notice.durable_id)
        {
            continue;
        }
        entry.pending.retain(|old| {
            let replaces = replaces_notice(&notice, old);
            if replaces {
                merge_replaced_notice(&mut notice, old);
            }
            !replaces
        });
        if notice.ready_urgent(at) {
            if !entry.pending.iter().any(|n| n.ready_urgent(at)) {
                entry.first_at = at;
            }
            entry.last_at = entry.last_at.max(at);
        }
        notice.id = NOTICE_SEQ.fetch_add(1, Ordering::Relaxed);
        if notice.kind == NoticeKind::MemberReport {
            entry.last_member_report.insert(
                notice.session_id.clone(),
                member_report_key(&notice).to_string(),
            );
        }
        entry.pending.push(notice);
    }
    // 混合既有記憶體通知時仍限制原有通知匣大小；持久項優先保留。
    while entry.pending.len() > NOTICE_KEEP {
        let Some(index) = entry
            .pending
            .iter()
            .position(|item| item.durable_id.is_none())
        else {
            break;
        };
        entry.pending.remove(index);
    }
    Ok(())
}

pub(super) fn remove_durable<'a>(
    db: &rusqlite::Connection,
    team: &str,
    notices: impl IntoIterator<Item = &'a Notice>,
) -> Result<()> {
    for notice in notices {
        if let Some(id) = &notice.durable_id {
            db.execute("DELETE FROM team_leader_notice_buffer WHERE id=?1", [id])?;
        }
        if let Some(job) = &notice.verify_job {
            db.execute("DELETE FROM team_leader_notice_buffer WHERE team_id=?1 AND json_extract(data,'$.verify_job')=?2",params![team,job])?;
        }
    }
    Ok(())
}

/// 記下一條要通知統籌的進展。團隊關掉通知、已歸檔、成員是統籌時不記；同一個任務一輪做完的到上限時不記，時間線寫
/// 一次。拿著團隊的 `write` 呼叫。傳回有沒有記下。
pub(super) fn queue_notice(
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    mut notice: Notice,
) -> bool {
    let is_effective = match leadership::load(store, &team.id) {
        Ok(view) => view.is_effective(&member.session_id),
        Err(error) => {
            crate::log_warn!("无法核对团队统筹：{error:#}");
            return false;
        }
    };
    if !team.notify_leader
        || team.status == "archived"
        || (is_effective
            && !matches!(
                notice.kind,
                NoticeKind::Verify | NoticeKind::RoleUpdated | NoticeKind::WaitResolved
            ))
        || (is_effective && notice.verify_hold.is_some())
    {
        return false;
    }
    let now_ms = now();
    if notice.kind == NoticeKind::Turn && !notice.reported_done && !notice.supplement {
        match verify::active_requesters(store, &team.id) {
            Ok(active) => {
                if active.contains_key(&notice.session_id) {
                    notice.progress = true;
                    notice.reviewable = false;
                    notice.verify_hold = Some(VerifyHold {
                        inactive_at_finish: false,
                        idle_since: None,
                        finished_since: None,
                        released: false,
                    });
                }
            }
            Err(error) => crate::log_warn!("未能读取成员的验证状态：{error:#}"),
        }
    }
    // 系統判定的中途進度（Background 或成員自己要求的驗證仍在排隊／執行）預設只記時間線，
    // 不排入統籌佇列、不暫存於交接緩衝、也不附帶在其他通知裡；僅在任務開啟 notify_progress 時恢復。
    if notice.kind == NoticeKind::Turn
        && notice.progress
        && !notice.reported_done
        && !notice.supplement
        && !notice.done_followup
        && !notice.task_notify_progress
    {
        return false;
    }
    if let (Some(c), Some(id)) = (&notice.conclusion, &notice.task_id) {
        let db = store.0.lock().unwrap();
        let countable =
            watchdog::can_count(&db, &team.id, id, &c.attempt, &c.cycle, &c.key).unwrap_or(false);
        if !countable {
            let receipt = notice.done_followup
                && watchdog::has_receipt(&db, &team.id, id, &c.cycle, &c.key).unwrap_or(false);
            drop(db);
            if receipt && has_substantive_supplement(&notice.summary) {
                notice.into_supplement();
            } else {
                return false;
            }
        } else {
            drop(db);
        }
    }
    match persist_during_handover(store, &team.id, &mut notice, now_ms) {
        Ok(HandoverPersist::Stored) => return true,
        Ok(HandoverPersist::Ignored) => return false,
        Ok(HandoverPersist::NotFrozen) => (),
        Err(error) => crate::log_warn!("无法暂存交接期间的团队通知：{error:#}"),
    }
    if let Err(error) = load_released_notices(store, &team.id) {
        crate::log_warn!("无法读取暂存团队通知：{error:#}");
    }
    let mut all = boxes();
    let entry = all.entry(team.id.clone()).or_default();
    // 同一位成員連續送出相同內容的無任務回報時不重複通知（無論上一筆仍在暫存或已送達）。
    if notice.kind == NoticeKind::MemberReport {
        let key = member_report_key(&notice);
        if entry
            .last_member_report
            .get(&notice.session_id)
            .is_some_and(|last| last == key)
        {
            return false;
        }
    }
    // 已有待合併的 `task_done` 通知時，本輪中途進度不可覆蓋或沖淡它。
    if notice.kind == NoticeKind::Turn
        && notice.progress
        && !notice.reported_done
        && !notice.supplement
        && entry.pending.iter().any(|old| {
            old.reported_done
                && replaces_notice(&notice, old)
                && old.session_id == notice.session_id
        })
    {
        return false;
    }
    let has_pending_done_to_merge = entry
        .pending
        .iter()
        .any(|old| replaces_notice(&notice, old) && should_merge_done_notice(&notice, old));
    if notice.kind == NoticeKind::Turn && notice.conclusion.is_none() && !has_pending_done_to_merge
    {
        if let Some(task_id) = notice.task_id.as_deref() {
            if entry.capped.contains(task_id) {
                return false;
            }
            if notice.counts_toward_limit()
                && entry.per_task.get(task_id).copied().unwrap_or(0) >= TASK_NOTICE_LIMIT
            {
                let first = entry.capped.insert(task_id.to_string());
                drop(all);
                if first {
                    let code = notice.task_code.as_deref().unwrap_or_default();
                    cap_and_pause_task(store, &team.id, &member.session_id, task_id, code);
                }
                return false;
            }
        }
    }
    let had_ready_urgent = entry.pending.iter().any(|n| n.ready_urgent(now_ms));
    let mut durable_upserts: Vec<(String, Notice)> = Vec::new();
    let mut durable_deletes: Vec<String> = Vec::new();
    // 同成員回報另一項不同任務（例如同一輪連續完成兩項任務或另報受阻）或會話異常結束時，
    // 立即解除該成員先前任務的延後等待。
    let mut released_other = false;
    if matches!(
        notice.kind,
        NoticeKind::Turn | NoticeKind::Blocked | NoticeKind::Ended
    ) && notice.task_id.is_some()
    {
        for old in &mut entry.pending {
            if old.session_id == notice.session_id
                && (notice.kind == NoticeKind::Ended || old.task_id != notice.task_id)
                && old.hold_until.is_some()
            {
                old.hold_until = None;
                released_other = true;
                if let Some(did) = &old.durable_id {
                    durable_upserts.push((did.clone(), old.clone()));
                }
            }
        }
    }
    entry.pending.retain(|p| {
        let replaces = replaces_notice(&notice, p);
        if replaces {
            let prev_durable = p.durable_id.clone();
            merge_replaced_notice(&mut notice, p);
            if let Some(prev_id) = prev_durable {
                if notice.durable_id.as_deref() != Some(prev_id.as_str()) {
                    durable_deletes.push(prev_id);
                }
            }
        }
        !replaces
    });
    // 延後等待中的完成通知（以及取代它的合併通知）持久化至 `team_leader_notice_buffer`，避免重啟遺失。
    if notice.hold_until.is_some() && notice.durable_id.is_none() {
        notice.durable_id = Some(Uuid::new_v4().to_string());
    }
    if let Some(did) = &notice.durable_id {
        durable_upserts.push((did.clone(), notice.clone()));
    }
    if notice.ready_urgent(now_ms) || released_other {
        if !had_ready_urgent {
            entry.first_at = now_ms;
        }
        entry.last_at = now_ms;
    }
    let id = NOTICE_SEQ.fetch_add(1, Ordering::Relaxed);
    if notice.kind == NoticeKind::MemberReport {
        entry.last_member_report.insert(
            notice.session_id.clone(),
            member_report_key(&notice).to_string(),
        );
    }
    entry.pending.push(Notice { id, ..notice });
    let mut evicted_job = None;
    if entry.pending.len() > NOTICE_KEEP {
        // 優先淘汰最舊且未持有的進展。全都在等待驗證時仍遵守硬上限。
        let index = entry.pending.iter().position(|n| !n.held()).unwrap_or(0);
        let evicted = entry.pending.remove(index);
        if let Some(did) = evicted.durable_id {
            durable_upserts.retain(|(id, _)| id != &did);
            durable_deletes.push(did);
        }
        evicted_job = evicted.verify_job;
        if let Some(id) = &evicted_job {
            entry.pending.retain(|n| {
                let drop_item = n.verify_job.as_ref() == Some(id);
                if drop_item {
                    if let Some(did) = &n.durable_id {
                        durable_upserts.retain(|(u, _)| u != did);
                        durable_deletes.push(did.clone());
                    }
                }
                !drop_item
            });
        }
    }
    let kept = entry.pending.iter().any(|n| n.id == id);
    // 不拿通知匣鎖進 SQLite；避免與提交或歸檔取得反向鎖。
    drop(all);
    if let Err(error) =
        sync_durable_notices(store, &team.id, now_ms, &durable_upserts, &durable_deletes)
    {
        crate::log_warn!("无法持久化延后中的团队通知：{error:#}");
    }
    if let Some(id) = evicted_job {
        if let Err(error) = verify::discard_leader_notice(store, &team.id, &id) {
            crate::log_warn!("清除超出上限的验证通知失败：{error:#}");
        }
    }
    kept
}

/// 任務的負責成員有一件要讓統籌知道的事（你停止、拒絕、刪除會話）：照任務找成員與團隊再記下。拿著團隊的 `write`
/// 呼叫。
pub(super) fn notice_member_task(store: &Store, team_id: &str, task: &TeamTask, kind: NoticeKind) {
    let Some(session_id) = task.assignee_session_id.as_deref() else {
        return;
    };
    let Ok(Some(team)) = load_team(store, team_id) else {
        return;
    };
    let Some(member) = load_members(store, team_id)
        .unwrap_or_default()
        .into_iter()
        .find(|member| member.session_id == session_id)
    else {
        return;
    };
    queue_notice(
        store,
        &team,
        &member,
        Notice::new(kind, &member, Some(task)),
    );
}

/// 任務首次觸發每任務自動通知上限：時間線寫一次通知提示，並將仍在進行中的任務標為已暫停。拿著團隊的 `write` 呼叫。
fn cap_and_pause_task(
    store: &Store,
    team_id: &str,
    member_session_id: &str,
    task_id: &str,
    code: &str,
) {
    note(
        store,
        team_id,
        None,
        format!(
            "任务 {code} 已自动通知统筹 {TASK_NOTICE_LIMIT} 次，此后这项任务的进展不再自动通知统筹"
        ),
    );
    pause_capped_task(store, team_id, member_session_id, task_id, code);
}

/// 同一任務達到自動通知輪數上限仍未完成：僅當任務仍在 `running` 時照 `team report --status blocked` 路徑標為已暫停，
/// 寫入 `task_blocked` 事件使頁面顯示「已暂停」並列入使用者待處理（成員已標 `done` 待驗收或處於 `waiting_approval` 等狀態不覆寫）。
fn pause_capped_task(
    store: &Store,
    team_id: &str,
    member_session_id: &str,
    task_id: &str,
    fallback_code: &str,
) {
    let Ok(tasks) = load_tasks(store, team_id) else {
        return;
    };
    let Some(task) = tasks.into_iter().find(|t| t.id == task_id) else {
        return;
    };
    if task.status != "running" {
        return;
    }
    if let Err(error) = report_task_status(store, &task.id, "blocked") {
        crate::log_warn!("未能将达到通知上限的任务标为已暂停：{error:#}");
        return;
    }
    let code = if task.code.is_empty() {
        fallback_code
    } else {
        task.code.as_str()
    };
    let reason = if code.is_empty() {
        format!(
            "任务已连续 {TASK_NOTICE_LIMIT} 轮自动通知统筹仍未完成，已暂停这项任务的自动通知，请查看"
        )
    } else {
        format!(
            "任务 {code} 已连续 {TASK_NOTICE_LIMIT} 轮自动通知统筹仍未完成，已暂停这项任务的自动通知，请查看"
        )
    };
    let session_id = task
        .assignee_session_id
        .as_deref()
        .or(Some(member_session_id));
    if append_event(
        store,
        team_id,
        "task_blocked",
        session_id,
        Some(&task.id),
        json!({
            "text": reason,
            "summary": clip_turn_summary(&reason, 299),
            "taskCode": task.code,
            "taskTitle": task.title,
            "status": "blocked",
        }),
    )
    .is_ok()
    {
        bump_revision();
    }
}

/// 統籌回報 `running` 或使用者在頁面重試、轉派該任務時，僅將該項任務的自動通知計數歸零並恢復自動通知。
pub(super) fn reset_task_notices(team_id: &str, task_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.per_task.remove(task_id);
        entry.capped.remove(task_id);
    }
}

#[cfg(test)]
pub(super) fn task_notice_state(team_id: &str, task_id: &str) -> (u32, bool) {
    boxes()
        .get(team_id)
        .map(|entry| {
            (
                entry.per_task.get(task_id).copied().unwrap_or(0),
                entry.capped.contains(task_id),
            )
        })
        .unwrap_or((0, false))
}

/// 成功排入使用者訊息後，標記既有積存進展於使用者回合結束後獨立補送。
pub(super) fn leader_user_message_queued(team_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        for notice in &mut entry.pending {
            // 角色說明、改名附在使用者訊息前面送（見 [`role_updates_for_message`]），不在這一輪結束後另開一輪。
            if !matches!(notice.kind, NoticeKind::RoleUpdated | NoticeKind::Renamed) {
                notice.after_user = true;
            }
        }
    }
}

/// 統籌這一則帶著團隊說明（第一次啟動）：說明裡已是新的成員名單，待送的改名通知不再送。
pub(super) fn drop_renames(team_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry
            .pending
            .retain(|notice| notice.kind != NoticeKind::Renamed);
    }
}

/// 關掉通知、歸檔、刪掉團隊：放掉暫存的進展與計數。
pub(super) fn forget_notices(store: &Store, team_id: &str) {
    clear_notice_memory(team_id);
    if let Err(error) = store.0.lock().unwrap().execute(
        "DELETE FROM team_leader_notice_buffer WHERE team_id=?1",
        [team_id],
    ) {
        crate::log_warn!("无法清除交接暂存通知：{error:#}");
    }
    if let Err(error) = verify::discard_team_leader_notices(store, team_id) {
        crate::log_warn!("清除团队待发送的验证通知失败：{error:#}");
    }
}

pub(super) fn clear_notice_memory(team_id: &str) {
    boxes().remove(team_id);
}

/// 與驗證的待通知狀態一併清除，包括尚未載回記憶體的列。
pub(super) fn clear_verification_buffer(
    db: &rusqlite::Connection,
    team_id: &str,
    job_id: Option<&str>,
) -> Result<()> {
    db.execute(
        "DELETE FROM team_leader_notice_buffer WHERE team_id=?1
        AND json_extract(data,'$.verify_job') IS NOT NULL
        AND (?2 IS NULL OR json_extract(data,'$.verify_job')=?2)",
        params![team_id, job_id],
    )?;
    Ok(())
}

/// 呼叫端把這兩步放進取消／重試的交易。額度是成員狀態，只移除任務關聯。
pub(super) fn clear_task_buffer(
    db: &rusqlite::Connection,
    team_id: &str,
    task_id: &str,
) -> Result<()> {
    db.execute("DELETE FROM team_leader_notice_buffer WHERE team_id=?1 AND json_extract(data,'$.task_id')=?2
        AND json_extract(data,'$.kind') NOT IN ('QuotaExhausted','QuotaReset')",params![team_id,task_id])?;
    db.execute("UPDATE team_leader_notice_buffer SET data=json_set(data,'$.task_id',NULL,'$.task_code',NULL,'$.task_title',NULL)
        WHERE team_id=?1 AND json_extract(data,'$.task_id')=?2
        AND json_extract(data,'$.kind') IN ('QuotaExhausted','QuotaReset')",params![team_id,task_id])?;
    Ok(())
}

pub(super) fn clear_role_buffer(
    db: &rusqlite::Connection,
    team_id: &str,
    session_id: &str,
) -> Result<()> {
    db.execute("DELETE FROM team_leader_notice_buffer WHERE team_id=?1 AND json_extract(data,'$.session_id')=?2
        AND json_extract(data,'$.kind')='RoleUpdated'",params![team_id,session_id])?;
    Ok(())
}

// 持久副本已在呼叫端的交易中清除；這些函式只更新記憶體。
pub(super) fn forget_verification_notice(team_id: &str, job_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry
            .pending
            .retain(|notice| notice.verify_job.as_deref() != Some(job_id));
    }
}

/// 只留進行中的團隊（輪詢時呼叫）。
#[cfg(not(test))]
pub(super) fn retain_notices(teams: &[TeamRecord]) {
    boxes().retain(|id, _| teams.iter().any(|team| &team.id == id));
}

pub(super) fn forget_task_notices(team_id: &str, task_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.pending.retain_mut(|notice| {
            if notice.task_id.as_deref() != Some(task_id) {
                return true;
            }
            if matches!(
                notice.kind,
                NoticeKind::QuotaExhausted | NoticeKind::QuotaReset
            ) {
                notice.task_id = None;
                notice.task_code = None;
                notice.task_title = None;
                return true;
            }
            false
        });
    }
}

/// 統籌退回任務（`reopen`）時在交易內清除該任務尚未送出的完成回報暫存列，避免舊週期鍵殘留。
pub(super) fn clear_task_done_buffer(
    db: &rusqlite::Connection,
    team_id: &str,
    task_id: &str,
) -> Result<()> {
    db.execute(
        "DELETE FROM team_leader_notice_buffer
         WHERE team_id=?1
           AND CASE WHEN json_valid(data) THEN json_extract(data,'$.task_id') END = ?2
           AND CASE WHEN json_valid(data) THEN json_extract(data,'$.kind') END = 'Turn'
           AND CASE WHEN json_valid(data) THEN json_extract(data,'$.reported_done') END = 1",
        params![team_id, task_id],
    )?;
    Ok(())
}

/// 統籌退回任務（`reopen`）時清除記憶體中該任務尚未送出的完成回報通知（持久列已於交易內清除）。
pub(super) fn forget_task_done_notices(team_id: &str, task_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.pending.retain(|notice| {
            !(notice.kind == NoticeKind::Turn
                && notice.reported_done
                && notice.task_id.as_deref() == Some(task_id))
        });
    }
}

/// 查出該成員目前尚處於延後等待窗口內的完成回報任務 ID（供 `record_turn_with_work` 優先歸屬本輪剛標完成的任務）。
/// 先讀記憶體並釋放通知匣鎖，再補查持久暫存表，維持不持通知匣鎖進 SQLite 的鎖順序。
pub(super) fn held_done_task_ids(
    store: &Store,
    team_id: &str,
    session_id: &str,
    now_ms: u64,
) -> HashSet<String> {
    let mut ids: HashSet<String> = boxes()
        .get(team_id)
        .map(|entry| {
            entry
                .pending
                .iter()
                .filter(|n| {
                    n.kind == NoticeKind::Turn
                        && n.reported_done
                        && n.session_id == session_id
                        && n.turn_held(now_ms)
                })
                .filter_map(|n| n.task_id.clone())
                .collect()
        })
        .unwrap_or_default();
    let db = store.0.lock().unwrap();
    if let Ok(mut stmt) = db.prepare_cached(
        "SELECT json_extract(data,'$.task_id') FROM team_leader_notice_buffer
         WHERE team_id=?1
           AND json_valid(data)
           AND json_extract(data,'$.session_id')=?2
           AND json_extract(data,'$.kind')='Turn'
           AND json_extract(data,'$.reported_done')=1
           AND json_extract(data,'$.hold_until')>?3
           AND json_extract(data,'$.task_id') IS NOT NULL",
    ) {
        if let Ok(rows) = stmt.query_map(params![team_id, session_id, now_ms as i64], |r| {
            r.get::<_, String>(0)
        }) {
            for id in rows.flatten() {
                ids.insert(id);
            }
        }
    }
    ids
}

pub(super) fn forget_role_notice(team_id: &str, session_id: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.pending.retain(|notice| {
            notice.kind != NoticeKind::RoleUpdated || notice.session_id != session_id
        });
    }
}

/// 暫存的進展（還沒送出的）。
pub(super) fn pending_notices(team_id: &str) -> Vec<Notice> {
    boxes()
        .get(team_id)
        .map(|entry| entry.pending.clone())
        .unwrap_or_default()
}

/// 放進統籌佇列後從暫存移除。一般通知超出篇幅的部分等下一個觸發；可驗收的回合／完成結論不標成被動，
/// 維持主動在下一批送出，避免多成員同時完成時超出 8000 字上限導致後續結論永久滯留。
fn notice_enqueued(team_id: &str, sent: &[Notice], omitted: &[Notice]) {
    let mut all = boxes();
    let Some(entry) = all.get_mut(team_id) else {
        return;
    };
    entry.pending.retain_mut(|p| {
        if sent.iter().any(|done| {
            done.id == p.id || (done.verify_job.is_some() && done.verify_job == p.verify_job)
        }) {
            return false;
        }
        if !(p.kind == NoticeKind::Turn && ((p.reviewable && !p.progress) || p.supplement)) {
            p.deferred |= omitted.iter().any(|later| {
                later.id == p.id || (later.verify_job.is_some() && later.verify_job == p.verify_job)
            });
        }
        true
    });
    entry.held_noted = false;
    entry.failure_noted = false;
    entry.retry_at = 0;
}

fn counted_turn_ids(payload: &Value, legacy_only: bool) -> HashSet<&str> {
    payload["entries"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|entry| {
            (entry["kind"] == "turn"
                && entry["progress"].as_bool() != Some(true)
                && (!legacy_only || entry["attemptId"].is_null()))
            .then(|| entry["taskId"].as_str())
            .flatten()
        })
        .collect()
}

/// 失敗但仍可手動重送的項目也保留名額（中間回報不佔名額）。
fn task_reservations(store: &Store, route: &leadership::Route) -> HashMap<String, u32> {
    let mut reserved = HashMap::new();
    for item in store.session_queue(&route.session_id).unwrap_or_default() {
        if !route.covers_queued(item.leader_route.as_ref()) {
            continue;
        }
        if let Some(notice) = item
            .team_notice
            .filter(|notice| notice.team_id == route.team_id)
        {
            for task in counted_turn_ids(&notice.payload, false) {
                *reserved.entry(task.to_string()).or_default() += 1;
            }
        }
    }
    reserved
}

fn has_task_capacity(
    n: &Notice,
    delivered: &HashMap<String, u32>,
    reserved: &HashMap<String, u32>,
) -> bool {
    !n.counts_toward_limit()
        || n.task_id.as_ref().is_none_or(|id| {
            delivered.get(id).copied().unwrap_or_default()
                + reserved.get(id).copied().unwrap_or_default()
                < TASK_NOTICE_LIMIT
        })
}

/// 同一則送達每個任務只計一次（含舊合併通知附送的可驗收結論；中間進度不扣輪數）。拿著團隊的 `write` 呼叫。
pub(super) fn record_delivery(store: &Store, team_id: &str, payload: &Value) {
    let ids = counted_turn_ids(payload, true);
    if ids.is_empty() {
        return;
    }
    let mut to_cap = Vec::new();
    {
        let mut all = boxes();
        let entry = all.entry(team_id.to_string()).or_default();
        let mut exhausted = HashSet::new();
        for task in ids {
            let count = entry.per_task.entry(task.to_string()).or_default();
            *count += 1;
            if *count >= TASK_NOTICE_LIMIT {
                exhausted.insert(task.to_string());
            }
        }
        // 名額已實際用完，不再留下這些結論讓每秒輪詢反覆檢查；
        // 若第 3 輪在途期間又有新的可驗收結論進入暫存，不能靜默丟棄，同樣觸發上限提示並暫停進行中任務。
        entry.pending.retain(|notice| {
            if notice.kind != NoticeKind::Turn {
                return true;
            }
            let Some(task_id) = notice.task_id.as_deref() else {
                return true;
            };
            if !exhausted.contains(task_id) {
                return true;
            }
            if notice.counts_toward_limit() && entry.capped.insert(task_id.to_string()) {
                to_cap.push((
                    notice.session_id.clone(),
                    task_id.to_string(),
                    notice.task_code.clone().unwrap_or_default(),
                ));
            }
            !notice.counts_toward_limit() && !entry.capped.contains(task_id)
        });
    }
    for (session_id, task_id, code) in to_cap {
        cap_and_pause_task(store, team_id, &session_id, &task_id, &code);
    }
}

pub(super) fn replace_session(team_id: &str, previous: &str, next: &str) {
    if let Some(entry) = boxes().get_mut(team_id) {
        for notice in &mut entry.pending {
            if notice.session_id == previous {
                notice.session_id = next.to_string();
            }
        }
        if let Some(last) = entry.last_member_report.remove(previous) {
            entry.last_member_report.insert(next.to_string(), last);
        }
    }
}

/// 暫存裡還值得送的：一輪做完的那一條，任務在這段時間裡已經驗收（統籌標成完成）或暫停了（你停止、拒絕，會話結束，
/// 這些另有一條）就從暫存拿掉，不再要統籌驗收。
#[cfg(test)]
fn relevant_notices(store: &Store, team_id: &str) -> Vec<Notice> {
    relevant_notices_at(store, team_id, now())
}

fn relevant_notices_at(store: &Store, team_id: &str, now_ms: u64) -> Vec<Notice> {
    let pending = pending_notices(team_id);
    if pending.is_empty() {
        return pending;
    }
    let tasks = load_tasks(store, team_id).unwrap_or_default();
    let interrupted: HashSet<_> = pending
        .iter()
        .filter(|n| matches!(n.kind, NoticeKind::Blocked | NoticeKind::Ended))
        .map(|n| n.session_id.clone())
        .collect();
    let (mut keep, stale): (Vec<Notice>, Vec<Notice>) = pending.into_iter().partition(|notice| {
        notice.kind != NoticeKind::Turn
            || !notice
                .task_id
                .as_deref()
                .and_then(|id| tasks.iter().find(|t| t.id == id))
                .is_some_and(|task| {
                    (task.status == "blocked"
                        && !(notice.verify_hold.is_some()
                            && interrupted.contains(&notice.session_id)))
                        || reviewed(store, task)
                })
    });
    if !stale.is_empty() {
        if let Err(error) = remove_durable(&store.0.lock().unwrap(), team_id, &stale) {
            crate::log_warn!("无法清除已失效的交接通知：{error:#}");
        }
        if let Some(entry) = boxes().get_mut(team_id) {
            entry
                .pending
                .retain(|p| !stale.iter().any(|gone| gone.id == p.id));
        }
    }
    let reserved = leadership::load(store, team_id)
        .ok()
        .and_then(|view| view.route(team_id))
        .map(|route| task_reservations(store, &route))
        .unwrap_or_default();
    let delivered = boxes()
        .get(team_id)
        .map(|entry| entry.per_task.clone())
        .unwrap_or_default();
    let mut invalid = HashSet::new();
    let mut supplemented: HashMap<u64, Notice> = HashMap::new();
    keep.retain_mut(|n| {
        if let (Some(c), Some(task)) = (&n.conclusion, &n.task_id) {
            let db = store.0.lock().unwrap();
            match watchdog::can_count(&db, team_id, task, &c.attempt, &c.cycle, &c.key) {
                Ok(true) => return reserved.get(task).copied().unwrap_or(0) == 0,
                Ok(false) => {
                    let receipt = n.done_followup
                        && watchdog::has_receipt(&db, team_id, task, &c.cycle, &c.key)
                            .unwrap_or(false);
                    drop(db);
                    if receipt && has_substantive_supplement(&n.summary) {
                        n.into_supplement();
                        supplemented.insert(n.id, n.clone());
                        return true;
                    }
                    invalid.insert(n.id);
                    return false;
                }
                Err(error) => {
                    drop(db);
                    crate::log_warn!("无法核对任务通知轮数：{error:#}");
                }
            }
            return false;
        }
        has_task_capacity(n, &delivered, &reserved)
    });
    if !supplemented.is_empty() {
        let mut durable_updates = Vec::new();
        if let Some(entry) = boxes().get_mut(team_id) {
            for p in &mut entry.pending {
                if let Some(updated) = supplemented.get(&p.id) {
                    *p = updated.clone();
                    if let Some(did) = &p.durable_id {
                        durable_updates.push((did.clone(), p.clone()));
                    }
                }
            }
        }
        if !durable_updates.is_empty() {
            if let Err(error) = sync_durable_notices(store, team_id, now_ms, &durable_updates, &[])
            {
                crate::log_warn!("无法更新暂存补充通知：{error:#}");
            }
        }
    }
    if !invalid.is_empty() {
        let removed = pending_notices(team_id)
            .into_iter()
            .filter(|n| invalid.contains(&n.id))
            .collect::<Vec<_>>();
        if let Err(error) = remove_durable(&store.0.lock().unwrap(), team_id, &removed) {
            crate::log_warn!("无法清除已失效的交接通知：{error:#}");
        }
        if let Some(entry) = boxes().get_mut(team_id) {
            entry.pending.retain(|n| !invalid.contains(&n.id));
        }
    }
    // 仍在等待同一輪回覆合併的 `task_done` 通知暫不出隊，留在 pending 等待合併或到期。
    keep.retain(|n| !n.turn_held(now_ms));
    // 重啟後補送或從頁面觸發的驗證可以單獨送，但不能代替成員交結論。
    let ready_members: HashSet<_> = keep
        .iter()
        .filter(|n| n.kind != NoticeKind::Verify && n.kind.urgent() && n.ready_urgent(now_ms))
        .map(|n| n.session_id.clone())
        .collect();
    keep.retain(|n| !n.held() || ready_members.contains(&n.session_id));
    for notice in &mut keep {
        if notice.kind == NoticeKind::Turn
            && notice.verify_hold.is_some()
            && interrupted.contains(&notice.session_id)
        {
            notice.reviewable = false;
        }
    }
    keep
}

#[derive(Clone, Copy)]
enum MemberProgress {
    Inactive,
    Working,
    Idle,
}

fn release_verification_holds(
    entry: &mut NoticeBox,
    active: &HashMap<String, u64>,
    progress: &HashMap<String, MemberProgress>,
    at: u64,
) {
    let had_urgent = entry.pending.iter().any(|n| n.ready_urgent(at));
    let mut released = false;
    for notice in &mut entry.pending {
        let Some(hold) = notice.verify_hold.as_mut().filter(|hold| !hold.released) else {
            continue;
        };
        let phase = progress
            .get(&notice.session_id)
            .copied()
            .unwrap_or(MemberProgress::Inactive);
        hold.released = if let Some(since) = active.get(&notice.session_id) {
            hold.idle_since = None;
            hold.finished_since = None;
            at.saturating_sub(*since) >= VERIFY_WAIT_MS
        } else {
            let finished = *hold.finished_since.get_or_insert(at);
            if hold.inactive_at_finish
                || matches!(phase, MemberProgress::Inactive)
                || at.saturating_sub(finished) >= VERIFY_FOLLOWUP_MS
            {
                true
            } else if matches!(phase, MemberProgress::Working) {
                hold.idle_since = None;
                false
            } else {
                let start = hold.idle_since.get_or_insert(at);
                at.saturating_sub(*start) >= VERIFY_IDLE_MS
            }
        };
        released |= hold.released;
    }
    if released {
        if !had_urgent {
            entry.first_at = at;
        }
        entry.last_at = at;
    }
}

fn check_verification_holds(
    sessions: &Manager,
    store: &Store,
    team: &str,
    members: &[TeamMemberRecord],
    at: u64,
) {
    let due = boxes()
        .get(team)
        .is_some_and(|entry| entry.pending.iter().any(Notice::held));
    if !due {
        return;
    }
    let active = verify::active_requesters(store, team).unwrap_or_else(|error| {
        let mut all = boxes();
        if let Some(entry) = all.get_mut(team) {
            if entry
                .verify_warning_at
                .is_none_or(|last| at.saturating_sub(last) >= NOTICE_RETRY_MS)
            {
                entry.verify_warning_at = Some(at);
                crate::log_warn!("未能读取成员的验证状态，按无进行中的验证处理：{error:#}");
            }
        }
        HashMap::new()
    });
    let progress = members
        .iter()
        .map(|member| {
            let phase = if member.on_vacation() || member.sleeping_at.is_some() {
                MemberProgress::Inactive
            } else if let Some(runtime) = running_runtime(sessions, &member.session_id) {
                match runtime.cli.lock().unwrap().map(|(cli, _)| cli) {
                    Some(CliState::Busy | CliState::Background | CliState::Waiting) => {
                        MemberProgress::Working
                    }
                    _ => MemberProgress::Idle,
                }
            } else {
                MemberProgress::Inactive
            };
            (member.session_id.clone(), phase)
        })
        .collect();
    if let Some(entry) = boxes().get_mut(team) {
        release_verification_holds(entry, &active, &progress, at);
    }
}

fn task_label(notice: &Notice) -> String {
    match (notice.task_code.as_deref(), notice.task_title.as_deref()) {
        (Some(code), Some(title)) if !title.is_empty() => format!("任务 {code}「{title}」"),
        (Some(code), _) => format!("任务 {code}"),
        _ => "任务".to_string(),
    }
}

/// 通知裡的一條。
fn entry_text(notice: &Notice, command: &str) -> String {
    let task = task_label(notice);
    let member = &notice.member;
    match notice.kind {
        NoticeKind::Verify => notice.summary.clone(),
        NoticeKind::RoleUpdated => format!(
            "「{member}」的角色说明已更新\n\n{}",
            if notice.summary.is_empty() {
                "角色说明已清除。"
            } else {
                &notice.summary
            },
        ),
        NoticeKind::Turn if notice.supplement => {
            let files = notice
                .files
                .filter(|(count, _)| *count > 0)
                .map(|(count, scope)| format!("（{}）", files_text(count as u64, Some(scope))))
                .unwrap_or_default();
            let mut text = format!("「{member}」对{task}完成回报的补充{files}。");
            if !notice.summary.is_empty() {
                text.push_str(&format!("\n\n补充内容：\n\n{}", notice.summary));
            }
            text
        }
        NoticeKind::Turn => {
            let files = notice
                .files
                .filter(|(count, _)| *count > 0)
                .map(|(count, scope)| format!("（{}）", files_text(count as u64, Some(scope))))
                .unwrap_or_default();
            let done_tag = if notice.reported_done {
                "（已回报完成，待验收）"
            } else {
                ""
            };
            let mut text = format!("「{member}」完成了{task}的一轮工作{files}{done_tag}。");
            if !notice.summary.is_empty() {
                text.push_str(&format!("\n\n结论：\n\n{}", notice.summary));
            }
            if let Some(code) = notice.task_code.as_deref().filter(|_| notice.reviewable) {
                let command = format!(
                    "{command} team report --task {code} --status done --summary \"验收结论\""
                );
                text.push_str(&format!(
                    "\n\n验收通过：{}",
                    notice_markdown::inline_code(&command)
                ));
            }
            text
        }
        NoticeKind::Ended => format!("「{member}」的会话已结束，{task}已暂停。"),
        NoticeKind::Blocked if notice.summary.is_empty() => format!("「{member}」报告{task}受阻。"),
        NoticeKind::Blocked => format!("「{member}」报告{task}受阻：\n\n{}", notice.summary),
        NoticeKind::Stopped => format!("用户已停止「{member}」的{task}，任务已暂停。"),
        NoticeKind::Cancelled => format!("用户已取消「{member}」的{task}，不再处理。"),
        NoticeKind::Denied => format!("用户拒绝了「{member}」的权限请求，{task}已暂停。"),
        NoticeKind::Deleted => format!("用户已删除「{member}」的会话，{task}已暂停。"),
        NoticeKind::QuotaExhausted => {
            let label = notice
                .quota
                .as_ref()
                .map(|quota| quota.label.as_str())
                .unwrap_or("");
            let reset = notice.quota.as_ref().and_then(|quota| quota.resets_at);
            let unfinished = if notice.task_id.is_some() {
                format!("；{task}尚未完成，任务状态未更改")
            } else {
                String::new()
            };
            format!(
                "成员「{member}」的{label}额度已用完{}{unfinished}。",
                quota::reset_text(reset)
            )
        }
        NoticeKind::QuotaReset => format!(
            "成员「{member}」的{}额度已重置，可以继续{task}。",
            notice
                .quota
                .as_ref()
                .map(|quota| quota.label.as_str())
                .unwrap_or("")
        ),
        NoticeKind::VacationStarted
        | NoticeKind::VacationEnded
        | NoticeKind::WakeDelayed
        | NoticeKind::MemoryLimit
        | NoticeKind::WaitResolved => notice.summary.clone(),
        NoticeKind::Renamed => format!(
            "成员「{}」已更名为「{member}」，分派时使用新名称。",
            notice.summary
        ),
        NoticeKind::MemberReport if notice.summary.is_empty() => {
            format!("「{member}」提交未关联任务的汇报。")
        }
        NoticeKind::MemberReport => {
            format!("「{member}」提交未关联任务的汇报：\n\n{}", notice.summary)
        }
    }
}

/// 送給統籌的通知：外層是編號清單；結論與驗收是同一項裡各自的區塊。
#[cfg(test)]
pub(super) fn notice_text(notices: &[Notice], command: &str) -> String {
    let omitted = notices.len().saturating_sub(NOTICE_MAX_ITEMS);
    render_notice(&notices[omitted..], command, Shell::Posix, omitted)
}

/// `command` 是協調命令的開頭（見 `command_base`），`shell` 是收通知的統籌用的殼層：例子裡的參數照它跳脫。
fn render_notice(notices: &[Notice], command: &str, shell: Shell, omitted: usize) -> String {
    let mut lines = vec![format!(
        "{}成员有新的进展{}：",
        super::headers::NOTICE,
        super::headers::AUTO_SENT_NOTE
    )];
    for (index, notice) in notices.iter().enumerate() {
        // 結論原有的縮排完整保留，驗收行只縮排到外層，不能變成結論最後一個清單項的續段。
        lines.push(String::new());
        lines.push(notice_markdown::list_item(
            &format!("{}. ", index + 1),
            &entry_text(notice, command),
        ));
    }
    if omitted > 0 {
        lines.push(String::new());
        lines.push(format!(
            "（另有 {omitted} 条进展暂存，将通过后续的团队通知发送）"
        ));
    }
    lines.push("\n接下来：\n".to_string());
    let has = |kinds: &[NoticeKind]| notices.iter().any(|n| kinds.contains(&n.kind));
    if notices
        .iter()
        .any(|n| n.kind == NoticeKind::Turn && n.reviewable)
    {
        lines.push(
            "- 检查结果，验收通过时运行上面的命令将任务标为完成；需要返工或继续时用 team assign 分派新的任务。"
                .to_string(),
        );
    }
    if has(&[NoticeKind::Ended, NoticeKind::Blocked]) {
        lines.push("- 已暂停的任务可用 team assign 分派给其他成员。".to_string());
    }
    if has(&[NoticeKind::Stopped, NoticeKind::Denied, NoticeKind::Deleted]) {
        lines.push("- 用户停止或拒绝的任务，请等待用户的指示，不要自动重新分派。".to_string());
    }
    if has(&[NoticeKind::QuotaExhausted]) {
        lines.push(
            "- 可等待额度重置，或用 team assign 将工作转交其他成员；不要将尚未完成的任务标为完成。"
                .to_string(),
        );
    }
    if has(&[NoticeKind::QuotaReset]) {
        for notice in notices
            .iter()
            .filter(|notice| notice.kind == NoticeKind::QuotaReset)
        {
            if let Some(code) = &notice.task_code {
                // 成員名稱放不進這種殼層時改用會話 ID；仍放不進就只寫用 team assign。
                let to = shell_word(shell, &notice.member)
                    .or_else(|| shell_word(shell, &notice.session_id));
                let title = shell_word(shell, &format!("继续 {code}"));
                if let (Some(to), Some(title)) = (to, title) {
                    lines.push(format!("- 可以运行 {command} team assign --to {to} --title {title} 让成员继续，或等待用户决定。"));
                } else {
                    lines.push("- 可以用 team assign 让成员继续，或等待用户决定。".to_string());
                }
            } else {
                lines.push("- 可以用 team assign 让成员继续，或等待用户决定。".to_string());
            }
        }
    }
    if has(&[NoticeKind::Cancelled]) {
        lines.push("- 已取消的任务不再处理，请勿重新分派。".into());
    }
    if has(&[NoticeKind::VacationStarted]) {
        lines.push("- 休假中的成员不能分派；如需提前推进被搁置的任务，请改派其他成员。".into());
    }
    if has(&[NoticeKind::VacationEnded]) {
        lines.push("- 已销假的成员恢复可分派状态，原队列中剩余的任务会自动恢复送达。".into());
    }
    if has(&[NoticeKind::WakeDelayed]) {
        lines.push(
            "- 资源恢复后将自动唤醒成员并送达队列中的任务；也可由用户在页面强制唤醒或将任务转派给其他成员。"
                .into(),
        );
    }
    if has(&[NoticeKind::MemoryLimit]) {
        lines.push("- 成员的编译、测试与预览应放到编译机执行；本机的成员会话有内存上限。".into());
    }
    if has(&[NoticeKind::WaitResolved]) {
        lines.push("- 用户已在流程页选定共同等待的方案，请按此决策继续推进受影响的工作。".into());
    }
    if has(&[NoticeKind::MemberReport]) {
        lines.push(
            "- 未关联任务的汇报已记入团队时间线，如需查看完整内容或跟进，请查阅时间线或使用 team status。"
                .into(),
        );
    }
    lines.push(format!("- 查看全部成员与任务：{command} team status"));
    lines.join("\n")
}

/// 時間線上的一條，很短。
fn short_text(notice: &Notice) -> String {
    let member = &notice.member;
    let code = notice.task_code.as_deref().unwrap_or("任务");
    match notice.kind {
        NoticeKind::Verify => notice.summary.clone(),
        NoticeKind::RoleUpdated => format!("「{member}」的角色说明已更新"),
        NoticeKind::Turn if notice.supplement => {
            format!("「{member}」补充了 {code} 的完成说明")
        }
        NoticeKind::Turn => format!("「{member}」完成了 {code} 的一轮工作"),
        NoticeKind::Ended => format!("「{member}」的会话已结束，{code} 已暂停"),
        NoticeKind::Blocked => format!("「{member}」报告 {code} 受阻"),
        NoticeKind::Stopped => format!("「{member}」的 {code} 已停止"),
        NoticeKind::Cancelled => format!("「{member}」的 {code} 已取消"),
        NoticeKind::Denied => format!("「{member}」的权限请求被拒绝，{code} 已暂停"),
        NoticeKind::Deleted => format!("「{member}」的会话已删除，{code} 已暂停"),
        NoticeKind::QuotaExhausted => format!("「{member}」的额度已用完"),
        NoticeKind::QuotaReset => format!("「{member}」的额度已重置"),
        NoticeKind::VacationStarted => format!("「{member}」开始休假"),
        NoticeKind::VacationEnded => format!("「{member}」已销假"),
        NoticeKind::WakeDelayed => format!("「{member}」暂缓唤醒（等待资源）"),
        NoticeKind::MemoryLimit => format!("「{member}」的进程超过内存上限"),
        NoticeKind::Renamed => format!("「{}」已更名为「{member}」", notice.summary),
        NoticeKind::WaitResolved => notice
            .summary
            .lines()
            .next()
            .unwrap_or(&notice.summary)
            .to_string(),
        NoticeKind::MemberReport => format!("「{member}」提交未关联任务的汇报"),
    }
}

/// 送出時寫在時間線上的那一句：一條寫是什麼事，好幾條合成一則時列出成員與任務。`with_message` 是跟著你給統籌的
/// 訊息一起送的。
pub(super) fn notice_line(notices: &[Notice], with_message: bool) -> String {
    let head = if with_message {
        "已随你的消息通知统筹"
    } else {
        "已通知统筹"
    };
    if let [one] = notices {
        return format!("{head}：{}", short_text(one));
    }
    let list = notices
        .iter()
        .map(|n| match n.task_code.as_deref() {
            Some(code) => format!("「{}」{code}", n.member),
            None => format!("「{}」", n.member),
        })
        .collect::<Vec<_>>()
        .join("、");
    format!("{head} {} 条成员进展：{list}", notices.len())
}

/// 送出時那一筆時間線事件的內容。
pub(super) fn notice_payload(notices: &[Notice], with_message: bool) -> Value {
    json!({
        "text": notice_line(notices, with_message),
        "notice": true,
        "markdown": true,
        "withMessage": with_message,
        "entries": notices
            .iter()
            .map(|n| json!({
                "sessionId": n.session_id,
                "member": n.member,
                "taskId": n.task_id,
                "taskCode": n.task_code,
                "taskTitle": n.task_title,
                "detail": (!n.summary.is_empty()).then_some(&n.summary),
                "kind": n.kind.as_str(),
                "verifyJobId": n.verify_job,
                "progress": n.progress,
                "reviewable": n.reviewable,
                "attemptId": n.conclusion.as_ref().map(|c| &c.attempt),
                "cycleId": n.conclusion.as_ref().map(|c| &c.cycle),
                "conclusionKey": n.conclusion.as_ref().map(|c| &c.key),
                "quota": n.quota,
            }))
            .collect::<Vec<_>>(),
    })
}

/// 成員角色說明的修改與改名附在使用者訊息前面送（統籌讀你的訊息前就知道新的說明與名稱）；其他種類一律留待
/// 獨立通知。
pub(super) fn role_updates_for_message(
    team: &TeamRecord,
    command: &str,
    shell: Shell,
) -> Option<NoticeBatch> {
    if !team.notify_leader {
        return None;
    }
    let roles = pending_notices(&team.id)
        .into_iter()
        .filter(|n| {
            matches!(n.kind, NoticeKind::RoleUpdated | NoticeKind::Renamed)
                && n.durable_id.is_none()
        })
        .collect::<Vec<_>>();
    (!roles.is_empty()).then(|| notification_batch(roles, command, shell))
}

pub(super) fn role_update_preface(briefing: Option<&str>, roles: &NoticeBatch) -> (String, usize) {
    let briefing = briefing.unwrap_or_default();
    let prefix = briefing.strip_suffix(USER_LINE).unwrap_or(briefing);
    (
        format!("{prefix}{}\n\n{USER_LINE}", roles.text),
        prefix.chars().count(),
    )
}

#[cfg(test)]
pub(super) fn preview_pending(
    store: &Store,
    team: &TeamRecord,
    command: &str,
) -> Option<NoticeBatch> {
    if !team.notify_leader {
        return None;
    }
    let notices = relevant_notices(store, &team.id);
    (!notices.is_empty()).then(|| notification_batch(notices, command, Shell::Posix))
}

pub(super) struct NoticeBatch {
    pub(super) text: String,
    pub(super) shown: Vec<Notice>,
    omitted: Vec<Notice>,
}

impl NoticeBatch {
    pub(super) fn enqueued(&self, team_id: &str) {
        notice_enqueued(team_id, &self.shown, &self.omitted);
    }
}

/// 角色全文不能截短；超出一則上限時，未列出的通知仍保留在暫存。
fn notification_batch(mut notices: Vec<Notice>, command: &str, shell: Shell) -> NoticeBatch {
    // 共用驗證結果只顯示一次；若其中一位已觸發保底，保留可獨立送出的那一條。
    let urgent_jobs: HashSet<_> = notices
        .iter()
        .filter(|n| n.urgent())
        .filter_map(|n| n.verify_job.clone())
        .collect();
    let mut jobs = HashSet::new();
    notices.retain(|n| {
        n.verify_job
            .as_ref()
            .is_none_or(|id| (!urgent_jobs.contains(id) || n.urgent()) && jobs.insert(id.clone()))
    });
    let mut candidates = notices.clone();
    if notices.len() > NOTICE_MAX_ITEMS {
        if notices.iter().any(|n| n.kind == NoticeKind::RoleUpdated) {
            notices.truncate(NOTICE_MAX_ITEMS);
        } else {
            // 保留最新的可獨立送出通知，不能只送前置的驗證資料卻漏掉結論。
            let cut = notices.len() - NOTICE_MAX_ITEMS;
            let trigger = notices
                .iter()
                .rposition(Notice::urgent)
                .filter(|index| *index < cut)
                .map(|index| notices[index].clone());
            notices.drain(..cut);
            if let Some(trigger) = trigger {
                notices.remove(0);
                notices.insert(0, trigger);
            }
        }
    }
    loop {
        let text = render_notice(&notices, command, shell, candidates.len() - notices.len());
        if notices.len() <= 1 || text.chars().count() <= crate::queue::TEXT_LIMIT {
            candidates.retain(|later| !notices.iter().any(|n| n.id == later.id));
            return NoticeBatch {
                text,
                shown: notices,
                omitted: candidates,
            };
        }
        // 至少保留一個本來就應該送的通知；其他沒列進正文的留在暫存，也不扣次數。
        let index = notices
            .iter()
            .rposition(|n| !n.urgent())
            .unwrap_or(notices.len() - 1);
        notices.remove(index);
    }
}

/// 輪詢看完一個團隊的成員之後，通知要怎麼辦。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum NoticeStep {
    /// 沒事、已送出，或先等著（統籌在忙、拿不到鎖）。
    Done,
    /// 統籌休眠中：由呼叫的一方在背景喚醒再送（啟動 CLI 要幾秒，不卡住每秒的輪詢）。
    Wake,
}

/// 已排入或剛交給 CLI 的輸入優先，含前一則自動通知。下一批暫存到這輪結束。
/// 統籌處於 Idle 或 Background（停在輸入框可接收輸入，含背景命令、背景工作或等待背景子代理）皆可接收；
/// Busy（模型執行中）與 Waiting（等待使用者批准、回答或啟動選項）暫存。
fn leader_accepts_notice(runtime: &Runtime, at: u64) -> bool {
    let cli = *runtime.cli.lock().unwrap();
    if matches!(cli, Some((CliState::Busy | CliState::Waiting, _)))
        || runtime.sending.load(Ordering::Relaxed) > 0
    {
        return false;
    }
    let queue = runtime.queue.lock().unwrap();
    if queue.waiting() || queue.automatic_blocked_by_failure() {
        return false;
    }
    // 正常回合以新的 Idle／Background 為準；若 CLI 沒回報回合（例如本地命令），沿用佇列的接手等待時間。
    let entered = runtime.entered.load(Ordering::Relaxed);
    matches!(cli, Some((CliState::Idle | CliState::Background, since)) if since > entered)
        || (queue.at_rest(at) && at.saturating_sub(entered) >= crate::queue::PICKUP_MS)
}

/// 每秒的輪詢在看過一個團隊的成員之後呼叫：該送了就送。統籌在跑、可接收輸入（Idle 或 Background）時直接放進它的佇列；
/// 正在工作、等你處理時等它空下來；休眠時傳回 `Wake`；待啟動或已結束時暫存，時間線寫一次。不能拿著團隊的鎖呼叫。
pub(super) fn notice_step(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    now_ms: u64,
) -> NoticeStep {
    if !team.notify_leader {
        if boxes().contains_key(&team.id) {
            forget_notices(store, &team.id);
        }
        return NoticeStep::Done;
    }
    {
        let locks = team_locks(&team.id);
        let _write = match locks.write.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(error)) => error.into_inner(),
            Err(TryLockError::WouldBlock) => return NoticeStep::Done,
        };
        if let Err(error) = load_released_notices(store, &team.id) {
            crate::log_warn!("无法读取交接暂存通知：{error:#}");
            return NoticeStep::Done;
        }
    }
    if !boxes()
        .get(&team.id)
        .is_some_and(|entry| entry.ready(now_ms) || entry.pending.iter().any(Notice::held))
    {
        return NoticeStep::Done;
    }
    let Ok(members) = load_members(store, &team.id) else {
        return NoticeStep::Done;
    };
    let Some(route) = leadership::load(store, &team.id)
        .ok()
        .and_then(|view| view.route(&team.id))
    else {
        return NoticeStep::Done;
    };
    let Some(leader) = members
        .iter()
        .find(|member| member.session_id == route.session_id)
    else {
        return NoticeStep::Done;
    };
    check_verification_holds(sessions, store, &team.id, &members, now_ms);
    {
        let all = boxes();
        let Some(entry) = all.get(&team.id).filter(|entry| entry.ready(now_ms)) else {
            return NoticeStep::Done;
        };
        // 只有被名額擋住的結論時，不叫醒休眠統籌。待送項目撤回後，名額會自然釋出。
        if entry
            .pending
            .iter()
            .filter(|n| n.ready_urgent(now_ms))
            .all(|n| n.counts_toward_limit() && n.task_id.is_some())
        {
            drop(all);
            let reserved = task_reservations(store, &route);
            if !boxes().get(&team.id).is_some_and(|entry| {
                entry.ready(now_ms)
                    && entry.pending.iter().any(|n| {
                        n.ready_urgent(now_ms) && has_task_capacity(n, &entry.per_task, &reserved)
                    })
            }) {
                return NoticeStep::Done;
            }
        }
    };
    if let Some(runtime) = running_runtime(sessions, &leader.session_id) {
        if !leader_accepts_notice(&runtime, now_ms) {
            return NoticeStep::Done;
        }
        // 派發、喚醒正在進行（拿著 `slow`）：等下一秒，送的時候照最新的。
        let locks = team_locks(&team.id);
        let _slow = match locks.slow.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return NoticeStep::Done,
        };
        deliver_or_note(sessions, store, &team.id, now_ms);
        return NoticeStep::Done;
    }
    if !is_pending_session(&leader.session_id) && leader.sleeping_at.is_some() {
        if outbox::owns_wake(store, &team.id) {
            return NoticeStep::Done;
        }
        if !relevant_notices_at(store, &team.id, now_ms)
            .iter()
            .any(|n| {
                n.ready_urgent(now_ms)
                    && !(n.kind == NoticeKind::Turn && n.progress && !n.supplement)
            })
        {
            return NoticeStep::Done;
        }
        let mut all = boxes();
        return match all.get_mut(&team.id) {
            Some(entry) if !entry.waking => {
                entry.waking = true;
                entry.wake_route = Some(route);
                NoticeStep::Wake
            }
            _ => NoticeStep::Done,
        };
    }
    // 待啟動、已結束：不替你啟動，恢復後另外送。
    let first = boxes()
        .get_mut(&team.id)
        .is_some_and(|entry| !std::mem::replace(&mut entry.held_noted, true));
    if first {
        note(
            store,
            &team.id,
            None,
            "统筹未在运行，成员的进展已暂存，统筹恢复后将另行通知".to_string(),
        );
    }
    NoticeStep::Done
}

/// 在背景喚醒休眠的統籌再送（`notice_step` 傳回 `Wake` 之後）。等得到團隊的 `slow`。
pub(super) fn wake_and_notify(sessions: &Manager, store: &Store, team_id: &str) {
    {
        let locks = team_locks(team_id);
        let _slow = hold(&locks.slow);
        let route = boxes()
            .get(team_id)
            .and_then(|entry| entry.wake_route.clone());
        if route.is_some_and(|route| route.require(&store.0.lock().unwrap()).is_ok()) {
            deliver_or_note(sessions, store, team_id, now());
        }
    }
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.waking = false;
        entry.wake_route = None;
    }
}

/// 送出暫存的進展；送不進去時記日誌、時間線寫一次原因，過一陣再試。拿著團隊的 `slow` 呼叫。
fn deliver_or_note(sessions: &Manager, store: &Store, team_id: &str, now_ms: u64) {
    match deliver_pending_at(sessions, store, team_id, now_ms) {
        Ok(_) => {}
        Err(error) => {
            let reason = describe(&error);
            crate::log_warn!("团队未能通知统筹：{reason}");
            let first = {
                let mut all = boxes();
                all.get_mut(team_id).is_some_and(|entry| {
                    entry.retry_at = now() + NOTICE_RETRY_MS;
                    !std::mem::replace(&mut entry.failure_noted, true)
                })
            };
            if first {
                note(store, team_id, None, format!("未能通知统筹：{reason}"));
            }
        }
    }
}

/// 把暫存的進展合成一則送進統籌的佇列（統籌休眠時先喚醒），時間線寫一句。拿著團隊的 `slow` 呼叫：喚醒要啟動 CLI，
/// 跟派發、休眠錯開。傳回有沒有送。
#[cfg(test)]
pub(super) fn deliver_pending(sessions: &Manager, store: &Store, team_id: &str) -> Result<bool> {
    deliver_pending_at(sessions, store, team_id, now())
}

fn deliver_pending_at(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    now_ms: u64,
) -> Result<bool> {
    let Some(team) = load_team(store, team_id)?.filter(|t| t.status != "archived") else {
        forget_notices(store, team_id);
        return Ok(false);
    };
    if !team.notify_leader {
        forget_notices(store, team_id);
        return Ok(false);
    }
    let locks = team_locks(team_id);
    {
        let _write = hold(&locks.write);
        load_released_notices(store, team_id)?;
        // 只剩你自己做的（停止、拒絕、刪除）：不為它開統籌的一輪，留著跟下一則一起送。
        if !relevant_notices_at(store, team_id, now_ms)
            .iter()
            .any(|n| n.ready_urgent(now_ms))
        {
            return Ok(false);
        }
    }
    let mut members = load_members(store, team_id)?;
    let Some(route) = leadership::load(store, team_id)?.route(team_id) else {
        return Ok(false);
    };
    let Some(index) = members
        .iter()
        .position(|m| m.session_id == route.session_id)
    else {
        return Ok(false);
    };
    let (leader_session, _) = ensure_member_running(sessions, store, &team, &mut members[index])
        .context("未能唤醒统筹")?;
    let briefing = briefing_for_meta(sessions, store, &team, &members, &members[index]);
    let _write = hold(&locks.write);
    load_released_notices(store, team_id)?;
    let route = route.after_wake(&store.0.lock().unwrap(), &leader_session)?;
    if !running_runtime(sessions, &leader_session)
        .is_some_and(|runtime| leader_accepts_notice(&runtime, now()))
    {
        return Ok(false);
    }
    let notices = relevant_notices_at(store, team_id, now_ms);
    if !notices.iter().any(|n| n.ready_urgent(now_ms)) {
        return Ok(false);
    }
    let shell = shell_of(sessions, &leader_session);
    let batch = notification_batch(notices, &command_base(sessions, shell), shell);
    // 團隊說明還沒送過（統籌從頁面喚醒、還沒收到團隊的訊息）：接在前面，通知不是你的訊息，不寫最後那一行。
    let briefing = briefing.as_ref().map(Briefing::without_user_line);
    let (parts, origins) = briefed_parts_with_origin(
        briefing.as_ref(),
        &batch.text,
        crate::message_origin::QueuedOrigin::tapcode(crate::message_origin::TapCodeKind::Notice),
    );
    let runtime = running_runtime(sessions, &leader_session).context("统筹会话未在运行")?;
    runtime.queue.lock().unwrap().push_to_leader_with_origins(
        &parts,
        now(),
        crate::queue::QueueOrigin::Team {
            kind: crate::queue::TeamKind::Notice,
        },
        Some((
            parts.len() - 1,
            crate::queue::TeamNoticeDelivery {
                team_id: team_id.into(),
                payload: notice_payload(&batch.shown, false),
            },
        )),
        Some(&origins),
        &route,
        |db, _| {
            write_briefed(db, team_id, &leader_session, Some(now()))?;
            remove_durable(db, team_id, &batch.shown)
        },
    )?;
    runtime.touch();
    sessions.changed.notify_waiters();
    batch.enqueued(team_id);
    bump_revision();
    Ok(true)
}

/// 測試用：讓暫存的看起來已經等了 `ms`（不必真的等 5 秒或 30 秒）。
#[cfg(test)]
pub(super) fn age_notices(team_id: &str, ms: u64) {
    if let Some(entry) = boxes().get_mut(team_id) {
        entry.first_at = entry.first_at.saturating_sub(ms);
        entry.last_at = entry.last_at.saturating_sub(ms);
        for n in &mut entry.pending {
            if let Some(until) = n.hold_until.as_mut() {
                *until = until.saturating_sub(ms);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{sample_member, task, team, temp_store};
    use super::*;

    fn turn(member: &TeamMemberRecord, task: &TeamTask) -> Notice {
        Notice::new(NoticeKind::Turn, member, Some(task))
            .summary("已在 README 末尾加入一行说明。\n其他文件未改动。")
            .files(Some((1, "turn")))
    }

    #[test]
    fn renames_wait_for_the_next_notice_and_tell_the_leader_the_new_name() {
        let store = temp_store();
        let team = team("rename-notice");
        insert_team(&store, &team).unwrap();
        let mut member = sample_member(&team.id, "dev", "前端", "member", false, 1);
        // 不急：不自己開統籌的一輪，跟著下一則通知送。
        assert!(!NoticeKind::Renamed.urgent());
        assert!(!NoticeKind::WakeDelayed.urgent());
        member.display_name = "界面开发".into();
        assert!(queue_notice(
            &store,
            &team,
            &member,
            Notice::renamed(&member, "前端")
        ));
        // 同一位成員再改一次：兩條都留著，看得到從哪個名稱改來。
        let mut again = member.clone();
        again.display_name = "界面主力".into();
        assert!(queue_notice(
            &store,
            &team,
            &again,
            Notice::renamed(&again, "界面开发")
        ));
        let pending = pending_notices(&team.id);
        assert_eq!(pending.len(), 2);
        assert_eq!(
            entry_text(&pending[0], "tap-code-server"),
            "成员「前端」已更名为「界面开发」，分派时使用新名称。"
        );
        assert_eq!(short_text(&pending[1]), "「界面开发」已更名为「界面主力」");
        // 使用者訊息排進統籌佇列時改名不標 after_user（不在這一輪結束後另開一輪），附在使用者訊息前面送。
        leader_user_message_queued(&team.id);
        assert!(pending_notices(&team.id)
            .iter()
            .all(|n| !n.after_user && !n.urgent()));
        let batch = role_updates_for_message(&team, "tap-code-server", Shell::Posix).unwrap();
        assert_eq!(batch.shown.len(), 2);
        assert!(batch
            .text
            .contains("成员「前端」已更名为「界面开发」，分派时使用新名称。"));
        // 第一次啟動帶團隊說明時丟掉。
        drop_renames(&team.id);
        assert!(pending_notices(&team.id).is_empty());
        clear_notice_memory(&team.id);
    }

    #[test]
    fn role_updates_merge_per_member_and_large_updates_keep_their_full_text() {
        let store = temp_store();
        let team = team("role-batch");
        insert_team(&store, &team).unwrap();
        let first = sample_member(&team.id, "first", "架构师", "member", false, 1);
        let second = sample_member(&team.id, "second", "开发", "member", false, 2);
        let architecture = format!("{}\n方案末尾", "界".repeat(3995));
        let development = "實".repeat(4000);
        for (member, prompt) in [
            (&first, "较早的说明"),
            (&first, architecture.as_str()),
            (&second, development.as_str()),
        ] {
            assert!(queue_notice(
                &store,
                &team,
                member,
                Notice::role_updated(member, prompt)
            ));
        }
        assert_eq!(pending_notices(&team.id).len(), 2);
        let task = task(&team.id, "progress", &second.session_id, "running");
        assert!(queue_notice(&store, &team, &second, turn(&second, &task)));
        let batch = role_updates_for_message(&team, "tap-code-server", Shell::Posix).unwrap();
        let text = &batch.text;
        assert_eq!(batch.shown.len(), 1);
        assert!(text.contains(&architecture.replace('\n', "\n   ")));
        assert!(!text.contains("较早的说明"));
        assert!(!text.contains("README"));
        assert!(text.chars().count() <= crate::queue::TEXT_LIMIT);
        batch.enqueued(&team.id);
        let batch = role_updates_for_message(&team, "tap-code-server", Shell::Posix).unwrap();
        let text = &batch.text;
        assert_eq!(batch.shown.len(), 1);
        assert!(text.contains(&development));
        batch.enqueued(&team.id);
        assert_eq!(pending_notices(&team.id)[0].kind, NoticeKind::Turn);
        assert_eq!(
            entry_text(&Notice::role_updated(&second, ""), "tap-code-server"),
            "「开发」的角色说明已更新\n\n角色说明已清除。"
        );
        clear_notice_memory(&team.id);
    }

    fn verification_status(store: &Store, team: &str, member: &str, status: &str, at: u64) {
        set_verification_status(store, team, &format!("{team}-job"), member, status, at);
    }

    fn set_verification_status(
        store: &Store,
        team: &str,
        id: &str,
        member: &str,
        status: &str,
        at: u64,
    ) {
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO team_verify VALUES (?1,?2,'测试','tree','backend',?3,NULL,?4)
             ON CONFLICT(id) DO UPDATE SET status=excluded.status, data=excluded.data",
                params![
                    id,
                    team,
                    status,
                    json!({"requesters":[member],"queuedAt":at}).to_string()
                ],
            )
            .unwrap();
    }

    #[test]
    fn held_turns_and_verify_results_merge_after_the_next_conclusion_and_count_on_delivery() {
        let store = temp_store();
        let team = team("verify-hold-merge");
        let member = sample_member(&team.id, "dev", "前端", "member", false, 1);
        let other = sample_member(&team.id, "qa", "测试", "member", false, 2);
        let task = task(&team.id, "current", "dev", "running");
        for status in ["queued", "running", "running"] {
            verification_status(&store, &team.id, "dev", status, now());
            assert!(!queue_notice(
                &store,
                &team,
                &member,
                turn(&member, &task).summary(status)
            ));
        }
        age(&team.id, NOTICE_MAX_WAIT_MS);
        assert!(!ready(&team.id));
        assert!(pending_notices(&team.id).is_empty());
        assert!(boxes()
            .get(&team.id)
            .is_none_or(|entry| entry.per_task.is_empty()));

        // 使用者回合後的補送與另一位成員的通知，都不會附帶未開啟 notify_progress 的中途回合。
        leader_user_message_queued(&team.id);
        assert!(!ready(&team.id));
        assert!(preview_pending(&store, &team, "tap").is_none());
        queue_notice(
            &store,
            &team,
            &other,
            Notice::new(NoticeKind::Blocked, &other, None),
        );
        let pending = relevant_notices(&store, &team.id);
        assert_eq!(pending.len(), 1);
        notice_enqueued(&team.id, &pending, &[]);

        verification_status(&store, &team.id, "dev", "passed", now());
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "job", "测试通过", Some(false)),
        );
        assert!(!ready(&team.id));
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "restored", "重启前的结果", None),
        );
        let pending = relevant_notices(&store, &team.id);
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].verify_job.as_deref(), Some("restored"));
        notice_enqueued(&team.id, &pending, &[]);
        queue_notice(
            &store,
            &team,
            &member,
            turn(&member, &task).summary("验证后完成"),
        );
        age(&team.id, NOTICE_SETTLE_MS);
        assert!(ready(&team.id));
        let batch = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        let text = &batch.text;
        assert_eq!(
            batch.shown.iter().map(|n| n.kind).collect::<Vec<_>>(),
            [NoticeKind::Verify, NoticeKind::Turn]
        );
        assert!(
            text.contains("测试通过")
                && text.contains("验证后完成")
                && !text.contains("结论：\n\n   running")
        );
        batch.enqueued(&team.id);
        // 舊合併項目仍可能從持久化佇列送達：照常扣任務額度。
        record_delivery(&store, &team.id, &notice_payload(&batch.shown, true));
        assert_eq!(boxes()[&team.id].per_task[&task.id], 1);
        record_delivery(&store, &team.id, &notice_payload(&batch.shown, false));
        assert_eq!(boxes()[&team.id].per_task[&task.id], 2);
        clear_notice_memory(&team.id);
        let page_result = Notice::new(NoticeKind::Verify, &member, None).summary("页面验证通过");
        assert!(queue_notice(&store, &team, &member, page_result));
        age(&team.id, NOTICE_SETTLE_MS);
        assert!(ready(&team.id));
        clear_notice_memory(&team.id);
    }

    #[test]
    fn replacement_and_reassignment_keep_only_the_latest_turn_for_a_task() {
        let store = temp_store();
        let team = team("verify-replacement-turn");
        let mut a = sample_member(&team.id, "previous", "前端", "member", false, 1);
        insert_member(&store, &a).unwrap();
        let b = sample_member(&team.id, "b", "接手", "member", false, 2);
        let mut task = task(&team.id, "current", "previous", "running");
        queue_notice(&store, &team, &a, turn(&a, &task).summary("旧会话"));
        queue_notice(
            &store,
            &team,
            &a,
            Notice::new(NoticeKind::Blocked, &a, None),
        );
        replace_member_session(&store, &team.id, "previous", "replacement").unwrap();
        assert!(pending_notices(&team.id)
            .iter()
            .all(|n| n.session_id == "replacement"));
        a.session_id = "replacement".into();
        task.assignee_session_id = Some(a.session_id.clone());
        queue_notice(&store, &team, &a, turn(&a, &task).summary("接替的会话"));
        assert_eq!(
            pending_notices(&team.id)
                .iter()
                .filter(|n| n.kind == NoticeKind::Turn)
                .count(),
            1
        );
        task.assignee_session_id = Some(b.session_id.clone());
        queue_notice(&store, &team, &b, turn(&b, &task).summary("转派后完成"));
        let turns: Vec<_> = pending_notices(&team.id)
            .into_iter()
            .filter(|n| n.kind == NoticeKind::Turn)
            .collect();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].summary, "转派后完成");
        assert_eq!(turns[0].session_id, "b");
        // 即使先前版本的佇列內有重複項目，送達也只扣一次。
        let repeated = [turns[0].clone(), turns[0].clone()];
        record_delivery(&store, &team.id, &notice_payload(&repeated, true));
        assert_eq!(boxes()[&team.id].per_task[&task.id], 1);
        record_delivery(&store, &team.id, &notice_payload(&repeated, false));
        assert_eq!(boxes()[&team.id].per_task[&task.id], 2);
        clear_notice_memory(&team.id);
    }

    #[test]
    fn in_flight_and_retryable_queue_items_reserve_task_capacity() {
        let store = temp_store();
        let team = team("verify-task-reservations");
        let leader = sample_member(&team.id, "lead", "统筹", "leader", false, 0);
        let member = sample_member(&team.id, "a", "成员", "member", false, 1);
        insert_member(&store, &leader).unwrap();
        let task = task(&team.id, "current", "a", "running");
        let n = turn(&member, &task);
        let payload = notice_payload(&[n.clone(), n.clone()], false);
        let queued = |entries: &[Value]| {
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT OR REPLACE INTO session_queues VALUES ('lead',?1)",
                    [json!(entries).to_string()],
                )
                .unwrap()
        };
        let entry = |id, state| json!({"id":id,"state":state,"text":"通知","at":1,"teamNotice":{"teamId":team.id,"payload":payload}});
        let reservations = [
            entry("one", "failed"),
            entry("two", "pending"),
            entry("three", "sending"),
        ];
        queued(&reservations);
        queue_notice(&store, &team, &member, n);
        assert!(relevant_notices(&store, &team.id).is_empty());
        assert!(preview_pending(&store, &team, "tap").is_none());
        assert!(boxes()[&team.id].per_task.is_empty());
        // 刪除一則尚未送達的項目後，最新暫存可以使用釋出的名額。
        queued(&reservations[1..]);
        assert_eq!(relevant_notices(&store, &team.id).len(), 1);
        for _ in 0..TASK_NOTICE_LIMIT {
            record_delivery(&store, &team.id, &payload);
        }
        assert!(pending_notices(&team.id).is_empty());
        clear_notice_memory(&team.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn failed_automatic_message_keeps_new_leader_notices_in_the_merging_buffer() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let src = dir.path().join("project");
        std::fs::create_dir(&src).unwrap();
        let mut team = team("leader-failed-merge");
        team.project_id = state
            .store
            .add_project("测试", src.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let mut leader = sample_member(
            &team.id,
            "pending:leader-failed-merge",
            "统筹",
            "leader",
            false,
            0,
        );
        leader.agent = "shell".into();
        insert_member(&state.store, &leader).unwrap();
        let (id, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut leader).unwrap();
        let runtime = running_runtime(&state.sessions, &id).unwrap();
        runtime.wait_shell_ready();
        runtime.observe_cli(CliState::Idle, Default::default(), now());
        set_briefed(&state.store, &team.id, &id, Some(now())).unwrap();
        let member = sample_member(&team.id, "member", "开发", "member", false, 1);
        insert_member(&state.store, &member).unwrap();
        let task = task(&team.id, "test-task", "member", "running");
        insert_task(&state.store, &task).unwrap();
        let step = || {
            age_notices(&team.id, NOTICE_SETTLE_MS);
            assert_eq!(
                notice_step(&state.sessions, &state.store, &team, now()),
                NoticeStep::Done
            );
        };
        assert!(queue_notice(
            &state.store,
            &team,
            &member,
            turn(&member, &task).summary("原通知")
        ));
        step();
        let first = runtime.queue.lock().unwrap().items()[0].clone();
        runtime
            .queue
            .lock()
            .unwrap()
            .finish(
                &first.id,
                Some(&crate::sessions::SendFailure {
                    reason: "尚未写入".into(),
                    partial: false,
                }),
            )
            .unwrap();
        for text in ["会替换的汇报", "合并后的最新汇报"] {
            assert!(queue_notice(
                &state.store,
                &team,
                &member,
                turn(&member, &task).summary(text)
            ));
            step();
            let q = runtime.queue.lock().unwrap();
            assert_eq!(q.items().len(), 1);
            assert_eq!(q.items()[0].id, first.id);
            assert_eq!(q.items()[0].state, crate::queue::Delivery::Failed);
        }
        let pending = pending_notices(&team.id);
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].summary, "合并后的最新汇报");
        runtime.queue.lock().unwrap().remove(&first.id).unwrap();
        step();
        let q = runtime.queue.lock().unwrap();
        assert_eq!(q.items().len(), 1);
        assert!(q.items()[0].text.contains("合并后的最新汇报"));
        assert!(pending_notices(&team.id).is_empty());
        clear_notice_memory(&team.id);
    }

    #[test]
    fn a_turn_with_no_task_capacity_does_not_wake_a_sleeping_leader() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let sessions = Manager::new(
            dir.path().join("replay"),
            store.clone(),
            Arc::new(crate::native::Native::new(
                dir.path().join("claude"),
                dir.path().join("codex"),
            )),
        );
        let team = team("reserved-sleeping-leader");
        let mut leader = sample_member(&team.id, "leader", "统筹", "leader", false, 0);
        leader.sleeping_at = Some(now());
        let member = sample_member(&team.id, "worker", "成员", "member", false, 1);
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &member).unwrap();
        let task = task(&team.id, "busy", "worker", "running");
        insert_task(&store, &task).unwrap();
        let turn = turn(&member, &task);
        let payload = notice_payload(std::slice::from_ref(&turn), false);
        let queued: Vec<_> = (0..TASK_NOTICE_LIMIT)
            .map(|i| {
                json!({
                    "id": i.to_string(), "text": "通知", "at": 1, "state": "failed",
                    "teamNotice": { "teamId": team.id, "payload": payload }
                })
            })
            .collect();
        let save = |items: &[Value]| {
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT OR REPLACE INTO session_queues VALUES ('leader',?1)",
                    [json!(items).to_string()],
                )
                .unwrap()
        };
        save(&queued);
        assert!(queue_notice(&store, &team, &member, turn));
        let at = now() + NOTICE_SETTLE_MS;
        assert_eq!(notice_step(&sessions, &store, &team, at), NoticeStep::Done);
        assert_eq!(
            notice_step(&sessions, &store, &team, at + 1000),
            NoticeStep::Done
        );
        save(&queued[1..]);
        assert_eq!(
            notice_step(&sessions, &store, &team, at + 2000),
            NoticeStep::Wake
        );
        clear_notice_memory(&team.id);
    }

    #[test]
    fn omitted_notices_stay_passive_until_the_next_message() {
        let store = temp_store();
        let team = team("verify-batch-omitted");
        let member = sample_member(&team.id, "a", "成员", "member", false, 1);
        let teammate = sample_member(&team.id, "b", "另一个成员", "member", false, 2);
        for requester in [&member, &teammate] {
            queue_notice(
                &store,
                &team,
                requester,
                Notice::verification(requester, "shared", "共同验证", None),
            );
        }
        for i in 0..NOTICE_MAX_ITEMS {
            let work = task(&team.id, &format!("turn-{i}"), "a", "running");
            queue_notice(&store, &team, &member, turn(&member, &work));
        }
        let batch = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        assert_eq!(batch.shown.len(), NOTICE_MAX_ITEMS);
        assert!(batch.text.contains("另有 1 条进展暂存"));
        assert!(!batch.text.contains("共同验证"));
        batch.enqueued(&team.id);
        age(&team.id, NOTICE_MAX_WAIT_MS);
        assert!(!ready(&team.id));
        assert_eq!(
            preview_pending(&store, &team, "tap").unwrap().shown.len(),
            1
        );
        clear_notice_memory(&team.id);
    }

    #[test]
    fn passive_backlog_can_be_sent_in_multiple_batches_after_a_user_round() {
        let store = temp_store();
        let team = team("after-user-backlog");
        let member = sample_member(&team.id, "dev", "成员", "member", false, 1);
        for index in 0..=NOTICE_MAX_ITEMS {
            let work = task(&team.id, &format!("removed-{index}"), "dev", "cancelled");
            queue_notice(
                &store,
                &team,
                &member,
                Notice::new(NoticeKind::Stopped, &member, Some(&work)),
            );
        }
        age(&team.id, NOTICE_MAX_WAIT_MS);
        assert!(!ready(&team.id));
        leader_user_message_queued(&team.id);
        assert!(ready(&team.id));
        let batch = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        assert_eq!(batch.shown.len(), NOTICE_MAX_ITEMS);
        batch.enqueued(&team.id);
        assert!(ready(&team.id));
        let last = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        assert_eq!(last.shown.len(), 1);
        assert!(!batch.shown.iter().any(|n| n.id == last.shown[0].id));
        last.enqueued(&team.id);
        assert!(pending_notices(&team.id).is_empty());
        clear_notice_memory(&team.id);
    }

    #[test]
    fn two_different_jobs_hold_until_both_finish_and_share_one_conclusion() {
        let store = temp_store();
        let team = team("verify-two-distinct-jobs");
        let dev = sample_member(&team.id, "dev", "前端", "member", false, 1);
        let task = task(&team.id, "task", "dev", "running");
        let at = now();
        set_verification_status(&store, &team.id, "first", "dev", "running", at);
        set_verification_status(&store, &team.id, "second", "dev", "queued", at);
        queue_notice(&store, &team, &dev, turn(&dev, &task));
        set_verification_status(&store, &team.id, "first", "dev", "passed", at);
        queue_notice(
            &store,
            &team,
            &dev,
            Notice::verification(&dev, "first", "第一次通过", Some(false)),
        );
        queue_notice(&store, &team, &dev, turn(&dev, &task).summary("仍在等待"));
        age(&team.id, NOTICE_MAX_WAIT_MS);
        assert!(!ready(&team.id));
        set_verification_status(&store, &team.id, "second", "dev", "passed", at);
        queue_notice(
            &store,
            &team,
            &dev,
            Notice::verification(&dev, "second", "第二次通过", Some(false)),
        );
        assert!(relevant_notices(&store, &team.id).is_empty());
        queue_notice(&store, &team, &dev, turn(&dev, &task).summary("验证完毕"));
        let batch = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        assert_eq!(batch.shown.len(), 3);
        for text in ["第一次通过", "第二次通过", "验证完毕"] {
            assert!(batch.text.contains(text));
        }
        assert!(!batch.text.contains("仍在等待"));
        clear_notice_memory(&team.id);
    }

    #[test]
    fn verification_hold_releases_when_inactive_idle_for_five_minutes_or_active_for_an_hour() {
        let store = temp_store();
        let team = team("verify-hold-deadlines");
        let member = sample_member(&team.id, "dev", "前端", "member", false, 1);
        let mut task = task(&team.id, "current", "dev", "running");
        task.notify_progress = true;
        let at = now();
        let active = HashMap::from([("dev".into(), at)]);
        let unavailable = HashMap::new();
        let idle = HashMap::from([("dev".into(), MemberProgress::Idle)]);
        let busy = HashMap::from([("dev".into(), MemberProgress::Working)]);
        verification_status(&store, &team.id, "dev", "running", at);
        assert!(queue_notice(&store, &team, &member, turn(&member, &task)));
        let advance = |active: &_, progress: &_, time| {
            let mut all = boxes();
            let entry = all.get_mut(&team.id).unwrap();
            release_verification_holds(entry, active, progress, time);
            entry.pending[0].urgent()
        };
        assert!(!advance(&active, &unavailable, at + VERIFY_WAIT_MS - 1));
        assert!(advance(&active, &unavailable, at + VERIFY_WAIT_MS));
        clear_notice_memory(&team.id);
        queue_notice(&store, &team, &member, turn(&member, &task));
        assert!(advance(&HashMap::new(), &unavailable, at));
        clear_notice_memory(&team.id);
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "job", "测试通过", Some(false)),
        );
        let done = HashMap::new();
        assert!(!advance(&done, &idle, at));
        assert!(!advance(&done, &idle, at + VERIFY_IDLE_MS - 1));
        assert!(!advance(&done, &busy, at + VERIFY_IDLE_MS));
        assert!(!advance(&done, &idle, at + VERIFY_IDLE_MS + 1));
        assert!(advance(&done, &idle, at + 2 * VERIFY_IDLE_MS + 1));
        clear_notice_memory(&team.id);
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "job", "测试通过", Some(true)),
        );
        assert!(advance(&done, &busy, at));
        clear_notice_memory(&team.id);
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "job", "测试通过", Some(false)),
        );
        assert!(!advance(&done, &busy, at));
        assert!(!advance(&done, &busy, at + VERIFY_FOLLOWUP_MS - 1));
        assert!(advance(&done, &busy, at + VERIFY_FOLLOWUP_MS));
        clear_notice_memory(&team.id);
    }

    #[test]
    fn a_blocked_report_carries_held_progress_without_asking_for_acceptance() {
        let store = temp_store();
        let team = team("verify-hold-blocked");
        let member = sample_member(&team.id, "dev", "前端", "member", false, 1);
        let leader = sample_member(&team.id, "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &member).unwrap();
        let task = task(&team.id, "current", "dev", "running");
        insert_task(&store, &task).unwrap();
        verification_status(&store, &team.id, "dev", "running", now());
        assert!(!queue_notice(
            &store,
            &team,
            &member,
            turn(&member, &task).summary("等待验证"),
        ));
        queue_notice(
            &store,
            &team,
            &member,
            Notice::verification(&member, "earlier", "上次验证通过", Some(false)),
        );
        assert!(!queue_notice(
            &store,
            &team,
            &leader,
            Notice::verification(&leader, "leader", "统筹的验证", Some(false))
        ));
        report_task_status(&store, &task.id, "blocked").unwrap();
        queue_notice(
            &store,
            &team,
            &member,
            Notice::new(NoticeKind::Blocked, &member, Some(&task)).summary("缺少权限"),
        );
        age(&team.id, NOTICE_SETTLE_MS);
        assert!(ready(&team.id));
        let batch = notification_batch(relevant_notices(&store, &team.id), "tap", Shell::Posix);
        let text = &batch.text;
        assert_eq!(batch.shown.len(), 2);
        assert!(
            !text.contains("等待验证")
                && text.contains("上次验证通过")
                && text.contains("缺少权限"),
            "{text}"
        );
        assert!(!text.contains("--status done"), "{text}");
        clear_notice_memory(&team.id);
    }

    fn age(team_id: &str, ms: u64) {
        age_notices(team_id, ms);
    }

    fn ready(team_id: &str) -> bool {
        boxes().get(team_id).is_some_and(|entry| entry.ready(now()))
    }

    #[test]
    fn notice_markdown_keeps_the_excerpt_and_review_in_separate_blocks() {
        let dev = sample_member("t", "s-dev", "前端", "member", false, 1);
        let qa = sample_member("t", "s-qa", "测试", "member", false, 2);
        let mut task_a = task("t", "t1", "s-dev", "running");
        task_a.title = "页面".into();
        let mut task_b = task("t", "t2", "s-qa", "blocked");
        task_b.title = "检查".into();
        task_b.code = "T02".into();
        let detail = r#"### 修改摘要

| 模块 | 状态 |
| --- | --- |
| 登录 | 通过 |

```sh
printf 'ok\n'
  # 保留原有缩排
```

- 更新登录页面
- 补齐测试"#;
        let next = [
            Notice::new(NoticeKind::Turn, &dev, Some(&task_a)).summary(detail),
            Notice::new(NoticeKind::Ended, &qa, Some(&task_b)),
        ];
        assert_eq!(
            notice_text(&next, "tap-code-server"),
            include_str!("testdata/notice-markdown.md").trim_end()
        );
        let payload = notice_payload(&next, false);
        assert_eq!(payload["markdown"], true);
        assert_eq!(payload["entries"][0]["detail"], detail);
        assert!(payload["entries"][1]["detail"].is_null());
    }

    #[test]
    fn the_notice_names_the_member_task_result_files_and_the_command_to_accept() {
        let dev = sample_member("t", "s-dev", "前端", "member", true, 1);
        let mut t1 = task("t", "t1", "s-dev", "running");
        t1.title = "写说明".into();
        let mut t2 = task("t", "t2", "s-qa", "blocked");
        t2.code = "T02".into();
        let qa = sample_member("t", "s-qa", "测试", "member", false, 2);
        let command = "'/opt/tap/tap-code-server' --data-dir '/var/lib/tap-code'";
        let one = [turn(&dev, &t1)];
        let text = notice_text(&one, command);
        assert!(
            text.starts_with("【团队通知】成员有新的进展（自动发送，不是用户的消息）："),
            "{text}"
        );
        assert!(!text.contains("Tap-Code"), "{text}");
        assert!(
            text.contains("1. 「前端」完成了任务 T01「写说明」的一轮工作（本轮改动 1 个文件）。\n\n   结论：\n\n   已在 README 末尾加入一行说明。\n   其他文件未改动。"),
            "{text}"
        );
        assert!(text.contains(&format!(
            "\n\n   验收通过：`{command} team report --task T01 --status done --summary \"验收结论\"`"
        )));
        assert!(text.contains(&format!("- 查看全部成员与任务：{command} team status")));
        assert!(!text.contains("请等待用户的指示"));
        assert_eq!(
            notice_line(&one, false),
            "已通知统筹：「前端」完成了 T01 的一轮工作"
        );

        // 好幾條合成一則：各寫一行，接下來寫各自要做的；時間線列出成員與任務。
        let many = [
            turn(&dev, &t1),
            Notice::new(NoticeKind::Ended, &qa, Some(&t2)),
            Notice::new(NoticeKind::Stopped, &qa, Some(&t2)),
        ];
        let text = notice_text(&many, command);
        assert!(
            text.contains("\n2. 「测试」的会话已结束，任务 T02「构建」已暂停。"),
            "{text}"
        );
        assert!(
            text.contains("\n3. 用户已停止「测试」的任务 T02「构建」，任务已暂停。"),
            "{text}"
        );
        assert!(text.contains("已暂停的任务可用 team assign 分派给其他成员"));
        assert!(text.contains("请等待用户的指示，不要自动重新分派"));
        assert_eq!(
            notice_line(&many, false),
            "已通知统筹 3 条成员进展：「前端」T01、「测试」T02、「测试」T02"
        );
        assert_eq!(
            notice_line(&many[1..2], true),
            "已随你的消息通知统筹：「测试」的会话已结束，T02 已暂停"
        );
        // 很多條時只列最新的 10 條，一則不超過佇列的上限。
        let flood: Vec<Notice> = (0..25)
            .map(|n| {
                let mut t = task("t", &format!("t{n}"), "s-dev", "running");
                t.code = format!("T{n:02}");
                Notice::new(NoticeKind::Turn, &dev, Some(&t)).summary(&"长".repeat(500))
            })
            .collect();
        let text = notice_text(&flood, command);
        assert!(text.contains("另有 15 条进展暂存"), "{text}");
        assert!(text.contains("T24") && !text.contains("「前端」完成了任务 T14"));
        assert!(text.chars().count() < crate::queue::TEXT_LIMIT);
    }

    #[test]
    fn only_a_members_open_task_is_reported_and_never_the_leaders_own_turn() {
        let store = temp_store();
        let mut record = team("team-n1");
        insert_team(&store, &record).unwrap();
        let lead = sample_member("team-n1", "s-lead", "统筹", "leader", false, 0);
        let dev = sample_member("team-n1", "s-dev", "前端", "member", true, 1);
        for member in [&lead, &dev] {
            insert_member(&store, member).unwrap();
        }
        // 沒有任務：你直接跟成員聊，不通知。
        assert!(turn_task(&store, &[], "s-dev").is_none());
        let mut t1 = task("team-n1", "t1", "s-dev", "running");
        insert_task(&store, &t1).unwrap();
        let tasks = load_tasks(&store, "team-n1").unwrap();
        assert_eq!(turn_task(&store, &tasks, "s-dev").unwrap().id, "t1");
        // 統籌自己那一輪：不記。
        let lead_task = task("team-n1", "t9", "s-lead", "running");
        assert!(!queue_notice(
            &store,
            &record,
            &lead,
            turn(&lead, &lead_task)
        ));
        assert!(pending_notices("team-n1").is_empty());
        // 已暫停（你停止、拒絕）：一輪做完不再要統籌驗收。
        t1.status = "blocked".into();
        assert!(turn_task(&store, &[t1.clone()], "s-dev").is_none());
        // 成員自己回報完成：統籌還要驗收；統籌標成完成之後不再通知。
        t1.status = "done".into();
        append_event(
            &store,
            "team-n1",
            "task_done",
            Some("s-dev"),
            Some("t1"),
            json!({}),
        )
        .unwrap();
        assert!(turn_task(&store, &[t1.clone()], "s-dev").is_some());
        append_event(
            &store,
            "team-n1",
            "task_done",
            Some("s-lead"),
            Some("t1"),
            json!({}),
        )
        .unwrap();
        assert!(turn_task(&store, &[t1.clone()], "s-dev").is_none());
        // 關掉通知：不記。
        record.notify_leader = false;
        assert!(!queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        assert!(pending_notices("team-n1").is_empty());
        clear_notice_memory("team-n1");
    }

    #[test]
    fn notices_wait_until_things_settle_and_merge_one_per_task() {
        let store = temp_store();
        let record = team("team-n2");
        insert_team(&store, &record).unwrap();
        let dev = sample_member("team-n2", "s-dev", "前端", "member", true, 1);
        let qa = sample_member("team-n2", "s-qa", "测试", "member", true, 2);
        let t1 = task("team-n2", "t1", "s-dev", "running");
        let mut t2 = task("team-n2", "t2", "s-qa", "running");
        t2.code = "T02".into();
        assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        // 剛進來：等一陣，看有沒有別人也做完。
        assert!(!ready("team-n2"));
        age("team-n2", NOTICE_SETTLE_MS - 1000);
        assert!(queue_notice(&store, &record, &qa, turn(&qa, &t2)));
        assert!(!ready("team-n2"));
        // 同一個任務又做完一輪：換成最新的，不是兩條。
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            turn(&dev, &t1).summary("第二轮")
        ));
        let pending = pending_notices("team-n2");
        assert_eq!(pending.len(), 2);
        assert_eq!(pending[1].summary, "第二轮");
        age("team-n2", NOTICE_SETTLE_MS);
        assert!(ready("team-n2"));
        // 一直有人做完時，等到上限也送。
        clear_notice_memory("team-n2");
        assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        age("team-n2", NOTICE_MAX_WAIT_MS);
        assert!(queue_notice(&store, &record, &qa, turn(&qa, &t2)));
        assert!(ready("team-n2"));
        // 只有你自己做的（停止、拒絕、刪除）：不另開統籌的一輪。
        clear_notice_memory("team-n2");
        assert!(queue_notice(
            &store,
            &record,
            &qa,
            Notice::new(NoticeKind::Stopped, &qa, Some(&t2))
        ));
        age("team-n2", NOTICE_MAX_WAIT_MS);
        assert!(!ready("team-n2"));
        clear_notice_memory("team-n2");
    }

    #[test]
    fn a_turn_whose_task_was_paused_or_reviewed_meanwhile_is_not_sent() {
        let store = temp_store();
        let record = team("team-n4");
        insert_team(&store, &record).unwrap();
        let dev = sample_member("team-n4", "s-dev", "前端", "member", true, 1);
        insert_member(&store, &dev).unwrap();
        let t1 = task("team-n4", "t1", "s-dev", "running");
        insert_task(&store, &t1).unwrap();
        let set_status = |status: &str| {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_tasks SET status = ?1 WHERE id = 't1'",
                params![status],
            )
            .unwrap();
        };
        assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            Notice::new(NoticeKind::Stopped, &dev, Some(&t1))
        ));
        assert_eq!(relevant_notices(&store, "team-n4").len(), 2);
        // 你停了任務：那一輪不再要統籌驗收，只說停了（不另開統籌的一輪）。
        set_status("blocked");
        let kept: Vec<NoticeKind> = relevant_notices(&store, "team-n4")
            .iter()
            .map(|n| n.kind)
            .collect();
        assert_eq!(kept, [NoticeKind::Stopped]);
        assert_eq!(pending_notices("team-n4").len(), 1);
        // 統籌已經驗收：那一輪不送。
        set_status("running");
        assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        set_status("done");
        append_event(
            &store,
            "team-n4",
            "task_done",
            Some("s-lead"),
            Some("t1"),
            json!({}),
        )
        .unwrap();
        assert_eq!(relevant_notices(&store, "team-n4").len(), 1);
        clear_notice_memory("team-n4");
    }

    #[test]
    fn a_task_is_reported_at_most_three_times_pauses_the_task_and_resumes_after_reset() {
        let store = temp_store();
        let record = team("team-n3");
        insert_team(&store, &record).unwrap();
        let dev = sample_member("team-n3", "s-dev", "前端", "member", true, 1);
        let qa = sample_member("team-n3", "s-qa", "测试", "member", true, 2);
        insert_member(&store, &dev).unwrap();
        insert_member(&store, &qa).unwrap();
        let t1 = task("team-n3", "t1", "s-dev", "running");
        let mut t2 = task("team-n3", "t2", "s-qa", "running");
        t2.code = "T02".into();
        insert_task(&store, &t1).unwrap();
        insert_task(&store, &t2).unwrap();

        for _ in 0..TASK_NOTICE_LIMIT {
            assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
            let pending = pending_notices("team-n3");
            notice_enqueued("team-n3", &pending, &[]);
            record_delivery(&store, "team-n3", &notice_payload(&pending, false));
        }
        // 第四次：不記，時間線寫一次通知提示，並照 blocked 路徑將該任務標為已暫停且寫入 task_blocked 事件。
        assert!(!queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        assert!(!queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        let events = load_events(&store, "team-n3", 0).unwrap();
        let notes: Vec<String> = events
            .iter()
            .filter(|e| e.payload["notice"] == json!(true))
            .map(|e| e.payload["text"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(
            notes,
            ["任务 T01 已自动通知统筹 3 次，此后这项任务的进展不再自动通知统筹"]
        );
        let blocked_events: Vec<&TeamEvent> =
            events.iter().filter(|e| e.kind == "task_blocked").collect();
        assert_eq!(blocked_events.len(), 1);
        assert_eq!(blocked_events[0].session_id.as_deref(), Some("s-dev"));
        assert_eq!(blocked_events[0].task_id.as_deref(), Some("t1"));
        assert_eq!(
            blocked_events[0].payload["text"],
            "任务 T01 已连续 3 轮自动通知统筹仍未完成，已暂停这项任务的自动通知，请查看"
        );
        let saved_t1 = load_tasks(&store, "team-n3")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t1")
            .unwrap();
        assert_eq!(saved_t1.status, "blocked");

        // 其他任務與會話結束通知照常進行，不會被單一任務達上限卡住。
        assert!(queue_notice(&store, &record, &qa, turn(&qa, &t2)));
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            Notice::new(NoticeKind::Ended, &dev, Some(&t1))
        ));
        let pending = pending_notices("team-n3");
        notice_enqueued("team-n3", &pending, &[]);

        // 統籌回報 running（或使用者重試、轉派）只將該項任務計數歸零，不影響其他任務。
        assert!(queue_notice(&store, &record, &qa, turn(&qa, &t2)));
        let qa_pending = pending_notices("team-n3");
        notice_enqueued("team-n3", &qa_pending, &[]);
        record_delivery(&store, "team-n3", &notice_payload(&qa_pending, false));
        assert_eq!(task_notice_state("team-n3", "t2"), (1, false));

        report_task_status(&store, "t1", "running").unwrap();
        reset_task_notices("team-n3", "t1");
        assert_eq!(task_notice_state("team-n3", "t1"), (0, false));
        assert_eq!(task_notice_state("team-n3", "t2"), (1, false));
        assert!(queue_notice(&store, &record, &dev, turn(&dev, &t1)));
        let pending = pending_notices("team-n3");
        assert_eq!(pending.len(), 1);
        notice_enqueued("team-n3", &pending, &[]);
        record_delivery(&store, "team-n3", &notice_payload(&pending, false));
        assert_eq!(task_notice_state("team-n3", "t1"), (1, false));
        clear_notice_memory("team-n3");
    }

    #[test]
    fn member_done_or_waiting_approval_task_is_not_reverted_to_blocked_at_limit() {
        let store = temp_store();
        let record = team("team-cap-done");
        insert_team(&store, &record).unwrap();
        let dev = sample_member("team-cap-done", "s-dev", "前端", "member", true, 1);
        insert_member(&store, &dev).unwrap();

        // 情境 1：成員自己標成 done（尚未經統籌驗收，finished_at 已寫入），碰到上限後維持 done、保留 finished_at 且無 task_blocked。
        let t_done = task("team-cap-done", "t-done", "s-dev", "running");
        insert_task(&store, &t_done).unwrap();
        for _ in 0..TASK_NOTICE_LIMIT {
            assert!(queue_notice(&store, &record, &dev, turn(&dev, &t_done)));
            let pending = pending_notices("team-cap-done");
            notice_enqueued("team-cap-done", &pending, &[]);
            record_delivery(&store, "team-cap-done", &notice_payload(&pending, false));
        }
        report_task_status(&store, "t-done", "done").unwrap();
        append_event(
            &store,
            "team-cap-done",
            "task_done",
            Some("s-dev"),
            Some("t-done"),
            json!({ "text": "成员自报已完成" }),
        )
        .unwrap();
        let before = load_tasks(&store, "team-cap-done")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-done")
            .unwrap();
        assert_eq!(before.status, "done");
        assert!(before.finished_at.is_some());
        assert!(!reviewed(&store, &before));

        assert!(!queue_notice(&store, &record, &dev, turn(&dev, &t_done)));
        let after = load_tasks(&store, "team-cap-done")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-done")
            .unwrap();
        assert_eq!(after.status, "done");
        assert_eq!(after.finished_at, before.finished_at);

        // 情境 2：處於 waiting_approval 的任務碰到上限，同樣不疊加 task_blocked、不改狀態。
        let mut t_wait = task("team-cap-done", "t-wait", "s-dev", "waiting_approval");
        t_wait.code = "T02".into();
        insert_task(&store, &t_wait).unwrap();
        for _ in 0..TASK_NOTICE_LIMIT {
            assert!(queue_notice(&store, &record, &dev, turn(&dev, &t_wait)));
            let pending = pending_notices("team-cap-done");
            notice_enqueued("team-cap-done", &pending, &[]);
            record_delivery(&store, "team-cap-done", &notice_payload(&pending, false));
        }
        assert!(!queue_notice(&store, &record, &dev, turn(&dev, &t_wait)));
        let saved_wait = load_tasks(&store, "team-cap-done")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-wait")
            .unwrap();
        assert_eq!(saved_wait.status, "waiting_approval");

        let events = load_events(&store, "team-cap-done", 0).unwrap();
        assert!(events.iter().all(|e| e.kind != "task_blocked"));
        clear_notice_memory("team-cap-done");
    }

    #[test]
    fn in_progress_background_and_verification_turns_do_not_consume_task_limit() {
        let store = temp_store();
        let record = team("team-progress-turns");
        insert_team(&store, &record).unwrap();
        let dev = sample_member("team-progress-turns", "s-dev", "后端", "member", true, 1);
        insert_member(&store, &dev).unwrap();
        let mut t1 = task("team-progress-turns", "t1", "s-dev", "running");
        // 開啟 notify_progress 的任務恢復中途進度通知，且仍不消耗 3 輪可驗收結論上限。
        t1.notify_progress = true;
        insert_task(&store, &t1).unwrap();

        // 1. 連續 3 則背景命令期間的中間回報：均作為進度通知統籌（不含驗收命令），且不扣輪數。
        for n in 1..=3 {
            assert!(queue_notice(
                &store,
                &record,
                &dev,
                turn(&dev, &t1)
                    .in_progress(true)
                    .summary(&format!("正在运行第 {n} 组测试")),
            ));
            let pending = pending_notices("team-progress-turns");
            assert_eq!(pending.len(), 1);
            let batch = notification_batch(pending, "tap", Shell::Posix);
            assert!(batch.text.contains(&format!("正在运行第 {n} 组测试")));
            assert!(!batch.text.contains("验收通过："));
            batch.enqueued("team-progress-turns");
            record_delivery(
                &store,
                "team-progress-turns",
                &notice_payload(&batch.shown, false),
            );
            assert_eq!(task_notice_state("team-progress-turns", "t1"), (0, false));
        }

        // 2. 成員有進行中的驗證工作時寫出的回報：若因超時保底釋出送達，同樣只算進度、不扣輪數。
        let started = now();
        verification_status(&store, "team-progress-turns", "s-dev", "running", started);
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            turn(&dev, &t1).summary("已送出验证，等待结果"),
        ));
        {
            let mut active = HashMap::new();
            active.insert("s-dev".to_string(), started);
            let progress = HashMap::new();
            if let Some(entry) = boxes().get_mut("team-progress-turns") {
                release_verification_holds(entry, &active, &progress, started + VERIFY_WAIT_MS);
            }
        }
        verification_status(
            &store,
            "team-progress-turns",
            "s-dev",
            "passed",
            started + 1,
        );
        let batch = notification_batch(
            relevant_notices(&store, "team-progress-turns"),
            "tap",
            Shell::Posix,
        );
        assert!(!batch.text.contains("验收通过："));
        batch.enqueued("team-progress-turns");
        record_delivery(
            &store,
            "team-progress-turns",
            &notice_payload(&batch.shown, false),
        );
        assert_eq!(task_notice_state("team-progress-turns", "t1"), (0, false));

        // 3. 隨後成員回到 Idle 寫出真正結論：照常送給統籌（含驗收命令），計為第 1 輪，任務不被暫停。
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            turn(&dev, &t1).summary("全部测试通过，已完成提交"),
        ));
        let batch = notification_batch(
            relevant_notices(&store, "team-progress-turns"),
            "tap",
            Shell::Posix,
        );
        assert!(batch.text.contains("全部测试通过，已完成提交"));
        assert!(batch.text.contains("验收通过："));
        batch.enqueued("team-progress-turns");
        record_delivery(
            &store,
            "team-progress-turns",
            &notice_payload(&batch.shown, false),
        );
        assert_eq!(task_notice_state("team-progress-turns", "t1"), (1, false));
        let saved = load_tasks(&store, "team-progress-turns")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t1")
            .unwrap();
        assert_eq!(saved.status, "running");
        clear_notice_memory("team-progress-turns");
    }

    #[test]
    fn fourth_turn_queued_while_third_is_in_flight_pauses_task_on_delivery() {
        let store = temp_store();
        let record = team("team-inflight-cap");
        insert_team(&store, &record).unwrap();
        let leader = sample_member("team-inflight-cap", "lead", "统筹", "leader", false, 0);
        let dev = sample_member("team-inflight-cap", "s-dev", "前端", "member", true, 1);
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &dev).unwrap();
        let t1 = task("team-inflight-cap", "t1", "s-dev", "running");
        insert_task(&store, &t1).unwrap();

        // 前 2 輪已送達統籌。
        for n in 1..=2 {
            assert!(queue_notice(
                &store,
                &record,
                &dev,
                turn(&dev, &t1).summary(&format!("第 {n} 轮")),
            ));
            let pending = pending_notices("team-inflight-cap");
            notice_enqueued("team-inflight-cap", &pending, &[]);
            record_delivery(
                &store,
                "team-inflight-cap",
                &notice_payload(&pending, false),
            );
        }
        assert_eq!(task_notice_state("team-inflight-cap", "t1"), (2, false));

        // 第 3 輪已排入統籌佇列（尚未送達，保留名額）。
        let third = turn(&dev, &t1).summary("第 3 轮");
        let third_payload = notice_payload(std::slice::from_ref(&third), false);
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT OR REPLACE INTO session_queues VALUES ('lead', ?1)",
                [json!([{
                    "id": "q-3",
                    "state": "sending",
                    "text": "通知",
                    "at": 1,
                    "teamNotice": { "teamId": "team-inflight-cap", "payload": third_payload }
                }])
                .to_string()],
            )
            .unwrap();

        // 第 3 輪送達前，成員又寫出第 4 輪可驗收結論（進入 pending，受名額保留暫緩）。
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            turn(&dev, &t1).summary("第 4 轮最后结论"),
        ));
        assert!(relevant_notices(&store, "team-inflight-cap").is_empty());
        assert_eq!(pending_notices("team-inflight-cap").len(), 1);

        // 第 3 輪實際送達：暫存的第 4 輪結論不能靜默消失，必須觸發上限提示並將 t1 標為 blocked。
        store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM session_queues", [])
            .unwrap();
        record_delivery(&store, "team-inflight-cap", &third_payload);
        assert!(pending_notices("team-inflight-cap").is_empty());
        assert_eq!(task_notice_state("team-inflight-cap", "t1"), (3, true));

        let saved = load_tasks(&store, "team-inflight-cap")
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t1")
            .unwrap();
        assert_eq!(saved.status, "blocked");
        let events = load_events(&store, "team-inflight-cap", 0).unwrap();
        assert!(events.iter().any(|e| {
            e.payload["notice"] == json!(true)
                && e.payload["text"]
                    == "任务 T01 已自动通知统筹 3 次，此后这项任务的进展不再自动通知统筹"
        }));
        let blocked = events
            .iter()
            .find(|e| e.kind == "task_blocked")
            .expect("第 3 轮在途时进入的第 4 轮结论送达结算后应写入 task_blocked");
        assert_eq!(blocked.session_id.as_deref(), Some("s-dev"));
        assert_eq!(blocked.task_id.as_deref(), Some("t1"));
        clear_notice_memory("team-inflight-cap");
    }

    #[test]
    fn merge_done_summary_and_supplement_cases() {
        // 空字串、純標點與固定純客套收尾（含簡繁體）不作為補充送出。
        for trivial in [
            "",
            "   \n ... ",
            "好的。",
            "瞭解！",
            "已完成并向统筹汇报。",
            "已完成並回報。",
            "已向統籌彙報。",
            "已完成並向統籌匯報",
            "Done!",
            "OK",
        ] {
            assert!(
                !has_substantive_supplement(trivial),
                "纯客套不应触发补充：{trivial:?}"
            );
        }

        // 短的新結論與撤回通知（含簡繁體）一律視為實質內容（無長度門檻、無文字相似度）。
        for substantive in [
            "Tests FAILED; do not merge.",
            "回归测试失败，撤回完成。",
            "回歸測試失敗，撤回完成。",
            "另外发现并发启动时会留下陈旧锁文件需要清理。",
        ] {
            assert!(
                has_substantive_supplement(substantive),
                "实质短结论不得被吞：{substantive:?}"
            );
        }

        let done = "已完成团队面板后端汇总接口，提交 75362c08，包含 dashboard 与 usage 两个路由，已在 build-01 通过 44 项测试。";
        // 本輪回覆僅為純客套 → 直接保留回報摘要。
        assert_eq!(merge_done_summary(done, "已完成并向统筹汇报。"), done);

        // 本輪回覆嚴格包含回報全文（折疊空白後）→ 保留較完整的回覆，不重複拼兩次。
        let expanded = format!("{done}\n\n{}\n末尾完整保留。", "详细补充说明。".repeat(45));
        assert!(expanded.chars().count() > 350);
        let merged_expanded = merge_done_summary(done, &expanded);
        assert!(merged_expanded.contains("末尾完整保留。"));
        assert!(merged_expanded.chars().count() > 300);
        assert!(!merged_expanded.contains("本轮最后回复："));

        // 兩邊內容不同（即使是很短的反轉結論）→ 兩邊皆保留，分別標示。
        let reversed = "Tests FAILED; do not merge.";
        let merged_both = merge_done_summary(done, reversed);
        assert!(merged_both.contains("75362c08"), "{merged_both}");
        assert!(merged_both.contains(reversed), "{merged_both}");
        assert!(merged_both.contains("回报："), "{merged_both}");
        assert!(merged_both.contains("本轮最后回复："), "{merged_both}");

        // 超長回報加上短回覆：兩段各自截斷，不可因頭部截斷吃掉回覆結尾。
        let huge_done = format!("回報開頭。{}回報結尾。", "實作細節。".repeat(350));
        let merged_s5 = merge_done_summary(&huge_done, reversed);
        assert!(
            merged_s5.contains(reversed),
            "长回报不得吃掉短回复：{merged_s5}"
        );
        assert!(merged_s5.chars().count() <= DONE_NOTICE_SUMMARY_CHARS);

        // 兩邊都超長時：兩段各自保留且總長不超過上限。
        let huge_reply = format!("回覆開頭。{}回覆重點。", "額外說明。".repeat(350));
        let merged_huge = merge_done_summary(&huge_done, &huge_reply);
        assert!(merged_huge.contains("回報開頭。"), "{merged_huge}");
        assert!(merged_huge.contains("回覆開頭。"), "{merged_huge}");
        assert!(merged_huge.chars().count() <= DONE_NOTICE_SUMMARY_CHARS);

        // `merge_replaced_notice` 在新通知沒有 conclusion 且非 done_followup 時，
        // 絕不繼承舊週期 conclusion、不設 reported_done、也不發生「回报：回报：…」標頭巢狀。
        let member = sample_member("t-merge", "s-dev", "后端", "member", false, 1);
        let t = task("t-merge", "t1", &member.session_id, "running");
        let old_work = json!({
            "workTaskId": t.id,
            "attemptId": "att-1",
            "cycleId": "cyc-1",
            "conclusionKey": "key-1",
        });
        let old_done = Notice::new(NoticeKind::Turn, &member, Some(&t))
            .classified(&old_work)
            .reported_done(None)
            .full_summary("回报：\n初版汇报\n\n本轮最后回复：\n初版结尾");
        let mut next_turn = Notice::new(NoticeKind::Turn, &member, Some(&t))
            .summary("退回后返工完成，已补齐回归测试。");
        merge_replaced_notice(&mut next_turn, &old_done);
        assert!(next_turn.conclusion.is_none(), "不得继承旧周期 conclusion");
        assert!(!next_turn.reported_done, "不得误标为已回报完成");
        assert!(!next_turn.summary.contains("回报："), "不得嵌套合并旧标头");
        assert_eq!(next_turn.summary, "退回后返工完成，已补齐回归测试。");
    }

    #[test]
    fn supplement_overflow_stays_urgent_across_batches() {
        let store = temp_store();
        let team = team("team-supp-overflow");
        insert_team(&store, &team).unwrap();
        let long_summary = "已完成实现与回归测试验证。".repeat(110);

        for i in 1..=6 {
            let member = sample_member(
                &team.id,
                &format!("s-dev-{i}"),
                &format!("成员{i}"),
                "member",
                false,
                i,
            );
            let mut t = task(&team.id, &format!("t{i}"), &member.session_id, "done");
            t.code = format!("T0{i}");
            t.title = format!("并行任务{i}");
            insert_task(&store, &t).unwrap();
            append_event(
                &store,
                &team.id,
                "task_done",
                Some(&member.session_id),
                Some(&t.id),
                json!({"text": "已完成"}),
            )
            .unwrap();
            assert!(queue_notice(
                &store,
                &team,
                &member,
                Notice::new(NoticeKind::Turn, &member, Some(&t))
                    .reported_done(None)
                    .full_summary(&format!("任务 T0{i} 结案：{long_summary}")),
            ));
        }
        // 再放一筆「补充」通知（progress=true, reviewable=false），觸發篇幅溢出並驗證不標成被動 deferred。
        let supp_member = sample_member(&team.id, "s-dev-7", "成员7", "member", false, 7);
        let mut supp_task = task(&team.id, "t7", &supp_member.session_id, "done");
        supp_task.code = "T07".into();
        supp_task.title = "补充任务".into();
        insert_task(&store, &supp_task).unwrap();
        append_event(
            &store,
            &team.id,
            "task_done",
            Some(&supp_member.session_id),
            Some(&supp_task.id),
            json!({"text": "已完成"}),
        )
        .unwrap();
        let mut supp = Notice::new(NoticeKind::Turn, &supp_member, Some(&supp_task))
            .full_summary(&format!("补充说明：{long_summary}"));
        supp.into_supplement();
        assert!(queue_notice(&store, &team, &supp_member, supp));

        let mut saw_supplement = false;
        let mut batches = 0;
        while let Some(batch) = preview_pending(&store, &team, "tap-code-server") {
            assert!(batch.text.chars().count() <= crate::queue::TEXT_LIMIT);
            saw_supplement |= batch.shown.iter().any(|n| n.supplement);
            batches += 1;
            batch.enqueued(&team.id);
            let remaining = pending_notices(&team.id);
            assert!(
                remaining.iter().all(|n| !n.deferred && n.urgent()),
                "溢出的补充通知不得变成被动 deferred"
            );
        }
        assert!(batches >= 2);
        assert!(saw_supplement, "补充通知应在后续批次自动送出");
        clear_notice_memory(&team.id);
    }

    #[test]
    fn large_done_notices_overflow_stay_urgent_across_batches() {
        let store = temp_store();
        let team = team("team-done-overflow");
        insert_team(&store, &team).unwrap();
        let long_summary = "已完成实现与回归测试验证。".repeat(110);
        assert!(long_summary.chars().count() >= 1_400);

        for i in 1..=7 {
            let member = sample_member(
                &team.id,
                &format!("s-dev-{i}"),
                &format!("成员{i}"),
                "member",
                false,
                i,
            );
            let mut t = task(&team.id, &format!("t{i}"), &member.session_id, "done");
            t.code = format!("T0{i}");
            t.title = format!("并行任务{i}");
            insert_task(&store, &t).unwrap();
            append_event(
                &store,
                &team.id,
                "task_done",
                Some(&member.session_id),
                Some(&t.id),
                json!({"text": "已完成"}),
            )
            .unwrap();
            assert!(queue_notice(
                &store,
                &team,
                &member,
                Notice::new(NoticeKind::Turn, &member, Some(&t))
                    .reported_done(None)
                    .full_summary(&format!("任务 T0{i} 结案：{long_summary}")),
            ));
        }

        let mut batches = 0;
        let mut total_shown = 0;
        while let Some(batch) = preview_pending(&store, &team, "tap-code-server") {
            assert!(
                batch.text.chars().count() <= crate::queue::TEXT_LIMIT,
                "单批正文不得超过队列上限：{}",
                batch.text.chars().count()
            );
            batches += 1;
            total_shown += batch.shown.len();
            let omitted_len = batch.omitted.len();
            batch.enqueued(&team.id);
            let remaining = pending_notices(&team.id);
            assert_eq!(remaining.len(), omitted_len);
            // 被擠出的可驗收完成通知不得標成被動 deferred，必須保持 urgent 以便下一批自動送出。
            assert!(
                remaining.iter().all(|n| !n.deferred && n.urgent()),
                "溢出的可验收完成通知不得变成被动 deferred"
            );
        }
        assert!(
            batches >= 2,
            "7 则长完成通知应分批送出，实际批数：{batches}"
        );
        assert_eq!(total_shown, 7);
        assert!(pending_notices(&team.id).is_empty());
        clear_notice_memory(&team.id);
    }

    #[test]
    fn turn_task_does_not_fall_back_to_old_done_task_after_blocked_cancelled_or_reviewed() {
        let store = temp_store();
        let record = team("team-blocked-attr");
        insert_team(&store, &record).unwrap();
        let lead = sample_member(&record.id, "s-lead", "统筹", "leader", false, 0);
        let dev = sample_member(&record.id, "s-dev", "前端", "member", true, 1);
        for member in [&lead, &dev] {
            insert_member(&store, member).unwrap();
        }

        // 已完成的舊任務：成員曾自行回報完成但統籌一直未驗收（!reviewed）。
        let mut old_done = task(&record.id, "t-609", "s-dev", "done");
        old_done.code = "T609".into();
        old_done.created_at = 1_000;
        old_done.delivered_at = Some(1_100);
        old_done.updated_at = 1_500;
        old_done.finished_at = Some(1_500);
        insert_task(&store, &old_done).unwrap();
        append_event(
            &store,
            &record.id,
            "task_done",
            Some("s-dev"),
            Some(&old_done.id),
            json!({}),
        )
        .unwrap();
        assert_eq!(
            turn_task(&store, std::slice::from_ref(&old_done), "s-dev").map(|t| t.id.as_str()),
            Some("t-609")
        );

        // 新任務送達後被標成受阻：受阻任務仍是成員最新任務，不得退回歸屬到舊的已完成任務。
        let mut blocked = task(&record.id, "t-842", "s-dev", "blocked");
        blocked.code = "T842".into();
        blocked.created_at = 2_000;
        blocked.delivered_at = Some(2_100);
        blocked.updated_at = 2_500;
        assert!(
            turn_task(&store, &[old_done.clone(), blocked.clone()], "s-dev").is_none(),
            "最新任务受阻后不得回落到旧的已完成任务"
        );

        // 新任務已取消或已由統籌驗收完成時，同樣不得回落到更早尚未驗收的舊完成任務。
        let mut cancelled = blocked.clone();
        cancelled.id = "t-843".into();
        cancelled.status = "cancelled".into();
        assert!(turn_task(&store, &[old_done.clone(), cancelled], "s-dev").is_none());

        let mut reviewed_done = blocked.clone();
        reviewed_done.id = "t-844".into();
        reviewed_done.status = "done".into();
        insert_task(&store, &reviewed_done).unwrap();
        append_event(
            &store,
            &record.id,
            "task_done",
            Some("s-lead"),
            Some(&reviewed_done.id),
            json!({}),
        )
        .unwrap();
        assert!(turn_task(&store, &[old_done.clone(), reviewed_done], "s-dev").is_none());

        // 即使受阻任務比舊完成任務更早送達，但在舊完成任務結束之後才轉為受阻，也不得歸屬到舊完成任務。
        let mut earlier_blocked = blocked;
        earlier_blocked.id = "t-845".into();
        earlier_blocked.created_at = 500;
        earlier_blocked.delivered_at = Some(500);
        earlier_blocked.updated_at = 3_000;
        assert!(turn_task(&store, &[old_done, earlier_blocked], "s-dev").is_none());
    }

    #[test]
    fn member_report_notice_formats_truncates_dedups_and_isolates_members() {
        let store = temp_store();
        let record = team("team-member-report-fmt");
        insert_team(&store, &record).unwrap();
        let lead = sample_member(&record.id, "s-lead", "统筹", "leader", false, 0);
        let ops = sample_member(
            &record.id,
            "s-ops",
            "运维发布与审计成员",
            "member",
            false,
            1,
        );
        let dev = sample_member(&record.id, "s-dev", "后端开发", "member", false, 2);
        for member in [&lead, &ops, &dev] {
            insert_member(&store, member).unwrap();
        }

        assert!(NoticeKind::MemberReport.urgent());
        assert_eq!(NoticeKind::MemberReport.as_str(), "member_report");

        // 統籌自己的無任務回報不入隊。
        assert!(!queue_notice(
            &store,
            &record,
            &lead,
            Notice::member_report(&lead, "统筹内部备忘"),
        ));
        assert!(pending_notices(&record.id).is_empty());

        // 成員提交超長無任務回報：截斷至 NOTICE_SUMMARY_CHARS，文字含成員名、「未关联任务的汇报」與時間線／team status 提示。
        let long_a = format!("发布失败定位：{}尾部A", "查".repeat(350));
        assert!(queue_notice(
            &store,
            &record,
            &ops,
            Notice::member_report(&ops, &long_a),
        ));
        // 同一位成員在待送出期間連續送出完全相同內容：不重複入隊。
        assert!(!queue_notice(
            &store,
            &record,
            &ops,
            Notice::member_report(&ops, &long_a),
        ));
        assert_eq!(pending_notices(&record.id).len(), 1);
        assert!(
            pending_notices(&record.id)[0].summary.chars().count() <= NOTICE_SUMMARY_CHARS + 3,
            "摘要应沿用既有长度上限与截断方式"
        );

        let batch = preview_pending(&store, &record, "tap-code-server").unwrap();
        assert_eq!(batch.shown.len(), 1);
        assert!(batch.text.starts_with("【团队通知】成员有新的进展"));
        assert!(batch
            .text
            .contains("「运维发布与审计成员」提交未关联任务的汇报："));
        assert!(batch
            .text
            .contains("未关联任务的汇报已记入团队时间线，如需查看完整内容或跟进，请查阅时间线或使用 team status。"));
        assert!(batch.text.contains("tap-code-server team status"));
        assert!(!batch.text.contains("验收通过"));
        assert_eq!(
            notice_line(&batch.shown, false),
            "已通知统筹：「运维发布与审计成员」提交未关联任务的汇报"
        );
        let payload = notice_payload(&batch.shown, false);
        assert_eq!(payload["entries"][0]["kind"], "member_report");
        assert!(payload["entries"][0]["taskId"].is_null());
        assert!(payload["entries"][0]["taskCode"].is_null());
        assert_eq!(payload["entries"][0]["reviewable"], false);
        batch.enqueued(&record.id);
        assert!(pending_notices(&record.id).is_empty());

        // 送達之後同一位成員再次連續送出相同內容：仍不重複通知。
        assert!(!queue_notice(
            &store,
            &record,
            &ops,
            Notice::member_report(&ops, &long_a),
        ));
        assert!(pending_notices(&record.id).is_empty());

        // 前 300 字相同但後半內容不同的新長文：完整指紋不同，不誤吞。
        let long_b = format!("发布失败定位：{}尾部B", "查".repeat(350));
        assert!(queue_notice(
            &store,
            &record,
            &ops,
            Notice::member_report(&ops, &long_b),
        ));
        // 另一位成員送出相同文字：不同成員互不覆蓋、互不去重。
        assert!(queue_notice(
            &store,
            &record,
            &dev,
            Notice::member_report(&dev, &long_b),
        ));
        assert_eq!(pending_notices(&record.id).len(), 2);

        clear_notice_memory(&record.id);
    }

    #[test]
    fn system_midway_progress_stays_on_timeline_without_queuing_or_piggybacking() {
        let store = temp_store();
        let record = team("team-quiet-midway");
        insert_team(&store, &record).unwrap();
        let lead = sample_member(&record.id, "lead", "统筹", "leader", false, 0);
        let dev = sample_member(&record.id, "s-dev", "后端", "member", true, 1);
        let qa = sample_member(&record.id, "s-qa", "测试", "member", true, 2);
        for m in [&lead, &dev, &qa] {
            insert_member(&store, m).unwrap();
        }
        let t_dev = task(&record.id, "t-dev", "s-dev", "running");
        let mut t_qa = task(&record.id, "t-qa", "s-qa", "running");
        t_qa.code = "T02".into();
        insert_task(&store, &t_dev).unwrap();
        insert_task(&store, &t_qa).unwrap();

        // 1. 成員處於 Background（unfinished = true）結束一輪：寫入時間線，但不進統籌通知佇列。
        assert!(super::super::record_turn_with_work(
            &store,
            &record,
            &dev,
            "已在后台运行编译检查",
            Some((1, "turn")),
            "reply-bg",
            true,
        ));
        let events = load_events(&store, &record.id, 0).unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, "member_update");
        assert_eq!(events[0].payload["autoProjected"], true);
        assert_eq!(events[0].payload["workKind"], "progress");
        assert!(
            pending_notices(&record.id).is_empty(),
            "默认不应将 Background 中途进度排入统筹通知队列"
        );

        // 2. 成員自己要求的驗證仍在排隊或執行：同樣只記時間線，不進統籌通知佇列，也不附在別的通知裡。
        verification_status(&store, &record.id, "s-dev", "running", now());
        assert!(super::super::record_turn_with_work(
            &store,
            &record,
            &dev,
            "已发起验证，等待结果",
            None,
            "reply-verify",
            false,
        ));
        assert!(
            pending_notices(&record.id).is_empty(),
            "成员自身验证运行期间的中途回合不应排入统筹通知队列"
        );

        // 3. 另一位成員回報受阻時，先前的系統中途進度不得附帶送出。
        report_task_status(&store, &t_qa.id, "blocked").unwrap();
        assert!(queue_notice(
            &store,
            &record,
            &qa,
            Notice::new(NoticeKind::Blocked, &qa, Some(&t_qa)).summary("缺少环境配置"),
        ));
        let batch = notification_batch(relevant_notices(&store, &record.id), "tap", Shell::Posix);
        assert_eq!(batch.shown.len(), 1);
        assert!(batch.text.contains("缺少环境配置"));
        assert!(!batch.text.contains("已在后台运行编译检查"));
        assert!(!batch.text.contains("已发起验证"));

        clear_notice_memory(&record.id);
    }
}
