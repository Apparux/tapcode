//! 設定表單的文字轉換：外掛只回傳新文字，既有設定檔 API 負責版本比對、備份與保存。
use crate::{agents::defs::Kind, http::ApiError, AppState};
use axum::{
    extract::{Path, State},
    routing::post,
    Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;

pub fn router() -> Router<Arc<AppState>> {
    Router::new().route("/agents/{id}/files/{file}/edit", post(edit))
}

#[derive(Deserialize)]
struct Request {
    content: String,
    edit: Value,
}

async fn edit(
    State(state): State<Arc<AppState>>,
    Path((id, file)): Path<(String, String)>,
    Json(request): Json<Request>,
) -> Result<Json<Value>, ApiError> {
    let value = tokio::task::spawn_blocking(move || {
        let Kind::Cli(cli) = state.sessions.configurable(&id)? else {
            anyhow::bail!("此 CLI 不支持表单编辑");
        };
        if request.content.len() > 1024 * 1024 {
            anyhow::bail!("内容超过 1 MB");
        }
        // 限定為這個 CLI 登記的檔案，不讓表單繞過原文編輯器的可編輯範圍。
        if !state
            .sessions
            .agent_files(&id)?
            .iter()
            .any(|item| item.id == file)
        {
            anyhow::bail!("没有这个设置文件");
        }
        let profiles = state.sessions.profiles(&id)?;
        let content = cli.edit_file(&file, &request.content, &request.edit, &profiles.items)?;
        Ok::<_, anyhow::Error>(json!({"content": content}))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(value))
}
