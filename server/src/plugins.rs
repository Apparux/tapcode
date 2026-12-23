//! 插件：放在後端服務的 `plugins/` 資料夾（預設是相對路徑 `plugins`，對著服務的工作目錄；
//! 可用 `--plugins-dir`／`TAP_CODE_PLUGINS_DIR` 改）。預設插件在 `default/<id>/`，在頁面裡執行；
//! 自己做的在 `custom/<id>/`，在沙箱裡執行（docs/extensions/plugins.md）。每個插件的
//! `plugin.json` 照規範寫，程式在 `entry`（預設插件是建置好的 `dist/main.js`，見
//! scripts/build-plugins.mjs）。裝了沒、啟用沒與插件的設定存在資料目錄的 `plugin-data/<id>/`
//! （`state.json`、`settings.json`），手機與電腦共用；卸載只記成「沒裝」，設定保留。

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
};

/// 這一版 Tap-Code 支援的插件規範版本。
pub const API_VERSION: u32 = 2;
/// 設定檔的上限（個人詞庫可能不小，但不該無限長）。
pub const SETTINGS_LIMIT: usize = 1024 * 1024;
/// 插件資料夾裡的兩個子資料夾：預設插件（在頁面裡執行）、自己做的（在沙箱裡執行）。
const GROUPS: [&str; 2] = ["default", "custom"];
/// 插件包裡單一檔案的上限（圖表的程式庫拆開後最大的一塊約 1.5 MB）。
const FILE_LIMIT: u64 = 8 * 1024 * 1024;
/// 資料目錄的 `plugin-data/` 是否已完成首次初始化（用來區分全新安裝與從舊版升級的既有資料目錄）。
const INIT_MARKER: &str = ".initialized";

fn default_true() -> bool {
    true
}

fn is_true(value: &bool) -> bool {
    *value
}

/// plugin.json：插件的清單（docs/extensions/plugins.md、schemas/plugin.schema.json）。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    pub id: String,
    pub name: String,
    pub version: String,
    pub api_version: u32,
    #[serde(default)]
    pub author: String,
    #[serde(default)]
    pub license: String,
    /// Lucide 圖示的名稱（kebab-case）。
    #[serde(default)]
    pub icon: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub description: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub homepage: String,
    /// 程式的入口（插件資料夾裡的相對路徑）。
    #[serde(default)]
    pub entry: String,
    #[serde(default)]
    pub permissions: Vec<String>,
    /// 擴充點（照原樣交給前端）。
    #[serde(default)]
    pub contributes: Value,
    /// 預設插件專用：第一次啟動時就裝好。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub preinstalled: bool,
    /// 預裝插件在全新安裝時是否預設啟用（未寫時為 true；設為 false 時新安裝為「已安裝、未啟用」）。
    #[serde(default = "default_true", skip_serializing_if = "is_true")]
    pub default_enabled: bool,
}

impl Manifest {
    /// 清單讀不懂時，市場裡用資料夾名稱列出來（附上原因）。
    fn placeholder(id: &str) -> Self {
        Self {
            id: id.into(),
            name: id.into(),
            version: String::new(),
            api_version: 0,
            author: String::new(),
            license: String::new(),
            icon: String::new(),
            tags: Vec::new(),
            summary: String::new(),
            description: String::new(),
            homepage: String::new(),
            entry: String::new(),
            permissions: Vec::new(),
            contributes: Value::Null,
            preinstalled: false,
            default_enabled: true,
        }
    }
}

/// 插件市場的一項。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub manifest: Manifest,
    /// `default`（預設插件，在頁面裡執行）或 `custom`（自己做的，在沙箱裡執行）。
    pub group: &'static str,
    pub installed: bool,
    pub enabled: bool,
    /// 這一版能執行。
    pub supported: bool,
    /// 不能執行的原因，或清單有問題。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
    /// 入口所在的資料夾裡檔案的指紋：變了前端就重新載入程式（網址帶著它，可以長期快取）。
    pub hash: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
struct State {
    installed: bool,
    enabled: bool,
}

/// 首次開啟資料目錄時判定的安裝型態：一旦落盤至 `plugin-data/.initialized`，後續若需重試未完成的初始化／遷移，
/// 直接沿用此判定結果，不再因 `Themes::open` 建立的 `theme-data/` 或使用者登入新增的裝置紀錄而改判。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum InstallMode {
    Fresh,
    Existing,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
struct InitRecord {
    version: u32,
    #[serde(default)]
    mode: Option<InstallMode>,
    #[serde(default = "default_true")]
    completed: bool,
}

type LangConvertCache = Option<(
    u64,
    Option<(
        crate::lang_convert::LangConvertSettings,
        crate::lang_convert::LangConvertConfig,
    )>,
)>;

pub struct Plugins {
    /// 插件的資料夾（絕對路徑）
    root: PathBuf,
    /// 設定頁顯示的位置：照設定寫的（預設 plugins）
    shown: String,
    data: PathBuf,
    /// 純內核未建立 `<release>/plugins/custom` 符號連結時，直接讀取 `<data_dir>/plugins`。
    custom_fallback: PathBuf,
    /// 動態掛載的網頁端資源包（優先使用其 `plugins/default`）。
    hosted_web: Option<Arc<crate::app_site::HostedWeb>>,
    lock: Mutex<()>,
    /// 安裝、啟用或設定一變就加一：工作區事件據此通知每台裝置重新讀取。
    revision: AtomicU64,
    /// 依 `revision` 快取解析後的 `lang-convert` 設定，避免每次投遞重讀磁碟。
    lang_convert_cache: Mutex<LangConvertCache>,
}

/// 插件 ID：小寫英文、數字與連字號，2–40 個字，不能用來跳到別的資料夾。
pub fn valid_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    (2..=40).contains(&bytes.len())
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
        && !id.starts_with('-')
        && !id.ends_with('-')
}

/// 清單的基本檢查：名稱、版本格式。
pub fn check(manifest: &Manifest) -> Result<(), String> {
    if !valid_id(&manifest.id) {
        return Err("id 只能用小写英文、数字与连字号（2–40 个字）".into());
    }
    if manifest.name.trim().is_empty() || manifest.name.chars().count() > 40 {
        return Err("name 不能是空的，也不能超过 40 个字".into());
    }
    let parts: Vec<&str> = manifest.version.split('.').collect();
    if parts.len() != 3 || parts.iter().any(|part| part.parse::<u32>().is_err()) {
        return Err("version 要写成 1.2.3 这样的三段数字".into());
    }
    Ok(())
}

/// 插件資料夾裡的相對路徑：不能是絕對路徑、不能往上跳、不能碰隱藏檔與 node_modules。
fn safe_relative(relative: &str) -> bool {
    !relative.is_empty()
        && !relative.starts_with('/')
        && !relative.contains('\\')
        && relative.split('/').all(|part| {
            !part.is_empty() && part != ".." && !part.starts_with('.') && part != "node_modules"
        })
}

/// 先寫到暫存檔再改名，寫到一半中斷不會留下壞掉的檔案。
fn write_json(path: &Path, value: &impl Serialize) -> std::io::Result<()> {
    let dir = path.parent().ok_or(std::io::ErrorKind::InvalidInput)?;
    fs::create_dir_all(dir)?;
    let temp = dir.join(format!(
        ".{}.tmp",
        path.file_name().and_then(|n| n.to_str()).unwrap_or("file")
    ));
    fs::write(&temp, serde_json::to_vec_pretty(value)?)?;
    fs::rename(&temp, path)
}

/// 插件資料夾的絕對路徑：相對路徑對著服務的工作目錄。
fn resolve(dir: &Path) -> std::io::Result<PathBuf> {
    Ok(if dir.is_absolute() {
        dir.to_path_buf()
    } else {
        std::env::current_dir()?.join(dir)
    })
}

/// 資料夾裡檔案的指紋（相對路徑、大小、修改時間）：不讀內容，程式庫很大時也快。
fn fingerprint(dir: &Path) -> String {
    let mut files = Vec::new();
    let mut stack = vec![dir.to_path_buf()];
    while let Some(current) = stack.pop() {
        for item in fs::read_dir(&current).into_iter().flatten().flatten() {
            let path = item.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push(path);
            } else if meta.is_file() {
                let modified = meta
                    .modified()
                    .ok()
                    .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
                    .map_or(0, |time| time.as_millis());
                files.push(format!(
                    "{}\0{}\0{modified}",
                    path.strip_prefix(dir).unwrap_or(&path).display(),
                    meta.len()
                ));
            }
        }
    }
    files.sort();
    let digest = Sha256::digest(files.join("\n").as_bytes());
    digest[..8]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// 依副檔名給 Content-Type；不在清單裡的不提供。
fn content_type(relative: &str) -> Option<&'static str> {
    let extension = relative.rsplit_once('.')?.1.to_ascii_lowercase();
    Some(match extension.as_str() {
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json",
        "woff2" => "font/woff2",
        "woff" => "font/woff",
        "ttf" => "font/ttf",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "webp" => "image/webp",
        "wasm" => "application/wasm",
        "txt" | "md" => "text/plain; charset=utf-8",
        _ => return None,
    })
}

/// 檢查 `plugin-data/` 是否為舊版已存在的目錄：舊版從未建立 `.initialized`，因此若目錄存在且為空目錄（舊版曾啟動過）
/// 或含有 `.initialized` 以外的子項目即視為既有；若目錄中僅有非檔案的 `.initialized`（例如測試注入標記寫入失敗），不視為舊版目錄。
fn has_existing_plugin_data(plugin_data: &Path) -> bool {
    let Ok(entries) = fs::read_dir(plugin_data) else {
        return false;
    };
    let mut count = 0usize;
    let mut has_other = false;
    for entry in entries.flatten() {
        count += 1;
        if entry.file_name().to_str() != Some(INIT_MARKER) {
            has_other = true;
        }
    }
    count == 0 || has_other
}

/// 判斷 `data_dir` 在首次寫入 `plugin-data/.initialized` 前是否為既有部署的資料目錄。
///
/// 部署腳本（`scripts/tap-code.sh install`）在服務第一次啟動前即會建立 `plugins/`、`themes/` 與
/// `update-channel`，而 `main.rs` 在呼叫 `Plugins::open` 前也會建立 `logs/`、`credential.key` 與空資料庫，
/// 因此不能以資料目錄存在其他子目錄判定既有部署，只認明確的正向證據：
/// - `plugin-data/` 或 `theme-data/` 已存在（支援插件／主題的舊版後端只要啟動過一次即會建立）；
/// - `replay/` 目錄非空（已有終端重播紀錄）；
/// - `tap-code.sqlite3` 的業務表已有紀錄，或 `settings` 表含有非啟動自動產生的設定鍵。
fn is_existing_data_dir(data_dir: &Path, plugin_data: &Path) -> bool {
    if has_existing_plugin_data(plugin_data) || data_dir.join("theme-data").exists() {
        return true;
    }
    if fs::read_dir(data_dir.join("replay"))
        .ok()
        .is_some_and(|mut items| items.next().is_some())
    {
        return true;
    }
    let db_path = data_dir.join("tap-code.sqlite3");
    if db_path.is_file() && has_existing_store_records(&db_path) {
        return true;
    }
    false
}

fn has_existing_store_records(db_path: &Path) -> bool {
    let flags =
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let Ok(conn) = rusqlite::Connection::open_with_flags(db_path, flags) else {
        return false;
    };
    const TABLES: &[&str] = &[
        "projects",
        "sessions",
        "devices",
        "servers",
        "automations",
        "teams",
        "notify_channels",
    ];
    for table in TABLES {
        let query = format!("SELECT 1 FROM {table} LIMIT 1");
        if conn.query_row(&query, [], |_| Ok(())).is_ok() {
            return true;
        }
    }
    conn.query_row(
        "SELECT 1 FROM settings WHERE key NOT IN ('backendId', 'push.vapidKey', 'install.initial_credential_issued.v1', 'message_origin.backfill.v1') LIMIT 1",
        [],
        |_| Ok(()),
    )
    .is_ok()
}

impl Plugins {
    /// `plugins_dir` 是插件的資料夾（相對路徑對著服務的工作目錄），`data_dir` 底下的
    /// plugin-data/ 存狀態與設定。首次初始化時先將「全新（fresh）或既有（existing）」判定結果落盤至
    /// `plugin-data/.initialized`，再執行預設值寫入或遷移：
    /// - 全新安裝先記錄 `mode: "fresh"`，並寫入 `lang-convert` 的 `state.json`（`enabled: false`）與
    ///   `settings.json`（`{"preview": "0"}`）；即使第一次啟動時找不到預設插件、子檔案寫入失敗，或緊接著
    ///   `Themes::open` 建立了 `theme-data/`、使用者登入寫入了裝置紀錄，下次啟動仍依已落盤的 `fresh` 重試，不會改判為既有部署；
    ///   即使僅 `.initialized` 標記寫入失敗，已落盤的 `state.json` 與 `settings.json` 亦能確保下次重啟維持未啟用與預覽關閉。
    /// - 既有部署先記錄 `mode: "existing", completed: false`，全部遷移落盤成功後才標為 `completed: true`；
    ///   中途失敗時下次啟動依 `existing` 重試。標記寫入失敗只記日誌，不阻斷啟動。
    pub fn open(data_dir: &Path, plugins_dir: &Path) -> std::io::Result<Self> {
        Self::open_with_hosted_web(data_dir, plugins_dir, None)
    }

    pub fn open_with_hosted_web(
        data_dir: &Path,
        plugins_dir: &Path,
        hosted_web: Option<Arc<crate::app_site::HostedWeb>>,
    ) -> std::io::Result<Self> {
        let data = data_dir.join("plugin-data");
        let marker = data.join(INIT_MARKER);
        let prior = fs::read(&marker)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<InitRecord>(&bytes).ok());
        let pending_mode = match prior {
            Some(record) if record.completed => None,
            Some(InitRecord {
                mode: Some(mode), ..
            }) => Some((mode, false)),
            _ => {
                let mode = if is_existing_data_dir(data_dir, &data) {
                    InstallMode::Existing
                } else {
                    InstallMode::Fresh
                };
                Some((mode, true))
            }
        };
        let plugins = Self {
            root: resolve(plugins_dir)?,
            shown: plugins_dir.to_string_lossy().into_owned(),
            data,
            custom_fallback: data_dir.join("plugins"),
            hosted_web,
            lock: Mutex::new(()),
            revision: AtomicU64::new(0),
            lang_convert_cache: Mutex::new(None),
        };
        fs::create_dir_all(&plugins.data)?;
        if let Some((mode, write_intent)) = pending_mode {
            if write_intent {
                if let Err(error) = write_json(
                    &marker,
                    &InitRecord {
                        version: 1,
                        mode: Some(mode),
                        completed: false,
                    },
                ) {
                    crate::log_warn!("写入插件初始化判定标记失败：{error}");
                }
            }
            if plugins.initialize_defaults(mode == InstallMode::Existing) {
                if let Err(error) = write_json(
                    &marker,
                    &InitRecord {
                        version: 1,
                        mode: Some(mode),
                        completed: true,
                    },
                ) {
                    crate::log_warn!("写入插件初始化完成标记失败：{error}");
                }
            }
        }
        Ok(plugins)
    }

    /// 當 `HostedWeb` 在啟動後才掛載或熱切換預設插件目錄時，若首次初始化尚未完成則補跑一次。
    pub(crate) fn retry_initialize_defaults(&self) {
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let marker = self.data.join(INIT_MARKER);
        let prior = fs::read(&marker)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<InitRecord>(&bytes).ok());
        if prior.is_some_and(|record| record.completed) {
            return;
        }
        let mode = prior
            .and_then(|record| record.mode)
            .unwrap_or(InstallMode::Fresh);
        if self.initialize_defaults(mode == InstallMode::Existing) {
            if let Err(error) = write_json(
                &marker,
                &InitRecord {
                    version: 1,
                    mode: Some(mode),
                    completed: true,
                },
            ) {
                crate::log_warn!("写入插件初始化完成标记失败：{error}");
            }
        }
    }

    pub(crate) fn notify_changed(&self) {
        self.changed();
    }

    fn default_state(group: &str, manifest: &Manifest) -> State {
        let installed = group == "default" && manifest.preinstalled;
        State {
            installed,
            enabled: installed && manifest.default_enabled,
        }
    }

    /// 執行首次初始化或既有部署遷移；所有步驟皆成功才回傳 `true` 以標記 `completed: true`。
    fn initialize_defaults(&self, existing: bool) -> bool {
        if !self
            .locate("lang-convert")
            .is_some_and(|(_, group)| group == "default")
        {
            // 單元測試或純內核啟動尚未掛載網頁端預設插件時略過警告，待插件目錄就緒或掛載後自動重試。
            #[cfg(not(test))]
            if self
                .hosted_web
                .as_ref()
                .is_none_or(|hw| hw.active().is_some())
                || self.root.join("default").is_dir()
            {
                crate::log_warn!(
                    "初始化默认插件时未找到 lang-convert（目录：{}），待插件目录就绪后重试",
                    self.root.display()
                );
            }
            return false;
        }
        if existing {
            self.preserve_legacy_defaults()
        } else {
            self.initialize_fresh_defaults()
        }
    }

    /// 全新安裝首次啟動：明確寫入預設未啟用插件的 `state.json`（`enabled: false`）與 `lang-convert` 的
    /// `{"preview": "0"}`，使新舊版用戶端一致讀到同步預覽關閉，且即使 `.initialized` 寫入失敗也不會在下次啟動被覆寫為啟用。
    fn initialize_fresh_defaults(&self) -> bool {
        let mut ok = true;
        for (id, dir, group) in self.folders() {
            if group != "default" || !valid_id(&id) {
                continue;
            }
            let (manifest, _, _) = Self::inspect(&id, &dir, group);
            if manifest.preinstalled && !manifest.default_enabled {
                let state_path = self.data.join(&id).join("state.json");
                if !state_path.exists() {
                    if let Err(error) = self.save_state(
                        &id,
                        State {
                            installed: true,
                            enabled: false,
                        },
                    ) {
                        crate::log_warn!("写入新安装的默认插件初始状态失败（{id}）：{error}");
                        ok = false;
                    }
                }
            }
        }
        let settings_path = self.data.join("lang-convert").join("settings.json");
        if !settings_path.exists() {
            if let Err(error) = write_json(&settings_path, &serde_json::json!({ "preview": "0" })) {
                crate::log_warn!("写入新安装的语言转换默认设置失败：{error}");
                ok = false;
            }
        }
        ok
    }

    /// 既有部署首次升級至本版時，將原本依舊預設值生效的插件啟用狀態明確寫入檔案；語言轉換的同步預覽只保留使用者明確存過的
    /// 選擇（`"1"` 或 `"0"`），從未存過（沒有 `settings.json`，或有但沒有 `preview` 鍵）的一律寫成關閉，與全新安裝相同。
    /// 舊版用戶端開啟預覽時會移除 `preview` 鍵（只留下其他鍵或 `{}`），與從未存過分不出來，同樣照關閉處理。
    fn preserve_legacy_defaults(&self) -> bool {
        let mut ok = true;
        for (id, dir, group) in self.folders() {
            if group != "default" || !valid_id(&id) {
                continue;
            }
            let (manifest, _, _) = Self::inspect(&id, &dir, group);
            if manifest.preinstalled && !manifest.default_enabled {
                let state_path = self.data.join(&id).join("state.json");
                if !state_path.exists() {
                    if let Err(error) = self.save_state(
                        &id,
                        State {
                            installed: true,
                            enabled: true,
                        },
                    ) {
                        crate::log_warn!("保存既有部署的默认插件状态失败（{id}）：{error}");
                        ok = false;
                    }
                } else if self.state(&id).is_none() {
                    crate::log_warn!("读取既有部署的默认插件状态失败（{id}），暂不覆盖");
                    ok = false;
                }
            }
        }
        let settings_path = self.data.join("lang-convert").join("settings.json");
        let mut settings = if !settings_path.exists() {
            Map::new()
        } else {
            match fs::read(&settings_path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Map<String, Value>>(&bytes).ok())
            {
                Some(parsed) => parsed,
                None => {
                    crate::log_warn!("读取既有部署的语言转换设置失败，暂不覆盖");
                    return false;
                }
            }
        };
        if !settings.contains_key("preview") {
            settings.insert("preview".into(), Value::String("0".into()));
            if let Err(error) = write_json(&settings_path, &settings) {
                crate::log_warn!("保存既有部署的语言转换默认设置失败：{error}");
                ok = false;
            }
        }
        ok
    }

    /// 目前的修訂號（見 `revision` 欄位；同時納入動態掛載網頁端的切換修訂號）。
    pub fn revision(&self) -> u64 {
        self.revision
            .load(Ordering::Relaxed)
            .wrapping_add(self.hosted_web.as_ref().map_or(0, |hw| hw.revision()))
    }

    fn changed(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
    }

    /// 插件的資料夾：照設定寫的（預設相對路徑 plugins）。
    pub fn folder(&self) -> &str {
        &self.shown
    }

    /// 插件的資料夾的絕對路徑。
    pub fn path(&self) -> &Path {
        &self.root
    }

    fn state(&self, id: &str) -> Option<State> {
        let bytes = fs::read(self.data.join(id).join("state.json")).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    fn save_state(&self, id: &str, state: State) -> std::io::Result<()> {
        write_json(&self.data.join(id).join("state.json"), &state)
    }

    fn group_dir(&self, group: &'static str) -> PathBuf {
        match group {
            // 目前提供的網頁包帶的 → 設定的資料夾（開發環境、過渡格式的發佈包）→ 上次桌面用戶端掛上時保存的一份
            // （macOS、Windows 關掉桌面用戶端後原生 App 仍有預設插件）。
            "default" => {
                let configured = self.root.join("default");
                self.hosted_web
                    .as_ref()
                    .and_then(|hw| hw.active())
                    .and_then(|b| b.plugins_default_dir.clone())
                    .filter(|dir| dir.is_dir())
                    .or_else(|| configured.is_dir().then(|| configured.clone()))
                    .or_else(|| {
                        self.hosted_web
                            .as_ref()
                            .and_then(|hw| hw.persisted_default_dir("plugins"))
                    })
                    .unwrap_or(configured)
            }
            "custom" => {
                let candidate = self.root.join("custom");
                if candidate.exists() {
                    candidate
                } else {
                    self.custom_fallback.clone()
                }
            }
            _ => self.root.join(group),
        }
    }

    /// 資料夾裡的插件：(id, 路徑, 子資料夾)，預設的在前，各自照名稱排序。
    fn folders(&self) -> Vec<(String, PathBuf, &'static str)> {
        let mut found = Vec::new();
        for group in GROUPS {
            let Ok(entries) = fs::read_dir(self.group_dir(group)) else {
                continue;
            };
            let mut names: Vec<(String, PathBuf)> = entries
                .flatten()
                .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
                .map(|entry| {
                    (
                        entry.file_name().to_string_lossy().into_owned(),
                        entry.path(),
                    )
                })
                .filter(|(name, _)| !name.starts_with('.') && !name.starts_with('_'))
                .collect();
            names.sort();
            found.extend(names.into_iter().map(|(name, path)| (name, path, group)));
        }
        found
    }

    /// 插件的資料夾（同名時用預設的那一份）。
    fn locate(&self, id: &str) -> Option<(PathBuf, &'static str)> {
        if !valid_id(id) {
            return None;
        }
        GROUPS
            .iter()
            .map(|group| (self.group_dir(group).join(id), *group))
            .find(|(path, _)| path.join("plugin.json").is_file())
    }

    /// 讀一個插件資料夾：清單、能不能執行與原因、入口的指紋。
    fn inspect(id: &str, dir: &Path, group: &'static str) -> (Manifest, Option<String>, String) {
        let manifest = fs::read(dir.join("plugin.json"))
            .map_err(|_| "缺少 plugin.json".to_string())
            .and_then(|bytes| {
                serde_json::from_slice::<Manifest>(&bytes)
                    .map_err(|error| format!("plugin.json 读不懂：{error}"))
            });
        let manifest = match manifest {
            Ok(manifest) => manifest,
            Err(problem) => return (Manifest::placeholder(id), Some(problem), String::new()),
        };
        let mut problem = check(&manifest).err();
        if problem.is_none() && manifest.id != id {
            problem = Some(format!(
                "plugin.json 的 id 是 {}，跟文件夹名称不同",
                manifest.id
            ));
        }
        if problem.is_none() && manifest.api_version != API_VERSION {
            problem = Some(format!(
                "这个插件照第 {} 版规范写成，Tap-Code 目前支持第 {API_VERSION} 版",
                manifest.api_version
            ));
        }
        let entry = dir.join(&manifest.entry);
        if problem.is_none() && (!safe_relative(&manifest.entry) || !entry.is_file()) {
            problem = Some(if group == "default" {
                "还没建置：在仓库根目录跑 npm run build:plugins".into()
            } else {
                format!("找不到入口 {}", manifest.entry)
            });
        }
        // 沙箱裡不能再抓別的檔案：自己做的插件要打包成單一的 .js。
        if problem.is_none() && group == "custom" && !manifest.entry.ends_with(".js") {
            problem = Some("自己做的插件的入口要是打包好的单一 .js 文件".into());
        }
        let hash = entry.parent().map(fingerprint).unwrap_or_default();
        (manifest, problem, hash)
    }

    /// 插件市場：資料夾裡的插件與裝了沒。
    pub fn list(&self) -> Vec<Entry> {
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let mut seen = std::collections::HashSet::new();
        self.folders()
            .into_iter()
            .map(|(id, dir, group)| {
                let (manifest, mut problem, hash) = if valid_id(&id) {
                    Self::inspect(&id, &dir, group)
                } else {
                    (
                        Manifest::placeholder(&id),
                        Some("文件夹名称不是合法的 id（小写英文、数字与连字号，2–40 个字）".into()),
                        String::new(),
                    )
                };
                if !seen.insert(id.clone()) {
                    problem = Some("跟默认插件同名，没有使用".into());
                }
                let state = self
                    .state(&id)
                    .unwrap_or_else(|| Self::default_state(group, &manifest));
                let supported = problem.is_none();
                Entry {
                    manifest,
                    group,
                    installed: state.installed,
                    enabled: state.installed && state.enabled,
                    supported,
                    problem,
                    hash,
                }
            })
            .collect()
    }

    /// 安裝（裝好就啟用）：清單沒問題、這一版能執行的插件。
    pub fn install(&self, id: &str) -> Result<(), String> {
        let (dir, group) = self.locate(id).ok_or("没有这个插件")?;
        if let (_, Some(problem), _) = Self::inspect(id, &dir, group) {
            return Err(format!("这个插件不能安装：{problem}"));
        }
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        self.save_state(
            id,
            State {
                installed: true,
                enabled: true,
            },
        )
        .map_err(|error| format!("写入插件状态失败：{error}"))?;
        self.changed();
        Ok(())
    }

    /// 卸載：記成沒裝，插件的資料夾與設定都保留。傳回原本裝著沒有。
    pub fn uninstall(&self, id: &str) -> Result<bool, String> {
        let (dir, group) = self.locate(id).ok_or("没有这个插件")?;
        let manifest = Self::inspect(id, &dir, group).0;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let state = self
            .state(id)
            .unwrap_or_else(|| Self::default_state(group, &manifest));
        if !state.installed {
            return Ok(false);
        }
        self.save_state(
            id,
            State {
                installed: false,
                ..state
            },
        )
        .map_err(|error| format!("写入插件状态失败：{error}"))?;
        self.changed();
        Ok(true)
    }

    /// 啟用或停用；沒裝的傳回 false。
    pub fn set_enabled(&self, id: &str, enabled: bool) -> Result<bool, String> {
        let (dir, group) = self.locate(id).ok_or("没有这个插件")?;
        let manifest = Self::inspect(id, &dir, group).0;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let state = self
            .state(id)
            .unwrap_or_else(|| Self::default_state(group, &manifest));
        if !state.installed {
            return Ok(false);
        }
        self.save_state(id, State { enabled, ..state })
            .map_err(|error| format!("写入插件状态失败：{error}"))?;
        self.changed();
        Ok(true)
    }

    /// 插件包裡的一個檔案（程式、樣式、字體、資料）：傳回內容與 Content-Type。
    /// 不跟隨符號連結，路徑不能跳出插件的資料夾；清單與隱藏檔不經這裡提供。
    pub fn file(&self, id: &str, relative: &str) -> Option<(Vec<u8>, &'static str)> {
        if !safe_relative(relative) || relative == "plugin.json" {
            return None;
        }
        let kind = content_type(relative)?;
        let (dir, _) = self.locate(id)?;
        let path = dir.join(relative);
        let meta = fs::symlink_metadata(&path).ok()?;
        if !meta.is_file() || meta.len() > FILE_LIMIT {
            return None;
        }
        Some((fs::read(path).ok()?, kind))
    }

    /// 插件的設定（還沒存過時是 None）。
    pub fn settings(&self, id: &str) -> Option<Map<String, Value>> {
        if !valid_id(id) {
            return None;
        }
        let bytes = fs::read(self.data.join(id).join("settings.json")).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// 存插件的設定（整份換掉）。
    /// 相容早期用戶端：舊版開啟 `lang-convert` 的同步預覽時會移除 `preview` 鍵而非寫入 `"1"`，
    /// 更改其他設定時則會保留原本的 `preview` 鍵；新版用戶端保存時一律明確帶上 `"preview"`。因此若原本已存有 `"preview"`
    /// 鍵、新送來的整份設定卻移除該鍵，即視為舊版用戶端開啟同步預覽並補寫 `"1"`，避免新用戶端讀成關閉並在後續保存時覆寫為 `"0"`。
    pub fn save_settings(&self, id: &str, settings: &Map<String, Value>) -> Result<(), String> {
        if !valid_id(id) {
            return Err("插件 ID 无效".into());
        }
        let size = serde_json::to_vec(settings).map_or(usize::MAX, |bytes| bytes.len());
        if size > SETTINGS_LIMIT {
            return Err("设置太大了".into());
        }
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let adjusted = if id == "lang-convert"
            && !settings.contains_key("preview")
            && self
                .settings(id)
                .is_some_and(|existing| existing.contains_key("preview"))
        {
            let mut next = settings.clone();
            next.insert("preview".into(), Value::String("1".into()));
            let next_size = serde_json::to_vec(&next).map_or(usize::MAX, |bytes| bytes.len());
            if next_size > SETTINGS_LIMIT {
                return Err("设置太大了".into());
            }
            Some(next)
        } else {
            None
        };
        let to_write = adjusted.as_ref().unwrap_or(settings);
        write_json(&self.data.join(id).join("settings.json"), to_write)
            .map_err(|error| format!("写入插件设置失败：{error}"))?;
        self.changed();
        Ok(())
    }

    /// 判斷 `lang-convert` 插件是否已安裝並啟用（有持久化 `state.json` 時以其為準，否則照清單預設）。
    fn is_lang_convert_active(&self) -> bool {
        if let Some(state) = self.state("lang-convert") {
            return state.installed && state.enabled;
        }
        let Some((dir, group)) = self.locate("lang-convert") else {
            return false;
        };
        let (manifest, problem, _) = Self::inspect("lang-convert", &dir, group);
        let state = Self::default_state(group, &manifest);
        problem.is_none() && state.installed && state.enabled
    }

    /// 讀取（並按 `revision` 快取）啟用中的 `lang-convert` 設定與轉換配置；未安裝或停用時回 `None`。
    fn lang_convert_entry(
        &self,
    ) -> Option<(
        crate::lang_convert::LangConvertSettings,
        crate::lang_convert::LangConvertConfig,
    )> {
        let rev = self.revision();
        let mut cache = self
            .lang_convert_cache
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if let Some((cached_rev, entry)) = cache.as_ref() {
            if *cached_rev == rev {
                return entry.clone();
            }
        }
        let entry = if self.is_lang_convert_active() {
            let raw = self.settings("lang-convert");
            let settings = crate::lang_convert::parse_settings(raw.as_ref());
            let cfg = crate::lang_convert::LangConvertConfig::from_settings(&settings);
            Some((settings, cfg))
        } else {
            None
        };
        *cache = Some((rev, entry.clone()));
        entry
    }

    /// 若 `lang-convert` 插件已啟用且方向為簡轉繁，回傳對應轉換配置（含正式/日常寫法與個人詞庫）；否則回 `None`。
    pub fn lang_convert_active_config(&self) -> Option<crate::lang_convert::LangConvertConfig> {
        self.lang_convert_entry()
            .filter(|(settings, _)| settings.taiwan)
            .map(|(_, cfg)| cfg)
    }

    /// 目標 CLI 是否應依 `lang-convert` 插件設定自動轉換；未啟用或該 CLI 未開「发送前自动转换」時回 `None`。
    pub fn lang_convert_for(&self, agent: &str) -> Option<crate::lang_convert::LangConvertConfig> {
        if agent.is_empty() || agent == "shell" {
            return None;
        }
        self.lang_convert_entry()
            .filter(|(settings, _)| settings.should_convert(agent))
            .map(|(_, cfg)| cfg)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plugin(root: &Path, group: &str, id: &str, manifest: Value, files: &[(&str, &str)]) {
        let dir = root.join(group).join(id);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("plugin.json"), manifest.to_string()).unwrap();
        for (name, text) in files {
            let path = dir.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text).unwrap();
        }
    }

    fn manifest(id: &str, preinstalled: bool) -> Value {
        serde_json::json!({
            "id": id, "name": id, "version": "1.0.0", "apiVersion": API_VERSION,
            "license": "MIT", "entry": "dist/main.js", "permissions": [],
            "contributes": {}, "preinstalled": preinstalled
        })
    }

    fn entry(plugins: &Plugins, id: &str) -> Entry {
        plugins
            .list()
            .into_iter()
            .find(|entry| entry.manifest.id == id)
            .unwrap()
    }

    #[test]
    fn default_plugins_are_preinstalled_and_custom_ones_wait_to_be_installed() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        plugin(
            folder.path(),
            "default",
            "code-highlight",
            manifest("code-highlight", true),
            &[("dist/main.js", "export function activate() {}")],
        );
        plugin(
            folder.path(),
            "default",
            "unbuilt",
            manifest("unbuilt", true),
            &[],
        );
        plugin(
            folder.path(),
            "custom",
            "mine",
            manifest("mine", false),
            &[("dist/main.js", "x")],
        );
        plugin(
            folder.path(),
            "custom",
            "code-highlight",
            manifest("code-highlight", false),
            &[("dist/main.js", "x")],
        );
        fs::create_dir_all(folder.path().join("custom/broken")).unwrap();
        fs::write(folder.path().join("custom/broken/plugin.json"), "{").unwrap();
        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        let highlight = entry(&plugins, "code-highlight");
        assert!(highlight.group == "default" && highlight.installed && highlight.enabled);
        assert!(highlight.supported && highlight.problem.is_none());
        assert_eq!(highlight.hash.len(), 16);
        let unbuilt = entry(&plugins, "unbuilt");
        assert!(!unbuilt.supported && unbuilt.problem.unwrap().contains("建置"));
        let mine = entry(&plugins, "mine");
        assert!(
            mine.group == "custom" && !mine.installed && mine.supported,
            "放進來要裝了才執行"
        );
        assert!(entry(&plugins, "broken")
            .problem
            .unwrap()
            .contains("读不懂"));
        let shadowed = plugins
            .list()
            .into_iter()
            .find(|entry| entry.manifest.id == "code-highlight" && entry.group == "custom")
            .unwrap();
        assert!(shadowed.problem.unwrap().contains("同名"));
    }

    #[test]
    fn preinstalled_by_default_and_uninstall_sticks() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        plugin(
            folder.path(),
            "default",
            "diagrams",
            manifest("diagrams", true),
            &[("dist/main.js", "x")],
        );
        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(plugins.uninstall("diagrams").unwrap());
        assert!(!entry(&plugins, "diagrams").installed);
        let reopened = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(
            !entry(&reopened, "diagrams").installed,
            "卸載了就不再自動裝回去"
        );
        reopened.install("diagrams").unwrap();
        assert!(reopened.set_enabled("diagrams", false).unwrap());
        let again = entry(&reopened, "diagrams");
        assert!(again.installed && !again.enabled);
        assert!(reopened.install("nope").is_err());
    }

    #[test]
    fn files_stay_inside_the_plugin_and_are_typed() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        plugin(
            folder.path(),
            "default",
            "diagrams",
            manifest("diagrams", true),
            &[
                ("dist/main.js", "export {}"),
                ("dist/fonts/a.woff2", "font"),
                ("dist/run.sh", "echo"),
                ("node_modules/x/index.js", "x"),
            ],
        );
        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        let (bytes, kind) = plugins.file("diagrams", "dist/main.js").unwrap();
        assert_eq!(
            (bytes.as_slice(), kind),
            (&b"export {}"[..], "text/javascript; charset=utf-8")
        );
        assert_eq!(
            plugins.file("diagrams", "dist/fonts/a.woff2").unwrap().1,
            "font/woff2"
        );
        assert!(plugins.file("diagrams", "dist/run.sh").is_none());
        assert!(plugins.file("diagrams", "plugin.json").is_none());
        assert!(plugins
            .file("diagrams", "../diagrams/dist/main.js")
            .is_none());
        assert!(plugins
            .file("diagrams", "node_modules/x/index.js")
            .is_none());
        assert!(plugins.file("../etc", "passwd.js").is_none());
    }

    #[test]
    fn relative_folders_follow_the_working_directory() {
        let cwd = std::env::current_dir().unwrap();
        assert_eq!(resolve(Path::new("plugins")).unwrap(), cwd.join("plugins"));
        assert_eq!(
            resolve(Path::new("/srv/plugins")).unwrap(),
            Path::new("/srv/plugins")
        );
    }

    #[test]
    fn ids_cannot_escape_the_folder() {
        for bad in ["", "a", "../x", "a/b", "-a", "a-", "A", "a_b"] {
            assert!(!valid_id(bad), "{bad}");
        }
        assert!(valid_id("lang-convert"));
    }

    fn lang_convert_manifest() -> Value {
        serde_json::json!({
            "id": "lang-convert",
            "name": "语言转换",
            "version": "2.0.0",
            "apiVersion": API_VERSION,
            "license": "MIT",
            "entry": "dist/main.js",
            "permissions": [],
            "contributes": {},
            "preinstalled": true,
            "defaultEnabled": false
        })
    }

    fn setup_default_bundle(root: &Path) {
        plugin(
            root,
            "default",
            "code-highlight",
            manifest("code-highlight", true),
            &[("dist/main.js", "export {}")],
        );
        plugin(
            root,
            "default",
            "diagrams",
            manifest("diagrams", true),
            &[("dist/main.js", "export {}")],
        );
        plugin(
            root,
            "default",
            "lang-convert",
            lang_convert_manifest(),
            &[("dist/main.js", "export {}")],
        );
    }

    /// 依 `scripts/tap-code.sh install` 與 `main.rs` 首次啟動前建立的真實安裝資料目錄佈局。
    fn prepare_deploy_install_layout(data_dir: &Path) {
        for sub in [
            "plugins",
            "themes",
            "logs",
            "rewind-index",
            "replay",
            "connection-guidance",
            "tools",
        ] {
            fs::create_dir_all(data_dir.join(sub)).unwrap();
        }
        fs::write(data_dir.join("update-channel"), "preview\n").unwrap();
        let store = crate::storage::Store::open(data_dir).unwrap();
        assert!(store.bootstrap_token().unwrap().is_some());
        let _push = crate::push::Push::open(std::sync::Arc::new(store), None).unwrap();
    }

    #[test]
    fn fresh_install_with_deploy_layout_disables_lang_convert_and_writes_preview_off() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());
        prepare_deploy_install_layout(data.path());

        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        let lang = entry(&plugins, "lang-convert");
        assert!(
            lang.installed && !lang.enabled,
            "部署腳本建立的全新安裝應為已安裝、未啟用"
        );
        let fresh_settings = plugins.settings("lang-convert").unwrap();
        assert_eq!(
            fresh_settings.get("preview").and_then(Value::as_str),
            Some("0"),
            "全新安裝明確寫入 preview: 0，使新舊版用戶端一致讀到同步預覽關閉"
        );
        assert!(data.path().join("plugin-data").join(INIT_MARKER).is_file());
        // 其他預設插件維持已安裝、已啟用。
        assert!(entry(&plugins, "code-highlight").enabled);
        assert!(entry(&plugins, "diagrams").enabled);

        // 重新啟動服務後，未改動時仍維持未啟用與 preview: "0"。
        let reopened = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(entry(&reopened, "lang-convert").installed);
        assert!(!entry(&reopened, "lang-convert").enabled);
        assert_eq!(
            reopened
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );

        // 使用者手動啟用與停用後的狀態均完整保留。
        assert!(reopened.set_enabled("lang-convert", true).unwrap());
        let after_on = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(entry(&after_on, "lang-convert").enabled);

        assert!(after_on.set_enabled("lang-convert", false).unwrap());
        let after_off = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(entry(&after_off, "lang-convert").installed);
        assert!(!entry(&after_off, "lang-convert").enabled);
    }

    #[test]
    fn existing_deployment_without_saved_lang_convert_state_stays_enabled_with_preview_off() {
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());

        // 情境一：既有資料目錄已有其他插件狀態（或舊版已建立的 plugin-data/），但未存過 lang-convert 狀態與設定。
        let data = tempfile::tempdir().unwrap();
        write_json(
            &data.path().join("plugin-data/code-highlight/state.json"),
            &State {
                installed: true,
                enabled: false,
            },
        )
        .unwrap();
        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        let lang = entry(&plugins, "lang-convert");
        assert!(
            lang.installed && lang.enabled,
            "既有部署未改過設定時維持啟用"
        );
        assert!(
            !entry(&plugins, "code-highlight").enabled,
            "其他插件既有狀態保留"
        );
        let saved_settings = plugins.settings("lang-convert").unwrap();
        assert_eq!(
            saved_settings.get("preview").and_then(Value::as_str),
            Some("0"),
            "既有部署未存過 preview 時補寫關閉（只保留明確存過的選擇）"
        );

        // 使用者在既有部署升級後手動停用，再次重啟後維持停用。
        assert!(plugins.set_enabled("lang-convert", false).unwrap());
        let reopened = Plugins::open(data.path(), folder.path()).unwrap();
        assert!(!entry(&reopened, "lang-convert").enabled);

        // 情境二：既有部署以前已手動停用 lang-convert 或關閉同步預覽（preview: "0"），升級時不覆寫使用者選擇。
        let custom_data = tempfile::tempdir().unwrap();
        write_json(
            &custom_data
                .path()
                .join("plugin-data/lang-convert/state.json"),
            &State {
                installed: true,
                enabled: false,
            },
        )
        .unwrap();
        write_json(
            &custom_data
                .path()
                .join("plugin-data/lang-convert/settings.json"),
            &serde_json::json!({ "preview": "0", "style": "formal" }),
        )
        .unwrap();
        let preserved = Plugins::open(custom_data.path(), folder.path()).unwrap();
        assert!(!entry(&preserved, "lang-convert").enabled);
        let preserved_settings = preserved.settings("lang-convert").unwrap();
        assert_eq!(
            preserved_settings.get("preview").and_then(Value::as_str),
            Some("0")
        );
        assert_eq!(
            preserved_settings.get("style").and_then(Value::as_str),
            Some("formal")
        );
    }

    #[test]
    fn existing_deployment_keeps_only_explicit_preview_choice() {
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());
        let upgrade = |settings: Option<Value>| {
            let data = tempfile::tempdir().unwrap();
            // 既有部署：已有其他插件的狀態（舊版建立過 plugin-data/）。
            write_json(
                &data.path().join("plugin-data/code-highlight/state.json"),
                &State {
                    installed: true,
                    enabled: true,
                },
            )
            .unwrap();
            if let Some(settings) = settings {
                write_json(
                    &data.path().join("plugin-data/lang-convert/settings.json"),
                    &settings,
                )
                .unwrap();
            }
            let plugins = Plugins::open(data.path(), folder.path()).unwrap();
            let saved = plugins.settings("lang-convert").unwrap();
            (data, saved)
        };
        // 舊版用戶端開啟預覽後留下的空物件：與從未存過分不出來，照關閉處理。
        let (_empty, saved) = upgrade(Some(serde_json::json!({})));
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("0"));
        // 存過其他設定、沒有 preview 鍵：補寫關閉，其他設定照舊。
        let (_other, saved) = upgrade(Some(
            serde_json::json!({ "style": "formal", "personal": "[]" }),
        ));
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("0"));
        assert_eq!(saved.get("style").and_then(Value::as_str), Some("formal"));
        assert_eq!(saved.get("personal").and_then(Value::as_str), Some("[]"));
        // 明確存過開啟：保留。
        let (_on, saved) = upgrade(Some(serde_json::json!({ "preview": "1" })));
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("1"));
        // 從未存過任何設定（卸載保留資料後重裝被判成既有部署的情況）：關閉。
        let (data, saved) = upgrade(None);
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("0"));
        // 再次啟動不改寫：即使磁碟設定後續移除了 preview 鍵，重開後也不會重跑遷移補寫 "0"。
        let reopened = Plugins::open(data.path(), folder.path()).unwrap();
        assert_eq!(
            reopened
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );
        write_json(
            &data.path().join("plugin-data/lang-convert/settings.json"),
            &serde_json::json!({ "style": "formal" }),
        )
        .unwrap();
        let reopened_again = Plugins::open(data.path(), folder.path()).unwrap();
        let after_reopen = reopened_again.settings("lang-convert").unwrap();
        assert_eq!(after_reopen.get("preview"), None);
        assert_eq!(
            after_reopen.get("style").and_then(Value::as_str),
            Some("formal")
        );
    }

    #[test]
    fn lang_convert_save_settings_preserves_old_client_preview_enable() {
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());
        let data = tempfile::tempdir().unwrap();
        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        // 全新安裝初始化後已有明確的 preview: "0"。
        assert_eq!(
            plugins
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );

        // 1. 舊版用戶端開啟同步預覽時送來整份不含 preview 鍵的設定：後端改存明確的 preview: "1"，保留其他鍵。
        let old_client_enable: Map<String, Value> =
            serde_json::from_value(serde_json::json!({ "style": "formal" })).unwrap();
        plugins
            .save_settings("lang-convert", &old_client_enable)
            .unwrap();
        let saved = plugins.settings("lang-convert").unwrap();
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("1"));
        assert_eq!(saved.get("style").and_then(Value::as_str), Some("formal"));

        // 2. 新版用戶端明確關閉（送來 preview: "0"）：不受影響，照存 "0"。
        let explicit_off: Map<String, Value> =
            serde_json::from_value(serde_json::json!({ "style": "formal", "preview": "0" }))
                .unwrap();
        plugins
            .save_settings("lang-convert", &explicit_off)
            .unwrap();
        let saved = plugins.settings("lang-convert").unwrap();
        assert_eq!(saved.get("preview").and_then(Value::as_str), Some("0"));
        assert_eq!(saved.get("style").and_then(Value::as_str), Some("formal"));

        // 3. 原本不存在 preview 鍵時（例如尚未有 preview 紀錄的資料檔）：不憑空補寫 "1"。
        write_json(
            &data.path().join("plugin-data/lang-convert/settings.json"),
            &serde_json::json!({ "style": "everyday" }),
        )
        .unwrap();
        plugins
            .save_settings("lang-convert", &old_client_enable)
            .unwrap();
        let saved = plugins.settings("lang-convert").unwrap();
        assert_eq!(saved.get("preview"), None);
        assert_eq!(saved.get("style").and_then(Value::as_str), Some("formal"));

        // 4. 其他插件保存設定不受 lang-convert 特例影響。
        let other_before: Map<String, Value> =
            serde_json::from_value(serde_json::json!({ "preview": "0" })).unwrap();
        plugins
            .save_settings("code-highlight", &other_before)
            .unwrap();
        let other_after: Map<String, Value> =
            serde_json::from_value(serde_json::json!({ "theme": "dark" })).unwrap();
        plugins
            .save_settings("code-highlight", &other_after)
            .unwrap();
        let other_saved = plugins.settings("code-highlight").unwrap();
        assert_eq!(other_saved.get("preview"), None);
        assert_eq!(
            other_saved.get("theme").and_then(Value::as_str),
            Some("dark")
        );
    }

    #[test]
    fn existing_store_records_theme_data_and_non_empty_replay_are_detected() {
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());

        // 1. 無 plugin-data/，僅資料庫業務表已有紀錄（例如 servers 表）→ 判為既有部署。
        let db_business = tempfile::tempdir().unwrap();
        {
            let store = crate::storage::Store::open(db_business.path()).unwrap();
            store
                .put_server("srv-1", r#"{"name":"nas"}"#, "secret")
                .unwrap();
        }
        let p_business = Plugins::open(db_business.path(), folder.path()).unwrap();
        assert!(entry(&p_business, "lang-convert").enabled);
        assert_eq!(
            p_business
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );

        // 2. 無 plugin-data/，僅 settings 表含有非啟動自動產生的設定鍵 → 判為既有部署。
        let db_settings = tempfile::tempdir().unwrap();
        {
            let store = crate::storage::Store::open(db_settings.path()).unwrap();
            store
                .set_setting("system.identity", Some("my-host"))
                .unwrap();
        }
        let p_settings = Plugins::open(db_settings.path(), folder.path()).unwrap();
        assert!(entry(&p_settings, "lang-convert").enabled);

        // 3. 僅有 theme-data/ 目錄 → 判為既有部署。
        let theme_only = tempfile::tempdir().unwrap();
        fs::create_dir_all(theme_only.path().join("theme-data")).unwrap();
        let p_theme = Plugins::open(theme_only.path(), folder.path()).unwrap();
        assert!(entry(&p_theme, "lang-convert").enabled);

        // 4. 僅有非空 replay/ 目錄 → 判為既有部署。
        let replay_only = tempfile::tempdir().unwrap();
        fs::create_dir_all(replay_only.path().join("replay")).unwrap();
        fs::write(replay_only.path().join("replay/s1.bin"), b"tty").unwrap();
        let p_replay = Plugins::open(replay_only.path(), folder.path()).unwrap();
        assert!(entry(&p_replay, "lang-convert").enabled);
    }

    #[test]
    fn existing_uninstalled_lang_convert_stays_uninstalled_after_upgrade() {
        let folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());
        let data = tempfile::tempdir().unwrap();
        write_json(
            &data.path().join("plugin-data/lang-convert/state.json"),
            &State {
                installed: false,
                enabled: false,
            },
        )
        .unwrap();

        let plugins = Plugins::open(data.path(), folder.path()).unwrap();
        let lang = entry(&plugins, "lang-convert");
        assert!(
            !lang.installed && !lang.enabled,
            "既有部署已卸載的 lang-convert 升級後維持未安裝"
        );
    }

    #[test]
    fn migration_or_marker_or_missing_bundle_failures_retry_without_flipping_fresh_to_existing() {
        let folder = tempfile::tempdir().unwrap();
        let themes_folder = tempfile::tempdir().unwrap();
        setup_default_bundle(folder.path());

        // 1. 既有部署遷移寫入失敗時：先落盤 mode=existing, completed=false，問題排除後下次啟動重試完成遷移。
        let mig_fail = tempfile::tempdir().unwrap();
        write_json(
            &mig_fail
                .path()
                .join("plugin-data/code-highlight/state.json"),
            &State {
                installed: true,
                enabled: true,
            },
        )
        .unwrap();
        let blocker = mig_fail.path().join("plugin-data/lang-convert");
        fs::write(&blocker, "not-a-dir").unwrap();
        let first = Plugins::open(mig_fail.path(), folder.path()).unwrap();
        let pending_record: InitRecord = serde_json::from_slice(
            &fs::read(mig_fail.path().join("plugin-data").join(INIT_MARKER)).unwrap(),
        )
        .unwrap();
        assert_eq!(pending_record.mode, Some(InstallMode::Existing));
        assert!(
            !pending_record.completed,
            "遷移寫入失敗時 completed 必須為 false"
        );
        drop(first);

        fs::remove_file(&blocker).unwrap();
        let retried = Plugins::open(mig_fail.path(), folder.path()).unwrap();
        assert!(entry(&retried, "lang-convert").enabled);
        assert_eq!(
            retried
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );
        let done_record: InitRecord = serde_json::from_slice(
            &fs::read(mig_fail.path().join("plugin-data").join(INIT_MARKER)).unwrap(),
        )
        .unwrap();
        assert!(done_record.completed);

        // 2. 全新安裝首次啟動 --plugins-dir 設錯找不到 lang-convert，緊接著 Themes::open 建立 theme-data/
        //    且使用者登入寫入 public_origin：由於首次已落盤 mode=fresh，第二次修正路徑啟動時仍判為全新安裝。
        let wrong_bundle = tempfile::tempdir().unwrap();
        let fresh_missing = tempfile::tempdir().unwrap();
        prepare_deploy_install_layout(fresh_missing.path());
        let _ = Plugins::open(fresh_missing.path(), wrong_bundle.path()).unwrap();
        let _ = crate::themes::Themes::open(fresh_missing.path(), themes_folder.path()).unwrap();
        assert!(fresh_missing.path().join("theme-data").is_dir());
        {
            let store = crate::storage::Store::open(fresh_missing.path()).unwrap();
            store
                .set_setting("public_origin", Some("https://tap.example.com"))
                .unwrap();
        }
        let fixed = Plugins::open(fresh_missing.path(), folder.path()).unwrap();
        assert!(
            !entry(&fixed, "lang-convert").enabled,
            "即使已有 theme-data/ 與登入設定，修正 --plugins-dir 後第二次啟動仍為全新安裝（未啟用）"
        );
        assert_eq!(
            fixed
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );

        // 3. 全新安裝首次啟動時 lang-convert 子檔案寫入失敗，緊接著 Themes::open 建立 theme-data/：
        //    排除寫入阻擋後第二次啟動仍依 mode=fresh 完成全新初始化，不會改判為既有部署。
        let fresh_write_fail = tempfile::tempdir().unwrap();
        prepare_deploy_install_layout(fresh_write_fail.path());
        let fresh_record_check = {
            // 先觸發一次找不到插件以建立 plugin-data/ 與 mode=fresh 判定紀錄，再注入 lang-convert 寫入阻擋測試寫入失敗重試。
            let _ = Plugins::open(fresh_write_fail.path(), wrong_bundle.path()).unwrap();
            let fresh_blocker = fresh_write_fail.path().join("plugin-data/lang-convert");
            fs::write(&fresh_blocker, "not-a-dir").unwrap();
            let _ = Plugins::open(fresh_write_fail.path(), folder.path()).unwrap();
            let _ =
                crate::themes::Themes::open(fresh_write_fail.path(), themes_folder.path()).unwrap();
            fs::remove_file(&fresh_blocker).unwrap();
            Plugins::open(fresh_write_fail.path(), folder.path()).unwrap()
        };
        assert!(!entry(&fresh_record_check, "lang-convert").enabled);
        assert_eq!(
            fresh_record_check
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );

        // 4. 全新安裝僅初始化標記 .initialized 寫入失敗，緊接著 Themes::open 建立 theme-data/：
        //    不阻斷啟動，且第二次啟動（無論標記阻擋仍在或已排除）仍維持全新安裝的未啟用與 preview: "0"。
        let marker_fail = tempfile::tempdir().unwrap();
        prepare_deploy_install_layout(marker_fail.path());
        let marker_blocker = marker_fail.path().join("plugin-data").join(INIT_MARKER);
        fs::create_dir_all(&marker_blocker).unwrap();
        let first_open = Plugins::open(marker_fail.path(), folder.path()).unwrap();
        assert!(!entry(&first_open, "lang-convert").enabled);
        let _ = crate::themes::Themes::open(marker_fail.path(), themes_folder.path()).unwrap();
        assert!(marker_fail.path().join("theme-data").is_dir());

        // 第二次啟動（阻擋仍在）與第三次啟動（阻擋已移除）均維持未啟用與 preview: "0"。
        let second_open = Plugins::open(marker_fail.path(), folder.path()).unwrap();
        assert!(!entry(&second_open, "lang-convert").enabled);
        assert_eq!(
            second_open
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );
        fs::remove_dir(&marker_blocker).unwrap();
        let third_open = Plugins::open(marker_fail.path(), folder.path()).unwrap();
        assert!(!entry(&third_open, "lang-convert").enabled);
        assert_eq!(
            third_open
                .settings("lang-convert")
                .unwrap()
                .get("preview")
                .and_then(Value::as_str),
            Some("0")
        );
    }
}
