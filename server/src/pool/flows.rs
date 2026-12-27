//! 流的名額與撤銷世代。每個在途流持有自己的世代接收端；撤銷只推進受影響流的世代。

use super::{frame::Service, PoolError};
use crate::storage::Credential;
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::Instant,
};
use tokio::sync::{broadcast, watch};

pub(crate) const REVOKED: &str = "访问已被撤销";
pub(crate) const STOPPING: &str = "执行内核正在停止";
/// 停止執行內核時中途停下的錯誤碼：進度都已記錄，下次啟動接著做，不算衝突。
pub(crate) const HALTED: &str = "stopping";
/// 停止時先讓在途的傳輸與寫回自己做完；超過這麼久就停在下一個可恢復的檢查點。
const FINISH: std::time::Duration = std::time::Duration::from_secs(5);
const DRAIN: std::time::Duration = std::time::Duration::from_secs(10);

/// 正在改動來源資料夾的工作。停止服務後可能不再啟動，因此結束前要等它們放開來源倉庫的鎖。
#[derive(Default)]
pub(crate) struct Writing {
    halt: Arc<AtomicBool>,
    active: AtomicUsize,
    changed: tokio::sync::Notify,
}

pub(crate) struct Writer(Arc<Writing>);

impl Writer {
    pub(crate) fn check(&self) -> Result<(), PoolError> {
        if self.0.halt.load(Ordering::SeqCst) {
            Err(PoolError::conflict(HALTED, STOPPING))
        } else {
            Ok(())
        }
    }
}

impl Drop for Writer {
    fn drop(&mut self) {
        self.0.active.fetch_sub(1, Ordering::SeqCst);
        self.0.changed.notify_one();
    }
}

#[derive(Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct PoolChange {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub share_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tx: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replica_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stream: Option<String>,
    pub state: String,
}

pub struct Flows {
    inner: Mutex<Active>,
    changed: tokio::sync::Notify,
    changes: broadcast::Sender<PoolChange>,
    writing: Arc<Writing>,
    pub(super) jobs: super::jobs::Jobs,
}

impl Default for Flows {
    fn default() -> Self {
        Self {
            inner: Default::default(),
            changed: Default::default(),
            changes: broadcast::channel(32).0,
            writing: Default::default(),
            jobs: Default::default(),
        }
    }
}

#[derive(Default)]
struct Active {
    entries: HashMap<String, Entry>,
    stopping: bool,
}

pub(crate) enum Side {
    Incoming {
        credential: Option<Credential>,
        server: Option<String>,
        backend: String,
        share: String,
        service: Service,
    },
    Outgoing {
        server: String,
    },
}

#[derive(Clone, Copy)]
enum Scope {
    Credential,
    Share,
    Server,
}

#[derive(Clone, Copy, Default)]
struct Generation {
    credential: u64,
    share: u64,
    server: u64,
    reason: Option<&'static str>,
}

impl Generation {
    fn advanced(&self, start: Self) -> bool {
        (self.credential, self.share, self.server) != (start.credential, start.share, start.server)
    }

    fn advance(&mut self, scope: Scope, reason: &'static str) {
        match scope {
            Scope::Credential => self.credential += 1,
            Scope::Share => self.share += 1,
            Scope::Server => self.server += 1,
        }
        self.reason.get_or_insert(reason);
    }
}

struct Entry {
    side: Side,
    _started: Instant,
    group: Option<u32>,
    generation: watch::Sender<Generation>,
}

struct Lease {
    state: Arc<crate::AppState>,
    id: String,
}

#[derive(Clone)]
pub(crate) struct Flow {
    lease: Arc<Lease>,
    generation: watch::Receiver<Generation>,
    started_at: Generation,
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.state
            .pool_flows
            .inner
            .lock()
            .unwrap()
            .entries
            .remove(&self.id);
        self.state.pool_flows.changed.notify_one();
    }
}

impl Flow {
    pub(crate) fn id(&self) -> &str {
        &self.lease.id
    }

    pub(crate) fn reason(&self) -> Option<&'static str> {
        let generation = *self.generation.borrow();
        if generation.advanced(self.started_at) {
            generation.reason
        } else {
            None
        }
    }

    pub(crate) async fn cancelled(&self) -> &'static str {
        let mut generation = self.generation.clone();
        loop {
            let at = *generation.borrow_and_update();
            if at.advanced(self.started_at) {
                return at.reason.unwrap_or(STOPPING);
            }
            if generation.changed().await.is_err() {
                return STOPPING;
            }
        }
    }

    pub(crate) fn group(&self, group: Option<u32>) {
        if let Some(entry) = self
            .lease
            .state
            .pool_flows
            .inner
            .lock()
            .unwrap()
            .entries
            .get_mut(self.id())
        {
            entry.group = group;
        }
    }
}

impl Flows {
    /// 登記一次會改動來源的工作。先登記再看是否要停：停止那一側先設旗標再看登記，兩邊不會互相漏掉。
    pub(crate) fn write(&self) -> Result<Writer, PoolError> {
        self.writing.active.fetch_add(1, Ordering::SeqCst);
        let writer = Writer(Arc::clone(&self.writing));
        writer.check()?;
        Ok(writer)
    }

    /// 停止的寬限已過；接收程序也照它結束。
    pub(crate) fn halted(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.writing.halt)
    }

    pub(crate) fn subscribe(&self) -> broadcast::Receiver<PoolChange> {
        self.changes.subscribe()
    }

    #[cfg(any(unix, windows))]
    pub(super) fn transaction(&self, share: &str, tx: &str, state: &'static str) {
        let _ = self.changes.send(PoolChange {
            share_id: Some(share.into()),
            tx: Some(tx.into()),
            replica_id: None,
            stream: None,
            state: state.into(),
        });
    }

    /// 共享本身有變化（不屬於任何事務）。
    #[cfg(any(unix, windows))]
    pub(super) fn share_changed(&self, id: &str, state: &'static str) {
        let _ = self.changes.send(PoolChange {
            share_id: Some(id.into()),
            tx: None,
            replica_id: None,
            stream: None,
            state: state.into(),
        });
    }

    #[cfg(any(unix, windows))]
    pub(super) fn replica(&self, id: &str, stream: Option<&str>, state: &str) {
        let _ = self.changes.send(PoolChange {
            share_id: None,
            tx: None,
            replica_id: Some(id.into()),
            stream: stream.map(str::to_owned),
            state: state.into(),
        });
    }

    pub(crate) fn enter(state: &Arc<crate::AppState>, side: Side) -> Result<Flow, PoolError> {
        let mut active = state.pool_flows.inner.lock().unwrap();
        if active.stopping {
            return Err(PoolError::busy());
        }
        if let Side::Incoming {
            backend,
            share,
            service,
            ..
        } = &side
        {
            let (mut total, mut peer, mut folder) = (0, 0, 0);
            for entry in active.entries.values() {
                if let Side::Incoming {
                    backend: other,
                    share: shared,
                    service: kind,
                    ..
                } = &entry.side
                {
                    total += 1;
                    peer += usize::from(backend == other);
                    folder += usize::from(share == shared && service == kind);
                }
            }
            let limit = match *service {
                Service::UploadPack | Service::ReceivePack => 4,
            };
            if total >= 16 || peer >= 4 || folder >= limit {
                return Err(PoolError::busy());
            }
        }
        let id = uuid::Uuid::new_v4().to_string();
        // 世代只保留在已登記的流，避免被無限的歷史 ID 撐大。新流登記後才重查資料庫權限。
        let started_at = Generation::default();
        let (generation, rx) = watch::channel(started_at);
        active.entries.insert(
            id.clone(),
            Entry {
                side,
                _started: Instant::now(),
                group: None,
                generation,
            },
        );
        Ok(Flow {
            lease: Arc::new(Lease {
                state: Arc::clone(state),
                id,
            }),
            generation: rx,
            started_at,
        })
    }

    fn signal(
        active: &Active,
        scope: Scope,
        reason: &'static str,
        matches: impl Fn(&Side) -> bool,
    ) {
        for entry in active.entries.values().filter(|entry| matches(&entry.side)) {
            entry
                .generation
                .send_modify(|generation| generation.advance(scope, reason));
        }
    }

    fn cancel(&self, scope: Scope, reason: &'static str, matches: impl Fn(&Side) -> bool) {
        Self::signal(&self.inner.lock().unwrap(), scope, reason, matches);
    }

    pub fn device(&self, id: &str) {
        self.cancel(
            Scope::Credential,
            REVOKED,
            |side| matches!(side, Side::Incoming { credential: Some(credential), .. } if credential.id == id),
        );
    }

    pub fn token(&self, id: &str) {
        self.cancel(
            Scope::Credential,
            REVOKED,
            |side| matches!(side, Side::Incoming { credential: Some(credential), .. } if credential.token_id == id),
        );
    }

    pub(crate) fn peer(&self, id: &str) {
        self.cancel(
            Scope::Credential,
            REVOKED,
            |side| matches!(side, Side::Incoming { backend, .. } if backend == id),
        );
    }

    pub(crate) fn share(&self, id: &str, reason: &'static str) {
        self.cancel(
            Scope::Share,
            reason,
            |side| matches!(side, Side::Incoming { share, .. } if share == id),
        );
    }

    /// 更換影子倉庫之前：取消這個共享的其他流，並等已經啟動的 Git 退出。`keep` 是觸發更換的那一條。還在等目錄鎖的
    /// 只取消、不等待。期限內沒有全部退出時回 `false`。
    #[cfg(any(unix, windows))]
    pub(super) fn close_others(
        &self,
        id: &str,
        keep: Option<&str>,
        reason: &'static str,
        limit: std::time::Duration,
    ) -> bool {
        let running: Vec<String> = {
            let active = self.inner.lock().unwrap();
            let others = active.entries.iter().filter(|(flow, entry)| {
                keep != Some(flow.as_str())
                    && matches!(&entry.side, Side::Incoming { share, .. } if share == id)
            });
            others
                .filter_map(|(flow, entry)| {
                    entry
                        .generation
                        .send_modify(|generation| generation.advance(Scope::Share, reason));
                    entry.group.is_some().then(|| flow.clone())
                })
                .collect()
        };
        let started = Instant::now();
        loop {
            let busy = {
                let active = self.inner.lock().unwrap();
                running
                    .iter()
                    .any(|flow| active.entries.get(flow).is_some_and(|e| e.group.is_some()))
            };
            if !busy {
                return true;
            }
            if started.elapsed() >= limit {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }

    /// 管理動作將等同一把目錄鎖，先喚醒尚未進入提交點的接收程序。
    pub(super) fn pending_share_change(
        &self,
        id: &str,
        keep: Option<&[String]>,
        reason: &'static str,
    ) {
        self.cancel(Scope::Share, reason, |side| {
            matches!(side, Side::Incoming {
            share, backend, service: Service::ReceivePack, ..
        } if share == id && keep.is_none_or(|keep| !keep.contains(backend)))
        });
    }

    /// 撤銷指定共享上幾台遠端內核的授權：只取消這個共享上它們的流，同一台在其他共享上的同步照常進行。
    pub(crate) fn share_peers(&self, id: &str, backends: &[String]) {
        self.cancel(Scope::Share, REVOKED, |side| {
            matches!(side, Side::Incoming { share, backend, .. } if share == id && backends.contains(backend))
        });
    }

    pub(crate) fn grants(&self, id: &str, keep: &[String]) {
        self.cancel(Scope::Share, REVOKED, |side| matches!(side, Side::Incoming { share, backend, .. } if share == id && !keep.contains(backend)));
    }

    pub(crate) fn server(&self, id: &str) {
        self.cancel(Scope::Server, "连接已断开", |side| match side {
            Side::Outgoing { server } => server == id,
            Side::Incoming {
                server: Some(server),
                ..
            } => server == id,
            _ => false,
        });
    }

    pub async fn shutdown(&self) {
        {
            let mut active = self.inner.lock().unwrap();
            active.stopping = true;
            Self::signal(&active, Scope::Server, STOPPING, |_| true);
        }
        // Axum 不等待已升級的連線；在 runtime 退出前留時間送 CANCEL、回收程序組，並讓寫回自己做完。
        let _ = tokio::time::timeout(FINISH, self.drained()).await;
        // 之後不再開始新的寫回，還在做的停在下一個檢查點。
        self.writing.halt.store(true, Ordering::SeqCst);
        if tokio::time::timeout(DRAIN, self.drained()).await.is_err() {
            crate::log_warn!("停止前仍有共享文件夹的传输或写回未结束");
        }
    }

    async fn drained(&self) {
        loop {
            let (flow, writer) = (self.changed.notified(), self.writing.changed.notified());
            if self.inner.lock().unwrap().entries.is_empty()
                && self.writing.active.load(Ordering::SeqCst) == 0
            {
                return;
            }
            tokio::select! { _ = flow => {}, _ = writer => {} }
        }
    }
}
