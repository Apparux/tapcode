//! 啟動時的選擇畫面：這時 CLI 還沒有輸入框，貼進去的字被畫面吃掉，回車選中目前的選項。畫面長什麼樣、
//! 游標停在哪一項由各 CLI 的外掛判斷（harness/ 的 `Cli::startup_prompt`、`Cli::startup_cursor`：Claude Code
//! 見 `harness/claude/startup.rs`，Codex 見 `harness/codex/startup.rs`）；這裡是共用的：畫面的種類、把輸出
//! 變成看得到的字（`visible`），與把只寫變了的格子疊成整個畫面的小終端（`Screen`）。

use serde::Serialize;

/// 啟動時在等你選的是什麼。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Prompt {
    /// 信任這個資料夾（可以在對話頁直接選，見 `Runtime::accept_startup`）。
    Trust,
    /// 其他啟動時的選擇：到終端裡選。
    Choice,
    /// 問要不要信任新的或改過的 hook（Codex：Tap-Code 掛的審批、提問；可以在對話頁直接信任）。
    Hooks,
}

/// 終端輸出變成看得到的字：控制序列去掉；Ink 用游標往右移、換欄代替空白，當成空白；換行、游標
/// 上下移、定位當成換行。空白連在一起的併成一個。
pub fn visible(data: &[u8]) -> String {
    let mut out = Vec::with_capacity(data.len());
    let mut index = 0;
    while index < data.len() {
        match data[index] {
            0x1b => {
                index += 1;
                match data.get(index) {
                    Some(b'[') => {
                        index += 1;
                        while index < data.len() && !(0x40..=0x7e).contains(&data[index]) {
                            index += 1;
                        }
                        match data.get(index) {
                            Some(b'C' | b'G' | b'`' | b'I' | b'Z') => out.push(b' '),
                            Some(b'A' | b'B' | b'E' | b'F' | b'H' | b'f' | b'd') => out.push(b'\n'),
                            _ => {}
                        }
                        index += 1;
                    }
                    // OSC 以 BEL 或 ST 結束；DCS、SOS、PM、APC 以 ST 結束。
                    Some(b']' | b'P' | b'X' | b'^' | b'_') => {
                        index += 1;
                        while index < data.len() {
                            if data[index] == 0x07 {
                                index += 1;
                                break;
                            }
                            if data[index] == 0x1b && data.get(index + 1) == Some(&b'\\') {
                                index += 2;
                                break;
                            }
                            index += 1;
                        }
                    }
                    // 選字元集（ESC ( B 這種）多一個位元組。
                    Some(b'(' | b')' | b'*' | b'+') => index += 2,
                    Some(_) => index += 1,
                    None => {}
                }
            }
            b'\r' | b'\n' => {
                out.push(b'\n');
                index += 1;
            }
            byte if byte < 0x20 || byte == 0x7f => index += 1,
            byte => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// 終端畫面格子：寬字元（如 CJK）佔兩欄，前一欄放 `Char(ch)`，後一欄放 `Continuation` 佔位，
/// 讓 `CSI nC/nD`、`CSI P/@` 依顯示寬度精確定位，讀行時再略過佔位。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Cell {
    Char(char),
    Continuation,
}

impl Cell {
    const BLANK: Self = Self::Char(' ');
}

/// 跨幀控制序列狀態機：確保 ESC／CSI／OSC／DCS／字元集切換被切在兩個 PTY 讀取幀之間時不會被當成普通文字畫出。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
enum EscState {
    #[default]
    Ground,
    /// 已讀入 `\x1b`，等待下一個字元。
    Esc,
    /// 已讀入 `\x1b[`，正累積 CSI 參數直到終結字元 `\x40..=\x7e`。
    Csi {
        private: bool,
        params: Vec<usize>,
        number: Option<usize>,
        len: usize,
    },
    /// 已讀入 OSC／DCS／SOS／PM／APC 開頭，等待 BEL（`\x07`）或 ST（`\x1b\\`）。
    String { saw_esc: bool, len: usize },
    /// 已讀入 `\x1b(`／`)`／`*`／`+`，等待忽略下一個字元集設計字元。
    Charset,
}

/// 輕量終端畫面模擬：支援游標移動、清除、捲動、寬字元（CJK 佔兩欄）、`ESC M`／`ESC D`／`ESC E`、
/// 游標保存／還原、行插刪、跨幀 UTF-8 與控制序列緩衝及動態改大小，供啟動選擇畫面與終端審批／提問面板精確還原畫面。
pub(crate) struct Screen {
    rows: usize,
    cols: usize,
    cells: Vec<Vec<Cell>>,
    row: usize,
    col: usize,
    saved_row: usize,
    saved_col: usize,
    /// 跨幀不完整 UTF-8 位元組緩衝（最多 3 位元組），避免 PTY 讀取把寬字元或盒線切在兩幀邊界產生亂碼。
    pending_utf8: Vec<u8>,
    /// 跨幀控制序列解析狀態，避免 ESC／CSI／OSC 在幀邊界被截斷成普通可見字元。
    esc: EscState,
}

impl Screen {
    pub(crate) fn new(rows: usize, cols: usize) -> Self {
        let rows = rows.clamp(2, 300);
        let cols = cols.clamp(10, 500);
        Self {
            rows,
            cols,
            cells: vec![vec![Cell::BLANK; cols]; rows],
            row: 0,
            col: 0,
            saved_row: 0,
            saved_col: 0,
            pending_utf8: Vec::new(),
            esc: EscState::Ground,
        }
    }

    /// 依回放批次中的 `sizes` 紀錄按序號重放輸出與動態改尺寸，避免窄終端／視窗變更導致畫面錯位。
    pub(crate) fn replay_batch(
        batch: &crate::replay::Batch,
        fallback_rows: usize,
        fallback_cols: usize,
    ) -> Self {
        let first_seq = batch
            .frames
            .first()
            .map(|frame| frame.sequence)
            .unwrap_or(0);
        let mut size_idx = 0usize;
        let mut init_rows = fallback_rows;
        let mut init_cols = fallback_cols;
        while size_idx < batch.sizes.len() && batch.sizes[size_idx].after < first_seq {
            init_rows = batch.sizes[size_idx].rows as usize;
            init_cols = batch.sizes[size_idx].cols as usize;
            size_idx += 1;
        }
        let mut screen = Self::new(init_rows, init_cols);
        for frame in &batch.frames {
            screen.feed(&frame.data);
            while size_idx < batch.sizes.len() && batch.sizes[size_idx].after <= frame.sequence {
                let sz = batch.sizes[size_idx];
                screen.resize(sz.rows as usize, sz.cols as usize);
                size_idx += 1;
            }
        }
        while size_idx < batch.sizes.len() {
            let sz = batch.sizes[size_idx];
            screen.resize(sz.rows as usize, sz.cols as usize);
            size_idx += 1;
        }
        screen
    }

    /// 動態調整終端大小：保留靠底端的可見行（確保目前游標所在行留在畫面內），並修補邊界切斷的寬字元。
    pub(crate) fn resize(&mut self, rows: usize, cols: usize) {
        let rows = rows.clamp(2, 300);
        let cols = cols.clamp(10, 500);
        if rows == self.rows && cols == self.cols {
            return;
        }
        if rows < self.rows {
            let drop_max = self.rows - rows;
            // 若游標偏下，從頂端捲出讓游標留在新高度內；否則從底端裁掉空白行。
            let drop_top = self
                .row
                .saturating_add(1)
                .saturating_sub(rows)
                .min(drop_max);
            if drop_top > 0 {
                self.cells.drain(0..drop_top);
                self.row = self.row.saturating_sub(drop_top);
                self.saved_row = self.saved_row.saturating_sub(drop_top);
            }
            self.cells.truncate(rows);
        } else if rows > self.rows {
            let extra = rows - self.rows;
            self.cells
                .extend((0..extra).map(|_| vec![Cell::BLANK; self.cols]));
        }
        for line in &mut self.cells {
            if cols < line.len() {
                line.truncate(cols);
                Self::repair_wide_boundaries(line);
            } else if cols > line.len() {
                line.resize(cols, Cell::BLANK);
            }
        }
        self.rows = rows;
        self.cols = cols;
        self.row = self.row.min(self.rows - 1);
        self.col = self.col.min(self.cols - 1);
        self.saved_row = self.saved_row.min(self.rows - 1);
        self.saved_col = self.saved_col.min(self.cols - 1);
    }

    fn clear(&mut self) {
        for line in &mut self.cells {
            line.fill(Cell::BLANK);
        }
    }

    fn newline(&mut self) {
        if self.row + 1 >= self.rows {
            self.cells.remove(0);
            self.cells.push(vec![Cell::BLANK; self.cols]);
        } else {
            self.row += 1;
        }
    }

    fn reverse_index(&mut self) {
        if self.row == 0 {
            self.cells.pop();
            self.cells.insert(0, vec![Cell::BLANK; self.cols]);
        } else {
            self.row -= 1;
        }
    }

    fn clear_cell_at(line: &mut [Cell], col: usize) {
        if col >= line.len() {
            return;
        }
        match line[col] {
            Cell::Continuation => {
                line[col] = Cell::BLANK;
                if col > 0 {
                    line[col - 1] = Cell::BLANK;
                }
            }
            Cell::Char(_) => {
                line[col] = Cell::BLANK;
                if col + 1 < line.len() && line[col + 1] == Cell::Continuation {
                    line[col + 1] = Cell::BLANK;
                }
            }
        }
    }

    fn clear_range(line: &mut [Cell], start: usize, end: usize) {
        let len = line.len();
        let start = start.min(len);
        let end = end.min(len);
        if start >= end {
            return;
        }
        if line[start] == Cell::Continuation && start > 0 {
            line[start - 1] = Cell::BLANK;
        }
        if end < len && line[end] == Cell::Continuation {
            line[end] = Cell::BLANK;
        }
        line[start..end].fill(Cell::BLANK);
    }

    /// 清除因截斷或局部插入刪除造成的孤立佔位格或被切斷的尾端寬字元。
    fn repair_wide_boundaries(line: &mut [Cell]) {
        if line.is_empty() {
            return;
        }
        if line[0] == Cell::Continuation {
            line[0] = Cell::BLANK;
        }
        let mut idx = 0;
        while idx < line.len() {
            match line[idx] {
                Cell::Continuation => {
                    line[idx] = Cell::BLANK;
                    idx += 1;
                }
                Cell::Char(ch) => {
                    let width = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(1);
                    if width == 2 {
                        if idx + 1 >= line.len() || line[idx + 1] != Cell::Continuation {
                            line[idx] = Cell::BLANK;
                            idx += 1;
                        } else {
                            idx += 2;
                        }
                    } else {
                        idx += 1;
                    }
                }
            }
        }
    }

    fn put(&mut self, ch: char) {
        let width = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
        if width == 0 {
            return;
        }
        if width == 2 && self.cols < 2 {
            return;
        }
        if self.col + width > self.cols {
            if self.col < self.cols {
                Self::clear_range(&mut self.cells[self.row], self.col, self.cols);
            }
            self.col = 0;
            self.newline();
        }
        let line = &mut self.cells[self.row];
        Self::clear_cell_at(line, self.col);
        if width == 2 {
            Self::clear_cell_at(line, self.col + 1);
            line[self.col] = Cell::Char(ch);
            line[self.col + 1] = Cell::Continuation;
            self.col += 2;
        } else {
            line[self.col] = Cell::Char(ch);
            self.col += 1;
        }
    }

    fn csi(&mut self, private: bool, params: &[usize], last: char) {
        let at = |index: usize, default: usize| {
            params
                .get(index)
                .copied()
                .filter(|n| *n > 0)
                .unwrap_or(default)
        };
        if private {
            // 換到另一個畫面（alt screen）時從空的開始。
            if (last == 'h' || last == 'l') && params.contains(&1049) {
                self.clear();
            }
            return;
        }
        match last {
            'H' | 'f' => {
                self.row = (at(0, 1) - 1).min(self.rows - 1);
                self.col = (at(1, 1) - 1).min(self.cols - 1);
            }
            'A' => self.row = self.row.saturating_sub(at(0, 1)),
            'B' | 'e' => self.row = (self.row + at(0, 1)).min(self.rows - 1),
            'C' | 'a' => self.col = (self.col + at(0, 1)).min(self.cols - 1),
            'D' => self.col = self.col.saturating_sub(at(0, 1)),
            'E' => {
                self.row = (self.row + at(0, 1)).min(self.rows - 1);
                self.col = 0;
            }
            'F' => {
                self.row = self.row.saturating_sub(at(0, 1));
                self.col = 0;
            }
            'G' | '`' => self.col = (at(0, 1) - 1).min(self.cols - 1),
            'd' => self.row = (at(0, 1) - 1).min(self.rows - 1),
            // CHT（Cursor Forward Tabulation）：向前跳 n 個 8 欄 tab 停點，停在最後一欄不換行。
            'I' => {
                let col = self.col.min(self.cols - 1);
                let n = at(0, 1);
                self.col = (col / 8)
                    .saturating_add(n)
                    .saturating_mul(8)
                    .min(self.cols - 1);
            }
            // CBT（Cursor Backward Tabulation）：向後跳 n 個 8 欄 tab 停點，停在第 0 欄不跨行。
            'Z' => {
                let col = self.col.min(self.cols - 1);
                let n = at(0, 1);
                self.col = if col == 0 {
                    0
                } else {
                    ((col - 1) / 8).saturating_sub(n - 1) * 8
                };
            }
            's' => {
                self.saved_row = self.row;
                self.saved_col = self.col;
            }
            'u' => {
                self.row = self.saved_row.min(self.rows - 1);
                self.col = self.saved_col.min(self.cols - 1);
            }
            'K' => {
                let line = &mut self.cells[self.row];
                match params.first().copied().unwrap_or(0) {
                    0 => Self::clear_range(line, self.col.min(self.cols), self.cols),
                    1 => Self::clear_range(line, 0, self.col.min(self.cols - 1) + 1),
                    _ => line.fill(Cell::BLANK),
                }
            }
            'J' => match params.first().copied().unwrap_or(0) {
                0 => {
                    Self::clear_range(
                        &mut self.cells[self.row],
                        self.col.min(self.cols),
                        self.cols,
                    );
                    for line in &mut self.cells[self.row + 1..] {
                        line.fill(Cell::BLANK);
                    }
                }
                1 => {
                    for line in &mut self.cells[..self.row] {
                        line.fill(Cell::BLANK);
                    }
                    Self::clear_range(
                        &mut self.cells[self.row],
                        0,
                        self.col.min(self.cols - 1) + 1,
                    );
                }
                _ => self.clear(),
            },
            'X' => {
                let end = (self.col + at(0, 1)).min(self.cols);
                Self::clear_range(&mut self.cells[self.row], self.col, end);
            }
            'P' => {
                let line = &mut self.cells[self.row];
                let col = self.col.min(self.cols);
                let count = at(0, 1).min(self.cols.saturating_sub(col));
                if count > 0 {
                    Self::clear_range(line, col, col + count);
                    line.drain(col..col + count);
                    line.resize(self.cols, Cell::BLANK);
                    Self::repair_wide_boundaries(line);
                }
            }
            '@' => {
                let line = &mut self.cells[self.row];
                let col = self.col.min(self.cols);
                let count = at(0, 1).min(self.cols.saturating_sub(col));
                if count > 0 {
                    if col < line.len() && line[col] == Cell::Continuation && col > 0 {
                        line[col - 1] = Cell::BLANK;
                        line[col] = Cell::BLANK;
                    }
                    line.splice(col..col, std::iter::repeat_n(Cell::BLANK, count));
                    line.truncate(self.cols);
                    Self::repair_wide_boundaries(line);
                }
            }
            'L' => {
                let count = at(0, 1).min(self.rows.saturating_sub(self.row));
                for _ in 0..count {
                    self.cells.pop();
                    self.cells.insert(self.row, vec![Cell::BLANK; self.cols]);
                }
            }
            'M' => {
                let count = at(0, 1).min(self.rows.saturating_sub(self.row));
                for _ in 0..count {
                    self.cells.remove(self.row);
                    self.cells.push(vec![Cell::BLANK; self.cols]);
                }
            }
            'S' => {
                let count = at(0, 1).min(self.rows);
                for _ in 0..count {
                    self.cells.remove(0);
                    self.cells.push(vec![Cell::BLANK; self.cols]);
                }
            }
            'T' => {
                let count = at(0, 1).min(self.rows);
                for _ in 0..count {
                    self.cells.pop();
                    self.cells.insert(0, vec![Cell::BLANK; self.cols]);
                }
            }
            _ => {}
        }
    }

    fn step(&mut self, ch: char) {
        const MAX_CSI_LEN: usize = 256;
        const MAX_STRING_LEN: usize = 64 * 1024;

        match std::mem::take(&mut self.esc) {
            EscState::Ground => match ch {
                '\x1b' => self.esc = EscState::Esc,
                '\r' => self.col = 0,
                '\n' => self.newline(),
                '\x08' => self.col = self.col.saturating_sub(1),
                '\t' => self.col = ((self.col / 8 + 1) * 8).min(self.cols - 1),
                ch if (ch as u32) < 0x20 || ch == '\x7f' => {}
                ch => self.put(ch),
            },
            EscState::Esc => match ch {
                '\x18' | '\x1a' => {
                    // CAN / SUB 中止控制序列回到 Ground。
                }
                '[' => {
                    self.esc = EscState::Csi {
                        private: false,
                        params: Vec::new(),
                        number: None,
                        len: 0,
                    };
                }
                ']' | 'P' | 'X' | '^' | '_' => {
                    self.esc = EscState::String {
                        saw_esc: false,
                        len: 0,
                    };
                }
                '(' | ')' | '*' | '+' => self.esc = EscState::Charset,
                // RI（Reverse Index）：agy 局部重畫大量使用 `\r\x1bM` 逐行回捲重寫。
                'M' => self.reverse_index(),
                // IND（Index）
                'D' => self.newline(),
                // NEL（Next Line）
                'E' => {
                    self.col = 0;
                    self.newline();
                }
                // DECSC / DECRC（保存／還原游標）
                '7' => {
                    self.saved_row = self.row;
                    self.saved_col = self.col;
                }
                '8' => {
                    self.row = self.saved_row.min(self.rows - 1);
                    self.col = self.saved_col.min(self.cols - 1);
                }
                '\x1b' => self.esc = EscState::Esc,
                _ => {}
            },
            EscState::Csi {
                mut private,
                mut params,
                mut number,
                len,
            } => match ch {
                '\x18' | '\x1a' => {
                    // CAN / SUB 中止 CSI 控制序列回到 Ground。
                }
                '?' | '>' | '<' | '=' => {
                    private = true;
                    if len < MAX_CSI_LEN {
                        self.esc = EscState::Csi {
                            private,
                            params,
                            number,
                            len: len + 1,
                        };
                    }
                }
                '0'..='9' => {
                    let digit = ch as usize - '0' as usize;
                    number = Some(number.unwrap_or(0).saturating_mul(10).saturating_add(digit));
                    if len < MAX_CSI_LEN {
                        self.esc = EscState::Csi {
                            private,
                            params,
                            number,
                            len: len + 1,
                        };
                    }
                }
                ';' => {
                    params.push(number.take().unwrap_or(0));
                    if len < MAX_CSI_LEN {
                        self.esc = EscState::Csi {
                            private,
                            params,
                            number,
                            len: len + 1,
                        };
                    }
                }
                '\x40'..='\x7e' => {
                    if let Some(num) = number {
                        params.push(num);
                    }
                    self.csi(private, &params, ch);
                }
                '\x1b' => self.esc = EscState::Esc,
                _ => {
                    if len < MAX_CSI_LEN {
                        self.esc = EscState::Csi {
                            private,
                            params,
                            number,
                            len: len + 1,
                        };
                    }
                }
            },
            EscState::String { saw_esc, len } => {
                if ch == '\x07' || ch == '\x18' || ch == '\x1a' || (saw_esc && ch == '\\') {
                    // BEL、CAN、SUB 或 ST（ESC \）結束字串控制序列，回到 Ground。
                } else if saw_esc {
                    // 照 xterm.js 語意：字串控制序列中遇 ESC 後接非 '\' 時，結束字串序列並將該 ESC
                    // 視為新控制序列的起始，避免未閉合 OSC 吞掉後續清屏或重畫序列造成幽靈面板。
                    self.esc = EscState::Esc;
                    self.step(ch);
                } else if len < MAX_STRING_LEN {
                    self.esc = EscState::String {
                        saw_esc: ch == '\x1b',
                        len: len + 1,
                    };
                }
            }
            EscState::Charset => {
                // 略過字元集設計字元並回到 Ground。
                if ch == '\x1b' {
                    self.esc = EscState::Esc;
                }
            }
        }
    }

    pub(crate) fn feed(&mut self, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        let combined;
        let mut bytes: &[u8] = if self.pending_utf8.is_empty() {
            data
        } else {
            let mut buf = std::mem::take(&mut self.pending_utf8);
            buf.extend_from_slice(data);
            combined = buf;
            &combined
        };
        let mut decoded = String::with_capacity(bytes.len());
        loop {
            match std::str::from_utf8(bytes) {
                Ok(valid) => {
                    decoded.push_str(valid);
                    break;
                }
                Err(err) => {
                    let valid_up_to = err.valid_up_to();
                    if valid_up_to > 0 {
                        decoded.push_str(
                            std::str::from_utf8(&bytes[..valid_up_to]).unwrap_or_default(),
                        );
                    }
                    match err.error_len() {
                        Some(invalid_len) => {
                            decoded.push('\u{FFFD}');
                            bytes = &bytes[valid_up_to + invalid_len..];
                        }
                        None => {
                            // 尾端為尚未收齊的多位元組 UTF-8 前綴，留待下一幀接續解碼。
                            self.pending_utf8.extend_from_slice(&bytes[valid_up_to..]);
                            break;
                        }
                    }
                }
            }
        }
        for ch in decoded.chars() {
            self.step(ch);
        }
    }

    pub(crate) fn cols(&self) -> usize {
        self.cols
    }

    pub(crate) fn lines(&self) -> Vec<String> {
        self.cells
            .iter()
            .map(|line| {
                let mut s = String::with_capacity(line.len());
                for cell in line {
                    if let Cell::Char(ch) = *cell {
                        s.push(ch);
                    }
                }
                s.trim_end().to_string()
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::replay::{Batch, Frame, Resize};

    #[test]
    fn screen_handles_wide_cjk_relative_cursor_moves_and_reverse_index() {
        // 模擬 agy 1.5.26 中文多選勾選的真實定位方式（CSI nD 依顯示寬度計算）
        let rule = "─".repeat(112);
        let seq = format!(
            "Question{rule}\r\n\r\nQuestion 2/2: 需要哪些功能？\r\n\r\n\
             > 1. [ ] 登录\x1b[K\r\n  2. [ ] 搜索\x1b[K\r\n  3. [ ] 深色模式\r\n  4. Write-in...\r\n\
             \x1b[4A\x1b[6Cx]\r  1. [x] 登录\x1b[K\r\n> 2. [ ] 搜索\x1b[K\x1b[7Dx]"
        );
        let mut screen = Screen::new(20, 120);
        screen.feed(seq.as_bytes());
        let lines = screen.lines();
        assert!(lines.iter().any(|l| l == "  1. [x] 登录"), "{lines:#?}");
        assert!(lines.iter().any(|l| l == "> 2. [x] 搜索"), "{lines:#?}");
        assert!(lines.iter().any(|l| l == "  3. [ ] 深色模式"), "{lines:#?}");

        // 驗證 ESC M（Reverse Index）與游標保存／還原
        let mut ri = Screen::new(6, 40);
        ri.feed(b"line0\r\nline1\r\nline2\r\x1bMUPDATED1\x1b7\r\nline2b\x1b8!");
        let ri_lines = ri.lines();
        assert_eq!(ri_lines[0], "line0");
        assert_eq!(ri_lines[1], "UPDATED1!");
        assert_eq!(ri_lines[2], "line2b");
    }

    #[test]
    fn screen_replay_batch_applies_recorded_resizes_in_sequence() {
        let batch = Batch {
            frames: vec![
                Frame {
                    sequence: 1,
                    data: b"first-row\r\nsecond-row".to_vec(),
                },
                Frame {
                    sequence: 2,
                    data: b"\r\nthird-row-after-narrow".to_vec(),
                },
            ],
            latest: 2,
            first: 1,
            gap: false,
            modes: String::new(),
            sizes: vec![
                Resize {
                    after: 0,
                    cols: 120,
                    rows: 36,
                },
                Resize {
                    after: 1,
                    cols: 40,
                    rows: 12,
                },
            ],
        };
        let screen = Screen::replay_batch(&batch, 36, 120);
        assert_eq!(screen.cols, 40);
        assert_eq!(screen.rows, 12);
        let lines = screen.lines();
        assert!(lines.iter().any(|l| l == "first-row"));
        assert!(lines.iter().any(|l| l == "third-row-after-narrow"));

        // 驗證跨幀切斷 3-byte UTF-8（中文與盒線）時不產生亂碼。
        let mut split_screen = Screen::new(4, 40);
        let msg = "──── 中文测试 ────".as_bytes();
        for chunk in msg.chunks(2) {
            split_screen.feed(chunk);
        }
        assert_eq!(split_screen.lines()[0], "──── 中文测试 ────");
    }

    #[test]
    fn screen_buffers_split_escape_sequences_identically_at_every_byte_boundary() {
        // 在任何單一位元組切開（包含 ESC、CSI、OSC、UTF-8 中間）重放真實錄製，
        // 還原出的每一行都必須與整份一次餵入完全相同。
        let samples: &[(&str, &[u8])] = &[
            (
                "zh-multi-checked",
                include_bytes!("harness/agy/testdata/1.5.26-question-zh-multi-checked.bin"),
            ),
            (
                "zh-single",
                include_bytes!("harness/agy/testdata/1.5.26-question-zh-single.bin"),
            ),
            (
                "confirm-command",
                include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
            ),
            (
                "confirm-command-amend",
                include_bytes!("harness/agy/testdata/1.5.26-confirm-command-amend.bin"),
            ),
            (
                "confirm-command-long",
                include_bytes!("harness/agy/testdata/1.5.26-confirm-command-long.bin"),
            ),
            (
                "confirm-command-wide-wrap",
                include_bytes!("harness/agy/testdata/1.5.26-confirm-command-wide-wrap.bin"),
            ),
        ];
        for &(name, raw) in samples {
            let mut whole = Screen::new(36, 120);
            whole.feed(raw);
            let expected = whole.lines();

            // 1. 逐 1 位元組餵入（同時覆蓋每一個控制序列與 UTF-8 切點）。
            let mut byte_by_byte = Screen::new(36, 120);
            for b in raw {
                byte_by_byte.feed(std::slice::from_ref(b));
            }
            assert_eq!(
                byte_by_byte.lines(),
                expected,
                "{name}: 逐位元組切分重放結果必須與一次餵入完全一致"
            );

            // 2. 在每個 ESC 序列中段單刀切分（精確對應 PTY 雙幀邊界切到 CSI/OSC）。
            for (idx, &b) in raw.iter().enumerate() {
                if b == 0x1b {
                    for offset in [1usize, 2, 3, 5] {
                        let cut = idx + offset;
                        if cut < raw.len() {
                            let mut split = Screen::new(36, 120);
                            split.feed(&raw[..cut]);
                            split.feed(&raw[cut..]);
                            assert_eq!(
                                split.lines(),
                                expected,
                                "{name}: 在位移 {cut}（ESC+{offset}）切分後結果不同"
                            );
                        }
                    }
                }
            }
        }

        // 未閉合 OSC 緊接 ESC[2J ESC[H 清屏時，須照 xterm.js 語意中止 OSC 並執行清屏，不得吞字留下幽靈面板。
        let mut s = Screen::new(4, 40);
        s.feed(b"OLD PANEL\x1b]0;unterminated-title\x1b[2J\x1b[HNEW LINE");
        let lines = s.lines();
        assert_eq!(lines[0], "NEW LINE");
        assert!(lines.iter().all(|l| !l.contains("OLD PANEL")));

        // CAN (0x18) 與 SUB (0x1a) 立即中止未結束的字串控制序列並恢復正常輸出。
        let mut s2 = Screen::new(4, 40);
        s2.feed(b"\x1b]0;broken\x18AFTER_CAN\r\n\x1bPbroken\x1aAFTER_SUB");
        let lines2 = s2.lines();
        assert_eq!(lines2[0], "AFTER_CAN");
        assert_eq!(lines2[1], "AFTER_SUB");
    }

    #[test]
    fn screen_supports_csi_cbt_and_cht_tabulation() {
        // 報告驗證情境：\x1b[20G（col=19）\n\x1b[2Zx → x 應落在第 2 列第 8 欄（0 起算），與 xterm 一致。
        let mut s = Screen::new(4, 40);
        s.feed(b"\x1b[20G\n\x1b[2Zx");
        assert_eq!(s.lines()[1], "        x");

        // CBT 停點與邊界：停點 16 → 8、17 → 16、8 → 0、0 → 0、參數 0 同 1、超界夾到 0 且不換行。
        let mut cbt = Screen::new(4, 30);
        cbt.feed(b"\x1b[17G\x1b[ZA"); // col=16 -> 8
        assert_eq!(cbt.lines()[0], "        A");
        cbt.feed(b"\r\n\x1b[18G\x1b[0ZB"); // col=17, Ps=0 當 1 -> 16
        assert_eq!(cbt.lines()[1], "                B");
        cbt.feed(b"\r\n\x1b[9G\x1b[ZC"); // col=8 -> 0
        assert_eq!(cbt.lines()[2], "C");
        cbt.feed(b"\r\n\x1b[1G\x1b[5ZD"); // col=0, 超界仍為 0
        assert_eq!(cbt.lines()[3], "D");

        // 延遲換行（寫滿最後一欄，col == cols）後執行 CBT 應從最後一欄（cols - 1）往回找停點。
        let mut edge = Screen::new(2, 20);
        edge.feed(b"01234567890123456789\x1b[Z!");
        // cols=20，最後一欄為 19，前一個停點為 16。
        assert_eq!(edge.lines()[0], "0123456789012345!789");

        // CHT 向前跳停點：0 → 8、7 → 8、8 → 16、CSI 2I (0 → 16)、CSI 0I 同 1、超界夾在 cols - 1 不換行。
        let mut cht = Screen::new(4, 20);
        cht.feed(b"\x1b[IA"); // col=0 -> 8
        assert_eq!(cht.lines()[0], "        A");
        cht.feed(b"\r\n\x1b[8G\x1b[0IB"); // col=7 -> 8
        assert_eq!(cht.lines()[1], "        B");
        cht.feed(b"\r\n\x1b[2IC"); // col=0 -> 16
        assert_eq!(cht.lines()[2], "                C");
        cht.feed(b"\r\n\x1b[9G\x1b[5ID"); // col=8, 超界夾在 19 (cols - 1)
        assert_eq!(cht.lines()[3], "                   D");
    }
}
