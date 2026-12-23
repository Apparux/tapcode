//! 遠端副本按來源分支取得、更新、切換（`POST /pool/replicas/{id}/switch`）、推送預檢與開新會話預同步。
//! 只使用本測試建立的隔離 Core、Git 倉庫、臨時目錄與憑據。

use crate::{
    common::TestBackend,
    pool_read::Lab,
    pool_receive::{paths, source, wait_for},
    pool_replicas::Copy,
    servers::{pair_at, settled},
};
use axum::{
    body::Body,
    extract::{
        ws::{Message as AxumWsMessage, WebSocketUpgrade},
        State,
    },
    http::{HeaderMap, Request as HttpRequest, StatusCode, Uri},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use futures_util::{SinkExt, StreamExt};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex},
    time::Duration,
};
use tap_code_server::pool::{
    frame::{self, BranchInfo, Exit, Frame, Limits, Ready, SyncState},
    shadow::git_binary_and_path,
};
use tokio::time::{timeout, Instant};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{client::IntoClientRequest, Message as TungMessage},
};

const WAIT: Duration = Duration::from_secs(30);

pub(super) fn host_git(cwd: &Path, args: &[&str]) -> String {
    let (git_bin, git_path) = git_binary_and_path();
    let out = Command::new(git_bin)
        .args(["-c", "init.defaultBranch=main"])
        .args(args)
        .current_dir(cwd)
        .env("PATH", git_path)
        .env("LC_ALL", "C.UTF-8")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_AUTHOR_NAME", "Branch Test")
        .env("GIT_AUTHOR_EMAIL", "branch@test.invalid")
        .env("GIT_COMMITTER_NAME", "Branch Test")
        .env("GIT_COMMITTER_EMAIL", "branch@test.invalid")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "host git {args:?} 失敗（cwd={}）：{}",
        cwd.display(),
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn host_git_unchecked(cwd: &Path, args: &[&str]) -> std::process::Output {
    let (git_bin, git_path) = git_binary_and_path();
    Command::new(git_bin)
        .args(["-c", "init.defaultBranch=main"])
        .args(args)
        .current_dir(cwd)
        .env("PATH", git_path)
        .env("LC_ALL", "C.UTF-8")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_AUTHOR_NAME", "Branch Test")
        .env("GIT_AUTHOR_EMAIL", "branch@test.invalid")
        .env("GIT_COMMITTER_NAME", "Branch Test")
        .env("GIT_COMMITTER_EMAIL", "branch@test.invalid")
        .output()
        .unwrap()
}

/// 把來源目錄初始化成指定分支的 Git 倉庫並提交現有檔案。
pub(super) fn init_source_git(src: &Path, branch: &str) {
    host_git(src, &["init", "-q"]);
    host_git(
        src,
        &["symbolic-ref", "HEAD", &format!("refs/heads/{branch}")],
    );
    host_git(src, &["add", "-A"]);
    host_git(src, &["commit", "-q", "-m", "initial"]);
}

async fn row(c: &Copy) -> Value {
    let (status, list) = c.lab.b_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(status, 200, "{list}");
    list["replicas"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == c.id)
        .unwrap()
        .clone()
}

pub(super) async fn wait_row(c: &Copy, label: &str, pred: impl Fn(&Value) -> bool) -> Value {
    let limit = Instant::now() + WAIT;
    loop {
        let current = row(c).await;
        if pred(&current) {
            return current;
        }
        assert!(Instant::now() < limit, "等待超時：{label}：{current}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn switch_call(c: &Copy, body: Value) -> (u16, Value) {
    c.lab
        .b_call(Method::POST, &c.route("/switch"), Some(body))
        .await
}

/// 擷取工作目錄所有一般檔案（含未追蹤與被忽略檔，排除 `.git/`）、所有本地分支引用與 `HEAD` 的完整快照，
/// 用於斷言被拒絕的切換不做任何改動。
#[derive(Debug, PartialEq, Eq)]
struct RepoSnapshot {
    files: BTreeMap<String, Vec<u8>>,
    heads: String,
    head_raw: String,
    head_oid: String,
}

fn collect_worktree_files(root: &Path, rel: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
    let dir = root.join(rel);
    let mut entries: Vec<_> = fs::read_dir(&dir).unwrap().flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let name = entry.file_name();
        if rel.as_os_str().is_empty() && name == ".git" {
            continue;
        }
        let child_rel = if rel.as_os_str().is_empty() {
            PathBuf::from(&name)
        } else {
            rel.join(&name)
        };
        let meta = fs::symlink_metadata(entry.path()).unwrap();
        if meta.is_dir() {
            collect_worktree_files(root, &child_rel, out);
        } else {
            out.insert(
                child_rel.to_string_lossy().into_owned(),
                fs::read(entry.path()).unwrap(),
            );
        }
    }
}

fn snapshot_repo(dir: &Path) -> RepoSnapshot {
    let mut files = BTreeMap::new();
    collect_worktree_files(dir, Path::new(""), &mut files);
    let heads = host_git(
        dir,
        &[
            "for-each-ref",
            "--format=%(refname) %(objectname) %(upstream:short)",
            "refs/heads",
        ],
    );
    let head_raw = fs::read_to_string(dir.join(".git/HEAD"))
        .unwrap_or_default()
        .trim()
        .to_string();
    let head_oid = {
        let out = host_git_unchecked(dir, &["rev-parse", "--verify", "--quiet", "HEAD"]);
        if out.status.success() {
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        } else {
            String::new()
        }
    };
    RepoSnapshot {
        files,
        heads,
        head_raw,
        head_oid,
    }
}

async fn stop_session(lab: &Lab, id: &str) {
    let route = format!("/sessions/{id}");
    let _ = lab
        .b_call(Method::POST, &format!("{route}/terminate"), Some(json!({})))
        .await;
    let limit = Instant::now() + WAIT;
    loop {
        let (status, body) = lab.b_call(Method::GET, &route, None).await;
        if status == 404 || (status == 200 && body["status"] != "running") {
            return;
        }
        assert!(Instant::now() < limit, "會話未結束：{body}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

// =============================================================================
// 1. 取得副本（obtain）：feature-a、帶斜線分支、未使用 Git、沒有歷史、暫停、途中切換分支
// =============================================================================

#[derive(Clone)]
struct MidCloneProxy {
    target_addr: String,
    source_dir: Arc<Mutex<PathBuf>>,
    /// 要在每次 `upload-pack` 期間把來源切到的下一個分支佇列。
    switch_queue: Arc<Mutex<Vec<String>>>,
    /// 為 true 時模擬遠端完全沒有任何分支歷史（upload-pack 指向空裸倉庫，/check 回 head: null）。
    empty_remote: Arc<Mutex<Option<(PathBuf, String)>>>,
    http: reqwest::Client,
}

async fn mid_clone_ws(
    State(proxy): State<MidCloneProxy>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    let pq = uri
        .path_and_query()
        .map(|v| v.as_str().to_string())
        .unwrap_or_else(|| uri.path().to_string());
    let empty_cfg = proxy.empty_remote.lock().unwrap().clone();
    if let Some((bare_repo, branch_name)) = empty_cfg {
        return ws
            .on_upgrade(move |mut socket| async move {
                let Some(Ok(AxumWsMessage::Binary(open_bytes))) = socket.next().await else {
                    return;
                };
                let Ok(Frame::Open(_)) = Frame::decode(&open_bytes) else {
                    return;
                };
                let ready = Frame::Ready(Ready {
                    v: frame::VERSION,
                    stream: uuid::Uuid::new_v4().to_string(),
                    head: None,
                    window: frame::DEFAULT_WINDOW,
                    limits: Limits::default(),
                    source: BranchInfo {
                        branch: Some(branch_name),
                        versioned: Some(true),
                        sync_state: SyncState::Active,
                    },
                });
                if socket
                    .send(AxumWsMessage::Binary(ready.encode().into()))
                    .await
                    .is_err()
                {
                    return;
                }
                let (git_bin, git_path) = git_binary_and_path();
                let mut proc = tokio::process::Command::new(git_bin)
                    .arg("upload-pack")
                    .arg(&bare_repo)
                    .env("PATH", git_path)
                    .stdin(std::process::Stdio::piped())
                    .stdout(std::process::Stdio::piped())
                    .stderr(std::process::Stdio::null())
                    .spawn()
                    .unwrap();
                let mut stdin = proc.stdin.take().unwrap();
                let mut stdout = proc.stdout.take().unwrap();
                use tokio::io::{AsyncReadExt, AsyncWriteExt};
                let mut buf = [0u8; 8192];
                loop {
                    tokio::select! {
                        read = stdout.read(&mut buf) => {
                            match read {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    let _ = socket.send(AxumWsMessage::Binary(Frame::Data(buf[..n].to_vec()).encode().into())).await;
                                }
                            }
                        }
                        msg = socket.next() => {
                            match msg {
                                Some(Ok(AxumWsMessage::Binary(raw))) => match Frame::decode(&raw) {
                                    Ok(Frame::Data(d)) => { let _ = stdin.write_all(&d).await; }
                                    Ok(Frame::Eof) => { drop(stdin); break; }
                                    _ => {}
                                },
                                _ => break,
                            }
                        }
                    }
                }
                while let Ok(n) = stdout.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    let _ = socket
                        .send(AxumWsMessage::Binary(
                            Frame::Data(buf[..n].to_vec()).encode().into(),
                        ))
                        .await;
                }
                let code = proc.wait().await.ok().and_then(|s| s.code()).unwrap_or(0);
                let _ = socket
                    .send(AxumWsMessage::Binary(
                        Frame::Exit(Exit {
                            code,
                            tx: None,
                            state: None,
                        })
                        .encode()
                        .into(),
                    ))
                    .await;
                let _ = socket.close().await;
            })
            .into_response();
    }

    let ws_url = format!("ws://{}{pq}", proxy.target_addr);
    let mut req = ws_url.into_client_request().unwrap();
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(
            key,
            "host"
                | "connection"
                | "upgrade"
                | "sec-websocket-key"
                | "sec-websocket-version"
                | "sec-websocket-extensions"
        ) {
            continue;
        }
        req.headers_mut().insert(name.clone(), val.clone());
    }
    let Ok((upstream, _)) = connect_async(req).await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    ws.on_upgrade(move |downstream| async move {
        let (mut down_tx, mut down_rx) = downstream.split();
        let (mut up_tx, mut up_rx) = upstream.split();
        let src_dir = Arc::clone(&proxy.source_dir);
        let queue = Arc::clone(&proxy.switch_queue);
        let d2u = async move {
            let mut switched_this_stream = false;
            while let Some(Ok(msg)) = down_rx.next().await {
                match msg {
                    AxumWsMessage::Binary(b) => {
                        if !switched_this_stream {
                            if let Ok(Frame::Open(_)) = Frame::decode(&b) {
                                // B 已完成取得前的檢查並啟動 `git clone --branch <舊分支>`：
                                // 在轉發 Open 給 A（觸發 A 的 upload-pack 快照）前切換 A 的分支，
                                // 模擬取得途中 A 切換分支並被當次快照記進清單。
                                let next = {
                                    let mut q = queue.lock().unwrap();
                                    if q.is_empty() {
                                        None
                                    } else {
                                        Some(q.remove(0))
                                    }
                                };
                                if let Some(next_branch) = next {
                                    let target_dir = src_dir.lock().unwrap().clone();
                                    host_git(&target_dir, &["checkout", "-q", &next_branch]);
                                }
                                switched_this_stream = true;
                            }
                        }
                        if up_tx.send(TungMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Ping(p) => {
                        if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Pong(p) => {
                        if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = up_tx.close().await;
        };
        let u2d = async move {
            while let Some(Ok(msg)) = up_rx.next().await {
                match msg {
                    TungMessage::Binary(b) => {
                        if down_tx.send(AxumWsMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Ping(p) => {
                        if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Pong(p) => {
                        if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = down_tx.close().await;
        };
        let _ = tokio::join!(d2u, u2d);
    })
    .into_response()
}

async fn mid_clone_http(
    State(proxy): State<MidCloneProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    let is_avail = path == "/api/v1/pool/available";
    let empty_cfg = proxy.empty_remote.lock().unwrap().clone();
    if let Some((_, ref branch_name)) = empty_cfg {
        if is_check {
            return (
                StatusCode::OK,
                [("content-type", "application/json")],
                json!({
                    "branches": true,
                    "branch": branch_name,
                    "versioned": true,
                    "syncState": "active",
                    "head": Value::Null,
                    "changed": false,
                })
                .to_string(),
            )
                .into_response();
        }
    }
    let pq = if query.is_empty() {
        path
    } else {
        format!("{path}?{query}")
    };
    let method = reqwest::Method::from_bytes(req.method().as_str().as_bytes()).unwrap();
    let body = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let mut builder = proxy
        .http
        .request(method, format!("http://{}{pq}", proxy.target_addr));
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body.is_empty() {
        builder = builder.body(body.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let ct = resp.headers().get("content-type").cloned();
    let mut bytes = resp.bytes().await.unwrap_or_default().to_vec();
    if let Some((_, ref branch_name)) = empty_cfg {
        if is_avail && status.is_success() {
            if let Ok(mut val) = serde_json::from_slice::<Value>(&bytes) {
                if let Some(arr) = val["shares"].as_array_mut() {
                    for s in arr {
                        s["head"] = Value::Null;
                        s["branch"] = json!(branch_name);
                        s["versioned"] = json!(true);
                    }
                }
                bytes = serde_json::to_vec(&val).unwrap();
            }
        }
    }
    let mut out = Response::builder()
        .status(status)
        .body(Body::from(bytes))
        .unwrap();
    if let Some(ct) = ct {
        out.headers_mut().insert("content-type", ct);
    }
    out
}

async fn create_git_share(lab: &Lab, name: &str, dir: &Path) -> (String, String, PathBuf) {
    let dir_str = dir.to_str().unwrap().to_string();
    let (st, created) = lab
        .a_call(
            Method::POST,
            "/pool/shares",
            Some(json!({"name": name, "path": dir_str, "peers": [lab.backend]})),
        )
        .await;
    assert!(matches!(st, 200 | 201), "{created}");
    let share_id = created["id"].as_str().unwrap().to_string();
    let (st_r, rep) = lab
        .b_call(
            Method::POST,
            "/pool/replicas",
            Some(json!({"serverId": lab.server, "folderId": share_id})),
        )
        .await;
    assert_eq!(st_r, 201, "{rep}");
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());
    (share_id, rep_id, rep_path)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn obtain_follows_source_branch_slashes_non_git_empty_paused_and_mid_clone_switch() {
    let switch_queue = Arc::new(Mutex::new(Vec::<String>::new()));
    let empty_remote = Arc::new(Mutex::new(None::<(PathBuf, String)>));
    let sq = Arc::clone(&switch_queue);
    let er = Arc::clone(&empty_remote);
    let holder = Arc::new(Mutex::new(None::<tokio::task::JoinHandle<()>>));
    let holder_in = Arc::clone(&holder);
    let src_holder = Arc::new(Mutex::new(PathBuf::new()));
    let src_holder_in = Arc::clone(&src_holder);

    let lab = Lab::build(
        true,
        None,
        false,
        false,
        Some(Box::new(move |a: &TestBackend| {
            let proxy = MidCloneProxy {
                target_addr: a.address.clone(),
                source_dir: Arc::clone(&src_holder_in),
                switch_queue: sq,
                empty_remote: er,
                http: reqwest::Client::builder()
                    .redirect(reqwest::redirect::Policy::none())
                    .no_proxy()
                    .timeout(WAIT)
                    .build()
                    .unwrap(),
            };
            let app = Router::new()
                .route("/api/v1/pool/git", get(mid_clone_ws))
                .fallback(mid_clone_http)
                .with_state(proxy);
            let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            std_listener.set_nonblocking(true).unwrap();
            let addr = std_listener.local_addr().unwrap();
            let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
            *holder_in.lock().unwrap() = Some(tokio::spawn(async move {
                let _ = axum::serve(listener, app).await;
            }));
            format!("http://{addr}/")
        })),
    )
    .await;

    // (1) 未使用 Git 的來源：取得後在 main、sourceVersioned=false。
    let c_plain = Copy::with(lab).await;
    let plain_cloned = c_plain.clone().await;
    assert_eq!(plain_cloned["branch"], "main", "{plain_cloned}");
    assert_eq!(plain_cloned["sourceBranch"], "main", "{plain_cloned}");
    assert_eq!(plain_cloned["sourceVersioned"], false, "{plain_cloned}");
    assert_eq!(plain_cloned["sourcePaused"], false, "{plain_cloned}");
    let lab = c_plain.lab;

    // (2) 來源在 feature-a。
    let dir_feat = lab.root.path().join("src-feat-a");
    fs::create_dir_all(&dir_feat).unwrap();
    fs::write(dir_feat.join("app.txt"), "on-feature-a\n").unwrap();
    init_source_git(&dir_feat, "feature-a");
    let (_, rep_feat_id, rep_feat_path) = create_git_share(&lab, "feat-share", &dir_feat).await;
    let (st, cloned_feat) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_feat_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st, 200, "{cloned_feat}");
    assert_eq!(cloned_feat["branch"], "feature-a", "{cloned_feat}");
    assert_eq!(cloned_feat["sourceBranch"], "feature-a", "{cloned_feat}");
    assert_eq!(cloned_feat["sourceVersioned"], true, "{cloned_feat}");
    assert_eq!(cloned_feat["sourcePaused"], false, "{cloned_feat}");
    assert_eq!(
        fs::read_to_string(rep_feat_path.join("app.txt")).unwrap(),
        "on-feature-a\n"
    );
    assert_eq!(
        host_git(&rep_feat_path, &["rev-parse", "--abbrev-ref", "@{u}"]),
        "origin/feature-a"
    );
    // 確認是 --no-single-branch：fetch 設定為萬用 refspec。
    assert_eq!(
        host_git(
            &rep_feat_path,
            &["config", "--local", "--get", "remote.origin.fetch"]
        ),
        "+refs/heads/*:refs/remotes/origin/*"
    );

    // (3) 帶斜線的分支名（feature/sub/v1），且本地加同名 tag 驗證不會讀成 heads/...
    let dir_slash = lab.root.path().join("src-slash");
    fs::create_dir_all(&dir_slash).unwrap();
    fs::write(dir_slash.join("slash.txt"), "nested\n").unwrap();
    init_source_git(&dir_slash, "feature/sub/v1");
    let (_, rep_slash_id, rep_slash_path) = create_git_share(&lab, "slash-share", &dir_slash).await;
    let (st, cloned_slash) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_slash_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st, 200, "{cloned_slash}");
    assert_eq!(cloned_slash["branch"], "feature/sub/v1", "{cloned_slash}");
    assert_eq!(
        cloned_slash["sourceBranch"], "feature/sub/v1",
        "{cloned_slash}"
    );
    host_git(&rep_slash_path, &["tag", "feature/sub/v1"]);
    let (st_list, listed) = lab.b_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(st_list, 200, "{listed}");
    let slash_row = listed["replicas"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == rep_slash_id)
        .unwrap();
    assert_eq!(slash_row["branch"], "feature/sub/v1", "{slash_row}");

    // (4a) 來源是尚無任何提交的 unborn Git 倉庫（git init 在 feature-unborn，0 個檔案）。
    let dir_unborn = lab.root.path().join("src-unborn");
    fs::create_dir_all(&dir_unborn).unwrap();
    host_git(&dir_unborn, &["init", "-q"]);
    host_git(
        &dir_unborn,
        &["symbolic-ref", "HEAD", "refs/heads/feature-unborn"],
    );
    let (_, rep_unborn_id, _) = create_git_share(&lab, "unborn-share", &dir_unborn).await;
    let (st, cloned_unborn) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_unborn_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st, 200, "{cloned_unborn}");
    assert_eq!(cloned_unborn["branch"], "feature-unborn", "{cloned_unborn}");
    assert_eq!(
        cloned_unborn["sourceBranch"], "feature-unborn",
        "{cloned_unborn}"
    );

    // (4b) 遠端完全沒有任何分支引用／歷史（`--branch` 會失敗）：退回不帶 `--branch`，並把 HEAD 指到來源分支。
    let bare_empty = lab.root.path().join("bare-empty.git");
    fs::create_dir_all(&bare_empty).unwrap();
    host_git(&bare_empty, &["init", "--bare", "-q"]);
    let dir_zero = lab.root.path().join("src-zero");
    fs::create_dir_all(&dir_zero).unwrap();
    fs::write(dir_zero.join("seed.txt"), "z\n").unwrap();
    init_source_git(&dir_zero, "feature-zero");
    let (_, rep_zero_id, rep_zero_path) = create_git_share(&lab, "zero-share", &dir_zero).await;
    *empty_remote.lock().unwrap() = Some((bare_empty, "feature-zero".into()));
    let (st_z, cloned_zero) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_zero_id}/clone"),
            None,
        )
        .await;
    *empty_remote.lock().unwrap() = None;
    assert_eq!(st_z, 200, "{cloned_zero}");
    assert_eq!(cloned_zero["branch"], "feature-zero", "{cloned_zero}");
    assert_eq!(cloned_zero["head"], Value::Null, "{cloned_zero}");
    assert_eq!(
        host_git(&rep_zero_path, &["symbolic-ref", "HEAD"]),
        "refs/heads/feature-zero"
    );

    // (5) 來源暫停（detached 與 rebase）：拒絕取得，回 409 paused，不留下目錄。
    let dir_paused = lab.root.path().join("src-paused");
    fs::create_dir_all(&dir_paused).unwrap();
    fs::write(dir_paused.join("p.txt"), "base\n").unwrap();
    init_source_git(&dir_paused, "feature-p");
    let (_, rep_paused_id, rep_paused_path) =
        create_git_share(&lab, "paused-share", &dir_paused).await;

    // 5a. detached
    host_git(&dir_paused, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_det, err_det) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_paused_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st_det, 409, "{err_det}");
    assert_eq!(err_det["code"], "paused", "{err_det}");
    assert!(
        err_det["error"]
            .as_str()
            .unwrap_or_default()
            .contains("当前不在任何分支上，已暂停同步"),
        "{err_det}"
    );
    assert!(!rep_paused_path.exists());

    // 5b. rebase 進行中（Git rebase 期間 HEAD 為游離態且存在 rebase-merge）
    fs::create_dir_all(dir_paused.join(".git/rebase-merge")).unwrap();
    let (st_reb, err_reb) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_paused_id}/clone"),
            None,
        )
        .await;
    fs::remove_dir_all(dir_paused.join(".git/rebase-merge")).unwrap();
    host_git(&dir_paused, &["checkout", "-q", "feature-p"]);
    assert_eq!(st_reb, 409, "{err_reb}");
    assert_eq!(err_reb["code"], "paused", "{err_reb}");
    assert!(!rep_paused_path.exists());

    // (6) 取得途中 A 切換分支：
    // 6a. 切一次（race-1 -> race-2）應丟棄重來並成功取得 race-2。
    let make_race_repo = |folder_name: &str| {
        let dir = lab.root.path().join(folder_name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("which.txt"), "b1\n").unwrap();
        init_source_git(&dir, "race-1");
        for (b, content) in [("race-2", "b2\n"), ("race-3", "b3\n"), ("race-4", "b4\n")] {
            host_git(&dir, &["checkout", "-q", "-b", b]);
            fs::write(dir.join("which.txt"), content).unwrap();
            host_git(&dir, &["add", "-A"]);
            host_git(&dir, &["commit", "-q", "-m", b]);
        }
        host_git(&dir, &["checkout", "-q", "race-1"]);
        dir
    };

    let dir_race1 = make_race_repo("src-race-1");
    *src_holder.lock().unwrap() = dir_race1.clone();
    let (_, rep_race1_id, rep_race1_path) = create_git_share(&lab, "race-once", &dir_race1).await;
    *switch_queue.lock().unwrap() = vec!["race-2".into()];
    let (st_r1, cloned_r1) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_race1_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st_r1, 200, "{cloned_r1}");
    assert_eq!(cloned_r1["branch"], "race-2", "{cloned_r1}");
    assert_eq!(cloned_r1["sourceBranch"], "race-2", "{cloned_r1}");
    assert_eq!(
        fs::read_to_string(rep_race1_path.join("which.txt")).unwrap(),
        "b2\n"
    );

    // 6b. 連續切換超過上限（race-1 -> race-2 -> race-3 -> race-4）：最多重試 2 次後回 busy，不留下不符的副本。
    let dir_race2 = make_race_repo("src-race-2");
    *src_holder.lock().unwrap() = dir_race2.clone();
    let (_, rep_race2_id, rep_race2_path) = create_git_share(&lab, "race-many", &dir_race2).await;
    *switch_queue.lock().unwrap() = vec!["race-2".into(), "race-3".into(), "race-4".into()];
    let (st_r2, err_r2) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{rep_race2_id}/clone"),
            None,
        )
        .await;
    assert_eq!(st_r2, 503, "{err_r2}");
    assert_eq!(err_r2["code"], "busy", "{err_r2}");
    assert!(
        !rep_race2_path.exists(),
        "重試超限後不得留下內容與分支不符的副本"
    );
    let stages: Vec<_> = fs::read_dir(rep_race2_path.parent().unwrap())
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with(".clone-"))
        .collect();
    assert!(stages.is_empty(), "不得殘留暫存目錄：{stages:?}");

    if let Some(h) = holder.lock().unwrap().take() {
        h.abort();
    }
    lab.clean_groups().await;
}

// =============================================================================
// 2. 更新（fetch / update / check_source / info）：跨分支不亮 hasUpdate、refspec 升級與自訂保護、快進 --no-overwrite-ignore
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn update_and_fetch_scope_has_update_to_local_branch_upgrade_refspec_and_protect_ignored_files(
) {
    let lab = Lab::configured(true, None, true).await;
    let src = source(&lab);
    init_source_git(&src, "feature-a");

    let c = Copy::with(lab).await;
    let cloned = c.clone().await;
    assert_eq!(cloned["branch"], "feature-a");
    assert_eq!(cloned["sourceBranch"], "feature-a");

    // 模擬舊版單一分支副本的 remote.origin.fetch，驗證 fetch 會升級為萬用 refspec。
    host_git(
        &c.path,
        &[
            "config",
            "--local",
            "remote.origin.fetch",
            "+refs/heads/main:refs/remotes/origin/main",
        ],
    );

    // A 切換到 feature-b 並改檔：B 本地仍在 feature-a，不得顯示「有新版本」（hasUpdate / sourceChanged 皆為 false）。
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("only-b.txt"), "on-b\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "b1"]);

    let seen = wait_row(&c, "背景檢查觀察到來源切到 feature-b", |r| {
        r["sourceBranch"] == "feature-b"
    })
    .await;
    assert_eq!(seen["branch"], "feature-a", "{seen}");
    assert_eq!(seen["hasUpdate"], false, "跨分支不得顯示有新版本：{seen}");
    assert_eq!(
        seen["sourceChanged"], false,
        "跨分支不得對本地分支顯示 sourceChanged：{seen}"
    );

    // fetch 後：origin/feature-b 出現，且舊預設 refspec 已升級為 +refs/heads/*:refs/remotes/origin/*。
    let (st_f, fetched) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(st_f, 200, "{fetched}");
    assert_eq!(fetched["hasUpdate"], false, "{fetched}");
    assert_eq!(
        host_git(
            &c.path,
            &["config", "--local", "--get", "remote.origin.fetch"]
        ),
        "+refs/heads/*:refs/remotes/origin/*"
    );
    assert_eq!(
        host_git(
            &c.path,
            &["show", "refs/remotes/origin/feature-b:only-b.txt"]
        ),
        "on-b"
    );

    // 使用者自訂過 remote.origin.fetch 時，fetch 不可覆寫它。
    host_git(
        &c.path,
        &[
            "config",
            "--local",
            "remote.origin.fetch",
            "+refs/heads/custom/*:refs/remotes/origin/custom/*",
        ],
    );
    let (st_f2, _) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(st_f2, 200);
    assert_eq!(
        host_git(
            &c.path,
            &["config", "--local", "--get", "remote.origin.fetch"]
        ),
        "+refs/heads/custom/*:refs/remotes/origin/custom/*"
    );
    // 還原回萬用設定供後續測試。
    host_git(
        &c.path,
        &[
            "config",
            "--local",
            "remote.origin.fetch",
            "+refs/heads/*:refs/remotes/origin/*",
        ],
    );

    // 快進保護（`--no-overwrite-ignore`）：A 切回 feature-a 並新增追蹤檔 build.log，B 本地有被忽略的同名檔 build.log。
    host_git(&src, &["checkout", "-q", "feature-a"]);
    fs::write(src.join("build.log"), "tracked-on-a\n").unwrap();
    host_git(&src, &["add", "-f", "build.log"]);
    host_git(&src, &["commit", "-q", "-m", "add tracked build.log"]);

    fs::create_dir_all(c.path.join(".git/info")).unwrap();
    fs::write(c.path.join(".git/info/exclude"), "*.log\n").unwrap();
    fs::write(c.path.join("build.log"), "precious-local-ignored\n").unwrap();
    let head_before = host_git(&c.path, &["rev-parse", "HEAD"]);

    let (st_u, err_u) = c
        .lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await;
    assert_eq!(st_u, 409, "快進遇到被忽略同名檔應拒絕：{err_u}");
    assert!(
        !err_u["error"].as_str().unwrap_or_default().is_empty(),
        "{err_u}"
    );
    assert_eq!(
        fs::read_to_string(c.path.join("build.log")).unwrap(),
        "precious-local-ignored\n",
        "被忽略的本地檔不得被快進覆寫"
    );
    assert_eq!(host_git(&c.path, &["rev-parse", "HEAD"]), head_before);

    // 不在與來源同步的分支時，錯誤訊息寫實際來源分支名（feature-a），不寫死 main。
    host_git(&c.path, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_det, err_det) = c
        .lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await;
    assert_eq!(st_det, 409, "{err_det}");
    assert_eq!(err_det["code"], "detached", "{err_det}");
    assert!(
        err_det["error"]
            .as_str()
            .unwrap_or_default()
            .contains("feature-a"),
        "錯誤訊息應寫實際來源分支名：{err_det}"
    );

    c.lab.clean_groups().await;
}

// =============================================================================
// 3. 切換（POST /pool/replicas/{id}/switch）：所有拒絕條件逐一驗證且零改動
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn switch_refuses_every_unsafe_condition_without_touching_worktree_branches_or_head() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("hello.txt"), "on-feature-b\n").unwrap();
    fs::write(src.join("secret.log"), "tracked-secret-on-b\n").unwrap();
    host_git(&src, &["add", "-f", "hello.txt", "secret.log"]);
    host_git(&src, &["commit", "-q", "-m", "b-commit"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let c = Copy::with(lab).await;
    c.clone().await;
    fs::create_dir_all(c.path.join(".git/info")).unwrap();
    fs::write(c.path.join(".git/info/exclude"), "*.log\n").unwrap();

    // A 切到 feature-b，準備逐一測試所有拒絕條件。
    host_git(&src, &["checkout", "-q", "feature-b"]);

    // (1) 非法分支名：空字串、`-` 開頭、`HEAD`、`..`、控制字元、`@{`。
    let snap = snapshot_repo(&c.path);
    for bad in [
        "",
        "-option",
        "--help",
        "HEAD",
        "bad..name",
        "bad\x07",
        "@{-1}",
    ] {
        let (st, err) = switch_call(&c, json!({"branch": bad})).await;
        assert_eq!(st, 400, "非法分支名 {bad:?} 應回 400：{err}");
        assert_eq!(
            snapshot_repo(&c.path),
            snap,
            "非法分支名 {bad:?} 不得改動倉庫"
        );
    }

    // (2) 請求的分支不是 A 目前的分支（A 在 feature-b，請求 feature-a）-> 409 changed。
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-a"})).await;
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "changed", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);

    // (3) A 暫停（detached 與 rebase）-> 409 paused。
    host_git(&src, &["checkout", "-q", "--detach", "HEAD"]);
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "paused", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);

    fs::create_dir_all(src.join(".git/rebase-apply")).unwrap();
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    fs::remove_dir_all(src.join(".git/rebase-apply")).unwrap();
    host_git(&src, &["checkout", "-q", "feature-b"]);
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "paused", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);

    // (4) 有未提交的追蹤檔修改 -> 409 dirty。
    fs::write(c.path.join("hello.txt"), "dirty-tracked\n").unwrap();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "dirty", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    host_git(&c.path, &["checkout", "-q", "--", "hello.txt"]);

    // (5) 有未追蹤的檔 -> 409 dirty。
    fs::write(c.path.join("untracked.txt"), "keep-me\n").unwrap();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "dirty", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    fs::remove_file(c.path.join("untracked.txt")).unwrap();

    // (6) 未完成的 merge、rebase、cherry-pick、revert、bisect（5 種逐一驗證）。
    let head_oid = host_git(&c.path, &["rev-parse", "HEAD"]);
    for (marker, is_dir) in [
        ("MERGE_HEAD", false),
        ("rebase-merge", true),
        ("CHERRY_PICK_HEAD", false),
        ("REVERT_HEAD", false),
        ("BISECT_LOG", false),
    ] {
        let p = c.path.join(".git").join(marker);
        if is_dir {
            fs::create_dir_all(&p).unwrap();
        } else {
            fs::write(&p, format!("{head_oid}\n")).unwrap();
        }
        let snap = snapshot_repo(&c.path);
        let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
        if is_dir {
            fs::remove_dir_all(&p).unwrap();
        } else {
            fs::remove_file(&p).unwrap();
        }
        assert_eq!(st, 409, "{marker} 未完成時應拒絕：{err}");
        assert_eq!(snapshot_repo(&c.path), snap, "{marker} 拒絕時不得改動倉庫");
    }

    // (7) 本地不在任何分支上（detached HEAD）。
    host_git(&c.path, &["checkout", "-q", "--detach", "HEAD"]);
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "{err}");
    assert_eq!(err["code"], "detached", "{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    host_git(&c.path, &["checkout", "-q", "feature-a"]);

    // (8) 執行中的會話：
    // 8a. 副本裡的一般 shell 會話（即使帶成 session 參數也不得豁免，因 shell 不是閒置 AI）。
    let (st_sh, sh_sess) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "shell", "args": ["-c", "sleep 30"]})),
        )
        .await;
    assert_eq!(st_sh, 201, "{sh_sess}");
    let sh_id = sh_sess["id"].as_str().unwrap().to_string();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b", "session": sh_id})).await;
    assert_eq!(st, 409, "執行中的 shell 會話應擋下切換：{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    stop_session(&c.lab, &sh_id).await;

    // 8b & 8c. AI 會話（假 codex）：閒置但開了附屬終端時拒絕；AI 正在工作（rollout 有未結束的 task_started）時拒絕。
    let fake_tools = c.lab.root.path().join("fake-codex-tools");
    fs::create_dir_all(&fake_tools).unwrap();
    let busy_flag = fake_tools.join("busy-flag");
    let busy_ready = fake_tools.join("busy-ready");
    let rollout_dir = c.lab.root.path().join("home/.codex/sessions/2026/12/22");
    fs::create_dir_all(&rollout_dir).unwrap();
    let rollout_file =
        rollout_dir.join("rollout-2026-12-22T12-00-00-019b0000-0000-7000-8000-000000000099.jsonl");
    let fake_codex = fake_tools.join("fake-codex");
    fs::write(
        &fake_codex,
        format!(
            "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'codex-cli 0.177.3'; exit 0; fi\n\
             while :; do\n\
               if [ -f '{flag}' ]; then\n\
                 exec 3>>'{rollout}'\n\
                 printf '%s\\n' '{{\"timestamp\":\"2026-12-22T12:00:01.000Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"task_started\"}}}}' >&3\n\
                 : > '{ready}'\n\
                 while [ -f '{flag}' ]; do sleep 0.05; done\n\
                 printf '%s\\n' '{{\"timestamp\":\"2026-12-22T12:00:02.000Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"task_complete\"}}}}' >&3\n\
                 exec 3>&-\n\
               fi\n\
               sleep 0.05\n\
             done\n",
            flag = busy_flag.display(),
            rollout = rollout_file.display(),
            ready = busy_ready.display(),
        ),
    )
    .unwrap();
    fs::set_permissions(&fake_codex, fs::Permissions::from_mode(0o755)).unwrap();
    let (st_ag, set_ag) = c
        .lab
        .b_call(
            Method::PUT,
            "/agents/codex",
            Some(json!({"executable": fake_codex.to_str().unwrap()})),
        )
        .await;
    assert!(st_ag < 300, "{st_ag} {set_ag}");

    let (st_ai, ai_sess) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "codex"})),
        )
        .await;
    assert_eq!(st_ai, 201, "{ai_sess}");
    let ai_id = ai_sess["id"].as_str().unwrap().to_string();

    // 8b. AI 閒置，但開啟了一個附屬終端（POST /sessions/{id}/shells）-> 必須拒絕。
    let (st_sub, sub_shell) = c
        .lab
        .b_call(
            Method::POST,
            &format!("/sessions/{ai_id}/shells"),
            Some(json!({})),
        )
        .await;
    assert_eq!(st_sub, 201, "{sub_shell}");
    let sub_id = sub_shell["id"].as_str().unwrap().to_string();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b", "session": ai_id})).await;
    assert_eq!(st, 409, "附屬終端執行中時應擋下切換：{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    stop_session(&c.lab, &sub_id).await;

    // 8c. 發問的 AI 會話本身正在工作（Busy）-> 必須拒絕。
    fs::write(&busy_flag, "1").unwrap();
    wait_for("假 codex 寫入工作中 rollout", || busy_ready.exists()).await;
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b", "session": ai_id})).await;
    fs::remove_file(&busy_flag).unwrap();
    let _ = fs::remove_file(&busy_ready);
    assert_eq!(st, 409, "發問的 AI 正在工作時應擋下切換：{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    stop_session(&c.lab, &ai_id).await;

    // 8d. 另一個專案的會話把工作目錄（或子目錄專案）設在副本目錄內 -> 必須拒絕。
    let sub_in_rep = c.path.join("subdir");
    fs::create_dir_all(&sub_in_rep).unwrap();
    let (st_p, other_proj) = c
        .lab
        .b_call(
            Method::POST,
            "/projects",
            Some(json!({"name": "sub-in-replica", "path": sub_in_rep.to_str().unwrap()})),
        )
        .await;
    assert_eq!(st_p, 201, "{other_proj}");
    let (st_os, other_sess) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"projectId": other_proj["id"], "agent": "shell", "args": ["-c", "sleep 30"]})),
        )
        .await;
    assert_eq!(st_os, 201, "{other_sess}");
    let other_id = other_sess["id"].as_str().unwrap().to_string();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "工作目錄在副本內的會話執行中應擋下切換：{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    stop_session(&c.lab, &other_id).await;
    let _ = fs::remove_dir(&sub_in_rep);

    // (9) 被忽略的同名檔衝突（`--no-overwrite-ignore`）：
    // 9a. 本地尚無 feature-b，但有被忽略的 secret.log。
    fs::write(c.path.join("secret.log"), "local-ignored-secret\n").unwrap();
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "切換將覆蓋被忽略同名檔時應拒絕：{err}");
    assert_eq!(
        fs::read_to_string(c.path.join("secret.log")).unwrap(),
        "local-ignored-secret\n"
    );
    assert_eq!(snapshot_repo(&c.path), snap);

    // 9b. 本地已有無共同歷史的 feature-b（測試改名 `<分支>-old-<時間>` 後切換失敗必須完整回滾原分支名！）。
    let orphan_tree = host_git(&c.path, &["write-tree"]);
    let orphan_commit = host_git(
        &c.path,
        &["commit-tree", &orphan_tree, "-m", "independent-local-b"],
    );
    host_git(
        &c.path,
        &["update-ref", "refs/heads/feature-b", &orphan_commit],
    );
    let snap_with_orphan = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(
        st, 409,
        "無共同歷史改名後遇到被忽略檔衝突應拒絕並回滾：{err}"
    );
    assert_eq!(
        snapshot_repo(&c.path),
        snap_with_orphan,
        "改名失敗回滾後，工作目錄、所有本地分支與 HEAD 必須完全不變"
    );
    host_git(&c.path, &["branch", "-D", "feature-b"]);
    fs::remove_file(c.path.join("secret.log")).unwrap();

    // (10) 本地分支路徑衝突（`X` 與 `X/sub`，以及 `ns/child` 與 `ns`）-> 回報「本地分支名称冲突」，不刪改使用者分支。
    host_git(&src, &["checkout", "-q", "-b", "topic/sub"]);
    host_git(&c.path, &["branch", "topic"]);
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "topic/sub"})).await;
    assert_eq!(st, 409, "{err}");
    assert!(
        err["error"]
            .as_str()
            .unwrap_or_default()
            .contains("本地分支名称冲突"),
        "{err}"
    );
    assert_eq!(snapshot_repo(&c.path), snap);
    host_git(&c.path, &["branch", "-D", "topic"]);

    host_git(&src, &["checkout", "-q", "-b", "ns"]);
    host_git(&c.path, &["branch", "ns/child"]);
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "ns"})).await;
    assert_eq!(st, 409, "{err}");
    assert!(
        err["error"]
            .as_str()
            .unwrap_or_default()
            .contains("本地分支名称冲突"),
        "{err}"
    );
    assert_eq!(snapshot_repo(&c.path), snap);
    host_git(&c.path, &["branch", "-D", "ns/child"]);

    // (11) 目標分支已被另一個 worktree 使用 -> 拒絕並說明原因。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    let (st_f, _) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(st_f, 200);
    let wt_dir = c.lab.root.path().join("external-wt");
    host_git(
        &c.path,
        &[
            "branch",
            "--track",
            "feature-b",
            "refs/remotes/origin/feature-b",
        ],
    );
    host_git(
        &c.path,
        &[
            "worktree",
            "add",
            "-q",
            wt_dir.to_str().unwrap(),
            "feature-b",
        ],
    );
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "分支在另一個 worktree 使用中應拒絕：{err}");
    assert_eq!(snapshot_repo(&c.path), snap);
    host_git(
        &c.path,
        &["worktree", "remove", "--force", wt_dir.to_str().unwrap()],
    );
    host_git(&c.path, &["branch", "-D", "feature-b"]);

    // (12) 使用者自訂了 remote.origin.fetch 導致無法為新分支設定追蹤 -> 拒絕並回報原因，不改動設定或分支。
    host_git(
        &c.path,
        &[
            "config",
            "--local",
            "remote.origin.fetch",
            "+refs/heads/only/*:refs/remotes/origin/only/*",
        ],
    );
    let snap = snapshot_repo(&c.path);
    let (st, err) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 409, "自訂 fetch refspec 無法設追蹤時應拒絕：{err}");
    assert_eq!(
        host_git(
            &c.path,
            &["config", "--local", "--get", "remote.origin.fetch"]
        ),
        "+refs/heads/only/*:refs/remotes/origin/only/*"
    );
    assert_eq!(snapshot_repo(&c.path), snap);

    c.lab.clean_groups().await;
}

// =============================================================================
// 4. 切換（POST /pool/replicas/{id}/switch）：所有成功情況、快進失敗回報與無共同歷史保留提交
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn switch_succeeds_across_all_branch_states_and_preserves_every_local_commit() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("b.txt"), "b-v1\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "b-v1"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let c = Copy::with(lab).await;
    c.clone().await;
    fs::create_dir_all(c.path.join(".git/info")).unwrap();
    fs::write(c.path.join(".git/info/exclude"), "*.log\n").unwrap();

    // 設定閒置的假 codex AI 會話，驗證發問且閒置的 AI 會話可豁免並成功切換。
    let fake_tools = c.lab.root.path().join("idle-codex-tools");
    fs::create_dir_all(&fake_tools).unwrap();
    let fake_codex = fake_tools.join("fake-codex");
    fs::write(
        &fake_codex,
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'codex-cli 0.177.3'; exit 0; fi\nexec sleep 60\n",
    )
    .unwrap();
    fs::set_permissions(&fake_codex, fs::Permissions::from_mode(0o755)).unwrap();
    let (st_ag, _) = c
        .lab
        .b_call(
            Method::PUT,
            "/agents/codex",
            Some(json!({"executable": fake_codex.to_str().unwrap()})),
        )
        .await;
    assert!(st_ag < 300);
    let (st_ai, ai_sess) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "codex"})),
        )
        .await;
    assert_eq!(st_ai, 201, "{ai_sess}");
    let ai_id = ai_sess["id"].as_str().unwrap().to_string();

    // 在 feature-a 留一個未推送的本地提交，驗證切走後舊分支的提交完整保留。
    fs::write(c.path.join("local-a.txt"), "unpushed-on-a\n").unwrap();
    host_git(&c.path, &["add", "local-a.txt"]);
    host_git(&c.path, &["commit", "-q", "-m", "local commit on a"]);
    let commit_on_a = host_git(&c.path, &["rev-parse", "HEAD"]);

    // (1) 本地尚無 feature-b，帶著閒置的發問 AI 會話切換過去 -> 建立並追蹤 origin/feature-b。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    let (st, res1) = switch_call(&c, json!({"branch": "feature-b", "session": ai_id})).await;
    assert_eq!(st, 200, "{res1}");
    assert_eq!(res1["result"], "switched", "{res1}");
    assert_eq!(res1["note"], Value::Null, "{res1}");
    assert_eq!(res1["replica"]["branch"], "feature-b", "{res1}");
    assert_eq!(fs::read_to_string(c.path.join("b.txt")).unwrap(), "b-v1\n");
    assert_eq!(
        host_git(&c.path, &["rev-parse", "--abbrev-ref", "@{u}"]),
        "origin/feature-b"
    );
    assert_eq!(
        host_git(&c.path, &["rev-parse", "refs/heads/feature-a"]),
        commit_on_a,
        "舊分支 feature-a 的未推送提交必須完整保留"
    );
    stop_session(&c.lab, &ai_id).await;

    // (2) 已在目標分支且已是最新 -> up_to_date, files=0, note=null。
    let (st, res2) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 200, "{res2}");
    assert_eq!(res2["result"], "up_to_date", "{res2}");
    assert_eq!(res2["files"], 0, "{res2}");
    assert_eq!(res2["note"], Value::Null, "{res2}");

    // (3) 目標分支已存在於本地且只領先（ahead > 0, behind == 0）：切回 feature-a -> note = "ahead"，提交保留。
    host_git(&src, &["checkout", "-q", "feature-a"]);
    let (st, res3) = switch_call(&c, json!({"branch": "feature-a"})).await;
    assert_eq!(st, 200, "{res3}");
    assert_eq!(res3["result"], "switched", "{res3}");
    assert_eq!(res3["note"], "ahead", "{res3}");
    assert_eq!(host_git(&c.path, &["rev-parse", "HEAD"]), commit_on_a);

    // (4) 目標分支已存在於本地且只落後（ahead == 0, behind > 0）：A 在 feature-b 前進一筆，B 切過去並自動快進。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    fs::write(src.join("b.txt"), "b-v2\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "b-v2"]);
    let (st, res4) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 200, "{res4}");
    assert_eq!(res4["result"], "switched", "{res4}");
    assert_eq!(res4["note"], Value::Null, "{res4}");
    assert_eq!(fs::read_to_string(c.path.join("b.txt")).unwrap(), "b-v2\n");

    // (5) 目標分支已存在於本地且分叉（ahead > 0, behind > 0）：A 在 feature-a 前進一筆，B 的 feature-a 另有本地提交 -> note = "diverged"。
    host_git(&src, &["checkout", "-q", "feature-a"]);
    fs::write(src.join("a-remote.txt"), "from-a\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "a-v2"]);
    let (st, res5) = switch_call(&c, json!({"branch": "feature-a"})).await;
    assert_eq!(st, 200, "{res5}");
    assert_eq!(res5["result"], "switched", "{res5}");
    assert_eq!(res5["note"], "diverged", "{res5}");
    assert_eq!(host_git(&c.path, &["rev-parse", "HEAD"]), commit_on_a);

    // (6) 切換成功而快進失敗：本地 feature-b 在 b-v2（不含 cache.log），A 在 feature-b 新增追蹤檔 cache.log，
    //     B 工作樹有被忽略的 cache.log。從 feature-a 切到 feature-b 時，切換本身成功，隨後快進因 --no-overwrite-ignore 失敗，
    //     回應實際所在分支 feature-b、note = "update_failed" 與原因，且被忽略檔內容不變。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    fs::write(src.join("cache.log"), "tracked-cache-from-a\n").unwrap();
    host_git(&src, &["add", "-f", "cache.log"]);
    host_git(&src, &["commit", "-q", "-m", "b-v3-cache"]);
    fs::write(c.path.join("cache.log"), "local-ignored-cache\n").unwrap();
    let (st, res6) = switch_call(&c, json!({"branch": "feature-b"})).await;
    assert_eq!(st, 200, "{res6}");
    assert_eq!(res6["result"], "switched", "{res6}");
    assert_eq!(res6["note"], "update_failed", "{res6}");
    assert_eq!(res6["replica"]["branch"], "feature-b", "{res6}");
    assert!(
        !res6["reason"].as_str().unwrap_or_default().is_empty(),
        "快進失敗應附原因：{res6}"
    );
    assert_eq!(
        fs::read_to_string(c.path.join("cache.log")).unwrap(),
        "local-ignored-cache\n"
    );
    fs::remove_file(c.path.join("cache.log")).unwrap();

    // (7) 沒有共同歷史（A 撤下重建同名分支）：
    // 7a. B 目前在別的分支（feature-b），本地有一支獨立起點且含未推送提交的 `reborn`；A 也新建了獨立起點的 `reborn`。
    host_git(&src, &["checkout", "-q", "--orphan", "reborn"]);
    host_git(&src, &["rm", "-rf", "-q", "."]);
    fs::write(src.join("reborn.txt"), "from-a-reborn\n").unwrap();
    host_git(&src, &["add", "reborn.txt"]);
    host_git(&src, &["commit", "-q", "-m", "a-reborn"]);

    // 在 B 建立無共同歷史的本地 `reborn` 提交。
    let blob = host_git(&c.path, &["hash-object", "-w", "--stdin"]);
    let _ = blob;
    fs::write(c.path.join("tmp-orphan.log"), "unpushed-orphan-1\n").unwrap();
    let blob_oid = host_git(&c.path, &["hash-object", "-w", "tmp-orphan.log"]);
    fs::remove_file(c.path.join("tmp-orphan.log")).unwrap();
    let tree_in = format!("100644 blob {blob_oid}\torphan1.txt\n");
    let (git_bin, git_path) = git_binary_and_path();
    let mut mktree = Command::new(git_bin)
        .arg("mktree")
        .current_dir(&c.path)
        .env("PATH", git_path)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    std::io::Write::write_all(&mut mktree.stdin.take().unwrap(), tree_in.as_bytes()).unwrap();
    let orphan_tree1 = String::from_utf8(mktree.wait_with_output().unwrap().stdout)
        .unwrap()
        .trim()
        .to_string();
    let orphan_commit1 = host_git(&c.path, &["commit-tree", &orphan_tree1, "-m", "b-orphan-1"]);
    host_git(
        &c.path,
        &["update-ref", "refs/heads/reborn", &orphan_commit1],
    );

    let (st, res7a) = switch_call(&c, json!({"branch": "reborn"})).await;
    assert_eq!(st, 200, "{res7a}");
    assert_eq!(res7a["result"], "switched", "{res7a}");
    let archived1 = res7a["archivedBranch"]
        .as_str()
        .expect("應回傳改名後的舊分支名稱");
    assert!(archived1.starts_with("reborn-old-"), "{archived1}");
    assert_eq!(
        host_git(&c.path, &["rev-parse", &format!("refs/heads/{archived1}")]),
        orphan_commit1,
        "未推送的提交必須在改名後的分支找得到"
    );
    assert_eq!(
        fs::read_to_string(c.path.join("reborn.txt")).unwrap(),
        "from-a-reborn\n"
    );

    // 7b. B 本地目前**就在** `reborn` 分支上，且有未推送提交；而 A 把 `reborn` 撤下並以新的獨立起點重建。
    // （在 A 的影子倉庫替換 `refs/heads/reborn` 為全新獨立起點，並在工作目錄寫相同內容讓快照不覆蓋）
    fs::write(c.path.join("mine-on-reborn.txt"), "keep-my-work\n").unwrap();
    host_git(&c.path, &["add", "mine-on-reborn.txt"]);
    host_git(&c.path, &["commit", "-q", "-m", "my unpushed on reborn"]);
    let orphan_commit2 = host_git(&c.path, &["rev-parse", "HEAD"]);

    // 讓 A 刪掉並重建獨立的 `reborn2`？不，直接測同名的 `reborn`：先把 A 切到 feature-a 刪掉 reborn 再重建 orphan reborn，
    // 並把 A 影子倉庫的 refs/heads/reborn 刪掉，讓下次 fetch 以全新獨立起點建立 refs/heads/reborn！
    host_git(&src, &["checkout", "-q", "feature-a"]);
    host_git(&src, &["branch", "-D", "reborn"]);
    host_git(&src, &["checkout", "-q", "--orphan", "reborn"]);
    host_git(&src, &["rm", "-rf", "-q", "."]);
    fs::write(src.join("reborn.txt"), "from-a-reborn-v2\n").unwrap();
    host_git(&src, &["add", "reborn.txt"]);
    host_git(&src, &["commit", "-q", "-m", "a-reborn-v2"]);
    host_git(
        &paths(&c.lab).shadow_git,
        &["update-ref", "-d", "refs/heads/reborn"],
    );

    let (st, res7b) = switch_call(&c, json!({"branch": "reborn"})).await;
    assert_eq!(st, 200, "{res7b}");
    assert_eq!(res7b["result"], "switched", "{res7b}");
    let archived2 = res7b["archivedBranch"]
        .as_str()
        .expect("目前就在該分支時也應改名並回傳改名後的名稱");
    assert!(archived2.starts_with("reborn-old-"), "{archived2}");
    assert_ne!(archived2, archived1);
    assert_eq!(
        host_git(&c.path, &["rev-parse", &format!("refs/heads/{archived2}")]),
        orphan_commit2,
        "原本在 reborn 上的未推送提交必須保留在改名後的分支"
    );
    assert_eq!(
        fs::read_to_string(c.path.join("reborn.txt")).unwrap(),
        "from-a-reborn-v2\n"
    );
    assert_eq!(res7b["replica"]["branch"], "reborn");

    c.lab.clean_groups().await;
}

// =============================================================================
// 5. 推送（指紋含分支名、分支不符／暫停在提交前擋下）、開新會話 presync、清單較舊不跳動不重複通知
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_fingerprint_pre_commit_branch_check_presync_and_stale_available_stability() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("b.txt"), "b\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "b"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let c = Copy::with(lab).await;
    c.clone().await;

    // (1) 兩個分支指向同一個提交時，push-preview 的指紋必須不同。
    let (st1, pv_a) = c
        .lab
        .b_call(Method::POST, &c.route("/push-preview"), None)
        .await;
    assert_eq!(st1, 200, "{pv_a}");
    host_git(&c.path, &["checkout", "-q", "-b", "same-commit-branch"]);
    // 讓 same-commit-branch 也有對應的 origin 引用以通過 tracking 檢查，且指向完全相同的提交。
    let head_oid = host_git(&c.path, &["rev-parse", "HEAD"]);
    host_git(
        &c.path,
        &[
            "update-ref",
            "refs/remotes/origin/same-commit-branch",
            &head_oid,
        ],
    );
    let (st2, pv_other) = c
        .lab
        .b_call(Method::POST, &c.route("/push-preview"), None)
        .await;
    assert_eq!(st2, 200, "{pv_other}");
    assert_ne!(
        pv_a["fingerprint"], pv_other["fingerprint"],
        "同一個提交在不同分支上的指紋必須不同"
    );
    host_git(&c.path, &["checkout", "-q", "feature-a"]);
    host_git(&c.path, &["branch", "-D", "same-commit-branch"]);
    host_git(
        &c.path,
        &["update-ref", "-d", "refs/remotes/origin/same-commit-branch"],
    );

    // (2) 清單（Available）較舊仍寫 feature-a，而 `/check` 已觀察到 A 切到 feature-b：
    //     先用開新會話 presync 觸發 `/check`（同時驗 presync 回 source_switched、不更新、不讓 A 快照）。
    let shadow_refs_before = host_git(&paths(&c.lab).shadow_git, &["for-each-ref", "refs/heads"]);
    host_git(&src, &["checkout", "-q", "feature-b"]);

    // 連接 B 的 /api/v1/events WebSocket，觀察 pool 通知次數與 sourceBranch 穩定性。
    let ws_url = format!(
        "{}/api/v1/events",
        c.lab
            .b
            .url()
            .trim_end_matches('/')
            .replacen("http", "ws", 1)
    );
    let mut ws_req = ws_url.into_client_request().unwrap();
    ws_req.headers_mut().insert(
        "authorization",
        format!("Bearer {}", c.lab.b.token).parse().unwrap(),
    );
    let (mut events_ws, _) = connect_async(ws_req).await.unwrap();

    let (st_s, sess_sw) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "shell", "args": ["-c", "exit 0"]})),
        )
        .await;
    assert_eq!(st_s, 201, "{sess_sw}");
    assert_eq!(
        sess_sw["poolPresync"],
        json!({
            "state": "source_switched",
            "branch": "feature-a",
            "sourceBranch": "feature-b",
        }),
        "{sess_sw}"
    );
    stop_session(&c.lab, sess_sw["id"].as_str().unwrap()).await;
    // A 沒有因為 presync 產生新快照，因此 A 的 /pool/available 資料庫欄位仍是舊的 feature-a！
    assert_eq!(
        host_git(&paths(&c.lab).shadow_git, &["for-each-ref", "refs/heads"]),
        shadow_refs_before,
        "分支不符時 presync 不得觸發 fetch 讓 A 快照"
    );
    let (st_av, avail_from_a) = c
        .lab
        .b_call(
            Method::GET,
            &format!("/pool/servers/{}/available", c.lab.server),
            None,
        )
        .await;
    assert_eq!(st_av, 200, "{avail_from_a}");
    assert_eq!(
        avail_from_a["shares"][0]["branch"], "feature-a",
        "確認 A 給對端的 Available 清單仍停在舊快照 feature-a：{avail_from_a}"
    );
    assert_eq!(row(&c).await["sourceBranch"], "feature-b");

    // (3) 推送（push）：B 在 feature-a 有未提交改動，已知來源在 feature-b：
    //     push 內部會先 refresh（讀到舊 Available=feature-a，必須經 /check 確認仍為 feature-b 而不能被蓋回 feature-a！），
    //     並在建立任何本地提交之前回 409 branch_mismatch！
    let head_before_push = host_git(&c.path, &["rev-parse", "HEAD"]);
    fs::write(c.path.join("uncommitted.txt"), "do-not-commit\n").unwrap();
    let (st_p, err_p) = c
        .lab
        .b_call(Method::POST, &c.route("/push"), Some(json!({})))
        .await;
    assert_eq!(st_p, 409, "{err_p}");
    assert_eq!(err_p["code"], "branch_mismatch", "{err_p}");
    let expected_msg = format!(
        "「{}」当前在 feature-b，请先在「{}」切换回 feature-a",
        row(&c).await["serverName"].as_str().unwrap(),
        row(&c).await["serverName"].as_str().unwrap(),
    );
    assert_eq!(err_p["error"], expected_msg, "{err_p}");
    assert_eq!(
        host_git(&c.path, &["rev-parse", "HEAD"]),
        head_before_push,
        "分支不符時不得在本地建立提交"
    );
    assert_eq!(row(&c).await["sourceBranch"], "feature-b");

    // 先排空先前累積的 events 訊息，接著再連續觸發 refresh（經失敗的 push，完全不快照 A），
    // 驗證舊清單 Available=feature-a 與 /check=feature-b 並存時 sourceBranch 不跳動、且不會重複送出 pool 通知。
    while timeout(Duration::from_millis(200), events_ws.next())
        .await
        .is_ok()
    {}
    for _ in 0..2 {
        let (st_p2, err_p2) = c
            .lab
            .b_call(Method::POST, &c.route("/push"), Some(json!({})))
            .await;
        assert_eq!(st_p2, 409);
        assert_eq!(err_p2["code"], "branch_mismatch");
        assert_eq!(row(&c).await["sourceBranch"], "feature-b");
    }
    let mut dup_replica_events = 0usize;
    while let Ok(Some(Ok(TungMessage::Text(txt)))) =
        timeout(Duration::from_millis(300), events_ws.next()).await
    {
        if let Ok(v) = serde_json::from_str::<Value>(&txt) {
            if v["type"] == "pool" && v["scope"] == "replica" && v["id"] == c.id {
                dup_replica_events += 1;
            }
        }
    }
    assert_eq!(
        dup_replica_events, 0,
        "source_branch 未改變時不得因舊清單重複通知頁面"
    );

    // (4) A 暫停時：push 在建立提交前就回 409 paused；presync 回 source_paused 且不更新。
    host_git(&src, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_pp, err_pp) = c
        .lab
        .b_call(Method::POST, &c.route("/push"), Some(json!({})))
        .await;
    assert_eq!(st_pp, 409, "{err_pp}");
    assert_eq!(err_pp["code"], "paused", "{err_pp}");
    assert_eq!(
        host_git(&c.path, &["rev-parse", "HEAD"]),
        head_before_push,
        "來源暫停時不得在本地建立提交"
    );
    fs::remove_file(c.path.join("uncommitted.txt")).unwrap();

    let (st_sp, sess_paused) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "shell", "args": ["-c", "exit 0"]})),
        )
        .await;
    assert_eq!(st_sp, 201, "{sess_paused}");
    assert_eq!(
        sess_paused["poolPresync"],
        json!({"state": "source_paused"}),
        "{sess_paused}"
    );
    stop_session(&c.lab, sess_paused["id"].as_str().unwrap()).await;

    // 暫停時保留上次已知的 sourceBranch（feature-b），只把 sourcePaused 設為 true。
    let paused_row = row(&c).await;
    assert_eq!(paused_row["sourceBranch"], "feature-b", "{paused_row}");
    assert_eq!(paused_row["sourcePaused"], true, "{paused_row}");

    c.lab.clean_groups().await;
}

// =============================================================================
// 6. 舊版 A（沒有分支欄位）：直連與反向通道的取得、更新、推送皆與原本一致
// =============================================================================

#[derive(Clone)]
struct LegacyAProxy {
    target_addr: String,
    is_reverse: bool,
    http: reqwest::Client,
}

fn strip_legacy_shares(shares: &mut Value) {
    if let Some(arr) = shares.as_array_mut() {
        for item in arr {
            if let Some(obj) = item.as_object_mut() {
                obj.remove("branch");
                obj.remove("versioned");
                obj.remove("syncState");
            }
        }
    }
}

fn strip_ready_frame(raw: &[u8]) -> Vec<u8> {
    if raw.first() == Some(&(frame::Kind::Ready as u8)) {
        if let Ok(mut v) = serde_json::from_slice::<Value>(&raw[1..]) {
            if let Some(obj) = v.as_object_mut() {
                obj.remove("branch");
                obj.remove("versioned");
                obj.remove("syncState");
            }
            let mut out = vec![frame::Kind::Ready as u8];
            out.extend_from_slice(&serde_json::to_vec(&v).unwrap());
            return out;
        }
    }
    raw.to_vec()
}

fn strip_reverse_packet_from_old_a(raw: &[u8]) -> Vec<u8> {
    if raw.len() < 4 {
        return raw.to_vec();
    }
    let stream_id = u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]);
    if stream_id == 0 {
        if let Ok(mut pkt) = serde_json::from_slice::<Value>(&raw[4..]) {
            match pkt["type"].as_str() {
                Some("hello") => {
                    pkt.as_object_mut().unwrap().remove("branches");
                    strip_legacy_shares(&mut pkt["shares"]);
                }
                Some("catalog") => {
                    strip_legacy_shares(&mut pkt["shares"]);
                }
                Some("rpc_response") => {
                    if let Some(ok) = pkt["result"]["Ok"].as_object_mut() {
                        match ok.get("kind").and_then(Value::as_str) {
                            Some("available") => {
                                if let Some(sh) = ok.get_mut("shares") {
                                    strip_legacy_shares(sh);
                                }
                            }
                            Some("probe") => {
                                ok.remove("branches");
                                ok.remove("branch");
                                ok.remove("versioned");
                                ok.remove("syncState");
                            }
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
            let mut out = Vec::with_capacity(raw.len());
            out.extend_from_slice(&0u32.to_be_bytes());
            out.extend_from_slice(&serde_json::to_vec(&pkt).unwrap());
            return out;
        }
    } else if raw.len() >= 5 && raw[4] == 1 {
        let stripped = strip_ready_frame(&raw[5..]);
        let mut out = Vec::with_capacity(5 + stripped.len());
        out.extend_from_slice(&stream_id.to_be_bytes());
        out.push(1);
        out.extend_from_slice(&stripped);
        return out;
    }
    raw.to_vec()
}

async fn legacy_ws_handler(
    State(proxy): State<LegacyAProxy>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    let pq = uri
        .path_and_query()
        .map(|v| v.as_str().to_string())
        .unwrap_or_else(|| uri.path().to_string());
    let ws_url = format!("ws://{}{pq}", proxy.target_addr);
    let mut req = ws_url.into_client_request().unwrap();
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(
            key,
            "host"
                | "connection"
                | "upgrade"
                | "sec-websocket-key"
                | "sec-websocket-version"
                | "sec-websocket-extensions"
        ) {
            continue;
        }
        req.headers_mut().insert(name.clone(), val.clone());
    }
    let Ok((upstream, _)) = connect_async(req).await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let is_reverse = proxy.is_reverse;
    ws.on_upgrade(move |downstream| async move {
        let (mut down_tx, mut down_rx) = downstream.split();
        let (mut up_tx, mut up_rx) = upstream.split();
        let d2u = async move {
            while let Some(Ok(msg)) = down_rx.next().await {
                match msg {
                    AxumWsMessage::Binary(b) => {
                        let out = if is_reverse {
                            strip_reverse_packet_from_old_a(&b)
                        } else {
                            b.to_vec()
                        };
                        if up_tx.send(TungMessage::Binary(out.into())).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Ping(p) => {
                        if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Pong(p) => {
                        if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Close(_) => break,
                    _ => break,
                }
            }
            let _ = up_tx.close().await;
        };
        let u2d = async move {
            while let Some(Ok(msg)) = up_rx.next().await {
                match msg {
                    TungMessage::Binary(b) => {
                        let out = if is_reverse {
                            b.to_vec()
                        } else {
                            strip_ready_frame(&b)
                        };
                        if down_tx
                            .send(AxumWsMessage::Binary(out.into()))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    TungMessage::Ping(p) => {
                        if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Pong(p) => {
                        if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Close(_) => break,
                    _ => break,
                }
            }
            let _ = down_tx.close().await;
        };
        let _ = tokio::join!(d2u, u2d);
    })
    .into_response()
}

async fn legacy_http_handler(
    State(proxy): State<LegacyAProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    let is_avail = path == "/api/v1/pool/available";
    let pq = if query.is_empty() {
        path
    } else {
        format!("{path}?{query}")
    };
    let method = reqwest::Method::from_bytes(req.method().as_str().as_bytes()).unwrap();
    let body = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let mut builder = proxy
        .http
        .request(method, format!("http://{}{pq}", proxy.target_addr));
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body.is_empty() {
        builder = builder.body(body.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let ct = resp.headers().get("content-type").cloned();
    let mut bytes = resp.bytes().await.unwrap_or_default().to_vec();
    if status.is_success() {
        if is_check {
            if let Ok(v) = serde_json::from_slice::<Value>(&bytes) {
                bytes = json!({"head": v["head"], "changed": v["changed"]})
                    .to_string()
                    .into_bytes();
            }
        } else if is_avail {
            if let Ok(mut v) = serde_json::from_slice::<Value>(&bytes) {
                strip_legacy_shares(&mut v["shares"]);
                bytes = serde_json::to_vec(&v).unwrap();
            }
        }
    }
    let mut out = Response::builder()
        .status(status)
        .body(Body::from(bytes))
        .unwrap();
    if let Some(ct) = ct {
        out.headers_mut().insert("content-type", ct);
    }
    out
}

fn spawn_legacy_proxy(
    target_addr: String,
    is_reverse: bool,
) -> (String, tokio::task::JoinHandle<()>) {
    let proxy = LegacyAProxy {
        target_addr,
        is_reverse,
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .timeout(WAIT)
            .build()
            .unwrap(),
    };
    let ws_route = if is_reverse {
        "/api/v1/pool/reverse-channel"
    } else {
        "/api/v1/pool/git"
    };
    let app = Router::new()
        .route(ws_route, get(legacy_ws_handler))
        .fallback(legacy_http_handler)
        .with_state(proxy);
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let addr = std_listener.local_addr().unwrap();
    let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
    let task = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (format!("http://{addr}/"), task)
}

async fn backend_call(
    client: &reqwest::Client,
    backend: &TestBackend,
    method: Method,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut req = client
        .request(method, backend.api(path))
        .bearer_auth(&backend.token);
    if let Some(b) = body {
        req = req
            .header("content-type", "application/json")
            .body(b.to_string());
    }
    let resp = req.send().await.unwrap();
    let status = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap();
    let val: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, val)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn legacy_source_without_branch_fields_works_over_direct_and_reverse() {
    // (A) 直連：舊版 A（無分支欄位）-> 取得、更新、推送與原本一致。
    let direct_task = Arc::new(Mutex::new(None));
    let dt = Arc::clone(&direct_task);
    let lab = Lab::build(
        true,
        None,
        false,
        false,
        Some(Box::new(move |a: &TestBackend| {
            let (url, task) = spawn_legacy_proxy(a.address.clone(), false);
            *dt.lock().unwrap() = Some(task);
            url
        })),
    )
    .await;
    let src = source(&lab);
    init_source_git(&src, "main");
    let c = Copy::with(lab).await;
    let cloned = c.clone().await;
    assert_eq!(cloned["branch"], "main", "{cloned}");
    assert!(cloned.get("sourceBranch").is_none(), "{cloned}");

    fs::write(src.join("hello.txt"), "direct-old-a-v2\n").unwrap();
    let (st_u, updated) = c
        .lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await;
    assert_eq!(st_u, 200, "{updated}");
    assert_eq!(updated["result"], "updated", "{updated}");
    assert_eq!(
        fs::read_to_string(c.path.join("hello.txt")).unwrap(),
        "direct-old-a-v2\n"
    );

    fs::write(c.path.join("hello.txt"), "direct-from-b\n").unwrap();
    let (st_p, pushed) = c
        .lab
        .b_call(Method::POST, &c.route("/push"), Some(json!({})))
        .await;
    assert_eq!(st_p, 200, "{pushed}");
    assert_eq!(pushed["push"]["state"], "synced", "{pushed}");
    assert_eq!(
        fs::read_to_string(src.join("hello.txt")).unwrap(),
        "direct-from-b\n"
    );
    if let Some(t) = direct_task.lock().unwrap().take() {
        t.abort();
    }
    c.lab.clean_groups().await;

    // (B) 反向通道（A -> B）：舊版 A（無分支欄位）-> 取得、更新、推送與原本一致。
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let (b_proxy_url, rev_task) = spawn_legacy_proxy(b.address.clone(), true);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    assert_eq!(paired["state"], "online", "{paired}");
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();

    let rev_src = root.path().join("rev-src");
    fs::create_dir_all(&rev_src).unwrap();
    fs::write(rev_src.join("rev.txt"), "rev-v1\n").unwrap();
    init_source_git(&rev_src, "main");

    let (st_pr, proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "rev-proj", "path": rev_src.to_str().unwrap()})),
    )
    .await;
    assert_eq!(st_pr, 201, "{proj}");
    let (st_sh, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "rev-share", "path": rev_src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    assert!(matches!(st_sh, 200 | 201), "{share}");

    // 透過 /pool/execute 在 B 建立反向副本（經 LegacyAProxy 剝除所有分支欄位）。
    let (st_ex, ex) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "legacy-rev-1",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ex, 201, "{ex}");
    let rep_id = ex["replicaId"].as_str().unwrap().to_string();

    let (st_rl, rlist) = backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
    assert_eq!(st_rl, 200, "{rlist}");
    let rep_row = &rlist["replicas"][0];
    assert_eq!(rep_row["id"], rep_id);
    assert_eq!(rep_row["branch"], "main", "{rep_row}");
    assert!(rep_row.get("sourceBranch").is_none(), "{rep_row}");
    let rep_path = PathBuf::from(rep_row["path"].as_str().unwrap());

    // 更新
    fs::write(rev_src.join("rev.txt"), "rev-v2\n").unwrap();
    let (st_up, up) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/update"),
        Some(json!({})),
    )
    .await;
    assert_eq!(st_up, 200, "{up}");
    assert_eq!(up["result"], "updated", "{up}");
    assert_eq!(
        fs::read_to_string(rep_path.join("rev.txt")).unwrap(),
        "rev-v2\n"
    );

    // 推送
    fs::write(rep_path.join("rev.txt"), "rev-from-b\n").unwrap();
    let (st_pu, pu) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/push"),
        Some(json!({})),
    )
    .await;
    assert_eq!(st_pu, 200, "{pu}");
    assert_eq!(pu["push"]["state"], "synced", "{pu}");
    assert_eq!(
        fs::read_to_string(rev_src.join("rev.txt")).unwrap(),
        "rev-from-b\n"
    );

    rev_task.abort();
}

// =============================================================================
// 7. 副本在自己建立的分支（無 origin/<分支>）時，推送回 detached、開新會話回 None；
//             origin 有該分支而來源切走時，仍回 branch_mismatch 與 source_switched
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn self_created_branch_vs_origin_branch_for_push_and_presync() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    init_source_git(&src, "main");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("b.txt"), "on-b\n").unwrap();
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "b"]);
    host_git(&src, &["checkout", "-q", "main"]);

    let c = Copy::with(lab).await;
    c.clone().await;

    // B 的使用者／AI 自己建立 fix-1（A 從未有過 fix-1，origin/fix-1 不存在），A 在 main。
    host_git(&c.path, &["checkout", "-q", "-b", "fix-1"]);
    let head_before = host_git(&c.path, &["rev-parse", "HEAD"]);

    // 自己建立的分支開新會話，維持「不比對也不提示」（poolPresync 為空，不誤報 source_switched）。
    let (st_s1, sess_self) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "shell", "args": ["-c", "exit 0"]})),
        )
        .await;
    assert_eq!(st_s1, 201, "{sess_self}");
    assert!(
        sess_self.get("poolPresync").is_none(),
        "自己建立的分支開新會話不應提示 source_switched：{sess_self}"
    );
    stop_session(&c.lab, sess_self["id"].as_str().unwrap()).await;

    // 自己建立的分支直接推送，應回 detached（請使用者切換到來源分支），不回 branch_mismatch，也不建立本地提交。
    fs::write(c.path.join("fix.txt"), "work-on-fix-1\n").unwrap();
    let (st_p1, err_self) = c
        .lab
        .b_call(Method::POST, &c.route("/push"), Some(json!({})))
        .await;
    assert_eq!(st_p1, 409, "{err_self}");
    assert_eq!(
        err_self["code"], "detached",
        "自己建立的分支推送應回 detached 而非 branch_mismatch：{err_self}"
    );
    assert!(
        err_self["error"]
            .as_str()
            .unwrap_or_default()
            .contains("main"),
        "{err_self}"
    );
    assert_eq!(
        host_git(&c.path, &["rev-parse", "HEAD"]),
        head_before,
        "拒絕推送時不得建立本地提交"
    );
    fs::remove_file(c.path.join("fix.txt")).unwrap();

    // 對照：切回來自來源的 main（origin/main 存在），而 A 切換到 feature-b 時，仍回 source_switched 與 branch_mismatch。
    host_git(&c.path, &["checkout", "-q", "main"]);
    host_git(&src, &["checkout", "-q", "feature-b"]);

    let (st_s2, sess_origin) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId": c.id, "agent": "shell", "args": ["-c", "exit 0"]})),
        )
        .await;
    assert_eq!(st_s2, 201, "{sess_origin}");
    assert_eq!(
        sess_origin["poolPresync"],
        json!({
            "state": "source_switched",
            "branch": "main",
            "sourceBranch": "feature-b",
        }),
        "{sess_origin}"
    );
    stop_session(&c.lab, sess_origin["id"].as_str().unwrap()).await;

    fs::write(c.path.join("on-main.txt"), "work-on-main\n").unwrap();
    let (st_p2, err_origin) = c
        .lab
        .b_call(Method::POST, &c.route("/push"), Some(json!({})))
        .await;
    assert_eq!(st_p2, 409, "{err_origin}");
    assert_eq!(err_origin["code"], "branch_mismatch", "{err_origin}");
    assert_eq!(host_git(&c.path, &["rev-parse", "HEAD"]), head_before);

    c.lab.clean_groups().await;
}

// =============================================================================
// 8. 同名分支但沒有共同歷史時，update 回 409 unrelated、local.unrelated 為 true，
//        切換後變回 false，且原有提交在改名後的分支完整保留
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unrelated_history_reports_local_unrelated_update_code_and_recovers_via_switch() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    init_source_git(&src, "main");

    let c = Copy::with(lab).await;
    let cloned = c.clone().await;
    assert_eq!(cloned["local"]["unrelated"], false, "{cloned}");

    // B 在 main 做一筆尚未推送的本地提交。
    fs::write(c.path.join("local-work.txt"), "my-local-commit\n").unwrap();
    host_git(&c.path, &["add", "local-work.txt"]);
    host_git(&c.path, &["commit", "-q", "-m", "local work"]);
    let local_commit = host_git(&c.path, &["rev-parse", "HEAD"]);

    // 先對照有共同歷史的分叉：update 回 diverged，local.unrelated 仍為 false。
    fs::write(src.join("a-next.txt"), "common-history\n").unwrap();
    host_git(&src, &["add", "a-next.txt"]);
    host_git(&src, &["commit", "-q", "-m", "a-next"]);
    let (st_div, err_div) = c
        .lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await;
    assert_eq!(st_div, 409, "{err_div}");
    assert_eq!(err_div["code"], "diverged", "{err_div}");
    let row_div = row(&c).await;
    assert_eq!(row_div["local"]["unrelated"], false, "{row_div}");

    // A 重新建立沒有共同歷史的同名 main 分支（同步移除影子倉庫舊 main 引用以模擬全新歷史）。
    host_git(&src, &["checkout", "-q", "--orphan", "recreated-root"]);
    host_git(&src, &["rm", "-rf", "-q", "."]);
    fs::write(src.join("fresh.txt"), "brand-new-history\n").unwrap();
    host_git(&src, &["add", "fresh.txt"]);
    host_git(&src, &["commit", "-q", "-m", "brand new root"]);
    host_git(&src, &["branch", "-M", "recreated-root", "main"]);
    host_git(
        &paths(&c.lab).shadow_git,
        &["update-ref", "-d", "refs/heads/main"],
    );

    // update 應回 409 unrelated 與明確切換指引，不回 diverged。
    let (st_unrel, err_unrel) = c
        .lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await;
    assert_eq!(st_unrel, 409, "{err_unrel}");
    assert_eq!(err_unrel["code"], "unrelated", "{err_unrel}");
    assert_eq!(
        err_unrel["error"], "来源已重新建立分支 main，请切换到来源的分支，本地原有的提交会改名保留",
        "{err_unrel}"
    );

    // 清單中的 local.unrelated 為 true。
    let row_unrel = row(&c).await;
    assert_eq!(row_unrel["local"]["unrelated"], true, "{row_unrel}");
    assert_eq!(row_unrel["local"]["canFastForward"], false, "{row_unrel}");

    // 切換到來源的分支後：local.unrelated 變回 false，且原有的未推送提交在改名後的分支找得到。
    let (st_sw, switched) = switch_call(&c, json!({"branch": "main"})).await;
    assert_eq!(st_sw, 200, "{switched}");
    assert_eq!(switched["result"], "switched", "{switched}");
    assert_eq!(
        switched["replica"]["local"]["unrelated"], false,
        "{switched}"
    );
    let archived = switched["archivedBranch"]
        .as_str()
        .expect("應回傳改名保留的舊分支名稱");
    assert!(archived.starts_with("main-old-"), "{archived}");
    assert_eq!(
        host_git(&c.path, &["rev-parse", &format!("refs/heads/{archived}")]),
        local_commit,
        "本地原有提交必須完整保留在改名後的分支"
    );
    assert_eq!(
        fs::read_to_string(c.path.join("fresh.txt")).unwrap(),
        "brand-new-history\n"
    );
    assert_eq!(row(&c).await["local"]["unrelated"], false);

    c.lab.clean_groups().await;
}

// =============================================================================
// 9. `/check` 不回應（逾時）時仍能照清單分支取得且不在完成後再掃描 `/check`；
//             授權等錯誤照舊直接回報；清單與已存分支不同時單次操作不多查一次 `/check`
// =============================================================================

#[derive(Clone)]
struct SlowCheckProxy {
    target_addr: String,
    hang_check: Arc<std::sync::atomic::AtomicBool>,
    unauthorized_check: Arc<std::sync::atomic::AtomicBool>,
    check_calls: Arc<std::sync::atomic::AtomicUsize>,
    http: reqwest::Client,
}

async fn slow_check_ws(
    State(proxy): State<SlowCheckProxy>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    let pq = uri
        .path_and_query()
        .map(|v| v.as_str().to_string())
        .unwrap_or_else(|| uri.path().to_string());
    let ws_url = format!("ws://{}{pq}", proxy.target_addr);
    let mut req = ws_url.into_client_request().unwrap();
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(
            key,
            "host"
                | "connection"
                | "upgrade"
                | "sec-websocket-key"
                | "sec-websocket-version"
                | "sec-websocket-extensions"
        ) {
            continue;
        }
        req.headers_mut().insert(name.clone(), val.clone());
    }
    let Ok((upstream, _)) = connect_async(req).await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    ws.on_upgrade(move |downstream| async move {
        let (mut down_tx, mut down_rx) = downstream.split();
        let (mut up_tx, mut up_rx) = upstream.split();
        let d2u = async move {
            while let Some(Ok(msg)) = down_rx.next().await {
                match msg {
                    AxumWsMessage::Binary(b) => {
                        if up_tx.send(TungMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Ping(p) => {
                        if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Pong(p) => {
                        if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = up_tx.close().await;
        };
        let u2d = async move {
            while let Some(Ok(msg)) = up_rx.next().await {
                match msg {
                    TungMessage::Binary(b) => {
                        if down_tx.send(AxumWsMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Ping(p) => {
                        if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Pong(p) => {
                        if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = down_tx.close().await;
        };
        let _ = tokio::join!(d2u, u2d);
    })
    .into_response()
}

async fn slow_check_http(
    State(proxy): State<SlowCheckProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    use std::sync::atomic::Ordering::SeqCst;
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    if is_check {
        proxy.check_calls.fetch_add(1, SeqCst);
        if proxy.unauthorized_check.load(SeqCst) {
            return (
                StatusCode::UNAUTHORIZED,
                [("content-type", "application/json")],
                json!({"code": "unauthorized", "error": "登录已失效"}).to_string(),
            )
                .into_response();
        }
        if proxy.hang_check.load(SeqCst) {
            tokio::time::sleep(Duration::from_secs(5)).await;
            return StatusCode::GATEWAY_TIMEOUT.into_response();
        }
    }
    let pq = if query.is_empty() {
        path
    } else {
        format!("{path}?{query}")
    };
    let method = reqwest::Method::from_bytes(req.method().as_str().as_bytes()).unwrap();
    let body = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let mut builder = proxy
        .http
        .request(method, format!("http://{}{pq}", proxy.target_addr));
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body.is_empty() {
        builder = builder.body(body.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let ct = resp.headers().get("content-type").cloned();
    let bytes = resp.bytes().await.unwrap_or_default().to_vec();
    let mut out = Response::builder()
        .status(status)
        .body(Body::from(bytes))
        .unwrap();
    if let Some(ct) = ct {
        out.headers_mut().insert("content-type", ct);
    }
    out
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn obtain_succeeds_when_check_times_out_and_skips_redundant_checks() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_PROBE_TIMEOUT_MS", "250")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let hang_check = Arc::new(AtomicBool::new(false));
    let unauthorized_check = Arc::new(AtomicBool::new(false));
    let check_calls = Arc::new(AtomicUsize::new(0));
    let proxy_state = SlowCheckProxy {
        target_addr: a.address.clone(),
        hang_check: Arc::clone(&hang_check),
        unauthorized_check: Arc::clone(&unauthorized_check),
        check_calls: Arc::clone(&check_calls),
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .timeout(WAIT)
            .build()
            .unwrap(),
    };
    let app = Router::new()
        .route("/api/v1/pool/git", get(slow_check_ws))
        .fallback(slow_check_http)
        .with_state(proxy_state);
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let addr = std_listener.local_addr().unwrap();
    let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
    let proxy_task = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    let a_proxy_url = format!("http://{addr}/");

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_server_id, _, _) = pair_at(&client, &b, &a, &a_proxy_url).await;
    let paired = settled(&client, &b, &a_server_id).await;
    assert_eq!(paired["state"], "online", "{paired}");
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    // 觸發一次 available 讓 B 在 A 完成 peer 登記。
    let (st_av0, _) = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_server_id}/available"),
        None,
    )
    .await;
    assert_eq!(st_av0, 200);

    let slow_src = root.path().join("slow-src");
    fs::create_dir_all(&slow_src).unwrap();
    fs::write(slow_src.join("large.txt"), "on-feature-slow\n").unwrap();
    init_source_git(&slow_src, "feature-slow");
    host_git(&slow_src, &["checkout", "-q", "-b", "feature-next"]);
    fs::write(slow_src.join("next.txt"), "on-feature-next\n").unwrap();
    host_git(&slow_src, &["add", "-A"]);
    host_git(&slow_src, &["commit", "-q", "-m", "next"]);
    host_git(&slow_src, &["checkout", "-q", "feature-slow"]);

    let (st_sh, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({
            "name": "slow-share",
            "path": slow_src.to_str().unwrap(),
            "peers": [b_backend_id],
        })),
    )
    .await;
    assert!(matches!(st_sh, 200 | 201), "{share}");
    let share_id = share["id"].as_str().unwrap().to_string();

    let (st_add, rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_server_id, "folderId": share_id})),
    )
    .await;
    assert_eq!(st_add, 201, "{rep}");
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());

    // (1) `/check` 回授權錯誤（401）時：不得吞掉錯誤，應直接回報且不建立目錄。
    unauthorized_check.store(true, SeqCst);
    let (st_unauth, err_unauth) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    unauthorized_check.store(false, SeqCst);
    assert_eq!(st_unauth, 502, "{err_unauth}");
    assert_eq!(err_unauth["code"], "server_unauthorized", "{err_unauth}");
    assert!(!rep_path.exists());

    // (2) `/check` 不回應（逾時）時，仍能改用清單的分支（feature-slow）取得副本，
    //     且完成後改以 `proxy::available` 核對，不再呼叫第二次 `/check`！
    hang_check.store(true, SeqCst);
    check_calls.store(0, SeqCst);
    let (st_cl, cloned) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    hang_check.store(false, SeqCst);
    assert_eq!(st_cl, 200, "{cloned}");
    assert_eq!(cloned["branch"], "feature-slow", "{cloned}");
    assert_eq!(cloned["sourceBranch"], "feature-slow", "{cloned}");
    assert_eq!(
        fs::read_to_string(rep_path.join("large.txt")).unwrap(),
        "on-feature-slow\n"
    );
    assert_eq!(
        check_calls.load(SeqCst),
        1,
        "取得過程只應在開始前嘗試一次 /check，完成後不得再掃描一次 /check"
    );

    // (3) A 切換到 feature-next 後先經 presync 讓 B 記下 sourceBranch=feature-next（A 未快照，清單仍為 feature-slow）；
    //     之後呼叫 fetch / push 時，refresh 不應在後面本來就會查 /check 的情況下重複查兩次 /check。
    host_git(&slow_src, &["checkout", "-q", "feature-next"]);
    let (st_sess, sess) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep_id, "agent": "shell", "args": ["-c", "exit 0"]})),
    )
    .await;
    assert_eq!(st_sess, 201, "{sess}");
    assert_eq!(sess["poolPresync"]["state"], "source_switched", "{sess}");

    check_calls.store(0, SeqCst);
    let (st_pu, err_pu) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/push"),
        Some(json!({})),
    )
    .await;
    assert_eq!(st_pu, 409, "{err_pu}");
    assert_eq!(err_pu["code"], "branch_mismatch", "{err_pu}");
    assert_eq!(
        check_calls.load(SeqCst),
        1,
        "O1：清單與已存分支不同時，push 只應掃描一次 /check 而非兩次"
    );

    check_calls.store(0, SeqCst);
    let (st_fe, fetched) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/fetch"),
        None,
    )
    .await;
    assert_eq!(st_fe, 200, "{fetched}");
    assert_eq!(
        check_calls.load(SeqCst),
        1,
        "O1：fetch 只應掃描一次 /check 而非兩次"
    );

    proxy_task.abort();
}

// =============================================================================
// 10. `/pool/execute` 分支選擇（409 branch_choice 不啟動、不寫入 pool_executions、
//     同冪等鍵重送成功、keep/follow、follow 各拒絕原因原樣傳回、選好後再切換、ensure 與 /sessions 間確定性切換、
//     來源暫停有/無副本、自建分支不詢問、/sessions 回應遺失後換分支重送回同一會話）
// =============================================================================

#[derive(Clone)]
struct ExecutorInterceptProxy {
    target_addr: String,
    /// 在 `POST /api/v1/pool/replicas/ensure` 成功返回後、回傳給 A 之前，確定性把指定副本目錄切到目標分支。
    switch_after_ensure: Arc<Mutex<Option<(PathBuf, String)>>>,
    /// 為 true 時：在 B 執行完 `POST /api/v1/sessions`（會話已建立並寫入冪等表）後，丟棄回給呼叫端的 HTTP 回應（回 502）。
    drop_next_session_response: Arc<std::sync::atomic::AtomicBool>,
    /// 為 true 時模擬舊版 B：`ensure` 回應移除 `branches` 與 `switch`，`/pool/replicas/{id}/switch` 回空 404。
    legacy_b_mode: Arc<std::sync::atomic::AtomicBool>,
    /// 為 true 時攔截反向通道上的 `probe` RPC 請求不轉交給 A，讓 B 的 `/check` 觸發 `TAP_CODE_POOL_PROBE_TIMEOUT_MS` 逾時。
    hang_probe: Arc<std::sync::atomic::AtomicBool>,
    /// 記錄 B 收到 `POST /api/v1/pool/replicas/ensure` 的次數。
    ensure_calls: Arc<std::sync::atomic::AtomicUsize>,
    http: reqwest::Client,
}

async fn executor_intercept_ws(
    State(proxy): State<ExecutorInterceptProxy>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    let pq = uri
        .path_and_query()
        .map(|v| v.as_str().to_string())
        .unwrap_or_else(|| uri.path().to_string());
    let ws_url = format!("ws://{}{pq}", proxy.target_addr);
    let mut req = ws_url.into_client_request().unwrap();
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(
            key,
            "host"
                | "connection"
                | "upgrade"
                | "sec-websocket-key"
                | "sec-websocket-version"
                | "sec-websocket-extensions"
        ) {
            continue;
        }
        req.headers_mut().insert(name.clone(), val.clone());
    }
    let Ok((upstream, _)) = connect_async(req).await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    ws.on_upgrade(move |downstream| async move {
        let (mut down_tx, mut down_rx) = downstream.split();
        let (mut up_tx, mut up_rx) = upstream.split();
        let d2u = async move {
            while let Some(Ok(msg)) = down_rx.next().await {
                match msg {
                    AxumWsMessage::Binary(b) => {
                        if up_tx.send(TungMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Ping(p) => {
                        if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Pong(p) => {
                        if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = up_tx.close().await;
        };
        let hang_probe = Arc::clone(&proxy.hang_probe);
        let u2d = async move {
            use std::sync::atomic::Ordering::SeqCst;
            while let Some(Ok(msg)) = up_rx.next().await {
                match msg {
                    TungMessage::Binary(b) => {
                        if hang_probe.load(SeqCst) && b.len() > 4 && &b[..4] == &[0, 0, 0, 0] {
                            if let Ok(v) = serde_json::from_slice::<Value>(&b[4..]) {
                                if v["type"] == "rpc_request" && v["call"]["method"] == "probe" {
                                    continue;
                                }
                            }
                        }
                        if down_tx.send(AxumWsMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Ping(p) => {
                        if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Pong(p) => {
                        if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = down_tx.close().await;
        };
        let _ = tokio::join!(d2u, u2d);
    })
    .into_response()
}

async fn executor_intercept_http(
    State(proxy): State<ExecutorInterceptProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    use std::sync::atomic::Ordering::SeqCst;
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let method_str = req.method().as_str().to_string();
    if method_str == "POST" && path == "/api/v1/pool/replicas/ensure" {
        proxy.ensure_calls.fetch_add(1, SeqCst);
    }

    if proxy.legacy_b_mode.load(SeqCst)
        && method_str == "POST"
        && path.starts_with("/api/v1/pool/replicas/")
        && path.ends_with("/switch")
    {
        return StatusCode::NOT_FOUND.into_response();
    }

    let pq = if query.is_empty() {
        path.clone()
    } else {
        format!("{path}?{query}")
    };
    let method = reqwest::Method::from_bytes(method_str.as_bytes()).unwrap();
    let body = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let mut builder = proxy
        .http
        .request(method, format!("http://{}{pq}", proxy.target_addr));
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body.is_empty() {
        builder = builder.body(body.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let ct = resp.headers().get("content-type").cloned();
    let mut bytes = resp.bytes().await.unwrap_or_default().to_vec();

    if method_str == "POST" && path == "/api/v1/pool/replicas/ensure" && status.is_success() {
        if let Some((rep_dir, new_branch)) = proxy.switch_after_ensure.lock().unwrap().take() {
            host_git(&rep_dir, &["checkout", "-q", &new_branch]);
        }
        if proxy.legacy_b_mode.load(SeqCst) {
            if let Ok(mut val) = serde_json::from_slice::<Value>(&bytes) {
                if let Some(obj) = val.as_object_mut() {
                    obj.remove("branches");
                    obj.remove("switch");
                }
                bytes = serde_json::to_vec(&val).unwrap();
            }
        }
    }

    if method_str == "POST"
        && path == "/api/v1/sessions"
        && status.is_success()
        && proxy.drop_next_session_response.swap(false, SeqCst)
    {
        return StatusCode::BAD_GATEWAY.into_response();
    }

    let mut out = Response::builder()
        .status(status)
        .body(Body::from(bytes))
        .unwrap();
    if let Some(ct) = ct {
        out.headers_mut().insert("content-type", ct);
    }
    out
}

fn spawn_executor_intercept_proxy(
    target_addr: String,
    switch_after_ensure: Arc<Mutex<Option<(PathBuf, String)>>>,
    drop_next_session_response: Arc<std::sync::atomic::AtomicBool>,
    legacy_b_mode: Arc<std::sync::atomic::AtomicBool>,
) -> (String, tokio::task::JoinHandle<()>) {
    spawn_executor_intercept_proxy_ext(
        target_addr,
        switch_after_ensure,
        drop_next_session_response,
        legacy_b_mode,
        Arc::new(std::sync::atomic::AtomicBool::new(false)),
        Arc::new(std::sync::atomic::AtomicUsize::new(0)),
    )
}

fn spawn_executor_intercept_proxy_ext(
    target_addr: String,
    switch_after_ensure: Arc<Mutex<Option<(PathBuf, String)>>>,
    drop_next_session_response: Arc<std::sync::atomic::AtomicBool>,
    legacy_b_mode: Arc<std::sync::atomic::AtomicBool>,
    hang_probe: Arc<std::sync::atomic::AtomicBool>,
    ensure_calls: Arc<std::sync::atomic::AtomicUsize>,
) -> (String, tokio::task::JoinHandle<()>) {
    let proxy = ExecutorInterceptProxy {
        target_addr,
        switch_after_ensure,
        drop_next_session_response,
        legacy_b_mode,
        hang_probe,
        ensure_calls,
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .timeout(WAIT)
            .build()
            .unwrap(),
    };
    let app = Router::new()
        .route("/api/v1/pool/reverse-channel", get(executor_intercept_ws))
        .route("/api/v1/pool/git", get(executor_intercept_ws))
        .fallback(executor_intercept_http)
        .with_state(proxy);
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let addr = std_listener.local_addr().unwrap();
    let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
    let task = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (format!("http://{addr}/"), task)
}

async fn count_sessions(client: &reqwest::Client, backend: &TestBackend) -> usize {
    let (st, list) = backend_call(client, backend, Method::GET, "/sessions", None).await;
    assert_eq!(st, 200, "{list}");
    list.as_array().map_or(0, Vec::len)
}

async fn wait_session_exited(client: &reqwest::Client, backend: &TestBackend, id: &str) {
    let route = format!("/sessions/{id}");
    let limit = Instant::now() + WAIT;
    loop {
        let (status, body) = backend_call(client, backend, Method::GET, &route, None).await;
        if status == 404 || (status == 200 && body["status"] != "running") {
            return;
        }
        assert!(Instant::now() < limit, "會話未自行結束：{body}");
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
}

async fn stop_backend_session(client: &reqwest::Client, backend: &TestBackend, id: &str) {
    let route = format!("/sessions/{id}");
    let _ = backend_call(
        client,
        backend,
        Method::POST,
        &format!("{route}/terminate"),
        Some(json!({})),
    )
    .await;
    let limit = Instant::now() + WAIT;
    loop {
        let (status, body) = backend_call(client, backend, Method::GET, &route, None).await;
        if status == 404 || (status == 200 && body["status"] != "running") {
            return;
        }
        assert!(Instant::now() < limit, "會話未結束：{body}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn execution_row_count(a_data_dir: &Path, key: &str) -> i64 {
    let conn = rusqlite::Connection::open(a_data_dir.join("tap-code.sqlite3")).unwrap();
    conn.query_row(
        "SELECT COUNT(*) FROM pool_executions WHERE idempotency_key = ?1",
        [key],
        |r| r.get(0),
    )
    .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn execute_branch_choice_keep_follow_failures_race_paused_self_branch_and_retry() {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let switch_after_ensure = Arc::new(Mutex::new(None::<(PathBuf, String)>));
    let drop_next_session = Arc::new(AtomicBool::new(false));
    let legacy_b = Arc::new(AtomicBool::new(false));
    let (b_proxy_url, proxy_task) = spawn_executor_intercept_proxy(
        b.address.clone(),
        Arc::clone(&switch_after_ensure),
        Arc::clone(&drop_next_session),
        Arc::clone(&legacy_b),
    );

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    assert_eq!(paired["state"], "online", "{paired}");
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();
    let b_display_name = paired["name"].as_str().unwrap().to_string();

    let src = root.path().join("exec-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("which.txt"), "on-feature-a\n").unwrap();
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("which.txt"), "on-feature-b\n").unwrap();
    fs::write(src.join("secret.log"), "tracked-secret-b\n").unwrap();
    host_git(&src, &["add", "-f", "which.txt", "secret.log"]);
    host_git(&src, &["commit", "-q", "-m", "feature-b"]);
    host_git(&src, &["checkout", "-q", "-b", "feature-c"]);
    fs::write(src.join("which.txt"), "on-feature-c\n").unwrap();
    host_git(&src, &["add", "which.txt"]);
    host_git(&src, &["commit", "-q", "-m", "feature-c"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let (st_pr, proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "exec-proj", "path": src.to_str().unwrap()})),
    )
    .await;
    assert_eq!(st_pr, 201, "{proj}");
    let proj_id = proj["id"].as_str().unwrap().to_string();

    let (st_sh, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "exec-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    assert!(matches!(st_sh, 200 | 201), "{share}");

    // 先在 feature-a 首次執行建立副本與第一個會話。
    let (st_init, init_exec) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "exec-step2-init",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_init, 201, "{init_exec}");
    assert_eq!(
        init_exec["branches"],
        json!({
            "replica": "feature-a",
            "source": "feature-a",
            "switched": false,
            "paused": false,
            "fromSource": true,
        }),
        "{init_exec}"
    );
    let rep_id = init_exec["replicaId"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(init_exec["replica"]["path"].as_str().unwrap());
    let remote_proj_id = init_exec["remoteProjectId"].as_str().unwrap().to_string();
    stop_backend_session(&client, &b, init_exec["session"]["id"].as_str().unwrap()).await;

    // 在 B 的 feature-a 留一筆尚未推送的本地提交，並設定 *.log 為本地忽略。
    fs::create_dir_all(rep_path.join(".git/info")).unwrap();
    fs::write(rep_path.join(".git/info/exclude"), "*.log\nmarker-*.txt\n").unwrap();
    fs::write(rep_path.join("local-a.txt"), "keep-commit-on-a\n").unwrap();
    host_git(&rep_path, &["add", "local-a.txt"]);
    host_git(&rep_path, &["commit", "-q", "-m", "unpushed on feature-a"]);
    let commit_on_a = host_git(&rep_path, &["rev-parse", "HEAD"]);

    // A 切換到 feature-b。
    host_git(&src, &["checkout", "-q", "feature-b"]);

    // (1) 沒帶 branchChoice：必須回 409 branch_choice、不啟動會話、不寫入 pool_executions。
    let sessions_before = count_sessions(&client, &b).await;
    let (st_ch, err_ch) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "same-key-after-choice",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "git symbolic-ref HEAD > marker-keep.txt"],
        })),
    )
    .await;
    assert_eq!(st_ch, 409, "{err_ch}");
    assert_eq!(err_ch["code"], "branch_choice", "{err_ch}");
    assert_eq!(
        err_ch["branches"],
        json!({"replica": "feature-a", "source": "feature-b"}),
        "{err_ch}"
    );
    assert_eq!(
        err_ch["error"],
        format!(
            "「{b_display_name}」上的副本在 feature-a，本机当前在 feature-b。请更新客户端后选择要使用的分支，或在本机切换回 feature-a 后重试"
        ),
        "{err_ch}"
    );
    assert_eq!(
        count_sessions(&client, &b).await,
        sessions_before,
        "409 branch_choice 時 B 不得啟動任何新會話"
    );
    assert_eq!(
        execution_row_count(a.data_dir(), "same-key-after-choice"),
        0,
        "409 branch_choice 時不得寫入 pool_executions"
    );

    // (2) 用同一個冪等鍵帶 keep 重送：成功在 feature-a 啟動，副本檔案與分支不變，presync 不再回 source_switched。
    let (st_keep, res_keep) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "same-key-after-choice",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "git symbolic-ref HEAD > marker-keep.txt"],
            "branchChoice": {"mode": "keep", "branch": "feature-a"},
        })),
    )
    .await;
    assert_eq!(st_keep, 201, "{res_keep}");
    assert_eq!(res_keep["branches"]["replica"], "feature-a", "{res_keep}");
    assert_eq!(res_keep["branches"]["source"], "feature-b", "{res_keep}");
    assert!(
        res_keep.get("presync").is_none() || res_keep["presync"]["state"] != "source_switched",
        "keep 已選過分支時不應再回傳 source_switched：{res_keep}"
    );
    wait_session_exited(&client, &b, res_keep["session"]["id"].as_str().unwrap()).await;
    assert_eq!(
        fs::read_to_string(rep_path.join("marker-keep.txt"))
            .unwrap()
            .trim(),
        "refs/heads/feature-a"
    );
    assert_eq!(
        fs::read_to_string(rep_path.join("which.txt")).unwrap(),
        "on-feature-a\n"
    );
    fs::remove_file(rep_path.join("marker-keep.txt")).unwrap();

    // (3) follow 遇到未提交改動、執行中會話、被忽略同名檔：各回原本的錯誤碼與說明，副本不變，沒有新會話。
    let sessions_before_err = count_sessions(&client, &b).await;

    // 3a. 未提交改動 -> 409 dirty
    fs::write(rep_path.join("untracked.txt"), "dirty\n").unwrap();
    let snap_dirty = snapshot_repo(&rep_path);
    let (st_d, err_d) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-dirty",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_d, 409, "{err_d}");
    assert_eq!(err_d["code"], "dirty", "{err_d}");
    assert_eq!(snapshot_repo(&rep_path), snap_dirty);
    assert_eq!(count_sessions(&client, &b).await, sessions_before_err);
    fs::remove_file(rep_path.join("untracked.txt")).unwrap();

    // 3b. 執行中的會話 -> 409 busy_session
    let (st_run, run_sess) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"projectId": remote_proj_id, "agent": "shell", "args": ["-c", "sleep 30"]})),
    )
    .await;
    assert_eq!(st_run, 201, "{run_sess}");
    let run_id = run_sess["id"].as_str().unwrap().to_string();
    let count_with_run = count_sessions(&client, &b).await;
    let snap_busy = snapshot_repo(&rep_path);
    let (st_bs, err_bs) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-busy-sess",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_bs, 409, "{err_bs}");
    assert_eq!(err_bs["code"], "busy_session", "{err_bs}");
    assert_eq!(snapshot_repo(&rep_path), snap_busy);
    assert_eq!(count_sessions(&client, &b).await, count_with_run);
    stop_backend_session(&client, &b, &run_id).await;

    // 3c. 被忽略的同名檔 -> 409 ignored_conflict
    fs::write(rep_path.join("secret.log"), "local-ignored-secret\n").unwrap();
    let snap_ign = snapshot_repo(&rep_path);
    let count_before_ign = count_sessions(&client, &b).await;
    let (st_ig, err_ig) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-ignored",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_ig, 409, "{err_ig}");
    assert_eq!(err_ig["code"], "ignored_conflict", "{err_ig}");
    assert_eq!(snapshot_repo(&rep_path), snap_ign);
    assert_eq!(count_sessions(&client, &b).await, count_before_ign);
    fs::remove_file(rep_path.join("secret.log")).unwrap();

    // (4) 選好之後 A 又切換、B 又換分支：各回 409 changed，沒有新會話。
    let count_before_chg = count_sessions(&client, &b).await;
    host_git(&src, &["checkout", "-q", "feature-c"]);
    let (st_ac, err_ac) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-a-changed",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_ac, 409, "{err_ac}");
    assert_eq!(err_ac["code"], "changed", "{err_ac}");
    assert_eq!(count_sessions(&client, &b).await, count_before_chg);

    host_git(&src, &["checkout", "-q", "feature-b"]);
    let (st_bc, err_bc) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "keep-b-changed",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "keep", "branch": "feature-c"},
        })),
    )
    .await;
    assert_eq!(st_bc, 409, "{err_bc}");
    assert_eq!(err_bc["code"], "changed", "{err_bc}");
    assert_eq!(count_sessions(&client, &b).await, count_before_chg);

    // (5) follow 成功：會話在 feature-b 開始，檔案是 feature-b 內容，feature-a 未推送的提交還在，回應與快取皆帶 branches 與 switch。
    let (st_fol, res_fol) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-ok-1",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "cat which.txt > marker-follow.txt"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_fol, 201, "{res_fol}");
    assert_eq!(
        res_fol["branches"],
        json!({
            "replica": "feature-b",
            "source": "feature-b",
            "switched": false,
            "paused": false,
            "fromSource": true,
        }),
        "{res_fol}"
    );
    assert_eq!(res_fol["switch"]["result"], "switched", "{res_fol}");
    wait_session_exited(&client, &b, res_fol["session"]["id"].as_str().unwrap()).await;
    assert_eq!(
        fs::read_to_string(rep_path.join("marker-follow.txt")).unwrap(),
        "on-feature-b\n"
    );
    fs::remove_file(rep_path.join("marker-follow.txt")).unwrap();
    assert_eq!(
        host_git(&rep_path, &["rev-parse", "refs/heads/feature-a"]),
        commit_on_a,
        "feature-a 未推送的提交必須完整保留"
    );
    // 重送同一冪等鍵與相同 branchChoice：回 200 且保留 branches 與 switch。
    let (st_fol_cached, cached_fol) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "follow-ok-1",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "cat which.txt > marker-follow.txt"],
            "branchChoice": {"mode": "follow", "branch": "feature-b"},
        })),
    )
    .await;
    assert_eq!(st_fol_cached, 200, "{cached_fol}");
    assert_eq!(cached_fol["switch"]["result"], "switched", "{cached_fol}");
    assert_eq!(
        cached_fol["branches"]["replica"], "feature-b",
        "{cached_fol}"
    );

    // (6) ensure 成功之後、/sessions 之前確定性插入切換：B 核對 poolBranch 不符回 409 changed，不在錯的分支啟動。
    let count_before_race = count_sessions(&client, &b).await;
    *switch_after_ensure.lock().unwrap() = Some((rep_path.clone(), "feature-a".into()));
    let (st_race, err_race) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "race-between-ensure-and-launch",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_race, 409, "{err_race}");
    assert_eq!(err_race["code"], "changed", "{err_race}");
    assert_eq!(
        count_sessions(&client, &b).await,
        count_before_race,
        "ensure 與 /sessions 之間換分支時不得啟動會話"
    );
    assert_eq!(
        execution_row_count(a.data_dir(), "race-between-ensure-and-launch"),
        0
    );
    // 把 B 切回 feature-b 與 A 一致。
    host_git(&rep_path, &["checkout", "-q", "feature-b"]);

    // (7) 副本在使用者自己建立的分支上：不詢問，照常開始。
    host_git(&rep_path, &["checkout", "-q", "-b", "my-self-branch"]);
    let (st_self, res_self) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "self-branch-no-prompt",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "git symbolic-ref HEAD > marker-self.txt"],
        })),
    )
    .await;
    assert_eq!(st_self, 201, "{res_self}");
    assert_eq!(
        res_self["branches"]["replica"], "my-self-branch",
        "{res_self}"
    );
    assert_eq!(res_self["branches"]["switched"], false, "{res_self}");
    wait_session_exited(&client, &b, res_self["session"]["id"].as_str().unwrap()).await;
    assert_eq!(
        fs::read_to_string(rep_path.join("marker-self.txt"))
            .unwrap()
            .trim(),
        "refs/heads/my-self-branch"
    );
    fs::remove_file(rep_path.join("marker-self.txt")).unwrap();
    host_git(&rep_path, &["checkout", "-q", "feature-b"]);

    // (8) A 暫停：有副本時照常開始並回 source_paused；沒有副本時回 paused，沒有新會話。
    host_git(&src, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_p_has, res_p_has) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "paused-with-replica",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_p_has, 201, "{res_p_has}");
    assert_eq!(
        res_p_has["presync"],
        json!({"state": "source_paused"}),
        "{res_p_has}"
    );
    assert_eq!(res_p_has["branches"]["paused"], true, "{res_p_has}");
    assert_eq!(res_p_has["branches"]["switched"], false, "{res_p_has}");
    stop_backend_session(&client, &b, res_p_has["session"]["id"].as_str().unwrap()).await;

    // 另一個尚未在 B 取得副本的共享且 A 處於暫停：回 409 paused，沒有新會話。
    let src2 = root.path().join("exec-paused-uncloned");
    fs::create_dir_all(&src2).unwrap();
    fs::write(src2.join("p.txt"), "p\n").unwrap();
    init_source_git(&src2, "main");
    let (_, proj2) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "paused-proj2", "path": src2.to_str().unwrap()})),
    )
    .await;
    let (_, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "paused-share2", "path": src2.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    host_git(&src2, &["checkout", "-q", "--detach", "HEAD"]);
    let count_before_p2 = count_sessions(&client, &b).await;
    let (st_p_no, err_p_no) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "paused-without-replica",
            "projectId": proj2["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_p_no, 409, "{err_p_no}");
    assert_eq!(err_p_no["code"], "paused", "{err_p_no}");
    assert_eq!(count_sessions(&client, &b).await, count_before_p2);

    // 尚未取得副本而帶了與來源不同的 branchChoice：取得副本後回 409 changed，副本保留，沒有新會話。
    host_git(&src2, &["checkout", "-q", "main"]);
    let (st_uncl_chg, err_uncl_chg) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "uncloned-wrong-branch-choice",
            "projectId": proj2["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "keep", "branch": "nonexistent"},
        })),
    )
    .await;
    assert_eq!(st_uncl_chg, 409, "{err_uncl_chg}");
    assert_eq!(err_uncl_chg["code"], "changed", "{err_uncl_chg}");
    assert_eq!(count_sessions(&client, &b).await, count_before_p2);
    let (_, b_reps) = backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
    assert!(
        b_reps["replicas"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["name"] == "paused-share2" && r["state"] == "ready"),
        "尚未取得的副本在完成取得後即使 branchChoice 不符仍應保留：{b_reps}"
    );

    // (9) 會話已在 B 建立但 A 沒收到回應，之後副本換了分支再以相同內容重送：傳回同一個會話，不建立第二個。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    let count_before_drop = count_sessions(&client, &b).await;
    drop_next_session.store(true, SeqCst);
    let (st_dropped, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "lost-session-reply-1",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_dropped, 502);
    let count_after_drop = count_sessions(&client, &b).await;
    assert_eq!(
        count_after_drop,
        count_before_drop + 1,
        "B 應已建立第一筆會話"
    );
    // 重送完全相同的 /pool/execute，並在 ensure 與 /sessions 之間將 B 副本切到 feature-a：
    // B 的 /sessions 因冪等查詢在取鎖與核對 poolBranch 之前，仍直接傳回剛建立的同一個會話，不報 409 changed 也不建第二個會話。
    *switch_after_ensure.lock().unwrap() = Some((rep_path.clone(), "feature-a".into()));
    let (st_retry_exec, retry_exec) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "lost-session-reply-1",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_retry_exec, 200, "{retry_exec}");
    let recovered_sid = retry_exec["session"]["id"].as_str().unwrap().to_string();
    assert!(!recovered_sid.is_empty(), "{retry_exec}");
    assert_eq!(
        count_sessions(&client, &b).await,
        count_after_drop,
        "重送不得建立第二個會話"
    );
    stop_backend_session(&client, &b, &recovered_sid).await;

    // 直接對 B 的 POST /sessions 建立會話後副本換回 feature-b，再以相同冪等鍵與原 poolBranch="feature-a" 重送：同樣回 200 與同一會話。
    let direct_req = json!({
        "idempotencyKey": "direct-b-idem-after-switch",
        "projectId": remote_proj_id,
        "poolReplicaId": rep_id,
        "poolBranch": "feature-a",
        "agent": "shell",
        "args": ["-c", "exit 0"],
    });
    let (st_d1, d1_sess) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(direct_req.clone()),
    )
    .await;
    assert_eq!(st_d1, 201, "{d1_sess}");
    let d1_id = d1_sess["id"].as_str().unwrap().to_string();
    let count_after_d1 = count_sessions(&client, &b).await;
    host_git(&rep_path, &["checkout", "-q", "feature-b"]);
    let (st_d2, d2_sess) =
        backend_call(&client, &b, Method::POST, "/sessions", Some(direct_req)).await;
    assert_eq!(st_d2, 200, "{d2_sess}");
    assert_eq!(d2_sess["id"], d1_id, "{d2_sess}");
    assert_eq!(count_sessions(&client, &b).await, count_after_d1);
    stop_backend_session(&client, &b, &d1_id).await;

    proxy_task.abort();
}

// =============================================================================
// 11. 路徑 3（只帶副本 projectId 開會話）持鎖等待切換完成、逾時回 503 busy、
//     poolBranch 核對與非副本 400、沒帶 poolBranch 時維持原行為
// =============================================================================

#[derive(Clone)]
struct BarrierSourceProxy {
    target_addr: String,
    pause_check: Arc<std::sync::atomic::AtomicBool>,
    entered_check: Arc<tokio::sync::Notify>,
    release_check: Arc<tokio::sync::Notify>,
    http: reqwest::Client,
}

async fn barrier_source_http(
    State(proxy): State<BarrierSourceProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    use std::sync::atomic::Ordering::SeqCst;
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    if is_check && proxy.pause_check.load(SeqCst) {
        let waiter = proxy.release_check.notified();
        proxy.entered_check.notify_waiters();
        waiter.await;
    }
    let pq = if query.is_empty() {
        path
    } else {
        format!("{path}?{query}")
    };
    let method = reqwest::Method::from_bytes(req.method().as_str().as_bytes()).unwrap();
    let body = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let mut builder = proxy
        .http
        .request(method, format!("http://{}{pq}", proxy.target_addr));
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body.is_empty() {
        builder = builder.body(body.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let ct = resp.headers().get("content-type").cloned();
    let bytes = resp.bytes().await.unwrap_or_default().to_vec();
    let mut out = Response::builder()
        .status(status)
        .body(Body::from(bytes))
        .unwrap();
    if let Some(ct) = ct {
        out.headers_mut().insert("content-type", ct);
    }
    out
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn path3_session_launch_waits_for_switch_times_out_when_busy_and_validates_pool_branch() {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_PROJECT_LOCK_TIMEOUT_MS", "6000")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let pause_check = Arc::new(AtomicBool::new(false));
    let entered_check = Arc::new(tokio::sync::Notify::new());
    let release_check = Arc::new(tokio::sync::Notify::new());
    let slow_ws_proxy = SlowCheckProxy {
        target_addr: a.address.clone(),
        hang_check: Arc::new(AtomicBool::new(false)),
        unauthorized_check: Arc::new(AtomicBool::new(false)),
        check_calls: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
        http: reqwest::Client::builder().no_proxy().build().unwrap(),
    };
    let barrier_proxy = BarrierSourceProxy {
        target_addr: a.address.clone(),
        pause_check: Arc::clone(&pause_check),
        entered_check: Arc::clone(&entered_check),
        release_check: Arc::clone(&release_check),
        http: reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .no_proxy()
            .timeout(WAIT)
            .build()
            .unwrap(),
    };
    let app = Router::new()
        .route(
            "/api/v1/pool/git",
            get(slow_check_ws).with_state(slow_ws_proxy),
        )
        .fallback(barrier_source_http)
        .with_state(barrier_proxy);
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let addr = std_listener.local_addr().unwrap();
    let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
    let proxy_task = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    let a_proxy_url = format!("http://{addr}/");

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_server_id, _, _) = pair_at(&client, &b, &a, &a_proxy_url).await;
    let _ = settled(&client, &b, &a_server_id).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_server_id}/available"),
        None,
    )
    .await;

    let src = root.path().join("p3-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("ver.txt"), "v-a\n").unwrap();
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("ver.txt"), "v-b\n").unwrap();
    host_git(&src, &["add", "ver.txt"]);
    host_git(&src, &["commit", "-q", "-m", "v-b"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let (_, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "p3-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    let (_, rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_server_id, "folderId": share["id"]})),
    )
    .await;
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());

    // 先透過 replicaId 取得副本並建立對應本地專案。
    let (st_s0, s0) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep_id, "agent": "shell", "args": ["-c", "exit 0"]})),
    )
    .await;
    assert_eq!(st_s0, 201, "{s0}");
    let rep_proj_id = s0["projectId"].as_str().unwrap().to_string();
    stop_backend_session(&client, &b, s0["id"].as_str().unwrap()).await;
    fs::create_dir_all(rep_path.join(".git/info")).unwrap();
    fs::write(rep_path.join(".git/info/exclude"), "seen-*.txt\n").unwrap();

    // (1) 非副本專案帶了 poolBranch -> 400。
    let plain_dir = root.path().join("plain-non-replica");
    fs::create_dir_all(&plain_dir).unwrap();
    let (_, plain_proj) = backend_call(
        &client,
        &b,
        Method::POST,
        "/projects",
        Some(json!({"name": "plain", "path": plain_dir.to_str().unwrap()})),
    )
    .await;
    let (st_non_rep, err_non_rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "projectId": plain_proj["id"],
            "poolBranch": "main",
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_non_rep, 400, "{err_non_rep}");

    // (2) 副本專案帶了不符的 poolBranch 或處於 detached HEAD -> 409 changed，不啟動會話；沒帶 poolBranch 時照常啟動。
    let count_before = count_sessions(&client, &b).await;
    let (st_wrong, err_wrong) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "projectId": rep_proj_id,
            "poolBranch": "feature-b",
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_wrong, 409, "{err_wrong}");
    assert_eq!(err_wrong["code"], "changed", "{err_wrong}");
    assert_eq!(count_sessions(&client, &b).await, count_before);

    host_git(&rep_path, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_det_pb, err_det_pb) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "projectId": rep_proj_id,
            "poolBranch": "feature-a",
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_det_pb, 409, "{err_det_pb}");
    assert_eq!(err_det_pb["code"], "changed", "{err_det_pb}");
    assert_eq!(count_sessions(&client, &b).await, count_before);

    // 沒帶 poolBranch 時（即使游離態）照舊不阻擋。
    let (st_no_pb, sess_no_pb) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "projectId": rep_proj_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_no_pb, 201, "{sess_no_pb}");
    stop_backend_session(&client, &b, sess_no_pb["id"].as_str().unwrap()).await;
    host_git(&rep_path, &["checkout", "-q", "feature-a"]);

    // (3) 切換進行中送出路徑 3 開會話：必須等切換完成後才啟動，啟動時看到新分支內容。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    pause_check.store(true, SeqCst);
    let entered_wait = entered_check.notified();
    let cl_sw = client.clone();
    let b_url_sw = b.api(&format!("/pool/replicas/{rep_id}/switch"));
    let b_tok_sw = b.token.clone();
    let sw_task = tokio::spawn(async move {
        cl_sw
            .post(b_url_sw)
            .bearer_auth(b_tok_sw)
            .header("content-type", "application/json")
            .body(json!({"branch": "feature-b"}).to_string())
            .send()
            .await
            .unwrap()
    });
    entered_wait.await;

    let cl_p3 = client.clone();
    let b_url_s = b.api("/sessions");
    let b_tok_s = b.token.clone();
    let proj_p3 = rep_proj_id.clone();
    let p3_task = tokio::spawn(async move {
        cl_p3
            .post(b_url_s)
            .bearer_auth(b_tok_s)
            .header("content-type", "application/json")
            .body(
                json!({
                    "projectId": proj_p3,
                    "agent": "shell",
                    "args": ["-c", "cat ver.txt > seen-after-switch.txt"],
                })
                .to_string(),
            )
            .send()
            .await
            .unwrap()
    });
    // 切換尚未放行前，路徑 3 仍在等待副本鎖。
    tokio::time::sleep(Duration::from_millis(80)).await;
    assert!(
        !p3_task.is_finished(),
        "切換進行中時路徑 3 不可提前啟動會話"
    );
    pause_check.store(false, SeqCst);
    release_check.notify_waiters();

    let sw_resp = sw_task.await.unwrap();
    assert_eq!(sw_resp.status().as_u16(), 200);
    let p3_resp = p3_task.await.unwrap();
    assert_eq!(p3_resp.status().as_u16(), 201);
    let p3_val: Value = serde_json::from_slice(&p3_resp.bytes().await.unwrap()).unwrap();
    wait_session_exited(&client, &b, p3_val["id"].as_str().unwrap()).await;
    assert_eq!(
        fs::read_to_string(rep_path.join("seen-after-switch.txt")).unwrap(),
        "v-b\n"
    );

    // (4) 切換持鎖超過路徑 3 等鎖上限（6 秒，機器忙碌時一般的切換仍要在上限內做完）時：路徑 3 回 503 busy「副本正在同步，请稍后重试」，不建立會話。
    host_git(&src, &["checkout", "-q", "feature-a"]);
    pause_check.store(true, SeqCst);
    let entered_wait2 = entered_check.notified();
    let cl_sw2 = client.clone();
    let b_url_sw2 = b.api(&format!("/pool/replicas/{rep_id}/switch"));
    let b_tok_sw2 = b.token.clone();
    let sw_task2 = tokio::spawn(async move {
        cl_sw2
            .post(b_url_sw2)
            .bearer_auth(b_tok_sw2)
            .header("content-type", "application/json")
            .body(json!({"branch": "feature-a"}).to_string())
            .send()
            .await
            .unwrap()
    });
    entered_wait2.await;

    let count_before_to = count_sessions(&client, &b).await;
    let (st_to, err_to) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "projectId": rep_proj_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_to, 503, "{err_to}");
    assert_eq!(err_to["code"], "busy", "{err_to}");
    assert_eq!(err_to["error"], "副本正在同步，请稍后重试", "{err_to}");
    assert_eq!(count_sessions(&client, &b).await, count_before_to);

    pause_check.store(false, SeqCst);
    release_check.notify_waiters();
    let sw_resp2 = sw_task2.await.unwrap();
    assert_eq!(sw_resp2.status().as_u16(), 200);

    proxy_task.abort();
}

// =============================================================================
// 12. 舊版 B（ensure 回應沒有 branches）擋下 Git 共享（含還沒升級的 format=0）、放行未使用 Git；
//     A 端代理切換（成功、B 拒絕、舊版 B 404 unsupported），並驗證雙向直連與反向通道行為一致
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn old_b_without_branches_and_remote_proxy_switch_over_direct_and_reverse() {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let switch_after_ensure = Arc::new(Mutex::new(None));
    let drop_next_session = Arc::new(AtomicBool::new(false));
    let legacy_b = Arc::new(AtomicBool::new(true));
    let (b_proxy_url, proxy_task) = spawn_executor_intercept_proxy(
        b.address.clone(),
        switch_after_ensure,
        drop_next_session,
        Arc::clone(&legacy_b),
    );

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    assert_eq!(paired["state"], "online", "{paired}");
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();

    // (1) 舊版 B（ensure 回應沒有 branches）：
    // 1a. format=1 Git 專案共享 -> 409 unsupported_version，不啟動會話。
    let git_dir = root.path().join("oldb-git");
    fs::create_dir_all(&git_dir).unwrap();
    fs::write(git_dir.join("g.txt"), "v1\n").unwrap();
    init_source_git(&git_dir, "feature-a");
    host_git(&git_dir, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(git_dir.join("g.txt"), "v2\n").unwrap();
    host_git(&git_dir, &["add", "g.txt"]);
    host_git(&git_dir, &["commit", "-q", "-m", "v2"]);
    host_git(&git_dir, &["checkout", "-q", "feature-a"]);

    let (_, git_proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "oldb-git", "path": git_dir.to_str().unwrap()})),
    )
    .await;
    let (_, git_share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "oldb-git-share", "path": git_dir.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;

    let count0 = count_sessions(&client, &b).await;
    let (st_old_git, err_old_git) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "old-b-git-blocked",
            "projectId": git_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_old_git, 409, "{err_old_git}");
    assert_eq!(err_old_git["code"], "unsupported_version", "{err_old_git}");
    assert_eq!(count_sessions(&client, &b).await, count0);

    // 1b. 未使用 Git 的共享 -> 照常開始。
    let local_dir = root.path().join("oldb-local");
    fs::create_dir_all(&local_dir).unwrap();
    fs::write(local_dir.join("l.txt"), "plain\n").unwrap();
    let (_, local_proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "oldb-local", "path": local_dir.to_str().unwrap()})),
    )
    .await;
    let (_, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "oldb-local-share", "path": local_dir.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    let (st_old_loc, res_old_loc) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "old-b-local-ok",
            "projectId": local_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_old_loc, 201, "{res_old_loc}");
    let local_rep_id = res_old_loc["replicaId"].as_str().unwrap().to_string();
    stop_backend_session(&client, &b, res_old_loc["session"]["id"].as_str().unwrap()).await;

    // 1c. 還沒升級的舊 Git 共享（format = 0）-> 同樣擋下。
    let fmt0_dir = root.path().join("oldb-fmt0");
    fs::create_dir_all(&fmt0_dir).unwrap();
    fs::write(fmt0_dir.join("f0.txt"), "fmt0\n").unwrap();
    init_source_git(&fmt0_dir, "main");
    let (_, fmt0_proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "oldb-fmt0", "path": fmt0_dir.to_str().unwrap()})),
    )
    .await;
    let (_, fmt0_share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "oldb-fmt0-share", "path": fmt0_dir.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    rusqlite::Connection::open(a.data_dir().join("tap-code.sqlite3"))
        .unwrap()
        .execute(
            "UPDATE pool_shares SET format = 0 WHERE id = ?1",
            [fmt0_share["id"].as_str().unwrap()],
        )
        .unwrap();
    // 這裡的 B 只有回應像舊版，取得時仍會說明自己認得分支：A 先升級並要求重新取得，B 自動重試一次，之後才擋在版本。
    // 真正的舊版 B 在升級之前就被擋下，由 `upgrade_tests` 的單元測試核對。
    let (status, error) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "old-b-fmt0",
            "projectId": fmt0_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(status, 409, "{error}");
    assert_eq!(error["code"], "unsupported_version", "{error}");

    // (2) 代理切換對舊版 B：回 404 unsupported。
    let (st_sw_old, err_sw_old) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/remote/{b_server_id}/replicas/{local_rep_id}/switch"),
        Some(json!({"branch": "main"})),
    )
    .await;
    assert_eq!(st_sw_old, 404, "{err_sw_old}");
    assert_eq!(err_sw_old["code"], "unsupported", "{err_sw_old}");

    // (3) 切換為新版 B，並讓 B 也直連配對 A（雙向直連拓撲）：驗證代理切換（成功、B 拒絕）與 /pool/execute 行為與反向通道一致。
    legacy_b.store(false, SeqCst);
    let (a_on_b_id, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b_id).await;
    let _ = git_share;

    let (st_new1, res_new1) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "new-b-direct-init",
            "projectId": git_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_new1, 201, "{res_new1}");
    let git_rep_id = res_new1["replicaId"].as_str().unwrap().to_string();
    let git_rep_path = PathBuf::from(res_new1["replica"]["path"].as_str().unwrap());
    stop_backend_session(&client, &b, res_new1["session"]["id"].as_str().unwrap()).await;

    // A 切到 feature-b，先驗代理切換在 B 有未追蹤檔時原樣傳回 409 dirty，清掉後代理切換成功。
    host_git(&git_dir, &["checkout", "-q", "feature-b"]);
    fs::write(git_rep_path.join("dirty.txt"), "d\n").unwrap();
    let (st_sw_ref, err_sw_ref) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/remote/{b_server_id}/replicas/{git_rep_id}/switch"),
        Some(json!({"branch": "feature-b"})),
    )
    .await;
    assert_eq!(st_sw_ref, 409, "{err_sw_ref}");
    assert_eq!(err_sw_ref["code"], "dirty", "{err_sw_ref}");
    fs::remove_file(git_rep_path.join("dirty.txt")).unwrap();

    let (st_sw_ok, res_sw_ok) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/remote/{b_server_id}/replicas/{git_rep_id}/switch"),
        Some(json!({"branch": "feature-b"})),
    )
    .await;
    assert_eq!(st_sw_ok, 200, "{res_sw_ok}");
    assert_eq!(res_sw_ok["result"], "switched", "{res_sw_ok}");
    assert_eq!(res_sw_ok["replica"]["branch"], "feature-b", "{res_sw_ok}");
    assert_eq!(
        fs::read_to_string(git_rep_path.join("g.txt")).unwrap(),
        "v2\n"
    );

    // 雙向直連下 A 再切回 feature-a，呼叫 /pool/execute 先得 409 branch_choice，再帶 follow 同冪等鍵成功。
    host_git(&git_dir, &["checkout", "-q", "feature-a"]);
    let (st_dc1, err_dc1) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "direct-choice-key",
            "projectId": git_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_dc1, 409, "{err_dc1}");
    assert_eq!(err_dc1["code"], "branch_choice", "{err_dc1}");

    let (st_dc2, res_dc2) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "direct-choice-key",
            "projectId": git_proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-a"},
        })),
    )
    .await;
    assert_eq!(st_dc2, 201, "{res_dc2}");
    assert_eq!(res_dc2["branches"]["replica"], "feature-a", "{res_dc2}");
    stop_backend_session(&client, &b, res_dc2["session"]["id"].as_str().unwrap()).await;

    proxy_task.abort();
}

// =============================================================================
// 13. 經 `/pool/execute` 送 `follow` 切換並建立會話後丟棄 B `/sessions` 回應，
//     副本留下未提交檔案（且首個會話仍在執行），以相同冪等鍵與相同 `follow` 重送：回同一個會話，B 上只有一個會話
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn s1_follow_lost_reply_retry_with_dirty_replica_returns_same_session() {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let switch_after_ensure = Arc::new(Mutex::new(None));
    let drop_next_session = Arc::new(AtomicBool::new(false));
    let legacy_b = Arc::new(AtomicBool::new(false));
    let (b_proxy_url, proxy_task) = spawn_executor_intercept_proxy(
        b.address.clone(),
        switch_after_ensure,
        Arc::clone(&drop_next_session),
        legacy_b,
    );

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();

    let src = root.path().join("s1-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("f.txt"), "a\n").unwrap();
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("f.txt"), "b\n").unwrap();
    host_git(&src, &["add", "f.txt"]);
    host_git(&src, &["commit", "-q", "-m", "b"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let (_, proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "s1-proj", "path": src.to_str().unwrap()})),
    )
    .await;
    let (_, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "s1-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;

    // 先在 feature-a 建立副本，結束並刪除該初始會話，使 B 上會話數歸零。
    let (st0, init_res) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "s1-init",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st0, 201, "{init_res}");
    let rep_path = PathBuf::from(init_res["replica"]["path"].as_str().unwrap());
    let init_sid = init_res["session"]["id"].as_str().unwrap().to_string();
    stop_backend_session(&client, &b, &init_sid).await;
    let (del_st, del_res) = backend_call(
        &client,
        &b,
        Method::DELETE,
        &format!("/sessions/{init_sid}"),
        None,
    )
    .await;
    assert_eq!(del_st, 200, "{del_res}");
    assert_eq!(count_sessions(&client, &b).await, 0);

    // A 切到 feature-b；第一次送 follow feature-b，B 已切換並啟動會話，但丟棄 B `/sessions` 回應。
    host_git(&src, &["checkout", "-q", "feature-b"]);
    drop_next_session.store(true, SeqCst);
    let follow_req = json!({
        "idempotencyKey": "s1-follow-retry",
        "projectId": proj["id"],
        "serverId": b_server_id,
        "agent": "shell",
        "args": ["-c", "sleep 30"],
        "branchChoice": {"mode": "follow", "branch": "feature-b"},
    });
    let (st_lost, err_lost) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(follow_req.clone()),
    )
    .await;
    assert_eq!(st_lost, 502, "{err_lost}");
    assert_eq!(execution_row_count(a.data_dir(), "s1-follow-retry"), 0);

    let (_, b_sessions) = backend_call(&client, &b, Method::GET, "/sessions", None).await;
    let b_list = b_sessions.as_array().unwrap();
    assert_eq!(b_list.len(), 1, "{b_sessions}");
    let created_sid = b_list[0]["id"].as_str().unwrap().to_string();

    // 副本裡留下一個未提交的檔案（且剛建立的會話仍在執行中）。
    fs::write(rep_path.join("dirty-after-follow.txt"), "uncommitted\n").unwrap();

    // 以同一個冪等鍵與同樣的 follow 選擇重送：應回同一個會話，且 B 上只有這一個會話。
    let (st_retry, res_retry) =
        backend_call(&client, &a, Method::POST, "/pool/execute", Some(follow_req)).await;
    assert!(
        matches!(st_retry, 200 | 201),
        "S1 重送應成功傳回已建立的會話：{st_retry} {res_retry}"
    );
    assert_eq!(res_retry["session"]["id"], created_sid, "{res_retry}");
    assert_eq!(res_retry["switch"]["result"], "up_to_date", "{res_retry}");
    assert_eq!(count_sessions(&client, &b).await, 1, "B 上只應有一個會話");

    stop_backend_session(&client, &b, &created_sid).await;
    proxy_task.abort();
}

// =============================================================================
// 14. 以 `TAP_CODE_POOL_PROBE_TIMEOUT_MS` 讓 B 的 `/check`（含反向通道 probe）逾時，
//     A 切換分支後沒帶選擇仍回 409 `branch_choice`（兩個名稱正確、無新會話）；
//     帶 `follow` 而非 A 目前分支時在聯絡 B 之前直接回 409 `changed`
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn s2_probe_timeout_still_prompts_branch_choice_and_follow_prechecks_source_branch() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_PROBE_TIMEOUT_MS", "150")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let hang_probe = Arc::new(AtomicBool::new(false));
    let ensure_calls = Arc::new(AtomicUsize::new(0));
    let (b_proxy_url, proxy_task) = spawn_executor_intercept_proxy_ext(
        b.address.clone(),
        Arc::new(Mutex::new(None)),
        Arc::new(AtomicBool::new(false)),
        Arc::new(AtomicBool::new(false)),
        Arc::clone(&hang_probe),
        Arc::clone(&ensure_calls),
    );

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();

    let src = root.path().join("s2-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("s.txt"), "a\n").unwrap();
    init_source_git(&src, "feature-a");
    host_git(&src, &["checkout", "-q", "-b", "feature-b"]);
    fs::write(src.join("s.txt"), "b\n").unwrap();
    host_git(&src, &["add", "s.txt"]);
    host_git(&src, &["commit", "-q", "-m", "b"]);
    host_git(&src, &["checkout", "-q", "feature-a"]);

    let (_, proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "s2-proj", "path": src.to_str().unwrap()})),
    )
    .await;
    let (_, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "s2-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;

    // 先在 feature-a 建立副本。
    let (st0, init_res) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "s2-init",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st0, 201, "{init_res}");
    stop_backend_session(&client, &b, init_res["session"]["id"].as_str().unwrap()).await;

    // 讓 B 的 `/check`（probe RPC）每次都逾時，同時 A 切換到 feature-b。
    hang_probe.store(true, SeqCst);
    host_git(&src, &["checkout", "-q", "feature-b"]);
    let count_before = count_sessions(&client, &b).await;

    // (1) 沒帶選擇：即使 B 查不到 A 的分支，A 仍自己觀測並回 409 branch_choice，兩個分支名正確，B 無新會話。
    let (st_ch, err_ch) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "s2-timeout-choice",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ch, 409, "{err_ch}");
    assert_eq!(err_ch["code"], "branch_choice", "{err_ch}");
    assert_eq!(
        err_ch["branches"],
        json!({"replica": "feature-a", "source": "feature-b"}),
        "{err_ch}"
    );
    assert_eq!(count_sessions(&client, &b).await, count_before);

    // (2) A 短暫持有 `.git/index.lock`（模擬正在快照或執行 git 指令）：A 觀測重試後仍回 409 branch_choice。
    let lock_file = src.join(".git/index.lock");
    fs::write(&lock_file, "busy\n").unwrap();
    let lock_rm = lock_file.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(220));
        let _ = fs::remove_file(lock_rm);
    });
    let (st_busy_ch, err_busy_ch) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "s2-busy-lock-choice",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_busy_ch, 409, "{err_busy_ch}");
    assert_eq!(err_busy_ch["code"], "branch_choice", "{err_busy_ch}");
    assert_eq!(
        err_busy_ch["branches"],
        json!({"replica": "feature-a", "source": "feature-b"}),
        "{err_busy_ch}"
    );
    assert_eq!(count_sessions(&client, &b).await, count_before);

    // (3) 帶 follow 而 choice.branch 不是 A 目前的分支：在聯絡 B 之前就回 409 changed。
    ensure_calls.store(0, SeqCst);
    let (st_pre, err_pre) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "s2-follow-precheck",
            "projectId": proj["id"],
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature-a"},
        })),
    )
    .await;
    assert_eq!(st_pre, 409, "{err_pre}");
    assert_eq!(err_pre["code"], "changed", "{err_pre}");
    assert_eq!(
        ensure_calls.load(SeqCst),
        0,
        "follow 分支與 A 目前分支不符時應在聯絡 B 之前就拒絕"
    );
    assert_eq!(count_sessions(&client, &b).await, count_before);

    proxy_task.abort();
}

// =============================================================================
// 15. 呼叫端在會話建立途中中斷連線，背景會話建立完成後仍寫入冪等紀錄，
//     之後以相同冪等鍵重送得到同一個會話，總數為一
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn s3_client_disconnect_mid_launch_records_idempotency_and_prevents_duplicate_session() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h)
            .env("XDG_CONFIG_HOME", &h)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let entered_marker = root.path().join("entered-version");
    let release_marker = root.path().join("release-version");
    let fake_claude = root.path().join("fake-claude.sh");
    fs::write(
        &fake_claude,
        format!(
            "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  touch \"{}\"\n  while [ ! -f \"{}\" ]; do sleep 0.02; done\n  echo \"2.1.310 (Claude Code)\"\n  exit 0\nfi\nexit 0\n",
            entered_marker.display(),
            release_marker.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&fake_claude, fs::Permissions::from_mode(0o755)).unwrap();

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (st_ag, ag_res) = backend_call(
        &client,
        &b,
        Method::PUT,
        "/agents/claude",
        Some(json!({"executable": fake_claude.to_str().unwrap()})),
    )
    .await;
    assert_eq!(st_ag, 200, "{ag_res}");

    let proj_dir = root.path().join("s3-proj");
    fs::create_dir_all(&proj_dir).unwrap();
    let (_, proj) = backend_call(
        &client,
        &b,
        Method::POST,
        "/projects",
        Some(json!({"name": "s3-proj", "path": proj_dir.to_str().unwrap()})),
    )
    .await;
    let proj_id = proj["id"].as_str().unwrap().to_string();

    let launch_req = json!({
        "idempotencyKey": "s3-mid-launch-disconnect",
        "projectId": proj_id,
        "agent": "claude",
    });

    // 發出第一個啟動請求，等確定進入 spawn_blocking 內的 `--version` 子程序後立即中斷 HTTP 連線。
    let cl1 = client.clone();
    let url1 = b.api("/sessions");
    let tok1 = b.token.clone();
    let body1 = launch_req.to_string();
    let req1 = tokio::spawn(async move {
        let _ = cl1
            .post(url1)
            .bearer_auth(tok1)
            .header("content-type", "application/json")
            .body(body1)
            .send()
            .await;
    });

    let wait_enter = Instant::now() + WAIT;
    while !entered_marker.exists() {
        assert!(Instant::now() < wait_enter, "未進入 fake-claude --version");
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    req1.abort();
    let _ = req1.await;
    // 給 Axum 時間感知客戶端斷線並取消外層 launch future。
    tokio::time::sleep(Duration::from_millis(80)).await;

    // 放行 `--version` 讓背景會話建立收尾，等會話出現在資料庫。
    fs::write(&release_marker, "go\n").unwrap();
    let wait_done = Instant::now() + WAIT;
    let first_sid = loop {
        let (_, list) = backend_call(&client, &b, Method::GET, "/sessions", None).await;
        if let Some(arr) = list.as_array() {
            if !arr.is_empty() {
                break arr[0]["id"].as_str().unwrap().to_string();
            }
        }
        assert!(Instant::now() < wait_done, "背景啟動未建立會話");
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    // 稍候確保背景閉包已完全返回。
    tokio::time::sleep(Duration::from_millis(50)).await;

    // 以相同的冪等鍵重送：必須回 200 與同一個會話，且會話總數維持為 1。
    let (st_retry, res_retry) =
        backend_call(&client, &b, Method::POST, "/sessions", Some(launch_req)).await;
    assert_eq!(st_retry, 200, "重送應命中冪等紀錄：{res_retry}");
    assert_eq!(res_retry["id"], first_sid, "{res_retry}");
    assert_eq!(
        count_sessions(&client, &b).await,
        1,
        "中途斷線後重送不得建立第二個會話"
    );
    stop_backend_session(&client, &b, &first_sid).await;
}

// =============================================================================
// 16. 乾淨無風險時自動封存並回 archivePath；三種風險（會話、髒檔、多分支未推提交）
//     與讀不到 Git 狀態各自回 409 archive_confirmation_required 且不動目錄；
//     執行中會話（含附屬終端）即使帶確認也不可略過；世代或任一數字增加時重新詢問
// =============================================================================

fn list_archive_dirs(replicas_root: &Path, rep_id: &str) -> Vec<PathBuf> {
    let prefix = format!("{rep_id}.old-");
    let mut dirs: Vec<PathBuf> = fs::read_dir(replicas_root)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with(&prefix))
        })
        .collect();
    dirs.sort();
    dirs
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3a_auto_archive_when_clean_and_three_risks_with_reprompt_and_active_session_block() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    let src = root.path().join("step3a-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("base.txt"), "e1\n").unwrap();
    init_source_git(&src, "main");
    let (_, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(
            json!({"name": "step3a-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]}),
        ),
    )
    .await;
    let share_id = share["id"].as_str().unwrap().to_string();

    let (_, rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": share_id})),
    )
    .await;
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());
    let replicas_root = rep_path.parent().unwrap().to_path_buf();

    let (st_c1, cloned1) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_c1, 200, "{cloned1}");

    // (1) 沒有任何風險（乾淨、無未推提交、無執行中會話）：rebuild 後自動封存並回傳 archivePath。
    fs::write(src.join("base.txt"), "e2\n").unwrap();
    let (st_rb2, rb2) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(st_rb2, 200, "{rb2}");
    assert_eq!(rb2["epoch"], 2);

    let (st_clean, clean_res) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_clean, 200, "無風險時應自動封存：{clean_res}");
    let arch1 = PathBuf::from(
        clean_res["archivePath"]
            .as_str()
            .expect("自動封存回應必須帶 archivePath"),
    );
    assert!(arch1.is_dir(), "封存目錄必須存在：{arch1:?}");
    assert_eq!(fs::read_to_string(arch1.join("base.txt")).unwrap(), "e1\n");
    assert_eq!(
        fs::read_to_string(rep_path.join("base.txt")).unwrap(),
        "e2\n"
    );

    // (2) 風險 A：執行中的會話（且驗證即使帶 archiveConfirm 也一律不可略過）。
    let (st_s1, run_sess) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep_id, "agent": "shell", "args": ["-c", "sleep 30"]})),
    )
    .await;
    assert_eq!(st_s1, 201, "{run_sess}");
    let run_sid = run_sess["id"].as_str().unwrap().to_string();

    fs::write(src.join("base.txt"), "e3\n").unwrap();
    let (st_rb3, rb3) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(st_rb3, 200, "{rb3}");
    assert_eq!(rb3["epoch"], 3);

    let archives_before = list_archive_dirs(&replicas_root, &rep_id);
    let (st_r_sess, err_r_sess) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_r_sess, 409, "{err_r_sess}");
    assert_eq!(err_r_sess["code"], "archive_confirmation_required");
    assert_eq!(err_r_sess["epoch"], 3);
    assert_eq!(err_r_sess["sessions"], 1);
    assert_eq!(err_r_sess["dirty"], 0);
    assert_eq!(err_r_sess["unpushed"], json!([]));
    assert!(
        err_r_sess["archivePath"]
            .as_str()
            .is_some_and(|p| p.contains(".old-")),
        "{err_r_sess}"
    );
    assert_eq!(list_archive_dirs(&replicas_root, &rep_id), archives_before);

    // 即使帶了完全匹配的 archiveConfirm，有執行中的會話時仍不可略過，且說明「请先结束正在使用这个副本的会话」。
    let (st_bypass, err_bypass) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 3,
                "sessions": 1,
                "dirty": 0,
                "unpushed": [],
            }
        })),
    )
    .await;
    assert_eq!(st_bypass, 409, "{err_bypass}");
    assert!(
        err_bypass["error"]
            .as_str()
            .unwrap_or_default()
            .contains("请先结束正在使用这个副本的会话"),
        "{err_bypass}"
    );
    assert_eq!(list_archive_dirs(&replicas_root, &rep_id), archives_before);
    stop_backend_session(&client, &b, &run_sid).await;

    // (3) 風險 B（未提交與未追蹤檔）＋風險 C（多分支未推送提交）＋確認後數字增加或世代增加要重新詢問。
    fs::write(rep_path.join("untracked-1.txt"), "u1\n").unwrap();
    let snap_before_prompt = snapshot_repo(&rep_path);
    let (st_r_dirty, err_r_dirty) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_r_dirty, 409, "{err_r_dirty}");
    assert_eq!(err_r_dirty["code"], "archive_confirmation_required");
    assert_eq!(err_r_dirty["dirty"], 1);
    assert_eq!(snapshot_repo(&rep_path), snap_before_prompt);

    // 確認後 dirty 增加（1 -> 2）：用舊的 dirty=1 確認必須重新詢問。
    fs::write(rep_path.join("untracked-2.txt"), "u2\n").unwrap();
    let (st_inc_dirty, err_inc_dirty) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 3,
                "sessions": 0,
                "dirty": 1,
                "unpushed": [],
            }
        })),
    )
    .await;
    assert_eq!(st_inc_dirty, 409, "{err_inc_dirty}");
    assert_eq!(err_inc_dirty["code"], "archive_confirmation_required");
    assert_eq!(err_inc_dirty["dirty"], 2);

    // 把髒檔提交到 main（1 筆未推），另建無上游本地分支 side（2 筆未推）：測試多分支未推統計與未推增加重新詢問。
    host_git(&rep_path, &["add", "untracked-1.txt", "untracked-2.txt"]);
    host_git(&rep_path, &["commit", "-q", "-m", "main unpushed 1"]);
    host_git(&rep_path, &["checkout", "-q", "-b", "side"]);
    fs::write(rep_path.join("side1.txt"), "s1\n").unwrap();
    host_git(&rep_path, &["add", "side1.txt"]);
    host_git(&rep_path, &["commit", "-q", "-m", "side 1"]);

    let (st_r_unp, err_r_unp) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_r_unp, 409, "{err_r_unp}");
    assert_eq!(err_r_unp["code"], "archive_confirmation_required");
    assert_eq!(err_r_unp["dirty"], 0);
    assert_eq!(
        err_r_unp["unpushed"],
        json!([
            {"branch": "main", "commits": 1},
            {"branch": "side", "commits": 2},
        ]),
        "{err_r_unp}"
    );

    // side 再多一筆提交（commits 2 -> 3），用舊確認送出 -> 重新詢問。
    fs::write(rep_path.join("side2.txt"), "s2\n").unwrap();
    host_git(&rep_path, &["add", "side2.txt"]);
    host_git(&rep_path, &["commit", "-q", "-m", "side 2"]);
    let (st_inc_unp, err_inc_unp) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 3,
                "sessions": 0,
                "dirty": 0,
                "unpushed": [
                    {"branch": "main", "commits": 1},
                    {"branch": "side", "commits": 2},
                ],
            }
        })),
    )
    .await;
    assert_eq!(st_inc_unp, 409, "{err_inc_unp}");
    assert_eq!(
        err_inc_unp["unpushed"],
        json!([
            {"branch": "main", "commits": 1},
            {"branch": "side", "commits": 3},
        ])
    );

    // A 再次 rebuild（epoch 3 -> 4），用 epoch=3 確認 -> 重新詢問。
    fs::write(src.join("base.txt"), "e4\n").unwrap();
    let (_, rb4) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb4["epoch"], 4);
    let (st_inc_ep, err_inc_ep) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 3,
                "sessions": 0,
                "dirty": 0,
                "unpushed": [
                    {"branch": "main", "commits": 1},
                    {"branch": "side", "commits": 3},
                ],
            }
        })),
    )
    .await;
    assert_eq!(st_inc_ep, 409, "{err_inc_ep}");
    assert_eq!(err_inc_ep["epoch"], 4);

    // 用最新 epoch=4 與最新 unpushed 確認 -> 成功封存並取得 e4，舊提交留在封存目錄。
    let proposed_arch = err_inc_ep["archivePath"].as_str().unwrap().to_string();
    let (st_ok, ok_res) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 4,
                "sessions": 0,
                "dirty": 0,
                "unpushed": [
                    {"branch": "main", "commits": 1},
                    {"branch": "side", "commits": 3},
                ],
            }
        })),
    )
    .await;
    assert_eq!(st_ok, 200, "{ok_res}");
    assert_eq!(ok_res["archivePath"], proposed_arch);
    let arch2 = PathBuf::from(&proposed_arch);
    assert!(arch2.join("side2.txt").is_file());
    assert_eq!(
        fs::read_to_string(rep_path.join("base.txt")).unwrap(),
        "e4\n"
    );

    // (4) 讀不到 Git 狀態（例如 `.git/objects` 或 `.git/refs` 權限不足使 git 失敗）：視為有風險並說明原因，確認只核對世代與會話。
    fs::write(src.join("base.txt"), "e5\n").unwrap();
    let (_, rb5) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb5["epoch"], 5);
    let git_refs_dir = rep_path.join(".git/refs");
    // 若 root 不受 0o000 限制，同時暫時寫入損壞的 `.git/HEAD` 模擬 git 無法讀取本地狀態。
    let orig_head = fs::read(rep_path.join(".git/HEAD")).unwrap();
    fs::write(rep_path.join(".git/HEAD"), "corrupt-not-a-ref-or-oid\n").unwrap();
    let _ = fs::set_permissions(&git_refs_dir, fs::Permissions::from_mode(0o000));

    let (st_unread, err_unread) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_unread, 409, "{err_unread}");
    assert_eq!(err_unread["code"], "archive_confirmation_required");
    assert_eq!(err_unread["epoch"], 5);

    let (st_unread_ok, ok_unread) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 5,
                "sessions": 0,
                "dirty": 0,
                "unpushed": [],
            }
        })),
    )
    .await;
    // 恢復剛封存出去目錄裡的 refs 權限，方便 tempdir 結束清理。
    if let Some(p) = ok_unread["archivePath"].as_str() {
        let _ = fs::set_permissions(
            Path::new(p).join(".git/refs"),
            fs::Permissions::from_mode(0o700),
        );
    } else {
        let _ = fs::set_permissions(&git_refs_dir, fs::Permissions::from_mode(0o700));
        let _ = fs::write(rep_path.join(".git/HEAD"), orig_head);
    }
    assert_eq!(st_unread_ok, 200, "{ok_unread}");
    assert_eq!(
        fs::read_to_string(rep_path.join("base.txt")).unwrap(),
        "e5\n"
    );
}

// =============================================================================
// 17. 三個入口（clone、/pool/execute 經 ensure、POST /sessions 帶 replicaId）一致、
//     直連與反向通道一致、封存位置已存在不覆寫、同冪等鍵重送不重搬不重開會話
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3a_three_entrypoints_direct_and_reverse_idempotent_retry_and_collision() {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let drop_next_session = Arc::new(AtomicBool::new(false));
    let (b_proxy_url, proxy_task) = spawn_executor_intercept_proxy(
        b.address.clone(),
        Arc::new(Mutex::new(None)),
        Arc::clone(&drop_next_session),
        Arc::new(AtomicBool::new(false)),
    );

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (b_server_id, _, _) = pair_at(&client, &a, &b, &b_proxy_url).await;
    let paired = settled(&client, &a, &b_server_id).await;
    let b_backend_id = paired["backendId"].as_str().unwrap().to_string();

    let src = root.path().join("step3a-ep-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("v.txt"), "v1\n").unwrap();
    init_source_git(&src, "main");
    let (_, proj) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "ep-proj", "path": src.to_str().unwrap()})),
    )
    .await;
    let proj_id = proj["id"].as_str().unwrap().to_string();
    let (_, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "ep-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    let share_id = share["id"].as_str().unwrap().to_string();

    // 首次透過反向通道 /pool/execute 建立副本。
    let (st0, init_exec) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "ep-init",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st0, 201, "{init_exec}");
    let rep_id = init_exec["replicaId"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(init_exec["replica"]["path"].as_str().unwrap());
    let replicas_root = rep_path.parent().unwrap().to_path_buf();
    let init_sid = init_exec["session"]["id"].as_str().unwrap().to_string();
    wait_session_exited(&client, &b, &init_sid).await;
    let _ = backend_call(
        &client,
        &b,
        Method::DELETE,
        &format!("/sessions/{init_sid}"),
        None,
    )
    .await;

    // (1) 反向通道 /pool/execute：有髒檔時原樣傳回 409 archive_confirmation_required、不啟動會話、不寫 pool_executions；
    //     預先把預定封存路徑建好檔案模擬「封存位置已存在」；並測試丟棄 /sessions 回應後同鍵重送回同一會話且不重搬。
    fs::write(rep_path.join("local-dirty.txt"), "keep-me\n").unwrap();
    fs::write(src.join("v.txt"), "v2\n").unwrap();
    let (_, rb2) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb2["epoch"], 2);

    let (st_ex_409, err_ex_409) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "ep-exec-key",
            "projectId": proj_id,
            "serverId": b_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ex_409, 409, "{err_ex_409}");
    assert_eq!(err_ex_409["code"], "archive_confirmation_required");
    assert_eq!(err_ex_409["epoch"], 2);
    assert_eq!(err_ex_409["dirty"], 1);
    assert_eq!(count_sessions(&client, &b).await, 0);
    assert_eq!(execution_row_count(a.data_dir(), "ep-exec-key"), 0);

    // 預先佔用 err_ex_409 回報的預定 archivePath，驗證封存絕不覆寫既有目錄。
    let occupied_path = PathBuf::from(err_ex_409["archivePath"].as_str().unwrap());
    fs::create_dir_all(&occupied_path).unwrap();
    fs::write(occupied_path.join("preexisting.txt"), "do-not-touch\n").unwrap();

    // 第一次帶 archiveConfirm 送出時丟棄 B `/sessions` 回應（B 已完成封存並建立會話，但 A 收到 502）。
    drop_next_session.store(true, SeqCst);
    let exec_confirm_req = json!({
        "idempotencyKey": "ep-exec-key",
        "projectId": proj_id,
        "serverId": b_server_id,
        "agent": "shell",
        "args": ["-c", "exit 0"],
        "archiveConfirm": {
            "epoch": 2,
            "sessions": 0,
            "dirty": 1,
            "unpushed": [],
        },
    });
    let (st_lost, _) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(exec_confirm_req.clone()),
    )
    .await;
    assert_eq!(st_lost, 502);
    assert_eq!(count_sessions(&client, &b).await, 1);
    // 既有 occupied_path 加上本次實際封存目錄，共 2 個 `.old-*`。
    assert_eq!(list_archive_dirs(&replicas_root, &rep_id).len(), 2);
    assert_eq!(
        fs::read_to_string(occupied_path.join("preexisting.txt")).unwrap(),
        "do-not-touch\n"
    );

    // 同鍵帶相同 archiveConfirm 重送：回同一個會話，不再封存第二次（`.old-*` 仍維持 2 個）。
    let (st_retry, res_retry) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(exec_confirm_req),
    )
    .await;
    assert!(matches!(st_retry, 200 | 201), "{st_retry} {res_retry}");
    assert_eq!(count_sessions(&client, &b).await, 1);
    assert_eq!(list_archive_dirs(&replicas_root, &rep_id).len(), 2);
    let actual_arch = PathBuf::from(res_retry["archivePath"].as_str().unwrap());
    assert_ne!(actual_arch, occupied_path);
    assert_eq!(
        fs::read_to_string(actual_arch.join("local-dirty.txt")).unwrap(),
        "keep-me\n"
    );
    let retry_sid = res_retry["session"]["id"].as_str().unwrap().to_string();
    wait_session_exited(&client, &b, &retry_sid).await;

    // (2) 第三個入口：B 端直連配對 A 後，以 `POST /sessions`（帶 `replicaId`）觸發風險詢問與帶 `archiveConfirm` 確認。
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;

    fs::write(rep_path.join("p2-dirty.txt"), "p2\n").unwrap();
    fs::write(src.join("v.txt"), "v3\n").unwrap();
    let (_, rb3) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb3["epoch"], 3);

    let count_before_p2 = count_sessions(&client, &b).await;
    let (st_p2_409, err_p2_409) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "idempotencyKey": "p2-launch-key",
            "replicaId": rep_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_p2_409, 409, "{err_p2_409}");
    assert_eq!(err_p2_409["code"], "archive_confirmation_required");
    assert_eq!(err_p2_409["epoch"], 3);
    assert_eq!(err_p2_409["dirty"], 1);
    assert_eq!(count_sessions(&client, &b).await, count_before_p2);

    let (st_p2_ok, res_p2_ok) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({
            "idempotencyKey": "p2-launch-key",
            "replicaId": rep_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "archiveConfirm": {
                "epoch": 3,
                "sessions": 0,
                "dirty": 1,
                "unpushed": [],
            },
        })),
    )
    .await;
    assert_eq!(st_p2_ok, 201, "{res_p2_ok}");
    let p2_arch = PathBuf::from(res_p2_ok["archivePath"].as_str().unwrap());
    assert_eq!(
        fs::read_to_string(p2_arch.join("p2-dirty.txt")).unwrap(),
        "p2\n"
    );
    assert_eq!(fs::read_to_string(rep_path.join("v.txt")).unwrap(), "v3\n");
    wait_session_exited(&client, &b, res_p2_ok["id"].as_str().unwrap()).await;

    proxy_task.abort();
}

// =============================================================================
// 18. 每個交換斷點中斷後真實重啟兩次，舊目錄一定完整在原位或封存位置，
//     不會兩邊都沒有，也不會再搬第二次
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3a_crash_at_each_breakpoint_restarts_twice_preserving_old_and_new() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let mut b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    let src = root.path().join("step3a-crash-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("data.txt"), "epoch-1\n").unwrap();
    init_source_git(&src, "main");
    let (_, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(
            json!({"name": "crash-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]}),
        ),
    )
    .await;
    let share_id = share["id"].as_str().unwrap().to_string();
    let (_, rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": share_id})),
    )
    .await;
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());
    let replicas_root = rep_path.parent().unwrap().to_path_buf();

    let (st0, _) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st0, 200);

    let restart_b_clean = |b: &mut TestBackend, home: &Path| {
        let h = home.to_path_buf();
        b.restart_with(move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env_remove("TAP_CODE_POOL_ARCHIVE_CRASH_POINT");
        });
    };

    // 依序測試四個真實程序崩潰點：
    // 1. intent_written（搬前中斷 -> 保舊，舊目錄在原位）
    // 2. old_moved（搬後中斷 -> 補裝，舊目錄在封存位置、新目錄在原位）
    // 3. new_placed（裝後未寫 DB 中斷 -> 只補 DB，不再搬第二次）
    // 4. db_updated（已寫 DB 未刪意圖中斷 -> 只清意圖，不再搬第二次）
    let mut expected_epoch = 1u64;
    let mut expected_archive_count = 0usize;
    for (point, completes_swap) in [
        ("intent_written", false),
        ("old_moved", true),
        ("new_placed", true),
        ("db_updated", true),
    ] {
        let prev_content = format!("epoch-{expected_epoch}\n");
        let next_epoch = expected_epoch + 1;
        let next_content = format!("epoch-{next_epoch}\n");
        fs::write(src.join("data.txt"), &next_content).unwrap();
        let (st_rb, rb) = backend_call(
            &client,
            &a,
            Method::POST,
            &format!("/pool/shares/{share_id}/rebuild"),
            None,
        )
        .await;
        assert_eq!(st_rb, 200, "{rb}");
        assert_eq!(rb["epoch"], next_epoch);

        // 在當前副本留下一個標記檔以便核對舊目錄內容完整保留。
        let sentinel = format!("kept-from-e{expected_epoch}.txt");
        fs::write(rep_path.join(&sentinel), &prev_content).unwrap();

        let h = home.clone();
        let pt = point.to_string();
        b.restart_with(move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("TAP_CODE_POOL_ARCHIVE_CRASH_POINT", &pt)
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        });

        // 送出帶確認的封存請求：B 會在指定斷點立即退出程序。
        let _ = client
            .post(b.api(&format!("/pool/replicas/{rep_id}/clone")))
            .bearer_auth(&b.token)
            .header("content-type", "application/json")
            .body(
                json!({
                    "archiveConfirm": {
                        "epoch": next_epoch,
                        "sessions": 0,
                        "dirty": 1,
                        "unpushed": [],
                    }
                })
                .to_string(),
            )
            .send()
            .await;

        // 每個斷點重啟兩次，兩次重啟後狀態與目錄必須完全一致且穩定。
        for pass in 1..=2 {
            restart_b_clean(&mut b, &home);
            assert!(
                rep_path.is_dir(),
                "{point} 第 {pass} 次重啟後原位目錄必須存在"
            );
            let archives = list_archive_dirs(&replicas_root, &rep_id);
            if !completes_swap {
                // 搬前中斷：舊目錄仍在原位，沒有新增封存目錄。
                assert_eq!(
                    archives.len(),
                    expected_archive_count,
                    "{point} pass {pass}"
                );
                assert_eq!(
                    fs::read_to_string(rep_path.join("data.txt")).unwrap(),
                    prev_content,
                    "{point} pass {pass}"
                );
                assert_eq!(
                    fs::read_to_string(rep_path.join(&sentinel)).unwrap(),
                    prev_content
                );
            } else {
                // 搬後／裝後中斷：舊目錄完整在封存位置，新目錄完整在原位，且第二次重啟不會再搬一次。
                assert_eq!(
                    archives.len(),
                    expected_archive_count + 1,
                    "{point} pass {pass}: 不得遺失或重複封存"
                );
                assert_eq!(
                    fs::read_to_string(rep_path.join("data.txt")).unwrap(),
                    next_content,
                    "{point} pass {pass}"
                );
                assert!(
                    archives.iter().any(|d| d.join(&sentinel).is_file()
                        && fs::read_to_string(d.join("data.txt")).ok().as_deref()
                            == Some(prev_content.as_str())),
                    "{point} pass {pass}: 舊目錄內容必須完整保留於封存位置"
                );
                let (st_list, listed) =
                    backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
                assert_eq!(st_list, 200);
                let row_val = &listed["replicas"][0];
                assert_eq!(row_val["state"], "ready", "{point} pass {pass}: {row_val}");
                assert_eq!(
                    row_val["epoch"], next_epoch,
                    "{point} pass {pass}: {row_val}"
                );
            }
        }

        if !completes_swap {
            // 搬前中斷保舊後，正常再執行一次完成切換到 next_epoch，供後續斷點繼續推進。
            let (st_fin, fin_res) = backend_call(
                &client,
                &b,
                Method::POST,
                &format!("/pool/replicas/{rep_id}/clone"),
                Some(json!({
                    "archiveConfirm": {
                        "epoch": next_epoch,
                        "sessions": 0,
                        "dirty": 1,
                        "unpushed": [],
                    }
                })),
            )
            .await;
            assert_eq!(st_fin, 200, "{fin_res}");
        }
        expected_epoch = next_epoch;
        expected_archive_count += 1;
    }
}

// =============================================================================
// 19. 舊的空副本已有本地提交——
//     同世代無共同歷史時改名保留原分支並回傳提交清單（由舊到新、最多 20 筆＋總數）；
//     跨世代重建時舊提交留在封存目錄並回傳保留分支名與提交清單
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3a_old_empty_replica_with_local_commits_replay_list_same_and_cross_epoch() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let start_core = |home: &Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let a = start_core(&home);
    let b = start_core(&home);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    // 模擬升級前尚未建立遠端追蹤歷史、但使用者已在舊空副本建立 25 筆本地根提交（c1..=c25）的情境。
    let src = root.path().join("empty-upgrade-src");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("from-a.txt"), "A1\n").unwrap();
    let (_, share) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(
            json!({"name": "empty-share", "path": src.to_str().unwrap(), "peers": [b_backend_id]}),
        ),
    )
    .await;
    let share_id = share["id"].as_str().unwrap().to_string();

    let (_, rep) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": share_id})),
    )
    .await;
    let rep_id = rep["id"].as_str().unwrap().to_string();
    let rep_path = PathBuf::from(rep["path"].as_str().unwrap());
    let (st_c0, _) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_c0, 200);

    // 將 B 的副本還原成「舊空副本（無 origin/main）且使用者在獨立根提交上累積 25 筆本地提交（c1..=c25）」。
    host_git(&rep_path, &["update-ref", "-d", "refs/remotes/origin/main"]);
    host_git(
        &rep_path,
        &["checkout", "-q", "--orphan", "legacy-empty-root"],
    );
    host_git(&rep_path, &["rm", "-rf", "-q", "."]);
    let mut local_oids = Vec::new();
    for i in 1..=25 {
        fs::write(rep_path.join(format!("local-{i}.txt")), format!("L{i}\n")).unwrap();
        host_git(&rep_path, &["add", &format!("local-{i}.txt")]);
        host_git(
            &rep_path,
            &["commit", "-q", "-m", &format!("local commit {i}")],
        );
        local_oids.push(host_git(&rep_path, &["rev-parse", "HEAD"]));
    }
    host_git(&rep_path, &["branch", "-M", "main"]);
    host_git(
        &rep_path,
        &["config", "--local", "branch.main.remote", "origin"],
    );
    host_git(
        &rep_path,
        &["config", "--local", "branch.main.merge", "refs/heads/main"],
    );

    // (1) 同世代（epoch 仍為 1）：A 已有獨立根提交 -> 兩邊沒有共同歷史。
    // update 回 409 unrelated，不覆寫本地提交。
    let (st_up, err_up) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/update"),
        None,
    )
    .await;
    assert_eq!(st_up, 409, "{err_up}");
    assert_eq!(err_up["code"], "unrelated", "{err_up}");

    // switch 沿用原分支改名保留，並回傳 archivedBranch、archivedCommits（由舊到新前 20 筆）與 archivedTotal=25。
    let (st_sw, res_sw) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/switch"),
        Some(json!({"branch": "main"})),
    )
    .await;
    assert_eq!(st_sw, 200, "{res_sw}");
    let archived_br = res_sw["archivedBranch"]
        .as_str()
        .expect("必須回傳保留的分支名")
        .to_string();
    assert!(archived_br.starts_with("main-old-"), "{archived_br}");
    assert_eq!(res_sw["archivedTotal"], 25, "{res_sw}");
    let commits_arr = res_sw["archivedCommits"]
        .as_array()
        .expect("必須回傳提交清單");
    assert_eq!(commits_arr.len(), 20, "最多回傳 20 筆：{res_sw}");
    for idx in 0..20 {
        assert_eq!(
            commits_arr[idx]["oid"], local_oids[idx],
            "第 {idx} 筆必須由舊到新"
        );
        assert_eq!(
            commits_arr[idx]["subject"],
            format!("local commit {}", idx + 1)
        );
    }
    // 驗證使用者可照回傳的 oid 執行 git cherry-pick 重放第一筆提交。
    host_git(
        &rep_path,
        &["cherry-pick", commits_arr[0]["oid"].as_str().unwrap()],
    );
    assert_eq!(
        fs::read_to_string(rep_path.join("local-1.txt")).unwrap(),
        "L1\n"
    );

    // (2) 跨世代（A 執行 rebuild，epoch 1 -> 2）：封存確認後舊提交在封存目錄裡，回應帶 archivePath、保留分支與提交清單。
    fs::write(src.join("from-a.txt"), "A2-rebuilt\n").unwrap();
    let (_, rb2) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{share_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb2["epoch"], 2);

    let (st_p, err_p) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_p, 409, "{err_p}");
    assert_eq!(err_p["code"], "archive_confirmation_required");

    let confirm_unpushed = err_p["unpushed"].clone();
    let (st_arch, res_arch) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        Some(json!({
            "archiveConfirm": {
                "epoch": 2,
                "sessions": 0,
                "dirty": 0,
                "unpushed": confirm_unpushed,
            }
        })),
    )
    .await;
    assert_eq!(st_arch, 200, "{res_arch}");
    let arch_dir = PathBuf::from(res_arch["archivePath"].as_str().unwrap());
    assert!(arch_dir.join("local-1.txt").is_file());
    assert_eq!(
        host_git(
            &arch_dir,
            &["rev-parse", &format!("refs/heads/{archived_br}")]
        ),
        local_oids[24],
        "封存目錄內必須完整保留原全部分支與 25 筆提交"
    );
    assert_eq!(res_arch["archivedBranch"], "main", "{res_arch}");
    assert_eq!(res_arch["archivedTotal"], 1, "{res_arch}");
    assert_eq!(
        res_arch["archivedCommits"].as_array().unwrap().len(),
        1,
        "{res_arch}"
    );
    assert_eq!(
        fs::read_to_string(rep_path.join("from-a.txt")).unwrap(),
        "A2-rebuilt\n"
    );
}

// =============================================================================
// 20. 封存與重新取得的補充情境：
//     - 兩個副本中第一個啟動恢復必定失敗時，執行內核照常啟動、意圖與暫存目錄保留並寫入 error，
//           第二個副本照常完成恢復，同一台執行內核上 A 端的共享也照常完成啟動恢復。
//     - 來源刪除了某個分支且副本 fetch --prune 後仍停在該分支時，開會話前檢查回 source_switched、
//           推送回 branch_mismatch；使用者自建且未設上游的分支開會話前不詢問、推送回 detached。
// =============================================================================

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3a_isolated_startup_recovery_per_replica_and_pruned_vs_custom_branch_semantics() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let mut b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_backend_id = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    // 建立兩個 A 端共享（讓 B 有兩個副本，按名稱排序 broken-1 在前、good-2 在後），並在 B 自己也建一個 A 端共享驗證 recover::startup 照常執行。
    let src1 = root.path().join("m1-src-1");
    let src2 = root.path().join("m1-src-2");
    let b_own_src = root.path().join("m1-b-own-share");
    fs::create_dir_all(&src1).unwrap();
    fs::create_dir_all(&src2).unwrap();
    fs::create_dir_all(&b_own_src).unwrap();
    fs::write(src1.join("f.txt"), "s1-e1\n").unwrap();
    fs::write(src2.join("f.txt"), "s2-e1\n").unwrap();
    fs::write(b_own_src.join("own.txt"), "b-share\n").unwrap();
    init_source_git(&src1, "feature-temp");
    init_source_git(&src2, "main");
    init_source_git(&b_own_src, "main");

    let (_, sh1) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "01-first", "path": src1.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    let sh1_id = sh1["id"].as_str().unwrap().to_string();
    let (_, sh2) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "02-second", "path": src2.to_str().unwrap(), "peers": [b_backend_id]})),
    )
    .await;
    let sh2_id = sh2["id"].as_str().unwrap().to_string();

    let (_, b_own_share) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "b-local-share", "path": b_own_src.to_str().unwrap()})),
    )
    .await;
    let b_own_share_id = b_own_share["id"].as_str().unwrap().to_string();

    let (_, rep1) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh1_id})),
    )
    .await;
    let rep1_id = rep1["id"].as_str().unwrap().to_string();
    let rep1_path = PathBuf::from(rep1["path"].as_str().unwrap());

    let (_, rep2) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh2_id})),
    )
    .await;
    let rep2_id = rep2["id"].as_str().unwrap().to_string();
    let rep2_path = PathBuf::from(rep2["path"].as_str().unwrap());
    let replicas_root = rep2_path.parent().unwrap().to_path_buf();

    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep1_id}/clone"),
            None
        )
        .await
        .0,
        200
    );
    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep2_id}/clone"),
            None
        )
        .await
        .0,
        200
    );

    // ---- 來源刪除了分支 feature-temp（切到 main 並重建使遠端不再有 feature-temp，或同世代撤下後 fetch --prune）----
    // 先在 src1 建 main 並刪除 feature-temp；同時模擬遠端已撤下 feature-temp，讓 B `fetch --prune` 清掉 origin/feature-temp。
    host_git(&src1, &["checkout", "-q", "-b", "main"]);
    host_git(&src1, &["branch", "-D", "feature-temp"]);
    let a_sh1_shadow = a
        .data_dir()
        .join("pool/shares")
        .join(&sh1_id)
        .join("shadow.git");
    // 先讓 B fetch 一次讓 A 發布 main，再從影子倉庫撤下舊的 feature-temp 引用並讓 B 再 fetch --prune 一次。
    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep1_id}/fetch"),
            None
        )
        .await
        .0,
        200
    );
    let _ = std::process::Command::new("git")
        .arg("--git-dir")
        .arg(&a_sh1_shadow)
        .args(["update-ref", "-d", "refs/heads/feature-temp"])
        .status();
    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep1_id}/fetch"),
            None
        )
        .await
        .0,
        200
    );
    // 確認 B 上 `refs/remotes/origin/feature-temp` 已被 `--prune` 清掉，而 B 仍停在 `feature-temp`。
    assert_eq!(
        host_git(&rep1_path, &["branch", "--show-current"]),
        "feature-temp"
    );
    assert!(
        !std::process::Command::new("git")
            .current_dir(&rep1_path)
            .args([
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/remotes/origin/feature-temp"
            ])
            .status()
            .unwrap()
            .success(),
        "origin/feature-temp 應已被 fetch --prune 清除"
    );

    // B 仍停在來源已刪除的 feature-temp：
    //        開會話前檢查回報 `source_switched`，推送回報 `branch_mismatch`（不會退化成 detached）。
    let (st_s_pruned, s_pruned) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep1_id, "agent": "shell", "args": ["-c", "exit 0"]})),
    )
    .await;
    assert_eq!(st_s_pruned, 201, "{s_pruned}");
    assert_eq!(
        s_pruned["poolPresync"],
        json!({
            "state": "source_switched",
            "branch": "feature-temp",
            "sourceBranch": "main",
        }),
        "{s_pruned}"
    );
    wait_session_exited(&client, &b, s_pruned["id"].as_str().unwrap()).await;

    fs::write(rep1_path.join("on-deleted.txt"), "x\n").unwrap();
    let (st_p_pruned, err_p_pruned) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/push"),
        None,
    )
    .await;
    assert_eq!(st_p_pruned, 409, "{err_p_pruned}");
    assert_eq!(err_p_pruned["code"], "branch_mismatch", "{err_p_pruned}");
    fs::remove_file(rep1_path.join("on-deleted.txt")).unwrap();

    // 使用者在 B 自建且未設定上游的分支 `my-custom`：開會話前不提示（無 poolPresync），推送回報 `detached`。
    host_git(&rep1_path, &["checkout", "-q", "-b", "my-custom"]);
    let (st_s_custom, s_custom) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep1_id, "agent": "shell", "args": ["-c", "exit 0"]})),
    )
    .await;
    assert_eq!(st_s_custom, 201, "{s_custom}");
    assert!(s_custom.get("poolPresync").is_none(), "{s_custom}");
    wait_session_exited(&client, &b, s_custom["id"].as_str().unwrap()).await;

    fs::write(rep1_path.join("on-custom.txt"), "y\n").unwrap();
    let (st_p_custom, err_p_custom) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/push"),
        None,
    )
    .await;
    assert_eq!(st_p_custom, 409, "{err_p_custom}");
    assert_eq!(err_p_custom["code"], "detached", "{err_p_custom}");
    fs::remove_file(rep1_path.join("on-custom.txt")).unwrap();

    // ---- rep2 在 old_moved 中斷待恢復，同時給 rep1 寫入損壞意圖＋一個 `.clone-keep` 暫存目錄，
    //               並給 B 自己的共享寫入中斷的 snapshot.json 驗證 A 端啟動恢復也照常完成 ----
    fs::write(src2.join("f.txt"), "s2-e2\n").unwrap();
    let (_, rb_sh2) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{sh2_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb_sh2["epoch"], 2);

    let h_crash = home.clone();
    b.restart_with(move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_ARCHIVE_CRASH_POINT", "old_moved")
            .env("HOME", &h_crash)
            .env("XDG_CONFIG_HOME", &h_crash)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let _ = client
        .post(b.api(&format!("/pool/replicas/{rep2_id}/clone")))
        .bearer_auth(&b.token)
        .send()
        .await;
    assert!(!rep2_path.exists(), "rep2 應停在 old_moved 斷點");

    // 注入 rep1 損壞的封存意圖（必定失敗）與一個未完成的 `.clone-unparsed-keep` 暫存目錄，
    // 以及 B 本地共享的殘留 snapshot.json 意圖。
    let rep1_intent = replicas_root.join(format!(".archive-{rep1_id}.json"));
    fs::write(&rep1_intent, b"{corrupt-json").unwrap();
    let keep_stage = replicas_root.join(".clone-unparsed-keep");
    fs::create_dir_all(&keep_stage).unwrap();
    let b_own_head = b_own_share["head"].as_str().unwrap().to_string();
    let b_own_shadow = b
        .data_dir()
        .join("pool/shares")
        .join(&b_own_share_id)
        .join("shadow.git");
    let b_own_tree_out = std::process::Command::new("git")
        .arg("--git-dir")
        .arg(&b_own_shadow)
        .args(["rev-parse", &format!("{b_own_head}^{{tree}}")])
        .output()
        .unwrap();
    let b_own_tree = String::from_utf8_lossy(&b_own_tree_out.stdout)
        .trim()
        .to_string();
    let b_share_snap_intent = b
        .data_dir()
        .join("pool/shares")
        .join(&b_own_share_id)
        .join("state/snapshot.json");
    fs::write(
        &b_share_snap_intent,
        json!({
            "share": b_own_share_id,
            "epoch": 1,
            "branch": "main",
            "versioned": true,
            "old": b_own_head,
            "new": b_own_head,
            "tree": b_own_tree,
            "at": 1000,
        })
        .to_string(),
    )
    .unwrap();

    // 正常重啟 B：不得因 rep1 恢復失敗而無法啟動！
    let h_boot = home.clone();
    b.restart_with(move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_boot)
            .env("XDG_CONFIG_HOME", &h_boot)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env_remove("TAP_CODE_POOL_ARCHIVE_CRASH_POINT");
    });

    // 1) 執行內核照常啟動服務，rep1 保留損壞意圖與 `.clone-unparsed-keep`，且 error 記錄失敗原因；
    //    主動觸發來源清單更新與一次檢查（不靠時間差），確認意圖檔還在時 error 不會被清除；移除意圖檔後檢查才清除。
    assert!(rep1_intent.is_file(), "失敗副本的意圖檔必須保留");
    assert!(
        keep_stage.is_dir(),
        "意圖無法解析時，同一次啟動不得清理任何 .clone-* 暫存目錄"
    );
    let (st_patch_sh1, _) = backend_call(
        &client,
        &a,
        Method::PATCH,
        &format!("/pool/shares/{sh1_id}"),
        Some(json!({"name": "01-first-refreshed"})),
    )
    .await;
    assert_eq!(st_patch_sh1, 200);
    let (st_f1, f1_json) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/fetch"),
        None,
    )
    .await;
    assert_eq!(st_f1, 200, "{f1_json}");
    assert_eq!(f1_json["name"], "01-first-refreshed", "{f1_json}");
    assert!(
        f1_json["error"]
            .as_str()
            .is_some_and(|e| e.contains("损坏")),
        "意圖檔仍在時，主動觸發清單更新後 error 仍須保留：{f1_json}"
    );
    let (st_reps, reps_val) = backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
    assert_eq!(st_reps, 200, "{reps_val}");
    let r1_json = reps_val["replicas"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == rep1_id)
        .unwrap();
    assert_eq!(r1_json["name"], "01-first-refreshed", "{r1_json}");
    assert!(
        r1_json["error"]
            .as_str()
            .is_some_and(|e| e.contains("损坏")),
        "失敗副本的 error 欄位必須記錄原因：{r1_json}"
    );

    // 2) 第二個副本 rep2 照常完成啟動恢復至 epoch 2；
    let r2_json = reps_val["replicas"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == rep2_id)
        .unwrap();
    assert_eq!(r2_json["state"], "ready", "{r2_json}");
    assert_eq!(r2_json["epoch"], 2, "{r2_json}");
    assert_eq!(
        fs::read_to_string(rep2_path.join("f.txt")).unwrap(),
        "s2-e2\n"
    );

    // 意圖檔清理完成後再次觸發檢查，error 才會清除。
    fs::remove_file(&rep1_intent).unwrap();
    let (st_f1_clear, f1_clear) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/fetch"),
        None,
    )
    .await;
    assert_eq!(st_f1_clear, 200, "{f1_clear}");
    assert_eq!(f1_clear["error"], Value::Null, "{f1_clear}");

    // 3) B 上的 A 端共享 recover::startup 也照常執行（清掉殘留 snapshot.json 並維持 active）。
    assert!(
        !b_share_snap_intent.exists(),
        "同一執行內核上的 A 端共享恢復必須照常執行"
    );
    let (st_b_shares, b_shares_val) =
        backend_call(&client, &b, Method::GET, "/pool/shares", None).await;
    assert_eq!(st_b_shares, 200, "{b_shares_val}");
    assert_eq!(b_shares_val["shares"][0]["state"], "active");
}

// =============================================================================
// 21. 來源加入 Git 與暫停原因：
//     - 直連與反向通道收到 `paused_no_git` 及未知 `paused_future` 時皆可解析、標為暫停、`sourceState` 與錯誤文案正確；舊版無 `syncState` 不輸出 `sourceState`
//     - 首次取得收到 `rebuilt` 時自動重新讀取清單並重試一次（最多一次）；既有副本不自動重試，走封存確認流程
//     - HTTP `branchFromSource`、`Local main -> Git main` 只更新標籤不提示切換、`Local main -> Git X` 經 `/switch` 與 `/pool/replicas/ensure`（`follow`）原地改名接續與執行中會話擋下
// =============================================================================

#[derive(Clone)]
struct Step3bSourceProxy {
    target_addr: String,
    http: reqwest::Client,
    /// 直連 `/check` 覆寫的 `syncState`（Some(Some(s)) 寫入該字串並省略 branch；Some(None) 模擬舊版無 syncState／branch）。
    direct_check_override: Arc<Mutex<Option<Option<String>>>>,
    /// 反向通道 `RpcResponse::Probe` 覆寫的 `syncState`。
    reverse_probe_override: Arc<Mutex<Option<String>>>,
    /// `upload-pack` 收到 `OPEN` 時依序觸發重建（回傳 `Frame::Error("rebuilt")` 並向真實 A 發送 `/rebuild`）的剩餘次數。
    rebuild_on_open_remaining: Arc<Mutex<(usize, String, String, Option<PathBuf>, Option<String>)>>,
    upload_pack_opens: Arc<Mutex<usize>>,
}

async fn step3b_proxy_ws(
    State(proxy): State<Step3bSourceProxy>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    let pq = uri
        .path_and_query()
        .map(|v| v.as_str().to_string())
        .unwrap_or_else(|| uri.path().to_string());
    let is_reverse = uri.path() == "/api/v1/pool/reverse-channel";
    let is_git = uri.path() == "/api/v1/pool/git";

    if is_git {
        *proxy.upload_pack_opens.lock().unwrap() += 1;
        let should_rebuild = {
            let mut cfg = proxy.rebuild_on_open_remaining.lock().unwrap();
            if cfg.0 > 0 {
                cfg.0 -= 1;
                Some((cfg.1.clone(), cfg.2.clone(), cfg.3.clone(), cfg.4.clone()))
            } else {
                None
            }
        };
        if let Some((a_token, share_id, maybe_src_dir, maybe_next_branch)) = should_rebuild {
            let http = proxy.http.clone();
            let addr = proxy.target_addr.clone();
            return ws
                .on_upgrade(move |mut socket| async move {
                    let Some(Ok(AxumWsMessage::Binary(open_bytes))) = socket.next().await else {
                        return;
                    };
                    if Frame::decode(&open_bytes).is_err() {
                        return;
                    }
                    if let (Some(dir), Some(br)) = (maybe_src_dir, maybe_next_branch) {
                        host_git(&dir, &["checkout", "-q", &br]);
                    }
                    let rb_url = format!("http://{addr}/api/v1/pool/shares/{share_id}/rebuild");
                    let res = http
                        .post(rb_url)
                        .bearer_auth(a_token)
                        .header("user-agent", "Tap-Code/test")
                        .send()
                        .await
                        .unwrap();
                    assert!(
                        res.status().is_success(),
                        "mock rebuild failed: {}",
                        res.status()
                    );
                    let err_frame =
                        Frame::error("rebuilt", "共享历史已重建，需要重新取得").encode();
                    let _ = socket.send(AxumWsMessage::Binary(err_frame.into())).await;
                    let _ = socket.close().await;
                })
                .into_response();
        }
    }

    let ws_url = format!("ws://{}{pq}", proxy.target_addr);
    let mut req = ws_url.into_client_request().unwrap();
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(
            key,
            "host"
                | "connection"
                | "upgrade"
                | "sec-websocket-key"
                | "sec-websocket-version"
                | "sec-websocket-extensions"
        ) {
            continue;
        }
        req.headers_mut().insert(name.clone(), val.clone());
    }
    let Ok((upstream, _)) = connect_async(req).await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let rev_override = Arc::clone(&proxy.reverse_probe_override);
    ws.on_upgrade(move |downstream| async move {
        let (mut down_tx, mut down_rx) = downstream.split();
        let (mut up_tx, mut up_rx) = upstream.split();
        let d2u = async move {
            while let Some(Ok(msg)) = down_rx.next().await {
                match msg {
                    AxumWsMessage::Binary(b) => {
                        let mut out_bytes = b.to_vec();
                        if is_reverse && out_bytes.len() > 4 && out_bytes[..4] == [0, 0, 0, 0] {
                            let ov = rev_override.lock().unwrap().clone();
                            if let Some(custom_state) = ov {
                                if let Ok(mut pkt) =
                                    serde_json::from_slice::<Value>(&out_bytes[4..])
                                {
                                    if pkt["type"] == "rpc_response"
                                        && pkt["result"]["Ok"]["kind"] == "probe"
                                    {
                                        if let Some(ok_obj) = pkt["result"]["Ok"].as_object_mut() {
                                            ok_obj.remove("branch");
                                            ok_obj.insert(
                                                "syncState".into(),
                                                Value::String(custom_state),
                                            );
                                        }
                                        let mut encoded = vec![0, 0, 0, 0];
                                        encoded
                                            .extend_from_slice(&serde_json::to_vec(&pkt).unwrap());
                                        out_bytes = encoded;
                                    }
                                }
                            }
                        }
                        if up_tx
                            .send(TungMessage::Binary(out_bytes.into()))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    AxumWsMessage::Ping(p) => {
                        if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Pong(p) => {
                        if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    AxumWsMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = up_tx.close().await;
        };
        let u2d = async move {
            while let Some(Ok(msg)) = up_rx.next().await {
                match msg {
                    TungMessage::Binary(b) => {
                        if down_tx.send(AxumWsMessage::Binary(b)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Ping(p) => {
                        if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Pong(p) => {
                        if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                            break;
                        }
                    }
                    TungMessage::Close(_) => break,
                    _ => {}
                }
            }
            let _ = down_tx.close().await;
        };
        let _ = tokio::join!(d2u, u2d);
    })
    .into_response()
}

async fn step3b_proxy_http(
    State(proxy): State<Step3bSourceProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    let path = req.uri().path().to_string();
    let query = req.uri().query().unwrap_or_default().to_string();
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    let method = req.method().clone();
    let body_bytes = axum::body::to_bytes(req.into_body(), 16 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let url = if query.is_empty() {
        format!("http://{}{path}", proxy.target_addr)
    } else {
        format!("http://{}{path}?{query}", proxy.target_addr)
    };
    let mut builder = proxy.http.request(method, url).body(body_bytes.to_vec());
    for (name, val) in &headers {
        if name.as_str() != "host" && name.as_str() != "content-length" {
            builder = builder.header(name, val);
        }
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = resp.status();
    let resp_headers = resp.headers().clone();
    let mut bytes = resp.bytes().await.unwrap_or_default().to_vec();
    if is_check && status.is_success() {
        let ov = proxy.direct_check_override.lock().unwrap().clone();
        if let Some(mode) = ov {
            if let Ok(mut val) = serde_json::from_slice::<Value>(&bytes) {
                if let Some(obj) = val.as_object_mut() {
                    match mode {
                        Some(custom_state) => {
                            obj.remove("branch");
                            obj.insert("syncState".into(), Value::String(custom_state));
                        }
                        None => {
                            obj.remove("branch");
                            obj.remove("versioned");
                            obj.remove("syncState");
                            obj.remove("branches");
                        }
                    }
                    bytes = serde_json::to_vec(&val).unwrap();
                }
            }
        }
    }
    let mut out = Response::new(Body::from(bytes));
    *out.status_mut() = status;
    for (name, val) in &resp_headers {
        if name.as_str() != "content-length" && name.as_str() != "transfer-encoding" {
            out.headers_mut().insert(name.clone(), val.clone());
        }
    }
    out
}

async fn spawn_step3b_proxy(target_url: &str) -> (String, Step3bSourceProxy) {
    let parsed = reqwest::Url::parse(target_url).unwrap();
    let target_addr = format!("{}:{}", parsed.host_str().unwrap(), parsed.port().unwrap());
    let state = Step3bSourceProxy {
        target_addr,
        http: reqwest::Client::builder().timeout(WAIT).build().unwrap(),
        direct_check_override: Arc::new(Mutex::new(None)),
        reverse_probe_override: Arc::new(Mutex::new(None)),
        rebuild_on_open_remaining: Arc::new(Mutex::new((
            0,
            String::new(),
            String::new(),
            None,
            None,
        ))),
        upload_pack_opens: Arc::new(Mutex::new(0)),
    };
    let app = Router::new()
        .route("/api/v1/pool/git", get(step3b_proxy_ws))
        .route("/api/v1/pool/reverse-channel", get(step3b_proxy_ws))
        .fallback(step3b_proxy_http)
        .with_state(state.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (format!("http://{addr}/"), state)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3b_direct_and_reverse_source_state_paused_no_git_and_unknown_future_values() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();

    // ---- (A) 直連來源：測試舊版無 syncState（不輸出 sourceState）、paused_no_git 與未知 paused_future ----
    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_FETCH_INTERVAL_SECS", "1")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let (proxy_a_url, proxy_a) = spawn_step3b_proxy(&a.url()).await;
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &proxy_a_url).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_bid = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    let src_a = root.path().join("direct-state-src");
    fs::create_dir_all(&src_a).unwrap();
    fs::write(src_a.join("a.txt"), "v1\n").unwrap();
    init_source_git(&src_a, "feature-1");
    let (_, sh_a) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "direct-src", "path": src_a.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh_a_id = sh_a["id"].as_str().unwrap().to_string();

    // 舊版來源沒有 syncState 時，剛建立且經舊版 `/check` 取得的副本不輸出 sourceState。
    *proxy_a.direct_check_override.lock().unwrap() = Some(None);
    let (_, rep_legacy) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh_a_id})),
    )
    .await;
    let rep_id = rep_legacy["id"].as_str().unwrap().to_string();
    assert!(
        rep_legacy.get("sourceState").is_none(),
        "尚未觀測到 syncState 時不得輸出 sourceState：{rep_legacy}"
    );
    *proxy_a.direct_check_override.lock().unwrap() = None;

    let (st_cl, cl_val) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_cl, 200, "{cl_val}");
    assert_eq!(cl_val["sourcePaused"], false, "{cl_val}");
    assert_eq!(cl_val["sourceState"], "active", "{cl_val}");

    // 直連回 paused_no_git：能解析、標為暫停、sourceState 為 "paused_no_git"，switch/update 回「未找到原 Git 仓库」。
    *proxy_a.direct_check_override.lock().unwrap() = Some(Some("paused_no_git".into()));
    let (st_sw1, err_sw1) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/switch"),
        Some(json!({"branch": "feature-1"})),
    )
    .await;
    assert_eq!(st_sw1, 409, "{err_sw1}");
    assert_eq!(err_sw1["code"], "paused", "{err_sw1}");
    assert!(
        err_sw1["error"]
            .as_str()
            .unwrap()
            .contains("未找到原 Git 仓库，已暂停同步"),
        "{err_sw1}"
    );
    let (_, list_ng) = backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
    let row_ng = &list_ng["replicas"][0];
    assert_eq!(row_ng["sourcePaused"], true, "{row_ng}");
    assert_eq!(row_ng["sourceState"], "paused_no_git", "{row_ng}");
    assert_eq!(
        row_ng["sourceBranch"], "feature-1",
        "暫停時保留上次分支：{row_ng}"
    );

    // 直連回不存在的未知值 paused_future：能解析、標為暫停、sourceState 為 "paused_other"，錯誤為通用「已暂停同步」。
    *proxy_a.direct_check_override.lock().unwrap() = Some(Some("paused_future".into()));
    let (st_sw2, err_sw2) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_id}/switch"),
        Some(json!({"branch": "feature-1"})),
    )
    .await;
    assert_eq!(st_sw2, 409, "{err_sw2}");
    assert_eq!(err_sw2["code"], "paused", "{err_sw2}");
    assert!(
        err_sw2["error"].as_str().unwrap().ends_with("」已暂停同步")
            && !err_sw2["error"]
                .as_str()
                .unwrap()
                .contains("不在任何分支上"),
        "{err_sw2}"
    );
    let (_, list_fut) = backend_call(&client, &b, Method::GET, "/pool/replicas", None).await;
    let row_fut = &list_fut["replicas"][0];
    assert_eq!(row_fut["sourcePaused"], true, "{row_fut}");
    assert_eq!(row_fut["sourceState"], "paused_other", "{row_fut}");

    // ---- (B) 反向通道來源：透過 B 前置 WS 代理在 RpcResponse::Probe 注入 paused_no_git 與 paused_future ----
    let h_ra = home.clone();
    let ra = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_ra)
            .env("XDG_CONFIG_HOME", &h_ra)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_rb = home.clone();
    let rb = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_POOL_FETCH_INTERVAL_SECS", "1")
            .env("HOME", &h_rb)
            .env("XDG_CONFIG_HOME", &h_rb)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let (proxy_rb_url, proxy_rb) = spawn_step3b_proxy(&rb.url()).await;
    let (_, rb_info) = backend_call(&client, &rb, Method::GET, "/info", None).await;
    let rb_bid = rb_info["backendId"].as_str().unwrap().to_string();

    let (st_add_rb, rb_on_ra) = backend_call(
        &client,
        &ra,
        Method::POST,
        "/servers",
        Some(json!({"name": "rev-b", "url": proxy_rb_url, "token": rb.token})),
    )
    .await;
    assert_eq!(st_add_rb, 200, "{rb_on_ra}");
    let rb_srv_id = rb_on_ra["id"].as_str().unwrap().to_string();

    let rev_src = root.path().join("rev-state-src");
    fs::create_dir_all(&rev_src).unwrap();
    fs::write(rev_src.join("r.txt"), "rev1\n").unwrap();
    init_source_git(&rev_src, "rev-main");
    let (_, rev_proj) = backend_call(
        &client,
        &ra,
        Method::POST,
        "/projects",
        Some(json!({"name": "rev-src", "path": rev_src.to_str().unwrap()})),
    )
    .await;
    let (_, rev_sh) = backend_call(
        &client,
        &ra,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "rev-src", "path": rev_src.to_str().unwrap(), "peers": [rb_bid]})),
    )
    .await;
    assert!(rev_sh["id"].is_string(), "{rev_sh}");

    let (st_ex, ex_val) = backend_call(
        &client,
        &ra,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "rev-state-init",
            "projectId": rev_proj["id"],
            "serverId": rb_srv_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ex, 201, "{ex_val}");
    let rev_rep_id = ex_val["replicaId"].as_str().unwrap().to_string();
    wait_session_exited(&client, &rb, ex_val["session"]["id"].as_str().unwrap()).await;

    // 反向通道回 paused_no_git：整個控制訊息正常解析、通道不斷線、副本記為 paused_no_git。
    *proxy_rb.reverse_probe_override.lock().unwrap() = Some("paused_no_git".into());
    let (st_rsw1, err_rsw1) = backend_call(
        &client,
        &rb,
        Method::POST,
        &format!("/pool/replicas/{rev_rep_id}/switch"),
        Some(json!({"branch": "rev-main"})),
    )
    .await;
    assert_eq!(st_rsw1, 409, "{err_rsw1}");
    assert_eq!(err_rsw1["code"], "paused", "{err_rsw1}");
    assert!(
        err_rsw1["error"]
            .as_str()
            .unwrap()
            .contains("未找到原 Git 仓库，已暂停同步"),
        "{err_rsw1}"
    );
    let (_, rlist1) = backend_call(&client, &rb, Method::GET, "/pool/replicas", None).await;
    assert_eq!(rlist1["replicas"][0]["sourcePaused"], true);
    assert_eq!(rlist1["replicas"][0]["sourceState"], "paused_no_git");

    // 反向通道回未知值 paused_future：同樣不斷線、解析為 paused_other。
    *proxy_rb.reverse_probe_override.lock().unwrap() = Some("paused_future".into());
    let (st_rsw2, err_rsw2) = backend_call(
        &client,
        &rb,
        Method::POST,
        &format!("/pool/replicas/{rev_rep_id}/switch"),
        Some(json!({"branch": "rev-main"})),
    )
    .await;
    assert_eq!(st_rsw2, 409, "{err_rsw2}");
    assert_eq!(err_rsw2["code"], "paused", "{err_rsw2}");
    let (_, rlist2) = backend_call(&client, &rb, Method::GET, "/pool/replicas", None).await;
    assert_eq!(rlist2["replicas"][0]["sourcePaused"], true);
    assert_eq!(rlist2["replicas"][0]["sourceState"], "paused_other");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3b_first_obtain_auto_retries_once_on_rebuilt_and_existing_replica_uses_archive_confirm(
) {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();

    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let (proxy_url, proxy) = spawn_step3b_proxy(&a.url()).await;
    let (a_on_b, _, _) = pair_at(&client, &b, &a, &proxy_url).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_bid = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    // 1. 首次取得（尚未取得本地副本）：第一次 OPEN 觸發 A 升級重建（epoch 1 -> 2、分支 main -> feature-up）並回 rebuilt，
    //    B 自動重讀清單並重試一次成功，不需使用者再按。
    let src1 = root.path().join("auto-retry-1");
    fs::create_dir_all(&src1).unwrap();
    fs::write(src1.join("hello.txt"), "e1\n").unwrap();
    init_source_git(&src1, "main");
    host_git(&src1, &["checkout", "-q", "-b", "feature-up"]);
    fs::write(src1.join("hello.txt"), "upgraded-on-feature\n").unwrap();
    host_git(&src1, &["commit", "-q", "-am", "feature commit"]);
    host_git(&src1, &["checkout", "-q", "main"]);

    let (_, sh1) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "up-1", "path": src1.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh1_id = sh1["id"].as_str().unwrap().to_string();
    let (_, rep1) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh1_id})),
    )
    .await;
    let rep1_id = rep1["id"].as_str().unwrap().to_string();
    let rep1_path = PathBuf::from(rep1["path"].as_str().unwrap());

    *proxy.upload_pack_opens.lock().unwrap() = 0;
    *proxy.rebuild_on_open_remaining.lock().unwrap() = (
        1,
        a.token.clone(),
        sh1_id.clone(),
        Some(src1.clone()),
        Some("feature-up".into()),
    );
    let (st_c1, c1_val) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/clone"),
        None,
    )
    .await;
    assert_eq!(
        st_c1, 200,
        "首次取得遇 rebuilt 應自動重試一次並成功：{c1_val}"
    );
    assert_eq!(*proxy.upload_pack_opens.lock().unwrap(), 2);
    assert_eq!(c1_val["epoch"], 2, "{c1_val}");
    assert_eq!(c1_val["branch"], "feature-up", "{c1_val}");
    assert_eq!(
        fs::read_to_string(rep1_path.join("hello.txt")).unwrap(),
        "upgraded-on-feature\n"
    );

    // 2. 已有舊副本（且有本地未提交檔）：來源再次重建後，不自動略過封存流程，必須回 409 archive_confirmation_required。
    fs::write(rep1_path.join("dirty.txt"), "keep-me\n").unwrap();
    let (_, rb_again) = backend_call(
        &client,
        &a,
        Method::POST,
        &format!("/pool/shares/{sh1_id}/rebuild"),
        None,
    )
    .await;
    assert_eq!(rb_again["epoch"], 3);
    let (st_existing, err_existing) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep1_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_existing, 409, "{err_existing}");
    assert_eq!(
        err_existing["code"], "archive_confirmation_required",
        "{err_existing}"
    );

    // 3. 首次取得但連續兩次都收到 rebuilt：最多重試一次，第二次仍為 rebuilt 時照實回報 409 rebuilt。
    let src2 = root.path().join("auto-retry-2");
    fs::create_dir_all(&src2).unwrap();
    fs::write(src2.join("hello.txt"), "two-rebuilds\n").unwrap();
    init_source_git(&src2, "main");
    let (_, sh2) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "up-2", "path": src2.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh2_id = sh2["id"].as_str().unwrap().to_string();
    let (_, rep2) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh2_id})),
    )
    .await;
    let rep2_id = rep2["id"].as_str().unwrap().to_string();

    *proxy.upload_pack_opens.lock().unwrap() = 0;
    *proxy.rebuild_on_open_remaining.lock().unwrap() =
        (2, a.token.clone(), sh2_id.clone(), None, None);
    let (st_c2, err_c2) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep2_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_c2, 409, "{err_c2}");
    assert_eq!(err_c2["code"], "rebuilt", "{err_c2}");
    assert_eq!(
        *proxy.upload_pack_opens.lock().unwrap(),
        2,
        "最多重試一次（共兩次 OPEN）"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn step3b_http_branch_from_source_versioned_update_and_rename_adopt_via_switch_and_ensure() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();

    let h_a = home.clone();
    let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_a)
            .env("XDG_CONFIG_HOME", &h_a)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    let h_b = home.clone();
    let b = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &h_b)
            .env("XDG_CONFIG_HOME", &h_b)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });

    let (a_on_b, _, _) = pair_at(&client, &b, &a, &a.url()).await;
    let _ = settled(&client, &b, &a_on_b).await;
    let (_, b_info) = backend_call(&client, &b, Method::GET, "/info", None).await;
    let b_bid = b_info["backendId"].as_str().unwrap().to_string();
    let _ = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{a_on_b}/available"),
        None,
    )
    .await;

    // 1. A 建立未使用 Git 的本地資料夾共享（`branch: "main", versioned: false`），B 取得副本。
    let src_same = root.path().join("local-to-git-main");
    fs::create_dir_all(&src_same).unwrap();
    fs::write(src_same.join("note.txt"), "local-1\n").unwrap();
    let (_, sh_same) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "same-main", "path": src_same.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh_same_id = sh_same["id"].as_str().unwrap().to_string();
    let (_, rep_same) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh_same_id})),
    )
    .await;
    let rep_same_id = rep_same["id"].as_str().unwrap().to_string();
    let (st_cl_same, cl_same) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_same_id}/clone"),
        None,
    )
    .await;
    assert_eq!(st_cl_same, 200, "{cl_same}");
    assert_eq!(cl_same["branch"], "main");
    assert_eq!(cl_same["sourceBranch"], "main");
    assert_eq!(cl_same["sourceVersioned"], false);
    assert_eq!(cl_same["branchFromSource"], true);

    // 第 5 項：本地 main 加入 Git 而分支也是 main：只更新 sourceVersioned=true，開會話不回 source_switched。
    init_source_git(&src_same, "main");
    let (st_s_same, s_same) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep_same_id, "agent": "shell", "args": ["-c", "exit 0"]})),
    )
    .await;
    assert_eq!(st_s_same, 201, "{s_same}");
    assert_ne!(
        s_same["poolPresync"]["state"], "source_switched",
        "本地 main 原地加入 Git main 時不得提示切換分支：{s_same}"
    );
    wait_session_exited(&client, &b, s_same["id"].as_str().unwrap()).await;
    let (_, list_same) = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/replicas?id={rep_same_id}"),
        None,
    )
    .await;
    assert_eq!(list_same["replicas"][0]["sourceVersioned"], true);
    assert_eq!(list_same["replicas"][0]["branchFromSource"], true);

    // 2. 第 1、3 項 HTTP 端到端（`/switch` 由 A 真的加入 Git；`/pool/execute` follow 則佈置 A 的影子倉庫，撤下 main 並以本地 tip 為父發布新分支）：
    let (st_b_on_a, b_on_a) = backend_call(
        &client,
        &a,
        Method::POST,
        "/servers",
        Some(json!({"name": "exec-b", "url": b.url(), "token": b.token})),
    )
    .await;
    assert_eq!(st_b_on_a, 200, "{b_on_a}");
    let b_srv_id = b_on_a["id"].as_str().unwrap().to_string();

    let arrange_adopted_shadow = |share_dir: &Path, share_id: &str, new_branch: &str| {
        let shadow_git = a
            .data_dir()
            .join("pool/shares")
            .join(share_id)
            .join("shadow.git");
        let l_tip_out = std::process::Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args(["rev-parse", "refs/heads/main"])
            .output()
            .unwrap();
        let l_tip = String::from_utf8_lossy(&l_tip_out.stdout)
            .trim()
            .to_string();
        init_source_git(share_dir, new_branch);
        // 在影子倉庫以 L 為父建立新提交並發布到 refs/heads/<new_branch>，再撤下公開的 refs/heads/main。
        let tree_out = std::process::Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args(["rev-parse", &format!("{l_tip}^{{tree}}")])
            .output()
            .unwrap();
        let tree_oid = String::from_utf8_lossy(&tree_out.stdout).trim().to_string();
        let commit_out = std::process::Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args([
                "-c",
                "user.name=Adopt",
                "-c",
                "user.email=adopt@test.invalid",
            ])
            .args(["commit-tree", &tree_oid, "-p", &l_tip, "-m", "adopt"])
            .output()
            .unwrap();
        let adopt_tip = String::from_utf8_lossy(&commit_out.stdout)
            .trim()
            .to_string();
        assert!(std::process::Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args([
                "update-ref",
                &format!("refs/heads/{new_branch}"),
                &adopt_tip
            ])
            .status()
            .unwrap()
            .success());
        assert!(std::process::Command::new("git")
            .arg("--git-dir")
            .arg(&shadow_git)
            .args(["update-ref", "-d", "refs/heads/main"])
            .status()
            .unwrap()
            .success());
        let src_head = host_git(share_dir, &["rev-parse", "HEAD"]);
        let conn = rusqlite::Connection::open(a.data_dir().join("tap-code.sqlite3")).unwrap();
        conn.execute(
            "UPDATE pool_shares SET branch=?2, versioned=1, head=?3, applied_commit=?3 WHERE id=?1",
            rusqlite::params![share_id, new_branch, adopt_tip],
        )
        .unwrap();
        conn.execute(
            "DELETE FROM pool_share_branches WHERE share_id=?1 AND branch='main'",
            rusqlite::params![share_id],
        )
        .unwrap();
        conn.execute(
            "INSERT OR REPLACE INTO pool_share_branches (share_id, epoch, branch, tip, source_head, snapshot_at)
             VALUES (?1, 1, ?2, ?3, ?4, 2000)",
            rusqlite::params![share_id, new_branch, adopt_tip, src_head],
        )
        .unwrap();
        adopt_tip
    };

    // 2a. B 直連 `POST /pool/replicas/{id}/switch`：撤下 main 後 GET /pool/replicas 回 branchFromSource=true；
    //     有執行中會話時回 409 busy_session；會話結束後帶髒檔與未推送提交原地改名為 master。
    let src_sw = root.path().join("adopt-switch");
    fs::create_dir_all(&src_sw).unwrap();
    fs::write(src_sw.join("app.txt"), "init\n").unwrap();
    let (_, sh_sw) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "adopt-sw", "path": src_sw.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh_sw_id = sh_sw["id"].as_str().unwrap().to_string();
    let (_, rep_sw) = backend_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        Some(json!({"serverId": a_on_b, "folderId": sh_sw_id})),
    )
    .await;
    let rep_sw_id = rep_sw["id"].as_str().unwrap().to_string();
    let rep_sw_path = PathBuf::from(rep_sw["path"].as_str().unwrap());
    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep_sw_id}/clone"),
            None
        )
        .await
        .0,
        200
    );

    // 內容沒變就加入 Git：A 直接沿用原本的提交，B 之後的本地提交不會變成分叉。
    init_source_git(&src_sw, "master");
    // 先 fetch 一次讓 B prune 掉 origin/main，驗證停在本地 main 的副本 branchFromSource 仍為 true！
    assert_eq!(
        backend_call(
            &client,
            &b,
            Method::POST,
            &format!("/pool/replicas/{rep_sw_id}/fetch"),
            None
        )
        .await
        .0,
        200
    );
    let (_, list_sw_before) = backend_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/replicas?id={rep_sw_id}"),
        None,
    )
    .await;
    assert_eq!(list_sw_before["replicas"][0]["branch"], "main");
    assert_eq!(list_sw_before["replicas"][0]["sourceBranch"], "master");
    let sw_base = host_git(&rep_sw_path, &["rev-parse", "HEAD"]);
    assert_eq!(
        host_git(&rep_sw_path, &["rev-parse", "refs/remotes/origin/master"]),
        sw_base,
        "內容沒變時不新增提交"
    );
    assert_eq!(list_sw_before["replicas"][0]["local"], Value::Null);
    assert_eq!(
        list_sw_before["replicas"][0]["branchFromSource"], true,
        "A 撤下 main 後，停在本地 main 的副本 branchFromSource 必須為 true"
    );

    // 放入本地提交、暫存檔與未追蹤檔，並開一個執行中的會話確認擋下改名。
    fs::write(rep_sw_path.join("local_commit.txt"), "lc\n").unwrap();
    host_git(&rep_sw_path, &["add", "local_commit.txt"]);
    host_git(&rep_sw_path, &["commit", "-q", "-m", "b commit"]);
    let b_commit_oid = host_git(&rep_sw_path, &["rev-parse", "HEAD"]);
    fs::write(rep_sw_path.join("staged_sw.txt"), "st\n").unwrap();
    host_git(&rep_sw_path, &["add", "staged_sw.txt"]);
    fs::write(rep_sw_path.join("untracked_sw.txt"), "ut\n").unwrap();

    let (st_busy_sess, busy_sess) = backend_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"replicaId": rep_sw_id, "agent": "shell", "args": ["-c", "sleep 30"]})),
    )
    .await;
    assert_eq!(st_busy_sess, 201, "{busy_sess}");
    let busy_sid = busy_sess["id"].as_str().unwrap().to_string();

    let (st_blocked, err_blocked) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_sw_id}/switch"),
        Some(json!({"branch": "master"})),
    )
    .await;
    assert_eq!(st_blocked, 409, "{err_blocked}");
    assert_eq!(err_blocked["code"], "busy_session", "{err_blocked}");
    assert_eq!(
        host_git(&rep_sw_path, &["branch", "--show-current"]),
        "main"
    );
    stop_backend_session(&client, &b, &busy_sid).await;

    let (st_adopted, res_adopted) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_sw_id}/switch"),
        Some(json!({"branch": "master"})),
    )
    .await;
    assert_eq!(st_adopted, 200, "{res_adopted}");
    assert_eq!(res_adopted["result"], "switched", "{res_adopted}");
    assert_eq!(res_adopted["note"], "ahead", "{res_adopted}");
    assert_eq!(res_adopted["replica"]["branch"], "master");
    assert_eq!(res_adopted["replica"]["branchFromSource"], true);
    assert_eq!(host_git(&rep_sw_path, &["rev-parse", "HEAD"]), b_commit_oid);
    assert_eq!(
        fs::read_to_string(rep_sw_path.join("staged_sw.txt")).unwrap(),
        "st\n"
    );
    assert_eq!(
        fs::read_to_string(rep_sw_path.join("untracked_sw.txt")).unwrap(),
        "ut\n"
    );

    // 改名之後不必合併，直接推送成功；A 的 `.git` 歷史不變。
    let source_git =
        |dir: &Path| ["HEAD", "--all"].map(|rev| host_git(dir, &["log", "--format=%H %D", rev]));
    let git_before = source_git(&src_sw);
    let (st_push_sw, push_sw) = backend_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_sw_id}/push"),
        None,
    )
    .await;
    assert_eq!(st_push_sw, 200, "{push_sw}");
    assert_eq!(push_sw["push"]["state"], "synced", "{push_sw}");
    assert_eq!(
        fs::read_to_string(src_sw.join("local_commit.txt")).unwrap(),
        "lc\n"
    );
    assert_eq!(source_git(&src_sw), git_before);

    // 2b. A 端經 `POST /pool/execute` 選 `follow`（「切换到 feature/adopt」）：在同一個工作樹把 B 的本地 main 改名並保留未追蹤檔。
    let src_ex = root.path().join("adopt-exec");
    fs::create_dir_all(&src_ex).unwrap();
    fs::write(src_ex.join("run.txt"), "v1\n").unwrap();
    let (_, proj_ex) = backend_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        Some(json!({"name": "adopt-ex", "path": src_ex.to_str().unwrap()})),
    )
    .await;
    let (_, sh_ex) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "adopt-ex", "path": src_ex.to_str().unwrap(), "peers": [b_bid]})),
    )
    .await;
    let sh_ex_id = sh_ex["id"].as_str().unwrap().to_string();

    let (st_ex1, res_ex1) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "adopt-exec-1",
            "projectId": proj_ex["id"],
            "serverId": b_srv_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ex1, 201, "{res_ex1}");
    let rep_ex_path = PathBuf::from(res_ex1["replica"]["path"].as_str().unwrap());
    wait_session_exited(&client, &b, res_ex1["session"]["id"].as_str().unwrap()).await;

    fs::write(rep_ex_path.join("b_draft.txt"), "keep-across-follow\n").unwrap();
    let adopt_ex_tip = arrange_adopted_shadow(&src_ex, &sh_ex_id, "feature/adopt");

    // 沒帶 branchChoice 先回 409 branch_choice（因 branch_from_source 為 true）。
    let (st_ask, err_ask) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "adopt-exec-2",
            "projectId": proj_ex["id"],
            "serverId": b_srv_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ask, 409, "{err_ask}");
    assert_eq!(err_ask["code"], "branch_choice", "{err_ask}");
    assert_eq!(err_ask["branches"]["replica"], "main");
    assert_eq!(err_ask["branches"]["source"], "feature/adopt");

    // 帶 `follow` 重送：不因未追蹤檔拒絕，原地把 main 改名為 feature/adopt 並快進到 adopt_ex_tip，啟動新會話。
    let (st_follow, res_follow) = backend_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "adopt-exec-2",
            "projectId": proj_ex["id"],
            "serverId": b_srv_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
            "branchChoice": {"mode": "follow", "branch": "feature/adopt"},
        })),
    )
    .await;
    assert_eq!(st_follow, 201, "{res_follow}");
    assert_eq!(res_follow["replica"]["branch"], "feature/adopt");
    assert_eq!(
        host_git(&rep_ex_path, &["branch", "--show-current"]),
        "feature/adopt"
    );
    assert_eq!(host_git(&rep_ex_path, &["rev-parse", "HEAD"]), adopt_ex_tip);
    assert_eq!(
        fs::read_to_string(rep_ex_path.join("b_draft.txt")).unwrap(),
        "keep-across-follow\n"
    );
    wait_session_exited(&client, &b, res_follow["session"]["id"].as_str().unwrap()).await;
}
