//! 核心池：在執行內核之間以影子 git 倉庫共享資料夾。
//!
//! 兩端之間的訊息框（`frame`）與轉送（`channel`）、A 端跑的 git 服務（`service`）、git 的 remote helper
//! （`helper`）；A 端的影子倉庫（`shadow`）、只讀快照與預覽（`snapshot`）、共享管理與狀態機（`shares`）
//! 及對應 HTTP 接口（`http`）。預設開啟（Linux、macOS 與 Windows 本機 NTFS），`TAP_CODE_POOL=0` 時關閉（見 [`parse`]）。
//! 開啟後沒有共享也沒有副本時不啟動本機端點與背景工作（見 [`Runtime`]）。

#[cfg(any(unix, windows))]
mod abandon;
#[cfg(any(unix, windows))]
mod branch;
pub mod channel;
#[cfg(any(unix, windows))]
mod compare;
mod execute;
pub(crate) use execute::ArchiveConfirm;
mod flows;
pub mod frame;
mod git;
mod jobs;
mod peers;
mod proxy;
pub(crate) mod reverse;
pub use flows::Flows;
pub use proxy::Registrations;
pub use reverse::ReverseHub;
pub mod helper;
pub mod http;
pub mod service;
pub mod shadow;
pub mod shares;
pub mod snapshot;

#[cfg(any(unix, windows))]
mod history;
#[cfg(any(unix, windows))]
mod journal;
mod names;
#[cfg(any(unix, windows))]
mod notices;
#[cfg(any(unix, windows))]
mod queued;
#[cfg(any(unix, windows))]
mod receive;
#[cfg(any(unix, windows))]
mod recover;
#[cfg(any(unix, windows))]
mod tree_io;
#[cfg(windows)]
mod win_fs;
#[cfg(any(unix, windows))]
mod writeback;

#[cfg(all(test, any(unix, windows)))]
mod portable_tests;
#[cfg(any(unix, windows))]
mod pushes;
#[cfg(any(unix, windows))]
mod rebuild;
#[cfg(any(unix, windows))]
pub(crate) mod replicas;
#[cfg(any(unix, windows))]
mod resolve;
#[cfg(any(unix, windows))]
mod retention;
#[cfg(any(unix, windows))]
mod source_git;
#[cfg(any(unix, windows))]
mod transactions;
#[cfg(all(test, unix))]
mod upgrade_tests;

use crate::AppState;
use axum::{http::StatusCode, response::IntoResponse, Json};
use serde_json::json;

/// Git 自己在隔離物件區呼叫此 hook，不啟動 Core 或開啟憑據資料庫。
pub fn pre_receive(data: &std::path::Path, share: &str) -> i32 {
    #[cfg(any(unix, windows))]
    match receive::hook(data, share, std::io::stdin().lock()) {
        Ok(()) => return 0,
        Err(error) => eprintln!("拒绝：{}", error.message),
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (data, share);
        eprintln!("此平台暂不支持共享文件夹");
        return 128;
    }
    #[cfg(any(unix, windows))]
    1
}

/// Windows 獨立接收監督程序入口（`tap-code-server.exe pool receive-supervisor <share> <stream>`）。
pub fn receive_supervisor(data: &std::path::Path, share: &str, stream: &str) -> i32 {
    #[cfg(windows)]
    {
        receive::run_receive_supervisor(data, share, stream)
    }
    #[cfg(not(windows))]
    {
        let _ = (data, share, stream);
        eprintln!("此平台不需要独立的接收监督程序");
        128
    }
}

pub async fn recover_before_serving(state: std::sync::Arc<AppState>) -> Result<(), PoolError> {
    #[cfg(any(unix, windows))]
    if enabled() {
        pushes::interrupted_at_startup(&state.store)?;
        replicas::recover_at_startup(&state).await;
        return recover::startup(state).await;
    }
    let _ = state;
    Ok(())
}

/// 本機端點與背景工作（helper、`pool.sock`、保留期清理、副本取回）的啟動狀態。
///
/// 功能預設開啟，但多數執行內核從來不用共享文件夹：沒有共享也沒有副本時不啟動，不寫 helper、不開本機端點、
/// 不起計時器。建立共享、添加副本，或問另一台的共享清單時那台已共享資料夾給這台，才啟動（[`activate`]），
/// 之後一直開到關機。
#[derive(Default)]
pub struct Runtime(std::sync::Mutex<RuntimeState>);

#[derive(Default)]
#[cfg_attr(not(any(unix, windows)), allow(dead_code))]
struct RuntimeState {
    /// serve 給的資料目錄（絕對路徑）；測試用的 AppState 沒有，不會啟動。
    data: Option<std::path::PathBuf>,
    started: bool,
    /// 已開始關機：之後不再啟動。
    closed: bool,
    /// 本機端點的工作，關機時等它收尾。
    listener: Option<tokio::task::JoinHandle<()>>,
}

/// 由 serve 呼叫：開關開著時開始向已配對的伺服器登記；已經有共享或副本時才啟動本機端點與背景工作。
/// 測試用的 AppState 不呼叫，不會啟動背景網路工作。
pub fn start(state: &std::sync::Arc<AppState>, data: &std::path::Path) {
    warn_unrecognized();
    #[cfg(any(unix, windows))]
    if enabled() {
        proxy::spawn_registration(std::sync::Arc::clone(state));
        reverse::spawn_supervisor(std::sync::Arc::clone(state));
        let Ok(data) = data.canonicalize() else {
            crate::log_warn!("无法启动共享文件夹的本机端点");
            return;
        };
        #[cfg(windows)]
        let data = std::path::PathBuf::from(
            crate::winpath::strip_verbatim(&data.to_string_lossy()).into_owned(),
        );
        state.pool_runtime.0.lock().unwrap().data = Some(data);
        if in_use(&state.store) {
            activate(state);
        }
    }
    #[cfg(not(any(unix, windows)))]
    let _ = (state, data);
}

/// 舊 Windows 分批驗收開關。Windows 共享文件夹已改為預設開啟（由 [`ENABLED_ENV`] 控制），
/// 此常數僅為相容保留，不再影響啟停。
pub const WINDOWS_PREVIEW_ENV: &str = "TAP_CODE_POOL_WINDOWS_PREVIEW";

/// 開始用共享文件夹時啟動本機端點與背景工作；已啟動、未開啟或已在關機時什麼都不做。
pub(crate) fn activate(state: &std::sync::Arc<AppState>) {
    #[cfg(any(unix, windows))]
    {
        let mut runtime = state.pool_runtime.0.lock().unwrap();
        if runtime.started || runtime.closed || !enabled() {
            return;
        }
        let Some(data) = runtime.data.clone() else {
            return;
        };
        let result = (|| -> std::io::Result<_> {
            let program = crate::sessions::server_program()
                .ok_or_else(|| std::io::Error::other("找不到执行内核程序"))?;
            install_helper(&data, &program).map_err(std::io::Error::other)?;
            // 一個程序只服務一個資料目錄：記下後，Git 面板等後端替使用者跑的 git 也找得到 helper。
            let _ = HELPER_DIR.set(data.join("bin"));
            let listener = proxy::start(std::sync::Arc::clone(state), &data)?;
            retention::spawn(std::sync::Arc::clone(state));
            replicas::spawn(std::sync::Arc::clone(state));
            Ok(listener)
        })();
        match result {
            Ok(task) => {
                runtime.started = true;
                runtime.listener = Some(task);
            }
            Err(err) => crate::log_warn!("无法启动共享文件夹的本机端点：{err}"),
        }
    }
    #[cfg(not(any(unix, windows)))]
    let _ = state;
}

/// 關機時呼叫：不再啟動，並等本機端點收尾（關機訊號已送出之後）。
pub async fn stop(state: &AppState) {
    let task = {
        let mut runtime = state.pool_runtime.0.lock().unwrap();
        runtime.closed = true;
        runtime.listener.take()
    };
    if let Some(task) = task {
        let _ = task.await;
    }
}

pub(crate) fn reverse_notify(state: &AppState) {
    reverse::notify(state);
}

pub(crate) fn reverse_notify_catalog(state: &AppState, revoked_backend: Option<&str>) {
    reverse::notify_catalog(state, revoked_backend);
}

pub(crate) async fn reverse_server_removed(
    state: &AppState,
    server_id: &str,
    backend_id: Option<&str>,
) {
    reverse::server_removed(state, server_id, backend_id).await;
}

/// 候選目錄與核心池共享資料夾或遠端副本的重疊類型（供私密寫入 `.env` 拒絕共享與副本目錄）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PoolOverlapKind {
    Share,
    Replica,
}

/// 檢查 `candidate` 是否為（或包含／位於）任何已登記的共享資料夾或遠端副本目錄。
pub fn overlaps_share_or_replica(
    store: &crate::storage::Store,
    candidate: &std::path::Path,
) -> Result<Option<PoolOverlapKind>, String> {
    let cand_real = std::fs::canonicalize(candidate).unwrap_or_else(|_| candidate.to_path_buf());
    #[cfg(unix)]
    let cand_id = snapshot::probe_root_identity(&cand_real, None, "").ok();

    let paths_overlap = |a: &std::path::Path, b: &std::path::Path| -> bool {
        #[cfg(windows)]
        {
            let a_s = a.to_string_lossy();
            let b_s = b.to_string_lossy();
            crate::winpath::starts_with(&a_s, &b_s) || crate::winpath::starts_with(&b_s, &a_s)
        }
        #[cfg(not(windows))]
        {
            a == b || a.starts_with(b) || b.starts_with(a)
        }
    };

    for share in shares::load_all_shares(store).map_err(|e| e.message)? {
        #[cfg(unix)]
        if let Some(id) = cand_id {
            if id == share.identity() {
                return Ok(Some(PoolOverlapKind::Share));
            }
        }
        let share_path = std::fs::canonicalize(&share.path)
            .unwrap_or_else(|_| std::path::PathBuf::from(&share.path));
        if paths_overlap(&cand_real, &share_path) {
            return Ok(Some(PoolOverlapKind::Share));
        }
    }

    #[cfg(any(unix, windows))]
    for replica in replicas::list(store).map_err(|e| e.message)? {
        let rep_path = std::fs::canonicalize(&replica.path)
            .unwrap_or_else(|_| std::path::PathBuf::from(&replica.path));
        if paths_overlap(&cand_real, &rep_path) {
            return Ok(Some(PoolOverlapKind::Replica));
        }
    }

    Ok(None)
}

/// 這台是否已在用共享文件夹（有共享、副本或已建立反向通道來源，含已停止、已撤銷的紀錄）。讀不到時當成在用，寧可多開也不漏掉恢復。
#[cfg(any(unix, windows))]
fn in_use(store: &crate::storage::Store) -> bool {
    let conn = store.0.lock().unwrap_or_else(|e| e.into_inner());
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM pool_shares) OR EXISTS(SELECT 1 FROM pool_replicas) OR EXISTS(SELECT 1 FROM pool_owners)",
        [],
        |row| row.get::<_, bool>(0),
    )
    .unwrap_or(true)
}

#[cfg(unix)]
fn install_helper(data: &std::path::Path, program: &std::path::Path) -> Result<(), PoolError> {
    let bin = data.join("bin");
    if let Ok(meta) = std::fs::symlink_metadata(&bin) {
        use std::os::unix::fs::MetadataExt;
        if !meta.is_dir() || Some(meta.uid()) != crate::system::access::effective_user_id() {
            return Err(PoolError::internal("命令目录不是本机所有的文件夹"));
        }
    }
    shadow::ensure_dir_0700(&bin)?;
    let path = bin.join("git-remote-tap-pool");
    let quote = |path: &std::path::Path| -> Result<String, PoolError> {
        Ok(format!(
            "'{}'",
            path.to_str()
                .ok_or_else(|| PoolError::internal("执行内核路径不是有效的 UTF-8"))?
                .replace('\'', "'\"'\"'")
        ))
    };
    let content = format!("#!/bin/sh\n# 由 Tap-Code 執行內核在啟動時產生；不要手動修改。\nexec {} --data-dir {} pool-helper \"$@\"\n", quote(program)?, quote(data)?);
    if std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file())
        && std::fs::read(&path).is_ok_and(|bytes| bytes == content.as_bytes())
    {
        crate::system::access::set_mode(&path, 0o700).map_err(PoolError::internal)?;
        return Ok(());
    }
    shadow::write_file_atomic(&path, content.as_bytes(), 0o700)
}

#[cfg(windows)]
fn sha256_bytes(bytes: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher.finalize().into()
}

#[cfg(windows)]
fn cleanup_old_helpers(bin: &std::path::Path) {
    let Ok(entries) = std::fs::read_dir(bin) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if name.starts_with(".git-remote-tap-pool.old-") && name.ends_with(".exe") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

/// Windows：將原生 `git-remote-tap-pool.exe` 安裝或安全換版到 `<資料目錄>\bin`。
/// 新檔先以私有 ACL 寫入暫存檔再發布；若舊 helper 正被執行而無法直接覆蓋，先改名讓位，仍被鎖定時保留舊檔到下次換版。
#[cfg(windows)]
pub(crate) fn install_helper(
    data: &std::path::Path,
    program: &std::path::Path,
) -> Result<(), PoolError> {
    use crate::system::access;
    use std::io::{Read, Write};

    let bin = data.join("bin");
    match access::create_private_dir(&bin) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(err) => return Err(PoolError::internal(format!("创建命令目录失败：{err}"))),
    }
    if !access::verify_private_path(&bin, true).unwrap_or(false) {
        return Err(PoolError::internal("命令目录不是本机所有的文件夹"));
    }
    cleanup_old_helpers(&bin);

    let dest = bin.join("git-remote-tap-pool.exe");
    let source = program
        .parent()
        .map(|dir| dir.join("git-remote-tap-pool.exe"));
    let Some(source) = source.filter(|path| path.is_file()) else {
        // 隔離測試可能只把 helper 直接放在 `<資料目錄>\bin`：確認是非重解析普通檔並收緊權限即可。
        let _ = access::open_regular_no_follow(&dest)
            .map_err(|_| PoolError::internal("找不到 git-remote-tap-pool.exe"))?;
        access::set_mode(&dest, 0o700).map_err(PoolError::internal)?;
        if !access::verify_private_path(&dest, false).unwrap_or(false) {
            return Err(PoolError::internal("helper 权限不符合私有要求"));
        }
        return Ok(());
    };

    let mut src_bytes = Vec::new();
    access::open_regular_no_follow(&source)
        .and_then(|mut file| file.read_to_end(&mut src_bytes))
        .map_err(|err| PoolError::internal(format!("读取 git-remote-tap-pool.exe 失败：{err}")))?;
    let src_hash = sha256_bytes(&src_bytes);

    if let Ok(mut existing) = access::open_regular_no_follow(&dest) {
        let mut cur_bytes = Vec::new();
        if existing.read_to_end(&mut cur_bytes).is_ok() && sha256_bytes(&cur_bytes) == src_hash {
            drop(existing);
            if !access::verify_private_path(&dest, false).unwrap_or(false) {
                access::set_mode(&dest, 0o700).map_err(PoolError::internal)?;
            }
            if !access::verify_private_path(&dest, false).unwrap_or(false) {
                return Err(PoolError::internal("helper 权限不符合私有要求"));
            }
            return Ok(());
        }
    } else if dest.exists() {
        return Err(PoolError::internal("helper 目标路径不是普通文件"));
    }

    let tmp = bin.join(format!(".git-remote-tap-pool.{}.tmp", uuid::Uuid::new_v4()));
    let staged = (|| -> std::io::Result<()> {
        let mut file = access::private_file(&tmp)?;
        file.write_all(&src_bytes)?;
        shadow::fsync_file(&file)?;
        Ok(())
    })();
    if let Err(err) = staged {
        let _ = std::fs::remove_file(&tmp);
        return Err(PoolError::internal(format!(
            "写入 helper 临时文件失败：{err}"
        )));
    }

    match access::move_replace(&tmp, &dest) {
        Ok(()) => Ok(()),
        Err(err)
            if matches!(
                err.raw_os_error(),
                Some(5 | 32 | 33) // ERROR_ACCESS_DENIED | ERROR_SHARING_VIOLATION | ERROR_LOCK_VIOLATION
            ) =>
        {
            // Windows 正在執行的 .exe 不可覆蓋但同卷可改名讓位；若改名亦被佔用則保留相容舊檔到下次換版。
            let parked = bin.join(format!(
                ".git-remote-tap-pool.old-{}.exe",
                uuid::Uuid::new_v4()
            ));
            if access::move_no_replace(&dest, &parked).is_ok() {
                if let Err(move_err) = access::move_no_replace(&tmp, &dest) {
                    let _ = access::move_no_replace(&parked, &dest);
                    let _ = std::fs::remove_file(&tmp);
                    return Err(PoolError::internal(format!("发布 helper 失败：{move_err}")));
                }
                let _ = std::fs::remove_file(&parked);
                return Ok(());
            }
            let _ = std::fs::remove_file(&tmp);
            if access::open_regular_no_follow(&dest).is_ok()
                && access::verify_private_path(&dest, false).unwrap_or(false)
            {
                crate::log_warn!("旧版 git-remote-tap-pool.exe 正在使用，保留到下次启动更新");
                return Ok(());
            }
            Err(PoolError::internal(format!("更新 helper 失败：{err}")))
        }
        Err(err) => {
            let _ = std::fs::remove_file(&tmp);
            Err(PoolError::internal(format!("发布 helper 失败：{err}")))
        }
    }
}

/// 已寫好 helper 的命令目錄（`<資料目錄>/bin`，絕對路徑）；本機端點啟動時記下（見 [`activate`]）。
static HELPER_DIR: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();

fn path_contains_dir(path: &std::ffi::OsStr, dir: &std::path::Path) -> bool {
    #[cfg(windows)]
    {
        let target = crate::winpath::comparison_key(&dir.to_string_lossy());
        std::env::split_paths(path)
            .any(|entry| crate::winpath::comparison_key(&entry.to_string_lossy()) == target)
    }
    #[cfg(not(windows))]
    {
        std::env::split_paths(path).any(|entry| entry == dir)
    }
}

/// 後端替使用者跑 git（Git 面板的拉取、獲取、推送，分支選單的更新…）時用的 PATH：核心池可用且 helper 已寫好時，
/// 把命令目錄接在後端自己的 PATH 最後面（不改原本的順序，與 [`append_helper_path`] 一致），副本的
/// `tap-pool://` 遠端才找得到 `git-remote-tap-pool`。不需要改時回 None，照舊繼承後端的 PATH。
pub(crate) fn git_path() -> Option<std::ffi::OsString> {
    let dir = HELPER_DIR.get().filter(|_| b_available())?;
    // 後端沒有 PATH 時不設：只剩命令目錄會連 git 本身都找不到。
    let path = std::env::var_os("PATH")?;
    if path_contains_dir(&path, dir) {
        return None;
    }
    std::env::join_paths(std::env::split_paths(&path).chain([dir.clone()])).ok()
}

/// 保留原本的 PATH 順序；工作目錄可能不同，使用絕對資料目錄。
pub(crate) fn append_helper_path(
    path: std::ffi::OsString,
    data: Option<std::path::PathBuf>,
) -> std::ffi::OsString {
    if let Some(data) = data
        .filter(|_| b_available())
        .and_then(|data| data.canonicalize().ok())
    {
        #[cfg(windows)]
        let data = std::path::PathBuf::from(
            crate::winpath::strip_verbatim(&data.to_string_lossy()).into_owned(),
        );
        let bin = data.join("bin");
        if path_contains_dir(&path, &bin) {
            return path;
        }
        if let Ok(joined) = std::env::join_paths(std::env::split_paths(&path).chain([bin])) {
            return joined;
        }
    }
    path
}

/// 單檔預設上限（100 MiB）。
pub const DEFAULT_MAX_FILE_MB: u64 = 100;
/// 每個共享的預設總量上限（4 GiB）。
pub const DEFAULT_MAX_SHARE_MB: u64 = 4096;

/// 功能開關的環境變數：預設開啟，`0` 時關閉（見 [`parse`]）。
pub const ENABLED_ENV: &str = "TAP_CODE_POOL";

/// 開關的值怎麼解讀。沒設或空字串時開啟；不分大小寫、去掉前後空白後，`0`、`false`、`off`、`no` 關閉，
/// `1`、`true`、`on`、`yes` 開啟；其他值照預設開啟，並在啟動時記一則警告。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Switch {
    /// 沒設或空字串。
    Default,
    On,
    Off,
    /// 無法辨識的值，照預設開啟。
    Unrecognized,
}

impl Switch {
    pub fn enabled(self) -> bool {
        self != Switch::Off
    }
}

pub fn parse(value: Option<&str>) -> Switch {
    let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
        return Switch::Default;
    };
    match value.to_ascii_lowercase().as_str() {
        "0" | "false" | "off" | "no" => Switch::Off,
        "1" | "true" | "on" | "yes" => Switch::On,
        _ => Switch::Unrecognized,
    }
}

fn switch() -> Switch {
    let value = std::env::var_os(ENABLED_ENV);
    // 不是 UTF-8 的值也照「無法辨識」處理。
    match value.as_deref().map(|value| value.to_str()) {
        None => Switch::Default,
        Some(Some(value)) => parse(Some(value)),
        Some(None) => Switch::Unrecognized,
    }
}

/// 功能開關：沒設時開啟，`TAP_CODE_POOL=0`（或 `false`、`off`、`no`）時關閉。
pub fn enabled() -> bool {
    switch().enabled()
}

/// 啟動時呼叫一次：開關的值無法辨識時記一則警告，不印原本的值。
fn warn_unrecognized() {
    if switch() == Switch::Unrecognized {
        crate::log_warn!("无法识别 {ENABLED_ENV} 的值，已按默认开启共享文件夹；要关闭请设为 0");
    }
}

/// 本機是否支援並已開啟核心池（供 `/api/v1/info` 的 `capabilities.kernelPool` 使用）。
pub fn available() -> bool {
    cfg!(any(unix, windows)) && enabled()
}

/// 本機是否開啟核心池 A 端（共享目錄、快照與服務通道）。
pub fn a_available() -> bool {
    available()
}

/// 本機是否開啟核心池 B 端（副本、本機端點與會話 PATH）。
pub fn b_available() -> bool {
    available()
}

/// 單檔與單一共享的體積上限（位元組）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    pub max_file_bytes: u64,
    pub max_share_bytes: u64,
}

impl Limits {
    pub fn from_env() -> Self {
        let max_file_mb = parse_env_mb("TAP_CODE_POOL_MAX_FILE_MB", DEFAULT_MAX_FILE_MB);
        let max_share_mb = parse_env_mb("TAP_CODE_POOL_MAX_SHARE_MB", DEFAULT_MAX_SHARE_MB);
        Self {
            max_file_bytes: max_file_mb.saturating_mul(1024 * 1024),
            max_share_bytes: max_share_mb.saturating_mul(1024 * 1024),
        }
    }

    pub fn max_file_mb(&self) -> u64 {
        self.max_file_bytes.div_ceil(1024 * 1024).max(1)
    }

    pub fn max_share_mb(&self) -> u64 {
        self.max_share_bytes.div_ceil(1024 * 1024).max(1)
    }
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_file_bytes: DEFAULT_MAX_FILE_MB * 1024 * 1024,
            max_share_bytes: DEFAULT_MAX_SHARE_MB * 1024 * 1024,
        }
    }
}

fn parse_env_mb(name: &str, default_mb: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(default_mb)
}

/// A 端顯示名稱：優先取「本机」設定裡的名稱，未設時取主機名稱。
pub fn local_name(state: &AppState) -> String {
    if let Some(name) = crate::identity::load(state)
        .name
        .filter(|s| !s.trim().is_empty())
    {
        return name;
    }
    hostname().unwrap_or_else(|| "本机".to_string())
}

fn hostname() -> Option<String> {
    crate::system::hostname()
}

/// 核心池錯誤。
#[derive(Debug, Clone)]
pub struct PoolError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
    pub extra: Option<serde_json::Map<String, serde_json::Value>>,
}

impl PoolError {
    pub fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
            extra: None,
        }
    }

    pub fn with_extra(mut self, extra: serde_json::Map<String, serde_json::Value>) -> Self {
        self.extra = Some(extra);
        self
    }

    pub fn bad(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, code, message)
    }

    pub fn conflict(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, message)
    }

    pub fn disabled(local_name: &str) -> Self {
        Self::new(
            StatusCode::NOT_FOUND,
            "disabled",
            format!("「{local_name}」未开启共享文件夹"),
        )
    }

    /// 使用者取消了取得副本。
    pub(crate) fn cancelled() -> Self {
        Self::conflict("cancelled", "已取消")
    }

    pub fn unsupported_platform() -> Self {
        Self::new(
            StatusCode::NOT_IMPLEMENTED,
            "unsupported_platform",
            "此平台暂不支持共享文件夹",
        )
    }

    pub fn unauthorized() -> Self {
        Self::new(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "访问凭据无效或已被撤销",
        )
    }

    pub fn relayed() -> Self {
        Self::new(
            StatusCode::FORBIDDEN,
            "relayed",
            "共享文件夹不能经其他服务器转发使用",
        )
    }

    pub fn not_shared() -> Self {
        Self::new(
            StatusCode::NOT_FOUND,
            "not_shared",
            "找不到共享文件夹，或未共享给本机",
        )
    }

    pub fn paused(local_name: &str) -> Self {
        Self::new(
            StatusCode::CONFLICT,
            "paused",
            format!("「{local_name}」已暂停共享此文件夹"),
        )
    }

    pub fn blocked(local_name: &str) -> Self {
        Self::new(
            StatusCode::CONFLICT,
            "blocked",
            format!("共享文件夹有待处理的写回冲突，请先在「{local_name}」上处理"),
        )
    }

    pub fn missing(local_name: &str) -> Self {
        Self::new(
            StatusCode::CONFLICT,
            "missing",
            format!("「{local_name}」找不到共享的目录，请先在「{local_name}」上重新关联"),
        )
    }

    pub fn busy() -> Self {
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "busy",
            "共享文件夹正忙，请稍后重试",
        )
    }

    pub fn busy_changing() -> Self {
        Self::new(
            StatusCode::CONFLICT,
            "busy",
            "共享文件夹中的文件正在变化，请稍后重试",
        )
    }

    pub fn too_large(max_mb: u64) -> Self {
        Self::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "too_large",
            format!("共享文件夹超过大小上限（{max_mb} MiB）"),
        )
    }

    pub fn git_too_old(found: &str) -> Self {
        Self::new(
            StatusCode::PRECONDITION_FAILED,
            "git_too_old",
            format!("需要 git 2.26 以上，目前是 {found}"),
        )
    }

    pub fn snapshot_failed(reason: impl std::fmt::Display) -> Self {
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "snapshot_failed",
            format!("无法读取共享文件夹：{reason}"),
        )
    }

    /// 照 ERROR 框或遠端回應的錯誤碼還原成同一種錯誤；不認得的碼是 `git_failed`。
    pub fn from_code(code: &str, message: impl Into<String>) -> Self {
        let (status, code) = match code {
            "not_shared" => (StatusCode::NOT_FOUND, "not_shared"),
            "replica_not_found" => (StatusCode::NOT_FOUND, "replica_not_found"),
            "not_authorized" => (StatusCode::FORBIDDEN, "not_authorized"),
            "owner_key_mismatch" => (StatusCode::FORBIDDEN, "owner_key_mismatch"),
            "disabled" => (StatusCode::NOT_FOUND, "disabled"),
            "server_unknown" => (StatusCode::NOT_FOUND, "server_unknown"),
            "paused" => (StatusCode::CONFLICT, "paused"),
            "blocked" => (StatusCode::CONFLICT, "blocked"),
            "missing" => (StatusCode::CONFLICT, "missing"),
            "rebuilt" => (StatusCode::CONFLICT, "rebuilt"),
            "unsupported_version" => (StatusCode::CONFLICT, "unsupported_version"),
            "changed" => (StatusCode::CONFLICT, "changed"),
            "dirty" => (StatusCode::CONFLICT, "dirty"),
            "detached" => (StatusCode::CONFLICT, "detached"),
            "busy_session" => (StatusCode::CONFLICT, "busy_session"),
            "ignored_conflict" => (StatusCode::CONFLICT, "ignored_conflict"),
            "branch_conflict" => (StatusCode::CONFLICT, "branch_conflict"),
            "operation_in_progress" => (StatusCode::CONFLICT, "operation_in_progress"),
            "worktree_in_use" => (StatusCode::CONFLICT, "worktree_in_use"),
            "tracking_failed" => (StatusCode::CONFLICT, "tracking_failed"),
            "invalid_path" => (StatusCode::CONFLICT, "invalid_path"),
            "path_too_long" => (StatusCode::CONFLICT, "path_too_long"),
            "confirm_required" => (StatusCode::CONFLICT, "confirm_required"),
            "archive_confirmation_required" => {
                (StatusCode::CONFLICT, "archive_confirmation_required")
            }
            "directory_in_use" => (StatusCode::CONFLICT, "directory_in_use"),
            "branch_choice" => (StatusCode::CONFLICT, "branch_choice"),
            "not_cloned" => (StatusCode::CONFLICT, "not_cloned"),
            "directory_not_empty" => (StatusCode::CONFLICT, "directory_not_empty"),
            "timeout" => (StatusCode::CONFLICT, "timeout"),
            "cancelled" => (StatusCode::CONFLICT, "cancelled"),
            "branch_mismatch" => (StatusCode::CONFLICT, "branch_mismatch"),
            "unrelated" => (StatusCode::CONFLICT, "unrelated"),
            "diverged" => (StatusCode::CONFLICT, "diverged"),
            "receive_rejected" => (StatusCode::BAD_REQUEST, "receive_rejected"),
            "invalid_request" => (StatusCode::BAD_REQUEST, "invalid_request"),
            "unauthorized" => (StatusCode::UNAUTHORIZED, "unauthorized"),
            "busy" => (StatusCode::SERVICE_UNAVAILABLE, "busy"),
            "server_disconnected" => (StatusCode::SERVICE_UNAVAILABLE, "server_disconnected"),
            "server_unreachable" => (StatusCode::BAD_GATEWAY, "server_unreachable"),
            "server_unauthorized" => (StatusCode::BAD_GATEWAY, "server_unauthorized"),
            "protocol_error" => (StatusCode::BAD_GATEWAY, "protocol_error"),
            "device_required" => (StatusCode::FORBIDDEN, "device_required"),
            "relayed" => (StatusCode::FORBIDDEN, "relayed"),
            "too_large" => (StatusCode::PAYLOAD_TOO_LARGE, "too_large"),
            "git_too_old" => (StatusCode::PRECONDITION_FAILED, "git_too_old"),
            "unsupported_platform" => (StatusCode::NOT_IMPLEMENTED, "unsupported_platform"),
            "snapshot_failed" => (StatusCode::INTERNAL_SERVER_ERROR, "snapshot_failed"),
            "internal_error" => (StatusCode::INTERNAL_SERVER_ERROR, "internal_error"),
            _ => (StatusCode::CONFLICT, "git_failed"),
        };
        Self::new(status, code, message)
    }

    pub fn internal(reason: impl std::fmt::Display) -> Self {
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            format!("共享文件夹操作失败：{reason}"),
        )
    }
}

impl std::fmt::Display for PoolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for PoolError {}

impl IntoResponse for PoolError {
    fn into_response(self) -> axum::response::Response {
        let mut map = serde_json::Map::new();
        map.insert("code".into(), json!(self.code));
        map.insert("error".into(), json!(self.message));
        if let Some(extra) = self.extra {
            for (k, v) in extra {
                if k != "code" && k != "error" {
                    map.insert(k, v);
                }
            }
        }
        (self.status, Json(serde_json::Value::Object(map))).into_response()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn helper_wrapper_quotes_paths_and_does_not_replace_identical_content() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("a b ' data");
        std::fs::create_dir(&data).unwrap();
        let program = root.path().join("a b ' executable");
        std::fs::write(&program, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n").unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        install_helper(&data, &program).unwrap();
        let wrapper = data.join("bin/git-remote-tap-pool");
        let inode = std::fs::metadata(&wrapper).unwrap().ino();
        install_helper(&data, &program).unwrap();
        assert_eq!(std::fs::metadata(&wrapper).unwrap().ino(), inode);
        let output = std::process::Command::new("sh")
            .arg(&wrapper)
            .args(["origin", "tap-pool://test"])
            .output()
            .unwrap();
        assert!(output.status.success());
        assert_eq!(
            String::from_utf8(output.stdout).unwrap(),
            format!(
                "--data-dir\n{}\npool-helper\norigin\ntap-pool://test\n",
                data.display()
            )
        );
    }
}

#[cfg(all(test, windows))]
mod windows_pool_tests {
    use super::*;

    #[test]
    fn windows_pool_install_helper_sets_private_acl_and_upgrades_while_in_use() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data space");
        crate::system::access::create_private_dir(&data).unwrap();
        let prog_dir = root.path().join("prog");
        std::fs::create_dir_all(&prog_dir).unwrap();
        let src_helper = prog_dir.join("git-remote-tap-pool.exe");
        let fake_server = prog_dir.join("tap-code-server.exe");
        std::fs::write(&fake_server, b"").unwrap();

        // 借用系統內建 ping.exe 當成可實際執行的 helper 替身，驗證正在執行時的安全換版。
        let ping = std::path::PathBuf::from(
            std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into()),
        )
        .join("System32")
        .join("ping.exe");
        let mut v1 = std::fs::read(&ping).unwrap();
        std::fs::write(&src_helper, &v1).unwrap();

        install_helper(&data, &fake_server).unwrap();
        let dest = data.join("bin").join("git-remote-tap-pool.exe");
        assert!(crate::system::access::verify_private_path(&dest, false).unwrap());
        assert_eq!(std::fs::read(&dest).unwrap(), v1);

        // 啟動正在執行中的舊版 helper，再更新來源檔（附加無害尾端位元組）並重跑 install_helper。
        let mut running = std::process::Command::new(&dest)
            .args(["-n", "30", "127.0.0.1"])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        v1.extend_from_slice(b"v2-upgrade-marker");
        std::fs::write(&src_helper, &v1).unwrap();

        install_helper(&data, &fake_server).unwrap();
        assert!(crate::system::access::verify_private_path(&dest, false).unwrap());
        assert_eq!(std::fs::read(&dest).unwrap(), v1);

        let _ = running.kill();
        let _ = running.wait();

        // 下次啟動／呼叫時清掉殘留的 `.git-remote-tap-pool.old-*.exe`。
        install_helper(&data, &fake_server).unwrap();
        let leftovers: Vec<_> = std::fs::read_dir(data.join("bin"))
            .unwrap()
            .flatten()
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(".git-remote-tap-pool.old-")
            })
            .collect();
        assert!(leftovers.is_empty(), "{leftovers:?}");
    }
}

#[cfg(test)]
mod switch_tests {
    use super::{a_available, available, b_available, parse, Switch};

    #[test]
    fn unset_is_on_only_explicit_off_words_turn_it_off_and_unknown_values_stay_on() {
        for value in [None, Some(""), Some("  ")] {
            assert_eq!(parse(value), Switch::Default, "{value:?}");
            assert!(parse(value).enabled());
        }
        for value in ["0", " 0 ", "false", "FALSE", "Off", "no\n"] {
            assert_eq!(parse(Some(value)), Switch::Off, "{value:?}");
            assert!(!parse(Some(value)).enabled());
        }
        for value in ["1", "true", "ON", " yes "] {
            assert_eq!(parse(Some(value)), Switch::On, "{value:?}");
            assert!(parse(Some(value)).enabled());
        }
        // 打錯或其他寫法：照預設開啟（啟動時另記警告），不會因為看不懂就悄悄關掉。
        for value in ["2", "00", "-1", "disable", "关闭", "n"] {
            assert_eq!(parse(Some(value)), Switch::Unrecognized, "{value:?}");
            assert!(parse(Some(value)).enabled());
        }
    }

    #[test]
    fn capability_gates_align_across_unix_and_windows() {
        assert_eq!(a_available(), available());
        assert_eq!(b_available(), available());
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn in_use_is_false_on_empty_store_and_true_once_share_or_replica_exists() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::storage::Store::open(dir.path()).unwrap();
        assert!(!super::in_use(&store));
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO pool_shares (id, name, path, root_dev, root_ino, state, excludes, use_gitignore, created_at, updated_at)
                 VALUES ('s1', 'demo', '/tmp/demo', 1, 2, 'active', '[]', 1, 1, 1)",
                [],
            )
            .unwrap();
        }
        assert!(super::in_use(&store));
    }
}

#[cfg(test)]
mod branch_schema_tests {
    #[test]
    fn upgrade_twice_preserves_unknown_source() {
        let dir = tempfile::tempdir().unwrap();
        let old = rusqlite::Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
        old.execute_batch("CREATE TABLE pool_shares(id TEXT PRIMARY KEY); INSERT INTO pool_shares VALUES ('legacy');").unwrap();
        drop(old);
        for _ in 0..2 {
            let store = crate::storage::Store::open(dir.path()).unwrap();
            let db = store.0.lock().unwrap();
            assert!(db.query_row("SELECT branch IS NULL AND versioned IS NULL AND format=0 FROM pool_shares WHERE id='legacy'",[],|r|r.get::<_,bool>(0)).unwrap());
            db.prepare("SELECT source_branch, source_versioned, source_paused FROM pool_replicas")
                .unwrap();
            db.prepare("SELECT branch FROM pool_transactions UNION SELECT branch FROM pool_pushes")
                .unwrap();
            db.prepare("SELECT share_id, epoch, branch, tip, source_head, snapshot_at FROM pool_share_branches").unwrap();
        }
    }

    #[test]
    fn from_code_preserves_every_ensure_switch_and_launch_error_code() {
        for code in [
            "not_shared",
            "replica_not_found",
            "not_authorized",
            "owner_key_mismatch",
            "disabled",
            "server_unknown",
            "paused",
            "blocked",
            "missing",
            "rebuilt",
            "unsupported_version",
            "changed",
            "dirty",
            "detached",
            "busy_session",
            "ignored_conflict",
            "branch_conflict",
            "operation_in_progress",
            "worktree_in_use",
            "tracking_failed",
            "invalid_path",
            "path_too_long",
            "confirm_required",
            "archive_confirmation_required",
            "directory_in_use",
            "branch_choice",
            "not_cloned",
            "directory_not_empty",
            "timeout",
            "cancelled",
            "branch_mismatch",
            "unrelated",
            "diverged",
            "receive_rejected",
            "invalid_request",
            "unauthorized",
            "busy",
            "server_disconnected",
            "server_unreachable",
            "server_unauthorized",
            "protocol_error",
            "device_required",
            "relayed",
            "too_large",
            "git_too_old",
            "unsupported_platform",
            "snapshot_failed",
            "internal_error",
        ] {
            let err = super::PoolError::from_code(code, "保留說明");
            assert_eq!(err.code, code);
            assert_eq!(err.message, "保留說明");
        }
        let unknown = super::PoolError::from_code("some_unknown_future_code", "原文");
        assert_eq!(unknown.code, "git_failed");
        assert_eq!(unknown.message, "原文");
    }
}
