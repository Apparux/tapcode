pub mod account;
pub mod accounts;
pub mod agents;
pub mod app_site;
pub mod approvals;
pub mod auth;
pub mod automations;
pub mod browse;
pub mod build_queue;
pub mod channels;
pub mod checkup;
pub mod cmdline;
pub mod commands;
pub mod compat;
pub mod cpa;
pub mod devproxy;
pub mod discovery;
pub mod edit;
pub mod events;
pub mod files;
pub mod follow;
pub mod git;
pub mod harness;
pub mod history;
pub mod holder;
pub mod http;
pub mod identity;
pub mod images;
#[cfg(target_os = "macos")]
pub mod kqueue;
pub mod lang_convert;
pub mod limit_message;
pub mod logs;
pub mod memory_guard;
pub mod message_origin;
pub mod metrics;
pub mod models;
pub mod native;
pub mod net_proxy;
pub mod pairing;
pub mod plugins;
pub mod pool;
pub mod preview;
pub mod pricing;
pub mod push;
pub mod queue;
pub mod quota;
pub mod replay;
pub mod resets;
pub mod resources;
pub mod review;
pub mod rewinds;
pub mod search;
pub mod secret_env;
pub mod servers;
pub mod sessions;
pub mod shells;
pub mod signals;
pub mod sockets;
pub mod startup;
pub mod statusline;
pub mod storage;
pub mod stream;
pub mod subagents;
pub mod system;
pub mod teams;
pub mod themes;
pub mod topics;
pub mod transcript;
pub mod update;
pub mod uploads;
pub mod usage;
pub mod webpush;
pub mod winpath;
pub mod worktree;
pub mod worktree_api;

use std::sync::Arc;

/// 這個後端的版本號：發佈時由 scripts/release-version.sh 算好，建置時經環境變數交進來；自己建的是
/// Cargo.toml 的版本。
pub const VERSION: &str = match option_env!("TAP_CODE_SERVER_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

pub struct AppState {
    pub store: Arc<storage::Store>,
    pub sessions: sessions::Manager,
    pub origins: Vec<String>,
    pub connections: Arc<tokio::sync::Semaphore>,
    pub shutdown: tokio::sync::watch::Sender<bool>,
    /// 檔案預覽的一次性連結（記憶體內，30 分鐘失效）。
    pub previews: preview::Previews,
    /// 用量統計的逐檔快取：只解析新寫入的部分。
    pub usage: usage::Shared,
    /// 對話紀錄裡圖片所在的位置（每個檔案一份索引）。
    pub images: images::Images,
    /// 系統推送：頁面都不在眼前時把「需要你」「完成了」推到訂閱過的裝置。
    pub push: Arc<push::Push>,
    /// 插件：資料目錄的 plugins/（安裝與啟用）與 plugin-data/（設定）。
    pub plugins: plugins::Plugins,
    /// 主題（themes/ 與資料目錄的 themes/，見 themes.rs）。
    pub themes: themes::Themes,
    /// 執行期可熱切換的網頁端資源包（Linux 獨立網頁端、顯式靜態目錄或桌面迴環租約）。
    pub hosted_web: Arc<app_site::HostedWeb>,
    pub updater: update::Updater,
    /// Linux 獨立網頁端更新器（`/api/v1/system/web-update*`）。
    pub web_updater: Arc<update::WebUpdater>,
    /// 掃碼登入的配對（只在記憶體裡，見 pairing.rs）。
    pub pairings: pairing::Pairings,
    /// 頁面正在看的紀錄檔（inotify）：一寫入就通知事件連線把新的部分推給頁面。
    pub follows: follow::Follows,
    /// 方案額度的樣本、速度與提醒（見 quota.rs）。
    pub quota: quota::Quota,
    /// CPA 帳號池額度查詢與快取（見 cpa.rs）。
    pub cpa: cpa::Cpa,
    /// 所有對話的搜尋索引（見 search.rs）。
    pub search: search::Index,
    /// 開發伺服器預覽的票與 cookie（見 devproxy.rs）。
    pub devproxy: devproxy::DevProxy,
    /// 後端實際在聽的位址（設定的那個，與本機迴環的同一個連接埠，見 loopback_twin）。
    pub listening: Vec<std::net::SocketAddr>,
    /// 連上的其他伺服器：配對、狀態與轉發（設定的「服务器」，見 servers.rs）。
    pub servers: servers::Servers,
    pub pool_flows: pool::Flows,
    pub pool_handshakes: Arc<tokio::sync::Semaphore>,
    pub pool_registrations: pool::Registrations,
    pub pool_reverse: pool::ReverseHub,
    pub pool_recovery_failed: std::sync::atomic::AtomicBool,
    /// 核心池的本機端點與背景工作（沒有共享也沒有副本時不啟動，見 pool::Runtime）。
    pub pool_runtime: pool::Runtime,
    /// 本機 CLI 官方帳號保管庫與全機切換交易（見 accounts/）。
    pub accounts: accounts::Accounts,
    /// 本機系統資源的按需共享推送（見 resources.rs）。
    pub resources_feed: resources::Feed,
    /// 會話分支 PR 與 CI 的按需共享推送（見 git/pr.rs）。
    pub pr_feed: git::pr::PrFeed,
    pub guidance: discovery::admin::Admin,
    pub memory_guard: memory_guard::api::MemoryGuard,
}

impl AppState {
    /// 建好之後接上要回頭查這一份狀態的部分。
    pub fn bind(self: &Arc<Self>) {
        self.hosted_web.bind_state(self);
        let state = Arc::downgrade(self);
        self.sessions.bind_ui_cards(move || {
            state
                .upgrade()
                .is_some_and(|state| state.plugins.active(sessions::CARDS_PLUGIN))
        });
    }
}

#[cfg(test)]
impl AppState {
    /// 建立隔離於 `root` 暫存目錄下的測試用 `AppState`；呼叫端結束時可呼叫 `sessions.shutdown()`。
    pub fn for_test(root: &std::path::Path) -> Arc<Self> {
        let data_dir = root.join("data");
        let plugins_dir = root.join("plugins");
        let themes_dir = root.join("themes");
        for dir in [&data_dir, &plugins_dir, &themes_dir] {
            std::fs::create_dir_all(dir).unwrap();
        }
        let store = Arc::new(storage::Store::open(&data_dir).unwrap());
        let native = Arc::new(
            native::Native::new(root.join("claude"), root.join("codex"))
                .with_agy_dir(root.join("agy"))
                .with_accounts_root(data_dir.join("accounts"))
                .with_search(None, std::env::var_os("PATH")),
        );
        let sessions =
            sessions::Manager::new(root.join("replay"), Arc::clone(&store), Arc::clone(&native));
        let push = Arc::new(push::Push::open(Arc::clone(&store), None).unwrap());
        let accounts = accounts::Accounts::open(data_dir.clone(), Arc::clone(&store), native);
        let hosted_web = app_site::HostedWeb::unmounted(&data_dir);
        let plugins = plugins::Plugins::open_with_hosted_web(
            &data_dir,
            &plugins_dir,
            Some(Arc::clone(&hosted_web)),
        )
        .unwrap();
        let themes = themes::Themes::open_with_hosted_web(
            &data_dir,
            &themes_dir,
            Some(Arc::clone(&hosted_web)),
        )
        .unwrap();
        let web_updater = Arc::new(update::WebUpdater::open(
            &data_dir,
            None,
            None,
            Arc::clone(&hosted_web),
        ));
        let (shutdown, _) = tokio::sync::watch::channel(false);
        Arc::new(Self {
            sessions,
            store,
            origins: Vec::new(),
            connections: Arc::new(tokio::sync::Semaphore::new(8)),
            shutdown,
            previews: Default::default(),
            usage: Default::default(),
            images: Default::default(),
            push,
            plugins,
            themes,
            hosted_web,
            updater: update::Updater::open(&data_dir),
            web_updater,
            pairings: Default::default(),
            follows: follow::Follows::new(),
            quota: Default::default(),
            cpa: Default::default(),
            search: Default::default(),
            devproxy: Default::default(),
            listening: Vec::new(),
            servers: Default::default(),
            pool_flows: Default::default(),
            pool_handshakes: Arc::new(tokio::sync::Semaphore::new(16)),
            pool_registrations: Default::default(),
            pool_reverse: Default::default(),
            pool_runtime: Default::default(),
            pool_recovery_failed: Default::default(),
            accounts,
            resources_feed: Default::default(),
            pr_feed: Default::default(),
            guidance: Default::default(),
            memory_guard: Default::default(),
        })
    }
}

/// 只聽一個對外的位址時（例如 Docker 網路的閘道，給容器裡的反向代理），本機迴環的同一個連接埠
/// 也要聽：這台機器上的工具照文件連 127.0.0.1——Vite 開發伺服器把 /api 轉過來、SSH 隧道。迴環只有
/// 這台機器連得到（閘道位址本機本來就連得到），不多開放什麼。已經是迴環或所有網卡時不必另外聽。
pub fn loopback_twin(address: std::net::SocketAddr) -> Option<std::net::SocketAddr> {
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    let ip = address.ip();
    if ip.is_loopback() || ip.is_unspecified() {
        return None;
    }
    let local: IpAddr = match ip {
        IpAddr::V4(_) => Ipv4Addr::LOCALHOST.into(),
        IpAddr::V6(_) => Ipv6Addr::LOCALHOST.into(),
    };
    Some(std::net::SocketAddr::new(local, address.port()))
}

impl preview::Host for AppState {
    fn store(&self) -> &storage::Store {
        &self.store
    }
    fn previews(&self) -> &preview::Previews {
        &self.previews
    }
    fn cwd_of(&self, session: &str, uuid: &str) -> Option<std::path::PathBuf> {
        let (harness, path) = self.sessions.record(session)?;
        harness.cwd_at(&path, uuid)
    }
    fn cwds_of(&self, session: &str) -> Vec<std::path::PathBuf> {
        self.sessions
            .record(session)
            .map(|(harness, path)| harness.cwds(&path))
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::loopback_twin;

    #[test]
    fn a_single_outward_address_also_listens_on_loopback() {
        let twin =
            |text: &str| loopback_twin(text.parse().unwrap()).map(|address| address.to_string());
        // Docker 網路的閘道、Tailscale 這種對外的位址：本機迴環的同一個連接埠也聽。
        assert_eq!(twin("172.18.0.1:3001").as_deref(), Some("127.0.0.1:3001"));
        assert_eq!(
            twin("[fd7a:115c:a1e0::1]:3001").as_deref(),
            Some("[::1]:3001")
        );
        // 已經是迴環、或聽所有網卡（本來就包含迴環）：不必另外聽。
        assert_eq!(twin("127.0.0.1:3001"), None);
        assert_eq!(twin("[::1]:3001"), None);
        assert_eq!(twin("0.0.0.0:3001"), None);
        assert_eq!(twin("[::]:3001"), None);
    }
}
