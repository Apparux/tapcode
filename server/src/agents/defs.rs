//! 每一種 CLI 的定義集中在這裡：叫什麼、找哪個程序、怎麼啟動與恢復、掛不掛 Tap-Code 的 hook、中斷用哪個鍵。
//! 內建的是 Claude Code、Codex 與終端；其他 CLI（Gemini CLI、OpenCode…或任意命令）在設定 → Agent 加進來，
//! 都是「終端型」：照終端的方式開會話，不必改別處的程式。
//!
//! 讀它的紀錄（對話視圖、忙閒、排隊、子代理、用量…）不在這裡：在 `harness/` 實作 `Harness` 紀錄外掛並在 `Harnesses::new` 註冊。

use super::releases::{Notes, Registry, Source};
use crate::harness::cli::{self, Cli};
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};

/// 跟 Tap-Code 接到什麼程度。
#[derive(Clone, Copy)]
pub enum Kind {
    /// 接好的 CLI（Claude Code、Codex…）：啟動、恢復、hook、設定檔照它的 [`Cli`]（harness/）。
    Cli(&'static dyn Cli),
    /// 登入用的 shell（$SHELL）。
    Shell,
    /// 其他 CLI：照終端的方式開會話。Tap-Code 不讀它的對話紀錄，也看不出它在忙還是空著。
    Terminal,
}

impl PartialEq for Kind {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Cli(a), Self::Cli(b)) => a.id() == b.id(),
            (Self::Shell, Self::Shell) | (Self::Terminal, Self::Terminal) => true,
            _ => false,
        }
    }
}
impl Eq for Kind {}

impl std::fmt::Debug for Kind {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.label())
    }
}

/// 給頁面的種類：接好的 CLI 寫它的 ID，其他的寫 shell、terminal。
impl Serialize for Kind {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.label())
    }
}

impl Kind {
    /// 會話記的是 CLI 的 ID：接好的照它的 ID，登入用的 shell 是 `shell`，其他的（設定 → Agent 加的）都是
    /// 終端型。
    pub fn of(agent: &str) -> Self {
        match cli::of(agent) {
            Some(cli) => Self::Cli(cli),
            None if agent == SHELL => Self::Shell,
            None => Self::Terminal,
        }
    }

    /// 接好的 CLI 的啟動與設定；終端與加進來的 CLI 沒有。
    pub fn cli(self) -> Option<&'static dyn Cli> {
        match self {
            Self::Cli(cli) => Some(cli),
            Self::Shell | Self::Terminal => None,
        }
    }

    fn label(&self) -> &'static str {
        match self {
            Self::Cli(cli) => cli.id(),
            Self::Shell => "shell",
            Self::Terminal => "terminal",
        }
    }

    /// 全螢幕的 TUI 一啟動就開括號粘貼、跑著的時候一直開著（後端重啟接回時沒記到的照這個，見 sessions.rs
    /// 的 `restored_paste`）。
    pub fn pastes(self) -> bool {
        matches!(self, Self::Cli(_))
    }

    /// 能接著原來的對話重開：恢復、分叉、改了設定之後重新連接。
    pub fn resumes(self) -> bool {
        matches!(self, Self::Cli(_))
    }

    /// 網頁上的審批與提問經 hook 交來（Claude Code 經 `--settings`，Codex 經 `-c hooks.…`）。
    pub fn approval_hooks(self) -> bool {
        self.cli()
            .is_some_and(|cli| cli.hooks().iter().any(|hook| hook.id == "approvals"))
    }

    /// 設定 → Agent 管得到：程序路徑、環境變數與啟動參數。終端照 $SHELL，不在這裡管。
    pub fn configurable(self) -> bool {
        !matches!(self, Self::Shell)
    }

    /// 內建的 CLI 的名稱。
    fn builtin_name(self) -> Option<&'static str> {
        match self {
            Self::Cli(cli) => Some(cli.name()),
            Self::Shell => Some("终端"),
            Self::Terminal => None,
        }
    }
}

/// 終端（登入用的 shell）的 ID。
pub const SHELL: &str = "shell";

/// 內建的 CLI 的 ID（接好的 CLI 與終端）：加進來的 CLI 不能用這些 ID。
pub fn builtin(id: &str) -> bool {
    id == SHELL || cli::of(id).is_some()
}

/// 內建的 CLI 找程序時用的命令名稱；終端照 $SHELL，其他的看加進來時寫的。
pub fn builtin_command(agent: &str) -> Option<&'static str> {
    Kind::of(agent).cli().map(|cli| cli.id())
}

/// 中斷這一輪用的鍵。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Interrupt {
    /// Esc（Claude Code、Codex、Gemini CLI 這類全螢幕的 TUI）。
    Escape,
    /// Ctrl+C（終端、一般的命令列程式）。
    Control,
}

/// 怎麼更新一個 CLI（設定 → Agent 的「更新」）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Update {
    /// 照它自己的命令（接在程序後面，例如 `claude update`）。
    Own(&'static [&'static str]),
    /// 用同一份 node 的 npm 重裝這個套件的最新版。
    Npm(&'static str),
    /// 沒有（自己寫的命令，或不是用 npm 裝的）。
    None,
}

/// 加 CLI 時可以選的範本：常見的終端型 CLI，填好命令名稱與安裝方式。
#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Preset {
    pub id: &'static str,
    pub name: &'static str,
    pub command: &'static str,
    /// 一句話說明。
    pub note: &'static str,
    /// 怎麼安裝（找不到程序時顯示）。
    pub install: &'static str,
    pub interrupt: Interrupt,
    #[serde(skip)]
    pub update: Update,
    /// 去哪裡查新版本與更新說明（沒有的不查）。
    #[serde(skip)]
    pub release: Option<Source>,
}

pub const PRESETS: [Preset; 6] = [
    Preset {
        id: "gemini",
        name: "Gemini CLI",
        command: "gemini",
        note: "Google 的命令行编程代理",
        install: "npm install -g @google/gemini-cli",
        interrupt: Interrupt::Escape,
        update: Update::Npm("@google/gemini-cli"),
        release: Some(Source {
            registry: Registry::Npm("@google/gemini-cli"),
            notes: Notes::Github {
                repo: "google-gemini/gemini-cli",
                prefix: "v",
            },
        }),
    },
    Preset {
        id: "opencode",
        name: "OpenCode",
        command: "opencode",
        note: "开源的终端编程代理，可以接多家模型",
        install: "npm install -g opencode-ai",
        interrupt: Interrupt::Escape,
        update: Update::Own(&["upgrade"]),
        release: Some(Source {
            registry: Registry::Npm("opencode-ai"),
            notes: Notes::Github {
                repo: "sst/opencode",
                prefix: "v",
            },
        }),
    },
    Preset {
        id: "qwen",
        name: "Qwen Code",
        command: "qwen",
        note: "通义千问的命令行编程代理",
        install: "npm install -g @qwen-code/qwen-code",
        interrupt: Interrupt::Escape,
        update: Update::Npm("@qwen-code/qwen-code"),
        release: Some(Source {
            registry: Registry::Npm("@qwen-code/qwen-code"),
            notes: Notes::Github {
                repo: "QwenLM/qwen-code",
                prefix: "v",
            },
        }),
    },
    Preset {
        id: "copilot",
        name: "GitHub Copilot CLI",
        command: "copilot",
        note: "GitHub Copilot 的命令行代理",
        install: "npm install -g @github/copilot",
        interrupt: Interrupt::Escape,
        update: Update::Npm("@github/copilot"),
        release: Some(Source {
            registry: Registry::Npm("@github/copilot"),
            notes: Notes::Github {
                repo: "github/copilot-cli",
                prefix: "v",
            },
        }),
    },
    Preset {
        id: "cursor-agent",
        name: "Cursor CLI",
        command: "cursor-agent",
        note: "Cursor 的命令行代理",
        install: "curl https://cursor.com/install -fsS | bash",
        interrupt: Interrupt::Control,
        update: Update::Own(&["update"]),
        release: None,
    },
    Preset {
        id: "aider",
        name: "Aider",
        command: "aider",
        note: "在终端里跟 AI 结对编程",
        install: "python -m pip install aider-install && aider-install",
        interrupt: Interrupt::Control,
        update: Update::None,
        release: Some(Source {
            registry: Registry::PyPi("aider-chat"),
            notes: Notes::Github {
                repo: "Aider-AI/aider",
                prefix: "v",
            },
        }),
    },
];

pub fn preset(id: &str) -> Option<&'static Preset> {
    PRESETS.iter().find(|preset| preset.id == id)
}

/// 在設定 → Agent 加進來的 CLI（存在設定表的 `ADDED_KEY`，照加進來的順序）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Added {
    pub id: String,
    pub name: String,
    /// 命令名稱（照 PATH 與常見的安裝位置找）或絕對路徑。
    pub command: String,
    /// 從哪個範本加的（決定說明、安裝方式）；自訂的沒有。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    pub interrupt: Interrupt,
}

/// 加進來的 CLI 存在設定表的哪個鍵。
pub const ADDED_KEY: &str = "agents.added";
/// 最多加幾個。
pub const ADDED_LIMIT: usize = 16;
const NAME_LIMIT: usize = 40;
const COMMAND_LIMIT: usize = 4096;

/// 一個 CLI 的名稱：內建的照它的名字，加進來的照你取的，都沒有時用 ID。
pub fn name_of(agent: &str, added: &[Added]) -> String {
    Kind::of(agent)
        .builtin_name()
        .map(str::to_string)
        .or_else(|| {
            added
                .iter()
                .find(|item| item.id == agent)
                .map(|item| item.name.clone())
        })
        .unwrap_or_else(|| agent.to_string())
}

/// 加 CLI 的請求：選範本（`preset`），或自己寫名稱與命令；兩者都給時名稱、命令以寫的為準。
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AddRequest {
    #[serde(default)]
    pub preset: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub interrupt: Option<Interrupt>,
}

/// 名稱：去掉前後空白，不能是空的、不能太長，不能有換行。
fn checked_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty() {
        bail!("名称不能为空");
    }
    if name.chars().count() > NAME_LIMIT || name.contains(['\n', '\r', '\0']) {
        bail!("名称最多 {NAME_LIMIT} 个字，不能换行");
    }
    Ok(name.to_string())
}

/// 命令：一個命令名稱（英數、`.`、`_`、`-`），或指向程序的絕對路徑（Unix `/` 或 Windows 磁碟／UNC）；
/// 不收控制字元、空白與參數（參數寫在啟動參數裡）。
pub fn checked_command(command: &str) -> Result<String> {
    let command = command.trim();
    if command.is_empty() {
        bail!("命令不能为空");
    }
    if command.len() > COMMAND_LIMIT || command.contains('\0') {
        bail!("命令太长");
    }
    if command.bytes().any(|b| b <= 0x1f || b == 0x7f) {
        bail!("命令不能包含换行");
    }
    if command.starts_with('/') || crate::winpath::is_absolute(command) {
        return Ok(command.to_string());
    }
    if !command
        .chars()
        .all(|character| character.is_ascii_alphanumeric() || matches!(character, '.' | '_' | '-'))
    {
        bail!("命令写程序名（例如 gemini）或绝对路径；参数请写在启动参数里");
    }
    Ok(command.to_string())
}

/// 照請求做出新加的一項：範本的 ID 就是它的 ID（同一個範本不能加兩次）；自訂的用 `fresh` 給的 ID。
pub fn new_added(request: &AddRequest, existing: &[Added], fresh: &str) -> Result<Added> {
    if existing.len() >= ADDED_LIMIT {
        bail!("最多加 {ADDED_LIMIT} 个 CLI");
    }
    let preset = match request.preset.as_deref() {
        Some(id) => Some(preset(id).ok_or_else(|| anyhow::anyhow!("没有这个范本"))?),
        None => None,
    };
    let id = match preset {
        Some(preset) => preset.id.to_string(),
        None => fresh.to_string(),
    };
    if builtin(&id) || existing.iter().any(|item| item.id == id) {
        bail!("已经加过了");
    }
    let name = match (request.name.as_deref(), preset) {
        (Some(name), _) => checked_name(name)?,
        (None, Some(preset)) => preset.name.to_string(),
        (None, None) => bail!("名称不能为空"),
    };
    let command = match (request.command.as_deref(), preset) {
        (Some(command), _) => checked_command(command)?,
        (None, Some(preset)) => preset.command.to_string(),
        (None, None) => bail!("命令不能为空"),
    };
    Ok(Added {
        id,
        name,
        command,
        preset: preset.map(|preset| preset.id.to_string()),
        interrupt: request
            .interrupt
            .or(preset.map(|preset| preset.interrupt))
            .unwrap_or(Interrupt::Control),
    })
}

/// 改名、換命令、換中斷鍵（沒給的照舊）。
pub fn edited(item: &Added, request: &AddRequest) -> Result<Added> {
    Ok(Added {
        name: match request.name.as_deref() {
            Some(name) => checked_name(name)?,
            None => item.name.clone(),
        },
        command: match request.command.as_deref() {
            Some(command) => checked_command(command)?,
            None => item.command.clone(),
        },
        interrupt: request.interrupt.unwrap_or(item.interrupt),
        ..item.clone()
    })
}

/// 怎麼更新：Claude Code、Codex 用它們自己的 `update`；加進來的照範本（自己寫的命令沒有）。
pub fn update_of(agent: &str, added: &[Added]) -> Update {
    match Kind::of(agent) {
        Kind::Cli(cli) => cli.update(),
        Kind::Shell => Update::None,
        Kind::Terminal => added
            .iter()
            .find(|item| item.id == agent)
            .and_then(|item| item.preset.as_deref())
            .and_then(preset)
            .map_or(Update::None, |preset| preset.update),
    }
}

/// 去哪裡查新版本：Claude Code、Codex 照它們的 npm 套件與更新說明，加進來的照範本（自己寫的命令
/// 與沒有公開版本的不查）。
pub fn release_of(agent: &str, added: &[Added]) -> Option<Source> {
    match Kind::of(agent) {
        Kind::Cli(cli) => cli.release(),
        Kind::Shell => None,
        Kind::Terminal => added
            .iter()
            .find(|item| item.id == agent)
            .and_then(|item| item.preset.as_deref())
            .and_then(preset)
            .and_then(|preset| preset.release),
    }
}

/// 中斷這一輪用的鍵：Claude Code、Codex 是 Esc，終端是 Ctrl+C，加進來的照範本或你選的。
pub fn interrupt_of(agent: &str, added: &[Added]) -> Interrupt {
    match Kind::of(agent) {
        Kind::Cli(cli) => cli.interrupt(),
        Kind::Shell => Interrupt::Control,
        Kind::Terminal => added
            .iter()
            .find(|item| item.id == agent)
            .map_or(Interrupt::Control, |item| item.interrupt),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kinds_follow_the_id_and_unknown_ids_are_terminals() {
        let (claude, codex) = (Kind::of("claude"), Kind::of("codex"));
        assert_eq!(claude.cli().map(|cli| cli.id()), Some("claude"));
        assert_eq!(codex.cli().map(|cli| cli.id()), Some("codex"));
        assert_ne!(claude, codex);
        assert_eq!(Kind::of("shell"), Kind::Shell);
        assert_eq!(Kind::of("gemini"), Kind::Terminal);
        // 給頁面的種類照舊寫 ID。
        assert_eq!(serde_json::to_value(claude).unwrap(), "claude");
        assert_eq!(serde_json::to_value(Kind::Terminal).unwrap(), "terminal");
        assert!(claude.resumes() && !Kind::Terminal.resumes());
        assert!(claude.approval_hooks() && codex.approval_hooks());
        assert!(!Kind::Shell.approval_hooks() && !Kind::Terminal.approval_hooks());
        assert!(Kind::Terminal.configurable() && !Kind::Shell.configurable());
        assert_eq!(builtin_command("codex"), Some("codex"));
        assert_eq!(builtin_command("gemini"), None);
    }

    #[test]
    fn adding_a_cli_from_a_preset_or_by_hand() {
        let gemini = new_added(
            &AddRequest {
                preset: Some("gemini".into()),
                ..Default::default()
            },
            &[],
            "cli-1",
        )
        .unwrap();
        assert_eq!(gemini.id, "gemini");
        assert_eq!(gemini.command, "gemini");
        assert_eq!(gemini.interrupt, Interrupt::Escape);
        // 同一個範本不能加兩次，也不能跟內建的撞。
        assert!(new_added(
            &AddRequest {
                preset: Some("gemini".into()),
                ..Default::default()
            },
            std::slice::from_ref(&gemini),
            "cli-2",
        )
        .is_err());
        let own = new_added(
            &AddRequest {
                name: Some("  我的工具 ".into()),
                command: Some("/opt/tool/bin/run".into()),
                ..Default::default()
            },
            std::slice::from_ref(&gemini),
            "cli-2",
        )
        .unwrap();
        assert_eq!((own.id.as_str(), own.name.as_str()), ("cli-2", "我的工具"));
        assert_eq!(own.interrupt, Interrupt::Control);
        assert_eq!(name_of("cli-2", &[gemini.clone(), own.clone()]), "我的工具");
        assert_eq!(name_of("claude", &[]), "Claude Code");
        assert_eq!(interrupt_of("gemini", &[gemini.clone()]), Interrupt::Escape);
        assert_eq!(interrupt_of("shell", &[]), Interrupt::Control);
        // 命令只收程序名或絕對路徑，參數寫在啟動參數裡。
        assert!(checked_command("gemini --yolo").is_err());
        assert!(checked_command("tools/run").is_err());
        assert!(checked_command(r"C:tools\run.exe").is_err());
        assert!(checked_command(r"\tools\run.exe").is_err());
        assert!(checked_command("C:\\tools\\bad\nrun.exe").is_err());
        assert!(checked_command("/opt/tool/bad\x7frun").is_err());
        assert!(checked_command("aider").is_ok());
        assert_eq!(
            checked_command(r"  C:\Program Files\MyTool\tool.exe  ").unwrap(),
            r"C:\Program Files\MyTool\tool.exe"
        );
        assert_eq!(
            checked_command("D:/Tools/gemini.cmd").unwrap(),
            "D:/Tools/gemini.cmd"
        );
        assert_eq!(
            checked_command(r"\\Server\Share\bin\tool.exe").unwrap(),
            r"\\Server\Share\bin\tool.exe"
        );
        assert!(new_added(&AddRequest::default(), &[], "cli-3").is_err());
        assert!(new_added(
            &AddRequest {
                preset: Some("nope".into()),
                ..Default::default()
            },
            &[],
            "cli-3",
        )
        .is_err());
        // 改名、換命令，沒給的照舊。
        let renamed = edited(
            &own,
            &AddRequest {
                name: Some("工具".into()),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(renamed.name, "工具");
        assert_eq!(renamed.command, "/opt/tool/bin/run");
    }
}
