//! Antigravity CLI（`agy`）每帳號獨立設定檔目錄管理（不讀取、不解密、不保管、不寫入任何 OAuth 令牌）。
//!
//! 實測 `agy 1.5.26` 互動式 TUI 與子命令支援頂層底線旗標 `--gemini_dir <目錄>`（須置於子命令前），
//! 且 `agy acp --gemini-dir <目錄> --login`（沿用預設 `--app-data-dir antigravity-cli`）與互動式
//! `agy --gemini_dir <目錄>` 讀寫同一個令牌檔 `<目錄>/antigravity-cli/antigravity-oauth-token`。
//! 配合 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`（1.5.16 起支援），可避免在具備系統鑰匙圈的平台共寫同一項目。

use crate::{
    agents::{child_path, AGY_DISABLE_AUTO_UPDATE_ENV},
    harness::cli::ProfileAccounts,
    native::{modified_ms, Native},
};
use anyhow::{anyhow, bail, Context, Result};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

pub struct AgyProfiles;

/// 強制 `agy` 使用檔案儲存 OAuth 令牌（避免 macOS／Windows 系統鑰匙圈共用同一項目）。
pub const FORCE_FILE_TOKEN_STORAGE_ENV: &str = "AGY_CLI_FORCE_FILE_TOKEN_STORAGE";
/// 傳給 `statusLine` 子程序的環境變數：指向該會話設定檔目錄下的 `settings.json`。
pub const STATUSLINE_SETTINGS_ENV: &str = "TAP_CODE_AGY_SETTINGS_PATH";
/// 傳給 `statusLine` 子程序的環境變數：標記該會話所屬帳號 ID 與世代。
pub const STATUSLINE_ACCOUNT_ID_ENV: &str = "TAP_CODE_ACCOUNT_ID";
pub const STATUSLINE_ACCOUNT_GENERATION_ENV: &str = "TAP_CODE_ACCOUNT_GENERATION";

const PROBE_TIMEOUT: Duration = Duration::from_secs(8);
/// 暫時性失敗（如探測逾時）短暫快取，避免連續建立會話重複卡住。
const PROBE_FAILURE_TTL: Duration = Duration::from_secs(30);
const TOKEN_FILE_NAME: &str = "antigravity-oauth-token";
const APP_DATA_SUBDIR: &str = "antigravity-cli";

type ProbeCacheKey = (PathBuf, u64, Option<u64>);

struct ProbeCacheEntry {
    result: std::result::Result<(), String>,
    expires_at: Option<Instant>,
}

fn probe_cache() -> &'static Mutex<HashMap<ProbeCacheKey, ProbeCacheEntry>> {
    static CACHE: OnceLock<Mutex<HashMap<ProbeCacheKey, ProbeCacheEntry>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// 從參數列移除既有的 `--gemini_dir`／`-gemini_dir`（含 `=...` 形式）旗標與其值（不碰 `--` 之後）。
pub(crate) fn strip_gemini_dir_args(args: &mut Vec<String>) {
    let mut cleaned = Vec::with_capacity(args.len());
    let mut i = 0;
    let mut after_sep = false;
    while i < args.len() {
        let arg = &args[i];
        if after_sep {
            cleaned.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--" {
            after_sep = true;
            cleaned.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--gemini_dir" || arg == "-gemini_dir" {
            i += 2;
            continue;
        }
        if arg.starts_with("--gemini_dir=") || arg.starts_with("-gemini_dir=") {
            i += 1;
            continue;
        }
        cleaned.push(arg.clone());
        i += 1;
    }
    *args = cleaned;
}

/// 僅以不跟隨連結的中繼資料檢查令牌檔為一般檔案且非空；絕不開啟或讀取檔案內容。
fn token_file_present(path: &Path) -> bool {
    #[cfg(windows)]
    {
        if !matches!(
            crate::system::access::inspect_path_no_follow(path),
            Ok(Some((false, false, _)))
        ) {
            return false;
        }
    }
    match fs::symlink_metadata(path) {
        Ok(meta) => meta.is_file() && meta.len() > 0,
        Err(_) => false,
    }
}

/// 推導預設 `~/.gemini` 根目錄（`native.agy_dir` 預設為 `<home>/.gemini/antigravity-cli`）。
fn default_gemini_root(native: &Native) -> Option<PathBuf> {
    native
        .agy_dir
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .map(Path::to_path_buf)
}

fn inferred_home_dir(native: &Native) -> Option<PathBuf> {
    native.home.clone().or_else(|| {
        native
            .agy_dir
            .parent()
            .and_then(Path::parent)
            .filter(|dir| !dir.as_os_str().is_empty())
            .map(Path::to_path_buf)
    })
}

/// 解析不隨 `--gemini_dir` 移動的非憑據快取 `credential-user-scope` 主要路徑（XDG 或 `<home>/.config`）。
pub(crate) fn scope_cache_path(native: &Native) -> PathBuf {
    let config_root = native.config_home().unwrap_or_else(|| {
        let inferred_home = inferred_home_dir(native).unwrap_or_else(|| native.agy_dir.clone());
        inferred_home.join(".config")
    });
    config_root
        .join("antigravity")
        .join("credential-user-scope")
}

/// 各平台可能寫入 `credential-user-scope` 的設定根目錄（XDG、macOS `Library/Application Support`、Windows `%APPDATA%`／`%LOCALAPPDATA%`）。
pub(crate) fn scope_cache_paths(native: &Native) -> Vec<PathBuf> {
    let mut paths = vec![scope_cache_path(native)];
    let mut push_root = |root: PathBuf| {
        let candidate = root.join("antigravity").join("credential-user-scope");
        if !paths.contains(&candidate) {
            paths.push(candidate);
        }
    };
    if let Some(home) = inferred_home_dir(native) {
        if cfg!(target_os = "macos") {
            push_root(home.join("Library").join("Application Support"));
        }
        if cfg!(windows) {
            push_root(home.join("AppData").join("Roaming"));
            push_root(home.join("AppData").join("Local"));
        }
    }
    if cfg!(windows) && native.live_env {
        for var in ["APPDATA", "LOCALAPPDATA"] {
            if let Some(val) = std::env::var_os(var).filter(|v| !v.is_empty()) {
                push_root(PathBuf::from(val));
            }
        }
    }
    paths
}

/// 確保目錄存在，新建層級設 `0700`（Windows 為僅目前使用者 DACL），不更動既有目錄權限，亦不跟隨符號連結或重解析點。
fn ensure_private_dir(dir: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        match crate::system::access::inspect_path_no_follow(dir)? {
            Some((_, true, _)) => bail!("配置目录路径为符号链接，拒绝操作"),
            Some((false, false, _)) => bail!("配置目录路径不是目录，拒绝操作"),
            Some((true, false, _)) => return Ok(()),
            None => {}
        }
        if let Some(parent) = dir.parent() {
            if !parent.as_os_str().is_empty() {
                ensure_private_dir(parent)?;
            }
        }
        crate::system::access::create_private_dir(dir)?;
        crate::system::access::set_mode(dir, 0o700)?;
        return Ok(());
    }
    #[cfg(not(windows))]
    {
        match fs::symlink_metadata(dir) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    bail!("配置目录路径为符号链接，拒绝操作");
                }
                if !meta.is_dir() {
                    bail!("配置目录路径不是目录，拒绝操作");
                }
                return Ok(());
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        if let Some(parent) = dir.parent() {
            if !parent.as_os_str().is_empty() {
                ensure_private_dir(parent)?;
            }
        }
        crate::system::access::create_private_dir(dir)?;
        crate::system::access::set_mode(dir, 0o700)?;
        Ok(())
    }
}

/// 確保共用項目連結指向 `source`：
/// - 若目標已存在且非符號連結／重解析點：
///   - `strict == true`（對話資料目錄 `brain/`、`conversations/`）明確拒絕，避免對話紀錄靜默分散；
///   - `strict == false`（其他共用設定）保留使用者自行建立的實體檔或目錄不動；
/// - 若目標已是指向同一 `source` 的連結則略過；
/// - 若目標是指向其他位置的舊連結則更新。
#[cfg(unix)]
fn ensure_symlink(source: &Path, link: &Path, strict: bool) -> Result<()> {
    match fs::symlink_metadata(link) {
        Ok(meta) => {
            if !meta.file_type().is_symlink() {
                if strict {
                    let name = link.file_name().and_then(|n| n.to_str()).unwrap_or("目录");
                    bail!(
                        "配置目录中的 {name} 已是独立实体目录，为避免对话记录分散已停止准备，请先检查或移走该目录"
                    );
                }
                return Ok(());
            }
            if fs::read_link(link).ok().as_deref() == Some(source) {
                return Ok(());
            }
            fs::remove_file(link)?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    std::os::unix::fs::symlink(source, link)
        .with_context(|| format!("建立符号链接失败：{}", link.display()))?;
    Ok(())
}

/// Windows：共用目錄以不需系統管理員權限的 NTFS 目錄聯結（`IO_REPARSE_TAG_MOUNT_POINT`）指向 `source`；
/// 共用檔案先嘗試非特權檔案符號連結，受系統開發者模式策略限制時退回同卷硬連結或私有原子複製。
#[cfg(windows)]
fn ensure_symlink(source: &Path, link: &Path, strict: bool) -> Result<()> {
    let source_meta = match fs::metadata(source) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && !strict => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    let existing = crate::system::access::inspect_path_no_follow(link)?;
    if source_meta.is_dir() {
        if let Some((_, is_reparse, _)) = existing {
            if !is_reparse {
                if strict {
                    let name = link.file_name().and_then(|n| n.to_str()).unwrap_or("目录");
                    bail!(
                        "配置目录中的 {name} 已是独立实体目录，为避免对话记录分散已停止准备，请先检查或移走该目录"
                    );
                }
                return Ok(());
            }
            let same_target = match (fs::canonicalize(link), fs::canonicalize(source)) {
                (Ok(a), Ok(b)) => a == b,
                _ => false,
            };
            if same_target {
                return Ok(());
            }
            crate::system::access::remove_tree_no_follow(link)?;
        }
        crate::system::access::create_directory_junction(link, source)
            .with_context(|| format!("建立目录联结失败：{}", link.display()))?;
        return Ok(());
    }

    if let Some((_, is_reparse, _)) = existing {
        if !is_reparse {
            if strict {
                let name = link.file_name().and_then(|n| n.to_str()).unwrap_or("文件");
                bail!("配置目录中的 {name} 已是独立实体文件，已停止准备，请先检查或移走该文件");
            }
            return Ok(());
        }
        let same_target = match (fs::canonicalize(link), fs::canonicalize(source)) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        };
        if same_target {
            return Ok(());
        }
        crate::system::access::remove_tree_no_follow(link)?;
    }

    if crate::system::access::create_unprivileged_file_symlink(link, source).is_ok() {
        return Ok(());
    }
    if fs::hard_link(source, link).is_ok() {
        return Ok(());
    }
    let bytes = fs::read(source)?;
    let parent = link
        .parent()
        .ok_or_else(|| anyhow!("目标路径缺少父目录：{}", link.display()))?;
    let tmp = parent.join(format!(
        ".tap-agy-seed-{}.tmp",
        uuid::Uuid::new_v4().simple()
    ));
    let mut file = crate::system::access::private_file(&tmp)?;
    if let Err(err) = file.write_all(&bytes).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = crate::system::access::remove_tree_no_follow(&tmp);
        return Err(err.into());
    }
    drop(file);
    match crate::system::access::move_no_replace(&tmp, link) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
            let _ = crate::system::access::remove_tree_no_follow(&tmp);
            Ok(())
        }
        Err(error) => {
            let _ = crate::system::access::remove_tree_no_follow(&tmp);
            Err(error).with_context(|| format!("写入共享配置文件失败：{}", link.display()))
        }
    }
}

#[cfg(not(any(unix, windows)))]
fn ensure_symlink(_source: &Path, _link: &Path, _strict: bool) -> Result<()> {
    Ok(())
}

/// 若目標 `settings.json` 尚不存在且預設目錄有 `settings.json`，原樣複製一份實體檔（`0600`／僅目前使用者 DACL）。
/// `agy` 修改設定時會以 `.tmp` + `rename` 原子取代，因此絕不對 `settings.json` 建符號連結。
fn seed_settings_copy(default_agy_dir: &Path, target_agy_dir: &Path) -> Result<()> {
    let dst = target_agy_dir.join("settings.json");
    if fs::symlink_metadata(&dst).is_ok() {
        return Ok(());
    }
    let src = default_agy_dir.join("settings.json");
    let Ok(bytes) = fs::read(&src) else {
        return Ok(());
    };
    match crate::system::access::private_file(&dst) {
        Ok(mut file) => {
            file.write_all(&bytes)?;
            file.sync_all()?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

/// 啟動外部探測子程序，遇到測試剛寫入腳本的 `ETXTBSY` 時短暫重試。
fn spawn_probe_command(command: &mut Command) -> std::io::Result<std::process::Child> {
    let mut attempts = 0u8;
    loop {
        match command.spawn() {
            Ok(child) => return Ok(child),
            Err(error) if error.raw_os_error() == Some(26) && attempts < 10 => {
                attempts += 1;
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err(error),
        }
    }
}

struct ProbeTempDir(PathBuf);

impl ProbeTempDir {
    fn create() -> Result<Self> {
        let dir = std::env::temp_dir().join(format!(
            "tap-code-agy-probe-{}",
            uuid::Uuid::new_v4().simple()
        ));
        crate::system::access::create_private_dir(&dir)
            .with_context(|| "无法创建探测用临时目录")?;
        crate::system::access::set_mode(&dir, 0o700)?;
        Ok(Self(dir))
    }
}

impl Drop for ProbeTempDir {
    fn drop(&mut self) {
        #[cfg(windows)]
        let _ = crate::system::access::remove_tree_no_follow(&self.0);
        #[cfg(not(windows))]
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// 使用新建空暫存目錄執行 `--gemini_dir <tmp> conversations list` 探測：
/// - 空目錄不含使用者對話，不會因大量歷史列表造成慢速或管線阻塞；
/// - `stdout` 導向 `Stdio::null()`，`stderr` 導向暫存檔，完全避免 64 KB pipe 緩衝死鎖。
fn run_profile_probe_with_timeout(
    program: &Path,
    search: &[PathBuf],
    timeout: Duration,
) -> Result<()> {
    let tmp = ProbeTempDir::create()?;
    let empty_profile = tmp.0.join("empty-profile");
    fs::create_dir(&empty_profile)?;
    let stderr_path = tmp.0.join("stderr.log");
    let mut stderr_opts = fs::OpenOptions::new();
    stderr_opts.create_new(true).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        stderr_opts.mode(0o600);
    }
    let mut stderr_file = stderr_opts.open(&stderr_path)?;
    let stderr_stdio = Stdio::from(stderr_file.try_clone()?);

    let mut command = Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000);
    }
    command
        .args([
            "--gemini_dir",
            &empty_profile.to_string_lossy(),
            "conversations",
            "list",
        ])
        .env(AGY_DISABLE_AUTO_UPDATE_ENV, "true")
        .env(FORCE_FILE_TOKEN_STORAGE_ENV, "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(stderr_stdio);
    if let Some(path) = child_path(program, search) {
        command.env("PATH", path);
    }
    let mut child =
        spawn_probe_command(&mut command).with_context(|| "无法执行 agy 探测独立配置目录支持")?;
    let deadline = Instant::now() + timeout;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("探测 agy 独立配置目录参数（--gemini_dir）超时，已停止启动以避免回退到默认目录");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    if status.success() {
        return Ok(());
    }
    let mut buf = Vec::new();
    let _ = stderr_file.seek(SeekFrom::Start(0));
    let _ = stderr_file.take(4096).read_to_end(&mut buf);
    let lower = String::from_utf8_lossy(&buf).to_ascii_lowercase();
    if status.code() == Some(2)
        || lower.contains("not defined")
        || lower.contains("unknown flag")
        || lower.contains("usage of agy")
    {
        bail!(
            "当前版本的 agy 不支持独立配置目录参数（--gemini_dir），已停止启动以避免回退到默认配置目录"
        );
    }
    let code = status
        .code()
        .map(|c| format!("（退出码 {c}）"))
        .unwrap_or_default();
    bail!("探测 agy 独立配置目录支持失败{code}，已停止启动以避免回退到默认配置目录");
}

fn run_profile_probe(program: &Path, search: &[PathBuf]) -> Result<()> {
    run_profile_probe_with_timeout(program, search, PROBE_TIMEOUT)
}

impl ProfileAccounts for AgyProfiles {
    fn backend_name(&self) -> &'static str {
        "profile-dir"
    }

    fn default_has_login(&self, native: &Native) -> bool {
        token_file_present(&native.agy_dir.join(TOKEN_FILE_NAME))
    }

    fn profile_has_login(&self, profile_dir: &Path) -> bool {
        token_file_present(&profile_dir.join(APP_DATA_SUBDIR).join(TOKEN_FILE_NAME))
    }

    fn prepare_profile(&self, native: &Native, profile_dir: &Path) -> Result<()> {
        ensure_private_dir(profile_dir)?;
        crate::system::access::set_mode(profile_dir, 0o700)?;
        let config_dir = profile_dir.join("config");
        let app_dir = profile_dir.join(APP_DATA_SUBDIR);
        ensure_private_dir(&config_dir)?;
        crate::system::access::set_mode(&config_dir, 0o700)?;
        ensure_private_dir(&app_dir)?;
        crate::system::access::set_mode(&app_dir, 0o700)?;

        // 1. 共用設定：根層 AGENTS.md、GEMINI.md、skills/ 與 config/ 下的共用設定以符號連結指向預設 ~/.gemini。
        if let Some(default_root) = default_gemini_root(native) {
            for rel in ["AGENTS.md", "GEMINI.md", "skills"] {
                let source = default_root.join(rel);
                if fs::symlink_metadata(&source).is_ok() {
                    ensure_symlink(&source, &profile_dir.join(rel), false)?;
                }
            }
            let default_config = default_root.join("config");
            for rel in ["skills", "mcp_config.json", "hooks.json", "plugins"] {
                let source = default_config.join(rel);
                if fs::symlink_metadata(&source).is_ok() {
                    ensure_symlink(&source, &config_dir.join(rel), false)?;
                }
            }
        }

        // 2. 共用對話目錄：brain/ 與 conversations/ 符號連結指向預設 native.agy_dir（缺目錄時以 0700 建立），
        //    使切換帳號後可用 --conversation 接續本地歷史，且 Tap-Code 逐字稿路徑維持單一來源。
        //    若設定檔目錄中已存在同名實體目錄則明確拒絕，絕不靜默分散。
        //    不連結 conversation_summaries.db（各設定檔目錄自行重建，避免 SQLite WAL 符號連結風險）。
        ensure_private_dir(&native.agy_dir)?;
        for dir_name in ["brain", "conversations"] {
            let shared_dir = native.agy_dir.join(dir_name);
            ensure_private_dir(&shared_dir)
                .with_context(|| format!("无法准备共享对话目录 {}", shared_dir.display()))?;
            ensure_symlink(&shared_dir, &app_dir.join(dir_name), true)?;
        }

        // 3. settings.json 維持各自獨立實體檔（agy 修改設定採原子 renameat，不可符號連結）。
        seed_settings_copy(&native.agy_dir, &app_dir)?;
        Ok(())
    }

    fn login_launch(&self, profile_dir: Option<&Path>) -> (Vec<String>, Vec<(String, String)>) {
        match profile_dir {
            Some(dir) => (
                vec![
                    "acp".into(),
                    "--gemini-dir".into(),
                    dir.to_string_lossy().into_owned(),
                    "--login".into(),
                ],
                vec![
                    (FORCE_FILE_TOKEN_STORAGE_ENV.into(), "1".into()),
                    (AGY_DISABLE_AUTO_UPDATE_ENV.into(), "true".into()),
                ],
            ),
            None => (
                vec!["acp".into(), "--login".into()],
                vec![(AGY_DISABLE_AUTO_UPDATE_ENV.into(), "true".into())],
            ),
        }
    }

    fn apply_profile_launch(
        &self,
        profile_dir: Option<&Path>,
        args: &mut Vec<String>,
        env: &mut Vec<(String, String)>,
    ) {
        strip_gemini_dir_args(args);
        if let Some(dir) = profile_dir {
            let mut prefixed = Vec::with_capacity(args.len() + 2);
            prefixed.push("--gemini_dir".into());
            prefixed.push(dir.to_string_lossy().into_owned());
            prefixed.append(args);
            *args = prefixed;
            env.retain(|(name, _)| name != FORCE_FILE_TOKEN_STORAGE_ENV);
            env.push((FORCE_FILE_TOKEN_STORAGE_ENV.into(), "1".into()));
        }
    }

    fn probe_profile_support(
        &self,
        program: &Path,
        search: &[PathBuf],
        _profile_dir: &Path,
    ) -> Result<()> {
        let canonical = fs::canonicalize(program).unwrap_or_else(|_| program.to_path_buf());
        let cache_key = fs::metadata(&canonical)
            .ok()
            .map(|meta| (canonical, meta.len(), modified_ms(&meta)));
        let now = Instant::now();
        if let Some(ref key) = cache_key {
            let cache = probe_cache()
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            if let Some(entry) = cache.get(key) {
                if entry.expires_at.is_none_or(|exp| now < exp) {
                    return entry.result.clone().map_err(|msg| anyhow!(msg));
                }
            }
        }
        let result = run_profile_probe(program, search);
        if let Some(key) = cache_key {
            let expires_at = match &result {
                Ok(()) => None,
                Err(error) if error.to_string().contains("不支持独立配置目录参数") => {
                    None
                }
                // 暫時性錯誤或逾時也做短暫快取，避免短時間內重複阻塞。
                Err(_) => Some(Instant::now() + PROBE_FAILURE_TTL),
            };
            let mut cache = probe_cache()
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            cache.insert(
                key,
                ProbeCacheEntry {
                    result: result.as_ref().map(|_| ()).map_err(ToString::to_string),
                    expires_at,
                },
            );
        }
        result
    }

    fn invalidate_shared_caches(&self, native: &Native) -> Result<()> {
        for scope in scope_cache_paths(native) {
            #[cfg(windows)]
            {
                match crate::system::access::inspect_path_no_follow(&scope)? {
                    Some((is_dir, is_reparse, readonly)) => {
                        if is_dir || is_reparse {
                            continue;
                        }
                        if readonly {
                            let _ = crate::system::access::clear_readonly_no_follow(&scope);
                        }
                        match fs::remove_file(&scope) {
                            Ok(()) => {}
                            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                            Err(error) => {
                                return Err(error)
                                    .with_context(|| "无法清理 Antigravity 身份范围缓存");
                            }
                        }
                    }
                    None => {}
                }
            }
            #[cfg(not(windows))]
            {
                match fs::symlink_metadata(&scope) {
                    Ok(meta) if meta.file_type().is_symlink() || meta.is_dir() => {}
                    Ok(_) => {
                        fs::remove_file(&scope)
                            .with_context(|| "无法清理 Antigravity 身份范围缓存")?;
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
            }
        }
        Ok(())
    }

    fn settings_path(&self, native: &Native, profile_dir: Option<&Path>) -> PathBuf {
        match profile_dir {
            Some(dir) => dir.join(APP_DATA_SUBDIR).join("settings.json"),
            None => native.agy_dir.join("settings.json"),
        }
    }

    fn statusline_env(
        &self,
        native: &Native,
        profile_dir: Option<&Path>,
        account_id: Option<&str>,
        generation: u64,
    ) -> Vec<(String, String)> {
        let settings = self.settings_path(native, profile_dir);
        let mut vars = vec![
            (
                STATUSLINE_SETTINGS_ENV.into(),
                settings.to_string_lossy().into_owned(),
            ),
            (
                STATUSLINE_ACCOUNT_GENERATION_ENV.into(),
                generation.to_string(),
            ),
        ];
        if let Some(id) = account_id.filter(|id| !id.is_empty()) {
            vars.push((STATUSLINE_ACCOUNT_ID_ENV.into(), id.to_string()));
        }
        vars
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn test_native(home: &Path) -> Native {
        Native::new(home.join(".claude"), home.join(".codex"))
            .with_agy_dir(home.join(".gemini/antigravity-cli"))
            .with_search(Some(home.to_path_buf()), None)
            .with_xdg_config_home(Some(home.join(".config")))
    }

    #[test]
    fn prepare_profile_links_shared_config_and_conversations_without_linking_settings_or_token() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        let native = test_native(&home);

        // 建立預設 ~/.gemini 共用檔案與一個不應被複製或連結的令牌檔。
        let gemini = home.join(".gemini");
        fs::create_dir_all(gemini.join("skills/demo")).unwrap();
        fs::create_dir_all(gemini.join("config/skills/sub")).unwrap();
        fs::create_dir_all(&native.agy_dir).unwrap();
        fs::write(gemini.join("AGENTS.md"), "# agents\n").unwrap();
        fs::write(gemini.join("GEMINI.md"), "# gemini\n").unwrap();
        fs::write(gemini.join("config/mcp_config.json"), "{}\n").unwrap();
        fs::write(
            native.agy_dir.join("settings.json"),
            json!({
                "model": "Gemini 4 Neon (High)",
                "theme": "dark",
                "secretToken": "should-never-be-copied",
            })
            .to_string(),
        )
        .unwrap();
        fs::write(
            native.agy_dir.join(TOKEN_FILE_NAME),
            r#"{"token":{"access_token":"never-copy"}}"#,
        )
        .unwrap();

        let profile = tmp.path().join("data/accounts/agy/acct-1/profile");
        AgyProfiles.prepare_profile(&native, &profile).unwrap();

        #[cfg(unix)]
        {
            for (link, target) in [
                (profile.join("AGENTS.md"), gemini.join("AGENTS.md")),
                (profile.join("GEMINI.md"), gemini.join("GEMINI.md")),
                (profile.join("skills"), gemini.join("skills")),
                (profile.join("config/skills"), gemini.join("config/skills")),
                (
                    profile.join("config/mcp_config.json"),
                    gemini.join("config/mcp_config.json"),
                ),
                (
                    profile.join("antigravity-cli/brain"),
                    native.agy_dir.join("brain"),
                ),
                (
                    profile.join("antigravity-cli/conversations"),
                    native.agy_dir.join("conversations"),
                ),
            ] {
                assert!(
                    fs::symlink_metadata(&link)
                        .unwrap()
                        .file_type()
                        .is_symlink(),
                    "{} 應為符號連結",
                    link.display()
                );
                assert_eq!(fs::read_link(&link).unwrap(), target);
            }
        }

        #[cfg(windows)]
        {
            for (link, target) in [
                (profile.join("skills"), gemini.join("skills")),
                (
                    profile.join("config").join("skills"),
                    gemini.join("config").join("skills"),
                ),
                (
                    profile.join("antigravity-cli").join("brain"),
                    native.agy_dir.join("brain"),
                ),
                (
                    profile.join("antigravity-cli").join("conversations"),
                    native.agy_dir.join("conversations"),
                ),
            ] {
                let inspected = crate::system::access::inspect_path_no_follow(&link)
                    .unwrap()
                    .expect("junction exists");
                assert!(
                    inspected.0 && inspected.1,
                    "{} 應為目錄聯結",
                    link.display()
                );
                assert_eq!(
                    fs::canonicalize(&link).unwrap(),
                    fs::canonicalize(&target).unwrap()
                );
            }
            assert_eq!(
                fs::read_to_string(profile.join("AGENTS.md")).unwrap(),
                "# agents\n"
            );
            assert_eq!(
                fs::read_to_string(profile.join("GEMINI.md")).unwrap(),
                "# gemini\n"
            );
            assert_eq!(
                fs::read_to_string(profile.join("config").join("mcp_config.json")).unwrap(),
                "{}\n"
            );
            assert!(crate::system::access::only_current_user(&profile).unwrap());
            assert!(
                crate::system::access::only_current_user(&profile.join("antigravity-cli")).unwrap()
            );
        }

        // settings.json 必須為獨立實體檔（0600／OnlyUser），且原樣複製全部欄位不做鍵名過濾。
        let settings = profile.join("antigravity-cli/settings.json");
        let meta = fs::symlink_metadata(&settings).unwrap();
        assert!(!meta.file_type().is_symlink());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        }
        #[cfg(windows)]
        {
            assert!(crate::system::access::only_current_user(&settings).unwrap());
            assert_ne!(
                crate::system::access::file_handle_id(&fs::File::open(&settings).unwrap()),
                crate::system::access::file_handle_id(
                    &fs::File::open(native.agy_dir.join("settings.json")).unwrap()
                )
            );
        }
        let copied: serde_json::Value =
            serde_json::from_slice(&fs::read(&settings).unwrap()).unwrap();
        assert_eq!(copied["model"], "Gemini 4 Neon (High)");
        assert_eq!(copied["secretToken"], "should-never-be-copied");

        // 絕不複製或連結令牌檔，也不連結 conversation_summaries.db。
        assert!(!profile
            .join("antigravity-cli")
            .join(TOKEN_FILE_NAME)
            .exists());
        assert!(!profile
            .join("antigravity-cli/conversation_summaries.db")
            .exists());
        assert!(AgyProfiles.default_has_login(&native));
        assert!(!AgyProfiles.profile_has_login(&profile));
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn prepare_profile_rejects_existing_real_brain_directory_and_creates_default_dirs_0700() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        let native = test_native(&home);
        let profile = tmp.path().join("data/accounts/agy/acct-2/profile");
        AgyProfiles.prepare_profile(&native, &profile).unwrap();
        // 原本不存在的 ~/.gemini 與共用目錄以 0700／OnlyUser 建立。
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::symlink_metadata(native.agy_dir.join("brain"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
        #[cfg(windows)]
        {
            assert!(
                crate::system::access::only_current_user(&native.agy_dir.join("brain")).unwrap()
            );
        }

        // 若設定檔目錄中已有實體 brain/ 目錄，明確拒絕以避免對話分散。
        let broken = tmp.path().join("data/accounts/agy/acct-3/profile");
        fs::create_dir_all(broken.join("antigravity-cli").join("brain")).unwrap();
        let err = AgyProfiles
            .prepare_profile(&native, &broken)
            .unwrap_err()
            .to_string();
        assert!(err.contains("独立实体目录"), "{err}");
    }

    #[test]
    fn launch_and_login_args_match_default_vs_profile_rules() {
        let profile = Path::new("/data/accounts/agy/a1/profile");
        let (login_args, login_env) = AgyProfiles.login_launch(Some(profile));
        assert_eq!(
            login_args,
            vec![
                "acp",
                "--gemini-dir",
                "/data/accounts/agy/a1/profile",
                "--login"
            ]
        );
        assert!(login_env
            .iter()
            .any(|(k, v)| k == FORCE_FILE_TOKEN_STORAGE_ENV && v == "1"));
        assert!(!login_args.iter().any(|a| a.contains("app-data-dir")));

        let (default_login, _) = AgyProfiles.login_launch(None);
        assert_eq!(default_login, vec!["acp", "--login"]);

        // 獨立帳號：帶 --gemini_dir 且強制檔案令牌儲存，並替換舊的 --gemini_dir / -gemini_dir。
        let mut args = vec![
            "-gemini_dir".into(),
            "/old/single".into(),
            "--gemini_dir=/old/inline".into(),
            "--conversation".into(),
            "conv-1".into(),
        ];
        let mut env = vec![(FORCE_FILE_TOKEN_STORAGE_ENV.into(), "custom".into())];
        AgyProfiles.apply_profile_launch(Some(profile), &mut args, &mut env);
        assert_eq!(
            args,
            vec![
                "--gemini_dir",
                "/data/accounts/agy/a1/profile",
                "--conversation",
                "conv-1"
            ]
        );
        assert_eq!(env, vec![(FORCE_FILE_TOKEN_STORAGE_ENV.into(), "1".into())]);

        // 預設帳號：不帶 --gemini_dir，且不移除使用者自行設定的 AGY_CLI_FORCE_FILE_TOKEN_STORAGE。
        let mut default_args = vec![
            "-gemini_dir=/old/single".into(),
            "--conversation".into(),
            "conv-1".into(),
        ];
        let mut default_env = vec![(FORCE_FILE_TOKEN_STORAGE_ENV.into(), "user-set".into())];
        AgyProfiles.apply_profile_launch(None, &mut default_args, &mut default_env);
        assert_eq!(default_args, vec!["--conversation", "conv-1"]);
        assert_eq!(
            default_env,
            vec![(FORCE_FILE_TOKEN_STORAGE_ENV.into(), "user-set".into())]
        );

        // 沒有作用中帳號時，statusline_env 不寫 TAP_CODE_ACCOUNT_ID。
        let tmp = tempfile::tempdir().unwrap();
        let native = test_native(tmp.path());
        let env_none = AgyProfiles.statusline_env(&native, None, None, 0);
        assert!(!env_none.iter().any(|(k, _)| k == STATUSLINE_ACCOUNT_ID_ENV));
        assert!(env_none
            .iter()
            .any(|(k, v)| k == STATUSLINE_ACCOUNT_GENERATION_ENV && v == "0"));
    }

    #[cfg(unix)]
    #[test]
    fn probe_handles_large_output_without_blocking_and_enforces_timeout() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = tempfile::tempdir().unwrap();

        // 1. 大量輸出（stdout 與 stderr 各約 256 KB）：使用純 shell 內建輸出，不得卡死 pipe 緩衝。
        let noisy = tmp.path().join("fake-agy-noisy");
        fs::write(
            &noisy,
            "#!/bin/sh\n\
             chunk='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'\n\
             chunk=\"$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk$chunk\"\n\
             i=0\n\
             while [ $i -lt 256 ]; do\n\
               printf '%s\\n' \"$chunk\"\n\
               printf '%s\\n' \"$chunk\" >&2\n\
               i=$((i + 1))\n\
             done\n\
             exit 0\n",
        )
        .unwrap();
        fs::set_permissions(&noisy, fs::Permissions::from_mode(0o755)).unwrap();
        let started = Instant::now();
        run_profile_probe_with_timeout(&noisy, &[], Duration::from_secs(5)).unwrap();
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "大量輸出探測不應阻塞：{:?}",
            started.elapsed()
        );

        // 2. 子程序逾時：準時結束子程序並回報逾時錯誤。
        let slow = tmp.path().join("fake-agy-slow");
        fs::write(&slow, "#!/bin/sh\nexec /bin/sleep 30\n").unwrap();
        fs::set_permissions(&slow, fs::Permissions::from_mode(0o755)).unwrap();
        let started = Instant::now();
        let err = run_profile_probe_with_timeout(&slow, &[], Duration::from_millis(200))
            .unwrap_err()
            .to_string();
        assert!(err.contains("超时"), "{err}");
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "逾時應迅速中斷：{:?}",
            started.elapsed()
        );
    }

    #[cfg(unix)]
    #[test]
    fn probe_profile_support_accepts_supported_binary_and_rejects_unsupported_flag() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = tempfile::tempdir().unwrap();
        let profile = tmp.path().join("profile");
        fs::create_dir_all(&profile).unwrap();

        // 1. 支援 --gemini_dir 的假 agy。
        let ok_bin = tmp.path().join("fake-agy-ok");
        fs::write(
            &ok_bin,
            "#!/bin/sh\nif [ \"$1\" = \"--gemini_dir\" ] && [ \"$3\" = \"conversations\" ] && [ \"$4\" = \"list\" ]; then\n  echo 'No saved conversations found.'\n  exit 0\nfi\nexit 2\n",
        )
        .unwrap();
        fs::set_permissions(&ok_bin, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(AgyProfiles
            .probe_profile_support(&ok_bin, &[], &profile)
            .is_ok());

        // 2. 不支援 --gemini_dir 的假 agy（模擬改版移除旗標回 exit 2）。
        let bad_bin = tmp.path().join("fake-agy-bad");
        fs::write(
            &bad_bin,
            "#!/bin/sh\necho 'flags provided but not defined: -gemini_dir' >&2\necho 'Usage of agy:' >&2\nexit 2\n",
        )
        .unwrap();
        fs::set_permissions(&bad_bin, fs::Permissions::from_mode(0o755)).unwrap();
        let err = AgyProfiles
            .probe_profile_support(&bad_bin, &[], &profile)
            .unwrap_err()
            .to_string();
        assert!(
            err.contains("不支持独立配置目录参数"),
            "錯誤訊息應明確拒絕而不靜默退回：{err}"
        );
    }

    #[test]
    fn invalidate_shared_caches_removes_only_scope_cache_and_never_touches_token() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        let native = test_native(&home);
        let scopes = scope_cache_paths(&native);
        for scope in &scopes {
            fs::create_dir_all(scope.parent().unwrap()).unwrap();
            fs::write(scope, "scope-cache").unwrap();
        }
        let token = native.agy_dir.join(TOKEN_FILE_NAME);
        fs::create_dir_all(token.parent().unwrap()).unwrap();
        fs::write(&token, "untouched-token").unwrap();

        AgyProfiles.invalidate_shared_caches(&native).unwrap();
        for scope in &scopes {
            assert!(!scope.exists(), "{}", scope.display());
        }
        assert_eq!(fs::read_to_string(&token).unwrap(), "untouched-token");
    }
}
