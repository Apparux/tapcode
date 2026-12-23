//! 記憶體保護守護程序（`tap-code-server guard`）與後端之間的有界、版本化控制通道協定。
//!
//! - 傳輸層僅使用繼承的 Unix socketpair，不開 HTTP、不連網、不開 SQLite。
//! - 框格式：4 位元組大端無號長度 + UTF-8 JSON 酬載，單框上限 `MAX_FRAME_BYTES`（64 KiB）。
//! - 所有需序列化的 DTO 集中定義於本模組，不在 `server/src/system/` 型別上加 `serde`。

use super::policy::Thresholds;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::{
    io::{self, Read, Write},
    thread,
    time::{Duration, Instant},
};

/// 控制通道協定版本；握手時若版本不符立即拒絕連線並停發訊號。
pub const PROTOCOL_VERSION: u32 = 1;
/// 單一控制訊息框最大位元組數（128 KiB），防止畸形或失控訊息耗盡記憶體；
/// 大量根清單透過 `SyncBegin`／`SyncRootsChunk`／`SyncEnd` 分段同步，確保永遠不會超框。
pub const MAX_FRAME_BYTES: usize = 128 * 1024;
/// 分段全量同步時單一 `SyncRootsChunk` 的目標酬載軟上限（48 KiB，遠小於 `MAX_FRAME_BYTES`）。
pub const SYNC_CHUNK_TARGET_BYTES: usize = 48 * 1024;
/// 單次全量同步允許的根清單上限。
pub const MAX_SYNC_ROOTS: usize = 256;
/// 讀到半框（已收至少 1 位元組）時容忍排程抖動的預設總等待期限（5 秒）。
pub const DEFAULT_PARTIAL_FRAME_DEADLINE: Duration = Duration::from_secs(5);

/// 記憶體保護運作模式（預設關閉）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GuardMode {
    #[default]
    Off,
    Notify,
    Auto,
}

impl GuardMode {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "off" | "disabled" | "false" | "0" => Some(Self::Off),
            "notify" | "warn" | "observe" => Some(Self::Notify),
            "auto" | "enforce" => Some(Self::Auto),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Notify => "notify",
            Self::Auto => "auto",
        }
    }
}

/// 可序列化的使用者門檻設定（與 `policy::Thresholds` 一一對應，明示單位）。
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThresholdConfig {
    pub low_available_percent: u8,
    pub low_available_cap_mib: u32,
    pub low_available_duration_secs: u64,
    pub pressure_some_avg10: f64,
    pub pressure_full_avg10: f64,
    pub pressure_duration_secs: u64,
}

impl Default for ThresholdConfig {
    fn default() -> Self {
        Thresholds::default().into()
    }
}

impl From<Thresholds> for ThresholdConfig {
    fn from(t: Thresholds) -> Self {
        Self {
            low_available_percent: t.low_available_percent,
            low_available_cap_mib: t.low_available_cap_mib,
            low_available_duration_secs: t.low_available_duration_secs,
            pressure_some_avg10: t.pressure_some_avg10,
            pressure_full_avg10: t.pressure_full_avg10,
            pressure_duration_secs: t.pressure_duration_secs,
        }
    }
}

impl From<ThresholdConfig> for Thresholds {
    fn from(c: ThresholdConfig) -> Self {
        Self {
            low_available_percent: c.low_available_percent,
            low_available_cap_mib: c.low_available_cap_mib,
            low_available_duration_secs: c.low_available_duration_secs,
            pressure_some_avg10: c.pressure_some_avg10,
            pressure_full_avg10: c.pressure_full_avg10,
            pressure_duration_secs: c.pressure_duration_secs,
        }
    }
}

/// 已核驗根程序種類（對應步驟② `targets::RootKind`）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GuardRootKind {
    Cli,
    Terminal,
    Protected,
}

/// 經控制通道同步給 guard 的已驗身分根描述；`payload` 可透傳步驟②完整的 `StartupRoot` 證據。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RootDescriptor {
    pub root_id: String,
    pub session_id: String,
    pub owner_session_id: String,
    pub run_generation: String,
    pub boot_id: String,
    pub pid: u32,
    pub start_ticks: u64,
    pub kind: GuardRootKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub payload: Option<serde_json::Value>,
}

/// 記憶體保護事件階段（先寫意圖再動作，各階段按 `action_id` 合併）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EventStage {
    /// 送訊號前的落盤意圖；若重啟時僅存在意圖紀錄，絕不從磁碟自動重播訊號。
    Intent,
    /// 已對目標句柄送出 SIGTERM。
    TermSent,
    /// 等待寬限後仍未退出且條件仍成立，已對同一句柄升級送出 SIGKILL。
    KillSent,
    /// 已確認目標程序退出。
    Exited,
    /// 等待上限後仍未能確認目標退出。
    ExitUnconfirmed,
    /// 發送訊號或操作失敗。
    Failed,
    /// 等待期間因設定關閉、撤權、失聯或壓力緩解而取消後續升級。
    Cancelled,
    /// 壓力達標但未找到可安全結束的合格會話工作程序。
    NoCandidate,
    /// 「仅提醒」模式或 10 分鐘動作預算用盡時僅發提醒。
    NotifyOnly,
    /// 私有事件檔無法寫入或未確認槽位已滿：只提醒，不執行自動動作。
    StorageUnavailable,
}

/// 單筆持久化與上報事件（供步驟④寫入 SQLite 與會話系統卡；不記錄命令列參數、環境或憑據）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventRecord {
    pub event_id: String,
    /// 複合事故鍵（`<boot_id>:<incident_num>`），避免換開機後事故編號重疊。
    pub incident_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action_id: Option<String>,
    pub stage: EventStage,
    pub boot_id: String,
    pub at_boottime_ms: u64,
    pub at_unix_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trigger_path: Option<String>,
    pub total_bytes: u64,
    pub available_bytes: u64,
    pub low_watermark_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_ticks: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub process_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rss_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_kill: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

/// 清理程序短名：去除控制字元並截短至最多 32 個 Unicode 字元，絕不包含命令參數或環境。
pub fn sanitize_process_name(raw: &str) -> String {
    raw.chars()
        .filter(|ch| !ch.is_control())
        .take(32)
        .collect::<String>()
        .trim()
        .to_string()
}

/// 後端（控制端）送往 guard 守護程序的有界訊息。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum HostMessage {
    Hello {
        version: u32,
        host_pid: u32,
        boot_id: String,
    },
    SyncSnapshot {
        revision: u64,
        mode: GuardMode,
        thresholds: ThresholdConfig,
        roots: Vec<RootDescriptor>,
    },
    /// 分段全量同步起始框：期間 guard 保持未同步直到 `SyncEnd` 核對完成。
    SyncBegin {
        revision: u64,
        mode: GuardMode,
        thresholds: ThresholdConfig,
        total_roots: usize,
    },
    /// 分段全量同步根清單分批資料框。
    SyncRootsChunk {
        revision: u64,
        roots: Vec<RootDescriptor>,
    },
    /// 分段全量同步結束確認框。
    SyncEnd {
        revision: u64,
    },
    SetConfig {
        revision: u64,
        mode: GuardMode,
        thresholds: ThresholdConfig,
    },
    UpsertRoot {
        revision: u64,
        root: RootDescriptor,
    },
    RevokeRoot {
        revision: u64,
        root_id: String,
    },
    EventAck {
        event_id: String,
    },
    Shutdown,
}

/// guard 守護程序送回後端（控制端）的有界訊息。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum GuardMessage {
    Ready {
        version: u32,
        guard_pid: u32,
        boot_id: String,
        effective_revision: u64,
        effective_mode: GuardMode,
    },
    SyncAck {
        revision: u64,
        effective_mode: GuardMode,
        active_roots: usize,
    },
    ConfigAck {
        revision: u64,
        effective_mode: GuardMode,
        cancelled_pending_kill: bool,
    },
    RootAck {
        revision: u64,
        active_roots: usize,
    },
    Event {
        record: EventRecord,
    },
    Heartbeat {
        at_boottime_ms: u64,
        effective_revision: u64,
        effective_mode: GuardMode,
        unacked_events: usize,
        /// 動作進行中旗標：供監督端辨識 guard 正執行結束流程，避免誤判 ACK 逾時。
        #[serde(default)]
        in_action: bool,
    },
    Error {
        code: String,
        message: String,
    },
}

/// 非阻塞／限時讀取單框的結果。
#[derive(Debug)]
pub enum FrameRead<T> {
    Message(T),
    WouldBlock,
    Eof,
    Error(io::Error),
}

/// 寫入一個有界長度前綴 JSON 框：將 4 位元組長度與酬載合併為單一緩衝區一次寫出。
pub fn write_frame<W: Write, T: Serialize>(writer: &mut W, msg: &T) -> io::Result<()> {
    let payload = serde_json::to_vec(msg)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err.to_string()))?;
    if payload.len() > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "control frame exceeds maximum size",
        ));
    }
    let mut frame = Vec::with_capacity(4 + payload.len());
    frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    frame.extend_from_slice(&payload);
    writer.write_all(&frame)?;
    writer.flush()
}

/// 讀取一個有界長度前綴 JSON 框：
/// - 尚未讀到任何位元組時遇 `WouldBlock`/`TimedOut` 立即回傳 `FrameRead::WouldBlock`；
/// - 已讀到半框時容忍排程延遲，持續重試直至 [`DEFAULT_PARTIAL_FRAME_DEADLINE`]（5 秒）。
pub fn read_frame<R: Read, T: DeserializeOwned>(reader: &mut R) -> FrameRead<T> {
    read_frame_with_deadline(reader, DEFAULT_PARTIAL_FRAME_DEADLINE)
}

/// 讀取單框並指定半框等待上限（供高壓排程延遲與單元測試控制）。
pub fn read_frame_with_deadline<R: Read, T: DeserializeOwned>(
    reader: &mut R,
    partial_deadline: Duration,
) -> FrameRead<T> {
    let mut header = [0u8; 4];
    let mut read = 0usize;
    let mut deadline: Option<Instant> = None;

    while read < header.len() {
        match reader.read(&mut header[read..]) {
            Ok(0) => {
                return if read == 0 {
                    FrameRead::Eof
                } else {
                    FrameRead::Error(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "truncated frame header",
                    ))
                };
            }
            Ok(n) => {
                read += n;
                if deadline.is_none() {
                    deadline = Some(Instant::now() + partial_deadline);
                }
            }
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                if read == 0 {
                    return FrameRead::WouldBlock;
                }
                let limit = *deadline.get_or_insert_with(|| Instant::now() + partial_deadline);
                if Instant::now() >= limit {
                    return FrameRead::Error(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "timed out waiting for remaining frame header",
                    ));
                }
                thread::sleep(Duration::from_millis(5));
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return FrameRead::Error(err),
        }
    }

    let len = u32::from_be_bytes(header) as usize;
    if len == 0 || len > MAX_FRAME_BYTES {
        return FrameRead::Error(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid frame length: {len}"),
        ));
    }

    let limit = deadline.unwrap_or_else(|| Instant::now() + partial_deadline);
    let mut payload = vec![0u8; len];
    let mut got = 0usize;
    while got < len {
        match reader.read(&mut payload[got..]) {
            Ok(0) => {
                return FrameRead::Error(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated frame payload",
                ));
            }
            Ok(n) => got += n,
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                if Instant::now() >= limit {
                    return FrameRead::Error(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "timed out waiting for remaining frame payload",
                    ));
                }
                thread::sleep(Duration::from_millis(5));
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return FrameRead::Error(err),
        }
    }

    match serde_json::from_slice(&payload) {
        Ok(msg) => FrameRead::Message(msg),
        Err(err) => FrameRead::Error(io::Error::new(io::ErrorKind::InvalidData, err.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn frame_roundtrip_and_size_bound_are_enforced() {
        let mut buf = Vec::new();
        let msg = HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: 4242,
            boot_id: "boot-abc".into(),
        };
        write_frame(&mut buf, &msg).unwrap();
        let mut cursor = Cursor::new(buf);
        match read_frame::<_, HostMessage>(&mut cursor) {
            FrameRead::Message(decoded) => assert_eq!(decoded, msg),
            other => panic!("unexpected frame read: {other:?}"),
        }
        assert!(matches!(
            read_frame::<_, HostMessage>(&mut cursor),
            FrameRead::Eof
        ));

        // 超出上限的長度前綴必須立即拒絕。
        let mut oversize = ((MAX_FRAME_BYTES as u32) + 1).to_be_bytes().to_vec();
        oversize.extend_from_slice(b"{}");
        let mut bad = Cursor::new(oversize);
        assert!(matches!(
            read_frame::<_, HostMessage>(&mut bad),
            FrameRead::Error(_)
        ));
    }

    #[test]
    fn process_name_sanitization_strips_control_chars_and_bounds_length() {
        let dirty = "py\x00thon3\n\t\x1b[31m_very_long_process_name_exceeding_limit";
        let clean = sanitize_process_name(dirty);
        assert!(!clean.chars().any(|c| c.is_control()));
        assert!(clean.chars().count() <= 32);
        assert!(clean.starts_with("python3"));
    }

    #[cfg(unix)]
    #[test]
    fn s4_partial_frame_delayed_by_300ms_completes_without_disconnecting() {
        use std::os::unix::net::UnixStream;

        let (mut writer, mut reader) = UnixStream::pair().unwrap();
        // 模擬短讀取逾時（50ms），確認半框時不會提前判定通道中斷。
        reader
            .set_read_timeout(Some(Duration::from_millis(50)))
            .unwrap();
        let msg = HostMessage::EventAck {
            event_id: "ev-delayed-300ms".into(),
        };
        let payload = serde_json::to_vec(&msg).unwrap();
        let header = (payload.len() as u32).to_be_bytes();

        let sender = thread::spawn(move || {
            writer.write_all(&header).unwrap();
            writer.flush().unwrap();
            thread::sleep(Duration::from_millis(300));
            writer.write_all(&payload).unwrap();
            writer.flush().unwrap();
        });

        match read_frame::<_, HostMessage>(&mut reader) {
            FrameRead::Message(decoded) => assert_eq!(decoded, msg),
            other => panic!("半框延迟 300ms 后应成功读完，实际：{other:?}"),
        }
        sender.join().unwrap();
    }
}
