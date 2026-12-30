//! worktree 的依賴共享（`link`）、環境檔複製（`copy`）與受信任保護的初始化命令（`setup`）。
//!
//! 設定存於專案目錄的 `tap-code.json`（`worktree` 欄位，可納入版本控制）：
//! - `link`、`copy` 嚴格限制於主倉庫與目標 worktree 範圍內，不覆寫已簽出的版本控制檔案，不跟隨跳出倉庫的連結。
//! - `setup` 必須先由使用者在本機資料庫明確授權對應的 `commandsHash` 後才執行；未授權時僅標記 `setupState = "untrusted"`。

use super::Worktree;
use crate::storage::Store;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    io::{Read, Write},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

const MAX_PATHS: usize = 32;
const MAX_PATH_CHARS: usize = 240;
const MAX_SETUP_COMMANDS: usize = 10;
const MAX_COMMAND_CHARS: usize = 2000;
const MAX_COPY_BYTES: u64 = 16 * 1024 * 1024;
const SETUP_TIMEOUT: Duration = Duration::from_secs(120);
const SETUP_ERROR_CHARS: usize = 500;
const SETUP_CAPTURE_BYTES: usize = 64 * 1024;

const LINK_CANDIDATE_DIRS: &[&str] = &[
    "node_modules",
    ".venv",
    "venv",
    "vendor",
    "target",
    ".next",
    "dist",
    "build",
    ".gradle",
    "Pods",
];

const EXCLUDED_ENV_EXAMPLES: &[&str] =
    &[".env.example", ".env.sample", ".env.template", ".env.dist"];

/// `tap-code.json` 內的 `worktree` 設定。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetupConfig {
    #[serde(default)]
    pub link: Vec<String>,
    #[serde(default)]
    pub copy: Vec<String>,
    #[serde(default)]
    pub setup: Vec<String>,
}

impl SetupConfig {
    pub fn is_empty(&self) -> bool {
        self.link.is_empty() && self.copy.is_empty() && self.setup.is_empty()
    }
}

/// 專案目錄中偵測到的可勾選候選項目。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetupCandidates {
    pub link: Vec<String>,
    pub copy: Vec<String>,
}

fn has_windows_drive_prefix(path: &str) -> bool {
    let bytes = path.as_bytes();
    (bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':') || path.contains(':')
}

fn parse_rel_paths(field: Option<&Value>, label: &str) -> Result<Vec<String>, String> {
    let Some(value) = field else {
        return Ok(Vec::new());
    };
    if value.is_null() {
        return Ok(Vec::new());
    }
    let Some(items) = value.as_array() else {
        return Err(format!("{label} 须为字符串数组"));
    };
    if items.len() > MAX_PATHS {
        return Err(format!("{label} 最多填写 {MAX_PATHS} 个路径"));
    }
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let Some(raw) = item.as_str() else {
            return Err(format!("{label} 中的每一项须为字符串"));
        };
        if raw.chars().any(char::is_control) {
            return Err(format!("{label} 路径不能包含控制字符"));
        }
        let normalized = raw.trim().replace('\\', "/");
        if normalized.starts_with('/') || has_windows_drive_prefix(&normalized) {
            return Err(format!("{label} 不能使用绝对路径或盘符路径"));
        }
        let stripped = normalized.trim_end_matches('/');
        let count = stripped.chars().count();
        if count == 0 {
            return Err(format!("{label} 路径不能为空"));
        }
        if count > MAX_PATH_CHARS {
            return Err(format!("{label} 路径长度不能超过 {MAX_PATH_CHARS} 个字符"));
        }
        for seg in stripped.split('/') {
            if seg.is_empty() || seg == "." || seg == ".." {
                return Err(format!("{label} 不能包含空路径段、. 或 .."));
            }
            if seg.eq_ignore_ascii_case(".git") || seg.eq_ignore_ascii_case(".tap-code") {
                return Err(format!("{label} 不能指向 .git 或 .tap-code"));
            }
        }
        if seen.insert(stripped.to_string()) {
            out.push(stripped.to_string());
        }
    }
    Ok(out)
}

fn parse_setup_commands(field: Option<&Value>) -> Result<Vec<String>, String> {
    let Some(value) = field else {
        return Ok(Vec::new());
    };
    if value.is_null() {
        return Ok(Vec::new());
    }
    let Some(items) = value.as_array() else {
        return Err("worktree.setup 须为字符串数组".into());
    };
    if items.len() > MAX_SETUP_COMMANDS {
        return Err(format!(
            "worktree.setup 最多填写 {MAX_SETUP_COMMANDS} 条命令"
        ));
    }
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let Some(raw) = item.as_str() else {
            return Err("worktree.setup 中的每一项须为字符串".into());
        };
        if raw.contains(['\n', '\r', '\0']) {
            return Err("worktree.setup 命令不能包含换行".into());
        }
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("worktree.setup 命令不能为空".into());
        }
        if trimmed.chars().count() > MAX_COMMAND_CHARS {
            return Err(format!(
                "worktree.setup 单条命令不能超过 {MAX_COMMAND_CHARS} 个字符"
            ));
        }
        out.push(trimmed.to_string());
    }
    Ok(out)
}

/// 解析並驗證 `tap-code.json` 頂層 JSON 物件中的 `"worktree"` 設定。
pub fn parse_config(value: &Value) -> Result<SetupConfig, String> {
    let Some(wt) = value.get("worktree") else {
        return Ok(SetupConfig::default());
    };
    if wt.is_null() {
        return Ok(SetupConfig::default());
    }
    let Some(obj) = wt.as_object() else {
        return Err("worktree 配置须为对象".into());
    };
    for key in obj.keys() {
        if !matches!(key.as_str(), "link" | "copy" | "setup") {
            return Err(format!("worktree 包含未识别的字段：{key}"));
        }
    }
    let link = parse_rel_paths(obj.get("link"), "worktree.link")?;
    let copy = parse_rel_paths(obj.get("copy"), "worktree.copy")?;
    for c in &copy {
        for l in &link {
            if c == l || c.starts_with(&format!("{l}/")) || l.starts_with(&format!("{c}/")) {
                return Err(format!(
                    "worktree.copy 中的「{c}」与 worktree.link 中的「{l}」不能重叠"
                ));
            }
        }
    }
    let setup = parse_setup_commands(obj.get("setup"))?;
    Ok(SetupConfig { link, copy, setup })
}

/// 從指定目錄的 `tap-code.json` 讀取 `SetupConfig`；檔案不存在或為空白時回傳空設定。
pub fn read_project_config(project_dir: &Path) -> Result<SetupConfig, String> {
    let cfg_path = project_dir.join("tap-code.json");
    match fs::symlink_metadata(&cfg_path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(SetupConfig::default()),
        Err(err) => return Err(format!("读取 tap-code.json 失败：{err}")),
        Ok(meta) if !meta.file_type().is_file() && !meta.file_type().is_symlink() => {
            return Err("tap-code.json 不是一般文件".into());
        }
        Ok(_) => {}
    }
    let raw =
        fs::read_to_string(&cfg_path).map_err(|err| format!("读取 tap-code.json 失败：{err}"))?;
    if raw.trim().is_empty() {
        return Ok(SetupConfig::default());
    }
    let val: Value =
        serde_json::from_str(&raw).map_err(|_| "tap-code.json 格式有误".to_string())?;
    if !val.is_object() {
        return Err("tap-code.json 最外层须为对象".into());
    }
    parse_config(&val)
}

/// 專案目錄的正規化字串鍵值，供信任資料表與 `commandsHash` 共用。
pub fn canonical_project_key(project_dir: &Path) -> String {
    fs::canonicalize(project_dir)
        .unwrap_or_else(|_| project_dir.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

/// 計算 `setup` 命令清單綁定專案路徑的 64 字元 SHA-256 雜湊。
pub fn commands_hash(project_dir: &Path, setup_commands: &[String]) -> String {
    let key = canonical_project_key(project_dir);
    let serialized = serde_json::to_string(setup_commands).unwrap_or_else(|_| "[]".into());
    let mut hasher = Sha256::new();
    hasher.update(key.as_bytes());
    hasher.update([0u8]);
    hasher.update(serialized.as_bytes());
    format!("{:x}", hasher.finalize())
}

fn is_reparse_or_symlink(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return true;
        }
    }
    false
}

/// 偵測專案目錄中可共享的依賴目錄與未納入版本控制的 `.env*` 檔案。
pub fn detect_candidates(project_dir: &Path) -> SetupCandidates {
    let in_git = super::run(project_dir, &["rev-parse", "--is-inside-work-tree"])
        .is_ok_and(|out| out.ok && out.stdout.trim() == "true");

    let mut link = Vec::new();
    for &name in LINK_CANDIDATE_DIRS {
        let path = project_dir.join(name);
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if is_reparse_or_symlink(&meta) || !meta.is_dir() {
            continue;
        }
        if in_git {
            let tracked = super::run(project_dir, &["ls-files", "--", name])
                .is_ok_and(|out| out.ok && !out.stdout.trim().is_empty());
            if tracked {
                continue;
            }
        }
        link.push(name.to_string());
    }

    let mut copy = Vec::new();
    if let Ok(entries) = fs::read_dir(project_dir) {
        for entry in entries.flatten() {
            let file_name = entry.file_name();
            let Some(name) = file_name.to_str() else {
                continue;
            };
            if !(name == ".env" || name.starts_with(".env.")) {
                continue;
            }
            if EXCLUDED_ENV_EXAMPLES
                .iter()
                .any(|ex| name.eq_ignore_ascii_case(ex))
            {
                continue;
            }
            let Ok(meta) = fs::symlink_metadata(entry.path()) else {
                continue;
            };
            if is_reparse_or_symlink(&meta) || !meta.is_file() {
                continue;
            }
            if in_git {
                let tracked = super::run(project_dir, &["ls-files", "--error-unmatch", "--", name])
                    .is_ok_and(|out| out.ok);
                if tracked {
                    continue;
                }
            }
            copy.push(name.to_string());
        }
    }
    copy.sort();

    SetupCandidates { link, copy }
}

fn stays_inside_repo(canon_src: &Path, canon_repo_root: &Path) -> bool {
    if !canon_src.starts_with(canon_repo_root) || canon_src == canon_repo_root {
        return false;
    }
    let Ok(rel) = canon_src.strip_prefix(canon_repo_root) else {
        return false;
    };
    !rel.components().any(|comp| match comp {
        Component::Normal(seg) => {
            seg.to_string_lossy().eq_ignore_ascii_case(".git")
                || seg.to_string_lossy().eq_ignore_ascii_case(".tap-code")
        }
        _ => true,
    })
}

/// 逐段建立 `dst` 的父目錄，確保 `wt_root` 之下每一層既有目錄都不是符號連結／重解析點，且未跳出 `canon_wt_root`。
fn ensure_safe_dest_parent(wt_root: &Path, canon_wt_root: &Path, dst: &Path) -> Result<(), String> {
    let parent = dst
        .parent()
        .ok_or_else(|| "目标路径缺少父目录".to_string())?;
    let rel = parent
        .strip_prefix(wt_root)
        .map_err(|_| "目标路径不在 worktree 内".to_string())?;
    let mut cur = wt_root.to_path_buf();
    for comp in rel.components() {
        let Component::Normal(seg) = comp else {
            return Err("目标路径包含非法路径段".into());
        };
        let seg_str = seg.to_string_lossy();
        if seg_str.eq_ignore_ascii_case(".git") || seg_str.eq_ignore_ascii_case(".tap-code") {
            return Err("目标路径不能指向 .git 或 .tap-code".into());
        }
        cur.push(seg);
        match fs::symlink_metadata(&cur) {
            Ok(meta) => {
                if is_reparse_or_symlink(&meta) || !meta.is_dir() {
                    return Err("目标父路径包含链接或非目录项".into());
                }
                let canon_cur =
                    fs::canonicalize(&cur).map_err(|err| format!("正规化目标目录失败：{err}"))?;
                if !canon_cur.starts_with(canon_wt_root) {
                    return Err("目标目录跳出 worktree 范围".into());
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                fs::create_dir(&cur).map_err(|e| format!("建立目录失败：{e}"))?;
            }
            Err(err) => return Err(format!("检查目标目录失败：{err}")),
        }
    }
    Ok(())
}

#[cfg(unix)]
fn create_worktree_link(canon_src: &Path, dst: &Path) -> std::io::Result<()> {
    std::os::unix::fs::symlink(canon_src, dst)
}

#[cfg(windows)]
fn create_worktree_link(canon_src: &Path, dst: &Path) -> std::io::Result<()> {
    if canon_src.is_dir() {
        create_ntfs_junction(canon_src, dst)
    } else {
        std::os::windows::fs::symlink_file(canon_src, dst)
            .or_else(|_| fs::hard_link(canon_src, dst))
    }
}

/// Windows 目錄聯結（NTFS Junction，`IO_REPARSE_TAG_MOUNT_POINT`），不需要管理員或開發者模式權限。
#[cfg(windows)]
fn create_ntfs_junction(canon_src: &Path, dst: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::Foundation::{CloseHandle, GENERIC_WRITE, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, OPEN_EXISTING,
    };
    use windows_sys::Win32::System::IO::DeviceIoControl;

    const FSCTL_SET_REPARSE_POINT: u32 = 0x0009_00A4;
    const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xA000_0003;

    let raw_target = canon_src.to_string_lossy();
    let clean_print = raw_target
        .strip_prefix(r"\\?\")
        .unwrap_or(&raw_target)
        .to_string();
    let subst_name = if let Some(rest) = raw_target.strip_prefix(r"\\?\") {
        format!(r"\??\{rest}")
    } else {
        format!(r"\??\{raw_target}")
    };

    let subst_w: Vec<u16> = std::ffi::OsStr::new(&subst_name).encode_wide().collect();
    let print_w: Vec<u16> = std::ffi::OsStr::new(&clean_print).encode_wide().collect();
    let path_u16_len = subst_w.len() + 1 + print_w.len() + 1;
    let path_bytes = path_u16_len * 2;
    let reparse_data_len = 8 + path_bytes;
    if reparse_data_len > u16::MAX as usize {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "目标路径过长",
        ));
    }

    fs::create_dir(dst)?;
    let dst_w: Vec<u16> = dst
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();

    // SAFETY: `dst_w` 為以 NUL 結尾的有效寬字串，旗標開啟剛建立的目錄本身。
    let handle = unsafe {
        CreateFileW(
            dst_w.as_ptr(),
            GENERIC_WRITE,
            0,
            null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        let err = std::io::Error::last_os_error();
        let _ = fs::remove_dir(dst);
        return Err(err);
    }

    let mut buf = Vec::<u8>::with_capacity(8 + reparse_data_len);
    buf.extend_from_slice(&IO_REPARSE_TAG_MOUNT_POINT.to_le_bytes());
    buf.extend_from_slice(&(reparse_data_len as u16).to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes());
    let subst_byte_len = (subst_w.len() * 2) as u16;
    let print_byte_offset = ((subst_w.len() + 1) * 2) as u16;
    let print_byte_len = (print_w.len() * 2) as u16;
    buf.extend_from_slice(&0u16.to_le_bytes());
    buf.extend_from_slice(&subst_byte_len.to_le_bytes());
    buf.extend_from_slice(&print_byte_offset.to_le_bytes());
    buf.extend_from_slice(&print_byte_len.to_le_bytes());
    for ch in &subst_w {
        buf.extend_from_slice(&ch.to_le_bytes());
    }
    buf.extend_from_slice(&0u16.to_le_bytes());
    for ch in &print_w {
        buf.extend_from_slice(&ch.to_le_bytes());
    }
    buf.extend_from_slice(&0u16.to_le_bytes());

    let mut returned: u32 = 0;
    // SAFETY: `buf` 依 `REPARSE_DATA_BUFFER` MountPoint 結構精確對齊組裝，長度與 `buf.len()` 一致。
    let ok = unsafe {
        DeviceIoControl(
            handle,
            FSCTL_SET_REPARSE_POINT,
            buf.as_ptr() as *const _,
            buf.len() as u32,
            null_mut(),
            0,
            &mut returned,
            null_mut(),
        )
    };
    // SAFETY: `handle` 為有效開啟控制代碼，此處唯一關閉。
    unsafe {
        CloseHandle(handle);
    }
    if ok == 0 {
        let err = std::io::Error::last_os_error();
        let _ = fs::remove_dir(dst);
        return Err(err);
    }
    Ok(())
}

/// Windows 刪除 worktree 前先解除目錄聯結，避免外部 git 遞迴進入主專案目錄或刪除失敗。
#[cfg(windows)]
pub(crate) fn unlink_windows_junctions(worktree: &Worktree) {
    let wt_root = Path::new(&worktree.path);
    let dest_dir = worktree.dir();
    for rel in &worktree.linked {
        for base in [&dest_dir, wt_root] {
            let candidate = base.join(rel);
            if let Ok(meta) = fs::symlink_metadata(&candidate) {
                if is_reparse_or_symlink(&meta) {
                    if meta.is_dir() {
                        let _ = fs::remove_dir(&candidate);
                    } else {
                        let _ = fs::remove_file(&candidate);
                    }
                }
            }
        }
    }
}

fn copy_file_atomically(src: &Path, src_meta: &fs::Metadata, dst: &Path) -> std::io::Result<()> {
    let dir = dst
        .parent()
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "目标缺少父目录"))?;
    let name = dst.file_name().unwrap_or_default().to_string_lossy();
    let is_env = name.starts_with(".env");
    let temporary = dir.join(format!(".{name}.tap-wt-{}.tmp", std::process::id()));
    let _ = fs::remove_file(&temporary);
    let bytes = fs::read(src)?;
    let outcome = (|| -> std::io::Result<()> {
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        if is_env {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut handle = options.open(&temporary)?;
        handle.write_all(&bytes)?;
        handle.sync_all()?;
        drop(handle);
        #[cfg(unix)]
        if is_env {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&temporary, fs::Permissions::from_mode(0o600))?;
        } else {
            fs::set_permissions(&temporary, src_meta.permissions())?;
        }
        #[cfg(not(unix))]
        {
            let _ = is_env;
            let _ = fs::set_permissions(&temporary, src_meta.permissions());
        }
        if fs::symlink_metadata(dst).is_ok() {
            let _ = fs::remove_file(&temporary);
            return Ok(());
        }
        fs::rename(&temporary, dst)
    })();
    if outcome.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    outcome
}

fn read_capped(mut pipe: impl Read, cap: usize) -> Vec<u8> {
    let mut out = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        match pipe.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                if out.len() < cap {
                    let take = n.min(cap - out.len());
                    out.extend_from_slice(&chunk[..take]);
                }
            }
        }
    }
    out
}

fn clip_error(raw: &str) -> String {
    let cleaned = raw.replace('\0', "");
    let joined = cleaned
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let mut clipped: String = joined.chars().take(SETUP_ERROR_CHARS).collect();
    if clipped.chars().count() == SETUP_ERROR_CHARS && joined.chars().count() > SETUP_ERROR_CHARS {
        clipped.pop();
        clipped.push('…');
    }
    clipped
}

fn kill_setup_child(child: &mut std::process::Child) {
    #[cfg(unix)]
    {
        let pid = child.id() as i32;
        if pid > 0 {
            // SAFETY: 子程序已設 `process_group(0)`，對負的 PGID 發送 SIGKILL 只終止該子程序群組。
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let pid = child.id();
        let _ = Command::new("taskkill")
            .args(["/F", "/T", "/PID", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// 組裝 Windows `cmd.exe` 初始化命令的開關與 `raw_arg` 字串。
/// `cmd.exe /d /s /c` 會固定剝除最外層的一對雙引號並原樣保留命令內部的雙引號，
/// 不得經一般 `Command::arg` 將 `"` 跳脫為 `\"`。
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
pub(crate) fn windows_setup_cmd_args(cmd: &str) -> ([&'static str; 3], String) {
    (["/d", "/s", "/c"], format!("\"{cmd}\""))
}

fn run_setup_commands(dest_dir: &Path, commands: &[String]) -> Result<(), String> {
    let deadline = Instant::now() + SETUP_TIMEOUT;
    for cmd in commands {
        if Instant::now() >= deadline {
            return Err("初始化命令执行超过 120 秒，已终止".into());
        }
        #[cfg(unix)]
        let mut command = {
            use std::os::unix::process::CommandExt;
            let mut c = Command::new("sh");
            c.args(["-c", cmd]);
            c.process_group(0);
            c
        };
        #[cfg(windows)]
        let mut command = {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            let (flags, raw) = windows_setup_cmd_args(cmd);
            let mut c = Command::new("cmd.exe");
            c.args(flags).raw_arg(raw);
            c.creation_flags(CREATE_NO_WINDOW);
            c
        };

        command
            .current_dir(dest_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .env("CI", "1");
        for (key, _) in std::env::vars_os() {
            if key.to_string_lossy().starts_with("TAP_CODE_") {
                command.env_remove(&key);
            }
        }

        let mut child = command
            .spawn()
            .map_err(|err| format!("启动命令「{cmd}」失败：{err}"))?;
        let (tx, rx) = mpsc::channel::<(bool, Vec<u8>)>();
        if let Some(stdout) = child.stdout.take() {
            let tx = tx.clone();
            std::thread::spawn(move || {
                let _ = tx.send((false, read_capped(stdout, SETUP_CAPTURE_BYTES)));
            });
        }
        if let Some(stderr) = child.stderr.take() {
            let tx = tx.clone();
            std::thread::spawn(move || {
                let _ = tx.send((true, read_capped(stderr, SETUP_CAPTURE_BYTES)));
            });
        }
        drop(tx);

        let mut pause = Duration::from_millis(2);
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) => {
                    if Instant::now() >= deadline {
                        kill_setup_child(&mut child);
                        return Err(format!("命令「{cmd}」执行超过 120 秒，已终止"));
                    }
                    std::thread::sleep(pause);
                    pause = (pause * 2).min(Duration::from_millis(25));
                }
                Err(err) => {
                    kill_setup_child(&mut child);
                    return Err(format!("等待命令「{cmd}」失败：{err}"));
                }
            }
        };

        let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
        for _ in 0..2 {
            let wait = deadline
                .saturating_duration_since(Instant::now())
                .min(Duration::from_millis(300))
                .max(Duration::from_millis(50));
            match rx.recv_timeout(wait) {
                Ok((true, buf)) => stderr = buf,
                Ok((false, buf)) => stdout = buf,
                Err(_) => break,
            }
        }

        if !status.success() {
            let err_text = String::from_utf8_lossy(&stderr);
            let out_text = String::from_utf8_lossy(&stdout);
            let detail = if !err_text.trim().is_empty() {
                clip_error(&err_text)
            } else if !out_text.trim().is_empty() {
                clip_error(&out_text)
            } else {
                format!(
                    "命令「{cmd}」退出码 {}",
                    status
                        .code()
                        .map_or_else(|| "异常终止".into(), |c| c.to_string())
                )
            };
            return Err(detail);
        }
    }
    Ok(())
}

/// 在已建立的 `worktree` 內依專案主目錄的 `tap-code.json` 套用 `link`、`copy` 與受信任保護的 `setup`；
/// 只讀取專案主目錄的配置（與讀取、修改及信任授權接口一致），任何步驟失敗只記警告與狀態，不中斷 worktree 建立。
pub fn apply_worktree_setup(main_repo_root: &Path, worktree: &mut Worktree, store: Option<&Store>) {
    let source_dir = if worktree.prefix.is_empty() {
        main_repo_root.to_path_buf()
    } else {
        main_repo_root.join(&worktree.prefix)
    };
    let wt_root = PathBuf::from(&worktree.path);
    let dest_dir = worktree.dir();

    let config = match read_project_config(&source_dir) {
        Ok(config) => config,
        Err(err) => {
            crate::log_warn!(
                "读取 worktree 配置失败（{}）：{err}",
                source_dir.join("tap-code.json").display()
            );
            return;
        }
    };
    if config.is_empty() {
        if worktree.setup_state.as_deref() == Some("untrusted") {
            worktree.setup_state = None;
            worktree.setup_error = None;
        }
        return;
    }

    let Ok(canon_repo_root) = fs::canonicalize(main_repo_root) else {
        crate::log_warn!("无法正规化主仓库路径：{}", main_repo_root.display());
        return;
    };
    let Ok(canon_wt_root) = fs::canonicalize(&wt_root) else {
        crate::log_warn!("无法正规化 worktree 路径：{}", wt_root.display());
        return;
    };

    // 1. link：共享依賴目錄或檔案（不覆蓋已存在項目、不允許跳出主倉庫）。
    let mut newly_linked_repo_rels: Vec<String> = Vec::new();
    for rel in &config.link {
        let mut src = source_dir.join(rel);
        let mut dst = dest_dir.join(rel);
        if fs::symlink_metadata(&src).is_err() && !worktree.prefix.is_empty() {
            let root_src = main_repo_root.join(rel);
            if fs::symlink_metadata(&root_src).is_ok() {
                src = root_src;
                dst = wt_root.join(rel);
            }
        }
        if fs::symlink_metadata(&src).is_err() {
            continue;
        }
        let Ok(canon_src) = fs::canonicalize(&src) else {
            continue;
        };
        if !stays_inside_repo(&canon_src, &canon_repo_root) {
            crate::log_warn!("略过超出主仓库范围的 worktree.link：{rel}");
            continue;
        }
        if let Err(err) = ensure_safe_dest_parent(&wt_root, &canon_wt_root, &dst) {
            crate::log_warn!("略过无法安全建立父目录的 worktree.link（{rel}）：{err}");
            continue;
        }
        if fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        match create_worktree_link(&canon_src, &dst) {
            Ok(()) => {
                if let Ok(repo_rel) = dst.strip_prefix(&wt_root) {
                    let norm = repo_rel.to_string_lossy().replace('\\', "/");
                    if !norm.is_empty() {
                        newly_linked_repo_rels.push(norm);
                    }
                }
                if !worktree.linked.contains(rel) {
                    worktree.linked.push(rel.clone());
                }
            }
            Err(err) => {
                crate::log_warn!("建立 worktree.link 失败（{rel}）：{err}");
            }
        }
    }
    if !newly_linked_repo_rels.is_empty() {
        ensure_git_exclude_for_links(main_repo_root, &newly_linked_repo_rels);
    }

    // 2. copy：複製未追蹤的環境檔或本機設定檔（限一般檔案 <= 16 MB，.env* 設為 0600）。
    for rel in &config.copy {
        let src = source_dir.join(rel);
        let dst = dest_dir.join(rel);
        if fs::symlink_metadata(&src).is_err() {
            continue;
        }
        let Ok(canon_src) = fs::canonicalize(&src) else {
            continue;
        };
        if !stays_inside_repo(&canon_src, &canon_repo_root) {
            crate::log_warn!("略过超出主仓库范围的 worktree.copy：{rel}");
            continue;
        }
        let Ok(target_meta) = fs::metadata(&canon_src) else {
            continue;
        };
        if !target_meta.file_type().is_file() || target_meta.len() > MAX_COPY_BYTES {
            continue;
        }
        if let Err(err) = ensure_safe_dest_parent(&wt_root, &canon_wt_root, &dst) {
            crate::log_warn!("略过无法安全建立父目录的 worktree.copy（{rel}）：{err}");
            continue;
        }
        if fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        match copy_file_atomically(&canon_src, &target_meta, &dst) {
            Ok(()) => {
                if !worktree.copied.contains(rel) {
                    worktree.copied.push(rel.clone());
                }
            }
            Err(err) => {
                crate::log_warn!("复制 worktree.copy 文件失败（{rel}）：{err}");
            }
        }
    }

    // 3. setup：檢查對主專案目錄計算的 commandsHash 是否已在資料庫獲得信任。
    if config.setup.is_empty() {
        worktree.setup_state = None;
        worktree.setup_error = None;
        return;
    }
    let project_key = canonical_project_key(&source_dir);
    let hash = commands_hash(&source_dir, &config.setup);
    let trusted = store
        .and_then(|s| s.is_worktree_setup_trusted(&project_key, &hash).ok())
        .unwrap_or(false);
    if !trusted {
        worktree.setup_state = Some("untrusted".into());
        worktree.setup_error = None;
        return;
    }

    match run_setup_commands(&dest_dir, &config.setup) {
        Ok(()) => {
            worktree.setup_state = Some("ok".into());
            worktree.setup_error = None;
        }
        Err(err) => {
            crate::log_warn!(
                "worktree 初始化命令执行失败（{}）：{err}",
                dest_dir.display()
            );
            worktree.setup_state = Some("failed".into());
            worktree.setup_error = Some(clip_error(&err));
        }
    }
}

/// `.gitignore` 常見以結尾斜線（如 `node_modules/`）只忽略實體目錄；Unix 符號連結本身非目錄，
/// 會被 git 視為未追蹤檔案並阻擋刪除或誤提交。將實際建立的共享連結寫入 `<git-common-dir>/info/exclude`
/// （不帶結尾斜線），使 worktree 內的連結同樣被 git 忽略且不更動倉庫的 `.gitignore`。
fn ensure_git_exclude_for_links(main_repo_root: &Path, repo_rels: &[String]) {
    let Ok(raw_common) = super::git(main_repo_root, &["rev-parse", "--git-common-dir"]) else {
        return;
    };
    let trimmed = raw_common.trim();
    if trimmed.is_empty() {
        return;
    }
    let common_dir = {
        let p = Path::new(trimmed);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            main_repo_root.join(p)
        }
    };
    let info_dir = common_dir.join("info");
    if let Err(err) = fs::create_dir_all(&info_dir) {
        crate::log_warn!("建立 git info 目录失败（{}）：{err}", info_dir.display());
        return;
    }
    let exclude_path = info_dir.join("exclude");
    append_git_exclude_entries(&exclude_path, repo_rels, |path| fs::read(path));
}

pub(crate) fn append_git_exclude_entries<F>(
    exclude_path: &Path,
    repo_rels: &[String],
    read_bytes: F,
) where
    F: FnOnce(&Path) -> std::io::Result<Vec<u8>>,
{
    const HEADER: &[u8] = b"# Tap-Code worktree shared links";
    let existing = match read_bytes(exclude_path) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(err) => {
            crate::log_warn!("读取 git exclude 失败（{}）：{err}", exclude_path.display());
            return;
        }
    };
    let existing_lines: HashSet<&[u8]> = existing
        .split(|&b| b == b'\n')
        .map(<[u8]>::trim_ascii)
        .collect();
    let mut additions = Vec::new();
    for rel in repo_rels {
        let pattern = format!("/{}", rel.trim_matches('/'));
        if pattern.len() > 1 && !existing_lines.contains(pattern.as_bytes()) {
            additions.push(pattern);
        }
    }
    if additions.is_empty() {
        return;
    }
    let has_header = existing_lines.contains(HEADER);
    let mut suffix = Vec::new();
    if !existing.is_empty() && !existing.ends_with(b"\n") {
        suffix.push(b'\n');
    }
    if !has_header {
        suffix.extend_from_slice(HEADER);
        suffix.push(b'\n');
    }
    for pat in additions {
        suffix.extend_from_slice(pat.as_bytes());
        suffix.push(b'\n');
    }
    if let Err(err) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(exclude_path)
        .and_then(|mut file| file.write_all(&suffix))
    {
        crate::log_warn!("写入 git exclude 失败（{}）：{err}", exclude_path.display());
    }
}
