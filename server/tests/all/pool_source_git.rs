//! 在 A 的頁面查看、切換來源資料夾的分支（`/pool/shares/{id}/git/*`）：憑據、其他會話、與寫回同時發生，以及 B 得知
//! 新的分支。只使用本測試建立的隔離 Core、Git 倉庫、臨時目錄與憑據。
use crate::{
    pool_branches::{host_git, init_source_git, wait_row},
    pool_read::Lab,
    pool_receive::{background_push, clone, details, hold, source, stage, wait_for},
    pool_replicas::Copy,
};
use reqwest::Method;
use serde_json::{json, Value};
use std::{fs, path::Path};

/// 來源在 `main`，另有內容不同的 `other`。
fn two_branches(src: &Path) {
    init_source_git(src, "main");
    host_git(src, &["switch", "-q", "-c", "other"]);
    fs::write(src.join("hello.txt"), "on other\n").unwrap();
    host_git(src, &["commit", "-q", "-am", "other"]);
    host_git(src, &["switch", "-q", "main"]);
}

fn head(src: &Path) -> String {
    host_git(src, &["symbolic-ref", "--short", "HEAD"])
}

async fn switch(lab: &Lab, body: Value) -> (u16, Value) {
    let route = format!("/pool/shares/{}/git/checkout", lab.share);
    lab.a_call(Method::POST, &route, Some(body)).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_the_pages_of_a_may_list_or_switch_its_branches() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    two_branches(&src);
    let list = format!("/pool/shares/{}/git/branches", lab.share);
    let route = format!("/pool/shares/{}/git/checkout", lab.share);
    let body = json!({"branch": "other", "confirm": true});

    for secret in [lab.secret.as_str(), "not-a-credential"] {
        for (method, path, body) in [
            (Method::GET, &list, None),
            (Method::POST, &route, Some(body.clone())),
        ] {
            let (status, reply) = lab.request(&lab.a, method, path, secret, body).await;
            assert!([401, 403].contains(&status), "{status} {reply}");
        }
    }
    for (method, path, body) in [
        (Method::GET, &list, None),
        (Method::POST, &route, Some(body.clone())),
    ] {
        let path = format!("/servers/{}/api{path}", lab.server);
        assert_eq!(lab.b_call(method, &path, body).await.0, 403);
    }
    // B 的裝置改了名稱之後，仍是另一台執行內核的憑據。
    let db = rusqlite::Connection::open(lab.a.data_dir().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(std::time::Duration::from_secs(10)).unwrap();
    let renamed = db
        .execute(
            "UPDATE devices SET name='Phone' WHERE id IN (SELECT device_id FROM pool_peers)",
            [],
        )
        .unwrap();
    assert_eq!(renamed, 1);
    let (status, reply) = lab
        .request(&lab.a, Method::POST, &route, &lab.secret, Some(body))
        .await;
    assert_eq!((status, &reply["code"]), (403, &json!("relayed")));
    assert_eq!(head(&src), "main");

    let (status, reply) = lab.a_call(Method::GET, &list, None).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(reply["current"], "main");
    let names: Vec<&str> = reply["local"]
        .as_array()
        .unwrap()
        .iter()
        .map(|branch| branch["name"].as_str().unwrap())
        .collect();
    assert_eq!(names.len(), 2);
    assert!(names.contains(&"main") && names.contains(&"other"));
    let (status, info) = lab.a_call(Method::GET, "/info", None).await;
    assert_eq!(status, 200);
    assert_eq!(info["capabilities"]["kernelPoolSourceCheckout"], true);
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_copy_learns_the_new_branch_and_keeps_commits_made_before_the_switch() {
    let c = Copy::configured(true).await;
    let src = source(&c.lab);
    two_branches(&src);
    assert_eq!(c.clone().await["branch"], "main");

    fs::write(src.join("late.txt"), "late\n").unwrap();
    host_git(&src, &["add", "late.txt"]);
    host_git(&src, &["commit", "-q", "-m", "late"]);
    let (status, reply) = switch(&c.lab, json!({"branch": "other"})).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(head(&src), "other");
    wait_row(&c, "來源的新分支", |row| {
        row["sourceBranch"] == "other"
    })
    .await;

    let (status, reply) = c
        .lab
        .b_call(Method::POST, &c.route("/fetch"), Some(json!({})))
        .await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(
        host_git(&c.path, &["show", "origin/main:late.txt"]),
        "late",
        "切走前最後一段提交，在原分支要看得到"
    );
    assert_eq!(
        host_git(&c.path, &["show", "origin/other:hello.txt"]),
        "on other"
    );
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn running_sessions_need_confirmation_unless_they_use_their_own_worktree() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    two_branches(&src);
    fs::write(src.join(".git/info/exclude"), "trees/\n").unwrap();
    let tree = src.join("trees/own");
    host_git(
        &src,
        &["worktree", "add", "-q", "-b", "own", tree.to_str().unwrap()],
    );
    let start = async |name: &str, path: &Path| {
        let (status, project) = lab
            .a_call(
                Method::POST,
                "/projects",
                Some(json!({"name": name, "path": path})),
            )
            .await;
        assert_eq!(status, 201, "{project}");
        let (status, session) = lab
            .a_call(
                Method::POST,
                "/sessions",
                Some(json!({"projectId": project["id"], "agent": "shell", "args": ["-c", "sleep 60"]})),
            )
            .await;
        assert_eq!(status, 201, "{session}");
        session
    };
    start("own-tree", &tree).await;
    let (status, reply) = switch(&lab, json!({"branch": "other"})).await;
    assert_eq!(status, 200, "自己的 worktree 不算：{reply}");
    let session = start("in-source", &src).await;

    let (status, reply) = switch(&lab, json!({"branch": "main"})).await;
    assert_eq!(
        (status, &reply["code"], &reply["count"]),
        (409, &json!("sessions_running"), &json!(1)),
        "{reply}"
    );
    assert_eq!(reply["sessions"][0]["id"], session["id"]);
    let title = session["title"].as_str().unwrap();
    assert!(reply["error"].as_str().unwrap().contains(title), "{reply}");
    assert_eq!(head(&src), "other");

    // 確認只略過這一項，其他檢查照常。
    fs::write(src.join("new.txt"), "new\n").unwrap();
    let confirmed = json!({"branch": "main", "confirm": true});
    let (status, reply) = switch(&lab, confirmed.clone()).await;
    assert_eq!((status, &reply["code"]), (409, &json!("dirty")), "{reply}");
    fs::remove_file(src.join("new.txt")).unwrap();
    let (status, reply) = switch(&lab, confirmed).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(head(&src), "main");
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_switch_never_interleaves_with_a_push_being_written_back() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    two_branches(&src);
    let work = clone(&lab, "racing").await;
    fs::write(work.join("hello.txt"), "from B\n").unwrap();
    fs::write(work.join("new.txt"), "new\n").unwrap();
    stage(&lab, &work).await;

    // 引用已推進、還沒寫回：這時切換會讓寫回落到另一個分支。
    let gate = hold(&lab, "after");
    let job = background_push(&lab, &work);
    wait_for("引用推進後的閘門", || {
        gate.with_extension("seen").exists()
    })
    .await;
    let (status, reply) = switch(&lab, json!({"branch": "other"})).await;
    assert_eq!((status, &reply["code"]), (409, &json!("busy")), "{reply}");
    assert_eq!(head(&src), "main");
    fs::remove_file(gate).unwrap();
    let out = job.await.unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(details(&lab).await["state"], "active");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"from B\n");

    // 寫回的新檔在 A 是未追蹤，不能帶到另一個分支。
    let (status, reply) = switch(&lab, json!({"branch": "other"})).await;
    assert_eq!(
        (status, &reply["code"], &reply["count"]),
        (409, &json!("dirty"), &json!(2)),
        "{reply}"
    );
    host_git(&src, &["add", "-A"]);
    host_git(&src, &["commit", "-q", "-m", "written back"]);
    let (status, reply) = switch(&lab, json!({"branch": "other"})).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"on other\n");
    assert!(!src.join("new.txt").exists());
    lab.clean_groups().await;
}

/// 引用已推進、還沒寫回時，在來源做 `change`，寫回因此停下。
async fn stop_writeback(lab: &Lab, change: impl FnOnce(&Path)) {
    let work = clone(lab, "stopping").await;
    fs::write(work.join("hello.txt"), "from B\n").unwrap();
    stage(lab, &work).await;
    let gate = hold(lab, "after");
    let job = background_push(lab, &work);
    wait_for("引用推進後的閘門", || {
        gate.with_extension("seen").exists()
    })
    .await;
    change(&source(lab));
    fs::remove_file(gate).unwrap();
    job.await.unwrap();
    assert_eq!(details(lab).await["state"], "blocked");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_paused_writeback_only_allows_switching_back_to_its_branch() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    two_branches(&src);
    host_git(&src, &["branch", "third"]);
    stop_writeback(&lab, |src| {
        // 寫回持有來源的 `index.lock`，`git switch` 切不走；只換 HEAD，停下之後再讓工作樹與它一致。
        host_git(src, &["symbolic-ref", "HEAD", "refs/heads/other"]);
    })
    .await;
    host_git(&src, &["reset", "-q", "--hard"]);

    let (status, reply) = switch(&lab, json!({"branch": "third", "confirm": true})).await;
    assert_eq!(
        (status, &reply["code"], &reply["waiting"]),
        (409, &json!("blocked"), &json!("main")),
        "{reply}"
    );
    // 其他檢查照舊。
    fs::write(src.join("new.txt"), "new\n").unwrap();
    let (status, reply) = switch(&lab, json!({"branch": "main"})).await;
    assert_eq!((status, &reply["code"]), (409, &json!("dirty")), "{reply}");
    fs::remove_file(src.join("new.txt")).unwrap();
    assert_eq!(head(&src), "other");

    let (status, reply) = switch(&lab, json!({"branch": "main"})).await;
    assert_eq!((status, &reply["changed"]), (200, &json!(true)), "{reply}");
    assert_eq!(head(&src), "main");
    // 不自動繼續寫回；還沒繼續之前也不能再離開，但已不需要請使用者切換回去。
    assert_ne!(fs::read(src.join("hello.txt")).unwrap(), b"from B\n");
    let (status, reply) = switch(&lab, json!({"branch": "third"})).await;
    assert_eq!(
        (status, &reply["code"]),
        (409, &json!("blocked")),
        "{reply}"
    );
    assert!(reply.get("waiting").is_none(), "{reply}");
    let share = details(&lab).await;
    assert_eq!(share["state"], "blocked");

    let tx = share["blockedTx"].as_str().unwrap();
    let route = format!("/pool/shares/{}/transactions/{tx}/resolve", lab.share);
    let (status, reply) = lab
        .a_call(Method::POST, &route, Some(json!({"action": "retry"})))
        .await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(details(&lab).await["state"], "active");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"from B\n");
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_conflicting_writeback_allows_no_switch() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    two_branches(&src);
    stop_writeback(&lab, |src| {
        fs::write(src.join("hello.txt"), "from A\n").unwrap();
    })
    .await;
    let (status, reply) = switch(&lab, json!({"branch": "other", "confirm": true})).await;
    assert_eq!(
        (status, &reply["code"]),
        (409, &json!("blocked")),
        "{reply}"
    );
    assert!(reply.get("waiting").is_none(), "{reply}");
    assert_eq!(head(&src), "main");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"from A\n");
    lab.clean_groups().await;
}
