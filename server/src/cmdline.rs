//! 給 CLI 照抄或執行的命令列（團隊協調命令的提示、hook 與 statusLine 的命令）：照執行它的殼層組，參數一律經這裡
//! 跳脫，不用字串拼接把成員或使用者可控的內容放進命令。
//!
//! - `Posix`：sh、bash（Linux、macOS，Windows 的 Git Bash）。單引號括起來，裡面的單引號寫成 `'\''`；單引號裡
//!   `$`、`` ` ``、`\`、換行都只是字。
//! - `PowerShell`：Windows PowerShell 5.1 與 PowerShell 7。單引號字串：`'`、`‘`、`’`、`‚`、`‛` 都算單引號，在裡面
//!   寫兩次；`$`、`` ` ``、`;`、`|`、`&`、`%`、換行在裡面都只是字。呼叫執行檔寫 `& '路徑'`（開頭是引號的會被當成
//!   字串）。交給原生程式時，5.1（與 7.3 起的 Legacy 模式）不跳脫參數裡的雙引號、丟掉空字串，含空白又以 `\` 結尾的
//!   會吃掉它補上的結尾引號，跟 7.3 起預設的做法不同；另外 5.1 與 7 的 `NativeCommandParameterBinder` 都照求值後的
//!   字串判斷 `--%`，即使加了單引號（`'--%'`）也會吃掉 `--%` 並把後面所有參數切進 stop-parsing 模式（展開 `%VAR%`、
//!   不再加引號而在空白處拆開），而 `powershell.exe -File` 也會把 `--%` 與 Unicode 破折號開頭的 `-%` 變體當成內部
//!   `$using:` 參數吃掉：這幾種放不進去。
//! - `Cmd`：cmd.exe。雙引號括起來（`&`、`|`、`<`、`>`、`^`、`(`、`)` 在裡面只是字）；`%` 在引號裡也會展開成環境變數，
//!   改在引號外寫 `^%`。雙引號（cmd 不認 `\"`，之後的 `&` 會變成另一個命令）、`!`（開了延遲展開時會展開）、換行
//!   （命令到這裡就斷了）與其他控制字元、以 `\` 結尾或含 `\%`（轉成 `"…\"^%` 後程式照 MSVCRT 讀參數時會把 `\"` 當成
//!   跳脫引號）、以及 `--%`（含 Unicode 破折號變體，經 `cmd` 呼叫 `powershell.exe -File` 或 `.ps1` 包裝時會被當成內部
//!   參數吃掉）放不進去。整行不以引號開頭（前面加 `@`）：`cmd /c` 沒帶 `/s` 時會拿掉整行的第一個與最後一個引號。
//!
//! 放不進去的參數傳回 `None`，呼叫的一方改用不含這些字的寫法（例如成員改用會話 ID），不硬塞。NUL 哪一種都放不進去
//! （命令列不能有）。

use std::path::{Path, PathBuf};

/// 跑命令的殼層。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shell {
    Posix,
    PowerShell,
    Cmd,
}

impl Shell {
    /// 這台機器上的 CLI 預設用哪一種殼層跑命令：Unix 是 POSIX，Windows 是 PowerShell（Codex 等在 Windows 上的
    /// 預設）。Claude Code 另外照有沒有 Git Bash（`harness::claude`）。
    pub fn native() -> Self {
        if cfg!(windows) {
            Self::PowerShell
        } else {
            Self::Posix
        }
    }

    /// 終端程式是哪一種殼層（照執行檔的名稱）；認不出來時是 `None`。
    pub fn of_program(program: &str) -> Option<Self> {
        let name = crate::winpath::executable_name(program).to_ascii_lowercase();
        match name.as_str() {
            "cmd" => Some(Self::Cmd),
            "powershell" | "pwsh" => Some(Self::PowerShell),
            "sh" | "bash" | "zsh" | "dash" | "ksh" | "ash" => Some(Self::Posix),
            _ => None,
        }
    }

    /// 一個參數（照字面交給程式）；放不進這種殼層時是 `None`。
    pub fn word(self, text: &str) -> Option<String> {
        if text.contains('\0') {
            return None;
        }
        match self {
            Self::Posix => Some(posix_word(text)),
            Self::PowerShell => powershell_word(text),
            Self::Cmd => cmd_word(text),
        }
    }

    /// 呼叫一個執行檔（絕對路徑）：放在命令開頭的寫法；放不進去時是 `None`。
    pub fn program(self, path: &str) -> Option<String> {
        let word = self.word(path)?;
        Some(match self {
            Self::Posix => word,
            Self::PowerShell => format!("& {word}"),
            Self::Cmd => format!("@{word}"),
        })
    }

    /// 執行檔與資料目錄放在環境變數裡時的開頭（團隊成員的會話帶著 `TAP_CODE_SERVER`、`TAP_CODE_DATA_DIR`）：
    /// 路徑放不進命令時的後備寫法。
    pub fn server_from_env(self) -> &'static str {
        match self {
            Self::Posix => "\"$TAP_CODE_SERVER\" --data-dir \"$TAP_CODE_DATA_DIR\"",
            Self::PowerShell => "& $env:TAP_CODE_SERVER --data-dir $env:TAP_CODE_DATA_DIR",
            Self::Cmd => "@\"%TAP_CODE_SERVER%\" --data-dir \"%TAP_CODE_DATA_DIR%\"",
        }
    }

    /// 只有執行檔放在環境變數裡時的開頭（`"$TAP_CODE_SERVER" team …`，資料目錄照預設）。
    pub fn server_env(self) -> &'static str {
        match self {
            Self::Posix => "\"$TAP_CODE_SERVER\"",
            Self::PowerShell => "& $env:TAP_CODE_SERVER",
            Self::Cmd => "@\"%TAP_CODE_SERVER%\"",
        }
    }
}

/// 只有這些字的參數照原樣寫（哪一種殼層都不會拆開或展開）。
fn plain(text: &str) -> bool {
    !text.is_empty()
        && text
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '/' | ':'))
}

fn posix_word(text: &str) -> String {
    if plain(text) {
        text.to_string()
    } else {
        format!("'{}'", text.replace('\'', "'\\''"))
    }
}

/// PowerShell 當成單引號的字（在單引號字串裡要寫兩次）。
const POWERSHELL_QUOTES: [char; 5] = ['\'', '\u{2018}', '\u{2019}', '\u{201A}', '\u{201B}'];

/// PowerShell 的 stop-parsing 記號（`--%`）以及 `powershell.exe -File` 會把它當成內部 `$using:` 參數
/// （`Parser.VERBATIM_PARAMETERNAME == "-%"`）吃掉的 Unicode 破折號變體（首字為 `-`／`–`／`—`／`―` 且其餘為 `-%`）。
fn is_powershell_stop_parsing(text: &str) -> bool {
    text.strip_prefix(['-', '\u{2013}', '\u{2014}', '\u{2015}']) == Some("-%")
}

fn powershell_word(text: &str) -> Option<String> {
    // 不同版本交給原生程式時收到的不一樣：雙引號、空字串、含空白又以 `\` 結尾；
    // `--%` 即使加了單引號也會被 PowerShell 5.1 與 7 的 NativeCommandParameterBinder 吃掉，並把後續參數切進
    // stop-parsing 模式（展開 `%VAR%`、不再加引號而在空白處拆開）。
    if text.is_empty()
        || text.contains('"')
        || is_powershell_stop_parsing(text)
        || (text.chars().any(char::is_whitespace) && text.ends_with('\\'))
    {
        return None;
    }
    // 開頭是 `-` 的照樣加引號：PowerShell 不會把它當成自己的參數，只是字。
    if plain(text) && !text.starts_with('-') {
        return Some(text.to_string());
    }
    let mut out = String::with_capacity(text.len() + 2);
    out.push('\'');
    for ch in text.chars() {
        if POWERSHELL_QUOTES.contains(&ch) {
            out.push(ch);
        }
        out.push(ch);
    }
    out.push('\'');
    Some(out)
}

fn cmd_word(text: &str) -> Option<String> {
    // `\%` 會在 `^%` 前面產生 `\"`，MSVCRT 讀參數時會把它當成跳脫的雙引號而併錯參數；
    // `--%`（含 Unicode 破折號變體）在經 cmd 呼叫 `powershell.exe -File` 或 `.ps1` 包裝時會被當成內部參數吃掉。
    if text.is_empty()
        || text.ends_with('\\')
        || text.contains("\\%")
        || is_powershell_stop_parsing(text)
        || text
            .chars()
            .any(|ch| ch == '"' || ch == '!' || ch.is_control())
    {
        return None;
    }
    if plain(text) {
        return Some(text.to_string());
    }
    // 引號裡的一段一段接起來，`%` 在引號外寫成 `^%`：`"a"^%"b"`，程式收到的是 `a%b`。
    let mut out = String::with_capacity(text.len() + 2);
    for (index, part) in text.split('%').enumerate() {
        if index > 0 {
            out.push_str("^%");
        }
        if !part.is_empty() {
            out.push('"');
            out.push_str(part);
            out.push('"');
        }
    }
    Some(out)
}

/// 命令開頭不加引號的執行檔：只有不會被拆開、展開的字（字母、數字、`_`、`.`、`:`、`~`、`-` 與路徑分隔），
/// 不以 `-`、`~` 開頭（不會被當成選項或家目錄）。
fn bare_program(path: &str, separator: char) -> Option<&str> {
    let fits = !path.is_empty()
        && !path.starts_with(['-', '~'])
        && path.chars().all(|ch| {
            ch.is_alphanumeric() || matches!(ch, '_' | '.' | ':' | '~' | '-') || ch == separator
        });
    fits.then_some(path)
}

/// 同一行在 Git Bash 與 PowerShell 都照一樣的參數跑（Claude Code 在 Windows 上照有沒有 Git Bash 選其中一種跑
/// statusLine，官方沒有不經殼層的寫法）：執行檔不加引號（PowerShell 把開頭的引號當成字串、bash 的 `&` 是背景執行），
/// 寫正斜線；參數照原樣或加單引號（兩種殼層的單引號裡都只是字）。放不進去時是 `None`。
pub fn bash_or_powershell(program: &str, args: &[&str]) -> Option<String> {
    let mut parts = vec![bare_program(program, '/')?.to_string()];
    for arg in args {
        let fits = !arg.is_empty()
            && !arg.contains('"')
            && !is_powershell_stop_parsing(arg)
            && !arg.contains(POWERSHELL_QUOTES)
            && !arg.contains(char::is_control)
            && !(arg.ends_with('\\') && arg.contains(char::is_whitespace));
        if !fits {
            return None;
        }
        parts.push(if plain(arg) && !arg.starts_with('-') || is_option(arg) {
            arg.to_string()
        } else {
            format!("'{arg}'")
        });
    }
    Some(parts.join(" "))
}

/// 同一行在 cmd 與 PowerShell 都照一樣的參數跑（Codex 的 `commandWindows`：官方沒寫用哪一種殼層，各版本兩種都有）：
/// 執行檔不加引號、寫反斜線（cmd 把命令裡的 `/` 當成選項）；參數照原樣或加雙引號（裡面不能有 `%`、`!`、`$`、
/// `` ` ``、各種雙引號與控制字元，不能以 `\` 結尾）。放不進去時是 `None`。
pub fn cmd_or_powershell(program: &str, args: &[&str]) -> Option<String> {
    let mut parts = vec![bare_program(program, '\\')?.to_string()];
    for arg in args {
        let fits = !arg.is_empty()
            && !arg.ends_with('\\')
            && !arg.contains(['"', '\u{201C}', '\u{201D}', '\u{201E}', '%', '!', '$', '`'])
            && !arg.contains(char::is_control);
        if !fits {
            return None;
        }
        parts.push(if plain(arg) && !arg.starts_with('-') || is_option(arg) {
            arg.to_string()
        } else {
            format!("\"{arg}\"")
        });
    }
    Some(parts.join(" "))
}

/// Tap-Code 自己的選項（`--data-dir`）：照原樣寫，不加引號（加了引號 PowerShell 照樣交給程式，但不好讀）。
fn is_option(arg: &str) -> bool {
    arg.starts_with("--")
        && arg.len() > 2
        && arg[2..]
            .chars()
            .all(|ch| ch.is_ascii_lowercase() || ch == '-')
}

/// Git for Windows 的 bash（Claude Code 在 Windows 上跑 Bash 工具、hook 與 statusLine 用的）：照它的規則找——
/// `CLAUDE_CODE_GIT_BASH_PATH`，PATH 上 `git.exe` 旁邊的 `bin\bash.exe`，再來是常見系統與使用者級安裝位置。Unix 是 `None`。
pub fn git_bash() -> Option<PathBuf> {
    git_bash_for_env(&[])
}

/// 同 [`git_bash`]，但優先參考即將傳給子程序的環境變數（如會話專屬 `PATH`、`LOCALAPPDATA` 或 `CLAUDE_CODE_GIT_BASH_PATH`）。
pub fn git_bash_for_env(env: &[(String, String)]) -> Option<PathBuf> {
    if !cfg!(windows) {
        return None;
    }
    let lookup = |key: &str| -> Option<std::ffi::OsString> {
        env.iter()
            .rev()
            .find(|(k, _)| k.eq_ignore_ascii_case(key))
            .map(|(_, v)| std::ffi::OsString::from(v))
            .or_else(|| std::env::var_os(key))
            .filter(|v| !v.is_empty())
    };
    let given = lookup("CLAUDE_CODE_GIT_BASH_PATH").map(PathBuf::from);
    let mut search = Vec::new();
    if let Some(child_path) = env
        .iter()
        .rev()
        .find(|(k, _)| k.eq_ignore_ascii_case("PATH"))
        .map(|(_, v)| std::ffi::OsString::from(v))
    {
        search.extend(std::env::split_paths(&child_path));
    }
    if let Some(proc_path) = std::env::var_os("PATH") {
        search.extend(std::env::split_paths(&proc_path));
    }
    let roots: Vec<PathBuf> = ["LOCALAPPDATA", "ProgramFiles", "ProgramW6432"]
        .into_iter()
        .filter_map(lookup)
        .map(PathBuf::from)
        .collect();
    resolve_git_bash(given.as_deref(), &search, &roots)
}

fn resolve_git_bash(
    explicit: Option<&Path>,
    search: &[PathBuf],
    install_roots: &[PathBuf],
) -> Option<PathBuf> {
    if let Some(given) = explicit.filter(|p| p.is_file()) {
        return Some(given.to_path_buf());
    }
    let git_binary = crate::agents::find("git", search).or_else(|| {
        search
            .iter()
            .flat_map(|dir| [dir.join("git.exe"), dir.join("git")])
            .find(|p| p.is_file())
    });
    if let Some(bash) = git_binary.and_then(|git| {
        // `Git\cmd\git.exe` 或 `Git\bin\git.exe` → `Git\bin\bash.exe`
        let root = git.parent()?.parent()?;
        let candidate = root.join("bin").join("bash.exe");
        candidate.is_file().then_some(candidate)
    }) {
        return Some(bash);
    }
    for root in install_roots {
        for candidate in [
            root.join("Programs")
                .join("Git")
                .join("bin")
                .join("bash.exe"),
            root.join("Git").join("bin").join("bash.exe"),
        ] {
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

/// PowerShell：PATH 上有 PowerShell 7（`pwsh`）就用它，不然用 Windows 內建的 5.1。
#[cfg(windows)]
fn powershell() -> Option<PathBuf> {
    let path = std::env::var_os("PATH")
        .map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
        .unwrap_or_default();
    crate::agents::find("pwsh", &path).or_else(|| {
        let root = std::env::var_os("SystemRoot").map(PathBuf::from)?;
        Some(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
            .filter(|path| path.is_file())
    })
}

/// 跑使用者自己在 CLI 設定裡寫的命令（statusLine）：Unix 照舊 `sh -c`。Windows 照 CLI 自己的做法：`git_bash` 為真
/// （Claude Code：有 Git Bash 用它，沒有用 PowerShell）時先找 Git Bash；再來是 PowerShell（命令以 `-EncodedCommand`
/// 交進去，不經命令列的引號）；都沒有才用 cmd。命令是使用者自己寫的，照原樣交給殼層，不改寫。
pub fn user_command(command: &str, git_bash: bool) -> std::process::Command {
    #[cfg(not(windows))]
    {
        let _ = git_bash;
        let mut process = std::process::Command::new("sh");
        process.arg("-c").arg(command);
        process
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        if let Some(bash) = git_bash.then(self::git_bash).flatten() {
            let mut process = std::process::Command::new(bash);
            process.arg("-c").arg(command);
            return process;
        }
        if let Some(shell) = powershell() {
            use base64::Engine;
            let bytes: Vec<u8> = command.encode_utf16().flat_map(u16::to_le_bytes).collect();
            let mut process = std::process::Command::new(shell);
            process
                .args(["-NoProfile", "-NonInteractive", "-EncodedCommand"])
                .arg(base64::engine::general_purpose::STANDARD.encode(bytes));
            return process;
        }
        let mut process = std::process::Command::new(
            std::env::var_os("COMSPEC").unwrap_or_else(|| "cmd.exe".into()),
        );
        process
            .args(["/d", "/s", "/c"])
            .raw_arg(format!("\"{command}\""));
        process
    }
}

/// Tap-Code 自己的執行檔與資料目錄（絕對路徑，Windows 去掉 `\\?\`）：hook 命令與團隊協調命令的開頭。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Server {
    pub program: PathBuf,
    pub data: PathBuf,
}

impl Server {
    pub fn new(program: &Path, data: &Path) -> Self {
        Self {
            program: plain_path(program),
            data: plain_path(data),
        }
    }

    /// 執行檔與資料目錄都換成 8.3 短名稱（Windows：使用者名稱有空白這類放不進命令的路徑）；問不到時是 `None`。
    pub fn shortened(&self) -> Option<Self> {
        Some(Self {
            program: crate::system::short_path(&self.program)?,
            data: crate::system::short_path(&self.data)?,
        })
    }

    /// 執行檔路徑（照殼層：Windows 上的 Git Bash 用正斜線）。
    pub fn program_text(&self, shell: Shell) -> Option<String> {
        path_text(&self.program, shell)
    }

    /// 資料目錄路徑（同 `program_text`）。
    pub fn data_text(&self, shell: Shell) -> Option<String> {
        path_text(&self.data, shell)
    }

    /// `<執行檔> --data-dir <資料目錄>`：在這種殼層裡呼叫它的開頭；路徑放不進去時是 `None`。
    ///
    /// POSIX 照舊：路徑裡有單引號、雙引號或反斜線時不給（Codex 的 TOML 字串與以前的 hook 都照這個規則）。
    pub fn base(&self, shell: Shell) -> Option<String> {
        let program = self.program_text(shell)?;
        let data = self.data_text(shell)?;
        match shell {
            Shell::Posix => {
                let quote = |text: &str| {
                    (!text.contains(['\'', '"', '\\', '\0'])).then(|| format!("'{text}'"))
                };
                Some(format!("{} --data-dir {}", quote(&program)?, quote(&data)?))
            }
            _ => Some(format!(
                "{} --data-dir {}",
                shell.program(&program)?,
                shell.word(&data)?
            )),
        }
    }
}

/// 去掉 Windows 的 `\\?\` 前綴（canonicalize 加的；CLI 與殼層多半不認）。
fn plain_path(path: &Path) -> PathBuf {
    match path.to_str() {
        Some(text) if cfg!(windows) => PathBuf::from(crate::winpath::strip_verbatim(text).as_ref()),
        _ => path.to_path_buf(),
    }
}

fn path_text(path: &Path, shell: Shell) -> Option<String> {
    let text = path.to_str()?;
    Some(if cfg!(windows) && shell == Shell::Posix {
        // Git Bash 把沒加引號的 `\` 當成跳脫；官方建議一律寫正斜線。
        text.replace('\\', "/")
    } else {
        text.to_string()
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// 對抗性的參數：空白、各種引號、變數與命令替換、cmd 與 PowerShell 的特殊字、換行與控制字元、極長字串。
    pub(crate) fn hostile() -> Vec<String> {
        let mut words: Vec<String> = [
            "plain",
            "两个 字",
            "it's",
            "say \"hi\"",
            "‘curly’ ‚low‛ “double”",
            "%PATH%",
            "100%",
            "%",
            "%%",
            "a%b%c",
            "^caret^",
            "a & calc",
            "a | more",
            "a && b || c",
            "back`tick",
            "$HOME $(whoami) ${x}",
            "$env:PATH",
            "@(1,2)",
            "; rm -rf x",
            "<in >out 2>&1",
            "(group)",
            "!PATH!",
            "line\nbreak",
            "cr\rlf",
            "tab\tbetween",
            "esc\u{1b}[31m",
            "bell\u{7}",
            "trailing\\",
            "with space\\",
            "C:\\Program Files\\x",
            "\\\\server\\share",
            "a\\\"b",
            "--%",
            "-Command",
            "--to",
            "#comment",
            "{block}",
            "*glob?",
            "~/home",
            "",
            " ",
            "终端 🚀 表情",
        ]
        .iter()
        .map(|word| word.to_string())
        .collect();
        words.push("长".repeat(20_000) + "'\"%`$&|");
        words.push("x".repeat(100_000));
        words
    }

    /// sh 讀一個參數的規則（只有這裡會產生的寫法：照原樣，或單引號與 `\'`）。
    fn parse_posix(text: &str) -> Option<String> {
        let mut out = String::new();
        let mut chars = text.chars();
        let mut quoted = false;
        while let Some(ch) = chars.next() {
            match ch {
                '\'' => quoted = !quoted,
                ch if quoted => out.push(ch),
                '\\' => out.push(chars.next()?),
                ch if ch.is_ascii_alphanumeric() || "-_./:".contains(ch) => out.push(ch),
                // 引號外的其他字（空白、`$`、`;`……）會被 sh 拆開或展開。
                _ => return None,
            }
        }
        (!quoted).then_some(out)
    }

    /// PowerShell 讀一個參數的規則（只有這裡會產生的寫法：照原樣，或單引號字串）。
    fn parse_powershell(text: &str) -> Option<String> {
        if plain(text) && !text.starts_with('-') {
            return Some(text.to_string());
        }
        let inner = text.strip_prefix('\'')?.strip_suffix('\'')?;
        let mut out = String::new();
        let mut chars = inner.chars().peekable();
        while let Some(ch) = chars.next() {
            if POWERSHELL_QUOTES.contains(&ch) {
                // 單引號一定成對：落單的會結束字串，後面多出一段。
                if chars.next() != Some(ch) {
                    return None;
                }
            }
            out.push(ch);
        }
        Some(out)
    }

    /// cmd 讀一個參數的規則：引號外只有 `^%`，引號裡不能有 `%`（會展開）、結尾引號前不能是 `\`（MSVCRT 會把 `\"`
    /// 當成跳脫的雙引號）；之後程式照 MSVCRT 的規則去掉引號。
    fn parse_cmd(text: &str) -> Option<String> {
        let mut out = String::new();
        let mut chars = text.chars();
        let mut quoted = false;
        while let Some(ch) = chars.next() {
            match ch {
                '"' => {
                    if quoted && out.ends_with('\\') {
                        return None;
                    }
                    quoted = !quoted;
                }
                '%' if quoted => return None,
                '^' if !quoted => match chars.next()? {
                    '%' => out.push('%'),
                    _ => return None,
                },
                ch if !quoted && !(ch.is_ascii_alphanumeric() || "-_.:/".contains(ch)) => {
                    return None
                }
                ch if ch.is_control() || ch == '!' => return None,
                ch => out.push(ch),
            }
        }
        (!quoted && !out.ends_with('\\')).then_some(out)
    }

    /// Windows MSVCRT / `CommandLineToArgvW` 拆解參數列的規則（跳過 argv[0] 之後的參數段）：
    /// 2n 個 `\` 後接 `"` 變成 n 個 `\` 並切換引號狀態；2n+1 個 `\` 後接 `"` 變成 n 個 `\` 加字面 `"`；
    /// 空白與 Tab 在引號外分隔參數。
    fn command_line_to_argv_w(line: &str) -> Vec<String> {
        let mut args = Vec::new();
        let chars: Vec<char> = line.chars().collect();
        let mut i = 0;
        while i < chars.len() {
            while i < chars.len() && matches!(chars[i], ' ' | '\t') {
                i += 1;
            }
            if i >= chars.len() {
                break;
            }
            let mut arg = String::new();
            let mut in_quotes = false;
            while i < chars.len() {
                if !in_quotes && matches!(chars[i], ' ' | '\t') {
                    break;
                }
                if chars[i] == '\\' {
                    let start = i;
                    while i < chars.len() && chars[i] == '\\' {
                        i += 1;
                    }
                    let count = i - start;
                    if i < chars.len() && chars[i] == '"' {
                        for _ in 0..(count / 2) {
                            arg.push('\\');
                        }
                        if count % 2 == 1 {
                            arg.push('"');
                        } else {
                            in_quotes = !in_quotes;
                        }
                        i += 1;
                    } else {
                        for _ in 0..count {
                            arg.push('\\');
                        }
                    }
                } else if chars[i] == '"' {
                    if in_quotes && i + 1 < chars.len() && chars[i + 1] == '"' {
                        arg.push('"');
                        i += 2;
                    } else {
                        in_quotes = !in_quotes;
                        i += 1;
                    }
                } else {
                    arg.push(chars[i]);
                    i += 1;
                }
            }
            args.push(arg);
        }
        args
    }

    /// 模擬 PowerShell `NativeCommandParameterBinder.NeedQuotes`：只要引號外有空白字元就需要包雙引號。
    fn ps_need_quotes(arg: &str) -> bool {
        let mut need = false;
        let mut following_backslash = false;
        let mut quote_count = 0usize;
        for ch in arg.chars() {
            if ch == '"' && !following_backslash {
                quote_count += 1;
            } else if ch.is_whitespace() && quote_count % 2 == 0 {
                need = true;
            }
            following_backslash = ch == '\\';
        }
        need
    }

    /// 模擬 `Environment.ExpandEnvironmentVariables`（`%VAR%` 命中測試環境時展開）。
    fn expand_windows_env(text: &str, env: &[(&str, &str)]) -> String {
        let mut out = String::with_capacity(text.len());
        let mut rest = text;
        while let Some(start) = rest.find('%') {
            out.push_str(&rest[..start]);
            let after_start = &rest[start + 1..];
            if let Some(end) = after_start.find('%') {
                let name = &after_start[..end];
                if let Some((_, val)) = env.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)) {
                    out.push_str(val);
                    rest = &after_start[end + 1..];
                    continue;
                }
            }
            out.push('%');
            rest = after_start;
        }
        out.push_str(rest);
        out
    }

    /// 模擬 `powershell.exe -File <script.ps1>` 的 `CollectPSArgs` + `ParameterBinderController.BindNamedParameters`：
    /// 首字為破折號且其餘為 `-%`（`Parser.VERBATIM_PARAMETERNAME`）時被當成內部 `$using:` 參數吃掉。
    fn simulate_powershell_file_args(argv: Vec<String>) -> Vec<String> {
        argv.into_iter()
            .filter(|arg| !is_powershell_stop_parsing(arg))
            .collect()
    }

    #[derive(Clone, Copy)]
    enum PsBinderMode {
        /// Windows PowerShell 5.1（與 7.3+ Legacy）：組字串、不跳脫雙引號與結尾 `\`、經 CommandLineToArgvW。
        V51Legacy,
        /// PowerShell 7.3+（Windows/Standard）：走 `ProcessStartInfo.ArgumentList`，但遇到 `--%` 仍會吃掉並
        /// 對後續參數展開 `%VAR%` 與照空白拆開。
        V7Standard,
    }

    /// 模擬 PowerShell 解析一串參數並交給原生程式（如 `powershell.exe -File echo.ps1`）收到的結果。
    fn simulate_powershell_native(
        written_words: &[String],
        mode: PsBinderMode,
        env: &[(&str, &str)],
    ) -> Option<Vec<String>> {
        let mut saw_verbatim = false;
        let mut cmdline = String::new();
        let mut arg_list = Vec::new();
        for (idx, token) in written_words.iter().enumerate() {
            let evaluated = parse_powershell(token)?;
            if idx > 0 && !cmdline.is_empty() {
                cmdline.push(' ');
            }
            // NativeCommandParameterBinder.cs:99 — 即使原本是單引號字串，照求值後的字串比對 `--%`。
            if evaluated.eq_ignore_ascii_case("--%") {
                saw_verbatim = true;
                continue;
            }
            if evaluated.is_empty() {
                if matches!(mode, PsBinderMode::V7Standard) {
                    arg_list.push(String::new());
                }
                continue;
            }
            if saw_verbatim {
                // NativeCommandParameterBinder.cs:264-273 — 展開 %VAR%、不加引號，7.x 還照空白切開。
                let expanded = expand_windows_env(&evaluated, env);
                cmdline.push_str(&expanded);
                for piece in expanded.split(' ').filter(|s| !s.is_empty()) {
                    arg_list.push(piece.to_string());
                }
            } else {
                match mode {
                    PsBinderMode::V51Legacy => {
                        if ps_need_quotes(&evaluated) {
                            cmdline.push('"');
                            cmdline.push_str(&evaluated);
                            cmdline.push('"');
                        } else {
                            cmdline.push_str(&evaluated);
                        }
                    }
                    PsBinderMode::V7Standard => {
                        arg_list.push(evaluated);
                    }
                }
            }
        }
        let delivered = match mode {
            PsBinderMode::V51Legacy => command_line_to_argv_w(&cmdline),
            PsBinderMode::V7Standard => arg_list,
        };
        Some(simulate_powershell_file_args(delivered))
    }

    /// 模擬 `cmd.exe /d /c` 的兩階段解析（Phase 1 展開 `%VAR%`、Phase 2 處理引號與引號外 `^` 並拒收引號外特殊字元），
    /// 再交給 MSVCRT `CommandLineToArgvW` 與 `powershell.exe -File`。
    fn simulate_cmd_native(written_words: &[String], env: &[(&str, &str)]) -> Option<Vec<String>> {
        let raw_line = written_words.join(" ");
        // Phase 1：在 /c 命令列模式下，只有兩側 `%` 之間命中環境變數才展開，未命中者照原樣保留；`^` 尚未生效。
        let mut after_env = String::with_capacity(raw_line.len());
        let mut rest = raw_line.as_str();
        while let Some(start) = rest.find('%') {
            after_env.push_str(&rest[..start]);
            let after_start = &rest[start + 1..];
            if let Some(end) = after_start.find('%') {
                let name = &after_start[..end];
                if let Some((_, val)) = env.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)) {
                    after_env.push_str(val);
                } else {
                    after_env.push('%');
                    after_env.push_str(name);
                    after_env.push('%');
                }
                rest = &after_start[end + 1..];
            } else {
                after_env.push('%');
                rest = after_start;
            }
        }
        after_env.push_str(rest);

        // Phase 2：雙引號保護特殊字元；引號外 `^` 跳脫下一個字元；引號外不得有 `&|<>()`，整行不得含控制字元或 `!`。
        let mut passed_to_child = String::with_capacity(after_env.len());
        let mut chars = after_env.chars();
        let mut in_quotes = false;
        while let Some(ch) = chars.next() {
            if ch.is_control() || ch == '!' {
                return None;
            }
            if ch == '"' {
                in_quotes = !in_quotes;
                passed_to_child.push('"');
            } else if !in_quotes && ch == '^' {
                let next = chars.next()?;
                passed_to_child.push(next);
            } else if !in_quotes && matches!(ch, '&' | '|' | '<' | '>' | '(' | ')') {
                return None;
            } else {
                passed_to_child.push(ch);
            }
        }
        if in_quotes {
            return None;
        }
        let argv = command_line_to_argv_w(&passed_to_child);
        Some(simulate_powershell_file_args(argv))
    }

    #[test]
    fn hostile_words_come_back_unchanged_or_are_refused() {
        for word in hostile() {
            let posix = Shell::Posix.word(&word).unwrap();
            assert_eq!(
                parse_posix(&posix).as_deref(),
                Some(word.as_str()),
                "{word:?}"
            );
            match Shell::PowerShell.word(&word) {
                Some(written) => assert_eq!(
                    parse_powershell(&written).as_deref(),
                    Some(word.as_str()),
                    "{word:?} → {written:?}"
                ),
                None => assert!(
                    word.is_empty()
                        || word.contains('"')
                        || is_powershell_stop_parsing(&word)
                        || word.ends_with('\\') && word.contains(char::is_whitespace),
                    "{word:?}"
                ),
            }
            match Shell::Cmd.word(&word) {
                Some(written) => assert_eq!(
                    parse_cmd(&written).as_deref(),
                    Some(word.as_str()),
                    "{word:?} → {written:?}"
                ),
                None => assert!(
                    word.is_empty()
                        || word.ends_with('\\')
                        || word.contains("\\%")
                        || is_powershell_stop_parsing(&word)
                        || word.contains(['"', '!'])
                        || word.contains(char::is_control),
                    "{word:?}"
                ),
            }
        }
        // NUL 哪一種都放不進去。
        for shell in [Shell::Posix, Shell::PowerShell, Shell::Cmd] {
            assert_eq!(shell.word("a\0b"), None);
        }
    }

    #[test]
    fn powershell_stop_parsing_and_cmd_backslash_percent_are_refused() {
        // `--%` 與 Unicode 破折號變體在 PowerShell 與 cmd 都拒絕；Unix 行為不變。
        for token in ["--%", "\u{2013}-%", "\u{2014}-%", "\u{2015}-%"] {
            assert_eq!(Shell::PowerShell.word(token), None, "{token:?}");
            assert_eq!(Shell::Cmd.word(token), None, "{token:?}");
            assert_eq!(
                bash_or_powershell("C:/tool.exe", &[token]),
                None,
                "{token:?}"
            );
            assert_eq!(
                cmd_or_powershell(r"C:\tool.exe", &[token]),
                None,
                "{token:?}"
            );
            assert_eq!(
                parse_posix(&Shell::Posix.word(token).unwrap()).as_deref(),
                Some(token),
                "Unix 照舊接受 {token:?}"
            );
        }
        // cmd 裡的 `\%` 會在 `^%` 前面產生 `\"`，MSVCRT 會誤解為跳脫引號，必須拒絕；Unix 與 PowerShell 不受影響。
        assert_eq!(Shell::Cmd.word(r"a\%b"), None);
        assert_eq!(Shell::Cmd.word(r"dir\%PATH%"), None);
        assert_eq!(
            parse_powershell(&Shell::PowerShell.word(r"a\%b").unwrap()).as_deref(),
            Some(r"a\%b")
        );
        assert_eq!(
            parse_posix(&Shell::Posix.word(r"a\%b").unwrap()).as_deref(),
            Some(r"a\%b")
        );
        // 相似但不是 `--%` 精確記號的參數，以及含空白與表情的字串，兩種 Windows 殼層都要正常保留。
        for ok in [
            "--%x",
            "a--%",
            "--to",
            "-Command",
            "终端 🚀 表情",
            "100%",
            "%PATH%",
        ] {
            assert!(Shell::PowerShell.word(ok).is_some(), "PowerShell {ok:?}");
            assert!(Shell::Cmd.word(ok).is_some(), "Cmd {ok:?}");
        }
    }

    #[test]
    fn powershell_51_and_7_models_keep_every_accepted_hostile_word_intact() {
        let env = [("PATH", r"C:\Windows\System32")];

        // 先確認模擬模型確實重現 Windows 實跑的失敗：若把 `'--%'` 放進命令列，5.1 與 7 都會吃掉 `--%`，
        // 並把後面的 `'终端 🚀 表情'` 拆成三個參數、把 `'%PATH%'` 展開。
        let raw_bug = vec![
            "'--%'".to_string(),
            "'终端 🚀 表情'".to_string(),
            "'%PATH%'".to_string(),
        ];
        for mode in [PsBinderMode::V51Legacy, PsBinderMode::V7Standard] {
            let broken = simulate_powershell_native(&raw_bug, mode, &env).unwrap();
            assert_eq!(broken, vec!["终端", "🚀", "表情", r"C:\Windows\System32"]);
        }

        // 經 Shell::PowerShell 轉義後，hostile() 所有可放進去的參數（含 `终端 🚀 表情`、`%PATH%`、`两个 字` 等）
        // 在 PowerShell 5.1 與 7 的模型下都原樣送達、不丟不拆不展開。
        let words: Vec<String> = hostile()
            .into_iter()
            .filter(|word| word.chars().count() < 2_000 && Shell::PowerShell.word(word).is_some())
            .filter(|word| !word.trim().is_empty())
            .collect();
        assert!(words.iter().any(|w| w == "终端 🚀 表情"));
        assert!(!words.iter().any(|w| w == "--%"));
        let written: Vec<String> = words
            .iter()
            .map(|word| Shell::PowerShell.word(word).unwrap())
            .collect();
        for mode in [PsBinderMode::V51Legacy, PsBinderMode::V7Standard] {
            let received = simulate_powershell_native(&written, mode, &env).unwrap();
            assert_eq!(received, words);
        }
    }

    #[test]
    fn cmd_model_keeps_every_accepted_hostile_word_intact() {
        let env = [("PATH", r"C:\Windows\System32")];

        // 先確認模擬模型重現兩種失敗：`"--"^%` 交給 `powershell.exe -File` 時被吃掉；`"a\"^%"b"` 會被 MSVCRT 併錯引號。
        let dropped =
            simulate_cmd_native(&[r#""--"^%"#.into(), r#""终端 🚀 表情""#.into()], &env).unwrap();
        assert_eq!(dropped, vec!["终端 🚀 表情"]);
        let mangled = simulate_cmd_native(&[r#""a\"^%"b""#.into(), "next".into()], &env).unwrap();
        assert_ne!(mangled, vec![r"a\%b", "next"]);

        // 經 Shell::Cmd 轉義後，hostile() 所有可放進去的參數在 `cmd /d /c` 模型下都原樣送達。
        let words: Vec<String> = hostile()
            .into_iter()
            .filter(|word| word.chars().count() < 2_000 && Shell::Cmd.word(word).is_some())
            .filter(|word| !word.trim().is_empty())
            .collect();
        assert!(words.iter().any(|w| w == "终端 🚀 表情"));
        assert!(words.iter().any(|w| w == "%PATH%"));
        assert!(!words.iter().any(|w| w == "--%"));
        let written: Vec<String> = words
            .iter()
            .map(|word| Shell::Cmd.word(word).unwrap())
            .collect();
        let received = simulate_cmd_native(&written, &env).unwrap();
        assert_eq!(received, words);
    }

    #[test]
    fn written_words_keep_their_values_and_add_nothing_outside_quotes() {
        assert_eq!(Shell::Posix.word("frontend-1").unwrap(), "frontend-1");
        assert_eq!(Shell::Posix.word("它's").unwrap(), "'它'\\''s'");
        assert_eq!(Shell::PowerShell.word("它's").unwrap(), "'它''s'");
        assert_eq!(
            Shell::PowerShell.word("‘x’").unwrap(),
            "'‘‘x’’'",
            "PowerShell 把彎的單引號也當成單引號"
        );
        assert_eq!(Shell::PowerShell.word("-Command").unwrap(), "'-Command'");
        assert_eq!(Shell::PowerShell.word("$(calc)").unwrap(), "'$(calc)'");
        assert_eq!(Shell::Cmd.word("a & calc").unwrap(), "\"a & calc\"");
        assert_eq!(Shell::Cmd.word("%PATH%").unwrap(), "^%\"PATH\"^%");
        assert_eq!(Shell::Cmd.word("100%").unwrap(), "\"100\"^%");
        assert_eq!(Shell::Cmd.word("继续 T01").unwrap(), "\"继续 T01\"");
        assert_eq!(Shell::Cmd.word("a\nb"), None);
        assert_eq!(Shell::Cmd.word("say \"hi\""), None);
        assert_eq!(Shell::PowerShell.word("say \"hi\""), None);
        assert_eq!(Shell::PowerShell.word("a\nb").unwrap(), "'a\nb'");
    }

    #[test]
    fn programs_and_bases_follow_the_shell() {
        let server = Server::new(
            Path::new("/opt/tap code/tap-code-server"),
            Path::new("/var/lib/tap-code"),
        );
        // POSIX 照舊：路徑放在單引號裡；有引號或反斜線時不給。
        assert_eq!(
            server.base(Shell::Posix).unwrap(),
            "'/opt/tap code/tap-code-server' --data-dir '/var/lib/tap-code'"
        );
        let quoted = Server::new(Path::new("/opt/it's/tap"), Path::new("/var/lib/x"));
        assert_eq!(quoted.base(Shell::Posix), None);
        assert_eq!(
            server.base(Shell::PowerShell).unwrap(),
            "& '/opt/tap code/tap-code-server' --data-dir /var/lib/tap-code"
        );
        assert_eq!(
            server.base(Shell::Cmd).unwrap(),
            "@\"/opt/tap code/tap-code-server\" --data-dir /var/lib/tap-code"
        );
        assert_eq!(
            Shell::Cmd.server_from_env(),
            "@\"%TAP_CODE_SERVER%\" --data-dir \"%TAP_CODE_DATA_DIR%\""
        );
        assert_eq!(
            Shell::of_program(r"C:\Windows\System32\cmd.exe"),
            Some(Shell::Cmd)
        );
        assert_eq!(Shell::of_program("pwsh"), Some(Shell::PowerShell));
        assert_eq!(Shell::of_program("/bin/bash"), Some(Shell::Posix));
        assert_eq!(Shell::of_program("claude"), None);

        // Git Bash 尋找順序：顯式路徑 → PATH 中 git 旁的 bin/bash.exe → 使用者級 Programs/Git 或系統級 Git。
        let root = tempfile::tempdir().unwrap();
        let local_app_data = root.path().join("LocalAppData");
        let user_bash = local_app_data
            .join("Programs")
            .join("Git")
            .join("bin")
            .join("bash.exe");
        std::fs::create_dir_all(user_bash.parent().unwrap()).unwrap();
        std::fs::write(&user_bash, b"stub").unwrap();
        assert_eq!(
            resolve_git_bash(None, &[], std::slice::from_ref(&local_app_data)),
            Some(user_bash.clone())
        );

        let beside = root.path().join("PortableGit");
        let git_cmd = beside.join("cmd").join("git.exe");
        let beside_bash = beside.join("bin").join("bash.exe");
        std::fs::create_dir_all(git_cmd.parent().unwrap()).unwrap();
        std::fs::create_dir_all(beside_bash.parent().unwrap()).unwrap();
        std::fs::write(&git_cmd, b"stub").unwrap();
        std::fs::write(&beside_bash, b"stub").unwrap();
        assert_eq!(
            resolve_git_bash(
                None,
                &[beside.join("cmd")],
                std::slice::from_ref(&local_app_data),
            ),
            Some(beside_bash)
        );
    }

    /// Unix 上照真的 sh 跑一次：每個參數照原樣收到，沒有多出一段命令。
    #[cfg(unix)]
    #[test]
    fn sh_receives_each_hostile_word_as_written() {
        use std::process::Command;
        let words: Vec<String> = hostile()
            .into_iter()
            .filter(|word| word.len() < 50_000)
            .collect();
        let line = std::iter::once("printf '%s\\0'".to_string())
            .chain(words.iter().map(|word| Shell::Posix.word(word).unwrap()))
            .collect::<Vec<_>>()
            .join(" ");
        let output = Command::new("sh").arg("-c").arg(&line).output().unwrap();
        assert!(output.status.success());
        let received: Vec<String> = String::from_utf8(output.stdout)
            .unwrap()
            .split_terminator('\0')
            .map(str::to_string)
            .collect();
        assert_eq!(received, words);
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：照真的 PowerShell 與 cmd
    /// 跑一次，交給原生程式（powershell.exe 跑一支把參數寫成 JSON 的腳本）的參數跟原本的一樣，沒有多出一段。
    #[cfg(windows)]
    mod windows_smoke {
        use super::super::*;
        use super::hostile;
        use std::{os::windows::process::CommandExt, path::PathBuf, process::Command};

        struct Echo {
            dir: tempfile::TempDir,
            powershell: PathBuf,
        }

        impl Echo {
            fn new() -> Self {
                let dir = tempfile::tempdir().unwrap();
                std::fs::write(
                    dir.path().join("echo.ps1"),
                    "[IO.File]::WriteAllText($env:TAP_ECHO_OUT, (ConvertTo-Json -Compress -InputObject @($args)), (New-Object Text.UTF8Encoding $false))\r\n",
                )
                .unwrap();
                let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
                let powershell =
                    PathBuf::from(root).join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
                assert!(powershell.is_file());
                Self { dir, powershell }
            }

            /// 組一行命令：powershell.exe 跑 echo.ps1，後面接每個參數（照殼層跳脫）。
            fn line(&self, shell: Shell, words: &[String]) -> String {
                let script = self.dir.path().join("echo.ps1");
                let mut parts = vec![
                    shell.program(self.powershell.to_str().unwrap()).unwrap(),
                    "-NoProfile".into(),
                    "-NonInteractive".into(),
                    "-ExecutionPolicy".into(),
                    "Bypass".into(),
                    "-File".into(),
                    shell.word(script.to_str().unwrap()).unwrap(),
                ];
                parts.extend(words.iter().map(|word| shell.word(word).unwrap()));
                parts.join(" ")
            }

            fn received(&self, mut command: Command) -> Vec<String> {
                let out = self.dir.path().join("out.json");
                let _ = std::fs::remove_file(&out);
                let status = command.env("TAP_ECHO_OUT", &out).status().unwrap();
                assert!(status.success(), "{status:?}");
                let text = std::fs::read_to_string(&out).unwrap();
                match serde_json::from_str::<serde_json::Value>(text.trim_start_matches('\u{feff}'))
                    .unwrap()
                {
                    serde_json::Value::Array(items) => items
                        .into_iter()
                        .map(|item| item.as_str().unwrap_or_default().to_string())
                        .collect(),
                    serde_json::Value::String(one) => vec![one],
                    other => panic!("{other}"),
                }
            }
        }

        /// 放得進這種殼層、不太長的那些（命令列最長 32767 個字）。
        fn fitting(shell: Shell) -> Vec<String> {
            hostile()
                .into_iter()
                .filter(|word| word.chars().count() < 2_000 && shell.word(word).is_some())
                // 只有空白的參數：PowerShell 腳本的 $args 收得到，但各版本的 ConvertTo-Json 寫法不同，另外比。
                .filter(|word| !word.trim().is_empty())
                .collect()
        }

        fn encoded(script: &str) -> String {
            use base64::Engine;
            let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
            base64::engine::general_purpose::STANDARD.encode(bytes)
        }

        #[test]
        fn windows_smoke_team_commands_keep_each_argument_in_powershell() {
            let echo = Echo::new();
            let words = fitting(Shell::PowerShell);
            let line = echo.line(Shell::PowerShell, &words);
            let mut shells = vec![echo.powershell.clone()];
            // 有 PowerShell 7 時也跑一次（7.3 起交給原生程式的做法不同）。
            let path = std::env::var_os("PATH")
                .map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
                .unwrap_or_default();
            if let Some(pwsh) = crate::agents::find("pwsh", &path) {
                shells.push(pwsh);
            }
            for shell in shells {
                let mut command = Command::new(&shell);
                command
                    .args(["-NoProfile", "-NonInteractive", "-EncodedCommand"])
                    .arg(encoded(&line));
                assert_eq!(echo.received(command), words, "{}", shell.display());
            }
        }

        #[test]
        fn windows_smoke_team_commands_keep_each_argument_in_cmd() {
            let echo = Echo::new();
            let words = fitting(Shell::Cmd);
            let line = echo.line(Shell::Cmd, &words);
            // 沒帶 /s（cmd 會拿掉開頭與結尾的引號，開頭的 `@` 讓它不拿），與帶 /s 整行再包一層引號的兩種。
            let mut bare = Command::new("cmd.exe");
            bare.args(["/d", "/c"]).raw_arg(&line);
            assert_eq!(echo.received(bare), words);
            let mut wrapped = Command::new("cmd.exe");
            wrapped
                .args(["/d", "/s", "/c"])
                .raw_arg(format!("\"{line}\""));
            assert_eq!(echo.received(wrapped), words);
        }
    }
}
