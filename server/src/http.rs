pub mod nearby;
mod nearby_io;
mod nearby_upload;
use crate::{
    agents::Agent,
    browse::{Listing, Suggest},
    commands::Command,
    queue::{CliState, Queued},
    sessions::{BatchAction, BatchOutcome, Launch, Runtime},
    storage::{now, Credential, Project},
    transcript::{Outline, Transcript, Window},
    AppState,
};
use axum::{
    extract::{rejection::QueryRejection, DefaultBodyLimit, Path, Query, State},
    http::{header, HeaderMap, HeaderValue, Method, StatusCode},
    middleware,
    response::{IntoResponse, Response},
    routing::{any, delete, get, patch, post, put},
    Extension, Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::HashMap, path::PathBuf, sync::Arc};
use tower_http::{
    compression::{
        predicate::{Predicate, SizeAbove},
        CompressionLayer, CompressionLevel,
    },
    cors::{AllowOrigin, CorsLayer},
    services::ServeDir,
};

#[derive(Debug)]
pub struct ApiError(pub StatusCode, pub String);
impl ApiError {
    pub fn bad(error: impl std::fmt::Display) -> Self {
        Self(StatusCode::BAD_REQUEST, error.to_string())
    }
}
impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut response = (self.0, Json(json!({"error":self.1.clone()}))).into_response();
        // 伺服器這邊出的錯：把原因交給 log_failures 記進日誌（它知道是哪個請求）。
        if self.0.is_server_error() {
            response.extensions_mut().insert(ErrorText(self.1));
        }
        response
    }
}

/// 回應帶著的錯誤原因（見 `log_failures`）。
#[derive(Clone)]
struct ErrorText(String);

/// API 回了伺服器錯誤（5xx）就記進日誌（設定的「日志」頁）：哪個請求、原因。
async fn log_failures(request: axum::extract::Request, next: middleware::Next) -> Response {
    let method = request.method().clone();
    let path = request.uri().path().to_string();
    let response = next.run(request).await;
    // 轉自其他伺服器的不記：那台自己記著，連不上、登入失效寫在設定的「服务器」裡（見 servers.rs）。
    let relayed = response
        .extensions()
        .get::<crate::servers::Relayed>()
        .is_some();
    if response.status().is_server_error() && !relayed {
        let reason = response
            .extensions()
            .get::<ErrorText>()
            .map_or(String::new(), |text| format!("：{}", text.0));
        crate::log_warn!(
            "请求出错 {method} {path}（{}）{reason}",
            response.status().as_u16()
        );
    }
    response
}
pub(crate) type ApiResult<T> = Result<T, ApiError>;

/// 共用接口與舊測試工具的靜態檔案入口；未指定舊靜態目錄時走動態 `HostedWeb`。
pub fn router(state: Arc<AppState>, static_dir: Option<PathBuf>) -> Router {
    let site = match static_dir {
        Some(dir) => Some(Site::Web(dir)),
        None => Some(Site::Hosted),
    };
    build(state, site)
}

/// 動態網頁端工作區：主要網址與保留的第二個網址共用同一套接口、動態網頁端及後備字型。
pub fn hosted_router(state: Arc<AppState>) -> Router {
    build(state, Some(Site::Hosted))
}

/// Flutter 工作區相容建構子：將指定目錄掛入 `HostedWeb` 並共用動態網頁端路由。
pub fn app_router(
    state: Arc<AppState>,
    app_dir: PathBuf,
    fonts: Arc<crate::app_site::Fonts>,
) -> Router {
    state.hosted_web.set_font_upstream(fonts.upstream());
    state.hosted_web.mount_explicit(app_dir);
    build(state, Some(Site::Hosted))
}

/// 接口以外，那個連接埠給的頁面。
enum Site {
    /// 舊靜態入口（`--static-dir`）與測試工具。
    Web(PathBuf),
    /// 執行期可熱切換的動態網頁端（`HostedWeb`）。
    Hosted,
}

fn build(state: Arc<AppState>, site: Option<Site>) -> Router {
    build_with_guidance(state, site, crate::discovery::admin::PREVIEW)
}

/// 一般 library 可組裝管理路由，發行執行檔仍由 preview feature 控制。
pub fn guidance_router(state: Arc<AppState>) -> Router {
    build_with_guidance(state, Some(Site::Hosted), true)
}

#[derive(Clone, Copy)]
struct GuidanceMounted(bool);

fn build_with_guidance(state: Arc<AppState>, site: Option<Site>, guidance: bool) -> Router {
    state.bind();
    let protected = Router::new()
        .route(
            "/info",
            get(info).layer(Extension(GuidanceMounted(guidance))),
        )
        .route("/system/update", get(update_status))
        .route("/system/update/summary", get(update_summary))
        .route(
            "/system/update/client-download",
            get(update_client_download),
        )
        .route("/system/update/check", post(update_check))
        .route("/system/update/download", post(update_download))
        .route("/system/update/apply", post(update_apply))
        .route("/system/update/rollback", post(update_rollback))
        .route("/system/update/all", post(update_all))
        .route("/system/update/all/cancel", post(update_all_cancel))
        .route("/system/update/channel", put(update_channel))
        .route("/system/update/dev", put(update_dev))
        .route(
            "/system/hosted-web/lease",
            get(crate::app_site::hosted_web_lease),
        )
        .route("/system/web-update", get(web_update_status))
        .route("/system/web-update/check", post(web_update_check))
        .route("/system/web-update/channel", put(web_update_channel))
        .route("/system/web-update/dev", put(web_update_dev))
        .route("/system/web-update/fetch", post(web_update_fetch))
        .route("/system/web-update/apply", post(web_update_apply))
        .route("/system/web-update/rollback", post(web_update_rollback))
        .route(
            "/system/service/impact",
            get(crate::update::lifecycle::impact),
        )
        .route("/system/service/stop", post(crate::update::lifecycle::stop))
        .route(
            "/system/service/uninstall",
            post(crate::update::lifecycle::uninstall),
        )
        .route("/system/service/restart", post(restart_service))
        .route(
            "/system/relay-admin",
            get(get_relay_admin).put(put_relay_admin),
        )
        .route("/system/identity", put(crate::identity::update))
        .route("/system/resources", get(resources_report))
        .route(
            "/system/memory-guard",
            get(crate::memory_guard::api::get).patch(crate::memory_guard::api::patch),
        )
        .route(
            "/sessions/{id}/memory-guard",
            get(crate::memory_guard::api::for_session),
        )
        // 成員會話的記憶體上限（執行內核層級、所有團隊共用）。
        .route(
            "/system/member-limits",
            get(crate::teams::member_limits::get).put(crate::teams::member_limits::put),
        )
        .route("/system/processes/{pid}/terminate", post(process_terminate))
        .route("/agents", post(add_agent))
        .route("/agents/presets", get(agent_presets))
        .route(
            "/agents/{id}",
            put(set_agent).patch(edit_agent).delete(remove_agent),
        )
        .route("/agents/{id}/effort", put(set_agent_effort))
        .route("/agents/{id}/no-tui", put(set_agent_no_tui))
        .route("/agents/{id}/task-tools", put(set_agent_task_tools))
        .route("/ui-cards/agents", get(ui_card_agents))
        .route("/ui-cards/agents/{id}", put(set_ui_card_agent))
        .route("/agents/{id}/hooks", get(agent_hooks))
        .route("/agents/{id}/hooks/{hook}", put(set_agent_hook))
        .route(
            "/agents/{id}/launch",
            get(agent_launch).put(set_agent_launch),
        )
        .route("/sessions/{id}/context-window", put(session_context_window))
        .route("/agents/{id}/reconnect", post(reconnect_agent))
        .route("/agents/{id}/status", get(agent_status))
        .route(
            "/agents/{id}/auto-mode",
            get(auto_mode_status).post(enable_auto_mode),
        )
        .route("/parsers", get(parser_summaries))
        .route("/agents/{id}/parser", get(parser_info))
        .route("/agents/{id}/parser/check", post(parser_check))
        .route("/agents/{id}/parser/verify", post(parser_verify))
        .route("/agents/{id}/parser/reset", post(parser_reset))
        .route("/agents/{id}/release", get(agent_release))
        .route("/agents/{id}/current", get(agent_current))
        .route("/agents/{id}/files", get(agent_files))
        .route("/sessions/{id}/settings", get(session_settings))
        .route(
            "/sessions/{id}/settings/{file}",
            get(session_file).put(save_session_file),
        )
        .route(
            "/agents/{id}/files/{file}",
            get(agent_file).put(save_agent_file),
        )
        .route("/agents/{id}/update", post(update_agent))
        .route(
            "/agents/{id}/install",
            get(install_plan).post(start_install),
        )
        .route("/agents/detect", post(detect_agents))
        .route("/agents/programs", post(agent_programs))
        .route("/system/node", post(install_node))
        .route("/agents/{id}/profiles/{profile}/test", post(test_profile))
        .route("/agents/{id}/test", post(test_draft))
        .route("/agents/{id}/profiles", post(add_profile))
        .route(
            "/agents/{id}/profiles/{profile}",
            get(agent_profile)
                .put(update_profile)
                .delete(delete_profile),
        )
        .route(
            "/agents/{id}/profiles/{profile}/default",
            put(set_default_profile),
        )
        .route("/agents/{id}/profiles/{profile}/apply", post(apply_profile))
        .route("/agents/{id}/models", get(agent_models))
        .route("/agents/{id}/models/refresh", post(refresh_agent_models))
        .route("/agents/{id}/models/custom", put(put_agent_custom_models))
        .route(
            "/agents/{id}/models/cache",
            delete(clear_agent_models_cache),
        )
        .route("/agents/{id}/resets", get(crate::resets::read))
        .route("/agents/{id}/resets/use", post(crate::resets::use_one))
        .route(
            "/agents/{id}/cpa",
            get(crate::cpa::get_config)
                .put(crate::cpa::put_config)
                .delete(crate::cpa::delete_config),
        )
        .route("/agents/{id}/cpa/test", post(crate::cpa::test_config))
        .route("/agents/{id}/cpa/quota", get(crate::cpa::get_quota))
        .route(
            "/agents/{id}/cpa/resets",
            get(crate::cpa::get_account_resets),
        )
        .route(
            "/agents/{id}/cpa/resets/use",
            post(crate::cpa::use_account_reset),
        )
        .route("/fs/list", get(fs_list))
        .route("/fs/suggest", get(fs_suggest))
        .route("/browse/mkdir", post(browse_mkdir))
        .route(
            "/automations",
            get(crate::automations::list).post(crate::automations::add),
        )
        .route(
            "/automations/{id}",
            patch(crate::automations::edit).delete(crate::automations::remove),
        )
        .route("/automations/{id}/run", post(crate::automations::run_now))
        .route("/projects", get(projects).post(add_project))
        .route(
            "/projects/{id}",
            patch(rename_project).delete(remove_project),
        )
        .route("/sessions", get(sessions).post(launch))
        .route("/sessions/batch", post(batch_sessions))
        .route(
            "/sessions/{id}",
            get(session).patch(rename_session).delete(delete_session),
        )
        .route("/sessions/{id}/terminate", post(terminate))
        .route(
            "/sessions/{id}/reconnect",
            post(reconnect_session).delete(cancel_reconnect),
        )
        .route("/sessions/{id}/profile", post(switch_profile))
        .merge(crate::teams::router())
        .merge(crate::sessions::directory::router())
        .merge(crate::agents::file_edit::router())
        .merge(crate::accounts::http::router())
        .route("/sessions/{id}/discard", post(discard_session))
        .route("/sessions/{id}/pin", put(pin_session).delete(unpin_session))
        .route(
            "/sessions/{id}/hidden",
            put(hide_session).delete(unhide_session),
        )
        .route(
            "/sessions/{id}/seen",
            post(seen_session).delete(unseen_session),
        )
        .route("/sessions/{id}/approvals/{approval}", post(approve))
        .route("/sessions/{id}/screen/input", post(screen_input))
        .route("/sessions/{id}/trust", post(trust_folder))
        .route("/sessions/{id}/trust-hooks", post(trust_hooks))
        .route("/sessions/{id}/ports", get(session_ports))
        .route("/ports/{port}/open", post(open_port))
        .route("/sessions/{id}/transcript", get(transcript))
        .route("/sessions/{id}/transcript/image", get(transcript_image))
        .route(
            "/sessions/{id}/subagents/{agent}/transcript/image",
            get(transcript_image),
        )
        .route(
            "/sessions/{id}/subagents/{agent}/locate",
            post(subagent_locate),
        )
        .route("/sessions/{id}/transcript/prompts", get(transcript_outline))
        .route("/sessions/{id}/search", get(session_search))
        .route("/sessions/{id}/subagents", get(subagents))
        .route(
            "/sessions/{id}/subagents/{agent}/transcript",
            get(subagent_transcript),
        )
        .route("/sessions/{id}/usage", get(session_usage))
        // 右側欄「终端」分頁的附屬終端（見 `shells`）。
        .route(
            "/sessions/{id}/shells",
            get(crate::shells::list).post(crate::shells::open),
        )
        .route(
            "/sessions/{id}/shells/{shell}/run",
            post(crate::shells::run),
        )
        .route("/sessions/{id}/foreground", get(crate::shells::foreground))
        .route("/sessions/{id}/queue", post(queue_add))
        .route(
            "/sessions/{id}/queue/{item}",
            put(queue_edit).delete(queue_remove),
        )
        .route("/sessions/{id}/queue/{item}/send", post(queue_send))
        .route("/sessions/{id}/queue/{item}/retry", post(queue_retry))
        .route("/sessions/{id}/brief", post(start_brief))
        .route("/sessions/{id}/goal", put(set_goal).delete(clear_goal))
        .route(
            "/sessions/{id}/goal/conditions/{condition}",
            put(check_condition),
        )
        .route(
            "/sessions/{id}/uploads",
            post(upload).layer(DefaultBodyLimit::max(crate::uploads::LIMIT)),
        )
        .route(
            "/sessions/{id}/preview",
            post(crate::preview::create::<AppState>),
        )
        .route(
            "/sessions/{id}/locate",
            post(crate::preview::resolve::<AppState>),
        )
        .route(
            "/sessions/{id}/file",
            get(file_open)
                .put(file_save)
                .layer(DefaultBodyLimit::max(3 * crate::edit::MAX_BYTES as usize)),
        )
        .route(
            "/sessions/{id}/secret-env",
            get(crate::secret_env::http_query).post(crate::secret_env::http_write),
        )
        .route("/history", get(history))
        .route("/usage", get(usage_report))
        .route(
            "/prices",
            get(prices).patch(prices_update).delete(prices_reset),
        )
        .route("/prices/sync", post(prices_sync))
        .route(
            "/models/manifest",
            get(models_manifest_status).patch(models_manifest_update),
        )
        .route("/models/manifest/sync", post(models_manifest_sync))
        .route("/quota", get(quota_report))
        .route("/metrics", get(metrics_report))
        .route("/metrics/render", post(metrics_render))
        .route("/diagnostics", post(page_diagnostics))
        .route("/logs", get(crate::logs::list).post(crate::logs::add))
        .route("/search", get(search))
        .route("/projects/{id}/commands", get(commands))
        .route("/projects/{id}/files", get(project_files))
        .route("/projects/{id}/git", get(git_status))
        .route("/projects/{id}/git/branch", get(git_branch))
        .route("/projects/{id}/git/diff", get(git_diff))
        // 以會話為單位的 git（狀態、分支、提交圖與寫入操作），見 git::routes。
        .merge(crate::git::routes::router())
        // 裝置與訪問凭据（token）：這次請求用的憑據、已登入的裝置、建立／改名／撤銷 token。
        .route("/credential", get(credential))
        .route("/plugins", get(plugins))
        .route("/plugins/{id}", patch(set_plugin).delete(uninstall_plugin))
        .route("/plugins/{id}/install", post(install_plugin))
        .route("/themes", get(themes))
        .route("/themes/{id}", patch(set_theme).delete(uninstall_theme))
        .route("/themes/{id}/install", post(install_theme))
        .route(
            "/plugins/{id}/settings",
            get(plugin_settings)
                .put(save_plugin_settings)
                .layer(DefaultBodyLimit::max(
                    crate::plugins::SETTINGS_LIMIT + 64 * 1024,
                )),
        )
        .route("/devices", get(devices).post(create_device))
        .route("/pairings", post(open_pairing))
        .route("/pairings/{id}", get(pairing_status).delete(cancel_pairing))
        .route("/pairings/{id}/approve", post(approve_pairing))
        .route("/pairings/{id}/reject", post(reject_pairing))
        .route("/devices/{id}", patch(rename_device).delete(revoke_device))
        .route("/tokens", get(tokens).post(create_token))
        .route("/tokens/{id}", patch(rename_token).delete(revoke))
        .route("/tokens/{id}/secret", get(token_secret))
        .route("/tokens/{id}/rotate", post(rotate_token))
        .route("/tokens/{id}/expiry", put(token_expiry))
        // 系統推送：公鑰、這台裝置的訂閱（收件地址放在內容裡，不放網址）、測試通知。
        .route("/push/key", get(crate::push::key))
        .route(
            "/push/subscriptions",
            post(crate::push::subscribe).delete(crate::push::unsubscribe),
        )
        .route("/push/test", post(crate::push::test))
        .route("/push/stream", get(crate::push::stream))
        // 通知渠道（Bark、Webhook，見 channels.rs）：列出、新增、修改（含啟用與停用）、刪除、發送測試通知。
        .route(
            "/push/channels",
            get(crate::channels::list).post(crate::channels::create),
        )
        .route(
            "/push/channels/{id}",
            patch(crate::channels::update).delete(crate::channels::remove),
        )
        .route("/push/channels/{id}/test", post(crate::channels::test))
        // 每個會話一個 git worktree：分支、狀態、合併回 base、從 base 同步、刪除。
        .merge(crate::worktree_api::routes())
        // 核心池的共享管理接口（預設開啟，TAP_CODE_POOL=0 時關閉）。
        .merge(crate::pool::http::routes())
        // 連到其他伺服器（設定的「服务器」，見 servers.rs）。
        .route(
            "/servers",
            get(crate::servers::index).post(crate::servers::add),
        )
        .route(
            "/servers/tailscale-peers",
            get(crate::servers::tailscale_peers),
        )
        .route(
            "/servers/{id}",
            get(crate::servers::show)
                .patch(crate::servers::rename)
                .delete(crate::servers::remove),
        )
        .route("/servers/{id}/reconnect", post(crate::servers::reconnect))
        .route("/servers/{id}/connection", put(crate::servers::connection))
        .route("/servers/{id}/pairing", delete(crate::servers::cancel));
    let protected = if guidance {
        protected.merge(crate::discovery::admin::routes())
    } else {
        protected
    };
    let protected = protected
        .route_layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            crate::auth::guard,
        ))
        .route_layer(middleware::from_fn(crate::discovery::admin::classify));
    let api = protected
        .route("/sessions/{id}/stream", get(crate::stream::upgrade))
        .route("/events", get(crate::events::upgrade))
        // 主題的樣式檔、字體與圖檔：@font-face、background-image 由瀏覽器自己載入，帶不了登入資訊；
        // 主題本來就是公開的外觀資料，只提供驗證過的種類（見 themes.rs）。
        .route("/themes/{id}/files/{*path}", get(theme_file))
        .route("/plugins/{id}/files/{*path}", get(plugin_file))
        // Tap-Code 圖示（192×192 PNG）：給 Bark 等推播服務下載顯示，不含敏感資料、無需登入。
        .route("/icon.png", get(app_icon))
        // 掃碼登入：手機還沒有憑據，認領、領取憑據不經過驗證（配對碼本身限時、一次性，見 pairing.rs）。
        .route("/pair/claim", post(claim_pairing))
        .route("/pair/collect", post(collect_pairing))
        // 預覽連結本身就是一次性的憑據（<img>/<iframe> 無法帶 token），放在驗證之外。
        .merge(crate::preview::router::<AppState>())
        // 轉到其他伺服器：自己驗證本機的憑據（WebSocket 照第一則訊息，預覽連結本身就是憑據），
        // 內容照原樣串流，大小跟上傳的上限一樣（見 servers.rs）。
        .route(
            "/servers/{id}/api/{*path}",
            any(crate::servers::forward)
                .layer(tower_http::limit::RequestBodyLimitLayer::new(
                    crate::uploads::LIMIT + 1024 * 1024,
                ))
                .layer(middleware::from_fn_with_state(
                    Arc::clone(&state),
                    crate::servers::filter_management_relay,
                )),
        )
        .layer(middleware::from_fn(log_failures));
    let origin_state = Arc::clone(&state);
    let cors = CorsLayer::new()
        .allow_origin(AllowOrigin::predicate(move |origin, request| {
            crate::auth::browser_origin_allowed(&origin_state, origin, &request.headers)
        }))
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PUT,
            Method::PATCH,
            Method::DELETE,
        ])
        .allow_headers([header::AUTHORIZATION, header::CONTENT_TYPE]);
    let app = Router::new()
        .nest("/api/v1", api)
        // pid 讓部署腳本確認回應的是自己這個服務的程序（同一連接埠可能是另一個實例在回應）。
        .route(
            "/healthz",
            get(|| async { Json(json!({"ok":true,"pid":std::process::id()})) }),
        );
    let hosted_cache_state =
        matches!(site, Some(Site::Hosted)).then(|| Arc::clone(&state.hosted_web));
    let app = match site {
        Some(Site::Web(directory)) => app.fallback_service(ServeDir::new(directory)),
        // 動態掛載網頁端：不跨 `.await` 持鎖讀取目前資源包；未掛載時對 GET/HEAD 回 503 提示頁。
        Some(Site::Hosted) => app
            .route(
                "/fonts/{*path}",
                get(crate::app_site::hosted_font).with_state(Arc::clone(&state.hosted_web)),
            )
            .fallback(crate::app_site::hosted_fallback),
        None => app,
    };
    let app = app.layer(DefaultBodyLimit::max(64 * 1024)).layer(cors);
    let app = if let Some(hosted) = hosted_cache_state {
        app.layer(middleware::from_fn_with_state(
            hosted,
            crate::app_site::hosted_cache,
        ))
    } else {
        app.layer(middleware::from_fn(static_cache))
    };
    // 獨立服務管理器已退役：在快取中介層與靜態目錄之前依解碼並正規化後的路徑攔截 /manage 與 /api/frontend，
    // 明確回 410 Gone 與 no-store（放在 devproxy 內層，不干擾開發伺服器預覽的主機流量）。
    let app = app.layer(middleware::from_fn(crate::app_site::reject_retired_manager));
    app
        // 對話紀錄、歷史這類 JSON 與文字的回應壓縮後再送（終端與事件的 WebSocket 另外用 deflate）。
        // 等級取快的：動態內容每次都要壓，壓得再小一點不值得多花的 CPU。正式部署前面的 Traefik 沒有
        // 壓縮，靜態檔由前面的 Nginx 自己壓，不會壓兩次。
        .layer(
            CompressionLayer::new()
                .br(true)
                .gzip(true)
                .quality(CompressionLevel::Precise(4))
                .compress_when(Compressible),
        )
        // 最外層：開發伺服器預覽的主機名稱整個轉走（見 devproxy.rs），不經過上面那些。
        .layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            crate::devproxy::route,
        ))
        .with_state(state)
}

/// 會話開起來的開發伺服器（程序樹裡正在聽的連接埠）。
async fn session_ports(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()))?;
    let Some(pid) = runtime.pid else {
        return Ok(Json(json!({ "ports": [] })));
    };
    let ports = tokio::task::spawn_blocking(move || crate::devproxy::ports(pid))
        .await
        .unwrap_or_default();
    Ok(Json(json!({ "ports": ports })))
}

#[derive(Deserialize)]
struct OpenPort {
    #[serde(default)]
    path: Option<String>,
    /// 這個預覽開標注（預覽頁會載入標注腳本，見 devproxy.rs）。
    #[serde(default)]
    bridge: bool,
    /// 回到這個連接埠最後打開的那一頁（沒有的話用 path）。
    #[serde(default)]
    resume: bool,
}

/// 打開某個連接埠的預覽：換一張一次性的票，傳回帶著票的預覽網址（見 devproxy.rs）。
async fn open_port(
    State(state): State<Arc<AppState>>,
    Path(port): Path<u16>,
    headers: HeaderMap,
    Json(body): Json<OpenPort>,
) -> ApiResult<Json<Value>> {
    if port < 1024 {
        return Err(ApiError::bad("只能预览 1024 以上的端口"));
    }
    // Tap-Code 自己不開（會繞回自己）；其他本機的連接埠由 Tap-Code 替你去連，只能在 Tap-Code 的
    // 頁面裡看（見 devproxy.rs 的 embedded）。
    if crate::devproxy::own_port(&state, port) {
        return Err(ApiError::bad("这是 Tap-Code 自己的端口，不能预览"));
    }
    // resume：回到這個連接埠最後打開的那一頁（開標注要重新載入時用）。
    let path = match body
        .resume
        .then(|| state.devproxy.last_page(port))
        .flatten()
    {
        Some(path) => path,
        None => body.path.unwrap_or_else(|| "/".into()),
    };
    let url = state
        .devproxy
        .open(&headers, port, &path, body.bridge)
        .ok_or_else(|| ApiError::bad("这个网址不能开预览"))?;
    Ok(Json(json!({ "url": url, "path": path })))
}

/// Tap-Code 自己的 PNG 圖示（192×192，編譯期內嵌），供 Bark 推播與外部通知顯示，不依賴前端靜態目錄。
async fn app_icon() -> impl IntoResponse {
    const ICON: &[u8] = include_bytes!("../../app/web/icons/icon-192.png");
    (
        [
            (header::CONTENT_TYPE, "image/png"),
            (header::CACHE_CONTROL, "public, max-age=604800"),
        ],
        ICON,
    )
}

/// 值得壓縮的回應：JSON、文字（HTML、JS、CSS、SVG…）與 Wasm，而且超過 1KB。Wasm 是網頁版最大的檔，桌面用戶端
/// 附帶的網頁版只有原檔，不壓就整份送出。圖片、字型、影音這些本來就壓縮過的不壓（壓了也不會變小，還多花 CPU）；
/// 只送一部分內容的（Range）不壓；WebSocket 升級沒有內容型別，不碰。
#[derive(Clone, Copy)]
pub(crate) struct Compressible;

impl Predicate for Compressible {
    fn should_compress<B>(&self, response: &axum::http::Response<B>) -> bool
    where
        B: axum::body::HttpBody,
    {
        if response.status() == StatusCode::PARTIAL_CONTENT
            || response.headers().contains_key(header::CONTENT_RANGE)
        {
            return false;
        }
        let text = response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .map(|value| {
                value
                    .split(';')
                    .next()
                    .unwrap_or_default()
                    .trim()
                    .to_ascii_lowercase()
            })
            .is_some_and(|kind| {
                (kind.starts_with("text/") && kind != "text/event-stream")
                    || matches!(
                        kind.as_str(),
                        "application/json"
                            | "application/javascript"
                            | "application/manifest+json"
                            | "application/wasm"
                            | "application/xml"
                            | "image/svg+xml"
                    )
            });
        text && SizeAbove::new(1024).should_compress(response)
    }
}

/// 內建的靜態檔案（`--static-dir`）：Vite 打包的 `/assets/` 檔名帶雜湊、內容不會變，瀏覽器快取一年
/// 不必再問；入口 HTML 與其他檔案（sw.js、version.json、manifest、圖示）每次都給完整的內容。API 不碰；
/// 已經有快取設定的（預覽頁）不改。
///
/// 後面那些不照修改時間回 304：ServeDir 只比修改時間，回到上一版時那一版的 index.html 比瀏覽器存著的舊，
/// 回 304 的話頁面一直是新版的那份（會話欄一直寫「已部署新版本」，重新載入也換不回去）。這些檔案都很小。
async fn static_cache(mut request: axum::extract::Request, next: middleware::Next) -> Response {
    let path = request.uri().path();
    let policy = if path == "/api" || path.starts_with("/api/") || path == "/healthz" {
        None
    } else if path.starts_with("/assets/") {
        Some("public, max-age=31536000, immutable")
    } else {
        request.headers_mut().remove(header::IF_MODIFIED_SINCE);
        Some("no-cache")
    };
    let mut response = next.run(request).await;
    if let Some(policy) = policy {
        if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
            response
                .headers_mut()
                .entry(header::CACHE_CONTROL)
                .or_insert(header::HeaderValue::from_static(policy));
        }
    }
    response
}

/// 組裝 `/api/v1/info` 的 `capabilities` 物件（分開建以避免單一 `json!` 超過巨集展開層數上限）。
fn info_capabilities(guidance: bool) -> Value {
    let mut capabilities = json!({"terminal":true,"transcript":true,"history":true,"commands":true,"agentPaths":true,"agentEffort":true,"agentLaunch":true,"agentAdd":true,"agentProfiles":true,"profileApply":true,"agentChecks":true,"agentRelease":true,"agentCurrent":true,"agentFiles":true,"agentInstall":true,"agentPrograms":true,"prices":true,"sessionSettings":true,"browse":true,"signals":true,"takeover":true,"manage":true,"sizes":true,"statusLine":true,"preview":true,"usage":true,"sessionUsage":true,"batch":true,"devices":true,"pairing":true,"plugins":true,"subagents":true,"projectEdit":true,"automations":true});
    capabilities["connectionGuidance"] = Value::Bool(guidance);
    capabilities["browseCreate"] = Value::Bool(true);
    // 對話紀錄往前讀時可以帶 `own=`（至少讀到幾則你自己打的訊息）。
    capabilities["transcriptOwnPrompts"] = Value::Bool(true);
    capabilities["teamTaskCancel"] = Value::Bool(true);
    capabilities["teamVerify"] = Value::Bool(true);
    capabilities["teamLeaderReviews"] = Value::Bool(true);
    capabilities["teamReviewInterviews"] = Value::Bool(true);
    capabilities["teamReviews"] = Value::Bool(true);
    capabilities["teamVacation"] = Value::Bool(true);
    // 團隊規則（`PATCH /teams/{id}` 的 `rules`、摘要的 `rules`／`effectiveRules`）與成員記憶體上限的設定接口；
    // `memberLimits` 是本機能不能替成員加記憶體上限：`cgroup`、`poll` 或 `none`。
    capabilities["teamRules"] = Value::Bool(true);
    capabilities["memberLimits"] = Value::String(crate::teams::member_limits::capability().into());
    // 成員詳情可以改名（更新成員接口收 `displayName`、`rolePrompt` 可省略）：舊的後端 `rolePrompt` 必填，只送名稱會回 422，
    // 頁面照這一欄決定名稱能不能改。
    capabilities["teamMemberRename"] = Value::Bool(true);
    capabilities["teamWatchdog"] = Value::Bool(true);
    capabilities["teamDashboard"] = Value::Bool(true);
    // 流程頁的只讀投影（`GET /teams/{id}/flow`）與團隊時間線（`GET /teams/{id}/timeline`）：整數是協議版本，
    // 與快照的 `schema` 相同；舊的後端沒有這一欄，頁面照它顯示提示或隱藏切換。
    capabilities["teamFlow"] = Value::from(1);
    capabilities["teamFlowDiagram"] = Value::from(1);
    capabilities["teamFlowGates"] = Value::from(1);
    capabilities["teamTimeline"] = Value::from(1);
    capabilities["queueSource"] = Value::Bool(true);
    capabilities["teamLeaderControl"] = Value::Bool(true);
    capabilities["teamLeaderLeave"] = Value::Bool(true);
    capabilities["sessionTeam"] = Value::Bool(true);
    // 重新連接可以帶模型、強度（`POST /sessions/{id}/reconnect` 的 `model`、`effort`）：舊的後端會忽略它們，
    // 頁面照這一欄決定 agy 的換模型能不能只作用於這個會話。
    capabilities["sessionContextWindow"] = Value::Bool(true);
    capabilities["reconnectModel"] = Value::Bool(true);
    // 通知渠道（設定 → 通知）：舊版的後端沒有，頁面照它決定畫不畫那一段。
    capabilities["notifyChannels"] = Value::Bool(true);
    capabilities["wsResources"] = Value::Bool(true);
    capabilities["kernelPool"] = Value::Bool(crate::pool::available());
    capabilities["kernelPoolReverse"] = Value::Bool(crate::pool::available());
    // 共享文件夹可以在頁面切換來源的本地分支（`/pool/shares/{id}/git/*`）：頁面照它決定顯示不顯示切換。
    capabilities["kernelPoolSourceCheckout"] = Value::Bool(crate::pool::available());
    capabilities["wsServers"] = Value::Bool(true);
    capabilities["wsUpdate"] = Value::Bool(true);
    // 「全部更新」：一次確認，依序更新執行內核與網頁版（`/system/update/all`，進度在更新摘要的 `all`）。
    capabilities["updateAll"] = Value::Bool(true);
    capabilities["wsParsers"] = Value::Bool(true);
    capabilities["wsUsageToday"] = Value::Bool(true);
    capabilities["wsLogs"] = Value::Bool(true);
    capabilities["wsChannels"] = Value::Bool(true);
    capabilities["wsAgentJobs"] = Value::Bool(true);
    capabilities["wsAccountSwitch"] = Value::Bool(true);
    capabilities["wsWorktreeChanges"] = Value::Bool(true);
    capabilities["wsPr"] = Value::Bool(true);
    capabilities["memoryGuard"] = Value::Bool(true);
    // 後端接管終端畫面審批：前端照此停用舊版前端畫面代按選單，避免繞過後端防偽檢查與收卡狀態。
    capabilities["screenApprovals"] = Value::Bool(true);
    // CLI 在終端等你時，會話串流的 `screen` 訊息帶等待區域原文（會話快照的 `cli.screen` 只帶指紋與代數），
    // `POST /sessions/{id}/screen/input` 核對指紋與代數後送一個鍵：
    // 頁面照此不再自動露出終端、改在卡片上操作。
    capabilities["screenKeys"] = Value::Bool(true);
    // `screen` 訊息帶外掛讀出的選項（`choices`），送鍵接口收 `choice`：頁面照此以選項按鈕操作，對話頁不顯示終端畫面。
    capabilities["screenChoices"] = Value::Bool(true);
    // 舊版令牌替換式多帳號已退役，不再透過舊旗標暴露 agy，防止舊用戶端誤觸覆寫預設 ~/.gemini；
    // 獨立設定檔目錄多帳號透過新旗標 agentAccountProfiles 宣告（Linux、macOS 與 Windows 啟用）。
    capabilities["agentAccounts"] = json!(Vec::<&str>::new());
    capabilities["agentAccountProfiles"] = json!(crate::accounts::supported_clis());
    capabilities["agentAccountSwitches"] = json!(crate::accounts::supported_clis());
    capabilities["agentAutoMode"] = Value::Bool(true);
    capabilities["messageOrigin"] = Value::Bool(true);
    capabilities["messageSections"] = Value::Bool(true);
    // 設定每種 CLI 要不要主動輸出互動式卡片（`/ui-cards/agents`）：舊的後端沒有，頁面照它決定顯示不顯示那一組開關。
    capabilities["uiCardsAgents"] = Value::Bool(true);
    capabilities["secretEnv"] = Value::Bool(crate::secret_env::available());
    capabilities["worktreeSetup"] = Value::Bool(true);
    capabilities["fileCreate"] = Value::Bool(true);
    capabilities["prManage"] = Value::Bool(true);
    capabilities["githubIssues"] = Value::Bool(true);
    capabilities
}

async fn info(
    State(state): State<Arc<AppState>>,
    request: axum::extract::Request,
) -> ApiResult<Json<Value>> {
    let guidance = request
        .extensions()
        .get::<GuidanceMounted>()
        .is_some_and(|flag| flag.0)
        && request
            .extensions()
            .get::<Credential>()
            .is_some_and(|credential| {
                crate::discovery::admin::allowed(&state, &request, credential)
            });
    let backend = state.store.backend_id().map_err(ApiError::bad)?;
    // 本機的名稱與圖示（設定的「服务器」裡「本机」那一頁改的）、系統與架構：其他伺服器連過來時照它寫。
    let identity = crate::identity::load(&state);
    let (can_stop, can_uninstall) = crate::update::lifecycle::capabilities(&state, &request);
    let relay_admin = state.store.relay_admin_enabled();
    let listen_address = state.listening.first().map(ToString::to_string);
    let standalone_web_update = state.web_updater.is_available();
    let web_mode = state.hosted_web.web_mode(standalone_web_update);
    let (agents, lan_addresses) = tokio::task::spawn_blocking(move || {
        (state.sessions.agents(), crate::system::lan_ipv4_addresses())
    })
    .await
    .map_err(ApiError::bad)?;
    let agents = agents.map_err(ApiError::bad)?;
    // 執行機器的主機名稱：會話欄底部顯示「哪一台」。後端這次啟動的時間（bootedAt）：頁面照它認出
    // 這次重啟停掉的會話（會話的 interruptedAt），提示一鍵恢復。
    let host = crate::system::hostname();
    let mut capabilities = info_capabilities(guidance);

    capabilities["coreServiceStop"] = json!(can_stop);
    capabilities["coreServiceUninstall"] = json!(can_uninstall);
    capabilities["relayAdmin"] = json!(relay_admin);
    capabilities["standaloneWebUpdate"] = json!(standalone_web_update);
    capabilities["hostedWebLease"] = Value::Bool(true);
    let running_channel = crate::update::running_channel();
    let compat = crate::compat::info_json(running_channel.as_deref());
    Ok(Json(
        json!({"backendId":backend,"host":host,"name":identity.name,"icon":identity.icon,"system":crate::identity::system(),"bootedAt":crate::storage::booted_at(),"listenAddress":listen_address,"lanAddresses":lan_addresses,"user":{"name":crate::account::name(),"root":crate::account::is_root()},"webMode":web_mode,"web":crate::update::web_version(),"version":crate::update::release_version(),"protocolVersion":1,"compat":compat,"agents":agents,"capabilities":capabilities}),
    ))
}
/// 「关于与更新」：正在用的版本、頻道的最新一版、下載、上一版、進行中的套用（update.rs）。
async fn update_status(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || Json(state.updater.status()))
        .await
        .map_err(ApiError::bad)
}

/// 會話欄底部那一行：有沒有新版、下載到哪裡、正在不在套用（只讀本機的檔案，便宜）。
async fn update_summary(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
) -> ApiResult<Json<Value>> {
    let direct = direct_update_allowed(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    );
    tokio::task::spawn_blocking(move || Json(crate::update::all::summary(&state, direct)))
        .await
        .map_err(ApiError::bad)
}

/// `POST /api/v1/system/update/all`：確認一次，依序更新執行內核與網頁版；在背景執行，進度看更新摘要的 `all.run`。
async fn update_all(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
    body: axum::body::Bytes,
) -> Result<Response, Response> {
    let ingress = ingress.as_ref().map(|Extension(info)| info);
    if !direct_update_allowed(&state, &headers, &credential, ingress) {
        return Err(crate::update::all::Rejection::denied().into_response());
    }
    let run = tokio::task::spawn_blocking(move || crate::update::all::start(&state, &body))
        .await
        .map_err(|e| ApiError::bad(e).into_response())?
        .map_err(IntoResponse::into_response)?;
    Ok((StatusCode::ACCEPTED, web_update_no_store(run)).into_response())
}

/// `POST /api/v1/system/update/all/cancel`：還沒有套用任何一項時取消。
async fn update_all_cancel(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
    body: axum::body::Bytes,
) -> Result<Response, Response> {
    let ingress = ingress.as_ref().map(|Extension(info)| info);
    if !direct_update_allowed(&state, &headers, &credential, ingress) {
        return Err(crate::update::all::Rejection::denied().into_response());
    }
    crate::update::all::cancel(&state, &body)
        .await
        .map(web_update_no_store)
        .map_err(IntoResponse::into_response)
}

#[derive(Debug, Deserialize)]
struct ClientDownloadQuery {
    platform: String,
    build: u64,
    #[serde(default)]
    channel: Option<String>,
}

/// 供原生用戶端（macOS／Windows）應用內自更新在下載前解析實際下載網址：
/// 私有倉庫由後端以憑據向 GitHub API 換取短效免驗證預簽名網址，權杖不離開伺服器，回應不快取。
async fn update_client_download(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    query: Result<Query<ClientDownloadQuery>, QueryRejection>,
) -> Response {
    if headers.contains_key(crate::memory_guard::api::RELAY_HEADER)
        || headers.contains_key(crate::devproxy::RELAYED_ORIGIN)
    {
        return crate::update::lifecycle::denied();
    }
    let Query(query) = match query {
        Ok(query) => query,
        Err(_) => {
            return (
                StatusCode::BAD_REQUEST,
                [(header::CACHE_CONTROL, "no-store")],
                Json(json!({ "error": "查询参数无效", "code": "invalid_request" })),
            )
                .into_response();
        }
    };
    let platform = query.platform.trim();
    if platform.is_empty()
        || !platform.bytes().all(|b| b.is_ascii_alphanumeric())
        || query.build == 0
    {
        return (
            StatusCode::BAD_REQUEST,
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({ "error": "查询参数无效", "code": "invalid_request" })),
        )
            .into_response();
    }
    match state
        .updater
        .resolve_client_download_for_channel(platform, query.build, query.channel.as_deref())
        .await
    {
        Ok(urls) => (
            StatusCode::OK,
            [(header::CACHE_CONTROL, "no-store")],
            Json(urls),
        )
            .into_response(),
        Err(crate::update::ClientDownloadError::NotFound(error)) => (
            StatusCode::NOT_FOUND,
            [(header::CACHE_CONTROL, "no-store")],
            Json(json!({ "error": error, "code": "client_build_not_found" })),
        )
            .into_response(),
        Err(crate::update::ClientDownloadError::Resolve(error)) => {
            let mut response = (
                StatusCode::BAD_GATEWAY,
                [(header::CACHE_CONTROL, "no-store")],
                Json(json!({ "error": error.clone(), "code": "resolve_failed" })),
            )
                .into_response();
            response.extensions_mut().insert(ErrorText(error));
            response
        }
    }
}

#[derive(Debug, Default, Deserialize)]
struct ResourcesQuery {
    /// 連同每個會話、留下來的程式各佔多少（「这台机器」那一頁）；沒有時只回整台的摘要。
    #[serde(default)]
    detail: bool,
}

/// 這台機器的 CPU 與記憶體；`detail` 時加上每個會話（CLI 連同它開的程式）與已結束的會話留下來的程式。
async fn resources_report(
    State(state): State<Arc<AppState>>,
    query: Result<Query<ResourcesQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    tokio::task::spawn_blocking(move || {
        let resources = crate::resources::resources();
        if !query.detail {
            return Json(resources.summary());
        }
        let owners = state.sessions.process_owners();
        Json(resources.detail(
            &owners,
            std::process::id(),
            crate::devproxy::ports_of,
            |id| {
                state
                    .store
                    .session(id)
                    .ok()
                    .and_then(|session| session.parent)
            },
        ))
    })
    .await
    .map_err(ApiError::bad)
}

#[derive(Debug, Deserialize)]
struct TerminateProcess {
    /// 列出時的啟動時間：PID 換了人用（原本的已經結束）時不結束。
    start: u64,
}

/// 結束一個會話開的程式（連同它的子孫）；CLI 本身、會話的終端與不是會話開的不行。
async fn process_terminate(
    State(state): State<Arc<AppState>>,
    Path(pid): Path<u32>,
    Json(body): Json<TerminateProcess>,
) -> ApiResult<Json<Value>> {
    let reply = tokio::task::spawn_blocking(move || {
        let owners = state.sessions.process_owners();
        crate::resources::resources()
            .terminate(&owners, pid, body.start)
            .map(|count| (count, state))
            .map_err(ApiError::bad)
    })
    .await
    .map_err(ApiError::bad)??;
    reply.1.resources_feed.kick();
    Ok(Json(json!({ "count": reply.0 })))
}

#[derive(Debug, Default, Deserialize)]
struct UpdateCheckQuery {
    /// 明確指定要檢查哪個頻道（供「设置 → 客户端」獨立選頻道檢查，不改執行內核的 `update-channel`）。
    #[serde(default)]
    channel: Option<String>,
}

fn ensure_service_admin_allowed(state: &AppState, headers: &HeaderMap) -> Result<(), Response> {
    if crate::memory_guard::api::relayed(headers) && !state.store.relay_admin_enabled() {
        return Err(crate::update::lifecycle::denied());
    }
    Ok(())
}

async fn get_relay_admin(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
) -> Json<Value> {
    let writable = crate::memory_guard::api::direct_writable(
        &state,
        &credential,
        crate::memory_guard::api::relayed(&headers),
    );
    Json(json!({
        "enabled": state.store.relay_admin_enabled(),
        "writable": writable,
    }))
}

#[derive(Debug, Deserialize)]
struct RelayAdminInput {
    enabled: bool,
}

async fn put_relay_admin(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Json(body): Json<RelayAdminInput>,
) -> Result<Json<Value>, Response> {
    if !crate::memory_guard::api::direct_writable(
        &state,
        &credential,
        crate::memory_guard::api::relayed(&headers),
    ) {
        return Err(crate::update::lifecycle::denied());
    }
    let enabled = body.enabled;
    let store = Arc::clone(&state.store);
    tokio::task::spawn_blocking(move || store.set_relay_admin_enabled(enabled))
        .await
        .map_err(|e| ApiError::bad(e).into_response())?
        .map_err(|e| ApiError::bad(e).into_response())?;
    crate::log_info!(
        "{}",
        if enabled {
            "已开启中转远程管理权限"
        } else {
            "已关闭中转远程管理权限"
        }
    );
    Ok(Json(json!({
        "enabled": enabled,
        "writable": true,
    })))
}

/// 先向 GitHub 看頻道的最新一版再回報（要連網；沒看到時原因寫在 check.error）。
async fn update_check(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    query: Result<Query<UpdateCheckQuery>, QueryRejection>,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    let target_channel = query
        .ok()
        .and_then(|Query(q)| q.channel)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    if let Some(raw) = target_channel {
        let ch = crate::update::Channel::parse(&raw)
            .ok_or_else(|| ApiError::bad("更新频道须为 stable、preview 或 dev").into_response())?;
        let _ = state.updater.check_for_channel(ch).await;
    } else {
        let _ = state.updater.check().await;
    }
    tokio::task::spawn_blocking(move || Json(state.updater.status()))
        .await
        .map_err(|e| ApiError::bad(e).into_response())
}

/// 下載最新一版（在背景下載，進度看狀態）。
async fn update_download(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    crate::update::start_download(&state).map_err(|e| ApiError::bad(e).into_response())?;
    tokio::task::spawn_blocking(move || Json(state.updater.status()))
        .await
        .map_err(|e| ApiError::bad(e).into_response())
}

/// 換到下載好的那一版：在服務外面交給部署腳本（後端改了才重啟服務；正在跑的 CLI 由保管程序拿著，
/// 照樣跑）。
async fn update_apply(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    let run_state = Arc::clone(&state);
    let reply = tokio::task::spawn_blocking(move || {
        run_state
            .updater
            .start_apply()
            .map_err(|e| ApiError::bad(e).into_response())?;
        Result::<_, Response>::Ok(Json(run_state.updater.status()))
    })
    .await
    .map_err(|e| ApiError::bad(e).into_response())??;
    crate::update::watch_job(state);
    Ok(reply)
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateChannel {
    /// stable、preview 或 dev
    channel: String,
    /// 開發版私有倉庫（owner/repo 或 GitHub 倉庫網址；僅提供時更新）
    #[serde(default)]
    repo: Option<String>,
    /// 開發版 GitHub 存取權杖（僅非空時更新，絕不回顯）
    #[serde(default)]
    token: Option<String>,
    /// 明確清除已儲存的開發版權杖
    #[serde(default)]
    clear_token: bool,
}

/// 換頻道（正式版、預覽版或開發版），並可同步維護開發版的私有倉庫與權杖；換完立即檢查一次最新一版。
async fn update_channel(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(body): Json<UpdateChannel>,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    state
        .updater
        .set_channel_config(
            &body.channel,
            body.repo.as_deref(),
            body.token.as_deref(),
            body.clear_token,
        )
        .map_err(|e| ApiError::bad(e).into_response())?;
    let _ = state.updater.check().await;
    tokio::task::spawn_blocking(move || Json(state.updater.status()))
        .await
        .map_err(|e| ApiError::bad(e).into_response())
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateDevConfig {
    enabled: bool,
    #[serde(default)]
    repo: Option<String>,
    #[serde(default)]
    token: Option<String>,
    #[serde(default)]
    clear_token: bool,
}

/// 獨立維護「开发环境」開關、私有倉庫與 GitHub 存取權杖（不強制切換執行內核頻道；開啟且已填倉庫時預先檢查一次 dev 頻道）。
async fn update_dev(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(body): Json<UpdateDevConfig>,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    let fell_back = state
        .updater
        .set_dev_config(
            body.enabled,
            body.repo.as_deref(),
            body.token.as_deref(),
            body.clear_token,
        )
        .map_err(|e| ApiError::bad(e).into_response())?;
    if body.enabled {
        let _ = state
            .updater
            .check_for_channel(crate::update::Channel::Dev)
            .await;
    } else if fell_back {
        let _ = state.updater.check().await;
    }
    tokio::task::spawn_blocking(move || Json(state.updater.status()))
        .await
        .map_err(|e| ApiError::bad(e).into_response())
}

/// 回到上一版：換回前一個發佈版本、重啟服務。
async fn update_rollback(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    let run_state = Arc::clone(&state);
    let reply = tokio::task::spawn_blocking(move || {
        run_state
            .updater
            .start_rollback()
            .map_err(|e| ApiError::bad(e).into_response())?;
        Result::<_, Response>::Ok(Json(run_state.updater.status()))
    })
    .await
    .map_err(|e| ApiError::bad(e).into_response())??;
    crate::update::watch_job(state);
    Ok(reply)
}

/// 由部署工具重啟服務；操作在服務程序之外執行，供所有連線用戶端共用。
async fn restart_service(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, Response> {
    ensure_service_admin_allowed(&state, &headers)?;
    let run_state = Arc::clone(&state);
    let reply = tokio::task::spawn_blocking(move || {
        run_state
            .updater
            .start_restart()
            .map_err(|e| ApiError::bad(e).into_response())?;
        Result::<_, Response>::Ok(Json(run_state.updater.status()))
    })
    .await
    .map_err(|e| ApiError::bad(e).into_response())??;
    crate::update::watch_job(state);
    Ok(reply)
}

fn web_update_no_store(value: Value) -> Response {
    (
        StatusCode::OK,
        [(header::CACHE_CONTROL, HeaderValue::from_static("no-store"))],
        Json(value),
    )
        .into_response()
}

/// 直接連線才能更新網頁用戶端與「全部更新」：中轉（即使已開啟遠端管理）與附近連線都不行。
fn direct_update_allowed(
    state: &AppState,
    headers: &HeaderMap,
    credential: &Credential,
    ingress: Option<&axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
) -> bool {
    let direct_entry = ingress.is_none_or(|info| {
        matches!(
            info.0.entry,
            crate::discovery::ingress::Entry::Main
                | crate::discovery::ingress::Entry::App
                | crate::discovery::ingress::Entry::Twin
        )
    });
    direct_entry
        && !crate::memory_guard::api::relayed(headers)
        && crate::memory_guard::api::direct_writable(state, credential, false)
}

fn ensure_web_update_direct_admin(
    state: &AppState,
    headers: &HeaderMap,
    credential: &Credential,
    ingress: Option<&axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
) -> Result<(), Response> {
    if !direct_update_allowed(state, headers, credential, ingress) {
        return Err((
            StatusCode::FORBIDDEN,
            [(header::CACHE_CONTROL, HeaderValue::from_static("no-store"))],
            Json(json!({
                "code": "direct_connection_required",
                "error": "网页客户端更新仅限直接连接操作",
            })),
        )
            .into_response());
    }
    Ok(())
}

/// `GET /api/v1/system/web-update`：讀取獨立網頁用戶端的版本、頻道、檢查與下載狀態。
async fn web_update_status(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    let status = tokio::task::spawn_blocking(move || state.web_updater.status())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebUpdateCheckBody {
    #[serde(default)]
    channel: Option<String>,
}

/// `POST /api/v1/system/web-update/check`：向 GitHub Releases 檢查網頁用戶端新版本（支援 `?channel=` 或 JSON `{"channel": "..."}`）。
async fn web_update_check(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
    query: Result<Query<UpdateCheckQuery>, QueryRejection>,
    body: axum::body::Bytes,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    let body_channel = if body.is_empty() {
        None
    } else {
        serde_json::from_slice::<WebUpdateCheckBody>(&body)
            .ok()
            .and_then(|b| b.channel)
    };
    let target_channel = query
        .ok()
        .and_then(|Query(q)| q.channel)
        .or(body_channel)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    if let Some(raw) = target_channel {
        let ch = crate::update::Channel::parse(&raw)
            .ok_or_else(|| ApiError::bad("更新频道须为 stable、preview 或 dev").into_response())?;
        let _ = state.web_updater.check_for_channel(ch).await;
    } else {
        let _ = state.web_updater.check().await;
    }
    let status = tokio::task::spawn_blocking(move || state.web_updater.status())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// `PUT /api/v1/system/web-update/channel`：切換網頁用戶端獨立更新頻道並立即檢查一次。
async fn web_update_channel(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
    Json(body): Json<UpdateChannel>,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    state
        .web_updater
        .set_channel_config(
            &body.channel,
            body.repo.as_deref(),
            body.token.as_deref(),
            body.clear_token,
        )
        .map_err(|e| ApiError::bad(e).into_response())?;
    let _ = state.web_updater.check().await;
    let status = tokio::task::spawn_blocking(move || state.web_updater.status())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// `PUT /api/v1/system/web-update/dev`：獨立維護網頁用戶端的「开发环境」私有倉庫與權杖設定。
async fn web_update_dev(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
    Json(body): Json<UpdateDevConfig>,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    let fell_back = state
        .web_updater
        .set_dev_config(
            body.enabled,
            body.repo.as_deref(),
            body.token.as_deref(),
            body.clear_token,
        )
        .map_err(|e| ApiError::bad(e).into_response())?;
    if body.enabled {
        let _ = state
            .web_updater
            .check_for_channel(crate::update::Channel::Dev)
            .await;
    } else if fell_back {
        let _ = state.web_updater.check().await;
    }
    let status = tokio::task::spawn_blocking(move || state.web_updater.status())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// `POST /api/v1/system/web-update/fetch`：於背景下載、校驗並解包網頁用戶端資源包至 `web-client/pending/`。
async fn web_update_fetch(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    state
        .web_updater
        .start_fetch()
        .map_err(|e| ApiError::bad(e).into_response())?;
    let status = tokio::task::spawn_blocking(move || state.web_updater.status())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// `POST /api/v1/system/web-update/apply`：原子切換 `web-client/current`、於記憶體內熱切換 `HostedWeb`（零重啟）並修剪舊版。
async fn web_update_apply(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    let status = tokio::task::spawn_blocking(move || state.web_updater.apply())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// `POST /api/v1/system/web-update/rollback`：把 `web-client/current` 換回保留的上一版網頁用戶端、於記憶體內熱切換（零重啟）。
async fn web_update_rollback(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ingress: Option<
        Extension<axum::extract::connect_info::ConnectInfo<crate::discovery::ingress::Ingress>>,
    >,
) -> Result<Response, Response> {
    ensure_web_update_direct_admin(
        &state,
        &headers,
        &credential,
        ingress.as_ref().map(|Extension(info)| info),
    )?;
    let status = tokio::task::spawn_blocking(move || state.web_updater.rollback())
        .await
        .map_err(|e| ApiError::bad(e).into_response())?
        .map_err(|e| ApiError::bad(e).into_response())?;
    Ok(web_update_no_store(status))
}

/// 設定 → Agent 加 CLI 時列出的範本（Gemini CLI、OpenCode…），附上這台機器找不找得到、加過了沒有。
async fn agent_presets(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    let presets = tokio::task::spawn_blocking(move || state.sessions.agent_presets())
        .await
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "presets": presets })))
}
/// 加一個 CLI：照範本，或自己寫名稱與命令。傳回它現在的樣子（找不找得到程序）。
async fn add_agent(
    State(state): State<Arc<AppState>>,
    Json(request): Json<crate::agents::defs::AddRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.add_agent(&request))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 改加進來的 CLI 的名稱、命令或中斷鍵。
async fn edit_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<crate::agents::defs::AddRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.edit_agent(&id, &request))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 移除加進來的 CLI（連同它的程序路徑與啟動設定）；正在跑的會話照樣跑完。
async fn remove_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.remove_agent(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct AgentRequest {
    #[serde(default)]
    executable: Option<String>,
}
async fn set_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<AgentRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || {
        state
            .sessions
            .set_executable(&id, request.executable.as_deref())
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}
#[derive(Deserialize)]
struct EffortRequest {
    effort: Option<String>,
}
/// Claude Code 新會話預設的思考強度（Tap-Code 啟動時以 --effort 帶上；null 是跟著 CLI 的預設）。
async fn set_agent_effort(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<EffortRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.set_effort(&id, request.effort.as_deref()))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 設定 → Agent 裡的開關（非 TUI 模式、任务清单）：打開或關閉。
#[derive(Deserialize)]
struct SwitchRequest {
    enabled: bool,
}

/// 設定 → Agent →「非 TUI 模式」開關（Codex、Claude Code、Antigravity 預設開啟；關閉後啟動不做處理）。
async fn set_agent_no_tui(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<SwitchRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.set_no_tui(&id, request.enabled))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 設定 → Agent →「任务清单」開關（Claude Code、Codex 預設關閉；打開後啟動時加回 CLI 預設關掉的任務清單工具）。
async fn set_agent_task_tools(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<SwitchRequest>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.set_task_tools(&id, request.enabled))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 设置 → 插件 → 互动式卡片：哪些 CLI 主動輸出卡片（每種一個開關，做不到時帶原因）。
async fn ui_card_agents(
    State(state): State<Arc<AppState>>,
) -> ApiResult<Json<Vec<crate::sessions::CardAgent>>> {
    tokio::task::spawn_blocking(move || state.sessions.ui_card_agents())
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 開關一種 CLI 的互動式卡片，傳回改好的整份清單。
async fn set_ui_card_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<SwitchRequest>,
) -> ApiResult<Json<Vec<crate::sessions::CardAgent>>> {
    tokio::task::spawn_blocking(move || state.sessions.set_ui_cards(&id, request.enabled))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 設定 → Agent →「Tap-Code 的 hook」：每一個做什麼、開沒開、本機這一版掛不掛得上、Codex 信任了沒有。
async fn agent_hooks(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.agent_hooks(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

#[derive(Deserialize)]
struct HookRequest {
    enabled: bool,
}

/// 開關一個 Tap-Code 的 hook：之後新開、重新連接的會話照新的設定。
async fn set_agent_hook(
    State(state): State<Arc<AppState>>,
    Path((id, hook)): Path<(String, String)>,
    Json(request): Json<HookRequest>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.set_agent_hook(&id, &hook, request.enabled))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// Tap-Code 啟動這個 CLI 時另外帶上的環境變數（含值，編輯用）與啟動參數（設定 → Agent）。存著的
/// 解不開時（credential.key 換過了）給空的，附上原因（`problem`）：重新填寫保存就蓋過去。
async fn agent_launch(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let config = tokio::task::spawn_blocking(move || {
        state
            .sessions
            .configurable(&id)
            .map(|_| state.sessions.launch_config(&id))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(match config {
        Ok(config) => json!(config),
        Err(error) => json!({ "env": [], "args": [], "problem": error.to_string() }),
    }))
}
/// 存下啟動設定；正在跑的會話照現在的設定標出還在用舊的（要重新連接才生效）。
async fn set_agent_launch(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<crate::agents::LaunchConfig>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.set_launch(&id, request))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AutoQuery {
    session_id: Option<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AutoRequest {
    confirmed: bool,
    action: AutoAction,
    executable: String,
    session_id: Option<String>,
    page: Option<String>,
    owner_key: Option<String>,
}
#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum AutoAction {
    Enable,
    Restart,
}

async fn auto_mode_status(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<AutoQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数有误"))?;
    tokio::task::spawn_blocking(move || auto_mode(&state, &id, query.session_id.as_deref(), None))
        .await
        .map_err(|_| ApiError::bad("无法检查 Auto 模式"))?
}
async fn enable_auto_mode(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    body: Result<Json<AutoRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, Response> {
    use crate::memory_guard::api::{relayed, writable};
    if !writable(&state, &credential, relayed(&headers)) {
        return Err(
            ApiError(StatusCode::FORBIDDEN, "请直接连接此执行内核后操作".into()).into_response(),
        );
    }
    let Json(request) =
        body.map_err(|_| ApiError::bad("请确认操作并提供程序路径").into_response())?;
    if !request.confirmed {
        return Err(ApiError::bad("请先确认开启 Auto 模式").into_response());
    }
    if let Some(sid) = request.session_id.as_deref() {
        let rt = state.sessions.live_runtime(sid).ok_or_else(|| {
            ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()).into_response()
        })?;
        require_input(
            &rt,
            &credential,
            &headers,
            request.page.as_deref(),
            request.owner_key.as_deref(),
        )?;
    }
    tokio::task::spawn_blocking(move || {
        auto_mode(&state, &id, request.session_id.as_deref(), Some(&request))
    })
    .await
    .map_err(|_| ApiError::bad("无法设置 Auto 模式").into_response())?
    .map_err(IntoResponse::into_response)
}
fn auto_mode(
    state: &AppState,
    id: &str,
    sid: Option<&str>,
    request: Option<&AutoRequest>,
) -> ApiResult<Json<Value>> {
    let cli = crate::harness::cli::of(id).ok_or_else(|| ApiError::bad("不支持此程序"))?;
    let agent = state
        .sessions
        .agent(id)
        .map_err(|_| ApiError::bad("无法读取程序路径"))?;
    let program = PathBuf::from(&agent.executable);
    let mut line = None;
    let mut startup_output = Vec::new();
    let mut tail_output = Vec::new();
    let mut session_created_at = None;
    let mut session_pid = None;
    if let Some(sid) = sid {
        let runtime = state
            .sessions
            .live_runtime(sid)
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()))?;
        let info = runtime.info.lock().unwrap().clone();
        if info.agent != id || info.status != "running" {
            return Err(ApiError::bad("请选择此程序正在运行的会话"));
        }
        session_created_at = Some(info.created_at);
        session_pid = runtime.pid;
        line = state
            .sessions
            .statusline(sid)
            .filter(|v| v["at"].as_u64().is_some_and(|at| at >= info.created_at));
        // 啟動期警告只掃會話開頭 16 KB，TUI 內提示只掃末尾 2 KB／16 行，避免掃到後續模型輸出或文件原文。
        let journal = runtime.journal.lock().unwrap();
        startup_output = journal.head(16 * 1024);
        let tail = journal.tail(2 * 1024, 16);
        tail_output = tail
            .frames
            .into_iter()
            .flat_map(|frame| frame.data)
            .collect();
    }
    let confirmed_executable = if let Some(request) = request {
        if !program.is_absolute() || !crate::agents::is_executable(&program) {
            return Err(ApiError::bad("未找到可执行程序，请检查程序路径"));
        }
        let actual = crate::winpath::strip_verbatim_path(
            program
                .canonicalize()
                .map_err(|_| ApiError::bad("未找到可执行程序，请检查程序路径"))?,
        );
        if actual.to_str() != Some(&request.executable) {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "程序路径已更改，请重新检查并确认".into(),
            ));
        }
        Some(request.executable.as_str())
    } else {
        None
    };
    let enable = request.is_some_and(|r| r.action == AutoAction::Enable);
    let input = crate::harness::cli::AutoModeInput {
        statusline: line.as_ref(),
        startup_output: &startup_output,
        tail_output: &tail_output,
        session_created_at,
        session_pid,
        confirmed_executable,
        enable,
    };
    let result = cli.auto_mode(&program, &input).map_err(|err| {
        if let Some(conflict) = err.downcast_ref::<crate::harness::cli::AutoModeConflict>() {
            ApiError(StatusCode::CONFLICT, conflict.0.clone())
        } else {
            ApiError::bad(err)
        }
    })?;
    if enable && result.reason == "account" {
        return Err(ApiError(StatusCode::CONFLICT, result.message));
    }
    let mut value = json!(result);
    if request.is_some_and(|r| r.action == AutoAction::Restart) {
        let sid = sid.ok_or_else(|| ApiError::bad("请选择要重新连接的会话"))?;
        if !result.available && !result.restart_required {
            return Err(ApiError(StatusCode::CONFLICT, result.message));
        }
        let picked = crate::sessions::reconnect::Picked {
            auto_mode: true,
            ..Default::default()
        };
        let next = state
            .sessions
            .reconnect_with(sid, Some(picked))
            .map_err(ApiError::bad)?;
        match next {
            Some(next) => {
                value["session"] = json!(next);
                value["mode"] = Value::Null;
                value["restartRequired"] = false.into();
                value["message"] = "已重新连接，请等待程序回报实际审批模式".into();
            }
            None => {
                value["pendingReconnect"] = true.into();
                value["message"] = "本轮结束后将重新连接".into();
            }
        }
    }
    Ok(Json(value))
}

/// 設定 → Agent 的狀態：找不找得到、版本、登入狀態、能不能更新、更新跑到哪裡（要起 CLI 跑它自己的
/// 命令，幾秒）。
async fn agent_status(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.agent_status(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 各 CLI 對話解析的摘要：外掛版本、最近一次體檢的時間與未識別的種類（會話欄底部的提示、設定第一層）。
async fn parser_summaries(State(state): State<Arc<AppState>>) -> ApiResult<Json<Vec<Value>>> {
    tokio::task::spawn_blocking(move || state.sessions.parser_summaries())
        .await
        .map(Json)
        .map_err(ApiError::bad)
}

/// 「对话解析」頁（該 CLI 的紀錄外掛）：版本、支援的內容、更新記錄、紀錄位置與數量、最近一次體檢。
async fn parser_info(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.parser_info(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 體檢本機的真實紀錄：每種紀錄為已讀取、已略過或未識別。
async fn parser_check(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<crate::checkup::Census>> {
    tokio::task::spawn_blocking(move || state.sessions.parser_check(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 核對已安裝的版本：該版本寫入的紀錄中沒有未識別的種類時才記錄，否則傳回原因。
async fn parser_verify(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.parser_verify(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 清除解析快取：外掛自身的快取、回退掃描的存檔與用量快取一併清除，頁面隨之重新讀取對話事件。
async fn parser_reset(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        let index = state.sessions.parser_reset(&id)?;
        let usage = state.usage.forget(&id);
        anyhow::Ok(json!({ "index": index, "usage": usage }))
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}

/// 模型價格現在用哪一份（內置的、或什麼時候同步的）。
async fn prices() -> Json<Value> {
    Json(crate::pricing::status())
}

/// 同步模型價格：上網取一份價格表，之後的費用照它算；已算好的費用（用量、對話裡每一輪的花費）重新算。
async fn prices_sync(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    let status = crate::pricing::sync().await.map_err(ApiError::bad)?;
    crate::pricing::changed(&state)
        .await
        .map_err(ApiError::bad)?;
    Ok(Json(status))
}

/// 恢復成內置的模型價格。
async fn prices_reset(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    let status = crate::pricing::reset().map_err(ApiError::bad)?;
    crate::pricing::changed(&state)
        .await
        .map_err(ApiError::bad)?;
    Ok(Json(status))
}

async fn prices_update(
    body: Result<Json<crate::pricing::Patch>, axum::extract::rejection::JsonRejection>,
) -> ApiResult<Json<Value>> {
    let Json(patch) = body.map_err(|_| ApiError::bad("价格设置格式有误"))?;
    Ok(Json(crate::pricing::update(patch).map_err(ApiError::bad)?))
}

#[derive(Debug, Default, Deserialize)]
struct ReleaseQuery {
    /// 不管記著的結果，重新上網查（「重新检查」）。
    #[serde(default)]
    refresh: bool,
}

/// 這個 CLI 有沒有新版本、新版本是多少、中間每一版的更新說明。
async fn agent_release(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<ReleaseQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    state
        .sessions
        .agent_release(&id, query.refresh)
        .await
        .map(Json)
        .map_err(ApiError::bad)
}

/// CLI 自己的設定檔現在寫了什麼（金鑰只留尾碼）。
async fn agent_current(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<crate::agents::current::Current>> {
    tokio::task::spawn_blocking(move || state.sessions.agent_current(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// CLI 自己的設定檔：清單（不帶內容）。
async fn agent_files(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Vec<crate::agents::files::Entry>>> {
    tokio::task::spawn_blocking(move || state.sessions.agent_files(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

fn agent_file_error(error: crate::agents::files::Error) -> axum::response::Response {
    use crate::agents::files::Error;
    let status = match &error {
        Error::Conflict(_) => StatusCode::CONFLICT,
        Error::Invalid(_) | Error::Other(_) => StatusCode::BAD_REQUEST,
    };
    let mut body = json!({ "error": error.message() });
    if let Error::Conflict(etag) = &error {
        body["etag"] = json!(etag);
    }
    (status, Json(body)).into_response()
}

/// 讀 CLI 的一個設定檔的原文（還沒有時是空的，版本是空字串）。
async fn agent_file(
    State(state): State<Arc<AppState>>,
    Path((id, file)): Path<(String, String)>,
) -> axum::response::Response {
    tokio::task::spawn_blocking(move || match state.sessions.agent_file(&id, &file) {
        Ok(opened) => Json(opened).into_response(),
        Err(error) => agent_file_error(error),
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "读取失败".into()).into_response()
    })
}

#[derive(Debug, Deserialize)]
struct AgentFileSave {
    content: String,
    /// 打開時的版本（新建是空字串）。
    #[serde(default)]
    etag: String,
    /// 不管在你編輯時有沒有被改過，照樣蓋過去。
    #[serde(default)]
    force: bool,
}

/// 存回 CLI 的一個設定檔；格式不對回 400，在你編輯時被改過回 409 與現在的版本（除非 `force`）。
async fn save_agent_file(
    State(state): State<Arc<AppState>>,
    Path((id, file)): Path<(String, String)>,
    body: Result<Json<AgentFileSave>, axum::extract::rejection::JsonRejection>,
) -> axum::response::Response {
    let Ok(Json(save)) = body else {
        return ApiError::bad("请求格式无效").into_response();
    };
    tokio::task::spawn_blocking(move || {
        match state
            .sessions
            .save_agent_file(&id, &file, &save.content, &save.etag, save.force)
        {
            Ok(etag) => Json(json!({ "etag": etag })).into_response(),
            Err(error) => agent_file_error(error),
        }
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "保存失败".into()).into_response()
    })
}

/// 會話等級的設定：專案目錄、那裡的設定檔，與「本会话都允许」給過的規則。
async fn session_settings(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.session_settings(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 讀會話專案裡的一個設定檔。
async fn session_file(
    State(state): State<Arc<AppState>>,
    Path((id, file)): Path<(String, String)>,
) -> axum::response::Response {
    tokio::task::spawn_blocking(move || match state.sessions.session_file(&id, &file) {
        Ok(opened) => Json(opened).into_response(),
        Err(error) => agent_file_error(error),
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "读取失败".into()).into_response()
    })
}

/// 存回會話專案裡的一個設定檔；格式不對回 400，在你編輯時被改過回 409（除非 `force`）。
async fn save_session_file(
    State(state): State<Arc<AppState>>,
    Path((id, file)): Path<(String, String)>,
    body: Result<Json<AgentFileSave>, axum::extract::rejection::JsonRejection>,
) -> axum::response::Response {
    let Ok(Json(save)) = body else {
        return ApiError::bad("请求格式无效").into_response();
    };
    tokio::task::spawn_blocking(move || {
        match state
            .sessions
            .save_session_file(&id, &file, &save.content, &save.etag, save.force)
        {
            Ok(etag) => Json(json!({ "etag": etag })).into_response(),
            Err(error) => agent_file_error(error),
        }
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "保存失败".into()).into_response()
    })
}

/// 開始更新這個 CLI（在背景跑）；頁面再來問狀態看跑到哪裡。
async fn update_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.start_update(&id))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// npm 上這個 CLI 各安裝方式的套件要求的 Node.js 主版本（上網查，記一小時；查不到的照外掛寫的）。
async fn install_needs(id: &str) -> HashMap<String, u32> {
    let mut needs = HashMap::new();
    let Some(cli) = crate::agents::defs::Kind::of(id).cli() else {
        return needs;
    };
    let Ok(client) = crate::agents::releases::client(None) else {
        return needs;
    };
    for item in cli.installs() {
        if let crate::agents::install::Install::Npm { package, .. } = item {
            if let Some(need) = crate::agents::install::engines_need(&client, package).await {
                needs.insert(package.to_string(), need);
            }
        }
    }
    needs
}

/// 「安装」：這個 CLI 可以怎麼裝、缺什麼。Node.js 不夠新時另外寫出可以下載的版本（最新的 LTS，上網查）。
async fn install_plan(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let needs = install_needs(&id).await;
    let mut plan = tokio::task::spawn_blocking(move || state.sessions.install_plan(&id, &needs))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    offer_node(&mut plan).await;
    Ok(Json(plan))
}

/// npm 那一種安裝方式缺 Node.js（或太舊）時，寫出可以下載的版本。
async fn offer_node(plan: &mut Value) {
    let short = plan["methods"].as_array().is_some_and(|methods| {
        methods.iter().any(|method| {
            method["requirements"].as_array().is_some_and(|items| {
                items
                    .iter()
                    .any(|item| item["name"] == "node" && item["ok"] == false)
            })
        })
    });
    if !short {
        return;
    }
    if let Ok(client) = crate::agents::releases::client(None) {
        if let Some(version) = crate::agents::install::node_offer(&client).await {
            plan["nodeOffer"] = Value::from(version);
        }
    }
}

#[derive(Deserialize)]
struct InstallRequest {
    method: crate::agents::install::Method,
}

/// 開始安裝這個 CLI（在背景跑）；頁面再來問安裝計畫看跑到哪裡。
async fn start_install(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<InstallRequest>,
) -> ApiResult<Json<Value>> {
    let needs = install_needs(&id).await;
    tokio::task::spawn_blocking(move || state.sessions.start_install(&id, request.method, &needs))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 下載官方的 Node.js LTS 給 Tap-Code 用（在背景跑；系統的 Node 不動）。
async fn install_node(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.start_node_install())
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}

/// 「检测本机的 Agent」：每個認得的 CLI 在這台機器上找得到幾份、各是什麼版本。
async fn detect_agents(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.detect_agents())
        .await
        .map_err(ApiError::bad)?
        .map(|agents| Json(json!({ "agents": agents })))
        .map_err(ApiError::bad)
}

/// 打開設定 → Agent 時：比對正在跑的會話啟動時的 CLI 執行檔，換了（CLI 更新了）就標出來、提示重新連接。
async fn agent_programs(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    let updated = tokio::task::spawn_blocking(move || state.sessions.check_programs())
        .await
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "updated": updated })))
}

/// 用這一組配置實際跑一次（Claude Code、Codex 問一句話、不留紀錄；其他 CLI 看起不起得來）。
async fn test_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
) -> ApiResult<Json<crate::agents::checks::Test>> {
    tokio::task::spawn_blocking(move || state.sessions.test_profile(&id, &profile))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 編輯中還沒保存的配置先試一次（照樣檢查寫法，不存）。
async fn test_draft(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(profile): Json<crate::agents::Profile>,
) -> ApiResult<Json<crate::agents::checks::Test>> {
    tokio::task::spawn_blocking(move || state.sessions.test_draft(&id, profile))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 編輯用：一組配置的全部內容（含環境變數的值）。存著的解不開時給錯誤，重新填寫保存就蓋過去。
async fn agent_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
) -> ApiResult<Json<crate::agents::Profile>> {
    tokio::task::spawn_blocking(move || state.sessions.profile(&id, &profile))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 新增一組配置（ID 由後端給），傳回新的 ID 與更新後的 CLI。
async fn add_profile(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(profile): Json<crate::agents::Profile>,
) -> ApiResult<Json<Value>> {
    let (created, agent) =
        tokio::task::spawn_blocking(move || state.sessions.add_profile(&id, profile))
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
    Ok(Json(json!({ "id": created, "agent": agent })))
}
/// 改一組配置（整份換掉）；用它的執行中會話照現在的設定標出還在用舊的。
async fn update_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
    Json(body): Json<crate::agents::Profile>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || {
        state.sessions.update_profile(
            &id,
            crate::agents::Profile {
                id: profile,
                ..body
            },
        )
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}
/// 刪掉一組配置（至少留一組）。
async fn delete_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.delete_profile(&id, &profile))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 換預設的那一組。
async fn set_default_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
) -> ApiResult<Json<Agent>> {
    tokio::task::spawn_blocking(move || state.sessions.set_default_profile(&id, &profile))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
        .map_err(ApiError::bad)
}
/// 設定 → Agent 的「将正在运行的 N 个会话切换到此配置」：這個 CLI 正在跑的會話全部記下這一組，設定不一樣
/// 的排定、交給每秒的迴圈做（有背景命令或沒送出的字的等你在會話裡按）。傳回每個會話的結果與各有幾個。
async fn apply_profile(
    State(state): State<Arc<AppState>>,
    Path((id, profile)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    let results = tokio::task::spawn_blocking(move || state.sessions.apply_profile(&id, &profile))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    let count = |kind: &str| results.iter().filter(|(_, result)| *result == kind).count();
    Ok(Json(json!({
        "scheduled": count("scheduled"),
        "same": count("same"),
        "skipped": count("skipped"),
        "sessions": results
            .iter()
            .map(|(id, result)| json!({ "id": id, "result": result }))
            .collect::<Vec<_>>(),
    })))
}
/// 設定頁的「重新连接」：這個 CLI 還在用舊設定的會話全部排定（空著的馬上做，工作中的做完這一輪）。
async fn reconnect_agent(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let scheduled = tokio::task::spawn_blocking(move || state.sessions.reconnect_stale(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "scheduled": scheduled })))
}
#[derive(Deserialize, Default)]
struct ReconnectRequest {
    model: Option<String>,
    effort: Option<String>,
}
/// 會話的「重新连接」：這一輪做完了就現在做，傳回取代它的新會話；還在工作就排定（`pending`），
/// 做完由後端自己做。帶了 `model`、`effort` 時新的程序改用它們（只作用於這個會話，見
/// `sessions::reconnect::Picked`）；沒有內容的請求照舊。
async fn reconnect_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    body: axum::body::Bytes,
) -> ApiResult<Json<Value>> {
    let request = if body.iter().all(u8::is_ascii_whitespace) {
        ReconnectRequest::default()
    } else {
        serde_json::from_slice::<ReconnectRequest>(&body)
            .map_err(|_| ApiError::bad("请求格式有误"))?
    };
    let picked = crate::sessions::reconnect::Picked::checked(request.model, request.effort)
        .map_err(ApiError::bad)?;
    let session = tokio::task::spawn_blocking(move || state.sessions.reconnect_with(&id, picked))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(match session {
        Some(session) => json!({ "session": session }),
        None => json!({ "pending": true }),
    }))
}
#[derive(Deserialize)]
struct ProfileRequest {
    profile: String,
}
/// 會話換一組配置：設定一樣的只換名字；不一樣的照重新連接（現在做傳回新的會話，工作中的排定）。
async fn switch_profile(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<ProfileRequest>,
) -> ApiResult<Json<Value>> {
    let (session, pending) =
        tokio::task::spawn_blocking(move || state.sessions.switch_profile(&id, &request.profile))
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
    Ok(Json(match session {
        Some(session) => json!({ "session": session }),
        None => json!({ "pending": pending }),
    }))
}
/// 取消排定的重新連接。
async fn cancel_reconnect(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.cancel_reconnect(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "ok": true })))
}
#[derive(Deserialize)]
struct ListQuery {
    path: Option<String>,
    hidden: Option<String>,
}
async fn fs_list(
    State(state): State<Arc<AppState>>,
    query: Result<Query<ListQuery>, QueryRejection>,
) -> ApiResult<Json<Listing>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let hidden = matches!(query.hidden.as_deref(), Some("1" | "true"));
    let home = state.sessions.native.home.clone();
    // 沒有指定路徑時從服務使用者的家目錄開始。
    let path = query
        .path
        .filter(|path| !path.is_empty())
        .or_else(|| {
            home.as_ref()
                .map(|home| home.to_string_lossy().into_owned())
        })
        .unwrap_or_else(|| "/".into());
    tokio::task::spawn_blocking(move || {
        crate::browse::list_with_home(&path, hidden, home.as_deref())
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}
async fn fs_suggest(State(state): State<Arc<AppState>>) -> ApiResult<Json<Suggest>> {
    tokio::task::spawn_blocking(move || -> anyhow::Result<Suggest> {
        let projects = state.store.projects()?;
        Ok(crate::browse::suggest_cached(
            &state.sessions.native,
            &projects,
        ))
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}
#[derive(Deserialize)]
struct BrowseMkdirRequest {
    parent: String,
    name: String,
}
async fn browse_mkdir(
    State(state): State<Arc<AppState>>,
    body: Result<Json<BrowseMkdirRequest>, axum::extract::rejection::JsonRejection>,
) -> ApiResult<impl IntoResponse> {
    let Json(request) = body.map_err(|_| ApiError::bad("请求格式有误"))?;
    let home = state.sessions.native.home.clone();
    let created = tokio::task::spawn_blocking(move || {
        crate::browse::mkdir(&request.parent, &request.name, home.as_deref())
    })
    .await
    .map_err(ApiError::bad)?;
    match created {
        Ok(path) => {
            crate::log_info!("已新建文件夹：{path}");
            Ok((StatusCode::CREATED, Json(json!({ "path": path }))))
        }
        Err(crate::browse::MkdirError::BadRequest(message)) => {
            Err(ApiError(StatusCode::BAD_REQUEST, message))
        }
        Err(crate::browse::MkdirError::Forbidden(message)) => {
            Err(ApiError(StatusCode::FORBIDDEN, message))
        }
        Err(crate::browse::MkdirError::NotFound(message)) => {
            Err(ApiError(StatusCode::NOT_FOUND, message))
        }
    }
}
async fn projects(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    Ok(Json(json!(state
        .store
        .projects()
        .map_err(ApiError::bad)?)))
}
#[derive(Deserialize)]
struct ProjectRequest {
    name: String,
    path: String,
}
async fn add_project(
    State(state): State<Arc<AppState>>,
    Json(request): Json<ProjectRequest>,
) -> ApiResult<impl IntoResponse> {
    let project = state
        .store
        .add_project(&request.name, &request.path)
        .map_err(ApiError::bad)?;
    Ok((StatusCode::CREATED, Json(project)))
}
#[derive(Deserialize)]
struct ProjectRename {
    name: String,
}

/// 項目改名（會話欄資料夾的名稱）。
async fn rename_project(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<ProjectRename>,
) -> ApiResult<Json<Project>> {
    state
        .store
        .rename_project(&id, &request.name)
        .map_err(ApiError::bad)?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "项目不存在".into()))
}

/// 從 Tap-Code 移除項目與它的會話（還在跑的先結束）；硬碟上的檔案不動（見 `Manager::remove_project`）。
async fn remove_project(State(state): State<Arc<AppState>>, Path(id): Path<String>) -> Response {
    let result = tokio::task::spawn_blocking(move || state.sessions.remove_project(&id)).await;
    match result {
        Ok(Ok(removed)) => Json(json!({ "sessions": removed })).into_response(),
        Ok(Err(crate::sessions::RemoveProjectError::NotFound)) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "code": "project_not_found", "error": "项目不存在" })),
        )
            .into_response(),
        Ok(Err(crate::sessions::RemoveProjectError::Incomplete(incomplete))) => {
            let message = incomplete.summary_message();
            (
                StatusCode::CONFLICT,
                Json(json!({
                    "error": message,
                    "removed": incomplete.removed,
                    "failed": incomplete.failed,
                })),
            )
                .into_response()
        }
        Ok(Err(crate::sessions::RemoveProjectError::Other(error))) => {
            ApiError(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()).into_response()
        }
        Err(error) => {
            crate::log_warn!("移除项目失败：{error}");
            ApiError(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()).into_response()
        }
    }
}
async fn sessions(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    Ok(Json(json!(state.sessions.list().map_err(ApiError::bad)?)))
}
pub(super) async fn session_context_window(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Json<Value>, Response> {
    let window = match body.get("contextWindow") {
        Some(Value::Null) => None,
        Some(n) => Some(
            n.as_u64()
                .ok_or_else(|| ApiError::bad("上下文大小超出允许范围").into_response())?,
        ),
        None => return Err(ApiError::bad("缺少上下文大小").into_response()),
    };
    let apply = body
        .get("applyCli")
        .map(|v| {
            v.as_bool()
                .ok_or_else(|| ApiError::bad("应用选项格式有误").into_response())
        })
        .transpose()?
        .unwrap_or(true);
    if !state
        .store
        .has_session(&id)
        .map_err(|e| ApiError::bad(e).into_response())?
    {
        return Err(ApiError(StatusCode::NOT_FOUND, "会话不存在".into()).into_response());
    }
    if let Some(rt) = state.sessions.live_runtime(&id) {
        if rt.info.lock().unwrap().status == "running" {
            require_input(
                &rt,
                &credential,
                &headers,
                body["page"].as_str(),
                body["ownerKey"].as_str(),
            )?;
        }
    }
    Ok(Json(
        tokio::task::spawn_blocking(move || state.sessions.set_context_window(&id, window, apply))
            .await
            .map_err(|e| ApiError::bad(e).into_response())?
            .map_err(|e| ApiError::bad(e).into_response())?,
    ))
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HttpLaunch {
    #[serde(flatten)]
    launch: Launch,
    context_window: Option<serde_json::Value>,
    replica_id: Option<String>,
    pool_branch: Option<String>,
    archive_confirm: Option<crate::pool::ArchiveConfirm>,
    idempotency_key: Option<String>,
}

async fn session_launch_lock(
    store_key: usize,
    scope: &str,
    idempotency_key: &str,
) -> tokio::sync::OwnedMutexGuard<()> {
    use std::sync::{Mutex, OnceLock, Weak};
    use tokio::sync::Mutex as AsyncMutex;
    static LOCKS: OnceLock<Mutex<HashMap<(usize, String, String), Weak<AsyncMutex<()>>>>> =
        OnceLock::new();
    let gate = {
        let mut map = LOCKS
            .get_or_init(|| Mutex::new(HashMap::new()))
            .lock()
            .unwrap();
        map.retain(|_, weak| weak.strong_count() > 0);
        let k = (store_key, scope.to_string(), idempotency_key.to_string());
        if let Some(existing) = map.get(&k).and_then(Weak::upgrade) {
            existing
        } else {
            let m = Arc::new(AsyncMutex::new(()));
            map.insert(k, Arc::downgrade(&m));
            m
        }
    };
    gate.lock_owned().await
}

fn launch_fingerprint(request: &HttpLaunch, window: Option<u64>) -> Result<String, Response> {
    use sha2::{Digest, Sha256};
    let wt = request.launch.worktree.as_ref().map(|w| (&w.name, &w.base));
    // 只有帶了 poolBranch 或 archiveConfirm 時才納入指紋，沒帶時維持與既有雜湊完全相同。
    let bytes = match (&request.pool_branch, &request.archive_confirm) {
        (None, None) => serde_json::to_vec(&(
            &request.launch.project_id,
            &request.replica_id,
            &request.launch.agent,
            &request.launch.args,
            &request.launch.initial_prompt,
            &request.launch.profile,
            &wt,
            &request.launch.owner_backend_id,
            &request.launch.owner_project_id,
            &request.launch.pool_share_id,
            &request.launch.pool_replica_id,
            &window,
        )),
        (Some(pool_branch), None) => serde_json::to_vec(&(
            &request.launch.project_id,
            &request.replica_id,
            &request.launch.agent,
            &request.launch.args,
            &request.launch.initial_prompt,
            &request.launch.profile,
            &wt,
            &request.launch.owner_backend_id,
            &request.launch.owner_project_id,
            &request.launch.pool_share_id,
            &request.launch.pool_replica_id,
            &window,
            pool_branch,
        )),
        (pool_branch, Some(confirm)) => {
            let unpushed_pairs: Vec<(&str, u64)> = confirm
                .unpushed
                .iter()
                .map(|u| (u.branch.as_str(), u.commits))
                .collect();
            serde_json::to_vec(&(
                &request.launch.project_id,
                &request.replica_id,
                &request.launch.agent,
                &request.launch.args,
                &request.launch.initial_prompt,
                &request.launch.profile,
                &wt,
                &request.launch.owner_backend_id,
                &request.launch.owner_project_id,
                &request.launch.pool_share_id,
                &request.launch.pool_replica_id,
                &window,
                pool_branch,
                &(
                    confirm.epoch,
                    confirm.sessions,
                    confirm.dirty,
                    &unpushed_pairs,
                ),
            ))
        }
    }
    .map_err(|e| ApiError::bad(e).into_response())?;
    let digest = Sha256::digest(&bytes);
    Ok(digest.iter().map(|b| format!("{b:02x}")).collect())
}

async fn launch(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Extension(credential): Extension<Credential>,
    Json(request): Json<HttpLaunch>,
) -> Result<Response, Response> {
    let window = request
        .context_window
        .as_ref()
        .map(|v| {
            v.as_u64()
                .ok_or_else(|| ApiError::bad("上下文大小超出允许范围"))
        })
        .transpose()
        .map_err(IntoResponse::into_response)?;

    if let Some(ref confirm) = request.archive_confirm {
        confirm.validate().map_err(IntoResponse::into_response)?;
        if request.replica_id.is_none() {
            return Err(crate::pool::PoolError::bad(
                "invalid_request",
                "只有通过副本标识启动会话时才能附带封存确认",
            )
            .into_response());
        }
    }

    let idempotency = match request.idempotency_key.as_deref() {
        Some(key) => {
            if key.is_empty() || key.len() > 128 || key.chars().any(char::is_control) {
                return Err(ApiError::bad("幂等键格式有误").into_response());
            }
            let scope = format!(
                "{}:{}",
                if credential.device { "dev" } else { "tok" },
                credential.id
            );
            let fp = launch_fingerprint(&request, window)?;
            let guard = session_launch_lock(Arc::as_ptr(&state.store) as usize, &scope, key).await;
            let cached: Option<(String, String)> = {
                use rusqlite::OptionalExtension;
                state
                    .store
                    .0
                    .lock()
                    .unwrap()
                    .query_row(
                        "SELECT fingerprint, session_id FROM session_launch_requests WHERE scope = ?1 AND idempotency_key = ?2",
                        rusqlite::params![scope, key],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()
                    .map_err(|e| ApiError::bad(e).into_response())?
            };
            if let Some((stored_fp, session_id)) = cached {
                if stored_fp != fp {
                    return Err((
                        StatusCode::CONFLICT,
                        Json(json!({
                            "error": "幂等键已被不同参数的请求使用",
                            "code": "idempotency_conflict",
                        })),
                    )
                        .into_response());
                }
                if let Ok(existing) = state.store.session(&session_id) {
                    let mut value = serde_json::to_value(&existing)
                        .map_err(|e| ApiError::bad(e).into_response())?;
                    let queued = state.sessions.queued_items(&existing.id);
                    if !queued.is_empty() {
                        value["queue"] = serde_json::to_value(queued)
                            .map_err(|e| ApiError::bad(e).into_response())?;
                    }
                    #[cfg(any(unix, windows))]
                    if let (Some(ref rep_id), Some(ref confirm)) =
                        (&request.replica_id, &request.archive_confirm)
                    {
                        if let Some(archived) = crate::pool::replicas::load_archive_receipt(
                            &state.store,
                            rep_id,
                            confirm.epoch,
                        ) {
                            archived.merge_into(&mut value);
                        }
                    }
                    return Ok((StatusCode::OK, Json(value)).into_response());
                }
                let _ = state.store.0.lock().unwrap().execute(
                    "DELETE FROM session_launch_requests WHERE scope = ?1 AND idempotency_key = ?2",
                    rusqlite::params![scope, key],
                );
            }
            Some((scope, key.to_string(), fp, guard))
        }
        None => None,
    };

    #[cfg(any(unix, windows))]
    let mut request = request;
    #[cfg(any(unix, windows))]
    let mut pool_presync = None;
    #[cfg(any(unix, windows))]
    let mut pool_archived = None;
    #[cfg(any(unix, windows))]
    let replica_guard = if let Some(replica) = request.replica_id.as_deref() {
        if !crate::pool::enabled() {
            return Err(
                crate::pool::PoolError::disabled(&crate::pool::local_name(&state)).into_response(),
            );
        }
        if !crate::pool::b_available() {
            return Err(crate::pool::PoolError::unsupported_platform().into_response());
        }
        if !crate::memory_guard::api::direct_writable(
            &state,
            &credential,
            crate::memory_guard::api::relayed(&headers),
        ) {
            return Err(crate::pool::PoolError::relayed().into_response());
        }
        if request.launch.worktree.is_some() {
            return Err(crate::pool::PoolError::bad(
                "invalid_request",
                "首次取得副本不能同时创建工作树",
            )
            .into_response());
        }
        let (project, replica_row, guard, presync, archived) =
            crate::pool::replicas::prepare_launch(
                &state,
                replica,
                request.pool_branch.as_deref(),
                request.archive_confirm.as_ref(),
            )
            .await
            .map_err(IntoResponse::into_response)?;
        pool_presync = presync;
        pool_archived = archived;
        request.launch.project_id = project;
        if request.launch.pool_replica_id.is_none() {
            request.launch.pool_replica_id = Some(replica_row.id);
        }
        if request.launch.pool_share_id.is_none() {
            request.launch.pool_share_id = Some(replica_row.folder_id);
        }
        if request.launch.owner_backend_id.is_none() {
            request.launch.owner_backend_id = replica_row.source_backend;
        }
        Some(guard)
    } else if let Some((replica_row, guard)) = crate::pool::replicas::prepare_project_launch(
        &state,
        &request.launch.project_id,
        request.pool_branch.as_deref(),
    )
    .await
    .map_err(IntoResponse::into_response)?
    {
        if request.launch.pool_replica_id.is_none() {
            request.launch.pool_replica_id = Some(replica_row.id);
        }
        if request.launch.pool_share_id.is_none() {
            request.launch.pool_share_id = Some(replica_row.folder_id);
        }
        if request.launch.owner_backend_id.is_none() {
            request.launch.owner_backend_id = replica_row.source_backend;
        }
        Some(guard)
    } else {
        None
    };
    #[cfg(not(any(unix, windows)))]
    {
        let _ = headers;
        if request.replica_id.is_some()
            || request.pool_branch.is_some()
            || request.archive_confirm.is_some()
        {
            return Err(crate::pool::PoolError::unsupported_platform().into_response());
        }
    }
    let body = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
        #[cfg(any(unix, windows))]
        let _replica_guard = replica_guard;
        let idempotency = idempotency;
        let session = state.sessions.launch_with_window(request.launch, window)?;
        if let Some((ref scope, ref key, ref fp, ref _guard)) = idempotency {
            let _ = state.store.0.lock().unwrap().execute(
                "INSERT OR REPLACE INTO session_launch_requests (scope, idempotency_key, fingerprint, session_id, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                rusqlite::params![scope, key, fp, &session.id, now() as i64],
            );
        }
        let mut value = serde_json::to_value(&session)?;
        let queued = state.sessions.queued_items(&session.id);
        if !queued.is_empty() {
            value["queue"] = serde_json::to_value(queued)?;
        }
        #[cfg(any(unix, windows))]
        if let Some(presync) = pool_presync {
            value["poolPresync"] = serde_json::json!(presync);
        }
        #[cfg(any(unix, windows))]
        if let Some(ref archived) = pool_archived {
            archived.merge_into(&mut value);
        }
        Ok(value)
    })
    .await
    .map_err(|e| ApiError::bad(e).into_response())?
    .map_err(|e| match e.downcast::<crate::pool::PoolError>() {
        Ok(pool_err) => pool_err.into_response(),
        Err(other) => ApiError::bad(other).into_response(),
    })?;
    Ok((StatusCode::CREATED, Json(body)).into_response())
}
async fn session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    Ok(Json(json!(state.store.session(&id).map_err(|_| {
        ApiError(StatusCode::NOT_FOUND, "会话不存在".into())
    })?)))
}
#[derive(Deserialize)]
struct TranscriptQuery {
    cursor: Option<u64>,
    before: Option<u64>,
    /// 往前分頁時至少讀到幾則你的訊息（跳轉點一次多一批輪次）；沒給就是一頁。
    prompts: Option<usize>,
    /// 往前分頁時讀到紀錄檔的這個位置（對話搜尋「全部记录」的結果）。
    to: Option<u64>,
    /// 往前分頁時另外至少讀到幾則「你自己打的」訊息（統籌頁的「对话」分頁）：Tap-Code 送給統籌的團隊通知、
    /// 說明、驗證結果、看守不算。舊頁面不帶，照舊只看 `prompts`。
    own: Option<usize>,
}
async fn transcript(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<TranscriptQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("游标参数无效"))?;
    let window = match (query.before, query.cursor) {
        (Some(before), _) => Window::Before(before),
        (None, Some(cursor)) => Window::After(cursor),
        (None, None) => Window::Tail,
    };
    let prompts = query.prompts.unwrap_or(0).min(100);
    let own = query.own.unwrap_or(0).min(100);
    let to = query.to;
    tokio::task::spawn_blocking(move || {
        let page: Option<Transcript> = state
            .sessions
            .transcript_with(&id, window, prompts, own, to)?;
        // statusLine 收到的最新資料（額度、上下文、模型等）一起送給網頁，同時被動記錄運作中的模型。
        Ok::<_, anyhow::Error>(page.map(|page| {
            let line = state.sessions.statusline(&id);
            if let Ok(session) = state.store.session(&id) {
                if let Some(cli) = crate::harness::cli::of(&session.agent) {
                    let latest = page
                        .events
                        .iter()
                        .rev()
                        .find_map(|event| match event {
                            crate::transcript::Event::Status(status) => Some(status),
                            _ => None,
                        })
                        .or(page.defaults.as_ref());
                    if let Some(observed) = cli.observed_model(latest, line.as_ref()) {
                        crate::models::record_observed(&state.store, cli.id(), &observed);
                        cli.remember_models(std::slice::from_ref(&observed));
                    }
                }
            }
            let mut value = serde_json::to_value(page).unwrap_or_default();
            if let Some(line) = line {
                value["statusLine"] = line;
            }
            value
        }))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?
    .map(Json)
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))
}

#[derive(Deserialize)]
struct SessionSearchQuery {
    q: String,
    /// 簡繁對照：一對一對接在一起的字（見 search.rs 的 `Folds`）。
    #[serde(default)]
    folds: Option<String>,
}

/// 對話視圖的「全部记录」：在會話綁定的那一份對話裡搜提問與回覆（見 search.rs 的 `run_session`）。
async fn session_search(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<SessionSearchQuery>, QueryRejection>,
) -> ApiResult<Json<crate::search::SessionResults>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let text = query.q.trim().to_string();
    if text.chars().count() > 200 {
        return Err(ApiError::bad("搜索的字太长"));
    }
    let folds = crate::search::Folds::parse(
        &query
            .folds
            .unwrap_or_default()
            .chars()
            .take(4000)
            .collect::<String>(),
    );
    tokio::task::spawn_blocking(move || crate::search::run_session(&state, &id, &text, &folds))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))
}

#[derive(Deserialize)]
struct OutlineQuery {
    before: u64,
    limit: Option<usize>,
}

/// 跳轉點的大綱：讀進來的那一段之前最後幾輪的提問（只有文字開頭，不讀那幾輪的內容）。
async fn transcript_outline(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<OutlineQuery>, QueryRejection>,
) -> ApiResult<Json<Outline>> {
    let Query(query) = query.map_err(|_| ApiError::bad("游标参数无效"))?;
    let limit = query.limit.unwrap_or(20).clamp(1, 500);
    tokio::task::spawn_blocking(move || state.sessions.transcript_outline(&id, query.before, limit))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))
}

/// 會話開過的子代理（照 CLI 的紀錄外掛）：進行中、完成、中斷。
async fn subagents(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        state
            .sessions
            .subagents(&id)
            .map(|list| Json(json!({ "subagents": list })))
    })
    .await
    .map_err(ApiError::bad)?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在或没有子代理".into()))
}
/// 子代理的過程（跟主對話的紀錄一樣依游標讀）。
async fn subagent_transcript(
    State(state): State<Arc<AppState>>,
    Path((id, agent)): Path<(String, String)>,
    query: Result<Query<TranscriptQuery>, QueryRejection>,
) -> ApiResult<Json<Transcript>> {
    let Query(query) = query.map_err(|_| ApiError::bad("游标参数无效"))?;
    if !crate::subagents::valid_id(&agent) {
        return Err(ApiError(StatusCode::NOT_FOUND, "找不到这个子代理".into()));
    }
    let window = match (query.before, query.cursor) {
        (Some(before), _) => Window::Before(before),
        (None, Some(cursor)) => Window::After(cursor),
        (None, None) => Window::Tail,
    };
    tokio::task::spawn_blocking(move || state.sessions.subagent_transcript(&id, &agent, window))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "找不到这个子代理".into()))
}
#[derive(Deserialize)]
struct UsageQuery {
    days: Option<u32>,
    /// 瀏覽器所在時區（比 UTC 快幾分鐘），用來切「今天」；沒有時用伺服器時區。
    tz: Option<i32>,
}
#[derive(Deserialize)]
struct SearchQuery {
    q: String,
    #[serde(default)]
    scope: Option<String>,
}

/// 在所有對話裡搜尋（提問與回覆，或改過的檔案）：見 search.rs。
async fn search(
    State(state): State<Arc<AppState>>,
    query: Result<Query<SearchQuery>, QueryRejection>,
) -> ApiResult<Json<crate::search::Results>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let text = query.q.trim().to_string();
    if text.chars().count() > 200 {
        return Err(ApiError::bad("搜索的字太长"));
    }
    let scope = match query.scope.as_deref() {
        Some("files") => crate::search::Scope::Files,
        _ => crate::search::Scope::Text,
    };
    tokio::task::spawn_blocking(move || crate::search::run(&state, &text, scope))
        .await
        .map(Json)
        .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "搜索失败".into()))
}

#[derive(Deserialize)]
struct FileQuery {
    path: String,
    /// 連結出自紀錄的哪一行：相對路徑照 CLI 當時的工作目錄找（見 preview.rs 的 locate）。
    uuid: Option<String>,
}

#[derive(Deserialize)]
struct FileSave {
    path: String,
    uuid: Option<String>,
    content: String,
    #[serde(default)]
    etag: String,
    #[serde(default)]
    force: bool,
    #[serde(default)]
    create: bool,
}

/// 編輯的檔案在哪裡、能寫在哪些目錄裡（會話的專案目錄與工作目錄，可能是 worktree）。
fn editable(
    state: &AppState,
    id: &str,
    path: &str,
    uuid: Option<&str>,
) -> ApiResult<(PathBuf, Vec<PathBuf>)> {
    use crate::preview::Host;
    let base = uuid.and_then(|uuid| state.cwd_of(id, uuid));
    let path = crate::preview::locate(&state.store, id, path, base.as_deref(), || {
        state.cwds_of(id)
    })
    .map_err(|error| ApiError(error.status(), error.message().into()))?;
    let roots: Vec<PathBuf> = state
        .sessions
        .project_path(id)
        .into_iter()
        .chain(state.sessions.work_dir(id).ok().flatten())
        .collect();
    Ok((path, roots))
}

/// 新建檔案的目標路徑與允許根目錄：相對路徑優先依 `uuid` 對應工作目錄，其次依會話目前工作目錄或專案目錄解析，
/// 不剝離結尾 `:行號`、亦不掃描整份歷史紀錄。
fn creatable(
    state: &AppState,
    id: &str,
    raw_path: &str,
    uuid: Option<&str>,
) -> ApiResult<(PathBuf, Vec<PathBuf>)> {
    use crate::preview::Host;
    if uuid::Uuid::parse_str(id).is_err() || state.store.session(id).is_err() {
        return Err(ApiError(StatusCode::NOT_FOUND, "会话不存在".into()));
    }
    let trimmed = raw_path.trim();
    if trimmed.is_empty() || trimmed.len() > 4096 || trimmed.contains('\0') {
        return Err(ApiError::bad("文件路径无效"));
    }
    let trimmed = trimmed.strip_prefix("file://").unwrap_or(trimmed);
    let roots: Vec<PathBuf> = state
        .sessions
        .project_path(id)
        .into_iter()
        .chain(state.sessions.work_dir(id).ok().flatten())
        .collect();
    let target = if let Some(rest) = trimmed.strip_prefix("~/") {
        let home = std::env::var_os("HOME")
            .filter(|h| !h.is_empty())
            .ok_or_else(|| ApiError::bad("文件路径无效"))?;
        PathBuf::from(home).join(rest)
    } else if std::path::Path::new(trimmed).is_absolute() {
        PathBuf::from(trimmed)
    } else {
        let base = uuid
            .and_then(|u| state.cwd_of(id, u))
            .or_else(|| state.sessions.work_dir(id).ok().flatten())
            .or_else(|| state.sessions.project_path(id))
            .ok_or_else(|| {
                ApiError(
                    StatusCode::NOT_FOUND,
                    "会话所属的项目不存在，请改用绝对路径".into(),
                )
            })?;
        base.join(trimmed)
    };
    Ok((target, roots))
}

fn edit_error(error: crate::edit::Error) -> axum::response::Response {
    use crate::edit::Error;
    let status = match &error {
        Error::Missing => StatusCode::NOT_FOUND,
        Error::Outside | Error::ReadOnly => StatusCode::FORBIDDEN,
        Error::NotFile | Error::Binary => StatusCode::UNSUPPORTED_MEDIA_TYPE,
        Error::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
        Error::Conflict(_) | Error::Exists => StatusCode::CONFLICT,
        Error::Io(_) => StatusCode::INTERNAL_SERVER_ERROR,
    };
    let mut body = json!({ "error": error.message() });
    if let Error::Conflict(etag) = &error {
        body["etag"] = json!(etag);
    }
    (status, Json(body)).into_response()
}

/// 檔案頁要編輯的檔案：原始內容（不截斷、不排版）與版本。
async fn file_open(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<FileQuery>, QueryRejection>,
) -> axum::response::Response {
    let Ok(Query(query)) = query else {
        return ApiError::bad("查询参数无效").into_response();
    };
    tokio::task::spawn_blocking(move || {
        let (path, roots) = match editable(&state, &id, &query.path, query.uuid.as_deref()) {
            Ok(found) => found,
            Err(error) => return error.into_response(),
        };
        match crate::edit::read(&path, &roots) {
            Ok(opened) => Json(json!({
                "path": path.to_string_lossy(),
                "content": opened.content,
                "etag": opened.etag,
                "readonly": opened.readonly,
            }))
            .into_response(),
            Err(error) => edit_error(error),
        }
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "读取失败".into()).into_response()
    })
}

/// 存回檔案頁編輯的內容（或以 `create: true` 新建檔案）；在你編輯時被改過（版本不同）回 409 與現在的版本，除非 `force`。
async fn file_save(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    body: Result<Json<FileSave>, axum::extract::rejection::JsonRejection>,
) -> axum::response::Response {
    let Ok(Json(save)) = body else {
        return ApiError::bad("请求格式无效").into_response();
    };
    tokio::task::spawn_blocking(move || {
        let resolved = if save.create {
            creatable(&state, &id, &save.path, save.uuid.as_deref())
        } else {
            editable(&state, &id, &save.path, save.uuid.as_deref())
        };
        let (path, roots) = match resolved {
            Ok(found) => found,
            Err(error) => return error.into_response(),
        };
        let outcome = if save.create {
            crate::edit::create(&path, &roots, &save.content)
        } else {
            crate::edit::write(&path, &roots, &save.content, &save.etag, save.force)
        };
        match outcome {
            Ok(etag) => {
                state.follows.notify_key(&format!("g:{id}"));
                state.follows.notify_key(&format!("w:{id}"));
                Json(json!({ "etag": etag })).into_response()
            }
            Err(error) => edit_error(error),
        }
    })
    .await
    .unwrap_or_else(|_| {
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "保存失败".into()).into_response()
    })
}

/// 實測的效能指標（設定 → 性能 → 实测指标，見 metrics.rs），加上回放留在記憶體裡的輸出。
async fn metrics_report(State(state): State<Arc<AppState>>) -> Json<Value> {
    Json(full_metrics(&state))
}

/// 設定「性能 → 实测指标」的內容（GET /metrics，與開著那一頁時事件連線推的一樣）。
pub fn full_metrics(state: &AppState) -> Value {
    let mut report = crate::metrics::metrics().report();
    let (sessions, replay) =
        state
            .sessions
            .live_runtimes()
            .iter()
            .fold((0u64, 0u64), |(count, bytes), runtime| {
                (
                    count + 1,
                    bytes + runtime.journal.lock().unwrap().memory_bytes(),
                )
            });
    report["replay"] = json!({ "sessions": sessions, "memory": replay });
    report
}

#[derive(Deserialize)]
struct RenderSamples {
    /// 收到到處理完（React 提交）。
    samples: Vec<f64>,
    /// 收到到畫完那一幀。
    #[serde(default)]
    paints: Vec<f64>,
}

/// 頁面回報的「收到到處理完、畫完」（毫秒），每種每次最多收 100 筆。
/// 頁面送來的診斷（手機上沒有開發者工具，只能這樣看）：寫進後端日誌（journalctl），每則最多 8 KB。
/// 有兩種（`kind`）：輸入卡在沒碰頁面時忽然失去焦點（composer-blur，iPhone 長按空白鍵移游標時鍵盤收起），
/// 鍵盤開著時整頁被拖動、外框一直重推（keyboard-pan，畫面抖動）。內容是事件的名稱、時間與尺寸，不含輸入的內容。
/// 也記進日誌（設定的「日志」頁，寫上是哪台裝置）。
async fn page_diagnostics(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Json(body): Json<Value>,
) -> StatusCode {
    let text = clip_utf8(body.to_string(), 8 * 1024);
    eprintln!("page diagnostics: {text}");
    if let Some(logs) = crate::logs::global() {
        let store = Arc::clone(&state.store);
        let device = tokio::task::spawn_blocking(move || store.credential_name(&credential))
            .await
            .ok()
            .flatten();
        logs.record(
            crate::logs::Level::Warn,
            crate::logs::Source::Page,
            device,
            format!("页面诊断：{text}"),
        );
    }
    StatusCode::NO_CONTENT
}

/// 截到最多 `limit` 位元組，不切在一個字的中間。
fn clip_utf8(mut text: String, limit: usize) -> String {
    if text.len() > limit {
        let mut end = limit;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}

async fn metrics_render(Json(body): Json<RenderSamples>) -> Json<Value> {
    let count = record_render(&body.samples, &body.paints);
    Json(json!({ "received": count }))
}

/// 記下頁面回報的渲染耗時（事件連線的 render 訊息也走這裡）；每種每次最多 100 筆。
pub fn record_render(samples: &[f64], paints: &[f64]) -> usize {
    let metrics = crate::metrics::metrics();
    let count = samples.len().min(100);
    for sample in samples.iter().take(100).filter(|value| value.is_finite()) {
        metrics.render_latency(*sample);
    }
    for sample in paints.iter().take(100).filter(|value| value.is_finite()) {
        metrics.paint_latency(*sample);
    }
    count
}

/// 方案額度的速度（額度小框的「照目前速度…」）與時間窗開始以來的花費：見 quota.rs、usage.rs。
async fn quota_report(State(state): State<Arc<AppState>>) -> Json<Value> {
    let windows = state.quota.report();
    let windows = tokio::task::spawn_blocking(move || {
        let native = &state.sessions.native;
        let now = crate::storage::now();
        windows
            .into_iter()
            .map(|window| {
                let Some(agent) = native.harness(&window.agent).map(|harness| harness.id()) else {
                    return window;
                };
                let Some(start) = window.starts_at else {
                    return window;
                };
                let spent = crate::usage::spend_since(
                    &native.harnesses,
                    agent,
                    start * 1000,
                    window.family(),
                    now,
                    &state.usage,
                );
                window.with_spent(spent)
            })
            .collect::<Vec<_>>()
    })
    .await
    .unwrap_or_default();
    Json(json!({ "windows": windows }))
}

async fn usage_report(
    State(state): State<Arc<AppState>>,
    query: Result<Query<UsageQuery>, QueryRejection>,
) -> ApiResult<Json<crate::usage::Report>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let days = query.days.unwrap_or(30).clamp(1, crate::usage::MAX_DAYS);
    let zone = match query.tz.filter(|minutes| minutes.abs() <= 14 * 60) {
        Some(minutes) => crate::usage::Zone::Fixed(minutes * 60),
        None => crate::usage::Zone::Local,
    };
    tokio::task::spawn_blocking(move || {
        let native = &state.sessions.native;
        crate::usage::report_in(
            zone,
            &native.harnesses,
            days,
            crate::storage::now(),
            &state.usage,
        )
    })
    .await
    .map(Json)
    .map_err(ApiError::bad)
}
#[derive(Deserialize)]
struct MediaScope {
    id: String,
    agent: Option<String>,
}

async fn subagent_locate(
    State(state): State<Arc<AppState>>,
    Path((id, agent)): Path<(String, String)>,
    Json(request): Json<crate::preview::CreateRequest>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        let (harness, record) = state
            .sessions
            .media_record(&id, Some(&agent))
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "找不到这个子代理的记录".into()))?;
        let base = request.base(|anchor| harness.cwd_at(&record, anchor));
        let path =
            crate::preview::locate(&state.store, &id, &request.path, base.as_deref(), || {
                harness.cwds(&record)
            })
            .map_err(|error| ApiError(error.status(), error.message().into()))?;
        Ok(Json(json!({
            "path": crate::winpath::strip_verbatim_path(path.canonicalize().unwrap_or(path))
        })))
    })
    .await
    .map_err(ApiError::bad)?
}

#[derive(Deserialize)]
struct ImageQuery {
    uuid: String,
    tool: Option<String>,
    #[serde(default)]
    index: usize,
    /// 回覆裡 Markdown 圖片的路徑（`![說明](路徑)`）：取那個本機圖檔，不取內嵌的圖。
    src: Option<String>,
    /// 縮圖：縮進這麼寬、這麼高的框（像素）。沒給就是原圖（點開看圖時）。
    w: Option<u32>,
    h: Option<u32>,
}
/// 對話紀錄裡的一張圖（你貼的圖、工具結果裡的截圖、回覆裡引用的圖檔），直接在對話視圖顯示。
async fn transcript_image(
    State(state): State<Arc<AppState>>,
    Path(scope): Path<MediaScope>,
    query: Result<Query<ImageQuery>, QueryRejection>,
) -> Result<axum::response::Response, ApiError> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    // 紀錄裡內嵌的圖不會變，快取一天；引用的圖檔可能被重新產生，只快取十分鐘。
    let cache = if query.src.is_some() {
        "private, max-age=600"
    } else {
        "private, max-age=86400"
    };
    let thumbnail = (query.w.is_some() || query.h.is_some()).then(|| {
        let side = |value: Option<u32>| value.unwrap_or(4096).clamp(32, 4096);
        (side(query.w), side(query.h))
    });
    let thumbs = Arc::clone(&state);
    let image = tokio::task::spawn_blocking(move || {
        // 哪一行的第幾張照 CLI 的紀錄外掛找（Codex 的 uuid 是那一行的位置 `@位置`）；上傳的圖從會話的專案
        // 目錄讀。
        let (harness, path) = state
            .sessions
            .media_record(&scope.id, scope.agent.as_deref())?;
        let project = if scope.agent.is_some()
            && query
                .src
                .as_deref()
                .is_some_and(|src| std::path::Path::new(src).is_relative())
        {
            harness.cwd_at(&path, &query.uuid)
        } else {
            None
        }
        .or_else(|| state.sessions.project_path(&scope.id));
        harness.image(
            &path,
            &crate::harness::ImageRequest {
                anchor: &query.uuid,
                tool: query.tool.as_deref(),
                index: query.index,
                src: query.src.as_deref(),
                project: project.as_deref(),
            },
        )
    })
    .await
    .map_err(ApiError::bad)?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "找不到这张图片".into()))?;
    let image = match thumbnail {
        Some((width, height)) => {
            tokio::task::spawn_blocking(move || thumbs.images.thumbnail(image, width, height))
                .await
                .map_err(ApiError::bad)?
        }
        None => image,
    };
    Ok((
        [
            (axum::http::header::CONTENT_TYPE, image.mime),
            (axum::http::header::CACHE_CONTROL, cache),
            (
                axum::http::header::HeaderName::from_static("x-content-type-options"),
                "nosniff",
            ),
        ],
        image.bytes,
    )
        .into_response())
}
#[derive(Deserialize)]
struct SessionUsageQuery {
    /// 同 `UsageQuery::tz`。要與用量統計送一樣的值：兩者共用快取，換時區會整個重新解析。
    tz: Option<i32>,
}
async fn session_usage(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<SessionUsageQuery>, QueryRejection>,
) -> ApiResult<Json<crate::usage::SessionReport>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    tokio::task::spawn_blocking(move || session_report(&state, &id, query.tz))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))
}
/// 會話到目前的用量（依 API 標價估算的花費與 token 數）：一般請求與事件連線推送共用。
/// `tz` 是時區（分鐘），跟用量統計送一樣的值才共用快取；會話不存在時傳回 `None`。
pub(crate) fn session_report(
    state: &AppState,
    id: &str,
    tz: Option<i32>,
) -> anyhow::Result<Option<crate::usage::SessionReport>> {
    let zone = match tz.filter(|minutes| minutes.abs() <= 14 * 60) {
        Some(minutes) => crate::usage::Zone::Fixed(minutes * 60),
        None => crate::usage::Zone::Local,
    };
    let Some((agent, ids)) = state.sessions.usage_targets(id)? else {
        return Ok(None);
    };
    // 只有讀得到紀錄的 CLI（有紀錄外掛的）有用量；其他 CLI 與還沒對上對話的會話得到空的報告。
    let native = &state.sessions.native;
    let agent = native.harness(&agent).map(|harness| harness.id());
    let wanted = agent
        .map(|agent| ids.into_iter().map(|id| (agent, id)).collect::<Vec<_>>())
        .unwrap_or_default();
    Ok(Some(crate::usage::session_report(
        zone,
        &native.harnesses,
        &wanted,
        crate::storage::now(),
        &state.usage,
    )))
}
#[derive(Deserialize)]
struct RenameRequest {
    name: Option<String>,
}
async fn rename_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<RenameRequest>,
) -> ApiResult<Json<Value>> {
    state
        .sessions
        .rename(&id, request.name.as_deref())
        .map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
/// 你看過這個會話了（任何一台裝置都算），清掉「有新回复」；DELETE 是「标为未读」。
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApproveBody {
    decision: String,
    /// 拒絕時你說的該怎麼做（「拒绝并说明」）：CLI 不停下，帶著這段話接著做。
    #[serde(default)]
    message: Option<String>,
    /// 回答提問（decision 是 answer）：題目原文對到答案（多選的是選了哪些）。
    #[serde(default)]
    answers: Option<serde_json::Map<String, Value>>,
    /// 終端畫面審批可指定原生選項索引（0-based）；未提供時依 decision 對應角色。
    #[serde(default)]
    option_index: Option<usize>,
    /// 終端畫面審批選擇會寫入永久設定（`Persist`）的選項時，須由前端明示確認。
    #[serde(default)]
    allow_persist: bool,
    /// 當前頁面的非公開輸入權識別（與團隊發送接口及終端串流一致）。
    #[serde(default)]
    page: Option<String>,
    /// 當前頁面的控制權擁有者鍵（與團隊發送接口一致）。
    #[serde(default)]
    owner_key: Option<String>,
}

/// 你在網頁上回應權限請求（見 approvals.rs）：允许、本会话都允许、拒绝（可附上說明）、在终端里选，
/// 或回答 CLI 的提問。409 回應區分錯誤碼，供前端分辨已處理、提示已變化、須交回終端與輸入權不足。
async fn approve(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, approval)): Path<(String, String)>,
    Json(body): Json<ApproveBody>,
) -> ApiResult<Response> {
    let decision = crate::approvals::Decision::parse(&body.decision)
        .ok_or_else(|| ApiError::bad("不认得的选择"))?;
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()))?;
    let state_for_auth = Arc::clone(&state);
    let option_index = body.option_index;
    let allow_persist = body.allow_persist;
    let message = body.message;
    let answers = body.answers;
    let page = body.page;
    let owner_key = body.owner_key;
    let credential_id = credential.id.clone();
    let result = tokio::task::spawn_blocking(move || {
        crate::approvals::answer_with_auth(
            &state_for_auth.store,
            &runtime,
            &approval,
            decision,
            message.as_deref(),
            answers.as_ref(),
            option_index,
            allow_persist,
            Some(crate::approvals::ApprovalAuth {
                sessions: &state_for_auth.sessions,
                credential_id: &credential_id,
                page: page.as_deref(),
                owner_key: owner_key.as_deref(),
            }),
        )
    })
    .await
    .map_err(|_| ApiError::bad("处理审批请求失败，请重试"))?;
    let coded = |status: StatusCode, code: &str, error: String| -> Response {
        (status, Json(json!({ "code": code, "error": error }))).into_response()
    };
    match result {
        Ok(()) => {
            // Codex 的提問卡與終端畫面審批直接同步收場，立即推給網頁與團隊。
            state.sessions.changed.notify_waiters();
            Ok((StatusCode::OK, Json(json!({ "ok": true }))).into_response())
        }
        Err(crate::approvals::AnswerError::Invalid(reason)) => {
            Ok(coded(StatusCode::BAD_REQUEST, "invalid_request", reason))
        }
        Err(crate::approvals::AnswerError::Gone) => Ok(coded(
            StatusCode::CONFLICT,
            "approval_already_handled",
            "这个请求已经处理过了（可能已在终端里选择）".into(),
        )),
        Err(crate::approvals::AnswerError::InProgress) => Ok(coded(
            StatusCode::CONFLICT,
            "approval_in_progress",
            "这个请求正在处理中，请勿重复操作".into(),
        )),
        Err(crate::approvals::AnswerError::Stale(reason)) => {
            state.sessions.changed.notify_waiters();
            Ok(coded(
                StatusCode::CONFLICT,
                "approval_prompt_changed",
                reason,
            ))
        }
        Err(crate::approvals::AnswerError::Uncertain(reason)) => {
            state.sessions.changed.notify_waiters();
            Ok(coded(
                StatusCode::CONFLICT,
                "approval_terminal_required",
                reason,
            ))
        }
        Err(crate::approvals::AnswerError::InputControl(reason)) => Ok(coded(
            StatusCode::CONFLICT,
            "input_control_required",
            reason,
        )),
        Err(crate::approvals::AnswerError::TerminalBusy(reason)) => {
            Ok(coded(StatusCode::CONFLICT, "terminal_input_busy", reason))
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScreenInputBody {
    /// 卡片上顯示的那一份等待區域的指紋與代數（會話串流 `screen` 訊息的 `fingerprint`、`generation`）。
    fingerprint: String,
    generation: u64,
    /// 按的鍵（`screen` 訊息的 `keys` 裡的一個），與 `text` 二選一。
    #[serde(default)]
    key: Option<String>,
    /// 要輸入的文字（不含換行與控制字元，不自動按 Enter）；與 `choice` 一起送時是那個選項要先輸入的文字。
    #[serde(default)]
    text: Option<String>,
    /// 卡片上的選項（`screen` 訊息的 `choices.options` 的索引）：執行內核照當下畫面送出整組按鍵。
    #[serde(default)]
    choice: Option<usize>,
    #[serde(default)]
    page: Option<String>,
    #[serde(default)]
    owner_key: Option<String>,
}

/// 退路卡片上按的一個鍵或一段文字（見 `approvals::send_screen_input`）：格式先驗，再核對這個會話的輸入權與畫面的指紋、
/// 代數，畫面已變時不送。
async fn screen_input(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    Json(body): Json<ScreenInputBody>,
) -> ApiResult<Response> {
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()))?;
    if body.choice.is_some() {
        if body.key.is_some() {
            return Err(ApiError::bad("选项不能与按键一起发送"));
        }
    } else if body.key.is_some() == body.text.is_some() {
        return Err(ApiError::bad("请指定一个按键或一段文字"));
    }
    let state_for_auth = Arc::clone(&state);
    let credential_id = credential.id.clone();
    let result = tokio::task::spawn_blocking(move || {
        let input = match (body.choice, &body.key, &body.text) {
            (Some(index), _, text) => crate::approvals::ScreenInput::Choice {
                index,
                text: text.as_deref(),
            },
            (None, Some(key), _) => crate::approvals::ScreenInput::Key(key),
            (None, _, Some(text)) => crate::approvals::ScreenInput::Text(text),
            _ => unreachable!(),
        };
        crate::approvals::send_screen_input(
            &runtime,
            &body.fingerprint,
            body.generation,
            input,
            Some(crate::approvals::ApprovalAuth {
                sessions: &state_for_auth.sessions,
                credential_id: &credential_id,
                page: body.page.as_deref(),
                owner_key: body.owner_key.as_deref(),
            }),
        )
    })
    .await
    .map_err(|_| ApiError::bad("发送按键失败，请重试"))?;
    let (status, code, error) = screen_input_reply(result);
    // 送出了（畫面之後會換代）或畫面已變、已不在等你：馬上推送，頁面拿到最新的一份。
    if code.is_none() || matches!(code, Some("screen_changed" | "screen_not_waiting")) {
        state.sessions.changed.notify_waiters();
    }
    Ok(match code {
        None => (status, Json(json!({ "ok": true }))).into_response(),
        Some(code) => (status, Json(json!({ "code": code, "error": error }))).into_response(),
    })
}

/// 送鍵結果對應的狀態碼與代碼（頁面照代碼寫原因，見用戶端 approval_flow.dart 的 `screenInputFailure`）。
fn screen_input_reply(
    result: Result<(), crate::approvals::AnswerError>,
) -> (StatusCode, Option<&'static str>, String) {
    use crate::approvals::AnswerError;
    match result {
        Ok(()) => (StatusCode::OK, None, String::new()),
        Err(AnswerError::Invalid(reason)) => {
            (StatusCode::BAD_REQUEST, Some("invalid_request"), reason)
        }
        Err(AnswerError::Gone) => (
            StatusCode::CONFLICT,
            Some("screen_not_waiting"),
            "终端已不在等待操作".into(),
        ),
        Err(AnswerError::InProgress) => (
            StatusCode::CONFLICT,
            Some("approval_in_progress"),
            "正在处理卡片上的选择，请稍后重试".into(),
        ),
        Err(AnswerError::Stale(reason)) => (StatusCode::CONFLICT, Some("screen_changed"), reason),
        Err(AnswerError::Uncertain(reason)) => (
            StatusCode::CONFLICT,
            Some("approval_terminal_required"),
            reason,
        ),
        Err(AnswerError::InputControl(reason)) => {
            (StatusCode::CONFLICT, Some("input_control_required"), reason)
        }
        Err(AnswerError::TerminalBusy(reason)) => {
            (StatusCode::CONFLICT, Some("terminal_input_busy"), reason)
        }
    }
}

/// 啟動時的信任畫面：你在對話頁按「信任这个文件夹」，替你在終端裡選信任的那一項（確認游標停在那一項才
/// 按回車，見 `Runtime::accept_startup`）。因替使用者在終端按鍵，照輸入權核對。
async fn trust_folder(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<Value>, Response> {
    accept_startup(
        state,
        credential,
        id,
        headers,
        body,
        crate::startup::Prompt::Trust,
    )
    .await
}

/// 對話頁上的「信任并继续」：CLI 啟動時問要不要信任 Tap-Code 掛的 hook（Codex，見 `Runtime::accept_startup`）。
/// 因替使用者在終端按鍵，照輸入權核對。
async fn trust_hooks(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<Value>, Response> {
    accept_startup(
        state,
        credential,
        id,
        headers,
        body,
        crate::startup::Prompt::Hooks,
    )
    .await
}

async fn accept_startup(
    state: Arc<AppState>,
    credential: Credential,
    id: String,
    headers: HeaderMap,
    body: axum::body::Bytes,
    prompt: crate::startup::Prompt,
) -> Result<Json<Value>, Response> {
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()).into_response())?;
    let identity = parse_input_identity(&body);
    let result: Result<(), Response> = tokio::task::spawn_blocking(move || {
        if let Err(denial_resp) = require_input(
            &runtime,
            &credential,
            &headers,
            identity.page.as_deref(),
            identity.owner_key.as_deref(),
        ) {
            // 統籌頁直接點成員的「信任此文件夹」／「信任并继续」時，成員會話可能被另一台握著或保留給已關閉頁面；
            // 比照終端畫面審批（`check_screen_input_auth`），改依團隊統籌會話的輸入權核對放行。
            if crate::teams::verify_member_approval_input(
                &state.store,
                &state.sessions,
                &id,
                &credential.id,
                identity.page.as_deref(),
                identity.owner_key.as_deref(),
            )
            .is_err()
            {
                return Err(denial_resp);
            }
        }
        runtime
            .accept_startup(prompt)
            .map_err(|error| ApiError::bad(error).into_response())
    })
    .await
    .map_err(|_| ApiError::bad("未能选择，请在终端中选择").into_response())?;
    result?;
    Ok(Json(json!({ "ok": true })))
}

async fn seen_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    mark_seen(&state, &id, false)
}
async fn unseen_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    mark_seen(&state, &id, true)
}
fn mark_seen(state: &AppState, id: &str, unread: bool) -> ApiResult<Json<Value>> {
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不在运行".into()))?;
    runtime.mark_seen(unread);
    state.sessions.changed.notify_waiters();
    Ok(Json(json!({"ok":true})))
}

/// 置頂（各裝置共用）。
async fn pin_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state.sessions.pin(&id, true).map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
async fn unpin_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state.sessions.pin(&id, false).map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
/// 隱藏（各裝置共用）：不在會話欄裡顯示，紀錄留著、可以取消隱藏；仍在執行的會話先結束進程。
async fn hide_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state.sessions.hide(&id, true).map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
async fn unhide_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state.sessions.hide(&id, false).map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
/// 一次最多處理幾個會話（清單本身最多也只列 1000 個）。
const BATCH_LIMIT: usize = 500;
#[derive(Deserialize)]
struct BatchRequest {
    action: BatchAction,
    ids: Vec<String>,
}
/// 會話欄選了多個會話之後一次處理：個別失敗不影響其他的，回傳成功與失敗的會話。
async fn batch_sessions(
    State(state): State<Arc<AppState>>,
    Json(request): Json<BatchRequest>,
) -> ApiResult<Json<BatchOutcome>> {
    if request.ids.len() > BATCH_LIMIT {
        return Err(ApiError::bad(format!("一次最多处理 {BATCH_LIMIT} 个会话")));
    }
    tokio::task::spawn_blocking(move || state.sessions.batch(request.action, &request.ids))
        .await
        .map(Json)
        .map_err(ApiError::bad)
}
/// 一句話都還沒說的新會話：刪掉（你離開它時，前端呼叫）；有內容時不動。
async fn discard_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let discarded = tokio::task::spawn_blocking(move || state.sessions.discard_if_blank(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({ "discarded": discarded })))
}

async fn delete_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.sessions.delete(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
fn project_dir(state: &AppState, id: &str) -> ApiResult<PathBuf> {
    state
        .store
        .projects()
        .map_err(ApiError::bad)?
        .into_iter()
        .find(|project| project.id == id)
        .map(|project| PathBuf::from(project.path))
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "项目不存在".into()))
}

#[derive(Deserialize)]
struct SessionScope {
    /// 帶上會話時改看它的工作目錄（在自己的 worktree 裡工作時是 worktree）。
    session: Option<String>,
}

/// 專案目錄；帶 `session` 時改用那個會話的工作目錄（會話要屬於這個專案）。
fn scoped_dir(state: &AppState, id: &str, session: Option<&str>) -> ApiResult<PathBuf> {
    let Some(session) = session.filter(|session| !session.is_empty()) else {
        return project_dir(state, id);
    };
    let gone = || ApiError(StatusCode::NOT_FOUND, "会话不存在".into());
    if !state
        .store
        .session(session)
        .is_ok_and(|info| info.project_id == id)
    {
        return Err(gone());
    }
    state
        .sessions
        .work_dir(session)
        .map_err(ApiError::bad)?
        .ok_or_else(gone)
}

/// 專案工作目錄的 git 狀態（唯讀）：分支、與上游的差距、改了哪些檔案。不是倉庫時 repo 為 false。
async fn git_status(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(scope): Query<SessionScope>,
) -> ApiResult<Json<crate::git::Status>> {
    let dir = scoped_dir(&state, &id, scope.session.as_deref())?;
    Ok(Json(crate::git::status(&dir).await.map_err(ApiError::bad)?))
}

/// 「对比分支」：這個分支相對預設分支分岔點的改動（唯讀）；沒有可以比較的分支時是 null。
async fn git_branch(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(scope): Query<SessionScope>,
) -> ApiResult<Json<Option<crate::git::BranchChanges>>> {
    let dir = scoped_dir(&state, &id, scope.session.as_deref())?;
    Ok(Json(crate::git::branch(&dir).await.map_err(ApiError::bad)?))
}

/// 專案的檔案清單（唯讀）：右側「文件」的檔案樹與搜尋。
async fn project_files(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(scope): Query<SessionScope>,
) -> ApiResult<Json<crate::files::Listing>> {
    let dir = scoped_dir(&state, &id, scope.session.as_deref())?;
    Ok(Json(crate::files::list(&dir).await.map_err(ApiError::bad)?))
}

#[derive(Deserialize)]
struct DiffQuery {
    path: String,
    /// `branch`：對預設分支的分岔點；省略時對 HEAD。
    base: Option<String>,
    /// 同 `SessionScope`。
    session: Option<String>,
}

/// 一個改動檔案的 diff（只限改動清單裡的檔案）：預設相對 HEAD，`base=branch` 時相對分岔點。
async fn git_diff(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<DiffQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("缺少文件路径"))?;
    let dir = scoped_dir(&state, &id, query.session.as_deref())?;
    let (text, truncated) = match query.base.as_deref() {
        Some("branch") => crate::git::branch_diff(&dir, &query.path).await,
        _ => crate::git::diff(&dir, &query.path).await,
    }
    .map_err(ApiError::bad)?;
    Ok(Json(json!({"text": text, "truncated": truncated})))
}

#[derive(Deserialize)]
struct UploadQuery {
    name: String,
}

/// 上傳給 CLI 看的檔案：存進會話專案的 `.tap-code/uploads/`，傳回路徑讓輸入卡引用。
async fn upload(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<UploadQuery>, QueryRejection>,
    body: axum::body::Bytes,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("缺少文件名"))?;
    let saved = tokio::task::spawn_blocking(move || {
        let project = state
            .sessions
            .project_path(&id)
            .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))?;
        crate::uploads::save(&project, &query.name, &body).map_err(ApiError::bad)
    })
    .await
    .map_err(ApiError::bad)??;
    Ok(Json(json!({
        "path": saved.path.to_string_lossy(),
        "relative": saved.relative,
    })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QueueRequest {
    text: String,
    /// 送出的頁面是哪一頁（會話串流登入時的 `page`、`ownerKey`）：照它核對輸入權（見 `require_input`）。更新前的用戶端不帶。
    #[serde(default)]
    page: Option<String>,
    #[serde(default)]
    owner_key: Option<String>,
}

/// 只帶頁面識別碼的請求內容（現在插入、重送；沒有內容時當成沒帶）。
#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct InputIdentity {
    #[serde(default)]
    page: Option<String>,
    #[serde(default)]
    owner_key: Option<String>,
}

/// 寬容解析可選的頁面識別碼（現在插入、重送、刪除、信任畫面）：空內容、空 JSON 或非 JSON 皆視為未帶識別碼，
/// 避免既有用戶端與腳本（例如 `curl -d ''` 或不帶內容的 JSON 請求）收到 400／415。
fn parse_input_identity(body: &[u8]) -> InputIdentity {
    if body.is_empty() {
        return InputIdentity::default();
    }
    serde_json::from_slice(body).unwrap_or_default()
}

/// 僅在帶有中轉標頭（`x-tap-code-relay: 1`）時採信 `x-tap-code-relay-device`，與 `stream.rs` 一致。
/// 瀏覽器直連不可自訂此標頭；無論中轉以配對裝置憑據或訪問憑據連上，都能依原裝置識別分開各台裝置。
fn verified_relay_device(headers: &HeaderMap) -> Option<&str> {
    let relayed = headers
        .get(crate::memory_guard::api::RELAY_HEADER)
        .and_then(|value| value.to_str().ok())
        == Some("1");
    relayed
        .then(|| {
            headers
                .get(crate::servers::RELAY_DEVICE)
                .and_then(|value| value.to_str().ok())
        })
        .flatten()
}

fn input_control_conflict(denial: crate::sessions::LeaderControlDenial) -> Response {
    (
        StatusCode::CONFLICT,
        Json(json!({"code": "input_control_required", "error": denial.message()})),
    )
        .into_response()
}

/// 經 HTTP 寫進 CLI 的請求照會話的輸入權核對（見 `Runtime::verify_http_input`）：別台握著輸入權時回 409
/// `input_control_required`，跟審批與退路卡片按鍵同一個代碼。經中轉來的請求另照中轉帶的原裝置識別核對。
pub(crate) fn require_input(
    runtime: &Runtime,
    credential: &Credential,
    headers: &HeaderMap,
    page: Option<&str>,
    owner_key: Option<&str>,
) -> Result<(), Response> {
    let relay_device = verified_relay_device(headers);
    runtime
        .verify_http_input(crate::sessions::HttpInputAuth {
            credential_id: &credential.id,
            relay_device,
            page,
            owner_key,
        })
        .map_err(input_control_conflict)
}

/// 在持著 `controller` 鎖的同一臨界區內核對輸入權並執行佇列變更，避免核對後與寫入之間被另一台接管。
fn with_http_input<T>(
    runtime: &Runtime,
    credential: &Credential,
    headers: &HeaderMap,
    page: Option<&str>,
    owner_key: Option<&str>,
    work: impl FnOnce() -> T,
) -> Result<T, Response> {
    let relay_device = verified_relay_device(headers);
    runtime
        .with_http_input(
            crate::sessions::HttpInputAuth {
                credential_id: &credential.id,
                relay_device,
                page,
                owner_key,
            },
            work,
        )
        .map_err(input_control_conflict)
}

/// 執行中的 Claude Code／Codex 會話才有佇列。
fn queue_runtime(state: &AppState, id: &str) -> ApiResult<Arc<Runtime>> {
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(id)
        .cloned()
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))?;
    let info = runtime.info.lock().unwrap().clone();
    if info.status != "running" {
        return Err(ApiError(StatusCode::CONFLICT, "会话已结束".into()));
    }
    // 看得出忙閒的 CLI（紀錄外掛看得出來的）才能排隊：不然不知道什麼時候送。
    let tracked = state
        .sessions
        .native
        .harness(&info.agent)
        .is_some_and(|harness| harness.tracks_state());
    if !tracked {
        return Err(ApiError::bad("该会话不支持排队（无法判断 CLI 是否空闲）"));
    }
    Ok(runtime)
}

fn queue_gone() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "这条消息已经发出或删除".into())
}

/// 佇列隨會話快照推送：改了就喚醒工作區事件，各頁面馬上看到。
fn queue_changed(state: &AppState, runtime: &Runtime) {
    runtime.touch();
    state.sessions.changed.notify_waiters();
}

/// 統籌會話「现在开始统筹」：不等各方案做完，現在就把等著的那段話排進佇列（見 `queue::release_briefs`）。
async fn start_brief(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state.sessions.start_brief(&id).map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}

/// CLI 正在忙時送出的訊息先排隊，這一輪結束再送（見 `queue`）。
async fn queue_add(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    headers: HeaderMap,
    Json(request): Json<QueueRequest>,
) -> Result<Json<Queued>, Response> {
    let runtime = queue_runtime(&state, &id).map_err(IntoResponse::into_response)?;
    // 排進來的這一則之後會寫進 CLI：在 controller 鎖內核對輸入權並入列，跟直接送出一致。
    let item = with_http_input(
        &runtime,
        &credential,
        &headers,
        request.page.as_deref(),
        request.owner_key.as_deref(),
        || runtime.queue.lock().unwrap().push(&request.text, now()),
    )?
    .map_err(|error| ApiError::bad(error).into_response())?;
    queue_changed(&state, &runtime);
    Ok(Json(item))
}

async fn queue_edit(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, item)): Path<(String, String)>,
    headers: HeaderMap,
    Json(request): Json<QueueRequest>,
) -> Result<Response, Response> {
    let runtime = queue_runtime(&state, &id).map_err(IntoResponse::into_response)?;
    // 修改待發送內容同樣會把新文字寫進 CLI：與排入同樣在鎖內核對輸入權。
    let result = with_http_input(
        &runtime,
        &credential,
        &headers,
        request.page.as_deref(),
        request.owner_key.as_deref(),
        || runtime.queue.lock().unwrap().edit(&item, &request.text),
    )?;
    match result {
        Ok(true) => {
            queue_changed(&state, &runtime);
            Ok((StatusCode::OK, Json(json!({"ok":true}))).into_response())
        }
        Ok(false) => Err(queue_gone().into_response()),
        Err(error) if error.is::<crate::queue::EditTeamMessage>() => Ok((
            StatusCode::CONFLICT,
            Json(json!({"code":"team_message_readonly","error":error.to_string()})),
        )
            .into_response()),
        Err(error) => Err(ApiError::bad(error).into_response()),
    }
}

async fn queue_remove(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, item)): Path<(String, String)>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<Value>, Response> {
    let runtime = queue_runtime(&state, &id).map_err(IntoResponse::into_response)?;
    let identity = parse_input_identity(&body);
    // 佇列刪除與排入／修改一致核對輸入權，避免非持有者刪掉持有者排好的訊息。
    with_http_input(
        &runtime,
        &credential,
        &headers,
        identity.page.as_deref(),
        identity.owner_key.as_deref(),
        || runtime.queue.lock().unwrap().remove(&item),
    )?
    .map_err(|error| ApiError(StatusCode::CONFLICT, error.to_string()).into_response())?
    .ok_or_else(|| queue_gone().into_response())?;
    queue_changed(&state, &runtime);
    Ok(Json(json!({"ok":true})))
}

/// 目標與驗收（見 review.rs）：回傳改好之後的整份，頁面也會從會話快照收到。
async fn set_goal(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(input): Json<crate::review::GoalInput>,
) -> ApiResult<Json<crate::review::Review>> {
    review_change(&state, &id, move |review| review.set_goal(input, now()))
}

async fn clear_goal(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<crate::review::Review>> {
    review_change(&state, &id, |review| {
        review.goal = None;
        Ok(())
    })
}

#[derive(Deserialize)]
struct CheckRequest {
    done: bool,
}

async fn check_condition(
    State(state): State<Arc<AppState>>,
    Path((id, condition)): Path<(String, String)>,
    Json(request): Json<CheckRequest>,
) -> ApiResult<Json<crate::review::Review>> {
    review_change(&state, &id, move |review| {
        if !review.check(&condition, request.done, now()) {
            anyhow::bail!("找不到这条完成条件（可能已在别的设备上改过）");
        }
        Ok(())
    })
}

fn review_change(
    state: &AppState,
    id: &str,
    change: impl FnOnce(&mut crate::review::Review) -> anyhow::Result<()>,
) -> ApiResult<Json<crate::review::Review>> {
    state
        .sessions
        .update_review(id, change)
        .map(|(_, review)| Json(review))
        .map_err(ApiError::bad)
}

/// 傳送失敗的那一則重新排隊（照順序等 CLI 空下來再送）。可能寫進了一部分的，頁面先請你確認。
async fn queue_retry(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, item)): Path<(String, String)>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<Value>, Response> {
    let runtime = queue_runtime(&state, &id).map_err(IntoResponse::into_response)?;
    let identity = parse_input_identity(&body);
    let found = with_http_input(
        &runtime,
        &credential,
        &headers,
        identity.page.as_deref(),
        identity.owner_key.as_deref(),
        || runtime.queue.lock().unwrap().retry(&item),
    )?
    .map_err(|error| ApiError(StatusCode::CONFLICT, error.to_string()).into_response())?;
    if !found {
        return Err(queue_gone().into_response());
    }
    queue_changed(&state, &runtime);
    Ok(Json(json!({"ok":true})))
}

/// 不等這一輪結束，現在就送進 CLI：Claude Code 與 Codex 都會在下一次工具呼叫後
/// 把它插入當前回合（CLI 正好空著時就直接開始新的一輪）。
async fn queue_send(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, item)): Path<(String, String)>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<Value>, Response> {
    let runtime = queue_runtime(&state, &id).map_err(IntoResponse::into_response)?;
    // 現在就寫進 CLI：只有握著輸入權的頁面能插入。
    let identity = parse_input_identity(&body);
    require_input(
        &runtime,
        &credential,
        &headers,
        identity.page.as_deref(),
        identity.owner_key.as_deref(),
    )?;
    tokio::task::spawn_blocking(move || {
        let waiting = || {
            ApiError(
                StatusCode::CONFLICT,
                "CLI 正在等你回应，先处理完再插入".into(),
            )
        };
        if crate::queue::input_state(&state.sessions, &runtime) == CliState::Waiting {
            return Err(waiting());
        }
        let (item, original) = {
            let mut queue = runtime.queue.lock().unwrap();
            let original = queue
                .items()
                .iter()
                .find(|entry| entry.id == item)
                .cloned()
                .ok_or_else(queue_gone)?;
            let item = queue
                .start(&item)
                .map_err(|error| ApiError(StatusCode::CONFLICT, error.to_string()))?
                .ok_or_else(queue_gone)?;
            (item, original)
        };
        // 等輸入權期間也可能出現提問；這時還原此項原本的佇列狀態。
        if !crate::queue::steer(&state, &runtime, &item)
            .map_err(|failure| ApiError(StatusCode::INTERNAL_SERVER_ERROR, failure.message()))?
        {
            runtime
                .queue
                .lock()
                .unwrap()
                .restore_started(original)
                .map_err(|error| ApiError(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))?;
            queue_changed(&state, &runtime);
            return Err(waiting());
        }
        Ok(Json(json!({"ok":true})))
    })
    .await
    .map_err(|error| ApiError::bad(error).into_response())?
    .map_err(IntoResponse::into_response)
}

#[derive(Deserialize)]
struct HistoryQuery {
    #[serde(rename = "projectId")]
    project_id: Option<String>,
    agent: Option<String>,
}

/// 解析此 CLI 預設配置目前指向的目標（純本機判斷，不發起任何網路請求或子程序）。
fn default_profile_target(
    state: &AppState,
    cli: &dyn crate::harness::cli::Cli,
    id: &str,
) -> Option<(crate::agents::probe::Target, crate::agents::Profile)> {
    let profile = state.sessions.profiles(id).ok()?.pick(None).clone();
    let settings = cli.settings_env(&state.sessions.native);
    let lookup = |name: &str| -> Option<String> {
        settings
            .iter()
            .find(|(key, value)| key == name && !value.trim().is_empty())
            .map(|(_, value)| value.clone())
            .or_else(|| {
                profile
                    .env
                    .iter()
                    .find(|var| var.name == name)
                    .map(|var| var.value.clone())
            })
            .or_else(|| std::env::var(name).ok())
    };
    let target = cli.probe_target(&state.sessions.native, &profile.args, &lookup);
    Some((target, profile))
}

/// 組合單一 CLI 的完整本機模型目錄（零網路、零子程序）：中轉持久快取 → CLI 本機檔案 → 會話被動採集 →
/// 公開／內建清單 → 使用者自訂模型。
fn build_agent_models_payload(state: &AppState, id: &str) -> Value {
    let Some(cli) = crate::harness::cli::of(id) else {
        return json!({ "models": [] });
    };
    let native = &state.sessions.native;
    let cached = crate::models::load_cached(&state.store, id);
    let local = cli.cached_models(native);
    let observed = crate::models::load_observed(&state.store, id);
    let installed_version = state.sessions.cached_cli_version(id);
    let manifest = crate::models::manifest_models(id, installed_version.as_deref());
    let custom = crate::models::load_custom(&state.store, id);
    let cached_count = cached.models.len();
    let observed_count = observed.len();
    let models = crate::models::merge_catalog(cached.models, local, observed, manifest, &custom);
    cli.remember_models(&models);
    let defaults = cli.model_defaults(native);

    let (is_relay, endpoint) = match default_profile_target(state, cli, id) {
        Some((crate::agents::probe::Target::Listing { base, .. }, _))
            if !crate::agents::probe::is_official_host(&base) =>
        {
            (true, Some(crate::agents::probe::host(&base)))
        }
        _ => (false, None),
    };
    let source = if cached_count > 0 {
        cached.source.unwrap_or_else(|| "relay".into())
    } else {
        "local".into()
    };

    json!({
        "models": models,
        "default": defaults,
        "defaults": defaults,
        "meta": {
            "source": source,
            "updatedAt": cached.updated_at,
            "cachedCount": cached_count,
            "observedCount": observed_count,
            "customModels": custom,
            "isRelay": is_relay,
            "endpoint": endpoint,
            "manifest": crate::models::manifest_status(),
        }
    })
}

/// CLI 可用的模型（新会话頁、會話模型選單與配置頁）：純本機零聯網組裝（絕不啟動無頭 CLI 或連官方）。
async fn agent_models(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let payload = tokio::task::spawn_blocking(move || build_agent_models_payload(&state, &id))
        .await
        .map_err(ApiError::bad)?;
    Ok(Json(payload))
}

/// 手動刷新模型清單：預設配置指向非官方中轉時查詢該中轉的 `/v1/models` 並持久化至 SQLite；
/// 指向官方或本機帳號時僅重新讀取本機檔案與清單，不啟動 CLI 也不連接官方。
async fn refresh_agent_models(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let Some(cli) = crate::harness::cli::of(&id) else {
        return Err(ApiError::bad("未找到对应的 CLI"));
    };
    let lookup_state = Arc::clone(&state);
    let agent_id = id.clone();
    let target_info =
        tokio::task::spawn_blocking(move || default_profile_target(&lookup_state, cli, &agent_id))
            .await
            .map_err(ApiError::bad)?;

    if let Some((
        crate::agents::probe::Target::Listing {
            api,
            base,
            key,
            headers,
            query,
        },
        profile,
    )) = target_info
    {
        if !crate::agents::probe::is_official_host(&base) {
            let settings = cli.settings_env(&state.sessions.native);
            let client = crate::agents::probe::client(|name| {
                settings
                    .iter()
                    .find(|(k, v)| k == name && !v.trim().is_empty())
                    .map(|(_, v)| v.clone())
                    .or_else(|| {
                        profile
                            .env
                            .iter()
                            .find(|var| var.name == name)
                            .map(|var| var.value.clone())
                    })
                    .or_else(|| std::env::var(name).ok())
            });
            let listed =
                crate::agents::probe::list(&client, api, &base, &key, &headers, &query).await;
            if !listed.ok {
                return Err(ApiError::bad(listed.text));
            }
            if listed.models.is_empty() {
                return Err(ApiError::bad(
                    listed
                        .warning
                        .unwrap_or_else(|| "中转地址未返回可用模型列表".into()),
                ));
            }
            let count = listed.models.len();
            let save_state = Arc::clone(&state);
            let save_id = id.clone();
            let ids = listed.models;
            let mut payload = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
                let mut hints = cli.cached_models(&save_state.sessions.native);
                hints.extend(crate::models::manifest_models(&save_id, None));
                let models = crate::models::models_from_ids(&ids, &hints);
                crate::models::save_cached(
                    &save_state.store,
                    &save_id,
                    &crate::models::StoredCatalog {
                        models,
                        updated_at: Some(crate::storage::now()),
                        source: Some("relay".into()),
                    },
                )?;
                Ok(build_agent_models_payload(&save_state, &save_id))
            })
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
            payload["refreshed"] = json!(true);
            payload["message"] = json!(format!("已从中转地址更新 {count} 个模型并保存至本地缓存"));
            return Ok(Json(payload));
        }
    }

    let mut payload = tokio::task::spawn_blocking(move || build_agent_models_payload(&state, &id))
        .await
        .map_err(ApiError::bad)?;
    payload["refreshed"] = json!(false);
    payload["message"] = json!("已重新读取本地模型清单（不连接官方接口）");
    Ok(Json(payload))
}

#[derive(Deserialize)]
struct CustomModelsInput {
    models: Vec<String>,
}

/// 儲存此 CLI 的使用者自訂模型 ID 清單。
async fn put_agent_custom_models(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(input): Json<CustomModelsInput>,
) -> ApiResult<Json<Value>> {
    if crate::harness::cli::of(&id).is_none() {
        return Err(ApiError::bad("未找到对应的 CLI"));
    }
    let payload = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
        crate::models::save_custom(&state.store, &id, &input.models)?;
        Ok(build_agent_models_payload(&state, &id))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(payload))
}

/// 清除此 CLI 的中轉持久快取（恢復僅用本機檔案、公開清單與自訂模型）。
async fn clear_agent_models_cache(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    if crate::harness::cli::of(&id).is_none() {
        return Err(ApiError::bad("未找到对应的 CLI"));
    }
    let payload = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
        crate::models::clear_cached(&state.store, &id)?;
        Ok(build_agent_models_payload(&state, &id))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(payload))
}

async fn models_manifest_status() -> Json<Value> {
    Json(crate::models::manifest_status())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ManifestPatch {
    auto_sync: bool,
}

async fn models_manifest_update(Json(patch): Json<ManifestPatch>) -> ApiResult<Json<Value>> {
    let status = tokio::task::spawn_blocking(move || {
        crate::models::manifest_update_settings(patch.auto_sync)
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(status))
}

async fn models_manifest_sync(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    let status = crate::models::manifest_sync()
        .await
        .map_err(ApiError::bad)?;
    let _ = tokio::task::spawn_blocking(move || {
        crate::models::seed_known(&state.store, &state.sessions.native);
    })
    .await;
    Ok(Json(status))
}

async fn history(
    State(state): State<Arc<AppState>>,
    query: Result<Query<HistoryQuery>, QueryRejection>,
) -> ApiResult<Json<crate::history::AgentHistory>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let project = query.project_id.filter(|id| !id.is_empty());
    let agent = query.agent.filter(|agent| !agent.is_empty());
    tokio::task::spawn_blocking(move || {
        crate::history::list_agents(
            &state.sessions.native,
            &state.store,
            project.as_deref(),
            agent.as_deref(),
        )
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?
    .map(Json)
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "项目不存在".into()))
}
#[derive(Deserialize)]
struct CommandsQuery {
    agent: Option<String>,
}
async fn commands(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<CommandsQuery>, QueryRejection>,
) -> ApiResult<Json<Value>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    // 沒寫是第一個接好的 CLI（舊的頁面只問 Claude Code）。
    let agent = query
        .agent
        .unwrap_or_else(|| crate::harness::cli::CLIS[0].id().into());
    let commands = tokio::task::spawn_blocking(move || -> anyhow::Result<Option<Vec<Command>>> {
        let Some(project) = state
            .store
            .projects()?
            .into_iter()
            .find(|project| project.id == id)
        else {
            return Ok(None);
        };
        Ok(Some(crate::commands::list(
            &state.sessions.native,
            std::path::Path::new(&project.path),
            &agent,
        )))
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "项目不存在".into()))?;
    Ok(Json(json!({ "commands": commands })))
}
#[derive(Default, Deserialize)]
struct TerminateBody {
    #[serde(default)]
    hibernate: bool,
}

async fn terminate(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    body: axum::body::Bytes,
) -> ApiResult<Json<Value>> {
    let parsed = if body.iter().all(u8::is_ascii_whitespace) {
        TerminateBody::default()
    } else {
        serde_json::from_slice::<TerminateBody>(&body).map_err(|_| ApiError::bad("请求格式有误"))?
    };
    state
        .sessions
        .terminate_with(&id, parsed.hibernate)
        .map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
/// 這次請求用的憑據：網頁用它判斷要不要換成這台裝置自己的憑據、清單裡哪一台是本機。
async fn credential(Extension(credential): Extension<Credential>) -> Json<Value> {
    Json(json!({
        "id": credential.id,
        "tokenId": credential.token_id,
        "kind": if credential.device { "device" } else { "token" },
    }))
}
#[derive(Deserialize)]
struct DeviceName {
    name: String,
}
#[derive(Deserialize)]
struct TokenLabel {
    label: String,
}
async fn devices(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
) -> ApiResult<Json<Value>> {
    let devices = tokio::task::spawn_blocking(move || state.store.devices())
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(Value::Array(
        devices
            .into_iter()
            .map(|mut device| {
                device["current"] = json!(device["id"] == credential.id.as_str());
                device
            })
            .collect(),
    )))
}
/// 用 token 登入一台裝置：換成這台裝置自己的憑據（只回傳這一次）。已經是裝置憑據的不能再換。
async fn create_device(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Json(request): Json<DeviceName>,
) -> ApiResult<(StatusCode, Json<Value>)> {
    if credential.device {
        return Err(ApiError(
            StatusCode::CONFLICT,
            "这台设备已经有自己的凭据".into(),
        ));
    }
    let agent = headers
        .get(header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    let created = tokio::task::spawn_blocking(move || {
        state
            .store
            .create_device(&credential.token_id, &request.name, agent.as_deref())
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok((StatusCode::CREATED, Json(created)))
}
#[derive(Deserialize)]
struct PairingOpen {
    /// 開配對的這台裝置的名稱（手機上顯示「在 XX 上确认」）。
    #[serde(default)]
    by: String,
}

/// 開一個掃碼登入的配對：手機領到的憑據掛在這台裝置的 token 底下。
async fn open_pairing(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    management: Option<Extension<crate::discovery::admin::ManagementRequest>>,
    Json(request): Json<PairingOpen>,
) -> ApiResult<Json<Value>> {
    // F 才能替指定路由開碼，不能從這裡退回舊式不綁路由的配對。
    if management.is_some() {
        return Err(ApiError(
            StatusCode::NOT_FOUND,
            "所选连接方式当前不可用".into(),
        ));
    }
    state
        .pairings
        .open(&credential.token_id, &request.by)
        .map(Json)
        .map_err(ApiError::bad)
}

async fn pairing_status(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    state
        .pairings
        .status(&id, &credential.token_id)
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "配对不存在或已过期".into()))
}

#[derive(Deserialize)]
struct PairingApprove {
    #[serde(default)]
    name: String,
    /// 這台裝置的訪問凭据有效幾天；沒給是永久。
    #[serde(default, rename = "validDays")]
    valid_days: Option<u32>,
}

/// 允許：簽發認領的那台裝置自己的憑據。
async fn approve_pairing(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    Json(request): Json<PairingApprove>,
) -> ApiResult<Json<Value>> {
    let expires_at = expiry(request.valid_days)?;
    tokio::task::spawn_blocking(move || {
        state.pairings.approve(
            &id,
            &credential.token_id,
            &request.name,
            expires_at,
            &state.store,
        )
    })
    .await
    .map_err(ApiError::bad)?
    .map(Json)
    .map_err(ApiError::bad)
}

async fn reject_pairing(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    if state.pairings.reject(&id, &credential.token_id) {
        Ok(Json(json!({ "ok": true })))
    } else {
        Err(ApiError(StatusCode::NOT_FOUND, "配对不存在或已过期".into()))
    }
}

async fn cancel_pairing(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
) -> Json<Value> {
    state.pairings.cancel(&id, &credential.token_id);
    Json(json!({ "ok": true }))
}

#[derive(Deserialize)]
struct PairingClaim {
    code: String,
    #[serde(default)]
    name: String,
    verifier: String,
}

/// 手機認領配對（沒有憑據）：只收這個網站自己的頁面送來的。
async fn claim_pairing(
    nearby: Option<Extension<nearby::Link>>,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(request): Json<PairingClaim>,
) -> ApiResult<Json<Value>> {
    if !crate::auth::origin_allowed(&state, &headers) {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            "此网页来源未获后端允许".into(),
        ));
    }
    let agent = headers
        .get(header::USER_AGENT)
        .and_then(|value| value.to_str().ok());
    state
        .pairings
        .claim_from(
            nearby.map(|l| l.ip()),
            &request.code,
            &request.name,
            agent,
            &request.verifier,
        )
        .map(Json)
        .map_err(ApiError::bad)
}

#[derive(Deserialize)]
struct PairingCollect {
    code: String,
    secret: String,
}

/// 手機來領憑據：電腦上允許了、鑰匙對得上才給，給一次就沒了。
async fn collect_pairing(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(request): Json<PairingCollect>,
) -> ApiResult<Json<Value>> {
    if !crate::auth::origin_allowed(&state, &headers) {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            "此网页来源未获后端允许".into(),
        ));
    }
    state
        .pairings
        .collect(&request.code, &request.secret)
        .map(Json)
        .map_err(ApiError::bad)
}

/// 插件市場：插件的資料夾（照設定寫的與絕對路徑）、規範版本與每個插件的狀態。
async fn plugins(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        Json(json!({
            "folder": state.plugins.folder(),
            "path": state.plugins.path(),
            "apiVersion": crate::plugins::API_VERSION,
            "plugins": state.plugins.list(),
        }))
    })
    .await
    .map_err(ApiError::bad)
}
async fn install_plugin(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    tokio::task::spawn_blocking(move || done.plugins.install(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    plugins(State(state)).await
}
async fn uninstall_plugin(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    let removed = tokio::task::spawn_blocking(move || done.plugins.uninstall(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    if !removed {
        return Err(ApiError(StatusCode::NOT_FOUND, "这个插件没有安装".into()));
    }
    plugins(State(state)).await
}
#[derive(Deserialize)]
struct PluginPatch {
    enabled: bool,
}
async fn set_plugin(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<PluginPatch>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    let changed =
        tokio::task::spawn_blocking(move || done.plugins.set_enabled(&id, request.enabled))
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
    if !changed {
        return Err(ApiError(StatusCode::NOT_FOUND, "这个插件没有安装".into()));
    }
    plugins(State(state)).await
}
/// 主題商店：themes/ 裡的主題與裝了沒（見 themes.rs）。
async fn themes(State(state): State<Arc<AppState>>) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        Json(json!({
            "folder": state.themes.folder(),
            "path": state.themes.path(),
            "apiVersion": 1,
            "themes": state.themes.list(),
        }))
    })
    .await
    .map_err(ApiError::bad)
}
async fn install_theme(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    tokio::task::spawn_blocking(move || done.themes.install(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    themes(State(state)).await
}
async fn uninstall_theme(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    let removed = tokio::task::spawn_blocking(move || done.themes.uninstall(&id))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    if !removed {
        return Err(ApiError(StatusCode::NOT_FOUND, "这个主题没有安装".into()));
    }
    themes(State(state)).await
}
async fn set_theme(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<PluginPatch>,
) -> ApiResult<Json<Value>> {
    let done = Arc::clone(&state);
    let changed =
        tokio::task::spawn_blocking(move || done.themes.set_enabled(&id, request.enabled))
            .await
            .map_err(ApiError::bad)?
            .map_err(ApiError::bad)?;
    if !changed {
        return Err(ApiError(StatusCode::NOT_FOUND, "这个主题没有安装".into()));
    }
    themes(State(state)).await
}
#[derive(Deserialize)]
struct ThemeFileQuery {
    /// 主題的雜湊（清單的 hash）：網址帶著它時內容不會變，可以長期快取。
    v: Option<String>,
}
async fn theme_file(
    State(state): State<Arc<AppState>>,
    Path((id, path)): Path<(String, String)>,
    Query(query): Query<ThemeFileQuery>,
) -> Response {
    let Ok(Some((bytes, kind))) =
        tokio::task::spawn_blocking(move || state.themes.file(&id, &path)).await
    else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let mut response = (StatusCode::OK, bytes).into_response();
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(kind));
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static(if query.v.is_some() {
            "public, max-age=31536000, immutable"
        } else {
            "no-cache"
        }),
    );
    if kind == "image/svg+xml" {
        // 直接打開 SVG 時也不執行裡面的程式（當背景圖時本來就不會）。
        headers.insert(
            header::CONTENT_SECURITY_POLICY,
            HeaderValue::from_static("default-src 'none'; style-src 'unsafe-inline'; sandbox"),
        );
    }
    response
}
/// 插件包裡的檔案（程式、樣式、字體）：公開的（`import()`、`<link>` 帶不了登入資訊），內容不機密；
/// 網址帶著指紋時可以長期快取。
async fn plugin_file(
    State(state): State<Arc<AppState>>,
    Path((id, path)): Path<(String, String)>,
    Query(query): Query<ThemeFileQuery>,
) -> Response {
    let Ok(Some((bytes, kind))) =
        tokio::task::spawn_blocking(move || state.plugins.file(&id, &path)).await
    else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let mut response = (StatusCode::OK, bytes).into_response();
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(kind));
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static(if query.v.is_some() {
            "public, max-age=31536000, immutable"
        } else {
            "no-cache"
        }),
    );
    if kind == "image/svg+xml" {
        headers.insert(
            header::CONTENT_SECURITY_POLICY,
            HeaderValue::from_static("default-src 'none'; style-src 'unsafe-inline'; sandbox"),
        );
    }
    response
}

async fn plugin_settings(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || Json(json!({"settings": state.plugins.settings(&id)})))
        .await
        .map_err(ApiError::bad)
}
#[derive(Deserialize)]
struct PluginSettings {
    settings: serde_json::Map<String, Value>,
}
async fn save_plugin_settings(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<PluginSettings>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || state.plugins.save_settings(&id, &request.settings))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true})))
}
async fn rename_device(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<DeviceName>,
) -> ApiResult<Json<Value>> {
    if !state
        .store
        .rename_device(&id, &request.name)
        .map_err(ApiError::bad)?
    {
        return Err(ApiError(StatusCode::NOT_FOUND, "找不到这台设备".into()));
    }
    Ok(Json(json!({"ok":true})))
}
async fn revoke_device(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let revoked = state.store.revoke_device(&id).map_err(ApiError::bad)?;
    if revoked {
        state.pool_flows.device(&id);
    }
    Ok(Json(json!({"revoked": revoked})))
}
async fn tokens(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
) -> ApiResult<Json<Value>> {
    let mut tokens = state.store.tokens().map_err(ApiError::bad)?;
    if let Some(list) = tokens.as_array_mut() {
        for token in list {
            token["current"] = json!(token["id"] == credential.token_id.as_str());
        }
    }
    Ok(Json(tokens))
}
/// 建立新的訪問凭据（token）：只在這次回應裡出現一次，後端只存雜湊。
#[derive(Deserialize)]
struct NewToken {
    label: String,
    /// 有效幾天（1–3650）；沒給是永久。
    #[serde(default, rename = "validDays")]
    valid_days: Option<u32>,
}

/// 有效幾天換成到期的時間（毫秒）。
pub(crate) fn expiry(valid_days: Option<u32>) -> Result<Option<u64>, ApiError> {
    match valid_days {
        None => Ok(None),
        Some(days) if (1..=3650).contains(&days) => {
            Ok(Some(crate::storage::now() + u64::from(days) * 86_400_000))
        }
        Some(_) => Err(ApiError::bad("有效期需为 1–3650 天")),
    }
}

async fn create_token(
    State(state): State<Arc<AppState>>,
    Json(request): Json<NewToken>,
) -> ApiResult<(StatusCode, Json<Value>)> {
    let expires_at = expiry(request.valid_days)?;
    Ok((
        StatusCode::CREATED,
        Json(
            state
                .store
                .create_token_with(&request.label, expires_at)
                .map_err(ApiError::bad)?,
        ),
    ))
}

/// 訪問凭据的值（設定裡「查看」）：早期建的沒有存，看不到。
async fn token_secret(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    match state.store.token_secret(&id).map_err(ApiError::bad)? {
        Some(token) => Ok(Json(json!({ "token": token }))),
        None => Err(ApiError(
            StatusCode::NOT_FOUND,
            "这个凭据新建于可以再次查看之前，值没有保存；需要的话新建一个".into(),
        )),
    }
}

async fn rotate_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    match state.store.rotate_token(&id).map_err(ApiError::bad)? {
        Some(rotated) => Ok(Json(rotated)),
        None => Err(ApiError(StatusCode::NOT_FOUND, "找不到这个凭据".into())),
    }
}
#[derive(Deserialize)]
struct TokenExpiry {
    /// 從現在起有效幾天（1–3650）；null 是永久。
    #[serde(default, rename = "validDays")]
    valid_days: Option<u32>,
}

/// 改訪問凭据的有效期（從現在起算）：過期的也能延長。
async fn token_expiry(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<TokenExpiry>,
) -> ApiResult<Json<Value>> {
    let expires_at = expiry(request.valid_days)?;
    if !state
        .store
        .set_token_expiry(&id, expires_at)
        .map_err(ApiError::bad)?
    {
        return Err(ApiError(StatusCode::NOT_FOUND, "找不到这个凭据".into()));
    }
    Ok(Json(json!({ "ok": true, "expiresAt": expires_at })))
}

async fn rename_token(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<TokenLabel>,
) -> ApiResult<Json<Value>> {
    if !state
        .store
        .rename_token(&id, &request.label)
        .map_err(ApiError::bad)?
    {
        return Err(ApiError(StatusCode::NOT_FOUND, "找不到这个凭据".into()));
    }
    Ok(Json(json!({"ok":true})))
}
async fn revoke(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    let revoked = state.store.revoke(&id).map_err(ApiError::bad)?;
    if revoked {
        state.pool_flows.token(&id);
    }
    Ok(Json(json!({"revoked": revoked})))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 送鍵介面的狀態碼與代碼：格式不對 400，畫面已變、已不在等你、沒有輸入權等 409，各有代碼。
    #[test]
    fn screen_input_reply_maps_every_outcome() {
        use crate::approvals::AnswerError;
        let cases = [
            (Ok(()), 200, None),
            (
                Err(AnswerError::Invalid("x".into())),
                400,
                Some("invalid_request"),
            ),
            (Err(AnswerError::Gone), 409, Some("screen_not_waiting")),
            (
                Err(AnswerError::InProgress),
                409,
                Some("approval_in_progress"),
            ),
            (
                Err(AnswerError::Stale("x".into())),
                409,
                Some("screen_changed"),
            ),
            (
                Err(AnswerError::Uncertain("x".into())),
                409,
                Some("approval_terminal_required"),
            ),
            (
                Err(AnswerError::InputControl("x".into())),
                409,
                Some("input_control_required"),
            ),
            (
                Err(AnswerError::TerminalBusy("x".into())),
                409,
                Some("terminal_input_busy"),
            ),
        ];
        for (result, status, code) in cases {
            let (got_status, got_code, error) = screen_input_reply(result);
            assert_eq!(got_status.as_u16(), status);
            assert_eq!(got_code, code);
            assert_eq!(error.is_empty(), code.is_none());
        }
    }

    #[test]
    fn info_capabilities_advertise_team_rules_and_member_limits() {
        let caps = info_capabilities(false);
        assert_eq!(caps["teamRules"], json!(true));
        // 把成員放進有上限的群組之前一律是 none（見 teams/member_limits.rs）。
        assert_eq!(caps["memberLimits"], json!("none"));
    }

    #[test]
    fn info_capabilities_advertises_screen_approvals() {
        let caps = info_capabilities(false);
        assert_eq!(caps["screenApprovals"], json!(true));
        // 會話串流帶等待區域（`screen` 訊息）、可經 `POST /sessions/{id}/screen/input` 在卡片上按鍵。
        assert_eq!(caps["screenKeys"], json!(true));
        // `screen` 訊息帶讀出的選項，送鍵接口收 `choice`。
        assert_eq!(caps["screenChoices"], json!(true));
        assert_eq!(caps["teamDashboard"], json!(true));
        assert_eq!(caps["teamFlow"], json!(1));
        assert_eq!(caps["teamTimeline"], json!(1));
        assert_eq!(caps["teamMemberRename"], json!(true));
        assert_eq!(caps["transcriptOwnPrompts"], json!(true));
        assert_eq!(caps["sessionTeam"], json!(true));
        assert_eq!(caps["agentAutoMode"], json!(true));
        assert_eq!(caps["messageOrigin"], json!(true));
        assert_eq!(caps["messageSections"], json!(true));
        assert_eq!(caps["worktreeSetup"], json!(true));
        assert_eq!(caps["fileCreate"], json!(true));
        assert_eq!(caps["prManage"], json!(true));
        assert_eq!(caps["githubIssues"], json!(true));
        assert_eq!(caps["connectionGuidance"], json!(false));
        assert_eq!(info_capabilities(true)["connectionGuidance"], json!(true));
    }

    #[test]
    fn page_diagnostics_are_clipped_without_splitting_a_character() {
        // 「字」是三個位元組：上限落在字的中間時退到字的開頭。
        assert_eq!(clip_utf8("ab字".to_string(), 3), "ab");
        assert_eq!(clip_utf8("ab字".to_string(), 5), "ab字");
        assert_eq!(clip_utf8("short".to_string(), 8 * 1024), "short");
        let long = "字".repeat(4000);
        let clipped = clip_utf8(long, 8 * 1024);
        assert!(clipped.len() <= 8 * 1024 && clipped.chars().all(|char| char == '字'));
    }

    /// 回到上一版：瀏覽器存著的頁面比檔案新，照樣給完整的頁面，不回 304；`/assets/` 照舊。
    #[tokio::test]
    async fn the_page_is_sent_whole_even_when_the_browser_holds_a_newer_copy() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(directory.path().join("index.html"), "<p>older</p>").unwrap();
        std::fs::create_dir(directory.path().join("assets")).unwrap();
        std::fs::write(directory.path().join("assets/app-1.js"), "1").unwrap();
        let app = Router::new()
            .fallback_service(ServeDir::new(directory.path()))
            .layer(middleware::from_fn(static_cache));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let get = |path: &'static str| async move {
            let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
            let request = format!(
                "GET {path} HTTP/1.1\r\nHost: {address}\r\nConnection: close\r\nIf-Modified-Since: Fri, 01 Jan 2100 00:00:00 GMT\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut raw = String::new();
            stream.read_to_string(&mut raw).await.unwrap();
            raw
        };
        let page = get("/").await;
        assert!(page.starts_with("HTTP/1.1 200"), "{page}");
        assert!(page.ends_with("<p>older</p>"), "{page}");
        assert!(
            page.to_ascii_lowercase()
                .contains("cache-control: no-cache"),
            "{page}"
        );
        let asset = get("/assets/app-1.js").await;
        assert!(asset.starts_with("HTTP/1.1 304"), "{asset}");
    }

    /// `GET`／`PUT /api/v1/system/member-limits` 路由權限與格式檢查：
    /// 直連已授權憑據可讀寫；帶轉送標頭或舊轉送憑據時 `GET` 的 `writable` 為 `false`、`PUT` 回 403；
    /// 匿名存取與不合法格式分別拒絕（401／400）。
    #[tokio::test]
    async fn member_limits_routes_enforce_direct_connection_and_validate_input() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let created = state.store.create_token("Direct").unwrap();
        let token_id = created["id"].as_str().unwrap().to_owned();
        let direct_token = created["token"].as_str().unwrap().to_owned();
        let legacy_relay_token = state
            .store
            .create_device(&token_id, "remote-node 上的 Tap-Code", None)
            .unwrap()["secret"]
            .as_str()
            .unwrap()
            .to_owned();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let app = router(state.clone(), None);
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let url = format!("http://{address}/api/v1/system/member-limits");
        let client = reqwest::Client::new();
        let read_json = |res: reqwest::Response| async move {
            let bytes = res.bytes().await.unwrap();
            serde_json::from_slice::<Value>(&bytes).unwrap()
        };
        let with_json = |req: reqwest::RequestBuilder, body: &Value| {
            req.header("content-type", "application/json")
                .body(body.to_string())
        };

        // 1. 直連 GET：writable = true。
        let res = client
            .get(&url)
            .bearer_auth(&direct_token)
            .send()
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let body = read_json(res).await;
        assert_eq!(body["writable"], true);
        assert_eq!(body["wakeCheck"], true);
        assert_eq!(body["settings"]["maxAwakeMembers"], Value::Null);

        // 2. 帶 x-tap-code-relay 與 x-tap-code-origin 轉送標頭：GET writable = false、PUT 403。
        for (header, value) in [
            (crate::memory_guard::api::RELAY_HEADER, "1"),
            (crate::devproxy::RELAYED_ORIGIN, "https://peer.example"),
        ] {
            let get_relayed = client
                .get(&url)
                .bearer_auth(&direct_token)
                .header(header, value)
                .send()
                .await
                .unwrap();
            assert_eq!(get_relayed.status(), StatusCode::OK, "{header}");
            assert_eq!(read_json(get_relayed).await["writable"], false, "{header}");

            let put_relayed = with_json(
                client
                    .put(&url)
                    .bearer_auth(&direct_token)
                    .header(header, value),
                &json!({"maxAwakeMembers": 2}),
            )
            .send()
            .await
            .unwrap();
            assert_eq!(put_relayed.status(), StatusCode::FORBIDDEN, "{header}");
            let denied = read_json(put_relayed).await;
            assert_eq!(denied["code"], "direct_connection_required", "{header}");
        }

        // 3. 舊轉送憑據：GET writable = false、PUT 403。
        let get_legacy = client
            .get(&url)
            .bearer_auth(&legacy_relay_token)
            .send()
            .await
            .unwrap();
        assert_eq!(get_legacy.status(), StatusCode::OK);
        assert_eq!(read_json(get_legacy).await["writable"], false);

        let put_legacy = with_json(
            client.put(&url).bearer_auth(&legacy_relay_token),
            &json!({"maxAwakeMembers": 2}),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(put_legacy.status(), StatusCode::FORBIDDEN);
        assert_eq!(
            read_json(put_legacy).await["code"],
            "direct_connection_required"
        );

        // 4. 匿名存取被拒（401）。
        let put_anon = with_json(client.put(&url), &json!({"maxAwakeMembers": 2}))
            .send()
            .await
            .unwrap();
        assert_eq!(put_anon.status(), StatusCode::UNAUTHORIZED);

        // 5. 格式錯誤與數值越界回 400（invalid_member_limits）。
        let bad_json = client
            .put(&url)
            .bearer_auth(&direct_token)
            .header("content-type", "application/json")
            .body("{bad json")
            .send()
            .await
            .unwrap();
        assert_eq!(bad_json.status(), StatusCode::BAD_REQUEST);
        assert_eq!(read_json(bad_json).await["code"], "invalid_member_limits");

        let bad_value = with_json(
            client.put(&url).bearer_auth(&direct_token),
            &json!({"maxAwakeMembers": 0}),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(bad_value.status(), StatusCode::BAD_REQUEST);
        assert_eq!(read_json(bad_value).await["code"], "invalid_member_limits");

        // 6. 直連合法 PUT：200 且保存後可讀回。
        let ok_put = with_json(
            client.put(&url).bearer_auth(&direct_token),
            &json!({"maxAwakeMembers": 3}),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(ok_put.status(), StatusCode::OK);
        let saved = read_json(ok_put).await;
        assert_eq!(saved["writable"], true);
        assert_eq!(saved["settings"]["maxAwakeMembers"], 3);

        let reread_res = client
            .get(&url)
            .bearer_auth(&direct_token)
            .send()
            .await
            .unwrap();
        assert_eq!(reread_res.status(), StatusCode::OK);
        let reread = read_json(reread_res).await;
        assert_eq!(reread["settings"]["maxAwakeMembers"], 3);

        server.abort();
    }

    #[tokio::test]
    async fn info_token_rotation_and_terminate_hibernate_endpoints_behave_compatibly() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let created = state.store.create_token("Primary").unwrap();
        let primary_token = created["token"].as_str().unwrap().to_owned();
        let rotatable = state.store.create_token("Rotatable").unwrap();
        let rotatable_id = rotatable["id"].as_str().unwrap().to_owned();
        let old_rotatable_secret = rotatable["token"].as_str().unwrap().to_owned();

        let project_dir = dir.path().join("proj");
        std::fs::create_dir_all(&project_dir).unwrap();
        let project = state
            .store
            .add_project("测试项目", project_dir.to_str().unwrap())
            .unwrap();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let app = router(state.clone(), None);
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let base = format!("http://{address}/api/v1");
        let client = reqwest::Client::new();
        let read_json = |res: reqwest::Response| async move {
            let bytes = res.bytes().await.unwrap();
            serde_json::from_slice::<Value>(&bytes).unwrap()
        };
        let with_json = |req: reqwest::RequestBuilder, body: &Value| {
            req.header("content-type", "application/json")
                .body(body.to_string())
        };

        // 1. /info 暴露 listenAddress 与 lanAddresses 数组。
        let info_res = client
            .get(format!("{base}/info"))
            .bearer_auth(&primary_token)
            .send()
            .await
            .unwrap();
        assert_eq!(info_res.status(), StatusCode::OK);
        let info_json = read_json(info_res).await;
        assert!(info_json.get("listenAddress").is_some());
        assert!(info_json["lanAddresses"].is_array());

        // 2. POST /tokens/{id}/rotate 生成新凭据并使旧明文立即失效。
        let rotate_res = client
            .post(format!("{base}/tokens/{rotatable_id}/rotate"))
            .bearer_auth(&primary_token)
            .send()
            .await
            .unwrap();
        assert_eq!(rotate_res.status(), StatusCode::OK);
        let rotated_json = read_json(rotate_res).await;
        let new_secret = rotated_json["token"].as_str().unwrap();
        assert_eq!(new_secret.len(), 64);
        assert_ne!(new_secret, old_rotatable_secret);
        assert!(state.store.authenticate(&old_rotatable_secret).is_none());
        assert!(state.store.authenticate(new_secret).is_some());

        let missing_rotate = client
            .post(format!("{base}/tokens/missing-id/rotate"))
            .bearer_auth(&primary_token)
            .send()
            .await
            .unwrap();
        assert_eq!(missing_rotate.status(), StatusCode::NOT_FOUND);

        // 3. POST /sessions 支持 initialPrompt 并在创建响应中直接返回 queue；
        //    POST /sessions/{id}/terminate 同时兼容无请求体与 {"hibernate":true}。
        let s1_res = with_json(
            client
                .post(format!("{base}/sessions"))
                .bearer_auth(&primary_token),
            &json!({
                "projectId": project.id,
                "agent": "shell",
                "initialPrompt": "echo hi"
            }),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(s1_res.status(), StatusCode::CREATED);
        let s1_json = read_json(s1_res).await;
        let s1_id = s1_json["id"].as_str().unwrap().to_owned();
        assert_eq!(s1_json["queue"][0]["text"], "echo hi");
        state.sessions.find(&s1_id).unwrap().wait_shell_ready();

        // 空 body、不带 Content-Type 的旧式调用照常 200。
        let term_empty = client
            .post(format!("{base}/sessions/{s1_id}/terminate"))
            .bearer_auth(&primary_token)
            .send()
            .await
            .unwrap();
        assert_eq!(term_empty.status(), StatusCode::OK);

        let s2_res = with_json(
            client
                .post(format!("{base}/sessions"))
                .bearer_auth(&primary_token),
            &json!({
                "projectId": project.id,
                "agent": "shell"
            }),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(s2_res.status(), StatusCode::CREATED);
        let s2_json = read_json(s2_res).await;
        let s2_id = s2_json["id"].as_str().unwrap().to_owned();
        state.sessions.find(&s2_id).unwrap().wait_shell_ready();

        let term_hib = with_json(
            client
                .post(format!("{base}/sessions/{s2_id}/terminate"))
                .bearer_auth(&primary_token),
            &json!({"hibernate": true}),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(term_hib.status(), StatusCode::OK);

        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        loop {
            let saved = state.store.session(&s2_id).unwrap();
            if saved.status == "exited" {
                assert!(saved.hibernated);
                break;
            }
            assert!(std::time::Instant::now() < deadline);
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }

        state.sessions.shutdown();
        server.abort();
    }

    #[test]
    fn launch_fingerprint_matches_fixed_hash_without_pool_branch_and_includes_pool_branch() {
        let req_none: HttpLaunch = serde_json::from_value(json!({
            "projectId": "proj-b",
            "agent": "claude",
            "args": ["--print"],
            "initialPrompt": "hi",
            "profile": "work",
            "ownerBackendId": "owner-1",
            "ownerProjectId": "proj-a",
            "poolShareId": "share-1",
            "poolReplicaId": "rep-1",
        }))
        .unwrap();
        let fp_none = launch_fingerprint(&req_none, Some(200000)).unwrap();
        assert_eq!(
            fp_none,
            "7fb97f46063d42302a72e1933c91f6d4913c67eb33c7d0e43c82442b0707c6df"
        );

        let req_branch_a: HttpLaunch = serde_json::from_value(json!({
            "projectId": "proj-b",
            "agent": "claude",
            "args": ["--print"],
            "initialPrompt": "hi",
            "profile": "work",
            "ownerBackendId": "owner-1",
            "ownerProjectId": "proj-a",
            "poolShareId": "share-1",
            "poolReplicaId": "rep-1",
            "poolBranch": "feature-a",
        }))
        .unwrap();
        let fp_a = launch_fingerprint(&req_branch_a, Some(200000)).unwrap();
        assert_ne!(fp_a, fp_none);

        let req_branch_b: HttpLaunch = serde_json::from_value(json!({
            "projectId": "proj-b",
            "agent": "claude",
            "args": ["--print"],
            "initialPrompt": "hi",
            "profile": "work",
            "ownerBackendId": "owner-1",
            "ownerProjectId": "proj-a",
            "poolShareId": "share-1",
            "poolReplicaId": "rep-1",
            "poolBranch": "feature-b",
        }))
        .unwrap();
        let fp_b = launch_fingerprint(&req_branch_b, Some(200000)).unwrap();
        assert_ne!(fp_b, fp_a);

        let req_confirm: HttpLaunch = serde_json::from_value(json!({
            "replicaId": "rep-1",
            "agent": "claude",
            "args": ["--print"],
            "initialPrompt": "hi",
            "profile": "work",
            "ownerBackendId": "owner-1",
            "ownerProjectId": "proj-a",
            "poolShareId": "share-1",
            "poolReplicaId": "rep-1",
            "archiveConfirm": {
                "epoch": 2,
                "sessions": 0,
                "dirty": 1,
                "unpushed": [{"branch": "main", "commits": 1}],
            }
        }))
        .unwrap();
        let fp_c = launch_fingerprint(&req_confirm, Some(200000)).unwrap();
        assert_ne!(fp_c, fp_none);
    }
}
