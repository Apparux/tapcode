//! 原生對話紀錄壓縮摘要的共用離線讀取工具：
//! - 從檔尾在單一 64 MiB 預算內分塊反向掃描（僅於產生交接包時呼叫一次，非每秒輪詢路徑）；
//! - 檢查尾端尚未寫完的半行：若半行帶有壓縮摘要標記則回傳 `Unreadable`，避免誤回傳較舊摘要；
//! - 第一階段以位元組標記快速定位最近的摘要行（支援對超長行串流反序列化，不整行建立 `Value`）；
//! - 第二階段針對摘要之後的後綴計算未涵蓋輪數（可結合 `rewinds` 索引或正向串流掃描）；
//! - 統一遮蔽摘要中可能殘留的原生紀錄檔路徑與對話 UUID，並以完整檔案狀態（含 inode、長度、修改時間與檔首指紋）驗證快取。

use super::{CompactSummary, CompactSummaryStatus};
use serde::de::{self, DeserializeOwned, Deserializer, Visitor};
use std::{
    collections::HashMap,
    fmt,
    fs::{File, Metadata},
    io::{self, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 單次往回尋找最近一次壓縮摘要的最大位元組預算（64 MiB）。
///
/// 理由：此讀取僅於產生統籌交接包時呼叫一次；真實長會話壓縮後數輪的工具輸出與推理紀錄常達 5–45 MiB，
/// 1 MiB 很快便無法涵蓋上一次壓縮事件。反向搜尋階段僅對分塊位元組執行 `memchr` 比對，不整段載入記憶體，
/// 亦不對無關行建立 JSON 樹，因此放寬至 64 MiB 在數十 MB 紀錄上僅需數毫秒且峰值記憶體恆定。
pub const SCAN_BUDGET: u64 = 64 * 1024 * 1024;
/// 反向與正向分塊讀取每次讀取的區塊大小（256 KiB）。
pub const CHUNK_SIZE: usize = 256 * 1024;
/// 一般單行直接載入記憶體的最大位元組數（512 KiB）。
pub const MAX_LINE_BYTES: usize = 512 * 1024;
/// 帶壓縮標記的超長行（如 Codex 附帶 `replacement_history` 的 `compacted` 行）串流反序列化上限（32 MiB）。
pub const MAX_STREAM_LINE_BYTES: u64 = 32 * 1024 * 1024;
/// 外掛回傳摘要正文的最大 Unicode 字元數；超過時按字元邊界保留頭尾並標記 `truncated = true`。
pub const SUMMARY_MAX_CHARS: usize = 16_000;
/// 超過可讀取範圍或無壓縮紀錄時對應的標準說明文案。
pub const NOT_FOUND_REASON: &str = "在可读取的记录范围内未找到摘要";
/// 跨區塊檢查壓縮摘要關鍵字時保留的接縫位元組數。
const SEAM_BYTES: usize = 64;
/// 超長行在正向掃描時保留的行首前綴位元組數，供外掛辨識行型別。
const OVERSIZE_HEAD_BYTES: usize = 512;
/// 計算檔首指紋以偵測原地覆寫（`O_TRUNC` / `copytruncate`）的取樣長度。
const HEAD_SAMPLE_BYTES: usize = 512;
/// 每個外掛最多快取的檔案筆數，避免已結束會話無限累積常駐記憶體。
const CACHE_CAP: usize = 64;

#[derive(Debug, Clone, Copy)]
pub struct ScanLimits {
    pub budget: u64,
    pub chunk: usize,
    pub max_line: usize,
    pub max_stream_line: u64,
    pub max_chars: usize,
}

impl Default for ScanLimits {
    fn default() -> Self {
        Self {
            budget: SCAN_BUDGET,
            chunk: CHUNK_SIZE,
            max_line: MAX_LINE_BYTES,
            max_stream_line: MAX_STREAM_LINE_BYTES,
            max_chars: SUMMARY_MAX_CHARS,
        }
    }
}

/// 反向掃描時交給外掛檢查的單行：完整行（已去除行尾 `\r`）或超過 `max_line` 的超長行。
/// `offset` 為該行第一個位元組的檔案偏移，`end` 為該行 `\n` 之後的偏移（下一行起點）。
#[derive(Debug, Clone, Copy)]
pub enum ScannedLine<'a> {
    Complete {
        offset: u64,
        end: u64,
        raw: &'a [u8],
    },
    Oversize {
        offset: u64,
        end: u64,
        has_marker: bool,
    },
}

/// 正向掃描已定位摘要之後後綴的單行。
#[derive(Debug, Clone, Copy)]
pub enum ForwardLine<'a> {
    Complete {
        offset: u64,
        raw: &'a [u8],
    },
    Oversize {
        offset: u64,
        head: &'a [u8],
        tail: &'a [u8],
        has_uuid_key: bool,
        uuid: Option<&'a str>,
        parent_uuid: Option<&'a str>,
        has_tool_result: bool,
        is_sidechain: bool,
        ends_with_brace: bool,
    },
}

/// 反向掃描每行的回呼控制：繼續往更早的行找，或已得出最終結果立即停止讀取。
pub enum ScanControl {
    Continue,
    Stop(CompactSummary),
}

/// 本次開啟紀錄檔的完整脈絡，傳給外掛的掃描閉包使用。
pub struct ScanContext<'a> {
    pub file: &'a mut File,
    pub file_len: u64,
    pub min_offset: u64,
    pub end_cursor: u64,
    /// 同路徑檔案是否曾被原地截短或覆寫（同一 inode 但內容重寫），供外掛同步失效外部增量快取。
    pub rewritten: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct FileStamp {
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    len: u64,
    modified: Option<std::time::SystemTime>,
    end_cursor: u64,
    head_hash: u64,
}

impl FileStamp {
    fn of(meta: &Metadata, end_cursor: u64, head_hash: u64) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            Self {
                dev: meta.dev(),
                ino: meta.ino(),
                len: meta.len(),
                modified: meta.modified().ok(),
                end_cursor,
                head_hash,
            }
        }
        #[cfg(not(unix))]
        {
            Self {
                len: meta.len(),
                modified: meta.modified().ok(),
                end_cursor,
                head_hash,
            }
        }
    }

    fn was_rewritten_from(&self, prev: &Self) -> bool {
        #[cfg(unix)]
        if self.dev != prev.dev || self.ino != prev.ino {
            return true;
        }
        self.len < prev.len || self.end_cursor < prev.end_cursor || self.head_hash != prev.head_hash
    }
}

fn hash_file_head(file: &mut File, size: u64) -> io::Result<u64> {
    let take_len = (size as usize).min(HEAD_SAMPLE_BYTES);
    if take_len == 0 {
        return Ok(0);
    }
    let mut buf = [0u8; HEAD_SAMPLE_BYTES];
    file.seek(SeekFrom::Start(0))?;
    file.read_exact(&mut buf[..take_len])?;
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in &buf[..take_len] {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x100000001b3);
    }
    Ok(h)
}

/// 依檔案身分（inode、長度、修改時間、檔首指紋）與最後完整行游標驗證的有界快取；I/O 錯誤不寫入快取。
#[derive(Default)]
pub struct CompactCache {
    entries: Mutex<HashMap<PathBuf, (FileStamp, CompactSummary)>>,
}

impl CompactCache {
    pub fn clear(&self) {
        self.entries.lock().unwrap().clear();
    }

    /// 驗證快取、檢查尾端未寫完摘要行、共用單一預算，並在需要重算時呼叫 `compute`。
    pub fn read_or_compute(
        &self,
        path: &Path,
        limits: ScanLimits,
        has_tail_marker: impl Fn(&[u8]) -> bool,
        compute: impl FnOnce(ScanContext<'_>) -> io::Result<CompactSummary>,
    ) -> CompactSummary {
        let mut file = match File::open(path) {
            Ok(file) => file,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                return CompactSummary::not_found()
            }
            Err(_) => return CompactSummary::unreadable(),
        };
        let meta = match file.metadata() {
            Ok(meta) => meta,
            Err(_) => return CompactSummary::unreadable(),
        };
        let size = meta.len();
        let min_offset = size.saturating_sub(limits.budget);
        let end_cursor = match find_complete_end_checked(
            &mut file,
            size,
            min_offset,
            limits.chunk,
            &has_tail_marker,
        ) {
            Ok(TailEnd::Cursor(cursor)) => cursor,
            Ok(TailEnd::Empty) => return CompactSummary::not_found(),
            Ok(TailEnd::UnreadableTail) => return CompactSummary::unreadable(),
            Err(_) => return CompactSummary::unreadable(),
        };
        let head_hash = match hash_file_head(&mut file, size) {
            Ok(h) => h,
            Err(_) => return CompactSummary::unreadable(),
        };
        let stamp = FileStamp::of(&meta, end_cursor, head_hash);
        let rewritten = {
            let guard = self.entries.lock().unwrap();
            if let Some((cached_stamp, summary)) = guard.get(path) {
                if *cached_stamp == stamp {
                    return summary.clone();
                }
                stamp.was_rewritten_from(cached_stamp)
            } else {
                false
            }
        };

        let ctx = ScanContext {
            file: &mut file,
            file_len: size,
            min_offset,
            end_cursor,
            rewritten,
        };
        let summary = match compute(ctx) {
            Ok(summary) => summary,
            // I/O 讀取錯誤不寫入快取，避免暫時性讀取失敗被鎖死到檔案變長為止。
            Err(_) => return CompactSummary::unreadable(),
        };

        let mut guard = self.entries.lock().unwrap();
        if guard.len() >= CACHE_CAP && !guard.contains_key(path) {
            guard.clear();
        }
        guard.insert(path.to_path_buf(), (stamp, summary.clone()));
        summary
    }

    /// 單階段反向掃描的便捷入口。
    pub fn read_or_scan(
        &self,
        path: &Path,
        limits: ScanLimits,
        has_marker: impl Fn(&[u8]) -> bool,
        mut on_line: impl FnMut(&mut File, ScannedLine<'_>) -> io::Result<ScanControl>,
    ) -> CompactSummary {
        self.read_or_compute(path, limits, &has_marker, |ctx| match scan_backward_lines(
            ctx.file,
            ctx.min_offset,
            ctx.end_cursor,
            limits,
            &has_marker,
            &mut on_line,
        )? {
            Some(found) => Ok(found),
            None => Ok(CompactSummary::not_found()),
        })
    }
}

/// 串流反序列化時限制單一字串欄位的最大位元組數，避免畸形超長字串耗盡記憶體。
#[derive(Debug, Clone, Default)]
pub struct BoundedString<const MAX: usize>(pub String);

impl<'de, const MAX: usize> serde::Deserialize<'de> for BoundedString<MAX> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BoundedVisitor<const LIMIT: usize>;

        impl<'de, const LIMIT: usize> Visitor<'de> for BoundedVisitor<LIMIT> {
            type Value = BoundedString<LIMIT>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "長度不超過 {LIMIT} 位元組的字串")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                if v.len() > LIMIT {
                    return Err(E::custom("字串欄位超過允許長度"));
                }
                Ok(BoundedString(v.to_owned()))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                if v.len() > LIMIT {
                    return Err(E::custom("字串欄位超過允許長度"));
                }
                Ok(BoundedString(v))
            }
        }

        deserializer.deserialize_str(BoundedVisitor::<MAX>)
    }
}

/// 對超過 `max_line` 的單行（範圍 `offset .. end`，其中 `file[end - 1] == b'\n'`）執行有界串流反序列化：
/// 僅配置目標結構 `T` 所需的欄位，其餘欄位由 serde 以 `IgnoredAny` 串流跳過，同時驗證整行 JSON 語法合法。
pub fn deserialize_oversize_line<T: DeserializeOwned>(
    file: &mut File,
    offset: u64,
    end: u64,
    max_stream_bytes: u64,
) -> io::Result<Option<T>> {
    let content_end = end.saturating_sub(1);
    if content_end <= offset {
        return Ok(None);
    }
    let len = content_end - offset;
    if len > max_stream_bytes {
        return Ok(None);
    }
    file.seek(SeekFrom::Start(offset))?;
    let reader = BufReader::with_capacity(64 * 1024, (file as &mut dyn Read).take(len));
    Ok(serde_json::from_reader(reader).ok())
}

/// 遮蔽摘要文字中可能殘留的原生對話紀錄檔路徑與 36 字元標準對話 UUID，防止內部對話識別碼外露。
pub fn redact_transcript_identifiers(raw: &str) -> String {
    let path_redacted = redact_transcript_paths(raw);
    redact_standard_uuids(&path_redacted)
}

fn is_path_token_byte(b: u8) -> bool {
    !b.is_ascii_whitespace()
        && !matches!(
            b,
            b'"' | b'\'' | b')' | b'(' | b']' | b'[' | b'>' | b'<' | b',' | b';' | b'`' | b'*'
        )
}

fn looks_like_transcript_path(token: &str) -> bool {
    let windows = crate::winpath::is_absolute(token) || token.starts_with("~\\");
    if !(token.starts_with('/') || token.starts_with("~/") || windows) {
        return false;
    }
    let normalized;
    let token = if windows {
        normalized = crate::winpath::comparison_key(token);
        &normalized
    } else {
        token
    };
    token.ends_with(".jsonl")
        || token.contains("/.claude/")
        || token.contains("/.codex/")
        || token.contains("/.gemini/")
        || token.contains("/antigravity-cli/brain/")
        || token.contains("/.system_generated/logs/transcript")
}

fn redact_transcript_paths(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut last = 0usize;
    let mut i = 0usize;

    while i < bytes.len() {
        let starts_path = matches!(bytes[i], b'/' | b'\\')
            || (bytes[i] == b'~' && matches!(bytes.get(i + 1), Some(b'/' | b'\\')))
            || (bytes[i].is_ascii_alphabetic()
                && bytes.get(i + 1) == Some(&b':')
                && matches!(bytes.get(i + 2), Some(b'/' | b'\\')));
        let boundary_before = i == 0
            || matches!(
                bytes[i - 1],
                b' ' | b'\t'
                    | b'\n'
                    | b'\r'
                    | b':'
                    | b'('
                    | b'['
                    | b'<'
                    | b'"'
                    | b'\''
                    | b'`'
                    | b'='
            );
        if starts_path && boundary_before {
            // 引號內的 Windows 路徑可能有空白。先辨識完整值，避免把路徑前半洩漏到摘要。
            if let Some(quote @ (b'"' | b'\'' | b'`')) = i.checked_sub(1).map(|j| bytes[j]) {
                let quoted_end = bytes[i..]
                    .iter()
                    .position(|&b| b == quote || matches!(b, b'\n' | b'\r'))
                    .map(|j| i + j);
                if let Some(end) = quoted_end.filter(|&end| bytes[end] == quote) {
                    if input.get(i..end).is_some_and(|candidate| {
                        crate::winpath::is_absolute(candidate)
                            && looks_like_transcript_path(candidate)
                    }) {
                        out.push_str(&input[last..i]);
                        out.push_str("[已隐去记录路径]");
                        last = end;
                        i = end;
                        continue;
                    }
                }
            }
            let mut end = i;
            while end < bytes.len() && is_path_token_byte(bytes[end]) {
                end += 1;
            }
            // 去除句尾標點（如英文句點或冒號），保留給外圍正文。
            while end > i && matches!(bytes[end - 1], b'.' | b':') {
                end -= 1;
            }
            if let Some(candidate) = input.get(i..end) {
                if looks_like_transcript_path(candidate) {
                    out.push_str(&input[last..i]);
                    out.push_str("[已隐去记录路径]");
                    last = end;
                    i = end;
                    continue;
                }
            }
        }
        i += 1;
    }
    if last == 0 {
        return input.to_owned();
    }
    out.push_str(&input[last..]);
    out
}

fn is_standard_uuid_bytes(slice: &[u8]) -> bool {
    if slice.len() != 36 {
        return false;
    }
    for (idx, &b) in slice.iter().enumerate() {
        if matches!(idx, 8 | 13 | 18 | 23) {
            if b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

fn is_uuid_neighbor_alnum(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'-'
}

fn redact_standard_uuids(input: &str) -> String {
    let bytes = input.as_bytes();
    if bytes.len() < 36 {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let mut last = 0usize;
    let mut i = 0usize;

    while i + 36 <= bytes.len() {
        let before_ok = i == 0 || !is_uuid_neighbor_alnum(bytes[i - 1]);
        let after_ok = i + 36 == bytes.len() || !is_uuid_neighbor_alnum(bytes[i + 36]);
        if before_ok
            && after_ok
            && input.is_char_boundary(i)
            && input.is_char_boundary(i + 36)
            && is_standard_uuid_bytes(&bytes[i..i + 36])
        {
            out.push_str(&input[last..i]);
            out.push_str("[已隐去会话ID]");
            i += 36;
            last = i;
            continue;
        }
        i += 1;
    }
    if last == 0 {
        return input.to_owned();
    }
    out.push_str(&input[last..]);
    out
}

/// 按 Unicode 字元邊界修剪摘要正文；超過 `max_chars` 時保留頭尾並插入截短標記，回傳 `(text, truncated)`。
pub fn finalize_summary_text(raw: &str, max_chars: usize) -> (String, bool) {
    let trimmed = raw.trim();
    let total = trimmed.chars().count();
    if total <= max_chars {
        return (trimmed.to_string(), false);
    }
    let marker = "\n〔摘要已截短〕\n";
    let marker_chars = marker.chars().count();
    if max_chars <= marker_chars + 2 {
        return (trimmed.chars().take(max_chars).collect(), true);
    }
    let keep = max_chars - marker_chars;
    let head_len = keep / 2 + keep % 2;
    let tail_len = keep / 2;
    let head: String = trimmed.chars().take(head_len).collect();
    let tail: String = trimmed.chars().skip(total - tail_len).collect();
    (format!("{head}{marker}{tail}"), true)
}

/// 組成已核實的 `Available` 結果，統一套用紀錄路徑／對話 UUID 遮蔽、字元邊界截短與來源截斷標記。
pub fn available_summary(
    raw_text: &str,
    at: Option<u64>,
    uncovered_turns: u64,
    count_exact: bool,
    source_truncated: bool,
    max_chars: usize,
) -> CompactSummary {
    available_summary_opt(
        raw_text,
        at,
        Some(uncovered_turns),
        count_exact,
        source_truncated,
        max_chars,
    )
}

/// 組成已核實的 `Available` 結果，允許在不精確且無法保證可靠下限時以 `None` 表示「后续轮数未知」。
pub fn available_summary_opt(
    raw_text: &str,
    at: Option<u64>,
    uncovered_turns: Option<u64>,
    count_exact: bool,
    source_truncated: bool,
    max_chars: usize,
) -> CompactSummary {
    let redacted = redact_transcript_identifiers(raw_text);
    let (text, length_truncated) = finalize_summary_text(&redacted, max_chars);
    if text.is_empty() {
        return CompactSummary::unreadable();
    }
    CompactSummary {
        status: CompactSummaryStatus::Available,
        text: Some(text),
        at,
        uncovered_turns,
        count_exact,
        truncated: source_truncated || length_truncated,
    }
}

enum TailEnd {
    Empty,
    UnreadableTail,
    Cursor(u64),
}

/// 支援跨區塊反向掃描時的關鍵字接縫檢查器。
#[derive(Default)]
struct SeamMatcher {
    matched: bool,
    right_seam: Vec<u8>,
}

impl SeamMatcher {
    fn prepend(&mut self, seg: &[u8], has_marker: &impl Fn(&[u8]) -> bool) {
        if seg.is_empty() {
            return;
        }
        if !self.matched {
            self.matched = has_marker(seg);
        }
        if !self.matched && !self.right_seam.is_empty() {
            let left_tail = &seg[seg.len().saturating_sub(SEAM_BYTES)..];
            let mut seam = Vec::with_capacity(left_tail.len() + self.right_seam.len());
            seam.extend_from_slice(left_tail);
            seam.extend_from_slice(&self.right_seam);
            self.matched = has_marker(&seam);
        }
        let mut next_seam = seg[..seg.len().min(SEAM_BYTES)].to_vec();
        if next_seam.len() < SEAM_BYTES && !self.right_seam.is_empty() {
            let need = (SEAM_BYTES - next_seam.len()).min(self.right_seam.len());
            next_seam.extend_from_slice(&self.right_seam[..need]);
        }
        self.right_seam = next_seam;
    }
}

/// 從檔尾在 `[min_offset .. size)` 內尋找最後一個換行符：
/// - 若最後一段未換行的尾行帶有壓縮標記，回傳 `TailEnd::UnreadableTail`，防止跳過正在寫入的新摘要而回傳舊摘要；
/// - 若尾行只是普通未寫完對話行，回傳 `TailEnd::Cursor` 安全跳過。
fn find_complete_end_checked(
    file: &mut File,
    size: u64,
    min_offset: u64,
    chunk_size: usize,
    has_marker: &impl Fn(&[u8]) -> bool,
) -> io::Result<TailEnd> {
    if size == 0 {
        return Ok(TailEnd::Empty);
    }
    let mut pos = size;
    let mut buf = vec![0u8; chunk_size.max(1024)];
    let mut tail_matcher = SeamMatcher::default();

    while pos > min_offset {
        let start = pos.saturating_sub(buf.len() as u64).max(min_offset);
        let len = (pos - start) as usize;
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(&mut buf[..len])?;
        if let Some(idx) = memchr::memrchr(b'\n', &buf[..len]) {
            tail_matcher.prepend(&buf[idx + 1..len], has_marker);
            if tail_matcher.matched {
                return Ok(TailEnd::UnreadableTail);
            }
            return Ok(TailEnd::Cursor(start + idx as u64 + 1));
        }
        tail_matcher.prepend(&buf[..len], has_marker);
        pos = start;
    }

    if tail_matcher.matched {
        Ok(TailEnd::UnreadableTail)
    } else {
        Ok(TailEnd::Empty)
    }
}

enum PendingLine {
    Within {
        rev_parts: Vec<Vec<u8>>,
        total: usize,
    },
    Oversize {
        matcher: SeamMatcher,
    },
}

impl Default for PendingLine {
    fn default() -> Self {
        Self::Within {
            rev_parts: Vec::new(),
            total: 0,
        }
    }
}

impl PendingLine {
    fn is_empty(&self) -> bool {
        matches!(self, Self::Within { total: 0, .. })
    }

    fn prepend(&mut self, seg: &[u8], max_line: usize, has_marker: &impl Fn(&[u8]) -> bool) {
        if seg.is_empty() {
            return;
        }
        match self {
            Self::Within { rev_parts, total } if *total + seg.len() <= max_line => {
                *total += seg.len();
                rev_parts.push(seg.to_vec());
            }
            Self::Within { rev_parts, .. } => {
                let mut matcher = SeamMatcher::default();
                for part in rev_parts.iter() {
                    matcher.prepend(part, has_marker);
                }
                matcher.prepend(seg, has_marker);
                *self = Self::Oversize { matcher };
            }
            Self::Oversize { matcher } => {
                matcher.prepend(seg, has_marker);
            }
        }
    }

    fn finish_with_head<R>(
        &mut self,
        offset: u64,
        end: u64,
        head: &[u8],
        max_line: usize,
        has_marker: &impl Fn(&[u8]) -> bool,
        mut emit: impl FnMut(ScannedLine<'_>) -> io::Result<Option<R>>,
    ) -> io::Result<Option<R>> {
        let state = std::mem::take(self);
        match state {
            Self::Within { total: 0, .. } => {
                let line = strip_cr(head);
                if line.is_empty() {
                    return Ok(None);
                }
                if line.len() <= max_line {
                    emit(ScannedLine::Complete {
                        offset,
                        end,
                        raw: line,
                    })
                } else {
                    emit(ScannedLine::Oversize {
                        offset,
                        end,
                        has_marker: has_marker(line),
                    })
                }
            }
            Self::Within { rev_parts, total } if head.len() + total <= max_line => {
                let mut full = Vec::with_capacity(head.len() + total);
                full.extend_from_slice(head);
                for part in rev_parts.iter().rev() {
                    full.extend_from_slice(part);
                }
                let line = strip_cr(&full);
                if line.is_empty() {
                    Ok(None)
                } else {
                    emit(ScannedLine::Complete {
                        offset,
                        end,
                        raw: line,
                    })
                }
            }
            other => {
                let mut temp = other;
                temp.prepend(head, max_line, has_marker);
                let matched = match temp {
                    Self::Oversize { matcher } => matcher.matched,
                    Self::Within { .. } => false,
                };
                emit(ScannedLine::Oversize {
                    offset,
                    end,
                    has_marker: matched,
                })
            }
        }
    }
}

fn strip_cr(raw: &[u8]) -> &[u8] {
    raw.strip_suffix(b"\r").unwrap_or(raw)
}

/// 從 `end_cursor`（已知 `file[end_cursor - 1] == b'\n'`）分塊往回掃描至 `min_offset`。
pub fn scan_backward_lines(
    file: &mut File,
    min_offset: u64,
    end_cursor: u64,
    limits: ScanLimits,
    has_marker: impl Fn(&[u8]) -> bool,
    mut on_line: impl FnMut(&mut File, ScannedLine<'_>) -> io::Result<ScanControl>,
) -> io::Result<Option<CompactSummary>> {
    if end_cursor == 0 {
        return Ok(None);
    }
    let mut scan_pos = end_cursor - 1;
    if scan_pos < min_offset {
        return Ok(None);
    }
    let chunk_cap = limits.chunk.max(64);
    let mut buf = vec![0u8; chunk_cap + 1];
    let mut pending = PendingLine::default();
    let mut starts_at_line_boundary = min_offset == 0;
    let mut current_line_end = end_cursor;

    while scan_pos > min_offset {
        let chunk_start = scan_pos.saturating_sub(chunk_cap as u64).max(min_offset);
        let check_prev = chunk_start == min_offset && min_offset > 0;
        let read_start = if check_prev {
            chunk_start - 1
        } else {
            chunk_start
        };
        let read_len = (scan_pos - read_start) as usize;
        file.seek(SeekFrom::Start(read_start))?;
        file.read_exact(&mut buf[..read_len])?;
        let chunk = if check_prev {
            starts_at_line_boundary = buf[0] == b'\n';
            &buf[1..read_len]
        } else {
            &buf[..read_len]
        };

        let mut right = chunk.len();
        for idx in memchr::memrchr_iter(b'\n', chunk) {
            let seg = &chunk[idx + 1..right];
            let nl_pos = chunk_start + idx as u64;
            let line_offset = nl_pos + 1;
            let line_end = current_line_end;
            current_line_end = nl_pos + 1;
            if let Some(done) = pending.finish_with_head(
                line_offset,
                line_end,
                seg,
                limits.max_line,
                &has_marker,
                |scanned| match on_line(file, scanned)? {
                    ScanControl::Continue => Ok(None),
                    ScanControl::Stop(summary) => Ok(Some(summary)),
                },
            )? {
                return Ok(Some(done));
            }
            right = idx;
        }
        pending.prepend(&chunk[..right], limits.max_line, &has_marker);
        scan_pos = chunk_start;
    }

    if scan_pos == min_offset
        && min_offset > 0
        && current_line_end == end_cursor
        && pending.is_empty()
    {
        // 剛好只有 1 byte 的特殊情況已在上方涵蓋；此處保持不變。
    }

    if starts_at_line_boundary && !pending.is_empty() {
        if let Some(done) = pending.finish_with_head(
            min_offset,
            current_line_end,
            &[],
            limits.max_line,
            &has_marker,
            |scanned| match on_line(file, scanned)? {
                ScanControl::Continue => Ok(None),
                ScanControl::Stop(summary) => Ok(Some(summary)),
            },
        )? {
            return Ok(Some(done));
        }
    }
    Ok(None)
}

fn push_rolling_tail(tail_buf: &mut Vec<u8>, seg: &[u8], cap: usize) {
    if seg.is_empty() {
        return;
    }
    if seg.len() >= cap {
        tail_buf.clear();
        tail_buf.extend_from_slice(&seg[seg.len() - cap..]);
        return;
    }
    let total = tail_buf.len() + seg.len();
    if total > cap {
        let drop_n = total - cap;
        tail_buf.drain(..drop_n);
    }
    tail_buf.extend_from_slice(seg);
}

/// 串流掃描超長 JSON 行時提取少量固定鍵（`uuid`、`parentUuid`、`tool_result`、`isSidechain`）的有界狀態，
/// 避免把超長工具結果整行載入記憶體，同時保留 `parentUuid` 樹鏈不斷裂。
const OVERSIZE_KEY_SEAM_BYTES: usize = 160;
const OVERSIZE_ID_MAX_BYTES: usize = 64;

#[derive(Default)]
struct OversizeLineMeta {
    has_uuid_key: bool,
    uuid: Option<String>,
    uuid_is_standard: bool,
    parent_uuid: Option<String>,
    has_tool_result: bool,
    is_sidechain: bool,
    seam: Vec<u8>,
}

impl OversizeLineMeta {
    fn clear(&mut self) {
        self.has_uuid_key = false;
        self.uuid = None;
        self.uuid_is_standard = false;
        self.parent_uuid = None;
        self.has_tool_result = false;
        self.is_sidechain = false;
        self.seam.clear();
    }

    fn feed(&mut self, seg: &[u8]) {
        if seg.is_empty() {
            return;
        }
        if !self.seam.is_empty() {
            let right_head = &seg[..seg.len().min(OVERSIZE_KEY_SEAM_BYTES)];
            let mut joined = Vec::with_capacity(self.seam.len() + right_head.len());
            joined.extend_from_slice(&self.seam);
            joined.extend_from_slice(right_head);
            self.scan_slice(&joined);
        }
        self.scan_slice(seg);
        push_rolling_tail(&mut self.seam, seg, OVERSIZE_KEY_SEAM_BYTES);
    }

    fn scan_slice(&mut self, data: &[u8]) {
        for pos in memchr::memmem::find_iter(data, br#""uuid""#) {
            if !is_unescaped_json_key(data, pos) {
                continue;
            }
            self.has_uuid_key = true;
            if let Some(val) = parse_json_string_after_key(data, pos + 6) {
                let is_std = is_standard_uuid_bytes(val.as_bytes());
                // 優先保留標準 36 字元 UUID；同等級則保留最後出現者（頂層 uuid 常位於超長工具結果之後）。
                if is_std || !self.uuid_is_standard {
                    self.uuid = Some(val.to_string());
                    self.uuid_is_standard = is_std;
                }
            }
        }
        if self.parent_uuid.is_none() {
            for pos in memchr::memmem::find_iter(data, br#""parentUuid""#) {
                if !is_unescaped_json_key(data, pos) {
                    continue;
                }
                if let Some(val) = parse_json_string_after_key(data, pos + 12) {
                    self.parent_uuid = Some(val.to_string());
                    break;
                }
            }
        }
        if !self.has_tool_result {
            for needle in [
                br#""tool_result""#.as_slice(),
                br#""toolUseResult""#.as_slice(),
            ] {
                for pos in memchr::memmem::find_iter(data, needle) {
                    if !is_escaped_at(data, pos) {
                        self.has_tool_result = true;
                        break;
                    }
                }
                if self.has_tool_result {
                    break;
                }
            }
        }
        if !self.is_sidechain {
            for pos in memchr::memmem::find_iter(data, br#""isSidechain""#) {
                if !is_unescaped_json_key(data, pos) {
                    continue;
                }
                if starts_with_json_bool_true(data, pos + 13) {
                    self.is_sidechain = true;
                    break;
                }
            }
        }
    }
}

fn is_escaped_at(data: &[u8], pos: usize) -> bool {
    let mut slashes = 0usize;
    let mut idx = pos;
    while idx > 0 && data[idx - 1] == b'\\' {
        slashes += 1;
        idx -= 1;
    }
    slashes % 2 == 1
}

/// 確認 `pos` 處的引號開頭鍵不在跳脫字串內，且其前一個非空白字元為 `{` 或 `,`（JSON 物件鍵邊界）。
fn is_unescaped_json_key(data: &[u8], pos: usize) -> bool {
    if is_escaped_at(data, pos) {
        return false;
    }
    let mut i = pos;
    while i > 0 && data[i - 1].is_ascii_whitespace() {
        i -= 1;
    }
    i > 0 && matches!(data[i - 1], b'{' | b',')
}

fn skip_json_colon_ws(data: &[u8], mut i: usize) -> Option<usize> {
    while i < data.len() && data[i].is_ascii_whitespace() {
        i += 1;
    }
    if data.get(i).copied() != Some(b':') {
        return None;
    }
    i += 1;
    while i < data.len() && data[i].is_ascii_whitespace() {
        i += 1;
    }
    Some(i)
}

fn parse_json_string_after_key(data: &[u8], after_key: usize) -> Option<&str> {
    let i = skip_json_colon_ws(data, after_key)?;
    if data.get(i).copied() != Some(b'"') {
        return None;
    }
    let start = i + 1;
    let max_end = (start + OVERSIZE_ID_MAX_BYTES).min(data.len());
    let mut end = start;
    while end < max_end {
        let b = data[end];
        if b == b'"' {
            if end == start {
                return None;
            }
            return std::str::from_utf8(&data[start..end]).ok();
        }
        if b == b'\\' || b < 0x20 {
            return None;
        }
        end += 1;
    }
    None
}

fn starts_with_json_bool_true(data: &[u8], after_key: usize) -> bool {
    let Some(i) = skip_json_colon_ws(data, after_key) else {
        return false;
    };
    data.get(i..i + 4) == Some(b"true")
}

/// 從已定位的 `start` 正向分塊串流讀取至 `end`（已知 `end` 落在換行邊界），
/// 超過 `max_line` 的行不整行載入記憶體，只傳出行首前綴、行尾後綴與結尾括號檢查。
pub fn scan_forward_range(
    file: &mut File,
    start: u64,
    end: u64,
    chunk_size: usize,
    max_line: usize,
    mut on_line: impl FnMut(ForwardLine<'_>) -> bool,
) -> io::Result<()> {
    if start >= end {
        return Ok(());
    }
    file.seek(SeekFrom::Start(start))?;
    let mut remaining = end - start;
    let mut buf = vec![0u8; chunk_size.max(1024)];
    let mut line_buf: Vec<u8> = Vec::new();
    let mut tail_buf: Vec<u8> = Vec::new();
    let mut meta = OversizeLineMeta::default();
    let mut oversize = false;
    let mut line_offset = start;
    let mut pos = start;

    while remaining > 0 {
        let to_read = (remaining as usize).min(buf.len());
        file.read_exact(&mut buf[..to_read])?;
        remaining -= to_read as u64;
        let chunk = &buf[..to_read];

        let mut seg_start = 0usize;
        for nl_idx in memchr::memchr_iter(b'\n', chunk) {
            let seg = &chunk[seg_start..nl_idx];
            if !oversize && line_buf.is_empty() {
                let raw = strip_cr(seg);
                if !raw.is_empty() {
                    let cont = if raw.len() <= max_line {
                        on_line(ForwardLine::Complete {
                            offset: line_offset,
                            raw,
                        })
                    } else {
                        let tail = &raw[raw.len().saturating_sub(OVERSIZE_HEAD_BYTES)..];
                        let last_b = tail
                            .iter()
                            .rev()
                            .copied()
                            .find(|b| !b.is_ascii_whitespace());
                        meta.clear();
                        meta.feed(raw);
                        on_line(ForwardLine::Oversize {
                            offset: line_offset,
                            head: &raw[..raw.len().min(OVERSIZE_HEAD_BYTES)],
                            tail,
                            has_uuid_key: meta.has_uuid_key,
                            uuid: meta.uuid.as_deref(),
                            parent_uuid: meta.parent_uuid.as_deref(),
                            has_tool_result: meta.has_tool_result,
                            is_sidechain: meta.is_sidechain,
                            ends_with_brace: last_b == Some(b'}'),
                        })
                    };
                    if !cont {
                        return Ok(());
                    }
                }
            } else if !oversize && line_buf.len() + seg.len() <= max_line {
                line_buf.extend_from_slice(seg);
                let raw = strip_cr(&line_buf);
                if !raw.is_empty()
                    && !on_line(ForwardLine::Complete {
                        offset: line_offset,
                        raw,
                    })
                {
                    return Ok(());
                }
                line_buf.clear();
            } else {
                if !oversize {
                    push_rolling_tail(&mut tail_buf, &line_buf, OVERSIZE_HEAD_BYTES);
                    meta.clear();
                    meta.feed(&line_buf);
                    line_buf.truncate(OVERSIZE_HEAD_BYTES);
                }
                if line_buf.len() < OVERSIZE_HEAD_BYTES {
                    let need = (OVERSIZE_HEAD_BYTES - line_buf.len()).min(seg.len());
                    line_buf.extend_from_slice(&seg[..need]);
                }
                push_rolling_tail(&mut tail_buf, seg, OVERSIZE_HEAD_BYTES);
                meta.feed(seg);
                let tail_clean = strip_cr(&tail_buf);
                let last_b = tail_clean
                    .iter()
                    .rev()
                    .copied()
                    .find(|b| !b.is_ascii_whitespace());
                let cont = on_line(ForwardLine::Oversize {
                    offset: line_offset,
                    head: &line_buf,
                    tail: tail_clean,
                    has_uuid_key: meta.has_uuid_key,
                    uuid: meta.uuid.as_deref(),
                    parent_uuid: meta.parent_uuid.as_deref(),
                    has_tool_result: meta.has_tool_result,
                    is_sidechain: meta.is_sidechain,
                    ends_with_brace: last_b == Some(b'}'),
                });
                line_buf.clear();
                tail_buf.clear();
                meta.clear();
                oversize = false;
                if !cont {
                    return Ok(());
                }
            }
            line_offset = pos + nl_idx as u64 + 1;
            seg_start = nl_idx + 1;
        }

        if seg_start < chunk.len() {
            let tail = &chunk[seg_start..];
            if !oversize && line_buf.len() + tail.len() <= max_line {
                line_buf.extend_from_slice(tail);
            } else {
                if !oversize {
                    push_rolling_tail(&mut tail_buf, &line_buf, OVERSIZE_HEAD_BYTES);
                    meta.clear();
                    meta.feed(&line_buf);
                    line_buf.truncate(OVERSIZE_HEAD_BYTES);
                    oversize = true;
                }
                if line_buf.len() < OVERSIZE_HEAD_BYTES {
                    let need = (OVERSIZE_HEAD_BYTES - line_buf.len()).min(tail.len());
                    line_buf.extend_from_slice(&tail[..need]);
                }
                push_rolling_tail(&mut tail_buf, tail, OVERSIZE_HEAD_BYTES);
                meta.feed(tail);
            }
        }
        pos += to_read as u64;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn redacts_windows_transcript_paths_with_no_change_to_relatives() {
        let text = r"C:\Users\Demo\.CLAUDE\projects\session.JSONL \\server\share\.claude\projects\record ~\.claude\projects\old relative\.claude\project";
        assert_eq!(
            redact_transcript_paths(r#"Read "C:\Users\Jane Doe\.claude\projects\record.jsonl"."#),
            r#"Read "[已隐去记录路径]"."#
        );
        assert_eq!(
            redact_transcript_paths(text),
            r"[已隐去记录路径] [已隐去记录路径] [已隐去记录路径] relative\.claude\project"
        );
    }

    #[test]
    fn backward_scanner_skips_plain_tail_and_reports_exact_offsets() {
        let mut tmp = tempfile::NamedTempFile::new().unwrap();
        let long_body = "x".repeat(200);
        // 第 1 行：普通行；第 2 行：跨越多個小區塊且結尾帶壓縮標記的超長行；第 3 行：完整行；尾端：不帶標記的普通半行。
        let content =
            format!("first\n{long_body}\"MARKER_AT_END\"\nthird\nunfinished_plain_without_newline");
        write!(tmp, "{content}").unwrap();

        let limits = ScanLimits {
            budget: 4096,
            chunk: 64,
            max_line: 120,
            max_stream_line: 4096,
            max_chars: 100,
        };
        let mut seen = Vec::new();
        let cache = CompactCache::default();
        let result = cache.read_or_scan(
            tmp.path(),
            limits,
            |bytes| memchr::memmem::find(bytes, b"\"MARKER_AT_END\"").is_some(),
            |_file, line| {
                match line {
                    ScannedLine::Complete { offset, end, raw } => {
                        seen.push(format!(
                            "ok@{offset}..{end}:{}",
                            String::from_utf8_lossy(raw)
                        ));
                    }
                    ScannedLine::Oversize {
                        offset,
                        end,
                        has_marker,
                    } => {
                        seen.push(format!("oversize@{offset}..{end}:{has_marker}"));
                    }
                }
                Ok(ScanControl::Continue)
            },
        );
        assert_eq!(result.status, CompactSummaryStatus::NotFound);
        let second_end = 6 + 200 + "\"MARKER_AT_END\"\n".len();
        let third_end = second_end + "third\n".len();
        assert_eq!(
            seen,
            [
                format!("ok@{second_end}..{third_end}:third"),
                format!("oversize@6..{second_end}:true"),
                "ok@0..6:first".to_string(),
            ]
        );
    }

    #[test]
    fn unfinished_tail_with_marker_returns_unreadable_without_falling_back() {
        let limits = ScanLimits {
            budget: 4096,
            chunk: 64,
            max_line: 120,
            max_stream_line: 4096,
            max_chars: 100,
        };
        let cache = CompactCache::default();
        // 尾端未換行的半行若帶有壓縮標記，直接回傳 Unreadable，不掃描或回傳較舊行。
        let mut tmp = tempfile::NamedTempFile::new().unwrap();
        write!(
            tmp,
            "first\n\"MARKER_AT_END\"_old_complete\nwriting_new_\"MARKER_AT_END\"_half"
        )
        .unwrap();
        let res = cache.read_or_scan(
            tmp.path(),
            limits,
            |bytes| memchr::memmem::find(bytes, b"\"MARKER_AT_END\"").is_some(),
            |_file, _line| {
                panic!("尾端帶有未寫完的新摘要標記時不應繼續往前讀取舊摘要");
            },
        );
        assert_eq!(res.status, CompactSummaryStatus::Unreadable);
    }

    #[test]
    fn utf8_truncation_preserves_multibyte_boundaries_and_keeps_head_and_tail() {
        let text = format!("開頭段落🎉{}結尾結論🚀", "中".repeat(200));
        let (shortened, truncated) = finalize_summary_text(&text, 40);
        assert!(truncated);
        assert!(shortened.starts_with("開頭段落🎉"));
        assert!(shortened.ends_with("結尾結論🚀"));
        assert!(shortened.contains("〔摘要已截短〕"));
        assert!(shortened.chars().count() <= 40);

        let (untouched, truncated_short) = finalize_summary_text("簡短摘要", 40);
        assert!(!truncated_short);
        assert_eq!(untouched, "簡短摘要");
    }

    #[test]
    fn identifier_redaction_masks_transcript_paths_and_uuids_without_touching_code_refs() {
        let raw_with_leaks = "任務 T206 提交 5dadd1ed 參考 server/src/harness/compact.rs，\
            原紀錄位於 /root/.claude/projects/-srv-projects-demo/fd468822-134f-4768-91b0-08618ca01fb8.jsonl，\
            會話 ID 為 20434c46-134f-4768-91b0-08618ca01fb8。";
        let redacted = redact_transcript_identifiers(raw_with_leaks);
        assert!(redacted.contains("T206"));
        assert!(redacted.contains("5dadd1ed"));
        assert!(redacted.contains("server/src/harness/compact.rs"));
        assert!(!redacted.contains("fd468822-134f-4768-91b0-08618ca01fb8"));
        assert!(!redacted.contains("20434c46-134f-4768-91b0-08618ca01fb8"));
        assert!(!redacted.contains(".jsonl"));
        assert!(redacted.contains("[已隐去记录路径]"));
        assert!(redacted.contains("[已隐去会话ID]"));
    }

    #[test]
    fn cache_invalidates_on_append_in_place_truncate_rewrite_and_inode_rotation_without_forget() {
        use crate::harness::{Harness, Harnesses};

        let dir = tempfile::tempdir().unwrap();
        // 設定指向不存在目錄的假設定路徑，確保三個外掛在不依賴任何外部 CLI 二進位檔或憑據的情況下純離線運作。
        let harnesses = Harnesses::new(&dir.path().join("no-claude"), &dir.path().join("no-codex"))
            .with_agy(&dir.path().join("no-agy"));

        let claude: &dyn Harness = harnesses.of("claude").unwrap();
        let log = dir.path().join("cache-test.jsonl");

        // 初始寫入第 1 份摘要（0 輪未涵蓋）。
        std::fs::write(
            &log,
            "{\"type\":\"user\",\"isCompactSummary\":true,\"uuid\":\"s1\",\"timestamp\":\"2026-12-06T06:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"摘要版本一\"}}\n",
        )
        .unwrap();
        let r1 = claude.latest_compact_summary(&log);
        assert_eq!(r1.text.as_deref(), Some("摘要版本一"));
        assert_eq!(r1.uncovered_turns, Some(0));

        // 1. 追加（append）一輪真實提問，不呼叫 forget()：快取須自動失效並算出 1 輪。
        {
            let mut f = std::fs::OpenOptions::new().append(true).open(&log).unwrap();
            writeln!(
                f,
                "{{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":\"s1\",\"timestamp\":\"2026-12-06T06:01:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"追加的新一轮提问\"}}}}"
            )
            .unwrap();
        }
        let r2 = claude.latest_compact_summary(&log);
        assert_eq!(r2.text.as_deref(), Some("摘要版本一"));
        assert_eq!(r2.uncovered_turns, Some(1));

        // 2. 同一 inode 原地截短並重寫（copytruncate，且刻意讓檔案總長度與舊檔相同），不呼叫 forget()：須讀出新摘要。
        let old_len = std::fs::metadata(&log).unwrap().len() as usize;
        let mut rewritten = String::from(
            "{\"type\":\"user\",\"isCompactSummary\":true,\"uuid\":\"s2\",\"timestamp\":\"2026-12-06T07:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"原地截短重写后的摘要",
        );
        let tail_close = "\"}}\n";
        if rewritten.len() + tail_close.len() < old_len {
            rewritten.push_str(&"!".repeat(old_len - rewritten.len() - tail_close.len()));
        }
        rewritten.push_str(tail_close);
        {
            let mut f = std::fs::OpenOptions::new()
                .write(true)
                .truncate(true)
                .open(&log)
                .unwrap();
            f.write_all(rewritten.as_bytes()).unwrap();
        }
        let r3 = claude.latest_compact_summary(&log);
        assert!(r3
            .text
            .as_deref()
            .unwrap_or_default()
            .starts_with("原地截短重写后的摘要"));
        assert_eq!(r3.uncovered_turns, Some(0));

        // 3. 輪替（建立新 inode 後 rename 覆蓋原路徑），不呼叫 forget()：須讀出輪替後的新內容。
        let rotated = dir.path().join("cache-test.rotated.jsonl");
        std::fs::write(
            &rotated,
            "{\"type\":\"user\",\"isCompactSummary\":true,\"uuid\":\"s3\",\"timestamp\":\"2026-12-06T08:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"轮替新文件摘要\"}}\n",
        )
        .unwrap();
        std::fs::rename(&rotated, &log).unwrap();
        let r4 = claude.latest_compact_summary(&log);
        assert_eq!(r4.text.as_deref(), Some("轮替新文件摘要"));
        assert_eq!(r4.uncovered_turns, Some(0));

        // 確認 Codex 與 Antigravity 離線介面同樣正常運作。
        let codex_log = dir.path().join("r.jsonl");
        std::fs::write(
            &codex_log,
            "{\"timestamp\":\"2026-12-06T06:00:00Z\",\"type\":\"compacted\",\"payload\":{\"message\":\"Codex 离线摘要\",\"replacement_history\":[]}}\n",
        )
        .unwrap();
        let agy_log = dir.path().join("transcript_full.jsonl");
        std::fs::write(
            &agy_log,
            "{\"step_index\":1,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"status\":\"DONE\",\"created_at\":\"2026-12-06T06:00:00Z\",\"content\":\"<summary>\\nAntigravity 离线摘要\\n</summary>\"}\n",
        )
        .unwrap();
        assert_eq!(
            harnesses
                .of("codex")
                .unwrap()
                .latest_compact_summary(&codex_log)
                .text
                .as_deref(),
            Some("Codex 离线摘要")
        );
        assert_eq!(
            harnesses
                .of("agy")
                .unwrap()
                .latest_compact_summary(&agy_log)
                .text
                .as_deref(),
            Some("Antigravity 离线摘要")
        );
    }
}
