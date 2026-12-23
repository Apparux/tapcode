//! unix socket 的路徑（保管程序的 holders/<會話>.sock、審批 hook 的 hooks.sock）。系統限制路徑的長度（Linux
//! 108、macOS 104 個位元組，含結尾的 NUL），資料目錄很深時放不下（macOS 的暫存目錄就很長）。放得下就照原樣
//! （正在跑的保管程序換版本後照樣找得到）；放不下時改放 /tmp/tap-code-<使用者 ID>/<原本資料夾的雜湊>/ 底下的
//! 同名檔案。後端與保管程序從同一個路徑算出同一個位置。
//!
//! 那兩層資料夾必須是自己的、只有自己讀寫得到、不是連結，不然不用：別的使用者先建好同名的資料夾或連結，就能
//! 把 socket 換成他的、攔下送給 CLI 的輸入與環境變數。
//!
//! 只有 Unix 有 sun_path 的長度限制與 /tmp 的私有資料夾；其他系統照原樣、不檢查（Windows 的這個路徑上是寫著
//! named pipe 名稱的標記檔，放在只給自己的資料目錄裡，見 system/ipc.rs）。

use sha2::{Digest, Sha256};
use std::{
    io,
    path::{Path, PathBuf},
};

/// sun_path 放得下幾個位元組（不含結尾的 NUL）。
#[cfg(target_os = "linux")]
const LIMIT: usize = 107;
#[cfg(not(target_os = "linux"))]
const LIMIT: usize = 103;

/// 放不下時的資料夾：/tmp/tap-code-<使用者 ID>。
#[cfg(unix)]
fn base() -> PathBuf {
    PathBuf::from(format!(
        "/tmp/tap-code-{}",
        crate::system::access::user_id().unwrap_or_default()
    ))
}

/// 這個 socket 實際用的路徑（只計算，不碰檔案）。
pub fn fitted(path: &Path) -> PathBuf {
    #[cfg(unix)]
    {
        fitted_in(path, &base())
    }
    #[cfg(not(unix))]
    {
        path.to_path_buf()
    }
}

#[cfg_attr(not(unix), allow(dead_code))]
fn fitted_in(path: &Path, base: &Path) -> PathBuf {
    if path.as_os_str().len() <= LIMIT {
        return path.to_path_buf();
    }
    let folder = path.parent().unwrap_or(Path::new(""));
    let digest = Sha256::digest(folder.as_os_str().as_encoded_bytes());
    let hash: String = digest
        .iter()
        .take(8)
        .map(|byte| format!("{byte:02x}"))
        .collect();
    base.join(hash).join(path.file_name().unwrap_or_default())
}

/// 開或連之前：改放到 /tmp 的那兩層資料夾要是自己的、只有自己讀寫得到、不是連結（`create` 時沒有就以 0700
/// 建）。照原樣放在資料目錄裡的不用檢查（資料目錄本來就只給自己）。
pub fn prepare(path: &Path, create: bool) -> io::Result<()> {
    #[cfg(unix)]
    {
        prepare_in(path, &base(), create)
    }
    #[cfg(not(unix))]
    {
        let _ = (path, create);
        Ok(())
    }
}

#[cfg(unix)]
fn prepare_in(path: &Path, base: &Path, create: bool) -> io::Result<()> {
    use crate::system::access;
    if !path.starts_with(base) {
        return Ok(());
    }
    let folder = path.parent().unwrap_or(base);
    for dir in [base, folder] {
        if create {
            match access::private_dir().create(dir) {
                Err(error) if error.kind() != io::ErrorKind::AlreadyExists => return Err(error),
                _ => {}
            }
        }
        let meta = std::fs::symlink_metadata(dir)?;
        if !meta.is_dir() || !access::only_mine(&meta) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("{} 不是只属于自己的文件夹", dir.display()),
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
#[cfg(unix)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn short_paths_stay_and_long_ones_move_to_a_private_folder() {
        let base = Path::new("/tmp/tap-code-test");
        let short =
            Path::new("/var/lib/tap-code/holders/0b1c7a4e-1111-4222-8333-944455556666.sock");
        assert_eq!(fitted_in(short, base), short);
        let deep = format!("/var/folders/s7/{}/T/.tmpvPaJVS/holders", "x".repeat(40));
        let long = Path::new(&deep).join("0b1c7a4e-1111-4222-8333-944455556666.sock");
        let moved = fitted_in(&long, base);
        assert!(moved.starts_with(base), "{}", moved.display());
        assert_eq!(moved.file_name(), long.file_name());
        assert!(moved.as_os_str().len() <= LIMIT);
        // 同一個資料夾算出同一個位置；不同的資料夾不會撞在一起。
        assert_eq!(fitted_in(&long, base), moved);
        let other = Path::new(&deep.replace("vPaJVS", "zzzzzz"))
            .join("0b1c7a4e-1111-4222-8333-944455556666.sock");
        assert_ne!(fitted_in(&other, base).parent(), moved.parent());
    }

    #[test]
    fn the_private_folder_must_be_our_own_and_closed() {
        let root = tempfile::tempdir().unwrap();
        let base = root.path().join("tap-code-me");
        let path = base.join("0123456789abcdef").join("x.sock");
        // 資料目錄裡的不檢查。
        prepare_in(Path::new("/var/lib/tap-code/hooks.sock"), &base, false).unwrap();
        // 還沒建：連的時候不建、回報找不到；開的時候以 0700 建好。
        assert!(prepare_in(&path, &base, false).is_err());
        prepare_in(&path, &base, true).unwrap();
        for dir in [&base, &path.parent().unwrap().to_path_buf()] {
            let mode = std::fs::metadata(dir).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o700, "{}", dir.display());
        }
        prepare_in(&path, &base, false).unwrap();
        // 別人讀得到（或被換成連結）就不用。
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(prepare_in(&path, &base, true).is_err());
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o700)).unwrap();
        let elsewhere = root.path().join("elsewhere");
        std::fs::create_dir(&elsewhere).unwrap();
        let link = root.path().join("tap-code-link");
        std::os::unix::fs::symlink(&elsewhere, &link).unwrap();
        assert!(prepare_in(&link.join("h").join("x.sock"), &link, true).is_err());
    }
}
