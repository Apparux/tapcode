//! 後端以哪個作業系統使用者執行：持有訪問憑據的人能以這個使用者的身分執行任何命令（終端、CLI），
//! 以 root 執行就等於整台機器的控制權。啟動時記一行提醒，設定的「执行机器」也會寫出來。

/// 有效使用者 ID（只有 Unix 有 uid；Windows 沒有對應概念，不宣告 `geteuid`，避免 Windows 連結時報 LNK2019）。
#[cfg(unix)]
pub fn effective_uid() -> u32 {
    // SAFETY: libc::geteuid 不讀寫呼叫端的記憶體，也不會失敗。
    unsafe { libc::geteuid() }
}

/// 是否以 root 執行。Windows 沒有 Unix 的 root 帳號，一律回 false。
#[cfg(unix)]
pub fn is_root() -> bool {
    effective_uid() == 0
}

#[cfg(not(unix))]
pub fn is_root() -> bool {
    false
}

/// 使用者名稱：Unix 先看 `USER`，沒有時查 `/etc/passwd`；Windows 看 `USERNAME`（不讀 `/etc/passwd`）。
#[cfg(unix)]
pub fn name() -> Option<String> {
    if let Ok(name) = std::env::var("USER") {
        if !name.is_empty() {
            return Some(name);
        }
    }
    let uid = effective_uid().to_string();
    std::fs::read_to_string("/etc/passwd")
        .ok()?
        .lines()
        .find_map(|line| {
            let mut fields = line.split(':');
            let name = fields.next()?;
            (fields.nth(1)? == uid).then(|| name.to_string())
        })
}

#[cfg(not(unix))]
pub fn name() -> Option<String> {
    // Windows 沒有 USER 與 /etc/passwd，目前登入使用者名稱在 USERNAME。
    std::env::var("USERNAME")
        .ok()
        .filter(|name| !name.is_empty())
}

/// 使用者資料庫裡記的登入殼層（passwd 的最後一欄；macOS 的使用者不在 /etc/passwd，照樣問 getpwuid_r）。
/// systemd 的系統服務沒有設 `User=` 時不給 `SHELL`，終端要靠這裡找到使用者自己的殼層。查不到時是 None。
#[cfg(unix)]
pub fn login_shell() -> Option<String> {
    let mut buffer = vec![0 as libc::c_char; 4096];
    loop {
        // SAFETY: passwd 與結果指標都在這裡配置；字串指向 buffer，讀完才放掉 buffer。
        let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::passwd = std::ptr::null_mut();
        let code = unsafe {
            libc::getpwuid_r(
                effective_uid(),
                &mut entry,
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut result,
            )
        };
        if code == libc::ERANGE && buffer.len() < 1 << 20 {
            let longer = buffer.len() * 2;
            buffer.resize(longer, 0);
            continue;
        }
        if code != 0 || result.is_null() || entry.pw_shell.is_null() {
            return None;
        }
        // SAFETY: getpwuid_r 成功時 pw_shell 是 buffer 裡以 NUL 結尾的字串。
        let shell = unsafe { std::ffi::CStr::from_ptr(entry.pw_shell) };
        let shell = shell.to_str().ok()?.trim();
        return (!shell.is_empty()).then(|| shell.to_string());
    }
}

#[cfg(not(unix))]
pub fn login_shell() -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_running_user_is_known() {
        assert!(name().is_some_and(|name| !name.is_empty()));
        #[cfg(unix)]
        assert_eq!(is_root(), effective_uid() == 0);
        #[cfg(not(unix))]
        assert!(!is_root());
    }

    #[cfg(unix)]
    #[test]
    fn the_login_shell_comes_from_the_user_database() {
        let shell = login_shell().expect("執行測試的使用者有登入殼層");
        assert!(shell.starts_with('/'), "{shell}");
    }

    #[cfg(windows)]
    #[test]
    fn windows_smoke_account_is_not_root_and_reads_username() {
        assert!(!is_root());
        assert!(login_shell().is_none());
        let expected = std::env::var("USERNAME").ok().filter(|n| !n.is_empty());
        assert_eq!(name(), expected);
    }
}
