//! 對話紀錄的變化：用 inotify（notify）盯著頁面正在看的紀錄檔、Claude Code 的程序登記、
//! statusLine 檔所在的目錄，檔案一寫入就廣播是哪一份（會話的對話或某個子代理的過程）；
//! 事件連線收到後讀新增的部分直接推給頁面。不輪詢：沒有變化就什麼都不做。
//!
//! macOS 盯目錄用 FSEvents，但它要等檔案關閉才通知寫入（Codex 寫 rollout 時一直開著）：要盯的紀錄檔本身
//! 另外用 kqueue 盯（kqueue.rs），檔案還不存在時等 FSEvents 說它建好了再加。
use notify::{event::ModifyKind, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tokio::sync::broadcast;

/// 要盯的東西。`files` 有變（寫入、建立、換掉）就算變了；`folders` 裡任何檔案有變也算（Claude Code
/// 子代理的 subagents/）；`dirs` 裡有新檔案出現也算（Codex 換了一份 rollout、要盯的東西還沒建立時
/// 它最近一層已經存在的上層目錄）；`trees` 底下任何地方的建立與寫入都算（還沒對上紀錄的 Codex 會話，
/// 等它的第一份 rollout；建立事件可能發生在裝好監看之前，之後的寫入也要能喚醒）。
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Targets {
    pub files: Vec<PathBuf>,
    pub folders: Vec<PathBuf>,
    pub dirs: Vec<PathBuf>,
    pub trees: Vec<PathBuf>,
}

impl Targets {
    /// 盯一個檔案；它所在的目錄還不存在時，改盯最近一層存在的上層目錄，等它被建立。
    pub fn file(&mut self, path: PathBuf) {
        if let Some(parent) = path.parent().filter(|parent| !parent.is_dir()) {
            if let Some(existing) = parent.ancestors().find(|dir| dir.is_dir()) {
                self.dirs.push(existing.to_path_buf());
            }
        }
        self.files.push(path);
    }

    /// 盯一個目錄裡的所有檔案；目錄還不存在時，改盯最近一層存在的上層目錄，等它被建立。
    pub fn folder(&mut self, path: PathBuf) {
        if path.is_dir() {
            self.folders.push(path);
        } else if let Some(existing) = path.ancestors().find(|dir| dir.is_dir()) {
            self.dirs.push(existing.to_path_buf());
        }
    }

    /// 盯一整個目錄樹裡檔案的建立與寫入；目錄還不存在時，改盯最近一層存在的上層目錄，等它被建立（新的
    /// `CODEX_HOME` 要到第一次開對話才有 `sessions/`，不然還沒對上紀錄的 Codex 會話一直等不到）。
    pub fn tree(&mut self, path: PathBuf) {
        if path.is_dir() {
            self.trees.push(path);
        } else if let Some(existing) = path.ancestors().find(|dir| dir.is_dir()) {
            self.dirs.push(existing.to_path_buf());
        }
    }

    /// 實際要盯的目錄（第二項是要不要連子目錄一起）。
    fn watches(&self) -> Vec<(PathBuf, bool)> {
        let mut out = Vec::new();
        for file in &self.files {
            if let Some(parent) = file.parent().filter(|parent| parent.is_dir()) {
                out.push((parent.to_path_buf(), false));
            }
        }
        for dir in self
            .folders
            .iter()
            .chain(&self.dirs)
            .filter(|dir| dir.is_dir())
        {
            out.push((dir.clone(), false));
        }
        for tree in self.trees.iter().filter(|tree| tree.is_dir()) {
            out.push((tree.clone(), true));
        }
        // 連結與真實路徑可能指向同一個監看描述元，先統一路徑才能合併遞迴覆蓋。
        for (path, _) in &mut out {
            *path = real_path(path);
        }
        out.sort();
        out.dedup();
        out
    }

    /// 換成真實路徑（解開連結）之後跟原本不一樣的那些：macOS 的 FSEvents 回報的是真實路徑（暫存目錄的
    /// /var 是 /private/var、`~/.claude` 可能是連結），inotify 回報的是當初盯的路徑，兩種都要對得上。
    fn resolved(&self) -> Targets {
        let real = |paths: &[PathBuf]| -> Vec<PathBuf> {
            paths
                .iter()
                .map(|path| real_path(path))
                .filter(|real| !paths.contains(real))
                .collect()
        };
        Targets {
            files: real(&self.files),
            folders: real(&self.folders),
            dirs: real(&self.dirs),
            trees: real(&self.trees),
        }
    }

    fn matches(&self, path: &Path, created: bool) -> bool {
        self.matches_for_platform(path, created, cfg!(windows))
    }

    fn matches_for_platform(&self, path: &Path, created: bool, windows: bool) -> bool {
        if windows {
            let Some(path_str) = path.to_str() else {
                return false;
            };
            let path_key = crate::winpath::comparison_key(path_str);
            let path_key = path_key.trim_end_matches('/');
            let parent_key = path_key.rsplit_once('/').map(|(parent, _)| parent);
            let same_as = |target: &Path, key: Option<&str>| -> bool {
                let Some(key) = key else {
                    return false;
                };
                target.to_str().is_some_and(|t| {
                    let tk = crate::winpath::comparison_key(t);
                    tk.trim_end_matches('/') == key
                })
            };
            return self.files.iter().any(|file| same_as(file, Some(path_key)))
                || self
                    .folders
                    .iter()
                    .any(|folder| same_as(folder, parent_key))
                || self.trees.iter().any(|tree| {
                    tree.to_str()
                        .is_some_and(|t| crate::winpath::starts_with(path_str, t))
                })
                || (created && self.dirs.iter().any(|dir| same_as(dir, parent_key)));
        }
        self.files.iter().any(|file| file == path)
            || self
                .folders
                .iter()
                .any(|folder| path.parent() == Some(folder.as_path()))
            || self.trees.iter().any(|tree| path.starts_with(tree))
            || (created
                && self
                    .dirs
                    .iter()
                    .any(|dir| path.parent() == Some(dir.as_path())))
    }
}

/// 路徑的真實位置：存在的那一段照 canonicalize（解開連結），還不存在的照原樣接上。
fn real_path(path: &Path) -> PathBuf {
    for ancestor in path.ancestors() {
        if let Ok(real) = std::fs::canonicalize(ancestor) {
            return match path.strip_prefix(ancestor) {
                Ok(rest) if !rest.as_os_str().is_empty() => real.join(rest),
                _ => real,
            };
        }
    }
    path.to_path_buf()
}

struct Entry {
    followers: usize,
    targets: Targets,
    /// 同一批目標的真實路徑（只拿來比對事件，不另外盯）。
    real: Targets,
    watches: Vec<(PathBuf, bool)>,
    /// macOS：kqueue 盯著的紀錄檔（真實路徑）。
    #[cfg(target_os = "macos")]
    files: Vec<PathBuf>,
}

#[derive(Default)]
struct Inner {
    entries: HashMap<String, Entry>,
    watched: HashMap<(PathBuf, bool), usize>,
    /// macOS：kqueue 盯著的紀錄檔與有幾份紀錄在盯它。
    #[cfg(target_os = "macos")]
    files: HashMap<PathBuf, usize>,
}

/// 這些路徑有變：通知盯著它們的每一份紀錄。
fn announce(inner: &Inner, sender: &broadcast::Sender<String>, paths: &[PathBuf], created: bool) {
    for (key, entry) in &inner.entries {
        if paths
            .iter()
            .any(|path| entry.targets.matches(path, created) || entry.real.matches(path, created))
        {
            let _ = sender.send(key.clone());
        }
    }
}

/// 所有連線共用一個 inotify：同一份紀錄有好幾個頁面在看也只盯一次。
pub struct Follows {
    /// 加減要盯的目錄都在這把鎖裡依序做；notify 的回呼只碰 `inner`，不會互相卡住。
    watcher: Mutex<Option<RecommendedWatcher>>,
    /// macOS：盯紀錄檔本身的寫入（見最上面的說明）。
    #[cfg(target_os = "macos")]
    files: Option<Arc<crate::kqueue::FileWatch>>,
    inner: Arc<Mutex<Inner>>,
    changes: broadcast::Sender<String>,
}

impl Default for Follows {
    fn default() -> Self {
        Self::new()
    }
}

impl Follows {
    pub fn new() -> Self {
        let (changes, _) = broadcast::channel(1024);
        let inner = Arc::new(Mutex::new(Inner::default()));
        #[cfg(target_os = "macos")]
        let files = {
            let shared = Arc::clone(&inner);
            let sender = changes.clone();
            crate::kqueue::FileWatch::new(move |path| {
                announce(
                    &shared.lock().unwrap(),
                    &sender,
                    &[path.to_path_buf()],
                    false,
                );
            })
            .map(Arc::new)
            .map_err(|error| crate::log_warn!("无法监看对话记录的写入：{error}"))
            .ok()
        };
        let shared = Arc::clone(&inner);
        let sender = changes.clone();
        #[cfg(target_os = "macos")]
        let adding = files.clone();
        let watcher = notify::recommended_watcher(move |result: notify::Result<notify::Event>| {
            let Ok(event) = result else { return };
            // 只有屬性變了（IN_ATTRIB：權限、擁有者、時間戳）不算紀錄有變：CLI 寫紀錄一定有寫入、建立或改名。
            // 讀 Antigravity 的摘要庫時，SQLite 以 root 開 WAL 庫會對 -wal、-shm 做 fchown（擁有者沒變也一樣），
            // 若把它當成變化，讀一次又觸發下一次，形成迴圈（正式環境 CPU 長期 100–220%）。
            if matches!(
                event.kind,
                EventKind::Access(_) | EventKind::Modify(ModifyKind::Metadata(_))
            ) {
                return;
            }
            let created = matches!(
                event.kind,
                EventKind::Create(_) | EventKind::Modify(ModifyKind::Name(_))
            );
            let inner = shared.lock().unwrap();
            // macOS：要盯的紀錄檔剛建好（或被換成新的）：kqueue 也盯上它。
            #[cfg(target_os = "macos")]
            if let (true, Some(files)) = (created, &adding) {
                for path in event
                    .paths
                    .iter()
                    .filter(|path| inner.files.contains_key(*path))
                {
                    files.add(path);
                }
            }
            announce(&inner, &sender, &event.paths, created);
        })
        .map_err(|error| crate::log_warn!("无法监看对话记录的变化：{error}"))
        .ok();
        Self {
            watcher: Mutex::new(watcher),
            #[cfg(target_os = "macos")]
            files,
            inner,
            changes,
        }
    }

    /// 有變化的那一份（`follow` 時給的 key）。
    pub fn subscribe(&self) -> broadcast::Receiver<String> {
        self.changes.subscribe()
    }

    /// 手動喚醒正在監看該 key 的背景工作（例如切換帳號後立刻重整額度讀數）。
    pub fn notify_key(&self, key: &str) {
        let _ = self.changes.send(key.to_string());
    }

    /// 開始盯一份紀錄；同一個 key 可以有好幾條連線在看，最後一條不看了才停。
    pub fn follow(&self, key: &str, targets: Targets) {
        {
            let mut inner = self.inner.lock().unwrap();
            inner
                .entries
                .entry(key.to_string())
                .or_insert_with(|| Entry {
                    followers: 0,
                    targets: Targets::default(),
                    real: Targets::default(),
                    watches: Vec::new(),
                    #[cfg(target_os = "macos")]
                    files: Vec::new(),
                })
                .followers += 1;
        }
        self.retarget(key, targets);
    }

    /// 要盯的檔案變了（換了對話、紀錄檔剛建立、子代理開始或結束）：換成新的，裝好後通知補讀一次。
    pub fn retarget(&self, key: &str, targets: Targets) {
        let watches = targets.watches();
        let real = targets.resolved();
        #[cfg(target_os = "macos")]
        let files = {
            let mut files: Vec<PathBuf> =
                targets.files.iter().map(|path| real_path(path)).collect();
            files.sort();
            files.dedup();
            files
        };
        let mut watcher = self.watcher.lock().unwrap();
        let (add, remove) = {
            let mut inner = self.inner.lock().unwrap();
            let Some(entry) = inner.entries.get_mut(key) else {
                return;
            };
            if entry.targets == targets && entry.real == real && entry.watches == watches {
                return;
            }
            entry.targets = targets;
            entry.real = real;
            #[cfg(target_os = "macos")]
            let old_files = std::mem::replace(&mut entry.files, files.clone());
            let old = std::mem::replace(&mut entry.watches, watches.clone());
            #[cfg(target_os = "macos")]
            self.refile(&mut inner, &files, &old_files);
            change_directories(&mut inner.watched, &watches, &old)
        };
        apply(watcher.as_mut(), &add, &remove);
        drop(watcher);
        // 讀取與裝好監看之間 CLI 可能已寫完第一輪；補讀一次，避免之後沒有寫入就永遠等不到。
        // 相同目標在上面直接返回，不會形成反覆補讀。
        self.catch_up(if add.is_empty() && remove.is_empty() {
            Some(key)
        } else {
            None
        });
    }

    /// 實體監看重配時其他訂閱也可能落在拆裝的空檔；一併補讀，沒有重配則只補這一份。
    fn catch_up(&self, key: Option<&str>) {
        if let Some(key) = key {
            let _ = self.changes.send(key.to_string());
        } else {
            for key in self.inner.lock().unwrap().entries.keys() {
                let _ = self.changes.send(key.clone());
            }
        }
    }

    /// macOS：kqueue 盯的紀錄檔照這份紀錄的新舊兩份換（還不存在的等 FSEvents 說它建好了再加）。
    #[cfg(target_os = "macos")]
    fn refile(&self, inner: &mut Inner, new: &[PathBuf], old: &[PathBuf]) {
        let (add, remove) = change(&mut inner.files, new, old);
        if let Some(files) = &self.files {
            for path in &remove {
                files.remove(path);
            }
            for path in &add {
                files.add(path);
            }
        }
    }

    pub fn unfollow(&self, key: &str) {
        let mut watcher = self.watcher.lock().unwrap();
        let (add, remove) = {
            let mut inner = self.inner.lock().unwrap();
            let Some(entry) = inner.entries.get_mut(key) else {
                return;
            };
            entry.followers = entry.followers.saturating_sub(1);
            if entry.followers > 0 {
                return;
            }
            let Some(entry) = inner.entries.remove(key) else {
                return;
            };
            #[cfg(target_os = "macos")]
            self.refile(&mut inner, &[], &entry.files);
            change_directories(&mut inner.watched, &[], &entry.watches)
        };
        apply(watcher.as_mut(), &add, &remove);
        drop(watcher);
        if !add.is_empty() || !remove.is_empty() {
            self.catch_up(None);
        }
    }
}

/// 遞迴監看已包含底下所有目錄，不另外安裝子目錄的監看：inotify 的子目錄監看會覆蓋遞迴旗標，
/// 拆掉父目錄時也會把底下的監看一起拆掉。需求仍分別計數，父目錄不再需要時再補上子目錄。
fn directory_watches(watched: &HashMap<(PathBuf, bool), usize>) -> Vec<(PathBuf, bool)> {
    let requested: Vec<_> = watched.keys().cloned().collect();
    let mut effective: Vec<_> = requested
        .iter()
        .filter(|(path, recursive)| {
            !requested.iter().any(|(root, tree)| {
                *tree && path.starts_with(root) && (path != root || !*recursive)
            })
        })
        .cloned()
        .collect();
    effective.sort();
    effective
}

fn change_directories(
    watched: &mut HashMap<(PathBuf, bool), usize>,
    new: &[(PathBuf, bool)],
    old: &[(PathBuf, bool)],
) -> (Vec<(PathBuf, bool)>, Vec<(PathBuf, bool)>) {
    let before = directory_watches(watched);
    change(watched, new, old);
    let after = directory_watches(watched);
    let add = after
        .iter()
        .filter(|watch| !before.contains(watch))
        .cloned()
        .collect();
    let remove = before
        .into_iter()
        .filter(|watch| !after.contains(watch))
        .collect();
    (add, remove)
}

/// 更新每個目錄（macOS 上也包括紀錄檔）有幾份紀錄在盯：從 0 變 1 的要開始盯，變回 0 的要停。
fn change<T: Clone + Eq + std::hash::Hash>(
    watched: &mut HashMap<T, usize>,
    new: &[T],
    old: &[T],
) -> (Vec<T>, Vec<T>) {
    let mut add = Vec::new();
    let mut remove = Vec::new();
    for watch in new {
        let count = watched.entry(watch.clone()).or_insert(0);
        *count += 1;
        if *count == 1 {
            add.push(watch.clone());
        }
    }
    for watch in old {
        if let Some(count) = watched.get_mut(watch) {
            *count -= 1;
            if *count == 0 {
                watched.remove(watch);
                remove.push(watch.clone());
            }
        }
    }
    (add, remove)
}

fn apply(
    watcher: Option<&mut RecommendedWatcher>,
    add: &[(PathBuf, bool)],
    remove: &[(PathBuf, bool)],
) {
    let Some(watcher) = watcher else { return };
    // 遞迴父目錄要先拆，否則它會連剛裝好的子目錄監看一起拆掉。
    for (path, _) in remove {
        let _ = watcher.unwatch(path);
    }
    for (path, recursive) in add {
        let mode = if *recursive {
            RecursiveMode::Recursive
        } else {
            RecursiveMode::NonRecursive
        };
        if let Err(error) = watcher.watch(path, mode) {
            crate::log_warn!("无法监看 {}：{error}", path.display());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, io::Write, time::Duration};

    /// 同一次寫入可能有好幾個事件（寫入、關閉）陸續到：等一下再全部丟掉。
    async fn settle(changes: &mut broadcast::Receiver<String>) {
        tokio::time::sleep(Duration::from_millis(200)).await;
        while changes.try_recv().is_ok() {}
    }

    async fn next(changes: &mut broadcast::Receiver<String>) -> Option<String> {
        tokio::time::timeout(Duration::from_secs(3), changes.recv())
            .await
            .ok()
            .and_then(Result::ok)
    }

    // 建符號連結（Windows 要另外的權限）。
    #[cfg(unix)]
    #[test]
    fn targets_behind_a_link_also_match_their_real_paths() {
        let directory = tempfile::tempdir().unwrap();
        let real = directory.path().join("real");
        fs::create_dir_all(real.join("project")).unwrap();
        let link = directory.path().join("link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let real = fs::canonicalize(&real).unwrap();
        let mut targets = Targets::default();
        // 檔案還不存在：存在的那一段解開連結，其餘照接。
        targets.file(link.join("project/conversation.jsonl"));
        let resolved = targets.resolved();
        assert_eq!(resolved.files, [real.join("project/conversation.jsonl")]);
        assert!(resolved.matches(&real.join("project/conversation.jsonl"), false));
        assert!(!targets.matches(&real.join("project/conversation.jsonl"), false));
        // 沒有連結的路徑解開之後一樣：不重複記。
        let mut plain = Targets::default();
        plain.file(real.join("project/conversation.jsonl"));
        assert_eq!(plain.resolved(), Targets::default());
    }

    #[tokio::test]
    async fn a_tree_that_does_not_exist_yet_is_noticed_once_created() {
        let directory = tempfile::tempdir().unwrap();
        let sessions = directory.path().join("sessions");
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        // 還沒有 sessions/：盯著它的上層，等它被建立。
        let mut targets = Targets::default();
        targets.tree(sessions.clone());
        assert_eq!(targets.dirs, [directory.path().to_path_buf()]);
        assert!(targets.trees.is_empty());
        follows.follow("t:codex", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:codex"));
        settle(&mut changes).await;
        fs::create_dir_all(sessions.join("2026/11/06")).unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:codex"));
        // 建好了就照樹盯：底下深處新出現的檔案也算。
        settle(&mut changes).await;
        let mut targets = Targets::default();
        targets.tree(sessions.clone());
        assert_eq!(targets.trees, [sessions.clone()]);
        follows.retarget("t:codex", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:codex"));
        settle(&mut changes).await;
        fs::write(sessions.join("2026/11/06/rollout.jsonl"), "{}\n").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:codex"));
    }

    // macOS 尚未知道檔案路徑時只靠 FSEvents，要等檔案關閉才會回報寫入。
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn a_tree_notices_writes_after_file_creation_was_missed() {
        let directory = tempfile::tempdir().unwrap();
        let sessions = directory.path().join("sessions");
        let day = sessions.join("2026/11/13");
        fs::create_dir_all(&day).unwrap();
        let path = day.join("rollout.jsonl");
        // 讀取時尚未綁定，裝好監看之前 CLI 已建立紀錄：之後只會寫入同一個檔案。
        let mut file = fs::File::create(&path).unwrap();
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        let mut targets = Targets::default();
        targets.tree(sessions);
        follows.follow("t:new", targets);
        settle(&mut changes).await;
        writeln!(file, "{{}}").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:new"));

        // 綁定後只盯自己的紀錄，其他對話的寫入不再觸發補讀。
        let mut targets = Targets::default();
        targets.file(path);
        follows.retarget("t:new", targets);
        settle(&mut changes).await;
        fs::write(day.join("other.jsonl"), "{}\n").unwrap();
        assert_eq!(next(&mut changes).await, None);
        writeln!(file, "{{}}").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:new"));
    }

    #[tokio::test]
    async fn installing_watch_targets_requests_one_catch_up() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("conversation.jsonl");
        // 內容已在監看安裝前寫完，之後不會再有檔案事件，仍須補讀一次。
        fs::write(&path, "{}\n").unwrap();
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        let mut targets = Targets::default();
        targets.file(path.clone());
        follows.follow("t:one", targets.clone());
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        settle(&mut changes).await;

        // 每次讀完都會重設目標，相同目標不能造成反覆補讀。
        follows.retarget("t:one", targets.clone());
        assert_eq!(next(&mut changes).await, None);
        targets.file(directory.path().join("next.jsonl"));
        follows.retarget("t:one", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
    }

    // 建符號連結（Windows 要另外的權限）。
    #[cfg(unix)]
    #[tokio::test]
    async fn a_bound_record_stays_watched_when_a_covering_tree_is_removed() {
        for nested in [false, true] {
            let directory = tempfile::tempdir().unwrap();
            let sessions = directory.path().join("sessions");
            let day = if nested {
                sessions.join("2026/11/13")
            } else {
                sessions.clone()
            };
            fs::create_dir_all(&day).unwrap();
            let link = directory.path().join("linked-sessions");
            std::os::unix::fs::symlink(&sessions, &link).unwrap();
            let path = day.join("conversation.jsonl");
            let mut file = fs::File::create(&path).unwrap();
            let follows = Follows::new();
            let mut changes = follows.subscribe();
            let mut bound = Targets::default();
            bound.file(path);
            follows.follow("t:bound", bound);
            settle(&mut changes).await;

            // 另一個還在等首句的會話透過連結盯整棵樹，已綁定的紀錄改由它覆蓋。
            let mut pending = Targets::default();
            pending.tree(link);
            follows.follow("t:pending", pending);
            settle(&mut changes).await;
            follows.unfollow("t:pending");
            settle(&mut changes).await;
            writeln!(file, "{{}}").unwrap();
            assert_eq!(next(&mut changes).await.as_deref(), Some("t:bound"));
        }
    }

    #[tokio::test]
    async fn a_file_follower_does_not_disable_recursive_watching() {
        let directory = tempfile::tempdir().unwrap();
        let sessions = directory.path().join("sessions");
        let day = sessions.join("2026/11/13");
        fs::create_dir_all(&day).unwrap();
        let path = day.join("conversation.jsonl");
        fs::write(&path, "{}\n").unwrap();
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        let mut pending = Targets::default();
        pending.tree(sessions);
        follows.follow("t:pending", pending);
        settle(&mut changes).await;
        let mut bound = Targets::default();
        bound.file(path);
        follows.follow("t:bound", bound);
        settle(&mut changes).await;

        // 子目錄的單層需求不能把父目錄的遞迴旗標蓋掉；之後建立的新子目錄也須被監看。
        let deeper = day.join("new");
        fs::create_dir(&deeper).unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:pending"));
        settle(&mut changes).await;
        fs::write(deeper.join("another.jsonl"), "{}\n").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:pending"));
    }

    #[tokio::test]
    async fn file_writes_are_announced_without_polling() {
        let directory = tempfile::tempdir().unwrap();
        let project = directory.path().join("project");
        let path = project.join("conversation.jsonl");
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        // 紀錄檔與它的目錄都還不存在：盯著最近一層存在的上層目錄，等它建立。
        let mut targets = Targets::default();
        targets.file(path.clone());
        follows.follow("t:one", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        settle(&mut changes).await;
        fs::create_dir_all(&project).unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        let mut targets = Targets::default();
        targets.file(path.clone());
        follows.retarget("t:one", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        settle(&mut changes).await;
        fs::write(&path, "{}\n").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        settle(&mut changes).await;
        // 寫進新的一行
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        writeln!(file, "{{}}").unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:one"));
        // 同一個目錄裡別的檔案變了不算
        settle(&mut changes).await;
        fs::write(project.join("other.jsonl"), "{}\n").unwrap();
        assert_eq!(next(&mut changes).await, None);
        // 不看了就不再通知
        settle(&mut changes).await;
        follows.unfollow("t:one");
        writeln!(file, "{{}}").unwrap();
        assert_eq!(next(&mut changes).await, None);
    }

    /// Antigravity 的摘要庫是 WAL 模式：讀的一方唯讀開關庫時，SQLite 以 root 執行會對 -wal、-shm 做 fchown，
    /// 只產生屬性變化（IN_ATTRIB）。這不能算成紀錄有變，不然讀一次又觸發下一次（正式環境 CPU 長期 100–220%）。
    /// 不是 root 時 SQLite 不做 fchown：另外把 -wal 的權限設成原本的值，同樣只產生屬性變化。
    #[tokio::test]
    async fn reading_a_wal_database_is_not_announced_as_a_change() {
        let directory = tempfile::tempdir().unwrap();
        let db = directory.path().join("conversation_summaries.db");
        let wal = directory.path().join("conversation_summaries.db-wal");
        let writer = rusqlite::Connection::open(&db).unwrap();
        writer
            .execute_batch(
                "PRAGMA journal_mode=WAL; CREATE TABLE t(v TEXT); INSERT INTO t VALUES('a');",
            )
            .unwrap();
        assert!(wal.is_file());
        let follows = Follows::new();
        let mut changes = follows.subscribe();
        let mut targets = Targets::default();
        targets.file(db.clone());
        targets.file(wal.clone());
        follows.follow("t:agy", targets);
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:agy"));
        settle(&mut changes).await;
        for _ in 0..20 {
            // 跟 Antigravity::open_summary_db 一樣唯讀開庫、查一筆、關掉。
            let reader = rusqlite::Connection::open_with_flags(
                &db,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
                    | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .unwrap();
            let value: String = reader
                .query_row("SELECT v FROM t", [], |row| row.get(0))
                .unwrap();
            assert_eq!(value, "a");
            drop(reader);
            let same = fs::metadata(&wal).unwrap().permissions();
            fs::set_permissions(&wal, same).unwrap();
        }
        assert_eq!(next(&mut changes).await, None);
        // 真的寫進資料照樣通知。
        writer.execute("INSERT INTO t VALUES('b')", []).unwrap();
        assert_eq!(next(&mut changes).await.as_deref(), Some("t:agy"));
    }

    #[test]
    fn windows_target_matching_handles_drive_letter_case_and_verbatim_prefixes() {
        let targets = Targets {
            files: vec![PathBuf::from(
                r"C:\Users\demo\.gemini\antigravity-cli\brain\id\transcript.jsonl",
            )],
            folders: vec![PathBuf::from(r"C:\Users\demo\.claude\sessions")],
            dirs: vec![PathBuf::from(r"C:\Users\demo\.pending")],
            trees: vec![PathBuf::from(r"C:\Users\demo\.codex\sessions")],
        };

        assert!(targets.matches_for_platform(
            Path::new(r"\\?\c:\users\demo\.gemini\antigravity-cli\brain\id\transcript.jsonl"),
            false,
            true,
        ));
        assert!(targets.matches_for_platform(
            Path::new(r"c:\Users\demo\.claude\sessions\1234.json"),
            false,
            true,
        ));
        assert!(targets.matches_for_platform(
            Path::new(r"c:\Users\demo\.pending\created.jsonl"),
            true,
            true,
        ));
        assert!(!targets.matches_for_platform(
            Path::new(r"c:\Users\demo\.pending\created.jsonl"),
            false,
            true,
        ));
        assert!(targets.matches_for_platform(
            Path::new(r"c:\Users\demo\.codex\sessions\2026\12\20\rollout-1.jsonl"),
            false,
            true,
        ));
        assert!(!targets.matches_for_platform(
            Path::new(r"D:\Users\demo\.codex\sessions\rollout-1.jsonl"),
            true,
            true,
        ));
    }
}
