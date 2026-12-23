//! 會話的工作目錄：只改這個會話，以重新連接保留對話，不改共用的專案路徑。
use crate::{http::ApiError, AppState};
use anyhow::{bail, Context, Result};
use axum::{
    extract::{Path, State},
    routing::get,
    Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    path::{Path as FsPath, PathBuf},
    sync::Arc,
};

pub fn router() -> Router<Arc<AppState>> {
    Router::new().route("/sessions/{id}/directory", get(read).post(change))
}

/// 相對路徑照會話目前的目錄解析；正規化連結後才檢查 worktree 範圍。
pub(super) fn resolve(current: &FsPath, path: &str, home: Option<&FsPath>) -> Result<PathBuf> {
    let path = path.trim();
    if path.is_empty() {
        bail!("请选择工作目录");
    }
    if path.len() > 4096 || path.contains(['\0', '\n', '\r']) {
        bail!("目录格式有误");
    }
    let path = if path == "~" || path.starts_with("~/") {
        home.context("无法读取用户目录")?
            .join(path.strip_prefix("~/").unwrap_or(""))
    } else {
        let path = PathBuf::from(path);
        if path.is_absolute() {
            path
        } else {
            current.join(path)
        }
    };
    let path = crate::winpath::strip_verbatim_path(
        std::fs::canonicalize(path).context("工作目录不存在或无法访问")?,
    );
    if !path.is_dir() {
        bail!("请选择目录，不能选择文件");
    }
    std::fs::read_dir(&path).context("无法读取工作目录")?;
    Ok(path)
}

/// 目標在等待期間可能被換成連結，第一次選擇與實際重啟前都必須檢查正規化後的路徑。
pub(super) fn within_worktree(info: &crate::storage::SessionInfo, target: &FsPath) -> Result<()> {
    if let Some(worktree) = info.worktree.as_ref().filter(|tree| tree.live()) {
        let root = crate::winpath::strip_verbatim_path(
            std::fs::canonicalize(&worktree.path).context("worktree 目录不存在")?,
        );
        if !target.starts_with(root) {
            bail!("当前会话使用 worktree，请选择该 worktree 内的目录");
        }
    }
    Ok(())
}

async fn read(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> std::result::Result<Json<Value>, ApiError> {
    let path = state
        .sessions
        .work_dir(&id)
        .map_err(ApiError::bad)?
        .ok_or_else(|| ApiError::bad("会话不存在"))?;
    let pending = state
        .sessions
        .live_runtimes()
        .into_iter()
        .find_map(|runtime| {
            if runtime.info.lock().unwrap().id != id {
                return None;
            }
            let reconnect = runtime.reconnect.lock().unwrap();
            (reconnect.pending || reconnect.running)
                .then(|| reconnect.directory.clone())
                .flatten()
        });
    Ok(Json(json!({"path":path,"pending":pending})))
}

#[derive(Deserialize)]
struct Change {
    path: String,
}

async fn change(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<Change>,
) -> std::result::Result<Json<Value>, ApiError> {
    let (session, pending, path) =
        tokio::task::spawn_blocking(move || state.sessions.change_directory(&id, &request.path))
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
    Ok(Json(
        json!({"session":session,"pending":pending,"path":path}),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn directories_resolve_relative_paths_home_and_symlinks_but_reject_files() {
        let root = tempfile::tempdir().unwrap();
        let child = root.path().join("nodeseek");
        std::fs::create_dir(&child).unwrap();
        let expected = crate::winpath::strip_verbatim_path(std::fs::canonicalize(&child).unwrap());
        assert_eq!(resolve(root.path(), "nodeseek", None).unwrap(), expected);
        assert_eq!(
            resolve(root.path(), "~/nodeseek", Some(root.path())).unwrap(),
            expected
        );
        assert_eq!(
            resolve(root.path(), "~", Some(root.path())).unwrap(),
            crate::winpath::strip_verbatim_path(std::fs::canonicalize(root.path()).unwrap())
        );
        std::fs::write(root.path().join("file"), "text").unwrap();
        for input in ["", "missing", "file", "a\nb", "a\0b"] {
            assert!(resolve(root.path(), input, None).is_err(), "{input:?}");
        }
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&child, root.path().join("link")).unwrap();
            assert_eq!(resolve(root.path(), "link", None).unwrap(), expected);
        }
    }
}
