//! 新增專案時的資料夾瀏覽與建議：只列出資料夾名稱，不讀取一般檔案內容；
//! 建議來自各 CLI 紀錄裡用過的工作目錄（照它們的紀錄外掛，見 `Harness::recent_cwds`），以及附近的 Git 倉庫。

use crate::{
    native::{modified_ms, Native},
    storage::Project,
};
use anyhow::{anyhow, bail, Result};
use serde::Serialize;
use std::{
    collections::{HashMap, HashSet},
    fs, io,
    path::{Component, Path, PathBuf},
    sync::Mutex,
    time::{Duration, Instant},
};

const LIST_LIMIT: usize = 500;
/// 新建資料夾名稱的位元組長度上限（POSIX 單一檔名上限）。
const NAME_BYTE_LIMIT: usize = 255;
/// 單一資料夾最多檢查的項目數，避免超大目錄拖慢請求。
const SCAN_LIMIT: usize = 20_000;
const RECENT_LIMIT: usize = 20;
const REPO_LIMIT: usize = 40;
const VISIT_LIMIT: usize = 2_000;
const REPO_DEPTH: usize = 2;
const CACHE: Duration = Duration::from_secs(30);
/// 家目錄下常見的程式碼資料夾。
const CODE_DIRS: [&str; 7] = [
    "code",
    "projects",
    "src",
    "workspace",
    "dev",
    "repos",
    "git",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Listing {
    pub path: String,
    pub parent: Option<String>,
    pub entries: Vec<Entry>,
    pub truncated: bool,
    /// 磁碟根目錄（只有 Windows 有）：瀏覽到哪一層都能切換到別的磁碟；舊用戶端不認得這一欄，照舊只在一個磁碟裡瀏覽。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub roots: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Entry {
    pub name: String,
    pub path: String,
    pub git: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Recent {
    pub path: String,
    pub name: String,
    pub source: &'static str,
    pub last_used: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Suggest {
    pub home: String,
    pub recent: Vec<Recent>,
    pub repos: Vec<Entry>,
}

/// 建議結果快取 30 秒；已登記的專案改變時重新計算。
#[derive(Default)]
pub struct Cache(Mutex<Option<(Instant, Vec<String>, Suggest)>>);

/// 建立新資料夾時的驗證與檔案系統錯誤（對應 HTTP 400／403／404）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MkdirError {
    BadRequest(String),
    Forbidden(String),
    NotFound(String),
}

impl std::fmt::Display for MkdirError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::BadRequest(msg) | Self::Forbidden(msg) | Self::NotFound(msg) => f.write_str(msg),
        }
    }
}

/// 展開 `~` 與 `~/...` 為指定家目錄，Windows 也接受 `~\...`。
pub fn expand_home(path: &str, home: Option<&Path>) -> Option<PathBuf> {
    expand_home_for(path, home, cfg!(windows))
}

fn expand_home_for(path: &str, home: Option<&Path>, windows: bool) -> Option<PathBuf> {
    let relative = if path == "~" {
        Some("")
    } else {
        path.strip_prefix("~/").or_else(|| {
            if windows {
                path.strip_prefix("~\\")
            } else {
                None
            }
        })
    };
    if let Some(relative) = relative {
        let home = home.filter(|h| h.is_absolute())?;
        if relative.is_empty() {
            return Some(home.to_path_buf());
        }
        if windows {
            // 同時接受 Git Bash 與 PowerShell 的分隔符，保留相對路徑的語意。
            Some(home.join(relative.replace('\\', "/")))
        } else {
            Some(home.join(relative))
        }
    } else {
        Some(PathBuf::from(path))
    }
}

/// 列出資料夾中的子資料夾（跟隨指向資料夾的符號連結），不分大小寫排序。
pub fn list(path: &str, hidden: bool) -> Result<Listing> {
    list_with_home(path, hidden, None)
}

fn canonicalize_dir(path: &Path) -> io::Result<PathBuf> {
    canonicalize_dir_with(path, |p| fs::canonicalize(p), |p| fs::metadata(p))
}

fn canonicalize_dir_with(
    path: &Path,
    canon_fn: impl Fn(&Path) -> io::Result<PathBuf>,
    meta_fn: impl Fn(&Path) -> io::Result<fs::Metadata>,
) -> io::Result<PathBuf> {
    match canon_fn(path) {
        Ok(dir) => Ok(dir),
        Err(err) if err.raw_os_error() == Some(crate::agents::ERROR_UNTRUSTED_MOUNT_POINT) => {
            let Some(resolved) = crate::agents::resolve_reparse_chain(path) else {
                return Err(err);
            };
            canon_fn(&resolved).or_else(|_| meta_fn(&resolved).map(|_| resolved))
        }
        Err(err) => Err(err),
    }
}

fn metadata_following(path: &Path) -> io::Result<fs::Metadata> {
    metadata_following_with(path, |p| fs::metadata(p))
}

fn metadata_following_with(
    path: &Path,
    meta_fn: impl Fn(&Path) -> io::Result<fs::Metadata>,
) -> io::Result<fs::Metadata> {
    match meta_fn(path) {
        Ok(meta) => Ok(meta),
        Err(err) if err.raw_os_error() == Some(crate::agents::ERROR_UNTRUSTED_MOUNT_POINT) => {
            let Some(resolved) = crate::agents::resolve_reparse_chain(path) else {
                return Err(err);
            };
            meta_fn(&resolved)
        }
        Err(err) => Err(err),
    }
}

/// 列出資料夾中的子資料夾（支援以 `home` 展開 `~` 或 `~/...`）。
pub fn list_with_home(path: &str, hidden: bool, home: Option<&Path>) -> Result<Listing> {
    let Some(expanded) = expand_home(path, home) else {
        bail!("无法读取用户目录");
    };
    if !expanded.is_absolute() {
        bail!("路径必须是绝对路径");
    };
    let directory = canonicalize_dir(&expanded).map_err(|_| anyhow!("找不到这个文件夹"))?;
    if !directory.is_dir() {
        bail!("这不是文件夹");
    }
    let entries = fs::read_dir(&directory).map_err(|_| anyhow!("无法读取这个文件夹"))?;
    let mut found = Vec::new();
    let mut truncated = false;
    for (index, entry) in entries.flatten().enumerate() {
        if index >= SCAN_LIMIT {
            truncated = true;
            break;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if (!hidden && name.starts_with('.')) || name == "node_modules" {
            continue;
        }
        let path = entry.path();
        if !is_directory(&entry) {
            continue;
        }
        found.push(Entry {
            git: has_git(&path),
            path: shown(&path),
            name,
        });
    }
    found.sort_by(|a, b| {
        a.name
            .to_lowercase()
            .cmp(&b.name.to_lowercase())
            .then_with(|| a.name.cmp(&b.name))
    });
    if found.len() > LIST_LIMIT {
        found.truncate(LIST_LIMIT);
        truncated = true;
    }
    Ok(Listing {
        parent: directory.parent().map(shown),
        path: shown(&directory),
        entries: found,
        truncated,
        roots: crate::system::drives()
            .iter()
            .map(|root| shown(root))
            .collect(),
    })
}

/// 回給頁面的路徑：Windows 的 canonicalize 帶著 `\\?\` 前綴（`\\?\D:\code`），去掉後才是使用者認得、
/// 其他接口（新建會話、共享文件夹）也收的寫法。
fn shown(path: &Path) -> String {
    crate::winpath::strip_verbatim(&path.to_string_lossy()).into_owned()
}

/// 在已存在的 `parent` 目錄下新建一層空資料夾（不做 `git init`、不遞迴建立多層、不覆寫既有項目），傳回新資料夾的正規化絕對路徑。
pub fn mkdir(
    parent: &str,
    name: &str,
    home: Option<&Path>,
) -> std::result::Result<String, MkdirError> {
    mkdir_with(parent, name, home, |target| fs::create_dir(target))
}

fn mkdir_with(
    parent: &str,
    name: &str,
    home: Option<&Path>,
    create_fn: impl FnOnce(&Path) -> io::Result<()>,
) -> std::result::Result<String, MkdirError> {
    if name.chars().all(|ch| ch == ' ') {
        return Err(MkdirError::BadRequest("请输入名称".into()));
    }
    if name.bytes().any(|b| b <= 0x1f || b == 0x7f) {
        return Err(MkdirError::BadRequest("名称不能包含控制字符".into()));
    }
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err(MkdirError::BadRequest("请输入名称".into()));
    }
    if trimmed.contains('/') {
        return Err(MkdirError::BadRequest("名称不能包含「/」".into()));
    }
    if trimmed == "." || trimmed == ".." {
        return Err(MkdirError::BadRequest("名称无效".into()));
    }
    if trimmed.starts_with('.') {
        return Err(MkdirError::BadRequest("名称不能以「.」开头".into()));
    }
    if trimmed.len() > NAME_BYTE_LIMIT {
        return Err(MkdirError::BadRequest("名称过长，请缩短后重试".into()));
    }
    let mut components = Path::new(trimmed).components();
    if !matches!(components.next(), Some(Component::Normal(_))) || components.next().is_some() {
        return Err(MkdirError::BadRequest("名称无效".into()));
    }

    // 上層路徑不修剪前後空白（資料夾名稱以空白結尾屬合法路徑），僅檢查全空白與 NUL，與 `list` 一致。
    if parent.trim().is_empty() {
        return Err(MkdirError::BadRequest("路径必须是绝对路径".into()));
    }
    if parent.contains('\0') {
        return Err(MkdirError::BadRequest("路径格式有误".into()));
    }
    let Some(parent_path) = expand_home(parent, home) else {
        return Err(MkdirError::BadRequest("无法读取用户目录".into()));
    };
    if !parent_path.is_absolute() {
        return Err(MkdirError::BadRequest("路径必须是绝对路径".into()));
    }

    let meta =
        metadata_following(&parent_path).map_err(|err| map_parent_io_error(&parent_path, &err))?;
    if !meta.is_dir() {
        return Err(MkdirError::BadRequest("上级路径不是文件夹".into()));
    }
    let parent_dir =
        canonicalize_dir(&parent_path).map_err(|err| map_parent_io_error(&parent_path, &err))?;
    if !parent_dir.is_dir() {
        return Err(MkdirError::BadRequest("上级路径不是文件夹".into()));
    }

    let target = parent_dir.join(trimmed);
    if let Err(err) = create_fn(&target) {
        return Err(map_create_io_error(&target, &err));
    }
    Ok(shown(&target))
}

fn map_parent_io_error(parent: &Path, err: &io::Error) -> MkdirError {
    match err.kind() {
        io::ErrorKind::NotFound => MkdirError::NotFound("上级目录不存在".into()),
        io::ErrorKind::PermissionDenied => MkdirError::Forbidden("无权限访问上级目录".into()),
        io::ErrorKind::NotADirectory => MkdirError::BadRequest("上级路径不是文件夹".into()),
        _ => match err.raw_os_error() {
            Some(code) if code == crate::agents::ERROR_UNTRUSTED_MOUNT_POINT => {
                MkdirError::Forbidden("系统安全策略限制访问此目录联结（错误 448）".into())
            }
            #[cfg(unix)]
            Some(libc::ELOOP) => MkdirError::BadRequest("上级路径存在循环链接".into()),
            #[cfg(unix)]
            Some(libc::ENAMETOOLONG) => MkdirError::BadRequest("路径过长".into()),
            _ => {
                crate::log_warn!("新建文件夹访问上级目录失败（{:?}）：{err}", parent);
                MkdirError::BadRequest("无法访问上级目录，请查看日志".into())
            }
        },
    }
}

fn map_create_io_error(target: &Path, err: &io::Error) -> MkdirError {
    match err.kind() {
        io::ErrorKind::AlreadyExists => {
            if metadata_following(target).is_ok_and(|meta| meta.is_dir()) {
                MkdirError::BadRequest("已存在同名文件夹".into())
            } else {
                MkdirError::BadRequest("已存在同名文件".into())
            }
        }
        io::ErrorKind::PermissionDenied => MkdirError::Forbidden("无权限在此创建文件夹".into()),
        io::ErrorKind::NotFound => MkdirError::NotFound("上级目录不存在".into()),
        io::ErrorKind::NotADirectory => MkdirError::BadRequest("上级路径不是文件夹".into()),
        io::ErrorKind::ReadOnlyFilesystem => {
            MkdirError::Forbidden("文件系统为只读，无法在此创建文件夹".into())
        }
        io::ErrorKind::StorageFull => MkdirError::BadRequest("磁盘空间不足，无法创建文件夹".into()),
        _ => match err.raw_os_error() {
            Some(code) if code == crate::agents::ERROR_UNTRUSTED_MOUNT_POINT => {
                MkdirError::Forbidden("系统安全策略限制访问此目录联结（错误 448）".into())
            }
            #[cfg(unix)]
            Some(libc::ELOOP) => MkdirError::BadRequest("上级路径存在循环链接".into()),
            #[cfg(unix)]
            Some(libc::ENAMETOOLONG) => MkdirError::BadRequest("路径过长".into()),
            #[cfg(unix)]
            Some(libc::EDQUOT) => MkdirError::BadRequest("磁盘配额已满，无法创建文件夹".into()),
            _ => {
                crate::log_warn!("新建文件夹失败（{:?}）：{err}", target);
                MkdirError::BadRequest("创建文件夹失败，请查看日志".into())
            }
        },
    }
}

/// 依快取取得建議。
pub fn suggest_cached(native: &Native, projects: &[Project]) -> Suggest {
    let key = projects
        .iter()
        .map(|project| project.path.clone())
        .collect::<Vec<_>>();
    if let Some((at, cached_key, suggest)) = native.suggest.0.lock().unwrap().as_ref() {
        if at.elapsed() < CACHE && *cached_key == key {
            return suggest.clone();
        }
    }
    let suggest = suggest(native, projects);
    *native.suggest.0.lock().unwrap() = Some((Instant::now(), key, suggest.clone()));
    suggest
}

/// 建議的專案資料夾：最近在 Claude Code 或 Codex 中使用過的目錄，以及附近的 Git 倉庫。
pub fn suggest(native: &Native, projects: &[Project]) -> Suggest {
    suggest_excluding(native, projects, &excluded(native.home.as_deref()))
}

fn suggest_excluding(native: &Native, projects: &[Project], excluded: &[PathBuf]) -> Suggest {
    let home = native.home.as_deref();
    let mut latest = HashMap::<String, Recent>::new();
    // 最近在各 CLI 裡用過的目錄：照它們的紀錄外掛找（見 `Harness::recent_cwds`）。
    let found = native.harnesses.all().flat_map(|harness| {
        let source = harness.id();
        harness
            .recent_cwds()
            .into_iter()
            .map(move |(path, last_used)| Recent {
                name: last_segment(&path),
                path,
                source,
                last_used,
            })
    });
    for recent in found {
        if !usable(&recent.path, excluded) {
            continue;
        }
        if latest
            .get(&recent.path)
            .is_none_or(|existing| recent.last_used > existing.last_used)
        {
            latest.insert(recent.path.clone(), recent);
        }
    }
    let mut recent = latest.into_values().collect::<Vec<_>>();
    recent.sort_by(|a, b| {
        b.last_used
            .cmp(&a.last_used)
            .then_with(|| a.path.cmp(&b.path))
    });
    recent.truncate(RECENT_LIMIT);
    let repos = repos(home, projects, &recent);
    Suggest {
        home: home.map_or_else(|| "/".into(), |home| home.to_string_lossy().into_owned()),
        recent,
        repos,
    }
}

/// 這些位置存放工具自己的工作資料或暫存檔，不是使用者的專案。
fn excluded(home: Option<&Path>) -> Vec<PathBuf> {
    let mut excluded = ["/tmp", "/var/tmp", "/proc"]
        .iter()
        .map(PathBuf::from)
        .collect::<Vec<_>>();
    if let Some(home) = home {
        excluded.push(home.join(".local").join("share"));
        excluded.push(home.join(".cache"));
    }
    excluded
}

fn usable(path: &str, excluded: &[PathBuf]) -> bool {
    let path = Path::new(path);
    path.is_absolute()
        && !excluded.iter().any(|prefix| path.starts_with(prefix))
        && metadata_following(path).is_ok_and(|meta| meta.is_dir())
}

/// 在專案與最近目錄的上層、以及家目錄附近找 Git 倉庫（深度 2）；已登記的專案不列入。
fn repos(home: Option<&Path>, projects: &[Project], recent: &[Recent]) -> Vec<Entry> {
    let registered = projects
        .iter()
        .map(|project| PathBuf::from(&project.path))
        .collect::<HashSet<_>>();
    let mut roots = projects
        .iter()
        .map(|project| project.path.as_str())
        .chain(recent.iter().map(|recent| recent.path.as_str()))
        .filter_map(|path| Path::new(path).parent().map(Path::to_path_buf))
        .collect::<Vec<_>>();
    if let Some(home) = home {
        roots.extend(CODE_DIRS.iter().map(|name| home.join(name)));
        roots.push(home.to_path_buf());
    }
    let mut unique = HashSet::new();
    roots.retain(|root| root.parent().is_some() && unique.insert(root.clone()));
    let mut scan = Scan {
        registered,
        seen: HashSet::new(),
        found: Vec::new(),
        visits: 0,
    };
    for root in roots {
        scan.directory(&root, 0);
    }
    let mut found = scan.found;
    found.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.path.cmp(&b.1.path)));
    found.into_iter().map(|(_, entry)| entry).collect()
}

struct Scan {
    registered: HashSet<PathBuf>,
    seen: HashSet<PathBuf>,
    /// （`.git` 的修改時間, 倉庫）；最近有提交的排前面。
    found: Vec<(u64, Entry)>,
    visits: usize,
}

impl Scan {
    fn directory(&mut self, directory: &Path, depth: usize) {
        if depth >= REPO_DEPTH {
            return;
        }
        let mut entries = fs::read_dir(directory)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|entry| {
                entry.file_name().to_str().is_some_and(|name| {
                    !name.starts_with('.') && name != "node_modules" && name != "target"
                }) && is_directory(entry)
            })
            .map(|entry| entry.path())
            .collect::<Vec<_>>();
        entries.sort();
        for path in entries {
            if self.visits >= VISIT_LIMIT || self.found.len() >= REPO_LIMIT {
                return;
            }
            self.visits += 1;
            if let Ok(git) = metadata_following(&path.join(".git")) {
                // 倉庫本身就是候選，不再往裡面找。
                if !self.registered.contains(&path) && self.seen.insert(path.clone()) {
                    let name = last_segment(&path.to_string_lossy());
                    self.found.push((
                        modified_ms(&git).unwrap_or(0),
                        Entry {
                            name,
                            path: path.to_string_lossy().into_owned(),
                            git: true,
                        },
                    ));
                }
                continue;
            }
            self.directory(&path, depth + 1);
        }
    }
}

fn is_directory(entry: &fs::DirEntry) -> bool {
    match entry.file_type() {
        Ok(kind) if kind.is_dir() => true,
        Ok(kind) if kind.is_symlink() => {
            metadata_following(&entry.path()).is_ok_and(|metadata| metadata.is_dir())
        }
        _ => false,
    }
}

fn has_git(path: &Path) -> bool {
    fs::symlink_metadata(path.join(".git")).is_ok()
}

fn last_segment(path: &str) -> String {
    Path::new(path)
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.to_string())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{fs::File, os::unix::fs::symlink, time::SystemTime};

    fn touch(path: &Path, seconds: u64) {
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(seconds))
            .unwrap();
    }

    #[test]
    fn expands_backslash_home_marker_only_on_windows() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(
            expand_home_for(r"~\work", Some(home.path()), true),
            Some(home.path().join("work"))
        );
        assert_eq!(
            expand_home_for(r"~\", Some(home.path()), true),
            Some(home.path().to_path_buf())
        );
        assert_eq!(expand_home_for(r"~\work", None, true), None);
        assert_eq!(
            expand_home_for(r"~\work\logs", Some(home.path()), true),
            Some(home.path().join("work").join("logs"))
        );
        for path in [r"~\work", r"~\work\logs", r"~\"] {
            for home in [Some(home.path()), None] {
                assert_eq!(
                    expand_home_for(path, home, false),
                    Some(PathBuf::from(path))
                );
                assert_eq!(
                    list_with_home(path, false, home).unwrap_err().to_string(),
                    "路径必须是绝对路径"
                );
            }
        }
    }

    #[test]
    fn list_shows_directories_only_sorted_with_git_flags() {
        let directory = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(directory.path()).unwrap();
        for name in [
            "beta",
            "Alpha",
            "gamma",
            ".hidden",
            "node_modules",
            "repo",
            "worktree",
        ] {
            fs::create_dir_all(root.join(name)).unwrap();
        }
        fs::create_dir_all(root.join("repo/.git")).unwrap();
        fs::write(root.join("worktree/.git"), "gitdir: /elsewhere").unwrap();
        fs::write(root.join("file.txt"), "x").unwrap();
        symlink(root.join("gamma"), root.join("linked")).unwrap();
        symlink(root.join("file.txt"), root.join("file-link")).unwrap();
        symlink(root.join("missing"), root.join("dangling")).unwrap();

        let listing = list(root.to_str().unwrap(), false).unwrap();
        assert_eq!(listing.path, root.to_str().unwrap());
        assert_eq!(
            listing.parent.as_deref(),
            root.parent().and_then(Path::to_str)
        );
        assert!(!listing.truncated);
        let entries = listing
            .entries
            .iter()
            .map(|entry| (entry.name.as_str(), entry.git))
            .collect::<Vec<_>>();
        assert_eq!(
            entries,
            [
                ("Alpha", false),
                ("beta", false),
                ("gamma", false),
                ("linked", false),
                ("repo", true),
                ("worktree", true)
            ]
        );
        assert_eq!(listing.entries[4].path, root.join("repo").to_str().unwrap());

        let hidden = list(&format!("{}/repo/..", root.display()), true).unwrap();
        assert_eq!(hidden.path, root.to_str().unwrap());
        assert_eq!(hidden.entries[0].name, ".hidden");
        assert!(hidden
            .entries
            .iter()
            .all(|entry| entry.name != "node_modules"));

        assert_eq!(list("/", false).unwrap().parent, None);
        // 沒有磁碟代號的系統不送 roots。
        assert!(listing.roots.is_empty());
        let error = |path: &str| list(path, false).unwrap_err().to_string();
        assert_eq!(error("relative/path"), "路径必须是绝对路径");
        assert_eq!(
            error(root.join("missing").to_str().unwrap()),
            "找不到这个文件夹"
        );
        assert_eq!(
            error(root.join("file.txt").to_str().unwrap()),
            "这不是文件夹"
        );

        // 模擬 Win32 錯誤 448：linked 穿越被擋時，由 resolve_reparse_chain 退回實體目錄 gamma。
        let linked = root.join("linked");
        let resolved_dir = canonicalize_dir_with(
            &linked,
            |p| {
                if p == linked {
                    Err(io::Error::from_raw_os_error(
                        crate::agents::ERROR_UNTRUSTED_MOUNT_POINT,
                    ))
                } else {
                    fs::canonicalize(p)
                }
            },
            |p| fs::metadata(p),
        )
        .unwrap();
        assert_eq!(resolved_dir, root.join("gamma"));
        let resolved_meta = metadata_following_with(&linked, |p| {
            if p == linked {
                Err(io::Error::from_raw_os_error(
                    crate::agents::ERROR_UNTRUSTED_MOUNT_POINT,
                ))
            } else {
                fs::metadata(p)
            }
        })
        .unwrap();
        assert!(resolved_meta.is_dir());
    }

    #[test]
    fn listing_paths_drop_the_windows_verbatim_prefix_and_omit_empty_roots() {
        assert_eq!(shown(Path::new(r"\\?\D:\code\site")), r"D:\code\site");
        assert_eq!(shown(Path::new(r"\\?\D:\")), r"D:\");
        assert_eq!(shown(Path::new(r"\\?\UNC\nas\share")), r"\\nas\share");
        assert_eq!(shown(Path::new("/home/me/code")), "/home/me/code");
        let listing = Listing {
            path: "/".into(),
            parent: None,
            entries: Vec::new(),
            truncated: false,
            roots: Vec::new(),
        };
        let json = serde_json::to_value(&listing).unwrap();
        assert!(json.get("roots").is_none(), "{json}");
        let json = serde_json::to_value(Listing {
            roots: vec![r"C:\".into(), r"D:\".into()],
            ..listing
        })
        .unwrap();
        assert_eq!(json["roots"], serde_json::json!([r"C:\", r"D:\"]));
    }

    #[test]
    fn list_truncates_large_directories() {
        let directory = tempfile::tempdir().unwrap();
        for index in 0..505 {
            fs::create_dir(directory.path().join(format!("d{index:03}"))).unwrap();
        }
        let listing = list(directory.path().to_str().unwrap(), false).unwrap();
        assert!(listing.truncated);
        assert_eq!(listing.entries.len(), LIST_LIMIT);
        assert_eq!(listing.entries[0].name, "d000");
        assert_eq!(listing.entries[LIST_LIMIT - 1].name, "d499");
    }

    #[test]
    fn suggest_collects_recent_directories_and_nearby_repositories() {
        let directory = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(directory.path()).unwrap();
        let home = root.join("home");
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home.clone()), None);
        let work = root.join("work");
        let alpha = work.join("alpha");
        let beta = work.join("beta");
        let gamma = root.join("elsewhere/gamma");
        let internal = home.join(".local/share/tool/chat");
        for path in [
            alpha.join(".git"),
            beta.clone(),
            gamma.clone(),
            internal.clone(),
            work.join("delta/.git"),
            work.join("group/epsilon/.git"),
            work.join("group/deep/nested/.git"),
            work.join("node_modules/pkg/.git"),
            work.join(".hidden/.git"),
            work.join("target/.git"),
            home.join("code/zeta/.git"),
        ] {
            fs::create_dir_all(path).unwrap();
        }
        // Claude Code：每個專案目錄取最新的逐字稿，從檔首找工作目錄。
        let claude = native.projects_dir();
        let write = |path: PathBuf, content: String, seconds: u64| {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, content).unwrap();
            touch(&path, seconds);
        };
        let line = |cwd: &Path| {
            format!(
                "{{\"type\":\"mode\"}}\n{}\n",
                serde_json::json!({"type":"user","cwd":cwd,"message":{"content":"x"}})
            )
        };
        write(
            claude.join("-work-alpha/old.jsonl"),
            line(&root.join("renamed")),
            1_000,
        );
        write(claude.join("-work-alpha/new.jsonl"), line(&alpha), 3_000);
        write(
            claude.join("-work-alpha/sub/agent.jsonl"),
            line(&beta),
            9_000,
        );
        write(
            claude.join("-tmp-x/a.jsonl"),
            line(Path::new("/tmp")),
            8_000,
        );
        write(claude.join("-internal/a.jsonl"), line(&internal), 8_000);
        write(
            claude.join("-gone/a.jsonl"),
            line(&root.join("gone")),
            8_000,
        );
        // Codex：sessions/YYYY/MM/DD/rollout-*.jsonl 的第一行是 session_meta。
        let rollout = |day: &str, name: &str, cwd: &Path, seconds: u64| {
            let meta = serde_json::json!({"type":"session_meta","payload":{"cwd":cwd,"base_instructions":"x"}});
            write(
                native
                    .codex_dir
                    .join("sessions/2026/01")
                    .join(day)
                    .join(name),
                format!("{meta}\n{{\"type\":\"event\"}}\n"),
                seconds,
            );
        };
        rollout("01", "rollout-2026-01-01T10-00-00-a.jsonl", &alpha, 1_000);
        rollout("02", "rollout-2026-01-02T10-00-00-b.jsonl", &beta, 2_000);
        rollout("03", "rollout-2026-01-03T10-00-00-c.jsonl", &gamma, 4_000);
        rollout("03", "notes.jsonl", &work, 5_000);
        let project = Project {
            id: "p".into(),
            name: "alpha".into(),
            path: alpha.to_string_lossy().into_owned(),
        };

        // 暫存目錄可能就在 /tmp 底下，因此以等價的排除清單驗證規則。
        let scratch = work.join("scratch");
        fs::create_dir_all(&scratch).unwrap();
        write(claude.join("-scratch/a.jsonl"), line(&scratch), 8_000);
        let mut rules = excluded(Some(&home));
        assert_eq!(
            rules,
            [
                PathBuf::from("/tmp"),
                PathBuf::from("/var/tmp"),
                PathBuf::from("/proc"),
                home.join(".local/share"),
                home.join(".cache")
            ]
        );
        rules.push(scratch.clone());
        let suggested = suggest_excluding(&native, std::slice::from_ref(&project), &rules);
        // 30 秒內重用結果；專案清單改變時重算。
        let first = suggest_cached(&native, std::slice::from_ref(&project));
        fs::create_dir_all(home.join("code/omega/.git")).unwrap();
        assert_eq!(
            suggest_cached(&native, std::slice::from_ref(&project)),
            first
        );
        assert!(suggest_cached(&native, &[])
            .repos
            .iter()
            .any(|repo| repo.name == "omega"));
    }

    #[test]
    fn mkdir_validates_parent_and_name_and_creates_single_empty_directory() {
        use std::os::unix::fs::PermissionsExt;

        let directory = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(directory.path()).unwrap();
        let home = root.join("home");
        fs::create_dir_all(home.join("workspace")).unwrap();
        symlink(home.join("workspace"), root.join("ws-link")).unwrap();
        symlink(root.join("missing-target"), root.join("dangling-parent")).unwrap();
        fs::write(root.join("plain.txt"), "keep-me").unwrap();

        // 1) 成功建立單層空資料夾（修剪前後空白、正規化 `..` 與符號連結、支援 `~` 展開、不做 git init）。
        let created = mkdir(
            &format!("{}/home/../ws-link", root.display()),
            "  my-new-app  ",
            Some(&home),
        )
        .unwrap();
        let expected = home.join("workspace/my-new-app");
        assert_eq!(created, expected.to_str().unwrap());
        assert!(expected.is_dir());
        assert!(!expected.join(".git").exists());
        assert_eq!(fs::read_dir(&expected).unwrap().count(), 0);

        let via_tilde = mkdir("~/workspace", "second-app", Some(&home)).unwrap();
        assert_eq!(
            via_tilde,
            home.join("workspace/second-app").to_str().unwrap()
        );
        let via_home_root = mkdir("~", "in-home", Some(&home)).unwrap();
        assert_eq!(via_home_root, home.join("in-home").to_str().unwrap());
        assert_eq!(
            list_with_home("~/workspace", false, Some(&home))
                .unwrap()
                .path,
            home.join("workspace").to_str().unwrap()
        );

        // 255 位元組名稱允許建立；256 位元組拒絕。
        let max_name = "a".repeat(255);
        assert!(mkdir(root.to_str().unwrap(), &max_name, None).is_ok());
        let too_long = "a".repeat(256);
        assert_eq!(
            mkdir(root.to_str().unwrap(), &too_long, None),
            Err(MkdirError::BadRequest("名称过长，请缩短后重试".into()))
        );

        // 反斜線在 Unix 上為合法單層字元，允許建立且不跳出上層。
        let backslash_dir = mkdir(root.to_str().unwrap(), r"back\slash", None).unwrap();
        assert_eq!(backslash_dir, root.join(r"back\slash").to_str().unwrap());
        assert!(root.join(r"back\slash").is_dir());

        // 上層資料夾名稱以空白結尾（旁邊同時存在不帶空白的同名資料夾）或包含換行時，不修剪 parent，精準建在指定上層內。
        let without_space = root.join("proj");
        let with_trailing_space = root.join("proj ");
        let with_newline = root.join("proj\nnext");
        fs::create_dir(&without_space).unwrap();
        fs::create_dir(&with_trailing_space).unwrap();
        fs::create_dir(&with_newline).unwrap();
        let in_space_parent = mkdir(with_trailing_space.to_str().unwrap(), "inside", None).unwrap();
        assert_eq!(
            in_space_parent,
            with_trailing_space.join("inside").to_str().unwrap()
        );
        assert!(with_trailing_space.join("inside").is_dir());
        assert!(!without_space.join("inside").exists());
        let in_newline_parent = mkdir(with_newline.to_str().unwrap(), "sub", None).unwrap();
        assert_eq!(
            in_newline_parent,
            with_newline.join("sub").to_str().unwrap()
        );

        // 2) 名稱驗證錯誤（空白、斜線、控制字元、`.`／`..`、點開頭）。
        let parent_str = root.to_str().unwrap();
        for blank in ["", "   ", "\u{3000}"] {
            assert_eq!(
                mkdir(parent_str, blank, None),
                Err(MkdirError::BadRequest("请输入名称".into()))
            );
        }
        for with_ctrl in [
            "\0",
            "bad\0name",
            "\t",
            "a\tb",
            "line1\nline2",
            "trailing\n",
            "cr\rname",
            "\x1b[31mred",
            "del\x7fchar",
        ] {
            assert_eq!(
                mkdir(parent_str, with_ctrl, None),
                Err(MkdirError::BadRequest("名称不能包含控制字符".into())),
                "control char case: {with_ctrl:?}"
            );
        }
        for with_slash in ["a/b", "/leading", "trailing/", "../escape"] {
            assert_eq!(
                mkdir(parent_str, with_slash, None),
                Err(MkdirError::BadRequest("名称不能包含「/」".into()))
            );
        }
        for dot_special in [".", ".."] {
            assert_eq!(
                mkdir(parent_str, dot_special, None),
                Err(MkdirError::BadRequest("名称无效".into()))
            );
        }
        for dot_hidden in [".hidden", ".git", "  .cfg  ", "..double"] {
            assert_eq!(
                mkdir(parent_str, dot_hidden, None),
                Err(MkdirError::BadRequest("名称不能以「.」开头".into())),
                "dot prefix case: {dot_hidden:?}"
            );
        }

        // 3) 上層路徑驗證錯誤。
        assert_eq!(
            mkdir("relative/dir", "ok", None),
            Err(MkdirError::BadRequest("路径必须是绝对路径".into()))
        );
        assert_eq!(
            mkdir("", "ok", None),
            Err(MkdirError::BadRequest("路径必须是绝对路径".into()))
        );
        assert_eq!(
            mkdir("~/workspace", "no-home", None),
            Err(MkdirError::BadRequest("无法读取用户目录".into()))
        );
        assert_eq!(
            mkdir(root.join("does-not-exist").to_str().unwrap(), "ok", None),
            Err(MkdirError::NotFound("上级目录不存在".into()))
        );
        assert_eq!(
            mkdir(root.join("dangling-parent").to_str().unwrap(), "ok", None),
            Err(MkdirError::NotFound("上级目录不存在".into()))
        );
        assert_eq!(
            mkdir(root.join("plain.txt").to_str().unwrap(), "ok", None),
            Err(MkdirError::BadRequest("上级路径不是文件夹".into()))
        );
        assert_eq!(
            mkdir(root.join("plain.txt/sub").to_str().unwrap(), "ok", None),
            Err(MkdirError::BadRequest("上级路径不是文件夹".into()))
        );

        // 4) 已存在同名資料夾或同名檔案時回報錯誤且不覆寫原內容。
        fs::write(expected.join("marker.txt"), "untouched").unwrap();
        assert_eq!(
            mkdir(home.join("workspace").to_str().unwrap(), "my-new-app", None),
            Err(MkdirError::BadRequest("已存在同名文件夹".into()))
        );
        assert_eq!(
            fs::read_to_string(expected.join("marker.txt")).unwrap(),
            "untouched"
        );

        assert_eq!(
            mkdir(parent_str, "plain.txt", None),
            Err(MkdirError::BadRequest("已存在同名文件".into()))
        );
        assert_eq!(
            fs::read_to_string(root.join("plain.txt")).unwrap(),
            "keep-me"
        );

        symlink(root.join("nowhere"), root.join("dangling-entry")).unwrap();
        assert_eq!(
            mkdir(parent_str, "dangling-entry", None),
            Err(MkdirError::BadRequest("已存在同名文件".into()))
        );

        symlink(home.join("workspace"), root.join("dir-link")).unwrap();
        assert_eq!(
            mkdir(parent_str, "dir-link", None),
            Err(MkdirError::BadRequest("已存在同名文件夹".into()))
        );
        assert!(fs::symlink_metadata(root.join("dir-link"))
            .unwrap()
            .file_type()
            .is_symlink());

        // 5) 權限不足與未預期 IO 錯誤：注入錯誤驗證 403 與不洩漏英文系統錯誤的 400 簡體中文訊息；
        //    非 root 時另以 0o555 唯讀目錄驗證真實檔案系統權限拒絕。
        assert_eq!(
            mkdir_with(parent_str, "unexpected-io", None, |_| {
                Err(io::Error::new(
                    io::ErrorKind::Other,
                    "raw english io failure",
                ))
            }),
            Err(MkdirError::BadRequest("创建文件夹失败，请查看日志".into()))
        );
        assert_eq!(
            mkdir_with(parent_str, "denied-dir", None, |_| {
                Err(io::Error::from(io::ErrorKind::PermissionDenied))
            }),
            Err(MkdirError::Forbidden("无权限在此创建文件夹".into()))
        );
        assert_eq!(
            mkdir_with(parent_str, "rofs-dir", None, |_| {
                Err(io::Error::from(io::ErrorKind::ReadOnlyFilesystem))
            }),
            Err(MkdirError::Forbidden(
                "文件系统为只读，无法在此创建文件夹".into()
            ))
        );
        if !crate::account::is_root() {
            let readonly = root.join("readonly");
            fs::create_dir(&readonly).unwrap();
            fs::set_permissions(&readonly, fs::Permissions::from_mode(0o555)).unwrap();
            let res = mkdir(readonly.to_str().unwrap(), "blocked", None);
            fs::set_permissions(&readonly, fs::Permissions::from_mode(0o755)).unwrap();
            assert_eq!(
                res,
                Err(MkdirError::Forbidden("无权限在此创建文件夹".into()))
            );
        }
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    #[test]
    fn windows_smoke_browsing_lists_drives_without_the_verbatim_prefix() {
        let system = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".into());
        let root = format!("{system}\\");
        let listing = list(&root, false).unwrap();
        assert!(listing.path.eq_ignore_ascii_case(&root), "{}", listing.path);
        assert_eq!(listing.parent, None);
        assert!(
            listing
                .roots
                .iter()
                .any(|drive| drive.eq_ignore_ascii_case(&root)),
            "{:?}",
            listing.roots
        );
        let windows = listing
            .entries
            .iter()
            .find(|entry| entry.name.eq_ignore_ascii_case("Windows"))
            .expect("系統磁碟有 Windows 資料夾");
        assert!(!windows.path.starts_with(r"\\?\"), "{}", windows.path);
        let inner = list(&windows.path, false).unwrap();
        assert!(!inner.path.starts_with(r"\\?\"), "{}", inner.path);
        assert!(
            inner
                .parent
                .as_deref()
                .is_some_and(|parent| parent.eq_ignore_ascii_case(&root)),
            "{:?}",
            inner.parent
        );
    }

    /// 第二個磁碟：用 `subst` 把暫存資料夾掛成一個沒用到的代號，磁碟清單要有它、也要能進去列出子資料夾。
    #[test]
    fn windows_smoke_a_second_drive_shows_up_and_can_be_browsed() {
        use std::process::Command;
        let taken = crate::system::drives();
        let Some(letter) = ('M'..='Y').rev().find(|letter| {
            !taken
                .iter()
                .any(|root| root.to_string_lossy().starts_with(*letter))
        }) else {
            return;
        };
        let directory = tempfile::tempdir().unwrap();
        fs::create_dir(directory.path().join("site")).unwrap();
        let drive = format!("{letter}:");
        let status = Command::new("subst")
            .arg(&drive)
            .arg(directory.path())
            .status()
            .unwrap();
        assert!(status.success());
        // 測試失敗也要拿掉這個代號。
        struct Unsubst(String);
        impl Drop for Unsubst {
            fn drop(&mut self) {
                let _ = Command::new("subst").arg(&self.0).arg("/D").status();
            }
        }
        let _unsubst = Unsubst(drive.clone());
        let root = format!("{drive}\\");
        let listing = list(&root, false).unwrap();
        assert!(
            listing
                .roots
                .iter()
                .any(|item| item.eq_ignore_ascii_case(&root)),
            "{:?}",
            listing.roots
        );
        assert_eq!(
            listing
                .entries
                .iter()
                .map(|entry| entry.name.as_str())
                .collect::<Vec<_>>(),
            ["site"]
        );
        assert!(!listing.path.starts_with(r"\\?\"), "{}", listing.path);
    }
}
