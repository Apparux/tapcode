use crate::common;
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn background_sync_persists_preferences_and_reset_stays_builtin() {
    let hits = Arc::new(AtomicUsize::new(0));
    let count = hits.clone();
    let app = axum::Router::new().route(
        "/mirror",
        axum::routing::get(move || {
            let count = count.clone();
            async move {
                if count.fetch_add(1, Ordering::SeqCst)==0{return axum::Json(json!({"error":"暂不可用"}));}
                axum::Json(json!({
                    "anthropic": {"models": {"claude-sonnet-5-5": {"cost": {"input":4,"output":8}}}},
                    "openai": {"models": {"gpt-test": {"cost": {"input":2,"output":4}}}}
                }))
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/mirror", listener.local_addr().unwrap());
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let configure = |cmd: &mut std::process::Command, root: &std::path::Path| {
        cmd.env("HOME", root)
            .env("CLAUDE_CONFIG_DIR", root.join("claude"))
            .env("CODEX_HOME", root.join("codex"));

        cmd.env("TAP_CODE_PRICES_URL", &url)
            .env("TAP_CODE_PRICES_AUTO_SYNC", "1")
            .env("TAP_CODE_PRICES_AUTO_SYNC_DELAY_MS", "30")
            .env("TAP_CODE_PRICES_AUTO_SYNC_INTERVAL_MS", "30");
    };
    let mut b = common::TestBackend::start_with(configure);
    async fn call(b: &common::TestBackend, m: Method, body: Option<Value>) -> (u16, Value) {
        let mut r = reqwest::Client::new()
            .request(m, b.api("/prices"))
            .bearer_auth(&b.token);
        if let Some(v) = body {
            r = r
                .header("content-type", "application/json")
                .body(v.to_string());
        }
        let r = r.send().await.unwrap();
        (
            r.status().as_u16(),
            serde_json::from_slice(&r.bytes().await.unwrap()).unwrap(),
        )
    }
    async fn synced(b: &common::TestBackend) {
        tokio::time::timeout(Duration::from_secs(30), async {
            loop {
                let (_, s) = call(b, Method::GET, None).await;
                if s["synced"] == true {
                    assert_eq!(s["count"], 2);
                    assert_eq!(s["from"], "自定义（127.0.0.1）");
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
    }
    let sid = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
    let dir = b.data_dir().join("claude/projects/demo");
    std::fs::create_dir_all(&dir).unwrap();
    let row = json!({"sessionId":sid,"type":"assistant","timestamp":jiff::Timestamp::now().to_string(),"uuid":"u1","cwd":"/work/demo","message":{"id":"m1","role":"assistant","model":"claude-sonnet-5-5","content":[{"type":"text","text":"测试"}],"usage":{"input_tokens":1000,"output_tokens":0}}});
    std::fs::write(dir.join(format!("{sid}.jsonl")), format!("{row}\n")).unwrap();
    async fn cost(b: &common::TestBackend) -> f64 {
        let resp = reqwest::Client::new()
            .get(b.api("/usage"))
            .bearer_auth(&b.token)
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap();
        let report: Value = serde_json::from_slice(&resp.bytes().await.unwrap()).unwrap();
        report["totals"]["month"]["costUsd"].as_f64().unwrap()
    }
    synced(&b).await;
    assert_eq!(hits.load(Ordering::SeqCst), 2);
    assert_eq!(cost(&b).await, 0.004);
    let (_, s) = call(&b, Method::DELETE, None).await;
    assert_eq!(cost(&b).await, 0.002);
    let r = reqwest::Client::new()
        .post(b.api("/prices/sync"))
        .bearer_auth(&b.token)
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap();
    let manual: Value = serde_json::from_slice(&r.bytes().await.unwrap()).unwrap();
    assert_eq!(manual["autoSync"], false);
    assert_eq!(manual["synced"], true);
    assert_eq!(cost(&b).await, 0.004);
    call(&b, Method::DELETE, None).await;
    assert_eq!(cost(&b).await, 0.002);
    assert_eq!(s["synced"], false);
    assert_eq!(s["autoSync"], false);
    assert!(s.get("from").is_none());
    assert_eq!(s["customUrl"], true);
    assert_eq!(s["preferredSource"], "models.dev");
    assert_eq!(
        call(
            &b,
            Method::PATCH,
            Some(json!({"preferredSource":"invalid"}))
        )
        .await
        .0,
        400
    );
    assert_eq!(
        call(&b, Method::PATCH, Some(json!({"wrong":true}))).await.0,
        400
    );
    assert_eq!(
        call(
            &b,
            Method::PATCH,
            Some(json!({"preferredSource":"litellm"}))
        )
        .await
        .0,
        200
    );
    b.restart_with(configure);
    let (_, s) = call(&b, Method::GET, None).await;
    assert_eq!(s["preferredSource"], "litellm");
    assert_eq!(s["autoSync"], false);
    tokio::time::sleep(Duration::from_millis(130)).await;
    assert_eq!(hits.load(Ordering::SeqCst), 3);
    assert_eq!(cost(&b).await, 0.002);
    call(&b, Method::PATCH, Some(json!({"autoSync":true}))).await;
    synced(&b).await;
    assert_eq!(hits.load(Ordering::SeqCst), 4);
    tokio::time::timeout(Duration::from_secs(30), async {
        while cost(&b).await != 0.004 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    server.abort();
}
