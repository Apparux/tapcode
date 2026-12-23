use tap_code_server::storage::{SessionInfo, Store};

#[test]
fn tokens_are_revocable_and_only_digests_are_stored() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(directory.path()).unwrap();
    let created = store.create_token("手机").unwrap();
    let token = created["token"].as_str().unwrap();
    let id = created["id"].as_str().unwrap();
    assert_eq!(
        store
            .authenticate(token)
            .map(|credential| credential.id)
            .as_deref(),
        Some(id)
    );
    assert!(store.authenticate(&"0".repeat(64)).is_none());
    assert!(!store.tokens().unwrap().to_string().contains(token));
    let hash: Vec<u8> = store
        .0
        .lock()
        .unwrap()
        .query_row("SELECT hash FROM tokens", [], |row| row.get(0))
        .unwrap();
    assert_eq!(hash.len(), 32);
    assert_ne!(hash, token.as_bytes());
    assert!(store.revoke(id).unwrap());
    assert!(store.authenticate(token).is_none());
}

#[test]
fn devices_get_their_own_credentials_and_follow_their_token() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(directory.path()).unwrap();
    let created = store.create_token("个人").unwrap();
    let token = created["token"].as_str().unwrap().to_string();
    let token_id = created["id"].as_str().unwrap().to_string();
    let direct = store.authenticate(&token).unwrap();
    assert!(!direct.device);
    assert_eq!(direct.token_id, token_id);

    // 用 token 登入兩台裝置：各自一把憑據，認得出來、知道來自哪個 token。
    let phone = store
        .create_device(&token_id, "iPhone · Safari", Some("Mozilla/5.0 (iPhone)"))
        .unwrap();
    let laptop = store
        .create_device(&token_id, "Mac · Chrome", None)
        .unwrap();
    let phone_secret = phone["secret"].as_str().unwrap();
    let phone_id = phone["id"].as_str().unwrap();
    let laptop_secret = laptop["secret"].as_str().unwrap();
    let credential = store.authenticate(phone_secret).unwrap();
    assert!(credential.device);
    assert_eq!(credential.id, phone_id);
    assert_eq!(credential.token_id, token_id);
    assert!(store.credential_exists(phone_id));
    // 清單不含憑據本身，帶著 token 名稱；token 清單算得出裝置數。
    let devices = store.devices().unwrap();
    assert_eq!(devices.len(), 2);
    assert!(!serde_json::to_string(&devices)
        .unwrap()
        .contains(phone_secret));
    assert!(devices.iter().all(|device| device["tokenLabel"] == "个人"));
    assert_eq!(store.tokens().unwrap()[0]["devices"], 2);

    // 改名；名稱不能是空的。
    assert!(store.rename_device(phone_id, "我的手机").unwrap());
    assert!(store.rename_device(phone_id, "  ").is_err());
    assert!(store.rename_token(&token_id, "主要凭据").unwrap());

    // 一台登出：只有它失效，token 與另一台照常。
    assert!(store.revoke_device(phone_id).unwrap());
    assert!(store.authenticate(phone_secret).is_none());
    assert!(!store.credential_exists(phone_id));
    assert!(store.authenticate(laptop_secret).is_some());
    assert!(store.authenticate(&token).is_some());

    // 撤銷 token：用它登入的裝置一起登出；被撤銷的 token 不能再登入新裝置。
    assert!(store.revoke(&token_id).unwrap());
    assert!(store.authenticate(laptop_secret).is_none());
    assert!(store.devices().unwrap().is_empty());
    assert!(store.create_device(&token_id, "平板", None).is_err());
}

#[test]
fn touch_records_when_and_where_a_credential_was_used() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(directory.path()).unwrap();
    let created = store.create_token("个人").unwrap();
    let credential = store
        .authenticate(created["token"].as_str().unwrap())
        .unwrap();
    assert!(store.tokens().unwrap()[0]["usedAt"].is_null());
    assert!(store.tokens().unwrap()[0]["createdAt"].is_number());
    store.touch(&credential, Some("Mozilla/5.0 (Macintosh)"));
    let tokens = store.tokens().unwrap();
    assert!(tokens[0]["usedAt"].is_number());
    assert_eq!(tokens[0]["agent"], "Mozilla/5.0 (Macintosh)");
}

#[test]
fn opening_database_does_not_interrupt_running_sessions_but_server_recovery_does() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(directory.path()).unwrap();
    let id = store.backend_id().unwrap();
    let session = SessionInfo {
        context_window: None,
        directory: None,
        origin: None,
        review_of: None,
        automation: None,
        aside: false,
        hibernated: false,
        team_id: None,
        team_name: None,
        member_name: None,
        owner_backend_id: None,
        owner_project_id: None,
        pool_share_id: None,
        pool_replica_id: None,
        id: "session".into(),
        project_id: "project".into(),
        title: "原生会话".into(),
        agent: "shell".into(),
        executable: "/bin/sh".into(),
        args: vec![],
        created_at: 1,
        status: "running".into(),
        exit_code: None,
        terminal_title: None,
        agent_session_id: None,
        replaces: None,
        worktree: None,
        parent: None,
        compare: None,
        profile: None,
        interrupted_at: None,
    };
    store.save_session(&session).unwrap();
    let another = Store::open(directory.path()).unwrap();
    assert_eq!(another.backend_id().unwrap(), id);
    assert_eq!(another.session("session").unwrap().status, "running");
    another.recover().unwrap();
    let recovered = store.session("session").unwrap();
    assert_eq!(recovered.status, "interrupted");
    // 記下是這次啟動停掉的：頁面照它提示一鍵恢復。
    assert_eq!(
        recovered.interrupted_at,
        Some(tap_code_server::storage::booted_at())
    );
}

#[test]
fn sessions_saved_before_agent_binding_still_load() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(directory.path()).unwrap();
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "INSERT INTO sessions VALUES ('old', ?1)",
            [r#"{"id":"old","projectId":"p","title":"旧会话","agent":"claude","executable":"claude","args":[],"createdAt":1,"status":"exited","exitCode":0}"#],
        )
        .unwrap();
    let mut old = store.session("old").unwrap();
    assert_eq!(old.directory, None);
    assert_eq!(old.agent_session_id, None);
    assert!(!serde_json::to_string(&old)
        .unwrap()
        .contains("agentSessionId"));
    old.agent_session_id = Some("0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11".into());
    store.save_session(&old).unwrap();
    let saved = serde_json::to_value(store.session("old").unwrap()).unwrap();
    assert_eq!(
        saved["agentSessionId"],
        "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11"
    );
}
