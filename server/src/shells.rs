//! 右側欄「终端」分頁：列出、開啟會話底下的附屬終端，關掉之前看有沒有程式在前景跑。
//! 關閉用一般的 `DELETE /sessions/{id}`；輸出與輸入走一般的終端串流。規則見 `sessions::companion`。
use crate::{http::ApiError, storage::SessionInfo, AppState};
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;

type ApiResult<T> = Result<T, ApiError>;

/// `GET /sessions/{id}/shells`：這個會話的附屬終端，依號碼排。
pub async fn list(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let shells = state
        .sessions
        .shells(&id)
        .map_err(|_| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))?;
    Ok(Json(json!(shells)))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenRequest {
    cols: Option<u16>,
    rows: Option<u16>,
    /// 重新打開已結束的那一個：開新的取代它，號碼與位置不變。
    #[serde(default)]
    reopen: Option<String>,
    /// 專案動作（狀態列的「动作」）：終端的名稱（動作的名稱）與殼層起來後打進去的命令。
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    command: Option<String>,
}

/// 動作的名稱最多幾個字、命令最多多長。
const TITLE_CHARS: usize = 40;
const COMMAND_CHARS: usize = 2000;

/// 動作帶來的名稱與命令：去掉頭尾空白；空的當成沒有；太長、有控制字元（命令只能一行）的不收。
fn checked(
    title: Option<String>,
    command: Option<String>,
) -> Result<(Option<String>, Option<String>), String> {
    let clean = |text: Option<String>| {
        text.map(|text| text.trim().to_string())
            .filter(|text| !text.is_empty())
    };
    let (title, command) = (clean(title), clean(command));
    if let Some(title) = &title {
        if title.chars().count() > TITLE_CHARS || title.chars().any(char::is_control) {
            return Err(format!(
                "动作名称不能超过 {TITLE_CHARS} 个字符，且不能包含换行"
            ));
        }
    }
    if let Some(command) = &command {
        if command.chars().count() > COMMAND_CHARS || command.chars().any(char::is_control) {
            return Err(format!(
                "命令不能包含换行，且不能超过 {COMMAND_CHARS} 个字符"
            ));
        }
    }
    Ok((title, command))
}

/// `POST /sessions/{id}/shells`：在會話的專案目錄開一個終端。
pub async fn open(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<OpenRequest>,
) -> ApiResult<(StatusCode, Json<SessionInfo>)> {
    let (title, command) = checked(request.title, request.command).map_err(ApiError::bad)?;
    let shell = tokio::task::spawn_blocking(move || {
        state.sessions.open_shell(
            &id,
            request.cols,
            request.rows,
            request.reopen.as_deref(),
            title.as_deref(),
            command.as_deref(),
        )
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok((StatusCode::CREATED, Json(shell)))
}

#[derive(Deserialize)]
pub struct RunRequest {
    command: String,
}

/// `POST /sessions/{id}/shells/{shell}/run`：在已經開著、在等輸入的附屬終端裡再跑一次命令（專案動作）。
pub async fn run(
    State(state): State<Arc<AppState>>,
    Path((id, shell)): Path<(String, String)>,
    Json(request): Json<RunRequest>,
) -> ApiResult<Json<Value>> {
    let (_, command) = checked(None, Some(request.command)).map_err(ApiError::bad)?;
    let command = command.ok_or_else(|| ApiError::bad("请输入命令"))?;
    tokio::task::spawn_blocking(move || state.sessions.run_in_shell(&id, &shell, &command))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({})))
}

/// `GET /sessions/{id}/foreground`：終端前景正在跑的程式（殼層在等輸入時是 null）。
pub async fn foreground(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let runtime = state.sessions.live.lock().unwrap().get(&id).cloned();
    let command = runtime.and_then(|runtime| runtime.foreground());
    Ok(Json(json!({ "command": command })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn action_titles_and_commands_are_one_short_line() {
        let some = |text: &str| Some(text.to_string());
        assert_eq!(
            checked(some("  开发 "), some(" npm run dev  ")),
            Ok((some("开发"), some("npm run dev")))
        );
        // 空的當成沒有（一般的終端）。
        assert_eq!(checked(some("  "), None), Ok((None, None)));
        assert!(checked(some("测试"), some("npm test\nrm -rf /")).is_err());
        assert!(checked(some("两行\n名称"), None).is_err());
        assert!(checked(Some("长".repeat(41)), None).is_err());
        assert!(checked(None, Some("x".repeat(2001))).is_err());
    }
}
