//! 影子倉庫與本機檔名的比較，以及 Windows 名稱與目錄樹的預檢。
//! Linux 的倉庫名稱仍保留原始位元組；Windows 依 NTFS 規則以 UTF-16 無損往返，不做 NFC／NFD 正規化。
use std::borrow::Cow;
use std::collections::HashMap;

#[cfg(unix)]
fn nfc(name: &str) -> Cow<'_, str> {
    icu_normalizer::ComposingNormalizerBorrowed::new_nfc().normalize(name)
}

#[cfg(not(unix))]
fn nfc(name: &str) -> Cow<'_, str> {
    Cow::Borrowed(name)
}

fn repo_name(name: &str, compose: bool) -> Cow<'_, str> {
    if compose {
        nfc(name)
    } else {
        Cow::Borrowed(name)
    }
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn on_host(name: &str) -> Cow<'_, str> {
    repo_name(name, cfg!(target_os = "macos"))
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn folded(path: &str) -> String {
    on_host(&path.to_lowercase()).into_owned()
}

/// 要精確找到磁碟拼法，不可將大小寫不同的真正改名當成同一項。
#[cfg(any(target_os = "macos", all(test, unix)))]
pub(super) fn native_spelling<'a>(
    wanted: &str,
    names: impl Iterator<Item = &'a str>,
) -> Result<Option<&'a str>, ()> {
    let key = nfc(wanted);
    let mut matches = names.filter(|name| nfc(name) == key);
    let first = matches.next();
    if matches.next().is_some() {
        Err(())
    } else {
        Ok(first)
    }
}

#[cfg_attr(not(unix), allow(dead_code))]
pub(super) fn same_spelling(a: &str, b: &str) -> bool {
    on_host(a) == on_host(b)
}

#[derive(Default)]
#[cfg_attr(not(unix), allow(dead_code))]
pub(super) struct Names(HashMap<String, String>);

#[cfg_attr(not(unix), allow(dead_code))]
impl Names {
    /// 也比對子目錄的名稱。`café/a` 和 `cafe\u{301}/b` 不能合併成同一個目錄。
    pub(super) fn insert(
        &mut self,
        path: &str,
        compose: bool,
        ignore_case: bool,
    ) -> Result<(), String> {
        for end in path
            .match_indices('/')
            .map(|(i, _)| i)
            .chain(std::iter::once(path.len()))
        {
            let name = &path[..end];
            let key = if ignore_case {
                repo_name(&name.to_lowercase(), compose).into_owned()
            } else {
                repo_name(name, compose).into_owned()
            };
            match self.0.entry(key) {
                std::collections::hash_map::Entry::Vacant(entry) => {
                    entry.insert(name.to_owned());
                }
                std::collections::hash_map::Entry::Occupied(entry) if entry.get() != name => {
                    let other = entry.get();
                    return Err(if compose && nfc(name) == nfc(other) {
                        format!("文件名冲突：{name} 与 {other} 同名，仅字符写法不同")
                    } else {
                        format!("大小写冲突：{path}")
                    });
                }
                _ => (),
            }
        }
        Ok(())
    }
}

/// 把控制字元轉成可見的跳脫寫法（其餘正常字元與中文原樣保留），供錯誤訊息顯示。
pub(super) fn escape_visible(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for ch in path.chars() {
        if ch.is_control() {
            let code = ch as u32;
            if code <= 0xFF {
                use std::fmt::Write;
                let _ = write!(out, "\\x{code:02X}");
            } else {
                use std::fmt::Write;
                let _ = write!(out, "\\u{{{code:X}}}");
            }
        } else {
            out.push(ch);
        }
    }
    out
}

/// 無法解成有效 UTF-8 的位元組路徑也轉成可見跳脫字串。
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) fn escape_visible_bytes(raw: &[u8]) -> String {
    match std::str::from_utf8(raw) {
        Ok(s) => escape_visible(s),
        Err(_) => {
            let mut out = String::with_capacity(raw.len());
            let mut rest = raw;
            while !rest.is_empty() {
                match std::str::from_utf8(rest) {
                    Ok(valid) => {
                        out.push_str(&escape_visible(valid));
                        break;
                    }
                    Err(err) => {
                        let (good, bad) = rest.split_at(err.valid_up_to());
                        if let Ok(valid) = std::str::from_utf8(good) {
                            out.push_str(&escape_visible(valid));
                        }
                        let skip = err.error_len().unwrap_or(bad.len());
                        for &b in &bad[..skip] {
                            use std::fmt::Write;
                            let _ = write!(out, "\\x{b:02X}");
                        }
                        rest = &bad[skip..];
                    }
                }
            }
            out
        }
    }
}

/// Windows NTFS 單字元 ordinal 大寫對照（近似 `$UpCase`）：逐碼位只做 1-to-1 大寫轉換，不做 `ß` → `SS`
/// 之類的多字元展開，也不做 NFC／NFD 正規化。
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) fn windows_ordinal_key(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for ch in name.chars() {
        let mut upper = ch.to_uppercase();
        let first = upper.next().unwrap_or(ch);
        if upper.next().is_none() {
            out.push(first);
        } else {
            out.push(ch);
        }
    }
    out
}

/// 檢查這一段是不是 `.git` 或 `.gitmodules` 的 NTFS 8.3 短名稱別名（例如 `GIT~1`、`GITMOD~1`），
/// 與 Git 的 `core.protectNTFS` 規則一致。
fn is_ntfs_dotgit_alias(segment: &str) -> bool {
    let base = segment.split('.').next().unwrap_or(segment);
    let Some((stem, digits)) = base.split_once('~') else {
        return false;
    };
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let up = stem.to_ascii_uppercase();
    // `.git` 的 8.3 短名是 `GIT~1`（`GI~1`…`GIT~99999`，或 NTFS 雜湊短名 `GI<4 hex>~1`）；
    // `.gitmodules` 是 `GITMOD~1`（前 1–6 字 `GI`..`GITMOD`）。
    matches!(up.as_str(), "GI" | "GIT" | "GITM" | "GITMO" | "GITMOD")
        || (up.len() == 6 && up.starts_with("GI") && up[2..].bytes().all(|b| b.is_ascii_hexdigit()))
}

/// Windows 單一路徑段是否為保留裝置名（含大小寫、副檔名、副檔名前的尾端空白，以及上標 `¹²³` 變體，
/// 並涵蓋 `CONIN$`、`CONOUT$`）。
fn is_windows_reserved_device(segment: &str) -> bool {
    // 去掉第一個 `.` 與後面的副檔名，再去掉點前的空白（Win32 對 `CON .txt` 也當成裝置名）。
    let stem = segment
        .split('.')
        .next()
        .unwrap_or(segment)
        .trim_end_matches(' ');
    let upper = stem.to_uppercase();
    if matches!(
        upper.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) {
        return true;
    }
    if let Some(rest) = upper
        .strip_prefix("COM")
        .or_else(|| upper.strip_prefix("LPT"))
    {
        let mut chars = rest.chars();
        if let (Some(ch), None) = (chars.next(), chars.next()) {
            return matches!(ch, '1'..='9' | '\u{00B9}' | '\u{00B2}' | '\u{00B3}');
        }
    }
    false
}

/// 檢查單一路徑段在 Windows 上是否合法。
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) fn windows_segment_valid(segment: &str) -> bool {
    if segment.is_empty() || segment == "." || segment == ".." {
        return false;
    }
    if segment.ends_with('.') || segment.ends_with(' ') {
        return false;
    }
    if segment.chars().any(|ch| {
        ch.is_control() || matches!(ch, '<' | '>' | ':' | '"' | '|' | '?' | '*' | '\\' | '/')
    }) {
        return false;
    }
    if is_windows_reserved_device(segment) {
        return false;
    }
    let lower = segment.to_ascii_lowercase();
    if lower == ".git"
        || lower == ".gitmodules"
        || lower.starts_with(".tap-pool-")
        || is_ntfs_dotgit_alias(segment)
    {
        return false;
    }
    true
}

/// 檢查一條原始位元組 Git 路徑在 Windows 上是否可無損往返 UTF-16 且各段合規。
/// 違規時回「Windows 不支持此文件名：<路徑>」（控制字元以可見跳脫顯示）。
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) fn validate_windows_path(raw: &[u8]) -> Result<String, String> {
    let invalid = || format!("Windows 不支持此文件名：{}", escape_visible_bytes(raw));
    let path = std::str::from_utf8(raw).map_err(|_| invalid())?;
    if path.is_empty() || path.starts_with('/') || path.ends_with('/') {
        return Err(invalid());
    }
    // 任何有效 UTF-8 字串都可無損轉成 UTF-16 再還原，確認無空段或非法字元即可。
    for segment in path.split('/') {
        if !windows_segment_valid(segment) {
            return Err(invalid());
        }
    }
    Ok(path.to_owned())
}

/// 整棵待展開的 Git 樹在 Windows 上的名稱與衝突預檢：
/// 1. 拒絕符號連結（`120000`）、子模組（`160000`）與非普通檔案；
/// 2. 逐段檢查保留裝置名（含 `¹²³` 與 `CONIN$`/`CONOUT$`）、非法字元、冒號／ADS、控制字元、尾端點與空白、`.git` 及其 8.3 別名；
/// 3. 同一層拒絕僅大小寫不同（Windows ordinal，不做 NFC／NFD 正規化）或檔案與目錄同名的項目。
#[derive(Default)]
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) struct WindowsTreeValidator {
    /// 每個已見路徑（含各層父目錄）的 ordinal 大寫鍵 -> `(原始拼法, 是否為目錄)`。
    seen: HashMap<String, (String, bool)>,
    /// 所有通過預檢的檔案相對路徑（供 checkout 後逐一核對磁碟長名稱與 file ID）。
    files: Vec<String>,
}

impl WindowsTreeValidator {
    #[cfg_attr(not(windows), allow(dead_code))]
    pub(super) fn push(&mut self, mode: &str, raw_path: &[u8]) -> Result<(), String> {
        if mode == "120000" {
            return Err(format!(
                "Windows 不支持符号链接：{}",
                escape_visible_bytes(raw_path)
            ));
        }
        if mode == "160000" {
            return Err(format!(
                "共享文件夹不支持子模块：{}",
                escape_visible_bytes(raw_path)
            ));
        }
        if mode != "100644" && mode != "100755" {
            return Err(format!(
                "Windows 不支持此文件类型（{mode}）：{}",
                escape_visible_bytes(raw_path)
            ));
        }
        let path = validate_windows_path(raw_path)?;
        let boundaries: Vec<usize> = path
            .match_indices('/')
            .map(|(i, _)| i)
            .chain(std::iter::once(path.len()))
            .collect();
        for (idx, end) in boundaries.iter().copied().enumerate() {
            let prefix = &path[..end];
            let is_dir = idx + 1 < boundaries.len();
            let key = windows_ordinal_key(prefix);
            match self.seen.get(&key) {
                None => {
                    self.seen.insert(key, (prefix.to_owned(), is_dir));
                }
                Some((existing, existing_dir)) => {
                    if *existing != prefix {
                        return Err(format!("大小写冲突：{path}"));
                    }
                    if *existing_dir != is_dir {
                        return Err(format!("路径与同名目录冲突：{path}"));
                    }
                }
            }
        }
        self.files.push(path);
        Ok(())
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub(super) fn into_files(self) -> Vec<String> {
        self.files
    }
}

/// 解析 `git ls-tree -r -z --full-tree <rev>` 的輸出並以 [`WindowsTreeValidator`] 逐筆檢查，
/// 通過時回傳所有檔案的正規相對路徑清單。
#[cfg_attr(not(windows), allow(dead_code))]
pub(super) fn validate_windows_ls_tree(raw: &[u8]) -> Result<Vec<String>, String> {
    let mut validator = WindowsTreeValidator::default();
    for record in raw.split(|&b| b == 0) {
        if record.is_empty() {
            continue;
        }
        // 格式：`<mode> <type> <oid>\t<path>`
        let Some(tab) = record.iter().position(|&b| b == b'\t') else {
            return Err("无法解析共享文件夹的文件清单".into());
        };
        let header = std::str::from_utf8(&record[..tab])
            .map_err(|_| "无法解析共享文件夹的文件清单".to_string())?;
        let mode = header.split_whitespace().next().unwrap_or("");
        let path = &record[tab + 1..];
        validator.push(mode, path)?;
    }
    Ok(validator.into_files())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn snapshot_names_are_nfc_only_under_the_mac_policy() {
        let raw = "u\u{308}ber/cafe\u{301}-n\u{303}.txt";
        assert_eq!(repo_name(raw, true), "über/café-ñ.txt");
        assert_eq!(repo_name(raw, false).as_bytes(), raw.as_bytes());
    }

    #[cfg(unix)]
    #[test]
    fn matching_keeps_the_native_spelling_and_distinguishes_a_case_rename() {
        let native = "cafe\u{301}.txt";
        assert_eq!(
            native_spelling("café.txt", [native, "Café.txt"].into_iter()),
            Ok(Some(native))
        );
        assert_eq!(native_spelling("Café.txt", [native].into_iter()), Ok(None));
        assert!(native_spelling("café.txt", [native, "café.txt"].into_iter()).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn conflicts_report_unicode_and_case_separately_including_directories() {
        let mut names = Names::default();
        names.insert("café/one.txt", true, true).unwrap();
        assert_eq!(
            names.insert("cafe\u{301}/two.txt", true, true).unwrap_err(),
            "文件名冲突：cafe\u{301} 与 café 同名，仅字符写法不同"
        );
        assert_eq!(
            names.insert("Café/two.txt", true, true).unwrap_err(),
            "大小写冲突：Café/two.txt"
        );
        let mut linux = Names::default();
        linux.insert("café/a", false, true).unwrap();
        linux.insert("cafe\u{301}/b", false, true).unwrap();
    }

    #[test]
    fn windows_names_reject_reserved_devices_superscripts_ads_trailing_and_controls() {
        for bad in [
            "CON",
            "con.txt",
            "PRN.tar.gz",
            "aux",
            "NUL .txt",
            "com1",
            "COM9.log",
            "lpt1",
            "LPT9.bin",
            "COM\u{00B9}",
            "com\u{00B2}.txt",
            "LPT\u{00B3}.log",
            "CONIN$",
            "conout$.txt",
            "dir/a.",
            "dir/a ",
            "a:stream",
            "C:foo",
            "a<b.txt",
            "a>b.txt",
            "a\"b.txt",
            "a|b.txt",
            "a?b.txt",
            "a*b.txt",
            "a\\b.txt",
            "a\x01b.txt",
            ".git/config",
            ".GIT/HEAD",
            ".gitmodules",
            "GIT~1/config",
            "gitmod~1",
            ".tap-pool-tmp",
            "dir/.TAP-POOL-1",
        ] {
            let err = validate_windows_path(bad.as_bytes()).unwrap_err();
            assert!(
                err.starts_with("Windows 不支持此文件名："),
                "{bad} -> {err}"
            );
        }
        // 控制字元必須以可見跳脫顯示。
        let ctrl_err = validate_windows_path(b"bad\x07name.txt").unwrap_err();
        assert_eq!(ctrl_err, "Windows 不支持此文件名：bad\\x07name.txt");
        // 非法 UTF-8 位元組必須被拒並跳脫顯示。
        let non_utf8 = validate_windows_path(b"dir/\xffbad").unwrap_err();
        assert_eq!(non_utf8, "Windows 不支持此文件名：dir/\\xFFbad");

        // 合法檔名：含中文、空白、`.gitattributes`、`COM0`、`COM10`、`con1.txt`。
        for good in [
            "README.md",
            ".gitattributes",
            "说明 文件.txt",
            "src/COM0.rs",
            "src/COM10.rs",
            "src/con1.txt",
            "src/cafe\u{301}.txt",
            "src/café.txt",
        ] {
            assert!(validate_windows_path(good.as_bytes()).is_ok(), "{good}");
        }
    }

    #[test]
    fn windows_tree_validator_handles_ordinal_case_and_preserves_nfc_nfd_distinction() {
        let mut v = WindowsTreeValidator::default();
        v.push("100644", "café.txt".as_bytes()).unwrap();
        // Windows 不做 NFC／NFD 正規化，兩者可並存。
        v.push("100644", "cafe\u{301}.txt".as_bytes()).unwrap();
        // 單字元 ordinal 不把 `ß` 展開成 `SS`。
        v.push("100644", "straße.txt".as_bytes()).unwrap();
        v.push("100644", "STRASSE.txt".as_bytes()).unwrap();
        // 同層大小寫衝突（含子目錄）必須拒絕。
        v.push("100644", b"Dir/a.txt").unwrap();
        assert_eq!(
            v.push("100644", b"dir/b.txt").unwrap_err(),
            "大小写冲突：dir/b.txt"
        );
        assert_eq!(
            v.push("100644", b"Dir/A.TXT").unwrap_err(),
            "大小写冲突：Dir/A.TXT"
        );
        // 符號連結與子模組必須拒絕。
        assert!(v.push("120000", b"link").unwrap_err().contains("符号链接"));
        assert!(v.push("160000", b"sub").unwrap_err().contains("子模块"));
    }

    #[test]
    fn windows_ls_tree_parser_validates_nul_delimited_records() {
        let ok = b"100644 blob 0123456789abcdef0123456789abcdef01234567\ta/b.txt\0100755 blob 0123456789abcdef0123456789abcdef01234567\ta/run.sh\0";
        assert_eq!(
            validate_windows_ls_tree(ok).unwrap(),
            vec!["a/b.txt".to_string(), "a/run.sh".to_string()]
        );

        let bad = b"100644 blob 0123456789abcdef0123456789abcdef01234567\tdir/COM\xc2\xb9.txt\0";
        assert!(validate_windows_ls_tree(bad)
            .unwrap_err()
            .starts_with("Windows 不支持此文件名："));
    }
}
