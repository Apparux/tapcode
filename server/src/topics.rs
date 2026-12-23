//! 會話的對話主題：CLI 給對話取的標題（Claude Code 的 ai-title、Codex 的對話名稱，見 usage.rs），
//! 還沒有標題時用你的第一句話。背景每 20 秒更新一次，有變化才寫入並通知各頁面。
//! 只讀 CLI 自己的紀錄，不改任何檔案。

use crate::{
    harness::Harness,
    transcript::{for_each_line, Event, LINE_LIMIT},
    usage, AppState,
};
use std::{
    collections::HashMap,
    fs::File,
    io::BufReader,
    path::Path,
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};
use tokio::sync::Notify;

const EVERY: Duration = Duration::from_secs(20);
/// 主題最多幾個字。
const TOPIC_CHARS: usize = 60;
/// 找第一句話時最多讀幾行。
const HEAD_LINES: usize = 4000;

/// 會話剛啟動時叫背景工作馬上跑一輪（接著之前的對話時紀錄已經在了）。
pub fn kick() {
    signal().notify_one();
}

fn signal() -> &'static Notify {
    static SIGNAL: OnceLock<Notify> = OnceLock::new();
    SIGNAL.get_or_init(Notify::new)
}

pub fn spawn(state: Arc<AppState>) {
    // 第一句話不會變：找到後記住，之後只查還沒有的。
    let prompts = Arc::new(Mutex::new(HashMap::new()));
    tokio::spawn(async move {
        loop {
            let state = Arc::clone(&state);
            let prompts = Arc::clone(&prompts);
            let _ = tokio::task::spawn_blocking(move || update(&state, &prompts)).await;
            tokio::select! {
                _ = tokio::time::sleep(EVERY) => {}
                _ = signal().notified() => {}
            }
        }
    });
}

fn update(state: &AppState, prompts: &Mutex<HashMap<String, String>>) {
    let Ok(targets) = state.sessions.topic_targets() else {
        return;
    };
    if targets.is_empty() {
        return;
    }
    let native = &state.sessions.native;
    let wanted = targets
        .iter()
        .filter_map(|target| {
            Some((
                native.harness(&target.agent)?.id(),
                target.agent_session_id.clone(),
            ))
        })
        .collect::<Vec<_>>();
    let titles = usage::conversation_titles(
        &native.harnesses,
        &wanted,
        crate::storage::now(),
        &state.usage,
    );
    let Ok(mut prompts) = prompts.lock() else {
        return;
    };
    for target in targets {
        let Some(harness) = native.harness(&target.agent) else {
            continue;
        };
        let id = &target.agent_session_id;
        let topic = titles
            .get(&(harness.id(), id.clone()))
            .cloned()
            .or_else(|| {
                if let Some(prompt) = prompts.get(id) {
                    return Some(prompt.clone());
                }
                let path = harness.find(id, target.project.as_deref())?;
                let prompt = first_prompt(&path, harness, target.project.clone())?;
                prompts.insert(id.clone(), prompt.clone());
                Some(prompt)
            });
        // 讀不到主題時保留原本的，不清掉。
        let Some(topic) = topic.map(|topic| short(&topic)) else {
            continue;
        };
        if target.topic.as_deref() != Some(topic.as_str()) {
            let _ = state.sessions.set_topic(&target.id, Some(&topic));
        }
    }
}

/// 紀錄裡你的第一句話（不含斜杠命令與 CLI 自己注入的內容）。
pub fn first_prompt(path: &Path, harness: &dyn Harness, cwd: Option<String>) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut parser = harness.parser(cwd);
    let mut found = None;
    let mut lines = 0;
    let mut events = Vec::new();
    for_each_line(BufReader::new(file), LINE_LIMIT, |raw| {
        lines += 1;
        events.clear();
        parser.parse_line(raw, &mut events);
        found = events.iter().find_map(|event| match event {
            Event::User { text, .. } if !text.trim().is_empty() => Some(text.trim().to_string()),
            _ => None,
        });
        found.is_none() && lines < HEAD_LINES
    })
    .ok()?;
    found
}

/// 第一行、合併空白，最多 `TOPIC_CHARS` 個字。
pub fn short(text: &str) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if line.chars().count() <= TOPIC_CHARS {
        return line;
    }
    let mut cut = line.chars().take(TOPIC_CHARS - 1).collect::<String>();
    cut.push('…');
    cut
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_prompt_skips_commands_and_short_keeps_one_line() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("x.jsonl");
        std::fs::write(
            &path,
            concat!(
                r#"{"type":"user","uuid":"u0","timestamp":"2026-10-15T00:00:00Z","message":{"role":"user","content":"<command-name>/model</command-name><command-args>opus</command-args>"}}"#,
                "\n",
                r#"{"type":"user","uuid":"u1","timestamp":"2026-10-15T00:00:01Z","message":{"role":"user","content":"  修复登录页在手机上\n键盘遮挡的问题  "}}"#,
                "\n",
            ),
        )
        .unwrap();
        assert_eq!(
            first_prompt(
                &path,
                &crate::harness::claude::Claude::new(Path::new("/nonexistent")),
                None
            )
            .as_deref()
            .map(short),
            Some("修复登录页在手机上".to_string())
        );
        let long = "长".repeat(80);
        assert_eq!(short(&long).chars().count(), TOPIC_CHARS);
        assert!(short(&long).ends_with('…'));
    }
}
