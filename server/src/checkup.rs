//! 對話解析（各 CLI 的紀錄外掛，見 harness/）的體檢：掃描本機的真實紀錄，統計每種紀錄的行數、外掛的處理方式
//! （讀取、刻意略過或未識別）與寫入的 CLI 版本。未識別的種類通常是 CLI 新增的，對話可能因此缺漏內容；這些種類
//! 保留一行已去除內容的樣本，供開發者修改外掛時參考。對應設定 → Agent → 各 CLI 的「对话解析」（見
//! sessions/checks.rs）。

use crate::{
    agents::releases::compare,
    harness::{Harness, Kinds},
};
use serde::Serialize;
use serde_json::{Map, Value};
use std::{
    collections::{BTreeSet, HashMap},
    fs::File,
    io::{self, BufRead, BufReader, Seek, SeekFrom},
};

/// 一次體檢最多掃描的份數與讀取的位元組數（由新到舊）：紀錄很多時也能在短時間內完成。
const MOST_FILES: usize = 300;
const MOST_BYTES: u64 = 128 * 1024 * 1024;
/// 每份紀錄最多讀取的位元組數（過大的檔案讀取檔尾）：避免單一長對話用盡一次體檢的額度。
const PER_FILE: u64 = 16 * 1024 * 1024;

/// 一種紀錄在體檢中的分類。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    /// 不在外掛的兩份清單中：通常為 CLI 新增的種類，對話可能因此缺漏內容。
    Unknown,
    Read,
    Skipped,
}

pub fn state_of(kinds: &Kinds, name: &str) -> State {
    if kinds.read.contains(&name) {
        State::Read
    } else if kinds.skipped.contains(&name) {
        State::Skipped
    } else {
        State::Unknown
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Kind {
    pub name: String,
    pub state: State,
    pub lines: u64,
    /// 出現於哪些 CLI 版本寫入的紀錄（由舊到新；無法判斷版本的行不計）。
    pub versions: Vec<String>,
    /// 未識別的種類：一行已去除內容的樣本（保留欄位與型別，字串只保留長度）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sample: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Version {
    pub version: String,
    pub files: u64,
    pub lines: u64,
}

#[derive(Debug, Clone, Serialize)]
pub struct Census {
    /// 體檢時間（毫秒）。
    pub at: u64,
    pub files: u64,
    /// 其中因檔案過大而只讀取檔尾的份數。
    pub partial: u64,
    /// 讀取的位元組數。
    pub bytes: u64,
    pub lines: u64,
    /// 無法解析的行數（不是 JSON，或尚未寫完）。
    pub broken: u64,
    /// 超過掃描上限而未掃描的份數（較舊的紀錄）。
    pub left: u64,
    /// 依未識別、讀取、略過排序；同一類中行數多的在前。
    pub kinds: Vec<Kind>,
    /// 各 CLI 版本寫入的份數與行數（由新到舊）。
    pub versions: Vec<Version>,
}

impl Census {
    /// `version` 寫入的紀錄中出現的未識別種類：核對該版本前必須為空。
    pub fn unknown_in(&self, version: &str) -> Vec<&Kind> {
        self.kinds
            .iter()
            .filter(|kind| {
                kind.state == State::Unknown && kind.versions.iter().any(|v| v == version)
            })
            .collect()
    }

    /// 掃描到的 `version` 寫入的行數。
    pub fn lines_of(&self, version: &str) -> u64 {
        self.versions
            .iter()
            .find(|item| item.version == version)
            .map_or(0, |item| item.lines)
    }
}

/// 自動體檢：開機 3 分鐘後第一次（不跟啟動搶資源），之後每 6 小時一次。CLI 改版新增的紀錄種類，在新版
/// 寫入紀錄後的下一次體檢發現；有未識別的種類時，網頁經 /parsers 讀到摘要，在會話欄底部提示。
pub fn spawn_watch(state: std::sync::Arc<crate::AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let first = tokio::time::Instant::now() + std::time::Duration::from_secs(180);
        let mut tick = tokio::time::interval_at(first, std::time::Duration::from_secs(6 * 3600));
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let state = std::sync::Arc::clone(&state);
            let _ = tokio::task::spawn_blocking(move || state.sessions.parser_census_all()).await;
        }
    });
}

/// 體檢後判斷能否將已安裝的 `installed` 記為已核對：必須掃描到該版本寫入的紀錄，且其中沒有未識別的種類；
/// 不符合時傳回顯示於頁面的原因。未識別的種類由開發者修正外掛，使用者在更新 Tap-Code 後再核對。
pub fn verdict(census: &Census, installed: &str) -> Option<String> {
    if census.lines_of(installed) == 0 {
        return Some(format!(
            "尚无 {installed} 写入的记录，请先用该版本开启一次会话后再核对"
        ));
    }
    let unknown = census.unknown_in(installed);
    if unknown.is_empty() {
        return None;
    }
    let names: Vec<&str> = unknown.iter().map(|kind| kind.name.as_str()).collect();
    Some(format!(
        "{installed} 写入的记录中有 {} 种未识别：{}。请在 Tap-Code 更新对话解析后再核对",
        names.len(),
        names.join("、")
    ))
}

/// 紀錄的位置與數量（只讀取檔案資訊，不讀取內容）。
#[derive(Debug, Clone, Serialize)]
pub struct Records {
    pub roots: Vec<String>,
    pub files: u64,
    pub bytes: u64,
    /// 最新一份紀錄的修改時間（毫秒）。
    pub newest: Option<u64>,
}

pub fn records(harness: &dyn Harness) -> Records {
    let files = harness.files();
    Records {
        roots: harness
            .roots()
            .iter()
            .map(|root| root.display().to_string())
            .collect(),
        files: files.len() as u64,
        bytes: files.iter().map(|found| found.len).sum(),
        newest: files.iter().map(|found| found.modified).max(),
    }
}

#[derive(Default)]
struct Tally {
    lines: u64,
    versions: BTreeSet<String>,
    sample: Option<Value>,
}

/// 掃描過程的狀態：每種紀錄的行數與版本、各版本的行數，以及目前這份紀錄由哪一版寫入。
struct Scan<'a> {
    harness: &'a dyn Harness,
    kinds: Kinds,
    tally: HashMap<String, Tally>,
    by_version: HashMap<String, (u64, u64)>,
    version: Option<String>,
    written: BTreeSet<String>,
    found: Vec<String>,
    lines: u64,
    broken: u64,
    /// 每份紀錄最多讀取的位元組數（測試時使用較小的值）。
    per_file: u64,
}

impl Scan<'_> {
    fn line(&mut self, raw: &[u8]) {
        if raw.iter().all(u8::is_ascii_whitespace) {
            return;
        }
        self.lines += 1;
        let Ok(line) = serde_json::from_slice::<Value>(raw) else {
            self.broken += 1;
            return;
        };
        let found = &mut self.found;
        self.harness
            .census(&line, &mut self.version, &mut |kind| found.push(kind));
        self.found.sort();
        self.found.dedup();
        if let Some(version) = &self.version {
            self.by_version.entry(version.clone()).or_default().1 += 1;
            self.written.insert(version.clone());
        }
        for kind in self.found.drain(..) {
            let unknown = state_of(&self.kinds, &kind) == State::Unknown;
            let entry = self.tally.entry(kind).or_default();
            entry.lines += 1;
            if let Some(version) = &self.version {
                entry.versions.insert(version.clone());
            }
            if unknown && entry.sample.is_none() {
                entry.sample = Some(redact(&line, 0));
            }
        }
    }

    /// 掃描一份紀錄；過大的檔案只讀第一行（Codex 的版本只寫在此處）與最後 `per_file` 位元組（最新的寫法）。
    fn file(&mut self, path: &std::path::Path, len: u64) -> io::Result<()> {
        let mut reader = BufReader::new(File::open(path)?);
        self.version = None;
        if len > self.per_file {
            let mut head = Vec::new();
            reader.read_until(b'\n', &mut head)?;
            self.line(&head);
            reader.seek(SeekFrom::Start(len - self.per_file))?;
            // 起點位於某一行的中間：該行不完整，略過。
            reader.read_until(b'\n', &mut Vec::new())?;
        }
        // 依位元組分行：非 UTF-8 的內容只會使該行無法解析，不會中斷掃描。
        for raw in reader.split(b'\n') {
            self.line(&raw?);
        }
        for version in std::mem::take(&mut self.written) {
            self.by_version.entry(version).or_default().0 += 1;
        }
        Ok(())
    }
}

/// 體檢：由新到舊掃描，最多 `MOST_FILES` 份、`MOST_BYTES` 位元組；過大的紀錄只讀取檔尾。
pub fn census(harness: &dyn Harness, now: u64) -> Census {
    census_within(harness, now, PER_FILE)
}

fn census_within(harness: &dyn Harness, now: u64, per_file: u64) -> Census {
    let mut files = harness.files();
    files.sort_by(|a, b| b.modified.cmp(&a.modified));
    let kinds = harness.kinds();
    let mut scan = Scan {
        harness,
        kinds,
        tally: HashMap::new(),
        by_version: HashMap::new(),
        version: None,
        written: BTreeSet::new(),
        found: Vec::new(),
        lines: 0,
        broken: 0,
        per_file,
    };
    let mut census = Census {
        at: now,
        files: 0,
        partial: 0,
        bytes: 0,
        lines: 0,
        broken: 0,
        left: 0,
        kinds: Vec::new(),
        versions: Vec::new(),
    };
    for record in &files {
        let take = record.len.min(per_file);
        let full = census.files as usize >= MOST_FILES
            || (census.files > 0 && census.bytes + take > MOST_BYTES);
        if full {
            census.left += 1;
            continue;
        }
        if scan.file(&record.path, record.len).is_err() {
            continue;
        }
        census.files += 1;
        census.bytes += take;
        if record.len > per_file {
            census.partial += 1;
        }
    }
    census.lines = scan.lines;
    census.broken = scan.broken;
    census.kinds = scan
        .tally
        .into_iter()
        .map(|(name, tally)| {
            let mut versions: Vec<String> = tally.versions.into_iter().collect();
            versions.sort_by(|a, b| compare(a, b));
            Kind {
                state: state_of(&kinds, &name),
                name,
                lines: tally.lines,
                versions,
                sample: tally.sample,
            }
        })
        .collect();
    census.kinds.sort_by(|a, b| {
        (a.state, std::cmp::Reverse(a.lines), &a.name).cmp(&(
            b.state,
            std::cmp::Reverse(b.lines),
            &b.name,
        ))
    });
    census.versions = scan
        .by_version
        .into_iter()
        .map(|(version, (files, lines))| Version {
            version,
            files,
            lines,
        })
        .collect();
    census
        .versions
        .sort_by(|a, b| compare(&b.version, &a.version));
    census
}

/// 樣本中保留原值的欄位：種類、角色、版本等短字，不含使用者的內容。
const KEEP: &[&str] = &["type", "subtype", "role", "version", "operation", "level"];

/// 去除內容的樣本：保留欄位與型別，字串改為「…（N 字）」，僅 `KEEP` 中的短字保留原值；欄位名稱若像路徑或
/// 檔名（含英數、`_`、`-` 以外的字元）也一併替換；陣列只保留第一個元素；層級過深時寫「…」。數字與布林值保留。
pub fn redact(value: &Value, depth: usize) -> Value {
    if depth > 6 {
        return Value::String("…".into());
    }
    match value {
        Value::String(text) => Value::String(format!("…（{} 字）", text.chars().count())),
        Value::Array(items) => {
            let mut out: Vec<Value> = items
                .iter()
                .take(1)
                .map(|item| redact(item, depth + 1))
                .collect();
            if items.len() > 1 {
                out.push(Value::String(format!("… 共 {} 项", items.len())));
            }
            Value::Array(out)
        }
        Value::Object(map) => {
            let mut out = Map::new();
            for (index, (key, value)) in map.iter().enumerate() {
                let plain = key.len() <= 40
                    && key
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
                let name = if plain {
                    key.clone()
                } else {
                    format!("…（{} 字的名称 {}）", key.chars().count(), index + 1)
                };
                let kept = match value {
                    Value::String(text)
                        if plain && KEEP.contains(&key.as_str()) && text.chars().count() <= 60 =>
                    {
                        value.clone()
                    }
                    _ => redact(value, depth + 1),
                };
                out.insert(name, kept);
            }
            Value::Object(out)
        }
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::harness::claude::Claude;
    use serde_json::json;
    use std::fs;

    #[test]
    fn samples_keep_the_shape_but_not_the_content() {
        let line = json!({
            "type": "system",
            "subtype": "model_refusal_no_fallback",
            "content": "我的密码是 hunter2",
            "level": "warning",
            "retry": 3,
            "ok": false,
            "trackedFileBackups": { "/home/me/secret.txt": { "backupFileName": "abc@v1" } },
            "parts": [{ "type": "text", "text": "很长的一段话" }, { "type": "text", "text": "第二段" }],
        });
        let sample = redact(&line, 0);
        assert_eq!(sample["type"], "system");
        assert_eq!(sample["subtype"], "model_refusal_no_fallback");
        assert_eq!(sample["level"], "warning");
        assert_eq!(sample["content"], "…（13 字）");
        assert_eq!(sample["retry"], 3);
        assert_eq!(sample["ok"], false);
        // 像路徑的欄位名稱也會替換。
        let backups = sample["trackedFileBackups"].as_object().unwrap();
        assert!(
            backups.keys().all(|key| !key.contains("secret")),
            "{backups:?}"
        );
        assert_eq!(sample["parts"][0]["type"], "text");
        assert_eq!(sample["parts"][0]["text"], "…（6 字）");
        assert_eq!(sample["parts"][1], "… 共 2 项");
        assert!(!sample.to_string().contains("hunter2"));
    }

    #[test]
    fn a_census_counts_each_kind_once_per_line_and_marks_what_is_new() {
        let directory = tempfile::tempdir().unwrap();
        let claude = Claude::new(directory.path());
        let folder = claude.projects_dir().join("-work-app");
        fs::create_dir_all(&folder).unwrap();
        let old = [
            json!({"type":"user","version":"2.1.308","message":{"content":"修好登录页"}}),
            json!({"type":"assistant","version":"2.1.308","message":{"content":[{"type":"text","text":"好"},{"type":"text","text":"做完了"}]}}),
            json!({"type":"mode","mode":"normal"}),
        ];
        let new = [
            json!({"type":"user","version":"2.1.312","message":{"content":"再看看"}}),
            // 虛構的種類：代表 CLI 新增、外掛尚未支援的紀錄。
            json!({"type":"system","subtype":"future_notice","version":"2.1.312","content":"拒绝了"}),
        ];
        let write = |name: &str, lines: &[Value]| {
            let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
            fs::write(folder.join(name), text + "{not json\n").unwrap();
        };
        write("0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11.jsonl", &old);
        write("6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60.jsonl", &new);
        let census = census(&claude, 42);
        assert_eq!(
            (census.at, census.files, census.lines, census.broken),
            (42, 2, 7, 2)
        );
        // 未識別的種類排在最前，附已去除內容的樣本與寫入的版本。
        let first = &census.kinds[0];
        assert_eq!(first.name, "system / future_notice");
        assert_eq!(first.state, State::Unknown);
        assert_eq!(first.versions, ["2.1.312"]);
        let sample = first.sample.as_ref().unwrap();
        assert_eq!(sample["content"], "…（3 字）");
        // 同一行有兩段文字也只計一行。
        let text = census
            .kinds
            .iter()
            .find(|kind| kind.name == "assistant / text")
            .unwrap();
        assert_eq!((text.lines, text.state), (1, State::Read));
        assert!(text.sample.is_none());
        let mode = census
            .kinds
            .iter()
            .find(|kind| kind.name == "mode")
            .unwrap();
        assert_eq!(mode.state, State::Skipped);
        // 各版本寫入的份數與行數，由新到舊。
        assert_eq!(
            census.versions,
            [
                Version {
                    version: "2.1.312".into(),
                    files: 1,
                    lines: 2
                },
                // 未寫版本的行（mode）沿用同一份紀錄前面的版本。
                Version {
                    version: "2.1.308".into(),
                    files: 1,
                    lines: 3
                },
            ]
        );
        assert_eq!(census.unknown_in("2.1.312").len(), 1);
        assert!(census.unknown_in("2.1.308").is_empty());
        assert_eq!(census.lines_of("2.1.312"), 2);
        assert_eq!(census.lines_of("2.1.400"), 0);
        // 核對：2.1.308 寫入的都可識別；2.1.312 有一種未識別；2.1.400 尚無紀錄。
        assert_eq!(verdict(&census, "2.1.308"), None);
        assert_eq!(
            verdict(&census, "2.1.312").as_deref(),
            Some("2.1.312 写入的记录中有 1 种未识别：system / future_notice。请在 Tap-Code 更新对话解析后再核对")
        );
        assert!(verdict(&census, "2.1.400")
            .unwrap()
            .contains("尚无 2.1.400 写入的记录"));
        // 過大的紀錄只讀第一行與檔尾：中間那一行不計，檔尾的照常計入。
        let long = folder.join("2d0c6c1a-7c1e-4b1a-9f3e-5a8e1b2c3d4f.jsonl");
        let lines = [
            json!({"type":"user","version":"2.1.320","message":{"content":"开头"}}),
            json!({"type":"middle-only","pad":"x".repeat(400)}),
            json!({"type":"tail-only","version":"2.1.320"}),
        ];
        fs::write(
            &long,
            lines
                .iter()
                .map(|line| format!("{line}\n"))
                .collect::<String>(),
        )
        .unwrap();
        let census = census_within(&claude, 43, 300);
        assert_eq!(census.partial, 1);
        let names: Vec<&str> = census.kinds.iter().map(|kind| kind.name.as_str()).collect();
        assert!(
            names.contains(&"tail-only") && !names.contains(&"middle-only"),
            "{names:?}"
        );
        assert!(census
            .versions
            .iter()
            .any(|version| version.version == "2.1.320"));
        // 紀錄的位置與數量。
        let records = records(&claude);
        assert_eq!(records.files, 3);
        assert_eq!(records.roots, [claude.projects_dir().display().to_string()]);
        assert!(records.bytes > 0 && records.newest.is_some());
    }
}
