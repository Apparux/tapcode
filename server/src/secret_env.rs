//! 私密寫入專案根目錄 `.env`／`.env.*`（第一步：使用者主動開卡寫入）。
//!
//! 安全邊界：
//! - 持有值的 [`SecretValue`] 與寫入請求結構皆不實作 `Debug`、`Display`、`Clone` 或 `Serialize`，
//!   並在釋放時清零記憶體緩衝，從型別層阻止任何日誌、錯誤格式化或序列化輸出。
//! - HTTP 寫入不使用 Axum 內建 `Json` 萃取器（避免 JSON 語法或型別錯誤回顯原文片段），
//!   解析失敗一律丟棄底層錯誤並回固定訊息。
//! - 查詢與寫入皆透過 `memory_guard::api::direct_writable` 強制直連核對，拒絕多伺服器中轉標頭、
//!   舊版中轉裝置憑據與局域網附近入口。
//! - 在 Unix 與 Windows 執行內核啟用。
//! - 暫存檔一律寫在 `<專案根>/.tap-code/tmp/`（`0700`／`OnlyUser`、隨機檔名 `0600`／`OnlyUser`、確認已被 Git 忽略），
//!   只清理本次 `create_new` 成功建立的暫存檔，新建目標檔採用不覆蓋原子改名，權限一律經檔案 handle 設定。

use axum::{
    body::{to_bytes, Body},
    extract::{Path as AxumPath, State},
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Extension, Json,
};
use serde::{de, Deserialize, Deserializer, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeSet, HashMap},
    fs,
    io::{ErrorKind, Read, Write},
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};

use crate::{pool::PoolOverlapKind, storage::Credential, AppState};

/// 單筆金鑰值經去除頭尾空白後的 UTF-8 位元組上限（8 KB）。
pub const MAX_SECRET_VALUE_BYTES: usize = 8 * 1024;

/// 寫入接口允許接收的 HTTP 本文上限（32 KB，足以容納 8 KB 值與 JSON 欄位）。
const MAX_REQUEST_BODY_BYTES: usize = 32 * 1024;

/// 允許就地解析與更新的 `.env` 與 `.gitignore` 檔案上限（1 MB）。
const MAX_ENV_FILE_BYTES: u64 = crate::edit::MAX_BYTES;

/// UTF-8 BOM 位元組序列。
const UTF8_BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];

/// `.tap-code/tmp/` 內私密寫入暫存檔的命名前後綴與殘留清理門檻（1 分鐘）。
pub(crate) const TEMP_FILE_PREFIX: &str = "tap-secret-";
pub(crate) const TEMP_FILE_SUFFIX: &str = ".tmp";
const STALE_TEMP_MAX_AGE: Duration = Duration::from_secs(60);

static WRITE_LOCK: Mutex<()> = Mutex::new(());

/// 目前平台是否提供私密寫入 `.env`（Unix 與 Windows 執行內核皆提供）。
pub const fn available() -> bool {
    cfg!(any(unix, windows))
}

/// 會話查詢結果：區分「會話不存在」「會話帶工作樹但工作樹已移除或不存在」與「有效會話目錄」。
#[derive(Debug, Clone)]
pub enum SessionLookup {
    NotFound,
    WorktreeMissing,
    Found {
        work_root: PathBuf,
        base_project: Option<PathBuf>,
        running: bool,
    },
}

/// 持有私密值的不可列印型別：故意不實作 `Debug`、`Display`、`Clone`、`Serialize`。
pub struct SecretValue(String);

impl SecretValue {
    pub fn new(raw: String) -> Self {
        Self(raw)
    }

    fn as_str(&self) -> &str {
        &self.0
    }
}

impl Drop for SecretValue {
    fn drop(&mut self) {
        // SAFETY: 將字串底層緩衝區全部覆寫為 0（0x00 為有效 UTF-8），再清空長度。
        unsafe {
            self.0.as_bytes_mut().fill(0);
        }
        self.0.clear();
    }
}

impl<'de> Deserialize<'de> for SecretValue {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct SecretVisitor;

        impl<'de> de::Visitor<'de> for SecretVisitor {
            type Value = SecretValue;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("string")
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E>
            where
                E: de::Error,
            {
                Ok(SecretValue(v.to_owned()))
            }

            fn visit_string<E>(self, v: String) -> Result<Self::Value, E>
            where
                E: de::Error,
            {
                Ok(SecretValue(v))
            }
        }

        deserializer.deserialize_string(SecretVisitor)
    }
}

/// 用戶端開卡時預期的寫入動作（新增或覆寫），與實際檔案狀態不符時回 409 `key_state_changed`。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SecretWriteExpect {
    Add,
    Replace,
}

/// 寫入請求（因含 [`SecretValue`]，同樣不可 `Debug`／`Display`／`Serialize`）。
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WriteSecretPayload {
    file: String,
    name: String,
    value: SecretValue,
    expect: SecretWriteExpect,
    #[serde(default)]
    add_to_gitignore: bool,
    #[serde(default)]
    page: Option<String>,
    #[serde(default)]
    owner_key: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SecretEnvFileInfo {
    pub name: String,
    pub exists: bool,
    pub keys: Vec<String>,
    pub duplicate_keys: Vec<String>,
    pub ignored: bool,
    pub others_readable: bool,
    pub available: bool,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SecretEnvQueryResponse {
    pub available: bool,
    pub reason: Option<String>,
    pub is_git: bool,
    pub files: Vec<SecretEnvFileInfo>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SecretWriteAction {
    Added,
    Replaced,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SecretEnvWriteResponse {
    pub status: SecretWriteAction,
    pub file: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SecretEnvError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
}

impl SecretEnvError {
    fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
        }
    }

    fn bad(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, code, message)
    }

    fn unprocessable(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::UNPROCESSABLE_ENTITY, code, message)
    }

    fn forbidden(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::FORBIDDEN, code, message)
    }

    fn conflict(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, message)
    }

    pub fn into_http_response(self) -> Response {
        (
            self.status,
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({
                "code": self.code,
                "error": self.message,
            })),
        )
            .into_response()
    }
}

pub fn relay_denied() -> Response {
    SecretEnvError::forbidden(
        "direct_connection_required",
        "私密写入 .env 仅在直接连接该执行内核时可用。",
    )
    .into_http_response()
}

fn unsupported_platform_response() -> Response {
    SecretEnvError::new(
        StatusCode::NOT_IMPLEMENTED,
        "unsupported_platform",
        "当前系统暂不支持私密写入 .env",
    )
    .into_http_response()
}

fn ensure_direct_writable(
    state: &AppState,
    credential: &Credential,
    headers: &HeaderMap,
) -> Result<(), Response> {
    if !crate::memory_guard::api::direct_writable(
        state,
        credential,
        crate::memory_guard::api::relayed(headers),
    ) {
        return Err(relay_denied());
    }
    Ok(())
}

fn json_no_store<T: Serialize>(value: T) -> Response {
    ([(header::CACHE_CONTROL, "no-store")], Json(value)).into_response()
}

/// `GET /api/v1/sessions/{id}/secret-env`
pub async fn http_query(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !available() {
        return unsupported_platform_response();
    }
    if let Err(denied) = ensure_direct_writable(&state, &credential, &headers) {
        return denied;
    }
    let roots = match resolve_session_roots(&state, &id) {
        Ok(roots) => roots,
        Err(err) => return err.into_http_response(),
    };
    if !roots.running {
        return json_no_store(SecretEnvQueryResponse {
            available: false,
            reason: Some("会话已结束，不能写入密钥".into()),
            is_git: false,
            files: Vec::new(),
        });
    }
    tokio::task::spawn_blocking(move || {
        match inspect_project(
            &state.store,
            &roots.work_root,
            roots.base_project.as_deref(),
        ) {
            Ok(resp) => json_no_store(resp),
            Err(err) => err.into_http_response(),
        }
    })
    .await
    .unwrap_or_else(|_| {
        SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "读取环境文件状态失败",
        )
        .into_http_response()
    })
}

/// `POST /api/v1/sessions/{id}/secret-env`
pub async fn http_write(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    AxumPath(id): AxumPath<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    if !available() {
        return unsupported_platform_response();
    }
    if let Err(denied) = ensure_direct_writable(&state, &credential, &headers) {
        return denied;
    }
    let is_json = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|ct| {
            let media = ct.split(';').next().unwrap_or("").trim();
            media.eq_ignore_ascii_case("application/json")
        });
    if !is_json {
        return SecretEnvError::new(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "invalid_content_type",
            "请求格式有误",
        )
        .into_http_response();
    }

    let roots = match resolve_session_roots(&state, &id) {
        Ok(roots) => roots,
        Err(err) => return err.into_http_response(),
    };
    if !roots.running {
        return SecretEnvError::conflict("session_ended", "会话已结束，不能写入密钥")
            .into_http_response();
    }

    let bytes = match to_bytes(body, MAX_REQUEST_BODY_BYTES).await {
        Ok(b) => b,
        Err(_) => {
            return SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                "value_too_large",
                "内容超过 8 KB 上限，请改用文件编辑",
            )
            .into_http_response();
        }
    };
    let mut raw = bytes.to_vec();
    drop(bytes);
    let parsed = serde_json::from_slice::<WriteSecretPayload>(&raw);
    raw.fill(0);
    let payload = match parsed {
        Ok(p) => p,
        Err(_) => {
            return SecretEnvError::bad("invalid_request", "请求格式有误").into_http_response();
        }
    };

    // 會話必須仍在執行中且通過現有 HTTP 輸入權核對（已結束則拒絕寫入，另一台設備握有輸入權時回 409 input_control_required）。
    let running_runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .filter(|rt| rt.info.lock().unwrap().status == "running");
    let Some(runtime) = running_runtime else {
        return SecretEnvError::conflict("session_ended", "会话已结束，不能写入密钥")
            .into_http_response();
    };
    if let Err(conflict) = crate::http::require_input(
        &runtime,
        &credential,
        &headers,
        payload.page.as_deref(),
        payload.owner_key.as_deref(),
    ) {
        return conflict;
    }

    tokio::task::spawn_blocking(move || {
        match write_secret(
            Some(&state.store),
            &roots.work_root,
            roots.base_project.as_deref(),
            &payload.file,
            &payload.name,
            &payload.value,
            payload.expect,
            payload.add_to_gitignore,
        ) {
            Ok(done) => json_no_store(done),
            Err(err) => err.into_http_response(),
        }
    })
    .await
    .unwrap_or_else(|_| {
        SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            "写入文件失败",
        )
        .into_http_response()
    })
}

struct SessionRoots {
    work_root: PathBuf,
    base_project: Option<PathBuf>,
    running: bool,
}

fn resolve_session_roots(state: &AppState, id: &str) -> Result<SessionRoots, SecretEnvError> {
    match state.sessions.secret_env_session(id) {
        Ok(SessionLookup::Found {
            work_root,
            base_project,
            running,
        }) => Ok(SessionRoots {
            work_root,
            base_project,
            running,
        }),
        Ok(SessionLookup::NotFound) => Err(SecretEnvError::new(
            StatusCode::NOT_FOUND,
            "session_not_found",
            "会话不存在",
        )),
        Ok(SessionLookup::WorktreeMissing) => Err(SecretEnvError::conflict(
            "worktree_missing",
            "该会话的工作树已移除或不存在，不能写入密钥",
        )),
        Err(_) => Err(SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "session_lookup_failed",
            "读取会话状态失败",
        )),
    }
}

/// 檢查檔名是否為合法的 `.env` 或 `.env.<英數、點、底線、連字號>`，並拒絕範本與暫存檔。
pub fn validate_env_filename(name: &str) -> Result<(), SecretEnvError> {
    if name.is_empty()
        || name.len() > 128
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return Err(SecretEnvError::unprocessable(
            "invalid_filename",
            "文件名无效，仅允许项目根目录下的 .env 或 .env.<名称>",
        ));
    }
    if name == ".env" {
        return Ok(());
    }
    let Some(suffix) = name.strip_prefix(".env.") else {
        return Err(SecretEnvError::unprocessable(
            "invalid_filename",
            "文件名无效，仅允许项目根目录下的 .env 或 .env.<名称>",
        ));
    };
    if suffix.is_empty()
        || suffix.starts_with('.')
        || suffix.ends_with('.')
        || suffix.contains("..")
        || !suffix
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err(SecretEnvError::unprocessable(
            "invalid_filename",
            "文件名无效，仅允许项目根目录下的 .env 或 .env.<名称>",
        ));
    }
    if is_template_env_suffix(suffix) {
        return Err(SecretEnvError::unprocessable(
            "template_rejected",
            "不能向模板文件写入密钥，请改选 .env 或其他环境文件",
        ));
    }
    if is_temp_or_backup_suffix(suffix) {
        return Err(SecretEnvError::unprocessable(
            "invalid_filename",
            "不能向临时或备份文件写入密钥",
        ));
    }
    Ok(())
}

fn is_template_env_suffix(suffix: &str) -> bool {
    suffix
        .split(['.', '_', '-'])
        .filter(|s| !s.is_empty())
        .any(|part| {
            matches!(
                part.to_ascii_lowercase().as_str(),
                "example"
                    | "examples"
                    | "sample"
                    | "samples"
                    | "template"
                    | "templates"
                    | "tmpl"
                    | "tpl"
                    | "dist"
                    | "default"
                    | "defaults"
                    | "schema"
            )
        })
}

fn is_temp_or_backup_suffix(suffix: &str) -> bool {
    let lower = suffix.to_ascii_lowercase();
    lower.ends_with(".tmp")
        || lower.ends_with(".bak")
        || lower.ends_with(".swp")
        || lower.ends_with(".swo")
        || lower.ends_with(".orig")
        || matches!(lower.as_str(), "tmp" | "bak" | "swp" | "swo" | "orig")
        || lower.contains(".tap-")
}

/// 檢查環境變數鍵名：`^[A-Z_][A-Z0-9_]{0,127}$`，並拒絕會影響程式載入或執行環境的名稱。
pub fn validate_secret_key_name(name: &str) -> Result<(), SecretEnvError> {
    if name.is_empty() {
        return Err(SecretEnvError::unprocessable(
            "invalid_key_name",
            "请输入变量名称",
        ));
    }
    let bytes = name.as_bytes();
    if bytes.len() > 128
        || !(bytes[0].is_ascii_uppercase() || bytes[0] == b'_')
        || !bytes[1..]
            .iter()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || *b == b'_')
    {
        return Err(SecretEnvError::unprocessable(
            "invalid_key_name",
            "变量名称格式有误，仅允许大写字母、数字与下划线，且不能以数字开头",
        ));
    }
    if is_blocked_loader_key(name) {
        return Err(SecretEnvError::unprocessable(
            "forbidden_key_name",
            "不允许写入影响程序加载或运行环境的变量名称",
        ));
    }
    Ok(())
}

fn is_blocked_loader_key(name: &str) -> bool {
    if name == "_"
        || name.starts_with("LD_")
        || name.starts_with("DYLD_")
        || name.starts_with("GLIBC_")
        || name.starts_with("GIT_")
        || name.starts_with("BASH_FUNC_")
        || name.starts_with("TAP_CODE_")
    {
        return true;
    }
    matches!(
        name,
        "PATH"
            | "PATHEXT"
            | "COMSPEC"
            | "SYSTEMROOT"
            | "WINDIR"
            | "USERPROFILE"
            | "APPDATA"
            | "LOCALAPPDATA"
            | "PSMODULEPATH"
            | "MANPATH"
            | "INFOPATH"
            | "CDPATH"
            | "FPATH"
            | "MAILPATH"
            | "IFS"
            | "ENV"
            | "BASH_ENV"
            | "ZDOTDIR"
            | "SHELL"
            | "SHELLOPTS"
            | "BASHOPTS"
            | "PROMPT_COMMAND"
            | "PS4"
            | "GLOBIGNORE"
            | "HOME"
            | "USER"
            | "LOGNAME"
            | "TMPDIR"
            | "TMP"
            | "TEMP"
            | "PWD"
            | "OLDPWD"
            | "SHLVL"
            | "NODE_OPTIONS"
            | "NODE_PATH"
            | "NODE_EXTRA_CA_CERTS"
            | "NODE_REDIRECT_WARNINGS"
            | "PYTHONPATH"
            | "PYTHONSTARTUP"
            | "PYTHONHOME"
            | "PYTHONINSPECT"
            | "PYTHONEXECUTABLE"
            | "RUBYOPT"
            | "RUBYLIB"
            | "GEM_HOME"
            | "GEM_PATH"
            | "PERL5OPT"
            | "PERL5LIB"
            | "PERLLIB"
            | "PHP_INI_SCAN_DIR"
            | "JAVA_TOOL_OPTIONS"
            | "JDK_JAVA_OPTIONS"
            | "_JAVA_OPTIONS"
            | "CLASSPATH"
            | "RUSTC_WRAPPER"
            | "RUSTC_WORKSPACE_WRAPPER"
            | "RUSTFLAGS"
            | "CARGO_BUILD_RUSTC"
            | "CARGO_BUILD_RUSTC_WRAPPER"
            | "CARGO_TARGET_DIR"
            | "GOFLAGS"
            | "CGO_CFLAGS"
            | "CGO_LDFLAGS"
            | "DOTNET_STARTUP_HOOKS"
            | "COR_PROFILER"
            | "CORECLR_PROFILER"
            | "OPENSSL_CONF"
            | "OPENSSL_ENGINES"
            | "OPENSSL_MODULES"
            | "SSL_CERT_FILE"
            | "SSL_CERT_DIR"
            | "CURL_CA_BUNDLE"
            | "REQUESTS_CA_BUNDLE"
            | "SSH_AUTH_SOCK"
            | "SSH_ASKPASS"
            | "SSH_ASKPASS_REQUIRE"
            | "HTTP_PROXY"
            | "HTTPS_PROXY"
            | "ALL_PROXY"
            | "NO_PROXY"
    )
}

fn is_safe_unquoted_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(
            b,
            b'_' | b'.' | b'/' | b'+' | b'=' | b':' | b'@' | b'%' | b'-'
        )
}

/// 正規化並格式化要寫入 `.env` 的值：
/// - 去除頭尾空白與換行；
/// - 上限 8 KB；
/// - 含中間換行、單引號或控制字元時拒絕並提示改用檔案編輯；
/// - 只含安全字元時不加引號，其餘以單引號包住。
fn format_dotenv_secret_value(secret: &SecretValue) -> Result<ZeroizingBytes, SecretEnvError> {
    let trimmed = secret.as_str().trim();
    if trimmed.is_empty() {
        return Err(SecretEnvError::unprocessable("empty_value", "请输入内容"));
    }
    if trimmed.len() > MAX_SECRET_VALUE_BYTES {
        return Err(SecretEnvError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "value_too_large",
            "内容超过 8 KB 上限，请改用文件编辑",
        ));
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Err(SecretEnvError::unprocessable(
            "multiline_rejected",
            "内容不能包含换行，请改用文件编辑",
        ));
    }
    if trimmed.contains('\'') {
        return Err(SecretEnvError::unprocessable(
            "single_quote_rejected",
            "内容包含单引号，请改用文件编辑",
        ));
    }
    if trimmed
        .chars()
        .any(|ch| ch == '\0' || (ch.is_control() && ch != ' '))
    {
        return Err(SecretEnvError::unprocessable(
            "control_char_rejected",
            "内容包含控制字符，请改用文件编辑",
        ));
    }

    if trimmed.bytes().all(is_safe_unquoted_byte) {
        Ok(ZeroizingBytes(trimmed.as_bytes().to_vec()))
    } else {
        let mut out = Vec::with_capacity(trimmed.len() + 2);
        out.push(b'\'');
        out.extend_from_slice(trimmed.as_bytes());
        out.push(b'\'');
        Ok(ZeroizingBytes(out))
    }
}

struct ZeroizingBytes(Vec<u8>);

impl Drop for ZeroizingBytes {
    fn drop(&mut self) {
        self.0.fill(0);
        self.0.clear();
    }
}

#[derive(Debug, Clone)]
struct DotenvEntry {
    key: String,
    value_start: usize,
    value_end: usize,
    trailing_text_after_quote: bool,
}

#[derive(Debug, Clone)]
struct ParsedDotenv {
    entries: Vec<DotenvEntry>,
    unique_keys: Vec<String>,
    duplicate_keys: Vec<String>,
}

/// 解析 `.env` 原始 UTF-8 文本，保留每個頂層鍵的值位元組區間（`value_start..value_end`），
/// 支援開頭 UTF-8 BOM（識別第一個鍵且保留 BOM 位元組）、空行、`#` 註解、`export` 前綴、行尾 `#` 註解、
/// 單引號／雙引號／反引號（含跨行引號值）以及 CRLF／無結尾換行。
fn parse_dotenv(src: &str) -> Result<ParsedDotenv, SecretEnvError> {
    let bytes = src.as_bytes();
    let len = bytes.len();
    let mut pos = if bytes.starts_with(&UTF8_BOM) { 3 } else { 0 };
    let mut entries = Vec::new();

    while pos < len {
        // 略過行首水平空白。
        while pos < len && matches!(bytes[pos], b' ' | b'\t') {
            pos += 1;
        }
        if pos >= len {
            break;
        }
        if bytes[pos] == b'\r' || bytes[pos] == b'\n' {
            pos = skip_newline(bytes, pos);
            continue;
        }
        if bytes[pos] == b'#' {
            pos = skip_to_next_line(bytes, pos);
            continue;
        }

        // 可選 `export` 前綴（後接空白或 Tab）。
        let line_content_start = pos;
        if bytes[pos..].starts_with(b"export")
            && pos + 6 < len
            && matches!(bytes[pos + 6], b' ' | b'\t')
        {
            let mut after_export = pos + 6;
            while after_export < len && matches!(bytes[after_export], b' ' | b'\t') {
                after_export += 1;
            }
            // 確認後面真的是 `KEY=` 而不是單純一行文字。
            if after_export < len
                && (bytes[after_export].is_ascii_alphabetic() || bytes[after_export] == b'_')
            {
                pos = after_export;
            }
        }

        // 讀取鍵名 `[A-Za-z_][A-Za-z0-9_]*`。
        if !(bytes[pos].is_ascii_alphabetic() || bytes[pos] == b'_') {
            pos = skip_to_next_line(bytes, line_content_start);
            continue;
        }
        let key_start = pos;
        pos += 1;
        while pos < len && (bytes[pos].is_ascii_alphanumeric() || bytes[pos] == b'_') {
            pos += 1;
        }
        let key_end = pos;

        while pos < len && matches!(bytes[pos], b' ' | b'\t') {
            pos += 1;
        }
        if pos >= len || bytes[pos] != b'=' {
            // 非 `KEY=` 賦值列，原樣跳至下一行。
            pos = skip_to_next_line(bytes, pos);
            continue;
        }
        pos += 1; // 跳過 '='
        let after_eq = pos;

        while pos < len && matches!(bytes[pos], b' ' | b'\t') {
            pos += 1;
        }

        if pos >= len || matches!(bytes[pos], b'\r' | b'\n') {
            entries.push(DotenvEntry {
                key: src[key_start..key_end].to_owned(),
                value_start: after_eq,
                value_end: pos,
                trailing_text_after_quote: false,
            });
            pos = skip_newline(bytes, pos);
            continue;
        }

        if bytes[pos] == b'#' {
            // `KEY= # comment`：保留 `=` 後的空白與 `# comment` 在 suffix 中。
            entries.push(DotenvEntry {
                key: src[key_start..key_end].to_owned(),
                value_start: after_eq,
                value_end: after_eq,
                trailing_text_after_quote: false,
            });
            pos = skip_to_next_line(bytes, pos);
            continue;
        }

        let val_token_start = pos;
        if matches!(bytes[pos], b'\'' | b'"' | b'`') {
            let quote = bytes[pos];
            pos += 1;
            let mut closed = false;
            while pos < len {
                let b = bytes[pos];
                if b == b'\\' && quote != b'\'' {
                    // 雙引號與反引號內允許跳脫下一個位元組（若為 UTF-8 多位元組字元亦不會誤把後續位元組當成 ASCII 引號）。
                    pos += if pos + 1 < len { 2 } else { 1 };
                    continue;
                }
                if b == quote {
                    pos += 1;
                    closed = true;
                    break;
                }
                pos += 1;
            }
            if !closed {
                return Err(SecretEnvError::unprocessable(
                    "malformed_env_file",
                    "目标文件存在未闭合的引号，请改用文件编辑",
                ));
            }
            let val_token_end = pos;
            let line_end = find_line_content_end(bytes, val_token_end);
            let mut after_quote = val_token_end;
            while after_quote < line_end && matches!(bytes[after_quote], b' ' | b'\t') {
                after_quote += 1;
            }
            let trailing_text_after_quote = after_quote < line_end && bytes[after_quote] != b'#';
            pos = skip_newline(bytes, line_end);
            entries.push(DotenvEntry {
                key: src[key_start..key_end].to_owned(),
                value_start: val_token_start,
                value_end: val_token_end,
                trailing_text_after_quote,
            });
        } else {
            // 未加引號的值：掃描至行尾，若遇「水平空白 + `#`」則視為行內註解起點並保留該空白與註解。
            let line_end = find_line_content_end(bytes, pos);
            let mut val_end = line_end;
            let mut i = pos;
            while i < line_end {
                if bytes[i] == b'#' && i > pos && matches!(bytes[i - 1], b' ' | b'\t') {
                    val_end = i - 1;
                    while val_end > pos && matches!(bytes[val_end - 1], b' ' | b'\t') {
                        val_end -= 1;
                    }
                    break;
                }
                i += 1;
            }
            if val_end == line_end {
                while val_end > pos && matches!(bytes[val_end - 1], b' ' | b'\t') {
                    val_end -= 1;
                }
            }
            entries.push(DotenvEntry {
                key: src[key_start..key_end].to_owned(),
                value_start: val_token_start,
                value_end: val_end,
                trailing_text_after_quote: false,
            });
            pos = skip_newline(bytes, line_end);
        }
    }

    let mut counts: HashMap<&str, usize> = HashMap::new();
    let mut unique_keys = Vec::new();
    for entry in &entries {
        let count = counts.entry(entry.key.as_str()).or_insert(0);
        if *count == 0 {
            unique_keys.push(entry.key.clone());
        }
        *count += 1;
    }
    let mut duplicate_keys = Vec::new();
    for key in &unique_keys {
        if counts.get(key.as_str()).copied().unwrap_or(0) > 1 {
            duplicate_keys.push(key.clone());
        }
    }

    Ok(ParsedDotenv {
        entries,
        unique_keys,
        duplicate_keys,
    })
}

fn find_line_content_end(bytes: &[u8], mut pos: usize) -> usize {
    let len = bytes.len();
    while pos < len && !matches!(bytes[pos], b'\r' | b'\n') {
        pos += 1;
    }
    pos
}

fn skip_newline(bytes: &[u8], pos: usize) -> usize {
    if pos >= bytes.len() {
        bytes.len()
    } else if bytes[pos] == b'\r' {
        if pos + 1 < bytes.len() && bytes[pos + 1] == b'\n' {
            pos + 2
        } else {
            pos + 1
        }
    } else if bytes[pos] == b'\n' {
        pos + 1
    } else {
        pos
    }
}

fn skip_to_next_line(bytes: &[u8], pos: usize) -> usize {
    skip_newline(bytes, find_line_content_end(bytes, pos))
}

fn detect_newline(src: &str) -> &'static [u8] {
    let bytes = src.as_bytes();
    for i in 0..bytes.len() {
        if bytes[i] == b'\n' {
            if i > 0 && bytes[i - 1] == b'\r' {
                return b"\r\n";
            }
            return b"\n";
        }
    }
    b"\n"
}

/// 在既有 `.env` 位元組內容上單鍵就地更新或附加（不改變其他任何位元組、BOM、註解、換行格式或結尾）。
fn apply_dotenv_edit(
    existing: &str,
    key: &str,
    formatted_value: &[u8],
) -> Result<(ZeroizingBytes, SecretWriteAction), SecretEnvError> {
    let parsed = parse_dotenv(existing)?;
    let matches: Vec<&DotenvEntry> = parsed.entries.iter().filter(|e| e.key == key).collect();
    if matches.len() > 1 {
        return Err(SecretEnvError::conflict(
            "duplicate_key",
            format!("文件中存在多个同名键 {key}，请改用文件编辑"),
        ));
    }

    if let Some(target) = matches.first() {
        if target.trailing_text_after_quote {
            return Err(SecretEnvError::unprocessable(
                "malformed_env_value",
                format!("键 {key} 的引号后含有额外内容，请改用文件编辑"),
            ));
        }
        let src = existing.as_bytes();
        let mut out = Vec::with_capacity(
            src.len() - (target.value_end - target.value_start) + formatted_value.len(),
        );
        out.extend_from_slice(&src[..target.value_start]);
        out.extend_from_slice(formatted_value);
        out.extend_from_slice(&src[target.value_end..]);
        Ok((ZeroizingBytes(out), SecretWriteAction::Replaced))
    } else {
        let src = existing.as_bytes();
        let nl = detect_newline(existing);
        let mut out = Vec::with_capacity(src.len() + key.len() + formatted_value.len() + 6);
        if src.is_empty() || src == UTF8_BOM {
            out.extend_from_slice(src);
            out.extend_from_slice(key.as_bytes());
            out.push(b'=');
            out.extend_from_slice(formatted_value);
            out.push(b'\n');
        } else if src.ends_with(b"\n") {
            out.extend_from_slice(src);
            out.extend_from_slice(key.as_bytes());
            out.push(b'=');
            out.extend_from_slice(formatted_value);
            out.extend_from_slice(nl);
        } else {
            // 原檔沒有結尾換行：在原檔尾補一個同格式換行接新鍵，結尾同樣維持無結尾換行。
            out.extend_from_slice(src);
            out.extend_from_slice(nl);
            out.extend_from_slice(key.as_bytes());
            out.push(b'=');
            out.extend_from_slice(formatted_value);
        }
        Ok((ZeroizingBytes(out), SecretWriteAction::Added))
    }
}

fn verify_expect_matches_action(
    expect: SecretWriteExpect,
    action: SecretWriteAction,
    key_name: &str,
) -> Result<(), SecretEnvError> {
    match (expect, action) {
        (SecretWriteExpect::Add, SecretWriteAction::Added)
        | (SecretWriteExpect::Replace, SecretWriteAction::Replaced) => Ok(()),
        (SecretWriteExpect::Add, SecretWriteAction::Replaced) => Err(SecretEnvError::conflict(
            "key_state_changed",
            format!("文件中已存在同名键 {key_name}，已刷新文件状态，请确认覆写后再保存"),
        )),
        (SecretWriteExpect::Replace, SecretWriteAction::Added) => Err(SecretEnvError::conflict(
            "key_state_changed",
            format!("文件中未找到键 {key_name}，已刷新文件状态，请确认新增后再保存"),
        )),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DirIdentity {
    #[cfg(any(unix, windows))]
    file_id: (u64, u128),
}

fn verify_project_root_dir(project_root: &Path) -> Result<(PathBuf, DirIdentity), SecretEnvError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = fs::symlink_metadata(project_root).map_err(|err| {
            if err.kind() == ErrorKind::NotFound {
                SecretEnvError::new(StatusCode::NOT_FOUND, "project_missing", "项目目录不存在")
            } else {
                SecretEnvError::forbidden("project_inaccessible", "无法访问项目目录")
            }
        })?;
        if meta.file_type().is_symlink() {
            return Err(SecretEnvError::forbidden(
                "project_symlink",
                "项目目录为符号链接，已拒绝写入",
            ));
        }
        if !meta.file_type().is_dir() {
            return Err(SecretEnvError::forbidden(
                "project_not_dir",
                "项目目录不是一般文件夹",
            ));
        }
        let canon = project_root
            .canonicalize()
            .map_err(|_| SecretEnvError::forbidden("project_inaccessible", "无法访问项目目录"))?;
        let id = DirIdentity {
            file_id: (meta.dev(), u128::from(meta.ino())),
        };
        Ok((canon, id))
    }

    #[cfg(windows)]
    {
        use crate::system::access::{verify_dir_no_follow, DirCheck};
        let file_id = match verify_dir_no_follow(project_root) {
            Ok(DirCheck::Ok(id)) => id,
            Ok(DirCheck::ReparsePoint) => {
                return Err(SecretEnvError::forbidden(
                    "project_symlink",
                    "项目目录为符号链接，已拒绝写入",
                ));
            }
            Ok(DirCheck::NotADirectory) => {
                return Err(SecretEnvError::forbidden(
                    "project_not_dir",
                    "项目目录不是一般文件夹",
                ));
            }
            Err(err) if err.kind() == ErrorKind::NotFound => {
                return Err(SecretEnvError::new(
                    StatusCode::NOT_FOUND,
                    "project_missing",
                    "项目目录不存在",
                ));
            }
            Err(_) => {
                return Err(SecretEnvError::forbidden(
                    "project_inaccessible",
                    "无法访问项目目录",
                ));
            }
        };
        let canon =
            crate::winpath::strip_verbatim_path(project_root.canonicalize().map_err(|_| {
                SecretEnvError::forbidden("project_inaccessible", "无法访问项目目录")
            })?);
        match verify_dir_no_follow(&canon) {
            Ok(DirCheck::Ok(canon_id)) if canon_id == file_id => {
                Ok((canon, DirIdentity { file_id: canon_id }))
            }
            Ok(DirCheck::ReparsePoint) => Err(SecretEnvError::forbidden(
                "project_symlink",
                "项目目录为符号链接，已拒绝写入",
            )),
            _ => Err(SecretEnvError::forbidden(
                "project_inaccessible",
                "无法访问项目目录",
            )),
        }
    }

    #[cfg(not(any(unix, windows)))]
    {
        let meta = fs::symlink_metadata(project_root).map_err(|err| {
            if err.kind() == ErrorKind::NotFound {
                SecretEnvError::new(StatusCode::NOT_FOUND, "project_missing", "项目目录不存在")
            } else {
                SecretEnvError::forbidden("project_inaccessible", "无法访问项目目录")
            }
        })?;
        if meta.file_type().is_symlink() {
            return Err(SecretEnvError::forbidden(
                "project_symlink",
                "项目目录为符号链接，已拒绝写入",
            ));
        }
        if !meta.file_type().is_dir() {
            return Err(SecretEnvError::forbidden(
                "project_not_dir",
                "项目目录不是一般文件夹",
            ));
        }
        let canon = project_root
            .canonicalize()
            .map_err(|_| SecretEnvError::forbidden("project_inaccessible", "无法访问项目目录"))?;
        Ok((canon, DirIdentity {}))
    }
}

fn check_pool_boundary(
    store: Option<&crate::storage::Store>,
    work_root: &Path,
    base_project: Option<&Path>,
) -> Result<(), SecretEnvError> {
    let Some(store) = store else {
        return Ok(());
    };
    for candidate in std::iter::once(work_root).chain(base_project) {
        match crate::pool::overlaps_share_or_replica(store, candidate) {
            Ok(Some(PoolOverlapKind::Share)) => {
                return Err(SecretEnvError::forbidden(
                    "pool_share_rejected",
                    "该项目属于共享文件夹，不支持私密写入 .env",
                ));
            }
            Ok(Some(PoolOverlapKind::Replica)) => {
                return Err(SecretEnvError::forbidden(
                    "pool_replica_rejected",
                    "该项目为共享文件夹的远程副本，不支持私密写入 .env",
                ));
            }
            Ok(None) => {}
            Err(_) => {
                return Err(SecretEnvError::forbidden(
                    "pool_check_failed",
                    "无法核对共享文件夹边界，已拒绝写入",
                ));
            }
        }
    }
    Ok(())
}

#[cfg(windows)]
fn windows_empty_hooks_dir() -> Result<PathBuf, SecretEnvError> {
    static HOOKS_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
    let mut guard = HOOKS_DIR.lock().unwrap_or_else(|e| e.into_inner());
    let is_clean_empty_private_dir = |dir: &Path| -> bool {
        crate::system::access::verify_private_path(dir, true).unwrap_or(false)
            && fs::read_dir(dir).is_ok_and(|mut it| it.next().is_none())
    };
    if let Some(existing) = guard.as_ref() {
        if is_clean_empty_private_dir(existing) {
            return Ok(existing.clone());
        }
        let _ = crate::system::access::remove_tree_no_follow(existing);
        *guard = None;
    }
    let base = std::env::temp_dir();
    for _ in 0..8 {
        let candidate = base.join(format!(
            "tap-code-empty-hooks-{}",
            uuid::Uuid::new_v4().simple()
        ));
        match crate::system::access::create_private_dir(&candidate) {
            Ok(()) => {
                if is_clean_empty_private_dir(&candidate) {
                    *guard = Some(candidate.clone());
                    return Ok(candidate);
                }
                let _ = crate::system::access::remove_tree_no_follow(&candidate);
            }
            Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
            Err(_) => break,
        }
    }
    Err(SecretEnvError::forbidden(
        "git_check_failed",
        "无法准备安全的 Git 检查环境，已拒绝写入",
    ))
}

fn git_command(project_root: &Path) -> Result<Command, SecretEnvError> {
    let mut cmd = Command::new("git");
    cmd.arg("-C")
        .arg(project_root)
        .arg("-c")
        .arg("core.fsmonitor=false");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let hooks = windows_empty_hooks_dir()?;
        cmd.creation_flags(CREATE_NO_WINDOW)
            .arg("-c")
            .arg(format!("core.hooksPath={}", hooks.display()));
    }
    #[cfg(not(windows))]
    {
        cmd.args(["-c", "core.hooksPath=/dev/null"]);
    }
    cmd.env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_COMMON_DIR");
    Ok(cmd)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileGitState {
    is_git: bool,
    tracked: bool,
    ignored: bool,
}

fn has_dot_git_entry_or_error(project_root: &Path) -> Result<bool, SecretEnvError> {
    for ancestor in project_root.ancestors() {
        match fs::symlink_metadata(ancestor.join(".git")) {
            Ok(_) => return Ok(true),
            Err(err) if err.kind() == ErrorKind::NotFound => continue,
            Err(_) => {
                return Err(SecretEnvError::forbidden(
                    "git_check_failed",
                    "无法访问项目的 .git 目录，已拒绝写入",
                ));
            }
        }
    }
    Ok(false)
}

fn detect_is_git_worktree(project_root: &Path) -> Result<bool, SecretEnvError> {
    let out = git_command(project_root)?
        .args(["rev-parse", "--is-inside-work-tree"])
        .output()
        .map_err(|_| {
            SecretEnvError::forbidden("git_check_failed", "无法读取项目的 Git 状态，已拒绝写入")
        })?;
    if out.status.success() {
        let text = String::from_utf8_lossy(&out.stdout);
        if text.trim() == "true" {
            return Ok(true);
        }
        return Err(SecretEnvError::forbidden(
            "git_corrupted",
            "检测到 Git 目录但当前路径不是有效的工作区，已拒绝写入",
        ));
    }
    if has_dot_git_entry_or_error(project_root)? {
        return Err(SecretEnvError::forbidden(
            "git_corrupted",
            "检测到 .git 但无法识别 Git 仓库状态，已拒绝写入",
        ));
    }
    let stderr = String::from_utf8_lossy(&out.stderr).to_ascii_lowercase();
    if out.status.code() == Some(128) && stderr.contains("not a git repository") {
        return Ok(false);
    }
    Err(SecretEnvError::forbidden(
        "git_check_failed",
        "无法读取项目的 Git 状态，已拒绝写入",
    ))
}

fn query_file_git_state(
    project_root: &Path,
    is_git: bool,
    file_name: &str,
) -> Result<FileGitState, SecretEnvError> {
    if !is_git {
        return Ok(FileGitState {
            is_git: false,
            tracked: false,
            ignored: true,
        });
    }
    // 1. 先檢查索引中是否存在任何 stage（含已追蹤且同時命中 .gitignore 的檔案）。
    let ls = git_command(project_root)?
        .args(["ls-files", "--stage", "--", file_name])
        .output()
        .map_err(|_| {
            SecretEnvError::forbidden("git_check_failed", "无法读取项目的 Git 状态，已拒绝写入")
        })?;
    if !ls.status.success() {
        return Err(SecretEnvError::forbidden(
            "git_check_failed",
            "无法读取项目的 Git 状态，已拒绝写入",
        ));
    }
    if !ls.stdout.is_empty() {
        return Ok(FileGitState {
            is_git: true,
            tracked: true,
            ignored: false,
        });
    }

    // 2. 未追蹤時檢查是否已被忽略（check-ignore 退出碼 0 為已忽略、1 為未忽略）。
    let ig = git_command(project_root)?
        .args(["check-ignore", "-q", "--", file_name])
        .output()
        .map_err(|_| {
            SecretEnvError::forbidden("git_check_failed", "无法读取项目的 Git 状态，已拒绝写入")
        })?;
    let ignored = match ig.status.code() {
        Some(0) => true,
        Some(1) => false,
        _ => {
            return Err(SecretEnvError::forbidden(
                "git_check_failed",
                "无法读取项目的 Git 状态，已拒绝写入",
            ));
        }
    };
    Ok(FileGitState {
        is_git: true,
        tracked: false,
        ignored,
    })
}

fn etag_of(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

#[cfg(unix)]
fn permissions_others_readable(perms: &fs::Permissions) -> bool {
    use std::os::unix::fs::PermissionsExt;
    (perms.mode() & 0o044) != 0
}

#[cfg(unix)]
fn sanitize_preserved_permissions(perms: &fs::Permissions) -> fs::Permissions {
    use std::os::unix::fs::PermissionsExt;
    fs::Permissions::from_mode(perms.mode() & 0o777)
}

enum PreservedFileSecurity {
    #[cfg(unix)]
    Unix(fs::Permissions),
    #[cfg(windows)]
    Windows(crate::system::access::WindowsPreservedSecurity),
    #[cfg(not(any(unix, windows)))]
    Other(fs::Permissions),
}

struct OpenedRegularFile {
    content: String,
    etag: [u8; 32],
    others_readable: bool,
    preserved: PreservedFileSecurity,
    #[cfg(any(unix, windows))]
    file_id: (u64, u128),
}

#[derive(Clone, Copy)]
struct FileReadMessages {
    inaccessible: (&'static str, &'static str),
    symlink: (&'static str, &'static str),
    not_regular: (&'static str, &'static str),
    hardlink: (&'static str, &'static str),
    too_large: (&'static str, &'static str),
    readonly: (&'static str, &'static str),
    outside: (&'static str, &'static str),
    binary: (&'static str, &'static str),
}

const ENV_FILE_MESSAGES: FileReadMessages = FileReadMessages {
    inaccessible: ("file_inaccessible", "无法读取目标文件"),
    symlink: ("symlink_rejected", "目标文件为符号链接，已拒绝写入"),
    not_regular: ("not_regular_file", "目标路径不是一般文件，已拒绝写入"),
    hardlink: ("hardlink_rejected", "目标文件存在硬链接，已拒绝写入"),
    too_large: ("file_too_large", "目标文件超过大小上限，请改用文件编辑"),
    readonly: ("readonly_file", "目标文件为只读，无法写入"),
    outside: ("outside_project", "目标文件不在会话项目根目录内"),
    binary: (
        "binary_file",
        "目标文件不是有效的 UTF-8 文本，请改用文件编辑",
    ),
};

const GITIGNORE_FILE_MESSAGES: FileReadMessages = FileReadMessages {
    inaccessible: ("invalid_gitignore", "无法读取项目的 .gitignore"),
    symlink: (
        "invalid_gitignore",
        "项目的 .gitignore 为符号链接，无法自动更新",
    ),
    not_regular: (
        "invalid_gitignore",
        "项目的 .gitignore 不是一般文件，无法自动更新",
    ),
    hardlink: (
        "invalid_gitignore",
        "项目的 .gitignore 存在硬链接，无法自动更新",
    ),
    too_large: (
        "gitignore_too_large",
        "项目的 .gitignore 超过 1 MB 上限，请手动编辑",
    ),
    readonly: (
        "readonly_gitignore",
        "项目的 .gitignore 为只读，无法自动更新",
    ),
    outside: ("invalid_gitignore", "项目的 .gitignore 不在项目根目录内"),
    binary: (
        "invalid_gitignore",
        "项目的 .gitignore 不是有效的 UTF-8 文本",
    ),
};

/// 不跟隨符號連結開啟並讀取一般檔案，核對無硬連結、非唯讀、不超過 1 MB 上限且為有效 UTF-8 文字。
fn read_regular_file_no_follow(
    canon_root: &Path,
    target_path: &Path,
    require_writable: bool,
    msgs: FileReadMessages,
) -> Result<Option<OpenedRegularFile>, SecretEnvError> {
    #[cfg(windows)]
    {
        use crate::system::access::{open_regular_for_secret_env, WindowsOpenRegularError};
        let opened = match open_regular_for_secret_env(target_path, require_writable) {
            Ok(Some(o)) => o,
            Ok(None) => return Ok(None),
            Err(WindowsOpenRegularError::ReparsePoint) => {
                return Err(SecretEnvError::forbidden(msgs.symlink.0, msgs.symlink.1));
            }
            Err(WindowsOpenRegularError::NotRegularFile) => {
                return Err(SecretEnvError::unprocessable(
                    msgs.not_regular.0,
                    msgs.not_regular.1,
                ));
            }
            Err(WindowsOpenRegularError::Hardlink) => {
                return Err(SecretEnvError::forbidden(msgs.hardlink.0, msgs.hardlink.1));
            }
            Err(WindowsOpenRegularError::ReadOnly) => {
                return Err(SecretEnvError::forbidden(msgs.readonly.0, msgs.readonly.1));
            }
            Err(WindowsOpenRegularError::Io) => {
                return Err(SecretEnvError::forbidden(
                    msgs.inaccessible.0,
                    msgs.inaccessible.1,
                ));
            }
        };
        if opened.len > MAX_ENV_FILE_BYTES {
            return Err(SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                msgs.too_large.0,
                msgs.too_large.1,
            ));
        }
        let canon_target =
            crate::winpath::strip_verbatim_path(target_path.canonicalize().map_err(|_| {
                SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1)
            })?);
        if canon_target.parent() != Some(canon_root) {
            return Err(SecretEnvError::forbidden(msgs.outside.0, msgs.outside.1));
        }
        let cap = (opened.len.min(MAX_ENV_FILE_BYTES) as usize).saturating_add(1);
        let mut bytes = Vec::with_capacity(cap);
        opened
            .file
            .take(MAX_ENV_FILE_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1))?;
        if bytes.len() as u64 > MAX_ENV_FILE_BYTES {
            bytes.fill(0);
            return Err(SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                msgs.too_large.0,
                msgs.too_large.1,
            ));
        }
        if bytes.contains(&0) {
            bytes.fill(0);
            return Err(SecretEnvError::unprocessable(msgs.binary.0, msgs.binary.1));
        }
        let etag = etag_of(&bytes);
        let content = match String::from_utf8(bytes) {
            Ok(s) => s,
            Err(err) => {
                let mut bad = err.into_bytes();
                bad.fill(0);
                return Err(SecretEnvError::unprocessable(msgs.binary.0, msgs.binary.1));
            }
        };
        return Ok(Some(OpenedRegularFile {
            content,
            etag,
            others_readable: opened.others_readable,
            preserved: PreservedFileSecurity::Windows(opened.security),
            file_id: opened.id,
        }));
    }

    #[cfg(not(windows))]
    {
        let meta = match fs::symlink_metadata(target_path) {
            Ok(m) => m,
            Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
            Err(_) => {
                return Err(SecretEnvError::forbidden(
                    msgs.inaccessible.0,
                    msgs.inaccessible.1,
                ));
            }
        };
        if meta.file_type().is_symlink() {
            return Err(SecretEnvError::forbidden(msgs.symlink.0, msgs.symlink.1));
        }
        if !meta.file_type().is_file() {
            return Err(SecretEnvError::unprocessable(
                msgs.not_regular.0,
                msgs.not_regular.1,
            ));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.nlink() > 1 {
                return Err(SecretEnvError::forbidden(msgs.hardlink.0, msgs.hardlink.1));
            }
        }
        if meta.len() > MAX_ENV_FILE_BYTES {
            return Err(SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                msgs.too_large.0,
                msgs.too_large.1,
            ));
        }
        if require_writable && meta.permissions().readonly() {
            return Err(SecretEnvError::forbidden(msgs.readonly.0, msgs.readonly.1));
        }

        let canon_target = target_path
            .canonicalize()
            .map_err(|_| SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1))?;
        if canon_target.parent() != Some(canon_root) {
            return Err(SecretEnvError::forbidden(msgs.outside.0, msgs.outside.1));
        }

        let mut opts = fs::OpenOptions::new();
        opts.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.custom_flags(libc::O_NOFOLLOW);
        }
        let file = opts
            .open(target_path)
            .map_err(|_| SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1))?;
        let fd_meta = file
            .metadata()
            .map_err(|_| SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1))?;
        if !fd_meta.file_type().is_file() {
            return Err(SecretEnvError::unprocessable(
                msgs.not_regular.0,
                msgs.not_regular.1,
            ));
        }
        #[cfg(unix)]
        let file_id = {
            use std::os::unix::fs::MetadataExt;
            if fd_meta.nlink() > 1 {
                return Err(SecretEnvError::forbidden(msgs.hardlink.0, msgs.hardlink.1));
            }
            (fd_meta.dev(), u128::from(fd_meta.ino()))
        };
        if fd_meta.len() > MAX_ENV_FILE_BYTES {
            return Err(SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                msgs.too_large.0,
                msgs.too_large.1,
            ));
        }
        if require_writable && fd_meta.permissions().readonly() {
            return Err(SecretEnvError::forbidden(msgs.readonly.0, msgs.readonly.1));
        }

        let cap = (fd_meta.len().min(MAX_ENV_FILE_BYTES) as usize).saturating_add(1);
        let mut bytes = Vec::with_capacity(cap);
        file.take(MAX_ENV_FILE_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| SecretEnvError::forbidden(msgs.inaccessible.0, msgs.inaccessible.1))?;
        if bytes.len() as u64 > MAX_ENV_FILE_BYTES {
            bytes.fill(0);
            return Err(SecretEnvError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                msgs.too_large.0,
                msgs.too_large.1,
            ));
        }
        if bytes.contains(&0) {
            bytes.fill(0);
            return Err(SecretEnvError::unprocessable(msgs.binary.0, msgs.binary.1));
        }
        let etag = etag_of(&bytes);
        let content = match String::from_utf8(bytes) {
            Ok(s) => s,
            Err(err) => {
                let mut bad = err.into_bytes();
                bad.fill(0);
                return Err(SecretEnvError::unprocessable(msgs.binary.0, msgs.binary.1));
            }
        };

        let perms = fd_meta.permissions();
        #[cfg(unix)]
        let others_readable = permissions_others_readable(&perms);
        #[cfg(not(unix))]
        let others_readable = false;
        #[cfg(unix)]
        let preserved = PreservedFileSecurity::Unix(perms);
        #[cfg(not(unix))]
        let preserved = PreservedFileSecurity::Other(perms);

        Ok(Some(OpenedRegularFile {
            content,
            etag,
            others_readable,
            preserved,
            #[cfg(unix)]
            file_id,
        }))
    }
}

fn read_existing_env_file(
    canon_root: &Path,
    target_path: &Path,
    require_writable: bool,
) -> Result<Option<OpenedRegularFile>, SecretEnvError> {
    read_regular_file_no_follow(canon_root, target_path, require_writable, ENV_FILE_MESSAGES)
}

/// 查詢會話專案根目錄下可選的 `.env` 與既有 `.env.*` 清單（只回檔名、鍵名與狀態，絕不回傳任何值，亦不修改權限）。
pub fn inspect_project(
    store: &crate::storage::Store,
    work_root: &Path,
    base_project: Option<&Path>,
) -> Result<SecretEnvQueryResponse, SecretEnvError> {
    if !available() {
        return Ok(SecretEnvQueryResponse {
            available: false,
            reason: Some("当前系统暂不支持私密写入 .env".into()),
            is_git: false,
            files: Vec::new(),
        });
    }
    if let Err(err) = check_pool_boundary(Some(store), work_root, base_project) {
        return Ok(SecretEnvQueryResponse {
            available: false,
            reason: Some(err.message),
            is_git: false,
            files: Vec::new(),
        });
    }
    let (canon_root, _) = match verify_project_root_dir(work_root) {
        Ok(ok) => ok,
        Err(err) => {
            return Ok(SecretEnvQueryResponse {
                available: false,
                reason: Some(err.message),
                is_git: false,
                files: Vec::new(),
            });
        }
    };
    let is_git = match detect_is_git_worktree(&canon_root) {
        Ok(v) => v,
        Err(err) => {
            return Ok(SecretEnvQueryResponse {
                available: false,
                reason: Some(err.message),
                is_git: false,
                files: Vec::new(),
            });
        }
    };

    let mut names = BTreeSet::new();
    names.insert(".env".to_owned());
    if let Ok(entries) = fs::read_dir(&canon_root) {
        for entry in entries.flatten() {
            let Ok(raw_name) = entry.file_name().into_string() else {
                continue;
            };
            if raw_name == ".env" {
                continue;
            }
            if raw_name.starts_with(".env.") && validate_env_filename(&raw_name).is_ok() {
                names.insert(raw_name);
            }
        }
    }

    let mut ordered: Vec<String> = Vec::with_capacity(names.len());
    ordered.push(".env".to_owned());
    for name in names {
        if name != ".env" {
            ordered.push(name);
        }
    }

    let mut files = Vec::with_capacity(ordered.len());
    for name in ordered {
        let target_path = canon_root.join(&name);
        #[cfg(windows)]
        let (exists_on_disk, disk_others_readable) = {
            let exists = crate::system::access::inspect_path_no_follow(&target_path)
                .ok()
                .flatten()
                .is_some();
            let readable = exists && crate::system::access::path_others_readable(&target_path);
            (exists, readable)
        };
        #[cfg(not(windows))]
        let (exists_on_disk, disk_others_readable) = {
            let disk_meta = fs::symlink_metadata(&target_path).ok();
            let exists = disk_meta.is_some();
            #[cfg(unix)]
            let readable = disk_meta
                .as_ref()
                .filter(|m| m.file_type().is_file())
                .is_some_and(|m| permissions_others_readable(&m.permissions()));
            #[cfg(not(unix))]
            let readable = false;
            (exists, readable)
        };

        let git_state = match query_file_git_state(&canon_root, is_git, &name) {
            Ok(s) => s,
            Err(err) => {
                files.push(SecretEnvFileInfo {
                    name,
                    exists: exists_on_disk,
                    keys: Vec::new(),
                    duplicate_keys: Vec::new(),
                    ignored: false,
                    others_readable: disk_others_readable,
                    available: false,
                    reason: Some(err.message),
                });
                continue;
            }
        };
        if git_state.tracked {
            files.push(SecretEnvFileInfo {
                name,
                exists: exists_on_disk,
                keys: Vec::new(),
                duplicate_keys: Vec::new(),
                ignored: false,
                others_readable: disk_others_readable,
                available: false,
                reason: Some("该文件已被 Git 追踪，不能写入密钥".into()),
            });
            continue;
        }
        match read_existing_env_file(&canon_root, &target_path, true) {
            Ok(None) => {
                files.push(SecretEnvFileInfo {
                    name,
                    exists: false,
                    keys: Vec::new(),
                    duplicate_keys: Vec::new(),
                    ignored: git_state.ignored,
                    others_readable: false,
                    available: true,
                    reason: None,
                });
            }
            Ok(Some(mut opened)) => {
                let others_readable = opened.others_readable;
                let parsed = parse_dotenv(&opened.content);
                // 讀完鍵名後立即抹除記憶體中的檔案原文（含既有私密值）。
                unsafe {
                    opened.content.as_bytes_mut().fill(0);
                }
                opened.content.clear();
                match parsed {
                    Ok(p) => files.push(SecretEnvFileInfo {
                        name,
                        exists: true,
                        keys: p.unique_keys,
                        duplicate_keys: p.duplicate_keys,
                        ignored: git_state.ignored,
                        others_readable,
                        available: true,
                        reason: None,
                    }),
                    Err(err) => files.push(SecretEnvFileInfo {
                        name,
                        exists: true,
                        keys: Vec::new(),
                        duplicate_keys: Vec::new(),
                        ignored: git_state.ignored,
                        others_readable,
                        available: false,
                        reason: Some(err.message),
                    }),
                }
            }
            Err(err) => {
                files.push(SecretEnvFileInfo {
                    name,
                    exists: exists_on_disk,
                    keys: Vec::new(),
                    duplicate_keys: Vec::new(),
                    ignored: git_state.ignored,
                    others_readable: disk_others_readable,
                    available: false,
                    reason: Some(err.message),
                });
            }
        }
    }

    Ok(SecretEnvQueryResponse {
        available: true,
        reason: None,
        is_git,
        files,
    })
}

pub(crate) fn is_own_temp_filename(name: &str) -> bool {
    let Some(rest) = name.strip_prefix(TEMP_FILE_PREFIX) else {
        return false;
    };
    let Some(hex) = rest.strip_suffix(TEMP_FILE_SUFFIX) else {
        return false;
    };
    hex.len() == 32
        && hex
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn ensure_non_symlink_dir(
    path: &Path,
    create_mode_0700: bool,
    label: &str,
) -> Result<(), SecretEnvError> {
    #[cfg(windows)]
    {
        match crate::system::access::inspect_path_no_follow(path) {
            Ok(Some((_, true, _))) => {
                return Err(SecretEnvError::forbidden(
                    "temp_dir_symlink",
                    format!("项目的 {label} 为符号链接，已拒绝写入"),
                ));
            }
            Ok(Some((false, false, _))) => {
                return Err(SecretEnvError::forbidden(
                    "temp_dir_invalid",
                    format!("项目的 {label} 不是文件夹，已拒绝写入"),
                ));
            }
            Ok(Some((true, false, _))) => return Ok(()),
            Ok(None) => {
                let create_res = if create_mode_0700 {
                    crate::system::access::create_private_dir(path)
                } else {
                    fs::DirBuilder::new().create(path)
                };
                match create_res {
                    Ok(()) => {}
                    Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                    Err(e) => return Err(map_write_io_error(&e)),
                }
                match crate::system::access::inspect_path_no_follow(path) {
                    Ok(Some((true, false, _))) => return Ok(()),
                    Ok(Some((_, true, _))) => {
                        return Err(SecretEnvError::forbidden(
                            "temp_dir_symlink",
                            format!("项目的 {label} 为符号链接，已拒绝写入"),
                        ));
                    }
                    _ => {
                        return Err(SecretEnvError::forbidden(
                            "temp_dir_invalid",
                            format!("项目的 {label} 不是文件夹，已拒绝写入"),
                        ));
                    }
                }
            }
            Err(err) => return Err(map_write_io_error(&err)),
        }
    }

    #[cfg(not(windows))]
    {
        match fs::symlink_metadata(path) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(SecretEnvError::forbidden(
                        "temp_dir_symlink",
                        format!("项目的 {label} 为符号链接，已拒绝写入"),
                    ));
                }
                if !meta.file_type().is_dir() {
                    return Err(SecretEnvError::forbidden(
                        "temp_dir_invalid",
                        format!("项目的 {label} 不是文件夹，已拒绝写入"),
                    ));
                }
            }
            Err(err) if err.kind() == ErrorKind::NotFound => {
                let mut builder = fs::DirBuilder::new();
                #[cfg(unix)]
                if create_mode_0700 {
                    use std::os::unix::fs::DirBuilderExt;
                    builder.mode(0o700);
                }
                #[cfg(not(unix))]
                let _ = create_mode_0700;
                match builder.create(path) {
                    Ok(()) => {}
                    Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                    Err(e) => return Err(map_write_io_error(&e)),
                }
                let meta = fs::symlink_metadata(path).map_err(|e| map_write_io_error(&e))?;
                if meta.file_type().is_symlink() {
                    return Err(SecretEnvError::forbidden(
                        "temp_dir_symlink",
                        format!("项目的 {label} 为符号链接，已拒绝写入"),
                    ));
                }
                if !meta.file_type().is_dir() {
                    return Err(SecretEnvError::forbidden(
                        "temp_dir_invalid",
                        format!("项目的 {label} 不是文件夹，已拒绝写入"),
                    ));
                }
            }
            Err(err) => return Err(map_write_io_error(&err)),
        }
        Ok(())
    }
}

/// 準備 `<專案根>/.tap-code/tmp/`（`0700`／`OnlyUser`，沿用 `uploads.rs` 建立 `.tap-code/.gitignore` 並核對該目錄已被 Git 忽略；
/// `.tap-code`、`.tap-code/.gitignore` 或 `tmp` 為符號連結或重解析點時一律拒絕），並清掉超過 1 分鐘的自家殘留暫存檔。
fn prepare_secret_temp_dir(canon_root: &Path, is_git: bool) -> Result<PathBuf, SecretEnvError> {
    let tap_dir = canon_root.join(".tap-code");
    ensure_non_symlink_dir(&tap_dir, false, ".tap-code 目录")?;

    let tap_gitignore = tap_dir.join(".gitignore");
    #[cfg(windows)]
    {
        match crate::system::access::inspect_path_no_follow(&tap_gitignore) {
            Ok(Some((false, false, _))) => {}
            Ok(Some(_)) => {
                return Err(SecretEnvError::forbidden(
                    "temp_dir_invalid",
                    "项目的 .tap-code/.gitignore 不是一般文件，已拒绝写入",
                ));
            }
            Ok(None) => {
                let mut opts = fs::OpenOptions::new();
                opts.write(true).create_new(true);
                match opts.open(&tap_gitignore) {
                    Ok(mut f) => {
                        f.write_all(b"# Tap-Code \xe4\xb8\x8a\xe4\xbc\xa0\xe7\xbb\x99 CLI \xe7\x9a\x84\xe6\x96\x87\xe4\xbb\xb6\xef\xbc\x8c\xe4\xb8\x8d\xe8\xbf\x9b\xe7\x89\x88\xe6\x9c\xac\xe6\x8e\xa7\xe5\x88\xb6\n*\n")
                            .map_err(|e| map_write_io_error(&e))?;
                        f.sync_all().map_err(|e| map_write_io_error(&e))?;
                    }
                    Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                    Err(e) => return Err(map_write_io_error(&e)),
                }
                if !matches!(
                    crate::system::access::inspect_path_no_follow(&tap_gitignore),
                    Ok(Some((false, false, _)))
                ) {
                    return Err(SecretEnvError::forbidden(
                        "temp_dir_invalid",
                        "项目的 .tap-code/.gitignore 不是一般文件，已拒绝写入",
                    ));
                }
            }
            Err(err) => return Err(map_write_io_error(&err)),
        }
    }
    #[cfg(not(windows))]
    match fs::symlink_metadata(&tap_gitignore) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(SecretEnvError::forbidden(
                    "temp_dir_invalid",
                    "项目的 .tap-code/.gitignore 不是一般文件，已拒绝写入",
                ));
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {
            let mut opts = fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.custom_flags(libc::O_NOFOLLOW);
            }
            match opts.open(&tap_gitignore) {
                Ok(mut f) => {
                    f.write_all(b"# Tap-Code \xe4\xb8\x8a\xe4\xbc\xa0\xe7\xbb\x99 CLI \xe7\x9a\x84\xe6\x96\x87\xe4\xbb\xb6\xef\xbc\x8c\xe4\xb8\x8d\xe8\xbf\x9b\xe7\x89\x88\xe6\x9c\xac\xe6\x8e\xa7\xe5\x88\xb6\n*\n")
                        .map_err(|e| map_write_io_error(&e))?;
                    f.sync_all().map_err(|e| map_write_io_error(&e))?;
                }
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                    let meta =
                        fs::symlink_metadata(&tap_gitignore).map_err(|e| map_write_io_error(&e))?;
                    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                        return Err(SecretEnvError::forbidden(
                            "temp_dir_invalid",
                            "项目的 .tap-code/.gitignore 不是一般文件，已拒绝写入",
                        ));
                    }
                }
                Err(e) => return Err(map_write_io_error(&e)),
            }
        }
        Err(err) => return Err(map_write_io_error(&err)),
    }

    let tmp_dir = tap_dir.join("tmp");
    ensure_non_symlink_dir(&tmp_dir, true, ".tap-code/tmp 目录")?;

    // 經目錄 handle 不跟隨連結開啟並設定 0700，確保既有目錄亦收緊至僅目前帳號可存取。
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut dir_opts = fs::OpenOptions::new();
        dir_opts
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY);
        let dir_file = dir_opts.open(&tmp_dir).map_err(|_| {
            SecretEnvError::forbidden(
                "temp_dir_symlink",
                "项目的 .tap-code/tmp 目录无法安全打开，已拒绝写入",
            )
        })?;
        let fd_meta = dir_file.metadata().map_err(|e| map_write_io_error(&e))?;
        if !fd_meta.file_type().is_dir() {
            return Err(SecretEnvError::forbidden(
                "temp_dir_invalid",
                "项目的 .tap-code/tmp 不是文件夹，已拒绝写入",
            ));
        }
        dir_file
            .set_permissions(fs::Permissions::from_mode(0o700))
            .map_err(|e| map_write_io_error(&e))?;
    }
    #[cfg(windows)]
    {
        crate::system::access::set_mode(&tmp_dir, 0o700).map_err(|e| map_write_io_error(&e))?;
        match crate::system::access::verify_private_path(&tmp_dir, true) {
            Ok(true) => {}
            Ok(false) => {
                return Err(SecretEnvError::forbidden(
                    "temp_dir_invalid",
                    "项目的 .tap-code/tmp 目录权限或卷类型不满足私密要求，已拒绝写入",
                ));
            }
            Err(e) => return Err(map_write_io_error(&e)),
        }
    }

    if is_git {
        let probe_state =
            query_file_git_state(canon_root, true, ".tap-code/tmp/tap-secret-probe.tmp")?;
        if probe_state.tracked || !probe_state.ignored {
            return Err(SecretEnvError::forbidden(
                "temp_dir_not_ignored",
                "项目的 .tap-code/tmp 目录未被 Git 忽略，已拒绝写入",
            ));
        }
    }

    sweep_stale_temp_files(&tmp_dir, SystemTime::now());
    Ok(tmp_dir)
}

pub(crate) fn sweep_stale_temp_files(tmp_dir: &Path, now: SystemTime) {
    let Ok(entries) = fs::read_dir(tmp_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if !is_own_temp_filename(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            continue;
        }
        let Ok(modified) = meta.modified() else {
            continue;
        };
        if now
            .duration_since(modified)
            .is_ok_and(|age| age > STALE_TEMP_MAX_AGE)
        {
            let _ = fs::remove_file(&path);
        }
    }
}

/// 僅在 `create_new` 成功建立後才啟動的暫存檔清理守衛：若建立失敗，絕不刪除既有同名檔案。
#[derive(Debug)]
struct StagedTempFile {
    path: PathBuf,
    armed: bool,
}

impl StagedTempFile {
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StagedTempFile {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn open_new_temp_file_at(tmp_path: PathBuf) -> std::io::Result<(fs::File, StagedTempFile)> {
    #[cfg(windows)]
    {
        let file = crate::system::access::private_file(&tmp_path)?;
        let guard = StagedTempFile {
            path: tmp_path,
            armed: true,
        };
        return Ok((file, guard));
    }

    #[cfg(not(windows))]
    {
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
            opts.custom_flags(libc::O_NOFOLLOW);
        }
        // 只有在 create_new 成功後才建立 StagedTempFile，因此同名碰撞失敗時不會觸發 remove_file。
        let file = opts.open(&tmp_path)?;
        let guard = StagedTempFile {
            path: tmp_path,
            armed: true,
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        Ok((file, guard))
    }
}

fn create_new_temp_file(tmp_dir: &Path) -> std::io::Result<(fs::File, StagedTempFile)> {
    for _ in 0..8 {
        let name = format!(
            "{TEMP_FILE_PREFIX}{}{TEMP_FILE_SUFFIX}",
            uuid::Uuid::new_v4().simple()
        );
        match open_new_temp_file_at(tmp_dir.join(name)) {
            Ok(created) => return Ok(created),
            Err(err) if err.kind() == ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    }
    Err(std::io::Error::new(
        ErrorKind::AlreadyExists,
        "unable to allocate unique temporary file",
    ))
}

/// 將尚未忽略的目標檔名加入專案根目錄 `.gitignore`（不跟隨連結讀取、限 1 MB、暫存於 `.tap-code/tmp/`、
/// 改名前重新核對身分與內容雜湊），並重新呼叫 `git check-ignore` 驗證已生效。
fn ensure_added_to_gitignore(
    canon_root: &Path,
    tmp_dir: &Path,
    file_name: &str,
) -> Result<(), SecretEnvError> {
    let gitignore_path = canon_root.join(".gitignore");
    let existing =
        read_regular_file_no_follow(canon_root, &gitignore_path, true, GITIGNORE_FILE_MESSAGES)?;

    let entry_line = format!("/{file_name}");
    let new_text = match &existing {
        Some(opened) => {
            let text = &opened.content;
            let nl = if text.contains("\r\n") { "\r\n" } else { "\n" };
            let already_listed = text
                .lines()
                .map(str::trim)
                .any(|line| line == file_name || line == entry_line);
            if already_listed {
                text.clone()
            } else if text.is_empty() || text.as_bytes() == UTF8_BOM {
                format!("{text}{entry_line}\n")
            } else if text.ends_with('\n') {
                format!("{text}{entry_line}{nl}")
            } else {
                format!("{text}{nl}{entry_line}{nl}")
            }
        }
        None => format!("{entry_line}\n"),
    };

    let (mut tmp_file, mut guard) = create_new_temp_file(tmp_dir).map_err(|_| {
        SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "gitignore_write_failed",
            "无法写入项目的 .gitignore",
        )
    })?;
    tmp_file.write_all(new_text.as_bytes()).map_err(|_| {
        SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "gitignore_write_failed",
            "无法写入项目的 .gitignore",
        )
    })?;

    match &existing {
        None => {
            let recheck_before = read_regular_file_no_follow(
                canon_root,
                &gitignore_path,
                true,
                GITIGNORE_FILE_MESSAGES,
            )?;
            if recheck_before.is_some() {
                return Err(SecretEnvError::conflict(
                    "gitignore_modified",
                    "项目的 .gitignore 在保存期间发生变化，请重试",
                ));
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                tmp_file
                    .set_permissions(fs::Permissions::from_mode(0o644))
                    .map_err(|_| {
                        SecretEnvError::new(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "gitignore_write_failed",
                            "无法写入项目的 .gitignore",
                        )
                    })?;
            }
            #[cfg(windows)]
            let tmp_id = {
                let id = crate::system::access::file_handle_id(&tmp_file);
                crate::system::access::apply_project_inherited_dacl_before_create(
                    &tmp_file, canon_root,
                )
                .map_err(|_| {
                    SecretEnvError::new(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "gitignore_write_failed",
                        "无法写入项目的 .gitignore",
                    )
                })?;
                id
            };
            tmp_file.sync_all().map_err(|_| {
                SecretEnvError::new(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "gitignore_write_failed",
                    "无法写入项目的 .gitignore",
                )
            })?;
            drop(tmp_file);
            match crate::system::access::move_no_replace(&guard.path, &gitignore_path) {
                Ok(()) => {
                    guard.disarm();
                    #[cfg(windows)]
                    if let Some(id) = tmp_id {
                        let _ = crate::system::access::restore_project_inherited_dacl_after_create(
                            &gitignore_path,
                            id,
                            canon_root,
                        );
                    }
                }
                Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                    return Err(SecretEnvError::conflict(
                        "gitignore_modified",
                        "项目的 .gitignore 在保存期间发生变化，请重试",
                    ));
                }
                Err(_) => {
                    return Err(SecretEnvError::new(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "gitignore_write_failed",
                        "无法写入项目的 .gitignore",
                    ));
                }
            }
        }
        Some(expected_gi) => {
            let current_gi = read_regular_file_no_follow(
                canon_root,
                &gitignore_path,
                true,
                GITIGNORE_FILE_MESSAGES,
            )?;
            let Some(now_gi) = current_gi else {
                return Err(SecretEnvError::conflict(
                    "gitignore_modified",
                    "项目的 .gitignore 在保存期间发生变化，请重试",
                ));
            };
            #[cfg(any(unix, windows))]
            let id_match = now_gi.file_id == expected_gi.file_id;
            #[cfg(not(any(unix, windows)))]
            let id_match = true;
            if !id_match || now_gi.etag != expected_gi.etag {
                return Err(SecretEnvError::conflict(
                    "gitignore_modified",
                    "项目的 .gitignore 在保存期间发生变化，请重试",
                ));
            }
            #[cfg(windows)]
            let tmp_id = crate::system::access::file_handle_id(&tmp_file);
            match &now_gi.preserved {
                #[cfg(unix)]
                PreservedFileSecurity::Unix(perms) => {
                    tmp_file
                        .set_permissions(sanitize_preserved_permissions(perms))
                        .map_err(|_| {
                            SecretEnvError::new(
                                StatusCode::INTERNAL_SERVER_ERROR,
                                "gitignore_write_failed",
                                "无法写入项目的 .gitignore",
                            )
                        })?;
                }
                #[cfg(windows)]
                PreservedFileSecurity::Windows(security) => {
                    crate::system::access::apply_preserved_security_before_replace(
                        &tmp_file,
                        &guard.path,
                        security,
                    )
                    .map_err(|_| {
                        SecretEnvError::new(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "gitignore_write_failed",
                            "无法写入项目的 .gitignore",
                        )
                    })?;
                }
                #[cfg(not(any(unix, windows)))]
                PreservedFileSecurity::Other(perms) => {
                    tmp_file.set_permissions(perms.clone()).map_err(|_| {
                        SecretEnvError::new(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "gitignore_write_failed",
                            "无法写入项目的 .gitignore",
                        )
                    })?;
                }
            }
            tmp_file.sync_all().map_err(|_| {
                SecretEnvError::new(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "gitignore_write_failed",
                    "无法写入项目的 .gitignore",
                )
            })?;
            drop(tmp_file);
            #[cfg(windows)]
            {
                let PreservedFileSecurity::Windows(security) = &now_gi.preserved;
                crate::system::access::replace_verified_regular_file(
                    &guard.path,
                    &gitignore_path,
                    now_gi.file_id,
                    security,
                )
                .map_err(|_| {
                    SecretEnvError::new(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "gitignore_write_failed",
                        "无法写入项目的 .gitignore",
                    )
                })?;
            }
            #[cfg(not(windows))]
            fs::rename(&guard.path, &gitignore_path).map_err(|_| {
                SecretEnvError::new(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "gitignore_write_failed",
                    "无法写入项目的 .gitignore",
                )
            })?;
            guard.disarm();
            #[cfg(windows)]
            if let (Some(id), PreservedFileSecurity::Windows(security)) =
                (tmp_id, &now_gi.preserved)
            {
                let _ = crate::system::access::restore_preserved_security_after_replace(
                    &gitignore_path,
                    id,
                    canon_root,
                    security,
                );
            }
        }
    }

    sync_directory(canon_root);
    sync_directory(tmp_dir);

    let recheck = query_file_git_state(canon_root, true, file_name)?;
    if recheck.tracked || !recheck.ignored {
        return Err(SecretEnvError::conflict(
            "gitignore_ineffective",
            "更新 .gitignore 后该文件仍未被 Git 忽略，请检查忽略规则",
        ));
    }
    Ok(())
}

fn sync_directory(dir: &Path) {
    #[cfg(unix)]
    if let Ok(d) = fs::File::open(dir) {
        let _ = d.sync_all();
    }
    #[cfg(not(unix))]
    let _ = dir;
}

/// 寫入單一私密鍵至會話專案根目錄的 `.env`／`.env.*`。
#[allow(clippy::too_many_arguments)]
pub fn write_secret(
    store: Option<&crate::storage::Store>,
    work_root: &Path,
    base_project: Option<&Path>,
    file_name: &str,
    key_name: &str,
    secret: &SecretValue,
    expect: SecretWriteExpect,
    add_to_gitignore: bool,
) -> Result<SecretEnvWriteResponse, SecretEnvError> {
    write_secret_inner(
        store,
        work_root,
        base_project,
        file_name,
        key_name,
        secret,
        expect,
        add_to_gitignore,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn write_secret_inner(
    store: Option<&crate::storage::Store>,
    work_root: &Path,
    base_project: Option<&Path>,
    file_name: &str,
    key_name: &str,
    secret: &SecretValue,
    expect: SecretWriteExpect,
    add_to_gitignore: bool,
    mut before_commit_hook: Option<&mut dyn FnMut(usize)>,
) -> Result<SecretEnvWriteResponse, SecretEnvError> {
    if !available() {
        return Err(SecretEnvError::new(
            StatusCode::NOT_IMPLEMENTED,
            "unsupported_platform",
            "当前系统暂不支持私密写入 .env",
        ));
    }

    let file_trimmed = file_name.trim();
    validate_env_filename(file_trimmed)?;
    let key_trimmed = key_name.trim();
    validate_secret_key_name(key_trimmed)?;
    let formatted_value = format_dotenv_secret_value(secret)?;

    check_pool_boundary(store, work_root, base_project)?;
    let (canon_root, root_id) = verify_project_root_dir(work_root)?;
    let is_git = detect_is_git_worktree(&canon_root)?;
    let git_state = query_file_git_state(&canon_root, is_git, file_trimmed)?;
    if git_state.tracked {
        return Err(SecretEnvError::forbidden(
            "git_tracked_rejected",
            "该文件已被 Git 追踪，不能写入密钥",
        ));
    }
    if is_git && !git_state.ignored && !add_to_gitignore {
        return Err(SecretEnvError::conflict(
            "gitignore_required",
            format!("{file_trimmed} 尚未被 Git 忽略，请勾选加入 .gitignore 后再保存"),
        ));
    }

    let _guard = WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());

    // 在鎖內再次核對共享邊界與專案根目錄身分，並準備 `.tap-code/tmp/`（0700）與殘留清理。
    check_pool_boundary(store, work_root, base_project)?;
    let (_, locked_root_id) = verify_project_root_dir(work_root)?;
    if locked_root_id != root_id {
        return Err(SecretEnvError::conflict(
            "root_changed",
            "项目目录在保存期间发生变化，请重试",
        ));
    }
    let locked_is_git = detect_is_git_worktree(&canon_root)?;
    if locked_is_git != is_git {
        return Err(SecretEnvError::conflict(
            "root_changed",
            "项目的 Git 状态在保存期间发生变化，请重试",
        ));
    }
    let locked_git_state = query_file_git_state(&canon_root, is_git, file_trimmed)?;
    if locked_git_state.tracked {
        return Err(SecretEnvError::forbidden(
            "git_tracked_rejected",
            "该文件已被 Git 追踪，不能写入密钥",
        ));
    }
    if is_git && !locked_git_state.ignored && !add_to_gitignore {
        return Err(SecretEnvError::conflict(
            "gitignore_required",
            format!("{file_trimmed} 尚未被 Git 忽略，请勾选加入 .gitignore 后再保存"),
        ));
    }

    let tmp_dir = prepare_secret_temp_dir(&canon_root, is_git)?;
    let target_path = canon_root.join(file_trimmed);
    let mut gitignore_updated = false;

    // 最多兩次嘗試：第一次讀取後若外部程序恰好改過檔案，重讀一次再套用；第二次仍衝突才回 409。
    for attempt in 0..2 {
        // 先完成目標檔的開啟、解析、語法核對與 expect（add / replace）檢查，通過後才更新 .gitignore。
        let mut opened = read_existing_env_file(&canon_root, &target_path, true)?;
        let edit_result = match &opened {
            Some(existing) => apply_dotenv_edit(&existing.content, key_trimmed, &formatted_value.0),
            None => {
                let mut buf = Vec::with_capacity(key_trimmed.len() + formatted_value.0.len() + 2);
                buf.extend_from_slice(key_trimmed.as_bytes());
                buf.push(b'=');
                buf.extend_from_slice(&formatted_value.0);
                buf.push(b'\n');
                Ok((ZeroizingBytes(buf), SecretWriteAction::Added))
            }
        };
        if let Some(existing) = &mut opened {
            unsafe {
                existing.content.as_bytes_mut().fill(0);
            }
            existing.content.clear();
        }
        let (next_bytes, action) = edit_result?;
        verify_expect_matches_action(expect, action, key_trimmed)?;

        if is_git && !gitignore_updated {
            let cur_git_state = query_file_git_state(&canon_root, true, file_trimmed)?;
            if cur_git_state.tracked {
                return Err(SecretEnvError::forbidden(
                    "git_tracked_rejected",
                    "该文件已被 Git 追踪，不能写入密钥",
                ));
            }
            if !cur_git_state.ignored {
                if !add_to_gitignore {
                    return Err(SecretEnvError::conflict(
                        "gitignore_required",
                        format!("{file_trimmed} 尚未被 Git 忽略，请勾选加入 .gitignore 后再保存"),
                    ));
                }
                ensure_added_to_gitignore(&canon_root, &tmp_dir, file_trimmed)?;
            }
            gitignore_updated = true;
        }

        if let Some(hook) = before_commit_hook.as_deref_mut() {
            hook(attempt);
        }

        // 在 `.tap-code/tmp/` 以隨機檔名與 0600 建立暫存檔（僅經 handle 設定權限）。
        let (mut tmp_file, mut cleanup) =
            create_new_temp_file(&tmp_dir).map_err(|e| map_write_io_error(&e))?;
        tmp_file
            .write_all(&next_bytes.0)
            .map_err(|e| map_write_io_error(&e))?;

        let (_, check_root_id) = verify_project_root_dir(work_root)?;
        if check_root_id != root_id {
            return Err(SecretEnvError::conflict(
                "root_changed",
                "项目目录在保存期间发生变化，请重试",
            ));
        }

        match &opened {
            None => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    tmp_file
                        .set_permissions(fs::Permissions::from_mode(0o600))
                        .map_err(|e| map_write_io_error(&e))?;
                }
                tmp_file.sync_all().map_err(|e| map_write_io_error(&e))?;
                drop(tmp_file);

                // 新建檔案：使用不覆蓋的原子改名（Linux renameat2 NOREPLACE、macOS renamex_np EXCL；不支援才退回 hard_link）。
                match crate::system::access::move_no_replace(&cleanup.path, &target_path) {
                    Ok(()) => {
                        cleanup.disarm();
                        sync_directory(&canon_root);
                        sync_directory(&tmp_dir);
                        return Ok(SecretEnvWriteResponse {
                            status: action,
                            file: file_trimmed.to_owned(),
                            name: key_trimmed.to_owned(),
                        });
                    }
                    Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                        if attempt == 0 {
                            continue;
                        }
                        return Err(SecretEnvError::conflict(
                            "concurrent_modification",
                            "文件在保存期间被持续修改，请重试",
                        ));
                    }
                    Err(err) => return Err(map_write_io_error(&err)),
                }
            }
            Some(expected) => {
                // 更新既有檔案：發布前重讀目標檔核對檔案身分與內容雜湊，並以最後一次讀到的最新權限／DACL 經 handle 套用至暫存檔。
                let current = read_existing_env_file(&canon_root, &target_path, true)?;
                let latest_preserved = match current {
                    Some(mut now_open) => {
                        unsafe {
                            now_open.content.as_bytes_mut().fill(0);
                        }
                        now_open.content.clear();
                        #[cfg(any(unix, windows))]
                        let id_match = now_open.file_id == expected.file_id;
                        #[cfg(not(any(unix, windows)))]
                        let id_match = true;
                        if id_match && now_open.etag == expected.etag {
                            Some(now_open.preserved)
                        } else {
                            None
                        }
                    }
                    None => None,
                };
                let Some(latest_preserved) = latest_preserved else {
                    if attempt == 0 {
                        continue;
                    }
                    return Err(SecretEnvError::conflict(
                        "concurrent_modification",
                        "文件在保存期间被持续修改，请重试",
                    ));
                };

                #[cfg(windows)]
                let tmp_id = crate::system::access::file_handle_id(&tmp_file);
                match &latest_preserved {
                    #[cfg(unix)]
                    PreservedFileSecurity::Unix(perms) => {
                        tmp_file
                            .set_permissions(sanitize_preserved_permissions(perms))
                            .map_err(|e| map_write_io_error(&e))?;
                    }
                    #[cfg(windows)]
                    PreservedFileSecurity::Windows(security) => {
                        crate::system::access::apply_preserved_security_before_replace(
                            &tmp_file,
                            &cleanup.path,
                            security,
                        )
                        .map_err(|e| map_write_io_error(&e))?;
                    }
                    #[cfg(not(any(unix, windows)))]
                    PreservedFileSecurity::Other(perms) => {
                        tmp_file
                            .set_permissions(perms.clone())
                            .map_err(|e| map_write_io_error(&e))?;
                    }
                }
                tmp_file.sync_all().map_err(|e| map_write_io_error(&e))?;
                drop(tmp_file);

                #[cfg(windows)]
                {
                    let PreservedFileSecurity::Windows(security) = &latest_preserved;
                    crate::system::access::replace_verified_regular_file(
                        &cleanup.path,
                        &target_path,
                        expected.file_id,
                        security,
                    )
                    .map_err(|e| map_write_io_error(&e))?;
                }
                #[cfg(not(windows))]
                fs::rename(&cleanup.path, &target_path).map_err(|e| map_write_io_error(&e))?;
                cleanup.disarm();
                #[cfg(windows)]
                if let (Some(id), PreservedFileSecurity::Windows(security)) =
                    (tmp_id, &latest_preserved)
                {
                    let _ = crate::system::access::restore_preserved_security_after_replace(
                        &target_path,
                        id,
                        &canon_root,
                        security,
                    );
                }
                sync_directory(&canon_root);
                sync_directory(&tmp_dir);
                return Ok(SecretEnvWriteResponse {
                    status: action,
                    file: file_trimmed.to_owned(),
                    name: key_trimmed.to_owned(),
                });
            }
        }
    }

    Err(SecretEnvError::conflict(
        "concurrent_modification",
        "文件在保存期间被持续修改，请重试",
    ))
}

fn map_write_io_error(err: &std::io::Error) -> SecretEnvError {
    match err.kind() {
        ErrorKind::PermissionDenied => {
            SecretEnvError::forbidden("permission_denied", "没有权限写入目标文件")
        }
        ErrorKind::StorageFull => SecretEnvError::new(
            StatusCode::INSUFFICIENT_STORAGE,
            "storage_full",
            "磁盘空间不足，无法写入文件",
        ),
        _ => SecretEnvError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "write_failed",
            "写入文件失败",
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sv(s: &str) -> SecretValue {
        SecretValue::new(s.to_owned())
    }

    fn init_git(dir: &Path) {
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "test"][..],
            &["config", "user.email", "test@example.com"][..],
        ] {
            let status = Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success());
        }
    }

    #[test]
    fn secret_value_is_not_printable_and_zeroizes_on_drop() {
        // 編譯期保證：`SecretValue` 未實作 `Debug`、`Display`、`Clone`、`Serialize`。
        const fn assert_unprintable<T>() {}
        assert_unprintable::<SecretValue>();
        let val = sv("FAKE_SECRET_MARKER_ZEROIZE_9911");
        assert_eq!(val.as_str(), "FAKE_SECRET_MARKER_ZEROIZE_9911");
        drop(val);
    }

    #[test]
    fn filename_rules_reject_templates_paths_and_accept_valid_env_variants() {
        for valid in [".env", ".env.local", ".env.staging", ".env.prod-1_a.b"] {
            assert!(
                validate_env_filename(valid).is_ok(),
                "should accept {valid}"
            );
        }
        for template in [
            ".env.example",
            ".env.EXAMPLE",
            ".env.local.example",
            ".env.sample",
            ".env.template",
            ".env.tmpl",
            ".env.dist",
            ".env.default",
            ".env.schema",
        ] {
            let err = validate_env_filename(template).unwrap_err();
            assert_eq!(err.code, "template_rejected", "{template}");
        }
        for bad in [
            "",
            "env",
            ".env.",
            ".env..local",
            ".env.local.",
            "sub/.env",
            "../.env",
            "./.env",
            ".env\\local",
            ".env.swp",
            ".env.local.bak",
            ".env.tap-123.tmp",
        ] {
            assert!(validate_env_filename(bad).is_err(), "should reject {bad}");
        }
    }

    #[test]
    fn key_name_rules_reject_invalid_syntax_and_dangerous_loader_vars() {
        for ok in ["OPENAI_API_KEY", "_PRIVATE_KEY_1", "A", "R2_SECRET_2"] {
            assert!(validate_secret_key_name(ok).is_ok(), "should accept {ok}");
        }
        for invalid in [
            "",
            "lowercase",
            "1ABC",
            "BAD-KEY",
            "BAD.KEY",
            "BAD KEY",
            &"A".repeat(129),
        ] {
            let err = validate_secret_key_name(invalid).unwrap_err();
            assert_eq!(err.code, "invalid_key_name", "{invalid}");
        }
        for blocked in [
            "_",
            "PATH",
            "PATHEXT",
            "COMSPEC",
            "SYSTEMROOT",
            "WINDIR",
            "USERPROFILE",
            "APPDATA",
            "LOCALAPPDATA",
            "PSMODULEPATH",
            "LD_PRELOAD",
            "LD_LIBRARY_PATH",
            "DYLD_INSERT_LIBRARIES",
            "DYLD_LIBRARY_PATH",
            "NODE_OPTIONS",
            "NODE_PATH",
            "PYTHONPATH",
            "PYTHONSTARTUP",
            "RUBYOPT",
            "PERL5OPT",
            "JAVA_TOOL_OPTIONS",
            "RUSTC_WRAPPER",
            "GIT_SSH_COMMAND",
            "GLIBC_TUNABLES",
            "BASH_ENV",
            "ENV",
            "PROMPT_COMMAND",
            "TAP_CODE_SESSION",
        ] {
            let err = validate_secret_key_name(blocked).unwrap_err();
            assert_eq!(err.code, "forbidden_key_name", "{blocked}");
        }
    }

    #[test]
    fn value_formatting_trims_quotes_specials_and_rejects_quotes_newlines_or_over_8kb() {
        // 頭尾空白與換行去除，安全字元不加引號。
        let unquoted =
            format_dotenv_secret_value(&sv("  \n\tsk-proj_Abc123./+=:@%-\r\n  ")).unwrap();
        assert_eq!(
            std::str::from_utf8(&unquoted.0).unwrap(),
            "sk-proj_Abc123./+=:@%-"
        );

        // 含空白、`#`、`$`、`"` 等非安全字元時以單引號包住。
        let quoted = format_dotenv_secret_value(&sv("bearer a#b$c\"d e?f&g")).unwrap();
        assert_eq!(
            std::str::from_utf8(&quoted.0).unwrap(),
            "'bearer a#b$c\"d e?f&g'"
        );

        // 空白值、中間換行、單引號、控制字元、超過 8 KB 各一項拒絕，且錯誤訊息不含原值與長度數字。
        let marker = "FAKE_LEAK_PROBE_778899";
        for (bad, expected_code) in [
            ("   \r\n\t  ".to_owned(), "empty_value"),
            (
                format!("{marker}_line1\n{marker}_line2"),
                "multiline_rejected",
            ),
            (
                format!("{marker}_line1\r{marker}_line2"),
                "multiline_rejected",
            ),
            (format!("{marker}'quoted"), "single_quote_rejected"),
            (format!("{marker}\x07bell"), "control_char_rejected"),
            (
                format!("{marker}{}", "x".repeat(MAX_SECRET_VALUE_BYTES)),
                "value_too_large",
            ),
        ] {
            let Err(err) = format_dotenv_secret_value(&sv(&bad)) else {
                panic!("expected rejection for {expected_code}");
            };
            assert_eq!(err.code, expected_code);
            assert!(
                !err.message.contains(marker),
                "error leaked value: {}",
                err.message
            );
        }

        // 恰好 8192 位元組允許。
        let exact_8k = "A".repeat(MAX_SECRET_VALUE_BYTES);
        assert!(format_dotenv_secret_value(&sv(&exact_8k)).is_ok());
    }

    #[test]
    fn byte_for_byte_in_place_update_preserves_crlf_no_trailing_newline_comments_export_and_quotes()
    {
        // 1. CRLF + 註解 + export 前綴 + 雙引號（含 #）+ 行尾註解。
        let original_crlf = concat!(
            "# 頂部註解\r\n",
            "\r\n",
            "FIRST_KEY=\"keep#1\"\r\n",
            "  export TARGET_KEY = \"old value # not comment\"   # 保留行尾註解\r\n",
            "LAST_KEY='keep 2'\r\n",
        );
        let (updated_crlf, act1) =
            apply_dotenv_edit(original_crlf, "TARGET_KEY", b"'new secret$'").unwrap();
        assert_eq!(act1, SecretWriteAction::Replaced);
        let expected_crlf = concat!(
            "# 頂部註解\r\n",
            "\r\n",
            "FIRST_KEY=\"keep#1\"\r\n",
            "  export TARGET_KEY = 'new secret$'   # 保留行尾註解\r\n",
            "LAST_KEY='keep 2'\r\n",
        );
        assert_eq!(updated_crlf.0, expected_crlf.as_bytes());

        // 在 CRLF 檔案新增鍵時，沿用 CRLF。
        let (added_crlf, act2) =
            apply_dotenv_edit(original_crlf, "ADDED_KEY", b"plain_val").unwrap();
        assert_eq!(act2, SecretWriteAction::Added);
        assert_eq!(
            added_crlf.0,
            format!("{original_crlf}ADDED_KEY=plain_val\r\n").as_bytes()
        );

        // 2. 無結尾換行（替換最後一鍵與新增一鍵都不破壞原行並保留無結尾換行特性）。
        let no_eof_nl = "# header\nALPHA=111\nBETA='old_beta'";
        let (rep_no_nl, act3) = apply_dotenv_edit(no_eof_nl, "BETA", b"new_beta").unwrap();
        assert_eq!(act3, SecretWriteAction::Replaced);
        assert_eq!(rep_no_nl.0, b"# header\nALPHA=111\nBETA=new_beta");

        let (add_no_nl, act4) = apply_dotenv_edit(no_eof_nl, "GAMMA", b"333").unwrap();
        assert_eq!(act4, SecretWriteAction::Added);
        assert_eq!(
            add_no_nl.0,
            b"# header\nALPHA=111\nBETA='old_beta'\nGAMMA=333"
        );

        // 3. 跨行雙引號內含 `FAKE_KEY=inside` 不得被誤認成頂層鍵。
        let multiline_other =
            "CERT=\"-----BEGIN-----\nOPENAI_API_KEY=not_top_level\n-----END-----\"\nREAL_KEY=1\n";
        let (added_after_ml, act5) =
            apply_dotenv_edit(multiline_other, "OPENAI_API_KEY", b"real_secret").unwrap();
        assert_eq!(act5, SecretWriteAction::Added);
        assert_eq!(
            added_after_ml.0,
            format!("{multiline_other}OPENAI_API_KEY=real_secret\n").as_bytes()
        );

        // 4. 同名鍵出現兩次以上時拒絕。
        let dup = "DUP_KEY=first\nOTHER=1\nexport DUP_KEY=second\n";
        let Err(dup_err) = apply_dotenv_edit(dup, "DUP_KEY", b"third") else {
            panic!("expected duplicate_key rejection");
        };
        assert_eq!(dup_err.code, "duplicate_key");
    }

    #[test]
    fn bom_is_recognized_and_preserved_and_trailing_text_after_closing_quote_is_rejected() {
        // 1. UTF-8 BOM 開頭：第一個鍵必須被識別，覆寫與新增皆完整保留開頭 BOM 位元組。
        let bom_src = "\u{FEFF}FIRST_KEY=FAKE_OLD_0000\nSECOND_KEY=\"two\"\n";
        let parsed = parse_dotenv(bom_src).unwrap();
        assert_eq!(parsed.unique_keys, vec!["FIRST_KEY", "SECOND_KEY"]);

        let (replaced_bom, rep_act) =
            apply_dotenv_edit(bom_src, "FIRST_KEY", b"FAKE_NEW_1111").unwrap();
        assert_eq!(rep_act, SecretWriteAction::Replaced);
        assert!(replaced_bom.0.starts_with(&UTF8_BOM));
        assert_eq!(
            std::str::from_utf8(&replaced_bom.0).unwrap(),
            "\u{FEFF}FIRST_KEY=FAKE_NEW_1111\nSECOND_KEY=\"two\"\n"
        );

        // 僅含 BOM 的空檔新增鍵時，不產生多餘空行且保留 BOM。
        let (added_on_bom_only, add_act) =
            apply_dotenv_edit("\u{FEFF}", "FIRST_KEY", b"FAKE_BOM_ADD").unwrap();
        assert_eq!(add_act, SecretWriteAction::Added);
        assert_eq!(
            std::str::from_utf8(&added_on_bom_only.0).unwrap(),
            "\u{FEFF}FIRST_KEY=FAKE_BOM_ADD\n"
        );

        // 2. 引號結束後若緊接空白與 `# 註解` 則允許並原樣保留註解；若接著非空白／非 `#` 雜字，修改該鍵時拒絕。
        let with_trailing = concat!(
            "CLEAN_QUOTED=\"old_clean\" # inline comment\n",
            "DIRTY_QUOTED=\"old_val\"extra_tail\n",
            "DIRTY_SPACED='old_single' trailing_word\n",
        );
        let (clean_ok, _) =
            apply_dotenv_edit(with_trailing, "CLEAN_QUOTED", b"FAKE_CLEAN_OK").unwrap();
        assert_eq!(
            std::str::from_utf8(&clean_ok.0).unwrap(),
            concat!(
                "CLEAN_QUOTED=FAKE_CLEAN_OK # inline comment\n",
                "DIRTY_QUOTED=\"old_val\"extra_tail\n",
                "DIRTY_SPACED='old_single' trailing_word\n",
            )
        );

        for bad_key in ["DIRTY_QUOTED", "DIRTY_SPACED"] {
            let Err(err) = apply_dotenv_edit(with_trailing, bad_key, b"FAKE_BLOCKED") else {
                panic!("expected malformed_env_value for {bad_key}");
            };
            assert_eq!(err.code, "malformed_env_value");
            assert!(err.message.contains("文件编辑"));
        }
    }

    #[cfg(unix)]
    #[test]
    fn non_git_and_git_ignore_and_tracked_and_permissions_rules() {
        use std::os::unix::fs::PermissionsExt;

        // 1. 非 Git 專案直接允許建立 `.env`（Unix 權限 0600），更新既有檔保留原權限。
        let non_git = tempfile::tempdir().unwrap();
        let res = write_secret(
            None,
            non_git.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("sk_fake_non_git_123"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap();
        assert_eq!(res.status, SecretWriteAction::Added);
        assert_eq!(
            fs::read_to_string(non_git.path().join(".env")).unwrap(),
            "OPENAI_API_KEY=sk_fake_non_git_123\n"
        );
        let mode = fs::metadata(non_git.path().join(".env"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600, "新建 .env 權限必須為 0600");

        // 暫存目錄 `.tap-code/tmp` 權限為 0700，且專案根目錄與暫存目錄皆無殘留暫存檔。
        let tmp_mode = fs::metadata(non_git.path().join(".tap-code/tmp"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(tmp_mode, 0o700);
        assert_eq!(
            fs::read_dir(non_git.path().join(".tap-code/tmp"))
                .unwrap()
                .count(),
            0
        );

        // 既有檔案設為 0640，更新後須保留 0640。
        fs::set_permissions(
            non_git.path().join(".env"),
            fs::Permissions::from_mode(0o640),
        )
        .unwrap();
        let res2 = write_secret(
            None,
            non_git.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("sk_fake_non_git_456"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap();
        assert_eq!(res2.status, SecretWriteAction::Replaced);
        let mode_after = fs::metadata(non_git.path().join(".env"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode_after, 0o640, "既有檔案應保留原權限");

        // 使用者在讀取後、發布前將權限收緊為 0600 時，發布後必須以最後一次讀到的 0600 為準，不得改回 0640。
        let env_for_tighten = non_git.path().join(".env");
        write_secret_inner(
            None,
            non_git.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("sk_fake_non_git_789"),
            SecretWriteExpect::Replace,
            false,
            Some(&mut move |attempt| {
                if attempt == 0 {
                    fs::set_permissions(&env_for_tighten, fs::Permissions::from_mode(0o600))
                        .unwrap();
                }
            }),
        )
        .unwrap();
        let tightened_mode = fs::metadata(non_git.path().join(".env"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(tightened_mode, 0o600, "收緊後的 0600 權限不得被還原");

        // 2. Git 專案：未忽略時未勾選拒絕；勾選後自動加入 .gitignore 並寫入；已追蹤時即使勾選也拒絕。
        let repo = tempfile::tempdir().unwrap();
        init_git(repo.path());

        let unignored_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_tok_1"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(unignored_err.code, "gitignore_required");
        assert!(!repo.path().join(".env").exists());

        let added_with_ig = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_tok_1"),
            SecretWriteExpect::Add,
            true,
        )
        .unwrap();
        assert_eq!(added_with_ig.status, SecretWriteAction::Added);
        assert!(fs::read_to_string(repo.path().join(".gitignore"))
            .unwrap()
            .contains("/.env"));

        // 建立一個已被 Git 追蹤的 `.env.tracked`（即使之後寫進 .gitignore 仍為已追蹤，必須拒絕）。
        fs::write(repo.path().join(".env.tracked"), "PUBLIC_FLAG=1\n").unwrap();
        assert!(Command::new("git")
            .arg("-C")
            .arg(repo.path())
            .args(["add", "-f", ".env.tracked"])
            .status()
            .unwrap()
            .success());
        fs::write(repo.path().join(".gitignore"), "/.env\n/.env.tracked\n").unwrap();

        let tracked_err = write_secret(
            None,
            repo.path(),
            None,
            ".env.tracked",
            "API_TOKEN",
            &sv("fake_tok_never"),
            SecretWriteExpect::Add,
            true,
        )
        .unwrap_err();
        assert_eq!(tracked_err.code, "git_tracked_rejected");
        assert_eq!(
            fs::read_to_string(repo.path().join(".env.tracked")).unwrap(),
            "PUBLIC_FLAG=1\n"
        );
    }

    #[cfg(unix)]
    #[test]
    fn temp_dir_sweeps_stale_own_files_keeps_foreign_or_fresh_and_never_deletes_collision() {
        let repo = tempfile::tempdir().unwrap();
        init_git(repo.path());
        fs::write(repo.path().join(".gitignore"), "/.env\n").unwrap();

        let tmp_dir = prepare_secret_temp_dir(repo.path(), true).unwrap();
        let stale_own = tmp_dir.join("tap-secret-0123456789abcdef0123456789abcdef.tmp");
        let fresh_own = tmp_dir.join("tap-secret-fedcba9876543210fedcba9876543210.tmp");
        let foreign_old = tmp_dir.join("keep-user-note.tmp");
        fs::write(&stale_own, "stale").unwrap();
        fs::write(&fresh_own, "fresh").unwrap();
        fs::write(&foreign_old, "foreign").unwrap();

        // 以「未來 2 分鐘」時間點模擬 stale_own 與 foreign_old 已超過 1 分鐘；fresh_own 則重設在未來時間點之內。
        let future_now = SystemTime::now() + Duration::from_secs(120);
        sweep_stale_temp_files(&tmp_dir, future_now);
        assert!(!stale_own.exists(), "超過 1 分鐘的自家殘留檔應被清除");
        assert!(!fresh_own.exists(), "同樣超過 1 分鐘時一併清除");
        assert!(foreign_old.exists(), "非自家命名格式的檔案絕不可誤刪");

        // 新建未滿 1 分鐘的自家暫存檔在下一次寫入前不會被清除。
        let fresh_during_write = tmp_dir.join("tap-secret-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tmp");
        fs::write(&fresh_during_write, "in_flight").unwrap();
        write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_SWEEP_CHECK_0000"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap();
        assert!(
            fresh_during_write.exists(),
            "未滿 1 分鐘的暫存檔在寫入掃描時應保留"
        );
        assert!(foreign_old.exists());

        // create_new 同名碰撞失敗時，絕不刪除既有同名檔案。
        let colliding = tmp_dir.join("tap-secret-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.tmp");
        fs::write(&colliding, "PRE_EXISTING_DO_NOT_DELETE").unwrap();
        let err = open_new_temp_file_at(colliding.clone()).unwrap_err();
        assert_eq!(err.kind(), ErrorKind::AlreadyExists);
        assert_eq!(
            fs::read_to_string(&colliding).unwrap(),
            "PRE_EXISTING_DO_NOT_DELETE"
        );

        // `.tap-code` 或 `.tap-code/tmp` 若被換成符號連結，寫入必須立即拒絕。
        let outside = tempfile::tempdir().unwrap();
        fs::remove_dir_all(&tmp_dir).unwrap();
        std::os::unix::fs::symlink(outside.path(), &tmp_dir).unwrap();
        let sym_tmp_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_SHOULD_NOT_WRITE"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap_err();
        assert_eq!(sym_tmp_err.code, "temp_dir_symlink");
    }

    #[cfg(unix)]
    #[test]
    fn expect_mismatch_returns_409_without_touching_env_or_gitignore() {
        let repo = tempfile::tempdir().unwrap();
        init_git(repo.path());
        fs::write(repo.path().join(".env"), "OPENAI_API_KEY=FAKE_EXISTING_1\n").unwrap();

        // 1. 檔案中已有 OPENAI_API_KEY，但 expect 為 Add：回 409 key_state_changed，且不改動 .env、不建立 .gitignore。
        let err_add = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_NEW_SHOULD_NOT_APPLY"),
            SecretWriteExpect::Add,
            true,
        )
        .unwrap_err();
        assert_eq!(err_add.status, StatusCode::CONFLICT);
        assert_eq!(err_add.code, "key_state_changed");
        assert_eq!(
            fs::read_to_string(repo.path().join(".env")).unwrap(),
            "OPENAI_API_KEY=FAKE_EXISTING_1\n"
        );
        assert!(
            !repo.path().join(".gitignore").exists(),
            "目標檔檢查或 expect 不符時，不得提前修改 .gitignore"
        );

        // 2. 檔案中沒有 OTHER_KEY，但 expect 為 Replace：同樣回 409 key_state_changed 且不建立 .gitignore。
        let err_rep = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "OTHER_KEY",
            &sv("FAKE_NEW_SHOULD_NOT_APPLY"),
            SecretWriteExpect::Replace,
            true,
        )
        .unwrap_err();
        assert_eq!(err_rep.status, StatusCode::CONFLICT);
        assert_eq!(err_rep.code, "key_state_changed");
        assert!(!repo.path().join(".gitignore").exists());
    }

    #[cfg(unix)]
    #[test]
    fn new_file_creation_never_overwrites_concurrently_created_target() {
        let dir = tempfile::tempdir().unwrap();
        let env_path = dir.path().join(".env");

        // 新建 `.env` 途中，外部程序在兩次嘗試都搶先建立（或替換）同名檔且含同名鍵：
        // 第 0 次不覆蓋改名收到 AlreadyExists 後重讀，重讀看到同名鍵已存在而 expect=Add，立即回 409 key_state_changed 且不覆蓋對方檔案。
        let p_same_key = env_path.clone();
        let err = write_secret_inner(
            None,
            dir.path(),
            None,
            ".env",
            "API_KEY",
            &sv("FAKE_OUR_WRITE"),
            SecretWriteExpect::Add,
            false,
            Some(&mut move |attempt| {
                if attempt == 0 {
                    fs::write(&p_same_key, "API_KEY=FAKE_EXTERNAL_WINNER\n").unwrap();
                }
            }),
        )
        .unwrap_err();
        assert_eq!(err.status, StatusCode::CONFLICT);
        assert_eq!(err.code, "key_state_changed");
        assert_eq!(
            fs::read_to_string(&env_path).unwrap(),
            "API_KEY=FAKE_EXTERNAL_WINNER\n"
        );

        // 若外部搶先建立的是不同鍵（OTHER=1），第 0 次不覆蓋，重試時保留外部 OTHER=1 並附加 API_KEY。
        fs::remove_file(&env_path).unwrap();
        let p_diff_key = env_path.clone();
        let merged = write_secret_inner(
            None,
            dir.path(),
            None,
            ".env",
            "API_KEY",
            &sv("FAKE_MERGED_KEY"),
            SecretWriteExpect::Add,
            false,
            Some(&mut move |attempt| {
                if attempt == 0 {
                    fs::write(&p_diff_key, "OTHER=1\n").unwrap();
                }
            }),
        )
        .unwrap();
        assert_eq!(merged.status, SecretWriteAction::Added);
        assert_eq!(
            fs::read_to_string(&env_path).unwrap(),
            "OTHER=1\nAPI_KEY=FAKE_MERGED_KEY\n"
        );
    }

    #[cfg(unix)]
    #[test]
    fn gitignore_symlink_is_neither_read_nor_written_and_corrupted_dot_git_is_rejected() {
        use std::os::unix::fs::PermissionsExt;

        // 1. `.gitignore` 為指向外部檔案（或 FIFO）的符號連結時，不讀取亦不寫入連結目標。
        let repo = tempfile::tempdir().unwrap();
        init_git(repo.path());
        let outside = tempfile::tempdir().unwrap();
        let outside_fifo = outside.path().join("trap.fifo");
        let mkfifo_rc = unsafe {
            let c = std::ffi::CString::new(outside_fifo.to_str().unwrap()).unwrap();
            libc::mkfifo(c.as_ptr(), 0o600)
        };
        assert_eq!(mkfifo_rc, 0);
        // 若程式誤跟隨符號連結開啟讀取，開啟無寫入端的 FIFO 會永久阻塞；不跟隨連結則立即拒絕。
        std::os::unix::fs::symlink(&outside_fifo, repo.path().join(".gitignore")).unwrap();

        let gi_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_GI_SYMLINK"),
            SecretWriteExpect::Add,
            true,
        )
        .unwrap_err();
        assert_eq!(gi_err.code, "invalid_gitignore");
        assert!(!repo.path().join(".env").exists());

        // 2. 專案含損壞的 `.git`（例如空資料夾或無效 gitfile）時，不得退回當成非 Git 專案寫入。
        let broken_dir_repo = tempfile::tempdir().unwrap();
        fs::create_dir(broken_dir_repo.path().join(".git")).unwrap();
        let broken_err = write_secret(
            None,
            broken_dir_repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_BROKEN_GIT"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(broken_err.code, "git_corrupted");
        assert!(!broken_dir_repo.path().join(".env").exists());

        let broken_file_repo = tempfile::tempdir().unwrap();
        fs::write(
            broken_file_repo.path().join(".git"),
            "gitdir: /nonexistent/worktree/gitdir\n",
        )
        .unwrap();
        let broken_file_err = write_secret(
            None,
            broken_file_repo.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("FAKE_BROKEN_GITFILE"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(broken_file_err.code, "git_corrupted");
        assert!(!broken_file_repo.path().join(".env").exists());

        // 3. `inspect_project` 對損壞 `.git` 回 available=false；對群組或其他帳號可讀的檔案標出 othersReadable=true 且不改動原權限。
        let store_dir = tempfile::tempdir().unwrap();
        let store = crate::storage::Store::open(store_dir.path()).unwrap();
        let broken_inspect = inspect_project(&store, broken_dir_repo.path(), None).unwrap();
        assert!(!broken_inspect.available);

        let perm_proj = tempfile::tempdir().unwrap();
        fs::write(perm_proj.path().join(".env"), "PRIVATE_KEY=FAKE_0000\n").unwrap();
        fs::set_permissions(
            perm_proj.path().join(".env"),
            fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        fs::write(perm_proj.path().join(".env.local"), "LOCAL_KEY=FAKE_1111\n").unwrap();
        fs::set_permissions(
            perm_proj.path().join(".env.local"),
            fs::Permissions::from_mode(0o644),
        )
        .unwrap();

        let inspected = inspect_project(&store, perm_proj.path(), None).unwrap();
        assert!(inspected.available);
        let f_env = inspected.files.iter().find(|f| f.name == ".env").unwrap();
        let f_local = inspected
            .files
            .iter()
            .find(|f| f.name == ".env.local")
            .unwrap();
        assert!(!f_env.others_readable);
        assert!(f_local.others_readable);
        assert_eq!(
            fs::metadata(perm_proj.path().join(".env.local"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o644,
            "查詢不得自動更改檔案權限"
        );
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlinks_hardlinks_and_non_regular_files() {
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let outside_file = outside.path().join("secret.txt");
        fs::write(&outside_file, "OUTSIDE=1\n").unwrap();

        // 符號連結拒絕。
        std::os::unix::fs::symlink(&outside_file, dir.path().join(".env")).unwrap();
        let sym_err = write_secret(
            None,
            dir.path(),
            None,
            ".env",
            "API_KEY",
            &sv("fake_val"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(sym_err.code, "symlink_rejected");
        assert_eq!(fs::read_to_string(&outside_file).unwrap(), "OUTSIDE=1\n");
        fs::remove_file(dir.path().join(".env")).unwrap();

        // 硬連結拒絕。
        let real = dir.path().join(".env");
        fs::write(&real, "EXISTING=1\n").unwrap();
        fs::hard_link(&real, dir.path().join("mirror.txt")).unwrap();
        let hl_err = write_secret(
            None,
            dir.path(),
            None,
            ".env",
            "API_KEY",
            &sv("fake_val"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(hl_err.code, "hardlink_rejected");
        fs::remove_file(dir.path().join("mirror.txt")).unwrap();
        fs::remove_file(&real).unwrap();

        // 目錄充當 `.env` 時拒絕。
        fs::create_dir(dir.path().join(".env")).unwrap();
        let dir_err = write_secret(
            None,
            dir.path(),
            None,
            ".env",
            "API_KEY",
            &sv("fake_val"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(dir_err.code, "not_regular_file");
    }

    #[cfg(unix)]
    #[test]
    fn concurrent_modification_retries_once_and_fails_on_second_conflict() {
        let dir = tempfile::tempdir().unwrap();
        let env_path = dir.path().join(".env");
        fs::write(&env_path, "FIRST=1\n").unwrap();

        // 1. 讀取後被外部改過一次：自動重讀一次再套用，兩邊改動都保留。
        let mut modified_once = false;
        let p1 = env_path.clone();
        let ok = write_secret_inner(
            None,
            dir.path(),
            None,
            ".env",
            "SECOND",
            &sv("val_two"),
            SecretWriteExpect::Add,
            false,
            Some(&mut move |attempt| {
                if attempt == 0 && !modified_once {
                    modified_once = true;
                    fs::write(&p1, "FIRST=1\nEXTERNAL=ext\n").unwrap();
                }
            }),
        )
        .unwrap();
        assert_eq!(ok.status, SecretWriteAction::Added);
        assert_eq!(
            fs::read_to_string(&env_path).unwrap(),
            "FIRST=1\nEXTERNAL=ext\nSECOND=val_two\n"
        );

        // 2. 連續兩次在讀取與發布之間被外部改動：放棄並回 409 concurrent_modification，不覆蓋外部最新內容。
        let p2 = env_path.clone();
        let conflict = write_secret_inner(
            None,
            dir.path(),
            None,
            ".env",
            "THIRD",
            &sv("val_three"),
            SecretWriteExpect::Add,
            false,
            Some(&mut move |attempt| {
                fs::write(&p2, format!("CONCURRENT_GEN={attempt}\n")).unwrap();
            }),
        )
        .unwrap_err();
        assert_eq!(conflict.code, "concurrent_modification");
        assert_eq!(conflict.status, StatusCode::CONFLICT);
        assert_eq!(fs::read_to_string(&env_path).unwrap(), "CONCURRENT_GEN=1\n");

        // 3. 多執行緒並行寫入不同鍵：全部成功且無任何遺失或損毀。
        let root = dir.path().to_path_buf();
        std::thread::scope(|s| {
            for idx in 0..8 {
                let r = root.clone();
                s.spawn(move || {
                    write_secret(
                        None,
                        &r,
                        None,
                        ".env",
                        &format!("PARALLEL_KEY_{idx}"),
                        &sv(&format!("parallel_val_{idx}")),
                        SecretWriteExpect::Add,
                        false,
                    )
                    .unwrap();
                });
            }
        });
        let final_content = fs::read_to_string(&env_path).unwrap();
        for idx in 0..8 {
            assert!(
                final_content.contains(&format!("PARALLEL_KEY_{idx}=parallel_val_{idx}\n")),
                "missing PARALLEL_KEY_{idx} in:\n{final_content}"
            );
        }
    }

    #[cfg(windows)]
    #[test]
    fn windows_ntfs_dacl_others_readable_hidden_reparse_hardlink_and_gitignore_rules() {
        // 1. 新建 `.env` 為 OnlyUser（othersReadable == false），`.tap-code/tmp` 為私有目錄。
        let non_git = tempfile::tempdir().unwrap();
        let res = write_secret(
            None,
            non_git.path(),
            None,
            ".env",
            "OPENAI_API_KEY",
            &sv("sk_fake_win_123"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap();
        assert_eq!(res.status, SecretWriteAction::Added);
        let env_path = non_git.path().join(".env");
        assert!(crate::system::access::only_current_user(&env_path).unwrap());
        assert!(crate::system::access::verify_private_path(
            &non_git.path().join(".tap-code/tmp"),
            true
        )
        .unwrap());

        let store_dir = tempfile::tempdir().unwrap();
        let store = crate::storage::Store::open(store_dir.path()).unwrap();
        let ins1 = inspect_project(&store, non_git.path(), None).unwrap();
        let f1 = ins1.files.iter().find(|f| f.name == ".env").unwrap();
        assert!(
            !f1.others_readable,
            "OnlyUser 新建 .env 的 othersReadable 應為 false"
        );

        // 2. 既有 `.env.local` 授予 BUILTIN\Users（S-1-5-32-545）讀取權限並設為隱藏（FILE_ATTRIBUTE_HIDDEN）：
        //    inspect_project 須回報 othersReadable = true；更新後須保留該讀取 ACL 與隱藏屬性！
        let local_path = non_git.path().join(".env.local");
        fs::write(&local_path, "LOCAL_KEY=FAKE_OLD\n").unwrap();
        assert!(Command::new("icacls")
            .arg(&local_path)
            .args(["/grant", "*S-1-5-32-545:(R)"])
            .status()
            .unwrap()
            .success());
        assert!(Command::new("attrib")
            .arg("+H")
            .arg(&local_path)
            .status()
            .unwrap()
            .success());

        let ins2 = inspect_project(&store, non_git.path(), None).unwrap();
        let f_local = ins2.files.iter().find(|f| f.name == ".env.local").unwrap();
        assert!(
            f_local.others_readable,
            "授予 Users:(R) 的檔案應標示 othersReadable = true"
        );

        write_secret(
            None,
            non_git.path(),
            None,
            ".env.local",
            "LOCAL_KEY",
            &sv("FAKE_REPLACED"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&local_path).unwrap(),
            "LOCAL_KEY=FAKE_REPLACED\n"
        );
        let ins3 = inspect_project(&store, non_git.path(), None).unwrap();
        assert!(
            ins3.files
                .iter()
                .find(|f| f.name == ".env.local")
                .unwrap()
                .others_readable,
            "覆寫既有 .env.local 後應保留原有 Users:(R) DACL"
        );
        {
            use std::os::windows::fs::MetadataExt;
            const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
            assert_ne!(
                fs::metadata(&local_path).unwrap().file_attributes() & FILE_ATTRIBUTE_HIDDEN,
                0,
                "覆寫隱藏的 .env.local 後應保留 FILE_ATTRIBUTE_HIDDEN"
            );
        }

        // 3. Git 專案：自動新建 `.gitignore` 繼承專案目錄一般權限（不鎖成 OnlyUser），且拒絕已追蹤檔、硬連結、唯讀檔與目錄聯結。
        let repo = tempfile::tempdir().unwrap();
        init_git(repo.path());
        assert!(Command::new("icacls")
            .arg(repo.path())
            .args(["/grant", "*S-1-5-32-545:(OI)(CI)(RX)"])
            .status()
            .unwrap()
            .success());

        let err_unig = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok"),
            SecretWriteExpect::Add,
            false,
        )
        .unwrap_err();
        assert_eq!(err_unig.code, "gitignore_required");

        write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok"),
            SecretWriteExpect::Add,
            true,
        )
        .unwrap();
        let gi_path = repo.path().join(".gitignore");
        assert!(fs::read_to_string(&gi_path).unwrap().contains("/.env"));
        assert!(
            crate::system::access::only_current_user(&repo.path().join(".env")).unwrap(),
            "新建 .env 必須為 OnlyUser"
        );
        assert!(
            !crate::system::access::only_current_user(&gi_path).unwrap(),
            "新建 .gitignore 應繼承專案目錄權限，不鎖成 OnlyUser"
        );

        // 硬連結拒絕。
        fs::hard_link(repo.path().join(".env"), repo.path().join("mirror.txt")).unwrap();
        let hl_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok2"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap_err();
        assert_eq!(hl_err.code, "hardlink_rejected");
        fs::remove_file(repo.path().join("mirror.txt")).unwrap();

        // 唯讀屬性拒絕。
        let mut perms = fs::metadata(repo.path().join(".env"))
            .unwrap()
            .permissions();
        perms.set_readonly(true);
        fs::set_permissions(repo.path().join(".env"), perms.clone()).unwrap();
        let ro_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok2"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap_err();
        assert_eq!(ro_err.code, "readonly_file");
        perms.set_readonly(false);
        fs::set_permissions(repo.path().join(".env"), perms).unwrap();

        // 專案根目錄或 `.tap-code/tmp` 為 NTFS 目錄聯結時拒絕。
        let outside = tempfile::tempdir().unwrap();
        let proj_junc = outside.path().join("proj-junc");
        crate::system::access::create_directory_junction(&proj_junc, repo.path()).unwrap();
        let junc_err = write_secret(
            None,
            &proj_junc,
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok2"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap_err();
        assert_eq!(junc_err.code, "project_symlink");

        let tmp_dir = repo.path().join(".tap-code/tmp");
        crate::system::access::remove_tree_no_follow(&tmp_dir).unwrap();
        crate::system::access::create_directory_junction(&tmp_dir, outside.path()).unwrap();
        let tmp_junc_err = write_secret(
            None,
            repo.path(),
            None,
            ".env",
            "API_TOKEN",
            &sv("fake_win_tok2"),
            SecretWriteExpect::Replace,
            false,
        )
        .unwrap_err();
        assert_eq!(tmp_junc_err.code, "temp_dir_symlink");
    }
}
