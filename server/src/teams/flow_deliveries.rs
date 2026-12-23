//! 交付記錄（協議）。
//!
//! 任務完成、合入、需求關閉都不等於交付：統筹在發布、部署或驗收之後用 `team deliver` 記下交付，
//! 流程頁把四件事分開給。這裡只是記錄，不改需求、批次與任務的狀態，也不影響排程、佇列與看守。

use super::dashboard::{find_batch, find_requirement, read_batches, read_requirements};
use super::flow_records::{ensure_active_team, require_leader, str_field};
use super::*;

/// 交付引用（版本、標籤或提交）最多幾個字。
const REF_MAX_CHARS: usize = 200;
/// 補充說明最多幾個字。
const NOTE_MAX_CHARS: usize = 500;
/// 交付編號的前綴。
const DELIVERY_PREFIX: &str = "DL";

/// 一筆交付記錄（`team_deliveries` 的一列），也是流程快照 `deliveries[]` 的一項。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DeliveryRow {
    pub(super) id: String,
    pub(super) requirement_id: String,
    pub(super) batch_id: Option<String>,
    pub(super) kind: String,
    #[serde(rename = "ref")]
    pub(super) reference: String,
    pub(super) note: Option<String>,
    pub(super) created_by: Option<String>,
    pub(super) created_at: u64,
}

/// 交付編號的數字（`DL12` → 12）；不是這種格式時是 `None`。
pub(super) fn delivery_number(id: &str) -> Option<u64> {
    let id = id.trim();
    let prefix = id.get(..DELIVERY_PREFIX.len())?;
    if !prefix.eq_ignore_ascii_case(DELIVERY_PREFIX) {
        return None;
    }
    let rest = &id[DELIVERY_PREFIX.len()..];
    if rest.is_empty() || !rest.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    rest.parse::<u64>().ok().filter(|n| *n > 0)
}

/// 讀團隊全部的交付記錄，照編號的數字排。
pub(super) fn read_deliveries(conn: &Connection, team_id: &str) -> Result<Vec<DeliveryRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, requirement_id, batch_id, kind, ref, note, created_by, created_at
         FROM team_deliveries WHERE team_id = ?1",
    )?;
    let mut rows = stmt
        .query_map(params![team_id], |row| {
            Ok(DeliveryRow {
                id: row.get(0)?,
                requirement_id: row.get(1)?,
                batch_id: row.get(2)?,
                kind: row.get(3)?,
                reference: row.get(4)?,
                note: row.get(5)?,
                created_by: row.get(6)?,
                created_at: row.get::<_, i64>(7)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    rows.sort_by(|a, b| {
        delivery_number(&a.id)
            .unwrap_or(u64::MAX)
            .cmp(&delivery_number(&b.id).unwrap_or(u64::MAX))
            .then_with(|| a.id.cmp(&b.id))
    });
    Ok(rows)
}

/// 交付種類：英文不分大小寫，也接受中文寫法。
pub(super) fn parse_kind(raw: &str) -> Result<&'static str> {
    match raw.trim().to_lowercase().as_str() {
        "released" | "release" | "发布" | "發布" | "發佈" => Ok("released"),
        "deployed" | "deploy" | "部署" | "上线" | "上線" => Ok("deployed"),
        "accepted" | "accept" | "验收" | "驗收" => Ok("accepted"),
        _ => bail!("交付种类只能是 released（发布）、deployed（部署）或 accepted（验收）"),
    }
}

/// 交付種類在命令回覆裡的寫法。
fn kind_text(kind: &str) -> &str {
    match kind {
        "released" => "发布",
        "deployed" => "部署",
        "accepted" => "验收",
        other => other,
    }
}

fn validate_ref(raw: &str) -> Result<String> {
    let reference = raw.trim();
    if reference.is_empty() {
        bail!("请填写交付引用（--ref），例如版本、标签或提交");
    }
    if reference.chars().count() > REF_MAX_CHARS {
        bail!("交付引用最多 {REF_MAX_CHARS} 字");
    }
    if reference.chars().any(char::is_control) {
        bail!("交付引用不能包含换行");
    }
    Ok(reference.to_string())
}

fn validate_note(raw: Option<&str>) -> Result<Option<String>> {
    let Some(note) = raw.map(str::trim).filter(|note| !note.is_empty()) else {
        return Ok(None);
    };
    if note.chars().count() > NOTE_MAX_CHARS {
        bail!("交付说明最多 {NOTE_MAX_CHARS} 字");
    }
    if note
        .chars()
        .any(|ch| ch.is_control() && ch != '\n' && ch != '\t')
    {
        bail!("交付说明不能包含控制字符");
    }
    Ok(Some(note.to_string()))
}

/// `team deliver`：統筹記下一筆交付。同一個需求、批次、種類與引用已有記錄時回原編號，不重複記。
pub(super) fn ipc_deliver(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以记录交付")?;
    let requirement_hint =
        str_field(req, "requirement").context("请指定需求编号（--requirement）")?;
    let kind = parse_kind(str_field(req, "kind").context("请指定交付种类（--kind）")?)?;
    let reference = validate_ref(req.get("ref").and_then(Value::as_str).unwrap_or_default())?;
    let note = validate_note(req.get("note").and_then(Value::as_str))?;
    let batch_hint = str_field(req, "batch");
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let now_ms = now();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;

    let requirements = read_requirements(&tx, &team.id)?;
    let requirement = find_requirement(&requirements, requirement_hint)
        .with_context(|| format!("找不到需求 {requirement_hint}"))?;
    if requirement.status == "cancelled" {
        bail!("需求 {} 已取消，不能记录交付", requirement.id);
    }
    let batch_id = match batch_hint {
        Some(hint) => {
            let batches = read_batches(&tx, &team.id)?;
            let batch = find_batch(&batches, hint).with_context(|| format!("找不到批次 {hint}"))?;
            if batch.status == "cancelled" {
                bail!("批次 {} 已取消，不能记录交付", batch.id);
            }
            if let Some(owner) = batch.requirement_id.as_deref() {
                if owner != requirement.id {
                    bail!(
                        "批次 {} 属于需求 {owner}，与需求 {} 不同",
                        batch.id,
                        requirement.id
                    );
                }
            }
            Some(batch.id.clone())
        }
        None => None,
    };

    let existing = read_deliveries(&tx, &team.id)?;
    if let Some(dup) = existing.iter().find(|row| {
        row.requirement_id == requirement.id
            && row.batch_id == batch_id
            && row.kind == kind
            && row.reference == reference
    }) {
        return Ok(json!({ "ok": true, "delivery": dup, "repeated": true }));
    }
    let next = existing
        .iter()
        .filter_map(|row| delivery_number(&row.id))
        .max()
        .unwrap_or(0)
        + 1;
    let row = DeliveryRow {
        id: format!("{DELIVERY_PREFIX}{next}"),
        requirement_id: requirement.id.clone(),
        batch_id,
        kind: kind.to_string(),
        reference,
        note,
        created_by: Some(me.session_id.clone()),
        created_at: now_ms,
    };
    tx.execute(
        "INSERT INTO team_deliveries (
            team_id, id, requirement_id, batch_id, kind, ref, note, created_by, created_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![
            team.id,
            row.id,
            row.requirement_id,
            row.batch_id,
            row.kind,
            row.reference,
            row.note,
            row.created_by,
            row.created_at as i64,
        ],
    )?;
    tx.commit()?;
    drop(conn);
    bump_revision();
    Ok(json!({ "ok": true, "delivery": row, "repeated": false }))
}

/// `team deliver` 的參數（命令列）。
pub struct DeliverArgs<'a> {
    pub requirement: &'a str,
    pub batch: Option<&'a str>,
    pub kind: &'a str,
    pub reference: &'a str,
    pub note: Option<&'a str>,
}

pub fn cli_deliver(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    args: DeliverArgs<'_>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "deliver",
            "teamId": team_id,
            "requirement": args.requirement,
            "batch": args.batch,
            "kind": args.kind,
            "ref": args.reference,
            "note": args.note,
        }),
        "记录交付失败",
    )?;
    let delivery = &reply["delivery"];
    let id = delivery["id"].as_str().unwrap_or("DL?");
    let requirement = delivery["requirementId"]
        .as_str()
        .unwrap_or(args.requirement);
    let batch = delivery["batchId"]
        .as_str()
        .map(|batch| format!(" · 批次 {batch}"))
        .unwrap_or_default();
    let kind = kind_text(delivery["kind"].as_str().unwrap_or(args.kind));
    let reference = delivery["ref"].as_str().unwrap_or(args.reference);
    if reply["repeated"] == true {
        println!("已有相同的交付记录 {id}：需求 {requirement}{batch} · {kind} · {reference}");
    } else {
        println!("已记录交付 {id}：需求 {requirement}{batch} · {kind} · {reference}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, team, temp_store};

    #[test]
    fn deliveries_are_validated_deduplicated_and_follow_session_replacement() {
        let store = temp_store();
        let team = team("team-deliver");
        insert_team(&store, &team).unwrap();
        let leader = sample_member(&team.id, "s-lead", "统筹", "leader", false, 0);
        let worker = sample_member(&team.id, "s-worker", "成员", "member", false, 1);
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &worker).unwrap();
        let need = |body: Value| {
            super::super::dashboard::ipc_requirement(&store, &team, &leader, &body).unwrap()
        };
        let batch = |body: Value| {
            super::super::dashboard::ipc_batch(&store, &team, &leader, &body).unwrap()
        };
        need(json!({"action": "add", "title": "需求一"}));
        need(json!({"action": "add", "title": "需求二"}));
        need(json!({"action": "set", "id": "R2", "status": "cancelled"}));
        batch(json!({"action": "open", "title": "第一批", "requirement": "R1"}));
        let deliver = |me: &TeamMemberRecord, body: Value| ipc_deliver(&store, &team, me, &body);
        let error = |me: &TeamMemberRecord, body: Value| deliver(me, body).unwrap_err().to_string();

        let refused = error(
            &worker,
            json!({"requirement": "R1", "kind": "released", "ref": "v1"}),
        );
        assert!(refused.contains("只有统筹可以记录交付"), "{refused}");
        let cancelled = error(
            &leader,
            json!({"requirement": "R2", "kind": "released", "ref": "v1"}),
        );
        assert!(
            cancelled.contains("需求 R2 已取消，不能记录交付"),
            "{cancelled}"
        );
        let no_ref = error(&leader, json!({"requirement": "R1", "kind": "released"}));
        assert!(no_ref.contains("请填写交付引用"), "{no_ref}");
        let no_kind = error(&leader, json!({"requirement": "R1", "ref": "v1"}));
        assert!(no_kind.contains("请指定交付种类"), "{no_kind}");

        let first = deliver(
            &leader,
            json!({"requirement": "r1", "batch": "b1", "kind": "Released", "ref": " v1 "}),
        )
        .unwrap();
        assert_eq!(first["repeated"], false);
        assert_eq!(
            first["delivery"],
            json!({"id": "DL1", "requirementId": "R1", "batchId": "B1", "kind": "released",
                   "ref": "v1", "note": null, "createdBy": "s-lead",
                   "createdAt": first["delivery"]["createdAt"]})
        );
        let again = deliver(
            &leader,
            json!({"requirement": "R1", "batch": "B1", "kind": "发布", "ref": "v1", "note": "再记一次"}),
        )
        .unwrap();
        assert_eq!(
            (&again["repeated"], &again["delivery"]["id"]),
            (&json!(true), &json!("DL1"))
        );
        let accepted = deliver(
            &leader,
            json!({"requirement": "R1", "kind": "验收", "ref": "v1"}),
        )
        .unwrap();
        assert_eq!(accepted["delivery"]["id"], "DL2");
        assert!(accepted["delivery"]["batchId"].is_null());

        batch(json!({"action": "set", "id": "B1", "status": "cancelled"}));
        let cancelled_batch = error(
            &leader,
            json!({"requirement": "R1", "batch": "B1", "kind": "deployed", "ref": "v2"}),
        );
        assert!(
            cancelled_batch.contains("批次 B1 已取消，不能记录交付"),
            "{cancelled_batch}"
        );

        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_deliveries (team_id, id, requirement_id, kind, ref, created_by, created_at)
             VALUES ('team-deliver', 'DL10', 'R1', 'deployed', 'v3', 's-lead', 0)",
            [],
        )
        .unwrap();
        // 照編號的數字排，不照字串。
        let ids: Vec<String> = read_deliveries(&conn, "team-deliver")
            .unwrap()
            .into_iter()
            .map(|row| row.id)
            .collect();
        assert_eq!(ids, vec!["DL1", "DL2", "DL10"]);
        // 統筹換了會話：記錄者跟著換。
        super::super::flow_records::replace_session(&conn, "team-deliver", "s-lead", "s-lead-2")
            .unwrap();
        assert!(read_deliveries(&conn, "team-deliver")
            .unwrap()
            .iter()
            .all(|row| row.created_by.as_deref() == Some("s-lead-2")));
    }

    #[test]
    fn delivery_numbers_and_kinds() {
        assert_eq!(delivery_number("DL12"), Some(12));
        assert_eq!(delivery_number("dl3"), Some(3));
        assert_eq!(delivery_number("D3"), None);
        assert_eq!(delivery_number("DL"), None);
        assert_eq!(delivery_number("DL0"), None);
        assert_eq!(delivery_number("DLx"), None);
        for (raw, kind) in [
            ("Released", "released"),
            ("发布", "released"),
            ("發佈", "released"),
            ("deploy", "deployed"),
            ("部署", "deployed"),
            ("ACCEPTED", "accepted"),
            ("驗收", "accepted"),
        ] {
            assert_eq!(parse_kind(raw).unwrap(), kind, "{raw}");
        }
        assert!(parse_kind("merged").is_err());
        assert!(validate_ref("  ").is_err());
        assert!(validate_ref("v1\nv2").is_err());
        assert!(validate_ref(&"x".repeat(REF_MAX_CHARS + 1)).is_err());
        assert_eq!(validate_ref(" v0.42.0 ").unwrap(), "v0.42.0");
        assert_eq!(validate_note(Some("  ")).unwrap(), None);
        assert!(validate_note(Some(&"x".repeat(NOTE_MAX_CHARS + 1))).is_err());
        assert_eq!(
            validate_note(Some("第一行\n第二行")).unwrap().as_deref(),
            Some("第一行\n第二行")
        );
    }
}
