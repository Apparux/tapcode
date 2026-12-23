//! 只用本機 Tailscale CLI 判斷 Serve 路由；不連線驗證 ACL、憑證或其他節點。
use serde::{de::IgnoredAny, Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    ffi::OsStr,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    process::Command,
};

const SYSTEM_PATH: &str = "/usr/bin:/bin:/usr/sbin:/sbin";
const REAP_TIMEOUT: Duration = Duration::from_millis(250);
const TIMEOUT: Duration = Duration::from_secs(3);
const OUTPUT_LIMIT: usize = 1024 * 1024;
// v1.38.0 已有唯讀的 serve status --json，且輸出 ipn.ServeConfig。
const MIN_SERVE_VERSION: (u16, u16, u16) = (1, 38, 0);
// v1.52 改用 `serve --bg <target>` 的語法。
const MIN_BG_VERSION: (u16, u16, u16) = (1, 52, 0);
const APP_CLI: &str = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
// 遷移期保留：舊獨立服務管理器預設監聽 3199 埠，Funnel 指向本機 3199 時仍須標為衝突提醒。
const LEGACY_MANAGER_PORT: u16 = 3199;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TailnetState {
    NotInstalled,
    NotLoggedIn,
    NotRunning,
    NoServe,
    Private,
    Unverified,
    Conflict,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TailnetGuidance {
    pub state: TailnetState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub private_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub serve_example: Option<String>,
}

impl TailnetGuidance {
    fn reason(state: TailnetState, reason: &'static str) -> Self {
        Self {
            state,
            private_url: None,
            reason: Some(reason),
            cli_version: None,
            serve_example: None,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
enum Finding {
    NoServe,
    Format,
    OldCli,
    NoDnsName,
    NotHttps,
    Temporary,
    Hostname,
    Wildcard,
    CustomPath,
    OtherTarget,
    PublicCore,
    UnknownFunnel,
    Ambiguous,
}

impl Finding {
    fn guidance(self) -> TailnetGuidance {
        use TailnetState::*;
        let (state, text) = match self {
            Self::NoServe => (NoServe, "尚未配置 Tailscale Serve"),
            Self::Format => (Unverified, "无法识别 Tailscale 的输出格式"),
            Self::OldCli => (Unverified, "此 Tailscale 版本不支持读取 Serve 配置"),
            Self::NoDnsName => (Unverified, "未能确认本机的 Tailscale HTTPS 名称"),
            Self::NotHttps => (Unverified, "Tailscale Serve 未提供本机的 HTTPS 入口"),
            Self::Temporary => (
                Unverified,
                "Tailscale Serve 为临时配置，命令结束后网址将失效，请使用 --bg",
            ),
            Self::Hostname => (
                Unverified,
                "Tailscale Serve 使用主机名作为代理目标，无法确认是否指向执行内核",
            ),
            Self::Wildcard => (
                Unverified,
                "执行内核监听所有网卡，无法确认 Tailscale Serve 指向的地址",
            ),
            Self::CustomPath => (
                Unverified,
                "Tailscale Serve 使用自定义路径，无法确认整个入口指向执行内核",
            ),
            Self::OtherTarget => (Conflict, "Tailscale Serve 未指向执行内核的实际监听地址"),
            Self::PublicCore => (Conflict, "Tailscale Funnel 已将执行内核开放至公网"),
            Self::UnknownFunnel => (
                Conflict,
                "无法确认 Tailscale Funnel 的公开入口是否指向执行内核",
            ),
            Self::Ambiguous => (
                Conflict,
                "同一 Tailscale Serve 入口存在多组配置，无法确认路由",
            ),
        };
        TailnetGuidance::reason(state, text)
    }
}

/// `core_listen` 只傳實際已綁定的執行內核位址。舊 `TAP_CODE_APP_LISTEN`
/// 仍由 Core 的同一組 `/api/v1` router 提供服務，因此目前也算 Core（含成功綁定的迴環副本）。
/// 可直接 `await`；每條 CLI 限 3 秒，結束後最多再等 250 毫秒回收。檔案與帳號查詢在 blocking
/// 執行緒上；由呼叫端決定快取與合併請求。僅驗本機設定，不驗證 TLS、ACL 或其他裝置的連線。
pub async fn probe(core_listen: &[SocketAddr]) -> TailnetGuidance {
    let located = tokio::task::spawn_blocking(|| {
        let program = find_cli(
            std::env::var_os("PATH").as_deref(),
            cfg!(target_os = "macos").then(|| Path::new(APP_CLI)),
        );
        (program, cli_home())
    })
    .await;
    let Ok((program, home)) = located else {
        return ReadError::Failed.guidance();
    };
    probe_with(program.as_deref(), core_listen, TIMEOUT, home.as_deref()).await
}

#[cfg(target_os = "macos")]
fn cli_home() -> Option<PathBuf> {
    use std::{ffi::CStr, os::unix::ffi::OsStrExt, ptr};
    let mut buffer = vec![0; 4096];
    loop {
        let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
        let mut result = ptr::null_mut();
        // SAFETY: entry 與 buffer 都由呼叫端配置，getpwuid_r 成功後才讀取資料。
        let code = unsafe {
            libc::getpwuid_r(
                libc::geteuid(),
                entry.as_mut_ptr(),
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut result,
            )
        };
        if code == libc::ERANGE && buffer.len() < 1 << 20 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if code != 0 || result.is_null() {
            return None;
        }
        // SAFETY: 成功時 result 指向已初始化的 entry，pw_dir 指向 buffer 內的 C 字串。
        let dir = unsafe { (*result).pw_dir };
        if dir.is_null() {
            return None;
        }
        let home = PathBuf::from(OsStr::from_bytes(unsafe { CStr::from_ptr(dir) }.to_bytes()));
        return home.is_absolute().then_some(home);
    }
}

#[cfg(not(target_os = "macos"))]
fn cli_home() -> Option<PathBuf> {
    None
}

fn find_cli(path: Option<&OsStr>, app_cli: Option<&Path>) -> Option<PathBuf> {
    let path = path
        .into_iter()
        .flat_map(std::env::split_paths)
        // 不從服務的工作目錄挑執行檔。
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join("tailscale"))
        .chain(app_cli.map(Path::to_path_buf));
    path.into_iter().find(|candidate| {
        let Ok(meta) = candidate.metadata() else {
            return false;
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            meta.is_file() && meta.permissions().mode() & 0o111 != 0
        }
        #[cfg(not(unix))]
        {
            meta.is_file()
        }
    })
}

#[derive(Clone, Copy)]
enum ReadCommand {
    Version,
    Status,
    StatusWithPeers,
    ServeStatus,
}

impl ReadCommand {
    fn args(self) -> &'static [&'static str] {
        match self {
            Self::Version => &["version"],
            Self::Status => &["status", "--json", "--peers=false"],
            Self::StatusWithPeers => &["status", "--json"],
            Self::ServeStatus => &["serve", "status", "--json"],
        }
    }

    fn output_limit(self) -> usize {
        match self {
            Self::StatusWithPeers => 2 * OUTPUT_LIMIT,
            _ => OUTPUT_LIMIT,
        }
    }
}

#[derive(Debug)]
enum ReadError {
    Io(io::Error),
    Permission,
    NotRunning,
    Timeout,
    TooLarge,
    Failed,
}

impl From<io::Error> for ReadError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl ReadError {
    fn guidance(self) -> TailnetGuidance {
        let text = match self {
            Self::Io(error) if error.kind() == io::ErrorKind::NotFound => {
                return TailnetGuidance::reason(
                    TailnetState::NotInstalled,
                    "未找到 Tailscale 命令",
                );
            }
            Self::Io(error) if error.kind() == io::ErrorKind::PermissionDenied => {
                "没有权限读取本机 Tailscale 状态"
            }
            Self::NotRunning => return not_running("本机 Tailscale 尚未运行"),
            Self::Permission => "没有权限读取本机 Tailscale 状态",
            Self::Timeout => "读取 Tailscale 状态超时",
            Self::TooLarge => "Tailscale 输出超过读取上限",
            Self::Io(_) | Self::Failed => "无法读取本机 Tailscale 状态",
        };
        TailnetGuidance::reason(TailnetState::Unverified, text)
    }
}

async fn read_command(
    program: &Path,
    command: ReadCommand,
    timeout: Duration,
    home: Option<&Path>,
) -> Result<Vec<u8>, ReadError> {
    let mut cmd = Command::new(program);
    cmd.args(command.args())
        .env_clear()
        .env("LC_ALL", "C")
        .env("PATH", SYSTEM_PATH)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    // App 內的執行檔需要這個明確的 CLI 開關，避免開啟圖形介面。
    if cfg!(target_os = "macos") {
        cmd.env("TAILSCALE_BE_CLI", "1");
    }
    if let Some(home) = home {
        cmd.env("HOME", home);
    }
    #[cfg(windows)]
    {
        for key in [
            "SystemRoot",
            "WINDIR",
            "USERPROFILE",
            "LOCALAPPDATA",
            "APPDATA",
            "ProgramData",
            "PATHEXT",
            "TEMP",
            "TMP",
        ] {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        // CREATE_NO_WINDOW：避免桌面服務呼叫 tailscale.exe 時閃出黑色主控台視窗。
        cmd.creation_flags(0x0800_0000);
    }
    let mut child = cmd.spawn()?;
    let stdout = child.stdout.take().expect("stdout piped");
    let stderr = child.stderr.take().expect("stderr piped");
    let limit = command.output_limit();
    let result = tokio::time::timeout(timeout, async {
        let ((out, err), status) =
            tokio::try_join!(read_pipes_capped(stdout, stderr, limit), async {
                child.wait().await.map_err(ReadError::from)
            })?;
        if !status.success() {
            return Err(command_failure(&err));
        }
        Ok(out)
    })
    .await
    .unwrap_or(Err(ReadError::Timeout));
    if result.is_err() {
        // 上限或逾時會先停止讀取，結束並回收自己的子程序。
        let _ = tokio::time::timeout(REAP_TIMEOUT, child.kill()).await;
    }
    result
}

fn command_failure(stderr: &[u8]) -> ReadError {
    // 權限錯誤優先。只使用上游固定片段分類，不記錄或回傳原始輸出。
    let stderr = String::from_utf8_lossy(stderr).to_ascii_lowercase();
    if [
        "permission denied",
        "access denied",
        "operation not permitted",
        "403 forbidden",
        "not an operator",
        "must be root",
    ]
    .iter()
    .any(|text| stderr.contains(text))
    {
        ReadError::Permission
    } else if [
        "it doesn't appear to be running",
        "is tailscale running?",
        "is the tailscale service running?",
        "no tailscaled process found",
    ]
    .iter()
    .any(|text| stderr.contains(text))
    {
        ReadError::NotRunning
    } else {
        ReadError::Failed
    }
}

fn not_running(reason: &'static str) -> TailnetGuidance {
    TailnetGuidance::reason(TailnetState::NotRunning, reason)
}

#[cfg(test)]
async fn read_pipes(
    out: impl AsyncRead + Unpin,
    err: impl AsyncRead + Unpin,
) -> Result<(Vec<u8>, Vec<u8>), ReadError> {
    read_pipes_capped(out, err, OUTPUT_LIMIT).await
}

async fn read_pipes_capped(
    mut out: impl AsyncRead + Unpin,
    mut err: impl AsyncRead + Unpin,
    limit: usize,
) -> Result<(Vec<u8>, Vec<u8>), ReadError> {
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let (mut out_open, mut err_open) = (true, true);
    let (mut out_buf, mut err_buf) = ([0; 8192], [0; 8192]);
    let mut remaining = limit;
    while out_open || err_open {
        let (bytes, dest, open) = tokio::select! {
            n = out.read(&mut out_buf), if out_open => (&out_buf[..n?], &mut stdout, &mut out_open),
            n = err.read(&mut err_buf), if err_open => (&err_buf[..n?], &mut stderr, &mut err_open),
        };
        *open = !bytes.is_empty();
        remaining = remaining
            .checked_sub(bytes.len())
            .ok_or(ReadError::TooLarge)?;
        dest.extend_from_slice(bytes);
    }
    Ok((stdout, stderr))
}

type Version = (u16, u16, u16);

fn version(line: &str) -> Option<Version> {
    let base = line.trim().split(['-', '+']).next()?;
    let mut parts = base.split('.');
    let mut number = || {
        let part = parts.next()?;
        part.bytes()
            .all(|b| b.is_ascii_digit())
            .then(|| part.parse().ok())
            .flatten()
    };
    let release = (number()?, number()?, number()?);
    parts.next().is_none().then_some(release)
}

// v1.106.3 ipnstate.Status / PeerStatus。Serde 跳過 Peer、User、AuthURL 等欄位，不建立整份 JSON 樹。
#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct LocalStatus {
    backend_state: String,
    version: Option<String>,
    #[serde(rename = "Self")]
    own: Option<Object<LocalNode>>,
}

#[derive(Deserialize)]
struct LocalNode {
    #[serde(rename = "DNSName")]
    dns_name: Option<String>,
}

// v1.106.3 ipn.ServeConfig 的本機投影。辨識 Foreground 中的覆蓋與 Funnel；Services 不是本機節點網址。
// 未知的設定鍵一律保守拒絕，避免新版本增加另一種公開或路由模式時誤報私有。
#[derive(Default, Deserialize)]
#[serde(default, rename_all = "PascalCase", deny_unknown_fields)]
struct ServeConfig {
    #[serde(rename = "TCP")]
    tcp: Option<BTreeMap<u16, Object<TcpHandler>>>,
    web: Option<BTreeMap<String, Object<WebHandler>>>,
    allow_funnel: Option<BTreeMap<String, bool>>,
    foreground: Option<BTreeMap<String, Object<ServeConfig>>>,
    services: Option<BTreeMap<String, IgnoredAny>>,
}

// 降級辨識壞掉的 ServeConfig 時，只讀與公開入口相關的欄位。
#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct FunnelFlags {
    allow_funnel: Option<BTreeMap<String, serde_json::Value>>,
    foreground: Option<BTreeMap<String, Object<FunnelFlags>>>,
}

impl FunnelFlags {
    fn has_public(&self) -> bool {
        self.allow_funnel
            .iter()
            .flat_map(BTreeMap::values)
            .any(|public| public.as_bool() == Some(true))
            || self
                .foreground
                .iter()
                .flat_map(BTreeMap::values)
                .any(|scope| scope.0.has_public())
    }
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "PascalCase", deny_unknown_fields)]
struct TcpHandler {
    #[serde(rename = "HTTPS")]
    https: bool,
    #[serde(rename = "HTTP")]
    http: bool,
    #[serde(rename = "TCPForward")]
    tcp_forward: String,
    #[serde(rename = "TerminateTLS")]
    terminate_tls: String,
    proxy_protocol: u8,
}

impl TcpHandler {
    fn is_https(&self) -> bool {
        self.https
            && !self.http
            && self.tcp_forward.is_empty()
            && self.terminate_tls.is_empty()
            && self.proxy_protocol == 0
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase", deny_unknown_fields)]
struct WebHandler {
    handlers: Option<BTreeMap<String, Object<HttpHandler>>>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "PascalCase", deny_unknown_fields)]
struct HttpHandler {
    proxy: String,
    path: String,
    text: String,
    redirect: String,
    #[serde(rename = "AcceptAppCaps")]
    _accept_app_caps: Option<IgnoredAny>,
}

async fn probe_with(
    program: Option<&Path>,
    core: &[SocketAddr],
    timeout: Duration,
    home: Option<&Path>,
) -> TailnetGuidance {
    let Some(program) = program else {
        return TailnetGuidance::reason(TailnetState::NotInstalled, "未找到 Tailscale 命令");
    };
    let output = match read_command(program, ReadCommand::Version, timeout, home).await {
        Ok(output) => output,
        Err(error) => return error.guidance(),
    };
    let cli = std::str::from_utf8(&output)
        .ok()
        .and_then(|text| text.lines().next())
        .and_then(version);
    let mut guidance = diagnose(program, cli, core, timeout, home)
        .await
        .unwrap_or_else(ReadError::guidance);
    // 只回正規化的版本號，避免把版本輸出中的任意字串帶給頁面。
    guidance.cli_version = cli.map(|(major, minor, patch)| format!("{major}.{minor}.{patch}"));
    guidance
}

async fn diagnose(
    program: &Path,
    cli_version: Option<Version>,
    core: &[SocketAddr],
    timeout: Duration,
    home: Option<&Path>,
) -> Result<TailnetGuidance, ReadError> {
    let status = {
        let output = read_command(program, ReadCommand::Status, timeout, home).await?;
        let Ok(Object(status)) = serde_json::from_slice::<Object<LocalStatus>>(&output) else {
            return Ok(Finding::Format.guidance());
        };
        status
    };
    match status.backend_state.as_str() {
        "Running" => (),
        "NeedsLogin" => {
            return Ok(TailnetGuidance::reason(
                TailnetState::NotLoggedIn,
                "本机尚未登录 Tailscale",
            ))
        }
        "NeedsMachineAuth" => {
            return Ok(TailnetGuidance::reason(
                TailnetState::NotLoggedIn,
                "本机尚未获得 Tailscale 网络管理员批准",
            ))
        }
        "Starting" => return Ok(not_running("本机 Tailscale 正在启动")),
        "NoState" | "Stopped" => return Ok(not_running("本机 Tailscale 尚未运行")),
        _ => return Ok(Finding::Format.guidance()),
    }
    let Some(cli_version) = cli_version else {
        return Ok(Finding::Format.guidance());
    };
    if cli_version < MIN_SERVE_VERSION {
        return Ok(Finding::OldCli.guidance());
    }
    // 舊 CLI 會在重新序列化 ServeConfig 時捨棄新版 daemon 加上的欄位。
    if status
        .version
        .as_deref()
        .and_then(version)
        .is_some_and(|daemon| daemon > cli_version)
    {
        return Ok(TailnetGuidance::reason(
            TailnetState::Unverified,
            "Tailscale 命令版本低于本机服务，无法确认完整配置",
        ));
    }
    let serve = read_command(program, ReadCommand::ServeStatus, timeout, home).await?;
    // 上游沒有設定時會輸出 JSON null；其他非物件形狀不可視為空設定。
    let config = match serde_json::from_slice::<Option<Object<ServeConfig>>>(&serve) {
        Ok(config) => config,
        // 型別不符時仍先辨識確定開啟的 Funnel，避免遮蔽無法核對的公開入口。
        Err(_)
            if serde_json::from_slice::<Object<FunnelFlags>>(&serve)
                .is_ok_and(|flags| flags.0.has_public()) =>
        {
            return Ok(Finding::UnknownFunnel.guidance())
        }
        Err(_) => return Ok(Finding::Format.guidance()),
    };
    let node = status
        .own
        .and_then(|node| dns_name(node.0.dns_name.as_deref()?));
    let mut guidance = inspect(
        config.map(|config| config.0).unwrap_or_default(),
        node.as_deref(),
        core,
    );
    if guidance.state == TailnetState::NoServe && node.is_some() && cli_version >= MIN_BG_VERSION {
        guidance.serve_example = core
            .iter()
            .filter(|target| target.ip().is_loopback() && target.port() != 0)
            .min()
            .map(|target| format!("tailscale serve --bg http://{target}"));
    }
    Ok(guidance)
}

// 只接受 Go 結構輸出的物件形狀；避免 Serde 將陣列當成按位置排列的結構欄位。
fn object<'de, D: serde::Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<T, D::Error> {
    struct Object<T>(std::marker::PhantomData<T>);
    impl<'de, T: Deserialize<'de>> serde::de::Visitor<'de> for Object<T> {
        type Value = T;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a JSON object")
        }
        fn visit_map<M: serde::de::MapAccess<'de>>(self, map: M) -> Result<T, M::Error> {
            T::deserialize(serde::de::value::MapAccessDeserializer::new(map))
        }
    }
    deserializer.deserialize_map(Object(std::marker::PhantomData))
}

struct Object<T>(T);
impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        object(deserializer).map(Self)
    }
}

fn dns_name(name: &str) -> Option<String> {
    let name = name.strip_suffix('.').unwrap_or(name).to_ascii_lowercase();
    let prefix = name.strip_suffix(".ts.net")?;
    // 只接受本機節點的完整名稱，不用 MagicDNS 尾碼與顯示名稱拼出地址。
    (name.len() <= 253
        && prefix.contains('.')
        && name.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        }))
    .then_some(name)
}

fn authority(value: &str) -> Option<(String, u16)> {
    let (host, port) = value.rsplit_once(':')?;
    Some((
        dns_name(host)?,
        port.parse::<u16>().ok().filter(|p| *p != 0)?,
    ))
}

#[derive(Clone, Copy)]
enum Target {
    Address(SocketAddr),
    Hostname(u16),
    Unknown,
}

// Funnel 即使改寫路徑或使用 TLS，仍可能連到同一個 Core。一般 Serve 驗證另限制 HTTP 根路徑。
fn target(value: &str, tcp: bool) -> Target {
    if !tcp {
        if let Ok(port) = value.parse::<u16>() {
            return if port == 0 {
                Target::Unknown
            } else {
                Target::Address(SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port))
            };
        }
    }
    let (scheme, rest) = value
        .split_once("://")
        .unwrap_or((if tcp { "tcp" } else { "http" }, value));
    let default_port = match (tcp, scheme) {
        (true, "tcp") => None,
        (false, "http") => Some(80),
        (false, "https" | "https+insecure") => Some(443),
        _ => return Target::Unknown,
    };
    let authority = if tcp {
        rest
    } else {
        rest.split(['/', '?', '#']).next().unwrap_or_default()
    };
    if let Ok(addr) = authority.parse::<SocketAddr>() {
        return if addr.port() == 0 {
            Target::Unknown
        } else {
            Target::Address(addr)
        };
    }
    let (host, port) = if authority.ends_with(']') {
        (authority, default_port)
    } else if let Some((host, port)) = authority.rsplit_once(':') {
        (host, port.parse::<u16>().ok())
    } else {
        (authority, default_port)
    };
    let Some(port) = port.filter(|port| *port != 0) else {
        return Target::Unknown;
    };
    let ip = host
        .strip_prefix('[')
        .and_then(|host| host.strip_suffix(']'))
        .unwrap_or(host);
    if let Ok(ip) = ip.parse::<IpAddr>() {
        return Target::Address(SocketAddr::new(ip, port));
    }
    let host = host.strip_suffix('.').unwrap_or(host);
    if !host.is_empty()
        && host.split('.').all(|label| {
            !label.is_empty()
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
    {
        Target::Hostname(port)
    } else {
        Target::Unknown
    }
}

fn listener_could_match(addr: SocketAddr, listeners: &[SocketAddr]) -> bool {
    listeners.iter().any(|listen| {
        listen.port() == addr.port()
            && (listen.ip().to_canonical() == addr.ip().to_canonical()
                || addr.ip().is_unspecified()
                || match listen.ip() {
                    IpAddr::V4(ip) => ip.is_unspecified() && addr.ip().to_canonical().is_ipv4(),
                    // IPv6 萬用監聽可能接受 IPv4；不推測作業系統的 IPV6_V6ONLY。
                    IpAddr::V6(ip) => ip.is_unspecified(),
                })
    })
}

impl HttpHandler {
    fn is_only_proxy(&self) -> bool {
        !self.proxy.is_empty()
            && self.path.is_empty()
            && self.text.is_empty()
            && self.redirect.is_empty()
    }
}

#[derive(Default)]
struct Port<'a> {
    public: bool,
    tcp: Vec<(usize, &'a TcpHandler)>,
    web: Vec<(usize, String, &'a WebHandler)>,
}

impl Port<'_> {
    // 不猜測前景覆蓋順序：該公開端口在任何範圍的候選目的地都要能排除 Core。
    fn funnel_conflict(&self, core: &[SocketAddr]) -> Option<Finding> {
        let mut known = false;
        let mut unknown = false;
        let mut address = |destination| {
            known = true;
            match destination {
                Target::Address(addr)
                    if listener_could_match(addr, core) && !addr.ip().is_unspecified() =>
                {
                    Some(Finding::PublicCore)
                }
                Target::Address(addr)
                    if addr.port() == LEGACY_MANAGER_PORT
                        && addr.ip().to_canonical().is_loopback() =>
                {
                    Some(Finding::UnknownFunnel)
                }
                Target::Address(addr) if !addr.ip().is_unspecified() => None,
                Target::Address(_) | Target::Hostname(_) | Target::Unknown => {
                    Some(Finding::UnknownFunnel)
                }
            }
        };
        for (_, tcp) in &self.tcp {
            if !tcp.tcp_forward.is_empty() {
                match address(target(&tcp.tcp_forward, true)) {
                    Some(problem @ Finding::PublicCore) => return Some(problem),
                    Some(_) => unknown = true,
                    None => (),
                }
            }
        }
        let mut static_content = false;
        for (_, _, web) in &self.web {
            let Some(handlers) = web
                .handlers
                .as_ref()
                .filter(|handlers| !handlers.is_empty())
            else {
                unknown = true;
                continue;
            };
            for handler in handlers.values() {
                let handler = &handler.0;
                if handler.is_only_proxy() {
                    match address(target(&handler.proxy, false)) {
                        Some(problem @ Finding::PublicCore) => return Some(problem),
                        Some(_) => unknown = true,
                        None => (),
                    }
                } else if handler.proxy.is_empty()
                    && handler.redirect.is_empty()
                    && (handler.path.is_empty() != handler.text.is_empty())
                {
                    static_content = true;
                } else {
                    unknown = true;
                }
            }
        }
        (unknown || !(known || static_content)).then_some(Finding::UnknownFunnel)
    }
}

fn private_target(handler: &HttpHandler, core: &[SocketAddr]) -> Result<(), Finding> {
    if !handler.is_only_proxy() {
        return Err(Finding::OtherTarget);
    }
    let value = &handler.proxy;
    let raw = value.strip_prefix("http://").unwrap_or(value);
    let raw = raw.strip_suffix('/').unwrap_or(raw);
    // 只認 IP 加明確端口（或 tailscaled 的純端口簡寫），不把 URL 解析器的預設端口當成已核實。
    let exact = raw
        .parse::<SocketAddr>()
        .ok()
        .or_else(|| {
            value
                .parse::<u16>()
                .ok()
                .map(|port| SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port))
        })
        .filter(|addr| addr.port() != 0);
    if let Some(addr) = exact {
        if !addr.ip().is_unspecified() && core.contains(&addr) {
            return Ok(());
        }
        if listener_could_match(addr, core) {
            return Err(Finding::Wildcard);
        }
    }
    match target(value, false) {
        Target::Hostname(port) if core.iter().any(|addr| addr.port() == port) => {
            Err(Finding::Hostname)
        }
        _ => Err(Finding::OtherTarget),
    }
}

fn inspect(config: ServeConfig, own: Option<&str>, core: &[SocketAddr]) -> TailnetGuidance {
    let mut ports = BTreeMap::<u16, Port<'_>>::new();
    let mut finding = Finding::NoServe;
    let mut malformed = false;
    let mut unknown_funnel = false;
    for (index, scope) in std::iter::once(&config)
        .chain(
            config
                .foreground
                .iter()
                .flat_map(BTreeMap::values)
                .map(|scope| &scope.0),
        )
        .enumerate()
    {
        malformed |= index != 0
            && scope
                .foreground
                .as_ref()
                .is_some_and(|entries| !entries.is_empty());
        for (entry, &public) in scope.allow_funnel.iter().flatten() {
            if public {
                if let Some((_, port)) = authority(entry) {
                    ports.entry(port).or_default().public = true;
                } else {
                    unknown_funnel = true;
                }
            }
        }
        for (&port, tcp) in scope.tcp.iter().flatten() {
            malformed |= port == 0;
            ports.entry(port).or_default().tcp.push((index, &tcp.0));
        }
        for (entry, web) in scope.web.iter().flatten() {
            if let Some((host, port)) = authority(entry) {
                ports
                    .entry(port)
                    .or_default()
                    .web
                    .push((index, host, &web.0));
            } else {
                malformed = true;
            }
        }
        // 服務名稱不是本機節點入口；也不能拿來當成「沒有設定」。
        if scope
            .services
            .as_ref()
            .is_some_and(|services| !services.is_empty())
        {
            finding = Finding::NotHttps;
        }
    }
    for scope in ports.values().filter(|scope| scope.public) {
        match scope.funnel_conflict(core) {
            Some(problem @ Finding::PublicCore) => return problem.guidance(),
            Some(_) => unknown_funnel = true,
            None => (),
        }
    }
    if unknown_funnel || (malformed && ports.values().any(|scope| scope.public)) {
        return Finding::UnknownFunnel.guidance();
    }
    if malformed {
        return Finding::Format.guidance();
    }
    let mut private = None;
    for (port, scope) in ports {
        finding = finding.max(Finding::NotHttps);
        if scope.public {
            continue;
        }
        if own.is_none() && !scope.web.is_empty() {
            return Finding::NoDnsName.guidance();
        }
        let mut web = scope
            .web
            .iter()
            .filter(|(_, host, _)| own == Some(host.as_str()));
        let Some((persistent, _, web_handler)) = web.next() else {
            continue;
        };
        let result = if web.next().is_some() || scope.tcp.len() > 1 {
            Err(Finding::Ambiguous)
        } else if !scope
            .tcp
            .first()
            .is_some_and(|(background, tcp)| background == persistent && tcp.is_https())
        {
            Err(Finding::NotHttps)
        } else if let Some(handlers) = &web_handler.handlers {
            if handlers.keys().any(|mount| mount != "/") {
                Err(Finding::CustomPath)
            } else if let Some(handler) = handlers.get("/") {
                private_target(&handler.0, core)
            } else {
                Err(Finding::NotHttps)
            }
        } else {
            Err(Finding::NotHttps)
        };
        match result {
            Ok(()) if *persistent == 0 => {
                if private.is_none() || port == 443 {
                    private = Some(port);
                }
            }
            Ok(()) => finding = finding.max(Finding::Temporary),
            Err(problem) => finding = finding.max(problem),
        }
    }
    if let (Some(host), Some(port)) = (own, private) {
        let url = if port == 443 {
            format!("https://{host}")
        } else {
            format!("https://{host}:{port}")
        };
        TailnetGuidance {
            state: TailnetState::Private,
            private_url: Some(url),
            reason: None,
            cli_version: None,
            serve_example: None,
        }
    } else {
        finding.guidance()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::{fs, os::unix::fs::PermissionsExt};

    const HOST: &str = "fixture.test-tailnet.ts.net";
    const CORE: &str = "127.0.0.1:3001";
    const LEGACY_3199: &str = "127.0.0.1:3199";
    const VERSION: &str = "1.106.3";
    const STATUS_CALLS: &str = "version\nstatus --json --peers=false\n";
    const CALLS: &str = "version\nstatus --json --peers=false\nserve status --json\n";

    fn status() -> Value {
        json!({"Version":"1.106.3-t012345678-g012345678","BackendState":"Running",
            "Self":{"DNSName":format!("{HOST}."), "HostName":"fixture"},
            "CurrentTailnet":{"Name":"fixture","MagicDNSSuffix":"test-tailnet.ts.net"},
            "Peer":{"synthetic":{"DNSName":"peer.test-tailnet.ts.net."}}, "User":{"33":{"LoginName":"test@example.invalid"}}})
    }

    fn config(port: u16, path: &str, proxy: &str) -> Value {
        json!({"TCP":{ port.to_string():{"HTTPS":true}},
            "Web":{format!("{HOST}:{port}"):{"Handlers":{path:{"Proxy":proxy}}}}})
    }

    struct FakeCli(tempfile::TempDir);

    impl FakeCli {
        fn new(version: &str, status: &str, serve: &str) -> Self {
            let fake = Self(tempfile::tempdir().unwrap());
            for (name, value) in [("version", version), ("status", status), ("serve", serve)] {
                fs::write(fake.0.path().join(name), format!("{value}\n")).unwrap();
            }
            let dir = fake.0.path().to_str().unwrap().replace('\'', "'\\''");
            fake.install(&format!(
                r#"#!/bin/sh
[ -z "${{HOME+x}}${{TS_SOCKET+x}}${{TAILSCALE_AUTHKEY+x}}" ] || exit 91
[ "$LC_ALL" = C ] && [ "$PATH" = "{SYSTEM_PATH}" ] || exit 92
printf '%s\n' "$*" >> '{dir}/calls'
case "$#:$*" in
  '1:version') exec /bin/cat '{dir}/version';;
  '3:status --json --peers=false') exec /bin/cat '{dir}/status';;
  '3:serve status --json') exec /bin/cat '{dir}/serve';;
  *) exit 99;;
esac
"#
            ));
            fake
        }

        fn install(&self, script: &str) {
            let program = self.0.path().join("tailscale");
            let script = script.strip_prefix("#!/bin/sh\n").unwrap();
            fs::write(
                &program,
                format!("#!/bin/sh\n[ \"$#:$*\" = '1:__warm' ] && exit 0\n{script}"),
            )
            .unwrap();
            fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
            let deadline = std::time::Instant::now() + Duration::from_secs(30);
            loop {
                match std::process::Command::new(&program).arg("__warm").status() {
                    Ok(status) => {
                        assert!(status.success());
                        break;
                    }
                    Err(error)
                        if error.kind() == io::ErrorKind::ExecutableFileBusy
                            && std::time::Instant::now() < deadline =>
                    {
                        std::thread::sleep(Duration::from_millis(10))
                    }
                    Err(error) => panic!("fake CLI: {error}"),
                }
            }
        }

        async fn probe(&self) -> TailnetGuidance {
            self.probe_at(&[CORE.parse().unwrap()], TIMEOUT).await
        }

        async fn probe_at(&self, core: &[SocketAddr], timeout: Duration) -> TailnetGuidance {
            let program = find_cli(Some(self.0.path().as_os_str()), None).unwrap();
            probe_with(Some(&program), core, timeout, None).await
        }

        fn calls(&self) -> String {
            fs::read_to_string(self.0.path().join("calls")).unwrap()
        }
    }

    fn expect(guidance: TailnetGuidance, state: TailnetState, reason: &str) {
        assert_eq!(guidance.state, state);
        assert_eq!(guidance.reason, Some(reason));
        assert_eq!(guidance.private_url, None);
        assert!(serde_json::to_value(guidance)
            .unwrap()
            .get("privateUrl")
            .is_none());
    }

    #[tokio::test]
    async fn missing_cli_only_looks_in_supplied_paths() {
        let empty = tempfile::tempdir().unwrap();
        fs::write(empty.path().join("tailscale"), "not executable").unwrap();
        // 指向實際有可執行檔的相對目錄；若誤以 cwd 解決，就會執行這份測試腳本。
        let temp = tempfile::Builder::new()
            .prefix("discovery-relative-")
            .tempdir_in(".")
            .unwrap();
        let executable = temp.path().join("tailscale");
        fs::write(&executable, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o755)).unwrap();
        let path = std::env::join_paths([
            Path::new(""),
            temp.path().file_name().unwrap().as_ref(),
            empty.path(),
        ])
        .unwrap();
        let program = find_cli(Some(&path), None);
        assert!(program.is_none());
        assert_eq!(find_cli(Some(&path), Some(&executable)), Some(executable));
        expect(
            probe_with(program.as_deref(), &[], TIMEOUT, None).await,
            TailnetState::NotInstalled,
            "未找到 Tailscale 命令",
        );
    }

    #[tokio::test]
    async fn a_private_result_requires_the_local_name_https_root_and_exact_core_listener() {
        let fake = FakeCli::new(
            VERSION,
            &status().to_string(),
            &config(443, "/", &format!("http://{CORE}/")).to_string(),
        );
        assert_eq!(
            serde_json::to_value(fake.probe().await).unwrap(),
            json!({"state":"private","privateUrl":format!("https://{HOST}"),"cliVersion":VERSION})
        );
        assert_eq!(fake.calls(), CALLS);
        let mut serve = config(8443, "/", "http://[::1]:8734");
        serve["AllowFunnel"] = json!({format!("{HOST}:8443"):false});
        let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
        assert_eq!(
            fake.probe_at(&["[::1]:8734".parse().unwrap()], TIMEOUT)
                .await
                .private_url,
            Some(format!("https://{HOST}:8443"))
        );
        assert_eq!(fake.calls(), CALLS);
    }

    #[tokio::test]
    async fn stopped_or_logged_out_nodes_do_not_read_serve_configuration() {
        for (backend, state, reason) in [
            (
                "NeedsLogin",
                TailnetState::NotLoggedIn,
                "本机尚未登录 Tailscale",
            ),
            (
                "NeedsMachineAuth",
                TailnetState::NotLoggedIn,
                "本机尚未获得 Tailscale 网络管理员批准",
            ),
            (
                "Stopped",
                TailnetState::NotRunning,
                "本机 Tailscale 尚未运行",
            ),
            (
                "NoState",
                TailnetState::NotRunning,
                "本机 Tailscale 尚未运行",
            ),
            (
                "Starting",
                TailnetState::NotRunning,
                "本机 Tailscale 正在启动",
            ),
            (
                "FutureState",
                TailnetState::Unverified,
                "无法识别 Tailscale 的输出格式",
            ),
        ] {
            let fake=FakeCli::new(VERSION,&json!({"BackendState":backend,"AuthURL":"https://login.example.invalid/fixture","Self":null}).to_string(),"unused");
            expect(fake.probe().await, state, reason);
            assert_eq!(fake.calls(), STATUS_CALLS);
        }
    }

    #[tokio::test]
    async fn old_versions_and_changes_to_optional_json_fields() {
        let old_status = json!({"BackendState":"Running","Self":{"DNSName":HOST},"MagicDNSSuffix":"test-tailnet.ts.net"});
        let serve = config(443, "/", "3001").to_string();
        let fake = FakeCli::new("1.36.2", &old_status.to_string(), &serve);
        expect(
            fake.probe().await,
            TailnetState::Unverified,
            "此 Tailscale 版本不支持读取 Serve 配置",
        );
        assert_eq!(fake.calls(), STATUS_CALLS);
        for release in ["1.38.0", "1.38.0-dev20221206", "1.38.0-ERR-BuildInfo"] {
            let fake = FakeCli::new(release, &old_status.to_string(), &serve);
            let guidance = fake.probe().await;
            assert_eq!(guidance.state, TailnetState::Private);
            assert_eq!(guidance.cli_version.as_deref(), Some("1.38.0"));
            assert_eq!(fake.calls(), CALLS);
        }
        let fake=FakeCli::new(VERSION,&status().to_string(),&json!({"Foreground":{"fixture":config(443,"/",CORE)},"Services":{"svc:other":{"Tun":true}}}).to_string());
        expect(
            fake.probe().await,
            TailnetState::Unverified,
            "Tailscale Serve 为临时配置，命令结束后网址将失效，请使用 --bg",
        );
        assert_eq!(fake.calls(), CALLS);
    }

    #[tokio::test]
    async fn only_known_empty_configurations_mean_no_serve() {
        for empty in [
            "null",
            "{}",
            r#"{"TCP":null,"Web":{},"AllowFunnel":null,"Foreground":{}}"#,
        ] {
            let fake = FakeCli::new(VERSION, &status().to_string(), empty);
            expect(
                fake.probe().await,
                TailnetState::NoServe,
                "尚未配置 Tailscale Serve",
            );
            assert_eq!(fake.calls(), CALLS);
        }
        for (status, serve, calls) in [
            ("{broken".to_string(), "{}", STATUS_CALLS),
            (status().to_string(), "[broken", CALLS),
            (status().to_string(), "[]", CALLS),
            (status().to_string(), r#"{"UnknownMode":true}"#, CALLS),
        ] {
            let fake = FakeCli::new(VERSION, &status, serve);
            expect(
                fake.probe().await,
                TailnetState::Unverified,
                "无法识别 Tailscale 的输出格式",
            );
            assert_eq!(fake.calls(), calls);
        }
    }

    #[tokio::test]
    async fn legacy_3199_other_sites_and_path_overrides_do_not_pass() {
        let mut overridden = config(443, "/", CORE);
        overridden["Web"][format!("{HOST}:443")]["Handlers"]["/api/"] =
            json!({"Proxy":"https://other.example.invalid"});
        for (serve, state, reason) in [
            (
                config(443, "/", LEGACY_3199),
                TailnetState::Conflict,
                "Tailscale Serve 未指向执行内核的实际监听地址",
            ),
            (
                config(443, "/", "192.0.2.5:3001"),
                TailnetState::Conflict,
                "Tailscale Serve 未指向执行内核的实际监听地址",
            ),
            (
                config(443, "/", "http://127.0.0.1:3001/another-site"),
                TailnetState::Conflict,
                "Tailscale Serve 未指向执行内核的实际监听地址",
            ),
            (
                config(443, "/core", CORE),
                TailnetState::Unverified,
                "Tailscale Serve 使用自定义路径，无法确认整个入口指向执行内核",
            ),
            (
                overridden,
                TailnetState::Unverified,
                "Tailscale Serve 使用自定义路径，无法确认整个入口指向执行内核",
            ),
        ] {
            let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
            expect(fake.probe().await, state, reason);
            assert_eq!(fake.calls(), CALLS);
        }
        let fake = FakeCli::new(
            VERSION,
            &status().to_string(),
            &config(443, "/", CORE).to_string(),
        );
        expect(
            fake.probe_at(&["0.0.0.0:3001".parse().unwrap()], TIMEOUT)
                .await,
            TailnetState::Unverified,
            "执行内核监听所有网卡，无法确认 Tailscale Serve 指向的地址",
        );
    }

    #[tokio::test]
    async fn a_public_port_or_ambiguous_overlay_is_never_advertised() {
        let mut serve = config(443, "/", CORE);
        serve["AllowFunnel"] = json!({format!("{HOST}:443"):true});
        let mut foreground = config(443, "/", CORE);
        foreground["Foreground"] = json!({"fixture":{"AllowFunnel":{format!("{HOST}:443"):true}}});
        for serve in [serve, foreground] {
            let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
            expect(
                fake.probe().await,
                TailnetState::Conflict,
                "Tailscale Funnel 已将执行内核开放至公网",
            );
            assert_eq!(fake.calls(), CALLS);
        }
        let mut serve = config(443, "/", CORE);
        serve["Foreground"] = json!({"fixture":config(443,"/",LEGACY_3199)});
        let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
        expect(
            fake.probe().await,
            TailnetState::Conflict,
            "同一 Tailscale Serve 入口存在多组配置，无法确认路由",
        );
        let mut serve = config(443, "/", CORE);
        serve["TCP"]["443"] = json!({"HTTP":true});
        let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
        expect(
            fake.probe().await,
            TailnetState::Unverified,
            "Tailscale Serve 未提供本机的 HTTPS 入口",
        );
    }

    #[tokio::test]
    async fn command_timeout_output_limit_and_permission_errors_are_distinct() {
        for (body, reason) in [
            ("exec /bin/sleep 30", "读取 Tailscale 状态超时"),
            ("exec /usr/bin/yes fixture", "Tailscale 输出超过读取上限"),
            (
                "exec /usr/bin/yes fixture >&2",
                "Tailscale 输出超过读取上限",
            ),
            (
                "printf '%s\\n' 'Access denied: fixture' >&2; exit 1",
                "没有权限读取本机 Tailscale 状态",
            ),
        ] {
            let fake = FakeCli::new(VERSION, "{}", "{}");
            let dir = fake.0.path().to_str().unwrap().replace('\'', "'\\''");
            fake.install(&format!(
                "#!/bin/sh\n[ \"$#:$*\" = '1:version' ] || exit 99\nprintf '%s\\n' \"$$\" > '{dir}/pid'\n{body}\n"
            ));
            let timeout = if body.contains("sleep") {
                Duration::from_millis(750)
            } else {
                TIMEOUT
            };
            expect(
                fake.probe_at(&[], timeout).await,
                TailnetState::Unverified,
                reason,
            );
            let pid: libc::pid_t = fs::read_to_string(fake.0.path().join("pid"))
                .unwrap()
                .trim()
                .parse()
                .unwrap();
            // SAFETY: 訊號 0 只檢查測試剛啟動的子程序；不會傳送訊號。
            assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
            assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
        }
    }

    fn add_public_web(serve: &mut Value, mount: &str, proxy: &str) {
        serve["TCP"]["8443"] = json!({"HTTPS":true});
        serve["Web"][format!("{HOST}:8443")] = json!({"Handlers":{mount:{"Proxy":proxy}}});
        serve["AllowFunnel"] = json!({format!("{HOST}:8443"):true});
    }

    #[tokio::test]
    async fn public_web_on_another_port_blocks_a_private_core_url() {
        for (proxy, reason) in [
            (
                "http://127.0.0.1:3001/prefix",
                Some("Tailscale Funnel 已将执行内核开放至公网"),
            ),
            (
                "https+insecure://127.0.0.1:3001",
                Some("Tailscale Funnel 已将执行内核开放至公网"),
            ),
            (
                "localhost:3001",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            (
                "unix:/fixture.sock",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            (
                "http://127.0.0.1:3199",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            (
                "http://[::1]:3199/manage/",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            ("http://192.0.2.8:8080", None),
        ] {
            let mut serve = config(443, "/", CORE);
            add_public_web(&mut serve, "/other", proxy);
            let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
            let got = fake.probe().await;
            if let Some(reason) = reason {
                expect(got, TailnetState::Conflict, reason);
            } else {
                assert_eq!(got.private_url, Some(format!("https://{HOST}")));
            }
            assert_eq!(fake.calls(), CALLS);
        }
    }

    #[tokio::test]
    async fn public_tcp_on_another_port_blocks_a_private_core_url() {
        for (destination, reason) in [
            (CORE, Some("Tailscale Funnel 已将执行内核开放至公网")),
            (
                "127.0.0.1:3199",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            (
                "[::1]:3199",
                Some("无法确认 Tailscale Funnel 的公开入口是否指向执行内核"),
            ),
            ("127.0.0.1:3009", None),
        ] {
            let mut serve = config(443, "/", CORE);
            serve["Foreground"] = json!({"fixture": {
                "TCP":{"10000":{"TCPForward":destination,"TerminateTLS":HOST,"ProxyProtocol":2}},
                "AllowFunnel":{format!("{HOST}:10000"):true}
            }});
            let got = FakeCli::new(VERSION, &status().to_string(), &serve.to_string())
                .probe()
                .await;
            if let Some(reason) = reason {
                expect(got, TailnetState::Conflict, reason);
            } else {
                assert_eq!(got.private_url, Some(format!("https://{HOST}")));
            }
        }
    }

    #[tokio::test]
    async fn a_public_port_with_an_unreadable_config_is_a_conflict() {
        let mut serve = config(443, "/", CORE);
        add_public_web(&mut serve, "/", "http://192.0.2.8:8080");
        serve["Web"][format!("{HOST}:8443")]["Handlers"]["/"]["Proxy"] = Value::Null;
        let fake = FakeCli::new(VERSION, &status().to_string(), &serve.to_string());
        expect(
            fake.probe().await,
            TailnetState::Conflict,
            "无法确认 Tailscale Funnel 的公开入口是否指向执行内核",
        );
    }

    #[tokio::test]
    async fn ambiguous_listener_addresses_are_unverified() {
        for (proxy, core, reason) in [
            (
                "http://localhost:3001",
                CORE,
                "Tailscale Serve 使用主机名作为代理目标，无法确认是否指向执行内核",
            ),
            (
                CORE,
                "0.0.0.0:3001",
                "执行内核监听所有网卡，无法确认 Tailscale Serve 指向的地址",
            ),
            (
                CORE,
                "[::]:3001",
                "执行内核监听所有网卡，无法确认 Tailscale Serve 指向的地址",
            ),
        ] {
            let fake = FakeCli::new(
                VERSION,
                &status().to_string(),
                &config(443, "/", proxy).to_string(),
            );
            expect(
                fake.probe_at(&[core.parse().unwrap()], TIMEOUT).await,
                TailnetState::Unverified,
                reason,
            );
        }
        let fake = FakeCli::new(
            VERSION,
            &status().to_string(),
            &config(443, "/", LEGACY_3199).to_string(),
        );
        let program = fake.0.path().join("tailscale");
        expect(
            probe_with(Some(&program), &[CORE.parse().unwrap()], TIMEOUT, None).await,
            TailnetState::Conflict,
            "Tailscale Serve 未指向执行内核的实际监听地址",
        );
    }

    #[tokio::test]
    async fn losing_the_daemon_or_the_peers_flag_never_retries_with_full_status() {
        for (stderr, state, text) in [
            ("failed to connect to local tailscaled; it doesn't appear to be running", TailnetState::NotRunning, "本机 Tailscale 尚未运行"),
            ("failed to connect to local Tailscale service; is Tailscale running?", TailnetState::NotRunning, "本机 Tailscale 尚未运行"),
            ("failed to connect to local tailscaled process; is the Tailscale service running?", TailnetState::NotRunning, "本机 Tailscale 尚未运行"),
            ("failed to connect to local tailscaled (no tailscaled process found): fixture", TailnetState::NotRunning, "本机 Tailscale 尚未运行"),
            ("failed to connect to local tailscaled (no tailscaled process found): operation not permitted", TailnetState::Unverified, "没有权限读取本机 Tailscale 状态"),
            ("flag provided but not defined: -peers", TailnetState::Unverified, "无法读取本机 Tailscale 状态"),
        ] {
            let fake = FakeCli::new(VERSION,"{}","{}");
            let dir = fake.0.path().to_str().unwrap().replace('\'', "'\\''");
            let stderr=stderr.replace('\'', "'\\''");
            fake.install(&format!(r#"#!/bin/sh
printf '%s\n' "$*" >> '{dir}/calls'
case "$#:$*" in
  '1:version') printf '%s\n' '{VERSION}';;
  '3:status --json --peers=false') printf '%s\n' '{stderr}' >&2; exit 1;;
  *) exit 99;;
esac
"#));
            expect(fake.probe().await,state,text);
            assert_eq!(fake.calls(),STATUS_CALLS);
        }
    }

    #[tokio::test]
    async fn no_serve_example_requires_a_clear_configuration_and_a_modern_cli() {
        let newer = status().to_string();
        let old = json!({"BackendState":"Running","Self":{"DNSName":HOST}}).to_string();
        for (version, status, serve, address, example) in [
            (
                VERSION,
                &newer,
                "{}",
                "127.0.0.1:4777",
                Some("tailscale serve --bg http://127.0.0.1:4777"),
            ),
            (
                VERSION,
                &newer,
                "null",
                "[::1]:4777",
                Some("tailscale serve --bg http://[::1]:4777"),
            ),
            (VERSION, &newer, "{}", "0.0.0.0:4777", None),
            ("1.38.0", &old, "{}", CORE, None),
            (
                VERSION,
                &newer,
                r#"{"TCP":{"443":{"TCPForward":"127.0.0.1:3999"}}}"#,
                CORE,
                None,
            ),
        ] {
            let fake = FakeCli::new(version, status, serve);
            let got = fake.probe_at(&[address.parse().unwrap()], TIMEOUT).await;
            assert_eq!(got.serve_example.as_deref(), example);
            assert_eq!(got.cli_version.as_deref(), Some(version));
        }
        let fake = FakeCli::new("1.52.0", &newer, "{}");
        expect(
            fake.probe().await,
            TailnetState::Unverified,
            "Tailscale 命令版本低于本机服务，无法确认完整配置",
        );
        assert_eq!(fake.calls(), STATUS_CALLS);
    }

    fn inspect_fixture(serve: Value, own: Option<&str>) -> TailnetGuidance {
        let config = serde_json::from_value::<Object<ServeConfig>>(serve).unwrap();
        inspect(config.0, own, &[CORE.parse().unwrap()])
    }

    #[test]
    fn incomplete_or_non_http_web_modes_do_not_get_a_private_url() {
        let mut serve = config(443, "/", CORE);
        for alters in [
            json!({"TCPForward":CORE}),
            json!({"TerminateTLS":HOST}),
            json!({"ProxyProtocol":2}),
        ] {
            let mut tcp = alters.as_object().unwrap().clone();
            tcp.insert("HTTPS".into(), json!(true));
            serve["TCP"]["443"] = Value::Object(tcp);
            expect(
                inspect_fixture(serve.clone(), Some(HOST)),
                TailnetState::Unverified,
                "Tailscale Serve 未提供本机的 HTTPS 入口",
            );
        }
        let key = format!("{HOST}:443");
        for handler in [
            json!({"Text":"fixture"}),
            json!({"Path":"/fixture"}),
            json!({"Redirect":"https://example.invalid"}),
            json!({"Proxy":"https+insecure://127.0.0.1:3001"}),
            json!({"Proxy":"http://127.0.0.1"}),
        ] {
            let mut serve = config(443, "/", CORE);
            serve["Web"][&key]["Handlers"]["/"] = handler;
            expect(
                inspect_fixture(serve, Some(HOST)),
                TailnetState::Conflict,
                "Tailscale Serve 未指向执行内核的实际监听地址",
            );
        }
        let mut serve = config(443, "/", CORE);
        serve["Web"][&key]["Handlers"] = Value::Null;
        expect(
            inspect_fixture(serve, Some(HOST)),
            TailnetState::Unverified,
            "Tailscale Serve 未提供本机的 HTTPS 入口",
        );
        expect(
            inspect_fixture(config(443, "/", CORE), None),
            TailnetState::Unverified,
            "未能确认本机的 Tailscale HTTPS 名称",
        );
        expect(
            inspect_fixture(config(443, "/", CORE), Some("other.fixture.ts.net")),
            TailnetState::Unverified,
            "Tailscale Serve 未提供本机的 HTTPS 入口",
        );
        let mut serve = config(443, "/", CORE);
        serve["Foreground"] = json!({"fixture":{"Foreground":{"nested":{}}}});
        expect(
            inspect_fixture(serve.clone(), Some(HOST)),
            TailnetState::Unverified,
            "无法识别 Tailscale 的输出格式",
        );
        serve["AllowFunnel"] = json!({"invalid-host-port":true});
        expect(
            inspect_fixture(serve, Some(HOST)),
            TailnetState::Conflict,
            "无法确认 Tailscale Funnel 的公开入口是否指向执行内核",
        );
    }

    #[test]
    fn prefers_default_https_port_and_requires_the_same_foreground_scope() {
        let mut serve = config(443, "/", CORE);
        serve["TCP"]["8443"] = json!({"HTTPS":true});
        serve["Web"][format!("{HOST}:8443")] = json!({"Handlers":{"/":{"Proxy":CORE}}});
        assert_eq!(
            inspect_fixture(serve, Some(HOST)).private_url,
            Some(format!("https://{HOST}"))
        );
        let serve = json!({"Foreground": {
            "first":{"TCP":{"443":{"HTTPS":true}}}, "second":{"Web":{format!("{HOST}:443"):{"Handlers":{"/":{"Proxy":CORE}}}}}
        }});
        expect(
            inspect_fixture(serve, Some(HOST)),
            TailnetState::Unverified,
            "Tailscale Serve 未提供本机的 HTTPS 入口",
        );
    }

    #[tokio::test]
    async fn output_cap_includes_both_streams_and_accepts_exactly_one_mib() {
        let out = vec![b'a'; OUTPUT_LIMIT - 1];
        let result = read_pipes(out.as_slice(), &b"b"[..]).await.unwrap();
        assert_eq!(result.0.len() + result.1.len(), OUTPUT_LIMIT);
        assert!(matches!(
            read_pipes(out.as_slice(), &b"bc"[..]).await,
            Err(ReadError::TooLarge)
        ));
    }

    #[test]
    fn parse_online_peers_filters_offline_mobile_mullvad_and_marks_added() {
        let raw = serde_json::to_vec(&json!({
            "BackendState": "Running",
            "Self": {
                "HostName": "my-laptop",
                "DNSName": "my-laptop.tail1a2b3c.ts.net.",
                "OS": "linux",
                "Online": true,
                "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"]
            },
            "Peer": {
                "nodekey:1": {
                    "HostName": "build-01",
                    "DNSName": "build-01.tail1a2b3c.ts.net.",
                    "OS": "linux",
                    "Online": true,
                    "TailscaleIPs": ["100.101.20.10", "fd7a:115c:a1e0::10"]
                },
                "nodekey:2": {
                    "HostName": "Mac-Studio",
                    "DNSName": "mac-studio.tail1a2b3c.ts.net.",
                    "OS": "macOS",
                    "Online": true,
                    "TailscaleIPs": ["100.101.20.11"]
                },
                "nodekey:3": {
                    "HostName": "win-box",
                    "DNSName": "",
                    "OS": "windows",
                    "Online": true,
                    "TailscaleIPs": ["100.101.20.12"]
                },
                "nodekey:offline": {
                    "HostName": "old-server",
                    "DNSName": "old-server.tail1a2b3c.ts.net.",
                    "OS": "linux",
                    "Online": false,
                    "TailscaleIPs": ["100.101.20.99"]
                },
                "nodekey:ios": {
                    "HostName": "iPhone",
                    "DNSName": "iphone.tail1a2b3c.ts.net.",
                    "OS": "iOS",
                    "Online": true,
                    "TailscaleIPs": ["100.101.20.50"]
                },
                "nodekey:android": {
                    "HostName": "Pixel",
                    "DNSName": "pixel.tail1a2b3c.ts.net.",
                    "OS": "android",
                    "Online": true,
                    "TailscaleIPs": ["100.101.20.51"]
                },
                "nodekey:mullvad": {
                    "HostName": "us-nyc-wg-001",
                    "DNSName": "us-nyc-wg-001.mullvad.ts.net.",
                    "OS": "linux",
                    "Online": true,
                    "Tags": ["tag:mullvad-exit-node"],
                    "TailscaleIPs": ["100.101.20.88"]
                }
            }
        }))
        .unwrap();
        let added = std::collections::HashSet::from(["100.101.20.10".to_string()]);
        let parsed = parse_online_peers_json(&raw, &added);
        assert_eq!(parsed.state, TailnetPeersState::Ready);
        assert_eq!(parsed.peers.len(), 3);
        // 未添加的排在前面，已添加的排在後面。
        assert_eq!(parsed.peers[0].name, "Mac-Studio");
        assert_eq!(parsed.peers[0].default_url, "http://100.101.20.11:3001");
        assert_eq!(
            parsed.peers[0].https_url.as_deref(),
            Some("https://mac-studio.tail1a2b3c.ts.net")
        );
        assert!(!parsed.peers[0].already_added);
        assert_eq!(parsed.peers[1].name, "win-box");
        assert_eq!(parsed.peers[1].default_url, "http://100.101.20.12:3001");
        assert_eq!(parsed.peers[1].https_url, None);
        assert!(!parsed.peers[1].already_added);
        assert_eq!(parsed.peers[2].name, "build-01");
        assert!(parsed.peers[2].already_added);
    }

    #[test]
    fn parse_online_peers_handles_stopped_and_needs_login() {
        let stopped = serde_json::to_vec(&json!({ "BackendState": "Stopped" })).unwrap();
        let res = parse_online_peers_json(&stopped, &std::collections::HashSet::new());
        assert_eq!(res.state, TailnetPeersState::NotRunning);
        assert!(res.peers.is_empty());

        let login = serde_json::to_vec(&json!({ "BackendState": "NeedsLogin" })).unwrap();
        let res = parse_online_peers_json(&login, &std::collections::HashSet::new());
        assert_eq!(res.state, TailnetPeersState::NotLoggedIn);
        assert!(res.peers.is_empty());
    }
}

/// 按需唯讀查詢本機 `tailscale status --json` 的線上機器清單（不探測遠端連接埠、不自動建立連線）。
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TailnetPeersState {
    Ready,
    NotInstalled,
    NotRunning,
    NotLoggedIn,
    Unverified,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TailnetPeerItem {
    pub name: String,
    pub host_name: String,
    pub os: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ipv4: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ipv6: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dns_name: Option<String>,
    pub default_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub https_url: Option<String>,
    pub already_added: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TailnetPeersResponse {
    pub state: TailnetPeersState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    pub peers: Vec<TailnetPeerItem>,
}

impl TailnetPeersResponse {
    fn from_error(state: TailnetPeersState, reason: &'static str) -> Self {
        Self {
            state,
            reason: Some(reason),
            peers: Vec::new(),
        }
    }
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "PascalCase")]
struct FullStatusJson {
    backend_state: String,
    peer: Option<BTreeMap<String, PeerStatusJson>>,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "PascalCase")]
struct PeerStatusJson {
    host_name: String,
    #[serde(rename = "DNSName")]
    dns_name: String,
    #[serde(rename = "OS")]
    os: String,
    online: bool,
    expired: bool,
    #[serde(rename = "TailscaleIPs")]
    tailscale_ips: Vec<String>,
    tags: Option<Vec<String>>,
}

fn is_executable_file(candidate: &Path) -> bool {
    let Ok(meta) = candidate.metadata() else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.is_file() && meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        meta.is_file()
    }
}

fn locate_tailscale_cli() -> Option<PathBuf> {
    if let Some(override_bin) = std::env::var_os("TAP_CODE_TAILSCALE_BIN") {
        if !override_bin.is_empty() {
            let candidate = PathBuf::from(override_bin);
            return (candidate.is_absolute() && is_executable_file(&candidate))
                .then_some(candidate);
        }
    }
    let bin_name = if cfg!(windows) {
        "tailscale.exe"
    } else {
        "tailscale"
    };
    let mut candidates: Vec<PathBuf> = std::env::var_os("PATH")
        .into_iter()
        .flat_map(|p| std::env::split_paths(&p).collect::<Vec<_>>())
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join(bin_name))
        .collect();
    #[cfg(target_os = "macos")]
    {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            candidates.push(Path::new(dir).join(bin_name));
        }
        candidates.push(PathBuf::from(APP_CLI));
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        for dir in ["/usr/bin", "/usr/local/bin", "/bin", "/usr/sbin", "/sbin"] {
            candidates.push(Path::new(dir).join(bin_name));
        }
    }
    #[cfg(windows)]
    {
        for env_key in [
            "ProgramFiles",
            "ProgramW6432",
            "ProgramFiles(x86)",
            "LOCALAPPDATA",
        ] {
            if let Some(base) = std::env::var_os(env_key) {
                let p = PathBuf::from(base);
                if p.is_absolute() {
                    candidates.push(p.join("Tailscale").join("tailscale.exe"));
                }
            }
        }
        candidates.push(PathBuf::from(r"C:\Program Files\Tailscale\tailscale.exe"));
        candidates.push(PathBuf::from(
            r"C:\Program Files (x86)\Tailscale\tailscale.exe",
        ));
    }
    candidates.into_iter().find(|c| is_executable_file(c))
}

pub fn parse_online_peers_json(
    bytes: &[u8],
    added_hosts: &std::collections::HashSet<String>,
) -> TailnetPeersResponse {
    let Ok(status) = serde_json::from_slice::<FullStatusJson>(bytes) else {
        return TailnetPeersResponse::from_error(
            TailnetPeersState::Unverified,
            "无法识别 Tailscale 的输出格式",
        );
    };
    match status.backend_state.as_str() {
        "Running" => {}
        "NeedsLogin" | "NoState" => {
            return TailnetPeersResponse::from_error(
                TailnetPeersState::NotLoggedIn,
                "本机 Tailscale 尚未登录",
            );
        }
        "NeedsMachineAuth" => {
            return TailnetPeersResponse::from_error(
                TailnetPeersState::NotLoggedIn,
                "本机 Tailscale 等待管理员授权",
            );
        }
        "Stopped" => {
            return TailnetPeersResponse::from_error(
                TailnetPeersState::NotRunning,
                "本机 Tailscale 已停止",
            );
        }
        "Starting" => {
            return TailnetPeersResponse::from_error(
                TailnetPeersState::NotRunning,
                "本机 Tailscale 正在启动",
            );
        }
        _ => {
            return TailnetPeersResponse::from_error(
                TailnetPeersState::Unverified,
                "本机 Tailscale 当前不可用",
            );
        }
    }
    let mut peers = Vec::new();
    for peer in status.peer.unwrap_or_default().into_values() {
        if !peer.online || peer.expired {
            continue;
        }
        let os_trimmed = peer.os.trim();
        if matches!(
            os_trimmed.to_ascii_lowercase().as_str(),
            "ios" | "android" | "tvos"
        ) {
            continue;
        }
        let dns_clean = peer
            .dns_name
            .trim()
            .trim_end_matches('.')
            .to_ascii_lowercase();
        if dns_clean.ends_with(".mullvad.ts.net")
            || peer.tags.as_ref().is_some_and(|tags| {
                tags.iter()
                    .any(|t| t.eq_ignore_ascii_case("tag:mullvad-exit-node"))
            })
        {
            continue;
        }
        let mut ipv4: Option<String> = None;
        let mut ipv6: Option<String> = None;
        for raw_ip in &peer.tailscale_ips {
            if let Ok(ip) = raw_ip.trim().parse::<IpAddr>() {
                match ip {
                    IpAddr::V4(v4) if ipv4.is_none() => ipv4 = Some(v4.to_string()),
                    IpAddr::V6(v6) if ipv6.is_none() => ipv6 = Some(v6.to_string()),
                    _ => {}
                }
            }
        }
        if ipv4.is_none() && ipv6.is_none() {
            continue;
        }
        let dns_short = dns_clean
            .split('.')
            .next()
            .filter(|s| !s.is_empty())
            .unwrap_or("");
        let host_trimmed = peer.host_name.trim();
        let display_name =
            if !host_trimmed.is_empty() && !host_trimmed.eq_ignore_ascii_case("localhost") {
                host_trimmed.to_string()
            } else if !dns_short.is_empty() {
                dns_short.to_string()
            } else {
                continue;
            };
        let default_url = match (&ipv4, &ipv6) {
            (Some(v4), _) => format!("http://{v4}:3001"),
            (None, Some(v6)) => format!("http://[{v6}]:3001"),
            (None, None) => continue,
        };
        let (dns_name, https_url) = if dns_clean.contains('.') {
            (
                Some(dns_clean.clone()),
                Some(format!("https://{dns_clean}")),
            )
        } else {
            (None, None)
        };
        let already_added = ipv4
            .as_deref()
            .is_some_and(|ip| added_hosts.contains(&ip.to_ascii_lowercase()))
            || ipv6
                .as_deref()
                .is_some_and(|ip| added_hosts.contains(&ip.to_ascii_lowercase()))
            || (!dns_clean.is_empty() && added_hosts.contains(&dns_clean))
            || (!dns_short.is_empty() && added_hosts.contains(dns_short));
        peers.push(TailnetPeerItem {
            name: display_name,
            host_name: host_trimmed.to_string(),
            os: os_trimmed.to_string(),
            ipv4,
            ipv6,
            dns_name,
            default_url,
            https_url,
            already_added,
        });
    }
    peers.sort_by(|a, b| {
        a.already_added.cmp(&b.already_added).then_with(|| {
            a.name
                .to_ascii_lowercase()
                .cmp(&b.name.to_ascii_lowercase())
        })
    });
    TailnetPeersResponse {
        state: TailnetPeersState::Ready,
        reason: None,
        peers,
    }
}

pub async fn list_online_peers(
    added_hosts: std::collections::HashSet<String>,
) -> TailnetPeersResponse {
    let located = tokio::task::spawn_blocking(|| (locate_tailscale_cli(), cli_home())).await;
    let Ok((program, home)) = located else {
        return TailnetPeersResponse::from_error(
            TailnetPeersState::Unverified,
            "无法读取本机 Tailscale 状态",
        );
    };
    let Some(program) = program else {
        return TailnetPeersResponse::from_error(
            TailnetPeersState::NotInstalled,
            "未找到 Tailscale 命令",
        );
    };
    match read_command(
        &program,
        ReadCommand::StatusWithPeers,
        TIMEOUT,
        home.as_deref(),
    )
    .await
    {
        Ok(bytes) => parse_online_peers_json(&bytes, &added_hosts),
        Err(err) => {
            let g = err.guidance();
            let state = match g.state {
                TailnetState::NotInstalled => TailnetPeersState::NotInstalled,
                TailnetState::NotRunning => TailnetPeersState::NotRunning,
                TailnetState::NotLoggedIn => TailnetPeersState::NotLoggedIn,
                _ => TailnetPeersState::Unverified,
            };
            TailnetPeersResponse::from_error(
                state,
                g.reason.unwrap_or("无法读取本机 Tailscale 状态"),
            )
        }
    }
}
