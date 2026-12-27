//! 整批前像檢查、獨立備份與寫回。除了 mkdirat/fchmod/rename/unlinkat，沒有任何寫入共享的路徑。
//!
//! 會動到來源檔案的入口都要求 [`Guard`]（已確認來源在事務的分支上），每個動檔的動作之前再核對一次；核對失敗就地停下，
//! 不回滾、不清理，已移開的版本與暫存檔都留著。

#[cfg(unix)]
use super::snapshot;
use super::{
    branch::Guard,
    journal::{Artifacts, Blob, Item, Journal},
    receive::{self, Blobs},
    shadow::{self, SharePaths},
    tree_io::{self as tree, Durability, FileMeta, FileStat, Lookup, Parent, Root},
    PoolError,
};
#[cfg(unix)]
use rustix::fs::{self as fd, AtFlags, FileType};
#[cfg(windows)]
use std::os::windows::io::AsRawHandle;
#[cfg(unix)]
use std::os::{
    fd::OwnedFd,
    unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, BufWriter, Write},
    path::Path,
    time::{Duration, Instant},
};

struct Plan<'a> {
    items: &'a [Item],
    exact: HashMap<&'a str, &'a Item>,
    deleted_fold: HashMap<String, &'a Item>,
    added_fold: HashMap<String, &'a Item>,
    to_dirs: HashSet<&'a str>,
}

impl<'a> Plan<'a> {
    fn new(items: &'a [Item]) -> Self {
        let mut plan = Self {
            items,
            exact: HashMap::new(),
            deleted_fold: HashMap::new(),
            added_fold: HashMap::new(),
            to_dirs: HashSet::new(),
        };
        for item in items {
            plan.exact.insert(&item.path, item);
            if item.after.is_none() {
                plan.deleted_fold
                    .insert(receive::folded_path(&item.path), item);
            }
            if item.before.is_none() {
                plan.added_fold
                    .insert(receive::folded_path(&item.path), item);
            }
            if item.after.is_some() {
                let mut parent = tree::split(&item.path).0;
                while !parent.is_empty() {
                    plan.to_dirs.insert(parent);
                    parent = tree::split(parent).0;
                }
            }
        }
        plan
    }

    fn deleting(&self, path: &str) -> bool {
        self.exact
            .get(path)
            .is_some_and(|item| item.after.is_none())
    }
    fn adding(&self, path: &str) -> bool {
        self.exact
            .get(path)
            .is_some_and(|item| item.before.is_none())
    }

    /// 只有排程移除的檔案造成的目錄換檔案才放行；空目錄、符號連結、排除的檔案和巢狀 .git 都不能清理。
    #[cfg(unix)]
    fn removable_dir(&self, dir: &OwnedFd, path: &str) -> Result<bool, PoolError> {
        let entries = snapshot::read_dir_entries(dir)?;
        if entries.is_empty() {
            return Ok(false);
        }
        for entry in entries {
            let Ok(name) = entry.to_str() else {
                return Ok(false);
            };
            if !tree::valid_component(name) {
                return Ok(false);
            }
            let next = format!("{path}/{name}");
            let st = tree::stat(dir, name).map_err(|e| tree::io_error("无法检查目录", &next, e))?;
            match st.as_ref().map(tree::kind) {
                Some(FileType::RegularFile) if self.deleting(&next) => (),
                Some(FileType::Directory) => {
                    let child = tree::directory(dir, name)
                        .map_err(|e| tree::io_error("无法检查目录", &next, e))?;
                    if !self.removable_dir(&child, &next)? {
                        return Ok(false);
                    }
                }
                _ => return Ok(false),
            }
        }
        Ok(true)
    }

    #[cfg(windows)]
    fn removable_dir(&self, dir: &super::win_fs::WinDir, path: &str) -> Result<bool, PoolError> {
        let entries = dir.read_entries()?;
        if entries.is_empty() {
            return Ok(false);
        }
        for entry in entries {
            let Some(name) = entry.name.as_deref() else {
                return Ok(false);
            };
            if entry.is_reparse() || !tree::valid_component(name) {
                return Ok(false);
            }
            let next = format!("{path}/{name}");
            if entry.is_dir() {
                let child = dir
                    .open_dir_writable(name)
                    .map_err(|e| tree::io_error("无法检查目录", &next, e))?;
                if !self.removable_dir(&child, &next)? {
                    return Ok(false);
                }
            } else if !self.deleting(&next) {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

fn open_at(parent: &Parent, name: &str, path: &str) -> Result<File, PoolError> {
    #[cfg(unix)]
    {
        tree::open_regular(parent, name)
            .map_err(|error| tree::io_error("无法读取普通文件", path, error))
    }
    #[cfg(windows)]
    {
        super::win_fs::retry_sharing_violation(path, || tree::open_regular(&parent.dir, name))
    }
}

#[cfg(target_os = "macos")]
fn native_name(parent: &Parent, path: &str) -> Result<Option<String>, PoolError> {
    use std::os::fd::AsFd;
    let dir = parent
        .as_fd()
        .try_clone_to_owned()
        .map_err(PoolError::internal)?;
    let names = snapshot::read_dir_entries(&dir)?;
    super::names::native_spelling(
        &parent.name,
        names.iter().filter_map(|name| name.to_str().ok()),
    )
    .map(|name| name.map(str::to_owned))
    .map_err(|()| {
        PoolError::conflict(
            "file_changed",
            format!("文件名冲突：{path} 有多个同名文件，仅字符写法不同"),
        )
    })
}

pub(super) fn remember_spellings(root: &Root<'_>, items: &mut [Item]) -> Result<(), PoolError> {
    #[cfg(target_os = "macos")]
    for item in items {
        let name = tree::split(&item.path).1;
        if item.before.is_some() && !name.is_ascii() {
            let parent = root.parent(&item.path, None)?;
            item.native_name = native_name(&parent, &item.path)?.filter(|actual| actual != name);
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (root, items);
    Ok(())
}

fn item_parent(
    root: &Root<'_>,
    item: &Item,
    create: Option<&mut Durability>,
) -> Result<Parent, PoolError> {
    let mut parent = root.parent(&item.path, create)?;
    if let Some(name) = &item.native_name {
        if !item.valid_spelling() {
            return Err(root.changed(&item.path));
        }
        #[cfg(target_os = "macos")]
        if native_name(&parent, &item.path)?.is_some_and(|actual| &actual != name) {
            return Err(root.changed(&item.path));
        }
        parent.name = name.clone();
    }
    Ok(parent)
}

fn check_file(
    root: &Root<'_>,
    parent: &Parent,
    name: &str,
    path: &str,
    blob: &Blob,
    copy: Option<&mut dyn Write>,
) -> Result<FileMeta, PoolError> {
    let mut file = open_at(parent, name, path).map_err(|err| {
        if err.code == "file_in_use" {
            err
        } else {
            root.changed(path)
        }
    })?;
    #[cfg(windows)]
    if super::win_fs::has_alternate_data_streams(file.as_raw_handle())
        .map_err(|err| tree::io_error("无法检查备用数据流", path, err))?
    {
        return Err(PoolError::conflict(
            "file_changed",
            format!("文件含未共享的备用数据流，无法安全写回：{path}"),
        ));
    }
    if tree::meta_len(&tree::file_meta(&file).map_err(PoolError::internal)?) != blob.bytes {
        return Err(root.changed(path));
    }
    let (digest, meta) =
        tree::digest(&mut file, copy).map_err(|err| tree::io_error("无法核对文件", path, err))?;
    let cur = open_at(parent, name, path)
        .and_then(|file| tree::file_meta(&file).map_err(PoolError::internal));
    if digest != blob.oid
        || root.file_mode(path, &meta) != blob.mode
        || !cur.is_ok_and(|cur| tree::same_version(&cur, &meta))
    {
        return Err(root.changed(path));
    }
    Ok(meta)
}

fn verify(root: &Root<'_>, path: &str, blob: &Blob) -> Result<FileMeta, PoolError> {
    let parent = root.parent(path, None)?;
    check_file(root, &parent, &parent.name, path, blob, None)
}

/// 分辨同一檔案系統上大小寫別名與兩個各自存在的硬連結。
fn alias(root: &Root<'_>, observed: &FileStat, path: &str, other: &str) -> bool {
    if path == other {
        return false;
    }
    let Ok(Lookup::File(st)) = root.lookup(other) else {
        return false;
    };
    if !tree::stat_same_identity(observed, &st) {
        return false;
    }
    // Linux 掛載的卷也可能不分大小寫；不能把兩個不同的硬連結當作同名。
    let same_unicode = super::names::same_spelling(path, other);
    match is_disk_spelling(root, path, !same_unicode) {
        Some(false) => true,
        // 倉庫一律 NFC，但舊檔實際已是推送指定的 NFD 時，舊路徑才是別名。
        Some(true) if same_unicode => is_disk_spelling(root, other, false) == Some(false),
        _ => false,
    }
}

fn is_disk_spelling(root: &Root<'_>, path: &str, canonical: bool) -> Option<bool> {
    let mut prefix = String::new();
    for part in path.split('/') {
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(part);
        let Ok(parent) = root.parent(&prefix, None) else {
            return None;
        };
        #[cfg(unix)]
        {
            let Ok(dir) = std::os::fd::AsFd::as_fd(&parent).try_clone_to_owned() else {
                return None;
            };
            match snapshot::read_dir_entries(&dir) {
                Ok(entries)
                    if !entries.iter().any(|name| {
                        name.as_bytes() == part.as_bytes()
                            || canonical
                                && name
                                    .to_str()
                                    .is_ok_and(|actual| super::names::same_spelling(actual, part))
                    }) =>
                {
                    return Some(false)
                }
                Ok(_) => (),
                Err(_) => return None,
            }
        }
        #[cfg(windows)]
        {
            let _ = canonical;
            match parent.dir.read_entries() {
                Ok(entries)
                    if !entries
                        .iter()
                        .any(|entry| entry.name.as_deref() == Some(part)) =>
                {
                    return Some(false);
                }
                Ok(_) => (),
                Err(_) => return None,
            }
        }
    }
    Some(true)
}

fn before(root: &Root<'_>, plan: &Plan<'_>, item: &Item) -> Result<(), PoolError> {
    if let Some(blob) = &item.before {
        verify(root, &item.path, blob)?;
        return Ok(());
    }
    match root.lookup(&item.path)? {
        Lookup::Missing => Ok(()),
        Lookup::FileParent(parent) if plan.deleting(&parent) => Ok(()),
        Lookup::Directory => {
            let parent = root.parent(&item.path, None)?;
            let dir = tree::directory(&parent, &parent.name)
                .map_err(|e| tree::io_error("无法检查目录", &item.path, e))?;
            if plan.removable_dir(&dir, &item.path)? {
                Ok(())
            } else {
                Err(root.changed(&item.path))
            }
        }
        Lookup::File(st)
            if plan
                .deleted_fold
                .get(&receive::folded_path(&item.path))
                .is_some_and(|old| alias(root, &st, &item.path, &old.path)) =>
        {
            Ok(())
        }
        _ => Err(root.changed(&item.path)),
    }
}

fn after(root: &Root<'_>, plan: &Plan<'_>, item: &Item) -> bool {
    if let Some(blob) = &item.after {
        return verify(root, &item.path, blob).is_ok();
    }
    match root.lookup(&item.path) {
        Ok(Lookup::Missing) => true,
        Ok(Lookup::Directory) => plan.to_dirs.contains(item.path.as_str()),
        Ok(Lookup::FileParent(parent)) => plan.adding(&parent),
        Ok(Lookup::File(st)) => plan
            .added_fold
            .get(&receive::folded_path(&item.path))
            .is_some_and(|new| {
                alias(root, &st, &item.path, &new.path)
                    && new
                        .after
                        .as_ref()
                        .is_some_and(|b| verify(root, &new.path, b).is_ok())
            }),
        _ => false,
    }
}

pub(super) fn check_batch(root: &Root<'_>, items: &[Item]) -> Result<(), PoolError> {
    root.check()?;
    let plan = Plan::new(items);
    for item in items {
        before(root, &plan, item)?;
    }
    Ok(())
}

fn space_needed(bytes: u64) -> u64 {
    bytes
        .saturating_add(bytes / 10)
        .saturating_add(64 * 1024 * 1024)
}

fn check_space(
    local: &str,
    (root_dev, root_bytes): (u64, u64),
    (data_dev, data_bytes): (u64, u64),
    work: u64,
    backup: u64,
) -> Result<(), PoolError> {
    if root_dev == data_dev && root_bytes <= space_needed(work.saturating_add(backup))
        || root_dev != data_dev
            && (root_bytes <= space_needed(work) || data_bytes <= space_needed(backup))
    {
        return Err(PoolError::conflict(
            "no_space",
            format!("「{local}」的磁盘空间不足"),
        ));
    }
    Ok(())
}

pub(super) fn preflight_space(
    root: &Root<'_>,
    artifacts: &Artifacts,
    items: &[Item],
) -> Result<(), PoolError> {
    let mut backup = 0u64;
    let mut work = 0u64;
    let mut deleted = 0u64;
    for item in items {
        if let Some(blob) = &item.before {
            let size = blob.bytes;
            backup = backup.saturating_add(size);
            if item.after.is_none() {
                deleted = deleted.saturating_add(size);
            }
        }
        if let Some(blob) = &item.after {
            work = work.saturating_add(blob.bytes);
        }
    }
    let shared = tree::space_of_root(root)?;
    let staging = tree::space_of_path(&artifacts.root)?;
    // 跨卷刪除（以及 Windows 私有 ACL 獨立副本隔離）要額外留好隔離副本的空間。
    if cfg!(windows) || staging.0 != shared.0 {
        backup = backup.saturating_add(deleted);
    }
    check_space(root.local, shared, staging, work, backup)
}

fn private_file(path: &Path, durable: &mut Durability) -> Result<File, PoolError> {
    let outside = path
        .parent()
        .ok_or_else(|| PoolError::internal("缺少写回事务目录"))?;
    // 路徑完全來自已核對的事務清單；只在資料目錄的私有事務區建立目錄。
    private_dirs(outside, durable)?;
    #[cfg(unix)]
    {
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .map_err(PoolError::internal)
    }
    #[cfg(windows)]
    {
        crate::system::access::private_file(path).map_err(PoolError::internal)
    }
}

pub(super) fn back_up(
    root: &Root<'_>,
    artifacts: &Artifacts,
    items: &[Item],
) -> Result<(), PoolError> {
    let mut durable = Durability::default();
    for item in items {
        if let Some(blob) = &item.before {
            let mut dest = private_file(&artifacts.backup(&item.path), &mut durable)?;
            let parent = root.parent(&item.path, None)?;
            check_file(
                root,
                &parent,
                &parent.name,
                &item.path,
                blob,
                Some(&mut dest),
            )?;
            durable.file(&dest)?;
        }
    }
    durable.flush()
}

#[cfg(test)]
fn name(j: &Journal, idx: usize, ext: &str) -> String {
    temp_name(&j.id, idx, ext)
}
fn temp_name(key: &str, idx: usize, ext: &str) -> String {
    format!(".tap-pool-{key}-{idx}.{ext}")
}

struct Progress {
    file: BufWriter<File>,
    n: usize,
    last_sync: Instant,
}
impl Progress {
    fn open(artifacts: &Artifacts) -> Result<Self, PoolError> {
        #[cfg(unix)]
        let file = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(artifacts.progress())
            .map_err(PoolError::internal)?;
        #[cfg(windows)]
        let file = {
            let p = artifacts.progress();
            if !p.exists() {
                let _ = crate::system::access::private_file(&p);
            }
            OpenOptions::new()
                .append(true)
                .open(&p)
                .map_err(PoolError::internal)?
        };
        Ok(Self {
            file: BufWriter::new(file),
            n: 0,
            last_sync: Instant::now(),
        })
    }
    fn done(&mut self, idx: usize) -> Result<(), PoolError> {
        writeln!(self.file, "{idx}").map_err(PoolError::internal)?;
        self.n += 1;
        if self.n >= 256 || self.last_sync.elapsed() >= Duration::from_secs(1) {
            self.flush()?;
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<(), PoolError> {
        self.file.flush().map_err(PoolError::internal)?;
        shadow::fsync_file(self.file.get_ref()).map_err(PoolError::internal)?;
        self.n = 0;
        self.last_sync = Instant::now();
        Ok(())
    }
}

fn same_parent(root: &Root<'_>, item: &Item, parent: &Parent) -> Result<(), PoolError> {
    root.check()?;
    let real = root.parent(&item.path, None)?;
    if !tree::same_parent_dir(parent, &real).map_err(PoolError::internal)? {
        return Err(root.changed(&item.path));
    }
    Ok(())
}

fn move_in_parent(
    parent: &Parent,
    old: &str,
    new: &str,
    path: &str,
    what: &str,
) -> Result<(), PoolError> {
    #[cfg(unix)]
    {
        tree::move_exclusive(parent, old, parent, new).map_err(|e| tree::io_error(what, path, e))
    }
    #[cfg(windows)]
    {
        let _ = what;
        super::win_fs::retry_sharing_violation(path, || {
            tree::move_exclusive(&parent.dir, old, &parent.dir, new)
        })
    }
}

fn unlink_in_parent(parent: &Parent, name: &str, path: &str, what: &str) -> Result<(), PoolError> {
    #[cfg(unix)]
    {
        tree::unlink_file(parent, name).map_err(|e| tree::io_error(what, path, e))
    }
    #[cfg(windows)]
    {
        let _ = what;
        super::win_fs::retry_sharing_violation(path, || tree::unlink_file(&parent.dir, name))
    }
}

fn capture(
    root: &Root<'_>,
    parent: &Parent,
    item: &Item,
    old: &str,
    before: &Blob,
) -> Result<FileMeta, PoolError> {
    same_parent(root, item, parent)?;
    check_file(root, parent, &parent.name, &item.path, before, None)?;
    move_in_parent(parent, &parent.name, old, &item.path, "无法保留原文件")?;
    // 核對的是已移位的檔案。若核對與改名之間被換掉，先嘗試放回，其次保留 .old。
    match check_file(root, parent, old, &item.path, before, None) {
        Ok(meta) => Ok(meta),
        Err(err) => {
            let _ = move_in_parent(parent, old, &parent.name, &item.path, "无法放回原文件");
            Err(err)
        }
    }
}

fn prune(
    root: &Root<'_>,
    path: &str,
    plan: &Plan<'_>,
    durable: &mut Durability,
) -> Result<(), PoolError> {
    let mut dir = tree::split(path).0;
    while !dir.is_empty() && !plan.to_dirs.contains(dir) {
        let parent = root.parent(dir, None)?;
        #[cfg(unix)]
        match fd::unlinkat(&parent, parent.name.as_str(), AtFlags::REMOVEDIR) {
            Ok(()) => durable.add_parent(&parent)?,
            Err(rustix::io::Errno::NOENT) => (),
            Err(rustix::io::Errno::NOTEMPTY | rustix::io::Errno::EXIST) => break,
            Err(e) => return Err(tree::io_error("无法移除空目录", dir, e)),
        }
        #[cfg(windows)]
        match tree::rmdir_empty(&parent.dir, &parent.name) {
            Ok(()) => durable.add_parent(&parent)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(e)
                if e.kind() == std::io::ErrorKind::DirectoryNotEmpty
                    || e.raw_os_error() == Some(145) =>
            {
                break
            }
            Err(e) => return Err(tree::io_error("无法移除空目录", dir, e)),
        }
        dir = tree::split(dir).0;
    }
    Ok(())
}

fn preserve(
    root: &Root<'_>,
    target: &Path,
    parent: &Parent,
    item: &Item,
    old: &str,
    durable: &mut Durability,
) -> Result<(), PoolError> {
    let expected = item.before.as_ref().expect("刪除有前像");
    let outside = target.parent().expect("隔離區父目錄");
    private_dirs(outside, durable)?;
    let name = target
        .file_name()
        .and_then(|n| n.to_str())
        .expect("已驗證相對路徑");
    #[cfg(unix)]
    {
        let dest = File::open(outside).map_err(PoolError::internal)?;
        if target.try_exists().map_err(PoolError::internal)? {
            // 跨卷隔離在另一輪已持久化，但斷電時來源尚未清掉。
            let mut copy = tree::open_regular(&dest, name).map_err(PoolError::internal)?;
            if tree::digest(&mut copy, None)
                .map_err(PoolError::internal)?
                .0
                != expected.oid
            {
                return Err(root.changed(&item.path));
            }
            shadow::fsync_file(&copy).map_err(PoolError::internal)?;
            shadow::fsync_dir(outside).map_err(PoolError::internal)?;
            check_file(root, parent, old, &item.path, expected, None)?;
            fd::unlinkat(parent, old, AtFlags::empty())
                .map_err(|e| tree::io_error("无法完成文件隔离", &item.path, e))?;
            return durable.add_parent(parent);
        }
        let captured = open_at(parent, old, &item.path)?
            .metadata()
            .map_err(PoolError::internal)?;
        let parked = if captured.nlink() > 1 {
            // 原 inode 還在其他名稱下，保存獨立副本，避免外部修改也改到隔離區。
            Err(std::io::Error::from_raw_os_error(libc::EXDEV))
        } else {
            tree::move_exclusive(parent, old, &dest, name)
        };
        match parked {
            Ok(()) => {
                let mut file = tree::open_regular(&dest, name).map_err(PoolError::internal)?;
                let (oid, meta) = tree::digest(&mut file, None).map_err(PoolError::internal)?;
                if oid != expected.oid || root.file_mode(&item.path, &meta) != expected.mode {
                    return Err(root.changed(&item.path));
                }
                durable.file(&file)?;
            }
            Err(error) if error.raw_os_error() == Some(libc::EXDEV) => {
                // 跨卷先寫私有暫存再原子發布，崩潰不會留下半份冒充隔離副本。
                let staged = format!(".tap-pool-{}.quarantine", uuid::Uuid::new_v4());
                let mut copy = tree::new_file(&dest, &staged).map_err(PoolError::internal)?;
                let result = (|| {
                    check_file(root, parent, old, &item.path, expected, Some(&mut copy))?;
                    shadow::fsync_file(&copy).map_err(PoolError::internal)?;
                    tree::move_exclusive(&dest, &staged, &dest, name)
                        .map_err(PoolError::internal)?;
                    shadow::fsync_dir(outside).map_err(PoolError::internal)?;
                    check_file(root, parent, old, &item.path, expected, None)?;
                    fd::unlinkat(parent, old, AtFlags::empty())
                        .map_err(|e| tree::io_error("无法完成文件隔离", &item.path, e))?;
                    Ok::<_, PoolError>(())
                })();
                if result.is_err() {
                    let _ = fd::unlinkat(&dest, staged.as_str(), AtFlags::empty());
                }
                result?;
            }
            Err(error) => return Err(tree::io_error("无法隔离文件", &item.path, error)),
        }
        durable.add_parent(parent)?;
        Ok(())
    }
    #[cfg(windows)]
    {
        // Windows 移入私有恢復區一律以目前使用者私有 ACL 建立獨立副本並刷盤後才刪除原名稱，
        // 避免把使用者目錄原本較寬鬆的 ACL 帶進恢復區。
        let dest = super::win_fs::open_dir_writable_path(outside).map_err(PoolError::internal)?;
        if target.try_exists().map_err(PoolError::internal)? {
            let mut copy = tree::open_regular(&dest, name).map_err(PoolError::internal)?;
            if tree::digest(&mut copy, None)
                .map_err(PoolError::internal)?
                .0
                != expected.oid
            {
                return Err(root.changed(&item.path));
            }
            shadow::fsync_file(&copy).map_err(PoolError::internal)?;
            shadow::fsync_dir(outside).map_err(PoolError::internal)?;
            drop(copy);
            check_file(root, parent, old, &item.path, expected, None)?;
            unlink_in_parent(parent, old, &item.path, "无法完成文件隔离")?;
            return durable.add_parent(parent);
        }
        let staged = format!(".tap-pool-{}.quarantine", uuid::Uuid::new_v4());
        let staged_path = outside.join(&staged);
        let result = (|| {
            let mut copy =
                crate::system::access::private_file(&staged_path).map_err(PoolError::internal)?;
            check_file(root, parent, old, &item.path, expected, Some(&mut copy))?;
            shadow::fsync_file(&copy).map_err(PoolError::internal)?;
            drop(copy);
            tree::move_exclusive(&dest, &staged, &dest, name).map_err(PoolError::internal)?;
            shadow::fsync_dir(outside).map_err(PoolError::internal)?;
            check_file(root, parent, old, &item.path, expected, None)?;
            unlink_in_parent(parent, old, &item.path, "无法完成文件隔离")?;
            Ok::<_, PoolError>(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&staged_path);
        }
        result?;
        durable.add_parent(parent)?;
        Ok(())
    }
}

fn private_dirs(outside: &Path, durable: &mut Durability) -> Result<(), PoolError> {
    let mut missing = Vec::new();
    let mut dir = outside;
    while !dir.exists() {
        missing.push(dir);
        dir = dir
            .parent()
            .ok_or_else(|| PoolError::internal("缺少写回事务目录"))?;
    }
    for dir in missing.into_iter().rev() {
        shadow::ensure_dir_0700(dir)?;
        durable.add_path(dir.parent().unwrap())?;
    }
    durable.add_path(outside)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Point {
    BeforeStage,
    BeforeReplace,
    OldMoved,
    AfterItem,
    BeforeFlush,
}

fn flush(
    durable: &mut Durability,
    hook: &mut impl FnMut(Point, usize) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    hook(Point::BeforeFlush, 0)?;
    durable.flush()
}

/// 只有恢復中的 APPLYING 可以跳過已是後像的項目；第一次應用必須先整批核對。
pub(super) fn apply(
    guard: &Guard,
    root: &Root<'_>,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &Journal,
    resume: bool,
    hook: impl FnMut(Point, usize) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    let mut blobs = Blobs::open(paths)?;
    apply_using(
        guard,
        root,
        artifacts,
        &j.id,
        &j.items,
        resume,
        None,
        |_, blob, dest| blobs.copy(&blob.oid, dest),
        hook,
    )
}

/// 共用指令式寫回；解衝突只換上計畫、blob 來源及需要留存原檔的位置。
#[allow(clippy::too_many_arguments)]
pub(super) fn apply_using(
    guard: &Guard,
    root: &Root<'_>,
    artifacts: &Artifacts,
    key: &str,
    items: &[Item],
    resume: bool,
    replaced: Option<&Path>,
    mut copy: impl FnMut(&Item, &Blob, &mut File) -> Result<(), PoolError>,
    mut hook: impl FnMut(Point, usize) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    // 每個檢查點之後就是動檔的動作：先確認鎖與分支都還在。
    let mut hook = |point, i| {
        hook(point, i)?;
        guard.check()
    };
    let plan = Plan::new(items);
    let mut durable = Durability::default();
    let mut log = Progress::open(artifacts)?;
    let regular_mode = new_regular_mode(artifacts)?;
    let mut edits = Vec::new();
    // 先完成刪除、清理因刪除而空的目錄。A 檔變目錄時，新增的父目錄此時才可以安全建立。
    for (i, item) in plan.items.iter().enumerate() {
        if resume && after(root, &plan, item) {
            continue;
        }
        if item.after.is_some() {
            edits.push(i);
            continue;
        }
        let old = temp_name(key, i, "old");
        let parent = item_parent(root, item, None)?;
        hook(Point::BeforeReplace, i)?;
        capture(root, &parent, item, &old, item.before.as_ref().unwrap())?;
        hook(Point::OldMoved, i)?;
        let saved = replaced.map_or_else(
            || artifacts.quarantine(&item.path),
            |dir| dir.join(&item.path),
        );
        preserve(root, &saved, &parent, item, &old, &mut durable)?;
        #[cfg(windows)]
        root.record_mode(&item.path, None);
        prune(root, &item.path, &plan, &mut durable)?;
        log.done(i)?;
        hook(Point::AfterItem, i)?;
    }
    #[cfg(windows)]
    root.flush_modes()?;
    flush(&mut durable, &mut hook)?;

    // 每項先寫同目錄的 .new，在發布前批次刷盤。只改 mode 的獨立 inode 仍用 fchmod（Windows 更新 modes.json）。
    let mut staged = Vec::new();
    for i in edits {
        let item = &plan.items[i];
        let after = item.after.as_ref().unwrap();
        let before = item.before.as_ref();
        // 建立上級目錄也是寫入，核對要在它之前。
        hook(Point::BeforeStage, i)?;
        let parent = item_parent(root, item, Some(&mut durable))?;
        same_parent(root, item, &parent)?;
        let prior = replaced.map(|dir| dir.join(&item.path));
        #[cfg(unix)]
        let missing_now = tree::stat(&parent, &parent.name)
            .map_err(PoolError::internal)?
            .is_none();
        #[cfg(windows)]
        let missing_now = matches!(
            tree::entry_kind(&parent, &parent.name).map_err(PoolError::internal)?,
            tree::EntryKind::Missing
        );
        let detached = if resume && missing_now {
            prior
                .as_ref()
                .zip(before)
                .and_then(|(path, blob)| saved_meta(path, blob).ok())
        } else {
            None
        };
        let old_meta = match before {
            Some(_) if detached.is_some() => detached.clone(),
            Some(blob) => Some(check_file(
                root,
                &parent,
                &parent.name,
                &item.path,
                blob,
                None,
            )?),
            None => {
                if !missing_now {
                    return Err(root.changed(&item.path));
                }
                #[cfg(windows)]
                if parent.dir.conflicts_with_short_name(&parent.name)? {
                    return Err(root.changed(&item.path));
                }
                None
            }
        };
        let mode_only = replaced.is_none()
            && before.is_some_and(|b| b.oid == after.oid)
            && (cfg!(windows) || old_meta.as_ref().is_some_and(|m| tree::meta_nlink(m) == 1));
        if mode_only {
            staged.push((i, None, false));
            continue;
        }
        let temp = temp_name(key, i, "new");
        #[cfg(unix)]
        let mut file = tree::new_file(&parent, &temp)
            .map_err(|e| tree::io_error("无法创建写回临时文件", &item.path, e))?;
        #[cfg(windows)]
        let mut file = tree::new_file(&parent.dir, &temp)
            .map_err(|e| tree::io_error("无法创建写回临时文件", &item.path, e))?;
        copy(item, after, &mut file)?;
        #[cfg(unix)]
        set_mode(
            &file,
            old_meta.as_ref().map_or(regular_mode, |m| m.mode()),
            after.mode,
        )?;
        #[cfg(windows)]
        {
            let _ = regular_mode;
            if old_meta.is_some() && !detached.is_some() {
                parent
                    .dir
                    .copy_dacl_from_child(&parent.name, &file)
                    .map_err(|e| tree::io_error("无法保留原文件权限", &item.path, e))?;
            }
        }
        durable.file(&file)?;
        durable.add_parent(&parent)?;
        staged.push((
            i,
            Some(tree::file_meta(&file).map_err(PoolError::internal)?),
            detached.is_some(),
        ));
    }
    flush(&mut durable, &mut hook)?;

    let mut retained = Vec::new();
    for (i, staged_meta, detached) in staged {
        let item = &plan.items[i];
        let parent = item_parent(root, item, None)?;
        let after = item.after.as_ref().unwrap();
        hook(Point::BeforeReplace, i)?;
        same_parent(root, item, &parent)?;
        if let Some(staged_meta) = staged_meta {
            let temp = temp_name(key, i, "new");
            {
                let temp_file = open_at(&parent, &temp, &item.path)?;
                if !tree::same_version(
                    &staged_meta,
                    &tree::file_meta(&temp_file).map_err(PoolError::internal)?,
                ) {
                    return Err(root.changed(&item.path));
                }
                if let Some(before) = item.before.as_ref().filter(|_| !detached) {
                    let old = temp_name(key, i, "old");
                    let meta = capture(root, &parent, item, &old, before)?;
                    hook(Point::OldMoved, i)?;
                    #[cfg(unix)]
                    {
                        set_mode(&temp_file, meta.mode(), after.mode)?;
                        durable.file(&temp_file)?;
                    }
                    #[cfg(windows)]
                    let _ = meta;
                    if let Some(dir) = replaced {
                        preserve(
                            root,
                            &dir.join(&item.path),
                            &parent,
                            item,
                            &old,
                            &mut durable,
                        )?;
                        // 在發布 B 的版本前必須確定 A 被移走的版本已持久化。
                        durable.flush()?;
                    } else {
                        retained.push(i);
                    }
                }
            }
            same_parent(root, item, &parent)?;
            move_in_parent(&parent, &temp, &parent.name, &item.path, "无法发布写回文件")?;
            #[cfg(windows)]
            root.record_mode(&item.path, Some(after.mode));
        } else {
            let before = item.before.as_ref().unwrap();
            let checked = check_file(root, &parent, &parent.name, &item.path, before, None)?;
            #[cfg(unix)]
            {
                let file = open_at(&parent, &parent.name, &item.path)?;
                let meta = file.metadata().map_err(PoolError::internal)?;
                if meta.nlink() != 1 || !tree::same_version(&checked, &meta) {
                    return Err(root.changed(&item.path));
                }
                set_mode(&file, meta.mode(), after.mode)?;
                durable.file(&file)?;
            }
            #[cfg(windows)]
            {
                let _ = checked;
                root.record_mode(&item.path, Some(after.mode));
            }
        }
        durable.add_parent(&parent)?;
        log.done(i)?;
        hook(Point::AfterItem, i)?;
    }
    #[cfg(windows)]
    root.flush_modes()?;
    flush(&mut durable, &mut hook)?;

    root.check()?;
    for item in items {
        if !after(root, &plan, item) {
            return Err(root.changed(&item.path));
        }
    }
    // 後像持久化並複核後才可刪 .old；刪前仍要核對獨立備份與 .old。
    for i in retained {
        let item = &plan.items[i];
        let parent = item_parent(root, item, None)?;
        let old = temp_name(key, i, "old");
        confirm_old(root, artifacts, &parent, &old, item)?;
        guard.check()?;
        unlink_in_parent(&parent, &old, &item.path, "无法清理旧版本临时文件")?;
        durable.add_parent(&parent)?;
    }
    flush(&mut durable, &mut hook)?;
    log.flush()
}

// 不改程序共用 umask。用私有的探測檔取得本次新增普通檔案的基礎權限。
#[cfg(unix)]
fn new_regular_mode(artifacts: &Artifacts) -> Result<u32, PoolError> {
    let probe = artifacts
        .root
        .join(format!(".mode-{}", uuid::Uuid::new_v4()));
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o666)
        .open(&probe)
        .map_err(PoolError::internal)?;
    let mode = file
        .metadata()
        .map(|m| m.mode())
        .map_err(PoolError::internal);
    fs::remove_file(probe).map_err(PoolError::internal)?;
    mode
}

#[cfg(windows)]
fn new_regular_mode(_artifacts: &Artifacts) -> Result<u32, PoolError> {
    Ok(0o644)
}

#[cfg(unix)]
fn set_mode(file: &File, original: u32, git_mode: u32) -> Result<(), PoolError> {
    // 不把 setuid/setgid 傳給 B 提供的新內容；新增檔案的普通權限照 umask。
    let plain = original & 0o777;
    let mode = if git_mode == 0o100755 {
        plain | 0o100
    } else {
        plain & !0o111
    };
    // 經 std 的 fchmod：權限位元在每個 Unix 都是 u32（rustix 的 Mode 跟著平台的 mode_t，macOS 是 u16）。
    file.set_permissions(fs::Permissions::from_mode(mode))
        .map_err(PoolError::internal)
}

fn saved_meta(path: &Path, blob: &Blob) -> Result<FileMeta, PoolError> {
    let mut file = File::open(path).map_err(PoolError::internal)?;
    let (oid, meta) = tree::digest(&mut file, None).map_err(PoolError::internal)?;
    if oid == blob.oid {
        Ok(meta)
    } else {
        Err(PoolError::internal("恢复文件与原记录不一致"))
    }
}

pub(super) fn copy_backup(
    artifacts: &Artifacts,
    item: &Item,
    blob: &Blob,
    dest: &mut dyn Write,
) -> Result<(), PoolError> {
    let mut file = File::open(artifacts.backup(&item.path)).map_err(PoolError::internal)?;
    let (oid, _) = tree::digest(&mut file, Some(dest)).map_err(PoolError::internal)?;
    if oid == blob.oid {
        Ok(())
    } else {
        Err(PoolError::internal("备份内容与原记录不一致"))
    }
}

pub(super) fn progress_indices(
    artifacts: &Artifacts,
    max: usize,
) -> Result<HashSet<usize>, PoolError> {
    let file = match File::open(artifacts.progress()) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(HashSet::new()),
        Err(e) => return Err(PoolError::internal(e)),
    };
    let mut indices = HashSet::new();
    for line in BufReader::new(file).lines() {
        if let Some(idx) = line
            .map_err(PoolError::internal)?
            .parse::<usize>()
            .ok()
            .filter(|&idx| idx < max)
        {
            indices.insert(idx);
        }
    }
    Ok(indices)
}

pub(super) fn after_paths(root: &Root<'_>, items: &[Item]) -> HashSet<String> {
    let plan = Plan::new(items);
    items
        .iter()
        .filter(|item| after(root, &plan, item))
        .map(|item| item.path.clone())
        .collect()
}

pub(super) fn conflicts(root: &Root<'_>, items: &[Item]) -> Vec<String> {
    let plan = Plan::new(items);
    items
        .iter()
        .filter(|item| before(root, &plan, item).is_err())
        .map(|item| item.path.clone())
        .collect()
}

fn confirm_old(
    root: &Root<'_>,
    artifacts: &Artifacts,
    parent: &Parent,
    old: &str,
    item: &Item,
) -> Result<(), PoolError> {
    let before = item.before.as_ref().expect("回寫有前像");
    let mut backup = File::open(artifacts.backup(&item.path)).map_err(PoolError::internal)?;
    if tree::digest(&mut backup, None)
        .map_err(PoolError::internal)?
        .0
        != before.oid
    {
        return Err(root.changed(&item.path));
    }
    check_file(root, parent, old, &item.path, before, None)?;
    Ok(())
}

/// 續做中斷的寫回之前只讀核對：每一項都要是前像、後像，或已移開且與備份相同。有任何一項不是，就一項都不寫。
/// `replaced` 是套用 B 的版本時，A 被移走的版本保存的位置。
pub(super) fn check_interrupted(
    root: &Root<'_>,
    artifacts: &Artifacts,
    key: &str,
    items: &[Item],
    replaced: Option<&Path>,
) -> Result<(), PoolError> {
    root.check()?;
    let plan = Plan::new(items);
    for (i, item) in items.iter().enumerate() {
        let (parents, _) = tree::split(&item.path);
        let in_place = parents.is_empty() || matches!(root.lookup(parents)?, Lookup::Directory);
        let parent = in_place
            .then(|| item_parent(root, item, None))
            .transpose()?;
        let old = temp_name(key, i, "old");
        let known = match &parent {
            Some(parent) if !absent(parent, &old)? => {
                item.before.is_some()
                    && confirm_old(root, artifacts, parent, &old, item).is_ok()
                    && (absent(parent, &parent.name)? || after(root, &plan, item))
            }
            _ => {
                after(root, &plan, item)
                    || before(root, &plan, item).is_ok()
                    || parent
                        .as_ref()
                        .zip(replaced)
                        .zip(item.before.as_ref())
                        .map(|((parent, dir), blob)| {
                            Ok::<_, PoolError>(
                                absent(parent, &parent.name)?
                                    && saved_meta(&dir.join(&item.path), blob).is_ok(),
                            )
                        })
                        .transpose()?
                        .unwrap_or(false)
            }
        };
        if !known {
            return Err(PoolError::conflict(
                "file_changed",
                format!(
                    "「{}」上的文件已变化：{}，未继续写回。请查看后选择处理方式",
                    root.local, item.path
                ),
            ));
        }
    }
    Ok(())
}

fn absent(parent: &Parent, name: &str) -> Result<bool, PoolError> {
    #[cfg(unix)]
    let missing = tree::stat(parent, name)
        .map_err(PoolError::internal)?
        .is_none();
    #[cfg(windows)]
    let missing = matches!(
        tree::entry_kind(parent, name).map_err(PoolError::internal)?,
        tree::EntryKind::Missing
    );
    Ok(missing)
}

/// 寫回停下時留在共享資料夾裡的一個暫存檔。
#[derive(serde::Serialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct Leftover {
    /// 原本的路徑。
    pub path: String,
    /// 暫存檔的路徑，同樣從共享資料夾算起。
    pub file: String,
    /// `original`：移開的原內容；`incoming`：尚未放上的新內容。
    pub kind: &'static str,
    /// 原位置目前有沒有檔案。
    pub occupied: bool,
}

/// 照計畫的項目推算暫存檔的名稱，再逐一確認存在；只讀，不掃描工作樹。
pub(super) fn leftovers(
    root: &Root<'_>,
    key: &str,
    items: &[Item],
) -> Result<Vec<Leftover>, PoolError> {
    let mut found = Vec::new();
    for (i, item) in items.iter().enumerate() {
        let (parents, _) = tree::split(&item.path);
        if !parents.is_empty() && !matches!(root.lookup(parents), Ok(Lookup::Directory)) {
            continue;
        }
        let parent = root.parent(&item.path, None)?;
        for (ext, kind) in [("old", "original"), ("new", "incoming")] {
            let name = temp_name(key, i, ext);
            if absent(&parent, &name)? {
                continue;
            }
            found.push(Leftover {
                path: item.path.clone(),
                file: if parents.is_empty() {
                    name
                } else {
                    format!("{parents}/{name}")
                },
                kind,
                occupied: !absent(&parent, &parent.name)?,
            });
        }
    }
    Ok(found)
}

/// 只掃 journal 記載的兩個精確暫存名稱；不掃描工作樹或刪除任意前綴。
pub(super) fn clear_interrupted(
    guard: &Guard,
    root: &Root<'_>,
    artifacts: &Artifacts,
    j: &Journal,
) -> Result<(), PoolError> {
    clear_plan(guard, root, artifacts, &j.id, &j.items)
}

pub(super) fn clear_plan(
    guard: &Guard,
    root: &Root<'_>,
    artifacts: &Artifacts,
    key: &str,
    items: &[Item],
) -> Result<(), PoolError> {
    clear_plan_for_resolution(guard, root, artifacts, key, items, &[])
}

pub(super) fn clear_plan_for_resolution(
    guard: &Guard,
    root: &Root<'_>,
    artifacts: &Artifacts,
    key: &str,
    items: &[Item],
    skipped: &[String],
) -> Result<(), PoolError> {
    let plan = Plan::new(items);
    let mut durable = Durability::default();
    for (i, item) in items.iter().enumerate() {
        guard.check()?;
        let skip = skipped.contains(&item.path);
        let (parents, _) = tree::split(&item.path);
        if !parents.is_empty() {
            match root.lookup(parents) {
                Ok(Lookup::Missing | Lookup::File(_) | Lookup::FileParent(_)) => continue,
                Ok(Lookup::Directory) => (),
                Err(_) if skip => continue,
                Err(error) => return Err(error),
            }
        }
        let parent = item_parent(root, item, None)?;
        same_parent(root, item, &parent)?;
        let old = temp_name(key, i, "old");
        let new = temp_name(key, i, "new");
        #[cfg(unix)]
        let new_state = tree::stat(&parent, &new)
            .map_err(PoolError::internal)?
            .map(|st| tree::kind(&st) == FileType::RegularFile);
        #[cfg(windows)]
        let new_state = match tree::entry_kind(&parent, &new).map_err(PoolError::internal)? {
            tree::EntryKind::Missing => None,
            tree::EntryKind::Regular => Some(true),
            _ => Some(false),
        };
        if let Some(is_reg) = new_state {
            if !is_reg {
                return Err(root.changed(&item.path));
            }
            unlink_in_parent(&parent, &new, &item.path, "无法清理未完成临时文件")?;
            durable.add_parent(&parent)?;
        }
        #[cfg(unix)]
        let old_state = tree::stat(&parent, &old)
            .map_err(PoolError::internal)?
            .map(|st| tree::kind(&st) == FileType::RegularFile);
        #[cfg(windows)]
        let old_state = match tree::entry_kind(&parent, &old).map_err(PoolError::internal)? {
            tree::EntryKind::Missing => None,
            tree::EntryKind::Regular => Some(true),
            _ => Some(false),
        };
        if let Some(is_reg) = old_state {
            if !is_reg || item.before.is_none() {
                return Err(root.changed(&item.path));
            }
            let checked = confirm_old(root, artifacts, &parent, &old, item);
            #[cfg(unix)]
            let target_missing = tree::stat(&parent, &parent.name)
                .map_err(PoolError::internal)?
                .is_none();
            #[cfg(windows)]
            let target_missing = matches!(
                tree::entry_kind(&parent, &parent.name).map_err(PoolError::internal)?,
                tree::EntryKind::Missing
            );
            if !skip && checked.is_ok() && target_missing {
                move_in_parent(&parent, &old, &parent.name, &item.path, "无法恢复原文件")?;
            } else if checked.is_ok() && item.after.is_some() && after(root, &plan, item) {
                unlink_in_parent(&parent, &old, &item.path, "无法清理旧版本临时文件")?;
            } else {
                // 外部程式重新佔用了名字，或移開的檔案和備份不符；保留移出的版本且封鎖。
                let kept = artifacts
                    .root
                    .join("incoming")
                    .join(".tap-pool-local")
                    .join(&old);
                private_dirs(kept.parent().unwrap(), &mut durable)?;
                #[cfg(unix)]
                {
                    let dst = File::open(kept.parent().unwrap()).map_err(PoolError::internal)?;
                    match tree::move_exclusive(&parent, &old, &dst, &old) {
                        Ok(()) => (),
                        Err(e) if e.raw_os_error() == Some(libc::EXDEV) => {
                            // 跨卷先製作獨立的持久副本；不在衝突路徑刪除原始版本。
                            let mut copy = private_file(&kept, &mut durable)?;
                            let mut file = open_at(&parent, &old, &item.path)?;
                            tree::digest(&mut file, Some(&mut copy))
                                .map_err(PoolError::internal)?;
                            shadow::fsync_file(&copy).map_err(PoolError::internal)?;
                        }
                        Err(e) => return Err(PoolError::internal(e)),
                    }
                }
                #[cfg(windows)]
                {
                    // Windows 一律製作私有 ACL 獨立副本，不把原寬權限帶入恢復區。
                    let mut copy = private_file(&kept, &mut durable)?;
                    let mut file = open_at(&parent, &old, &item.path)?;
                    tree::digest(&mut file, Some(&mut copy)).map_err(PoolError::internal)?;
                    shadow::fsync_file(&copy).map_err(PoolError::internal)?;
                }
                durable.add_parent(&parent)?;
                durable.flush()?;
                if !skip {
                    return Err(root.changed(&item.path));
                }
            }
            durable.add_parent(&parent)?;
        }
        if !skip && item.after.is_none() && matches!(root.lookup(&item.path)?, Lookup::Missing) {
            prune(root, &item.path, &plan, &mut durable)?;
        }
    }
    durable.flush()
}

pub(super) fn keep_incoming(
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &Journal,
) -> Result<(), PoolError> {
    let mut blobs = Blobs::open(paths)?;
    let mut durable = Durability::default();
    for item in &j.items {
        if let Some(blob) = &item.after {
            let target = artifacts.incoming(&item.path);
            if target.try_exists().map_err(PoolError::internal)? {
                continue;
            }
            let tmp = target.with_file_name(format!(".tap-pool-{}.incoming", uuid::Uuid::new_v4()));
            let result = (|| {
                let mut file = private_file(&tmp, &mut durable)?;
                blobs.copy(&blob.oid, &mut file)?;
                durable.file(&file)?;
                drop(file);
                #[cfg(unix)]
                let dir = File::open(target.parent().unwrap()).map_err(PoolError::internal)?;
                #[cfg(windows)]
                let dir = super::win_fs::open_dir_writable_path(target.parent().unwrap())
                    .map_err(PoolError::internal)?;
                tree::move_exclusive(
                    &dir,
                    tmp.file_name().unwrap().to_str().unwrap(),
                    &dir,
                    target.file_name().unwrap().to_str().unwrap(),
                )
                .map_err(PoolError::internal)
            })();
            if result.is_err() {
                let _ = fs::remove_file(&tmp);
            }
            result?;
        }
    }
    durable.flush()
}

#[cfg(all(test, unix))]
pub(super) mod tests {
    use super::*;
    use crate::{
        pool::{
            journal::Phase,
            recover,
            shadow::{isolated_git_cmd, run_git_checked},
            shares::{self, CreateShareInput, ShareRecord},
            Limits,
        },
        AppState,
    };
    use std::{
        os::unix::{
            fs::{symlink, PermissionsExt},
            process::ExitStatusExt,
        },
        sync::Arc,
    };

    pub(crate) struct Test {
        pub(in crate::pool) dir: tempfile::TempDir,
        pub(in crate::pool) state: Arc<AppState>,
        pub(in crate::pool) share: ShareRecord,
        pub(in crate::pool) paths: SharePaths,
        pub(in crate::pool) artifacts: Artifacts,
        pub(in crate::pool) j: Journal,
    }
    impl Test {
        pub(in crate::pool) fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let state = AppState::for_test(dir.path());
            let source = dir.path().join("source");
            let desired = dir.path().join("desired");
            for path in [&source, &desired] {
                fs::create_dir_all(path.join("nested")).unwrap();
            }
            fs::write(source.join("a.txt"), "old a").unwrap();
            fs::write(source.join("nested/b.txt"), "old b").unwrap();
            fs::write(desired.join("a.txt"), "new a").unwrap();
            fs::write(desired.join("nested/b.txt"), "new b").unwrap();
            fs::write(desired.join("z.txt"), "new z").unwrap();
            let shared = shares::create(
                &state,
                CreateShareInput {
                    path: source.to_string_lossy().into(),
                    name: None,
                    excludes: vec![],
                    use_gitignore: false,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap();
            let share = shares::load_share(&state.store, &shared.id)
                .unwrap()
                .unwrap();
            let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &share.id);
            let d = snapshot::probe_root_identity(&desired, None, "Test").unwrap();
            // 只對合成影子倉庫提交下一版，模擬 Git 已把 main 推進但 A 尚未寫回。
            let new = snapshot::take_snapshot(
                crate::pool::history::Target::main(&share.id, share.epoch),
                &desired,
                d,
                &[],
                false,
                &paths,
                &snapshot::SnapshotAuthor {
                    name: "Test".into(),
                    backend_id: shared.id.clone(),
                },
                "Test",
                Limits::default(),
            )
            .unwrap()
            .head
            .unwrap();
            recover::snapshot_committed(&paths).unwrap();
            let blob = |oid: &str, path: &str, content: &str| {
                let mut cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
                cmd.args(["rev-parse", &format!("{oid}:{path}")]);
                Blob {
                    mode: 0o100644,
                    oid: String::from_utf8(run_git_checked(cmd, "git rev-parse").unwrap())
                        .unwrap()
                        .trim()
                        .into(),
                    bytes: content.len() as u64,
                }
            };
            let id = uuid::Uuid::new_v4().to_string();
            let artifacts = Artifacts::new(&paths, &id);
            shadow::ensure_dir_0700(&artifacts.root).unwrap();
            let j = Journal {
                branch: None,
                versioned: None,
                source_head: None,
                source: None,
                adopted: None,
                reason: None,
                unblock: None,
                id,
                share: shared.id,
                identity: share.identity(),
                epoch: share.epoch,
                backend: uuid::Uuid::new_v4().to_string(),
                device: uuid::Uuid::new_v4().to_string(),
                session: None,
                old: share.head.clone(),
                new: new.clone(),
                phase: Phase::Prepared,
                resolution: None,
                resolved_head: None,
                skipped: Vec::new(),
                theirs: Vec::new(),
                completed: Vec::new(),
                received: false,
                check_ms: 0,
                items: [
                    ("a.txt", Some("old a"), "new a"),
                    ("nested/b.txt", Some("old b"), "new b"),
                    ("z.txt", None, "new z"),
                ]
                .into_iter()
                .map(|(path, before, after)| Item {
                    native_name: None,
                    path: path.into(),
                    before: before.map(|text| blob(share.head.as_deref().unwrap(), path, text)),
                    after: Some(blob(&new, path, after)),
                })
                .collect(),
                message: None,
                created_at: 1,
                updated_at: 1,
            };
            let root = Root::open(&source, share.identity(), "Test").unwrap();
            back_up(&root, &artifacts, &j.items).unwrap();
            j.save(&artifacts).unwrap();
            Self {
                dir,
                state,
                share,
                paths,
                artifacts,
                j,
            }
        }
        pub(in crate::pool) fn source(&self) -> std::path::PathBuf {
            self.dir.path().join("source")
        }
        pub(in crate::pool) fn settle(
            &self,
            hook: impl FnMut(Point, usize) -> Result<(), PoolError>,
        ) -> Journal {
            let j = recover::settle_with_hook(
                &self.state,
                &self.share,
                &self.paths,
                &self.artifacts,
                &self.j.id,
                hook,
            )
            .unwrap()
            .unwrap();
            let summary = shares::get(&self.state, &self.share.id, true).unwrap();
            assert_eq!(summary.transactions[0].state, j.phase.name());
            j
        }
        fn assert_blocked(&self) {
            let share = shares::get(&self.state, &self.share.id, true)
                .unwrap()
                .share;
            assert_eq!(share.state, "blocked");
            assert_eq!(share.head.as_ref(), Some(&self.j.new));
            assert_eq!(share.applied_commit, self.j.old);
            assert_eq!(
                fs::read(self.artifacts.incoming("a.txt")).unwrap(),
                b"new a"
            );
            assert_eq!(fs::read(self.artifacts.backup("a.txt")).unwrap(), b"old a");
        }
    }

    #[test]
    fn prepared_without_a_ref_update_is_aborted_without_writing_a() {
        let t = Test::new();
        let mut cmd = isolated_git_cmd(Some(&t.paths.shadow_git), &t.paths.git_home);
        cmd.args([
            "update-ref",
            "refs/heads/main",
            t.j.old.as_deref().unwrap(),
            &t.j.new,
        ]);
        run_git_checked(cmd, "git update-ref").unwrap();
        assert_eq!(
            t.settle(|_, _| panic!("未收下的推送不能进入写回")).phase,
            Phase::Aborted
        );
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"old a");
        assert!(!t.source().join("z.txt").exists());
        assert!(!t.artifacts.backup("a.txt").exists());
    }

    #[test]
    fn whole_batch_conflict_writes_nothing_and_retains_both_versions() {
        let t = Test::new();
        fs::write(t.source().join("nested/b.txt"), "edited locally").unwrap();
        assert_eq!(
            t.settle(|_, _| panic!("整批不符時不可開始寫入")).phase,
            Phase::RecoveryRequired
        );
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"old a");
        assert_eq!(
            fs::read(t.source().join("nested/b.txt")).unwrap(),
            b"edited locally"
        );
        assert!(!t.source().join("z.txt").exists());
        t.assert_blocked();
    }

    #[test]
    fn mid_batch_edit_preserves_local_file_and_previous_backups() {
        let t = Test::new();
        assert_eq!(
            t.settle(|point, idx| {
                if (point, idx) == (Point::AfterItem, 0) {
                    fs::write(t.source().join("nested/b.txt"), "edited later").unwrap();
                }
                Ok(())
            })
            .phase,
            Phase::RecoveryRequired
        );
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"new a");
        assert_eq!(
            fs::read(t.source().join("nested/b.txt")).unwrap(),
            b"edited later"
        );
        assert!(!t.source().join("z.txt").exists());
        t.assert_blocked();
    }

    #[test]
    fn externally_created_target_and_symlink_parent_are_never_overwritten() {
        let t = Test::new();
        assert_eq!(
            t.settle(|point, idx| {
                if (point, idx) == (Point::BeforeReplace, 2) {
                    fs::write(t.source().join("z.txt"), "external file").unwrap();
                }
                Ok(())
            })
            .phase,
            Phase::RecoveryRequired
        );
        assert_eq!(
            fs::read(t.source().join("z.txt")).unwrap(),
            b"external file"
        );
        t.assert_blocked();
        let t = Test::new();
        let outside = t.dir.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("b.txt"), "outside").unwrap();
        assert_eq!(
            t.settle(|point, idx| {
                if (point, idx) == (Point::BeforeReplace, 1) {
                    fs::rename(t.source().join("nested"), t.source().join("detached")).unwrap();
                    symlink(&outside, t.source().join("nested")).unwrap();
                }
                Ok(())
            })
            .phase,
            Phase::RecoveryRequired
        );
        assert_eq!(fs::read(outside.join("b.txt")).unwrap(), b"outside");
        assert_eq!(
            fs::read(t.source().join("detached/b.txt")).unwrap(),
            b"old b"
        );
        t.assert_blocked();
    }

    #[test]
    fn space_preflight_checks_both_volumes_and_reserve() {
        let enough = 100 * 1024 * 1024;
        let short = 64 * 1024 * 1024;
        let work = 1024 * 1024;
        assert!(check_space("Test", (1, enough), (1, enough), work, work).is_ok());
        assert_eq!(
            check_space("Test", (1, short), (1, short), work, work)
                .unwrap_err()
                .code,
            "no_space"
        );
        assert_eq!(
            check_space("Test", (1, enough), (2, short), work, work)
                .unwrap_err()
                .code,
            "no_space"
        );
        assert_eq!(
            check_space("Test", (1, short), (2, enough), work, work)
                .unwrap_err()
                .code,
            "no_space"
        );
    }

    #[test]
    fn fsync_and_out_of_space_faults_stop_and_durably_block() {
        for (at, errno) in [
            (Point::BeforeFlush, libc::EIO),
            (Point::BeforeStage, libc::ENOSPC),
        ] {
            let t = Test::new();
            let result = t.settle(|point, _| {
                if point == at {
                    Err(PoolError::internal(std::io::Error::from_raw_os_error(
                        errno,
                    )))
                } else {
                    Ok(())
                }
            });
            assert_eq!(result.phase, Phase::RecoveryRequired);
            assert_eq!(
                Journal::validated(&t.artifacts, &t.share.id, &t.j.id)
                    .unwrap()
                    .phase,
                Phase::RecoveryRequired
            );
            assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"old a");
            t.assert_blocked();
        }
    }

    #[test]
    fn crash_worker() {
        let Some(base) = std::env::var_os("TAP_CODE_TEST_POOL_CRASH_ROOT") else {
            return;
        };
        let root = std::path::PathBuf::from(base);
        let state = AppState::for_test(&root);
        let share = shares::load_all_shares(&state.store)
            .unwrap()
            .pop()
            .unwrap();
        let id = fs::read_to_string(root.join("test-transaction")).unwrap();
        let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &share.id);
        let artifacts = Artifacts::new(&paths, &id);
        let at = std::env::var("TAP_CODE_TEST_POOL_CRASH_POINT").unwrap();
        recover::settle_with_hook(&state, &share, &paths, &artifacts, &id, |point, idx| {
            if idx == 0 && format!("{point:?}") == at {
                // SAFETY：只結束這個專為故障注入啟動的測試子程序。
                unsafe {
                    libc::raise(libc::SIGKILL);
                }
                unreachable!();
            }
            Ok(())
        })
        .unwrap();
        panic!("应在写回过程中结束子程序");
    }

    #[test]
    fn real_process_crash_after_move_or_publish_resumes_without_false_conflict() {
        for at in [Point::OldMoved, Point::AfterItem] {
            let t = Test::new();
            fs::write(t.dir.path().join("test-transaction"), &t.j.id).unwrap();
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "pool::writeback::tests::crash_worker"])
                .env("TAP_CODE_TEST_POOL_CRASH_ROOT", t.dir.path())
                .env("TAP_CODE_TEST_POOL_CRASH_POINT", format!("{at:?}"))
                .stdout(std::process::Stdio::null())
                .status()
                .unwrap();
            assert_eq!(status.signal(), Some(libc::SIGKILL));
            assert_eq!(
                Journal::validated(&t.artifacts, &t.share.id, &t.j.id)
                    .unwrap()
                    .phase,
                Phase::Applying
            );
            assert!(t.source().join(name(&t.j, 0, "old")).exists());
            assert_eq!(t.settle(|_, _| Ok(())).phase, Phase::Synced);
            assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"new a");
            assert_eq!(fs::read(t.source().join("nested/b.txt")).unwrap(), b"new b");
            assert_eq!(fs::read(t.source().join("z.txt")).unwrap(), b"new z");
            assert!(!t.source().join(name(&t.j, 0, "old")).exists());
            assert!(!t.artifacts.backup("a.txt").exists());
        }
    }

    #[test]
    fn mode_only_change_does_not_chmod_a_link_outside_the_share() {
        let t = Test::new();
        let content = t.j.items[0].before.clone().unwrap();
        let mut desired = content.clone();
        desired.mode = 0o100755;
        let mut j = t.j.clone();
        j.items = vec![Item {
            native_name: None,
            path: "a.txt".into(),
            before: Some(content),
            after: Some(desired),
        }];
        let outside = t.dir.path().join("hardlink");
        fs::hard_link(t.source().join("a.txt"), &outside).unwrap();
        let source = t.source();
        let root = Root::open(&source, t.share.identity(), "Test").unwrap();
        let guard = Guard::legacy();
        apply(&guard, &root, &t.paths, &t.artifacts, &j, false, |_, _| {
            Ok(())
        })
        .unwrap();
        assert_eq!(
            fs::metadata(source.join("a.txt"))
                .unwrap()
                .permissions()
                .mode()
                & 0o100,
            0o100
        );
        assert_eq!(
            fs::metadata(outside).unwrap().permissions().mode() & 0o100,
            0
        );
    }
}
