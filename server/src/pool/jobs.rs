//! 取得副本是慢工作（大資料夾、慢網路要好幾分鐘），不能綁在一個 HTTP 請求上：請求斷了（手機切到背景、代理的上限）工作照做。
//! - [`Jobs::run`] 把工作放到背景；同一個鍵已在做時直接接上那一個。做完的結果留一陣子，讓查詢的頁面拿得到。
//! - [`Transfer`] 是正在取得的那一份：目前的進度，與取消。副本的 ID 是鍵；遠端執行用 `execute:<冪等鍵>`。
use super::PoolError;
use axum::http::StatusCode;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    future::Future,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::watch;

/// 請求最多等這麼久就先回 202；多半的取得在這之內做完，頁面不必多問一次。
pub(super) const FIRST_WAIT: Duration = Duration::from_secs(1);
/// 做完的結果保留多久給查詢的頁面。
const KEEP: Duration = Duration::from_secs(300);

pub(super) type Outcome = Result<(StatusCode, Value), PoolError>;
type Finished = Option<(Instant, Outcome)>;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Progress {
    /// `preparing`（來源整理、連線）、`receiving`、`resolving`、`writing`。
    pub phase: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub percent: Option<u8>,
    /// 已接收的位元組數。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}

impl Progress {
    /// git 的一行進度（`Receiving objects:  45% (450/1000), 12.34 MiB | 2.00 MiB/s`）；不是進度時是 `None`。
    pub(super) fn parse(line: &str) -> Option<Self> {
        let line = line.trim();
        let (title, rest) = line
            .strip_prefix("remote: ")
            .unwrap_or(line)
            .split_once(':')?;
        let phase = match title {
            "Enumerating objects" | "Counting objects" | "Compressing objects" => "preparing",
            "Receiving objects" | "Unpacking objects" => "receiving",
            "Resolving deltas" => "resolving",
            "Updating files" | "Checking out files" => "writing",
            _ => return None,
        };
        let percent = rest
            .split_once('%')
            .and_then(|(number, _)| number.trim().parse::<u8>().ok())
            .filter(|percent| *percent <= 100);
        let bytes = rest.split_once("), ").and_then(|(_, size)| {
            let mut words = size.split_whitespace();
            let number = words.next()?.parse::<f64>().ok()?;
            let unit = match words.next()?.trim_end_matches(',') {
                "bytes" => 1u64,
                "KiB" => 1 << 10,
                "MiB" => 1 << 20,
                "GiB" => 1 << 30,
                _ => return None,
            };
            Some((number * unit as f64) as u64)
        });
        Some(Self {
            phase: phase.into(),
            // 來源那邊數檔案的百分比不是取得的進度。
            percent: percent.filter(|_| phase != "preparing"),
            bytes,
        })
    }
}

pub(super) struct Transfer {
    progress: Mutex<Progress>,
    cancelled: watch::Sender<bool>,
}

impl Transfer {
    fn new() -> Self {
        Self {
            progress: Mutex::new(Progress {
                phase: "preparing".into(),
                ..Progress::default()
            }),
            cancelled: watch::channel(false).0,
        }
    }

    pub(super) fn progress(&self) -> Progress {
        self.progress.lock().unwrap().clone()
    }

    pub(super) fn set(&self, next: Progress) {
        let mut progress = self.progress.lock().unwrap();
        // 接收之後的階段沒有大小：留著已接收的大小。
        let bytes = next.bytes.or(progress.bytes);
        *progress = Progress { bytes, ..next };
    }

    pub(super) fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    pub(super) fn check(&self) -> Result<(), PoolError> {
        if *self.cancelled.borrow() {
            Err(PoolError::cancelled())
        } else {
            Ok(())
        }
    }

    /// 等到被取消。
    pub(super) async fn cancelled(&self) {
        let mut receiver = self.cancelled.subscribe();
        // 傳送端就是自己，不會先關閉。
        let _ = receiver.wait_for(|cancelled| *cancelled).await;
    }
}

/// 登記著的 [`Transfer`]；放掉時撤下。
pub(super) struct Lease {
    jobs: Arc<Inner>,
    key: String,
    transfer: Arc<Transfer>,
}

impl std::ops::Deref for Lease {
    type Target = Transfer;
    fn deref(&self) -> &Transfer {
        &self.transfer
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        let mut transfers = self.jobs.transfers.lock().unwrap();
        if transfers
            .get(&self.key)
            .is_some_and(|current| Arc::ptr_eq(current, &self.transfer))
        {
            transfers.remove(&self.key);
        }
    }
}

#[derive(Default)]
struct Inner {
    running: Mutex<HashMap<String, watch::Receiver<Finished>>>,
    transfers: Mutex<HashMap<String, Arc<Transfer>>>,
}

#[derive(Default)]
pub(crate) struct Jobs(Arc<Inner>);

impl Jobs {
    pub(super) fn transfer(&self, key: &str) -> Lease {
        let transfer = Arc::new(Transfer::new());
        self.0
            .transfers
            .lock()
            .unwrap()
            .insert(key.into(), Arc::clone(&transfer));
        Lease {
            jobs: Arc::clone(&self.0),
            key: key.into(),
            transfer,
        }
    }

    pub(super) fn transferring(&self, key: &str) -> Option<Arc<Transfer>> {
        self.0.transfers.lock().unwrap().get(key).cloned()
    }

    /// 正在做（還沒有結果）。
    pub(super) fn running(&self, key: &str) -> bool {
        let running = self.0.running.lock().unwrap();
        running
            .get(key)
            .is_some_and(|job| job.borrow().is_none() && job.has_changed().is_ok())
    }

    /// 有正在做、或剛做完還沒交出結果的工作。發問的內核每半秒問一次：做完很久都沒來拿的，是上一次留下的。
    pub(super) fn waiting(&self, key: &str) -> bool {
        const FRESH: Duration = Duration::from_secs(15);
        let running = self.0.running.lock().unwrap();
        running.get(key).is_some_and(|job| match &*job.borrow() {
            Some((at, _)) => at.elapsed() < FRESH,
            None => true,
        })
    }

    /// 在背景做 `work`；`key` 已有正在做的就接上那一個，`work` 不執行。
    pub(super) fn run<F>(&self, key: &str, work: F)
    where
        F: Future<Output = Outcome> + Send + 'static,
    {
        let mut running = self.0.running.lock().unwrap();
        running.retain(|_, job| {
            job.has_changed().is_ok()
                || job
                    .borrow()
                    .as_ref()
                    .is_some_and(|(at, _)| at.elapsed() < KEEP)
        });
        if running
            .get(key)
            .is_some_and(|job| job.borrow().is_none() && job.has_changed().is_ok())
        {
            return;
        }
        let (done, receiver) = watch::channel(None);
        running.insert(key.into(), receiver);
        tokio::spawn(async move {
            let outcome = work.await;
            done.send_replace(Some((Instant::now(), outcome)));
        });
    }

    /// 等工作做完，最多 `limit`；還在做時回 202 與進度（[`pending`]），沒有這個工作時是 `None`。
    pub(super) async fn wait(
        &self,
        key: &str,
        transfer: Option<&str>,
        limit: Duration,
    ) -> Option<Outcome> {
        let mut job = self.0.running.lock().unwrap().get(key).cloned()?;
        let outcome = match tokio::time::timeout(limit, job.wait_for(Option::is_some)).await {
            Ok(Ok(done)) => done.as_ref().map(|(_, outcome)| outcome.clone()),
            // 工作中斷（panic）：沒有結果。
            Ok(Err(_)) => Some(Err(PoolError::internal("后台任务中断"))),
            Err(_) => None,
        };
        Some(outcome.unwrap_or_else(|| {
            Ok(pending(
                transfer
                    .and_then(|key| self.transferring(key))
                    .map(|transfer| transfer.progress()),
            ))
        }))
    }

    /// 結果已交給唯一的等待者：不留著，下一次從頭做。
    pub(super) fn forget(&self, key: &str) {
        self.0.running.lock().unwrap().remove(key);
    }
}

/// 還在做：202 `{"pending":true,"progress":…}`。
pub(super) fn pending(progress: Option<Progress>) -> (StatusCode, Value) {
    (
        StatusCode::ACCEPTED,
        json!({"pending": true, "progress": progress}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn git_progress_lines_become_phases_with_sizes() {
        let parse = |line| Progress::parse(line).map(|p| (p.phase, p.percent, p.bytes));
        assert_eq!(
            parse("Receiving objects:  45% (450/1000), 12.50 MiB | 2.00 MiB/s"),
            Some(("receiving".into(), Some(45), Some(13_107_200)))
        );
        assert_eq!(
            parse("Receiving objects: 100% (3/3), 268 bytes | 268.00 KiB/s, done."),
            Some(("receiving".into(), Some(100), Some(268)))
        );
        assert_eq!(
            parse("Receiving objects:   0% (1/1000)"),
            Some(("receiving".into(), Some(0), None))
        );
        assert_eq!(
            parse("remote: Compressing objects:  33% (1/3)"),
            Some(("preparing".into(), None, None))
        );
        assert_eq!(
            parse("Updating files:  80% (8/10)"),
            Some(("writing".into(), Some(80), None))
        );
        for line in ["Cloning into 'x'...", "tap-pool: 拒绝：原因", "fatal: x: y"] {
            assert_eq!(parse(line), None, "{line}");
        }
    }

    #[tokio::test]
    async fn a_running_job_is_joined_and_its_result_stays_readable() {
        let jobs = Jobs::default();
        let lease = jobs.transfer("copy");
        let (go, gate) = tokio::sync::oneshot::channel::<()>();
        jobs.run("clone:copy", async move {
            let _ = gate.await;
            Ok((StatusCode::OK, json!({"id": "first"})))
        });
        lease.set(Progress {
            phase: "receiving".into(),
            percent: Some(10),
            bytes: Some(5),
        });
        lease.set(Progress {
            phase: "writing".into(),
            ..Progress::default()
        });
        let short = Duration::from_millis(20);
        let (status, body) = jobs
            .wait("clone:copy", Some("copy"), short)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(status, StatusCode::ACCEPTED);
        assert_eq!(body["progress"], json!({"phase":"writing","bytes":5}));
        // 正在做的不重做。
        jobs.run("clone:copy", async { panic!("不應執行") });
        assert!(jobs.running("clone:copy"));
        go.send(()).unwrap();
        for _ in 0..2 {
            let (status, body) = jobs
                .wait("clone:copy", None, Duration::from_secs(5))
                .await
                .unwrap()
                .unwrap();
            assert_eq!((status, &body["id"]), (StatusCode::OK, &json!("first")));
        }
        assert!(!jobs.running("clone:copy"));
        // 做完之後再要求就是新的一次。
        jobs.run("clone:copy", async {
            Err(PoolError::conflict("timeout", "超时"))
        });
        let error = jobs
            .wait("clone:copy", None, Duration::from_secs(5))
            .await
            .unwrap()
            .unwrap_err();
        assert_eq!(error.code, "timeout");
        assert!(jobs.wait("clone:other", None, short).await.is_none());
        drop(lease);
        assert!(jobs.transferring("copy").is_none());
    }
}
