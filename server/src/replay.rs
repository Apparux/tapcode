use anyhow::{bail, Context, Result};
use std::{
    collections::VecDeque,
    fmt::Write as _,
    fs::{self, File, OpenOptions},
    io::{self, BufReader, IoSlice, Read, Write},
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub struct Frame {
    pub sequence: u64,
    pub data: Vec<u8>,
}

/// 終端改大小的一筆紀錄：序號 `after` 那一框輸出寫進回放之後，PTY 變成 `cols` 欄 `rows` 列（會話開始時的大小記在 0）。
/// 輸出是照當時的大小畫的：頁面照順序改大小再解析，畫面才跟當時看著的那一台一樣（bash 這類改大小時重畫提示符的程式，
/// 照現在的大小解析會多清掉或多留下一兩行）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Resize {
    pub after: u64,
    pub cols: u16,
    pub rows: u16,
}

pub struct Batch {
    pub frames: Vec<Frame>,
    pub latest: u64,
    pub first: u64,
    pub gap: bool,
    /// 跟這一段輸出一起送的改大小（見 `batch_sizes`）：先是第一框那時的大小，接著是這一段裡的每一次改大小。
    /// 沒有紀錄的（舊版的後端開、已經結束的會話）是空的，頁面照 PTY 現在的大小解析。
    pub sizes: Vec<Resize>,
    /// `tail` 跳過了較早輸出時，截至跳過處仍開啟的關鍵 DEC 私有模式還原序列（全螢幕緩衝排在最前）；
    /// 未跳過或 `after` 增量讀取時為空字串。
    pub modes: String,
}

/// 改大小的紀錄存在回放資料夾裡的這個檔（跟 sessions.rs 的 `PASTE_FILE` 放在一起，刪除會話時跟著整個資料夾刪掉）：
/// 一行一筆「序號 欄 列」，照發生的順序接在後面寫；丟掉前面的分段時重寫成還用得到的那幾筆。分段檔（`.rpl`）的格式不變：
/// 舊版的後端（回到上一版）只讀 `.rpl`，不理這個檔，也不更新它（之後再換回新版時，那段期間的改大小照最後記的算）。
const SIZES_FILE: &str = "sizes";
/// 重寫時先寫到這裡再換上，寫到一半斷電也不會留下半份。
const SIZES_TEMP: &str = "sizes.tmp";
/// 最多留這麼多筆：頁面接上時照順序一筆一筆改大小（每次都要重排整個終端），正常用一天也只有幾十到幾百筆；
/// 出錯一直改大小的時候丟掉最早的，那一段照留下的最早一筆解析。
const SIZES_LIMIT: usize = 1000;

/// 讀改大小的紀錄與檔案的行數（含被後面蓋掉的）。沒寫完（沒有換行）、讀不懂的行略過；沒有檔案是空的。
fn read_sizes(root: &Path) -> (Vec<Resize>, usize) {
    let Ok(text) = fs::read(root.join(SIZES_FILE)) else {
        return (Vec::new(), 0);
    };
    let mut sizes = Vec::new();
    let mut lines = 0;
    for line in text.split_inclusive(|byte| *byte == b'\n') {
        // 最後一行沒有換行：寫到一半就停了，不算。
        let Some(line) = line.strip_suffix(b"\n") else {
            break;
        };
        lines += 1;
        if let Some(size) = parse_size(line) {
            push_size(&mut sizes, size);
        }
    }
    (sizes, lines)
}

fn parse_size(line: &[u8]) -> Option<Resize> {
    let mut fields = std::str::from_utf8(line).ok()?.split(' ');
    let size = Resize {
        after: fields.next()?.parse().ok()?,
        cols: fields.next()?.parse().ok()?,
        rows: fields.next()?.parse().ok()?,
    };
    (fields.next().is_none() && size.cols > 0 && size.rows > 0).then_some(size)
}

/// 接上一筆：前面同一個或更大的序號的拿掉（那段時間沒有輸出就又改了；比它大的是對不上的舊紀錄），跟前一筆一樣大的不記。
/// 傳回紀錄有沒有變（有變的才寫進檔案：讀檔時照同樣的順序再做一次，得到的跟記憶體裡的一樣）。
fn push_size(sizes: &mut Vec<Resize>, size: Resize) -> bool {
    let same = |last: &Resize| (last.cols, last.rows) == (size.cols, size.rows);
    if sizes
        .last()
        .is_some_and(|last| last.after <= size.after && same(last))
    {
        return false;
    }
    let mut changed = false;
    while sizes.last().is_some_and(|last| last.after >= size.after) {
        sizes.pop();
        changed = true;
    }
    // 改回拿掉的那幾筆之前的大小（中間沒有輸出）：前一筆就是它，不必再記一筆。
    if sizes.last().is_some_and(same) {
        return changed;
    }
    sizes.push(size);
    true
}

/// 第一框是 `start` 的那一段要一起送的改大小：先是第一框那時的大小（記成在 `start - 1` 之後），接著是這一段裡的每一次。
/// 第一框那時的大小是在它前面記的最後一筆；紀錄都在它後面（舊版的後端開的會話：接回之前的沒有記）時照最早的那一筆。
fn batch_sizes(sizes: &[Resize], start: u64) -> Vec<Resize> {
    let split = sizes.partition_point(|size| size.after < start);
    let Some(opening) = split
        .checked_sub(1)
        .map_or(sizes.first(), |at| sizes.get(at))
    else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(sizes.len() - split + 1);
    out.push(Resize {
        after: start.saturating_sub(1),
        ..*opening
    });
    out.extend_from_slice(&sizes[split..]);
    out
}

/// 掃描被 `tail` 跳過的前段訊框，追蹤關鍵 DEC 私有模式在跳過邊界上的最終啟用狀態，
/// 並輸出精簡的還原序列（全螢幕緩衝優先，接著為游標鍵、滑鼠追蹤、焦點回報、SGR 滑鼠與括號貼上）。
/// 支援分號串接的多參數（如 `\x1b[?1002;1006h`）以及跨兩個 `Frame` 邊界切開的控制序列。
fn skipped_modes<'a>(frames: impl IntoIterator<Item = &'a Frame>) -> String {
    enum Scan {
        Ground,
        Esc,
        Csi,
        DecParams,
    }

    let mut state = Scan::Ground;
    let mut params = [0u32; 16];
    let mut param_len = 0usize;
    let mut current = 0u32;
    let mut has_digit = false;

    let mut cursor_keys = false;
    let mut alt_screen: Option<u16> = None;
    let mut mouse_tracking: Option<u16> = None;
    let mut focus_reporting = false;
    let mut sgr_mouse = false;
    let mut bracketed_paste = false;

    for frame in frames {
        let data = frame.data.as_slice();
        let mut i = 0;
        while i < data.len() {
            if matches!(state, Scan::Ground) {
                let Some(rel) = data[i..].iter().position(|&b| b == 0x1b) else {
                    break;
                };
                i += rel + 1;
                state = Scan::Esc;
                continue;
            }
            let byte = data[i];
            i += 1;
            match state {
                Scan::Ground => unreachable!(),
                Scan::Esc => match byte {
                    b'[' => state = Scan::Csi,
                    b'c' => {
                        cursor_keys = false;
                        alt_screen = None;
                        mouse_tracking = None;
                        focus_reporting = false;
                        sgr_mouse = false;
                        bracketed_paste = false;
                        state = Scan::Ground;
                    }
                    0x1b => state = Scan::Esc,
                    _ => state = Scan::Ground,
                },
                Scan::Csi => match byte {
                    b'?' => {
                        param_len = 0;
                        current = 0;
                        has_digit = false;
                        state = Scan::DecParams;
                    }
                    0x1b => state = Scan::Esc,
                    _ => state = Scan::Ground,
                },
                Scan::DecParams => match byte {
                    b'0'..=b'9' => {
                        current = current
                            .saturating_mul(10)
                            .saturating_add((byte - b'0') as u32);
                        has_digit = true;
                    }
                    b';' => {
                        if has_digit && param_len < params.len() {
                            params[param_len] = current;
                            param_len += 1;
                        }
                        current = 0;
                        has_digit = false;
                    }
                    b'h' | b'l' => {
                        if has_digit && param_len < params.len() {
                            params[param_len] = current;
                            param_len += 1;
                        }
                        let enable = byte == b'h';
                        for &mode in &params[..param_len] {
                            match mode {
                                1 => cursor_keys = enable,
                                47 | 1047 | 1049 => {
                                    alt_screen = enable.then_some(mode as u16);
                                }
                                1000 | 1002 | 1003 => {
                                    mouse_tracking = enable.then_some(mode as u16);
                                }
                                1004 => focus_reporting = enable,
                                1006 => sgr_mouse = enable,
                                2004 => bracketed_paste = enable,
                                _ => {}
                            }
                        }
                        state = Scan::Ground;
                    }
                    0x1b => state = Scan::Esc,
                    0x00..=0x17 | 0x19 | 0x1c..=0x1f => {}
                    _ => state = Scan::Ground,
                },
            }
        }
    }

    let mut out = String::new();
    if let Some(code) = alt_screen {
        let _ = write!(out, "\x1b[?{code}h");
    }
    if cursor_keys {
        out.push_str("\x1b[?1h");
    }
    if let Some(code) = mouse_tracking {
        let _ = write!(out, "\x1b[?{code}h");
    }
    if focus_reporting {
        out.push_str("\x1b[?1004h");
    }
    if sgr_mouse {
        out.push_str("\x1b[?1006h");
    }
    if bracketed_paste {
        out.push_str("\x1b[?2004h");
    }
    out
}
pub struct Journal {
    root: PathBuf,
    frames: VecDeque<Frame>,
    segments: VecDeque<(PathBuf, u64)>,
    file: Option<File>,
    held_end: Option<u64>,
    segment_limit: u64,
    limit: u64,
    latest: u64,
    /// 記憶體裡的框合計幾位元組（每框含 12 位元組的標頭），加入、丟掉時跟著改，不必每次重算。
    memory: u64,
    /// 磁碟上的分段合計幾位元組。
    disk: u64,
    /// 輸出留在記憶體裡（執行中的會話，`open`）。已結束的會話不留（`closed`、`release`）：每個最多
    /// `limit`，以前一直留到後端重啟，結束的會話越多佔得越多；要用時從分段檔讀一份暫時的，送完就放掉。
    resident: bool,
    /// 改大小的紀錄（見 `Resize`，照序號排好）。跟輸出一樣只有執行中的會話留在記憶體裡，其他的要用時從檔案讀。
    sizes: Vec<Resize>,
    /// 檔案裡有幾行（含被後面蓋掉的）：比留著的多很多時重寫一次。
    size_lines: usize,
    /// 會話已刪除、回放資料夾已移除（見 `discard`）：之後不再對該資料夾做任何寫入。
    removed: bool,
}

/// 資料夾裡的分段檔，照序號排好（檔名是分段裡第一框的序號，補零到同樣長）。
fn segment_paths(root: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = fs::read_dir(root)?
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .filter(|path| path.extension().is_some_and(|extension| extension == "rpl"))
        .collect::<Vec<_>>();
    paths.sort();
    Ok(paths)
}

/// 單一訊框寫入分段檔：小塊連同 12 位元組標頭合併為單次 `write` 系統呼叫，
/// 大塊以 `IoSlice` 向量寫入（Unix 單次 `writev`，免除額外複製與常駐緩衝）。
fn write_record(writer: &mut impl Write, sequence: u64, data: &[u8]) -> io::Result<()> {
    let mut header = [0u8; 12];
    header[..8].copy_from_slice(&sequence.to_be_bytes());
    header[8..].copy_from_slice(&(data.len() as u32).to_be_bytes());
    if data.len() <= 4096 - 12 {
        let mut combined = [0u8; 4096];
        let total = 12 + data.len();
        combined[..12].copy_from_slice(&header);
        combined[12..total].copy_from_slice(data);
        return writer.write_all(&combined[..total]);
    }
    let mut head = &header[..];
    let mut body = data;
    while !head.is_empty() || !body.is_empty() {
        let written = match if head.is_empty() {
            writer.write(body)
        } else {
            let slices = [IoSlice::new(head), IoSlice::new(body)];
            writer.write_vectored(&slices)
        } {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "failed to write whole replay frame",
                ))
            }
            Ok(written) => written,
            Err(ref error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if written < head.len() {
            head = &head[written..];
        } else {
            let rest = written - head.len();
            head = &[];
            body = &body[rest..];
        }
    }
    Ok(())
}

/// 讀一個分段檔的框（序號要接在 `after` 之後、一框比一框大）與檔案大小；格式不對就整個失敗，原檔留著。
fn read_segment(path: &Path, limit: u64, after: u64) -> Result<(Vec<Frame>, u64)> {
    read_records(path, limit, after, false)
}

fn read_records(
    path: &Path,
    limit: u64,
    after: u64,
    repair_tail: bool,
) -> Result<(Vec<Frame>, u64)> {
    let file = File::open(path)?;
    let size = file.metadata()?.len();
    if size > limit {
        bail!("回放分段超过读取上限");
    }
    let mut reader = BufReader::new(file);
    let mut frames = Vec::new();
    let mut latest = after;
    let mut complete = 0;
    loop {
        // 只修復有保管位移的最後一段，且只接受 EOF 截斷；其他損壞仍保留原檔報錯。
        if repair_tail && size - complete < 12 {
            break;
        }
        let mut header = [0u8; 12];
        let read = reader.read(&mut header[..1])?;
        if read == 0 {
            break;
        }
        reader
            .read_exact(&mut header[1..])
            .context("回放记录不完整，原文件已保留")?;
        let sequence = u64::from_be_bytes(header[..8].try_into()?);
        let length = u32::from_be_bytes(header[8..].try_into()?) as usize;
        if length > 64 * 1024 || sequence <= latest {
            bail!("回放记录格式无效");
        }
        if repair_tail && size - complete < 12 + length as u64 {
            break;
        }
        let mut data = vec![0u8; length];
        reader.read_exact(&mut data)?;
        latest = sequence;
        frames.push(Frame { sequence, data });
        complete += 12 + length as u64;
    }
    if repair_tail && complete < size {
        OpenOptions::new()
            .write(true)
            .open(path)?
            .set_len(complete)?;
    }
    Ok((frames, complete))
}

impl Journal {
    /// 回放存在哪個資料夾（會話自己的；會話的其他小狀態也放這裡，見 sessions.rs 的 `PASTE_FILE`）。
    pub fn root(&self) -> &Path {
        &self.root
    }

    fn empty(root: &Path, segment_limit: u64, limit: u64, resident: bool) -> Self {
        Self {
            root: root.into(),
            frames: VecDeque::new(),
            segments: VecDeque::new(),
            file: None,
            held_end: None,
            segment_limit,
            limit,
            latest: 0,
            memory: 0,
            disk: 0,
            resident,
            sizes: Vec::new(),
            size_lines: 0,
            removed: false,
        }
    }

    /// 執行中的會話：留著的輸出讀進記憶體，接著寫。
    pub fn open(root: &Path, segment_limit: u64, limit: u64) -> Result<Self> {
        fs::create_dir_all(root)?;
        let mut journal = Self::empty(root, segment_limit, limit, true);
        let paths = segment_paths(root)?;
        let last = paths.len().checked_sub(1);
        for (index, path) in paths.into_iter().enumerate() {
            let start = if Some(index) == last {
                match fs::read(path.with_extension("held")) {
                    Ok(bytes) => Some(u64::from_be_bytes(
                        bytes
                            .try_into()
                            .map_err(|_| anyhow::anyhow!("保管位置无效"))?,
                    )),
                    Err(e) if e.kind() == io::ErrorKind::NotFound => None,
                    Err(e) => return Err(e.into()),
                }
            } else {
                None
            };
            let (frames, size) = read_records(&path, limit, journal.latest, start.is_some())?;
            if let Some(start) = start {
                journal.held_end = Some(start + (size - frames.len() as u64 * 12));
                if size == 0 {
                    // 空段仍是接回的唯一依據，原地沿用，避免此時再次中斷丟失位移。
                    journal.file = Some(OpenOptions::new().write(true).open(&path)?);
                }
            }
            for frame in frames {
                journal.latest = frame.sequence;
                journal.push_frame(frame);
            }
            journal.segments.push_back((path, size));
            journal.disk += size;
        }
        let (mut sizes, lines) = read_sizes(root);
        // 比最後一框還後面的對不上（分段不見了）：不要。
        sizes.retain(|size| size.after <= journal.latest);
        journal.sizes = sizes;
        journal.size_lines = lines;
        journal.trim()?;
        // 有讀不懂、被蓋掉、對不上的行：重寫成留下的那幾筆。
        if journal.size_lines != journal.sizes.len() {
            let _ = journal.save_sizes();
        }
        // Reopen into a new segment so no partially persisted tail is overwritten.
        Ok(journal)
    }

    /// 已結束的會話：只記下分段與最後的序號，輸出不讀進記憶體（`tail`、`after` 要用時從檔案讀）。
    pub fn closed(root: &Path, segment_limit: u64, limit: u64) -> Result<Self> {
        let mut journal = Self::empty(root, segment_limit, limit, false);
        let paths = if root.exists() {
            segment_paths(root)?
        } else {
            Vec::new()
        };
        for path in paths {
            let size = fs::metadata(&path)?.len();
            journal.segments.push_back((path, size));
            journal.disk += size;
        }
        // 最後的序號在最後一個有內容的分段裡（剛開、還沒寫進東西的分段是空的）。
        for (path, _) in journal.segments.iter().rev() {
            let (frames, _) = read_segment(path, limit, 0)?;
            if let Some(last) = frames.last() {
                journal.latest = last.sequence;
                break;
            }
        }
        Ok(journal)
    }

    /// 會話結束了：記憶體裡的輸出放掉，之後要用時從分段檔讀（見 `resident`）。
    pub fn release(&mut self) {
        self.frames = VecDeque::new();
        self.memory = 0;
        self.file = None;
        self.resident = false;
        self.sizes = Vec::new();
    }

    /// 會話被刪除了：在回放鎖內停止後續一切磁碟寫入、關閉檔案並刪除整個回放資料夾，
    /// 避免背景讀取線程同時寫入分段檔或輔助檔，與 `remove_dir_all` 交錯產生 ENOTEMPTY。
    pub fn discard(&mut self) -> Result<()> {
        self.removed = true;
        self.release();
        match fs::remove_dir_all(&self.root) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    /// 在回放鎖保護下寫入會話目錄裡的輔助小檔（例如 `paste`）；目錄已移除時略過。
    pub fn write_aux(&self, name: &str, data: &[u8]) -> Result<()> {
        if self.removed {
            return Ok(());
        }
        fs::write(self.root.join(name), data)?;
        Ok(())
    }

    /// PTY 改了大小（或會話剛開始、後端重啟後接回時的大小）：記在目前最後一框之後。跟上一筆一樣大就不記。
    /// 寫不進檔案時照樣記在記憶體裡（串流照樣送），傳回錯誤由呼叫的一方記日誌。
    pub fn resized(&mut self, cols: u16, rows: u16) -> Result<()> {
        if self.removed {
            return Ok(());
        }
        let size = Resize {
            after: self.latest,
            cols,
            rows,
        };
        if !push_size(&mut self.sizes, size) {
            return Ok(());
        }
        if self.sizes.len() > SIZES_LIMIT {
            self.sizes.drain(..self.sizes.len() - SIZES_LIMIT);
            return self.save_sizes();
        }
        // 前面同一個序號的那幾筆被蓋掉了（快速連著改、中間沒有輸出），檔案裡的行越積越多：重寫一次。
        if self.size_lines >= 2 * self.sizes.len() + 32 {
            return self.save_sizes();
        }
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.root.join(SIZES_FILE))?;
        file.write_all(format!("{} {} {}\n", size.after, size.cols, size.rows).as_bytes())?;
        self.size_lines += 1;
        Ok(())
    }

    /// 最後記下的大小（PTY 現在的大小）；沒有紀錄是 None。已結束的會話從檔案讀。
    pub fn size(&self) -> Option<(u16, u16)> {
        let last = if self.resident {
            self.sizes.last().copied()
        } else {
            read_sizes(&self.root).0.last().copied()
        };
        last.map(|size| (size.cols, size.rows))
    }

    /// 改大小的紀錄：執行中的會話在記憶體裡，其他的從檔案讀。
    fn stored_sizes(&self) -> Vec<Resize> {
        if self.resident {
            self.sizes.clone()
        } else {
            read_sizes(&self.root).0
        }
    }

    /// 照記憶體裡的紀錄重寫檔案（先寫到暫存檔再換上）。
    fn save_sizes(&mut self) -> Result<()> {
        let text: String = self
            .sizes
            .iter()
            .map(|size| format!("{} {} {}\n", size.after, size.cols, size.rows))
            .collect();
        let temp = self.root.join(SIZES_TEMP);
        fs::write(&temp, text)?;
        fs::rename(&temp, self.root.join(SIZES_FILE))?;
        self.size_lines = self.sizes.len();
        Ok(())
    }

    /// 從分段檔讀一份暫時的輸出，最多 `limit`（不留在記憶體裡的會話用；讀不到的分段略過）。
    fn load(&self) -> VecDeque<Frame> {
        let mut frames = VecDeque::new();
        let mut memory = 0u64;
        let mut latest = 0;
        for (path, _) in &self.segments {
            let Ok((read, _)) = read_segment(path, self.limit, latest) else {
                continue;
            };
            for frame in read {
                latest = frame.sequence;
                memory += frame.data.len() as u64 + 12;
                frames.push_back(frame);
            }
        }
        while memory > self.limit && frames.len() > 1 {
            if let Some(frame) = frames.pop_front() {
                memory -= frame.data.len() as u64 + 12;
            }
        }
        frames
    }

    /// 從第 `skip` 框起的那一段：留在記憶體裡的複製一份，剛從檔案讀的直接拿走（不再多複製一份）。
    fn suffix(&self, loaded: Option<VecDeque<Frame>>, skip: usize) -> Vec<Frame> {
        match loaded {
            Some(mut frames) => {
                let skip = skip.min(frames.len());
                frames.split_off(skip).into()
            }
            None => self.frames.iter().skip(skip).cloned().collect(),
        }
    }

    pub(crate) fn held_end(&self) -> Option<u64> {
        self.held_end
    }

    pub fn append(&mut self, data: &[u8]) -> Result<Frame> {
        self.append_at(data, None)
    }

    pub(crate) fn append_at(&mut self, data: &[u8], offset: Option<u64>) -> Result<Frame> {
        if data.len() > 64 * 1024 || data.len() as u64 + 12 > self.limit {
            bail!("回放帧超过上限");
        }
        self.latest += 1;
        let frame = Frame {
            sequence: self.latest,
            data: data.into(),
        };
        if self.removed {
            return Ok(frame);
        }
        if self.resident {
            self.push_frame(frame.clone());
            self.trim_memory();
        }
        let size = data.len() as u64 + 12;
        if self.file.is_some()
            && self.segments.back().is_some_and(|(_, bytes)| *bytes == 0)
            && offset != self.held_end
        {
            // 空段尚未寫入，離線期間保管緩衝可能已往前移；用新起點重建同名空段。
            self.file = None;
            let (path, _) = self.segments.pop_back().unwrap();
            fs::remove_file(&path)?;
            let _ = fs::remove_file(path.with_extension("held"));
        }
        if self.file.is_none()
            || offset != self.held_end
            || self
                .segments
                .back()
                .is_some_and(|(_, bytes)| *bytes > 0 && *bytes + size > self.segment_limit)
        {
            let path = self.root.join(format!("{:020}.rpl", self.latest));
            // 先記分段起點再建立 .rpl。接回位置只加完整紀錄的資料長度，無須每框另寫位移。
            if let Some(start) = offset {
                fs::write(path.with_extension("held"), start.to_be_bytes())?;
            }
            self.file = Some(
                OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .open(&path)?,
            );
            self.segments.push_back((path, 0));
        }
        let file = self.file.as_mut().unwrap();
        write_record(file, self.latest, data)?;
        file.flush()?;
        self.segments.back_mut().unwrap().1 += size;
        self.disk += size;
        self.held_end = offset.map(|start| start + data.len() as u64);
        self.trim()?;
        Ok(frame)
    }

    fn trim(&mut self) -> Result<()> {
        while self.disk > self.limit && self.segments.len() > 1 {
            let (path, size) = self.segments.pop_front().unwrap();
            self.disk -= size;
            fs::remove_file(&path)?;
            let _ = fs::remove_file(path.with_extension("held"));
        }
        self.trim_memory();
        let first = self
            .segments
            .front()
            .and_then(|(path, _)| path.file_stem()?.to_str()?.parse::<u64>().ok())
            .unwrap_or(self.latest + 1);
        while self
            .frames
            .front()
            .is_some_and(|frame| frame.sequence < first)
        {
            self.pop_frame();
        }
        // 改大小的紀錄跟著修剪：留下的第一框那時的大小是在它前面記的最後一筆，更早的用不到了。寫不進檔案的話下次再寫
        // （記憶體裡的照樣是對的；檔案裡多留的幾筆，下次接回時照樣修剪掉）。
        let keep = self.sizes.partition_point(|size| size.after < first);
        if keep > 1 {
            self.sizes.drain(..keep - 1);
            let _ = self.save_sizes();
        }
        Ok(())
    }

    fn push_frame(&mut self, frame: Frame) {
        self.memory += frame.data.len() as u64 + 12;
        self.frames.push_back(frame);
    }

    fn pop_frame(&mut self) {
        if let Some(frame) = self.frames.pop_front() {
            self.memory -= frame.data.len() as u64 + 12;
        }
    }

    fn trim_memory(&mut self) {
        while self.memory > self.limit && self.frames.len() > 1 {
            self.pop_frame();
        }
    }

    pub fn disk_bytes(&self) -> u64 {
        self.disk
    }

    /// 記憶體裡留著的輸出（含標頭）幾位元組。
    pub fn memory_bytes(&self) -> u64 {
        self.memory
    }
    pub fn latest(&self) -> u64 {
        self.latest
    }
    /// 回放尺寸紀錄的摘要（筆數與最後一筆），供終端畫面解析快取偵測尺寸變動。
    pub fn size_stamp(&self) -> (usize, Option<Resize>) {
        (self.sizes.len(), self.sizes.last().copied())
    }
    /// 只讀會話最開頭的輸出，不超過 `bytes` 位元組（供檢查啟動期警告，避免掃到後續模型回覆或工具輸出）。
    pub fn head(&self, bytes: u64) -> Vec<u8> {
        let limit = bytes as usize;
        let mut out = Vec::new();
        if limit == 0 {
            return out;
        }
        let mut push = |data: &[u8]| -> bool {
            let room = limit.saturating_sub(out.len());
            if room == 0 {
                return true;
            }
            let take = data.len().min(room);
            out.extend_from_slice(&data[..take]);
            out.len() >= limit
        };
        if self.resident {
            for frame in &self.frames {
                if push(&frame.data) {
                    break;
                }
            }
            return out;
        }
        let mut latest = 0;
        for (path, _) in &self.segments {
            let Ok((read, _)) = read_segment(path, self.limit, latest) else {
                continue;
            };
            for frame in read {
                latest = frame.sequence;
                if push(&frame.data) {
                    return out;
                }
            }
        }
        out
    }

    /// 只要最近的輸出：不超過 `bytes` 位元組、`lines` 行（至少最後一框）。右側欄的附屬終端每次打開
    /// 都重新接上，終端本來就只留幾千行，不必把留著的幾 MB 輸出再傳一次、再解析一次。
    /// 較早的不算缺口，不另外提示。
    pub fn tail(&self, bytes: u64, lines: u64) -> Batch {
        let loaded = (!self.resident).then(|| self.load());
        let (skip, modes) = {
            let frames = loaded.as_ref().unwrap_or(&self.frames);
            let (mut size, mut breaks) = (0u64, 0u64);
            let count = frames
                .iter()
                .rev()
                .take_while(|frame| {
                    let keep = size + frame.data.len() as u64 <= bytes && breaks < lines;
                    size += frame.data.len() as u64;
                    breaks += frame.data.iter().filter(|byte| **byte == b'\n').count() as u64;
                    keep
                })
                .count()
                .max(1)
                .min(frames.len());
            let skip = frames.len() - count;
            let modes = if skip > 0 {
                skipped_modes(frames.iter().take(skip))
            } else {
                String::new()
            };
            (skip, modes)
        };
        let frames = self.suffix(loaded, skip);
        let first = frames
            .first()
            .map_or(self.latest + 1, |frame| frame.sequence);
        Batch {
            sizes: batch_sizes(&self.stored_sizes(), first),
            first,
            frames,
            latest: self.latest,
            gap: false,
            modes,
        }
    }
    pub fn after(&self, sequence: u64) -> Batch {
        let loaded = (!self.resident).then(|| self.load());
        let (first, skip) = {
            let frames = loaded.as_ref().unwrap_or(&self.frames);
            (
                frames
                    .front()
                    .map_or(self.latest + 1, |frame| frame.sequence),
                // 序號一框比一框大：要的是後面那一段。
                frames.partition_point(|frame| frame.sequence <= sequence),
            )
        };
        let frames = self.suffix(loaded, skip);
        // 送的第一框（沒有要送的：接在最後一框後面）那時的大小開始。
        let start = frames
            .first()
            .map_or(self.latest + 1, |frame| frame.sequence);
        Batch {
            sizes: batch_sizes(&self.stored_sizes(), start),
            frames,
            latest: self.latest,
            first,
            gap: sequence.saturating_add(1) < first || sequence > self.latest,
            modes: String::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn held_restart_after_unacked_records() {
        let data: Vec<u8> = (0..81920).map(|i| (i % 251) as u8).collect();
        for count in [1, 3, 7, 15, 17, 19] {
            let dir = tempfile::tempdir().unwrap();
            let mut journal = Journal::open(dir.path(), 16384, 131072).unwrap();
            let mut ack = 0;
            for (i, chunk) in data.chunks(4096).take(count).enumerate() {
                journal.append_at(chunk, Some((i * 4096) as u64)).unwrap();
                if (i + 1) % 16 == 0 {
                    ack = (i + 1) * 4096;
                }
            }
            drop(journal);
            let mut journal = Journal::open(dir.path(), 16384, 131072).unwrap();
            let from = journal.held_end().map(|v| v as usize).unwrap_or(ack);
            for (i, chunk) in data[from..].chunks(4096).enumerate() {
                journal
                    .append_at(chunk, Some((from + i * 4096) as u64))
                    .unwrap();
            }
            let actual: Vec<_> = journal
                .after(0)
                .frames
                .into_iter()
                .flat_map(|f| f.data)
                .collect();
            assert_eq!(actual.len(), data.len(), "cut={count}");
            assert!(actual == data);
        }
    }

    #[test]
    fn incomplete_held_header_or_body_is_replaced_once() {
        for limit in [18, 128] {
            for written in [0, 1, 8, 11, 12, 13, 16, 17] {
                let dir = tempfile::tempdir().unwrap();
                let mut journal = Journal::open(dir.path(), limit, 1024).unwrap();
                journal.append_at(b"abc", Some(500)).unwrap();
                journal.append_at(b"defgh", Some(503)).unwrap();
                let (path, size) = journal.segments.back().unwrap().clone();
                drop(journal);
                OpenOptions::new()
                    .write(true)
                    .open(path)
                    .unwrap()
                    .set_len(size - 17 + written)
                    .unwrap();
                for _ in 0..2 {
                    let mut j = Journal::open(dir.path(), limit, 1024).unwrap();
                    let from = j.held_end().unwrap();
                    if from < 508 {
                        j.append_at(&b"abcdefgh"[(from - 500) as usize..], Some(from))
                            .unwrap();
                    }
                    let bytes: Vec<_> =
                        j.after(0).frames.into_iter().flat_map(|f| f.data).collect();
                    assert_eq!(bytes, b"abcdefgh");
                    assert_eq!(j.latest(), 2);
                }
            }
        }
    }

    fn recount(journal: &Journal) -> (u64, u64) {
        let memory = journal
            .frames
            .iter()
            .map(|frame| frame.data.len() as u64 + 12)
            .sum();
        let disk = journal.segments.iter().map(|(_, size)| size).sum();
        (memory, disk)
    }

    #[test]
    fn byte_counts_follow_appends_trims_and_reopening() {
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        for index in 0..400usize {
            let data = vec![b'a' + (index % 26) as u8; 100 + index * 37 % 900];
            journal.append(&data).unwrap();
            assert_eq!(
                (journal.memory_bytes(), journal.disk_bytes()),
                recount(&journal)
            );
            assert!(journal.memory_bytes() <= 16 * 1024);
            assert!(journal.disk_bytes() <= 16 * 1024);
        }
        let latest = journal.latest();
        drop(journal);
        let reopened = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(reopened.latest(), latest);
        assert_eq!(
            (reopened.memory_bytes(), reopened.disk_bytes()),
            recount(&reopened)
        );
    }

    type Seen = (Vec<(u64, Vec<u8>)>, u64, u64, bool);

    fn seen(batch: Batch) -> Seen {
        (
            batch
                .frames
                .into_iter()
                .map(|frame| (frame.sequence, frame.data))
                .collect(),
            batch.latest,
            batch.first,
            batch.gap,
        )
    }

    fn batches(journal: &Journal) -> Vec<Seen> {
        let latest = journal.latest();
        vec![
            seen(journal.after(0)),
            seen(journal.after(latest - 40)),
            seen(journal.after(latest)),
            seen(journal.after(latest + 5)),
            seen(journal.tail(3000, 1000)),
            seen(journal.tail(1 << 20, 12)),
            seen(journal.tail(10, 10)),
        ]
    }

    #[test]
    fn an_ended_session_reads_its_output_from_disk_instead_of_keeping_it() {
        // 結束的會話（`release`）與從資料庫打開的已結束會話（`closed`）不在記憶體裡留輸出，讀出來的
        // 跟留在記憶體裡時一模一樣（缺口、最早一框、最新序號都一樣）。
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        for index in 0..300usize {
            let mut data = vec![b'a' + (index % 26) as u8; 50 + index * 37 % 700];
            if index % 3 == 0 {
                data.push(b'\n');
            }
            journal.append(&data).unwrap();
        }
        let expected = batches(&journal);
        assert!(expected[0].0.len() > 20 && expected[0].3);
        assert!(expected[2].0.is_empty() && !expected[2].3);
        assert!(expected[3].3);
        journal.release();
        assert_eq!(journal.memory_bytes(), 0);
        assert!(journal.frames.is_empty());
        assert_eq!(batches(&journal), expected);
        let latest = journal.latest();
        drop(journal);
        let closed = Journal::closed(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(closed.latest(), latest);
        assert_eq!(closed.memory_bytes(), 0);
        assert_eq!(batches(&closed), expected);
        // 剛開、還沒寫進東西的分段不影響最後的序號。
        File::create(root.path().join(format!("{:020}.rpl", latest + 1))).unwrap();
        let closed = Journal::closed(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(closed.latest(), latest);
        // 沒有輸出過的會話：資料夾不在也打得開，沒有東西可送。
        let missing = Journal::closed(&root.path().join("missing"), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(missing.latest(), 0);
        assert!(missing.after(0).frames.is_empty());
        assert!(missing.after(0).sizes.is_empty());
        assert_eq!(missing.size(), None);
        assert!(!root.path().join("missing").exists());
    }

    fn size(after: u64, cols: u16, rows: u16) -> Resize {
        Resize { after, cols, rows }
    }

    fn sizes_file(root: &Path) -> String {
        fs::read_to_string(root.join(SIZES_FILE)).unwrap()
    }

    #[test]
    fn sizes_are_sent_where_they_happened_in_the_output() {
        // 開始時 80×24，寫三框，改成 120×40，寫兩框，接著改了兩次、中間沒有輸出（只留後一次），再寫一框。
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        journal.resized(80, 24).unwrap();
        for _ in 0..3 {
            journal.append(b"abc").unwrap();
        }
        journal.resized(120, 40).unwrap();
        // 一樣大的不記。
        journal.resized(120, 40).unwrap();
        journal.append(b"d").unwrap();
        journal.append(b"e").unwrap();
        journal.resized(60, 20).unwrap();
        journal.resized(100, 30).unwrap();
        journal.append(b"f").unwrap();
        let all = vec![size(0, 80, 24), size(3, 120, 40), size(5, 100, 30)];
        assert_eq!(journal.after(0).sizes, all);
        // 接著要：先是送的第一框那時的大小（記在它前面），再來是這一段裡的。
        assert_eq!(journal.after(3).sizes, [size(3, 120, 40), size(5, 100, 30)]);
        assert_eq!(journal.after(4).sizes, [size(4, 120, 40), size(5, 100, 30)]);
        // 都有了：只有現在的大小。
        assert_eq!(journal.after(6).sizes, [size(6, 100, 30)]);
        // 只要最近一段（最後兩框是 5、6）：第五框那時是 120×40。
        let tail = journal.tail(2, 100);
        assert_eq!(tail.frames.len(), 2);
        assert_eq!(tail.sizes, [size(4, 120, 40), size(5, 100, 30)]);
        assert_eq!(journal.size(), Some((100, 30)));
        // 檔案照順序一行一筆（被蓋掉的 60×20 也在，讀的時候照樣被蓋掉）。
        assert_eq!(
            sizes_file(root.path()),
            "0 80 24\n3 120 40\n5 60 20\n5 100 30\n"
        );
        let expected = views(&journal);
        drop(journal);

        // 後端重啟後接回：一樣；被蓋掉的那一行重寫掉。
        let mut reopened = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(views(&reopened), expected);
        assert_eq!(sizes_file(root.path()), "0 80 24\n3 120 40\n5 100 30\n");
        // 結束（release）、從資料庫打開的已結束會話（closed）從檔案讀，跟留在記憶體裡時一樣。
        reopened.release();
        assert_eq!(views(&reopened), expected);
        let closed = Journal::closed(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(views(&closed), expected);
        assert_eq!(closed.size(), Some((100, 30)));
    }

    /// 從頭、接著、超過最後一框（缺口）、只要最近一段時送的輸出與改大小。
    fn views(journal: &Journal) -> Vec<(Seen, Vec<Resize>)> {
        [0, 2, 5, 6, 9]
            .map(|after| journal.after(after))
            .into_iter()
            .chain([journal.tail(2, 100), journal.tail(1 << 20, 1)])
            .map(|batch| {
                let sizes = batch.sizes.clone();
                (seen(batch), sizes)
            })
            .collect()
    }

    #[test]
    fn changing_back_without_output_leaves_no_record() {
        // 改成 81 欄又馬上改回 80（中間沒有輸出）：跟沒改過一樣，重開也一樣。
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        journal.resized(80, 24).unwrap();
        journal.append(b"a").unwrap();
        journal.resized(81, 24).unwrap();
        journal.resized(80, 24).unwrap();
        journal.append(b"b").unwrap();
        assert_eq!(journal.after(0).sizes, [size(0, 80, 24)]);
        drop(journal);
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(journal.after(0).sizes, [size(0, 80, 24)]);
        assert_eq!(sizes_file(root.path()), "0 80 24\n");
        // 一直來回改（拖著視窗、中間沒有輸出）：檔案的行數不會一直長，讀出來照樣對。
        for index in 0..200u16 {
            journal.resized(81 - index % 2, 24).unwrap();
        }
        journal.append(b"c").unwrap();
        journal.resized(90, 30).unwrap();
        assert!(sizes_file(root.path()).lines().count() < 100);
        let expected = journal.after(0).sizes;
        assert_eq!(expected, [size(0, 80, 24), size(3, 90, 30)]);
        drop(journal);
        let reopened = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(reopened.after(0).sizes, expected);
    }

    #[test]
    fn sizes_are_trimmed_along_with_the_output() {
        // 一個分段放一框（8 + 12 位元組），最多留四段：留下第 7 到 10 框，第七框那時的大小在第六框之後記的。
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 32, 80).unwrap();
        journal.resized(80, 24).unwrap();
        for index in 0..10u16 {
            journal.append(b"abcdefgh").unwrap();
            journal.resized(40 + index, 20).unwrap();
        }
        let batch = journal.after(0);
        assert!(batch.gap);
        assert_eq!(batch.frames.first().unwrap().sequence, 7);
        assert_eq!(
            batch.sizes,
            [
                size(6, 45, 20),
                size(7, 46, 20),
                size(8, 47, 20),
                size(9, 48, 20),
                size(10, 49, 20)
            ]
        );
        // 檔案也只留用得到的。
        assert_eq!(
            sizes_file(root.path()),
            "6 45 20\n7 46 20\n8 47 20\n9 48 20\n10 49 20\n"
        );
        drop(journal);
        let closed = Journal::closed(root.path(), 32, 80).unwrap();
        assert_eq!(closed.after(0).sizes, batch.sizes);
        assert_eq!(closed.size(), Some((49, 20)));
    }

    #[test]
    fn output_from_before_the_first_record_uses_the_earliest_one() {
        // 舊版的後端開的會話：接回之前的輸出沒有記大小，照接回時記的那一筆解析；完全沒有紀錄的不送（頁面照 size）。
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        journal.append(b"a").unwrap();
        journal.append(b"b").unwrap();
        assert!(journal.after(0).sizes.is_empty());
        assert_eq!(journal.size(), None);
        journal.resized(100, 30).unwrap();
        journal.append(b"c").unwrap();
        journal.resized(50, 20).unwrap();
        assert_eq!(
            journal.after(0).sizes,
            [size(0, 100, 30), size(2, 100, 30), size(3, 50, 20)]
        );
        assert_eq!(
            journal.after(1).sizes,
            [size(1, 100, 30), size(2, 100, 30), size(3, 50, 20)]
        );
    }

    #[test]
    fn a_damaged_or_stale_sizes_file_is_read_as_far_as_it_makes_sense() {
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        for _ in 0..6 {
            journal.append(b"x").unwrap();
        }
        drop(journal);
        // 讀不懂的行、零欄、比最後一框還後面的（對不上）略過；最後一行沒寫完（沒有換行）不算。
        fs::write(
            root.path().join(SIZES_FILE),
            "0 80 24\nnot a size\n3 0 10\n4 100 30 7\n5 100 30\n9 70 20\n6 1",
        )
        .unwrap();
        let journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        assert_eq!(journal.after(0).sizes, [size(0, 80, 24), size(5, 100, 30)]);
        // 重寫成讀得懂的那幾筆。
        assert_eq!(sizes_file(root.path()), "0 80 24\n5 100 30\n");
        // 舊版的後端只認 `.rpl`：改大小的紀錄（與重寫時的暫存檔）不在分段裡。
        fs::write(root.path().join(SIZES_TEMP), "").unwrap();
        let paths = segment_paths(root.path()).unwrap();
        assert!(paths
            .iter()
            .all(|path| path.extension().is_some_and(|extension| extension == "rpl")));
        assert_eq!(paths.len(), 1);
    }

    #[test]
    fn a_runaway_resize_loop_keeps_only_the_latest_records() {
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 1024 * 1024, 8 * 1024 * 1024).unwrap();
        for index in 0..(SIZES_LIMIT as u16 + 100) {
            journal.append(b"redraw").unwrap();
            journal.resized(80 + index % 2, 24).unwrap();
        }
        assert_eq!(journal.sizes.len(), SIZES_LIMIT);
        assert!(sizes_file(root.path()).lines().count() <= SIZES_LIMIT + 1);
        let expected = journal.after(0).sizes;
        drop(journal);
        let reopened = Journal::open(root.path(), 1024 * 1024, 8 * 1024 * 1024).unwrap();
        assert_eq!(reopened.after(0).sizes, expected);
    }

    #[test]
    fn discard_removes_directory_and_blocks_subsequent_writes() {
        let parent = tempfile::tempdir().unwrap();
        let root = parent.path().join("session-1");
        let mut journal = Journal::open(&root, 1024, 4096).unwrap();
        journal.append(b"hello").unwrap();
        journal.resized(80, 24).unwrap();
        journal.write_aux("paste", b"1").unwrap();
        assert!(root.join("paste").exists());

        journal.discard().unwrap();
        assert!(!root.exists());

        // 刪除之後的寫入操作均直接略過，不重建檔案也不報磁碟寫入失敗。
        journal.append(b"tail").unwrap();
        journal.resized(100, 30).unwrap();
        journal.write_aux("paste", b"0").unwrap();
        assert!(!root.exists());
    }

    #[test]
    fn head_returns_only_initial_output_without_reading_later_frames() {
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 1024, 4096).unwrap();
        journal.append(b"startup-warning\n").unwrap();
        journal.append(b"later-model-output\n").unwrap();
        assert_eq!(journal.head(16), b"startup-warning\n");
        assert_eq!(journal.head(7), b"startup");
        assert!(journal.head(0).is_empty());
    }

    #[test]
    fn tail_restores_active_dec_modes_from_skipped_frames_including_split_sequences() {
        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 4 * 1024, 16 * 1024).unwrap();
        // 第 1 框開啟括號貼上、游標鍵與焦點回報，並留下一半跨框的序列 `\x1b[?10`
        journal
            .append(b"\x1b[?2004h\x1b[?1;1004hhello\n\x1b[?10")
            .unwrap();
        // 第 2 框接完 `49;1002;1006h`（開啟 1049 全螢幕與 SGR 滑鼠），隨後關閉焦點回報 `1004l`
        journal.append(b"49;1002;1006h\x1b[?1004lworld\n").unwrap();
        // 第 3 框是實際留下的最近一框
        journal.append(b"recent-screen\n").unwrap();

        // 未跳過任何框時 modes 為空，after 亦為空。
        let full_tail = journal.tail(1024, 100);
        assert_eq!(full_tail.first, 1);
        assert_eq!(full_tail.modes, "");
        assert_eq!(journal.after(0).modes, "");

        // 只取最後一框（跳過前兩框）：全螢幕排最前，已關閉的 1004 不應出現。
        let tail = journal.tail(20, 1);
        assert_eq!(tail.first, 3);
        assert_eq!(tail.frames.len(), 1);
        assert_eq!(
            tail.modes,
            "\x1b[?1049h\x1b[?1h\x1b[?1002h\x1b[?1006h\x1b[?2004h"
        );

        // 在跳過區段內退出全螢幕、關閉滑鼠與括號貼上：不再還原已關閉的模式。
        let root2 = tempfile::tempdir().unwrap();
        let mut journal2 = Journal::open(root2.path(), 4 * 1024, 16 * 1024).unwrap();
        journal2
            .append(b"\x1b[?1049h\x1b[?1000;1006;2004hinside-tui\n")
            .unwrap();
        journal2
            .append(b"\x1b[?47l\x1b[?1000l\x1b[?2004lback\n")
            .unwrap();
        journal2.append(b"prompt$ \n").unwrap();

        let tail2 = journal2.tail(16, 1);
        assert_eq!(tail2.first, 3);
        assert_eq!(tail2.modes, "\x1b[?1006h");

        // 已結束會話（從磁碟讀取）亦應得出相同模式還原序列。
        journal.release();
        assert_eq!(
            journal.tail(20, 1).modes,
            "\x1b[?1049h\x1b[?1h\x1b[?1002h\x1b[?1006h\x1b[?2004h"
        );
    }

    #[test]
    fn write_record_coalesces_small_and_vectored_large_frames_across_short_writes() {
        struct CountingWriter {
            bytes: Vec<u8>,
            calls: usize,
            max_step: Option<usize>,
            interrupt_next: bool,
        }

        impl Write for CountingWriter {
            fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
                self.calls += 1;
                if self.interrupt_next {
                    self.interrupt_next = false;
                    return Err(io::Error::new(io::ErrorKind::Interrupted, "interrupted"));
                }
                let take = self.max_step.map_or(buf.len(), |step| buf.len().min(step));
                self.bytes.extend_from_slice(&buf[..take]);
                Ok(take)
            }

            fn write_vectored(&mut self, bufs: &[IoSlice<'_>]) -> io::Result<usize> {
                self.calls += 1;
                if self.interrupt_next {
                    self.interrupt_next = false;
                    return Err(io::Error::new(io::ErrorKind::Interrupted, "interrupted"));
                }
                let limit = self.max_step.unwrap_or(usize::MAX);
                let mut left = limit;
                let mut total = 0;
                for slice in bufs {
                    let take = slice.len().min(left);
                    self.bytes.extend_from_slice(&slice[..take]);
                    total += take;
                    left -= take;
                    if left == 0 {
                        break;
                    }
                }
                Ok(total)
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let mut single = CountingWriter {
            bytes: Vec::new(),
            calls: 0,
            max_step: None,
            interrupt_next: false,
        };
        write_record(&mut single, 1, &[b'x'; 128]).unwrap();
        assert_eq!(single.calls, 1);
        write_record(&mut single, 2, &[b'y'; 4084]).unwrap();
        assert_eq!(single.calls, 2);
        write_record(&mut single, 3, &[b'z'; 16 * 1024]).unwrap();
        assert_eq!(single.calls, 3);

        // 短寫與 EINTR 中斷時仍完整寫出大訊框，磁碟分段讀回完全一致。
        let mut partial = CountingWriter {
            bytes: Vec::new(),
            calls: 0,
            max_step: Some(7),
            interrupt_next: true,
        };
        let large = vec![0xA5u8; 64 * 1024];
        write_record(&mut partial, 9, &large).unwrap();
        assert_eq!(partial.bytes.len(), 12 + large.len());
        assert_eq!(&partial.bytes[..8], &9u64.to_be_bytes());
        assert_eq!(&partial.bytes[8..12], &(large.len() as u32).to_be_bytes());
        assert_eq!(&partial.bytes[12..], large.as_slice());

        let root = tempfile::tempdir().unwrap();
        let mut journal = Journal::open(root.path(), 256 * 1024, 512 * 1024).unwrap();
        for size in [0usize, 1, 4084, 4085, 16384, 65536] {
            let payload = vec![(size % 251) as u8; size];
            journal.append(&payload).unwrap();
        }
        let expected = seen(journal.after(0));
        drop(journal);
        let closed = Journal::closed(root.path(), 256 * 1024, 512 * 1024).unwrap();
        assert_eq!(seen(closed.after(0)), expected);
    }
}
