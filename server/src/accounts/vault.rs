//! 帳號獨立設定檔目錄與舊版保管檔案安全清理輔助模組。
//!
//! 獨立設定檔目錄模式下，Tap-Code 不再讀取、加密、解密或保管任何 OAuth 令牌；
//! 本模組僅負責驗證與計算 `<data_dir>/accounts/<cli>/<id>/profile` 路徑，以及於升級遷移後
//! 安全清零移除舊版遺留的 `login.pack`、`backup/` 與 `.recovery/<cli>/`。

use anyhow::{anyhow, bail, Result};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};

fn validate_segment(segment: &str) -> Result<()> {
    if segment.is_empty()
        || segment.len() > 128
        || segment == "."
        || segment == ".."
        || !segment
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        bail!("路径标识格式无效");
    }
    Ok(())
}

fn sync_dir(dir: &Path) {
    #[cfg(unix)]
    if let Ok(handle) = fs::File::open(dir) {
        let _ = handle.sync_all();
    }
    #[cfg(not(unix))]
    let _ = dir;
}

/// 帳號目錄與舊版殘留檔清理器（根目錄為 `<data_dir>/accounts`）。
#[derive(Debug, Clone)]
pub struct Vault {
    root: PathBuf,
}

impl Vault {
    pub fn new(data_dir: &Path) -> Self {
        Self {
            root: data_dir.join("accounts"),
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// 計算指定帳號的獨立設定檔目錄路徑（`<data_dir>/accounts/<cli>/<id>/profile`）。
    pub fn profile_dir(&self, cli: &str, account_id: &str) -> Result<PathBuf> {
        validate_segment(cli)?;
        validate_segment(account_id)?;
        Ok(self.root.join(cli).join(account_id).join("profile"))
    }

    fn account_dir(&self, cli: &str, account_id: &str) -> Result<PathBuf> {
        validate_segment(cli)?;
        validate_segment(account_id)?;
        Ok(self.root.join(cli).join(account_id))
    }

    pub fn recovery_dir(&self, cli: &str) -> Result<PathBuf> {
        validate_segment(cli)?;
        Ok(self.root.join(".recovery").join(cli))
    }

    /// 移除指定帳號目錄（不跟隨符號連結或 NTFS 目錄聯結刪除預設目錄中的共用對話或設定）。
    pub fn remove_account_dir(&self, cli: &str, account_id: &str) -> Result<()> {
        let dir = self.account_dir(cli, account_id)?;
        #[cfg(windows)]
        let removed = crate::system::access::remove_tree_no_follow(&dir);
        #[cfg(not(windows))]
        let removed = fs::remove_dir_all(&dir);
        match removed {
            Ok(()) => {
                if let Some(parent) = dir.parent() {
                    sync_dir(parent);
                }
                Ok(())
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(anyhow!("无法删除账号配置目录：{error}")),
        }
    }

    /// 檢查指定 CLI 是否仍殘留舊版加密保管檔案（`login.pack`、`backup/` 或 `.recovery/<cli>/`）。
    pub fn has_legacy_files_for_cli(&self, cli: &str) -> bool {
        if validate_segment(cli).is_err() {
            return false;
        }
        let cli_dir = self.root.join(cli);
        if cli_dir.join("backup").exists() {
            return true;
        }
        if let Ok(rec) = self.recovery_dir(cli) {
            if fs::read_dir(&rec)
                .ok()
                .and_then(|mut it| it.next())
                .is_some()
            {
                return true;
            }
        }
        if let Ok(entries) = fs::read_dir(&cli_dir) {
            for entry in entries.flatten() {
                if entry.path().join("login.pack").is_file() || entry.path().join("backup").exists()
                {
                    return true;
                }
            }
        }
        false
    }

    /// 安全刪除單一舊檔（一般檔案先覆寫零位元組並同步後移除，不跟隨符號連結）。
    fn secure_remove_file(path: &Path) -> Result<()> {
        let meta = match fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error.into()),
        };
        if meta.is_file() && meta.len() > 0 {
            if let Ok(mut file) = fs::OpenOptions::new().write(true).open(path) {
                let len = meta.len().min(4 * 1024 * 1024) as usize;
                let _ = file.write_all(&vec![0u8; len]);
                let _ = file.sync_all();
            }
        }
        match fs::remove_file(path) {
            Ok(()) => {
                if let Some(parent) = path.parent() {
                    sync_dir(parent);
                }
                Ok(())
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    /// 安全遞迴刪除舊備份目錄（逐檔清零移除，絕不跟隨符號連結）。
    fn secure_remove_dir(dir: &Path) -> Result<()> {
        let meta = match fs::symlink_metadata(dir) {
            Ok(meta) => meta,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error.into()),
        };
        if meta.file_type().is_symlink() {
            return Self::secure_remove_file(dir);
        }
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if fs::symlink_metadata(&p).is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink())
                {
                    let _ = Self::secure_remove_dir(&p);
                } else {
                    let _ = Self::secure_remove_file(&p);
                }
            }
        }
        let _ = fs::remove_dir_all(dir);
        if let Some(parent) = dir.parent() {
            sync_dir(parent);
        }
        Ok(())
    }

    /// 安全刪除單一帳號的舊 `login.pack` 與其 `backup/`。
    /// 注意：不自動刪除 `.recovery/<cli>/`，該恢復備份保留至使用者明確確認清理為止。
    pub fn delete_legacy_pack_for_account(&self, cli: &str, account_id: &str) -> Result<()> {
        let dir = self.account_dir(cli, account_id)?;
        Self::secure_remove_file(&dir.join("login.pack"))?;
        Self::secure_remove_dir(&dir.join("backup"))?;
        Ok(())
    }

    /// 使用者確認後，安全清除指定 CLI 的所有舊版 `login.pack`、`backup/` 與 `.recovery/<cli>/`。
    pub fn purge_all_legacy_for_cli(&self, cli: &str) -> Result<()> {
        validate_segment(cli)?;
        let cli_dir = self.root.join(cli);
        if let Ok(entries) = fs::read_dir(&cli_dir) {
            for entry in entries.flatten() {
                let pack = entry.path().join("login.pack");
                if fs::symlink_metadata(&pack).is_ok() {
                    Self::secure_remove_file(&pack)?;
                }
                let acct_backup = entry.path().join("backup");
                if fs::symlink_metadata(&acct_backup).is_ok() {
                    Self::secure_remove_dir(&acct_backup)?;
                }
            }
        }
        Self::secure_remove_dir(&cli_dir.join("backup"))?;
        if let Ok(rec) = self.recovery_dir(cli) {
            Self::secure_remove_dir(&rec)?;
        }
        let recovery_root = self.root.join(".recovery");
        if fs::read_dir(&recovery_root)
            .ok()
            .and_then(|mut it| it.next())
            .is_none()
        {
            let _ = fs::remove_dir(&recovery_root);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delete_legacy_pack_keeps_recovery_until_explicit_purge() {
        let tmp = tempfile::tempdir().unwrap();
        let vault = Vault::new(tmp.path());
        let pack = tmp.path().join("accounts/agy/acct-1/login.pack");
        let backup = tmp.path().join("accounts/agy/acct-1/backup/old.pack");
        let rec = tmp.path().join("accounts/.recovery/agy/tx.bak");
        fs::create_dir_all(backup.parent().unwrap()).unwrap();
        fs::create_dir_all(rec.parent().unwrap()).unwrap();
        fs::write(&pack, b"legacy-pack").unwrap();
        fs::write(&backup, b"legacy-backup").unwrap();
        fs::write(&rec, b"legacy-recovery").unwrap();

        assert!(vault.has_legacy_files_for_cli("agy"));
        vault
            .delete_legacy_pack_for_account("agy", "acct-1")
            .unwrap();
        assert!(!pack.exists());
        assert!(!backup.exists());
        // .recovery/agy/ 須保留至使用者確認清理。
        assert!(rec.exists());
        assert!(vault.has_legacy_files_for_cli("agy"));

        vault.purge_all_legacy_for_cli("agy").unwrap();
        assert!(!rec.exists());
        assert!(!vault.has_legacy_files_for_cli("agy"));
    }

    #[test]
    fn rejects_path_traversal_segments() {
        let tmp = tempfile::tempdir().unwrap();
        let vault = Vault::new(tmp.path());
        assert!(vault.profile_dir("../evil", "acct-1").is_err());
        assert!(vault.profile_dir("agy", "..").is_err());
        assert!(vault.profile_dir("agy", "a/b").is_err());
    }
}
