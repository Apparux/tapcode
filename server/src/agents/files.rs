//! 設定 → Agent 的「设置」：CLI 自己的設定檔（Claude Code 的 settings.json 與全域的 CLAUDE.md、
//! Codex 的 config.toml 與 AGENTS.md、範本 CLI 的設定檔與說明檔），讀出原文、改了存回去。
//! 存之前檢查格式（JSON、TOML 寫壞了不存）、比對版本（你編輯時被別處改過就不覆蓋），先把原本的
//! 備份一份；寫的時候先寫暫存檔再改名蓋過去，設定檔是符號連結的（dotfiles）寫到它指的那個檔。

use super::defs::{self, Added, Kind};
use crate::{edit::etag_of, native::Native};
use serde::Serialize;
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 能在這裡編輯的最大檔案。
const MAX_BYTES: u64 = 1024 * 1024;
/// 每個檔留幾份備份。
const BACKUPS: usize = 10;

/// 檔案的格式：存之前照它檢查。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Format {
    Json,
    Toml,
    Markdown,
    Yaml,
    /// 其他文字（Codex 的規則檔）：不檢查。
    Text,
}

/// 一個 CLI 的一個設定檔。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigFile {
    /// 網址裡用的名稱（settings、memory…）。
    pub id: &'static str,
    /// 畫面上的名稱（檔名）。
    pub label: &'static str,
    pub path: PathBuf,
    pub format: Format,
    /// 一句話說它管什麼。
    pub note: std::borrow::Cow<'static, str>,
}

/// 一個 CLI 的設定檔：接好的 CLI 照它自己的（harness/ 的 `Cli::files`：Claude Code 照 CLAUDE_CONFIG_DIR，
/// Codex 照 CODEX_HOME），範本的 CLI 照它們自己的位置（家目錄底下）；自己寫的命令沒有。
pub fn list(agent: &str, added: &[Added], native: &Native) -> Vec<ConfigFile> {
    let home = native.home.as_deref();
    let file = |id, label, path: PathBuf, format, note: &'static str| ConfigFile {
        id,
        label,
        path,
        format,
        note: std::borrow::Cow::Borrowed(note),
    };
    match Kind::of(agent) {
        Kind::Cli(cli) => cli.files(native),
        Kind::Shell => Vec::new(),
        Kind::Terminal => {
            let Some(home) = home else {
                return Vec::new();
            };
            let preset = added
                .iter()
                .find(|item| item.id == agent)
                .and_then(|item| item.preset.as_deref())
                .and_then(defs::preset);
            match preset.map(|preset| preset.id) {
                Some("gemini") => vec![
                    file(
                        "settings",
                        "settings.json",
                        home.join(".gemini/settings.json"),
                        Format::Json,
                        "Gemini CLI 的设置",
                    ),
                    file(
                        "memory",
                        "GEMINI.md",
                        home.join(".gemini/GEMINI.md"),
                        Format::Markdown,
                        "全局说明：每个项目都会读到",
                    ),
                ],
                Some("qwen") => vec![
                    file(
                        "settings",
                        "settings.json",
                        home.join(".qwen/settings.json"),
                        Format::Json,
                        "Qwen Code 的设置",
                    ),
                    file(
                        "memory",
                        "QWEN.md",
                        home.join(".qwen/QWEN.md"),
                        Format::Markdown,
                        "全局说明：每个项目都会读到",
                    ),
                ],
                Some("opencode") => vec![
                    file(
                        "config",
                        "opencode.json",
                        home.join(".config/opencode/opencode.json"),
                        Format::Json,
                        "OpenCode 的设置：供应者、模型、权限…",
                    ),
                    file(
                        "agents",
                        "AGENTS.md",
                        home.join(".config/opencode/AGENTS.md"),
                        Format::Markdown,
                        "全局说明：每个项目都会读到",
                    ),
                ],
                Some("aider") => vec![file(
                    "config",
                    ".aider.conf.yml",
                    home.join(".aider.conf.yml"),
                    Format::Yaml,
                    "Aider 的设置",
                )],
                _ => Vec::new(),
            }
        }
    }
}

/// 一個會話所在專案的設定檔（會話等級的設定，只管這個專案；harness/ 的 `Cli::project_files`）。
pub fn project(agent: &str, dir: &Path) -> Vec<ConfigFile> {
    match Kind::of(agent) {
        Kind::Cli(cli) => cli.project_files(dir),
        Kind::Shell | Kind::Terminal => Vec::new(),
    }
}

/// 專案動作的 id（`GET /sessions/{id}/settings/actions`）。
pub const ACTIONS: &str = "actions";

/// Tap-Code 自己的專案設定，不屬於哪個 CLI：狀態列「动作」的常用命令（`actions`）。放在專案根目錄、可以
/// 提交進 git（`.tap-code/` 整個被它自己的 .gitignore 略過，不放那裡）。不列在「项目里的设置文件」，在
/// 「动作」裡改。
pub fn actions(dir: &Path) -> ConfigFile {
    ConfigFile {
        id: ACTIONS,
        label: "tap-code.json",
        path: dir.join("tap-code.json"),
        format: Format::Json,
        note: std::borrow::Cow::Borrowed("项目动作：状态栏「动作」里的常用命令，可以提交进 git"),
    }
}

/// 一個設定檔的狀態（清單用，不帶內容）。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub id: &'static str,
    pub label: &'static str,
    /// 家目錄底下的寫成 `~/…`。
    pub path: String,
    pub format: Format,
    pub note: String,
    pub exists: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    /// 最後修改的時間（毫秒）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<u64>,
}

/// 讀出來要編輯的檔案：原文與版本（還沒有這個檔時是空的，版本是空字串）。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Opened {
    pub path: String,
    pub content: String,
    pub etag: String,
    pub exists: bool,
    pub format: Format,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// 在你編輯時被改過了；帶著現在的版本。
    Conflict(String),
    /// 格式不對（JSON、TOML 寫壞了），寫明哪裡。
    Invalid(String),
    Other(String),
}

impl Error {
    pub fn message(&self) -> String {
        match self {
            Self::Conflict(_) => "文件在你编辑时被改过了".into(),
            Self::Invalid(text) | Self::Other(text) => text.clone(),
        }
    }
}

/// 家目錄底下的路徑寫成 `~/…`。
pub fn shown(path: &Path, home: Option<&Path>) -> String {
    home.and_then(|home| path.strip_prefix(home).ok())
        .map_or_else(
            || path.display().to_string(),
            |rest| format!("~/{}", rest.display()),
        )
}

fn millis(time: std::time::SystemTime) -> Option<u64> {
    time.duration_since(std::time::UNIX_EPOCH)
        .ok()
        .map(|time| time.as_millis() as u64)
}

pub fn entry(file: &ConfigFile, home: Option<&Path>) -> Entry {
    let meta = fs::metadata(&file.path).ok().filter(|meta| meta.is_file());
    Entry {
        id: file.id,
        label: file.label,
        path: shown(&file.path, home),
        format: file.format,
        note: file.note.clone().into_owned(),
        exists: meta.is_some(),
        size: meta.as_ref().map(fs::Metadata::len),
        modified: meta
            .as_ref()
            .and_then(|meta| meta.modified().ok())
            .and_then(millis),
    }
}

/// 讀一個設定檔：還沒有時內容是空的、版本是空字串（存的時候新建）。
pub fn read(file: &ConfigFile, home: Option<&Path>) -> Result<Opened, Error> {
    let opened = |content: String, etag: String, exists: bool| Opened {
        path: shown(&file.path, home),
        content,
        etag,
        exists,
        format: file.format,
    };
    match fs::metadata(&file.path) {
        Err(_) => Ok(opened(String::new(), String::new(), false)),
        Ok(meta) if !meta.is_file() => Err(Error::Other("不是一般的文件".into())),
        Ok(meta) if meta.len() > MAX_BYTES => {
            Err(Error::Other("文件超过 1 MB，不能在这里编辑".into()))
        }
        Ok(_) => {
            let bytes = fs::read(&file.path)
                .map_err(|error| Error::Other(format!("读不到文件：{error}")))?;
            let etag = etag_of(&bytes);
            let content = String::from_utf8(bytes)
                .map_err(|_| Error::Other("不是文字文件，不能在这里编辑".into()))?;
            Ok(opened(content, etag, true))
        }
    }
}

/// 第幾個字元（從 0 起）在第幾行第幾個字（從 1 起）。
fn line_column(text: &str, offset: usize) -> (usize, usize) {
    let before = &text[..offset.min(text.len())];
    let line = before.matches('\n').count() + 1;
    let column = before.rsplit('\n').next().unwrap_or("").chars().count() + 1;
    (line, column)
}

/// 存之前檢查格式：JSON 要讀得懂（設定檔最外層要是物件），TOML 要讀得懂；說明檔與 YAML 不檢查。
pub fn validate(file: &ConfigFile, content: &str) -> Result<(), Error> {
    match file.format {
        Format::Json => {
            if content.trim().is_empty() {
                return Ok(());
            }
            match serde_json::from_str::<serde_json::Value>(content) {
                Ok(value) if file.id == ACTIONS && value.is_object() => {
                    crate::teams::verify::config(value.clone())
                        .map(|_| ())
                        .map_err(|err| Error::Invalid(err.to_string()))?;
                    crate::worktree::parse_config(&value)
                        .map(|_| ())
                        .map_err(Error::Invalid)
                }
                Ok(value) if value.is_object() => Ok(()),
                Ok(_) => Err(Error::Invalid(format!(
                    "{} 最外层要是一个 {{ … }} 对象",
                    file.label
                ))),
                Err(error) => Err(Error::Invalid(format!(
                    "{} 格式不对：第 {} 行第 {} 个字，{}",
                    file.label,
                    error.line(),
                    error.column(),
                    error
                        .to_string()
                        .split(" at line ")
                        .next()
                        .unwrap_or_default()
                ))),
            }
        }
        Format::Toml => content.parse::<toml::Table>().map(|_| ()).map_err(|error| {
            let place = error
                .span()
                .map(|span| {
                    let (line, column) = line_column(content, span.start);
                    format!("第 {line} 行第 {column} 个字，")
                })
                .unwrap_or_default();
            Error::Invalid(format!(
                "{} 格式不对：{place}{}",
                file.label,
                error.message().trim()
            ))
        }),
        Format::Markdown | Format::Yaml | Format::Text => Ok(()),
    }
}

/// 存回：現在的內容還是 `etag` 那一版才寫（`force` 時不比對；`etag` 是空字串表示新建，那時檔案
/// 不能已經有了）。先檢查格式、把原本的備份到 `backups`，寫暫存檔再改名蓋過去（保留原本的權限；
/// 新建的照格式：設定檔只給自己讀寫）。設定檔是符號連結時寫到它指的那個檔。傳回新的版本。
pub fn write(
    file: &ConfigFile,
    content: &str,
    etag: &str,
    force: bool,
    backups: &Path,
) -> Result<String, Error> {
    static LOCK: Mutex<()> = Mutex::new(());
    let _guard = LOCK.lock().unwrap_or_else(|error| error.into_inner());
    if content.len() as u64 > MAX_BYTES {
        return Err(Error::Other("内容超过 1 MB".into()));
    }
    validate(file, content)?;
    let target = fs::canonicalize(&file.path).unwrap_or_else(|_| file.path.clone());
    let existing = match fs::metadata(&target) {
        Ok(meta) if meta.is_file() => Some(meta),
        Ok(_) => return Err(Error::Other("不是一般的文件".into())),
        Err(_) => None,
    };
    let previous = existing
        .as_ref()
        .map(|_| fs::read(&target))
        .transpose()
        .map_err(|error| Error::Other(format!("读不到原来的文件：{error}")))?;
    let current = previous.as_deref().map(etag_of).unwrap_or_default();
    if !force && current != etag {
        return Err(Error::Conflict(current));
    }
    if let Some(previous) = &previous {
        backup(file, previous, backups);
    }
    let dir = target
        .parent()
        .ok_or_else(|| Error::Other("没有上层目录".into()))?;
    fs::create_dir_all(dir).map_err(|error| Error::Other(format!("建不了目录：{error}")))?;
    let name = target.file_name().unwrap_or_default().to_string_lossy();
    let temporary = dir.join(format!(".{name}.tap-{}.tmp", std::process::id()));
    let result = (|| {
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(match file.format {
                Format::Json | Format::Toml | Format::Yaml | Format::Text => 0o600,
                Format::Markdown => 0o644,
            });
        }
        let mut handle = options.open(&temporary)?;
        handle.write_all(content.as_bytes())?;
        handle.sync_all()?;
        if let Some(meta) = &existing {
            fs::set_permissions(&temporary, meta.permissions())?;
        }
        fs::rename(&temporary, &target)
    })();
    if let Err(error) = result {
        let _ = fs::remove_file(&temporary);
        return Err(Error::Other(format!("写不进去：{error}")));
    }
    Ok(etag_of(content.as_bytes()))
}

/// 存之前把原本的內容留一份（`backups/<檔名>.<時間>`，每個檔留最近的 `BACKUPS` 份）。備份失敗
/// 不擋著存檔。
fn backup(file: &ConfigFile, previous: &[u8], backups: &Path) {
    if fs::create_dir_all(backups).is_err() {
        return;
    }
    let stamp = crate::storage::now();
    let _ = fs::write(backups.join(format!("{}.{stamp}", file.label)), previous);
    let prefix = format!("{}.", file.label);
    let mut old: Vec<PathBuf> = fs::read_dir(backups)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with(&prefix))
        })
        .collect();
    old.sort();
    let extra = old.len().saturating_sub(BACKUPS);
    for path in old.into_iter().take(extra) {
        let _ = fs::remove_file(path);
    }
}

/// 這幾個檔現在的內容合起來的指紋（設定 → Agent 的重新連接用：改了以後，之前開的會話標出還在用
/// 舊的設定）。
pub fn stamp(files: &[ConfigFile]) -> String {
    let mut bytes = Vec::new();
    for file in files {
        bytes.extend_from_slice(file.label.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(&fs::read(&file.path).unwrap_or_default());
        bytes.push(0);
    }
    etag_of(&bytes)
}

#[cfg(test)]
mod tests {
    #[test]
    fn verify_settings_preserve_actions_and_reject_an_invalid_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let file = actions(dir.path());
        let backups = dir.path().join("backup");
        let doc = r#"{"actions":[{"name":"运行","command":"pwd"}],"custom":true,"verify":[{"name":"检查","command":"true","group":"cpu","timeoutMinutes":2}],"verifyGroups":{"cpu":2}}"#;
        let etag = write(&file, doc, "", false, &backups).unwrap();
        for bad in [
            doc.replace("\"cpu\":2", "\"cpu\":0"),
            doc.replace("\"command\":\"true\"", "\"command\":\"\""),
            doc.replace("\"timeoutMinutes\":2", "\"timeoutMinutes\":-1"),
        ] {
            assert!(write(&file, &bad, &etag, false, &backups).is_err());
        }
        assert_eq!(read(&file, None).unwrap().content, doc);
    }
    use super::*;

    fn native(claude: &Path, codex: &Path, home: Option<&Path>) -> Native {
        Native::new(claude.to_path_buf(), codex.to_path_buf())
            .with_search(home.map(Path::to_path_buf), None)
    }

    fn claude_files(dir: &Path) -> Vec<ConfigFile> {
        list("claude", &[], &native(dir, dir, None))
    }

    #[test]
    fn each_cli_lists_its_own_files() {
        let home = Path::new("/home/me");
        let dirs = native(&home.join(".claude"), &home.join(".codex"), Some(home));
        let claude = list("claude", &[], &dirs);
        assert_eq!(
            claude.iter().map(|file| file.label).collect::<Vec<_>>(),
            ["settings.json", "CLAUDE.md"]
        );
        assert_eq!(shown(&claude[1].path, Some(home)), "~/.claude/CLAUDE.md");
        let codex = list("codex", &[], &dirs);
        assert_eq!(codex[0].path, home.join(".codex/config.toml"));
        assert_eq!(codex[1].label, "AGENTS.md");
        assert_eq!(codex[2].path, home.join(".codex/rules/default.rules"));
        // 會話等級：那個專案裡的。
        let project = Path::new("/work/app");
        assert_eq!(
            super::project("claude", project)
                .iter()
                .map(|file| file.path.clone())
                .collect::<Vec<_>>(),
            [
                project.join(".claude/settings.local.json"),
                project.join(".claude/settings.json"),
                project.join("CLAUDE.md"),
                project.join("CLAUDE.local.md"),
            ]
        );
        assert_eq!(
            super::project("codex", project)[1].path,
            project.join(".codex/config.toml")
        );
        assert!(super::project("shell", project).is_empty());
        let gemini = Added {
            id: "cli-1".into(),
            name: "Gemini CLI".into(),
            command: "gemini".into(),
            preset: Some("gemini".into()),
            interrupt: defs::Interrupt::Escape,
        };
        let at_home = native(home, home, Some(home));
        let files = list("cli-1", &[gemini], &at_home);
        assert_eq!(files[0].path, home.join(".gemini/settings.json"));
        // 自己寫的命令與終端沒有設定檔。
        assert!(list("shell", &[], &at_home).is_empty());
        assert!(list("cli-2", &[], &at_home).is_empty());
    }

    #[test]
    fn a_missing_file_opens_empty_and_is_created_on_save() {
        let dir = tempfile::tempdir().unwrap();
        let backups = dir.path().join("backups");
        let memory = claude_files(&dir.path().join("claude"))[1].clone();
        let opened = read(&memory, None).unwrap();
        assert!(!opened.exists);
        assert_eq!(opened.etag, "");
        let etag = write(&memory, "# 全局说明\n", "", false, &backups).unwrap();
        assert_eq!(fs::read_to_string(&memory.path).unwrap(), "# 全局说明\n");
        assert_eq!(read(&memory, None).unwrap().etag, etag);
        // 已經有了就不能再當新建來存。
        assert_eq!(
            write(&memory, "x", "", false, &backups),
            Err(Error::Conflict(etag))
        );
    }

    #[test]
    fn saving_checks_the_format_the_version_and_keeps_a_backup() {
        let dir = tempfile::tempdir().unwrap();
        let backups = dir.path().join("backups");
        let settings = claude_files(dir.path())[0].clone();
        fs::write(&settings.path, "{\"model\": \"opus\"}\n").unwrap();
        let opened = read(&settings, None).unwrap();
        // 寫壞的 JSON 不存，寫明第幾行。
        let error = write(
            &settings,
            "{\n  \"model\": \"opus\",\n}",
            &opened.etag,
            false,
            &backups,
        )
        .unwrap_err();
        assert!(
            matches!(&error, Error::Invalid(text) if text.starts_with("settings.json 格式不对：第 3 行")),
            "{error:?}"
        );
        assert!(matches!(
            write(&settings, "[1, 2]", &opened.etag, false, &backups),
            Err(Error::Invalid(_))
        ));
        // 版本對才寫；原本的留一份備份。
        let etag = write(
            &settings,
            "{\"model\": \"sonnet\"}\n",
            &opened.etag,
            false,
            &backups,
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&settings.path).unwrap(),
            "{\"model\": \"sonnet\"}\n"
        );
        let saved: Vec<_> = fs::read_dir(&backups).unwrap().flatten().collect();
        assert_eq!(saved.len(), 1);
        assert_eq!(
            fs::read_to_string(saved[0].path()).unwrap(),
            "{\"model\": \"opus\"}\n"
        );
        // 別處改過了：不覆蓋，帶回現在的版本；force 時照樣存。
        fs::write(&settings.path, "{\"model\": \"haiku\"}").unwrap();
        let conflict = write(&settings, "{}", &etag, false, &backups).unwrap_err();
        assert_eq!(
            conflict,
            Error::Conflict(etag_of(b"{\"model\": \"haiku\"}"))
        );
        write(&settings, "{}", &etag, true, &backups).unwrap();
        assert_eq!(fs::read_to_string(&settings.path).unwrap(), "{}");
    }

    #[test]
    fn toml_errors_say_where() {
        let dir = tempfile::tempdir().unwrap();
        let config = list("codex", &[], &native(dir.path(), dir.path(), None))[0].clone();
        let error = validate(&config, "model = \"a\"\nprofile = \n").unwrap_err();
        assert!(
            matches!(&error, Error::Invalid(text) if text.starts_with("config.toml 格式不对：第 2 行")),
            "{error:?}"
        );
        assert!(validate(
            &config,
            "model = \"gpt\"\n[model_providers.x]\nname = \"X\"\n"
        )
        .is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn a_symlinked_settings_file_stays_a_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let dotfiles = dir.path().join("dotfiles");
        fs::create_dir_all(&dotfiles).unwrap();
        fs::write(dotfiles.join("settings.json"), "{}").unwrap();
        let claude = dir.path().join("claude");
        fs::create_dir_all(&claude).unwrap();
        std::os::unix::fs::symlink(dotfiles.join("settings.json"), claude.join("settings.json"))
            .unwrap();
        let settings = claude_files(&claude)[0].clone();
        let opened = read(&settings, None).unwrap();
        write(
            &settings,
            "{\"model\": \"opus\"}",
            &opened.etag,
            false,
            &dir.path().join("b"),
        )
        .unwrap();
        assert!(fs::symlink_metadata(&settings.path)
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(
            fs::read_to_string(dotfiles.join("settings.json")).unwrap(),
            "{\"model\": \"opus\"}"
        );
    }

    #[test]
    fn the_stamp_changes_with_the_files() {
        let dir = tempfile::tempdir().unwrap();
        let files = claude_files(dir.path());
        let before = stamp(&files);
        fs::write(&files[1].path, "# hi").unwrap();
        assert_ne!(stamp(&files), before);
    }
}
