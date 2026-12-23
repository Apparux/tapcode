//! Claude Code 的對話歷史：專案目錄（與它的 worktree）底下的逐字稿，檔首的工作目錄、時間與你的第一句話；
//! 以及最近用過的工作目錄（新增專案時建議的資料夾）。

use super::parse::Parser;
use crate::{
    harness::Head,
    history::{first_prompt, HEAD},
    native::{encode_cwd, modified_ms, session_uuid},
    transcript::{for_each_line, parse_timestamp},
};
use serde_json::Value;
use std::{
    fs::{self, File},
    io::{BufReader, Read},
    path::{Path, PathBuf},
};

/// 專案的逐字稿目錄，加上它底下各個 worktree 的（`.tap-code/worktrees/<名稱>` 與 Claude Code 自建或搬移的
/// `.claude/worktrees/<名稱>`，刪掉的也算：紀錄還在，仍可恢復）。Windows 路徑（如 `C:\…` 與 `c:\…`）不分磁碟代號與目錄大小寫比對。
fn project_dirs(root: &Path, project: &str) -> Vec<PathBuf> {
    let encoded = encode_cwd(project);
    let prefixes = [
        encode_cwd(&format!("{project}/.tap-code/worktrees/")),
        encode_cwd(&format!("{project}/.claude/worktrees/")),
    ];
    let case_insensitive = cfg!(windows) || crate::winpath::is_absolute(project);
    let mut directories = vec![root.join(&encoded)];
    if let Ok(entries) = fs::read_dir(root) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            let matches = if case_insensitive {
                name.eq_ignore_ascii_case(&encoded)
                    || prefixes.iter().any(|worktrees| {
                        name.get(..worktrees.len())
                            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(worktrees))
                    })
            } else {
                prefixes
                    .iter()
                    .any(|worktrees| name.starts_with(worktrees.as_str()))
            };
            if matches {
                let path = entry.path();
                if !directories.contains(&path) {
                    directories.push(path);
                }
            }
        }
    }
    directories
}

/// 要列的逐字稿與對話 ID：指定專案時只看該專案（與它的 worktree）的目錄，不然是全部。子代理的逐字稿在
/// 子目錄中，這裡只看目錄本身的檔案。
pub fn files(projects_dir: &Path, project: Option<&str>) -> Vec<(PathBuf, String)> {
    let directories = match project {
        Some(project) => project_dirs(projects_dir, project),
        None => fs::read_dir(projects_dir)
            .map(|entries| entries.flatten().map(|entry| entry.path()).collect())
            .unwrap_or_default(),
    };
    let mut files = Vec::new();
    for directory in directories {
        let Ok(entries) = fs::read_dir(&directory) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .extension()
                .is_none_or(|extension| extension != "jsonl")
            {
                continue;
            }
            if let Some(id) = path
                .file_stem()
                .and_then(|stem| stem.to_str())
                .and_then(session_uuid)
            {
                files.push((path, id));
            }
        }
    }
    files
}

/// 檔首：工作目錄、第一個時間與第一個真正的使用者提示詞（與逐字稿解析規則相同）。
pub fn head(path: &Path, len: u64) -> Head {
    let mut head = Head::default();
    let Ok(file) = File::open(path) else {
        return head;
    };
    let mut parser = Parser::new(None);
    let mut events = Vec::new();
    let _ = for_each_line(BufReader::new(file.take(HEAD)), HEAD as usize, |line| {
        let Ok(value) = serde_json::from_slice::<Value>(line) else {
            return true;
        };
        if head.cwd.is_none() {
            head.cwd = value["cwd"]
                .as_str()
                .filter(|cwd| !cwd.is_empty())
                .map(String::from);
        }
        if head.created_at.is_none() {
            head.created_at = value["timestamp"].as_str().and_then(parse_timestamp);
        }
        events.clear();
        parser.value(&value, &mut events);
        head.prompt = first_prompt(&events);
        head.prompt.is_none()
    });
    head.settled = head.prompt.is_some() || len >= HEAD;
    head
}

const FIRST_LINES: u64 = 256 * 1024;

/// 最近用過的工作目錄（新增專案時建議的資料夾）：每個專案目錄取最新的逐字稿，從檔首讀出工作目錄；
/// 時間取檔案修改時間。
pub fn recent_cwds(root: &Path) -> Vec<(String, u64)> {
    let mut found = Vec::new();
    for directory in fs::read_dir(root).into_iter().flatten().flatten() {
        let mut files = fs::read_dir(directory.path())
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let path = entry.path();
                if path
                    .extension()
                    .is_none_or(|extension| extension != "jsonl")
                {
                    return None;
                }
                let metadata = fs::metadata(&path).ok()?;
                metadata
                    .is_file()
                    .then(|| (modified_ms(&metadata).unwrap_or(0), path))
            })
            .collect::<Vec<_>>();
        files.sort_by(|a, b| b.0.cmp(&a.0));
        let Some(&(last_used, _)) = files.first() else {
            continue;
        };
        // 最新的檔案可能還沒有帶工作目錄的行，往前多看兩個。
        if let Some(cwd) = files.iter().take(3).find_map(|(_, path)| first_cwd(path)) {
            found.push((cwd, last_used));
        }
    }
    found
}

fn first_cwd(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut cwd = None;
    let _ = for_each_line(
        BufReader::new(file.take(FIRST_LINES)),
        FIRST_LINES as usize,
        |line| {
            cwd = serde_json::from_slice::<Value>(line)
                .ok()
                .and_then(|value| {
                    value["cwd"]
                        .as_str()
                        .filter(|cwd| !cwd.is_empty())
                        .map(String::from)
                });
            cwd.is_none()
        },
    );
    cwd
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_project_dirs_match_drive_case_variants_and_worktrees() {
        let dir = tempfile::tempdir().unwrap();
        let lower_main = dir.path().join("c--Users-demo-App");
        let lower_wt = dir
            .path()
            .join("c--Users-demo-App--tap-code-worktrees-feat1");
        let claude_wt = dir.path().join("c--Users-demo-App--claude-worktrees-feat2");
        let unrelated = dir.path().join("d--Other");
        for p in [&lower_main, &lower_wt, &claude_wt, &unrelated] {
            fs::create_dir_all(p).unwrap();
        }
        let found = project_dirs(dir.path(), r"C:\Users\demo\App");
        assert!(found.contains(&lower_main));
        assert!(found.contains(&lower_wt));
        assert!(found.contains(&claude_wt));
        assert!(!found.contains(&unrelated));
    }
}
