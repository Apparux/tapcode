//! 共享資料夾的描述符／句柄操作。Git 從不持有這些句柄，也不以這個目錄作為工作樹。

#[cfg(any(not(target_os = "linux"), windows))]
use super::shadow;
use super::{snapshot, PoolError};
use sha1::{Digest, Sha1};
use std::{
    collections::HashMap,
    fs::File,
    io::{self, Read, Write},
    path::Path,
};

#[cfg(windows)]
use super::win_fs::{self, WinChild, WinDir, WinFileStat};
#[cfg(unix)]
use rustix::fs::{self as fd, AtFlags, FileType, Mode, OFlags};
#[cfg(unix)]
use std::{
    ffi::{CStr, CString},
    os::{
        fd::{AsFd, BorrowedFd, OwnedFd},
        unix::fs::MetadataExt,
    },
};
#[cfg(windows)]
use std::{os::windows::io::AsRawHandle, path::PathBuf, sync::RwLock};

#[cfg(unix)]
const DIR: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
#[cfg(unix)]
const FILE: OFlags = OFlags::RDONLY
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

#[cfg(unix)]
pub(super) type FileStat = fd::Stat;
#[cfg(windows)]
pub(super) type FileStat = WinFileStat;

#[cfg(unix)]
pub(super) type FileMeta = std::fs::Metadata;
#[cfg(windows)]
pub(super) type FileMeta = WinFileStat;

#[cfg(unix)]
#[allow(dead_code)]
pub(super) type DirHandle = OwnedFd;
#[cfg(windows)]
#[allow(dead_code)]
pub(super) type DirHandle = WinDir;

pub(super) fn valid_component(part: &str) -> bool {
    !part.is_empty()
        && part != "."
        && part != ".."
        && !part.contains('/')
        && !part.eq_ignore_ascii_case(".git")
        && !part.eq_ignore_ascii_case(".gitmodules")
        && !part.to_ascii_lowercase().starts_with(".tap-pool-")
        && !part.chars().any(char::is_control)
}

pub(super) fn valid_path(path: &str) -> bool {
    path.split('/').all(valid_component)
}

pub(super) fn valid_oid(oid: &str) -> bool {
    oid.len() == 40
        && oid
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(super) fn io_error(what: &str, path: &str, error: impl std::fmt::Display) -> PoolError {
    PoolError::internal(format!("{what}：{path}（{error}）"))
}

fn changed(local: &str, path: &str) -> PoolError {
    PoolError::conflict(
        "file_changed",
        format!("「{local}」上的文件已变化：{path}，请拉取后再推送"),
    )
}

pub(super) fn split(path: &str) -> (&str, &str) {
    path.rsplit_once('/').unwrap_or(("", path))
}

#[cfg(unix)]
pub(super) fn mode(meta: &FileMeta) -> u32 {
    if meta.mode() & 0o100 != 0 {
        0o100755
    } else {
        0o100644
    }
}

#[cfg(unix)]
pub(super) fn meta_len(meta: &FileMeta) -> u64 {
    meta.len()
}

#[cfg(windows)]
pub(super) fn meta_len(meta: &FileMeta) -> u64 {
    meta.size
}

#[cfg(unix)]
pub(super) fn meta_nlink(meta: &FileMeta) -> u64 {
    meta.nlink()
}

#[cfg(windows)]
pub(super) fn meta_nlink(meta: &FileMeta) -> u64 {
    u64::from(meta.nlink)
}

#[cfg(unix)]
pub(super) fn stat_size(st: &FileStat) -> u64 {
    st.st_size.max(0) as u64
}

#[cfg(windows)]
pub(super) fn stat_size(st: &FileStat) -> u64 {
    st.size
}

#[cfg(unix)]
pub(super) fn stat_mtime_ms(st: &FileStat) -> i64 {
    (st.st_mtime as i64).saturating_mul(1000) + (st.st_mtime_nsec as i64 / 1_000_000)
}

#[cfg(windows)]
pub(super) fn stat_mtime_ms(st: &FileStat) -> i64 {
    st.mtime_sec
        .saturating_mul(1000)
        .saturating_add(i64::from(st.mtime_nsec) / 1_000_000)
}

#[cfg(unix)]
pub(super) fn stat_same_identity(a: &FileStat, b: &FileStat) -> bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

#[cfg(windows)]
pub(super) fn stat_same_identity(a: &FileStat, b: &FileStat) -> bool {
    a.dev == b.dev && a.ino == b.ino && a.ino_hi == b.ino_hi
}

#[cfg(unix)]
pub(super) fn stat_shape_json(st: &FileStat) -> serde_json::Value {
    serde_json::json!([
        "file",
        st.st_dev,
        st.st_ino,
        st.st_size,
        st.st_mode,
        st.st_mtime,
        st.st_mtime_nsec,
        st.st_ctime,
        st.st_ctime_nsec
    ])
}

#[cfg(windows)]
pub(super) fn stat_shape_json(st: &FileStat) -> serde_json::Value {
    serde_json::json!([
        "file",
        st.dev,
        st.ino,
        st.ino_hi,
        st.size,
        st.attributes,
        st.mtime_sec,
        st.mtime_nsec,
        st.ctime_sec,
        st.ctime_nsec
    ])
}

#[cfg(unix)]
pub(super) fn dir_shape_json(parent: &Parent, name: &str) -> Result<serde_json::Value, PoolError> {
    let info = stat(parent, name).map_err(PoolError::internal)?;
    Ok(info.map_or_else(
        || serde_json::json!(["missing"]),
        |st| {
            serde_json::json!([
                "directory",
                st.st_dev,
                st.st_ino,
                st.st_mtime,
                st.st_mtime_nsec,
                st.st_ctime,
                st.st_ctime_nsec
            ])
        },
    ))
}

#[cfg(windows)]
pub(super) fn dir_shape_json(parent: &Parent, name: &str) -> Result<serde_json::Value, PoolError> {
    match parent.dir.lookup_child(name).map_err(PoolError::internal)? {
        WinChild::Directory(st) => Ok(serde_json::json!([
            "directory",
            st.dev,
            st.ino,
            st.ino_hi,
            st.mtime_sec,
            st.mtime_nsec,
            st.ctime_sec,
            st.ctime_nsec
        ])),
        WinChild::Missing => Ok(serde_json::json!(["missing"])),
        _ => Ok(serde_json::json!(["other"])),
    }
}

/// 比對前後兩次 stat，包括可發現原地寫入與換檔的欄位。
#[cfg(unix)]
pub(super) fn same_version(a: &FileMeta, b: &FileMeta) -> bool {
    (
        a.dev(),
        a.ino(),
        a.len(),
        a.mode(),
        a.mtime(),
        a.mtime_nsec(),
        a.ctime(),
        a.ctime_nsec(),
    ) == (
        b.dev(),
        b.ino(),
        b.len(),
        b.mode(),
        b.mtime(),
        b.mtime_nsec(),
        b.ctime(),
        b.ctime_nsec(),
    )
}

#[cfg(windows)]
pub(super) fn same_version(a: &FileMeta, b: &FileMeta) -> bool {
    a == b
}

#[cfg(unix)]
pub(super) fn kind(st: &fd::Stat) -> FileType {
    FileType::from_raw_mode(st.st_mode as _)
}

#[cfg(unix)]
pub(super) fn directory(parent: impl AsFd, name: &str) -> rustix::io::Result<OwnedFd> {
    fd::openat(parent, name, DIR, Mode::empty())
}

#[cfg(windows)]
pub(super) fn directory(parent: &Parent, name: &str) -> io::Result<WinDir> {
    parent.dir.open_dir_writable(name)
}

#[cfg(unix)]
pub(super) fn stat(parent: impl AsFd, name: &str) -> rustix::io::Result<Option<fd::Stat>> {
    match fd::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(st) => Ok(Some(st)),
        Err(rustix::io::Errno::NOENT) => Ok(None),
        Err(err) => Err(err),
    }
}

#[cfg(windows)]
pub(super) enum EntryKind {
    Missing,
    Regular,
    Directory,
    Other,
}

#[cfg(windows)]
pub(super) fn entry_kind(parent: &Parent, name: &str) -> io::Result<EntryKind> {
    match parent.dir.lookup_child(name)? {
        WinChild::Missing => Ok(EntryKind::Missing),
        WinChild::File(_) => Ok(EntryKind::Regular),
        WinChild::Directory(_) => Ok(EntryKind::Directory),
        WinChild::Other => Ok(EntryKind::Other),
    }
}

#[cfg(unix)]
pub(super) fn open_regular(parent: impl AsFd, name: &str) -> rustix::io::Result<File> {
    if !stat(&parent, name)?.is_some_and(|st| kind(&st) == FileType::RegularFile) {
        return Err(rustix::io::Errno::INVAL);
    }
    let file = fd::openat(&parent, name, FILE, Mode::empty())?;
    if kind(&fd::fstat(&file)?) != FileType::RegularFile {
        return Err(rustix::io::Errno::INVAL);
    }
    Ok(file.into())
}

#[cfg(windows)]
pub(super) fn open_regular(parent: &WinDir, name: &str) -> io::Result<File> {
    parent.open_regular_read(name).map(|(file, _)| file)
}

/// 僅給掃描後的快照讀檔。上游已過濾路徑；這裡仍拒絕逃逸及不安全的段落。
#[cfg(unix)]
pub(super) fn open_scanned(root: &OwnedFd, path: &str) -> rustix::io::Result<File> {
    // 舊快照可能含 .gitmodules；唯讀不跟連結，接收檢查另外禁止該檔。
    if path
        .split('/')
        .any(|p| p.is_empty() || p == "." || p == ".." || p.contains('\0'))
    {
        return Err(rustix::io::Errno::INVAL);
    }
    let (parents, name) = split(path);
    let mut owned = None;
    for part in parents.split('/').filter(|part| !part.is_empty()) {
        owned = Some(directory(owned.as_ref().unwrap_or(root), part)?);
    }
    open_regular(owned.as_ref().unwrap_or(root), name)
}

pub(super) struct Root<'a> {
    path: &'a Path,
    pub identity: snapshot::RootIdentity,
    pub local: &'a str,
    #[cfg(unix)]
    fd: OwnedFd,
    #[cfg(windows)]
    dir: WinDir,
    #[cfg(windows)]
    modes_path: Option<PathBuf>,
    #[cfg(windows)]
    modes: RwLock<snapshot::ModeBaseline>,
}

pub(super) struct Parent {
    #[cfg(unix)]
    fd: OwnedFd,
    #[cfg(windows)]
    pub(super) dir: WinDir,
    pub name: String,
}

#[cfg(unix)]
impl AsFd for Parent {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}
#[cfg(unix)]
impl AsFd for Root<'_> {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}

#[cfg(windows)]
impl Parent {
    pub(super) fn dir(&self) -> &WinDir {
        &self.dir
    }
}

#[derive(Debug)]
pub(super) enum Lookup {
    Missing,
    Directory,
    File(FileStat),
    // 當檔案即將換成目錄，預檢可以辨識排程要刪掉的上層檔案；其他情況一律拒絕。
    FileParent(String),
}

impl<'a> Root<'a> {
    pub(super) fn open(
        path: &'a Path,
        identity: snapshot::RootIdentity,
        local: &'a str,
    ) -> Result<Self, PoolError> {
        Self::open_with_modes(path, identity, local, None)
    }

    pub(super) fn open_with_modes(
        path: &'a Path,
        identity: snapshot::RootIdentity,
        local: &'a str,
        modes_path: Option<&Path>,
    ) -> Result<Self, PoolError> {
        #[cfg(unix)]
        {
            let _ = modes_path;
            let (fd, _) = snapshot::open_root_identity(path, Some(identity), local)?;
            Ok(Self {
                path,
                identity,
                local,
                fd,
            })
        }
        #[cfg(windows)]
        {
            let (dir, _) = win_fs::open_root_writable(path, Some(identity), local)?;
            let baseline = modes_path
                .map(snapshot::ModeBaseline::load)
                .unwrap_or_default();
            Ok(Self {
                path,
                identity,
                local,
                dir,
                modes_path: modes_path.map(Path::to_path_buf),
                modes: RwLock::new(baseline),
            })
        }
    }

    #[cfg(windows)]
    pub(super) fn as_win_dir(&self) -> &WinDir {
        &self.dir
    }

    pub(super) fn check(&self) -> Result<(), PoolError> {
        #[cfg(unix)]
        {
            snapshot::open_root_identity(self.path, Some(self.identity), self.local).map(|_| ())
        }
        #[cfg(windows)]
        {
            let cur = self
                .dir
                .identity()
                .map_err(|_| PoolError::missing(self.local))?;
            if cur != self.identity {
                return Err(PoolError::missing(self.local));
            }
            win_fs::open_root_verified(self.path, Some(self.identity), self.local).map(|_| ())
        }
    }

    pub(super) fn changed(&self, path: &str) -> PoolError {
        changed(self.local, path)
    }

    /// 讀取單一檔案的有效 Git mode（Unix 取 fstat x 位，Windows 取 `<state>/modes.json` 基線）。
    pub(super) fn file_mode(&self, path: &str, meta: &FileMeta) -> u32 {
        #[cfg(unix)]
        {
            let _ = path;
            mode(meta)
        }
        #[cfg(windows)]
        {
            let _ = meta;
            if self.modes.read().unwrap().is_executable(path) {
                0o100755
            } else {
                0o100644
            }
        }
    }

    #[cfg(windows)]
    pub(super) fn record_mode(&self, path: &str, git_mode: Option<u32>) {
        let mut guard = self.modes.write().unwrap();
        match git_mode {
            Some(0o100755) => guard.set_executable(path, true),
            _ => guard.set_executable(path, false),
        }
    }

    #[cfg(windows)]
    pub(super) fn flush_modes(&self) -> Result<(), PoolError> {
        if let Some(ref p) = self.modes_path {
            let guard = self.modes.read().unwrap();
            guard.save(p)?;
        }
        Ok(())
    }

    fn not_dir(&self, path: &str) -> PoolError {
        PoolError::conflict(
            "file_changed",
            format!("「{}」上的路径不是目录：{path}", self.local),
        )
    }

    pub(super) fn lookup(&self, path: &str) -> Result<Lookup, PoolError> {
        if !valid_path(path) {
            return Err(self.changed(path));
        }
        let (parents, name) = split(path);
        #[cfg(unix)]
        {
            let mut owned = None;
            let mut size = 0;
            for part in parents.split('/').filter(|part| !part.is_empty()) {
                size += part.len();
                let here = owned.as_ref().unwrap_or(&self.fd);
                match directory(here, part) {
                    Ok(next) => owned = Some(next),
                    Err(rustix::io::Errno::NOENT) => return Ok(Lookup::Missing),
                    Err(rustix::io::Errno::NOTDIR | rustix::io::Errno::LOOP) => {
                        if stat(here, part)
                            .ok()
                            .flatten()
                            .is_some_and(|st| kind(&st) == FileType::RegularFile)
                        {
                            return Ok(Lookup::FileParent(path[..size].into()));
                        }
                        return Err(self.not_dir(path));
                    }
                    Err(err) => return Err(io_error("无法读取目录", path, err)),
                }
                size += 1;
            }
            match stat(owned.as_ref().unwrap_or(&self.fd), name)
                .map_err(|err| io_error("无法读取文件", path, err))?
            {
                None => Ok(Lookup::Missing),
                Some(st) if kind(&st) == FileType::Directory => Ok(Lookup::Directory),
                Some(st) if kind(&st) == FileType::RegularFile => Ok(Lookup::File(st)),
                Some(_) => Err(self.changed(path)),
            }
        }
        #[cfg(windows)]
        {
            let mut owned: Option<WinDir> = None;
            let mut size = 0;
            for part in parents.split('/').filter(|part| !part.is_empty()) {
                size += part.len();
                let here = owned.as_ref().unwrap_or(&self.dir);
                match here.lookup_child(part) {
                    Ok(WinChild::Missing) => return Ok(Lookup::Missing),
                    Ok(WinChild::File(_)) => return Ok(Lookup::FileParent(path[..size].into())),
                    Ok(WinChild::Directory(_)) => match here.open_dir_writable(part) {
                        Ok(next) => owned = Some(next),
                        Err(err) if err.kind() == io::ErrorKind::NotFound => {
                            return Ok(Lookup::Missing);
                        }
                        Err(_) => return Err(self.not_dir(path)),
                    },
                    Ok(WinChild::Other) => return Err(self.not_dir(path)),
                    Err(err) => return Err(io_error("无法读取目录", path, err)),
                }
                size += 1;
            }
            match owned
                .as_ref()
                .unwrap_or(&self.dir)
                .lookup_child(name)
                .map_err(|err| io_error("无法读取文件", path, err))?
            {
                WinChild::Missing => Ok(Lookup::Missing),
                WinChild::Directory(_) => Ok(Lookup::Directory),
                WinChild::File(st) => Ok(Lookup::File(st)),
                WinChild::Other => Err(self.changed(path)),
            }
        }
    }

    pub(super) fn parent(
        &self,
        path: &str,
        mut create: Option<&mut Durability>,
    ) -> Result<Parent, PoolError> {
        if !valid_path(path) {
            return Err(self.changed(path));
        }
        let (parents, name) = split(path);
        #[cfg(unix)]
        {
            let mut owned: Option<OwnedFd> = None;
            for part in parents.split('/').filter(|part| !part.is_empty()) {
                let parent = owned.as_ref().unwrap_or(&self.fd);
                let next = match directory(parent, part) {
                    Err(rustix::io::Errno::NOENT) if create.is_some() => {
                        match fd::mkdirat(parent, part, Mode::from_bits_truncate(0o777)) {
                            Ok(()) => create.as_deref_mut().unwrap().add_dir(parent)?,
                            Err(rustix::io::Errno::EXIST) => (),
                            Err(err) => return Err(io_error("无法创建目录", path, err)),
                        }
                        directory(parent, part)
                    }
                    other => other,
                };
                owned = Some(next.map_err(|_| self.not_dir(path))?);
            }
            let fd = match owned {
                Some(fd) => fd,
                None => self
                    .fd
                    .try_clone()
                    .map_err(|err| io_error("无法读取目录", path, err))?,
            };
            Ok(Parent {
                fd,
                name: name.into(),
            })
        }
        #[cfg(windows)]
        {
            let mut owned: Option<WinDir> = None;
            for part in parents.split('/').filter(|part| !part.is_empty()) {
                let parent = owned.as_ref().unwrap_or(&self.dir);
                let next = match parent.open_dir_writable(part) {
                    Ok(dir) => Ok(dir),
                    Err(err) if err.kind() == io::ErrorKind::NotFound && create.is_some() => {
                        match parent.create_dir_relative(part) {
                            Ok(dir) => {
                                create.as_deref_mut().unwrap().add_win_dir(parent)?;
                                Ok(dir)
                            }
                            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
                                parent.open_dir_writable(part)
                            }
                            Err(err) => return Err(io_error("无法创建目录", path, err)),
                        }
                    }
                    Err(err) => Err(err),
                };
                owned = Some(next.map_err(|_| self.not_dir(path))?);
            }
            let dir = match owned {
                Some(dir) => dir,
                None => self
                    .dir
                    .try_clone()
                    .map_err(|err| io_error("无法读取目录", path, err))?,
            };
            Ok(Parent {
                dir,
                name: name.into(),
            })
        }
    }
}

pub(super) fn same_parent_dir(a: &Parent, b: &Parent) -> io::Result<bool> {
    #[cfg(unix)]
    {
        let sa = fd::fstat(a)?;
        let sb = fd::fstat(b)?;
        Ok(sa.st_ino == sb.st_ino && sa.st_dev == sb.st_dev)
    }
    #[cfg(windows)]
    {
        Ok(a.dir.identity()? == b.dir.identity()?)
    }
}

/// 查詢已開啟檔案的 handle 中繼資料（Unix: `File::metadata`，Windows: `query_file_stat`）。
pub(super) fn file_meta(file: &File) -> io::Result<FileMeta> {
    #[cfg(unix)]
    {
        file.metadata()
    }
    #[cfg(windows)]
    {
        win_fs::query_file_stat(file.as_raw_handle())
    }
}

/// 以 Git blob 格式雜湊描述符／句柄，若附寫入端則同時複製；讀取不得超過原 stat 的大小。
pub(super) fn digest(
    file: &mut File,
    mut copy: Option<&mut dyn Write>,
) -> io::Result<(String, FileMeta)> {
    let before = file_meta(file)?;
    #[cfg(unix)]
    if !before.is_file() {
        return Err(io::Error::other("不是普通文件"));
    }
    let len = meta_len(&before);
    let mut sha = Sha1::new();
    sha.update(format!("blob {len}\0"));
    let mut read = file.take(len.saturating_add(1));
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = read.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > len {
            return Err(io::Error::other("读取期间文件已变化"));
        }
        sha.update(&buf[..n]);
        if let Some(target) = copy.as_mut() {
            target.write_all(&buf[..n])?;
        }
    }
    let after = file_meta(file)?;
    if total != len || !same_version(&before, &after) {
        return Err(io::Error::other("读取期间文件已变化"));
    }
    Ok((format!("{:x}", sha.finalize()), after))
}

#[cfg(unix)]
pub(super) fn new_file(parent: impl AsFd, name: &str) -> rustix::io::Result<File> {
    fd::openat(
        parent,
        name,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::from_bits_truncate(0o600),
    )
    .map(File::from)
}

#[cfg(windows)]
pub(super) fn new_file(parent: &WinDir, name: &str) -> io::Result<File> {
    win_fs::create_new_regular(parent, name)
}

/// 所有發布、移位與復原只用不覆蓋的原子改名。
#[cfg(unix)]
pub(super) fn move_exclusive(
    from: impl AsFd,
    old: &str,
    to: impl AsFd,
    new: &str,
) -> io::Result<()> {
    let old = CString::new(old)?;
    let new = CString::new(new)?;
    rename_exclusive(from.as_fd(), &old, to.as_fd(), &new)
}

#[cfg(windows)]
pub(super) fn move_exclusive(from: &WinDir, old: &str, to: &WinDir, new: &str) -> io::Result<()> {
    from.rename_child_exclusive(old, to, new)
}

#[cfg(unix)]
pub(super) fn unlink_file(parent: impl AsFd, name: &str) -> io::Result<()> {
    fd::unlinkat(parent, name, AtFlags::empty()).map_err(io::Error::from)
}

#[cfg(windows)]
pub(super) fn unlink_file(parent: &WinDir, name: &str) -> io::Result<()> {
    parent.unlink_regular(name)
}

#[cfg(unix)]
#[allow(dead_code)]
pub(super) fn rmdir_empty(parent: impl AsFd, name: &str) -> io::Result<()> {
    fd::unlinkat(parent, name, AtFlags::REMOVEDIR).map_err(io::Error::from)
}

#[cfg(windows)]
pub(super) fn rmdir_empty(parent: &WinDir, name: &str) -> io::Result<()> {
    parent.rmdir_empty(name)
}

#[cfg(unix)]
fn rename_exclusive(
    from: BorrowedFd<'_>,
    old: &CStr,
    to: BorrowedFd<'_>,
    new: &CStr,
) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    // SAFETY：兩個描述符與 NUL 結尾名稱都活到系統呼叫返回。
    #[cfg(target_os = "linux")]
    let result = unsafe {
        libc::renameat2(
            from.as_raw_fd(),
            old.as_ptr(),
            to.as_raw_fd(),
            new.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    #[cfg(target_os = "macos")]
    let result = unsafe {
        libc::renameatx_np(
            from.as_raw_fd(),
            old.as_ptr(),
            to.as_raw_fd(),
            new.as_ptr(),
            libc::RENAME_EXCL,
        )
    };
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (from, old, to, new);
        return Err(io::Error::from(io::ErrorKind::Unsupported));
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(target_os = "macos")]
fn darwin_fsync(file: &File) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    // 明確呼叫 fsync；Rust 的 sync_all 在 Darwin 可使用 F_FULLFSYNC。
    loop {
        // SAFETY：File 在呼叫期間保有有效描述符。
        if unsafe { libc::fsync(file.as_raw_fd()) } == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

/// Linux 按卷 syncfs；macOS 先 fsync 檔案及目錄再 F_FULLFSYNC；Windows 逐檔 FlushFileBuffers + 逐目錄 NtFlushBuffersFileEx(Flags=0)。
#[derive(Default)]
pub(super) struct Durability {
    #[cfg(unix)]
    dirs: HashMap<(u64, u64), File>,
    #[cfg(target_os = "macos")]
    files: HashMap<u64, File>,
    #[cfg(windows)]
    dirs: HashMap<(u64, u64, u64), WinDir>,
}

impl Durability {
    #[cfg(unix)]
    pub(super) fn add_dir(&mut self, dir: impl AsFd) -> Result<(), PoolError> {
        let st =
            fd::fstat(&dir).map_err(|err| PoolError::internal(format!("无法读取卷信息：{err}")))?;
        let key = (
            st.st_dev as u64,
            if cfg!(target_os = "linux") {
                0
            } else {
                st.st_ino as u64
            },
        );
        if let std::collections::hash_map::Entry::Vacant(slot) = self.dirs.entry(key) {
            slot.insert(File::from(dir.as_fd().try_clone_to_owned().map_err(
                |err| PoolError::internal(format!("无法记录待刷盘卷：{err}")),
            )?));
        }
        Ok(())
    }

    #[cfg(windows)]
    pub(super) fn add_win_dir(&mut self, dir: &WinDir) -> Result<(), PoolError> {
        let id = dir
            .identity()
            .map_err(|err| PoolError::internal(format!("无法读取卷信息：{err}")))?;
        let key = (id.dev, id.ino, id.ino_hi);
        if let std::collections::hash_map::Entry::Vacant(slot) = self.dirs.entry(key) {
            slot.insert(
                dir.try_clone()
                    .map_err(|err| PoolError::internal(format!("无法记录待刷盘目录：{err}")))?,
            );
        }
        Ok(())
    }

    pub(super) fn add_parent(&mut self, parent: &Parent) -> Result<(), PoolError> {
        #[cfg(unix)]
        {
            self.add_dir(parent)
        }
        #[cfg(windows)]
        {
            self.add_win_dir(&parent.dir)
        }
    }

    pub(super) fn add_path(&mut self, dir: &Path) -> Result<(), PoolError> {
        #[cfg(unix)]
        {
            self.add_dir(File::open(dir).map_err(PoolError::internal)?)
        }
        #[cfg(windows)]
        {
            let opened = win_fs::open_dir_writable_path(dir).map_err(PoolError::internal)?;
            self.add_win_dir(&opened)
        }
    }

    pub(super) fn file(&mut self, file: &File) -> Result<(), PoolError> {
        #[cfg(target_os = "macos")]
        {
            use std::os::unix::fs::MetadataExt;
            darwin_fsync(file)
                .map_err(|err| PoolError::internal(format!("文件刷盘失败：{err}")))?;
            let device = file.metadata().map_err(PoolError::internal)?.dev();
            if let std::collections::hash_map::Entry::Vacant(slot) = self.files.entry(device) {
                slot.insert(file.try_clone().map_err(PoolError::internal)?);
            }
        }
        #[cfg(windows)]
        {
            shadow::fsync_file(file)
                .map_err(|err| PoolError::internal(format!("文件刷盘失败：{err}")))?;
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
        shadow::fsync_file(file)
            .map_err(|err| PoolError::internal(format!("文件刷盘失败：{err}")))?;
        #[cfg(target_os = "linux")]
        let _ = file;
        Ok(())
    }

    pub(super) fn flush(&mut self) -> Result<(), PoolError> {
        let disk_error = |err| PoolError::internal(format!("共享文件夹刷盘失败：{err}"));
        #[cfg(target_os = "macos")]
        {
            let mut volumes: HashMap<u64, &File> =
                self.files.iter().map(|(&id, file)| (id, file)).collect();
            // 命名空間更新的 fsync 必須先於磁碟屏障；不能只刷檔案描述符。
            for (&(id, _), dir) in &self.dirs {
                darwin_fsync(dir).map_err(disk_error)?;
                volumes.entry(id).or_insert(dir);
            }
            for file in volumes.values() {
                shadow::full_sync(file).map_err(disk_error)?;
            }
            self.files.clear();
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        for dir in self.dirs.values() {
            #[cfg(target_os = "linux")]
            let result = {
                use std::os::fd::AsRawFd;
                // SAFETY：dir 仍持有此檔案系統的描述符。
                if unsafe { libc::syncfs(dir.as_raw_fd()) } == 0 {
                    Ok(())
                } else {
                    Err(io::Error::last_os_error())
                }
            };
            #[cfg(not(target_os = "linux"))]
            let result = shadow::fsync_file(dir);
            result.map_err(disk_error)?;
        }
        #[cfg(windows)]
        for dir in self.dirs.values() {
            win_fs::flush_dir_handle(dir.raw()).map_err(disk_error)?;
        }
        self.dirs.clear();
        Ok(())
    }
}

/// 持久化影子倉庫的 refs 與 objects 目錄（寫回 A 之前執行，確保斷電後不出現 A 已寫回而影子分支仍是舊值）。
pub(super) fn flush_shadow_repo(shadow_git: &Path) -> Result<(), PoolError> {
    let mut disk = Durability::default();
    disk.add_path(shadow_git)?;
    #[cfg(windows)]
    {
        for sub in ["refs", "refs/heads", "objects", "objects/pack"] {
            let p = shadow_git.join(sub);
            if p.is_dir() {
                disk.add_path(&p)?;
            }
        }
        let objects = shadow_git.join("objects");
        if let Ok(entries) = std::fs::read_dir(&objects) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                if let Some(s) = name.to_str() {
                    if s.len() == 2 && s.bytes().all(|b| b.is_ascii_hexdigit()) {
                        let p = entry.path();
                        if p.is_dir() {
                            let _ = disk.add_path(&p);
                        }
                    }
                }
            }
        }
    }
    disk.flush()
}

#[cfg(unix)]
pub(super) fn space_of_root(root: &Root<'_>) -> Result<(u64, u64), PoolError> {
    space(root)
}

#[cfg(windows)]
pub(super) fn space_of_root(root: &Root<'_>) -> Result<(u64, u64), PoolError> {
    win_fs::disk_space_of_path(root.path)
        .map_err(|err| PoolError::internal(format!("无法读取可用空间：{err}")))
}

#[cfg(unix)]
pub(super) fn space_of_path(path: &Path) -> Result<(u64, u64), PoolError> {
    space(File::open(path).map_err(PoolError::internal)?)
}

#[cfg(windows)]
pub(super) fn space_of_path(path: &Path) -> Result<(u64, u64), PoolError> {
    win_fs::disk_space_of_path(path)
        .map_err(|err| PoolError::internal(format!("无法读取可用空间：{err}")))
}

#[cfg(unix)]
pub(super) fn space(dir: impl AsFd) -> Result<(u64, u64), PoolError> {
    let st =
        fd::fstat(&dir).map_err(|err| PoolError::internal(format!("无法读取卷信息：{err}")))?;
    let vfs =
        fd::fstatvfs(dir).map_err(|err| PoolError::internal(format!("无法读取可用空间：{err}")))?;
    Ok((st.st_dev as u64, vfs.f_bavail.saturating_mul(vfs.f_frsize)))
}
