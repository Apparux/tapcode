//! 成員喚醒前檢查。
//!
//! 啟動或恢復非統籌席位成員前檢查三項條件（全部成立才放行）：
//! 1. 本機可用記憶體 `MemAvailable ≥ wakeMinAvailable`（設定來自 `member_limits.v1`）；
//! 2. 核心級上限啟用時，本實例成員 slice（`tapcode-members-<雜湊>.slice`）的 `memory.max − memory.current ≥ 600 MiB`；
//! 3. 有設定 `maxAwakeMembers` 時：所有未歸檔團隊中已醒著加上正在啟動中的非統籌成員數 `< maxAwakeMembers`。
//!
//! 條件不通過時不啟動成員，將成員加入先來先放（FIFO）等待佇列；恢復時對記憶體類阻擋套用遲滯
//! （連續 10 秒高於門檻加 256 MiB 才放行），避免在臨界點反覆開關或同時放行多位成員造成雪崩。
//! 統籌（含代理統籌）不受限；使用者於頁面手動帶 `force=true` 時照常啟動並於時間線記錄。

use crate::{
    sessions::Manager,
    storage::Store,
    teams::{leadership, member_limits, TeamMemberRecord, TeamRecord},
};
use anyhow::Result;
use std::{
    collections::{HashMap, HashSet, VecDeque},
    fmt,
    sync::{LazyLock, Mutex},
};

/// 單個成員 CLI 啟動所需的 slice 記憶體餘量下限（600 MiB）。
pub const SLICE_HEADROOM_MIN: u64 = 600 * 1024 * 1024;
/// 記憶體遲滯增量：進入等待後，本機可用記憶體須高於門檻至少 256 MiB。
pub const HYSTERESIS_MARGIN: u64 = 256 * 1024 * 1024;
/// 遲滯持續時間：連續高於恢復門檻滿 10 秒才放行。
pub const HYSTERESIS_MS: u64 = 10_000;
/// 非資源啟動失敗的基礎退避時間（1 分鐘；指數退避 1、2、4、8、15 分鐘）。
pub const FAILURE_BACKOFF_BASE_MS: u64 = 60_000;
/// 非資源啟動失敗的退避上限（15 分鐘）。
pub const FAILURE_BACKOFF_MAX_MS: u64 = 15 * 60_000;
/// 任務 `wait_reason` 的統一前綴（簡體中文，供介面直接展示）。
pub const WAIT_REASON_PREFIX: &str = "等待资源：";
/// 啟動失敗寫入 `wait_reason` 的前綴（與「等待资源：」區分，避免誤顯示為資源等待）。
pub const LAUNCH_FAILED_PREFIX: &str = "启动失败：";

/// 可替換的本機資源讀數介面：正式環境讀系統與執行中會話，測試直接餵假讀數。
pub trait Resources {
    /// 本機記憶體 `(total, available)`（位元組）；讀不到時回 `None`。
    fn memory(&self) -> Option<(u64, u64)>;
    /// 成員 slice 剩餘可用量 `memory.max - memory.current`（位元組）；無 slice 或無上限時回 `None`。
    fn slice_headroom(&self) -> Option<u64>;
    /// 所有未歸檔團隊中目前醒著（執行中）的非統籌成員數。
    fn awake_members(&self) -> usize;
    /// 可選：目前執行中的非統籌成員 `session_id` 集合，用於與啟動中集合去重計數。
    fn awake_session_ids(&self) -> Option<&HashSet<String>> {
        None
    }
}

/// 在全域閘門鎖外一次採集完成的資源快照：避免鎖內執行 I/O 或 `systemctl`，並供單輪多次評估複用。
#[derive(Clone, Debug, Default)]
pub struct ResourceSnapshot {
    pub memory: Option<(u64, u64)>,
    pub slice_headroom: Option<u64>,
    pub awake_sessions: HashSet<String>,
}

impl Resources for ResourceSnapshot {
    fn memory(&self) -> Option<(u64, u64)> {
        self.memory
    }

    fn slice_headroom(&self) -> Option<u64> {
        self.slice_headroom
    }

    fn awake_members(&self) -> usize {
        self.awake_sessions.len()
    }

    fn awake_session_ids(&self) -> Option<&HashSet<String>> {
        Some(&self.awake_sessions)
    }
}

/// 測試預設充足記憶體假讀數（16 GiB 總量、12 GiB 可用），確保既有測試不依賴測試機真實記憶體。
#[cfg(any(test, debug_assertions))]
const TEST_AMPLE_MEMORY: (u64, u64) = (16 * 1024 * 1024 * 1024, 12 * 1024 * 1024 * 1024);

/// 測試專用假資源快照（以資料庫路徑分桶，供喚醒前檢查相關測試餵特定讀數）。
#[cfg(test)]
#[derive(Clone, Copy, Debug)]
pub struct TestSnapshot {
    pub memory: Option<(u64, u64)>,
    pub slice_headroom: Option<u64>,
}

#[cfg(test)]
static TEST_RESOURCES: LazyLock<Mutex<HashMap<String, TestSnapshot>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// 測試輔助：為指定資料庫覆寫 `LiveResources` 的記憶體與 slice 餘量讀數。
#[cfg(test)]
pub fn set_test_resources(store: &Store, snapshot: TestSnapshot) {
    let key = db_key(store);
    TEST_RESOURCES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(key, snapshot);
}

/// 測試輔助：清除指定資料庫的假資源覆寫，恢復為預設充足假讀數。
#[cfg(test)]
pub fn clear_test_resources(store: &Store) {
    let key = db_key(store);
    TEST_RESOURCES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .remove(&key);
}

/// 讀取宿主機記憶體：正式 release 版一律讀真實 `system::memory()`；
/// 測試／debug 建置支援 `TAP_CODE_TEST_HOST_MEM_AVAILABLE_MB` 模擬低記憶體以驗證測試環境隔離。
fn read_host_memory() -> Option<(u64, u64)> {
    #[cfg(any(test, debug_assertions))]
    if let Ok(raw) = std::env::var("TAP_CODE_TEST_HOST_MEM_AVAILABLE_MB") {
        if let Ok(mb) = raw.trim().parse::<u64>() {
            const MIB: u64 = 1024 * 1024;
            const GIB: u64 = 1024 * MIB;
            return Some((6 * GIB, mb.saturating_mul(MIB)));
        }
    }
    crate::system::memory()
}

/// 正式環境資源來源：讀本機記憶體、systemd 成員 slice 與執行中會話。
/// 在測試環境預設使用充足假讀數（不讀測試機真實 `/proc/meminfo` 與 `tapcode-members.slice`），
/// 只有明確覆寫假資源的准入測試才使用特定讀數。
pub struct LiveResources<'a> {
    pub sessions: &'a Manager,
    pub store: &'a Store,
}

impl LiveResources<'_> {
    /// 在持有 `GATES` 鎖之前一次性採集全部資源讀數，鎖內純記憶體計算、不開外部程序。
    pub fn capture(&self) -> ResourceSnapshot {
        ResourceSnapshot {
            memory: self.memory(),
            slice_headroom: self.slice_headroom(),
            awake_sessions: awake_member_session_ids(self.sessions, self.store),
        }
    }
}

impl Resources for LiveResources<'_> {
    fn memory(&self) -> Option<(u64, u64)> {
        #[cfg(test)]
        {
            let key = db_key(self.store);
            if let Some(snapshot) = TEST_RESOURCES
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .get(&key)
                .copied()
            {
                return snapshot.memory;
            }
            return Some(TEST_AMPLE_MEMORY);
        }
        #[cfg(not(test))]
        {
            #[cfg(debug_assertions)]
            if std::env::var("TAP_CODE_TEST_ADMISSION_AMPLE").as_deref() == Ok("1") {
                return Some(TEST_AMPLE_MEMORY);
            }
            read_host_memory()
        }
    }

    fn slice_headroom(&self) -> Option<u64> {
        #[cfg(test)]
        {
            let key = db_key(self.store);
            if let Some(snapshot) = TEST_RESOURCES
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .get(&key)
                .copied()
            {
                return snapshot.slice_headroom;
            }
            return None;
        }
        #[cfg(not(test))]
        {
            #[cfg(debug_assertions)]
            if std::env::var("TAP_CODE_TEST_ADMISSION_AMPLE").as_deref() == Ok("1") {
                return None;
            }
            read_live_slice_headroom()
        }
    }

    fn awake_members(&self) -> usize {
        awake_member_session_ids(self.sessions, self.store).len()
    }
}

/// 讀取本執行內核成員 slice 的剩餘可用記憶體：
/// 僅在已啟用核心級上限時透過快取 cgroup 目錄讀 sysfs（每 5 秒最多刷新一次路徑，不每次呼叫 `systemctl`）；
/// 未啟用核心級上限（例如 `TAP_CODE_MEMBER_LIMITS=off` 或非服務模式）時直接回 `None`。
#[cfg(not(test))]
fn read_live_slice_headroom() -> Option<u64> {
    #[cfg(target_os = "linux")]
    {
        let (manager, slice) = member_limits::active_slice()?;
        let mem = crate::system::cgroup::cached_unit_memory(
            manager,
            &slice,
            std::time::Duration::from_secs(5),
        )
        .ok()
        .flatten()?;
        let max = mem.max?;
        Some(max.saturating_sub(mem.current))
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

/// 查詢所有未歸檔團隊中目前正在執行的非統籌成員 `session_id` 集合（去重）。
fn awake_member_session_ids(sessions: &Manager, store: &Store) -> HashSet<String> {
    let candidates: Vec<String> = {
        let conn = store.0.lock().unwrap();
        let Ok(mut stmt) = conn.prepare(
            "SELECT DISTINCT m.session_id
             FROM team_members m
             JOIN teams t ON t.id = m.team_id
             WHERE t.status != 'archived'
               AND m.role NOT IN ('leader', 'acting_leader')",
        ) else {
            return HashSet::new();
        };
        stmt.query_map([], |row| row.get::<_, String>(0))
            .into_iter()
            .flatten()
            .flatten()
            .collect()
    };
    let live = sessions.live.lock().unwrap();
    candidates
        .into_iter()
        .filter(|sid| {
            live.get(sid).is_some_and(|rt| {
                rt.info.lock().unwrap().status == "running"
                    && !rt.ending.load(std::sync::atomic::Ordering::Relaxed)
            })
        })
        .collect()
}

/// 單一成員在等待佇列中的識別鍵。
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct MemberKey {
    pub team_id: String,
    pub session_id: String,
}

impl MemberKey {
    pub fn new(team_id: impl Into<String>, session_id: impl Into<String>) -> Self {
        Self {
            team_id: team_id.into(),
            session_id: session_id.into(),
        }
    }
}

/// 喚醒被擋的具體原因。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BlockReason {
    /// 本機可用記憶體低於門檻（或遲滯恢復門檻）。
    LowAvailable {
        available: u64,
        required: u64,
        hysteresis: bool,
    },
    /// 成員 slice 剩餘可用量不足 600 MiB。
    LowSliceHeadroom { headroom: u64, required: u64 },
    /// 已達同時喚醒成員數上限。
    MaxAwakeMembers { awake: usize, limit: u32 },
    /// 記憶體剛回到恢復門檻以上，正等待連續穩定滿 10 秒。
    Stabilizing { elapsed_ms: u64 },
    /// 排在其他等待喚醒的成員之後（先來先放）。
    QueuedBehind { ahead: usize },
}

impl BlockReason {
    /// 供介面、時間線與錯誤訊息顯示的簡體中文原因文字（不含「等待资源：」前綴）。
    pub fn detail(&self) -> String {
        match *self {
            Self::LowAvailable {
                available,
                required,
                hysteresis: false,
            } => format!(
                "本机可用内存 {}，低于 {}",
                format_bytes(available),
                format_bytes(required)
            ),
            Self::LowAvailable {
                available,
                required,
                hysteresis: true,
            } => format!(
                "本机可用内存 {}，尚未达到恢复门槛 {}",
                format_bytes(available),
                format_bytes(required)
            ),
            Self::LowSliceHeadroom { headroom, required } => format!(
                "成员内存总量余量 {}，低于 {}",
                format_bytes(headroom),
                format_bytes(required)
            ),
            Self::MaxAwakeMembers { awake, limit } => {
                format!("已唤醒成员数已达上限（当前 {awake}，上限 {limit}）")
            }
            Self::Stabilizing { elapsed_ms } => {
                let secs = (elapsed_ms / 1_000).min(HYSTERESIS_MS / 1_000);
                format!(
                    "资源已回升，正在确认稳定（{secs}/{} 秒）",
                    HYSTERESIS_MS / 1_000
                )
            }
            Self::QueuedBehind { ahead } => {
                format!("正在排队等待唤醒（前方还有 {ahead} 名成员）")
            }
        }
    }

    /// 寫入 `team_tasks.wait_reason` 的簡體中文文字。
    pub fn wait_reason(&self) -> String {
        format!("{WAIT_REASON_PREFIX}{}", self.detail())
    }
}

/// 將位元組數格式化為簡潔的 GB／MB 字串（以 1024 為進位，與 `member_limits` 一致）。
pub fn format_bytes(bytes: u64) -> String {
    const MIB: f64 = (1024 * 1024) as f64;
    const GIB: f64 = 1024.0 * MIB;
    if bytes >= 100 * 1024 * 1024 {
        format!("{:.1} GB", bytes as f64 / GIB)
    } else {
        format!("{} MB", bytes / (1024 * 1024))
    }
}

/// 喚醒前檢查未通過的錯誤型別；呼叫端可透過 `downcast_ref::<WaitingResources>()` 與系統錯誤區分。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WaitingResources {
    pub reason: BlockReason,
    /// 不含「等待资源：」前綴的原因說明。
    pub detail: String,
    /// 寫入 `team_tasks.wait_reason` 的完整文字。
    pub wait_reason: String,
    /// 是否為此段等待的首次攔截（同一段等待只通知統籌與時間線一次）。
    pub first_wait: bool,
}

impl WaitingResources {
    fn new(reason: BlockReason, first_wait: bool) -> Self {
        let detail = reason.detail();
        let wait_reason = reason.wait_reason();
        Self {
            reason,
            detail,
            wait_reason,
            first_wait,
        }
    }
}

impl fmt::Display for WaitingResources {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.wait_reason)
    }
}

impl std::error::Error for WaitingResources {}

/// 喚醒前檢查的放行結果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AdmitOutcome {
    /// 直接通過（未曾經歷等待）。
    Allowed,
    /// 原本處於等待，資源已恢復並通過遲滯後放行（呼叫端應於時間線記一行）。
    AllowedAfterWait,
    /// 使用者手動指定 `force=true` 強制放行；`bypassed` 為當下原本會攔截的原因（若有）。
    Forced { bypassed: Option<String> },
}

/// 背景輪詢檢查等待佇列後的建議動作。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PollAction {
    /// 無等待中的成員。
    Empty,
    /// 隊首已在背景啟動中，稍後再檢查。
    Busy,
    /// 隊首已滿足放行條件，背景執行緒應喚醒該成員並派送擱置任務。
    Launch { team_id: String, session_id: String },
    /// 仍在等待，附各成員最新的 `wait_reason`（供按需更新任務顯示）。
    Waiting(Vec<(String, String, String)>),
}

#[derive(Clone, Debug)]
struct WaitEntry {
    key: MemberKey,
    reason: BlockReason,
    /// 此段等待是否曾因本機可用記憶體不足被攔下（恢復須連續 10 秒高於門檻加 256 MiB）。
    memory_blocked: bool,
    /// 此段等待是否曾因成員 slice 餘量不足被攔下（恢復須連續 10 秒滿足 600 MiB）。
    slice_blocked: bool,
    /// 連續滿足恢復條件的起始時間（毫秒）。
    recovered_since: Option<u64>,
    /// 此段等待是否已送出過首次等待通知。
    notified: bool,
}

impl WaitEntry {
    fn new(key: MemberKey, reason: BlockReason, notified: bool) -> Self {
        let memory_blocked = matches!(reason, BlockReason::LowAvailable { .. });
        let slice_blocked = matches!(reason, BlockReason::LowSliceHeadroom { .. });
        Self {
            key,
            reason,
            memory_blocked,
            slice_blocked,
            recovered_since: None,
            notified,
        }
    }

    fn needs_hysteresis(&self) -> bool {
        self.memory_blocked || self.slice_blocked
    }
}

/// 非資源原因導致的啟動失敗退避狀態。
#[derive(Clone, Debug)]
struct LaunchFailure {
    attempts: u32,
    next_retry_ms: u64,
    reason: String,
}

/// 喚醒前檢查的狀態機（先來先放佇列、遲滯計時、同一段等待通知去重、防重入與啟動中計數、非資源失敗退避）。
#[derive(Default)]
pub struct AdmissionGate {
    queue: VecDeque<WaitEntry>,
    launching: HashSet<MemberKey>,
    failures: HashMap<MemberKey, LaunchFailure>,
}

impl AdmissionGate {
    #[cfg(test)]
    pub fn new() -> Self {
        Self::default()
    }

    fn is_backing_off(&self, key: &MemberKey, now_ms: u64) -> bool {
        self.failures
            .get(key)
            .is_some_and(|failure| now_ms < failure.next_retry_ms)
    }

    fn active_front_index(&self, now_ms: u64) -> Option<usize> {
        self.queue
            .iter()
            .position(|entry| !self.is_backing_off(&entry.key, now_ms))
    }

    /// 計算當下已醒著加上正在啟動中（不含自己）的非統籌成員總數，防止跨團隊併發放行超過 `maxAwakeMembers`。
    fn effective_awake(&self, resources: &dyn Resources, self_key: &MemberKey) -> usize {
        if let Some(awake_ids) = resources.awake_session_ids() {
            let extra = self
                .launching
                .iter()
                .filter(|key| *key != self_key && !awake_ids.contains(&key.session_id))
                .count();
            awake_ids.len().saturating_add(extra)
        } else {
            let extra = self.launching.iter().filter(|key| *key != self_key).count();
            resources.awake_members().saturating_add(extra)
        }
    }

    /// 評估當下單次資源條件是否滿足；`memory_hysteresis` 為 true 時本機記憶體門檻加 256 MiB。
    fn evaluate(
        &self,
        limits: &member_limits::MemberLimits,
        resources: &dyn Resources,
        self_key: &MemberKey,
        memory_hysteresis: bool,
    ) -> std::result::Result<(), BlockReason> {
        let memory = resources.memory();
        let effective = memory.map(|(total, _)| limits.effective(total));

        // 1. 本機可用記憶體
        if let (Some((_, available)), Some(eff)) = (memory, effective) {
            if let Some(min_avail) = eff.wake_min_available {
                let required = if memory_hysteresis {
                    min_avail.saturating_add(HYSTERESIS_MARGIN)
                } else {
                    min_avail
                };
                if available < required {
                    let in_hysteresis_band = memory_hysteresis && available >= min_avail;
                    return Err(BlockReason::LowAvailable {
                        available,
                        required: if in_hysteresis_band {
                            required
                        } else {
                            min_avail
                        },
                        hysteresis: in_hysteresis_band,
                    });
                }
            }
        }

        // 2. 成員 slice 記憶體餘量（有 slice 且有上限時才檢查）
        if let Some(headroom) = resources.slice_headroom() {
            if headroom < SLICE_HEADROOM_MIN {
                return Err(BlockReason::LowSliceHeadroom {
                    headroom,
                    required: SLICE_HEADROOM_MIN,
                });
            }
        }

        // 3. 同時喚醒的成員數上限（計入已放行但尚未進入 sessions.live 的啟動中成員）
        if let Some(limit) = limits.max_awake_members {
            let awake = self.effective_awake(resources, self_key);
            if awake >= limit as usize {
                return Err(BlockReason::MaxAwakeMembers { awake, limit });
            }
        }

        Ok(())
    }

    /// 執行喚醒前檢查。
    #[allow(clippy::too_many_arguments)]
    pub fn check(
        &mut self,
        limits: &member_limits::MemberLimits,
        resources: &dyn Resources,
        team_id: &str,
        session_id: &str,
        is_leader: bool,
        force: bool,
        now_ms: u64,
    ) -> std::result::Result<AdmitOutcome, WaitingResources> {
        let key = MemberKey::new(team_id, session_id);

        // 統籌（含代理統籌）不受限。
        if is_leader {
            self.remove_key(&key);
            return Ok(AdmitOutcome::Allowed);
        }

        // 使用者手動強制喚醒：一律放行，並移除原本在等待佇列與退避中的項目。
        if force {
            let bypassed = self
                .evaluate(limits, resources, &key, false)
                .err()
                .map(|r| r.detail())
                .or_else(|| {
                    self.queue
                        .iter()
                        .find(|e| e.key == key)
                        .map(|e| e.reason.detail())
                });
            self.remove_key(&key);
            self.launching.insert(key);
            return Ok(AdmitOutcome::Forced { bypassed });
        }

        // 佇列中沒有任何非退避成員（或佇列為空）：直接照標準門檻檢查；通過則標記啟動中並放行。
        // 注意：放行時不清除 `failures`，唯有真正啟動成功呼叫 `clear_member` 才清掉退避紀錄，
        // 避免放行後才失敗（恢復會話、找專案、建工作樹或開 CLI 失敗）時退避每次重設為第 1 次。
        let active_front = self.active_front_index(now_ms);
        if self.queue.is_empty()
            || (active_front.is_none() && !self.queue.iter().any(|e| e.key == key))
        {
            return match self.evaluate(limits, resources, &key, false) {
                Ok(()) => {
                    self.launching.insert(key);
                    Ok(AdmitOutcome::Allowed)
                }
                Err(reason) => {
                    self.queue
                        .push_back(WaitEntry::new(key, reason.clone(), true));
                    Err(WaitingResources::new(reason, true))
                }
            };
        }

        // 佇列非空：確保該成員已在佇列中（新來的排隊尾，維持先來先放）。
        let pos = match self.queue.iter().position(|entry| entry.key == key) {
            Some(idx) => idx,
            None => {
                let active_ahead = self
                    .queue
                    .iter()
                    .filter(|entry| !self.is_backing_off(&entry.key, now_ms))
                    .count();
                let raw_reason = self
                    .evaluate(limits, resources, &key, false)
                    .err()
                    .unwrap_or(BlockReason::QueuedBehind {
                        ahead: active_ahead,
                    });
                self.queue
                    .push_back(WaitEntry::new(key.clone(), raw_reason, false));
                self.queue.len() - 1
            }
        };

        // 退避只約束背景輪詢的自動重試；對明確呼叫 check 的自己，只看前方是否還有其他非退避成員排隊。
        // 若前方無其他非退避成員（active_ahead == 0），即可直接照隊首規則評估，避免對退避中的自己誤回「前方还有 0 名成员」。
        let active_ahead = self
            .queue
            .iter()
            .take(pos)
            .filter(|entry| !self.is_backing_off(&entry.key, now_ms))
            .count();
        if active_ahead > 0 {
            let raw_eval = self.evaluate(limits, resources, &key, false);
            let entry = &mut self.queue[pos];
            let first_wait = !entry.notified;
            entry.notified = true;
            entry.recovered_since = None;
            match raw_eval {
                Err(reason) => {
                    if matches!(reason, BlockReason::LowAvailable { .. }) {
                        entry.memory_blocked = true;
                    }
                    if matches!(reason, BlockReason::LowSliceHeadroom { .. }) {
                        entry.slice_blocked = true;
                    }
                    entry.reason = reason;
                }
                Ok(()) => {
                    entry.reason = BlockReason::QueuedBehind {
                        ahead: active_ahead,
                    };
                }
            }
            return Err(WaitingResources::new(entry.reason.clone(), first_wait));
        }

        // 當前可放行的隊首（或無其他非退避成員排在前面的自己）：檢查是否已通過遲滯並可放行。
        let memory_blocked = self.queue[pos].memory_blocked;
        let eval = self.evaluate(limits, resources, &key, memory_blocked);
        let entry = &mut self.queue[pos];
        let first_wait = !entry.notified;
        entry.notified = true;

        match eval {
            Err(reason) => {
                entry.recovered_since = None;
                if matches!(reason, BlockReason::LowAvailable { .. }) {
                    entry.memory_blocked = true;
                }
                if matches!(reason, BlockReason::LowSliceHeadroom { .. }) {
                    entry.slice_blocked = true;
                }
                entry.reason = reason.clone();
                // 此次放行嘗試已明確不通過，立即清掉啟動中標記（避免採用替代會話改名後永久停在 Busy）。
                self.launching.remove(&key);
                Err(WaitingResources::new(reason, first_wait))
            }
            Ok(()) => {
                if entry.needs_hysteresis() {
                    let since = *entry.recovered_since.get_or_insert(now_ms);
                    let elapsed = now_ms.saturating_sub(since);
                    if elapsed < HYSTERESIS_MS {
                        let reason = BlockReason::Stabilizing {
                            elapsed_ms: elapsed,
                        };
                        entry.reason = reason.clone();
                        self.launching.remove(&key);
                        return Err(WaitingResources::new(reason, first_wait));
                    }
                }
                self.queue.remove(pos);
                // 不在此移除 `failures`：唯有真正啟動成功呼叫 `clear_member` 才清退避，
                // 讓放行後仍啟動失敗的重試正確遞增退避次數。
                self.launching.insert(key);
                Ok(AdmitOutcome::AllowedAfterWait)
            }
        }
    }

    /// 與資料庫中的等待清單同步：
    /// - 後端重啟後，把仍有 `wait_reason` 的待送成員按既有順序補進佇列（不重複通知）；
    /// - 移除已無待送任務、已開始運行或已休假的成員，避免阻塞隊伍後方；
    /// - 保留正在啟動中（尚未進入 `sessions.live`）成員的 `launching` 標記，避免跨團隊超額放行。
    pub fn sync_waiting(
        &mut self,
        waiting_in_db: &[(String, String, Option<String>)],
        is_running_or_inactive: impl Fn(&str, &str) -> bool,
    ) {
        let active_keys: HashSet<MemberKey> = waiting_in_db
            .iter()
            .filter(|(team_id, sid, _)| !is_running_or_inactive(team_id, sid))
            .map(|(team_id, sid, _)| MemberKey::new(team_id, sid))
            .collect();

        // 先清掉已不再需要等待的成員。
        self.queue.retain(|entry| active_keys.contains(&entry.key));
        self.failures.retain(|key, _| active_keys.contains(key));
        self.launching
            .retain(|key| !is_running_or_inactive(&key.team_id, &key.session_id));

        // 補回重啟後資料庫裡已有 wait_reason 的成員（已通知過，避免重啟重刷通知）。
        for (team_id, sid, existing_reason) in waiting_in_db {
            if is_running_or_inactive(team_id, sid) {
                continue;
            }
            let key = MemberKey::new(team_id, sid);
            if self.queue.iter().any(|entry| entry.key == key) {
                continue;
            }
            let mut entry = WaitEntry::new(key, BlockReason::QueuedBehind { ahead: 0 }, true);
            // 重啟恢復的等待項目，若原原因涉及記憶體或 slice，保守啟用遲滯避免重啟瞬間雪崩；
            // 「启动失败：」則非資源阻擋，不套用記憶體遲滯。
            if let Some(text) = existing_reason {
                if !text.starts_with(LAUNCH_FAILED_PREFIX) {
                    if text.contains("可用内存")
                        || text.contains("恢复门槛")
                        || text.contains("确认稳定")
                    {
                        entry.memory_blocked = true;
                    }
                    if text.contains("内存总量余量") {
                        entry.slice_blocked = true;
                    }
                }
            }
            self.queue.push_back(entry);
        }
    }

    /// 輪詢檢查當前可放行的隊首是否已滿足放行條件（含 10 秒遲滯），跳過啟動失敗退避中的成員以免阻塞他人。
    pub fn poll_next_ready(
        &mut self,
        limits: &member_limits::MemberLimits,
        resources: &dyn Resources,
        now_ms: u64,
    ) -> PollAction {
        if self.queue.is_empty() {
            return PollAction::Empty;
        }
        let Some(front_idx) = self.active_front_index(now_ms) else {
            // 佇列中所有成員皆在非資源啟動失敗退避期內，不重試也不覆蓋他們的失敗原因。
            return PollAction::Waiting(Vec::new());
        };
        let front_key = self.queue[front_idx].key.clone();
        if self.launching.contains(&front_key) {
            return PollAction::Busy;
        }

        let memory_blocked = self.queue[front_idx].memory_blocked;
        let eval = self.evaluate(limits, resources, &front_key, memory_blocked);
        let front = &mut self.queue[front_idx];
        let front_ready = match eval {
            Err(reason) => {
                front.recovered_since = None;
                if matches!(reason, BlockReason::LowAvailable { .. }) {
                    front.memory_blocked = true;
                }
                if matches!(reason, BlockReason::LowSliceHeadroom { .. }) {
                    front.slice_blocked = true;
                }
                front.reason = reason;
                false
            }
            Ok(()) => {
                if front.needs_hysteresis() {
                    let since = *front.recovered_since.get_or_insert(now_ms);
                    let elapsed = now_ms.saturating_sub(since);
                    if elapsed < HYSTERESIS_MS {
                        front.reason = BlockReason::Stabilizing {
                            elapsed_ms: elapsed,
                        };
                        false
                    } else {
                        true
                    }
                } else {
                    true
                }
            }
        };

        if front_ready {
            self.launching.insert(front_key.clone());
            return PollAction::Launch {
                team_id: front_key.team_id,
                session_id: front_key.session_id,
            };
        }

        // 更新非退避成員的原因文字（複用同一份 resources 快照，不再重複執行外部命令）。
        let raw_status = self.evaluate(limits, resources, &front_key, false);
        let mut updates = Vec::with_capacity(self.queue.len());
        let mut active_ahead = 0usize;
        for idx in 0..self.queue.len() {
            if self.is_backing_off(&self.queue[idx].key, now_ms) {
                continue;
            }
            if idx != front_idx {
                let entry = &mut self.queue[idx];
                entry.recovered_since = None;
                match &raw_status {
                    Err(reason) => {
                        if matches!(reason, BlockReason::LowAvailable { .. }) {
                            entry.memory_blocked = true;
                        }
                        if matches!(reason, BlockReason::LowSliceHeadroom { .. }) {
                            entry.slice_blocked = true;
                        }
                        entry.reason = reason.clone();
                    }
                    Ok(()) => {
                        entry.reason = BlockReason::QueuedBehind {
                            ahead: active_ahead,
                        };
                    }
                }
            }
            let entry = &self.queue[idx];
            updates.push((
                entry.key.team_id.clone(),
                entry.key.session_id.clone(),
                entry.reason.wait_reason(),
            ));
            active_ahead += 1;
        }
        PollAction::Waiting(updates)
    }

    /// 記錄放行後發生的非資源啟動失敗並進入指數退避（1、2、4、8、15 分鐘）；
    /// 回傳 `(是否首次失敗或原因改變, 本次退避毫秒數)`。
    pub fn record_launch_failure(
        &mut self,
        team_id: &str,
        session_id: &str,
        reason: &str,
        now_ms: u64,
    ) -> (bool, u64) {
        let key = MemberKey::new(team_id, session_id);
        self.launching.remove(&key);
        let prev = self.failures.get(&key);
        let attempts = prev.map_or(1, |f| f.attempts.saturating_add(1));
        let shift = (attempts - 1).min(4);
        let delay_ms = FAILURE_BACKOFF_BASE_MS
            .saturating_mul(1u64 << shift)
            .min(FAILURE_BACKOFF_MAX_MS);
        let first_or_changed = prev.is_none_or(|f| f.reason != reason);
        self.failures.insert(
            key,
            LaunchFailure {
                attempts,
                next_retry_ms: now_ms.saturating_add(delay_ms),
                reason: reason.to_string(),
            },
        );
        (first_or_changed, delay_ms)
    }

    /// 清除指定成員的等待、啟動中與退避狀態（已運行、休假、移出團隊或取消全部任務時呼叫）。
    pub fn clear_member(&mut self, team_id: &str, session_id: &str) {
        self.remove_key(&MemberKey::new(team_id, session_id));
    }

    /// 背景喚醒執行緒結束後呼叫，清除啟動中標記（若因故未成功啟動，下輪可重試）。
    pub fn finish_launching(&mut self, team_id: &str, session_id: &str) {
        self.launching.remove(&MemberKey::new(team_id, session_id));
    }

    /// 成員會話 ID 替換時同步更新等待佇列、啟動中與退避集合。
    pub fn rename_member(&mut self, team_id: &str, old_sid: &str, new_sid: &str) {
        let old = MemberKey::new(team_id, old_sid);
        let new = MemberKey::new(team_id, new_sid);
        for entry in &mut self.queue {
            if entry.key == old {
                entry.key = new.clone();
            }
        }
        if self.launching.remove(&old) {
            self.launching.insert(new.clone());
        }
        if let Some(failure) = self.failures.remove(&old) {
            self.failures.insert(new, failure);
        }
    }

    fn remove_key(&mut self, key: &MemberKey) {
        self.queue.retain(|entry| &entry.key != key);
        self.launching.remove(key);
        self.failures.remove(key);
    }

    #[cfg(test)]
    pub fn waiting_order(&self) -> Vec<(&str, &str)> {
        self.queue
            .iter()
            .map(|e| (e.key.team_id.as_str(), e.key.session_id.as_str()))
            .collect()
    }
}

/// 以資料庫路徑分桶保存狀態機：正式環境單一資料庫下所有團隊共用同一個先來先放佇列；
/// 並行測試各自使用獨立暫存資料庫時互不干擾。
static GATES: LazyLock<Mutex<HashMap<String, AdmissionGate>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn db_key(store: &Store) -> String {
    let conn = store.0.lock().unwrap();
    conn.query_row("PRAGMA database_list", [], |row| row.get::<_, String>(2))
        .ok()
        .filter(|path| !path.is_empty())
        .unwrap_or_else(|| format!("mem:{:p}", &*conn as *const _))
}

fn with_gate<R>(store: &Store, f: impl FnOnce(&mut AdmissionGate) -> R) -> R {
    let key = db_key(store);
    let mut map = GATES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let gate = map.entry(key).or_default();
    f(gate)
}

/// 啟動或恢復成員前檢查本機記憶體、成員 slice 餘量與同時喚醒人數。
/// 資源快照在取得 `GATES` 鎖之前採集完成，鎖內不進行任何系統或資料庫 I/O。
///
/// 放行時回傳 `Ok(AdmitOutcome)`；不通過時回傳包裝 `WaitingResources` 的 `Err`。
pub fn admit(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    force: bool,
) -> Result<AdmitOutcome> {
    let is_leader = leadership::is_leadership_seat(&member.role);
    if is_leader {
        with_gate(store, |gate| {
            gate.clear_member(&team.id, &member.session_id)
        });
        return Ok(AdmitOutcome::Allowed);
    }
    let limits = member_limits::load(store);
    let snapshot = LiveResources { sessions, store }.capture();
    let now_ms = crate::storage::now();
    with_gate(store, |gate| {
        gate.check(
            &limits,
            &snapshot,
            &team.id,
            &member.session_id,
            false,
            force,
            now_ms,
        )
    })
    .map_err(anyhow::Error::new)
}

/// 團隊背景輪詢呼叫：在 `GATES` 鎖外採集單份資源快照，再與資料庫等待任務同步並檢查可放行隊首。
pub fn poll_waiting(
    sessions: &Manager,
    store: &Store,
    waiting_in_db: &[(String, String, Option<String>)],
    is_running_or_inactive: impl Fn(&str, &str) -> bool,
    now_ms: u64,
) -> PollAction {
    let limits = member_limits::load(store);
    let has_active_waiters = waiting_in_db
        .iter()
        .any(|(team_id, sid, _)| !is_running_or_inactive(team_id, sid));
    let snapshot = if has_active_waiters {
        LiveResources { sessions, store }.capture()
    } else {
        ResourceSnapshot::default()
    };
    with_gate(store, |gate| {
        gate.sync_waiting(waiting_in_db, is_running_or_inactive);
        gate.poll_next_ready(&limits, &snapshot, now_ms)
    })
}

/// 資料庫中已無任何等待資源的任務時呼叫，清空可能殘留的等待佇列與退避狀態（保留啟動中集合避免跨團隊競態）。
pub fn clear_stale_queue(store: &Store) {
    with_gate(store, |gate| {
        if !gate.queue.is_empty() || !gate.failures.is_empty() {
            gate.queue.clear();
            gate.failures.clear();
        }
    });
}

/// 記錄成員放行後的非資源啟動失敗並開始指數退避，回傳 `(是否首次失敗或原因改變, 退避毫秒數)`。
pub fn record_launch_failure(
    store: &Store,
    team_id: &str,
    session_id: &str,
    reason: &str,
    now_ms: u64,
) -> (bool, u64) {
    with_gate(store, |gate| {
        gate.record_launch_failure(team_id, session_id, reason, now_ms)
    })
}

/// 測試輔助：將指定成員的退避到期時間設為 0（不清除累計失敗次數），便於端到端測試免等 60 秒驗證指數退避。
#[cfg(test)]
pub fn expire_backoff_for_test(store: &Store, team_id: &str, session_id: &str) {
    with_gate(store, |gate| {
        if let Some(failure) = gate.failures.get_mut(&MemberKey::new(team_id, session_id)) {
            failure.next_retry_ms = 0;
        }
    });
}

/// 成員已運行、休假或任務全數清空時移除其等待項。
pub fn clear_member(store: &Store, team_id: &str, session_id: &str) {
    with_gate(store, |gate| gate.clear_member(team_id, session_id));
}

/// 背景喚醒任務結束時呼叫，清除防重入標記。
pub fn finish_launching(store: &Store, team_id: &str, session_id: &str) {
    with_gate(store, |gate| gate.finish_launching(team_id, session_id));
}

/// 成員會話替換時同步更新等待鍵。
pub fn rename_member(store: &Store, team_id: &str, old_sid: &str, new_sid: &str) {
    with_gate(store, |gate| gate.rename_member(team_id, old_sid, new_sid));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::member_limits::{Limit, MemberLimits};

    const MIB: u64 = 1024 * 1024;
    const GIB: u64 = 1024 * MIB;

    struct FakeResources {
        memory: Option<(u64, u64)>,
        slice_headroom: Option<u64>,
        awake_members: usize,
    }

    impl FakeResources {
        fn ample() -> Self {
            Self {
                memory: Some((16 * GIB, 8 * GIB)),
                slice_headroom: Some(4 * GIB),
                awake_members: 0,
            }
        }
    }

    impl Resources for FakeResources {
        fn memory(&self) -> Option<(u64, u64)> {
            self.memory
        }
        fn slice_headroom(&self) -> Option<u64> {
            self.slice_headroom
        }
        fn awake_members(&self) -> usize {
            self.awake_members
        }
    }

    fn fixed_limits(wake_min: Limit, max_awake: Option<u32>) -> MemberLimits {
        MemberLimits {
            wake_min_available: wake_min,
            max_awake_members: max_awake,
            ..MemberLimits::default()
        }
    }

    #[test]
    fn allows_immediately_when_all_conditions_met() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Bytes(1100 * MIB), Some(3));
        let res = FakeResources {
            memory: Some((6 * GIB, 1200 * MIB)),
            slice_headroom: Some(700 * MIB),
            awake_members: 2,
        };
        assert_eq!(
            gate.check(&limits, &res, "t1", "m1", false, false, 1_000),
            Ok(AdmitOutcome::Allowed)
        );
        assert!(gate.waiting_order().is_empty());
    }

    #[test]
    fn blocks_low_available_memory_with_formatted_reason_and_single_first_wait() {
        let mut gate = AdmissionGate::new();
        // 總記憶體 6 GiB、門檻 1.1 GiB（~1126 MiB）、可用 0.9 GiB（~922 MiB）。
        let limits = fixed_limits(Limit::Bytes(1_126 * MIB), None);
        let res = FakeResources {
            memory: Some((6 * GIB, 922 * MIB)),
            slice_headroom: None,
            awake_members: 0,
        };
        let first = gate
            .check(&limits, &res, "t1", "m1", false, false, 1_000)
            .unwrap_err();
        assert!(first.first_wait);
        assert_eq!(first.detail, "本机可用内存 0.9 GB，低于 1.1 GB");
        assert_eq!(
            first.wait_reason,
            "等待资源：本机可用内存 0.9 GB，低于 1.1 GB"
        );

        // 同一段等待內再次檢查：不再觸發 first_wait（只通知統籌一次）。
        let second = gate
            .check(&limits, &res, "t1", "m1", false, false, 2_000)
            .unwrap_err();
        assert!(!second.first_wait);
        assert_eq!(second.wait_reason, first.wait_reason);
    }

    #[test]
    fn hysteresis_requires_256mb_margin_for_10_consecutive_seconds() {
        let mut gate = AdmissionGate::new();
        let min = 1_024 * MIB; // 1.0 GiB
        let limits = fixed_limits(Limit::Bytes(min), None);

        // t=0：可用 800 MiB < 1024 MiB → 進入等待。
        let low = FakeResources {
            memory: Some((6 * GIB, 800 * MIB)),
            slice_headroom: None,
            awake_members: 0,
        };
        assert!(gate
            .check(&limits, &low, "t1", "m1", false, false, 0)
            .is_err());

        // t=5s：可用 1150 MiB（高於 1024 MiB，但低於 1024 + 256 = 1280 MiB）→ 仍不放行。
        let barely_above = FakeResources {
            memory: Some((6 * GIB, 1_150 * MIB)),
            slice_headroom: None,
            awake_members: 0,
        };
        let err = gate
            .check(&limits, &barely_above, "t1", "m1", false, false, 5_000)
            .unwrap_err();
        assert!(err.detail.contains("尚未达到恢复门槛"), "{}", err.detail);

        // t=10s：剛好達 1280 MiB → 開始計時，尚不足 10 秒不放行。
        let recovered = FakeResources {
            memory: Some((6 * GIB, min + HYSTERESIS_MARGIN)),
            slice_headroom: None,
            awake_members: 0,
        };
        let stabilizing = gate
            .check(&limits, &recovered, "t1", "m1", false, false, 10_000)
            .unwrap_err();
        assert!(
            matches!(
                stabilizing.reason,
                BlockReason::Stabilizing { elapsed_ms: 0 }
            ),
            "{stabilizing:?}"
        );

        // t=19s：9 秒，仍不放行。
        let still_wait = gate
            .check(&limits, &recovered, "t1", "m1", false, false, 19_000)
            .unwrap_err();
        assert!(matches!(
            still_wait.reason,
            BlockReason::Stabilizing { elapsed_ms: 9_000 }
        ));

        // t=19.5s：瞬間跌破門檻加 256 MiB → 穩定計時歸零！
        assert!(gate
            .check(&limits, &barely_above, "t1", "m1", false, false, 19_500)
            .is_err());

        // t=20s：重新高於門檻加 256 MiB → 從 20s 重新計 10 秒。
        let restarted = gate
            .check(&limits, &recovered, "t1", "m1", false, false, 20_000)
            .unwrap_err();
        assert!(matches!(
            restarted.reason,
            BlockReason::Stabilizing { elapsed_ms: 0 }
        ));

        // t=29.999s：仍不放行。
        assert!(gate
            .check(&limits, &recovered, "t1", "m1", false, false, 29_999)
            .is_err());

        // t=30s：連續滿 10 秒 → 放行！
        assert_eq!(
            gate.check(&limits, &recovered, "t1", "m1", false, false, 30_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        assert!(gate.waiting_order().is_empty());

        // 放行後下一次再遇到記憶體不足，會是新的一段等待，first_wait 重新為 true。
        let next_wait = gate
            .check(&limits, &low, "t1", "m1", false, false, 40_000)
            .unwrap_err();
        assert!(next_wait.first_wait);
    }

    #[test]
    fn fifo_order_prevents_jumping_the_queue_and_releases_one_by_one() {
        let mut gate = AdmissionGate::new();
        let min = 1_024 * MIB;
        let limits = fixed_limits(Limit::Bytes(min), None);
        let low = FakeResources {
            memory: Some((6 * GIB, 800 * MIB)),
            slice_headroom: None,
            awake_members: 0,
        };
        let recovered = FakeResources {
            memory: Some((6 * GIB, min + HYSTERESIS_MARGIN)),
            slice_headroom: None,
            awake_members: 0,
        };

        // m1 先來，m2 後到。
        assert!(gate
            .check(&limits, &low, "t1", "m1", false, false, 0)
            .is_err());
        assert!(gate
            .check(&limits, &low, "t1", "m2", false, false, 1_000)
            .is_err());
        assert_eq!(gate.waiting_order(), vec![("t1", "m1"), ("t1", "m2")]);

        // 資源恢復後，m2 搶先檢查不可插隊。
        let m2_blocked = gate
            .check(&limits, &recovered, "t1", "m2", false, false, 2_000)
            .unwrap_err();
        assert!(matches!(
            m2_blocked.reason,
            BlockReason::QueuedBehind { ahead: 1 }
        ));

        // m1 開始穩定計時並於 10 秒後放行。
        assert!(gate
            .check(&limits, &recovered, "t1", "m1", false, false, 2_000)
            .is_err());
        assert_eq!(
            gate.check(&limits, &recovered, "t1", "m1", false, false, 12_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        assert_eq!(gate.waiting_order(), vec![("t1", "m2")]);

        // m2 現在成為隊首，必須獨立確認 10 秒，避免與 m1 瞬間同時放行。
        assert!(gate
            .check(&limits, &recovered, "t1", "m2", false, false, 12_000)
            .is_err());
        assert_eq!(
            gate.check(&limits, &recovered, "t1", "m2", false, false, 22_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        assert!(gate.waiting_order().is_empty());
    }

    #[test]
    fn blocks_when_slice_headroom_below_600mb_and_recovers_after_hysteresis() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Off, None);
        let tight_slice = FakeResources {
            memory: Some((16 * GIB, 8 * GIB)),
            slice_headroom: Some(500 * MIB),
            awake_members: 1,
        };
        let err = gate
            .check(&limits, &tight_slice, "t1", "m1", false, false, 0)
            .unwrap_err();
        assert!(matches!(
            err.reason,
            BlockReason::LowSliceHeadroom {
                headroom,
                required
            } if headroom == 500 * MIB && required == SLICE_HEADROOM_MIN
        ));
        assert!(err.detail.contains("成员内存总量余量"), "{}", err.detail);

        let room = FakeResources {
            memory: Some((16 * GIB, 8 * GIB)),
            slice_headroom: Some(SLICE_HEADROOM_MIN),
            awake_members: 1,
        };
        assert!(gate
            .check(&limits, &room, "t1", "m1", false, false, 1_000)
            .is_err());
        assert_eq!(
            gate.check(&limits, &room, "t1", "m1", false, false, 11_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
    }

    #[test]
    fn blocks_at_max_awake_members_and_releases_when_slot_frees() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Off, Some(2));
        let full = FakeResources {
            memory: Some((16 * GIB, 8 * GIB)),
            slice_headroom: None,
            awake_members: 2,
        };
        let err = gate
            .check(&limits, &full, "t1", "m1", false, false, 0)
            .unwrap_err();
        assert!(matches!(
            err.reason,
            BlockReason::MaxAwakeMembers { awake: 2, limit: 2 }
        ));

        // 另一成員休眠空出名額（無記憶體不足時不需等 10 秒）。
        let freed = FakeResources {
            awake_members: 1,
            ..full
        };
        assert_eq!(
            gate.check(&limits, &freed, "t1", "m1", false, false, 1_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
    }

    #[test]
    fn leader_is_never_restricted() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Bytes(4 * GIB), Some(1));
        let exhausted = FakeResources {
            memory: Some((6 * GIB, 100 * MIB)),
            slice_headroom: Some(50 * MIB),
            awake_members: 5,
        };
        assert_eq!(
            gate.check(&limits, &exhausted, "t1", "leader", true, false, 0),
            Ok(AdmitOutcome::Allowed)
        );
        assert!(gate.waiting_order().is_empty());
    }

    #[test]
    fn force_bypasses_all_checks_and_clears_wait_queue_entry() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Bytes(2 * GIB), Some(1));
        let exhausted = FakeResources {
            memory: Some((6 * GIB, 500 * MIB)),
            slice_headroom: Some(100 * MIB),
            awake_members: 3,
        };
        // 先進入等待，確認 m2 排在後面。
        assert!(gate
            .check(&limits, &exhausted, "t1", "m1", false, false, 0)
            .is_err());
        assert!(gate
            .check(&limits, &exhausted, "t1", "m2", false, false, 1_000)
            .is_err());

        // 使用者強制喚醒 m1：立即放行並自等待佇列移除，m2 遞補為隊首。
        let forced = gate
            .check(&limits, &exhausted, "t1", "m1", false, true, 2_000)
            .unwrap();
        assert!(matches!(forced, AdmitOutcome::Forced { bypassed: Some(_) }));
        assert_eq!(gate.waiting_order(), vec![("t1", "m2")]);
    }

    #[test]
    fn poll_next_ready_prevents_reentrant_launch_and_syncs_after_restart() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Bytes(1_024 * MIB), None);
        let recovered = FakeResources {
            memory: Some((6 * GIB, 1_024 * MIB + HYSTERESIS_MARGIN)),
            slice_headroom: None,
            awake_members: 0,
        };

        // 模擬重啟後從資料庫補回兩位等待中的成員。
        gate.sync_waiting(
            &[
                (
                    "t1".into(),
                    "m1".into(),
                    Some("等待资源：本机可用内存 0.8 GB，低于 1.0 GB".into()),
                ),
                (
                    "t1".into(),
                    "m2".into(),
                    Some("等待资源：本机可用内存 0.8 GB，低于 1.0 GB".into()),
                ),
            ],
            |_, _| false,
        );
        assert_eq!(gate.waiting_order(), vec![("t1", "m1"), ("t1", "m2")]);

        // 第一次輪詢：開始 10 秒穩定觀察。
        assert!(matches!(
            gate.poll_next_ready(&limits, &recovered, 10_000),
            PollAction::Waiting(_)
        ));
        // 滿 10 秒：回傳 Launch m1。
        assert_eq!(
            gate.poll_next_ready(&limits, &recovered, 20_000),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "m1".into()
            }
        );
        // 還在啟動中，下一次輪詢回 Busy，不重複派發。
        assert_eq!(
            gate.poll_next_ready(&limits, &recovered, 21_000),
            PollAction::Busy
        );

        // m1 真正呼叫 check 通過後出隊，下一次換 m2。
        assert_eq!(
            gate.check(&limits, &recovered, "t1", "m1", false, false, 21_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        assert_eq!(gate.waiting_order(), vec![("t1", "m2")]);
        // 若 m2 的任務被取消（不再於 waiting_in_db），sync_waiting 應清除它。
        gate.sync_waiting(&[], |_, _| false);
        assert_eq!(
            gate.poll_next_ready(&limits, &recovered, 22_000),
            PollAction::Empty
        );
    }

    #[test]
    fn ample_resources_with_auto_limits_passes() {
        let mut gate = AdmissionGate::new();
        let limits = MemberLimits::default();
        let res = FakeResources::ample();
        assert_eq!(
            gate.check(&limits, &res, "t1", "m1", false, false, 0),
            Ok(AdmitOutcome::Allowed)
        );
    }

    #[test]
    fn replacement_session_reblocked_does_not_wedge_queue_in_busy() {
        let mut gate = AdmissionGate::new();
        let min = 1_024 * MIB;
        let limits = fixed_limits(Limit::Bytes(min), None);
        let low = FakeResources {
            memory: Some((6 * GIB, 800 * MIB)),
            slice_headroom: None,
            awake_members: 0,
        };
        let recovered = FakeResources {
            memory: Some((6 * GIB, min + HYSTERESIS_MARGIN)),
            slice_headroom: None,
            awake_members: 0,
        };

        // 1. 成員 X 進入等待，資源恢復滿 10 秒後 poll_next_ready 放行並將 X 標記為 launching。
        assert!(gate
            .check(&limits, &low, "t1", "sid-x", false, false, 0)
            .is_err());
        assert!(matches!(
            gate.poll_next_ready(&limits, &recovered, 1_000),
            PollAction::Waiting(_)
        ));
        assert_eq!(
            gate.poll_next_ready(&limits, &recovered, 11_000),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "sid-x".into(),
            }
        );

        // 2. 喚醒途中先採用了不在執行中的替代會話 Y（rename_member 把鍵改為 sid-y），
        //    緊接著資源下降導致 check(sid-y) 不通過。
        gate.rename_member("t1", "sid-x", "sid-y");
        assert!(gate
            .check(&limits, &low, "t1", "sid-y", false, false, 11_500)
            .is_err());
        // 模擬舊的 FinishLaunch 只清掉原會話 sid-x。
        gate.finish_launching("t1", "sid-x");

        // 3. 資源恢復後輪詢不得永久停在 Busy，應正常進入穩定觀察並放行 sid-y。
        assert!(matches!(
            gate.poll_next_ready(&limits, &recovered, 20_000),
            PollAction::Waiting(_)
        ));
        assert_eq!(
            gate.poll_next_ready(&limits, &recovered, 30_000),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "sid-y".into(),
            }
        );
        assert_eq!(
            gate.check(&limits, &recovered, "t1", "sid-y", false, false, 30_100),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        assert!(gate.waiting_order().is_empty());
    }

    #[test]
    fn test_live_resources_defaults_to_ample_and_supports_override() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::AppState::for_test(dir.path());
        let res = LiveResources {
            sessions: &state.sessions,
            store: &state.store,
        };
        // 預設測試環境一律回傳充足假讀數與無 slice 限制，不受宿主機真實記憶體或低記憶體環境變數影響。
        assert_eq!(res.memory(), Some(TEST_AMPLE_MEMORY));
        assert_eq!(res.slice_headroom(), None);
        let limits = MemberLimits::default();
        let mut gate = AdmissionGate::new();
        assert_eq!(
            gate.check(&limits, &res, "t1", "m1", false, false, 0),
            Ok(AdmitOutcome::Allowed)
        );

        // 若模擬宿主機低記憶體環境變數有設定，read_host_memory 應確實回傳低記憶體並能被 gate 攔截。
        if let Ok(raw) = std::env::var("TAP_CODE_TEST_HOST_MEM_AVAILABLE_MB") {
            if let Ok(mb) = raw.trim().parse::<u64>() {
                assert_eq!(read_host_memory(), Some((6 * GIB, mb * MIB)));
                if mb < 1_024 {
                    let host_fake = FakeResources {
                        memory: read_host_memory(),
                        slice_headroom: None,
                        awake_members: 0,
                    };
                    assert!(gate
                        .check(&limits, &host_fake, "t1", "m-host", false, false, 0)
                        .is_err());
                }
            }
        }

        // 專門測試覆寫特定假讀數後，LiveResources 即改用覆寫值並正確攔截。
        set_test_resources(
            &state.store,
            TestSnapshot {
                memory: Some((6 * GIB, 500 * MIB)),
                slice_headroom: Some(400 * MIB),
            },
        );
        assert_eq!(res.memory(), Some((6 * GIB, 500 * MIB)));
        assert_eq!(res.slice_headroom(), Some(400 * MIB));
        let mut override_gate = AdmissionGate::new();
        assert!(override_gate
            .check(&limits, &res, "t1", "m2", false, false, 0)
            .is_err());
        clear_test_resources(&state.store);
        assert_eq!(res.memory(), Some(TEST_AMPLE_MEMORY));
        assert_eq!(res.slice_headroom(), None);
    }

    #[test]
    fn max_awake_members_counts_in_flight_launches_across_teams() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Off, Some(1));
        let zero_live = FakeResources {
            memory: Some((16 * GIB, 8 * GIB)),
            slice_headroom: None,
            awake_members: 0,
        };

        // 團隊 1 放行 m1：尚未進入 sessions.live，但已標記為啟動中。
        assert_eq!(
            gate.check(&limits, &zero_live, "t1", "m1", false, false, 1_000),
            Ok(AdmitOutcome::Allowed)
        );
        // 團隊 2 的 m2 立刻嘗試喚醒：必須計入啟動中的 m1，達上限 1 被擋下。
        let blocked = gate
            .check(&limits, &zero_live, "t2", "m2", false, false, 1_100)
            .unwrap_err();
        assert_eq!(
            blocked.reason,
            BlockReason::MaxAwakeMembers { awake: 1, limit: 1 }
        );
        // 輪詢同步也不得把尚未進 live 的 m1 啟動中標記誤清掉。
        gate.sync_waiting(&[("t2".into(), "m2".into(), None)], |_, _| false);
        assert!(matches!(
            gate.poll_next_ready(&limits, &zero_live, 1_200),
            PollAction::Waiting(_)
        ));

        // 若 m1 啟動失敗呼叫 finish_launching，m2 即可立即放行。
        gate.finish_launching("t1", "m1");
        assert_eq!(
            gate.poll_next_ready(&limits, &zero_live, 1_300),
            PollAction::Launch {
                team_id: "t2".into(),
                session_id: "m2".into(),
            }
        );
        // m2 自己呼叫 check 時不會把自己算成超額。
        assert_eq!(
            gate.check(&limits, &zero_live, "t2", "m2", false, false, 1_400),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
    }

    #[test]
    fn launch_failure_applies_exponential_backoff_without_blocking_others() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Off, None);
        let ample = FakeResources::ample();

        // 佇列有 m1 與 m2（模擬從資料庫恢復等待項）。
        gate.sync_waiting(
            &[
                ("t1".into(), "m1".into(), None),
                ("t1".into(), "m2".into(), None),
            ],
            |_, _| false,
        );
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, 1_000),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "m1".into(),
            }
        );

        // m1 照真實流程先經 check 放行，再發生非資源啟動失敗：第 1 次退避 1 分鐘（first_or_changed = true）。
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m1", false, false, 1_050),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        let (first, delay1) = gate.record_launch_failure("t1", "m1", "恢复失败", 1_100);
        assert!(first);
        assert_eq!(delay1, FAILURE_BACKOFF_BASE_MS);
        // 模擬資料庫已寫入失敗原因，下一輪 sync_waiting 把 m1 補回佇列（保留退避計數）。
        gate.sync_waiting(
            &[
                (
                    "t1".into(),
                    "m1".into(),
                    Some("启动失败：恢复失败（将于 1 分钟后重试）".into()),
                ),
                ("t1".into(), "m2".into(), None),
            ],
            |_, _| false,
        );

        // 退避期間不重試 m1，且不得卡住排在後面的 m2：立即放行 m2！
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, 2_000),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "m2".into(),
            }
        );
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m2", false, false, 2_100),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        gate.clear_member("t1", "m2");

        // 只剩退避中的 m1：退避期內回傳空 Waiting（不覆蓋 m1 的失敗原因）。
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, 30_000),
            PollAction::Waiting(Vec::new())
        );

        // 滿 1 分鐘後再次嘗試放行 m1：照真實流程先經 check 放行再失敗，
        // 退避必須從 1 分鐘升到 2 分鐘，且同一原因 first_or_changed = false 不再重複通知。
        let t2 = 1_100 + FAILURE_BACKOFF_BASE_MS;
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, t2),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "m1".into(),
            }
        );
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m1", false, false, t2),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        let (second, delay2) = gate.record_launch_failure("t1", "m1", "恢复失败", t2 + 100);
        assert!(!second, "同一原因第二次失败不应再次通知");
        assert_eq!(delay2, 2 * FAILURE_BACKOFF_BASE_MS);

        // 下輪資料庫同步補回後，滿 2 分鐘再經 check 放行又失敗：退避升至 4 分鐘。
        let db = [(
            "t1".to_string(),
            "m1".to_string(),
            Some("启动失败：恢复失败（将于 2 分钟后重试）".to_string()),
        )];
        gate.sync_waiting(&db, |_, _| false);
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, t2 + 100 + FAILURE_BACKOFF_BASE_MS),
            PollAction::Waiting(Vec::new())
        );
        let t3 = t2 + 100 + 2 * FAILURE_BACKOFF_BASE_MS;
        assert_eq!(
            gate.poll_next_ready(&limits, &ample, t3),
            PollAction::Launch {
                team_id: "t1".into(),
                session_id: "m1".into(),
            }
        );
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m1", false, false, t3),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        let (third, delay3) = gate.record_launch_failure("t1", "m1", "恢复失败", t3 + 100);
        assert!(!third);
        assert_eq!(delay3, 4 * FAILURE_BACKOFF_BASE_MS);

        // 真正啟動成功呼叫 clear_member 後，才清除退避紀錄。
        gate.clear_member("t1", "m1");
        let (after_clear, delay_reset) =
            gate.record_launch_failure("t1", "m1", "恢复失败", t3 + 200);
        assert!(after_clear);
        assert_eq!(delay_reset, FAILURE_BACKOFF_BASE_MS);
    }

    #[test]
    fn manual_wake_during_backoff_does_not_report_queued_behind_zero() {
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Off, None);
        let ample = FakeResources::ample();

        // 1. m1 放行後啟動失敗進入 1 分鐘退避，由資料庫同步回佇列。
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m1", false, false, 1_000),
            Ok(AdmitOutcome::Allowed)
        );
        gate.record_launch_failure("t1", "m1", "恢复失败", 1_100);
        let db = [(
            "t1".to_string(),
            "m1".to_string(),
            Some("启动失败：恢复失败（将于 1 分钟后重试）".to_string()),
        )];
        gate.sync_waiting(&db, |_, _| false);

        // 2. 退避期間使用者手動喚醒或新派工（資源充足、前方無其他非退避成員）：
        //    直接放行嘗試啟動（不誤回「等待资源：正在排队等待唤醒（前方还有 0 名成员）」）。
        assert_eq!(
            gate.check(&limits, &ample, "t1", "m1", false, false, 5_000),
            Ok(AdmitOutcome::AllowedAfterWait)
        );
        // 若此次手動嘗試依舊失敗，退避紀錄仍在，累計升為第 2 次。
        let (again, delay2) = gate.record_launch_failure("t1", "m1", "恢复失败", 5_100);
        assert!(!again);
        assert_eq!(delay2, 2 * FAILURE_BACKOFF_BASE_MS);
    }

    #[test]
    fn poll_next_ready_with_snapshot_does_not_reinvoke_live_probes() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct CountingResources {
            calls: AtomicUsize,
        }
        impl Resources for CountingResources {
            fn memory(&self) -> Option<(u64, u64)> {
                Some((6 * GIB, 800 * MIB))
            }
            fn slice_headroom(&self) -> Option<u64> {
                self.calls.fetch_add(1, Ordering::Relaxed);
                None
            }
            fn awake_members(&self) -> usize {
                0
            }
        }
        let mut gate = AdmissionGate::new();
        let limits = fixed_limits(Limit::Bytes(1_024 * MIB), None);
        let probe = CountingResources {
            calls: AtomicUsize::new(0),
        };
        // 透過 ResourceSnapshot 預先採集一次後，即使佇列有多人，底層探測只呼叫 1 次。
        let snap = ResourceSnapshot {
            memory: probe.memory(),
            slice_headroom: probe.slice_headroom(),
            awake_sessions: HashSet::new(),
        };
        assert_eq!(probe.calls.load(Ordering::Relaxed), 1);
        assert!(gate
            .check(&limits, &snap, "t1", "m1", false, false, 0)
            .is_err());
        assert!(gate
            .check(&limits, &snap, "t1", "m2", false, false, 0)
            .is_err());
        assert!(matches!(
            gate.poll_next_ready(&limits, &snap, 1_000),
            PollAction::Waiting(items) if items.len() == 2
        ));
        assert_eq!(probe.calls.load(Ordering::Relaxed), 1);
    }
}
