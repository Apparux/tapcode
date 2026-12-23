//! Claude Code 啟動時的選擇畫面（程序登記出現之前）：信任這個資料夾（「Accessing workspace」）、專案裡的
//! MCP 伺服器、略過權限的警告……2.1.308 的信任畫面預設停在「No, exit」，回車就結束了。它用 Ink 畫，只看
//! PTY 最後的輸出（共用的部分見 `crate::startup`）。

use crate::startup::{visible, Prompt};

/// 選擇畫面底下那一行（Ink 的選單）。
const FOOTER: &str = "enter to confirm";
/// 信任畫面的選項。
const TRUST: &str = "Yes, I trust this folder";
const EXIT: &str = "No, exit";

/// 輸出裡有沒有啟動時的選擇畫面（呼叫的人只在 CLI 還沒有程序登記時問：那之前畫面上只有 CLI 自己
/// 的啟動畫面，不會是模型寫的字）。最後一個選擇畫面前面寫著信任這個資料夾就是 `Trust`。
pub fn prompt(data: &[u8]) -> Option<Prompt> {
    let text = visible(data);
    // ASCII 大小寫轉換保留位元組位置；信任選項仍須在最後一屏的原文中精確匹配。
    let folded = text.to_ascii_lowercase();
    let mut footers = folded.rmatch_indices(FOOTER);
    let (end, _) = footers.next()?;
    let start = footers.next().map_or(0, |(at, footer)| at + footer.len());
    let screen = &text[start..end];
    Some(
        if screen.contains(TRUST) || screen.contains("Accessing workspace") {
            Prompt::Trust
        } else {
            Prompt::Choice
        },
    )
}

/// 信任畫面上游標（❯）最後停在哪一項：「Yes, I trust this folder」是 true、「No, exit」是 false，
/// 看不出來是 None。按回車前用它確認選的是你點的那一項。
pub fn trust_selected(data: &[u8]) -> Option<bool> {
    let text = visible(data);
    let at = text.rfind('❯')?;
    let rest = text[at + '❯'.len_utf8()..].trim_start();
    if rest.starts_with(TRUST) {
        Some(true)
    } else if rest.starts_with(EXIT) {
        Some(false)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Claude Code 2.1.308 在沒信任過的資料夾裡啟動時畫的（實際錄下來的，段落與分隔線省略）。
    const DIALOG: &[u8] = b"\x1b[?2004h\x1b[?1004h\r\r\n\x1b[2G\x1b[38;5;220m\x1b[1mAccessing\x1b[12Gworkspace:\x1b[22m\x1b[39m\r\r\n\r\r\n\x1b[2G\x1b[1m/work/app\x1b[22m\r\r\n\r\r\n\x1b[2GClaude\x1b[9GCode'll\x1b[17Gbe\x1b[20Gable\x1b[25Gto\x1b[28Gread,\x1b[34Gedit,\x1b[40Gand\x1b[44Gexecute\x1b[52Gfiles\x1b[58Ghere.\r\r\n\r\r\n\x1b[2G\x1b[38;5;153m\xe2\x9d\xaf\x1b[4GNo,\x1b[8Gexit\x1b[39m\r\r\n\x1b[4GYes,\x1b[9GI\x1b[11Gtrust\x1b[17Gthis\x1b[22Gfolder\r\r\n\r\r\n\x1b[2G\x1b[38;5;246mEnter\x1b[8Gto\x1b[11Gconfirm\x1b[19G\xc2\xb7\x1b[21GEsc\x1b[25Gto\x1b[28Gcancel\x1b[39m\r\r\n\x1b[1C\x1b[4A\x1b[>0q\x1b]7501;?\x07";
    /// 按一次「↓」之後重畫的那兩行（實際錄下來的）。
    const DOWN: &[u8] = b"\x1b[1D\x1b[4B\r\x1b[1C\x1b[4A \x1b[4GNo, exit\r\x1b[1C\x1b[1B\x1b[38;5;153m\xe2\x9d\xaf\x1b[4GYes, I trust this folder\x1b[39m\r\r\n\r\n\r\n\x1b[1C\x1b[3A";
    /// 再按一次「↑」。
    const UP: &[u8] = b"\x1b[1D\x1b[3B\r\x1b[1C\x1b[4A\x1b[38;5;153m\xe2\x9d\xaf\x1b[4GNo, exit\r\x1b[1C\x1b[1B\x1b[39m \x1b[4GYes, I trust this folder\r\r\n\r\n\r\n\x1b[1C\x1b[4A";

    #[test]
    fn the_terminal_output_reads_as_words() {
        let text = visible(DIALOG);
        assert!(text.starts_with("Accessing workspace: /work/app Claude Code'll be able"));
        assert!(
            text.ends_with("❯ No, exit Yes, I trust this folder Enter to confirm · Esc to cancel")
        );
    }

    #[test]
    fn the_trust_dialog_is_told_apart_from_other_choices() {
        assert_eq!(prompt(DIALOG), Some(Prompt::Trust));
        // 移動游標的重畫不帶底下那一行：還是同一個畫面。
        assert_eq!(prompt(&[DIALOG, DOWN].concat()), Some(Prompt::Trust));
        let mcp = b"\x1b[2GNew MCP server found in .mcp.json: tools\r\n\x1b[2G\xe2\x9d\xaf 1. Use this MCP server\r\n   2. Continue without using this MCP server\r\n\r\n Enter to confirm \xc2\xb7 Esc to reject\r\n";
        assert_eq!(prompt(mcp), Some(Prompt::Choice));
        // 信任過之後又出現別的選擇：看最後那一個。
        assert_eq!(prompt(&[DIALOG, &mcp[..]].concat()), Some(Prompt::Choice));
        assert_eq!(prompt(b"\x1b[2GWelcome to Claude Code\r\n> \r\n"), None);
    }

    #[test]
    fn lowercase_footer_tracks_only_the_last_startup_choice() {
        let lower = String::from_utf8(DIALOG.to_vec())
            .unwrap()
            .replace("/work/app", "/work/專案·測試")
            .replace("Enter", "enter")
            .replace("Esc", "esc");
        let intro = b"Choose a theme\r\nEnter to confirm \r\nSecurity notes\r\nenter to confirm";
        let dialog = [&intro[..], lower.as_bytes()].concat();
        assert_eq!(prompt(&dialog), Some(Prompt::Trust));
        let mut screen = dialog.clone();
        for (redraw, selected) in [(DOWN, true), (UP, false)] {
            screen.extend_from_slice(redraw);
            assert_eq!(prompt(&screen), Some(Prompt::Trust));
            assert_eq!(trust_selected(&screen), Some(selected));
        }
        let mcp = b"New MCP server: trust this tool?\r\nEnter to confirm";
        assert_eq!(prompt(&[&dialog[..], mcp].concat()), Some(Prompt::Choice));
        assert_eq!(prompt(b"Yes, I trust this folder"), None);
        assert_eq!(
            trust_selected(
                "Accessing workspace\n❯ Another option\nenter to confirm · esc to cancel"
                    .as_bytes()
            ),
            None
        );
    }

    #[test]
    fn the_cursor_is_read_from_the_latest_redraw() {
        assert_eq!(trust_selected(DIALOG), Some(false));
        assert_eq!(trust_selected(DOWN), Some(true));
        assert_eq!(trust_selected(&[DIALOG, DOWN].concat()), Some(true));
        assert_eq!(trust_selected(&[DIALOG, DOWN, UP].concat()), Some(false));
        assert_eq!(trust_selected(b"no cursor here"), None);
    }
}
