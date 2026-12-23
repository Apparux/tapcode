//! 日誌：後端、頁面與 macOS 的 Tap-Code.app 發生的事記在一起，設定的「日志」頁看得到（方便查問題）。
//!
//! - 後端的照舊印到標準錯誤（Linux 進 journald，macOS 進資料目錄的 logs/server.log），另外寫一份到資料目錄的
//!   logs/tap-code.log（一行一個 JSON，超過 5 MB 換一個檔、留一份舊的）：重啟後照樣看得到。
//! - 記憶體留最近的 `KEEP` 條，頁面照序號拿新的（`after`）。
//! - 頁面送來的（錯誤、斷線、請求失敗，見 web/src/clientLog.ts）記成「页面」，寫上是哪台裝置；每把憑據每分鐘
//!   最多收 `PAGE_LIMIT` 條。
//! - macOS：App 寫在 ~/Library/Logs/Tap-Code/app.log 的也讀進來（安裝、接管服務失敗時後端可能還沒起來，App
//!   只能記在自己的檔裡），每次頁面來拿時讀新加的。

use crate::{http::ApiError, storage::Credential, AppState};
use axum::{
    extract::{Query, State},
    Extension, Json,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, OnceLock,
    },
};

static LOGS_REVISION: AtomicU64 = AtomicU64::new(0);

pub fn revision() -> u64 {
    LOGS_REVISION.load(Ordering::Relaxed)
}

fn bump() {
    LOGS_REVISION.fetch_add(1, Ordering::Relaxed);
    crate::events::notify();
}

/// 記憶體裡留幾條（頁面一次最多拿這麼多）。
const KEEP: usize = 3000;
/// 日誌檔超過這麼大就換一個（留一份舊的 .1）。
const ROTATE: u64 = 5 * 1024 * 1024;
/// 啟動時從檔尾讀回最近的這麼多位元組（舊的一份也是）。
const TAIL: u64 = 1024 * 1024;
/// 一條最長幾個位元組。
const MESSAGE_LIMIT: usize = 4000;
/// 每把憑據每分鐘最多收幾條頁面的日誌（頁面出錯一直重試時不會洗版）。
const PAGE_LIMIT: u32 = 120;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Level {
    Info,
    Warn,
    Error,
}

/// 誰記的。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    Server,
    Page,
    App,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    /// 照收到的先後編號（重啟後接著編）：頁面照它拿新的。
    pub seq: u64,
    /// 發生的時間（毫秒）。
    pub at: u64,
    pub level: Level,
    pub source: Source,
    /// 頁面的是哪台裝置（登入時取的名稱）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<String>,
    pub message: String,
}

/// App 寫的一行（見 macos/Sources/TapCode/AppLog.swift）。
#[derive(Deserialize)]
struct AppLine {
    at: u64,
    level: Level,
    message: String,
}

pub struct Logs {
    /// 日誌檔（資料目錄的 logs/tap-code.log）；測試時沒有。
    file: Option<PathBuf>,
    /// macOS：App 的日誌檔。
    app: Option<PathBuf>,
    inner: Mutex<Inner>,
}

#[derive(Default)]
struct Inner {
    entries: VecDeque<Entry>,
    next: u64,
    writer: Option<File>,
    size: u64,
    /// App 的日誌檔讀到哪裡（None：還沒讀過，從檔尾附近開始）。
    app_read: Option<u64>,
    /// 頁面的日誌：每把憑據這一分鐘收了幾條。
    pages: HashMap<String, (u64, u32)>,
}

impl Logs {
    /// 打開 `dir` 底下的日誌檔，讀回最近的幾條；`dir` 是 None 時只留在記憶體裡。
    pub fn open(dir: Option<&Path>, app: Option<PathBuf>) -> Self {
        let file = dir.map(|dir| dir.join("tap-code.log"));
        let mut inner = Inner::default();
        if let Some(file) = &file {
            let _ = fs::create_dir_all(file.parent().unwrap_or(Path::new(".")));
            let mut loaded = read_tail(&file.with_extension("log.1"));
            loaded.extend(read_tail(file));
            let skip = loaded.len().saturating_sub(KEEP);
            inner.entries = loaded.into_iter().skip(skip).collect();
            inner.next = inner.entries.back().map_or(1, |entry| entry.seq + 1);
            inner.size = fs::metadata(file).map(|meta| meta.len()).unwrap_or(0);
            inner.writer = append(file);
        } else {
            inner.next = 1;
        }
        Self {
            file,
            app,
            inner: Mutex::new(inner),
        }
    }

    /// 記一條，傳回它（含序號）。
    pub fn record(
        &self,
        level: Level,
        source: Source,
        device: Option<String>,
        message: String,
    ) -> Entry {
        let mut inner = self.inner.lock().unwrap_or_else(|error| error.into_inner());
        let entry = Entry {
            seq: inner.next,
            at: crate::storage::now(),
            level,
            source,
            device,
            message: clip(message),
        };
        inner.next += 1;
        self.write(&mut inner, &entry);
        push(&mut inner.entries, entry.clone());
        drop(inner);
        bump();
        entry
    }

    fn write(&self, inner: &mut Inner, entry: &Entry) {
        let (Some(file), Ok(mut line)) = (&self.file, serde_json::to_vec(entry)) else {
            return;
        };
        line.push(b'\n');
        if inner.size + line.len() as u64 > ROTATE {
            inner.writer = None;
            let _ = fs::rename(file, file.with_extension("log.1"));
            inner.size = 0;
            inner.writer = append(file);
        }
        if let Some(writer) = inner.writer.as_mut() {
            if writer.write_all(&line).is_ok() {
                inner.size += line.len() as u64;
            }
        }
    }

    /// 序號在 `after` 之後的（沒給時是最近的），最多 `limit` 條，舊的在前。先讀進 App 新寫的。
    pub fn since(&self, after: Option<u64>, limit: usize) -> Vec<Entry> {
        self.read_app();
        let inner = self.inner.lock().unwrap_or_else(|error| error.into_inner());
        let newer: Vec<&Entry> = inner
            .entries
            .iter()
            .filter(|entry| after.is_none_or(|after| entry.seq > after))
            .collect();
        let limit = limit.clamp(1, KEEP);
        // 有 after 時從最舊的給起（頁面照順序接上去），沒有時給最近的。
        let picked = if after.is_some() {
            &newer[..newer.len().min(limit)]
        } else {
            &newer[newer.len().saturating_sub(limit)..]
        };
        picked.iter().map(|entry| (*entry).clone()).collect()
    }

    /// App 的日誌檔新寫的幾行記成「Mac 应用」（不寫進後端的日誌檔：下次啟動照樣從 App 的檔讀）。
    fn read_app(&self) {
        let Some(path) = &self.app else { return };
        let Ok(mut file) = File::open(path) else {
            return;
        };
        let length = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        let mut inner = self.inner.lock().unwrap_or_else(|error| error.into_inner());
        // 第一次從檔尾附近讀起；檔案變短了（換了一個）就從頭讀。
        let start = match inner.app_read {
            Some(read) if read <= length => read,
            Some(_) => 0,
            None => length.saturating_sub(TAIL / 4),
        };
        if start == length || file.seek(SeekFrom::Start(start)).is_err() {
            inner.app_read = Some(length);
            return;
        }
        let mut text = String::new();
        let _ = file.take(length - start).read_to_string(&mut text);
        // 只用完整的行；從中間讀起時第一行可能是半行。
        let complete = text.rfind('\n').map_or(0, |end| end + 1);
        let mut lines = text[..complete].lines();
        if inner.app_read.is_none() && start > 0 {
            lines.next();
        }
        let mut added = false;
        for line in lines {
            let Ok(line) = serde_json::from_str::<AppLine>(line) else {
                continue;
            };
            let entry = Entry {
                seq: inner.next,
                at: line.at,
                level: line.level,
                source: Source::App,
                device: None,
                message: clip(line.message),
            };
            inner.next += 1;
            push(&mut inner.entries, entry);
            added = true;
        }
        inner.app_read = Some(start + complete as u64);
        drop(inner);
        if added {
            bump();
        }
    }

    /// 這把憑據這一分鐘還能再收幾條頁面的日誌（收了就扣掉）。
    fn allow(&self, credential: &str, wanted: usize, at: u64) -> usize {
        let mut inner = self.inner.lock().unwrap_or_else(|error| error.into_inner());
        let minute = at / 60_000;
        let slot = inner
            .pages
            .entry(credential.to_string())
            .or_insert((minute, 0));
        if slot.0 != minute {
            *slot = (minute, 0);
        }
        let room = PAGE_LIMIT.saturating_sub(slot.1) as usize;
        let taken = wanted.min(room);
        slot.1 += taken as u32;
        // 很久沒用的憑據不留著。
        inner
            .pages
            .retain(|_, (seen, _)| minute.saturating_sub(*seen) < 10);
        taken
    }
}

fn push(entries: &mut VecDeque<Entry>, entry: Entry) {
    entries.push_back(entry);
    while entries.len() > KEEP {
        entries.pop_front();
    }
}

fn append(path: &Path) -> Option<File> {
    OpenOptions::new().create(true).append(true).open(path).ok()
}

/// 讀檔尾最近的 `TAIL` 位元組裡完整的幾行（不整個讀進記憶體）。
fn read_tail(path: &Path) -> Vec<Entry> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    let length = file.metadata().map(|meta| meta.len()).unwrap_or(0);
    let start = length.saturating_sub(TAIL);
    if file.seek(SeekFrom::Start(start)).is_err() {
        return Vec::new();
    }
    let mut lines = BufReader::new(file).lines();
    if start > 0 {
        lines.next();
    }
    lines
        .map_while(Result::ok)
        .filter_map(|line| serde_json::from_str(&line).ok())
        .collect()
}

/// 截到最多 `MESSAGE_LIMIT` 位元組，不切在一個字的中間。
fn clip(mut text: String) -> String {
    if text.len() > MESSAGE_LIMIT {
        let mut end = MESSAGE_LIMIT;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
        text.push('…');
    }
    text
}

static GLOBAL: OnceLock<Logs> = OnceLock::new();

/// 後端啟動時打開資料目錄的日誌檔（`serve` 才叫；其他命令列的模式只印出來）。
pub fn init(data_dir: &Path) {
    let app = cfg!(target_os = "macos")
        .then(|| std::env::var_os("HOME").map(PathBuf::from))
        .flatten()
        .map(|home| home.join("Library/Logs/Tap-Code/app.log"));
    let _ = GLOBAL.set(Logs::open(Some(&data_dir.join("logs")), app));
}

pub fn global() -> Option<&'static Logs> {
    GLOBAL.get()
}

/// 後端記一條：照舊印到標準錯誤（journald、server.log 照樣有），也記進日誌。用 `log_info!` 這幾個巨集。
pub fn record(level: Level, message: String) {
    eprintln!("{message}");
    note(level, message);
}

/// 只記進日誌、不另外印（已經用 println! 印到標準輸出的，例如啟動時的監聽位址）。
pub fn note(level: Level, message: String) {
    if let Some(logs) = GLOBAL.get() {
        logs.record(level, Source::Server, None, message);
    }
}

#[macro_export]
macro_rules! log_info {
    ($($arg:tt)*) => { $crate::logs::record($crate::logs::Level::Info, format!($($arg)*)) };
}
#[macro_export]
macro_rules! log_warn {
    ($($arg:tt)*) => { $crate::logs::record($crate::logs::Level::Warn, format!($($arg)*)) };
}
#[macro_export]
macro_rules! log_error {
    ($($arg:tt)*) => { $crate::logs::record($crate::logs::Level::Error, format!($($arg)*)) };
}

#[derive(Deserialize)]
pub struct ListQuery {
    #[serde(default)]
    after: Option<u64>,
    #[serde(default)]
    limit: Option<usize>,
}

/// 設定的「日志」頁：最近的（或 `after` 之後的）日誌，舊的在前。
pub async fn list(Query(query): Query<ListQuery>) -> Json<Value> {
    let entries = match global() {
        Some(logs) => tokio::task::spawn_blocking(move || {
            logs.since(query.after, query.limit.unwrap_or(1000))
        })
        .await
        .unwrap_or_default(),
        None => Vec::new(),
    };
    Json(json!({ "entries": entries }))
}

#[derive(Deserialize)]
pub struct PageEntry {
    level: Level,
    message: String,
}

#[derive(Deserialize)]
pub struct PageEntries {
    entries: Vec<PageEntry>,
}

/// 頁面送來的日誌（錯誤、斷線、請求失敗）：記成「页面」並寫上是哪台裝置，也印到標準錯誤。
pub async fn add(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Json(body): Json<PageEntries>,
) -> Result<Json<Value>, ApiError> {
    let Some(logs) = global() else {
        return Ok(Json(json!({ "received": 0 })));
    };
    let taken = logs.allow(&credential.id, body.entries.len(), crate::storage::now());
    let store = Arc::clone(&state.store);
    let device = tokio::task::spawn_blocking(move || store.credential_name(&credential))
        .await
        .map_err(ApiError::bad)?;
    for entry in body.entries.into_iter().take(taken) {
        let message = clip(entry.message);
        eprintln!(
            "页面（{}）：{message}",
            device.as_deref().unwrap_or("未知设备")
        );
        logs.record(entry.level, Source::Page, device.clone(), message);
    }
    Ok(Json(json!({ "received": taken })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn entries_survive_a_restart_and_rotate_past_the_limit() {
        let directory = tempfile::tempdir().unwrap();
        let logs = Logs::open(Some(directory.path()), None);
        let first = logs.record(Level::Info, Source::Server, None, "启动".into());
        logs.record(
            Level::Error,
            Source::Page,
            Some("iPhone · Safari".into()),
            "出错".into(),
        );
        assert_eq!(first.seq, 1);
        drop(logs);
        // 重啟：讀回檔案裡的，序號接著編。
        let logs = Logs::open(Some(directory.path()), None);
        let all = logs.since(None, 100);
        assert_eq!(all.len(), 2);
        assert_eq!(all[1].device.as_deref(), Some("iPhone · Safari"));
        assert_eq!(
            logs.record(Level::Warn, Source::Server, None, "第三条".into())
                .seq,
            3
        );
        // 頁面照序號拿新的。
        let newer = logs.since(Some(2), 100);
        assert_eq!(newer.iter().map(|entry| entry.seq).collect::<Vec<_>>(), [3]);
        // 很長的一條截短；超過 5 MB 換一個檔，舊的那一份啟動時也讀回來。
        let long = "长".repeat(MESSAGE_LIMIT);
        assert!(
            logs.record(Level::Info, Source::Server, None, long)
                .message
                .len()
                <= MESSAGE_LIMIT + 3
        );
        for index in 0..1500 {
            logs.record(
                Level::Info,
                Source::Server,
                None,
                format!("{index} {}", "x".repeat(4000)),
            );
        }
        assert!(directory.path().join("tap-code.log.1").exists());
        drop(logs);
        let logs = Logs::open(Some(directory.path()), None);
        let reopened = logs.since(None, KEEP);
        assert!(!reopened.is_empty());
        assert!(reopened.windows(2).all(|pair| pair[0].seq < pair[1].seq));
    }

    #[test]
    fn the_newest_ones_come_first_without_after_and_the_oldest_with_it() {
        let logs = Logs::open(None, None);
        for index in 1..=10 {
            logs.record(Level::Info, Source::Server, None, format!("第 {index} 条"));
        }
        let last = logs.since(None, 3);
        assert_eq!(
            last.iter().map(|entry| entry.seq).collect::<Vec<_>>(),
            [8, 9, 10]
        );
        let next = logs.since(Some(2), 3);
        assert_eq!(
            next.iter().map(|entry| entry.seq).collect::<Vec<_>>(),
            [3, 4, 5]
        );
    }

    #[test]
    fn the_mac_app_lines_are_read_as_they_are_written() {
        let directory = tempfile::tempdir().unwrap();
        let app = directory.path().join("app.log");
        fs::write(
            &app,
            "{\"at\":1,\"level\":\"info\",\"message\":\"App 已启动\"}\n",
        )
        .unwrap();
        let logs = Logs::open(None, Some(app.clone()));
        let first = logs.since(None, 10);
        assert_eq!(first.len(), 1);
        assert_eq!(
            (first[0].source, first[0].message.as_str()),
            (Source::App, "App 已启动")
        );
        // 再讀一次不重複；新寫的（含還沒寫完的半行）只收完整的。
        let mut file = OpenOptions::new().append(true).open(&app).unwrap();
        file.write_all(
            "{\"at\":2,\"level\":\"error\",\"message\":\"接管失败\"}\n{\"at\":3,".as_bytes(),
        )
        .unwrap();
        let second = logs.since(Some(first[0].seq), 10);
        assert_eq!(second.len(), 1);
        assert_eq!(
            (second[0].level, second[0].message.as_str()),
            (Level::Error, "接管失败")
        );
        file.write_all("\"level\":\"warn\",\"message\":\"写完了\"}\n".as_bytes())
            .unwrap();
        let third = logs.since(Some(second[0].seq), 10);
        assert_eq!(
            third
                .iter()
                .map(|entry| entry.message.as_str())
                .collect::<Vec<_>>(),
            ["写完了"]
        );
        // 換了一個檔（變短）：從頭讀。
        fs::write(
            &app,
            "{\"at\":4,\"level\":\"info\",\"message\":\"新的文件\"}\n",
        )
        .unwrap();
        let fourth = logs.since(Some(third[0].seq), 10);
        assert_eq!(
            fourth
                .iter()
                .map(|entry| entry.message.as_str())
                .collect::<Vec<_>>(),
            ["新的文件"]
        );
    }

    #[test]
    fn a_page_sending_too_much_is_held_to_the_limit_each_minute() {
        let logs = Logs::open(None, None);
        let minute = 60_000 * 1000;
        assert_eq!(logs.allow("phone", 100, minute), 100);
        assert_eq!(
            logs.allow("phone", 100, minute + 10),
            (PAGE_LIMIT - 100) as usize
        );
        assert_eq!(logs.allow("phone", 5, minute + 20), 0);
        // 別的裝置不受影響；下一分鐘重算。
        assert_eq!(logs.allow("laptop", 5, minute + 30), 5);
        assert_eq!(logs.allow("phone", 5, minute + 60_000), 5);
    }
}
