//! CLI 執行檔解析：服務的 PATH 往往不含使用者以 nvm、bun、pnpm 等工具安裝的 CLI，
//! 因此一併搜尋常見安裝位置，並允許使用者為每個 CLI 指定自訂路徑。
//! 另外是 Tap-Code 啟動它們時帶上的環境變數與啟動參數（設定 → Agent，見 `LaunchConfig`）。
//! 每一種 CLI 叫什麼、接得上哪些功能，集中在 `defs`。

pub mod checks;
pub mod current;
pub mod defs;
pub mod file_edit;
pub mod files;
pub mod hooks;
pub mod install;
pub mod probe;
pub mod releases;

use defs::{Interrupt, Kind};

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    ffi::{OsStr, OsString},
    fs,
    path::{Path, PathBuf},
};

const CANDIDATES: usize = 10;
const PATH_LIMIT: usize = 4096;
/// 家目錄下常見的全域安裝位置，依序搜尋。
const HOME_BINS: [&str; 7] = [
    ".npm-global/bin",
    ".local/share/pnpm",
    ".bun/bin",
    ".cargo/bin",
    ".local/share/mise/shims",
    ".volta/bin",
    ".local/bin",
];
const SYSTEM_BINS: [&str; 2] = ["/usr/local/bin", "/opt/homebrew/bin"];

/// `GET /info` 與 `PUT /agents/{id}` 回傳的 CLI 資訊。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Agent {
    pub id: String,
    /// 顯示的名稱：內建的照它的名字，加進來的照你取的。
    pub name: String,
    /// 跟 Tap-Code 接到什麼程度（見 `defs::Kind`）：頁面照它決定有沒有對話視圖、選項、用量…
    pub kind: Kind,
    /// 中斷這一輪用的鍵。
    pub interrupt: Interrupt,
    /// 在設定 → Agent 加進來的（可以改名、移除）；內建的沒有。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub added: Option<defs::Added>,
    pub available: bool,
    pub executable: String,
    /// 使用者設定的自訂路徑（即使已失效也照實回報）。
    pub custom: Option<String>,
    pub candidates: Vec<String>,
    /// 預設那一組配置的思考強度（只有 Claude Code；舊的頁面照它寫「默认」是什麼）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    /// 這個 CLI 的幾組配置（不含環境變數的值，編輯時另外讀）；終端沒有。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub profiles: Vec<ProfileSummary>,
    /// 預設的那一組。
    #[serde(rename = "defaultProfile", skip_serializing_if = "Option::is_none")]
    pub default_profile: Option<String>,
    /// 存著的啟動設定解不開（credential.key 換過了）：這時開不了會話，要在設定裡重新填寫保存。
    #[serde(rename = "launchError", skip_serializing_if = "Option::is_none")]
    pub launch_error: Option<String>,
    /// 是否以非 TUI（非全螢幕）模式啟動；支援的 CLI 預設為 Some(true)，關閉後不做處理，不支援的為 None。
    #[serde(rename = "noTui", skip_serializing_if = "Option::is_none")]
    pub no_tui: Option<bool>,
    /// 是否打開 CLI 預設關掉的任務清單工具（Claude Code 的 TaskCreate 等、Codex 的 update_plan）；支援的 CLI
    /// 預設為 Some(false)，不支援的為 None。
    #[serde(rename = "taskTools", skip_serializing_if = "Option::is_none")]
    pub task_tools: Option<bool>,
}

/// Tap-Code 啟動這個 CLI 時另外帶上的環境變數與參數（設定 → Agent）。新會話、恢復、分叉、
/// 重新連接都照這一份；只管 Tap-Code 開的會話，不改 CLI 自己的設定檔。改了以後，正在跑的會話
/// 要重新連接才生效（見 `fingerprint`）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaunchConfig {
    #[serde(default)]
    pub env: Vec<EnvVar>,
    #[serde(default)]
    pub args: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnvVar {
    pub name: String,
    pub value: String,
}

/// 舊版的啟動設定在設定表中的鍵（只有一組；讀配置時轉成「默认」那一組，見 `Profiles::migrated`）。
pub fn launch_key(agent: &str) -> String {
    format!("agent.{agent}.launch")
}

/// 該 CLI 是否以非 TUI（非全螢幕）模式啟動的設定鍵；未設定時預設為開啟。
pub fn no_tui_key(agent: &str) -> String {
    format!("agent.{agent}.no_tui")
}

/// 該 CLI 是否打開任務清單工具的設定鍵；未設定時預設為關閉。
pub fn task_tools_key(agent: &str) -> String {
    format!("agent.{agent}.task_tools")
}

/// 該 CLI 是否主動輸出互動式卡片的設定鍵（设置 → 插件 → 互动式卡片）；未設定時預設為開啟。
pub fn ui_cards_key(agent: &str) -> String {
    format!("agent.{agent}.ui_cards")
}

/// 一組配置（設定 → Agent）：同一個 CLI 可以存好幾組（訂閱帳號、中轉站、其他模型供應商…），一組是
/// 預設；開會話時挑一組。環境變數與啟動參數只在 CLI 啟動時讀（改了要重新連接），模型、思考強度、
/// 審批模式是新會話的預設（新会话頁與恢復時選的、這段對話最後用的蓋過它們）。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Profile {
    /// 新增時不用給（後端給一個）；改的時候照網址上的。
    #[serde(default)]
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub env: Vec<EnvVar>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    /// 綁定的本機官方帳號 ID；舊配置沒有這一欄時沿用目前的登入。
    #[serde(default, rename = "accountId", skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
}

/// 給頁面的一組配置：環境變數只有名稱（值編輯時另外讀）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProfileSummary {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub env: Vec<String>,
    /// 每個環境變數的值（金鑰只留最後四個字）：卡片上照實列出模型對應、開關與其他變數。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub vars: Vec<current::Var>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(rename = "accountId", skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
    /// 接到哪裡（`*_BASE_URL` 的主機）、用哪把金鑰（只露最後四個字）、走哪個代理：卡片上一眼看得出
    /// 這一組是什麼，又不必把金鑰送到頁面上。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy: Option<String>,
}

/// 網址的主機（與連接埠）：`https://relay.example/v1` 是 relay.example。
pub fn host_of(url: &str) -> String {
    let rest = url.split_once("://").map_or(url, |(_, rest)| rest);
    let host = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    host.rsplit_once('@')
        .map_or(host, |(_, host)| host)
        .to_string()
}

/// 看起來是金鑰的環境變數：`*_API_KEY`、`*_AUTH_TOKEN`、`*_TOKEN`、`*_SECRET`、`*_KEY`、`*_PASSWORD`、`*_PAT`。
pub fn secret_name(name: &str) -> bool {
    let name = name.to_ascii_uppercase();
    [
        "_API_KEY",
        "_AUTH_TOKEN",
        "_TOKEN",
        "_SECRET",
        "_KEY",
        "_PASSWORD",
        "_PAT",
    ]
    .iter()
    .any(|suffix| name.ends_with(suffix))
        || name == "API_KEY"
}

/// 遮起來的金鑰：只露最後四個字（太短的全遮）。
pub fn masked(value: &str) -> String {
    let count = value.chars().count();
    if count <= 8 {
        return "••••".into();
    }
    let tail: String = value.chars().skip(count - 4).collect();
    format!("••••{tail}")
}

impl Profile {
    pub fn summary(&self) -> ProfileSummary {
        let value = |test: &dyn Fn(&str) -> bool| {
            self.env
                .iter()
                .find(|var| test(&var.name) && !var.value.trim().is_empty())
                .map(|var| var.value.trim().to_string())
        };
        ProfileSummary {
            id: self.id.clone(),
            name: self.name.clone(),
            env: self.env.iter().map(|var| var.name.clone()).collect(),
            vars: self
                .env
                .iter()
                .map(|var| current::var(&var.name, &var.value))
                .collect(),
            args: self.args.clone(),
            model: self.model.clone(),
            effort: self.effort.clone(),
            mode: self.mode.clone(),
            account_id: self.account_id.clone(),
            endpoint: value(&|name| name.to_ascii_uppercase().ends_with("_BASE_URL"))
                .map(|url| host_of(&url)),
            key: value(&secret_name).map(|key| masked(&key)),
            proxy: value(&|name| {
                matches!(
                    name.to_ascii_uppercase().as_str(),
                    "HTTPS_PROXY" | "HTTP_PROXY" | "ALL_PROXY"
                )
            })
            .map(|url| host_of(&url)),
        }
    }
}

/// 一個 CLI 的幾組配置（加密存在設定表的 `profiles_key`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Profiles {
    /// 預設的那一組（新會話、沒指定的照它）。
    pub default: String,
    pub items: Vec<Profile>,
}

/// 從舊版轉過來的（或還沒設定過的）那一組的 ID 與名稱。
pub const DEFAULT_PROFILE: &str = "default";
const DEFAULT_PROFILE_NAME: &str = "默认";
/// 一個 CLI 最多幾組配置。
pub const PROFILE_LIMIT: usize = 12;
const PROFILE_NAME_LIMIT: usize = 30;

/// 幾組配置在設定表中的鍵（值加密後存著：裡面常有 API Key）。
pub fn profiles_key(agent: &str) -> String {
    format!("agent.{agent}.profiles")
}

impl Profiles {
    /// 還沒有配置時：舊版的那一份啟動設定（與 Claude Code 新會話的思考強度）變成「默认」那一組。
    pub fn migrated(launch: LaunchConfig, effort: Option<String>) -> Self {
        Self {
            default: DEFAULT_PROFILE.into(),
            items: vec![Profile {
                id: DEFAULT_PROFILE.into(),
                name: DEFAULT_PROFILE_NAME.into(),
                env: launch.env,
                args: launch.args,
                effort,
                ..Profile::default()
            }],
        }
    }

    /// 照 ID 找；沒有（或沒給）就是預設的那一組。
    pub fn pick(&self, id: Option<&str>) -> &Profile {
        id.and_then(|id| self.items.iter().find(|item| item.id == id))
            .or_else(|| self.items.iter().find(|item| item.id == self.default))
            .unwrap_or(&self.items[0])
    }

    pub fn has(&self, id: &str) -> bool {
        self.items.iter().any(|item| item.id == id)
    }
}

const ENV_LIMIT: usize = 64;
const ENV_NAME_LIMIT: usize = 128;
const ENV_VALUE_LIMIT: usize = 8192;
const ARGS_LIMIT: usize = 32;

/// 不能在這裡改的環境變數：Tap-Code 自己要設，或改了 Tap-Code 就找不到 CLI 的對話紀錄。
fn reserved_env(name: &str) -> Option<&'static str> {
    match name {
        "PATH" => Some("由 Tap-Code 照程序路径设置，不能在这里改"),
        "TERM" => Some("由 Tap-Code 设成 xterm-256color，不能在这里改"),
        // 家目錄與各 CLI 的設定目錄（harness/ 的 `Cli::home_env`）。
        _ if name == "HOME"
            || crate::harness::cli::CLIS
                .iter()
                .any(|cli| cli.home_env() == Some(name)) =>
        {
            Some("会让 Tap-Code 找不到 CLI 的对话记录，不能在这里改")
        }
        _ if name.starts_with("TAP_CODE_") => Some("是 Tap-Code 自己的设置，不会交给 CLI"),
        _ => None,
    }
}

/// 不能放進啟動參數的：Tap-Code 用來對上、恢復對話與掛 statusLine 的，以及不進互動畫面的。
fn reserved_arg(agent: &str, flag: &str) -> Option<&'static str> {
    if flag == "--" {
        return Some("后面会被当成提示词，不能放在这里");
    }
    Kind::of(agent).cli()?.reserved_arg(flag)
}

fn env_name(name: &str) -> bool {
    let mut characters = name.chars();
    characters
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic() || first == '_')
        && characters.all(|character| character.is_ascii_alphanumeric() || character == '_')
}

/// 檢查並整理要存的啟動設定：名稱去掉前後空白，不合規矩的整份不收、說明是哪一項。CLI 在不在
/// 由呼叫端先確認（加進來的 CLI 要查設定表）。
pub fn validate_launch(agent: &str, config: LaunchConfig) -> Result<LaunchConfig> {
    if !Kind::of(agent).configurable() {
        bail!("不支持此 CLI");
    }
    if config.env.len() > ENV_LIMIT {
        bail!("环境变量最多 {ENV_LIMIT} 个");
    }
    let mut env: Vec<EnvVar> = Vec::with_capacity(config.env.len());
    for EnvVar { name, value } in config.env {
        let name = name.trim().to_string();
        if name.is_empty() {
            bail!("环境变量的名称不能为空");
        }
        if name.len() > ENV_NAME_LIMIT || !env_name(&name) {
            bail!("环境变量名称只能用英文字母、数字和下划线，不能以数字开头：{name}");
        }
        if let Some(reason) = reserved_env(&name) {
            bail!("{name} {reason}");
        }
        if env.iter().any(|known| known.name == name) {
            bail!("环境变量 {name} 写了两次");
        }
        if value.len() > ENV_VALUE_LIMIT {
            bail!("环境变量 {name} 的值太长");
        }
        if value.contains(['\0', '\n', '\r']) {
            bail!("环境变量 {name} 的值不能换行");
        }
        env.push(EnvVar { name, value });
    }
    if config.args.len() > ARGS_LIMIT {
        bail!("启动参数最多 {ARGS_LIMIT} 个");
    }
    for arg in &config.args {
        if arg.is_empty() || arg.len() > PATH_LIMIT || arg.contains('\0') {
            bail!("启动参数不能为空，也不能太长");
        }
        let flag = match arg.split_once('=') {
            Some((flag, _)) if arg.starts_with("--") => flag,
            _ => arg.as_str(),
        };
        if let Some(reason) = reserved_arg(agent, flag) {
            bail!("{flag} {reason}");
        }
    }
    // Claude Code、Codex 開頭不是選項就會被當成提示詞或子命令；其他 CLI 照寫的帶（例如 node 的腳本）。
    if Kind::of(agent).resumes()
        && config
            .args
            .first()
            .is_some_and(|first| !first.starts_with('-'))
    {
        bail!("启动参数要从选项开始（以 - 开头），例如 --add-dir");
    }
    Ok(LaunchConfig {
        env,
        args: config.args,
    })
}

fn plain_value(value: &str, limit: usize) -> bool {
    !value.is_empty()
        && value.len() <= limit
        && value
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || "._:/-[]".contains(character))
}

/// 檢查並整理要存的一組配置：名稱、環境變數與啟動參數（照 `validate_launch`），以及新會話的預設
/// 模型、思考強度、審批模式（只有 Claude Code、Codex 有，值要是它們認得的寫法）。
pub fn validate_profile(agent: &str, profile: Profile) -> Result<Profile> {
    let name = profile.name.trim().to_string();
    if name.is_empty() {
        bail!("配置的名称不能为空");
    }
    if name.chars().count() > PROFILE_NAME_LIMIT || name.contains(['\n', '\r', '\0']) {
        bail!("配置的名称最多 {PROFILE_NAME_LIMIT} 个字，不能换行");
    }
    let launch = validate_launch(
        agent,
        LaunchConfig {
            env: profile.env,
            args: profile.args,
        },
    )?;
    let blank = |value: Option<String>| {
        value
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    };
    let (model, effort, mode, account_id) = (
        blank(profile.model),
        blank(profile.effort),
        blank(profile.mode),
        blank(profile.account_id),
    );
    if let Some(ref account_id) = account_id {
        if account_id.len() > 64
            || !account_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
        {
            bail!("账号标识格式有误");
        }
    }
    match Kind::of(agent).cli() {
        Some(cli) => {
            if model
                .as_deref()
                .is_some_and(|model| !plain_value(model, 100))
            {
                bail!("模型名称只能用英文字母、数字和 . _ : / - [ ]");
            }
            // 強度與審批模式能設什麼照 CLI（harness/ 的 `Cli::check_profile`）。
            cli.check_profile(effort.as_deref(), mode.as_deref())?;
        }
        None => {
            if model.is_some() || effort.is_some() || mode.is_some() || account_id.is_some() {
                bail!("该 CLI 不支持设置模型、思考强度、审批模式与绑定账号");
            }
        }
    }
    Ok(Profile {
        id: profile.id,
        name,
        env: launch.env,
        args: launch.args,
        model,
        effort,
        mode,
        account_id,
    })
}

/// 這一組配置的預設模型、思考強度、審批模式換成這次啟動的參數（照 CLI，harness/ 的
/// `Cli::profile_defaults`）。請求裡已經有的（新会话頁選了的、恢復時這段對話最後用的）不帶。
pub fn profile_defaults(agent: &str, profile: &Profile, args: &[String]) -> Vec<String> {
    Kind::of(agent)
        .cli()
        .map(|cli| cli.profile_defaults(profile, args))
        .unwrap_or_default()
}

/// 這次啟動另外帶上的啟動參數：放在請求的參數前面，請求裡的（新会话頁選的模型、恢復時最後用的
/// 模式）蓋過這裡的。怎麼接照 CLI（harness/ 的 `Cli::preset`：Claude Code 從子命令或提示詞開始時不加，
/// Codex 不收重複的選項）；其他 CLI 照寫的接在前面。
pub fn preset(agent: &str, args: &[String], defaults: &[String]) -> Vec<String> {
    match Kind::of(agent).cli() {
        Some(cli) => cli.preset(args, defaults),
        None => defaults.to_vec(),
    }
}

/// 這個 CLI 現在的啟動方式（程序、環境變數、啟動參數）的指紋：會話開始時記下，跟現在的不一樣
/// 就是還在用舊的設定，要重新連接才生效。模型、思考強度、審批模式只管新會話，不算在裡面。
pub fn fingerprint(executable: &str, env: &[EnvVar], args: &[String]) -> String {
    let text = serde_json::json!({
        "executable": executable,
        "env": env,
        "args": args,
    })
    .to_string();
    Sha256::digest(text.as_bytes())
        .iter()
        .take(8)
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// 自訂路徑在設定表中的鍵。
pub fn setting_key(agent: &str) -> String {
    format!("agent.{agent}.executable")
}

/// 新會話預設的強度在設定表中的鍵（`Cli::effort_setting` 的 CLI，Claude Code）：Tap-Code 啟動時用參數帶上
/// （只管那次會話，不改 CLI 自己的設定；Claude Code 的 Opus 5.5 不看使用者設定裡舊的 effortLevel，max 也
/// 存不進它的設定，所以每次都從 medium 開始）。
pub fn effort_key(agent: &str) -> String {
    format!("agent.{agent}.effort")
}

/// Windows 預設安裝位置用字串與選填目錄組合，讓 Linux 測試能檢查相同規則。
#[derive(Default)]
pub struct WindowsDirs<'a> {
    pub home: Option<&'a str>,
    pub app_data: Option<&'a str>,
    pub local_app_data: Option<&'a str>,
    pub system_root: Option<&'a str>,
    pub program_files: Option<&'a str>,
    pub claude_dir: Option<&'a Path>,
    pub codex_dir: Option<&'a Path>,
    pub agy_dir: Option<&'a Path>,
    pub nvm_home: Option<&'a str>,
    pub nvm_symlink: Option<&'a str>,
    pub fnm_dir: Option<&'a str>,
    pub scoop: Option<&'a str>,
    pub volta_home: Option<&'a str>,
    pub pnpm_home: Option<&'a str>,
    pub bun_install: Option<&'a str>,
    pub cargo_home: Option<&'a str>,
    pub mise_data_dir: Option<&'a str>,
}

/// Win32 `ERROR_UNTRUSTED_MOUNT_POINT`（448）：啟用 `ProcessRedirectionTrustPolicy` 時，穿越使用者自建的
/// NTFS 目錄聯結（Junction）或符號連結會於 `metadata`、`canonicalize` 與 `CreateProcessW` 失敗；
/// 開啟重解析點本身的 `symlink_metadata` 與 `read_link` 不受阻擋，可於使用者空間解開真實路徑。
pub const ERROR_UNTRUSTED_MOUNT_POINT: i32 = 448;

pub fn windows_dir(root: Option<&str>, relative: &str) -> Option<String> {
    let root = root.filter(|path| crate::winpath::is_absolute(path))?;
    let root = crate::winpath::strip_verbatim(root);
    if relative.is_empty() {
        return Some(root.into_owned());
    }
    Some(format!(
        "{}\\{relative}",
        root.trim_end_matches(crate::winpath::is_separator)
    ))
}

/// 依語意化版本由新到舊排序（正式版高於同號預覽版 `-alpha`／`-beta`，無法解析的版本排最後）。
pub(crate) fn cmp_semver_desc(a: &str, b: &str) -> std::cmp::Ordering {
    cmp_semver_asc(b, a)
}

fn cmp_semver_asc(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;

    fn parse(raw: &str) -> Option<((u64, u64, u64), Option<&str>)> {
        let trimmed = raw.trim();
        let body = trimmed.strip_prefix(['v', 'V']).unwrap_or(trimmed);
        let (core, pre) = match body.split_once('-') {
            Some((c, p)) => (c, Some(p)),
            None => (body, None),
        };
        Some((version(core)?, pre))
    }

    match (parse(a), parse(b)) {
        (Some((core_a, pre_a)), Some((core_b, pre_b))) => {
            let order = core_a.cmp(&core_b);
            if order != Ordering::Equal {
                return order;
            }
            match (pre_a, pre_b) {
                (None, None) => a.cmp(b),
                (None, Some(_)) => Ordering::Greater,
                (Some(_), None) => Ordering::Less,
                (Some(pa), Some(pb)) => {
                    let mut sa = pa.split(['.', '-']);
                    let mut sb = pb.split(['.', '-']);
                    loop {
                        match (sa.next(), sb.next()) {
                            (Some(ta), Some(tb)) => {
                                let seg_order = match (ta.parse::<u64>(), tb.parse::<u64>()) {
                                    (Ok(na), Ok(nb)) => na.cmp(&nb),
                                    _ => ta.cmp(tb),
                                };
                                if seg_order != Ordering::Equal {
                                    return seg_order;
                                }
                            }
                            (Some(_), None) => return Ordering::Greater,
                            (None, Some(_)) => return Ordering::Less,
                            (None, None) => return a.cmp(b),
                        }
                    }
                }
            }
        }
        (Some(_), None) => Ordering::Greater,
        (None, Some(_)) => Ordering::Less,
        (None, None) => a.cmp(b),
    }
}

fn fnm_install_dirs(dirs: &WindowsDirs<'_>) -> Vec<String> {
    let roots: Vec<PathBuf> = if let Some(explicit) = dirs.fnm_dir.filter(|s| !s.is_empty()) {
        vec![PathBuf::from(explicit)]
    } else {
        [
            dirs.app_data
                .filter(|s| !s.is_empty())
                .map(|r| Path::new(r).join("fnm")),
            dirs.local_app_data
                .filter(|s| !s.is_empty())
                .map(|r| Path::new(r).join("fnm")),
            dirs.home
                .filter(|s| !s.is_empty())
                .map(|r| Path::new(r).join(".fnm")),
        ]
        .into_iter()
        .flatten()
        .collect()
    };
    let mut out = Vec::new();
    for root in roots {
        let mut versions = fs::read_dir(root.join("node-versions"))
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name().into_string().ok()?;
                if !name.starts_with(['v', 'V']) {
                    return None;
                }
                let install = entry.path().join("installation");
                install.is_dir().then_some((name, install))
            })
            .collect::<Vec<_>>();
        versions.sort_by(|a, b| cmp_semver_desc(&a.0, &b.0));
        out.extend(
            versions
                .into_iter()
                .map(|(_, path)| path.to_string_lossy().into_owned()),
        );
    }
    out
}

fn nvm_windows_dirs(dirs: &WindowsDirs<'_>) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(symlink) = windows_dir(dirs.nvm_symlink, "") {
        out.push(symlink);
    }
    let roots: Vec<PathBuf> = if let Some(explicit) = dirs.nvm_home.filter(|s| !s.is_empty()) {
        vec![PathBuf::from(explicit)]
    } else {
        [
            dirs.app_data
                .filter(|s| !s.is_empty())
                .map(|r| Path::new(r).join("nvm")),
            dirs.local_app_data
                .filter(|s| !s.is_empty())
                .map(|r| Path::new(r).join("nvm")),
        ]
        .into_iter()
        .flatten()
        .collect()
    };
    for root in roots {
        let mut versions = fs::read_dir(root)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name().into_string().ok()?;
                if !name.starts_with(['v', 'V']) {
                    return None;
                }
                let path = entry.path();
                path.is_dir().then_some((name, path))
            })
            .collect::<Vec<_>>();
        versions.sort_by(|a, b| cmp_semver_desc(&a.0, &b.0));
        out.extend(
            versions
                .into_iter()
                .map(|(_, path)| path.to_string_lossy().into_owned()),
        );
    }
    out
}

fn scoop_dirs(dirs: &WindowsDirs<'_>) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(shims) = dirs
        .scoop
        .and_then(|s| windows_dir(Some(s), "shims"))
        .or_else(|| windows_dir(dirs.home, r"scoop\shims"))
    {
        out.push(shims);
    }
    let scoop_root = dirs
        .scoop
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            dirs.home
                .filter(|s| !s.is_empty())
                .map(|h| Path::new(h).join("scoop"))
        });
    if let Some(scoop_root) = scoop_root {
        for app in ["nodejs-lts", "nodejs"] {
            let mut versions = fs::read_dir(scoop_root.join("apps").join(app))
                .into_iter()
                .flatten()
                .flatten()
                .filter_map(|entry| {
                    let name = entry.file_name().into_string().ok()?;
                    if name.starts_with('.') || name.eq_ignore_ascii_case("current") {
                        return None;
                    }
                    let path = entry.path();
                    path.is_dir().then_some((name, path))
                })
                .collect::<Vec<_>>();
            versions.sort_by(|a, b| cmp_semver_desc(&a.0, &b.0));
            out.extend(
                versions
                    .into_iter()
                    .map(|(_, path)| path.to_string_lossy().into_owned()),
            );
        }
    }
    out
}

fn windows_search_list(
    paths: impl IntoIterator<Item = String>,
    dirs: &WindowsDirs<'_>,
) -> Vec<PathBuf> {
    let mut seen = HashSet::new();
    paths
        .into_iter()
        // https://docs.npmjs.com/cli/v11/configuring-npm/folders#executables
        .chain(windows_dir(dirs.app_data, "npm"))
        .chain(
            crate::harness::cli::CLIS
                .iter()
                .flat_map(|cli| cli.windows_install_dirs(dirs)),
        )
        .chain(fnm_install_dirs(dirs))
        .chain(nvm_windows_dirs(dirs))
        .chain(windows_dir(dirs.program_files, "nodejs"))
        .chain(
            dirs.volta_home
                .and_then(|v| windows_dir(Some(v), "bin"))
                .or_else(|| windows_dir(dirs.local_app_data, r"Volta\bin")),
        )
        .chain(windows_dir(dirs.program_files, "Volta"))
        .chain(
            dirs.pnpm_home
                .and_then(|p| windows_dir(Some(p), ""))
                .or_else(|| windows_dir(dirs.local_app_data, "pnpm")),
        )
        .chain(
            dirs.bun_install
                .and_then(|b| windows_dir(Some(b), "bin"))
                .or_else(|| windows_dir(dirs.home, r".bun\bin")),
        )
        .chain(scoop_dirs(dirs))
        .chain(windows_dir(dirs.local_app_data, r"Microsoft\WinGet\Links"))
        .chain(
            dirs.cargo_home
                .and_then(|c| windows_dir(Some(c), "bin"))
                .or_else(|| windows_dir(dirs.home, r".cargo\bin")),
        )
        .chain(
            dirs.mise_data_dir
                .and_then(|m| windows_dir(Some(m), "shims"))
                .or_else(|| windows_dir(dirs.local_app_data, r"mise\shims")),
        )
        .chain(windows_dir(dirs.home, r".local\bin"))
        .chain(windows_dir(dirs.program_files, r"PowerShell\7"))
        .chain(windows_dir(dirs.program_files, r"Git\cmd"))
        .chain(windows_dir(dirs.local_app_data, r"Programs\Git\cmd"))
        // Windows PowerShell 的系統位置，即使服務的 PATH 未包含也能找到。
        // https://learn.microsoft.com/powershell/scripting/windows-powershell/starting-windows-powershell
        .chain(windows_dir(
            dirs.system_root,
            r"System32\WindowsPowerShell\v1.0",
        ))
        .filter(|p| {
            let valid = crate::winpath::is_absolute(p)
                || (cfg!(not(windows)) && Path::new(p).is_absolute() && Path::new(p).is_dir());
            valid
                && seen.insert(
                    crate::winpath::comparison_key(p)
                        .trim_end_matches('/')
                        .to_owned(),
                )
        })
        .map(PathBuf::from)
        .collect()
}

/// 搜尋清單：目前 PATH 中的絕對路徑，接著是 nvm（current，再依版本由新到舊）、
/// 家目錄下的常見安裝位置與系統位置；保留第一次出現的順序並去除重複。
pub fn search_list(path: Option<&OsStr>, home: Option<&Path>) -> Vec<PathBuf> {
    search_list_full(path, home, None, None, None, false)
}

/// 依 `Native` 建立搜尋清單：`live_env` 為 `true` 時一併讀取即時 Windows 登錄檔 `Path` 與工具目錄變數。
pub fn search_list_with_native(native: &crate::native::Native) -> Vec<PathBuf> {
    search_list_full(
        native.path.as_deref(),
        native.home.as_deref(),
        Some(&native.claude_dir),
        Some(&native.codex_dir),
        Some(&native.agy_dir),
        native.live_env,
    )
}

fn search_list_full(
    path: Option<&OsStr>,
    home: Option<&Path>,
    claude_dir: Option<&Path>,
    codex_dir: Option<&Path>,
    agy_dir: Option<&Path>,
    live_env: bool,
) -> Vec<PathBuf> {
    if cfg!(windows) {
        let env_opt = |name: &str| {
            if live_env {
                crate::system::windows_live_env(name)
            } else {
                None
            }
        };
        let app_data = env_opt("APPDATA");
        let local_app_data = env_opt("LOCALAPPDATA");
        let system_root = env_opt("SystemRoot");
        let program_files = env_opt("ProgramFiles");
        let nvm_home = env_opt("NVM_HOME");
        let nvm_symlink = env_opt("NVM_SYMLINK");
        let fnm_dir = env_opt("FNM_DIR");
        let scoop = env_opt("SCOOP");
        let volta_home = env_opt("VOLTA_HOME");
        let pnpm_home = env_opt("PNPM_HOME");
        let bun_install = env_opt("BUN_INSTALL");
        let cargo_home = env_opt("CARGO_HOME");
        let mise_data_dir = env_opt("MISE_DATA_DIR");
        let dirs = WindowsDirs {
            home: home.and_then(Path::to_str),
            app_data: app_data.as_deref(),
            local_app_data: local_app_data.as_deref(),
            system_root: system_root.as_deref(),
            program_files: program_files.as_deref(),
            claude_dir,
            codex_dir,
            agy_dir,
            nvm_home: nvm_home.as_deref(),
            nvm_symlink: nvm_symlink.as_deref(),
            fnm_dir: fnm_dir.as_deref(),
            scoop: scoop.as_deref(),
            volta_home: volta_home.as_deref(),
            pnpm_home: pnpm_home.as_deref(),
            bun_install: bun_install.as_deref(),
            cargo_home: cargo_home.as_deref(),
            mise_data_dir: mise_data_dir.as_deref(),
        };
        let reg_paths = if live_env {
            crate::system::windows_registry_path()
        } else {
            Vec::new()
        };
        let paths = path
            .into_iter()
            .flat_map(std::env::split_paths)
            .filter_map(|p| p.into_os_string().into_string().ok())
            .chain(reg_paths);
        return windows_search_list(paths, &dirs);
    }
    let _ = (claude_dir, codex_dir, agy_dir, live_env);
    let mut list = Vec::new();
    if let Some(path) = path {
        list.extend(std::env::split_paths(path).filter(|directory| directory.is_absolute()));
    }
    if let Some(home) = home.filter(|home| home.is_absolute()) {
        let nvm = home.join(".nvm").join("versions").join("node");
        let current = nvm.join("current").join("bin");
        if current.is_dir() {
            list.push(current);
        }
        list.extend(nvm_versions(&nvm));
        list.extend(HOME_BINS.iter().map(|relative| home.join(relative)));
    }
    list.extend(SYSTEM_BINS.iter().map(PathBuf::from));
    let mut seen = HashSet::new();
    list.retain(|directory| seen.insert(directory.clone()));
    list
}

/// `~/.nvm/versions/node/v*/bin`，依語意化版本由新到舊；無法解析的版本放最後。
fn nvm_versions(root: &Path) -> Vec<PathBuf> {
    let mut versions = fs::read_dir(root)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let version = version(name.strip_prefix('v')?);
            let bin = entry.path().join("bin");
            bin.is_dir().then_some((version, name, bin))
        })
        .collect::<Vec<_>>();
    versions.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    versions.into_iter().map(|(_, _, bin)| bin).collect()
}

fn version(text: &str) -> Option<(u64, u64, u64)> {
    let mut parts = text.split('.').map(|part| {
        let digits = part
            .split(|character: char| !character.is_ascii_digit())
            .next()
            .unwrap_or_default();
        digits.parse::<u64>().ok()
    });
    let major = parts.next().flatten()?;
    let minor = parts.next().flatten().unwrap_or(0);
    let patch = parts.next().flatten().unwrap_or(0);
    Some((major, minor, patch))
}

fn is_untrusted_mount_point(err: &std::io::Error) -> bool {
    err.raw_os_error() == Some(ERROR_UNTRUSTED_MOUNT_POINT)
}

fn is_reparse_metadata(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0
    }
    #[cfg(not(windows))]
    {
        false
    }
}

/// 逐段透過 `symlink_metadata` 與 `read_link` 在使用者空間解開符號連結／NTFS 目錄聯結（最多 16 層）。
/// Windows 遇到 `ERROR_UNTRUSTED_MOUNT_POINT`（448）時仍可讀取重解析點本身並取得真實實體路徑；
/// 路徑中沒有任何重解析點、目標不存在或超過跳數上限時傳回 `None`。
pub(crate) fn resolve_reparse_chain(path: &Path) -> Option<PathBuf> {
    use std::path::Component;
    const MAX_HOPS: usize = 16;

    let mut current = crate::winpath::strip_verbatim_path(path.to_path_buf());
    if !current.is_absolute() {
        return None;
    }
    let mut hops = 0usize;
    loop {
        if !current.is_absolute() {
            return None;
        }
        let mut comps = current.components();
        let mut prefix = PathBuf::new();
        let mut expanded = None;
        while let Some(comp) = comps.next() {
            match comp {
                Component::Prefix(p) => prefix.push(p.as_os_str()),
                Component::RootDir => prefix.push(comp.as_os_str()),
                Component::CurDir => {}
                Component::ParentDir => {
                    prefix.pop();
                }
                Component::Normal(seg) => {
                    prefix.push(seg);
                    let meta = fs::symlink_metadata(&prefix).ok()?;
                    let link_target = if is_reparse_metadata(&meta) {
                        fs::read_link(&prefix).ok()
                    } else {
                        None
                    };
                    if let Some(raw_target) = link_target {
                        hops += 1;
                        if hops > MAX_HOPS {
                            return None;
                        }
                        let cleaned = crate::winpath::strip_verbatim_path(raw_target);
                        let mut next = if cleaned.is_absolute() {
                            cleaned
                        } else {
                            prefix.parent()?.join(cleaned)
                        };
                        for rem in comps {
                            next.push(rem.as_os_str());
                        }
                        expanded = Some(crate::winpath::strip_verbatim_path(next));
                        break;
                    }
                }
            }
        }
        match expanded {
            Some(next) => current = next,
            None => return (hops > 0).then_some(prefix),
        }
    }
}

fn metadata_is_executable(metadata: &fs::Metadata) -> bool {
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// 解析可執行檔：一般情況保留原路徑（讓同目錄的相依工具可照原連結位置找到）；
/// 若因 Win32 錯誤 448 無法穿越目錄聯結，則解開重解析點並傳回真實實體執行檔路徑，確保 `CreateProcessW` 能啟動。
pub fn resolve_executable(path: &Path) -> Option<PathBuf> {
    resolve_executable_with(path, |p| fs::metadata(p))
}

fn resolve_executable_with(
    path: &Path,
    meta_fn: impl Fn(&Path) -> std::io::Result<fs::Metadata>,
) -> Option<PathBuf> {
    match meta_fn(path) {
        Ok(metadata) => metadata_is_executable(&metadata).then(|| path.to_path_buf()),
        Err(err) if is_untrusted_mount_point(&err) => {
            let resolved = resolve_reparse_chain(path)?;
            let metadata = meta_fn(&resolved).ok()?;
            metadata_is_executable(&metadata).then_some(resolved)
        }
        Err(_) => None,
    }
}

/// 一般檔案（跟隨符號連結；Windows 遇錯誤 448 時解開重解析點核對）且具執行權限。
pub fn is_executable(path: &Path) -> bool {
    resolve_executable(path).is_some()
}

fn executable_names(name: &str, windows: bool) -> Vec<String> {
    if !windows
        || [".exe", ".cmd", ".bat"]
            .iter()
            .any(|ext| name.to_ascii_lowercase().ends_with(ext))
    {
        return vec![name.to_owned()];
    }
    // Windows 的 npm 同時附帶給 Unix 用的無副檔名腳本，不能把它選在 npm.cmd 前面。
    [".exe", ".cmd", ".bat"]
        .map(|extension| format!("{name}{extension}"))
        .into()
}

fn matches(directory: &Path, name: &str) -> Vec<PathBuf> {
    executable_names(name, cfg!(windows))
        .iter()
        .filter_map(|name| resolve_executable(&directory.join(name)))
        .collect()
}

/// 搜尋清單中第一個可執行的同名檔案。保留找到的路徑本身（不解析符號連結，除非遇 Win32 錯誤 448），
/// 子程序才能在同一目錄找到 nvm 安裝的 node。
pub fn find(name: &str, search: &[PathBuf]) -> Option<PathBuf> {
    search
        .iter()
        .find_map(|directory| matches(directory, name).into_iter().next())
}

/// 所有可執行的同名檔案；指向同一實體檔案者只留第一個，最多 10 個。
pub fn candidates(name: &str, search: &[PathBuf]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut found = Vec::new();
    for path in search.iter().flat_map(|directory| matches(directory, name)) {
        let canonical = match fs::canonicalize(&path) {
            Ok(canonical) => canonical,
            Err(err) if is_untrusted_mount_point(&err) => {
                resolve_reparse_chain(&path).unwrap_or_else(|| path.clone())
            }
            Err(_) => path.clone(),
        };
        let key = if cfg!(windows) {
            PathBuf::from(crate::winpath::comparison_key(&canonical.to_string_lossy()))
        } else {
            canonical
        };
        if seen.insert(key) {
            found.push(path.to_string_lossy().into_owned());
            if found.len() == CANDIDATES {
                break;
            }
        }
    }
    found
}

/// 檢查使用者指定的執行檔：絕對路徑、存在的一般檔案（跟隨符號連結）且可執行。
/// 若在 Windows 遇錯誤 448，自動解開重解析點並改回真實檔案路徑；仍受阻時提示改填真實路徑。
pub fn validate(path: &str) -> Result<String> {
    validate_with(path, |p| fs::metadata(p))
}

fn validate_with(
    path: &str,
    meta_fn: impl Fn(&Path) -> std::io::Result<fs::Metadata>,
) -> Result<String> {
    let path = path.trim();
    if path.len() > PATH_LIMIT {
        bail!("路径过长");
    }
    if !Path::new(path).is_absolute() {
        bail!("路径必须是绝对路径");
    }
    let (target, metadata) = match meta_fn(Path::new(path)) {
        Ok(metadata) => (PathBuf::from(path), metadata),
        Err(err) if is_untrusted_mount_point(&err) => {
            let Some(resolved) = resolve_reparse_chain(Path::new(path)) else {
                bail!("系统安全策略限制访问此目录联结（错误 448），请改填真实文件路径");
            };
            match meta_fn(&resolved) {
                Ok(metadata) => (resolved, metadata),
                Err(err) if is_untrusted_mount_point(&err) => {
                    bail!("系统安全策略限制访问此目录联结（错误 448），请改填真实文件路径");
                }
                Err(_) => bail!("找不到这个文件"),
            }
        }
        Err(_) => bail!("找不到这个文件"),
    };
    if !metadata.is_file() {
        bail!("路径必须指向文件，而不是文件夹");
    }
    if !metadata_is_executable(&metadata) {
        bail!("这个文件不可执行");
    }
    Ok(target.to_string_lossy().into_owned())
}

/// 子程序的 PATH：執行檔所在目錄優先，接著是搜尋清單；含分隔符號的目錄無法表示，略過。
pub fn child_path(executable: &Path, search: &[PathBuf]) -> Option<OsString> {
    let separator = if cfg!(windows) { ';' } else { ':' };
    let mut seen = HashSet::new();
    let directories = executable
        .parent()
        .filter(|directory| directory.is_absolute())
        .map(Path::to_path_buf)
        .into_iter()
        .chain(search.iter().cloned())
        .filter(|directory| !directory.to_string_lossy().contains(separator))
        .filter(|directory| seen.insert(directory.clone()))
        .collect::<Vec<_>>();
    if directories.is_empty() {
        return None;
    }
    std::env::join_paths(directories).ok()
}

/// Windows 上 npm／pnpm／yarn 產生的 `.cmd` 包裝腳本解開後的直接啟動目標：改為直接啟動原生 `.exe`
/// （如 `node.exe`）並帶入對應的 JS 入口腳本，不經 `cmd.exe`：
/// - `portable_pty` 在 Windows 上以 MSVCRT `\"` 跳脫參數再直接交給 `CreateProcessW`，若目標是 `.cmd`，
///   `cmd.exe` 不認 `\"` 會把 Codex 的 `-c hooks.…` 引號與逗號拆壞，且不支援 UNC／`\\?\` 工作目錄；
/// - `std::process::Command`（Rust 1.77.2+）對含雙引號參數的 `.cmd` 會直接拒絕啟動。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowsCmdLaunch {
    pub program: PathBuf,
    pub prefix_args: Vec<String>,
    pub node_path: Option<String>,
}

/// 供 `agents::checks::run` 使用：在 Windows 上解開 npm／pnpm／yarn 的 `.cmd` 包裝腳本。
pub fn unwrap_windows_cmd_shim(
    program: &Path,
    path: Option<&OsString>,
    explicit_env: &[(String, String)],
) -> Option<WindowsCmdLaunch> {
    if !cfg!(windows) {
        return None;
    }
    let fallback_path;
    let effective_path = match path {
        Some(p) => Some(p),
        None => {
            fallback_path = std::env::var_os("PATH");
            fallback_path.as_ref()
        }
    };
    let search = effective_path
        .map(|p| std::env::split_paths(p).collect::<Vec<_>>())
        .unwrap_or_default();
    let existing_node_path = explicit_env
        .iter()
        .rev()
        .find(|(k, _)| k.eq_ignore_ascii_case("NODE_PATH"))
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var("NODE_PATH").ok());
    resolve_cmd_shim(program, &search, existing_node_path.as_deref())
}

/// 供 `holder::start` 與 `sessions::open_local` 使用：依子程序環境清單在 Windows 上解開 `.cmd` 包裝腳本。
pub fn unwrap_windows_cmd_for_env(
    program: &Path,
    explicit_env: &[(String, String)],
    env_remove: &[String],
) -> Option<WindowsCmdLaunch> {
    if !cfg!(windows) {
        return None;
    }
    let removed = |key: &str| env_remove.iter().any(|k| k.eq_ignore_ascii_case(key));
    let path_os = explicit_env
        .iter()
        .rev()
        .find(|(k, _)| k.eq_ignore_ascii_case("PATH"))
        .map(|(_, v)| OsString::from(v))
        .or_else(|| {
            (!removed("PATH"))
                .then(|| std::env::var_os("PATH"))
                .flatten()
        });
    let search = path_os
        .as_deref()
        .map(|p| std::env::split_paths(p).collect::<Vec<_>>())
        .unwrap_or_default();
    let existing_node_path = explicit_env
        .iter()
        .rev()
        .find(|(k, _)| k.eq_ignore_ascii_case("NODE_PATH"))
        .map(|(_, v)| v.clone())
        .or_else(|| {
            (!removed("NODE_PATH"))
                .then(|| std::env::var("NODE_PATH").ok())
                .flatten()
        });
    resolve_cmd_shim(program, &search, existing_node_path.as_deref())
}

fn resolve_cmd_shim(
    program: &Path,
    search: &[PathBuf],
    existing_node_path: Option<&str>,
) -> Option<WindowsCmdLaunch> {
    let ext = program.extension()?.to_str()?;
    if !ext.eq_ignore_ascii_case("cmd") && !ext.eq_ignore_ascii_case("bat") {
        return None;
    }
    let resolved_buf;
    let (program, meta) = match fs::metadata(program) {
        Ok(meta) => (program, meta),
        Err(err) if is_untrusted_mount_point(&err) => {
            resolved_buf = resolve_reparse_chain(program)?;
            let meta = fs::metadata(&resolved_buf).ok()?;
            (resolved_buf.as_path(), meta)
        }
        Err(_) => return None,
    };
    if !meta.is_file() || meta.len() > 32 * 1024 {
        return None;
    }
    let content = fs::read_to_string(program).ok()?;
    parse_cmd_shim(program, &content, search, existing_node_path)
}

fn parse_cmd_shim(
    program: &Path,
    content: &str,
    search: &[PathBuf],
    existing_node_path: Option<&str>,
) -> Option<WindowsCmdLaunch> {
    let shim_dir = crate::winpath::strip_verbatim_path(program.parent()?.to_path_buf());
    if !shim_dir.is_absolute() {
        return None;
    }
    let mut default_prog: Option<String> = None;
    let mut node_path_plain: Option<String> = None;
    let mut node_path_append: Option<String> = None;

    for line in content.lines() {
        for segment in split_unquoted_ampersands(line) {
            let trimmed = segment.trim().trim_start_matches('@').trim_start();
            if trimmed.len() <= 4 || !trimmed[..4].eq_ignore_ascii_case("set ") {
                continue;
            }
            let assign = unquote_outer(trimmed[4..].trim());
            let Some((name, val)) = assign.split_once('=') else {
                continue;
            };
            let name = name.trim();
            let val = unquote_outer(val.trim());
            if name.eq_ignore_ascii_case("_prog") {
                let stem = crate::winpath::executable_name(val);
                if is_safe_interpreter_stem(stem) {
                    default_prog = Some(stem.to_ascii_lowercase());
                }
            } else if name.eq_ignore_ascii_case("NODE_PATH") && !val.is_empty() {
                if contains_ascii_case_insensitive(val, "%NODE_PATH%") {
                    node_path_append = Some(val.to_string());
                } else {
                    node_path_plain = Some(val.to_string());
                }
            }
        }
    }

    let node_path = resolve_shim_node_path(
        node_path_plain.as_deref(),
        node_path_append.as_deref(),
        existing_node_path,
        &shim_dir,
    );

    for line in content.lines() {
        let trimmed = line.trim();
        let Some(before_star) = trimmed.strip_suffix("%*") else {
            continue;
        };
        let mut cmd_part = before_star
            .rsplit_once("||")
            .map_or(before_star, |(_, rhs)| rhs)
            .trim();
        if cmd_part
            .get(..6)
            .is_some_and(|p| p.eq_ignore_ascii_case("title "))
        {
            let Some((_, after_title)) = cmd_part.split_once('&') else {
                continue;
            };
            cmd_part = after_title.trim();
        }
        cmd_part = cmd_part.trim_start_matches('@').trim();
        let Some(tokens) = split_batch_tokens(cmd_part) else {
            continue;
        };
        if tokens.len() < 2 {
            continue;
        }
        let stem = if tokens[0].eq_ignore_ascii_case("%_prog%") {
            let Some(ref prog) = default_prog else {
                continue;
            };
            prog.clone()
        } else {
            let expanded = expand_dp0(&tokens[0], &shim_dir);
            if expanded.contains('%') {
                continue;
            }
            crate::winpath::executable_name(&expanded).to_ascii_lowercase()
        };
        if !is_safe_interpreter_stem(&stem) {
            continue;
        }

        let mut prefix_args = Vec::with_capacity(tokens.len() - 1);
        let mut bad_middle = false;
        for token in &tokens[1..tokens.len() - 1] {
            let expanded = expand_dp0(token, &shim_dir);
            if expanded.contains('%') {
                bad_middle = true;
                break;
            }
            prefix_args.push(expanded);
        }
        if bad_middle {
            continue;
        }

        let raw_script = expand_dp0(tokens.last()?, &shim_dir);
        if raw_script.contains('%') {
            continue;
        }
        let normalized_script = if cfg!(windows) {
            raw_script
        } else {
            raw_script.replace('\\', "/")
        };
        let script_path = PathBuf::from(&normalized_script);
        if !script_path.is_absolute() || !script_path.is_file() {
            continue;
        }

        let exe_name = format!("{stem}.exe");
        let exe = std::iter::once(&shim_dir)
            .chain(search.iter())
            .find_map(|dir| resolve_executable(&dir.join(&exe_name)))?;

        prefix_args.push(script_path.to_string_lossy().into_owned());
        return Some(WindowsCmdLaunch {
            program: crate::winpath::strip_verbatim_path(exe),
            prefix_args,
            node_path,
        });
    }
    None
}

fn is_safe_interpreter_stem(stem: &str) -> bool {
    !stem.is_empty()
        && !matches!(
            stem.to_ascii_lowercase().as_str(),
            "cmd" | "powershell" | "pwsh"
        )
        && stem
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_'))
}

fn unquote_outer(text: &str) -> &str {
    text.strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(text)
}

fn split_unquoted_ampersands(line: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut in_quotes = false;
    let mut start = 0;
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => in_quotes = !in_quotes,
            b'&' if !in_quotes => {
                parts.push(&line[start..i]);
                if i + 1 < bytes.len() && bytes[i + 1] == b'&' {
                    i += 1;
                }
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    parts.push(&line[start..]);
    parts
}

fn split_batch_tokens(text: &str) -> Option<Vec<String>> {
    let mut tokens = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(&ch) = chars.peek() {
        if ch.is_whitespace() {
            chars.next();
            continue;
        }
        let mut token = String::new();
        if ch == '"' {
            chars.next();
            let mut closed = false;
            for next in chars.by_ref() {
                if next == '"' {
                    closed = true;
                    break;
                }
                token.push(next);
            }
            if !closed {
                return None;
            }
        } else {
            while let Some(&next) = chars.peek() {
                if next.is_whitespace() || next == '"' {
                    break;
                }
                token.push(next);
                chars.next();
            }
        }
        tokens.push(token);
    }
    Some(tokens)
}

fn expand_dp0(raw: &str, shim_dir: &Path) -> String {
    let base_cow = shim_dir.to_string_lossy();
    let base = base_cow.trim_end_matches(['\\', '/']);
    let mut out = String::with_capacity(raw.len() + base.len());
    let mut rest = raw;
    while !rest.is_empty() {
        let matched = rest.get(..5).is_some_and(|prefix| {
            prefix.eq_ignore_ascii_case("%~dp0") || prefix.eq_ignore_ascii_case("%dp0%")
        });
        if matched {
            rest = &rest[5..];
            if rest.starts_with(['\\', '/']) {
                rest = &rest[1..];
                out.push_str(base);
                out.push(std::path::MAIN_SEPARATOR);
            } else if rest.is_empty() || rest.starts_with(';') {
                out.push_str(base);
            } else {
                out.push_str(base);
                out.push(std::path::MAIN_SEPARATOR);
            }
        } else {
            let ch = rest.chars().next().unwrap();
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}

fn contains_ascii_case_insensitive(haystack: &str, needle: &str) -> bool {
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|window| window.eq_ignore_ascii_case(needle.as_bytes()))
}

fn replace_ascii_case_insensitive(haystack: &str, needle: &str, replacement: &str) -> String {
    let mut out = String::with_capacity(haystack.len());
    let mut rest = haystack;
    while !rest.is_empty() {
        if rest
            .get(..needle.len())
            .is_some_and(|p| p.eq_ignore_ascii_case(needle))
        {
            out.push_str(replacement);
            rest = &rest[needle.len()..];
        } else {
            let ch = rest.chars().next().unwrap();
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}

fn resolve_shim_node_path(
    plain: Option<&str>,
    append: Option<&str>,
    existing: Option<&str>,
    shim_dir: &Path,
) -> Option<String> {
    let existing = existing.filter(|s| !s.is_empty());
    let raw = match (existing, append, plain) {
        (Some(prev), Some(tpl), _) => replace_ascii_case_insensitive(tpl, "%NODE_PATH%", prev),
        (Some(prev), None, Some(base)) => format!("{base};{prev}"),
        (None, _, Some(base)) => base.to_string(),
        (None, Some(tpl), None) => replace_ascii_case_insensitive(tpl, "%NODE_PATH%", "")
            .trim_matches(';')
            .to_string(),
        (_, None, None) => return None,
    };
    if raw.contains('%') && !contains_ascii_case_insensitive(&raw, "dp0") {
        return None;
    }
    let expanded = expand_dp0(&raw, shim_dir);
    (!expanded.contains('%') && !expanded.is_empty()).then_some(expanded)
}

/// 停用 Antigravity CLI（`agy`）背景自動更新（`--bg-updater`）的官方環境變數名稱與預設值。
pub const AGY_DISABLE_AUTO_UPDATE_ENV: &str = "AGY_CLI_DISABLE_AUTO_UPDATE";
pub const AGY_DISABLE_AUTO_UPDATE_VALUE: &str = "true";

/// 若父程序環境（`inherited_present`）與顯式環境變數清單（`explicit_env`）皆未設定
/// `AGY_CLI_DISABLE_AUTO_UPDATE`，傳回預設應注入的鍵值對；任一方已設定時傳回 `None`，保留原值。
pub(crate) fn default_child_env_pair(
    explicit_env: &[(String, String)],
    inherited_present: bool,
) -> Option<(&'static str, &'static str)> {
    if inherited_present
        || explicit_env
            .iter()
            .any(|(name, _)| name == AGY_DISABLE_AUTO_UPDATE_ENV)
    {
        None
    } else {
        Some((AGY_DISABLE_AUTO_UPDATE_ENV, AGY_DISABLE_AUTO_UPDATE_VALUE))
    }
}

pub(crate) fn apply_default_child_env_vec_with(
    env: &mut Vec<(String, String)>,
    inherited_present: bool,
) {
    if let Some((name, value)) = default_child_env_pair(env, inherited_present) {
        env.push((name.to_string(), value.to_string()));
    }
}

/// 為子程序環境變數清單補上預設值（會話、一般終端與附屬終端共用）。
pub fn apply_default_child_env_vec(env: &mut Vec<(String, String)>) {
    apply_default_child_env_vec_with(env, std::env::var_os(AGY_DISABLE_AUTO_UPDATE_ENV).is_some());
}

/// 為 `std::process::Command` 補上子程序預設環境變數（尊重父環境與 `explicit_env` 既有設定）。
pub fn apply_default_child_env_std(
    command: &mut std::process::Command,
    explicit_env: &[(String, String)],
) {
    if let Some((name, value)) = default_child_env_pair(
        explicit_env,
        std::env::var_os(AGY_DISABLE_AUTO_UPDATE_ENV).is_some(),
    ) {
        command.env(name, value);
    }
}

/// 為 `tokio::process::Command` 補上子程序預設環境變數（尊重父環境與 `explicit_env` 既有設定）。
pub fn apply_default_child_env_tokio(
    command: &mut tokio::process::Command,
    explicit_env: &[(String, String)],
) {
    apply_default_child_env_std(command.as_std_mut(), explicit_env);
}

/// 在隔離的子測試程序中以指定環境變數重跑單一 `--exact` 單元測試：
/// 以 `.output()` 收下子程序輸出（避免寫入父測試輸出干擾驗證腳本統計），並斷言結束碼成功且實際通過 1 項測試。
#[cfg(test)]
pub(crate) fn rerun_exact_test_with_env(
    exact_test_path: &str,
    set_vars: &[(&str, &str)],
    remove_vars: &[&str],
) {
    let mut cmd =
        std::process::Command::new(std::env::current_exe().expect("無法取得目前測試執行檔路徑"));
    for name in remove_vars {
        cmd.env_remove(name);
    }
    for (name, value) in set_vars {
        cmd.env(name, value);
    }
    let output = cmd
        .args(["--exact", exact_test_path])
        .output()
        .expect("無法啟動隔離子測試程序");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success() && stdout.contains("1 passed; 0 failed;"),
        "隔離子測試 `{exact_test_path}` 未實際通過 1 項（status={:?}）：\nstdout:\n{stdout}\nstderr:\n{stderr}",
        output.status.code()
    );
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn executable(path: &Path) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "#!/usr/bin/env node\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn windows_search_defaults_follow_path_and_deduplicate_equivalent_locations() {
        let dirs = WindowsDirs {
            home: Some(r"C:\Users\Demo"),
            app_data: Some(r"C:\Users\Demo\AppData\Roaming"),
            local_app_data: Some(r"C:\Users\Demo\AppData\Local"),
            system_root: Some(r"C:\Windows"),
            program_files: Some(r"C:\Program Files"),
            ..Default::default()
        };
        let search = windows_search_list(
            [
                r"C:\Tools".into(),
                "relative".into(),
                "c:/users/demo/.local/bin/".into(),
            ],
            &dirs,
        );
        assert_eq!(
            search,
            [
                r"C:\Tools",
                "c:/users/demo/.local/bin/",
                r"C:\Users\Demo\AppData\Roaming\npm",
                r"C:\Users\Demo\AppData\Local\Programs\OpenAI\Codex\bin",
                r"C:\Users\Demo\AppData\Local\agy\bin",
                r"C:\Users\Demo\AppData\Local\Programs\Antigravity\bin",
                r"C:\Users\Demo\AppData\Local\Programs\Antigravity",
                r"C:\Program Files\nodejs",
                r"C:\Users\Demo\AppData\Local\Volta\bin",
                r"C:\Program Files\Volta",
                r"C:\Users\Demo\AppData\Local\pnpm",
                r"C:\Users\Demo\.bun\bin",
                r"C:\Users\Demo\scoop\shims",
                r"C:\Users\Demo\AppData\Local\Microsoft\WinGet\Links",
                r"C:\Users\Demo\.cargo\bin",
                r"C:\Users\Demo\AppData\Local\mise\shims",
                r"C:\Program Files\PowerShell\7",
                r"C:\Program Files\Git\cmd",
                r"C:\Users\Demo\AppData\Local\Programs\Git\cmd",
                r"C:\Windows\System32\WindowsPowerShell\v1.0",
            ]
            .map(PathBuf::from)
        );
        assert_eq!(
            executable_names("npm", true),
            ["npm.exe", "npm.cmd", "npm.bat"]
        );
        assert_eq!(executable_names("PowerShell.EXE", true), ["PowerShell.EXE"]);
        assert_eq!(executable_names("npm", false), ["npm"]);
    }

    #[test]
    fn windows_search_scans_fnm_nvm_and_scoop_physical_versions_newest_first() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let fnm = root.join("fnm");
        for ver in ["v20.11.0", "v22.14.0-alpha.1", "v22.14.0", "v18.19.1"] {
            fs::create_dir_all(fnm.join("node-versions").join(ver).join("installation")).unwrap();
        }
        // 缺少 installation 子目錄的不納入。
        fs::create_dir_all(fnm.join("node-versions").join("v23.0.0")).unwrap();

        let nvm = root.join("nvm");
        for ver in ["v20.10.0", "v22.2.0"] {
            fs::create_dir_all(nvm.join(ver)).unwrap();
        }

        let scoop = root.join("scoop");
        for ver in ["20.18.0", "22.13.1", "current"] {
            fs::create_dir_all(scoop.join("apps/nodejs-lts").join(ver)).unwrap();
        }
        fs::create_dir_all(scoop.join("apps/nodejs/23.6.0")).unwrap();

        let dirs = WindowsDirs {
            fnm_dir: fnm.to_str(),
            nvm_home: nvm.to_str(),
            nvm_symlink: Some(r"D:\nvm4w\nodejs"),
            scoop: scoop.to_str(),
            volta_home: Some(r"D:\Volta"),
            pnpm_home: Some(r"D:\pnpm"),
            bun_install: Some(r"D:\bun"),
            cargo_home: Some(r"D:\cargo"),
            mise_data_dir: Some(r"D:\mise"),
            ..Default::default()
        };
        let list = windows_search_list(std::iter::empty(), &dirs);
        assert_eq!(
            list,
            vec![
                fnm.join("node-versions/v22.14.0/installation"),
                fnm.join("node-versions/v22.14.0-alpha.1/installation"),
                fnm.join("node-versions/v20.11.0/installation"),
                fnm.join("node-versions/v18.19.1/installation"),
                PathBuf::from(r"D:\nvm4w\nodejs"),
                nvm.join("v22.2.0"),
                nvm.join("v20.10.0"),
                PathBuf::from(r"D:\Volta\bin"),
                PathBuf::from(r"D:\pnpm"),
                PathBuf::from(r"D:\bun\bin"),
                scoop.join("apps/nodejs-lts/22.13.1"),
                scoop.join("apps/nodejs-lts/20.18.0"),
                scoop.join("apps/nodejs/23.6.0"),
                PathBuf::from(r"D:\cargo\bin"),
                PathBuf::from(r"D:\mise\shims"),
            ]
        );
    }

    #[test]
    fn reparse_chain_resolution_and_error_448_fallbacks_work_end_to_end() {
        let temp = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let real_dir = root.join("releases/0.177.4/bin");
        let real_exe = real_dir.join("codex");
        executable(&real_exe);

        // 多跳相對與絕對符號連結：active -> ../stage/current，current -> releases/0.177.4。
        fs::create_dir_all(root.join("links")).unwrap();
        fs::create_dir_all(root.join("stage")).unwrap();
        std::os::unix::fs::symlink(root.join("releases/0.177.4"), root.join("stage/current"))
            .unwrap();
        std::os::unix::fs::symlink("../stage/current", root.join("links/active")).unwrap();

        let chained = root.join("links/active/bin/codex");
        assert_eq!(resolve_reparse_chain(&chained), Some(real_exe.clone()));
        // 沒有任何符號連結的實體路徑回傳 None。
        assert_eq!(resolve_reparse_chain(&real_exe), None);

        // 循環符號連結超過跳數上限時安全回傳 None。
        let loop_a = root.join("loop-a");
        let loop_b = root.join("loop-b");
        std::os::unix::fs::symlink(&loop_b, &loop_a).unwrap();
        std::os::unix::fs::symlink(&loop_a, &loop_b).unwrap();
        assert_eq!(resolve_reparse_chain(&loop_a.join("codex")), None);

        // 模擬 Win32 錯誤 448：穿越 links/active 時 metadata 失敗，解開至實體路徑後成功取得真實執行檔。
        let blocked_prefix = root.join("links/active");
        let simulated_meta = |p: &Path| -> std::io::Result<fs::Metadata> {
            if p.starts_with(&blocked_prefix) {
                Err(std::io::Error::from_raw_os_error(
                    ERROR_UNTRUSTED_MOUNT_POINT,
                ))
            } else {
                fs::metadata(p)
            }
        };
        assert_eq!(
            resolve_executable_with(&chained, simulated_meta),
            Some(real_exe.clone())
        );
        assert_eq!(
            validate_with(chained.to_str().unwrap(), simulated_meta).unwrap(),
            real_exe.to_string_lossy()
        );

        // 若解開後仍遭錯誤 448 阻擋（或無重解析點可解），回傳明確的簡體中文指引。
        let always_448 = |_: &Path| -> std::io::Result<fs::Metadata> {
            Err(std::io::Error::from_raw_os_error(
                ERROR_UNTRUSTED_MOUNT_POINT,
            ))
        };
        assert_eq!(
            validate_with(chained.to_str().unwrap(), always_448)
                .unwrap_err()
                .to_string(),
            "系统安全策略限制访问此目录联结（错误 448），请改填真实文件路径"
        );
        assert_eq!(
            validate_with(real_exe.to_str().unwrap(), always_448)
                .unwrap_err()
                .to_string(),
            "系统安全策略限制访问此目录联结（错误 448），请改填真实文件路径"
        );
    }

    #[test]
    fn search_list_orders_path_nvm_and_install_dirs() {
        let directory = tempfile::tempdir().unwrap();
        let home = directory.path();
        let nvm = home.join(".nvm/versions/node");
        for version in [
            "v18.20.4", "v24.16.0", "v24.9.1", "v9.11.2", "vnext", "v20.0.0",
        ] {
            fs::create_dir_all(nvm.join(version).join("bin")).unwrap();
        }
        fs::create_dir_all(nvm.join("v22.0.0")).unwrap();
        fs::create_dir_all(nvm.join("current/bin")).unwrap();
        let path = std::env::join_paths(["/usr/bin", "relative/bin", "/usr/local/bin", "/usr/bin"])
            .unwrap();
        let list = search_list(Some(&path), Some(home));
        let mut expected = vec![PathBuf::from("/usr/bin"), PathBuf::from("/usr/local/bin")];
        expected.push(nvm.join("current/bin"));
        for version in [
            "v24.16.0", "v24.9.1", "v20.0.0", "v18.20.4", "v9.11.2", "vnext",
        ] {
            expected.push(nvm.join(version).join("bin"));
        }
        expected.extend(HOME_BINS.iter().map(|relative| home.join(relative)));
        expected.push(PathBuf::from("/opt/homebrew/bin"));
        assert_eq!(list, expected);
        assert_eq!(
            search_list(None, None),
            vec![
                PathBuf::from("/usr/local/bin"),
                PathBuf::from("/opt/homebrew/bin")
            ]
        );
    }

    #[test]
    fn find_candidates_and_child_path() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let nvm_bin = root.join("nvm/v24/bin");
        let local_bin = root.join("local/bin");
        executable(&nvm_bin.join("codex"));
        fs::create_dir_all(&local_bin).unwrap();
        std::os::unix::fs::symlink(nvm_bin.join("codex"), local_bin.join("codex")).unwrap();
        let other = root.join("other/bin");
        executable(&other.join("codex"));
        let plain = root.join("plain");
        fs::create_dir_all(&plain).unwrap();
        fs::write(plain.join("codex"), "not executable").unwrap();
        fs::create_dir_all(root.join("dir/codex")).unwrap();
        let search = vec![
            root.join("missing"),
            plain.clone(),
            root.join("dir"),
            nvm_bin.clone(),
            local_bin.clone(),
            other.clone(),
        ];
        assert_eq!(find("codex", &search), Some(nvm_bin.join("codex")));
        assert_eq!(find("claude", &search), None);
        // 符號連結與原檔是同一個執行檔，只列一次。
        assert_eq!(
            candidates("codex", &search),
            vec![
                nvm_bin.join("codex").to_string_lossy().into_owned(),
                other.join("codex").to_string_lossy().into_owned(),
            ]
        );
        let path = child_path(
            &nvm_bin.join("codex"),
            &[local_bin.clone(), nvm_bin.clone(), "/a:b".into()],
        )
        .unwrap();
        assert_eq!(
            std::env::split_paths(&path).collect::<Vec<_>>(),
            vec![nvm_bin.clone(), local_bin.clone()]
        );
        assert_eq!(child_path(Path::new("codex"), &[]), None);
    }

    #[test]
    fn custom_paths_must_be_absolute_executable_files() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let tool = root.join("bin/claude");
        executable(&tool);
        let link = root.join("claude-link");
        std::os::unix::fs::symlink(&tool, &link).unwrap();
        let plain = root.join("notes.txt");
        fs::write(&plain, "x").unwrap();
        assert_eq!(
            validate(tool.to_str().unwrap()).unwrap(),
            tool.to_str().unwrap()
        );
        assert_eq!(
            validate(&format!(" {} ", link.display())).unwrap(),
            link.to_str().unwrap()
        );
        let error = |path: &str| validate(path).unwrap_err().to_string();
        assert_eq!(error("bin/claude"), "路径必须是绝对路径");
        assert_eq!(error(""), "路径必须是绝对路径");
        assert_eq!(
            error(root.join("missing").to_str().unwrap()),
            "找不到这个文件"
        );
        assert_eq!(
            error(root.to_str().unwrap()),
            "路径必须指向文件，而不是文件夹"
        );
        assert_eq!(error(plain.to_str().unwrap()), "这个文件不可执行");
        assert_eq!(error(&format!("/{}", "a".repeat(PATH_LIMIT))), "路径过长");
    }
}

#[cfg(test)]
mod effort_tests {
    use super::*;

    #[test]
    fn a_profile_fills_in_only_what_the_launch_did_not_choose() {
        let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
        let profile = Profile {
            id: "p".into(),
            name: "中转站".into(),
            model: Some("opus".into()),
            effort: Some("max".into()),
            mode: Some("manual".into()),
            ..Profile::default()
        };
        // Claude Code：都沒選時三樣都帶（manual 是明確的 default）。
        assert_eq!(
            profile_defaults("claude", &profile, &args(&["--session-id", "x"])),
            args(&[
                "--model",
                "opus",
                "--effort",
                "max",
                "--permission-mode",
                "default"
            ])
        );
        // 新会话頁選了、恢復時帶了這段對話最後用的：不帶；全部不問也不再帶審批模式。
        assert_eq!(
            profile_defaults(
                "claude",
                &profile,
                &args(&[
                    "--resume",
                    "x",
                    "--model=sonnet",
                    "--effort",
                    "high",
                    "--dangerously-skip-permissions"
                ])
            ),
            Vec::<String>::new()
        );
        // 子命令與提示詞開頭的不帶；`--` 之後的不算選了。
        assert!(profile_defaults("claude", &profile, &args(&["mcp", "list"])).is_empty());
        assert_eq!(
            profile_defaults(
                "claude",
                &profile,
                &args(&["--session-id", "x", "--", "--model"])
            )[..2],
            args(&["--model", "opus"])
        );
        // Codex：模型、推理強度（-c）、權限組合；選了的不帶。
        let codex = Profile {
            model: Some("gpt-6.1-sol".into()),
            effort: Some("high".into()),
            mode: Some("auto".into()),
            ..profile.clone()
        };
        assert_eq!(
            profile_defaults("codex", &codex, &args(&["resume", "abc"])),
            args(&[
                "-m",
                "gpt-6.1-sol",
                "-c",
                "model_reasoning_effort=\"high\"",
                "--sandbox",
                "workspace-write",
                "--ask-for-approval",
                "on-request"
            ])
        );
        assert!(profile_defaults(
            "codex",
            &codex,
            &args(&[
                "-m",
                "o3",
                "-c",
                "model_reasoning_effort=\"low\"",
                "--full-auto"
            ])
        )
        .is_empty());
        // Approve for me：帶 --approve-for-me；新会话頁選了別的權限（--sandbox…）就不帶，反過來也一樣。
        let reviewed = Profile {
            mode: Some("auto-review".into()),
            ..codex.clone()
        };
        assert_eq!(
            profile_defaults(
                "codex",
                &reviewed,
                &args(&["-m", "o3", "-c", "model_reasoning_effort=\"low\""])
            ),
            args(&["--approve-for-me"])
        );
        assert!(
            !profile_defaults("codex", &reviewed, &args(&["--sandbox", "read-only"]))
                .contains(&"--approve-for-me".to_string())
        );
        assert!(
            !profile_defaults("codex", &codex, &args(&["--approve-for-me"]))
                .contains(&"--sandbox".to_string())
        );
        // 終端型的沒有這些。
        assert!(profile_defaults("gemini", &profile, &[]).is_empty());
    }

    #[test]
    fn a_profile_summary_shows_where_it_connects_without_the_secret() {
        let var = |name: &str, value: &str| EnvVar {
            name: name.into(),
            value: value.into(),
        };
        let profile = Profile {
            id: "p".into(),
            name: "中转站".into(),
            env: vec![
                var(
                    "ANTHROPIC_BASE_URL",
                    "https://user:pw@relay.example:8443/v1?x=1",
                ),
                var("ANTHROPIC_AUTH_TOKEN", "sk-ant-abcdef1234"),
                var("HTTPS_PROXY", "http://127.0.0.1:7890"),
            ],
            ..Profile::default()
        };
        let summary = profile.summary();
        assert_eq!(summary.endpoint.as_deref(), Some("relay.example:8443"));
        assert_eq!(summary.key.as_deref(), Some("••••1234"));
        // 每個變數的值照實給，金鑰只留尾碼，網址裡的密碼遮起來。
        let values: Vec<(&str, &str)> = summary
            .vars
            .iter()
            .map(|var| (var.name.as_str(), var.value.as_str()))
            .collect();
        assert_eq!(
            values,
            [
                (
                    "ANTHROPIC_BASE_URL",
                    "https://user:••••@relay.example:8443/v1?x=1"
                ),
                ("ANTHROPIC_AUTH_TOKEN", "••••1234"),
                ("HTTPS_PROXY", "http://127.0.0.1:7890"),
            ]
        );
        assert_eq!(summary.proxy.as_deref(), Some("127.0.0.1:7890"));
        assert_eq!(
            summary.env,
            ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "HTTPS_PROXY"]
        );
        // 金鑰的值不在摘要裡。
        assert!(!serde_json::to_string(&summary).unwrap().contains("abcdef"));
        assert!(secret_name("OPENAI_API_KEY") && secret_name("CLAUDE_CODE_OAUTH_TOKEN"));
        assert!(!secret_name("HTTPS_PROXY"));
        assert_eq!(Profile::default().summary().endpoint, None);
    }

    #[test]
    fn profiles_are_checked_and_the_old_settings_become_the_default_one() {
        let profile = |model: Option<&str>, effort: Option<&str>, mode: Option<&str>| Profile {
            id: "p".into(),
            name: " 中转站 ".into(),
            model: model.map(String::from),
            effort: effort.map(String::from),
            mode: mode.map(String::from),
            ..Profile::default()
        };
        let saved =
            validate_profile("claude", profile(Some(" opus "), Some("max"), Some("plan"))).unwrap();
        assert_eq!(saved.name, "中转站");
        assert_eq!(saved.model.as_deref(), Some("opus"));
        // 空白當成沒設。
        assert_eq!(
            validate_profile("claude", profile(Some("  "), None, None))
                .unwrap()
                .model,
            None
        );
        assert!(validate_profile("claude", profile(None, Some("huge"), None)).is_err());
        assert!(validate_profile("claude", profile(None, None, Some("yolo"))).is_err());
        assert!(validate_profile("claude", profile(Some("opus 4"), None, None)).is_err());
        assert!(validate_profile(
            "codex",
            profile(Some("sub2/gpt-6.1-sol"), Some("xhigh"), Some("read-only"))
        )
        .is_ok());
        assert!(validate_profile("codex", profile(None, None, Some("plan"))).is_err());
        // 終端型的沒有模型這些；名稱不能空。
        assert!(validate_profile("gemini", profile(Some("x"), None, None)).is_err());
        assert!(validate_profile(
            "gemini",
            Profile {
                name: "  ".into(),
                ..Profile::default()
            }
        )
        .is_err());
        // 舊版的一份啟動設定與思考強度變成「默认」那一組；沒指定、指定了不存在的都拿預設的。
        let migrated = Profiles::migrated(
            LaunchConfig {
                env: vec![EnvVar {
                    name: "A".into(),
                    value: "1".into(),
                }],
                args: vec!["--add-dir".into(), "/x".into()],
            },
            Some("max".into()),
        );
        assert_eq!(migrated.default, DEFAULT_PROFILE);
        let default = migrated.pick(Some("gone"));
        assert_eq!(
            (default.name.as_str(), default.effort.as_deref()),
            ("默认", Some("max"))
        );
        assert_eq!(default.args, ["--add-dir", "/x"]);
    }
}

#[cfg(test)]
mod launch_tests {
    use super::*;

    fn var(name: &str, value: &str) -> EnvVar {
        EnvVar {
            name: name.into(),
            value: value.into(),
        }
    }

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    fn error(agent: &str, env: Vec<EnvVar>, list: &[&str]) -> String {
        validate_launch(
            agent,
            LaunchConfig {
                env,
                args: args(list),
            },
        )
        .unwrap_err()
        .to_string()
    }

    #[test]
    fn launch_settings_are_checked_before_they_are_saved() {
        let saved = validate_launch(
            "claude",
            LaunchConfig {
                env: vec![var(" ANTHROPIC_BASE_URL ", "https://proxy"), var("_X1", "")],
                args: args(&["--add-dir", "/x", "--model=opus"]),
            },
        )
        .unwrap();
        assert_eq!(
            saved.env,
            [var("ANTHROPIC_BASE_URL", "https://proxy"), var("_X1", "")]
        );
        assert_eq!(
            error("claude", vec![var("1X", "a")], &[]),
            "环境变量名称只能用英文字母、数字和下划线，不能以数字开头：1X"
        );
        assert_eq!(
            error("claude", vec![var("PATH", "/x")], &[]),
            "PATH 由 Tap-Code 照程序路径设置，不能在这里改"
        );
        // 改了 Tap-Code 就找不到對話紀錄的、Tap-Code 自己的設定都不收。
        for name in ["HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
            assert!(error("codex", vec![var(name, "/x")], &[]).contains("找不到"));
        }
        assert!(error("claude", vec![var("TAP_CODE_TOKEN", "x")], &[]).contains("Tap-Code 自己的"));
        assert_eq!(
            error("claude", vec![var("A", "1"), var("A", "2")], &[]),
            "环境变量 A 写了两次"
        );
        assert_eq!(
            error("claude", vec![var("A", "x\ny")], &[]),
            "环境变量 A 的值不能换行"
        );
        assert_eq!(
            error("claude", vec![var(" ", "x")], &[]),
            "环境变量的名称不能为空"
        );
        // Tap-Code 用來對上、恢復對話與掛 statusLine 的參數不收（--x=y 的寫法也一樣）。
        for flag in [
            "--resume",
            "--session-id",
            "-c",
            "--continue",
            "--fork-session",
            "-p",
        ] {
            assert!(error("claude", vec![], &["--verbose", flag]).starts_with(flag));
        }
        assert!(error("claude", vec![], &["--settings={}"]).starts_with("--settings"));
        assert!(error("claude", vec![], &["--effort", "max"]).contains("新会话的思考强度"));
        assert!(error("claude", vec![], &["--add-dir", "/x", "--"]).starts_with("--"));
        // Codex 的 -c 是設定，可以用；子命令不行。
        validate_launch(
            "codex",
            LaunchConfig {
                env: vec![],
                args: args(&["-c", "model_provider=\"proxy\"", "--search"]),
            },
        )
        .unwrap();
        assert!(error("codex", vec![], &["--search", "resume"]).starts_with("resume"));
        assert_eq!(
            error("claude", vec![], &["/x"]),
            "启动参数要从选项开始（以 - 开头），例如 --add-dir"
        );
        assert_eq!(
            error("claude", vec![], &["--x", ""]),
            "启动参数不能为空，也不能太长"
        );
        assert_eq!(error("shell", vec![], &[]), "不支持此 CLI");
        let many = (0..=ENV_LIMIT)
            .map(|index| var(&format!("V{index}"), "1"))
            .collect();
        assert_eq!(error("claude", many, &[]), "环境变量最多 64 个");
    }

    #[test]
    fn codex_skips_default_options_the_request_already_gives() {
        // Codex 給兩次同一個選項就不啟動：新会话頁選了權限、恢復時帶了模型，預設的那一組就不帶。
        let defaults = args(&[
            "--sandbox",
            "workspace-write",
            "-m",
            "gpt-a",
            "--search",
            "-c",
            "model_verbosity=\"high\"",
        ]);
        assert_eq!(
            preset(
                "codex",
                &args(&[
                    "-s",
                    "read-only",
                    "--model=gpt-b",
                    "-c",
                    "model_reasoning_effort=\"high\"",
                    "resume",
                    "abc"
                ]),
                &defaults
            ),
            args(&["--search", "-c", "model_verbosity=\"high\""])
        );
        assert_eq!(
            preset("codex", &args(&["resume", "abc"]), &defaults),
            defaults
        );
        // Claude Code 用後面的那個，照樣帶。
        assert_eq!(
            preset(
                "claude",
                &args(&["--model", "opus"]),
                &args(&["--model", "sonnet"])
            ),
            args(&["--model", "sonnet"])
        );
    }

    #[test]
    fn preset_args_go_first_except_before_claude_subcommands_and_prompts() {
        let defaults = args(&["--add-dir", "/x"]);
        assert_eq!(
            preset("claude", &args(&["--session-id", "s"]), &defaults),
            defaults
        );
        // --add-dir 會把後面的字當成它的值：從子命令、提示詞開始的不加。
        assert!(preset("claude", &args(&["mcp", "list"]), &defaults).is_empty());
        // Codex 的選項放在子命令前面才對（resume 也一樣）。
        assert_eq!(
            preset("codex", &args(&["resume", "abc"]), &defaults),
            defaults
        );
        assert_eq!(preset("codex", &[], &defaults), defaults);
    }

    #[test]
    fn the_fingerprint_follows_the_program_env_and_args_only() {
        let base = LaunchConfig {
            env: vec![var("A", "1")],
            args: args(&["--verbose"]),
        };
        let of =
            |program: &str, config: &LaunchConfig| fingerprint(program, &config.env, &config.args);
        let print = of("/bin/claude", &base);
        assert_eq!(print.len(), 16);
        assert_eq!(print, of("/bin/claude", &base.clone()));
        assert_ne!(print, of("/opt/claude", &base));
        let changed = |change: fn(&mut LaunchConfig)| {
            let mut config = base.clone();
            change(&mut config);
            of("/bin/claude", &config)
        };
        assert_ne!(print, changed(|config| config.env[0].value = "2".into()));
        assert_ne!(print, changed(|config| config.args.clear()));
        assert_ne!(print, of("/bin/claude", &LaunchConfig::default()));
    }

    #[test]
    fn default_child_env_disables_agy_auto_update_unless_already_configured() {
        assert_eq!(
            default_child_env_pair(&[], false),
            Some((AGY_DISABLE_AUTO_UPDATE_ENV, AGY_DISABLE_AUTO_UPDATE_VALUE))
        );
        // 父環境已設定時保留原值，不注入覆蓋。
        assert_eq!(default_child_env_pair(&[], true), None);
        // 顯式清單（如 Agent 配置）已設定時保留原值，不注入覆蓋。
        let custom = vec![(AGY_DISABLE_AUTO_UPDATE_ENV.to_string(), "false".to_string())];
        assert_eq!(default_child_env_pair(&custom, false), None);
        assert_eq!(default_child_env_pair(&custom, true), None);

        let mut env = vec![("TERM".to_string(), "xterm-256color".to_string())];
        apply_default_child_env_vec_with(&mut env, false);
        assert!(env
            .iter()
            .any(|(k, v)| k == AGY_DISABLE_AUTO_UPDATE_ENV && v == "true"));

        let mut inherited_env = vec![("TERM".to_string(), "xterm-256color".to_string())];
        apply_default_child_env_vec_with(&mut inherited_env, true);
        assert!(!inherited_env
            .iter()
            .any(|(k, _)| k == AGY_DISABLE_AUTO_UPDATE_ENV));

        let mut explicit_env = custom.clone();
        apply_default_child_env_vec_with(&mut explicit_env, false);
        assert_eq!(explicit_env, custom);

        // 使用者可在「设置 → Agent」的配置中明確指定 AGY_CLI_DISABLE_AUTO_UPDATE。
        let validated = validate_launch(
            "agy",
            LaunchConfig {
                env: vec![var(AGY_DISABLE_AUTO_UPDATE_ENV, "false")],
                args: vec![],
            },
        )
        .unwrap();
        assert_eq!(validated.env[0].name, AGY_DISABLE_AUTO_UPDATE_ENV);
        assert_eq!(validated.env[0].value, "false");
    }

    #[test]
    fn windows_npm_and_pnpm_cmd_shims_unwrap_to_native_node_exe() {
        let root = tempfile::tempdir().unwrap();
        let npm_dir = root.path().join("npm");
        let node_dir = root.path().join("nodejs");
        let codex_bin = npm_dir
            .join("node_modules")
            .join("@openai")
            .join("codex")
            .join("bin");
        fs::create_dir_all(&codex_bin).unwrap();
        fs::create_dir_all(&node_dir).unwrap();

        let script = codex_bin.join("codex.js");
        fs::write(&script, "#!/usr/bin/env node\n").unwrap();
        let path_node = node_dir.join("node.exe");
        fs::write(&path_node, "fake-node").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&path_node, fs::Permissions::from_mode(0o755)).unwrap();
        }

        // 1. npm v7+ 標準 cmd-shim（含 node 旗標與 PATH 上的 node.exe）。
        let codex_cmd = npm_dir.join("codex.cmd");
        let npm_shim = concat!(
            "@ECHO off\r\n",
            "GOTO start\r\n",
            ":find_dp0\r\n",
            "SET dp0=%~dp0\r\n",
            "EXIT /b\r\n",
            ":start\r\n",
            "SETLOCAL\r\n",
            "CALL :find_dp0\r\n",
            "IF EXIST \"%dp0%\\node.exe\" (\r\n",
            "  SET \"_prog=%dp0%\\node.exe\"\r\n",
            ") ELSE (\r\n",
            "  SET \"_prog=node\"\r\n",
            "  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n",
            ")\r\n",
            "endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\" --no-warnings \"%dp0%\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n",
        );
        fs::write(&codex_cmd, npm_shim).unwrap();

        let resolved = resolve_cmd_shim(&codex_cmd, std::slice::from_ref(&node_dir), None).unwrap();
        assert_eq!(resolved.program, path_node);
        assert_eq!(
            resolved.prefix_args,
            vec![
                "--no-warnings".to_string(),
                script.to_string_lossy().into_owned()
            ]
        );
        assert_eq!(resolved.node_path, None);

        // 2. 同目錄自帶 node.exe（如 nvm-windows）時優先於 PATH 上的 node.exe。
        let bundled_node = npm_dir.join("node.exe");
        fs::write(&bundled_node, "bundled-node").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&bundled_node, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let resolved_bundled =
            resolve_cmd_shim(&codex_cmd, std::slice::from_ref(&node_dir), None).unwrap();
        assert_eq!(resolved_bundled.program, bundled_node);
        fs::remove_file(&bundled_node).unwrap();

        // 3. 舊版 npm / pnpm（IF EXIST "%~dp0\node.exe" 加 NODE_PATH）。
        let pnpm_shim = concat!(
            "@SETLOCAL\r\n",
            "@IF NOT DEFINED NODE_PATH (\r\n",
            "  @SET \"NODE_PATH=%~dp0\\node_modules\"\r\n",
            ") ELSE (\r\n",
            "  @SET \"NODE_PATH=%~dp0\\node_modules;%NODE_PATH%\"\r\n",
            ")\r\n",
            "@IF EXIST \"%~dp0\\node.exe\" (\r\n",
            "  \"%~dp0\\node.exe\"  \"%~dp0\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n",
            ") ELSE (\r\n",
            "  @SET PATHEXT=%PATHEXT:;.JS;=;%\r\n",
            "  node  \"%~dp0\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n",
            ")\r\n",
        );
        fs::write(&codex_cmd, pnpm_shim).unwrap();
        let resolved_pnpm = resolve_cmd_shim(
            &codex_cmd,
            std::slice::from_ref(&node_dir),
            Some("C:\\extra\\modules"),
        )
        .unwrap();
        assert_eq!(resolved_pnpm.program, path_node);
        assert_eq!(
            resolved_pnpm.prefix_args,
            vec![script.to_string_lossy().into_owned()]
        );
        assert_eq!(
            resolved_pnpm.node_path,
            Some(format!(
                "{}{}node_modules;C:\\extra\\modules",
                npm_dir.display(),
                std::path::MAIN_SEPARATOR
            ))
        );

        // 4. 非 node 包裝的自訂批次檔不誤拆，維持原樣回傳 None。
        fs::write(&codex_cmd, "@echo off\r\ncmd /c echo custom %*\r\n").unwrap();
        assert_eq!(
            resolve_cmd_shim(&codex_cmd, std::slice::from_ref(&node_dir), None),
            None
        );
    }
}
