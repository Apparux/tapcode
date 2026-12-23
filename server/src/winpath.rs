//! Windows 路徑的字串規則，供讀取紀錄和測試使用，不依賴編譯平台的分隔符。

use std::borrow::Cow;

pub fn is_separator(c: char) -> bool {
    matches!(c, '\\' | '/')
}

/// 去掉 canonicalize 或重解析點替換名稱產生的磁碟／UNC 前綴（`\\?\` 與 NT `\??\`）。其他裝置名稱保留原樣。
pub fn strip_verbatim(path: &str) -> Cow<'_, str> {
    if let Some(rest) = path
        .strip_prefix(r"\\?\")
        .or_else(|| path.strip_prefix(r"\??\"))
    {
        if rest
            .get(..4)
            .is_some_and(|s| s.eq_ignore_ascii_case("UNC\\"))
        {
            return Cow::Owned(format!(r"\\{}", &rest[4..]));
        }
        if drive_rooted(rest) {
            return Cow::Borrowed(rest);
        }
    }
    Cow::Borrowed(path)
}

/// 去掉 `PathBuf` 上的 Windows `\\?\` 磁碟或 UNC 前綴；無此前綴時原樣傳回。
pub fn strip_verbatim_path(path: std::path::PathBuf) -> std::path::PathBuf {
    let Some(text) = path.to_str() else {
        return path;
    };
    let stripped = strip_verbatim(text);
    if stripped.as_ref() == text {
        path
    } else {
        std::path::PathBuf::from(stripped.as_ref())
    }
}

fn drive_rooted(path: &str) -> bool {
    matches!(path.as_bytes(), [letter, b':', b'\\' | b'/', ..] if letter.is_ascii_alphabetic())
}

/// 磁碟根目錄與 UNC 路徑才算絕對路徑。`C:foo`、`\foo` 仍依目前目錄或磁碟解析。
pub fn is_absolute(path: &str) -> bool {
    let path = strip_verbatim(path);
    if drive_rooted(&path) {
        return true;
    }
    let mut parts = path.split(is_separator);
    if parts.next() != Some("") || parts.next() != Some("") {
        return false;
    }
    let component = |part: Option<&str>| part.is_some_and(|s| !matches!(s, "" | "?" | "." | ".."));
    component(parts.next()) && component(parts.next())
}

pub fn comparison_key(path: &str) -> String {
    strip_verbatim(path).replace('\\', "/").to_lowercase()
}

/// 依元件比對字首。這是字串比對，用於辨認位置，並不解析 `..` 或符號連結。
pub fn starts_with(path: &str, prefix: &str) -> bool {
    let path = comparison_key(path);
    let prefix = comparison_key(prefix);
    let prefix = prefix.trim_end_matches('/');
    !prefix.is_empty()
        && path
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

/// 取最後一段，兩種分隔符都認，並去掉可執行檔的 `.exe` 字尾。
pub fn executable_name(path: &str) -> &str {
    let name = path
        .trim_end_matches(is_separator)
        .rsplit(is_separator)
        .next()
        .unwrap_or(path);
    if let Some((stem, suffix)) = name.rsplit_once('.') {
        if suffix.eq_ignore_ascii_case("exe") {
            return stem;
        }
    }
    name
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drive_unc_and_verbatim_paths() {
        for path in [
            r"C:\",
            "d:/work",
            r"\\Server\Share",
            "//server/share/x",
            r"\\?\C:\x",
            r"\\?\UNC\Host\Share\x",
        ] {
            assert!(is_absolute(path), "{path}");
        }
        for path in [
            "",
            "C:",
            "C:file",
            r"\file",
            "/file",
            r"\\server",
            r"\\?\C:x",
            r"\\.\COM1",
            r"\\?\Volume{x}",
        ] {
            assert!(!is_absolute(path), "{path}");
        }
        assert_eq!(strip_verbatim(r"\\?\C:\x"), r"C:\x");
        assert_eq!(strip_verbatim(r"\\?\UNC\Host\Share"), r"\\Host\Share");
        assert_eq!(strip_verbatim(r"\??\C:\x"), r"C:\x");
        assert_eq!(strip_verbatim(r"\??\UNC\Host\Share"), r"\\Host\Share");
        assert_eq!(strip_verbatim(r"\??\Volume{x}"), r"\??\Volume{x}");
        assert_eq!(
            strip_verbatim_path(std::path::PathBuf::from(r"\??\C:\Users\Demo\scoop")),
            std::path::PathBuf::from(r"C:\Users\Demo\scoop")
        );
        assert_eq!(
            strip_verbatim_path(std::path::PathBuf::from(r"\\?\C:\Users\demo\Desktop")),
            std::path::PathBuf::from(r"C:\Users\demo\Desktop")
        );
        assert_eq!(
            strip_verbatim_path(std::path::PathBuf::from(r"\\?\UNC\Host\Share\repo")),
            std::path::PathBuf::from(r"\\Host\Share\repo")
        );
        assert_eq!(
            strip_verbatim_path(std::path::PathBuf::from("/home/user/repo")),
            std::path::PathBuf::from("/home/user/repo")
        );
    }

    #[test]
    fn prefix_respects_boundaries_and_basenames_respect_both_separators() {
        assert!(starts_with(r"\\?\c:\Users\Demo\repo", "C:/USERS/demo/"));
        assert!(starts_with(r"\\Host\Share\repo", r"\\?\UNC\HOST\SHARE"));
        assert!(!starts_with(r"C:\workbench", "c:/work"));
        assert!(!starts_with(r"D:\work", "c:/work"));
        assert_eq!(
            executable_name(r"C:\Program Files/Git\bin\bash.EXE"),
            "bash"
        );
        assert_eq!(executable_name("/usr/bin/bash"), "bash");
        assert_eq!(executable_name("pwsh.cmd"), "pwsh.cmd");
    }
}
