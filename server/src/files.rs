//! 專案檔案清單（唯讀）：右側「文件」的檔案樹與搜尋都用這一份，前端拿到整份清單後在本機
//! 建樹、搜尋，打字時不必再問後端。
//! - git 倉庫用 `git ls-files`：已追蹤的檔案加上沒被 ignore 的新檔，和編輯器的檔案樹一致；
//!   工作目錄裡已刪掉的檔案、子模組與內嵌的其他倉庫不列。
//! - 不是倉庫時有限度地走目錄：略過 node_modules、target、.git 這類依賴、產物與快取目錄，
//!   不跟隨指向目錄的符號連結，檔案數、目錄數、深度與時間都有上限。

use crate::git::git;
use anyhow::{bail, Result};
use serde::Serialize;
use std::{
    collections::{HashSet, VecDeque},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// 最多列出幾個檔案（前端一次拿整份清單，所以要有上限）。
pub const FILE_LIMIT: usize = 20_000;
/// 不是倉庫時最多走進幾個目錄、多深、花多久。
const DIR_LIMIT: usize = 4_000;
const DEPTH_LIMIT: usize = 16;
const WALK_BUDGET: Duration = Duration::from_millis(1500);
/// 走目錄時略過的目錄：版本控制、依賴、建置產物與各種快取。
const SKIP_DIRS: &[&str] = &[
    ".git",
    ".hg",
    ".svn",
    "node_modules",
    "bower_components",
    "target",
    "dist",
    "build",
    "out",
    "coverage",
    "__pycache__",
    "venv",
    ".venv",
    ".tox",
    ".mypy_cache",
    ".pytest_cache",
    ".ruff_cache",
    ".cache",
    ".next",
    ".nuxt",
    ".svelte-kit",
    ".turbo",
    ".parcel-cache",
    ".gradle",
    ".idea",
    ".terraform",
    ".yarn",
    ".pnpm-store",
    ".npm",
    ".cargo",
    ".rustup",
    ".local",
    ".Trash",
    "Pods",
    "DerivedData",
];

#[derive(Serialize, Debug, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Listing {
    /// 清單來自 git（遵守 .gitignore）。
    pub repo: bool,
    /// 相對專案目錄、以 `/` 分隔的路徑，依字典序排列。
    pub files: Vec<String>,
    /// 超過上限，只列出一部分（淺層的檔案優先）。
    pub truncated: bool,
}

pub async fn list(dir: &Path) -> Result<Listing> {
    if let Some(listing) = from_git(dir).await {
        // 專案目錄被上層倉庫整個 ignore 時 git 什麼都不列，改走目錄。
        if !listing.files.is_empty() {
            return Ok(listing);
        }
    }
    let dir = dir.to_path_buf();
    tokio::task::spawn_blocking(move || walk(&dir, FILE_LIMIT)).await?
}

/// 不是倉庫（或 git 不能用）時是 None。
async fn from_git(dir: &Path) -> Option<Listing> {
    // --stage 帶出檔案模式，才能略過子模組（160000）；衝突中的檔案會出現好幾次。
    let staged = git(dir, &["ls-files", "-z", "--cached", "--stage"])
        .await
        .ok()?;
    let others = git(dir, &["ls-files", "-z", "--others", "--exclude-standard"])
        .await
        .unwrap_or_default();
    let deleted = git(dir, &["ls-files", "-z", "--deleted"])
        .await
        .unwrap_or_default();
    let deleted: HashSet<&[u8]> = deleted
        .split(|byte| *byte == 0)
        .filter(|path| !path.is_empty())
        .collect();
    let mut files: Vec<String> = staged
        .split(|byte| *byte == 0)
        .filter_map(|record| {
            // <模式> <物件> <階段>\t<路徑>
            let tab = record.iter().position(|byte| *byte == b'\t')?;
            (!record.starts_with(b"160000 ")).then(|| &record[tab + 1..])
        })
        .chain(others.split(|byte| *byte == 0))
        // 結尾是 / 的是內嵌的另一個倉庫（--others 只列到它的目錄），不是檔案。
        .filter(|path| !path.is_empty() && !path.ends_with(b"/") && !deleted.contains(path))
        .filter_map(|path| std::str::from_utf8(path).ok().map(str::to_owned))
        .collect();
    files.sort();
    files.dedup();
    let truncated = keep_shallow(&mut files, FILE_LIMIT);
    Some(Listing {
        repo: true,
        files,
        truncated,
    })
}

/// 超過上限時留下最淺的那些（樹的上層完整），再依字典序排回來。
fn keep_shallow(files: &mut Vec<String>, limit: usize) -> bool {
    if files.len() <= limit {
        return false;
    }
    let depth = |path: &str| path.bytes().filter(|byte| *byte == b'/').count();
    files.sort_by(|a, b| depth(a).cmp(&depth(b)).then_with(|| a.cmp(b)));
    files.truncate(limit);
    files.sort();
    true
}

/// 逐層走目錄（先淺後深），名稱不是 UTF-8 的檔案略過（前端無法再用路徑打開它）。
fn walk(root: &Path, limit: usize) -> Result<Listing> {
    if !root.is_dir() {
        bail!("项目目录不存在");
    }
    let started = Instant::now();
    let mut files = Vec::new();
    let mut truncated = false;
    let mut visited = 0;
    let mut queue: VecDeque<(PathBuf, String, usize)> =
        VecDeque::from([(root.to_path_buf(), String::new(), 0)]);
    'walk: while let Some((path, prefix, depth)) = queue.pop_front() {
        if visited >= DIR_LIMIT || started.elapsed() > WALK_BUDGET {
            truncated = true;
            break;
        }
        visited += 1;
        let Ok(entries) = std::fs::read_dir(&path) else {
            continue;
        };
        let mut entries: Vec<_> = entries.flatten().collect();
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let Ok(name) = entry.file_name().into_string() else {
                continue;
            };
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            let relative = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            if kind.is_dir() {
                if SKIP_DIRS.contains(&name.as_str()) {
                    continue;
                }
                if depth + 1 >= DEPTH_LIMIT {
                    truncated = true;
                    continue;
                }
                queue.push_back((entry.path(), relative, depth + 1));
            } else if kind.is_file() || (kind.is_symlink() && entry.path().is_file()) {
                if files.len() >= limit {
                    truncated = true;
                    break 'walk;
                }
                files.push(relative);
            }
        }
    }
    files.sort();
    Ok(Listing {
        repo: false,
        files,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, process::Command};

    fn run(dir: &Path, args: &[&str]) {
        assert!(Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .status()
            .unwrap()
            .success());
    }

    fn touch(dir: &Path, path: &str) {
        let path = dir.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "x\n").unwrap();
    }

    #[tokio::test]
    async fn lists_a_repository_like_the_editor_tree() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        run(dir, &["init", "-q", "-b", "main"]);
        for path in [
            ".gitignore",
            "README.md",
            "src/main.rs",
            "src/old.rs",
            "docs/a b.md",
        ] {
            touch(dir, path);
        }
        fs::write(dir.join(".gitignore"), "dist/\n*.log\n").unwrap();
        run(dir, &["add", "."]);
        run(dir, &["commit", "-q", "-m", "init"]);
        // 新檔要列，被 ignore 的與已刪掉的不列。
        touch(dir, "src/new.rs");
        touch(dir, "vendor/lib/inner.rs");
        run(&dir.join("vendor/lib"), &["init", "-q"]);
        touch(dir, "dist/bundle.js");
        touch(dir, "debug.log");
        fs::remove_file(dir.join("src/old.rs")).unwrap();
        let listing = list(dir).await.unwrap();
        assert!(listing.repo && !listing.truncated);
        assert_eq!(
            listing.files,
            [
                ".gitignore",
                "README.md",
                "docs/a b.md",
                "src/main.rs",
                "src/new.rs"
            ]
        );
        // 專案是倉庫裡的子目錄：路徑相對這個子目錄。
        let listing = list(&dir.join("src")).await.unwrap();
        assert_eq!(listing.files, ["main.rs", "new.rs"]);
    }

    #[tokio::test]
    async fn walks_a_plain_directory_within_limits() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        for path in [
            "index.html",
            "notes/plan.md",
            "node_modules/pkg/index.js",
            "target/debug/app",
            ".git/config",
            ".github/workflows/ci.yml",
            "a/b/c/deep.txt",
        ] {
            touch(dir, path);
        }
        let listing = list(dir).await.unwrap();
        assert!(!listing.repo && !listing.truncated);
        assert_eq!(
            listing.files,
            [
                ".github/workflows/ci.yml",
                "a/b/c/deep.txt",
                "index.html",
                "notes/plan.md"
            ]
        );
        // 超過上限時先留淺層的檔案。
        let listing = walk(dir, 2).unwrap();
        assert!(listing.truncated);
        assert_eq!(listing.files, ["index.html", "notes/plan.md"]);
        assert!(list(&dir.join("missing")).await.is_err());
    }

    #[test]
    fn keeps_the_shallow_part_of_a_long_list() {
        let mut files: Vec<String> = ["a/b/c.txt", "a/x.txt", "z.txt", "b/y.txt"]
            .map(String::from)
            .to_vec();
        files.sort();
        assert!(keep_shallow(&mut files, 3));
        assert_eq!(files, ["a/x.txt", "b/y.txt", "z.txt"]);
        assert!(!keep_shallow(&mut files, 3));
    }
}
