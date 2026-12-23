//! Tap-Code 啟動 CLI 時經參數加上的 hook（只對那一個會話，不寫進 CLI 的設定檔）：每一個做什麼、要哪一版
//! CLI，在「设置 → Agent → Tap-Code 的 hook」可以關掉哪幾個（關掉的記在設定表，見 `off_key`）。
//! `id` 跟會話記下的那一份（`sessions::Runtime::hooks`）是同一套。

use super::releases;
use serde::Serialize;
use std::cmp::Ordering;

/// 一個 hook。
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
pub struct Hook {
    pub id: &'static str,
    /// 在 CLI 設定裡的名稱（hook 事件，或 statusLine）。
    pub event: &'static str,
    /// 給頁面看的名稱、用途與關掉之後的結果（簡體中文）。
    pub title: &'static str,
    pub purpose: &'static str,
    pub without: &'static str,
    /// 從哪一版 CLI 開始加上（含）；None 是 Tap-Code 支援的版本都加。
    pub since: Option<&'static str>,
    /// 要 CLI 先信任的（Codex）：它記信任時用的事件名稱（`hooks.state` 的鍵裡的那一段）；不用信任是 None。
    #[serde(skip)]
    pub trust_key: Option<&'static str>,
}

/// 這個 CLI 會加上的 hook（寫在它的 harness/ 的 `Cli::hooks`；終端型的沒有）。
pub fn of(agent: &str) -> &'static [Hook] {
    crate::harness::cli::of(agent).map_or(&[], |cli| cli.hooks())
}

/// 關掉的 hook 在設定表中的鍵（值是 ID 的 JSON 陣列）。
pub fn off_key(agent: &str) -> String {
    format!("agent.{agent}.hooks.off")
}

/// 設定表裡存的那一份：讀不懂的當成都沒關，只留這個 CLI 認得的 ID。
pub fn parse_off(agent: &str, saved: Option<&str>) -> Vec<String> {
    let known = of(agent);
    saved
        .and_then(|text| serde_json::from_str::<Vec<String>>(text).ok())
        .unwrap_or_default()
        .into_iter()
        .filter(|id| known.iter().any(|hook| hook.id == id))
        .collect()
}

/// 這一版 CLI 能不能加上這個 hook；不知道版本時傳回 None。
pub fn supported(hook: &Hook, version: Option<&str>) -> Option<bool> {
    match hook.since {
        None => Some(true),
        Some(since) => version.map(|version| releases::compare(version, since) != Ordering::Less),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_cli_lists_its_own_hooks() {
        let ids = |agent| of(agent).iter().map(|hook| hook.id).collect::<Vec<_>>();
        assert_eq!(ids("claude"), ["approvals", "display", "statusline"]);
        // Windows 上的 Codex 另掛會話開始的 hook：靠它知道紀錄檔在哪裡（不列舉其他程序開啟的檔案）。
        if cfg!(windows) {
            assert_eq!(ids("codex"), ["approvals", "questions", "binding"]);
        } else {
            assert_eq!(ids("codex"), ["approvals", "questions"]);
        }
        assert!(of("shell").is_empty() && of("gemini").is_empty());
    }

    #[test]
    fn saved_choices_keep_only_known_hooks() {
        assert_eq!(
            parse_off("claude", Some(r#"["display","nope"]"#)),
            ["display"]
        );
        assert!(parse_off("claude", Some("{broken")).is_empty());
        assert!(parse_off("codex", None).is_empty());
        // Codex 沒有 display。
        assert!(parse_off("codex", Some(r#"["display"]"#)).is_empty());
    }

    #[test]
    fn versions_decide_whether_a_hook_is_added() {
        let (claude, codex) = (of("claude"), of("codex"));
        let display = &claude[1];
        assert_eq!(supported(display, Some("2.1.310")), Some(true));
        assert_eq!(supported(display, Some("2.1.152")), Some(true));
        assert_eq!(supported(display, Some("2.1.100")), Some(false));
        assert_eq!(supported(display, None), None);
        // Windows 上的審批 hook 用 exec 形式（`args`），要 2.1.139 起；版本不明時不掛。
        if cfg!(windows) {
            assert_eq!(supported(&claude[0], None), None);
            assert_eq!(supported(&claude[0], Some("2.1.138")), Some(false));
            assert_eq!(supported(&claude[0], Some("2.1.139")), Some(true));
        } else {
            assert_eq!(supported(&claude[0], None), Some(true));
        }
        assert_eq!(supported(&codex[0], Some("0.150.0")), Some(false));
        assert_eq!(supported(&codex[0], Some("0.166.0")), Some(true));
    }
}
