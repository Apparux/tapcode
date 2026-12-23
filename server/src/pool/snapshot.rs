//! A 端只讀掃描、預覽與影子倉庫快照引擎。
//!
//! 嚴守只讀原則：對使用者目錄只做 `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` 與 `openat` 遍歷及雜湊，
//! 絕不寫入、刪除或修改使用者目錄及其原本的 `.git`。

#[cfg(any(unix, windows))]
use super::shadow::{
    isolated_git_cmd, isolated_git_object_write_cmd, read_commit_tree, read_head, run_git_checked,
    write_file_atomic,
};
use super::{
    history::{self, Target},
    shadow::SharePaths,
};
use super::{Limits, PoolError};
use serde::{Deserialize, Serialize};
#[cfg(unix)]
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::path::Path;
#[cfg(any(unix, windows))]
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs,
    io::{BufRead, BufReader, Read, Write},
    path::PathBuf,
    process::Stdio,
    time::{SystemTime, UNIX_EPOCH},
};

#[cfg(any(unix, windows))]
const MAX_FILE_RETRIES: usize = 3;
#[cfg(any(unix, windows))]
const MAX_SCAN_RETRIES: usize = 3;
const MAX_EXCLUDE_RULES: usize = 500;
const MAX_EXCLUDE_LEN: usize = 256;
#[cfg(any(unix, windows))]
const PREVIEW_MAX_ENTRIES: usize = 200;
#[cfg(any(unix, windows))]
const PREVIEW_GITIGNORE_SAMPLES: usize = 10;
#[cfg(any(unix, windows))]
const MAX_GITIGNORE_BYTES: u64 = 1024 * 1024;
#[cfg(any(unix, windows))]
const VIRTUAL_ROOT: &str = "/__tap_pool_root";
#[cfg(any(unix, windows))]
const ZERO_OID: &str = "0000000000000000000000000000000000000000";

/// 共享根目錄的作業系統身分（裝置號／卷序號＋inode／128 位元 NTFS File ID），用來偵測改名、移走或換成別的目錄。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RootIdentity {
    pub dev: u64,
    pub ino: u64,
    #[serde(default)]
    pub ino_hi: u64,
}

/// 驗證並整理排除規則列表。
pub fn validate_excludes(raw: &[String]) -> Result<Vec<String>, PoolError> {
    if raw.len() > MAX_EXCLUDE_RULES {
        return Err(PoolError::bad(
            "invalid_excludes",
            format!("排除规则过多（上限 {MAX_EXCLUDE_RULES} 条）"),
        ));
    }
    let mut out = Vec::new();
    for item in raw {
        let trimmed = item.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.chars().count() > MAX_EXCLUDE_LEN {
            return Err(PoolError::bad(
                "invalid_excludes",
                format!("单条排除规则不能超过 {MAX_EXCLUDE_LEN} 个字符"),
            ));
        }
        if trimmed.chars().any(|c| c.is_control()) {
            return Err(PoolError::bad(
                "invalid_excludes",
                "排除规则不能包含换行或控制字符",
            ));
        }
        let clean = trimmed.trim_start_matches('/').trim_end_matches('/');
        if clean.is_empty()
            || clean
                .split('/')
                .any(|seg| seg.is_empty() || seg == "." || seg == "..")
        {
            return Err(PoolError::bad(
                "invalid_excludes",
                format!("排除规则格式有误：{trimmed}"),
            ));
        }
        if !out.iter().any(|existing| existing == trimmed) {
            out.push(trimmed.to_string());
        }
    }
    Ok(out)
}

#[derive(Clone, Debug)]
struct CompiledRule {
    pattern: String,
    dir_only: bool,
    anchored: bool,
}

/// 編譯後的排除規則集（支援 `dir/`、`*.log`、`a/b`、`**`、`?` 等常見 gitignore 寫法）。
#[derive(Clone, Debug, Default)]
pub struct ExcludeRules {
    rules: Vec<CompiledRule>,
}

impl ExcludeRules {
    pub fn compile(patterns: &[String]) -> Self {
        let mut rules = Vec::new();
        for raw in patterns {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            let dir_only = trimmed.ends_with('/');
            let leading_slash = trimmed.starts_with('/');
            let body = trimmed.trim_start_matches('/').trim_end_matches('/');
            if body.is_empty() {
                continue;
            }
            let anchored = leading_slash || body.contains('/');
            rules.push(CompiledRule {
                pattern: {
                    #[cfg(unix)]
                    {
                        super::names::on_host(body).into_owned()
                    }
                    #[cfg(not(unix))]
                    {
                        body.to_string()
                    }
                },
                dir_only,
                anchored,
            });
        }
        Self { rules }
    }

    pub fn is_excluded(&self, rel_path: &str, name: &str, is_dir: bool) -> bool {
        #[cfg(unix)]
        let (path, component) = (super::names::on_host(rel_path), super::names::on_host(name));
        #[cfg(unix)]
        let (rel_path, name) = (path.as_ref(), component.as_ref());
        for rule in &self.rules {
            if rule.dir_only && !is_dir {
                continue;
            }
            if rule.anchored {
                if glob_match_path(&rule.pattern, rel_path) {
                    return true;
                }
            } else if glob_match_segment(&rule.pattern, name) {
                return true;
            }
        }
        false
    }
}

/// 路徑層級 glob 比對（支援 `**/` 匹配零層或多層目錄、`*` 匹配單層任意字元、`?` 匹配單一字元）。
fn glob_match_path(pattern: &str, path: &str) -> bool {
    let pat_segs: Vec<&str> = pattern.split('/').collect();
    let path_segs: Vec<&str> = path.split('/').collect();
    match_segments(&pat_segs, &path_segs)
}

fn match_segments(pat: &[&str], path: &[&str]) -> bool {
    match (pat.first(), path.first()) {
        (None, None) => true,
        (Some(&"**"), _) => {
            // `**` 可以匹配零層目錄，或吃掉一層後繼續匹配。
            match_segments(&pat[1..], path) || (!path.is_empty() && match_segments(pat, &path[1..]))
        }
        (Some(_), None) | (None, Some(_)) => false,
        (Some(p), Some(s)) => glob_match_segment(p, s) && match_segments(&pat[1..], &path[1..]),
    }
}

/// 單一檔名段 glob 比對（`*` 匹配任意長字元、`?` 匹配單一字元）。
fn glob_match_segment(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

#[cfg(test)]
thread_local! {
    static SKIP_OBJECT_FLUSH: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// 單一掃描到的普通檔案中繼資料。
#[cfg(any(unix, windows))]
#[derive(Clone, Debug, PartialEq, Eq)]
struct FileMeta {
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
    ctime_sec: i64,
    ctime_nsec: u32,
    ino: u64,
    ino_hi: u64,
    executable: bool,
}

#[cfg(any(unix, windows))]
impl FileMeta {
    fn git_mode(&self) -> &'static str {
        if self.executable {
            "100755"
        } else {
            "100644"
        }
    }
}

#[cfg(any(unix, windows))]
#[derive(Clone, Debug)]
struct ScannedFile {
    rel_path: String,
    meta: FileMeta,
}

/// 預覽清單條目（最多前兩層，上限 200 項）。
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct PreviewEntry {
    pub path: String,
    pub kind: String,
    pub bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub files: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<bool>,
}

/// `POST /pool/shares/preview` 的回傳內容。
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PreviewResult {
    pub files: u64,
    pub bytes: u64,
    pub excluded: u64,
    pub gitignore_excluded: u64,
    pub gitignore_excluded_samples: Vec<String>,
    pub too_large: u64,
    pub unsupported: u64,
    pub entries: Vec<PreviewEntry>,
}

/// 一次快照執行的結果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SnapshotOutcome {
    pub source: super::frame::BranchInfo,
    pub head: Option<String>,
    pub changed: bool,
    pub files: u64,
    pub bytes: u64,
}

/// 一般快照以外的意圖。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum IntentKind {
    /// 未使用 Git 的共享加入 Git：本地的 `main` 撤下，接續成來源的分支。
    Adopt,
}

/// 寫入 `state/snapshot.json` 的快照意圖。
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SnapshotIntent {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) kind: Option<IntentKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<uuid::Uuid>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(super) archives: Vec<history::Archive>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub epoch: Option<u64>,

    pub old: Option<String>,
    pub new: String,
    pub tree: String,
    pub at: u64,
    #[serde(default)]
    pub identity: Option<RootIdentity>,
}

#[cfg(any(unix, windows))]
#[derive(Clone, Debug, Serialize, Deserialize)]
struct CachedBlob {
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
    ctime_sec: i64,
    ctime_nsec: u32,
    ino: u64,
    #[serde(default)]
    ino_hi: u64,
    executable: bool,
    oid: String,
}

#[cfg(any(unix, windows))]
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct StatCache {
    version: u32,
    written_sec: i64,
    written_nsec: u32,
    entries: HashMap<String, CachedBlob>,
}

#[cfg(any(unix, windows))]
impl StatCache {
    fn load(path: &Path) -> Self {
        let Ok(raw) = fs::read(path) else {
            return Self::default();
        };
        serde_json::from_slice::<Self>(&raw)
            .ok()
            .filter(|c| c.version == 1)
            .unwrap_or_default()
    }

    fn save(&self, path: &Path) -> Result<(), PoolError> {
        let bytes = serde_json::to_vec(self)
            .map_err(|e| PoolError::internal(format!("序列化 stat 缓存失败：{e}")))?;
        write_file_atomic(path, &bytes, 0o600)
    }

    /// 照 git 的 racy 規則檢查快取命中：
    /// 1. size、mtime（含奈秒）、ctime（含奈秒）、inode（含 128-bit 高位）、可執行位全部相符；
    /// 2. 檔案 mtime 嚴格早於快取寫入秒數（同秒或更晚者一律重算，避免 racy-clean 漏測內容變動）。
    fn lookup(&self, rel_path: &str, meta: &FileMeta) -> Option<&str> {
        let entry = self.entries.get(rel_path)?;
        if entry.size != meta.size
            || entry.mtime_sec != meta.mtime_sec
            || entry.mtime_nsec != meta.mtime_nsec
            || entry.ctime_sec != meta.ctime_sec
            || entry.ctime_nsec != meta.ctime_nsec
            || entry.ino != meta.ino
            || entry.ino_hi != meta.ino_hi
            || entry.executable != meta.executable
        {
            return None;
        }
        // racy 規則：mtime 不早於快取寫入時間（精確到秒，與 git 一致）一律重算。
        if meta.mtime_sec >= self.written_sec {
            return None;
        }
        if entry.oid.len() != 40 || !entry.oid.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        Some(entry.oid.as_str())
    }
}

/// Windows 持久化的可執行位（`100755`）基線（`<state>/modes.json`）。
///
/// Windows 沒有 POSIX x 位：新檔一律 `100644`，推入的 `100755` 保存在此基線；
/// 只要該邏輯路徑仍在目錄中（含編輯器原子換檔），後續快照保留 `100755`；觀察到刪除後移出基線，重新建立即恢復 `100644`。
#[cfg(any(windows, test))]
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(super) struct ModeBaseline {
    version: u32,
    /// 記錄為 `100755` 的邏輯路徑集合（相對路徑，`/` 分隔）。
    #[serde(default)]
    pub(super) executable: BTreeSet<String>,
}

#[cfg(any(windows, test))]
#[allow(dead_code)]
impl ModeBaseline {
    pub(super) fn load(path: &Path) -> Self {
        let Ok(raw) = fs::read(path) else {
            return Self {
                version: 1,
                executable: BTreeSet::new(),
            };
        };
        serde_json::from_slice::<Self>(&raw)
            .ok()
            .filter(|m| m.version == 1)
            .unwrap_or(Self {
                version: 1,
                executable: BTreeSet::new(),
            })
    }

    pub(super) fn is_executable(&self, rel_path: &str) -> bool {
        self.executable.contains(rel_path)
    }

    pub(super) fn set_executable(&mut self, rel_path: &str, exec: bool) {
        if exec {
            self.executable.insert(rel_path.to_string());
        } else {
            self.executable.remove(rel_path);
        }
    }

    pub(super) fn retain_paths<'a>(&mut self, present: impl IntoIterator<Item = &'a str>) {
        let keep: BTreeSet<&str> = present.into_iter().collect();
        self.executable.retain(|p| keep.contains(p.as_str()));
    }

    pub(super) fn save(&self, path: &Path) -> Result<(), PoolError> {
        let payload = Self {
            version: 1,
            executable: self.executable.clone(),
        };
        let bytes = serde_json::to_vec(&payload)
            .map_err(|e| PoolError::internal(format!("序列化可执行位基线失败：{e}")))?;
        write_file_atomic(path, &bytes, 0o600)
    }
}

/// 快照作者資訊（`<A 的名稱> <pool@<A 的 backendId>.invalid>`）。
#[derive(Clone, Debug)]
pub struct SnapshotAuthor {
    pub name: String,
    pub backend_id: String,
}

#[cfg(any(unix, windows))]
impl SnapshotAuthor {
    fn email(&self) -> String {
        format!("pool@{}.invalid", self.backend_id)
    }
}

/// 核對根目錄身分：以 `O_DIRECTORY | O_NOFOLLOW` 開啟並取 `(dev, ino)`。
#[cfg(unix)]
pub fn open_root_identity(
    path: &Path,
    expected: Option<RootIdentity>,
    local_name: &str,
) -> Result<(std::os::fd::OwnedFd, RootIdentity), PoolError> {
    use rustix::fs::{fstat, open, Mode, OFlags};

    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let fd = match open(path, flags, Mode::empty()) {
        Ok(fd) => fd,
        Err(err) => {
            if expected.is_some() {
                return Err(PoolError::missing(local_name));
            }
            if err == rustix::io::Errno::LOOP {
                return Err(PoolError::bad(
                    "invalid_path",
                    "不支持共享符号链接目录，请选择真实文件夹",
                ));
            }
            return Err(PoolError::bad("invalid_path", "找不到该文件夹，请重新选择"));
        }
    };
    let st = fstat(&fd).map_err(|_| {
        if expected.is_some() {
            PoolError::missing(local_name)
        } else {
            PoolError::bad("invalid_path", "无法读取该文件夹信息")
        }
    })?;
    let actual = RootIdentity {
        dev: st.st_dev as u64,
        ino: st.st_ino as u64,
        ino_hi: 0,
    };
    if let Some(exp) = expected {
        if actual != exp {
            return Err(PoolError::missing(local_name));
        }
    }
    Ok((fd, actual))
}

#[cfg(windows)]
pub(super) fn open_root_identity(
    path: &Path,
    expected: Option<RootIdentity>,
    local_name: &str,
) -> Result<(super::win_fs::WinDir, RootIdentity), PoolError> {
    super::win_fs::open_root_verified(path, expected, local_name)
}

#[cfg(not(any(unix, windows)))]
pub fn probe_root_identity(
    _path: &Path,
    _expected: Option<RootIdentity>,
    _local_name: &str,
) -> Result<RootIdentity, PoolError> {
    Err(PoolError::unsupported_platform())
}

#[cfg(any(unix, windows))]
pub fn probe_root_identity(
    path: &Path,
    expected: Option<RootIdentity>,
    local_name: &str,
) -> Result<RootIdentity, PoolError> {
    let (_fd, ident) = open_root_identity(path, expected, local_name)?;
    Ok(ident)
}

#[cfg(unix)]
struct DirHandle(*mut libc::DIR);

#[cfg(unix)]
impl Drop for DirHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: self.0 來自成功的 fdopendir，只在此處關閉一次。
            unsafe {
                libc::closedir(self.0);
            }
        }
    }
}

/// 列出已開啟目錄 fd 內的所有項目名稱（跳過 `.` 與 `..`），絕不消費原 `dir_fd`。
#[cfg(unix)]
pub(super) fn read_dir_entries(dir_fd: impl AsFd) -> Result<Vec<std::ffi::CString>, PoolError> {
    use std::ffi::{CStr, CString};
    use std::os::fd::AsRawFd;

    // SAFETY: F_DUPFD_CLOEXEC 複製有效目錄描述符並保留 CLOEXEC，交給 fdopendir 接管生命期。
    let dup_fd = unsafe { libc::fcntl(dir_fd.as_fd().as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
    if dup_fd < 0 {
        return Err(PoolError::snapshot_failed(format!(
            "复制目录描述符失败：{}",
            std::io::Error::last_os_error()
        )));
    }
    // SAFETY: dup_fd 有效且尚未關閉；若 fdopendir 失敗立即 close(dup_fd)。
    let raw = unsafe { libc::fdopendir(dup_fd) };
    if raw.is_null() {
        let err = std::io::Error::last_os_error();
        unsafe {
            libc::close(dup_fd);
        }
        return Err(PoolError::snapshot_failed(format!("读取目录失败：{err}")));
    }
    let handle = DirHandle(raw);
    // SAFETY: dup_fd 與 dir_fd 共用同一個 open file description 的偏移量；重掃同一個 root_fd 前必須重設游標至開頭。
    unsafe {
        libc::rewinddir(handle.0);
    }
    let mut names = Vec::new();
    loop {
        // SAFETY: 在每次 readdir 前清除 errno 以區分結束與錯誤。
        set_errno_zero();
        let entry = unsafe { libc::readdir(handle.0) };
        if entry.is_null() {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error().unwrap_or(0) != 0 {
                return Err(PoolError::snapshot_failed(format!("遍历目录失败：{err}")));
            }
            break;
        }
        // SAFETY: d_name 在 entry 有效期間為以 NUL 結尾的 C 字串。
        let cname = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) };
        let bytes = cname.to_bytes();
        if bytes == b"." || bytes == b".." {
            continue;
        }
        if let Ok(owned) = CString::new(bytes) {
            names.push(owned);
        }
    }
    Ok(names)
}

#[cfg(unix)]
fn set_errno_zero() {
    #[cfg(target_os = "linux")]
    unsafe {
        *libc::__errno_location() = 0;
    }
    #[cfg(target_os = "macos")]
    unsafe {
        *libc::__error() = 0;
    }
}

#[cfg(unix)]
fn stat_to_file_meta(st: &rustix::fs::Stat) -> FileMeta {
    FileMeta {
        size: st.st_size.max(0) as u64,
        mtime_sec: st.st_mtime as i64,
        mtime_nsec: st.st_mtime_nsec as u32,
        ctime_sec: st.st_ctime as i64,
        ctime_nsec: st.st_ctime_nsec as u32,
        ino: st.st_ino as u64,
        ino_hi: 0,
        executable: ((st.st_mode as u32) & 0o100) != 0,
    }
}

#[cfg(windows)]
fn win_stat_to_file_meta(st: &super::win_fs::WinFileStat, executable: bool) -> FileMeta {
    FileMeta {
        size: st.size,
        mtime_sec: st.mtime_sec,
        mtime_nsec: st.mtime_nsec,
        ctime_sec: st.ctime_sec,
        ctime_nsec: st.ctime_nsec,
        ino: st.ino,
        ino_hi: st.ino_hi,
        executable,
    }
}

#[cfg(any(unix, windows))]
fn virtual_path(rel_path: &str) -> String {
    if rel_path.is_empty() {
        VIRTUAL_ROOT.to_string()
    } else {
        #[cfg(unix)]
        {
            format!("{VIRTUAL_ROOT}/{}", super::names::on_host(rel_path))
        }
        #[cfg(windows)]
        {
            format!("{VIRTUAL_ROOT}/{rel_path}")
        }
    }
}

#[cfg(any(unix, windows))]
fn compile_gitignore_bytes(
    mut raw: Vec<u8>,
    file_name: &str,
    rel_dir: &str,
) -> Option<ignore::gitignore::Gitignore> {
    if raw.is_empty() {
        return None;
    }
    if raw.len() as u64 > MAX_GITIGNORE_BYTES {
        crate::log_warn!(
            "共享文件夹忽略文件超过大小上限，已截断处理：{}/{}",
            rel_dir,
            file_name
        );
        raw.truncate(MAX_GITIGNORE_BYTES as usize);
        if let Some(last_nl) = raw.iter().rposition(|&b| b == b'\n') {
            raw.truncate(last_nl);
        }
    }
    let text = String::from_utf8_lossy(&raw);
    let content = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let root = virtual_path(rel_dir);
    let mut builder = ignore::gitignore::GitignoreBuilder::new(&root);
    for raw_line in content.lines() {
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        #[cfg(unix)]
        let normalized = super::names::on_host(line);
        #[cfg(windows)]
        let normalized = std::borrow::Cow::Borrowed(line);
        if let Err(err) = builder.add_line(None, normalized.as_ref()) {
            crate::log_warn!(
                "略过无效的 .gitignore 规则（{}/{}: {}）：{err}",
                rel_dir,
                file_name,
                line
            );
        }
    }
    let matcher = builder.build().ok()?;
    (!matcher.is_empty()).then_some(matcher)
}

/// 透過目錄 fd 以 `O_NOFOLLOW` 安全讀取 `.gitignore` 或 `.git/info/exclude` 並交給 `ignore::gitignore` 逐行編譯；
/// 不呼叫任何全域設定或跨目錄讀取介面，避免讀取 `core.excludesFile` 或沿符號連結逸出。
#[cfg(unix)]
fn read_gitignore_from_fd(
    dir_fd: BorrowedFd<'_>,
    file_name: &str,
    rel_dir: &str,
) -> Option<ignore::gitignore::Gitignore> {
    let file = super::tree_io::open_regular(dir_fd, file_name).ok()?;
    let mut raw = Vec::new();
    if file
        .take(MAX_GITIGNORE_BYTES + 1)
        .read_to_end(&mut raw)
        .is_err()
    {
        return None;
    }
    compile_gitignore_bytes(raw, file_name, rel_dir)
}

#[cfg(windows)]
fn read_gitignore_from_win_dir(
    dir: &super::win_fs::WinDir,
    file_name: &str,
    rel_dir: &str,
) -> Option<ignore::gitignore::Gitignore> {
    let (file, _) = dir.open_regular_read(file_name).ok()?;
    let mut raw = Vec::new();
    if file
        .take(MAX_GITIGNORE_BYTES + 1)
        .read_to_end(&mut raw)
        .is_err()
    {
        return None;
    }
    compile_gitignore_bytes(raw, file_name, rel_dir)
}

#[cfg(windows)]
fn read_git_info_exclude_win(root: &super::win_fs::WinDir) -> Option<ignore::gitignore::Gitignore> {
    let git_dir = root.open_dir(".git").ok()?;
    let info_dir = git_dir.open_dir("info").ok()?;
    read_gitignore_from_win_dir(&info_dir, "exclude", "")
}

/// 僅當共享根目錄下的 `.git` 為真實目錄（非符號連結或 worktree 指標檔）時讀取 `.git/info/exclude`。
#[cfg(unix)]
fn read_git_info_exclude(root_fd: BorrowedFd<'_>) -> Option<ignore::gitignore::Gitignore> {
    let git_fd = super::tree_io::directory(root_fd, ".git").ok()?;
    let info_fd = super::tree_io::directory(&git_fd, "info").ok()?;
    read_gitignore_from_fd(info_fd.as_fd(), "exclude", "")
}

#[cfg(unix)]
type ScanHandle = OwnedFd;
#[cfg(windows)]
type ScanHandle = super::win_fs::WinDir;

/// 掃描期間由淺到深疊加的 `.gitignore` 規則堆疊（底層為 `.git/info/exclude`，其上為各層 `.gitignore`）。
/// 配合目錄遍歷一次順便讀取，不額外重掃整棵目錄樹。
#[cfg(any(unix, windows))]
struct GitignoreStack {
    enabled: bool,
    layers: Vec<ignore::gitignore::Gitignore>,
}

#[cfg(any(unix, windows))]
impl GitignoreStack {
    fn open_root(root_fd: &ScanHandle, enabled: bool) -> Self {
        let mut layers = Vec::new();
        if enabled {
            #[cfg(unix)]
            {
                if let Some(info_exclude) = read_git_info_exclude(root_fd.as_fd()) {
                    layers.push(info_exclude);
                }
                if let Some(root_ignore) = read_gitignore_from_fd(root_fd.as_fd(), ".gitignore", "")
                {
                    layers.push(root_ignore);
                }
            }
            #[cfg(windows)]
            {
                if let Some(info_exclude) = read_git_info_exclude_win(root_fd) {
                    layers.push(info_exclude);
                }
                if let Some(root_ignore) = read_gitignore_from_win_dir(root_fd, ".gitignore", "") {
                    layers.push(root_ignore);
                }
            }
        }
        Self { enabled, layers }
    }

    fn enter_dir(&mut self, dir_fd: &ScanHandle, rel_dir: &str) -> usize {
        let saved = self.layers.len();
        if self.enabled {
            #[cfg(unix)]
            let layer = read_gitignore_from_fd(dir_fd.as_fd(), ".gitignore", rel_dir);
            #[cfg(windows)]
            let layer = read_gitignore_from_win_dir(dir_fd, ".gitignore", rel_dir);
            if let Some(layer) = layer {
                self.layers.push(layer);
            }
        }
        saved
    }

    fn leave_dir(&mut self, saved: usize) {
        self.layers.truncate(saved);
    }

    /// 由最深層 `.gitignore` 往外查詢至 `.git/info/exclude`；`.gitignore` 檔案本身照常共享。
    fn is_ignored(&self, rel_path: &str, name: &str, is_dir: bool) -> bool {
        if !self.enabled || self.layers.is_empty() {
            return false;
        }
        if !is_dir && name.eq_ignore_ascii_case(".gitignore") {
            return false;
        }
        let vpath = virtual_path(rel_path);
        let path = Path::new(&vpath);
        for layer in self.layers.iter().rev() {
            match layer.matched(path, is_dir) {
                ignore::Match::Ignore(_) => return true,
                ignore::Match::Whitelist(_) => return false,
                ignore::Match::None => {}
            }
        }
        false
    }
}

/// `pre-receive` 檢查用的按需磁碟 `.gitignore` 查詢器：依 A 端目前磁碟上的 `.git/info/exclude`
/// 與各層 `.gitignore` 判斷推來的路徑是否屬於排除範圍，並快取已讀取的目錄以避免重複開檔或全樹掃描。
#[cfg(any(unix, windows))]
pub(super) struct DiskGitignore<'a> {
    #[cfg(unix)]
    root_fd: BorrowedFd<'a>,
    #[cfg(windows)]
    root_dir: &'a super::win_fs::WinDir,
    enabled: bool,
    info_exclude: Option<ignore::gitignore::Gitignore>,
    dirs: HashMap<String, Option<ignore::gitignore::Gitignore>>,
}

#[cfg(any(unix, windows))]
impl<'a> DiskGitignore<'a> {
    #[cfg(unix)]
    pub(super) fn open(root_fd: BorrowedFd<'a>, enabled: bool) -> Self {
        let mut info_exclude = None;
        let mut dirs = HashMap::new();
        if enabled {
            info_exclude = read_git_info_exclude(root_fd);
            dirs.insert(
                String::new(),
                read_gitignore_from_fd(root_fd, ".gitignore", ""),
            );
        }
        Self {
            root_fd,
            enabled,
            info_exclude,
            dirs,
        }
    }

    #[cfg(windows)]
    pub(super) fn open(root_dir: &'a super::win_fs::WinDir, enabled: bool) -> Self {
        let mut info_exclude = None;
        let mut dirs = HashMap::new();
        if enabled {
            info_exclude = read_git_info_exclude_win(root_dir);
            dirs.insert(
                String::new(),
                read_gitignore_from_win_dir(root_dir, ".gitignore", ""),
            );
        }
        Self {
            root_dir,
            enabled,
            info_exclude,
            dirs,
        }
    }

    #[cfg(any(target_os = "macos", all(unix, test)))]
    fn open_dir_native_fallback(parent: BorrowedFd<'_>, part: &str) -> Option<OwnedFd> {
        let entries = read_dir_entries(parent).ok()?;
        let names: Vec<&str> = entries.iter().filter_map(|c| c.to_str().ok()).collect();
        let native = super::names::native_spelling(part, names.into_iter())
            .ok()
            .flatten()?;
        super::tree_io::directory(parent, native).ok()
    }

    #[cfg(unix)]
    fn open_dir_component(parent: BorrowedFd<'_>, part: &str) -> Option<OwnedFd> {
        match super::tree_io::directory(parent, part) {
            Ok(fd) => Some(fd),
            Err(rustix::io::Errno::NOENT) => {
                #[cfg(target_os = "macos")]
                {
                    Self::open_dir_native_fallback(parent, part)
                }
                #[cfg(not(target_os = "macos"))]
                {
                    None
                }
            }
            Err(_) => None,
        }
    }

    fn ensure_dir(&mut self, rel_dir: &str) {
        if self.dirs.contains_key(rel_dir) {
            return;
        }
        #[cfg(unix)]
        {
            let mut owned: Option<OwnedFd> = None;
            for part in rel_dir.split('/').filter(|s| !s.is_empty()) {
                let parent = owned.as_ref().map(|fd| fd.as_fd()).unwrap_or(self.root_fd);
                match Self::open_dir_component(parent, part) {
                    Some(next) => owned = Some(next),
                    None => {
                        self.dirs.insert(rel_dir.to_string(), None);
                        return;
                    }
                }
            }
            let matcher = owned
                .as_ref()
                .and_then(|fd| read_gitignore_from_fd(fd.as_fd(), ".gitignore", rel_dir));
            self.dirs.insert(rel_dir.to_string(), matcher);
        }
        #[cfg(windows)]
        {
            let mut owned: Option<super::win_fs::WinDir> = None;
            for part in rel_dir.split('/').filter(|s| !s.is_empty()) {
                let parent = owned.as_ref().unwrap_or(self.root_dir);
                match parent.open_dir(part) {
                    Ok(next) => owned = Some(next),
                    Err(_) => {
                        self.dirs.insert(rel_dir.to_string(), None);
                        return;
                    }
                }
            }
            let matcher = owned
                .as_ref()
                .and_then(|dir| read_gitignore_from_win_dir(dir, ".gitignore", rel_dir));
            self.dirs.insert(rel_dir.to_string(), matcher);
        }
    }

    /// 判斷位於 `parent_dir` 下的 `rel_path`（`is_dir` 表示是否為目錄）是否被 A 端磁碟 `.gitignore` 規則排除。
    pub(super) fn is_ignored_entry(
        &mut self,
        parent_dir: &str,
        rel_path: &str,
        name: &str,
        is_dir: bool,
    ) -> bool {
        if !self.enabled {
            return false;
        }
        if !is_dir && name.eq_ignore_ascii_case(".gitignore") {
            return false;
        }
        let mut chain = Vec::new();
        let mut cur = parent_dir;
        loop {
            chain.push(cur.to_string());
            if cur.is_empty() {
                break;
            }
            cur = cur.rsplit_once('/').map_or("", |(p, _)| p);
        }
        for dir in &chain {
            self.ensure_dir(dir);
        }
        let vpath = virtual_path(rel_path);
        let path = Path::new(&vpath);
        for dir in &chain {
            if let Some(Some(layer)) = self.dirs.get(dir) {
                match layer.matched(path, is_dir) {
                    ignore::Match::Ignore(_) => return true,
                    ignore::Match::Whitelist(_) => return false,
                    ignore::Match::None => {}
                }
            }
        }
        if let Some(info) = &self.info_exclude {
            if matches!(info.matched(path, is_dir), ignore::Match::Ignore(_)) {
                return true;
            }
        }
        false
    }
}

#[cfg(any(unix, windows))]
struct ScanCounters {
    excluded: u64,
    gitignore_excluded: u64,
    collect_gitignore_samples: bool,
    gitignore_samples: BTreeSet<String>,
    too_large: u64,
    unsupported: u64,
    files: Vec<ScannedFile>,
}

#[cfg(any(unix, windows))]
impl ScanCounters {
    fn new(collect_gitignore_samples: bool) -> Self {
        Self {
            excluded: 0,
            gitignore_excluded: 0,
            collect_gitignore_samples,
            gitignore_samples: BTreeSet::new(),
            too_large: 0,
            unsupported: 0,
            files: Vec::new(),
        }
    }

    fn clear(&mut self) {
        self.excluded = 0;
        self.gitignore_excluded = 0;
        self.gitignore_samples.clear();
        self.too_large = 0;
        self.unsupported = 0;
        self.files.clear();
    }

    fn record_gitignore_excluded(&mut self, rel_path: &str, is_dir: bool) {
        self.gitignore_excluded += 1;
        if !self.collect_gitignore_samples {
            return;
        }
        let display = if is_dir {
            format!("{rel_path}/")
        } else {
            rel_path.to_string()
        };
        if self.gitignore_samples.len() < PREVIEW_GITIGNORE_SAMPLES {
            self.gitignore_samples.insert(display);
        } else if let Some(last) = self.gitignore_samples.last() {
            if &display < last {
                self.gitignore_samples.pop_last();
                self.gitignore_samples.insert(display);
            }
        }
    }
}

/// 掃描期間的暫時異常（目錄內容在掃描過程中變動），呼叫端觸發重掃。
#[cfg(any(unix, windows))]
enum WalkError {
    Unstable,
    Fatal(PoolError),
}

#[cfg(unix)]
fn walk_dir_openat(
    dir_fd: &std::os::fd::OwnedFd,
    prefix: &str,
    excludes: &ExcludeRules,
    gitignore: &mut GitignoreStack,
    limits: Limits,
    out: &mut ScanCounters,
) -> Result<(), WalkError> {
    use rustix::fs::{openat, statat, AtFlags, FileType, Mode, OFlags};

    let entries = read_dir_entries(dir_fd).map_err(WalkError::Fatal)?;
    for cname in entries {
        let Ok(name) = cname.to_str() else {
            out.unsupported += 1;
            continue;
        };
        if name.is_empty() || name.chars().any(|c| c.is_control()) {
            out.unsupported += 1;
            continue;
        }
        // 任何一層名為 `.git`（不分大小寫）的檔或目錄一律略過，且不計入預覽「未共享」數字。
        if name.eq_ignore_ascii_case(".git") {
            continue;
        }
        // `.tap-pool-*` 臨時檔與 `.gitmodules` 一律略過並計入 unsupported。
        if name.to_ascii_lowercase().starts_with(".tap-pool-")
            || name.eq_ignore_ascii_case(".gitmodules")
        {
            out.unsupported += 1;
            continue;
        }
        let rel_path = if prefix.is_empty() {
            name.to_string()
        } else {
            format!("{prefix}/{name}")
        };
        let st = match statat(dir_fd, cname.as_c_str(), AtFlags::SYMLINK_NOFOLLOW) {
            Ok(st) => st,
            Err(err) if err == rustix::io::Errno::NOENT => return Err(WalkError::Unstable),
            Err(err) if err == rustix::io::Errno::ACCESS || err == rustix::io::Errno::PERM => {
                out.unsupported += 1;
                continue;
            }
            Err(err) => {
                return Err(WalkError::Fatal(PoolError::snapshot_failed(format!(
                    "读取属性失败（{rel_path}）：{err}"
                ))));
            }
        };
        let ftype = FileType::from_raw_mode(st.st_mode as _);
        match ftype {
            FileType::Directory => {
                if excludes.is_excluded(&rel_path, name, true) {
                    out.excluded += 1;
                    continue;
                }
                if gitignore.is_ignored(&rel_path, name, true) {
                    out.record_gitignore_excluded(&rel_path, true);
                    continue;
                }
                let child_fd = match openat(
                    dir_fd,
                    cname.as_c_str(),
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                ) {
                    Ok(fd) => fd,
                    Err(err)
                        if err == rustix::io::Errno::NOENT
                            || err == rustix::io::Errno::NOTDIR
                            || err == rustix::io::Errno::LOOP =>
                    {
                        return Err(WalkError::Unstable);
                    }
                    Err(err)
                        if err == rustix::io::Errno::ACCESS || err == rustix::io::Errno::PERM =>
                    {
                        out.unsupported += 1;
                        continue;
                    }
                    Err(err) => {
                        return Err(WalkError::Fatal(PoolError::snapshot_failed(format!(
                            "打开子目录失败（{rel_path}）：{err}"
                        ))));
                    }
                };
                let saved = gitignore.enter_dir(&child_fd, &rel_path);
                let walk_res =
                    walk_dir_openat(&child_fd, &rel_path, excludes, gitignore, limits, out);
                gitignore.leave_dir(saved);
                walk_res?;
            }
            FileType::RegularFile => {
                if excludes.is_excluded(&rel_path, name, false) {
                    out.excluded += 1;
                    continue;
                }
                if gitignore.is_ignored(&rel_path, name, false) {
                    out.record_gitignore_excluded(&rel_path, false);
                    continue;
                }
                let meta = stat_to_file_meta(&st);
                if meta.size > limits.max_file_bytes {
                    out.too_large += 1;
                    continue;
                }
                out.files.push(ScannedFile { rel_path, meta });
            }
            // 符號連結、裝置檔、socket、FIFO 等一律略過。
            _ => {
                out.unsupported += 1;
            }
        }
    }
    Ok(())
}

/// 從已開啟的根目錄 fd 以 `openat(O_NOFOLLOW)` 逐段走到目標相對路徑並做 `fstatat(SYMLINK_NOFOLLOW)`，
/// 確認路徑上沒有符號連結且目標仍是普通檔案。
#[cfg(unix)]
fn stat_relative_regular(root_fd: &std::os::fd::OwnedFd, rel_path: &str) -> Option<FileMeta> {
    use rustix::fs::{openat, statat, AtFlags, FileType, Mode, OFlags};
    use std::ffi::CString;

    let parts: Vec<&str> = rel_path.split('/').collect();
    let (file_name, dirs) = parts.split_last()?;
    let mut owned_dir: Option<std::os::fd::OwnedFd> = None;
    for seg in dirs {
        let cname = CString::new(*seg).ok()?;
        let parent = owned_dir.as_ref().unwrap_or(root_fd);
        let next = openat(
            parent,
            cname.as_c_str(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .ok()?;
        owned_dir = Some(next);
    }
    let parent = owned_dir.as_ref().unwrap_or(root_fd);
    let cname = CString::new(*file_name).ok()?;
    let st = statat(parent, cname.as_c_str(), AtFlags::SYMLINK_NOFOLLOW).ok()?;
    if FileType::from_raw_mode(st.st_mode as _) != FileType::RegularFile {
        return None;
    }
    Some(stat_to_file_meta(&st))
}

/// Windows：從已開啟的 NTFS 目錄 handle 遞迴掃描（僅用真實長名稱，跳過重解析點、非法名稱與 8.3 短名衝突）。
#[cfg(windows)]
fn walk_dir_windows(
    dir: &super::win_fs::WinDir,
    prefix: &str,
    excludes: &ExcludeRules,
    gitignore: &mut GitignoreStack,
    modes: Option<&ModeBaseline>,
    limits: Limits,
    out: &mut ScanCounters,
) -> Result<(), WalkError> {
    let entries = dir.read_entries().map_err(WalkError::Fatal)?;
    // 收集此層所有 8.3 短名（不與自己同名的別名），確保沒有長名稱誤佔他檔短名別名。
    let mut short_aliases: HashMap<String, String> = HashMap::new();
    for entry in &entries {
        if let (Some(long_name), Some(short)) = (entry.name.as_deref(), entry.short_name.as_deref())
        {
            let short_key = super::names::windows_ordinal_key(short);
            let long_key = super::names::windows_ordinal_key(long_name);
            if short_key != long_key {
                short_aliases.insert(short_key, long_key);
            }
        }
    }

    for entry in entries {
        let Some(name) = entry.name.as_deref() else {
            out.unsupported += 1;
            continue;
        };
        if name.is_empty() || name.chars().any(|c| c.is_control()) {
            out.unsupported += 1;
            continue;
        }
        // 任何一層名為 `.git`（不分大小寫）的檔或目錄一律略過，且不計入「未共享」。
        if name.eq_ignore_ascii_case(".git") {
            continue;
        }
        if name.to_ascii_lowercase().starts_with(".tap-pool-")
            || name.eq_ignore_ascii_case(".gitmodules")
        {
            out.unsupported += 1;
            continue;
        }
        // 重解析點（符號連結、junction、掛載點、雲端佔位與未知 tag）或 Windows 非法段名計入 unsupported。
        if entry.is_reparse() || !super::names::windows_segment_valid(name) {
            out.unsupported += 1;
            continue;
        }
        let name_key = super::names::windows_ordinal_key(name);
        if short_aliases
            .get(&name_key)
            .is_some_and(|owner| owner != &name_key)
        {
            out.unsupported += 1;
            continue;
        }
        let rel_path = if prefix.is_empty() {
            name.to_string()
        } else {
            format!("{prefix}/{name}")
        };
        if entry.is_dir() {
            if excludes.is_excluded(&rel_path, name, true) {
                out.excluded += 1;
                continue;
            }
            if gitignore.is_ignored(&rel_path, name, true) {
                out.record_gitignore_excluded(&rel_path, true);
                continue;
            }
            let child = match dir.open_dir(name) {
                Ok(child) => child,
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    return Err(WalkError::Unstable);
                }
                Err(err)
                    if err.kind() == std::io::ErrorKind::PermissionDenied
                        || err.kind() == std::io::ErrorKind::InvalidData =>
                {
                    out.unsupported += 1;
                    continue;
                }
                Err(err) => {
                    return Err(WalkError::Fatal(PoolError::snapshot_failed(format!(
                        "打开子目录失败（{rel_path}）：{err}"
                    ))));
                }
            };
            let saved = gitignore.enter_dir(&child, &rel_path);
            let res = walk_dir_windows(&child, &rel_path, excludes, gitignore, modes, limits, out);
            gitignore.leave_dir(saved);
            res?;
        } else {
            if excludes.is_excluded(&rel_path, name, false) {
                out.excluded += 1;
                continue;
            }
            if gitignore.is_ignored(&rel_path, name, false) {
                out.record_gitignore_excluded(&rel_path, false);
                continue;
            }
            let exec = modes.is_some_and(|m| m.is_executable(&rel_path));
            let meta = match dir.open_regular_read(name) {
                Ok((_, st)) => win_stat_to_file_meta(&st, exec),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    return Err(WalkError::Unstable);
                }
                Err(err)
                    if err.kind() == std::io::ErrorKind::PermissionDenied
                        || err.kind() == std::io::ErrorKind::InvalidData =>
                {
                    out.unsupported += 1;
                    continue;
                }
                Err(err) => {
                    return Err(WalkError::Fatal(PoolError::snapshot_failed(format!(
                        "读取文件属性失败（{rel_path}）：{err}"
                    ))));
                }
            };
            if meta.size > limits.max_file_bytes {
                out.too_large += 1;
                continue;
            }
            out.files.push(ScannedFile { rel_path, meta });
        }
    }
    Ok(())
}

#[cfg(windows)]
fn stat_relative_regular(
    root: &super::win_fs::WinDir,
    rel_path: &str,
    modes: &ModeBaseline,
) -> Option<FileMeta> {
    let st = root.stat_relative_regular(rel_path)?;
    Some(win_stat_to_file_meta(&st, modes.is_executable(rel_path)))
}

#[cfg(unix)]
fn handle_root_identity(root: &OwnedFd, local_name: &str) -> Result<RootIdentity, PoolError> {
    let st = rustix::fs::fstat(root).map_err(|_| PoolError::missing(local_name))?;
    Ok(RootIdentity {
        dev: st.st_dev as u64,
        ino: st.st_ino as u64,
        ino_hi: 0,
    })
}

#[cfg(windows)]
fn handle_root_identity(
    root: &super::win_fs::WinDir,
    local_name: &str,
) -> Result<RootIdentity, PoolError> {
    root.identity().map_err(|_| PoolError::missing(local_name))
}

/// 計算單一普通檔的 Git blob SHA-1（與 `git hash-object` 相同格式：`blob <len>\0<data>`）。
#[cfg(windows)]
fn digest_blob(file: &mut fs::File, expected_size: u64) -> std::io::Result<String> {
    use sha1::{Digest, Sha1};
    let mut hasher = Sha1::new();
    hasher.update(format!("blob {expected_size}\0").as_bytes());
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > expected_size {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "文件大小在读取期间变化",
            ));
        }
        hasher.update(&buf[..n]);
    }
    if total != expected_size {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "文件大小在读取期间变化",
        ));
    }
    let out = hasher.finalize();
    let mut hex = String::with_capacity(40);
    for b in out {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

/// Git 只能以路徑讀取 Core 私有的暫存副本。共享檔案由根描述符逐段開啟，絕不跟符號連結。
#[cfg(any(unix, windows))]
fn hash_objects_batch(
    root: &ScanHandle,
    paths: &SharePaths,
    rel_paths: &[String],
    expected: &[FileMeta],
) -> Result<Vec<String>, PoolError> {
    const STAGE_BYTES: u64 = 64 * 1024 * 1024;
    let mut oids = Vec::with_capacity(rel_paths.len());
    let mut start = 0;
    while start < expected.len() {
        let mut end = start + 1;
        let mut size = expected[start].size;
        while end < expected.len() && size.saturating_add(expected[end].size) <= STAGE_BYTES {
            size += expected[end].size;
            end += 1;
        }
        oids.extend(hash_chunk(
            root,
            paths,
            &rel_paths[start..end],
            &expected[start..end],
        )?);
        start = end;
    }
    Ok(oids)
}

#[cfg(any(unix, windows))]
fn hash_chunk(
    root: &ScanHandle,
    paths: &SharePaths,
    rel_paths: &[String],
    expected: &[FileMeta],
) -> Result<Vec<String>, PoolError> {
    if rel_paths.is_empty() {
        return Ok(Vec::new());
    }
    struct Stage(PathBuf);
    impl Drop for Stage {
        fn drop(&mut self) {
            let _ = super::shadow::remove_dir_safe(&self.0);
        }
    }
    let stage = Stage(
        paths
            .state_dir
            .join(format!("hash-{}", uuid::Uuid::new_v4())),
    );
    super::shadow::ensure_dir_0700(&stage.0)?;
    for (i, (path, expected)) in rel_paths.iter().zip(expected).enumerate() {
        #[cfg(unix)]
        let file = {
            let f =
                super::tree_io::open_scanned(root, path).map_err(|_| PoolError::busy_changing())?;
            if &stat_to_file_meta(&rustix::fs::fstat(&f).map_err(|_| PoolError::busy_changing())?)
                != expected
            {
                return Err(PoolError::busy_changing());
            }
            f
        };
        #[cfg(windows)]
        let file = {
            let (f, st) = root
                .open_scanned(path)
                .map_err(|_| PoolError::busy_changing())?;
            if &win_stat_to_file_meta(&st, expected.executable) != expected {
                return Err(PoolError::busy_changing());
            }
            f
        };
        #[cfg(unix)]
        let mut copied = {
            use std::os::unix::fs::OpenOptionsExt;
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(stage.0.join(i.to_string()))
                .map_err(PoolError::snapshot_failed)?
        };
        #[cfg(windows)]
        let mut copied = crate::system::access::private_file(&stage.0.join(i.to_string()))
            .map_err(PoolError::snapshot_failed)?;
        let copied_bytes = std::io::copy(
            &mut (&file).take(expected.size.saturating_add(1)),
            &mut copied,
        )
        .map_err(PoolError::snapshot_failed)?;
        if copied_bytes != expected.size {
            return Err(PoolError::busy_changing());
        }
        #[cfg(unix)]
        if &stat_to_file_meta(&rustix::fs::fstat(&file).map_err(|_| PoolError::busy_changing())?)
            != expected
        {
            return Err(PoolError::busy_changing());
        }
        #[cfg(windows)]
        {
            use std::os::windows::io::AsRawHandle;
            let st_after = super::win_fs::query_file_stat(file.as_raw_handle())
                .map_err(|_| PoolError::busy_changing())?;
            if &win_stat_to_file_meta(&st_after, expected.executable) != expected {
                return Err(PoolError::busy_changing());
            }
        }
    }
    let mut cmd = isolated_git_object_write_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.current_dir(&stage.0)
        .args(["hash-object", "-w", "--no-filters", "--stdin-paths"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd
        .spawn()
        .map_err(|e| PoolError::snapshot_failed(format!("启动 git hash-object 失败：{e}")))?;

    let mut stdin = child.stdin.take().unwrap();
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();

    let count = rel_paths.len();
    let writer = std::thread::spawn(move || -> std::io::Result<()> {
        for i in 0..count {
            writeln!(stdin, "{i}")?;
        }
        stdin.flush()?;
        Ok(())
    });

    let err_reader = std::thread::spawn(move || -> String {
        let mut s = String::new();
        let _ = std::io::Read::read_to_string(&mut BufReader::new(stderr), &mut s);
        s
    });

    let mut oids = Vec::with_capacity(rel_paths.len());
    for line in BufReader::new(stdout).lines() {
        let line =
            line.map_err(|e| PoolError::snapshot_failed(format!("读取对象哈希失败：{e}")))?;
        let trimmed = line.trim();
        if !trimmed.is_empty() {
            oids.push(trimmed.to_string());
        }
    }

    let _ = writer.join();
    let status = child
        .wait()
        .map_err(|e| PoolError::snapshot_failed(format!("等待 git hash-object 失败：{e}")))?;
    let stderr_text = err_reader.join().unwrap_or_default();

    if !status.success() {
        return Err(PoolError::snapshot_failed(format!(
            "git hash-object 失败：{}",
            stderr_text.trim()
        )));
    }
    if oids.len() != rel_paths.len() {
        return Err(PoolError::snapshot_failed(format!(
            "对象哈希数量不匹配（预期 {}，实际 {}）",
            rel_paths.len(),
            oids.len()
        )));
    }
    Ok(oids)
}

/// 讀取 `prev_head` 的全部檔案 `(path -> (mode, oid))`，供 `update-index` 先移除已刪除路徑再加入現有路徑。
#[cfg(any(unix, windows))]
fn list_tree_entries(
    shadow_dir: &Path,
    git_home: &Path,
    commit: &str,
) -> Result<HashMap<String, (String, String)>, PoolError> {
    let mut cmd = isolated_git_cmd(Some(shadow_dir), git_home);
    cmd.args(["ls-tree", "-r", "-z", "--full-tree", commit]);
    let raw = run_git_checked(cmd, "git ls-tree")?;
    let mut out = HashMap::new();
    for record in raw.split(|&b| b == 0) {
        if record.is_empty() {
            continue;
        }
        let Some(tab) = record.iter().position(|&b| b == b'\t') else {
            continue;
        };
        let header = std::str::from_utf8(&record[..tab]).unwrap_or("");
        let path = String::from_utf8_lossy(&record[tab + 1..]).into_owned();
        let mut parts = header.split_whitespace();
        let Some(mode) = parts.next() else { continue };
        let Some(_kind) = parts.next() else { continue };
        let Some(oid) = parts.next() else { continue };
        out.insert(path, (mode.to_string(), oid.to_string()));
    }
    Ok(out)
}

/// 建立預覽結果（不寫入影子倉庫，不需鎖，僅做只讀相對掃描）。
#[cfg(any(unix, windows))]
pub fn preview_directory(
    path: &Path,
    excludes: &[String],
    use_gitignore: bool,
    limits: Limits,
) -> Result<PreviewResult, PoolError> {
    let validated = validate_excludes(excludes)?;
    let rules = ExcludeRules::compile(&validated);
    let (root_fd, _) = open_root_identity(path, None, "")?;

    let mut counters = ScanCounters::new(true);
    for attempt in 0..MAX_SCAN_RETRIES {
        counters.clear();
        let mut gitignore = GitignoreStack::open_root(&root_fd, use_gitignore);
        #[cfg(unix)]
        let walk = walk_dir_openat(&root_fd, "", &rules, &mut gitignore, limits, &mut counters);
        #[cfg(windows)]
        let walk = walk_dir_windows(
            &root_fd,
            "",
            &rules,
            &mut gitignore,
            None,
            limits,
            &mut counters,
        );
        match walk {
            Ok(()) => break,
            Err(WalkError::Unstable) if attempt + 1 < MAX_SCAN_RETRIES => continue,
            Err(WalkError::Unstable) => return Err(PoolError::busy_changing()),
            Err(WalkError::Fatal(err)) => return Err(err),
        }
    }

    let total_files = counters.files.len() as u64;
    let total_bytes: u64 = counters.files.iter().map(|f| f.meta.size).sum();

    // 組裝前兩層預覽清單（最多 200 項）：第 1 層檔與目錄、第 2 層檔與目錄。
    let mut dir_stats: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    let mut shallow_files: BTreeMap<String, (u64, bool)> = BTreeMap::new();
    for f in &counters.files {
        let segs: Vec<&str> = f.rel_path.split('/').collect();
        match segs.len() {
            1 => {
                shallow_files.insert(f.rel_path.clone(), (f.meta.size, f.meta.executable));
            }
            2 => {
                let d1 = dir_stats.entry(segs[0].to_string()).or_insert((0, 0));
                d1.0 += 1;
                d1.1 += f.meta.size;
                shallow_files.insert(f.rel_path.clone(), (f.meta.size, f.meta.executable));
            }
            _ => {
                let d1 = dir_stats.entry(segs[0].to_string()).or_insert((0, 0));
                d1.0 += 1;
                d1.1 += f.meta.size;
                let d2 = dir_stats
                    .entry(format!("{}/{}", segs[0], segs[1]))
                    .or_insert((0, 0));
                d2.0 += 1;
                d2.1 += f.meta.size;
            }
        }
    }

    let mut entries: Vec<PreviewEntry> = Vec::new();
    let mut merged: BTreeMap<String, PreviewEntry> = BTreeMap::new();
    for (dir_path, (count, bytes)) in dir_stats {
        merged.insert(
            dir_path.clone(),
            PreviewEntry {
                path: dir_path,
                kind: "dir".into(),
                bytes,
                files: Some(count),
                executable: None,
            },
        );
    }
    for (file_path, (bytes, executable)) in shallow_files {
        merged.insert(
            file_path.clone(),
            PreviewEntry {
                path: file_path,
                kind: "file".into(),
                bytes,
                files: None,
                executable: Some(executable),
            },
        );
    }
    for (_, entry) in merged.into_iter().take(PREVIEW_MAX_ENTRIES) {
        entries.push(entry);
    }

    Ok(PreviewResult {
        files: total_files,
        bytes: total_bytes,
        excluded: counters.excluded,
        gitignore_excluded: counters.gitignore_excluded,
        gitignore_excluded_samples: counters.gitignore_samples.into_iter().collect(),
        too_large: counters.too_large,
        unsupported: counters.unsupported,
        entries,
    })
}

#[cfg(not(any(unix, windows)))]
pub fn preview_directory(
    _path: &Path,
    _excludes: &[String],
    _use_gitignore: bool,
    _limits: Limits,
) -> Result<PreviewResult, PoolError> {
    Err(PoolError::unsupported_platform())
}

#[cfg(test)]
thread_local! {
    /// 測試專用：每輪掃描與雜湊完成後、第二次分支觀測之前觸發，不靠計時注入分支切換。
    #[allow(clippy::type_complexity)]
    pub(super) static SCAN_HOOK: std::cell::RefCell<Option<Box<dyn FnMut(usize)>>> =
        std::cell::RefCell::new(None);
}

/// 執行一次完整快照（呼叫端須先持有目錄鎖並確認共享非 `blocked`/`paused`/`missing`）。
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(super) fn take_snapshot(
    target: Target<'_>,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    author: &SnapshotAuthor,
    local_name: &str,
    limits: Limits,
) -> Result<SnapshotOutcome, PoolError> {
    take_snapshot_with_hook(
        target,
        root_path,
        expected_identity,
        excludes,
        use_gitignore,
        paths,
        author,
        local_name,
        limits,
        |_| {},
    )
}

/// 按來源實際分支觀測的快照結果。
#[cfg(any(unix, windows))]
pub(super) enum ObservedSnapshot {
    Active {
        resolved: history::ObservedSource,
        /// 掃描前後相同的那次觀測；接收取鎖後拿它核對來源有沒有換。固定目標的快照沒有。
        observation: Option<Box<super::branch::Observation>>,
        outcome: SnapshotOutcome,
    },
    Paused(super::frame::SyncState),
    /// 還沒照分支記錄（`format = 0`）的共享由 Git 管理：舊歷史不屬於任何分支，什麼都沒做，要先重建。
    NeedsRebuild,
}

/// 為誰拍的快照。
#[cfg(any(unix, windows))]
#[derive(Clone, Copy, Default)]
pub(super) struct Purpose<'a> {
    /// 接收：沒有分支時直接拒絕，不沿用上一次的分支。
    pub receiving: bool,
    /// 接在哪一筆共享的歷史之後；建立新世代時沒有。
    pub last: Option<&'a super::shares::ShareRecord>,
}

/// 來源暫停同步時拒絕接收的說明。
#[cfg(any(unix, windows))]
pub(super) fn paused(local: &str, state: super::frame::SyncState) -> PoolError {
    PoolError::conflict(
        "paused",
        if state == super::frame::SyncState::PausedNoGit {
            format!("「{local}」未找到原 Git 仓库，已暂停同步")
        } else {
            format!("「{local}」当前不在任何分支上，已暂停同步")
        },
    )
}

#[cfg(any(unix, windows))]
enum SnapshotMode<'a> {
    Fixed(Target<'a>),
    Observe {
        share: &'a str,
        epoch: u64,
        purpose: Purpose<'a>,
    },
}

/// 執行一次按來源分支雙重觀測的快照（掃描前後各觀測一次，不一致則整輪丟棄重掃，併入 `MAX_SCAN_RETRIES`）。
#[cfg(any(unix, windows))]
#[allow(clippy::too_many_arguments)]
pub(super) fn take_observed_snapshot(
    share: &str,
    epoch: u64,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    author: &SnapshotAuthor,
    local_name: &str,
    limits: Limits,
    purpose: Purpose<'_>,
) -> Result<ObservedSnapshot, PoolError> {
    snapshot_impl(
        SnapshotMode::Observe {
            share,
            epoch,
            purpose,
        },
        root_path,
        expected_identity,
        excludes,
        use_gitignore,
        paths,
        author,
        local_name,
        limits,
        None,
        |_| {},
    )
}

#[cfg(all(test, any(unix, windows)))]
#[allow(clippy::too_many_arguments)]
fn take_snapshot_with_hook<F>(
    target: Target<'_>,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    author: &SnapshotAuthor,
    local_name: &str,
    limits: Limits,
    before_hash_hook: F,
) -> Result<SnapshotOutcome, PoolError>
where
    F: FnMut(usize),
{
    match snapshot_impl(
        SnapshotMode::Fixed(target),
        root_path,
        expected_identity,
        excludes,
        use_gitignore,
        paths,
        author,
        local_name,
        limits,
        None,
        before_hash_hook,
    )? {
        ObservedSnapshot::Active { outcome, .. } => Ok(outcome),
        ObservedSnapshot::Paused(_) | ObservedSnapshot::NeedsRebuild => {
            unreachable!("固定目標不觀測來源")
        }
    }
}

#[cfg(any(unix, windows))]
#[allow(dead_code)]
#[allow(clippy::too_many_arguments)]
pub(super) fn resolution_snapshot(
    target: Target<'_>,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    author: &SnapshotAuthor,
    local_name: &str,
    limits: Limits,
    confirm: &dyn Fn() -> Result<(), PoolError>,
) -> Result<SnapshotOutcome, PoolError> {
    match snapshot_impl(
        SnapshotMode::Fixed(target),
        root_path,
        expected_identity,
        excludes,
        use_gitignore,
        paths,
        author,
        local_name,
        limits,
        Some(confirm),
        |_| {},
    )? {
        ObservedSnapshot::Active { outcome, .. } => Ok(outcome),
        ObservedSnapshot::Paused(_) | ObservedSnapshot::NeedsRebuild => {
            unreachable!("固定目標不觀測來源")
        }
    }
}

#[cfg(any(unix, windows))]
#[allow(clippy::too_many_arguments)]
fn snapshot_impl<F>(
    mode: SnapshotMode<'_>,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    author: &SnapshotAuthor,
    local_name: &str,
    limits: Limits,
    // 處理衝突時才有：掃描之後、更新引用之前，再確認來源還在原來的分支。
    confirm: Option<&dyn Fn() -> Result<(), PoolError>>,
    mut before_hash_hook: F,
) -> Result<ObservedSnapshot, PoolError>
where
    F: FnMut(usize),
{
    let resolving = confirm.is_some();
    let rules = ExcludeRules::compile(excludes);
    let (root_fd, _) = open_root_identity(root_path, Some(expected_identity), local_name)?;

    let cache = StatCache::load(&paths.stat_cache);
    #[cfg(windows)]
    let mut modes = ModeBaseline::load(&paths.modes_file);

    // 1. 掃描＋雜湊＋穩定性重試（整輪最多 3 次，單檔最多重算 3 次；format>=1 時掃描前後各觀測一次來源分支）。
    let mut final_entries: Option<(
        Vec<(String, FileMeta, String)>,
        u64,
        Option<(super::branch::Observation, history::ObservedSource)>,
    )> = None;
    for round in 0..MAX_SCAN_RETRIES {
        let obs_before = match &mode {
            SnapshotMode::Fixed(_) => None,
            SnapshotMode::Observe { purpose, .. } => {
                let obs = super::branch::observe(root_path, &paths.git_home)?;
                let pre_resolved = history::ObservedSource::from_observation(&obs, Some(paths))?
                    .since(purpose.last.and_then(|last| last.source.versioned));
                match &pre_resolved {
                    history::ObservedSource::Paused(sync_state) => {
                        if purpose.receiving {
                            return Err(paused(local_name, *sync_state));
                        }
                        return Ok(ObservedSnapshot::Paused(*sync_state));
                    }
                    history::ObservedSource::Active { versioned, .. } => {
                        if *versioned && purpose.last.is_some_and(|last| last.format == 0) {
                            return Ok(ObservedSnapshot::NeedsRebuild);
                        }
                    }
                }
                Some((obs, pre_resolved))
            }
        };
        let mut counters = ScanCounters::new(false);
        let mut gitignore = GitignoreStack::open_root(&root_fd, use_gitignore);
        #[cfg(unix)]
        let walk = walk_dir_openat(&root_fd, "", &rules, &mut gitignore, limits, &mut counters);
        #[cfg(windows)]
        let walk = walk_dir_windows(
            &root_fd,
            "",
            &rules,
            &mut gitignore,
            Some(&modes),
            limits,
            &mut counters,
        );
        match walk {
            Ok(()) => {}
            Err(WalkError::Unstable) => continue,
            Err(WalkError::Fatal(err)) => return Err(err),
        }
        counters.files.sort_by(|a, b| a.rel_path.cmp(&b.rel_path));
        #[cfg(target_os = "macos")]
        {
            let mut names = super::names::Names::default();
            for file in &counters.files {
                names
                    .insert(&file.rel_path, true, false)
                    .map_err(PoolError::snapshot_failed)?;
            }
        }
        #[cfg(windows)]
        {
            let mut validator = super::names::WindowsTreeValidator::default();
            for file in &counters.files {
                validator
                    .push(file.meta.git_mode(), file.rel_path.as_bytes())
                    .map_err(PoolError::snapshot_failed)?;
            }
        }

        // 總量上限檢查：超過時不產生提交、不白雜湊全部物件。
        let total_bytes: u64 = counters.files.iter().map(|f| f.meta.size).sum();
        if total_bytes > limits.max_share_bytes {
            return Err(PoolError::too_large(limits.max_share_mb()));
        }

        let mut resolved: Vec<Option<(FileMeta, String)>> = vec![None; counters.files.len()];
        let mut to_hash: Vec<usize> = Vec::new();
        for (idx, file) in counters.files.iter().enumerate() {
            #[cfg(unix)]
            let lookup_key = super::names::on_host(&file.rel_path);
            #[cfg(windows)]
            let lookup_key = std::borrow::Cow::Borrowed(file.rel_path.as_str());
            if let Some(oid) = cache.lookup(&lookup_key, &file.meta) {
                resolved[idx] = Some((file.meta.clone(), oid.to_string()));
            } else {
                to_hash.push(idx);
            }
        }

        let mut round_unstable = false;
        let mut per_file_attempt = 0usize;
        while !to_hash.is_empty() {
            if per_file_attempt >= MAX_FILE_RETRIES {
                round_unstable = true;
                break;
            }
            per_file_attempt += 1;

            // 雜湊前先 stat 一次（由根 handle 相對開啟核對非重解析點）。
            let mut batch_indices = Vec::with_capacity(to_hash.len());
            let mut batch_paths = Vec::with_capacity(to_hash.len());
            let mut before_metas = Vec::with_capacity(to_hash.len());
            for &idx in &to_hash {
                let rel = &counters.files[idx].rel_path;
                #[cfg(unix)]
                let maybe_meta = stat_relative_regular(&root_fd, rel);
                #[cfg(windows)]
                let maybe_meta = stat_relative_regular(&root_fd, rel, &modes);
                let Some(meta_before) = maybe_meta else {
                    round_unstable = true;
                    break;
                };
                if meta_before.size > limits.max_file_bytes {
                    round_unstable = true;
                    break;
                }
                batch_indices.push(idx);
                batch_paths.push(rel.clone());
                before_metas.push(meta_before);
            }
            if round_unstable {
                break;
            }

            before_hash_hook(round * 10 + per_file_attempt);

            let oids = match hash_objects_batch(&root_fd, paths, &batch_paths, &before_metas) {
                Ok(oids) => oids,
                Err(_) => {
                    // 掃描到雜湊期間若檔案被刪除或換掉，視為不穩定並重掃。
                    round_unstable = true;
                    break;
                }
            };

            // 雜湊後再 stat 一次：大小、mtime、ctime、inode 或可執行位變了就重算這個檔。
            let mut next_retry = Vec::new();
            for ((idx, meta_before), oid) in batch_indices
                .into_iter()
                .zip(before_metas.into_iter())
                .zip(oids.into_iter())
            {
                let rel = &counters.files[idx].rel_path;
                #[cfg(unix)]
                let maybe_after = stat_relative_regular(&root_fd, rel);
                #[cfg(windows)]
                let maybe_after = stat_relative_regular(&root_fd, rel, &modes);
                let Some(meta_after) = maybe_after else {
                    round_unstable = true;
                    break;
                };
                if meta_after == meta_before {
                    resolved[idx] = Some((meta_after, oid));
                } else {
                    counters.files[idx].meta = meta_after;
                    next_retry.push(idx);
                }
            }
            if round_unstable {
                break;
            }
            to_hash = next_retry;
        }

        if round_unstable {
            continue;
        }

        // 確認根目錄身分在掃描期間未變動。
        let after_ident = handle_root_identity(&root_fd, local_name)?;
        if after_ident != expected_identity {
            return Err(PoolError::missing(local_name));
        }
        open_root_identity(root_path, Some(expected_identity), local_name)?;

        let mut combined = Vec::with_capacity(counters.files.len());
        let mut confirmed_bytes = 0u64;
        for (file, res) in counters.files.into_iter().zip(resolved.into_iter()) {
            let (meta, oid) = res.ok_or_else(PoolError::busy_changing)?;
            confirmed_bytes = confirmed_bytes.saturating_add(meta.size);
            #[cfg(unix)]
            let path = match super::names::on_host(&file.rel_path) {
                std::borrow::Cow::Owned(nfc) => nfc,
                std::borrow::Cow::Borrowed(_) => file.rel_path,
            };
            #[cfg(windows)]
            let path = file.rel_path;
            combined.push((path, meta, oid));
        }
        if confirmed_bytes > limits.max_share_bytes {
            return Err(PoolError::too_large(limits.max_share_mb()));
        }
        #[cfg(test)]
        SCAN_HOOK.with(|h| {
            if let Some(cb) = h.borrow_mut().as_mut() {
                cb(round);
            }
        });
        if let Some((ref before, _)) = obs_before {
            let obs_after = super::branch::observe(root_path, &paths.git_home)?;
            if &obs_after != before {
                continue;
            }
        }
        final_entries = Some((combined, confirmed_bytes, obs_before));
        break;
    }

    let (entries, total_bytes, stabilized_resolved) =
        final_entries.ok_or_else(PoolError::busy_changing)?;
    let (resolved, observation, outcome_source) = match (&mode, stabilized_resolved) {
        (SnapshotMode::Fixed(t), _) => (
            history::ObservedSource::Active {
                branch: t.branch.to_owned(),
                versioned: t.versioned.unwrap_or(false),
                source_head: t.source_head.map(str::to_owned),
            },
            None,
            super::frame::BranchInfo::default(),
        ),
        (SnapshotMode::Observe { .. }, Some((obs, res))) => {
            let info = res.branch_info();
            (res, Some(Box::new(obs)), info)
        }
        (SnapshotMode::Observe { .. }, None) => {
            return Err(PoolError::internal("缺少快照分支观测结果"));
        }
    };
    let total_files = entries.len() as u64;

    // 寫出更新後的 stat 快取（記下當下寫入時間供下次 racy 規則比對）。
    let (now_sec, now_nsec) = now_timespec();
    let mut next_cache = StatCache {
        version: 1,
        written_sec: now_sec,
        written_nsec: now_nsec,
        entries: HashMap::with_capacity(entries.len()),
    };
    for (rel_path, meta, oid) in &entries {
        next_cache.entries.insert(
            rel_path.clone(),
            CachedBlob {
                size: meta.size,
                mtime_sec: meta.mtime_sec,
                mtime_nsec: meta.mtime_nsec,
                ctime_sec: meta.ctime_sec,
                ctime_nsec: meta.ctime_nsec,
                ino: meta.ino,
                ino_hi: meta.ino_hi,
                executable: meta.executable,
                oid: oid.clone(),
            },
        );
    }

    #[cfg(windows)]
    {
        modes.retain_paths(entries.iter().map(|(p, _, _)| p.as_str()));
        let _ = modes.save(&paths.modes_file);
    }

    // 引用 CAS 的舊值只來自目標分支。索引底可獨立選擇，不能因此繼承別支的歷史。
    let target = match &mode {
        SnapshotMode::Fixed(t) => *t,
        SnapshotMode::Observe { share, epoch, .. } => resolved
            .target(share, *epoch)
            .ok_or_else(|| PoolError::internal("观测状态不一致"))?,
    };
    let old = read_head(paths, target.branch)?;
    // 未使用 Git 的共享加入 Git，而分支不是 `main`：兩邊是同一份內容，新分支接續本地的 `main`，並撤下 `main`。
    // 之後真的有 `main` 時另起一段歷史。這是唯一跨分支接續的情況。
    let adopted = match &mode {
        SnapshotMode::Observe {
            purpose: Purpose {
                last: Some(last), ..
            },
            ..
        } if last.source.versioned == Some(false) && target.versioned == Some(true) => {
            match last.source.branch.as_deref() {
                Some(local) if local != target.branch => {
                    read_head(paths, local)?.map(|tip| history::Archive::new(local, &tip))
                }
                _ => None,
            }
        }
        _ => None,
    };
    let parent = adopted.as_ref().map(|a| a.tip.as_str()).or(old.as_deref());
    let index_base = parent;

    // 2. 建立臨時 GIT_INDEX_FILE（尚未存在的路徑），結束時一律清理。
    struct TempIndex(PathBuf);
    impl Drop for TempIndex {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }
    let tmp_index = TempIndex(
        paths
            .state_dir
            .join(format!(".index-{}", uuid::Uuid::new_v4())),
    );

    let mut read_tree = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    read_tree.env("GIT_INDEX_FILE", &tmp_index.0);
    if let Some(prev) = index_base {
        read_tree.args(["read-tree", prev]);
    } else {
        read_tree.args(["read-tree", "--empty"]);
    }
    run_git_checked(read_tree, "git read-tree")?;

    let prev_entries = match index_base {
        Some(prev) => list_tree_entries(&paths.shadow_git, &paths.git_home, prev)?,
        None => HashMap::new(),
    };
    let current_set: HashMap<&str, (&str, &str)> = entries
        .iter()
        .map(|(p, m, oid)| (p.as_str(), (m.git_mode(), oid.as_str())))
        .collect();

    // 先移除已不存在的路徑，再加入／更新現有的（檔案與目錄互換時才不會衝突）。
    let mut index_input = Vec::<u8>::new();
    let mut removals: Vec<&str> = prev_entries
        .keys()
        .map(String::as_str)
        .filter(|p| !current_set.contains_key(*p))
        .collect();
    removals.sort_unstable();
    for path in removals {
        index_input.extend_from_slice(b"0 ");
        index_input.extend_from_slice(ZERO_OID.as_bytes());
        index_input.push(b'\t');
        index_input.extend_from_slice(path.as_bytes());
        index_input.push(0);
    }
    for (path, meta, oid) in &entries {
        let mode = meta.git_mode();
        let unchanged = prev_entries
            .get(path)
            .is_some_and(|(pm, po)| pm == mode && po == oid);
        if !unchanged {
            index_input.extend_from_slice(mode.as_bytes());
            index_input.push(b' ');
            index_input.extend_from_slice(oid.as_bytes());
            index_input.push(b'\t');
            index_input.extend_from_slice(path.as_bytes());
            index_input.push(0);
        }
    }

    if !index_input.is_empty() {
        let mut upd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        upd.env("GIT_INDEX_FILE", &tmp_index.0)
            .args(["update-index", "-z", "--index-info"])
            .stdin(Stdio::piped());
        let mut child = upd
            .spawn()
            .map_err(|e| PoolError::snapshot_failed(format!("启动 git update-index 失败：{e}")))?;
        let mut stdin = child.stdin.take().unwrap();
        let write_res = stdin.write_all(&index_input);
        drop(stdin);
        let output = child
            .wait_with_output()
            .map_err(|e| PoolError::snapshot_failed(format!("等待 git update-index 失败：{e}")))?;
        if let Err(err) = write_res {
            return Err(PoolError::snapshot_failed(format!(
                "写入 git update-index 失败：{err}"
            )));
        }
        if !output.status.success() {
            return Err(PoolError::snapshot_failed(format!(
                "git update-index 失败：{}",
                String::from_utf8_lossy(&output.stderr).trim()
            )));
        }
    }

    // 3. write-tree；與上一次的樹相同就不產生提交。
    let mut wt = isolated_git_object_write_cmd(Some(&paths.shadow_git), &paths.git_home);
    // read-tree --empty 的快取可能只回傳空樹 OID，未實際寫入物件，導致 fsck 報 missing tree。
    if entries.is_empty() {
        wt.arg("mktree");
    } else {
        wt.env("GIT_INDEX_FILE", &tmp_index.0).arg("write-tree");
    }
    let new_tree = String::from_utf8_lossy(&run_git_checked(wt, "git write-tree")?)
        .trim()
        .to_string();

    let mut unchanged = None;
    if let Some(prev) = parent {
        let old_tree = read_commit_tree(&paths.shadow_git, &paths.git_home, prev)?;
        if !resolving && new_tree == old_tree {
            if adopted.is_none() {
                let _ = next_cache.save(&paths.stat_cache);
                let outcome = SnapshotOutcome {
                    source: outcome_source,
                    head: Some(prev.to_owned()),
                    changed: false,
                    files: total_files,
                    bytes: total_bytes,
                };
                return Ok(ObservedSnapshot::Active {
                    resolved,
                    observation,
                    outcome,
                });
            }
            // 只換分支：新分支直接指向原本的提交。多一個空的提交會讓對方還沒推送的提交變成分叉。
            unchanged = Some(prev.to_owned());
        }
    }

    // 4. commit-tree → 物件刷盤 → 先寫 state/snapshot.json 意圖檔 → update-ref（帶舊值）→ 刪意圖檔。
    let email = author.email();
    let (new_commit, origin) = if let Some(tip) = unchanged {
        (tip, None)
    } else {
        let mut ct = isolated_git_object_write_cmd(Some(&paths.shadow_git), &paths.git_home);
        ct.env("GIT_AUTHOR_NAME", &author.name)
            .env("GIT_AUTHOR_EMAIL", &email)
            .env("GIT_COMMITTER_NAME", &author.name)
            .env("GIT_COMMITTER_EMAIL", &email)
            .arg("commit-tree")
            .arg(&new_tree);
        if let Some(prev) = parent {
            ct.args(["-p", prev]);
        }
        #[cfg(test)]
        if history::FIX_TIME.with(|v| v.get()) {
            ct.env("GIT_AUTHOR_DATE", "1700000000 +0000")
                .env("GIT_COMMITTER_DATE", "1700000000 +0000");
        }
        let origin = if parent.is_none() {
            Some(target.origin(paths)?)
        } else {
            None
        };
        history::checkpoint("origin")?;
        let message = match origin {
            Some(id) => format!("snapshot {id}"),
            None if resolving => "resolve shared folder".into(),
            None => "snapshot".into(),
        };
        ct.args(["-m", &message]);
        let commit = String::from_utf8_lossy(&run_git_checked(ct, "git commit-tree")?)
            .trim()
            .to_string();
        (commit, origin)
    };

    #[cfg(test)]
    let should_flush = !SKIP_OBJECT_FLUSH.with(|v| v.get());
    #[cfg(not(test))]
    let should_flush = true;
    if should_flush {
        super::tree_io::flush_shadow_repo(&paths.shadow_git)?;
    }
    history::checkpoint("objects")?;
    if let Some(confirm) = confirm {
        confirm()?;
    }
    let mut archives = if old.is_none() {
        history::conflicts(paths, target.branch)?
    } else {
        vec![]
    };
    let kind = adopted.as_ref().map(|_| IntentKind::Adopt);
    if let Some(local) = adopted {
        if let Some(previous) = &old {
            history::Archive::new(target.branch, previous).pin(paths)?;
            history::checkpoint("pinned")?;
        }
        archives.retain(|archive| archive.branch != local.branch);
        archives.insert(0, local);
    }
    let intent = SnapshotIntent {
        kind,
        origin,
        archives,
        branch: Some(target.branch.into()),
        versioned: target.versioned,
        source_head: target.source_head.map(str::to_owned),
        share: Some(target.share.into()),
        epoch: Some(target.epoch),
        old: old.clone(),
        new: new_commit.clone(),
        tree: new_tree,
        at: crate::storage::now(),
        identity: Some(expected_identity),
    };
    let intent_bytes = serde_json::to_vec(&intent)
        .map_err(|e| PoolError::internal(format!("序列化快照意图失败：{e}")))?;
    write_file_atomic(&paths.snapshot_intent, &intent_bytes, 0o600)?;

    history::checkpoint("intent")?;
    for archive in &intent.archives {
        archive.archive(paths)?;
    }
    let old_ref = old.as_deref().unwrap_or(ZERO_OID);
    let mut ur = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    ur.env("GIT_COMMITTER_NAME", &author.name)
        .env("GIT_COMMITTER_EMAIL", &email)
        .args([
            "update-ref",
            "--no-deref",
            "-m",
            "snapshot",
            &format!("refs/heads/{}", target.branch),
            &new_commit,
            old_ref,
        ]);
    run_git_checked(ur, "git update-ref")?;
    history::flush_ref(paths, &format!("refs/heads/{}", target.branch))?;
    history::checkpoint("published")?;

    // 呼叫端提交 SQLite 基線後才刪除意圖，避免引用已更新而崩潰時無從對帳。
    let _ = next_cache.save(&paths.stat_cache);

    let outcome = SnapshotOutcome {
        source: outcome_source,
        head: Some(new_commit),
        changed: true,
        files: total_files,
        bytes: total_bytes,
    };
    Ok(ObservedSnapshot::Active {
        resolved,
        observation,
        outcome,
    })
}

/// 背景檢查（`GET /pool/shares/{id}/check`）：照快照的掃描規則（同樣的排除、`.gitignore` 與 stat 快取）
/// 比對目前的檔案與影子倉庫的 `main`。只讀：不寫物件、不寫 stat 快取、不產生提交、不寫快照意圖檔。
///
/// 回 `Some(true)`／`Some(false)`；掃描期間檔案一直在變時回 `None`（不確定），不像快照那樣回 `busy`。
/// 與 `main` 的樹逐檔比對（路徑、mode、blob），與比較 `write-tree` 的結果等價：快照的樹只有普通檔案。
/// stat 快取命中、而且與 `main` 記的 blob 相同時才不讀內容；其餘的檔讀出來算 blob，遇到第一個不同就停。
#[cfg(any(unix, windows))]
#[allow(clippy::too_many_arguments)]
pub(super) fn probe(
    branch: &str,
    root_path: &Path,
    expected_identity: RootIdentity,
    excludes: &[String],
    use_gitignore: bool,
    paths: &SharePaths,
    local_name: &str,
    limits: Limits,
) -> Result<Option<bool>, PoolError> {
    let rules = ExcludeRules::compile(excludes);
    let (root_fd, _) = open_root_identity(root_path, Some(expected_identity), local_name)?;
    let cache = StatCache::load(&paths.stat_cache);
    #[cfg(windows)]
    let modes = ModeBaseline::load(&paths.modes_file);
    let branch_head = read_head(paths, branch)?;
    let has_head = branch_head.is_some();
    let recorded = match branch_head {
        Some(head) => list_tree_entries(&paths.shadow_git, &paths.git_home, &head)?,
        None => HashMap::new(),
    };
    'scan: for _ in 0..MAX_SCAN_RETRIES {
        let mut counters = ScanCounters::new(false);
        let mut gitignore = GitignoreStack::open_root(&root_fd, use_gitignore);
        #[cfg(unix)]
        let walk = walk_dir_openat(&root_fd, "", &rules, &mut gitignore, limits, &mut counters);
        #[cfg(windows)]
        let walk = walk_dir_windows(
            &root_fd,
            "",
            &rules,
            &mut gitignore,
            Some(&modes),
            limits,
            &mut counters,
        );
        match walk {
            Ok(()) => {}
            Err(WalkError::Unstable) => continue,
            Err(WalkError::Fatal(err)) => return Err(err),
        }
        // 快照會失敗的情況照樣回錯誤，B 退回 fetch 時看得到同一個原因。
        #[cfg(target_os = "macos")]
        {
            let mut names = super::names::Names::default();
            for file in &counters.files {
                names
                    .insert(&file.rel_path, true, false)
                    .map_err(PoolError::snapshot_failed)?;
            }
        }
        #[cfg(windows)]
        {
            let mut validator = super::names::WindowsTreeValidator::default();
            for file in &counters.files {
                validator
                    .push(file.meta.git_mode(), file.rel_path.as_bytes())
                    .map_err(PoolError::snapshot_failed)?;
            }
        }
        let total: u64 = counters.files.iter().map(|f| f.meta.size).sum();
        if total > limits.max_share_bytes {
            return Err(PoolError::too_large(limits.max_share_mb()));
        }
        if !has_head {
            let identity = handle_root_identity(&root_fd, local_name)?;
            if identity != expected_identity {
                return Err(PoolError::missing(local_name));
            }
            return Ok(Some(true));
        }
        if counters.files.len() != recorded.len() {
            return Ok(Some(true));
        }
        let mut unsure = Vec::new();
        for file in &counters.files {
            #[cfg(unix)]
            let path = super::names::on_host(&file.rel_path);
            #[cfg(windows)]
            let path = std::borrow::Cow::Borrowed(file.rel_path.as_str());
            let Some((mode, oid)) = recorded.get(&*path) else {
                return Ok(Some(true));
            };
            if mode != file.meta.git_mode() {
                return Ok(Some(true));
            }
            if cache.lookup(&path, &file.meta) != Some(oid.as_str()) {
                unsure.push((file, oid));
            }
        }
        for (file, oid) in unsure {
            #[cfg(unix)]
            let blob = {
                use rustix::fs::fstat;
                let same = |opened: &fs::File| {
                    fstat(opened).is_ok_and(|st| stat_to_file_meta(&st) == file.meta)
                };
                let Ok(mut opened) = super::tree_io::open_scanned(&root_fd, &file.rel_path) else {
                    continue 'scan;
                };
                if !same(&opened) {
                    continue 'scan;
                }
                let Ok((blob, _)) = super::tree_io::digest(&mut opened, None) else {
                    continue 'scan;
                };
                if !same(&opened) {
                    continue 'scan;
                }
                blob
            };
            #[cfg(windows)]
            let blob = {
                use std::os::windows::io::AsRawHandle;
                let Ok((mut opened, st_before)) = root_fd.open_scanned(&file.rel_path) else {
                    continue 'scan;
                };
                if win_stat_to_file_meta(&st_before, file.meta.executable) != file.meta {
                    continue 'scan;
                }
                let Ok(blob) = digest_blob(&mut opened, file.meta.size) else {
                    continue 'scan;
                };
                let Ok(st_after) = super::win_fs::query_file_stat(opened.as_raw_handle()) else {
                    continue 'scan;
                };
                if win_stat_to_file_meta(&st_after, file.meta.executable) != file.meta {
                    continue 'scan;
                }
                blob
            };
            if &blob != oid {
                return Ok(Some(true));
            }
        }
        let identity = handle_root_identity(&root_fd, local_name)?;
        if identity != expected_identity {
            return Err(PoolError::missing(local_name));
        }
        return Ok(Some(false));
    }
    Ok(None)
}

#[cfg(not(any(unix, windows)))]
#[allow(clippy::too_many_arguments)]
fn take_snapshot_with_hook<F>(
    target: Target<'_>,
    _root_path: &Path,
    _expected_identity: RootIdentity,
    _excludes: &[String],
    _use_gitignore: bool,
    _paths: &SharePaths,
    _author: &SnapshotAuthor,
    _local_name: &str,
    _limits: Limits,
    _before_hash_hook: F,
) -> Result<SnapshotOutcome, PoolError>
where
    F: FnMut(usize),
{
    Err(PoolError::unsupported_platform())
}

#[cfg(any(unix, windows))]
fn now_timespec() -> (i64, u32) {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    (dur.as_secs() as i64, dur.subsec_nanos())
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::shadow::init_shadow_repo;
    use super::*;
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::{symlink, PermissionsExt};

    fn hash_dir_files(dir: &Path) -> BTreeMap<String, Vec<u8>> {
        let mut out = BTreeMap::new();
        fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
            for entry in fs::read_dir(cur).unwrap() {
                let entry = entry.unwrap();
                let path = entry.path();
                let rel = path
                    .strip_prefix(base)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned();
                if path.is_dir() {
                    walk(base, &path, out);
                } else if path.is_file() {
                    let bytes = fs::read(&path).unwrap();
                    let digest = Sha256::digest(&bytes).to_vec();
                    out.insert(rel, digest);
                }
            }
        }
        walk(dir, dir, &mut out);
        out
    }

    fn setup_fixture() -> (
        tempfile::TempDir,
        PathBuf,
        PathBuf,
        SharePaths,
        SnapshotAuthor,
    ) {
        let tmp = tempfile::tempdir().unwrap();
        let data_dir = tmp.path().join("data");
        let work_dir = tmp.path().join("workspace");
        fs::create_dir_all(&work_dir).unwrap();
        let share_id = uuid::Uuid::new_v4().to_string();
        let paths = SharePaths::for_share(&data_dir, &share_id);
        paths.ensure_dirs(&data_dir).unwrap();
        init_shadow_repo(
            "main",
            &paths.shadow_git,
            &paths.git_home,
            &data_dir,
            &share_id,
            Path::new("/bin/true"),
        )
        .unwrap();
        let author = SnapshotAuthor {
            name: "测试主机A".into(),
            backend_id: "backend-a".into(),
        };
        (tmp, data_dir, work_dir, paths, author)
    }

    #[test]
    fn exclude_rules_match_dirs_globs_and_anchored_paths() {
        let rules = ExcludeRules::compile(&[
            "node_modules/".into(),
            "*.log".into(),
            "secrets/keys/".into(),
            "config/*.env".into(),
            "a/**/tmp.txt".into(),
        ]);
        assert!(rules.is_excluded("node_modules", "node_modules", true));
        assert!(rules.is_excluded("web/node_modules", "node_modules", true));
        assert!(!rules.is_excluded("node_modules", "node_modules", false));
        assert!(rules.is_excluded("debug.log", "debug.log", false));
        assert!(rules.is_excluded("sub/app.log", "app.log", false));
        assert!(rules.is_excluded("secrets/keys", "keys", true));
        assert!(!rules.is_excluded("other/secrets/keys", "keys", true));
        assert!(rules.is_excluded("config/prod.env", "prod.env", false));
        assert!(!rules.is_excluded("sub/config/prod.env", "prod.env", false));
        assert!(rules.is_excluded("a/tmp.txt", "tmp.txt", false));
        assert!(rules.is_excluded("a/b/c/tmp.txt", "tmp.txt", false));
    }

    #[test]
    fn snapshot_covers_special_paths_excludes_symlinks_git_invariance_and_file_dir_swap() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();

        // 在 A 自己的目錄裡建一座真正的 git 倉庫（驗證快照前後逐檔雜湊不變、影子提交不在裡面）。
        let mut init = isolated_git_cmd(None, &paths.git_home);
        init.current_dir(&work_dir).args(["init", "-q"]);
        run_git_checked(init, "init user git").unwrap();
        let git_before = hash_dir_files(&work_dir.join(".git"));

        // 中文與空格路徑、空檔、可執行檔、符號連結、嵌套 .git、排除路徑、.tap-pool-* 臨時檔。
        fs::create_dir_all(work_dir.join("docs")).unwrap();
        fs::write(work_dir.join("docs/说明 文件.md"), "你好核心池\n").unwrap();
        fs::write(work_dir.join("empty.txt"), b"").unwrap();
        fs::write(work_dir.join("tool.sh"), "#!/bin/sh\necho ok\n").unwrap();
        fs::set_permissions(work_dir.join("tool.sh"), fs::Permissions::from_mode(0o755)).unwrap();
        symlink(work_dir.join("empty.txt"), work_dir.join("link.txt")).unwrap();
        fs::create_dir_all(work_dir.join("vendor/lib/.git")).unwrap();
        fs::write(work_dir.join("vendor/lib/.git/config"), "[core]\n").unwrap();
        fs::write(work_dir.join("vendor/lib/code.txt"), "vendor code\n").unwrap();
        fs::create_dir_all(work_dir.join("node_modules/pkg")).unwrap();
        fs::write(work_dir.join("node_modules/pkg/index.js"), "ignored").unwrap();
        fs::write(work_dir.join("debug.log"), "ignored log").unwrap();
        fs::write(work_dir.join(".tap-pool-tmp-1.new"), "temp").unwrap();
        fs::write(work_dir.join("bad\nname.txt"), "ctrl").unwrap();
        fs::write(work_dir.join("a"), "file a").unwrap();

        let excludes = vec!["node_modules/".into(), "*.log".into()];
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();

        // 預覽核對統計數字。
        let preview = preview_directory(&work_dir, &excludes, false, Limits::default()).unwrap();
        assert_eq!(preview.files, 5); // docs/说明 文件.md, empty.txt, tool.sh, vendor/lib/code.txt, a
        assert_eq!(preview.excluded, 2); // node_modules/, debug.log
        assert_eq!(preview.gitignore_excluded, 0);
        assert!(preview.gitignore_excluded_samples.is_empty());
        assert_eq!(preview.unsupported, 3); // link.txt, .tap-pool-tmp-1.new, bad\nname.txt (不含 .git)
        assert_eq!(preview.too_large, 0);

        // 第一次快照。
        let s1 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &excludes,
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        assert!(s1.changed);
        let head1 = s1.head.clone().expect("第一次快照必须产生提交");
        let intent: SnapshotIntent =
            super::super::journal::read_json(&paths.snapshot_intent).unwrap();
        assert_eq!(intent.new, head1, "提交基线之前必须保留快照意图");
        super::super::recover::snapshot_committed(&paths).unwrap();
        assert!(!paths.snapshot_intent.exists(), "确认快照基线后应清除意图");

        let tree1 = list_tree_entries(&paths.shadow_git, &paths.git_home, &head1).unwrap();
        assert!(tree1.contains_key("docs/说明 文件.md"));
        assert!(tree1.contains_key("empty.txt"));
        assert_eq!(tree1.get("tool.sh").unwrap().0, "100755");
        assert_eq!(tree1.get("empty.txt").unwrap().0, "100644");
        assert!(tree1.contains_key("vendor/lib/code.txt"));
        assert!(tree1.contains_key("a"));
        assert!(!tree1.contains_key("link.txt"));
        assert!(!tree1.contains_key("vendor/lib/.git/config"));
        assert!(!tree1.contains_key("node_modules/pkg/index.js"));
        assert!(!tree1.contains_key("debug.log"));
        assert!(!tree1.contains_key(".tap-pool-tmp-1.new"));

        // 沒變化不產生新提交。
        let s2 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &excludes,
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        assert!(!s2.changed);
        assert_eq!(s2.head.as_deref(), Some(head1.as_str()));

        // 檔案與目錄互換：`a`（檔案）變成 `a/b`（目錄下的檔案），再換回 `a`（檔案）。
        fs::remove_file(work_dir.join("a")).unwrap();
        fs::create_dir_all(work_dir.join("a")).unwrap();
        fs::write(work_dir.join("a/b"), "nested b").unwrap();

        let s3 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &excludes,
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        assert!(s3.changed);
        let head3 = s3.head.unwrap();
        assert_ne!(head3, head1);
        let tree3 = list_tree_entries(&paths.shadow_git, &paths.git_home, &head3).unwrap();
        assert!(!tree3.contains_key("a"));
        assert!(tree3.contains_key("a/b"));

        // 核對父提交與 reflog。
        let mut parent_cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        parent_cmd.args(["rev-parse", &format!("{head3}^")]);
        let parent = String::from_utf8(run_git_checked(parent_cmd, "parent").unwrap()).unwrap();
        assert_eq!(parent.trim(), head1);

        let mut reflog_cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        reflog_cmd.args(["reflog", "show", "-n", "2", "refs/heads/main"]);
        let reflog = String::from_utf8(run_git_checked(reflog_cmd, "reflog").unwrap()).unwrap();
        assert!(reflog.contains("snapshot"), "{reflog}");

        // A 自己的 `.git` 逐檔雜湊不變，且影子提交不在 A 的倉庫裡。
        let git_after = hash_dir_files(&work_dir.join(".git"));
        assert_eq!(git_before, git_after, "A 的 .git 必须逐档哈希不变");
        let mut check_in_user = isolated_git_cmd(None, &paths.git_home);
        check_in_user
            .current_dir(&work_dir)
            .args(["cat-file", "-e", &head3]);
        assert!(!check_in_user.output().unwrap().status.success());
    }

    #[test]
    fn stat_cache_recomputes_racy_same_size_same_mtime_modification() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();
        let file = work_dir.join("racy.txt");
        fs::write(&file, "aaaa").unwrap();
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();

        let s1 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        let head1 = s1.head.unwrap();

        // 在同秒內覆寫成相同長度、不同內容，模擬 racy-clean（mtime 不早於快取寫入秒數）。
        fs::write(&file, "bbbb").unwrap();

        // 刻意把快取裡的 ctime/mtime/ino 改成與目前檔案完全相同，但 written_sec == mtime_sec，
        // 驗證即便 ctime 也相同時，racy 規則（mtime_sec >= written_sec）仍會強制重算。
        let st = fs::metadata(&file).unwrap();
        use std::os::unix::fs::MetadataExt;
        let mut cache = StatCache::load(&paths.stat_cache);
        cache.written_sec = st.mtime();
        if let Some(entry) = cache.entries.get_mut("racy.txt") {
            entry.mtime_sec = st.mtime();
            entry.mtime_nsec = st.mtime_nsec() as u32;
            entry.ctime_sec = st.ctime();
            entry.ctime_nsec = st.ctime_nsec() as u32;
            entry.ino = st.ino();
            entry.size = st.size();
        }
        cache.save(&paths.stat_cache).unwrap();

        let s2 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        assert!(
            s2.changed,
            "racy 情况下大小与同秒 mtime 相同但内容变化必须重算"
        );
        let head2 = s2.head.unwrap();
        assert_ne!(head2, head1);
        let mut cat = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        cat.args(["show", &format!("{head2}:racy.txt")]);
        let content = String::from_utf8(run_git_checked(cat, "git show").unwrap()).unwrap();
        assert_eq!(content, "bbbb");
    }

    #[test]
    fn snapshot_retries_when_file_changes_during_scan_and_returns_busy_when_unstable() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();
        let file = work_dir.join("changing.txt");
        fs::write(&file, "v0").unwrap();
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();

        // 第 1 次雜湊前改動檔案，第 2 次穩定 → 重試成功。
        let mut count = 0usize;
        let ok = take_snapshot_with_hook(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
            |_| {
                count += 1;
                if count == 1 {
                    fs::write(&file, "v1-longer").unwrap();
                }
            },
        )
        .unwrap();
        assert!(ok.changed);
        assert!(count >= 2);

        // 每次雜湊前都改動檔案 → 連續不穩定必須回傳 busy。
        let mut n = 0usize;
        let err = take_snapshot_with_hook(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            Limits::default(),
            |_| {
                n += 1;
                fs::write(&file, format!("churn-{n}-{}", "x".repeat(n))).unwrap();
            },
        )
        .unwrap_err();
        assert_eq!(err.code, "busy");
        assert!(err.message.contains("正在变化"), "{}", err.message);
    }

    #[test]
    fn snapshot_never_hashes_a_symlink_swapped_in_after_scan() {
        let (tmp, _data, work, paths, author) = setup_fixture();
        let outside = tmp.path().join("outside");
        fs::write(&outside, b"outside bytes must never enter Git").unwrap();
        let file = work.join("replace-me");
        fs::write(&file, b"inside").unwrap();
        let identity = probe_root_identity(&work, None, "Test").unwrap();
        let mut swap = true;
        take_snapshot_with_hook(
            Target::main("fixture", 1),
            &work,
            identity,
            &[],
            false,
            &paths,
            &author,
            "Test",
            Limits::default(),
            |_| {
                if swap {
                    fs::remove_file(&file).unwrap();
                    symlink(&outside, &file).unwrap();
                    swap = false;
                }
            },
        )
        .unwrap();
        let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        cmd.arg("hash-object").arg(&outside);
        let oid = String::from_utf8(run_git_checked(cmd, "hash-object").unwrap()).unwrap();
        let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        cmd.args(["cat-file", "-e", oid.trim()]);
        assert!(!cmd.status().unwrap().success());
    }

    #[test]
    fn snapshot_enforces_single_file_and_share_size_limits_and_root_identity() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();
        fs::write(work_dir.join("small.txt"), vec![b'a'; 100]).unwrap();
        fs::write(work_dir.join("big.txt"), vec![b'b'; 2000]).unwrap();
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();

        // 單檔上限 1024 B：big.txt 被略過（計入 too_large），small.txt 正常進入快照。
        let limits = Limits {
            max_file_bytes: 1024,
            max_share_bytes: 4096,
        };
        let preview = preview_directory(&work_dir, &[], false, limits).unwrap();
        assert_eq!(preview.files, 1);
        assert_eq!(preview.too_large, 1);

        let s1 = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            limits,
        )
        .unwrap();
        let head1 = s1.head.unwrap();
        let tree1 = list_tree_entries(&paths.shadow_git, &paths.git_home, &head1).unwrap();
        assert!(tree1.contains_key("small.txt"));
        assert!(!tree1.contains_key("big.txt"));

        // 共享總量上限：放 3 個 600 B 檔超過 1024 B 共享上限 → 回傳 too_large 且不產生新提交。
        fs::write(work_dir.join("p1.bin"), vec![b'1'; 600]).unwrap();
        fs::write(work_dir.join("p2.bin"), vec![b'2'; 600]).unwrap();
        let tight = Limits {
            max_file_bytes: 1024,
            max_share_bytes: 1024,
        };
        let err = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            tight,
        )
        .unwrap_err();
        assert_eq!(err.code, "too_large");
        assert_eq!(
            read_head(&paths, "main").unwrap().as_deref(),
            Some(head1.as_str())
        );

        // 根目錄被改名或換成符號連結／別的目錄 → missing。
        let renamed = work_dir.parent().unwrap().join("workspace-moved");
        fs::rename(&work_dir, &renamed).unwrap();
        let err_gone = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            limits,
        )
        .unwrap_err();
        assert_eq!(err_gone.code, "missing");

        // 換成指向別處的符號連結 → missing。
        symlink(&renamed, &work_dir).unwrap();
        let err_link = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            limits,
        )
        .unwrap_err();
        assert_eq!(err_link.code, "missing");

        // 換成另一個實體目錄（不同 inode）→ missing。
        fs::remove_file(&work_dir).unwrap();
        fs::create_dir(&work_dir).unwrap();
        let err_other = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            false,
            &paths,
            &author,
            "A",
            limits,
        )
        .unwrap_err();
        assert_eq!(err_other.code, "missing");
    }

    #[test]
    fn gitignore_supports_nested_negation_anchoring_dirs_globstar_escapes_and_info_exclude() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();

        // A 自己的 git 倉庫，含 .git/info/exclude，並刻意追蹤一個符合 .gitignore 的檔案。
        let mut init = isolated_git_cmd(None, &paths.git_home);
        init.current_dir(&work_dir).args(["init", "-q"]);
        run_git_checked(init, "init user git").unwrap();
        fs::write(
            work_dir.join(".git/info/exclude"),
            "*.tmp\ninfo_only.txt\nrescued_by_root.tmp\n",
        )
        .unwrap();

        // 根目錄 .gitignore（刻意帶 UTF-8 BOM 與 CRLF 換行）：
        // - 副檔名與 ! 反向、/ 錨定、dir/ 僅目錄、** 跨層、跳脫 \# 與 \! 與尾端空白、
        //   父目錄排除後不可再救回（blocked_dir/ + !blocked_dir/keep.txt）與 dir/* + !dir/keep.txt 對照。
        let root_gi = "\u{feff}# comment\r\n\
            *.log\r\n\
            !keep.log\r\n\
            !rescued_by_root.tmp\r\n\
            /root_only.txt\r\n\
            cache/\r\n\
            gen/**/out.bin\r\n\
            \\#hash.txt\r\n\
            \\!bang.txt\r\n\
            trail\\ \r\n\
            blocked_dir/\r\n\
            !blocked_dir/keep.txt\r\n\
            partial/*\r\n\
            !partial/keep.txt\r\n";
        fs::write(work_dir.join(".gitignore"), root_gi).unwrap();

        // 子目錄 nested/.gitignore：只管 nested 底下，且能用 ! 覆蓋根目錄的 *.log，
        // 另測試白名單規則 `*` 下 `.gitignore` 本身仍照常共享。
        fs::create_dir_all(work_dir.join("nested/deep")).unwrap();
        fs::write(
            work_dir.join("nested/.gitignore"),
            "/local_only.txt\n!nested_keep.log\n*.bak\n",
        )
        .unwrap();
        fs::create_dir_all(work_dir.join("wl")).unwrap();
        fs::write(work_dir.join("wl/.gitignore"), "*\n!allow.txt\n").unwrap();

        // 建立待測檔案與目錄。
        fs::write(work_dir.join("app.log"), "ignored").unwrap();
        fs::write(work_dir.join("keep.log"), "kept").unwrap();
        fs::write(
            work_dir.join("tracked.log"),
            "tracked by git but ignored by rule",
        )
        .unwrap();
        let mut add_tracked = isolated_git_cmd(None, &paths.git_home);
        add_tracked
            .current_dir(&work_dir)
            .args(["add", "-f", "tracked.log"]);
        run_git_checked(add_tracked, "git add -f tracked.log").unwrap();

        fs::write(work_dir.join("a.tmp"), "from info/exclude").unwrap();
        fs::write(work_dir.join("info_only.txt"), "from info/exclude").unwrap();
        fs::write(
            work_dir.join("rescued_by_root.tmp"),
            "whitelisted by root .gitignore",
        )
        .unwrap();
        fs::write(work_dir.join("root_only.txt"), "anchored at root").unwrap();
        fs::write(
            work_dir.join("nested/root_only.txt"),
            "not anchored in nested",
        )
        .unwrap();

        // cache/ 只排除目錄，不排除同名檔案；但子目錄裡的 cache/ 目錄同樣排除。
        fs::write(work_dir.join("cache"), "regular file named cache").unwrap();
        fs::create_dir_all(work_dir.join("nested/cache")).unwrap();
        fs::write(work_dir.join("nested/cache/data"), "in excluded dir").unwrap();

        fs::create_dir_all(work_dir.join("gen/x/y")).unwrap();
        fs::write(work_dir.join("gen/out.bin"), "globstar zero").unwrap();
        fs::write(work_dir.join("gen/x/y/out.bin"), "globstar deep").unwrap();

        fs::write(work_dir.join("#hash.txt"), "escaped hash").unwrap();
        fs::write(work_dir.join("!bang.txt"), "escaped bang").unwrap();
        fs::write(work_dir.join("trail "), "escaped trailing space").unwrap();

        fs::create_dir_all(work_dir.join("blocked_dir")).unwrap();
        fs::write(work_dir.join("blocked_dir/keep.txt"), "parent excluded").unwrap();
        fs::create_dir_all(work_dir.join("partial")).unwrap();
        fs::write(work_dir.join("partial/keep.txt"), "rescued under partial/*").unwrap();
        fs::write(work_dir.join("partial/drop.txt"), "dropped under partial/*").unwrap();

        fs::write(work_dir.join("nested/local_only.txt"), "anchored in nested").unwrap();
        fs::write(
            work_dir.join("nested/deep/local_only.txt"),
            "deeper than nested anchor",
        )
        .unwrap();
        fs::write(work_dir.join("nested/nested_keep.log"), "rescued in nested").unwrap();
        fs::write(work_dir.join("nested/a.bak"), "ignored in nested").unwrap();
        fs::write(
            work_dir.join("root.bak"),
            "not affected by nested/.gitignore",
        )
        .unwrap();

        fs::write(work_dir.join("wl/allow.txt"), "allowed").unwrap();
        fs::write(work_dir.join("wl/deny.txt"), "denied").unwrap();

        let ident = probe_root_identity(&work_dir, None, "A").unwrap();
        let preview = preview_directory(&work_dir, &[], true, Limits::default()).unwrap();
        assert_eq!(preview.excluded, 0);
        assert!(preview.gitignore_excluded >= 10, "{preview:?}");
        assert_eq!(
            preview.gitignore_excluded_samples.len(),
            PREVIEW_GITIGNORE_SAMPLES
        );
        assert!(
            preview
                .gitignore_excluded_samples
                .windows(2)
                .all(|w| w[0] < w[1]),
            "示例路径应按字典序稳定排序：{:?}",
            preview.gitignore_excluded_samples
        );

        let snap = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &[],
            true,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        let head = snap.head.unwrap();
        let tree = list_tree_entries(&paths.shadow_git, &paths.git_home, &head).unwrap();

        // 應該被共享的檔案（含各層 .gitignore 本身）：
        for kept in [
            ".gitignore",
            "nested/.gitignore",
            "wl/.gitignore",
            "keep.log",
            "rescued_by_root.tmp",
            "nested/root_only.txt",
            "cache",
            "partial/keep.txt",
            "nested/deep/local_only.txt",
            "nested/nested_keep.log",
            "root.bak",
            "wl/allow.txt",
        ] {
            assert!(
                tree.contains_key(kept),
                "应包含 {kept}，实际键：{:?}",
                tree.keys().collect::<Vec<_>>()
            );
        }

        // 應該被排除的檔案：
        for ignored in [
            "app.log",
            "tracked.log",
            "a.tmp",
            "info_only.txt",
            "root_only.txt",
            "nested/cache/data",
            "gen/out.bin",
            "gen/x/y/out.bin",
            "#hash.txt",
            "!bang.txt",
            "trail ",
            "blocked_dir/keep.txt",
            "partial/drop.txt",
            "nested/local_only.txt",
            "nested/a.bak",
            "wl/deny.txt",
        ] {
            assert!(!tree.contains_key(ignored), "应排除 {ignored}");
        }

        // DiskGitignore 與掃描結果一致（供 pre-receive 使用）：
        let (root_fd, _) = open_root_identity(&work_dir, Some(ident), "A").unwrap();
        let mut disk = DiskGitignore::open(root_fd.as_fd(), true);
        assert!(disk.is_ignored_entry("", "app.log", "app.log", false));
        assert!(!disk.is_ignored_entry("", "keep.log", "keep.log", false));
        assert!(disk.is_ignored_entry("", "a.tmp", "a.tmp", false));
        assert!(!disk.is_ignored_entry("", "rescued_by_root.tmp", "rescued_by_root.tmp", false));
        assert!(!disk.is_ignored_entry(
            "nested",
            "nested/nested_keep.log",
            "nested_keep.log",
            false
        ));
        assert!(disk.is_ignored_entry("nested", "nested/local_only.txt", "local_only.txt", false));
        assert!(!disk.is_ignored_entry(
            "nested/deep",
            "nested/deep/local_only.txt",
            "local_only.txt",
            false
        ));
        assert!(disk.is_ignored_entry("", "blocked_dir", "blocked_dir", true));
        assert!(!disk.is_ignored_entry("wl", "wl/.gitignore", ".gitignore", false));
        // 驗證 macOS 目錄拼法回退路徑（NFD 磁碟目錄名對應 NFC 查詢）可正常編譯與開啟。
        let nfd_dir = work_dir.join("cafe\u{301}");
        fs::create_dir_all(&nfd_dir).unwrap();
        assert!(DiskGitignore::open_dir_native_fallback(root_fd.as_fd(), "café").is_some());
    }

    #[test]
    fn gitignore_off_custom_priority_and_no_global_or_parent_rules() {
        let (tmp, _data_dir, work_dir, paths, author) = setup_fixture();

        // 外層父目錄 .gitignore 與指向全域 core.excludesFile 的環境設定，皆不得生效。
        fs::write(tmp.path().join(".gitignore"), "parent_ignored.txt\n").unwrap();
        let global_ignore = tmp.path().join("global.ignore");
        fs::write(&global_ignore, "global_ignored.txt\n").unwrap();
        let global_cfg = tmp.path().join("gitconfig");
        fs::write(
            &global_cfg,
            format!("[core]\n\texcludesFile = {}\n", global_ignore.display()),
        )
        .unwrap();

        // 共享目錄內部規則：嘗試用 ! 把自訂規則與安全規則排除的檔案加回來（不得生效）。
        fs::write(
            work_dir.join(".gitignore"),
            "*.tmp\n!custom.secret\n!.gitmodules\n",
        )
        .unwrap();
        fs::write(work_dir.join("note.tmp"), "gi ignored").unwrap();
        fs::write(work_dir.join("custom.secret"), "custom excluded").unwrap();
        fs::write(work_dir.join(".gitmodules"), "safety excluded").unwrap();
        fs::write(work_dir.join("parent_ignored.txt"), "must stay").unwrap();
        fs::write(work_dir.join("global_ignored.txt"), "must stay").unwrap();

        let excludes = vec!["*.secret".into()];
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();

        // 1. 開關關閉：不讀 .gitignore，note.tmp 照常共享，gitignore_excluded 為 0。
        let prev_off = preview_directory(&work_dir, &excludes, false, Limits::default()).unwrap();
        assert_eq!(prev_off.excluded, 1); // custom.secret
        assert_eq!(prev_off.gitignore_excluded, 0);
        assert!(prev_off.gitignore_excluded_samples.is_empty());
        assert_eq!(prev_off.unsupported, 1); // .gitmodules
        assert_eq!(prev_off.files, 4); // .gitignore, note.tmp, parent_ignored.txt, global_ignored.txt

        // 2. 開關開啟：自訂規則與安全規則優先，.gitignore 的 ! 無法救回 custom.secret 或 .gitmodules；
        //    兩者數字分開計算；外層與全域規則不生效。
        let prev_on = preview_directory(&work_dir, &excludes, true, Limits::default()).unwrap();
        assert_eq!(prev_on.excluded, 1); // custom.secret
        assert_eq!(prev_on.gitignore_excluded, 1); // note.tmp
        assert_eq!(
            prev_on.gitignore_excluded_samples,
            vec!["note.tmp".to_string()]
        );
        assert_eq!(prev_on.unsupported, 1); // .gitmodules
        assert_eq!(prev_on.files, 3); // .gitignore, parent_ignored.txt, global_ignored.txt

        let snap = take_snapshot(
            Target::main("fixture", 1),
            &work_dir,
            ident,
            &excludes,
            true,
            &paths,
            &author,
            "A",
            Limits::default(),
        )
        .unwrap();
        let tree =
            list_tree_entries(&paths.shadow_git, &paths.git_home, &snap.head.unwrap()).unwrap();
        assert!(tree.contains_key("parent_ignored.txt"));
        assert!(tree.contains_key("global_ignored.txt"));
        assert!(tree.contains_key(".gitignore"));
        assert!(!tree.contains_key("note.tmp"));
        assert!(!tree.contains_key("custom.secret"));
        assert!(!tree.contains_key(".gitmodules"));

        // 符號連結的 .gitignore 絕不跟隨讀取。
        let outside_gi = tmp.path().join("outside.gi");
        fs::write(&outside_gi, "parent_ignored.txt\n").unwrap();
        fs::remove_file(work_dir.join(".gitignore")).unwrap();
        symlink(&outside_gi, work_dir.join(".gitignore")).unwrap();
        let prev_symlink = preview_directory(&work_dir, &[], true, Limits::default()).unwrap();
        assert_eq!(prev_symlink.gitignore_excluded, 0);
        assert_eq!(prev_symlink.unsupported, 2); // .gitmodules + symlink .gitignore
    }

    /// 背景檢查照快照的規則比對，但什麼都不寫：沒有新提交、沒有意圖檔、stat 快取與物件庫都不變。
    #[test]
    fn probe_compares_with_main_without_writing_anything() {
        let (_tmp, _data_dir, work_dir, paths, author) = setup_fixture();
        fs::write(work_dir.join("keep.txt"), "same\n").unwrap();
        fs::create_dir(work_dir.join("sub")).unwrap();
        fs::write(work_dir.join("sub/tool.sh"), "#!/bin/sh\n").unwrap();
        let excludes = vec!["*.tmp".to_string()];
        let ident = probe_root_identity(&work_dir, None, "A").unwrap();
        let snap = |paths: &SharePaths| {
            take_snapshot(
                Target::main("fixture", 1),
                &work_dir,
                ident,
                &excludes,
                false,
                paths,
                &author,
                "A",
                Limits::default(),
            )
            .unwrap()
        };
        let head = snap(&paths).head.unwrap();
        super::super::recover::snapshot_committed(&paths).unwrap();
        let check = || {
            probe(
                "main",
                &work_dir,
                ident,
                &excludes,
                false,
                &paths,
                "A",
                Limits::default(),
            )
            .unwrap()
        };
        let objects = || hash_dir_files(&paths.shadow_git.join("objects"));
        let (cache, stored) = (fs::read(&paths.stat_cache).unwrap(), objects());
        let untouched = |label: &str| {
            assert_eq!(
                read_head(&paths, "main").unwrap().as_deref(),
                Some(head.as_str()),
                "{label}"
            );
            assert!(!paths.snapshot_intent.exists(), "{label}");
            assert_eq!(fs::read(&paths.stat_cache).unwrap(), cache, "{label}");
            assert_eq!(objects(), stored, "{label}");
        };
        assert_eq!(check(), Some(false));

        // 加檔：路徑多了就是有改動。排除規則命中的檔不算。
        fs::write(work_dir.join("new.txt"), "added\n").unwrap();
        assert_eq!(check(), Some(true));
        untouched("加檔");
        fs::remove_file(work_dir.join("new.txt")).unwrap();
        fs::write(work_dir.join("scratch.tmp"), "excluded\n").unwrap();
        assert_eq!(check(), Some(false));
        untouched("刪檔與排除");

        // 大小不變、內容變了：照內容比對。改回原內容又沒有改動。
        fs::write(work_dir.join("keep.txt"), "diff\n").unwrap();
        assert_eq!(check(), Some(true));
        fs::write(work_dir.join("keep.txt"), "same\n").unwrap();
        assert_eq!(check(), Some(false));

        // 只改可執行位也是改動。
        fs::set_permissions(
            work_dir.join("sub/tool.sh"),
            fs::Permissions::from_mode(0o755),
        )
        .unwrap();
        assert_eq!(check(), Some(true));
        untouched("內容與可執行位");

        // 真的快照之後再比，又沒有改動。
        assert!(snap(&paths).changed);
        super::super::recover::snapshot_committed(&paths).unwrap();
        assert_eq!(check(), Some(false));
    }

    #[test]
    #[ignore = "在編譯機實體磁碟單獨量測小型共享與一萬檔首次快照的物件刷盤耗時"]
    fn benchmark_object_flush_overhead() {
        for (label, file_count, rounds) in [
            ("小型共享（10 檔）", 10usize, 7usize),
            ("一萬檔首次快照", 10_000usize, 5usize),
        ] {
            let src_tmp = tempfile::tempdir().unwrap();
            let work_dir = src_tmp.path().join("workspace");
            for i in 0..file_count {
                let dir = work_dir.join(format!("d{:02}", i % 100));
                fs::create_dir_all(&dir).unwrap();
                fs::write(
                    dir.join(format!("file_{i:05}.txt")),
                    format!("synthetic payload for file {i}\n"),
                )
                .unwrap();
            }
            let ident = probe_root_identity(&work_dir, None, "A").unwrap();
            let author = SnapshotAuthor {
                name: "BenchA".into(),
                backend_id: "bench-a".into(),
            };

            let run_once = |skip_flush: bool| -> f64 {
                let data_tmp = tempfile::tempdir().unwrap();
                let data_dir = data_tmp.path().join("data");
                let share_id = uuid::Uuid::new_v4().to_string();
                let paths = SharePaths::for_share(&data_dir, &share_id);
                paths.ensure_dirs(&data_dir).unwrap();
                init_shadow_repo(
                    "main",
                    &paths.shadow_git,
                    &paths.git_home,
                    &data_dir,
                    &share_id,
                    Path::new("/bin/true"),
                )
                .unwrap();
                SKIP_OBJECT_FLUSH.with(|v| v.set(skip_flush));
                let started = std::time::Instant::now();
                let out = take_snapshot(
                    Target::main(&share_id, 1),
                    &work_dir,
                    ident,
                    &[],
                    false,
                    &paths,
                    &author,
                    "A",
                    Limits::default(),
                )
                .unwrap();
                let elapsed_ms = started.elapsed().as_secs_f64() * 1000.0;
                SKIP_OBJECT_FLUSH.with(|v| v.set(false));
                assert_eq!(out.files, file_count as u64);
                elapsed_ms
            };

            // 預熱一次避免首次載入執行檔頁快取干擾。
            let _ = run_once(false);
            let mut without_ms = Vec::with_capacity(rounds);
            let mut with_ms = Vec::with_capacity(rounds);
            for _ in 0..rounds {
                without_ms.push(run_once(true));
                with_ms.push(run_once(false));
            }
            without_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
            with_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let med_without = without_ms[rounds / 2];
            let med_with = with_ms[rounds / 2];
            println!(
                "BENCH {label}: 未刷物件中位數={med_without:.2} ms ({without_ms:.1?}), 刷物件中位數={med_with:.2} ms ({with_ms:.1?}), 差值={:+.2} ms",
                med_with - med_without
            );
        }
    }
}
