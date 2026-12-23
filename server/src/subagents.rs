//! 子代理：清單上的一列（[`Subagent`]）與各 CLI 共用的幾個小工具。清單與過程照各 CLI 的紀錄外掛讀
//! （`harness/claude/subagents.rs`、`harness/codex/subagents.rs`，見 [`crate::harness::Harness::subagents`]），
//! 只讀 CLI 自己的紀錄，不改任何檔案。

use crate::transcript::Event;
use serde::Serialize;
use std::time::{SystemTime, UNIX_EPOCH};

/// 這麼久沒有新的一行、也還沒交回結果：算中斷了（CLI 被關掉、或卡住）。
pub(crate) const STALE_MS: u64 = 15 * 60 * 1000;

/// 一個子代理：清單上的一列。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Subagent {
    /// agent-<id>.jsonl 的 <id>
    pub id: String,
    /// 主對話裡開這個子代理的工具呼叫
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_use_id: Option<String>,
    /// Explore、general-purpose、Plan⋯
    pub agent_type: String,
    pub description: String,
    /// 在背景跑（主對話不等它）
    pub background: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<u64>,
    /// 用了幾次工具（不含最後交回結果那一次）
    pub tools: u32,
    /// running：還在做；done：交回結果了；stopped：沒做完就停了
    pub state: &'static str,
    /// Codex 給子代理取的名字（Heisenberg 之類）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nickname: Option<String>,
    /// 哪一種 CLI 的子代理：claude、codex（預覽照它的樣子畫）
    pub cli: &'static str,
}

/// 子代理的 ID：英數字與連字號（Codex 的對話 ID），只用來找檔案，不能跳到別的資料夾。
pub fn valid_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_millis() as u64)
}

/// 事件的時間（各種事件都可能帶 `at`）。
pub(crate) fn event_at(event: &Event) -> Option<u64> {
    serde_json::to_value(event).ok()?["at"].as_u64()
}
