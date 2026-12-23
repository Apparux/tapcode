#![cfg(unix)]
//! 團隊「面板」彙總接口路由整合測試（`GET /api/v1/info`、`GET /api/v1/teams/{id}/dashboard`、
//! `GET /api/v1/teams/{id}/dashboard/usage`）。

use rusqlite::{params, Connection};
use serde_json::Value;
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
async fn team_dashboard_routes_and_capability() {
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

    // 直接在已初始化的 SQLite 中預先寫入專案、團隊、需求、批次、任務與驗證紀錄，避免啟動 PTY 會話。
    let now = now_ms();
    {
        let conn = Connection::open(data.join("tap-code.sqlite3")).unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, path) VALUES (?1, ?2, ?3)",
            params!["p1", "demo", project.to_string_lossy().as_ref()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES (?1, ?2, ?3, 0, 30, 'active', ?4, ?4)",
            params!["team-1", "核心隊", "p1", now as i64],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at)
             VALUES ('team-1', 'R1', '團隊面板', '看清專案開發運轉', 'open', ?1, ?1, NULL)",
            params![(now - 3_600_000) as i64],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at)
             VALUES ('team-1', 'B1', 'R1', '第一批', 'running', NULL, ?1, ?1, NULL)",
            params![(now - 3_500_000) as i64],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at, requirement_id, batch_id, rework_of)
             VALUES ('tk1', 'team-1', 'T1', NULL, '實作彙總接口', 'prompt', 'done', ?1, ?2, ?3, ?2, 'R1', 'B1', NULL)",
            params![
                (now - 1_200_000) as i64,
                (now - 600_000) as i64,
                (now - 1_190_000) as i64,
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
             VALUES ('v1', 'team-1', '后端测试', 'tr1', 'build-01', 'passed', ?1, ?2),
                    ('v_corrupt', 'team-1', '后端测试', 'tr_bad', 'build-01', 'failed', ?1, '{')",
            params![
                (now - 300_000) as i64,
                serde_json::json!({
                    "definitionHash": "h1",
                    "limit": "1",
                    "queuedAt": now - 500_000,
                    "startedAt": now - 400_000,
                    "finishedAt": now - 300_000,
                    "branch": "team/dashboard-api"
                })
                .to_string(),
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

    // 1. /api/v1/info 宣告 capabilities.teamDashboard = true
    let info_resp = client
        .get(format!("{base}/api/v1/info"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(info_resp.status(), 200);
    let info = read_json(info_resp).await;
    assert_eq!(info["capabilities"]["teamDashboard"], Value::Bool(true));

    // 2. 不存在的團隊回 404
    let r404 = client
        .get(format!("{base}/api/v1/teams/no-such-team/dashboard"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(r404.status(), 404);
    let body404 = read_json(r404).await;
    assert_eq!(body404["error"], "团队不存在");

    let u404 = client
        .get(format!("{base}/api/v1/teams/no-such-team/dashboard/usage"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(u404.status(), 404);

    // 3. 非法參數與超長自訂區間回 400
    let r_bad = client
        .get(format!("{base}/api/v1/teams/team-1/dashboard?range=bad"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(r_bad.status(), 400);
    let body_bad = read_json(r_bad).await;
    assert_eq!(body_bad["error"], "查询参数无效");

    let too_long_from = now - 200 * 86_400_000;
    let r_long = client
        .get(format!(
            "{base}/api/v1/teams/team-1/dashboard?from={too_long_from}&to={now}"
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(r_long.status(), 400);
    let body_long = read_json(r_long).await;
    assert_eq!(body_long["error"], "时间范围过长");

    // 4. 正常請求 GET /api/v1/teams/{id}/dashboard，驗證 2.1 節頂層與關鍵欄位
    let dash_resp = client
        .get(format!(
            "{base}/api/v1/teams/team-1/dashboard?range=7d&tz=480"
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(dash_resp.status(), 200);
    let dash = read_json(dash_resp).await;
    for key in [
        "generatedAt",
        "asOfSeq",
        "revision",
        "stale",
        "window",
        "previous",
        "coverage",
        "headline",
        "progress",
        "quality",
        "efficiency",
        "members",
    ] {
        assert!(dash.get(key).is_some(), "缺少頂層欄位 {key}");
    }
    assert_eq!(dash["window"]["range"], "7d");
    assert_eq!(dash["window"]["bucket"], "day");
    assert_eq!(dash["window"]["tz"], 480);
    assert_eq!(dash["headline"]["tasksDone"]["value"], 1);
    assert_eq!(dash["coverage"]["tasks"], 1);
    assert_eq!(dash["coverage"]["classified"], 1);
    assert_eq!(dash["progress"]["requirements"][0]["id"], "R1");
    assert_eq!(dash["progress"]["batches"][0]["id"], "B1");
    assert_eq!(dash["quality"]["verify"]["byName"][0]["name"], "后端测试");
    assert_eq!(dash["quality"]["verify"]["byName"][0]["passed"], 1);
    assert_eq!(dash["quality"]["rework"]["avgRounds"], 0.0);

    // 5. 正常請求 GET /api/v1/teams/{id}/dashboard/usage，驗證 2.3 節頂層鍵
    let usage_resp = client
        .get(format!(
            "{base}/api/v1/teams/team-1/dashboard/usage?range=7d&tz=480"
        ))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(usage_resp.status(), 200);
    let usage = read_json(usage_resp).await;
    assert!(usage.get("generatedAt").is_some());
    assert_eq!(usage["window"]["range"], "7d");
    assert_eq!(usage["window"]["bucket"], "day");
    assert_eq!(usage["window"]["tz"], 480);
    assert!(usage["byAgent"].is_array());
}
