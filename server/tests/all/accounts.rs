//! 本機 CLI 獨立設定檔目錄多帳號 HTTP 端到端測試（全程使用假 HOME 與合成檔案，不碰真實憑據）。

#![cfg(target_os = "linux")]

use crate::common;

use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
use tap_code_server::storage::{now, AgentAccountRow, AgentAccountSlotRow, Store};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

struct TestBackend {
    child: Child,
    address: String,
    token: String,
    _reaper: common::HolderReaper,
    data: tempfile::TempDir,
    home: tempfile::TempDir,
}

impl TestBackend {
    fn prepare() -> (
        tempfile::TempDir,
        tempfile::TempDir,
        String,
        common::HolderReaper,
    ) {
        let data = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let reaper = common::HolderReaper::new(data.path());
        reaper.watch_dir(home.path());
        let dir = data.path().to_str().unwrap().to_string();
        let created = Command::new(SERVER)
            .args(["--data-dir", &dir, "token", "create"])
            .env("HOME", home.path())
            .env("XDG_CONFIG_HOME", home.path().join(".config"))
            .env_remove("CODEX_HOME")
            .env_remove("CLAUDE_CONFIG_DIR")
            .output()
            .unwrap();
        assert!(created.status.success(), "建立測試憑據失敗");
        let token: Value = serde_json::from_slice(&created.stdout).unwrap();
        let token = token["token"].as_str().unwrap().to_string();
        (data, home, token, reaper)
    }

    fn spawn(
        data: tempfile::TempDir,
        home: tempfile::TempDir,
        token: String,
        reaper: common::HolderReaper,
    ) -> Self {
        let (child, address) = Self::launch(data.path(), home.path());
        Self {
            child,
            address,
            token,
            _reaper: reaper,
            data,
            home,
        }
    }

    fn restart(&mut self) {
        self.child.kill().unwrap();
        self.child.wait().unwrap();
        (self.child, self.address) = Self::launch(self.data.path(), self.home.path());
    }

    fn launch(data: &Path, home: &Path) -> (Child, String) {
        let dir = data.to_str().unwrap().to_string();
        let xdg = home.join(".config");
        let mut child = Command::new(SERVER)
            .args(["--data-dir", &dir, "serve", "--listen", "127.0.0.1:0"])
            .env_remove("TAP_CODE_SESSION")
            .env("HOME", home)
            .env_remove("TAP_CODE_HOLD")
            .env("XDG_CONFIG_HOME", &xdg)
            .env_remove("CODEX_HOME")
            .env_remove("CLAUDE_CONFIG_DIR")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let address = loop {
            let line = lines.next().expect("server exited").unwrap();
            if let Some(at) = line.find("http://127.0.0.1:") {
                break line[at + "http://".len()..].trim().to_string();
            }
        };
        std::thread::spawn(move || lines.for_each(drop));
        (child, address)
    }

    fn agy_default_token_path(&self) -> PathBuf {
        self.home
            .path()
            .join(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    fn agy_profile_dir(&self, account_id: &str) -> PathBuf {
        self.data
            .path()
            .join("accounts/agy")
            .join(account_id)
            .join("profile")
    }

    fn agy_profile_token_path(&self, account_id: &str) -> PathBuf {
        self.agy_profile_dir(account_id)
            .join("antigravity-cli/antigravity-oauth-token")
    }

    fn agy_scope_path(&self) -> PathBuf {
        self.home
            .path()
            .join(".config/antigravity/credential-user-scope")
    }

    async fn call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut request = reqwest::Client::new()
            .request(method, format!("http://{}/api/v1{path}", self.address))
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
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }
}

impl Drop for TestBackend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Ok(paths) = fs::read_dir(self.data.path().join("holders")) {
            for path in paths.flatten().map(|entry| entry.path()) {
                if path.extension().and_then(|ext| ext.to_str()) == Some("sock") {
                    if let Ok((link, _, _)) = tap_code_server::holder::Link::connect(&path, None) {
                        let _ = link.kill();
                    }
                }
            }
        }
        // 接著由欄位順序執行 _reaper.drop()：精準確認殘留保管程序與子程序完全結束並關閉看守，再刪暫存目錄。
    }
}

fn write_bytes(path: &Path, bytes: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
}

#[tokio::test]
async fn full_profile_account_lifecycle_api_capabilities_and_binding() {
    let (data, home, token, reaper) = TestBackend::prepare();
    let secret_default = b"SYNTH_DEFAULT_TOKEN_NEVER_READ_1111";
    let secret_work = b"SYNTH_WORK_TOKEN_NEVER_READ_2222";

    // 準備假 ~/.gemini 共用設定、對話目錄與預設令牌檔。
    let default_gemini = home.path().join(".gemini");
    write_bytes(
        &default_gemini.join("antigravity-cli/antigravity-oauth-token"),
        secret_default,
    );
    write_bytes(
        &default_gemini.join("antigravity-cli/settings.json"),
        br#"{"model":"gemini-pro"}"#,
    );
    write_bytes(&default_gemini.join("AGENTS.md"), b"# shared agents");
    write_bytes(
        &default_gemini.join("antigravity-cli/brain/conv-shared/transcript.jsonl"),
        b"{}\n",
    );
    write_bytes(
        &home
            .path()
            .join(".config/antigravity/credential-user-scope"),
        b"old-scope",
    );

    let mut server = TestBackend::spawn(data, home, token, reaper);

    // 1) /api/v1/info 透過新旗標 agentAccountProfiles 宣告支援 agy，舊旗標 agentAccounts 不列 agy 以免舊前端誤寫 ~/.gemini。
    let (status, info) = server.call(Method::GET, "/info", None).await;
    assert_eq!(status, 200);
    let legacy_supported = info["capabilities"]["agentAccounts"].as_array().unwrap();
    assert!(!legacy_supported.iter().any(|v| v == "agy"), "{info}");
    let profile_supported = info["capabilities"]["agentAccountProfiles"]
        .as_array()
        .unwrap();
    assert!(profile_supported.iter().any(|v| v == "agy"), "{info}");

    // 2) 收錄預設 ~/.gemini 帳號（不讀令牌內容）。
    let (status, captured) = server
        .call(
            Method::POST,
            "/agents/agy/accounts/capture",
            Some(json!({"name": "默认账号"})),
        )
        .await;
    assert_eq!(status, 201, "{captured}");
    let default_id = captured["account"]["id"].as_str().unwrap().to_string();
    assert_eq!(captured["account"]["storageMode"], "default");
    assert_eq!(captured["account"]["status"], "active");

    // 3) 建立獨立設定檔目錄帳號，回傳官方登入命令與環境變數。
    let (status, created) = server
        .call(
            Method::POST,
            "/agents/agy/accounts",
            Some(json!({"name": "工作账号"})),
        )
        .await;
    assert_eq!(status, 201, "{created}");
    let work_id = created["account"]["id"].as_str().unwrap().to_string();
    assert_eq!(created["account"]["storageMode"], "profile");
    assert_eq!(created["account"]["status"], "needs_login");
    let work_profile = server.agy_profile_dir(&work_id);
    assert_eq!(
        created["login"]["args"],
        json!([
            "acp",
            "--gemini-dir",
            work_profile.to_string_lossy(),
            "--login"
        ])
    );
    assert_eq!(
        created["login"]["env"]["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"],
        "1"
    );
    assert!(
        fs::symlink_metadata(work_profile.join("antigravity-cli/brain"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert!(
        !fs::symlink_metadata(work_profile.join("antigravity-cli/settings.json"))
            .unwrap()
            .file_type()
            .is_symlink()
    );

    // 4) 重新取得該帳號的登入命令。
    let (status, login_prep) = server
        .call(
            Method::POST,
            &format!("/agents/agy/accounts/{work_id}/login"),
            None,
        )
        .await;
    assert_eq!(status, 200, "{login_prep}");
    assert_eq!(login_prep["login"]["args"], created["login"]["args"]);

    // 模擬官方 agy 登入寫入獨立設定檔目錄的令牌。
    write_bytes(&server.agy_profile_token_path(&work_id), secret_work);
    let default_ino = fs::metadata(server.agy_default_token_path()).unwrap().ino();
    let work_ino = fs::metadata(server.agy_profile_token_path(&work_id))
        .unwrap()
        .ino();

    // 5) 列出帳號並確認工作帳號已辨識為 parked。
    let (status, listed) = server.call(Method::GET, "/agents/agy/accounts", None).await;
    assert_eq!(status, 200);
    assert_eq!(listed["mode"], "profile_dir");
    assert!(!listed["hasLegacyFiles"].as_bool().unwrap_or(false));
    assert_eq!(
        listed["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == work_id)
            .unwrap()["status"],
        "parked"
    );

    // 6) 建立綁定工作帳號的配置，經 POST /agents/agy/account-switches 切換。
    let (status, profile_res) = server
        .call(
            Method::POST,
            "/agents/agy/profiles",
            Some(json!({"name": "工作配置", "accountId": work_id})),
        )
        .await;
    assert_eq!(status, 200, "{profile_res}");
    let profile_id = profile_res["id"].as_str().unwrap().to_string();

    let (status, sw) = server
        .call(
            Method::POST,
            "/agents/agy/account-switches",
            Some(json!({"requestId": "req-profile-1", "profileId": profile_id})),
        )
        .await;
    assert_eq!(status, 202, "{sw}");
    assert_eq!(sw["phase"], "committed");
    assert_eq!(sw["activeAccountId"], work_id);
    assert_eq!(sw["generation"], 1);
    let op_id = sw["operationId"].as_str().unwrap().to_string();

    let (status, progress) = server
        .call(
            Method::GET,
            &format!("/agents/agy/account-switches/{op_id}"),
            None,
        )
        .await;
    assert_eq!(status, 200, "{progress}");
    assert_eq!(progress["phase"], "committed");
    assert!(
        progress.get("externalAction").is_none(),
        "獨立設定檔目錄模式不影響外部終端，不得回傳 externalAction：{progress}"
    );
    assert!(
        !server.agy_scope_path().exists(),
        "切換後應清除共用 credential-user-scope 快取"
    );

    // 確認設定頁檔案清單標示目前帳號名稱。
    let (status, files_res) = server.call(Method::GET, "/agents/agy/files", None).await;
    assert_eq!(status, 200, "{files_res}");
    let settings_note = files_res[0]["note"].as_str().unwrap_or("");
    assert!(settings_note.contains("工作账号"), "{files_res}");

    // 7) 重命名並重啟後端確認狀態持久保存。
    let (status, renamed) = server
        .call(
            Method::PATCH,
            &format!("/agents/agy/accounts/{work_id}"),
            Some(json!({"name": "工作主号"})),
        )
        .await;
    assert_eq!(status, 200, "{renamed}");
    assert_eq!(renamed["account"]["name"], "工作主号");

    server.restart();
    let (status, after_restart) = server.call(Method::GET, "/agents/agy/accounts", None).await;
    assert_eq!(status, 200);
    assert_eq!(after_restart["activeAccountId"], work_id);
    assert_eq!(after_restart["generation"], 1);

    // 8) 切回預設帳號並刪除工作帳號，驗證共用 brain/ 完好且令牌檔原封不動。
    let (status, back) = server
        .call(
            Method::POST,
            &format!("/agents/agy/accounts/{default_id}/switch"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 200, "{back}");
    assert_eq!(back["activeAccountId"], default_id);

    assert_eq!(
        fs::metadata(server.agy_default_token_path()).unwrap().ino(),
        default_ino
    );
    assert_eq!(
        fs::metadata(server.agy_profile_token_path(&work_id))
            .unwrap()
            .ino(),
        work_ino
    );
    assert_eq!(
        fs::read(server.agy_default_token_path()).unwrap(),
        secret_default
    );
    assert_eq!(
        fs::read(server.agy_profile_token_path(&work_id)).unwrap(),
        secret_work
    );

    let (status, deleted) = server
        .call(
            Method::DELETE,
            &format!("/agents/agy/accounts/{work_id}"),
            None,
        )
        .await;
    assert_eq!(status, 200, "{deleted}");
    assert!(!work_profile.exists());
    assert!(server
        .home
        .path()
        .join(".gemini/antigravity-cli/brain/conv-shared/transcript.jsonl")
        .is_file());

    // 確認回應與伺服器日誌絕不含合成令牌字樣。
    let dump = format!("{captured}{created}{listed}{sw}{progress}{after_restart}{back}");
    assert!(!dump.contains("SYNTH_DEFAULT_TOKEN_NEVER_READ"));
    assert!(!dump.contains("SYNTH_WORK_TOKEN_NEVER_READ"));
}

#[tokio::test]
async fn legacy_migration_and_cleanup_over_http() {
    let (data, home, token, reaper) = TestBackend::prepare();
    write_bytes(
        &home
            .path()
            .join(".gemini/antigravity-cli/antigravity-oauth-token"),
        b"SYNTH_ACTIVE_NATIVE",
    );

    // 寫入舊版 storage_mode='legacy' 帳號紀錄與 login.pack / backup / .recovery / vault.key。
    let ts = now();
    {
        let store = Store::open(data.path()).unwrap();
        store
            .insert_agent_account(&AgentAccountRow {
                id: "acct-old-active".into(),
                cli: "agy".into(),
                name: "原活动账号".into(),
                identity_key: Some("ik-1".into()),
                format_version: 1,
                status: "active".into(),
                storage_mode: "legacy".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            })
            .unwrap();
        store
            .insert_agent_account(&AgentAccountRow {
                id: "acct-old-parked".into(),
                cli: "agy".into(),
                name: "原备用账号".into(),
                identity_key: Some("ik-2".into()),
                format_version: 1,
                status: "parked".into(),
                storage_mode: "legacy".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            })
            .unwrap();
        store
            .upsert_agent_account_slot(&AgentAccountSlotRow {
                cli: "agy".into(),
                active_account_id: Some("acct-old-active".into()),
                generation: 2,
                last_fingerprint: None,
                updated_at: ts,
            })
            .unwrap();
    }
    let pack = data.path().join("accounts/agy/acct-old-parked/login.pack");
    let backup = data
        .path()
        .join("accounts/agy/acct-old-parked/backup/old.pack");
    let recovery = data.path().join("accounts/.recovery/agy/tx.bak");
    write_bytes(&pack, b"INVALID_CIPHERTEXT_MUST_NOT_DECRYPT");
    write_bytes(&backup, b"BACKUP_DATA");
    write_bytes(&recovery, b"RECOVERY_DATA");
    // 模擬升級前已在執行的舊會話 statusLine（舊版曾經切換過帳號 generation=2，且舊會話無 account_generation）。
    write_bytes(
        &data.path().join("statusline/pre-upgrade-sess.json"),
        serde_json::to_string(&json!({
            "product": "antigravity",
            "at": ts,
            "quota": {
                "gemini-5h": {
                    "remaining_fraction": 0.65,
                    "reset_in_seconds": 3600
                }
            }
        }))
        .unwrap()
        .as_bytes(),
    );

    let server = TestBackend::spawn(data, home, token, reaper);

    let (status, listed) = server.call(Method::GET, "/agents/agy/accounts", None).await;
    assert_eq!(status, 200, "{listed}");
    assert_eq!(listed["hasLegacyFiles"], true);
    let migration_notice = listed["migrationNotice"].as_str().unwrap();
    assert!(
        migration_notice.contains("「原备用账号」"),
        "{migration_notice}"
    );
    assert!(!migration_notice.contains("此账号"), "{migration_notice}");

    // 升級前無標記會話在 generation=2 遷移後仍能透過 /quota 查到額度。
    let quota_deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let (q_status, q_body) = server.call(Method::GET, "/quota", None).await;
        assert_eq!(q_status, 200);
        let has_agy = q_body["windows"].as_array().is_some_and(|windows| {
            windows.iter().any(|w| {
                w["agent"] == "agy"
                    && w["kind"] == "gemini-5h"
                    && (w["usedPercent"].as_f64().unwrap_or(0.0) - 35.0).abs() < 0.1
            })
        });
        if has_agy {
            break;
        }
        assert!(
            Instant::now() < quota_deadline,
            "遷移後未能讀到升級前舊會話額度：{q_body}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let accounts = listed["accounts"].as_array().unwrap();
    let old_active = accounts
        .iter()
        .find(|a| a["id"] == "acct-old-active")
        .unwrap();
    let old_parked = accounts
        .iter()
        .find(|a| a["id"] == "acct-old-parked")
        .unwrap();
    assert_eq!(old_active["storageMode"], "default");
    assert_eq!(old_active["status"], "active");
    assert_eq!(old_parked["status"], "needs_relogin");
    assert_eq!(old_parked["needsRelogin"], true);
    let relogin_notice = old_parked["reloginNotice"].as_str().unwrap();
    assert!(relogin_notice.contains("独立配置目录"), "{relogin_notice}");
    assert!(
        relogin_notice.contains("「原备用账号」"),
        "{relogin_notice}"
    );
    assert!(!relogin_notice.contains("此账号"), "{relogin_notice}");

    // 未重登直接切換應被拒絕（409）。
    let (status, err) = server
        .call(
            Method::POST,
            "/agents/agy/accounts/acct-old-parked/switch",
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 409, "{err}");

    // 準備重登並模擬官方登入完成後，刷新列表即自動升級並清除該帳號舊包。
    let (status, prep) = server
        .call(
            Method::POST,
            "/agents/agy/accounts/acct-old-parked/login",
            None,
        )
        .await;
    assert_eq!(status, 200, "{prep}");
    write_bytes(
        &server.agy_profile_token_path("acct-old-parked"),
        b"SYNTH_RELOGGED",
    );

    let (status, after_relogin) = server.call(Method::GET, "/agents/agy/accounts", None).await;
    assert_eq!(status, 200);
    let updated = after_relogin["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["id"] == "acct-old-parked")
        .unwrap();
    assert_eq!(updated["storageMode"], "profile");
    assert_eq!(updated["status"], "parked");
    assert!(!updated["needsRelogin"].as_bool().unwrap_or(false));
    assert!(!pack.exists());
    assert!(!backup.exists());
    // .recovery/agy/ 須保留至使用者確認清理。
    assert!(recovery.exists());
    assert_eq!(after_relogin["hasLegacyFiles"], true);

    // 手動確認清理後移除 .recovery/agy/。
    let (status, cleaned) = server
        .call(Method::POST, "/agents/agy/accounts/cleanup-legacy", None)
        .await;
    assert_eq!(status, 200, "{cleaned}");
    assert!(!cleaned["hasLegacyFiles"].as_bool().unwrap_or(false));
    assert!(!recovery.exists());

    // 切換到重新登入後的「原备用账号」（世代升至 3）後，升級前無標記舊會話的額度立即清除且不再採計。
    let (status, _) = server
        .call(
            Method::POST,
            "/agents/agy/accounts/acct-old-parked/switch",
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 200);
    let (q_status, q_after_switch) = server.call(Method::GET, "/quota", None).await;
    assert_eq!(q_status, 200);
    assert!(
        q_after_switch["windows"]
            .as_array()
            .is_none_or(|windows| !windows.iter().any(|w| w["agent"] == "agy")),
        "切換帳號後不應殘留升級前舊會話額度：{q_after_switch}"
    );
}

#[tokio::test]
async fn switch_progress_lists_running_agy_without_external_action_and_passes_profile_flag() {
    let (data, home, token, reaper) = TestBackend::prepare();
    let project_dir = home.path().join("proj");
    let out_dir = home.path().join("out");
    let fake_bin = home.path().join("bin/agy");
    fs::create_dir_all(&project_dir).unwrap();
    fs::create_dir_all(&out_dir).unwrap();
    fs::create_dir_all(fake_bin.parent().unwrap()).unwrap();
    fs::write(
        &fake_bin,
        format!(
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             if [ \"$1\" = --gemini_dir ] && [ \"$3\" = conversations ] && [ \"$4\" = list ]; then exit 0; fi\n\
             printf 'FORCE=%s\\n' \"$AGY_CLI_FORCE_FILE_TOKEN_STORAGE\" > \"{}/launch-$$.tmp\"\n\
             for a in \"$@\"; do printf 'ARG=%s\\n' \"$a\" >> \"{}/launch-$$.tmp\"; done\n\
             mv \"{}/launch-$$.tmp\" \"{}/launch-$$\"\n\
             exec /bin/cat\n",
            out_dir.display(),
            out_dir.display(),
            out_dir.display(),
            out_dir.display(),
        ),
    )
    .unwrap();
    fs::set_permissions(&fake_bin, fs::Permissions::from_mode(0o755)).unwrap();

    write_bytes(
        &home
            .path()
            .join(".gemini/antigravity-cli/antigravity-oauth-token"),
        b"SYNTH_DEFAULT",
    );

    let server = TestBackend::spawn(data, home, token, reaper);

    let (status, res) = server
        .call(
            Method::PUT,
            "/agents/agy",
            Some(json!({"executable": fake_bin.to_string_lossy()})),
        )
        .await;
    assert_eq!(status, 200, "{res}");

    let (status, proj) = server
        .call(
            Method::POST,
            "/projects",
            Some(json!({"name": "Demo", "path": project_dir.to_string_lossy()})),
        )
        .await;
    assert_eq!(status, 201, "{proj}");
    let project_id = proj["id"].as_str().unwrap().to_string();

    let (status, def) = server
        .call(
            Method::POST,
            "/agents/agy/accounts/capture",
            Some(json!({"name": "默认"})),
        )
        .await;
    assert_eq!(status, 201);
    let def_id = def["account"]["id"].as_str().unwrap().to_string();
    let (status, work) = server
        .call(
            Method::POST,
            "/agents/agy/accounts",
            Some(json!({"name": "独立"})),
        )
        .await;
    assert_eq!(status, 201);
    let work_id = work["account"]["id"].as_str().unwrap().to_string();
    write_bytes(&server.agy_profile_token_path(&work_id), b"SYNTH_WORK");

    // 切到獨立帳號後開一個新會話，確認真的收到 --gemini_dir 與 AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1。
    let (status, sw) = server
        .call(
            Method::POST,
            "/agents/agy/account-switches",
            Some(json!({"requestId": "req-live-1", "accountId": work_id})),
        )
        .await;
    assert_eq!(status, 202, "{sw}");

    let (status, sess) = server
        .call(
            Method::POST,
            "/sessions",
            Some(json!({"projectId": project_id, "agent": "agy"})),
        )
        .await;
    assert_eq!(status, 201, "{sess}");
    let sess_id = sess["id"].as_str().unwrap().to_string();

    let deadline = Instant::now() + Duration::from_secs(30);
    let dump = loop {
        if let Ok(entries) = fs::read_dir(&out_dir) {
            if let Some(path) = entries.flatten().map(|e| e.path()).find(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with("launch-") && !n.ends_with(".tmp"))
            }) {
                break fs::read_to_string(path).unwrap();
            }
        }
        assert!(Instant::now() < deadline, "假 agy 未寫出啟動參數");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let expected_profile = server.agy_profile_dir(&work_id);
    assert!(dump.contains("FORCE=1\n"), "{dump}");
    assert!(
        dump.contains(&format!(
            "ARG=--gemini_dir\nARG={}\n",
            expected_profile.display()
        )),
        "{dump}"
    );

    // 切回預設帳號但舊會話仍在跑獨立目錄：此時刪除獨立帳號應回 409 拒絕。
    let (status, _) = server
        .call(
            Method::POST,
            &format!("/agents/agy/accounts/{def_id}/switch"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 200);
    let (status, del_err) = server
        .call(
            Method::DELETE,
            &format!("/agents/agy/accounts/{work_id}"),
            None,
        )
        .await;
    assert_eq!(status, 409, "{del_err}");

    let _ = server
        .call(
            Method::POST,
            &format!("/sessions/{sess_id}/terminate"),
            None,
        )
        .await;
}
