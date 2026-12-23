//! 編譯機排隊：`team run`、`team queue`、`team cancel` 與驗證共用的
//! 空位與記憶體門檻。
//!
//! 目前是空實作：`team` 的 IPC 分派已接好，回「尚未启用」。

use crate::{
    teams::{TeamMemberRecord, TeamRecord},
    AppState,
};
use anyhow::{bail, Result};
use serde_json::Value;

/// `team run`、`team queue`、`team cancel`（`command` 是子命令名稱）。
pub fn ipc(
    _state: &AppState,
    _team: &TeamRecord,
    _me: &TeamMemberRecord,
    command: &str,
    _req: &Value,
) -> Result<Value> {
    bail!("编译机排队尚未启用（team {command}）")
}
