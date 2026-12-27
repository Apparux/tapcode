//! 副本的一鍵更新、一鍵推送與背景檢查：兩台隔離的 Core、真的 Git，只用本測試建立的目錄與憑據。
use crate::{
    pool_read::Lab,
    pool_receive::{paths, source},
    pool_replicas::Copy,
};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    sync::{
        atomic::{AtomicUsize, Ordering::SeqCst},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    time::Instant,
};

/// 用戶端照這兩個鍵判斷後端的版本：`local` 讀不到時是 null 而不省略，`sourceChanged` 一律是布林值。
fn keys(row: &Value) {
    let object = row.as_object().expect("副本应是对象");
    assert!(object.contains_key("local"), "缺少 local：{row}");
    assert!(
        row["local"].is_null() || row["local"].is_object(),
        "local 格式有误：{row}"
    );
    assert!(
        row["sourceChanged"].is_boolean(),
        "sourceChanged 不是布尔值：{row}"
    );
}

fn local(dirty: u64, ahead: u64, behind: u64) -> Value {
    json!({"dirty":dirty,"ahead":ahead,"behind":behind,"canFastForward":behind > 0 && ahead == 0,"unrelated":false})
}

async fn row(c: &Copy) -> Value {
    let (status, list) = c.lab.b_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(status, 200, "{list}");
    let row = list["replicas"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == c.id)
        .unwrap()
        .clone();
    keys(&row);
    row
}

async fn wait_row(c: &Copy, label: &str, pred: impl Fn(&Value) -> bool) -> Value {
    let limit = Instant::now() + Duration::from_secs(30);
    loop {
        let row = row(c).await;
        if pred(&row) {
            return row;
        }
        assert!(Instant::now() < limit, "等待超时：{label}：{row}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// A 影子倉庫 main 的提交數：快照有變化才會多一個。
async fn commits(lab: &Lab) -> u64 {
    lab.git(&paths(lab).shadow_git, &["rev-list", "--count", "main"])
        .await
        .trim()
        .parse()
        .unwrap()
}

async fn update(c: &Copy) -> (u16, Value) {
    c.lab
        .b_call(Method::POST, &c.route("/update"), Some(json!({})))
        .await
}

async fn push(c: &Copy, body: Option<Value>) -> (u16, Value) {
    c.lab.b_call(Method::POST, &c.route("/push"), body).await
}

async fn show(c: &Copy, rev: &str) -> String {
    c.lab.git(&c.path, &["show", rev]).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replica_rows_always_carry_local_and_source_changed() {
    let c = Copy::added().await;
    // 尚未取得：local 是 null，不省略。
    let first = row(&c).await;
    assert_eq!(first["local"], Value::Null, "{first}");
    assert_eq!(first["sourceChanged"], false);
    let (_, again) = c
        .lab
        .b_call(
            Method::POST,
            "/pool/replicas",
            Some(json!({"serverId":c.lab.server,"folderId":c.lab.share})),
        )
        .await;
    keys(&again);
    let cloned = c.clone().await;
    keys(&cloned);
    assert_eq!(cloned["local"], local(0, 0, 0));
    let (status, fetched) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(status, 200, "{fetched}");
    keys(&fetched);
    // 不在分支上：讀不到相對來源的狀態，仍是 null。
    c.lab
        .git(&c.path, &["checkout", "-q", "--detach", "HEAD"])
        .await;
    let detached = row(&c).await;
    assert_eq!(detached["local"], Value::Null, "{detached}");
    let (status, error) = update(&c).await;
    assert_eq!(status, 409, "{error}");
    assert_eq!(error["code"], "detached");
    let (status, error) = push(&c, None).await;
    assert_eq!(status, 409, "{error}");
    assert_eq!(error["code"], "detached");
    c.lab.git(&c.path, &["checkout", "-q", "main"]).await;
    assert_eq!(row(&c).await["local"], local(0, 0, 0));
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn update_fast_forwards_and_never_overwrites_local_work() {
    let c = Copy::added().await;
    c.clone().await;
    let (status, same) = update(&c).await;
    assert_eq!(status, 200, "{same}");
    assert_eq!(same["result"], "up_to_date");
    assert_eq!(same["files"], 0);
    keys(&same["replica"]);

    fs::write(source(&c.lab).join("hello.txt"), "v2\n").unwrap();
    fs::write(source(&c.lab).join("new.txt"), "added on A\n").unwrap();
    let (status, updated) = update(&c).await;
    assert_eq!(status, 200, "{updated}");
    assert_eq!(updated["result"], "updated");
    assert_eq!(updated["files"], 2);
    keys(&updated["replica"]);
    assert_eq!(updated["replica"]["local"], local(0, 0, 0));
    assert_eq!(updated["replica"]["hasUpdate"], false);
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v2\n");
    assert_eq!(fs::read(c.path.join("new.txt")).unwrap(), b"added on A\n");

    // local 的數字：未追蹤的檔逐一算，被忽略的不算；fetch 之後落後一個提交、可以快進。
    // Core 取得副本時不用範本，`.git/info/` 不一定存在。
    fs::create_dir_all(c.path.join(".git/info")).unwrap();
    fs::write(c.path.join(".git/info/exclude"), "*.log\n").unwrap();
    fs::create_dir(c.path.join("scratch")).unwrap();
    fs::write(c.path.join("scratch/a.txt"), "a").unwrap();
    fs::write(c.path.join("scratch/b.txt"), "b").unwrap();
    fs::write(c.path.join("debug.log"), "ignored").unwrap();
    assert_eq!(row(&c).await["local"], local(2, 0, 0));
    fs::write(source(&c.lab).join("hello.txt"), "v3\n").unwrap();
    let (status, fetched) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(status, 200, "{fetched}");
    assert_eq!(fetched["local"], local(2, 0, 1));
    assert_eq!(fetched["local"]["canFastForward"], true);
    assert_eq!(fetched["hasUpdate"], true);

    // 本地未提交的改動與更新重疊：拒絕，本地的檔一個字都不變。
    fs::write(c.path.join("hello.txt"), "edited on B\n").unwrap();
    let (status, dirty) = update(&c).await;
    assert_eq!(status, 409, "{dirty}");
    assert_eq!(dirty["code"], "dirty");
    assert_eq!(
        fs::read(c.path.join("hello.txt")).unwrap(),
        b"edited on B\n"
    );
    assert_eq!(row(&c).await["local"], local(3, 0, 1));

    // 不重疊的未提交改動（未追蹤、被忽略的檔）不影響快進。
    c.lab
        .git(&c.path, &["checkout", "-q", "--", "hello.txt"])
        .await;
    let (status, updated) = update(&c).await;
    assert_eq!(status, 200, "{updated}");
    assert_eq!(updated["result"], "updated");
    assert_eq!(updated["files"], 1);
    assert_eq!(updated["replica"]["local"], local(2, 0, 0));
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v3\n");
    assert_eq!(fs::read(c.path.join("scratch/a.txt")).unwrap(), b"a");
    assert_eq!(fs::read(c.path.join("debug.log")).unwrap(), b"ignored");

    // 本地有尚未推送的提交、來源也有新版本：不能快進，本地的提交保留。
    c.change("b-only.txt", "committed on B").await;
    let mine = c.lab.git(&c.path, &["rev-parse", "HEAD"]).await;
    fs::write(source(&c.lab).join("hello.txt"), "v4\n").unwrap();
    let (status, diverged) = update(&c).await;
    assert_eq!(status, 409, "{diverged}");
    assert_eq!(diverged["code"], "diverged");
    assert_eq!(c.lab.git(&c.path, &["rev-parse", "HEAD"]).await, mine);
    // `c.change` 以 `git add -A` 提交，未追蹤的檔一併進了這個提交，只剩被忽略的檔。
    assert_eq!(row(&c).await["local"], local(0, 1, 1));
    assert_eq!(show(&c, "origin/main:hello.txt").await, "v4\n");
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_commits_local_work_and_returns_the_source_result() {
    let c = Copy::added().await;
    c.clone().await;
    let (status, nothing) = push(&c, None).await;
    assert_eq!(status, 409, "{nothing}");
    assert_eq!(nothing["code"], "nothing");
    let (status, invalid) = push(&c, Some(json!("not an object"))).await;
    assert_eq!(status, 400, "{invalid}");
    assert_eq!(invalid["code"], "invalid_request");
    let (status, invalid) = push(&c, Some(json!({"message":"bad\u{7}text"}))).await;
    assert_eq!(status, 400, "{invalid}");

    // 未提交的改動：先 `git add -A` 再提交，副本沒有提交者時只對這次提交帶上本機名稱與 backendId。
    fs::write(c.path.join("hello.txt"), "edited on B\n").unwrap();
    fs::write(c.path.join("from-b.txt"), "new on B\n").unwrap();
    let (status, pushed) = push(&c, None).await;
    assert_eq!(status, 200, "{pushed}");
    assert_eq!(pushed["committed"], true);
    assert_eq!(pushed["push"]["state"], "synced", "{pushed}");
    keys(&pushed["replica"]);
    assert_eq!(pushed["replica"]["local"], local(0, 0, 0));
    assert_eq!(
        fs::read(source(&c.lab).join("from-b.txt")).unwrap(),
        b"new on B\n"
    );
    assert_eq!(
        fs::read(source(&c.lab).join("hello.txt")).unwrap(),
        b"edited on B\n"
    );
    let log = c
        .lab
        .git(&c.path, &["log", "-1", "--format=%an%n%ae%n%s"])
        .await;
    let mut lines = log.lines();
    let (name, email, subject) = (
        lines.next().unwrap(),
        lines.next().unwrap(),
        lines.next().unwrap(),
    );
    assert_eq!(email, format!("pool@{}.invalid", c.lab.backend));
    assert_eq!(subject, format!("来自「{name}」的改动"));
    let config = fs::read_to_string(c.path.join(".git/config")).unwrap();
    assert!(!config.contains("[user]"), "{config}");
    assert_eq!(c.pushes("").await.len(), 1);

    // 自訂的提交說明。
    fs::write(c.path.join("from-b.txt"), "second\n").unwrap();
    let (status, pushed) = push(&c, Some(json!({"message":"整理说明"}))).await;
    assert_eq!(status, 200, "{pushed}");
    assert_eq!(pushed["committed"], true);
    assert_eq!(pushed["push"]["state"], "synced");
    assert_eq!(
        c.lab
            .git(&c.path, &["log", "-1", "--format=%s"])
            .await
            .trim(),
        "整理说明"
    );

    // 已在會話裡提交、尚未推送：不另外提交，只推送。
    c.change("staged.txt", "committed in session").await;
    let (status, pushed) = push(&c, None).await;
    assert_eq!(status, 200, "{pushed}");
    assert_eq!(pushed["committed"], false);
    assert_eq!(pushed["push"]["state"], "synced");
    assert_eq!(
        fs::read(source(&c.lab).join("staged.txt")).unwrap(),
        b"committed in session"
    );
    assert_eq!(c.pushes("").await.len(), 3);

    // 來源有尚未取得的新版本：git 在本機就拒絕，剛做的提交保留，來源不變。
    fs::write(source(&c.lab).join("a-side.txt"), "edited on A\n").unwrap();
    fs::write(c.path.join("late.txt"), "too late\n").unwrap();
    let (status, behind) = push(&c, None).await;
    assert_eq!(status, 409, "{behind}");
    assert_eq!(behind["code"], "behind");
    assert!(!source(&c.lab).join("late.txt").exists());
    assert_eq!(show(&c, "HEAD:late.txt").await, "too late\n");
    let after = row(&c).await;
    assert_eq!(after["local"], local(0, 1, 0), "{after}");
    assert_eq!(c.pushes("").await.len(), 3);
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn background_check_reports_changes_without_snapshotting_the_source() {
    let c = Copy::configured(true).await;
    c.clone().await;
    let base = commits(&c.lab).await;
    let fetched = c.lab.git(&c.path, &["rev-parse", "origin/main"]).await;

    // 加了檔又刪掉：先記為有更新，刪掉之後清掉，來源都不產生提交。
    fs::write(source(&c.lab).join("temp.txt"), "short lived").unwrap();
    wait_row(&c, "来源出现改动", |r| {
        r["sourceChanged"] == true && r["hasUpdate"] == true
    })
    .await;
    assert_eq!(commits(&c.lab).await, base);
    fs::remove_file(source(&c.lab).join("temp.txt")).unwrap();
    wait_row(&c, "来源恢复原状", |r| {
        r["sourceChanged"] == false && r["hasUpdate"] == false
    })
    .await;
    assert_eq!(commits(&c.lab).await, base);

    // 改了檔：一直記為有更新，經過幾輪檢查都不快照，B 也不取得。
    fs::write(source(&c.lab).join("hello.txt"), "changed on A\n").unwrap();
    wait_row(&c, "来源改了文件", |r| r["sourceChanged"] == true).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    let still = row(&c).await;
    assert_eq!(still["sourceChanged"], true, "{still}");
    assert_eq!(still["hasUpdate"], true);
    assert_eq!(commits(&c.lab).await, base);
    assert_eq!(
        c.lab.git(&c.path, &["rev-parse", "origin/main"]).await,
        fetched
    );
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v1\n");

    // 使用者按「更新到最新」才快照。
    let (status, updated) = update(&c).await;
    assert_eq!(status, 200, "{updated}");
    assert_eq!(updated["result"], "updated");
    assert_eq!(updated["replica"]["sourceChanged"], false);
    assert_eq!(updated["replica"]["hasUpdate"], false);
    assert_eq!(commits(&c.lab).await, base + 1);
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(commits(&c.lab).await, base + 1);
    assert_eq!(row(&c).await["sourceChanged"], false);

    // 別台推送到來源：來源沒有尚未快照的改動，但 main 與 B 取得的不同，照舊 fetch（不產生快照）。
    let other = crate::pool_receive::clone(&c.lab, "other").await;
    fs::write(other.join("other.txt"), "from another copy\n").unwrap();
    crate::pool_receive::stage(&c.lab, &other).await;
    let out = crate::pool_receive::push(&c.lab, &other, &["HEAD:main"]).await;
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let pushed = commits(&c.lab).await;
    let head = c.lab.git(&other, &["rev-parse", "HEAD"]).await;
    let seen = wait_row(&c, "取得别台的推送", |r| r["hasUpdate"] == true).await;
    assert_eq!(seen["sourceChanged"], false, "{seen}");
    assert_eq!(seen["local"], local(0, 0, 1));
    assert_eq!(
        c.lab.git(&c.path, &["rev-parse", "origin/main"]).await,
        head
    );
    assert_eq!(commits(&c.lab).await, pushed);
    c.lab.clean_groups().await;
}

/// 舊版 A：沒有 `GET /pool/shares/{id}/check`（回不帶錯誤碼的 404），其餘的請求照轉。
fn old_source(target: String, checks: Arc<AtomicUsize>) -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let listener = tokio::net::TcpListener::from_std(listener).unwrap();
    tokio::spawn(async move {
        while let Ok((client, _)) = listener.accept().await {
            tokio::spawn(forward(client, target.clone(), Arc::clone(&checks)));
        }
    });
    format!("http://{address}/")
}

async fn forward(mut client: TcpStream, target: String, checks: Arc<AtomicUsize>) {
    let mut buffer = Vec::new();
    let end = loop {
        let mut chunk = [0u8; 4096];
        let Ok(n) = client.read(&mut chunk).await else {
            return;
        };
        if n == 0 {
            return;
        }
        buffer.extend_from_slice(&chunk[..n]);
        if let Some(end) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
            break end + 4;
        }
        if buffer.len() > 64 * 1024 {
            return;
        }
    };
    let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
    let mut lines = head.split("\r\n");
    let request = lines.next().unwrap_or_default().to_owned();
    let path = request.split(' ').nth(1).unwrap_or_default();
    let path = path.split('?').next().unwrap_or_default();
    if path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check") {
        checks.fetch_add(1, SeqCst);
        let _ = client
            .write_all(b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
            .await;
        return;
    }
    let upgrade = head
        .split("\r\n")
        .any(|line| line.to_ascii_lowercase().starts_with("upgrade:"));
    let mut sent = Vec::new();
    if upgrade {
        // WebSocket（`/pool/git`）整條照轉。
        sent.extend_from_slice(&buffer[..end]);
    } else {
        // 一條連線只轉一個請求，之後的請求才會再經過上面的比對。
        sent.extend_from_slice(request.as_bytes());
        sent.extend_from_slice(b"\r\n");
        for line in lines.filter(|line| !line.is_empty()) {
            let lower = line.to_ascii_lowercase();
            if lower.starts_with("connection:") || lower.starts_with("keep-alive:") {
                continue;
            }
            sent.extend_from_slice(line.as_bytes());
            sent.extend_from_slice(b"\r\n");
        }
        sent.extend_from_slice(b"connection: close\r\n\r\n");
    }
    sent.extend_from_slice(&buffer[end..]);
    let Ok(mut server) = TcpStream::connect(&target).await else {
        return;
    };
    if server.write_all(&sent).await.is_err() {
        return;
    }
    let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn old_source_without_check_falls_back_to_fetch() {
    let checks = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&checks);
    let lab = Lab::build(
        true,
        None,
        true,
        false,
        Some(Box::new(move |a: &crate::common::TestBackend| {
            old_source(a.address.clone(), counted)
        })),
    )
    .await;
    let c = Copy::with(lab).await;
    c.clone().await;
    let base = commits(&c.lab).await;
    fs::write(source(&c.lab).join("hello.txt"), "fetched from old A\n").unwrap();
    let seen = wait_row(&c, "旧版来源照旧取得", |r| r["hasUpdate"] == true).await;
    assert_eq!(seen["sourceChanged"], false, "{seen}");
    assert_eq!(seen["local"], local(0, 0, 1));
    assert!(checks.load(SeqCst) > 0, "未询问来源");
    assert_eq!(
        show(&c, "origin/main:hello.txt").await,
        "fetched from old A\n"
    );
    assert_eq!(commits(&c.lab).await, base + 1);
    let (status, updated) = update(&c).await;
    assert_eq!(status, 200, "{updated}");
    assert_eq!(updated["result"], "updated");
    c.lab.clean_groups().await;
}

/// 在副本開一個會話（shell 跑 [script]），回傳建立會話的回應。
async fn start(c: &Copy, script: &str) -> Value {
    let request = json!({"replicaId":c.id,"agent":"shell","args":["-c",script]});
    let (status, session) = c.lab.b_call(Method::POST, "/sessions", Some(request)).await;
    assert_eq!(status, 201, "{session}");
    session
}

/// 結束會話並等到它不再是執行中；`exit 0` 的會話可能已經自己結束，結束失敗不算錯。
async fn stop(c: &Copy, session: &Value) {
    let id = session["id"].as_str().unwrap();
    let route = format!("/sessions/{id}");
    let _ = c
        .lab
        .b_call(Method::POST, &format!("{route}/terminate"), Some(json!({})))
        .await;
    let limit = Instant::now() + Duration::from_secs(30);
    loop {
        let (status, body) = c.lab.b_call(Method::GET, &route, None).await;
        assert_eq!(status, 200, "{body}");
        if body["status"] != "running" {
            return;
        }
        assert!(Instant::now() < limit, "会话未结束：{body}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn new_session_on_a_cloned_replica_checks_the_source_first() {
    let c = Copy::added().await;
    // 第一次開會話時才取得副本：剛取得的已是最新，不另外檢查。
    let first = start(&c, "exit 0").await;
    assert!(first.get("poolPresync").is_none(), "{first}");
    stop(&c, &first).await;

    // 與來源一致：不 fetch，來源不因此快照。
    let before = commits(&c.lab).await;
    let same = start(&c, "exit 0").await;
    assert_eq!(same["poolPresync"], json!({"state":"up_to_date"}));
    assert_eq!(commits(&c.lab).await, before);
    stop(&c, &same).await;

    // 來源有新版本、副本乾淨：開始前快進，CLI 看到的是新版。
    fs::write(source(&c.lab).join("hello.txt"), "v2\n").unwrap();
    let updated = start(&c, "exit 0").await;
    assert_eq!(updated["poolPresync"], json!({"state":"updated","files":1}));
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v2\n");
    stop(&c, &updated).await;

    // 副本有未提交的改動：不動，寫明來源領先幾個提交；不 reset、不 stash。
    fs::write(c.path.join("draft.txt"), "draft on B\n").unwrap();
    fs::write(source(&c.lab).join("hello.txt"), "v3\n").unwrap();
    let kept = start(&c, "exit 0").await;
    assert_eq!(
        kept["poolPresync"],
        json!({"state":"local_changes","dirty":1,"ahead":0,"behind":1})
    );
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v2\n");
    assert_eq!(fs::read(c.path.join("draft.txt")).unwrap(), b"draft on B\n");
    stop(&c, &kept).await;
    fs::remove_file(c.path.join("draft.txt")).unwrap();

    // 另有會話正在用這個副本：不在它工作時換檔。
    let running = start(&c, "sleep 30").await;
    assert_eq!(running["poolPresync"], json!({"state":"updated","files":1}));
    fs::write(source(&c.lab).join("hello.txt"), "v4\n").unwrap();
    let busy = start(&c, "exit 0").await;
    assert_eq!(busy["poolPresync"], json!({"state":"busy","behind":1}));
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v3\n");
    stop(&c, &busy).await;
    stop(&c, &running).await;

    // 連不上來源：照現有副本開始。
    c.toggle(false).await;
    let offline = start(&c, "exit 0").await;
    assert_eq!(offline["poolPresync"], json!({"state":"offline"}));
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v3\n");
    stop(&c, &offline).await;
    c.toggle(true).await;
    c.lab.clean_groups().await;
}

async fn preview(c: &Copy, body: Option<Value>) -> Value {
    let (status, value) = c
        .lab
        .b_call(Method::POST, &c.route("/push-preview"), body)
        .await;
    assert_eq!(status, 200, "{value}");
    value
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_preview_lists_what_will_be_committed_and_push_refuses_when_it_changed() {
    let c = Copy::added().await;
    c.clone().await;
    // 先在 A 加兩個檔、B 更新過來，B 才有可刪的檔。
    fs::write(source(&c.lab).join("keep.txt"), "keep\n").unwrap();
    fs::write(source(&c.lab).join("gone.txt"), "gone\n").unwrap();
    let (status, updated) = update(&c).await;
    assert_eq!(status, 200, "{updated}");

    // 沒有改動：清單是空的，指紋照樣有。
    let empty = preview(&c, None).await;
    assert_eq!(empty["files"], json!([]));
    assert_eq!(
        (empty["total"].as_u64(), empty["ahead"].as_u64()),
        (Some(0), Some(0))
    );
    assert_eq!(empty["fingerprint"].as_str().unwrap().len(), 32);

    // 改、刪、新增各一個；加入暫存又在工作目錄刪掉的不會進提交，不列。
    fs::write(c.path.join("hello.txt"), "edited on B\n").unwrap();
    fs::remove_file(c.path.join("gone.txt")).unwrap();
    fs::write(c.path.join("new.txt"), "new on B\n").unwrap();
    fs::write(c.path.join("tmp.txt"), "staged then removed\n").unwrap();
    c.lab.git(&c.path, &["add", "tmp.txt"]).await;
    fs::remove_file(c.path.join("tmp.txt")).unwrap();
    let listed = preview(&c, None).await;
    assert_eq!(
        listed["files"],
        json!([
            {"path":"gone.txt","change":"deleted"},
            {"path":"hello.txt","change":"modified"},
            {"path":"new.txt","change":"added"},
        ])
    );
    assert_eq!(
        (
            listed["total"].as_u64(),
            listed["added"].as_u64(),
            listed["modified"].as_u64(),
            listed["deleted"].as_u64(),
            listed["conflicted"].as_u64(),
            listed["otherSessions"].as_u64(),
        ),
        (Some(3), Some(1), Some(1), Some(1), Some(0), Some(0))
    );
    assert_ne!(listed["fingerprint"], empty["fingerprint"]);

    // 逐個檔案查看差異：只給清單裡的檔案，看完不改變指紋與索引。
    assert_eq!(listed["diffs"], true);
    let look = |path: &'static str| preview(&c, Some(json!({"path":path})));
    let edited = look("hello.txt").await;
    assert_eq!(edited["kind"], "text", "{edited}");
    let text = edited["diff"].as_str().unwrap();
    assert!(text.contains("\n+edited on B\n"), "{edited}");
    let gone = look("gone.txt").await;
    assert!(
        gone["diff"].as_str().unwrap().contains("\n-gone\n"),
        "{gone}"
    );
    let new = look("new.txt").await;
    assert!(
        new["diff"].as_str().unwrap().contains("\n+new on B\n"),
        "{new}"
    );
    for path in ["keep.txt", "../hello.txt", ".git/config", ""] {
        let (status, refused) = c
            .lab
            .b_call(
                Method::POST,
                &c.route("/push-preview"),
                Some(json!({"path":path})),
            )
            .await;
        assert_eq!(
            (status, refused["code"].as_str()),
            (409, Some("changed")),
            "{path}"
        );
    }
    fs::write(c.path.join("pic.bin"), b"\x00\x01\x02").unwrap();
    fs::write(c.path.join("big.txt"), "line\n".repeat(300_000)).unwrap();
    fs::write(c.path.join("empty.txt"), "").unwrap();
    std::os::unix::fs::symlink(source(&c.lab).join("keep.txt"), c.path.join("link")).unwrap();
    assert_eq!(look("pic.bin").await["kind"], "binary");
    assert_eq!(look("big.txt").await["kind"], "too_large");
    assert_eq!(look("empty.txt").await["kind"], "same");
    let link = look("link").await;
    assert!(
        !link["diff"].as_str().unwrap().contains("+keep\n"),
        "符號連結只比連結本身，不讀指向的檔案：{link}"
    );
    for name in ["pic.bin", "big.txt", "empty.txt", "link"] {
        fs::remove_file(c.path.join(name)).unwrap();
    }
    assert_eq!(
        preview(&c, None).await["fingerprint"],
        listed["fingerprint"]
    );

    // 同一個副本裡另有執行中的會話：照數量寫出來；發問的那個會話不算。
    let request = json!({"replicaId":c.id,"agent":"shell","args":["-c","sleep 30"]});
    let (status, running) = c.lab.b_call(Method::POST, "/sessions", Some(request)).await;
    assert_eq!(status, 201, "{running}");
    let id = running["id"].as_str().unwrap();
    assert_eq!(preview(&c, None).await["otherSessions"], 1);
    assert_eq!(
        preview(&c, Some(json!({"session":id}))).await["otherSessions"],
        0
    );
    let _ = c
        .lab
        .b_call(
            Method::POST,
            &format!("/sessions/{id}/terminate"),
            Some(json!({})),
        )
        .await;

    // 確認之後又多了一個檔：不提交、不推送，請使用者重新確認。
    fs::write(c.path.join("late.txt"), "appeared later\n").unwrap();
    let before = c.lab.git(&c.path, &["rev-parse", "HEAD"]).await;
    let (status, changed) = push(&c, Some(json!({"expect":listed["fingerprint"]}))).await;
    assert_eq!(status, 409, "{changed}");
    assert_eq!(changed["code"], "changed");
    assert_eq!(c.lab.git(&c.path, &["rev-parse", "HEAD"]).await, before);
    assert!(!source(&c.lab).join("new.txt").exists());

    // 重新列出、照新的指紋推送：全部提交並寫回 A。
    let again = preview(&c, None).await;
    assert_eq!(again["total"], 4);
    let (status, pushed) = push(&c, Some(json!({"expect":again["fingerprint"]}))).await;
    assert_eq!(status, 200, "{pushed}");
    assert_eq!(pushed["committed"], true);
    assert_eq!(pushed["push"]["state"], "synced", "{pushed}");
    assert_eq!(
        fs::read(source(&c.lab).join("late.txt")).unwrap(),
        b"appeared later\n"
    );
    assert!(!source(&c.lab).join("gone.txt").exists());

    // 只有已提交、尚未推送的提交：清單是空的，`ahead` 寫出提交數。
    c.change("committed.txt", "committed in session").await;
    let ahead = preview(&c, None).await;
    assert_eq!(
        (ahead["total"].as_u64(), ahead["ahead"].as_u64()),
        (Some(0), Some(1))
    );
    let (status, pushed) = push(&c, Some(json!({"expect":ahead["fingerprint"]}))).await;
    assert_eq!(status, 200, "{pushed}");
    assert_eq!(pushed["committed"], false);

    // 合併來源時有尚未解決的衝突：列成 conflicted，推送一律不提交。
    fs::write(source(&c.lab).join("hello.txt"), "edited on A\n").unwrap();
    c.change("hello.txt", "edited again on B\n").await;
    let (status, fetched) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(status, 200, "{fetched}");
    let merge = c
        .lab
        .git_command(&c.path)
        .args(["merge", "--no-edit", "origin/main"])
        .output()
        .await
        .unwrap();
    assert!(!merge.status.success(), "合并应有冲突");
    let conflicted = preview(&c, None).await;
    assert_eq!(
        conflicted["files"],
        json!([{"path":"hello.txt","change":"conflicted"}])
    );
    let (status, refused) = push(&c, Some(json!({"expect":conflicted["fingerprint"]}))).await;
    assert_eq!(status, 409, "{refused}");
    assert_eq!(refused["code"], "conflicted");
    let (status, refused) = push(&c, None).await;
    assert_eq!(status, 409, "{refused}");
    assert_eq!(refused["code"], "conflicted");
    assert_eq!(
        fs::read(source(&c.lab).join("hello.txt")).unwrap(),
        b"edited on A\n"
    );
    c.lab.clean_groups().await;
}
