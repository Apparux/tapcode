//! 共享資料夾的通知：來源這台的寫回停下（共享封鎖）、副本這台的推送被拒絕，以及離線時記下的推送之後的結果。頁面在眼前時不送，畫面上已經看得到。
use super::{pushes, replicas::Replica, shares};
use crate::{
    push::{FolderRef, Message},
    storage::now,
    AppState,
};
use std::{sync::Arc, time::Duration};

/// 推送被拒絕後先等這麼久：CLI 通常會自己拉取再推，期間推成了（或又推了一次）就不送。
const REJECTED_GRACE: Duration = Duration::from_secs(60);

fn send(state: &AppState, replica: bool, id: &str, title: &str, body: &str, urgent: bool) {
    let at = now();
    if state.push.quiet(at) {
        return;
    }
    let Ok(backend) = state.store.backend_id() else {
        return;
    };
    let folder = FolderRef {
        replica,
        id: id.into(),
        backend,
    };
    state
        .push
        .dispatch(Message::folder(folder, title, body, urgent, at));
}

/// 共享剛轉為封鎖。只在狀態改變的那一次呼叫：重啟後照紀錄恢復的封鎖不再送一次。
pub(super) fn blocked(state: &AppState, share: &str) {
    let name = shares::load_share(&state.store, share)
        .ok()
        .flatten()
        .map(|share| share.name)
        .unwrap_or_default();
    send(
        state,
        false,
        share,
        &format!("共享文件夹「{name}」已停止写回"),
        "对方推送的改动未能全部写回本机，处理后才能继续同步。",
        true,
    );
}

/// 等來源恢復連線的推送已送出。未被接收的由 [`rejected`] 通知，結果待確認的不通知。
pub(super) fn delivered(state: &AppState, row: &Replica, push: &pushes::Push) {
    let (title, body, urgent) = match push.state.as_str() {
        "synced" => (
            format!("「{}」已自动推送", row.name),
            format!("改动已写回「{}」。", row.server_name),
            false,
        ),
        "conflict" => (
            format!("「{}」已推送，写回已停止", row.name),
            format!("请在「{}」处理写回冲突后继续同步。", row.server_name),
            true,
        ),
        _ => return,
    };
    send(state, true, &row.id, &title, &body, urgent);
}

/// 等來源恢復連線的推送沒有完成，不會再自動重試。
pub(super) fn undelivered(state: &AppState, row: &Replica, reason: &str) {
    send(
        state,
        true,
        &row.id,
        &format!("「{}」的自动推送未完成", row.name),
        reason,
        false,
    );
}

/// 推送被拒絕。推送紀錄在等待期間變了（重試成功、又推了一次）就不送。
pub(super) fn rejected(state: &Arc<AppState>, row: &Replica, stream: &str) {
    let (state, row, stream) = (state.clone(), row.clone(), stream.to_owned());
    tokio::spawn(async move {
        tokio::time::sleep(REJECTED_GRACE).await;
        if let Some(reason) = still_rejected(&state, &row.id, &stream) {
            send(
                &state,
                true,
                &row.id,
                &format!("「{}」的推送未被接收", row.name),
                &reason,
                false,
            );
        }
    });
}

fn still_rejected(state: &AppState, replica: &str, stream: &str) -> Option<String> {
    let push = pushes::latest(&state.store, replica).ok().flatten()?;
    (push.stream == stream && push.state == "not_received").then(|| {
        push.message
            .filter(|text| !text.is_empty())
            .unwrap_or_else(|| "请打开副本查看原因。".into())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_rejected_push_only_notifies_while_it_stays_the_latest() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let add = |stream: &str, status: &str, message: Option<&str>, at: u64| {
            state
                .store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO pool_pushes(stream,replica_id,state,message,created_at,updated_at) VALUES(?1,'copy',?2,?3,?4,?4)",
                    rusqlite::params![stream, status, message, at],
                )
                .unwrap();
        };
        assert_eq!(still_rejected(&state, "copy", "first"), None);
        add("first", "not_received", Some("分支不一致"), 1);
        assert_eq!(
            still_rejected(&state, "copy", "first").as_deref(),
            Some("分支不一致")
        );
        // CLI 自己又推了一次並成功：先前那一次不再通知。
        add("second", "synced", None, 2);
        assert_eq!(still_rejected(&state, "copy", "first"), None);
        assert_eq!(still_rejected(&state, "copy", "second"), None);
    }

    #[tokio::test]
    async fn an_open_page_keeps_notices_quiet() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let mut notices = state.push.subscribe();
        send(&state, true, "copy", "标题", "内容", false);
        let notice: serde_json::Value = serde_json::from_str(&notices.try_recv().unwrap()).unwrap();
        assert!(notice["url"]
            .as_str()
            .unwrap()
            .starts_with("/#/pool/replica/copy?server="));
        let page = state.push.page(now());
        page.report(true, now());
        send(&state, true, "copy", "标题", "内容", false);
        assert!(notices.try_recv().is_err());
    }
}
