//! 工作區事件：以 WebSocket 推送會話清單的即時變化，讓每台裝置都能看到誰在輸出、誰在等你。
mod nearby;
use crate::{
    auth::origin_allowed,
    http::ApiError,
    storage::now,
    stream::{send, Sender},
    transcript::Window,
    AppState,
};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{HeaderMap, StatusCode},
    response::Response,
};
use futures_util::{stream::FuturesUnordered, StreamExt};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    hash::{Hash, Hasher},
    path::PathBuf,
    pin::Pin,
    sync::{atomic::Ordering, Arc, OnceLock},
    time::Duration,
};
use tokio::{sync::broadcast::error::RecvError, time::timeout};

fn pulse() -> &'static tokio::sync::watch::Sender<u64> {
    static PULSE: OnceLock<tokio::sync::watch::Sender<u64>> = OnceLock::new();
    PULSE.get_or_init(|| tokio::sync::watch::channel(0).0)
}

static ACTIVE_CLIENTS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// 目前是否有已驗證的工作區事件連線在線。
pub fn has_clients() -> bool {
    ACTIVE_CLIENTS.load(Ordering::Relaxed) > 0
}

struct EventClientGuard;

impl EventClientGuard {
    fn enter(state: &AppState) -> Self {
        if ACTIVE_CLIENTS.fetch_add(1, Ordering::Relaxed) == 0 {
            state.servers.wake_authorized_pool(state);
        }
        Self
    }
}

impl Drop for EventClientGuard {
    fn drop(&mut self) {
        ACTIVE_CLIENTS.fetch_sub(1, Ordering::Relaxed);
    }
}

/// 通知所有工作區事件連線檢查各模組修訂號並即時推送最新狀態。
pub fn notify() {
    pulse().send_modify(|version| *version = version.wrapping_add(1));
}

pub async fn upgrade(
    nearby: Option<axum::Extension<crate::http::nearby::Link>>,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    if !origin_allowed(&state, &headers) {
        return Err(ApiError(StatusCode::FORBIDDEN, "网页来源未获允许".into()));
    }
    let relayed = crate::memory_guard::api::relayed(&headers);
    let nearby = nearby.map(|l| l.0);
    let permit =
        if nearby.is_some() {
            None
        } else {
            Some(
                state.connections.clone().try_acquire_owned().map_err(|_| {
                    ApiError(StatusCode::TOO_MANY_REQUESTS, "连接数已达上限".into())
                })?,
            )
        };
    let first = nearby
        .as_ref()
        .map(|l| l.first())
        .transpose()
        .map_err(|_| ApiError(StatusCode::TOO_MANY_REQUESTS, "连接繁忙，请重试".into()))?;
    Ok(ws
        .max_message_size(16 * 1024)
        .max_frame_size(16 * 1024)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            let cancel = nearby.clone();
            let task = handle(socket, state, relayed, nearby, first);
            if let Some(l) = cancel {
                tokio::select! {biased;_=l.cancelled()=>{},_=task=>{}}
            } else {
                let _ = task.await;
            }
        }))
}

/// 清單本身變了（改名、刪除）時整份重送，頁面直接換掉舊清單。
async fn resend(sender: &mut Sender, state: &AppState, catalog: &mut u64) -> anyhow::Result<()> {
    let current = state.sessions.catalog.load(Ordering::Relaxed);
    if current == *catalog {
        return Ok(());
    }
    *catalog = current;
    let sessions = state.sessions.list()?;
    send(sender, json!({"type":"sessions","sessions":sessions})).await?;
    shells(sender, state).await
}

/// 附屬終端（右側欄「终端」分頁開的 shell）另外整份送，不混進會話清單；頁面依 parent 分給各會話。
async fn shells(sender: &mut Sender, state: &AppState) -> anyhow::Result<()> {
    let shells = state.sessions.all_shells()?;
    send(sender, json!({"type":"shells","shells":shells})).await
}

/// 只送出修訂號有變的會話；狀態集中在後端，所有連線看到同一份事實。
/// 附屬終端用 `shell`，舊版頁面不認得就略過，不會出現在會話欄裡。
/// 只是又有輸出（最後輸出時間變了）的會話只送時間（`output`），不送整份會話。
async fn push(
    sender: &mut Sender,
    state: &AppState,
    sent: &mut HashMap<String, (u64, u64)>,
) -> anyhow::Result<()> {
    for runtime in state.sessions.live_runtimes() {
        let (id, kind) = {
            let info = runtime.info.lock().unwrap();
            let kind = if info.parent.is_some() {
                "shell"
            } else {
                "session"
            };
            (info.id.clone(), kind)
        };
        let revision = runtime.revision.load(Ordering::Relaxed);
        let pulse = runtime.pulse.load(Ordering::Relaxed);
        let previous = sent.insert(id.clone(), (revision, pulse));
        match previous {
            Some(marks) if marks == (revision, pulse) => {}
            Some((known, _)) if known == revision && kind == "session" => {
                let at = runtime.activity.lock().unwrap().last_output_at;
                send(sender, json!({"type":"output","id":id,"at":at})).await?;
            }
            _ => send(sender, json!({"type":kind,"session":runtime.snapshot()})).await?,
        }
    }
    Ok(())
}

async fn memory_guard_snapshot(sender: &mut Sender, state: &Arc<AppState>) -> anyhow::Result<()> {
    let store = Arc::clone(&state.store);
    match tokio::task::spawn_blocking(move || store.memory_guard_incidents(None, now(), 200))
        .await?
    {
        Ok(incidents) => {
            send(
                sender,
                json!({"type":"memory-guard-incidents","incidents":incidents}),
            )
            .await?
        }
        Err(error) => crate::log_warn!("无法读取内存保护事件快照：{error:#}"),
    }
    Ok(())
}

async fn memory_guard_state(
    sender: &mut Sender,
    state: &Arc<AppState>,
    credential: &crate::storage::Credential,
    relayed: bool,
) -> anyhow::Result<()> {
    let writable = crate::memory_guard::api::writable(state, credential, relayed);
    if let Ok(value) = crate::memory_guard::api::state_json(Arc::clone(state), writable).await {
        send(sender, json!({"type":"memory-guard-state","state":value})).await?;
    }
    Ok(())
}

async fn handle(
    socket: WebSocket,
    state: Arc<AppState>,
    relayed: bool,
    nearby: Option<crate::http::nearby::Link>,
    first_permit: Option<crate::http::nearby::Lease>,
) -> anyhow::Result<()> {
    let (sink, mut receiver) = socket.split();
    let mut sender = Sender::new(sink);
    let first = timeout(Duration::from_secs(5), receiver.next()).await?;
    let auth = match first {
        Some(Ok(Message::Text(text))) => serde_json::from_str::<Value>(&text).ok(),
        _ => None,
    };
    let token = auth
        .as_ref()
        .filter(|v| v["type"] == "auth")
        .and_then(|v| v["token"].as_str());
    let (credential, _slot) = if let Some(l) = &nearby {
        match l
            .authenticate(token.unwrap_or(""), &state.store, true)
            .await
        {
            Ok((c, permit, _)) => (Some(c), Some(permit)),
            Err(crate::http::nearby::Failure::Busy) => {
                crate::stream::busy(&mut sender).await?;
                return Ok(());
            }
            Err(_) => (None, None),
        }
    } else {
        (token.and_then(|t| state.store.authenticate(t)), None)
    };
    drop(first_permit);
    // 頁面解得開 deflate：登入通過後送出的都壓縮（見 `stream::Sender`）。
    let deflate = auth.as_ref().is_some_and(|auth| auth["deflate"] == true);
    // 頁面看得懂精簡的團隊摘要（見 `teams::summaries`）：沒表示的舊頁面照舊拿到完整內容。
    let team_slim = auth.as_ref().is_some_and(|auth| auth["teamSlim"] == true);
    drop(auth);
    let Some(credential) = credential else {
        send(
            &mut sender,
            json!({"type":"error","code":"unauthorized","message":"访问凭据无效或已被撤销"}),
        )
        .await?;
        sender.close().await?;
        return Ok(());
    };
    if deflate {
        sender.compress();
    }
    if nearby.is_some() {
        return nearby::run(sender, receiver, state, credential.id).await;
    }
    let _client_guard = EventClientGuard::enter(&state);
    // 訂閱在初始會話清單之前；附近入口已在上方轉到獨立迴圈。
    let mut pool_changes = state.pool_flows.subscribe();
    let token_id = &credential.id;
    // 先記下修訂號再取清單：其間的變更至多重送一次，不會遺漏。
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
    // 先訂閱再讀快照；若同一筆同時出現在兩處，頁面以 incidentId 合併。
    let mut guard_incidents = state.memory_guard.incidents.subscribe();
    let mut guard_state = state.memory_guard.changes.subscribe();
    memory_guard_snapshot(&mut sender, &state).await?;
    memory_guard_state(&mut sender, &state, &credential, relayed).await?;
    let changed = Arc::clone(&state.sessions.changed);
    // 先訂閱全域事件脈衝並記下各模組修訂號，再送初始快照：避免初始化期間漏掉通知。
    let mut pulse_rx = pulse().subscribe();
    // 插件裝了、停了或設定改了（可能是另一台裝置改的）：通知頁面重新讀取。
    let mut plugins = state.plugins.revision();
    let mut themes = state.themes.revision();
    // 各 CLI 的額度（quota.rs）：連上時送一次，之後變了才送。
    let mut quota = state.quota.subscribe();
    send(
        &mut sender,
        json!({"type":"quota","windows":state.quota.report()}),
    )
    .await?;
    // 頁面開著「性能 → 实测指标」：每取樣一次（metrics.rs）推一份，不必頁面每幾秒來問。
    let mut metrics_watch: Option<u64> = None;
    // 頁面按需訂閱本機資源（概覽或詳情）：無訂閱者時不採樣。
    let mut resource_watch: Option<crate::resources::ResourceWatch> = None;
    // 頁面按需訂閱會話分支 PR 與 CI 狀態（同會話多連線共享單一查詢排程，上限 8 個）。
    let mut pr_watches: HashMap<String, crate::git::pr::PrWatch> = HashMap::new();
    // 頁面按需訂閱系統日誌增量、通知渠道、CLI 更新/安裝任務、帳號切換進度與今日用量。
    let mut logs_watch: Option<LogsWatch> = None;
    let logs_flush = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(logs_flush);
    let mut channels_watch: Option<u64> = None;
    let mut agent_jobs_watch: Option<u64> = None;
    let mut switch_watch: Option<SwitchWatch> = None;
    let mut usage_today_watch: Option<UsageTodayWatch> = None;
    let mut usage_today_jobs = FuturesUnordered::<UsageTodayJob>::new();
    // 掃碼配對變了（pairing.rs）、前端換了新版（update.rs）：告訴頁面，頁面不必定時來問。
    let mut pairings = state.pairings.revision();
    // 項目新增、改名、移除了（可能是另一台裝置改的）：把新的清單推給頁面。
    let mut projects = state.store.projects_revision();
    let mut automations = state.store.automations_revision();
    let mut teams = crate::teams::revision();
    let mut version = crate::update::version_revision();
    let mut servers = state.servers.revision();
    let mut updater = crate::update::all::revision(&state);
    let direct = crate::memory_guard::api::direct_writable(&state, &credential, relayed);
    let mut parsers = crate::sessions::parsers_revision();
    if let Ok(list) = crate::teams::summaries(&state, team_slim) {
        send(&mut sender, json!({"type":"teams","teams":list})).await?;
    }
    if let Ok(list) = crate::servers::snapshot(&state) {
        send(&mut sender, json!({"type":"servers","servers":list})).await?;
    }
    {
        let update_state = Arc::clone(&state);
        if let Ok(summary) =
            tokio::task::spawn_blocking(move || crate::update::all::summary(&update_state, direct))
                .await
        {
            send(&mut sender, json!({"type":"update","summary":summary})).await?;
        }
    }
    {
        let parser_state = Arc::clone(&state);
        if let Ok(list) =
            tokio::task::spawn_blocking(move || parser_state.sessions.parser_summaries()).await
        {
            send(&mut sender, json!({"type":"parsers","parsers":list})).await?;
        }
    }
    let mut shutdown = state.shutdown.subscribe();
    // 每 2 秒保活與憑據撤銷檢查；模組狀態與會話異動由事件脈衝即時驅動。
    let mut heartbeat = tokio::time::interval(Duration::from_secs(2));
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    heartbeat.tick().await;
    // 這個頁面在不在眼前（頁面自己回報）：所有頁面都不在眼前時才推送系統通知。連線結束就移除。
    let page = state.push.page(now());
    // 頁面正在看的對話與子代理（頁面送 follow）：紀錄檔一寫入（inotify），就把新的部分直接推給頁面。
    // 同一批寫入只讀一次：收到變化後等 30 毫秒再讀。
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
    // 讀紀錄、跑 git、算用量都不在這個迴圈裡等：各自算，算好了回到這裡比對、送出。對話（含子代理的
    // 過程）一條，git 狀態與用量另一條；兩邊都有結果時先送對話，git 或用量再慢也不擋聊天的更新，
    // 這段時間裡頁面的訊息、心跳、會話清單照常處理。
    let mut urgent = FuturesUnordered::<Job>::new();
    let mut background = FuturesUnordered::<Job>::new();
    loop {
        tokio::select! {
            biased;
            _=shutdown.changed()=>break,
            event=guard_incidents.recv()=>match event {
                Ok(incident)=>send(&mut sender,json!({"type":"memory-guard","incident":&*incident})).await?,
                Err(RecvError::Lagged(_))=>memory_guard_snapshot(&mut sender,&state).await?,
                Err(RecvError::Closed)=>break,
            },
            _=guard_state.changed()=>memory_guard_state(&mut sender,&state,&credential,relayed).await?,
            event=pool_changes.recv()=>match event {
                Ok(change)=>{
                    let mut message = serde_json::to_value(change)?;
                    message["type"] = json!("pool");
                    send(&mut sender,message).await?;
                },
                Err(RecvError::Lagged(_))=>send(&mut sender,json!({"type":"pool","refresh":true})).await?,
                Err(RecvError::Closed)=>break,
            },
            Some((key,epoch,outcome))=urgent.next(),if !urgent.is_empty()=>{
                finish(&mut sender,&state,&mut following,&key,epoch,outcome).await?;
                // 算的時候又有變化：馬上再算一次。
                if dirty.contains(&key){
                    soon(&mut deadline,flush.as_mut(),tokio::time::Instant::now());
                }
            }
            message=receiver.next()=>match message{
                Some(Ok(Message::Ping(data)))=>{page.heard(now());sender.raw(Message::Pong(data)).await?;}
                Some(Ok(Message::Text(text)))=>{
                    page.heard(now());
                    let value=serde_json::from_str::<Value>(&text).unwrap_or_default();
                    match value["type"].as_str(){
                        // 喚醒探測：手機從背景回來時確認連線仍然有效。
                        Some("ping")=>send(&mut sender,json!({"type":"pong"})).await?,
                        // 頁面在不在眼前：變化時、連上時，在眼前時每 15 秒一次。頁面也報正在看哪個會話，
                        // 但任何頁面在眼前就整個不推，所以用不到。
                        Some("visible")=>page.report(value["visible"].as_bool()==Some(true),now()),
                        // 頁面量到的「收到到處理完、畫完」：攢夠一批（或要切到背景時）才送一次，不定時回報。
                        Some("render")=>{
                            let numbers=|key:&str|value[key].as_array().map(|list|list.iter().filter_map(Value::as_f64).collect::<Vec<_>>()).unwrap_or_default();
                            crate::http::record_render(&numbers("samples"),&numbers("paints"));
                        }
                        // 開著「实测指标」：馬上送一份，之後每取樣一次推一份；關掉了就停。
                        Some("metrics")=>{
                            if value["on"].as_bool()==Some(true){
                                metrics_watch=Some(crate::metrics::metrics().revision());
                                send(&mut sender,json!({"type":"metrics","report":crate::http::full_metrics(&state)})).await?;
                            }else{
                                metrics_watch=None;
                            }
                        }
                        // 按需訂閱系統資源概覽或詳情：無訂閱者時後端不採樣。
                        Some("resources")=>{
                            if value["on"].as_bool()==Some(true){
                                let detail=value["detail"].as_bool()==Some(true);
                                if resource_watch.as_ref().is_none_or(|watch|watch.detail!=detail){
                                    let mut watch=state.resources_feed.watch(detail);
                                    if let Some(data)=watch.take_fresh(){
                                        send(&mut sender,json!({"type":"resources","detail":detail,"data":*data})).await?;
                                    }
                                    resource_watch=Some(watch);
                                }
                            }else{
                                resource_watch=None;
                            }
                        }
                        // 按需訂閱會話分支 PR 與 CI 狀態（多面板、多裝置共享單一排程與快取）。
                        Some("pr")=>{
                            let Some(id)=value["id"].as_str().filter(|id|uuid::Uuid::parse_str(id).is_ok()).map(str::to_string) else {continue};
                            if value["on"].as_bool()==Some(true){
                                let refresh=value["refresh"].as_bool()==Some(true);
                                if pr_watches.contains_key(&id){
                                    if refresh{state.pr_feed.kick(&id);}
                                }else if pr_watches.len()<8{
                                    let mut watch=state.pr_feed.watch(Arc::clone(&state),id.clone(),refresh);
                                    if let Some(info)=watch.take_fresh(){
                                        send(&mut sender,json!({"type":"pr","id":id,"info":*info})).await?;
                                    }
                                    pr_watches.insert(id,watch);
                                }
                            }else{
                                pr_watches.remove(&id);
                            }
                        }
                        // 按需訂閱系統日誌增量（設定 → 日志）。
                        Some("logs")=>{
                            if value["on"].as_bool()==Some(true){
                                let mut after=value["after"].as_u64().unwrap_or(0);
                                let seen_rev=crate::logs::revision();
                                if let Some(logs)=crate::logs::global(){
                                    let entries=logs.since(Some(after),500);
                                    if let Some(last)=entries.last(){
                                        after=last.seq;
                                        send(&mut sender,json!({"type":"logs","entries":entries})).await?;
                                    }
                                }
                                logs_watch=Some(LogsWatch{
                                    after,
                                    seen_rev,
                                    pending:false,
                                    last_sent:tokio::time::Instant::now(),
                                });
                            }else{
                                logs_watch=None;
                            }
                        }
                        // 按需訂閱通知渠道清單（設定 → 通知 → 通知渠道）。
                        Some("channels")=>{
                            if value["on"].as_bool()==Some(true){
                                channels_watch=Some(crate::storage::channels_revision());
                                let ch_state=Arc::clone(&state);
                                if let Ok(Ok(list))=tokio::task::spawn_blocking(move||crate::channels::list_views(&ch_state.store)).await{
                                    send(&mut sender,json!({"type":"channels","channels":list})).await?;
                                }
                            }else{
                                channels_watch=None;
                            }
                        }
                        // 按需訂閱 CLI 更新、安裝與 Node.js 下載工作進度。
                        Some("agent-jobs")=>{
                            if value["on"].as_bool()==Some(true){
                                agent_jobs_watch=Some(crate::sessions::agent_jobs_revision());
                                send(&mut sender,json!({"type":"agent-jobs","jobs":state.sessions.agent_jobs_snapshot()})).await?;
                            }else{
                                agent_jobs_watch=None;
                            }
                        }
                        // 按需訂閱特定帳號切換與會話重連進度。
                        Some("account-switch")=>{
                            if value["on"].as_bool()==Some(true){
                                let agent=value["agent"].as_str().unwrap_or("").trim().to_string();
                                let op_id=value["operationId"].as_str().unwrap_or("").trim().to_string();
                                if !agent.is_empty() && !op_id.is_empty(){
                                    let seen_rev=crate::accounts::http::switches_revision();
                                    let sw_state=Arc::clone(&state);
                                    let (a,o)=(agent.clone(),op_id.clone());
                                    let progress=tokio::task::spawn_blocking(move||crate::accounts::http::switch_progress_value(&sw_state,&a,&o)).await.ok().flatten();
                                    match progress{
                                        Some(progress)=>{
                                            let signature=progress.to_string();
                                            send(&mut sender,json!({"type":"account-switch","agent":agent,"operationId":op_id,"progress":progress})).await?;
                                            switch_watch=Some(SwitchWatch{agent,operation_id:op_id,seen_rev,signature:Some(signature)});
                                        }
                                        None=>{
                                            send(&mut sender,json!({"type":"account-switch","agent":agent,"operationId":op_id,"missing":true})).await?;
                                            switch_watch=None;
                                        }
                                    }
                                }
                            }else{
                                switch_watch=None;
                            }
                        }
                        // 按需訂閱狀態列今日總花費（無活動零運算，活動時節流重算並僅於數值變更時推送）。
                        Some("usage-today")=>{
                            if value["on"].as_bool()==Some(true){
                                let tz=value["tz"].as_i64().unwrap_or(0).clamp(-14*60,14*60) as i32;
                                let need_start=usage_today_watch.as_ref().is_none_or(|watch|watch.tz!=tz);
                                if need_start{
                                    let epoch=usage_today_watch.as_ref().map_or(1,|w|w.epoch.wrapping_add(1));
                                    let day_bucket=local_day_bucket(now(),tz);
                                    usage_today_watch=Some(UsageTodayWatch{
                                        tz,
                                        signature:None,
                                        last_ran:tokio::time::Instant::now(),
                                        day_bucket,
                                        dirty:false,
                                        busy:true,
                                        epoch,
                                    });
                                    usage_today_jobs.push(start_usage_today(&state,tz,epoch));
                                }
                            }else{
                                usage_today_watch=None;
                            }
                        }
                        // 開始看某個會話的對話（或某個子代理的過程），從 cursor 之後推；沒有 cursor 從最新的一段。
                        // 同一份重新 follow（換了 cursor）：之前還在算的結果不要了。
                        Some("follow")=>if let Some(key)=follow_key(&value){
                            if !following.keys.contains_key(&key){
                                if following.keys.len()>=16{continue;}
                                state.follows.follow(&key,crate::follow::Targets::default());
                            }
                            let epoch=following.keys.get(&key).map_or(0,|followed|followed.epoch.wrapping_add(1));
                            following.keys.insert(key.clone(),Followed{cursor:value["cursor"].as_u64(),epoch,..Followed::default()});
                            dirty.remove(&key);
                            if let Some(job)=start(&state,&mut following,&key){
                                lane(&key,&mut urgent,&mut background).push(job);
                            }
                        },
                        Some("unfollow")=>if let Some(key)=follow_key(&value){
                            dirty.remove(&key);
                            if following.keys.remove(&key).is_some(){state.follows.unfollow(&key);}
                        },
                        _=>{}
                    }
                }
                // 瀏覽器自動回的 pong 也算有動靜：連線還活著。
                Some(Ok(Message::Pong(_)|Message::Binary(_)))=>page.heard(now()),
                _=>break,
            },
            _=&mut flush,if deadline.is_some()=>{
                deadline=None;
                let now=tokio::time::Instant::now();
                let mut later:Option<tokio::time::Instant>=None;
                for key in std::mem::take(&mut dirty){
                    let Some(followed)=following.keys.get(&key) else {continue};
                    // 還在算：算完再算一次，其間的變化併在一起。
                    if followed.busy{
                        dirty.insert(key);
                        continue;
                    }
                    let due=followed.read_at(&key,now);
                    if due>now{
                        later=Some(later.map_or(due,|later:tokio::time::Instant|later.min(due)));
                        dirty.insert(key);
                        continue;
                    }
                    if let Some(job)=start(&state,&mut following,&key){
                        lane(&key,&mut urgent,&mut background).push(job);
                    }
                }
                if let Some(at)=later{
                    soon(&mut deadline,flush.as_mut(),at);
                }
            }
            change=changes.recv()=>{
                let now=tokio::time::Instant::now();
                let at=match change{
                    Ok(key) if following.keys.contains_key(&key)=>{
                        let followed=&following.keys[&key];
                        let at=if is_chat(&key){followed.read_at(&key,now)}else{now+CHAT_GAP};
                        dirty.insert(key);
                        if followed.busy{continue;}
                        at
                    }
                    Err(RecvError::Lagged(_))=>{dirty.extend(following.keys.keys().cloned());now}
                    _=>continue,
                };
                soon(&mut deadline,flush.as_mut(),at);
            }
            // 已結束的會話某一筆變了：只讀、只送那一筆。
            id=touched.recv()=>if let Ok(id)=id{
                if let Some(entry)=state.sessions.entry(&id)?{send(&mut sender,json!({"type":"session","session":entry})).await?;}
                maybe_refresh_usage_today(&state,&mut usage_today_watch,&mut usage_today_jobs,true);
            },
            _=changed.notified()=>{
                resend(&mut sender,&state,&mut catalog).await?;
                push(&mut sender,&state,&mut sent).await?;
                maybe_refresh_usage_today(&state,&mut usage_today_watch,&mut usage_today_jobs,true);
            }
            _=quota.changed()=>{
                send(&mut sender,json!({"type":"quota","windows":state.quota.report()})).await?;
                maybe_refresh_usage_today(&state,&mut usage_today_watch,&mut usage_today_jobs,true);
            }
            Some((epoch,tz,result))=usage_today_jobs.next(),if !usage_today_jobs.is_empty()=>{
                if let Some(watch)=usage_today_watch.as_mut(){
                    if watch.epoch==epoch && watch.tz==tz{
                        watch.busy=false;
                        watch.last_ran=tokio::time::Instant::now();
                        watch.day_bucket=local_day_bucket(now(),tz);
                        if let Ok(mut value)=result{
                            let generated=value.as_object_mut().and_then(|fields|fields.remove("generatedAt"));
                            let signature=value.to_string();
                            if let Some(at)=generated{value["generatedAt"]=at;}
                            if watch.signature.as_deref()!=Some(signature.as_str()){
                                watch.signature=Some(signature);
                                send(&mut sender,json!({"type":"usage-today","tz":tz,"report":value})).await?;
                            }
                        }
                        if watch.dirty && watch.last_ran.elapsed()>=USAGE_TODAY_GAP{
                            watch.dirty=false;
                            watch.busy=true;
                            usage_today_jobs.push(start_usage_today(&state,tz,watch.epoch));
                        }
                    }
                }
            }
            _=&mut logs_flush,if logs_watch.as_ref().is_some_and(|watch|watch.pending)=>{
                if let Some(watch)=logs_watch.as_mut(){
                    watch.pending=false;
                    watch.seen_rev=crate::logs::revision();
                    watch.last_sent=tokio::time::Instant::now();
                    if let Some(logs)=crate::logs::global(){
                        let entries=logs.since(Some(watch.after),500);
                        if let Some(last)=entries.last(){
                            watch.after=last.seq;
                            send(&mut sender,json!({"type":"logs","entries":entries})).await?;
                        }
                    }
                }
            }
            Some(data)=async{
                match resource_watch.as_mut(){
                    Some(watch)=>watch.next().await,
                    None=>std::future::pending().await,
                }
            },if resource_watch.is_some()=>{
                let detail=resource_watch.as_ref().is_some_and(|watch|watch.detail);
                send(&mut sender,json!({"type":"resources","detail":detail,"data":*data})).await?;
            }
            Some((id,info))=next_pr_event(&mut pr_watches),if !pr_watches.is_empty()=>{
                send(&mut sender,json!({"type":"pr","id":id,"info":*info})).await?;
            }
            Ok(())=pulse_rx.changed()=>{
                let revision=state.plugins.revision();
                if revision!=plugins{
                    plugins=revision;
                    send(&mut sender,json!({"type":"plugins","revision":revision})).await?;
                }
                let revision=state.themes.revision();
                if revision!=themes{
                    themes=revision;
                    send(&mut sender,json!({"type":"themes","revision":revision})).await?;
                }
                let revision=state.store.projects_revision();
                if revision!=projects{
                    projects=revision;
                    send(&mut sender,json!({"type":"projects","projects":state.store.projects()?})).await?;
                }
                // 定時任務改了（新增、修改、刪除、跑了一次）：送新的清單。
                let revision=state.store.automations_revision();
                if revision!=automations{
                    automations=revision;
                    send(&mut sender,json!({"type":"automations","automations":state.store.automations()?})).await?;
                }
                // 團隊清單、成員或任務狀態變了：整份送最新摘要清單。
                let revision=crate::teams::revision();
                if revision!=teams{
                    teams=revision;
                    if let Ok(list)=crate::teams::summaries(&state,team_slim){
                        send(&mut sender,json!({"type":"teams","teams":list})).await?;
                    }
                }
                let revision=state.pairings.revision();
                if revision!=pairings{
                    pairings=revision;
                    send(&mut sender,json!({"type":"pairings"})).await?;
                }
                let revision=crate::update::version_revision();
                if revision!=version{
                    version=revision;
                    send(&mut sender,json!({"type":"version","web":crate::update::web_version()})).await?;
                }
                let revision=state.servers.revision();
                if revision!=servers{
                    servers=revision;
                    if let Ok(list)=crate::servers::snapshot(&state){
                        send(&mut sender,json!({"type":"servers","servers":list})).await?;
                    }
                }
                let revision=crate::update::all::revision(&state);
                if revision!=updater{
                    updater=revision;
                    let update_state=Arc::clone(&state);
                    if let Ok(summary)=tokio::task::spawn_blocking(move||crate::update::all::summary(&update_state,direct)).await{
                        send(&mut sender,json!({"type":"update","summary":summary})).await?;
                    }
                }
                let revision=crate::sessions::parsers_revision();
                if revision!=parsers{
                    parsers=revision;
                    let parser_state=Arc::clone(&state);
                    if let Ok(list)=tokio::task::spawn_blocking(move||parser_state.sessions.parser_summaries()).await{
                        send(&mut sender,json!({"type":"parsers","parsers":list})).await?;
                    }
                }
                if let Some(seen)=metrics_watch{
                    let revision=crate::metrics::metrics().revision();
                    if revision!=seen{
                        metrics_watch=Some(revision);
                        send(&mut sender,json!({"type":"metrics","report":crate::http::full_metrics(&state)})).await?;
                    }
                }
                if let Some(watch)=logs_watch.as_mut(){
                    let revision=crate::logs::revision();
                    if revision!=watch.seen_rev{
                        let elapsed=watch.last_sent.elapsed();
                        if elapsed>=LOGS_GAP{
                            watch.seen_rev=revision;
                            watch.pending=false;
                            watch.last_sent=tokio::time::Instant::now();
                            if let Some(logs)=crate::logs::global(){
                                let entries=logs.since(Some(watch.after),500);
                                if let Some(last)=entries.last(){
                                    watch.after=last.seq;
                                    send(&mut sender,json!({"type":"logs","entries":entries})).await?;
                                }
                            }
                        }else if !watch.pending{
                            watch.pending=true;
                            logs_flush.as_mut().reset(tokio::time::Instant::now()+(LOGS_GAP-elapsed));
                        }
                    }
                }
                if let Some(seen)=channels_watch{
                    let revision=crate::storage::channels_revision();
                    if revision!=seen{
                        channels_watch=Some(revision);
                        let ch_state=Arc::clone(&state);
                        if let Ok(Ok(list))=tokio::task::spawn_blocking(move||crate::channels::list_views(&ch_state.store)).await{
                            send(&mut sender,json!({"type":"channels","channels":list})).await?;
                        }
                    }
                }
                if let Some(seen)=agent_jobs_watch{
                    let revision=crate::sessions::agent_jobs_revision();
                    if revision!=seen{
                        agent_jobs_watch=Some(revision);
                        send(&mut sender,json!({"type":"agent-jobs","jobs":state.sessions.agent_jobs_snapshot()})).await?;
                    }
                }
                if let Some(watch)=switch_watch.as_mut(){
                    let revision=crate::accounts::http::switches_revision();
                    if revision!=watch.seen_rev{
                        watch.seen_rev=revision;
                        let sw_state=Arc::clone(&state);
                        let (a,o)=(watch.agent.clone(),watch.operation_id.clone());
                        let progress=tokio::task::spawn_blocking(move||crate::accounts::http::switch_progress_value(&sw_state,&a,&o)).await.ok().flatten();
                        match progress{
                            Some(progress)=>{
                                let signature=progress.to_string();
                                if watch.signature.as_deref()!=Some(signature.as_str()){
                                    watch.signature=Some(signature);
                                    send(&mut sender,json!({"type":"account-switch","agent":watch.agent,"operationId":watch.operation_id,"progress":progress})).await?;
                                }
                            }
                            None=>{
                                let (a,o)=(watch.agent.clone(),watch.operation_id.clone());
                                switch_watch=None;
                                send(&mut sender,json!({"type":"account-switch","agent":a,"operationId":o,"missing":true})).await?;
                            }
                        }
                    }
                }
            }
            _=heartbeat.tick()=>{
                resend(&mut sender,&state,&mut catalog).await?;
                push(&mut sender,&state,&mut sent).await?;
                // 若有待處理的今日用量異動已達節流間隔，或跨本地午夜，順便觸發背景重算。
                maybe_refresh_usage_today(&state,&mut usage_today_watch,&mut usage_today_jobs,false);
                if !state.store.credential_exists(token_id){
                    send(&mut sender,json!({"type":"error","code":"unauthorized","message":"访问凭据已被撤销"})).await?;
                    break;
                }
                sender.raw(Message::Ping(Vec::new().into())).await?;
            }
            Some((key,epoch,outcome))=background.next(),if !background.is_empty()=>{
                finish(&mut sender,&state,&mut following,&key,epoch,outcome).await?;
                if dirty.contains(&key){
                    soon(&mut deadline,flush.as_mut(),tokio::time::Instant::now());
                }
            }
        }
    }
    let _ = sender.close().await;
    Ok(())
}

/// 這條連線在看的一份紀錄：讀到哪裡、送過了沒、上次送出的狀態與子代理清單（沒有新內容、
/// 狀態也沒變就不送）。
#[derive(Default)]
struct Followed {
    cursor: Option<u64>,
    delivered_cursor: Option<u64>,
    sent: bool,
    status: Option<u64>,
    agents: Option<String>,
    /// 上次送出的用量統計（不含產生時間）。
    usage: Option<String>,
    /// 上次送出的 git 狀態、倉庫的 .git 目錄（第一次讀時找）、上次讀 git 狀態的時間。
    git: Option<String>,
    git_dir: Option<Option<PathBuf>>,
    ran: Option<tokio::time::Instant>,
    /// 第幾次 follow（同一份重新 follow 時加一）：算好的結果是之前那次的就不要了。
    epoch: u64,
    /// 正在算（同一份同時只算一份，其間的變化等算完再一起算）。
    busy: bool,
}

/// 同一個會話的 git 狀態最多隔這麼久讀一次（要跑好幾個 git 命令），其間的變化併到下一次。
const GIT_GAP: Duration = Duration::from_millis(2000);
const CHAT_GAP: Duration = Duration::from_millis(30);
/// 日誌突發寫入合併批次間隔（避免高頻日誌洗版事件通道）。
const LOGS_GAP: Duration = Duration::from_millis(150);
/// 今日總用量重算最小間隔（無活動不重算，有活動時節流重算）。
const USAGE_TODAY_GAP: Duration = Duration::from_secs(30);

struct LogsWatch {
    after: u64,
    seen_rev: u64,
    pending: bool,
    last_sent: tokio::time::Instant,
}

struct SwitchWatch {
    agent: String,
    operation_id: String,
    seen_rev: u64,
    signature: Option<String>,
}

struct UsageTodayWatch {
    tz: i32,
    signature: Option<String>,
    last_ran: tokio::time::Instant,
    day_bucket: i64,
    dirty: bool,
    busy: bool,
    epoch: u64,
}

type UsageTodayJob = Pin<Box<dyn Future<Output = (u64, i32, anyhow::Result<Value>)> + Send>>;

fn local_day_bucket(at_ms: u64, tz_minutes: i32) -> i64 {
    ((at_ms / 1000) as i64 + i64::from(tz_minutes) * 60).div_euclid(86_400)
}

async fn next_pr_event(
    watches: &mut HashMap<String, crate::git::pr::PrWatch>,
) -> Option<(String, Arc<Value>)> {
    if watches.is_empty() {
        return std::future::pending().await;
    }
    let futs: Vec<_> = watches
        .iter_mut()
        .map(|(id, watch)| {
            let id = id.clone();
            Box::pin(async move { (id, watch.next().await) })
        })
        .collect();
    let ((id, value), _, _) = futures_util::future::select_all(futs).await;
    value.map(|info| (id, info))
}

fn start_usage_today(state: &Arc<AppState>, tz: i32, epoch: u64) -> UsageTodayJob {
    let shared = Arc::clone(state);
    Box::pin(async move {
        let result = tokio::task::spawn_blocking(move || {
            let zone = crate::usage::Zone::Fixed(tz * 60);
            let report = crate::usage::report_in(
                zone,
                &shared.sessions.native.harnesses,
                1,
                crate::storage::now(),
                &shared.usage,
            );
            serde_json::to_value(&report).map_err(anyhow::Error::from)
        })
        .await
        .map_err(anyhow::Error::from)
        .and_then(|inner| inner);
        (epoch, tz, result)
    })
}

fn maybe_refresh_usage_today(
    state: &Arc<AppState>,
    watch: &mut Option<UsageTodayWatch>,
    jobs: &mut FuturesUnordered<UsageTodayJob>,
    mark_dirty: bool,
) {
    let Some(watch) = watch.as_mut() else {
        return;
    };
    if mark_dirty {
        watch.dirty = true;
    }
    let bucket = local_day_bucket(now(), watch.tz);
    let rolled = bucket != watch.day_bucket;
    if watch.busy {
        if rolled {
            watch.dirty = true;
        }
        return;
    }
    if rolled || (watch.dirty && watch.last_ran.elapsed() >= USAGE_TODAY_GAP) {
        watch.dirty = false;
        watch.busy = true;
        jobs.push(start_usage_today(state, watch.tz, watch.epoch));
    }
}

impl Followed {
    fn read_at(&self, key: &str, now: tokio::time::Instant) -> tokio::time::Instant {
        self.ran.map_or(now, |ran| {
            now.max(
                ran + if key.starts_with("g:") || key.starts_with("w:") {
                    GIT_GAP
                } else {
                    CHAT_GAP
                },
            )
        })
    }

    fn delivery_start(&self, start: u64, reset: bool) -> u64 {
        if !reset && self.cursor == Some(start) {
            self.delivered_cursor.unwrap_or(start)
        } else {
            start
        }
    }
}

/// 連線在看的紀錄；連線不論怎麼結束都一起停止盯。
struct Following {
    state: Arc<AppState>,
    keys: HashMap<String, Followed>,
}

impl Drop for Following {
    fn drop(&mut self) {
        for key in self.keys.keys() {
            self.state.follows.unfollow(key);
        }
    }
}

/// `t:<會話>` 是會話的對話（連同子代理清單），`a:<會話>:<子代理>` 是某個子代理的過程，
/// `u:<會話>:<時區>` 是會話的用量統計（花費、token 數），`g:<會話>` 是會話目錄的 git 狀態，
/// `w:<會話>` 是多方案比較頁的 worktree 相對 base 變更。
fn follow_key(value: &Value) -> Option<String> {
    let id = value["id"]
        .as_str()
        .filter(|id| uuid::Uuid::parse_str(id).is_ok())?;
    if value["worktree"] == true {
        return Some(format!("w:{id}"));
    }
    if value["git"] == true {
        return Some(format!("g:{id}"));
    }
    if value["usage"] == true {
        let tz = value["tz"].as_i64().unwrap_or(0).clamp(-14 * 60, 14 * 60);
        return Some(format!("u:{id}:{tz}"));
    }
    match value["agent"].as_str() {
        None => Some(format!("t:{id}")),
        Some(agent) if crate::subagents::valid_id(agent) => Some(format!("a:{id}:{agent}")),
        Some(_) => None,
    }
}

/// 一份紀錄算好的結果：讀檔、跑 git、算用量都在連線的迴圈外做，回到迴圈裡比對、送出（`apply`）。
enum Outcome {
    /// 會話目錄的 git 狀態（讀不到是 None）；`targets` 是 None 時會話沒有工作目錄，要盯的檔案不變。
    Git {
        status: Option<Value>,
        git_dir: Option<Option<PathBuf>>,
        targets: Option<crate::follow::Targets>,
    },
    /// 多方案比較頁的 worktree 相對 base 變更（讀不到是 None）。
    WorktreeChanges {
        changes: Option<Value>,
        git_dir: Option<Option<PathBuf>>,
        targets: Option<crate::follow::Targets>,
    },
    Usage {
        report: Option<Value>,
        targets: crate::follow::Targets,
    },
    Subagent {
        page: Option<crate::transcript::Transcript>,
        targets: crate::follow::Targets,
    },
    Transcript {
        page: Option<crate::transcript::Transcript>,
        line: Option<Value>,
        agents: Value,
        targets: crate::follow::Targets,
    },
}

/// 算一份紀錄的工作：完成時帶回是哪一份、第幾次 follow 時開始算的，以及結果。
type Job = Pin<Box<dyn Future<Output = (String, u64, anyhow::Result<Outcome>)> + Send>>;

fn is_chat(key: &str) -> bool {
    key.starts_with("t:") || key.starts_with("a:")
}

/// 對話與子代理的過程走優先的那一條，git 狀態與用量走另一條。
fn lane<'a>(
    key: &str,
    urgent: &'a mut FuturesUnordered<Job>,
    background: &'a mut FuturesUnordered<Job>,
) -> &'a mut FuturesUnordered<Job> {
    if is_chat(key) {
        urgent
    } else {
        background
    }
}

/// 排下一次讀的時間（比已排的早才提前）。
fn soon(
    deadline: &mut Option<tokio::time::Instant>,
    flush: Pin<&mut tokio::time::Sleep>,
    at: tokio::time::Instant,
) {
    if deadline.is_none_or(|planned| at < planned) {
        *deadline = Some(at);
        flush.reset(at);
    }
}

/// 開始算這份紀錄在游標之後的部分（不等它算完）；標成正在算。
fn start(state: &Arc<AppState>, following: &mut Following, key: &str) -> Option<Job> {
    let followed = following.keys.get_mut(key)?;
    followed.busy = true;
    if is_chat(key) || key.starts_with("g:") || key.starts_with("w:") {
        followed.ran = Some(tokio::time::Instant::now());
    }
    let epoch = followed.epoch;
    let window = followed.cursor.map_or(Window::Tail, Window::After);
    let shared = Arc::clone(state);
    let owned = key.to_string();
    if let Some(id) = key.strip_prefix("w:") {
        let (id, known) = (id.to_string(), followed.git_dir.clone());
        return Some(Box::pin(async move {
            (owned, epoch, worktree_outcome(shared, id, known).await)
        }));
    }
    if let Some(id) = key.strip_prefix("g:") {
        let (id, known) = (id.to_string(), followed.git_dir.clone());
        return Some(Box::pin(async move {
            (owned, epoch, git_outcome(shared, id, known).await)
        }));
    }
    if let Some((id, tz)) = key.strip_prefix("u:").and_then(|rest| rest.split_once(':')) {
        let (id, tz) = (id.to_string(), tz.parse::<i32>().ok());
        return Some(Box::pin(async move {
            (owned, epoch, usage_outcome(shared, id, tz).await)
        }));
    }
    if let Some((id, agent)) = key.strip_prefix("a:").and_then(|rest| rest.split_once(':')) {
        let (id, agent) = (id.to_string(), agent.to_string());
        return Some(Box::pin(async move {
            (
                owned,
                epoch,
                subagent_outcome(shared, id, agent, window).await,
            )
        }));
    }
    let id = key.strip_prefix("t:")?.to_string();
    Some(Box::pin(async move {
        (owned, epoch, transcript_outcome(shared, id, window).await)
    }))
}

/// git 狀態（改動的檔案、分支、領先落後）：CLI 寫了紀錄（多半是改了檔案）或 .git 裡有變化
/// （提交、暫存、切分支）就重讀。倉庫的 .git 目錄只在第一次讀時找。
async fn git_outcome(
    state: Arc<AppState>,
    id: String,
    known: Option<Option<PathBuf>>,
) -> anyhow::Result<Outcome> {
    let dir = tokio::task::spawn_blocking({
        let (state, id) = (Arc::clone(&state), id.clone());
        move || state.sessions.work_dir(&id)
    })
    .await?;
    let Ok(Some(dir)) = dir else {
        return Ok(Outcome::Git {
            status: None,
            git_dir: known,
            targets: None,
        });
    };
    let status = crate::git::status(&dir).await;
    let git_dir = match known {
        Some(found) => found,
        None => crate::git::git_dir(&dir).await,
    };
    let mut targets = tokio::task::spawn_blocking(move || state.sessions.watch_targets(&id, &[]))
        .await?
        .unwrap_or_default();
    if let Some(git_dir) = &git_dir {
        targets.folder(git_dir.clone());
        targets.folder(git_dir.join("refs").join("heads"));
    }
    let status = status
        .ok()
        .map(|status| serde_json::to_value(&status))
        .transpose()?;
    Ok(Outcome::Git {
        status,
        git_dir: Some(git_dir),
        targets: Some(targets),
    })
}

/// worktree 相對 base 的變更：由 inotify 監聽紀錄檔與 .git 目錄觸發重算，取代方案比較頁的 5 秒輪詢。
async fn worktree_outcome(
    state: Arc<AppState>,
    id: String,
    known: Option<Option<PathBuf>>,
) -> anyhow::Result<Outcome> {
    let worktree = tokio::task::spawn_blocking({
        let (state, id) = (Arc::clone(&state), id.clone());
        move || crate::worktree_api::worktree_of(&state, &id)
    })
    .await?;
    let Some(worktree) = worktree else {
        return Ok(Outcome::WorktreeChanges {
            changes: None,
            git_dir: known,
            targets: None,
        });
    };
    let dir = worktree.dir();
    let changes = crate::git::since(&dir, &worktree.base, &worktree.base_commit).await;
    let git_dir = match known {
        Some(found) => found,
        None => crate::git::git_dir(&dir).await,
    };
    let mut targets = tokio::task::spawn_blocking(move || state.sessions.watch_targets(&id, &[]))
        .await?
        .unwrap_or_default();
    if let Some(git_dir) = &git_dir {
        targets.folder(git_dir.clone());
        targets.folder(git_dir.join("refs").join("heads"));
    }
    let changes = changes
        .ok()
        .map(|changes| serde_json::to_value(&changes))
        .transpose()?;
    Ok(Outcome::WorktreeChanges {
        changes,
        git_dir: Some(git_dir),
        targets: Some(targets),
    })
}

/// 用量統計：紀錄（含子代理）一變就重算（只解析新寫入的部分）。
async fn usage_outcome(
    state: Arc<AppState>,
    id: String,
    tz: Option<i32>,
) -> anyhow::Result<Outcome> {
    let (report, targets) = tokio::task::spawn_blocking(move || {
        let report = crate::http::session_report(&state, &id, tz);
        (report, state.sessions.watch_targets(&id, &[]))
    })
    .await?;
    let report = match report {
        Ok(Some(report)) => Some(serde_json::to_value(&report)?),
        _ => None,
    };
    Ok(Outcome::Usage {
        report,
        targets: targets.unwrap_or_default(),
    })
}

async fn subagent_outcome(
    state: Arc<AppState>,
    id: String,
    agent: String,
    window: Window,
) -> anyhow::Result<Outcome> {
    let (page, targets) = tokio::task::spawn_blocking(move || {
        let page = state.sessions.subagent_transcript(&id, &agent, window);
        (page, state.sessions.subagent_targets(&id, &agent))
    })
    .await?;
    Ok(Outcome::Subagent {
        page: page.ok().flatten(),
        targets: targets.unwrap_or_default(),
    })
}

/// 對話在游標之後的部分、statusLine，以及子代理清單；要盯的檔案跟著清單（Codex 還在跑的子代理
/// 各有一份 rollout）。
async fn transcript_outcome(
    state: Arc<AppState>,
    id: String,
    window: Window,
) -> anyhow::Result<Outcome> {
    let (page, line, agents, targets) = tokio::task::spawn_blocking(move || {
        let page = state.sessions.transcript(&id, window);
        let line = state.sessions.statusline(&id);
        if let Some(agent) = state.sessions.agent_of(&id) {
            if let Some(cli) = crate::agents::defs::Kind::of(&agent).cli() {
                let latest = page
                    .as_ref()
                    .ok()
                    .and_then(|opt| opt.as_ref())
                    .and_then(|p| {
                        p.events
                            .iter()
                            .rev()
                            .find_map(|event| match event {
                                crate::transcript::Event::Status(status) => Some(status),
                                _ => None,
                            })
                            .or(p.defaults.as_ref())
                    });
                if let Some(observed) = cli.observed_model(latest, line.as_ref()) {
                    crate::models::record_observed(&state.store, &agent, &observed);
                    cli.remember_models(std::slice::from_ref(&observed));
                }
            }
        }
        let agents = state.sessions.subagents(&id).unwrap_or_default();
        let targets = state.sessions.watch_targets(&id, &agents);
        (page, line, agents, targets)
    })
    .await?;
    Ok(Outcome::Transcript {
        page: page.ok().flatten(),
        line,
        agents: serde_json::to_value(&agents)?,
        targets: targets.unwrap_or_default(),
    })
}

/// 算好了：已經不看這份、或之後又重新 follow 了（游標換了），這個結果就不要了（也不再替它盯檔案）。
/// 算的時候出錯就略過這一次，下一次變化再算。
async fn finish(
    sender: &mut Sender,
    state: &Arc<AppState>,
    following: &mut Following,
    key: &str,
    epoch: u64,
    outcome: anyhow::Result<Outcome>,
) -> anyhow::Result<()> {
    let Some(followed) = following.keys.get_mut(key) else {
        return Ok(());
    };
    if followed.epoch != epoch {
        return Ok(());
    }
    followed.busy = false;
    let Ok(outcome) = outcome else {
        return Ok(());
    };
    apply(sender, state, followed, key, outcome).await
}

/// 跟上次送出的比：有新內容、狀態變了才送；順便更新要盯的檔案（換了對話、子代理開始或結束）。
async fn apply(
    sender: &mut Sender,
    state: &Arc<AppState>,
    followed: &mut Followed,
    key: &str,
    outcome: Outcome,
) -> anyhow::Result<()> {
    match outcome {
        Outcome::Git {
            status,
            git_dir,
            targets,
        } => {
            followed.git_dir = git_dir;
            if let Some(targets) = targets {
                state.follows.retarget(key, targets);
            }
            let Some(value) = status else { return Ok(()) };
            let signature = value.to_string();
            if followed.git.as_deref() != Some(signature.as_str()) {
                let id = &key[2..];
                send(sender, json!({"type":"git","id":id,"status":value})).await?;
                followed.git = Some(signature);
            }
        }
        Outcome::WorktreeChanges {
            changes,
            git_dir,
            targets,
        } => {
            followed.git_dir = git_dir;
            if let Some(targets) = targets {
                state.follows.retarget(key, targets);
            }
            let Some(value) = changes else {
                return Ok(());
            };
            let signature = value.to_string();
            if followed.git.as_deref() != Some(signature.as_str()) {
                let id = &key[2..];
                send(
                    sender,
                    json!({"type":"worktree-changes","id":id,"changes":value}),
                )
                .await?;
                followed.git = Some(signature);
            }
        }
        Outcome::Usage { report, targets } => {
            state.follows.retarget(key, targets);
            let Some(mut value) = report else {
                return Ok(());
            };
            let Some((id, _)) = key[2..].split_once(':') else {
                return Ok(());
            };
            // 指紋不含產生時間（拿出來算完再放回去，不必複製整份）。
            let generated = value
                .as_object_mut()
                .and_then(|fields| fields.remove("generatedAt"));
            let signature = value.to_string();
            if let Some(at) = generated {
                value["generatedAt"] = at;
            }
            if followed.usage.as_deref() != Some(signature.as_str()) {
                send(sender, json!({"type":"usage","id":id,"report":value})).await?;
                followed.usage = Some(signature);
            }
        }
        Outcome::Subagent { page, targets } => {
            state.follows.retarget(key, targets);
            let Some(mut page) = page else { return Ok(()) };
            let Some((id, agent)) = key[2..].split_once(':') else {
                return Ok(());
            };
            if !followed.sent || page.reset || !page.events.is_empty() {
                page.start = followed.delivery_start(page.start, page.reset);
                send(
                    sender,
                    json!({"type":"subagent-transcript","id":id,"agent":agent,"page":page}),
                )
                .await?;
                followed.delivered_cursor = Some(page.cursor);
            }
            followed.sent = true;
            followed.cursor = Some(page.cursor);
        }
        Outcome::Transcript {
            page,
            line,
            agents,
            targets,
        } => {
            let id = &key[2..];
            if let Some(mut page) = page {
                page.start = followed.delivery_start(page.start, page.reset);
                // 狀態（忙閒、statusLine、綁定）的指紋只看狀態欄位：事件先拿出來，確定要送才放進去，
                // 不必為了算指紋把整份事件轉成 JSON 再複製一份。
                let events = std::mem::take(&mut page.events);
                let mut value = serde_json::to_value(&page)?;
                if let Some(line) = line {
                    value["statusLine"] = line;
                }
                let status = fingerprint(&value);
                if !followed.sent
                    || page.reset
                    || !events.is_empty()
                    || followed.status != Some(status)
                {
                    // 跟著寫入推送的（不是第一次載入）：量從紀錄寫入到送出花了多久。
                    let live = followed.sent && !page.reset && !events.is_empty();
                    value["events"] = serde_json::to_value(&events)?;
                    send(sender, json!({"type":"transcript","id":id,"page":value})).await?;
                    followed.delivered_cursor = page.available.then_some(page.cursor);
                    if let Some(written) = page.written_at.filter(|_| live) {
                        let spent = crate::storage::now().saturating_sub(written);
                        crate::metrics::metrics().push_latency(spent as f64);
                    }
                }
                followed.sent = true;
                followed.status = Some(status);
                followed.cursor = page.available.then_some(page.cursor);
            }
            state.follows.retarget(key, targets);
            let list = agents.to_string();
            if followed.agents.as_deref() != Some(list.as_str()) {
                send(
                    sender,
                    json!({"type":"subagents","id":id,"subagents":agents}),
                )
                .await?;
                followed.agents = Some(list);
            }
        }
    }
    Ok(())
}

/// 對話頁的狀態指紋：位置（start、cursor、size、more、reset）與事件以外的欄位。
fn fingerprint(value: &Value) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    for (name, field) in value.as_object().into_iter().flatten() {
        if matches!(
            name.as_str(),
            "events" | "start" | "cursor" | "size" | "more" | "reset"
        ) {
            continue;
        }
        name.hash(&mut hasher);
        field.to_string().hash(&mut hasher);
    }
    hasher.finish()
}
