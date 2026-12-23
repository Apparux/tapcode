//! 工作中送出的訊息：CLI 正在忙時先排隊，這一輪結束、CLI 空下來再一則一則送進終端。
//! 同一個每秒的迴圈也記下每個會話的 CLI 狀態（忙、空閒、等你）與開始的時間，隨會話快照推送，
//! 會話欄據此顯示「工作中 3 分钟」「完成」之類的狀態。
//!
//! 佇列放在後端：手機鎖屏或關掉頁面也照樣送出，每台裝置看到同一份（隨會話快照推送）。
//! 每次變動依會話 ID 存入資料庫。重新接回後仍讓使用者的訊息先送，各類維持原順序；傳送中的訊息可能已寫入終端，標成失敗，不自動重送。
//! CLI 是否空著只看它自己的紀錄：Claude Code 的程序登記（idle／busy／waiting），Codex 的
//! rollout 最後一輪有沒有結束。判斷不出來時不送，免得把文字打進權限確認之類的畫面。

use crate::{
    sessions::{reconnect, Manager, Runtime, SendFailure},
    storage::{now, Store},
    AppState,
};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    sync::{atomic::Ordering, Arc},
    time::Duration,
};
use uuid::Uuid;

/// 一則最多幾個字；佇列最多幾則。
pub(crate) const TEXT_LIMIT: usize = 8000;
pub(crate) const LIMIT: usize = 10;
/// 送出一則之後等 CLI 開始忙；等不到（例如只是本地命令）這麼久之後也算送達。
pub(crate) const PICKUP_MS: u64 = 8000;
/// CLI 要連續空著這麼多次（每秒看一次）才送：剛結束的一輪可能還在收尾。
const SETTLE: u8 = 2;

/// 一則排隊訊息走到哪裡：待發送、傳送中、傳送失敗。寫進 CLI 之後就離開佇列（對話裡看得到它）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Delivery {
    #[default]
    Pending,
    Sending,
    Failed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TeamKind {
    Notice,
    Task,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "source", rename_all = "lowercase")]
pub(crate) enum QueueOrigin {
    User,
    Team {
        #[serde(rename = "teamKind")]
        kind: TeamKind,
    },
}

#[derive(Debug)]
pub(crate) struct EditTeamMessage;

impl std::fmt::Display for EditTeamMessage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("团队自动发送的消息不能修改")
    }
}

impl std::error::Error for EditTeamMessage {}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Queued {
    pub id: String,
    pub text: String,
    pub at: u64,
    pub state: Delivery,
    /// 舊資料缺少來源；在 Store 讀回時依送達資訊與任務紀錄補齊。
    #[serde(flatten, default)]
    pub(crate) origin: Option<QueueOrigin>,
    /// 同次入列的多段自動訊息共用一個組別。舊訊息沒有組別，視為各自獨立。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) group: Option<String>,
    /// 同組已有一段成功寫入；跟剩餘各段一起保存，重啟後仍先送完它們。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) group_started: bool,
    /// 傳送失敗的原因。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// 失敗前可能已經寫進 CLI 一部分（貼了一部分，或貼上了、回車沒按）：不自動重送，重送前
    /// 要先到終端看一下，免得同一件事做兩次。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub partial: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) team_notice: Option<TeamNoticeDelivery>,
    /// 職務訊息的收件權版本。每個分段各自核對，舊佇列可以沒有此欄位。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) leader_route: Option<crate::teams::leadership::Route>,
    /// 訊息來源與前言分界中繼資料（供寫入 CLI 前建立來源追蹤記錄用，舊佇列可以沒有此欄位）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) delivery_origin: Option<crate::message_origin::QueuedOrigin>,
    /// 心跳進度提醒所綁定的任務與派送：任務結束、取消或改派時撤回，送出前再核對一次。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) progress_reminder: Option<ProgressReminderRef>,
}

impl Queued {
    fn is_team(&self) -> bool {
        matches!(self.origin, Some(QueueOrigin::Team { .. }))
    }

    /// 組內已寫入的前段可能正在等後文，不能讓使用者訊息插入失敗段之前。
    fn hard_failure(&self) -> bool {
        self.state == Delivery::Failed && (self.partial || !self.is_team() || self.group_started)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TeamNoticeDelivery {
    pub team_id: String,
    pub payload: serde_json::Value,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ProgressReminderRef {
    pub team_id: String,
    pub task_id: String,
    pub task_code: String,
    pub attempt_id: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CliState {
    Idle,
    Busy,
    /// 這一輪先停下來等子代理（或背景的 Workflow）：CLI 收得到你的輸入，它們回報時 CLI 會自己
    /// 接著做，所以還沒做完（見 transcript.rs 的 `Event::Pause`）。
    Background,
    /// 在等你回應（權限確認、提問）。
    Waiting,
    Unknown,
}

impl CliState {
    /// CLI 這時收得進新的一則（空著，或停下來等子代理）。
    pub fn takes_input(self) -> bool {
        matches!(self, Self::Idle | Self::Background)
    }
}

#[derive(Default)]
pub struct Queue {
    storage: Option<(Arc<Store>, String)>,
    wake: Arc<tokio::sync::Notify>,
    archive_before_write: bool,
    input_frozen: bool,
    freeze_retry_at: Option<std::time::Instant>,
    input_generation: u64,
    items: Vec<Queued>,
    /// 剛送出的那一則與時間；CLI 接手（開始忙）或逾時後清掉，沒寫進去時也清掉。
    sent: Option<(String, u64)>,
    picked: bool,
    idle: u8,
    /// 全新（非恢復）會話尚未進入任何回合前為 `true`：首次見到 `Idle` 即可送出第一則訊息，不必等兩次輪詢。
    fresh: bool,
}

impl Queue {
    pub(crate) fn persistent(store: Arc<Store>, id: &str) -> Self {
        let mut queue = Self {
            storage: Some((store, id.into())),
            ..Self::default()
        };
        queue.refresh_input_state();
        queue
    }

    pub(crate) fn with_wake(mut self, wake: Arc<tokio::sync::Notify>) -> Self {
        self.wake = wake;
        self
    }

    pub(crate) fn mark_fresh(&mut self) {
        self.fresh = true;
    }

    pub fn has_worked(&self) -> bool {
        !self.fresh
    }

    #[cfg(test)]
    pub fn fresh() -> Self {
        Self {
            fresh: true,
            ..Self::default()
        }
    }

    fn refresh_input_state(&mut self) {
        let Some((store, id)) = &self.storage else {
            return;
        };
        let frozen = store.leadership_seat(id).and_then(|leader| {
            if leader {
                store.leader_input_frozen(id)
            } else {
                Ok(false)
            }
        });
        match frozen {
            Ok(frozen) => {
                if self.freeze_retry_at.take().is_some() || self.input_frozen != frozen {
                    self.input_generation = self.input_generation.wrapping_add(1);
                }
                self.input_frozen = frozen;
            }
            Err(error) => {
                crate::log_warn!("无法核对会话 {} 的统筹交接状态，将重试：{error:#}", id);
                self.freeze_retry_at =
                    Some(std::time::Instant::now() + std::time::Duration::from_secs(1));
            }
        }
    }

    pub(crate) fn reattach(store: Arc<Store>, id: &str) -> Result<Self> {
        let (items, inferred_origin) = store.session_queue_with_legacy_origin(id)?;
        let mut interrupted = false;
        let mut restored = Vec::with_capacity(items.len());
        for mut item in items {
            if let Some(notice) = &item.team_notice {
                match crate::teams::leader_leave::discard_reattached_segment(&store, notice) {
                    Ok(true) => {
                        interrupted = true;
                        continue;
                    }
                    Ok(false) => (),
                    Err(error) => crate::log_warn!("无法核对交接消息送达收据：{error:#}"),
                }
            }
            if crate::teams::outbox::is_item(&item) {
                match crate::teams::outbox::recovered_item(&store, &item.id)? {
                    None => {
                        interrupted = true;
                        continue;
                    }
                    Some(Delivery::Pending) if item.state == Delivery::Sending => {
                        item.state = Delivery::Pending;
                        interrupted = true;
                    }
                    Some(Delivery::Failed) if item.state != Delivery::Failed => {
                        item.state = Delivery::Failed;
                        item.partial = true;
                        item.error = Some("发送结果尚未确认，请检查终端".into());
                        interrupted = true;
                    }
                    _ => {}
                }
            } else if item.state == Delivery::Sending {
                item.state = Delivery::Failed;
                item.partial = true;
                item.error = Some("发送期间后端重新启动，请检查终端后再重试".into());
                interrupted = true;
            }
            restored.push(item);
        }
        if interrupted {
            // 中斷後的投遞狀態必須保存，避免把可能已寫入的項目重新送出。
            store.save_queue(id, &restored)?;
        } else if inferred_origin {
            // 舊來源可重算，無法補存時仍保留已讀回的整個佇列。
            if let Err(error) = store.save_queue(id, &restored) {
                crate::log_warn!("队列已恢复，但未能保存旧消息的来源：{error:#}");
            }
        }
        let mut queue = Self::persistent(store, id);
        queue.items = restored;
        Ok(queue)
    }

    pub(crate) fn recover(store: Arc<Store>, id: &str, title: &str) -> Self {
        match Self::reattach(store.clone(), id) {
            Ok(queue) => queue,
            Err(error) => {
                crate::log_warn!("无法恢复会话「{title}」的排队消息，将使用空队列：{error:#}");
                let archive = store.archive_queue(id);
                let mut queue = Self::persistent(store, id);
                if let Err(error) = archive {
                    crate::log_warn!(
                        "无法备份会话「{title}」的原队列，将在下次保存前重试：{error:#}"
                    );
                    queue.archive_before_write = true;
                }
                queue
            }
        }
    }

    fn replace(&mut self, items: Vec<Queued>) -> Result<()> {
        if let Some((store, id)) = &self.storage {
            if self.archive_before_write {
                store.archive_queue(id)?;
                self.archive_before_write = false;
            }
            store.save_queue(id, &items)?;
        }
        self.items = items;
        Ok(())
    }

    pub(crate) fn input_ticket(&self) -> u64 {
        self.input_generation
    }

    pub(crate) fn require_input(&mut self, ticket: u64) -> Result<()> {
        let frozen = self.input_frozen();
        anyhow::ensure!(
            !frozen && ticket == self.input_generation,
            "统筹交接期间不能输入"
        );
        Ok(())
    }

    pub(crate) fn input_frozen(&mut self) -> bool {
        if self
            .freeze_retry_at
            .is_some_and(|at| std::time::Instant::now() >= at)
        {
            self.refresh_input_state();
        }
        self.input_frozen || self.freeze_retry_at.is_some()
    }

    /// 已提交 SQLite 交易；呼叫端仍持有同一把佇列鎖。
    pub(crate) fn handover_committed(&mut self, items: Vec<Queued>, frozen: bool) {
        self.items = items;
        if self.freeze_retry_at.take().is_some() || self.input_frozen != frozen {
            self.input_generation = self.input_generation.wrapping_add(1);
            self.input_frozen = frozen;
            self.sent = None;
            self.picked = false;
            self.idle = 0;
        }
    }

    #[cfg(test)]
    pub(crate) fn handover_parts(
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
    ) -> Result<Vec<Queued>> {
        Self::handover_parts_with_origins(texts, at, origin, notice, None)
    }

    pub(crate) fn handover_parts_with_origins(
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
    ) -> Result<Vec<Queued>> {
        Self::default().with_appended(texts, at, origin, notice, origins)
    }

    pub fn items(&self) -> &[Queued] {
        &self.items
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// 還有要送的（待發送、傳送中）；失敗的不算，那要等你處理。
    pub fn waiting(&self) -> bool {
        self.items.iter().any(|item| item.state != Delivery::Failed)
    }

    /// 沒有正在送的、也沒有剛送出還可能等 CLI 接手的（送出後 `PICKUP_MS` 內）：這時結束 CLI 不會打斷
    /// 一則訊息（見 reconnect.rs）。送出的那一則離開佇列後，佇列空了就不再看 `sent`，它可能一直留著，
    /// 所以照送出的時間算。
    pub fn at_rest(&self, at: u64) -> bool {
        self.sent
            .as_ref()
            .is_none_or(|(_, sent)| at.saturating_sub(*sent) >= PICKUP_MS)
            && !self
                .items
                .iter()
                .any(|item| item.state == Delivery::Sending)
    }

    /// 重新連接帶過來的放回最前面（照原本的順序與狀態），這段時間才加進來的接在後面。
    pub fn restore(&mut self, mut items: Vec<Queued>) -> Result<()> {
        if !items.is_empty() {
            items.extend_from_slice(&self.items);
            self.replace(items)?;
        }
        Ok(())
    }

    /// 恢復對話時帶過去的：上次沒送出的那幾則（都標成失敗，你決定要不要重送）。
    pub fn carried(items: Vec<Queued>) -> Self {
        Self {
            items,
            ..Self::default()
        }
    }

    /// 接替期間先帶走記憶體中的訊息。舊 CLI 尚未結束時保留磁碟副本，以便後端重啟接回。
    pub fn take_unsent(&mut self) -> Vec<Queued> {
        std::mem::take(&mut self.items)
    }

    pub fn push(&mut self, text: &str, at: u64) -> Result<Queued> {
        let text = clean(text)?;
        if self.items.len() >= LIMIT {
            bail!("最多排队 {LIMIT} 条消息");
        }
        let item = Queued {
            id: Uuid::new_v4().to_string(),
            text,
            at,
            state: Delivery::Pending,
            origin: Some(QueueOrigin::User),
            group: None,
            group_started: false,
            error: None,
            partial: false,
            team_notice: None,
            leader_route: None,
            delivery_origin: Some(crate::message_origin::QueuedOrigin::user()),
            progress_reminder: None,
        };
        let mut items = self.items.clone();
        items.push(item.clone());
        self.replace(items)?;
        self.wake.notify_one();
        Ok(item)
    }

    /// 說明與本次訊息必須一起排入，容量不足或任何一段無效時都不留下半組訊息。
    #[cfg(test)]
    pub(crate) fn push_many(
        &mut self,
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
    ) -> Result<()> {
        self.push_many_with_origins(texts, at, origin, notice, None)
    }

    pub(crate) fn push_many_with_origins(
        &mut self,
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
    ) -> Result<()> {
        let items = self.with_appended(texts, at, origin, notice, origins)?;
        // 與單則排隊共用持久化入口；整組只存一次，寫入失敗時記憶體與磁碟都保留原狀。
        self.replace(items)?;
        self.wake.notify_one();
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn push_to_leader(
        &mut self,
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
        route: &crate::teams::leadership::Route,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<()> {
        self.push_to_leader_with_origins(texts, at, origin, notice, None, route, write)
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn push_to_leader_with_origins(
        &mut self,
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        route: &crate::teams::leadership::Route,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<()> {
        let mut items = self.with_appended(texts, at, origin, notice, origins)?;
        let added = &mut items[self.items.len()..];
        let group =
            (added.len() > 1 && added[0].group.is_none()).then(|| Uuid::new_v4().to_string());
        for item in added.iter_mut() {
            item.leader_route = Some(route.clone());
            if group.is_some() {
                item.group = group.clone();
            }
        }
        let (store, id) = self.storage.as_ref().context("会话队列无法保存")?;
        if self.archive_before_write {
            store.archive_queue(id)?;
            self.archive_before_write = false;
        }
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        route.require_target(&tx, id)?;
        write(&tx, &items[self.items.len()..])?;
        Store::write_queue(&tx, id, &items)?;
        tx.commit()?;
        self.items = items;
        self.wake.notify_one();
        Ok(())
    }

    /// 登記團隊資料與新訊息。轉向時先在佇列前方保留傳送中的項目，不讓自動派送搶走。
    #[cfg(test)]
    pub(crate) fn push_group_with(
        &mut self,
        texts: &[String],
        at: u64,
        kind: TeamKind,
        notice: Option<(usize, TeamNoticeDelivery)>,
        immediate: bool,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<Vec<Queued>> {
        self.push_group_with_origins(texts, at, kind, notice, None, immediate, write)
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn push_group_with_origins(
        &mut self,
        texts: &[String],
        at: u64,
        kind: TeamKind,
        notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        immediate: bool,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<Vec<Queued>> {
        self.push_marked_group(
            texts,
            at,
            kind,
            notice,
            origins,
            immediate,
            |_, _| {},
            write,
        )
    }

    pub(crate) fn push_progress_reminder(
        &mut self,
        text: String,
        at: u64,
        reminder: ProgressReminderRef,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<Vec<Queued>> {
        let origin = crate::message_origin::QueuedOrigin::tapcode(
            crate::message_origin::TapCodeKind::Watchdog,
        );
        self.push_marked_group(
            &[text],
            at,
            TeamKind::Notice,
            None,
            Some(&[origin]),
            false,
            |_, item| item.progress_reminder = Some(reminder.clone()),
            write,
        )
    }

    pub(crate) fn push_handoff_group(
        &mut self,
        texts: &[String],
        at: u64,
        marker: impl Fn(usize) -> TeamNoticeDelivery,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<Vec<Queued>> {
        let origins: Vec<_> = texts
            .iter()
            .map(|_| {
                crate::message_origin::QueuedOrigin::tapcode(
                    crate::message_origin::TapCodeKind::Handoff,
                )
            })
            .collect();
        self.push_marked_group(
            texts,
            at,
            TeamKind::Notice,
            None,
            Some(&origins),
            false,
            |index, item| item.team_notice = Some(marker(index)),
            write,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn push_marked_group(
        &mut self,
        texts: &[String],
        at: u64,
        kind: TeamKind,
        notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        immediate: bool,
        mark: impl Fn(usize, &mut Queued),
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<()>,
    ) -> Result<Vec<Queued>> {
        if immediate {
            self.require_input(self.input_ticket())?;
        }
        let mut items =
            self.with_appended(texts, at, QueueOrigin::Team { kind }, notice, origins)?;
        let mut added = items.split_off(self.items.len());
        for (index, item) in added.iter_mut().enumerate() {
            mark(index, item);
        }
        if immediate {
            for item in &mut added {
                item.state = Delivery::Sending;
            }
            items.splice(..0, added.iter().cloned());
        } else {
            items.extend(added.iter().cloned());
        }
        let (store, id) = self.storage.as_ref().context("会话队列无法保存")?;
        if self.archive_before_write {
            store.archive_queue(id)?;
            self.archive_before_write = false;
        }
        let mut conn = store.0.lock().unwrap();
        let tx = conn.transaction()?;
        Store::write_queue(&tx, id, &items)?;
        write(&tx, &added)?;
        tx.commit()?;
        self.items = items;
        if !immediate {
            self.wake.notify_one();
        } else {
            self.fresh = false;
        }
        Ok(added)
    }

    /// 人工重送／轉派把撤回的舊項、新正文及動作收據寫在同一筆交易。
    /// 呼叫端固定依會話 ID 排序取兩個佇列鎖。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn replace_dispatch_with_origins<T>(
        &mut self,
        texts: &[String],
        at: u64,
        kind: TeamKind,
        old_id: Option<&str>,
        other: Option<&mut Queue>,
        leader_route: Option<&crate::teams::leadership::Route>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<T>,
    ) -> Result<T> {
        self.replace_dispatch_mode_with_origins(
            texts,
            at,
            kind,
            old_id,
            other,
            leader_route,
            origins,
            false,
            write,
        )
    }

    /// 續派時，新指示的立即送達預留與撤回舊項必須同時提交。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn replace_dispatch_mode_with_origins<T>(
        &mut self,
        texts: &[String],
        at: u64,
        kind: TeamKind,
        old_id: Option<&str>,
        other: Option<&mut Queue>,
        leader_route: Option<&crate::teams::leadership::Route>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        immediate: bool,
        write: impl FnOnce(&rusqlite::Connection, &[Queued]) -> Result<T>,
    ) -> Result<T> {
        if immediate {
            self.require_input(self.input_ticket())?;
        }
        fn without(items: &[Queued], old: Option<&str>) -> Result<Vec<Queued>> {
            let group = items
                .iter()
                .find(|i| Some(i.id.as_str()) == old)
                .and_then(|i| i.group.as_ref());
            let obsolete = |i: &Queued| {
                Some(i.id.as_str()) == old || (group.is_some() && i.group.as_ref() == group)
            };
            anyhow::ensure!(
                !items
                    .iter()
                    .any(|i| obsolete(i) && i.state == Delivery::Sending),
                "原消息正在发送，请稍后处理"
            );
            Ok(items.iter().filter(|i| !obsolete(i)).cloned().collect())
        }
        let mut items = without(&self.items, if other.is_none() { old_id } else { None })?;
        let former = other
            .as_ref()
            .map(|q| without(&q.items, old_id))
            .transpose()?;
        let draft = Self {
            items: std::mem::take(&mut items),
            ..Default::default()
        };
        items = draft.with_appended(texts, at, QueueOrigin::Team { kind }, None, origins)?;
        let start = draft.items.len();
        for item in &mut items[start..] {
            item.leader_route = leader_route.cloned().map(|mut route| {
                if kind == TeamKind::Task {
                    route.personal = true;
                }
                route
            });
        }
        let mut added = items.split_off(start);
        if immediate {
            for item in &mut added {
                item.state = Delivery::Sending;
            }
            items.splice(..0, added.iter().cloned());
        } else {
            items.extend_from_slice(&added);
        }
        let (store, id) = self.storage.as_ref().context("会话队列无法保存")?;
        if self.archive_before_write {
            store.archive_queue(id)?;
            self.archive_before_write = false;
        }
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        if let Some((other, former)) = other.as_ref().zip(former.as_ref()) {
            if let Some((_, sid)) = &other.storage {
                Store::write_queue(&tx, sid, former)?;
            }
        }
        Store::write_queue(&tx, id, &items)?;
        let value = write(&tx, &added)?;
        tx.commit()?;
        self.items = items;
        if let Some((other, former)) = other.zip(former) {
            other.items = former;
        }
        Ok(value)
    }

    fn with_appended(
        &self,
        texts: &[String],
        at: u64,
        origin: QueueOrigin,
        mut notice: Option<(usize, TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
    ) -> Result<Vec<Queued>> {
        let texts = texts
            .iter()
            .map(|text| clean(text))
            .collect::<Result<Vec<_>>>()?;
        if self.items.len() + texts.len() > LIMIT {
            bail!("最多排队 {LIMIT} 条消息");
        }
        let group = (texts.len() > 1 && matches!(origin, QueueOrigin::Team { .. }))
            .then(|| Uuid::new_v4().to_string());
        let mut items = self.items.clone();
        items.extend(texts.into_iter().enumerate().map(|(index, text)| Queued {
            id: Uuid::new_v4().to_string(),
            text,
            at,
            state: Delivery::Pending,
            origin: Some(origin),
            group: group.clone(),
            group_started: false,
            error: None,
            partial: false,
            leader_route: None,
            delivery_origin: origins.and_then(|list| list.get(index).cloned()),
            progress_reminder: None,
            team_notice: if notice.as_ref().is_some_and(|(part, _)| *part == index) {
                notice.take().map(|(_, notice)| notice)
            } else {
                None
            },
        }));
        Ok(items)
    }

    /// 改寫一則（失敗的改了就重新排隊）；已經送出（不在佇列裡）時傳回 `false`，正在送的不能改。
    pub fn edit(&mut self, id: &str, text: &str) -> Result<bool> {
        if self
            .items
            .iter()
            .find(|i| i.id == id)
            .is_some_and(Queued::is_team)
        {
            return Err(EditTeamMessage.into());
        }
        let text = clean(text)?;
        let mut items = self.items.clone();
        let Some(item) = items.iter_mut().find(|item| item.id == id) else {
            return Ok(false);
        };
        if item.state == Delivery::Sending {
            bail!("这条消息正在发送，不能修改");
        }
        item.text = text;
        item.state = Delivery::Pending;
        item.error = None;
        item.partial = false;
        // 原本附帶前言（例如送給統籌的首則團隊說明）且修改後仍保留原前言開頭時，保留前言與分段標記並更新正文。
        item.delivery_origin = match item
            .delivery_origin
            .as_ref()
            .and_then(|origin| origin.preface.as_ref().map(|preface| (origin, preface)))
        {
            Some((origin, preface)) if !preface.preface.is_empty() => {
                if let Some(rest) = item.text.strip_prefix(&preface.preface) {
                    if rest.is_empty() || rest.starts_with(char::is_whitespace) {
                        let new_body = rest
                            .strip_prefix("\r\n")
                            .or_else(|| rest.strip_prefix('\n'))
                            .unwrap_or_else(|| rest.trim_start())
                            .to_string();
                        let mut updated = crate::message_origin::QueuedOrigin::user_with_preface(
                            preface.kinds.clone(),
                            preface.preface.clone(),
                            new_body,
                        );
                        if let Some(crate::message_origin::StoredSections::Parts(parts)) =
                            &origin.sections
                        {
                            let keep = preface.kinds.len().min(parts.len());
                            if keep > 0 {
                                updated = updated.with_sections(
                                    crate::message_origin::StoredSections::Parts(
                                        parts[..keep].to_vec(),
                                    ),
                                );
                            }
                        }
                        Some(updated)
                    } else {
                        Some(crate::message_origin::QueuedOrigin::user())
                    }
                } else {
                    Some(crate::message_origin::QueuedOrigin::user())
                }
            }
            _ => Some(crate::message_origin::QueuedOrigin::user()),
        };
        let item = item.clone();
        self.replace_task_retry(items, &item)?;
        self.wake.notify_one();
        Ok(true)
    }

    /// 刪掉一則；正在送的不能刪（已經在寫進 CLI 了）。
    pub fn remove(&mut self, id: &str) -> Result<Option<Queued>> {
        let Some(index) = self.items.iter().position(|item| item.id == id) else {
            return Ok(None);
        };
        if self.items[index].state == Delivery::Sending {
            bail!("这条消息正在发送，不能删除");
        }
        let mut items = self.items.clone();
        let removed = items.remove(index);
        if let Some((store, session)) = self
            .storage
            .as_ref()
            .filter(|_| crate::teams::outbox::is_item(&removed))
        {
            let mut db = store.0.lock().unwrap();
            let tx = db.transaction()?;
            crate::teams::outbox::dismiss(&tx, id)?;
            Store::write_queue(&tx, session, &items)?;
            tx.commit()?;
            self.items = items;
            crate::teams::bump_revision();
        } else {
            self.replace(items)?;
        }
        Ok(Some(removed))
    }

    /// 交接已撤回，不讓失敗的分段阻擋其他輸入。進行中的寫入仍由其持有者結案。
    pub(crate) fn withdraw_handoff(&mut self, matches: impl Fn(&Queued) -> bool) -> Result<bool> {
        if self
            .items
            .iter()
            .any(|item| matches(item) && item.state == Delivery::Sending)
        {
            return Ok(false);
        }
        let items = self
            .items
            .iter()
            .filter(|item| !matches(item))
            .cloned()
            .collect::<Vec<_>>();
        if items.len() != self.items.len() {
            self.replace(items)?;
        }
        Ok(true)
    }

    /// 看守撤回確定未寫入的批次。保存時重查事故，不能撤一個已開始寫入的項目。
    pub(crate) fn withdraw_watchdog(
        &mut self,
        id: &str,
        should_remove: impl FnOnce(&rusqlite::Connection) -> Result<bool>,
    ) -> Result<bool> {
        let Some(index) = self.items.iter().position(|item| {
            item.id == id && item.state == Delivery::Pending && crate::teams::outbox::is_item(item)
        }) else {
            return Ok(false);
        };
        let Some((store, session)) = &self.storage else {
            return Ok(false);
        };
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        if !should_remove(&tx)? {
            return Ok(false);
        }
        let mut items = self.items.clone();
        items.remove(index);
        Store::write_queue(&tx, session, &items)?;
        tx.commit()?;
        self.items = items;
        Ok(true)
    }

    /// 撤回符合條件且確定尚未寫入（待送或無部分寫入的失敗項）的進度提醒；
    /// 在同一個資料庫交易裡核對並記錄撤回事件與更新後的佇列。正在寫入（`Sending`）的項目留給送出前防線處理。
    pub(crate) fn withdraw_progress_reminders(
        &mut self,
        matches: impl Fn(&ProgressReminderRef) -> bool,
        mut on_withdraw: impl FnMut(
            &rusqlite::Connection,
            &Queued,
            &ProgressReminderRef,
        ) -> Result<bool>,
    ) -> Result<Vec<Queued>> {
        let candidate_indices: Vec<usize> = self
            .items
            .iter()
            .enumerate()
            .filter(|(_, item)| {
                (item.state == Delivery::Pending
                    || (item.state == Delivery::Failed && !item.partial))
                    && item.progress_reminder.as_ref().is_some_and(&matches)
            })
            .map(|(index, _)| index)
            .collect();
        if candidate_indices.is_empty() {
            return Ok(Vec::new());
        }
        let Some((store, session)) = &self.storage else {
            let mut removed = Vec::with_capacity(candidate_indices.len());
            let mut items = Vec::with_capacity(self.items.len());
            for (index, item) in self.items.iter().enumerate() {
                if candidate_indices.contains(&index) {
                    removed.push(item.clone());
                } else {
                    items.push(item.clone());
                }
            }
            self.items = items;
            return Ok(removed);
        };
        if self.archive_before_write {
            store.archive_queue(session)?;
            self.archive_before_write = false;
        }
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        let mut remove_ids = std::collections::HashSet::new();
        let mut removed = Vec::new();
        for index in candidate_indices {
            let item = &self.items[index];
            let Some(reminder) = item.progress_reminder.as_ref() else {
                continue;
            };
            if on_withdraw(&tx, item, reminder)? {
                remove_ids.insert(item.id.clone());
                removed.push(item.clone());
            }
        }
        if remove_ids.is_empty() {
            return Ok(Vec::new());
        }
        let items: Vec<Queued> = self
            .items
            .iter()
            .filter(|item| !remove_ids.contains(&item.id))
            .cloned()
            .collect();
        Store::write_queue(&tx, session, &items)?;
        tx.commit()?;
        self.items = items;
        Ok(removed)
    }

    /// 訊息在寫入終端前即被撤回：從佇列移除並清掉 `sent` 占位，避免緊跟在後的下一則訊息白等 `PICKUP_MS`。
    pub(crate) fn discard_withdrawn(&mut self, id: &str) -> Result<()> {
        self.finish(id, None)?;
        if self.sent.as_ref().is_some_and(|(sent, _)| sent == id) {
            self.sent = None;
            self.picked = false;
        }
        Ok(())
    }

    /// 現在就送這一則（插入當前回合，失敗的也可以）：標成傳送中，傳回要送的內容。
    pub fn start(&mut self, id: &str) -> Result<Option<Queued>> {
        let Some(index) = self.items.iter().position(|item| item.id == id) else {
            return Ok(None);
        };
        self.reserve(index, false).map(Some)
    }

    fn reserve(&mut self, index: usize, promote: bool) -> Result<Queued> {
        self.require_input(self.input_ticket())?;
        let mut items = self.items.clone();
        let item = &mut items[index];
        if item.state == Delivery::Sending {
            bail!("这条消息正在发送");
        }
        item.state = Delivery::Sending;
        item.error = None;
        item.partial = false;
        let started = item.clone();
        if promote && index != 0 {
            // 自動選出的項目保留在隊首；若寫入失敗，重啟後仍能依相同順序判斷阻擋。
            items[..=index].rotate_right(1);
        }
        self.replace(items)?;
        Ok(started)
    }

    pub(crate) fn restore_started(&mut self, original: Queued) -> Result<()> {
        let mut items = self.items.clone();
        if let Some(item) = items
            .iter_mut()
            .find(|item| item.id == original.id && item.state == Delivery::Sending)
        {
            *item = original;
            self.replace(items)?;
        }
        Ok(())
    }

    /// 插入前發現需要使用者回應，或前一段發送失敗：釋出尚未送的項目，讓一般佇列接手。
    pub(crate) fn defer(&mut self, reserved: &[Queued], append: bool) -> Result<()> {
        let mut items = self.items.clone();
        let mut deferred = Vec::new();
        items.retain_mut(|item| {
            if item.state == Delivery::Sending && reserved.iter().any(|entry| entry.id == item.id) {
                item.state = Delivery::Pending;
                if append && !item.group_started {
                    deferred.push(item.clone());
                    return false;
                }
            }
            true
        });
        items.extend(deferred);
        self.replace(items)
    }

    /// 失敗的重新排隊：照順序等 CLI 空下來再送。不是失敗的傳回錯誤。
    pub fn retry(&mut self, id: &str) -> Result<bool> {
        let mut items = self.items.clone();
        let Some(item) = items.iter_mut().find(|item| item.id == id) else {
            return Ok(false);
        };
        if crate::teams::outbox::is_item(item) {
            bail!("请检查终端并处理原任务，团队看守通知不会重发");
        }
        if item.state != Delivery::Failed {
            bail!("这条消息没有发送失败");
        }
        item.state = Delivery::Pending;
        item.error = None;
        item.partial = false;
        let item = item.clone();
        self.replace_task_retry(items, &item)?;
        self.wake.notify_one();
        Ok(true)
    }

    fn replace_task_retry(&mut self, items: Vec<Queued>, item: &Queued) -> Result<()> {
        let Some((store, session)) = &self.storage else {
            return self.replace(items);
        };
        if self.archive_before_write {
            store.archive_queue(session)?;
            self.archive_before_write = false;
        }
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        Store::write_queue(&tx, session, &items)?;
        crate::teams::attempts::retry_queue(&tx, session, item, now())?;
        tx.commit()?;
        self.items = items;
        self.wake.notify_one();
        Ok(())
    }

    /// 送完了：寫進 CLI 的離開佇列；失敗的留著、寫明原因，等你重送或刪掉（不自動重送）。
    pub fn finish(&mut self, id: &str, failure: Option<&SendFailure>) -> Result<()> {
        let mut items = self.items.clone();
        if let Some(failure) = failure {
            let Some(item) = items.iter_mut().find(|item| item.id == id) else {
                return Ok(());
            };
            item.state = Delivery::Failed;
            item.error = Some(failure.reason.clone());
            item.partial = failure.partial;
            if self.sent.as_ref().is_some_and(|(sent, _)| sent == id) {
                self.sent = None;
                self.picked = false;
            }
        } else if let Some(index) = items.iter().position(|item| item.id == id) {
            let delivered = items.remove(index);
            if let Some(group) = delivered.group {
                // 移除已送的段落與保存後續優先權是同一次寫入。
                for next in items
                    .iter_mut()
                    .filter(|item| item.group.as_ref() == Some(&group))
                {
                    next.group_started = true;
                }
            }
        }
        if let Err(error) = self.replace(items) {
            if let Some(item) = self.items.iter_mut().find(|item| item.id == id) {
                item.state = Delivery::Failed;
                item.partial = true;
                item.error = Some("发送结果保存失败，请检查终端后再重试".into());
            }
            return Err(error);
        }
        Ok(())
    }

    /// 進程結束了：還沒送出的都標成失敗（不再悄悄丟掉），恢復對話時帶過去；正在送的那一則
    /// 可能寫進了一部分。
    pub fn exited(&mut self) {
        self.storage = None;
        for item in &mut self.items {
            if item.state == Delivery::Failed {
                continue;
            }
            item.partial |= item.state == Delivery::Sending;
            item.state = Delivery::Failed;
            item.error = Some("会话结束时还没有发出".into());
        }
        self.sent = None;
        self.picked = false;
        self.idle = 0;
    }

    /// 看守只在自動派送被失敗項目擋住時回報 queueFailed，即使手動輸入仍可通過。
    pub(crate) fn automatic_blocked_by_failure(&self) -> bool {
        self.items.iter().any(Queued::hard_failure)
            || self
                .items
                .first()
                .is_some_and(|item| item.state == Delivery::Failed)
    }

    fn next_index(&self) -> Option<usize> {
        if self
            .items
            .iter()
            .any(|item| item.state == Delivery::Sending || item.hard_failure())
        {
            return None;
        }
        // 已開始的組別先送完。未寫入的失敗項目擋住後續自動訊息，但使用者仍可通過。
        if let Some(index) = self
            .items
            .iter()
            .take_while(|item| item.state == Delivery::Pending)
            .position(|item| item.group_started)
        {
            return Some(index);
        }
        // 交割內的使用者項不能越過同一操作中更早的待送項；外部輸入仍維持優先。
        fn transfer(item: &Queued) -> Option<&str> {
            item.leader_route
                .as_ref()
                .and_then(|r| r.handover_id.as_deref())
        }
        self.items
            .iter()
            .enumerate()
            .position(|(index, item)| {
                if item.state != Delivery::Pending || item.is_team() {
                    return false;
                }
                transfer(item).is_none_or(|id| {
                    !self.items[..index].iter().any(|prior| {
                        prior.state == Delivery::Pending
                            && prior
                                .leader_route
                                .as_ref()
                                .and_then(|r| r.handover_id.as_deref())
                                == Some(id)
                            && (!prior.is_team()
                                || !self.items[..index]
                                    .iter()
                                    .any(|entry| entry.state == Delivery::Failed))
                    })
                })
            })
            .or_else(|| {
                self.items
                    .first()
                    .filter(|item| item.state == Delivery::Pending)
                    .map(|_| 0)
            })
    }

    #[cfg(test)]
    pub fn next(&mut self, state: CliState, at: u64) -> Option<Queued> {
        self.next_when(state, at, |_| true)
    }

    /// 每次只保留一則待寫入訊息，CLI 接手並重新空閒後才選下一則。
    fn next_when(
        &mut self,
        state: CliState,
        at: u64,
        can_send: impl FnOnce(&Queued) -> bool,
    ) -> Option<Queued> {
        if self.input_frozen() {
            return None;
        }
        if matches!(
            state,
            CliState::Busy | CliState::Background | CliState::Waiting
        ) {
            self.fresh = false;
        }
        if let Some((_, sent)) = self.sent {
            if matches!(state, CliState::Busy | CliState::Waiting) {
                self.picked = true;
            }
            let unpicked = !self.picked && at.saturating_sub(sent) < PICKUP_MS;
            if unpicked || !state.takes_input() {
                self.idle = 0;
                return None;
            }
            self.sent = None;
            self.picked = false;
        }
        // 檢查和保留的是同一個項目，放在同一把佇列鎖內。
        let Some(index) = self
            .next_index()
            .filter(|&index| state.takes_input() && can_send(&self.items[index]))
        else {
            self.idle = 0;
            return None;
        };
        self.idle += 1;
        if self.idle < SETTLE {
            return None;
        }
        self.idle = 0;
        let item = match self.reserve(index, true) {
            Ok(item) => item,
            Err(error) => {
                crate::log_error!("排队消息发送状态保存失败：{error:#}");
                return None;
            }
        };
        self.fresh = false;
        self.sent = Some((item.id.clone(), at));
        Some(item)
    }
}

pub(crate) fn validate_text(text: &str) -> Result<()> {
    clean(text).map(|_| ())
}

/// 去掉控制字元（保留換行與 Tab）與粘貼標記，空白訊息不收。
fn clean(text: &str) -> Result<String> {
    let text = text
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace("\r\n", "\n")
        .chars()
        .filter(|character| !character.is_control() || matches!(character, '\n' | '\t'))
        .collect::<String>();
    if text.trim().is_empty() {
        bail!("消息不能为空");
    }
    if text.chars().count() > TEXT_LIMIT {
        bail!("排队的消息最多 {TEXT_LIMIT} 个字");
    }
    Ok(text)
}

/// 送進終端的粘貼內容：CLI 開了括號粘貼就照粘貼送（多行不會提前送出），否則換行改成空格。
/// Windows 剪貼簿的 `\r\n` 與單獨的 `\r` 先統一為 `\n`，避免括號粘貼內的 `\r` 被 CLI 當成回車覆寫或吃掉前段文字；
/// 從別的 App 複製帶連結的文字時夾帶的物件替代字元（U+FFFC）在純文字裡沒有意義，拿掉。
pub fn paste(text: &str, bracketed: bool) -> String {
    let text = text
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace('\u{FFFC}', "")
        .replace("\r\n", "\n")
        .replace('\r', "\n");
    if bracketed {
        format!("\x1b[200~{text}\x1b[201~")
    } else {
        text.replace('\n', " ")
    }
}

pub fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut shutdown = state.shutdown.subscribe();
        let wake = Arc::clone(&state.sessions.queue_wake);
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        loop {
            let fast_wake = tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => false,
                _ = wake.notified() => {
                    tokio::select! {
                        _ = shutdown.changed() => break,
                        _ = tokio::time::sleep(Duration::from_millis(50)) => true,
                    }
                }
            };
            let needs_fast_settle = tokio::task::spawn_blocking({
                let state = Arc::clone(&state);
                move || flush(&state, fast_wake)
            })
            .await
            .unwrap_or(false);
            if needs_fast_settle {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = tokio::time::sleep(Duration::from_millis(80)) => {}
                }
                let state = Arc::clone(&state);
                let _ = tokio::task::spawn_blocking(move || flush(&state, false)).await;
            }
        }
    });
}

fn flush(state: &Arc<AppState>, fast_wake: bool) -> bool {
    let mut needs_fast_settle = false;
    let runtimes = state.sessions.live_runtimes();
    for runtime in &runtimes {
        // 附屬終端（「终端」分頁開的 shell）不推送：它們不在任何清單裡，也沒有佇列。
        if runtime.info.lock().unwrap().parent.is_some() {
            continue;
        }
        let tracked = {
            let info = runtime.info.lock().unwrap();
            info.status == "running"
                && state
                    .sessions
                    .native
                    .harness(&info.agent)
                    .is_some_and(|harness| harness.tracks_state())
        };
        let uses_screen = {
            let info = runtime.info.lock().unwrap();
            info.status == "running"
                && crate::agents::defs::Kind::of(&info.agent)
                    .cli()
                    .is_some_and(|cli| cli.uses_screen_approvals())
        };
        // 先同步終端畫面審批再計算 CLI 狀態，確保會話快照同時帶出 waiting 與 approval，避免閃爍。
        let screen_changed = if uses_screen {
            let prompt = runtime.screen_prompt();
            crate::approvals::sync_screen_approval(&state.store, runtime, prompt, now())
        } else {
            false
        };
        let (cli, detail) = if tracked {
            state.sessions.cli_view(runtime)
        } else {
            (CliState::Unknown, Default::default())
        };
        let cli_changed = tracked && runtime.observe_cli(cli, detail, now());
        if screen_changed || cli_changed {
            state.sessions.changed.notify_waiters();
        }
        // 會話欄寫「正在做什麼」：對話紀錄變了才讀檔尾。
        if tracked && state.sessions.observe_step(runtime) {
            state.sessions.changed.notify_waiters();
        }
        // 有待配對的訊息來源記錄時，背景確認其原生事件鍵（無待配對時僅 O(1) 記憶體檢查）。
        if tracked {
            crate::message_origin::observe_runtime(&state.sessions, &state.store, runtime, now());
        }
        // 系統推送（終端會話也看提醒）。要在送出下一則之前判斷：這一輪結束時還有排隊的訊息就不推「完成了」。
        crate::push::observe(state, runtime, cli, now());
        // 排定的重新連接（Agent 設定改了）：這一輪做完就在背景做，排隊的訊息等它做完送給新的 CLI。
        if tracked {
            match reconnect::tick(runtime, cli, detail, now()) {
                reconnect::Tick::Idle => {}
                reconnect::Tick::Hold => continue,
                reconnect::Tick::Start => {
                    let (state, runtime) = (Arc::clone(state), Arc::clone(runtime));
                    std::thread::spawn(move || state.sessions.run_reconnect(&runtime));
                    continue;
                }
            }
        }
        // 有一則還在送（排隊的、插入當前回合的、頁面送出的）的會話這一輪先不動。
        if !tracked
            || runtime.sending.load(Ordering::Relaxed) > 0
            || !runtime.queue.lock().unwrap().waiting()
        {
            continue;
        }
        let next = {
            let mut queue = runtime.queue.lock().unwrap();
            if fast_wake && queue.has_worked() && queue.idle > 0 {
                None
            } else {
                let item = queue.next_when(cli, now(), |item| {
                    !crate::teams::outbox::is_item(item)
                        || crate::teams::outbox::input_block(runtime).is_none()
                });
                if item.is_none() && !queue.has_worked() && queue.idle > 0 {
                    needs_fast_settle = true;
                }
                item
            }
        };
        if let Some(item) = next {
            // 每個會話各自在背景送：一個 CLI 等回顯等到上限，不會擋住其他會話、也不拖慢下一輪。
            // 失敗的記在那一則上（頁面顯示原因），不在這裡重送。
            let (state, runtime) = (Arc::clone(state), Arc::clone(runtime));
            std::thread::spawn(move || {
                let _ = deliver(&state, &runtime, &item);
            });
        }
    }
    release_briefs(&state.sessions, &runtimes);
    state.push.forget(&runtimes);
    needs_fast_settle
}

/// 一個方案做完了沒有：結束了的算做完；還在跑的要第一句話送出去了（佇列裡沒有等著送的）、CLI 這次
/// 執行裡忙過、現在空著。第一句話沒送成（失敗）的不算做完：統筹會一直等，你可以按「现在开始统筹」。
fn plan_done(runtime: &Runtime) -> bool {
    if runtime.info.lock().unwrap().status != "running" {
        return true;
    }
    if runtime.queue.lock().unwrap().waiting() {
        return false;
    }
    runtime.worked.load(Ordering::Relaxed)
        && matches!(*runtime.cli.lock().unwrap(), Some((CliState::Idle, _)))
}

/// 統籌各方案的會話：同一組的方案都做完第一輪，就把它等著的那段話排進佇列（之後照一般排隊的
/// 送出）。方案都不在了（後端重新啟動過）就不送，等你按「现在开始统筹」。
pub(crate) fn release_briefs(sessions: &Manager, runtimes: &[Arc<Runtime>]) {
    for lead in runtimes {
        let group = {
            let info = lead.info.lock().unwrap();
            match &info.compare {
                Some(compare)
                    if compare.lead && compare.brief.is_some() && info.status == "running" =>
                {
                    compare.id.clone()
                }
                _ => continue,
            }
        };
        let plans: Vec<&Arc<Runtime>> = runtimes
            .iter()
            .filter(|runtime| {
                runtime
                    .info
                    .lock()
                    .unwrap()
                    .compare
                    .as_ref()
                    .is_some_and(|compare| compare.id == group && !compare.lead)
            })
            .collect();
        if !plans.is_empty() && plans.iter().all(|plan| plan_done(plan)) {
            let _ = sessions.release_brief(lead);
        }
    }
}

/// 同時看原生 CLI 與後端待處理的審批／提問，兩個入口都不能在等待回應時插入。
pub(crate) fn input_state(sessions: &Manager, runtime: &Runtime) -> CliState {
    let pending = runtime
        .approvals
        .lock()
        .unwrap()
        .iter()
        .any(|approval| approval.open());
    if pending {
        CliState::Waiting
    } else {
        sessions.cli_state(runtime)
    }
}

pub(crate) fn steer(
    state: &AppState,
    runtime: &Runtime,
    item: &Queued,
) -> Result<bool, SendFailure> {
    deliver_item(state, runtime, item, || {
        input_state(&state.sessions, runtime) != CliState::Waiting
    })
}

/// 把一則（已標成傳送中的）訊息送進 CLI：寫進去了就離開佇列，失敗的留著、寫明原因與是不是
/// 可能寫進了一部分。前後都通知各頁面佇列變了。
pub fn deliver(state: &AppState, runtime: &Runtime, item: &Queued) -> Result<(), SendFailure> {
    deliver_item(state, runtime, item, || true).map(|_| ())
}

/// 按目标成员 CLI 的语言转换设置（`lang-convert`）对即将写入 PTY 的队列消息做投递期转换：
/// - 未启用插件或该 CLI 未开启「发送前自动转换」时原样返回，不做任何处理。
/// - Tap-Code 自动生成的团队系统消息（规则、团队说明、角色说明、通知、看守、验证结果、资源提醒、交接包、私人评价）：
///   使用 `convert_team_text` 转换（遮罩结构标头、成员名、验证名称、`team …` 命令行、路径、网址与 JSON），
///   保留原有分隔符并同步更新 `delivery_origin.preface`，确保来源摘要与 `bodyStart` 精确一致。
/// - 任务派发（`TapCodeKind::Dispatch`）：仅转换 Tap-Code 拼接的前言，不转换 `[团队任务 Txx]` 标题与任务正文。
/// - 带团队前言的用户消息（`OriginSource::User` 且含 `preface`）：仅转换 Tap-Code 拼接的前言，用户正文保留原样。
/// - 不含前言的纯用户消息：原样返回，避免重复转换或覆盖单会话开关与预览点选写法。
#[cfg(test)]
pub(crate) fn prepare_for_delivery<'a>(
    plugins: &crate::plugins::Plugins,
    agent: &str,
    item: &'a Queued,
) -> std::borrow::Cow<'a, Queued> {
    prepare_for_delivery_with(
        plugins,
        agent,
        item,
        crate::lang_convert::TeamMaskContext::default,
    )
}

pub(crate) fn prepare_for_delivery_with<'a>(
    plugins: &crate::plugins::Plugins,
    agent: &str,
    item: &'a Queued,
    load_ctx: impl FnOnce() -> crate::lang_convert::TeamMaskContext,
) -> std::borrow::Cow<'a, Queued> {
    let Some(cfg) = plugins.lang_convert_for(agent) else {
        return std::borrow::Cow::Borrowed(item);
    };
    let ctx = load_ctx();
    convert_queued_item(item, &cfg, &ctx)
        .map(std::borrow::Cow::Owned)
        .unwrap_or(std::borrow::Cow::Borrowed(item))
}

/// 逐段繁简转换并按原切片回填至 `source_text`，保证转换后的 `StoredSection.text` 与最终写入
/// PTY 的文本完全一致（同时避免某段内未闭合的代码围栏影响后续段落或分隔行）。
fn convert_sections_in_text(
    source_text: &str,
    sections: &mut [crate::message_origin::StoredSection],
    cfg: &crate::lang_convert::LangConvertConfig,
    ctx: &crate::lang_convert::TeamMaskContext,
) -> Option<String> {
    use crate::lang_convert::convert_team_text;
    let mut out = String::with_capacity(source_text.len());
    let mut cursor = 0usize;
    for sec in sections.iter_mut() {
        let rel = source_text[cursor..].find(&sec.text)?;
        let start = cursor + rel;
        let end = start + sec.text.len();
        let gap = &source_text[cursor..start];
        out.push_str(&convert_team_text(gap, cfg, ctx));
        let conv_sec = convert_team_text(&sec.text, cfg, ctx);
        sec.text = conv_sec;
        out.push_str(&sec.text);
        cursor = end;
    }
    out.push_str(&convert_team_text(&source_text[cursor..], cfg, ctx));
    Some(out)
}

fn convert_queued_item(
    item: &Queued,
    cfg: &crate::lang_convert::LangConvertConfig,
    ctx: &crate::lang_convert::TeamMaskContext,
) -> Option<Queued> {
    use crate::lang_convert::convert_team_text;
    use crate::message_origin::{OriginSource, StoredSections, TapCodeKind};

    let mut next = item.clone();
    match next.delivery_origin.as_mut() {
        Some(origin) => match origin.source {
            OriginSource::User => {
                let preface = origin.preface.as_mut()?;
                let conv_preface = match origin.sections.as_mut() {
                    Some(StoredSections::Parts(parts)) => {
                        match convert_sections_in_text(&preface.preface, parts, cfg, ctx) {
                            Some(conv) => conv,
                            None => {
                                origin.sections = None;
                                convert_team_text(&preface.preface, cfg, ctx)
                            }
                        }
                    }
                    _ => convert_team_text(&preface.preface, cfg, ctx),
                };
                if conv_preface == preface.preface {
                    return None;
                }
                let sep = preface_separator(&item.text, &preface.preface, &preface.body);
                next.text = format!("{conv_preface}{sep}{}", preface.body);
                preface.preface = conv_preface;
                Some(next)
            }
            OriginSource::Tapcode if origin.kind == Some(TapCodeKind::Dispatch) => {
                // 派工仅转换 Tap-Code 拼接的前言，[团队任务 Txx] 标题与正文一律原样保留。
                let preface = origin.preface.as_mut()?;
                let conv_preface = match origin.sections.as_mut() {
                    Some(StoredSections::Parts(parts)) => {
                        let has_body_sec = parts.last().is_some_and(|s| {
                            s.kind == TapCodeKind::Dispatch && s.text == preface.body.trim()
                        });
                        let pref_len = parts.len().saturating_sub(usize::from(has_body_sec));
                        match convert_sections_in_text(
                            &preface.preface,
                            &mut parts[..pref_len],
                            cfg,
                            ctx,
                        ) {
                            Some(conv) => conv,
                            None => {
                                origin.sections = None;
                                convert_team_text(&preface.preface, cfg, ctx)
                            }
                        }
                    }
                    _ => convert_team_text(&preface.preface, cfg, ctx),
                };
                if conv_preface == preface.preface {
                    return None;
                }
                let sep = preface_separator(&item.text, &preface.preface, &preface.body);
                next.text = format!("{conv_preface}{sep}{}", preface.body);
                preface.preface = conv_preface;
                Some(next)
            }
            OriginSource::Tapcode => {
                let kind = origin.kind;
                if let Some(preface) = origin.preface.as_mut() {
                    let conv_body = convert_team_text(&preface.body, cfg, ctx);
                    let conv_preface = match origin.sections.as_mut() {
                        Some(StoredSections::Parts(parts)) => {
                            let has_body_sec = parts.last().is_some_and(|s| {
                                Some(s.kind) == kind && s.text == preface.body.trim()
                            });
                            let pref_len = parts.len().saturating_sub(usize::from(has_body_sec));
                            match convert_sections_in_text(
                                &preface.preface,
                                &mut parts[..pref_len],
                                cfg,
                                ctx,
                            ) {
                                Some(conv) => {
                                    if has_body_sec {
                                        if let Some(last) = parts.last_mut() {
                                            last.text = conv_body.trim().to_string();
                                        }
                                    }
                                    conv
                                }
                                None => {
                                    origin.sections = None;
                                    convert_team_text(&preface.preface, cfg, ctx)
                                }
                            }
                        }
                        _ => convert_team_text(&preface.preface, cfg, ctx),
                    };
                    if conv_preface == preface.preface && conv_body == preface.body {
                        return None;
                    }
                    let sep = preface_separator(&item.text, &preface.preface, &preface.body);
                    next.text = format!("{conv_preface}{sep}{conv_body}");
                    preface.preface = conv_preface;
                    preface.body = conv_body;
                    Some(next)
                } else {
                    let conv = match origin.sections.as_mut() {
                        Some(StoredSections::Parts(parts)) => {
                            match convert_sections_in_text(&item.text, parts, cfg, ctx) {
                                Some(conv) => conv,
                                None => {
                                    origin.sections = None;
                                    convert_team_text(&item.text, cfg, ctx)
                                }
                            }
                        }
                        _ => convert_team_text(&item.text, cfg, ctx),
                    };
                    if conv == item.text {
                        return None;
                    }
                    next.text = conv;
                    Some(next)
                }
            }
        },
        None => {
            if !item.is_team() {
                return None;
            }
            if matches!(
                item.origin,
                Some(QueueOrigin::Team {
                    kind: TeamKind::Task
                })
            ) {
                // 兼容升级中遗留的旧派工队列项：若带前言分隔行则仅转前言，否则整段不转。
                const MARKER: &str = "以下是本次的消息：";
                if let Some(at) = item.text.find(MARKER) {
                    let split = at + MARKER.len();
                    let head = &item.text[..split];
                    let tail = &item.text[split..];
                    let conv_head = convert_team_text(head, cfg, ctx);
                    if conv_head == head {
                        return None;
                    }
                    next.text = format!("{conv_head}{tail}");
                    return Some(next);
                }
                return None;
            }
            let conv = convert_team_text(&item.text, cfg, ctx);
            if conv == item.text {
                return None;
            }
            next.text = conv;
            Some(next)
        }
    }
}

fn preface_separator<'a>(full: &'a str, preface: &str, body: &str) -> &'a str {
    if let Some(rest) = full.strip_prefix(preface) {
        if let Some(sep) = rest.strip_suffix(body) {
            return sep;
        }
    }
    "\n"
}

fn deliver_item(
    state: &AppState,
    runtime: &Runtime,
    item: &Queued,
    ready: impl FnOnce() -> bool,
) -> Result<bool, SendFailure> {
    runtime.touch();
    state.sessions.changed.notify_waiters();
    let (id, agent) = {
        let info = runtime.info.lock().unwrap();
        (info.id.clone(), info.agent.clone())
    };
    let delivered = prepare_for_delivery_with(&state.plugins, &agent, item, || {
        crate::teams::lang_convert_context(&state.store, &id)
    });
    let mut attempt = None;
    let mut origin_record = None;
    let watchdog = crate::teams::outbox::is_item(item);
    let mut withdrawn = false;
    let result = runtime.submit_observed(
        &delivered.text,
        || ready() && (!watchdog || crate::teams::outbox::input_block(runtime).is_none()),
        || {
            if let Some(reminder) = &item.progress_reminder {
                match crate::teams::heartbeat::begin_reminder_delivery(
                    &state.store,
                    &id,
                    &item.id,
                    reminder,
                ) {
                    Ok(true) => (),
                    Ok(false) => {
                        withdrawn = true;
                        return Err(SendFailure {
                            reason: "进度提醒已撤回".into(),
                            partial: false,
                        });
                    }
                    Err(error) => {
                        crate::log_warn!("未能核对进度提醒状态：{error:#}");
                        return Err(SendFailure {
                            reason: "无法核对进度提醒状态，消息尚未写入".into(),
                            partial: false,
                        });
                    }
                }
            }
            if watchdog {
                withdrawn = !crate::teams::outbox::begin(
                    &state.sessions,
                    &state.store,
                    runtime,
                    &id,
                    delivered.as_ref(),
                )
                .map_err(|error| {
                    crate::log_error!("无法保存团队看守发送记录：{error:#}");
                    SendFailure {
                        reason: "无法保存发送记录".into(),
                        partial: false,
                    }
                })?;
                if withdrawn {
                    return Err(SendFailure {
                        reason: "团队通知已撤回".into(),
                        partial: false,
                    });
                }
                match crate::message_origin::begin_queued(
                    &state.sessions,
                    &state.store,
                    runtime,
                    &id,
                    delivered.as_ref(),
                ) {
                    Ok(record) => origin_record = Some(record),
                    Err(error) => crate::log_warn!("无法保存消息来源跟踪记录：{error:#}"),
                }
                return Ok(());
            }
            if let Some(notice) = &item.team_notice {
                match crate::teams::leader_leave::begin_delivery(
                    &state.store,
                    &id,
                    &item.id,
                    notice,
                ) {
                    Ok(true) => (),
                    Ok(false) => {
                        withdrawn = true;
                        return Err(SendFailure {
                            reason: "交接消息已撤回".into(),
                            partial: false,
                        });
                    }
                    Err(error) => {
                        crate::log_warn!("未能保存交接消息写入意图：{error:#}");
                        return Err(SendFailure {
                            reason: "未能保存交接消息写入意图".into(),
                            partial: false,
                        });
                    }
                }
            }
            if item.leader_route.is_some() || item.team_notice.is_some() {
                let db = state.store.0.lock().unwrap();
                let checked = if let Some(route) = &item.leader_route {
                    route.require_delivery(&db, &id)
                } else if let Some(notice) = &item.team_notice {
                    crate::teams::leadership::may_deliver_without_route(&db, &id, notice).and_then(
                        |accepted| {
                            anyhow::ensure!(accepted, "统筹已变更");
                            Ok(())
                        },
                    )
                } else {
                    Ok(())
                };
                if let Err(error) = checked {
                    return Err(SendFailure {
                        reason: if error.is::<rusqlite::Error>() {
                            crate::log_warn!("未能核对统筹投递路由：{error:#}");
                            "无法核对统筹，消息尚未写入".into()
                        } else {
                            format!("{error}，消息尚未写入")
                        },
                        partial: false,
                    });
                }
            }
            attempt = crate::teams::attempts::begin(
                &state.sessions,
                &state.store,
                runtime,
                &id,
                delivered.as_ref(),
            )
            .map_err(|error| {
                crate::log_error!("任务写入前未能保存派发记录：{error:#}");
                SendFailure {
                    reason: "未能保存任务发送记录，消息尚未写入".into(),
                    partial: false,
                }
            })?;
            match crate::message_origin::begin_queued(
                &state.sessions,
                &state.store,
                runtime,
                &id,
                delivered.as_ref(),
            ) {
                Ok(record) => origin_record = Some(record),
                Err(error) => crate::log_warn!("无法保存消息来源跟踪记录：{error:#}"),
            }
            Ok(())
        },
    );
    if withdrawn {
        runtime
            .queue
            .lock()
            .unwrap()
            .discard_withdrawn(&item.id)
            .map_err(|error| SendFailure {
                reason: format!("无法撤回团队通知：{error:#}"),
                partial: false,
            })?;
        runtime.touch();
        crate::teams::bump_revision();
        state.sessions.changed.notify_waiters();
        return Ok(true);
    }
    if matches!(result, Ok(false)) {
        if watchdog {
            runtime
                .queue
                .lock()
                .unwrap()
                .defer(std::slice::from_ref(item), false)
                .map_err(|error| SendFailure {
                    reason: format!("无法恢复待发通知：{error:#}"),
                    partial: false,
                })?;
        }
        return result;
    }
    if result.is_ok() {
        let delivered_at = now();
        if let Some(origin_id) = origin_record.as_deref() {
            if let Err(error) =
                crate::message_origin::finish(&state.store, origin_id, delivered_at, None)
            {
                crate::log_warn!("无法更新消息来源写入状态：{error:#}");
            }
        }
        if let Some(notice) = &item.team_notice {
            let recorded =
                crate::teams::leader_leave::delivered(&state.store, &item.id, notice, delivered_at)
                    .and_then(|handled| {
                        if handled {
                            Ok(())
                        } else {
                            crate::teams::notice_delivered_routed(
                                &state.store,
                                &id,
                                &item.id,
                                delivered_at,
                                notice,
                                item.leader_route.as_ref(),
                            )
                        }
                    });
            if let Err(error) = recorded {
                crate::log_error!("团队通知已送出，但送达时间未能保存：{error:#}");
                if watchdog {
                    let _ = crate::teams::outbox::failed(
                        &state.store,
                        &item.id,
                        &SendFailure {
                            reason: "发送结果尚未确认".into(),
                            partial: true,
                        },
                        delivered_at,
                    );
                }
            }
        }
        if let Err(error) = crate::teams::task_write_delivered(
            &state.store,
            &id,
            &item.id,
            attempt.as_deref(),
            delivered_at,
        ) {
            crate::log_error!("任务消息已送出，但送达状态未能保存：{error:#}");
        }
    } else if let Err(failure) = &result {
        if let Some(origin_id) = origin_record.as_deref() {
            if let Err(error) =
                crate::message_origin::finish(&state.store, origin_id, now(), Some(failure))
            {
                crate::log_warn!("无法更新消息来源写入失败状态：{error:#}");
            }
        }
        let saved = if watchdog {
            crate::teams::outbox::failed(&state.store, &item.id, failure, now())
        } else if let Some(attempt) = attempt {
            crate::teams::attempts::finish(
                &state.store.0.lock().unwrap(),
                &attempt,
                now(),
                Some(failure),
            )
        } else {
            crate::teams::attempts::rejected(&state.store, &id, item, now())
        };
        if let Err(error) = saved {
            crate::log_error!("无法保存任务写入结果：{error:#}");
        }
    }
    if watchdog {
        crate::teams::bump_revision();
    }
    let saved = runtime
        .queue
        .lock()
        .unwrap()
        .finish(&item.id, result.as_ref().err());
    runtime.touch();
    state.sessions.changed.notify_waiters();
    if let Err(error) = saved {
        crate::log_error!("发送结果保存失败：{error:#}");
        return Err(SendFailure {
            reason: "发送结果保存失败，请检查终端后再重试".into(),
            partial: true,
        });
    }
    result
}

#[cfg(test)]
mod tests {
    #[test]
    fn an_unreadable_freeze_recovers_without_reusing_an_old_ticket() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        crate::teams::add_member_for_test(&store, "freeze-fixture", "leader", "leader");
        // 只讓凍結查詢失敗：一般會話應略過；統籌每次到了重試點重新查詢。
        store
            .0
            .lock()
            .unwrap()
            .execute_batch("ALTER TABLE team_leader_transfers RENAME TO temporarily_unreadable;")
            .unwrap();
        let mut ordinary = Queue::persistent(store.clone(), "ordinary");
        assert!(!ordinary.input_frozen());
        assert!(ordinary.freeze_retry_at.is_none());
        let mut leader = Queue::persistent(store.clone(), "leader");
        let old = leader.input_ticket();
        assert!(leader.input_frozen());
        leader.freeze_retry_at = Some(std::time::Instant::now());
        assert!(leader.input_frozen());
        assert!(leader.freeze_retry_at.is_some());
        store
            .0
            .lock()
            .unwrap()
            .execute_batch("ALTER TABLE temporarily_unreadable RENAME TO team_leader_transfers;")
            .unwrap();
        leader.freeze_retry_at = Some(std::time::Instant::now());
        assert!(leader.require_input(old).is_err());
        assert!(leader.require_input(leader.input_ticket()).is_ok());
        assert!(leader.freeze_retry_at.is_none());
    }

    #[test]
    fn handover_keeps_internal_order_without_blocking_new_user_input() {
        let route: crate::teams::leadership::Route=serde_json::from_value(serde_json::json!({
            "teamId":"team","sessionId":"leader","epoch":1,"handover":true,"handoverId":"transaction"
        })).unwrap();
        let mut queue = Queue::default();
        queue
            .push_many(
                &["older auto".into(), "handover notice".into()],
                1,
                QueueOrigin::Team {
                    kind: TeamKind::Notice,
                },
                None,
            )
            .unwrap();
        queue.items[0].group = None;
        queue.items[1].group = None;
        queue.items[1].leader_route = Some(route.clone());
        queue.push("handover user", 2).unwrap();
        queue.items[2].leader_route = Some(route);
        let user = queue.push("new user", 3).unwrap();
        assert_eq!(queue.next_index(), Some(3));
        queue.remove(&user.id).unwrap();
        assert_eq!(queue.next_index(), Some(0));
        let failed = queue.items[0].id.clone();
        queue
            .finish(
                &failed,
                Some(&SendFailure {
                    reason: "fixture".into(),
                    partial: false,
                }),
            )
            .unwrap();
        let user = queue.push("user behind failure", 4).unwrap();
        assert_eq!(queue.next_index(), Some(2));
        queue.remove(&queue.items[2].id.clone()).unwrap();
        assert!(queue.items.iter().any(|item| item.id == user.id));
        assert_eq!(queue.next_index(), Some(2));
        queue.remove(&user.id).unwrap();
        assert_eq!(queue.next_index(), None);
    }

    use super::*;

    fn queue(texts: &[&str]) -> Queue {
        let mut queue = Queue::default();
        for text in texts {
            queue.push(text, 0).unwrap();
        }
        queue
    }

    #[test]
    fn withdrawing_a_failed_handoff_unblocks_the_existing_seats_queue() {
        let mut q = Queue::default();
        q.push_many(
            &["part 1".into(), "part 2".into(), "part 3".into()],
            1,
            QueueOrigin::Team {
                kind: TeamKind::Notice,
            },
            None,
        )
        .unwrap();
        let parts = q.items().to_vec();
        q.finish(&parts[0].id, None).unwrap();
        q.start(&parts[1].id).unwrap();
        let belongs = |item: &Queued| item.group.as_ref() == parts[0].group.as_ref();
        assert!(!q.withdraw_handoff(belongs).unwrap());
        q.finish(
            &parts[1].id,
            Some(&SendFailure {
                reason: "test".into(),
                partial: true,
            }),
        )
        .unwrap();
        let user = q.push("existing user's message", 2).unwrap();
        assert_eq!(q.next_index(), None);
        assert!(q.withdraw_handoff(belongs).unwrap());
        assert_eq!(q.items(), &[user]);
        assert_eq!(q.next_index(), Some(0));
    }

    fn notice_record(watchdog: bool) -> TeamNoticeDelivery {
        TeamNoticeDelivery {
            team_id: "team".into(),
            payload: serde_json::json!({"notice":true,"watchdog":watchdog}),
        }
    }

    #[test]
    fn a_started_automatic_group_keeps_its_place_after_reattach() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO sessions VALUES ('s', ?1)",
                [r#"{"status":"running"}"#],
            )
            .unwrap();
        let mut queue = Queue::persistent(store.clone(), "s");
        queue
            .push_many(
                &["说明".into(), "任务正文".into()],
                0,
                QueueOrigin::Team {
                    kind: TeamKind::Task,
                },
                None,
            )
            .unwrap();
        let group = queue.items()[0].group.clone().unwrap();
        assert_eq!(queue.items()[1].group.as_ref(), Some(&group));
        assert!(!queue.items()[1].group_started);
        let before = queue.push("先发用户消息", 1).unwrap();
        assert!(queue.next(CliState::Idle, 100).is_none());
        assert_eq!(queue.next(CliState::Idle, 1100).unwrap().id, before.id);
        queue.finish(&before.id, None).unwrap();
        assert!(queue.next(CliState::Idle, 10_000).is_none());
        let first = queue.next(CliState::Idle, 11_000).unwrap();
        assert_eq!(first.text, "说明");
        queue.finish(&first.id, None).unwrap();
        let during = queue.push("说明写入后才加入", 11_001).unwrap();
        let mut queue = Queue::reattach(store, "s").unwrap();
        assert!(queue.items()[0].group_started);
        assert_eq!(queue.items()[0].group.as_ref(), Some(&group));
        assert!(queue.next(CliState::Idle, 12_000).is_none());
        let second = queue.next(CliState::Idle, 13_000).unwrap();
        assert_eq!(second.text, "任务正文");
        queue.finish(&second.id, None).unwrap();
        assert!(queue.next(CliState::Idle, 22_000).is_none());
        assert_eq!(queue.next(CliState::Idle, 23_000).unwrap().id, during.id);
    }

    #[test]
    fn an_unwritten_failure_inside_a_started_group_waits_for_retry_before_user_input() {
        let mut queue = Queue::default();
        queue
            .push_many(
                &["说明".into(), "正文".into(), "结尾".into()],
                0,
                QueueOrigin::Team {
                    kind: TeamKind::Task,
                },
                None,
            )
            .unwrap();
        let take = |queue: &mut Queue, at| {
            assert!(queue.next(CliState::Idle, at).is_none());
            queue.next(CliState::Idle, at + 1_000).unwrap()
        };
        let first = take(&mut queue, 0);
        assert_eq!(first.text, "说明");
        queue.finish(&first.id, None).unwrap();
        let user = queue.push("用户追问", 1001).unwrap();
        let second = take(&mut queue, 10_000);
        assert_eq!(second.text, "正文");
        queue
            .finish(
                &second.id,
                Some(&SendFailure {
                    reason: "消息尚未写入".into(),
                    partial: false,
                }),
            )
            .unwrap();
        assert!(queue.automatic_blocked_by_failure());
        for at in [12_000, 13_000, 20_000] {
            assert!(queue.next(CliState::Idle, at).is_none());
        }
        assert!(queue.retry(&second.id).unwrap());
        assert_eq!(take(&mut queue, 21_000).id, second.id);
        queue.finish(&second.id, None).unwrap();
        let third = take(&mut queue, 31_000);
        assert_eq!(third.text, "结尾");
        queue.finish(&third.id, None).unwrap();
        assert_eq!(take(&mut queue, 41_000).id, user.id);
    }

    #[test]
    fn only_known_unwritten_team_failures_let_user_messages_pass() {
        for (team_ahead, failed_team, partial, first) in [
            (false, true, true, None),
            (false, true, false, Some("用户")),
            (true, true, false, Some("用户")),
            (true, true, true, None),
            (true, false, false, None),
        ] {
            let mut queue = Queue::default();
            let automatic = QueueOrigin::Team {
                kind: TeamKind::Notice,
            };
            let add = |queue: &mut Queue, text: &str, origin| {
                queue.push_many(&[text.into()], 0, origin, None).unwrap()
            };
            if team_ahead {
                add(&mut queue, "失败前的通知", automatic);
            }
            add(
                &mut queue,
                "发送失败",
                if failed_team {
                    automatic
                } else {
                    QueueOrigin::User
                },
            );
            let failed = queue.items().last().unwrap().id.clone();
            queue
                .finish(
                    &failed,
                    Some(&SendFailure {
                        reason: "无法发送".into(),
                        partial,
                    }),
                )
                .unwrap();
            add(&mut queue, "用户", QueueOrigin::User);
            add(&mut queue, "失败后的通知", automatic);
            assert!(queue.next(CliState::Idle, 1000).is_none());
            let chosen = queue.next(CliState::Idle, 2000);
            assert_eq!(chosen.as_ref().map(|item| item.text.as_str()), first);
            if let Some(chosen) = chosen {
                queue.finish(&chosen.id, None).unwrap();
                if team_ahead {
                    assert!(queue.next(CliState::Idle, 12_000).is_none());
                    let notice = queue.next(CliState::Idle, 13_000).unwrap();
                    assert_eq!(notice.text, "失败前的通知");
                    queue.finish(&notice.id, None).unwrap();
                }
            }
            assert!(queue.automatic_blocked_by_failure());
            assert!(queue.next(CliState::Idle, 23_000).is_none());
            assert!(queue.next(CliState::Idle, 24_000).is_none());
        }
    }

    #[test]
    fn pending_user_input_goes_before_automatic_messages_in_each_sources_order() {
        let mut queue = Queue::default();
        let automatic = QueueOrigin::Team {
            kind: TeamKind::Notice,
        };
        queue
            .push_many(
                &["通知一".into()],
                0,
                automatic,
                Some((0, notice_record(true))),
            )
            .unwrap();
        queue.push("用户一", 1).unwrap();
        queue
            .push_many(
                &["通知二".into()],
                2,
                automatic,
                Some((0, notice_record(false))),
            )
            .unwrap();
        queue.push("用户二", 3).unwrap();
        // 看守限制只查確定要選的項目；通知在原隊首不能使普通輸入停下來。
        for (index, expected) in ["用户一", "用户二", "通知一", "通知二"]
            .into_iter()
            .enumerate()
        {
            let at = index as u64 * 10_000;
            let allowed = |item: &Queued| index >= 2 || !crate::teams::outbox::is_item(item);
            if expected == "通知一" {
                for time in [at - 2, at - 1] {
                    assert!(queue
                        .next_when(CliState::Idle, time, |item| !crate::teams::outbox::is_item(
                            item
                        ))
                        .is_none());
                }
            }
            assert!(queue.next_when(CliState::Idle, at, allowed).is_none());
            let item = queue.next_when(CliState::Idle, at + 1000, allowed).unwrap();
            assert_eq!(item.text, expected);
            let value = serde_json::to_value(&item).unwrap();
            if index < 2 {
                assert_eq!(value["source"], "user");
                assert!(value.get("teamKind").is_none());
            } else {
                assert_eq!(
                    (value["source"].as_str(), value["teamKind"].as_str()),
                    (Some("team"), Some("notice"))
                );
            }
            queue.finish(&item.id, None).unwrap();
        }
        assert!(queue.is_empty());
    }

    #[test]
    fn a_reserved_team_task_cannot_be_overtaken_and_failure_keeps_its_place() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        store
            .0
            .lock()
            .unwrap()
            .execute(
                r#"INSERT INTO sessions VALUES ('s', '{"status":"running"}')"#,
                [],
            )
            .unwrap();
        let mut queue = Queue::persistent(store.clone(), "s");
        queue
            .push_many(
                &["自动通知".into()],
                0,
                QueueOrigin::Team {
                    kind: TeamKind::Notice,
                },
                None,
            )
            .unwrap();
        let user = queue.push("用户", 1).unwrap();
        let steer = queue
            .push_group_with(&["转向".into()], 2, TeamKind::Task, None, true, |_, _| {
                Ok(())
            })
            .unwrap()
            .remove(0);
        assert_eq!(queue.items()[0], steer);
        assert_eq!(steer.state, Delivery::Sending);
        let json = serde_json::to_value(&steer).unwrap();
        assert_eq!(
            (json["source"].as_str(), json["teamKind"].as_str()),
            (Some("team"), Some("task"))
        );
        assert!(queue.next(CliState::Idle, 100).is_none());
        assert!(queue.next(CliState::Idle, 1100).is_none());
        queue.finish(&steer.id, None).unwrap();
        assert!(queue.next(CliState::Idle, 2100).is_none());
        let selected = queue.next(CliState::Idle, 3100).unwrap();
        assert_eq!(selected.id, user.id);
        queue
            .finish(
                &selected.id,
                Some(&SendFailure {
                    reason: "有部分文字已写入".into(),
                    partial: true,
                }),
            )
            .unwrap();
        let restored = Queue::reattach(store, "s").unwrap();
        assert_eq!(restored.items(), queue.items());
        let mut queue = restored;
        assert_eq!(queue.items()[0].id, selected.id);
        assert_eq!(queue.items()[0].state, Delivery::Failed);
        assert!(queue.items()[0].partial);
        assert!(queue.next(CliState::Idle, 4100).is_none());
        assert!(queue.next(CliState::Idle, 5100).is_none());
        queue.remove(&selected.id).unwrap();
        // 即使 Sending 不是原隊首（頁面手動插入），也不能同時自動選下一則。
        let later = queue.push("后来", 5200).unwrap();
        queue.start(&later.id).unwrap();
        assert!(queue.next(CliState::Idle, 6100).is_none());
        assert!(queue.next(CliState::Idle, 7100).is_none());
    }

    #[test]
    fn old_queue_rows_recover_sources_from_receipts_and_task_links() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let json = serde_json::json!([
            {"id":"notice","at":1,"text":"团队通知","state":"pending","teamNotice":{"teamId":"t","payload":{"notice":true}}},
            {"id":"preface","at":2,"text":"【Tap-Code 角色说明】说明","state":"pending"},
            {"id":"task","at":2,"text":"任务要求","state":"pending"},
            {"id":"real-input","at":3,"text":"用户内容","state":"pending","teamNotice":{"teamId":"t","payload":{"withMessage":true}}},
            {"id":"another-session-task","at":4,"text":"普通用户内容","state":"pending"},
            {"id":"verify","at":5,"text":"【Tap-Code 验证结果】完成","state":"pending"}
        ]);
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO sessions VALUES ('s', ?1)",
                [r#"{"status":"running"}"#],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session_queues VALUES ('s', ?1)",
                [json.to_string()],
            )
            .unwrap();
            conn.execute("INSERT INTO team_tasks(id,team_id,code,assignee_session_id,title,status,created_at,updated_at,queue_id)
                VALUES ('item','t','T01','s','任务','pending',1,1,'task'),('unrelated','t','T02','elsewhere','另一个任务','pending',1,1,'another-session-task')",[]).unwrap();
        }
        let mut queue = Queue::reattach(store.clone(), "s").unwrap();
        let origins = queue
            .items()
            .iter()
            .map(|item| item.origin.unwrap())
            .collect::<Vec<_>>();
        assert_eq!(
            origins,
            [
                QueueOrigin::Team {
                    kind: TeamKind::Notice
                },
                QueueOrigin::Team {
                    kind: TeamKind::Task
                },
                QueueOrigin::Team {
                    kind: TeamKind::Task
                },
                QueueOrigin::User,
                QueueOrigin::User,
                QueueOrigin::Team {
                    kind: TeamKind::Notice
                },
            ]
        );
        assert!(queue.items().iter().all(|item| item.group.is_none()));
        // 來源已保存；之後清除任務關聯也不會重新猜測來源。
        store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM team_tasks WHERE id='item'", [])
            .unwrap();
        assert_eq!(Queue::reattach(store, "s").unwrap().items(), queue.items());
        assert!(queue
            .edit("notice", "改")
            .unwrap_err()
            .is::<EditTeamMessage>());
        assert!(queue
            .edit("task", "改")
            .unwrap_err()
            .is::<EditTeamMessage>());
        assert!(queue.edit("real-input", "继续").unwrap());
        assert!(queue.next(CliState::Idle, 1000).is_none());
        assert_eq!(queue.next(CliState::Idle, 2000).unwrap().id, "real-input");
    }

    #[test]
    fn grouped_messages_are_saved_together_and_survive_reattachment() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO sessions (id, data) VALUES ('grouped', ?1)",
                [r#"{"status":"running"}"#],
            )
            .unwrap();
        let mut queue = Queue::persistent(store.clone(), "grouped");
        queue.push("已有消息", 1).unwrap();
        // 若實作逐則保存，第一段會留在磁碟；整組保存則只觸發一次三則訊息的寫入。
        store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER reject_partial_group BEFORE INSERT ON session_queues
             WHEN json_array_length(NEW.data) = 2 BEGIN SELECT RAISE(ABORT, 'partial group'); END;",
            )
            .unwrap();
        queue
            .push_many(
                &["角色说明".into(), "本次消息".into()],
                2,
                QueueOrigin::User,
                Some((
                    1,
                    TeamNoticeDelivery {
                        team_id: "team".into(),
                        payload: serde_json::json!({"notice": true, "withMessage": true}),
                    },
                )),
            )
            .unwrap();
        assert!(queue.items()[1].team_notice.is_none());
        assert!(queue.items()[2].team_notice.is_some());
        assert_eq!(
            Queue::reattach(store.clone(), "grouped").unwrap().items(),
            queue.items()
        );
        let saved = queue.items().to_vec();
        store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER reject_group BEFORE INSERT ON session_queues
             BEGIN SELECT RAISE(ABORT, 'write failed'); END;",
            )
            .unwrap();
        assert!(queue
            .push_many(
                &["新角色".into(), "新消息".into()],
                3,
                QueueOrigin::User,
                None
            )
            .is_err());
        assert_eq!(queue.items(), saved);
        assert_eq!(store.session_queue("grouped").unwrap(), saved);
    }

    #[test]
    fn sends_one_at_a_time_after_the_cli_settles() {
        let mut queue = queue(&["第一条", "第二条"]);
        assert_eq!(queue.next(CliState::Busy, 1_000), None);
        // 剛空下來先等一秒，確認不是兩輪之間的空檔。
        assert_eq!(queue.next(CliState::Idle, 2_000), None);
        let first = queue.next(CliState::Idle, 3_000).unwrap();
        assert_eq!(first.text, "第一条");
        // 送的時候標成傳送中，寫進去了才離開佇列。
        assert_eq!(queue.items()[0].state, Delivery::Sending);
        queue.finish(&first.id, None).unwrap();
        assert_eq!(queue.items().len(), 1);
        // CLI 還沒接手：即使登記仍是空閒，也不送下一則。
        assert_eq!(queue.next(CliState::Idle, 4_000), None);
        assert_eq!(queue.next(CliState::Busy, 5_000), None);
        assert_eq!(queue.next(CliState::Waiting, 6_000), None);
        assert_eq!(queue.next(CliState::Busy, 7_000), None);
        assert_eq!(queue.next(CliState::Idle, 8_000), None);
        let second = queue.next(CliState::Idle, 9_000).unwrap();
        assert_eq!(second.text, "第二条");
        queue.finish(&second.id, None).unwrap();
        assert!(queue.is_empty());
    }

    #[test]
    fn a_turn_waiting_for_subagents_takes_the_next_message() {
        // 這一輪停下來等子代理：CLI 收得到輸入，排隊的不必等子代理都回報。
        let mut queue = queue(&["接着做", "再看看"]);
        assert_eq!(queue.next(CliState::Busy, 1_000), None);
        assert_eq!(queue.next(CliState::Background, 2_000), None);
        let first = queue.next(CliState::Background, 3_000).unwrap();
        assert_eq!(first.text, "接着做");
        queue.finish(&first.id, None).unwrap();
        // CLI 接手（忙）之後又停下來等子代理：輪到下一則。
        assert_eq!(queue.next(CliState::Busy, 4_000), None);
        assert_eq!(queue.next(CliState::Background, 5_000), None);
        assert_eq!(
            queue.next(CliState::Background, 6_000).unwrap().text,
            "再看看"
        );
    }

    #[test]
    fn a_message_that_never_starts_a_turn_does_not_block_the_queue() {
        let mut queue = queue(&["/compact", "继续"]);
        queue.next(CliState::Idle, 0);
        let first = queue.next(CliState::Idle, 1_000).unwrap();
        assert_eq!(first.text, "/compact");
        queue.finish(&first.id, None).unwrap();
        assert_eq!(queue.next(CliState::Idle, 2_000), None);
        assert_eq!(queue.next(CliState::Idle, 1_000 + PICKUP_MS), None);
        assert_eq!(
            queue.next(CliState::Idle, 2_000 + PICKUP_MS).unwrap().text,
            "继续"
        );
    }

    #[test]
    fn never_sends_while_waiting_or_unknown() {
        let mut queue = queue(&["别打进确认框"]);
        for second in 0..5 {
            assert_eq!(queue.next(CliState::Waiting, second * 1_000), None);
            assert_eq!(queue.next(CliState::Unknown, second * 1_000 + 500), None);
        }
        assert_eq!(queue.items().len(), 1);
    }

    #[test]
    fn the_queue_rests_once_the_last_message_has_had_time_to_start() {
        let mut last = queue(&["最后一条"]);
        assert!(last.at_rest(0));
        last.next(CliState::Idle, 0);
        let item = last.next(CliState::Idle, 1_000).unwrap();
        // 正在送：不能結束 CLI。
        assert!(!last.at_rest(1_000));
        last.finish(&item.id, None).unwrap();
        // 送出去了、佇列空了（之後不再呼叫 next，sent 不會清掉）：剛送出時 CLI 可能還沒開始，等一下；
        // 過了 PICKUP_MS 就算安頓了。
        assert!(last.is_empty());
        assert!(!last.at_rest(2_000));
        assert!(last.at_rest(1_000 + PICKUP_MS));
        // 帶過來的放回最前面，後來加的接在後面。
        let mut next = queue(&["后来加的"]);
        next.restore(vec![item]).unwrap();
        assert_eq!(
            next.items()
                .iter()
                .map(|item| item.text.as_str())
                .collect::<Vec<_>>(),
            ["最后一条", "后来加的"]
        );
    }

    #[test]
    fn edits_removes_and_limits() {
        let mut queue = queue(&["a", "b"]);
        let id = queue.items()[1].id.clone();
        assert!(queue.edit(&id, "b2").unwrap());
        assert_eq!(queue.items()[1].text, "b2");
        assert!(queue.edit(&id, "  ").is_err());
        assert_eq!(queue.remove(&id).unwrap().unwrap().text, "b2");
        assert!(!queue.edit(&id, "c").unwrap());
        for index in 0..LIMIT - 1 {
            queue.push(&format!("{index}"), 0).unwrap();
        }
        assert!(queue.push("满了", 0).is_err());
        assert!(queue.push(&"长".repeat(TEXT_LIMIT + 1), 0).is_err());
    }

    #[test]
    fn edit_preserves_user_preface_when_kept_and_clears_when_removed() {
        use crate::message_origin::{OriginSource, PrefaceKind, QueuedOrigin};
        let preface = "【Tap-Code 团队说明】统筹说明\n\n以下是用户的消息：";
        let initial = format!("{preface}\n旧的正文");
        let mut queue = Queue::default();
        queue
            .push_many_with_origins(
                &[initial],
                0,
                QueueOrigin::User,
                None,
                Some(&[QueuedOrigin::user_with_preface(
                    vec![PrefaceKind::Briefing],
                    preface.into(),
                    "旧的正文".into(),
                )]),
            )
            .unwrap();
        let id = queue.items()[0].id.clone();

        // 1. 保留前言開頭只修改正文：保留 preface.kinds／preface 並更新 body。
        let edited_keep = format!("{preface}\n新的正文内容");
        assert!(queue.edit(&id, &edited_keep).unwrap());
        let origin = queue.items()[0]
            .delivery_origin
            .as_ref()
            .expect("origin should remain");
        assert_eq!(origin.source, OriginSource::User);
        let p = origin
            .preface
            .as_ref()
            .expect("preface should be preserved");
        assert_eq!(p.kinds, vec![PrefaceKind::Briefing]);
        assert_eq!(p.preface, preface);
        assert_eq!(p.body, "新的正文内容");

        // 2. 改寫為不含前言的新訊息：清除 preface，退回一般使用者來源。
        assert!(queue.edit(&id, "纯新消息没有前言").unwrap());
        let origin2 = queue.items()[0]
            .delivery_origin
            .as_ref()
            .expect("origin should remain");
        assert_eq!(origin2.source, OriginSource::User);
        assert!(origin2.preface.is_none());
    }

    #[test]
    fn a_failed_message_keeps_its_reason_and_holds_back_the_rest() {
        let mut queue = queue(&["第一条", "第二条"]);
        queue.next(CliState::Idle, 0);
        let first = queue.next(CliState::Idle, 1_000).unwrap();
        // 正在送的不能改、不能刪、不能再送一次。
        assert!(queue.edit(&first.id, "改").is_err());
        assert!(queue.remove(&first.id).is_err());
        assert!(queue.start(&first.id).is_err());
        let failure = SendFailure {
            reason: "写入终端失败：Broken pipe".into(),
            partial: true,
        };
        queue.finish(&first.id, Some(&failure)).unwrap();
        let failed = &queue.items()[0];
        assert_eq!(failed.state, Delivery::Failed);
        assert_eq!(failed.error.as_deref(), Some("写入终端失败：Broken pipe"));
        assert!(failed.partial);
        let value = serde_json::to_value(failed).unwrap();
        assert_eq!(value["state"], "failed");
        assert_eq!(value["partial"], true);
        // 失敗的不自動重送，後面的也先不送（順序不亂）；它不算「還有要送的」。
        for second in 2..6 {
            assert_eq!(queue.next(CliState::Idle, second * 1_000), None);
        }
        assert!(queue.waiting());
        assert!(queue.retry(&queue.items()[1].id.clone()).is_err());
        // 你按了重送：重新排隊，照順序送。
        assert!(queue.retry(&first.id).unwrap());
        assert_eq!(queue.items()[0].state, Delivery::Pending);
        assert!(queue.items()[0].error.is_none());
        queue.next(CliState::Idle, 6_000);
        assert_eq!(queue.next(CliState::Idle, 7_000).unwrap().id, first.id);
        // 插入當前回合：標成傳送中，寫進去了離開佇列。
        let second = queue.items()[1].id.clone();
        assert_eq!(queue.start(&second).unwrap().unwrap().text, "第二条");
        queue.finish(&second, None).unwrap();
        assert_eq!(queue.items().len(), 1);
        let pending = serde_json::to_value(&queue.items()[0]).unwrap();
        assert!(pending.get("error").is_none() && pending.get("partial").is_none());
    }

    #[test]
    fn unsent_messages_are_kept_when_the_cli_exits() {
        let mut queue = queue(&["第一条", "第二条"]);
        queue.next(CliState::Idle, 0);
        queue.next(CliState::Idle, 1_000).unwrap();
        queue.exited();
        let items = queue.items();
        assert!(items.iter().all(|item| item.state == Delivery::Failed
            && item.error.as_deref() == Some("会话结束时还没有发出")));
        // 正在送的那一則可能寫進了一部分。
        assert!(items[0].partial && !items[1].partial);
        assert!(!queue.waiting());
        // 恢復對話時帶過去：還是失敗的，等你決定。
        let carried = Queue::carried(queue.take_unsent());
        assert!(queue.is_empty());
        assert_eq!(carried.items().len(), 2);
        assert!(!carried.waiting());
    }

    #[test]
    fn text_is_cleaned_and_pasted_safely() {
        let mut queue = Queue::default();
        let item = queue
            .push("第一行\r\n\x1b[201~第二行\x1b[31m\t完", 0)
            .unwrap();
        assert_eq!(item.text, "第一行\n第二行[31m\t完");
        assert_eq!(paste("a\nb\x1b[201~", true), "\x1b[200~a\nb\x1b[201~");
        assert_eq!(
            paste("第一行\r\n第二行\r第三行", true),
            "\x1b[200~第一行\n第二行\n第三行\x1b[201~"
        );
        assert_eq!(paste("規範\u{FFFC} 的", true), "\x1b[200~規範 的\x1b[201~");
        assert_eq!(paste("a\nb", false), "a b");
        assert_eq!(paste("a\r\nb\rc", false), "a b c");
    }

    #[test]
    fn prepare_for_delivery_converts_per_member_agent_and_preserves_user_body() {
        use crate::message_origin::{OriginSource, PrefaceKind, QueuedOrigin, TapCodeKind};
        use serde_json::json;

        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        let plugins_root = dir.path().join("plugins");
        let lang_dir = plugins_root.join("default/lang-convert");
        std::fs::create_dir_all(&lang_dir).unwrap();
        std::fs::write(
            lang_dir.join("plugin.json"),
            serde_json::to_vec(&json!({
                "id": "lang-convert",
                "name": "语言转换",
                "version": "1.0.0",
                "apiVersion": 2,
                "preinstalled": true,
                "defaultEnabled": false,
                "entry": "dist/main.js"
            }))
            .unwrap(),
        )
        .unwrap();
        let plugins = crate::plugins::Plugins::open(&data, &plugins_root).unwrap();
        plugins.set_enabled("lang-convert", true).unwrap();
        let settings = json!({
            "convertOnSend": "{\"claude\":true,\"codex\":false}",
            "personal": "[[\"服务器\",\"主機\"]]"
        })
        .as_object()
        .unwrap()
        .clone();
        plugins.save_settings("lang-convert", &settings).unwrap();

        let make_item = |text: &str, origin: QueueOrigin, delivery_origin: QueuedOrigin| Queued {
            id: "q1".into(),
            text: text.into(),
            at: 1,
            state: Delivery::Sending,
            origin: Some(origin),
            group: None,
            group_started: false,
            error: None,
            partial: false,
            team_notice: None,
            leader_route: None,
            delivery_origin: Some(delivery_origin),
            progress_reminder: None,
        };

        // 1. 团队规则（Tapcode 系统消息）：开启自动转换的 claude 成员转换正文，但保留结构标头与命令；
        //    未开启的 codex 与 shell 保持原文。
        let rules_text = "【Tap-Code 团队规则】\n- 不要发起验证（team verify）：由统筹统一验证。\n重启服务器后请检查 `team status`。";
        let rules_item = make_item(
            rules_text,
            QueueOrigin::Team {
                kind: TeamKind::Notice,
            },
            QueuedOrigin::tapcode(TapCodeKind::Rules),
        );
        let claude_rules = prepare_for_delivery(&plugins, "claude", &rules_item);
        assert!(claude_rules.text.starts_with("【Tap-Code 团队规则】"));
        assert!(claude_rules.text.contains("不要發起驗證（team verify）"));
        assert!(claude_rules
            .text
            .contains("重新啟動主機後請檢查 `team status`"));
        let codex_rules = prepare_for_delivery(&plugins, "codex", &rules_item);
        assert_eq!(codex_rules.text, rules_text);
        let shell_rules = prepare_for_delivery(&plugins, "shell", &rules_item);
        assert_eq!(shell_rules.text, rules_text);

        // 2. 带团队前言的用户消息：只转前言正文，保留结构标头与分隔行，用户正文保留原样，
        //    且转换后 leader_own_prompt 与 bodyStart 对齐皆保持正确。
        let preface = "【Tap-Code 团队说明】你是团队的统筹。\n\n以下是用户的消息：";
        let user_body = "用户原文保留简体服务器";
        let user_prefaced = make_item(
            &format!("{preface}\n{user_body}"),
            QueueOrigin::User,
            QueuedOrigin::user_with_preface(
                vec![PrefaceKind::Briefing],
                preface.into(),
                user_body.into(),
            ),
        );
        let claude_user = prepare_for_delivery(&plugins, "claude", &user_prefaced);
        let origin_preface = claude_user
            .delivery_origin
            .as_ref()
            .and_then(|o| o.preface.as_ref())
            .unwrap();
        assert!(origin_preface.preface.starts_with("【Tap-Code 团队说明】"));
        assert!(origin_preface.preface.contains("你是團隊的統籌。"));
        assert!(origin_preface.preface.ends_with("以下是用户的消息："));
        assert_eq!(origin_preface.body, user_body);
        assert_eq!(
            claude_user.text,
            format!("{}\n{user_body}", origin_preface.preface)
        );
        assert!(crate::transcript::leader_own_prompt(&claude_user.text));
        assert_eq!(
            claude_user.delivery_origin.as_ref().unwrap().source,
            OriginSource::User
        );
        let body_start = crate::message_origin::align_body_start_utf16(
            &origin_preface.preface,
            &claude_user.text,
        )
        .unwrap();
        let utf16: Vec<u16> = claude_user.text.encode_utf16().collect();
        assert_eq!(String::from_utf16(&utf16[body_start..]).unwrap(), user_body);

        // 3. 派工（TapCodeKind::Dispatch）：无前言时不转；有前言时只转前言，不转 [团队任务 Txx] 标题与正文。
        let dispatch_body = "[团队任务 T01] 把按钮文字改成“保存设置”，错误提示改成“保存失败：网络错误”\n\n检查 app/lib/页面/设置.dart 与 https://example.com/文档/后端?q=测试 和 {\"name\":\"后端测试\"}。";
        let plain_dispatch = make_item(
            dispatch_body,
            QueueOrigin::Team {
                kind: TeamKind::Task,
            },
            QueuedOrigin::dispatch("assign"),
        );
        assert_eq!(
            prepare_for_delivery(&plugins, "claude", &plain_dispatch).text,
            dispatch_body
        );

        let role_preface =
            "【Tap-Code 角色说明】\n负责后端网络与服务器维护。\n\n以下是本次的消息：";
        let prefaced_dispatch = make_item(
            &format!("{role_preface}\n{dispatch_body}"),
            QueueOrigin::Team {
                kind: TeamKind::Task,
            },
            QueuedOrigin::dispatch("assign").with_preface(
                vec![PrefaceKind::Role],
                role_preface.into(),
                dispatch_body.into(),
            ),
        );
        let delivered_dispatch = prepare_for_delivery(&plugins, "claude", &prefaced_dispatch);
        let dispatch_preface = delivered_dispatch
            .delivery_origin
            .as_ref()
            .and_then(|o| o.preface.as_ref())
            .unwrap();
        assert!(dispatch_preface
            .preface
            .starts_with("【Tap-Code 角色说明】"));
        assert!(dispatch_preface
            .preface
            .contains("負責後端網路與主機維護。"));
        assert!(dispatch_preface.preface.ends_with("以下是本次的消息："));
        assert_eq!(dispatch_preface.body, dispatch_body);
        assert_eq!(
            delivered_dispatch.text,
            format!("{}\n{dispatch_body}", dispatch_preface.preface)
        );
        let dispatch_body_start = crate::message_origin::align_body_start_utf16(
            &dispatch_preface.preface,
            &delivered_dispatch.text,
        )
        .unwrap();
        let dispatch_utf16: Vec<u16> = delivered_dispatch.text.encode_utf16().collect();
        assert_eq!(
            String::from_utf16(&dispatch_utf16[dispatch_body_start..]).unwrap(),
            dispatch_body
        );

        // 4. 验证结果通知与交接包：保留固定标头、验证名称与成员原名。
        let ctx = crate::lang_convert::TeamMaskContext {
            member_names: vec!["后端主力".into()],
            verify_names: vec!["后端测试".into(), "Flutter 网页版".into()],
        };
        let verify_item = make_item(
            "【Tap-Code 验证结果】后端测试 · 失败 · 用时 3 分钟\n\n~~~\n断言失败：保存设置\n~~~",
            QueueOrigin::Team {
                kind: TeamKind::Notice,
            },
            QueuedOrigin::tapcode(TapCodeKind::Verify),
        );
        let claude_verify =
            prepare_for_delivery_with(&plugins, "claude", &verify_item, || ctx.clone());
        assert_eq!(
            claude_verify.text,
            "【Tap-Code 验证结果】后端测试 · 失敗 · 用時 3 分鐘\n\n~~~\n断言失败：保存设置\n~~~"
        );
        assert!(!crate::transcript::leader_own_prompt(&claude_verify.text));

        let handoff_item = make_item(
            "[团队交接包 | 团队：核心组 (t1) | 任期：term1 | 方向：去程 (outbound) | 版本：r1 | 快照 seq=5 | 分段：1/1]\n请通知「后端主力」核对 Flutter 网页版。",
            QueueOrigin::Team {
                kind: TeamKind::Notice,
            },
            QueuedOrigin::tapcode(TapCodeKind::Handoff),
        );
        let claude_handoff =
            prepare_for_delivery_with(&plugins, "claude", &handoff_item, || ctx.clone());
        assert!(claude_handoff.text.starts_with("[团队交接包 | "));
        assert!(claude_handoff.text.contains("「后端主力」"));
        assert!(claude_handoff.text.contains("Flutter 网页版"));

        // 5. 无前言的纯用户消息：不重复转换。
        let plain_user = make_item("直接发简体服务器", QueueOrigin::User, QueuedOrigin::user());
        assert_eq!(
            prepare_for_delivery(&plugins, "claude", &plain_user).text,
            "直接发简体服务器"
        );

        // 6. 停用插件后立即生效：claude 成员也不再转换。
        plugins.set_enabled("lang-convert", false).unwrap();
        assert_eq!(
            prepare_for_delivery(&plugins, "claude", &rules_item).text,
            rules_text
        );
    }

    #[test]
    fn convert_queued_item_keeps_sections_aligned_after_traditional_conversion() {
        use crate::message_origin::{
            align_sections_utf16, PrefaceKind, QueuedOrigin, StoredSection, TapCodeKind,
        };
        use serde_json::json;

        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        let plugins_root = dir.path().join("plugins");
        let lang_dir = plugins_root.join("default/lang-convert");
        std::fs::create_dir_all(&lang_dir).unwrap();
        std::fs::write(
            lang_dir.join("plugin.json"),
            serde_json::to_vec(&json!({
                "id": "lang-convert",
                "name": "语言转换",
                "version": "1.0.0",
                "apiVersion": 2,
                "preinstalled": true,
                "defaultEnabled": false,
                "entry": "dist/main.js"
            }))
            .unwrap(),
        )
        .unwrap();
        let plugins = crate::plugins::Plugins::open(&data, &plugins_root).unwrap();
        plugins.set_enabled("lang-convert", true).unwrap();
        let settings = json!({
            "pair": "{\"from\":\"cn\",\"to\":\"tw\"}",
            "style": "everyday",
            "convertOnSend": "{\"claude\":true}"
        })
        .as_object()
        .unwrap()
        .clone();
        plugins.save_settings("lang-convert", &settings).unwrap();

        let utf16_slice = |text: &str, start: usize, end: usize| {
            let units: Vec<u16> = text.encode_utf16().collect();
            String::from_utf16(&units[start..end]).unwrap()
        };

        // 派工合并 rules + role：前言转为繁体（新标头受保护保持简体），dispatch 正文保持简体原样，三段精确对齐。
        let rules_sec = "【团队规则】\n- 提交前运行服务器测试。";
        let role_sec = "【角色说明】\n负责网络与后端软件接口。";
        let preface = format!("{rules_sec}\n\n{role_sec}\n\n以下是本次的消息：");
        let body = "[团队任务 T42] 请保持简体网络与软件描述";
        let item = Queued {
            id: "q-conv-sec".into(),
            text: format!("{preface}\n{body}"),
            at: 1,
            state: Delivery::Pending,
            origin: Some(QueueOrigin::Team {
                kind: TeamKind::Task,
            }),
            group: None,
            group_started: false,
            error: None,
            partial: false,
            team_notice: None,
            leader_route: None,
            delivery_origin: Some(QueuedOrigin::dispatch("assign").with_preface_and_sections(
                vec![PrefaceKind::Rules, PrefaceKind::Role],
                preface,
                body.into(),
                vec![
                    StoredSection {
                        kind: TapCodeKind::Rules,
                        text: rules_sec.into(),
                    },
                    StoredSection {
                        kind: TapCodeKind::Role,
                        text: role_sec.into(),
                    },
                ],
            )),
            progress_reminder: None,
        };
        let delivered = prepare_for_delivery(&plugins, "claude", &item);
        let origin = delivered.delivery_origin.as_ref().unwrap();
        let aligned = align_sections_utf16(
            origin.source,
            origin.sections.as_ref().unwrap(),
            &delivered.text,
        )
        .unwrap();
        assert_eq!(aligned.len(), 3);
        assert_eq!(aligned[0].kind, TapCodeKind::Rules);
        let s0 = utf16_slice(&delivered.text, aligned[0].start, aligned[0].end);
        assert!(s0.starts_with("【团队规则】"), "{s0}");
        assert!(s0.contains("伺服器測試"), "{s0}");
        assert_eq!(aligned[1].kind, TapCodeKind::Role);
        let s1 = utf16_slice(&delivered.text, aligned[1].start, aligned[1].end);
        assert!(s1.starts_with("【角色说明】"), "{s1}");
        assert!(s1.contains("網路") && s1.contains("軟體"), "{s1}");
        assert_eq!(aligned[2].kind, TapCodeKind::Dispatch);
        let s2 = utf16_slice(&delivered.text, aligned[2].start, aligned[2].end);
        assert_eq!(s2, body);
    }

    #[test]
    fn discard_withdrawn_clears_sent_slot_so_next_item_does_not_wait_for_pickup() {
        let mut queue = Queue::default();
        let first = queue.push("第一条", 1000).unwrap();
        let second = queue.push("第二条", 1001).unwrap();
        assert!(queue.next(CliState::Idle, 2000).is_none());
        let reserved = queue.next(CliState::Idle, 3000).unwrap();
        assert_eq!(reserved.id, first.id);

        // 第一條在寫入前被撤回：清掉 sent 占位後，第二條在 2 次 Idle（未滿 PICKUP_MS=8000）即可立刻送出。
        queue.discard_withdrawn(&first.id).unwrap();
        assert!(queue.next(CliState::Idle, 3100).is_none());
        let next = queue.next(CliState::Idle, 3200).unwrap();
        assert_eq!(next.id, second.id);
    }

    #[tokio::test]
    async fn fresh_session_wakes_on_push_and_tracks_first_work_cycle() {
        let wake = Arc::new(tokio::sync::Notify::new());
        let mut queue = Queue::fresh().with_wake(Arc::clone(&wake));
        assert!(!queue.has_worked());

        let notified = wake.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        let first = queue.push("首条提示", 100).unwrap();
        tokio::time::timeout(Duration::from_millis(100), notified)
            .await
            .expect("入列应立即唤醒队列");

        assert!(queue.next(CliState::Idle, 150).is_none());
        assert!(!queue.has_worked());
        assert_eq!(queue.idle, 1);

        let reserved = queue
            .next(CliState::Idle, 230)
            .expect("全新会话经快速复核第二次空闲即应送出首条消息");
        assert_eq!(reserved.id, first.id);
        assert!(queue.has_worked());
        queue.finish(&first.id, None).unwrap();

        let second = queue.push("第二条提示", 300).unwrap();
        assert!(queue.next(CliState::Busy, 400).is_none());
        assert!(queue.next(CliState::Idle, 1_400).is_none());
        let reserved_second = queue
            .next(CliState::Idle, 2_400)
            .expect("完成首轮后维持两次空闲确认");
        assert_eq!(reserved_second.id, second.id);
    }
}
