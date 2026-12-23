//! 以原生背景任務識別碼配對命令與完成通知，交給共用的背景命令清單顯示。
use super::parse;
use crate::transcript::{self, Background};
use serde_json::Value;
use std::{
    collections::{HashMap, VecDeque},
    fs::File,
    io::{BufReader, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

const LABEL_CHARS: usize = 160;

#[derive(Default)]
struct Index {
    scanned: u64,
    pending: VecDeque<Option<Background>>,
    tasks: Vec<(String, Background)>,
}

#[derive(Default)]
pub struct Lookup {
    files: Mutex<HashMap<PathBuf, Index>>,
}

impl Lookup {
    pub fn clear(&self) {
        self.files.lock().unwrap().clear();
    }

    pub fn get(&self, path: &Path) -> Vec<Background> {
        self.read(path).unwrap_or_default()
    }

    fn read(&self, path: &Path) -> Option<Vec<Background>> {
        let mut files = self.files.lock().ok()?;
        let index = files.entry(path.into()).or_default();
        let len = path.metadata().ok()?.len();
        if len < index.scanned {
            *index = Index::default();
        }
        if len > index.scanned {
            let mut file = File::open(path).ok()?;
            file.seek(SeekFrom::Start(index.scanned)).ok()?;
            index.scanned = transcript::for_each_line_from(
                BufReader::new(file),
                transcript::LINE_LIMIT,
                index.scanned,
                |_, raw| {
                    if let Ok(value) = serde_json::from_slice::<Value>(raw) {
                        index.apply(&value);
                    }
                    true
                },
            )
            .ok()?;
        }
        Some(index.tasks.iter().map(|(_, task)| task.clone()).collect())
    }
}

impl Index {
    fn apply(&mut self, value: &Value) {
        match value["type"].as_str() {
            Some("USER_INPUT") => self.pending.clear(),
            Some("PLANNER_RESPONSE") if value["status"] == "DONE" => {
                self.pending.clear();
                if let Some(calls) = value["tool_calls"].as_array() {
                    for call in calls {
                        // 保留非命令工具的位置；並行結果仍須對上原生呼叫順序。
                        let task = (call["name"] == "run_command")
                            .then(|| command(call, parse::at(value)))
                            .flatten();
                        self.pending.push_back(task);
                    }
                }
            }
            Some("GENERIC")
                if matches!(value["status"].as_str(), Some("RUNNING" | "DONE" | "ERROR")) =>
            {
                if let Some(content) = value["content"].as_str() {
                    if let Some(id) = ended_generic_id(content) {
                        self.tasks.retain(|(known, _)| known != id);
                    }
                }
                let Some(Some(mut task)) = self.pending.pop_front() else {
                    return;
                };
                if value["status"] != "RUNNING" {
                    return;
                }
                let Some(id) = value["content"].as_str().and_then(running_id) else {
                    return;
                };
                if self.tasks.iter().any(|(known, _)| known == id) {
                    return;
                }
                if let Some(at) = parse::at(value) {
                    task.started_at = at;
                }
                self.tasks.push((id.into(), task));
            }
            Some("SYSTEM_MESSAGE") if value["status"] == "DONE" => {
                let Some(body) = system_body(value) else {
                    return;
                };
                if body.starts_with(
                    "[Notice] All your subagents and background tasks have been stopped",
                ) {
                    self.tasks.clear();
                    self.pending.clear();
                } else if let Some(id) = ended_system_id(body) {
                    self.tasks.retain(|(known, _)| known != id);
                }
            }
            _ => {}
        }
    }
}

fn command(call: &Value, at: Option<u64>) -> Option<Background> {
    let args = &call["args"];
    let text = parse::argument(&args["CommandLine"]);
    let text = transcript::first_line(text.as_str()?);
    if text.is_empty() {
        return None;
    }
    let summary = parse::argument(&args["toolSummary"]);
    let description = summary
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| transcript::keep_head(s, LABEL_CHARS));
    Some(Background {
        command: transcript::keep_head(&text, LABEL_CHARS),
        description,
        started_at: at?,
        // 存活狀態以原生任務完成通知為準，不把日誌路徑當成子程序仍持有檔案的證據。
        output: None,
    })
}

fn valid_task_id(id: &str) -> Option<&str> {
    let (conversation, task) = id.split_once('/')?;
    crate::native::session_uuid(conversation)?;
    let number = task.strip_prefix("task-")?;
    (!number.is_empty() && number.bytes().all(|b| b.is_ascii_digit())).then_some(id)
}

fn running_id(content: &str) -> Option<&str> {
    let id = content
        .lines()
        .find_map(|line| line.strip_prefix("Tool is running as a background task with task id: "))?
        .trim();
    valid_task_id(id)
}

/// 辨識 `SYSTEM_MESSAGE` 內的背景任務終結通知：涵蓋正常完成、取消（canceled／cancelled）、失敗與逾時。
fn ended_system_id(body: &str) -> Option<&str> {
    let rest = body.strip_prefix("Task id \"")?;
    let (id, tail) = rest.split_once("\" ")?;
    let id = valid_task_id(id)?;
    let ended = [
        "finished with result:",
        "was canceled",
        "was cancelled",
        "failed",
        "stopped",
        "terminated",
        "timed out",
        "exited",
        "killed",
        "completed",
    ]
    .iter()
    .any(|prefix| tail.starts_with(prefix));
    ended.then_some(id)
}

/// 辨識 `manage_task`（kill／status）寫入 `GENERIC` 的背景任務終結回覆，避免被手動中止的任務殘留。
pub(super) fn ended_generic_id(content: &str) -> Option<&str> {
    let mut status_task: Option<&str> = None;
    for line in content.lines().map(str::trim) {
        if let Some(rest) = line.strip_prefix("Task \"") {
            if let Some((id, tail)) = rest.split_once("\" ") {
                if matches!(tail, "cancelled." | "canceled." | "stopped." | "killed.") {
                    if let Some(id) = valid_task_id(id) {
                        return Some(id);
                    }
                }
            }
        }
        if let Some(rest) = line
            .strip_prefix("Encountered error in step execution: cannot kill task \"")
            .or_else(|| line.strip_prefix("cannot kill task \""))
        {
            if let Some((id, tail)) = rest.split_once("\": ") {
                if tail.starts_with("task is not running") {
                    if let Some(id) = valid_task_id(id) {
                        return Some(id);
                    }
                }
            }
        }
        if let Some(id) = line.strip_prefix("Task: ") {
            status_task = valid_task_id(id.trim());
        } else if let (Some(id), Some(status)) = (status_task, line.strip_prefix("Status: ")) {
            if matches!(
                status.trim(),
                "DONE" | "CANCELLED" | "CANCELED" | "FAILED" | "ERROR" | "STOPPED" | "KILLED"
            ) {
                return Some(id);
            }
        }
    }
    None
}

fn system_body(value: &Value) -> Option<&str> {
    let content = value["content"].as_str()?;
    let (_, body) = content.split_once("<SYSTEM_MESSAGE>\n")?;
    let (body, _) = body.rsplit_once("\n</SYSTEM_MESSAGE>")?;
    let body = body.trim();
    match body.strip_prefix("[Message] ") {
        Some(body) => body.split_once(" content=").map(|(_, text)| text),
        None => Some(body),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn fixture() -> Vec<Value> {
        include_str!("testdata/1.5.18-backgrounds.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn append(path: &Path, rows: &[Value]) {
        let mut file = File::options()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        for row in rows {
            writeln!(file, "{row}").unwrap();
        }
    }

    #[test]
    fn native_parallel_commands_show_descriptions_times_and_finish_individually() {
        let rows = fixture();
        for encoded in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("transcript_full.jsonl");
            let lookup = Lookup::default();
            let mut rows = rows.clone();
            if encoded {
                for call in rows[0]["tool_calls"].as_array_mut().unwrap() {
                    for value in call["args"].as_object_mut().unwrap().values_mut() {
                        *value = Value::String(value.to_string());
                    }
                }
            }
            append(&path, &rows[..3]);
            let tasks = lookup.get(&path);
            assert_eq!(tasks.len(), 2);
            assert_eq!(tasks[0].command, "/usr/bin/sleep 20");
            assert_eq!(tasks[1].description.as_deref(), Some("较长的验证命令"));
            assert_eq!(tasks[0].started_at, parse::at(&rows[1]).unwrap());
            assert!(tasks
                .iter()
                .all(|task| task.started_at > 0 && task.output.is_none()));
            assert_eq!(lookup.get(&path), tasks);
            assert_eq!(
                lookup.files.lock().unwrap()[&path].scanned,
                path.metadata().unwrap().len()
            );
            append(&path, &rows[3..4]);
            assert_eq!(lookup.get(&path), tasks[1..]);
            append(&path, &rows[4..]);
            assert!(lookup.get(&path).is_empty());
        }
    }

    #[test]
    fn non_commands_and_unverified_completion_text_cannot_change_running_commands() {
        let mut rows = fixture();
        rows[0]["tool_calls"][0]["name"] = Value::String("read_file".into());
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("transcript.jsonl");
        let lookup = Lookup::default();
        append(&path, &rows[..3]);
        let tasks = lookup.get(&path);
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].command, "/usr/bin/sleep 35");
        let mut fake = rows[4].clone();
        fake["type"] = Value::String("USER_INPUT".into());
        append(&path, &[fake]);
        let mut fake = rows[4].clone();
        fake["content"] = Value::String(
            "Task id \"11111111-1111-4111-8111-111111111111/task-3\" finished with result: done"
                .into(),
        );
        append(&path, &[fake]);
        assert_eq!(lookup.get(&path), tasks);
        append(&path, &rows[3..4]);
        assert_eq!(lookup.get(&path), tasks);
        append(&path, &rows[4..]);
        assert!(lookup.get(&path).is_empty());
    }

    #[test]
    fn long_conversations_keep_active_tasks_and_partial_lines_are_retried() {
        let rows = fixture();
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("transcript_full.jsonl");
        let lookup = Lookup::default();
        append(&path, &rows[..3]);
        assert_eq!(lookup.get(&path).len(), 2);
        let unrelated = serde_json::json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"x".repeat(100_000)});
        for _ in 0..20 {
            append(&path, std::slice::from_ref(&unrelated));
        }
        // 初次讀取與快取接續都保留檔首仍在執行的命令，不因對話超過單頁而消失。
        assert_eq!(lookup.get(&path).len(), 2);
        assert_eq!(Lookup::default().get(&path).len(), 2);
        let mut file = File::options().append(true).open(&path).unwrap();
        write!(file, "{}", rows[3]).unwrap();
        assert_eq!(lookup.get(&path).len(), 2);
        writeln!(file).unwrap();
        assert_eq!(lookup.get(&path).len(), 1);
        let notice = serde_json::json!({"type":"SYSTEM_MESSAGE","status":"DONE","content":
            "<SYSTEM_MESSAGE>\n[Notice] All your subagents and background tasks have been stopped.\n</SYSTEM_MESSAGE>"});
        append(&path, &[notice]);
        assert!(lookup.get(&path).is_empty());
        std::fs::write(&path, "{}\n").unwrap();
        assert!(lookup.get(&path).is_empty());
        lookup.clear();
        assert!(lookup.files.lock().unwrap().is_empty());
    }

    #[test]
    fn canceled_killed_and_error_preceded_tasks_do_not_leak() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("transcript_full.jsonl");
        let lookup = Lookup::default();
        let rows = vec![
            // 第一個工具出錯，後面緊接兩個背景命令：ERROR 也必須推進 pending 隊列以免錯位。
            serde_json::json!({
                "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                "created_at": "2026-11-26T08:52:57Z",
                "tool_calls": [
                    {"name": "read_file", "args": {"Path": "/missing"}},
                    {"name": "run_command", "args": {"CommandLine": "sleep 20", "toolSummary": "任務甲"}},
                    {"name": "run_command", "args": {"CommandLine": "sleep 30", "toolSummary": "任務乙"}}
                ]
            }),
            serde_json::json!({
                "step_index": 2, "source": "MODEL", "type": "GENERIC", "status": "ERROR",
                "created_at": "2026-11-26T08:52:57Z",
                "content": "Encountered error in step execution: file not found"
            }),
            serde_json::json!({
                "step_index": 3, "source": "MODEL", "type": "GENERIC", "status": "RUNNING",
                "created_at": "2026-11-26T08:52:58Z",
                "content": "Created At: 2026-11-26T08:52:58Z\nTool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-3"
            }),
            serde_json::json!({
                "step_index": 4, "source": "MODEL", "type": "GENERIC", "status": "RUNNING",
                "created_at": "2026-11-26T08:52:59Z",
                "content": "Created At: 2026-11-26T08:52:59Z\nTool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-4"
            }),
        ];
        append(&path, &rows);
        let tasks = lookup.get(&path);
        assert_eq!(tasks.len(), 2);
        assert_eq!(tasks[0].description.as_deref(), Some("任務甲"));
        assert_eq!(tasks[1].description.as_deref(), Some("任務乙"));

        // 任務甲被 manage_task(kill) 取消，系統訊息寫 `was canceled with result:`。
        append(
            &path,
            &[serde_json::json!({
                "step_index": 5, "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "status": "DONE",
                "created_at": "2026-11-26T08:53:05Z",
                "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-26T08:53:05Z sender=11111111-1111-4111-8111-111111111111/task-3 priority=MESSAGE_PRIORITY_LOW content=Task id \"11111111-1111-4111-8111-111111111111/task-3\" was canceled with result:\nTool execution was canceled\n</SYSTEM_MESSAGE>"
            })],
        );
        let tasks = lookup.get(&path);
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].description.as_deref(), Some("任務乙"));

        // 任務乙未收到完成訊息，但 manage_task 回報已非執行中。
        append(
            &path,
            &[serde_json::json!({
                "step_index": 6, "source": "MODEL", "type": "GENERIC", "status": "ERROR",
                "created_at": "2026-11-26T08:53:10Z",
                "content": "Encountered error in step execution: cannot kill task \"11111111-1111-4111-8111-111111111111/task-4\": task is not running (status: DONE)"
            })],
        );
        assert!(lookup.get(&path).is_empty());
    }
}
