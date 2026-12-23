use super::*;
use futures_util::{SinkExt, StreamExt};
use std::net::SocketAddr;
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;
struct Fixture {
    _dir: tempfile::TempDir,
    state: Arc<AppState>,
    main: SocketAddr,
    lan: SocketAddr,
    token: String,
    stop: watch::Sender<bool>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
    limits: Arc<Limits>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        for t in &self.tasks {
            t.abort()
        }
    }
}
impl Fixture {
    async fn new() -> Self {
        Self::with_limits(Default::default()).await
    }
    async fn with_limits(settings: Limits) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let mut state = AppState::for_test(dir.path());
        Arc::get_mut(&mut state)
            .unwrap()
            .origins
            .push("https://primary.test".into());
        let token = state.store.create_token("合成裝置").unwrap()["token"]
            .as_str()
            .unwrap()
            .to_owned();
        let a = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let main = a.local_addr().unwrap();
        let app = crate::http::router(state.clone(), None).route("/future", get(|| async { "ok" }));
        let t1 = tokio::spawn(async move { axum::serve(a, app).await.unwrap() });
        let b = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let lan = b.local_addr().unwrap();
        let (stop, rx) = watch::channel(false);
        let app = router(state.clone());
        let limits = Arc::new(settings);
        let lim = limits.clone();
        let t2 = tokio::spawn(async move {
            loop {
                let (io, peer) = b.accept().await.unwrap();
                let i = Ingress {
                    entry: Entry::NearbyTls,
                    local: lan,
                    peer,
                };
                if let Ok(link) = Link::accept(
                    lim.clone(),
                    i,
                    vec![
                        lan.to_string().parse().unwrap(),
                        format!("fixture.local:{}", lan.port()).parse().unwrap(),
                    ]
                    .into(),
                    rx.clone(),
                ) {
                    let app = app.clone();
                    tokio::spawn(async move {
                        let _ =
                            serve_socket(app, link, async { Ok::<_, std::io::Error>(io) }).await;
                    });
                }
            }
        });
        Self {
            _dir: dir,
            state,
            token,
            main,
            lan,
            stop,
            tasks: vec![t1, t2],
            limits,
        }
    }
}
#[tokio::test]
async fn nearby_boundary_and_event_scope() {
    let f = Fixture::new().await;
    let client = reqwest::Client::new();
    let url = format!("http://{}/api/v1/info", f.lan);
    let req = || client.get(&url).bearer_auth(&f.token);
    assert_eq!(
        req()
            .header("Host", "preview.invalid")
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    assert_eq!(
        req()
            .header("Origin", "https://primary.test")
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    assert_eq!(
        req()
            .header("Upgrade", "websocket")
            .send()
            .await
            .unwrap()
            .status(),
        404
    );
    for m in [Method::HEAD, Method::OPTIONS] {
        assert_eq!(client.request(m, &url).send().await.unwrap().status(), 404)
    }
    for p in ["/future", "/api/v1/servers", "/api/v1/preview/example/test"] {
        assert_eq!(
            client
                .get(format!("http://{}{p}", f.lan))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap()
                .status(),
            404
        )
    }
    let text = req().send().await.unwrap().text().await.unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&text).unwrap()["entry"],
        "nearby"
    );
    let before = f.state.connections.available_permits();
    let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", f.lan))
        .await
        .unwrap();
    ws.send(Message::Text(
        json!({"type":"auth","token":f.token}).to_string().into(),
    ))
    .await
    .unwrap();
    let read = |msg: Message| {
        serde_json::from_str::<serde_json::Value>(msg.to_text().unwrap()).unwrap()["type"]
            .as_str()
            .unwrap()
            .to_string()
    };
    assert_eq!(read(ws.next().await.unwrap().unwrap()), "sessions");
    assert_eq!(read(ws.next().await.unwrap().unwrap()), "shells");
    // 使真正的管理來源變動；只送 client watch 並不能驗證初始快照以外的洩漏。
    crate::teams::bump_revision();
    f.state.servers.bump();
    f.state.quota.notify_for_nearby_test();
    f.state.memory_guard.changes.send_replace(());
    let incident = serde_json::from_value(
        json!({"incidentId":"synthetic","at":1,"updatedAt":1,"outcome":"notify_only"}),
    )
    .unwrap();
    assert!(f
        .state
        .memory_guard
        .incidents
        .send(Arc::new(incident))
        .is_err());
    for kind in [
        "servers",
        "teams",
        "quota",
        "logs",
        "visible",
        "render",
        "memory-guard",
        "ping",
    ] {
        ws.send(Message::Text(
            json!({"type":kind,"on":true,"visible":true})
                .to_string()
                .into(),
        ))
        .await
        .unwrap()
    }
    crate::events::notify();
    loop {
        match ws.next().await.unwrap().unwrap() {
            Message::Text(t) => {
                assert_eq!(read(Message::Text(t)), "pong");
                break;
            }
            Message::Ping(_) => {}
            _ => panic!("非預期訊息"),
        }
    }
    assert_eq!(f.state.connections.available_permits(), before);
    assert!(!f.state.push.quiet(crate::storage::now()));
    f.stop.send(true).unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(1), async {
        while matches!(
            ws.next().await,
            Some(Ok(Message::Ping(_) | Message::Pong(_)))
        ) {}
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn nearby_rate_backoff_before_database() {
    let f = Fixture::new().await;
    let ip = "127.0.0.2".parse().unwrap();
    assert!(matches!(
        f.limits.verify(ip, &"0".repeat(64), &f.state.store).await,
        Err(Failure::Unauthorized)
    ));
    assert!(matches!(
        f.limits.verify(ip, &f.token, &f.state.store).await,
        Err(Failure::Busy)
    ));
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    let now = Instant::now() + Duration::from_secs(31);
    for _ in 0..16 {
        f.limits.admit(ip, now).unwrap()
    }
    assert!(f.limits.admit(ip, now).is_err());
}
#[test]
fn nearby_limits_recover_slots() {
    let p = Arc::new(Pool::default());
    let slots = (0..8)
        .map(|_| p.take(Kind::Ws, "device".into()).unwrap())
        .collect::<Vec<_>>();
    assert!(p.take(Kind::Ws, "device".into()).is_err());
    let http = (0..6)
        .map(|_| p.take(Kind::Http, "device".into()).unwrap())
        .collect::<Vec<_>>();
    assert!(p.take(Kind::Ws, "other".into()).is_ok());
    drop((slots, http));
    assert!(p.counts.lock().unwrap().is_empty())
}

/// 統籌量測：只使用此程序建立的回環端點、暫存庫與合成憑據。
// 經 Unix socket 與量測子程序通訊。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
#[ignore = "整合延遲量測：五對 30 秒視窗"]
async fn nearby_latency_fixture() {
    let f = Fixture::new().await;
    for _ in 1..1000 {
        f.state.store.create_token("合成").unwrap();
    }
    let client = reqwest::Client::new();
    let primary = format!("http://{}/api/v1/credential", f.main);
    // 隔離工作程序只可連本次隨機的 Unix socket；不接受對外網址或指定 bearer。
    let executable = f._dir.path().join("load-child");
    std::fs::copy(std::env::current_exe().unwrap(), &executable).unwrap();
    let socket = f._dir.path().join("load.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let bench_limits = f.limits.clone();
    let store = f.state.store.clone();
    let drive = tokio::spawn(async move {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        loop {
            let (mut io, _) = listener.accept().await.unwrap();
            let mut frame = [0u8; 4];
            while io.read_exact(&mut frame).await.is_ok() {
                let n = u32::from_be_bytes(frame);
                let peer = IpAddr::V4(std::net::Ipv4Addr::from(0x7f000002 + n % 960));
                let _ = bench_limits.verify(peer, &"d".repeat(64), &store).await;
                if io.write_all(&[1]).await.is_err() {
                    break;
                }
            }
        }
    });
    let mut bases = Vec::new();
    let mut deltas = Vec::new();
    for pair in 0..5 {
        let mut base = 0.;
        let mut loaded = 0.;
        for noisy in [pair % 2 == 1, pair % 2 == 0] {
            let mut child = if noisy {
                Some(
                    tokio::process::Command::new(&executable)
                        .args([
                            "--exact",
                            "http::nearby::tests::nearby_pressure_child",
                            "--ignored",
                        ])
                        .env("TAP_TEST_PRIVATE_SOCKET", &socket)
                        .env("TAP_TEST_WINDOW", pair.to_string())
                        .kill_on_drop(true)
                        .spawn()
                        .unwrap(),
                )
            } else {
                None
            };
            let scans = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed);
            let mut times = vec![];
            let mut tick = tokio::time::interval(Duration::from_millis(100));
            for sample in 0..310 {
                tick.tick().await;
                let start = Instant::now();
                let r = client
                    .get(&primary)
                    .bearer_auth(&f.token)
                    .timeout(Duration::from_secs(2))
                    .send()
                    .await
                    .unwrap();
                assert_eq!(r.status(), 200);
                r.bytes().await.unwrap();
                if sample >= 10 {
                    times.push(start.elapsed().as_secs_f64() * 1000.)
                }
            }
            if let Some(c) = child.as_mut() {
                c.kill().await.unwrap();
                c.wait().await.unwrap();
            }
            times.sort_by(f64::total_cmp);
            let p = times[284];
            let count = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed) - scans;
            eprintln!(
                "pair={} noisy={} p50={:.3} p95={:.3} p99={:.3} scans={}",
                pair + 1,
                noisy,
                times[149],
                p,
                times[296],
                count
            );
            if noisy {
                assert!(count >= 680, "未達全域查庫預算九成：{count}");
                loaded = p;
            } else {
                base = p;
                bases.push(p);
            }
        }
        deltas.push(loaded - base);
    }
    drive.abort();
    deltas.sort_by(f64::total_cmp);
    bases.sort_by(f64::total_cmp);
    assert!(deltas[2] <= 5f64.max(bases[2] * 0.2));
}

#[tokio::test(flavor = "current_thread")]
async fn nearby_follow_and_lagged_sources() {
    let f = Fixture::new().await;
    let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", f.lan))
        .await
        .unwrap();
    ws.send(Message::Text(
        json!({"type":"auth","token":f.token}).to_string().into(),
    ))
    .await
    .unwrap();
    async fn frame(
        ws: &mut tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
        >,
    ) -> serde_json::Value {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let Message::Text(t) = ws.next().await.unwrap().unwrap() {
                    return serde_json::from_str(&t).unwrap();
                }
            }
        })
        .await
        .unwrap()
    }
    assert_eq!(frame(&mut ws).await["type"], "sessions");
    assert_eq!(frame(&mut ws).await["type"], "shells");
    let id = uuid::Uuid::new_v4().to_string();
    for k in ["git", "worktree", "usage"] {
        let mut msg = json!({"type":"follow","id":id});
        msg[k] = json!(true);
        ws.send(Message::Text(msg.to_string().into()))
            .await
            .unwrap()
    }
    ws.send(Message::Text(
        json!({"type":"follow","id":id}).to_string().into(),
    ))
    .await
    .unwrap();
    assert_eq!(frame(&mut ws).await["type"], "subagents");
    for _ in 0..300 {
        let _ = f.state.sessions.touched.send(id.clone());
    }
    assert_eq!(frame(&mut ws).await["type"], "sessions");
    assert_eq!(frame(&mut ws).await["type"], "shells");
}

#[tokio::test]
async fn nearby_unauthed_sockets_leave_original_slots_available() {
    let f = Fixture::new().await;
    let available = f.state.connections.available_permits();
    let mut pending = Vec::new();
    for _ in 0..8 {
        pending.push(
            tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", f.lan))
                .await
                .unwrap()
                .0,
        )
    }
    let err = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", f.lan))
        .await
        .unwrap_err();
    assert!(matches!(err,tokio_tungstenite::tungstenite::Error::Http(r) if r.status()==429));
    assert_eq!(f.state.connections.available_permits(), available);
    for path in ["events", "sessions/not-running/stream"] {
        let (mut w, _) = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/{path}", f.main))
            .await
            .unwrap();
        w.send(Message::Text(
            json!({"type":"auth","token":f.token}).to_string().into(),
        ))
        .await
        .unwrap();
        let response = w.next().await.unwrap().unwrap();
        assert!(response.is_text());
        assert!(!response.to_text().unwrap().contains("unauthorized"));
    }
    tokio::time::timeout(Duration::from_secs(7), async {
        loop {
            if f.limits
                .pool
                .counts
                .lock()
                .unwrap()
                .get(&(Kind::First, String::new()))
                .is_none()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn nearby_signed_connections_and_generation_cancellation() {
    let f = Fixture::new().await;
    let mut sockets = Vec::new();
    let main_slots = f.state.connections.available_permits();
    for _ in 0..4 {
        let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", f.lan))
            .await
            .unwrap();
        ws.send(Message::Text(
            json!({"type":"auth","token":f.token}).to_string().into(),
        ))
        .await
        .unwrap();
        assert!(ws
            .next()
            .await
            .unwrap()
            .unwrap()
            .to_text()
            .unwrap()
            .contains("sessions"));
        let _ = ws.next().await.unwrap().unwrap();
        sockets.push(ws);
    }
    let mut reads = Vec::new();
    for _ in 0..6 {
        let c = reqwest::Client::new();
        let token = f.token.clone();
        let url = format!("http://{}/api/v1/credential", f.lan);
        reads.push(tokio::spawn(async move {
            assert_eq!(
                c.get(url).bearer_auth(token).send().await.unwrap().status(),
                200
            );
            c
        }));
    }
    let mut clients = Vec::new();
    for r in reads {
        clients.push(r.await.unwrap());
    }
    assert_eq!(f.state.connections.available_permits(), main_slots);
    assert_eq!(
        f.limits
            .pool
            .counts
            .lock()
            .unwrap()
            .get(&(Kind::Tcp, String::new())),
        Some(&10)
    );
    drop(clients);
    f.stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while f
            .limits
            .pool
            .counts
            .lock()
            .unwrap()
            .contains_key(&(Kind::Ws, String::new()))
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    drop(sockets);
}

#[tokio::test]
async fn nearby_chunked_upload_and_http_pairing() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let f = Fixture::new().await;
    let dir = tempfile::tempdir().unwrap();
    let pr = f
        .state
        .store
        .add_project("測試", dir.path().to_str().unwrap())
        .unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    f.state.store.save_session(&serde_json::from_value(json!({"id":id,"projectId":pr.id,"title":"t","agent":"shell","executable":"sh","args":[],"createdAt":1,"status":"exited"})).unwrap()).unwrap();
    let mut tcp = tokio::net::TcpStream::connect(f.lan).await.unwrap();
    let hdr=format!("POST /api/v1/sessions/{id}/uploads?name=a.txt HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",f.lan,f.token);
    tcp.write_all(hdr.as_bytes()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(30), async {
        while !f.limits.upload.has_reservations() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    // 傳送部分 chunk body 後中途斷線取消，預留容量須完整釋放且不留下未完成檔案。
    tcp.write_all(b"3\r\nabc\r\n").await.unwrap();
    drop(tcp);
    tokio::time::timeout(Duration::from_secs(30), async {
        while f.limits.upload.has_reservations() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert!(std::fs::read_dir(dir.path().join(".tap-code/uploads"))
        .unwrap()
        .next()
        .is_none());
    let mut tcp = tokio::net::TcpStream::connect(f.lan).await.unwrap();
    let hdr=format!("POST /api/v1/sessions/{id}/uploads?name=a.txt HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",f.lan,f.token);
    tcp.write_all(hdr.as_bytes()).await.unwrap();
    tokio::time::timeout(Duration::from_secs(30), async {
        while !f.limits.upload.has_reservations() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    tcp.write_all(b"3\r\nabc\r\n0\r\n\r\n").await.unwrap();
    let mut reply = String::new();
    tcp.read_to_string(&mut reply).await.unwrap();
    assert!(reply.starts_with("HTTP/1.1 200"));
    assert!(!f.limits.upload.has_reservations());
    let mut entries = std::fs::read_dir(dir.path().join(".tap-code/uploads")).unwrap();
    assert_eq!(
        std::fs::read(entries.next().unwrap().unwrap().path()).unwrap(),
        b"abc"
    );
    let c = reqwest::Client::new();
    let code = f.state.pairings.open("synthetic", "").unwrap()["code"]
        .as_str()
        .unwrap()
        .to_owned();
    let claim = |addr, code: &str, v: &str| {
        c.post(format!("http://{addr}/api/v1/pair/claim"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(json!({"code":code,"name":"fixture","verifier":v}).to_string())
    };
    let v = "0".repeat(64);
    for _ in 0..10 {
        assert_eq!(
            claim(f.lan, "invalid", &v).send().await.unwrap().status(),
            400
        )
    }
    assert_eq!(claim(f.lan, &code, &v).send().await.unwrap().status(), 400);
    assert_eq!(claim(f.main, &code, &v).send().await.unwrap().status(), 200);
}

// 經 Unix socket 與量測子程序通訊。
#[cfg(unix)]
#[test]
#[ignore = "僅供隔離量測的固定負載子程序"]
fn nearby_pressure_child() {
    use std::io::{Read, Write};
    let Some(path) = std::env::var_os("TAP_TEST_PRIVATE_SOCKET") else {
        return;
    };
    let window: u32 = std::env::var("TAP_TEST_WINDOW").unwrap().parse().unwrap();
    let mut io = std::os::unix::net::UnixStream::connect(path).unwrap();
    let started = Instant::now();
    for n in 0..2400u32 {
        io.write_all(&(n + window * 217).to_be_bytes()).unwrap();
        io.read_exact(&mut [0]).unwrap();
        std::thread::sleep(
            (started + Duration::from_millis(16 * (n as u64 + 1)))
                .saturating_duration_since(Instant::now()),
        );
    }
}

async fn expect_message(
    ws: &mut tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    kind: &str,
) -> serde_json::Value {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let m = ws.next().await.unwrap().unwrap();
            if let Message::Text(t) = m {
                let v: serde_json::Value = serde_json::from_str(&t).unwrap();
                if v["type"] == kind {
                    return v;
                }
            }
        }
    })
    .await
    .unwrap()
}
async fn attach(
    f: &Fixture,
    path: &str,
) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>> {
    let (mut ws, _) = tokio_tungstenite::connect_async(format!("ws://{}/api/v1/{path}", f.lan))
        .await
        .unwrap();
    ws.send(Message::Text(
        json!({"type":"auth","token":f.token}).to_string().into(),
    ))
    .await
    .unwrap();
    ws
}
#[tokio::test]
async fn nearby_heartbeat_repairs_missed_last_catalog_update() {
    let f = Fixture::new().await;
    let mut ws = attach(&f, "events").await;
    expect_message(&mut ws, "shells").await;
    let p = f
        .state
        .store
        .add_project("合成", f._dir.path().to_str().unwrap())
        .unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    f.state.store.save_session(&serde_json::from_value(json!({"id":id,"projectId":p.id,"title":"最後修訂","agent":"shell","executable":"sh","args":[],"createdAt":1,"status":"exited"})).unwrap()).unwrap();
    f.state
        .sessions
        .catalog
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed); // 刻意不送 notify，模擬最後一次喚醒已錯過。
    let v = expect_message(&mut ws, "sessions").await;
    assert!(v["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|s| s["id"] == id));
}
#[tokio::test]
async fn nearby_cache_hit_survives_full_bucket_but_not_revocation_or_expiry() {
    let f = Fixture::new().await;
    let ip = "127.0.0.1".parse().unwrap();
    let first = f.limits.verify(ip, &f.token, &f.state.store).await.unwrap();
    assert!(!first.1);
    for _ in 0..40 {
        assert!(
            f.limits
                .verify(ip, &f.token, &f.state.store)
                .await
                .unwrap()
                .1
        );
    }
    let wrong = "b".repeat(64);
    assert!(matches!(
        f.limits.verify(ip, &wrong, &f.state.store).await,
        Err(Failure::Unauthorized)
    ));
    assert!(
        f.limits
            .verify(ip, &f.token, &f.state.store)
            .await
            .unwrap()
            .1
    );
    assert!(matches!(
        f.limits.verify(ip, &wrong, &f.state.store).await,
        Err(Failure::Busy)
    ));
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 2);
    f.state.store.revoke(&first.0.id).unwrap();
    assert!(matches!(
        f.limits
            .verify("127.0.0.2".parse().unwrap(), &f.token, &f.state.store)
            .await,
        Err(Failure::Unauthorized)
    ));
    let v = f
        .state
        .store
        .create_token_with("合成", Some(crate::storage::now() + 400))
        .unwrap();
    let token = v["token"].as_str().unwrap();
    let ip = "127.0.0.3".parse().unwrap();
    assert!(f.limits.verify(ip, token, &f.state.store).await.is_ok());
    tokio::time::sleep(Duration::from_millis(450)).await;
    assert!(matches!(
        f.limits.verify(ip, token, &f.state.store).await,
        Err(Failure::Unauthorized)
    ));
}
#[tokio::test]
async fn nearby_san_alias_and_parallel_page_retry() {
    let f = Fixture::new().await;
    let url = format!("http://{}/api/v1/credential", f.lan);
    let host = format!("fixture.local:{}", f.lan.port());
    let c = reqwest::Client::new();
    let req = || c.get(&url).header("Host", &host).bearer_auth(&f.token);
    assert_eq!(
        req()
            .header("Origin", format!("https://{host}"))
            .send()
            .await
            .unwrap()
            .status(),
        200
    );
    assert_eq!(
        req()
            .header("Origin", format!("https://{}", f.lan))
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    let project = f
        .state
        .store
        .add_project("合成圖片", f._dir.path().to_str().unwrap())
        .unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let native = uuid::Uuid::new_v4().to_string();
    let records = f._dir.path().join("claude/projects/fixture");
    std::fs::create_dir_all(&records).unwrap();
    let mut lines = String::new();
    for n in 0..18 {
        lines.push_str(&json!({"type":"user","uuid":format!("image{n}"),"message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORyBmYWtl"}}]}}).to_string());
        lines.push('\n');
    }
    std::fs::write(records.join(format!("{native}.jsonl")), lines).unwrap();
    f.state.store.save_session(&serde_json::from_value(json!({"id":id,"projectId":project.id,"title":"合成圖片","agent":"claude","executable":"unused","args":[],"createdAt":1,"status":"exited","agentSessionId":native})).unwrap()).unwrap();
    for batch in 0..3 {
        let reads = (0..6).map(|i| {
            c.get(format!(
                "http://{}/api/v1/sessions/{id}/transcript/image?uuid=image{}",
                f.lan,
                batch * 6 + i
            ))
            .bearer_auth(&f.token)
            .send()
        });
        for r in futures_util::future::join_all(reads).await {
            let r = r.unwrap();
            assert_eq!(r.status(), 200);
            assert_eq!(&r.bytes().await.unwrap()[..], b"\x89PNG fake");
        }
    }
    let mut ws = attach(&f, "events").await;
    expect_message(&mut ws, "sessions").await;
    drop(ws);
    let mut next = attach(&f, "events").await;
    expect_message(&mut next, "sessions").await;
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
}
#[tokio::test]
async fn nearby_ws_overflow_closes_1013_then_retry_succeeds() {
    let f = Fixture::new().await;
    let mut active = vec![];
    for _ in 0..8 {
        let mut ws = attach(&f, "events").await;
        expect_message(&mut ws, "sessions").await;
        active.push(ws)
    }
    let mut extra = attach(&f, "events").await;
    assert_eq!(expect_message(&mut extra, "error").await["code"], "busy");
    assert!(
        matches!(extra.next().await,Some(Ok(Message::Close(Some(c)))) if u16::from(c.code)==1013)
    );
    drop(active.pop());
    tokio::time::timeout(Duration::from_secs(2), async {
        while f
            .limits
            .pool
            .counts
            .lock()
            .unwrap()
            .get(&(Kind::Ws, String::new()))
            == Some(&8)
        {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let mut retry = attach(&f, "events").await;
    expect_message(&mut retry, "sessions").await;
}

#[tokio::test]
async fn nearby_terminal_generation_cancel() {
    let f = Fixture::new().await;
    let p = f
        .state
        .store
        .add_project("合成", f._dir.path().to_str().unwrap())
        .unwrap();
    let req = serde_json::from_value(
        json!({"projectId":p.id,"agent":"shell","args":["-c","printf ready; exec cat"]}),
    )
    .unwrap();
    let session = f.state.sessions.create(req).unwrap();
    struct Cleanup<'a>(&'a AppState, String);
    impl Drop for Cleanup<'_> {
        fn drop(&mut self) {
            let _ = self.0.sessions.terminate(&self.1);
        }
    }
    let _end = Cleanup(&f.state, session.id.clone());
    // 結束終端會話前先等殼層完成啟動輸出並安靜 300 毫秒（見 `Runtime::wait_shell_ready`）。
    let runtime = f.state.sessions.find(&session.id).unwrap();
    tokio::task::spawn_blocking(move || runtime.wait_shell_ready())
        .await
        .unwrap();
    let mut ws = attach(&f, &format!("sessions/{}/stream", session.id)).await;
    expect_message(&mut ws, "attached").await;
    f.stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(30), async {
        while let Some(Ok(m)) = ws.next().await {
            if m.is_close() {
                break;
            }
        }
    })
    .await
    .unwrap();
    assert!(f.state.sessions.find(&session.id).is_ok());
}
#[tokio::test]
async fn nearby_pending_budget_does_not_block_original() {
    let f = Fixture::new().await;
    let mut pending = Vec::new();
    for group in 0..4 {
        for _ in 0..16 {
            pending.push(
                f.limits
                    .pool
                    .take(Kind::Pending, format!("fixture{group}"))
                    .unwrap(),
            );
        }
    }
    assert!(f.limits.pool.take(Kind::Pending, "new".into()).is_err());
    let c = reqwest::Client::new();
    assert_eq!(
        c.get(format!("http://{}/api/v1/credential", f.main))
            .bearer_auth(&f.token)
            .send()
            .await
            .unwrap()
            .status(),
        200
    );
    drop(pending);
    assert!(f.limits.pool.take(Kind::Pending, "new".into()).is_ok());
}

#[tokio::test]
async fn nearby_http_429_keeps_connection_and_can_retry() {
    let f = Fixture::new().await;
    let c = reqwest::Client::new();
    let url = format!("http://{}/api/v1/credential", f.lan);
    let req = || c.get(&url).bearer_auth(&f.token).send();
    let v: serde_json::Value =
        serde_json::from_str(&req().await.unwrap().text().await.unwrap()).unwrap();
    let slots = (0..12)
        .map(|_| {
            f.limits
                .pool
                .take(Kind::Http, v["id"].as_str().unwrap().into())
                .unwrap()
        })
        .collect::<Vec<_>>();
    let r = req().await.unwrap();
    assert_eq!(r.status(), 429);
    assert!(r.headers().contains_key(header::RETRY_AFTER));
    assert!(!r.headers().contains_key(header::CONNECTION));
    drop(slots);
    assert_eq!(req().await.unwrap().status(), 200);
}

#[tokio::test]
async fn nearby_http_inventory_black_box() {
    let f = Fixture::new().await;
    let c = reqwest::Client::new();
    for line in include_str!("../../../tests/data/nearby-routes.md")
        .lines()
        .filter(|l| l.starts_with("| 拒絕 |") || l.starts_with("| 允許 |"))
    {
        let allow = line.starts_with("| 允許 |");
        for item in line.split('|').nth(3).unwrap().split('；') {
            let (path, ops) = item
                .trim()
                .trim_start_matches('`')
                .split_once("` [")
                .unwrap();
            let path = path
                .split('/')
                .map(|s| if s.starts_with('{') { "fixture" } else { s })
                .collect::<Vec<_>>()
                .join("/");
            for op in ops.trim_end_matches(']').split('/') {
                let m = if op == "ANY" {
                    Method::GET
                } else {
                    Method::from_bytes(op.as_bytes()).unwrap()
                };
                let r = c
                    .request(m, format!("http://{}/api/v1{path}", f.lan))
                    .header(header::CONTENT_TYPE, "application/json")
                    .body("{}")
                    .send()
                    .await
                    .unwrap();
                if allow {
                    assert!(!matches!(r.status().as_u16(), 404 | 405), "{op} {path}");
                } else if matches!(
                    path.as_str(),
                    "/system/service/impact" | "/system/service/stop" | "/system/service/uninstall"
                ) || path == "/system/connection-guidance"
                    || path == "/system/connection-guidance/recheck"
                {
                    // 連線引導的設定與重新檢查在局域網入口一律回 403（只能經直接入口操作，見 `direct_only`）。
                    assert_eq!(r.status(), 403, "{op} {path}")
                } else {
                    assert!(
                        matches!(r.status().as_u16(), 404 | 405),
                        "{op} {path}: {}",
                        r.status()
                    );
                }
            }
        }
    }
}

#[tokio::test]
async fn nearby_sessions_share_project_upload_limit() {
    let f = Fixture::with_limits(Limits {
        upload: super::super::nearby_upload::Capacity::with_limits(8, 100),
        ..Default::default()
    })
    .await;
    let project = f
        .state
        .store
        .add_project("合成", f._dir.path().to_str().unwrap())
        .unwrap();
    let client = reqwest::Client::new();
    for expected in [200, 507] {
        let id = uuid::Uuid::new_v4().to_string();
        f.state.store.save_session(&serde_json::from_value(json!({"id":id,"projectId":project.id,"title":"t","agent":"shell","executable":"sh","args":[],"createdAt":1,"status":"exited"})).unwrap()).unwrap();
        let r = client
            .post(format!(
                "http://{}/api/v1/sessions/{id}/uploads?name=file.txt",
                f.lan
            ))
            .bearer_auth(&f.token)
            .body("12345")
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), expected);
    }
}

#[tokio::test]
async fn nearby_external_store_revocation_expires_within_two_seconds() {
    assert_eq!(Limits::default().positive_ttl, Duration::from_secs(2));
    let ttl = Duration::from_millis(200);
    let deadline = ttl + Duration::from_secs(1);
    let f = Fixture::with_limits(Limits {
        positive_ttl: ttl,
        ..Default::default()
    })
    .await;
    let client = reqwest::Client::new();
    let url = format!("http://{}/api/v1/credential", f.lan);
    let first = client.get(&url).bearer_auth(&f.token).send().await.unwrap();
    assert_eq!(first.status(), 200);
    let body: serde_json::Value = serde_json::from_str(&first.text().await.unwrap()).unwrap();
    let token_id = body["id"].as_str().unwrap().to_owned();
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    let hash: [u8; 32] = Sha256::digest(f.token.as_bytes()).into();

    // 快取未過期時連續發送局域網 HTTP 請求不查庫（核對請求完成時仍處於同一存活視窗內）。
    let mut checked = false;
    for _ in 0..10 {
        let fresh_until = f.limits.positive.lock().unwrap()[&hash].fresh_until;
        let scans_before = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed);
        for _ in 0..5 {
            let r = client.get(&url).bearer_auth(&f.token).send().await.unwrap();
            assert_eq!(r.status(), 200);
        }
        if Instant::now() < fresh_until {
            assert_eq!(
                f.limits.scans.load(std::sync::atomic::Ordering::Relaxed),
                scans_before
            );
            checked = true;
            break;
        }
    }
    assert!(checked, "未能在單一快取存活視窗內完成連續命中核對");

    // 將全域與該來源 IP 的限流桶額度固定在 0.25（小於 1.0），以輪詢等待快取過期並驗證有效憑據重新驗證成功且不扣限流額度。
    let peer_ip: IpAddr = "127.0.0.1".parse().unwrap();
    let pin_buckets = || {
        let now = Instant::now();
        let mut r = f.limits.rates.lock().unwrap();
        r.all.at = now;
        r.all.tokens = 0.25;
        let s = r.ips.entry(peer_ip).or_insert_with(|| Source {
            bucket: Bucket::full(16, now),
            fail: 0,
            retry: now,
        });
        s.bucket.at = now;
        s.bucket.tokens = 0.25;
    };
    let scans_before_revalidate = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed);
    let wait_revalidate = Instant::now();
    loop {
        pin_buckets();
        let r = client.get(&url).bearer_auth(&f.token).send().await.unwrap();
        assert_eq!(r.status(), 200);
        if f.limits.scans.load(std::sync::atomic::Ordering::Relaxed) > scans_before_revalidate {
            break;
        }
        assert!(
            wait_revalidate.elapsed() <= deadline,
            "快取未在存活期加 1 秒內觸發重新驗證"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert_eq!(
        f.limits.scans.load(std::sync::atomic::Ordering::Relaxed),
        scans_before_revalidate + 1
    );
    {
        let r = f.limits.rates.lock().unwrap();
        assert!(r.all.tokens >= 0.25, "成功的重新驗證不可扣減全域限流額度");
        assert!(
            r.ips[&peer_ip].bucket.tokens >= 0.25,
            "成功的重新驗證不可扣減來源限流額度"
        );
    }

    // 以第二個獨立 Store::open 直接開啟同一資料庫撤銷（模擬 tap-code token revoke），不插固定等待。
    let epoch_before = f.state.store.credential_epoch();
    let external = Store::open(&f._dir.path().join("data")).unwrap();
    assert!(external.revoke(&token_id).unwrap());
    drop(external);
    assert_eq!(f.state.store.credential_epoch(), epoch_before);

    // 輪詢等待局域網 HTTP 請求因快取過期重驗失敗回 401（上界為存活期加 1 秒），且失敗計入退避（緊接著重試回 429）。
    let revoked_at = Instant::now();
    let scans_before_revoke = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed);
    loop {
        let r = client.get(&url).bearer_auth(&f.token).send().await.unwrap();
        if r.status() == 401 {
            break;
        }
        assert_eq!(r.status(), 200);
        assert_eq!(
            f.limits.scans.load(std::sync::atomic::Ordering::Relaxed),
            scans_before_revoke
        );
        assert!(
            revoked_at.elapsed() <= deadline,
            "外部程序撤銷憑據後超過存活期加 1 秒仍未在局域網失效"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(revoked_at.elapsed() <= deadline);
    let scans_after_reject = f.limits.scans.load(std::sync::atomic::Ordering::Relaxed);
    assert_eq!(scans_after_reject, scans_before_revoke + 1);
    let follow_up = client.get(&url).bearer_auth(&f.token).send().await.unwrap();
    assert_eq!(follow_up.status(), 429);
    assert_eq!(
        f.limits.scans.load(std::sync::atomic::Ordering::Relaxed),
        scans_after_reject
    );
}

#[tokio::test]
async fn nearby_cache_hit_touches_in_background_at_most_once_per_minute() {
    // 拉長快取存活期以專注驗證快取命中路徑下的每分鐘背景 touch 節流，避免高併發排程延遲誤觸過期重驗。
    let f = Fixture::with_limits(Limits {
        positive_ttl: Duration::from_secs(30),
        ..Default::default()
    })
    .await;
    let tokens = f.state.store.tokens().unwrap();
    let token_id = tokens[0]["id"].as_str().unwrap();
    let device = f
        .state
        .store
        .create_device(token_id, "局域網測試裝置", Some("Initial/0.1"))
        .unwrap();
    let device_id = device["id"].as_str().unwrap().to_owned();
    let secret = device["secret"].as_str().unwrap().to_owned();

    // 將資料庫中裝置的 seen_at 撥回兩分鐘前，滿足 Store::touch 超過 60 秒才寫入資料庫的 SQL 條件。
    let rewind_seen_at = |ms_ago: i64| {
        let target = (crate::storage::now() as i64) - ms_ago;
        let conn = rusqlite::Connection::open(f._dir.path().join("data/tap-code.sqlite3")).unwrap();
        conn.execute(
            "UPDATE devices SET seen_at=?2 WHERE id=?1",
            rusqlite::params![&device_id, target],
        )
        .unwrap();
        target
    };
    let old_seen = rewind_seen_at(120_000);

    // 先以 verify 預熱快取（不經過 HTTP auth），確保接下來的 HTTP 請求走快取命中路徑（hit == true）。
    let peer: IpAddr = "127.0.0.1".parse().unwrap();
    let (_, hit) = f
        .limits
        .verify(peer, &secret, &f.state.store)
        .await
        .unwrap();
    assert!(!hit);
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    assert_eq!(
        f.limits.touches.load(std::sync::atomic::Ordering::Relaxed),
        0
    );

    let client = reqwest::Client::new();
    let url = format!("http://{}/api/v1/credential", f.lan);
    let r = client
        .get(&url)
        .bearer_auth(&secret)
        .header(header::USER_AGENT, "Tap-LAN/1.0")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    // 命中快取不查庫。
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    let first_scheduled = f.limits.touched.lock().unwrap()[&device_id];

    // 輪詢等待背景 touch 完成。
    tokio::time::timeout(Duration::from_secs(30), async {
        while f.limits.touches.load(std::sync::atomic::Ordering::Relaxed) < 1 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let listed = f.state.store.devices().unwrap();
    let row = listed.iter().find(|d| d["id"] == device_id).unwrap();
    let first_seen = row["seenAt"].as_i64().unwrap();
    assert!(first_seen > old_seen);
    assert_eq!(row["agent"], "Tap-LAN/1.0");

    // 同一分鐘內連續命中快取（並更換 User-Agent），同步檢查排程時間戳確認未再排入新的背景 touch。
    for _ in 0..8 {
        let r = client
            .get(&url)
            .bearer_auth(&secret)
            .header(header::USER_AGENT, "Tap-LAN/2.0")
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 200);
    }
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    assert_eq!(
        f.limits.touched.lock().unwrap()[&device_id],
        first_scheduled
    );
    assert_eq!(
        f.limits.touches.load(std::sync::atomic::Ordering::Relaxed),
        1
    );
    let listed = f.state.store.devices().unwrap();
    let row = listed.iter().find(|d| d["id"] == device_id).unwrap();
    assert_eq!(row["agent"], "Tap-LAN/1.0");

    // 模擬已過一分鐘（將記憶體節流與資料庫 seen_at 同步往回撥 61 秒，且保持快取在有效期限內）。
    let rewound = rewind_seen_at(61_000);
    let rewound_schedule = Instant::now() - Duration::from_secs(61);
    f.limits
        .touched
        .lock()
        .unwrap()
        .insert(device_id.clone(), rewound_schedule);
    let hash: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
    f.limits
        .positive
        .lock()
        .unwrap()
        .get_mut(&hash)
        .unwrap()
        .fresh_until = Instant::now() + Duration::from_secs(30);

    let r = client
        .get(&url)
        .bearer_auth(&secret)
        .header(header::USER_AGENT, "Tap-LAN/2.0")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    assert_eq!(f.limits.scans.load(std::sync::atomic::Ordering::Relaxed), 1);
    assert!(f.limits.touched.lock().unwrap()[&device_id] > rewound_schedule);
    tokio::time::timeout(Duration::from_secs(30), async {
        while f.limits.touches.load(std::sync::atomic::Ordering::Relaxed) < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let listed = f.state.store.devices().unwrap();
    let row = listed.iter().find(|d| d["id"] == device_id).unwrap();
    assert!(row["seenAt"].as_i64().unwrap() > rewound);
    assert_eq!(row["agent"], "Tap-LAN/2.0");
}

#[tokio::test]
async fn nearby_slow_http_headers_leave_original_available_and_release() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let f = Fixture::new().await;
    let mut slow = Vec::new();
    for _ in 0..16 {
        let mut tcp = tokio::net::TcpStream::connect(f.lan).await.unwrap();
        tcp.write_all(format!("GET /api/v1/info HTTP/1.1\r\nHost: {}", f.lan).as_bytes())
            .await
            .unwrap();
        slow.push(tcp);
    }
    tokio::time::timeout(Duration::from_secs(30), async {
        while f
            .limits
            .pool
            .counts
            .lock()
            .unwrap()
            .get(&(Kind::Pending, String::new()))
            != Some(&16)
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();

    // 單一來源占滿 16 個認證前名額後，第 17 條慢連線無法取得名額並立即關閉；原入口 HTTP 與 WS 均不受影響。
    let mut extra = tokio::net::TcpStream::connect(f.lan).await.unwrap();
    let mut buf = [0u8; 16];
    let n = tokio::time::timeout(Duration::from_secs(30), extra.read(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(n, 0);

    let client = reqwest::Client::new();
    assert_eq!(
        client
            .get(format!("http://{}/api/v1/credential", f.main))
            .bearer_auth(&f.token)
            .send()
            .await
            .unwrap()
            .status(),
        200
    );

    drop(slow);
    tokio::time::timeout(Duration::from_secs(30), async {
        while f
            .limits
            .pool
            .counts
            .lock()
            .unwrap()
            .contains_key(&(Kind::Pending, String::new()))
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn nearby_reads_the_model_manifest_but_cannot_change_models() {
    let f = Fixture::new().await;
    let c = reqwest::Client::new();
    let lan = |m: Method, p: &str| {
        c.request(m, format!("http://{}/api/v1{p}", f.lan))
            .bearer_auth(&f.token)
            .header(header::CONTENT_TYPE, "application/json")
    };
    let r = lan(Method::GET, "/models/manifest").send().await.unwrap();
    assert_eq!(r.status(), 200);
    let status: serde_json::Value = serde_json::from_str(&r.text().await.unwrap()).unwrap();
    // 只有狀態：版本、筆數、時間、來源的主機名稱與「有沒有自訂網址」，不回網址本身。
    let keys: std::collections::BTreeSet<&str> = status
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    assert_eq!(
        keys,
        [
            "autoSync",
            "builtinUpdatedAt",
            "count",
            "customUrl",
            "source",
            "synced",
            "syncedAt",
            "updatedAt",
            "version"
        ]
        .into()
    );
    assert!(status["customUrl"].is_boolean());
    assert!(!status["source"].as_str().unwrap().contains("://"));
    // 直接入口照常。
    let direct = c
        .get(format!("http://{}/api/v1/models/manifest", f.main))
        .bearer_auth(&f.token)
        .send()
        .await
        .unwrap();
    assert_eq!(direct.status(), 200);
    // 會改資料或對外連線的 5 個一律不轉送（帶著有效的憑據也一樣）。
    for (m, p, body) in [
        (Method::PATCH, "/models/manifest", r#"{"autoSync":false}"#),
        (Method::POST, "/models/manifest/sync", "{}"),
        (Method::DELETE, "/agents/claude/models/cache", ""),
        (
            Method::PUT,
            "/agents/claude/models/custom",
            r#"{"models":["x"]}"#,
        ),
        (Method::POST, "/agents/claude/models/refresh", "{}"),
    ] {
        let r = lan(m.clone(), p).body(body).send().await.unwrap();
        assert!(
            matches!(r.status().as_u16(), 404 | 405),
            "{m} {p}: {}",
            r.status()
        );
    }
    // 被拒絕的 PATCH 沒有改到設定。
    let after = lan(Method::GET, "/models/manifest")
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    let after: serde_json::Value = serde_json::from_str(&after).unwrap();
    assert_eq!(after["autoSync"], status["autoSync"]);
}
