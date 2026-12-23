//! 從手機或電腦上傳給 CLI 看的檔案（截圖、日誌）：存進專案的 `.tap-code/uploads/`，
//! 輸入卡放上路徑，Claude Code 與 Codex 自己去讀。`.tap-code/` 裡放一個只有 `*` 的
//! .gitignore，整個資料夾不會出現在 git 狀態裡。

use anyhow::{bail, Context, Result};
use std::{
    borrow::Cow,
    fs::{self, OpenOptions},
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
};

/// 單一檔案的上限。
pub const LIMIT: usize = 25 * 1024 * 1024;
/// 上傳的檔案放在這裡；訊息裡的路徑可能帶 `@`（Claude Code 的引用）或 `./`／`.\`。
pub const DIR: &str = ".tap-code/uploads/";
const WIN_DIR: &str = r".tap-code\uploads\";
const IMAGE_EXTENSIONS: [&str; 5] = [".png", ".jpg", ".jpeg", ".gif", ".webp"];
const NAME_CHARS: usize = 60;

/// 存好的檔案：絕對路徑與相對專案目錄的路徑。
pub struct Saved {
    pub path: PathBuf,
    pub relative: String,
}

/// 一個字是上傳的圖片路徑時，傳回相對專案目錄的正斜線路徑（子目錄、`..` 不算；相容 Windows 反斜線寫法）。
pub fn image_path(word: &str) -> Option<Cow<'_, str>> {
    let word = word.trim_end_matches([',', '，', '。', ';', '；', ')', '）']);
    let path = word
        .strip_prefix('@')
        .unwrap_or(word)
        .trim_start_matches("./")
        .trim_start_matches(r".\");
    let (name, normalized) = if let Some(name) = path.strip_prefix(DIR) {
        (name, true)
    } else if let Some(name) = path.strip_prefix(WIN_DIR) {
        (name, false)
    } else {
        return None;
    };
    if name.is_empty()
        || name.contains('/')
        || name.contains('\\')
        || !IMAGE_EXTENSIONS
            .iter()
            .any(|extension| name.to_ascii_lowercase().ends_with(extension))
    {
        return None;
    }
    Some(if normalized {
        Cow::Borrowed(path)
    } else {
        Cow::Owned(format!("{DIR}{name}"))
    })
}

/// 訊息裡引用的上傳圖片，照出現的順序。
pub fn image_paths(text: &str) -> Vec<Cow<'_, str>> {
    if !text.contains(DIR) && !text.contains(WIN_DIR) {
        return Vec::new();
    }
    text.split_whitespace().filter_map(image_path).collect()
}

/// 訊息顯示用的文字：拿掉上傳的圖片路徑（改成縮圖），其他文字不動。
pub fn strip_images(text: &str) -> String {
    if !text.contains(DIR) && !text.contains(WIN_DIR) {
        return text.to_string();
    }
    text.lines()
        .map(|line| {
            line.split(' ')
                .filter(|word| image_path(word).is_none())
                .collect::<Vec<_>>()
                .join(" ")
                .trim_end()
                .to_string()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn save(project: &Path, name: &str, bytes: &[u8]) -> Result<Saved> {
    if bytes.is_empty() {
        bail!("文件是空的");
    }
    if bytes.len() > LIMIT {
        bail!("文件超过 {} MB", LIMIT / 1024 / 1024);
    }
    let root = project.join(".tap-code");
    let directory = root.join("uploads");
    fs::create_dir_all(&directory).context("无法在项目里建立上传目录")?;
    let ignore = root.join(".gitignore");
    if !ignore.exists() {
        fs::write(&ignore, "# Tap-Code 上传给 CLI 的文件，不进版本控制\n*\n")?;
    }
    let (stem, extension) = split(name);
    let tag = uuid::Uuid::new_v4().simple().to_string();
    for length in [6, 12, 32] {
        let file = match &extension {
            Some(extension) => format!("{stem}-{}.{extension}", &tag[..length]),
            None => format!("{stem}-{}", &tag[..length]),
        };
        let path = directory.join(&file);
        // create_new：同名時換一個更長的標記，不覆蓋既有檔案。
        match OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(mut handle) => {
                handle.write_all(bytes)?;
                return Ok(Saved {
                    path,
                    relative: format!(".tap-code/uploads/{file}"),
                });
            }
            Err(error) if error.kind() == ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error.into()),
        }
    }
    bail!("无法保存文件")
}

/// 檔名只留字母、數字、中日韓文字與 `-_.`，空白換成 `-`（路徑放進訊息裡不必加引號）。
pub(crate) fn split(name: &str) -> (String, Option<String>) {
    let name = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let (stem, extension) = match name.rsplit_once('.') {
        Some((stem, extension))
            if !stem.is_empty()
                && !extension.is_empty()
                && extension.len() <= 8
                && extension.chars().all(|c| c.is_ascii_alphanumeric()) =>
        {
            (stem, Some(extension.to_ascii_lowercase()))
        }
        _ => (name, None),
    };
    let mut clean = String::new();
    for character in stem.chars() {
        if character.is_alphanumeric() || matches!(character, '-' | '_' | '.') {
            clean.push(character);
        } else if !clean.ends_with('-') {
            clean.push('-');
        }
    }
    let clean = clean
        .trim_matches(['-', '.'])
        .chars()
        .take(NAME_CHARS)
        .collect::<String>();
    (
        if clean.is_empty() {
            "file".into()
        } else {
            clean
        },
        extension,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_into_an_ignored_project_folder_with_safe_names() {
        let project = tempfile::tempdir().unwrap();
        let first = save(project.path(), "../我的 截图 (1).PNG", b"png").unwrap();
        assert!(first.relative.starts_with(".tap-code/uploads/我的-截图-1-"));
        assert!(first.relative.ends_with(".png"));
        assert_eq!(fs::read(&first.path).unwrap(), b"png");
        assert_eq!(first.path, project.path().join(&first.relative));
        let ignore = fs::read_to_string(project.path().join(".tap-code/.gitignore")).unwrap();
        assert!(ignore.lines().any(|line| line == "*"));
        let second = save(project.path(), "../我的 截图 (1).PNG", b"png").unwrap();
        assert_ne!(first.path, second.path);
        assert!(save(project.path(), "a.txt", b"").is_err());
        let odd = save(project.path(), "   ", b"x").unwrap();
        assert!(odd.relative.starts_with(".tap-code/uploads/file-"));
        let dotted = save(project.path(), ".env", b"x").unwrap();
        assert!(dotted.relative.starts_with(".tap-code/uploads/env-"));
        assert_eq!(
            image_path(r"@.\.tap-code\uploads\shot-123abc.png").as_deref(),
            Some(".tap-code/uploads/shot-123abc.png")
        );
        assert_eq!(
            strip_images(r"请看 .tap-code\uploads\shot-123abc.png 这张图"),
            "请看 这张图"
        );
        assert!(image_path(r".tap-code\uploads\sub\shot-123abc.png").is_none());
    }
}
