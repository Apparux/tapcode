//! 官方 1.5.17 / 1.5.18 首次啟動的配色、資料使用條款與資料夾信任；資料夾信任可在對話頁一鍵確認，配色與條款交給終端。
use crate::startup::{Prompt, Screen};
use std::cmp::Ordering;

const TRUST_QUESTION: &str = "Do you trust the contents of this project?";
const TRUST_YES: &str = "Yes, I trust this folder";
const TRUST_NO: &str = "No, exit";

fn screen_lines(output: &[u8], rows: usize, cols: usize) -> Vec<String> {
    let mut screen = Screen::new(rows, cols);
    screen.feed(output);
    screen.lines()
}

fn is_session_box_rule(line: &str) -> bool {
    let trimmed = line.trim_end();
    !trimmed.is_empty()
        && !trimmed.starts_with(char::is_whitespace)
        && trimmed.chars().count() >= 36
        && trimmed.chars().all(|ch| matches!(ch, '─' | '━' | '═'))
}

/// 1.6.4 確認信任資料夾後不會清屏，直接於下方印出歡迎橫幅與第 0 欄 Unicode 盒線進入主會話；
/// 一旦下方出現主會話長盒線，上方的啟動引導與信任文字即屬歷史捲動內容。
fn active_startup_lines(lines: &[String]) -> &[String] {
    match lines.iter().rposition(|line| is_session_box_rule(line)) {
        Some(idx) => &lines[idx + 1..],
        None => lines,
    }
}

pub fn prompt(output: &[u8], rows: usize, cols: usize) -> Option<Prompt> {
    let all_lines = screen_lines(output, rows, cols);
    let lines = active_startup_lines(&all_lines);
    let has = |needle: &str| lines.iter().any(|line| line.contains(needle));
    let cursor = lines.iter().any(|line| line.trim_start().starts_with('>'));
    let keys = has("↑/↓ Navigate") && has("enter");
    if !(cursor && keys) {
        return None;
    }
    if has(TRUST_QUESTION) && has(TRUST_YES) {
        return Some(Prompt::Trust);
    }
    let choice = (has("Choose your color scheme:") && has("[Next]"))
        || (has("Terms of Service & Data Use") && has("[Done]"));
    choice.then_some(Prompt::Choice)
}

/// 資料夾信任畫面上游標（`>`）位置：停在「Yes, I trust this folder」傳回 `Equal`，停在「No, exit」傳回 `Greater`（需按上鍵）。
pub fn trust_cursor(output: &[u8], rows: usize, cols: usize) -> Option<Ordering> {
    let all_lines = screen_lines(output, rows, cols);
    let lines = active_startup_lines(&all_lines);
    if !lines.iter().any(|line| line.contains(TRUST_QUESTION)) {
        return None;
    }
    for line in lines {
        let trimmed = line.trim_start();
        let Some(rest) = trimmed.strip_prefix('>') else {
            continue;
        };
        let label = rest.trim_start();
        if label.starts_with(TRUST_YES) {
            return Some(Ordering::Equal);
        }
        if label.starts_with(TRUST_NO) {
            return Some(Ordering::Greater);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn official_first_run_choices_separate_folder_trust_from_onboarding() {
        let trust = include_bytes!("testdata/trust-folder.bin");
        assert_eq!(prompt(trust, 40, 120), Some(Prompt::Trust));
        assert_eq!(trust_cursor(trust, 40, 120), Some(Ordering::Equal));
        // 游標移至 No, exit 時須提示往上移一格。
        let moved = b"Do you trust the contents of this project?\r\n  Yes, I trust this folder\r\n> No, exit\r\n  \xe2\x86\x91/\xe2\x86\x93 Navigate \xc2\xb7 enter Confirm\r\n";
        assert_eq!(prompt(moved, 40, 120), Some(Prompt::Trust));
        assert_eq!(trust_cursor(moved, 40, 120), Some(Ordering::Greater));
        for output in [
            include_bytes!("testdata/onboarding-theme.bin").as_slice(),
            include_bytes!("testdata/onboarding-terms.bin").as_slice(),
        ] {
            assert_eq!(prompt(output, 40, 120), Some(Prompt::Choice));
            assert_eq!(trust_cursor(output, 40, 120), None);
        }
        assert_eq!(
            prompt(b"Antigravity CLI\r\n> Write a prompt", 40, 120),
            None
        );
        assert_eq!(
            prompt(b"Choose your color scheme:\r\n[Next]", 40, 120),
            None
        );
    }
}
