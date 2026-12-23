//! 原生 CLI 的本機資料：各 CLI 的設定目錄與紀錄外掛（[`Native::harness`]，見 harness/），
//! 以及尋找 CLI 執行檔用的家目錄與 PATH。只讀取、不修改任何原生檔案；
//! 這些位置在啟動時解析一次，測試可注入暫存目錄而不必改動環境變數。

use crate::{
    agents, browse,
    harness::{Harness, Harnesses},
    history,
};
use std::{
    collections::HashMap,
    ffi::OsString,
    fs::Metadata,
    path::{Path, PathBuf},
    sync::RwLock,
    time::UNIX_EPOCH,
};
use uuid::Uuid;

pub struct Native {
    pub claude_dir: PathBuf,
    pub codex_dir: PathBuf,
    /// Antigravity CLI 自己的設定與對話資料。
    pub agy_dir: PathBuf,
    /// 服務使用者的家目錄；用來尋找 nvm 等安裝的 CLI 與建議專案資料夾。
    pub home: Option<PathBuf>,
    /// 服務啟動時的 XDG_CONFIG_HOME；部分 CLI 的快取檔位於此目錄下。
    pub xdg_config_home: Option<PathBuf>,
    /// 服務啟動時的 PATH。
    pub path: Option<OsString>,
    /// 是否允許讀取宿主機即時環境變數與登錄檔 `Path`（僅 `Native::from_env` 開啟；測試建構維持 `false` 以完全隔離）。
    pub live_env: bool,
    /// Tap-Code 自己下載的工具放在哪裡（資料目錄的 tools/，見 agents/install.rs）。
    pub tools: Option<PathBuf>,
    /// Tap-Code 帳號資料根目錄（`<data_dir>/accounts`），供外掛查找獨立設定檔目錄的摘要資料庫。
    pub accounts_root: Option<PathBuf>,
    /// 各 CLI 目前啟用中的獨立設定檔目錄（鍵為 CLI ID；`None` 或未收錄代表使用預設原生目錄）。
    active_profiles: RwLock<HashMap<String, PathBuf>>,
    /// 各 CLI 目前啟用中帳號的顯示名稱（供設定頁編輯 settings.json 時標示所屬帳號）。
    active_profile_labels: RwLock<HashMap<String, String>>,
    /// 各 CLI 的紀錄外掛（讀對話紀錄、看忙閒…）。
    pub harnesses: Harnesses,
    pub(crate) history: history::Cache,
    pub(crate) suggest: browse::Cache,
}

impl Native {
    pub fn new(claude_dir: PathBuf, codex_dir: PathBuf) -> Self {
        let agy_dir = claude_dir
            .parent()
            .unwrap_or_else(|| std::path::Path::new(""))
            .join(".gemini/antigravity-cli");
        Self {
            harnesses: Harnesses::new(&claude_dir, &codex_dir).with_agy(&agy_dir),
            claude_dir,
            codex_dir,
            agy_dir,
            home: None,
            xdg_config_home: None,
            path: None,
            live_env: false,
            tools: None,
            accounts_root: None,
            active_profiles: RwLock::new(HashMap::new()),
            active_profile_labels: RwLock::new(HashMap::new()),
            history: history::Cache::default(),
            suggest: browse::Cache::default(),
        }
    }

    /// 注入 Antigravity 的原生資料目錄，測試不必碰服務使用者的設定。
    pub fn with_agy_dir(mut self, agy_dir: PathBuf) -> Self {
        let profiles = self.accounts_root.as_deref().map(|root| root.join("agy"));
        self.harnesses = Harnesses::new(&self.claude_dir, &self.codex_dir)
            .with_agy_profiles(&agy_dir, profiles.as_deref());
        self.agy_dir = agy_dir;
        self
    }

    /// 注入帳號資料根目錄（`<data_dir>/accounts`），讓外掛可讀取各獨立設定檔目錄的摘要資料庫。
    pub fn with_accounts_root(mut self, root: PathBuf) -> Self {
        let profiles = root.join("agy");
        self.harnesses = Harnesses::new(&self.claude_dir, &self.codex_dir)
            .with_agy_profiles(&self.agy_dir, Some(&profiles));
        self.accounts_root = Some(root);
        self
    }

    /// 讀取指定 CLI 目前啟用的獨立設定檔目錄；回傳 `None` 代表使用預設原生目錄。
    pub fn active_profile_dir(&self, cli: &str) -> Option<PathBuf> {
        self.active_profiles
            .read()
            .unwrap_or_else(|error| error.into_inner())
            .get(cli)
            .cloned()
    }

    /// 更新指定 CLI 目前啟用的獨立設定檔目錄與顯示名稱（`dir: None` 切回預設原生目錄）。
    pub fn set_active_profile(&self, cli: &str, dir: Option<PathBuf>, label: Option<String>) {
        {
            let mut map = self
                .active_profiles
                .write()
                .unwrap_or_else(|error| error.into_inner());
            match dir {
                Some(path) => {
                    map.insert(cli.to_string(), path);
                }
                None => {
                    map.remove(cli);
                }
            }
        }
        {
            let mut labels = self
                .active_profile_labels
                .write()
                .unwrap_or_else(|error| error.into_inner());
            match label.filter(|s| !s.trim().is_empty()) {
                Some(name) => {
                    labels.insert(cli.to_string(), name);
                }
                None => {
                    labels.remove(cli);
                }
            }
        }
    }

    /// 更新指定 CLI 目前啟用的獨立設定檔目錄（`None` 切回預設原生目錄）。
    pub fn set_active_profile_dir(&self, cli: &str, dir: Option<PathBuf>) {
        let mut map = self
            .active_profiles
            .write()
            .unwrap_or_else(|error| error.into_inner());
        match dir {
            Some(path) => {
                map.insert(cli.to_string(), path);
            }
            None => {
                map.remove(cli);
            }
        }
    }

    /// 讀取指定 CLI 目前啟用中帳號的顯示名稱（尚未設定帳號時為 `None`）。
    pub fn active_profile_label(&self, cli: &str) -> Option<String> {
        self.active_profile_labels
            .read()
            .unwrap_or_else(|error| error.into_inner())
            .get(cli)
            .cloned()
    }

    /// 取得指定 CLI 的獨立設定檔目錄列表根路徑（若已注入 `accounts_root`）。
    pub fn cli_accounts_dir(&self, cli: &str) -> Option<PathBuf> {
        self.accounts_root.as_deref().map(|root| root.join(cli))
    }

    /// 統一計算指定 CLI 某個獨立帳號的設定檔目錄路徑（`<accounts_root>/<cli>/<account_id>/profile`）。
    pub fn profile_dir_for(&self, cli: &str, account_id: &str) -> Option<PathBuf> {
        self.cli_accounts_dir(cli)
            .map(|dir| dir.join(account_id).join("profile"))
    }

    /// 以目前設定檔目錄覆寫檢查指定路徑是否存在。
    pub fn has_accounts_root(&self) -> Option<&Path> {
        self.accounts_root.as_deref()
    }

    /// 指定尋找執行檔用的家目錄與 PATH（重設 `live_env` 為 `false`，確保測試不讀宿主機環境變數或登錄檔）。
    pub fn with_search(mut self, home: Option<PathBuf>, path: Option<OsString>) -> Self {
        self.home = home;
        self.path = path;
        self.live_env = false;
        self
    }

    /// 注入 XDG_CONFIG_HOME，讓測試可完全隔離使用者的 XDG 設定與快取目錄。
    pub fn with_xdg_config_home(mut self, dir: Option<PathBuf>) -> Self {
        self.xdg_config_home = dir;
        self
    }

    /// 解析有效的 XDG 設定根目錄：優先採用顯式 XDG_CONFIG_HOME，否則落回 `<home>/.config`。
    pub fn config_home(&self) -> Option<PathBuf> {
        self.xdg_config_home
            .clone()
            .or_else(|| self.home.as_ref().map(|home| home.join(".config")))
    }

    /// Tap-Code 自己下載的工具放在 `tools`（資料目錄的 tools/）。
    pub fn with_tools(mut self, tools: PathBuf) -> Self {
        self.tools = Some(tools);
        self
    }

    /// Tap-Code 自己下載的 Node.js（tools/node，連到 node-<版本>）。
    pub fn node_home(&self) -> Option<PathBuf> {
        self.tools.as_ref().map(|tools| tools.join("node"))
    }

    /// CLI 執行檔的搜尋清單；nvm 等目錄可能在執行期間才安裝，因此每次重新整理。Tap-Code 自己下載的 Node.js
    /// 排在最前面：要它是因為系統的 Node 沒有或太舊，npm 裝在它底下的 CLI 也照它跑。
    pub fn search_list(&self) -> Vec<PathBuf> {
        let managed = self
            .node_home()
            .map(|node| {
                if cfg!(windows) {
                    node
                } else {
                    node.join("bin")
                }
            })
            .filter(|bin| bin.is_dir());
        managed
            .into_iter()
            .chain(agents::search_list_with_native(self))
            .collect()
    }

    /// 依 CLI 自己的規則解析：`CLAUDE_CONFIG_DIR`／`CODEX_HOME`，否則使用家目錄下的預設位置。
    pub fn from_env() -> Self {
        let configured = |name: &str| {
            std::env::var_os(name)
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
        };
        let home = cli_home(cfg!(windows), configured("HOME"), configured("USERPROFILE"));
        let base = home.clone().unwrap_or_default();
        // https://code.claude.com/docs/en/setup
        // https://learn.chatgpt.com/docs/config-file/environment-variables.md
        let mut native = Self::new(
            configured("CLAUDE_CONFIG_DIR").unwrap_or_else(|| base.join(".claude")),
            configured("CODEX_HOME").unwrap_or_else(|| base.join(".codex")),
        )
        // 官方只列 ~/.gemini/antigravity-cli，Windows 展開後的位置尚待實機核對。
        .with_agy_dir(base.join(".gemini").join("antigravity-cli"))
        .with_search(home, std::env::var_os("PATH"))
        .with_xdg_config_home(configured("XDG_CONFIG_HOME"));
        native.live_env = true;
        native
    }

    /// Claude Code 的專案目錄（建議專案資料夾時看最近用過哪些，見 browse.rs）。
    pub fn projects_dir(&self) -> PathBuf {
        self.claude_dir.join("projects")
    }

    /// 會話記的 CLI 的紀錄外掛；讀不到紀錄的 CLI（終端、加進來的其他 CLI）沒有。
    pub fn harness(&self, agent: &str) -> Option<&dyn Harness> {
        self.harnesses.of(agent)
    }
}

/// 使用者的家目錄，跟各 CLI 找設定目錄用同一個規則（Windows 先看 `USERPROFILE`，見 `cli_home`）。
pub fn user_home() -> Option<PathBuf> {
    let configured = |name: &str| {
        std::env::var_os(name)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
    };
    cli_home(cfg!(windows), configured("HOME"), configured("USERPROFILE"))
}

fn cli_home(windows: bool, home: Option<PathBuf>, profile: Option<PathBuf>) -> Option<PathBuf> {
    if windows {
        profile.or_else(|| home.filter(|p| p.to_str().is_some_and(crate::winpath::is_absolute)))
    } else {
        home.or(profile)
    }
}

/// Claude Code 的專案目錄名稱：絕對路徑中非英數字元一律換成 `-`。
/// https://code.claude.com/docs/en/sessions#where-transcripts-are-stored
pub fn encode_cwd(path: &str) -> String {
    crate::winpath::strip_verbatim(path)
        .chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() {
                character
            } else {
                '-'
            }
        })
        .collect()
}

pub fn session_uuid(value: &str) -> Option<String> {
    if value.len() != 36 {
        return None;
    }
    Uuid::try_parse(value).ok().map(|uuid| uuid.to_string())
}

pub(crate) fn modified_ms(metadata: &Metadata) -> Option<u64> {
    let modified = metadata.modified().ok()?;
    Some(modified.duration_since(UNIX_EPOCH).ok()?.as_millis() as u64)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";

    #[test]
    fn windows_prefers_userprofile_and_encodes_claude_project_paths() {
        let bash = Some(PathBuf::from("/c/Users/demo"));
        let profile = Some(PathBuf::from(r"C:\Users\demo"));
        assert_eq!(cli_home(true, bash.clone(), profile.clone()), profile);
        assert_eq!(cli_home(true, bash.clone(), None), None);
        assert_eq!(cli_home(false, bash.clone(), profile), bash);
        assert_eq!(encode_cwd(r"C:\x\y"), "C--x-y");
        assert_eq!(encode_cwd(r"\\?\C:\x\y"), "C--x-y");
        assert_eq!(encode_cwd("C:/x/y"), "C--x-y");
    }

    #[test]
    fn antigravity_data_can_be_isolated_without_changing_other_cli_directories() {
        let root = tempfile::tempdir().unwrap();
        let claude = root.path().join(".claude");
        let codex = root.path().join(".codex");
        let native = Native::new(claude.clone(), codex.clone());
        assert_eq!(native.agy_dir, root.path().join(".gemini/antigravity-cli"));
        let isolated = root.path().join("isolated-agy");
        let native = native.with_agy_dir(isolated.clone());
        assert_eq!(native.agy_dir, isolated);
        assert_eq!(native.claude_dir, claude);
        assert_eq!(native.codex_dir, codex);
        assert!(native.harness("agy").is_some());
        assert!(native.harness("claude").is_some());
        assert!(native.harness("codex").is_some());
    }

    #[test]
    fn project_directory_names_follow_claude_encoding() {
        assert_eq!(encode_cwd("/srv/projects/demo"), "-srv-projects-demo");
        assert_eq!(encode_cwd("/root/.local/share"), "-root--local-share");
        assert_eq!(encode_cwd("/srv/專案 1"), "-srv----1");
        assert_eq!(session_uuid(ID).as_deref(), Some(ID));
        assert!(session_uuid("0b5c4a8e5d554c1d9a392f1f0e3b7a11").is_none());
    }

    #[test]
    fn live_env_is_enabled_only_for_from_env_and_cleared_by_with_search() {
        let root = tempfile::tempdir().unwrap();
        let plain = Native::new(root.path().join(".claude"), root.path().join(".codex"));
        assert!(!plain.live_env);
        let isolated = plain.with_search(Some(root.path().to_path_buf()), None);
        assert!(!isolated.live_env);
        let live = Native::from_env();
        assert!(live.live_env);
        let overridden = live.with_search(Some(root.path().to_path_buf()), None);
        assert!(!overridden.live_env);
    }
}
