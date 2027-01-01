//! 「互动式卡片」的說明帶進 CLI（sessions/ui_cards.rs）：用真的 tap-code-server 與假的 Claude Code、Codex、Antigravity，
//! 核對它們實際收到的啟動參數。開關關著、插件停用、版本不足、Codex 已有同名設定、團隊成員時，參數逐字不變。

use crate::common::TestBackend;
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

/// 假的 CLI：`--version` 印版本；其他時候把收到的參數寫進 `<會話>.args`（先寫暫存檔再改名），然後留在原地。
#[cfg(unix)]
const FAKE: &str = r#"#!/bin/sh
if [ "${1:-}" = "--version" ]; then echo "VERSION"; exit 0; fi
out="$UI_CARDS_TEST_ARGS/$TAP_CODE_SESSION"
printf '%s\0' "$@" > "$out.part"
mv "$out.part" "$out.args"
while :; do sleep 1; done
"#;

#[cfg(windows)]
const FAKE_WIN_RS: &str = r#"
use std::{env, fs, io::Write, thread, time::Duration};
const MARKER: &[u8] = b"\0TAP_FAKE_CLI_VER:";
fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("--version") {
        let exe = env::current_exe().unwrap();
        let bytes = fs::read(exe).unwrap();
        if let Some(pos) = bytes.windows(MARKER.len()).rposition(|w| w == MARKER) {
            let ver = String::from_utf8_lossy(&bytes[pos + MARKER.len()..]);
            println!("{ver}");
        }
        return;
    }
    let dir = env::var_os("UI_CARDS_TEST_ARGS").unwrap();
    let session = env::var("TAP_CODE_SESSION").unwrap();
    let base = std::path::Path::new(&dir).join(session);
    let part = base.with_extension("part");
    let out = base.with_extension("args");
    let mut buf = Vec::new();
    for a in &args {
        buf.extend_from_slice(a.as_bytes());
        buf.push(0);
    }
    let mut f = fs::File::create(&part).unwrap();
    f.write_all(&buf).unwrap();
    drop(f);
    fs::rename(&part, &out).unwrap();
    loop {
        thread::sleep(Duration::from_secs(1));
    }
}
"#;

/// 恢復用的對話 ID。
const CONVERSATION: &str = "0b5a1c1e-7a52-4f0e-9d3c-5f2f6b1f0c11";

const CLIS: [(&str, &str); 3] = [
    ("claude", "2.1.354 (Claude Code)"),
    ("codex", "codex-cli 0.179.0"),
    ("agy", "1.6.4"),
];

#[cfg(unix)]
fn install_cli(bin: &Path, name: &str, version: &str) {
    use std::os::unix::fs::PermissionsExt;
    let path = bin.join(name);
    // 換一個新檔案：執行內核照檔案的大小與修改時間記著版本。
    let _ = fs::remove_file(&path);
    fs::write(&path, FAKE.replace("VERSION", version)).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    // 剛寫好的腳本可能還在別的執行緒 fork 出去的寫入代號裡（ETXTBSY），等到執行得了。
    let start = Instant::now();
    while let Err(error) = Command::new(&path)
        .arg("--version")
        .stdout(Stdio::null())
        .status()
    {
        assert!(
            error.kind() == std::io::ErrorKind::ExecutableFileBusy
                && start.elapsed() < Duration::from_secs(30),
            "{error}"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[cfg(windows)]
fn fake_cli_template() -> &'static [u8] {
    use std::sync::OnceLock;
    static TEMPLATE: OnceLock<Vec<u8>> = OnceLock::new();
    TEMPLATE.get_or_init(|| {
        let dir = std::env::temp_dir().join(format!(
            "tap-ui-cards-fake-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        let src = dir.join("fake.rs");
        let exe = dir.join("fake.exe");
        fs::write(&src, FAKE_WIN_RS).unwrap();
        let status = Command::new("rustc")
            .args(["-O", "--edition=2021"])
            .arg(&src)
            .arg("-o")
            .arg(&exe)
            .status()
            .expect("rustc available for fake CLI");
        assert!(status.success(), "compile fake CLI");
        let bytes = fs::read(&exe).unwrap();
        let _ = fs::remove_dir_all(&dir);
        bytes
    })
}

#[cfg(windows)]
fn install_cli(bin: &Path, name: &str, version: &str) {
    let path = bin.join(format!("{name}.exe"));
    if path.exists() && fs::remove_file(&path).is_err() {
        // Windows 正在執行的 .exe 不能直接刪除或覆寫，但可同目錄改名讓出原路徑。
        let retired = bin.join(format!(
            "{name}.retired-{}.exe",
            uuid::Uuid::new_v4().simple()
        ));
        fs::rename(&path, retired).unwrap();
    }
    let mut bytes = fake_cli_template().to_vec();
    bytes.extend_from_slice(b"\0TAP_FAKE_CLI_VER:");
    bytes.extend_from_slice(version.as_bytes());
    fs::write(&path, bytes).unwrap();
    let status = Command::new(&path)
        .arg("--version")
        .stdout(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success());
}

struct Lab {
    backend: TestBackend,
    client: reqwest::Client,
    root: tempfile::TempDir,
    project: String,
}

impl Lab {
    async fn start() -> Self {
        let root = tempfile::tempdir().unwrap();
        let path = |name: &str| root.path().join(name);
        for dir in ["home", "bin", "args", "app", "claude", "codex"] {
            fs::create_dir_all(path(dir)).unwrap();
        }
        for (name, version) in CLIS {
            install_cli(&path("bin"), name, version);
        }
        let plugin = path("plugins/default/ui-cards");
        fs::create_dir_all(plugin.join("dist")).unwrap();
        fs::copy(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../plugins/default/ui-cards/plugin.json"),
            plugin.join("plugin.json"),
        )
        .unwrap();
        fs::write(plugin.join("dist/main.js"), "").unwrap();
        let search = {
            let mut dirs = vec![path("bin")];
            #[cfg(unix)]
            {
                dirs.push(PathBuf::from("/usr/bin"));
                dirs.push(PathBuf::from("/bin"));
            }
            #[cfg(windows)]
            if let Some(sys) = std::env::var_os("SystemRoot") {
                dirs.push(PathBuf::from(&sys).join("System32"));
                dirs.push(PathBuf::from(sys));
            }
            std::env::join_paths(dirs).unwrap()
        };
        let backend = TestBackend::start_watching_with(&[root.path()], |command, _| {
            command
                .env("HOME", path("home"))
                .env("USERPROFILE", path("home"))
                .env("PATH", &search)
                .env("CLAUDE_CONFIG_DIR", path("claude"))
                .env("CODEX_HOME", path("codex"))
                .env("TAP_CODE_PLUGINS_DIR", path("plugins"))
                .env("UI_CARDS_TEST_ARGS", path("args"))
                .env("TAP_CODE_TEST_ADMISSION_AMPLE", "1");
        });
        let mut lab = Self {
            backend,
            client: reqwest::Client::new(),
            root,
            project: String::new(),
        };
        let app = lab.root.path().join("app");
        let project = lab
            .ok("POST", "/projects", json!({ "name": "应用", "path": app }))
            .await;
        lab.project = project["id"].as_str().unwrap().into();
        lab
    }

    async fn send(&self, method: &str, path: &str, body: Value) -> (u16, Value) {
        let mut request = self
            .client
            .request(method.parse().unwrap(), self.backend.api(path))
            .bearer_auth(&self.backend.token);
        if method != "GET" {
            request = request
                .header("Content-Type", "application/json")
                .body(body.to_string());
        }
        let answer = request.send().await.unwrap();
        let status = answer.status().as_u16();
        let text = answer.text().await.unwrap();
        let value = serde_json::from_str(&text).unwrap_or(Value::String(text));
        (status, value)
    }

    async fn ok(&self, method: &str, path: &str, body: Value) -> Value {
        let (status, value) = self.send(method, path, body).await;
        assert!(status < 300, "{method} {path}: {status} {value}");
        value
    }

    async fn switch(&self, id: &str, enabled: bool) -> (u16, Value) {
        self.send(
            "PUT",
            &format!("/ui-cards/agents/{id}"),
            json!({ "enabled": enabled }),
        )
        .await
    }

    async fn row(&self, id: &str) -> Value {
        let rows = self.ok("GET", "/ui-cards/agents", Value::Null).await;
        let found = rows.as_array().unwrap().iter().find(|row| row["id"] == id);
        found.unwrap().clone()
    }

    /// 等這個會話的假 CLI 寫下它收到的參數；會話自己的 ID 與對話 ID 每次不同，換成固定的字。
    async fn received(&self, session: &str) -> Vec<String> {
        let file = self.root.path().join(format!("args/{session}.args"));
        let start = Instant::now();
        while !file.is_file() {
            assert!(
                start.elapsed() < Duration::from_secs(30),
                "{session} 沒有啟動"
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let text = fs::read_to_string(file).unwrap();
        let mut args: Vec<String> = text
            .split_terminator('\0')
            .map(|arg| arg.replace(session, "SESSION"))
            .collect();
        if let Some(at) = args.iter().position(|arg| arg == "--session-id") {
            args[at + 1] = "CONVERSATION".into();
        }
        args
    }

    /// 開一個會話，傳回會話 ID 與 CLI 收到的參數。
    async fn open(
        &self,
        agent: &str,
        args: &[&str],
        replaces: Option<&str>,
    ) -> (String, Vec<String>) {
        let info = self
            .ok(
                "POST",
                "/sessions",
                json!({ "projectId": self.project, "agent": agent, "args": args, "replaces": replaces }),
            )
            .await;
        let id = info["id"].as_str().unwrap().to_string();
        // 帶進去的說明不寫進會話存的參數：恢復時才不會重複。
        assert!(!info["args"].to_string().contains("ui-cards"), "{info}");
        let received = self.received(&id).await;
        (id, received)
    }

    async fn stop(&self, session: &str) {
        let path = format!("/sessions/{session}/terminate");
        self.ok("POST", &path, json!({})).await;
        // 還沒結束時恢復同一段對話，會沿用原本的會話而不重新啟動。
        let start = Instant::now();
        loop {
            let info = self
                .ok("GET", &format!("/sessions/{session}"), Value::Null)
                .await;
            if info["status"] != "running" {
                return;
            }
            assert!(
                start.elapsed() < Duration::from_secs(30),
                "{session} 沒有結束"
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }

    fn guide(&self, id: &str) -> PathBuf {
        let data = self.backend.data_dir().canonicalize().unwrap();
        #[cfg(windows)]
        let data = {
            let s = data.to_string_lossy();
            if let Some(rest) = s.strip_prefix(r"\\?\") {
                if !rest.starts_with(r"UNC\") {
                    PathBuf::from(rest)
                } else {
                    data
                }
            } else {
                data
            }
        };
        data.join("agent-guides").join("ui-cards").join(id)
    }

    /// 拿掉說明那一組（旗標與值），傳回剩下的；沒有或不只一組時測試失敗。
    fn without_guide(&self, id: &str, args: &[String]) -> Vec<String> {
        let folder = self.guide(id).display().to_string();
        let escaped = folder.replace('\\', "\\\\");
        let at: Vec<_> = (0..args.len())
            .filter(|at| args[*at].contains(&folder) || args[*at].contains(&escaped))
            .collect();
        assert_eq!(at.len(), 1, "{id}: {args:?}");
        let flag = match id {
            "claude" => "--plugin-dir",
            "codex" => "-c",
            _ => "--add-dir",
        };
        assert_eq!(args[at[0] - 1], flag, "{args:?}");
        let mut rest = args.to_vec();
        rest.drain(at[0] - 1..=at[0]);
        rest
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn the_guide_reaches_each_cli_by_default_and_stops_with_the_switch_or_the_plugin() {
    let lab = Lab::start().await;
    let info = lab.ok("GET", "/info", Value::Null).await;
    assert_eq!(info["capabilities"]["uiCardsAgents"], true);
    let rows = lab.ok("GET", "/ui-cards/agents", Value::Null).await;
    assert_eq!(rows.as_array().unwrap().len(), 3);
    for (id, _) in CLIS {
        let row = lab.row(id).await;
        assert_eq!(
            (&row["enabled"], &row["problem"]),
            (&json!(true), &Value::Null),
            "{row}"
        );
        let user: &[&str] = match id {
            "claude" => &["--plugin-dir", "/tmp/mine"],
            "codex" => &["-c", "model=\"mine\""],
            _ => &["--add-dir", "/tmp/mine"],
        };
        // 恢復同一段對話的參數，跟頁面送的一樣。
        let flag = match id {
            "claude" => "--resume",
            "codex" => "resume",
            _ => "--conversation",
        };
        let resume = [user, &[flag, CONVERSATION]].concat();
        // 插件預先裝好、開關預設開啟：什麼都沒設過就帶說明。
        let (_, fresh) = lab.open(id, user, None).await;

        assert_eq!(lab.switch(id, false).await.0, 200);
        let (first, before) = lab.open(id, user, None).await;
        assert_eq!(lab.without_guide(id, &fresh), before);
        assert!(
            !before.iter().any(|arg| arg.contains("ui-cards")),
            "{before:?}"
        );

        lab.stop(&first).await;
        let (session, resumed_before) = lab.open(id, &resume, Some(&first)).await;
        assert!(resumed_before.iter().any(|arg| arg == CONVERSATION));
        lab.stop(&session).await;

        // 開關打開但插件已卸載：跟關著時逐字相同。
        lab.ok("DELETE", "/plugins/ui-cards", Value::Null).await;
        assert_eq!(lab.switch(id, true).await.0, 200);
        assert_eq!(lab.row(id).await["enabled"], true);
        assert_eq!(lab.open(id, user, None).await.1, before);

        // 插件在作用：只多說明那一組，使用者自己的同名參數與其餘的都在。
        lab.ok("POST", "/plugins/ui-cards/install", json!({})).await;
        let (session, on) = lab.open(id, user, None).await;
        assert_eq!(lab.without_guide(id, &on), before);
        assert!(lab.guide(id).is_dir());

        // 停止後恢復：照現在的開關重新帶，只有一組。
        lab.stop(&session).await;
        let (again, resumed) = lab.open(id, &resume, Some(&session)).await;
        assert_eq!(lab.without_guide(id, &resumed), resumed_before);

        // 關掉再恢復：不帶。
        assert_eq!(lab.switch(id, false).await.0, 200);
        lab.stop(&again).await;
        let (_, off) = lab.open(id, &resume, Some(&again)).await;
        assert_eq!(off, resumed_before);

        // 開著但插件停用：不帶。
        assert_eq!(lab.switch(id, true).await.0, 200);
        lab.ok("PATCH", "/plugins/ui-cards", json!({ "enabled": false }))
            .await;
        assert_eq!(lab.open(id, user, None).await.1, before);
        lab.ok("PATCH", "/plugins/ui-cards", json!({ "enabled": true }))
            .await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn an_old_cli_or_an_occupied_setting_is_explained_and_changes_nothing() {
    let lab = Lab::start().await;
    for id in ["agy", "codex"] {
        assert_eq!(lab.switch(id, false).await.0, 200);
    }
    let (_, agy) = lab.open("agy", &[], None).await;
    let (_, codex) = lab.open("codex", &[], None).await;
    for id in ["agy", "codex"] {
        assert_eq!(lab.switch(id, true).await.0, 200);
    }

    // 打開之後換成舊版：不帶，設定頁寫明要哪一版。
    install_cli(&lab.root.path().join("bin"), "agy", "1.5.26");
    assert_eq!(
        lab.row("agy").await["problem"],
        "需要 1.5.32 或更高版本，当前为 1.5.26"
    );
    assert_eq!(lab.open("agy", &[], None).await.1, agy);

    // Codex 已有同名設定：不帶，也不把內容交給頁面。
    let config = lab.root.path().join("codex/config.toml");
    fs::write(&config, "developer_instructions = \"私人内容\"\n").unwrap();
    let row = lab.row("codex").await;
    assert_eq!(
        row["problem"],
        "Codex 配置已设置 developer_instructions，为避免覆盖，不会加入卡片说明"
    );
    assert!(!row.to_string().contains("私人内容"));
    assert_eq!(lab.open("codex", &[], None).await.1, codex);
    // 不能用時不收「打開」，關掉照收。
    assert_eq!(lab.switch("codex", false).await.0, 200);
    let (status, error) = lab.switch("codex", true).await;
    assert_eq!(status, 400, "{error}");
    fs::remove_file(config).unwrap();

    // 只有這個專案設了：設定頁可以打開，這個專案的會話不帶。
    assert_eq!(lab.switch("codex", true).await.0, 200);
    let project = lab.root.path().join("app/.codex");
    fs::create_dir_all(&project).unwrap();
    fs::write(
        project.join("config.toml"),
        "developer_instructions = 'x'\n",
    )
    .unwrap();
    assert_eq!(lab.row("codex").await["problem"], Value::Null);
    assert_eq!(lab.open("codex", &[], None).await.1, codex);
    fs::remove_dir_all(project).unwrap();
    let (_, on) = lab.open("codex", &[], None).await;
    assert_eq!(lab.without_guide("codex", &on), codex);
}

#[tokio::test(flavor = "multi_thread")]
async fn team_leaders_get_the_guide_and_members_do_not() {
    let lab = Lab::start().await;
    let member =
        |name: &str| json!({ "displayName": name, "agent": "claude", "useWorktree": false });
    let team = lab
        .ok(
            "POST",
            "/teams",
            json!({
                "projectId": lab.project, "name": "小队", "autoWorktree": false,
                "members": [member("统筹"), member("成员")],
            }),
        )
        .await;
    let mut received = Vec::new();
    for seat in team["members"].as_array().unwrap() {
        let path = format!(
            "/teams/{}/members/{}/wake",
            team["id"].as_str().unwrap(),
            seat["sessionId"].as_str().unwrap()
        );
        let woken = lab.ok("POST", &path, json!({})).await;
        received.push(lab.received(woken["sessionId"].as_str().unwrap()).await);
    }
    let folder = lab.guide("claude").display().to_string();
    let carried = |args: &[String]| args.iter().filter(|arg| **arg == folder).count();
    assert_eq!(carried(&received[0]), 1, "{:?}", received[0]);
    assert_eq!(carried(&received[1]), 0, "{:?}", received[1]);
}
