//! 更新 Tap-Code。發佈版本放在 GitHub Releases（.github/workflows/release.yml）：打 vX.Y.Z 標籤的是正式版，
//! main 每推一次換一版「预览版」（標籤 preview）。每一版附上發佈包（後端、前端、預設插件與主題，以及部署
//! 腳本）、校驗碼與版本資訊；前端、後端各有版本號（scripts/release-version.sh），後端的內容沒變時更新只換
//! 前端、不重啟服務。
//! - 部署後讓開著的頁面知道有新版：前端建置時寫的 version.json 經 /api/v1/info 的 `web` 回報，頁面跟自己
//!   的版本比對（web/src/update.ts）。
//! - 設定的「关于与更新」與會話欄底部：正在用的版本、頻道的最新一版與更新說明。按「下载更新」才下載（核對
//!   校驗碼、確認後端能在這台機器上執行，解開在 `<app>/pending/<版本>/`），下載好再按「重新启动以应用」
//!   （後端沒改時是「刷新页面以应用」）：交給那一份裡的部署腳本（`tap-code apply`），用 systemd-run 在服務
//!   外面執行（要重啟服務時，在服務裡跑的會被一起結束）；macOS 直接在另開的程序群組裡跑（launchd 重啟服務
//!   只結束後端本身）。「回到上一版」也交給部署腳本。進度與結果記在資料目錄，服務重啟後照樣讀得到。
//! - 命令列 `tap-code-server update check|fetch`：部署腳本的 `tap-code update` 用同一段程式下載。
//! - 原生用戶端（app/ 的 iOS、macOS、Android 版）：runner（iOS、macOS 在 Mac 上，Android 在 Linux 上）補到同一個
//!   Release 的固定檔名附件，標籤寫著建置號。檢查時一起記下（`client_builds`），latest 的 `clients` 交給 App 跟
//!   自己的建置號比，新的才提示下載。
//! - 新的發佈格式：執行內核與用戶端各自發版，每一版一個 tag 與 Release，檔名帶版本號。
//!   檢查時讀一次 Release 清單，新舊兩種格式都認（`releases`）：切換之前照上面的舊格式，切換之後只往新格式走。
//!   網頁版跟著用戶端這條線發版，可以單獨換、不重啟（`web`）：比正在提供的新、執行內核夠新（minCore）時一起下載，
//!   套用時交給部署腳本的 `apply --web`；執行內核也有新版時先換執行內核再換網頁版。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    cmp::Ordering,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize},
        Arc, Mutex, OnceLock, RwLock,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::io::AsyncWriteExt;

// 後端讀的前端檔案分三處（舊版發佈結構曾使用 web/，現行 Flutter 網頁版位於 app-web/）：
// - 頁面：Flutter 網頁版的資料夾（WEB_DIR），讀它的 version.json（`web_version`、`spawn_version_watch`）。
// - 發佈資訊：正在用的發佈版本（RELEASE_DIR，部署腳本裝的是 `<app>/current`），讀 release.json、找部署的版面。
// - 標注腳本：tap-bridge.js 與 tap-bridge-early.js（`annotation_script`），發佈包放在 bridge/。
// 沒有 web/ 的發佈包也找得到發佈資訊與標注腳本；舊的發佈包（標注腳本只在 web/ 裡）仍然能用。
static WEB_DIR: OnceLock<PathBuf> = OnceLock::new();
static RELEASE_DIR: OnceLock<PathBuf> = OnceLock::new();
static BRIDGE_DIR: OnceLock<PathBuf> = OnceLock::new();
static HOSTED_WEB: RwLock<Option<Arc<crate::app_site::HostedWeb>>> = RwLock::new(None);

/// 正在提供的客戶端頁面資料夾；參數名稱保留舊版相容，啟動時已解析為 Flutter 目錄。
pub fn set_web_dir(dir: PathBuf) {
    let _ = WEB_DIR.set(dir);
}

/// 綁定執行期可熱切換的 `HostedWeb`，供 `web_version`、`annotation_script` 與檔案監視動態讀取。
pub fn set_hosted_web(hosted: Arc<crate::app_site::HostedWeb>) {
    *HOSTED_WEB.write().unwrap_or_else(|e| e.into_inner()) = Some(hosted);
}

fn hosted_web() -> Option<Arc<crate::app_site::HostedWeb>> {
    HOSTED_WEB.read().unwrap_or_else(|e| e.into_inner()).clone()
}

/// 正在用的發佈版本的資料夾（release.json 在這裡；`--release-dir`，沒給時照 [`resolve_release_dir`]）。
pub fn set_release_dir(dir: PathBuf) {
    let _ = RELEASE_DIR.set(dir);
}

pub fn release_dir() -> Option<PathBuf> {
    RELEASE_DIR.get().cloned()
}

/// 標注腳本的資料夾（`--bridge-dir`）：沒給時照 [`annotation_dirs`] 找。
pub fn set_bridge_dir(dir: PathBuf) {
    let _ = BRIDGE_DIR.set(dir);
}

/// 沒給 `--release-dir` 時發佈資訊在哪：頁面資料夾的上一層（跟以前一樣；部署腳本寫的服務單元與 macOS 的 run
/// 都給 `--web-dir <app>/current/web`，發佈包沒有 web/ 時也算得到 `<app>/current`），沒有網頁端時是 Flutter
/// 網頁版資料夾的上一層。
pub fn release_dir_of(web: Option<&Path>, app: Option<&Path>) -> Option<PathBuf> {
    web.or(app)?.parent().map(Path::to_path_buf)
}

/// 啟動時推導執行內核的 `RELEASE_DIR`（不依賴 `app-web` 是否存在）：
/// 1. 明確傳入的 `--release-dir`；
/// 2. `--web-dir`／`--static-dir` 的上一層目錄（若該目錄含有 `release.json` 或 `tap-code-server`）；
/// 3. `current_exe()` 所在目錄（若含有 `release.json`；若位於 `<app>/releases/<id>` 且 `<app>/current/release.json` 存在，優先回傳 `<app>/current`）。
pub fn resolve_release_dir(
    explicit_release: Option<&Path>,
    legacy_web: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(dir) = explicit_release {
        return Some(dir.to_path_buf());
    }
    if let Some(parent) = legacy_web.and_then(Path::parent) {
        if parent.join("release.json").is_file() || parent.join(SERVER_BIN).is_file() {
            return Some(parent.to_path_buf());
        }
    }
    let exe = std::env::current_exe().ok()?;
    let exe_dir = exe.parent()?;
    if !exe_dir.join("release.json").is_file() {
        return None;
    }
    if let Some(releases_dir) = exe_dir.parent() {
        if releases_dir
            .file_name()
            .is_some_and(|name| name == "releases")
        {
            if let Some(app_root) = releases_dir.parent() {
                let current = app_root.join("current");
                if current.join("release.json").is_file() {
                    return Some(current);
                }
            }
        }
    }
    Some(exe_dir.to_path_buf())
}

/// 由 `release_dir` 推導受部署腳本管理的 `<app_root>`（例如 `/usr/local/lib/tap-code`）。
pub fn resolve_app_root(release_dir: Option<&Path>) -> Option<PathBuf> {
    let current = release_dir?;
    if let Ok(layout) = layout_of(current) {
        return Some(layout.app);
    }
    if current.file_name().is_some_and(|name| name == "current") {
        return current.parent().map(Path::to_path_buf);
    }
    None
}

/// 標注腳本依序從哪幾處找：指定的 `--bridge-dir`、發佈版本的 bridge/、頁面的資料夾
/// （更早的發佈包、`--static-dir web/dist` 的測試後端：React 網頁端的建置照舊帶一份）。
#[cfg(test)]
fn annotation_dirs(
    bridge: Option<&Path>,
    release: Option<&Path>,
    web: Option<&Path>,
) -> Vec<PathBuf> {
    annotation_dirs_with_hosted(bridge, None, release, web)
}

fn annotation_dirs_with_hosted(
    bridge: Option<&Path>,
    hosted_bridge: Option<&Path>,
    release: Option<&Path>,
    web: Option<&Path>,
) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = bridge.map(Path::to_path_buf).into_iter().collect();
    dirs.extend(hosted_bridge.map(Path::to_path_buf));
    dirs.extend(release.map(|dir| dir.join("bridge")));
    dirs.extend(web.map(Path::to_path_buf));
    dirs
}

fn find_file(dirs: &[PathBuf], name: &str) -> Option<Vec<u8>> {
    dirs.iter().find_map(|dir| fs::read(dir.join(name)).ok())
}

/// 前端換過幾次（version.json 或動態掛載變了就加一，見 `spawn_version_watch` 與 `HostedWeb`）。
static VERSION_REVISION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub fn version_revision() -> u64 {
    VERSION_REVISION.load(std::sync::atomic::Ordering::Relaxed)
}

pub fn bump_version_revision() {
    VERSION_REVISION.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

/// 後端自己留意前端換了沒有（部署了新版、只換前端也算）：以系統檔案監視（notify）盯著
/// 頁面目錄與其上層目錄（捕捉 current 符號連結切換），一變動即刻通知事件連線；另保留
/// 60 秒低頻備援兜底，避免特殊掛載檔案系統未發送檔案事件。
pub fn spawn_version_watch(shutdown: tokio::sync::watch::Receiver<bool>) {
    let hosted = hosted_web();
    let watch_dir = hosted
        .as_ref()
        .and_then(|hw| hw.active().map(|b| b.app_dir.clone()))
        .or_else(|| WEB_DIR.get().cloned())
        .or_else(|| RELEASE_DIR.get().cloned());
    if let Some(dir) = watch_dir {
        watch_version(hosted, dir, shutdown);
    }
}

fn watch_version(
    hosted: Option<Arc<crate::app_site::HostedWeb>>,
    dir: PathBuf,
    mut shutdown: tokio::sync::watch::Receiver<bool>,
) {
    tokio::spawn(async move {
        use notify::{RecursiveMode, Watcher};
        // 啟動時可能還沒有 `web-client/`（例如手動裝了純執行內核），`dir` 是發佈目錄：另外盯著部署目錄，等命令列補裝時
        // 建了 `web-client/` 再盯著它，網頁馬上打得開，不必等下面的低頻備援。
        let web_client = hosted.as_ref().and_then(|hw| hw.web_client_dir());
        let mut web_client_exists = false;
        let wake = Arc::new(tokio::sync::Notify::new());
        let mut watcher = {
            let notify_wake = Arc::clone(&wake);
            notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
                if event.is_ok() {
                    notify_wake.notify_one();
                }
            })
            .ok()
            .map(|mut watcher| {
                let _ = watcher.watch(&dir, RecursiveMode::NonRecursive);
                if let Some(parent) = dir.parent() {
                    let _ = watcher.watch(parent, RecursiveMode::NonRecursive);
                    // 捕捉 `<app>` 內 `current`／`web-client/current` 符號連結的切換（純前端更新不重啟後端）。
                    if let Some(grandparent) = parent.parent() {
                        let _ = watcher.watch(grandparent, RecursiveMode::NonRecursive);
                    }
                }
                if let Some(app) = web_client.as_deref().and_then(Path::parent) {
                    let _ = watcher.watch(app, RecursiveMode::NonRecursive);
                }
                watcher
            })
        };
        let mut fallback = tokio::time::interval(std::time::Duration::from_secs(60));
        fallback.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut seen: Option<(Option<SystemTime>, u64)> = None;
        loop {
            if let (Some(watcher), Some(dir)) = (watcher.as_mut(), &web_client) {
                let exists = dir.is_dir();
                if exists && !web_client_exists {
                    let _ = watcher.watch(dir, RecursiveMode::NonRecursive);
                }
                web_client_exists = exists;
            }
            if let Some(hw) = &hosted {
                hw.reload_if_disk_changed();
            } else {
                let stamp = fs::metadata(dir.join("version.json"))
                    .map(|meta| (meta.modified().ok(), meta.len()))
                    .unwrap_or((None, 0));
                if seen.is_some_and(|previous| previous != stamp) {
                    bump_version_revision();
                    crate::events::notify();
                }
                seen = Some(stamp);
            }
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = wake.notified() => {
                    // 合併部署寫入與切換過程中的瞬間連發事件。
                    tokio::time::sleep(Duration::from_millis(80)).await;
                }
                _ = fallback.tick() => {}
            }
        }
    });
}

/// 標注腳本（預覽的 tap-bridge.js、tap-bridge-early.js，名稱對照見 devproxy::bridge_file）；哪裡都沒有時是 None。
/// 優先順序：明確的 `--bridge-dir` → 目前 `HostedWeb` 資源包的 `bridge_dir` → `RELEASE_DIR/bridge` → 目前 `app_dir`（或舊版 `WEB_DIR`）。
pub fn annotation_script(name: &str) -> Option<Vec<u8>> {
    let hw = hosted_web();
    let active = hw.as_ref().and_then(|h| h.active());
    let hosted_bridge = active.as_ref().and_then(|b| b.bridge_dir.as_deref());
    let active_app = active.as_ref().map(|b| b.app_dir.as_path()).or_else(|| {
        hw.is_none()
            .then(|| WEB_DIR.get().map(PathBuf::as_path))
            .flatten()
    });
    let dirs = annotation_dirs_with_hosted(
        BRIDGE_DIR.get().map(PathBuf::as_path),
        hosted_bridge,
        RELEASE_DIR.get().map(PathBuf::as_path),
        active_app,
    );
    find_file(&dirs, name)
}

/// 部署的版本號（正在用的發佈版本的 release.json）；開發模式、更早的部署方式沒有。
/// 目前執行中的發佈版本所屬的頻道（`stable`、`preview` 或 `dev`）；本機開發模式沒有 `release.json` 時為 None。
fn running_channel_for(info: &ReleaseInfo, built_repo: Option<&str>) -> Option<String> {
    if resolve_build_repo(built_repo) != PUBLIC_REPO {
        return Some(Channel::Dev.as_str().into());
    }
    if info
        .version
        .as_deref()
        .is_some_and(|v| v.starts_with("dev-"))
    {
        return Some(Channel::Dev.as_str().into());
    }
    info.channel
        .as_deref()
        .and_then(Channel::parse)
        .map(|ch| ch.as_str().into())
}

pub fn running_channel() -> Option<String> {
    if default_repo() != PUBLIC_REPO {
        return Some(Channel::Dev.as_str().into());
    }
    let info = read_info(RELEASE_DIR.get()?);
    running_channel_for(&info, Some(DEFAULT_REPO))
}

pub fn release_version() -> Option<String> {
    read_info(RELEASE_DIR.get()?).version
}

/// 前端檔案的版本（建置時寫的 version.json）；未掛載前端或開發模式時是 None。
pub fn web_version() -> Option<Value> {
    if let Some(hw) = hosted_web() {
        let bundle = hw.active()?;
        if let Ok(bytes) = fs::read(bundle.app_dir.join("version.json")) {
            if let Ok(val) = serde_json::from_slice::<Value>(&bytes) {
                return Some(val);
            }
        }
        if bundle.version.is_some() || bundle.build.is_some() {
            return Some(json!({
                "version": bundle.version,
                "build_number": bundle.build,
            }));
        }
        return None;
    }
    let bytes = fs::read(WEB_DIR.get()?.join("version.json")).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// 紀錄最後幾行（給畫面看進度、出錯的原因）。
const LOG_LINES: usize = 40;
/// 剛起的更新工作算「正在跑」的寬限期：systemd-run 起的暫時單元有一小段在 activating，`systemctl is-active`
/// 還不算 active，這段時間內只要還沒寫 EXIT 就當成在跑，免得頁面以為沒在更新、又把更新顯示成可以點。
const JOB_GRACE_MS: u64 = 15_000;

/// 這個工作還在跑嗎：還沒寫 EXIT，而且單元還活著或剛起不久（見 `JOB_GRACE_MS`）。
fn job_is_running(alive: bool, exit: Option<i32>, age_ms: u64) -> bool {
    exit.is_none() && (alive || age_ms < JOB_GRACE_MS)
}
/// 發佈包的平台：照這一份後端是哪個系統、哪種 CPU 建的（發佈的是 Linux x64、macOS Apple 晶片與 Windows x64；
/// 別的平台找不到就說沒有）。
const PLATFORM: &str = if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
    "windows-x64"
} else if cfg!(all(target_os = "windows", target_arch = "aarch64")) {
    "windows-arm64"
} else if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
    "macos-arm64"
} else if cfg!(target_os = "macos") {
    "macos-x64"
} else if cfg!(target_arch = "aarch64") {
    "linux-arm64"
} else {
    "linux-x64"
};
const SERVER_BIN: &str = if cfg!(windows) {
    "tap-code-server.exe"
} else {
    "tap-code-server"
};
const DEPLOY_SCRIPT: &str = if cfg!(windows) {
    "tap-code.ps1"
} else {
    "tap-code"
};

fn bundle_ext(platform: &str) -> &'static str {
    if platform.starts_with("windows-") {
        "zip"
    } else {
        "tar.gz"
    }
}

fn bundle_name_for(version: &str, platform: &str) -> String {
    format!("tap-code-{version}-{platform}.{}", bundle_ext(platform))
}

/// Windows 頁內套用、回退、重啟時交給 PowerShell 執行的脫離命令規劃（純資料，便於在 Linux 單元測試）。
#[derive(Debug, Clone, PartialEq, Eq)]
struct WindowsJobPlan {
    program: String,
    args: Vec<String>,
}

/// `apply_dir` 是下載好的執行內核，`web_dir` 是下載好的網頁版：兩個都有時先換執行內核再換網頁版（`apply <dir> --web
/// <dir>`），只有網頁版時是 `apply --web <dir>`。
fn plan_windows_job(
    script: &Path,
    instance: &str,
    log: &Path,
    kind: &str,
    apply_dir: Option<&Path>,
    web_dir: Option<&Path>,
) -> Result<WindowsJobPlan, String> {
    if instance.trim().is_empty() {
        return Err("实例名称不能为空".into());
    }
    let mut args = vec![
        "-NoProfile".to_string(),
        "-ExecutionPolicy".to_string(),
        "Bypass".to_string(),
        "-File".to_string(),
        script.to_string_lossy().into_owned(),
        "--name".to_string(),
        instance.to_string(),
        "--log".to_string(),
        log.to_string_lossy().into_owned(),
        "--delay".to_string(),
        "1".to_string(),
    ];
    match kind {
        "apply" => {
            if apply_dir.is_none() && web_dir.is_none() {
                return Err("缺少更新包目录".into());
            }
            args.push("apply".to_string());
            if let Some(dir) = apply_dir {
                args.push(dir.to_string_lossy().into_owned());
            }
            if let Some(dir) = web_dir {
                args.push("--web".to_string());
                args.push(dir.to_string_lossy().into_owned());
            }
        }
        "rollback" => args.push("rollback".to_string()),
        "restart" => args.push("restart".to_string()),
        other => return Err(format!("不支持的更新操作：{other}")),
    }
    Ok(WindowsJobPlan {
        program: "powershell.exe".to_string(),
        args,
    })
}
/// 對外公開發佈倉庫（正式版與預覽版預設使用，匿名讀取、不帶憑據）。
pub(crate) const PUBLIC_REPO: &str = "tapaixx/tapcode";
/// 公開發佈倉庫改名前的舊名稱（僅用於讀入既有磁碟紀錄或外部輸入時正規化為 [`PUBLIC_REPO`]）。
pub(crate) const LEGACY_PUBLIC_REPO: &str = "tapaixx/tap-code-releases";
/// 公開發佈倉庫的所有已知名稱（現行預設名稱、舊名稱與改名後的新名稱）；僅供不分大小寫且完整相符時正規化為 [`PUBLIC_REPO`]。
pub(crate) const PUBLIC_REPO_ALIASES: &[&str] =
    &[PUBLIC_REPO, LEGACY_PUBLIC_REPO, "tapaixx/Tap-Code"];
/// 建置時綁定的來源倉庫（私有倉 CI 帶 `example/tap-code`，公開倉 CI 與本機建置為公開倉名稱）；
/// 用於辨識目前正在執行的版本是否來自開發版私有倉庫，決定跨頻道切換時是否允許換版。
const DEFAULT_REPO: &str = match option_env!("TAP_CODE_REPO") {
    Some(repo) if !repo.is_empty() => repo,
    _ => PUBLIC_REPO,
};

pub(crate) fn is_public_repo_alias(repo: &str) -> bool {
    let trimmed = repo.trim();
    PUBLIC_REPO_ALIASES
        .iter()
        .any(|alias| trimmed.eq_ignore_ascii_case(alias))
}

/// 將公開發佈倉庫的已知名稱或不同大小寫正規化為 [`PUBLIC_REPO`]；私有倉（如 `example/tap-code`）與其他倉庫原樣保留。
pub(crate) fn canonical_public_repo(repo: &str) -> String {
    let trimmed = repo.trim();
    if is_public_repo_alias(trimmed) {
        PUBLIC_REPO.to_string()
    } else {
        trimmed.to_string()
    }
}

fn resolve_build_repo(built_repo: Option<&str>) -> &str {
    match built_repo.map(str::trim).filter(|r| !r.is_empty()) {
        Some(repo) if !is_public_repo_alias(repo) => repo,
        _ => PUBLIC_REPO,
    }
}

fn default_repo() -> &'static str {
    resolve_build_repo(Some(DEFAULT_REPO))
}

pub(super) fn deserialize_canonical_repo<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let raw = String::deserialize(deserializer)?;
    Ok(canonical_public_repo(&raw))
}

pub(super) fn deserialize_canonical_repo_opt<'de, D>(
    deserializer: D,
) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let raw = Option::<String>::deserialize(deserializer)?;
    Ok(raw.map(|r| canonical_public_repo(&r)))
}
const GITHUB_API: &str = "https://api.github.com";
/// 連 GitHub 時網頁的位址（releases/latest 的轉址、releases/download/ 的下載）。
const GITHUB_WEB: &str = "https://github.com";
/// 下載時這麼久沒收到資料就當成斷線。
const STALL: Duration = Duration::from_secs(60);
/// 問 GitHub 的版本資訊最多等多久。
const ASK_FOR: Duration = Duration::from_secs(30);

/// 舊格式的版本號（semver）：X.Y.Z，或帶預發佈的 X.Y.Z-preview.5；`+` 之後的建置資訊不比。切換發佈格式之前的版本都是這種，
/// 新格式見 [`releases::Version`]。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Semver {
    core: (u64, u64, u64),
    pre: Vec<Ident>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Ident {
    Number(u64),
    Text(String),
}

impl Ord for Ident {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Ident::Number(a), Ident::Number(b)) => a.cmp(b),
            // 數字排在文字前面（semver 的規則）。
            (Ident::Number(_), Ident::Text(_)) => Ordering::Less,
            (Ident::Text(_), Ident::Number(_)) => Ordering::Greater,
            (Ident::Text(a), Ident::Text(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for Ident {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Semver {
    pub fn parse(text: &str) -> Option<Self> {
        let text = text.trim();
        let text = text.strip_prefix('v').unwrap_or(text);
        let text = text.split('+').next().unwrap_or(text);
        let (core, pre) = match text.split_once('-') {
            Some((core, pre)) => (core, Some(pre)),
            None => (text, None),
        };
        let mut numbers = core.split('.').map(|part| part.parse::<u64>().ok());
        let core = (numbers.next()??, numbers.next()??, numbers.next()??);
        if numbers.next().is_some() {
            return None;
        }
        let pre = match pre {
            None => Vec::new(),
            Some(pre) => pre
                .split('.')
                .map(|part| {
                    (!part.is_empty()).then(|| {
                        part.parse()
                            .map(Ident::Number)
                            .unwrap_or_else(|_| Ident::Text(part.into()))
                    })
                })
                .collect::<Option<Vec<_>>>()?,
        };
        Some(Self { core, pre })
    }
}

impl Ord for Semver {
    fn cmp(&self, other: &Self) -> Ordering {
        self.core
            .cmp(&other.core)
            .then_with(|| match (self.pre.is_empty(), other.pre.is_empty()) {
                (true, true) => Ordering::Equal,
                // 正式版比同一個號碼的預發佈新。
                (true, false) => Ordering::Greater,
                (false, true) => Ordering::Less,
                (false, false) => self.pre.cmp(&other.pre),
            })
    }
}

impl PartialOrd for Semver {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// 一份發佈版本的版本資訊（release.json，發佈包帶的加上部署腳本寫的）。更早的部署方式只記了 id、
/// backend（後端建自哪個提交）與 web（前端的提交）。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// stable、preview，或本機建的 local
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_version: Option<String>,
    /// 前端的內容指紋：一樣就是同一份前端
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_tree: Option<String>,
    /// 網頁版的內部建置號（新格式的發佈才有；webVersion 是用戶端的對外版本）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_build: Option<String>,
    /// 網頁版需要的最低執行內核（新格式的發佈才有）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web_min_core: Option<String>,
    /// 本版執行內核的接口兼容等級（整數，跨公開倉／私有倉統一）
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "web::u32_opt"
    )]
    pub core_api_level: Option<u32>,
    /// 本版執行內核要求的最低用戶端接口兼容等級
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "web::u32_opt"
    )]
    pub min_client_level: Option<u32>,
    /// 對應 `min_client_level` 的可讀最低用戶端版本提示
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_client_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_version: Option<String>,
    /// 後端的內容指紋：一樣時換過去不必重啟
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_tree: Option<String>,
    /// macOS 的 Tap-Code.app（發佈包的 macos/）的版本：內容沒改時沿用上一版的（跟前端、後端一樣）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
    /// macOS 的 Tap-Code.app（發佈包的 macos/）的內容指紋：跟代管服務的 App 不同時，換版本會換掉 App、重啟一次
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_tree: Option<String>,
    /// 各 CLI 對話解析的版本（「claude:4,codex:4」，見 harness::parser_versions）：編譯在後端裡，改了就是後端有改
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parsers: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub built_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backend: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub web: Option<String>,
}

fn read_info(dir: &Path) -> ReleaseInfo {
    fs::read(dir.join("release.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

/// 獨立安裝的網頁端（`<app>/web-client/current`）的版本資訊；沒有、或看不出版本時是 None。
fn standalone_web_meta(app: &Path) -> Option<web::WebMeta> {
    fs::read(app.join("web-client").join("current").join(web::META))
        .ok()
        .and_then(|bytes| web::WebMeta::parse(&bytes))
        .filter(|meta| !meta.version.trim().is_empty())
}

/// 更新從哪個頻道來。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Channel {
    /// 正式版（公開倉庫，`aa.bb`／舊 `vX.Y.Z`，匿名讀取）
    Stable,
    /// 預覽版（公開倉庫，也看正式版，匿名讀取）
    Preview,
    /// 開發版（使用者自行維護的私有倉庫與 GitHub 存取權杖，也看預覽與正式標籤）
    Dev,
}

impl Channel {
    pub fn parse(text: &str) -> Option<Self> {
        match text.trim() {
            "stable" => Some(Self::Stable),
            "preview" => Some(Self::Preview),
            "dev" => Some(Self::Dev),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Preview => "preview",
            Self::Dev => "dev",
        }
    }

    /// 此頻道是否納入預覽標籤（預覽版與開發版皆納入）。
    pub(super) fn includes_previews(self) -> bool {
        matches!(self, Self::Preview | Self::Dev)
    }
}

/// 開發環境獨立維護的開關、私有倉庫與權杖設定（存於 `<data>/update-dev.json`，私有權限，權杖絕不經 API 回傳或寫入日誌）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DevConfig {
    /// 是否啟用開發環境；舊版設定檔無此欄時，有填 `repo` 即視為啟用。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, deserialize_with = "deserialize_canonical_repo")]
    pub repo: String,
    #[serde(default)]
    pub token: String,
}

impl DevConfig {
    pub fn is_enabled(&self) -> bool {
        self.enabled.unwrap_or(!self.repo.is_empty())
    }
}

/// 整理並驗證倉庫格式：接受 `owner/repo` 或 `https://github.com/owner/repo[.git]`。
fn normalize_repo(raw: &str) -> Result<String, String> {
    let mut text = raw.trim();
    for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
        if let Some(rest) = text.strip_prefix(prefix) {
            text = rest;
            break;
        }
    }
    let text = text.trim_matches('/');
    let text = text.strip_suffix(".git").unwrap_or(text);
    let mut parts = text.split('/');
    let (Some(owner), Some(repo), None) = (parts.next(), parts.next(), parts.next()) else {
        return Err("私有仓库格式有误，请填写 owner/repo 或 GitHub 仓库地址".into());
    };
    let valid_part = |part: &str| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    };
    if !valid_part(owner) || !valid_part(repo) {
        return Err("私有仓库格式有误，请填写 owner/repo 或 GitHub 仓库地址".into());
    }
    Ok(canonical_public_repo(&format!("{owner}/{repo}")))
}

fn validate_token(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("GitHub 访问令牌不能包含换行或空白字符".into());
    }
    Ok(trimmed.to_string())
}

fn read_dev_config(data: &Path) -> DevConfig {
    fs::read(data.join("update-dev.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn write_dev_config(data: &Path, config: &DevConfig) -> Result<(), String> {
    use std::io::Write;
    let dest = data.join("update-dev.json");
    let tmp = data.join(format!(".update-dev-{}.tmp", uuid::Uuid::new_v4()));
    let bytes = serde_json::to_vec_pretty(config)
        .map_err(|error| format!("序列化开发版配置失败：{error}"))?;
    let mut file = crate::system::access::private_file(&tmp)
        .map_err(|error| format!("保存开发版配置失败：{error}"))?;
    if let Err(error) = file.write_all(&bytes).and_then(|_| file.sync_all()) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("保存开发版配置失败：{error}"));
    }
    drop(file);
    if let Err(error) = fs::rename(&tmp, &dest) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("保存开发版配置失败：{error}"));
    }
    Ok(())
}

/// 沒選過頻道時：照正在用的那一版；更早的部署方式（每個提交一版、沒有版本號）算預覽版，本機建的算正式版。
/// 部署腳本（current_channel）照同樣的規則。
fn default_channel(installed: &ReleaseInfo) -> Channel {
    match installed.channel.as_deref().and_then(Channel::parse) {
        Some(channel) => channel,
        None if installed.version.is_none() => Channel::Preview,
        None => Channel::Stable,
    }
}

/// 頻道：選過就照選的（資料目錄的 update-channel，部署腳本的 tap-code channel 改的是同一個檔）。
fn channel_of(data: &Path, installed: &ReleaseInfo) -> Channel {
    fs::read_to_string(data.join("update-channel"))
        .ok()
        .and_then(|text| Channel::parse(&text))
        .unwrap_or_else(|| default_channel(installed))
}

/// 一份發佈版本（或更新包）帶著網頁客户端：React 網頁端（web/）或 Flutter 網頁版（app-web/）至少一份。
/// 舊版發佈包包含 web/；現行發佈包只帶 app-web/。
fn has_pages(dir: &Path) -> bool {
    dir.join("web/index.html").is_file() || dir.join("app-web/index.html").is_file()
}

/// 部署的位置（scripts/tap-code.sh）：`<app>/releases/<id>/` 是完整的一份發佈版本（後端、網頁客户端、插件、
/// 主題與部署腳本），`<app>/current` 連到正在用的那份（服務的發佈資訊照它找，見 RELEASE_DIR）。
struct Layout {
    app: PathBuf,
    /// 正在用的發佈版本（current 連到的那份）
    current: String,
    /// 部署的名稱（`tap-code --name`，就是 app 資料夾的名稱）
    name: String,
}

impl Layout {
    fn release(&self, id: &str) -> PathBuf {
        self.app.join("releases").join(id)
    }

    fn info(&self, id: &str) -> ReleaseInfo {
        read_info(&self.release(id))
    }

    /// 下載好、還沒換過去的發佈版本放在這裡。
    fn pending(&self) -> PathBuf {
        self.app.join("pending")
    }

    /// 完整的執行內核發佈版本：包含執行檔，且具備 `release.json`、部署腳本或舊版網頁目錄任一標記
    /// （純執行內核包不再要求內建網頁目錄，亦相容舊版無 `release.json` 或從原始碼安裝的部署）。
    fn complete(&self, id: &str) -> bool {
        let dir = self.release(id);
        dir.join(SERVER_BIN).is_file()
            && (dir.join("release.json").is_file()
                || dir.join(DEPLOY_SCRIPT).is_file()
                || has_pages(&dir))
    }

    fn releases(&self) -> Vec<String> {
        let mut releases: Vec<String> = fs::read_dir(self.app.join("releases"))
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| entry.file_name().into_string().ok())
            .filter(|name| !name.starts_with('.'))
            .collect();
        releases.sort();
        releases
    }

    /// 比正在用的舊的裡面最新的那一份（回到上一版之後再回，就再往前一版；跟部署腳本選的一樣）。
    fn previous(&self) -> Option<String> {
        self.releases()
            .into_iter()
            .filter(|name| name.as_str() < self.current.as_str() && self.complete(name))
            .next_back()
    }

    /// 換到 `id` 要不要重啟服務：後端換了（`server_changes_to`），或那一版帶的 Tap-Code.app 跟代管服務的不同
    /// （`app_changes_to`）。部署腳本照同樣的規則決定。
    fn restarts_for(&self, id: &str) -> bool {
        self.restarts_with_app(id, service_app_tree().as_deref())
    }

    fn restarts_with_app(&self, id: &str, app: Option<&str>) -> bool {
        self.app_changes_to(id, app) || self.server_changes_to(id)
    }

    /// 換到 `id` 時代管服務的 Tap-Code.app（`app` 是它記著的內容指紋）會不會跟著換：那一版帶著 App 的材料、
    /// 內容指紋不同（見 `app_changes`）。
    fn app_changes_to(&self, id: &str, app: Option<&str>) -> bool {
        self.release(id).join("macos/Tap-Code").is_file() && app_changes(app, &self.info(id))
    }

    /// 換到 `id` 時後端換不換：同一個檔案（只換前端的版本共用後端）、內容指紋一樣，或（更早的部署方式）建自
    /// 同一個提交就不換。
    fn server_changes_to(&self, id: &str) -> bool {
        let binary = |id: &str| self.release(id).join(SERVER_BIN);
        if same_file(&binary(id), &binary(&self.current)) {
            return false;
        }
        let (target, current) = (self.info(id), self.info(&self.current));
        match (target.server_tree, current.server_tree) {
            (Some(target), Some(current)) => target != current,
            _ => !matches!(
                (target.backend, current.backend),
                (Some(target), Some(current)) if target == current
            ),
        }
    }

    /// 回到上一版用的部署腳本：正在用的那份帶的；更早的部署方式沒帶時，用最新一份帶了的，再沒有就用
    /// 服務工作目錄（以前是倉庫）裡的 scripts/tap-code.sh。
    fn script(&self) -> Option<PathBuf> {
        std::iter::once(self.current.clone())
            .chain(self.releases().into_iter().rev())
            .map(|id| self.release(&id).join(DEPLOY_SCRIPT))
            .find(|path| path.is_file())
            .or_else(|| {
                if cfg!(windows) {
                    return None;
                }
                let legacy = std::env::current_dir().ok()?.join("scripts/tap-code.sh");
                legacy.is_file().then_some(legacy)
            })
    }
}

#[cfg(unix)]
fn same_file(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    matches!(
        (fs::metadata(a), fs::metadata(b)),
        (Ok(a), Ok(b)) if a.dev() == b.dev() && a.ino() == b.ino()
    )
}

#[cfg(not(unix))]
fn same_file(_: &Path, _: &Path) -> bool {
    false
}

/// Windows 若以 `current.txt` 指標檔記錄現行版本資料夾名稱（無目錄聯結時備援），只接受單一安全資料夾名。
fn read_current_pointer(app: &Path) -> Option<String> {
    let raw = fs::read_to_string(app.join("current.txt")).ok()?;
    let id = raw.trim();
    if id.is_empty() || id.starts_with('.') || id.contains(['/', '\\']) || id.contains("..") {
        return None;
    }
    Some(id.to_string())
}

fn build_layout(app: PathBuf, release: String, unavailable: &str) -> Result<Layout, String> {
    let name = app
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(unavailable)?
        .to_string();
    let layout = Layout {
        app,
        current: release,
        name,
    };
    if !layout.complete(&layout.current) {
        return Err(unavailable.into());
    }
    Ok(layout)
}

/// 從正在用的發佈版本（`<app>/current`，發佈資訊的資料夾）看出部署的位置；不是部署腳本裝的（開發、預覽）時
/// 說明原因。Windows 支援目錄聯結 `current` 與 `current.txt` 指標檔。
fn layout_of(current: &Path) -> Result<Layout, String> {
    let unavailable = "这个环境不是用部署脚本安装的（开发或预览），不能从这里更新";
    if current.file_name().is_some_and(|name| name == "current") {
        let app = current.parent().ok_or(unavailable)?.to_path_buf();
        let release = fs::read_link(current)
            .ok()
            .and_then(|target| target.file_name()?.to_str().map(String::from))
            .or_else(|| read_current_pointer(&app))
            .ok_or(unavailable)?;
        return build_layout(app, release, unavailable);
    }
    if let Some(releases_dir) = current.parent() {
        if releases_dir
            .file_name()
            .is_some_and(|name| name == "releases")
        {
            if let Some(app) = releases_dir.parent() {
                if let (Some(id), Some(pointed)) = (
                    current.file_name().and_then(|n| n.to_str()),
                    read_current_pointer(app),
                ) {
                    if id == pointed {
                        return build_layout(app.to_path_buf(), pointed, unavailable);
                    }
                }
            }
        }
    }
    Err(unavailable.into())
}

/// 發佈的一個附件（GitHub API 的 asset：`url` 是 API 的位址，下載要帶 Accept: application/octet-stream）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Asset {
    id: u64,
    name: String,
    size: u64,
    url: String,
    /// 附件的標籤（GitHub 頁面上代替檔名顯示）：原生用戶端的附件寫著建置號（見 `label_build`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    label: Option<String>,
    /// 用瀏覽器下載的網址（不經 API，原生用戶端的「下载」打開它）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    browser_download_url: Option<String>,
}

/// 原生用戶端（app/ 的 iOS、macOS、Android、Windows 版）的附件：release.yml 發佈之後由 runner 補到同一個 Release
/// （Mac 上的 release-ios.yml、release-app-macos.yml，Linux 上的 release-android.yml，Windows 上的 release-windows.yml），
/// 檔名固定，標籤寫「<檔名> (build <建置號>)」。
const CLIENT_ASSETS: [(&str, &str); 4] = [
    ("ios", "Tap-Code-ios-unsigned.ipa"),
    ("macos", "Tap-Code-macos-unsigned.zip"),
    ("android", "Tap-Code-android-arm64.apk"),
    ("windows", "Tap-Code-windows-x64-unsigned.zip"),
];

/// 一個原生用戶端在 Release 上可以下載的一份。runner 沒在跑（例如 Mac 睡著）或工作被略過時附件晚到、或仍是上一次
/// 建的：照標籤寫的建置號判斷是哪一次建的，App 只在比自己新時提示（app/lib/logic/update.dart 的 `newerClient`）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ClientBuild {
    /// ios、macos、android、windows
    platform: String,
    /// 建置號：改過 app/ 的提交數（第一個父提交那一條線），跟 App 編進去的 TAP_CODE_CLIENT_BUILD 同一個數。
    build: u64,
    name: String,
    size: u64,
    /// 下載的網址（GitHub 的 browser_download_url）。
    url: String,
    /// 對應 `.sha256` 校驗檔的下載網址（沒有時省略）。
    #[serde(rename = "sha256Url", default, skip_serializing_if = "Option::is_none")]
    sha256_url: Option<String>,
    /// 對應 `.sig` Ed25519 簽章檔的下載網址（沒有時省略；舊的 preview、iOS、Android 沒有）。
    #[serde(rename = "sigUrl", default, skip_serializing_if = "Option::is_none")]
    sig_url: Option<String>,
    /// 附件在 GitHub API 的位址（`api.github.com/.../releases/assets/<id>`）；私有倉庫下載前由後端帶權杖換成
    /// 免驗證的預簽名網址，不寫入 `/system/update/summary`。
    #[serde(rename = "apiUrl", default, skip_serializing_if = "Option::is_none")]
    api_url: Option<String>,
    /// 對應 `.sha256` 附件在 GitHub API 的位址（僅儲存在本機檢查快取，不寫入摘要）。
    #[serde(
        rename = "sha256ApiUrl",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    sha256_api_url: Option<String>,
    /// 對應 `.sig` 附件在 GitHub API 的位址（僅儲存在本機檢查快取，不寫入摘要）。
    #[serde(rename = "sigApiUrl", default, skip_serializing_if = "Option::is_none")]
    sig_api_url: Option<String>,
    /// 那一份所在的 Release 頁面。
    #[serde(default)]
    page: Option<String>,
    /// 用戶端的對外版本（`pre-0.1.3`、`0.1`）：新格式的附件才有；固定檔名的舊附件沒有，頁面上也不寫這一項。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    version: Option<String>,
    /// 此用戶端發佈所屬的更新頻道（`stable`、`preview` 或 `dev`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    channel: Option<String>,
    /// 用戶端自身的接口兼容等級（來自 `Tap-Code-<ver>-release.json`）。
    #[serde(
        rename = "clientApiLevel",
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "web::u32_opt"
    )]
    client_api_level: Option<u32>,
    /// 此用戶端要求的最低執行內核接口兼容等級（來自 `Tap-Code-<ver>-release.json`）。
    #[serde(
        rename = "minCoreLevel",
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "web::u32_opt"
    )]
    min_core_level: Option<u32>,
    /// 對應 `min_core_level` 的可讀最低執行內核版本提示。
    #[serde(
        rename = "minCoreVersion",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    min_core_version: Option<String>,
    /// 同 Release 上的版本資訊附件（僅檢查當下讀取相容欄位，不寫入快取或摘要）。
    #[serde(skip)]
    meta_asset: Option<Asset>,
}

/// 頻道裡找到的最新一版。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
    version: String,
    /// 正式版（新格式的 `aa.bb`、舊格式的 vX.Y.Z）是 stable，預覽版是 preview
    channel: String,
    /// Release 的說明（更新說明）
    notes: String,
    /// 用戶端版本線（`Line::App`）聚合後的雙語更新說明
    #[serde(default, skip_serializing_if = "String::is_empty")]
    app_notes: String,
    published_at: Option<String>,
    info: ReleaseInfo,
    bundle: Asset,
    checksum: Asset,
    /// 頻道看得到的各原生用戶端最新的一份（更早的後端記下的檢查結果沒有這一項）。
    #[serde(default)]
    clients: Vec<ClientBuild>,
    /// 當最新原生用戶端要求更新的執行內核時，同頻道中與目前執行內核相容的最新回退版。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    compatible_clients: Vec<ClientBuild>,
    /// 頻道看得到、用戶端這條線最新的網頁版的包（新格式才有；單獨更新網頁版在之後的版本才做）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    web: Option<releases::WebRelease>,
    /// 取得這一版的 GitHub 倉庫（`owner/repo`），供跨頻道／換倉切換核對。
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
    /// 這一版是 API 配額用完時從網頁的 releases/latest 轉址找到的：沒有用戶端的資訊，檢查時沿用上一次的。
    #[serde(skip)]
    by_redirect: bool,
}

/// GitHub API 的 Release（只取用到的）。
#[derive(Debug, Default, Deserialize)]
struct GhRelease {
    #[serde(default)]
    tag_name: String,
    /// 草稿：有寫入權的權杖才看得到，還沒發出，不取。
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    published_at: Option<String>,
    #[serde(default)]
    html_url: Option<String>,
    #[serde(default)]
    assets: Vec<Asset>,
}

/// 附件標籤裡的建置號：「Tap-Code-ios-unsigned.ipa (build 431)」是 431。沒有標籤（更早上傳的附件）、沒寫建置號、
/// 寫的不是正整數時是 None。
fn label_build(label: &str) -> Option<u64> {
    let (_, rest) = label.rsplit_once("build")?;
    let digits: String = rest
        .trim_start_matches([' ', ':', '='])
        .chars()
        .take_while(char::is_ascii_digit)
        .collect();
    digits.parse().ok().filter(|build| *build > 0)
}

/// 幾個 Release（頻道看得到的）裡各原生用戶端建置號最大的一份。附件還沒到、標籤沒寫建置號、沒有下載網址的不算：
/// 認不出來就不提示，不會拿上一次建的當成新的。
fn client_builds<'a>(releases: impl IntoIterator<Item = &'a GhRelease>) -> Vec<ClientBuild> {
    let mut found: Vec<ClientBuild> = Vec::new();
    for release in releases {
        for (platform, name) in CLIENT_ASSETS {
            let Some(asset) = release.assets.iter().find(|asset| asset.name == name) else {
                continue;
            };
            let (Some(build), Some(url)) = (
                asset.label.as_deref().and_then(label_build),
                asset.browser_download_url.clone(),
            ) else {
                continue;
            };
            let sha256_asset = release
                .assets
                .iter()
                .find(|a| a.name == format!("{name}.sha256"));
            let sig_asset = release
                .assets
                .iter()
                .find(|a| a.name == format!("{name}.sig"));
            let sha256_url = sha256_asset.and_then(|a| a.browser_download_url.clone());
            let sig_url = sig_asset.and_then(|a| a.browser_download_url.clone());
            let api_url = (!asset.url.is_empty()).then(|| asset.url.clone());
            let sha256_api_url =
                sha256_asset.and_then(|a| (!a.url.is_empty()).then(|| a.url.clone()));
            let sig_api_url = sig_asset.and_then(|a| (!a.url.is_empty()).then(|| a.url.clone()));
            let client = ClientBuild {
                platform: platform.into(),
                build,
                name: name.into(),
                size: asset.size,
                url,
                sha256_url,
                sig_url,
                api_url,
                sha256_api_url,
                sig_api_url,
                page: release.html_url.clone(),
                version: None,
                channel: None,
                client_api_level: None,
                min_core_level: None,
                min_core_version: None,
                meta_asset: None,
            };
            match found.iter_mut().find(|item| item.platform == platform) {
                Some(item) if item.build < build => *item = client,
                Some(_) => {}
                None => found.push(client),
            }
        }
    }
    found
}

fn client_entry_json(
    client: &ClientBuild,
    current_core_level: u32,
    target_core_level: u32,
    fallback: Option<&ClientBuild>,
) -> Value {
    let mut value = json!({
        "build": client.build,
        "name": client.name,
        "size": client.size,
        "url": client.url,
        "page": client.page,
    });
    if let Some(sha256_url) = &client.sha256_url {
        value["sha256Url"] = json!(sha256_url);
    }
    if let Some(sig_url) = &client.sig_url {
        value["sigUrl"] = json!(sig_url);
    }
    // 新格式的附件才有對外版本；舊的固定檔名照舊只有上面五項。
    if let Some(version) = &client.version {
        value["version"] = json!(version);
    }
    if let Some(channel) = &client.channel {
        value["channel"] = json!(channel);
    }
    if let Some(level) = client.client_api_level {
        value["clientApiLevel"] = json!(level);
    }
    if let Some(min_level) = client.min_core_level {
        value["minCoreLevel"] = json!(min_level);
        value["compatibleWithCurrentCore"] = json!(current_core_level >= min_level);
        value["compatibleWithTargetCore"] = json!(target_core_level >= min_level);
    }
    if let Some(min_ver) = &client.min_core_version {
        value["minCoreVersion"] = json!(min_ver);
    }
    if let Some(fallback) = fallback {
        value["compatibleFallback"] =
            client_entry_json(fallback, current_core_level, target_core_level, None);
    }
    value
}

/// 給頁面看的樣子：平台對到那一份（`{"ios": {"build": 431, "url": …}}`），沒有的平台不寫。
fn clients_value_with_compat(
    clients: &[ClientBuild],
    compatible_clients: &[ClientBuild],
    current_core_level: u32,
    target_core_level: u32,
) -> Value {
    Value::Object(
        clients
            .iter()
            .map(|client| {
                let compatible_current = client
                    .min_core_level
                    .is_none_or(|min| current_core_level >= min);
                let fallback = (!compatible_current).then(|| {
                    compatible_clients
                        .iter()
                        .find(|cand| cand.platform == client.platform)
                });
                (
                    client.platform.clone(),
                    client_entry_json(
                        client,
                        current_core_level,
                        target_core_level,
                        fallback.flatten(),
                    ),
                )
            })
            .collect(),
    )
}

#[cfg(test)]
fn clients_value(clients: &[ClientBuild]) -> Value {
    clients_value_with_compat(
        clients,
        &[],
        crate::compat::CORE_API_LEVEL,
        crate::compat::CORE_API_LEVEL,
    )
}

/// 舊格式的一個 Release 的附件裡最新、完整的一組：版本資訊（tap-code-<版本>-release.json）、這個平台的發佈包與
/// 它的校驗碼。預覽版發佈時先傳新的、最後才刪舊的，所以照版本挑、三個都在才算。
fn pick_for<'a>(
    assets: &'a [Asset],
    platform: &str,
) -> Option<(Semver, String, &'a Asset, &'a Asset, &'a Asset)> {
    assets
        .iter()
        .filter_map(|meta| {
            let version = meta
                .name
                .strip_prefix("tap-code-")?
                .strip_suffix("-release.json")?;
            let parsed = Semver::parse(version)?;
            let bundle_name = bundle_name_for(version, platform);
            let checksum_name = format!("{bundle_name}.sha256");
            let bundle = assets.iter().find(|asset| asset.name == bundle_name)?;
            let checksum = assets.iter().find(|asset| asset.name == checksum_name)?;
            Some((parsed, version.to_string(), meta, bundle, checksum))
        })
        .max_by(|a, b| a.0.cmp(&b.0))
}

fn client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        crate::net_proxy::apply_env_proxy(
            reqwest::Client::builder()
                .user_agent(format!("Tap-Code/{}", crate::VERSION))
                .connect_timeout(Duration::from_secs(15)),
        )
        .build()
        .unwrap_or_default()
    })
}

/// 去哪裡找發佈版本：GitHub 的 API（測試換成本機的假伺服器）、倉庫與（僅開發版／明確覆寫的）權杖。
pub struct Source {
    api: String,
    repo: String,
    token: Option<String>,
    /// GitHub 網頁的位址（releases/latest 的轉址、不經 API 的下載）：連 GitHub 時是 https://github.com；換了 API
    /// 的（測試、自架）要另外設 TAP_CODE_UPDATE_WEB，沒設時不用轉址。
    web: Option<String>,
}

/// 不跟著轉址走的 HTTP 用戶端：讀網頁的 releases/latest 轉到哪個 tag。
fn plain_client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        crate::net_proxy::apply_env_proxy(
            reqwest::Client::builder()
                .user_agent(format!("Tap-Code/{}", crate::VERSION))
                .connect_timeout(Duration::from_secs(15))
                .redirect(reqwest::redirect::Policy::none()),
        )
        .build()
        .unwrap_or_default()
    })
}

impl Source {
    /// 依頻道取得更新來源：
    /// - `Stable` / `Preview`：預設匿名讀取公開倉庫 `tapaixx/tapcode`，絕不讀取本機 `gh` 登入態；
    ///   僅在測試或自架鏡像同時明確設定 `TAP_CODE_UPDATE_REPO` 時允許覆寫倉庫與 `TAP_CODE_GITHUB_TOKEN`。
    /// - `Dev`：使用 `<data>/update-dev.json` 內維護的私有倉庫與權杖（命令列或測試可由 `TAP_CODE_UPDATE_REPO` /
    ///   `TAP_CODE_GITHUB_TOKEN` 兜底），同樣不自動借用本機 `gh` 憑據。
    pub fn for_channel(data: &Path, channel: Channel) -> Result<Self, String> {
        let var = |key: &str| {
            std::env::var(key)
                .ok()
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
        };
        let api = var("TAP_CODE_UPDATE_API").unwrap_or_else(|| GITHUB_API.into());
        let api = api.trim_end_matches('/').to_string();
        let web = var("TAP_CODE_UPDATE_WEB")
            .map(|web| web.trim_end_matches('/').to_string())
            .or_else(|| (api == GITHUB_API).then(|| GITHUB_WEB.into()));
        match channel {
            Channel::Stable | Channel::Preview => {
                let env_repo = var("TAP_CODE_UPDATE_REPO").map(|r| canonical_public_repo(&r));
                let token = if env_repo.is_some() {
                    var("TAP_CODE_GITHUB_TOKEN")
                } else {
                    None
                };
                Ok(Self {
                    repo: env_repo.unwrap_or_else(|| PUBLIC_REPO.into()),
                    api,
                    token,
                    web,
                })
            }
            Channel::Dev => {
                let dev = read_dev_config(data);
                let env_repo = var("TAP_CODE_UPDATE_REPO").map(|r| canonical_public_repo(&r));
                if !dev.is_enabled() && env_repo.is_none() {
                    return Err("请先开启开发环境并填写私有仓库地址".into());
                }
                let repo = if !dev.repo.is_empty() {
                    dev.repo
                } else if let Some(env_repo) = env_repo {
                    env_repo
                } else {
                    return Err("请先在「开发环境」中填写私有仓库地址".into());
                };
                let token = if !dev.token.is_empty() {
                    Some(dev.token)
                } else {
                    var("TAP_CODE_GITHUB_TOKEN")
                };
                Ok(Self {
                    repo,
                    api,
                    token,
                    web,
                })
            }
        }
    }

    /// 依獨立的 `WebUpdater` 開發環境設定（`<data>/web-update-dev.json`）取得更新來源，與執行內核的 `update-dev.json` 完全分離。
    #[allow(dead_code)]
    pub(super) fn for_web_channel(dev: &DevConfig, channel: Channel) -> Result<Self, String> {
        Self::for_web_channel_with_api(dev, channel, None)
    }

    pub(super) fn for_web_channel_with_api(
        dev: &DevConfig,
        channel: Channel,
        api_override: Option<&str>,
    ) -> Result<Self, String> {
        let var = |key: &str| {
            std::env::var(key)
                .ok()
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
        };
        let api = api_override
            .map(str::to_string)
            .or_else(|| var("TAP_CODE_UPDATE_API"))
            .unwrap_or_else(|| GITHUB_API.into());
        let api = api.trim_end_matches('/').to_string();
        let web = if api_override.is_some() {
            None
        } else {
            var("TAP_CODE_UPDATE_WEB")
                .map(|web| web.trim_end_matches('/').to_string())
                .or_else(|| (api == GITHUB_API).then(|| GITHUB_WEB.into()))
        };
        match channel {
            Channel::Stable | Channel::Preview => {
                let env_repo = if api_override.is_some() {
                    None
                } else {
                    var("TAP_CODE_UPDATE_REPO").map(|r| canonical_public_repo(&r))
                };
                let token = if env_repo.is_some() {
                    var("TAP_CODE_GITHUB_TOKEN")
                } else {
                    None
                };
                Ok(Self {
                    repo: env_repo.unwrap_or_else(|| PUBLIC_REPO.into()),
                    api,
                    token,
                    web,
                })
            }
            Channel::Dev => {
                let env_repo = if api_override.is_some() {
                    None
                } else {
                    var("TAP_CODE_UPDATE_REPO").map(|r| canonical_public_repo(&r))
                };
                if !dev.is_enabled() && env_repo.is_none() {
                    return Err("请先开启网页端开发环境并填写私有仓库地址".into());
                }
                let repo = if !dev.repo.is_empty() {
                    dev.repo.clone()
                } else if let Some(env_repo) = env_repo {
                    env_repo
                } else {
                    return Err("请先在网页端「开发环境」中填写私有仓库地址".into());
                };
                let token = if !dev.token.is_empty() {
                    Some(dev.token.clone())
                } else if api_override.is_none() {
                    var("TAP_CODE_GITHUB_TOKEN")
                } else {
                    None
                };
                Ok(Self {
                    repo,
                    api,
                    token,
                    web,
                })
            }
        }
    }

    /// 獨立查詢指定頻道的最新網頁版候選（`Line::App` 的 `Tap-Code-<ver>-web.tar.gz` + `.sha256` + `Tap-Code-<ver>-release.json`）。
    async fn latest_web_candidate(
        &self,
        channel: Channel,
    ) -> Result<Option<web::WebCandidate>, String> {
        let mut all: Vec<GhRelease> = Vec::new();
        for page in 1..=releases::MAX_PAGES {
            let url = format!(
                "{}/repos/{}/releases?per_page={}&page={page}",
                self.api,
                self.repo,
                releases::PER_PAGE
            );
            let Some(batch) = self.json::<Vec<GhRelease>>(&url).await? else {
                break;
            };
            let full = batch.len() >= releases::PER_PAGE;
            all.extend(batch);
            if !full || releases::web_complete(&all, channel) {
                break;
            }
        }
        let Some((mut web_rel, eff_channel, published_at, notes)) =
            releases::find_web_only(&all, channel)
        else {
            return Ok(None);
        };
        let meta_bytes = self.small(&web_rel.meta).await?;
        let meta = web::WebMeta::parse(&meta_bytes)
            .filter(|m| m.version == web_rel.version)
            .ok_or_else(|| format!("{} 格式有误", web_rel.meta.name))?;
        if meta.min_core.is_none() && meta.min_core_level.is_none() {
            return Err("网页客户端的发布信息缺少兼容要求字段".into());
        }
        web_rel.min_core = meta.min_core.clone();
        web_rel.min_core_level = meta.min_core_level;
        web_rel.min_core_version = meta.min_core_version.clone();
        web_rel.build = meta.build.clone();
        Ok(Some(web::WebCandidate {
            release: web_rel,
            channel: eff_channel.as_str().into(),
            notes,
            published_at,
            commit: meta.commit,
            web_tree: meta.web_tree,
            client_api_level: meta.client_api_level,
            repo: Some(self.repo.clone()),
        }))
    }

    fn get(&self, url: &str, accept: &str) -> reqwest::RequestBuilder {
        let request = client()
            .get(url)
            .header("Accept", accept)
            .header("X-GitHub-Api-Version", "2022-11-28");
        // token 只送給設定的 API（下載轉址到別的主機時 reqwest 也會拿掉）。
        match &self.token {
            Some(token) if url.starts_with(&self.api) => request.bearer_auth(token),
            _ => request,
        }
    }

    /// 送出請求並看回應的狀態；找不到（404）時是 None。
    async fn send(
        &self,
        request: reqwest::RequestBuilder,
        what: &str,
    ) -> Result<Option<reqwest::Response>, String> {
        let response = tokio::time::timeout(ASK_FOR, request.send())
            .await
            .map_err(|_| format!("{what}：GitHub 没有回应"))?
            .map_err(|error| format!("{what}：连不上 GitHub（{}）", short_error(&error)))?;
        let status = response.status();
        if status == reqwest::StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if rate_limited(status, response.headers()) {
            return Err(format!("{what}：{RATE_LIMITED}"));
        }
        if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
            return Err(format!(
                "{what}：GitHub 拒绝访问，请检查开发版的私有仓库地址与 GitHub 访问令牌"
            ));
        }
        if !status.is_success() {
            return Err(format!("{what}：GitHub 回应 {status}"));
        }
        Ok(Some(response))
    }

    async fn release(&self, path: &str) -> Result<Option<GhRelease>, String> {
        self.json(&format!("{}/repos/{}/releases/{path}", self.api, self.repo))
            .await
    }

    /// 經 API 讀一份 JSON；找不到（404）時是 None。
    async fn json<T: serde::de::DeserializeOwned>(&self, url: &str) -> Result<Option<T>, String> {
        let what = "读取发布版本";
        let Some(response) = self
            .send(self.get(url, "application/vnd.github+json"), what)
            .await?
        else {
            return Ok(None);
        };
        let bytes = tokio::time::timeout(ASK_FOR, response.bytes())
            .await
            .map_err(|_| format!("{what}：GitHub 没有回应"))?
            .map_err(|error| format!("{what}：{}", short_error(&error)))?;
        serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| format!("{what}：GitHub 的回应看不懂"))
    }

    /// 發佈的 Release 清單（新的在前），一頁一頁讀，最多 `MAX_PAGES` 頁：上一頁沒滿（後面沒有了）或要找的都找到了就
    /// 不再讀（見 `releases::complete`）。倉庫裡一個 Release 都沒有（404）時是空的。
    async fn releases(&self, channel: Channel) -> Result<Vec<GhRelease>, String> {
        let mut all: Vec<GhRelease> = Vec::new();
        for page in 1..=releases::MAX_PAGES {
            let url = format!(
                "{}/repos/{}/releases?per_page={}&page={page}",
                self.api,
                self.repo,
                releases::PER_PAGE
            );
            let Some(batch) = self.json::<Vec<GhRelease>>(&url).await? else {
                break;
            };
            let full = batch.len() >= releases::PER_PAGE;
            all.extend(batch);
            if !full || releases::complete(&all, channel, PLATFORM) {
                break;
            }
        }
        Ok(all)
    }

    async fn asset(&self, asset: &Asset) -> Result<reqwest::Response, String> {
        let what = format!("下载 {}", asset.name);
        // 沒有登入時用網頁的下載網址：不經 API，不耗每小時 60 次的配額（私有倉要經 API 帶 token）。
        let url = match (&self.token, &asset.browser_download_url) {
            (None, Some(url)) => url,
            _ => &asset.url,
        };
        self.send(self.get(url, "application/octet-stream"), &what)
            .await?
            .ok_or_else(|| format!("{what}：GitHub 上没有这个文件"))
    }

    async fn small(&self, asset: &Asset) -> Result<Vec<u8>, String> {
        let response = self.asset(asset).await?;
        let bytes = tokio::time::timeout(ASK_FOR, response.bytes())
            .await
            .map_err(|_| format!("下载 {}：GitHub 没有回应", asset.name))?
            .map_err(|error| format!("下载 {}：{}", asset.name, short_error(&error)))?;
        Ok(bytes.to_vec())
    }

    /// 透過 GitHub API 附件位址換取免驗證的預簽名下載網址（`Accept: application/octet-stream` 回傳 302 Location）。
    /// 不下載檔案本體、不跟隨轉址，並確認權杖只送給 `self.api` 同來源主機。
    async fn resolve_asset_url(&self, api_url: &str, what: &str) -> Result<String, String> {
        if !same_origin(api_url, &self.api) {
            return Err(format!("{what}：附件地址无效"));
        }
        let mut request = plain_client()
            .get(api_url)
            .header("Accept", "application/octet-stream")
            .header("X-GitHub-Api-Version", "2022-11-28");
        if let Some(token) = &self.token {
            request = request.bearer_auth(token);
        }
        let response = tokio::time::timeout(ASK_FOR, request.send())
            .await
            .map_err(|_| format!("{what}：GitHub 没有回应"))?
            .map_err(|error| format!("{what}：连不上 GitHub（{}）", short_error(&error)))?;
        let status = response.status();
        if status == reqwest::StatusCode::NOT_FOUND {
            return Err(format!("{what}：GitHub 上没有这个文件，请重新检查更新"));
        }
        if rate_limited(status, response.headers()) {
            return Err(format!("{what}：{RATE_LIMITED}"));
        }
        if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
            return Err(format!(
                "{what}：GitHub 拒绝访问，请检查开发版的私有仓库地址与 GitHub 访问令牌"
            ));
        }
        if status.is_redirection() {
            let location = response
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|value| value.to_str().ok())
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .ok_or_else(|| format!("{what}：GitHub 未返回下载地址"))?;
            if !valid_download_location(location, &self.api) {
                return Err(format!("{what}：下载地址未使用受保护的 HTTPS 连接"));
            }
            return Ok(location.to_string());
        }
        Err(format!("{what}：GitHub 回应 {status}"))
    }

    /// 頻道的最新一版；一版都還沒發佈時是 None。預覽版頻道也看正式版：剛打標籤、main 還沒再推送時，正式版比預覽版
    /// 新。讀一次 Release 清單，同時找出執行內核、網頁版與原生用戶端；
    /// 新格式一律比舊格式新，裝的是新格式時不取舊格式（`releases::find`）。
    pub async fn latest(
        &self,
        channel: Channel,
        installed: &ReleaseInfo,
    ) -> Result<Option<Candidate>, String> {
        let legacy = releases::legacy_installed(installed.version.as_deref());
        let mut list = match self.releases(channel).await {
            Ok(list) => list,
            Err(error) => {
                // 正式頻道、沒有登入（多半是匿名的配額用完）：改從網頁的 releases/latest 轉址找，不耗 API 配額。
                if channel == Channel::Stable && self.token.is_none() {
                    if let Ok(Some(candidate)) = self.latest_by_redirect().await {
                        return Ok(Some(candidate));
                    }
                }
                return Err(error);
            }
        };
        // 裝的還是舊格式：滾動的 preview Release 不在讀到的幾頁裡時，照以前直接讀它。
        if legacy && channel.includes_previews() && !releases::has_legacy_preview(&list) {
            if let Some(mut release) = self.release("tags/preview").await? {
                if release.tag_name.is_empty() {
                    release.tag_name = releases::LEGACY_PREVIEW.into();
                }
                list.push(release);
            }
        }
        let Some(found) = releases::find(&list, channel, PLATFORM, legacy) else {
            return Ok(None);
        };
        let info: ReleaseInfo = serde_json::from_slice(&self.small(found.meta).await?)
            .map_err(|_| format!("{} 看不懂", found.meta.name))?;
        let mut meta_cache: std::collections::HashMap<String, Option<web::WebMeta>> =
            std::collections::HashMap::new();
        let web = match found.web {
            Some(web) => self.web_meta_cached(web, &mut meta_cache).await,
            None => None,
        };
        let (clients, compatible_clients) = self
            .hydrate_clients_with_fallbacks(found.clients, &found.older_clients, &mut meta_cache)
            .await;
        Ok(Some(Candidate {
            version: found.version,
            channel: found.channel.as_str().into(),
            notes: found.notes,
            app_notes: found.app_notes,
            published_at: found.release.published_at.clone(),
            info,
            bundle: found.bundle.clone(),
            checksum: found.checksum.clone(),
            // 原生用戶端照頻道看得到的每個 Release 挑：新格式取有自己附件的最新一版，沒有時退回固定檔名、建置號最大的
            // 那一份（剛打的正式版還沒補上附件時，預覽版頻道仍看得到同一個提交建的那一份）。
            clients,
            compatible_clients,
            web,
            repo: Some(self.repo.clone()),
            by_redirect: false,
        }))
    }

    /// 查詢指定頻道的執行內核候選與原生用戶端清單（即便該頻道尚無本平台執行內核包，仍回傳用戶端清單供「设置 → 客户端」使用）。
    async fn latest_and_clients(
        &self,
        channel: Channel,
        installed: &ReleaseInfo,
    ) -> Result<
        (
            Option<Candidate>,
            Vec<ClientBuild>,
            Vec<ClientBuild>,
            String,
        ),
        String,
    > {
        let legacy = releases::legacy_installed(installed.version.as_deref());
        let mut list = match self.releases(channel).await {
            Ok(list) => list,
            Err(error) => {
                if channel == Channel::Stable && self.token.is_none() {
                    if let Ok(Some(candidate)) = self.latest_by_redirect().await {
                        return Ok((Some(candidate), Vec::new(), Vec::new(), String::new()));
                    }
                }
                return Err(error);
            }
        };
        if legacy && channel.includes_previews() && !releases::has_legacy_preview(&list) {
            if let Some(mut release) = self.release("tags/preview").await? {
                if release.tag_name.is_empty() {
                    release.tag_name = releases::LEGACY_PREVIEW.into();
                }
                list.push(release);
            }
        }
        let mut meta_cache: std::collections::HashMap<String, Option<web::WebMeta>> =
            std::collections::HashMap::new();
        if let Some(found) = releases::find(&list, channel, PLATFORM, legacy) {
            let info: ReleaseInfo = serde_json::from_slice(&self.small(found.meta).await?)
                .map_err(|_| format!("{} 看不懂", found.meta.name))?;
            let web = match found.web {
                Some(web) => self.web_meta_cached(web, &mut meta_cache).await,
                None => None,
            };
            let (clients, compatible_clients) = self
                .hydrate_clients_with_fallbacks(
                    found.clients,
                    &found.older_clients,
                    &mut meta_cache,
                )
                .await;
            return Ok((
                Some(Candidate {
                    version: found.version,
                    channel: found.channel.as_str().into(),
                    notes: found.notes,
                    app_notes: found.app_notes,
                    published_at: found.release.published_at.clone(),
                    info,
                    bundle: found.bundle.clone(),
                    checksum: found.checksum.clone(),
                    clients,
                    compatible_clients,
                    web,
                    repo: Some(self.repo.clone()),
                    by_redirect: false,
                }),
                Vec::new(),
                Vec::new(),
                String::new(),
            ));
        }
        let (raw_clients, raw_older, app_notes) = releases::find_clients_only(&list, channel);
        let (clients, compatible_clients) = self
            .hydrate_clients_with_fallbacks(raw_clients, &raw_older, &mut meta_cache)
            .await;
        Ok((None, clients, compatible_clients, app_notes))
    }

    async fn hydrate_clients_with_fallbacks(
        &self,
        mut clients: Vec<ClientBuild>,
        older_clients: &[ClientBuild],
        meta_cache: &mut std::collections::HashMap<String, Option<web::WebMeta>>,
    ) -> (Vec<ClientBuild>, Vec<ClientBuild>) {
        for client in &mut clients {
            self.hydrate_client_meta(client, meta_cache).await;
        }
        let mut compatible_clients = Vec::new();
        let mut extra_fetches = 0usize;
        for client in &clients {
            let needs_fallback = client
                .min_core_level
                .is_some_and(|min| min > crate::compat::CORE_API_LEVEL);
            if !needs_fallback {
                continue;
            }
            for older in older_clients
                .iter()
                .filter(|cand| cand.platform == client.platform)
            {
                let mut cand = older.clone();
                if let Some(meta_asset) = &cand.meta_asset {
                    if !meta_cache.contains_key(&meta_asset.name) {
                        if extra_fetches >= 5 {
                            break;
                        }
                        extra_fetches += 1;
                    }
                }
                self.hydrate_client_meta(&mut cand, meta_cache).await;
                if cand
                    .min_core_level
                    .is_none_or(|min| crate::compat::CORE_API_LEVEL >= min)
                {
                    compatible_clients.push(cand);
                    break;
                }
            }
        }
        (clients, compatible_clients)
    }

    async fn fetch_app_meta(
        &self,
        asset: &Asset,
        cache: &mut std::collections::HashMap<String, Option<web::WebMeta>>,
    ) -> Option<web::WebMeta> {
        if let Some(cached) = cache.get(&asset.name) {
            return cached.clone();
        }
        let parsed = self
            .small(asset)
            .await
            .ok()
            .and_then(|bytes| web::WebMeta::parse(&bytes));
        cache.insert(asset.name.clone(), parsed.clone());
        parsed
    }

    async fn hydrate_client_meta(
        &self,
        client: &mut ClientBuild,
        cache: &mut std::collections::HashMap<String, Option<web::WebMeta>>,
    ) {
        let Some(asset) = client.meta_asset.clone() else {
            return;
        };
        let Some(meta) = self.fetch_app_meta(&asset, cache).await else {
            return;
        };
        if client.version.as_deref().is_some_and(|v| v != meta.version) {
            return;
        }
        client.client_api_level = meta.client_api_level;
        client.min_core_level = meta.client_min_core_level;
        client.min_core_version = meta.client_min_core_version.or(meta.min_core);
    }

    /// 網頁版需要的最低執行內核與內部建置號：讀用戶端那一版的版本資訊（沒有登入時用網頁的下載網址，不耗 API 配額）。
    /// 讀不到、看不懂、版本對不上或沒寫 minCore 時這一次不提網頁版（下一次檢查再看），執行內核的檢查照常。
    async fn web_meta_cached(
        &self,
        mut web: releases::WebRelease,
        cache: &mut std::collections::HashMap<String, Option<web::WebMeta>>,
    ) -> Option<releases::WebRelease> {
        let meta = self.fetch_app_meta(&web.meta, cache).await?;
        if meta.version != web.version || (meta.min_core.is_none() && meta.min_core_level.is_none())
        {
            return None;
        }
        web.min_core = meta.min_core;
        web.min_core_level = meta.min_core_level;
        web.min_core_version = meta.min_core_version;
        web.build = meta.build;
        Some(web)
    }

    /// 執行內核最新的正式版，照網頁的 releases/latest 轉到哪個 tag（`/releases/tag/core-aa.bb`），檔案從
    /// `releases/download/<tag>/` 下載，都不經 API。還沒有正式版（轉到 `/releases`）、不是執行內核的正式版、這個
    /// 平台的校驗碼下載不到時是 None。
    async fn latest_by_redirect(&self) -> Result<Option<Candidate>, String> {
        let Some(web) = &self.web else {
            return Ok(None);
        };
        let url = format!("{web}/{}/releases/latest", self.repo);
        let response = tokio::time::timeout(ASK_FOR, plain_client().get(&url).send())
            .await
            .map_err(|_| "读取发布版本：GitHub 没有回应".to_string())?
            .map_err(|error| format!("读取发布版本：连不上 GitHub（{}）", short_error(&error)))?;
        if !response.status().is_redirection() {
            return Ok(None);
        }
        let Some(tag) = response
            .headers()
            .get(reqwest::header::LOCATION)
            .and_then(|value| value.to_str().ok())
            .and_then(releases::tag_of_location)
            .map(String::from)
        else {
            return Ok(None);
        };
        let Some(version) = releases::stable_core(&tag) else {
            return Ok(None);
        };
        let base = format!("{web}/{}/releases/download/{tag}", self.repo);
        let direct = |name: String| {
            let url = format!("{base}/{name}");
            Asset {
                id: 0,
                name,
                size: 0,
                url: url.clone(),
                label: None,
                browser_download_url: Some(url),
            }
        };
        let meta = direct(releases::core_meta_name(&version));
        // 校驗碼傳了才算這個平台有這一版（發佈時先傳包、再傳校驗碼）。
        let complete = |body: &[u8]| {
            String::from_utf8_lossy(body)
                .split_whitespace()
                .next()
                .is_some_and(|sum| sum.len() == 64)
        };
        // 先找純執行內核的檔名，沒有時是過渡格式或更早的版本（舊檔名）。
        let pure = direct(releases::core_pure_bundle_name(&version, PLATFORM));
        let pure_sum = direct(format!("{}.sha256", pure.name));
        let (bundle, checksum) = match self.small(&pure_sum).await {
            Ok(body) if complete(&body) => (pure, pure_sum),
            _ => {
                let bundle = direct(releases::core_bundle_name(&version, PLATFORM));
                let checksum = direct(format!("{}.sha256", bundle.name));
                if !complete(&self.small(&checksum).await?) {
                    return Ok(None);
                }
                (bundle, checksum)
            }
        };
        let info: ReleaseInfo = serde_json::from_slice(&self.small(&meta).await?)
            .map_err(|_| format!("{} 看不懂", meta.name))?;
        Ok(Some(Candidate {
            version,
            channel: Channel::Stable.as_str().into(),
            notes: String::new(),
            app_notes: String::new(),
            published_at: None,
            info,
            bundle,
            checksum,
            clients: Vec::new(),
            compatible_clients: Vec::new(),
            web: None,
            repo: Some(self.repo.clone()),
            by_redirect: true,
        }))
    }
}

/// GitHub 的 API 配額用完：每小時的次數用完（403／401 且 x-ratelimit-remaining 是 0），或短時間內問得太多（429，
/// 或 403 帶 retry-after）。
fn rate_limited(status: reqwest::StatusCode, headers: &reqwest::header::HeaderMap) -> bool {
    let denied =
        status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN;
    status == reqwest::StatusCode::TOO_MANY_REQUESTS
        || denied
            && (headers
                .get("x-ratelimit-remaining")
                .is_some_and(|value| value == "0")
                || headers.contains_key(reqwest::header::RETRY_AFTER))
}

/// 配額用完時給頁面看的說法：保留上一次檢查的結果，一小時後自己會再檢查。
const RATE_LIMITED: &str = "GitHub 的检查次数已用完，一小时后再试";

/// API 配額用完、從網頁的轉址找到的那一版沒有用戶端的資訊：沿用上一次檢查找到的原生用戶端與網頁版。
fn keep_clients(mut candidate: Candidate, previous: Option<&Checked>) -> Candidate {
    if candidate.by_redirect {
        if let Some(latest) = previous.and_then(|checked| checked.latest.as_ref()) {
            candidate.clients = latest.clients.clone();
            candidate.compatible_clients = latest.compatible_clients.clone();
            candidate.web = latest.web.clone();
        }
    }
    candidate
}

/// 解析後的用戶端下載網址（私有倉庫為短效免驗證預簽名網址，公開倉庫沿用 `browser_download_url`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClientDownloadUrls {
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sig_url: Option<String>,
}

/// 解析用戶端下載網址失敗的分類（供 HTTP 層對應 404 與 502）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientDownloadError {
    NotFound(String),
    Resolve(String),
}

/// 兩個 URL 是否同來源（協定、主機、埠號皆一致）：確保 GitHub 權杖只會送給設定的 API 來源。
fn same_origin(url: &str, base: &str) -> bool {
    let (Ok(a), Ok(b)) = (reqwest::Url::parse(url), reqwest::Url::parse(base)) else {
        return false;
    };
    a.scheme() == b.scheme()
        && a.host_str().is_some()
        && a.host_str() == b.host_str()
        && a.port_or_known_default() == b.port_or_known_default()
}

/// 檢驗預簽名下載網址：正式環境一律要求 HTTPS；僅當測試將 `TAP_CODE_UPDATE_API` 指向本機 HTTP 時允許本機 HTTP。
fn valid_download_location(location: &str, api_base: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(location) else {
        return false;
    };
    let Some(host) = url.host_str() else {
        return false;
    };
    if url.scheme() == "https" {
        return true;
    }
    if url.scheme() == "http" && matches!(host, "127.0.0.1" | "localhost") {
        if let Ok(api) = reqwest::Url::parse(api_base) {
            return api.scheme() == "http"
                && matches!(api.host_str(), Some("127.0.0.1" | "localhost"));
        }
    }
    false
}

/// 錯誤的最後一段（reqwest 的錯誤帶著一串原因，頁面只要最後那個）。
fn short_error(error: &reqwest::Error) -> String {
    let mut source: &dyn std::error::Error = error;
    while let Some(next) = source.source() {
        source = next;
    }
    source.to_string().chars().take(160).collect()
}

/// 比正在用的新嗎；正在用的看不出版本（更早的部署方式）時，有就算新。
fn newer(candidate: &Candidate, installed: &ReleaseInfo) -> bool {
    match (
        Version::parse(&candidate.version),
        installed.version.as_deref().and_then(Version::parse),
    ) {
        (Some(candidate), Some(installed)) => candidate > installed,
        (Some(_), None) => true,
        _ => false,
    }
}

/// 兩份版本資訊是否為完全相同的一版（版本號相同且前後端指紋均未變化）。
fn same_release_info(target: &ReleaseInfo, installed: &ReleaseInfo) -> bool {
    let web_same = match (&installed.web_tree, &target.web_tree) {
        (Some(i), Some(t)) => {
            i == t
                || installed
                    .web_version
                    .as_deref()
                    .is_some_and(|w| web::web_newer(w, target.web_version.as_deref()))
        }
        _ => true,
    };
    target.version.is_some()
        && target.version == installed.version
        && !changed(&installed.server_tree, &target.server_tree)
        && web_same
}

/// 目前正在執行的版本來自哪個頻道與倉庫：私有倉建置的執行檔視為 `Channel::Dev`，公開倉依 `release.json` 的 `channel`。
fn installed_channel_and_repo_for<'a>(
    installed: &ReleaseInfo,
    built_repo: Option<&'a str>,
) -> (Option<Channel>, &'a str) {
    let bound = resolve_build_repo(built_repo);
    if bound != PUBLIC_REPO {
        (Some(Channel::Dev), bound)
    } else if installed
        .version
        .as_deref()
        .is_some_and(|v| v.starts_with("dev-"))
    {
        (Some(Channel::Dev), PUBLIC_REPO)
    } else {
        (
            installed.channel.as_deref().and_then(Channel::parse),
            PUBLIC_REPO,
        )
    }
}

fn installed_channel_and_repo(installed: &ReleaseInfo) -> (Option<Channel>, &'static str) {
    installed_channel_and_repo_for(installed, Some(DEFAULT_REPO))
}

/// 綜合版本順序與跨頻道切換，判斷是否應提供此執行內核候選版：
/// 回傳 `(offer, channel_switch)`。
/// - 同頻道且同倉庫：僅提供嚴格更新的版本（避免同頻道誤降級）。
/// - 跨頻道（正式版／預覽版／開發版互切）或開發版更換倉庫：只要不是同一份版本，即使版本號較小或獨立編號也允許切換。
fn offer_core(
    candidate: &Candidate,
    installed: &ReleaseInfo,
    selected: Channel,
    installed_ch: Option<Channel>,
    installed_repo: &str,
) -> (bool, bool) {
    if same_release_info(&candidate.info, installed) {
        return (false, false);
    }
    let is_newer = newer(candidate, installed);
    if is_newer {
        return (true, false);
    }
    let Some(_) = installed.version.as_deref().and_then(Version::parse) else {
        return (false, false);
    };
    let target_repo = candidate.repo.as_deref().unwrap_or(PUBLIC_REPO);
    let cross_channel = installed_ch.is_some_and(|ch| ch != selected);
    let cross_repo =
        selected == Channel::Dev && candidate.repo.is_some() && target_repo != installed_repo;
    if cross_channel || cross_repo {
        (true, true)
    } else {
        (false, false)
    }
}

/// 一個部分的內容指紋換了沒有：兩邊都記著才比得出來，看不出來時算有改。
fn changed(installed: &Option<String>, target: &Option<String>) -> bool {
    match (installed, target) {
        (Some(installed), Some(target)) => installed != target,
        _ => true,
    }
}

/// 更新到 `target` 要不要重啟：後端的內容不同（看不出來也算；部署腳本的 backend_kind 照同樣的規則），代管
/// 服務的 Tap-Code.app 會跟著換，或還由舊 App 代管、要先遷移（見 [`migrates_first`]）。
fn restart_to(installed: &ReleaseInfo, target: &ReleaseInfo) -> bool {
    update_restarts(
        installed,
        target,
        service_app_tree().as_deref(),
        migrates_first(),
    )
}

/// 更新時要不要重啟：要先遷移時一定要（遷移換掉服務的註冊，後端重啟一次；只換前端的更新也一樣），其他照
/// `restart_with_app`。
fn update_restarts(
    installed: &ReleaseInfo,
    target: &ReleaseInfo,
    app: Option<&str>,
    migrate: bool,
) -> bool {
    migrate || restart_with_app(installed, target, app)
}

fn restart_with_app(installed: &ReleaseInfo, target: &ReleaseInfo, app: Option<&str>) -> bool {
    app_changes(app, target) || changed(&installed.server_tree, &target.server_tree)
}

/// 更新時代管服務的 Tap-Code.app 會不會跟著換：要先遷移時不換（遷移後服務不再由 App 代管，部署腳本的
/// sync_app 不做事，舊 App 移到废纸篓），其他照 `app_changes`。
fn app_changes_on_update(app: Option<&str>, target: &ReleaseInfo, migrate: bool) -> bool {
    !migrate && app_changes(app, target)
}

/// 服務還由舊 Tap-Code.app 代管（macOS；部署腳本的 run 照設定資料夾的 service-app 給 TAP_CODE_SERVICE_APP，
/// 遷移之後新的服務不給）：更新時部署腳本換版本之前先遷移到系統服務（LaunchAgent）、移除舊 App（結束它、移到
/// 废纸篓、撤銷它的訪問凭据、刪偏好設定與頁面資料），後端重啟一次。換版本的是下載的那一份帶的腳本
/// （`start_apply`），新版發佈包皆帶 migrate_before_apply，更新至較新版本時會先完成遷移。
/// 回到上一版、重啟用正在用的那一份的腳本，不遷移。
fn migrates_first() -> bool {
    std::env::var_os("TAP_CODE_SERVICE_APP").is_some_and(|app| !app.is_empty())
}

/// 換到 `target` 時，代管服務的 Tap-Code.app（`app` 是它記著的內容指紋）會不會跟著換：那一版記著 App 的內容
/// 指紋、跟裝著的不同（部署腳本的 app_changes）。換了 App 要重新註冊服務（臨時簽名，launchd 照註冊時的簽名
/// 啟動），後端重開一次。服務不是 App 代管的（Linux、macOS 上部署腳本自己的 LaunchAgent）不算。
fn app_changes(app: Option<&str>, target: &ReleaseInfo) -> bool {
    match (app, target.app_tree.as_deref()) {
        (Some(installed), Some(target)) => installed != target,
        _ => false,
    }
}

/// 代管服務的 Tap-Code.app 記著的 macos/ 內容指紋（Info.plist 的 TapCodeAppTree，macos/assemble-app.sh 寫的）。
/// 部署腳本的 run 用 TAP_CODE_SERVICE_APP 告訴後端 App 在哪；不是 App 代管的是 None。更早建的 App 沒記：空字串，
/// 跟任何一版都不同。
fn service_app_tree() -> Option<String> {
    let app = std::env::var_os("TAP_CODE_SERVICE_APP")?;
    let plist = fs::read_to_string(Path::new(&app).join("Contents/Info.plist")).ok()?;
    Some(plist_string(&plist, "TapCodeAppTree").unwrap_or_default())
}

/// 代管服務的 Tap-Code.app 現在的版本與內容指紋（「关于与更新」列的 Mac 应用）；不是 App 代管的是 None。
fn service_app(installed: &ReleaseInfo) -> Option<Value> {
    let app = std::env::var_os("TAP_CODE_SERVICE_APP")?;
    let plist = fs::read_to_string(Path::new(&app).join("Contents/Info.plist")).ok()?;
    Some(app_value(&plist, installed))
}

/// App 的版本號只寫它自己的（macos/assemble-app.sh 寫進 Info.plist 的 appVersion）。更早組的 App 寫的是當時整份
/// 的版本號，不當成 App 的版本：內容指紋跟正在用的發佈版本記的一樣時用那一版記的 App 版本，對不上時寫不出來。
fn app_value(plist: &str, installed: &ReleaseInfo) -> Value {
    let tree = plist_string(plist, "TapCodeAppTree");
    let version = plist_string(plist, "CFBundleShortVersionString")
        .filter(|version| part_version(version))
        .or_else(|| {
            let same = tree.is_some() && tree == installed.app_tree;
            installed
                .app_version
                .clone()
                .filter(|version| same && part_version(version))
        });
    json!({ "version": version, "tree": tree })
}

/// 一個部分（前端、後端、Mac 应用）自己的版本號：只有數字（scripts/release-version.sh 的 part_version）。更早的
/// 版本借用整份的版本號（「0.1.0-preview.486」），不算。
fn part_version(version: &str) -> bool {
    !version.is_empty() && version.bytes().all(|byte| byte.is_ascii_digit())
}

/// 對話解析的版本給頁面看的樣子：每個 CLI 一項。
fn parsers_value(text: &str) -> Value {
    Value::Array(
        crate::harness::parse_parser_versions(text)
            .into_iter()
            .map(|(id, version)| json!({ "id": id, "version": version }))
            .collect(),
    )
}

/// XML 格式的 plist 裡一個鍵的字串值（`<key>名稱</key>` 後面的 `<string>…</string>`）。
fn plist_string(plist: &str, key: &str) -> Option<String> {
    let rest = &plist[plist.find(&format!("<key>{key}</key>"))?..];
    let start = rest.find("<string>")? + "<string>".len();
    let end = start + rest[start..].find("</string>")?;
    Some(rest[start..end].trim().to_string())
}

/// 更新說明按版本分段（每段以「## <版本> …」開頭，見 scripts/release-notes.sh）：只留比正在用的版本新的
/// 那幾段，免得把以前每一版的說明全部列出來。看不出正在用的版本（更早的部署方式）時整份照舊；最多留這麼
/// 多段，很久沒更新也不會列得沒完。沒有「## 」標頭的（舊的平鋪說明、正式版）照舊。
const NOTES_SECTIONS: u32 = 30;

/// 若 GitHub Release 說明前方帶有「### 下载哪个」之類的對照表，擷取更新記錄段落
/// （優先「### 更新日志」，相容舊「### 更新记录」及純英文「### Changelog」）；沒有該標題時原樣回傳。
fn changelog_body(notes: &str) -> &str {
    for prefix in ["### 更新日志", "### 更新记录", "### Changelog"] {
        let mut offset = 0usize;
        for line in notes.split_inclusive('\n') {
            offset += line.len();
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix(prefix) {
                if rest.is_empty() || rest.starts_with(' ') || rest.starts_with('/') {
                    let after = notes[offset..].trim_start();
                    // 若擷取的是「### Changelog」而後方接著「### 更新日志」，截在下一段「### 」之前。
                    if let Some(next_h3) = after.find("\n### ") {
                        return after[..next_h3].trim_end();
                    }
                    return after;
                }
            }
        }
    }
    notes
}

fn newer_notes(notes: &str, installed: Option<&str>) -> String {
    let notes = changelog_body(notes);
    let floor = installed.and_then(Version::parse);
    let mut out: Vec<&str> = Vec::new();
    // 第一段「## 」之前的前言照舊留著；每遇到一個版本標頭，照它的版本決定這一段留不留。
    let mut keep = true;
    let mut kept = 0u32;
    for line in notes.lines() {
        if let Some(rest) = line.strip_prefix("## ") {
            let version = rest.split_whitespace().next().and_then(Version::parse);
            keep = match (&floor, version) {
                (Some(floor), Some(version)) => &version > floor,
                // 看不出這一段或正在用的版本：留著。
                _ => true,
            } && kept < NOTES_SECTIONS;
            if keep {
                kept += 1;
            }
        }
        if keep {
            out.push(line);
        }
    }
    out.join("\n").trim().to_string()
}

/// 保留最近若干個版本的完整更新說明（含目前已安裝版本與歷史版本），供「软件更新」頁隨時查閱。
fn recent_notes(notes: &str) -> String {
    let notes = changelog_body(notes);
    let mut out: Vec<&str> = Vec::new();
    let mut keep = true;
    let mut kept = 0u32;
    for line in notes.lines() {
        if line.starts_with("## ") {
            keep = kept < NOTES_SECTIONS;
            if keep {
                kept += 1;
            }
        }
        if keep {
            out.push(line);
        }
    }
    out.join("\n").trim().to_string()
}

/// 下載的進度（位元組）。
#[derive(Default)]
pub struct Progress {
    received: AtomicU64,
    total: AtomicU64,
    revision: AtomicU64,
    /// 檔案已收完、正在核對與解開（或校驗碼讀不出來）：這之後的失敗是核對不符，不是下載失敗（「全部更新」分開回報）。
    verifying: AtomicBool,
    /// 還在解開的背景工作數：下載被取消時要等它做完，不留下還在寫的檔案。
    unpacking: Arc<AtomicUsize>,
}

impl Progress {
    fn touch(&self) {
        self.revision
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        crate::events::notify();
    }

    /// 開始新的一次下載：歸零進度，記下預計的大小。
    fn begin(&self, total: u64) {
        let relaxed = std::sync::atomic::Ordering::Relaxed;
        self.received.store(0, relaxed);
        self.total.store(total, relaxed);
        self.verifying.store(false, relaxed);
    }

    fn set_verifying(&self) {
        self.verifying
            .store(true, std::sync::atomic::Ordering::Relaxed);
    }

    fn unpack_guard(&self) -> UnpackGuard {
        UnpackGuard::new(&self.unpacking)
    }
}

/// 一項解開的工作；帶進背景執行緒，做完（或沒有執行）時放掉。
struct UnpackGuard(Arc<AtomicUsize>);

impl UnpackGuard {
    fn new(count: &Arc<AtomicUsize>) -> Self {
        count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self(Arc::clone(count))
    }
}

impl Drop for UnpackGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

/// 下載好的版本放在 pending/ 底下的資料夾名稱（只留檔名用得到的字元）。
fn folder_name(version: &str) -> String {
    version
        .chars()
        .map(|char| {
            if char.is_ascii_alphanumeric() || matches!(char, '.' | '-' | '_') {
                char
            } else {
                '-'
            }
        })
        .collect()
}

/// 下載一個附件存成 `path`，邊下載邊算 sha256（傳回十六進位的小寫）、更新進度。`limit` 是最多收多少位元組
/// （網頁版的包）：超過時刪掉已存的、說明原因。逾時、斷線、寫入失敗時也刪掉寫了一半的檔，不留在 pending/ 裡。
async fn save(
    source: &Source,
    asset: &Asset,
    path: &Path,
    progress: &Progress,
    limit: Option<u64>,
) -> Result<String, String> {
    let result = save_to(source, asset, path, progress, limit).await;
    if result.is_err() {
        let _ = fs::remove_file(path);
    }
    result
}

async fn save_to(
    source: &Source,
    asset: &Asset,
    path: &Path,
    progress: &Progress,
    limit: Option<u64>,
) -> Result<String, String> {
    let relaxed = std::sync::atomic::Ordering::Relaxed;
    let mut response = source.asset(asset).await?;
    let total = response.content_length().unwrap_or(asset.size);
    let too_big = |size: u64| limit.is_some_and(|limit| size > limit);
    if too_big(total) {
        return Err(format!("{} 超过大小上限，已拒绝", asset.name));
    }
    progress.received.store(0, relaxed);
    progress.total.store(total, relaxed);
    let mut file = tokio::fs::File::create(path)
        .await
        .map_err(|error| format!("保存更新包失败：{error}"))?;
    let mut hasher = Sha256::new();
    let mut received: u64 = 0;
    let mut last_notify = std::time::Instant::now();
    loop {
        let chunk = tokio::time::timeout(STALL, response.chunk())
            .await
            .map_err(|_| "下载停住了（一分钟没有收到数据），请重试".to_string())?
            .map_err(|error| format!("下载中断：{}", short_error(&error)))?;
        let Some(chunk) = chunk else {
            break;
        };
        received += chunk.len() as u64;
        if too_big(received) {
            return Err(format!("{} 超过大小上限，已拒绝", asset.name));
        }
        hasher.update(&chunk);
        file.write_all(&chunk)
            .await
            .map_err(|error| format!("保存更新包失败：{error}"))?;
        progress.received.fetch_add(chunk.len() as u64, relaxed);
        if last_notify.elapsed() >= Duration::from_millis(400) {
            last_notify = std::time::Instant::now();
            progress.touch();
        }
    }
    file.flush()
        .await
        .map_err(|error| format!("保存更新包失败：{error}"))?;
    Ok(format!("{:x}", hasher.finalize()))
}

/// 下載 `candidate`：核對校驗碼，解開在 `<pending>/<版本>/`，確認是完整的、後端能在這台機器上執行，
/// 傳回那個資料夾。已經下載好的直接用；別的版本留下的（下載到一半、下載了沒用）先清掉，本機建的不動，
/// `keep_web`（這次一起下載的網頁版的資料夾）也不動。
pub async fn download(
    source: &Source,
    candidate: &Candidate,
    pending: &Path,
    progress: &Progress,
    keep_web: Option<&str>,
) -> Result<PathBuf, String> {
    let folder = folder_name(&candidate.version);
    let dir = pending.join(&folder);
    if read_info(&dir).version.as_deref() == Some(candidate.version.as_str())
        && check_bundle(&dir, &candidate.version).is_ok()
    {
        return Ok(dir);
    }
    fs::create_dir_all(pending).map_err(|error| format!("建立下载文件夹失败：{error}"))?;
    for entry in fs::read_dir(pending).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name != folder && !name.starts_with("local-") && Some(name.as_str()) != keep_web {
            let path = entry.path();
            let _ = fs::remove_dir_all(&path).or_else(|_| fs::remove_file(&path));
        }
    }
    let expected = String::from_utf8_lossy(&source.small(&candidate.checksum).await?)
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if expected.len() != 64 {
        progress.set_verifying();
        return Err("校验码文件看不懂".into());
    }
    let ext = if candidate.bundle.name.ends_with(".zip") {
        "zip"
    } else {
        bundle_ext(PLATFORM)
    };
    let archive = pending.join(format!(".{folder}.{ext}"));
    let sum = save(source, &candidate.bundle, &archive, progress, None).await?;
    progress.set_verifying();
    if sum != expected {
        let _ = fs::remove_file(&archive);
        return Err("下载的更新包与校验码不符，已删除，请重试".into());
    }
    let version = candidate.version.clone();
    let temp = pending.join(format!(".{folder}.tmp"));
    let target = dir.clone();
    let guard = progress.unpack_guard();
    tokio::task::spawn_blocking(move || {
        let _guard = guard;
        unpack(&archive, &temp, &target, &version)
    })
    .await
    .map_err(|error| format!("解开更新包失败：{error}"))??;
    Ok(dir)
}

/// 解開發佈包（裡面是一個 tap-code/ 資料夾）到暫存的資料夾，看過沒問題才換成 `dir`。
/// Unix 用 tar.gz；Windows 用 zip（Windows 10/11 內建的 bsdtar 支援直接解開 zip 並 --strip-components=1）。
fn unpack(archive: &Path, temp: &Path, dir: &Path, version: &str) -> Result<(), String> {
    let _ = fs::remove_dir_all(temp);
    fs::create_dir_all(temp).map_err(|error| format!("解开更新包失败：{error}"))?;
    let is_zip = archive
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"));
    let mut cmd = Command::new("tar");
    if is_zip {
        cmd.arg("-xf")
            .arg(archive)
            .arg("-C")
            .arg(temp)
            .arg("--strip-components=1");
    } else {
        cmd.arg("-xzf")
            .arg(archive)
            .arg("-C")
            .arg(temp)
            .args(["--strip-components=1", "--no-same-owner"]);
    }
    let unpacked = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let _ = fs::remove_file(archive);
    if !unpacked {
        let _ = fs::remove_dir_all(temp);
        return Err("下载的更新包解不开".into());
    }
    if let Err(error) = check_bundle(temp, version) {
        let _ = fs::remove_dir_all(temp);
        return Err(error);
    }
    let _ = fs::remove_dir_all(dir);
    fs::rename(temp, dir).map_err(|error| format!("解开更新包失败：{error}"))
}

/// 要裝的那一份執行內核是不是完整、版本對得上、後端能在這台機器上執行（純執行內核包只要求部署腳本、執行檔與 release.json）。
fn check_bundle(dir: &Path, version: &str) -> Result<(), String> {
    if !dir.join("release.json").is_file() {
        return Err("更新包不完整（缺少 release.json）".into());
    }
    if read_info(dir).version.as_deref() != Some(version) {
        return Err(format!("更新包的版本对不上（应为 {version}）"));
    }
    for part in [DEPLOY_SCRIPT, SERVER_BIN] {
        if !dir.join(part).is_file() {
            return Err(format!("更新包不完整（缺少 {part}）"));
        }
    }
    let runs = Command::new(dir.join(SERVER_BIN))
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    if !runs {
        return Err("新版本的后端无法在本机运行".into());
    }
    Ok(())
}

/// 進行中或上一次的套用、回到上一版。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Job {
    /// apply 或 rollback（更早的版本寫的 update 也照樣讀）
    kind: String,
    /// systemd 的暫時單元名稱
    unit: String,
    started_at: u64,
    /// 換成哪一版（套用的版本、回到的發佈版本）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    target: Option<String>,
    /// 不經 systemd 直接跑的（macOS、測試、預覽）：行程的 ID
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pid: Option<u32>,
}

/// 上一次檢查：什麼時候、哪個頻道、哪個倉庫、找到的最新一版、失敗的原因。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Checked {
    at: u64,
    channel: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
    #[serde(default)]
    latest: Option<Candidate>,
    /// 當該頻道尚無本平台執行內核包時，仍保留該頻道找到的原生用戶端清單（供「设置 → 客户端」獨立切換頻道使用）。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    standalone_clients: Vec<ClientBuild>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    standalone_compatible_clients: Vec<ClientBuild>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    standalone_app_notes: String,
    #[serde(default)]
    error: Option<String>,
}

/// 上一次下載的結果：下載好的資料夾，或沒成功的原因。`version`、`dir` 是執行內核；只下載網頁版時 `version` 是網頁版的
/// 版本、`dir` 沒有（更早的後端讀到時當成沒有下載好的）。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Downloaded {
    version: String,
    at: u64,
    #[serde(default)]
    dir: Option<PathBuf>,
    #[serde(default)]
    error: Option<String>,
    /// 一起下載好的網頁版
    #[serde(default, skip_serializing_if = "Option::is_none")]
    web: Option<WebDownloaded>,
    /// 此次下載對應的頻道（供跨頻道切換套用核對）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    channel: Option<String>,
    /// 是否為跨頻道或換倉切換（允許非單調版本號切換，不依賴 `candidate > installed`）。
    #[serde(default)]
    channel_switch: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebDownloaded {
    version: String,
    dir: PathBuf,
}

/// 下載好、可以換上的：執行內核（版本、資料夾、版本資訊）與網頁版（版本、資料夾），至少一個。
struct Ready {
    core: Option<(String, PathBuf, ReleaseInfo)>,
    web: Option<(String, PathBuf)>,
}

/// 網頁版這一次要怎麼做（跟正在用的、這一次會換上的執行內核比）。
#[derive(Debug, Clone, PartialEq)]
enum WebStep {
    /// 沒有更新的網頁版，或執行內核的包已經帶著它
    Nothing,
    /// 有更新的，但執行內核（連這一次的新版）不夠新：需要的最低版本
    Blocked(String),
    /// 要下載這一份
    Fetch(Box<releases::WebRelease>),
}

/// 換上之後的執行內核版本：執行內核也有新版或跨頻道切換時是那一版，不然是正在用的。
fn core_after_for(
    candidate: &Candidate,
    installed: &ReleaseInfo,
    core_offer: bool,
) -> Option<String> {
    if core_offer {
        Some(candidate.version.clone())
    } else {
        installed.version.clone()
    }
}

/// 換上之後的執行內核接口兼容等級：執行內核也有新版或跨頻道切換時取新版的值，否則為目前執行中的等級。
fn core_level_after_for(candidate: &Candidate, core_offer: bool) -> u32 {
    if core_offer {
        candidate
            .info
            .core_api_level
            .unwrap_or(crate::compat::CORE_API_LEVEL)
    } else {
        crate::compat::CORE_API_LEVEL
    }
}

/// 網頁版要不要下載（第 4.2、4.3 節）：用戶端這條線的網頁版比正在提供的新；執行內核也有新版、而且它的包帶的網頁版
/// 不比這一份舊時不必另外下載。換網頁版時照換上之後的執行內核比相容等級（優先 `minCoreLevel`，舊版退回 `minCore`）。
/// 跨頻道切換執行內核時，改以目標執行內核內建的網頁版為基準決定是否另拉獨立網頁包。
fn web_step_for(
    candidate: &Candidate,
    installed: &ReleaseInfo,
    core_offer: bool,
    channel_switch: bool,
) -> WebStep {
    // 純執行內核發佈不再內建網頁端（installed.web_version 與 candidate.info.web_version 皆為空），
    // 網頁端改由獨立的 WebUpdater（/api/v1/system/web-update*）管理。
    if installed.web_version.is_none() && candidate.info.web_version.is_none() {
        return WebStep::Nothing;
    }
    let Some(web) = &candidate.web else {
        return WebStep::Nothing;
    };
    let web_is_newer = if channel_switch && core_offer {
        let bundled = candidate.info.web_version.as_deref();
        bundled.is_some_and(|bundled| web::web_newer(&web.version, Some(bundled)))
    } else {
        web::web_newer(&web.version, installed.web_version.as_deref())
    };
    if !web_is_newer {
        return WebStep::Nothing;
    }
    if core_offer {
        let bundled = candidate.info.web_version.as_deref();
        if bundled.is_some_and(|bundled| !web::web_newer(&web.version, Some(bundled))) {
            return WebStep::Nothing;
        }
    }
    web_fetch_step(web, candidate, installed, core_offer)
}

/// 命令列更新的網頁版這一步。Linux 上還沒有網頁版（`missing`，例如手動裝了純執行內核的包）時網頁打不開，沒辦法從設定頁
/// 安裝，所以純執行內核的發佈也由這裡補裝；其他情形跟 [`web_step_for`] 一樣。
fn cli_web_step(
    candidate: &Candidate,
    installed: &ReleaseInfo,
    core_offer: bool,
    channel_switch: bool,
    missing: bool,
) -> WebStep {
    match &candidate.web {
        Some(web) if missing && candidate.info.web_version.is_none() => {
            web_fetch_step(web, candidate, installed, core_offer)
        }
        _ => web_step_for(candidate, installed, core_offer, channel_switch),
    }
}

/// 要換上 `web` 時照執行內核（換過之後的那一版）夠不夠新，決定下載或擋下。
fn web_fetch_step(
    web: &releases::WebRelease,
    candidate: &Candidate,
    installed: &ReleaseInfo,
    core_offer: bool,
) -> WebStep {
    if web.min_core_level.is_some() || web.min_core.is_some() {
        let after_ver = core_after_for(candidate, installed, core_offer);
        let after_level = core_level_after_for(candidate, core_offer);
        if !web::core_satisfies_compat(
            web.min_core_level,
            Some(after_level),
            web.min_core.as_deref(),
            after_ver.as_deref(),
        ) {
            let display = web
                .min_core_version
                .clone()
                .or_else(|| web.min_core.clone())
                .unwrap_or_default();
            return WebStep::Blocked(display);
        }
    }
    // 更早的後端記下的檢查結果沒有 minCore：下載時讀版本資訊再比。
    WebStep::Fetch(Box::new(web.clone()))
}

#[cfg(test)]
fn web_step(candidate: &Candidate, installed: &ReleaseInfo) -> WebStep {
    web_step_for(candidate, installed, newer(candidate, installed), false)
}

/// 摘要的 `latest.webClient`：用戶端這條線最新的網頁版。`newer` 是比正在提供的新，`blocked` 是執行內核
/// （連這一次的新版）不夠新、要先更新執行內核。
fn web_value_for(
    candidate: &Candidate,
    installed: &ReleaseInfo,
    core_offer: bool,
    channel_switch: bool,
) -> Option<Value> {
    if installed.web_version.is_none() && candidate.info.web_version.is_none() {
        return None;
    }
    let web = candidate.web.as_ref()?;
    let step = web_step_for(candidate, installed, core_offer, channel_switch);
    let web_newer = if channel_switch && core_offer {
        matches!(step, WebStep::Fetch(_))
    } else {
        web::web_newer(&web.version, installed.web_version.as_deref())
    };
    let mut value = json!({
        "version": web.version,
        "minCore": web.min_core_version.as_deref().or(web.min_core.as_deref()),
        "page": web.page,
        "newer": web_newer,
        "blocked": matches!(step, WebStep::Blocked(_)),
    });
    if let Some(min_level) = web.min_core_level {
        value["minCoreLevel"] = json!(min_level);
    }
    Some(value)
}

#[cfg(test)]
fn web_value(candidate: &Candidate, installed: &ReleaseInfo) -> Option<Value> {
    web_value_for(candidate, installed, newer(candidate, installed), false)
}

pub mod all;
pub mod lifecycle;
mod releases;
pub mod web;
pub use releases::Version;
pub use web::WebUpdater;

pub struct Updater {
    service: lifecycle::Control,
    /// 「全部更新」的進度與結果（見 `all.rs`）。
    all: all::Control,
    /// 「全部更新」執行期間擋下手動的更新、重啟與切換頻道。
    gate: all::Gate,
    data: PathBuf,
    lock: Mutex<()>,
    /// 上一次檢查（也存在 update-check.json，服務重啟後照樣有）。每小時自己檢查一次（`spawn_check`）。
    checked: Mutex<Option<Checked>>,
    /// 各頻道獨立快取的檢查結果（供「设置 → 客户端」與「设置 → 执行内核」各自選不同頻道時互不覆蓋）。
    channel_checks: Mutex<std::collections::HashMap<String, Checked>>,
    /// 同一時間只檢查一次。
    checking: tokio::sync::Mutex<()>,
    /// 正在下載的版本與進度（下載的結果存在 update-download.json）。
    downloading: Mutex<Option<String>>,
    progress: Progress,
    /// 更新摘要（檢查、頻道、下載進度、套用任務）的修訂號：事件連線據此推送。
    revision: AtomicU64,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_millis() as u64)
}

/// 發佈版本的名稱開頭是部署的 UTC 時間（20261020T095230Z-1848023、20261102T031500Z-0.2.1）。
fn deployed_at(release: &str) -> Option<u64> {
    let stamp = release.get(..16)?;
    let date = chrono_like(stamp)?;
    Some(date * 1000)
}

/// 把 `YYYYMMDDTHHMMSSZ` 換成 Unix 秒（不引入時間程式庫）。
fn chrono_like(stamp: &str) -> Option<u64> {
    let number = |range: std::ops::Range<usize>| stamp.get(range)?.parse::<i64>().ok();
    if stamp.as_bytes().get(8) != Some(&b'T') || !stamp.ends_with('Z') {
        return None;
    }
    let (year, month, day) = (number(0..4)?, number(4..6)?, number(6..8)?);
    let (hour, minute, second) = (number(9..11)?, number(11..13)?, number(13..15)?);
    // 公曆日期換成從 1970-01-01 起的天數（Howard Hinnant 的算法）。
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let of_era = year - era * 400;
    let of_year = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let of_cycle = of_era * 365 + of_era / 4 - of_era / 100 + of_year;
    let days = era * 146_097 + of_cycle - 719_468;
    u64::try_from(days * 86_400 + hour * 3600 + minute * 60 + second).ok()
}

impl Updater {
    pub fn open(data_dir: &Path) -> Self {
        Self {
            service: Default::default(),
            all: all::Control::open(data_dir),
            gate: Default::default(),
            data: data_dir.to_path_buf(),
            lock: Mutex::new(()),
            checked: Mutex::new(None),
            channel_checks: Mutex::new(std::collections::HashMap::new()),
            checking: tokio::sync::Mutex::new(()),
            downloading: Mutex::new(None),
            progress: Progress::default(),
            revision: AtomicU64::new(0),
        }
    }

    /// 更新摘要修訂號（含下載進度脈衝）。
    pub fn revision(&self) -> u64 {
        let relaxed = std::sync::atomic::Ordering::Relaxed;
        self.revision
            .load(relaxed)
            .wrapping_add(self.progress.revision.load(relaxed))
    }

    pub fn bump(&self) {
        self.revision
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        crate::events::notify();
    }

    fn log_path(&self) -> PathBuf {
        self.data.join("update.log")
    }

    fn job_path(&self) -> PathBuf {
        self.data.join("update.json")
    }

    fn check_path(&self) -> PathBuf {
        self.data.join("update-check.json")
    }

    fn channel_check_path(&self, channel: Channel) -> PathBuf {
        self.data
            .join(format!("update-check-{}.json", channel.as_str()))
    }

    fn download_path(&self) -> PathBuf {
        self.data.join("update-download.json")
    }

    /// 這個環境能不能從這裡更新：要是用部署腳本裝的（發佈資訊在 `<app>/current`）。不看執行檔的位置：
    /// 只換前端之後，執行中的後端還是舊的那份發佈版本裡的檔案。
    fn layout(&self) -> Result<Layout, String> {
        let current = RELEASE_DIR
            .get()
            .ok_or("这个环境没有部署好的前端（开发模式），不能从这里更新")?;
        layout_of(current)
    }

    fn installed(&self, layout: Option<&Layout>) -> ReleaseInfo {
        layout.map_or_else(ReleaseInfo::default, |layout| {
            let mut info = layout.info(&layout.current);
            // 獨立安裝的網頁端（`<app>/web-client/current`，部署腳本裝的、從舊版遷移的或網頁端更新器換上的）才是
            // 正在提供的那一份：照它寫網頁端的版本，跟命令列的 `cli` 一樣；發佈資訊裡的可能已過時。
            if let Some(meta) = standalone_web_meta(&layout.app) {
                info.web_version = Some(meta.version);
                info.web_min_core = meta.min_core.or(info.web_min_core);
                if meta.build.is_some() {
                    info.web_build = meta.build;
                }
                if meta.web_tree.is_some() {
                    info.web_tree = meta.web_tree;
                }
            }
            info
        })
    }

    /// 網頁端是不是獨立安裝的（`<app>/web-client/current`）：這時網頁端的更新由網頁端更新器（自己的頻道，見
    /// `web.rs` 的 `WebUpdater`）提供，執行內核這條路不另外提供、不下載網頁端，免得兩個頻道互相蓋掉。
    fn standalone_web(&self, layout: Option<&Layout>) -> bool {
        layout.is_some_and(|layout| standalone_web_meta(&layout.app).is_some())
    }

    fn channel(&self, layout: Option<&Layout>) -> Channel {
        channel_of(&self.data, &self.installed(layout))
    }

    pub fn dev_config(&self) -> DevConfig {
        read_dev_config(&self.data)
    }

    /// 獨立設定「开发环境」開關、私有倉庫與存取權杖（不強制改變執行內核目前的目標頻道；
    /// 若關閉開關時執行內核正處於 `dev` 頻道，則自動回落至 `preview`）。
    /// 回傳 `Ok(fell_back_from_dev)`。
    pub fn set_dev_config(
        &self,
        enabled: bool,
        repo: Option<&str>,
        token: Option<&str>,
        clear_token: bool,
    ) -> Result<bool, String> {
        let _manual = self.gate.manual()?;
        let mut dev = read_dev_config(&self.data);
        let old_repo = dev.repo.clone();
        dev.enabled = Some(enabled);
        if let Some(raw_repo) = repo {
            let trimmed = raw_repo.trim();
            if trimmed.is_empty() {
                if enabled {
                    return Err("请填写开发环境的私有仓库地址（格式：owner/repo）".into());
                }
                dev.repo.clear();
            } else {
                dev.repo = normalize_repo(trimmed)?;
            }
        }
        if clear_token {
            dev.token.clear();
        } else if let Some(raw_token) = token {
            let trimmed = raw_token.trim();
            if !trimmed.is_empty() {
                dev.token = validate_token(trimmed)?;
            }
        }
        if enabled
            && dev.repo.is_empty()
            && std::env::var("TAP_CODE_UPDATE_REPO")
                .ok()
                .filter(|v| !v.trim().is_empty())
                .is_none()
        {
            return Err("请填写开发环境的私有仓库地址（格式：owner/repo）".into());
        }
        write_dev_config(&self.data, &dev)?;
        if dev.repo != old_repo || !enabled {
            self.clear_channel_cache(Channel::Dev);
        }
        let mut fell_back = false;
        if !enabled {
            let current = self.channel(self.layout().ok().as_ref());
            if current == Channel::Dev {
                let _ = fs::write(
                    self.data.join("update-channel"),
                    format!("{}\n", Channel::Preview.as_str()),
                );
                fell_back = true;
            }
        }
        self.bump();
        Ok(fell_back)
    }

    fn clear_channel_cache(&self, channel: Channel) {
        let _ = fs::remove_file(self.channel_check_path(channel));
        self.channel_checks
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .remove(channel.as_str());
        let mut cached = self
            .checked
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if cached
            .as_ref()
            .is_some_and(|c| c.channel == channel.as_str())
        {
            *cached = None;
        }
    }

    /// 選頻道（之後的檢查照它）；開發版可一併更新私有倉庫與 GitHub 存取權杖。
    pub fn set_channel(&self, channel: &str) -> Result<(), String> {
        self.set_channel_config(channel, None, None, false)
    }

    pub fn set_channel_config(
        &self,
        channel: &str,
        repo: Option<&str>,
        token: Option<&str>,
        clear_token: bool,
    ) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let channel = Channel::parse(channel).ok_or("频道只能是正式版、预览版或开发版")?;
        let mut dev = read_dev_config(&self.data);
        let old_repo = dev.repo.clone();
        let mut dev_changed = false;
        if let Some(raw_repo) = repo {
            let trimmed = raw_repo.trim();
            if trimmed.is_empty() {
                if channel == Channel::Dev {
                    return Err("请填写开发环境的私有仓库地址（格式：owner/repo）".into());
                }
            } else {
                dev.repo = normalize_repo(trimmed)?;
                dev_changed = true;
            }
        }
        if clear_token {
            dev.token.clear();
            dev_changed = true;
        } else if let Some(raw_token) = token {
            let trimmed = raw_token.trim();
            if !trimmed.is_empty() {
                dev.token = validate_token(trimmed)?;
                dev_changed = true;
            }
        }
        if channel == Channel::Dev {
            let has_env_repo = std::env::var("TAP_CODE_UPDATE_REPO")
                .ok()
                .filter(|v| !v.trim().is_empty())
                .is_some();
            // 相容直接帶 repo 切 dev 的舊呼叫：自動開啟 enabled。
            if !dev.repo.is_empty() && (repo.is_some() || dev.enabled.is_none()) {
                if dev.enabled != Some(true) {
                    dev.enabled = Some(true);
                    dev_changed = true;
                }
            }
            if !dev.is_enabled() && !has_env_repo {
                return Err("请先开启开发环境并填写私有仓库地址".into());
            }
            if dev.repo.is_empty() && !has_env_repo {
                return Err("请填写开发环境的私有仓库地址（格式：owner/repo）".into());
            }
        }
        if dev_changed {
            write_dev_config(&self.data, &dev)?;
            if dev.repo != old_repo {
                self.clear_channel_cache(Channel::Dev);
            }
        }
        fs::write(
            self.data.join("update-channel"),
            format!("{}\n", channel.as_str()),
        )
        .map_err(|error| format!("保存频道失败：{error}"))?;
        self.bump();
        Ok(())
    }

    fn checked(&self) -> Option<Checked> {
        let mut checked = self
            .checked
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if checked.is_none() {
            *checked = fs::read(self.check_path())
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok());
        }
        checked.clone()
    }

    fn save_checked(&self, channel: Channel, is_core_channel: bool, checked: Checked) {
        if let Ok(bytes) = serde_json::to_vec_pretty(&checked) {
            let _ = fs::write(self.channel_check_path(channel), &bytes);
            if is_core_channel {
                let _ = fs::write(self.check_path(), &bytes);
            }
        }
        self.channel_checks
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .insert(channel.as_str().into(), checked.clone());
        if is_core_channel {
            *self
                .checked
                .lock()
                .unwrap_or_else(|error| error.into_inner()) = Some(checked);
        }
    }

    /// 這個頻道目前快取的檢查結果是否仍然匹配（開發版改了私有倉庫或已關閉時不沿用舊快取）。
    fn checked_for(&self, channel: Channel) -> Option<Checked> {
        let validate = |checked: Checked| -> Option<Checked> {
            if checked.channel != channel.as_str() {
                return None;
            }
            if channel == Channel::Dev {
                let dev = read_dev_config(&self.data);
                let has_env_repo = std::env::var("TAP_CODE_UPDATE_REPO")
                    .ok()
                    .filter(|v| !v.trim().is_empty())
                    .is_some();
                if !dev.is_enabled() && !has_env_repo {
                    return None;
                }
                if !dev.repo.is_empty() && checked.repo.as_deref() != Some(dev.repo.as_str()) {
                    return None;
                }
            }
            Some(checked)
        };
        let active = self.channel(self.layout().ok().as_ref()) == channel;
        if active {
            if let Some(valid) = self.checked().and_then(&validate) {
                return Some(valid);
            }
        }
        let from_map = {
            let mut map = self
                .channel_checks
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            if !map.contains_key(channel.as_str()) {
                if let Some(disk) = fs::read(self.channel_check_path(channel))
                    .ok()
                    .and_then(|bytes| serde_json::from_slice::<Checked>(&bytes).ok())
                {
                    map.insert(channel.as_str().into(), disk);
                }
            }
            map.get(channel.as_str()).cloned()
        };
        if let Some(valid) = from_map.and_then(&validate) {
            return Some(valid);
        }
        self.checked().and_then(validate)
    }

    /// 向 GitHub 看執行內核目前目標頻道的最新一版（要連網，可能要幾秒），結果記下來；失敗時留著上一次找到的。
    pub async fn check(&self) -> Result<(), String> {
        let layout = self.layout()?;
        let channel = self.channel(Some(&layout));
        self.check_channel_inner(channel, true).await
    }

    /// 向 GitHub 檢查指定頻道（不改變執行內核的 `update-channel`；供「设置 → 客户端」獨立選頻道檢查）。
    pub async fn check_for_channel(&self, channel: Channel) -> Result<(), String> {
        self.check_channel_inner(channel, false).await
    }

    async fn check_channel_inner(
        &self,
        channel: Channel,
        require_layout: bool,
    ) -> Result<(), String> {
        let layout = if require_layout {
            Some(self.layout()?)
        } else {
            self.layout().ok()
        };
        let is_core_channel = self.channel(layout.as_ref()) == channel;
        let data = self.data.clone();
        let source = match tokio::task::spawn_blocking(move || Source::for_channel(&data, channel))
            .await
            .map_err(|error| error.to_string())?
        {
            Ok(source) => source,
            Err(error) => {
                let checked = Checked {
                    at: now_ms(),
                    channel: channel.as_str().into(),
                    repo: None,
                    latest: None,
                    error: Some(error.clone()),
                    ..Default::default()
                };
                self.save_checked(channel, is_core_channel, checked);
                self.bump();
                return Err(error);
            }
        };
        self.check_channel_with(&source, channel, require_layout)
            .await
    }

    async fn check_channel_with(
        &self,
        source: &Source,
        channel: Channel,
        require_layout: bool,
    ) -> Result<(), String> {
        let _busy = self.checking.lock().await;
        let layout = if require_layout {
            Some(self.layout()?)
        } else {
            self.layout().ok()
        };
        let is_core_channel = self.channel(layout.as_ref()) == channel;
        let installed = self.installed(layout.as_ref());
        let previous = self.checked_for(channel).filter(|checked| {
            checked.repo.is_none() || checked.repo.as_deref() == Some(source.repo.as_str())
        });
        let result = source.latest_and_clients(channel, &installed).await.map(
            |(latest, standalone_clients, standalone_compat, standalone_app_notes)| {
                (
                    latest.map(|candidate| keep_clients(candidate, previous.as_ref())),
                    standalone_clients,
                    standalone_compat,
                    standalone_app_notes,
                )
            },
        );
        let checked = match &result {
            Ok((latest, standalone_clients, standalone_compat, standalone_app_notes)) => Checked {
                at: now_ms(),
                channel: channel.as_str().into(),
                repo: Some(source.repo.clone()),
                latest: latest.clone(),
                standalone_clients: standalone_clients.clone(),
                standalone_compatible_clients: standalone_compat.clone(),
                standalone_app_notes: standalone_app_notes.clone(),
                error: None,
            },
            Err(error) => Checked {
                at: now_ms(),
                channel: channel.as_str().into(),
                repo: Some(source.repo.clone()),
                latest: previous.as_ref().and_then(|c| c.latest.clone()),
                standalone_clients: previous
                    .as_ref()
                    .map(|c| c.standalone_clients.clone())
                    .unwrap_or_default(),
                standalone_compatible_clients: previous
                    .as_ref()
                    .map(|c| c.standalone_compatible_clients.clone())
                    .unwrap_or_default(),
                standalone_app_notes: previous
                    .as_ref()
                    .map(|c| c.standalone_app_notes.clone())
                    .unwrap_or_default(),
                error: Some(error.clone()),
            },
        };
        self.save_checked(channel, is_core_channel, checked);
        self.bump();
        result.map(|_| ())
    }

    /// 供原生用戶端（macOS／Windows）應用內自更新在下載前向後端解析實際下載網址：
    /// 正式版與預覽版為公開倉庫無權杖，直接回傳 `browser_download_url`（不耗 GitHub API 配額）；
    /// 開發版有權杖時由後端向 GitHub API 換取短效免驗證預簽名網址，權杖不離開伺服器。
    pub async fn resolve_client_download(
        &self,
        platform: &str,
        build: u64,
    ) -> Result<ClientDownloadUrls, ClientDownloadError> {
        self.resolve_client_download_for_channel(platform, build, None)
            .await
    }

    pub async fn resolve_client_download_for_channel(
        &self,
        platform: &str,
        build: u64,
        requested_channel: Option<&str>,
    ) -> Result<ClientDownloadUrls, ClientDownloadError> {
        let layout = self.layout().ok();
        let active_channel = self.channel(layout.as_ref());
        let channel = if let Some(raw) = requested_channel.map(str::trim).filter(|s| !s.is_empty())
        {
            Channel::parse(raw)
                .ok_or_else(|| ClientDownloadError::NotFound("更新频道无效".into()))?
        } else {
            // 未指定頻道時：先找目前內核頻道，再找其他已快取頻道中含此 (platform, build) 的那一條。
            let mut matched = active_channel;
            if self
                .find_cached_client(active_channel, platform, build)
                .is_none()
            {
                for ch in [Channel::Stable, Channel::Preview, Channel::Dev] {
                    if ch != active_channel
                        && self.find_cached_client(ch, platform, build).is_some()
                    {
                        matched = ch;
                        break;
                    }
                }
            }
            matched
        };
        let data = self.data.clone();
        let source = tokio::task::spawn_blocking(move || Source::for_channel(&data, channel))
            .await
            .map_err(|error| ClientDownloadError::Resolve(error.to_string()))?
            .map_err(ClientDownloadError::Resolve)?;
        self.resolve_client_download_in_channel(&source, channel, platform, build)
            .await
    }

    fn find_cached_client(
        &self,
        channel: Channel,
        platform: &str,
        build: u64,
    ) -> Option<ClientBuild> {
        let checked = self.checked_for(channel)?;
        if let Some(candidate) = checked.latest {
            if let Some(found) = candidate
                .clients
                .into_iter()
                .chain(candidate.compatible_clients)
                .find(|item| item.platform == platform && item.build == build)
            {
                return Some(found);
            }
        }
        checked
            .standalone_clients
            .into_iter()
            .chain(checked.standalone_compatible_clients)
            .find(|item| item.platform == platform && item.build == build)
    }

    #[cfg(test)]
    async fn resolve_client_download_with(
        &self,
        source: &Source,
        platform: &str,
        build: u64,
    ) -> Result<ClientDownloadUrls, ClientDownloadError> {
        let layout = self.layout().ok();
        let channel = self.channel(layout.as_ref());
        self.resolve_client_download_in_channel(source, channel, platform, build)
            .await
    }

    async fn resolve_client_download_in_channel(
        &self,
        source: &Source,
        channel: Channel,
        platform: &str,
        build: u64,
    ) -> Result<ClientDownloadUrls, ClientDownloadError> {
        let mut found = self.find_cached_client(channel, platform, build);
        let mut refresh_error = None;
        // 快取中尚未找到或舊快取無 `apiUrl`：有權杖（或明確指定了其他頻道）時先刷新一次該頻道快取。
        if (found.is_none()
            || (source.token.is_some()
                && found.as_ref().is_some_and(|item| item.api_url.is_none())))
            && self.layout().is_ok()
        {
            if let Err(error) = self.check_channel_with(source, channel, true).await {
                refresh_error = Some(error);
            } else {
                found = self.find_cached_client(channel, platform, build);
            }
        }
        let Some(client) = found else {
            if let Some(error) = refresh_error {
                return Err(ClientDownloadError::Resolve(error));
            }
            return Err(ClientDownloadError::NotFound(
                "未找到对应版本的客户端安装包，请重新检查更新".into(),
            ));
        };
        if source.token.is_none() {
            return Ok(ClientDownloadUrls {
                url: client.url,
                sha256_url: client.sha256_url,
                sig_url: client.sig_url,
            });
        }
        if client.api_url.is_none() {
            if let Some(error) = refresh_error {
                return Err(ClientDownloadError::Resolve(error));
            }
        }
        let main_what = format!("获取 {}", client.name);
        let sha_what = format!("获取 {}.sha256", client.name);
        let sig_what = format!("获取 {}.sig", client.name);
        let resolve_main = async {
            match client.api_url.as_deref() {
                Some(api) => source.resolve_asset_url(api, &main_what).await,
                None => Ok(client.url.clone()),
            }
        };
        let resolve_sha = async {
            match client.sha256_api_url.as_deref() {
                Some(api) => source.resolve_asset_url(api, &sha_what).await.map(Some),
                None => Ok(client.sha256_url.clone()),
            }
        };
        let resolve_sig = async {
            match client.sig_api_url.as_deref() {
                Some(api) => source.resolve_asset_url(api, &sig_what).await.map(Some),
                None => Ok(client.sig_url.clone()),
            }
        };
        let (url, sha256_url, sig_url) = tokio::try_join!(resolve_main, resolve_sha, resolve_sig)
            .map_err(ClientDownloadError::Resolve)?;
        Ok(ClientDownloadUrls {
            url,
            sha256_url,
            sig_url,
        })
    }

    /// 這個頻道上一次找到的最新一版（換了頻道或改了開發版倉庫還沒重新檢查時沒有）。
    fn latest(&self, channel: Channel) -> Option<Candidate> {
        self.checked_for(channel).and_then(|checked| checked.latest)
    }

    fn downloaded(&self) -> Option<Downloaded> {
        serde_json::from_slice(&fs::read(self.download_path()).ok()?).ok()
    }

    /// 下載好、還沒換過去、比正在用的新（或為當前頻道的跨頻道切換目標）：執行內核與網頁版。
    fn ready(&self, installed: &ReleaseInfo) -> Option<Ready> {
        let downloaded = self.downloaded()?;
        let selected = self.channel(self.layout().ok().as_ref());
        let core = downloaded.dir.and_then(|dir| {
            let info = read_info(&dir);
            if info.version.as_deref() != Some(downloaded.version.as_str())
                || !dir.join(DEPLOY_SCRIPT).is_file()
            {
                return None;
            }
            let candidate = Version::parse(&downloaded.version)?;
            let is_newer = installed
                .version
                .as_deref()
                .and_then(Version::parse)
                .is_none_or(|installed| candidate > installed);
            let switch_ok = downloaded.channel_switch
                && downloaded.channel.as_deref() == Some(selected.as_str())
                && !same_release_info(&info, installed);
            (is_newer || switch_ok).then_some((downloaded.version, dir, info))
        });
        let core_version = core
            .as_ref()
            .map_or(installed.version.as_deref(), |(_, _, info)| {
                info.version.as_deref()
            });
        let core_level = core
            .as_ref()
            .and_then(|(_, _, info)| info.core_api_level)
            .or(Some(crate::compat::CORE_API_LEVEL));
        let standalone = self.standalone_web(self.layout().ok().as_ref());
        let web = downloaded.web.filter(|_| !standalone).and_then(|web| {
            let meta = web::WebMeta::parse(&fs::read(web.dir.join(web::META)).ok()?)?;
            let web_floor = core
                .as_ref()
                .filter(|_| downloaded.channel_switch)
                .and_then(|(_, _, info)| info.web_version.as_deref())
                .or(installed.web_version.as_deref());
            let usable = meta.version == web.version
                && web::web_newer(&web.version, web_floor)
                && web::core_satisfies_compat(
                    meta.min_core_level,
                    core_level,
                    meta.min_core.as_deref(),
                    core_version,
                );
            usable.then_some((web.version, web.dir))
        });
        (core.is_some() || web.is_some()).then_some(Ready { core, web })
    }

    fn download_status(&self, installed: &ReleaseInfo) -> Value {
        let relaxed = std::sync::atomic::Ordering::Relaxed;
        let running = self
            .downloading
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .clone();
        if let Some(version) = running {
            return json!({
                "state": "running",
                "version": version,
                "received": self.progress.received.load(relaxed),
                "total": self.progress.total.load(relaxed),
            });
        }
        if let Some(ready) = self.ready(installed) {
            let web = ready.web.map(|(version, _)| version);
            // 只有網頁版時照網頁版寫：不重啟，頁面上是「刷新页面以应用」。
            let (version, restart) = match ready.core {
                Some((version, _, info)) => (version, restart_to(installed, &info)),
                None => (web.clone().unwrap_or_default(), false),
            };
            let mut value = json!({
                "state": "ready",
                "version": version,
                "restart": restart,
            });
            if let Some(web) = web {
                value["web"] = json!(web);
            }
            return value;
        }
        match self.downloaded() {
            Some(Downloaded {
                version,
                at,
                error: Some(error),
                ..
            }) => json!({ "state": "failed", "version": version, "error": error, "at": at }),
            _ => json!({ "state": "idle" }),
        }
    }

    fn job(&self) -> Option<Value> {
        let job: Job = serde_json::from_slice(&fs::read(self.job_path()).ok()?).ok()?;
        let alive = match job.pid {
            Some(pid) => crate::system::alive(pid),
            None => systemd("systemctl")
                .args(["is-active", "--quiet", &format!("{}.service", job.unit)])
                .status()
                .is_ok_and(|status| status.success()),
        };
        let finished = fs::metadata(self.log_path())
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|time| time.as_millis() as u64);
        // 紀錄檔比這次工作開始得早：是上一次的（這次的單元還沒寫），它的 EXIT 不算這次的。只換前端的
        // 更新一秒內就做完，以前剛按下時會讀到上一次的「EXIT 0」，以為已經換好，頁面又顯示可以按的「刷新」。
        let log = if finished.is_some_and(|at| at >= job.started_at) {
            fs::read_to_string(self.log_path()).unwrap_or_default()
        } else {
            String::new()
        };
        let exit = log
            .lines()
            .rev()
            .find_map(|line| line.strip_prefix("TAP-UPDATE-EXIT "))
            .and_then(|code| code.trim().parse::<i32>().ok());
        let lines: Vec<&str> = log.lines().collect();
        let tail = lines[lines.len().saturating_sub(LOG_LINES)..].join("\n");
        Some(json!({
            "kind": match job.kind.as_str() {
                "restart" => "restart",
                "rollback" => "rollback",
                _ => "apply",
            },
            "target": job.target,
            "startedAt": job.started_at,
            "running": job_is_running(alive, exit, now_ms().saturating_sub(job.started_at)),
            "exit": exit,
            "finishedAt": if exit.is_some() { finished } else { None },
            "log": tail,
        }))
    }

    fn job_running(&self) -> bool {
        self.job().is_some_and(|job| job["running"] == true)
    }

    /// 各頻道獨立的原生用戶端檢查結果摘要（供「设置 → 客户端」獨立選頻道使用，與執行內核頻道解耦）。
    fn channels_value(&self, installed: &ReleaseInfo, dev: &DevConfig) -> Value {
        let mut out = serde_json::Map::new();
        for ch in [Channel::Stable, Channel::Preview, Channel::Dev] {
            if ch == Channel::Dev && !dev.is_enabled() {
                continue;
            }
            if let Some(checked) = self.checked_for(ch) {
                let target_core_level = checked
                    .latest
                    .as_ref()
                    .map(|cand| {
                        let (installed_ch, installed_repo) = installed_channel_and_repo(installed);
                        let (core_offer, _) =
                            offer_core(cand, installed, ch, installed_ch, installed_repo);
                        core_level_after_for(cand, core_offer)
                    })
                    .unwrap_or(crate::compat::CORE_API_LEVEL);
                let (clients, compat_clients, app_notes_raw) = match &checked.latest {
                    Some(cand) => (
                        &cand.clients[..],
                        &cand.compatible_clients[..],
                        cand.app_notes.as_str(),
                    ),
                    None => (
                        &checked.standalone_clients[..],
                        &checked.standalone_compatible_clients[..],
                        checked.standalone_app_notes.as_str(),
                    ),
                };
                let mut entry = json!({
                    "channel": ch.as_str(),
                    "checkedAt": checked.at,
                    "error": checked.error,
                    "clients": clients_value_with_compat(
                        clients,
                        compat_clients,
                        crate::compat::CORE_API_LEVEL,
                        target_core_level,
                    ),
                });
                if !app_notes_raw.is_empty() {
                    let (_, _, app_rel_zh, app_rel_en) =
                        releases::format_bilingual_notes(app_notes_raw, None, true);
                    entry["releaseNotesZh"] = json!(app_rel_zh);
                    entry["releaseNotesEn"] = json!(app_rel_en);
                }
                out.insert(ch.as_str().into(), entry);
            }
        }
        Value::Object(out)
    }

    /// 最新一版給頁面看的樣子（跟正在用的比，含跨頻道切換判定）。
    fn latest_value(
        &self,
        candidate: &Candidate,
        installed: &ReleaseInfo,
        channel: Channel,
    ) -> Value {
        let (installed_ch, installed_repo) = installed_channel_and_repo(installed);
        let (core_offer, channel_switch) =
            offer_core(candidate, installed, channel, installed_ch, installed_repo);
        let (raw_zh, raw_en) = releases::split_release_body_langs(&candidate.notes);
        let recent_zh = recent_notes(&raw_zh);
        let recent_en = recent_notes(&raw_en);
        let (notes_zh, notes_en) = if channel_switch {
            (recent_zh.clone(), recent_en.clone())
        } else {
            (
                newer_notes(&raw_zh, installed.version.as_deref()),
                newer_notes(&raw_en, installed.version.as_deref()),
            )
        };
        let target_core_level = core_level_after_for(candidate, core_offer);
        let web_client = if self.standalone_web(self.layout().ok().as_ref()) {
            None
        } else {
            web_value_for(candidate, installed, core_offer, channel_switch)
        };
        let eff_channel = if channel == Channel::Dev {
            Channel::Dev.as_str()
        } else {
            candidate.channel.as_str()
        };
        let mut value = json!({
            "version": candidate.version,
            "channel": eff_channel,
            "sourceChannel": channel.as_str(),
            "notes": notes_zh,
            "notesZh": notes_zh,
            "notesEn": notes_en,
            "releaseNotes": recent_zh,
            "releaseNotesZh": recent_zh,
            "releaseNotesEn": recent_en,
            "publishedAt": candidate.published_at,
            "web": candidate.info.web_version,
            "webChanged": changed(&installed.web_tree, &candidate.info.web_tree),
            "server": candidate.info.server_version,
            "serverChanged": changed(&installed.server_tree, &candidate.info.server_tree),
            "parsers": candidate.info.parsers.as_deref().map(parsers_value),
            "app": candidate.info.app_version,
            "appChanged": app_changes_on_update(
                service_app_tree().as_deref(),
                &candidate.info,
                migrates_first(),
            ),
            "size": candidate.bundle.size,
            "newer": core_offer,
            "channelSwitch": channel_switch,
            "restart": restart_to(installed, &candidate.info),
            // 原生用戶端（iOS、macOS、Android、Windows）可以下載的最新一份，含相容等級與相容回退版。
            "clients": clients_value_with_compat(
                &candidate.clients,
                &candidate.compatible_clients,
                crate::compat::CORE_API_LEVEL,
                target_core_level,
            ),
            // 用戶端這條線最新的網頁版（可以單獨換，不重啟）。`web` 照舊是執行內核的包帶的網頁版版本（舊 App 照字串讀）。
            "webClient": web_client,
        });
        if !candidate.app_notes.is_empty() {
            let (app_notes_zh, app_notes_en, app_rel_zh, app_rel_en) =
                releases::format_bilingual_notes(
                    &candidate.app_notes,
                    installed.web_version.as_deref(),
                    channel_switch,
                );
            value["appNotesZh"] = json!(app_notes_zh);
            value["appNotesEn"] = json!(app_notes_en);
            value["appReleaseNotesZh"] = json!(app_rel_zh);
            value["appReleaseNotesEn"] = json!(app_rel_en);
        }
        if let Some(level) = candidate.info.core_api_level {
            value["coreApiLevel"] = json!(level);
        }
        if let Some(level) = candidate.info.min_client_level {
            value["minClientLevel"] = json!(level);
        }
        if let Some(ver) = &candidate.info.min_client_version {
            value["minClientVersion"] = json!(ver);
        }
        value
    }

    /// 會話欄底部那一行要的：有沒有新版、下載到哪裡、正在不在套用。只讀本機的檔案（GitHub 的由
    /// `spawn_check` 每小時看一次），頁面每分鐘問一次也很便宜。不是部署腳本裝的時 available 是 false。
    pub fn summary(&self) -> Value {
        let Ok(layout) = self.layout() else {
            return json!({ "available": false });
        };
        let installed = self.installed(Some(&layout));
        let channel = self.channel(Some(&layout));
        let (installed_ch, _) = installed_channel_and_repo(&installed);
        let dev = self.dev_config();
        let job = self.job().map(|job| {
            json!({
                "kind": job["kind"],
                "running": job["running"],
                "exit": job["exit"],
                "startedAt": job["startedAt"],
                "finishedAt": job["finishedAt"],
                "target": job["target"],
            })
        });
        json!({
            "available": true,
            "channel": channel.as_str(),
            "dev": {
                "enabled": dev.is_enabled(),
                "repo": dev.repo,
                "hasToken": !dev.token.is_empty(),
            },
            "channels": self.channels_value(&installed, &dev),
            "version": installed.version,
            // 正在用的執行內核與正在提供的網頁版（用戶端的版本；切換發佈格式之前是整數的建置號）。
            "installed": {
                "version": installed.version,
                "webVersion": installed.web_version,
                "compat": crate::compat::info_json(installed_ch.map(Channel::as_str)),
            },
            // 還由舊 Tap-Code.app 代管：更新前先遷移（會話欄的確認寫明，見 `migrates_first`）。
            "migrate": migrates_first(),
            "latest": self.latest(channel).map(|candidate| self.latest_value(&candidate, &installed, channel)),
            "download": self.download_status(&installed),
            "job": job,
        })
    }

    /// 「关于与更新」的狀態。
    pub fn status(&self) -> Value {
        let layout = self.layout();
        let ok = layout.as_ref().ok();
        let installed = self.installed(ok);
        let channel = self.channel(ok);
        let (installed_ch, _) = installed_channel_and_repo(&installed);
        let dev = self.dev_config();
        let checked = self.checked_for(channel);
        let checking = self.checking.try_lock().is_err();
        json!({
            "available": layout.is_ok(),
            "canRestart": ok.and_then(Layout::script).is_some(),
            "reason": layout.as_ref().err(),
            // 還由舊 Tap-Code.app 代管：更新前部署腳本先遷移到系統服務、移除舊 App，後端重啟一次（「关于与更新」
            // 寫明；這時 latest、download 的 restart 一律是 true，appChanged 是 false）。更早的後端沒有這一項。
            "migrate": migrates_first(),
            "channel": channel.as_str(),
            // 開發環境獨立維護的開關與私有倉庫資訊（只回報是否已存權杖，絕不回傳明文）。
            "dev": {
                "enabled": dev.is_enabled(),
                "repo": dev.repo,
                "hasToken": !dev.token.is_empty(),
            },
            "channels": self.channels_value(&installed, &dev),
            "installed": {
                "version": installed.version,
                "channel": installed.channel,
                "compat": crate::compat::info_json(installed_ch.map(Channel::as_str)),
                // 更早的部署方式只記得前端的提交（web）。
                "commit": installed.commit.clone().or(installed.web.clone()),
                "web": installed.web_version,
                // 跟 web 同一個值，與摘要的 installed.webVersion 同名。
                "webVersion": installed.web_version,
                "server": installed.server_version,
                // 對話解析編譯在後端裡：照正在執行的後端寫。
                "parsers": parsers_value(&crate::harness::parser_versions()),
                // 服務由 Tap-Code.app 代管時（macOS）。
                "app": service_app(&installed),
                "release": ok.map(|layout| layout.current.clone()),
                "deployedAt": ok.and_then(|layout| deployed_at(&layout.current)),
            },
            // 正在執行的後端（只換過前端時，跟發佈版本記的一樣）。
            "running": { "server": crate::VERSION },
            "check": {
                "checkedAt": checked.as_ref().map(|checked| checked.at),
                "error": checked.as_ref().and_then(|checked| checked.error.clone()),
                "checking": checking,
            },
            "latest": checked
                .and_then(|checked| checked.latest)
                .map(|candidate| self.latest_value(&candidate, &installed, channel)),
            "download": self.download_status(&installed),
            "job": self.job(),
            "previous": ok.and_then(|layout| layout.previous().map(|release| json!({
                "release": release,
                "deployedAt": deployed_at(&release),
                "version": layout.info(&release).version,
                "restart": layout.restarts_for(&release),
                // 哪一部分不同（頁面照它寫換回去為什麼要重啟）。
                "serverChanged": layout.server_changes_to(&release),
                "appChanged": layout.app_changes_to(&release, service_app_tree().as_deref()),
            }))),
        })
    }

    /// 在服務外面跑一段 bash（輸出寫進 update.log，最後一行是 TAP-UPDATE-EXIT <結束碼>）。Linux 用
    /// systemd-run（要重啟服務時，在服務裡跑的會被一起結束）；macOS 與 TAP_CODE_UPDATE_RUNNER=direct（測試、
    /// 預覽）直接在背景、另開程序群組跑：launchd 重啟服務只結束後端本身（見部署腳本的 launchd_plist）。
    fn launch(&self, kind: &str, target: Option<String>, script: &str) -> Result<(), String> {
        if self.job_running() || self.service.busy() {
            return Err("上一次的更新还在进行".into());
        }
        // 開始的時間在單元起來之前記下，單元寫的紀錄檔一定比它晚（見 `job`）；上一次的紀錄先清掉。
        let started_at = now_ms();
        let unit = format!("tap-{kind}-{started_at}");
        let log = self.log_path();
        let _ = fs::write(&log, "");
        let wrapped = format!(
            "exec > {log} 2>&1\necho \"== $(date -Iseconds)\"\n{script}",
            log = shell_quote(&log.to_string_lossy())
        );
        let direct = cfg!(target_os = "macos")
            || std::env::var("TAP_CODE_UPDATE_RUNNER").as_deref() == Ok("direct");
        // 重啟可能在 HTTP 回應送出前就終止舊程序。讓回應與工作狀態先交給用戶端，再開始維運。
        let wrapped = if kind == "restart" {
            format!("sleep 1\n{wrapped}")
        } else {
            wrapped
        };
        let pid = if direct {
            let mut command = Command::new("bash");
            command
                .args(["-c", &wrapped])
                .current_dir(&self.data)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            let mut child = crate::system::process::detach_group(&mut command)
                .spawn()
                .map_err(|error| format!("执行部署脚本失败：{error}"))?;
            let pid = child.id();
            std::thread::spawn(move || {
                let _ = child.wait();
            });
            Some(pid)
        } else {
            let home = std::env::var("HOME")
                .ok()
                .filter(|home| !home.is_empty())
                .or_else(|| crate::account::is_root().then(|| "/root".into()))
                .ok_or("服务没有 HOME，没办法执行部署脚本")?;
            let path =
                std::env::var("PATH").unwrap_or_else(|_| "/usr/local/bin:/usr/bin:/bin".into());
            let status = systemd("systemd-run")
                .args([
                    &format!("--unit={unit}"),
                    "--collect",
                    "--quiet",
                    &format!("--setenv=PATH={path}"),
                    // 臨時的 unit 沒有 HOME：gh 要靠它找登入資訊。
                    &format!("--setenv=HOME={home}"),
                    &format!("--working-directory={}", self.data.display()),
                    "bash",
                    "-c",
                    &wrapped,
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .output()
                .map_err(|error| format!("systemd-run 执行失败：{error}"))?;
            if !status.status.success() {
                return Err(format!(
                    "systemd-run 失败：{}",
                    String::from_utf8_lossy(&status.stderr).trim()
                ));
            }
            None
        };
        // 日誌（設定的「日志」頁）：換到哪一版；過程與結果在資料目錄的 update.log。
        crate::log_info!(
            "开始{}：{}（过程记在 update.log）",
            match kind {
                "rollback" => "回到上一版",
                "restart" => "重启服务",
                _ => "更新",
            },
            target.as_deref().unwrap_or("未知版本")
        );
        let job = Job {
            kind: kind.into(),
            unit,
            started_at,
            target,
            pid,
        };
        fs::write(
            self.job_path(),
            serde_json::to_vec_pretty(&job).unwrap_or_default(),
        )
        .map_err(|error| format!("记录更新状态失败：{error}"))?;
        self.bump();
        Ok(())
    }

    /// Windows：以脫離後端與 Job 的方式（`CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS | CREATE_BREAKAWAY_FROM_JOB`）
    /// 啟動已安裝的 `tap-code.ps1`，由腳本把日誌與 `TAP-UPDATE-EXIT <結束碼>` 寫進 `update.log`。
    fn launch_windows(
        &self,
        kind: &str,
        target: Option<String>,
        plan: &WindowsJobPlan,
    ) -> Result<(), String> {
        if self.job_running() || self.service.busy() {
            return Err("上一次的更新还在进行".into());
        }
        let started_at = now_ms();
        let unit = format!("tap-{kind}-{started_at}");
        let log = self.log_path();
        let _ = fs::write(&log, "");
        let build = |allow_breakaway: bool| {
            let mut command = Command::new(&plan.program);
            command
                .args(&plan.args)
                .current_dir(&self.data)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if allow_breakaway {
                crate::system::process::detach_holder(&mut command);
            } else {
                crate::system::process::detach_group(&mut command);
            }
            command
        };
        let mut child = match build(true).spawn() {
            Ok(child) => child,
            Err(error) if crate::system::process::breakaway_denied(&error) => build(false)
                .spawn()
                .map_err(|err| format!("执行部署脚本失败：{err}"))?,
            Err(error) => return Err(format!("执行部署脚本失败：{error}")),
        };
        let pid = child.id();
        std::thread::spawn(move || {
            let _ = child.wait();
        });
        crate::log_info!(
            "开始{}：{}（过程记在 update.log）",
            match kind {
                "rollback" => "回到上一版",
                "restart" => "重启服务",
                _ => "更新",
            },
            target.as_deref().unwrap_or("未知版本")
        );
        let job = Job {
            kind: kind.into(),
            unit,
            started_at,
            target,
            pid: Some(pid),
        };
        fs::write(
            self.job_path(),
            serde_json::to_vec_pretty(&job).unwrap_or_default(),
        )
        .map_err(|error| format!("记录更新状态失败：{error}"))?;
        self.bump();
        Ok(())
    }

    /// 換到下載好的那一版：Linux／macOS 交給下載包裡的部署腳本（`tap-code apply`）；Windows 交給已安裝的
    /// `tap-code.ps1`。後端沒改時只換前端、不重啟；要重啟時正在執行的 CLI 由保管程序拿著，照樣跑。
    pub fn start_apply(&self) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let layout = self.layout()?;
        if self
            .downloading
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .is_some()
        {
            return Err("新版本还在下载".into());
        }
        let installed = self.installed(Some(&layout));
        let Ready { core, web } = self.ready(&installed).ok_or("还没有下载好的新版本")?;
        let version = match (&core, &web) {
            (Some((version, _, _)), _) | (None, Some((version, _))) => version.clone(),
            (None, None) => return Err("还没有下载好的新版本".into()),
        };
        self.launch_apply(
            &layout,
            version,
            core.as_ref().map(|(_, dir, _)| dir.as_path()),
            web.as_ref().map(|(_, dir)| dir.as_path()),
        )
    }

    /// 把下載好的執行內核、網頁版交給部署腳本（至少一個；呼叫的人拿著 `lock`）。
    fn launch_apply(
        &self,
        layout: &Layout,
        version: String,
        core_dir: Option<&Path>,
        web_dir: Option<&Path>,
    ) -> Result<(), String> {
        if cfg!(windows) {
            let script = layout.script().ok_or("找不到部署脚本")?;
            let plan = plan_windows_job(
                &script,
                &layout.name,
                &self.log_path(),
                "apply",
                core_dir,
                web_dir,
            )?;
            return self.launch_windows("apply", Some(version), &plan);
        }
        // 執行內核交給下載的那一份帶的部署腳本；只換網頁版時用正在用的那一份帶的（網頁版的包裡沒有部署腳本）。
        let script = match core_dir {
            Some(dir) => dir.join("tap-code"),
            None => layout.script().ok_or("找不到部署脚本")?,
        };
        let command = apply_command(&script, &layout.name, core_dir, web_dir);
        self.launch("apply", Some(version), &command)
    }

    /// 回到上一版：部署腳本把 current 換回前一份完整的發佈版本，後端不同時才重啟服務。
    pub fn start_rollback(&self) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let layout = self.layout()?;
        let target = layout.previous().ok_or("没有可以回去的上一版")?;
        let script = layout.script().ok_or("找不到部署脚本")?;
        if cfg!(windows) {
            let plan = plan_windows_job(
                &script,
                &layout.name,
                &self.log_path(),
                "rollback",
                None,
                None,
            )?;
            return self.launch_windows("rollback", Some(target), &plan);
        }
        let command = format!(
            "bash {} --name {} rollback\necho TAP-UPDATE-EXIT $?",
            shell_quote(&script.to_string_lossy()),
            shell_quote(&layout.name),
        );
        self.launch("rollback", Some(target), &command)
    }

    /// 只重啟目前的服務，沿用同一個部署工作槽，不下載或切換版本。
    pub fn start_restart(&self) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        if self
            .downloading
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .is_some()
        {
            return Err("新版本还在下载".into());
        }
        let layout = self.layout()?;
        let script = layout.script().ok_or("找不到部署脚本")?;
        if cfg!(windows) {
            let plan = plan_windows_job(
                &script,
                &layout.name,
                &self.log_path(),
                "restart",
                None,
                None,
            )?;
            return self.launch_windows("restart", None, &plan);
        }
        let command = format!(
            "bash {} --name {} restart\necho TAP-UPDATE-EXIT $?",
            shell_quote(&script.to_string_lossy()),
            shell_quote(&layout.name),
        );
        self.launch("restart", None, &command)
    }
}

/// 開始下載頻道的最新一版（比正在用的新才下載），在背景做；進度與結果看 `status`。
pub fn start_download(state: &Arc<crate::AppState>) -> Result<(), String> {
    let updater = &state.updater;
    let _manual = updater.gate.manual()?;
    let _guard = updater
        .lock
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let layout = updater.layout()?;
    let installed = updater.installed(Some(&layout));
    let channel = updater.channel(Some(&layout));
    let candidate = updater
        .latest(channel)
        .ok_or("还没有检查到新版本，请先检查更新")?;
    // 執行內核與網頁版各自看有沒有新的（含跨頻道切換）；兩個都有時一起下載。
    let (installed_ch, installed_repo) = installed_channel_and_repo(&installed);
    let (core, channel_switch) = offer_core(
        &candidate,
        &installed,
        channel,
        installed_ch,
        installed_repo,
    );
    let step = if updater.standalone_web(Some(&layout)) {
        WebStep::Nothing
    } else {
        web_step_for(&candidate, &installed, core, channel_switch)
    };
    let web = match step {
        WebStep::Fetch(web) => Some(*web),
        WebStep::Blocked(min_core) if !core => {
            let version = candidate
                .web
                .as_ref()
                .map_or("", |web| web.version.as_str());
            return Err(web::blocked_message(version, &min_core));
        }
        _ => None,
    };
    if !core && web.is_none() {
        return Err("已经是最新版本".into());
    }
    if updater.job_running() || updater.service.busy() {
        return Err("正在更新".into());
    }
    let task = CoreDownload {
        layout,
        candidate,
        core,
        web,
        installed,
        channel,
        channel_switch,
    };
    updater.begin_download(&task)?;
    let state = Arc::clone(state);
    tokio::spawn(async move {
        let _ = state.updater.run_download(task).await;
    });
    Ok(())
}

/// 一次下載要做的事：執行內核（`core` 為真時）與跟著部署腳本換的網頁版（`web`）。
struct CoreDownload {
    layout: Layout,
    candidate: Candidate,
    core: bool,
    web: Option<releases::WebRelease>,
    installed: ReleaseInfo,
    channel: Channel,
    channel_switch: bool,
}

impl CoreDownload {
    /// 頁面上寫的版本：只有網頁版時是網頁版的。
    fn label(&self) -> String {
        match (&self.web, self.core) {
            (Some(web), false) => web.version.clone(),
            _ => self.candidate.version.clone(),
        }
    }
}

impl Updater {
    /// 記下正在下載（同一時間只下載一份），進度歸零。
    fn begin_download(&self, task: &CoreDownload) -> Result<(), String> {
        {
            let mut downloading = self
                .downloading
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            if downloading.is_some() {
                return Err("正在下载".into());
            }
            *downloading = Some(task.label());
        }
        self.progress.begin(if task.core {
            task.candidate.bundle.size
        } else {
            task.web.as_ref().map_or(0, |web| web.bundle.size)
        });
        self.bump();
        Ok(())
    }

    /// 不再下載了（做完、失敗或取消）。
    fn end_download(&self) {
        *self
            .downloading
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = None;
        self.bump();
    }

    /// 下載、核對、解開，結果記在 update-download.json；沒成功時傳回原因。
    async fn run_download(&self, task: CoreDownload) -> Result<(), String> {
        let label = task.label();
        let pending = task.layout.pending();
        let data = self.data.clone();
        let channel = task.channel;
        let result =
            match tokio::task::spawn_blocking(move || Source::for_channel(&data, channel)).await {
                Ok(Ok(source)) => {
                    fetch_both(
                        &source,
                        &task.candidate,
                        task.core,
                        task.web.as_ref(),
                        &task.installed,
                        &pending,
                        &self.progress,
                    )
                    .await
                }
                Ok(Err(error)) => Err(error),
                Err(error) => Err(error.to_string()),
            };
        let (dir, web_dir, error) = match result {
            Ok((dir, web_dir)) => (dir, web_dir, None),
            Err(error) => (None, None, Some(error)),
        };
        let downloaded = Downloaded {
            version: label,
            at: now_ms(),
            dir,
            error: error.clone(),
            web: task.web.zip(web_dir).map(|(web, dir)| WebDownloaded {
                version: web.version,
                dir,
            }),
            channel: Some(channel.as_str().into()),
            channel_switch: task.channel_switch,
        };
        let _ = fs::write(
            self.download_path(),
            serde_json::to_vec_pretty(&downloaded).unwrap_or_default(),
        );
        self.end_download();
        error.map_or(Ok(()), Err)
    }
}

/// 下載這一次要換的：執行內核（`core` 為真時）與網頁版（`web`），先執行內核、再網頁版（網頁版照換上之後的執行內核
/// 比 minCore）；傳回兩個資料夾。有一個失敗就算失敗（已下載好的留著，重試時直接用）。
async fn fetch_both(
    source: &Source,
    candidate: &Candidate,
    core: bool,
    web: Option<&releases::WebRelease>,
    installed: &ReleaseInfo,
    pending: &Path,
    progress: &Progress,
) -> Result<(Option<PathBuf>, Option<PathBuf>), String> {
    let keep = web.map(|web| web::folder_of(&web.version));
    let dir = if core {
        Some(download(source, candidate, pending, progress, keep.as_deref()).await?)
    } else {
        None
    };
    let web_dir = match web {
        Some(web) => {
            let after = core_after_for(candidate, installed, core);
            let after_level = core_level_after_for(candidate, core);
            Some(
                web::download_web(
                    source,
                    web,
                    pending,
                    progress,
                    after.as_deref(),
                    Some(after_level),
                )
                .await?,
            )
        }
        None => None,
    };
    Ok((dir, web_dir))
}

/// 僅在更新／回滾／重啟背景任務啟動後執行：持續追蹤任務是否結束（特別是不重啟後端的純前端套用），
/// 結束或服務關閉時自動停止，平時無任何背景輪詢。
pub fn watch_job(state: Arc<crate::AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.tick().await;
        for _ in 0..900 {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let check = Arc::clone(&state);
            let running = tokio::task::spawn_blocking(move || check.updater.job_running())
                .await
                .unwrap_or(false);
            if !running {
                state.updater.bump();
                break;
            }
        }
    });
}

/// 每小時自己看一次頻道有沒有新版（開機兩分鐘後第一次），會話欄底部才知道可以更新。不是部署腳本裝的
/// （開發模式、沒有前端）時不看；看不到（沒網路、沒登入資訊）就等下一次。只看、不下載。
pub fn spawn_check(state: Arc<crate::AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let first = tokio::time::Instant::now() + Duration::from_secs(120);
        let mut tick = tokio::time::interval_at(first, Duration::from_secs(3600));
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            if state.updater.layout().is_ok() {
                let _ = state.updater.check().await;
            }
            // 獨立網頁端有自己的頻道：一併每小時檢查，設定頁、側欄與頂欄的「网页客户端有新版本」才有資料可讀。
            if state.web_updater.is_available() {
                let _ = state.web_updater.check().await;
            }
        }
    });
}

/// 命令列（部署腳本的 tap-code update 用）：頻道的最新一版跟 `<app>/current` 比，印出一行一項——
/// latest=<版本>、newer=yes|no、restart=yes|no；`fetch` 而且比較新時下載、核對、解開，再印 ready=<資料夾>。
pub async fn cli(
    data_dir: &Path,
    app: &Path,
    channel: Option<&str>,
    fetch: bool,
) -> Result<(), String> {
    let mut installed = read_info(&app.join("current"));
    if installed.web_version.is_none() {
        let web_current = app.join("web-client").join("current");
        if let Some(meta) = fs::read(web_current.join(web::META))
            .ok()
            .and_then(|bytes| web::WebMeta::parse(&bytes))
        {
            if !meta.version.trim().is_empty() {
                installed.web_version = Some(meta.version);
            }
            if installed.web_min_core.is_none() {
                installed.web_min_core = meta.min_core;
            }
        }
    }
    let channel = match channel {
        Some(text) => Channel::parse(text).ok_or("频道只能是 stable、preview 或 dev")?,
        None => channel_of(data_dir, &installed),
    };
    let data = data_dir.to_path_buf();
    let source = tokio::task::spawn_blocking(move || Source::for_channel(&data, channel))
        .await
        .map_err(|error| error.to_string())??;
    let Some(candidate) = source.latest(channel, &installed).await? else {
        println!("latest=");
        println!("newer=no");
        return Ok(());
    };
    let (installed_ch, installed_repo) = installed_channel_and_repo(&installed);
    let (core_offer, channel_switch) = offer_core(
        &candidate,
        &installed,
        channel,
        installed_ch,
        installed_repo,
    );
    let yes = |value: bool| if value { "yes" } else { "no" };
    println!("latest={}", candidate.version);
    println!("newer={}", yes(core_offer));
    println!("restart={}", yes(restart_to(&installed, &candidate.info)));
    // 原生用戶端可以下載的建置號（client_ios=431），認不出來的平台不印；部署腳本只照開頭讀上面幾行。
    for client in &candidate.clients {
        println!("client_{}={}", client.platform, client.build);
    }
    // 用戶端這條線的網頁版（新格式才有）：web_newer 是比正在提供的新，web_blocked 是執行內核（連這一次的新版）不夠新。
    let missing = cfg!(target_os = "linux")
        && installed.web_version.is_none()
        && !app.join("current/app-web/index.html").is_file();
    let step = cli_web_step(&candidate, &installed, core_offer, channel_switch, missing);
    if let Some(web) = &candidate.web {
        println!("web={}", web.version);
        println!(
            "web_newer={}",
            yes(web::web_newer(
                &web.version,
                installed.web_version.as_deref()
            ))
        );
        if let WebStep::Blocked(min_core) = &step {
            println!("web_blocked={min_core}");
        }
    }
    let web = match step {
        WebStep::Fetch(web) if fetch => Some(*web),
        _ => None,
    };
    let pending = app.join("pending");
    let progress = Progress::default();
    let keep = web.as_ref().map(|web| web::folder_of(&web.version));
    if fetch && core_offer {
        eprintln!(
            "    Downloading Tap-Code {} ({:.1} MB)",
            candidate.version,
            candidate.bundle.size as f64 / 1_048_576.0
        );
        let dir = download(&source, &candidate, &pending, &progress, keep.as_deref()).await?;
        println!("ready={}", dir.display());
    }
    if let Some(web) = web {
        eprintln!(
            "    Downloading the web client {} ({:.1} MB)",
            web.version,
            web.bundle.size as f64 / 1_048_576.0
        );
        let after = core_after_for(&candidate, &installed, core_offer);
        let after_level = core_level_after_for(&candidate, core_offer);
        let dir = web::download_web(
            &source,
            &web,
            &pending,
            &progress,
            after.as_deref(),
            Some(after_level),
        )
        .await?;
        println!("ready_web={}", dir.display());
    }
    Ok(())
}

/// Linux／macOS 換上下載好的版本的命令：`bash <腳本> --name <名稱> apply [<執行內核>] [--web <網頁版>]`，最後一行印結束碼。
fn apply_command(script: &Path, name: &str, core: Option<&Path>, web: Option<&Path>) -> String {
    let mut command = format!(
        "bash {} --name {} apply",
        shell_quote(&script.to_string_lossy()),
        shell_quote(name),
    );
    if let Some(dir) = core {
        command.push_str(&format!(" {}", shell_quote(&dir.to_string_lossy())));
    }
    if let Some(dir) = web {
        command.push_str(&format!(" --web {}", shell_quote(&dir.to_string_lossy())));
    }
    command.push_str("\necho TAP-UPDATE-EXIT $?");
    command
}

/// systemctl、systemd-run：以普通使用者執行時（systemd --user 服務）加上 --user。
fn systemd(program: &str) -> Command {
    let mut command = Command::new(program);
    if !crate::account::is_root() {
        command.arg("--user");
    }
    command
}

/// 放進 bash 的字串：單引號包起來，裡面的單引號跳脫。
fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn release_names_tell_when_they_were_deployed() {
        // 2026-10-20T09:52:30Z
        assert_eq!(
            deployed_at("20261020T095230Z-1848023"),
            Some(1_792_489_950_000)
        );
        assert_eq!(
            deployed_at("20261020T095230Z-0.2.1-preview.5"),
            Some(1_792_489_950_000)
        );
        assert_eq!(deployed_at("19700101T000000Z-1"), Some(0));
        assert_eq!(deployed_at("not-a-release"), None);
    }

    #[test]
    fn a_just_launched_job_counts_as_running_before_its_unit_is_active() {
        // 剛起（單元還在 activating，is-active 還不算 active）、還沒寫 EXIT：算在跑，頁面不會又顯示成可更新。
        assert!(job_is_running(false, None, 500));
        // 單元活著、還沒寫 EXIT：在跑。
        assert!(job_is_running(true, None, 60_000));
        // 過了寬限期、單元也不活了、還沒寫 EXIT：當成結束（異常死掉）。
        assert!(!job_is_running(false, None, 60_000));
        // 寫了 EXIT：不管單元活不活都算做完。
        assert!(!job_is_running(true, Some(0), 500));
        assert!(!job_is_running(false, Some(1), 500));
    }

    #[test]
    fn the_exit_line_of_the_previous_job_does_not_finish_a_new_one() {
        let root = tempfile::tempdir().unwrap();
        let updater = Updater::open(root.path());
        // 上一次的紀錄寫著 EXIT 0（一小時前）；這一次剛按下，單元還沒寫紀錄。
        fs::write(updater.log_path(), "== before\nTAP-UPDATE-EXIT 0\n").unwrap();
        let hour_ago = SystemTime::now() - Duration::from_secs(3600);
        fs::File::options()
            .write(true)
            .open(updater.log_path())
            .unwrap()
            .set_modified(hour_ago)
            .unwrap();
        let job = Job {
            kind: "apply".into(),
            unit: "tap-apply-1".into(),
            started_at: now_ms(),
            target: Some("0.2.1".into()),
            pid: Some(u32::MAX),
        };
        fs::write(updater.job_path(), serde_json::to_vec(&job).unwrap()).unwrap();
        let seen = updater.job().unwrap();
        assert_eq!(seen["running"], true, "{seen}");
        assert_eq!(seen["exit"], Value::Null);
        assert_eq!(seen["log"], "");
        // 這一次的單元寫了紀錄、做完了：照它的 EXIT。
        fs::write(updater.log_path(), "== now\nTAP-UPDATE-EXIT 0\n").unwrap();
        // 不依賴檔案系統能在 5ms 內反映時間戳；這裡測的是新工作紀錄的歸屬，不是寫入計時。
        fs::File::options()
            .write(true)
            .open(updater.log_path())
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_millis(job.started_at + 1_000))
            .unwrap();
        let seen = updater.job().unwrap();
        assert_eq!(seen["running"], false);
        assert_eq!(seen["exit"], 0);
    }

    /// 啟動時沒有網頁端、之後由命令列補裝：執行中的後端馬上提供，不必等一分鐘一次的備援檢查。
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn a_web_client_installed_later_is_served_without_waiting_for_the_fallback() {
        let work = tempfile::tempdir().unwrap();
        let app = work.path().join("tap-code");
        let release = app.join("releases/pre-0.0.14");
        fs::create_dir_all(&release).unwrap();
        std::os::unix::fs::symlink("releases/pre-0.0.14", app.join("current")).unwrap();
        let current = app.join("current");
        let hosted = crate::app_site::HostedWeb::open(
            &work.path().join("data"),
            None,
            None,
            Some(&current),
            Some(&app),
        );
        assert!(hosted.active().is_none());
        let (stop, shutdown) = tokio::sync::watch::channel(false);
        watch_version(Some(Arc::clone(&hosted)), current, shutdown);
        // 等監視裝好（第一輪檢查做完）再裝網頁端，跟部署腳本一樣先放好檔案、最後才換連結。
        tokio::time::sleep(Duration::from_millis(300)).await;
        let web = app.join("web-client/releases/pre-0.0.16/app-web");
        fs::create_dir_all(&web).unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        fs::write(web.join("index.html"), "<html></html>").unwrap();
        fs::write(web.join("version.json"), r#"{"version":"pre-0.0.16"}"#).unwrap();
        std::os::unix::fs::symlink("releases/pre-0.0.16", app.join("web-client/.current.next"))
            .unwrap();
        fs::rename(
            app.join("web-client/.current.next"),
            app.join("web-client/current"),
        )
        .unwrap();
        let served = tokio::time::timeout(Duration::from_secs(20), async {
            while hosted.active().is_none() {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await;
        assert!(served.is_ok(), "補裝的網頁端沒有馬上提供");
        let _ = stop.send(true);
    }

    #[test]
    fn quoting_keeps_paths_as_one_word() {
        assert_eq!(shell_quote("/srv/tap code"), "'/srv/tap code'");
        assert_eq!(shell_quote("a'b"), "'a'\\''b'");
    }

    #[test]
    fn versions_follow_semver_with_previews_between_releases() {
        let v = |text: &str| Semver::parse(text).unwrap();
        assert!(v("0.2.0") > v("0.1.9"));
        assert!(v("0.10.0") > v("0.9.9"));
        // 預覽版排在上一個正式版之後、下一個正式版之前，越推越新。
        assert!(v("0.2.1-preview.1") > v("0.2.0"));
        assert!(v("0.2.1-preview.1") < v("0.2.1"));
        assert!(v("0.2.1-preview.10") > v("0.2.1-preview.9"));
        assert!(v("0.2.2-preview.1") > v("0.2.1-preview.30"));
        // 數字排在文字前面；欄位多的比較新；v 開頭、+ 之後的不算。
        assert!(v("1.0.0-alpha.1") < v("1.0.0-alpha.beta"));
        assert!(v("1.0.0-alpha") < v("1.0.0-alpha.1"));
        assert_eq!(v("v0.2.0+local"), v("0.2.0"));
        for bad in ["", "1", "1.2", "1.2.3.4", "a.b.c", "1.2.3-", "1.2.3-a..b"] {
            assert_eq!(Semver::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn update_notes_keep_only_sections_newer_than_the_installed_version() {
        let notes = "## 0.1.0-preview.355 · 11月2日\n- 丙\n## 0.1.0-preview.354 · 11月2日\n- 乙\n## 0.1.0-preview.353 · 11月1日\n- 甲";
        // 正在用 .353：只留比它新的 .354、.355。
        let shown = newer_notes(notes, Some("0.1.0-preview.353"));
        assert!(shown.contains("preview.355") && shown.contains("丙"));
        assert!(shown.contains("preview.354") && shown.contains("乙"));
        assert!(
            !shown.contains("preview.353") && !shown.contains("甲"),
            "{shown}"
        );
        // 已经是最新（.355）：没有比它新的，一段都不留。
        assert_eq!(newer_notes(notes, Some("0.1.0-preview.355")), "");
        // 看不出正在用的版本（更早的部署方式）：整份照旧。
        assert_eq!(newer_notes(notes, None), notes);
        // 没有「## 」版本标头的平铺说明（旧的、正式版）：照旧。
        assert_eq!(
            newer_notes("- 一\n- 二", Some("0.1.0-preview.1")),
            "- 一\n- 二"
        );
    }

    #[test]
    fn recent_notes_keeps_installed_and_history_up_to_limit() {
        let notes = "## 0.1.0-preview.355 · 11月2日\n- 丙\n## 0.1.0-preview.354 · 11月2日\n- 乙\n## 0.1.0-preview.353 · 11月1日\n- 甲";
        let full = recent_notes(notes);
        assert_eq!(full, notes);
        let mut many = String::new();
        for i in (1..=40).rev() {
            many.push_str(&format!("## 0.1.0-preview.{i} · 11月1日\n- 項目 {i}\n"));
        }
        let capped = recent_notes(&many);
        assert!(capped.contains("preview.40"));
        assert!(capped.contains("preview.11"));
        assert!(!capped.contains("preview.10"));
    }

    fn asset(id: u64, name: &str) -> Asset {
        Asset {
            id,
            name: name.into(),
            size: id * 100,
            url: format!("https://api.example/assets/{id}"),
            label: None,
            browser_download_url: None,
        }
    }

    /// 原生用戶端的附件：標籤照 release-ios.yml、release-app-macos.yml、release-android.yml 上傳時寫的。
    fn client_asset(id: u64, name: &str, label: Option<&str>) -> Asset {
        Asset {
            label: label.map(String::from),
            browser_download_url: Some(format!("https://github.example/download/{id}/{name}")),
            ..asset(id, name)
        }
    }

    fn gh_release(page: &str, assets: Vec<Asset>) -> GhRelease {
        GhRelease {
            html_url: Some(page.into()),
            assets,
            ..Default::default()
        }
    }

    #[test]
    fn the_build_number_comes_from_the_asset_label() {
        assert_eq!(
            label_build("Tap-Code-ios-unsigned.ipa (build 431)"),
            Some(431)
        );
        assert_eq!(
            label_build("Tap-Code-macos-unsigned.zip (build 7)"),
            Some(7)
        );
        assert_eq!(
            label_build("Tap-Code-android-arm64.apk (build 512)"),
            Some(512)
        );
        assert_eq!(label_build("build: 12"), Some(12));
        // 沒有標籤時 GitHub 回空字串；沒寫建置號、寫壞的、0 都認不出來。
        assert_eq!(label_build(""), None);
        assert_eq!(label_build("Tap-Code-ios-unsigned.ipa"), None);
        assert_eq!(label_build("Tap-Code-ios-unsigned.ipa (build )"), None);
        assert_eq!(label_build("Tap-Code-ios-unsigned.ipa (build 0)"), None);
        assert_eq!(label_build("Tap-Code-ios-unsigned.ipa (build x1)"), None);
        assert_eq!(label_build("Tap-Code-android-arm64.apk"), None);
    }

    #[test]
    fn native_clients_are_offered_only_when_the_label_says_which_build() {
        let preview = gh_release(
            "https://github.example/releases/tag/preview",
            vec![
                client_asset(
                    7,
                    "Tap-Code-ios-unsigned.ipa",
                    Some("Tap-Code-ios-unsigned.ipa (build 431)"),
                ),
                // 更早上傳的附件沒有標籤：認不出是哪一次建的，不提示。
                client_asset(8, "Tap-Code-macos-unsigned.zip", None),
                asset(9, "tap-code-0.2.1-preview.5-release.json"),
            ],
        );
        let stable = gh_release(
            "https://github.example/releases/tag/v0.2.0",
            vec![
                client_asset(
                    3,
                    "Tap-Code-ios-unsigned.ipa",
                    Some("Tap-Code-ios-unsigned.ipa (build 400)"),
                ),
                client_asset(
                    4,
                    "Tap-Code-macos-unsigned.zip",
                    Some("Tap-Code-macos-unsigned.zip (build 398)"),
                ),
            ],
        );
        let clients = client_builds([&preview, &stable]);
        assert_eq!(clients.len(), 2);
        // 每個平台取建置號最大的那一份，下載網址與 Release 頁面跟著它。
        let ios = clients.iter().find(|item| item.platform == "ios").unwrap();
        assert_eq!(ios.build, 431);
        assert_eq!(
            ios.url,
            "https://github.example/download/7/Tap-Code-ios-unsigned.ipa"
        );
        assert_eq!(
            ios.page.as_deref(),
            Some("https://github.example/releases/tag/preview")
        );
        let macos = clients
            .iter()
            .find(|item| item.platform == "macos")
            .unwrap();
        assert_eq!((macos.build, macos.size), (398, 400));
        assert_eq!(
            clients_value(&clients),
            json!({
                "ios": {
                    "build": 431,
                    "name": "Tap-Code-ios-unsigned.ipa",
                    "size": 700,
                    "url": "https://github.example/download/7/Tap-Code-ios-unsigned.ipa",
                    "page": "https://github.example/releases/tag/preview",
                },
                "macos": {
                    "build": 398,
                    "name": "Tap-Code-macos-unsigned.zip",
                    "size": 400,
                    "url": "https://github.example/download/4/Tap-Code-macos-unsigned.zip",
                    "page": "https://github.example/releases/tag/v0.2.0",
                },
            })
        );
        // 附件還沒到的 Release：一項都沒有。
        assert!(client_builds([&gh_release("p", vec![])]).is_empty());
        assert_eq!(clients_value(&[]), json!({}));
    }

    #[test]
    fn the_android_client_comes_from_the_apk_whose_label_says_which_build() {
        let preview = gh_release(
            "https://github.example/releases/tag/preview",
            vec![
                client_asset(
                    5,
                    "Tap-Code-android-arm64.apk",
                    Some("Tap-Code-android-arm64.apk (build 512)"),
                ),
                asset(9, "tap-code-0.2.1-preview.5-release.json"),
            ],
        );
        let stable = gh_release(
            "https://github.example/releases/tag/v0.2.0",
            vec![client_asset(
                6,
                "Tap-Code-android-arm64.apk",
                Some("Tap-Code-android-arm64.apk (build 498)"),
            )],
        );
        // 取得建置號：兩個 Release 都有時取建置號大的那一份，下載網址與 Release 頁面跟著它。
        let clients = client_builds([&preview, &stable]);
        assert_eq!(
            clients,
            vec![ClientBuild {
                platform: "android".into(),
                build: 512,
                name: "Tap-Code-android-arm64.apk".into(),
                size: 500,
                url: "https://github.example/download/5/Tap-Code-android-arm64.apk".into(),
                sha256_url: None,
                sig_url: None,
                api_url: Some("https://api.example/assets/5".into()),
                sha256_api_url: None,
                sig_api_url: None,
                page: Some("https://github.example/releases/tag/preview".into()),
                version: None,
                channel: None,
                client_api_level: None,
                min_core_level: None,
                min_core_version: None,
                meta_asset: None,
            }]
        );
        assert_eq!(
            clients_value(&clients),
            json!({
                "android": {
                    "build": 512,
                    "name": "Tap-Code-android-arm64.apk",
                    "size": 500,
                    "url": "https://github.example/download/5/Tap-Code-android-arm64.apk",
                    "page": "https://github.example/releases/tag/preview",
                },
            })
        );

        // 附件缺少：只有 iOS 版的 Release 裡沒有 Android 這一項；檔名不同的 APK（分 ABI 的、小寫開頭的）也不算。
        let without_apk = gh_release(
            "p",
            vec![
                client_asset(
                    7,
                    "Tap-Code-ios-unsigned.ipa",
                    Some("Tap-Code-ios-unsigned.ipa (build 431)"),
                ),
                client_asset(
                    1,
                    "Tap-Code-android-armeabi-v7a.apk",
                    Some("Tap-Code-android-armeabi-v7a.apk (build 600)"),
                ),
                client_asset(
                    2,
                    "tap-code-android-arm64.apk",
                    Some("tap-code-android-arm64.apk (build 600)"),
                ),
            ],
        );
        let platforms: Vec<String> = client_builds([&without_apk])
            .into_iter()
            .map(|client| client.platform)
            .collect();
        assert_eq!(platforms, ["ios"]);

        // 標籤沒有建置號（沒有標籤、只寫檔名）：認不出是哪一次建的，不提示；別的 Release 上認得出的那一份照樣算。
        let unlabeled = gh_release(
            "p",
            vec![client_asset(3, "Tap-Code-android-arm64.apk", None)],
        );
        let no_number = gh_release(
            "q",
            vec![client_asset(
                4,
                "Tap-Code-android-arm64.apk",
                Some("Tap-Code-android-arm64.apk"),
            )],
        );
        assert!(client_builds([&unlabeled, &no_number]).is_empty());
        let clients = client_builds([&unlabeled, &stable]);
        assert_eq!(
            clients
                .iter()
                .map(|client| client.build)
                .collect::<Vec<_>>(),
            [498]
        );
    }

    #[test]
    fn a_check_saved_by_an_older_backend_still_reads() {
        // 更早的後端寫的 update-check.json：候選版本沒有 clients、附件沒有標籤與下載網址。
        let saved = json!({
            "version": "0.2.1",
            "channel": "stable",
            "notes": "",
            "publishedAt": null,
            "info": {},
            "bundle": {"id": 1, "name": "bundle", "size": 100, "url": "https://api.example/assets/1"},
            "checksum": {"id": 2, "name": "sum", "size": 200, "url": "https://api.example/assets/2"},
        });
        let candidate: Candidate = serde_json::from_value(saved).unwrap();
        assert!(candidate.clients.is_empty());
        assert_eq!(candidate.bundle, asset(1, "bundle"));
    }

    #[test]
    fn the_newest_complete_set_of_assets_wins() {
        let platform = PLATFORM;
        let ext = bundle_ext(platform);
        // 預覽版正在換附件：新的版本資訊傳了、發佈包還沒傳完——照舊用上一組完整的。
        let assets = vec![
            asset(1, "tap-code-0.2.1-preview.4-release.json"),
            asset(2, &format!("tap-code-0.2.1-preview.4-{platform}.{ext}")),
            asset(
                3,
                &format!("tap-code-0.2.1-preview.4-{platform}.{ext}.sha256"),
            ),
            asset(4, "tap-code-0.2.1-preview.5-release.json"),
            asset(5, &format!("tap-code-0.2.1-preview.5-{platform}.{ext}")),
            asset(6, &format!("tap-code-{platform}.{ext}")),
        ];
        let (version, text, meta, bundle, checksum) = pick_for(&assets, PLATFORM).unwrap();
        assert_eq!(version, Semver::parse("0.2.1-preview.4").unwrap());
        assert_eq!(text, "0.2.1-preview.4");
        assert_eq!((meta.id, bundle.id, checksum.id), (1, 2, 3));
        // 別的平台的包不算。
        let other = vec![
            asset(1, "tap-code-0.3.0-release.json"),
            asset(2, "tap-code-0.3.0-freebsd-x64.tar.gz"),
            asset(3, "tap-code-0.3.0-freebsd-x64.tar.gz.sha256"),
        ];
        assert!(pick_for(&other, PLATFORM).is_none());
    }

    #[test]
    fn windows_x64_picks_zip_bundle_and_checksum_and_client_build() {
        let assets = vec![
            asset(1, "tap-code-0.3.0-release.json"),
            asset(2, "tap-code-0.3.0-linux-x64.tar.gz"),
            asset(3, "tap-code-0.3.0-linux-x64.tar.gz.sha256"),
            asset(4, "tap-code-0.3.0-windows-x64.zip"),
            asset(5, "tap-code-0.3.0-windows-x64.zip.sha256"),
            // 較新的預覽版缺 .sha256：仍回傳 0.3.0。
            asset(6, "tap-code-0.3.1-preview.1-release.json"),
            asset(7, "tap-code-0.3.1-preview.1-windows-x64.zip"),
        ];
        let (version, text, meta, bundle, checksum) = pick_for(&assets, "windows-x64").unwrap();
        assert_eq!(version, Semver::parse("0.3.0").unwrap());
        assert_eq!(text, "0.3.0");
        assert_eq!((meta.id, bundle.id, checksum.id), (1, 4, 5));
        // Windows 拒絕 tar.gz 格式（只認 zip）。
        let wrong_ext = vec![
            asset(1, "tap-code-0.3.0-release.json"),
            asset(2, "tap-code-0.3.0-windows-x64.tar.gz"),
            asset(3, "tap-code-0.3.0-windows-x64.tar.gz.sha256"),
        ];
        assert!(pick_for(&wrong_ext, "windows-x64").is_none());

        // Windows 客戶端附件標籤。
        let rel = gh_release(
            "https://github.example/releases/tag/preview",
            vec![client_asset(
                8,
                "Tap-Code-windows-x64-unsigned.zip",
                Some("Tap-Code-windows-x64-unsigned.zip (build 615)"),
            )],
        );
        let clients = client_builds([&rel]);
        assert_eq!(clients.len(), 1);
        assert_eq!(clients[0].platform, "windows");
        assert_eq!(clients[0].build, 615);
        assert_eq!(clients[0].name, "Tap-Code-windows-x64-unsigned.zip");

        #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
        assert_eq!(PLATFORM, "windows-x64");
    }

    #[test]
    fn windows_job_plan_builds_apply_rollback_and_restart_commands() {
        let script =
            Path::new(r"C:\Users\Alice\AppData\Local\tap-code\releases\0.3.0\tap-code.ps1");
        let log = Path::new(r"C:\Users\Alice\AppData\Local\tap-code\data\update.log");
        let pending = Path::new(r"C:\Users\Alice\AppData\Local\tap-code\pending\0.3.1");

        let apply =
            plan_windows_job(script, "tap-code", log, "apply", Some(pending), None).unwrap();
        assert_eq!(apply.program, "powershell.exe");
        assert_eq!(
            apply.args,
            vec![
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                r"C:\Users\Alice\AppData\Local\tap-code\releases\0.3.0\tap-code.ps1",
                "--name",
                "tap-code",
                "--log",
                r"C:\Users\Alice\AppData\Local\tap-code\data\update.log",
                "--delay",
                "1",
                "apply",
                r"C:\Users\Alice\AppData\Local\tap-code\pending\0.3.1",
            ]
        );

        // 兩個都下載好：先換執行內核再換網頁版；只有網頁版時是 apply --web。
        let web = Path::new(r"C:\Users\Alice\AppData\Local\tap-code\pending\web-pre-0.1.4");
        let both =
            plan_windows_job(script, "tap-code", log, "apply", Some(pending), Some(web)).unwrap();
        assert_eq!(
            both.args[11..],
            [
                "apply",
                r"C:\Users\Alice\AppData\Local\tap-code\pending\0.3.1",
                "--web",
                r"C:\Users\Alice\AppData\Local\tap-code\pending\web-pre-0.1.4",
            ]
        );
        let only_web = plan_windows_job(script, "tap-code", log, "apply", None, Some(web)).unwrap();
        assert_eq!(
            only_web.args[11..],
            [
                "apply",
                "--web",
                r"C:\Users\Alice\AppData\Local\tap-code\pending\web-pre-0.1.4",
            ]
        );

        let rollback = plan_windows_job(script, "my-inst", log, "rollback", None, None).unwrap();
        assert_eq!(rollback.program, "powershell.exe");
        assert_eq!(rollback.args.last().map(String::as_str), Some("rollback"));
        assert!(rollback.args.contains(&"my-inst".to_string()));

        let restart = plan_windows_job(script, "tap-code", log, "restart", None, None).unwrap();
        assert_eq!(restart.args.last().map(String::as_str), Some("restart"));

        // 含空白的路徑直接當成獨立 argv 元素傳遞，不經外層殼層拼接。
        let spaced_script = Path::new(r"C:\Users\Alice Smith\AppData\Local\tap-code\tap-code.ps1");
        let spaced =
            plan_windows_job(spaced_script, "tap-code", log, "restart", None, None).unwrap();
        assert_eq!(spaced.args[4], spaced_script.to_string_lossy());

        // 缺少參數或不支援的動作會回傳明確錯誤。
        assert!(plan_windows_job(script, "tap-code", log, "apply", None, None).is_err());
        assert!(plan_windows_job(script, "", log, "restart", None, None).is_err());
        assert!(plan_windows_job(script, "tap-code", log, "unknown", None, None).is_err());
    }

    #[test]
    fn layout_of_supports_current_pointer_file_fallback_and_previous_restart_check() {
        let root = tempfile::tempdir().unwrap();
        let app = root.path().join("tap-code");
        let r1 = app.join("releases/20261218T010000Z-0.3.0");
        let r2 = app.join("releases/20261218T020000Z-0.3.1");
        let r3 = app.join("releases/20261218T030000Z-0.3.2");
        for (dir, ver, server_tree) in [
            (&r1, "0.3.0", "tree-a"),
            (&r2, "0.3.1", "tree-b"),
            (&r3, "0.3.2", "tree-b"),
        ] {
            fs::create_dir_all(dir.join("app-web")).unwrap();
            fs::write(dir.join("app-web/index.html"), "<html>").unwrap();
            fs::write(dir.join(SERVER_BIN), format!("bin-{server_tree}")).unwrap();
            fs::write(dir.join(DEPLOY_SCRIPT), "script").unwrap();
            fs::write(
                dir.join("release.json"),
                format!("{{\"version\":\"{ver}\",\"serverTree\":\"{server_tree}\"}}\n"),
            )
            .unwrap();
        }
        // 沒有 current.txt 時，直接傳 releases/<id> 仍應被拒。
        assert!(layout_of(&r3).is_err());
        // 寫入 current.txt 後，可辨識部署、部署腳本、上一版與是否需重啟。
        fs::write(app.join("current.txt"), "20261218T030000Z-0.3.2\r\n").unwrap();
        let layout = layout_of(&r3).unwrap();
        assert_eq!(layout.name, "tap-code");
        assert_eq!(layout.current, "20261218T030000Z-0.3.2");
        assert_eq!(layout.script(), Some(r3.join(DEPLOY_SCRIPT)));
        // r3 -> r2 的 serverTree 相同（tree-b），回退不重啟。
        assert_eq!(layout.previous().as_deref(), Some("20261218T020000Z-0.3.1"));
        assert!(!layout.restarts_for("20261218T020000Z-0.3.1"));
        // 切到 r2 後，上一版為 r1（serverTree 不同），回退需重啟。
        fs::write(app.join("current.txt"), "20261218T020000Z-0.3.1\r\n").unwrap();
        let layout2 = layout_of(&r2).unwrap();
        assert_eq!(
            layout2.previous().as_deref(),
            Some("20261218T010000Z-0.3.0")
        );
        assert!(layout2.restarts_for("20261218T010000Z-0.3.0"));
        // 含路徑穿越的指標檔拒絕。
        fs::write(app.join("current.txt"), "../20261218T030000Z-0.3.2\n").unwrap();
        assert!(layout_of(&r3).is_err());
    }

    fn info(version: Option<&str>, server_tree: Option<&str>) -> ReleaseInfo {
        ReleaseInfo {
            version: version.map(String::from),
            server_tree: server_tree.map(String::from),
            ..ReleaseInfo::default()
        }
    }

    fn candidate(version: &str, server_tree: Option<&str>) -> Candidate {
        Candidate {
            version: version.into(),
            channel: "stable".into(),
            notes: String::new(),
            app_notes: String::new(),
            published_at: None,
            info: info(Some(version), server_tree),
            bundle: asset(1, "bundle"),
            checksum: asset(2, "sum"),
            clients: Vec::new(),
            compatible_clients: Vec::new(),
            web: None,
            repo: None,
            by_redirect: false,
        }
    }

    fn web_release(version: &str, min_core: Option<&str>) -> releases::WebRelease {
        releases::WebRelease {
            version: version.into(),
            page: Some(format!(
                "https://github.example/o/r/releases/tag/app-{version}"
            )),
            bundle: asset(5, &format!("Tap-Code-{version}-web.tar.gz")),
            checksum: asset(6, &format!("Tap-Code-{version}-web.tar.gz.sha256")),
            meta: asset(7, &format!("Tap-Code-{version}-release.json")),
            min_core: min_core.map(String::from),
            min_core_level: None,
            min_core_version: None,
            build: Some("815".into()),
        }
    }

    fn serving(core: &str, web: &str) -> ReleaseInfo {
        ReleaseInfo {
            web_version: Some(web.into()),
            ..info(Some(core), Some("s1"))
        }
    }

    #[test]
    fn a_newer_web_client_is_fetched_unless_even_the_new_core_is_too_old() {
        let installed = serving("pre-0.0.5", "pre-0.1.3");
        // 只有網頁版有新的，執行內核夠新：只下載網頁版。
        let mut latest = candidate("pre-0.0.5", Some("s1"));
        latest.web = Some(web_release("pre-0.1.5", Some("pre-0.0.5")));
        assert!(!newer(&latest, &installed));
        assert!(
            matches!(web_step(&latest, &installed), WebStep::Fetch(web) if web.version == "pre-0.1.5")
        );
        let value = web_value(&latest, &installed).unwrap();
        assert_eq!(value["version"], "pre-0.1.5");
        assert_eq!(value["minCore"], "pre-0.0.5");
        assert_eq!(value["newer"], true);
        assert_eq!(value["blocked"], false);
        // 要的執行內核比正在用的新，也沒有新的執行內核：擋住，摘要說要先更新執行內核。
        latest.web = Some(web_release("pre-0.1.6", Some("pre-0.0.9")));
        assert_eq!(
            web_step(&latest, &installed),
            WebStep::Blocked("pre-0.0.9".into())
        );
        assert_eq!(web_value(&latest, &installed).unwrap()["blocked"], true);
        // 執行內核也有新版、而且夠新：兩個一起下載（先換執行內核再換網頁版），不算擋住。
        let mut both = candidate("pre-0.0.9", Some("s2"));
        both.info.web_version = Some("pre-0.1.4".into());
        both.web = Some(web_release("pre-0.1.6", Some("pre-0.0.9")));
        assert!(matches!(web_step(&both, &installed), WebStep::Fetch(_)));
        assert_eq!(web_value(&both, &installed).unwrap()["blocked"], false);
        // 新的執行內核還是不夠新：擋住。
        let mut short = candidate("pre-0.0.8", Some("s2"));
        short.web = Some(web_release("pre-0.1.6", Some("pre-0.0.9")));
        assert!(matches!(web_step(&short, &installed), WebStep::Blocked(_)));
        // 執行內核的包已經帶著這一版網頁版：不必另外下載。
        both.info.web_version = Some("pre-0.1.6".into());
        assert_eq!(web_step(&both, &installed), WebStep::Nothing);
        assert_eq!(web_value(&both, &installed).unwrap()["newer"], true);
        // 已經是這一版、或正在提供的比較新：不下載。
        latest.web = Some(web_release("pre-0.1.3", Some("pre-0.0.5")));
        assert_eq!(web_step(&latest, &installed), WebStep::Nothing);
        assert_eq!(web_value(&latest, &installed).unwrap()["newer"], false);
        // 更早的後端記下的檢查結果沒有 minCore：下載時讀版本資訊再比。
        latest.web = Some(web_release("pre-0.1.5", None));
        assert!(matches!(web_step(&latest, &installed), WebStep::Fetch(_)));
    }

    #[test]
    fn before_the_switch_nothing_changes_and_the_bridge_takes_both_at_once() {
        // 切換之前：只有舊格式，沒有網頁版的新版，摘要的 webClient 是空的。
        let installed = serving("0.1.0-preview.530", "812");
        let legacy = candidate("0.1.0-preview.531", Some("s1"));
        assert_eq!(web_step(&legacy, &installed), WebStep::Nothing);
        assert!(web_value(&legacy, &installed).is_none());
        // 切換之後的橋接版（舊格式的執行內核、整數的網頁版建置號）：新格式的網頁版要新格式的執行內核，跟執行內核一起換。
        let mut first = candidate("pre-0.0.1", Some("s2"));
        first.info.web_version = Some("pre-0.0.1".into());
        first.web = Some(web_release("pre-0.0.2", Some("pre-0.0.1")));
        assert!(matches!(web_step(&first, &installed), WebStep::Fetch(_)));
        // 執行內核沒有新版時，橋接版的執行內核一律不夠新。
        let mut alone = candidate("0.1.0-preview.530", Some("s1"));
        alone.web = Some(web_release("pre-0.0.2", Some("pre-0.0.1")));
        assert!(matches!(web_step(&alone, &installed), WebStep::Blocked(_)));
    }

    #[test]
    fn a_downloaded_web_client_is_ready_while_it_is_newer_and_the_core_can_serve_it() {
        let data = tempfile::tempdir().unwrap();
        let updater = Updater::open(data.path());
        let dir = data.path().join("pending/web-pre-0.1.5");
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("web-release.json"),
            r#"{"version":"pre-0.1.5","build":815,"minCore":"pre-0.0.5"}"#,
        )
        .unwrap();
        let record = Downloaded {
            version: "pre-0.1.5".into(),
            at: 1,
            dir: None,
            error: None,
            web: Some(WebDownloaded {
                version: "pre-0.1.5".into(),
                dir: dir.clone(),
            }),
            channel: None,
            channel_switch: false,
        };
        let bytes = serde_json::to_vec(&record).unwrap();
        // 更早的後端照 version、dir 讀：dir 是空的，當成沒有下載好的執行內核。
        let old: Value = serde_json::from_slice(&bytes).unwrap();
        assert!(old["dir"].is_null());
        fs::write(updater.download_path(), bytes).unwrap();
        let installed = serving("pre-0.0.5", "pre-0.1.3");
        let status = updater.download_status(&installed);
        assert_eq!(status["state"], "ready");
        assert_eq!(status["version"], "pre-0.1.5");
        assert_eq!(status["web"], "pre-0.1.5");
        // 只換網頁版：不重啟（頁面上是「刷新页面以应用」）。
        assert_eq!(status["restart"], false);
        let ready = updater.ready(&installed).unwrap();
        assert!(ready.core.is_none());
        assert_eq!(ready.web.map(|(_, path)| path), Some(dir.clone()));
        // 執行內核不夠新（例如回到了上一版）：不算下載好的。
        assert!(updater.ready(&serving("pre-0.0.4", "pre-0.1.3")).is_none());
        assert_eq!(
            updater.download_status(&serving("pre-0.0.4", "pre-0.1.3"))["state"],
            "idle"
        );
        // 已經換上了：不再提示。
        assert!(updater.ready(&serving("pre-0.0.5", "pre-0.1.5")).is_none());
    }

    #[test]
    fn the_apply_command_takes_the_core_then_the_web_client() {
        let script = Path::new("/app/pending/pre-0.0.6/tap-code");
        let core = Path::new("/app/pending/pre-0.0.6");
        let web = Path::new("/app/pending/web-pre-0.1.6");
        // 只有執行內核：跟以前一樣。
        assert_eq!(
            apply_command(script, "tap-code", Some(core), None),
            "bash '/app/pending/pre-0.0.6/tap-code' --name 'tap-code' apply '/app/pending/pre-0.0.6'\necho TAP-UPDATE-EXIT $?"
        );
        assert_eq!(
            apply_command(script, "tap-code", Some(core), Some(web)),
            "bash '/app/pending/pre-0.0.6/tap-code' --name 'tap-code' apply '/app/pending/pre-0.0.6' --web '/app/pending/web-pre-0.1.6'\necho TAP-UPDATE-EXIT $?"
        );
        let current = Path::new("/app/releases/r1/tap-code");
        assert_eq!(
            apply_command(current, "tap-code", None, Some(web)),
            "bash '/app/releases/r1/tap-code' --name 'tap-code' apply --web '/app/pending/web-pre-0.1.6'\necho TAP-UPDATE-EXIT $?"
        );
    }

    #[test]
    fn only_a_newer_version_is_offered_and_an_unchanged_backend_needs_no_restart() {
        let installed = info(Some("0.2.0"), Some("aaa"));
        assert!(newer(&candidate("0.2.1", Some("aaa")), &installed));
        assert!(!newer(&candidate("0.2.0", Some("aaa")), &installed));
        assert!(!newer(&candidate("0.1.9", Some("aaa")), &installed));
        // 更早的部署方式看不出版本：有就算新。
        assert!(newer(
            &candidate("0.1.0-preview.3", None),
            &info(None, None)
        ));
        // 後端的內容一樣：只換前端；不一樣或看不出來：要重啟。
        assert!(!restart_to(&installed, &info(Some("0.2.1"), Some("aaa"))));
        assert!(restart_to(&installed, &info(Some("0.2.1"), Some("bbb"))));
        assert!(restart_to(
            &info(None, None),
            &info(Some("0.2.1"), Some("aaa"))
        ));
    }

    #[test]
    fn new_versions_are_offered_over_old_ones_but_never_the_other_way() {
        // 橋接版（舊格式）：舊格式照 semver，新格式一律算新。
        let bridge = info(Some("0.1.0-preview.530"), Some("aaa"));
        assert!(newer(&candidate("pre-0.0.1", Some("aaa")), &bridge));
        assert!(newer(&candidate("0.1.0-preview.531", Some("aaa")), &bridge));
        assert!(!newer(
            &candidate("0.1.0-preview.530", Some("aaa")),
            &bridge
        ));
        // 已裝新格式：舊格式一律不取；新格式照排序。
        let installed = info(Some("pre-0.0.2"), Some("aaa"));
        assert!(!newer(
            &candidate("0.1.0-preview.999", Some("aaa")),
            &installed
        ));
        assert!(!newer(&candidate("pre-0.0.2", Some("aaa")), &installed));
        assert!(newer(&candidate("pre-0.0.3", Some("aaa")), &installed));
        assert!(newer(&candidate("0.1", Some("aaa")), &installed));
        // 本機建置跟同一個 cc 的預覽版算同一版。
        assert!(!newer(
            &candidate("pre-0.0.2", Some("aaa")),
            &info(Some("pre-0.0.2-local.1"), None)
        ));
    }

    #[test]
    fn update_notes_of_the_new_format_are_cut_at_the_installed_version() {
        let notes = "## pre-0.0.3 · 12月20日\n- 丙\n## pre-0.0.2 · 12月19日\n- 乙\n## pre-0.0.1 · 12月18日\n- 甲";
        let shown = newer_notes(notes, Some("pre-0.0.1"));
        assert!(shown.contains("pre-0.0.3") && shown.contains("pre-0.0.2"));
        assert!(!shown.contains("甲"), "{shown}");
        // 從橋接版換過來：新格式的每一段都比舊格式新。
        assert_eq!(newer_notes(notes, Some("0.1.0-preview.530")), notes);
        // 含 GitHub Release「### 下载哪个」與「### 更新记录 / Changelog」時，只保留更新記錄本身。
        let body = "### 下载哪个\n\n| 平台 | 文件 |\n|---|---|\n| Linux | foo.tar.gz |\n\n### 更新记录 / Changelog\n\n## pre-0.0.5 · 12月19日\n- 中文条目\n  English item\n";
        let recent = recent_notes(body);
        assert!(recent.starts_with("## pre-0.0.5"));
        assert!(!recent.contains("下载哪个") && recent.contains("\n  English item"));
        let newer = newer_notes(body, Some("pre-0.0.4"));
        assert_eq!(newer, recent);
        assert_eq!(newer_notes(body, Some("pre-0.0.5")), "");
    }

    #[test]
    fn a_used_up_quota_is_told_apart_from_a_denied_request() {
        use reqwest::header::{HeaderMap, HeaderValue};
        let header = |name: &'static str, value: &'static str| {
            let mut headers = HeaderMap::new();
            headers.insert(name, HeaderValue::from_static(value));
            headers
        };
        let forbidden = reqwest::StatusCode::FORBIDDEN;
        assert!(rate_limited(
            forbidden,
            &header("x-ratelimit-remaining", "0")
        ));
        assert!(rate_limited(forbidden, &header("retry-after", "60")));
        assert!(rate_limited(
            reqwest::StatusCode::UNAUTHORIZED,
            &header("x-ratelimit-remaining", "0")
        ));
        assert!(rate_limited(
            reqwest::StatusCode::TOO_MANY_REQUESTS,
            &HeaderMap::new()
        ));
        // 還有次數的 403（私有倉沒登入）、別的錯誤：不是配額用完。
        assert!(!rate_limited(
            forbidden,
            &header("x-ratelimit-remaining", "12")
        ));
        assert!(!rate_limited(forbidden, &HeaderMap::new()));
        assert!(!rate_limited(
            reqwest::StatusCode::INTERNAL_SERVER_ERROR,
            &header("x-ratelimit-remaining", "0")
        ));
    }

    #[test]
    fn a_version_found_by_the_redirect_keeps_the_clients_of_the_last_check() {
        let client = ClientBuild {
            platform: "ios".into(),
            build: 770,
            name: "Tap-Code-0.1-ios-unsigned.ipa".into(),
            size: 1,
            url: "https://github.example/Tap-Code-0.1-ios-unsigned.ipa".into(),
            sha256_url: None,
            sig_url: None,
            api_url: None,
            sha256_api_url: None,
            sig_api_url: None,
            page: None,
            version: Some("0.1".into()),
            channel: None,
            client_api_level: None,
            min_core_level: None,
            min_core_version: None,
            meta_asset: None,
        };
        let previous = Checked {
            at: 1,
            channel: "stable".into(),
            repo: None,
            latest: Some(Candidate {
                clients: vec![client.clone()],
                ..candidate("0.1", None)
            }),
            error: None,
            ..Default::default()
        };
        let redirected = || Candidate {
            by_redirect: true,
            ..candidate("0.1", None)
        };
        assert_eq!(
            keep_clients(redirected(), Some(&previous)).clients,
            vec![client]
        );
        // 照清單找到的：用這一次的；沒有上一次：沒有。
        assert!(keep_clients(candidate("0.1", None), Some(&previous))
            .clients
            .is_empty());
        assert!(keep_clients(redirected(), None).clients.is_empty());
        // 記下的檢查結果不寫這一項（讀回來就是照清單找到的）。
        let saved = serde_json::to_value(redirected()).unwrap();
        assert!(saved.get("byRedirect").is_none(), "{saved}");
        assert!(saved.get("web").is_none(), "{saved}");
    }

    #[test]
    fn only_new_clients_carry_their_version() {
        let mut client = ClientBuild {
            platform: "ios".into(),
            build: 770,
            name: "Tap-Code-pre-0.1.3-ios-unsigned.ipa".into(),
            size: 1,
            url: "https://github.example/ipa".into(),
            sha256_url: Some("https://github.example/ipa.sha256".into()),
            sig_url: None,
            api_url: Some("https://api.example/assets/10".into()),
            sha256_api_url: Some("https://api.example/assets/11".into()),
            sig_api_url: Some("https://api.example/assets/12".into()),
            page: None,
            version: Some("pre-0.1.3".into()),
            channel: None,
            client_api_level: None,
            min_core_level: None,
            min_core_version: None,
            meta_asset: None,
        };
        let with_sha = clients_value(std::slice::from_ref(&client));
        assert_eq!(with_sha["ios"]["version"], "pre-0.1.3");
        assert_eq!(
            with_sha["ios"]["sha256Url"],
            "https://github.example/ipa.sha256"
        );
        assert!(with_sha["ios"].get("sigUrl").is_none(), "{with_sha}");
        // 內部 API 位址僅留在本機快取，不寫進 `/system/update/summary`。
        for secret_field in ["apiUrl", "sha256ApiUrl", "sigApiUrl"] {
            assert!(with_sha["ios"].get(secret_field).is_none(), "{with_sha}");
        }
        // 有 .sig 時才帶出 sigUrl。
        client.sig_url = Some("https://github.example/ipa.sig".into());
        let with_sig = clients_value(std::slice::from_ref(&client));
        assert_eq!(with_sig["ios"]["sigUrl"], "https://github.example/ipa.sig");
        // 固定檔名的舊附件（無 sha256Url、sigUrl、version）：照舊只有五項，舊的 App 看到的跟以前一樣。
        client.version = None;
        client.sha256_url = None;
        client.sig_url = None;
        let value = clients_value(&[client]);
        assert!(value["ios"].get("version").is_none(), "{value}");
        assert!(value["ios"].get("sha256Url").is_none(), "{value}");
        assert!(value["ios"].get("sigUrl").is_none(), "{value}");
        assert_eq!(value["ios"].as_object().unwrap().len(), 5);
    }

    #[test]
    fn the_app_shows_only_its_own_version() {
        let plist = |version: &str, tree: &str| {
            format!(
                "<dict>\n  <key>CFBundleShortVersionString</key>\n  <string>{version}</string>\n  \
                 <key>TapCodeAppTree</key>\n  <string>{tree}</string>\n</dict>"
            )
        };
        let installed = ReleaseInfo {
            app_version: Some("9".into()),
            app_tree: Some("app1".into()),
            ..Default::default()
        };
        // 新組的 App 記著自己的版本號。
        assert_eq!(
            app_value(&plist("10", "app2"), &installed),
            json!({ "version": "10", "tree": "app2" })
        );
        // 更早組的 App 記的是當時整份的版本號：內容跟正在用的那一版一樣時用它記的 App 版本，不一樣時寫不出來。
        assert_eq!(
            app_value(&plist("0.1.0-preview.486", "app1"), &installed),
            json!({ "version": "9", "tree": "app1" })
        );
        assert_eq!(
            app_value(&plist("0.1.0-preview.486", "app0"), &installed),
            json!({ "version": null, "tree": "app0" })
        );
        assert!(part_version("198") && !part_version("0.2.0") && !part_version(""));
    }

    #[test]
    fn each_part_of_a_release_says_whether_it_changed() {
        assert!(!changed(&Some("t1".into()), &Some("t1".into())));
        assert!(changed(&Some("t1".into()), &Some("t2".into())));
        // 看不出來（更早的版本沒記指紋）：算有改。
        assert!(changed(&None, &Some("t2".into())));
        assert_eq!(
            parsers_value("claude:4,codex:5"),
            json!([{ "id": "claude", "version": 4 }, { "id": "codex", "version": 5 }])
        );
        assert_eq!(parsers_value(""), json!([]));
    }

    #[test]
    fn a_changed_app_that_runs_the_service_needs_a_restart() {
        let installed = info(Some("0.2.0"), Some("aaa"));
        let with_app = |tree: &str| ReleaseInfo {
            app_tree: Some(tree.into()),
            ..info(Some("0.2.1"), Some("aaa"))
        };
        // 後端一樣、App 也一樣：只換前端。
        assert!(!restart_with_app(
            &installed,
            &with_app("app1"),
            Some("app1")
        ));
        // App 不一樣：換掉 App、重新註冊服務，要重啟。
        assert!(restart_with_app(
            &installed,
            &with_app("app2"),
            Some("app1")
        ));
        // 更早建的 App 沒記指紋（空字串）：跟任何一版都不同。
        assert!(restart_with_app(&installed, &with_app("app1"), Some("")));
        // 服務不是 App 代管的（Linux、部署腳本的 LaunchAgent），或那一版沒記 App：照後端判斷。
        assert!(!restart_with_app(&installed, &with_app("app2"), None));
        assert!(!restart_with_app(
            &installed,
            &info(Some("0.2.1"), Some("aaa")),
            Some("app1")
        ));
    }

    #[test]
    fn an_update_that_migrates_first_always_restarts_and_does_not_replace_the_app() {
        let installed = info(Some("0.2.0"), Some("aaa"));
        let with_app = |tree: &str| ReleaseInfo {
            app_tree: Some(tree.into()),
            ..info(Some("0.2.1"), Some("aaa"))
        };
        // 只換前端：不遷移時不重啟；還由舊 App 代管、要先遷移時重啟一次（遷移換掉服務的註冊）。
        assert!(!update_restarts(
            &installed,
            &with_app("app1"),
            Some("app1"),
            false
        ));
        assert!(update_restarts(
            &installed,
            &with_app("app1"),
            Some("app1"),
            true
        ));
        // App 的材料不同：不遷移時換掉 App；要先遷移時不換（遷移後 App 移到废纸篓），照樣重啟。
        assert!(app_changes_on_update(
            Some("app1"),
            &with_app("app2"),
            false
        ));
        assert!(!app_changes_on_update(
            Some("app1"),
            &with_app("app2"),
            true
        ));
        assert!(update_restarts(
            &installed,
            &with_app("app2"),
            Some("app1"),
            true
        ));
        // 後端有改：照舊重啟。
        assert!(update_restarts(
            &installed,
            &info(Some("0.2.1"), Some("bbb")),
            None,
            false
        ));
    }

    #[test]
    fn reads_the_app_tree_from_the_info_plist() {
        let plist = "<dict>\n  <key>TapCodeInstance</key>\n  <string>tap-code</string>\n  <key>TapCodeAppTree</key>\n  <string>ec1baa471ede</string>\n</dict>";
        assert_eq!(
            plist_string(plist, "TapCodeAppTree").as_deref(),
            Some("ec1baa471ede")
        );
        assert_eq!(
            plist_string(plist, "TapCodeInstance").as_deref(),
            Some("tap-code")
        );
        assert_eq!(plist_string(plist, "Missing"), None);
    }

    #[test]
    fn the_channel_follows_the_choice_then_the_installed_release() {
        let data = tempfile::tempdir().unwrap();
        let stable = ReleaseInfo {
            version: Some("0.2.0".into()),
            channel: Some("stable".into()),
            ..ReleaseInfo::default()
        };
        assert_eq!(channel_of(data.path(), &stable), Channel::Stable);
        // 更早的部署方式（main 的每個提交一版，沒有版本號）：預覽版。
        assert_eq!(
            channel_of(data.path(), &ReleaseInfo::default()),
            Channel::Preview
        );
        // 本機建的：正式版。
        let local = ReleaseInfo {
            version: Some("0.2.1-preview.3".into()),
            channel: Some("local".into()),
            ..ReleaseInfo::default()
        };
        assert_eq!(channel_of(data.path(), &local), Channel::Stable);
        // 選過就照選的。
        fs::write(data.path().join("update-channel"), "preview\n").unwrap();
        assert_eq!(channel_of(data.path(), &stable), Channel::Preview);
        fs::write(data.path().join("update-channel"), "nightly\n").unwrap();
        assert_eq!(channel_of(data.path(), &stable), Channel::Stable);
    }

    #[test]
    fn release_info_reads_new_and_legacy_files() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("release.json"),
            "{\n  \"id\": \"20261020T095230Z-1848023\",\n  \"kind\": \"web\",\n  \"backend\": \"abc\",\n  \"web\": \"def\",\n  \"branch\": \"main\",\n  \"dirty\": false\n}\n",
        )
        .unwrap();
        let legacy = read_info(dir.path());
        assert_eq!(legacy.version, None);
        assert_eq!(legacy.backend.as_deref(), Some("abc"));
        assert_eq!(legacy.web.as_deref(), Some("def"));
        fs::write(
            dir.path().join("release.json"),
            "{\n  \"version\": \"0.2.1\",\n  \"channel\": \"stable\",\n  \"webVersion\": \"0.2.1\",\n  \"serverVersion\": \"0.1.3\",\n  \"serverTree\": \"5721281223f3\"\n}\n",
        )
        .unwrap();
        let new = read_info(dir.path());
        assert_eq!(new.version.as_deref(), Some("0.2.1"));
        assert_eq!(new.server_version.as_deref(), Some("0.1.3"));
        assert_eq!(new.server_tree.as_deref(), Some("5721281223f3"));
    }

    #[test]
    fn a_development_build_cannot_update_itself() {
        let data = tempfile::tempdir().unwrap();
        let updater = Updater::open(data.path());
        // 測試沒有部署好的前端（不是部署腳本裝的）。
        assert!(updater.layout().is_err());
        assert!(updater.start_apply().is_err());
        assert!(updater.start_rollback().is_err());
        assert!(updater.start_restart().is_err());
        assert_eq!(updater.status()["available"], false);
        assert_eq!(updater.status()["canRestart"], false);
        // 會話欄底部也不提醒。
        assert_eq!(updater.summary()["available"], false);
    }

    /// 一份發佈版本：後端檔（`binary` 給了就跟那份共用同一個檔，像只換前端的版本）、前端與 release.json。
    // 只給跟著目前版本連結的測試用（只在 Unix）。
    #[cfg(unix)]
    fn release(app: &Path, id: &str, fields: &str, binary: Option<&str>, web: bool) {
        let dir = app.join("releases").join(id);
        fs::create_dir_all(&dir).unwrap();
        match binary {
            Some(shared) => fs::hard_link(
                app.join("releases").join(shared).join("tap-code-server"),
                dir.join("tap-code-server"),
            )
            .unwrap(),
            None => fs::write(dir.join("tap-code-server"), id).unwrap(),
        }
        if web {
            fs::create_dir_all(dir.join("web")).unwrap();
            fs::write(dir.join("web/index.html"), "").unwrap();
        }
        fs::write(
            dir.join("release.json"),
            format!("{{\n  \"id\": \"{id}\"{fields}\n}}\n"),
        )
        .unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn the_layout_follows_the_current_link() {
        let root = tempfile::tempdir().unwrap();
        let app = root.path().join("tap-code");
        let legacy = ",\n  \"backend\": \"aaa\"";
        release(&app, "20261019T000000Z-1", legacy, None, false);
        // 缺少 release.json 的版本不算完整（純內核版本不要求 web/ 或 app-web/，但必須有執行檔與 release.json）。
        fs::remove_file(app.join("releases/20261019T000000Z-1/release.json")).unwrap();
        release(&app, "20261020T000000Z-2", legacy, None, true);
        release(
            &app,
            "20261021T000000Z-3",
            legacy,
            Some("20261020T000000Z-2"),
            true,
        ); // 只換前端
        release(
            &app,
            "20261022T000000Z-4",
            ",\n  \"backend\": \"bbb\"",
            None,
            true,
        );
        // 新的部署方式：後端的內容指紋。
        release(
            &app,
            "20261023T000000Z-0.2.0",
            ",\n  \"version\": \"0.2.0\",\n  \"serverTree\": \"t1\"",
            None,
            true,
        );
        release(
            &app,
            "20261024T000000Z-0.2.1",
            ",\n  \"version\": \"0.2.1\",\n  \"serverTree\": \"t1\"",
            None,
            true,
        );
        fs::write(app.join("releases/20261024T000000Z-0.2.1/tap-code"), "").unwrap();
        fs::create_dir_all(app.join("releases/.20261025T000000Z-5/web")).unwrap(); // 還在暫存
        let point = |id: &str| {
            let _ = fs::remove_file(app.join("current"));
            std::os::unix::fs::symlink(format!("releases/{id}"), app.join("current")).unwrap();
        };
        let current = app.join("current");

        point("20261024T000000Z-0.2.1");
        let layout = layout_of(&current).unwrap();
        assert_eq!(layout.name, "tap-code");
        assert_eq!(layout.current, "20261024T000000Z-0.2.1");
        assert_eq!(layout.previous().as_deref(), Some("20261023T000000Z-0.2.0"));
        // 後端檔不同、內容指紋一樣：換回去不必重啟。
        assert!(!layout.restarts_for("20261023T000000Z-0.2.0"));
        // 更早的版本沒有指紋：要重啟。
        assert!(layout.restarts_for("20261022T000000Z-4"));
        // 那一版帶著 Tap-Code.app（macos/）、跟代管服務的 App 不同：要重啟（換回那一版的 App）。沒帶 App 材料、
        // 或服務不是 App 代管的：照後端判斷。
        let back = app.join("releases/20261023T000000Z-0.2.0");
        fs::write(
            back.join("release.json"),
            "{\n  \"version\": \"0.2.0\",\n  \"serverTree\": \"t1\",\n  \"appTree\": \"app0\"\n}\n",
        )
        .unwrap();
        assert!(!layout.restarts_with_app("20261023T000000Z-0.2.0", Some("app1")));
        fs::create_dir_all(back.join("macos")).unwrap();
        fs::write(back.join("macos/Tap-Code"), "").unwrap();
        assert!(layout.restarts_with_app("20261023T000000Z-0.2.0", Some("app1")));
        // 頁面照這兩項寫原因：換的是 App，後端一樣。
        assert!(layout.app_changes_to("20261023T000000Z-0.2.0", Some("app1")));
        assert!(!layout.server_changes_to("20261023T000000Z-0.2.0"));
        assert!(!layout.restarts_with_app("20261023T000000Z-0.2.0", Some("app0")));
        assert!(!layout.restarts_with_app("20261023T000000Z-0.2.0", None));
        assert_eq!(
            layout.script(),
            Some(app.join("releases/20261024T000000Z-0.2.1/tap-code"))
        );

        point("20261022T000000Z-4");
        let layout = layout_of(&current).unwrap();
        assert_eq!(layout.previous().as_deref(), Some("20261021T000000Z-3"));
        // 後端不同：換回去要重啟。
        assert!(layout.restarts_for("20261021T000000Z-3"));
        // 正在用的沒帶部署腳本：用最新一份帶了的。
        assert_eq!(
            layout.script(),
            Some(app.join("releases/20261024T000000Z-0.2.1/tap-code"))
        );

        // 只換前端的版本跟前一份共用後端：換回去不必重啟；再往前沒有完整的版本了。
        point("20261021T000000Z-3");
        let layout = layout_of(&current).unwrap();
        assert_eq!(layout.previous().as_deref(), Some("20261020T000000Z-2"));
        assert!(!layout.restarts_for("20261020T000000Z-2"));
        point("20261020T000000Z-2");
        assert_eq!(layout_of(&current).unwrap().previous(), None);

        // 不是部署腳本的版面：不能從這裡更新。
        assert!(layout_of(&app.join("releases/20261020T000000Z-2")).is_err());
        point("20261019T000000Z-1");
        assert!(layout_of(&current).is_err());

        // 只帶 Flutter 網頁版（沒有 web/）的發佈版本也是完整的：能從它更新、能回到它。
        release(
            &app,
            "20261026T000000Z-0.2.2",
            ",\n  \"version\": \"0.2.2\",\n  \"serverTree\": \"t1\"",
            None,
            false,
        );
        let flutter = app.join("releases/20261026T000000Z-0.2.2");
        fs::create_dir_all(flutter.join("app-web")).unwrap();
        fs::write(flutter.join("app-web/index.html"), "").unwrap();
        point("20261026T000000Z-0.2.2");
        let layout = layout_of(&current).unwrap();
        assert_eq!(layout.previous().as_deref(), Some("20261024T000000Z-0.2.1"));
        release(
            &app,
            "20261027T000000Z-0.2.3",
            ",\n  \"version\": \"0.2.3\"",
            None,
            true,
        );
        point("20261027T000000Z-0.2.3");
        assert_eq!(
            layout_of(&current).unwrap().previous().as_deref(),
            Some("20261026T000000Z-0.2.2")
        );
    }

    #[test]
    fn the_three_front_end_folders_are_found_separately() {
        // 發佈資訊：指定時照指定的；沒給時是頁面資料夾的上一層（舊的服務單元給 `<app>/current/web`，發佈包沒有
        // web/ 也一樣），沒有網頁端時照 Flutter 網頁版的資料夾。
        let current = Path::new("/srv/tap-code/current");
        assert_eq!(
            release_dir_of(Some(&current.join("web")), Some(&current.join("app-web"))).as_deref(),
            Some(current)
        );
        assert_eq!(
            release_dir_of(None, Some(&current.join("app-web"))).as_deref(),
            Some(current)
        );
        assert_eq!(release_dir_of(None, None), None);

        // 標注腳本：指定的資料夾、發佈版本的 bridge/、頁面的資料夾，前面的優先；一個檔一個檔找。
        let root = tempfile::tempdir().unwrap();
        let release = root.path().join("current");
        let web = release.join("web");
        let bridge = release.join("bridge");
        fs::create_dir_all(&web).unwrap();
        fs::write(web.join("tap-bridge.js"), "web").unwrap();
        fs::write(web.join("tap-bridge-early.js"), "web early").unwrap();
        let dirs = annotation_dirs(None, Some(&release), Some(&web));
        assert_eq!(dirs, [bridge.clone(), web.clone()]);
        // 舊的發佈包（只在 web/ 裡）。
        assert_eq!(
            find_file(&dirs, "tap-bridge.js").as_deref(),
            Some(&b"web"[..])
        );
        fs::create_dir_all(&bridge).unwrap();
        fs::write(bridge.join("tap-bridge.js"), "bridge").unwrap();
        assert_eq!(
            find_file(&dirs, "tap-bridge.js").as_deref(),
            Some(&b"bridge"[..])
        );
        assert_eq!(
            find_file(&dirs, "tap-bridge-early.js").as_deref(),
            Some(&b"web early"[..])
        );
        // 沒有 web/ 的發佈包。
        fs::remove_dir_all(&web).unwrap();
        fs::write(bridge.join("tap-bridge-early.js"), "bridge early").unwrap();
        assert_eq!(
            find_file(&dirs, "tap-bridge-early.js").as_deref(),
            Some(&b"bridge early"[..])
        );
        let given = root.path().join("given");
        fs::create_dir_all(&given).unwrap();
        fs::write(given.join("tap-bridge.js"), "given").unwrap();
        let dirs = annotation_dirs(Some(&given), Some(&release), None);
        assert_eq!(
            find_file(&dirs, "tap-bridge.js").as_deref(),
            Some(&b"given"[..])
        );
        assert_eq!(find_file(&dirs, "missing.js"), None);
    }

    /// 一個發佈包（tap-code/ 底下：後端是會印版本的小腳本），傳回 tar.gz 的內容。
    // 發佈包裡的後端是 /bin/sh 腳本（Windows 沒有）。
    #[cfg(unix)]
    fn bundle(root: &Path, version: &str) -> Vec<u8> {
        use std::os::unix::fs::PermissionsExt;
        let dir = root.join("tap-code");
        let _ = fs::remove_dir_all(&dir);
        for part in ["web", "plugins/default", "themes/default"] {
            fs::create_dir_all(dir.join(part)).unwrap();
        }
        fs::write(dir.join("web/index.html"), "<html>").unwrap();
        fs::write(dir.join("tap-code"), "#!/bin/sh\n").unwrap();
        let server = dir.join("tap-code-server");
        fs::write(
            &server,
            format!("#!/bin/sh\necho tap-code-server {version}\n"),
        )
        .unwrap();
        fs::set_permissions(&server, fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(
            dir.join("release.json"),
            format!("{{\n  \"version\": \"{version}\",\n  \"serverTree\": \"t2\"\n}}\n"),
        )
        .unwrap();
        let archive = root.join("bundle.tar.gz");
        let packed = Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(root)
            .arg("tap-code")
            .status()
            .unwrap();
        assert!(packed.success());
        fs::read(archive).unwrap()
    }

    #[cfg(unix)]
    #[test]
    fn a_bundle_needs_one_of_the_two_web_clients() {
        let root = tempfile::tempdir().unwrap();
        bundle(root.path(), "0.2.1");
        let dir = root.path().join("tap-code");
        assert_eq!(check_bundle(&dir, "0.2.1"), Ok(()));
        // 只帶 Flutter 網頁版（以後拿掉 React 的發佈包）。
        fs::remove_dir_all(dir.join("web")).unwrap();
        fs::create_dir_all(dir.join("app-web")).unwrap();
        fs::write(dir.join("app-web/index.html"), "<html>").unwrap();
        assert_eq!(check_bundle(&dir, "0.2.1"), Ok(()));
        // 純執行內核包（無 web/ 與 app-web/、無預設插件與主題）同樣視為完整：只要部署腳本、執行檔與 release.json 齊全即可。
        fs::remove_dir_all(dir.join("app-web")).unwrap();
        fs::remove_dir_all(dir.join("plugins")).unwrap();
        fs::remove_dir_all(dir.join("themes")).unwrap();
        assert_eq!(check_bundle(&dir, "0.2.1"), Ok(()));
        assert!(check_bundle(&dir, "0.2.2")
            .unwrap_err()
            .contains("版本对不上"));
        // 缺少部署腳本或 release.json 時拒絕。
        fs::remove_file(dir.join(DEPLOY_SCRIPT)).unwrap();
        assert!(check_bundle(&dir, "0.2.1")
            .unwrap_err()
            .contains("更新包不完整"));
    }

    /// API 配額用完時照網頁的 releases/latest 轉址找正式版：純執行內核的包是新檔名（tap-code-kernel-…），先找它；
    /// 沒有時是過渡格式或更早的版本，用舊檔名。
    #[tokio::test]
    async fn the_redirect_fallback_finds_pure_and_old_bundle_names() {
        use axum::{
            extract::Path as UrlPath,
            http::{header, StatusCode},
            routing::get,
            Router,
        };
        use std::collections::HashMap;
        use std::sync::{Arc, Mutex};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let sum = format!("{}  bundle\n", "a".repeat(64));
        let meta = |version: &str| {
            format!("{{\"version\":\"{version}\",\"serverVersion\":\"3\",\"serverTree\":\"t3\"}}")
        };
        let files: HashMap<String, String> = HashMap::from([
            (
                "core-0.3/tap-code-core-0.3-release.json".to_string(),
                meta("0.3"),
            ),
            (
                format!(
                    "core-0.3/{}.sha256",
                    releases::core_pure_bundle_name("0.3", PLATFORM)
                ),
                sum.clone(),
            ),
            (
                "core-0.2/tap-code-core-0.2-release.json".to_string(),
                meta("0.2"),
            ),
            (
                format!(
                    "core-0.2/{}.sha256",
                    releases::core_bundle_name("0.2", PLATFORM)
                ),
                sum.clone(),
            ),
        ]);
        let latest = Arc::new(Mutex::new("core-0.3".to_string()));
        let tag = latest.clone();
        let here = base.clone();
        let app = Router::new()
            .route(
                "/o/r/releases/latest",
                get(move || {
                    let location = format!("{here}/o/r/releases/tag/{}", tag.lock().unwrap());
                    async move { (StatusCode::FOUND, [(header::LOCATION, location)]) }
                }),
            )
            .route(
                "/o/r/releases/download/{tag}/{name}",
                get(move |UrlPath((tag, name)): UrlPath<(String, String)>| {
                    let file = files.get(&format!("{tag}/{name}")).cloned();
                    async move { file.ok_or(StatusCode::NOT_FOUND) }
                }),
            );
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        let source = Source {
            api: base.clone(),
            repo: "o/r".into(),
            token: None,
            web: Some(base.clone()),
        };
        let pure = source.latest_by_redirect().await.unwrap().unwrap();
        assert_eq!(pure.version, "0.3");
        assert_eq!(
            pure.bundle.name,
            releases::core_pure_bundle_name("0.3", PLATFORM)
        );
        assert_eq!(pure.checksum.name, format!("{}.sha256", pure.bundle.name));
        *latest.lock().unwrap() = "core-0.2".into();
        let old = source.latest_by_redirect().await.unwrap().unwrap();
        assert_eq!(old.version, "0.2");
        assert_eq!(old.bundle.name, releases::core_bundle_name("0.2", PLATFORM));
        // 兩種檔名都找不到校驗碼：跟以前一樣回錯誤，由呼叫端略過這次轉址。
        *latest.lock().unwrap() = "core-0.4".into();
        assert!(source.latest_by_redirect().await.is_err());
    }

    /// 假的 GitHub：正式版（latest）帶一組附件，`sum` 是校驗碼檔的內容；沒有預覽版。
    // 只給發佈包的測試用（後端是 /bin/sh 腳本）。
    #[cfg(unix)]
    async fn fake_github(version: &str, archive: Vec<u8>, sum: String) -> String {
        use axum::{extract::Path as UrlPath, http::StatusCode, routing::get, Router};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let platform = PLATFORM;
        let names = [
            format!("tap-code-{version}-release.json"),
            format!("tap-code-{version}-{platform}.tar.gz"),
            format!("tap-code-{version}-{platform}.tar.gz.sha256"),
        ];
        let files: Vec<Vec<u8>> = vec![
            format!("{{\"version\":\"{version}\",\"webVersion\":\"{version}\",\"serverVersion\":\"0.2.0\",\"serverTree\":\"t2\"}}")
                .into_bytes(),
            archive,
            sum.into_bytes(),
        ];
        let assets: Vec<Value> = names
            .iter()
            .zip(&files)
            .enumerate()
            .map(|(id, (name, file))| {
                json!({
                    "id": id,
                    "name": name,
                    "size": file.len(),
                    "url": format!("{base}/repos/o/r/releases/assets/{id}"),
                })
            })
            .collect();
        // 原生用戶端的附件照 GitHub 回的樣子：iOS、Android 版的標籤寫著建置號；macOS 版是更早上傳的，標籤是空字串。
        let mut assets = assets;
        assets.push(json!({
            "id": 10,
            "name": "Tap-Code-ios-unsigned.ipa",
            "label": "Tap-Code-ios-unsigned.ipa (build 431)",
            "size": 6_000_000,
            "url": format!("{base}/repos/o/r/releases/assets/10"),
            "browser_download_url": format!("https://github.example/o/r/releases/download/v{version}/Tap-Code-ios-unsigned.ipa"),
        }));
        assets.push(json!({
            "id": 11,
            "name": "Tap-Code-macos-unsigned.zip",
            "label": "",
            "size": 38_000_000,
            "url": format!("{base}/repos/o/r/releases/assets/11"),
            "browser_download_url": format!("https://github.example/o/r/releases/download/v{version}/Tap-Code-macos-unsigned.zip"),
        }));
        assets.push(json!({
            "id": 12,
            "name": "Tap-Code-android-arm64.apk",
            "label": "Tap-Code-android-arm64.apk (build 431)",
            "size": 71_000_000,
            "url": format!("{base}/repos/o/r/releases/assets/12"),
            "browser_download_url": format!("https://github.example/o/r/releases/download/v{version}/Tap-Code-android-arm64.apk"),
        }));
        let release = json!({
            "tag_name": format!("v{version}"),
            "html_url": format!("https://github.example/o/r/releases/tag/v{version}"),
            "body": "- 提问的「其他」也能转换",
            "published_at": "2026-11-02T03:00:00Z",
            "assets": assets,
        });
        // Release 清單（新的在前）：GitHub 上的正式版也在裡面。
        let list = json!([release.clone()]);
        let app = Router::new()
            .route(
                "/repos/o/r/releases",
                get(move || {
                    let list = list.clone();
                    async move { axum::Json(list) }
                }),
            )
            .route(
                "/repos/o/r/releases/latest",
                get(move || {
                    let release = release.clone();
                    async move { axum::Json(release) }
                }),
            )
            .route(
                "/repos/o/r/releases/tags/preview",
                get(|| async { StatusCode::NOT_FOUND }),
            )
            .route(
                "/repos/o/r/releases/assets/{id}",
                get(move |UrlPath(id): UrlPath<usize>| {
                    let file = files.get(id).cloned();
                    async move { file.ok_or(StatusCode::NOT_FOUND) }
                }),
            );
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        base
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn downloads_are_verified_and_unpacked_next_to_the_releases() {
        let root = tempfile::tempdir().unwrap();
        let archive = bundle(root.path(), "0.2.1");
        let sum = format!(
            "{:x}  tap-code-0.2.1-{PLATFORM}.tar.gz\n",
            Sha256::digest(&archive)
        );
        let size = archive.len() as u64;
        let api = fake_github("0.2.1", archive, sum).await;
        let source = Source {
            api: api.clone(),
            repo: "o/r".into(),
            token: None,
            web: None,
        };
        // 預覽版頻道沒有預覽版時看正式版。
        let latest = source
            .latest(Channel::Preview, &ReleaseInfo::default())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(latest.version, "0.2.1");
        assert_eq!(latest.channel, "stable");
        assert_eq!(latest.notes, "- 提问的「其他」也能转换");
        assert_eq!(latest.info.server_version.as_deref(), Some("0.2.0"));
        assert_eq!(latest.bundle.size, size);
        // 原生用戶端：只有標籤寫著建置號的那兩份（iOS、Android）。
        assert_eq!(
            latest.clients,
            vec![
                ClientBuild {
                    platform: "ios".into(),
                    build: 431,
                    name: "Tap-Code-ios-unsigned.ipa".into(),
                    size: 6_000_000,
                    url:
                        "https://github.example/o/r/releases/download/v0.2.1/Tap-Code-ios-unsigned.ipa"
                            .into(),
                    sha256_url: None,
                    sig_url: None,
                    api_url: Some(format!("{api}/repos/o/r/releases/assets/10")),
                    sha256_api_url: None,
                    sig_api_url: None,
                    page: Some("https://github.example/o/r/releases/tag/v0.2.1".into()),
                    version: None,
                    channel: None,
                    client_api_level: None,
                    min_core_level: None,
                    min_core_version: None,
                    meta_asset: None,
                },
                ClientBuild {
                    platform: "android".into(),
                    build: 431,
                    name: "Tap-Code-android-arm64.apk".into(),
                    size: 71_000_000,
                    url:
                        "https://github.example/o/r/releases/download/v0.2.1/Tap-Code-android-arm64.apk"
                            .into(),
                    sha256_url: None,
                    sig_url: None,
                    api_url: Some(format!("{api}/repos/o/r/releases/assets/12")),
                    sha256_api_url: None,
                    sig_api_url: None,
                    page: Some("https://github.example/o/r/releases/tag/v0.2.1".into()),
                    version: None,
                    channel: None,
                    client_api_level: None,
                    min_core_level: None,
                    min_core_version: None,
                    meta_asset: None,
                },
            ]
        );

        let pending = root.path().join("app/pending");
        // 別的版本留下的會清掉，本機建的不動。
        fs::create_dir_all(pending.join("0.1.0")).unwrap();
        fs::create_dir_all(pending.join("local-abc")).unwrap();
        let progress = Progress::default();
        let dir = download(&source, &latest, &pending, &progress, None)
            .await
            .unwrap();
        assert_eq!(dir, pending.join("0.2.1"));
        assert_eq!(read_info(&dir).version.as_deref(), Some("0.2.1"));
        assert!(dir.join("tap-code-server").is_file() && dir.join("web/index.html").is_file());
        assert_eq!(
            progress.received.load(std::sync::atomic::Ordering::Relaxed),
            size
        );
        assert!(!pending.join("0.1.0").exists());
        assert!(pending.join("local-abc").exists());
        // 沒留下暫存的檔案。
        let leftovers: Vec<_> = fs::read_dir(&pending)
            .unwrap()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with('.'))
            .collect();
        assert!(leftovers.is_empty(), "{leftovers:?}");
        // 已經下載好的直接用（不再下載）。
        let again = Progress::default();
        assert_eq!(
            download(&source, &latest, &pending, &again, None)
                .await
                .unwrap(),
            dir
        );
        assert_eq!(again.received.load(std::sync::atomic::Ordering::Relaxed), 0);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_download_that_does_not_match_its_checksum_is_thrown_away() {
        let root = tempfile::tempdir().unwrap();
        let archive = bundle(root.path(), "0.2.1");
        let sum = format!("{}  tap-code-0.2.1-{PLATFORM}.tar.gz\n", "0".repeat(64));
        let api = fake_github("0.2.1", archive, sum).await;
        let source = Source {
            api: api.clone(),
            repo: "o/r".into(),
            token: None,
            web: None,
        };
        let latest = source
            .latest(Channel::Stable, &ReleaseInfo::default())
            .await
            .unwrap()
            .unwrap();
        let pending = root.path().join("app/pending");
        let error = download(&source, &latest, &pending, &Progress::default(), None)
            .await
            .unwrap_err();
        assert!(error.contains("校验码不符"), "{error}");
        assert_eq!(fs::read_dir(&pending).unwrap().count(), 0);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_bundle_whose_backend_does_not_run_is_refused() {
        let root = tempfile::tempdir().unwrap();
        let archive = bundle(root.path(), "0.2.1");
        // 版本資訊說 0.2.1，包裡卻是別的：對不上。
        let api = fake_github(
            "0.2.2",
            archive.clone(),
            format!("{:x}  x\n", Sha256::digest(&archive)),
        )
        .await;
        let source = Source {
            api,
            repo: "o/r".into(),
            token: None,
            web: None,
        };
        let latest = source
            .latest(Channel::Stable, &ReleaseInfo::default())
            .await
            .unwrap()
            .unwrap();
        let pending = root.path().join("app/pending");
        let error = download(&source, &latest, &pending, &Progress::default(), None)
            .await
            .unwrap_err();
        assert!(error.contains("版本对不上"), "{error}");
        assert!(!pending.join("0.2.2").exists());
    }

    #[test]
    fn jobs_run_the_deploy_script_and_parse() {
        for script in [
            "bash '/srv/tap code/pending/0.2.1/tap-code' --name 'tap-code' apply '/srv/tap code/pending/0.2.1'\necho TAP-UPDATE-EXIT $?",
            "bash '/srv/app/current/tap-code' --name 'tap-code' rollback\necho TAP-UPDATE-EXIT $?",
        ] {
            let checked = Command::new("bash")
                .args(["-n", "-c", script])
                .output()
                .unwrap();
            assert!(
                checked.status.success(),
                "{}",
                String::from_utf8_lossy(&checked.stderr)
            );
        }
    }

    #[test]
    fn download_location_and_origin_guards_prevent_token_leak_and_downgrade() {
        assert!(same_origin(
            "https://api.github.com/repos/o/r/releases/assets/1",
            "https://api.github.com"
        ));
        // 網域前綴偽裝不得通過同源檢驗。
        assert!(!same_origin(
            "https://api.github.com.evil.example/repos/o/r/releases/assets/1",
            "https://api.github.com"
        ));
        assert!(!same_origin(
            "http://api.github.com/repos/o/r/releases/assets/1",
            "https://api.github.com"
        ));
        assert!(valid_download_location(
            "https://release-assets.githubusercontent.com/pkg.dmg?sig=abc",
            "https://api.github.com"
        ));
        // 正式 API 不可降級成任何 HTTP（含本機 HTTP）。
        assert!(!valid_download_location(
            "http://release-assets.githubusercontent.com/pkg.dmg",
            "https://api.github.com"
        ));
        assert!(!valid_download_location(
            "http://127.0.0.1:8080/pkg.dmg",
            "https://api.github.com"
        ));
        // 測試使用本機 HTTP API 時允許本機 HTTP，仍拒絕遠端 HTTP。
        assert!(valid_download_location(
            "http://127.0.0.1:9999/presigned/pkg.dmg",
            "http://127.0.0.1:8888"
        ));
        assert!(!valid_download_location(
            "http://evil.example/pkg.dmg",
            "http://127.0.0.1:8888"
        ));
    }

    #[tokio::test]
    async fn private_client_download_resolves_presigned_urls_with_token_and_public_uses_browser_urls(
    ) {
        use axum::{
            extract::Path as UrlPath,
            http::{header, HeaderMap, StatusCode},
            response::IntoResponse,
            routing::get,
            Router,
        };
        use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

        let hits = Arc::new(AtomicUsize::new(0));
        let hits_for_route = Arc::clone(&hits);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let api = format!("http://{addr}");
        let app = Router::new().route(
            "/repos/o/r/releases/assets/{id}",
            get(move |UrlPath(id): UrlPath<u64>, headers: HeaderMap| {
                let hits = Arc::clone(&hits_for_route);
                async move {
                    hits.fetch_add(1, AtomicOrdering::SeqCst);
                    let accept = headers
                        .get(header::ACCEPT)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("");
                    let auth = headers
                        .get(header::AUTHORIZATION)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("");
                    if accept != "application/octet-stream" {
                        return StatusCode::NOT_ACCEPTABLE.into_response();
                    }
                    if auth != "Bearer secret-gh-token" {
                        return StatusCode::UNAUTHORIZED.into_response();
                    }
                    match id {
                        101 => (
                            StatusCode::FOUND,
                            [(
                                header::LOCATION,
                                "https://release-assets.githubusercontent.com/signed/pkg.dmg?se=999",
                            )],
                        )
                            .into_response(),
                        102 => (
                            StatusCode::FOUND,
                            [(
                                header::LOCATION,
                                "https://release-assets.githubusercontent.com/signed/pkg.dmg.sha256?se=999",
                            )],
                        )
                            .into_response(),
                        103 => (
                            StatusCode::FOUND,
                            [(
                                header::LOCATION,
                                "https://release-assets.githubusercontent.com/signed/pkg.dmg.sig?se=999",
                            )],
                        )
                            .into_response(),
                        104 => (
                            StatusCode::FOUND,
                            [(header::LOCATION, "http://evil.example/downgrade.dmg")],
                        )
                            .into_response(),
                        _ => StatusCode::NOT_FOUND.into_response(),
                    }
                }
            }),
        );
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let root = tempfile::tempdir().unwrap();
        let updater = Updater::open(root.path());
        updater.set_channel("preview").unwrap();
        let make_checked = |api_id: u64, foreign_api: Option<String>| {
            Checked {
            at: now_ms(),
            channel: "preview".into(),
            repo: None,
            latest: Some(Candidate {
                clients: vec![ClientBuild {
                    platform: "macos".into(),
                    build: 801,
                    name: "Tap-Code-pre-0.0.4-macos-unsigned.dmg".into(),
                    size: 46_000_000,
                    url: "https://github.com/o/r/releases/download/app-pre-0.0.4/Tap-Code-pre-0.0.4-macos-unsigned.dmg".into(),
                    sha256_url: Some("https://github.com/o/r/releases/download/app-pre-0.0.4/Tap-Code-pre-0.0.4-macos-unsigned.dmg.sha256".into()),
                    sig_url: Some("https://github.com/o/r/releases/download/app-pre-0.0.4/Tap-Code-pre-0.0.4-macos-unsigned.dmg.sig".into()),
                    api_url: Some(foreign_api.unwrap_or_else(|| format!("{api}/repos/o/r/releases/assets/{api_id}"))),
                    sha256_api_url: Some(format!("{api}/repos/o/r/releases/assets/102")),
                    sig_api_url: Some(format!("{api}/repos/o/r/releases/assets/103")),
                    page: Some("https://github.com/o/r/releases/tag/app-pre-0.0.4".into()),
                    version: Some("pre-0.0.4".into()),
                    channel: Some("preview".into()),
                    client_api_level: Some(1),
                    min_core_level: Some(1),
                    min_core_version: Some("0.1".into()),
                    meta_asset: None,
                }],
                ..candidate("pre-0.0.4", None)
            }),
            error: None,
            ..Default::default()
        }
        };
        *updater.checked.lock().unwrap() = Some(make_checked(101, None));

        // 1. 公開倉庫無權杖：直接回傳 browser_download_url，不消耗 API 配額。
        let public_source = Source {
            api: api.clone(),
            repo: "o/r".into(),
            token: None,
            web: None,
        };
        let public_urls = updater
            .resolve_client_download_with(&public_source, "macos", 801)
            .await
            .unwrap();
        assert_eq!(
            public_urls.url,
            "https://github.com/o/r/releases/download/app-pre-0.0.4/Tap-Code-pre-0.0.4-macos-unsigned.dmg"
        );
        assert_eq!(hits.load(AtomicOrdering::SeqCst), 0);

        // 2. 私有倉庫有權杖：解析三個附件為免驗證 HTTPS 預簽名網址，且不含權杖。
        let private_source = Source {
            api: api.clone(),
            repo: "o/r".into(),
            token: Some("secret-gh-token".into()),
            web: None,
        };
        let signed = updater
            .resolve_client_download_with(&private_source, "macos", 801)
            .await
            .unwrap();
        assert_eq!(
            signed.url,
            "https://release-assets.githubusercontent.com/signed/pkg.dmg?se=999"
        );
        assert_eq!(
            signed.sha256_url.as_deref(),
            Some("https://release-assets.githubusercontent.com/signed/pkg.dmg.sha256?se=999")
        );
        assert_eq!(
            signed.sig_url.as_deref(),
            Some("https://release-assets.githubusercontent.com/signed/pkg.dmg.sig?se=999")
        );
        assert_eq!(hits.load(AtomicOrdering::SeqCst), 3);

        // 3. 找不到對應建置號回傳 NotFound。
        assert!(matches!(
            updater
                .resolve_client_download_with(&private_source, "macos", 999)
                .await,
            Err(ClientDownloadError::NotFound(_))
        ));

        // 4. 權杖錯誤回傳清楚的拒絕存取訊息。
        let bad_token = Source {
            api: api.clone(),
            repo: "o/r".into(),
            token: Some("wrong-token".into()),
            web: None,
        };
        let err = updater
            .resolve_client_download_with(&bad_token, "macos", 801)
            .await
            .unwrap_err();
        assert!(
            matches!(&err, ClientDownloadError::Resolve(msg) if msg.contains("拒绝访问")),
            "{err:?}"
        );

        // 5. 轉址降級為不安全 HTTP 時拒絕。
        *updater.checked.lock().unwrap() = Some(make_checked(104, None));
        let err = updater
            .resolve_client_download_with(&private_source, "macos", 801)
            .await
            .unwrap_err();
        assert!(
            matches!(&err, ClientDownloadError::Resolve(msg) if msg.contains("HTTPS")),
            "{err:?}"
        );

        // 6. 異來源 apiUrl 拒絕送出請求（絕不洩漏權杖）。
        let before_hits = hits.load(AtomicOrdering::SeqCst);
        *updater.checked.lock().unwrap() = Some(make_checked(
            101,
            Some("https://evil.example/repos/o/r/releases/assets/101".into()),
        ));
        let err = updater
            .resolve_client_download_with(&private_source, "macos", 801)
            .await
            .unwrap_err();
        assert!(
            matches!(&err, ClientDownloadError::Resolve(msg) if msg.contains("无效")),
            "{err:?}"
        );
        assert_eq!(hits.load(AtomicOrdering::SeqCst), before_hits);

        server.abort();
    }

    #[test]
    fn dev_repo_and_token_validation_normalizes_urls_and_rejects_bad_values() {
        assert_eq!(
            normalize_repo("example/tap-code").unwrap(),
            "example/tap-code"
        );
        assert_eq!(
            normalize_repo("https://github.com/example/tap-code.git").unwrap(),
            "example/tap-code"
        );
        assert_eq!(
            normalize_repo("  github.com/org_1/repo-2/  ").unwrap(),
            "org_1/repo-2"
        );
        for bad in [
            "",
            "onlyowner",
            "a/b/c",
            "../evil",
            "owner/..",
            "owner/repo with space",
            "owner/repo\nnext",
        ] {
            assert!(normalize_repo(bad).is_err(), "{bad}");
        }
        assert_eq!(validate_token("  ghp_abc123  ").unwrap(), "ghp_abc123");
        assert!(validate_token("ghp_a\nb").is_err());
        assert!(validate_token("ghp_a b").is_err());
    }

    #[test]
    fn dev_channel_persists_private_config_never_leaks_token_and_keeps_public_channels_anonymous() {
        let root = tempfile::tempdir().unwrap();
        let updater = Updater::open(root.path());

        // 未填私有倉庫時不能切到開發版。
        assert!(updater.set_channel("dev").is_err());

        // 儲存開發版倉庫與權杖：成功切至 dev，檔案為私有權限，status 絕不回傳權杖明文。
        updater
            .set_channel_config(
                "dev",
                Some("https://github.com/example/tap-code.git"),
                Some("ghp_super_secret_token_123"),
                false,
            )
            .unwrap();
        assert_eq!(
            channel_of(root.path(), &ReleaseInfo::default()),
            Channel::Dev
        );
        let status = updater.status();
        assert_eq!(status["channel"], "dev");
        assert_eq!(status["dev"]["repo"], "example/tap-code");
        assert_eq!(status["dev"]["hasToken"], true);
        let serialized = status.to_string();
        assert!(
            !serialized.contains("ghp_super_secret_token_123"),
            "status must never contain token: {serialized}"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(root.path().join("update-dev.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        // 開發版來源取得私有倉庫與權杖；公開的正式版與預覽版一律匿名指向公開倉，不帶任何權杖。
        let dev_src = Source::for_channel(root.path(), Channel::Dev).unwrap();
        assert_eq!(dev_src.repo, "example/tap-code");
        assert_eq!(dev_src.token.as_deref(), Some("ghp_super_secret_token_123"));
        for public_ch in [Channel::Stable, Channel::Preview] {
            let src = Source::for_channel(root.path(), public_ch).unwrap();
            assert_eq!(src.repo, PUBLIC_REPO);
            assert!(src.token.is_none(), "{public_ch:?} must stay anonymous");
        }

        // 切回預覽版後，開發版設定仍保留；切回開發版不需重填。
        updater.set_channel("preview").unwrap();
        assert_eq!(updater.status()["channel"], "preview");
        assert_eq!(updater.status()["dev"]["repo"], "example/tap-code");
        assert_eq!(updater.status()["dev"]["hasToken"], true);
        updater.set_channel("dev").unwrap();
        assert_eq!(updater.status()["channel"], "dev");

        // 清除權杖後 hasToken 為 false，倉庫仍保留。
        updater.set_channel_config("dev", None, None, true).unwrap();
        assert_eq!(updater.status()["dev"]["repo"], "example/tap-code");
        assert_eq!(updater.status()["dev"]["hasToken"], false);
        assert!(Source::for_channel(root.path(), Channel::Dev)
            .unwrap()
            .token
            .is_none());
    }

    #[test]
    fn cross_channel_switching_offers_other_channel_versions_without_downgrading_within_same_channel(
    ) {
        // 1. 開發版 pre-0.0.4 切到公開預覽版 pre-0.0.1（獨立編號較小）：允許切換並標記 channelSwitch。
        let mut dev_installed = info(Some("pre-0.0.4"), Some("dev-tree"));
        dev_installed.channel = Some("preview".into());
        let mut pub_preview = candidate("pre-0.0.1", Some("pub-tree"));
        pub_preview.channel = "preview".into();
        pub_preview.repo = Some(PUBLIC_REPO.into());
        assert_eq!(
            offer_core(
                &pub_preview,
                &dev_installed,
                Channel::Preview,
                Some(Channel::Dev),
                "example/tap-code",
            ),
            (true, true)
        );

        // 2. 預覽版 pre-0.1.3 切回正式版 0.1：允許切換並標記 channelSwitch。
        let mut prev_installed = info(Some("pre-0.1.3"), Some("prev-tree"));
        prev_installed.channel = Some("preview".into());
        let mut stable_cand = candidate("0.1", Some("stable-tree"));
        stable_cand.channel = "stable".into();
        stable_cand.repo = Some(PUBLIC_REPO.into());
        assert_eq!(
            offer_core(
                &stable_cand,
                &prev_installed,
                Channel::Stable,
                Some(Channel::Preview),
                PUBLIC_REPO,
            ),
            (true, true)
        );

        // 3. 正式版 0.1 切到預覽版，若預覽版最新恰好仍是同一份 0.1（前後端指紋皆未變）：不重複安裝。
        let mut stable_installed = info(Some("0.1"), Some("same-tree"));
        stable_installed.web_tree = Some("same-web".into());
        stable_installed.channel = Some("stable".into());
        let mut same_cand = candidate("0.1", Some("same-tree"));
        same_cand.info.web_tree = Some("same-web".into());
        same_cand.repo = Some(PUBLIC_REPO.into());
        assert_eq!(
            offer_core(
                &same_cand,
                &stable_installed,
                Channel::Preview,
                Some(Channel::Stable),
                PUBLIC_REPO,
            ),
            (false, false)
        );

        // 4. 同頻道同倉庫版本較小：絕不降級。
        let mut older_preview = candidate("pre-0.1.2", Some("old-tree"));
        older_preview.channel = "preview".into();
        older_preview.repo = Some(PUBLIC_REPO.into());
        assert_eq!(
            offer_core(
                &older_preview,
                &prev_installed,
                Channel::Preview,
                Some(Channel::Preview),
                PUBLIC_REPO,
            ),
            (false, false)
        );

        // 5. 開發版更換私有倉庫：允許切換至新倉庫版本。
        let mut other_dev = candidate("pre-0.0.2", Some("other-tree"));
        other_dev.channel = "preview".into();
        other_dev.repo = Some("other/Tap-Code".into());
        assert_eq!(
            offer_core(
                &other_dev,
                &dev_installed,
                Channel::Dev,
                Some(Channel::Dev),
                "example/tap-code",
            ),
            (true, true)
        );
    }

    #[test]
    fn release_info_parses_compat_levels_from_numbers_and_strings() {
        let numeric: ReleaseInfo = serde_json::from_str(
            r#"{"version":"0.2","coreApiLevel":2,"minClientLevel":2,"minClientVersion":"0.2"}"#,
        )
        .unwrap();
        assert_eq!(numeric.core_api_level, Some(2));
        assert_eq!(numeric.min_client_level, Some(2));
        assert_eq!(numeric.min_client_version.as_deref(), Some("0.2"));

        let stringified: ReleaseInfo = serde_json::from_str(
            r#"{"version":"0.2","coreApiLevel":"3","minClientLevel":"2","minClientVersion":"0.2"}"#,
        )
        .unwrap();
        assert_eq!(stringified.core_api_level, Some(3));
        assert_eq!(stringified.min_client_level, Some(2));
    }

    #[test]
    fn web_compat_uses_min_core_level_across_channels_and_blocks_when_level_too_low() {
        let installed = serving("pre-0.0.5", "pre-0.1.3");
        let mut latest = candidate("pre-0.0.5", Some("s1"));
        let mut web = web_release("pre-0.1.5", Some("pre-0.0.99"));
        // 即使版本字串比目前核心新（例如跨倉獨立編號），只要 minCoreLevel 滿足即放行。
        web.min_core_level = Some(crate::compat::CORE_API_LEVEL);
        web.min_core_version = Some("0.1".into());
        latest.web = Some(web);
        assert!(matches!(web_step(&latest, &installed), WebStep::Fetch(_)));

        // 當 minCoreLevel 高於目前及目標執行內核等級時，回傳 Blocked 與可讀版本提示。
        if let Some(web) = latest.web.as_mut() {
            web.min_core_level = Some(crate::compat::CORE_API_LEVEL + 1);
            web.min_core_version = Some("0.2".into());
        }
        assert_eq!(
            web_step(&latest, &installed),
            WebStep::Blocked("0.2".into())
        );
    }

    /// 大檔只存 `.br` 的網頁版要更新的執行內核，同一版的手機與桌面用戶端不必：發佈資訊分兩項寫，各看各的。
    #[tokio::test]
    async fn a_web_client_that_needs_a_newer_core_does_not_hold_back_native_clients() {
        let source = Source {
            api: "http://127.0.0.1:9".into(),
            repo: "o/r".into(),
            token: None,
            web: None,
        };
        let needed = crate::compat::CORE_API_LEVEL + 1;
        let meta = json!({
            "version": "pre-0.1.6", "build": "816", "minCore": "pre-0.0.9",
            "minCoreVersion": "core-pre-0.0.9", "webMinCoreLevel": needed,
        });
        let name = "Tap-Code-pre-0.1.6-release.json";
        let mut cache = std::collections::HashMap::new();
        cache.insert(
            name.to_string(),
            web::WebMeta::parse(meta.to_string().as_bytes()),
        );
        let web = source
            .web_meta_cached(web_release("pre-0.1.6", None), &mut cache)
            .await
            .unwrap();
        assert_eq!(web.min_core_level, Some(needed));
        let mut latest = candidate("pre-0.0.5", Some("s1"));
        latest.web = Some(web);
        // 提示的版本照 minCore：minCoreVersion 說的不是網頁版要的等級。
        assert_eq!(
            web_step(&latest, &serving("pre-0.0.5", "pre-0.1.3")),
            WebStep::Blocked("pre-0.0.9".into())
        );
        let mut client: ClientBuild = serde_json::from_value(json!({
            "platform": "ios", "build": 816, "name": "app", "size": 1,
            "url": "https://example.invalid/app", "version": "pre-0.1.6",
        }))
        .unwrap();
        client.meta_asset = Some(asset(7, name));
        source.hydrate_client_meta(&mut client, &mut cache).await;
        assert_eq!(client.min_core_level, None);
        let level = crate::compat::CORE_API_LEVEL;
        let value = client_entry_json(&client, level, level, None);
        assert_eq!(value.get("compatibleWithCurrentCore"), None);
    }

    #[test]
    fn clients_value_reports_compat_flags_and_attaches_fallback_when_incompatible() {
        let newer = ClientBuild {
            platform: "macos".into(),
            build: 900,
            name: "Tap-Code-0.2-macos-unsigned.dmg".into(),
            size: 100,
            url: "https://example.invalid/0.2.dmg".into(),
            sha256_url: None,
            sig_url: None,
            api_url: None,
            sha256_api_url: None,
            sig_api_url: None,
            page: None,
            version: Some("0.2".into()),
            channel: Some("stable".into()),
            client_api_level: Some(2),
            min_core_level: Some(2),
            min_core_version: Some("0.2".into()),
            meta_asset: None,
        };
        let fallback = ClientBuild {
            platform: "macos".into(),
            build: 850,
            name: "Tap-Code-0.1-macos-unsigned.dmg".into(),
            size: 95,
            url: "https://example.invalid/0.1.dmg".into(),
            sha256_url: None,
            sig_url: None,
            api_url: None,
            sha256_api_url: None,
            sig_api_url: None,
            page: None,
            version: Some("0.1".into()),
            channel: Some("stable".into()),
            client_api_level: Some(1),
            min_core_level: Some(1),
            min_core_version: Some("0.1".into()),
            meta_asset: None,
        };
        // 目前核心等級為 1，目標核心等級為 2：對目前核心不相容、對目標核心相容，且附上 0.1 回退版。
        let value = clients_value_with_compat(&[newer], &[fallback], 1, 2);
        assert_eq!(value["macos"]["channel"], "stable");
        assert_eq!(value["macos"]["minCoreLevel"], 2);
        assert_eq!(value["macos"]["minCoreVersion"], "0.2");
        assert_eq!(value["macos"]["compatibleWithCurrentCore"], false);
        assert_eq!(value["macos"]["compatibleWithTargetCore"], true);
        assert_eq!(value["macos"]["compatibleFallback"]["version"], "0.1");
        assert_eq!(value["macos"]["compatibleFallback"]["build"], 850);
        assert_eq!(
            value["macos"]["compatibleFallback"]["compatibleWithCurrentCore"],
            true
        );
    }

    #[cfg(unix)]
    #[test]
    fn pure_core_layout_and_release_dir_succeed_without_app_web() {
        let root = tempfile::tempdir().unwrap();
        let app = root.path().join("tap-code");
        let rel = app.join("releases/core-pre-0.2.1");
        fs::create_dir_all(&rel).unwrap();
        fs::write(rel.join(SERVER_BIN), "#!/bin/sh\n").unwrap();
        fs::write(
            rel.join("release.json"),
            r#"{"version":"pre-0.2.1","serverTree":"s1","channel":"preview"}"#,
        )
        .unwrap();
        std::os::unix::fs::symlink("releases/core-pre-0.2.1", app.join("current")).unwrap();

        assert!(!rel.join("app-web").exists());
        assert!(!rel.join("web").exists());
        let layout = layout_of(&app.join("current")).expect("pure core layout");
        assert_eq!(layout.app, app);
        assert_eq!(layout.current, "core-pre-0.2.1");
        assert!(layout.complete("core-pre-0.2.1"));
        assert_eq!(layout.releases(), vec!["core-pre-0.2.1".to_string()]);

        let resolved_rel = resolve_release_dir(Some(&app.join("current")), None).unwrap();
        assert_eq!(resolved_rel, app.join("current"));
        assert_eq!(
            resolve_app_root(Some(&resolved_rel)).as_deref(),
            Some(app.as_path())
        );
        // 即使舊服務單元傳入不存在的 --static-dir <app>/current/web，只要上層有 release.json 仍能正確定位發佈目錄與 app_root。
        let via_legacy = resolve_release_dir(None, Some(&app.join("current").join("web"))).unwrap();
        assert_eq!(via_legacy, app.join("current"));
        assert_eq!(
            resolve_app_root(Some(&via_legacy)).as_deref(),
            Some(app.as_path())
        );
    }

    #[test]
    fn legacy_public_repo_normalizes_on_read_without_rewriting_disk_or_confusing_private_repo() {
        assert_eq!(
            canonical_public_repo("tapaixx/tap-code-releases"),
            PUBLIC_REPO
        );
        assert_eq!(
            canonical_public_repo("TAPAIXX/Tap-Code-Releases"),
            PUBLIC_REPO
        );
        assert_eq!(canonical_public_repo("TAPAIXX/TAPCODE"), PUBLIC_REPO);
        assert_eq!(canonical_public_repo("tapaixx/Tap-Code"), PUBLIC_REPO);
        assert_eq!(canonical_public_repo("TAPAIXX/tap-code"), PUBLIC_REPO);
        assert_eq!(canonical_public_repo("  tapaixx/Tap-Code  "), PUBLIC_REPO);
        // 名稱相近的是另一個倉庫：不可被誤轉為公開倉。
        assert_eq!(
            canonical_public_repo("tapaixx/tapcode-dev"),
            "tapaixx/tapcode-dev"
        );
        assert_eq!(
            canonical_public_repo("tapaixx/Tap-Codex"),
            "tapaixx/Tap-Codex"
        );
        assert_eq!(canonical_public_repo("other/Tap-Code"), "other/Tap-Code");
        assert_eq!(
            canonical_public_repo("tapaixx/Tap-Code/extra"),
            "tapaixx/Tap-Code/extra"
        );

        let dir = tempfile::tempdir().unwrap();
        let data = dir.path();
        let mut legacy_cand = candidate("pre-0.2.1", Some("s1"));
        legacy_cand.channel = "preview".into();
        legacy_cand.repo = Some(LEGACY_PUBLIC_REPO.into());
        let raw_checked = json!({
            "at": 1700000000000u64,
            "channel": "preview",
            "repo": "TAPAIXX/tap-code-releases",
            "latest": legacy_cand,
        });
        let check_file = data.join("update-check-preview.json");
        let raw_text = serde_json::to_string_pretty(&raw_checked).unwrap();
        fs::write(&check_file, &raw_text).unwrap();

        let updater = Updater::open(data);
        let loaded = updater
            .checked_for(Channel::Preview)
            .expect("loaded preview cache");
        assert_eq!(loaded.repo.as_deref(), Some(PUBLIC_REPO));
        let loaded_cand = loaded.latest.expect("loaded candidate");
        assert_eq!(loaded_cand.repo.as_deref(), Some(PUBLIC_REPO));
        // 讀入正規化不改寫磁碟上的舊快取檔。
        assert_eq!(fs::read_to_string(&check_file).unwrap(), raw_text);

        // 相同版本不提供更新、不標成切換；較新版本照一般更新提供（channel_switch 為 false）。
        let mut same_inst = info(Some("pre-0.2.1"), Some("s1"));
        same_inst.channel = Some("preview".into());
        assert_eq!(
            offer_core(
                &loaded_cand,
                &same_inst,
                Channel::Preview,
                Some(Channel::Preview),
                PUBLIC_REPO,
            ),
            (false, false)
        );
        let mut older_inst = info(Some("pre-0.2.0"), Some("s0"));
        older_inst.channel = Some("preview".into());
        assert_eq!(
            offer_core(
                &loaded_cand,
                &older_inst,
                Channel::Preview,
                Some(Channel::Preview),
                PUBLIC_REPO,
            ),
            (true, false)
        );

        // 開發版設為私有倉 example/tap-code 時：不與公開倉混淆，維持既有行為。
        fs::write(
            data.join("update-dev.json"),
            r#"{"enabled":true,"repo":"example/tap-code","token":"ghp_test123"}"#,
        )
        .unwrap();
        assert_eq!(updater.dev_config().repo, "example/tap-code");
        let mut dev_cand = candidate("pre-0.0.9", Some("dev-s"));
        dev_cand.channel = "preview".into();
        dev_cand.repo = Some("example/tap-code".into());
        assert_eq!(
            offer_core(
                &dev_cand,
                &same_inst,
                Channel::Dev,
                Some(Channel::Preview),
                PUBLIC_REPO,
            ),
            (true, true)
        );
    }

    #[test]
    fn build_bound_new_public_repo_alias_stays_public_while_dev_suffix_is_private() {
        let mut stable_inst = info(Some("0.2"), Some("s-stable"));
        stable_inst.channel = Some("stable".into());
        let mut preview_inst = info(Some("pre-0.2.1"), Some("s-pre"));
        preview_inst.channel = Some("preview".into());

        // 建置時帶入公開倉新名稱（含不同大小寫）仍屬公開版，不會被誤判成開發版。
        for alias in [
            "tapaixx/Tap-Code",
            "TAPAIXX/tap-code",
            "tapaixx/tapcode",
            "tapaixx/tap-code-releases",
            "",
        ] {
            assert_eq!(resolve_build_repo(Some(alias)), PUBLIC_REPO);
            assert_eq!(
                installed_channel_and_repo_for(&stable_inst, Some(alias)),
                (Some(Channel::Stable), PUBLIC_REPO)
            );
            assert_eq!(
                installed_channel_and_repo_for(&preview_inst, Some(alias)),
                (Some(Channel::Preview), PUBLIC_REPO)
            );
            assert_eq!(
                running_channel_for(&stable_inst, Some(alias)).as_deref(),
                Some("stable")
            );
            assert_eq!(
                running_channel_for(&preview_inst, Some(alias)).as_deref(),
                Some("preview")
            );
        }

        // 帶 -dev 後綴的私有倉名稱不可被當成公開倉。
        let private_dev_repo = format!("tapaixx/{}-{}", "Tap-Code", "dev");
        let private_dev_upper = private_dev_repo.to_ascii_uppercase();
        assert!(!is_public_repo_alias(&private_dev_repo));
        assert!(!is_public_repo_alias(&private_dev_upper));
        assert_eq!(canonical_public_repo(&private_dev_repo), private_dev_repo);
        assert_eq!(canonical_public_repo(&private_dev_upper), private_dev_upper);
        assert_eq!(
            resolve_build_repo(Some(&private_dev_repo)),
            private_dev_repo
        );
        assert_eq!(
            installed_channel_and_repo_for(&preview_inst, Some(&private_dev_repo)),
            (Some(Channel::Dev), private_dev_repo.as_str())
        );
        assert_eq!(
            running_channel_for(&stable_inst, Some(&private_dev_repo)).as_deref(),
            Some("dev")
        );
    }
}
