//! A 端影子倉庫、git 環境隔離、目錄鎖（程序內 FIFO＋`flock`）與背景 repack 排程。

use super::PoolError;
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::OsString;
#[cfg(not(windows))]
use std::fs::OpenOptions;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::time::{Duration, Instant};

/// 預設等目錄鎖上限（30 秒）。
pub const DEFAULT_LOCK_TIMEOUT: Duration = Duration::from_secs(30);
/// 鬆散物件超過此數量時排程 `git repack -d -q`。
pub const LOOSE_OBJECT_THRESHOLD: usize = 1000;
/// pack 檔超過此數量時排程 `git repack -ad -q`。
pub const PACK_FILE_THRESHOLD: usize = 20;

/// 一個共享在 A 端 `<data_dir>/pool/shares/<shareId>/` 底下的全部路徑。
#[derive(Clone, Debug)]
pub struct SharePaths {
    pub root: PathBuf,
    pub shadow_git: PathBuf,
    pub state_dir: PathBuf,
    pub folder_lock: PathBuf,
    pub receive_lock: PathBuf,
    pub snapshot_intent: PathBuf,
    pub stat_cache: PathBuf,
    pub modes_file: PathBuf,
    pub git_home: PathBuf,
    pub streams_dir: PathBuf,
    pub recovery_dir: PathBuf,
}

impl SharePaths {
    pub fn for_share(data_dir: &Path, share_id: &str) -> Self {
        let root = data_dir.join("pool").join("shares").join(share_id);
        let state_dir = root.join("state");
        Self {
            shadow_git: root.join("shadow.git"),
            folder_lock: state_dir.join("folder.lock"),
            receive_lock: state_dir.join("receive.lock"),
            snapshot_intent: state_dir.join("snapshot.json"),
            stat_cache: state_dir.join("stat-cache"),
            modes_file: state_dir.join("modes.json"),
            git_home: state_dir.join("home"),
            streams_dir: state_dir.join("streams"),
            recovery_dir: root.join("recovery"),
            state_dir,
            root,
        }
    }

    /// 建立此共享所需的全部資料夾（目錄一律 0700）。
    pub fn ensure_dirs(&self, data_dir: &Path) -> Result<(), PoolError> {
        let pool_dir = data_dir.join("pool");
        let shares_dir = pool_dir.join("shares");
        for dir in [
            pool_dir.as_path(),
            shares_dir.as_path(),
            self.root.as_path(),
            self.state_dir.as_path(),
            self.git_home.as_path(),
            self.streams_dir.as_path(),
            self.recovery_dir.as_path(),
        ] {
            ensure_dir_0700(dir)?;
        }
        Ok(())
    }
}

pub fn ensure_dir_0700(dir: &Path) -> Result<(), PoolError> {
    #[cfg(windows)]
    {
        match crate::system::access::create_private_dir(dir) {
            Ok(()) => return Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(_) => {
                fs::create_dir_all(dir)
                    .map_err(|e| PoolError::internal(format!("创建目录失败：{e}")))?;
            }
        }
        crate::system::access::set_mode(dir, 0o700)
            .map_err(|e| PoolError::internal(format!("设置目录权限失败：{e}")))?;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        fs::create_dir_all(dir).map_err(|e| PoolError::internal(format!("创建目录失败：{e}")))?;
        crate::system::access::set_mode(dir, 0o700)
            .map_err(|e| PoolError::internal(format!("设置目录权限失败：{e}")))?;
        Ok(())
    }
}

/// 不接受只做 fsync 的降級：批次屏障必須真的要求裝置清除快取。
#[cfg(target_os = "macos")]
pub(super) fn full_sync(file: &File) -> std::io::Result<()> {
    use std::os::unix::io::AsRawFd;
    // SAFETY: 有效描述符在呼叫期間保持開啟。F_FULLFSYNC 不帶附加參數。
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_FULLFSYNC) } == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// 單檔刷盤：Linux 使用 `sync_all`，macOS 使用 `F_FULLFSYNC`。
pub fn fsync_file(file: &File) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        let Err(error) = full_sync(file) else {
            return Ok(());
        };
        // 既有單檔寫入在不支援的檔案系統上仍可用 fsync；批次屏障不使用此降級。
        match error.raw_os_error() {
            Some(libc::EINVAL | libc::ENOTSUP | libc::ENOTTY) => file.sync_all(),
            _ => Err(error),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        file.sync_all()
    }
}

/// 目錄刷盤，確保改名或建立項目落盤。
pub fn fsync_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        let file = File::open(dir)?;
        fsync_file(&file)
    }
    #[cfg(windows)]
    {
        super::win_fs::flush_dir_path(dir)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = dir;
        Ok(())
    }
}

/// 不跟隨重解析點／符號連結的安全目錄刪除（僅用於 Core 私有目錄與影子倉庫）。
pub fn remove_dir_safe(path: &Path) -> std::io::Result<()> {
    #[cfg(windows)]
    {
        super::win_fs::remove_dir_no_follow(path)
    }
    #[cfg(not(windows))]
    {
        match fs::remove_dir_all(path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(err),
        }
    }
}

/// 臨時檔（0600 或指定權限）＋刷盤＋原子改名＋刷上層目錄。
pub fn write_file_atomic(path: &Path, bytes: &[u8], mode: u32) -> Result<(), PoolError> {
    #[cfg(not(unix))]
    let _ = mode;
    let parent = path
        .parent()
        .ok_or_else(|| PoolError::internal("目标路径缺少上层目录"))?;
    let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let tmp = parent.join(format!(".{name}.{}.tmp", uuid::Uuid::new_v4()));
    let result = (|| -> std::io::Result<()> {
        #[cfg(windows)]
        let mut file = crate::system::access::private_file(&tmp)?;
        #[cfg(not(windows))]
        let mut file = {
            let mut opts = OpenOptions::new();
            opts.create_new(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(mode);
            }
            opts.open(&tmp)?
        };
        file.write_all(bytes)?;
        fsync_file(&file)?;
        drop(file);
        #[cfg(unix)]
        {
            let _ = crate::system::access::set_mode(&tmp, mode);
        }
        #[cfg(windows)]
        crate::system::access::move_replace(&tmp, path)?;
        #[cfg(not(windows))]
        fs::rename(&tmp, path)?;
        fsync_dir(parent)?;
        Ok(())
    })();
    if let Err(err) = result {
        let _ = fs::remove_file(&tmp);
        return Err(PoolError::internal(format!("写入文件失败：{err}")));
    }
    Ok(())
}

/// 尋找 git 執行檔位置與最小安全的 PATH（只含系統標準目錄與 git 所在目錄）。
pub fn git_binary_and_path() -> (PathBuf, OsString) {
    let mut found: Option<PathBuf> = None;
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let candidate = dir.join(if cfg!(windows) { "git.exe" } else { "git" });
            if candidate.is_file() {
                found = Some(candidate);
                break;
            }
        }
    }
    if found.is_none() {
        #[cfg(windows)]
        {
            let mut candidates: Vec<PathBuf> = Vec::new();
            for var in ["ProgramFiles", "ProgramFiles(x86)"] {
                if let Some(base) = std::env::var_os(var) {
                    let base = PathBuf::from(base);
                    candidates.push(base.join("Git").join("cmd").join("git.exe"));
                    candidates.push(base.join("Git").join("bin").join("git.exe"));
                }
            }
            if let Some(local) = std::env::var_os("LOCALAPPDATA") {
                candidates.push(
                    PathBuf::from(local)
                        .join("Programs")
                        .join("Git")
                        .join("cmd")
                        .join("git.exe"),
                );
            }
            candidates.push(PathBuf::from(r"C:\Program Files\Git\cmd\git.exe"));
            candidates.push(PathBuf::from(r"C:\Program Files\Git\bin\git.exe"));
            for candidate in candidates {
                if candidate.is_file() {
                    found = Some(candidate);
                    break;
                }
            }
        }
        #[cfg(not(windows))]
        {
            for fallback in [
                "/usr/bin/git",
                "/usr/local/bin/git",
                "/opt/homebrew/bin/git",
            ] {
                let p = Path::new(fallback);
                if p.is_file() {
                    found = Some(p.to_path_buf());
                    break;
                }
            }
        }
    }
    let bin = found.unwrap_or_else(|| PathBuf::from(if cfg!(windows) { "git.exe" } else { "git" }));
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut push_unique = |dir: PathBuf| {
        #[cfg(windows)]
        let dir =
            PathBuf::from(crate::winpath::strip_verbatim(&dir.to_string_lossy()).into_owned());
        if dir.as_os_str().is_empty() {
            return;
        }
        #[cfg(windows)]
        let exists = {
            let key = crate::winpath::comparison_key(&dir.to_string_lossy());
            dirs.iter()
                .any(|d| crate::winpath::comparison_key(&d.to_string_lossy()) == key)
        };
        #[cfg(not(windows))]
        let exists = dirs.iter().any(|d| d == &dir);
        if !exists {
            dirs.push(dir);
        }
    };
    if let Some(parent) = bin.parent() {
        push_unique(parent.to_path_buf());
    }
    #[cfg(windows)]
    {
        if let Some(sys_root) = std::env::var_os("SystemRoot") {
            let root = PathBuf::from(sys_root);
            push_unique(root.join("System32"));
            push_unique(root);
        } else {
            push_unique(PathBuf::from(r"C:\Windows\System32"));
            push_unique(PathBuf::from(r"C:\Windows"));
        }
    }
    #[cfg(not(windows))]
    {
        for std_dir in ["/usr/local/bin", "/usr/bin", "/bin"] {
            push_unique(PathBuf::from(std_dir));
        }
    }
    let path = std::env::join_paths(&dirs).unwrap_or_default();
    (bin, path)
}

#[cfg(windows)]
fn prepare_windows_git_sandbox(base: &Path) -> (PathBuf, PathBuf, PathBuf) {
    let base = PathBuf::from(crate::winpath::strip_verbatim(&base.to_string_lossy()).into_owned());
    let root = base.join(".pool-git");
    let home = root.join("home");
    let tmp = root.join("tmp");
    let cfg = root.join("gitconfig");
    let _ = ensure_dir_0700(&root);
    let _ = ensure_dir_0700(&home);
    let _ = ensure_dir_0700(&tmp);
    if !cfg.exists() {
        let _ = crate::system::access::private_file(&cfg);
    }
    (home, tmp, cfg)
}

/// 建立隔離環境的 git 命令：先清空全部環境變數，再只帶必要變數，
/// 不讀使用者的 git 設定、不跑過濾器，也不會繼承憑據或 `TAP_CODE_*`。
pub fn isolated_git_cmd(shadow_dir: Option<&Path>, git_home: &Path) -> Command {
    let (bin, min_path) = git_binary_and_path();
    let mut cmd = Command::new(bin);
    cmd.env_clear();
    if let Some(dir) = shadow_dir {
        #[cfg(windows)]
        let dir =
            PathBuf::from(crate::winpath::strip_verbatim(&dir.to_string_lossy()).into_owned());
        cmd.env("GIT_DIR", dir);
    }
    #[cfg(windows)]
    {
        for keep in ["SystemRoot", "SystemDrive", "ComSpec"] {
            if let Some(value) = std::env::var_os(keep) {
                cmd.env(keep, value);
            }
        }
        let (home, tmp, cfg) = prepare_windows_git_sandbox(git_home);
        cmd.env("HOME", &home)
            .env("USERPROFILE", &home)
            .env("TEMP", &tmp)
            .env("TMP", &tmp)
            .env("GIT_CONFIG_GLOBAL", &cfg)
            .env("GCM_INTERACTIVE", "never");
    }
    #[cfg(not(windows))]
    {
        cmd.env("HOME", git_home)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    }
    cmd.env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C.UTF-8")
        .env("PATH", min_path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    cmd
}

/// 依 Git 版本選擇寫入鬆散／打包物件時的刷盤設定（macOS、Windows 使用；Linux 由 `syncfs` 一次刷盤）。
/// - Git 2.37+：`core.fsync=loose-object,pack,pack-metadata` 搭配 `core.fsyncMethod=batch`，避免逐檔硬體屏障。
/// - Git 2.36：`core.fsync=loose-object,pack,pack-metadata`。
/// - Git 2.26–2.35：`core.fsyncObjectFiles=true`（2.36+ 已棄用並會向 stderr 印警告，僅舊版使用）。
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub(super) fn object_fsync_args(version: (u32, u32)) -> &'static [&'static str] {
    if version >= (2, 37) {
        &[
            "-c",
            "core.fsync=loose-object,pack,pack-metadata",
            "-c",
            "core.fsyncMethod=batch",
        ]
    } else if version >= (2, 36) {
        &["-c", "core.fsync=loose-object,pack,pack-metadata"]
    } else {
        &["-c", "core.fsyncObjectFiles=true"]
    }
}

#[cfg(not(target_os = "linux"))]
fn cached_git_version() -> (u32, u32) {
    static VERSION: std::sync::OnceLock<(u32, u32)> = std::sync::OnceLock::new();
    *VERSION.get_or_init(|| check_git_version().unwrap_or((2, 36)))
}

/// 建立會寫入物件的隔離 git 命令：在非 Linux 平台啟用物件內容刷盤，配合後續目錄刷盤確保斷電不留空物件。
pub(super) fn isolated_git_object_write_cmd(shadow_dir: Option<&Path>, git_home: &Path) -> Command {
    #[cfg_attr(target_os = "linux", allow(unused_mut))]
    let mut cmd = isolated_git_cmd(shadow_dir, git_home);
    #[cfg(not(target_os = "linux"))]
    cmd.args(object_fsync_args(cached_git_version()));
    cmd
}

/// 檢查本機 git 版本是否為 2.26 以上。
pub fn check_git_version() -> Result<(u32, u32), PoolError> {
    let (bin, min_path) = git_binary_and_path();
    let mut cmd = Command::new(bin);
    cmd.arg("--version").env_clear();
    #[cfg(windows)]
    {
        for keep in ["SystemRoot", "SystemDrive", "ComSpec"] {
            if let Some(value) = std::env::var_os(keep) {
                cmd.env(keep, value);
            }
        }
        cmd.env("GIT_CONFIG_GLOBAL", "");
    }
    #[cfg(not(windows))]
    {
        cmd.env("GIT_CONFIG_GLOBAL", "/dev/null");
    }
    let output = cmd
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C.UTF-8")
        .env("PATH", min_path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| PoolError::internal(format!("无法执行 git：{e}")))?;
    if !output.status.success() {
        return Err(PoolError::internal("无法获取 git 版本"));
    }
    let text = String::from_utf8_lossy(&output.stdout);
    parse_git_version(&text)
}

/// 解析 `git --version` 輸出並核對是否 ≥ 2.26。
pub fn parse_git_version(text: &str) -> Result<(u32, u32), PoolError> {
    let token = text
        .split_whitespace()
        .find(|w| w.chars().next().is_some_and(|c| c.is_ascii_digit()))
        .unwrap_or(text.trim());
    let mut parts = token.split('.');
    let major = parts
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .ok_or_else(|| PoolError::git_too_old(token))?;
    let minor = parts
        .next()
        .and_then(|s| {
            let digits: String = s.chars().take_while(|c| c.is_ascii_digit()).collect();
            digits.parse::<u32>().ok()
        })
        .ok_or_else(|| PoolError::git_too_old(token))?;
    if (major, minor) < (2, 26) {
        return Err(PoolError::git_too_old(token));
    }
    Ok((major, minor))
}

/// 執行隔離的 git 子命令並核對退出碼。
pub fn run_git_checked(mut cmd: Command, what: &str) -> Result<Vec<u8>, PoolError> {
    let output = cmd
        .output()
        .map_err(|e| PoolError::snapshot_failed(format!("{what} 启动失败：{e}")))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let detail = if stderr.is_empty() {
            format!("退出码 {:?}", output.status.code())
        } else {
            stderr
        };
        return Err(PoolError::snapshot_failed(format!("{what} 失败：{detail}")));
    }
    Ok(output.stdout)
}

/// 單引號跳脫供 POSIX shell 包裝腳本使用。
fn shell_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\\''"))
}

/// 寫入或重寫影子倉庫的 `hooks/pre-receive`（移除其他預設範例 hook，只保留這一個）。
pub fn write_pre_receive_hook(
    shadow_dir: &Path,
    data_dir: &Path,
    share_id: &str,
    server_program: &Path,
) -> Result<(), PoolError> {
    let hooks_dir = shadow_dir.join("hooks");
    ensure_dir_0700(&hooks_dir)?;
    if let Ok(entries) = fs::read_dir(&hooks_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.file_name().and_then(|s| s.to_str()) != Some("pre-receive") {
                let _ = fs::remove_file(&path);
            }
        }
    }
    #[cfg(windows)]
    let script = {
        let prog =
            crate::winpath::strip_verbatim(&server_program.to_string_lossy()).replace('\\', "/");
        let data = crate::winpath::strip_verbatim(&data_dir.to_string_lossy()).replace('\\', "/");
        format!(
            "#!/bin/sh\n# 由 Tap-Code 执行内核产生；不要手动修改。\nexport MSYS_NO_PATHCONV=1\nexport MSYS2_ARG_CONV_EXCL='*'\nexec {} --data-dir {} pool pre-receive {}\n",
            shell_quote(&prog),
            shell_quote(&data),
            shell_quote(share_id),
        )
    };
    #[cfg(not(windows))]
    let script = format!(
        "#!/bin/sh\n# 由 Tap-Code 执行内核产生；不要手动修改。\nexec {} --data-dir {} pool pre-receive {}\n",
        shell_quote(&server_program.to_string_lossy()),
        shell_quote(&data_dir.to_string_lossy()),
        shell_quote(share_id),
    );
    write_file_atomic(&hooks_dir.join("pre-receive"), script.as_bytes(), 0o700)
}

/// 於 `shadow_dir` 初始化一座隔離的裸影子倉庫並套用隔離設定與 `pre-receive` hook。
pub fn init_shadow_repo(
    initial_branch: &str,
    shadow_dir: &Path,
    git_home: &Path,
    data_dir: &Path,
    share_id: &str,
    server_program: &Path,
) -> Result<(), PoolError> {
    ensure_dir_0700(git_home)?;
    ensure_dir_0700(shadow_dir)?;

    // `git init --bare` 加 `symbolic-ref HEAD` 同時相容 git 2.26–2.27（`-b` 自 2.28 起才有）。
    let mut init = isolated_git_cmd(None, git_home);
    init.args(["init", "--bare"]).arg(shadow_dir);
    run_git_checked(init, "git init --bare")?;

    let mut sym = isolated_git_cmd(Some(shadow_dir), git_home);
    sym.args([
        "symbolic-ref",
        "HEAD",
        &format!("refs/heads/{initial_branch}"),
    ]);
    run_git_checked(sym, "git symbolic-ref HEAD")?;

    for (key, value) in [
        ("receive.denyNonFastForwards", "true"),
        ("receive.denyDeletes", "true"),
        ("receive.fsckObjects", "true"),
        ("core.logAllRefUpdates", "always"),
        ("gc.auto", "0"),
        ("receive.autogc", "false"),
    ] {
        let mut cfg = isolated_git_cmd(Some(shadow_dir), git_home);
        cfg.args(["config", key, value]);
        run_git_checked(cfg, "git config")?;
    }
    #[cfg(windows)]
    for (key, value) in [
        ("core.autocrlf", "false"),
        ("core.fileMode", "false"),
        ("core.symlinks", "false"),
        ("core.protectNTFS", "true"),
        ("core.longpaths", "true"),
    ] {
        let mut cfg = isolated_git_cmd(Some(shadow_dir), git_home);
        cfg.args(["config", key, value]);
        run_git_checked(cfg, "git config")?;
    }

    write_pre_receive_hook(shadow_dir, data_dir, share_id, server_program)?;
    Ok(())
}

pub(super) enum RefReadError {
    /// Git 子程序無法啟動或執行失敗（例如影子倉庫暫時不可讀、檔案系統錯誤或物件讀取失敗）。
    Transient(PoolError),
    /// 引用名稱無效、引用檔內容損壞、指向非提交物件或被改為符號引用。
    Corrupt(PoolError),
}

impl From<RefReadError> for PoolError {
    fn from(err: RefReadError) -> Self {
        match err {
            RefReadError::Transient(e) | RefReadError::Corrupt(e) => e,
        }
    }
}

/// 只接受能解析為提交的直接引用。Git 可在略過損壞引用後仍以 0 退出。
pub(super) fn references_typed(
    paths: &SharePaths,
    pattern: &str,
) -> Result<HashMap<String, String>, RefReadError> {
    let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args([
        "for-each-ref",
        "--format=%(refname) %(objectname) %(objecttype) %(symref)",
        pattern,
    ]);
    let out = cmd
        .output()
        .map_err(|e| RefReadError::Transient(PoolError::internal(e)))?;
    if !out.status.success() {
        return Err(RefReadError::Transient(PoolError::snapshot_failed(
            "无法读取共享分支",
        )));
    }
    let damaged = || RefReadError::Corrupt(PoolError::internal("共享分支引用损坏"));
    if !out.stderr.is_empty() {
        return Err(damaged());
    }
    let mut refs = HashMap::new();
    for line in std::str::from_utf8(&out.stdout)
        .map_err(|_| damaged())?
        .lines()
    {
        let (name, rest) = line.split_once(' ').ok_or_else(damaged)?;
        let oid = rest
            .strip_suffix(" commit ")
            .filter(|oid| super::frame::valid_oid(oid))
            .ok_or_else(damaged)?;
        refs.insert(name.to_owned(), oid.to_owned());
    }
    Ok(refs)
}

pub(super) fn references(
    paths: &SharePaths,
    pattern: &str,
) -> Result<HashMap<String, String>, PoolError> {
    references_typed(paths, pattern).map_err(Into::into)
}

pub(super) fn read_head_typed(
    paths: &SharePaths,
    branch: &str,
) -> Result<Option<String>, RefReadError> {
    let reference = format!("refs/heads/{branch}");
    let mut check = isolated_git_cmd(None, &paths.git_home);
    check.args(["check-ref-format", &reference]);
    let check_out = check.output().map_err(|e| {
        RefReadError::Transient(PoolError::snapshot_failed(format!(
            "git check-ref-format 启动失败：{e}"
        )))
    })?;
    if !check_out.status.success() {
        return if check_out.status.code() == Some(1) {
            Err(RefReadError::Corrupt(PoolError::internal(
                "共享分支名称格式有误",
            )))
        } else {
            Err(RefReadError::Transient(PoolError::snapshot_failed(
                "git check-ref-format 失败",
            )))
        };
    }
    let value = references_typed(paths, &reference)?.remove(&reference);
    // for-each-ref 會靜默跳過指向不存在目標的符號引用。
    if value.is_none() {
        let mut sym = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        sym.args(["symbolic-ref", "-q", &reference]);
        let out = sym
            .output()
            .map_err(|e| RefReadError::Transient(PoolError::internal(e)))?;
        match (out.status.code(), out.stderr.is_empty()) {
            (Some(1), true) => {}
            (Some(0), _) | (Some(1), false) => {
                return Err(RefReadError::Corrupt(PoolError::internal(
                    "共享分支引用损坏",
                )));
            }
            _ => {
                return Err(RefReadError::Transient(PoolError::snapshot_failed(
                    "无法读取共享分支",
                )));
            }
        }
    }
    Ok(value)
}

pub fn read_head(paths: &SharePaths, branch: &str) -> Result<Option<String>, PoolError> {
    read_head_typed(paths, branch).map_err(Into::into)
}

/// 讀取影子倉庫的 `core.ignorecase` 設定（未設定時視為 `false`）。
pub(super) fn ignore_case(paths: &SharePaths) -> Result<bool, PoolError> {
    let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(["config", "--bool", "core.ignorecase"]);
    let out = cmd
        .output()
        .map_err(|e| PoolError::snapshot_failed(format!("git config 启动失败：{e}")))?;
    if out.status.success() {
        return match std::str::from_utf8(&out.stdout).ok().map(str::trim) {
            Some("true") => Ok(true),
            Some("false") => Ok(false),
            _ => Err(PoolError::snapshot_failed("无法解析共享仓库大小写配置")),
        };
    }
    if out.status.code() == Some(1) && out.stderr.is_empty() {
        return Ok(false);
    }
    Err(PoolError::snapshot_failed("无法读取共享仓库大小写配置"))
}

/// 讀取指定提交的樹雜湊（`commit^{tree}`）。
pub fn read_commit_tree(
    shadow_dir: &Path,
    git_home: &Path,
    commit: &str,
) -> Result<String, PoolError> {
    let mut cmd = isolated_git_cmd(Some(shadow_dir), git_home);
    cmd.args(["rev-parse", "--verify", &format!("{commit}^{{tree}}")]);
    let out = run_git_checked(cmd, "git rev-parse tree")?;
    Ok(String::from_utf8_lossy(&out).trim().to_string())
}

// ============================================================================
// 目錄鎖：程序內嚴格 FIFO 排隊＋跨程序 `state/folder.lock` flock
// ============================================================================

struct FifoState {
    holder: Option<u64>,
    next_ticket: u64,
    queue: VecDeque<u64>,
}

struct FifoLock {
    state: Mutex<FifoState>,
    ready: Condvar,
}

impl FifoLock {
    fn new() -> Self {
        Self {
            state: Mutex::new(FifoState {
                holder: None,
                next_ticket: 1,
                queue: VecDeque::new(),
            }),
            ready: Condvar::new(),
        }
    }

    fn acquire(&self, deadline: Instant) -> Result<u64, PoolError> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let ticket = st.next_ticket;
        st.next_ticket = st.next_ticket.wrapping_add(1).max(1);
        st.queue.push_back(ticket);
        loop {
            if st.holder.is_none() && st.queue.front() == Some(&ticket) {
                st.queue.pop_front();
                st.holder = Some(ticket);
                return Ok(ticket);
            }
            let now = Instant::now();
            if now >= deadline {
                if let Some(pos) = st.queue.iter().position(|t| *t == ticket) {
                    st.queue.remove(pos);
                }
                self.ready.notify_all();
                return Err(PoolError::busy());
            }
            let wait = deadline.saturating_duration_since(now);
            let (guard, _) = self
                .ready
                .wait_timeout(st, wait)
                .unwrap_or_else(|e| e.into_inner());
            st = guard;
        }
    }

    fn release(&self, ticket: u64) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if st.holder == Some(ticket) {
            st.holder = None;
            self.ready.notify_all();
        }
    }

    #[cfg(test)]
    fn queued_len(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .queue
            .len()
    }
}

static SHARE_LOCKS: LazyLock<Mutex<HashMap<String, Arc<FifoLock>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn share_fifo_lock(share_id: &str) -> Arc<FifoLock> {
    let mut map = SHARE_LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    map.entry(share_id.to_string())
        .or_insert_with(|| Arc::new(FifoLock::new()))
        .clone()
}

#[cfg(test)]
pub(super) fn folder_lock_waiters(share_id: &str) -> usize {
    share_fifo_lock(share_id).queued_len()
}

/// 持有單一共享目錄鎖的守衛：釋放時自動解除 `flock` 與程序內 FIFO 鎖。
pub struct FolderLockGuard {
    lock: Arc<FifoLock>,
    ticket: u64,
    #[allow(dead_code)]
    file: Option<File>,
}

impl Drop for FolderLockGuard {
    fn drop(&mut self) {
        // 先顯式解鎖 flock 再關檔案描述符，避免其他執行緒在 fork→execve 之間短暫繼承
        // 同一 open file description 的副本時把鎖留在內核中；最後才喚醒程序內下一個等待者。
        #[cfg(unix)]
        if let Some(ref file) = self.file {
            let _ = rustix::fs::flock(file, rustix::fs::FlockOperation::Unlock);
        }
        #[cfg(windows)]
        if let Some(ref file) = self.file {
            let _ = super::win_fs::unlock_exclusive(file);
        }
        self.file.take();
        self.lock.release(self.ticket);
    }
}

/// 依先來後到取得目錄鎖（程序內 FIFO＋跨程序 `state/folder.lock` flock），超時回 `busy`。
pub fn acquire_folder_lock(
    share_id: &str,
    paths: &SharePaths,
    timeout: Duration,
) -> Result<FolderLockGuard, PoolError> {
    folder_lock(share_id, paths, timeout, true)
}

/// 既有共享可能在排隊期間被刪除；此時不能重新建立其目錄或鎖檔。
pub(super) fn acquire_existing_folder_lock(
    share_id: &str,
    paths: &SharePaths,
    timeout: Duration,
) -> Result<FolderLockGuard, PoolError> {
    folder_lock(share_id, paths, timeout, false)
}

fn folder_lock(
    share_id: &str,
    paths: &SharePaths,
    timeout: Duration,
    create: bool,
) -> Result<FolderLockGuard, PoolError> {
    let deadline = Instant::now() + timeout;
    let lock = share_fifo_lock(share_id);
    let ticket = lock.acquire(deadline)?;

    let file_res = acquire_file_flock(&paths.folder_lock, deadline, create);
    match file_res {
        Ok(file) => Ok(FolderLockGuard {
            lock,
            ticket,
            file: Some(file),
        }),
        Err(err) => {
            lock.release(ticket);
            Err(err)
        }
    }
}

#[cfg(unix)]
fn acquire_file_flock(
    lock_path: &Path,
    deadline: Instant,
    create: bool,
) -> Result<File, PoolError> {
    use rustix::fs::{flock, FlockOperation};
    use std::os::unix::fs::OpenOptionsExt;

    if let Some(parent) = lock_path.parent().filter(|_| create) {
        ensure_dir_0700(parent)?;
    }
    let file = OpenOptions::new()
        .create(create)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(lock_path)
        .map_err(|e| {
            if !create && e.kind() == std::io::ErrorKind::NotFound {
                PoolError::not_shared()
            } else {
                PoolError::internal(format!("打开目录锁文件失败：{e}"))
            }
        })?;
    let _ = crate::system::access::set_mode(lock_path, 0o600);

    loop {
        match flock(&file, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => return Ok(file),
            Err(err) if err == rustix::io::Errno::WOULDBLOCK || err == rustix::io::Errno::AGAIN => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(PoolError::busy());
                }
                std::thread::sleep(
                    deadline
                        .saturating_duration_since(now)
                        .min(Duration::from_millis(20)),
                );
            }
            Err(err) if err == rustix::io::Errno::INTR => continue,
            Err(err) => return Err(PoolError::internal(format!("获取目录锁失败：{err}"))),
        }
    }
}

#[cfg(windows)]
fn acquire_file_flock(
    lock_path: &Path,
    deadline: Instant,
    create: bool,
) -> Result<File, PoolError> {
    if let Some(parent) = lock_path.parent().filter(|_| create) {
        ensure_dir_0700(parent)?;
    }
    let file = match std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(lock_path)
    {
        Ok(file) => file,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound && create => {
            match crate::system::access::private_file(lock_path) {
                Ok(_) => {}
                Err(create_err) if create_err.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(create_err) => {
                    return Err(PoolError::internal(format!(
                        "创建目录锁文件失败：{create_err}"
                    )));
                }
            }
            std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(lock_path)
                .map_err(|e| PoolError::internal(format!("打开目录锁文件失败：{e}")))?
        }
        Err(err) if !create && err.kind() == std::io::ErrorKind::NotFound => {
            return Err(PoolError::not_shared());
        }
        Err(err) => return Err(PoolError::internal(format!("打开目录锁文件失败：{err}"))),
    };
    let _ = crate::system::access::set_mode(lock_path, 0o600);

    loop {
        match super::win_fs::try_lock_exclusive(&file) {
            Ok(true) => return Ok(file),
            Ok(false) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(PoolError::busy());
                }
                std::thread::sleep(
                    deadline
                        .saturating_duration_since(now)
                        .min(Duration::from_millis(20)),
                );
            }
            Err(err) => return Err(PoolError::internal(format!("获取目录锁失败：{err}"))),
        }
    }
}

#[cfg(not(any(unix, windows)))]
fn acquire_file_flock(
    _lock_path: &Path,
    _deadline: Instant,
    _create: bool,
) -> Result<File, PoolError> {
    Err(PoolError::unsupported_platform())
}

// ============================================================================
// 影子倉庫背景整理（repack）
// ============================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RepackNeed {
    None,
    Loose,
    All,
}

/// 檢查影子倉庫的鬆散物件與 pack 檔數量，決定是否需要背景 repack。
pub fn check_repack_need(shadow_dir: &Path) -> RepackNeed {
    let objects_dir = shadow_dir.join("objects");
    let pack_dir = objects_dir.join("pack");
    let mut pack_count = 0usize;
    if let Ok(entries) = fs::read_dir(&pack_dir) {
        for entry in entries.flatten() {
            if entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.ends_with(".pack"))
            {
                pack_count += 1;
                if pack_count > PACK_FILE_THRESHOLD {
                    return RepackNeed::All;
                }
            }
        }
    }

    let mut loose_count = 0usize;
    if let Ok(fanouts) = fs::read_dir(&objects_dir) {
        for fanout in fanouts.flatten() {
            let name = fanout.file_name();
            let Some(s) = name.to_str() else { continue };
            if s.len() != 2 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
                continue;
            }
            if let Ok(objs) = fs::read_dir(fanout.path()) {
                for _ in objs.flatten() {
                    loose_count += 1;
                    if loose_count > LOOSE_OBJECT_THRESHOLD {
                        return RepackNeed::Loose;
                    }
                }
            }
        }
    }
    RepackNeed::None
}

static REPACK_SERIAL: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
static REPACK_PENDING: LazyLock<Mutex<HashSet<String>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));

/// 若鬆散物件 > 1000 或 pack > 20，排程低優先權背景 repack（每台 A 同時只整理一個共享）。
pub fn maybe_schedule_repack(share_id: String, paths: SharePaths) {
    if check_repack_need(&paths.shadow_git) == RepackNeed::None {
        return;
    }
    {
        let mut pending = REPACK_PENDING.lock().unwrap_or_else(|e| e.into_inner());
        if !pending.insert(share_id.clone()) {
            return;
        }
    }
    let _ = std::thread::Builder::new()
        .name(format!(
            "pool-repack-{}",
            &share_id[..share_id.len().min(8)]
        ))
        .spawn(move || {
            let _serial = REPACK_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
            let _ = run_repack_if_needed(&share_id, &paths);
            let mut pending = REPACK_PENDING.lock().unwrap_or_else(|e| e.into_inner());
            pending.remove(&share_id);
        });
}

fn run_repack_if_needed(share_id: &str, paths: &SharePaths) -> Result<(), PoolError> {
    let _guard = acquire_folder_lock(share_id, paths, DEFAULT_LOCK_TIMEOUT)?;
    if !paths.shadow_git.is_dir() {
        return Ok(());
    }
    let need = check_repack_need(&paths.shadow_git);
    let args: &[&str] = match need {
        RepackNeed::None => return Ok(()),
        RepackNeed::Loose => &["repack", "-d", "-q"],
        RepackNeed::All => &["repack", "-ad", "-q"],
    };
    let mut cmd = isolated_git_object_write_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(args);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: pre_exec 僅呼叫 async-signal-safe 的 nice(10) 降低背景整理優先權。
        unsafe {
            cmd.pre_exec(|| {
                let _ = libc::nice(10);
                Ok(())
            });
        }
    }
    if let Err(err) = run_git_checked(cmd, "git repack") {
        crate::log_warn!("影子仓库背景整理失败（share={share_id}）：{err}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn parse_git_version_accepts_2_26_and_rejects_older() {
        assert_eq!(parse_git_version("git version 2.47.3\n").unwrap(), (2, 47));
        assert_eq!(
            parse_git_version("git version 2.39.5 (Apple Git-154)\n").unwrap(),
            (2, 39)
        );
        assert_eq!(parse_git_version("git version 2.26.0").unwrap(), (2, 26));
        let err = parse_git_version("git version 2.25.4").unwrap_err();
        assert_eq!(err.code, "git_too_old");
        assert!(err.message.contains("2.26"), "{}", err.message);
        assert!(err.message.contains("2.25.4"), "{}", err.message);
    }

    #[test]
    fn object_fsync_args_matches_git_version_capabilities() {
        assert_eq!(
            object_fsync_args((2, 26)),
            &["-c", "core.fsyncObjectFiles=true"]
        );
        assert_eq!(
            object_fsync_args((2, 35)),
            &["-c", "core.fsyncObjectFiles=true"]
        );
        assert_eq!(
            object_fsync_args((2, 36)),
            &["-c", "core.fsync=loose-object,pack,pack-metadata"]
        );
        assert_eq!(
            object_fsync_args((2, 37)),
            &[
                "-c",
                "core.fsync=loose-object,pack,pack-metadata",
                "-c",
                "core.fsyncMethod=batch",
            ]
        );
        assert_eq!(
            object_fsync_args((2, 47)),
            &[
                "-c",
                "core.fsync=loose-object,pack,pack-metadata",
                "-c",
                "core.fsyncMethod=batch",
            ]
        );
    }

    #[cfg(unix)]
    #[test]
    fn fifo_folder_lock_serves_waiters_in_order_and_times_out_when_busy() {
        let dir = tempfile::tempdir().unwrap();
        let share_id = format!("fifo-{}", uuid::Uuid::new_v4());
        let paths = SharePaths::for_share(dir.path(), &share_id);
        paths.ensure_dirs(dir.path()).unwrap();

        let order = Arc::new(Mutex::new(Vec::<usize>::new()));
        let queued = Arc::new(AtomicUsize::new(0));

        let g0 = acquire_folder_lock(&share_id, &paths, Duration::from_secs(5)).unwrap();

        // 逾時回傳 busy。
        let busy = acquire_folder_lock(&share_id, &paths, Duration::from_millis(40))
            .err()
            .expect("持锁期间短超时必须返回 busy");
        assert_eq!(busy.code, "busy");

        // 依序排入 1、2、3 並確認取得順序嚴格為 [1, 2, 3]。
        let mut handles = Vec::new();
        for idx in 1..=3 {
            let sid = share_id.clone();
            let p = paths.clone();
            let ord = Arc::clone(&order);
            let q = Arc::clone(&queued);
            let handle = std::thread::spawn(move || {
                q.fetch_add(1, Ordering::SeqCst);
                let _g = acquire_folder_lock(&sid, &p, Duration::from_secs(5)).unwrap();
                ord.lock().unwrap().push(idx);
            });
            // 等上一個執行緒排進 FIFO 佇列再啟動下一個，確保排隊順序明確。
            let wait_until = Instant::now() + Duration::from_secs(2);
            while queued.load(Ordering::SeqCst) < idx && Instant::now() < wait_until {
                std::thread::sleep(Duration::from_millis(5));
            }
            std::thread::sleep(Duration::from_millis(25));
            handles.push(handle);
        }
        drop(g0);
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(*order.lock().unwrap(), vec![1, 2, 3]);
    }

    #[cfg(unix)]
    #[test]
    fn folder_lock_drop_unlocks_even_when_fd_is_duplicated() {
        let dir = tempfile::tempdir().unwrap();
        let share_id = format!("dup-{}", uuid::Uuid::new_v4());
        let paths = SharePaths::for_share(dir.path(), &share_id);
        paths.ensure_dirs(dir.path()).unwrap();

        let guard = acquire_folder_lock(&share_id, &paths, Duration::from_secs(5)).unwrap();
        // 模擬其他執行緒在 fork→execve 之間短暫持有同一 open file description 的副本。
        let duplicated = guard.file.as_ref().unwrap().try_clone().unwrap();
        drop(guard);

        let reacquired = acquire_existing_folder_lock(&share_id, &paths, Duration::ZERO);
        assert!(
            reacquired.is_ok(),
            "釋放守衛時必須顯式解鎖 flock，不可被未關閉的副本擋住：{:?}",
            reacquired.err()
        );
        drop(reacquired);
        drop(duplicated);
    }

    #[cfg(unix)]
    #[test]
    fn init_shadow_repo_sets_required_config_and_only_pre_receive_hook() {
        let dir = tempfile::tempdir().unwrap();
        let data_dir = dir.path().join("data");
        let share_id = uuid::Uuid::new_v4().to_string();
        let paths = SharePaths::for_share(&data_dir, &share_id);
        paths.ensure_dirs(&data_dir).unwrap();

        let prog = Path::new("/opt/tap code/bin/tap's-server");
        init_shadow_repo(
            "main",
            &paths.shadow_git,
            &paths.git_home,
            &data_dir,
            &share_id,
            prog,
        )
        .unwrap();

        for (key, expected) in [
            ("receive.denyNonFastForwards", "true"),
            ("receive.denyDeletes", "true"),
            ("receive.fsckObjects", "true"),
            ("core.logAllRefUpdates", "always"),
            ("gc.auto", "0"),
            ("receive.autogc", "false"),
        ] {
            let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
            cmd.args(["config", "--get", key]);
            let val = String::from_utf8(run_git_checked(cmd, "git config --get").unwrap()).unwrap();
            assert_eq!(val.trim(), expected, "config {key}");
        }

        let hooks: Vec<String> = fs::read_dir(paths.shadow_git.join("hooks"))
            .unwrap()
            .filter_map(|e| e.ok()?.file_name().into_string().ok())
            .collect();
        assert_eq!(hooks, vec!["pre-receive".to_string()]);
        let hook_body = fs::read_to_string(paths.shadow_git.join("hooks/pre-receive")).unwrap();
        assert!(hook_body.contains("pool pre-receive"), "{hook_body}");
        assert!(hook_body.contains("tap'\\''s-server"), "{hook_body}");
        assert!(read_head(&paths, "main").unwrap().is_none());
    }
}
