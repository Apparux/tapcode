//! 派工的寫入收據與原生接手證據。只讀增量紀錄，不驅動任務、佇列或通知。

use super::{replies, TeamTask};
use crate::{queue::Queued, sessions::SendFailure, storage::Store, transcript::Event};
use anyhow::{Context, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::Path;
use uuid::Uuid;

/// 超過寬鬆檔開始期限仍保留一段等待遲到紀錄的時間；再晚不持續反覆解析前文。
const PICKUP_WINDOW_MS: u64 = 10 * 60_000;

/// 對話的檔案身分與位元組位置。位置是寫入前的檔尾，半行不可當成新的完整事件。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Cursor {
    #[serde(with = "serde_file_id")]
    pub file: (u64, u128),
    pub offset: u64,
    pub len: u64,
    #[serde(default)]
    pub skip_first: bool,
    /// 只有明確檢查到預期檔案不存在，才可在它出現後從零建立檔案身分。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub absent_path: Option<std::path::PathBuf>,
    /// CLI 明確回報尚無對話時，只接受之後新對話的第一筆原生輸入。true 表示該筆已檢查但不相符。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_input_checked: Option<bool>,
}

/// 相容既有 SQLite JSON 的 `[dev, ino]` 二元陣列，並以 `[dev, lo, hi]` 無損序列化 Windows 128 位元 FileId（避開 serde_json 不支援 u128 的限制）。
mod serde_file_id {
    use serde::{
        de::{self, SeqAccess, Visitor},
        ser::SerializeSeq,
        Deserializer, Serializer,
    };
    use std::fmt;

    pub fn serialize<S>(value: &(u64, u128), serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let (dev, id) = *value;
        let lo = id as u64;
        let hi = (id >> 64) as u64;
        if hi == 0 {
            let mut seq = serializer.serialize_seq(Some(2))?;
            seq.serialize_element(&dev)?;
            seq.serialize_element(&lo)?;
            seq.end()
        } else {
            let mut seq = serializer.serialize_seq(Some(3))?;
            seq.serialize_element(&dev)?;
            seq.serialize_element(&lo)?;
            seq.serialize_element(&hi)?;
            seq.end()
        }
    }

    pub fn deserialize<'de, D>(deserializer: D) -> Result<(u64, u128), D::Error>
    where
        D: Deserializer<'de>,
    {
        struct FileIdVisitor;

        impl<'de> Visitor<'de> for FileIdVisitor {
            type Value = (u64, u128);

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a 2- or 3-element array of u64")
            }

            fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
            where
                A: SeqAccess<'de>,
            {
                let dev: u64 = seq
                    .next_element()?
                    .ok_or_else(|| de::Error::invalid_length(0, &self))?;
                let lo: u64 = seq
                    .next_element()?
                    .ok_or_else(|| de::Error::invalid_length(1, &self))?;
                let hi: u64 = seq.next_element()?.unwrap_or(0);
                if seq.next_element::<serde::de::IgnoredAny>()?.is_some() {
                    return Err(de::Error::invalid_length(4, &self));
                }
                Ok((dev, u128::from(lo) | (u128::from(hi) << 64)))
            }
        }

        deserializer.deserialize_seq(FileIdVisitor)
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Summary {
    attempt_id: String,
    parent_attempt_id: Option<String>,
    session_id: String,
    conversation_id: Option<String>,
    queue_id: String,
    kind: String,
    queued_at: u64,
    write_started_at: Option<u64>,
    write_finished_at: Option<u64>,
    written_at: Option<u64>,
    write_state: String,
    before_cursor: Option<u64>,
    pickup_state: &'static str,
    pickup_observation_ends_at: Option<u64>,
    confirmed_at: Option<u64>,
    event_at: Option<u64>,
    event_key: Option<String>,
    corroborated: bool,
}

pub(crate) fn digest(text: &str) -> String {
    let text = comparable(text);
    let mut hash = Sha256::new();
    for word in text.split_whitespace() {
        let word: String = word.chars().filter(|&c| !invisible(c)).collect();
        if word.is_empty() {
            continue;
        }
        hash.update(word.as_bytes());
        hash.update([0]);
    }
    format!("{:x}", hash.finalize())
}

/// 摘要與寬鬆摘要共用的前處理：拿掉上傳圖片路徑、括號貼上標記與物件替代字元。
fn comparable(text: &str) -> String {
    let text = crate::uploads::strip_images(text)
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace('\u{FFFC}', "");
    // Claude Code 2.1.321+ 寫入貼上紀錄時對 `<pasted_content>` 與原文 `<\pasted_content>` 均寫成 `<\pasted_content>`；
    // 兩端同步正規化該標籤反斜線，避免含該字樣的派工確認停在 unconfirmed。
    crate::transcript::unescape_pasted_content_tag(&text).into_owned()
}

/// 看不見的字元：控制字元、格式字元（零寬空格、方向控制、軟連字號…）、字形選擇符、標籤字元、私用區與幾個空白狀的填充字。
/// Claude Code 2.1.347 收到貼上時會悄悄刪掉其中大部分（只在 emoji 裡保留 ZWJ 與 VS16），紀錄裡的文字就與送出時不同；
/// 比對時兩端一律拿掉，CLI 刪多刪少都對得上。空白（含 U+0085、U+2028、U+2029：CLI 改成換行）照空白處理。
pub(crate) fn invisible(c: char) -> bool {
    if c.is_whitespace() {
        return false;
    }
    matches!(c as u32,
        0x00..=0x1F | 0x7F..=0x9F
        | 0xAD | 0x34F | 0x61C | 0x115F..=0x1160 | 0x17B4..=0x17B5 | 0x180B..=0x180F
        | 0x600..=0x605 | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2
        | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x206F
        | 0x2800 | 0x3164 | 0xFE00..=0xFE0F | 0xFEFF | 0xFFA0 | 0xFFF0..=0xFFFB
        | 0xE000..=0xF8FF
        | 0x110BD | 0x110CD | 0x1107F | 0x13430..=0x1343F | 0x16FE4 | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A
        | 0xE0000..=0xE0FFF | 0xF0000..=0x10FFFF
    )
}

/// 寬鬆比對的字數下限：只剩幾個字（「好」「👍」）時太容易撞上別則，只用一般摘要。
const LOOSE_MIN_CHARS: usize = 12;

/// 寬鬆摘要：只留文字與數字（全形英數字折成半形、轉小寫），其餘的空白、標點、符號、emoji 與看不見的字元都不算。
/// CLI 改寫標點或跳脫、刪掉或改寫看不見的字元時，一般摘要對不上，這個仍對得上；字數太少時回 None。
pub(crate) fn loose_digest(text: &str) -> Option<String> {
    let text = comparable(text);
    let mut kept = String::with_capacity(text.len());
    let mut count = 0usize;
    for c in text.chars() {
        let c = match c as u32 {
            0xFF01..=0xFF5E => char::from_u32(c as u32 - 0xFEE0).unwrap_or(c),
            _ => c,
        };
        if !c.is_alphanumeric() {
            continue;
        }
        kept.extend(c.to_lowercase());
        count += 1;
    }
    if count < LOOSE_MIN_CHARS {
        return None;
    }
    let mut hash = Sha256::new();
    hash.update(kept.as_bytes());
    Some(format!("{:x}", hash.finalize()))
}

fn insert(
    db: &Connection,
    team: &str,
    task: &str,
    session: &str,
    item: &Queued,
    kind: &str,
    conversation: Option<&str>,
) -> Result<String> {
    let id = Uuid::new_v4().to_string();
    db.execute(
        "INSERT INTO team_task_attempts (id,team_id,task_id,session_id,queue_id,parent_attempt_id,
          kind,digest,queued_at,conversation_id)
         VALUES (?1,?2,?3,?4,?5,(SELECT id FROM team_task_attempts WHERE team_id=?2 AND task_id=?3 ORDER BY rowid DESC LIMIT 1),?6,?7,?8,?9)",
        params![id,team,task,session,item.id,kind,digest(&item.text),item.at,conversation],
    )?;
    Ok(id)
}

pub(super) fn enqueue(
    db: &Connection,
    task: &TeamTask,
    item: &Queued,
    kind: &str,
    conversation: Option<&str>,
    body: &str,
) -> Result<()> {
    let attempt = insert(
        db,
        &task.team_id,
        &task.id,
        task.assignee_session_id
            .as_deref()
            .context("任务未指定成员")?,
        item,
        kind,
        conversation,
    )?;
    db.execute(
        "UPDATE team_task_attempts SET body=?2 WHERE id=?1",
        params![attempt, body],
    )?;
    Ok(())
}

/// 只認資料庫登記的正文 queueId。舊佇列可能沒有 attempt，首次寫入時補登記，不為舊的 running 任務捏造證據。
fn pending_task(
    db: &Connection,
    session: &str,
    queue: &str,
) -> rusqlite::Result<Option<(String, String)>> {
    db.query_row(
        "SELECT team_id,id FROM team_tasks WHERE queue_id=?1 AND assignee_session_id=?2 AND (status='pending' OR (status='running' AND EXISTS(SELECT 1 FROM team_task_attempts a WHERE a.queue_id=?1 AND a.kind='resume')))",
        params![queue,session], |row| Ok((row.get(0)?,row.get(1)?)),
    ).optional()
}

pub(crate) fn retry_queue(db: &Connection, session: &str, item: &Queued, at: u64) -> Result<()> {
    if let Some((team, task)) = pending_task(db, session, &item.id)? {
        let mut retry = item.clone();
        retry.at = at;
        let attempt = insert(db, &team, &task, session, &retry, "queueRetry", None)?;
        db.execute("UPDATE team_task_attempts SET body=(SELECT parent.body FROM team_task_attempts parent WHERE parent.id=team_task_attempts.parent_attempt_id) WHERE id=?1",[attempt])?;
    }
    Ok(())
}

pub(crate) fn begin(
    sessions: &crate::sessions::Manager,
    store: &Store,
    runtime: &crate::sessions::Runtime,
    session: &str,
    item: &Queued,
) -> Result<Option<String>> {
    if pending_task(&store.0.lock().unwrap(), session, &item.id)?.is_none() {
        return Ok(None);
    }
    let (conversation, baseline) = replies::before_write(sessions, store, runtime);
    start_write(
        store,
        session,
        item,
        conversation.as_deref(),
        baseline,
        super::now(),
    )
}

fn start_write(
    store: &Store,
    session: &str,
    item: &Queued,
    conversation: Option<&str>,
    baseline: Option<Cursor>,
    at: u64,
) -> Result<Option<String>> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let Some((team, task)) = pending_task(&tx, session, &item.id)? else {
        return Ok(None);
    };
    let current = tx.query_row(
        "SELECT id, queue_id, write_state FROM team_task_attempts WHERE team_id=?1 AND task_id=?2 ORDER BY rowid DESC LIMIT 1",
        params![team,task], |row| Ok((row.get::<_,String>(0)?,row.get::<_,String>(1)?,row.get::<_,String>(2)?)),
    ).optional()?;
    let attempt = match current {
        Some((id, queue, state)) if queue == item.id && state == "queued" => id,
        _ => insert(&tx, &team, &task, session, item, "delivery", conversation)?,
    };
    let baseline = baseline
        .map(|cursor| serde_json::to_string(&cursor))
        .transpose()?;
    tx.execute(
        "UPDATE team_task_attempts SET session_id=?2, conversation_id=?3, baseline=?4,
        checkpoint=?4,write_started_at=?5,write_state='writing',digest=?6 WHERE id=?1",
        params![
            attempt,
            session,
            conversation,
            baseline,
            at,
            digest(&item.text)
        ],
    )?;
    tx.commit()?;
    Ok(Some(attempt))
}

pub(crate) fn finish(
    db: &Connection,
    attempt: &str,
    at: u64,
    failure: Option<&SendFailure>,
) -> Result<()> {
    let state = match failure {
        None => "written",
        Some(failure) if failure.partial => "partial",
        Some(_) => "failed",
    };
    db.execute(
        "UPDATE team_task_attempts SET write_state=?2,write_finished_at=?3,
        written_at=CASE WHEN ?2='written' THEN ?3 END WHERE id=?1 AND write_state='writing'",
        params![attempt, state, at],
    )?;
    Ok(())
}

pub(crate) fn rejected(store: &Store, session: &str, item: &Queued, at: u64) -> Result<()> {
    let db = store.0.lock().unwrap();
    let Some((team, task)) = pending_task(&db, session, &item.id)? else {
        return Ok(());
    };
    db.execute("UPDATE team_task_attempts SET write_state='failed',write_finished_at=?4
        WHERE id=(SELECT id FROM team_task_attempts WHERE team_id=?1 AND task_id=?2 ORDER BY rowid DESC LIMIT 1)
        AND queue_id=?3 AND write_state='queued'", params![team,task,item.id,at])?;
    Ok(())
}

pub(super) fn replace_session(
    db: &Connection,
    team: &str,
    previous: &str,
    next: &str,
    conversation: Option<&str>,
) -> Result<()> {
    db.execute("UPDATE team_task_attempts SET session_id=?3,conversation_id=CASE WHEN write_state='queued' THEN ?4 ELSE conversation_id END
        WHERE team_id=?1 AND session_id=?2 AND (write_state='queued' OR
           (write_state IN ('written','interrupted') AND conversation_id=?4))", params![team,previous,next,conversation])?;
    Ok(())
}

pub(super) fn recover(store: &Store) -> Result<()> {
    // 程序可能在送出回車後、寫回收據前中斷；僅記不確定，不把它當成未寫入或要求重送。
    store.0.lock().unwrap().execute(
        "UPDATE team_task_attempts SET write_state='interrupted' WHERE write_state='writing'",
        [],
    )?;
    Ok(())
}

pub(super) fn status(
    store: &Store,
    team: &str,
    tasks: &[TeamTask],
) -> Result<Vec<serde_json::Value>> {
    let db = store.0.lock().unwrap();
    let mut latest = db.prepare("SELECT id,parent_attempt_id,session_id,conversation_id,queue_id,kind,
        queued_at,write_started_at,write_finished_at,written_at,write_state,baseline,confirmed_at,event_at,event_key,corroborated
        FROM team_task_attempts WHERE team_id=?1 AND task_id=?2 ORDER BY rowid DESC LIMIT 1")?;
    tasks
        .iter()
        .map(|task| {
            let row = latest
                .query_row(params![team, task.id], |row| {
                    let baseline = row
                        .get::<_, Option<String>>(11)?
                        .and_then(|raw| serde_json::from_str::<Cursor>(&raw).ok());
                    let confirmed_at: Option<u64> = row.get(12)?;
                    let started: Option<u64> = row.get(7)?;
                    Ok(Summary {
                        attempt_id: row.get(0)?,
                        parent_attempt_id: row.get(1)?,
                        session_id: row.get(2)?,
                        conversation_id: row.get(3)?,
                        queue_id: row.get(4)?,
                        kind: row.get(5)?,
                        queued_at: row.get(6)?,
                        write_started_at: started,
                        write_finished_at: row.get(8)?,
                        written_at: row.get(9)?,
                        write_state: row.get(10)?,
                        before_cursor: baseline.map(|c| c.offset),
                        pickup_state: if confirmed_at.is_some() {
                            "confirmed"
                        } else {
                            "unconfirmed"
                        },
                        pickup_observation_ends_at: started
                            .map(|at| at.saturating_add(PICKUP_WINDOW_MS)),
                        confirmed_at,
                        event_at: row.get(13)?,
                        event_key: row.get(14)?,
                        corroborated: row.get(15)?,
                    })
                })
                .optional()?;
            let mut json = serde_json::to_value(task)?;
            if let Some(row) = row {
                json["attempt"] = serde_json::to_value(row)?;
            }
            Ok(json)
        })
        .collect()
}

struct Pending {
    id: String,
    digest: String,
    started: u64,
    cursor: Option<Cursor>,
    anchored: bool,
    steer: bool,
    user: Option<(String, u64)>,
}

pub(super) struct Evidence {
    pub(super) key: String,
    pub(super) at: u64,
    corroborated: bool,
}

fn match_evidence(
    events: &[(u64, Event)],
    wanted: &str,
    started: u64,
    anchored: bool,
    steer: bool,
) -> Option<Evidence> {
    let mut found: Option<Evidence> = None;
    let mut same_turn = false;
    for (offset, event) in events {
        match event {
            Event::User { uuid, at, text, .. } | Event::Queued { uuid, at, text, .. }
                if steer || matches!(event, Event::User { .. }) =>
            {
                same_turn = false;
                // 有寫前游標才知道這一行是在寫後新增；整秒紀錄可與開始時間落在同一秒。
                let Some(at) = at.filter(|at| {
                    let earliest = if anchored && at % 1_000 == 0 {
                        started / 1_000 * 1_000
                    } else {
                        started
                    };
                    *at >= earliest
                }) else {
                    continue;
                };
                if !crate::message_origin::text_matches_digest(text, wanted) {
                    continue;
                }
                let key = uuid
                    .as_deref()
                    .filter(|key| !key.is_empty())
                    .map(|key| format!("user:{key}"))
                    .unwrap_or_else(|| format!("user:{at}:{offset}"));
                if let Some(old) = &found {
                    if old.key != key || old.at != at {
                        return None;
                    }
                    continue;
                }
                found = Some(Evidence {
                    key,
                    at,
                    corroborated: false,
                });
                same_turn = true;
            }
            Event::Queued { .. } | Event::Turn { .. } | Event::Command { .. } => same_turn = false,
            Event::Assistant { at: Some(at), .. } | Event::Tool { at: Some(at), .. }
                if same_turn =>
            {
                if let Some(found) = &mut found {
                    found.corroborated |= *at >= found.at;
                }
            }
            _ => {}
        }
    }
    found
}

/// 沒有對話時不猜一個既有檔案的尾端。只檢查新紀錄的第一筆真實輸入，並拒絕寫入前的時間。
pub(super) fn cursor_evidence(
    cursor: &mut Cursor,
    reset: bool,
    events: &[(u64, Event)],
    digest: &str,
    started: u64,
    anchored: bool,
    steer: bool,
) -> Option<Evidence> {
    match cursor.first_input_checked {
        Some(true) => None,
        Some(false) => {
            if reset {
                cursor.first_input_checked = Some(true);
                return None;
            }
            let index = events
                .iter()
                .position(|(_, event)| matches!(event, Event::User { .. }))?;
            cursor.first_input_checked = Some(true);
            let found = match_evidence(&events[index..=index], digest, started, true, false);
            if found.is_some() {
                cursor.first_input_checked = None;
            }
            found
        }
        None => match_evidence(events, digest, started, anchored, steer),
    }
}

/// 掃描目前版本、本次寫入已完成且尚未確認的派工。檔案與資料庫分開讀，保存前再核對版本、會話及狀態。
pub(super) fn observe(
    store: &Store,
    session: &str,
    conversation: &str,
    path: &Path,
    at: u64,
    parser: impl Fn() -> Box<dyn crate::transcript::LineParser>,
) -> Result<bool> {
    let rows = {
        let db = store.0.lock().unwrap();
        let mut stmt = db.prepare_cached("SELECT a.id,a.digest,a.write_started_at,a.checkpoint,a.baseline IS NOT NULL,a.event_key,a.event_at,a.kind='steer' FROM team_task_attempts a
            JOIN team_tasks t ON t.id=a.task_id AND t.team_id=a.team_id AND t.queue_id=a.queue_id AND t.assignee_session_id=a.session_id
            WHERE a.session_id=?1 AND (a.conversation_id IS NULL OR a.conversation_id=?2)
            AND a.write_state IN ('written','interrupted')
            AND ((a.confirmed_at IS NULL AND a.write_started_at>=?3) OR EXISTS(SELECT 1 FROM team_watchdog_work WHERE attempt_id=a.id AND (turn_open=1 OR inherits_input=1)))
            AND t.status IN ('pending','running','waiting_approval','blocked')
            AND a.id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)")?;
        let rows = stmt
            .query_map(
                params![session, conversation, at.saturating_sub(PICKUP_WINDOW_MS)],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get::<_, Option<String>>(3)?,
                        row.get::<_, bool>(4)?,
                        row.get::<_, Option<String>>(5)?
                            .zip(row.get::<_, Option<u64>>(6)?),
                        row.get::<_, bool>(7)?,
                    ))
                },
            )?
            .collect::<rusqlite::Result<
                Vec<(
                    String,
                    String,
                    u64,
                    Option<String>,
                    bool,
                    Option<(String, u64)>,
                    bool,
                )>,
            >>()?;
        rows.into_iter()
            .map(|(id, digest, started, cursor, anchored, user, steer)| {
                Ok(Pending {
                    id,
                    digest,
                    started,
                    cursor: cursor.as_deref().map(serde_json::from_str).transpose()?,
                    anchored,
                    steer,
                    user,
                })
            })
            .collect::<Result<Vec<_>>>()?
    };
    let mut changed = false;
    for pending in rows {
        let Some((mut cursor, reset, events)) =
            replies::pickup_page(path, pending.cursor.clone(), &parser)?
        else {
            continue;
        };
        let evidence = if pending.user.is_none() {
            cursor_evidence(
                &mut cursor,
                reset,
                &events,
                &pending.digest,
                pending.started,
                pending.anchored,
                pending.steer,
            )
        } else {
            None
        };
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        let evidence = if let Some(evidence) = evidence {
            // 整秒事件可能出現在該秒內任何一刻。同秒也有相同正文的寫入就保留未確認。
            let latest = if evidence.at % 1_000 == 0 {
                evidence.at.saturating_add(999)
            } else {
                evidence.at
            };
            // 相同正文曾送進這個會話而又沒有可區分的收據時，不能把新事件猜給某一張任務。
            let ambiguous: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM team_task_attempts other
                WHERE other.id!=?1 AND other.session_id=?2 AND other.digest=?3
                AND (other.conversation_id IS NULL OR other.conversation_id=?4)
                AND other.write_started_at<=?5 AND (other.event_key=?6 OR
                (other.confirmed_at IS NULL AND other.write_state IN ('writing','written','partial','interrupted'))))",
                params![pending.id,session,pending.digest,conversation,latest,evidence.key], |row|row.get(0))?;
            (!ambiguous).then_some(evidence)
        } else {
            None
        };
        let saved = tx.execute("UPDATE team_task_attempts SET checkpoint=?2,conversation_id=?3,
            confirmed_at=COALESCE(confirmed_at,?4),event_at=COALESCE(event_at,?5),event_key=COALESCE(event_key,?6),
            corroborated=MAX(corroborated,?7)
            WHERE id=?1 AND checkpoint IS ?8 AND write_state IN ('written','interrupted')
            AND EXISTS(SELECT 1 FROM team_tasks t WHERE t.id=team_task_attempts.task_id AND t.team_id=team_task_attempts.team_id
              AND t.queue_id=team_task_attempts.queue_id AND t.assignee_session_id=team_task_attempts.session_id
              AND t.status IN ('pending','running','waiting_approval','blocked')
              AND team_task_attempts.id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1))",
            params![pending.id,serde_json::to_string(&cursor)?,conversation,evidence.as_ref().map(|_|at),
                evidence.as_ref().map(|e|e.at),evidence.as_ref().map(|e|e.key.as_str()),evidence.as_ref().is_some_and(|e|e.corroborated),
                pending.cursor.map(|cursor|serde_json::to_string(&cursor)).transpose()?])?;
        if saved > 0 {
            let user = evidence
                .as_ref()
                .map(|e| (e.key.as_str(), e.at))
                .or(pending.user.as_ref().map(|(key, at)| (key.as_str(), *at)));
            if let Some((key, user_at)) = user {
                super::watchdog::native_progress(
                    &tx,
                    &pending.id,
                    key,
                    user_at,
                    evidence.is_some(),
                    reset,
                    &events,
                )?;
            }
        }
        tx.commit()?;
        changed |= saved > 0 && evidence.is_some();
    }
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{queue::Delivery, transcript::LineParser};
    use serde_json::{json, Value};
    use std::{fs, io::Write};

    #[test]
    fn cursor_file_id_roundtrips_64bit_legacy_and_128bit_windows_ids() {
        let legacy = Cursor {
            file: (42, 99),
            offset: 10,
            len: 10,
            skip_first: false,
            absent_path: None,
            first_input_checked: None,
        };
        let raw_legacy = serde_json::to_string(&legacy).unwrap();
        assert!(raw_legacy.contains(r#""file":[42,99]"#), "{raw_legacy}");
        assert_eq!(serde_json::from_str::<Cursor>(&raw_legacy).unwrap(), legacy);

        let high_id = (123_u128 << 64) | 456_u128;
        let win = Cursor {
            file: (7, high_id),
            ..legacy
        };
        let raw_win = serde_json::to_string(&win).unwrap();
        assert!(raw_win.contains(r#""file":[7,456,123]"#), "{raw_win}");
        assert_eq!(serde_json::from_str::<Cursor>(&raw_win).unwrap(), win);
    }

    #[test]
    fn an_unbound_conversation_uses_only_the_first_dated_native_input() {
        let first = Cursor {
            file: (1, 2),
            offset: 1,
            len: 1,
            skip_first: false,
            absent_path: None,
            first_input_checked: Some(false),
        };
        let user = |at, text: &str| {
            (
                0,
                Event::User {
                    uuid: None,
                    at: Some(at),
                    text: text.into(),
                    images: None,
                    origin: None,
                },
            )
        };
        let hash = digest("assigned");
        assert!(cursor_evidence(
            &mut first.clone(),
            false,
            &[user(4_000, "assigned")],
            &hash,
            4_900,
            true,
            false
        )
        .is_some());
        let mut old = first;
        assert!(cursor_evidence(
            &mut old,
            false,
            &[user(3_000, "assigned"), user(4_000, "assigned")],
            &hash,
            4_900,
            true,
            false
        )
        .is_none());
        assert_eq!(old.first_input_checked, Some(true));
        assert!(cursor_evidence(
            &mut old,
            false,
            &[user(5_000, "assigned")],
            &hash,
            4_900,
            true,
            false
        )
        .is_none());
    }

    struct FakeRecord;
    impl LineParser for FakeRecord {
        fn prime_bytes(&self) -> u64 {
            1024
        }

        fn parse_line(&mut self, line: &[u8], events: &mut Vec<Event>) {
            let Ok(row) = serde_json::from_slice::<Value>(line) else {
                return;
            };
            let uuid = row["id"].as_str().map(str::to_owned);
            let at = row["at"].as_u64();
            let text = row["text"].as_str().unwrap_or_default().to_owned();
            events.push(match row["kind"].as_str() {
                Some("user") => Event::User {
                    uuid,
                    at,
                    text,
                    images: None,
                    origin: None,
                },
                Some("queued") => Event::Queued {
                    uuid,
                    at,
                    text,
                    images: None,
                    origin: None,
                },
                _ => Event::Assistant {
                    uuid,
                    at,
                    text,
                    cwd: None,
                    model: None,
                    fast: false,
                    phase: None,
                },
            });
        }
    }

    fn scan(store: &Store, session: &str, log: &Path) -> bool {
        observe(store, session, "conversation", log, 999, || {
            Box::new(FakeRecord)
        })
        .unwrap()
    }

    fn append(path: &Path, row: Value) {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        writeln!(file, "{row}").unwrap();
    }

    fn user(id: &str, at: u64, text: &str) -> Value {
        json!({"kind":"user", "id":id,"at":at,"text":text})
    }

    fn create(
        store: &Store,
        team: &str,
        task: &str,
        session: &str,
        text: &str,
    ) -> (TeamTask, Queued) {
        let task = super::super::tests::task(team, task, session, "pending");
        let item = Queued {
            id: format!("queue-{}", task.id),
            text: text.into(),
            at: 5,
            state: Delivery::Pending,
            error: None,
            partial: false,
            origin: Some(crate::queue::QueueOrigin::Team {
                kind: crate::queue::TeamKind::Task,
            }),
            team_notice: None,
            leader_route: None,
            delivery_origin: None,
            progress_reminder: None,
            group: None,
            group_started: false,
        };
        let db = store.0.lock().unwrap();
        super::super::write_task(&db, &task, Some(&item.id)).unwrap();
        enqueue(&db, &task, &item, "assign", None, text).unwrap();
        (task, item)
    }

    fn summary(store: &Store, task: &TeamTask) -> Value {
        status(store, &task.team_id, std::slice::from_ref(task))
            .unwrap()
            .remove(0)["attempt"]
            .clone()
    }

    fn begin_at(store: &Store, session: &str, item: &Queued, at: u64, path: &Path) -> String {
        start_write(
            store,
            session,
            item,
            Some("conversation"),
            replies::eof_cursor(path).ok(),
            at,
        )
        .unwrap()
        .unwrap()
    }

    #[test]
    fn task_attempt_table_is_added_without_inventing_old_pickup_evidence() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let legacy = super::super::tests::task("team", "legacy", "session", "running");
        {
            let db = store.0.lock().unwrap();
            super::super::write_task(&db, &legacy, None).unwrap();
            db.execute("DROP TABLE team_task_attempts", []).unwrap();
        }
        drop(store);
        let reopened = Store::open(dir.path()).unwrap();
        let rows = status(&reopened, "team", &[legacy]).unwrap();
        assert_eq!(rows[0]["status"], "running");
        assert!(rows[0].get("attempt").is_none());
        let (task, _) = create(&reopened, "team", "new", "session", "新任务");
        assert_eq!(summary(&reopened, &task)["writeState"], "queued");
    }

    #[test]
    fn task_attempt_incomplete_writes_and_fast_user_survive_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("transcript.jsonl");
        let (task, item) = create(&store, "team", "task", "session", "执行任务");
        assert_eq!(summary(&store, &task)["writeState"], "queued");
        // 同一毫秒留下舊事件，時間條件本身擋不住，必須從寫入前的游標開始。
        append(&log, user("already-there", 40, &item.text));
        let attempt = begin_at(&store, "session", &item, 40, &log);
        assert_eq!(
            summary(&store, &task)["beforeCursor"],
            fs::metadata(&log).unwrap().len()
        );
        append(&log, user("fast", 41, &item.text));
        append(&log, json!({"id":"a", "at":42,"text":"开始处理"}));
        assert!(!scan(&store, "session", &log)); // 寫入收據還沒完成。
        super::super::task_write_delivered(&store, "session", &item.id, Some(&attempt), 50)
            .unwrap();
        drop(store);
        let store = Store::open(dir.path()).unwrap();
        recover(&store).unwrap();
        assert!(scan(&store, "session", &log));
        let saved = summary(&store, &task);
        assert_eq!(saved["eventKey"], "user:fast");
        assert_eq!(saved["eventAt"], 41);
        assert_eq!(saved["writtenAt"], 50);
        assert_eq!(saved["pickupState"], "confirmed");
        assert_eq!(saved["corroborated"], true);
        assert!(!scan(&store, "session", &log));

        for (name, failure) in [
            ("zero", Some(false)),
            ("partial", Some(true)),
            ("restart", None),
        ] {
            let (task, item) = create(&store, "team", name, "other", name);
            let attempt = begin_at(&store, "other", &item, 100, &log);
            if let Some(partial) = failure {
                finish(
                    &store.0.lock().unwrap(),
                    &attempt,
                    101,
                    Some(&SendFailure {
                        reason: "test".into(),
                        partial,
                    }),
                )
                .unwrap();
            } else {
                recover(&store).unwrap();
            }
            let summary = summary(&store, &task);
            assert_eq!(
                summary["writeState"],
                match failure {
                    Some(false) => "failed",
                    Some(true) => "partial",
                    None => "interrupted",
                }
            );
            assert_eq!(summary["pickupState"], "unconfirmed");
            assert!(summary["writtenAt"].is_null());
        }
    }

    #[test]
    fn task_attempt_late_old_and_duplicate_events_are_not_cross_attributed() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("transcript.jsonl");
        let other_log = dir.path().join("other.jsonl");
        let text = "[团队任务 T01] 同一标题";
        let (first, q1) = create(&store, "one", "first", "session", text);
        let (other, q2) = create(&store, "two", "other", "different-session", text);
        let (next, q3) = create(&store, "one", "next", "session", "[团队任务 T02] 同一标题");
        for (session, item, at, path) in [
            ("session", &q1, 30, &log),
            ("different-session", &q2, 31, &other_log),
            ("session", &q3, 32, &log),
        ] {
            let id = begin_at(&store, session, item, at, path);
            super::super::task_write_delivered(&store, session, &item.id, Some(&id), at + 1)
                .unwrap();
        }
        append(&log, user("late-old", 29, text));
        append(
            &log,
            json!({"kind":"queued","id":"queued","at":34,"text":text}),
        );
        append(&log, json!({"kind":"user","id":"no-time","text":text}));
        append(
            &log,
            json!({"id":"unrelated-tool-output","at":35,"text":text}),
        );
        assert!(!scan(&store, "session", &log));
        assert!(!scan(&store, "different-session", &other_log));
        append(&other_log, user("other-team", 35, text));
        assert!(scan(&store, "different-session", &other_log));
        assert_eq!(summary(&store, &first)["pickupState"], "unconfirmed");
        append(&log, user("next", 36, &q3.text));
        append(&log, user("next", 36, &q3.text));
        assert!(scan(&store, "session", &log));
        assert_eq!(summary(&store, &first)["pickupState"], "unconfirmed");
        assert_eq!(summary(&store, &other)["eventKey"], "user:other-team");
        assert_eq!(summary(&store, &next)["eventKey"], "user:next");
        append(&log, user("delayed-first", 34, text));
        assert!(scan(&store, "session", &log));
        assert_eq!(summary(&store, &first)["eventKey"], "user:delayed-first");
        assert!(!scan(&store, "session", &log));
    }

    #[test]
    fn task_attempt_accepts_the_first_same_second_user_in_a_new_record() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("new.jsonl");
        let (task, item) = create(&store, "team", "task", "session", "开始任务");
        let id = begin_at(&store, "session", &item, 2_450, &log);
        assert!(!log.exists());
        assert_eq!(summary(&store, &task)["beforeCursor"], 0);
        finish(&store.0.lock().unwrap(), &id, 2_600, None).unwrap();

        let unrelated = dir.path().join("unrelated.jsonl");
        append(&unrelated, user("other-file", 2_000, &item.text));
        assert!(!scan(&store, "session", &unrelated));
        append(&log, user("first-line", 2_000, &item.text));
        assert!(scan(&store, "session", &log));
        assert_eq!(summary(&store, &task)["eventKey"], "user:first-line");
    }

    #[test]
    fn task_attempt_uses_subsecond_cursor_and_keeps_fallback_key_after_priming() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("events.jsonl");
        let (task, item) = create(&store, "team", "task", "session", "正文");
        append(&log, user("on-disk-before-write", 2_000, &item.text));
        let id = begin_at(&store, "session", &item, 2_450, &log);
        finish(&store.0.lock().unwrap(), &id, 2_700, None).unwrap();
        append(&log, user("previous-second", 1_000, &item.text));
        append(&log, user("previous-millisecond", 2_449, &item.text));
        assert!(!scan(&store, "session", &log));
        let offset = fs::metadata(&log).unwrap().len();
        append(&log, json!({"kind":"user","at":2_000,"text":item.text}));
        assert!(scan(&store, "session", &log));
        assert_eq!(
            summary(&store, &task)["eventKey"],
            format!("user:2000:{offset}")
        );
    }

    #[test]
    fn watchdog_accepts_a_matching_native_injection_only_for_steering() {
        let event = [(
            8,
            Event::Queued {
                uuid: Some("injected".into()),
                at: Some(55),
                text: "改变方向".into(),
                images: None,
                origin: None,
            },
        )];
        let wanted = digest("改变方向");
        assert!(match_evidence(&event, &wanted, 50, true, false).is_none());
        assert_eq!(
            match_evidence(&event, &wanted, 50, true, true).unwrap().key,
            "user:injected"
        );
    }

    #[test]
    fn task_attempt_same_second_candidates_are_ambiguous_and_observation_has_a_limit() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("events.jsonl");
        fs::write(&log, "").unwrap();
        let (a, q1) = create(&store, "one", "T01-a", "session", "相同任务");
        let (b, q2) = create(&store, "two", "T01-b", "session", "相同任务");
        for (item, at) in [(&q1, 2_310), (&q2, 2_745)] {
            let id = begin_at(&store, "session", item, at, &log);
            finish(&store.0.lock().unwrap(), &id, at + 100, None).unwrap();
        }
        append(&log, user("ambiguous", 2_000, &q1.text));
        assert!(!scan(&store, "session", &log));
        for task in [a, b] {
            assert_eq!(summary(&store, &task)["pickupState"], "unconfirmed");
        }
        append(&log, user("already-outside-window", 2_900, &q1.text));
        assert!(!observe(
            &store,
            "session",
            "conversation",
            &log,
            2_746 + PICKUP_WINDOW_MS,
            || panic!("should not parse expired attempts")
        )
        .unwrap());
    }

    #[test]
    fn task_attempt_ambiguous_replay_and_superseded_version_stay_unconfirmed() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let log = dir.path().join("transcript.jsonl");
        let (task, item) = create(&store, "team", "task", "session", "要求");
        let original = begin_at(&store, "session", &item, 10, &log);
        finish(&store.0.lock().unwrap(), &original, 11, None).unwrap();
        {
            let db = store.0.lock().unwrap();
            retry_queue(&db, "session", &item, 12).unwrap();
        }
        let retry = begin_at(&store, "session", &item, 13, &log);
        assert_ne!(original, retry);
        finish(&store.0.lock().unwrap(), &retry, 14, None).unwrap();
        append(&log, user("ambiguous", 15, &item.text));
        assert!(!scan(&store, "session", &log));
        let summary = summary(&store, &task);
        assert_eq!(summary["parentAttemptId"], original);
        assert_eq!(summary["pickupState"], "unconfirmed");
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET status='cancelled',queue_id=NULL WHERE id=?1",
                [task.id],
            )
            .unwrap();
        append(&log, user("after-cancel", 18, &item.text));
        assert!(!scan(&store, "session", &log));
    }

    #[test]
    fn digest_ignores_invisible_characters_and_keeps_plain_text_unchanged() {
        // 沒有看不見的字元時與原本的摘要相同（升級前寫入的待配對記錄照樣對得上）。
        let mut hash = Sha256::new();
        for word in ["送出", "之后", "P0"] {
            hash.update(word.as_bytes());
            hash.update([0]);
        }
        assert_eq!(digest("送出 之后\nP0"), format!("{:x}", hash.finalize()));
        // CLI 刪掉零寬空格、字形選擇符、軟連字號、方向控制、標籤字元與控制字元；兩端一律不算。
        assert_eq!(
            digest("A\u{200B}B C\u{FE0F}D E\u{00AD}F \u{202E}G H\u{E0041}I J\u{0007}K \u{FEFF}"),
            digest("AB CD EF G HI JK")
        );
        // emoji 裡的 ZWJ 與 VS16 CLI 會留著，兩端都拿掉也一樣相等。
        assert_eq!(digest("👨\u{200D}💻 ❤\u{FE0F}"), digest("👨💻 ❤"));
        // U+2028、U+2029、U+0085 被 CLI 改成換行：照空白處理，不把前後兩個字黏在一起。
        assert_eq!(digest("A\u{2028}B\u{0085}C"), digest("A\nB\nC"));
        assert_ne!(digest("A\u{2028}B"), digest("AB"));
    }

    #[test]
    fn loose_digest_only_counts_letters_and_digits() {
        let wanted =
            loose_digest("请检查共享文件夹：推送前列出将提交的文件（新增、修改）").unwrap();
        assert_eq!(
            loose_digest("请检查共享文件夹: 推送前列出将提交的文件(新增,修改)").as_deref(),
            Some(wanted.as_str())
        );
        // 全形英數字折成半形、不分大小寫。
        assert_eq!(
            loose_digest("Ｒｅｐｌｉｃａｓ ensure 1234567"),
            loose_digest("replicas.ENSURE() 1234567")
        );
        // 字數太少不給寬鬆摘要。
        assert_eq!(loose_digest("好的！👍"), None);
    }

    #[test]
    fn digest_matches_when_task_prompt_contains_literal_escaped_pasted_content_tag() {
        // Claude Code 2.1.321+ 對原文中的 <pasted_content> 與 <\pasted_content> 寫出相同的 <\pasted_content>，
        // 解析器還原後成為 <pasted_content>；digest 同步正規化可確保含該字樣的派工仍能確認接手。
        let sent_with_escape =
            "请检查 <\\pasted_content> 与 <\\/pasted_content> 与 <\\\\pasted_content>";
        let parsed_after_unwrap =
            "请检查 <pasted_content> 与 </pasted_content> 与 <\\\\pasted_content>";
        assert_eq!(digest(sent_with_escape), digest(parsed_after_unwrap));
        // 原本的雙反斜線 <\\pasted_content> 不被錯誤還原成無反斜線。
        assert_ne!(
            digest("保留 <\\\\pasted_content>"),
            digest("保留 <pasted_content>")
        );
    }
}

pub(super) fn has_open_write(db: &Connection, session: &str) -> Result<bool> {
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM team_task_attempts WHERE session_id=?1 AND write_state='writing')",[session],|r|r.get(0))?)
}

pub(super) fn cancel_handover(db: &Connection, team: &str, queue: &str) -> Result<()> {
    db.execute("UPDATE team_task_attempts SET write_state='cancelled' WHERE team_id=?1 AND queue_id=?2 AND write_state IN ('queued','handover')",params![team,queue])?;
    Ok(())
}
