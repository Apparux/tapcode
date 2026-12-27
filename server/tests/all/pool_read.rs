//! 兩個隔離 Core、真的配對與 Git。只使用本測試臨時資料庫產生的憑據。
use crate::{
    common::TestBackend,
    servers::{pair_at, settled},
};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs, io,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Command, Stdio},
    time::Duration,
};
use tap_code_server::{
    pool::frame::{self, Frame, Open, Ready},
    storage::Store,
};
use tokio::{
    net::UnixStream,
    time::{timeout, Instant},
};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Error};

const WAIT: Duration = Duration::from_secs(30);

pub(super) struct Lab {
    pub(super) a: TestBackend,
    pub(super) b: TestBackend,
    pub(super) root: tempfile::TempDir,
    client: reqwest::Client,
    pub(super) server: String,
    pub(super) backend: String,
    pub(super) device: String,
    pub(super) secret: String,
    pub(super) token: String,
    pub(super) share: String,
}

pub(super) fn quote(path: &Path) -> String {
    format!("'{}'", path.to_str().unwrap().replace('\'', "'\"'\"'"))
}

impl Lab {
    pub(super) async fn new(grant: bool) -> Self {
        Self::with_limits(grant, None).await
    }

    pub(super) async fn with_limits(grant: bool, limits: Option<(u64, u64)>) -> Self {
        Self::configured(grant, limits, false).await
    }

    pub(super) async fn configured(
        grant: bool,
        limits: Option<(u64, u64)>,
        fast_poll: bool,
    ) -> Self {
        Self::build(grant, limits, fast_poll, false, None).await
    }

    /// B 在「服务器」貼上 A 的訪問凭据添加 A（不用配對碼）；B 自動換成 A 另發的裝置之後與配對的一樣。
    pub(super) async fn by_token(grant: bool) -> Self {
        Self::build(grant, None, false, true, None).await
    }

    /// `address`：B 用來連 A 的網址（例如經測試裡的轉發），沒給時直連 A。
    pub(super) async fn build(
        grant: bool,
        limits: Option<(u64, u64)>,
        fast_poll: bool,
        by_token: bool,
        address: Option<Box<dyn FnOnce(&TestBackend) -> String + Send>>,
    ) -> Self {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        fs::create_dir(&home).unwrap();
        let bin = root.path().join("observe-git");
        fs::create_dir(&bin).unwrap();
        let real_git = tap_code_server::pool::shadow::git_binary_and_path().0;
        let observer = bin.join("git");
        // 只在合成目錄中攔下 Git；標記記錄這個測試擁有的程序組，不影響其他 Git。
        let gate = |when: &str| {
            let path = root.path().join(format!("receive-{when}"));
            format!("if [ -f {flag} ]; then\n  : > {seen}\n  n=0\n  while [ -f {flag} ] && [ \"$n\" -lt 1200 ]; do sleep .025; n=$((n+1)); done\nfi\n",
                flag=quote(&path), seen=quote(&path.with_extension("seen")))
        };
        fs::write(&observer, format!("#!/bin/sh\nservice() {{ while [ \"$1\" = -c ]; do shift 2; done; printf %s \"$1\"; }}\ncase \"$(service \"$@\")\" in\nupload-pack) echo $$ >> {groups}; env >> {env}\n  {upload}\n  ;;\nreceive-pack)\n  echo $$ >> {groups}\n  {before}\n  if [ -f {after_flag} ]; then\n    {git} \"$@\"\n    rc=$?\n    {after}\n    exit \"$rc\"\n  fi ;;\nesac\nexec {git} \"$@\"\n",
            groups=quote(&root.path().join("groups")), env=quote(&root.path().join("service-env")), git=quote(&real_git),
            upload=gate("upload"), before=gate("before"), after=gate("after"), after_flag=quote(&root.path().join("receive-after")))).unwrap();
        fs::set_permissions(&observer, fs::Permissions::from_mode(0o700)).unwrap();
        let config = |cmd: &mut Command| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &home)
                .env("XDG_CONFIG_HOME", &home)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        };
        let a = TestBackend::start_watching_with(&[root.path()], |cmd, _| {
            Self::configure_a(cmd, root.path());
            if let Some((file, share)) = limits {
                cmd.env("TAP_CODE_POOL_MAX_FILE_MB", file.to_string())
                    .env("TAP_CODE_POOL_MAX_SHARE_MB", share.to_string());
            }
        });
        let b = TestBackend::start_watching_with(&[root.path()], |cmd, _| {
            config(cmd);
            if fast_poll {
                cmd.env("TAP_CODE_POOL_FETCH_INTERVAL_SECS", "2");
            }
        });
        let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
        let url = address.map_or_else(|| a.url(), |address| address(&a));
        let server = if by_token {
            let added = client
                .post(b.api("/servers"))
                .bearer_auth(&b.token)
                .header("content-type", "application/json")
                .body(json!({"url":a.url(),"token":a.token}).to_string())
                .send()
                .await
                .unwrap();
            assert_eq!(added.status().as_u16(), 200);
            let added: Value = serde_json::from_slice(&added.bytes().await.unwrap()).unwrap();
            assert_eq!(added["state"], "online", "{added}");
            added["id"].as_str().unwrap().to_owned()
        } else {
            let (server, _, _) = pair_at(&client, &b, &a, &url).await;
            let paired = settled(&client, &b, &server).await;
            assert_eq!(paired["state"], "online");
            server
        };
        let store_b = Store::open(b.data_dir()).unwrap();
        let backend = store_b.backend_id().unwrap();
        let secret = store_b.server_secret(&server).unwrap().unwrap();
        let store_a = Store::open(a.data_dir()).unwrap();
        let credential = store_a.authenticate(&secret).unwrap();
        assert!(credential.device);
        let path = root.path().join("source");
        fs::create_dir(&path).unwrap();
        fs::write(path.join("hello.txt"), "v1\n").unwrap();
        let mut lab = Lab {
            a,
            b,
            root,
            client,
            server,
            backend,
            device: credential.id,
            token: credential.token_id,
            secret,
            share: String::new(),
        };
        let end = Instant::now() + WAIT;
        loop {
            let peers = lab.a_call(Method::GET, "/pool/peers", None).await.1;
            if peers["peers"].as_array().is_some_and(|peers| {
                peers
                    .iter()
                    .any(|peer| peer["backendId"] == lab.backend && peer["deviceValid"] == true)
            }) {
                break;
            }
            assert!(Instant::now() < end, "配对后未自动登记");
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        let peers = if grant { vec![&lab.backend] } else { vec![] };
        let (code, created) = lab
            .a_call(
                Method::POST,
                "/pool/shares",
                Some(json!({"path":path,"peers":peers})),
            )
            .await;
        assert_eq!(code, 200, "{created}");
        lab.share = created["id"].as_str().unwrap().into();
        // B 沒有共享也沒有副本：預設開啟也不寫 helper、不開本機端點。
        let data = lab.b.data_dir().canonicalize().unwrap();
        assert!(
            !data.join("bin/git-remote-tap-pool").exists(),
            "B 未使用时写了 helper"
        );
        assert!(
            !tap_code_server::sockets::fitted(&data.join("pool.sock")).exists(),
            "B 未使用时开了本机端点"
        );
        lab.browse().await;
        lab
    }

    /// B 問 A 的共享清單（B 的新建會話頁與「共享文件夹」頁都會問）：有共享給 B 時，B 才啟動本機端點。
    pub(super) async fn browse(&self) -> Value {
        let (code, listing) = self
            .b_call(
                Method::GET,
                &format!("/pool/servers/{}/available", self.server),
                None,
            )
            .await;
        assert_eq!(code, 200, "{listing}");
        listing
    }

    pub(super) fn configure_a(cmd: &mut Command, root: &Path) {
        let paths = std::env::join_paths(
            std::iter::once(root.join("observe-git"))
                .chain(std::env::split_paths(&std::env::var_os("PATH").unwrap())),
        )
        .unwrap();
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", root.join("home"))
            .env("XDG_CONFIG_HOME", root.join("home"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("PATH", paths);
    }

    pub(super) async fn request(
        &self,
        host: &TestBackend,
        method: Method,
        path: &str,
        token: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        let mut req = self
            .client
            .request(method, host.api(path))
            .bearer_auth(token)
            .header("user-agent", "Tap-Code/test");
        if let Some(body) = body {
            req = req
                .header("content-type", "application/json")
                .body(body.to_string());
        }
        let response = req.send().await.unwrap();
        let status = response.status().as_u16();
        let bytes = response.bytes().await.unwrap();
        assert!(
            !String::from_utf8_lossy(&bytes).contains(&self.secret),
            "回應包含配對憑據"
        );
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    pub(super) async fn a_call(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        self.request(&self.a, method, path, &self.a.token, body)
            .await
    }

    pub(super) async fn b_call(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        self.request(&self.b, method, path, &self.b.token, body)
            .await
    }

    pub(super) fn open(&self, local: bool) -> Open {
        Open {
            branches: false,
            v: frame::VERSION,
            service: "git-upload-pack".into(),
            folder: self.share.clone(),
            git_protocol: Some("version=0".into()),
            window: frame::MIN_WINDOW,
            session: None,
            server: local.then(|| self.server.clone()),
            via: None,
        }
    }

    pub(super) async fn local(&self) -> UnixStream {
        let path = tap_code_server::sockets::fitted(&self.b.data_dir().join("pool.sock"));
        let end = Instant::now() + WAIT;
        loop {
            if let Ok(socket) = UnixStream::connect(&path).await {
                return socket;
            }
            assert!(Instant::now() < end, "本机端点未启动");
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    }

    async fn active(&self) -> UnixStream {
        let mut local = self.local().await;
        frame::write_frame(&mut local, &Frame::Open(self.open(true)))
            .await
            .unwrap();
        let frame = read(&mut local).await;
        assert!(
            matches!(frame, Some(Frame::Ready(Ready { .. }))),
            "{frame:?}"
        );
        // 確定 git 已寫出公告、正在等待輸入；撤銷發生在服務程序存活時。
        assert!(matches!(read(&mut local).await, Some(Frame::Data(_))));
        assert!(self.groups().iter().any(|&group| group_alive(group)));
        local
    }

    pub(super) fn groups(&self) -> Vec<i32> {
        fs::read_to_string(self.root.path().join("groups"))
            .unwrap_or_default()
            .lines()
            .map(|line| line.parse().unwrap())
            .collect()
    }

    pub(super) async fn clean_groups(&self) {
        let groups = self.groups();
        let end = Instant::now() + WAIT;
        while groups.iter().any(|&group| group_alive(group)) {
            assert!(Instant::now() < end, "共享程序组未退出：{groups:?}");
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    }

    pub(super) fn git_command(&self, cwd: &Path) -> tokio::process::Command {
        let paths = std::env::join_paths(
            std::env::split_paths(&std::env::var_os("PATH").unwrap())
                .chain([self.b.data_dir().join("bin")]),
        )
        .unwrap();
        let mut cmd = tokio::process::Command::new("git");
        cmd.kill_on_drop(true)
            .env_clear()
            .env("PATH", paths)
            .env("HOME", self.root.path().join("home"))
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_AUTHOR_NAME", "Pool Test")
            .env("GIT_AUTHOR_EMAIL", "test@example.invalid")
            .env("GIT_COMMITTER_NAME", "Pool Test")
            .env("GIT_COMMITTER_EMAIL", "test@example.invalid")
            .current_dir(cwd);
        cmd
    }

    pub(super) async fn git(&self, cwd: &Path, args: &[&str]) -> String {
        let output = timeout(WAIT, self.git_command(cwd).args(args).output())
            .await
            .unwrap()
            .unwrap();
        assert!(!String::from_utf8_lossy(&output.stderr).contains(&self.secret));
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }

    async fn denied(&self, token: &str, relay: bool, expected: (u16, &str)) {
        let mut request = format!("ws://{}/api/v1/pool/git", self.a.address)
            .into_client_request()
            .unwrap();
        request
            .headers_mut()
            .insert("authorization", format!("Bearer {token}").parse().unwrap());
        request
            .headers_mut()
            .insert("user-agent", "Tap-Code/test".parse().unwrap());
        if relay {
            request
                .headers_mut()
                .insert("x-tap-code-relay", "1".parse().unwrap());
        }
        let Err(Error::Http(response)) = timeout(WAIT, tokio_tungstenite::connect_async(request))
            .await
            .unwrap()
        else {
            panic!("不应升级传输");
        };
        assert_eq!(response.status().as_u16(), expected.0);
        let value: Value =
            serde_json::from_slice(response.body().as_ref().expect("HTTP 错误需要 JSON")).unwrap();
        assert_eq!(value["code"], expected.1);
    }
}

pub(super) fn group_alive(group: i32) -> bool {
    // SAFETY：信號 0 只核對這個測試記下的程序組是否存在。
    (unsafe { libc::kill(-group, 0) }) == 0
        || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

impl Drop for Lab {
    fn drop(&mut self) {
        for gate in ["receive-before", "receive-after", "receive-hook"] {
            let _ = fs::remove_file(self.root.path().join(gate));
        }
        // 斷言中止時先讓 A 正常收尾，避免 TestBackend::drop 直接 SIGKILL 使 Git 變成孤兒。
        if let Some(child) = &mut self.a.child {
            // SAFETY：只向本測試擁有且未回收的 Child 送信號。
            let _ = unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
            let until = std::time::Instant::now() + Duration::from_secs(15);
            while std::time::Instant::now() < until {
                if child.try_wait().ok().flatten().is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }
}

async fn read(socket: &mut UnixStream) -> Option<Frame> {
    timeout(WAIT, frame::read_frame(socket))
        .await
        .expect("共享连接读帧超时")
        .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn clone_fetch_and_session_path_use_the_paired_local_endpoint() {
    let lab = Lab::new(true).await;
    let (status, available) = lab
        .b_call(
            Method::GET,
            &format!("/pool/servers/{}/available", lab.server),
            None,
        )
        .await;
    assert_eq!(status, 200, "{available}");
    assert_eq!(available["shares"][0]["id"], lab.share);
    assert!(available["shares"][0].get("path").is_none());
    let url = format!("tap-pool://{}/{}", lab.server, lab.share);
    for protocol in ["protocol.version=0", "protocol.version=2"] {
        let dir = lab.root.path().join(protocol);
        assert!(lab
            .git(lab.root.path(), &["-c", protocol, "ls-remote", &url])
            .await
            .contains("refs/heads/main"));
        lab.git(
            lab.root.path(),
            &["-c", protocol, "clone", "-q", &url, dir.to_str().unwrap()],
        )
        .await;
        assert_eq!(fs::read_to_string(dir.join("hello.txt")).unwrap(), "v1\n");
        lab.git(&dir, &["fsck", "--full"]).await;
    }
    fs::write(lab.root.path().join("source/hello.txt"), "v2 content\n").unwrap();
    let dest = lab.root.path().join("protocol.version=2");
    lab.git(&dest, &["fetch", "origin"]).await;
    assert_eq!(
        lab.git(&dest, &["show", "origin/main:hello.txt"]).await,
        "v2 content\n"
    );
    assert_eq!(fs::read_to_string(dest.join("hello.txt")).unwrap(), "v1\n");
    lab.clean_groups().await;

    let data = lab.b.data_dir().canonicalize().unwrap();
    let local = tap_code_server::sockets::fitted(&data.join("pool.sock"));
    assert_eq!(
        fs::metadata(&data).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(local).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let helper = data.join("bin/git-remote-tap-pool");
    assert_eq!(
        fs::metadata(&helper).unwrap().permissions().mode() & 0o777,
        0o700
    );
    let script = fs::read_to_string(helper).unwrap();
    assert!(script.contains("--data-dir") && !script.contains(&lab.secret));
    let path = lab.root.path().join("session-env");
    let (status, project) = lab
        .b_call(
            Method::POST,
            "/projects",
            Some(json!({"path":dest,"name":"核心池副本"})),
        )
        .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = lab.b_call(Method::POST, "/sessions", Some(json!({"projectId":project["id"],"agent":"shell","args":["-c",format!("env > {}",quote(&path))]}))).await;
    assert_eq!(status, 201, "{session}");
    let end = Instant::now() + WAIT;
    loop {
        let env = fs::read_to_string(&path).unwrap_or_default();
        if let Some(path) = env.lines().find_map(|line| line.strip_prefix("PATH=")) {
            assert_eq!(std::env::split_paths(path).last(), Some(data.join("bin")));
            assert!(!env.contains(&lab.secret));
            break;
        }
        assert!(Instant::now() < end, "会话未写出 PATH");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    for path in [
        lab.root.path().join("service-env"),
        lab.a.data_dir().join("logs/tap-code.log"),
        lab.b.data_dir().join("logs/tap-code.log"),
    ] {
        let content = fs::read_to_string(path).unwrap();
        assert!(!content.contains(&lab.secret));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn authorization_rejects_relay_and_ungranted_requests_before_reading() {
    let lab = Lab::new(false).await;
    lab.denied("invalid-test-token", false, (401, "unauthorized"))
        .await;
    lab.denied(&lab.a.token, false, (403, "device_required"))
        .await;
    lab.denied(&lab.secret, true, (403, "relayed")).await;
    // 舊版頁面中轉沒有標頭，但其裝置命名及瀏覽器 UA 仍不能開啟通道。
    let legacy = lab
        .client
        .get(lab.a.api("/pool/git"))
        .bearer_auth(&lab.secret)
        .header("user-agent", "Mozilla/5.0")
        .send()
        .await
        .unwrap();
    assert_eq!(legacy.status().as_u16(), 403);
    let legacy: Value = serde_json::from_slice(&legacy.bytes().await.unwrap()).unwrap();
    assert_eq!(legacy["code"], "relayed");
    let relay = format!(
        "ws://{}/api/v1/servers/{}/api/pool/git",
        lab.b.address, lab.server
    );
    let Err(Error::Http(response)) = timeout(WAIT, tokio_tungstenite::connect_async(relay))
        .await
        .unwrap()
    else {
        panic!("页面中转不应升级");
    };
    assert_eq!(response.status().as_u16(), 404);
    // 沒有任何共享給 B 時 B 不開本機端點；另共享一個資料夾給 B，B 開了端點，再要沒有授權的那一個。
    let data = lab.b.data_dir().canonicalize().unwrap();
    assert!(!tap_code_server::sockets::fitted(&data.join("pool.sock")).exists());
    let other = lab.root.path().join("other");
    fs::create_dir(&other).unwrap();
    fs::write(other.join("note.txt"), "x\n").unwrap();
    let (code, created) = lab
        .a_call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path":other,"peers":[&lab.backend]})),
        )
        .await;
    assert_eq!(code, 200, "{created}");
    assert_eq!(
        lab.browse().await["shares"].as_array().map(Vec::len),
        Some(1)
    );
    let mut local = lab.local().await;
    frame::write_frame(&mut local, &Frame::Open(lab.open(true)))
        .await
        .unwrap();
    assert!(
        matches!(read(&mut local).await, Some(Frame::Error(error)) if error.code == "not_shared")
    );
    assert!(lab.groups().is_empty());
    assert_eq!(
        lab.a_call(
            Method::DELETE,
            &format!("/pool/peers/{}", lab.backend),
            None
        )
        .await
        .0,
        204
    );
    lab.denied(&lab.secret, false, (403, "not_shared")).await;
}

async fn cancelled(lab: &Lab, socket: &mut UnixStream, expected: Option<&str>) {
    let result = timeout(Duration::from_secs(5), async {
        loop {
            match frame::read_frame(socket).await.unwrap() {
                Some(Frame::Cancel(cancel)) => return Some(cancel.reason),
                Some(Frame::Data(_) | Frame::Stderr(_) | Frame::Eof) => {}
                None => return None,
                other => panic!("未取消传输：{other:?}"),
            }
        }
    })
    .await
    .expect("取消传输超时");
    if let Some(expected) = expected {
        assert!(result.is_some_and(|reason| reason.contains(expected)));
    }
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pause_grant_removal_and_share_stop_cancel_active_upload_pack() {
    let lab = Lab::new(true).await;
    let path = format!("/pool/shares/{}", lab.share);
    for (patch, reason, code) in [
        (json!({"state":"paused"}), "共享已暂停", "paused"),
        (json!({"peers":[]}), "访问已被撤销", "not_shared"),
    ] {
        let mut local = lab.active().await;
        assert_eq!(lab.a_call(Method::PATCH, &path, Some(patch)).await.0, 200);
        cancelled(&lab, &mut local, Some(reason)).await;
        let mut again = lab.local().await;
        frame::write_frame(&mut again, &Frame::Open(lab.open(true)))
            .await
            .unwrap();
        assert!(matches!(read(&mut again).await, Some(Frame::Error(error)) if error.code == code));
        assert_eq!(
            lab.a_call(
                Method::PATCH,
                &path,
                Some(json!({"state":"active","peers":[lab.backend]}))
            )
            .await
            .0,
            200
        );
    }
    let mut local = lab.active().await;
    assert_eq!(
        lab.a_call(Method::POST, &format!("{path}/rebuild"), None)
            .await
            .0,
        200
    );
    cancelled(&lab, &mut local, Some("共享历史已重建")).await;
    let mut local = lab.active().await;
    assert_eq!(lab.a_call(Method::DELETE, &path, None).await.0, 200);
    cancelled(&lab, &mut local, Some("共享已停止")).await;
}

async fn revoked(how: &str) {
    let lab = Lab::new(true).await;
    let mut local = lab.active().await;
    match how {
        "device" => assert_eq!(
            lab.a_call(Method::DELETE, &format!("/devices/{}", lab.device), None)
                .await
                .0,
            200
        ),
        "token" => assert_eq!(
            lab.a_call(Method::DELETE, &format!("/tokens/{}", lab.token), None)
                .await
                .0,
            200
        ),
        "external" => {
            let output = Command::new(env!("CARGO_BIN_EXE_tap-code-server"))
                .arg("--data-dir")
                .arg(lab.a.data_dir())
                .args(["token", "revoke", &lab.token])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .unwrap();
            assert!(output.success());
        }
        _ => unreachable!(),
    }
    cancelled(&lab, &mut local, Some("访问已被撤销")).await;
    lab.denied(&lab.secret, false, (401, "unauthorized")).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_revocation_cancels_upload_pack() {
    revoked("device").await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn token_revocation_cancels_upload_pack() {
    revoked("token").await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn command_line_revocation_is_detected_during_upload_pack() {
    revoked("external").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn new_pairing_registration_replaces_the_old_device_but_keeps_grants() {
    let lab = Lab::new(true).await;
    let mut local = lab.active().await;
    let replacement = TestBackend::start_with(|cmd, _| {
        cmd.env("TAP_CODE_POOL", "0")
            .env("HOME", lab.root.path().join("home"));
    });
    let (server, _, _) = pair_at(&lab.client, &replacement, &lab.a, &lab.a.url()).await;
    assert_eq!(
        settled(&lab.client, &replacement, &server).await["state"],
        "online"
    );
    let next_secret = Store::open(replacement.data_dir())
        .unwrap()
        .server_secret(&server)
        .unwrap()
        .unwrap();
    let (status, _) = lab
        .request(
            &lab.a,
            Method::POST,
            "/pool/peer",
            &next_secret,
            Some(json!({"backendId":lab.backend,"name":"Replacement","version":"1"})),
        )
        .await;
    assert_eq!(status, 204);
    cancelled(&lab, &mut local, Some("访问已被撤销")).await;
    lab.denied(&lab.secret, false, (403, "not_shared")).await;
    let (status, list) = lab
        .request(&lab.a, Method::GET, "/pool/available", &next_secret, None)
        .await;
    assert_eq!(status, 200);
    assert_eq!(list["shares"][0]["id"], lab.share);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disconnect_and_remove_immediately_close_b_upstream_and_keep_the_share() {
    let lab = Lab::new(true).await;
    let mut local = lab.active().await;
    assert_eq!(
        lab.b_call(
            Method::PUT,
            &format!("/servers/{}/connection", lab.server),
            Some(json!({"connected":false}))
        )
        .await
        .0,
        200
    );
    cancelled(&lab, &mut local, None).await;
    let mut denied = lab.local().await;
    frame::write_frame(&mut denied, &Frame::Open(lab.open(true)))
        .await
        .unwrap();
    assert!(
        matches!(read(&mut denied).await, Some(Frame::Error(error)) if error.code == "server_disconnected")
    );
    assert_eq!(
        lab.b_call(
            Method::PUT,
            &format!("/servers/{}/connection", lab.server),
            Some(json!({"connected":true}))
        )
        .await
        .0,
        200
    );
    let mut local = lab.active().await;
    assert_eq!(
        lab.b_call(Method::DELETE, &format!("/servers/{}", lab.server), None)
            .await
            .0,
        204
    );
    cancelled(&lab, &mut local, None).await;
    lab.denied(&lab.secret, false, (401, "unauthorized")).await;
    assert_eq!(
        lab.a_call(Method::GET, &format!("/pool/shares/{}", lab.share), None)
            .await
            .0,
        200
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn four_reader_slots_are_bounded_and_returned_after_disconnect() {
    let lab = Lab::new(true).await;
    let mut active = Vec::new();
    for _ in 0..4 {
        active.push(lab.active().await);
    }
    let mut extra = lab.local().await;
    frame::write_frame(&mut extra, &Frame::Open(lab.open(true)))
        .await
        .unwrap();
    assert!(matches!(read(&mut extra).await, Some(Frame::Error(error)) if error.code == "busy"));
    assert_eq!(lab.groups().len(), 4);
    drop(extra);
    drop(active);
    lab.clean_groups().await;
    // 程序回收後還有 Close 握手；讓它還完名額，再確認正常連線可重用。
    let end = Instant::now() + WAIT;
    loop {
        let mut local = lab.local().await;
        frame::write_frame(&mut local, &Frame::Open(lab.open(true)))
            .await
            .unwrap();
        match read(&mut local).await {
            Some(Frame::Ready(_)) => {
                assert!(matches!(read(&mut local).await, Some(Frame::Data(_))));
                break;
            }
            Some(Frame::Error(error)) if error.code == "busy" => {}
            other => panic!("无法重新取得名额：{other:?}"),
        }
        assert!(Instant::now() < end, "读取名额未归还");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn registration_on_startup_does_not_need_a_page_request() {
    let mut lab = Lab::new(true).await;
    assert_eq!(
        lab.a_call(
            Method::DELETE,
            &format!("/pool/peers/{}", lab.backend),
            None
        )
        .await
        .0,
        204
    );
    lab.b.restart_with(|cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("HOME", lab.root.path().join("home"));
    });
    let end = Instant::now() + WAIT;
    loop {
        let (status, list) = lab
            .request(&lab.a, Method::GET, "/pool/available", &lab.secret, None)
            .await;
        if status == 200 {
            // 重新登記不是重新授權。刪除登記時移除的共享對象不應復原。
            assert_eq!(list["shares"], json!([]));
            break;
        }
        assert_eq!(list["code"], "not_shared");
        assert!(Instant::now() < end, "重启后未主动登记");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    assert!(lab.groups().is_empty());
}

#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_endpoint_refuses_other_uids_even_if_test_socket_is_reachable() {
    if tap_code_server::system::access::effective_user_id() != Some(0) {
        return;
    }
    let lab = Lab::new(true).await;
    drop(lab.local().await);
    let data = lab.b.data_dir().canonicalize().unwrap();
    let path = data.join("pool.sock");
    assert_eq!(tap_code_server::sockets::fitted(&path), path);
    // 只在合成目錄中暫時放行檔案系統層，才能驗到 accept 的 uid 核對。
    fs::set_permissions(&data, fs::Permissions::from_mode(0o711)).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o666)).unwrap();
    let mut helper = tokio::process::Command::new(env!("CARGO_BIN_EXE_tap-code-server"));
    helper
        .uid(65534)
        .gid(65534)
        .kill_on_drop(true)
        .arg("--data-dir")
        .arg(&data)
        .args([
            "pool-helper",
            "origin",
            &format!("tap-pool://{}/{}", lab.server, lab.share),
        ])
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    use tokio::io::AsyncWriteExt;
    let mut helper = helper.spawn().unwrap();
    let _ = helper
        .stdin
        .take()
        .unwrap()
        .write_all(b"connect git-upload-pack\n")
        .await;
    let output = timeout(WAIT, helper.wait_with_output())
        .await
        .unwrap()
        .unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    fs::set_permissions(&data, fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(output.status.code(), Some(128));
    assert!(output.stdout.is_empty());
    let error = String::from_utf8(output.stderr).unwrap();
    assert!(error.contains("连接在共享文件夹就绪前断开"), "{error}");
    assert!(lab.groups().is_empty());
}
