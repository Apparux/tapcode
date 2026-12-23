//! 移除專案（`DELETE /api/v1/projects/{id}`）整合測試。
//!
//! 背景說明：移除專案時若個別列或連線異常，須清楚區分真實資料形狀與防禦性容錯——標準列皆通過
//! `json_valid`、均為標準 UUID、皆可嚴格反序列化為 `SessionInfo`，且 root 專案無團隊關聯；尚不能排除的僅有：
//! (a) 請求未進到這台後端的 `remove_project`（例如連線中斷、重啟空檔或送往離線空間）；
//! (b) 迴圈第一筆 `delete_session` 發生 SQLite 錯誤。
//!
//! 本檔案將測試明確區分為：
//! 1. 正式環境真實資料形狀測試（全部有效 JSON 與標準 UUID，涵蓋附屬終端 rowid 小於重新連接後主會話 rowid、
//!    主會話仍在執行與主會話已退出僅剩附屬終端在執行兩種順序、保管程序清空與完整日誌紀錄）；
//! 2. 防禦性容錯測試（人為構造損壞 JSON 列、舊格式欄位與非標準 UUID，僅作為防禦措施，作為防禦性保護）；
//! 3. 部分會話刪除失敗（含執行中會話刪除失敗）的 409 明細、程序終止與日誌測試；
//! 4. 建立／接替會話與開啟附屬終端時對舊版用戶端過期 `replaces` 的鎖內相容清空，以及對已移除專案的鎖內阻擋測試。
#![cfg(unix)]

use crate::common;

use reqwest::Method;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use uuid::Uuid;

struct Backend {
    inner: common::TestBackend,
    home: tempfile::TempDir,
}

impl std::ops::Deref for Backend {
    type Target = common::TestBackend;
    fn deref(&self) -> &Self::Target {
        &self.inner
    }
}

impl Backend {
    fn start() -> Self {
        let inner = common::TestBackend::start_with(|cmd, data_dir| {
            let home = data_dir.join(".test-home");
            let bin = data_dir.join(".test-bin");
            fs::create_dir_all(&home).unwrap();
            fs::create_dir_all(&bin).unwrap();
            for cli in ["claude", "codex", "agy"] {
                let script = bin.join(cli);
                let pid_file = data_dir.join(format!("{cli}.pid"));
                fs::write(
                    &script,
                    format!(
                        "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"1.0.0\"; exit 0; fi\necho $$ > '{}'\nexec /bin/sh -c 'trap \"exit 0\" TERM HUP INT; while :; do sleep 1; done'\n",
                        pid_file.display()
                    ),
                )
                .unwrap();
                fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
            }
            let path_env = format!(
                "{}:{}",
                bin.display(),
                std::env::var("PATH").unwrap_or_default()
            );
            cmd.env("HOME", &home)
                .env("PATH", path_env)
                .env_remove("CODEX_HOME")
                .env_remove("CLAUDE_CONFIG_DIR")
                .env_remove("ANTHROPIC_API_KEY")
                .env_remove("DISABLE_TELEMETRY");
        });
        let home = tempfile::tempdir_in(inner.data_dir()).unwrap();
        Self { inner, home }
    }

    fn db(&self) -> Connection {
        let conn = Connection::open(self.data.path().join("tap-code.sqlite3")).unwrap();
        conn.busy_timeout(Duration::from_secs(5)).unwrap();
        conn
    }

    fn log_contents(&self) -> String {
        fs::read_to_string(self.data.path().join("logs/tap-code.log")).unwrap_or_default()
    }

    fn has_holder_processes(&self) -> bool {
        let pattern = format!("{} hold", self.data.path().display());
        Command::new("pgrep")
            .args(["-f", "--", &pattern])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    fn api(&self, path: &str) -> String {
        format!("http://{}/api/v1{path}", self.address)
    }

    async fn call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut request = reqwest::Client::new()
            .request(method, self.api(path))
            .bearer_auth(&self.token);
        if let Some(body) = body {
            request = request
                .header("content-type", "application/json")
                .body(body.to_string());
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        let bytes = response.bytes().await.unwrap();
        (
            status,
            serde_json::from_slice(&bytes)
                .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into_owned())),
        )
    }
}

fn wait_until(timeout: Duration, mut cond: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if cond() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    cond()
}

struct ProductionShapeProject {
    project_id: String,
    project_dir: std::path::PathBuf,
    main_codex_id: String,
    main_codex_pid: u32,
    companion_shell_id: String,
    claude_chain_ids: Vec<String>,
    other_project_session_id: String,
}

/// 建立符合正式環境真實形狀的專案資料（全部有效 JSON、全部標準 UUID）：
/// - 四條 `replaces` 長鏈（claude 11、codex 10、shell 10、agy 10，共 41 筆已結束／已中斷紀錄，含隱藏與置頂）；
/// - 先啟動一筆 codex 舊執行並在其下開啟附屬終端，接著讓舊執行結束、以 `replaces` 重新開啟新 codex 主會話：
///   後端自動將執行中的附屬終端改掛到新主會話，使附屬終端在 `sessions` 表的 `rowid` 小於主會話 `rowid`（還原正式庫順序）。
/// - 共計：41 + 1（剛結束的舊 codex）+ 1（附屬終端，rowid 較小）+ 1（新主會話，rowid 較大）= 44 筆會話。
async fn seed_production_shape_project(backend: &Backend, name: &str) -> ProductionShapeProject {
    let project_dir = backend.home.path().join(format!("{name}-dir"));
    fs::create_dir_all(&project_dir).unwrap();
    fs::write(project_dir.join("keep.txt"), "kept").unwrap();
    let (code, proj) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": name, "path": project_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(code, 201, "create project: {proj}");
    let project_id = proj["id"].as_str().unwrap().to_string();

    let other_dir = backend.home.path().join(format!("{name}-other"));
    fs::create_dir_all(&other_dir).unwrap();
    let (code, other_proj) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": "other", "path": other_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(code, 201);
    let other_project_id = other_proj["id"].as_str().unwrap().to_string();

    let mut claude_chain_ids = Vec::new();
    let mut last_codex = None::<String>;
    let other_project_session_id = Uuid::new_v4().to_string();

    {
        let conn = backend.db();
        for (agent, count) in [("claude", 11), ("codex", 10), ("shell", 10), ("agy", 10)] {
            let mut prev = None::<String>;
            for idx in 0..count {
                let id = Uuid::new_v4().to_string();
                let status = if idx % 3 == 1 {
                    "interrupted"
                } else {
                    "exited"
                };
                let data = json!({
                    "id": id,
                    "projectId": project_id,
                    "title": format!("{name} · {agent} #{idx}"),
                    "agent": agent,
                    "executable": agent,
                    "args": [],
                    "createdAt": 1700000000000u64 + (idx as u64) * 1000,
                    "status": status,
                    "exitCode": if status == "exited" { Some(0) } else { None::<u32> },
                    "replaces": prev,
                    "interruptedAt": if status == "interrupted" { Some(1700000000500u64) } else { None::<u64> },
                });
                conn.execute(
                    "INSERT INTO sessions VALUES (?1, ?2)",
                    params![id, data.to_string()],
                )
                .unwrap();
                if idx == 0 {
                    conn.execute(
                        "INSERT INTO session_hidden VALUES (?1, 1700000001000)",
                        params![id],
                    )
                    .unwrap();
                }
                if idx == 2 {
                    conn.execute(
                        "INSERT INTO session_pins VALUES (?1, 1700000002000)",
                        params![id],
                    )
                    .unwrap();
                }
                if agent == "claude" {
                    claude_chain_ids.push(id.clone());
                }
                prev = Some(id);
            }
            if agent == "codex" {
                last_codex = prev;
            }
        }

        conn.execute(
            "INSERT INTO sessions VALUES (?1, ?2)",
            params![
                other_project_session_id,
                json!({
                    "id": other_project_session_id,
                    "projectId": other_project_id,
                    "title": "other · Claude",
                    "agent": "claude",
                    "executable": "claude",
                    "args": [],
                    "createdAt": 1700000009000u64,
                    "status": "exited",
                    "exitCode": 0
                })
                .to_string()
            ],
        )
        .unwrap();
    }

    let pid_file = backend.data.path().join("codex.pid");
    let _ = fs::remove_file(&pid_file);

    // 第 42 筆：先開上一輪 codex 會話。
    let (code, old_codex) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "codex",
                "args": [],
                "replaces": last_codex,
            })),
        )
        .await;
    assert_eq!(code, 201, "launch old codex: {old_codex}");
    let old_codex_id = old_codex["id"].as_str().unwrap().to_string();
    assert!(wait_until(Duration::from_secs(30), || pid_file.is_file()));
    let old_pid: i32 = fs::read_to_string(&pid_file)
        .unwrap()
        .trim()
        .parse()
        .unwrap();

    // 第 43 筆：在舊 codex 底下開啟附屬終端（此時附屬終端取得較小的 rowid）。
    let (code, shell) = backend
        .call(
            Method::POST,
            &format!("/sessions/{old_codex_id}/shells"),
            Some(json!({})),
        )
        .await;
    assert_eq!(code, 201, "open companion shell: {shell}");
    let companion_shell_id = shell["id"].as_str().unwrap().to_string();

    // 讓舊 codex 程序自然退出（附屬終端保持執行中），再以 `replaces: old_codex_id` 開啟新主會話（第 44 筆）。
    let _ = fs::remove_file(&pid_file);
    unsafe {
        libc::kill(old_pid, libc::SIGTERM);
    }
    assert!(
        wait_until(Duration::from_secs(30), || {
            !Path::new(&format!("/proc/{old_pid}")).exists()
        }),
        "old codex process {old_pid} did not exit"
    );

    let (code, running_codex) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "codex",
                "args": [],
                "replaces": old_codex_id,
            })),
        )
        .await;
    assert_eq!(code, 201, "relaunch codex replacing old: {running_codex}");
    let main_codex_id = running_codex["id"].as_str().unwrap().to_string();
    assert!(wait_until(Duration::from_secs(30), || pid_file.is_file()));
    let main_codex_pid: u32 = fs::read_to_string(&pid_file)
        .unwrap()
        .trim()
        .parse()
        .unwrap();

    // 核對正式環境的 rowid 順序與改掛關係：附屬終端 rowid < 主會話 rowid，且 parent 已改掛至 main_codex_id。
    {
        let conn = backend.db();
        let (shell_rowid, shell_parent): (i64, String) = conn
            .query_row(
                "SELECT rowid, json_extract(data,'$.parent') FROM sessions WHERE id = ?1",
                [&companion_shell_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        let main_rowid: i64 = conn
            .query_row(
                "SELECT rowid FROM sessions WHERE id = ?1",
                [&main_codex_id],
                |r| r.get(0),
            )
            .unwrap();
        assert!(
            shell_rowid < main_rowid,
            "expected companion shell rowid ({shell_rowid}) < main session rowid ({main_rowid})"
        );
        assert_eq!(shell_parent, main_codex_id);
    }

    ProductionShapeProject {
        project_id,
        project_dir,
        main_codex_id,
        main_codex_pid,
        companion_shell_id,
        claude_chain_ids,
        other_project_session_id,
    }
}

#[tokio::test]
async fn remove_project_handles_production_rowid_order_and_exited_parent_with_running_companion() {
    let backend = Backend::start();

    // 0) 移除不存在的專案回 404 並寫入日誌。
    let missing_id = Uuid::new_v4().to_string();
    let (ncode, _) = backend
        .call(Method::DELETE, &format!("/projects/{missing_id}"), None)
        .await;
    assert_eq!(ncode, 404);
    assert!(
        wait_until(Duration::from_secs(30), || {
            let log = backend.log_contents();
            log.contains(&format!("收到移除项目请求（{missing_id}）"))
                && log.contains(&format!("移除项目失败（{missing_id}，等待锁 "))
                && log.contains("项目不存在")
        }),
        "expected 404 and lock wait logged, got:\n{}",
        backend.log_contents()
    );

    // 1) 情境一：附屬終端 rowid < 主會話 rowid，且主會話與附屬終端皆在執行中（派工當下狀態）。
    let active_proj = seed_production_shape_project(&backend, "root").await;
    let (code, body) = backend
        .call(
            Method::DELETE,
            &format!("/projects/{}", active_proj.project_id),
            None,
        )
        .await;
    assert_eq!(code, 200, "delete active production-shape project: {body}");
    assert_eq!(body["sessions"], 44);

    let remaining: i64 = backend
        .db()
        .query_row(
            "SELECT COUNT(*) FROM sessions WHERE json_extract(data,'$.projectId') = ?1",
            [&active_proj.project_id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(remaining, 0);
    assert!(
        wait_until(Duration::from_secs(30), || {
            !Path::new(&format!("/proc/{}", active_proj.main_codex_pid)).exists()
                && !backend.has_holder_processes()
        }),
        "processes or holder still alive after removing active project"
    );
    assert!(active_proj.project_dir.join("keep.txt").is_file());
    assert!(
        wait_until(Duration::from_secs(30), || {
            let log = backend.log_contents();
            log.contains(&format!("收到移除项目请求（{}）", active_proj.project_id))
                && log.contains(&format!(
                    "开始移除项目「root」（{}）：44 个会话（等待锁 ",
                    active_proj.project_id
                ))
                && log.contains(&format!(
                    "已移除项目「root」（{}）及 44 个会话",
                    active_proj.project_id
                ))
        }),
        "expected request, start and completion logs, got:\n{}",
        backend.log_contents()
    );

    // 2) 情境二：附屬終端 rowid < 主會話 rowid，且主會話已自行退出、只剩附屬終端仍在執行中（正式庫現況）。
    let exited_main_proj = seed_production_shape_project(&backend, "root-exited-main").await;
    unsafe {
        libc::kill(exited_main_proj.main_codex_pid as i32, libc::SIGTERM);
    }
    assert!(
        wait_until(Duration::from_secs(30), || {
            !Path::new(&format!("/proc/{}", exited_main_proj.main_codex_pid)).exists()
        }),
        "main codex did not exit"
    );
    // 等待後端將主會話狀態寫為 exited，同時確認附屬終端仍在執行（保管程序仍在）。
    let mut main_marked_exited = false;
    for _ in 0..600 {
        let (_, list) = backend.call(Method::GET, "/sessions", None).await;
        if list
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["id"] == exited_main_proj.main_codex_id && s["status"] == "exited")
        {
            main_marked_exited = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        main_marked_exited,
        "main codex session did not reach exited"
    );
    let (_, shells) = backend
        .call(
            Method::GET,
            &format!("/sessions/{}/shells", exited_main_proj.main_codex_id),
            None,
        )
        .await;
    assert_eq!(shells[0]["id"], exited_main_proj.companion_shell_id);
    assert_eq!(shells[0]["status"], "running");
    assert!(backend.has_holder_processes());

    let (code2, body2) = backend
        .call(
            Method::DELETE,
            &format!("/projects/{}", exited_main_proj.project_id),
            None,
        )
        .await;
    assert_eq!(code2, 200, "delete exited-main project: {body2}");
    assert_eq!(body2["sessions"], 44);
    assert!(
        wait_until(Duration::from_secs(30), || !backend.has_holder_processes()),
        "companion shell holder process still alive after 30s"
    );

    let (ocode, _) = backend
        .call(
            Method::GET,
            &format!("/sessions/{}", exited_main_proj.other_project_session_id),
            None,
        )
        .await;
    assert_eq!(ocode, 200);
}

/// 防禦性容錯測試（人為造出損壞 JSON、舊格式欄位與非標準 UUID，作為防禦措施，並非本次正式環境失敗的原因）。
#[tokio::test]
async fn remove_project_defensively_cleans_legacy_schema_non_uuid_and_ignores_unrelated_corrupt_row(
) {
    let backend = Backend::start();
    let project_dir = backend.home.path().join("defensive-proj");
    fs::create_dir_all(&project_dir).unwrap();
    let (code, proj) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": "defensive", "path": project_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(code, 201);
    let project_id = proj["id"].as_str().unwrap().to_string();

    {
        let conn = backend.db();
        let legacy_bad_schema = Uuid::new_v4().to_string();
        conn.execute(
            "INSERT INTO sessions VALUES (?1, ?2)",
            params![
                legacy_bad_schema,
                json!({
                    "id": legacy_bad_schema,
                    "projectId": project_id,
                    "title": "旧版退出记录",
                    "agent": "codex",
                    "executable": "codex",
                    "args": [],
                    "createdAt": 1699000000000u64,
                    "status": "exited",
                    "exitCode": -1
                })
                .to_string()
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO sessions VALUES (?1, ?2)",
            params![
                "legacy-non-uuid-item",
                json!({
                    "id": "legacy-non-uuid-item",
                    "projectId": project_id,
                    "title": "非标准标识记录",
                    "agent": "shell",
                    "executable": "/bin/sh",
                    "args": [],
                    "createdAt": 1698000000000u64,
                    "status": "exited",
                    "exitCode": 0
                })
                .to_string()
            ],
        )
        .unwrap();
        // 人為插入一列與該專案無關的損壞 JSON，確認 `project_sessions` 的 `json_valid` 防禦不會使查詢崩潰。
        conn.execute(
            "INSERT INTO sessions VALUES ('unrelated-corrupt-json', '{broken')",
            [],
        )
        .unwrap();
    }

    let (code, body) = backend
        .call(Method::DELETE, &format!("/projects/{project_id}"), None)
        .await;
    assert_eq!(code, 200, "defensive delete project: {body}");
    assert_eq!(body["sessions"], 2);
}

#[tokio::test]
async fn remove_project_partial_failure_deletes_rest_keeps_project_stops_running_and_reports_details(
) {
    let backend = Backend::start();
    let seeded = seed_production_shape_project(&backend, "root").await;

    // 同時建立屬於該專案的團隊，確認部分失敗保留專案時團隊不會被誤刪，重試全部刪完後團隊一併清理。
    let (tcode, team) = backend
        .call(
            Method::POST,
            "/teams",
            Some(json!({
                "name": "root 团队",
                "projectId": seeded.project_id,
                "leadSessionId": seeded.main_codex_id,
                "autoWorktree": false,
                "members": [
                    { "displayName": "统筹", "agent": "codex", "useWorktree": false },
                    { "displayName": "成员", "agent": "claude", "useWorktree": false }
                ]
            })),
        )
        .await;
    assert_eq!(tcode, 201, "create team: {team}");

    // 阻擋兩筆會話刪除：一筆已結束（claude 鏈頭），一筆正在執行中（main_codex_id）。
    let blocked_ended = seeded.claude_chain_ids[0].clone();
    let blocked_running = seeded.main_codex_id.clone();
    {
        let conn = backend.db();
        conn.execute_batch(&format!(
            "CREATE TRIGGER block_two_sessions BEFORE DELETE ON sessions \
             WHEN OLD.id IN ('{blocked_ended}', '{blocked_running}') \
             BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END;"
        ))
        .unwrap();
    }

    let (code, body) = backend
        .call(
            Method::DELETE,
            &format!("/projects/{}", seeded.project_id),
            None,
        )
        .await;
    assert_eq!(
        code, 409,
        "expected 409 partial failure, got {code}: {body}"
    );
    let error_msg = body["error"].as_str().unwrap_or_default();
    assert!(
        error_msg.contains("已删除 42 个会话") && error_msg.contains("仍有 2 个会话未能删除"),
        "unexpected error message: {error_msg}"
    );
    assert!(
        error_msg.contains("数据库写入失败：disk I/O error"),
        "error message missing prefixed reason: {error_msg}"
    );

    let removed_ids: Vec<&str> = body["removed"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert_eq!(removed_ids.len(), 42);
    assert!(removed_ids.contains(&seeded.companion_shell_id.as_str()));

    let failed_items = body["failed"].as_array().unwrap();
    assert_eq!(failed_items.len(), 2);
    let failed_ids: Vec<&str> = failed_items
        .iter()
        .filter_map(|item| item["id"].as_str())
        .collect();
    assert!(failed_ids.contains(&blocked_ended.as_str()));
    assert!(failed_ids.contains(&blocked_running.as_str()));

    // 執行中的會話雖資料庫紀錄刪除受阻，其 CLI 與附屬終端程序均已終止。
    assert!(
        wait_until(Duration::from_secs(30), || {
            !Path::new(&format!("/proc/{}", seeded.main_codex_pid)).exists()
                && !backend.has_holder_processes()
        }),
        "running session or holder process still alive after partial failure"
    );

    // 專案在會話未全部清空前仍保留於 projects 表，資料庫中僅剩這 2 筆未刪會話。
    let remaining: i64 = backend
        .db()
        .query_row(
            "SELECT COUNT(*) FROM sessions WHERE json_extract(data,'$.projectId') = ?1",
            [&seeded.project_id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(remaining, 2);
    let (_, projects) = backend.call(Method::GET, "/projects", None).await;
    let project_ids: Vec<&str> = projects
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|p| p["id"].as_str())
        .collect();
    assert!(project_ids.contains(&seeded.project_id.as_str()));

    assert!(
        wait_until(Duration::from_secs(30), || {
            let log = backend.log_contents();
            log.contains("开始移除项目「root」")
                && log.contains("移除项目失败")
                && log.contains("数据库写入失败：disk I/O error")
        }),
        "expected start and failure written to tap-code.log, got:\n{}",
        backend.log_contents()
    );

    // 解除阻擋後再次移除專案，剩餘 2 筆會話、專案與團隊一併移除乾淨，並寫入成功日誌。
    backend
        .db()
        .execute_batch("DROP TRIGGER block_two_sessions;")
        .unwrap();
    let (code2, body2) = backend
        .call(
            Method::DELETE,
            &format!("/projects/{}", seeded.project_id),
            None,
        )
        .await;
    assert_eq!(code2, 200, "retry delete failed: {body2}");
    assert_eq!(body2["sessions"], 2);
    let (_, teams) = backend.call(Method::GET, "/teams", None).await;
    assert!(teams["teams"].as_array().unwrap().is_empty());
    assert!(
        wait_until(Duration::from_secs(30), || {
            backend.log_contents().contains(&format!(
                "已移除项目「root」（{}）及 2 个会话",
                seeded.project_id
            ))
        }),
        "expected retry completion logged, got:\n{}",
        backend.log_contents()
    );
}

#[tokio::test]
async fn launch_drops_stale_replaces_for_http_clients_and_rejects_missing_project() {
    let backend = Backend::start();
    let project_dir = backend.home.path().join("guard-proj");
    fs::create_dir_all(&project_dir).unwrap();
    let (code, proj) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": "guard", "path": project_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(code, 201);
    let project_id = proj["id"].as_str().unwrap().to_string();

    // 1) 舊版用戶端從「接着之前的对话」帶著已刪除會話 ID 的過期 `replaces` 建立新會話時：
    //    HTTP 接口在鎖內先把過期 `replaces` 清成 `None` 當作新會話放行，不建立指向孤兒紀錄的關聯。
    let deleted_session_id = Uuid::new_v4().to_string();
    let (scode, sbody) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "codex",
                "args": [],
                "replaces": deleted_session_id,
            })),
        )
        .await;
    assert_eq!(
        scode, 201,
        "expected 201 dropping deleted replaces: {sbody}"
    );
    assert!(
        sbody["replaces"].is_null(),
        "stale replaces must be cleared: {sbody}"
    );
    let session_in_removed_project = sbody["id"].as_str().unwrap().to_string();

    // 2) `replaces` 指向一筆屬於已不存在舊專案的殘留孤兒會話時，同樣清空 `replaces` 作為有效專案的新會話放行。
    let orphan_id = Uuid::new_v4().to_string();
    backend
        .db()
        .execute(
            "INSERT INTO sessions VALUES (?1, ?2)",
            params![
                orphan_id,
                json!({
                    "id": orphan_id,
                    "projectId": "missing-old-project",
                    "title": "旧项目残留记录",
                    "agent": "codex",
                    "executable": "codex",
                    "args": [],
                    "createdAt": 1699000000000u64,
                    "status": "exited",
                    "exitCode": 0
                })
                .to_string()
            ],
        )
        .unwrap();
    let (ocode, obody) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "codex",
                "args": [],
                "replaces": orphan_id,
            })),
        )
        .await;
    assert_eq!(ocode, 201, "expected 201 dropping orphan replaces: {obody}");
    assert!(
        obody["replaces"].is_null(),
        "orphan replaces must be cleared: {obody}"
    );

    // 3) 對已刪除的主會話開啟附屬終端仍嚴格拒絕。
    let (sh_code, sh_body) = backend
        .call(
            Method::POST,
            &format!("/sessions/{deleted_session_id}/shells"),
            Some(json!({})),
        )
        .await;
    assert_eq!(sh_code, 400, "expected 400 for deleted parent: {sh_body}");
    assert!(sh_body["error"]
        .as_str()
        .unwrap_or_default()
        .contains("会话不存在"));

    // 4) 移除專案後，針對該專案建立會話回報项目不存在。
    let (dcode, _) = backend
        .call(Method::DELETE, &format!("/projects/{project_id}"), None)
        .await;
    assert_eq!(dcode, 200);
    let (pcode, pbody) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "codex",
                "args": [],
            })),
        )
        .await;
    assert_eq!(pcode, 400);
    assert!(pbody["error"]
        .as_str()
        .unwrap_or_default()
        .contains("项目不存在"));

    // 5) 移除專案後從「接着之前的对话」重新將同一目錄添加為專案，前端照常送出剛隨舊專案被刪除的 `replaces`：
    //    後端自動將已不存在的 `replaces` 清為 `None` 並成功建立新會話。
    let (rcode, readded) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": "guard", "path": project_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(rcode, 201);
    let readded_id = readded["id"].as_str().unwrap();
    let (lcode, lbody) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": readded_id,
                "agent": "codex",
                "args": [],
                "replaces": session_in_removed_project,
            })),
        )
        .await;
    assert_eq!(
        lcode, 201,
        "expected 201 resuming after project re-added: {lbody}"
    );
    assert!(
        lbody["replaces"].is_null(),
        "replaces of deleted project session must be cleared: {lbody}"
    );
}
