//! 核心池第 2 批整合測試：功能開關（預設開啟、`0` 關閉、沒用時不啟動）、A 端共享管理 HTTP 接口、中轉只讀邊界、重建歷史、重新關聯與 `.git` 不變。
#![cfg(unix)]

use crate::common::HolderReaper;
use reqwest::Method;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader};
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;
use tap_code_server::storage::Store;

fn server_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_tap-code-server"))
}

struct Spawned {
    child: Child,
    base: String,
    token: String,
    client: reqwest::Client,
    _reaper: HolderReaper,
}

impl Spawned {
    /// `pool` 是 `TAP_CODE_POOL` 的值；`None` 時不設，走預設。
    async fn start(root: &Path, pool: Option<&str>) -> Self {
        let data = root.join("data");
        let reaper = HolderReaper::new(&data);
        reaper.watch_dir(root);
        let store = Store::open(&data).unwrap();
        let token = store.create_token("PoolTest").unwrap()["token"]
            .as_str()
            .unwrap()
            .to_owned();
        drop(store);

        let mut cmd = Command::new(server_bin());
        cmd.arg("--data-dir")
            .arg(&data)
            .args(["serve", "--listen", "127.0.0.1:0"])
            .env_remove("TAP_CODE_POOL")
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(value) = pool {
            cmd.env("TAP_CODE_POOL", value);
        }
        let mut child = cmd.spawn().unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            let mut tx = Some(tx);
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Some(url) = line.strip_prefix("Tap-Code listening ") {
                    if let Some(tx) = tx.take() {
                        let _ = tx.send(url.to_owned());
                    }
                }
            }
        });
        let url = tokio::time::timeout(Duration::from_secs(30), rx)
            .await
            .unwrap()
            .unwrap();
        Self {
            child,
            base: format!("{url}/api/v1"),
            token,
            client: reqwest::Client::new(),
            _reaper: reaper,
        }
    }

    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        relayed: bool,
    ) -> (u16, Value) {
        let mut req = self
            .client
            .request(method, format!("{}{}", self.base, path))
            .bearer_auth(&self.token);
        if relayed {
            req = req.header("x-tap-code-relay", "1");
        }
        if let Some(b) = body {
            req = req
                .header("content-type", "application/json")
                .body(b.to_string());
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        let bytes = resp.bytes().await.unwrap();
        let json = serde_json::from_slice(&bytes).unwrap_or_else(|_| json!({}));
        (status, json)
    }
}

impl Drop for Spawned {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn hash_tree(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut out = BTreeMap::new();
    fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
        for entry in fs::read_dir(cur).unwrap() {
            let entry = entry.unwrap();
            let path = entry.path();
            let rel = path
                .strip_prefix(base)
                .unwrap()
                .to_string_lossy()
                .into_owned();
            if path.is_dir() {
                walk(base, &path, out);
            } else if path.is_file() {
                let digest = Sha256::digest(fs::read(&path).unwrap()).to_vec();
                out.insert(rel, digest);
            }
        }
    }
    walk(dir, dir, &mut out);
    out
}

/// 本機端點的位置（路徑太長時改放 `/tmp/tap-code-<uid>/…`，與執行內核算法相同）。
fn local_socket(data: &Path) -> PathBuf {
    tap_code_server::sockets::fitted(&fs::canonicalize(data).unwrap().join("pool.sock"))
}

async fn wait_for(path: &Path) {
    let end = std::time::Instant::now() + Duration::from_secs(15);
    while !path.exists() {
        assert!(std::time::Instant::now() < end, "等不到 {}", path.display());
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
}

#[tokio::test]
async fn pool_routes_return_404_and_capability_false_when_flag_is_zero() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = Spawned::start(tmp.path(), Some("0")).await;

    let (st, info) = srv.call(Method::GET, "/info", None, false).await;
    assert_eq!(st, 200);
    assert_eq!(info["capabilities"]["kernelPool"], false);

    let sample_dir = tmp.path().join("sample");
    fs::create_dir_all(&sample_dir).unwrap();
    fs::write(sample_dir.join("a.txt"), "hello").unwrap();

    for (method, path, body) in [
        (Method::GET, "/pool/shares", None),
        (
            Method::POST,
            "/pool/shares/preview",
            Some(json!({"path": sample_dir, "excludes": []})),
        ),
        (
            Method::POST,
            "/pool/shares",
            Some(json!({"path": sample_dir, "name": "test", "excludes": [], "peers": []})),
        ),
        (Method::GET, "/pool/peers", None),
        (Method::GET, "/pool/replicas", None),
    ] {
        let (code, body) = srv.call(method, path, body, false).await;
        assert_eq!(code, 404, "开关关闭时 {path} 必须回 404：{body}");
        assert_eq!(body["code"], "disabled", "{body}");
    }
    let data = tmp.path().join("data");
    assert!(!data.join("pool").exists(), "开关关闭时不得创建 pool 目录");
    assert!(!data.join("bin").exists(), "开关关闭时不得写 helper");
    assert!(!local_socket(&data).exists(), "开关关闭时不得开本机端点");
}

#[tokio::test]
async fn pool_flag_off_words_disable_and_other_values_keep_the_default_on() {
    for (value, expected) in [
        ("false", false),
        (" OFF ", false),
        ("yes", true),
        ("maybe", true),
    ] {
        let tmp = tempfile::tempdir().unwrap();
        let srv = Spawned::start(tmp.path(), Some(value)).await;
        let (st, info) = srv.call(Method::GET, "/info", None, false).await;
        assert_eq!(st, 200);
        assert_eq!(
            info["capabilities"]["kernelPool"], expected,
            "TAP_CODE_POOL={value:?}"
        );
        let (code, body) = srv.call(Method::GET, "/pool/shares", None, false).await;
        assert_eq!(code, if expected { 200 } else { 404 }, "{value:?}：{body}");
    }
}

/// 沒設開關時預設開啟；沒有共享也沒有副本時不寫 helper、不開本機端點，建了第一個共享才啟動，重啟後照樣啟動。
#[tokio::test]
async fn pool_is_on_by_default_but_starts_its_endpoint_only_once_used() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let srv = Spawned::start(tmp.path(), None).await;

    let (st, info) = srv.call(Method::GET, "/info", None, false).await;
    assert_eq!(st, 200);
    assert_eq!(info["capabilities"]["kernelPool"], true);
    let (code, body) = srv.call(Method::GET, "/pool/shares", None, false).await;
    assert_eq!(code, 200, "{body}");
    assert_eq!(body["shares"], json!([]));
    // 本機端點與 helper 原本在啟動時就建立：給它一點時間，確認真的沒有。
    tokio::time::sleep(Duration::from_millis(500)).await;
    let helper = data.join("bin/git-remote-tap-pool");
    assert!(!helper.exists(), "没有共享时不得写 helper");
    assert!(!local_socket(&data).exists(), "没有共享时不得开本机端点");
    assert!(!data.join("pool").exists(), "没有共享时不得创建 pool 目录");

    let sample_dir = tmp.path().join("sample");
    fs::create_dir_all(&sample_dir).unwrap();
    fs::write(sample_dir.join("a.txt"), "hello").unwrap();
    let (code, body) = srv
        .call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": sample_dir, "name": "test", "excludes": [], "peers": []})),
            false,
        )
        .await;
    assert_eq!(code, 200, "{body}");
    wait_for(&local_socket(&data)).await;
    assert_eq!(
        fs::metadata(&helper).unwrap().permissions().mode() & 0o777,
        0o700
    );
    drop(srv);

    // 已有共享：重啟後不必任何請求就啟動。測試直接結束程序，留下的 socket 與 helper 先刪掉。
    fs::remove_file(&helper).unwrap();
    let _ = fs::remove_file(local_socket(&data));
    let _srv = Spawned::start(tmp.path(), None).await;
    wait_for(&local_socket(&data)).await;
    wait_for(&helper).await;
}

#[tokio::test]
async fn pool_http_share_management_writable_guard_rebuild_relink_and_git_invariance() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = Spawned::start(tmp.path(), None).await;

    let (st, info) = srv.call(Method::GET, "/info", None, false).await;
    assert_eq!(st, 200);
    assert_eq!(info["capabilities"]["kernelPool"], true);

    // 準備合成使用者目錄（含自身 .git、中文與空格檔名、空檔、可執行檔、符號連結、嵌套 .git、排除路徑）。
    let user_dir = tmp.path().join("user-repo");
    fs::create_dir_all(&user_dir).unwrap();
    let git_init = Command::new("git")
        .current_dir(&user_dir)
        .args(["init", "-q"])
        .status()
        .unwrap();
    assert!(git_init.success());
    let user_git_before = hash_tree(&user_dir.join(".git"));

    fs::create_dir_all(user_dir.join("docs")).unwrap();
    fs::write(user_dir.join("docs/设计 文档.md"), "核心池\n").unwrap();
    fs::write(user_dir.join("empty.txt"), b"").unwrap();
    fs::write(user_dir.join("run.sh"), "#!/bin/sh\necho hi\n").unwrap();
    fs::set_permissions(user_dir.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    symlink(user_dir.join("empty.txt"), user_dir.join("sym.txt")).unwrap();
    fs::create_dir_all(user_dir.join("sub/.git")).unwrap();
    fs::write(user_dir.join("sub/.git/HEAD"), "ref: refs/heads/main\n").unwrap();
    fs::create_dir_all(user_dir.join("node_modules/a")).unwrap();
    fs::write(user_dir.join("node_modules/a/index.js"), "skip").unwrap();
    fs::write(user_dir.join("app.log"), "skip").unwrap();

    // 1. 預覽：中轉被拒（403 relayed），直連成功。
    let (st, err) = srv
        .call(
            Method::POST,
            "/pool/shares/preview",
            Some(json!({"path": user_dir, "excludes": ["node_modules/", "*.log"]})),
            true,
        )
        .await;
    assert_eq!(st, 403, "{err}");
    assert_eq!(err["code"], "relayed");

    let (st, prev) = srv
        .call(
            Method::POST,
            "/pool/shares/preview",
            Some(json!({"path": user_dir, "excludes": ["node_modules/", "*.log"]})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{prev}");
    assert_eq!(prev["files"], 3);
    assert_eq!(prev["excluded"], 2);
    assert_eq!(prev["unsupported"], 1);
    assert_eq!(prev["tooLarge"], 0);

    // 2. 建立共享：中轉被拒，直連成功並帶初始快照 head。
    let (st, err) = srv
        .call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": user_dir, "name": "我的仓库", "excludes": ["node_modules/", "*.log"], "peers": ["peer-1"]})),
            true,
        )
        .await;
    assert_eq!(st, 403, "{err}");
    assert_eq!(err["code"], "relayed");

    let (st, created) = srv
        .call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": user_dir, "name": "我的仓库", "excludes": ["node_modules/", "*.log"], "peers": ["peer-1"]})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{created}");
    let share_id = created["id"].as_str().unwrap().to_string();
    let head1 = created["head"].as_str().unwrap().to_string();
    assert_eq!(head1.len(), 40);
    assert_eq!(created["state"], "active");
    assert_eq!(created["epoch"], 1);

    // 3. 讀取清單與詳情：中轉允許讀取且 writable=false；直連 writable=true。
    let (st, list_relayed) = srv.call(Method::GET, "/pool/shares", None, true).await;
    assert_eq!(st, 200);
    assert_eq!(list_relayed["writable"], false);
    assert_eq!(list_relayed["shares"].as_array().unwrap().len(), 1);

    let (st, detail_direct) = srv
        .call(
            Method::GET,
            &format!("/pool/shares/{share_id}"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200);
    assert_eq!(detail_direct["writable"], true);
    assert_eq!(detail_direct["id"], share_id);
    assert!(detail_direct["transactions"].as_array().unwrap().is_empty());

    // 4. 修改排除規則、暫停、重建歷史（中轉一律 403 relayed）。
    for (method, path, body) in [
        (
            Method::PATCH,
            format!("/pool/shares/{share_id}"),
            Some(json!({"state": "paused"})),
        ),
        (
            Method::POST,
            format!("/pool/shares/{share_id}/rebuild"),
            None,
        ),
        (Method::DELETE, format!("/pool/shares/{share_id}"), None),
    ] {
        let (st, err) = srv.call(method, &path, body, true).await;
        assert_eq!(st, 403, "{path} 中转必须 403：{err}");
        assert_eq!(err["code"], "relayed");
    }

    let (st, patched) = srv
        .call(
            Method::PATCH,
            &format!("/pool/shares/{share_id}"),
            Some(json!({"name": "新名称", "excludes": ["node_modules/", "*.log", "*.sh"], "state": "paused"})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{patched}");
    assert_eq!(patched["name"], "新名称");
    assert_eq!(patched["state"], "paused");

    let (st, rebuilt) = srv
        .call(
            Method::POST,
            &format!("/pool/shares/{share_id}/rebuild"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200, "{rebuilt}");
    assert_eq!(rebuilt["epoch"], 2);
    assert_ne!(rebuilt["head"].as_str().unwrap(), head1);

    // 5. 停止共享後不可再查到，但使用者目錄與 .git 完全不變。
    let (st, deleted) = srv
        .call(
            Method::DELETE,
            &format!("/pool/shares/{share_id}"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200, "{deleted}");
    assert_eq!(deleted["ok"], true);

    let (st, gone) = srv
        .call(
            Method::GET,
            &format!("/pool/shares/{share_id}"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 404);
    assert_eq!(gone["code"], "not_shared");

    let user_git_after = hash_tree(&user_dir.join(".git"));
    assert_eq!(
        user_git_before, user_git_after,
        "使用者 .git 必须逐档哈希不变"
    );
    assert!(user_dir.join("docs/设计 文档.md").is_file());
    assert!(user_dir
        .join("sym.txt")
        .symlink_metadata()
        .unwrap()
        .file_type()
        .is_symlink());
}

#[tokio::test]
async fn pool_gitignore_preview_default_on_toggle_global_isolation_and_legacy_upgrade() {
    let tmp = tempfile::tempdir().unwrap();
    let global_ignore = tmp.path().join("global-ignore");
    fs::write(&global_ignore, "global_only.txt\n").unwrap();
    let global_cfg = tmp.path().join("global-gitconfig");
    fs::write(
        &global_cfg,
        format!("[core]\n\texcludesFile = {}\n", global_ignore.display()),
    )
    .unwrap();

    // 以帶有全域 core.excludesFile 的環境啟動執行內核，驗證核心池不讀全域排除設定。
    let data = tmp.path().join("data");
    let reaper = HolderReaper::new(&data);
    reaper.watch_dir(tmp.path());
    let store = Store::open(&data).unwrap();
    let token = store.create_token("GitignoreTest").unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();
    drop(store);

    let mut cmd = Command::new(server_bin());
    cmd.arg("--data-dir")
        .arg(&data)
        .args(["serve", "--listen", "127.0.0.1:0"])
        .env_remove("TAP_CODE_POOL")
        .env("GIT_CONFIG_GLOBAL", &global_cfg)
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = cmd.spawn().unwrap();
    let stdout = child.stdout.take().unwrap();
    let (tx, rx) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        let mut tx = Some(tx);
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if let Some(url) = line.strip_prefix("Tap-Code listening ") {
                if let Some(tx) = tx.take() {
                    let _ = tx.send(url.to_owned());
                }
            }
        }
    });
    let url = tokio::time::timeout(Duration::from_secs(30), rx)
        .await
        .unwrap()
        .unwrap();
    let srv = Spawned {
        child,
        base: format!("{url}/api/v1"),
        token,
        client: reqwest::Client::new(),
        _reaper: reaper,
    };

    let user_dir = tmp.path().join("repo");
    fs::create_dir_all(user_dir.join("sub")).unwrap();
    assert!(Command::new("git")
        .current_dir(&user_dir)
        .args(["init", "-q"])
        .status()
        .unwrap()
        .success());
    fs::write(user_dir.join(".git/info/exclude"), "info_excluded.dat\n").unwrap();
    fs::write(user_dir.join(".gitignore"), "*.tmp\n!keep.tmp\ncache/\n").unwrap();
    fs::write(user_dir.join("sub/.gitignore"), "*.bak\n").unwrap();

    fs::write(user_dir.join("main.rs"), "fn main() {}\n").unwrap();
    fs::write(
        user_dir.join("global_only.txt"),
        "must not be ignored by global config\n",
    )
    .unwrap();
    fs::write(user_dir.join("keep.tmp"), "whitelisted\n").unwrap();
    fs::write(user_dir.join("drop.tmp"), "ignored by root gitignore\n").unwrap();
    fs::write(
        user_dir.join("info_excluded.dat"),
        "ignored by info/exclude\n",
    )
    .unwrap();
    fs::create_dir_all(user_dir.join("cache")).unwrap();
    fs::write(user_dir.join("cache/item.bin"), "ignored dir\n").unwrap();
    fs::write(user_dir.join("sub/keep.txt"), "kept\n").unwrap();
    fs::write(
        user_dir.join("sub/old.bak"),
        "ignored by nested gitignore\n",
    )
    .unwrap();
    fs::write(user_dir.join("custom.log"), "ignored by custom rule\n").unwrap();

    // 1. 預覽：不帶 useGitignore 預設為 true；自訂規則與 .gitignore 排除計數分開且列出前幾個路徑。
    let (st, prev_on) = srv
        .call(
            Method::POST,
            "/pool/shares/preview",
            Some(json!({"path": user_dir, "excludes": ["*.log"]})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{prev_on}");
    assert_eq!(prev_on["excluded"], 1, "{prev_on}"); // custom.log
    assert_eq!(prev_on["gitignoreExcluded"], 4, "{prev_on}"); // cache/, drop.tmp, info_excluded.dat, sub/old.bak
    assert_eq!(
        prev_on["gitignoreExcludedSamples"],
        json!(["cache/", "drop.tmp", "info_excluded.dat", "sub/old.bak"])
    );
    // 共享檔案：.gitignore, sub/.gitignore, main.rs, global_only.txt, keep.tmp, sub/keep.txt
    assert_eq!(prev_on["files"], 6, "{prev_on}");

    // 關閉 useGitignore 預覽：gitignoreExcluded 為 0，原本被忽略的檔案計入 files。
    let (st, prev_off) = srv
        .call(
            Method::POST,
            "/pool/shares/preview",
            Some(json!({"path": user_dir, "excludes": ["*.log"], "useGitignore": false})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{prev_off}");
    assert_eq!(prev_off["excluded"], 1, "{prev_off}");
    assert_eq!(prev_off["gitignoreExcluded"], 0, "{prev_off}");
    assert_eq!(prev_off["gitignoreExcludedSamples"], json!([]));
    assert_eq!(prev_off["files"], 10, "{prev_off}");

    // 2. 建立共享：不帶 useGitignore 欄位時預設開啟。
    let (st, created) = srv
        .call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": user_dir, "name": "含忽略规则", "excludes": ["*.log"]})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{created}");
    assert_eq!(created["useGitignore"], true, "{created}");
    let share_id = created["id"].as_str().unwrap().to_string();
    let shadow_git = data.join("pool/shares").join(&share_id).join("shadow.git");
    let head1 = created["head"].as_str().unwrap().to_string();
    let list_files = |commit: &str| -> Vec<String> {
        let out = Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args(["ls-tree", "-r", "--name-only", commit])
            .output()
            .unwrap();
        assert!(out.status.success());
        String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .map(ToOwned::to_owned)
            .collect()
    };
    let files1 = list_files(&head1);
    assert!(files1.contains(&".gitignore".to_string()));
    assert!(files1.contains(&"sub/.gitignore".to_string()));
    assert!(files1.contains(&"global_only.txt".to_string()));
    assert!(files1.contains(&"keep.tmp".to_string()));
    assert!(!files1.contains(&"drop.tmp".to_string()));
    assert!(!files1.contains(&"info_excluded.dat".to_string()));
    assert!(!files1.contains(&"cache/item.bin".to_string()));
    assert!(!files1.contains(&"sub/old.bak".to_string()));
    assert!(!files1.contains(&"custom.log".to_string()));

    // 3. PATCH 可切換 useGitignore；重建或下一次快照依新規則生效。
    let (st, patched) = srv
        .call(
            Method::PATCH,
            &format!("/pool/shares/{share_id}"),
            Some(json!({"useGitignore": false})),
            false,
        )
        .await;
    assert_eq!(st, 200, "{patched}");
    assert_eq!(patched["useGitignore"], false);
    let (st, rebuilt) = srv
        .call(
            Method::POST,
            &format!("/pool/shares/{share_id}/rebuild"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200, "{rebuilt}");
    let files2 = list_files(rebuilt["head"].as_str().unwrap());
    assert!(files2.contains(&"drop.tmp".to_string()));
    assert!(files2.contains(&"sub/old.bak".to_string()));
    assert!(!files2.contains(&"custom.log".to_string()));

    // 4. 舊資料庫升級：舊版 pool_shares 表不含 use_gitignore 欄位，升級後既有共享預設為關閉。
    let legacy_tmp = tempfile::tempdir().unwrap();
    let legacy_data = legacy_tmp.path().join("data");
    fs::create_dir_all(&legacy_data).unwrap();
    let legacy_dir = legacy_tmp.path().join("legacy-proj");
    fs::create_dir_all(&legacy_dir).unwrap();
    fs::write(legacy_dir.join(".gitignore"), "*.tmp\n").unwrap();
    fs::write(legacy_dir.join("keep.tmp"), "must stay after upgrade").unwrap();
    let legacy_id = uuid::Uuid::new_v4().to_string();
    {
        let db_path = legacy_data.join("tap-code.sqlite3");
        let conn = rusqlite::Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE pool_shares (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                path TEXT NOT NULL,
                root_dev INTEGER NOT NULL,
                root_ino INTEGER NOT NULL,
                excludes TEXT NOT NULL DEFAULT '[]',
                state TEXT NOT NULL DEFAULT 'active',
                epoch INTEGER NOT NULL DEFAULT 1,
                head TEXT,
                applied_commit TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );",
        )
        .unwrap();
        let meta = fs::metadata(&legacy_dir).unwrap();
        use std::os::unix::fs::MetadataExt;
        conn.execute(
            "INSERT INTO pool_shares (id, name, path, root_dev, root_ino, excludes, state, epoch, created_at, updated_at)
             VALUES (?1, '旧共享', ?2, ?3, ?4, '[]', 'active', 1, 1000, 1000)",
            rusqlite::params![
                legacy_id,
                legacy_dir.to_string_lossy().as_ref(),
                meta.dev() as i64,
                meta.ino() as i64
            ],
        )
        .unwrap();
    }
    let legacy_paths =
        tap_code_server::pool::shadow::SharePaths::for_share(&legacy_data, &legacy_id);
    legacy_paths.ensure_dirs(&legacy_data).unwrap();
    fs::write(&legacy_paths.folder_lock, b"").unwrap();
    tap_code_server::pool::shadow::init_shadow_repo(
        "main",
        &legacy_paths.shadow_git,
        &legacy_paths.git_home,
        &legacy_data,
        &legacy_id,
        &server_bin(),
    )
    .unwrap();
    let legacy_srv = Spawned::start(legacy_tmp.path(), None).await;
    let (st, detail) = legacy_srv
        .call(
            Method::GET,
            &format!("/pool/shares/{legacy_id}"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200, "{detail}");
    assert_eq!(
        detail["useGitignore"], false,
        "旧共享升级后必须保持关闭，不改变原有共享内容"
    );
    let (st, rebuilt_legacy) = legacy_srv
        .call(
            Method::POST,
            &format!("/pool/shares/{legacy_id}/rebuild"),
            None,
            false,
        )
        .await;
    assert_eq!(st, 200, "{rebuilt_legacy}");
    let legacy_head = rebuilt_legacy["head"].as_str().unwrap();
    let legacy_out = Command::new("git")
        .arg("--git-dir")
        .arg(&legacy_paths.shadow_git)
        .args(["ls-tree", "-r", "--name-only", legacy_head])
        .output()
        .unwrap();
    assert!(legacy_out.status.success());
    let legacy_files = String::from_utf8(legacy_out.stdout).unwrap();
    assert!(
        legacy_files.lines().any(|line| line == "keep.tmp"),
        "旧共享升级后快照不应按 .gitignore 排除原有文件：{legacy_files}"
    );
}
