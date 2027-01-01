//! 本機 CLI 多帳號管理（每帳號獨立設定檔目錄模式）。
//!
//! - 核心只透過 `harness::cli::ProfileAccounts` 介面管理設定檔目錄與登入／啟動參數，不照 CLI ID 分支；
//! - Tap-Code 絕不讀取、解密、保管或覆寫任何 OAuth 令牌檔；
//! - 舊版 `login.pack` 帳號不自動解密搬移，保留名稱與配置綁定並標記需重新登入或確認，清理時先寫零再刪。

pub mod http;
pub mod profiles;
pub mod vault;

use crate::{
    harness::cli::{self, ProfileAccounts},
    native::Native,
    storage::{AgentAccountRow, Store},
};
use serde::Serialize;
use std::{
    fmt,
    path::{Path, PathBuf},
    sync::Arc,
};
use vault::Vault;

const ACCOUNT_NAME_LIMIT: usize = 60;

/// 帳號操作錯誤；訊息固定為面向使用者的簡體中文，絕不夾帶任何憑據或登入檔原文。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AccountError {
    BadRequest(String),
    NotFound(String),
    Conflict(String),
    Internal(String),
}

impl AccountError {
    pub fn bad(message: impl Into<String>) -> Self {
        Self::BadRequest(message.into())
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::NotFound(message.into())
    }

    pub fn conflict(message: impl Into<String>) -> Self {
        Self::Conflict(message.into())
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self::Internal(message.into())
    }

    pub fn message(&self) -> &str {
        match self {
            Self::BadRequest(m) | Self::NotFound(m) | Self::Conflict(m) | Self::Internal(m) => m,
        }
    }
}

impl fmt::Display for AccountError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for AccountError {}

/// 給前端顯示的帳號摘要（絕不含登入包、令牌或明文身分）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountView {
    pub id: String,
    pub cli: String,
    pub name: String,
    /// `active` | `parked` | `logged_out` | `needs_login` | `needs_relogin` | `needs_confirm`
    pub status: String,
    pub active: bool,
    pub format_version: u32,
    /// `default` | `profile` | `legacy`
    pub storage_mode: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub needs_relogin: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub needs_confirm: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relogin_notice: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub login_args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub login_env: Option<std::collections::BTreeMap<String, String>>,
    pub created_at: u64,
    pub last_seen_at: u64,
    pub updated_at: u64,
}

impl AccountView {
    fn from_row(row: AgentAccountRow, active_id: Option<&str>) -> Self {
        let active = active_id == Some(row.id.as_str())
            && matches!(row.status.as_str(), "active" | "needs_confirm");
        let needs_relogin = row.status == "needs_relogin";
        let needs_confirm = row.status == "needs_confirm";
        let relogin_notice = if needs_relogin {
            Some(profiles::migration_relogin_account_notice(&row.name))
        } else if needs_confirm {
            Some(profiles::MIGRATION_CONFIRM_NOTICE.into())
        } else {
            None
        };
        Self {
            id: row.id,
            cli: row.cli,
            name: row.name,
            status: row.status,
            active,
            format_version: row.format_version,
            storage_mode: row.storage_mode,
            needs_relogin,
            needs_confirm,
            relogin_notice,
            login_args: None,
            login_env: None,
            created_at: row.created_at,
            last_seen_at: row.last_seen_at,
            updated_at: row.updated_at,
        }
    }
}

/// 供前端啟動終端進行官方登入的命令參數與環境變數（不含任何敏感憑據）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LoginLaunchView {
    pub args: Vec<String>,
    pub env: std::collections::BTreeMap<String, String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_dir: Option<String>,
}

/// `POST /api/v1/agents/{id}/accounts` 與 `POST /api/v1/agents/{id}/accounts/{account}/login` 回應內容。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateAccountResult {
    pub account: AccountView,
    pub login: LoginLaunchView,
}

/// 目前作用中設定檔目錄觀測到的非敏感狀態摘要。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SlotStatusView {
    pub logged_in: bool,
    pub captured: bool,
    pub needs_capture: bool,
    pub identity_known: bool,
    /// `matched` | `unregistered` | `empty`
    pub identity_status: String,
    pub backend: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// `GET /api/v1/agents/{id}/accounts` 的回應內容。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountsList {
    pub cli: String,
    pub supported: bool,
    /// `profile_dir`（每帳號獨立設定檔目錄，不讀寫令牌）
    pub mode: String,
    pub active_account_id: Option<String>,
    pub generation: u64,
    pub locked: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lock_reason: Option<String>,
    pub risk_acknowledged: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub has_legacy_files: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub migration_notice: Option<String>,
    pub slot: SlotStatusView,
    pub accounts: Vec<AccountView>,
}

/// `POST /api/v1/agents/{id}/accounts/capture` 的回應內容。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureResult {
    pub account: AccountView,
    pub active_account_id: String,
    pub generation: u64,
    pub created: bool,
}

/// `POST /api/v1/agents/{id}/accounts/{account}/switch` 的回應內容。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchResult {
    pub active_account_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub captured_account_id: Option<String>,
    pub generation: u64,
    pub accounts: Vec<AccountView>,
    #[serde(skip)]
    changed: bool,
    #[serde(skip)]
    list_unavailable: bool,
}

/// 獨立設定檔目錄多帳號管理器。
pub struct Accounts {
    store: Arc<Store>,
    native: Arc<Native>,
    vault: Vault,
    switches: http::Switches,
}

/// 伺服器 SQLite `settings` 表中記錄各 CLI 帳號風險提示已確認的鍵名（沿用 `agent.{id}.*` 命名慣例）。
pub fn account_risk_ack_key(cli: &str) -> String {
    format!("agent.{cli}.account_risk_ack")
}

/// 伺服器 SQLite `settings` 表中記錄各 CLI 升級遷移時無標記舊會話所歸屬世代的鍵名。
pub fn account_unmarked_generation_key(cli: &str) -> String {
    format!("agent.{cli}.account_unmarked_generation")
}

/// 查詢指定 CLI 無 `account_generation` 標記之升級前舊會話應歸屬的世代（全新安裝或未切換過時為 0）。
pub fn unmarked_generation(store: &Store, cli_id: &str) -> u64 {
    store
        .setting(&account_unmarked_generation_key(cli_id))
        .ok()
        .flatten()
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .unwrap_or(0)
}

/// 目前執行平台已支援獨立設定檔目錄多帳號的 CLI 清單（供 `capabilities.agentAccountProfiles` 使用）。
pub fn supported_clis() -> Vec<&'static str> {
    cli::CLIS
        .iter()
        .filter(|item| item.profile_accounts().is_some())
        .map(|item| item.id())
        .collect()
}

pub(crate) fn ensure_account_supported(
    cli_id: &str,
) -> Result<(&'static dyn cli::Cli, &'static dyn ProfileAccounts), AccountError> {
    let Some(cli) = cli::of(cli_id) else {
        return Err(AccountError::bad("不支持此 CLI"));
    };
    let Some(backend) = cli.profile_accounts() else {
        return Err(AccountError::bad("尚未支持该 CLI 的多账号管理"));
    };
    Ok((cli, backend))
}

fn validate_account_name(raw: &str) -> Result<String, AccountError> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.chars().count() > ACCOUNT_NAME_LIMIT
        || trimmed.contains(['\n', '\r', '\0'])
    {
        return Err(AccountError::bad(format!(
            "请输入 1–{ACCOUNT_NAME_LIMIT} 字的账号名称，不能包含换行"
        )));
    }
    Ok(trimmed.to_string())
}

impl Accounts {
    /// 建立管理器並於啟動時執行舊版帳號遷移與目前作用中設定檔目錄同步。
    pub fn open(data_dir: PathBuf, store: Arc<Store>, native: Arc<Native>) -> Self {
        let vault = Vault::new(&data_dir);
        let manager = Self {
            store,
            native,
            vault,
            switches: http::Switches::default(),
        };
        manager.migrate_profile_clis();
        manager
    }

    /// 檢查某帳號 ID 是否存在於指定 CLI 下（供配置綁定 `accountId` 驗證使用）。
    pub fn exists(&self, cli_id: &str, account_id: &str) -> Result<bool, AccountError> {
        self.store
            .agent_account(cli_id, account_id)
            .map(|row| row.is_some())
            .map_err(|_| AccountError::internal("读取账号信息失败"))
    }

    /// 列出指定 CLI 的帳號清單與目前設定檔目錄狀態。
    pub fn list(&self, cli_id: &str) -> Result<AccountsList, AccountError> {
        let (_cli, backend) = ensure_account_supported(cli_id)?;
        self.list_profile_accounts(cli_id, backend)
    }

    /// 查詢指定 CLI 的帳號風險提示是否已於伺服器設定中確認。
    pub fn risk_acknowledged(&self, cli_id: &str) -> bool {
        let raw = self
            .store
            .setting(&account_risk_ack_key(cli_id))
            .ok()
            .flatten();
        matches!(raw.as_deref().map(str::trim), Some("true") | Some("1"))
    }

    /// 將指定 CLI 的帳號風險確認寫入伺服器設定（SQLite `settings` 表），供跨裝置持久化。
    pub fn acknowledge_risk(&self, cli_id: &str) -> Result<bool, AccountError> {
        let _ = ensure_account_supported(cli_id)?;
        self.store
            .set_setting(&account_risk_ack_key(cli_id), Some("true"))
            .map_err(|_| AccountError::internal("保存风险确认状态失败"))?;
        Ok(true)
    }

    /// 收錄預設原生目錄（如 `~/.gemini`）中的登入為預設帳號（僅做存在性檢查，絕不讀令牌內容）。
    pub fn capture_current(
        &self,
        cli_id: &str,
        raw_name: &str,
    ) -> Result<CaptureResult, AccountError> {
        let (_cli, backend) = ensure_account_supported(cli_id)?;
        self.capture_default_profile_account(cli_id, raw_name, backend)
    }

    /// 更改帳號顯示名稱（只動資料庫與記憶體中的顯示名稱，不動原生設定或令牌檔）。
    pub fn rename(
        &self,
        cli_id: &str,
        account_id: &str,
        raw_name: &str,
    ) -> Result<AccountView, AccountError> {
        let (_cli, backend) = ensure_account_supported(cli_id)?;
        let name = validate_account_name(raw_name)?;
        let changed = self
            .store
            .update_agent_account_name(cli_id, account_id, &name)
            .map_err(|_| AccountError::internal("更改账号名称失败"))?;
        if !changed {
            return Err(AccountError::not_found("未找到该账号"));
        }
        self.sync_active_profile_locked(cli_id);
        let row = self
            .store
            .agent_account(cli_id, account_id)
            .map_err(|_| AccountError::internal("读取账号信息失败"))?
            .ok_or_else(|| AccountError::not_found("未找到该账号"))?;
        let active_id = self
            .store
            .agent_account_slot(cli_id)
            .ok()
            .flatten()
            .and_then(|s| s.active_account_id);
        Ok(self.profile_account_view(cli_id, backend, row, active_id.as_deref()))
    }

    /// 刪除指定帳號；檢查作用中槽位與是否仍有運行中會話使用其設定檔目錄。
    pub fn delete_checking_live(
        &self,
        cli_id: &str,
        account_id: &str,
        is_profile_in_use: impl Fn(&Path) -> bool,
    ) -> Result<(), AccountError> {
        let (_cli, backend) = ensure_account_supported(cli_id)?;
        self.delete_profile_account(cli_id, account_id, backend, is_profile_in_use)
    }

    /// 刪除指定帳號（供無運行會話情境與測試使用）。
    pub fn delete(&self, cli_id: &str, account_id: &str) -> Result<(), AccountError> {
        self.delete_checking_live(cli_id, account_id, |_| false)
    }

    /// 切換作用中帳號（只改設定檔目錄與世代，不讀寫任何令牌檔）。
    pub fn switch(&self, cli_id: &str, target_id: &str) -> Result<SwitchResult, AccountError> {
        let (_cli, backend) = ensure_account_supported(cli_id)?;
        self.switch_profile_account(cli_id, target_id, backend)
    }
}

#[cfg(test)]
mod tests {
    #[cfg(target_os = "linux")]
    mod linux {
        use super::super::*;
        use crate::storage::{now, AgentAccountJournalRow, AgentAccountSlotRow};
        use std::{
            fs,
            os::unix::fs::{MetadataExt, PermissionsExt},
        };

        struct Fixture {
            data: tempfile::TempDir,
            home: tempfile::TempDir,
            store: Arc<Store>,
            native: Arc<Native>,
            accounts: Accounts,
        }

        impl Fixture {
            fn new() -> Self {
                let data = tempfile::tempdir().unwrap();
                let home = tempfile::tempdir().unwrap();
                let store = Arc::new(Store::open(data.path()).unwrap());
                let native = Arc::new(
                    Native::new(home.path().join(".claude"), home.path().join(".codex"))
                        .with_agy_dir(home.path().join(".gemini/antigravity-cli"))
                        .with_accounts_root(data.path().join("accounts"))
                        .with_search(Some(home.path().to_path_buf()), None)
                        .with_xdg_config_home(Some(home.path().join(".config"))),
                );
                let accounts = Accounts::open(
                    data.path().to_path_buf(),
                    Arc::clone(&store),
                    Arc::clone(&native),
                );
                Self {
                    data,
                    home,
                    store,
                    native,
                    accounts,
                }
            }

            fn reopen(&mut self) {
                self.store = Arc::new(Store::open(self.data.path()).unwrap());
                self.accounts = Accounts::open(
                    self.data.path().to_path_buf(),
                    Arc::clone(&self.store),
                    Arc::clone(&self.native),
                );
            }

            fn default_token_path(&self) -> PathBuf {
                self.native.agy_dir.join("antigravity-oauth-token")
            }

            fn profile_dir(&self, account_id: &str) -> PathBuf {
                self.native.profile_dir_for("agy", account_id).unwrap()
            }

            fn profile_token_path(&self, account_id: &str) -> PathBuf {
                self.profile_dir(account_id)
                    .join("antigravity-cli/antigravity-oauth-token")
            }

            fn scope_path(&self) -> PathBuf {
                self.home
                    .path()
                    .join(".config/antigravity/credential-user-scope")
            }

            fn write_opaque_token(path: &Path, body: &[u8]) {
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(path, body).unwrap();
            }
        }

        #[test]
        fn create_profile_account_prepares_symlinks_and_returns_login_launch() {
            let fx = Fixture::new();
            let default_gemini = fx.home.path().join(".gemini");
            fs::create_dir_all(default_gemini.join("skills/demo")).unwrap();
            fs::create_dir_all(default_gemini.join("config/skills")).unwrap();
            fs::create_dir_all(default_gemini.join("antigravity-cli/brain/conv-1")).unwrap();
            fs::create_dir_all(default_gemini.join("antigravity-cli/conversations")).unwrap();
            fs::write(default_gemini.join("AGENTS.md"), "# shared agents").unwrap();
            fs::write(default_gemini.join("GEMINI.md"), "# shared gemini").unwrap();
            fs::write(default_gemini.join("config/mcp_config.json"), "{}").unwrap();
            fs::write(
                default_gemini.join("antigravity-cli/settings.json"),
                r#"{"theme":"dark","customField":"preserved"}"#,
            )
            .unwrap();

            let created = fx
                .accounts
                .create_profile_account("agy", "工作账号")
                .unwrap();
            assert_eq!(created.account.name, "工作账号");
            assert_eq!(created.account.status, "needs_login");
            assert_eq!(created.account.storage_mode, "profile");
            assert!(!created.account.needs_relogin);

            let profile = fx.profile_dir(&created.account.id);
            assert_eq!(
                created.login.args,
                vec![
                    "acp".to_string(),
                    "--gemini-dir".to_string(),
                    profile.to_string_lossy().into_owned(),
                    "--login".to_string(),
                ]
            );
            assert_eq!(
                created
                    .login
                    .env
                    .get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE")
                    .map(String::as_str),
                Some("1")
            );
            for rel in [
                "AGENTS.md",
                "GEMINI.md",
                "skills",
                "config/skills",
                "config/mcp_config.json",
                "antigravity-cli/brain",
                "antigravity-cli/conversations",
            ] {
                let meta = fs::symlink_metadata(profile.join(rel)).unwrap();
                assert!(meta.file_type().is_symlink(), "{rel} 必須為符號連結");
            }
            let settings_path = profile.join("antigravity-cli/settings.json");
            assert!(!fs::symlink_metadata(&settings_path)
                .unwrap()
                .file_type()
                .is_symlink());
            assert_eq!(
                fs::read_to_string(&settings_path).unwrap(),
                r#"{"theme":"dark","customField":"preserved"}"#
            );

            // 未登入前不允許切換。
            let err = fx.accounts.switch("agy", &created.account.id).unwrap_err();
            assert!(matches!(err, AccountError::Conflict(_)));

            // 模擬官方 agy 登入寫出非空令牌檔後，list 僅以 stat 識別為已登入（parked）。
            Fixture::write_opaque_token(&fx.profile_token_path(&created.account.id), b"opaque");
            let listed = fx.accounts.list("agy").unwrap();
            assert_eq!(listed.mode, "profile_dir");
            assert!(!listed.has_legacy_files);
            let item = listed
                .accounts
                .iter()
                .find(|a| a.id == created.account.id)
                .unwrap();
            assert_eq!(item.status, "parked");
        }

        #[test]
        fn capture_default_and_switch_never_read_or_write_tokens() {
            let fx = Fixture::new();
            let default_tok = fx.default_token_path();
            Fixture::write_opaque_token(&default_tok, b"SYNTH_DEFAULT_OPAQUE");
            let default_meta_before = fs::metadata(&default_tok).unwrap();
            // 故意設為 0000（不可讀寫）：驗證整個收錄、列表與切換流程只做 stat，絕不開檔讀寫令牌。
            fs::set_permissions(&default_tok, fs::Permissions::from_mode(0o000)).unwrap();

            let captured = fx.accounts.capture_current("agy", "个人主号").unwrap();
            assert!(captured.created);
            assert_eq!(captured.account.storage_mode, "default");
            assert_eq!(captured.account.status, "active");
            assert_eq!(fx.native.active_profile_dir("agy"), None);
            assert_eq!(
                fx.native.active_profile_label("agy").as_deref(),
                Some("个人主号")
            );

            let work = fx
                .accounts
                .create_profile_account("agy", "工作账号")
                .unwrap();
            let work_tok = fx.profile_token_path(&work.account.id);
            Fixture::write_opaque_token(&work_tok, b"SYNTH_WORK_OPAQUE");
            let work_meta_before = fs::metadata(&work_tok).unwrap();
            fs::set_permissions(&work_tok, fs::Permissions::from_mode(0o000)).unwrap();

            fs::create_dir_all(fx.scope_path().parent().unwrap()).unwrap();
            fs::write(fx.scope_path(), b"cached-scope").unwrap();

            let switched = fx.accounts.switch("agy", &work.account.id).unwrap();
            assert!(switched.changed);
            assert_eq!(switched.active_account_id, work.account.id);
            assert_eq!(switched.generation, 1);
            assert_eq!(
                fx.native.active_profile_dir("agy"),
                Some(fx.profile_dir(&work.account.id))
            );
            assert_eq!(
                fx.native.active_profile_label("agy").as_deref(),
                Some("工作账号")
            );
            assert!(
                !fx.scope_path().exists(),
                "切換帳號應清除共用的 credential-user-scope 快取"
            );

            let back = fx.accounts.switch("agy", &captured.account.id).unwrap();
            assert!(back.changed);
            assert_eq!(back.generation, 2);
            assert_eq!(fx.native.active_profile_dir("agy"), None);
            assert_eq!(
                fx.native.active_profile_label("agy").as_deref(),
                Some("个人主号")
            );

            fs::set_permissions(&default_tok, fs::Permissions::from_mode(0o600)).unwrap();
            fs::set_permissions(&work_tok, fs::Permissions::from_mode(0o600)).unwrap();
            assert_eq!(
                default_meta_before.ino(),
                fs::metadata(&default_tok).unwrap().ino()
            );
            assert_eq!(
                work_meta_before.ino(),
                fs::metadata(&work_tok).unwrap().ino()
            );
            assert_eq!(fs::read(&default_tok).unwrap(), b"SYNTH_DEFAULT_OPAQUE");
            assert_eq!(fs::read(&work_tok).unwrap(), b"SYNTH_WORK_OPAQUE");
        }

        #[test]
        fn legacy_migration_preserves_pending_journal_and_keeps_recovery_until_cleanup() {
            let mut fx = Fixture::new();
            Fixture::write_opaque_token(&fx.default_token_path(), b"SYNTH_NATIVE_ACTIVE");

            let ts = now();
            let active_legacy = AgentAccountRow {
                id: "acct-legacy-active".into(),
                cli: "agy".into(),
                name: "原当前账号".into(),
                identity_key: Some("legacy-ik-a".into()),
                format_version: 1,
                status: "active".into(),
                storage_mode: "legacy".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            };
            let parked_legacy = AgentAccountRow {
                id: "acct-legacy-parked".into(),
                cli: "agy".into(),
                name: "原停放账号".into(),
                identity_key: Some("legacy-ik-b".into()),
                format_version: 1,
                status: "parked".into(),
                storage_mode: "legacy".into(),
                created_at: ts,
                last_seen_at: ts,
                updated_at: ts,
            };
            fx.store.insert_agent_account(&active_legacy).unwrap();
            fx.store.insert_agent_account(&parked_legacy).unwrap();
            fx.store
                .upsert_agent_account_slot(&AgentAccountSlotRow {
                    cli: "agy".into(),
                    active_account_id: Some(active_legacy.id.clone()),
                    generation: 3,
                    last_fingerprint: Some("old-fp".into()),
                    updated_at: ts,
                })
                .unwrap();
            // 放入一筆未完成的舊版切換交易日誌：遷移絕不可靜默丟棄，預設帳號應標為 needs_confirm。
            fx.store
                .upsert_agent_account_journal(&AgentAccountJournalRow {
                    id: "tx-pending".into(),
                    cli: "agy".into(),
                    slot_key: "slot-key".into(),
                    stage: "writing_live".into(),
                    from_account_id: Some(active_legacy.id.clone()),
                    to_account_id: parked_legacy.id.clone(),
                    expected_from_fp: None,
                    expected_to_fp: "fp-target".into(),
                    from_identity_key: None,
                    to_identity_key: None,
                    backup_id: None,
                    scope_backup_id: None,
                    logged_out_account_id: None,
                    from_is_new: false,
                    note: Some("未完成的切换".into()),
                    created_at: ts,
                    updated_at: ts,
                })
                .unwrap();

            let accounts_root = fx.data.path().join("accounts");
            let pack_path = accounts_root.join("agy/acct-legacy-parked/login.pack");
            let backup_dir = accounts_root.join("agy/acct-legacy-parked/backup");
            let recovery_dir = accounts_root.join(".recovery/agy");
            fs::create_dir_all(&backup_dir).unwrap();
            fs::create_dir_all(&recovery_dir).unwrap();
            fs::write(&pack_path, b"NOT_A_VALID_CIPHERTEXT_MUST_NOT_DECRYPT").unwrap();
            fs::write(backup_dir.join("old.pack"), b"OLD_BACKUP").unwrap();
            fs::write(recovery_dir.join("tx.bak"), b"OLD_RECOVERY").unwrap();

            fx.reopen();
            let listed = fx.accounts.list("agy").unwrap();
            assert_eq!(listed.mode, "profile_dir");
            assert!(listed.has_legacy_files);
            assert_eq!(
                listed.migration_notice.as_deref(),
                Some(profiles::MIGRATION_CONFIRM_NOTICE)
            );

            let a = listed
                .accounts
                .iter()
                .find(|x| x.id == active_legacy.id)
                .unwrap();
            assert_eq!(a.storage_mode, "default");
            assert_eq!(a.status, "needs_confirm");
            assert!(a.needs_confirm);

            let b = listed
                .accounts
                .iter()
                .find(|x| x.id == parked_legacy.id)
                .unwrap();
            assert_eq!(b.storage_mode, "legacy");
            assert_eq!(b.status, "needs_relogin");
            assert!(b.needs_relogin);
            assert_eq!(
                b.relogin_notice.as_deref(),
                Some("多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「原停放账号」")
            );
            // 遷移時記下舊版當時的世代（3）作為無標記舊會話的歸屬世代。
            assert_eq!(unmarked_generation(&fx.store, "agy"), 3);

            // 重登 B 後：只刪 B 的 login.pack 與 backup/，但保留 .recovery/agy/ 與未完成交易日誌直到使用者按下清理。
            let login_info = fx.accounts.prepare_login("agy", &parked_legacy.id).unwrap();
            assert!(login_info.login.args.contains(&"--gemini-dir".to_string()));
            Fixture::write_opaque_token(
                &fx.profile_token_path(&parked_legacy.id),
                b"SYNTH_RELOGGED_B",
            );

            let after_relogin = fx.accounts.list("agy").unwrap();
            let b2 = after_relogin
                .accounts
                .iter()
                .find(|x| x.id == parked_legacy.id)
                .unwrap();
            assert_eq!(b2.storage_mode, "profile");
            assert_eq!(b2.status, "parked");
            assert!(!pack_path.exists());
            assert!(!backup_dir.exists());
            assert!(
                recovery_dir.join("tx.bak").exists(),
                ".recovery/agy/ 須保留至使用者確認清理"
            );
            assert!(after_relogin.has_legacy_files);

            // 使用者明確確認清理：刪除 .recovery/agy/ 與舊交易日誌，預設帳號恢復 active。
            let cleaned = fx.accounts.cleanup_legacy("agy").unwrap();
            assert!(!cleaned.has_legacy_files);
            assert!(cleaned.migration_notice.is_none());
            assert!(!recovery_dir.exists());
            let a2 = cleaned
                .accounts
                .iter()
                .find(|x| x.id == active_legacy.id)
                .unwrap();
            assert_eq!(a2.status, "active");
            assert!(!a2.needs_confirm);
        }

        #[test]
        fn delete_blocks_active_regardless_of_status_and_blocks_in_use_profile() {
            let fx = Fixture::new();
            let shared_brain = fx.native.agy_dir.join("brain/conv-keep");
            fs::create_dir_all(&shared_brain).unwrap();
            fs::write(shared_brain.join("transcript.jsonl"), "{}\n").unwrap();

            Fixture::write_opaque_token(&fx.default_token_path(), b"DEFAULT");
            let def = fx.accounts.capture_current("agy", "默认").unwrap();
            let extra = fx.accounts.create_profile_account("agy", "临时").unwrap();
            Fixture::write_opaque_token(&fx.profile_token_path(&extra.account.id), b"EXTRA");

            fx.accounts.switch("agy", &extra.account.id).unwrap();
            // 即使作用中帳號的令牌已被移除（狀態變為 logged_out），仍禁止刪除作用中帳號。
            fs::remove_file(fx.profile_token_path(&extra.account.id)).unwrap();
            let err = fx.accounts.delete("agy", &extra.account.id).unwrap_err();
            assert!(matches!(err, AccountError::Conflict(_)), "{err:?}");

            // 切回預設後，若仍有運行中會話使用 extra 的設定檔目錄，同樣禁止刪除。
            fx.accounts.switch("agy", &def.account.id).unwrap();
            let extra_dir = fx.profile_dir(&extra.account.id);
            let err = fx
                .accounts
                .delete_checking_live("agy", &extra.account.id, |dir| dir == extra_dir)
                .unwrap_err();
            assert!(err.to_string().contains("仍有会话正在使用"), "{err}");

            // 沒有會話佔用時可正常刪除，且共用 brain/ 內容完好無損。
            fx.accounts
                .delete_checking_live("agy", &extra.account.id, |_| false)
                .unwrap();
            assert!(!extra_dir.exists());
            assert!(shared_brain.join("transcript.jsonl").is_file());
        }

        #[test]
        fn backup_only_legacy_files_uses_precise_notice() {
            let fx = Fixture::new();
            let rec = fx.data.path().join("accounts/.recovery/agy/old.bak");
            fs::create_dir_all(rec.parent().unwrap()).unwrap();
            fs::write(&rec, b"old").unwrap();

            let listed = fx.accounts.list("agy").unwrap();
            assert!(listed.has_legacy_files);
            assert_eq!(
                listed.migration_notice.as_deref(),
                Some(profiles::MIGRATION_BACKUP_ONLY_NOTICE)
            );
        }

        #[test]
        fn rename_validates_name_and_updates_active_label() {
            let fx = Fixture::new();
            Fixture::write_opaque_token(&fx.default_token_path(), b"DEFAULT");
            let def = fx.accounts.capture_current("agy", "旧名").unwrap();
            assert!(matches!(
                fx.accounts.rename("agy", &def.account.id, "  "),
                Err(AccountError::BadRequest(_))
            ));
            assert!(matches!(
                fx.accounts.rename("agy", &def.account.id, "a\nb"),
                Err(AccountError::BadRequest(_))
            ));
            let renamed = fx
                .accounts
                .rename("agy", &def.account.id, "新名字")
                .unwrap();
            assert_eq!(renamed.name, "新名字");
            assert_eq!(
                fx.native.active_profile_label("agy").as_deref(),
                Some("新名字")
            );
        }

        #[test]
        fn risk_acknowledgement_persists_in_server_settings() {
            let fx = Fixture::new();
            let before = fx.accounts.list("agy").unwrap();
            assert!(!before.risk_acknowledged);
            assert!(!fx.accounts.risk_acknowledged("agy"));
            assert!(!fx.accounts.risk_acknowledged("claude"));

            assert!(fx.accounts.acknowledge_risk("agy").unwrap());
            assert!(fx.accounts.risk_acknowledged("agy"));
            assert!(fx.accounts.list("agy").unwrap().risk_acknowledged);
            assert!(!fx.accounts.risk_acknowledged("claude"));

            let reopened = Accounts::open(
                fx.data.path().to_path_buf(),
                Arc::clone(&fx.store),
                Arc::clone(&fx.native),
            );
            assert!(reopened.risk_acknowledged("agy"));
            assert!(reopened.list("agy").unwrap().risk_acknowledged);
        }

        #[test]
        fn legacy_migration_records_unmarked_generation_and_names_relogin_accounts() {
            let mut fx = Fixture::new();
            Fixture::write_opaque_token(&fx.default_token_path(), b"SYNTH_ACTIVE");

            let ts = now();
            for (id, name, status) in [
                ("acct-a", "主用账号", "active"),
                ("acct-b", "备用一号", "parked"),
                ("acct-c", "备用二号", "parked"),
            ] {
                fx.store
                    .insert_agent_account(&AgentAccountRow {
                        id: id.into(),
                        cli: "agy".into(),
                        name: name.into(),
                        identity_key: None,
                        format_version: 1,
                        status: status.into(),
                        storage_mode: "legacy".into(),
                        created_at: ts,
                        last_seen_at: ts,
                        updated_at: ts,
                    })
                    .unwrap();
            }
            fx.store
                .upsert_agent_account_slot(&AgentAccountSlotRow {
                    cli: "agy".into(),
                    active_account_id: Some("acct-a".into()),
                    generation: 4,
                    last_fingerprint: None,
                    updated_at: ts,
                })
                .unwrap();

            fx.reopen();
            assert_eq!(unmarked_generation(&fx.store, "agy"), 4);

            let listed = fx.accounts.list("agy").unwrap();
            assert_eq!(
                listed.migration_notice.as_deref(),
                Some(
                    "多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「备用一号」、「备用二号」"
                )
            );
            assert!(!listed
                .migration_notice
                .as_deref()
                .unwrap()
                .contains("此账号"));

            // 未重新登入直接切換應報出具體帳號名稱。
            let err = fx.accounts.switch("agy", "acct-b").unwrap_err();
            assert!(err.to_string().contains("「备用一号」"), "{err}");
            assert!(!err.to_string().contains("此账号"), "{err}");

            // 重登备用一号後，頂部遷移提示只剩「备用二号」；切換帳號並重開後 unmarked_generation 仍保持 4。
            let _ = fx.accounts.prepare_login("agy", "acct-b").unwrap();
            Fixture::write_opaque_token(&fx.profile_token_path("acct-b"), b"SYNTH_B");
            let listed_after_one = fx.accounts.list("agy").unwrap();
            assert_eq!(
                listed_after_one.migration_notice.as_deref(),
                Some("多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「备用二号」")
            );

            let switched = fx.accounts.switch("agy", "acct-b").unwrap();
            assert_eq!(switched.generation, 5);
            fx.reopen();
            assert_eq!(unmarked_generation(&fx.store, "agy"), 4);
        }

        #[test]
        fn upgrade_from_490_after_switching_to_relogged_profile_sets_unmarked_generation_to_zero() {
            // 模擬舊版已完成帳號目錄遷移（尚未寫入 unmarked_generation 設定鍵），
            // 使用者重新登入舊備用帳號 B（storage_mode 改為 profile，format_version 仍為 1）
            // 並切換到 B（世代 2 -> 3）之後，才升級到支援 unmarked_generation 的版本。
            let mut fx = Fixture::new();
            Fixture::write_opaque_token(&fx.default_token_path(), b"SYNTH_A");
            Fixture::write_opaque_token(&fx.profile_token_path("acct-b"), b"SYNTH_B");

            let ts = now();
            fx.store
                .insert_agent_account(&AgentAccountRow {
                    id: "acct-a".into(),
                    cli: "agy".into(),
                    name: "账号 A".into(),
                    identity_key: None,
                    format_version: 1,
                    status: "parked".into(),
                    storage_mode: "default".into(),
                    created_at: ts,
                    last_seen_at: ts,
                    updated_at: ts,
                })
                .unwrap();
            fx.store
                .insert_agent_account(&AgentAccountRow {
                    id: "acct-b".into(),
                    cli: "agy".into(),
                    name: "账号 B".into(),
                    identity_key: None,
                    format_version: 1,
                    status: "active".into(),
                    storage_mode: "profile".into(),
                    created_at: ts,
                    last_seen_at: ts,
                    updated_at: ts,
                })
                .unwrap();
            fx.store
                .upsert_agent_account_slot(&AgentAccountSlotRow {
                    cli: "agy".into(),
                    active_account_id: Some("acct-b".into()),
                    generation: 3,
                    last_fingerprint: None,
                    updated_at: ts,
                })
                .unwrap();

            fx.reopen();
            assert_eq!(unmarked_generation(&fx.store, "agy"), 0);
            assert_ne!(
                unmarked_generation(&fx.store, "agy"),
                3,
                "在 490 上已切換至 profile 帳號後升級，無標記世代不得等於目前世代"
            );
        }

        #[test]
        fn upgrade_from_490_without_switching_preserves_current_unmarked_generation() {
            // 模擬舊版已完成帳號目錄遷移（A 已轉為 default、format_version 1），
            // 但尚未切換到其他帳號（即使備用帳號 B 已重新登入停放），之後升級到支援 unmarked_generation 的版本。
            let mut fx = Fixture::new();
            Fixture::write_opaque_token(&fx.default_token_path(), b"SYNTH_A");
            Fixture::write_opaque_token(&fx.profile_token_path("acct-b"), b"SYNTH_B");

            let ts = now();
            fx.store
                .insert_agent_account(&AgentAccountRow {
                    id: "acct-a".into(),
                    cli: "agy".into(),
                    name: "账号 A".into(),
                    identity_key: None,
                    format_version: 1,
                    status: "active".into(),
                    storage_mode: "default".into(),
                    created_at: ts,
                    last_seen_at: ts,
                    updated_at: ts,
                })
                .unwrap();
            fx.store
                .insert_agent_account(&AgentAccountRow {
                    id: "acct-b".into(),
                    cli: "agy".into(),
                    name: "账号 B".into(),
                    identity_key: None,
                    format_version: 1,
                    status: "parked".into(),
                    storage_mode: "profile".into(),
                    created_at: ts,
                    last_seen_at: ts,
                    updated_at: ts,
                })
                .unwrap();
            fx.store
                .upsert_agent_account_slot(&AgentAccountSlotRow {
                    cli: "agy".into(),
                    active_account_id: Some("acct-a".into()),
                    generation: 2,
                    last_fingerprint: None,
                    updated_at: ts,
                })
                .unwrap();

            fx.reopen();
            assert_eq!(unmarked_generation(&fx.store, "agy"), 2);
        }
    }

    #[cfg(any(target_os = "linux", target_os = "macos", windows))]
    #[test]
    fn cross_platform_agy_profile_create_switch_and_delete_preserves_shared_conversations() {
        use super::*;
        let data = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(data.path()).unwrap());
        let native = Arc::new(
            Native::new(home.path().join(".claude"), home.path().join(".codex"))
                .with_agy_dir(home.path().join(".gemini").join("antigravity-cli"))
                .with_accounts_root(data.path().join("accounts"))
                .with_search(Some(home.path().to_path_buf()), None)
                .with_xdg_config_home(Some(home.path().join(".config"))),
        );
        let accounts = Accounts::open(
            data.path().to_path_buf(),
            Arc::clone(&store),
            Arc::clone(&native),
        );

        assert_eq!(super::supported_clis(), vec!["agy"]);

        // 預設目錄寫入不透明令牌與共用對話紀錄檔。
        let shared_conv = native.agy_dir.join("conversations").join("conv-1.pb");
        std::fs::create_dir_all(shared_conv.parent().unwrap()).unwrap();
        std::fs::write(&shared_conv, b"shared-history").unwrap();
        std::fs::write(
            native.agy_dir.join("antigravity-oauth-token"),
            b"DEFAULT_TOKEN",
        )
        .unwrap();

        let captured = accounts.capture_current("agy", "默认账号").unwrap();
        let default_id = captured.account.id;

        let created = accounts.create_profile_account("agy", "备用账号").unwrap();
        let alt_id = created.account.id;
        let alt_profile = data
            .path()
            .join("accounts")
            .join("agy")
            .join(&alt_id)
            .join("profile");
        assert_eq!(
            std::fs::read(
                alt_profile
                    .join("antigravity-cli")
                    .join("conversations")
                    .join("conv-1.pb")
            )
            .unwrap(),
            b"shared-history"
        );
        std::fs::write(
            alt_profile
                .join("antigravity-cli")
                .join("antigravity-oauth-token"),
            b"ALT_TOKEN",
        )
        .unwrap();

        // 切換至備用帳號，再切回預設帳號並刪除備用帳號：共用對話不得被刪除。
        let switched = accounts.switch("agy", &alt_id).unwrap();
        assert_eq!(switched.active_account_id, alt_id);
        assert_eq!(
            native.active_profile_dir("agy").as_deref(),
            Some(alt_profile.as_path())
        );

        let back = accounts.switch("agy", &default_id).unwrap();
        assert_eq!(back.active_account_id, default_id);
        assert!(native.active_profile_dir("agy").is_none());

        accounts.delete("agy", &alt_id).unwrap();
        assert!(!alt_profile.exists());
        assert_eq!(std::fs::read(&shared_conv).unwrap(), b"shared-history");
    }
}
