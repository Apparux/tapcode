//! 成員會話的記憶體上限。
//!
//! 設定在執行內核層級、所有團隊共用（本機所有團隊的成員共用同一個成員 slice，
//! 若放在各團隊規則裡會互相覆蓋），存在全域 `settings` 表的 `member_limits.v1`，頁面在「设置 → 执行内核」。
//! `"auto"` 依本機總記憶體自動換算。
//!
//! 成員席位的會話由後端以 `systemd-run --scope` 包著保管程序啟動（`wrap_for`，保管程序協定不變），放進
//! 這個執行內核自己的成員 slice（`slice_name`，帶資料目錄的雜湊：同一台機器的兩個實例互不影響）。scope 設
//! `OOMPolicy=continue`：超量時核心只結束那位成員最大的程序，CLI 照常。`tick` 照成員 CLI 所在的
//! 群組認出有沒有受保護（接回舊保管程序的會話也認得出來），讀 `memory.events` 的 `oom_kill`，增加時通知成員、
//! 時間線與統籌。統籌與非團隊會話不包。

use crate::{
    holder::Wrap,
    http::ApiResult,
    memory_guard::api::{relayed, writable},
    queue::{QueueOrigin, TeamKind},
    storage::{Credential, Store},
    system::cgroup::{self, Manager, OomPolicy, Scope},
    teams::{
        leadership,
        notice::{queue_notice, Notice, NoticeKind},
        TeamMemberRecord, TeamRecord,
    },
    AppState,
};
use anyhow::{bail, Result};
use axum::{
    extract::{rejection::JsonRejection, Extension, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::{de, Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, RwLock},
    time::{Duration, Instant},
};

pub const SETTING_KEY: &str = "member_limits.v1";
const MIB: u64 = 1024 * 1024;
const GIB: u64 = 1024 * MIB;
const MIN_BYTES: u64 = 64 * MIB;
const MAX_BYTES: u64 = 1024 * GIB;
const FORBIDDEN: &str = "仅直接连接本机并完成授权后可更改成员内存上限";

/// 一項上限：`"auto"` 照本機算、數字是位元組、`null` 是不限。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Limit {
    Auto,
    Bytes(u64),
    Off,
}

impl Serialize for Limit {
    fn serialize<S: Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
        match self {
            Self::Auto => serializer.serialize_str("auto"),
            Self::Bytes(bytes) => serializer.serialize_u64(*bytes),
            Self::Off => serializer.serialize_none(),
        }
    }
}

impl<'de> Deserialize<'de> for Limit {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        match Value::deserialize(deserializer)? {
            Value::Null => Ok(Self::Off),
            Value::String(text) if text == "auto" => Ok(Self::Auto),
            Value::Number(number) => number
                .as_u64()
                .map(Self::Bytes)
                .ok_or_else(|| de::Error::custom("上限应为非负整数")),
            _ => Err(de::Error::custom("上限应为 \"auto\"、字节数或 null")),
        }
    }
}

impl Limit {
    fn resolve(self, auto: u64) -> Option<u64> {
        match self {
            Self::Auto => Some(auto),
            Self::Bytes(bytes) => Some(bytes),
            Self::Off => None,
        }
    }
}

/// 存著的設定。缺漏的欄位照預設補，認不得的欄位放進 `extra` 保留。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MemberLimits {
    /// 所有成員合計（成員 slice 的 `MemoryMax`）。
    pub members_memory_max: Limit,
    /// 每位成員（成員 scope 的 `MemoryMax`）。
    pub member_memory_max: Limit,
    /// 每位成員的置換上限（`MemorySwapMax`）；`null` 是不設。
    pub member_swap_max: Option<u64>,
    /// 本機可用記憶體低於這個值時不喚醒成員。
    pub wake_min_available: Limit,
    /// 最多同時醒著幾位成員；`null` 是不限。
    pub max_awake_members: Option<u32>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

/// 預設推薦值：上限與喚醒門檻依本機記憶體自動換算，並停用置換空間。
impl Default for MemberLimits {
    fn default() -> Self {
        Self {
            members_memory_max: Limit::Auto,
            member_memory_max: Limit::Auto,
            member_swap_max: Some(0),
            wake_min_available: Limit::Auto,
            max_awake_members: None,
            extra: Map::new(),
        }
    }
}

/// 照本機總記憶體算出來、實際生效的數字（位元組）；`None` 是不限。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Effective {
    pub members_memory_max: Option<u64>,
    pub member_memory_max: Option<u64>,
    pub member_swap_max: Option<u64>,
    pub wake_min_available: Option<u64>,
    pub max_awake_members: Option<u32>,
}

/// 每人：`clamp(MemTotal × 25%, 1 GiB, 4 GiB)`，但不超過成員合計（總記憶體不到約 2.2 GiB 時，1 GiB 的下限會
/// 高於合計）。
pub fn auto_member(total: u64) -> u64 {
    (total / 4).clamp(GIB, 4 * GIB).min(auto_members(total))
}

/// 成員合計：`MemTotal × 45%`（其餘留給後端、統籌與系統）。
pub fn auto_members(total: u64) -> u64 {
    total / 100 * 45
}

/// 喚醒門檻：`max(1 GiB, 每人上限 × 0.75)`，但不超過 `MemTotal × 25%`（1 GB 的機器上 1 GiB 會高於總記憶體，
/// 成員永遠喚醒不了）。
pub fn auto_wake(member: u64, total: u64) -> u64 {
    (member / 4 * 3).max(GIB).min(total / 4)
}

impl MemberLimits {
    pub fn effective(&self, total: u64) -> Effective {
        let members = self.members_memory_max.resolve(auto_members(total));
        // 每人填了位元組、合計是 auto 時，每人仍不超過合計（驗證時不知道本機的總記憶體）。
        let member = self
            .member_memory_max
            .resolve(auto_member(total))
            .map(|member| members.map_or(member, |members| member.min(members)));
        Effective {
            members_memory_max: members,
            member_memory_max: member,
            member_swap_max: self.member_swap_max,
            // 每人不限時，門檻照「每人上限 auto」的值算。
            wake_min_available: self.wake_min_available.resolve(auto_wake(
                member.unwrap_or_else(|| auto_member(total)),
                total,
            )),
            max_awake_members: self.max_awake_members,
        }
    }

    pub fn validate(&self) -> Result<()> {
        for (limit, label) in [
            (self.members_memory_max, "成员合计上限"),
            (self.member_memory_max, "每个成员的上限"),
            (self.wake_min_available, "唤醒所需的可用内存"),
        ] {
            if let Limit::Bytes(bytes) = limit {
                if !(MIN_BYTES..=MAX_BYTES).contains(&bytes) {
                    bail!("{label}应在 64 MB 至 1 TB 之间");
                }
            }
        }
        if let (Limit::Bytes(member), Limit::Bytes(members)) =
            (self.member_memory_max, self.members_memory_max)
        {
            if member > members {
                bail!("每个成员的上限不能高于成员合计上限");
            }
        }
        if self.member_swap_max.is_some_and(|bytes| bytes > MAX_BYTES) {
            bail!("交换空间上限不能超过 1 TB");
        }
        if let Some(count) = self.max_awake_members {
            if !(1..=64).contains(&count) {
                bail!("同时唤醒的成员数应为 1 至 64");
            }
        }
        Ok(())
    }
}

/// 讀設定；沒存過或格式壞掉時用預設。
pub fn load(store: &Store) -> MemberLimits {
    match store.setting(SETTING_KEY) {
        Ok(Some(raw)) => serde_json::from_str(&raw).unwrap_or_else(|error| {
            crate::log_warn!("成员内存上限设置无法解析，按默认值处理：{error}");
            MemberLimits::default()
        }),
        Ok(None) => MemberLimits::default(),
        Err(error) => {
            crate::log_warn!("无法读取成员内存上限设置：{error:#}");
            MemberLimits::default()
        }
    }
}

pub fn save(store: &Store, limits: &MemberLimits) -> Result<()> {
    store.set_setting(SETTING_KEY, Some(&serde_json::to_string(limits)?))
}

/// 頁面送來的設定：先在 JSON 層合併到已存的設定上（送來的逐鍵、遞迴覆蓋，陣列與純量整個取代，`null` 照樣
/// 覆蓋），再反序列化與驗證。舊版頁面不認得的欄位不會送來，合併後保留已存的值，不會被預設值蓋掉。
pub fn parse(value: Value, stored: &MemberLimits) -> Result<MemberLimits> {
    if !value.is_object() {
        bail!("成员内存上限的格式有误");
    }
    let mut merged = serde_json::to_value(stored)?;
    merge_json(&mut merged, value);
    let limits: MemberLimits = match serde_json::from_value(merged) {
        Ok(limits) => limits,
        Err(_) => bail!("成员内存上限的格式有误"),
    };
    limits.validate()?;
    Ok(limits)
}

fn merge_json(into: &mut Value, from: Value) {
    match (into, from) {
        (Value::Object(into), Value::Object(from)) => {
            for (key, value) in from {
                match into.get_mut(&key) {
                    Some(slot) if slot.is_object() && value.is_object() => merge_json(slot, value),
                    _ => {
                        into.insert(key, value);
                    }
                }
            }
        }
        (slot, value) => *slot = value,
    }
}

/// 成員 scope 名稱的前綴：`tapcode-m-<會話 ID 前 8 碼>-<啟動時間>.scope`（後端重啟後序號不會撞名）。
const SCOPE_PREFIX: &str = "tapcode-m";
/// 同一位成員多久讀一次群組的檔案。
const CHECK_EVERY: Duration = Duration::from_secs(5);
/// 同一位成員的超量通知至少隔這麼久；期間的次數累積到下一則。
const NOTIFY_GAP: Duration = Duration::from_secs(600);

/// 啟動時偵測的結果（`init`）。
#[derive(Clone, Debug)]
struct Support {
    manager: Option<Manager>,
    reason: Option<String>,
    slice: String,
    /// 後端自身服務單元的 `CPUWeight`（若有設定），設 slice 時一併繼承，避免成員搬出服務後權重變高。
    cpu_weight: Option<u64>,
}

static SUPPORT: RwLock<Option<Support>> = RwLock::new(None);

/// 這個執行內核的成員 slice：`tapcode-members-<資料目錄 sha256 的前 8 碼>.slice`。名稱裡的 `-` 是上下層，實際在
/// `tapcode.slice/tapcode-members.slice/` 底下；卸載引擎（`scripts/lib/uninstall.sh`）照同樣的算法找它。
pub fn slice_name(data_dir: &Path) -> String {
    let canonical = data_dir
        .canonicalize()
        .unwrap_or_else(|_| data_dir.to_path_buf());
    let digest = Sha256::digest(canonical.to_string_lossy().as_bytes());
    let hex = digest
        .iter()
        .take(4)
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    format!("tapcode-members-{hex}.slice")
}

/// 偵測本機能不能替成員加記憶體上限，記下結果；回錯誤時是給頁面與日誌看的原因。`init` 在背景執行緒呼叫。
///
/// 只有以 systemd 服務執行的執行內核才啟用（正式的 `tap-code.service`，系統或使用者管理器都算）：成員的
/// slice 與 scope 會留到後端結束之後，測試、預覽這類從終端或排隊腳本開的暫時後端若也啟用，每一個都會留下
/// 自己的 slice（實測一輪 `--test teams` 留下約 40 個）。`TAP_CODE_MEMBER_LIMITS=on` 強制啟用（手動驗收），
/// `off` 強制關閉。
pub fn prepare(data_dir: &Path) -> std::result::Result<(), String> {
    let slice = slice_name(data_dir);
    let probed = match std::env::var("TAP_CODE_MEMBER_LIMITS").ok().as_deref() {
        Some("off") => Err("已由 TAP_CODE_MEMBER_LIMITS=off 关闭".to_string()),
        Some("on") => cgroup::probe().map_err(|reason| reason.message()),
        _ if !running_as_service() => Err("执行内核未以系统服务运行".to_string()),
        _ => cgroup::probe().map_err(|reason| reason.message()),
    };
    let cpu_weight = if probed.is_ok() {
        current_service_cpu_weight()
    } else {
        None
    };
    let support = Support {
        manager: probed.as_ref().ok().copied(),
        reason: probed.as_ref().err().cloned(),
        slice,
        cpu_weight,
    };
    *SUPPORT.write().unwrap() = Some(support);
    probed.map(drop)
}

/// 讀取目前執行內核所在 `.service` 單元的 `CPUWeight`（若不在正式服務單元或單元未設定則回 `None`）。
fn current_service_cpu_weight() -> Option<u64> {
    let dir = cgroup::process_cgroup(std::process::id())?;
    let unit = dir.file_name()?.to_str()?;
    if !unit.ends_with(".service") || unit.starts_with("run-") {
        return None;
    }
    let manager = service_manager_for_cgroup(&dir);
    cgroup::unit_cpu_weight(manager, unit).ok().flatten()
}

/// 判斷目前執行內核是否為正式 systemd 服務（系統或使用者管理器）的「主程序」：
/// - 僅檢查 cgroup 名稱是否以 `.service` 結尾會誤判會話內開的測試／預覽後端、以及 `scripts/limit.sh --outside`
///   所建臨時服務（`run-u*.service`）；
/// - 必須是非臨時的 `.service` 單元且 `MainPID == 自己 PID`（查詢失敗時退回核對父程序是否直接為 PID 1 或 `systemd --user`）。
fn running_as_service() -> bool {
    let self_pid = std::process::id();
    let dir = cgroup::process_cgroup(self_pid);
    let (main_pid, transient) = dir
        .as_deref()
        .and_then(|path| {
            let unit = path.file_name()?.to_str()?;
            if !unit.ends_with(".service") || unit.starts_with("run-") {
                return None;
            }
            let manager = service_manager_for_cgroup(path);
            cgroup::service_info(manager, unit).ok()
        })
        .unwrap_or((None, None));
    is_service_main_process(
        dir.as_deref(),
        self_pid,
        parent_is_systemd(),
        main_pid,
        transient,
    )
}

/// 依自身 cgroup 路徑判斷應向系統管理器或使用者管理器查詢服務屬性。
fn service_manager_for_cgroup(dir: &Path) -> Manager {
    let is_user_slice = dir
        .components()
        .any(|c| c.as_os_str().to_string_lossy().starts_with("user@"));
    if is_user_slice {
        Manager::User
    } else {
        #[cfg(target_os = "linux")]
        {
            // SAFETY: geteuid 無參數且不會失敗。
            if unsafe { libc::geteuid() } == 0 {
                Manager::System
            } else {
                Manager::User
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            Manager::User
        }
    }
}

/// 檢查直接父程序是否為 PID 1（系統管理器）或 `systemd --user`（使用者服務管理器）。
fn parent_is_systemd() -> bool {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: getppid 無參數且不會失敗。
        let ppid = unsafe { libc::getppid() };
        if ppid <= 0 {
            return false;
        }
        let ppid = ppid as u32;
        if ppid == 1 {
            return true;
        }
        let is_systemd_name = crate::system::name(ppid).as_deref() == Some("systemd");
        let is_user_flag =
            crate::system::args(ppid).is_some_and(|args| args.iter().any(|arg| arg == "--user"));
        is_systemd_name && is_user_flag
    }
    #[cfg(not(target_os = "linux"))]
    {
        false
    }
}

/// 判斷是否為正式 systemd 服務主程序的純邏輯函式。
fn is_service_main_process(
    cgroup_dir: Option<&Path>,
    self_pid: u32,
    parent_is_systemd: bool,
    unit_main_pid: Option<u32>,
    unit_transient: Option<bool>,
) -> bool {
    let Some(unit) = cgroup_dir
        .and_then(|dir| dir.file_name())
        .and_then(|name| name.to_str())
        .filter(|name| name.ends_with(".service"))
    else {
        return false;
    };
    if unit.starts_with("run-") || unit_transient == Some(true) {
        return false;
    }
    if let Some(main_pid) = unit_main_pid {
        return main_pid != 0 && main_pid == self_pid;
    }
    parent_is_systemd
}

/// 後端啟動時呼叫一次（`main.rs`）：在背景偵測 cgroup 能力（試開 scope 約幾十毫秒，systemd 忙時最多 10 秒），
/// 可用時設好成員 slice 的上限。偵測完成之前開的成員會話不包。
pub fn init(state: &Arc<AppState>) {
    let Some(data) = state.sessions.data_dir() else {
        return;
    };
    let state = Arc::clone(state);
    std::thread::spawn(move || {
        match prepare(&data) {
            Ok(()) => crate::log_info!("成员会话将放入带内存上限的进程组（{}）", slice_name(&data)),
            Err(reason) => crate::log_info!("成员会话不设内存上限：{reason}"),
        }
        settings_changed(&state);
    });
}

fn support() -> Option<Support> {
    SUPPORT.read().unwrap().clone()
}

/// 成員 slice 對應的根層 slice 名稱（cgroup v2 的 `CPUWeight` 須設於與 `system.slice` 同層的根層才對全機 CPU 競爭生效）。
const ROOT_SLICE: &str = "tapcode.slice";

/// 取得實例成員 slice 對應的根層 slice（例如 `tapcode-members-<雜湊>.slice` → `tapcode.slice`）。
fn root_slice_for(slice: &str) -> String {
    cgroup::parent_slices(slice)
        .pop()
        .unwrap_or_else(|| ROOT_SLICE.to_string())
}

/// 若已啟用核心級上限，回傳本執行內核的 `(manager, slice_name)`；未啟用或尚未完成偵測時回 `None`。
#[cfg_attr(any(test, not(target_os = "linux")), allow(dead_code))]
pub(crate) fn active_slice() -> Option<(Manager, String)> {
    let current = support()?;
    Some((current.manager?, current.slice))
}

/// 能力清單的 `memberLimits`：`cgroup`（核心級上限）或 `none`（偵測失敗或尚未完成；定時檢查的 `poll` 之後才有）。
pub fn capability() -> &'static str {
    if support().is_some_and(|support| support.manager.is_some()) {
        "cgroup"
    } else {
        "none"
    }
}

/// 收集目前屬於本執行內核 slice 的執行中成員 scope（回傳 `(session_id, unit_name, cgroup_dir)`）。
fn running_scopes_for_slice(
    watches: &HashMap<String, Watch>,
    slice: &str,
) -> Vec<(String, String, PathBuf)> {
    let mut result = Vec::new();
    for (session_id, watch) in watches {
        let Some(dir) = watch.dir.as_ref() else {
            continue;
        };
        let same_slice = dir
            .parent()
            .and_then(|parent| parent.file_name())
            .and_then(|name| name.to_str())
            == Some(slice);
        if !same_slice {
            continue;
        }
        let Some(unit) = dir
            .file_name()
            .and_then(|name| name.to_str())
            .filter(|name| {
                name.starts_with(&format!("{SCOPE_PREFIX}-")) && name.ends_with(".scope")
            })
        else {
            continue;
        };
        result.push((session_id.clone(), unit.to_string(), dir.clone()));
    }
    result
}

/// 檢查新的成員合計上限是否低於成員 slice 目前的記憶體用量（防止 `set-property` 立即觸發 OOM 結束 CLI）。
fn check_members_limit_against_usage(
    new_max: Option<u64>,
    slice_current: Option<u64>,
) -> std::result::Result<(), String> {
    if let (Some(max), Some(current)) = (new_max, slice_current) {
        if max < current {
            return Err(format!(
                "成员合计上限（{}）低于当前成员总内存用量（{}），请先休眠部分成员或调高上限",
                gigabytes(max),
                gigabytes(current)
            ));
        }
    }
    Ok(())
}

/// 檢查新的單成員上限是否低於任一執行中成員 scope 目前的記憶體用量。
fn check_member_limit_against_usage(
    new_max: Option<u64>,
    scope_usages: &[(String, u64)],
) -> std::result::Result<(), String> {
    let Some(max) = new_max else {
        return Ok(());
    };
    if let Some((_, highest)) = scope_usages
        .iter()
        .filter(|(_, current)| *current > max)
        .max_by_key(|(_, current)| *current)
    {
        return Err(format!(
            "每个成员的上限（{}）低于当前运行中成员的内存用量（{}），请先休眠对应成员或调高上限",
            gigabytes(max),
            gigabytes(*highest)
        ));
    }
    Ok(())
}

/// 保存前比對目前執行中的成員 slice 與 scope 記憶體用量；低於目前用量時回簡體中文錯誤，避免立即觸發 OOM。
fn validate_against_live_usage(limits: &MemberLimits) -> std::result::Result<(), String> {
    let Some(Support {
        manager: Some(manager),
        slice,
        ..
    }) = support()
    else {
        return Ok(());
    };
    let Some((total, _)) = crate::system::memory() else {
        return Ok(());
    };
    let effective = limits.effective(total);
    let slice_current = cgroup::cached_unit_memory(manager, &slice, Duration::ZERO)
        .ok()
        .flatten()
        .map(|mem| mem.current);
    check_members_limit_against_usage(effective.members_memory_max, slice_current)?;

    let scopes = {
        let guard = WATCH.lock().unwrap();
        running_scopes_for_slice(&guard, &slice)
    };
    let mut usages = Vec::with_capacity(scopes.len());
    for (_, unit, dir) in scopes {
        if let Ok(mem) = cgroup::read_memory(&dir) {
            usages.push((unit, mem.current));
        }
    }
    check_member_limit_against_usage(effective.member_memory_max, &usages)?;
    Ok(())
}

/// 設定改了之後（與啟動偵測完成時）照設定重設成員 slice 的合計上限、將後端服務單元的 `CPUWeight` 套用至根層
/// `tapcode.slice`（讀不到時不設，避免覆寫使用者手動設定），並同步將新的每人上限與置換上限套用至執行中的成員 scope
/// （執行期設定，重開機後由下一次啟動重設）。
pub fn settings_changed(state: &AppState) {
    let Some(Support {
        manager: Some(manager),
        slice,
        cpu_weight,
        ..
    }) = support()
    else {
        return;
    };
    let Some((total, _)) = crate::system::memory() else {
        return;
    };
    let effective = load(&state.store).effective(total);
    if let Err(error) = cgroup::set_slice_memory(
        manager,
        &slice,
        effective.members_memory_max,
        effective.member_swap_max,
    ) {
        crate::log_warn!("未能设置成员合计内存上限：{error}");
    }
    if let Some(weight) = cpu_weight {
        let root_slice = root_slice_for(&slice);
        if let Err(error) = cgroup::set_slice_cpu_weight(manager, &root_slice, weight) {
            crate::log_warn!("未能设置成员根组 CPU 权重（{root_slice}）：{error}");
        }
    }
    let scopes = {
        let guard = WATCH.lock().unwrap();
        running_scopes_for_slice(&guard, &slice)
    };
    for (session_id, unit, _) in scopes {
        match cgroup::set_scope_memory(
            manager,
            &unit,
            effective.member_memory_max,
            effective.member_swap_max,
        ) {
            Ok(()) => {
                if let Some(watch) = WATCH.lock().unwrap().get_mut(&session_id) {
                    watch.max = effective.member_memory_max;
                }
            }
            Err(error) => {
                crate::log_warn!("未能更新运行中成员 {unit} 的内存上限：{error}");
            }
        }
    }
}

/// 成員席位的會話要怎麼包保管程序；不是成員席位（統籌、非團隊會話）、本機不支援、偵測尚未完成、上限都關掉
/// 時回 `None`，照舊不包。`env` 是要交給 CLI 的環境變數（團隊會話帶 `TAP_CODE_TEAM_ROLE`）。
pub fn wrap_for(store: &Store, session_id: &str, env: &[(String, String)]) -> Option<Wrap> {
    let role = env
        .iter()
        .rev()
        .find(|(name, _)| name == "TAP_CODE_TEAM_ROLE")
        .map(|(_, role)| role.as_str())?;
    if leadership::is_leadership_seat(role) {
        return None;
    }
    let support = support()?;
    let manager = support.manager?;
    let (total, _) = crate::system::memory()?;
    let effective = load(store).effective(total);
    member_wrap(manager, &support.slice, session_id, &effective)
}

fn member_wrap(
    manager: Manager,
    slice: &str,
    session_id: &str,
    effective: &Effective,
) -> Option<Wrap> {
    if effective.member_memory_max.is_none() && effective.members_memory_max.is_none() {
        return None;
    }
    let short = session_id
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .take(8)
        .collect::<String>();
    let stamp = format!("{:x}", crate::storage::now());
    let unit = cgroup::unit_name(&[SCOPE_PREFIX, &short, &stamp], ".scope");
    let scope = Scope {
        unit: &unit,
        slice: Some(slice),
        memory_max: effective.member_memory_max,
        swap_max: effective.member_swap_max,
        oom: OomPolicy::Continue,
    };
    let args = cgroup::scope_args(manager, &scope).ok()?;
    Some(Wrap {
        program: cgroup::SYSTEMD_RUN.into(),
        args,
        env: cgroup::manager_env(manager),
    })
}

/// 包著啟動失敗、改成不包時記一筆（`sessions.rs`）。
pub fn wrap_failed(session_id: &str, error: &anyhow::Error) {
    crate::log_warn!("成员会话 {session_id} 未能放入内存上限，已按无上限启动：{error:#}");
}

/// 成員群組目錄是不是成員的 scope（不是就是部署前的舊保管程序、或包著啟動失敗）。
fn member_scope(dir: &Path) -> bool {
    dir.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| {
            name.starts_with(&format!("{SCOPE_PREFIX}-")) && name.ends_with(".scope")
        })
}

/// 單次超量通知的歸因明細：
/// - `scope_kills`：自身 scope 的 `oom` 與 `oom_kill` 同步增加（超過單成員上限）；
/// - `slice_kills`：僅 `oom_kill` 增加、自身 scope `oom` 未增加（觸發所有成員合計上限）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct OomReport {
    scope_kills: u64,
    slice_kills: u64,
}

impl OomReport {
    fn total(self) -> u64 {
        self.scope_kills.saturating_add(self.slice_kills)
    }
}

/// 受保護成員的 CLI 本身因記憶體上限被核心結束時的原因分類。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EndedOomCause {
    MemberLimit,
    SliceLimit,
}

/// 一位成員上一次讀到的狀態。
#[derive(Clone, Debug, PartialEq)]
struct Watch {
    /// 成員 scope 的群組目錄；`None` 是不在 scope 裡。
    dir: Option<PathBuf>,
    oom: u64,
    oom_kill: u64,
    max: Option<u64>,
    current: Option<u64>,
    checked: Instant,
    notified: Option<Instant>,
    /// 還沒通知的單成員上限被結束程序數（通知間隔內累積）。
    pending_scope: u64,
    /// 還沒通知的合計上限被結束程序數（通知間隔內累積）。
    pending_slice: u64,
}

/// 成員 slice 上一次觀測到的數值快照。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SliceSnapshot {
    /// `memory.events.local` 的 `oom` 計數（僅算 slice 自身觸發合計上限的次數，不含子 scope 單成員超限）。
    local_oom: u64,
    /// `memory.events` 的階層累計 `oom_kill`（子 scope 已被 `--collect` 回收時仍保留於此）。
    oom_kill: u64,
    max: Option<u64>,
}

/// 成員 slice 的輪詢狀態：即使 slice 尚未建立也記下 `checked`，避免每輪重複呼叫 `systemctl show`。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SliceWatch {
    snapshot: Option<SliceSnapshot>,
    checked: Instant,
}

static WATCH: LazyLock<Mutex<HashMap<String, Watch>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static SLICE_WATCH: LazyLock<Mutex<HashMap<String, SliceWatch>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// 照上一次的狀態與這一次讀到的，算出新的狀態、本輪新增的 `oom_kill` 總數與這次要通知的歸因明細。
/// 第一次看到、或換了一個 scope（會話重啟）時只記下基準，不把之前的次數算進來。
fn observe(
    previous: Option<&Watch>,
    dir: Option<PathBuf>,
    memory: Option<cgroup::Memory>,
    now: Instant,
) -> (Watch, u64, Option<OomReport>) {
    let oom = memory.map_or(0, |memory| memory.events.oom);
    let oom_kill = memory.map_or(0, |memory| memory.events.oom_kill);
    let same = previous.is_some_and(|previous| previous.dir.is_some() && previous.dir == dir);
    let (added_kills, added_oom) = match previous {
        Some(previous) if same => (
            oom_kill.saturating_sub(previous.oom_kill),
            oom.saturating_sub(previous.oom),
        ),
        _ => (0, 0),
    };
    let from_scope = added_oom.min(added_kills);
    let from_slice = added_kills.saturating_sub(from_scope);
    let mut pending_scope = previous
        .filter(|_| same)
        .map_or(0, |previous| previous.pending_scope)
        + from_scope;
    let mut pending_slice = previous
        .filter(|_| same)
        .map_or(0, |previous| previous.pending_slice)
        + from_slice;
    let mut notified = previous.and_then(|previous| previous.notified);
    let mut notify = None;
    if (pending_scope > 0 || pending_slice > 0)
        && notified.is_none_or(|at| now.duration_since(at) >= NOTIFY_GAP)
    {
        notify = Some(OomReport {
            scope_kills: pending_scope,
            slice_kills: pending_slice,
        });
        pending_scope = 0;
        pending_slice = 0;
        notified = Some(now);
    }
    (
        Watch {
            dir,
            oom,
            oom_kill,
            max: memory.and_then(|memory| memory.max),
            current: memory.map(|memory| memory.current),
            checked: now,
            notified,
            pending_scope,
            pending_slice,
        },
        added_kills,
        notify,
    )
}

/// 決定本輪是否需要向 systemd 查詢成員 slice 的群組讀數：
/// - 沒有存活的受保護成員、也沒有剛結束的受保護成員時，不呼叫 `systemctl show`；
/// - 有受保護成員剛結束或存活成員剛出現 OOM 時立即讀取；
/// - 有成員新進入受保護 scope 且尚未建立 slice 快照時立即建立基準；
/// - 其餘情況（含 slice 尚不存在而記下的空快照）以 `CHECK_EVERY` 節流。
fn should_poll_slice(
    prev: Option<SliceWatch>,
    has_protected: bool,
    entered_protected: bool,
    ended_protected: bool,
    alive_added_kills: u64,
    now: Instant,
) -> bool {
    if !has_protected && !ended_protected {
        return false;
    }
    if ended_protected || alive_added_kills > 0 {
        return true;
    }
    if entered_protected && prev.and_then(|p| p.snapshot).is_none() {
        return true;
    }
    prev.is_none_or(|p| now.duration_since(p.checked) >= CHECK_EVERY)
}

/// 依上一次與這一次的 slice 讀數算出 `(未歸因給存活成員的 oom_kill 數, slice 自身是否觸發合計上限)`。
/// 合計上限只看 `memory.events.local` 的 `oom`（`memory.events` 含整棵子樹累計，單成員超限時也會增加）。
fn slice_oom_delta(
    prev: Option<SliceSnapshot>,
    current: &cgroup::Memory,
    alive_added_kills: u64,
) -> (u64, bool) {
    let Some(prev) = prev else {
        return (0, false);
    };
    let unattributed_kills = current
        .events
        .oom_kill
        .saturating_sub(prev.oom_kill)
        .saturating_sub(alive_added_kills);
    let current_local_oom = current.local_events.map_or(0, |events| events.oom);
    let slice_oom_increased = current_local_oom > prev.local_oom;
    (unattributed_kills, slice_oom_increased)
}

/// 判斷剛結束的受保護成員 CLI 是否因記憶體上限被核心結束：
/// 1. 排除主動休眠、原本不在成員 scope 內、或正常退出碼 `Some(0)`；
/// 2. 優先讀原 scope 目錄的 `memory.events`（若尚未被 `--collect` 回收）；
/// 3. scope 已被回收時，改以成員 slice 尚未歸因給存活成員的 `oom_kill` 增量判斷（Linux cgroup v2 父群組會保留子樹累計計數），並以 slice 的 `memory.events.local` 判斷是否為合計上限。
/// 回傳 `Some((cause, consumed_slice_kill))`。
fn classify_ended_member_oom(
    previous: &Watch,
    sleeping: bool,
    exit_code: Option<u32>,
    final_scope_memory: Option<cgroup::Memory>,
    slice_unattributed_kills: u64,
    slice_oom_increased: bool,
) -> Option<(EndedOomCause, bool)> {
    if sleeping || previous.dir.is_none() || exit_code == Some(0) {
        return None;
    }
    if let Some(mem) = final_scope_memory {
        if mem.events.oom_kill > previous.oom_kill {
            let cause = if mem.events.oom > previous.oom {
                EndedOomCause::MemberLimit
            } else {
                EndedOomCause::SliceLimit
            };
            return Some((cause, false));
        }
    }
    if slice_unattributed_kills > 0 {
        let cause = if slice_oom_increased {
            EndedOomCause::SliceLimit
        } else {
            EndedOomCause::MemberLimit
        };
        return Some((cause, true));
    }
    None
}

/// 會話快照的 `memberLimit`（團隊頁照它標「未受内存上限保护」）；不是成員席位、還沒檢查過時回 `None`。
/// `state`：`protected`（在成員 scope 裡）、`unprotected`（本機支援但不在 scope 裡：部署前開的、或包著啟動
/// 失敗）、`unsupported`（本機不支援）。
pub fn status(session_id: &str) -> Option<Value> {
    let watch = WATCH.lock().unwrap().get(session_id).cloned()?;
    Some(status_json(&watch, capability() == "cgroup"))
}

fn status_json(watch: &Watch, supported: bool) -> Value {
    let state = if watch.dir.is_some() {
        "protected"
    } else if supported {
        "unprotected"
    } else {
        "unsupported"
    };
    json!({
        "state": state,
        "memoryMax": watch.max,
        "memoryCurrent": watch.current,
        "oomKills": watch.oom_kill,
    })
}

fn gigabytes(bytes: u64) -> String {
    format!("{:.2} GB", bytes as f64 / GIB as f64)
}

/// 每次團隊輪詢呼叫：每位成員每 5 秒讀一次它的群組（`/proc/<pid>/cgroup` 與 scope 的兩個小檔）。受保護與否
/// 有變動、送了通知時回 `true`（頁面更新）。
pub fn tick(state: &AppState, team: &TeamRecord, _at: u64) -> Result<bool> {
    let members = super::load_members(&state.store, &team.id)?;
    let now = Instant::now();
    let mut changed = false;

    let slice_info = support().and_then(|s| s.manager.map(|m| (m, s.slice)));
    let slice_max_fallback = crate::system::memory()
        .and_then(|(total, _)| load(&state.store).effective(total).members_memory_max);

    let mut alive_added_kills = 0u64;
    let mut has_protected = false;
    let mut entered_protected = false;
    let mut ended_protected: Vec<(&TeamMemberRecord, Watch)> = Vec::new();

    for member in members
        .iter()
        .filter(|member| !leadership::is_leadership_seat(&member.role))
    {
        let pid = super::running_runtime(&state.sessions, &member.session_id)
            .and_then(|runtime| runtime.pid);
        let Some(pid) = pid else {
            if let Some(prev) = WATCH.lock().unwrap().remove(&member.session_id) {
                changed = true;
                if prev.dir.is_some() {
                    ended_protected.push((member, prev));
                }
            }
            continue;
        };
        let previous = WATCH.lock().unwrap().get(&member.session_id).cloned();
        if previous
            .as_ref()
            .is_some_and(|previous| now.duration_since(previous.checked) < CHECK_EVERY)
        {
            has_protected |= previous.as_ref().is_some_and(|prev| prev.dir.is_some());
            continue;
        }
        let dir = cgroup::process_cgroup(pid).filter(|dir| member_scope(dir));
        let memory = dir.as_deref().and_then(|dir| cgroup::read_memory(dir).ok());
        let (watch, added_kills, notify) = observe(previous.as_ref(), dir, memory, now);
        alive_added_kills = alive_added_kills.saturating_add(added_kills);
        has_protected |= watch.dir.is_some();
        entered_protected |=
            watch.dir.is_some() && previous.as_ref().is_none_or(|prev| prev.dir.is_none());
        changed |= previous.is_none_or(|previous| previous.dir.is_some() != watch.dir.is_some());
        if let Some(report) = notify {
            notify_member(state, team, member, report, watch.max, slice_max_fallback);
            changed = true;
        }
        WATCH
            .lock()
            .unwrap()
            .insert(member.session_id.clone(), watch);
    }

    // 追蹤成員 slice 的事件數：沒有受保護成員時不呼叫 systemctl；建立前與平常以 CHECK_EVERY 節流，
    // 有成員剛結束時立即重讀，並用 memory.events.local 區分單成員上限與合計上限。
    let (mut unattributed_kills, slice_oom_increased, effective_slice_max) =
        if let Some((manager, slice_name)) = slice_info {
            let prev_slice = SLICE_WATCH.lock().unwrap().get(&slice_name).copied();
            if should_poll_slice(
                prev_slice,
                has_protected,
                entered_protected,
                !ended_protected.is_empty(),
                alive_added_kills,
                now,
            ) {
                let refresh = if ended_protected.is_empty() {
                    CHECK_EVERY
                } else {
                    Duration::ZERO
                };
                match cgroup::cached_unit_memory(manager, &slice_name, refresh) {
                    Ok(Some(mem)) => {
                        let (kills, local_oom_up) = slice_oom_delta(
                            prev_slice.and_then(|prev| prev.snapshot),
                            &mem,
                            alive_added_kills,
                        );
                        let effective = mem.max.or(slice_max_fallback);
                        SLICE_WATCH.lock().unwrap().insert(
                            slice_name,
                            SliceWatch {
                                snapshot: Some(SliceSnapshot {
                                    local_oom: mem.local_events.map_or(0, |events| events.oom),
                                    oom_kill: mem.events.oom_kill,
                                    max: mem.max,
                                }),
                                checked: now,
                            },
                        );
                        (kills, local_oom_up, effective)
                    }
                    Ok(None) => {
                        SLICE_WATCH.lock().unwrap().insert(
                            slice_name,
                            SliceWatch {
                                snapshot: None,
                                checked: now,
                            },
                        );
                        (0, false, slice_max_fallback)
                    }
                    Err(_) => {
                        SLICE_WATCH.lock().unwrap().insert(
                            slice_name,
                            SliceWatch {
                                snapshot: prev_slice.and_then(|prev| prev.snapshot),
                                checked: now,
                            },
                        );
                        (0, false, slice_max_fallback)
                    }
                }
            } else {
                (
                    0,
                    false,
                    prev_slice
                        .and_then(|prev| prev.snapshot)
                        .and_then(|snapshot| snapshot.max)
                        .or(slice_max_fallback),
                )
            }
        } else {
            (0, false, slice_max_fallback)
        };

    for (member, prev_watch) in ended_protected {
        let exit_code = state
            .store
            .session(&member.session_id)
            .ok()
            .and_then(|info| info.exit_code);
        let final_scope_mem = prev_watch
            .dir
            .as_deref()
            .and_then(|dir| cgroup::read_memory(dir).ok());
        if let Some((cause, consumed_slice)) = classify_ended_member_oom(
            &prev_watch,
            member.sleeping_at.is_some(),
            exit_code,
            final_scope_mem,
            unattributed_kills,
            slice_oom_increased,
        ) {
            if consumed_slice {
                unattributed_kills = unattributed_kills.saturating_sub(1);
            }
            notify_cli_ended(
                state,
                team,
                member,
                cause,
                prev_watch.max,
                effective_slice_max,
            );
            changed = true;
        }
    }

    Ok(changed)
}

/// 依歸因明細組裝子程序超量被結束的三段簡體中文訊息：`(給成員, 時間線, 給統籌)`。
fn format_oom_messages(
    member_name: &str,
    report: OomReport,
    member_max: Option<u64>,
    members_max: Option<u64>,
) -> (String, String, String) {
    let kills = report.total();
    let member_limit = member_max.map_or_else(|| "上限".to_string(), gigabytes);
    let slice_limit = members_max.map_or_else(|| "上限".to_string(), gigabytes);
    if report.slice_kills == 0 {
        let to_member = format!(
            "{}本会话有 {kills} 个进程超过内存上限（{member_limit}），已被系统结束。编译、测试与预览请放到编译机执行。",
            super::headers::RESOURCE
        );
        let line = format!(
            "成员「{member_name}」有 {kills} 个进程超过内存上限（{member_limit}），已被系统结束"
        );
        let leader = format!("{line}。");
        (to_member, line, leader)
    } else if report.scope_kills == 0 {
        let to_member = format!(
            "{}所有成员合计内存已达上限（{slice_limit}），本会话有 {kills} 个进程被系统结束。编译、测试与预览请放到编译机执行。",
            super::headers::RESOURCE
        );
        let line = format!(
            "所有成员合计内存已达上限（{slice_limit}），成员「{member_name}」有 {kills} 个进程被系统结束"
        );
        let leader = format!("{line}（被结束的不一定是造成超量的成员）。");
        (to_member, line, leader)
    } else {
        let to_member = format!(
            "{}本会话有 {kills} 个进程因内存上限被系统结束（其中 {} 个超过单成员上限 {member_limit}，{} 个因成员合计达到上限 {slice_limit}）。编译、测试与预览请放到编译机执行。",
            super::headers::RESOURCE,
            report.scope_kills,
            report.slice_kills
        );
        let line = format!(
            "成员「{member_name}」有 {kills} 个进程因内存上限被系统结束（单成员上限 {} 个，成员合计上限 {} 个）",
            report.scope_kills, report.slice_kills
        );
        let leader = format!("{line}（合计上限触发时被结束的不一定是造成超量的成员）。");
        (to_member, line, leader)
    }
}

/// 依原因組裝成員 CLI 本身因記憶體上限被結束時的簡體中文訊息：`(時間線, 給統籌)`。
fn format_cli_ended_messages(
    member_name: &str,
    cause: EndedOomCause,
    member_max: Option<u64>,
    members_max: Option<u64>,
) -> (String, String) {
    match cause {
        EndedOomCause::MemberLimit => {
            let member_limit = member_max.map_or_else(|| "上限".to_string(), gigabytes);
            let line =
                format!("成员「{member_name}」的会话因超过内存上限（{member_limit}）被系统结束");
            let leader = format!("{line}，可重新唤醒或转派任务。");
            (line, leader)
        }
        EndedOomCause::SliceLimit => {
            let slice_limit = members_max.map_or_else(|| "上限".to_string(), gigabytes);
            let line = format!(
                "所有成员合计内存已达上限（{slice_limit}），成员「{member_name}」的会话被系统结束"
            );
            let leader = format!("{line}（被结束的不一定是造成超量的成员）。");
            (line, leader)
        }
    }
}

/// 超量通知：送一則訊息進成員的 CLI、時間線記一筆、通知統籌。
fn notify_member(
    state: &AppState,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    report: OomReport,
    member_max: Option<u64>,
    members_max: Option<u64>,
) {
    let (to_member, line, leader) =
        format_oom_messages(&member.display_name, report, member_max, members_max);
    let origins = [crate::message_origin::QueuedOrigin::tapcode(
        crate::message_origin::TapCodeKind::Resource,
    )];
    if let Err(error) = super::deliver_parts_guarded_with_origins(
        &state.sessions,
        &member.session_id,
        &[to_member],
        QueueOrigin::Team {
            kind: TeamKind::Notice,
        },
        None,
        Some(&origins),
        None,
        None,
    ) {
        crate::log_warn!("未能通知成员内存超限：{error:#}");
    }
    if let Err(error) = super::append_event(
        &state.store,
        &team.id,
        "system",
        Some(&member.session_id),
        None,
        json!({ "text": line }),
    ) {
        crate::log_warn!("未能记录成员内存超限：{error:#}");
    }
    queue_notice(
        &state.store,
        team,
        member,
        Notice::vacation(member, NoticeKind::MemoryLimit, leader),
    );
}

/// 成員 CLI 本身因記憶體上限被系統結束時的通知：時間線記一筆、通知統籌（會話已結束不再送佇列訊息）。
fn notify_cli_ended(
    state: &AppState,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    cause: EndedOomCause,
    member_max: Option<u64>,
    members_max: Option<u64>,
) {
    let (line, leader) =
        format_cli_ended_messages(&member.display_name, cause, member_max, members_max);
    if let Err(error) = super::append_event(
        &state.store,
        &team.id,
        "system",
        Some(&member.session_id),
        None,
        json!({ "text": line }),
    ) {
        crate::log_warn!("未能记录成员会话因内存上限结束：{error:#}");
    }
    queue_notice(
        &state.store,
        team,
        member,
        Notice::vacation(member, NoticeKind::MemoryLimit, leader),
    );
}

fn view(limits: &MemberLimits, writable: bool) -> Value {
    let current = support();
    view_with_support(limits, writable, current.as_ref())
}

fn view_with_support(limits: &MemberLimits, writable: bool, support: Option<&Support>) -> Value {
    let total = crate::system::memory().map(|(total, _)| total);
    let cap = if support.is_some_and(|s| s.manager.is_some()) {
        "cgroup"
    } else {
        "none"
    };
    let mut map = Map::new();
    map.insert(
        "settings".to_string(),
        serde_json::to_value(limits).unwrap_or(Value::Null),
    );
    map.insert(
        "effective".to_string(),
        serde_json::to_value(total.map(|total| limits.effective(total))).unwrap_or(Value::Null),
    );
    map.insert("memTotal".to_string(), json!(total));
    map.insert("capability".to_string(), json!(cap));
    // 喚醒前檢查不依賴 cgroup 能力，目前一律啟用。
    map.insert("wakeCheck".to_string(), json!(true));
    if cap == "none" {
        if let Some(reason) = support
            .and_then(|s| s.reason.as_deref())
            .filter(|reason| !reason.is_empty())
        {
            map.insert("reason".to_string(), json!(reason));
        }
    }
    map.insert("writable".to_string(), json!(writable));
    Value::Object(map)
}

fn error(status: StatusCode, code: &str, message: &str) -> Response {
    (status, Json(json!({"code": code, "error": message}))).into_response()
}

/// `GET /api/v1/system/member-limits`
pub(crate) async fn get(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
) -> ApiResult<Json<Value>> {
    let can_write = writable(&state, &credential, relayed(&headers));
    let limits = load(&state.store);
    Ok(Json(view(&limits, can_write)))
}

/// `PUT /api/v1/system/member-limits`：送來的欄位遞迴合併至已存設定（省略欄位保留原值）。
/// 只收直接連到本機、已登入的請求（同記憶體保護設定）；保存前比對目前成員 slice 與執行中 scope 的記憶體用量。
pub(crate) async fn put(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    body: std::result::Result<Json<Value>, JsonRejection>,
) -> Response {
    if !writable(&state, &credential, relayed(&headers)) {
        return error(
            StatusCode::FORBIDDEN,
            "direct_connection_required",
            FORBIDDEN,
        );
    }
    let Ok(Json(input)) = body else {
        return error(
            StatusCode::BAD_REQUEST,
            "invalid_member_limits",
            "成员内存上限的格式有误",
        );
    };
    let stored = load(&state.store);
    let limits = match parse(input, &stored) {
        Ok(limits) => limits,
        Err(message) => {
            return error(
                StatusCode::BAD_REQUEST,
                "invalid_member_limits",
                &message.to_string(),
            )
        }
    };
    let state_bg = Arc::clone(&state);
    let limits_bg = limits.clone();
    let applied = tokio::task::spawn_blocking(move || {
        if let Err(message) = validate_against_live_usage(&limits_bg) {
            return Err((
                StatusCode::BAD_REQUEST,
                "limit_below_current_usage",
                message,
            ));
        }
        if let Err(failure) = save(&state_bg.store, &limits_bg) {
            crate::log_warn!("无法保存成员内存上限设置：{failure:#}");
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "storage_error",
                "保存失败".to_string(),
            ));
        }
        settings_changed(&state_bg);
        Ok(view(&limits_bg, true))
    })
    .await;
    match applied {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err((status, code, message))) => error(status, code, &message),
        Err(failure) => {
            crate::log_warn!("保存成员内存上限的任务异常结束：{failure}");
            error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "storage_error",
                "保存失败",
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1024 * 1024 * 1024;

    #[test]
    fn auto_follows_section_4_3() {
        // 本機：MemTotal 6062088 kB。
        let total = 6_062_088 * 1024;
        let effective = MemberLimits::default().effective(total);
        // 每人 1.45 GiB、合計 2.6 GiB、門檻 1.09 GiB、不准用置換空間。
        assert_eq!(effective.member_memory_max, Some(total / 4));
        assert_eq!(effective.members_memory_max, Some(total / 100 * 45));
        assert_eq!(effective.wake_min_available, Some(total / 4 / 4 * 3));
        assert_eq!(effective.member_swap_max, Some(0));
        assert_eq!(effective.max_awake_members, None);
        // 每人至少 1 GiB、至多 4 GiB，但不超過合計；門檻至少 1 GiB，但不超過總記憶體的 25%。
        assert_eq!(auto_member(4 * GB), GB);
        assert_eq!(auto_member(64 * GB), 4 * GB);
        assert_eq!(auto_member(2 * GB), 2 * GB / 100 * 45);
        assert_eq!(auto_wake(GB, 8 * GB), GB);
        assert_eq!(auto_wake(GB, GB), GB / 4);
        // 1 GB 的機器：每人不高於合計、喚醒門檻低於總記憶體。
        let small = MemberLimits::default().effective(GB);
        assert!(small.member_memory_max.unwrap() <= small.members_memory_max.unwrap());
        assert!(small.wake_min_available.unwrap() < GB);
        // 每人填位元組、合計 auto 時，每人仍不超過合計。
        let fixed = MemberLimits {
            member_memory_max: Limit::Bytes(4 * GB),
            ..MemberLimits::default()
        };
        assert_eq!(
            fixed.effective(4 * GB).member_memory_max,
            Some(4 * GB / 100 * 45)
        );
        // 每人不限時，門檻照「每人 auto」算。
        let off = MemberLimits {
            member_memory_max: Limit::Off,
            ..MemberLimits::default()
        };
        assert_eq!(off.effective(16 * GB).member_memory_max, None);
        assert_eq!(off.effective(16 * GB).wake_min_available, Some(3 * GB));
    }

    #[test]
    fn json_shape_defaults_and_unknown_fields() {
        let value = serde_json::to_value(MemberLimits::default()).unwrap();
        assert_eq!(
            value,
            json!({
                "membersMemoryMax": "auto",
                "memberMemoryMax": "auto",
                "memberSwapMax": 0,
                "wakeMinAvailable": "auto",
                "maxAwakeMembers": null
            })
        );
        // 缺漏照預設補；null 是不限；數字是位元組。
        let parsed: MemberLimits = serde_json::from_value(
            json!({"memberMemoryMax": 2147483648u64, "membersMemoryMax": null}),
        )
        .unwrap();
        assert_eq!(parsed.member_memory_max, Limit::Bytes(2 * GB));
        assert_eq!(parsed.members_memory_max, Limit::Off);
        assert_eq!(parsed.wake_min_available, Limit::Auto);
        assert_eq!(parsed.member_swap_max, Some(0));
        // 認不得的欄位：存回去時保留。
        let stored: MemberLimits = serde_json::from_value(json!({"future": 1})).unwrap();
        let merged = parse(json!({"maxAwakeMembers": 3}), &stored).unwrap();
        assert_eq!(serde_json::to_value(&merged).unwrap()["future"], 1);
        assert_eq!(merged.max_awake_members, Some(3));
    }

    #[test]
    fn an_old_page_omitting_a_known_field_keeps_the_stored_value() {
        let stored = MemberLimits {
            max_awake_members: Some(2),
            member_memory_max: Limit::Bytes(2 * GB),
            ..MemberLimits::default()
        };
        // 舊頁面不認得 maxAwakeMembers：只送它認得的欄位，存完仍保留原值。
        let saved = parse(json!({"memberMemoryMax": 3 * GB}), &stored).unwrap();
        assert_eq!(saved.max_awake_members, Some(2));
        assert_eq!(saved.member_memory_max, Limit::Bytes(3 * GB));
        // 明確送 null 照樣覆蓋（不限）。
        let cleared = parse(json!({"maxAwakeMembers": null}), &stored).unwrap();
        assert_eq!(cleared.max_awake_members, None);
        assert!(parse(json!([1]), &stored).is_err());
    }

    #[test]
    fn slice_name_matches_the_uninstall_engine() {
        // 與 scripts/lib/uninstall.sh 的算法相同：sha256(realpath(資料目錄)) 的前 8 碼。
        assert_eq!(
            slice_name(Path::new("/nonexistent/tap-code-data")),
            "tapcode-members-316c954c.slice"
        );
        assert!(cgroup::valid_unit(&slice_name(Path::new(
            "/var/lib/tap-code"
        ))));
    }

    #[test]
    fn member_wrap_uses_the_member_slice_and_keeps_the_cli_on_oom() {
        let effective = MemberLimits::default().effective(6_062_088 * 1024);
        let wrap = member_wrap(
            Manager::System,
            "tapcode-members-0a1b2c3d.slice",
            "0123abcd-ffff",
            &effective,
        )
        .unwrap();
        assert_eq!(wrap.program, cgroup::SYSTEMD_RUN);
        let args = wrap
            .args
            .iter()
            .map(|arg| arg.to_str().unwrap().to_string())
            .collect::<Vec<_>>();
        assert!(
            args[3].starts_with("--unit=tapcode-m-0123abcd-"),
            "{args:?}"
        );
        assert!(args.contains(&"--slice=tapcode-members-0a1b2c3d.slice".to_string()));
        assert!(args.contains(&format!(
            "MemoryMax={}",
            effective.member_memory_max.unwrap()
        )));
        assert!(args.contains(&"MemorySwapMax=0".to_string()));
        assert!(args.contains(&"OOMPolicy=continue".to_string()));
        assert_eq!(args.last().unwrap(), "--");
        // 一般使用者的服務走自己的使用者管理器。
        let user = member_wrap(Manager::User, "s.slice", "x", &effective).unwrap();
        assert_eq!(user.args[0], "--user");
        // 上限都關掉時不包。
        let off = MemberLimits {
            member_memory_max: Limit::Off,
            members_memory_max: Limit::Off,
            ..MemberLimits::default()
        };
        assert!(member_wrap(Manager::System, "s.slice", "x", &off.effective(8 * GB)).is_none());
        assert!(member_scope(Path::new(
            "/sys/fs/cgroup/tapcode.slice/tapcode-members.slice/tapcode-members-0a1b2c3d.slice/tapcode-m-0123abcd-19.scope"
        )));
        assert!(!member_scope(Path::new(
            "/sys/fs/cgroup/system.slice/tap-code.service"
        )));
    }

    #[test]
    fn statuses_and_roles_outside_member_seats() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        // 統籌與非團隊會話不包。
        for env in [
            vec![("TAP_CODE_TEAM_ROLE".to_string(), "leader".to_string())],
            vec![(
                "TAP_CODE_TEAM_ROLE".to_string(),
                "acting_leader".to_string(),
            )],
            vec![("TAP_CODE_SESSION".to_string(), "x".to_string())],
        ] {
            assert!(wrap_for(&store, "s", &env).is_none(), "{env:?}");
        }
        let watch = Watch {
            dir: None,
            oom: 0,
            oom_kill: 0,
            max: None,
            current: None,
            checked: Instant::now(),
            notified: None,
            pending_scope: 0,
            pending_slice: 0,
        };
        assert_eq!(status_json(&watch, true)["state"], "unprotected");
        assert_eq!(status_json(&watch, false)["state"], "unsupported");
        let protected = Watch {
            dir: Some(PathBuf::from("/sys/fs/cgroup/x/tapcode-m-a-1.scope")),
            max: Some(GB),
            ..watch
        };
        assert_eq!(status_json(&protected, true)["state"], "protected");
        assert_eq!(status_json(&protected, true)["memoryMax"], GB);
    }

    #[test]
    fn oom_kills_are_notified_once_per_gap_and_restarts_reset_the_baseline() {
        let scope = Some(PathBuf::from("/sys/fs/cgroup/s/tapcode-m-a-1.scope"));
        let memory = |oom, kills| {
            Some(cgroup::Memory {
                current: 10,
                max: Some(GB),
                swap_max: Some(0),
                peak: None,
                events: cgroup::MemoryEvents {
                    oom,
                    oom_kill: kills,
                    ..Default::default()
                },
                local_events: None,
            })
        };
        let start = Instant::now();
        // 第一次看到：只記基準（之前的次數不算）。
        let (first, added, notify) = observe(None, scope.clone(), memory(3, 3), start);
        assert_eq!((added, notify), (0, None));
        // 單成員 scope 上限觸發（oom 與 oom_kill 同增）：歸因於 scope_kills。
        let (second, added, notify) = observe(
            Some(&first),
            scope.clone(),
            memory(4, 4),
            start + CHECK_EVERY,
        );
        assert_eq!(
            (added, notify),
            (
                1,
                Some(OomReport {
                    scope_kills: 1,
                    slice_kills: 0
                })
            )
        );
        // 間隔內再增加：一次單成員、一次合計上限（oom 只加 1、oom_kill 加 2），先累積不重複通知。
        let (third, added, notify) = observe(
            Some(&second),
            scope.clone(),
            memory(5, 6),
            start + 2 * CHECK_EVERY,
        );
        assert_eq!(
            (added, notify, third.pending_scope, third.pending_slice),
            (2, None, 1, 1)
        );
        // 過了間隔：把累積的明細一起通知。
        let (fourth, added, notify) = observe(
            Some(&third),
            scope.clone(),
            memory(5, 6),
            start + NOTIFY_GAP + CHECK_EVERY,
        );
        assert_eq!(
            (added, notify, fourth.pending_scope, fourth.pending_slice),
            (
                0,
                Some(OomReport {
                    scope_kills: 1,
                    slice_kills: 1
                }),
                0,
                0
            )
        );
        // 換了 scope（會話重啟）：重新記基準。
        let other = Some(PathBuf::from("/sys/fs/cgroup/s/tapcode-m-a-2.scope"));
        let (fifth, added, notify) =
            observe(Some(&fourth), other, memory(1, 1), start + 2 * NOTIFY_GAP);
        assert_eq!(
            (added, notify, fifth.pending_scope, fifth.pending_slice),
            (0, None, 0, 0)
        );
        // 不在 scope 裡：沒有讀數也不通知。
        let (outside, added, notify) = observe(Some(&fifth), None, None, start + 3 * NOTIFY_GAP);
        assert_eq!((added, notify, outside.dir), (0, None, None));
    }

    #[test]
    fn running_as_service_requires_non_transient_unit_main_pid() {
        let tap_service = Path::new("/sys/fs/cgroup/system.slice/tap-code.service");
        let user_service =
            Path::new("/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/app.slice/tap-code.service");
        let transient_service = Path::new("/sys/fs/cgroup/system.slice/run-u12345.service");
        let scope = Path::new("/sys/fs/cgroup/user.slice/session-1.scope");

        // 1. 正式系統服務主程序：MainPID == self_pid 且 Transient=no → true。
        assert!(is_service_main_process(
            Some(tap_service),
            44051,
            true,
            Some(44051),
            Some(false)
        ));
        // 2. 正式使用者服務主程序 → true。
        assert!(is_service_main_process(
            Some(user_service),
            5500,
            true,
            Some(5500),
            Some(false)
        ));
        // 3. 在正式服務會話裡啟動的測試／預覽後端：同在 tap-code.service，但 MainPID 是正式後端 → false。
        assert!(!is_service_main_process(
            Some(tap_service),
            99999,
            false,
            Some(44051),
            Some(false)
        ));
        // 4. scripts/limit.sh --outside 建出的臨時服務（run-u*.service 或 Transient=yes）→ false。
        assert!(!is_service_main_process(
            Some(transient_service),
            8888,
            true,
            Some(8888),
            Some(true)
        ));
        assert!(!is_service_main_process(
            Some(tap_service),
            8888,
            true,
            Some(8888),
            Some(true)
        ));
        // 5. 不在 .service 單元內 → false。
        assert!(!is_service_main_process(
            Some(scope),
            1234,
            true,
            Some(1234),
            Some(false)
        ));
        // 6. 查不到 MainPID 時，退回核對父程序是否直接為 systemd。
        assert!(is_service_main_process(
            Some(tap_service),
            44051,
            true,
            None,
            None
        ));
        assert!(!is_service_main_process(
            Some(tap_service),
            99999,
            false,
            None,
            None
        ));
    }

    #[test]
    fn slice_oom_messages_distinguish_from_member_limit_and_cli_ended_notifies() {
        // 純單成員上限：沿用原本提示。
        let (member_msg, line, leader_msg) = format_oom_messages(
            "后端",
            OomReport {
                scope_kills: 1,
                slice_kills: 0,
            },
            Some(GB),
            Some(2 * GB),
        );
        assert!(member_msg.starts_with("【资源提醒】"), "{member_msg}");
        assert!(!member_msg.contains("Tap-Code"), "{member_msg}");
        assert!(
            member_msg.contains("超过内存上限（1.00 GB）"),
            "{member_msg}"
        );
        assert!(line.contains("超过内存上限（1.00 GB）"), "{line}");
        assert!(!leader_msg.contains("合计内存"), "{leader_msg}");

        // 純合計上限：不可誤稱超過單成員上限，並提醒統籌被結束的不一定是超量者。
        let (member_msg, line, leader_msg) = format_oom_messages(
            "后端",
            OomReport {
                scope_kills: 0,
                slice_kills: 1,
            },
            Some(GB),
            Some(2 * GB),
        );
        assert!(member_msg.starts_with("【资源提醒】"), "{member_msg}");
        assert!(!member_msg.contains("Tap-Code"), "{member_msg}");
        assert!(
            member_msg.contains("所有成员合计内存已达上限（2.00 GB）"),
            "{member_msg}"
        );
        assert!(!member_msg.contains("超过内存上限"), "{member_msg}");
        assert!(
            line.contains("所有成员合计内存已达上限（2.00 GB）"),
            "{line}"
        );
        assert!(
            leader_msg.contains("被结束的不一定是造成超量的成员"),
            "{leader_msg}"
        );

        // 混合超限：同樣使用新版無產品名標頭。
        let (both_msg, _, _) = format_oom_messages(
            "后端",
            OomReport {
                scope_kills: 1,
                slice_kills: 2,
            },
            Some(GB),
            Some(2 * GB),
        );
        assert!(both_msg.starts_with("【资源提醒】"), "{both_msg}");
        assert!(!both_msg.contains("Tap-Code"), "{both_msg}");

        // CLI 本身被結束的分類測試：
        let prev = Watch {
            dir: Some(PathBuf::from("/sys/fs/cgroup/s/tapcode-m-a-1.scope")),
            oom: 0,
            oom_kill: 0,
            max: Some(GB),
            current: Some(GB / 2),
            checked: Instant::now(),
            notified: None,
            pending_scope: 0,
            pending_slice: 0,
        };
        let scope_mem = |oom, oom_kill| {
            Some(cgroup::Memory {
                current: 0,
                max: Some(GB),
                swap_max: Some(0),
                peak: None,
                events: cgroup::MemoryEvents {
                    oom,
                    oom_kill,
                    ..Default::default()
                },
                local_events: None,
            })
        };
        // 1. scope 仍可讀且自身 oom 增加 → MemberLimit。
        assert_eq!(
            classify_ended_member_oom(&prev, false, Some(137), scope_mem(1, 1), 0, false),
            Some((EndedOomCause::MemberLimit, false))
        );
        // 2. scope 仍可讀且自身 oom 未增、oom_kill 增加 → SliceLimit。
        assert_eq!(
            classify_ended_member_oom(&prev, false, Some(137), scope_mem(0, 1), 0, true),
            Some((EndedOomCause::SliceLimit, false))
        );
        // 3. scope 已被 --collect 回收，靠父 slice 剩餘 oom_kill 增量偵測（合計上限）。
        assert_eq!(
            classify_ended_member_oom(&prev, false, Some(137), None, 1, true),
            Some((EndedOomCause::SliceLimit, true))
        );
        // 4. scope 已被回收，靠父 slice 剩餘 oom_kill 增量偵測（單成員上限）。
        assert_eq!(
            classify_ended_member_oom(&prev, false, None, None, 1, false),
            Some((EndedOomCause::MemberLimit, true))
        );
        // 5. 主動休眠、正常退出碼 0、或無任何 oom_kill 增量皆不誤報。
        assert_eq!(
            classify_ended_member_oom(&prev, true, Some(137), None, 1, true),
            None
        );
        assert_eq!(
            classify_ended_member_oom(&prev, false, Some(0), None, 1, true),
            None
        );
        assert_eq!(
            classify_ended_member_oom(&prev, false, Some(137), None, 0, false),
            None
        );

        let (end_line, end_leader) =
            format_cli_ended_messages("后端", EndedOomCause::SliceLimit, Some(GB), Some(2 * GB));
        assert!(
            end_line.contains("合计内存已达上限（2.00 GB）"),
            "{end_line}"
        );
        assert!(end_line.contains("会话被系统结束"), "{end_line}");
        assert!(
            end_leader.contains("被结束的不一定是造成超量的成员"),
            "{end_leader}"
        );

        let (member_end_line, member_end_leader) =
            format_cli_ended_messages("后端", EndedOomCause::MemberLimit, Some(GB), Some(2 * GB));
        assert!(
            member_end_line.contains("超过内存上限（1.00 GB）被系统结束"),
            "{member_end_line}"
        );
        assert!(
            !member_end_leader.contains("被结束的不一定是造成超量的成员"),
            "{member_end_leader}"
        );
    }

    #[test]
    fn slice_oom_delta_uses_local_events_to_separate_member_and_slice_limits() {
        let prev = Some(SliceSnapshot {
            local_oom: 0,
            oom_kill: 0,
            max: Some(2 * GB),
        });
        // 單成員超限被殺：父 slice 的階層 memory.events.oom 與 oom_kill 皆增，但 memory.events.local.oom 維持 0。
        let member_limit_mem = cgroup::Memory {
            current: 0,
            max: Some(2 * GB),
            swap_max: Some(0),
            peak: None,
            events: cgroup::MemoryEvents {
                oom: 1,
                oom_kill: 1,
                ..Default::default()
            },
            local_events: Some(cgroup::MemoryEvents {
                oom: 0,
                oom_kill: 0,
                ..Default::default()
            }),
        };
        let (kills, slice_oom_up) = slice_oom_delta(prev, &member_limit_mem, 0);
        assert_eq!((kills, slice_oom_up), (1, false));

        // 合計上限觸發：父 slice 的 memory.events.local.oom 亦增加。
        let slice_limit_mem = cgroup::Memory {
            local_events: Some(cgroup::MemoryEvents {
                oom: 1,
                oom_kill: 1,
                ..Default::default()
            }),
            ..member_limit_mem
        };
        let (kills, slice_oom_up) = slice_oom_delta(prev, &slice_limit_mem, 0);
        assert_eq!((kills, slice_oom_up), (1, true));

        // 尚未建立基準快照時不誤報增量。
        assert_eq!(slice_oom_delta(None, &slice_limit_mem, 0), (0, false));
    }

    #[test]
    fn slice_polling_skips_when_idle_and_throttles_missing_slice() {
        let t0 = Instant::now();
        // 無任何受保護成員（尚未喚醒或皆未受保護）時，絕不查 slice。
        assert!(!should_poll_slice(None, false, false, false, 0, t0));
        // 有成員新進入受保護 scope 且尚無基準快照：立即查詢一次建立基準。
        assert!(should_poll_slice(None, true, true, false, 0, t0));

        // slice 尚未建立而寫入空快照後，在 CHECK_EVERY 內不再重查（即使仍有受保護成員）。
        let empty = Some(SliceWatch {
            snapshot: None,
            checked: t0,
        });
        assert!(!should_poll_slice(
            empty,
            true,
            false,
            false,
            0,
            t0 + Duration::from_secs(1)
        ));
        // 超過 CHECK_EVERY 後再查。
        assert!(should_poll_slice(
            empty,
            true,
            false,
            false,
            0,
            t0 + CHECK_EVERY
        ));
        // 但若有受保護成員剛結束，立刻查詢不受節流限制。
        assert!(should_poll_slice(
            empty,
            false,
            false,
            true,
            0,
            t0 + Duration::from_secs(1)
        ));
    }

    #[test]
    fn validation_messages() {
        let stored = MemberLimits::default();
        let err = |value: Value| parse(value, &stored).unwrap_err().to_string();
        assert_eq!(
            err(json!({"memberMemoryMax": "big"})),
            "成员内存上限的格式有误"
        );
        assert_eq!(
            err(json!({"memberMemoryMax": 1024})),
            "每个成员的上限应在 64 MB 至 1 TB 之间"
        );
        assert_eq!(
            err(json!({"memberMemoryMax": 4 * GB, "membersMemoryMax": 2 * GB})),
            "每个成员的上限不能高于成员合计上限"
        );
        assert_eq!(
            err(json!({"maxAwakeMembers": 0})),
            "同时唤醒的成员数应为 1 至 64"
        );
        assert!(parse(
            json!({"memberMemoryMax": GB, "membersMemoryMax": "auto"}),
            &stored
        )
        .is_ok());
    }

    #[test]
    fn stored_settings_round_trip_and_bad_json_falls_back() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        assert_eq!(load(&store), MemberLimits::default());
        let limits = MemberLimits {
            max_awake_members: Some(2),
            ..MemberLimits::default()
        };
        save(&store, &limits).unwrap();
        assert_eq!(load(&store), limits);
        store.set_setting(SETTING_KEY, Some("{not json")).unwrap();
        assert_eq!(load(&store), MemberLimits::default());
    }

    #[test]
    fn view_reports_wake_check_and_optional_reason() {
        let limits = MemberLimits::default();

        // 支援 cgroup 時：wakeCheck 為 true，且省略 reason 欄位。
        let cgroup_support = Support {
            manager: Some(Manager::System),
            reason: None,
            slice: "tapcode-members-00000000.slice".to_string(),
            cpu_weight: Some(20),
        };
        let with_cgroup = view_with_support(&limits, true, Some(&cgroup_support));
        assert_eq!(with_cgroup["capability"], "cgroup");
        assert_eq!(with_cgroup["wakeCheck"], true);
        assert!(with_cgroup.get("reason").is_none(), "{with_cgroup}");

        // capability 為 none 且有明確原因時：wakeCheck 仍為 true，並回傳簡體中文 reason。
        for expected_reason in [
            "已由 TAP_CODE_MEMBER_LIMITS=off 关闭",
            "执行内核未以系统服务运行",
        ] {
            let disabled = Support {
                manager: None,
                reason: Some(expected_reason.to_string()),
                slice: "tapcode-members-00000000.slice".to_string(),
                cpu_weight: None,
            };
            let body = view_with_support(&limits, false, Some(&disabled));
            assert_eq!(body["capability"], "none");
            assert_eq!(body["wakeCheck"], true);
            assert_eq!(body["reason"], expected_reason);
            assert_eq!(body["writable"], false);
        }

        // 尚未偵測完成時：capability 為 none、wakeCheck 為 true、省略 reason。
        let pending = view_with_support(&limits, true, None);
        assert_eq!(pending["capability"], "none");
        assert_eq!(pending["wakeCheck"], true);
        assert!(pending.get("reason").is_none(), "{pending}");
    }

    #[test]
    fn limits_below_current_usage_are_rejected_and_scopes_filtered() {
        // 合計上限低於當前用量：拒絕並附簡體中文原因；等於、高於或不限皆放行。
        let err = check_members_limit_against_usage(Some(GB), Some(GB + 512 * MIB)).unwrap_err();
        assert!(
            err.contains("成员合计上限（1.00 GB）低于当前成员总内存用量（1.50 GB）"),
            "{err}"
        );
        assert!(check_members_limit_against_usage(Some(GB), Some(GB)).is_ok());
        assert!(check_members_limit_against_usage(Some(2 * GB), Some(GB)).is_ok());
        assert!(check_members_limit_against_usage(None, Some(4 * GB)).is_ok());
        assert!(check_members_limit_against_usage(Some(GB), None).is_ok());

        // 每人上限低於任一執行中成員目前用量：拒絕並顯示最高用量；否則放行。
        let usages = vec![
            ("tapcode-m-a-1.scope".to_string(), 512 * MIB),
            ("tapcode-m-b-2.scope".to_string(), 2 * GB),
        ];
        let err = check_member_limit_against_usage(Some(GB), &usages).unwrap_err();
        assert!(
            err.contains("每个成员的上限（1.00 GB）低于当前运行中成员的内存用量（2.00 GB）"),
            "{err}"
        );
        assert!(check_member_limit_against_usage(Some(2 * GB), &usages).is_ok());
        assert!(check_member_limit_against_usage(None, &usages).is_ok());

        // running_scopes_for_slice 只挑本實例 slice 底下的 tapcode-m-*.scope。
        let mut watches = HashMap::new();
        let make_watch = |dir: Option<&str>| Watch {
            dir: dir.map(PathBuf::from),
            oom: 0,
            oom_kill: 0,
            max: Some(GB),
            current: Some(128 * MIB),
            checked: Instant::now(),
            notified: None,
            pending_scope: 0,
            pending_slice: 0,
        };
        watches.insert(
            "s-own".to_string(),
            make_watch(Some(
                "/sys/fs/cgroup/tapcode.slice/tapcode-members.slice/tapcode-members-aaaa1111.slice/tapcode-m-1111-1.scope",
            )),
        );
        watches.insert(
            "s-other".to_string(),
            make_watch(Some(
                "/sys/fs/cgroup/tapcode.slice/tapcode-members.slice/tapcode-members-bbbb2222.slice/tapcode-m-2222-1.scope",
            )),
        );
        watches.insert("s-unprotected".to_string(), make_watch(None));
        let own = running_scopes_for_slice(&watches, "tapcode-members-aaaa1111.slice");
        assert_eq!(own.len(), 1);
        assert_eq!(own[0].0, "s-own");
        assert_eq!(own[0].1, "tapcode-m-1111-1.scope");
        assert_eq!(
            root_slice_for("tapcode-members-35785edf.slice"),
            "tapcode.slice"
        );
        assert_eq!(root_slice_for("tapcode.slice"), "tapcode.slice");
    }
}
