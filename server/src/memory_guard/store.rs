//! 記憶體保護的私有資料目錄管理：單例排他鎖、定長未確認事件檔與跨重啟狀態檔。
//!
//! 儲存規則：
//! - 私有目錄 `<data_dir>/memory-guard/` 權限 `0700`，檔案權限 `0600`，拒絕符號連結。
//! - 單例排他鎖（`guard.lock`）：同一資料目錄只允許一個 guard 進程持有；退出時由核心自動釋放。
//! - 定長未確認事件檔（`events.dat`）：固定 64 個 1024 位元組槽位（整檔固定 65,552 位元組），
//!   最多保存 64 筆未確認事件；寫滿時拒絕覆寫既有未確認事件，寫入失敗時由呼叫端轉只提醒而不動作。
//! - 跨重啟狀態檔（`state.json`）：保存 `policy::PersistedState`（預算、冷卻、退避、無候選提醒冷卻與 `boot_id`）。

use super::{
    policy::{BackoffReason, PersistedState},
    protocol::EventRecord,
};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
    time::Duration,
};

#[cfg(unix)]
use std::os::unix::{
    fs::{OpenOptionsExt, PermissionsExt},
    io::AsRawFd,
};

/// 私有目錄相對於 `data_dir` 的子目錄名稱。
pub const GUARD_DIR_NAME: &str = "memory-guard";
/// 單例排他鎖檔名。
pub const LOCK_FILE_NAME: &str = "guard.lock";
/// 私有定長未確認事件檔名。
pub const EVENTS_FILE_NAME: &str = "events.dat";
/// 跨重啟狀態檔名。
pub const STATE_FILE_NAME: &str = "state.json";

/// 私有定長事件檔魔術前綴。
const EVENTS_MAGIC: &[u8; 8] = b"TCMGEV01";
const EVENTS_VERSION: u32 = 1;
const EVENTS_HEADER_BYTES: usize = 16;
/// 最多保存的未確認事件筆數（64 筆）。
pub const MAX_UNACKED_EVENTS: usize = 64;
/// 單一事件槽位固定位元組數（1 byte 狀態 + 2 bytes 長度 + 1021 bytes JSON）。
pub const EVENT_SLOT_BYTES: usize = 1024;
const EVENT_SLOT_HEADER_BYTES: usize = 3;
const EVENT_PAYLOAD_CAP: usize = EVENT_SLOT_BYTES - EVENT_SLOT_HEADER_BYTES;
/// 固定事件檔總長度（65,552 位元組）。
pub const EVENTS_FILE_BYTES: usize = EVENTS_HEADER_BYTES + MAX_UNACKED_EVENTS * EVENT_SLOT_BYTES;
/// 狀態檔讀取上限（16 KiB）。
const STATE_READ_LIMIT: usize = 16 * 1024;

/// 取得 `<data_dir>/memory-guard` 路徑。
pub fn guard_dir(data_dir: &Path) -> PathBuf {
    data_dir.join(GUARD_DIR_NAME)
}

/// 確保私有目錄存在（權限 `0700`）且不是符號連結。
pub fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    match fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "memory-guard directory must not be a symlink",
                ));
            }
            if !meta.is_dir() {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "memory-guard path is not a directory",
                ));
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(dir)?;
        }
        Err(err) => return Err(err),
    }
    #[cfg(unix)]
    {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn reject_symlink(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "refusing to follow symlink in memory-guard store",
        )),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// 以 `0600` 原子寫入私有檔案（寫入同目錄暫存檔、`sync_all` 再 `rename`）。
fn atomic_write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    reject_symlink(path)?;
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing parent directory"))?;
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid file name"))?;
    let tmp = parent.join(format!(
        ".{name}.tmp.{}.{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        opts.mode(0o600);
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    let mut file = opts.open(&tmp)?;
    let write_res = (|| -> io::Result<()> {
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    drop(file);
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// 單例排他鎖失敗原因。
#[derive(Debug)]
pub enum LockError {
    AlreadyLocked,
    Io(io::Error),
}

impl std::fmt::Display for LockError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AlreadyLocked => write!(f, "该数据目录已有正在运行的内存保护守护程序"),
            Self::Io(err) => write!(f, "无法取得内存保护单例锁：{err}"),
        }
    }
}

impl std::error::Error for LockError {}

/// 資料目錄層級的跨程序排他鎖（生命期結束或程序終止時由作業系統自動釋放）。
pub struct GuardLock {
    _file: File,
    path: PathBuf,
}

impl GuardLock {
    /// 嘗試非阻塞取得 `<data_dir>/memory-guard/guard.lock` 排他鎖。
    pub fn try_acquire(data_dir: &Path) -> Result<Self, LockError> {
        let dir = guard_dir(data_dir);
        ensure_private_dir(&dir).map_err(LockError::Io)?;
        let path = dir.join(LOCK_FILE_NAME);
        reject_symlink(&path).map_err(LockError::Io)?;

        let mut opts = OpenOptions::new();
        opts.read(true).write(true).create(true);
        #[cfg(unix)]
        {
            opts.mode(0o600);
            opts.custom_flags(libc::O_NOFOLLOW);
        }
        let mut file = opts.open(&path).map_err(LockError::Io)?;

        #[cfg(unix)]
        {
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).map_err(LockError::Io)?;
            // SAFETY: 對有效的已開啟檔案描述元呼叫非阻塞排他 flock。
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc != 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.raw_os_error() == Some(libc::EWOULDBLOCK)
                    || err.raw_os_error() == Some(libc::EAGAIN)
                {
                    return Err(LockError::AlreadyLocked);
                }
                return Err(LockError::Io(err));
            }
        }

        // 寫入當前 guard PID 方便排查（鎖本身仍由核心 flock 持有）。
        let _ = file.set_len(0);
        let _ = writeln!(file, "{}", std::process::id());
        let _ = file.flush();

        Ok(Self { _file: file, path })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// 定長事件檔操作錯誤。
#[derive(Debug)]
pub enum EventStoreError {
    /// 64 筆未確認事件槽位已滿，拒絕覆寫未確認紀錄。
    Full,
    /// 事件檔格式損壞。
    Corrupt(String),
    /// 磁碟滿、唯讀或權限不足等 I/O 失敗。
    Io(io::Error),
}

impl std::fmt::Display for EventStoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Full => write!(f, "未确认事件槽位已满（最多 64 笔），暂停自动动作"),
            Self::Corrupt(msg) => write!(f, "事件文件格式异常：{msg}"),
            Self::Io(err) => write!(f, "事件文件读写失败：{err}"),
        }
    }
}

impl std::error::Error for EventStoreError {}

/// 私有定長未確認事件檔（固定 64 槽位，權限 `0600`，絕不覆寫未確認事件）。
pub struct EventLog {
    path: PathBuf,
    slots: Vec<Option<EventRecord>>,
}

impl EventLog {
    /// 開啟或初始化 `<data_dir>/memory-guard/events.dat`；既有檔案會完整載入所有未確認事件。
    pub fn open(data_dir: &Path) -> Result<Self, EventStoreError> {
        let dir = guard_dir(data_dir);
        ensure_private_dir(&dir).map_err(EventStoreError::Io)?;
        let path = dir.join(EVENTS_FILE_NAME);
        reject_symlink(&path).map_err(EventStoreError::Io)?;

        match fs::metadata(&path) {
            Ok(_) => {
                let file = File::open(&path).map_err(EventStoreError::Io)?;
                let mut raw = Vec::with_capacity(EVENTS_FILE_BYTES);
                file.take((EVENTS_FILE_BYTES + 1) as u64)
                    .read_to_end(&mut raw)
                    .map_err(EventStoreError::Io)?;
                let slots = decode_event_file(&raw)?;
                Ok(Self { path, slots })
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                let log = Self {
                    path,
                    slots: vec![None; MAX_UNACKED_EVENTS],
                };
                log.flush()?;
                Ok(log)
            }
            Err(err) => Err(EventStoreError::Io(err)),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn unacked_count(&self) -> usize {
        self.slots.iter().filter(|s| s.is_some()).count()
    }

    /// 剩餘可用事件槽位數（開始自動動作前至少須保留 4 格）。
    pub fn free_slots(&self) -> usize {
        MAX_UNACKED_EVENTS.saturating_sub(self.unacked_count())
    }

    /// 依寫入順序（按時間戳與槽位穩定排序）傳回所有尚未收到 ACK 的事件。
    pub fn unacked(&self) -> Vec<EventRecord> {
        let mut items: Vec<(usize, EventRecord)> = self
            .slots
            .iter()
            .enumerate()
            .filter_map(|(idx, slot)| slot.clone().map(|rec| (idx, rec)))
            .collect();
        items.sort_by_key(|(idx, rec)| (rec.at_boottime_ms, *idx));
        items.into_iter().map(|(_, rec)| rec).collect()
    }

    /// 寫入一筆未確認事件並立即原子落盤；槽位已滿時回傳 `EventStoreError::Full`，絕不覆寫既有事件。
    pub fn append(&mut self, mut record: EventRecord) -> Result<(), EventStoreError> {
        let Some(free_idx) = self.slots.iter().position(|slot| slot.is_none()) else {
            return Err(EventStoreError::Full);
        };
        // 確保單筆 JSON 編碼必小於單槽上限（1021 位元組）：若 detail 過長則安全截短。
        let encoded = encode_record_bounded(&mut record)?;
        if encoded.len() > EVENT_PAYLOAD_CAP {
            return Err(EventStoreError::Corrupt(
                "single event exceeds fixed slot capacity".into(),
            ));
        }

        let mut next_slots = self.slots.clone();
        next_slots[free_idx] = Some(record);
        let bytes = encode_event_file(&next_slots)?;
        atomic_write_private(&self.path, &bytes).map_err(EventStoreError::Io)?;
        self.slots = next_slots;
        Ok(())
    }

    /// 收到後端對 `event_id` 的 ACK 後釋放對應槽位並原子落盤；若找到並清除則回傳 `Ok(true)`。
    pub fn ack(&mut self, event_id: &str) -> Result<bool, EventStoreError> {
        let Some(idx) = self
            .slots
            .iter()
            .position(|slot| slot.as_ref().is_some_and(|r| r.event_id == event_id))
        else {
            return Ok(false);
        };
        let mut next_slots = self.slots.clone();
        next_slots[idx] = None;
        let bytes = encode_event_file(&next_slots)?;
        atomic_write_private(&self.path, &bytes).map_err(EventStoreError::Io)?;
        self.slots = next_slots;
        Ok(true)
    }

    fn flush(&self) -> Result<(), EventStoreError> {
        let bytes = encode_event_file(&self.slots)?;
        atomic_write_private(&self.path, &bytes).map_err(EventStoreError::Io)
    }
}

fn encode_record_bounded(record: &mut EventRecord) -> Result<Vec<u8>, EventStoreError> {
    let mut encoded =
        serde_json::to_vec(record).map_err(|err| EventStoreError::Corrupt(err.to_string()))?;
    if encoded.len() <= EVENT_PAYLOAD_CAP {
        return Ok(encoded);
    }
    // 若超長，優先縮減 detail 欄位以確保固定槽位寫入成功。
    if let Some(detail) = record.detail.as_mut() {
        let shortened: String = detail.chars().take(64).collect();
        *detail = shortened;
        encoded =
            serde_json::to_vec(record).map_err(|err| EventStoreError::Corrupt(err.to_string()))?;
    }
    if encoded.len() > EVENT_PAYLOAD_CAP {
        record.detail = None;
        encoded =
            serde_json::to_vec(record).map_err(|err| EventStoreError::Corrupt(err.to_string()))?;
    }
    Ok(encoded)
}

fn encode_event_file(slots: &[Option<EventRecord>]) -> Result<Vec<u8>, EventStoreError> {
    if slots.len() != MAX_UNACKED_EVENTS {
        return Err(EventStoreError::Corrupt("invalid slot count".into()));
    }
    let mut buf = vec![0u8; EVENTS_FILE_BYTES];
    buf[0..8].copy_from_slice(EVENTS_MAGIC);
    buf[8..12].copy_from_slice(&EVENTS_VERSION.to_be_bytes());
    buf[12..16].copy_from_slice(&(MAX_UNACKED_EVENTS as u32).to_be_bytes());

    for (idx, slot) in slots.iter().enumerate() {
        let base = EVENTS_HEADER_BYTES + idx * EVENT_SLOT_BYTES;
        if let Some(record) = slot {
            let payload = serde_json::to_vec(record)
                .map_err(|err| EventStoreError::Corrupt(err.to_string()))?;
            if payload.is_empty() || payload.len() > EVENT_PAYLOAD_CAP {
                return Err(EventStoreError::Corrupt(
                    "slot payload exceeds fixed slot bytes".into(),
                ));
            }
            buf[base] = 1;
            buf[base + 1..base + 3].copy_from_slice(&(payload.len() as u16).to_be_bytes());
            buf[base + 3..base + 3 + payload.len()].copy_from_slice(&payload);
        }
    }
    Ok(buf)
}

fn decode_event_file(raw: &[u8]) -> Result<Vec<Option<EventRecord>>, EventStoreError> {
    if raw.len() != EVENTS_FILE_BYTES {
        return Err(EventStoreError::Corrupt(format!(
            "unexpected event file length: {}",
            raw.len()
        )));
    }
    if &raw[0..8] != EVENTS_MAGIC {
        return Err(EventStoreError::Corrupt("bad magic".into()));
    }
    let version = u32::from_be_bytes(raw[8..12].try_into().unwrap());
    let slot_count = u32::from_be_bytes(raw[12..16].try_into().unwrap()) as usize;
    if version != EVENTS_VERSION || slot_count != MAX_UNACKED_EVENTS {
        return Err(EventStoreError::Corrupt(format!(
            "unsupported header version={version} slots={slot_count}"
        )));
    }

    let mut slots = vec![None; MAX_UNACKED_EVENTS];
    for (idx, slot_out) in slots.iter_mut().enumerate() {
        let base = EVENTS_HEADER_BYTES + idx * EVENT_SLOT_BYTES;
        let state = raw[base];
        match state {
            0 => {}
            1 => {
                let len = u16::from_be_bytes([raw[base + 1], raw[base + 2]]) as usize;
                if len == 0 || len > EVENT_PAYLOAD_CAP {
                    return Err(EventStoreError::Corrupt(format!(
                        "invalid slot {idx} payload length {len}"
                    )));
                }
                let rec: EventRecord = serde_json::from_slice(&raw[base + 3..base + 3 + len])
                    .map_err(|err| EventStoreError::Corrupt(format!("slot {idx}: {err}")))?;
                *slot_out = Some(rec);
            }
            other => {
                return Err(EventStoreError::Corrupt(format!(
                    "unknown slot {idx} state byte {other}"
                )));
            }
        }
    }
    Ok(slots)
}

/// 持久化狀態檔 DTO（毫秒單位明示，與 `policy::PersistedState` 雙向轉換）。
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedStateDto {
    version: u32,
    boot_id: String,
    saved_at_ms: u64,
    action_timestamps_ms: Vec<u64>,
    cooldown_until_ms: Option<u64>,
    rescan_after_ms: Option<u64>,
    rescan_reason: Option<String>,
    no_candidate_notify_after_ms: Option<u64>,
    #[serde(default)]
    notify_only_notify_after_ms: Option<u64>,
    #[serde(default)]
    budget_exhausted_notify_after_ms: Option<u64>,
    #[serde(default)]
    storage_unavailable_notify_after_ms: Option<u64>,
    incident_active: bool,
    budget_exhausted_until_recovery: bool,
    budget_notified: bool,
    incident_id: u64,
}

const STATE_VERSION: u32 = 1;

fn reason_to_str(reason: BackoffReason) -> &'static str {
    match reason {
        BackoffReason::NoCandidate => "noCandidate",
        BackoffReason::ActionFailed => "actionFailed",
        BackoffReason::NotifyOnlyMode => "notifyOnlyMode",
    }
}

fn str_to_reason(raw: &str) -> Option<BackoffReason> {
    match raw {
        "noCandidate" => Some(BackoffReason::NoCandidate),
        "actionFailed" => Some(BackoffReason::ActionFailed),
        "notifyOnlyMode" => Some(BackoffReason::NotifyOnlyMode),
        _ => None,
    }
}

fn duration_ms(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

/// 保存 `policy::PersistedState` 至 `<data_dir>/memory-guard/state.json`（權限 `0600`，原子寫入）。
pub fn save_policy_state(data_dir: &Path, state: &PersistedState) -> io::Result<()> {
    let dir = guard_dir(data_dir);
    ensure_private_dir(&dir)?;
    let path = dir.join(STATE_FILE_NAME);
    let dto = PersistedStateDto {
        version: STATE_VERSION,
        boot_id: state.boot_id.clone(),
        saved_at_ms: duration_ms(state.saved_at),
        action_timestamps_ms: state
            .action_timestamps
            .iter()
            .copied()
            .map(duration_ms)
            .collect(),
        cooldown_until_ms: state.cooldown_until.map(duration_ms),
        rescan_after_ms: state.rescan_after.map(|(d, _)| duration_ms(d)),
        rescan_reason: state
            .rescan_after
            .map(|(_, r)| reason_to_str(r).to_string()),
        no_candidate_notify_after_ms: state.no_candidate_notify_after.map(duration_ms),
        notify_only_notify_after_ms: state.notify_only_notify_after.map(duration_ms),
        budget_exhausted_notify_after_ms: state.budget_exhausted_notify_after.map(duration_ms),
        storage_unavailable_notify_after_ms: state
            .storage_unavailable_notify_after
            .map(duration_ms),
        incident_active: state.incident_active,
        budget_exhausted_until_recovery: state.budget_exhausted_until_recovery,
        budget_notified: state.budget_notified,
        incident_id: state.incident_id,
    };
    let bytes = serde_json::to_vec(&dto)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err.to_string()))?;
    atomic_write_private(&path, &bytes)
}

/// 讀取 `<data_dir>/memory-guard/state.json`；檔案不存在回 `Ok(None)`，損壞或超長回 `Err`。
pub fn load_policy_state(data_dir: &Path) -> io::Result<Option<PersistedState>> {
    let path = guard_dir(data_dir).join(STATE_FILE_NAME);
    reject_symlink(&path)?;
    let file = match File::open(&path) {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err),
    };
    let mut raw = Vec::new();
    let read = file
        .take((STATE_READ_LIMIT + 1) as u64)
        .read_to_end(&mut raw)?;
    if read > STATE_READ_LIMIT {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "state file exceeds size limit",
        ));
    }
    let dto: PersistedStateDto = serde_json::from_slice(&raw)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err.to_string()))?;
    if dto.version != STATE_VERSION {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unsupported state version {}", dto.version),
        ));
    }
    let rescan_after = match (dto.rescan_after_ms, dto.rescan_reason.as_deref()) {
        (Some(ms), Some(r)) => str_to_reason(r).map(|reason| (Duration::from_millis(ms), reason)),
        _ => None,
    };
    Ok(Some(PersistedState {
        boot_id: dto.boot_id,
        saved_at: Duration::from_millis(dto.saved_at_ms),
        action_timestamps: dto
            .action_timestamps_ms
            .into_iter()
            .map(Duration::from_millis)
            .collect(),
        cooldown_until: dto.cooldown_until_ms.map(Duration::from_millis),
        rescan_after,
        no_candidate_notify_after: dto.no_candidate_notify_after_ms.map(Duration::from_millis),
        notify_only_notify_after: dto.notify_only_notify_after_ms.map(Duration::from_millis),
        budget_exhausted_notify_after: dto
            .budget_exhausted_notify_after_ms
            .map(Duration::from_millis),
        storage_unavailable_notify_after: dto
            .storage_unavailable_notify_after_ms
            .map(Duration::from_millis),
        incident_active: dto.incident_active,
        budget_exhausted_until_recovery: dto.budget_exhausted_until_recovery,
        budget_notified: dto.budget_notified,
        incident_id: dto.incident_id,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory_guard::protocol::EventStage;

    fn sample_event(id: &str, ms: u64, stage: EventStage) -> EventRecord {
        EventRecord {
            event_id: id.into(),
            incident_id: "boot-1:1".into(),
            action_id: Some("act-1".into()),
            stage,
            boot_id: "boot-1".into(),
            at_boottime_ms: ms,
            at_unix_ms: 1_700_000_000_000 + ms,
            trigger_path: Some("criticalLowAvailable".into()),
            total_bytes: 6_227_702_579,
            available_bytes: 200 * 1024 * 1024,
            low_watermark_bytes: 498_216_206,
            session_id: Some("sess-1".into()),
            pid: Some(12345),
            start_ticks: Some(98765),
            process_name: Some("python3".into()),
            rss_bytes: Some(512 * 1024 * 1024),
            after_kill: None,
            detail: None,
        }
    }

    #[test]
    fn singleton_lock_allows_only_one_holder_and_sets_private_permissions() {
        let dir = tempfile::tempdir().unwrap();
        let lock1 = GuardLock::try_acquire(dir.path()).unwrap();
        #[cfg(unix)]
        {
            let dir_mode = fs::metadata(guard_dir(dir.path()))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let lock_mode = fs::metadata(lock1.path()).unwrap().permissions().mode() & 0o777;
            assert_eq!(dir_mode, 0o700);
            assert_eq!(lock_mode, 0o600);
        }
        assert!(matches!(
            GuardLock::try_acquire(dir.path()),
            Err(LockError::AlreadyLocked)
        ));
        drop(lock1);
        assert!(GuardLock::try_acquire(dir.path()).is_ok());
    }

    #[test]
    fn fixed_event_log_enforces_64_slot_cap_without_overwriting_and_recovers_on_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let mut log = EventLog::open(dir.path()).unwrap();
        assert_eq!(
            fs::metadata(log.path()).unwrap().len() as usize,
            EVENTS_FILE_BYTES
        );
        #[cfg(unix)]
        {
            let mode = fs::metadata(log.path()).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        for i in 0..MAX_UNACKED_EVENTS {
            log.append(sample_event(
                &format!("ev-{i:02}"),
                1000 + i as u64,
                EventStage::Intent,
            ))
            .unwrap();
        }
        assert_eq!(log.unacked_count(), MAX_UNACKED_EVENTS);
        // 第 65 筆必須失敗且不覆寫既有未確認事件。
        assert!(matches!(
            log.append(sample_event("ev-overflow", 9999, EventStage::Intent)),
            Err(EventStoreError::Full)
        ));

        // 重新開啟（模擬崩潰後重啟）：64 筆未確認事件全數完好保留。
        drop(log);
        let mut reopened = EventLog::open(dir.path()).unwrap();
        assert_eq!(reopened.unacked_count(), MAX_UNACKED_EVENTS);
        assert_eq!(reopened.unacked()[0].event_id, "ev-00");
        assert_eq!(reopened.unacked()[63].event_id, "ev-63");

        // ACK 一筆後釋放槽位，可再寫入新事件且檔案長度始終恆定。
        assert!(reopened.ack("ev-00").unwrap());
        assert_eq!(reopened.unacked_count(), MAX_UNACKED_EVENTS - 1);
        reopened
            .append(sample_event("ev-new", 5000, EventStage::TermSent))
            .unwrap();
        assert_eq!(reopened.unacked_count(), MAX_UNACKED_EVENTS);
        assert_eq!(
            fs::metadata(reopened.path()).unwrap().len() as usize,
            EVENTS_FILE_BYTES
        );
    }

    #[test]
    fn policy_state_roundtrip_preserves_budget_cooldown_and_no_candidate_notify_cooldown() {
        let dir = tempfile::tempdir().unwrap();
        let state = PersistedState {
            boot_id: "boot-xyz".into(),
            saved_at: Duration::from_secs(1200),
            action_timestamps: vec![Duration::from_secs(900), Duration::from_secs(1100)],
            cooldown_until: Some(Duration::from_secs(1160)),
            rescan_after: Some((Duration::from_secs(1400), BackoffReason::NoCandidate)),
            no_candidate_notify_after: Some(Duration::from_secs(1450)),
            notify_only_notify_after: Some(Duration::from_secs(1460)),
            budget_exhausted_notify_after: Some(Duration::from_secs(1470)),
            storage_unavailable_notify_after: Some(Duration::from_secs(1480)),
            incident_active: true,
            budget_exhausted_until_recovery: true,
            budget_notified: true,
            incident_id: 4,
        };
        save_policy_state(dir.path(), &state).unwrap();
        let loaded = load_policy_state(dir.path()).unwrap().unwrap();
        assert_eq!(loaded, state);
    }
}
