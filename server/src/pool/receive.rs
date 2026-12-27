//! receive-pack 與 quarantine 裡的 pre-receive。只有通過完整檢查並持久化 PREPARED 才允許更新引用。

use super::{
    branch, frame,
    history::ObservedSource,
    journal::{self, Artifacts, Blob, Item, Journal, Phase},
    shadow::{self, FolderLockGuard, SharePaths, DEFAULT_LOCK_TIMEOUT},
    shares::{self, ShareRecord},
    snapshot::{DiskGitignore, ExcludeRules, RootIdentity},
    tree_io::{self, Root},
    writeback, Limits, PoolError,
};
use crate::{storage::now, AppState};
#[cfg(unix)]
use rustix::fs::{flock, FlockOperation};
use serde::{Deserialize, Serialize};
#[cfg(unix)]
use std::os::{
    fd::{AsFd, AsRawFd},
    unix::{fs::OpenOptionsExt, process::CommandExt},
};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

#[cfg(all(test, unix))]
mod tests;

const ZERO: &str = "0000000000000000000000000000000000000000";
const STREAM_ENV: &str = "TAP_CODE_POOL_STREAM";
const MAX_COMMITS: usize = 1000;
const MAX_TREE_RECORD: u64 = 16 * 1024;

#[derive(Serialize, Deserialize)]
pub(super) struct Context {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_head: Option<String>,
    /// 這個分支在 READY 公告的 tip；推送只能接在它後面。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tip: Option<String>,
    /// 快照時的來源（共享根、倉庫、分支）。取鎖後重新觀測，不同就拒絕。還沒升級的舊共享沒有。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    source: Option<branch::Observation>,
    /// 共享的格式：1 起一定有來源的觀測結果，缺少時不可當成舊格式處理。
    format: u64,

    id: String,
    share: String,
    path: String,
    identity: RootIdentity,
    epoch: u64,
    pub(super) local: String,
    excludes: Vec<String>,
    #[serde(default)]
    use_gitignore: bool,
    backend: String,
    device: String,
    session: Option<String>,
    max_file_bytes: u64,
    max_share_bytes: u64,
}

impl Context {
    fn limits(&self) -> Limits {
        Limits {
            max_file_bytes: self.max_file_bytes,
            max_share_bytes: self.max_share_bytes,
        }
    }

    /// 沒有分支的舊格式只可能是 `main`。
    fn branch_name(&self) -> &str {
        self.branch.as_deref().unwrap_or("main")
    }
}

/// 沒有收下的原因：hook 寫進這次傳輸的目錄，後端對帳時讀出，經 EXIT 與結果查詢傳到 B。
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Refusal {
    pub code: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    old: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    new: Option<String>,
}

const REFUSED: &str = "refused.json";

impl Refusal {
    /// 來源的狀態造成的拒絕（不是推送內容有誤）：斷線之後以傳輸標識查詢也要說得出原因，所以另外記一筆。
    fn worth_recording(&self) -> bool {
        [frame::codes::BRANCH_MISMATCH, frame::codes::BUSY].contains(&self.code.as_str())
    }

    fn record(&self, state: &AppState, c: &Context) -> Result<(), PoolError> {
        let at = now();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT OR IGNORE INTO pool_transactions
                 (id,share_id,state,old,new,backend_id,device_id,session,stream,items,message,created_at,updated_at,branch)
                 VALUES (?1,?2,'aborted',?3,?4,?5,?6,?7,?1,'[]',?8,?9,?9,?10)",
                rusqlite::params![
                    c.id, c.share, self.old, self.new, c.backend, c.device, c.session,
                    self.message, at, self.branch
                ],
            )
            .map(|_| ())
            .map_err(PoolError::internal)
    }
}

/// 測試的注入點；正式程式不做任何事。
#[inline]
pub(super) fn at(_point: &str) {
    #[cfg(all(test, unix))]
    tests::reached(_point);
    #[cfg(test)]
    super::portable_tests::reached(_point);
}

#[cfg(unix)]
pub(super) fn lock_file(path: &Path) -> Result<File, PoolError> {
    OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .and_then(|file| {
            if file.metadata()?.is_file() {
                Ok(file)
            } else {
                Err(std::io::Error::other("锁文件格式有误"))
            }
        })
        .map_err(PoolError::internal)
}

#[cfg(windows)]
pub(super) fn lock_file(path: &Path) -> Result<File, PoolError> {
    match OpenOptions::new().read(true).write(true).open(path) {
        Ok(file) => {
            if !crate::system::access::verify_private_path(path, false).unwrap_or(false) {
                let _ = crate::system::access::set_mode(path, 0o600);
            }
            Ok(file)
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            match crate::system::access::private_file(path) {
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(PoolError::internal(e)),
            }
            OpenOptions::new()
                .read(true)
                .write(true)
                .open(path)
                .map_err(PoolError::internal)
        }
        Err(err) => Err(PoolError::internal(err)),
    }
}

/// Windows 接收監督程序留下的私有 Job 紀錄。
#[cfg(windows)]
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SupervisorRecord {
    job_name: String,
    stream: String,
    session_id: u32,
}

#[cfg(windows)]
fn verify_no_active_supervisors(paths: &SharePaths) -> Result<(), PoolError> {
    let Ok(entries) = fs::read_dir(&paths.streams_dir) else {
        return Ok(());
    };
    let my_session = super::win_fs::current_session_id().map_err(PoolError::internal)?;
    for entry in entries.flatten() {
        let rec_path = entry.path().join("supervisor.json");
        if !rec_path.try_exists().map_err(PoolError::internal)? {
            continue;
        }
        let rec: SupervisorRecord = journal::read_json(&rec_path)?;
        // 跨 Windows 登入工作階段不能把「找不到 Job」當成接收已結束，必須維持封鎖。
        if rec.session_id != my_session {
            return Err(PoolError::conflict(
                "blocked",
                "上次接收属于其他登录会话，无法确认是否已结束",
            ));
        }
        match crate::system::job::Job::open(&rec.job_name) {
            Ok(job) => match job.members() {
                Ok(members) if members.is_empty() => {}
                Ok(_) => return Err(PoolError::busy()),
                Err(_) => {
                    return Err(PoolError::conflict("blocked", "无法确认上次接收任务的状态"));
                }
            },
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => {
                return Err(PoolError::conflict("blocked", "无法读取上次接收任务的状态"));
            }
        }
    }
    Ok(())
}

/// 執行內核要結束時，最多再等接收的後代多久。
const HALTED_PATIENCE: Duration = Duration::from_secs(3);

pub(super) struct ReceiveLock {
    file: File,
    /// 子程序也拿著同一份描述：在這裡解鎖會連它們的一起放開，所以只關閉自己的描述符，等最後一個後代離開。
    #[cfg(unix)]
    shared: bool,
}

impl ReceiveLock {
    fn new(file: File) -> Self {
        Self {
            file,
            #[cfg(unix)]
            shared: false,
        }
    }
}

impl Drop for ReceiveLock {
    fn drop(&mut self) {
        #[cfg(unix)]
        if !self.shared {
            let _ = flock(&self.file, FlockOperation::Unlock);
        }
        #[cfg(windows)]
        let _ = super::win_fs::unlock_exclusive(&self.file);
    }
}

pub(super) fn receive_lock(
    paths: &SharePaths,
    timeout: Duration,
) -> Result<ReceiveLock, PoolError> {
    receive_lock_unless(paths, timeout, || false)
}

/// `give_up` 成立時不再等，立刻回 `busy`。
fn receive_lock_unless(
    paths: &SharePaths,
    timeout: Duration,
    give_up: impl Fn() -> bool,
) -> Result<ReceiveLock, PoolError> {
    let lock = lock_file(&paths.receive_lock)?;
    let until = Instant::now() + timeout;
    loop {
        #[cfg(unix)]
        match flock(&lock, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => return Ok(ReceiveLock::new(lock)),
            Err(rustix::io::Errno::INTR) => continue,
            Err(rustix::io::Errno::AGAIN) if Instant::now() < until && !give_up() => {
                std::thread::sleep(Duration::from_millis(25))
            }
            Err(rustix::io::Errno::AGAIN) => return Err(PoolError::busy()),
            Err(error) => return Err(PoolError::internal(format!("无法锁定接收程序：{error}"))),
        }
        #[cfg(windows)]
        match super::win_fs::try_lock_exclusive(&lock) {
            Ok(true) => match verify_no_active_supervisors(paths) {
                Ok(()) => return Ok(ReceiveLock::new(lock)),
                Err(err) if err.code == "busy" && Instant::now() < until && !give_up() => {
                    let _ = super::win_fs::unlock_exclusive(&lock);
                    std::thread::sleep(Duration::from_millis(25));
                }
                Err(err) => {
                    let _ = super::win_fs::unlock_exclusive(&lock);
                    return Err(err);
                }
            },
            Ok(false) if Instant::now() < until && !give_up() => {
                std::thread::sleep(Duration::from_millis(25))
            }
            Ok(false) => return Err(PoolError::busy()),
            Err(error) => return Err(PoolError::internal(format!("无法锁定接收程序：{error}"))),
        }
    }
}

pub(super) struct Gate(PathBuf);

impl Gate {
    fn lock(&self) -> Result<ReceiveLock, PoolError> {
        let lock = lock_file(&self.0.join("gate.lock"))?;
        loop {
            #[cfg(unix)]
            match flock(&lock, FlockOperation::LockExclusive) {
                Ok(()) => return Ok(ReceiveLock::new(lock)),
                Err(rustix::io::Errno::INTR) => continue,
                Err(err) => return Err(PoolError::internal(format!("无法锁定接收状态：{err}"))),
            }
            #[cfg(windows)]
            match super::win_fs::try_lock_exclusive(&lock) {
                Ok(true) => return Ok(ReceiveLock::new(lock)),
                Ok(false) => std::thread::sleep(Duration::from_millis(10)),
                Err(err) => return Err(PoolError::internal(format!("无法锁定接收状态：{err}"))),
            }
        }
    }

    fn mark(&self, name: &str) -> Result<(), PoolError> {
        let marker = self.0.join(name);
        #[cfg(unix)]
        let res = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(marker);
        #[cfg(windows)]
        let res = crate::system::access::private_file(&marker);
        match res {
            Ok(_) => Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
            Err(err) => Err(PoolError::internal(format!("无法保存接收状态：{err}"))),
        }
    }

    fn enter(&self) -> Result<(), PoolError> {
        let _lock = self.lock()?;
        if self
            .0
            .join("cancelled")
            .try_exists()
            .map_err(PoolError::internal)?
        {
            return Err(refusal("传输已取消"));
        }
        self.mark("entered")
    }

    /// 和 hook 共用鎖：取消先寫標記，避免信號送達前 hook 越過提交點。
    pub(super) fn may_stop(&self) -> bool {
        let check = || -> Result<bool, PoolError> {
            let lock = lock_file(&self.0.join("gate.lock"))?;
            #[cfg(unix)]
            flock(&lock, FlockOperation::NonBlockingLockExclusive).map_err(PoolError::internal)?;
            #[cfg(windows)]
            if !super::win_fs::try_lock_exclusive(&lock).map_err(PoolError::internal)? {
                return Ok(false);
            }
            let _guard = ReceiveLock::new(lock);
            if self
                .0
                .join("entered")
                .try_exists()
                .map_err(PoolError::internal)?
            {
                return Ok(false);
            }
            self.mark("cancelled")?;
            Ok(true)
        };
        if check().unwrap_or(false) {
            true
        } else {
            crate::log_info!("已进入接收提交或无法确认接收状态，等待结果");
            false
        }
    }
}

/// 在 receive.lock 下核對本流新增的 Git 暫存，不靠檔名前綴清掉原先已存在的目錄。
#[derive(Deserialize, Serialize)]
struct Scratch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    source_head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tip: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    epoch: Option<u64>,

    quarantine: HashSet<String>,
    /// 這個分支的引用鎖在接收之前就存在（欄位名稱沿用只有 `main` 時的寫法）。
    main_lock_existed: bool,
}

fn ref_lock(paths: &SharePaths, branch: Option<&str>) -> PathBuf {
    paths
        .shadow_git
        .join(format!("refs/heads/{}.lock", branch.unwrap_or("main")))
}

fn quarantine_dirs(paths: &SharePaths) -> Result<HashSet<String>, PoolError> {
    let mut result = HashSet::new();
    for entry in fs::read_dir(paths.shadow_git.join("objects")).map_err(PoolError::internal)? {
        let entry = entry.map_err(PoolError::internal)?;
        if let Some(name) = entry
            .file_name()
            .to_str()
            .filter(|s| s.starts_with("tmp_objdir-incoming-"))
        {
            if entry.file_type().map_err(PoolError::internal)?.is_dir() {
                result.insert(name.into());
            }
        }
    }
    Ok(result)
}

impl Scratch {
    fn record(paths: &SharePaths, context: &Context) -> Result<Self, PoolError> {
        Ok(Self {
            branch: context.branch.clone(),
            versioned: context.versioned,
            source_head: context.source_head.clone(),
            tip: context.tip.clone(),
            epoch: Some(context.epoch),
            quarantine: quarantine_dirs(paths)?,
            main_lock_existed: ref_lock(paths, context.branch.as_deref())
                .try_exists()
                .map_err(PoolError::internal)?,
        })
    }

    fn clean(&self, paths: &SharePaths) -> Result<(), PoolError> {
        let objects = paths.shadow_git.join("objects");
        let mut changed = false;
        for name in quarantine_dirs(paths)?.difference(&self.quarantine) {
            shadow::remove_dir_safe(&objects.join(name)).map_err(PoolError::internal)?;
            changed = true;
        }
        if changed {
            shadow::fsync_dir(&objects).map_err(PoolError::internal)?;
        }
        if !self.main_lock_existed {
            let lock = ref_lock(paths, self.branch.as_deref());
            match fs::symlink_metadata(&lock) {
                Ok(meta) if meta.is_file() => {
                    fs::remove_file(&lock).map_err(PoolError::internal)?;
                    shadow::fsync_dir(lock.parent().unwrap()).map_err(PoolError::internal)?;
                }
                Ok(_) => return Err(PoolError::internal("分支锁文件格式有误")),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
                Err(error) => return Err(PoolError::internal(error)),
            }
        }
        Ok(())
    }
}

pub(super) fn clean_interrupted_receive(paths: &SharePaths) -> Result<(), PoolError> {
    for entry in fs::read_dir(&paths.streams_dir).map_err(PoolError::internal)? {
        let entry = entry.map_err(PoolError::internal)?;
        if !entry.file_type().map_err(PoolError::internal)?.is_dir()
            || !entry.file_name().to_str().is_some_and(frame::valid_id)
        {
            continue;
        }
        let record = entry.path().join("git-scratch.json");
        if record.try_exists().map_err(PoolError::internal)? {
            let saved: Scratch = journal::read_json(&record)?;
            saved.clean(paths)?;
        }
        shadow::remove_dir_safe(&entry.path()).map_err(PoolError::internal)?;
    }
    Ok(())
}

// 準備中斷或啟動前撤銷時也清除此流目錄；一旦可能已 spawn，就留給對帳或重啟。
struct StreamDirectory {
    path: PathBuf,
    started: std::sync::atomic::AtomicBool,
}
impl Drop for StreamDirectory {
    fn drop(&mut self) {
        if !self.started.load(std::sync::atomic::Ordering::Relaxed) {
            let _ = shadow::remove_dir_safe(&self.path);
        }
    }
}

pub(super) struct Receive {
    pub(super) paths: SharePaths,
    pub(super) head: Option<String>,
    pub(super) source: frame::BranchInfo,
    pub(super) share: ShareRecord,
    pub(super) gate: Gate,
    /// 對帳後才有：這次推送沒有收下的原因。
    pub(super) refusal: Option<Refusal>,
    directory: StreamDirectory,
    id: String,
    before: Scratch,
    receive: Option<ReceiveLock>,
    /// 組長結束後，最多等它的後代多久。
    patience: Duration,
    #[cfg(windows)]
    data_dir: PathBuf,
    // 從快照一直持有到最後一則 EXIT 已送出。
    _folder: FolderLockGuard,
}

impl Receive {
    pub(super) fn prepare(
        state: &AppState,
        id: &str,
        stream: &str,
        backend: String,
        device: String,
        session: Option<String>,
        authorize: impl FnOnce() -> Result<(), PoolError>,
    ) -> Result<Self, PoolError> {
        let data = shares::data_dir(&state.store)?;
        let paths = SharePaths::for_share(&data, id);
        let folder = shadow::acquire_existing_folder_lock(id, &paths, DEFAULT_LOCK_TIMEOUT)?;
        let share = shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)?;
        shares::ensure_allows_snapshot(&share, &super::local_name(state))?;
        super::recover::check_not_blocked(&paths)?;
        authorize()?;
        let receive = receive_lock(&paths, DEFAULT_LOCK_TIMEOUT)?;
        // 上一次接收若留下自己的鎖，快照會把它當成別人的 Git 操作而一直回 busy。
        super::recover::clean_source_locks(&paths);
        let limits = Limits::from_env();
        let (snapshot, observed) =
            shares::snapshot_for_receive(state, &share, &paths, limits, stream)?;
        // 之後一律用快照提交後的資料列；分支、tip 與來源只取自這次快照。
        let share = shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)?;
        let (branch, versioned, source_head, source) = match observed {
            Some((
                ObservedSource::Active {
                    branch,
                    versioned,
                    source_head,
                },
                source,
            )) => (Some(branch), Some(versioned), source_head, Some(source)),
            Some((ObservedSource::Paused(_), _)) => {
                return Err(PoolError::internal("接收前的快照缺少目标分支"))
            }
            None if share.format == 0 => (None, None, None, None),
            None => return Err(PoolError::internal("接收前的快照缺少来源分支")),
        };
        let gate = Gate(paths.streams_dir.join(stream));
        let directory = StreamDirectory {
            path: gate.0.clone(),
            started: Default::default(),
        };
        shadow::ensure_dir_0700(&gate.0)?;
        let context = Context {
            branch,
            versioned,
            source_head,
            tip: snapshot.head.clone(),
            source,
            format: share.format,
            id: stream.into(),
            share: id.into(),
            path: share.path.clone(),
            identity: share.identity(),
            epoch: share.epoch,
            local: super::local_name(state),
            excludes: share.excludes.clone(),
            use_gitignore: share.use_gitignore,
            backend,
            device,
            session: session.filter(|s| frame::valid_id(s)),
            max_file_bytes: limits.max_file_bytes,
            max_share_bytes: limits.max_share_bytes,
        };
        journal::save_json(&gate.0.join("context.json"), &context)?;
        let before = Scratch::record(&paths, &context)?;
        journal::save_json(&gate.0.join("git-scratch.json"), &before)?;
        shadow::fsync_dir(&paths.streams_dir).map_err(PoolError::internal)?;
        Ok(Self {
            paths,
            head: snapshot.head,
            source: snapshot.source,
            share,
            gate,
            refusal: None,
            directory,
            id: stream.into(),
            before,
            receive: Some(receive),
            patience: DEFAULT_LOCK_TIMEOUT,
            #[cfg(windows)]
            data_dir: data,
            _folder: folder,
        })
    }

    pub(super) fn command(&mut self) -> Command {
        self.directory
            .started
            .store(true, std::sync::atomic::Ordering::Relaxed);
        #[cfg(unix)]
        {
            let mut command =
                shadow::isolated_git_cmd(Some(&self.paths.shadow_git), &self.paths.git_home);
            command
                .args(["-c", "receive.hideRefs=refs/tap/", "receive-pack"])
                .arg(&self.paths.shadow_git)
                .env(STREAM_ENV, &self.gate.0)
                .env(super::ENABLED_ENV, "1")
                .env("GIT_NO_REPLACE_OBJECTS", "1");
            let receive = self.receive.as_mut().expect("持有接收鎖");
            receive.shared = true;
            let fd = receive.file.as_raw_fd();
            // SAFETY：閉包只呼叫 async-signal-safe fcntl；Receive 持有 File 直到命令結束。
            unsafe {
                command.pre_exec(move || {
                    if libc::fcntl(fd, libc::F_SETFD, 0) == -1 {
                        return Err(std::io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
            command
        }
        #[cfg(windows)]
        {
            // Windows 改由獨立同使用者的 receive-supervisor 持有 receive.lock 與具名私有 Job 直到 Git 樹清空；
            // Core 先交出接收鎖（仍持有 folder.lock），待監督程序退出後 settle() 重新確認 receive.lock。
            drop(self.receive.take());
            let mut command = Command::new(shares::server_program_path());
            command.env_clear();
            for keep in ["SystemRoot", "SystemDrive", "ComSpec", "PATH", "Path"] {
                if let Some(val) = std::env::var_os(keep) {
                    command.env(keep, val);
                }
            }
            let data =
                crate::winpath::strip_verbatim(&self.data_dir.to_string_lossy()).into_owned();
            command
                .arg("--data-dir")
                .arg(&data)
                .args(["pool", "receive-supervisor", &self.share.id, &self.id])
                .env(STREAM_ENV, &self.gate.0)
                .env(super::ENABLED_ENV, "1")
                .env("GIT_NO_REPLACE_OBJECTS", "1");
            command
        }
    }

    pub(super) fn settle(&mut self, state: &AppState) -> Result<Option<Journal>, PoolError> {
        self.settle_with_hook(state, |_, _| Ok(()))
    }

    fn settle_with_hook(
        &mut self,
        state: &AppState,
        hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
    ) -> Result<Option<Journal>, PoolError> {
        drop(self.receive.take());
        // 拿得到鎖才代表 Git 的後代都已離開：在那之前不清理、不認領，也不寫回。
        let halted = state.pool_flows.halted();
        let halted = || halted.load(std::sync::atomic::Ordering::SeqCst);
        // 停止時整組已收到 SIGKILL，多半馬上就離開；離不開的留給下次啟動，不佔住結束的時限。
        let started = Instant::now();
        let give_up = || halted() && started.elapsed() >= HALTED_PATIENCE;
        let _receive =
            receive_lock_unless(&self.paths, self.patience, give_up).map_err(|error| {
                if error.code != frame::codes::BUSY {
                    error
                } else if halted() {
                    PoolError::conflict(super::flows::HALTED, super::flows::STOPPING)
                } else {
                    PoolError::new(
                        error.status,
                        error.code,
                        "接收程序仍未退出，退出后会自动继续",
                    )
                }
            })?;
        self.before.clean(&self.paths)?;
        let artifacts = Artifacts::new(&self.paths, &self.id);
        let result = super::recover::settle_with_hook(
            state,
            &self.share,
            &self.paths,
            &artifacts,
            &self.id,
            hook,
        );
        if matches!(result, Ok(None)) {
            // 沒有日誌卻已更新引用時，不能讓後續的快照覆寫成果。只跟這次推送自己的分支與起點比較。
            let branch = self.before.branch.as_deref().unwrap_or("main");
            if shadow::read_head(&self.paths, branch)? != self.head {
                super::recover::fail_closed(state, &self.paths, &self.share.id);
                return Err(PoolError::internal("共享分支已更新，但缺少写回记录"));
            }
            self.refusal = journal::read_json(&self.gate.0.join(REFUSED)).ok();
            if let Some(refusal) = self.refusal.as_ref().filter(|r| r.worth_recording()) {
                let saved = journal::read_json::<Context>(&self.gate.0.join("context.json"))
                    .and_then(|context| refusal.record(state, &context));
                if let Err(error) = saved {
                    crate::log_warn!("无法保存未收下推送的原因：{}", error.code);
                }
            }
        }
        if result.is_ok() {
            if shadow::remove_dir_safe(&self.gate.0).is_ok() {
                let _ = shadow::fsync_dir(&self.paths.streams_dir);
            }
        }
        result
    }
}

/// Windows 獨立接收監督程序（`tap-code-server.exe pool receive-supervisor <share> <stream>`）：
/// 持有 `receive.lock` 與具名私有不可 breakaway Job（`KILL_ON_JOB_CLOSE`），記錄 `supervisor.json`，
/// 啟動隔離的 `git receive-pack` 並等待整個 Job 清空才釋放鎖檔。
#[cfg(windows)]
pub fn run_receive_supervisor(data: &Path, share: &str, stream: &str) -> i32 {
    match run_receive_supervisor_inner(data, share, stream) {
        Ok(code) => code,
        Err(err) => {
            eprintln!("拒绝：{}", err.message);
            1
        }
    }
}

#[cfg(windows)]
fn run_receive_supervisor_inner(data: &Path, share: &str, stream: &str) -> Result<i32, PoolError> {
    if !super::a_available() || !frame::valid_id(share) || !frame::valid_id(stream) {
        return Err(refusal("共享文件夹未开启或标识有误"));
    }
    let data = data.canonicalize().map_err(PoolError::internal)?;
    let data = PathBuf::from(crate::winpath::strip_verbatim(&data.to_string_lossy()).into_owned());
    let paths = SharePaths::for_share(&data, share);
    let stream_dir = paths.streams_dir.join(stream);
    if !stream_dir.is_dir() {
        return Err(refusal("缺少接收状态"));
    }
    let _rx_lock = receive_lock(&paths, DEFAULT_LOCK_TIMEOUT)?;
    let job = crate::system::job::Job::create(&format!("pool-rx-{stream}"))
        .map_err(|e| PoolError::internal(format!("创建接收 Job 失败：{e}")))?;
    job.set_limits(true)
        .map_err(|e| PoolError::internal(format!("设置接收 Job 限制失败：{e}")))?;
    let job_name = job
        .name()
        .ok_or_else(|| PoolError::internal("接收 Job 缺少名称"))?
        .to_string();
    let session_id = super::win_fs::current_session_id().map_err(PoolError::internal)?;
    let rec_path = stream_dir.join("supervisor.json");
    journal::save_json(
        &rec_path,
        &SupervisorRecord {
            job_name,
            stream: stream.to_string(),
            session_id,
        },
    )?;

    let shadow_arg = PathBuf::from(
        crate::winpath::strip_verbatim(&paths.shadow_git.to_string_lossy()).into_owned(),
    );
    let mut cmd = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(["-c", "receive.hideRefs=refs/tap/", "receive-pack"])
        .arg(&shadow_arg)
        .env(STREAM_ENV, &stream_dir)
        .env(super::ENABLED_ENV, "1")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    let exit_code = spawn_and_wait_in_job(&cmd, &job)?;
    // 等待整個 Job 內所有後代程序（含 index-pack、hook）全數退出後才釋放 receive.lock。
    let deadline = Instant::now() + Duration::from_secs(30);
    while Instant::now() < deadline {
        match job.members() {
            Ok(members) if members.is_empty() => break,
            Ok(_) => std::thread::sleep(Duration::from_millis(25)),
            Err(_) => break,
        }
    }
    let _ = fs::remove_file(&rec_path);
    let _ = shadow::fsync_dir(&stream_dir);
    Ok(exit_code)
}

#[cfg(all(test, windows))]
mod windows_tests;

#[cfg(windows)]
fn spawn_and_wait_in_job(cmd: &Command, job: &crate::system::job::Job) -> Result<i32, PoolError> {
    use std::ffi::OsStr;
    use std::mem::{size_of, zeroed};
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::Foundation::{
        CloseHandle, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, INVALID_HANDLE_VALUE,
    };
    use windows_sys::Win32::System::Console::{
        GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
    };
    use windows_sys::Win32::System::Threading::{
        CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
        InitializeProcThreadAttributeList, UpdateProcThreadAttribute, WaitForSingleObject,
        CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, INFINITE,
        LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_JOB_LIST,
        STARTF_USESTDHANDLES, STARTUPINFOEXW,
    };

    fn quote(arg: &OsStr) -> Vec<u16> {
        let u: Vec<u16> = arg.encode_wide().collect();
        if !u.is_empty()
            && !u
                .iter()
                .any(|&c| c == b' ' as u16 || c == b'\t' as u16 || c == b'"' as u16)
        {
            return u;
        }
        let mut out = vec![b'"' as u16];
        let mut bs = 0usize;
        for c in u {
            if c == b'\\' as u16 {
                bs += 1;
            } else if c == b'"' as u16 {
                out.extend(std::iter::repeat_n(b'\\' as u16, bs * 2 + 1));
                out.push(b'"' as u16);
                bs = 0;
            } else {
                out.extend(std::iter::repeat_n(b'\\' as u16, bs));
                bs = 0;
                out.push(c);
            }
        }
        out.extend(std::iter::repeat_n(b'\\' as u16, bs * 2));
        out.push(b'"' as u16);
        out
    }

    let mut cmdline = quote(cmd.get_program());
    for arg in cmd.get_args() {
        cmdline.push(b' ' as u16);
        cmdline.extend(quote(arg));
    }
    cmdline.push(0);

    let mut vars: BTreeMap<String, (std::ffi::OsString, std::ffi::OsString)> = BTreeMap::new();
    for (k, v) in cmd.get_envs() {
        let key = k.to_string_lossy().to_ascii_uppercase();
        if let Some(val) = v {
            vars.insert(key, (k.to_os_string(), val.to_os_string()));
        } else {
            vars.remove(&key);
        }
    }
    let mut env_block = Vec::new();
    for (_, (k, v)) in vars {
        env_block.extend(k.encode_wide());
        env_block.push(b'=' as u16);
        env_block.extend(v.encode_wide());
        env_block.push(0);
    }
    if env_block.is_empty() {
        env_block.push(0);
    }
    env_block.push(0);

    let mut attr_size = 0usize;
    unsafe { InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut attr_size) };
    let mut attr_buf = vec![0u64; attr_size.div_ceil(size_of::<u64>())];
    let list_ptr = attr_buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
    if unsafe { InitializeProcThreadAttributeList(list_ptr, 1, 0, &mut attr_size) } == 0 {
        return Err(PoolError::internal(std::io::Error::last_os_error()));
    }
    let mut job_list: [HANDLE; 1] = [job.raw_handle()];
    let updated = unsafe {
        UpdateProcThreadAttribute(
            list_ptr,
            0,
            PROC_THREAD_ATTRIBUTE_JOB_LIST as usize,
            job_list.as_mut_ptr().cast(),
            size_of::<HANDLE>(),
            null_mut(),
            null(),
        )
    };
    if updated == 0 {
        let err = std::io::Error::last_os_error();
        unsafe { DeleteProcThreadAttributeList(list_ptr) };
        return Err(PoolError::internal(err));
    }

    let mut si: STARTUPINFOEXW = unsafe { zeroed() };
    si.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
    si.lpAttributeList = list_ptr;
    // 帶 `CREATE_NO_WINDOW` 時子程序不會沿用上層的標準輸入輸出，要明確指定；否則 Git 接到新的隱藏主控台，收不到推送。
    let [input, output, errors] =
        [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE].map(|kind| {
            // SAFETY: 取得並標記的都是本程序自己的標準 handle，不轉移所有權。
            unsafe {
                let handle = GetStdHandle(kind);
                SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
                handle
            }
        });
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = input;
    si.StartupInfo.hStdOutput = output;
    si.StartupInfo.hStdError = errors;
    let mut pi: PROCESS_INFORMATION = unsafe { zeroed() };
    let ok = unsafe {
        CreateProcessW(
            null(),
            cmdline.as_mut_ptr(),
            null(),
            null(),
            1,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
            env_block.as_ptr().cast(),
            null(),
            &mut si.StartupInfo,
            &mut pi,
        )
    };
    unsafe { DeleteProcThreadAttributeList(list_ptr) };
    if ok == 0 {
        return Err(PoolError::internal(std::io::Error::last_os_error()));
    }
    if !pi.hThread.is_null() && pi.hThread != INVALID_HANDLE_VALUE {
        unsafe { CloseHandle(pi.hThread) };
    }
    let proc_handle = unsafe { OwnedHandle::from_raw_handle(pi.hProcess) };
    unsafe { WaitForSingleObject(proc_handle.as_raw_handle(), INFINITE) };
    let mut code = 1u32;
    let _ = unsafe { GetExitCodeProcess(proc_handle.as_raw_handle(), &mut code) };
    Ok(code as i32)
}

fn refusal(message: impl Into<String>) -> PoolError {
    PoolError::bad("receive_rejected", message)
}

/// 只由已啟動的接收程序呼叫；context 不含憑據，hook 不開啟 Core 資料庫。
pub(super) fn hook(data: &Path, share: &str, input: impl Read) -> Result<(), PoolError> {
    if !super::a_available() || !frame::valid_id(share) {
        return Err(refusal("共享文件夹未开启"));
    }
    let data = data.canonicalize().map_err(PoolError::internal)?;
    #[cfg(windows)]
    let data = PathBuf::from(crate::winpath::strip_verbatim(&data.to_string_lossy()).into_owned());
    let paths = SharePaths::for_share(&data, share);
    let state_dir = std::env::var_os(STREAM_ENV)
        .map(PathBuf::from)
        .ok_or_else(|| refusal("缺少接收状态"))?;
    let id = state_dir
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| frame::valid_id(s))
        .ok_or_else(|| refusal("接收状态有误"))?;
    let expected_stream = paths.streams_dir.join(id);
    #[cfg(windows)]
    let same_stream = crate::winpath::comparison_key(&state_dir.to_string_lossy())
        == crate::winpath::comparison_key(&expected_stream.to_string_lossy());
    #[cfg(not(windows))]
    let same_stream = state_dir == expected_stream;
    if !same_stream {
        return Err(refusal("接收状态有误"));
    }
    let gate = Gate(expected_stream.clone());
    gate.enter()?;
    let context: Context = journal::read_json(&expected_stream.join("context.json"))?;
    if context.share != share || context.id != id {
        return Err(refusal("接收状态有误"));
    }
    let mut update = None;
    let result = (|| {
        let git = Git::quarantine(&paths)?;
        let artifacts = Artifacts::new(&paths, id);
        let update = update.insert(parse_update(input)?);
        at("hook");
        prepare_commit(&git, &paths, &context, &artifacts, update)
    })();
    if let Err(error) = &result {
        let refusal = Refusal {
            code: error.code.into(),
            message: error.message.clone(),
            branch: update
                .as_ref()
                .and_then(|u| u.reference.strip_prefix("refs/heads/"))
                .map(str::to_owned),
            old: update.as_ref().and_then(|u| u.old.clone()),
            new: update.map(|u| u.new).filter(|new| tree_io::valid_oid(new)),
        };
        if let Err(error) = journal::save_json(&expected_stream.join(REFUSED), &refusal) {
            eprintln!("无法保存拒绝原因：{}", error.message);
        }
    }
    result
}

/// 兩個路徑是不是同一個目錄，只比對寫法。Git 給 hook 的物件區寫成 `…/shadow.git/./objects/…`，要先去掉其中的 `.`；
/// Windows 另外不分大小寫與分隔符。
fn same_dir(a: &Path, b: &Path) -> bool {
    #[cfg(windows)]
    {
        let key = |path: &Path| {
            let plain = PathBuf::from(&*crate::winpath::strip_verbatim(&path.to_string_lossy()));
            let clean: PathBuf = plain.components().collect();
            crate::winpath::comparison_key(&clean.to_string_lossy())
        };
        key(a) == key(b)
    }
    #[cfg(not(windows))]
    {
        a == b
    }
}

struct Git<'a> {
    paths: &'a SharePaths,
    quarantine: Option<PathBuf>,
    alternates: Option<std::ffi::OsString>,
}

impl<'a> Git<'a> {
    fn quarantine(paths: &'a SharePaths) -> Result<Self, PoolError> {
        let objects = paths.shadow_git.join("objects");
        let quarantine = std::env::var_os("GIT_OBJECT_DIRECTORY").map(PathBuf::from);
        let dir = quarantine.as_deref().unwrap_or(&objects);
        let same_objects = same_dir(dir, &objects);
        let parent_is_objects = dir
            .parent()
            .is_some_and(|parent| same_dir(parent, &objects));
        // git 在更新纯引用时未必建立隔離區。一般物件區也可用；不能脫離這座影子倉庫。
        if !same_objects
            && (!parent_is_objects
                || !dir.file_name().is_some_and(|name| {
                    name.as_encoded_bytes().starts_with(b"tmp_objdir-incoming-")
                }))
        {
            return Err(refusal("接收对象区有误"));
        }
        Ok(Self {
            paths,
            quarantine,
            alternates: std::env::var_os("GIT_ALTERNATE_OBJECT_DIRECTORIES"),
        })
    }

    fn command(&self) -> Command {
        let mut cmd = shadow::isolated_git_cmd(Some(&self.paths.shadow_git), &self.paths.git_home);
        if let Some(dir) = &self.quarantine {
            cmd.env("GIT_OBJECT_DIRECTORY", dir);
        }
        if let Some(alts) = &self.alternates {
            cmd.env("GIT_ALTERNATE_OBJECT_DIRECTORIES", alts);
        }
        cmd.env("GIT_NO_REPLACE_OBJECTS", "1");
        cmd
    }

    fn output(&self, args: &[&str]) -> Result<Vec<u8>, PoolError> {
        let mut command = self.command();
        command.args(args);
        shadow::run_git_checked(command, "git")
    }
}

struct Update {
    old: Option<String>,
    new: String,
    reference: String,
}

fn parse_update(input: impl Read) -> Result<Update, PoolError> {
    let mut raw = Vec::new();
    input
        .take(8193)
        .read_to_end(&mut raw)
        .map_err(PoolError::internal)?;
    let text = std::str::from_utf8(&raw).map_err(|_| refusal("引用更新格式有误"))?;
    let rest = text
        .strip_suffix('\n')
        .ok_or_else(|| refusal("一次只能更新一个引用"))?;
    if rest.contains('\n') || raw.len() > 8192 {
        return Err(refusal("一次只能更新一个引用"));
    }
    let fields: Vec<_> = rest.split(' ').collect();
    let [old, new, reference] = fields.as_slice() else {
        return Err(refusal("引用更新格式有误"));
    };
    Ok(Update {
        old: (*old != ZERO).then(|| old.to_string()),
        new: new.to_string(),
        reference: reference.to_string(),
    })
}

/// 只接受 OPEN 那次快照的分支。推來的是別的分支時，說清楚「A」在哪個分支：共享過的請使用者在「A」切換回去；
/// 從來沒有共享過的分支在「A」上不一定存在，改請推送方切換到目前的分支。
fn check_target(paths: &SharePaths, update: &Update, c: &Context) -> Result<(), PoolError> {
    let wanted = c.branch_name();
    if update.reference != format!("refs/heads/{wanted}") {
        if let Some(name) = update
            .reference
            .strip_prefix("refs/heads/")
            .filter(|_| c.versioned == Some(true))
        {
            // 讀不到就當成沒有共享過：只影響說明的寫法，一樣拒絕。
            if !matches!(shadow::read_head(paths, name), Ok(Some(_))) {
                return Err(PoolError::conflict(
                    frame::codes::BRANCH_MISMATCH,
                    format!("只能写入当前分支 {wanted}，请先切换到 {wanted} 再推送"),
                ));
            }
            return Err(branch::refuse_branch(
                &c.local,
                Some(&branch::State::Branch(wanted.into())),
                &super::names::escape_visible(name),
            ));
        }
        return Err(refusal(format!(
            "只接受 refs/heads/{wanted}，收到 {}",
            super::names::escape_visible(&update.reference)
        )));
    }
    if update.new == ZERO {
        return Err(refusal("不允许删除分支"));
    }
    if !tree_io::valid_oid(&update.new)
        || update
            .old
            .as_ref()
            .is_some_and(|old| !tree_io::valid_oid(old))
    {
        return Err(refusal("引用更新格式有误"));
    }
    Ok(())
}

fn prepare_commit(
    git: &Git<'_>,
    paths: &SharePaths,
    c: &Context,
    artifacts: &Artifacts,
    update: &Update,
) -> Result<(), PoolError> {
    let started = Instant::now();
    check_target(paths, update, c)?;
    let (old, new) = (update.old.as_deref(), update.new.as_str());
    if shadow::read_head(paths, c.branch_name())?.as_deref() != old
        || c.branch.is_some() && c.tip.as_deref() != old
    {
        return Err(refusal("只接受快进更新"));
    }
    let pinned = git.output(&["rev-parse", "--verify", &format!("{new}^{{commit}}")])?;
    if pinned.strip_suffix(b"\n") != Some(new.as_bytes()) {
        return Err(refusal("只接受提交对象"));
    }
    if let Some(old) = old {
        if !git
            .command()
            .args(["merge-base", "--is-ancestor", old, new])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map_err(PoolError::internal)?
            .success()
        {
            return Err(refusal("只接受快进更新"));
        }
    }
    let range = old.map_or_else(|| new.to_owned(), |old| format!("{old}..{new}"));
    let commits = git.output(&["rev-list", "--max-count=1001", &range])?;
    let commits = std::str::from_utf8(&commits).map_err(|_| refusal("提交格式有误"))?;
    if commits.lines().count() > MAX_COMMITS {
        return Err(refusal("一次推送的提交过多（上限 1000 个），请分批推送"));
    }
    // 每個分支是獨立起點。新提交裡又出現一個起點，代表推送方把別的分支（或別的倉庫）的歷史接了進來：收下之後，
    // 兩個分支就能互相快進，一次推送便會蓋掉另一個分支的內容。
    if c.branch.is_some() && old.is_some() {
        let roots = git.output(&["rev-list", "--max-parents=0", "--max-count=1", &range])?;
        if !roots.is_empty() {
            return Err(refusal(format!(
                "推送含有其他分支或其他仓库的历史，不能写入 {}",
                c.branch_name()
            )));
        }
    }
    // 事務目錄先落盤，鎖的紀錄才有依據；之後讀來源的規則、核對前像、備份都在鎖內。
    shadow::ensure_dir_0700(&artifacts.root)?;
    shadow::fsync_dir(&paths.recovery_dir).map_err(PoolError::internal)?;
    let result = lock_source(paths, c, artifacts).and_then(|guard| {
        at("locked");
        prepare_locked(git, paths, c, artifacts, &guard, old, new, commits, started)?;
        guard.hand_over();
        Ok(())
    });
    if result.is_err() && !artifacts.journal().exists() {
        // 鎖已隨憑證釋放；釋放失敗時再清一次，仍清不掉就連同紀錄留給下一次接收或重啟。
        let _ = branch::cleanup(&artifacts.root);
        if !branch::recorded(&artifacts.root) {
            let _ = shadow::remove_dir_safe(&artifacts.root);
        }
    }
    result
}

/// 鎖住來源的分支，並確認它還是 OPEN 那次快照的來源。
fn lock_source(
    paths: &SharePaths,
    c: &Context,
    artifacts: &Artifacts,
) -> Result<branch::Guard, PoolError> {
    let source = match &c.source {
        Some(source) => source,
        None if c.format == 0 => return Ok(branch::Guard::legacy()),
        None => return Err(refusal("缺少来源分支的记录，请重新推送")),
    };
    let root = Path::new(&c.path);
    branch::acquire(root, &paths.git_home, &artifacts.root, source).map_err(|error| {
        match error.code {
            frame::codes::BRANCH_MISMATCH => {
                branch::mismatch(root, &paths.git_home, &c.local, source)
            }
            frame::codes::BUSY => PoolError::new(
                error.status,
                error.code,
                format!(
                    "「{}」的仓库正被其他 Git 操作占用，这次推送没有收下，请稍后重试",
                    c.local
                ),
            ),
            _ => error,
        }
    })
}

#[allow(clippy::too_many_arguments)]
fn prepare_locked(
    git: &Git<'_>,
    paths: &SharePaths,
    c: &Context,
    artifacts: &Artifacts,
    guard: &branch::Guard,
    old: Option<&str>,
    new: &str,
    commits: &str,
    started: Instant,
) -> Result<(), PoolError> {
    let root = Root::open_with_modes(
        Path::new(&c.path),
        c.identity,
        &c.local,
        Some(&paths.modes_file),
    )?;
    let rules = ExcludeRules::compile(&c.excludes);
    // 按 A 端目前磁碟上的 .gitignore 與 .git/info/exclude 檢查（非推來的樹），
    // 確保推送方無法在同一次推送中修改 .gitignore 以繞過排除或忽略本機 .git/info/exclude；
    // B 修改 .gitignore 本身照常寫回，下一次快照與後續推送才套用新規則。
    #[cfg(unix)]
    let mut gitignore = DiskGitignore::open(root.as_fd(), c.use_gitignore);
    #[cfg(windows)]
    let mut gitignore = DiskGitignore::open(root.as_win_dir(), c.use_gitignore);
    for oid in commits.lines().filter(|&oid| oid != new) {
        visit_tree(git, oid, |path, _, _| {
            validate_path(path, &rules, &mut gitignore)
        })?;
    }
    validate_final(git, new, &rules, &mut gitignore, c.limits())?;
    let mut items = diff(git, old, new, &rules, &mut gitignore)?;
    #[cfg(windows)]
    for item in &items {
        if item.after.is_some() {
            if let Ok(parent) = root.parent(&item.path, None) {
                if parent.dir.conflicts_with_short_name(&parent.name)? {
                    return Err(refusal(format!(
                        "Windows 不支持此文件名（与已有短名称冲突）：{}",
                        super::names::escape_visible(&item.path)
                    )));
                }
            }
        }
    }
    let mut sizes = ObjectSizes::new(git)?;
    for item in &mut items {
        for blob in item.before.iter_mut().chain(&mut item.after) {
            blob.bytes = sizes.get(&blob.oid)?;
        }
    }
    writeback::remember_spellings(&root, &mut items)?;
    writeback::check_batch(&root, &items)?;
    writeback::preflight_space(&root, artifacts, &items)?;
    writeback::back_up(&root, artifacts, &items)?;
    at("backup");
    // 備份期間分支可能被不看索引鎖的操作改掉（`symbolic-ref`、`branch -m`）。
    if let Err(error) = guard.verify() {
        return Err(match (&c.source, error.code) {
            (Some(source), frame::codes::BRANCH_MISMATCH) => {
                branch::mismatch(Path::new(&c.path), &paths.git_home, &c.local, source)
            }
            _ => error,
        });
    }
    let created = now();
    Journal {
        branch: c.branch.clone(),
        versioned: c.versioned,
        source_head: c.source_head.clone(),
        source: c.source.as_ref().and_then(|s| s.repository().cloned()),
        adopted: None,
        reason: None,
        unblock: None,
        id: c.id.clone(),
        share: c.share.clone(),
        identity: c.identity,
        epoch: c.epoch,
        backend: c.backend.clone(),
        device: c.device.clone(),
        session: c.session.clone(),
        old: old.map(str::to_owned),
        new: new.to_owned(),
        phase: Phase::Prepared,
        resolution: None,
        resolved_head: None,
        skipped: Vec::new(),
        theirs: Vec::new(),
        completed: Vec::new(),
        received: false,
        check_ms: started.elapsed().as_millis() as u64,
        items,
        message: None,
        created_at: created,
        updated_at: created,
    }
    .save(artifacts)?;
    at("prepared");
    Ok(())
}

fn validate_path(
    path: &str,
    rules: &ExcludeRules,
    gitignore: &mut DiskGitignore<'_>,
) -> Result<(), PoolError> {
    if path.chars().any(char::is_control) {
        return Err(refusal(format!(
            "不允许的文件名：{}",
            super::names::escape_visible(path)
        )));
    }
    if !tree_io::valid_path(path) {
        return Err(refusal(format!("不允许的路径：{path}")));
    }
    #[cfg(windows)]
    super::names::validate_windows_path(path.as_bytes()).map_err(refusal)?;
    let (parents, leaf) = tree_io::split(path);
    let mut len = 0;
    for dir in parents.split('/').filter(|s| !s.is_empty()) {
        let parent_dir = if len == 0 { "" } else { &path[..len - 1] };
        len += dir.len();
        let dir_path = &path[..len];
        if rules.is_excluded(dir_path, dir, true)
            || gitignore.is_ignored_entry(parent_dir, dir_path, dir, true)
        {
            return Err(refusal(format!("路径在排除规则内：{path}")));
        }
        len += 1;
    }
    if rules.is_excluded(path, leaf, false)
        || gitignore.is_ignored_entry(parents, path, leaf, false)
    {
        return Err(refusal(format!("路径在排除规则内：{path}")));
    }
    Ok(())
}

fn parse_mode(mode: &str, path: &str) -> Result<u32, PoolError> {
    match mode {
        "100644" => Ok(0o100644),
        "100755" => Ok(0o100755),
        "120000" => Err(refusal(format!(
            "不允许符号链接：{}",
            super::names::escape_visible(path)
        ))),
        "160000" => Err(refusal(format!(
            "不允许子模块：{}",
            super::names::escape_visible(path)
        ))),
        _ => Err(refusal(format!(
            "不支持的文件类型：{}",
            super::names::escape_visible(path)
        ))),
    }
}

/// Git stdout 的每筆紀錄都有界，也不會因檢查提前失敗而留下子程序。
fn visit_records(
    command: Command,
    mut visit: impl FnMut(&[u8]) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    let mut child = GitChild::spawn(command.stdout_only(), false)?;
    let mut out = BufReader::new(child.0.stdout.take().expect("读取 git 输出"));
    let mut record = Vec::new();
    loop {
        record.clear();
        if (&mut out)
            .take(MAX_TREE_RECORD)
            .read_until(0, &mut record)
            .map_err(PoolError::internal)?
            == 0
        {
            break;
        }
        let content = record
            .strip_suffix(&[0])
            .ok_or_else(|| refusal("文件路径或对象记录过长"))?;
        visit(content)?;
    }
    if !child.0.wait().map_err(PoolError::internal)?.success() {
        return Err(refusal("无法读取提交对象"));
    }
    Ok(())
}

trait GitOutput {
    fn stdout_only(self) -> Self;
}
impl GitOutput for Command {
    fn stdout_only(mut self) -> Self {
        self.stdout(Stdio::piped()).stderr(Stdio::null());
        self
    }
}

fn visit_tree(
    git: &Git<'_>,
    commit: &str,
    mut visit: impl FnMut(&str, u32, &str) -> Result<(), PoolError>,
) -> Result<(), PoolError> {
    if !tree_io::valid_oid(commit) {
        return Err(refusal("提交格式有误"));
    }
    let mut command = git.command();
    command.args(["ls-tree", "-r", "-z", "--full-tree", commit]);
    visit_records(command, |record| {
        let line = std::str::from_utf8(record)
            .map_err(|_| refusal("不允许的文件名：名称不是有效的 UTF-8"))?;
        let (info, path) = line
            .split_once('\t')
            .ok_or_else(|| refusal("提交树格式有误"))?;
        let mut fields = info.split(' ');
        let mode = parse_mode(fields.next().unwrap_or_default(), path)?;
        if fields.next() != Some("blob") {
            return Err(refusal("不支持的文件类型"));
        }
        let oid = fields
            .next()
            .filter(|oid| tree_io::valid_oid(oid))
            .ok_or_else(|| refusal("对象标识有误"))?;
        visit(path, mode, oid)
    })
}

fn validate_final(
    git: &Git<'_>,
    commit: &str,
    rules: &ExcludeRules,
    gitignore: &mut DiskGitignore<'_>,
    limits: Limits,
) -> Result<(), PoolError> {
    let mut sized = ObjectSizes::new(git)?;
    let mut total = 0u64;
    let mut names = super::names::Names::default();
    #[cfg(windows)]
    let mut win_validator = super::names::WindowsTreeValidator::default();
    visit_tree(git, commit, |path, mode, oid| {
        validate_path(path, rules, gitignore)?;
        #[cfg(unix)]
        {
            let _ = mode;
            names
                .insert(path, cfg!(target_os = "macos"), true)
                .map_err(refusal)?;
        }
        #[cfg(windows)]
        {
            let _ = &mut names;
            let mode_str = if mode == 0o100755 { "100755" } else { "100644" };
            win_validator
                .push(mode_str, path.as_bytes())
                .map_err(refusal)?;
        }
        let size = sized.get(oid)?;
        if size > limits.max_file_bytes {
            return Err(PoolError::too_large(limits.max_file_mb()).with_path(path));
        }
        total = total.saturating_add(size);
        if total > limits.max_share_bytes {
            return Err(PoolError::too_large(limits.max_share_mb()));
        }
        Ok(())
    })
}

trait PathError {
    fn with_path(self, path: &str) -> PoolError;
}
impl PathError for PoolError {
    fn with_path(self, path: &str) -> PoolError {
        PoolError::new(
            self.status,
            self.code,
            format!(
                "文件{}：{path}",
                self.message.trim_start_matches("共享文件夹")
            ),
        )
    }
}

pub(super) fn folded_path(path: &str) -> String {
    super::names::folded(path)
}

fn diff(
    git: &Git<'_>,
    old: Option<&str>,
    new: &str,
    rules: &ExcludeRules,
    gitignore: &mut DiskGitignore<'_>,
) -> Result<Vec<Item>, PoolError> {
    let empty;
    let old = if let Some(old) = old {
        old
    } else {
        let output = git.output(&["hash-object", "-t", "tree", "-w", "--stdin"])?;
        empty = std::str::from_utf8(&output)
            .map_err(|_| refusal("空树格式有误"))?
            .trim()
            .to_owned();
        &empty
    };
    let mut cmd = git.command();
    cmd.args([
        "diff-tree",
        "--no-commit-id",
        "--raw",
        "--no-abbrev",
        "-r",
        "-z",
        "--no-renames",
        old,
        new,
    ]);
    let mut pending = None;
    let mut result = BTreeMap::new();
    visit_records(cmd, |record| {
        let value = std::str::from_utf8(record)
            .map_err(|_| refusal("不允许的文件名：名称不是有效的 UTF-8"))?;
        if let Some((before, after)) = pending.take() {
            validate_path(value, rules, gitignore)?;
            let item = Item {
                native_name: None,
                path: value.into(),
                before,
                after,
            };
            if result.insert(value.to_string(), item).is_some() {
                return Err(refusal("变更清单含重复文件"));
            }
        } else {
            let info = value
                .strip_prefix(':')
                .ok_or_else(|| refusal("变更清单格式有误"))?;
            let fields: Vec<_> = info.split_ascii_whitespace().collect();
            let [old_mode, new_mode, old_oid, new_oid, "A" | "D" | "M"] = fields.as_slice() else {
                return Err(refusal("变更清单格式有误"));
            };
            let parse = |mode, oid: &str| {
                if mode == "000000" && oid == ZERO {
                    return Ok(None);
                }
                if !tree_io::valid_oid(oid) || oid == ZERO {
                    return Err(refusal("对象标识有误"));
                }
                Ok(Some(Blob {
                    mode: parse_mode(mode, "变更项")?,
                    oid: oid.into(),
                    bytes: 0,
                }))
            };
            pending = Some((parse(old_mode, old_oid)?, parse(new_mode, new_oid)?));
        }
        Ok(())
    })?;
    if pending.is_some() {
        return Err(refusal("变更清单格式有误"));
    }
    Ok(result.into_values().collect())
}

struct GitChild(Child);
impl GitChild {
    fn spawn(mut command: Command, input: bool) -> Result<Self, PoolError> {
        if input {
            command.stdin(Stdio::piped());
        }
        command.spawn().map(Self).map_err(PoolError::internal)
    }
}
impl Drop for GitChild {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
        }
        let _ = self.0.wait();
    }
}

struct ObjectSizes {
    input: std::process::ChildStdin,
    output: BufReader<std::process::ChildStdout>,
    _child: GitChild,
    cache: HashMap<String, u64>,
}
impl ObjectSizes {
    fn new(git: &Git<'_>) -> Result<Self, PoolError> {
        let mut cmd = git.command();
        cmd.args(["cat-file", "--batch-check"]);
        let mut child = GitChild::spawn(cmd.stdout_only(), true)?;
        Ok(Self {
            input: child.0.stdin.take().unwrap(),
            output: BufReader::new(child.0.stdout.take().unwrap()),
            _child: child,
            cache: HashMap::new(),
        })
    }
    fn get(&mut self, oid: &str) -> Result<u64, PoolError> {
        if let Some(size) = self.cache.get(oid) {
            return Ok(*size);
        }
        let size = blob_header(&mut self.input, &mut self.output, oid)?;
        self.cache.insert(oid.into(), size);
        Ok(size)
    }
}

fn blob_header(
    input: &mut impl Write,
    output: &mut impl BufRead,
    oid: &str,
) -> Result<u64, PoolError> {
    if !tree_io::valid_oid(oid) {
        return Err(refusal("对象标识有误"));
    }
    writeln!(input, "{oid}").map_err(PoolError::internal)?;
    let mut line = String::new();
    output
        .take(128)
        .read_line(&mut line)
        .map_err(PoolError::internal)?;
    let fields: Vec<_> = line.trim_end().split_ascii_whitespace().collect();
    match fields.as_slice() {
        [actual, "blob", size] if *actual == oid => {
            size.parse().map_err(|_| refusal("对象大小有误"))
        }
        _ => Err(refusal("找不到文件对象")),
    }
}

pub(super) struct Blobs {
    input: std::process::ChildStdin,
    output: BufReader<std::process::ChildStdout>,
    _child: GitChild,
}
impl Blobs {
    pub(super) fn open(paths: &SharePaths) -> Result<Self, PoolError> {
        let git = Git {
            paths,
            quarantine: None,
            alternates: None,
        };
        let mut cmd = git.command();
        cmd.args(["cat-file", "--batch"]);
        let mut child = GitChild::spawn(cmd.stdout_only(), true)?;
        Ok(Self {
            input: child.0.stdin.take().unwrap(),
            output: BufReader::new(child.0.stdout.take().unwrap()),
            _child: child,
        })
    }

    pub(super) fn copy(&mut self, oid: &str, dst: &mut impl Write) -> Result<(), PoolError> {
        let size = blob_header(&mut self.input, &mut self.output, oid)?;
        let copied =
            std::io::copy(&mut (&mut self.output).take(size), dst).map_err(PoolError::internal)?;
        let mut end = [0];
        if copied != size || self.output.read_exact(&mut end).is_err() || end != [b'\n'] {
            return Err(refusal("文件对象不完整"));
        }
        Ok(())
    }
}

#[test]
fn legacy_transaction_has_no_implied_branch() {
    let j:Journal=serde_json::from_str(r#"{"id":"tx","share":"s","identity":{"dev":1,"ino":2},"epoch":1,"backend":"b","device":"d","new":"abc","phase":"prepared","items":[],"createdAt":1,"updatedAt":2}"#).unwrap();
    let scratch: Scratch =
        serde_json::from_str(r#"{"quarantine":[],"main_lock_existed":false}"#).unwrap();
    let intent: super::snapshot::SnapshotIntent =
        serde_json::from_str(r#"{"new":"abc","tree":"xyz","at":1}"#).unwrap();
    let rebuild: super::rebuild::Intent =
        serde_json::from_str(r#"{"suffix":"old","epoch":1}"#).unwrap();
    for pair in [
        (j.branch, j.versioned),
        (scratch.branch, scratch.versioned),
        (intent.branch, intent.versioned),
        (rebuild.branch, rebuild.versioned),
    ] {
        assert_eq!(pair, (None, None))
    }
}
