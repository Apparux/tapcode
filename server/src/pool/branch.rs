//! 來源工作樹的唯讀觀測與 `index.lock`。呼叫者須持有共享的目錄鎖，事務目錄不得重用。
//!
//! 鎖跨兩個程序：接收的 pre-receive 取得（[`acquire`]），準備完成後放手但不刪鎖（[`Guard::hand_over`]），後端取回
//! `receive.lock` 後照事務目錄的紀錄認領（[`claim`]），寫回記完狀態才釋放。任一程序中斷，由下一個取得
//! `receive.lock` 的程序清理（[`cleanup`]）。
use super::{journal, shadow, PoolError};
use crate::system::access::path_id;
use serde::{Deserialize, Serialize};
use std::{
    cell::Cell,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant, SystemTime},
};

type Result<T> = std::result::Result<T, PoolError>;
#[derive(Debug, PartialEq, Eq, Clone, Serialize, Deserialize)]
pub(super) enum State {
    Local,
    Branch(String),
    Detached,
    Rebase,
}

#[derive(Debug, PartialEq, Eq, Clone, Serialize, Deserialize)]
pub(super) struct Observation {
    pub state: State,
    pub head: Option<String>,
    root: PathBuf,
    root_id: u64,
    repo: Option<Repository>,
    lock: Option<PathBuf>,
    index: Option<(u64, SystemTime, u64)>,
}

/// 來源是哪一個倉庫：工作樹頂層與實際的 gitdir（連結的 worktree 是它自己的那一個）。
#[derive(Debug, PartialEq, Eq, Clone, Serialize, Deserialize)]
pub(super) struct Repository {
    top: PathBuf,
    git_dir: PathBuf,
    git_dir_id: u64,
    /// 刪掉重建的目錄常會拿到同一個 inode，另外比對建立時間；檔案系統沒有記錄時是 `None`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    born: Option<SystemTime>,
}

impl Repository {
    /// 是不是同一個倉庫；其中一邊沒有建立時間時只看路徑與身分。
    pub(super) fn same(&self, other: &Self) -> bool {
        self.top == other.top
            && self.git_dir == other.git_dir
            && self.git_dir_id == other.git_dir_id
            && (self.born.is_none() || other.born.is_none() || self.born == other.born)
    }
}

impl Observation {
    pub(super) fn repository(&self) -> Option<&Repository> {
        self.repo.as_ref()
    }
    // OPEN 後同一分支可以有新提交，背景 status 也可能刷新索引。
    fn same_source(&self, other: &Self) -> bool {
        self.root == other.root
            && self.root_id == other.root_id
            && self.repo == other.repo
            && self.state == other.state
    }
}

/// 來源已不在預期的分支、倉庫或共享根。顯示給使用者的說明由呼叫端照情境改寫（[`mismatch`]）。
fn elsewhere() -> PoolError {
    PoolError::conflict(
        super::frame::codes::BRANCH_MISMATCH,
        "来源分支已变化，请重新同步",
    )
}

/// 接收在收下前發現分支不符的說明。重新觀測只為了寫出目前的分支，不影響已經做出的拒絕。
pub(super) fn mismatch(root: &Path, home: &Path, local: &str, expected: &Observation) -> PoolError {
    let State::Branch(wanted) = &expected.state else {
        return PoolError::conflict(
            super::frame::codes::BRANCH_MISMATCH,
            format!("「{local}」的来源文件夹已变化。提交已保留在本地，请重新获取后再推送。"),
        );
    };
    refuse_branch(
        local,
        observe(root, home).ok().map(|o| o.state).as_ref(),
        wanted,
    )
}

pub(super) fn refuse_branch(local: &str, current: Option<&State>, wanted: &str) -> PoolError {
    let now = match current {
        Some(State::Branch(name)) if name != wanted => format!("当前在分支 {name}"),
        Some(State::Detached | State::Rebase) => "当前不在任何分支上".into(),
        _ => "的来源仓库已变化".into(),
    };
    PoolError::conflict(
        super::frame::codes::BRANCH_MISMATCH,
        format!("「{local}」{now}，不能写入 {wanted}。提交已保留在本地，请在「{local}」切换回 {wanted} 后重新推送。"),
    )
}

fn invalid() -> PoolError {
    PoolError::conflict(
        "branch_unavailable",
        "无法确认来源文件夹的 Git 分支，请检查仓库与访问权限",
    )
}

fn exists(p: &Path) -> Result<bool> {
    match fs::symlink_metadata(p) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(_) => Err(invalid()),
    }
}

fn canonical(p: &Path) -> Result<PathBuf> {
    fs::canonicalize(p).map_err(|_| invalid())
}

fn id(p: &Path) -> Result<u64> {
    path_id(p).ok_or_else(invalid)
}

fn ordinary(p: &Path) -> Result<fs::Metadata> {
    let m = fs::symlink_metadata(p).map_err(|_| invalid())?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if m.file_attributes() & 0x400 != 0 {
            return Err(invalid());
        }
    }
    if !m.is_file() {
        return Err(invalid());
    }
    Ok(m)
}

struct Git<'a> {
    root: &'a Path,
    home: &'a Path,
    top: &'a Path,
}

impl Git<'_> {
    fn query(&self, args: &[&str], allow_missing: bool) -> Result<Option<String>> {
        let mut safe = std::ffi::OsString::from("safe.directory=");
        #[cfg(windows)]
        safe.push(crate::winpath::strip_verbatim(&self.top.to_string_lossy()).replace('\\', "/"));
        #[cfg(unix)]
        safe.push(self.top);
        let out = shadow::isolated_git_cmd(None, self.home)
            .env("GIT_OPTIONAL_LOCKS", "0")
            .env("GIT_NO_LAZY_FETCH", "1")
            .env("GIT_ALLOW_PROTOCOL", "")
            .arg("-C")
            .arg(self.root)
            .arg("-c")
            .arg(safe)
            .args(args)
            .output()
            .map_err(|_| invalid())?;
        if allow_missing && out.status.code() == Some(1) && out.stderr.is_empty() {
            return Ok(None);
        }
        if !out.status.success() {
            return Err(invalid());
        }
        let mut value = String::from_utf8(out.stdout).map_err(|_| invalid())?;
        if value.ends_with('\n') {
            value.pop();
        }
        Ok(Some(value))
    }
    fn get(&self, args: &[&str]) -> Result<String> {
        self.query(args, false)?.ok_or_else(invalid)
    }
    fn path(&self, name: &str) -> Result<PathBuf> {
        let p = self
            .root
            .join(self.get(&["rev-parse", "--git-path", name])?);
        let parent = canonical(p.parent().ok_or_else(invalid)?)?;
        if p.file_name() != Some(name.as_ref()) {
            return Err(invalid());
        }
        Ok(parent.join(name))
    }
}

fn retry<T>(mut operation: impl FnMut() -> Result<T>) -> Result<T> {
    for _ in 0..3 {
        match operation() {
            Err(e) if e.code == "busy" => std::thread::sleep(Duration::from_millis(30)),
            other => return other,
        }
    }
    operation()
}

pub(super) fn observe(root: &Path, home: &Path) -> Result<Observation> {
    retry(|| read(root, home, None))
}

fn read(root: &Path, home: &Path, owner: Option<&Record>) -> Result<Observation> {
    let root = canonical(root)?;
    if !root.is_dir() {
        return Err(invalid());
    }
    let root_id = id(&root)?;
    let mut top = None;
    for dir in root.ancestors() {
        if exists(&dir.join(".git"))? {
            top = Some(dir);
            break;
        }
        if exists(&dir.join("HEAD"))?
            && (exists(&dir.join("objects"))? || exists(&dir.join("refs"))?)
        {
            return Err(invalid());
        }
    }
    let Some(top) = top else {
        return Ok(Observation {
            state: State::Local,
            root,
            root_id,
            repo: None,
            head: None,
            lock: None,
            index: None,
        });
    };
    // Git 將路徑結尾的 /* 解作信任所有子目錄。
    if top.ends_with("*") {
        return Err(invalid());
    }
    let git = Git {
        root: &root,
        home,
        top,
    };
    if canonical(Path::new(&git.get(&["rev-parse", "--show-toplevel"])?))? != top {
        return Err(invalid());
    }
    let repo = canonical(Path::new(&git.get(&["rev-parse", "--absolute-git-dir"])?))?;
    let lock = git.path("index.lock")?;
    if lock != repo.join("index.lock") {
        return Err(invalid());
    }
    let check = || match owner {
        Some(record) if record.path == lock => record.verify(),
        Some(_) => Err(invalid()),
        None if exists(&lock)? => Err(PoolError::busy()),
        None => Ok(()),
    };
    check()?;
    let sym = git.query(&["symbolic-ref", "-q", "HEAD"], true)?;
    let head = git.query(&["rev-parse", "--verify", "-q", "HEAD"], true)?;
    if head.is_some() && git.get(&["cat-file", "-t", "HEAD"])? != "commit" {
        return Err(invalid());
    }
    let state = if let Some(reference) = sym {
        let name = reference.strip_prefix("refs/heads/").ok_or_else(invalid)?;
        if name == "HEAD" || name.starts_with('-') {
            return Err(invalid());
        }
        git.get(&["check-ref-format", &reference])?;
        if head.is_none()
            && git
                .query(&["show-ref", "--verify", "--quiet", &reference], true)?
                .is_some()
        {
            return Err(invalid());
        }
        State::Branch(name.into())
    } else if head.is_none() {
        return Err(invalid());
    } else if exists(&git.path("rebase-merge")?)? || exists(&git.path("rebase-apply")?)? {
        State::Rebase
    } else {
        State::Detached
    };
    let path = git.path("index")?;
    let index = if exists(&path)? {
        let m = ordinary(&path)?;
        Some((id(&path)?, m.modified().map_err(|_| invalid())?, m.len()))
    } else {
        None
    };
    check()?;
    let repo = Repository {
        top: top.to_owned(),
        git_dir_id: id(&repo)?,
        born: fs::metadata(&repo).and_then(|m| m.created()).ok(),
        git_dir: repo,
    };
    Ok(Observation {
        root,
        root_id,
        repo: Some(repo),
        state,
        head,
        index,
        lock: Some(lock),
    })
}

const RECORD: &str = "source-lock.json";
#[derive(Serialize, Deserialize)]
struct Record {
    path: PathBuf,
    parent_id: u64,
    token: uuid::Uuid,
    /// 開始取鎖的時間，跨程序計算持鎖多久。
    #[serde(default)]
    at: u64,
}

impl Record {
    fn parent(&self) -> Result<&Path> {
        let dir = self.path.parent().ok_or_else(invalid)?;
        if !self.path.is_absolute()
            || !self.path.ends_with("index.lock")
            || canonical(dir)? != dir
            || id(dir)? != self.parent_id
        {
            return Err(invalid());
        }
        Ok(dir)
    }
    fn marker(&self) -> String {
        format!("tap-pool:{}\n", self.token)
    }
    fn verify(&self) -> Result<()> {
        self.parent()?;
        if self.marked()? {
            Ok(())
        } else {
            Err(PoolError::busy())
        }
    }
    /// 鎖檔是不是自己寫的那一份：普通檔案，內容正好是自己的識別。
    fn marked(&self) -> Result<bool> {
        let marker = self.marker();
        let m = ordinary(&self.path)?;
        if m.len() != marker.len() as u64 {
            return Ok(false);
        }
        let original = id(&self.path)?;
        let mut opts = fs::OpenOptions::new();
        opts.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            opts.custom_flags(0x00200000);
        }
        let file = opts.open(&self.path).map_err(|_| invalid())?;
        #[cfg(unix)]
        if crate::system::access::file_id(&file.metadata().map_err(|_| invalid())?)
            != Some(original)
        {
            return Ok(false);
        }
        let mut bytes = Vec::new();
        file.take(marker.len() as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| invalid())?;
        Ok(bytes == marker.as_bytes() && id(&self.path)? == original)
    }
    fn temporary_name(&self) -> String {
        format!(".tap-pool-{}.tmp", self.token)
    }

    fn discard_temporary(&self) -> Result<()> {
        let dir = self.parent()?;
        let path = dir.join(self.temporary_name());
        if exists(&path)? {
            // 中斷時可能只有部分內容，依已落盤的隨機檔名辨認。
            ordinary(&path)?;
            fs::remove_file(path).map_err(PoolError::internal)?;
            shadow::fsync_dir(dir).map_err(PoolError::internal)?;
        }
        Ok(())
    }

    fn publish(&self, tx: &Path, mut file: fs::File) -> Result<()> {
        checkpoint("temporary", tx);
        let marker = self.marker();
        let (first, last) = marker.as_bytes().split_at(marker.len() / 2);
        file.write_all(first).map_err(PoolError::internal)?;
        checkpoint("partial", tx);
        #[cfg(test)]
        if tx.join("fail-write").exists() {
            return Err(PoolError::internal(std::io::Error::from(
                std::io::ErrorKind::StorageFull,
            )));
        }
        file.write_all(last).map_err(PoolError::internal)?;
        shadow::fsync_file(&file).map_err(PoolError::internal)?;
        drop(file);
        let name = self.temporary_name();
        retry(|| {
            let dir = self.parent()?;
            #[cfg(unix)]
            let moved = {
                let fd = fs::File::open(dir).map_err(PoolError::internal)?;
                super::tree_io::move_exclusive(&fd, &name, &fd, "index.lock")
            };
            #[cfg(windows)]
            let moved = crate::system::access::move_no_replace(&dir.join(&name), &self.path);
            moved.map_err(|e| {
                if e.kind() == std::io::ErrorKind::AlreadyExists {
                    PoolError::busy()
                } else {
                    PoolError::internal(e)
                }
            })
        })
    }

    fn remove(&self) -> Result<()> {
        let dir = self.parent()?;
        self.discard_temporary()?;
        if exists(&self.path)? {
            // 核對與刪除是兩個系統呼叫，外部工具若強制換鎖仍有競態。
            self.verify()?;
            fs::remove_file(&self.path).map_err(PoolError::internal)?;
        }
        shadow::fsync_dir(dir).map_err(PoolError::internal)
    }

    /// 清掉中斷時留下的鎖與暫存檔。識別是隨機值：鎖的內容不是它（或根本不是普通檔案）時，自己的鎖已經不在，
    /// 那個鎖屬於別人，不刪。所在目錄不見時回錯誤、保留紀錄：可能是還沒掛載的卷，鎖還在上面。
    fn reclaim(&self) -> Result<()> {
        let dir = self.path.parent().ok_or_else(invalid)?;
        if !self.path.is_absolute() || !self.path.ends_with("index.lock") || canonical(dir)? != dir
        {
            return Err(invalid());
        }
        if id(dir)? != self.parent_id {
            crate::log_warn!(
                "来源仓库的目录已被更换；原来的仓库若仍保留，其中可能还有这次写回的锁，原位置：{}",
                self.path.display()
            );
        }
        let temporary = dir.join(self.temporary_name());
        if exists(&temporary)? && ordinary(&temporary).is_ok() {
            fs::remove_file(temporary).map_err(PoolError::internal)?;
        }
        if exists(&self.path)? {
            if ordinary(&self.path).is_ok() && self.marked()? {
                // 核對與刪除是兩個系統呼叫，外部工具若強制換鎖仍有競態。
                fs::remove_file(&self.path).map_err(PoolError::internal)?;
            } else {
                crate::log_info!("来源仓库的锁属于其他程序，已保留");
            }
        }
        shadow::fsync_dir(dir).map_err(PoolError::internal)
    }
}

fn forget(tx: &Path) -> Result<()> {
    fs::remove_file(tx.join(RECORD)).map_err(PoolError::internal)?;
    shadow::fsync_dir(tx).map_err(PoolError::internal)
}

fn load(tx: &Path) -> Result<Option<Record>> {
    let path = tx.join(RECORD);
    if !exists(&path)? {
        return Ok(None);
    }
    ordinary(&path)?;
    journal::read_json(&path).map(Some)
}

pub(super) fn recorded(tx: &Path) -> bool {
    exists(&tx.join(RECORD)).unwrap_or(true)
}

/// 清理前由呼叫端確認舊的接收程序已結束（持有 `receive.lock`）。
pub(super) fn cleanup(tx: &Path) -> Result<()> {
    if let Some(record) = load(tx)? {
        record.reclaim()?;
        forget(tx)?;
    }
    Ok(())
}

/// 距離上次查詢分支超過這麼久就再查一次。逐檔的核對不開子程序，靠 [`pointer`] 發現變化，這個間隔只是兜底。
const BRANCH_INTERVAL: Duration = Duration::from_millis(100);
type Stamp = Option<(u64, SystemTime, u64)>;

/// 記著目前分支的檔案：一般倉庫是 `HEAD`；reftable 倉庫的 `HEAD` 不會變，看每次更新引用都會換掉的表清單。
fn pointer(git_dir: &Path) -> (Stamp, Stamp) {
    (
        stamp(&git_dir.join("HEAD")),
        stamp(&git_dir.join("reftable/tables.list")),
    )
}

fn stamp(path: &Path) -> Stamp {
    let m = fs::symlink_metadata(path).ok()?;
    Some((path_id(path)?, m.modified().ok()?, m.len()))
}

/// 「已確認來源在這個分支上」的憑證：會動到來源檔案的函式都要求它。只能由 [`acquire`]、[`claim`] 核對成功後
/// 取得；還沒升級的舊共享（`format = 0`）沒有分支可核對，用 [`Guard::legacy`] 明確標示。
#[must_use]
pub(super) struct Guard {
    expected: Option<Observation>,
    home: PathBuf,
    tx: PathBuf,
    owner: Option<Record>,
    seen: Cell<Option<(Instant, (Stamp, Stamp))>>,
    /// 後端的寫回登記；放開鎖之後才註銷，停止執行內核時照它等。
    writer: Option<super::flows::Writer>,
}

impl Guard {
    pub(super) fn registered(mut self, writer: super::flows::Writer) -> Self {
        self.writer = Some(writer);
        self
    }
    pub(super) fn legacy() -> Self {
        Self {
            expected: None,
            home: PathBuf::new(),
            tx: PathBuf::new(),
            owner: None,
            seen: Cell::new(None),
            writer: None,
        }
    }
    pub(super) fn observation(&self) -> Option<&Observation> {
        self.expected.as_ref()
    }
    /// 從開始取鎖到現在幾毫秒；沒有鎖時是 `None`。
    pub(super) fn held_ms(&self) -> Option<u64> {
        self.owner
            .as_ref()
            .map(|record| crate::storage::now().saturating_sub(record.at))
    }
    fn current(&self, expected: &Observation) -> Result<Observation> {
        read(&expected.root, &self.home, self.owner.as_ref())
    }
    fn owned(record: &Record) -> Result<()> {
        record.verify().map_err(|_| {
            PoolError::conflict("lock_lost", "来源仓库的锁已被其他程序移除，写回已停止")
        })
    }
    /// 批次邊界的完整核對，含提交與索引檔的身分。
    pub(super) fn verify(&self) -> Result<()> {
        let Some(expected) = &self.expected else {
            return Ok(());
        };
        if let Some(record) = &self.owner {
            Self::owned(record)?;
        }
        let current = self.current(expected)?;
        if !current.same_source(expected) {
            return Err(elsewhere());
        }
        if current != *expected {
            return Err(PoolError::conflict(
                "source_changed",
                "来源仓库的提交或索引在写回期间已变化",
            ));
        }
        Ok(())
    }
    /// 只查一次符號引用，不比對提交與索引。
    pub(super) fn verify_branch(&self) -> Result<()> {
        let (
            Some(record),
            Some(
                expected @ Observation {
                    repo: Some(repo),
                    state: State::Branch(name),
                    ..
                },
            ),
        ) = (&self.owner, &self.expected)
        else {
            return self.verify();
        };
        Self::owned(record)?;
        let git = Git {
            root: &expected.root,
            home: &self.home,
            top: &repo.top,
        };
        let reference = git.query(&["symbolic-ref", "-q", "HEAD"], true)?;
        if reference
            .as_deref()
            .and_then(|r| r.strip_prefix("refs/heads/"))
            != Some(name.as_str())
        {
            return Err(elsewhere());
        }
        Ok(())
    }
    /// 每個會動到來源檔案的動作之前呼叫：執行內核沒有要結束、鎖還是自己的，而且目前的分支沒有變（見
    /// [`pointer`]）。
    pub(super) fn check(&self) -> Result<()> {
        if let Some(writer) = &self.writer {
            writer.check()?;
        }
        let (Some(record), Some(repo)) = (
            &self.owner,
            self.expected.as_ref().and_then(|e| e.repo.as_ref()),
        ) else {
            return self.verify();
        };
        Self::owned(record)?;
        let now = pointer(&repo.git_dir);
        if self.seen.get().is_some_and(|(at, seen)| {
            seen.0.is_some() && seen == now && at.elapsed() < BRANCH_INTERVAL
        }) {
            return Ok(());
        }
        self.verify_branch()?;
        self.seen.set(Some((Instant::now(), now)));
        Ok(())
    }

    fn unlock(&mut self) -> Result<()> {
        if let Some(record) = self.owner.take() {
            checkpoint("release", &self.tx);
            record.remove()?;
            forget(&self.tx)?;
        }
        Ok(())
    }
    pub(super) fn release(mut self) -> Result<()> {
        self.unlock()
    }
    /// 交給下一個程序：不刪鎖，事務目錄的紀錄就是交接的依據。
    pub(super) fn hand_over(mut self) {
        self.owner = None;
    }
}

impl Drop for Guard {
    fn drop(&mut self) {
        let _ = self.unlock();
    }
}

fn checkpoint(_phase: &str, _tx: &Path) {
    super::receive::at(_phase);
    #[cfg(test)]
    if std::env::var_os("POOL_LOCK_TEST_CHILD").is_some()
        && std::env::var("POOL_LOCK_PHASE").as_deref() == Ok(_phase)
    {
        fs::write(_tx.join("checkpoint"), _phase).unwrap();
        loop {
            std::thread::park();
        }
    }
}

pub(super) fn acquire(
    root: &Path,
    home: &Path,
    tx: &Path,
    expected: &Observation,
) -> Result<Guard> {
    if !matches!(expected.state, State::Local | State::Branch(_))
        || !observe(root, home)?.same_source(expected)
    {
        return Err(elsewhere());
    }
    let mut guard = Guard {
        expected: None,
        home: home.into(),
        tx: tx.into(),
        owner: None,
        seen: Cell::new(None),
        writer: None,
    };
    if exists(&tx.join(RECORD))? {
        return Err(PoolError::busy());
    }
    if let Some(path) = &expected.lock {
        let dir = path.parent().ok_or_else(invalid)?;
        let record = Record {
            path: path.clone(),
            parent_id: id(dir)?,
            token: uuid::Uuid::new_v4(),
            at: crate::storage::now(),
        };
        journal::save_json(&tx.join(RECORD), &record)?;
        checkpoint("record", tx);
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = match options.open(record.parent()?.join(record.temporary_name())) {
            Ok(file) => file,
            Err(e) => {
                forget(tx)?;
                return Err(PoolError::internal(e));
            }
        };
        if let Err(error) = record.publish(tx, file) {
            record.discard_temporary()?;
            forget(tx)?;
            return Err(error);
        }
        checkpoint("renamed", tx);
        guard.owner = Some(record);
        shadow::fsync_dir(dir).map_err(PoolError::internal)?;
        checkpoint("created", tx);
    }
    let current = guard.current(expected)?;
    if !current.same_source(expected) {
        return Err(elsewhere());
    }
    guard.expected = Some(current);
    Ok(guard)
}

/// 後端取得事務的憑證。鎖還在（剛由接收程序交出）就認領，已經不在就重新取得。`matches` 判斷觀測到的來源是不是
/// 事務的分支；不是時回 `branch_mismatch`，並釋放自己的鎖。
pub(super) fn claim(
    root: &Path,
    home: &Path,
    tx: &Path,
    matches: impl Fn(&Observation) -> Result<bool>,
) -> Result<Guard> {
    let mut stale = Ok(());
    if let Some(record) = load(tx)? {
        let current = record
            .verify()
            .and_then(|()| read(root, home, Some(&record)));
        if let Ok(current) = current {
            let guard = Guard {
                expected: Some(current),
                home: home.into(),
                tx: tx.into(),
                owner: Some(record),
                seen: Cell::new(None),
                writer: None,
            };
            return if matches(guard.expected.as_ref().expect("剛觀測"))? {
                Ok(guard)
            } else {
                Err(elsewhere())
            };
        }
        stale = cleanup(tx);
    }
    let current = observe(root, home)?;
    if !matches(&current)? {
        return Err(elsewhere());
    }
    stale?;
    acquire(root, home, tx, &current)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::process::Command;
    struct Repo {
        dir: tempfile::TempDir,
        root: PathBuf,
        home: PathBuf,
        tx: PathBuf,
    }
    impl Repo {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().join("source");
            let home = dir.path().join("home");
            let tx = dir.path().join("tx");
            for path in [&root, &home, &tx] {
                fs::create_dir(path).unwrap();
            }
            Self {
                dir,
                root,
                home,
                tx,
            }
        }
        fn run(&self, args: &str, ok: bool) {
            let out = shadow::isolated_git_cmd(None, &self.home)
                .current_dir(&self.root)
                .args(["-c", "user.name=test", "-c", "user.email=test@example.org"])
                .args(args.split_whitespace())
                .output()
                .unwrap();
            assert_eq!(
                out.status.success(),
                ok,
                "{args}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
        fn git(&self, args: &str) {
            self.run(args, true)
        }
        fn init(&self) {
            self.git("init -b main");
            self.commit("one");
            self.git("branch other");
            self.commit("two");
        }
        fn commit(&self, text: &str) {
            fs::write(self.root.join("a"), text).unwrap();
            self.git("add a");
            self.git("commit -m change");
        }
        fn read(&self) -> Observation {
            observe(&self.root, &self.home).unwrap()
        }
        fn lock(&self) -> Guard {
            acquire(&self.root, &self.home, &self.tx, &self.read()).unwrap()
        }
    }
    fn contents(dir: &Path, work: bool) -> BTreeMap<PathBuf, Vec<u8>> {
        let mut map = BTreeMap::new();
        for e in fs::read_dir(dir).unwrap() {
            let p = e.unwrap().path();
            if work && p.ends_with(".git") {
                continue;
            }
            if p.is_dir() {
                map.extend(contents(&p, work));
            } else {
                map.insert(p.clone(), fs::read(p).unwrap());
            }
        }
        map
    }
    #[test]
    fn local_unborn_and_reftable() {
        let r = Repo::new();
        assert_eq!(r.read().state, State::Local);
        drop(r.lock());
        r.git("init --ref-format=reftable -b topic/x");
        assert_eq!(r.read().state, State::Branch("topic/x".into()));
        assert_eq!(r.read().head, None);
        r.commit("first");
        assert!(r.read().head.is_some());
        r.git("switch --detach");
        assert_eq!(r.read().state, State::Detached);
    }
    #[test]
    fn damaged_and_bare_are_not_local() {
        let damaged = Repo::new();
        damaged.init();
        fs::write(damaged.root.join(".git/refs/heads/main"), "1".repeat(40)).unwrap();
        assert!(observe(&damaged.root, &damaged.home).is_err());
        let r = Repo::new();
        r.git("init --bare");
        assert!(observe(&r.root, &r.home).is_err());
        let r = Repo::new();
        fs::create_dir(r.root.join(".git")).unwrap();
        assert!(observe(&r.root, &r.home).is_err());
    }
    #[test]
    fn unsupported_names_and_stale_observations() {
        let r = Repo::new();
        r.init();
        let before = r.read();
        r.git("switch other");
        assert!(acquire(&r.root, &r.home, &r.tx, &before).is_err());
        assert!(!r.root.join(".git/index.lock").exists());
        for name in ["HEAD", "-bad"] {
            r.git(&format!("symbolic-ref HEAD refs/heads/{name}"));
            assert!(observe(&r.root, &r.home).is_err());
        }
    }
    #[test]
    fn index_refresh_and_commit_before_lock_are_allowed() {
        let r = Repo::new();
        r.init();
        let before = r.read();
        // Windows 要有寫入權限才能改時間。
        fs::File::options()
            .write(true)
            .open(r.root.join("a"))
            .unwrap()
            .set_modified(SystemTime::now() - Duration::from_secs(120))
            .unwrap();
        r.git("status");
        let refreshed = r.read();
        assert_ne!(before.index, refreshed.index);
        acquire(&r.root, &r.home, &r.tx, &before)
            .unwrap()
            .release()
            .unwrap();
        r.commit("three");
        assert_ne!(refreshed.head, r.read().head);
        let guard = acquire(&r.root, &r.home, &r.tx, &refreshed).unwrap();
        guard.verify().unwrap();
    }
    #[test]
    fn replacing_repository_at_same_path_is_rejected() {
        let r = Repo::new();
        r.init();
        let before = r.read();
        r.git("switch other");
        fs::rename(r.root.join(".git"), r.dir.path().join("old")).unwrap();
        r.git("init -b main");
        assert!(acquire(&r.root, &r.home, &r.tx, &before).is_err());
    }
    #[test]
    fn detects_round_trip_and_rebase() {
        let r = Repo::new();
        r.init();
        let before = r.read();
        r.git("switch other");
        r.git("switch main");
        assert_ne!(before, r.read());
        r.git("switch other");
        r.commit("conflict");
        r.run("rebase main", false);
        assert_eq!(r.read().state, State::Rebase);
    }
    #[test]
    fn source_unchanged_and_switches_observed() {
        let r = Repo::new();
        r.init();
        let before = contents(&r.root, false);
        r.lock().release().unwrap();
        assert_eq!(before, contents(&r.root, false));
        r.git("switch other");
        fs::write(r.root.join("dirty"), "a").unwrap();
        r.git("add dirty");
        let before = contents(&r.root, true);
        let guard = r.lock();
        for cmd in [
            "switch main",
            "checkout main",
            "merge main",
            "reset --hard main",
            "stash",
            "commit -m test",
        ] {
            r.run(cmd, false);
            assert_eq!(before, contents(&r.root, true));
        }
        r.git("switch -c new");
        assert!(guard.verify_branch().is_err());
        assert!(guard.verify().is_err());
        r.git("branch -m renamed");
        assert_eq!(
            guard.current(guard.observation().unwrap()).unwrap().state,
            State::Branch("renamed".into())
        );
        guard.release().unwrap();
    }
    #[test]
    fn linked_and_nested_worktrees_use_git_index_path() {
        let r = Repo::new();
        r.init();
        r.git("worktree add ../linked other");
        for root in [&r.root, &r.dir.path().join("linked")] {
            let sub = root.join("sub");
            fs::create_dir(&sub).unwrap();
            let obs = observe(&sub, &r.home).unwrap();
            let guard = acquire(&sub, &r.home, &r.tx, &obs).unwrap();
            let lock = shadow::isolated_git_cmd(None, &r.home)
                .current_dir(&sub)
                .args(["rev-parse", "--git-path", "index.lock"])
                .output()
                .unwrap();
            let path = sub.join(String::from_utf8(lock.stdout).unwrap().trim());
            assert!(path.is_file());
            drop(guard);
            assert!(!path.exists());
        }
    }
    #[test]
    fn foreign_locks_never_removed() {
        let r = Repo::new();
        r.init();
        let obs = r.read();
        let path = r.root.join(".git/index.lock");
        let guard = r.lock();
        fs::write(&path, "foreign").unwrap();
        assert!(guard.release().is_err());
        assert!(acquire(&r.root, &r.home, &r.tx, &obs).is_err());
        assert_eq!(fs::read(&path).unwrap(), b"foreign");
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(observe(&r.root, &r.home).is_err());
        assert!(path.is_dir());
        #[cfg(unix)]
        {
            fs::remove_dir(&path).unwrap();
            std::os::unix::fs::symlink("missing", &path).unwrap();
            assert!(observe(&r.root, &r.home).is_err());
            assert!(path.is_symlink());
        }
    }
    #[test]
    fn failed_write_never_publishes_a_lock() {
        let r = Repo::new();
        r.init();
        let before = contents(&r.root, false);
        fs::write(r.tx.join("fail-write"), b"").unwrap();
        assert!(acquire(&r.root, &r.home, &r.tx, &r.read()).is_err());
        assert_eq!(before, contents(&r.root, false));
        assert!(!r.tx.join(RECORD).exists());
        r.git("switch other");
    }
    #[test]
    fn competing_lock_wins_before_rename() {
        let r = Repo::new();
        r.init();
        let path = r.root.join(".git/index.lock");
        let record = Record {
            parent_id: id(path.parent().unwrap()).unwrap(),
            path: canonical(path.parent().unwrap())
                .unwrap()
                .join("index.lock"),
            token: uuid::Uuid::new_v4(),
            at: 0,
        };
        let temp = record.parent().unwrap().join(record.temporary_name());
        let file = fs::File::create_new(&temp).unwrap();
        fs::write(&path, "foreign").unwrap();
        assert_eq!(record.publish(&r.tx, file).unwrap_err().code, "busy");
        record.discard_temporary().unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"foreign");
        assert!(!temp.exists());
    }
    #[test]
    fn warning_only_matters_for_unsuccessful_queries() {
        let r = Repo::new();
        r.init();
        r.git("config core.fsyncObjectFiles true");
        // 較新的 Git 不再為上面那個舊設定印警告，另用不認得的值觸發。
        r.git("config core.fsync bogus");
        let git = Git {
            root: &r.root,
            top: &r.root,
            home: &r.home,
        };
        assert_eq!(
            git.get(&["symbolic-ref", "-q", "HEAD"]).unwrap(),
            "refs/heads/main"
        );
        assert!(git
            .query(&["symbolic-ref", "-q", "refs/heads/main"], true)
            .is_err());
    }
    #[test]
    fn branch_check_cost_and_lock_ownership() {
        let r = Repo::new();
        r.init();
        let guard = r.lock();
        for (label, check) in [
            ("full", Guard::verify as fn(&Guard) -> Result<()>),
            ("light", Guard::verify_branch),
        ] {
            let start = std::time::Instant::now();
            for _ in 0..50 {
                check(&guard).unwrap()
            }
            eprintln!(
                "branch check {label}: {:?}/call (50 calls)",
                start.elapsed() / 50
            );
        }
        fs::write(r.root.join(".git/index.lock"), "foreign").unwrap();
        assert!(guard.verify_branch().is_err());
    }
    #[test]
    fn crash_cleanup() {
        if let Some(dir) = std::env::var_os("POOL_LOCK_TEST_CHILD") {
            let base = PathBuf::from(dir);
            let root = base.join("source");
            let home = base.join("home");
            let obs = observe(&root, &home).unwrap();
            acquire(&root, &home, &base.join("tx"), &obs)
                .unwrap()
                .release()
                .unwrap();
            panic!("missed checkpoint");
        }
        for phase in [
            "record",
            "temporary",
            "partial",
            "renamed",
            "created",
            "release",
        ] {
            let r = Repo::new();
            r.init();
            let before = contents(&r.root, false);
            let mut child = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "pool::branch::tests::crash_cleanup"])
                .env("POOL_LOCK_TEST_CHILD", r.dir.path())
                .env("POOL_LOCK_PHASE", phase)
                .spawn()
                .unwrap();
            let start = std::time::Instant::now();
            while !r.tx.join("checkpoint").exists() {
                if start.elapsed().as_secs() > 10 || child.try_wait().unwrap().is_some() {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!("{phase}");
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            child.kill().unwrap();
            child.wait().unwrap();
            let record: Record = journal::read_json(&r.tx.join(RECORD)).unwrap();
            if matches!(phase, "record" | "temporary" | "partial") {
                assert!(!record.path.exists());
            } else {
                assert_eq!(fs::read_to_string(&record.path).unwrap(), record.marker());
            }
            cleanup(&r.tx).unwrap();
            cleanup(&r.tx).unwrap();
            assert_eq!(contents(&r.root, false), before);
            r.git("switch other");
        }
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn different_owner_is_trusted_only_at_the_worktree() {
        use std::os::unix::fs::chown;
        let r = Repo::new();
        r.init();
        if unsafe { libc::geteuid() } != 0 {
            eprintln!("different owner needs root");
            return;
        }
        chown(&r.root, Some(65534), None).unwrap();
        chown(r.root.join(".git"), Some(65534), None).unwrap();
        assert_eq!(r.read().state, State::Branch("main".into()));
    }

    #[test]
    fn stale_record_does_not_remove_a_replacement() {
        let r = Repo::new();
        r.init();
        let mut guard = r.lock();
        let record = guard.owner.take().unwrap();
        fs::remove_file(&record.path).unwrap();
        fs::write(&record.path, format!("tap-pool:{}\n", uuid::Uuid::new_v4())).unwrap();
        let before = contents(&r.root, false);
        cleanup(&r.tx).unwrap();
        assert!(!recorded(&r.tx), "自己的鎖已不在，紀錄不可永遠留著");
        assert_eq!(contents(&r.root, false), before);
        #[cfg(unix)]
        {
            fs::remove_file(&record.path).unwrap();
            let target = r.tx.join("foreign");
            fs::write(&target, record.marker()).unwrap();
            std::os::unix::fs::symlink(&target, &record.path).unwrap();
            journal::save_json(&r.tx.join(RECORD), &record).unwrap();
            cleanup(&r.tx).unwrap();
            assert!(!recorded(&r.tx));
            assert!(record.path.is_symlink());
            assert_eq!(fs::read_to_string(&target).unwrap(), record.marker());
        }
    }
}
