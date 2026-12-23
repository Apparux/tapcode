//! 成員會話的程序偵測：成員直接 ssh 到編譯機跑重活、
//! 在本機開禁止的程式時提醒。只偵測與提醒，不結束程序。
//!
//! 目前是空實作，呼叫點已接好（團隊的輪詢）。

use crate::{teams::TeamRecord, AppState};
use anyhow::Result;

/// 每次團隊輪詢呼叫；有變動（需要更新頁面）時回 `true`。
pub fn tick(_state: &AppState, _team: &TeamRecord, _at: u64) -> Result<bool> {
    Ok(false)
}
