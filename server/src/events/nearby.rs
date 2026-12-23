//! 附近的事件迴圈不訂閱管理來源；新增全機事件時不會自然出現在附近入口。
use super::*;
pub(super) async fn run(
    mut sender: Sender,
    mut receiver: futures_util::stream::SplitStream<WebSocket>,
    state: Arc<AppState>,
    id: String,
) -> anyhow::Result<()> {
    sender.nearby_events();
    let changed = state.sessions.changed.clone();
    let mut shutdown = state.shutdown.subscribe();
    let mut heartbeat = tokio::time::interval(Duration::from_secs(2));
    let mut sent = state
        .sessions
        .live_runtimes()
        .into_iter()
        .map(|runtime| {
            let id = runtime.info.lock().unwrap().id.clone();
            let marks = (
                runtime.revision.load(Ordering::Relaxed),
                runtime.pulse.load(Ordering::Relaxed),
            );
            (id, marks)
        })
        .collect::<HashMap<_, _>>();
    let mut catalog = state.sessions.catalog.load(Ordering::Relaxed);
    let sessions = state.sessions.list()?;
    send(&mut sender, json!({"type":"sessions","sessions":sessions})).await?;
    shells(&mut sender, &state).await?;
    let mut following = Following {
        state: Arc::clone(&state),
        keys: HashMap::new(),
    };
    let mut changes = state.follows.subscribe();
    let mut touched = state.sessions.touched.subscribe();
    let mut dirty = HashSet::<String>::new();
    let flush = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(flush);
    // 下一次讀的時間：閒置的對話立即讀；連續寫入沿用已排的期限。
    let mut deadline: Option<tokio::time::Instant> = None;
    // 附近只排程對話及子代理；不建立原入口的背景訂閱與工作佇列。
    let mut jobs = FuturesUnordered::<Job>::new();
    loop {
        tokio::select! {
            _ = shutdown.changed() => break,
            _ = heartbeat.tick() => {
                if !state.store.credential_exists(&id) {send(&mut sender,json!({"type":"error","code":"unauthorized","message":"访问凭据已被撤销"})).await?; break; }
                // notify_waiters 不保留最後通知；心跳按修訂號補送。
                resend(&mut sender,&state,&mut catalog).await?;
                push(&mut sender,&state,&mut sent).await?;
                sender.raw(Message::Ping(Vec::new().into())).await?;
            }
            _ = changed.notified() => {
                resend(&mut sender, &state, &mut catalog).await?;
                push(&mut sender, &state, &mut sent).await?;
            }
            entry = touched.recv() => match entry {
                Ok(id) => if let Some(entry) = state.sessions.entry(&id)? {
                    send(&mut sender, json!({"type":"session", "session":entry})).await?;
                },
                Err(RecvError::Lagged(_)) => {
                    send(&mut sender, json!({"type":"sessions", "sessions":state.sessions.list()?})).await?;
                    shells(&mut sender, &state).await?;
                }
                Err(RecvError::Closed) => break,
            },
            Some((key, epoch, outcome)) = jobs.next(), if !jobs.is_empty() => {
                finish(&mut sender,&state,&mut following,&key,epoch,outcome).await?;
                if dirty.contains(&key) { soon(&mut deadline,flush.as_mut(),tokio::time::Instant::now()); }
            }
            message = receiver.next() => match message {
                Some(Ok(Message::Ping(data))) => sender.raw(Message::Pong(data)).await?,
                Some(Ok(Message::Pong(_))) => {},
                Some(Ok(Message::Text(text))) => {
                    let value: Value = serde_json::from_str(&text).unwrap_or_default();
                    match value["type"].as_str() {
                        Some("ping") => send(&mut sender,json!({"type":"pong"})).await?,
                        Some("follow") => if let Some(key) = follow_key(&value).filter(|k| is_chat(k)) {
                            if !following.keys.contains_key(&key) {
                                if following.keys.len() >= 16 { continue; }
                                state.follows.follow(&key, crate::follow::Targets::default());
                            }
                            let epoch = following.keys.get(&key).map_or(0, |f| f.epoch.wrapping_add(1));
                            following.keys.insert(key.clone(), Followed { cursor:value["cursor"].as_u64(),epoch,..Followed::default() });
                            dirty.remove(&key);
                            if let Some(job) = start(&state, &mut following, &key) { jobs.push(job); }
                        },
                        Some("unfollow") => if let Some(key) = follow_key(&value).filter(|k| is_chat(k)) {
                            dirty.remove(&key);
                            if following.keys.remove(&key).is_some() { state.follows.unfollow(&key); }
                        },
                        _ => {},
                    }
                }
                _ => break,
            },
            _ = &mut flush, if deadline.is_some() => {
                deadline = None;
                let now = tokio::time::Instant::now();
                for key in std::mem::take(&mut dirty) {
                    let Some(f) = following.keys.get(&key) else {continue};
                    if f.busy { dirty.insert(key); continue; }
                    let due = f.read_at(&key,now);
                    if due > now { dirty.insert(key); soon(&mut deadline,flush.as_mut(),due); continue; }
                    if let Some(job) = start(&state, &mut following, &key) { jobs.push(job); }
                }
            }
            change = changes.recv() => {
                let now = tokio::time::Instant::now();
                let at = match change {
                    Ok(key) => {
                        let Some(f) = following.keys.get(&key) else {continue};
                        dirty.insert(key.clone());
                        if f.busy {continue;}
                        f.read_at(&key, now)
                    }
                    Err(RecvError::Lagged(_)) => { dirty.extend(following.keys.keys().cloned()); now }
                    Err(RecvError::Closed) => break,
                };
                soon(&mut deadline, flush.as_mut(), at);
            }
        }
    }
    Ok(())
}
