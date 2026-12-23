#![cfg(unix)]
//! 團隊流程只讀投影的路由整合測試（`GET /api/v1/info` 的 `teamFlow`、`GET /api/v1/teams/{id}/flow`）。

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
async fn team_flow_route_capability_and_permissions() {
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

    // 直接在已初始化的 SQLite 寫入專案、團隊、需求、批次、任務與驗證，避免啟動 PTY 會話。
    let now = now_ms();
    let db_path = data.join("tap-code.sqlite3");
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, path) VALUES (?1, ?2, ?3)",
            params!["p1", "demo", project.to_string_lossy().as_ref()],
        )
        .unwrap();
        for team in ["team-1", "team-2"] {
            conn.execute(
                "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
                 VALUES (?1, ?2, 'p1', 0, 30, 'active', ?3, ?3)",
                params![team, format!("团队{team}"), now as i64],
            )
            .unwrap();
        }
        let hour = 3_600_000_i64;
        let t = now as i64;
        conn.execute_batch(&format!(
            "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at) VALUES
                 ('team-1', 'R1', '流程页', NULL, 'open', {a}, {a}, NULL),
                 ('team-1', 'R2', '旧需求', NULL, 'done', {a}, {b}, {b}),
                 ('team-2', 'R9', '别的团队', NULL, 'open', {a}, {a}, NULL);
             INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at, integrating_at) VALUES
                 ('team-1', 'B1', 'R1', '第一批', 'integrating', NULL, {a}, {c}, NULL, {c});
             INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at, requirement_id, batch_id, rework_of, queue_id) VALUES
                 ('tk1', 'team-1', 'T1', NULL, '核心投影', 'prompt', 'done', {a}, {c}, {a}, {c}, 'R1', 'B1', NULL, NULL),
                 ('tk2', 'team-1', 'T2', 'sess-x', '协议文档', 'prompt', 'pending', {a}, {a}, NULL, NULL, 'R1', 'B1', NULL, 'q2'),
                 ('tk3', 'team-1', 'T3', NULL, '未归属', 'prompt', 'pending', {a}, {a}, NULL, NULL, NULL, NULL, NULL, NULL),
                 ('tk4', 'team-1', 'T4', NULL, '旧任务', 'prompt', 'done', {a}, {b}, {a}, {b}, 'R2', NULL, NULL, NULL),
                 ('tk9', 'team-2', 'T9', NULL, '别的团队的任务', 'prompt', 'pending', {a}, {a}, NULL, NULL, 'R9', NULL, NULL, NULL);
             INSERT INTO team_task_reviews (id, team_id, task_id, reviewer_session_id, must_count, should_count, optional_count, verdict, report_path, created_at) VALUES
                 ('rv1', 'team-1', 'tk1', 'sess-review', 0, 1, 0, 'pass', NULL, {c});",
            a = t - 3 * hour,
            b = t - 2 * hour,
            c = t - hour,
        ))
        .unwrap();
        conn.execute(
            "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
             VALUES ('v1', 'team-1', '后端测试', 'tr1', 'build-01', 'passed', ?1, ?2)",
            params![
                t - 600_000,
                json!({
                    "id": "v1",
                    "name": "后端测试",
                    "commit": "abc1234",
                    "tree": "tr1",
                    "status": "passed",
                    "requesters": [],
                    "requests": {"page": t - 900_000},
                    "queuedAt": t - 900_000,
                    "requestedAt": t - 900_000,
                    "finishedAt": t - 600_000,
                    "failedTests": []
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

    // 後端啟動之後才出現的提問卡（之前留下的屬於上一個後端，不算開著）。
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.busy_timeout(Duration::from_secs(5)).unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('team-1', 'approval', 'sess-lead', NULL, ?1, ?2)",
            params![
                json!({
                    "approvalId": "ap-1",
                    "tool": "AskUserQuestion",
                    "summary": "",
                    "questions": [{"question": "要支持 Windows 10 吗？", "header": "范围", "multiSelect": false,
                                   "options": [{"label": "支持", "description": "10 和 11"}, {"label": "不支持"}]}],
                    "text": "提出问题：要支持 Windows 10 吗？",
                    "resolved": false
                })
                .to_string(),
                now_ms() as i64 + 1_000,
            ],
        )
        .unwrap();
    }

    // 1. 新核心以 capabilities 宣告流程協議版本；舊核心沒有這一欄。
    let info = read_json(
        client
            .get(format!("{base}/api/v1/info"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(info["capabilities"]["teamFlow"], json!(1));

    // 2. 快照的結構與第一步的旗標。
    let resp = client
        .get(format!("{base}/api/v1/teams/team-1/flow"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 200);
    let flow = read_json(resp).await;
    assert_eq!(flow["schema"], info["capabilities"]["teamFlow"]);
    assert_eq!(flow["teamId"], "team-1");
    assert!(flow["revision"].as_u64().unwrap() > 0);
    assert!(flow["lastSeq"].as_i64().unwrap() > 0);
    assert!(flow["digest"].as_str().unwrap().starts_with("sha256:"));
    assert_eq!(flow["complete"], true);
    assert_eq!(flow["capabilities"]["stages"], "derived");
    assert_eq!(flow["capabilities"]["verifyMatch"], "integratingWindow");
    assert_eq!(flow["capabilities"]["explicitDependencies"], false);
    assert_eq!(flow["capabilities"]["sharedWaits"], false);
    assert_eq!(flow["capabilities"]["deliveryRecords"], false);
    assert_eq!(flow["capabilities"]["decisions"], "locate");
    // 第一步不看輸入權：沒有 `canAct`。
    assert_eq!(flow["access"], json!({"scope": "team", "hiddenCount": 0}));
    assert_eq!(flow["summary"]["openRequirements"], 1);
    assert_eq!(flow["summary"]["unownedTasks"], 1);
    assert_eq!(
        flow["summary"]["userPending"],
        json!({"items": 1, "targets": 0, "unknownTargets": 1})
    );
    let r1 = &flow["requirements"][0];
    assert_eq!(r1["id"], "R1");
    assert_eq!(r1["attention"], "queued");
    assert_eq!(r1["rank"], json!([4, 1, "R1"]));
    assert_eq!(r1["counts"]["tasks"], 2);
    assert_eq!(r1["stages"]["review"]["state"], "partial");
    assert_eq!(r1["stages"]["verify"]["state"], "passed");
    assert_eq!(r1["batches"][0]["verify"]["nodes"], json!(["verify:B1:v1"]));
    let states: Vec<_> = r1["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| (n["id"].as_str().unwrap(), n["state"].as_str().unwrap()))
        .collect();
    assert_eq!(
        states,
        vec![
            ("task:T1", "done"),
            ("task:T2", "queued"),
            ("review:rv1", "done"),
            ("verify:B1:v1", "done"),
        ]
    );
    assert_eq!(flow["unowned"]["nodes"][0]["taskCode"], "T3");
    assert_eq!(flow["ended"]["count"], 1);
    assert_eq!(flow["ended"]["requirements"][0]["id"], "R2");
    let wait = &flow["waits"][0];
    assert_eq!(wait["id"], "approval:ap-1");
    assert_eq!(wait["kind"], "question");
    assert_eq!(
        wait["targets"],
        json!([{"requirementId": null, "nodeId": null, "impact": "unknown"}])
    );
    assert_eq!(wait["options"][0]["label"], "支持");
    assert_eq!(wait["action"]["kind"], "locate");
    assert_eq!(flow["dependencies"], json!([]));
    assert_eq!(flow["deliveries"], json!([]));
    // 只回這個團隊的資料。
    let text = flow.to_string();
    assert!(!text.contains("R9") && !text.contains("tk9") && !text.contains("别的团队"));

    // 定位不看輸入權；帶了 `page`、`ownerKey` 也不用，內容與不帶時相同。
    let with_identity = read_json(
        client
            .get(format!(
                "{base}/api/v1/teams/team-1/flow?page=page-1&ownerKey=owner-1"
            ))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(with_identity["digest"], flow["digest"]);
    assert_eq!(with_identity["access"], flow["access"]);
    assert_eq!(with_identity["waits"][0]["action"], wait["action"]);

    // 3. `?ended=` 控制已結束需求回幾個；參數無效回 400。
    let none = read_json(
        client
            .get(format!("{base}/api/v1/teams/team-1/flow?ended=0"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(none["ended"]["count"], 1);
    assert_eq!(none["ended"]["limit"], 0);
    assert_eq!(none["ended"]["requirements"], json!([]));
    let bad = client
        .get(format!("{base}/api/v1/teams/team-1/flow?ended=abc"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(bad.status(), 400);

    // 4. 不存在的團隊回 404。
    let missing = client
        .get(format!("{base}/api/v1/teams/no-such-team/flow"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), 404);
    assert_eq!(read_json(missing).await["error"], "团队不存在");

    // 5. 權限與 `GET /teams/{id}` 相同：沒有憑據回 401，不允許的來源回 403。
    for path in ["/api/v1/teams/team-1", "/api/v1/teams/team-1/flow"] {
        let unauth = client.get(format!("{base}{path}")).send().await.unwrap();
        assert_eq!(unauth.status(), 401, "{path}");
        let forbidden = client
            .get(format!("{base}{path}"))
            .bearer_auth(&token)
            .header("origin", "https://evil.example")
            .send()
            .await
            .unwrap();
        assert_eq!(forbidden.status(), 403, "{path}");
    }
}

/// 量測用（`cargo test --test all team_flow::flow_timing -- --ignored --nocapture`）：以合成資料規模量測 `/flow`。
/// 800 個任務、95 個需求；2.5 萬筆事件、254 筆受阻回報與 10 萬筆事件、約 1000 筆受阻回報兩種。
#[tokio::test]
#[ignore]
async fn flow_timing_with_many_events() {
    for (events, blocked) in [(25_400_usize, 254_usize), (101_400, 1_000)] {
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
        {
            let mut conn = Connection::open(data.join("tap-code.sqlite3")).unwrap();
            let tx = conn.transaction().unwrap();
            let now = now_ms() as i64;
            tx.execute(
                "INSERT INTO projects (id, name, path) VALUES ('p1', 'demo', ?1)",
                params![project.to_string_lossy().as_ref()],
            )
            .unwrap();
            tx.execute(
                "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
                 VALUES ('team-1', '团队', 'p1', 0, 30, 'active', ?1, ?1)",
                params![now],
            )
            .unwrap();
            for r in 0..95 {
                // 20 個開放需求，其餘已完成。
                let status = if r < 20 { "open" } else { "done" };
                tx.execute(
                    "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at)
                     VALUES ('team-1', ?1, '需求', NULL, ?2, ?3, ?3, ?4)",
                    params![format!("R{r}"), status, now, (status == "done").then_some(now)],
                )
                .unwrap();
            }
            for i in 0..800 {
                // 254 個受阻任務；受阻回報輪流落在它們上面。
                let status = if i < 254 {
                    "blocked"
                } else if i % 4 == 0 {
                    "running"
                } else {
                    "done"
                };
                tx.execute(
                    "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, requirement_id)
                     VALUES (?1, 'team-1', ?2, ?3, '任务', 'prompt', ?4, ?5, ?5, ?6)",
                    params![
                        format!("tk{i}"),
                        format!("T{i}"),
                        format!("pending:m{}", i % 10),
                        status,
                        now,
                        format!("R{}", i % 95)
                    ],
                )
                .unwrap();
            }
            for i in 0..events {
                let (kind, task, payload) = if i < blocked {
                    ("task_blocked", i % 254, r#"{"summary":"等接口"}"#)
                } else {
                    ("task_progress", i % 800, r#"{"text":"进展"}"#)
                };
                tx.execute(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES ('team-1', ?1, 'pending:m1', ?2, ?3, ?4)",
                    params![kind, format!("tk{task}"), payload, now - 1_000_000 + i as i64],
                )
                .unwrap();
            }
            tx.commit().unwrap();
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
            .timeout(Duration::from_secs(120))
            .build()
            .unwrap();
        let base = format!("http://{}", crate::common::listening_address(&mut server.0));
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline {
            if client
                .get(format!("{base}/healthz"))
                .send()
                .await
                .is_ok_and(|r| r.status().is_success())
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let mut times = Vec::new();
        for _ in 0..5 {
            let start = Instant::now();
            let resp = client
                .get(format!("{base}/api/v1/teams/team-1/flow"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap();
            assert_eq!(resp.status(), 200);
            let body = resp.bytes().await.unwrap();
            times.push((start.elapsed(), body.len()));
        }
        let start = Instant::now();
        let detail = client
            .get(format!("{base}/api/v1/teams/team-1"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(detail.status(), 200);
        let _ = detail.bytes().await.unwrap();
        let detail_time = start.elapsed();
        eprintln!(
            "/flow：{events} 筆事件、{blocked} 筆受阻，五次 {:?}（{} 位元組）；/teams/team-1 {detail_time:?}",
            times.iter().map(|(t, _)| *t).collect::<Vec<_>>(),
            times[0].1
        );
    }
}

/// 在統筹或成員的會話裡跑一條 `team` 命令。
async fn team_cmd(backend: &crate::teams::Backend, session: &str, args: &str) -> (bool, String) {
    backend
        .run(session, &format!("{} team {args}", backend.command_base()))
        .await
}

fn code_of<'a>(tasks: &'a [Value], title: &str) -> &'a str {
    tasks
        .iter()
        .find(|task| task["title"] == title)
        .and_then(|task| task["code"].as_str())
        .unwrap_or_else(|| panic!("没有任务「{title}」"))
}

fn flow_node<'a>(requirement: &'a Value, id: &str) -> &'a Value {
    requirement["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|node| node["id"] == id)
        .unwrap_or_else(|| panic!("没有节点 {id}"))
}

/// 統筹用命令記下階段、計畫步驟與依賴之後，`/flow` 照記錄畫；成員不能記，沒有記錄時與第一步的快照相同。
#[tokio::test(flavor = "multi_thread")]
async fn leader_records_stages_steps_and_dependencies_for_the_flow() {
    let backend = crate::teams::Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "流程记录",
            false,
            &[("统筹", false), ("成员", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let flow_path = format!("/teams/{team}/flow");
    leader_ok(&backend, &leader, "requirement add --title 流程第二步").await;
    leader_ok(
        &backend,
        &leader,
        "assign --to 成员 --title 旧式任务 --requirement R1",
    )
    .await;
    let tasks = backend.tasks(&team).await;
    let old = code_of(&tasks, "旧式任务").to_string();
    let member = tasks[0]["assigneeSessionId"].as_str().unwrap().to_string();

    // 1. 沒有記錄：與第一步的快照相同。
    let plain = backend.ok("GET", &flow_path, None).await;
    assert_eq!(plain["capabilities"]["stages"], "derived");
    assert_eq!(plain["capabilities"]["explicitDependencies"], false);
    assert_eq!(plain["dependencies"], json!([]));
    let r1 = &plain["requirements"][0];
    assert!(r1.get("next").is_none(), "{r1}");
    let old_node = flow_node(r1, &format!("task:{old}"));
    assert_eq!(
        (
            &old_node["stage"],
            &old_node["stageName"],
            &old_node["stageSource"]
        ),
        (&json!("other"), &Value::Null, &json!("notRecorded"))
    );
    assert!(r1["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .all(|n| n["kind"] != "step"));

    // 2. 被拒的寫入不改內容：認不得的階段、成員記步驟與依賴。
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        "assign --to 成员 --title 新任务 --requirement R1 --stage 调研",
    )
    .await;
    assert!(
        !ok && out.contains("未知的阶段「调研」") && out.contains("--stage-name"),
        "{out}"
    );
    let (ok, out) = team_cmd(
        &backend,
        &member,
        "step add --requirement R1 --stage 验证 --name 安装测试",
    )
    .await;
    assert!(!ok && out.contains("只有统筹可以记录计划步骤"), "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &member,
        &format!("depend add --before {old} --after R1"),
    )
    .await;
    assert!(!ok && out.contains("只有统筹可以记录依赖"), "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &member,
        &format!("task set --task {old} --stage 开发"),
    )
    .await;
    assert!(!ok, "{out}");
    let unchanged = backend.ok("GET", &flow_path, None).await;
    assert_eq!(unchanged["digest"], plain["digest"]);
    assert_eq!(backend.tasks(&team).await.len(), 1);

    // 3. 統筹記下階段、步驟與依賴。
    let out = leader_ok(
        &backend,
        &leader,
        &format!("task set --task {old} --stage 开发 --stage-name 实现"),
    )
    .await;
    assert!(out.contains("阶段 开发（实现）"), "{out}");
    let out = leader_ok(
        &backend,
        &leader,
        "step add --requirement R1 --stage 验证 --name 安装测试",
    )
    .await;
    assert!(
        out.contains("已记录步骤 S1（R1 · 整合验证）：安装测试"),
        "{out}"
    );
    let out = leader_ok(
        &backend,
        &leader,
        "step add --requirement R1 --stage verify --name 安装测试",
    )
    .await;
    assert!(out.contains("已存在，未重复记录"), "{out}");
    leader_ok(
        &backend,
        &leader,
        "step skip --requirement R1 --stage 交付 --name 不单独发布",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "step add --requirement R1 --stage plan --name 方案评审",
    )
    .await;
    let out = leader_ok(
        &backend,
        &leader,
        "assign --to 成员 --title 写方案 --step S3",
    )
    .await;
    assert!(out.contains("阶段 方案，步骤 S3"), "{out}");
    let out = leader_ok(
        &backend,
        &leader,
        &format!("depend add --before {old} --after s1"),
    )
    .await;
    assert!(out.contains("已记录依赖 L1"), "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        &format!("depend add --before S1 --after {old}"),
    )
    .await;
    assert!(!ok && out.contains("依赖环"), "{out}");
    let (ok, out) = team_cmd(&backend, &leader, "depend add --before T99 --after S1").await;
    assert!(!ok && out.contains("找不到任务 T99"), "{out}");
    // 任務等自己所屬的需求：隱含的等待也算環。
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        &format!("depend add --before R1 --after {old}"),
    )
    .await;
    assert!(
        !ok && out.contains(&format!("（task:{old} 属于 requirement:R1）")),
        "{out}"
    );
    // 頁面派工也能帶階段；認不得的階段回 400。
    let review = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"assigneeSessionId": member, "title": "复核", "requirementId": "R1", "stage": "审查"})),
        )
        .await;
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"assigneeSessionId": member, "title": "坏阶段", "stage": "调研"})),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    // 回給頁面的訊息照介面文字：不寫命令參數與英文代碼。頁面的續派與立刻派工也一樣。
    for request in [
        json!({"assigneeSessionId": member, "title": "坏阶段", "stage": "调研"}),
        json!({"task": old, "stage": "调研"}),
        json!({"assigneeSessionId": member, "title": "立刻派工", "stage": "调研", "now": true}),
    ] {
        let (status, body) = backend
            .call(
                "POST",
                &format!("/teams/{team}/tasks"),
                Some(request.clone()),
            )
            .await;
        assert_eq!(status, 400, "{request} {body}");
        let message = body.to_string();
        assert!(
            message.contains("阶段") && !message.contains("--") && !message.contains("（plan）"),
            "{request} {message}"
        );
    }

    let recorded = backend.ok("GET", &flow_path, None).await;
    assert!(recorded["revision"].as_u64() > plain["revision"].as_u64());
    assert_ne!(recorded["digest"], plain["digest"]);
    assert_eq!(recorded["capabilities"]["stages"], "explicit");
    assert_eq!(recorded["capabilities"]["explicitDependencies"], true);
    let r1 = &recorded["requirements"][0];
    let old_node = flow_node(r1, &format!("task:{old}"));
    assert_eq!(
        (
            &old_node["stage"],
            &old_node["stageName"],
            &old_node["stageSource"]
        ),
        (&json!("develop"), &json!("实现"), &json!("explicit"))
    );
    let tasks = backend.tasks(&team).await;
    let plan_code = code_of(&tasks, "写方案");
    assert_eq!(flow_node(r1, &format!("task:{plan_code}"))["stage"], "plan");
    assert_eq!(
        flow_node(r1, &format!("task:{}", review["code"].as_str().unwrap()))["stage"],
        "review"
    );
    let s3 = flow_node(r1, "step:S3");
    assert_eq!(s3["taskCode"], plan_code);
    assert_eq!(s3["stateReason"], "task");
    assert_eq!(r1["stages"]["verify"]["state"], "planned");
    assert_eq!(r1["stages"]["verify"]["nodes"], json!(["step:S1"]));
    assert_eq!(r1["stages"]["deliver"]["state"], "notApplicable");
    assert_eq!(
        r1["stages"]["plan"]["nodes"],
        json!([format!("task:{plan_code}")])
    );
    assert_eq!(r1["next"], json!(["step:S1"]));
    assert_eq!(recorded["dependencies"].as_array().unwrap().len(), 1);
    let link = &recorded["dependencies"][0];
    assert_eq!(link["id"], "L1");
    assert_eq!(link["before"], format!("task:{old}"));
    assert_eq!(link["after"], "step:S1");
    assert_eq!(link["beforeAnchor"], format!("task:{old}"));
    assert_eq!(link["afterAnchor"], "step:S1");
    assert_eq!(link["when"], "done");
    assert_eq!(link["satisfied"], false);
    assert_eq!(link["createdBy"], leader);
    let not_recorded = recorded["gaps"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["code"] == "stageNotRecorded");
    assert!(not_recorded.is_none(), "{not_recorded:?}");

    // 4. 移除依賴：不再列出，修訂號照樣變大。
    leader_ok(&backend, &leader, "depend remove --id L1").await;
    let removed = backend.ok("GET", &flow_path, None).await;
    assert!(removed["revision"].as_u64() > recorded["revision"].as_u64());
    assert_eq!(removed["capabilities"]["explicitDependencies"], false);
    assert_eq!(removed["dependencies"], json!([]));

    // 5. 事後改歸屬也查：任務等 R2 之後，不能把任務改到 R2（命令與頁面的續派）。
    leader_ok(&backend, &leader, "requirement add --title 别的需求").await;
    leader_ok(
        &backend,
        &leader,
        &format!("depend add --before R2 --after {old}"),
    )
    .await;
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        &format!("task set --task {old} --requirement R2"),
    )
    .await;
    assert!(
        !ok && out.contains(&format!(
            "改动任务 {old} 的归属后会形成依赖环：task:{old} → requirement:R2 → task:{old}"
        )),
        "{out}"
    );
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"task": old, "requirementId": "R2"})),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    let message = body.to_string();
    assert!(
        message.contains(&format!(
            "更改任务 {old} 的归属后将形成依赖环：任务 {old} → 需求 R2 → 任务 {old}"
        )) && !message.contains("task:"),
        "{message}"
    );
    let tasks = backend.tasks(&team).await;
    let still = tasks.iter().find(|t| t["code"] == old.as_str()).unwrap();
    assert_eq!(still["requirementId"], "R1");
}

/// 統筹跑一條一定要成功的 `team` 命令，傳回輸出。
async fn leader_ok(backend: &crate::teams::Backend, leader: &str, args: &str) -> String {
    let (ok, out) = team_cmd(backend, leader, args).await;
    assert!(ok, "{args}：{out}");
    out
}

/// 共同等待完整流程：統籌開共同等待與 `decided` 依賴、流程頁投影（直接與間接波及）、
/// `POST /teams/{id}/waits/{wid}/resolve` 的輸入權核對／版本衝突／冪等／通知統籌（不送成員、不改任務狀態）、
/// 以及 `team wait cancel`／`team wait resolve` 命令。
#[tokio::test(flavor = "multi_thread")]
async fn shared_waits_cli_projection_and_resolve_endpoint() {
    use futures_util::SinkExt;
    use tokio_tungstenite::tungstenite::Message;

    let backend = crate::teams::Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "共同等待",
            false,
            &[("统筹", false), ("成员", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let flow_path = format!("/teams/{team}/flow");

    // 準備兩個開放需求、三個步驟與一個進行中的任務。
    leader_ok(&backend, &leader, "requirement add --title 打包方案").await;
    leader_ok(&backend, &leader, "requirement add --title 测试矩阵").await;
    leader_ok(
        &backend,
        &leader,
        "step add --requirement R1 --stage develop --name 打包脚本",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "step add --requirement R2 --stage verify --name 兼容测试",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "step add --requirement R2 --stage deliver --name 正式发布",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "assign --to 成员 --title 既有任务 --requirement R1 --stage develop",
    )
    .await;
    let tasks = backend.tasks(&team).await;
    let member = tasks[0]["assigneeSessionId"].as_str().unwrap().to_string();
    let task_id = tasks[0]["id"].as_str().unwrap().to_string();
    let task_status_before = tasks[0]["status"].as_str().unwrap().to_string();
    let member_queue_before = backend.queued(&member).await;

    // 1. 沒有共同等待時，快照維持 sharedWaits=false、decisions=locate。
    let before_wait = backend.ok("GET", &flow_path, None).await;
    assert_eq!(before_wait["capabilities"]["sharedWaits"], false);
    assert_eq!(before_wait["capabilities"]["decisions"], "locate");

    // 2. 成員不能開共同等待；統籌開 D1（跨需求直接目標 S1、S2）並掛 decided 依賴與後續依賴 L2（S2 -> S3）。
    let (ok, out) = team_cmd(
        &backend,
        &member,
        "wait open --question 成员提问 --option A --option B",
    )
    .await;
    assert!(!ok && out.contains("只有统筹"), "{out}");

    let out = leader_ok(
        &backend,
        &leader,
        "wait open --question 支持哪些Windows版本 --detail 影响打包与测试 --option 10和11 --option 仅11 --target S1 --target S2",
    )
    .await;
    assert!(out.contains("已创建共同等待 D1"), "{out}");
    assert!(
        out.contains("o1：10和11") && out.contains("o2：仅11"),
        "{out}"
    );

    let out = leader_ok(&backend, &leader, "depend add --before wait:D1 --after S1").await;
    assert!(
        out.contains("已记录依赖 L1") && out.contains("决定"),
        "{out}"
    );
    leader_ok(&backend, &leader, "depend add --before S2 --after S3").await;

    // 3. 驗證流程快照：D1 列出、direct（S1、S2）與 potential（S3 via L2）、步驟轉 waiting（sharedWait）。
    let opened = backend.ok("GET", &flow_path, None).await;
    assert_eq!(opened["capabilities"]["sharedWaits"], true);
    assert_eq!(opened["capabilities"]["decisions"], "sharedWait");
    assert_eq!(
        opened["summary"]["userPending"],
        json!({"items": 1, "targets": 2, "unknownTargets": 0})
    );
    let w = &opened["waits"][0];
    assert_eq!(w["id"], "wait:D1");
    assert_eq!(w["kind"], "shared");
    assert_eq!(w["waitId"], "D1");
    assert_eq!(w["revision"], 1);
    assert_eq!(w["detail"], "影响打包与测试");
    assert_eq!(
        w["action"],
        json!({"kind": "resolveWait", "path": format!("/teams/{team}/waits/D1/resolve"), "revision": 1})
    );
    let potential: Vec<&Value> = w["targets"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|t| t["impact"] == "potential")
        .collect();
    assert_eq!(potential.len(), 1, "{w}");
    assert_eq!(potential[0]["nodeId"], "step:S3");
    assert_eq!(potential[0]["via"], json!(["L2"]));

    let r1 = opened["requirements"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == "R1")
        .unwrap();
    assert_eq!(r1["attention"], "userPending");
    assert_eq!(flow_node(r1, "step:S1")["state"], "waiting");
    assert_eq!(flow_node(r1, "step:S1")["stateReason"], "sharedWait");
    assert_eq!(flow_node(r1, "step:S1")["waitIds"], json!(["wait:D1"]));
    let l1 = opened["dependencies"]
        .as_array()
        .unwrap()
        .iter()
        .find(|d| d["id"] == "L1")
        .unwrap();
    assert_eq!(l1["before"], "wait:D1");
    assert_eq!(l1["beforeAnchor"], "wait:D1");
    assert_eq!(l1["beforeState"], "open");
    assert_eq!(l1["satisfied"], false);

    // 4. 統籌輸入權核對：另一頁面握著統籌輸入權時，未帶正確識別碼的處理請求回 409 且不寫入。
    let mut control = crate::teams::attach_leader_stream(
        &backend.address,
        &leader,
        &backend.token,
        "owner_page",
        "owner_device",
    )
    .await
    .0;
    control
        .send(Message::Text(json!({"type": "acquire"}).to_string().into()))
        .await
        .unwrap();
    crate::teams::wait_leader_control(&mut control, true).await;

    let resolve_path = format!("/teams/{team}/waits/D1/resolve");
    let (status, body) = backend
        .call(
            "POST",
            &resolve_path,
            Some(json!({
                "optionId": "o1",
                "revision": 1,
                "requestId": "req-blocked-control",
                "page": "other_page",
                "ownerKey": "other_device",
            })),
        )
        .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "control_required");

    // 5. 版本衝突回 409 並帶最新狀態；無效選項回 400。
    let (status, body) = backend
        .call(
            "POST",
            &resolve_path,
            Some(json!({
                "optionId": "o1",
                "revision": 99,
                "requestId": "req-stale",
                "page": "owner_page",
                "ownerKey": "owner_device",
            })),
        )
        .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "wait_conflict");
    assert_eq!(body["wait"]["state"], "open");
    assert_eq!(body["wait"]["revision"], 1);

    let (status, body) = backend
        .call(
            "POST",
            &resolve_path,
            Some(json!({
                "optionId": "o9",
                "revision": 1,
                "requestId": "req-bad-opt",
                "page": "owner_page",
                "ownerKey": "owner_device",
            })),
        )
        .await;
    assert_eq!(status, 400, "{body}");

    // 6. 握有輸入權提交成功：200、版本遞增、同 requestId 重試冪等、同 requestId 異內容 409、新 requestId 409。
    let leader_queue_before = backend.queued(&leader).await.len();
    let payload = json!({
        "optionId": "o1",
        "revision": 1,
        "requestId": "req-resolve-d1",
        "page": "owner_page",
        "ownerKey": "owner_device",
    });
    let resolved = backend
        .ok("POST", &resolve_path, Some(payload.clone()))
        .await;
    assert_eq!(resolved["ok"], true);
    assert_eq!(resolved["wait"]["id"], "wait:D1");
    assert_eq!(resolved["wait"]["state"], "resolved");
    assert_eq!(resolved["wait"]["revision"], 2);
    assert_eq!(
        resolved["wait"]["resolution"],
        json!({"optionId": "o1", "label": "10和11", "via": "page"})
    );

    let retry = backend.ok("POST", &resolve_path, Some(payload)).await;
    assert_eq!(retry, resolved);

    let (status, body) = backend
        .call(
            "POST",
            &resolve_path,
            Some(json!({
                "optionId": "o2",
                "revision": 1,
                "requestId": "req-resolve-d1",
                "page": "owner_page",
                "ownerKey": "owner_device",
            })),
        )
        .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "request_conflict");

    let (status, body) = backend
        .call(
            "POST",
            &resolve_path,
            Some(json!({
                "optionId": "o2",
                "revision": 1,
                "requestId": "req-resolve-d1-new",
                "page": "owner_page",
                "ownerKey": "owner_device",
            })),
        )
        .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "wait_conflict");
    assert_eq!(body["wait"]["state"], "resolved");
    assert_eq!(body["wait"]["revision"], 2);

    // 7. 驗證副作用：統籌收到一次無名標頭通知；成員佇列未動、任務狀態未改；流程快照更新且步驟回 planned。
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut leader_notices = Vec::new();
    while Instant::now() < deadline {
        let q = backend.queued(&leader).await;
        if q.len() > leader_queue_before {
            leader_notices = q[leader_queue_before..].to_vec();
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(leader_notices.len(), 1, "{leader_notices:?}");
    assert!(
        leader_notices[0].contains("【团队通知】")
            && leader_notices[0].contains("D1")
            && leader_notices[0].contains("10和11"),
        "{}",
        leader_notices[0]
    );
    assert_eq!(backend.queued(&member).await, member_queue_before);
    let tasks_after = backend.tasks(&team).await;
    let same_task = tasks_after
        .iter()
        .find(|t| t["id"] == task_id.as_str())
        .unwrap();
    assert_eq!(same_task["status"], task_status_before);

    let after = backend.ok("GET", &flow_path, None).await;
    assert_eq!(after["waits"], json!([]));
    assert_eq!(after["capabilities"]["sharedWaits"], true);
    assert_eq!(after["capabilities"]["decisions"], "sharedWait");
    let r1_after = after["requirements"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == "R1")
        .unwrap();
    assert_eq!(flow_node(r1_after, "step:S1")["state"], "planned");
    assert!(flow_node(r1_after, "step:S1").get("waitIds").is_none());
    let l1_after = after["dependencies"]
        .as_array()
        .unwrap()
        .iter()
        .find(|d| d["id"] == "L1")
        .unwrap();
    assert_eq!(l1_after["before"], Value::Null);
    assert_eq!(l1_after["beforeRef"], "wait:D1");
    assert_eq!(l1_after["beforeState"], "resolved");
    assert_eq!(l1_after["satisfied"], true);

    // 8. 統籌用命令取消與口頭補記。
    leader_ok(
        &backend,
        &leader,
        "wait open --question 第二个决策 --option 是 --option 否 --target S1",
    )
    .await;
    let out = leader_ok(&backend, &leader, "wait cancel --id D2").await;
    assert!(out.contains("已取消共同等待 D2"), "{out}");

    leader_ok(
        &backend,
        &leader,
        "wait open --question 第三个决策 --option 保留 --option 移除 --target S2",
    )
    .await;
    let out = leader_ok(&backend, &leader, "wait resolve --id D3 --option o2").await;
    assert!(
        out.contains("已记录共同等待 D3 的结果：「移除」（o2）"),
        "{out}"
    );

    // 9. 找不到團隊／找不到等待回 404；團隊歸檔後再處理回 409。
    let (status, body) = backend
        .call(
            "POST",
            "/teams/no-such-team/waits/D1/resolve",
            Some(json!({"optionId": "o1", "revision": 1, "requestId": "req-404-team"})),
        )
        .await;
    assert_eq!(status, 404, "{body}");
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/waits/D999/resolve"),
            Some(json!({
                "optionId": "o1",
                "revision": 1,
                "requestId": "req-404-wait",
                "page": "owner_page",
                "ownerKey": "owner_device",
            })),
        )
        .await;
    assert_eq!(status, 404, "{body}");

    leader_ok(
        &backend,
        &leader,
        "wait open --question 归档前开启 --option 是 --option 否",
    )
    .await;
    drop(control);
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team}"),
            Some(json!({"archived": true})),
        )
        .await;
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/waits/D4/resolve"),
            Some(json!({"optionId": "o1", "revision": 1, "requestId": "req-archived"})),
        )
        .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "archived");

    backend.end(&leader).await;
    backend.end(&member).await;
}

/// 審查對象與受阻原因分類端對端測試：
/// 派工 `--review-of` 與 HTTP `reviewOf`、續派與返工繼承、拒絕不存在／審自己／非審查階段；
/// `team report --status blocked --waiting-on` 與 HTTP `waitingOn`、各分類投影計數、無記錄時 digest 不變。
#[tokio::test(flavor = "multi_thread")]
async fn review_targets_and_blocked_waiting_on_end_to_end() {
    let backend = crate::teams::Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "审查与受阻",
            false,
            &[("统筹", false), ("开发", false), ("审查", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let flow_path = format!("/teams/{team}/flow");

    leader_ok(&backend, &leader, "requirement add --title 需求一").await;
    leader_ok(&backend, &leader, "requirement add --title 需求二").await;
    leader_ok(&backend, &leader, "requirement add --title 需求三").await;

    // 派發三個開發任務（T01 在 R1、T02 在 R2、T03 在 R3）。
    leader_ok(
        &backend,
        &leader,
        "assign --to 开发 --title 实现一 --requirement R1 --stage develop",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "assign --to 开发 --title 实现二 --requirement R2 --stage develop",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "assign --to 开发 --title 实现三 --requirement R3 --stage develop",
    )
    .await;
    let tasks = backend.tasks(&team).await;
    let dev = tasks[0]["assigneeSessionId"].as_str().unwrap().to_string();
    let t1_code = code_of(&tasks, "实现一").to_string();
    let t2_code = code_of(&tasks, "实现二").to_string();
    let t3_code = code_of(&tasks, "实现三").to_string();
    let t3_id = tasks
        .iter()
        .find(|t| t["code"] == t3_code.as_str())
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    // 1. 尚無 review_of 與 waiting_on：不輸出新旗標與 summary.blocked，digest 穩定。
    let plain = backend.ok("GET", &flow_path, None).await;
    assert!(plain["capabilities"].get("reviewTargets").is_none());
    assert!(plain["capabilities"].get("blockedReasons").is_none());
    assert!(plain["summary"].get("blocked").is_none());

    // 2. 寫入拒絕：不存在、顯式非審查階段（CLI 與頁面）、審自己。
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        "assign --to 审查 --title 坏审查 --review-of T99",
    )
    .await;
    assert!(!ok && out.contains("找不到被审任务 T99"), "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        &format!("assign --to 审查 --title 阶段不对 --stage develop --review-of {t1_code}"),
    )
    .await;
    assert!(!ok && out.contains("--review-of"), "{out}");
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({
                "assigneeSessionId": members[2],
                "title": "页面阶段不对",
                "stage": "开发",
                "reviewOf": t1_code,
            })),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    assert!(
        body["error"].as_str().unwrap().contains("审查")
            && !body["error"].as_str().unwrap().contains("--"),
        "{body}"
    );
    let (ok, out) = team_cmd(
        &backend,
        &leader,
        &format!("assign --task {t1_code} --review-of {t1_code} --prompt 审自己"),
    )
    .await;
    assert!(!ok && out.contains("不能审查自己"), "{out}");

    // 拒絕的寫入不改 digest。
    let still_plain = backend.ok("GET", &flow_path, None).await;
    assert_eq!(still_plain["digest"], plain["digest"]);

    // 3. CLI 與 HTTP 正常寫入 review_of（自動設為審查階段、沿用被審任務的需求）。
    let out = leader_ok(
        &backend,
        &leader,
        &format!("assign --to 审查 --title 审查实现一 --review-of {t1_code}"),
    )
    .await;
    assert!(out.contains(&format!("审查 {t1_code}")), "{out}");
    let tasks = backend.tasks(&team).await;
    let r1_code = code_of(&tasks, "审查实现一").to_string();
    let reviewer = tasks
        .iter()
        .find(|t| t["code"] == r1_code.as_str())
        .unwrap()["assigneeSessionId"]
        .as_str()
        .unwrap()
        .to_string();

    // 返工沿用原審查任務的 review_of。
    leader_ok(
        &backend,
        &leader,
        &format!("assign --to 审查 --title 复审实现一 --rework-of {r1_code}"),
    )
    .await;
    let tasks = backend.tasks(&team).await;
    let r1_rework = code_of(&tasks, "复审实现一").to_string();

    // HTTP 派工帶 reviewOf。
    let http_rev = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({
                "assigneeSessionId": reviewer,
                "title": "审查实现二",
                "reviewOf": t2_code,
            })),
        )
        .await;
    let r2_code = http_rev["code"].as_str().unwrap().to_string();

    // 4. 非法 waiting-on 拒絕（非 blocked 狀態、認不得的值，CLI 與 HTTP）。
    let (ok, out) = team_cmd(
        &backend,
        &dev,
        &format!("report --task {t1_code} --status running --summary 进度 --waiting-on user"),
    )
    .await;
    assert!(!ok && out.contains("--status blocked"), "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &dev,
        &format!("report --task {t1_code} --status blocked --summary 坏分类 --waiting-on bogus"),
    )
    .await;
    assert!(!ok && out.contains("未知的等待对象"), "{out}");
    let (status, body) = backend
        .call(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({
                "sessionId": dev,
                "taskId": t3_id,
                "status": "blocked",
                "summary": "页面坏分类",
                "waitingOn": "bogus",
            })),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    assert!(
        body["error"].as_str().unwrap().contains("无法识别等待对象")
            && !body["error"].as_str().unwrap().contains("--"),
        "{body}"
    );

    // 正常回報三種受阻：T01 等待 user、T02 等待 leader、T03 未分類。
    let (ok, out) = team_cmd(
        &backend,
        &dev,
        &format!(
            "report --task {t1_code} --status blocked --summary 需要确认需求 --waiting-on user"
        ),
    )
    .await;
    assert!(ok, "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &dev,
        &format!(
            "report --task {t2_code} --status blocked --summary 等统筹决策 --waiting-on leader"
        ),
    )
    .await;
    assert!(ok, "{out}");
    let (ok, out) = team_cmd(
        &backend,
        &dev,
        &format!("report --task {t3_code} --status blocked --summary 旧式受阻"),
    )
    .await;
    assert!(ok, "{out}");

    // 5. 檢查 `/flow` 投影結果。
    let flow = backend.ok("GET", &flow_path, None).await;
    assert_eq!(flow["capabilities"]["reviewTargets"], true);
    assert_eq!(flow["capabilities"]["blockedReasons"], true);
    assert_eq!(
        flow["summary"]["userPending"],
        json!({"items": 1, "targets": 1, "unknownTargets": 0})
    );
    assert_eq!(
        flow["summary"]["blocked"],
        json!({"explicit": 2, "unclassified": 1, "waitingUser": 1})
    );

    let find_req = |rid: &str| {
        flow["requirements"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == rid)
            .unwrap()
    };
    let r1 = find_req("R1");
    let r2 = find_req("R2");
    let r3 = find_req("R3");
    assert_eq!(r1["attention"], "userPending");
    assert_eq!(r2["attention"], "blocked");
    assert_eq!(r3["attention"], "blocked");

    let rev_node = flow_node(r1, &format!("task:{r1_code}"));
    assert_eq!(rev_node["stage"], "review");
    assert_eq!(rev_node["reviewOf"], format!("task:{t1_code}"));
    assert_eq!(rev_node["reviewOfCode"], t1_code);
    assert_eq!(rev_node["reviewTargetSource"], "recorded");
    assert_eq!(rev_node["state"], "queued");
    assert_eq!(r1["stages"]["review"]["state"], "queued");

    let rework_rev = flow_node(r1, &format!("task:{r1_rework}"));
    assert_eq!(rework_rev["reviewOf"], format!("task:{t1_code}"));
    assert_eq!(rework_rev["stage"], "review");

    let rev2_node = flow_node(r2, &format!("task:{r2_code}"));
    assert_eq!(rev2_node["reviewOf"], format!("task:{t2_code}"));
    assert_eq!(rev2_node["stage"], "review");

    let wait_of = |code: &str| {
        flow["waits"]
            .as_array()
            .unwrap()
            .iter()
            .find(|w| w["id"] == format!("blocked:{code}"))
            .unwrap()
    };
    assert_eq!(wait_of(&t1_code)["waitingOn"], "user");
    assert_eq!(wait_of(&t1_code)["userPending"], true);
    assert_eq!(wait_of(&t2_code)["waitingOn"], "leader");
    assert_eq!(wait_of(&t2_code)["userPending"], false);
    assert!(wait_of(&t3_code).get("waitingOn").is_none());
    assert_eq!(wait_of(&t3_code)["userPending"], false);

    backend.end(&leader).await;
    backend.end(&dev).await;
    backend.end(&reviewer).await;
}

/// 交付記錄：統筹用 `team deliver` 記下交付，成員不能記；需求、批次改狀態時寫變更事件；
/// 流程頁把任務完成、合入、關閉與交付分開給，已合入、沒有記錄的寫「未记录交付」。
#[tokio::test(flavor = "multi_thread")]
async fn leader_records_deliveries_and_status_changes_for_the_flow() {
    let backend = crate::teams::Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "交付记录",
            false,
            &[("统筹", false), ("成员", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let flow_path = format!("/teams/{team}/flow");
    leader_ok(&backend, &leader, "requirement add --title Windows端支持").await;
    leader_ok(&backend, &leader, "requirement add --title 安装包").await;
    leader_ok(
        &backend,
        &leader,
        "batch open --title 内核 --requirement R1",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "batch open --title 安装 --requirement R2",
    )
    .await;
    leader_ok(
        &backend,
        &leader,
        "assign --to 成员 --title 内核任务 --requirement R1 --batch B1",
    )
    .await;
    let member = backend.tasks(&team).await[0]["assigneeSessionId"]
        .as_str()
        .unwrap()
        .to_string();

    // 1. 沒有交付記錄：與之前的快照相同。
    let plain = backend.ok("GET", &flow_path, None).await;
    assert_eq!(plain["capabilities"]["deliveryRecords"], false);
    assert_eq!(plain["deliveries"], json!([]));
    assert!(plain["requirements"]
        .as_array()
        .unwrap()
        .iter()
        .all(|r| r.get("milestones").is_none()));

    // 2. 被拒的寫入不改內容。
    let (ok, out) = team_cmd(
        &backend,
        &member,
        "deliver --requirement R1 --kind released --ref v0.42.0",
    )
    .await;
    assert!(!ok && out.contains("只有统筹可以记录交付"), "{out}");
    for (args, message) in [
        (
            "deliver --requirement R1 --kind merged --ref v1",
            "交付种类只能是",
        ),
        (
            "deliver --requirement R9 --kind released --ref v1",
            "找不到需求 R9",
        ),
        (
            "deliver --requirement R1 --batch B2 --kind released --ref v1",
            "批次 B2 属于需求 R2，与需求 R1 不同",
        ),
    ] {
        let (ok, out) = team_cmd(&backend, &leader, args).await;
        assert!(!ok && out.contains(message), "{args}：{out}");
    }
    let unchanged = backend.ok("GET", &flow_path, None).await;
    assert_eq!(unchanged["digest"], plain["digest"]);

    // 3. 批次改狀態寫事件，需求的最後事件跟著變；只改標題不寫。
    leader_ok(&backend, &leader, "batch set --id B1 --title 内核（改）").await;
    let renamed = backend.ok("GET", &flow_path, None).await;
    assert_eq!(renamed["lastSeq"], plain["lastSeq"]);
    leader_ok(&backend, &leader, "batch set --id B1 --status integrating").await;
    leader_ok(
        &backend,
        &leader,
        "batch set --id B1 --status merged --merged a1b2c3d4",
    )
    .await;
    let merged = backend.ok("GET", &flow_path, None).await;
    let r1 = merged["requirements"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == "R1")
        .unwrap();
    assert_eq!(r1["lastEventSeq"], merged["lastSeq"]);
    assert_eq!(r1["stages"]["deliver"]["state"], "done");
    assert!(r1.get("milestones").is_none());
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let texts: Vec<&str> = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "batch_update")
        .map(|e| e["payload"]["text"].as_str().unwrap())
        .collect();
    assert_eq!(
        texts,
        vec![
            "批次 B1「内核（改）」：进行中 → 整合中",
            "批次 B1「内核（改）」：整合中 → 已合入（a1b2c3d）",
        ]
    );

    // 4. 記下交付；同一筆再記回原編號。
    let out = leader_ok(
        &backend,
        &leader,
        "deliver --requirement R1 --batch B1 --kind 发布 --ref v0.42.0 --note 首个版本",
    )
    .await;
    assert!(
        out.contains("已记录交付 DL1：需求 R1 · 批次 B1 · 发布 · v0.42.0"),
        "{out}"
    );
    let out = leader_ok(
        &backend,
        &leader,
        "deliver --requirement R1 --batch B1 --kind released --ref v0.42.0",
    )
    .await;
    assert!(out.contains("已有相同的交付记录 DL1"), "{out}");
    leader_ok(&backend, &leader, "requirement set --id R2 --status done").await;

    let recorded = backend.ok("GET", &flow_path, None).await;
    assert_eq!(recorded["capabilities"]["deliveryRecords"], true);
    let deliveries = recorded["deliveries"].as_array().unwrap();
    assert_eq!(deliveries.len(), 1);
    assert_eq!(
        (
            &deliveries[0]["id"],
            &deliveries[0]["requirementId"],
            &deliveries[0]["batchId"],
            &deliveries[0]["kind"],
            &deliveries[0]["ref"],
            &deliveries[0]["note"],
            &deliveries[0]["createdBy"],
        ),
        (
            &json!("DL1"),
            &json!("R1"),
            &json!("B1"),
            &json!("released"),
            &json!("v0.42.0"),
            &json!("首个版本"),
            &json!(leader),
        )
    );
    let r1 = &recorded["requirements"][0];
    assert_eq!(r1["id"], "R1");
    assert_eq!(r1["milestones"]["merged"]["state"], "done");
    assert_eq!(r1["milestones"]["merged"]["batches"], json!(["B1"]));
    assert_eq!(r1["milestones"]["closed"]["state"], "open");
    assert_eq!(r1["milestones"]["delivered"]["state"], "recorded");
    assert_eq!(r1["milestones"]["delivered"]["records"], json!(["DL1"]));
    assert_eq!(r1["milestones"]["tasks"]["state"], "open");
    // R2 已完成、沒有交付記錄：「未记录交付」。
    let r2 = recorded["ended"]["requirements"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == "R2")
        .unwrap();
    assert_eq!(r2["milestones"]["closed"]["state"], "done");
    assert_eq!(r2["milestones"]["delivered"]["state"], "notRecorded");
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert!(detail["events"].as_array().unwrap().iter().any(|e| {
        e["kind"] == "requirement_update"
            && e["payload"]["text"] == "需求 R2「安装包」：开放 → 已完成"
            && e["sessionId"] == leader.as_str()
    }));
}
