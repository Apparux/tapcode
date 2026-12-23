//! 帳號的用量重置（CLI 的方案用完時重新計算額度的次數）：資料結構供 CPA 與相容介面共用。
//! 為降低風控，已停用由後端啟動 CLI 直連官方查詢或核銷重置次數的介面（`GET /agents/{id}/resets`、
//! `POST /agents/{id}/resets/use` 一律回傳 400）。

use crate::{http::ApiError, AppState};
use axum::{
    extract::{Path, State},
    Json,
};
use serde::{Deserialize, Serialize};
use std::sync::Arc;

const DISABLED_REASON: &str = "为降低风控，已停用直连官方的用量重置接口";

/// 帳號還有幾次用量重置。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Resets {
    /// 還能用幾次；CLI 沒有給這項資訊時是 None。
    pub available: Option<u64>,
    /// 可用的每一次（CLI 可能只列前幾次，比 `available` 少）。
    pub credits: Vec<ResetCredit>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResetCredit {
    pub id: String,
    /// CLI 給的名稱與說明（可能沒有）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// 何時給的、何時到期（Unix 秒；不會到期的沒有）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub granted_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<u64>,
}

/// 用掉一次的結果。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ResetOutcome {
    /// 用掉一次，額度重新計算。
    Reset,
    /// 現在的額度不需要重置，沒有用掉。
    NothingToReset,
    /// 沒有可用的次數。
    NoCredit,
    /// 同一次已經用過（重送的請求）。
    AlreadyRedeemed,
}

/// 查詢用量重置（已停用，不啟動直連官方的 CLI 服務）。
pub async fn read(
    State(_state): State<Arc<AppState>>,
    Path(_id): Path<String>,
) -> Result<Json<Resets>, ApiError> {
    Err(disabled_error())
}

#[derive(Serialize)]
#[allow(dead_code)]
pub struct Used {
    outcome: ResetOutcome,
    /// 用過之後還有幾次（再問一次；問不到時省略）。
    #[serde(skip_serializing_if = "Option::is_none")]
    resets: Option<Resets>,
}

/// 用哪一次（`Resets` 列出的 ID）；沒寫由 CLI 挑下一次可用的。
#[derive(Deserialize, Default)]
#[allow(dead_code)]
pub struct UseInput {
    #[serde(default, rename = "creditId")]
    credit_id: Option<String>,
}

/// 用掉一次用量重置（已停用，不啟動直連官方的 CLI 服務）。
pub async fn use_one(
    State(_state): State<Arc<AppState>>,
    Path(_id): Path<String>,
    Json(_input): Json<UseInput>,
) -> Result<Json<Used>, ApiError> {
    Err(disabled_error())
}

fn disabled_error() -> ApiError {
    ApiError::bad(DISABLED_REASON)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::StatusCode;

    #[test]
    fn direct_official_resets_endpoints_are_disabled() {
        let error = disabled_error();
        assert_eq!(error.0, StatusCode::BAD_REQUEST);
        assert_eq!(error.1, DISABLED_REASON);
    }
}
