#![cfg(unix)]
//! 團隊時間線與成員固定顏色編號的路由整合測試（`GET /api/v1/info` 的 `teamTimeline`、
//! 團隊摘要／詳情／`/flow`／`/timeline` 的 `colorIndex`、查詢參數與權限檢查）。

use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

async fn read_json(resp: reqwest::Response) -> Value {
    let bytes = resp.bytes().await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

#[tokio::test]
async fn team_timeline_route_capabilities_color_index_and_errors() {
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let project = work.path().join("project");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::create_dir_all(&project).unwrap();

    let binary = env!("CARGO_BIN_EXE_tap-code-server");
    let created = Command::new(binary)
        .arg("--data-dir")
        .arg(&data)
        .args(["token", "create"])
        .output()
        .unwrap();
    assert!(created.status.success());
    let token_json: Value = serde_json::from_slice(&created.stdout).unwrap();
    let token = token_json["token"].as_str().unwrap().to_string();

    let now = now_ms();
    let hour = 3_600_000_i64;
    let t = now as i64;
    let db_path = data.join("tap-code.sqlite3");
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, path) VALUES ('p1', 'demo', ?1)",
            params![project.to_string_lossy().as_ref()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('team-1', '研发团队', 'p1', 0, 30, 'active', ?1, ?1)",
            params![t - 4 * hour],
        )
        .unwrap();
        // 刻意不填 color_index，讓服務啟動時執行升級補號：統籌維持 null，兩位成員按 sort_order 補 0、1。
        conn.execute_batch(&format!(
            "INSERT INTO team_members (team_id, session_id, display_name, role, sort_order, agent, joined_at) VALUES
                 ('team-1', 'pending:lead', '统筹', 'leader', 0, 'claude', {t0}),
                 ('team-1', 'pending:fe', '前端主力', 'member', 1, 'agy', {t0}),
                 ('team-1', 'pending:be', '后端主力', 'member', 2, 'codex', {t0});
             INSERT INTO team_requirements (team_id, id, title, status, created_at, updated_at, finished_at) VALUES
                 ('team-1', 'R1', '团队时间线', 'done', {t0}, {t3}, {t3});
             INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at) VALUES
                 ('team-1', 'B1', 'R1', '后端与画面', 'merged', 'abcdef1', {t1}, {t3}, {t3});
             INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at, delivered_at, finished_at, requirement_id, batch_id, stage) VALUES
                 ('tk-1', 'team-1', 'T1', 'pending:fe', '时间线画布', 'done', {t1}, {t2}, {t1}, {t2}, 'R1', 'B1', 'develop'),
                 ('tk-2', 'team-1', 'T2', 'pending:be', '时间线接口', 'running', {t2}, {t2}, {t2}, NULL, 'R1', 'B1', 'develop');
             INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, confirmed_at, write_state) VALUES
                 ('att-1', 'team-1', 'tk-1', 'pending:fe', 'q1', 'assign', 'd1', {t1}, {t1}, {t1}, 'written'),
                 ('att-2', 'team-1', 'tk-2', 'pending:be', 'q2', 'assign', 'd2', {t2}, {t2}, {t2}, 'written');
             INSERT INTO team_watchdog_work (attempt_id, team_id, progress_at, turn_open, report_kind, conclusion_key, concluded_at) VALUES
                 ('att-1', 'team-1', {t2}, 0, 'conclusion', 'ck-1', {t2});",
            t0 = t - 4 * hour,
            t1 = t - 3 * hour,
            t2 = t - 2 * hour,
            t3 = t - hour,
        ))
        .unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES
               ('team-1', 'dispatch', 'pending:lead', 'tk-1', ?1, ?2),
               ('team-1', 'task_done', 'pending:fe', 'tk-1', ?3, ?4)",
            params![
                json!({
                    "text": "派发 T1",
                    "assignments": [{"code": "T1", "sessionId": "pending:fe", "memberName": "前端主力"}]
                })
                .to_string(),
                t - 3 * hour,
                json!({
                    "taskCode": "T1",
                    "summary": "时间线画布已完成",
                    "workKind": "conclusion",
                    "attemptId": "att-1",
                    "conclusionKey": "ck-1"
                })
                .to_string(),
                t - 2 * hour,
            ],
        )
        .unwrap();
    }

    let mut server = Server(
        Command::new(binary)
            .arg("--data-dir")
            .arg(&data)
            .args(["serve", "--listen", "127.0.0.1:0"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let base = format!("http://{}", crate::common::listening_address(&mut server.0));
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut ready = false;
    while Instant::now() < deadline {
        if client
            .get(format!("{base}/healthz"))
            .send()
            .await
            .is_ok_and(|r| r.status().is_success())
        {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(ready, "測試伺服器未於 30 秒內就緒");

    // 1. `/info` 宣告 `teamTimeline: 1`。
    let info = read_json(
        client
            .get(format!("{base}/api/v1/info"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(info["capabilities"]["teamTimeline"], json!(1));

    // 2. 團隊摘要、詳情、`/flow` 與 `/timeline` 皆回傳一致的 `colorIndex`。
    let teams_list = read_json(
        client
            .get(format!("{base}/api/v1/teams"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    let summary_colors: Vec<Value> = teams_list["teams"][0]["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["colorIndex"].clone())
        .collect();
    assert_eq!(summary_colors, vec![Value::Null, json!(0), json!(1)]);

    let detail = read_json(
        client
            .get(format!("{base}/api/v1/teams/team-1"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    let detail_colors: Vec<Value> = detail["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["colorIndex"].clone())
        .collect();
    assert_eq!(detail_colors, vec![Value::Null, json!(0), json!(1)]);
    for m in teams_list["teams"][0]["members"]
        .as_array()
        .unwrap()
        .iter()
        .chain(detail["members"].as_array().unwrap().iter())
    {
        assert!(m.as_object().unwrap().contains_key("latestReply"));
        assert_eq!(m["latestReply"], Value::Null);
        assert!(m.get("progress").is_none());
    }

    let flow = read_json(
        client
            .get(format!("{base}/api/v1/teams/team-1/flow"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    let flow_colors: Vec<Value> = flow["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["colorIndex"].clone())
        .collect();
    assert_eq!(flow_colors, vec![Value::Null, json!(0), json!(1)]);

    // 3. `/timeline` 預設範圍（近 24 小時）與明確範圍。
    let default_resp = client
        .get(format!("{base}/api/v1/teams/team-1/timeline"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(default_resp.status(), 200);
    let default_tl = read_json(default_resp).await;
    assert_eq!(
        default_tl["to"].as_u64().unwrap() - default_tl["from"].as_u64().unwrap(),
        86_400_000
    );

    let resp = client
        .get(format!(
            "{base}/api/v1/teams/team-1/timeline?from={}&to={}",
            now - 6 * 3_600_000,
            now + 60_000
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    let timeline = read_json(resp).await;
    assert_eq!(timeline["schema"], json!(1));
    assert_eq!(timeline["teamId"], json!("team-1"));
    assert!(timeline["digest"].as_str().unwrap().starts_with("sha256:"));
    assert_eq!(timeline["truncated"], json!(false));
    assert!(timeline["earliest"].as_u64().is_some());
    let tl_colors: Vec<Value> = timeline["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["colorIndex"].clone())
        .collect();
    assert_eq!(tl_colors, vec![Value::Null, json!(0), json!(1)]);
    assert_eq!(timeline["segments"].as_array().unwrap().len(), 2);
    assert_eq!(timeline["segments"][0]["open"], json!(false));
    assert_eq!(timeline["segments"][1]["open"], json!(true));
    assert_eq!(timeline["segments"][1]["end"], Value::Null);
    assert_eq!(timeline["links"].as_array().unwrap().len(), 2);
    assert_eq!(timeline["marks"].as_array().unwrap().len(), 3);

    // 4. 錯誤碼：400（無效參數、from >= to、超過 31 天）、401、404。
    for bad_query in [
        "from=abc",
        "from=2000&to=1000",
        "from=1000&to=1000",
        &format!("from=1&to={}", 1 + 31 * 86_400_000_u64 + 1),
    ] {
        let bad = client
            .get(format!("{base}/api/v1/teams/team-1/timeline?{bad_query}"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(bad.status(), 400, "query={bad_query}");
        let body = read_json(bad).await;
        assert_eq!(body["error"], json!("查询参数无效"));
    }

    let unauth = client
        .get(format!("{base}/api/v1/teams/team-1/timeline"))
        .send()
        .await
        .unwrap();
    assert_eq!(unauth.status(), 401);

    let missing = client
        .get(format!("{base}/api/v1/teams/no-such-team/timeline"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), 404);
    assert_eq!(read_json(missing).await["error"], json!("团队不存在"));
}
