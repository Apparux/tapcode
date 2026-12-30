//! 每一種 CLI 的啟動與設定（紀錄怎麼讀見 [`super::Harness`]）：叫什麼、怎麼啟動與恢復、配置能設什麼、
//! Tap-Code 的 hook 怎麼掛、審批的決定照什麼格式交回、設定檔與自訂命令放在哪裡、模型清單與登入狀態怎麼
//! 問、測試配置連到哪裡。核心照 [`Cli`] 問，不照 CLI 的 ID 分支；終端與在設定 → Agent 加進來的 CLI 沒有，
//! 照終端的方式開會話（見 `agents/defs.rs` 的 `Kind`）。
//!
//! 接一種新的 CLI：在它的資料夾實作 `Cli`，在 [`CLIS`] 登記一行（紀錄外掛另外在 [`super::Harnesses::new`]）。
//! 沒實作的部分照預設：沒有那個功能（例如沒有 hook、沒有設定檔），不會壞掉。

use super::ui_cards::UiCards;
use crate::{
    agents::{
        checks::Auth,
        current::Current,
        defs::{Interrupt, Update},
        files::ConfigFile,
        hooks::Hook,
        install::Install,
        probe::Target,
        releases::Source,
        Profile,
    },
    approvals::Decision,
    commands::Command,
    models::Model,
    native::Native,
    sessions::reconnect::Last,
    startup::Prompt,
    transcript::Status,
};
use anyhow::Result;
use serde_json::Value;
use std::{
    cmp::Ordering,
    path::{Path, PathBuf},
};

/// 審批時要交回的：決定、CLI 建議的規則、你寫的理由、回答提問時的工具輸入與答案。
pub struct Verdict<'a> {
    pub decision: Decision,
    pub suggestions: &'a [Value],
    pub reason: Option<&'a str>,
    pub answer: Option<(&'a Value, serde_json::Map<String, Value>)>,
}

/// 透過「每帳號獨立設定檔目錄」管理多帳號的外掛介面（Tap-Code 不讀取、不解密、不保管、不寫入任何令牌檔）。
pub trait ProfileAccounts: Sync + Send {
    /// 平台與模式識別（例如 `"profile-dir"`），供前端顯示非敏感槽位摘要。
    fn backend_name(&self) -> &'static str;

    /// 預設原生目錄是否存在登入檔（僅透過檔案元資料確認存在且非空，絕不讀取檔案內容）。
    fn default_has_login(&self, native: &Native) -> bool;

    /// 指定獨立設定檔目錄是否存在登入檔（僅透過檔案元資料確認存在且非空，絕不讀取檔案內容）。
    fn profile_has_login(&self, profile_dir: &Path) -> bool;

    /// 準備獨立設定檔目錄（0700 權限、維護共用設定與對話目錄符號連結、初次複製 settings.json）。
    fn prepare_profile(&self, native: &Native, profile_dir: &Path) -> Result<()>;

    /// 供使用者在終端完成官方登入的 CLI 參數與環境變數；`profile_dir` 為 `None` 代表預設原生目錄。
    fn login_launch(&self, profile_dir: Option<&Path>) -> (Vec<String>, Vec<(String, String)>);

    /// 套用互動式會話啟動所需的設定檔旗標與環境變數；`profile_dir` 為 `None` 時不帶旗標。
    fn apply_profile_launch(
        &self,
        profile_dir: Option<&Path>,
        args: &mut Vec<String>,
        env: &mut Vec<(String, String)>,
    );

    /// 啟動前探測目前安裝的 CLI 是否接受獨立設定檔目錄旗標；不支援時明確報錯，禁止靜默退回預設目錄。
    fn probe_profile_support(
        &self,
        program: &Path,
        search: &[PathBuf],
        profile_dir: &Path,
    ) -> Result<()>;

    /// 切換帳號時失效化不隨設定檔目錄隔離的非憑據快取（例如 `credential-user-scope`）；絕不碰任何令牌檔。
    fn invalidate_shared_caches(&self, native: &Native) -> Result<()>;

    /// 傳回目前帳號設定檔對應的 `settings.json` 路徑（`None` 表示預設原生路徑）。
    fn settings_path(&self, native: &Native, profile_dir: Option<&Path>) -> PathBuf;

    /// 供 `statusLine` 子程序讀取對應 `settings.json` 與標記所屬帳號的環境變數。
    fn statusline_env(
        &self,
        native: &Native,
        profile_dir: Option<&Path>,
        account_id: Option<&str>,
        generation: u64,
    ) -> Vec<(String, String)>;
}

use crate::memory_guard::targets::Identity;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GuardBranch {
    Unknown,
    CommandExecutor,
    CommandProcess,
    ProtectedService,
    /// 沙箱輔助程序永不參選；下一層仍須符合外掛的啟動形態。
    Sandbox {
        stage: u8,
        boundary: GuardBoundary,
    },
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GuardParent {
    Root,
    CommandExecutor,
    CommandProcess,
    Sandbox(u8),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GuardBoundary {
    Same,
    PreparePid,
    EnterPid,
}

/// 由可信啟動來源提供，與當前父子身分一起核對。一般的 shell 旗標不構成來源證據。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LaunchEvidence {
    Unknown,
    ToolShell,
    DirectTool,
    Service,
}

pub struct GuardProcessEdge<'a> {
    pub root: &'a Identity,
    pub parent: &'a Identity,
    pub child: &'a Identity,
    pub parent_role: GuardParent,
    pub version: Option<&'a str>,
    pub launch: LaunchEvidence,
    pub argv: Option<&'a GuardArgv>,
}

/// 只供外掛辨認當前啟動形態。保留有界前綴，不實作 Debug／Serialize，也不放入程序快照。
pub struct GuardArgv {
    bytes: Vec<u8>,
    complete: bool,
}

impl GuardArgv {
    pub const LIMIT: usize = 4096;

    pub fn prefix(mut bytes: Vec<u8>) -> Self {
        let complete = bytes.len() <= Self::LIMIT && bytes.last() == Some(&0);
        bytes.truncate(Self::LIMIT);
        Self { bytes, complete }
    }

    pub fn arg(&self, index: usize) -> Option<&[u8]> {
        let rest = self
            .bytes
            .splitn(index.checked_add(1)?, |byte| *byte == 0)
            .nth(index)?;
        let end = rest.iter().position(|byte| *byte == 0)?;
        Some(&rest[..end])
    }

    pub fn arg0_name(&self) -> Option<&[u8]> {
        self.arg(0)?.rsplit(|byte| *byte == b'/').next()
    }

    pub fn only_program(&self) -> bool {
        self.complete && self.bytes.iter().filter(|byte| **byte == 0).count() == 1
    }

    pub(crate) fn has_service_marker(&self) -> bool {
        guard_service_command(&self.bytes)
    }

    pub fn has_flag(&self, flag: &[u8]) -> bool {
        self.bytes
            .split_inclusive(|byte| *byte == 0)
            .skip(1)
            .any(|arg| arg.strip_suffix(&[0]) == Some(flag))
    }

    /// shell 文字可能超出前綴；只讓外掛比對實機的開頭特徵，不解析命令正文。
    pub fn bash_command(&self, child: &Identity) -> Option<&[u8]> {
        if child.exe != "bash" || self.arg0_name()? != b"bash" || self.arg(1)? != b"-c" {
            return None;
        }
        self.bytes
            .splitn(4, |byte| *byte == 0)
            .nth(2)
            .filter(|body| !body.is_empty())
    }
}

pub(crate) fn guard_version(version: Option<&str>, min: (u32, u32, u32)) -> bool {
    fn parse(version: &str) -> Option<(u32, u32, u32)> {
        let mut parts = version.split('.');
        let parsed = (
            parts.next()?.parse().ok()?,
            parts.next()?.parse().ok()?,
            parts.next()?.parse().ok()?,
        );
        parts.next().is_none().then_some(parsed)
    }
    version
        .and_then(parse)
        .is_some_and(|version| version >= min)
}

/// 可辨認的服務或容器工具優先排除，包含經直譯器啟動的版本。
pub(crate) fn guard_service_command(body: &[u8]) -> bool {
    body.split(|b| !b.is_ascii_alphanumeric() && !matches!(b, b'-' | b'_'))
        .any(|word| {
            word.split(|b| matches!(b, b'-' | b'_'))
                .any(|part| part.eq_ignore_ascii_case(b"mcp"))
                || word.ends_with(b"-language-server")
                || word.starts_with(b"docker-")
                || matches!(
                    word,
                    b"modelcontextprotocol"
                        | b"rust-analyzer"
                        | b"clangd"
                        | b"gopls"
                        | b"jdtls"
                        | b"pyright"
                        | b"tsserver"
                        | b"language-server"
                        | b"codex-code-mode-host"
                        | b"docker"
                        | b"podman"
                        | b"podman-compose"
                        | b"kubectl"
                        | b"nerdctl"
                        | b"buildkitd"
                )
        })
}

pub(crate) fn guard_is_shell(exe: &str) -> bool {
    matches!(exe, "sh" | "dash" | "bash" | "zsh" | "fish" | "ash" | "ksh")
}

/// 只有外掛已核對的沙箱輔助程序能提供這項證據。殼層形狀由外掛另外核對。
pub(crate) fn classify_sandbox_exec(edge: &GuardProcessEdge<'_>) -> GuardBranch {
    if guard_is_shell(&edge.child.exe)
        || edge.child.image == edge.root.image && edge.argv.is_some_and(GuardArgv::only_program)
        || edge
            .argv
            .and_then(GuardArgv::arg0_name)
            .is_none_or(|name| name.is_empty())
    {
        return GuardBranch::Unknown;
    }
    classify_proven_command(edge.parent_role, edge.child, LaunchEvidence::DirectTool)
}

pub(crate) fn classify_proven_command(
    parent: GuardParent,
    child: &Identity,
    launch: LaunchEvidence,
) -> GuardBranch {
    use GuardBranch::*;
    let exe = child.exe.as_str();
    if launch == LaunchEvidence::Service || guard_service_command(exe.as_bytes()) {
        return ProtectedService;
    }
    let shell = guard_is_shell(exe);
    match (parent, launch, shell) {
        (_, LaunchEvidence::ToolShell, true) => CommandExecutor,
        (_, LaunchEvidence::DirectTool, false) => CommandProcess,
        (GuardParent::Root | GuardParent::Sandbox(_), _, _) => Unknown,
        (_, _, true) => CommandExecutor,
        (_, LaunchEvidence::Unknown, false) => CommandProcess,
        _ => Unknown,
    }
}

/// Auto 模式檢查或開啟遇到需以 409 回應的狀態衝突（例如確認後的路徑在鎖內變更）。
#[derive(Debug)]
pub struct AutoModeConflict(pub String);

impl std::fmt::Display for AutoModeConflict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for AutoModeConflict {}

/// 檢查或啟用 Auto 模式時由核心組裝的會話觀測上下文，避免外掛直接依賴會話內部結構。
#[derive(Default)]
pub struct AutoModeInput<'a> {
    pub statusline: Option<&'a Value>,
    /// 會話最開頭的終端輸出（用於辨識啟動期警告，避免掃到後續模型輸出）。
    pub startup_output: &'a [u8],
    /// 會話末尾少量終端輸出（用於辨識近期 TUI 提示）。
    pub tail_output: &'a [u8],
    /// 會話建立時間（Unix 毫秒），用以核對是否啟動於系統規則生效之前。
    pub session_created_at: Option<u64>,
    /// 會話目前執行中子程序的 PID（Linux 上用於核對 `/proc/<pid>/attr/apparmor/current`）。
    pub session_pid: Option<u32>,
    /// POST 時使用者已確認的規範化執行檔路徑，用於鎖內二次比對防止路徑競態。
    pub confirmed_executable: Option<&'a str>,
    pub enable: bool,
}

/// 系統是否支援自動審批與 CLI 實際模式分開回報，啟動要求不代表已切換。
#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AutoMode {
    pub available: bool,
    pub reason: &'static str,
    pub message: String,
    pub can_enable: bool,
    pub executable: Option<String>,
    pub mode: Option<String>,
    pub restart_required: bool,
    pub command: Option<String>,
}
impl Default for AutoMode {
    fn default() -> Self {
        Self {
            available: false,
            reason: "unknown",
            message: String::new(),
            can_enable: false,
            executable: None,
            mode: None,
            restart_required: false,
            command: None,
        }
    }
}

pub trait Cli: Sync + Send {
    // ───── 名稱與程序 ─────

    /// 會話記的 CLI 的 ID（`claude`、`codex`），也是找程序時用的命令名稱。
    fn id(&self) -> &'static str;
    /// 給頁面看的名稱。
    fn name(&self) -> &'static str;
    fn auto_mode(&self, _program: &Path, _input: &AutoModeInput<'_>) -> Result<AutoMode> {
        anyhow::bail!("此程序不支持设置 Auto 模式")
    }

    /// 只判斷已核對的父子關係，不在外掛中讀取系統或發送訊號。
    fn classify_memory_guard_child(&self, _edge: &GuardProcessEdge<'_>) -> GuardBranch {
        GuardBranch::Unknown
    }
    fn memory_guard_min_version(&self) -> Option<(u32, u32, u32)> {
        None
    }
    /// 只為外掛專屬的必要服務增加保護；獨立會話由可信的根登記保護。
    fn protects_memory_guard_process(&self, _child: &Identity) -> bool {
        false
    }
    /// 私有額度群組的顯示名稱由外掛提供，避免核心依 CLI 的鍵值解讀模型家族。
    fn limit_label(&self, _kind: &str) -> Option<&'static str> {
        None
    }
    /// 單一會話的狀態列接收器；舊命令預設維持原有處理。
    fn statusline_run(&self, data: &Path, session: &str) {
        crate::statusline::run(data, session);
    }
    /// 狀態列回報是否代表新啟動的會話已完成認證與初始化握手（供重新連接提前結束健康檢查）。
    fn statusline_ready(&self, statusline: &Value) -> bool {
        statusline.is_object()
    }

    /// 設定 → Agent 的「更新」怎麼跑。
    fn update(&self) -> Update {
        Update::Own(&["update"])
    }
    /// 設定 → Agent 找不到程序時的「安装」可以怎麼裝（頁面照這個順序列出、讓你選）；沒有時只顯示怎麼手動安裝。
    fn windows_install_dirs(&self, _dirs: &crate::agents::WindowsDirs<'_>) -> Vec<String> {
        Vec::new()
    }
    /// 實際平台可用的官方安裝方法。Linux 測試也可直接核對 Windows 的方法。
    fn installs_for(&self, windows: bool) -> &'static [Install] {
        if windows {
            self.windows_installs()
        } else {
            self.installs()
        }
    }
    fn windows_installs(&self) -> &'static [Install] {
        self.installs()
    }
    fn installs(&self) -> &'static [Install] {
        &[]
    }
    /// 去哪裡查新版本與更新說明。
    fn release(&self) -> Option<Source> {
        None
    }
    /// 查新版本照哪個頻道（Claude Code 照 settings.json 的 autoUpdatesChannel）；沒有頻道是 None。
    fn release_channel(&self, _native: &Native) -> Option<String> {
        None
    }
    /// 它的設定目錄由哪個環境變數決定（`CLAUDE_CONFIG_DIR`、`CODEX_HOME`）：配置裡不能改，改了 Tap-Code 就找
    /// 不到它的紀錄。
    fn home_env(&self) -> Option<&'static str> {
        None
    }
    /// 中斷這一輪用的鍵（全螢幕的 TUI 是 Esc）。
    fn interrupt(&self) -> Interrupt {
        Interrupt::Escape
    }
    /// 沒有對話主題時它設的通用終端標題（小寫，「claude code」），不當成會話的標題。
    fn titles(&self) -> &'static [&'static str] {
        &[]
    }

    // ───── 啟動與恢復 ─────

    /// 不能放進啟動參數的（Tap-Code 自己要用的、不進互動畫面的）：傳回原因。
    fn reserved_arg(&self, _flag: &str) -> Option<&'static str> {
        None
    }
    /// 交接另開互動會話，僅放行這個 CLI 的啟動畫面選項；不能以參數恢復或分叉。
    fn leader_handoff_start_flags(&self) -> &'static [&'static str] {
        &[]
    }
    fn check_leader_handoff_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()> {
        self.check_profile(effort, mode)
    }
    /// 開會話前對上對話：要帶的參數（Claude Code 加上 `--session-id`）與已經知道的對話 ID。
    fn bind(
        &self,
        args: Vec<String>,
        _native: &Native,
        _cwd: &Path,
    ) -> (Vec<String>, Option<String>) {
        (args, None)
    }
    /// 只認參數明確指定的對話，不以最近對話等推算值作尚未登記時的啟動證據。
    fn explicit_conversation(&self, _args: &[String]) -> Option<String> {
        None
    }
    /// 恢復、重新連接時的參數：原本的照樣帶，模型、審批模式、強度換成這段對話最後用的，接著
    /// `conversation` 那段對話（沒有時直接重新開始）。
    fn resume_args(&self, args: &[String], conversation: Option<&str>, last: &Last) -> Vec<String>;
    /// 恢復對話時明確指定工作目錄；有些 CLI 會優先採用對話紀錄裡的舊目錄。
    fn directory_args(&self, args: Vec<String>, _directory: &Path) -> Vec<String> {
        args
    }
    /// 這段對話最後用的模型、審批模式與強度（照紀錄的狀態與 statusLine 的資料）。
    fn last(&self, status: Status, _statusline: Option<&Value>) -> Last {
        Last {
            model: status.model,
            mode: None,
            effort: status.effort,
            picked: false,
        }
    }

    // ───── 配置（設定 → Agent 的幾組配置） ─────

    /// 檢查配置的強度與審批模式（模型的寫法另外查）。
    fn check_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()>;
    /// 配置的預設模型、強度、審批模式換成這次啟動的參數（請求裡已經有的不帶）。
    fn profile_defaults(&self, profile: &Profile, args: &[String]) -> Vec<String>;
    /// 這次啟動另外帶上的參數（配置的參數與預設）怎麼接在請求的參數前面。
    fn preset(&self, _args: &[String], defaults: &[String]) -> Vec<String> {
        defaults.to_vec()
    }
    /// 新會話預設的強度另外存在設定表（Claude Code 的「新会话的思考强度」）。
    fn effort_setting(&self) -> bool {
        false
    }
    /// 是否提供「非 TUI 模式」開關（預設開啟；關閉時啟動不做任何處理）。
    fn supports_no_tui(&self) -> bool {
        false
    }
    /// 開啟「非 TUI 模式」時對最終啟動參數與環境變數施加的非全螢幕設定；關閉時不呼叫。
    fn apply_no_tui(&self, _args: &mut Vec<String>, _env: &mut Vec<(String, String)>) {}
    /// 是否提供「任务清单」開關：CLI 新版預設不提供任務清單工具時，由 Tap-Code 在啟動時打開（預設關閉）。
    fn supports_task_tools(&self) -> bool {
        false
    }
    /// 開啟「任务清单」時對最終啟動參數與環境變數加上的設定；使用者已在配置裡指定同一項時照使用者的。關閉時不呼叫。
    fn apply_task_tools(&self, _args: &mut Vec<String>, _env: &mut Vec<(String, String)>) {}

    /// 「互动式卡片」：怎麼讓這個 CLI 知道可以輸出卡片（見 [`super::ui_cards`]）；沒有做法的 CLI 是 None。
    fn ui_cards(&self) -> Option<UiCards> {
        None
    }
    /// 帶說明要用的那一項設定，使用者自己已經設了：說明不加進去（會蓋掉使用者的），傳回給頁面看的原因。`args` 是這次
    /// 的啟動參數；`cwd` 在設定頁問的時候沒有。
    fn ui_cards_taken(
        &self,
        _native: &Native,
        _cwd: Option<&Path>,
        _args: &[String],
    ) -> Option<String> {
        None
    }
    /// 把說明加進最終啟動參數；`folder` 是核對過的說明資料夾。只在開關打開時呼叫。
    fn apply_ui_cards(&self, _args: &mut Vec<String>, _folder: &Path) {}

    fn configure_terminal(
        &self,
        args: &mut Vec<String>,
        env: &mut Vec<(String, String)>,
        no_tui: bool,
        _cwd: &Path,
        _version: Option<&str>,
    ) {
        if no_tui {
            self.apply_no_tui(args, env);
        }
    }

    /// 這個 CLI 跑命令（Bash 之類的工具）用哪一種殼層：團隊協調命令的提示照它寫（`teams::shell_of`）。預設照系統
    /// （Unix 是 POSIX，Windows 是 PowerShell）。
    fn command_shell(&self) -> crate::cmdline::Shell {
        crate::cmdline::Shell::native()
    }

    // ───── Tap-Code 的 hook ─────

    /// 會加上的 hook（`agents::hooks`）。
    fn hooks(&self) -> &'static [Hook] {
        &[]
    }
    /// 掛上 `hooks`（設定裡沒關掉、這一版掛得上的）：`server` 是 Tap-Code 自己的執行檔與資料目錄（None 時掛不上），
    /// 照這個 CLI 的格式組命令（`crate::cmdline`：Unix 經 sh，Windows 各 CLI 的寫法不同）。傳回要用的參數，與掛上
    /// 了沒有。
    fn attach_hooks(
        &self,
        _server: Option<&crate::cmdline::Server>,
        _session: &str,
        args: Vec<String>,
        _hooks: &[&str],
    ) -> (Vec<String>, bool) {
        (args, false)
    }
    /// 接回舊的保管程序（沒記掛了哪些 hook）時：它啟動時一定掛了的；`shows` 是記著的 MessageDisplay。
    fn legacy_hooks(&self, _shows: bool) -> Vec<String> {
        Vec::new()
    }
    /// hook 要 CLI 先信任（Codex）：照它的設定檔信任了哪幾個事件；不用信任是 None。
    fn trusted_hooks(&self, _native: &Native) -> Option<Vec<String>> {
        None
    }
    /// 交回 CLI 的審批決定（PermissionRequest 的 hookSpecificOutput.decision）；在終端裡選是 None。
    fn decision(&self, verdict: Verdict) -> Option<Value>;
    /// hook 已處理權限選擇時，哪些終端等待訊號已失效；交回終端選擇不適用。
    fn resolves_permission_wait(&self, _state: &str, _kind: Option<&str>) -> bool {
        false
    }
    /// 這個 hook 請求只是先告訴後端的提問（Codex 的 request_user_input）：記下題目、馬上回空的，
    /// CLI 照常在終端問；網頁上回答時替你在終端選。
    fn drives_question(&self, _input: &Value) -> bool {
        false
    }
    /// 這個審批請求交給 CLI 自己的審查（Codex 的 Approve for me：由它的審查模型決定）：不建審批卡、馬上回
    /// 空的。CLI 先問 hook，hook 回了決定（或一直等你）它的審查就不跑。會讀紀錄檔，呼叫的一方放在背景執行緒。
    fn reviews_itself(&self, _input: &Value) -> bool {
        false
    }
    /// 終端停在啟動時的選擇畫面（信任這個資料夾⋯）時是哪一種；`rows`、`cols` 是終端的大小。
    fn startup_prompt(&self, _output: &[u8], _rows: usize, _cols: usize) -> Option<Prompt> {
        None
    }
    /// 選擇畫面（`Prompt::Trust`、`Prompt::Hooks`）上的游標在「信任」那一項的哪一邊：`Equal` 是停在那一項，
    /// `Less` 是在它上面（要按「↓」），`Greater` 是在它下面（要按「↑」）；看不出來是 None。
    fn startup_cursor(
        &self,
        _prompt: Prompt,
        _output: &[u8],
        _rows: usize,
        _cols: usize,
    ) -> Option<Ordering> {
        None
    }
    /// 此 CLI 是否透過解析終端畫面處理原生權限審批與提問（無官方審批 hook 契約時）。
    fn uses_screen_approvals(&self) -> bool {
        false
    }
    /// 終端畫面雖未解析出可作答的結構化卡片，但是否具有明確的等待面板特徵（底部提示列或狀態列等待標記且非主輸入框）。
    fn has_waiting_screen(&self, _lines: &[String]) -> bool {
        false
    }
    /// 此 CLI 是否透過解析終端畫面辨識與模型服務斷線重連中的狀態（例如 Codex 0.177+ 不再持久化 stream_error）。
    fn detects_screen_reconnecting(&self) -> bool {
        false
    }
    /// 從已還原的終端畫面行陣列解析是否正處於斷線重連中；不走終端畫面判讀的 CLI 傳回 None。
    fn screen_reconnecting_from_lines(
        &self,
        _lines: &[String],
    ) -> Option<crate::harness::CliReconnecting> {
        None
    }
    /// 從已還原的終端畫面行陣列解析原生互動審批或提問提示；不走終端畫面審批的 CLI 傳回 None。
    fn screen_prompt_from_lines(
        &self,
        _lines: &[String],
        _cols: usize,
    ) -> Option<crate::approvals::ScreenPrompt> {
        None
    }
    /// 從原始終端輸出解析原生互動審批或提問提示；預設透過 `startup::Screen` 還原畫面後交給外掛。
    fn screen_prompt(
        &self,
        output: &[u8],
        rows: usize,
        cols: usize,
    ) -> Option<crate::approvals::ScreenPrompt> {
        if !self.uses_screen_approvals() || output.is_empty() {
            return None;
        }
        let mut screen = crate::startup::Screen::new(rows, cols);
        screen.feed(output);
        self.screen_prompt_from_lines(&screen.lines(), screen.cols())
    }
    /// 終端畫面審批的按鍵語意（外掛提供，核心不寫死特定 CLI 的按鍵序列）。
    fn screen_key_bindings(&self) -> Option<crate::approvals::ScreenKeyBindings> {
        None
    }
    /// CLI 在終端等你時，畫面上等待區域的原文（照實保留文字，不解讀選項的語意）與要不要提供文字欄：沒有結構化成卡片的
    /// 面板由頁面照原文顯示並一次送一個鍵（會話快照的 `cli.screen`）。不提供退路卡片的 CLI 是 None。
    fn screen_wait_region(
        &self,
        _lines: &[String],
        _cols: usize,
    ) -> Option<crate::approvals::ScreenRegion> {
        None
    }
    /// 退路卡片上可以按的鍵（識別碼與送進終端的位元組）；空的代表不提供退路卡片。
    fn screen_raw_keys(&self) -> &'static [crate::approvals::ScreenRawKey] {
        &[]
    }
    /// 在送出任何按鍵前，由外掛依當下畫面與請求完成能力檢查、角色一致檢查並產出按鍵計畫。
    fn plan_screen_action(
        &self,
        _prompt: &crate::approvals::ScreenPrompt,
        _request: &crate::approvals::ScreenActionRequest<'_>,
    ) -> std::result::Result<crate::approvals::ScreenActionPlan, crate::approvals::AnswerError>
    {
        Err(crate::approvals::AnswerError::Invalid(
            "当前终端会话不支持通过画面代为操作，请在终端中处理".into(),
        ))
    }

    // ───── 設定檔與自訂命令 ─────

    /// 它自己的設定檔（設定 → Agent）。
    fn files(&self, _native: &Native) -> Vec<ConfigFile> {
        Vec::new()
    }
    /// 表單對設定檔的一項修改：只轉換文字，保存、版本比對與撤銷仍由共用設定檔流程負責。
    fn edit_file(
        &self,
        _file: &str,
        _content: &str,
        _edit: &Value,
        _profiles: &[Profile],
    ) -> Result<String> {
        anyhow::bail!("此设置文件不支持表单编辑")
    }
    /// 一個專案裡它的設定檔（會話等級的設定，只管這個專案）。
    fn project_files(&self, _dir: &Path) -> Vec<ConfigFile> {
        Vec::new()
    }
    /// 它自己的設定檔現在寫了什麼，加上服務的環境變數裡跟它有關的幾個；讀不懂設定檔的是 None。
    fn current(&self, _native: &Native) -> Option<Current> {
        None
    }
    /// 可用的自訂斜線指令（專案、使用者、技能…）：照 `budget` 讀，加進 `found`。
    fn commands(
        &self,
        _native: &Native,
        _project: &Path,
        _found: &mut Vec<Command>,
        _budget: &mut usize,
    ) {
    }

    // ───── 模型、登入狀態與測試配置 ─────

    /// 本機零聯網模型來源（Codex 的 `models_cache.json`／`model_catalog_json`、Claude 的
    /// `settings.json` 覆寫、Antigravity 的 `settings.json`）。不啟動子程序也不連接官方。
    fn cached_models(&self, _native: &Native) -> Vec<Model> {
        Vec::new()
    }
    /// 把已持久化、本機或公開清單中的模型交給外掛記憶（供啟動參數解析標籤用，例如 agy 的強度標籤對照）。
    fn remember_models(&self, _models: &[Model]) {}
    /// 正規化狀態列檔案或即時回報的 JSON（例如推算實際自動壓縮上限並保留模型原始容量）；預設不變且實作須冪等。
    fn normalize_statusline(&self, _value: &mut Value) {}
    /// 從真實會話的狀態與 statusLine 被動擷取運作中的模型（不發起額外網路請求）。
    fn observed_model(&self, status: Option<&Status>, statusline: Option<&Value>) -> Option<Model> {
        let id = status
            .and_then(|s| s.model.as_deref())
            .or_else(|| statusline.and_then(|line| line["model"]["id"].as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        let name = status
            .and_then(|s| s.model_name.as_deref())
            .or_else(|| statusline.and_then(|line| line["model"]["display_name"].as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&id)
            .to_string();
        let context_window = status
            .and_then(|s| s.context_window)
            .or_else(|| {
                statusline.and_then(|line| line["context_window"]["context_window_size"].as_u64())
            })
            .filter(|w| *w > 0);
        Some(Model {
            context_window,
            id,
            name,
            description: None,
            efforts: Vec::new(),
            default_effort: None,
            speeds: Vec::new(),
            default_speed: None,
            resolved: None,
            min_cli_version: None,
            observed_at: None,
        })
    }
    /// 支援以啟動參數調整上下文的 CLI 提供旗標與數值前綴。
    fn context_window_flag(&self) -> Option<(&'static str, &'static str)> {
        None
    }
    /// 支援以環境變數調整自動壓縮或上下文上限的 CLI 提供環境變數名稱。
    fn context_window_env(&self) -> Option<&'static str> {
        None
    }
    /// 找出所有覆寫（含已失效的舊值），避免後方重複參數蓋過新設定。
    fn window_overrides(&self, args: &[String]) -> Vec<(std::ops::Range<usize>, Option<u64>)> {
        let Some((flag, prefix)) = self.context_window_flag() else {
            return vec![];
        };
        let end = args.iter().position(|a| a == "--").unwrap_or(args.len());
        let mut i = 0;
        let mut found = Vec::new();
        while i < end {
            let start = i;
            let arg = &args[i];
            i += 1;
            let (key, inline) = arg
                .split_once('=')
                .map_or((arg.as_str(), None), |(k, v)| (k, Some(v)));
            if key != flag && !(flag == "-c" && key == "--config") {
                continue;
            }
            let raw = match inline {
                Some(v) => v,
                None if i < end && !args[i].starts_with('-') => {
                    i += 1;
                    &args[i - 1]
                }
                None => "",
            };
            let unquote = |v: &str| v.trim().trim_matches(['\'', '"']).trim().to_owned();
            let value = if prefix.is_empty() {
                unquote(raw)
            } else {
                let raw = raw.trim();
                let raw = raw
                    .strip_prefix('\'')
                    .and_then(|v| v.strip_suffix('\''))
                    .or_else(|| raw.strip_prefix('"').and_then(|v| v.strip_suffix('"')))
                    .unwrap_or(raw);
                let Some((k, v)) = raw.split_once('=') else {
                    continue;
                };
                if unquote(k) != prefix.trim_end_matches('=') {
                    continue;
                }
                unquote(v)
            };
            found.push((start..i, value.replace('_', "").parse().ok()));
        }
        found
    }
    /// 不指定時會用的設定（模型、強度、速度…，給新会话頁與選單寫「照 CLI 的设置」）。
    fn model_defaults(&self, _native: &Native) -> Value {
        Value::Object(Default::default())
    }
    /// 問登入狀態的命令（接在程序後面）。
    fn auth_args(&self) -> &'static [&'static str] {
        &[]
    }
    /// 讀登入狀態：`args` 是配置的啟動參數（Codex 照它選的供應者；None 是不看供應者）。
    fn auth(
        &self,
        _native: &Native,
        _stdout: &str,
        _stderr: &str,
        _args: Option<&[String]>,
    ) -> Option<Auth> {
        None
    }
    /// 測試配置時，CLI 自己的設定裡會蓋過配置的環境變數（Claude Code 的 settings.json env）。
    fn settings_env(&self, _native: &Native) -> Vec<(String, String)> {
        Vec::new()
    }
    /// 測試配置要連到哪裡、怎麼測（照設定檔與 `env` 查到的環境變數）。
    fn probe_target(
        &self,
        native: &Native,
        args: &[String],
        env: &dyn Fn(&str) -> Option<String>,
    ) -> Target;
    /// 配置沒寫模型時，CLI 照它的設定會用的模型（測試時比對供應者的清單）。
    fn configured_model(&self, _native: &Native, _args: &[String]) -> Option<String> {
        None
    }
    /// 這個模型名稱該不該出現在供應者的清單裡（Claude Code 的別名不比）。
    fn listed_name(&self, _model: &str) -> bool {
        true
    }

    // ───── 本機帳號管理 ─────

    /// 每帳號獨立設定檔目錄介面（不讀寫任何令牌檔）；尚未支援多帳號的 CLI 回傳 `None`。
    fn profile_accounts(&self) -> Option<&'static dyn ProfileAccounts> {
        None
    }
}

/// 接好的 CLI（設定 → Agent 與新会话頁的順序）。接一種新的 CLI：在這裡加一行。
pub static CLIS: &[&dyn Cli] = &[
    &super::claude::cli::Claude,
    &super::codex::cli::Codex,
    &super::agy::cli::Antigravity,
];

/// 這個 CLI 的啟動與設定；終端與加進來的 CLI 沒有。
pub fn of(agent: &str) -> Option<&'static dyn Cli> {
    CLIS.iter().copied().find(|cli| cli.id() == agent)
}

/// 原本的參數裡恢復時照樣要的（跟前端 cli/args.ts 的 keptArgs 一樣）：`--` 之後的提示詞不要，`drop` 說
/// 不要的旗標連同它的值一起拿掉。`valued` 是後面跟著一個值的旗標。
pub fn kept_args(
    args: &[String],
    valued: &[&str],
    drop: impl Fn(&str, Option<&str>) -> bool,
) -> Vec<String> {
    let mut kept = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        if arg == "--" {
            break;
        }
        let (flag, inline) = match arg.split_once('=') {
            Some((flag, value)) if arg.starts_with("--") => (flag, Some(value)),
            _ => (arg, None),
        };
        let takes = valued.contains(&flag) && inline.is_none();
        let value = inline.or_else(|| {
            takes
                .then(|| args.get(index + 1).map(String::as_str))
                .flatten()
        });
        if takes {
            index += 1;
        }
        if !drop(flag, value) {
            kept.push(arg.to_string());
            if let (true, Some(value)) = (takes, value) {
                kept.push(value.to_string());
            }
        }
        index += 1;
    }
    kept
}

/// 參數裡有沒有給過這些旗標（`--x=y` 只看 `--x`；`--` 之後的提示詞不算）。
pub fn given(args: &[String], flags: &[&str]) -> bool {
    args.iter()
        .take_while(|arg| arg.as_str() != "--")
        .any(|arg| {
            let flag = match arg.split_once('=') {
                Some((flag, _)) if arg.starts_with("--") => flag,
                _ => arg.as_str(),
            };
            flags.contains(&flag)
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// src 底下的 .rs 檔（照路徑排好）。
    fn sources(dir: &Path, out: &mut Vec<PathBuf>) {
        let mut entries: Vec<_> = std::fs::read_dir(dir)
            .unwrap()
            .flatten()
            .map(|entry| entry.path())
            .collect();
        entries.sort();
        for path in entries {
            if path.is_dir() {
                sources(&path, out);
            } else if path.extension().is_some_and(|extension| extension == "rs") {
                out.push(path);
            }
        }
    }

    /// 核心透過 [`Cli`] 抽象查詢各 CLI 行為，不依 CLI ID 硬編碼分支：harness/ 與定義種類的 agents/defs.rs 以外，找比對 claude、codex 的寫法、直接用某個 CLI
    /// 外掛裡的模組、字串裡寫著 CLI 的名稱。測試模組（`#[cfg(test)]` 之後）與註解不算。
    #[test]
    fn the_core_does_not_branch_on_cli_ids() {
        const PATTERNS: [&str; 21] = [
            "== \"claude\"",
            "== \"codex\"",
            "== \"agy\"",
            "!= \"claude\"",
            "!= \"codex\"",
            "!= \"agy\"",
            "\"claude\" =>",
            "\"codex\" =>",
            "\"agy\" =>",
            "\"claude\" |",
            "\"codex\" |",
            "\"agy\" |",
            "| \"claude\"",
            "| \"codex\"",
            "| \"agy\"",
            "[\"claude\", \"codex\"]",
            "Kind::Claude",
            "Kind::Codex",
            "harness::claude::",
            "harness::codex::",
            "harness::agy::",
        ];
        // 字串裡的 CLI 名稱：給頁面的字照 `Cli::name` 寫。
        let names = |code: &str| {
            code.contains('"') && ["Claude", "Codex"].iter().any(|name| code.contains(name))
        };
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut files = Vec::new();
        sources(&root, &mut files);
        let mut found = Vec::new();
        for file in files {
            let relative = file
                .strip_prefix(&root)
                .unwrap()
                .to_string_lossy()
                .into_owned();
            if relative.starts_with("harness/") || relative == "agents/defs.rs" {
                continue;
            }
            // CPA 的供應商鍵與上游標頭名稱屬於第三方協定，不是 CLI 啟動分支；仍禁止它直接依賴特定 CLI 種類或外掛。
            let provider_protocol = relative == "cpa.rs";
            let text = std::fs::read_to_string(&file).unwrap();
            for (index, line) in text.lines().enumerate() {
                if line.trim() == "#[cfg(test)]" {
                    break;
                }
                let code = line.trim();
                if code.starts_with("//") {
                    continue;
                }
                // 行尾的註解不算（字串裡的網址是「://」，不會切到）。
                let code = code.split(" // ").next().unwrap_or(code);
                if PATTERNS
                    .iter()
                    .skip(if provider_protocol { 16 } else { 0 })
                    .any(|pattern| code.contains(pattern))
                    || (!provider_protocol && names(code))
                {
                    found.push(format!("{relative}:{} {code}", index + 1));
                }
            }
        }
        assert!(
            found.is_empty(),
            "照 CLI 的 ID 分支、直接用某個 CLI 的外掛或寫著它的名稱（要的東西加在 Cli 上）：\n{}",
            found.join("\n")
        );
    }

    #[test]
    fn every_cli_has_a_harness_and_a_unique_id() {
        let dir = std::env::temp_dir();
        let harnesses = super::super::Harnesses::new(&dir, &dir).with_agy(&dir);
        let ids: Vec<_> = CLIS.iter().map(|cli| cli.id()).collect();
        assert_eq!(
            harnesses
                .all()
                .map(|harness| harness.id())
                .collect::<Vec<_>>(),
            ids
        );
        assert!(of("shell").is_none() && of("gemini").is_none());
        for cli in CLIS {
            assert_eq!(of(cli.id()).map(|found| found.id()), Some(cli.id()));
            assert!(!cli.name().is_empty());
        }
    }

    #[test]
    fn kept_args_drop_the_flags_asked_and_the_prompt() {
        let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
        let kept = kept_args(
            &args(&[
                "--model",
                "opus",
                "--add-dir",
                "/x",
                "--effort=high",
                "--",
                "hi",
            ]),
            &["--model", "--effort"],
            |flag, _| flag == "--model" || flag == "--effort",
        );
        assert_eq!(kept, ["--add-dir", "/x"]);
        assert!(given(&args(&["--sandbox=read-only"]), &["--sandbox"]));
        assert!(!given(&args(&["--", "--sandbox"]), &["--sandbox"]));
    }
}
