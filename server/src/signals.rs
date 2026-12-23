//! 從 PTY 輸出辨識 CLI 自己送出的終端訊號：響鈴、通知、視窗標題、粘貼模式與 CLI 回報的狀態。
//! 只觀察位元組，不改寫輸出；解析狀態跨分段保留，序列被切開時也不會誤判。

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signal {
    Bell,
    Notify {
        title: Option<String>,
        body: String,
    },
    Title(String),
    /// CLI 開關了括號粘貼（`CSI ? 2004 h/l`）：後端替你送出排隊的訊息時要照著用。
    Paste(bool),
    /// CLI 回報自己的狀態（`OSC 7501 ; state=<狀態>:app=<CLI>[:kind=<種類>]`，Codex 0.166 起）：idle、
    /// working、done、blocked（停在選單上等你，`kind` 是 permission、question…），結束時是 clear。
    Program {
        state: String,
        kind: Option<String>,
    },
}

const LIMIT: usize = 4096;
/// CSI 參數只需要認得模式切換，太長的直接不看。
const CSI_LIMIT: usize = 32;

#[derive(Clone, Copy)]
enum State {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEscape,
    Text,
    TextEscape,
}

pub struct Scanner {
    state: State,
    buffer: Vec<u8>,
    overflow: bool,
    csi: Vec<u8>,
}

impl Default for Scanner {
    fn default() -> Self {
        Self::new()
    }
}

impl Scanner {
    pub fn new() -> Self {
        Self {
            state: State::Ground,
            buffer: Vec::new(),
            overflow: false,
            csi: Vec::new(),
        }
    }

    pub fn feed(&mut self, data: &[u8], signals: &mut Vec<Signal>) {
        for &byte in data {
            self.step(byte, signals);
        }
    }

    fn step(&mut self, byte: u8, signals: &mut Vec<Signal>) {
        // CAN/SUB 依 VT 規範中止任何進行中的序列。
        if matches!(byte, 0x18 | 0x1a) {
            self.state = State::Ground;
            return;
        }
        match self.state {
            State::Ground => match byte {
                0x1b => self.state = State::Escape,
                0x07 => signals.push(Signal::Bell),
                _ => {}
            },
            State::Escape => self.escape(byte, signals),
            State::Csi => match byte {
                0x1b => self.state = State::Escape,
                0x07 => signals.push(Signal::Bell),
                0x40..=0x7e => {
                    self.state = State::Ground;
                    if matches!(byte, b'h' | b'l') {
                        if let Some(on) = paste_mode(&self.csi, byte == b'h') {
                            signals.push(Signal::Paste(on));
                        }
                    }
                }
                _ if self.csi.len() < CSI_LIMIT => self.csi.push(byte),
                _ => {}
            },
            State::Osc => match byte {
                0x07 => self.finish(signals),
                0x1b => self.state = State::OscEscape,
                _ if self.buffer.len() < LIMIT => self.buffer.push(byte),
                _ => self.overflow = true,
            },
            State::OscEscape => {
                if byte == b'\\' {
                    self.finish(signals);
                } else {
                    self.escape(byte, signals);
                }
            }
            // DCS、SOS、PM、APC 只以 ST 結束；其中的 BEL 不是響鈴。
            State::Text => {
                if byte == 0x1b {
                    self.state = State::TextEscape;
                }
            }
            State::TextEscape => {
                if byte == b'\\' {
                    self.state = State::Ground;
                } else {
                    self.escape(byte, signals);
                }
            }
        }
    }

    fn escape(&mut self, byte: u8, signals: &mut Vec<Signal>) {
        self.state = match byte {
            b']' => {
                self.buffer.clear();
                self.overflow = false;
                State::Osc
            }
            b'[' => {
                self.csi.clear();
                State::Csi
            }
            b'P' | b'X' | b'^' | b'_' => State::Text,
            0x1b => State::Escape,
            0x07 => {
                signals.push(Signal::Bell);
                State::Ground
            }
            _ => State::Ground,
        };
    }

    fn finish(&mut self, signals: &mut Vec<Signal>) {
        self.state = State::Ground;
        if !self.overflow {
            if let Some(signal) = parse_osc(&self.buffer) {
                signals.push(signal);
            }
        }
        self.buffer.clear();
        self.overflow = false;
    }
}

/// `?2004`（也可能和其他私有模式寫在一起，如 `?1004;2004`）才算括號粘貼的開關。
fn paste_mode(params: &[u8], on: bool) -> Option<bool> {
    let private = params.strip_prefix(b"?")?;
    private
        .split(|byte| *byte == b';')
        .any(|mode| mode == b"2004")
        .then_some(on)
}

fn parse_osc(payload: &[u8]) -> Option<Signal> {
    let text = String::from_utf8_lossy(payload);
    let (ident, rest) = text.split_once(';')?;
    match ident {
        "0" | "2" => Some(Signal::Title(clean(rest, 200))),
        "9" => {
            // ConEmu 以 OSC 9;<數字> 回報進度、目錄等狀態，不是通知。
            let head = rest.split(';').next().unwrap_or_default();
            if !head.is_empty() && head.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            notify(None, rest)
        }
        "7501" => program(rest),
        "777" => {
            let mut parts = rest.splitn(3, ';');
            if parts.next() != Some("notify") {
                return None;
            }
            let title = parts.next().map(|title| clean(title, 120));
            notify(
                title.filter(|title| !title.is_empty()),
                parts.next().unwrap_or_default(),
            )
        }
        _ => None,
    }
}

/// `state=blocked:app=codex:kind=permission` 這樣以冒號分開的欄位；沒有 `state=` 的（例如 Claude Code
/// 問終端支不支援時送的 `?`）不算。
fn program(payload: &str) -> Option<Signal> {
    let field = |name: &str| {
        payload
            .split(':')
            .find_map(|part| part.strip_prefix(name))
            .map(|value| clean(value, 40))
            .filter(|value| !value.is_empty())
    };
    Some(Signal::Program {
        state: field("state=")?,
        kind: field("kind="),
    })
}

fn notify(title: Option<String>, body: &str) -> Option<Signal> {
    let body = clean(body, 400);
    if body.is_empty() && title.is_none() {
        return None;
    }
    Some(Signal::Notify { title, body })
}

fn clean(text: &str, limit: usize) -> String {
    text.chars()
        .filter(|character| !character.is_control())
        .take(limit)
        .collect::<String>()
        .trim()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan(chunks: &[&[u8]]) -> Vec<Signal> {
        let mut scanner = Scanner::new();
        let mut signals = Vec::new();
        for chunk in chunks {
            scanner.feed(chunk, &mut signals);
        }
        signals
    }

    #[test]
    fn bell_outside_sequences_is_reported() {
        assert_eq!(scan(&[b"done\x07"]), vec![Signal::Bell]);
    }

    #[test]
    fn bel_terminating_osc_is_not_a_bell() {
        assert_eq!(
            scan(&[b"\x1b]0;\xe4\xbf\xae\xe5\xa4\x8d\x07"]),
            vec![Signal::Title("修复".into())]
        );
    }

    #[test]
    fn sequences_split_across_chunks_are_kept() {
        assert_eq!(
            scan(&[b"\x1b]9;Claude needs", b" your permission\x1b", b"\\"]),
            vec![Signal::Notify {
                title: None,
                body: "Claude needs your permission".into()
            }]
        );
    }

    #[test]
    fn conemu_progress_is_not_a_notification() {
        assert!(scan(&[b"\x1b]9;4;1;50\x07", b"\x1b]9;9;/tmp\x07"]).is_empty());
    }

    #[test]
    fn osc_777_notify_carries_title_and_body() {
        assert_eq!(
            scan(&[b"\x1b]777;notify;Codex;Turn complete\x07"]),
            vec![Signal::Notify {
                title: Some("Codex".into()),
                body: "Turn complete".into()
            }]
        );
    }

    #[test]
    fn codex_reports_its_own_state() {
        // Codex 0.166 實際送出的（終端沒有焦點時，一輪做完與停下來等你審批之前各響一聲）。
        assert_eq!(
            scan(&[
                b"\x1b]7501;state=working:app=codex\x1b\\",
                b"\x07\x1b]7501;state=done:app=codex\x1b\\",
                b"\x07\x1b]7501;state=blocked:app=codex:kind=permission\x1b\\",
                b"\x1b]7501;state=clear\x07",
            ]),
            vec![
                Signal::Program {
                    state: "working".into(),
                    kind: None
                },
                Signal::Bell,
                Signal::Program {
                    state: "done".into(),
                    kind: None
                },
                Signal::Bell,
                Signal::Program {
                    state: "blocked".into(),
                    kind: Some("permission".into())
                },
                Signal::Program {
                    state: "clear".into(),
                    kind: None
                },
            ]
        );
        // Claude Code 問終端支不支援時送的不算。
        assert!(scan(&[b"\x1b]7501;?\x07"]).is_empty());
    }

    #[test]
    fn device_control_strings_hide_their_bytes() {
        assert!(scan(&[b"\x1bPq\x07#0;2\x1b\\", b"\x1b_payload\x07\x1b\\"]).is_empty());
    }

    #[test]
    fn oversized_or_cancelled_strings_are_dropped() {
        let mut long = b"\x1b]2;".to_vec();
        long.extend(std::iter::repeat_n(b'a', LIMIT + 10));
        long.push(0x07);
        assert!(scan(&[&long]).is_empty());
        assert_eq!(scan(&[b"\x1b]2;x\x18\x07"]), vec![Signal::Bell]);
    }

    #[test]
    fn bracketed_paste_mode_switches_are_reported() {
        assert_eq!(
            scan(&[
                b"\x1b[?2004h",
                b"text\x1b[?1004;20",
                b"04l\x1b[2004h\x1b[?25l"
            ]),
            vec![Signal::Paste(true), Signal::Paste(false)]
        );
    }

    #[test]
    fn control_characters_are_removed_from_titles() {
        assert_eq!(
            scan(&[b"\x1b]2;a\x08b\x1b\\"]),
            vec![Signal::Title("ab".into())]
        );
    }
}
