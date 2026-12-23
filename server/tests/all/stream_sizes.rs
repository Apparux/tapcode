//! 終端回放記下改大小（replay.rs 的 `Resize`、stream.rs 的 `resize` 訊息）：用真的 tap-code-server 開一個終端會話，
//! 一邊輸出一邊改大小，之後接上的頁面在回放裡照位置收到每一次改大小，跟當時看著的那一台收到 size 的位置一模一樣；
//! 接著要、只要最近一段、後端重啟後接回、會話結束後從檔案讀也一樣。

use crate::common;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message;

/// 一台測試用的後端：暫時的資料目錄，可以關掉再用同一個資料目錄開（重啟）。結束時收掉後端與會話的保管程序。
struct Backend {
    inner: common::TestBackend,
}

impl Backend {
    fn new() -> Self {
        Self {
            inner: common::TestBackend::start(),
        }
    }

    /// 開後端，等它說在聽了（接回保管程序拿著的會話之後才說）。
    fn start(&mut self) {
        self.inner.restart_with(|_, _| {});
    }

    /// 後端停掉（保管程序照樣拿著殼層），之後 `start` 接回來。
    fn stop(&mut self) {
        self.inner.stop();
    }

    fn api(&self, path: &str) -> String {
        self.inner.api(path)
    }

    async fn post(&self, path: &str, body: Value) -> Value {
        let response = reqwest::Client::new()
            .post(self.api(path))
            .bearer_auth(&self.inner.token)
            .header("content-type", "application/json")
            .body(body.to_string())
            .send()
            .await
            .unwrap();
        assert!(
            response.status().is_success(),
            "{path}：{}",
            response.status()
        );
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap_or(Value::Null)
    }

    async fn get(&self, path: &str) -> Value {
        let response = reqwest::Client::new()
            .get(self.api(path))
            .bearer_auth(&self.inner.token)
            .send()
            .await
            .unwrap();
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap()
    }

    async fn attach(&self, session: &str, auth: Value) -> Socket {
        let (mut socket, _) = tokio_tungstenite::connect_async(format!(
            "ws://{}/api/v1/sessions/{session}/stream",
            self.inner.address
        ))
        .await
        .unwrap();
        let mut auth = auth;
        auth["type"] = json!("auth");
        auth["token"] = json!(self.inner.token);
        socket
            .send(Message::Text(auth.to_string().into()))
            .await
            .unwrap();
        socket
    }
}

type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// 串流收到的一則：一框輸出（序號、內容），或一則 JSON。
#[derive(Debug, Clone)]
enum Got {
    Frame(u64, String),
    Json(Value),
}

/// 讀到符合條件的那一則為止（含那一則），傳回這段期間收到的全部；以單一整體 30 秒期限限制，避免被 Ping 重設。
async fn until(socket: &mut Socket, done: impl Fn(&Got) -> bool) -> Vec<Got> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    let mut out = Vec::new();
    loop {
        let message = tokio::time::timeout_at(deadline, socket.next())
            .await
            .unwrap_or_else(|_| panic!("等候超时，已收到：{out:?}"))
            .expect("连接已关闭")
            .unwrap();
        let got = match message {
            Message::Binary(data) if data.first() == Some(&0x11) && data.len() >= 9 => Got::Frame(
                u64::from_be_bytes(data[1..9].try_into().unwrap()),
                String::from_utf8_lossy(&data[9..]).into_owned(),
            ),
            Message::Text(text) => Got::Json(serde_json::from_str(text.as_str()).unwrap()),
            _ => continue,
        };
        let stop = done(&got);
        out.push(got);
        if stop {
            return out;
        }
    }
}

fn is(kind: &str) -> impl Fn(&Got) -> bool + '_ {
    move |got| matches!(got, Got::Json(message) if message["type"] == kind)
}

/// 送按鍵（0x01、4 位元組的編號、內容）。
async fn keys(socket: &mut Socket, id: u32, text: &str) {
    let mut frame = vec![1];
    frame.extend_from_slice(&id.to_be_bytes());
    frame.extend_from_slice(text.as_bytes());
    socket.send(Message::Binary(frame.into())).await.unwrap();
}

fn printed(got: &Got, text: &str) -> bool {
    matches!(got, Got::Frame(_, data) if data.contains(text))
}

/// 一段串流裡每一則改大小（`kind` 是 size 或 resize）收到時，前面最後一框的序號與大小。
fn placed(messages: &[Got], kind: &str) -> Vec<(u64, u64, u64)> {
    let mut last = 0;
    let mut out = Vec::new();
    for got in messages {
        match got {
            Got::Frame(sequence, _) => last = *sequence,
            Got::Json(message) if message["type"] == kind => out.push((
                last,
                message["cols"].as_u64().unwrap(),
                message["rows"].as_u64().unwrap(),
            )),
            _ => {}
        }
    }
    out
}

/// 回放裡的 resize：每一則的 `after` 跟送的位置（前面最後一框）對得上；傳回（after、欄、列）。
fn replayed(messages: &[Got]) -> Vec<(u64, u64, u64)> {
    let mut last = 0;
    let mut out = Vec::new();
    for got in messages {
        match got {
            Got::Frame(sequence, _) => {
                last = *sequence;
            }
            Got::Json(message) if message["type"] == "resize" => {
                let after = message["after"].as_u64().unwrap();
                // 第一則（第一框那時的大小）記在第一框前面；之後的每一則都緊接在它記著的那一框後面。
                if !out.is_empty() {
                    assert_eq!(after, last, "{message}");
                }
                out.push((
                    after,
                    message["cols"].as_u64().unwrap(),
                    message["rows"].as_u64().unwrap(),
                ));
            }
            _ => {}
        }
    }
    out
}

fn json_types(messages: &[Got]) -> Vec<String> {
    messages
        .iter()
        .filter_map(|got| match got {
            Got::Json(message) => Some(message["type"].as_str().unwrap_or_default().to_string()),
            Got::Frame(..) => None,
        })
        .collect()
}

fn size_of(messages: &[Got]) -> (u64, u64) {
    messages
        .iter()
        .find_map(|got| match got {
            Got::Json(message) if message["type"] == "size" => Some((
                message["cols"].as_u64().unwrap(),
                message["rows"].as_u64().unwrap(),
            )),
            _ => None,
        })
        .expect("没有 size")
}

#[tokio::test(flavor = "multi_thread")]
async fn replays_carry_every_resize_where_it_happened() {
    let mut backend = Backend::new();
    let workspace = tempfile::tempdir().unwrap();
    let project = backend
        .post(
            "/projects",
            json!({"name":"改大小","path":workspace.path().to_str().unwrap()}),
        )
        .await;
    let session = backend
        .post(
            "/sessions",
            json!({
                "projectId": project["id"],
                "agent": "shell",
                "args": ["-c", "while IFS= read -r line; do printf 'got:%s\\n' \"$line\"; done"],
            }),
        )
        .await;
    let id = session["id"].as_str().unwrap().to_string();

    // 看著的那一台：接上、拿輸入權，一邊輸入一邊改大小（照控制的頁面送的 resize），記下收到 size 的位置。
    let mut live = backend.attach(&id, json!({"after":0})).await;
    let opened = until(&mut live, is("status")).await;
    assert_eq!(size_of(&opened), (80, 28));
    live.send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    let mut seen = opened.clone();
    seen.extend(
        until(&mut live, |got| {
            matches!(got, Got::Json(message) if message["type"] == "control" && message["mine"] == true)
        })
        .await,
    );
    let steps = [
        ("one", Some((100, 30))),
        ("two", Some((60, 20))),
        ("three", None),
    ];
    for (index, (word, resize)) in steps.iter().enumerate() {
        keys(&mut live, index as u32 + 1, &format!("{word}\r")).await;
        let line = format!("got:{word}");
        seen.extend(until(&mut live, |got| printed(got, &line)).await);
        if let Some((cols, rows)) = resize {
            live.send(Message::Text(
                json!({"type":"resize","cols":cols,"rows":rows})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
            seen.extend(
                until(&mut live, |got| {
                    matches!(got, Got::Json(message) if message["type"] == "size" && message["cols"] == *cols)
                })
                .await,
            );
        }
    }
    // 第一則 size 是接上時現在的大小，之後的是看著的時候改的。
    let watched = placed(&seen, "size")[1..].to_vec();
    assert_eq!(
        watched
            .iter()
            .map(|(_, cols, rows)| (*cols, *rows))
            .collect::<Vec<_>>(),
        [(100, 30), (60, 20)]
    );

    // 之後從頭接上的：先是開始時的大小，接著每一次改大小都在看著的那一台收到 size 的同一個位置，最後照舊送 size。
    let mut fresh = backend.attach(&id, json!({"after":0})).await;
    let first = until(&mut fresh, is("status")).await;
    let types = json_types(&first);
    assert_eq!(types.first().map(String::as_str), Some("attached"));
    assert_eq!(types.get(1).map(String::as_str), Some("resize"));
    let sizes = replayed(&first);
    assert_eq!(sizes[0], (0, 80, 28));
    assert_eq!(&sizes[1..], watched.as_slice());
    assert_eq!(size_of(&first), (60, 20));
    // size 之後才是 control、status（舊版的頁面照 size 解析整段，跟以前一樣）。
    let tail_types = &types[types.len() - 3..];
    assert_eq!(tail_types, ["size", "control", "status"]);

    // 接著要（手上有到第一次改大小那一框）：先是那時的大小。
    let cut = watched[0].0;
    let mut resumed = backend.attach(&id, json!({"after":cut})).await;
    let rest = until(&mut resumed, is("status")).await;
    assert_eq!(
        replayed(&rest),
        [(cut, 100, 30), watched[1]],
        "接着要的回放"
    );
    assert!(rest
        .iter()
        .all(|got| !matches!(got, Got::Frame(sequence, _) if *sequence <= cut)));

    // 只要最近一段（至少最後一框）：第一框那時的大小。
    let mut side = backend.attach(&id, json!({"after":0,"tail":1})).await;
    let short = until(&mut side, is("status")).await;
    let latest = short
        .iter()
        .filter_map(|got| match got {
            Got::Frame(sequence, _) => Some(*sequence),
            _ => None,
        })
        .max()
        .unwrap();
    assert_eq!(replayed(&short), [(latest - 1, 60, 20)]);
    drop((fresh, resumed, side, live));

    // 後端重啟（部署）：保管程序拿著殼層，新的後端接回來，回放裡的改大小照樣在。
    backend.stop();
    backend.start();
    let mut again = backend.attach(&id, json!({"after":0})).await;
    let mut back = until(&mut again, is("status")).await;
    assert_eq!(replayed(&back), sizes);
    assert_eq!(size_of(&back), (60, 20));
    // 接回之後改大小照樣接著記。
    again
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    back.extend(
        until(&mut again, |got| {
            matches!(got, Got::Json(message) if message["type"] == "control" && message["mine"] == true)
        })
        .await,
    );
    again
        .send(Message::Text(
            json!({"type":"resize","cols":90,"rows":25})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    back.extend(
        until(&mut again, |got| {
            matches!(got, Got::Json(message) if message["type"] == "size" && message["cols"] == 90)
        })
        .await,
    );
    keys(&mut again, 1, "four\r").await;
    back.extend(until(&mut again, |got| printed(got, "got:four")).await);
    let mut grown = sizes.clone();
    grown.push(*placed(&back, "size").last().unwrap());
    assert_eq!((grown.last().unwrap().1, grown.last().unwrap().2), (90, 25));
    let mut check = backend.attach(&id, json!({"after":0})).await;
    assert_eq!(replayed(&until(&mut check, is("status")).await), grown);
    drop((again, check));

    // 結束之後（後端再重啟一次，從資料庫打開、從檔案讀）：回放裡的改大小照樣在，size 是結束時的大小（以前一律 80×28）。
    backend
        .post(&format!("/sessions/{id}/terminate"), json!({}))
        .await;
    let deadline = Instant::now() + Duration::from_secs(15);
    while backend.get(&format!("/sessions/{id}")).await["status"] == "running" {
        assert!(Instant::now() < deadline, "会话没有结束");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.stop();
    backend.start();
    let mut ended = backend.attach(&id, json!({"after":0})).await;
    let closed = until(&mut ended, is("status")).await;
    assert_eq!(replayed(&closed), grown);
    assert_eq!(size_of(&closed), (90, 25));
}
