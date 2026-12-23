//! 主題（docs/extensions/themes.md）：一個主題是一個資料夾，`theme.json` 加上選用的樣式檔、字體與圖檔，
//! 只有資料、不含程式。這裡負責列出兩個來源的主題、記住裝了沒與啟用沒、提供主題的檔案。
//!
//! 清單的內容、設計變數與樣式的驗證在前端套用時做（`scripts/theme-check/themeCheck.ts`，
//! `scripts/ext-check.mjs` 也用同一份），伺服器只擋看得出的問題：清單讀不懂、id 跟資料夾不符、
//! 檔案的種類與大小。
//!
//! - 官方：服務工作目錄的 `themes/`（`--themes-dir`），隨部署更新，在主題商店裝了才能選。
//! - 自己裝的：`<data-dir>/themes`，部署不會蓋掉，放進去就算裝了。同一個 id 以官方的為準。
//!
//! 裝了沒、啟用沒存在 `<data-dir>/theme-data/<id>/state.json`；以前的主題是插件，狀態在
//! `plugin-data/<id>/state.json`，還沒有新的狀態時照舊的。

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
};

const MANIFEST: &str = "theme.json";
/// 整個資料夾最大多少。
const FOLDER_LIMIT: u64 = 2 * 1024 * 1024;
/// 樣式檔最大多少。
const CSS_LIMIT: u64 = 64 * 1024;
/// 每個字體、圖檔最大多少。
const FILE_LIMIT: u64 = 512 * 1024;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
struct State {
    installed: bool,
    enabled: bool,
}

/// 主題商店的一項。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub id: String,
    /// 在哪個子資料夾：`default`（預設主題）或 `custom`（自己做的）。
    pub group: &'static str,
    /// theme.json 照原樣；讀不懂時沒有。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub manifest: Option<Value>,
    pub installed: bool,
    pub enabled: bool,
    /// 伺服器看得出的問題；有問題的主題不能選用。
    pub problems: Vec<String>,
    /// 檔案內容的雜湊：任何一個檔案變了就跟著變（前端照它重新載入，S-11 也照它發現被改過）。
    pub hash: String,
}

/// 主題資料夾裡的兩個子資料夾：預設主題、自己做的主題。
const GROUPS: [&str; 2] = ["default", "custom"];

pub struct Themes {
    /// 主題的資料夾（絕對路徑）。
    root: PathBuf,
    /// 設定頁顯示的位置：照設定寫的（預設 themes）。
    shown: String,
    data: PathBuf,
    legacy: PathBuf,
    /// 純內核未建立 `<release>/themes/custom` 符號連結時，直接讀取 `<data_dir>/themes`。
    custom_fallback: PathBuf,
    /// 動態掛載的網頁端資源包（優先使用其 `themes/default`）。
    hosted_web: Option<Arc<crate::app_site::HostedWeb>>,
    lock: Mutex<()>,
    /// 安裝、啟用一變就加一：工作區事件據此通知每台裝置重新讀取。
    revision: AtomicU64,
}

/// 主題的 id：小寫英文、數字與連字號，2–40 個字，不以連字號開頭或結尾。
pub fn valid_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    (2..=40).contains(&bytes.len())
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
        && bytes[0] != b'-'
        && bytes[bytes.len() - 1] != b'-'
        && !matches!(id, "light" | "dark" | "system")
}

/// 主題資料夾裡的一個檔案能不能收、能不能提供：種類、位置與大小上限。
fn allowed(relative: &str) -> Option<(&'static str, u64)> {
    let name_ok = |name: &str| {
        let mut chars = name.chars();
        chars
            .next()
            .is_some_and(|first| first.is_ascii_alphanumeric())
            && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    };
    let (folder, name) = match relative.split_once('/') {
        Some((folder, name)) if !name.contains('/') => (Some(folder), name),
        Some(_) => return None,
        None => (None, relative),
    };
    if !name_ok(name) {
        return None;
    }
    let extension = name
        .rsplit_once('.')
        .map(|(_, ext)| ext.to_ascii_lowercase());
    match (folder, extension.as_deref()) {
        (None, Some("css")) => Some(("text/css; charset=utf-8", CSS_LIMIT)),
        (Some("fonts"), Some("woff2")) => Some(("font/woff2", FILE_LIMIT)),
        (Some("assets"), Some("png")) => Some(("image/png", FILE_LIMIT)),
        (Some("assets"), Some("webp")) => Some(("image/webp", FILE_LIMIT)),
        (Some("assets"), Some("jpg" | "jpeg")) => Some(("image/jpeg", FILE_LIMIT)),
        (Some("assets"), Some("svg")) => Some(("image/svg+xml", FILE_LIMIT)),
        _ => None,
    }
}

/// 只收、不提供的檔案（說明與授權）。
fn documentation(relative: &str) -> bool {
    matches!(
        relative,
        MANIFEST | "README.md" | "LICENSE" | "LICENSE.md" | "LICENSE.txt" | "REQUEST.md"
    )
}

/// 看過一個主題資料夾：清單、問題、雜湊。
fn inspect(dir: &Path, id: &str) -> (Option<Value>, Vec<String>, String) {
    let mut problems = Vec::new();
    let mut files: Vec<(String, PathBuf)> = Vec::new();
    let mut total = 0u64;
    let mut visit = |folder: &Path, prefix: &str, problems: &mut Vec<String>| {
        let Ok(entries) = fs::read_dir(folder) else {
            return Vec::new();
        };
        let mut subfolders = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let relative = format!("{prefix}{name}");
            let Ok(meta) = fs::symlink_metadata(entry.path()) else {
                continue;
            };
            if name.starts_with('.') {
                problems.push(format!("不能有隐藏的文件：{relative}"));
            } else if meta.file_type().is_symlink() {
                problems.push(format!("不能有符号链接：{relative}"));
            } else if meta.is_dir() {
                if prefix.is_empty() && matches!(name.as_str(), "fonts" | "assets") {
                    subfolders.push((entry.path(), format!("{name}/")));
                } else {
                    problems.push(format!("不认得的文件夹：{relative}"));
                }
            } else if let Some((_, limit)) = allowed(&relative) {
                if meta.len() > limit {
                    problems.push(format!("{relative} 太大（上限 {} KB）", limit / 1024));
                }
                total += meta.len();
                files.push((relative, entry.path()));
            } else if documentation(&relative) {
                total += meta.len();
                files.push((relative, entry.path()));
            } else {
                problems.push(format!("不认得的文件：{relative}"));
            }
        }
        subfolders
    };
    for (folder, prefix) in visit(dir, "", &mut problems) {
        visit(&folder, &prefix, &mut problems);
    }
    if total > FOLDER_LIMIT {
        problems.push(format!("整个文件夹超过 {} MB", FOLDER_LIMIT / 1024 / 1024));
    }
    files.sort();
    let mut hasher = Sha256::new();
    for (relative, path) in &files {
        hasher.update(relative.as_bytes());
        hasher.update([0]);
        hasher.update(fs::read(path).unwrap_or_default());
        hasher.update([0]);
    }
    let hash: String = hasher
        .finalize()
        .iter()
        .take(8)
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let manifest = match fs::read(dir.join(MANIFEST)) {
        Err(_) => {
            problems.push("缺少 theme.json".into());
            None
        }
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Err(error) => {
                problems.push(format!("theme.json 读不懂：{error}"));
                None
            }
            Ok(value) => {
                if value["id"].as_str() != Some(id) {
                    problems.push(format!("theme.json 的 id 必须是文件夹的名称 {id}"));
                }
                if let Some(css) = value["css"].as_str() {
                    if allowed(css).is_none_or(|(kind, _)| !kind.starts_with("text/css")) {
                        problems.push(format!("css 只能是这个文件夹里的 .css 文件：{css}"));
                    } else if !dir.join(css).is_file() {
                        problems.push(format!("找不到 {css}"));
                    }
                }
                Some(value)
            }
        },
    };
    (manifest, problems, hash)
}

fn resolve(dir: &Path) -> std::io::Result<PathBuf> {
    Ok(if dir.is_absolute() {
        dir.to_path_buf()
    } else {
        std::env::current_dir()?.join(dir)
    })
}

impl Themes {
    /// `themes_dir` 是主題的資料夾（相對路徑對著服務的工作目錄；正式環境就是倉庫的 themes/）：
    /// 預設主題在 `default/<id>/`，自己做的在 `custom/<id>/`。官方的只有浅色與深色，寫在前端
    /// 程式碼裡，不在這裡。裝了沒、啟用沒存在 `<data_dir>/theme-data`。
    pub fn open(data_dir: &Path, themes_dir: &Path) -> std::io::Result<Self> {
        Self::open_with_hosted_web(data_dir, themes_dir, None)
    }

    pub fn open_with_hosted_web(
        data_dir: &Path,
        themes_dir: &Path,
        hosted_web: Option<Arc<crate::app_site::HostedWeb>>,
    ) -> std::io::Result<Self> {
        let themes = Self {
            root: resolve(themes_dir)?,
            shown: themes_dir.to_string_lossy().into_owned(),
            data: data_dir.join("theme-data"),
            legacy: data_dir.join("plugin-data"),
            custom_fallback: data_dir.join("themes"),
            hosted_web,
            lock: Mutex::new(()),
            revision: AtomicU64::new(0),
        };
        fs::create_dir_all(&themes.data)?;
        Ok(themes)
    }

    pub(crate) fn notify_changed(&self) {
        self.changed();
    }

    pub fn revision(&self) -> u64 {
        self.revision
            .load(Ordering::Relaxed)
            .wrapping_add(self.hosted_web.as_ref().map_or(0, |hw| hw.revision()))
    }

    fn changed(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
    }

    /// 主題的資料夾：照設定寫的（預設相對路徑 themes）。
    pub fn folder(&self) -> &str {
        &self.shown
    }

    /// 主題的資料夾的絕對路徑。
    pub fn path(&self) -> &Path {
        &self.root
    }

    fn group_dir(&self, group: &'static str) -> PathBuf {
        match group {
            // 目前提供的網頁包帶的 → 設定的資料夾（開發環境、過渡格式的發佈包）→ 上次桌面用戶端掛上時保存的一份
            // （macOS、Windows 關掉桌面用戶端後原生 App 仍有預設主題）。
            "default" => {
                let configured = self.root.join("default");
                self.hosted_web
                    .as_ref()
                    .and_then(|hw| hw.active())
                    .and_then(|b| b.themes_default_dir.clone())
                    .filter(|dir| dir.is_dir())
                    .or_else(|| configured.is_dir().then(|| configured.clone()))
                    .or_else(|| {
                        self.hosted_web
                            .as_ref()
                            .and_then(|hw| hw.persisted_default_dir("themes"))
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

    /// 資料夾裡的主題：(id, 路徑, 子資料夾)，預設的在前，各自照名稱排序。`.`、`_` 開頭的不算。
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

    /// 裝了沒、啟用沒；以前是主題插件時的狀態照舊算。沒有紀錄的主題是還沒裝。
    fn state(&self, id: &str) -> State {
        let read = |root: &Path| {
            fs::read(root.join(id).join("state.json"))
                .ok()
                .and_then(|bytes| serde_json::from_slice::<State>(&bytes).ok())
        };
        read(&self.data)
            .or_else(|| read(&self.legacy))
            .unwrap_or(State {
                installed: false,
                enabled: true,
            })
    }

    fn save_state(&self, id: &str, state: State) -> std::io::Result<()> {
        let dir = self.data.join(id);
        fs::create_dir_all(&dir)?;
        let temporary = dir.join("state.json.tmp");
        fs::write(&temporary, serde_json::to_vec_pretty(&state)?)?;
        fs::rename(&temporary, dir.join("state.json"))
    }

    pub fn list(&self) -> Vec<Entry> {
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let mut seen = std::collections::HashSet::new();
        self.folders()
            .into_iter()
            .map(|(id, path, group)| {
                let (manifest, mut problems, hash) = inspect(&path, &id);
                if !valid_id(&id) {
                    problems.insert(
                        0,
                        "文件夹名称不是合法的 id（小写英文、数字与连字号，2–40 个字）".into(),
                    );
                }
                if !seen.insert(id.clone()) {
                    problems.insert(0, "跟默认主题同名，没有使用".into());
                }
                let state = self.state(&id);
                Entry {
                    id,
                    group,
                    manifest,
                    installed: state.installed,
                    enabled: state.enabled,
                    problems,
                    hash,
                }
            })
            .collect()
    }

    /// 主題的資料夾（同名時用預設的那一份）；id 不合法或沒有這個主題時是 None。
    fn locate(&self, id: &str) -> Option<PathBuf> {
        if !valid_id(id) {
            return None;
        }
        GROUPS
            .iter()
            .map(|group| self.group_dir(group).join(id))
            .find(|path| path.is_dir())
    }

    pub fn install(&self, id: &str) -> Result<(), String> {
        let path = self.locate(id).ok_or("没有这个主题")?;
        let (_, problems, _) = inspect(&path, id);
        if let Some(problem) = problems.first() {
            return Err(format!("这个主题有问题，不能安装：{problem}"));
        }
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        self.save_state(
            id,
            State {
                installed: true,
                enabled: true,
            },
        )
        .map_err(|error| error.to_string())?;
        self.changed();
        Ok(())
    }

    /// 卸載：記成沒裝，資料夾與檔案都留著。傳回原本裝著沒有。
    pub fn uninstall(&self, id: &str) -> Result<bool, String> {
        self.locate(id).ok_or("没有这个主题")?;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let state = self.state(id);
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
        .map_err(|error| error.to_string())?;
        self.changed();
        Ok(true)
    }

    /// 啟用或停用；沒裝的傳回 false。
    pub fn set_enabled(&self, id: &str, enabled: bool) -> Result<bool, String> {
        self.locate(id).ok_or("没有这个主题")?;
        let _guard = self.lock.lock().unwrap_or_else(|error| error.into_inner());
        let state = self.state(id);
        if !state.installed {
            return Ok(false);
        }
        self.save_state(id, State { enabled, ..state })
            .map_err(|error| error.to_string())?;
        self.changed();
        Ok(true)
    }

    /// 主題的一個檔案：樣式檔、字體或圖檔（照 `allowed` 的種類與大小）。傳回內容與 Content-Type。
    /// 不跟隨符號連結，路徑不能跳出資料夾；清單、說明與授權不經這裡提供。
    pub fn file(&self, id: &str, relative: &str) -> Option<(Vec<u8>, &'static str)> {
        let (kind, limit) = allowed(relative)?;
        let path = self.locate(id)?.join(relative);
        let meta = fs::symlink_metadata(&path).ok()?;
        if !meta.is_file() || meta.len() > limit {
            return None;
        }
        Some((fs::read(path).ok()?, kind))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn theme(root: &Path, id: &str, manifest: &str, files: &[(&str, &[u8])]) {
        let dir = root.join(id);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(MANIFEST), manifest).unwrap();
        for (name, bytes) in files {
            let path = dir.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, bytes).unwrap();
        }
    }

    #[test]
    fn lists_the_themes_in_the_folder_with_their_problems() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        let themes = Themes::open(data.path(), folder.path()).unwrap();
        theme(
            &folder.path().join("default"),
            "paper",
            r#"{"id":"paper","css":"theme.css"}"#,
            &[
                ("theme.css", b":root{}"),
                ("fonts/a.woff2", b"x"),
                ("README.md", b"# p"),
            ],
        );
        theme(
            &folder.path().join("default"),
            "wrong",
            r#"{"id":"other"}"#,
            &[],
        );
        theme(
            &folder.path().join("default"),
            "junk",
            r#"{"id":"junk"}"#,
            &[("run.sh", b"echo")],
        );
        theme(
            &folder.path().join("default"),
            "_draft",
            r#"{"id":"draft"}"#,
            &[],
        );
        // 自己做的放 custom/；跟預設主題同名的不用。
        theme(
            &folder.path().join("custom"),
            "mine",
            r#"{"id":"mine"}"#,
            &[],
        );
        theme(
            &folder.path().join("custom"),
            "paper",
            r#"{"id":"paper"}"#,
            &[],
        );
        let list = themes.list();
        let find = |id: &str| list.iter().find(|entry| entry.id == id).unwrap();
        let paper = find("paper");
        assert!(paper.problems.is_empty(), "{:?}", paper.problems);
        assert!(!paper.installed, "放進資料夾的主題要裝了才能選");
        assert_eq!(paper.hash.len(), 16);
        assert!(find("wrong").problems[0].contains("id"));
        assert!(find("junk").problems[0].contains("run.sh"));
        assert_eq!(paper.group, "default");
        let mine = find("mine");
        assert!(mine.group == "custom" && mine.problems.is_empty() && !mine.installed);
        let shadowed = list
            .iter()
            .find(|entry| entry.id == "paper" && entry.group == "custom")
            .unwrap();
        assert!(shadowed.problems[0].contains("同名"));
        assert_eq!(list.len(), 5, "底線開頭的資料夾不算");
        assert_eq!(themes.path(), folder.path());
    }

    #[test]
    fn install_state_sticks_and_old_theme_plugins_keep_theirs() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        theme(
            &folder.path().join("default"),
            "paper",
            r#"{"id":"paper"}"#,
            &[],
        );
        theme(
            &folder.path().join("default"),
            "ink",
            r#"{"id":"ink"}"#,
            &[],
        );
        // 以前是主題插件：狀態在 plugin-data。
        let old = data.path().join("plugin-data/ink");
        fs::create_dir_all(&old).unwrap();
        fs::write(
            old.join("state.json"),
            r#"{"installed":true,"enabled":true}"#,
        )
        .unwrap();
        let themes = Themes::open(data.path(), folder.path()).unwrap();
        let installed = |id: &str| {
            themes
                .list()
                .into_iter()
                .find(|entry| entry.id == id)
                .unwrap()
                .installed
        };
        assert!(installed("ink"), "沿用以前的安裝狀態");
        assert!(!installed("paper"));
        let before = themes.revision();
        themes.install("paper").unwrap();
        assert!(installed("paper"));
        assert!(themes.revision() > before);
        assert!(themes.set_enabled("paper", false).unwrap());
        assert!(
            !themes
                .list()
                .into_iter()
                .find(|entry| entry.id == "paper")
                .unwrap()
                .enabled
        );
        assert!(themes.uninstall("paper").unwrap());
        assert!(!installed("paper"));
        assert!(!themes.uninstall("paper").unwrap(), "沒裝的卸載不了");
        assert!(themes.install("nothing").is_err());
    }

    #[test]
    fn serves_only_allowed_files_inside_the_folder() {
        let data = tempfile::tempdir().unwrap();
        let folder = tempfile::tempdir().unwrap();
        theme(
            &folder.path().join("default"),
            "paper",
            r#"{"id":"paper"}"#,
            &[
                ("theme.css", b":root{}"),
                ("fonts/a.woff2", b"font"),
                ("assets/noise.webp", b"img"),
                ("assets/bad.js", b"alert(1)"),
            ],
        );
        let themes = Themes::open(data.path(), folder.path()).unwrap();
        assert_eq!(
            themes.file("paper", "theme.css").unwrap().1,
            "text/css; charset=utf-8"
        );
        assert_eq!(themes.file("paper", "fonts/a.woff2").unwrap().0, b"font");
        assert_eq!(
            themes.file("paper", "assets/noise.webp").unwrap().1,
            "image/webp"
        );
        assert!(themes.file("paper", "assets/bad.js").is_none());
        assert!(
            themes.file("paper", "theme.json").is_none(),
            "清單經 API 給，不當檔案提供"
        );
        assert!(themes.file("paper", "../paper/theme.css").is_none());
        assert!(themes.file("paper", "fonts/../theme.css").is_none());
        assert!(themes.file("../x", "theme.css").is_none());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(
                "/etc/hostname",
                folder.path().join("default/paper/linked.css"),
            )
            .unwrap();
            assert!(
                themes.file("paper", "linked.css").is_none(),
                "不跟隨符號連結"
            );
            assert!(themes.list()[0]
                .problems
                .iter()
                .any(|problem| problem.contains("符号链接")));
        }
    }
}
