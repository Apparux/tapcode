//! 每帳號獨立設定檔目錄模式（不讀取、不解密、不保管、不寫入任何 OAuth 令牌）。
//!
//! 透過 `harness::cli::ProfileAccounts` 介面運作，核心不照 CLI ID 分支：
//! - 每個新增帳號配置 `<data_dir>/accounts/<cli>/<id>/profile` 作為獨立設定檔目錄；
//! - 預設帳號（`storage_mode = "default"`）沿用使用者原生預設目錄，啟動時不帶設定檔旗標；
//! - 舊版 `login.pack` 帳號不自動解密搬移：作用中帳號轉為 `default` 保留原生登入不動，
//!   非作用中帳號保留名稱與配置綁定並標示 `needs_relogin`；使用者重新登入或手動確認後安全清除舊檔。

use super::{
    validate_account_name, AccountError, AccountView, Accounts, AccountsList, CaptureResult,
    CreateAccountResult, LoginLaunchView, SlotStatusView, SwitchResult,
};
use crate::{
    harness::cli::ProfileAccounts,
    storage::{now, AgentAccountRow, AgentAccountSlotRow},
};
use std::{
    collections::BTreeMap,
    path::PathBuf,
    sync::{Mutex, OnceLock},
};
use uuid::Uuid;

/// 單一待重新登入舊版帳號的遷移提示（面向使用者的簡體中文書面語，寫明帳號名稱）。
pub fn migration_relogin_account_notice(name: &str) -> String {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        "多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证该账号".into()
    } else {
        format!(
            "多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号「{trimmed}」"
        )
    }
}

/// 整頁遷移卡片提示（列出所有待重新登入的舊版帳號名稱）。
pub fn migration_relogin_list_notice(names: &[&str]) -> String {
    let quoted: Vec<String> = names
        .iter()
        .map(|name| name.trim())
        .filter(|name| !name.is_empty())
        .map(|name| format!("「{name}」"))
        .collect();
    if quoted.is_empty() {
        "多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证待登录账号".into()
    } else {
        format!(
            "多账号管理已改为独立配置目录，不再保管登录令牌，请通过官方登录重新验证账号{}",
            quoted.join("、")
        )
    }
}

/// 升級前仍有未完成舊版切換交易時的預設帳號確認提示。
pub const MIGRATION_CONFIRM_NOTICE: &str =
    "升级前存在未完成的旧版账号切换记录，请先在终端确认当前默认账号登录状态，确认无误后再清理旧版文件";
/// 只剩舊版備份或恢復檔、無待重登帳號時的精準清理提示。
pub const MIGRATION_BACKUP_ONLY_NOTICE: &str =
    "检测到旧版账号保管库残留的备份或恢复文件，确认无需保留后可安全清理";

/// 獨立設定檔目錄模式的帳號格式版本（區別於舊版 `login.pack` 的 1）。
pub const PROFILE_FORMAT_VERSION: u32 = 2;

fn profile_op_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

fn to_env_map(pairs: Vec<(String, String)>) -> BTreeMap<String, String> {
    pairs.into_iter().collect()
}

fn make_login_view(
    backend: &dyn ProfileAccounts,
    profile_dir: Option<&std::path::Path>,
) -> LoginLaunchView {
    let (args, env) = backend.login_launch(profile_dir);
    LoginLaunchView {
        args,
        env: to_env_map(env),
        profile_dir: profile_dir.map(|p| p.to_string_lossy().into_owned()),
    }
}

impl Accounts {
    /// 啟動時遷移所有採「獨立設定檔目錄」模式的 CLI，並同步目前作用中的設定檔目錄至 `Native`。
    pub(super) fn migrate_profile_clis(&self) {
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        for cli in crate::harness::cli::CLIS {
            let Some(backend) = cli.profile_accounts() else {
                continue;
            };
            self.migrate_profile_cli_locked(cli.id(), backend);
        }
    }

    fn migrate_profile_cli_locked(&self, cli_id: &str, backend: &dyn ProfileAccounts) {
        // 升級前若殘留未完成的舊版切換交易日誌，保留該紀錄不靜默丟棄，並把預設帳號標為「需要确认」，
        // 直到使用者確認並呼叫清理後再移除舊日誌與 .recovery/<cli>/。
        let pending_journal = self
            .store
            .agent_account_journal_for_cli(cli_id)
            .ok()
            .flatten()
            .is_some();

        let Ok(rows) = self.store.list_agent_accounts(cli_id) else {
            return;
        };
        let slot = self.store.agent_account_slot(cli_id).ok().flatten();
        let slot_generation = slot.as_ref().map_or(0, |s| s.generation);
        let active_id = slot.and_then(|s| s.active_account_id);

        // 首次遇到既有帳號或非零世代時，記下舊版當時的世代作為無標記舊會話的歸屬世代（`unmarked_generation`），
        // 讓舊版曾經切換過帳號（`generation > 0`）的使用者在升級後仍能看到升級前會話的額度，
        // 直到升級後再次切換帳號為止。空庫（無帳號、世代為 0、無舊檔）暫不落盤，待首次建立／收錄帳號時鎖定為 0。
        let unmarked_key = super::account_unmarked_generation_key(cli_id);
        let has_any_account_state = !rows.is_empty()
            || slot_generation > 0
            || pending_journal
            || self.vault.has_legacy_files_for_cli(cli_id);
        if has_any_account_state {
            if let Ok(None) = self.store.setting(&unmarked_key) {
                // 遷移時舊版作用中帳號一律轉為 default，不會成為 profile；若當前作用中帳號已是 profile
                // （含舊版重新登入備用帳號使 format_version 仍為 1 並切換過去的情況），
                // 代表遷移後已切換過帳號，無標記舊會話不屬於當前帳號，一律記為 0。
                let active_is_profile = active_id
                    .as_deref()
                    .and_then(|id| rows.iter().find(|r| r.id == id))
                    .is_some_and(|r| r.storage_mode == "profile");
                let from_legacy = !active_is_profile
                    && (rows.is_empty()
                        || pending_journal
                        || self.vault.has_legacy_files_for_cli(cli_id)
                        || rows.iter().any(|r| {
                            r.storage_mode == "legacy" || r.format_version < PROFILE_FORMAT_VERSION
                        }));
                let unmarked_gen = if slot_generation > 0 && from_legacy {
                    slot_generation
                } else {
                    0
                };
                let _ = self
                    .store
                    .set_setting(&unmarked_key, Some(&unmarked_gen.to_string()));
            }
        }

        for row in &rows {
            if row.storage_mode == "default" {
                if pending_journal && row.status != "needs_confirm" {
                    let _ =
                        self.store
                            .update_agent_account_status(cli_id, &row.id, "needs_confirm");
                }
                continue;
            }
            if row.storage_mode != "legacy" {
                continue;
            }
            if active_id.as_deref() == Some(row.id.as_str()) {
                // 目前作用中帳號：不動原生 ~/.gemini 的登入，直接轉為 default 模式；
                // 若有未完成舊交易則標為 needs_confirm，提醒使用者先確認本機登入。
                let status = if pending_journal {
                    "needs_confirm"
                } else if backend.default_has_login(&self.native) {
                    "active"
                } else {
                    "logged_out"
                };
                let _ = self
                    .store
                    .update_agent_account_mode_and_status(cli_id, &row.id, "default", status);
            } else if row.status != "needs_relogin" {
                // 非作用中舊帳號：不解密、不搬移 login.pack，保留名稱與綁定並標記需重新登入。
                let _ = self
                    .store
                    .update_agent_account_status(cli_id, &row.id, "needs_relogin");
            }
        }
        self.sync_active_profile_locked(cli_id);
    }

    fn ensure_unmarked_generation_initialized(&self, cli_id: &str) {
        let unmarked_key = super::account_unmarked_generation_key(cli_id);
        if let Ok(None) = self.store.setting(&unmarked_key) {
            let _ = self.store.set_setting(&unmarked_key, Some("0"));
        }
    }

    pub(super) fn sync_active_profile_locked(&self, cli_id: &str) {
        let active_row = self
            .store
            .agent_account_slot(cli_id)
            .ok()
            .flatten()
            .and_then(|slot| slot.active_account_id)
            .and_then(|id| self.store.agent_account(cli_id, &id).ok().flatten());
        let (active_dir, active_label) = match active_row {
            Some(row) => {
                let dir = if row.storage_mode == "profile" {
                    self.native
                        .profile_dir_for(cli_id, &row.id)
                        .or_else(|| self.vault.profile_dir(cli_id, &row.id).ok())
                } else {
                    None
                };
                (dir, Some(row.name))
            }
            None => (None, None),
        };
        self.native
            .set_active_profile(cli_id, active_dir, active_label);
    }

    fn build_profile_account_view(
        &self,
        cli_id: &str,
        backend: &dyn ProfileAccounts,
        row: AgentAccountRow,
        active_id: Option<&str>,
    ) -> AccountView {
        let mut view = AccountView::from_row(row, active_id);
        let profile_dir = match view.storage_mode.as_str() {
            "default" => None,
            _ => self.vault.profile_dir(cli_id, &view.id).ok(),
        };
        let login = make_login_view(backend, profile_dir.as_deref());
        view.login_args = Some(login.args);
        view.login_env = Some(login.env);
        if view.status == "needs_relogin" {
            view.needs_relogin = true;
            view.relogin_notice = Some(migration_relogin_account_notice(&view.name));
        } else if view.status == "needs_confirm" {
            view.needs_confirm = true;
            view.relogin_notice = Some(MIGRATION_CONFIRM_NOTICE.into());
        }
        view
    }

    /// 依非敏感 `stat` 檢查刷新該 CLI 所有帳號的登入狀態，並自動完成剛重新登入之舊帳號的遷移與舊檔清理。
    fn reconcile_profile_rows_locked(
        &self,
        cli_id: &str,
        backend: &dyn ProfileAccounts,
    ) -> Result<(Vec<AgentAccountRow>, Option<String>, u64), AccountError> {
        let slot_row = self
            .store
            .agent_account_slot(cli_id)
            .map_err(|_| AccountError::internal("读取账号槽位状态失败"))?;
        let active_id = slot_row
            .as_ref()
            .and_then(|row| row.active_account_id.clone());
        let generation = slot_row.as_ref().map_or(0, |row| row.generation);
        let mut rows = self
            .store
            .list_agent_accounts(cli_id)
            .map_err(|_| AccountError::internal("读取账号列表失败"))?;

        let pending_journal = self
            .store
            .agent_account_journal_for_cli(cli_id)
            .ok()
            .flatten()
            .is_some();
        let default_logged_in = backend.default_has_login(&self.native);
        let mut changed = false;

        for row in &mut rows {
            let is_active = active_id.as_deref() == Some(row.id.as_str());
            match row.storage_mode.as_str() {
                "default" => {
                    let next = if pending_journal {
                        "needs_confirm"
                    } else if default_logged_in {
                        if is_active {
                            "active"
                        } else {
                            "parked"
                        }
                    } else {
                        "logged_out"
                    };
                    if row.status != next {
                        let _ = self
                            .store
                            .update_agent_account_status(cli_id, &row.id, next);
                        row.status = next.into();
                        changed = true;
                    }
                }
                "profile" => {
                    let logged_in = self
                        .vault
                        .profile_dir(cli_id, &row.id)
                        .map(|dir| backend.profile_has_login(&dir))
                        .unwrap_or(false);
                    let next = if logged_in {
                        if is_active {
                            "active"
                        } else {
                            "parked"
                        }
                    } else if row.status == "needs_login" {
                        "needs_login"
                    } else {
                        "logged_out"
                    };
                    if row.status != next {
                        let _ = self
                            .store
                            .update_agent_account_status(cli_id, &row.id, next);
                        row.status = next.into();
                        changed = true;
                    }
                }
                _ => {
                    // legacy 舊帳號：檢查獨立設定檔目錄是否已由使用者完成官方登入。
                    let logged_in = self
                        .vault
                        .profile_dir(cli_id, &row.id)
                        .map(|dir| backend.profile_has_login(&dir))
                        .unwrap_or(false);
                    if logged_in {
                        let next_status = if is_active { "active" } else { "parked" };
                        let _ = self.store.update_agent_account_mode_and_status(
                            cli_id,
                            &row.id,
                            "profile",
                            next_status,
                        );
                        let _ = self.vault.delete_legacy_pack_for_account(cli_id, &row.id);
                        row.storage_mode = "profile".into();
                        row.status = next_status.into();
                        changed = true;
                    } else if row.status != "needs_relogin" {
                        let _ = self.store.update_agent_account_status(
                            cli_id,
                            &row.id,
                            "needs_relogin",
                        );
                        row.status = "needs_relogin".into();
                        changed = true;
                    }
                }
            }
        }

        if changed {
            self.sync_active_profile_locked(cli_id);
        }
        Ok((rows, active_id, generation))
    }

    pub(super) fn list_profile_accounts(
        &self,
        cli_id: &str,
        backend: &dyn ProfileAccounts,
    ) -> Result<AccountsList, AccountError> {
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.list_profile_accounts_locked(cli_id, backend)
    }

    fn list_profile_accounts_locked(
        &self,
        cli_id: &str,
        backend: &dyn ProfileAccounts,
    ) -> Result<AccountsList, AccountError> {
        let (rows, active_id, generation) = self.reconcile_profile_rows_locked(cli_id, backend)?;
        let default_logged_in = backend.default_has_login(&self.native);
        let has_default_row = rows.iter().any(|r| r.storage_mode == "default");
        let active_row = active_id
            .as_deref()
            .and_then(|id| rows.iter().find(|r| r.id == id));

        let active_logged_in = match active_row {
            Some(row) if row.storage_mode == "profile" => self
                .vault
                .profile_dir(cli_id, &row.id)
                .map(|dir| backend.profile_has_login(&dir))
                .unwrap_or(false),
            Some(_) | None => default_logged_in,
        };

        let (captured, needs_capture, identity_status) = if active_row.is_some() {
            if active_logged_in {
                (true, false, "matched")
            } else {
                (false, false, "empty")
            }
        } else if default_logged_in {
            (
                has_default_row,
                !has_default_row,
                if has_default_row {
                    "matched"
                } else {
                    "unregistered"
                },
            )
        } else {
            (false, false, "empty")
        };

        let pending_journal = self
            .store
            .agent_account_journal_for_cli(cli_id)
            .ok()
            .flatten()
            .is_some();
        let has_legacy_files = self.vault.has_legacy_files_for_cli(cli_id) || pending_journal;
        let relogin_names: Vec<&str> = rows
            .iter()
            .filter(|r| r.status == "needs_relogin")
            .map(|r| r.name.as_str())
            .collect();
        let migration_notice = if pending_journal {
            Some(MIGRATION_CONFIRM_NOTICE.into())
        } else if !relogin_names.is_empty() {
            Some(migration_relogin_list_notice(&relogin_names))
        } else if has_legacy_files {
            Some(MIGRATION_BACKUP_ONLY_NOTICE.into())
        } else {
            None
        };

        let accounts = rows
            .into_iter()
            .map(|row| self.build_profile_account_view(cli_id, backend, row, active_id.as_deref()))
            .collect();

        Ok(AccountsList {
            cli: cli_id.to_string(),
            supported: true,
            mode: "profile_dir".into(),
            active_account_id: active_id,
            generation,
            locked: false,
            lock_reason: None,
            risk_acknowledged: self.risk_acknowledged(cli_id),
            has_legacy_files,
            migration_notice,
            slot: SlotStatusView {
                logged_in: active_logged_in,
                captured,
                needs_capture,
                identity_known: active_logged_in,
                identity_status: identity_status.into(),
                backend: backend.backend_name().into(),
                error: None,
            },
            accounts,
        })
    }

    /// 建立一個新的獨立設定檔目錄帳號，準備目錄與共用符號連結並回傳官方登入參數。
    pub fn create_profile_account(
        &self,
        cli_id: &str,
        raw_name: &str,
    ) -> Result<CreateAccountResult, AccountError> {
        let name = validate_account_name(raw_name)?;
        let backend = crate::harness::cli::of(cli_id)
            .and_then(|cli| cli.profile_accounts())
            .ok_or_else(|| AccountError::bad("该 CLI 暂不支持独立配置目录账号"))?;
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());

        let account_id = format!("acct-{}", Uuid::new_v4().simple());
        let profile_dir = self
            .vault
            .profile_dir(cli_id, &account_id)
            .map_err(|error| AccountError::internal(error.to_string()))?;
        backend
            .prepare_profile(&self.native, &profile_dir)
            .map_err(|error| AccountError::internal(error.to_string()))?;

        let ts = now();
        let row = AgentAccountRow {
            id: account_id.clone(),
            cli: cli_id.to_string(),
            name,
            identity_key: None,
            format_version: PROFILE_FORMAT_VERSION,
            status: "needs_login".into(),
            storage_mode: "profile".into(),
            created_at: ts,
            last_seen_at: ts,
            updated_at: ts,
        };
        if self.store.insert_agent_account(&row).is_err() {
            let _ = self.vault.remove_account_dir(cli_id, &account_id);
            return Err(AccountError::internal("保存账号记录失败"));
        }
        self.ensure_unmarked_generation_initialized(cli_id);

        let active_id = self
            .store
            .agent_account_slot(cli_id)
            .ok()
            .flatten()
            .and_then(|slot| slot.active_account_id);
        let account = self.build_profile_account_view(cli_id, backend, row, active_id.as_deref());
        let login = make_login_view(backend, Some(&profile_dir));
        crate::log_info!("已创建 {cli_id} 独立配置目录账号（{account_id}）");
        Ok(CreateAccountResult { account, login })
    }

    /// 為既有帳號（含 `needs_relogin`、`needs_login`、`logged_out` 或預設帳號）準備設定檔目錄並回傳官方登入命令。
    pub fn prepare_login(
        &self,
        cli_id: &str,
        account_id: &str,
    ) -> Result<CreateAccountResult, AccountError> {
        let backend = crate::harness::cli::of(cli_id)
            .and_then(|cli| cli.profile_accounts())
            .ok_or_else(|| AccountError::bad("该 CLI 暂不支持独立配置目录账号"))?;
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());

        let row = self
            .store
            .agent_account(cli_id, account_id)
            .map_err(|_| AccountError::internal("读取账号信息失败"))?
            .ok_or_else(|| AccountError::not_found("未找到该账号"))?;

        let profile_dir = if row.storage_mode == "default" {
            None
        } else {
            let dir = self
                .vault
                .profile_dir(cli_id, account_id)
                .map_err(|error| AccountError::internal(error.to_string()))?;
            backend
                .prepare_profile(&self.native, &dir)
                .map_err(|error| AccountError::internal(error.to_string()))?;
            Some(dir)
        };

        let active_id = self
            .store
            .agent_account_slot(cli_id)
            .ok()
            .flatten()
            .and_then(|slot| slot.active_account_id);
        let account = self.build_profile_account_view(cli_id, backend, row, active_id.as_deref());
        let login = make_login_view(backend, profile_dir.as_deref());
        Ok(CreateAccountResult { account, login })
    }

    /// 向後相容 `POST /agents/{id}/accounts/capture`：將使用者預設目錄（`~/.gemini`）的登入收錄為預設帳號，不讀取令牌內容。
    pub(super) fn capture_default_profile_account(
        &self,
        cli_id: &str,
        raw_name: &str,
        backend: &dyn ProfileAccounts,
    ) -> Result<CaptureResult, AccountError> {
        let name = validate_account_name(raw_name)?;
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());

        if !backend.default_has_login(&self.native) {
            return Err(AccountError::bad("当前未检测到默认配置目录的已登录账号"));
        }

        let rows = self
            .store
            .list_agent_accounts(cli_id)
            .map_err(|_| AccountError::internal("读取账号列表失败"))?;
        if rows.iter().any(|r| r.storage_mode == "default") {
            return Err(AccountError::conflict(
                "默认配置目录账号已收录，如需修改名称请直接改名",
            ));
        }

        let slot = self
            .store
            .agent_account_slot(cli_id)
            .map_err(|_| AccountError::internal("读取槽位状态失败"))?;
        let has_active = slot
            .as_ref()
            .and_then(|s| s.active_account_id.as_ref())
            .is_some();
        let generation = slot.as_ref().map_or(0, |s| s.generation);

        let ts = now();
        let account_id = format!("acct-{}", Uuid::new_v4().simple());
        let status = if has_active { "parked" } else { "active" };
        let row = AgentAccountRow {
            id: account_id.clone(),
            cli: cli_id.to_string(),
            name,
            identity_key: None,
            format_version: PROFILE_FORMAT_VERSION,
            status: status.into(),
            storage_mode: "default".into(),
            created_at: ts,
            last_seen_at: ts,
            updated_at: ts,
        };
        self.store
            .insert_agent_account(&row)
            .map_err(|_| AccountError::internal("保存账号记录失败"))?;
        self.ensure_unmarked_generation_initialized(cli_id);

        let active_account_id = if has_active {
            slot.and_then(|s| s.active_account_id)
                .unwrap_or_else(|| account_id.clone())
        } else {
            self.store
                .upsert_agent_account_slot(&AgentAccountSlotRow {
                    cli: cli_id.to_string(),
                    active_account_id: Some(account_id.clone()),
                    generation,
                    last_fingerprint: None,
                    updated_at: ts,
                })
                .map_err(|_| AccountError::internal("更新槽位记录失败"))?;
            self.native
                .set_active_profile(cli_id, None, Some(row.name.clone()));
            account_id.clone()
        };

        let account =
            self.build_profile_account_view(cli_id, backend, row, Some(&active_account_id));
        crate::log_info!("已收录 {cli_id} 默认配置目录账号（{account_id}）");
        Ok(CaptureResult {
            account,
            active_account_id,
            generation,
            created: true,
        })
    }

    /// 切換作用中的獨立設定檔目錄（或預設目錄），絕不讀寫或覆蓋任何令牌檔案。
    pub(super) fn switch_profile_account(
        &self,
        cli_id: &str,
        target_id: &str,
        backend: &dyn ProfileAccounts,
    ) -> Result<SwitchResult, AccountError> {
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());

        let (rows, active_id, generation) = self.reconcile_profile_rows_locked(cli_id, backend)?;
        let target = rows
            .iter()
            .find(|r| r.id == target_id)
            .ok_or_else(|| AccountError::not_found("未找到目标账号"))?
            .clone();

        if target.storage_mode == "legacy" || target.status == "needs_relogin" {
            return Err(AccountError::conflict(migration_relogin_account_notice(
                &target.name,
            )));
        }

        let target_profile_dir = if target.storage_mode == "profile" {
            let dir = self
                .vault
                .profile_dir(cli_id, target_id)
                .map_err(|error| AccountError::internal(error.to_string()))?;
            if !backend.profile_has_login(&dir) {
                return Err(AccountError::conflict(
                    "该账号尚未完成官方登录，请先在终端完成登录后再切换",
                ));
            }
            backend
                .prepare_profile(&self.native, &dir)
                .map_err(|error| AccountError::internal(error.to_string()))?;
            Some(dir)
        } else {
            if !backend.default_has_login(&self.native) {
                return Err(AccountError::conflict(
                    "默认配置目录尚未登录，请先完成官方登录后再切换",
                ));
            }
            None
        };

        if active_id.as_deref() == Some(target_id) && target.status == "active" {
            self.native
                .set_active_profile(cli_id, target_profile_dir, Some(target.name.clone()));
            let accounts = rows
                .into_iter()
                .map(|row| self.build_profile_account_view(cli_id, backend, row, Some(target_id)))
                .collect();
            return Ok(SwitchResult {
                active_account_id: target_id.to_string(),
                captured_account_id: None,
                generation,
                accounts,
                changed: false,
                list_unavailable: false,
            });
        }

        // 決定原本 active 帳號退回後的狀態（只做 stat 檢查，絕不讀令牌內容）。
        let previous_status = match active_id
            .as_deref()
            .and_then(|id| rows.iter().find(|r| r.id == id))
        {
            Some(prev) if prev.storage_mode == "profile" => {
                let ok = self
                    .vault
                    .profile_dir(cli_id, &prev.id)
                    .map(|dir| backend.profile_has_login(&dir))
                    .unwrap_or(false);
                if ok {
                    "parked"
                } else {
                    "logged_out"
                }
            }
            Some(_) => {
                if backend.default_has_login(&self.native) {
                    "parked"
                } else {
                    "logged_out"
                }
            }
            None => "parked",
        };

        // 清理不隨 --gemini_dir 隔離的非憑據快取（例如 credential-user-scope），絕不碰令牌檔。
        if let Err(error) = backend.invalidate_shared_caches(&self.native) {
            crate::log_warn!("清理 {cli_id} 共享身份范围缓存失败（已继续切换）：{error:#}");
        }

        self.ensure_unmarked_generation_initialized(cli_id);
        let next_gen = self
            .store
            .switch_profile_account(cli_id, target_id, previous_status)
            .map_err(|_| AccountError::internal("切换账号记录失败"))?;
        self.native
            .set_active_profile(cli_id, target_profile_dir, Some(target.name.clone()));

        let (accounts, list_unavailable) = match self.store.list_agent_accounts(cli_id) {
            Ok(updated) => (
                updated
                    .into_iter()
                    .map(|row| {
                        self.build_profile_account_view(cli_id, backend, row, Some(target_id))
                    })
                    .collect(),
                false,
            ),
            Err(_) => (Vec::new(), true),
        };

        crate::log_info!("已切换 {cli_id} 活动配置目录账号至 {target_id}（世代 {next_gen}）");
        Ok(SwitchResult {
            active_account_id: target_id.to_string(),
            captured_account_id: None,
            generation: next_gen,
            accounts,
            changed: true,
            list_unavailable,
        })
    }

    pub(super) fn delete_profile_account(
        &self,
        cli_id: &str,
        account_id: &str,
        backend: &dyn ProfileAccounts,
        is_profile_in_use: impl Fn(&std::path::Path) -> bool,
    ) -> Result<(), AccountError> {
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let (rows, active_id, _) = self.reconcile_profile_rows_locked(cli_id, backend)?;
        let row = rows
            .iter()
            .find(|r| r.id == account_id)
            .ok_or_else(|| AccountError::not_found("未找到该账号"))?;

        // 作用中的帳號無論目前狀態為何（含 logged_out／needs_confirm／needs_relogin）一律禁止刪除，
        // 避免刪除後作用中槽位懸空而靜默退回預設 ~/.gemini。
        if active_id.as_deref() == Some(account_id) {
            return Err(AccountError::conflict(
                "不能删除当前正在使用的账号，请先切换到其他账号",
            ));
        }

        if row.storage_mode == "profile" {
            let dir = self
                .native
                .profile_dir_for(cli_id, account_id)
                .or_else(|| self.vault.profile_dir(cli_id, account_id).ok())
                .ok_or_else(|| AccountError::internal("无法解析账号配置目录"))?;
            if is_profile_in_use(&dir) {
                return Err(AccountError::conflict(
                    "仍有会话正在使用该账号的配置目录，请先等待会话重新连接或结束后再删除",
                ));
            }
        }

        // 先安全刪除該帳號舊 login.pack 與 backup/（若有），再移除獨立設定檔目錄
        // （remove_dir_all 不跟隨符號連結刪除預設目錄中的共用對話或設定）。
        let _ = self
            .vault
            .delete_legacy_pack_for_account(cli_id, account_id);
        self.vault
            .remove_account_dir(cli_id, account_id)
            .map_err(|error| AccountError::internal(error.to_string()))?;
        self.store
            .delete_agent_account(cli_id, account_id)
            .map_err(|_| AccountError::internal("删除账号记录失败"))?;
        self.sync_active_profile_locked(cli_id);
        crate::log_info!("已删除 {cli_id} 账号（{account_id}）");
        Ok(())
    }

    /// 使用者確認後安全清除該 CLI 的所有舊版 `login.pack`、`backup/`、`.recovery/<cli>/` 及殘留舊切換交易日誌。
    pub fn cleanup_legacy(&self, cli_id: &str) -> Result<AccountsList, AccountError> {
        let backend = crate::harness::cli::of(cli_id)
            .and_then(|cli| cli.profile_accounts())
            .ok_or_else(|| AccountError::bad("该 CLI 无需清理旧版账号保管库"))?;
        let _guard = profile_op_lock()
            .lock()
            .unwrap_or_else(|error| error.into_inner());

        self.vault
            .purge_all_legacy_for_cli(cli_id)
            .map_err(|error| AccountError::internal(error.to_string()))?;
        let _ = self.store.delete_agent_account_journals_for_cli(cli_id);
        crate::log_info!("已按用户确认清理 {cli_id} 旧版登录包、备份与切换记录");
        self.list_profile_accounts_locked(cli_id, backend)
    }

    /// 供重命名等動作沿用一致的帳號視圖格式。
    pub(super) fn profile_account_view(
        &self,
        cli_id: &str,
        backend: &dyn ProfileAccounts,
        row: AgentAccountRow,
        active_id: Option<&str>,
    ) -> AccountView {
        self.build_profile_account_view(cli_id, backend, row, active_id)
    }

    /// 查詢指定 CLI 目前啟用帳號的 `(account_id, profile_dir, generation)`（預設帳號時 `profile_dir` 為 `None`）。
    /// 路徑優先統一由 `native.profile_dir_for`（基於 `native.cli_accounts_dir`）提供。
    pub fn active_profile_for_launch(
        native: &crate::native::Native,
        fallback_data_dir: Option<&std::path::Path>,
        store: &crate::storage::Store,
        cli_id: &str,
    ) -> Result<(Option<String>, Option<PathBuf>, u64), AccountError> {
        let slot = store
            .agent_account_slot(cli_id)
            .map_err(|_| AccountError::internal("读取账号槽位状态失败"))?;
        let generation = slot.as_ref().map_or(0, |s| s.generation);
        let Some(active_id) = slot.and_then(|s| s.active_account_id) else {
            return Ok((None, None, generation));
        };
        let Some(row) = store
            .agent_account(cli_id, &active_id)
            .map_err(|_| AccountError::internal("读取账号信息失败"))?
        else {
            return Ok((Some(active_id), None, generation));
        };
        let profile_dir = if row.storage_mode == "profile" {
            native.profile_dir_for(cli_id, &row.id).or_else(|| {
                fallback_data_dir.map(|data| {
                    data.join("accounts")
                        .join(cli_id)
                        .join(&row.id)
                        .join("profile")
                })
            })
        } else {
            None
        };
        Ok((Some(active_id), profile_dir, generation))
    }
}
