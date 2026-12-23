//! 記憶體保護觸發狀態機（純單調時鐘、只觀測不發訊號）。
//!
//! 核心規則：
//! - 時間基準：Linux `CLOCK_BOOTTIME`（含系統休眠時間），同一次開機內單調有效；換一次開機須整個重置。
//! - 參數分離：[`Thresholds`] 僅含使用者可調的 6 項參數；[`FixedLimits`] 封裝第一版固定的危急秒數、
//!   樣本缺口上限、恢復秒數、冷卻秒數、十分鐘視窗次數與無候選退避時間，並具完整上下界驗證。
//! - 三條獨立觸發路徑（不跨路徑累加秒數，`L = min(cap, total * percent / 100)`）：
//!   1. 危急低水位：`available <= L / 2` 連續滿 3 秒；
//!   2. 持續壓力：`(some.avg10 >= 門檻 || full.avg10 >= 門檻)` 且 `available <= 2L` 連續滿 10 秒（無 PSI 時停用）；
//!   3. 低可用量：`available <= L` 連續滿 15 秒。
//! - 連續性與時鐘回退：首次有效樣本只立起點不補算；樣本間隔超過 3 秒或缺少水位時重建連續性；
//!   時鐘異常回退時保守保留已記下的動作預算與剩餘冷卻／退避（絕不清空預算，也不異常拉長冷卻）。
//! - 動作限速與無候選退避：每次動作後冷卻 60 秒（期間不累計觸發，結束後重新滿足持續時間）；
//!   10 分鐘視窗內最多 2 次，超過轉只提醒直至恢復；無候選或動作失敗時進入至少 5 分鐘退避，避免頻繁全機掃描。
//! - 跨重啟狀態交接：提供 [`PersistedState`]、[`MemoryGuardPolicy::export_state`] 與
//!   [`MemoryGuardPolicy::restore_state`] 搭配 `boot_id` 與 `CLOCK_BOOTTIME` 持久化。

use crate::system::MemoryPressure;
use std::{collections::VecDeque, time::Duration};

const MIB: u64 = 1024 * 1024;

/// 面向使用者的統一參數錯誤訊息（400 回應，不含內部術語）。
pub const INVALID_THRESHOLDS_MESSAGE: &str = "内存保护阈值有误";

/// 參數檢查失敗的具體欄位原因（供日誌與單元測試精確驗證）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThresholdError {
    LowAvailablePercentOutOfRange,
    LowAvailableCapOutOfRange,
    LowAvailableDurationOutOfRange,
    PressureSomeOutOfRange,
    PressureFullOutOfRange,
    PressureFullExceedsSome,
    PressureDurationOutOfRange,
}

/// 使用者可調整的記憶體保護門檻（明示單位）。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Thresholds {
    /// 可用記憶體低水位比例門檻（百分比，預設 8%，允許範圍 2..=20）。
    pub low_available_percent: u8,
    /// 可用記憶體低水位上限（單位 MiB，預設 1024 MiB 即 1 GiB，允許範圍 128..=2048）。
    pub low_available_cap_mib: u32,
    /// 低可用量路徑連續持續時間（單位秒，預設 15 秒，允許範圍 5..=60）。
    pub low_available_duration_secs: u64,
    /// 持續壓力路徑 `some.avg10` 門檻（百分比，預設 25.0%，允許範圍 1.0..=100.0）。
    pub pressure_some_avg10: f64,
    /// 持續壓力路徑 `full.avg10` 門檻（百分比，預設 10.0%，允許範圍 1.0..=100.0 且 `<= pressure_some_avg10`）。
    pub pressure_full_avg10: f64,
    /// 持續壓力路徑連續持續時間（單位秒，預設 10 秒，允許範圍 5..=60）。
    pub pressure_duration_secs: u64,
}

impl Default for Thresholds {
    fn default() -> Self {
        Self {
            low_available_percent: 8,
            low_available_cap_mib: 1024,
            low_available_duration_secs: 15,
            pressure_some_avg10: 25.0,
            pressure_full_avg10: 10.0,
            pressure_duration_secs: 10,
        }
    }
}

impl Thresholds {
    /// 驗證使用者可調參數是否在方案允許範圍內；不合法時回傳面向頁面的統一文案。
    pub fn validate(&self) -> Result<(), &'static str> {
        self.validate_detail()
            .map_err(|_| INVALID_THRESHOLDS_MESSAGE)
    }

    /// 驗證使用者可調參數並回傳具體欄位錯誤。
    pub fn validate_detail(&self) -> Result<(), ThresholdError> {
        if !(2..=20).contains(&self.low_available_percent) {
            return Err(ThresholdError::LowAvailablePercentOutOfRange);
        }
        if !(128..=2048).contains(&self.low_available_cap_mib) {
            return Err(ThresholdError::LowAvailableCapOutOfRange);
        }
        if !(5..=60).contains(&self.low_available_duration_secs) {
            return Err(ThresholdError::LowAvailableDurationOutOfRange);
        }
        if !self.pressure_some_avg10.is_finite()
            || !(1.0..=100.0).contains(&self.pressure_some_avg10)
        {
            return Err(ThresholdError::PressureSomeOutOfRange);
        }
        if !self.pressure_full_avg10.is_finite()
            || !(1.0..=100.0).contains(&self.pressure_full_avg10)
        {
            return Err(ThresholdError::PressureFullOutOfRange);
        }
        if self.pressure_full_avg10 > self.pressure_some_avg10 {
            return Err(ThresholdError::PressureFullExceedsSome);
        }
        if !(5..=60).contains(&self.pressure_duration_secs) {
            return Err(ThresholdError::PressureDurationOutOfRange);
        }
        Ok(())
    }

    pub fn low_available_cap_bytes(&self) -> u64 {
        u64::from(self.low_available_cap_mib).saturating_mul(MIB)
    }

    pub fn low_available_duration(&self) -> Duration {
        Duration::from_secs(self.low_available_duration_secs)
    }

    pub fn pressure_duration(&self) -> Duration {
        Duration::from_secs(self.pressure_duration_secs)
    }

    /// 計算低可用量基準線 `L = min(cap, total * percent / 100)`。
    pub fn low_watermark(&self, total_bytes: u64) -> u64 {
        let pct_bytes =
            ((u128::from(total_bytes) * u128::from(self.low_available_percent)) / 100) as u64;
        pct_bytes.min(self.low_available_cap_bytes())
    }

    /// 計算當前總記憶體對應的完整水位線（`L`、`2L`、`L / 2`）。
    pub fn watermarks(&self, total: u64, available: u64) -> Watermarks {
        let low = self.low_watermark(total);
        Watermarks {
            total,
            available,
            low,
            high: low.saturating_mul(2),
            critical: low / 2,
        }
    }

    fn psi_exceeded(&self, pressure: MemoryPressure) -> bool {
        pressure.some_avg10 >= self.pressure_some_avg10
            || pressure.full_avg10 >= self.pressure_full_avg10
    }
}

/// 第一版固定的安全邊界參數（不開放由使用者設定或 HTTP PATCH 修改）。
///
/// 危急路徑在相隔恰好 `max_sample_gap`（3 秒）的兩筆樣本即達標是方案有意維持的規則：
/// 守護程序被排程延遲本身即代表主機壓力已高，若將連續性門檻設得過嚴，系統高壓抖動時將永遠無法出手。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FixedLimits {
    /// 危急低水位路徑（`available <= L / 2`）連續持續時間（固定 3 秒，安全界線 1..=5 秒）。
    pub critical_duration: Duration,
    /// 相鄰樣本允許的最大時間間隔；超過此值視為採樣缺口並重建連續性（固定 3 秒，安全界線 1..=3 秒）。
    pub max_sample_gap: Duration,
    /// 事故恢復條件須連續維持的時間（固定 30 秒，安全界線 5..=300 秒）。
    pub recovery_duration: Duration,
    /// 每次動作後的冷卻時間（固定 60 秒，安全界線 10..=600 秒，絕不可為 0）。
    pub cooldown: Duration,
    /// 動作次數滑動視窗長度（固定 600 秒即 10 分鐘，安全界線 60..=3600 秒且須 `>= cooldown`）。
    pub window_duration: Duration,
    /// 滑動視窗內允許的最大動作次數（固定 2 次，安全界線 1..=2）。
    pub max_actions_in_window: usize,
    /// 無候選或動作失敗後的掃描與提示退避時間（固定 300 秒即 5 分鐘，安全界線 60..=3600 秒）。
    pub no_candidate_backoff: Duration,
}

impl Default for FixedLimits {
    fn default() -> Self {
        Self {
            critical_duration: Duration::from_secs(3),
            max_sample_gap: Duration::from_secs(3),
            recovery_duration: Duration::from_secs(30),
            cooldown: Duration::from_secs(60),
            window_duration: Duration::from_secs(600),
            max_actions_in_window: 2,
            no_candidate_backoff: Duration::from_secs(300),
        }
    }
}

impl FixedLimits {
    /// 驗證固定安全參數是否在允許的上下界內，避免測試或內部調參意外破壞冷卻與預算保護。
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.critical_duration < Duration::from_secs(1)
            || self.critical_duration > Duration::from_secs(5)
        {
            return Err("危急低水位持续时间超出安全范围");
        }
        if self.max_sample_gap < Duration::from_secs(1)
            || self.max_sample_gap > Duration::from_secs(3)
        {
            return Err("采样间隔上限超出安全范围");
        }
        if self.recovery_duration < Duration::from_secs(5)
            || self.recovery_duration > Duration::from_secs(300)
        {
            return Err("恢复持续时间超出安全范围");
        }
        if self.cooldown < Duration::from_secs(10) || self.cooldown > Duration::from_secs(600) {
            return Err("冷却时间超出安全范围");
        }
        if self.window_duration < Duration::from_secs(60)
            || self.window_duration > Duration::from_secs(3600)
            || self.window_duration < self.cooldown
        {
            return Err("动作统计窗口超出安全范围");
        }
        if !(1..=2).contains(&self.max_actions_in_window) {
            return Err("动作次数上限超出安全范围");
        }
        if self.no_candidate_backoff < Duration::from_secs(60)
            || self.no_candidate_backoff > Duration::from_secs(3600)
        {
            return Err("无候选退避时间超出安全范围");
        }
        Ok(())
    }
}

/// 依總記憶體計算出的當次水位基準（位元組）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Watermarks {
    pub total: u64,
    pub available: u64,
    /// `L = min(cap, percent% × total)`。
    pub low: u64,
    /// `2L`（持續壓力上限與恢復水位下限）。
    pub high: u64,
    /// `L / 2`（危急低水位門檻）。
    pub critical: u64,
}

/// 單次注入給狀態機的觀測樣本。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Sample {
    /// 單調時間戳，時間基準為 Linux `CLOCK_BOOTTIME`（含休眠時間，同一次開機內有效；換開機須重置狀態）。
    pub at: Duration,
    /// 主機 `(MemTotal, MemAvailable)` 位元組；缺值或不可讀時為 `None`。
    pub memory: Option<(u64, u64)>,
    /// Linux memory PSI 讀數；不可用或損壞時為 `None`（僅停用持續壓力路徑）。
    pub pressure: Option<MemoryPressure>,
}

/// 觸發介入的三條獨立路徑。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TriggerPath {
    /// 危急低水位：`available <= L / 2` 連續達標（優先度最高）。
    CriticalLowAvailable,
    /// 持續壓力：`(some.avg10 >= 門檻 || full.avg10 >= 門檻)` 且 `available <= 2L` 連續達標。
    SustainedPressure,
    /// 低可用量：`available <= L` 連續達標。
    LowAvailable,
}

/// 達標但僅提醒不動作的原因。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotifyReason {
    /// 10 分鐘視窗內動作次數已達上限，轉只提醒直至滿足恢復條件。
    ActionBudgetExhausted,
}

/// 進入無動作掃描退避（預設 5 分鐘）的原因。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BackoffReason {
    /// 壓力達標但未找到可安全結束的合格會話工作程序。
    NoCandidate,
    /// 送出終止訊號或確認退出流程失敗。
    ActionFailed,
    /// 使用者設定為「仅提醒」模式，僅記錄與提示而不執行任何結束動作。
    NotifyOnlyMode,
}

/// 單次樣本觀測後的狀態機決策（步驟①只觀測不發訊號）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    /// 正常空閒，無條件達標或累計中。
    Idle,
    /// 缺少有效主機水位（`MemTotal`／`MemAvailable`），已重建連續性，不動作。
    NoMemoryData,
    /// 可用量高於 `2L`，但 PSI 超標：只記壓力狀態，不觸發動作。
    PressureOnly,
    /// 至少一條觸發路徑正在累計連續時間，或處於進行中事故但尚未達再次觸發／恢復條件。
    Observing,
    /// 處於動作後 60 秒冷卻期內（不累計觸發時間，但仍持續追蹤恢復條件）。
    CoolingDown { remaining: Duration },
    /// 無候選或動作失敗後的掃描與告警退避期內（預設至少 5 分鐘不再掃描與重複提示，但仍追蹤恢復條件）。
    NoCandidateBackoff {
        remaining: Duration,
        reason: BackoffReason,
    },
    /// 某條路徑已達標且未在冷卻、退避與預算上限內：只觀測模式下標示「此時會動手」。
    WouldAct {
        path: TriggerPath,
        actions_in_window: usize,
    },
    /// 某條路徑已達標，但因 10 分鐘內動作次數達上限，轉為只提醒直至恢復。
    NotifyOnly {
        path: TriggerPath,
        reason: NotifyReason,
        /// 是否為本次事故首次轉入預算用盡只提醒狀態（供步驟④做通知去重）。
        first_in_incident: bool,
    },
    /// 事故期間連續滿足恢復條件滿 30 秒，本次事故結束。
    Recovered,
}

/// 各條路徑與恢復條件當下已連續滿足的時間，供觀測日誌與後續設定頁顯示。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StreakDurations {
    pub low_available: Duration,
    pub sustained_pressure: Duration,
    pub critical_low_available: Duration,
    pub recovery: Duration,
}

/// 單次觀測輸出的完整快照。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Observation {
    pub at: Duration,
    pub decision: Decision,
    pub watermarks: Option<Watermarks>,
    pub pressure: Option<MemoryPressure>,
    pub psi_available: bool,
    pub pressure_only: bool,
    pub incident_active: bool,
    pub incident_id: u64,
    pub budget_exhausted: bool,
    pub actions_in_window: usize,
    pub cooldown_remaining: Duration,
    pub backoff_remaining: Duration,
    /// 跨事故的「無可安全結束的會話程序」提醒冷卻剩餘時間（5 分鐘內不重複發提醒，但新事故照常掃描）。
    pub no_candidate_notify_remaining: Duration,
    pub streaks: StreakDurations,
    /// 本次樣本是否因間隔超過 `max_sample_gap` 或時鐘回退而重建連續性。
    pub continuity_reset: bool,
    /// 本次樣本是否偵測到單調時鐘異常回退（已採保守平移保護預算）。
    pub clock_regressed: bool,
}

/// 跨 guard 重啟持久化所需的最小狀態（純資料結構，不依賴 serde，搭配 `boot_id` 與 `CLOCK_BOOTTIME` 使用）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PersistedState {
    /// 產生此狀態時的 Linux 開機識別碼（`/proc/sys/kernel/random/boot_id`）。
    pub boot_id: String,
    /// 最後一次寫入狀態時的 `CLOCK_BOOTTIME` 時間戳。
    pub saved_at: Duration,
    /// 本次開機 10 分鐘視窗內已記錄的動作時間戳（`CLOCK_BOOTTIME`）。
    pub action_timestamps: Vec<Duration>,
    /// 動作冷卻截止點（`CLOCK_BOOTTIME`）。
    pub cooldown_until: Option<Duration>,
    /// 當前事故內無候選／動作失敗／僅提醒退避截止點與原因（`CLOCK_BOOTTIME`）。
    pub rescan_after: Option<(Duration, BackoffReason)>,
    /// 跨事故保留的「無候選」提醒冷卻截止點（`CLOCK_BOOTTIME`，5 分鐘內只發一次提示）。
    pub no_candidate_notify_after: Option<Duration>,
    /// 跨事故保留的「仅提醒」模式提醒冷卻截止點（5 分鐘內只發一次提示）。
    pub notify_only_notify_after: Option<Duration>,
    /// 跨事故保留的「動作預算用盡」提醒冷卻截止點（5 分鐘內只發一次提示）。
    pub budget_exhausted_notify_after: Option<Duration>,
    /// 跨事故保留的「事件檔無法寫入／槽位不足」提醒冷卻截止點（5 分鐘內只發一次提示）。
    pub storage_unavailable_notify_after: Option<Duration>,
    /// 是否處於未恢復的進行中事故。
    pub incident_active: bool,
    /// 本次事故是否已達 10 分鐘上限而轉為只提醒直至恢復。
    pub budget_exhausted_until_recovery: bool,
    /// 本次事故是否已發出過預算用盡提醒。
    pub budget_notified: bool,
    /// 事故遞增編號（同一次開機內遞增，步驟④去重須搭配 `boot_id` 作為複合鍵）。
    pub incident_id: u64,
}

/// 匯入持久化狀態的結果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RestoreOutcome {
    /// 同一次開機：已還原預算、冷卻、退避與事故狀態，並重建連續性計時器。
    Restored,
    /// 無法取得開機識別碼（任一方為空）：採保守策略不清空預算，還原後強制轉為只提醒直至恢復。
    RestoredConservative,
    /// 開機識別碼皆存在且明確不同：視為換一次開機，整個狀態已重置。
    ResetNewBoot,
}

/// 單調時鐘記憶體保護觸發狀態機（純資料結構、無背景執行緒、無系統呼叫）。
#[derive(Clone, Debug)]
pub struct MemoryGuardPolicy {
    thresholds: Thresholds,
    limits: FixedLimits,
    last_sample_at: Option<Duration>,
    low_since: Option<Duration>,
    pressure_since: Option<Duration>,
    critical_since: Option<Duration>,
    recovery_since: Option<Duration>,
    incident_active: bool,
    incident_id: u64,
    budget_exhausted_until_recovery: bool,
    budget_notified: bool,
    cooldown_until: Option<Duration>,
    rescan_after: Option<(Duration, BackoffReason)>,
    no_candidate_notify_after: Option<Duration>,
    notify_only_notify_after: Option<Duration>,
    budget_exhausted_notify_after: Option<Duration>,
    storage_unavailable_notify_after: Option<Duration>,
    action_timestamps: VecDeque<Duration>,
}

impl Default for MemoryGuardPolicy {
    fn default() -> Self {
        Self::with_defaults()
    }
}

impl MemoryGuardPolicy {
    /// 以使用者可調門檻與第一版固定安全邊界建立狀態機；門檻不合法時回傳錯誤原因。
    pub fn new(thresholds: Thresholds) -> Result<Self, &'static str> {
        Self::with_limits(thresholds, FixedLimits::default())
    }

    /// 以自訂可調門檻與固定邊界建立狀態機（供內部測試驗證固定邊界與上下限）。
    pub fn with_limits(thresholds: Thresholds, limits: FixedLimits) -> Result<Self, &'static str> {
        thresholds.validate()?;
        limits.validate()?;
        Ok(Self {
            thresholds,
            limits,
            last_sample_at: None,
            low_since: None,
            pressure_since: None,
            critical_since: None,
            recovery_since: None,
            incident_active: false,
            incident_id: 0,
            budget_exhausted_until_recovery: false,
            budget_notified: false,
            cooldown_until: None,
            rescan_after: None,
            no_candidate_notify_after: None,
            notify_only_notify_after: None,
            budget_exhausted_notify_after: None,
            storage_unavailable_notify_after: None,
            action_timestamps: VecDeque::new(),
        })
    }

    /// 以方案預設門檻與固定安全邊界建立狀態機。
    pub fn with_defaults() -> Self {
        Self::new(Thresholds::default()).expect("預設記憶體保護門檻必定合法")
    }

    pub fn thresholds(&self) -> &Thresholds {
        &self.thresholds
    }

    pub fn limits(&self) -> &FixedLimits {
        &self.limits
    }

    /// 套用新門檻（供後續步驟④更新設定時使用）；門檻變更後重建所有路徑與恢復連續性。
    pub fn update_thresholds(&mut self, thresholds: Thresholds) -> Result<(), &'static str> {
        thresholds.validate()?;
        self.thresholds = thresholds;
        self.reset_streaks();
        self.last_sample_at = None;
        Ok(())
    }

    /// 檢視目前十分鐘滑動視窗內有效的動作次數（與 `prune_window` 一致：對未來時間戳保守保留不剔除）。
    pub fn actions_in_window(&self, now: Duration) -> usize {
        self.action_timestamps
            .iter()
            .filter(|&&ts| !self.is_action_expired(ts, now))
            .count()
    }

    /// 匯出跨 guard 重啟持久化所需的最小狀態（呼叫端須傳入當前 `boot_id` 與 `CLOCK_BOOTTIME`）。
    pub fn export_state(&self, boot_id: impl Into<String>, now: Duration) -> PersistedState {
        let actions: Vec<Duration> = self
            .action_timestamps
            .iter()
            .copied()
            .filter(|&ts| !self.is_action_expired(ts, now))
            .collect();
        let cooldown_until = self.cooldown_until.filter(|&until| until > now);
        let rescan_after = self.rescan_after.filter(|&(until, _)| until > now);
        let no_candidate_notify_after = self.no_candidate_notify_after.filter(|&until| until > now);
        let notify_only_notify_after = self.notify_only_notify_after.filter(|&until| until > now);
        let budget_exhausted_notify_after = self
            .budget_exhausted_notify_after
            .filter(|&until| until > now);
        let storage_unavailable_notify_after = self
            .storage_unavailable_notify_after
            .filter(|&until| until > now);
        PersistedState {
            boot_id: boot_id.into(),
            saved_at: now,
            action_timestamps: actions,
            cooldown_until,
            rescan_after,
            no_candidate_notify_after,
            notify_only_notify_after,
            budget_exhausted_notify_after,
            storage_unavailable_notify_after,
            incident_active: self.incident_active,
            budget_exhausted_until_recovery: self.budget_exhausted_until_recovery,
            budget_notified: self.budget_notified,
            incident_id: self.incident_id,
        }
    }

    /// 匯入先前記錄的狀態：
    /// - 同一次開機（雙方 `boot_id` 皆非空且相等）：還原預算、冷卻、無候選退避／提醒冷卻與事故旗標，並重建連續性；
    ///   若 `now < state.saved_at` 或存在未來時間戳則採保守平移（絕不放寬限制、不清空預算）。
    /// - 任一方 `boot_id` 讀不到（空字串）：採保守策略不清空預算，還原後強制轉為只提醒直至恢復。
    /// - 雙方 `boot_id` 皆非空且明確不同：換了一次開機，完全重置全部狀態並回傳 [`RestoreOutcome::ResetNewBoot`]。
    pub fn restore_state(
        &mut self,
        state: &PersistedState,
        current_boot_id: &str,
        now: Duration,
    ) -> RestoreOutcome {
        self.reset_all_runtime_state();
        let missing_boot_id = state.boot_id.is_empty() || current_boot_id.is_empty();
        if !missing_boot_id && state.boot_id != current_boot_id {
            return RestoreOutcome::ResetNewBoot;
        }
        self.action_timestamps = state.action_timestamps.iter().copied().collect();
        self.cooldown_until = state.cooldown_until;
        self.rescan_after = state.rescan_after;
        self.no_candidate_notify_after = state.no_candidate_notify_after;
        self.notify_only_notify_after = state.notify_only_notify_after;
        self.budget_exhausted_notify_after = state.budget_exhausted_notify_after;
        self.storage_unavailable_notify_after = state.storage_unavailable_notify_after;
        self.incident_active = state.incident_active;
        self.budget_exhausted_until_recovery = state.budget_exhausted_until_recovery;
        self.budget_notified = state.budget_notified;
        self.incident_id = state.incident_id;
        // 匯入後以舊 saved_at 作參考錨點套用時鐘回退保護，再清空連續性計時器（重啟期間不可算連續）。
        self.last_sample_at = Some(state.saved_at);
        if self.has_clock_regression(now) {
            self.reconcile_clock_regression(now);
        }
        self.prune_window(now);
        self.reset_streaks();
        self.last_sample_at = Some(now);
        if missing_boot_id {
            self.ensure_incident_started();
            self.budget_exhausted_until_recovery = true;
            return RestoreOutcome::RestoredConservative;
        }
        RestoreOutcome::Restored
    }

    /// 狀態檔損壞、版本不符或讀不到時的保守初始化：
    /// 視同動作預算已用完且剛進入 60 秒冷卻，僅允許提醒直至系統連續恢復滿 30 秒，防止重啟清掉限速。
    pub fn enter_conservative_unknown(&mut self, now: Duration) {
        self.reset_all_runtime_state();
        self.last_sample_at = Some(now);
        self.ensure_incident_started();
        self.budget_exhausted_until_recovery = true;
        self.cooldown_until = Some(now.saturating_add(self.limits.cooldown));
    }

    /// 查詢當前是否允許發出「未找到可安全结束的会话程序」提醒（跨事故 5 分鐘冷卻）。
    pub fn should_notify_no_candidate(&self, now: Duration) -> bool {
        self.no_candidate_notify_after
            .is_none_or(|until| now >= until)
    }

    /// 只觀測模式入口：推進單次樣本；當路徑達標且可動作時自動記錄「此時會動手」、進入 60 秒冷卻並計入十分鐘預算。
    pub fn observe(&mut self, sample: Sample) -> Observation {
        let mut obs = self.evaluate(sample);
        if let Decision::WouldAct { path, .. } = obs.decision {
            self.commit_action(sample.at);
            let count = self.action_timestamps.len();
            obs.decision = Decision::WouldAct {
                path,
                actions_in_window: count,
            };
            obs.incident_active = self.incident_active;
            obs.incident_id = self.incident_id;
            obs.actions_in_window = count;
            obs.cooldown_remaining = self.cooldown_remaining(sample.at);
            obs.streaks = self.streaks(sample.at);
        }
        obs
    }

    /// 不記錄動作的評估入口（供步驟②③使用）：
    /// - 自動結束模式：達標回 `WouldAct` 後由呼叫端掃描候選，依結果呼叫 [`Self::commit_action`]、
    ///   [`Self::record_no_candidate`] 或 [`Self::record_action_failure`]。
    /// - 「仅提醒」模式：不應呼叫 `observe`／`commit_action`（以免誤扣動作預算或出現
    ///   `ActionBudgetExhausted`），應在 `evaluate` 回 `WouldAct` 後改呼叫 [`Self::record_notify_only`]，
    ///   以 5 分鐘退避限制提醒頻率。
    pub fn evaluate(&mut self, sample: Sample) -> Observation {
        let now = sample.at;
        let clock_regressed = self.has_clock_regression(now);
        let mut continuity_reset = false;
        if clock_regressed {
            self.reconcile_clock_regression(now);
            self.reset_streaks();
            continuity_reset = true;
        } else if let Some(prev) = self.last_sample_at {
            if now.saturating_sub(prev) > self.limits.max_sample_gap {
                self.reset_streaks();
                continuity_reset = true;
            }
        }
        self.prune_window(now);

        let Some((total, available)) = sample.memory.filter(|&(t, a)| t > 0 && a <= t) else {
            self.reset_streaks();
            self.last_sample_at = None;
            return self.snapshot(
                now,
                Decision::NoMemoryData,
                None,
                sample.pressure,
                false,
                continuity_reset,
                clock_regressed,
            );
        };

        let watermarks = self.thresholds.watermarks(total, available);
        let psi = sample.pressure;
        let psi_high = psi.is_some_and(|p| self.thresholds.psi_exceeded(p));
        let pressure_only = psi_high && available > watermarks.high;

        // 記錄本次有效樣本時間（用於下一次判斷是否超過 3 秒缺口或時鐘回退）。
        self.last_sample_at = Some(now);

        // 先更新事故恢復計時器（冷卻與無候選退避期間亦正常追蹤恢復：available > 2L 且無高 PSI 持續 30 秒）。
        let recovered = if self.incident_active {
            let recovery_ok = available > watermarks.high && !psi_high;
            if recovery_ok {
                let start = *self.recovery_since.get_or_insert(now);
                if now.saturating_sub(start) >= self.limits.recovery_duration {
                    self.incident_active = false;
                    self.budget_exhausted_until_recovery = false;
                    self.budget_notified = false;
                    self.rescan_after = None;
                    self.recovery_since = None;
                    true
                } else {
                    false
                }
            } else {
                self.recovery_since = None;
                false
            }
        } else {
            self.recovery_since = None;
            false
        };

        // 冷卻期間（now < cooldown_until）不累計三條觸發路徑，確保冷卻結束後重新取完整樣本並重新滿足持續時間。
        let cooldown_remaining = self.cooldown_remaining(now);
        if !cooldown_remaining.is_zero() {
            self.reset_trigger_streaks();
            let decision = if recovered {
                Decision::Recovered
            } else {
                Decision::CoolingDown {
                    remaining: cooldown_remaining,
                }
            };
            return self.snapshot(
                now,
                decision,
                Some(watermarks),
                psi,
                pressure_only,
                continuity_reset,
                clock_regressed,
            );
        } else if self.cooldown_until.is_some() {
            self.cooldown_until = None;
        }

        // 無候選／動作失敗退避期間（預設 5 分鐘）不重複回傳 WouldAct，避免頻繁掃描整台機器。
        if let Some((until, reason)) = self.rescan_after {
            if now < until {
                self.reset_trigger_streaks();
                let decision = if recovered {
                    Decision::Recovered
                } else {
                    Decision::NoCandidateBackoff {
                        remaining: until.saturating_sub(now),
                        reason,
                    }
                };
                return self.snapshot(
                    now,
                    decision,
                    Some(watermarks),
                    psi,
                    pressure_only,
                    continuity_reset,
                    clock_regressed,
                );
            }
            self.rescan_after = None;
        }

        // 更新三條獨立觸發路徑（不跨路徑累加秒數）。
        let low_hit = available <= watermarks.low;
        let pressure_hit = psi_high && available <= watermarks.high;
        let critical_hit = available <= watermarks.critical;

        update_streak(&mut self.low_since, low_hit, now);
        update_streak(&mut self.pressure_since, pressure_hit, now);
        update_streak(&mut self.critical_since, critical_hit, now);

        // 依嚴重程度決定是否達標：危急低水位 > 持續壓力 > 低可用量。
        let triggered = self.triggered_path(now);

        let decision = if let Some(path) = triggered {
            // 先決定本次事故的編號；掃描、提醒與後續送出 TERM 都沿用它。
            self.ensure_incident_started();
            if self.budget_exhausted_until_recovery
                || self.action_timestamps.len() >= self.limits.max_actions_in_window
            {
                self.budget_exhausted_until_recovery = true;
                self.recovery_since = None;
                let first_in_incident = !self.budget_notified;
                self.budget_notified = true;
                Decision::NotifyOnly {
                    path,
                    reason: NotifyReason::ActionBudgetExhausted,
                    first_in_incident,
                }
            } else {
                Decision::WouldAct {
                    path,
                    actions_in_window: self.action_timestamps.len() + 1,
                }
            }
        } else if recovered {
            Decision::Recovered
        } else if pressure_only {
            Decision::PressureOnly
        } else if low_hit || pressure_hit || critical_hit || self.incident_active {
            Decision::Observing
        } else {
            Decision::Idle
        };

        self.snapshot(
            now,
            decision,
            Some(watermarks),
            psi,
            pressure_only,
            continuity_reset,
            clock_regressed,
        )
    }

    /// 記錄一次已確認進入動作（送 TERM 或只觀測記下「會動手」）：
    /// 寫入 10 分鐘視窗、啟動 60 秒冷卻、開啟事故並重置三條觸發路徑計時器。
    pub fn commit_action(&mut self, at: Duration) {
        if self.has_clock_regression(at) {
            self.reconcile_clock_regression(at);
        }
        self.prune_window(at);
        self.action_timestamps.push_back(at);
        self.ensure_incident_started();
        self.recovery_since = None;
        self.rescan_after = None;
        self.cooldown_until = Some(at.saturating_add(self.limits.cooldown));
        self.reset_trigger_streaks();
    }

    /// 記錄本次達標掃描後「沒有可安全結束的合格候選」（供步驟②③使用）：
    /// 開啟事故並進入本次事故的 5 分鐘掃描退避，不消耗十分鐘動作預算，並重置觸發計時器；
    /// 同時維護跨事故 5 分鐘提醒冷卻，回傳 `true` 表示本次應發送「未找到可安全结束的会话程序」提醒，
    /// 回傳 `false` 表示 5 分鐘內已發過同類提醒（新事故雖照常掃描，但本次不重複提示）。
    pub fn record_no_candidate(&mut self, at: Duration) -> bool {
        self.record_backoff(at, BackoffReason::NoCandidate);
        let should_notify = self.should_notify_no_candidate(at);
        if should_notify {
            self.no_candidate_notify_after =
                Some(at.saturating_add(self.limits.no_candidate_backoff));
        }
        should_notify
    }

    /// 記錄「仅提醒」模式已觸發一次提醒：
    /// 啟動 5 分鐘掃描退避（不消耗 10 分鐘自動動作預算，亦不產生 `ActionBudgetExhausted`），
    /// 並依跨事故 5 分鐘提醒冷卻回傳本次是否應發送提醒。
    pub fn record_notify_only(&mut self, at: Duration) -> bool {
        self.record_backoff(at, BackoffReason::NotifyOnlyMode);
        let should_notify = self
            .notify_only_notify_after
            .is_none_or(|until| at >= until);
        if should_notify {
            self.notify_only_notify_after =
                Some(at.saturating_add(self.limits.no_candidate_backoff));
        }
        should_notify
    }

    pub(super) fn retry_budget_notice(&mut self) {
        self.budget_notified = false;
    }

    /// 動作預算用盡提醒的跨事故 5 分鐘冷卻判斷：5 分鐘內跨事故只發一次提醒。
    pub fn should_emit_budget_exhausted_notify(&mut self, at: Duration) -> bool {
        let should_notify = self
            .budget_exhausted_notify_after
            .is_none_or(|until| at >= until);
        if should_notify {
            self.budget_exhausted_notify_after =
                Some(at.saturating_add(self.limits.no_candidate_backoff));
        }
        should_notify
    }

    /// 記錄事件檔無法寫入或槽位不足：
    /// 進入 5 分鐘動作退避，並依跨事故 5 分鐘提醒冷卻回傳本次是否應發送 `StorageUnavailable` 提醒。
    pub fn record_storage_unavailable(&mut self, at: Duration) -> bool {
        self.record_backoff(at, BackoffReason::ActionFailed);
        let should_notify = self
            .storage_unavailable_notify_after
            .is_none_or(|until| at >= until);
        if should_notify {
            self.storage_unavailable_notify_after =
                Some(at.saturating_add(self.limits.no_candidate_backoff));
        }
        should_notify
    }

    /// 記錄本次動作失敗（供步驟②③使用）：
    /// 開啟事故並進入 5 分鐘掃描／告警退避，不消耗十分鐘動作預算，並重置觸發計時器。
    pub fn record_action_failure(&mut self, at: Duration) {
        self.record_backoff(at, BackoffReason::ActionFailed);
    }

    fn record_backoff(&mut self, at: Duration, reason: BackoffReason) {
        if self.has_clock_regression(at) {
            self.reconcile_clock_regression(at);
        }
        self.prune_window(at);
        self.ensure_incident_started();
        self.recovery_since = None;
        self.rescan_after = Some((at.saturating_add(self.limits.no_candidate_backoff), reason));
        self.reset_trigger_streaks();
    }

    fn ensure_incident_started(&mut self) {
        if !self.incident_active {
            self.incident_active = true;
            self.incident_id = self.incident_id.saturating_add(1);
            self.budget_notified = false;
        }
    }

    fn has_clock_regression(&self, now: Duration) -> bool {
        if self.last_sample_at.is_some_and(|prev| now < prev) {
            return true;
        }
        if self.action_timestamps.iter().any(|&ts| ts > now) {
            return true;
        }
        if self
            .cooldown_until
            .is_some_and(|until| until.saturating_sub(now) > self.limits.cooldown)
        {
            return true;
        }
        if self
            .rescan_after
            .is_some_and(|(until, _)| until.saturating_sub(now) > self.limits.no_candidate_backoff)
        {
            return true;
        }
        for notify_until in [
            self.no_candidate_notify_after,
            self.notify_only_notify_after,
            self.budget_exhausted_notify_after,
            self.storage_unavailable_notify_after,
        ] {
            if notify_until
                .is_some_and(|until| until.saturating_sub(now) > self.limits.no_candidate_backoff)
            {
                return true;
            }
        }
        false
    }

    /// 時鐘異常回退時的保守校準：
    /// 保留全部已記下的動作時間戳（往新時間基準平移，絕不丟掉預算），
    /// 並將冷卻／退避截止點校正為原本剩餘時間（不放寬縮短，亦不因回退而被異常拉長）。
    fn reconcile_clock_regression(&mut self, now: Duration) {
        let mut anchor = self.last_sample_at.unwrap_or(now);
        if let Some(&latest_action) = self.action_timestamps.back() {
            anchor = anchor.max(latest_action);
        }
        let shift = anchor.saturating_sub(now);

        for ts in &mut self.action_timestamps {
            *ts = ts.saturating_sub(shift).min(now);
        }
        if let Some(until) = self.cooldown_until {
            let rem = until.saturating_sub(anchor).min(self.limits.cooldown);
            self.cooldown_until = (!rem.is_zero()).then(|| now.saturating_add(rem));
        }
        if let Some((until, reason)) = self.rescan_after {
            let rem = until
                .saturating_sub(anchor)
                .min(self.limits.no_candidate_backoff);
            self.rescan_after = (!rem.is_zero()).then(|| (now.saturating_add(rem), reason));
        }
        let clamp_notify = |slot: &mut Option<Duration>| {
            if let Some(until) = *slot {
                let rem = until
                    .saturating_sub(anchor)
                    .min(self.limits.no_candidate_backoff);
                *slot = (!rem.is_zero()).then(|| now.saturating_add(rem));
            }
        };
        clamp_notify(&mut self.no_candidate_notify_after);
        clamp_notify(&mut self.notify_only_notify_after);
        clamp_notify(&mut self.budget_exhausted_notify_after);
        clamp_notify(&mut self.storage_unavailable_notify_after);
    }

    fn is_action_expired(&self, ts: Duration, now: Duration) -> bool {
        now >= ts && now.saturating_sub(ts) >= self.limits.window_duration
    }

    fn triggered_path(&self, now: Duration) -> Option<TriggerPath> {
        if streak_elapsed(self.critical_since, now) >= self.limits.critical_duration {
            return Some(TriggerPath::CriticalLowAvailable);
        }
        if streak_elapsed(self.pressure_since, now) >= self.thresholds.pressure_duration() {
            return Some(TriggerPath::SustainedPressure);
        }
        if streak_elapsed(self.low_since, now) >= self.thresholds.low_available_duration() {
            return Some(TriggerPath::LowAvailable);
        }
        None
    }

    fn prune_window(&mut self, now: Duration) {
        while let Some(&front) = self.action_timestamps.front() {
            if self.is_action_expired(front, now) {
                self.action_timestamps.pop_front();
            } else {
                break;
            }
        }
    }

    fn cooldown_remaining(&self, now: Duration) -> Duration {
        self.cooldown_until
            .map(|until| until.saturating_sub(now))
            .unwrap_or(Duration::ZERO)
    }

    fn backoff_remaining(&self, now: Duration) -> Duration {
        self.rescan_after
            .map(|(until, _)| until.saturating_sub(now))
            .unwrap_or(Duration::ZERO)
    }

    fn no_candidate_notify_remaining(&self, now: Duration) -> Duration {
        self.no_candidate_notify_after
            .map(|until| until.saturating_sub(now))
            .unwrap_or(Duration::ZERO)
    }

    fn reset_trigger_streaks(&mut self) {
        self.low_since = None;
        self.pressure_since = None;
        self.critical_since = None;
    }

    fn reset_streaks(&mut self) {
        self.reset_trigger_streaks();
        self.recovery_since = None;
    }

    fn reset_all_runtime_state(&mut self) {
        self.last_sample_at = None;
        self.reset_streaks();
        self.incident_active = false;
        self.incident_id = 0;
        self.budget_exhausted_until_recovery = false;
        self.budget_notified = false;
        self.cooldown_until = None;
        self.rescan_after = None;
        self.no_candidate_notify_after = None;
        self.notify_only_notify_after = None;
        self.budget_exhausted_notify_after = None;
        self.storage_unavailable_notify_after = None;
        self.action_timestamps.clear();
    }

    fn streaks(&self, now: Duration) -> StreakDurations {
        StreakDurations {
            low_available: streak_elapsed(self.low_since, now),
            sustained_pressure: streak_elapsed(self.pressure_since, now),
            critical_low_available: streak_elapsed(self.critical_since, now),
            recovery: streak_elapsed(self.recovery_since, now),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn snapshot(
        &self,
        at: Duration,
        decision: Decision,
        watermarks: Option<Watermarks>,
        pressure: Option<MemoryPressure>,
        pressure_only: bool,
        continuity_reset: bool,
        clock_regressed: bool,
    ) -> Observation {
        Observation {
            at,
            decision,
            watermarks,
            pressure,
            psi_available: pressure.is_some(),
            pressure_only,
            incident_active: self.incident_active,
            incident_id: self.incident_id,
            budget_exhausted: self.budget_exhausted_until_recovery,
            actions_in_window: self.action_timestamps.len(),
            cooldown_remaining: self.cooldown_remaining(at),
            backoff_remaining: self.backoff_remaining(at),
            no_candidate_notify_remaining: self.no_candidate_notify_remaining(at),
            streaks: self.streaks(at),
            continuity_reset,
            clock_regressed,
        }
    }
}

fn update_streak(slot: &mut Option<Duration>, active: bool, now: Duration) {
    if active {
        slot.get_or_insert(now);
    } else {
        *slot = None;
    }
}

fn streak_elapsed(since: Option<Duration>, now: Duration) -> Duration {
    since
        .map(|start| now.saturating_sub(start))
        .unwrap_or(Duration::ZERO)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 模擬 5.8 GiB 主機總記憶體（6,227,702,579 位元組，L ≈ 475 MiB、2L ≈ 950 MiB、L/2 ≈ 238 MiB）。
    const HOST_5_8_GIB: u64 = 6_227_702_579;
    const GIB: u64 = 1024 * MIB;

    fn sample(sec: u64, total: u64, available: u64, psi: Option<(f64, f64)>) -> Sample {
        sample_ms(sec * 1000, total, available, psi)
    }

    fn sample_ms(ms: u64, total: u64, available: u64, psi: Option<(f64, f64)>) -> Sample {
        Sample {
            at: Duration::from_millis(ms),
            memory: Some((total, available)),
            pressure: psi.map(|(some_avg10, full_avg10)| MemoryPressure {
                some_avg10,
                full_avg10,
            }),
        }
    }

    #[test]
    fn watermarks_and_validation_enforce_all_adjustable_and_fixed_bounds() {
        let defaults = Thresholds::default();
        assert!(defaults.validate().is_ok());
        assert!(FixedLimits::default().validate().is_ok());

        // 5.8 GiB 主機：L = 8% × 5.8 GiB ≈ 475.1 MiB；64 GiB 大主機上限鎖在 1 GiB。
        let small = defaults.watermarks(HOST_5_8_GIB, 2 * GIB);
        assert_eq!(small.low, 498_216_206);
        assert_eq!(small.high, 996_432_412);
        assert_eq!(small.critical, 249_108_103);
        let large = defaults.watermarks(64 * GIB, 10 * GIB);
        assert_eq!(large.low, GIB);
        assert_eq!(large.high, 2 * GIB);
        assert_eq!(large.critical, 512 * MIB);

        // Thresholds 全部 6 個欄位的合法上下界與越界檢查（錯誤統一回傳方案簡體文案）。
        let check_bad = |mutate: fn(&mut Thresholds), expected: ThresholdError| {
            let mut t = Thresholds::default();
            mutate(&mut t);
            assert_eq!(t.validate_detail(), Err(expected));
            assert_eq!(t.validate(), Err(INVALID_THRESHOLDS_MESSAGE));
        };
        check_bad(
            |t| t.low_available_percent = 1,
            ThresholdError::LowAvailablePercentOutOfRange,
        );
        check_bad(
            |t| t.low_available_percent = 21,
            ThresholdError::LowAvailablePercentOutOfRange,
        );
        check_bad(
            |t| t.low_available_cap_mib = 127,
            ThresholdError::LowAvailableCapOutOfRange,
        );
        check_bad(
            |t| t.low_available_cap_mib = 2049,
            ThresholdError::LowAvailableCapOutOfRange,
        );
        check_bad(
            |t| t.low_available_duration_secs = 4,
            ThresholdError::LowAvailableDurationOutOfRange,
        );
        check_bad(
            |t| t.low_available_duration_secs = 61,
            ThresholdError::LowAvailableDurationOutOfRange,
        );
        check_bad(
            |t| t.pressure_some_avg10 = 0.9,
            ThresholdError::PressureSomeOutOfRange,
        );
        check_bad(
            |t| t.pressure_some_avg10 = f64::NAN,
            ThresholdError::PressureSomeOutOfRange,
        );
        check_bad(
            |t| t.pressure_some_avg10 = 100.1,
            ThresholdError::PressureSomeOutOfRange,
        );
        check_bad(
            |t| t.pressure_full_avg10 = 0.5,
            ThresholdError::PressureFullOutOfRange,
        );
        check_bad(
            |t| {
                t.pressure_some_avg10 = 20.0;
                t.pressure_full_avg10 = 25.0;
            },
            ThresholdError::PressureFullExceedsSome,
        );
        check_bad(
            |t| t.pressure_duration_secs = 4,
            ThresholdError::PressureDurationOutOfRange,
        );
        check_bad(
            |t| t.pressure_duration_secs = 61,
            ThresholdError::PressureDurationOutOfRange,
        );

        // 邊界合法值皆通過驗證。
        let min_ok = Thresholds {
            low_available_percent: 2,
            low_available_cap_mib: 128,
            low_available_duration_secs: 5,
            pressure_some_avg10: 1.0,
            pressure_full_avg10: 1.0,
            pressure_duration_secs: 5,
        };
        let max_ok = Thresholds {
            low_available_percent: 20,
            low_available_cap_mib: 2048,
            low_available_duration_secs: 60,
            pressure_some_avg10: 100.0,
            pressure_full_avg10: 100.0,
            pressure_duration_secs: 60,
        };
        assert!(min_ok.validate().is_ok());
        assert!(max_ok.validate().is_ok());

        // FixedLimits 各欄位上下界驗證（含 cooldown 不可為 0、max_sample_gap <= 3s、max_actions <= 2）。
        let check_bad_fixed = |mutate: fn(&mut FixedLimits)| {
            let mut f = FixedLimits::default();
            mutate(&mut f);
            assert!(f.validate().is_err());
        };
        check_bad_fixed(|f| f.cooldown = Duration::ZERO);
        check_bad_fixed(|f| f.cooldown = Duration::from_secs(9));
        check_bad_fixed(|f| f.cooldown = Duration::from_secs(601));
        check_bad_fixed(|f| f.max_sample_gap = Duration::ZERO);
        check_bad_fixed(|f| f.max_sample_gap = Duration::from_secs(4));
        check_bad_fixed(|f| f.critical_duration = Duration::ZERO);
        check_bad_fixed(|f| f.critical_duration = Duration::from_secs(6));
        check_bad_fixed(|f| f.recovery_duration = Duration::from_secs(4));
        check_bad_fixed(|f| f.recovery_duration = Duration::from_secs(301));
        check_bad_fixed(|f| f.max_actions_in_window = 0);
        check_bad_fixed(|f| f.max_actions_in_window = 3);
        check_bad_fixed(|f| f.window_duration = Duration::from_secs(30));
        check_bad_fixed(|f| f.window_duration = Duration::from_secs(3601));
        check_bad_fixed(|f| {
            f.cooldown = Duration::from_secs(120);
            f.window_duration = Duration::from_secs(60);
        });
        check_bad_fixed(|f| f.no_candidate_backoff = Duration::from_secs(30));
        check_bad_fixed(|f| f.no_candidate_backoff = Duration::from_secs(3601));
    }

    #[test]
    fn first_sample_at_large_boottime_does_not_backfill_and_each_path_triggers_on_exact_boundary() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        // 從非 0 的大單調時間戳（t=1000s）開始測，確保實作不會錯誤地從 0 起算或補算先前時間。
        let t0 = 1000u64;

        // 1. 低可用量路徑：available == L 達標，於 t0+15 觸發。
        let mut low_policy = MemoryGuardPolicy::with_defaults();
        for offset in 0..15 {
            let obs = low_policy.observe(sample(t0 + offset, total, wm.low, None));
            assert_eq!(obs.decision, Decision::Observing, "offset={offset}");
            assert_eq!(obs.streaks.low_available, Duration::from_secs(offset));
        }
        assert_eq!(
            low_policy
                .observe(sample(t0 + 15, total, wm.low, None))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::LowAvailable,
                actions_in_window: 1,
            }
        );

        // available == L + 1 不滿足低可用量。
        let mut above_low = MemoryGuardPolicy::with_defaults();
        for offset in 0..20 {
            assert_eq!(
                above_low
                    .observe(sample(t0 + offset, total, wm.low + 1, None))
                    .decision,
                Decision::Idle
            );
        }

        // 2. 持續壓力路徑：some.avg10 == 25.0 或 full.avg10 == 10.0 且 available == 2L，於 t0+10 觸發。
        let mut psi_some = MemoryGuardPolicy::with_defaults();
        for offset in 0..10 {
            let obs = psi_some.observe(sample(t0 + offset, total, wm.high, Some((25.0, 0.0))));
            assert_eq!(obs.decision, Decision::Observing);
            assert_eq!(obs.streaks.sustained_pressure, Duration::from_secs(offset));
        }
        assert_eq!(
            psi_some
                .observe(sample(t0 + 10, total, wm.high, Some((25.0, 0.0))))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::SustainedPressure,
                actions_in_window: 1,
            }
        );

        let mut psi_full = MemoryGuardPolicy::with_defaults();
        for offset in 0..10 {
            assert_eq!(
                psi_full
                    .observe(sample(t0 + offset, total, wm.high, Some((10.0, 10.0))))
                    .decision,
                Decision::Observing
            );
        }
        assert_eq!(
            psi_full
                .observe(sample(t0 + 10, total, wm.high, Some((10.0, 10.0))))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::SustainedPressure,
                actions_in_window: 1,
            }
        );

        // 3. 危急低水位路徑：available == L/2，於 t0+3 觸發。
        let mut critical = MemoryGuardPolicy::with_defaults();
        for offset in 0..3 {
            let obs = critical.observe(sample(t0 + offset, total, wm.critical, None));
            assert_eq!(obs.decision, Decision::Observing);
            assert_eq!(
                obs.streaks.critical_low_available,
                Duration::from_secs(offset)
            );
        }
        assert_eq!(
            critical
                .observe(sample(t0 + 3, total, wm.critical, None))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::CriticalLowAvailable,
                actions_in_window: 1,
            }
        );
    }

    #[test]
    fn non_default_thresholds_and_update_thresholds_reset_continuity_and_apply_new_bounds() {
        // 非預設門檻：比例 20%、上限 128 MiB、低可用量持續 5 秒；在 5.8 GiB 上 L 被夾成 128 MiB。
        let custom = Thresholds {
            low_available_percent: 20,
            low_available_cap_mib: 128,
            low_available_duration_secs: 5,
            pressure_some_avg10: 40.0,
            pressure_full_avg10: 20.0,
            pressure_duration_secs: 6,
        };
        let mut policy = MemoryGuardPolicy::new(custom).unwrap();
        let total = HOST_5_8_GIB;
        assert_eq!(custom.low_watermark(total), 128 * MIB);

        // 150 MiB > 128 MiB：不滿足低可用量。
        assert_eq!(
            policy.observe(sample(500, total, 150 * MIB, None)).decision,
            Decision::Idle
        );
        // 128 MiB 連續 4 秒後更新門檻 -> 必須重建連續性（不沿用舊 4 秒累計）。
        for sec in 501..=504 {
            assert_eq!(
                policy.observe(sample(sec, total, 128 * MIB, None)).decision,
                Decision::Observing
            );
        }
        let mut updated = custom;
        // 傳入真正不同的門檻（低可用量改為 7 秒、PSI 改為 some 40 / full 20 持續 6 秒），驗證新值確實生效。
        updated.low_available_duration_secs = 7;
        policy.update_thresholds(updated).unwrap();
        let first_after_update = policy.observe(sample(505, total, 128 * MIB, None));
        assert_eq!(first_after_update.decision, Decision::Observing);
        assert_eq!(first_after_update.streaks.low_available, Duration::ZERO);
        // 舊門檻 5 秒（t=510）與 6 秒（t=511）皆不可觸發，直到新門檻 7 秒（t=512）才觸發！
        for sec in 506..512 {
            assert_eq!(
                policy.observe(sample(sec, total, 128 * MIB, None)).decision,
                Decision::Observing,
                "t={sec} 應遵守更新後的 7 秒門檻"
            );
        }
        assert_eq!(
            policy.observe(sample(512, total, 128 * MIB, None)).decision,
            Decision::WouldAct {
                path: TriggerPath::LowAvailable,
                actions_in_window: 1,
            }
        );

        // 驗證自訂 PSI 門檻（some 40% / full 20%、持續 6 秒）確實生效：35% 不累計，40% 連續 6 秒達標。
        let mut psi_policy = MemoryGuardPolicy::new(updated).unwrap();
        let high = updated.watermarks(total, total).high;
        for sec in 600..=610 {
            assert_eq!(
                psi_policy
                    .observe(sample(sec, total, high, Some((35.0, 15.0))))
                    .decision,
                Decision::Idle
            );
        }
        for sec in 620..626 {
            assert_eq!(
                psi_policy
                    .observe(sample(sec, total, high, Some((40.0, 10.0))))
                    .decision,
                Decision::Observing
            );
        }
        assert_eq!(
            psi_policy
                .observe(sample(626, total, high, Some((40.0, 10.0))))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::SustainedPressure,
                actions_in_window: 1,
            }
        );
    }

    #[test]
    fn gaps_mid_streak_no_memory_mid_streak_psi_loss_and_pressure_only_are_handled_safely() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);

        // 1. 連續期間中途出現一筆 NoMemoryData（缺少水位）：必須重建連續性，先前累計歸零。
        let mut mid_missing = MemoryGuardPolicy::with_defaults();
        for sec in 100..=102 {
            assert_eq!(
                mid_missing
                    .observe(sample(sec, total, wm.low, None))
                    .decision,
                Decision::Observing
            );
        }
        let missing_obs = mid_missing.observe(Sample {
            at: Duration::from_secs(103),
            memory: None,
            pressure: Some(MemoryPressure {
                some_avg10: 90.0,
                full_avg10: 80.0,
            }),
        });
        assert_eq!(missing_obs.decision, Decision::NoMemoryData);
        assert_eq!(missing_obs.streaks.low_available, Duration::ZERO);
        // 恢復有效水位時須從 0 重新起算。
        let resumed = mid_missing.observe(sample(104, total, wm.low, None));
        assert_eq!(resumed.decision, Decision::Observing);
        assert_eq!(resumed.streaks.low_available, Duration::ZERO);

        // 2. 壓力連續期間中途 PSI 讀不到（None）：壓力計時器清零，但低可用量與危急路徑照常運作並達標。
        let mut psi_drop = MemoryGuardPolicy::with_defaults();
        for sec in 200..=207 {
            let obs = psi_drop.observe(sample(sec, total, wm.low, Some((35.0, 15.0))));
            assert_eq!(obs.decision, Decision::Observing);
            assert_eq!(
                obs.streaks.sustained_pressure,
                Duration::from_secs(sec - 200)
            );
        }
        // t=208 PSI 突然讀不到：壓力計時清零，不應在 t=210 以壓力觸發；但低可用量自 t=200 起持續到 t=215 照常達標！
        for sec in 208..215 {
            let obs = psi_drop.observe(sample(sec, total, wm.low, None));
            assert_eq!(obs.decision, Decision::Observing, "t={sec}");
            assert_eq!(obs.streaks.sustained_pressure, Duration::ZERO);
            assert_eq!(obs.streaks.low_available, Duration::from_secs(sec - 200));
        }
        assert_eq!(
            psi_drop.observe(sample(215, total, wm.low, None)).decision,
            Decision::WouldAct {
                path: TriggerPath::LowAvailable,
                actions_in_window: 1,
            }
        );

        // 3. 樣本缺口邊界：3001ms（> 3s）重建連續性；恰好 3000ms（<= 3s）維持連續。
        let mut gap = MemoryGuardPolicy::with_defaults();
        assert_eq!(
            gap.observe(sample_ms(10_000, total, wm.critical, None))
                .decision,
            Decision::Observing
        );
        let reset = gap.observe(sample_ms(13_001, total, wm.critical, None));
        assert!(reset.continuity_reset);
        assert_eq!(reset.decision, Decision::Observing);
        assert_eq!(reset.streaks.critical_low_available, Duration::ZERO);
        let exact_3s = gap.observe(sample_ms(16_001, total, wm.critical, None));
        assert!(!exact_3s.continuity_reset);
        assert_eq!(
            exact_3s.decision,
            Decision::WouldAct {
                path: TriggerPath::CriticalLowAvailable,
                actions_in_window: 1,
            }
        );

        // 4. 可用量充足（> 2L）但 PSI 很高：只記壓力狀態，絕不觸發動作。
        let mut psi_only = MemoryGuardPolicy::with_defaults();
        for sec in 300..330 {
            let obs = psi_only.observe(sample(sec, total, wm.high + 10 * MIB, Some((85.0, 50.0))));
            assert_eq!(obs.decision, Decision::PressureOnly);
            assert!(obs.pressure_only);
        }
    }

    #[test]
    fn clock_regression_preserves_action_budget_and_cooldown_without_relaxing_or_stretching() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        let mut policy = MemoryGuardPolicy::with_defaults();

        // 在 t=1000s 執行第 1 次動作（冷卻至 1060s），t=1063s 執行第 2 次動作（10 分鐘內已達 2 次上限，冷卻至 t=1123s）。
        for sec in 997..=1000 {
            policy.observe(sample(sec, total, wm.critical, None));
        }
        assert_eq!(policy.actions_in_window(Duration::from_secs(1000)), 1);
        for sec in 1060..=1063 {
            policy.observe(sample(sec, total, wm.critical, None));
        }
        assert_eq!(policy.actions_in_window(Duration::from_secs(1063)), 2);

        // t=1073s（已過 10 秒，冷卻原本剩餘 50 秒）：接著下一筆樣本發生時鐘回退至 t=200s！
        let before_reg = policy.observe(sample(1073, total, wm.critical, None));
        assert_eq!(
            before_reg.decision,
            Decision::CoolingDown {
                remaining: Duration::from_secs(50),
            }
        );

        let regressed = policy.observe(sample(200, total, wm.critical, None));
        assert!(regressed.clock_regressed);
        assert!(regressed.continuity_reset);
        // 動作預算絕不可被清空（仍為 2 次），冷卻維持原本剩餘的 50 秒（不縮短，也不因回退拉長成 926 秒）！
        assert_eq!(regressed.actions_in_window, 2);
        assert_eq!(policy.actions_in_window(Duration::from_secs(200)), 2);
        assert_eq!(
            regressed.decision,
            Decision::CoolingDown {
                remaining: Duration::from_secs(50),
            }
        );

        // 冷卻 50 秒後於 t=250s 到期，t=250..=253 達標時因預算仍為 2 次，須回 NotifyOnly（絕不允許在十分鐘內殺 3、4 次）。
        for sec in 250..253 {
            assert_eq!(
                policy
                    .observe(sample(sec, total, wm.critical, None))
                    .decision,
                Decision::Observing
            );
        }
        let capped = policy.observe(sample(253, total, wm.critical, None));
        assert_eq!(
            capped.decision,
            Decision::NotifyOnly {
                path: TriggerPath::CriticalLowAvailable,
                reason: NotifyReason::ActionBudgetExhausted,
                first_in_incident: true,
            }
        );
        // 連續達標時後續樣本 first_in_incident 為 false，供步驟④去重。
        let capped_again = policy.observe(sample(254, total, wm.critical, None));
        assert_eq!(
            capped_again.decision,
            Decision::NotifyOnly {
                path: TriggerPath::CriticalLowAvailable,
                reason: NotifyReason::ActionBudgetExhausted,
                first_in_incident: false,
            }
        );
    }

    #[test]
    fn cooldown_exact_600s_window_boundary_recovery_and_jitter_work_correctly() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        let mut policy = MemoryGuardPolicy::with_defaults();

        // 第 1 次動作於 t=1000s（冷卻至 1060s）；第 2 次動作於 t=1063s（冷卻至 1123s）。
        for sec in 997..=1000 {
            policy.observe(sample(sec, total, wm.critical, None));
        }
        for sec in 1060..=1063 {
            policy.observe(sample(sec, total, wm.critical, None));
        }
        assert_eq!(policy.actions_in_window(Duration::from_secs(1063)), 2);

        // 抖動與 30 秒恢復：t=1124..=1144（20 秒）滿足恢復，t=1145 高 PSI 抖動歸零，t=1146..=1176（滿 30 秒）正式恢復。
        for sec in 1124..=1144 {
            assert_eq!(
                policy
                    .observe(sample(sec, total, wm.high + 50 * MIB, Some((5.0, 0.0))))
                    .decision,
                Decision::Observing
            );
        }
        let jitter = policy.observe(sample(1145, total, wm.high + 50 * MIB, Some((30.0, 0.0))));
        assert_eq!(jitter.decision, Decision::PressureOnly);
        assert_eq!(jitter.streaks.recovery, Duration::ZERO);
        for sec in 1146..=1175 {
            assert!(
                policy
                    .observe(sample(sec, total, wm.high + 50 * MIB, Some((5.0, 0.0))))
                    .incident_active
            );
        }
        let rec = policy.observe(sample(1176, total, wm.high + 50 * MIB, Some((5.0, 0.0))));
        assert_eq!(rec.decision, Decision::Recovered);
        assert!(!rec.incident_active);

        // 精確驗證 600 秒視窗邊界：第 1 次動作在 t=1000s：
        // t=1599s（相距 599s < 600s）仍有 2 次紀錄；t=1600s（恰好相距 600s）滑出視窗剩 1 次！
        assert_eq!(policy.actions_in_window(Duration::from_secs(1599)), 2);
        assert_eq!(policy.actions_in_window(Duration::from_secs(1600)), 1);
        for sec in 1597..=1600 {
            let obs = policy.observe(sample(sec, total, wm.critical, None));
            if sec == 1600 {
                assert_eq!(
                    obs.decision,
                    Decision::WouldAct {
                        path: TriggerPath::CriticalLowAvailable,
                        actions_in_window: 2,
                    }
                );
            }
        }
    }

    #[test]
    fn evaluate_no_candidate_backoff_and_state_export_restore_across_restart_and_reboot() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        let mut policy = MemoryGuardPolicy::with_defaults();

        // 1. 只 evaluate 不 commit：在 t=503 達標回 WouldAct，但動作計數仍為 0。
        for sec in 500..503 {
            assert_eq!(
                policy
                    .evaluate(sample(sec, total, wm.critical, None))
                    .decision,
                Decision::Observing
            );
        }
        let would = policy.evaluate(sample(503, total, wm.critical, None));
        assert_eq!(
            would.decision,
            Decision::WouldAct {
                path: TriggerPath::CriticalLowAvailable,
                actions_in_window: 1,
            }
        );
        assert_eq!(policy.actions_in_window(Duration::from_secs(503)), 0);
        assert_eq!(would.incident_id, 1);
        let reserved = policy.export_state("boot-aaa", Duration::from_secs(503));
        assert!(reserved.incident_active);
        let mut resumed = MemoryGuardPolicy::with_defaults();
        resumed.restore_state(&reserved, "boot-aaa", Duration::from_secs(504));
        for sec in 504..=507 {
            assert_eq!(
                resumed
                    .evaluate(sample(sec, total, wm.critical, None))
                    .incident_id,
                1
            );
        }
        resumed.commit_action(Duration::from_secs(507));
        for sec in 508..=568 {
            resumed.evaluate(sample(sec, total, wm.high + MIB, None));
        }
        for sec in 569..572 {
            resumed.evaluate(sample(sec, total, wm.critical, None));
        }
        let next = resumed.evaluate(sample(572, total, wm.critical, None));
        assert!(matches!(next.decision, Decision::WouldAct { .. }));
        assert_eq!(next.incident_id, 2);
        resumed.commit_action(Duration::from_secs(572));
        for sec in 573..=633 {
            resumed.evaluate(sample(sec, total, wm.high + MIB, None));
        }
        for sec in 634..637 {
            resumed.evaluate(sample(sec, total, wm.critical, None));
        }
        let third = resumed.evaluate(sample(637, total, wm.critical, None));
        assert!(matches!(third.decision, Decision::NotifyOnly { .. }));
        assert_eq!(third.incident_id, 3);

        // 2. 掃描後發現無候選，呼叫 record_no_candidate(503)：進入 5 分鐘（300 秒）退避，
        //    不扣動作預算、啟動事故、退避期間不再回 WouldAct（避免每秒掃描整台機器）。
        policy.record_no_candidate(Duration::from_secs(503));
        assert_eq!(policy.actions_in_window(Duration::from_secs(503)), 0);

        let backing_off = policy.evaluate(sample(504, total, wm.critical, None));
        assert_eq!(
            backing_off.decision,
            Decision::NoCandidateBackoff {
                remaining: Duration::from_secs(299),
                reason: BackoffReason::NoCandidate,
            }
        );
        assert!(backing_off.incident_active);

        // 3. 匯出狀態並模擬同一次開機內 guard 重啟（t=550s）：退避與事故狀態完整保留，且連續性歸零。
        let exported = policy.export_state("boot-aaa", Duration::from_secs(504));
        let mut restarted = MemoryGuardPolicy::with_defaults();
        assert_eq!(
            restarted.restore_state(&exported, "boot-aaa", Duration::from_secs(550)),
            RestoreOutcome::Restored
        );
        let after_restart = restarted.evaluate(sample(551, total, wm.critical, None));
        assert_eq!(
            after_restart.decision,
            Decision::NoCandidateBackoff {
                remaining: Duration::from_secs(252),
                reason: BackoffReason::NoCandidate,
            }
        );

        // 退避於 t=803s 到期後，須重新累計完整 3 秒（t=803..=806）才會再次要求掃描。
        for sec in 803..806 {
            assert_eq!(
                restarted
                    .evaluate(sample(sec, total, wm.critical, None))
                    .decision,
                Decision::Observing
            );
        }
        assert_eq!(
            restarted
                .evaluate(sample(806, total, wm.critical, None))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::CriticalLowAvailable,
                actions_in_window: 1,
            }
        );
        // 模擬送出動作後匯出，再於「換一次開機（不同 boot_id）」還原 -> 必須整個重置！
        restarted.commit_action(Duration::from_secs(806));
        let with_action = restarted.export_state("boot-aaa", Duration::from_secs(806));
        assert_eq!(with_action.action_timestamps.len(), 1);
        assert!(with_action.cooldown_until.is_some());

        let mut after_reboot = MemoryGuardPolicy::with_defaults();
        assert_eq!(
            after_reboot.restore_state(&with_action, "boot-bbb", Duration::from_secs(10)),
            RestoreOutcome::ResetNewBoot
        );
        assert_eq!(after_reboot.actions_in_window(Duration::from_secs(10)), 0);
        let fresh = after_reboot.evaluate(sample(10, total, wm.critical, None));
        assert_eq!(fresh.decision, Decision::Observing);
        assert!(!fresh.incident_active);
    }

    #[test]
    fn synthetic_5_8_gib_replay_covers_ideal_and_delayed_gap_sampling() {
        // 5.8 GiB 主機水位線：L ≈ 475.1 MiB、2L ≈ 950.3 MiB、L/2 ≈ 237.6 MiB。
        let total = HOST_5_8_GIB;
        let avail_mib: Vec<u64> = vec![
            2200, 2200, 2200, 2200, 2200, 2200, // t=0..5
            1600, 1450, 1300, 1150, 1000, // t=6..10
            900, 800, 700, 600, 500, // t=11..15 (<= 2L)
            460, 380, 300, // t=16..18 (<= L)
            220, 200, 180, 160, 150, 140, 140, 140, 140, 140, 140, 140, 140,
            140, // t=19..32 (<= L/2)
        ];

        // 情境 A（理想 1 Hz、含 PSI）：首次動手於 t=21s（SustainedPressure）。
        let mut p_psi = MemoryGuardPolicy::with_defaults();
        let mut first_psi = None;
        for (sec, &mib) in avail_mib.iter().enumerate() {
            let s = sec as u64;
            let psi = if s <= 5 {
                (0.0, 0.0)
            } else if s <= 10 {
                (8.0, 1.0)
            } else if s <= 15 {
                (32.0, 12.0)
            } else {
                (65.0, 35.0)
            };
            if let Decision::WouldAct { path, .. } = p_psi
                .observe(sample(s, total, mib * MIB, Some(psi)))
                .decision
            {
                first_psi = Some((s, path));
                break;
            }
        }
        assert_eq!(first_psi, Some((21, TriggerPath::SustainedPressure)));

        // 情境 B（理想 1 Hz、無 PSI）：首次動手於 t=22s（CriticalLowAvailable）。
        let mut p_no_psi = MemoryGuardPolicy::with_defaults();
        let mut first_no_psi = None;
        for (sec, &mib) in avail_mib.iter().enumerate() {
            let s = sec as u64;
            if let Decision::WouldAct { path, .. } =
                p_no_psi.observe(sample(s, total, mib * MIB, None)).decision
            {
                first_no_psi = Some((s, path));
                break;
            }
        }
        assert_eq!(first_no_psi, Some((22, TriggerPath::CriticalLowAvailable)));

        // 情境 C（理想 1 Hz、緩降停留 350 MiB 無 PSI）：首次動手於 t=31s（LowAvailable）。
        let mut p_slow = MemoryGuardPolicy::with_defaults();
        let mut first_slow = None;
        for (sec, &mib) in avail_mib.iter().enumerate() {
            let s = sec as u64;
            let clamped = if s >= 16 { 350 } else { mib };
            if let Decision::WouldAct { path, .. } = p_slow
                .observe(sample(s, total, clamped * MIB, None))
                .decision
            {
                first_slow = Some((s, path));
                break;
            }
        }
        assert_eq!(first_slow, Some((31, TriggerPath::LowAvailable)));

        // 情境 D（貼近高壓事故特徵：guard 排程被延遲、間隔在 1.2s / 2.9s / 3.4s / 2.2s 波動）：
        // - 100.0s 起進入 <= 2L 且高 PSI；101.2s、104.1s（間隔 2.9s <= 3s，連續）；
        // - 107.5s（間隔 3.4s > 3s，發生採樣缺口 -> 重建連續性，不得把缺口算進達標！）；
        // - 109.7s（+2.2s）跌破 L/2（危急起點 109.7s）；
        // - 112.0s（+2.3s，危急 2.3s 未滿 3s）；
        // - 113.5s（+1.5s，危急累計 3.8s >= 3s）：首次動手於 113.5s（CriticalLowAvailable）！
        let delayed_trace: &[(u64, u64, (f64, f64))] = &[
            (100_000, 800, (35.0, 12.0)), // 壓力起點 100.0s
            (101_200, 700, (40.0, 15.0)), // +1.2s，連續
            (104_100, 500, (48.0, 20.0)), // +2.9s，連續（累計 4.1s）
            (107_500, 400, (55.0, 25.0)), // +3.4s > 3s：缺口！重建連續性，壓力與低水位從 107.5s 重計
            (109_700, 220, (68.0, 35.0)), // +2.2s，跌破 L/2（危急起點 109.7s）
            (112_000, 190, (75.0, 42.0)), // +2.3s，危急 2.3s（未滿 3s）
            (113_500, 170, (80.0, 48.0)), // +1.5s，危急 3.8s >= 3s -> 觸發！
        ];
        let mut p_delayed = MemoryGuardPolicy::with_defaults();
        let mut saw_reset_at_107_5 = false;
        let mut first_delayed = None;
        for &(ms, mib, psi) in delayed_trace {
            let obs = p_delayed.observe(sample_ms(ms, total, mib * MIB, Some(psi)));
            if ms == 107_500 {
                saw_reset_at_107_5 = obs.continuity_reset;
                assert_eq!(obs.streaks.sustained_pressure, Duration::ZERO);
            }
            if let Decision::WouldAct { path, .. } = obs.decision {
                first_delayed = Some((ms, path));
                break;
            }
        }
        assert!(saw_reset_at_107_5);
        assert_eq!(
            first_delayed,
            Some((113_500, TriggerPath::CriticalLowAvailable))
        );
    }

    #[test]
    fn paths_do_not_accumulate_across_each_other_and_no_psi_recovery_uses_watermark_only() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        let mut policy = MemoryGuardPolicy::with_defaults();

        // t=100..=109：低可用量（<= L 但 > L/2）累計 9 秒。
        for sec in 100..=109 {
            let obs = policy.observe(sample(sec, total, wm.low, None));
            assert_eq!(obs.decision, Decision::Observing);
            assert_eq!(obs.streaks.critical_low_available, Duration::ZERO);
        }
        // t=110 掉到危急水位（<= L/2）：危急路徑須從 0 重計，直到 t=113 才滿 3 秒觸發。
        for sec in 110..=112 {
            let obs = policy.observe(sample(sec, total, wm.critical, None));
            assert_eq!(obs.decision, Decision::Observing, "t={sec}");
            assert_eq!(
                obs.streaks.critical_low_available,
                Duration::from_secs(sec - 110)
            );
        }
        assert_eq!(
            policy
                .observe(sample(113, total, wm.critical, None))
                .decision,
            Decision::WouldAct {
                path: TriggerPath::CriticalLowAvailable,
                actions_in_window: 1,
            }
        );

        // 無 PSI 時，冷卻期間若 available > 2L 連續 30 秒（t=114..=144），於 t=144 結束本次事故；
        // 但剩餘冷卻時間（至 t=173）仍受單調時鐘保護。
        for sec in 114..=143 {
            let obs = policy.observe(sample(sec, total, wm.high + 10 * MIB, None));
            assert!(matches!(obs.decision, Decision::CoolingDown { .. }));
            assert!(obs.incident_active);
        }
        let rec = policy.observe(sample(144, total, wm.high + 10 * MIB, None));
        assert_eq!(rec.decision, Decision::Recovered);
        assert!(!rec.incident_active);
        assert_eq!(rec.cooldown_remaining, Duration::from_secs(29));
        assert!(matches!(
            policy
                .observe(sample(145, total, wm.critical, None))
                .decision,
            Decision::CoolingDown { .. }
        ));
    }

    #[test]
    fn r1_new_incident_rescans_after_recovery_while_no_candidate_notify_stays_suppressed_for_five_minutes(
    ) {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);
        let mut policy = MemoryGuardPolicy::with_defaults();

        // 事故 1：t=100..=103 達標，無候選 -> record_no_candidate 回傳 true（發送第 1 次提醒），退避與提醒冷卻皆設至 403s。
        for sec in 100..103 {
            assert_eq!(
                policy
                    .evaluate(sample(sec, total, wm.critical, None))
                    .decision,
                Decision::Observing
            );
        }
        assert!(matches!(
            policy
                .evaluate(sample(103, total, wm.critical, None))
                .decision,
            Decision::WouldAct { .. }
        ));
        assert!(policy.record_no_candidate(Duration::from_secs(103)));

        // t=110..=140（滿 30 秒恢復）：事故 1 結束，rescan_after 清除（允許新事故掃描），
        // 但跨事故無候選提醒冷卻（至 403s）仍保留！
        for sec in 110..140 {
            policy.evaluate(sample(sec, total, wm.high + 50 * MIB, None));
        }
        let rec = policy.evaluate(sample(140, total, wm.high + 50 * MIB, None));
        assert_eq!(rec.decision, Decision::Recovered);
        assert!(!rec.incident_active);
        assert_eq!(rec.backoff_remaining, Duration::ZERO);
        assert_eq!(rec.no_candidate_notify_remaining, Duration::from_secs(263));

        // 事故 2：t=150..=153 再次達標 -> 照常回 WouldAct（允許新事故掃描候選！）；
        // 若掃描仍無候選，呼叫 record_no_candidate(153) 回傳 false（5 分鐘內不重複發提醒）！
        for sec in 150..153 {
            assert_eq!(
                policy
                    .evaluate(sample(sec, total, wm.critical, None))
                    .decision,
                Decision::Observing
            );
        }
        assert!(matches!(
            policy
                .evaluate(sample(153, total, wm.critical, None))
                .decision,
            Decision::WouldAct { .. }
        ));
        assert!(!policy.record_no_candidate(Duration::from_secs(153)));

        // 過 5 分鐘冷卻（t=403s 之後），事故 2 恢復再進入事故 3 時，record_no_candidate 再次回傳 true。
        for sec in 380..=410 {
            policy.evaluate(sample(sec, total, wm.high + 50 * MIB, None));
        }
        for sec in 420..=423 {
            policy.evaluate(sample(sec, total, wm.critical, None));
        }
        assert!(policy.record_no_candidate(Duration::from_secs(423)));
    }

    #[test]
    fn r2_r4_r8_restore_clock_regression_missing_boot_id_failure_priority_and_notify_only_mode() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);

        // 1. restore_state 遇到 now < saved_at、未來時間戳與超長冷卻截止時保守校準；
        //    讀不到 boot_id（空字串）時不清空預算，轉為保守只提醒（RestoredConservative）。
        let tampered = PersistedState {
            boot_id: "boot-1".into(),
            saved_at: Duration::from_secs(1000),
            action_timestamps: vec![Duration::from_secs(950), Duration::from_secs(1020)],
            cooldown_until: Some(Duration::from_secs(9999)),
            rescan_after: Some((Duration::from_secs(9999), BackoffReason::NoCandidate)),
            no_candidate_notify_after: Some(Duration::from_secs(9999)),
            notify_only_notify_after: Some(Duration::from_secs(9999)),
            budget_exhausted_notify_after: Some(Duration::from_secs(9999)),
            storage_unavailable_notify_after: Some(Duration::from_secs(9999)),
            incident_active: true,
            budget_exhausted_until_recovery: false,
            budget_notified: false,
            incident_id: 3,
        };
        let mut p_reg = MemoryGuardPolicy::with_defaults();
        assert_eq!(
            p_reg.restore_state(&tampered, "boot-1", Duration::from_secs(200)),
            RestoreOutcome::Restored
        );
        // 兩個動作皆保守保留，冷卻被上限夾成最多 60s（絕非 9799s），退避被上限夾成最多 300s。
        assert_eq!(p_reg.actions_in_window(Duration::from_secs(200)), 2);
        let after_reg = p_reg.evaluate(sample(201, total, wm.critical, None));
        assert_eq!(
            after_reg.decision,
            Decision::CoolingDown {
                remaining: Duration::from_secs(59),
            }
        );

        let mut p_no_boot = MemoryGuardPolicy::with_defaults();
        assert_eq!(
            p_no_boot.restore_state(&tampered, "", Duration::from_secs(1005)),
            RestoreOutcome::RestoredConservative
        );
        assert_eq!(p_no_boot.actions_in_window(Duration::from_secs(1005)), 2);
        let obs_cons = p_no_boot.evaluate(sample(1006, total, wm.high + 10 * MIB, None));
        assert!(obs_cons.budget_exhausted);

        // 2. record_action_failure 路徑，以及先 commit_action 再失敗時冷卻（60s）與退避（300s）的先後順序。
        let mut p_fail = MemoryGuardPolicy::with_defaults();
        p_fail.commit_action(Duration::from_secs(500));
        p_fail.record_action_failure(Duration::from_secs(505));
        // t=520（冷卻至 560s 仍在進行）：先回 CoolingDown；t=570（冷卻已過，退避至 805s 仍在進行）：回 NoCandidateBackoff(ActionFailed)。
        assert!(matches!(
            p_fail
                .evaluate(sample(520, total, wm.critical, None))
                .decision,
            Decision::CoolingDown { .. }
        ));
        assert_eq!(
            p_fail
                .evaluate(sample(570, total, wm.critical, None))
                .decision,
            Decision::NoCandidateBackoff {
                remaining: Duration::from_secs(235),
                reason: BackoffReason::ActionFailed,
            }
        );

        // 3. 恢復後下一次事故 incident_id 遞增、first_in_incident 重置為 true。
        let mut p_inc = MemoryGuardPolicy::with_defaults();
        p_inc.commit_action(Duration::from_secs(100));
        p_inc.commit_action(Duration::from_secs(170));
        for sec in 230..=233 {
            let obs = p_inc.evaluate(sample(sec, total, wm.critical, None));
            if sec == 233 {
                assert_eq!(
                    obs.decision,
                    Decision::NotifyOnly {
                        path: TriggerPath::CriticalLowAvailable,
                        reason: NotifyReason::ActionBudgetExhausted,
                        first_in_incident: true,
                    }
                );
                assert_eq!(obs.incident_id, 1);
            }
        }
        // 滿 30 秒恢復結束事故 1（t=240..=270），接著於 t=280..=283 進入事故 2（仍在 10 分鐘視窗內已滿 2 次）。
        for sec in 240..=270 {
            p_inc.evaluate(sample(sec, total, wm.high + 20 * MIB, None));
        }
        for sec in 280..283 {
            p_inc.evaluate(sample(sec, total, wm.critical, None));
        }
        let inc2 = p_inc.evaluate(sample(283, total, wm.critical, None));
        assert_eq!(
            inc2.decision,
            Decision::NotifyOnly {
                path: TriggerPath::CriticalLowAvailable,
                reason: NotifyReason::ActionBudgetExhausted,
                first_in_incident: true,
            }
        );
        assert_eq!(inc2.incident_id, 2);

        // 4. 「仅提醒」模式使用 evaluate + record_notify_only：不扣動作預算、不出現 ActionBudgetExhausted。
        let mut p_notify = MemoryGuardPolicy::with_defaults();
        for sec in 100..103 {
            p_notify.evaluate(sample(sec, total, wm.critical, None));
        }
        assert!(matches!(
            p_notify
                .evaluate(sample(103, total, wm.critical, None))
                .decision,
            Decision::WouldAct { .. }
        ));
        assert!(p_notify.record_notify_only(Duration::from_secs(103)));
        assert_eq!(p_notify.actions_in_window(Duration::from_secs(103)), 0);
        assert_eq!(
            p_notify
                .evaluate(sample(104, total, wm.critical, None))
                .decision,
            Decision::NoCandidateBackoff {
                remaining: Duration::from_secs(299),
                reason: BackoffReason::NotifyOnlyMode,
            }
        );
    }

    #[test]
    fn s6_and_s7_cross_incident_notify_throttle_and_conservative_unknown_state() {
        let total = HOST_5_8_GIB;
        let wm = Thresholds::default().watermarks(total, total);

        // 「仅提醒」、預算用盡、無法寫檔三類提醒皆於 5 分鐘內跨事故只發一次。
        let mut p = MemoryGuardPolicy::with_defaults();
        assert!(p.record_notify_only(Duration::from_secs(100)));
        assert!(!p.record_notify_only(Duration::from_secs(200)));
        assert!(p.record_notify_only(Duration::from_secs(400)));

        assert!(p.should_emit_budget_exhausted_notify(Duration::from_secs(100)));
        assert!(!p.should_emit_budget_exhausted_notify(Duration::from_secs(250)));
        assert!(p.should_emit_budget_exhausted_notify(Duration::from_secs(400)));

        assert!(p.record_storage_unavailable(Duration::from_secs(100)));
        assert!(!p.record_storage_unavailable(Duration::from_secs(300)));
        assert!(p.record_storage_unavailable(Duration::from_secs(400)));

        // 狀態檔損壞時保守啟動：先 60 秒冷卻，冷卻過後預算視為已用完轉只提醒直至連續恢復 30 秒。
        let mut p_bad = MemoryGuardPolicy::with_defaults();
        p_bad.enter_conservative_unknown(Duration::from_secs(500));
        assert!(matches!(
            p_bad
                .evaluate(sample(510, total, wm.critical, None))
                .decision,
            Decision::CoolingDown { .. }
        ));
        // 冷卻於 560s 結束，t=561..=564 連續危急低水位 -> 仍受預算用盡保護，只回 NotifyOnly。
        for sec in 561..564 {
            p_bad.evaluate(sample(sec, total, wm.critical, None));
        }
        assert!(matches!(
            p_bad
                .evaluate(sample(564, total, wm.critical, None))
                .decision,
            Decision::NotifyOnly {
                reason: NotifyReason::ActionBudgetExhausted,
                ..
            }
        ));
        // 連續高於 2L 滿 30 秒恢復後（t=570..=600），新事故才恢復允許動作。
        for sec in 570..=600 {
            p_bad.evaluate(sample(sec, total, wm.high + 20 * MIB, None));
        }
        for sec in 610..613 {
            p_bad.evaluate(sample(sec, total, wm.critical, None));
        }
        assert!(matches!(
            p_bad
                .evaluate(sample(613, total, wm.critical, None))
                .decision,
            Decision::WouldAct { .. }
        ));
    }
}
