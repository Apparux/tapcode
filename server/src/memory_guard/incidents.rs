//! 後端事故讀模型；原始訊號階段留在 SQLite，頁面只讀合併後的事故。

use super::protocol::{sanitize_process_name, EventRecord, EventStage};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Killed,
    Signaled,
    Failed,
    NoCandidate,
    NotifyOnly,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Incident {
    pub incident_id: String,
    pub action_id: Option<String>,
    pub session_id: Option<String>,
    pub session_title: Option<String>,
    pub at: u64,
    pub updated_at: u64,
    pub outcome: Outcome,
    pub process_name: Option<String>,
    pub rss_bytes: Option<u64>,
    pub trigger_reason: Option<String>,
    pub available_bytes: Option<u64>,
    pub threshold_bytes: Option<u64>,
    pub action: Option<String>,
}

impl Incident {
    pub(crate) fn merge(
        event: &EventRecord,
        previous: Option<&Self>,
        at: u64,
        title: Option<String>,
    ) -> Option<Self> {
        use EventStage::*;
        let matches_action = |old: &&Self| old.action_id == event.action_id;
        let after_kill = event.after_kill.unwrap_or_else(|| {
            previous
                .filter(matches_action)
                .is_some_and(|old| old.action.as_deref() == Some("kill_sent"))
        });
        let (outcome, action) = match event.stage {
            Intent => {
                return previous.map(|old| Self {
                    at: old.at.min(at),
                    ..old.clone()
                })
            }
            TermSent => (Outcome::Signaled, Some("term_sent")),
            KillSent => (Outcome::Signaled, Some("kill_sent")),
            Exited => (
                Outcome::Killed,
                Some(if after_kill {
                    "kill_exited"
                } else {
                    "term_exited"
                }),
            ),
            ExitUnconfirmed => (
                Outcome::Signaled,
                Some(if after_kill { "kill_sent" } else { "term_sent" }),
            ),
            Failed => (
                Outcome::Failed,
                Some(if after_kill {
                    "kill_failed"
                } else {
                    "term_failed"
                }),
            ),
            Cancelled if event.detail.as_deref() == Some("skippedBeforeTerm") => {
                (Outcome::NoCandidate, None)
            }
            Cancelled => (Outcome::Signaled, Some("term_sent")),
            NoCandidate => (Outcome::NoCandidate, None),
            NotifyOnly if event.detail.as_deref() == Some("actionBudgetExhausted") => {
                (Outcome::NotifyOnly, Some("action_budget_exhausted"))
            }
            NotifyOnly | StorageUnavailable => (Outcome::NotifyOnly, Some("notify_only")),
        };
        if let Some(old) = previous {
            // 遲到或重播只可補首次時間；已確認退出與終態不被新的中間階段覆蓋。
            if event.at_unix_ms < old.updated_at
                || (old.outcome != Outcome::Signaled && outcome == Outcome::Signaled)
                || (old.outcome == Outcome::Killed && outcome != Outcome::Killed)
                || (old.action.as_deref() == Some("kill_sent")
                    && action == Some("term_sent")
                    && matches_action(&old))
            {
                return Some(Self {
                    at: old.at.min(at),
                    ..old.clone()
                });
            }
        }
        Some(Self {
            incident_id: event.incident_id.clone(),
            action_id: event.action_id.clone(),
            session_id: event.session_id.clone(),
            session_title: title,
            at: previous.map_or(at, |old| old.at.min(at)),
            updated_at: event.at_unix_ms,
            outcome,
            process_name: event
                .process_name
                .as_deref()
                .map(sanitize_process_name)
                .filter(|name| !name.is_empty()),
            rss_bytes: event.rss_bytes,
            trigger_reason: match event.trigger_path.as_deref() {
                Some("lowAvailable") => Some("low_available".into()),
                Some("sustainedPressure") => Some("pressure".into()),
                Some("criticalLowAvailable") => Some("critical_low".into()),
                _ => None,
            },
            available_bytes: (event.total_bytes != 0).then_some(event.available_bytes),
            threshold_bytes: (event.total_bytes != 0).then_some(event.low_watermark_bytes),
            action: action.map(str::to_owned),
        })
    }

    pub(crate) fn message(&self) -> String {
        let name = self.process_name.as_deref().unwrap_or("程序");
        let size = self.rss_bytes.map(|n| {
            if n >= 1 << 30 {
                format!("{:.1} GB", n as f64 / (1u64 << 30) as f64)
            } else {
                format!("{:.0} MB", n as f64 / (1u64 << 20) as f64)
            }
        });
        match self.outcome {
            Outcome::Killed => {
                let usage = size.map_or_else(String::new, |size| format!("（当时占用 {size}）"));
                format!("内存不足，已结束 {name}{usage}。会话仍在运行。")
            }
            Outcome::Signaled => format!("已请求结束 {name}，尚未确认退出。"),
            Outcome::Failed => "未能结束程序，本机内存仍然不足。".into(),
            Outcome::NoCandidate => "本机内存不足，未找到可安全结束的会话程序。".into(),
            Outcome::NotifyOnly if self.action.as_deref() == Some("action_budget_exhausted") => {
                "本机内存不足，十分钟内已达到自动结束上限，本次仅提醒。".into()
            }
            Outcome::NotifyOnly if self.process_name.is_some() => {
                let usage = size.map_or_else(String::new, |size| format!("（占用 {size}）"));
                format!("本机内存不足，检测到 {name}{usage}，当前为仅提醒模式，未自动结束。")
            }
            Outcome::NotifyOnly => "本机内存不足，当前为仅提醒模式，未自动结束任何程序。".into(),
        }
    }
}
