//! 實測的效能指標（設定 → 性能 → 实测指标）：紀錄寫入到推送給頁面的延遲、頁面收到到畫好的延遲
//! （頁面回報）、後端的 CPU 與常駐記憶體、事件連線壓縮前後的位元組與花的時間、幾個連線共用
//! 一次解析、長紀錄的回退分支掃描。只在記憶體裡留最近的一段，不寫檔、不送到別處。

use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex, OnceLock,
    },
    time::Duration,
};

/// 每種延遲留最近這麼多筆；報告只看最近 10 分鐘。
const KEEP: usize = 512;
const WINDOW_MS: u64 = 10 * 60_000;
/// 多久量一次 CPU 與記憶體，留多少筆（5 秒一筆，留 10 分鐘）。
const SAMPLE_EVERY: Duration = Duration::from_secs(5);
const SAMPLES: usize = 120;
/// 留最近幾次長紀錄的掃描。
const SCANS: usize = 12;

#[derive(Default)]
pub struct Metrics {
    /// 紀錄寫入（檔案的修改時間）到推送給頁面（毫秒）。
    push: Mutex<VecDeque<(u64, f64)>>,
    /// 頁面收到到處理完（React 提交）、到畫完那一幀（毫秒，頁面回報）。
    render: Mutex<VecDeque<(u64, f64)>>,
    paint: Mutex<VecDeque<(u64, f64)>>,
    /// 回退分支的掃描：時間、掃了幾位元組、花幾毫秒、是不是接著存的結果掃。
    scans: Mutex<VecDeque<(u64, u64, f64, bool)>>,
    /// CPU（佔一個核心的百分比）與常駐記憶體：時間、百分比、位元組。
    process: Mutex<VecDeque<(u64, f64, u64)>>,
    /// 每取樣一次（CPU、記憶體）加一：開著「实测指标」的頁面看到變了就收到新的一份。
    revision: AtomicU64,
    /// 事件連線送出的：壓縮前、送出的位元組，壓縮過的則數、沒壓縮的則數，壓縮花的微秒。
    raw: AtomicU64,
    wire: AtomicU64,
    packed: AtomicU64,
    plain: AtomicU64,
    packing: AtomicU64,
    /// 讀紀錄：自己解析的、用別的連線剛解析好的。
    parsed: AtomicU64,
    shared: AtomicU64,
}

pub fn metrics() -> &'static Metrics {
    static METRICS: OnceLock<Metrics> = OnceLock::new();
    METRICS.get_or_init(Metrics::default)
}

fn record(samples: &Mutex<VecDeque<(u64, f64)>>, value: f64) {
    if !value.is_finite() || value < 0.0 {
        return;
    }
    let mut samples = samples.lock().unwrap();
    samples.push_back((crate::storage::now(), value));
    while samples.len() > KEEP {
        samples.pop_front();
    }
}

/// 最近 10 分鐘的筆數、中位數、第 95 百分位、最大值（毫秒，取到小數一位）。
fn summary(samples: &Mutex<VecDeque<(u64, f64)>>, now: u64) -> Value {
    let mut values: Vec<f64> = samples
        .lock()
        .unwrap()
        .iter()
        .filter(|(at, _)| now.saturating_sub(*at) <= WINDOW_MS)
        .map(|(_, value)| *value)
        .collect();
    if values.is_empty() {
        return json!({ "count": 0 });
    }
    values.sort_by(f64::total_cmp);
    let pick = |fraction: f64| {
        let index = ((values.len() - 1) as f64 * fraction).round() as usize;
        (values[index] * 10.0).round() / 10.0
    };
    json!({
        "count": values.len(),
        "p50": pick(0.5),
        "p95": pick(0.95),
        "max": pick(1.0),
    })
}

impl Metrics {
    pub fn push_latency(&self, ms: f64) {
        record(&self.push, ms);
    }

    /// 頁面回報的「收到到處理完」：太大的（頁面在背景、被凍結）不算。
    /// 取樣過幾次（見 `revision` 欄位）。
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    pub fn render_latency(&self, ms: f64) {
        if ms <= 60_000.0 {
            record(&self.render, ms);
        }
    }

    /// 頁面回報的「收到到畫完那一幀」。
    pub fn paint_latency(&self, ms: f64) {
        if ms <= 60_000.0 {
            record(&self.paint, ms);
        }
    }

    pub fn scan(&self, bytes: u64, ms: f64, resumed: bool) {
        let mut scans = self.scans.lock().unwrap();
        scans.push_back((crate::storage::now(), bytes, ms, resumed));
        while scans.len() > SCANS {
            scans.pop_front();
        }
    }

    /// 事件連線送出一則：壓縮前與送出的位元組；`packing` 是壓縮花的時間（沒壓縮是 None）。
    pub fn sent(&self, raw: usize, wire: usize, packing: Option<Duration>) {
        self.raw.fetch_add(raw as u64, Ordering::Relaxed);
        self.wire.fetch_add(wire as u64, Ordering::Relaxed);
        match packing {
            Some(spent) => {
                self.packed.fetch_add(1, Ordering::Relaxed);
                self.packing
                    .fetch_add(spent.as_micros() as u64, Ordering::Relaxed);
            }
            None => {
                self.plain.fetch_add(1, Ordering::Relaxed);
            }
        }
    }

    /// 讀了一次紀錄：`shared` 是用了別的連線剛解析好的結果。
    pub fn parse(&self, shared: bool) {
        if shared {
            self.shared.fetch_add(1, Ordering::Relaxed);
        } else {
            self.parsed.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn report(&self) -> Value {
        let now = crate::storage::now();
        let process: Vec<Value> = self
            .process
            .lock()
            .unwrap()
            .iter()
            .map(|(at, cpu, rss)| json!({ "at": at, "cpu": cpu, "rss": rss }))
            .collect();
        let scans: Vec<Value> = self
            .scans
            .lock()
            .unwrap()
            .iter()
            .rev()
            .map(|(at, bytes, ms, resumed)| {
                json!({ "at": at, "bytes": bytes, "ms": (ms * 10.0).round() / 10.0, "resumed": resumed })
            })
            .collect();
        let load = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        json!({
            "since": started(),
            "push": summary(&self.push, now),
            "render": summary(&self.render, now),
            "paint": summary(&self.paint, now),
            "process": process,
            "scans": scans,
            "wire": {
                "raw": load(&self.raw),
                "sent": load(&self.wire),
                "packed": load(&self.packed),
                "plain": load(&self.plain),
                "packingMs": load(&self.packing) / 1000,
            },
            "parse": { "parsed": load(&self.parsed), "shared": load(&self.shared) },
        })
    }
}

/// 服務啟動的時間（毫秒）：累計的數字從這時候算起。
fn started() -> u64 {
    static STARTED: OnceLock<u64> = OnceLock::new();
    *STARTED.get_or_init(crate::storage::now)
}

/// 每 5 秒量一次這個程序的 CPU 與常駐記憶體（照 system.rs 問）。
pub fn spawn(mut shutdown: tokio::sync::watch::Receiver<bool>) {
    started();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(SAMPLE_EVERY);
        let mut previous: Option<(u64, Duration)> = None;
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let Some((used, rss)) = crate::system::own_usage() else {
                continue;
            };
            let at = crate::storage::now();
            if let Some((last_at, last_used)) = previous {
                let wall = at.saturating_sub(last_at) as f64 / 1000.0;
                let cpu = used.saturating_sub(last_used).as_secs_f64();
                if wall > 0.0 {
                    let percent = (cpu / wall * 1000.0).round() / 10.0;
                    let mut samples = metrics().process.lock().unwrap();
                    samples.push_back((at, percent, rss));
                    while samples.len() > SAMPLES {
                        samples.pop_front();
                    }
                }
            }
            previous = Some((at, used));
            metrics().revision.fetch_add(1, Ordering::Relaxed);
            crate::events::notify();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn summaries_pick_percentiles_from_recent_samples() {
        let samples = Mutex::new(VecDeque::new());
        for value in 1..=100 {
            record(&samples, value as f64);
        }
        record(&samples, f64::NAN);
        let now = crate::storage::now();
        let report = summary(&samples, now);
        assert_eq!(report["count"], 100);
        assert_eq!(report["p50"], 51.0);
        assert_eq!(report["p95"], 95.0);
        assert_eq!(report["max"], 100.0);
        // 10 分鐘之前的不算
        assert_eq!(summary(&samples, now + WINDOW_MS + 1)["count"], 0);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn the_process_can_be_measured() {
        let (used, rss) = crate::system::own_usage().unwrap();
        assert!(rss > 0);
        assert!(used < Duration::from_secs(3600));
    }
}
