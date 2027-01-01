//! 整合測試：worktree 依賴共享／環境檔複製／受信任初始化命令、檔案新建與即時 git 狀態刷新、
//! GitHub PR 完整生命週期（預填、指定基礎分支建立、編輯、草稿切換、worktree 安全合併、關閉與重開、
//! Actions 失敗日誌擷取）及專案 GitHub Issues 查詢。

use super::common::{until_match, TestBackend};
use futures_util::SinkExt;
use reqwest::{Client, Method, StatusCode};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;
use tokio_tungstenite::tungstenite::Message;

async fn request_raw(
    client: &Client,
    auth: &str,
    method: Method,
    url: String,
    body: Option<Value>,
) -> (StatusCode, Value) {
    let mut builder = client.request(method, url).header("authorization", auth);
    if let Some(payload) = body {
        builder = builder
            .header("content-type", "application/json")
            .body(payload.to_string());
    }
    let response = builder.send().await.unwrap();
    let status = response.status();
    let bytes = response.bytes().await.unwrap();
    let parsed = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, parsed)
}

async fn request_ok(
    client: &Client,
    auth: &str,
    method: Method,
    url: String,
    body: Option<Value>,
) -> Value {
    let (status, parsed) = request_raw(client, auth, method, url, body).await;
    assert!(status.is_success(), "expected 2xx, got {status}: {parsed}");
    parsed
}

fn run_git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_AUTHOR_NAME", "Tester")
        .env("GIT_AUTHOR_EMAIL", "tester@example.com")
        .env("GIT_COMMITTER_NAME", "Tester")
        .env("GIT_COMMITTER_EMAIL", "tester@example.com")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "git {:?} in {} failed: {}",
        args,
        dir.display(),
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn write_executable(path: &Path, content: &str) {
    fs::write(path, content).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

/// 建立假的 `gh` CLI，把收到的參數逐行記錄到 `$FAKE_GH_LOG`，並依 `$FAKE_GH_STATE_DIR` 狀態回應。
fn install_fake_gh(bin_dir: &Path) {
    let script = r#"#!/bin/sh
set -eu
LOG_FILE="${FAKE_GH_LOG:?}"
STATE_DIR="${FAKE_GH_STATE_DIR:?}"
printf '%s\n' "$*" >> "$LOG_FILE"

if [ "${1:-}" = "auth" ] && [ "${2:-}" = "token" ]; then
  if [ -f "$STATE_DIR/unauth" ]; then
    echo "not logged into any GitHub hosts" >&2
    exit 1
  fi
  echo "gho_fake_token"
  exit 0
fi

if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  if [ ! -f "$STATE_DIR/pr.json" ]; then
    echo "no pull requests found for branch" >&2
    exit 1
  fi
  cat "$STATE_DIR/pr.json"
  exit 0
fi

if [ "${1:-}" = "pr" ] && [ "${2:-}" = "create" ]; then
  shift 2
  TITLE=""
  BODY=""
  BASE="main"
  HEAD="feat"
  DRAFT="false"
  while [ $# -gt 0 ]; do
    case "$1" in
      --title) TITLE="$2"; shift 2 ;;
      --body) BODY="$2"; shift 2 ;;
      --base) BASE="$2"; shift 2 ;;
      --head) HEAD="$2"; shift 2 ;;
      --draft) DRAFT="true"; shift 1 ;;
      *) shift 1 ;;
    esac
  done
  python3 - "$STATE_DIR/pr.json" "$TITLE" "$BODY" "$BASE" "$HEAD" "$DRAFT" <<'PY'
import json, sys
path, title, body, base, head, draft = sys.argv[1:7]
doc = {
    "number": 57,
    "title": title,
    "body": body,
    "url": "https://github.com/Owner/Repo/pull/57",
    "state": "OPEN",
    "isDraft": draft == "true",
    "reviewDecision": "REVIEW_REQUIRED",
    "baseRefName": base,
    "headRefName": head,
    "isCrossRepository": False,
    "headRepositoryOwner": {"login": "Owner"},
    "headRepository": {"name": "Repo"},
    "mergeStateStatus": "DRAFT" if draft == "true" else "CLEAN",
    "statusCheckRollup": [
        {
            "__typename": "CheckRun",
            "name": "cargo-test",
            "workflowName": "CI",
            "status": "COMPLETED",
            "conclusion": "FAILURE",
            "detailsUrl": "https://github.com/Owner/Repo/actions/runs/998877/job/112233"
        }
    ]
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
  echo "https://github.com/Owner/Repo/pull/57"
  exit 0
fi

if [ "${1:-}" = "pr" ] && [ "${2:-}" = "edit" ]; then
  shift 2
  python3 - "$STATE_DIR/pr.json" "$@" <<'PY'
import json, sys
path = sys.argv[1]
args = sys.argv[2:]
with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)
i = 0
while i < len(args):
    if args[i] == "--title":
        doc["title"] = args[i + 1]
        i += 2
    elif args[i] == "--body":
        doc["body"] = args[i + 1]
        i += 2
    else:
        i += 1
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
  exit 0
fi

if [ "${1:-}" = "pr" ] && [ "${2:-}" = "ready" ]; then
  shift 2
  UNDO="false"
  for arg in "$@"; do
    if [ "$arg" = "--undo" ]; then
      UNDO="true"
    fi
  done
  python3 - "$STATE_DIR/pr.json" "$UNDO" <<'PY'
import json, sys
path, undo = sys.argv[1], sys.argv[2] == "true"
with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)
doc["isDraft"] = undo
doc["mergeStateStatus"] = "DRAFT" if undo else "CLEAN"
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
  exit 0
fi

if [ "${1:-}" = "pr" ] && [ "${2:-}" = "merge" ]; then
  for arg in "$@"; do
    if [ "$arg" = "--delete-branch" ]; then
      echo "FATAL: --delete-branch must never be passed to gh pr merge" >&2
      exit 99
    fi
  done
  python3 - "$STATE_DIR/pr.json" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)
doc["state"] = "MERGED"
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
  exit 0
fi

if [ "${1:-}" = "pr" ] && { [ "${2:-}" = "close" ] || [ "${2:-}" = "reopen" ]; }; then
  NEW_STATE="CLOSED"
  if [ "$2" = "reopen" ]; then
    NEW_STATE="OPEN"
  fi
  python3 - "$STATE_DIR/pr.json" "$NEW_STATE" <<'PY'
import json, sys
path, st = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)
doc["state"] = st
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
  exit 0
fi

if [ "${1:-}" = "run" ] && [ "${2:-}" = "view" ]; then
  HAS_FAILED_FLAG="0"
  for arg in "$@"; do
    if [ "$arg" = "--log-failed" ]; then
      HAS_FAILED_FLAG="1"
    fi
  done
  if [ "$HAS_FAILED_FLAG" = "1" ] && [ -f "$STATE_DIR/empty_failed_log" ]; then
    exit 0
  fi
  python3 - "$HAS_FAILED_FLAG" <<'PY'
import sys
failed = sys.argv[1] == "1"
prefix = "FAILED-STEP" if failed else "FALLBACK-SUMMARY"
for i in range(1, 235):
    print(f"\x1b[31m{prefix}\x1b[0m line {i}: 断言失败详情")
PY
  exit 0
fi

if [ "${1:-}" = "run" ] && [ "${2:-}" = "list" ]; then
  echo "[]"
  exit 0
fi

if [ "${1:-}" = "issue" ] && [ "${2:-}" = "list" ]; then
  python3 - "$@" <<'PY'
import json, sys
args = sys.argv[1:]
search = ""
state = "open"
for i, a in enumerate(args):
    if a == "--search" and i + 1 < len(args):
        search = args[i + 1]
    elif a == "--state" and i + 1 < len(args):
        state = args[i + 1]
items = [
    {
        "number": 101,
        "title": "支持 worktree 初始化信任门控",
        "body": "新仓库默认不自动跑 setup",
        "url": "https://github.com/Owner/Repo/issues/101",
        "state": state.upper(),
        "labels": [{"name": "enhancement", "color": "a2eeef"}],
        "author": {"login": "octocat"},
        "updatedAt": "2026-12-29T10:00:00Z"
    },
    {
        "number": 102,
        "title": "修复编辑器新建文件冲突提示",
        "body": "返回 409",
        "url": "https://github.com/Owner/Repo/issues/102",
        "state": state.upper(),
        "labels": [{"name": "bug", "color": "d73a4a"}],
        "author": {"login": "hubot"},
        "updatedAt": "2026-12-29T11:00:00Z"
    }
]
if search:
    items = [it for it in items if search.lower() in it["title"].lower()]
print(json.dumps(items))
PY
  exit 0
fi

echo "unexpected fake gh invocation: $*" >&2
exit 1
"#;
    write_executable(&bin_dir.join("gh"), script);
}

#[tokio::test]
async fn worktree_setup_file_create_pr_lifecycle_and_github_issues_end_to_end() {
    let scratch = tempfile::tempdir().unwrap();
    let bin_dir = scratch.path().join("bin");
    let state_dir = scratch.path().join("gh-state");
    let gh_log = scratch.path().join("gh.log");
    let bare_remote = scratch.path().join("remote.git");
    let project_dir = scratch.path().join("repo");
    let non_gh_dir = scratch.path().join("plain-repo");
    let fake_home = scratch.path().join("home");
    for d in [
        &fake_home,
        &bin_dir,
        &state_dir,
        &bare_remote,
        &project_dir,
        &non_gh_dir,
    ] {
        fs::create_dir_all(d).unwrap();
    }
    fs::write(&gh_log, "").unwrap();
    install_fake_gh(&bin_dir);

    // 假的輕量 claude CLI（回應 --version 後短暫輸出並結束，不殘留子程序）。
    write_executable(
        &bin_dir.join("claude"),
        "#!/bin/sh\nif [ \"${1:-}\" = \"--version\" ]; then echo '2.1.152'; exit 0; fi\necho ready\nexit 0\n",
    );

    // 建立裸遠端與主專案倉庫（透過本機假 ssh 命令將 git@github.com:Owner/Repo.git 導向本機裸倉庫，
    // 使 `git remote get-url --push --all origin` 仍維持真實 GitHub 遠端網址）。
    let fake_ssh = scratch.path().join("fake-ssh.sh");
    write_executable(
        &fake_ssh,
        &format!(
            "#!/bin/sh\nset -eu\nshift\ncmd=$(printf '%s' \"$1\" | cut -d' ' -f1)\nexec \"$cmd\" '{}'\n",
            bare_remote.to_str().unwrap()
        ),
    );
    run_git(&bare_remote, &["init", "-q", "--bare"]);
    run_git(&project_dir, &["init", "-q", "-b", "main"]);
    run_git(&project_dir, &["config", "user.name", "Tester"]);
    run_git(
        &project_dir,
        &["config", "user.email", "tester@example.com"],
    );
    run_git(&project_dir, &["config", "commit.gpgsign", "false"]);
    run_git(
        &project_dir,
        &["config", "core.sshCommand", fake_ssh.to_str().unwrap()],
    );
    run_git(
        &project_dir,
        &["remote", "add", "origin", "git@github.com:Owner/Repo.git"],
    );
    fs::write(
        project_dir.join(".gitignore"),
        "node_modules/\n.venv/\n.env\n.env.local\n",
    )
    .unwrap();
    fs::write(project_dir.join("README.md"), "# Demo\n").unwrap();
    fs::write(project_dir.join(".env.example"), "PORT=3000\n").unwrap();
    run_git(&project_dir, &["add", "."]);
    run_git(&project_dir, &["commit", "-q", "-m", "initial main"]);
    run_git(&project_dir, &["push", "-q", "-u", "origin", "main"]);
    run_git(
        &project_dir,
        &[
            "symbolic-ref",
            "refs/remotes/origin/HEAD",
            "refs/remotes/origin/main",
        ],
    );

    // 建立 develop 分支（測試 worktree 自 develop 分出時 PR 預設對準 develop）。
    run_git(&project_dir, &["checkout", "-q", "-b", "develop"]);
    fs::write(project_dir.join("dev.txt"), "develop base\n").unwrap();
    run_git(&project_dir, &["add", "dev.txt"]);
    run_git(&project_dir, &["commit", "-q", "-m", "init develop"]);
    run_git(&project_dir, &["push", "-q", "-u", "origin", "develop"]);
    run_git(&project_dir, &["checkout", "-q", "main"]);

    // 主專案放置被忽略的 node_modules 與 .env。
    fs::create_dir_all(project_dir.join("node_modules/demo-pkg")).unwrap();
    fs::write(
        project_dir.join("node_modules/demo-pkg/index.js"),
        "export const ok = true;\n",
    )
    .unwrap();
    fs::write(project_dir.join(".env"), "SECRET_TOKEN=xyz\n").unwrap();

    // 非 GitHub 倉庫（測試 Issues unavailable 回退）。
    run_git(&non_gh_dir, &["init", "-q", "-b", "main"]);
    run_git(
        &non_gh_dir,
        &[
            "remote",
            "add",
            "origin",
            "https://gitlab.com/other/repo.git",
        ],
    );

    let orig_path = std::env::var("PATH").unwrap_or_default();
    let test_path = format!("{}:{orig_path}", bin_dir.display());
    let gh_log_env = gh_log.clone();
    let state_dir_env = state_dir.clone();
    let home_env = fake_home.clone();
    let claude_cfg_env = fake_home.join(".claude");
    let backend = TestBackend::start_watching_with(&[scratch.path()], move |cmd, _| {
        cmd.env("PATH", &test_path)
            .env("HOME", &home_env)
            .env("CLAUDE_CONFIG_DIR", &claude_cfg_env)
            .env("FAKE_GH_LOG", &gh_log_env)
            .env("FAKE_GH_STATE_DIR", &state_dir_env);
    });

    let client = reqwest::Client::new();
    let auth = format!("Bearer {}", backend.token);

    // 1. 檢查 /api/v1/info 宣告四項新能力。
    let info_resp = request_ok(&client, &auth, Method::GET, backend.api("/info"), None).await;
    for cap in ["worktreeSetup", "fileCreate", "prManage", "githubIssues"] {
        assert_eq!(info_resp["capabilities"][cap], json!(true), "missing {cap}");
    }

    // 2. 新增專案並檢查 GET/PUT /projects/{id}/worktree/setup（不自動信任 setup）。
    let proj = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/projects"),
        Some(json!({
            "name": "Repo",
            "path": project_dir.to_str().unwrap()
        })),
    )
    .await;
    let project_id = proj["id"].as_str().unwrap().to_string();

    let initial_setup = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        None,
    )
    .await;
    assert_eq!(initial_setup["candidates"]["link"], json!(["node_modules"]));
    assert_eq!(initial_setup["candidates"]["copy"], json!([".env"]));
    assert_eq!(initial_setup["trusted"], json!(true));

    let saved_setup = request_ok(
        &client,
        &auth,
        Method::PUT,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        Some(json!({
            "link": ["node_modules"],
            "copy": [".env"],
            "setup": ["echo prepared > .wt-setup-done"],
            "trustSetup": false
        })),
    )
    .await;
    assert_eq!(saved_setup["trusted"], json!(false));
    let commands_hash = saved_setup["commandsHash"].as_str().unwrap().to_string();
    assert_eq!(commands_hash.len(), 64);

    // 3. 建立帶 worktree（base = develop）的會話：未信任前 setup 不得執行，setupState == "untrusted"。
    let created_session = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/sessions"),
        Some(json!({
            "projectId": project_id,
            "agent": "claude",
            "title": "实现 PR 闭环与编辑器新建文件",
            "worktree": {
                "name": "feat-loop",
                "base": "develop"
            }
        })),
    )
    .await;
    let session_id = created_session["id"].as_str().unwrap().to_string();
    assert_eq!(
        created_session["worktree"]["setupState"],
        json!("untrusted")
    );
    assert_eq!(
        created_session["worktree"]["linked"],
        json!(["node_modules"])
    );
    assert_eq!(created_session["worktree"]["copied"], json!([".env"]));

    let wt_path = Path::new(created_session["worktree"]["path"].as_str().unwrap()).to_path_buf();
    assert!(!wt_path.join(".wt-setup-done").exists());
    assert!(wt_path.join("node_modules/demo-pkg/index.js").is_file());
    assert_eq!(
        fs::metadata(wt_path.join(".env"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );

    // 4. 錯誤的 commandsHash 回 409；sessionId 無效、不屬於該專案或沒有可用 worktree 時失敗且不得寫入信任；
    //    全部核對通過後才寫入信任並立即補跑 setup 更新狀態為 ok。
    let (bad_status, _) = request_raw(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/projects/{project_id}/worktree/setup-trust")),
        Some(json!({
            "commandsHash": "0000000000000000000000000000000000000000000000000000000000000000",
            "sessionId": session_id
        })),
    )
    .await;
    assert_eq!(bad_status, StatusCode::CONFLICT);
    assert!(!wt_path.join(".wt-setup-done").exists());

    let plain_session = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/sessions"),
        Some(json!({
            "projectId": project_id,
            "agent": "claude",
            "title": "无 worktree 的普通会话"
        })),
    )
    .await;
    let plain_session_id = plain_session["id"].as_str().unwrap();

    let (no_wt_status, _) = request_raw(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/projects/{project_id}/worktree/setup-trust")),
        Some(json!({
            "commandsHash": commands_hash,
            "sessionId": plain_session_id
        })),
    )
    .await;
    assert_eq!(no_wt_status, StatusCode::NOT_FOUND);
    let still_untrusted = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        None,
    )
    .await;
    assert_eq!(
        still_untrusted["trusted"],
        json!(false),
        "會話沒有 worktree 時不得提前寫入信任"
    );

    let (bad_uuid_status, _) = request_raw(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/projects/{project_id}/worktree/setup-trust")),
        Some(json!({
            "commandsHash": commands_hash,
            "sessionId": "not-a-valid-uuid"
        })),
    )
    .await;
    assert_eq!(bad_uuid_status, StatusCode::NOT_FOUND);
    let still_untrusted_after_uuid = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        None,
    )
    .await;
    assert_eq!(still_untrusted_after_uuid["trusted"], json!(false));

    let other_proj = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/projects"),
        Some(json!({
            "name": "OtherProject",
            "path": non_gh_dir.to_str().unwrap()
        })),
    )
    .await;
    let other_proj_id = other_proj["id"].as_str().unwrap();
    let other_proj_session = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/sessions"),
        Some(json!({
            "projectId": other_proj_id,
            "agent": "claude",
            "title": "其他项目的会话"
        })),
    )
    .await;
    let (wrong_proj_status, _) = request_raw(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/projects/{project_id}/worktree/setup-trust")),
        Some(json!({
            "commandsHash": commands_hash,
            "sessionId": other_proj_session["id"].as_str().unwrap()
        })),
    )
    .await;
    assert_eq!(wrong_proj_status, StatusCode::BAD_REQUEST);
    let still_untrusted_after_wrong_proj = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        None,
    )
    .await;
    assert_eq!(still_untrusted_after_wrong_proj["trusted"], json!(false));

    let ok_trust = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/projects/{project_id}/worktree/setup-trust")),
        Some(json!({
            "commandsHash": commands_hash,
            "sessionId": session_id
        })),
    )
    .await;
    assert_eq!(ok_trust["trusted"], json!(true));
    assert_eq!(ok_trust["setupState"], json!("ok"));
    assert_eq!(
        fs::read_to_string(wt_path.join(".wt-setup-done"))
            .unwrap()
            .trim(),
        "prepared"
    );
    // 清理測試標記檔以免影響後續 git status。
    fs::remove_file(wt_path.join(".wt-setup-done")).unwrap();

    // GET /sessions/{id}/worktree 也同步反映 setupState == "ok"。
    let wt_status = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/sessions/{session_id}/worktree")),
        None,
    )
    .await;
    assert_eq!(wt_status["setupState"], json!("ok"));

    // 後續新建的會話 worktree 自動執行已信任的 setup 命令。
    let second_session = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api("/sessions"),
        Some(json!({
            "projectId": project_id,
            "agent": "claude",
            "title": "第二个已信任会话",
            "worktree": {
                "name": "feat-auto-trusted",
                "base": "main"
            }
        })),
    )
    .await;
    assert_eq!(second_session["worktree"]["setupState"], json!("ok"));
    let second_wt_path =
        Path::new(second_session["worktree"]["path"].as_str().unwrap()).to_path_buf();
    assert!(second_wt_path.join(".wt-setup-done").is_file());

    // 5. 連接事件 WebSocket 訂閱 `g:<session_id>`，測試 PUT /sessions/{id}/file (create: true) 與即時 git 狀態推送。
    let ws_url = format!("ws://{}/api/v1/events", backend.address);
    let (mut ws, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    ws.send(Message::Text(
        json!({"type": "auth", "token": backend.token})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let _ = until_match(&mut ws, "sessions", |_| true).await;
    ws.send(Message::Text(
        json!({"type": "follow", "id": session_id, "git": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let initial_git = until_match(&mut ws, "git", |m| m["id"] == session_id).await;
    assert_eq!(initial_git["status"]["files"], json!([]));

    // 新建巢狀檔案：回 200 並立即觸發 WebSocket git 狀態更新。
    let created_body = request_ok(
        &client,
        &auth,
        Method::PUT,
        backend.api(&format!("/sessions/{session_id}/file")),
        Some(json!({
            "path": "src/editor/new_file.ts",
            "content": "export const value = 123;\n",
            "create": true
        })),
    )
    .await;
    assert!(!created_body["etag"].as_str().unwrap().is_empty());

    let pushed_git = until_match(&mut ws, "git", |m| {
        m["id"] == session_id
            && m["status"]["files"]
                .as_array()
                .is_some_and(|arr| arr.iter().any(|f| f["path"] == "src/editor/new_file.ts"))
    })
    .await;
    assert!(pushed_git["status"]["files"].is_array());

    // 重複新建同一檔案回 409；`..` 與 `.git` 回 403。
    let (dup_status, _) = request_raw(
        &client,
        &auth,
        Method::PUT,
        backend.api(&format!("/sessions/{session_id}/file")),
        Some(json!({
            "path": "src/editor/new_file.ts",
            "content": "overwrite",
            "create": true
        })),
    )
    .await;
    assert_eq!(dup_status, StatusCode::CONFLICT);

    for forbidden_path in ["../escape.txt", ".git/hooks/pre-commit"] {
        let (status, _) = request_raw(
            &client,
            &auth,
            Method::PUT,
            backend.api(&format!("/sessions/{session_id}/file")),
            Some(json!({
                "path": forbidden_path,
                "content": "bad",
                "create": true
            })),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{forbidden_path}");
    }

    // 6. 提交第一筆改動，測試單一提交 PR prefill（base 自動選 worktree.base = develop）。
    run_git(&wt_path, &["add", "src/editor/new_file.ts"]);
    run_git(
        &wt_path,
        &[
            "commit",
            "-q",
            "-m",
            "新增编辑器文件接口\n\n支持自动建立多级父目录与冲突保护。",
        ],
    );

    let prefill_one = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/sessions/{session_id}/git/pr/prefill")),
        None,
    )
    .await;
    assert_eq!(prefill_one["base"], json!("develop"));
    assert_eq!(prefill_one["bases"][0], json!("develop"));
    assert_eq!(prefill_one["commitCount"], json!(1));
    assert_eq!(prefill_one["title"], json!("新增编辑器文件接口"));
    assert_eq!(
        prefill_one["body"],
        json!("支持自动建立多级父目录与冲突保护。")
    );

    // 再提交第二筆改動，測試多筆提交 PR prefill（標題採會話標題、內容列舉各提交摘要）。
    fs::write(
        wt_path.join("src/editor/second.ts"),
        "export const two = 2;\n",
    )
    .unwrap();
    run_git(&wt_path, &["add", "src/editor/second.ts"]);
    run_git(&wt_path, &["commit", "-q", "-m", "补充状态推送通知"]);

    let prefill_two = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/sessions/{session_id}/git/pr/prefill")),
        None,
    )
    .await;
    assert_eq!(prefill_two["commitCount"], json!(2));
    assert_eq!(prefill_two["title"], json!("实现 PR 闭环与编辑器新建文件"));
    assert_eq!(
        prefill_two["body"],
        json!("- 新增编辑器文件接口\n- 补充状态推送通知")
    );

    // 7. POST /git/pr 建立草稿 PR（自動推送分支並傳入指定 base）。
    let _ = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/sessions/{session_id}/git/pr")),
        Some(json!({
            "title": prefill_two["title"],
            "body": prefill_two["body"],
            "draft": true,
            "base": "develop"
        })),
    )
    .await;

    // GET /git/pr 傳回完整新欄位與 defaultBase == "develop"。
    let pr_info = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/sessions/{session_id}/git/pr")),
        None,
    )
    .await;
    assert_eq!(pr_info["available"], json!(true));
    assert_eq!(pr_info["defaultBase"], json!("develop"));
    assert_eq!(pr_info["pr"]["number"], json!(57));
    assert_eq!(pr_info["pr"]["draft"], json!(true));
    assert_eq!(pr_info["pr"]["baseRef"], json!("develop"));
    assert_eq!(pr_info["pr"]["headRef"], json!("tap/feat-loop"));
    assert_eq!(pr_info["pr"]["mergeState"], json!("DRAFT"));
    assert_eq!(pr_info["pr"]["body"], prefill_two["body"]);

    // 8. PATCH /git/pr：修改標題／描述並轉為可合併（ready）。
    let patched_pr = request_ok(
        &client,
        &auth,
        Method::PATCH,
        backend.api(&format!("/sessions/{session_id}/git/pr")),
        Some(json!({
            "title": "更新后的 PR 标题",
            "body": "更新后的 PR 描述",
            "draft": false
        })),
    )
    .await;
    assert_eq!(patched_pr["info"]["pr"]["title"], json!("更新后的 PR 标题"));
    assert_eq!(patched_pr["info"]["pr"]["body"], json!("更新后的 PR 描述"));
    assert_eq!(patched_pr["info"]["pr"]["draft"], json!(false));
    assert_eq!(patched_pr["info"]["pr"]["mergeState"], json!("CLEAN"));

    // 9. GET /git/pr/checks/log：讀取當前倉庫失敗日誌（ANSI 剝離＋200 行截斷），跨倉庫網址回 400。
    let log_ok = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!(
            "/sessions/{session_id}/git/pr/checks/log?url=https://github.com/Owner/Repo/actions/runs/998877/job/112233&name=CI%20/%20cargo-test"
        )),
        None,
    )
    .await;
    assert_eq!(log_ok["runId"], json!("998877"));
    assert_eq!(log_ok["jobId"], json!("112233"));
    assert_eq!(log_ok["name"], json!("CI / cargo-test"));
    assert_eq!(log_ok["truncated"], json!(true));
    let log_text = log_ok["log"].as_str().unwrap();
    assert!(!log_text.contains("\x1b"));
    assert!(log_text.contains("FAILED-STEP line 234"));
    assert_eq!(log_text.lines().count(), 200);

    // `--log-failed` 為空時自動退回 `gh run view`。
    fs::write(state_dir.join("empty_failed_log"), "1").unwrap();
    let log_fallback = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!(
            "/sessions/{session_id}/git/pr/checks/log?url=https://github.com/Owner/Repo/actions/runs/998877"
        )),
        None,
    )
    .await;
    assert!(log_fallback["log"]
        .as_str()
        .unwrap()
        .contains("FALLBACK-SUMMARY"));

    let (cross_status, _) = request_raw(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!(
            "/sessions/{session_id}/git/pr/checks/log?url=https://github.com/Evil/Other/actions/runs/998877"
        )),
        None,
    )
    .await;
    assert_eq!(cross_status, StatusCode::BAD_REQUEST);

    // 10. POST /git/pr/state：關閉與重新開啟 PR。
    let closed_pr = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/sessions/{session_id}/git/pr/state")),
        Some(json!({"action": "close"})),
    )
    .await;
    assert_eq!(closed_pr["info"]["pr"]["state"], json!("closed"));

    let reopened_pr = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/sessions/{session_id}/git/pr/state")),
        Some(json!({"action": "reopen"})),
    )
    .await;
    assert_eq!(reopened_pr["info"]["pr"]["state"], json!("open"));

    // 11. POST /git/pr/merge：本機有未推送提交（ahead > 0）時回 409；推送後安全合併（不帶 --delete-branch）並刪除遠端分支。
    fs::write(
        wt_path.join("src/editor/unpushed.ts"),
        "export const x = 1;\n",
    )
    .unwrap();
    run_git(&wt_path, &["add", "src/editor/unpushed.ts"]);
    run_git(&wt_path, &["commit", "-q", "-m", "本地未推送提交"]);

    let (blocked_status, _) = request_raw(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/sessions/{session_id}/git/pr/merge")),
        Some(json!({"method": "squash", "deleteBranch": true})),
    )
    .await;
    assert_eq!(blocked_status, StatusCode::CONFLICT);

    run_git(&wt_path, &["push", "-q", "origin", "HEAD"]);
    assert!(!run_git(&bare_remote, &["branch", "--list", "tap/feat-loop"]).is_empty());

    let merged_body = request_ok(
        &client,
        &auth,
        Method::POST,
        backend.api(&format!("/sessions/{session_id}/git/pr/merge")),
        Some(json!({"method": "squash", "deleteBranch": true})),
    )
    .await;
    assert_eq!(merged_body["message"], json!("已合并 PR"));
    assert_eq!(merged_body["info"]["pr"]["state"], json!("merged"));
    // 遠端分支已透過 `git push origin --delete` 移除，且假 gh 從未收到 `--delete-branch`。
    assert!(run_git(&bare_remote, &["branch", "--list", "tap/feat-loop"]).is_empty());
    let recorded_gh = fs::read_to_string(&gh_log).unwrap();
    assert!(!recorded_gh.contains("--delete-branch"), "{recorded_gh}");

    // 12. GET /projects/{id}/github/issues：正常查詢、關鍵字搜尋，以及非 GitHub 專案的 available: false 回退。
    let issues_all = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!(
            "/projects/{project_id}/github/issues?state=open&limit=10"
        )),
        None,
    )
    .await;
    assert_eq!(issues_all["available"], json!(true));
    assert_eq!(issues_all["issues"].as_array().unwrap().len(), 2);
    assert_eq!(issues_all["issues"][0]["author"], json!("octocat"));

    let issues_filtered = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!(
            "/projects/{project_id}/github/issues?state=closed&q=worktree&limit=5"
        )),
        None,
    )
    .await;
    assert_eq!(issues_filtered["issues"].as_array().unwrap().len(), 1);
    assert_eq!(issues_filtered["issues"][0]["number"], json!(101));
    assert_eq!(issues_filtered["issues"][0]["state"], json!("CLOSED"));

    let non_gh_id = other_proj_id;
    let unavail_body = request_ok(
        &client,
        &auth,
        Method::GET,
        backend.api(&format!("/projects/{non_gh_id}/github/issues")),
        None,
    )
    .await;
    assert_eq!(unavail_body["available"], json!(false));
    assert_eq!(unavail_body["issues"], json!([]));

    // 13. 清空 worktree 設定時自動從 tap-code.json 移除 `"worktree"` 鍵。
    let cleared = request_ok(
        &client,
        &auth,
        Method::PUT,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        Some(json!({"link": [], "copy": [], "setup": []})),
    )
    .await;
    assert_eq!(cleared["config"]["link"], json!([]));
    let raw_tap_json: Value =
        serde_json::from_str(&fs::read_to_string(project_dir.join("tap-code.json")).unwrap())
            .unwrap();
    assert!(raw_tap_json.get("worktree").is_none(), "{raw_tap_json}");

    // 14. HTTP 連線在環境準備期間中斷後，後端仍會把會話建立完成並透過 WebSocket 推送到會話清單。
    let disc_started = scratch.path().join("http-disc-started");
    let disc_release = scratch.path().join("http-disc-release");
    let _ = request_ok(
        &client,
        &auth,
        Method::PUT,
        backend.api(&format!("/projects/{project_id}/worktree/setup")),
        Some(json!({
            "link": [],
            "copy": [],
            "setup": [format!(
                "touch '{}' && while [ ! -f '{}' ]; do sleep 0.02; done",
                disc_started.to_str().unwrap(),
                disc_release.to_str().unwrap()
            )],
            "trustSetup": true
        })),
    )
    .await;

    let post_url = backend.api("/sessions");
    let auth_copy = auth.clone();
    let proj_copy = project_id.clone();
    let inflight = tokio::spawn(async move {
        let short_client = reqwest::Client::new();
        let payload = json!({
            "projectId": proj_copy,
            "agent": "claude",
            "title": "连接中断仍建完的会话",
            "worktree": {
                "name": "feat-http-disconnect",
                "base": "main"
            }
        });
        let _ = short_client
            .post(post_url)
            .header("authorization", auth_copy)
            .header("content-type", "application/json")
            .body(payload.to_string())
            .send()
            .await;
    });

    let wait_deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while !disc_started.exists() {
        assert!(
            std::time::Instant::now() < wait_deadline,
            "timed out waiting for http-disc-started"
        );
        tokio::time::sleep(std::time::Duration::from_millis(15)).await;
    }
    // 中斷客戶端 HTTP 請求連線，接著放行初始化命令。
    inflight.abort();
    let _ = inflight.await;
    fs::write(&disc_release, "done").unwrap();

    let pushed_session = until_match(&mut ws, "session", |m| {
        m["session"]["title"] == "连接中断仍建完的会话"
    })
    .await;
    assert_eq!(
        pushed_session["session"]["worktree"]["name"],
        json!("feat-http-disconnect")
    );
    assert_eq!(
        pushed_session["session"]["worktree"]["setupState"],
        json!("ok")
    );
}
