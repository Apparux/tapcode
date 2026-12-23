//! 會話根清單與記憶體保護監督器（[`GuardSupervisor`]）的同步橋接。
//!
//! 職責：
//! - 後端啟動完成 `Manager::reattach()` 後，立即執行一次全量同步（`replace_roots`）。
//! - 監聽 `Manager::changed`，在會話開啟、接回、替換（`replaces`）或結束時計算根集合差量，
//!   優先呼叫 `revoke_root` 撤權，再呼叫 `upsert_root` 登記新根或更新換代。
//! - 偵測到 guard 崩潰重啟（`guard_pid` 變化）或增量同步失敗時，自動以 `replace_roots` 全量對齊。
//! - 所有可能阻塞最長 25 秒的監督器呼叫均透過 `tokio::task::spawn_blocking` 執行，
//!   且讀取 `Manager::memory_guard_roots()` 不持有任何 `Store` 鎖，絕不阻塞 Tokio 執行緒。

use super::{
    daemon::root_to_descriptor, protocol::RootDescriptor, supervisor::GuardSupervisor,
    targets::RootOffer,
};
use crate::{sessions::Manager, AppState};
use std::{collections::HashMap, sync::Arc, time::Duration};

/// 低頻巡檢間隔：作為 `Notify` 喚醒之外的兜底，確保 guard 重啟或失聯恢復後全量對齊。
const RECONCILE_INTERVAL: Duration = Duration::from_secs(5);

/// 自 [`Manager::memory_guard_roots`] 擷取當下已核驗根描述清單與僅提醒會話清單（不持有 `Store` 鎖）。
pub fn collect_root_descriptors(sessions: &Manager) -> (Vec<RootDescriptor>, Vec<String>) {
    let mut verified = Vec::new();
    let mut notify_only = Vec::new();
    for offer in sessions.memory_guard_roots() {
        match offer {
            RootOffer::Verified(root) => verified.push(root_to_descriptor(&root)),
            RootOffer::NotifyOnly { session_id } => notify_only.push(session_id),
        }
    }
    verified.sort_by(|a, b| a.root_id.cmp(&b.root_id));
    notify_only.sort();
    notify_only.dedup();
    (verified, notify_only)
}

/// 差量追蹤器：比對最新會話根快照與上次已同步集合，產出撤權優先的變更清單。
#[derive(Default)]
pub struct RootSyncTracker {
    synced: HashMap<String, RootDescriptor>,
    last_guard_pid: Option<u32>,
}

impl RootSyncTracker {
    pub fn new() -> Self {
        Self::default()
    }

    /// 計算差量：回傳 `(to_revoke, to_upsert)`（兩者均排序確保行為可預期）。
    pub fn diff(&self, current: &[RootDescriptor]) -> (Vec<String>, Vec<RootDescriptor>) {
        let mut current_map: HashMap<&str, &RootDescriptor> = HashMap::with_capacity(current.len());
        for desc in current {
            current_map.insert(desc.root_id.as_str(), desc);
        }

        let mut to_revoke: Vec<String> = self
            .synced
            .keys()
            .filter(|id| !current_map.contains_key(id.as_str()))
            .cloned()
            .collect();
        to_revoke.sort();

        let mut to_upsert: Vec<RootDescriptor> = current
            .iter()
            .filter(|desc| self.synced.get(&desc.root_id) != Some(*desc))
            .cloned()
            .collect();
        to_upsert.sort_by(|a, b| a.root_id.cmp(&b.root_id));

        (to_revoke, to_upsert)
    }

    pub fn mark_synced(&mut self, current: Vec<RootDescriptor>, guard_pid: Option<u32>) {
        self.synced.clear();
        for desc in current {
            self.synced.insert(desc.root_id.clone(), desc);
        }
        self.last_guard_pid = guard_pid;
    }

    pub fn guard_restarted(&self, current_pid: Option<u32>) -> bool {
        current_pid.is_some() && current_pid != self.last_guard_pid
    }
}

trait RootControl: Send + Sync + 'static {
    fn pid(&self) -> Option<u32>;
    fn replace_roots(&self, roots: Vec<RootDescriptor>) -> anyhow::Result<()>;
    fn revoke_root(&self, id: String) -> anyhow::Result<()>;
    fn upsert_root(&self, root: RootDescriptor) -> anyhow::Result<()>;
}

impl RootControl for GuardSupervisor {
    fn pid(&self) -> Option<u32> {
        self.status().guard_pid
    }
    fn replace_roots(&self, roots: Vec<RootDescriptor>) -> anyhow::Result<()> {
        self.replace_roots(roots)
    }
    fn revoke_root(&self, id: String) -> anyhow::Result<()> {
        self.revoke_root(id)
    }
    fn upsert_root(&self, root: RootDescriptor) -> anyhow::Result<()> {
        self.upsert_root(root)
    }
}

/// 在背景任務持續對齊會話根；呼叫者在關機時可等待同步任務退出。
pub fn spawn(
    state: Arc<AppState>,
    supervisor: Arc<GuardSupervisor>,
) -> tokio::task::JoinHandle<()> {
    spawn_for(
        state.sessions.changed.clone(),
        state.shutdown.subscribe(),
        move || collect_root_descriptors(&state.sessions).0,
        supervisor,
    )
}

/// 與後端啟動共用同步迴圈，也可用於獨立的會話管理器。
pub fn spawn_for(
    changed: Arc<tokio::sync::Notify>,
    stop: tokio::sync::watch::Receiver<bool>,
    roots: impl Fn() -> Vec<RootDescriptor> + Send + 'static,
    supervisor: Arc<GuardSupervisor>,
) -> tokio::task::JoinHandle<()> {
    run(changed, stop, roots, supervisor, RECONCILE_INTERVAL)
}

fn run(
    changed: Arc<tokio::sync::Notify>,
    mut stop: tokio::sync::watch::Receiver<bool>,
    roots: impl Fn() -> Vec<RootDescriptor> + Send + 'static,
    supervisor: Arc<impl RootControl>,
    interval: Duration,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut tracker = RootSyncTracker::new();
        let mut need_full_sync = true;

        loop {
            if *stop.borrow() {
                break;
            }
            // 在讀取會話根清單前即註冊 Notify 喚醒，徹底消除同步期間發生的遺失喚醒。
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();

            let current = roots();
            let guard_pid = supervisor.pid();

            if need_full_sync || tracker.guard_restarted(guard_pid) {
                let sup = Arc::clone(&supervisor);
                let payload = current.clone();
                let res = tokio::task::spawn_blocking(move || sup.replace_roots(payload)).await;
                match res {
                    Ok(Ok(())) => {
                        tracker.mark_synced(current, guard_pid);
                        need_full_sync = false;
                    }
                    Ok(Err(err)) => {
                        crate::log_warn!("内存保护根清单全量同步失败，将重试：{err:#}");
                        need_full_sync = true;
                    }
                    Err(err) => {
                        crate::log_warn!("内存保护根清单全量同步任务中断：{err}");
                        need_full_sync = true;
                    }
                }
            } else {
                let (to_revoke, to_upsert) = tracker.diff(&current);
                if !to_revoke.is_empty() || !to_upsert.is_empty() {
                    let sup = Arc::clone(&supervisor);
                    let res = tokio::task::spawn_blocking(move || -> anyhow::Result<()> {
                        // 撤權永遠優先於新增，避免已結束會話的舊根在通道中滯留。
                        for root_id in to_revoke {
                            sup.revoke_root(root_id)?;
                        }
                        for desc in to_upsert {
                            sup.upsert_root(desc)?;
                        }
                        Ok(())
                    })
                    .await;
                    match res {
                        Ok(Ok(())) => {
                            tracker.mark_synced(current, guard_pid);
                        }
                        Ok(Err(err)) => {
                            crate::log_warn!(
                                "内存保护根清单增量同步失败，下一轮改为全量同步：{err:#}"
                            );
                            need_full_sync = true;
                        }
                        Err(err) => {
                            crate::log_warn!("内存保护根清单增量同步任务中断：{err}");
                            need_full_sync = true;
                        }
                    }
                }
            }

            tokio::select! {
                _ = stop.changed() => break,
                _ = &mut notified => {}
                _ = tokio::time::sleep(interval) => {}
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory_guard::protocol::GuardRootKind;

    fn desc(id: &str, gen_id: &str, owner: &str) -> RootDescriptor {
        RootDescriptor {
            root_id: id.into(),
            session_id: id.into(),
            owner_session_id: owner.into(),
            run_generation: gen_id.into(),
            boot_id: "boot-1".into(),
            pid: 100,
            start_ticks: 50,
            kind: GuardRootKind::Cli,
            agent: Some("claude".into()),
            version: Some("2.1.321".into()),
            payload: None,
        }
    }

    #[test]
    fn tracker_computes_revokes_and_upserts_for_add_replace_and_remove() {
        let mut tracker = RootSyncTracker::new();
        let initial = vec![desc("s1", "g1", "s1"), desc("s2", "g2", "s2")];
        tracker.mark_synced(initial, Some(1000));

        // s1 結束移除、s2 換代更新、s3 新開啟。
        let next = vec![desc("s2", "g2-new", "s2"), desc("s3", "g3", "s3")];
        let (revoke, upsert) = tracker.diff(&next);
        assert_eq!(revoke, vec!["s1".to_string()]);
        assert_eq!(
            upsert
                .iter()
                .map(|d| d.root_id.as_str())
                .collect::<Vec<_>>(),
            vec!["s2", "s3"]
        );

        // guard_pid 變化應判定重啟並觸發全量重同步。
        assert!(!tracker.guard_restarted(Some(1000)));
        assert!(tracker.guard_restarted(Some(2000)));
        assert!(!tracker.guard_restarted(None));
    }

    #[tokio::test]
    async fn sync_loop_applies_changes_restarts_retries_and_stops() {
        use std::sync::{
            atomic::{AtomicBool, AtomicU32, Ordering},
            Mutex,
        };
        struct Fake {
            observed: tokio::sync::mpsc::UnboundedSender<(String, Vec<String>)>,
            pid: AtomicU32,
            fail: AtomicBool,
        }
        impl RootControl for Fake {
            fn pid(&self) -> Option<u32> {
                Some(self.pid.load(Ordering::Relaxed)).filter(|pid| *pid != 0)
            }
            fn replace_roots(&self, roots: Vec<RootDescriptor>) -> anyhow::Result<()> {
                self.observed.send((
                    "replace".into(),
                    roots.into_iter().map(|r| r.root_id).collect(),
                ))?;
                Ok(())
            }
            fn revoke_root(&self, id: String) -> anyhow::Result<()> {
                self.observed.send(("revoke".into(), vec![id]))?;
                Ok(())
            }
            fn upsert_root(&self, root: RootDescriptor) -> anyhow::Result<()> {
                self.observed.send(("upsert".into(), vec![root.root_id]))?;
                anyhow::ensure!(!self.fail.swap(false, Ordering::Relaxed), "fixture");
                Ok(())
            }
        }
        let (observed, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let sup = Arc::new(Fake {
            observed,
            pid: 0.into(),
            fail: false.into(),
        });
        let (stop, receive_stop) = tokio::sync::watch::channel(false);
        let changed = Arc::new(tokio::sync::Notify::new());
        let current = Arc::new(Mutex::new(Vec::new()));
        let roots = current.clone();
        let task = run(
            changed.clone(),
            receive_stop,
            move || roots.lock().unwrap().clone(),
            sup.clone(),
            Duration::from_millis(100),
        );
        async fn expect(
            rx: &mut tokio::sync::mpsc::UnboundedReceiver<(String, Vec<String>)>,
            op: &str,
            ids: &[&str],
        ) {
            let (actual, roots) = tokio::time::timeout(Duration::from_secs(3), rx.recv())
                .await
                .unwrap()
                .unwrap();
            assert_eq!(actual, op);
            assert_eq!(roots, ids);
        }
        expect(&mut rx, "replace", &[]).await; // Off，沒有子程序。
        *current.lock().unwrap() = vec![desc("a", "1", "a")];
        changed.notify_waiters();
        expect(&mut rx, "upsert", &["a"]).await;
        *current.lock().unwrap() = vec![desc("b", "1", "b")];
        changed.notify_waiters();
        expect(&mut rx, "revoke", &["a"]).await;
        expect(&mut rx, "upsert", &["b"]).await;
        sup.pid.store(200, Ordering::Relaxed);
        expect(&mut rx, "replace", &["b"]).await;
        sup.pid.store(201, Ordering::Relaxed);
        expect(&mut rx, "replace", &["b"]).await;
        sup.fail.store(true, Ordering::Relaxed);
        current.lock().unwrap().push(desc("c", "1", "c"));
        changed.notify_waiters();
        expect(&mut rx, "upsert", &["c"]).await;
        expect(&mut rx, "replace", &["b", "c"]).await;
        stop.send(true).unwrap();
        tokio::time::timeout(Duration::from_secs(3), task)
            .await
            .unwrap()
            .unwrap();
        assert!(rx.try_recv().is_err());
    }
}
