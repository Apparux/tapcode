//! Claude Code 啟動時怎麼對上對話：照使用者給的參數判斷對話 ID（`--resume <id>`、`--session-id <id>`），
//! 沒有也不會跳出選單時由 Tap-Code 給一個新的（加上 `--session-id`），之後逐字稿才能準確對應這個會話。

use crate::native::session_uuid;
use uuid::Uuid;

/// 這些是 Claude Code 的子命令而不是對話，不能附加 `--session-id`。
const SUBCOMMANDS: &[&str] = &[
    "config",
    "mcp",
    "plugin",
    "doctor",
    "update",
    "install",
    "setup-token",
    "migrate-installer",
];

/// 啟動 Claude Code 時能否確定對話 ID。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaunchBinding {
    /// 參數已指定（`--resume <uuid>`、`--session-id <uuid>`），原樣執行。
    Given(String),
    /// 啟動時無法確定（`--continue`、`--fork-session`、互動選單、列印模式、子命令）。
    Deferred,
    /// 由 Tap-Code 產生新 ID 並加上 `--session-id`。
    Assign,
}

/// 依使用者給的參數判斷 Claude Code 對話 ID，不改動使用者原本的參數。
pub fn launch_binding(args: &[String]) -> LaunchBinding {
    if args
        .first()
        .is_some_and(|first| SUBCOMMANDS.contains(&first.as_str()))
    {
        return LaunchBinding::Deferred;
    }
    let mut given = None;
    let mut resumed = None;
    let mut fork = false;
    let mut deferred = false;
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        if arg == "--" {
            break;
        }
        let (flag, inline) = match arg.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value)),
            _ => (arg, None),
        };
        let next = args.get(index + 1).map(String::as_str);
        match flag {
            "--session-id" => {
                let value = inline.or(next);
                if inline.is_none() && next.is_some() {
                    index += 1;
                }
                match value.and_then(session_uuid) {
                    Some(id) => given = Some(id),
                    None => deferred = true,
                }
            }
            "--resume" | "-r" => match inline.or(next).and_then(session_uuid) {
                Some(id) => {
                    if inline.is_none() {
                        index += 1;
                    }
                    resumed = Some(id);
                }
                // 沒有 ID 時會開啟選單或依關鍵字搜尋，啟動時無法確定。
                None => deferred = true,
            },
            "--fork-session" => fork = true,
            "--continue" | "-c" | "--print" | "-p" => deferred = true,
            _ => {}
        }
        index += 1;
    }
    if let Some(id) = given {
        return LaunchBinding::Given(id);
    }
    match resumed {
        Some(id) if !fork => LaunchBinding::Given(id),
        Some(_) => LaunchBinding::Deferred,
        None if fork || deferred => LaunchBinding::Deferred,
        None => LaunchBinding::Assign,
    }
}

/// 套用綁定決策：需要時加上 `--session-id <uuid>`，傳回實際執行的參數與綁定的 ID。
pub fn bind_launch(mut args: Vec<String>) -> (Vec<String>, Option<String>) {
    match launch_binding(&args) {
        LaunchBinding::Given(id) => (args, Some(id)),
        LaunchBinding::Deferred => (args, None),
        LaunchBinding::Assign => {
            let id = Uuid::new_v4().to_string();
            // 放在 `--` 之前，避免被當成提示詞內容。
            let at = args
                .iter()
                .position(|arg| arg == "--")
                .unwrap_or(args.len());
            args.splice(at..at, ["--session-id".to_string(), id.clone()]);
            (args, Some(id))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
    const OTHER: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    #[test]
    fn resume_and_session_id_bind_to_the_given_conversation() {
        for given in [
            args(&["--resume", ID]),
            args(&["-r", ID, "--model", "opus"]),
            args(&["--resume=0B5C4A8E-5D55-4C1D-9A39-2F1F0E3B7A11"]),
            args(&["--session-id", ID]),
            args(&["--resume", OTHER, "--fork-session", "--session-id", ID]),
            args(&["-p", "--resume", ID]),
        ] {
            assert_eq!(
                launch_binding(&given),
                LaunchBinding::Given(ID.into()),
                "{given:?}"
            );
            assert_eq!(bind_launch(given.clone()), (given, Some(ID.into())));
        }
    }

    #[test]
    fn ambiguous_launches_are_not_bound() {
        for given in [
            args(&["--continue"]),
            args(&["-c"]),
            args(&["--resume"]),
            args(&["-r", "bug fix"]),
            args(&["--resume", ID, "--fork-session"]),
            args(&["--fork-session", "-c"]),
            args(&["-p", "hello"]),
            args(&["--print"]),
            args(&["--session-id", "not-a-uuid"]),
            args(&["mcp", "list"]),
            args(&["doctor"]),
        ] {
            assert_eq!(launch_binding(&given), LaunchBinding::Deferred, "{given:?}");
            assert_eq!(bind_launch(given.clone()), (given, None));
        }
    }

    #[test]
    fn plain_launches_get_a_fresh_session_id() {
        assert_eq!(launch_binding(&[]), LaunchBinding::Assign);
        let (executed, id) = bind_launch(args(&["--model", "opus"]));
        let id = id.unwrap();
        assert!(session_uuid(&id).is_some());
        assert_eq!(executed, args(&["--model", "opus", "--session-id", &id]));
        // 提示詞放在 `--` 之後時，新參數必須插在它前面。
        let (executed, id) = bind_launch(args(&["--", "-p is literal"]));
        let id = id.unwrap();
        assert_eq!(
            executed,
            args(&["--session-id", &id, "--", "-p is literal"])
        );
    }
}
