//! 只核對本次會話的 CLI 回報與系統規則。啟動參數只表示意圖，不能證明沙箱或帳號接受了 Auto。
use crate::harness::cli::{AutoMode, AutoModeConflict, AutoModeInput};
use anyhow::{bail, ensure, Context, Result};
use serde_json::Value;
use std::{
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
    time::UNIX_EPOCH,
};

const PROFILE: &str = "tap-antigravity";
const RULES_DIR: &str = "/etc/apparmor.d";
const RULE: &str = "/etc/apparmor.d/tap-antigravity";
const ABI5: &str = "/etc/apparmor.d/abi/5.0";
const PARSER: &str = "/usr/sbin/apparmor_parser";
const EXPECTED_PROGRAM_NAME: &str = "agy";
const MAX_RULE_BYTES: u64 = 16 * 1024;
const MAX_OTHER_RULE_BYTES: u64 = 64 * 1024;
const MAX_PARSER_STDERR: usize = 512;

static INSTALL: Mutex<()> = Mutex::new(());

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RuleAbi {
    V4,
    V5,
}

#[derive(Clone)]
struct System {
    restriction: PathBuf,
    profiles: PathBuf,
    rules_dir: PathBuf,
    rule: PathBuf,
    abi5: PathBuf,
    parser: PathBuf,
    proc_root: PathBuf,
    root: bool,
    #[cfg(test)]
    safe_root_prefix: Option<PathBuf>,
}

#[cfg(test)]
static TEST_SYSTEM: Mutex<Option<System>> = Mutex::new(None);
#[cfg(test)]
static TEST_SYSTEM_LOCK: Mutex<()> = Mutex::new(());

#[cfg(test)]
struct TestSystemGuard {
    _lock: std::sync::MutexGuard<'static, ()>,
}

#[cfg(test)]
impl Drop for TestSystemGuard {
    fn drop(&mut self) {
        *TEST_SYSTEM.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

#[cfg(test)]
fn override_system_for_test(system: System) -> TestSystemGuard {
    let lock = TEST_SYSTEM_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    *TEST_SYSTEM.lock().unwrap_or_else(|e| e.into_inner()) = Some(system);
    TestSystemGuard { _lock: lock }
}

impl System {
    fn host() -> Self {
        #[cfg(test)]
        if let Some(system) = TEST_SYSTEM
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            return system;
        }
        #[cfg(debug_assertions)]
        if let Ok(root) = std::env::var("TAP_CODE_TEST_APPARMOR_ROOT") {
            let root = root.trim();
            if !root.is_empty() {
                // 僅供 debug 整合測試隔離主機環境：限制檔、載入清單、規則目錄與 proc 皆改由測試根目錄讀取，
                // parser 維持寫死並強制非 root，絕不覆寫規則檔或呼叫真實 apparmor_parser。
                let root = PathBuf::from(root);
                let rules_dir = root.join("apparmor.d");
                return Self {
                    restriction: root.join("restrict"),
                    profiles: root.join("profiles"),
                    rule: rules_dir.join(PROFILE),
                    abi5: rules_dir.join("abi/5.0"),
                    rules_dir,
                    parser: PARSER.into(),
                    proc_root: root.join("proc"),
                    root: false,
                    #[cfg(test)]
                    safe_root_prefix: None,
                };
            }
        }
        Self {
            restriction: "/proc/sys/kernel/apparmor_restrict_unprivileged_userns".into(),
            profiles: "/sys/kernel/security/apparmor/profiles".into(),
            rules_dir: RULES_DIR.into(),
            rule: RULE.into(),
            abi5: ABI5.into(),
            parser: PARSER.into(),
            proc_root: "/proc".into(),
            root: crate::account::is_root(),
            #[cfg(test)]
            safe_root_prefix: None,
        }
    }

    fn rule_abi(&self) -> RuleAbi {
        if self.abi5.is_file() {
            RuleAbi::V5
        } else {
            RuleAbi::V4
        }
    }

    fn restricted(&self) -> Result<bool> {
        match fs::read_to_string(&self.restriction) {
            Ok(s) => match s.trim() {
                "1" => Ok(true),
                "0" => Ok(false),
                _ => bail!("无法识别系统的沙箱安全设置"),
            },
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(_) => bail!("无法读取系统的沙箱安全设置"),
        }
    }

    fn profile_loaded(&self, name: &str) -> io::Result<bool> {
        for line in BufReader::new(fs::File::open(&self.profiles)?).lines() {
            if line?.split_whitespace().next() == Some(name) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn loaded(&self) -> io::Result<bool> {
        self.profile_loaded(PROFILE)
    }

    fn existing(&self) -> Result<Option<(String, Option<u64>)>> {
        let meta = match fs::symlink_metadata(&self.rule) {
            Ok(meta) => {
                ensure!(
                    meta.is_file() && meta.len() <= MAX_RULE_BYTES,
                    "系统规则文件异常，请联系系统管理员"
                );
                meta
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(_) => bail!("无法检查系统规则文件"),
        };
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64);
        let raw = fs::read_to_string(&self.rule).context("无法读取系统规则文件")?;
        Ok(Some((raw, mtime)))
    }

    /// 讀取執行中程序的 AppArmor 規則名稱（同一使用者即可讀取 `/proc/<pid>/attr/apparmor/current`）。
    fn proc_profile(&self, pid: u32) -> Option<String> {
        let raw =
            fs::read_to_string(self.proc_root.join(format!("{pid}/attr/apparmor/current"))).ok()?;
        let trimmed = raw.trim();
        let name = trimmed.split_whitespace().next()?;
        (!name.is_empty()).then(|| name.to_owned())
    }

    /// 掃描 `/etc/apparmor.d` 頂層其他檔案與已載入清單，找出是否已有其他規則附著同一真實執行路徑。
    fn find_other_covering_rule(&self, canonical_path: &str) -> Option<(String, Option<u64>)> {
        if let Ok(entries) = fs::read_dir(&self.rules_dir) {
            let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
            paths.sort();
            for entry_path in paths {
                let Some(file_name) = entry_path.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if file_name.starts_with('.')
                    || file_name == PROFILE
                    || matches!(
                        file_name,
                        "abi"
                            | "abstractions"
                            | "tunables"
                            | "local"
                            | "cache"
                            | "disable"
                            | "force-complain"
                    )
                {
                    continue;
                }
                let Ok(meta) = fs::symlink_metadata(&entry_path) else {
                    continue;
                };
                if !meta.is_file() || meta.len() > MAX_OTHER_RULE_BYTES {
                    continue;
                }
                let Ok(raw) = fs::read_to_string(&entry_path) else {
                    continue;
                };
                if let Some(profile_name) = profile_covering_path(&raw, canonical_path) {
                    let mtime = meta
                        .modified()
                        .ok()
                        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                        .map(|d| d.as_millis() as u64);
                    return Some((profile_name, mtime));
                }
            }
        }
        // 已載入清單中直接以執行檔路徑為名的傳統 profile 也算已覆蓋。
        if matches!(self.profile_loaded(canonical_path), Ok(true)) {
            return Some((canonical_path.to_owned(), None));
        }
        None
    }

    /// 客觀判定該會話是否已套用規則、或啟動於規則生效之前。
    fn session_rule_state(
        &self,
        input: &AutoModeInput<'_>,
        covering_profile: &str,
        rule_mtime_ms: Option<u64>,
    ) -> SessionRuleState {
        if let Some(pid) = input.session_pid {
            if let Some(current) = self.proc_profile(pid) {
                if current == covering_profile {
                    return SessionRuleState::Applied;
                }
                if current == "unconfined" {
                    return SessionRuleState::Stale;
                }
            }
        }
        match (input.session_created_at, rule_mtime_ms) {
            (Some(created), Some(mtime)) if created < mtime => SessionRuleState::Stale,
            _ => SessionRuleState::Unknown,
        }
    }

    /// root 寫規則前檢查路徑安全：檔名須為 agy，且執行檔與每一層父目錄均由 root 擁有且群組與其他人不可寫。
    fn verify_root_executable_safety(&self, canonical: &Path) -> Result<()> {
        ensure!(
            canonical.file_name().and_then(|n| n.to_str()) == Some(EXPECTED_PROGRAM_NAME),
            "程序路径权限不安全，无法添加系统规则，请联系系统管理员"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let file_meta = fs::symlink_metadata(canonical).map_err(|_| {
                anyhow::anyhow!("程序路径权限不安全，无法添加系统规则，请联系系统管理员")
            })?;
            ensure!(
                file_meta.is_file() && file_meta.uid() == 0 && (file_meta.mode() & 0o022) == 0,
                "程序路径权限不安全，无法添加系统规则，请联系系统管理员"
            );
            #[cfg(test)]
            let stop_at = self.safe_root_prefix.as_deref();
            #[cfg(not(test))]
            let stop_at: Option<&Path> = None;

            let mut current = canonical.parent();
            while let Some(dir) = current {
                let dir_meta = fs::symlink_metadata(dir).map_err(|_| {
                    anyhow::anyhow!("程序路径权限不安全，无法添加系统规则，请联系系统管理员")
                })?;
                ensure!(
                    dir_meta.is_dir() && dir_meta.uid() == 0 && (dir_meta.mode() & 0o022) == 0,
                    "程序路径权限不安全，无法添加系统规则，请联系系统管理员"
                );
                if stop_at.is_some_and(|boundary| dir == boundary) {
                    break;
                }
                current = dir.parent();
            }
        }
        Ok(())
    }

    fn write(&self, content: &str) -> Result<()> {
        let temp = self
            .rule
            .with_file_name(format!(".tap-antigravity-{}", uuid::Uuid::new_v4()));
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)
            .context("无法创建临时规则文件")?;
        let result = (|| -> io::Result<()> {
            f.write_all(content.as_bytes())?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                f.set_permissions(fs::Permissions::from_mode(0o644))?;
            }
            f.sync_all()?;
            fs::rename(&temp, &self.rule)
        })();
        if result.is_err() {
            let _ = fs::remove_file(&temp);
        }
        result.context("无法保存系统规则")
    }

    fn install(
        &self,
        content: &str,
        previous: Option<&str>,
        previous_path: Option<&str>,
        new_path: &str,
    ) -> Result<()> {
        ensure!(self.root, "需要系统管理员权限");
        self.write(content)?;
        let mut child = match Command::new(&self.parser)
            .arg("-r")
            .arg(&self.rule)
            .env_clear()
            .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
        {
            Ok(child) => child,
            Err(err) => {
                self.rollback_and_log(previous, &format!("启动规则解析程序失败：{err}"));
                bail!("无法加载系统规则，请检查系统安全模块是否已安装并运行");
            }
        };
        let mut stderr_buf = Vec::new();
        if let Some(stderr) = child.stderr.take() {
            let _ = stderr
                .take((MAX_PARSER_STDERR + 1) as u64)
                .read_to_end(&mut stderr_buf);
        }
        let status = match child.wait() {
            Ok(status) => status,
            Err(err) => {
                self.rollback_and_log(previous, &format!("等待规则解析程序失败：{err}"));
                bail!("无法加载系统规则，请检查系统安全模块是否已安装并运行");
            }
        };
        if !status.success() {
            let summary = summarize_stderr(&stderr_buf);
            let code = status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "信号终止".into());
            self.rollback_and_log(
                previous,
                &format!("加载 Antigravity 系统规则失败（退出码：{code}，输出：{summary}）"),
            );
            bail!("无法加载系统规则，请检查系统安全模块是否已安装并运行");
        }
        if !matches!(self.loaded(), Ok(true)) {
            crate::log_warn!(
                "已执行系统规则加载命令但未能确认规则生效：{}（目标路径：{}）",
                PROFILE,
                new_path
            );
            bail!("无法确认系统规则已加载，请联系系统管理员");
        }
        match previous_path {
            Some(old) => crate::log_info!(
                "已更新并加载 Antigravity 系统规则：{}（原路径：{}）",
                new_path,
                old
            ),
            None => crate::log_info!("已新建并加载 Antigravity 系统规则：{}", new_path),
        }
        Ok(())
    }

    fn rollback_and_log(&self, previous: Option<&str>, reason: &str) {
        let rollback = match previous {
            Some(raw) => self.write(raw),
            None => fs::remove_file(&self.rule).context("无法还原规则文件"),
        };
        match rollback {
            Ok(()) => crate::log_warn!("{}；已还原原规则文件", reason),
            Err(err) => crate::log_warn!("{}；还原规则文件失败：{}", reason, err),
        }
    }
}

fn summarize_stderr(bytes: &[u8]) -> String {
    let text = String::from_utf8_lossy(bytes);
    let cleaned: String = text
        .lines()
        .take(4)
        .map(|line| {
            line.chars()
                .filter(|c| !c.is_control() || *c == '\t')
                .collect::<String>()
        })
        .filter(|line| !line.trim().is_empty())
        .collect::<Vec<_>>()
        .join(" | ");
    if cleaned.is_empty() {
        "无输出".into()
    } else if cleaned.chars().count() > 240 {
        cleaned.chars().take(240).collect::<String>() + "…"
    } else {
        cleaned
    }
}

fn rule_for(path: &str, abi: RuleAbi) -> Result<String> {
    // 同一條路徑也用於終端命令，拒絕 Shell、AppArmor 樣式及規則分隔符號。
    let safe = path
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'_' | b'.' | b'-' | b'+'));
    ensure!(
        path.starts_with('/') && safe,
        "程序路径含有不支持的字符，请联系系统管理员"
    );
    Ok(match abi {
        RuleAbi::V5 => format!(
            "abi <abi/5.0>,\ninclude <tunables/global>\n\nprofile {PROFILE} {path} flags=(unconfined) {{\n  userns,\n  @{{exec_path}} mr,\n}}\n"
        ),
        RuleAbi::V4 => format!(
            "abi <abi/4.0>,\ninclude <tunables/global>\n\nprofile {PROFILE} {path} flags=(unconfined) {{\n  userns,\n}}\n"
        ),
    })
}

fn managed_path(raw: &str) -> Option<&str> {
    let body = raw
        .lines()
        .filter(|l| !l.trim_start().starts_with('#'))
        .collect::<Vec<_>>()
        .join(" ");
    let path = raw.lines().find_map(|l| {
        l.trim()
            .strip_prefix("profile tap-antigravity ")?
            .split_whitespace()
            .next()
    })?;
    for abi in [RuleAbi::V5, RuleAbi::V4] {
        let Ok(expected) = rule_for(path, abi) else {
            return None;
        };
        if body.split_whitespace().eq(expected.split_whitespace()) {
            return Some(path);
        }
    }
    None
}

/// 檢查其他 AppArmor 規則檔中是否已有附著至 `canonical_path` 的 profile，回傳該 profile 名稱。
fn profile_covering_path(raw: &str, canonical_path: &str) -> Option<String> {
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        // 支援 `profile <name> <attachment> ... {`、`profile <attachment> ... {` 與 `<attachment> ... {`。
        if let Some(rest) = trimmed.strip_prefix("profile ") {
            let mut tokens = split_apparmor_tokens(rest);
            let Some(first) = tokens.next() else {
                continue;
            };
            match tokens.next() {
                Some(attachment) => {
                    if matches_canonical(attachment, canonical_path) {
                        return Some(first.to_owned());
                    }
                }
                None => {
                    if matches_canonical(first, canonical_path) {
                        return Some(first.to_owned());
                    }
                }
            }
        } else if (trimmed.starts_with('/') || trimmed.starts_with("\"/")) && trimmed.contains('{')
        {
            let mut tokens = split_apparmor_tokens(trimmed);
            if let Some(attachment) = tokens.next() {
                if matches_canonical(attachment, canonical_path) {
                    return Some(attachment.to_owned());
                }
            }
        }
    }
    None
}

fn split_apparmor_tokens(mut s: &str) -> impl Iterator<Item = &str> {
    std::iter::from_fn(move || {
        s = s.trim_start();
        if s.is_empty() {
            return None;
        }
        if let Some(rest) = s.strip_prefix('"') {
            let end = rest.find('"')?;
            let token = &rest[..end];
            s = &rest[end + 1..];
            Some(token)
        } else {
            let end = s
                .find(|c: char| c.is_whitespace() || c == '{')
                .unwrap_or(s.len());
            if end == 0 {
                return None;
            }
            let token = &s[..end];
            s = &s[end..];
            Some(token)
        }
    })
}

fn matches_canonical(attachment: &str, canonical_path: &str) -> bool {
    if attachment == canonical_path {
        return true;
    }
    if attachment.starts_with('/') && !attachment.contains(['*', '?', '[', '{']) {
        if let Ok(resolved) = Path::new(attachment).canonicalize() {
            return resolved.to_str() == Some(canonical_path);
        }
    }
    false
}

#[derive(Default)]
struct Signals {
    explicit_account: bool,
    rollout: bool,
    sandbox: bool,
    hidden: bool,
}

impl Signals {
    fn read(line: Option<&Value>, startup_output: &[u8], tail_output: &[u8]) -> Self {
        let startup = crate::transcript::strip_ansi(&String::from_utf8_lossy(startup_output))
            .to_ascii_lowercase();
        let tail = crate::transcript::strip_ansi(&String::from_utf8_lossy(tail_output))
            .to_ascii_lowercase();
        let has_explicit_account = |text: &str| {
            text.lines().any(|s| {
                s.contains("auto mode")
                    && (s.contains("account")
                        || s.contains("subscription")
                        || s.contains("your plan")
                        || s.contains("this plan"))
                    && [
                        "not available",
                        "not supported",
                        "unsupported",
                        "does not support",
                        "unavailable",
                    ]
                    .iter()
                    .any(|m| s.contains(m))
            })
        };
        let has_sandbox_text = |text: &str| {
            text.contains("terminal sandbox is not available on this host")
                || text.contains("terminal sandbox unavailable")
                || text.contains("--mode auto is not available")
                || text.contains("--mode 'auto' is not available")
                || text.contains("--mode \"auto\" is not available")
        };
        let has_rollout_text = |text: &str| text.contains("may not be rolled out to you");
        let has_hidden_text = |text: &str| {
            text.contains("auto mode is hidden")
                || text.contains("auto mode is unavailable")
                || (text.contains("auto mode is not available") && !has_rollout_text(text))
        };

        let explicit_account = has_explicit_account(&startup) || has_explicit_account(&tail);
        let rollout = has_rollout_text(&startup) || has_rollout_text(&tail);
        // 實錄中 agy 1.5.26 在已載入 AppArmor 規則且 cycle_mode 為 "auto" 時，狀態列仍可能回報
        // sandbox.enabled = false；因此不將 sandbox.enabled == false 單獨視為 AppArmor 阻擋或
        // Auto 不可用，僅採計明確的沙箱不可用訊號與系統層限制檢查。
        let sandbox = has_sandbox_text(&startup)
            || has_sandbox_text(&tail)
            || line.is_some_and(|v| {
                v["sandbox"]["available"] == false || v["sandbox"] == "unavailable"
            });
        let hidden = has_hidden_text(&startup)
            || has_hidden_text(&tail)
            || line.is_some_and(|v| v["auto_mode_available"] == false);
        Self {
            explicit_account,
            rollout,
            sandbox,
            hidden,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SessionRuleState {
    Applied,
    Stale,
    Unknown,
}

enum RuleOutcome {
    Covered {
        profile: String,
        mtime_ms: Option<u64>,
    },
    NeedsInstall {
        previous: Option<String>,
        previous_path: Option<String>,
    },
    Return(AutoMode),
}

pub(super) fn check(program: &Path, input: &AutoModeInput<'_>) -> Result<AutoMode> {
    System::host().check(program, input)
}

impl System {
    fn check(&self, program: &Path, input: &AutoModeInput<'_>) -> Result<AutoMode> {
        let mut state = AutoMode::default();
        if !program.is_absolute() || !crate::agents::is_executable(program) {
            state.message = "未找到可执行的 Antigravity 程序，请检查程序路径".into();
            return Ok(state);
        }
        let canonical = program.canonicalize().context("无法解析程序路径")?;
        let path = canonical.to_str().context("程序路径格式有误")?;
        state.executable = Some(path.to_owned());

        let line = input.statusline.filter(|v| v["product"] == "antigravity");
        let signals = Signals::read(line, input.startup_output, input.tail_output);
        // 狀態列回報的模式照原樣保留，衝突透過 available 與 reason 表達。
        state.mode = line
            .and_then(|v| {
                v["cycle_mode"]
                    .as_str()
                    .or_else(|| v["permission_mode"].as_str())
            })
            .filter(|s| super::cli::MODES.contains(s))
            .map(str::to_owned);

        if signals.explicit_account {
            state.reason = "account";
            state.message = "当前账号不支持 Auto 模式，请更换受支持的账号".into();
            return Ok(state);
        }

        let positive = state.mode.as_deref() == Some("auto")
            || line.is_some_and(|v| {
                v["sandbox"]["available"] == true || v["auto_mode_available"] == true
            });
        let restricted = self.restricted()?;

        if !restricted {
            if signals.rollout {
                state.reason = "account";
                state.message = "当前账号暂未开放或不支持 Auto 模式，请更换受支持的账号".into();
                return Ok(state);
            }
            if signals.sandbox || signals.hidden {
                state.message = "当前会话未提供 Auto 模式，请检查终端沙箱和账号支持情况".into();
                return Ok(state);
            }
            state.available = true;
            state.reason = "none";
            state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
            return Ok(state);
        }

        // 系統有限制：在鎖內核對規則狀態、避免與其他規則衝突，必要時安裝規則。
        let _guard = INSTALL.lock().unwrap_or_else(|e| e.into_inner());
        let outcome = self.evaluate_restricted(
            program, &canonical, path, input, &signals, positive, &mut state,
        )?;
        match outcome {
            RuleOutcome::Return(done) => Ok(done),
            RuleOutcome::NeedsInstall {
                previous,
                previous_path,
            } => {
                let content = match rule_for(path, self.rule_abi()) {
                    Ok(content) => content,
                    Err(e) => {
                        state.message = e.to_string();
                        return Ok(state);
                    }
                };
                if self.root {
                    if let Err(e) = self.verify_root_executable_safety(&canonical) {
                        state.reason = "unknown";
                        state.can_enable = false;
                        state.message = e.to_string();
                        return Ok(state);
                    }
                }
                state.reason = "system";
                state.can_enable = true;
                state.message =
                    "系统安全设置阻止 Antigravity 使用终端沙箱。需要为此程序添加系统规则，然后重新连接会话"
                        .into();
                if !input.enable {
                    return Ok(state);
                }
                if let Some(confirmed) = input.confirmed_executable {
                    let rechecked = program.canonicalize().context("无法解析程序路径")?;
                    if rechecked.to_str() != Some(confirmed) {
                        return Err(
                            AutoModeConflict("程序路径已更改，请重新检查并确认".into()).into()
                        );
                    }
                }
                if !self.root {
                    state.command = Some(format!(
                        "sudo install -m 0644 /dev/stdin {RULE} <<'TAP_CODE_RULE' && sudo {PARSER} -r {RULE}\n{content}TAP_CODE_RULE"
                    ));
                    state.message =
                        "请在执行机器的 bash 或 zsh 终端中运行命令，然后重新连接会话".into();
                    return Ok(state);
                }
                self.install(
                    &content,
                    previous.as_deref(),
                    previous_path.as_deref(),
                    path,
                )?;
                state.reason = "none";
                state.can_enable = false;
                state.restart_required = true;
                state.message = "已加载系统规则，请重新连接会话，再确认实际审批模式".into();
                Ok(state)
            }
            RuleOutcome::Covered { profile, mtime_ms } => {
                match self.session_rule_state(input, &profile, mtime_ms) {
                    SessionRuleState::Applied => {
                        // 程序已客觀證實套用覆蓋規則：此時沙箱仍不可用並非重連能解決，不得設 restartRequired。
                        if signals.sandbox {
                            state.restart_required = false;
                            state.message =
                                "当前会话未提供 Auto 模式，请检查终端沙箱和账号支持情况".into();
                            return Ok(state);
                        }
                    }
                    SessionRuleState::Stale => {
                        if signals.sandbox || !positive {
                            state.restart_required = true;
                            state.message =
                                "系统规则已加载，但当前会话启动于规则生效之前，请重新连接会话后确认实际审批模式"
                                    .into();
                            return Ok(state);
                        }
                    }
                    SessionRuleState::Unknown => {
                        if signals.sandbox {
                            state.restart_required = true;
                            state.message =
                                "系统规则已加载，但当前会话启动于规则生效之前，请重新连接会话后确认实际审批模式"
                                    .into();
                            return Ok(state);
                        }
                    }
                }
                if signals.rollout {
                    state.reason = "account";
                    state.restart_required = false;
                    state.message = "当前账号暂未开放或不支持 Auto 模式，请更换受支持的账号".into();
                    return Ok(state);
                }
                if signals.hidden {
                    state.restart_required = false;
                    state.message = "当前会话未提供 Auto 模式，请检查终端沙箱和账号支持情况".into();
                    return Ok(state);
                }
                state.available = true;
                state.reason = "none";
                state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
                Ok(state)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn evaluate_restricted(
        &self,
        _program: &Path,
        _canonical: &Path,
        path: &str,
        input: &AutoModeInput<'_>,
        signals: &Signals,
        positive: bool,
        state: &mut AutoMode,
    ) -> Result<RuleOutcome> {
        let existing = self.existing()?;
        let (existing_raw, existing_mtime) = match existing {
            Some((raw, mtime)) => (Some(raw), mtime),
            None => (None, None),
        };
        let old_path = existing_raw
            .as_deref()
            .and_then(managed_path)
            .map(str::to_owned);

        // 1. /etc/apparmor.d/tap-antigravity 存在但與本專案範本不同：須同時確認附著目前路徑且已載入才算覆蓋，否則不覆蓋。
        if let Some(raw) = existing_raw.as_deref() {
            if old_path.is_none() {
                let covers_current = profile_covering_path(raw, path).is_some();
                if covers_current
                    && (matches!(self.loaded(), Ok(true))
                        || input
                            .session_pid
                            .and_then(|pid| self.proc_profile(pid))
                            .as_deref()
                            == Some(PROFILE))
                {
                    return Ok(RuleOutcome::Covered {
                        profile: PROFILE.into(),
                        mtime_ms: existing_mtime,
                    });
                }
                if positive && !signals.sandbox && !signals.hidden && !signals.rollout {
                    state.available = true;
                    state.reason = "none";
                    state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
                    return Ok(RuleOutcome::Return(std::mem::take(state)));
                }
                state.reason = "unknown";
                state.can_enable = false;
                state.message = "现有系统规则由其他程序管理，请联系系统管理员".into();
                return Ok(RuleOutcome::Return(std::mem::take(state)));
            }
        }

        // 2. 受管規則檔存在且指向目前真實路徑。
        if old_path.as_deref() == Some(path) {
            match self.loaded() {
                Ok(true) => {
                    return Ok(RuleOutcome::Covered {
                        profile: PROFILE.into(),
                        mtime_ms: existing_mtime,
                    });
                }
                Ok(false) => {
                    return Ok(RuleOutcome::NeedsInstall {
                        previous: existing_raw,
                        previous_path: old_path,
                    });
                }
                Err(_) if !self.root => {
                    // 一般使用者常無法讀取 securityfs：先用該會話的 /proc/<pid>/attr/apparmor/current 確認。
                    let current_profile = input.session_pid.and_then(|pid| self.proc_profile(pid));
                    if current_profile.as_deref() == Some(PROFILE) {
                        return Ok(RuleOutcome::Covered {
                            profile: PROFILE.into(),
                            mtime_ms: existing_mtime,
                        });
                    }
                    // 若新會話（建立於規則檔寫入之後）仍印出沙箱不可用且未套用規則，代表尚未載入核心，重新允許取得命令。
                    let post_rule_failed = signals.sandbox
                        && current_profile.as_deref() == Some("unconfined")
                        && input
                            .session_created_at
                            .zip(existing_mtime)
                            .is_some_and(|(created, mtime)| created >= mtime);
                    if post_rule_failed {
                        return Ok(RuleOutcome::NeedsInstall {
                            previous: existing_raw,
                            previous_path: old_path,
                        });
                    }
                    if positive && !signals.sandbox && !signals.hidden && !signals.rollout {
                        state.available = true;
                        state.reason = "none";
                        state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
                        return Ok(RuleOutcome::Return(std::mem::take(state)));
                    }
                    // 規則檔已吻合但載入狀態未知：canEnable 改為 false 讓前端分辨「已執行過命令、待重新連接驗證」。
                    state.reason = "system";
                    state.can_enable = false;
                    state.restart_required = true;
                    state.message = "已检测到系统规则文件，请重新连接会话以确认是否生效".into();
                    return Ok(RuleOutcome::Return(std::mem::take(state)));
                }
                Err(_) => bail!("无法检查系统已加载的规则"),
            }
        }

        // 3. 寫入前掃描 /etc/apparmor.d 其他檔案與已載入清單，避免重複寫入衝突的附著規則。
        if let Some((other_profile, other_mtime)) = self.find_other_covering_rule(path) {
            let other_loaded = matches!(self.profile_loaded(&other_profile), Ok(true))
                || input
                    .session_pid
                    .and_then(|pid| self.proc_profile(pid))
                    .as_deref()
                    == Some(other_profile.as_str());
            if other_loaded {
                return Ok(RuleOutcome::Covered {
                    profile: other_profile,
                    mtime_ms: other_mtime,
                });
            }
            if positive && !signals.sandbox && !signals.hidden && !signals.rollout {
                state.available = true;
                state.reason = "none";
                state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
                return Ok(RuleOutcome::Return(std::mem::take(state)));
            }
            state.reason = "unknown";
            state.can_enable = false;
            state.message = "已有其他系统规则覆盖此程序，请检查现有规则后再重试".into();
            return Ok(RuleOutcome::Return(std::mem::take(state)));
        }

        // 4. 沒有可辨識的規則檔，但 CLI 已有正向證據（例如其他未命名規則放行且已進入 auto）。
        if positive && !signals.sandbox && !signals.hidden && !signals.rollout {
            state.available = true;
            state.reason = "none";
            state.message = "系统支持 Auto 模式，实际审批模式以程序回报为准".into();
            return Ok(RuleOutcome::Return(std::mem::take(state)));
        }

        Ok(RuleOutcome::NeedsInstall {
            previous: existing_raw,
            previous_path: old_path,
        })
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::{symlink, PermissionsExt};

    fn executable(path: &Path, script: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
            fs::set_permissions(parent, fs::Permissions::from_mode(0o755)).unwrap();
        }
        fs::write(path, script).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn fixture() -> (tempfile::TempDir, System, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        fs::set_permissions(base, fs::Permissions::from_mode(0o755)).unwrap();
        let rules_dir = base.join("apparmor.d");
        fs::create_dir_all(&rules_dir).unwrap();
        let proc_root = base.join("proc");
        fs::create_dir_all(&proc_root).unwrap();
        let sys = System {
            restriction: base.join("restrict"),
            profiles: base.join("profiles"),
            rules_dir: rules_dir.clone(),
            rule: rules_dir.join(PROFILE),
            abi5: rules_dir.join("abi/5.0"),
            parser: base.join("parser"),
            proc_root,
            root: true,
            safe_root_prefix: Some(base.to_path_buf()),
        };
        let program = base.join("bin/agy");
        executable(&program, "#!/bin/sh\nexit 1\n");
        executable(
            &sys.parser,
            "#!/bin/sh\nset -eu\ntest \"$1\" = -r\ntest \"$2\" = \"${0%/*}/apparmor.d/tap-antigravity\"\necho 'tap-antigravity (unconfined)' > \"${0%/*}/profiles\"\n",
        );
        fs::write(&sys.profiles, "").unwrap();
        (dir, sys, program)
    }

    fn input_with<'a>(
        line: Option<&'a Value>,
        startup: &'a [u8],
        tail: &'a [u8],
        enable: bool,
    ) -> AutoModeInput<'a> {
        AutoModeInput {
            statusline: line,
            startup_output: startup,
            tail_output: tail,
            enable,
            ..Default::default()
        }
    }

    #[test]
    fn template_selects_abi4_or_abi5_and_managed_path_recognizes_both() {
        let (d, sys, program) = fixture();
        fs::write(&sys.restriction, "1\n").unwrap();
        let real = program.canonicalize().unwrap();
        let real_str = real.to_str().unwrap();

        // 1. 沒有 abi/5.0（Ubuntu 24.04–25.04 / Debian 13 AppArmor 4.x）：產出 abi/4.0 且不含 @{exec_path}。
        let res = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(res.restart_required);
        let v4 = fs::read_to_string(&sys.rule).unwrap();
        assert!(v4.contains("abi <abi/4.0>,"));
        assert!(!v4.contains("@{exec_path}"));
        assert_eq!(managed_path(&v4), Some(real_str));

        // 2. 存在 abi/5.0（Ubuntu 26.04 AppArmor 5.x）：產出 abi/5.0 與 @{exec_path} mr,，且兩版皆被 managed_path 認得。
        fs::create_dir_all(sys.abi5.parent().unwrap()).unwrap();
        fs::write(&sys.abi5, "").unwrap();
        let v2 = d.path().join("v2/agy");
        executable(&v2, "#!/bin/sh\n");
        let v2_real = v2.canonicalize().unwrap();
        let v2_str = v2_real.to_str().unwrap();
        sys.check(&v2, &input_with(None, &[], &[], true)).unwrap();
        let v5 = fs::read_to_string(&sys.rule).unwrap();
        assert!(v5.contains("abi <abi/5.0>,"));
        assert!(v5.contains("@{exec_path} mr,"));
        assert_eq!(managed_path(&v5), Some(v2_str));
        assert_eq!(managed_path(&v4), Some(real_str));
    }

    #[test]
    fn restricted_system_requires_loaded_rule_for_the_real_executable() {
        let (d, sys, program) = fixture();
        let link = d.path().join("link");
        symlink(&program, &link).unwrap();
        assert!(
            sys.check(&link, &AutoModeInput::default())
                .unwrap()
                .available
        );
        fs::write(&sys.restriction, "0\n").unwrap();
        assert!(
            sys.check(&link, &AutoModeInput::default())
                .unwrap()
                .available
        );
        fs::write(&sys.restriction, "1\n").unwrap();
        let blocked = sys.check(&link, &AutoModeInput::default()).unwrap();
        assert!(blocked.can_enable && !blocked.available);
        assert_eq!(blocked.reason, "system");
        assert!(!sys.rule.exists());
        let enabled = sys.check(&link, &input_with(None, &[], &[], true)).unwrap();
        assert!(enabled.restart_required && !enabled.available);
        let real = program.canonicalize().unwrap();
        assert_eq!(
            managed_path(&fs::read_to_string(&sys.rule).unwrap()),
            real.to_str()
        );
        assert!(
            sys.check(&link, &AutoModeInput::default())
                .unwrap()
                .available
        );
        fs::write(&sys.profiles, "tap-antigravity-extra (enforce)").unwrap();
        assert!(
            !sys.check(&link, &AutoModeInput::default())
                .unwrap()
                .available
        );
        let updated = d.path().join("v2/agy");
        executable(&updated, "#!/bin/sh\n");
        fs::remove_file(&link).unwrap();
        symlink(&updated, &link).unwrap();
        sys.check(&link, &input_with(None, &[], &[], true)).unwrap();
        assert_eq!(
            managed_path(&fs::read_to_string(&sys.rule).unwrap()),
            updated.canonicalize().unwrap().to_str()
        );
    }

    #[test]
    fn root_rejects_unsafe_program_name_permissions_and_world_writable_ancestors() {
        let (d, mut sys, program) = fixture();
        fs::write(&sys.restriction, "1\n").unwrap();

        // 1. 檔名不是 agy（例如 python3）拒絕寫規則。
        let python = d.path().join("bin/python3");
        executable(&python, "#!/bin/sh\n");
        let denied = sys
            .check(&python, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!denied.can_enable && !denied.available);
        assert_eq!(denied.reason, "unknown");
        assert!(!sys.rule.exists());

        // 2. 檔案群組可寫（0775）拒絕寫規則。
        fs::set_permissions(&program, fs::Permissions::from_mode(0o775)).unwrap();
        let writable_file = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!writable_file.can_enable && !writable_file.available);
        assert!(!sys.rule.exists());
        fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();

        // 3. 父目錄群組或其他人可寫（0777）拒絕寫規則。
        fs::set_permissions(program.parent().unwrap(), fs::Permissions::from_mode(0o777)).unwrap();
        let writable_dir = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!writable_dir.can_enable && !writable_dir.available);
        assert!(!sys.rule.exists());
        fs::set_permissions(program.parent().unwrap(), fs::Permissions::from_mode(0o755)).unwrap();

        // 4. 完整檢查至 `/` 時，位於 /tmp 下的暫存路徑因 /tmp 本身可寫而被拒絕。
        sys.safe_root_prefix = None;
        let under_tmp = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!under_tmp.can_enable && !under_tmp.available);
        assert!(!sys.rule.exists());
    }

    #[test]
    fn third_party_rules_are_respected_and_never_duplicated() {
        let (_d, sys, program) = fixture();
        fs::write(&sys.restriction, "1\n").unwrap();
        let real = program.canonicalize().unwrap();
        let real_str = real.to_str().unwrap();

        // (a) 手寫版 tap-antigravity（帶 local include、跟範本不同）但已載入：不誤判不可用、不覆蓋。
        fs::write(
            &sys.rule,
            format!(
                "abi <abi/4.0>,\ninclude <tunables/global>\nprofile tap-antigravity {real_str} flags=(unconfined){{\n  userns,\n  include if exists <local/tap-antigravity>\n}}\n"
            ),
        )
        .unwrap();
        fs::write(&sys.profiles, "tap-antigravity (unconfined)\n").unwrap();
        let handwritten = sys.check(&program, &AutoModeInput::default()).unwrap();
        assert!(handwritten.available);
        assert!(!handwritten.can_enable);
        assert_eq!(handwritten.reason, "none");

        // (a2) 手寫 tap-antigravity 雖已載入但附著的是別的路徑：不得誤判為覆蓋目前程序，亦不覆蓋檔案。
        fs::write(
            &sys.rule,
            "abi <abi/4.0>,\ninclude <tunables/global>\nprofile tap-antigravity /opt/other/agy flags=(unconfined){\n  userns,\n}\n",
        )
        .unwrap();
        let wrong_path = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!wrong_path.available && !wrong_path.can_enable);
        assert_eq!(wrong_path.reason, "unknown");
        assert!(wrong_path.message.contains("其他程序管理"));

        // (b) 其他檔 /etc/apparmor.d/agy 前面有無附著路徑的 profile，後面才附著同路徑：不可提早停止掃描。
        fs::remove_file(&sys.rule).unwrap();
        fs::write(&sys.profiles, "").unwrap();
        fs::write(
            sys.rules_dir.join("agy"),
            format!(
                "profile helper {{\n}}\nprofile /usr/bin/other {{\n}}\nprofile custom-agy {real_str} flags=(unconfined) {{\n  userns,\n}}\n"
            ),
        )
        .unwrap();
        let conflict = sys
            .check(&program, &input_with(None, &[], &[], true))
            .unwrap();
        assert!(!conflict.available && !conflict.can_enable);
        assert_eq!(conflict.reason, "unknown");
        assert!(conflict.message.contains("已有其他系统规则覆盖"));
        assert!(!sys.rule.exists());

        fs::write(&sys.profiles, "custom-agy (unconfined)\n").unwrap();
        let covered = sys.check(&program, &AutoModeInput::default()).unwrap();
        assert!(covered.available && !covered.can_enable);
        assert_eq!(covered.reason, "none");
    }

    #[test]
    fn real_agy_prompts_distinguish_sandbox_rollout_and_preserve_reported_mode() {
        let (d, sys, program) = fixture();
        let real = program.canonicalize().unwrap();
        let real_str = real.to_str().unwrap();
        let line_manual = json!({"product":"antigravity","cycle_mode":"manual"});

        // 1. 無限制環境下，真實「尚未開放」提示直接判為 account、不要求重開。
        let rollout_msg =
            b"Auto mode is not available: it needs the OS terminal sandbox and may not be rolled out to you yet";
        let res = sys
            .check(
                &program,
                &input_with(Some(&line_manual), rollout_msg, &[], false),
            )
            .unwrap();
        assert_eq!(res.reason, "account");
        assert!(!res.available && !res.can_enable && !res.restart_required);
        assert_eq!(res.mode.as_deref(), Some("manual"));

        // 2. 有限制、規則已載入、新會話套用 tap-antigravity 時遇到 rollout 提示：判為 account 且 restart_required=false（防無限重開）。
        fs::write(&sys.restriction, "1\n").unwrap();
        fs::write(&sys.rule, rule_for(real_str, RuleAbi::V4).unwrap()).unwrap();
        fs::write(&sys.profiles, "tap-antigravity (unconfined)\n").unwrap();
        let pid_dir = d.path().join("proc/4242/attr/apparmor");
        fs::create_dir_all(&pid_dir).unwrap();
        fs::write(pid_dir.join("current"), "tap-antigravity (unconfined)\n").unwrap();
        let post_rule = sys
            .check(
                &program,
                &AutoModeInput {
                    statusline: Some(&line_manual),
                    startup_output: rollout_msg,
                    session_pid: Some(4242),
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(post_rule.reason, "account");
        assert!(!post_rule.available && !post_rule.restart_required);

        // 3. 真實互動模式沙箱警告在規則已載入的舊會話上被正確辨識為需重連，且保留狀態列實際模式。
        let interactive_warn = b"warning: --mode auto is not available because the terminal sandbox is not available on this host; continuing in the default mode.\n";
        let line_auto =
            json!({"product":"antigravity","cycle_mode":"auto","sandbox":{"enabled":false}});
        let stale = sys
            .check(
                &program,
                &input_with(Some(&line_auto), interactive_warn, &[], false),
            )
            .unwrap();
        assert!(!stale.available && stale.restart_required);
        assert_eq!(stale.mode.as_deref(), Some("auto"));

        // 3b. 已證實程序套用 tap-antigravity 時，即使開頭有沙箱警告，也不設 restartRequired（防無限重開）。
        let applied_warn = sys
            .check(
                &program,
                &AutoModeInput {
                    statusline: Some(&line_manual),
                    startup_output: interactive_warn,
                    session_pid: Some(4242),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(!applied_warn.available && !applied_warn.restart_required);
        assert_eq!(applied_warn.reason, "unknown");

        // 4. 以 manual 啟動、沒有印警告的舊會話，靠 /proc/<pid>/attr/apparmor/current=unconfined 也能判出需重連。
        let old_pid_dir = d.path().join("proc/4141/attr/apparmor");
        fs::create_dir_all(&old_pid_dir).unwrap();
        fs::write(old_pid_dir.join("current"), "unconfined\n").unwrap();
        let silent_old = sys
            .check(
                &program,
                &AutoModeInput {
                    statusline: Some(&line_manual),
                    session_pid: Some(4141),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(!silent_old.available && silent_old.restart_required);
    }

    #[test]
    fn non_root_returns_manual_command_and_distinguishes_post_command_state() {
        let (d, mut sys, program) = fixture();
        sys.root = false;
        fs::write(&sys.restriction, "1").unwrap();
        let real = program.canonicalize().unwrap();
        let real_str = real.to_str().unwrap();

        // 1. 尚未寫規則檔：canEnable=true，POST 回傳含 abi/4.0 的 sudo 命令且不寫檔。
        let manual = sys
            .check(
                &program,
                &input_with(
                    None,
                    b"warning: --mode auto is not available because the terminal sandbox is not available on this host",
                    &[],
                    true,
                ),
            )
            .unwrap();
        assert_eq!(manual.reason, "system");
        assert!(manual.can_enable);
        let command = manual.command.unwrap();
        assert!(command.contains("sudo "));
        assert!(command.contains("apparmor_parser -r"));
        assert!(command.contains("abi <abi/4.0>,"));
        assert!(command.contains(real_str));
        assert!(!sys.rule.exists());

        // 2. 使用者跑完命令寫入規則檔，但非 root 讀不到 profiles：canEnable 變 false、restartRequired 變 true。
        fs::write(&sys.rule, rule_for(real_str, RuleAbi::V4).unwrap()).unwrap();
        sys.profiles = d.path().join("unreadable-profiles");
        let after_cmd = sys.check(&program, &AutoModeInput::default()).unwrap();
        assert!(!after_cmd.available);
        assert_eq!(after_cmd.reason, "system");
        assert!(!after_cmd.can_enable);
        assert!(after_cmd.restart_required);
        assert!(after_cmd.message.contains("重新连接"));

        // 3. 重連後新會話的 /proc/<pid>/attr/apparmor/current 已套用 tap-antigravity：直接確認可用。
        let pid_dir = d.path().join("proc/5151/attr/apparmor");
        fs::create_dir_all(&pid_dir).unwrap();
        fs::write(pid_dir.join("current"), "tap-antigravity (unconfined)\n").unwrap();
        let reconnected = sys
            .check(
                &program,
                &AutoModeInput {
                    session_pid: Some(5151),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(reconnected.available);
        assert_eq!(reconnected.reason, "none");

        for path in [
            "/bin/agy\nuserns,",
            "/bin/agy*",
            "/tmp/$HOME",
            "/tmp/agy'",
            "/bin/{x,y}",
            "relative",
        ] {
            assert!(rule_for(path, RuleAbi::V4).is_err());
            assert!(rule_for(path, RuleAbi::V5).is_err());
        }
    }

    #[test]
    fn rejection_and_cli_mode_are_independent_of_launch_intent() {
        let (_d, sys, program) = fixture();
        let line = json!({"product":"antigravity","cycle_mode":"manual"});
        let result = sys
            .check(
                &program,
                &input_with(Some(&line), b"Terminal sandbox unavailable", &[], false),
            )
            .unwrap();
        assert_eq!(result.reason, "unknown");
        assert_eq!(result.mode.as_deref(), Some("manual"));
        assert!(!result.available && !result.restart_required);

        fs::write(&sys.restriction, "1").unwrap();
        let active =
            json!({"product":"antigravity","cycle_mode":"auto","sandbox":{"enabled":false}});
        assert!(
            sys.check(&program, &input_with(Some(&active), &[], &[], false))
                .unwrap()
                .available
        );

        use crate::harness::Harness;
        let harness = super::super::Antigravity::new(program.parent().unwrap());
        assert_eq!(
            harness
                .defaults(&["--mode=auto".to_owned()])
                .unwrap()
                .permission_mode,
            None
        );
        assert_eq!(
            harness
                .defaults(&[
                    "--mode".to_owned(),
                    "manual".to_owned(),
                    "--mode".to_owned(),
                    "auto".to_owned()
                ])
                .unwrap()
                .permission_mode,
            None
        );
        assert_eq!(
            harness
                .defaults(&[
                    "--mode".to_owned(),
                    "auto".to_owned(),
                    "--mode".to_owned(),
                    "plan".to_owned()
                ])
                .unwrap()
                .permission_mode
                .as_deref(),
            Some("plan")
        );
    }

    #[test]
    fn failed_parser_preserves_previous_rule_and_missing_receipt_never_succeeds() {
        let (_d, sys, program) = fixture();
        fs::write(&sys.restriction, "1").unwrap();
        let old = rule_for("/old/agy", RuleAbi::V4).unwrap();
        fs::write(&sys.rule, &old).unwrap();
        executable(&sys.parser, "#!/bin/sh\necho 'parse error' >&2\nexit 1\n");
        assert!(sys
            .check(&program, &input_with(None, &[], &[], true))
            .is_err());
        assert_eq!(fs::read_to_string(&sys.rule).unwrap(), old);
        executable(&sys.parser, "#!/bin/sh\nexit 0\n");
        assert!(sys
            .check(&program, &input_with(None, &[], &[], true))
            .is_err());
    }

    #[tokio::test]
    async fn http_route_covers_non_root_command_root_install_relay_guard_and_unsupported_cli() {
        let (d, mut sys, program) = fixture();
        fs::write(&sys.restriction, "1\n").unwrap();
        let data = d.path().join("data");
        fs::create_dir_all(&data).unwrap();
        let state = crate::AppState::for_test(&data);
        state
            .store
            .set_setting(
                &crate::agents::setting_key("agy"),
                Some(program.to_str().unwrap()),
            )
            .unwrap();
        let token = state.store.create_token("Direct").unwrap()["token"]
            .as_str()
            .unwrap()
            .to_owned();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = crate::http::router(state.clone(), None);
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let client = reqwest::Client::new();
        let url = format!("http://{addr}/api/v1/agents/agy/auto-mode");
        let real = program.canonicalize().unwrap().to_str().unwrap().to_owned();
        let read_json = |res: reqwest::Response| async move {
            let status = res.status();
            let bytes = res.bytes().await.unwrap();
            (status, serde_json::from_slice::<Value>(&bytes).unwrap())
        };
        let post_json = |req: reqwest::RequestBuilder, body: Value| {
            req.header("content-type", "application/json")
                .body(body.to_string())
        };

        // 1. 非 root 情境：GET 顯示系統限制可開啟，POST enable 回傳含 sudo 的手動命令且不寫檔。
        sys.root = false;
        let _guard = override_system_for_test(sys.clone());
        let (status, get_non_root) =
            read_json(client.get(&url).bearer_auth(&token).send().await.unwrap()).await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(get_non_root["available"], false);
        assert_eq!(get_non_root["reason"], "system");
        assert_eq!(get_non_root["canEnable"], true);
        assert_eq!(get_non_root["command"], Value::Null);
        assert_eq!(get_non_root["executable"], real);

        let (status, body) = read_json(
            post_json(
                client.post(&url).bearer_auth(&token),
                json!({"confirmed": true, "action": "enable", "executable": real}),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(body["reason"], "system");
        assert_eq!(body["canEnable"], true);
        let cmd = body["command"].as_str().unwrap();
        assert!(cmd.contains("sudo install -m 0644 /dev/stdin /etc/apparmor.d/tap-antigravity"));
        assert!(cmd.contains("sudo /usr/sbin/apparmor_parser -r /etc/apparmor.d/tap-antigravity"));
        assert!(cmd.contains(&real));
        assert!(!sys.rule.exists());

        // 2. 經中轉標頭呼叫 POST 一律 403 拒絕。
        let relayed = post_json(
            client
                .post(&url)
                .bearer_auth(&token)
                .header(crate::memory_guard::api::RELAY_HEADER, "1"),
            json!({"confirmed": true, "action": "enable", "executable": real}),
        )
        .send()
        .await
        .unwrap();
        assert_eq!(relayed.status(), axum::http::StatusCode::FORBIDDEN);

        // 3. root 情境：POST enable 寫入並載入規則，回傳 restartRequired=true；隨後 GET 顯示可用。
        drop(_guard);
        sys.root = true;
        let _guard = override_system_for_test(sys.clone());
        let (status, enabled) = read_json(
            post_json(
                client.post(&url).bearer_auth(&token),
                json!({"confirmed": true, "action": "enable", "executable": real}),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(enabled["available"], false);
        assert_eq!(enabled["reason"], "none");
        assert_eq!(enabled["canEnable"], false);
        assert_eq!(enabled["restartRequired"], true);
        assert_eq!(enabled["command"], Value::Null);
        assert!(sys.rule.is_file());
        assert!(sys.loaded().unwrap());

        let (status, after) =
            read_json(client.get(&url).bearer_auth(&token).send().await.unwrap()).await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(after["available"], true);
        assert_eq!(after["reason"], "none");

        // 4. 其他未支援的 CLI（claude）回 400。
        let claude = client
            .get(format!("http://{addr}/api/v1/agents/claude/auto-mode"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(claude.status(), axum::http::StatusCode::BAD_REQUEST);

        server.abort();
    }
}
