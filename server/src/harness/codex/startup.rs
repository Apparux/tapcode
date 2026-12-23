//! Codex 啟動時的選擇畫面（第一輪開始之前）：信任這個資料夾（「Trust this folder?」）、要不要信任 Tap-Code
//! 掛的 hook（「Hooks need review」），以及其他要你選的（要不要更新到新版、新模型的介紹、登入方式…）。它用
//! ratatui 畫，只寫變了的格子，要照位置疊成畫面才讀得出來（`crate::startup::Screen`）。

use crate::{
    harness::CliReconnecting,
    startup::{Prompt, Screen},
};

/// 畫面上的字（照位置疊好的每一列）：`rows`、`cols` 是終端的大小。
fn screen_lines(data: &[u8], rows: usize, cols: usize) -> Vec<String> {
    let mut screen = Screen::new(rows, cols);
    screen.feed(data);
    screen.lines()
}

const HOOKS: &str = "Hooks need review";
const TRUST_HOOKS: &str = "Trust all and continue";
/// 信任這個資料夾（0.166：「Folder access」與一段說明，選項是「1. Trust and continue」與「2. Quit」，在 Agent
/// Command Center 裡開的是「2. Back to Agent Command Center」）。按 2、n、q、Esc 都是直接結束 Codex，回車
/// 選游標那一項；畫面出現之前送的鍵它會丟掉。
const TRUST_FOLDER: &str = "Trust this folder?";
const TRUST_CONTINUE: &str = "Trust and continue";
/// 到終端選的：明確不信任過的資料夾（「Open restricted」那一版）、新模型的介紹（「Use existing model」）。
const FOLDER_ACCESS: &str = "Folder access";
const NEW_MODEL: &str = "Use existing model";

/// 停在哪一種啟動時的選擇畫面：信任 hook、信任這個資料夾、其他的選擇；不是選擇畫面是 None。
pub fn prompt(data: &[u8], rows: usize, cols: usize) -> Option<Prompt> {
    let lines = screen_lines(data, rows, cols);
    let has = |text: &str| lines.iter().any(|line| line.contains(text));
    if has(HOOKS) && has(TRUST_HOOKS) {
        Some(Prompt::Hooks)
    } else if has(TRUST_FOLDER) && has(TRUST_CONTINUE) {
        Some(Prompt::Trust)
    } else if has(FOLDER_ACCESS) || has(NEW_MODEL) || waiting_menu(&lines) {
        Some(Prompt::Choice)
    } else {
        None
    }
}

/// 其他停在選單上等你的啟動畫面：游標停在有編號的一項（「› 1.」，登入畫面是「> 1.」），下面有按鍵提示
/// （「enter continue · esc skip」「Press enter to continue」）。有新版時一開就問要不要更新（0.166 → 0.167），
/// 若未識別啟動選單，對話頁不會顯示提示，送出的訊息也會直接落入更新選單。第一輪
/// 開始之前畫面上只有 Codex 自己的畫面，主畫面的輸入框（「› Ask Codex to do anything」）沒有編號。
fn waiting_menu(lines: &[String]) -> bool {
    let cursor = lines.iter().any(|line| {
        let rest = line.trim_start();
        let Some(rest) = rest.strip_prefix('›').or_else(|| rest.strip_prefix('>')) else {
            return false;
        };
        let rest = rest.trim_start();
        let digits = rest.chars().take_while(char::is_ascii_digit).count();
        digits > 0 && rest[digits..].starts_with('.')
    });
    let hint = lines.iter().any(|line| {
        let line = line.to_ascii_lowercase();
        (line.contains("enter") && line.contains("esc")) || line.contains("press enter to continue")
    });
    cursor && hint
}

/// 選擇畫面上游標（›）停在第幾項：「Trust and continue」是第 1 項，「Trust all and continue」是第 2 項。看不出來
/// 是 None。
pub fn selected(data: &[u8], rows: usize, cols: usize) -> Option<u32> {
    screen_lines(data, rows, cols).iter().find_map(|line| {
        let rest = line.trim_start().strip_prefix('›')?.trim_start();
        rest.split('.').next()?.trim().parse().ok()
    })
}

/// 從已還原的 Codex TUI 畫面行陣列判讀是否正處於與模型或伺服器斷線重連中。
///
/// 依據公開原始碼 `openai/codex`（`rust-v0.177.3`）：
/// - `codex-rs/rollout/src/policy.rs:220` 將 `EventMsg::StreamError` 列為暫態事件，不寫入 rollout；
/// - `codex-rs/tui/src/chatwidget/streaming.rs:523-533`、`protocol.rs:292-308`、`reconnect.rs:64-72`
///   與 `status_indicator_widget.rs:303-363` 只在底部輸入框上方的 `StatusIndicatorWidget` 狀態列渲染：
///   `[• |◦ ]<header> (<elapsed>[ • <key> to interrupt])[ · ...]`，其中 `<header>` 為
///   `Reconnecting... n/m`、`Reconnecting... waiting for network`、`Server is busy, reconnecting n/m`
///   或 `Reconnecting to server…`；
/// - 收到下一個非重試 `ServerNotification` 時（`protocol.rs:68-77`、`chatwidget.rs:1030-1034`）立即恢復
///   狀態列標題（或串流回覆時隱藏狀態列），畫面上的重連列隨之消失。
pub fn reconnecting_from_lines(lines: &[String]) -> Option<CliReconnecting> {
    let nonempty: Vec<&str> = lines
        .iter()
        .map(String::as_str)
        .filter(|line| !line.trim().is_empty())
        .collect();
    if nonempty.is_empty() {
        return None;
    }

    // 底部輸入框（composer，行首為 `›`）位於畫面尾端；若存在，狀態列一定在它上方。
    let composer_idx = nonempty
        .iter()
        .enumerate()
        .rev()
        .take(6)
        .find_map(|(i, line)| {
            let trimmed = line.trim_start();
            (trimmed == "›" || trimmed.starts_with("› ")).then_some(i)
        });
    let search_end = composer_idx.unwrap_or(nonempty.len());
    let search_start = search_end.saturating_sub(12);
    let window = &nonempty[search_start..search_end];

    let mut narrow_eligible = true;
    let mut detail_lines = 0usize;
    for &line in window.iter().rev() {
        // 完整狀態列：由下往上遇到第一列符合 Codex StatusIndicatorWidget 結構即定案，
        // 避免對話歷史上方出現過「Reconnecting...」文字時誤判。
        if let Some(header) = status_indicator_header(line) {
            return super::rollout::parse_reconnecting(header);
        }
        // 極窄終端把整行（連同計時括號）截成 `…` 時，僅在緊鄰輸入框上方的狀態列區（略過最多 4 行詳情列）
        // 且必須從第 0 欄開始以指示符起首，避免縮排的對話或命令輸出誤判。
        if narrow_eligible {
            let trimmed = line.trim_end();
            if let Some(rest) = trimmed
                .strip_prefix("• ")
                .or_else(|| trimmed.strip_prefix("◦ "))
            {
                if !rest.starts_with(char::is_whitespace) && rest.ends_with('…') {
                    return super::rollout::parse_reconnecting(rest);
                }
                narrow_eligible = false;
            } else if is_status_detail_line(line) && detail_lines < 4 {
                detail_lines += 1;
            } else {
                narrow_eligible = false;
            }
        }
    }
    None
}

/// 判斷是否為 `StatusIndicatorWidget` 主行下方附帶的詳情列（`  └ ...` 或其 4 格縮排續行）。
fn is_status_detail_line(line: &str) -> bool {
    line.starts_with("  └ ") || line.starts_with("    ")
}

/// 若該行符合 Codex `StatusIndicatorWidget` 狀態列（從第 0 欄開始：`[• |◦ ]<header> (<elapsed>...)`），
/// 傳回 `<header>`。行首有縮排（如助理訊息續行或命令輸出）時一律回 `None`。
fn status_indicator_header(line: &str) -> Option<&str> {
    let trimmed = line.trim_end();
    if trimmed.is_empty() || trimmed.starts_with(char::is_whitespace) {
        return None;
    }
    let without_bullet = trimmed
        .strip_prefix("• ")
        .or_else(|| trimmed.strip_prefix("◦ "))
        .unwrap_or(trimmed);
    if without_bullet.starts_with(char::is_whitespace) {
        return None;
    }
    let bytes = without_bullet.as_bytes();
    let mut search_from = 0;
    while let Some(rel) = without_bullet[search_from..].find(" (") {
        let pos = search_from + rel;
        let after_paren = &without_bullet[pos + 2..];
        if let Some(rest_after_elapsed) = strip_compact_elapsed(after_paren) {
            let valid_tail = rest_after_elapsed.is_empty()
                || rest_after_elapsed.starts_with(')')
                || rest_after_elapsed.starts_with(" • ")
                || rest_after_elapsed.starts_with(" •")
                || rest_after_elapsed.starts_with('…');
            if valid_tail {
                let header = without_bullet[..pos].trim_end();
                if !header.is_empty() {
                    return Some(header);
                }
            }
        }
        search_from = pos + 2;
        if search_from >= bytes.len() {
            break;
        }
    }
    None
}

/// 匹配 Codex `fmt_elapsed_compact` 的開頭：`0s`、`59s`、`1m 00s`、`1h 00m 00s`。
fn strip_compact_elapsed(text: &str) -> Option<&str> {
    let b = text.as_bytes();
    let mut i = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
    }
    if i == 0 || i >= b.len() {
        return None;
    }
    match b[i] {
        b's' => Some(&text[i + 1..]),
        b'm' => {
            // `<m>m <2 digits>s`
            let rest = text[i + 1..].strip_prefix(' ')?;
            strip_two_digits_unit(rest, b's')
        }
        b'h' => {
            // `<h>h <2 digits>m <2 digits>s`
            let rest = text[i + 1..].strip_prefix(' ')?;
            let rest = strip_two_digits_unit(rest, b'm')?;
            let rest = rest.strip_prefix(' ')?;
            strip_two_digits_unit(rest, b's')
        }
        _ => None,
    }
}

fn strip_two_digits_unit(text: &str, unit: u8) -> Option<&str> {
    let b = text.as_bytes();
    if b.len() >= 3 && b[0].is_ascii_digit() && b[1].is_ascii_digit() && b[2] == unit {
        Some(&text[3..])
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::startup::visible;

    /// Codex 0.166 開著新掛的 hook 時畫的（實際錄下來的：先畫主畫面，再只改變了的格子畫成這一頁，
    /// 「need」的 n 剛好跟主畫面同一格，沒有再寫一次）。終端 120×28。
    const CODEX_MAIN: &[u8] = b"\x1b[?1049h\x1b[1;1H\x1b[J\x1b[2;3H\x1b[38;5;75;49m>_ \x1b[1m\x1b[39;49mOpenAI Codex\x1b[22m (v0.166.0)\x1b[3;6Hloadin\x1b[3;9Hn\x1b[25;1H\x1b[1m\xe2\x80\xba\x1b[22m \x1b[2mAsk Codex to do anything\x1b[28;3H\x1b[1m?\x1b[22m for shortcuts";
    const CODEX_HOOKS: &[u8] = b"\x1b[?2026h\x1b[?25l\x1b[2;20H\x1b[0m\x1b[49m\x1b[K\x1b[3;30H\x1b[0m\x1b[49m\x1b[K\x1b[25;2H\x1b[0m\x1b[49m\x1b[K\x1b[28;2H\x1b[0m\x1b[49m\x1b[K\x1b[2;3H\x1b[1mHooks \x1b[2;10Heed review\x1b[3;3H\x1b[22m\x1b[38;5;3;49m2 hooks are new or changed.\x1b[4;3H\x1b[2m\x1b[39;49mHooks can run outside the sandbox after you trust them.\x1b[7;1H\x1b[22m\x1b[7m\x1b[1m\xe2\x80\xba 1. Review hooks                                                               \x1b[8;3H\x1b[27m\x1b[22m2.\x1b[8;6HTrust\x1b[8;12Hall\x1b[8;16Hand\x1b[8;20Hcontinue\x1b[9;3H3.\x1b[9;6HContinue\x1b[9;15Hwithout\x1b[9;23Htrusting\x1b[9;32H(hooks\x1b[9;39Hwon't\x1b[9;45Hrun)\x1b[11;3H\x1b[1menter\x1b[22m\x1b[2m\x1b[2m confirm \xc2\xb7 \x1b[22m\x1b[1mesc\x1b[22m\x1b[2m\x1b[2m skip                                                      \x1b[25;1H\x1b[22m \x1b[39m\x1b[49m\x1b[0m\x1b[?2026l";

    #[test]
    fn the_codex_hooks_review_is_read_from_the_overlaid_screen() {
        // 只看原始輸出讀不出「Hooks need review」（少了那個 n），要疊成畫面。
        assert!(!visible(CODEX_HOOKS).contains(HOOKS));
        let both = [CODEX_MAIN, CODEX_HOOKS].concat();
        assert_eq!(prompt(&both, 28, 120), Some(Prompt::Hooks));
        assert_eq!(selected(&both, 28, 120), Some(1));
        // 按一次「↓」：游標換到第 2 項（Codex 重畫那兩列）。
        let down = b"\x1b[7;1H\x1b[0m\x1b[K  1. Review hooks\x1b[8;1H\x1b[7m\x1b[1m\xe2\x80\xba 2. Trust all and continue\x1b[0m";
        assert_eq!(selected(&[&both[..], down].concat(), 28, 120), Some(2));
        // 信任之後回到主畫面：不再是選擇畫面。
        let main_again = b"\x1b[1;1H\x1b[J\x1b[2;3HOpenAI Codex (v0.166.0)\x1b[25;1H\xe2\x80\xba Ask Codex to do anything\x1b[28;3H? for shortcuts";
        assert_eq!(prompt(&[&both[..], main_again].concat(), 28, 120), None);
        assert_eq!(prompt(CODEX_MAIN, 28, 120), None);
    }

    /// Codex 有新版時一開就問要不要更新（0.166 → 0.167，tmux 裡實際錄下來的，100×30）：游標預設停在「Update
    /// now」，回車就執行 npm install -g。認成要你選的畫面：送出的訊息排隊，對話頁接手它的選單。
    const UPDATE_SCREEN: &[u8] = include_bytes!("testdata/update-prompt.bin");

    #[test]
    fn the_update_and_login_menus_are_choices() {
        assert_eq!(prompt(UPDATE_SCREEN, 30, 100), Some(Prompt::Choice));
        // 第一次用、還沒登入：選登入方式（游標是「>」，提示是「Press enter to continue」）。
        let login = b"\x1b[1;1H\x1b[J\x1b[2;3HWelcome to Codex, OpenAI's command-line coding agent\x1b[4;3HChoose how you want to use Codex.\x1b[6;1H> 1. Sign in with ChatGPT\x1b[7;3H2. Use an OpenAI API key\x1b[9;3HPress enter to continue";
        assert_eq!(prompt(login, 28, 100), Some(Prompt::Choice));
        // 主畫面（輸入框的「›」沒有編號）、斜杠命令的提示不是。
        assert_eq!(prompt(CODEX_MAIN, 28, 120), None);
        let commands = b"\x1b[1;1H\x1b[J\x1b[20;1H\xe2\x80\xba /approve  approve one retry of a recent auto-review denial\x1b[25;1H\xe2\x80\xba /appro\x1b[28;3H? for shortcuts";
        assert_eq!(prompt(commands, 28, 120), None);
    }

    /// Codex 0.166 在沒信任過的 git 資料夾裡啟動時畫的（tmux 裡實際錄下來的，100×28，帶 -c 啟動所以第二項是
    /// Quit），與按「↓」「↑」、回車信任之後的重畫。
    const TRUST_FOLDER_SCREEN: &[u8] = include_bytes!("testdata/trust-folder.bin");
    const TRUST_DOWN: &[u8] = include_bytes!("testdata/trust-folder-down.bin");
    const TRUST_UP: &[u8] = include_bytes!("testdata/trust-folder-up.bin");
    const TRUST_AFTER: &[u8] = include_bytes!("testdata/trust-folder-after.bin");

    #[test]
    fn the_folder_trust_screen_is_told_apart_and_its_cursor_read() {
        assert_eq!(prompt(TRUST_FOLDER_SCREEN, 28, 100), Some(Prompt::Trust));
        assert_eq!(selected(TRUST_FOLDER_SCREEN, 28, 100), Some(1));
        let down = [TRUST_FOLDER_SCREEN, TRUST_DOWN].concat();
        assert_eq!(prompt(&down, 28, 100), Some(Prompt::Trust));
        assert_eq!(selected(&down, 28, 100), Some(2));
        let up = [&down[..], TRUST_UP].concat();
        assert_eq!(selected(&up, 28, 100), Some(1));
        // 信任之後：0.166 接著介紹新模型（「Try new model」「Use existing model」），到終端選。
        let after = [&up[..], TRUST_AFTER].concat();
        assert_eq!(prompt(&after, 28, 100), Some(Prompt::Choice));
    }

    #[test]
    fn reconnecting_is_read_from_codex_tui_status_row_and_clears_on_recovery() {
        let to_lines = |rows: &[&str]| rows.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();

        // 1. 一般重連（含次數、詳情與底部輸入框）。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Checking src/main.rs",
                "",
                "• Reconnecting... 2/5 (12s • esc to interrupt)",
                "  └ stream disconnected before completion: connection reset",
                "",
                "› Ask Codex to do anything",
                "  ? for shortcuts",
            ])),
            Some(CliReconnecting {
                attempt: Some(2),
                max_attempts: Some(5),
            })
        );

        // 2. HTTP 429 改寫格式與 256 色閃爍空心圓點（◦）。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "◦ Server is busy, reconnecting 3/5 (1m 05s • esc to interrupt)",
                "› ",
            ])),
            Some(CliReconnecting {
                attempt: Some(3),
                max_attempts: Some(5),
            })
        );

        // 3. 降動態模式（無前綴符號）與無限等待網路重連（無次數）。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "Reconnecting... waiting for network (2m 10s • esc to interrupt)",
                "› Ask Codex to do anything",
            ])),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );

        // 4. App-server 斷線重連（無中斷提示，只有 elapsed）。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Reconnecting to server… (3s)",
                "ctrl+c quit",
            ])),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );

        // 5. 窄終端截斷狀態列：截在計時括號內或連括號一起截成 `…` 都可辨識。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&["• Reconnecting... 4/5 (12s • esc…", "› "])),
            Some(CliReconnecting {
                attempt: Some(4),
                max_attempts: Some(5),
            })
        );
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Reconnecting... waiting for networ…",
                "  └ connection refused",
                "› ",
            ])),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );

        // 6. 重連成功後狀態列恢復為 Working 或思考標題：就算歷史對話上方有舊文字，也立即清除不誤判。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Reconnecting... 2/5 (12s • esc to interrupt)",
                "已处理完上一次网络抖动",
                "• Working (15s • esc to interrupt)",
                "› Ask Codex to do anything",
            ])),
            None
        );

        // 7. 重連成功開始串流回覆時狀態列隱藏：輸入框內、助理訊息縮排續行或命令輸出含相同文字均不得誤判。
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "刚才看到 Reconnecting... 1/5 的日志，现在已经恢复正常。",
                "› Reconnecting... 1/5 (5s • esc to interrupt)",
                "  ? for shortcuts",
            ])),
            None
        );
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Ran cargo test",
                "  Reconnecting... 2/5 (12s • esc to interrupt)",
                "› Ask Codex to do anything",
            ])),
            None
        );
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "• Ran tail -n 5 server.log",
                "  └ output:",
                "    • Reconnecting... 3/5 (40s • esc to interrupt)",
                "› Ask Codex to do anything",
            ])),
            None
        );
        assert_eq!(
            reconnecting_from_lines(&to_lines(&[
                "  • Reconnecting... waiting for networ…",
                "› ",
            ])),
            None
        );
    }

    #[test]
    fn reconnecting_works_after_screen_replay_with_ansi_updates() {
        // 模擬 ratatui 透過 ANSI 跳脫序列重繪狀態列：先顯示 Reconnecting... 1/5，接著重繪回 Working。
        let frame1 = b"\x1b[1;1H\x1b[J\x1b[24;1H\x1b[2m\xe2\x80\xa2 Reconnecting... 1/5 (4s \xe2\x80\xa2 esc to interrupt)\x1b[0m\x1b[26;1H\xe2\x80\xba Ask Codex to do anything";
        assert_eq!(
            reconnecting_from_lines(&screen_lines(frame1, 28, 100)),
            Some(CliReconnecting {
                attempt: Some(1),
                max_attempts: Some(5),
            })
        );
        let frame2 = b"\x1b[24;1H\x1b[K\xe2\x80\xa2 Working (6s \xe2\x80\xa2 esc to interrupt)";
        let both = [frame1.as_slice(), frame2.as_slice()].concat();
        assert_eq!(reconnecting_from_lines(&screen_lines(&both, 28, 100)), None);
    }
}
