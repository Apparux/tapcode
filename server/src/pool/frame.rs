//! 核心池的通道框架：一條連線只跑一個 git 服務，每則訊息的第一個位元組是種類，
//! 其餘是內容。WebSocket 一則訊息就是一框；Unix stream（helper 連本機端點）沒有訊息邊界，每框前面多 4 位元組
//! u32 BE 的長度（含種類位元組）。
//!
//! 這裡只管格式、上限與檢查，不管連線：兩端怎麼轉送與流量窗口在 `channel.rs`。

use serde::{Deserialize, Serialize};
use std::{fmt, io, time::Duration};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// 框架版本：OPEN 與 READY 都帶，對方不認得就回 `unsupported_version`。
pub const VERSION: u32 = 1;
/// 每則 DATA、STDERR 最多幾個位元組。
pub const MAX_DATA: usize = 64 * 1024;
/// 單則訊息（含種類位元組）最多幾個位元組，超過一律拒收。
pub const MAX_MESSAGE: usize = 128 * 1024;
/// 接收窗口的範圍與預設：要大於頻寬乘以往返時間（驗證時 256 KiB 在本機迴路就慢一倍）。
pub const MIN_WINDOW: u32 = 256 * 1024;
pub const MAX_WINDOW: u32 = 16 * 1024 * 1024;
pub const DEFAULT_WINDOW: u32 = 4 * 1024 * 1024;
/// 服務的 stderr 每條流最多轉送幾個位元組，其餘照樣讀完、不轉送（以免服務卡在寫 stderr）。
pub const STDERR_LIMIT: usize = 1024 * 1024;

/// 連上後多久內要收到 OPEN。
pub const OPEN_TIMEOUT: Duration = Duration::from_secs(10);
/// OPEN 之後多久內要送出 READY（含等目錄鎖與快照）。
pub const READY_TIMEOUT: Duration = Duration::from_secs(60);
/// 兩個方向都沒有 DATA 多久就取消。
pub const IDLE_TIMEOUT: Duration = Duration::from_secs(5 * 60);
/// 單一操作最長多久。
pub const TOTAL_TIMEOUT: Duration = Duration::from_secs(2 * 60 * 60);
/// 送出 EXIT（或自己先結束）之後，等對方也關閉最多多久。
pub const CLOSE_TIMEOUT: Duration = Duration::from_secs(5);

/// 錯誤碼（ERROR 訊息框與 HTTP 錯誤共用）。
pub mod codes {
    pub const BRANCH_CHOICE: &str = "branch_choice";
    pub const WAITING_BRANCH: &str = "waiting_branch";
    pub const BRANCH_MISMATCH: &str = "branch_mismatch";
    pub const UNSUPPORTED_VERSION: &str = "unsupported_version";
    pub const PROTOCOL_ERROR: &str = "protocol_error";
    pub const BUSY: &str = "busy";
    pub const NOT_SHARED: &str = "not_shared";
    pub const KERNEL_OFFLINE: &str = "kernel_offline";
    pub const UNSUPPORTED_PLATFORM: &str = "unsupported_platform";
}

/// 訊息的種類（第一個位元組）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Kind {
    Open = 1,
    Ready = 2,
    Data = 3,
    Eof = 4,
    Window = 5,
    Stderr = 6,
    Exit = 7,
    Cancel = 8,
    Error = 9,
}

impl Kind {
    fn of(byte: u8) -> Option<Self> {
        Some(match byte {
            1 => Self::Open,
            2 => Self::Ready,
            3 => Self::Data,
            4 => Self::Eof,
            5 => Self::Window,
            6 => Self::Stderr,
            7 => Self::Exit,
            8 => Self::Cancel,
            9 => Self::Error,
            _ => return None,
        })
    }
}

/// 允許的 git 服務。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Service {
    UploadPack,
    ReceivePack,
}

impl Service {
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "git-upload-pack" => Some(Self::UploadPack),
            "git-receive-pack" => Some(Self::ReceivePack),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::UploadPack => "git-upload-pack",
            Self::ReceivePack => "git-receive-pack",
        }
    }
}

/// B 轉給 A 時加上的來源（只當顯示資料，不據此授權）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Via {
    pub backend_id: String,
    pub name: String,
}

/// OPEN：連線後的第一則。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Open {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub branches: bool,
    pub v: u32,
    pub service: String,
    pub folder: String,
    #[serde(default)]
    pub git_protocol: Option<String>,
    /// 送出這則的那一端的接收窗口。
    pub window: u32,
    #[serde(default)]
    pub session: Option<String>,
    /// helper 送給 B 時帶：A 在 B 的伺服器清單裡的 ID。B 轉給 A 之前拿掉。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub via: Option<Via>,
}

/// OPEN 不合格的原因：照它回 ERROR。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rejection {
    pub code: &'static str,
    pub message: String,
}

impl Rejection {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn frame(&self) -> Frame {
        Frame::Error(Failure {
            code: self.code.to_string(),
            message: self.message.clone(),
        })
    }
}

impl Open {
    /// 檢查 OPEN，傳回服務。`server` 是否該有由收的那一端自己判斷（B 要有、A 不該有）。
    pub fn validate(&self) -> Result<Service, Rejection> {
        if self.v != VERSION {
            return Err(Rejection::new(
                codes::UNSUPPORTED_VERSION,
                "对方的版本不支持此共享协议，请先更新",
            ));
        }
        let protocol = |message: &str| Rejection::new(codes::PROTOCOL_ERROR, message);
        let service = Service::parse(&self.service).ok_or_else(|| protocol("不支持的服务"))?;
        if !valid_id(&self.folder) {
            return Err(protocol("共享文件夹的标识格式有误"));
        }
        if let Some(value) = &self.git_protocol {
            if !valid_git_protocol(value) {
                return Err(protocol("GIT_PROTOCOL 格式有误"));
            }
        }
        if self.window == 0 {
            return Err(protocol("接收窗口不能为 0"));
        }
        if let Some(server) = &self.server {
            if !valid_id(server) {
                return Err(protocol("服务器的标识格式有误"));
            }
        }
        Ok(service)
    }
}

/// 每則訊息的限制（READY 帶給對方參考）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Limits {
    pub chunk: u32,
    pub idle_ms: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            chunk: MAX_DATA as u32,
            idle_ms: IDLE_TIMEOUT.as_millis() as u64,
        }
    }
}

/// READY：已驗證、已快照、服務已啟動。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Ready {
    #[serde(flatten)]
    pub source: crate::pool::frame::BranchInfo,
    pub v: u32,
    pub stream: String,
    #[serde(default)]
    pub head: Option<String>,
    /// 送出這則的那一端（A）的接收窗口。
    pub window: u32,
    #[serde(default)]
    pub limits: Limits,
}

/// EXIT：服務結束（接收要等對帳與寫回之後才送）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Exit {
    pub code: i32,
    #[serde(default)]
    pub tx: Option<String>,
    #[serde(default)]
    pub state: Option<String>,
}

/// CANCEL：取消。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Cancel {
    pub reason: String,
}

/// ERROR：握手或執行失敗，送完即關閉。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Failure {
    pub code: String,
    pub message: String,
}

/// 一則訊息。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Frame {
    Open(Open),
    Ready(Ready),
    Data(Vec<u8>),
    Eof,
    Window(u32),
    Stderr(Vec<u8>),
    Exit(Exit),
    Cancel(Cancel),
    Error(Failure),
}

/// 解不開的訊息。
#[derive(Debug, PartialEq, Eq)]
pub enum FrameError {
    Empty,
    TooLarge(usize),
    UnknownKind(u8),
    BadLength(Kind, usize),
    BadJson(Kind, String),
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Empty => write!(f, "空的消息"),
            Self::TooLarge(n) => write!(f, "消息过大（{n} 字节）"),
            Self::UnknownKind(kind) => write!(f, "未知的消息种类 {kind}"),
            Self::BadLength(kind, n) => write!(f, "{kind:?} 的长度不对（{n} 字节）"),
            Self::BadJson(kind, error) => write!(f, "{kind:?} 的内容有误：{error}"),
        }
    }
}

impl std::error::Error for FrameError {}

impl Frame {
    pub fn kind(&self) -> Kind {
        match self {
            Self::Open(_) => Kind::Open,
            Self::Ready(_) => Kind::Ready,
            Self::Data(_) => Kind::Data,
            Self::Eof => Kind::Eof,
            Self::Window(_) => Kind::Window,
            Self::Stderr(_) => Kind::Stderr,
            Self::Exit(_) => Kind::Exit,
            Self::Cancel(_) => Kind::Cancel,
            Self::Error(_) => Kind::Error,
        }
    }

    /// 種類位元組加內容。
    pub fn encode(&self) -> Vec<u8> {
        fn json<T: Serialize>(out: &mut Vec<u8>, value: &T) {
            // 內容只有字串與數字，序列化不會失敗。
            let _ = serde_json::to_writer(out, value);
        }
        let mut out = vec![self.kind() as u8];
        match self {
            Self::Open(open) => json(&mut out, open),
            Self::Ready(ready) => json(&mut out, ready),
            Self::Data(bytes) | Self::Stderr(bytes) => out.extend_from_slice(bytes),
            Self::Eof => {}
            Self::Window(n) => out.extend_from_slice(&n.to_be_bytes()),
            Self::Exit(exit) => json(&mut out, exit),
            Self::Cancel(cancel) => json(&mut out, cancel),
            Self::Error(failure) => json(&mut out, failure),
        }
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, FrameError> {
        let (&first, body) = bytes.split_first().ok_or(FrameError::Empty)?;
        if bytes.len() > MAX_MESSAGE {
            return Err(FrameError::TooLarge(bytes.len()));
        }
        let kind = Kind::of(first).ok_or(FrameError::UnknownKind(first))?;
        fn parse<T: serde::de::DeserializeOwned>(kind: Kind, body: &[u8]) -> Result<T, FrameError> {
            serde_json::from_slice(body)
                .map_err(|error| FrameError::BadJson(kind, error.to_string()))
        }
        Ok(match kind {
            Kind::Open => Self::Open(parse(kind, body)?),
            Kind::Ready => Self::Ready(parse(kind, body)?),
            Kind::Data | Kind::Stderr => {
                if body.is_empty() || body.len() > MAX_DATA {
                    return Err(FrameError::BadLength(kind, body.len()));
                }
                if kind == Kind::Data {
                    Self::Data(body.to_vec())
                } else {
                    Self::Stderr(body.to_vec())
                }
            }
            Kind::Eof => {
                if !body.is_empty() {
                    return Err(FrameError::BadLength(kind, body.len()));
                }
                Self::Eof
            }
            Kind::Window => {
                let n: [u8; 4] = body
                    .try_into()
                    .map_err(|_| FrameError::BadLength(kind, body.len()))?;
                let n = u32::from_be_bytes(n);
                if n == 0 {
                    return Err(FrameError::BadLength(kind, 0));
                }
                Self::Window(n)
            }
            Kind::Exit => Self::Exit(parse(kind, body)?),
            Kind::Cancel => Self::Cancel(parse(kind, body)?),
            Kind::Error => Self::Error(parse(kind, body)?),
        })
    }

    pub fn cancel(reason: impl Into<String>) -> Self {
        Self::Cancel(Cancel {
            reason: reason.into(),
        })
    }

    pub fn error(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self::Error(Failure {
            code: code.into(),
            message: message.into(),
        })
    }
}

/// 把窗口限制在允許的範圍內（超出範圍改成最接近的邊界）。
pub fn clamp_window(window: u32) -> u32 {
    window.clamp(MIN_WINDOW, MAX_WINDOW)
}

/// 共享與伺服器的 ID：小寫、帶連字號的 UUID（36 字）。
pub fn valid_id(id: &str) -> bool {
    uuid::Uuid::parse_str(id).is_ok_and(|uuid| uuid.hyphenated().to_string() == id)
}

/// Git 40 字小寫十六進位物件 ID（SHA-1）。
pub fn valid_oid(oid: &str) -> bool {
    oid.len() == 40 && oid.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// `GIT_PROTOCOL` 的值：只允許英數與 `=:._-`，最多 64 字。
pub fn valid_git_protocol(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 64
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"=:._-".contains(&b))
}

fn invalid(error: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, error)
}

/// Unix stream 上讀一框：先讀 4 位元組的長度。在框與框之間碰到結尾時傳回 `None`；框讀到一半就結束是錯誤。
pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Option<Frame>> {
    read_packet(reader)
        .await?
        .map(|body| Frame::decode(&body).map_err(invalid))
        .transpose()
}

pub(super) async fn read_local_packet<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> io::Result<Option<Vec<u8>>> {
    read_packet(reader).await
}

async fn read_packet<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Option<Vec<u8>>> {
    let mut length = [0u8; 4];
    let mut got = 0;
    while got < length.len() {
        let n = reader.read(&mut length[got..]).await?;
        if n == 0 {
            if got == 0 {
                return Ok(None);
            }
            return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
        }
        got += n;
    }
    let length = u32::from_be_bytes(length) as usize;
    if length == 0 {
        return Err(invalid(FrameError::Empty));
    }
    if length > MAX_MESSAGE {
        return Err(invalid(FrameError::TooLarge(length)));
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body).await?;
    Ok(Some(body))
}

/// Unix stream 上寫一框（長度加內容），寫完 flush。
pub async fn write_frame<W: AsyncWrite + Unpin>(writer: &mut W, frame: &Frame) -> io::Result<()> {
    write_packet(writer, &frame.encode()).await
}

pub(super) async fn write_packet<W: AsyncWrite + Unpin>(
    writer: &mut W,
    body: &[u8],
) -> io::Result<()> {
    if body.is_empty() {
        return Err(invalid(FrameError::Empty));
    }
    if body.len() > MAX_MESSAGE {
        return Err(invalid(FrameError::TooLarge(body.len())));
    }
    let mut out = Vec::with_capacity(4 + body.len());
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(body);
    writer.write_all(&out).await?;
    writer.flush().await
}

#[cfg(test)]
mod tests {
    use super::*;

    const FOLDER: &str = "0b9d7c4e-5f1a-4c2b-9e3d-7a6b5c4d3e2f";

    fn open() -> Open {
        Open {
            branches: false,
            v: VERSION,
            service: "git-upload-pack".into(),
            folder: FOLDER.into(),
            git_protocol: Some("version=2".into()),
            window: DEFAULT_WINDOW,
            session: None,
            server: Some("6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b".into()),
            via: None,
        }
    }

    #[test]
    fn every_kind_round_trips() {
        let frames = [
            Frame::Open(open()),
            Frame::Ready(Ready {
                source: Default::default(),
                v: VERSION,
                stream: "s1".into(),
                head: None,
                window: MIN_WINDOW,
                limits: Limits::default(),
            }),
            Frame::Data(vec![0, 1, 2, 255]),
            Frame::Eof,
            Frame::Window(65536),
            Frame::Stderr(b"warning\n".to_vec()),
            Frame::Exit(Exit {
                code: 3,
                tx: Some("t1".into()),
                state: Some("recovery_required".into()),
            }),
            Frame::cancel("已取消"),
            Frame::error(codes::BUSY, "共享文件夹正忙，请稍后重试"),
        ];
        for frame in frames {
            let bytes = frame.encode();
            assert_eq!(bytes[0], frame.kind() as u8);
            assert_eq!(Frame::decode(&bytes).unwrap(), frame);
        }
    }

    #[test]
    fn open_uses_camel_case_and_omits_missing_server() {
        let mut value = open();
        value.server = None;
        let bytes = Frame::Open(value).encode();
        let json: serde_json::Value = serde_json::from_slice(&bytes[1..]).unwrap();
        assert_eq!(json["gitProtocol"], "version=2");
        assert!(json.get("server").is_none());
        assert!(json.get("via").is_none());
    }

    #[test]
    fn malformed_messages_are_refused() {
        assert_eq!(Frame::decode(&[]), Err(FrameError::Empty));
        assert_eq!(Frame::decode(&[42]), Err(FrameError::UnknownKind(42)));
        assert!(matches!(
            Frame::decode(&[Kind::Data as u8]),
            Err(FrameError::BadLength(Kind::Data, 0))
        ));
        let mut big = vec![Kind::Data as u8];
        big.resize(MAX_DATA + 2, 7);
        assert!(matches!(
            Frame::decode(&big),
            Err(FrameError::BadLength(Kind::Data, _))
        ));
        let mut huge = vec![Kind::Stderr as u8];
        huge.resize(MAX_MESSAGE + 1, 7);
        assert!(matches!(Frame::decode(&huge), Err(FrameError::TooLarge(_))));
        assert!(matches!(
            Frame::decode(&[Kind::Eof as u8, 0]),
            Err(FrameError::BadLength(Kind::Eof, 1))
        ));
        assert!(matches!(
            Frame::decode(&[Kind::Window as u8, 0, 0, 1]),
            Err(FrameError::BadLength(Kind::Window, 3))
        ));
        assert!(matches!(
            Frame::decode(&[Kind::Window as u8, 0, 0, 0, 0]),
            Err(FrameError::BadLength(Kind::Window, 0))
        ));
        assert!(matches!(
            Frame::decode(&[Kind::Exit as u8, b'{']),
            Err(FrameError::BadJson(Kind::Exit, _))
        ));
    }

    #[test]
    fn open_validation() {
        assert_eq!(open().validate(), Ok(Service::UploadPack));
        let mut receive = open();
        receive.service = "git-receive-pack".into();
        receive.git_protocol = None;
        assert_eq!(receive.validate(), Ok(Service::ReceivePack));

        let mut future = open();
        future.v = 2;
        assert_eq!(
            future.validate().unwrap_err().code,
            codes::UNSUPPORTED_VERSION
        );
        let refused = |change: fn(&mut Open)| {
            let mut value = open();
            change(&mut value);
            value.validate().unwrap_err().code
        };
        assert_eq!(
            refused(|o| o.service = "git-upload-archive".into()),
            codes::PROTOCOL_ERROR
        );
        assert_eq!(
            refused(|o| o.folder = FOLDER.to_uppercase()),
            codes::PROTOCOL_ERROR
        );
        assert_eq!(
            refused(|o| o.folder = "../../etc".into()),
            codes::PROTOCOL_ERROR
        );
        assert_eq!(
            refused(|o| o.git_protocol = Some("version=2;rm -rf".into())),
            codes::PROTOCOL_ERROR
        );
        assert_eq!(refused(|o| o.window = 0), codes::PROTOCOL_ERROR);
        assert_eq!(
            refused(|o| o.server = Some("pool-a".into())),
            codes::PROTOCOL_ERROR
        );
    }

    #[test]
    fn windows_are_clamped_to_the_allowed_range() {
        assert_eq!(clamp_window(1), MIN_WINDOW);
        assert_eq!(clamp_window(DEFAULT_WINDOW), DEFAULT_WINDOW);
        assert_eq!(clamp_window(u32::MAX), MAX_WINDOW);
    }

    #[test]
    fn git_protocol_values() {
        assert!(valid_git_protocol("version=2"));
        assert!(valid_git_protocol("version=2:object-format=sha1"));
        assert!(!valid_git_protocol(""));
        assert!(!valid_git_protocol("version=2 x"));
        assert!(!valid_git_protocol(&"v".repeat(65)));
    }

    #[tokio::test]
    async fn stream_framing_round_trips_and_detects_truncation() {
        let mut buffer = Vec::new();
        write_frame(&mut buffer, &Frame::Data(vec![9; 1000]))
            .await
            .unwrap();
        write_frame(&mut buffer, &Frame::Eof).await.unwrap();
        let mut reader = buffer.as_slice();
        assert_eq!(
            read_frame(&mut reader).await.unwrap(),
            Some(Frame::Data(vec![9; 1000]))
        );
        assert_eq!(read_frame(&mut reader).await.unwrap(), Some(Frame::Eof));
        assert_eq!(read_frame(&mut reader).await.unwrap(), None);

        let mut cut = buffer[..10].to_vec();
        let mut reader = cut.as_slice();
        assert!(read_frame(&mut reader).await.is_err());
        cut.clear();
        cut.extend_from_slice(&((MAX_MESSAGE as u32) + 1).to_be_bytes());
        let mut reader = cut.as_slice();
        assert_eq!(
            read_frame(&mut reader).await.unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncState {
    Active,
    PausedDetached,
    PausedRebase,
    PausedNoGit,
    #[default]
    Unknown,
    /// 之後的版本新增的狀態：不認得的一律當成暫停，不當成可以同步。`other` 只能標在最後一個值上。
    #[serde(other)]
    PausedOther,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchInfo {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "unknown")]
    pub sync_state: SyncState,
}
fn unknown(state: &SyncState) -> bool {
    *state == SyncState::Unknown
}

#[test]
fn legacy_open_and_distinct_source_states() {
    let open: Open =
        serde_json::from_str(r#"{"v":1,"folder":"s","service":"git-upload-pack","window":65536}"#)
            .unwrap();
    assert!(!open.branches);
    let mut states = Vec::new();
    for json in [
        r#"{}"#,
        r#"{"branch":"main","versioned":false,"syncState":"active"}"#,
        r#"{"branch":"main","versioned":true,"syncState":"active"}"#,
        r#"{"versioned":true,"syncState":"paused_detached"}"#,
        r#"{"versioned":true,"syncState":"paused_rebase"}"#,
    ] {
        let source: BranchInfo = serde_json::from_str(json).unwrap();
        assert!(!states.contains(&source));
        assert_eq!(
            serde_json::to_value(&source).unwrap(),
            serde_json::from_str::<serde_json::Value>(json).unwrap()
        );
        states.push(source);
    }
}
