//! 用量統計：全部使用暫存目錄中的合成紀錄，不讀取任何真實的 CLI 資料。

use serde_json::{json, Value};
use std::{
    fs::{self, File, OpenOptions},
    io::{Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, UNIX_EPOCH},
};
use tap_code_server::{
    harness::Harnesses,
    native::Native,
    sessions::Manager,
    storage::{SessionInfo, Store},
    transcript::parse_timestamp,
    usage::{
        report_in, session_report, spend_since, Amount, Report, SessionReport, Shared, Tokens, Zone,
    },
};

const SESSION: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
const OTHER: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";
const THREAD: &str = "019a0000-1111-7222-8333-444455556666";
const CHILD: &str = "019a0000-aaaa-7bbb-8ccc-ddddeeeeffff";
const LONE: &str = "019a0000-2222-7333-8444-555566667777";
/// 東八區。
const ZONE: Zone = Zone::Fixed(8 * 3600);

fn now() -> u64 {
    at("2026-10-15T10:00:00.000Z")
}

fn at(text: &str) -> u64 {
    parse_timestamp(text).unwrap()
}

struct Dirs {
    _root: tempfile::TempDir,
    claude: PathBuf,
    codex: PathBuf,
}

fn dirs() -> Dirs {
    let root = tempfile::tempdir().unwrap();
    let claude = root.path().join("claude");
    let codex = root.path().join("codex");
    fs::create_dir_all(claude.join("projects")).unwrap();
    fs::create_dir_all(&codex).unwrap();
    Dirs {
        _root: root,
        claude,
        codex,
    }
}

impl Dirs {
    fn claude_file(&self, project: &str, session: &str) -> PathBuf {
        self.claude
            .join("projects")
            .join(project)
            .join(format!("{session}.jsonl"))
    }

    fn harnesses(&self) -> Harnesses {
        Harnesses::new(&self.claude, &self.codex)
    }

    fn report(&self, days: u32, cache: &Shared) -> Report {
        report_in(ZONE, &self.harnesses(), days, now(), cache)
    }

    fn subagent_file(&self, project: &str, session: &str, name: &str) -> PathBuf {
        self.claude
            .join("projects")
            .join(project)
            .join(session)
            .join("subagents")
            .join(name)
    }

    fn session(&self, wanted: &[(&'static str, &str)], cache: &Shared) -> SessionReport {
        let wanted = wanted
            .iter()
            .map(|(agent, id)| (*agent, id.to_string()))
            .collect::<Vec<_>>();
        session_report(ZONE, &self.harnesses(), &wanted, now(), cache)
    }
}

fn write(path: &Path, lines: &[String]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut text = lines.join("\n");
    text.push('\n');
    fs::write(path, text).unwrap();
}

fn append(path: &Path, text: &str) {
    OpenOptions::new()
        .append(true)
        .open(path)
        .unwrap()
        .write_all(text.as_bytes())
        .unwrap();
}

/// Claude Code 回覆行：鍵的順序與實際檔案相同（message 在頂層 type 之前）。
#[allow(clippy::too_many_arguments)]
fn reply(
    id: &str,
    model: &str,
    time: &str,
    input: u64,
    output: u64,
    read: u64,
    write: u64,
) -> String {
    format!(
        r#"{{"parentUuid":"p","isSidechain":false,"message":{{"model":"{model}","id":"{id}","type":"message","role":"assistant","content":[{{"type":"text","text":"好的"}}],"stop_reason":null,"usage":{{"input_tokens":{input},"cache_creation_input_tokens":{write},"cache_read_input_tokens":{read},"output_tokens":{output},"service_tier":"standard","speed":"standard"}}}},"requestId":"req_{id}","type":"assistant","uuid":"u-{id}","timestamp":"{time}","cwd":"/work/app","sessionId":"{SESSION}"}}"#
    )
}

/// 使用者行：工具結果裡夾帶真正的 usage 結構（子代理的統計），不能算進用量。
fn tool_result(time: &str) -> String {
    format!(
        r#"{{"parentUuid":"p","isSidechain":false,"promptId":"q","type":"user","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"t1","content":"{{\"usage\":{{\"input_tokens\":999}}}}"}}]}},"uuid":"r1","timestamp":"{time}","toolUseResult":{{"totalTokens":5000,"usage":{{"input_tokens":4000,"output_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}},"cwd":"/work/app","sessionId":"{SESSION}"}}"#
    )
}

fn title(text: &str) -> String {
    format!(r#"{{"type":"ai-title","aiTitle":"{text}","sessionId":"{SESSION}"}}"#)
}

fn tokens(input: u64, output: u64, cache_read: u64, cache_write: u64) -> Tokens {
    Tokens {
        input,
        output,
        cache_read,
        cache_write,
    }
}

fn day<'a>(report: &'a Report, date: &str, agent: &str) -> Option<&'a tap_code_server::usage::Day> {
    report
        .days
        .iter()
        .find(|day| day.date == date && day.agent == agent)
}

fn close(value: Option<f64>, expected: f64) -> bool {
    value.is_some_and(|value| (value - expected).abs() < 1e-6)
}

#[test]
fn claude_counts_each_message_once_and_prices_it() {
    let dirs = dirs();
    let main = dirs.claude_file("-work-app", SESSION);
    write(
        &main,
        &[
            r#"{"type":"permission-mode","permissionMode":"default","sessionId":"x"}"#.into(),
            tool_result("2026-10-15T01:00:00.000Z"),
            // 串流回覆：同一訊息 ID 寫三行，輸出逐行增加，只算最後一行。
            reply(
                "msg_1",
                "claude-opus-5-5",
                "2026-10-15T01:00:01.000Z",
                10,
                1,
                1000,
                200,
            ),
            reply(
                "msg_1",
                "claude-opus-5-5",
                "2026-10-15T01:00:02.000Z",
                10,
                40,
                1000,
                200,
            ),
            reply(
                "msg_1",
                "claude-opus-5-5",
                "2026-10-15T01:00:03.000Z",
                10,
                120,
                1000,
                200,
            ),
            // CLI 自己合成的訊息不是 API 呼叫。
            reply(
                "msg_s",
                "<synthetic>",
                "2026-10-15T01:00:04.000Z",
                0,
                9,
                0,
                0,
            ),
            reply(
                "msg_2",
                "claude-sonnet-5-5",
                "2026-10-15T01:05:00.000Z",
                5,
                30,
                2000,
                0,
            ),
            title("修复登录"),
            title("修复登录问题"),
        ],
    );
    // 子代理的逐字稿在會話目錄下，算進同一個會話。
    let agent = dirs
        .claude
        .join("projects/-work-app")
        .join(SESSION)
        .join("subagents/agent-a1.jsonl");
    write(
        &agent,
        &[reply(
            "msg_3",
            "claude-opus-5-5",
            "2026-10-15T01:02:00.000Z",
            7,
            70,
            300,
            0,
        )
        .replace(r#""isSidechain":false"#, r#""isSidechain":true"#)],
    );
    let cache = Shared::default();
    let report = dirs.report(30, &cache);

    let models = report
        .by_model
        .iter()
        .map(|model| {
            (
                model.agent,
                model.model.as_str(),
                model.tokens,
                model.messages,
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        models,
        vec![
            ("claude", "claude-sonnet-5-5", tokens(5, 30, 2000, 0), 1),
            ("claude", "claude-opus-5-5", tokens(17, 190, 1300, 200), 2),
        ]
    );
    assert_eq!(report.sessions.len(), 1);
    let session = &report.sessions[0];
    assert_eq!(session.session_id, SESSION);
    assert_eq!(session.cwd, "/work/app");
    assert_eq!(session.title.as_deref(), Some("修复登录问题"));
    assert_eq!(session.amount.tokens, tokens(22, 220, 3300, 200));
    // 依 API 標價：Opus 5.5 兩則 0.00364 + 0.001488，Sonnet 5.5 一則 0.00051。
    assert!(close(session.amount.cost_usd, 0.005638));
    assert_eq!(session.updated_at, at("2026-10-15T01:05:00.000Z"));
    assert_eq!(report.by_project.len(), 1);
    assert_eq!(report.by_project[0].cwd, "/work/app");
    assert_eq!(report.by_project[0].sessions, 1);
    assert!(close(report.by_project[0].amount.cost_usd, 0.005638));
    assert_eq!(report.totals.today.tokens, tokens(22, 220, 3300, 200));
    assert!(close(report.totals.today.cost_usd, 0.005638));
    let opus = report
        .by_model
        .iter()
        .find(|model| model.model == "claude-opus-5-5")
        .unwrap();
    assert!(close(opus.cost_usd, 0.005128));
    assert!(!report.cost_partial);
    assert_eq!(report.from, "2026-09-16");
    assert_eq!(report.to, "2026-10-15");
}

#[test]
fn appended_bytes_are_parsed_incrementally() {
    let dirs = dirs();
    let path = dirs.claude_file("-work-app", SESSION);
    // 夠長的開頭，讓之後的改動落在檔首指紋之外。
    let mut lines = (0..12)
        .map(|index| title(&format!("标题 {index:02} ").repeat(4)))
        .collect::<Vec<_>>();
    lines.push(reply(
        "msg_0",
        "claude-test",
        "2026-10-15T01:00:00.000Z",
        10,
        40,
        100,
        0,
    ));
    lines.push(reply(
        "msg_1",
        "claude-test",
        "2026-10-15T01:00:01.000Z",
        1,
        5,
        0,
        0,
    ));
    write(&path, &lines);
    let cache = Shared::default();
    assert_eq!(
        dirs.report(30, &cache).totals.today.tokens,
        tokens(11, 45, 100, 0)
    );

    // 改動已解析過的內容（長度不變）：增量解析不重讀這段，所以看不到這個改動。
    let original = fs::read_to_string(&path).unwrap();
    let edited = original.replacen(r#""output_tokens":40"#, r#""output_tokens":90"#, 1);
    assert_eq!(edited.len(), original.len());
    fs::write(&path, &edited).unwrap();
    // 同一訊息的最後一行、一則新訊息，再加一行還沒寫完的。
    let partial = reply(
        "msg_3",
        "claude-test",
        "2026-10-15T01:02:00.000Z",
        1,
        7,
        0,
        0,
    );
    append(
        &path,
        &format!(
            "{}\n{}\n{}",
            reply(
                "msg_1",
                "claude-test",
                "2026-10-15T01:00:05.000Z",
                1,
                50,
                0,
                0
            ),
            reply(
                "msg_2",
                "claude-test",
                "2026-10-15T01:01:00.000Z",
                3,
                30,
                50,
                5
            ),
            &partial[..60],
        ),
    );
    let report = dirs.report(30, &cache);
    assert_eq!(report.totals.today.tokens, tokens(14, 120, 150, 5));
    assert_eq!(report.by_model[0].messages, 3);

    // 那一行寫完之後才計入。
    append(&path, &format!("{}\n", &partial[60..]));
    let report = dirs.report(30, &cache);
    assert_eq!(report.totals.today.tokens, tokens(15, 127, 150, 5));
    assert_eq!(report.by_model[0].messages, 4);

    // 新的快取從頭解析，才看得到先前的改動。
    let fresh = Shared::default();
    assert_eq!(
        dirs.report(30, &fresh).totals.today.tokens,
        tokens(15, 177, 150, 5)
    );

    // 整個檔案被改寫（而不是追加）時從頭重新解析，舊紀錄不再計入。
    let mut lines =
        vec![r#"{"type":"permission-mode","permissionMode":"plan","sessionId":"y"}"#.to_string()];
    lines.extend((0..20).map(|index| {
        reply(
            &format!("msg_n{index}"),
            "claude-new",
            "2026-10-15T02:00:00.000Z",
            1,
            2,
            0,
            0,
        )
    }));
    write(&path, &lines);
    let report = dirs.report(30, &cache);
    assert_eq!(report.totals.today.tokens, tokens(20, 40, 0, 0));
    assert_eq!(report.by_model.len(), 1);
    assert_eq!(report.by_model[0].model, "claude-new");
}

#[test]
fn days_follow_the_zone_and_totals_use_fixed_windows() {
    let dirs = dirs();
    let path = dirs.claude_file("-work-app", SESSION);
    write(
        &path,
        &[
            // 東八區的 10-15 01:30，UTC 還是前一天。
            reply("a", "m", "2026-10-14T17:30:00.000Z", 1, 10, 0, 0),
            // 東八區的 10-14 23:59:59。
            reply("b", "m", "2026-10-14T15:59:59.000Z", 1, 20, 0, 0),
            reply("c", "m", "2026-10-10T03:00:00.000Z", 1, 40, 0, 0),
            reply("d", "m", "2026-09-20T03:00:00.000Z", 1, 80, 0, 0),
            reply("e", "m", "2026-09-10T03:00:00.000Z", 1, 160, 0, 0),
        ],
    );
    let cache = Shared::default();
    let report = dirs.report(7, &cache);
    let days = report
        .days
        .iter()
        .map(|day| (day.date.as_str(), day.amount.tokens.output))
        .collect::<Vec<_>>();
    assert_eq!(
        days,
        vec![("2026-10-10", 40), ("2026-10-14", 20), ("2026-10-15", 10)]
    );
    assert_eq!(
        (report.from.as_str(), report.to.as_str()),
        ("2026-10-09", "2026-10-15")
    );
    assert_eq!(report.totals.today.tokens.output, 10);
    assert_eq!(report.totals.week.tokens.output, 70);
    // 近 30 天不受 `days` 影響；35 天前的不算。
    assert_eq!(report.totals.month.tokens.output, 150);
    assert_eq!(report.by_model[0].tokens.output, 70);

    // 換成西七區：同樣的紀錄落在不同的日期，且共用快取不重新讀檔。
    let parsed_before = cache.parsed_bytes();
    let west = report_in(Zone::Fixed(-7 * 3600), &dirs.harnesses(), 7, now(), &cache);
    assert_eq!(cache.parsed_bytes(), parsed_before);
    let days = west
        .days
        .iter()
        .map(|day| (day.date.as_str(), day.amount.tokens.output))
        .collect::<Vec<_>>();
    assert_eq!(days, vec![("2026-10-09", 40), ("2026-10-14", 30)]);
    assert_eq!(west.totals.today.tokens.output, 0);
}

#[test]
fn claude_costs_are_priced_per_message_and_day() {
    let dirs = dirs();
    write(
        &dirs.claude_file("-work-app", SESSION),
        &[
            reply(
                "a",
                "claude-sonnet-5-5",
                "2026-10-13T03:00:00.000Z",
                1,
                100,
                0,
                0,
            ),
            reply(
                "b",
                "claude-sonnet-5-5",
                "2026-10-15T03:00:00.000Z",
                1,
                300,
                0,
                0,
            ),
        ],
    );
    // 價格表沒有收錄的模型：不計費用，並標示費用不完整。
    write(
        &dirs.claude_file("-work-old", OTHER),
        &[reply(
            "c",
            "mystery-model",
            "2026-10-15T04:00:00.000Z",
            1,
            50,
            0,
            0,
        )
        .replace("/work/app", "/work/old")],
    );
    let cache = Shared::default();
    let report = dirs.report(30, &cache);
    assert!(close(
        day(&report, "2026-10-13", "claude")
            .unwrap()
            .amount
            .cost_usd,
        0.001002
    ));
    assert!(close(
        day(&report, "2026-10-15", "claude")
            .unwrap()
            .amount
            .cost_usd,
        0.003002
    ));
    assert!(close(report.totals.today.cost_usd, 0.003002));
    assert!(close(report.totals.week.cost_usd, 0.004004));
    assert!(close(report.totals.month.cost_usd, 0.004004));
    assert!(report.cost_partial);
    let old = report
        .sessions
        .iter()
        .find(|session| session.session_id == OTHER)
        .unwrap();
    assert_eq!(old.cwd, "/work/old");
    assert_eq!(old.amount.cost_usd, None);
    let project = report
        .by_project
        .iter()
        .find(|project| project.cwd == "/work/app")
        .unwrap();
    assert!(close(project.amount.cost_usd, 0.004004));

    // 只看今天：範圍外那天的費用不算進範圍內的項目。
    let today = dirs.report(1, &cache);
    let session = today
        .sessions
        .iter()
        .find(|session| session.session_id == SESSION)
        .unwrap();
    assert!(close(session.amount.cost_usd, 0.003002));
    assert_eq!(session.amount.tokens.output, 300);
}

fn codex_line(time: &str, ordinal: u32, kind: &str, payload: &str) -> String {
    format!(r#"{{"timestamp":"{time}","ordinal":{ordinal},"type":"{kind}","payload":{payload}}}"#)
}

fn usage(input: u64, cached: u64, written: u64, output: u64) -> String {
    format!(
        r#"{{"input_tokens":{input},"cached_input_tokens":{cached},"cache_write_input_tokens":{written},"output_tokens":{output},"reasoning_output_tokens":{},"total_tokens":{}}}"#,
        output / 2,
        input + output
    )
}

fn token_count(time: &str, ordinal: u32, total: &str, last: &str) -> String {
    codex_line(
        time,
        ordinal,
        "event_msg",
        &format!(
            r#"{{"type":"token_count","info":{{"total_token_usage":{total},"last_token_usage":{last},"model_context_window":272000}},"rate_limits":{{"primary":{{"used_percent":12.0}}}}}}"#
        ),
    )
}

#[test]
fn codex_sums_each_turn_and_skips_repeated_events() {
    let dirs = dirs();
    let t = "2026-10-15T02:00:00.000Z";
    let main = dirs
        .codex
        .join("sessions/2026/10/15")
        .join(format!("rollout-2026-10-15T10-00-00-{THREAD}.jsonl"));
    write(
        &main,
        &[
            codex_line(
                t,
                0,
                "session_meta",
                &format!(
                    r#"{{"id":"{THREAD}","timestamp":"{t}","cwd":"/work/codex","originator":"codex_cli_rs","base_instructions":{{"text":"{}"}},"source":"cli","parent_thread_id":null}}"#,
                    "说明".repeat(400)
                ),
            ),
            codex_line(
                t,
                1,
                "turn_context",
                r#"{"cwd":"/work/codex","approval_policy":"on-request","model":"gpt-test","effort":"high"}"#,
            ),
            codex_line(
                t,
                2,
                "response_item",
                r#"{"type":"function_call_output","output":"{\"type\":\"token_count\",\"info\":{}}"}"#,
            ),
            token_count(
                "2026-10-15T02:00:01.000Z",
                3,
                &usage(1000, 800, 0, 50),
                &usage(1000, 800, 0, 50),
            ),
            // 只更新額度的重送事件：累計不變。
            token_count(
                "2026-10-15T02:00:02.000Z",
                4,
                &usage(1000, 800, 0, 50),
                &usage(1000, 800, 0, 50),
            ),
            codex_line(
                t,
                5,
                "event_msg",
                r#"{"type":"token_count","info":null,"rate_limits":null}"#,
            ),
            codex_line(
                t,
                6,
                "turn_context",
                r#"{"cwd":"/work/codex","model":"gpt-other"}"#,
            ),
            token_count(
                "2026-10-15T02:10:00.000Z",
                7,
                &usage(1500, 900, 50, 80),
                &usage(500, 100, 50, 30),
            ),
            codex_line(
                t,
                8,
                "event_msg",
                r#"{"type":"agent_message","message":"完成"}"#,
            ),
        ],
    );
    // 子代理另開一個檔案（這裡是已封存的），併入父對話。
    write(
        &dirs
            .codex
            .join("archived_sessions")
            .join(format!("rollout-2026-10-15T10-05-00-{CHILD}.jsonl")),
        &[
            codex_line(
                t,
                0,
                "session_meta",
                &format!(
                    r#"{{"id":"{CHILD}","cwd":"/work/codex/sub","source":{{"subagent":"review"}},"parent_thread_id":"{THREAD}"}}"#
                ),
            ),
            codex_line(t, 1, "turn_context", r#"{"model":"gpt-test"}"#),
            token_count(
                "2026-10-15T02:05:00.000Z",
                2,
                &usage(100, 0, 0, 10),
                &usage(100, 0, 0, 10),
            ),
        ],
    );
    write(
        &dirs.codex.join("session_index.jsonl"),
        &[
            format!(r#"{{"id":"{THREAD}","thread_name":"旧名字","updated_at":"{t}"}}"#),
            format!(r#"{{"id":"{THREAD}","thread_name":"整理 Codex 用量","updated_at":"{t}"}}"#),
        ],
    );
    let cache = Shared::default();
    let report = dirs.report(30, &cache);
    let models = report
        .by_model
        .iter()
        .map(|model| {
            (
                model.agent,
                model.model.as_str(),
                model.tokens,
                model.messages,
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        models,
        vec![
            ("codex", "gpt-test", tokens(300, 60, 800, 0), 2),
            ("codex", "gpt-other", tokens(350, 30, 100, 50), 1),
        ]
    );
    assert_eq!(report.sessions.len(), 1);
    let session = &report.sessions[0];
    assert_eq!(session.agent, "codex");
    assert_eq!(session.session_id, THREAD);
    assert_eq!(session.cwd, "/work/codex");
    assert_eq!(session.title.as_deref(), Some("整理 Codex 用量"));
    assert_eq!(session.amount.tokens, tokens(650, 90, 900, 50));
    assert_eq!(session.amount.cost_usd, None);
    assert_eq!(report.totals.today.cost_usd, None);
    // 合成的模型名稱不在價格表裡。
    assert!(report.cost_partial);
    let codex_day = day(&report, "2026-10-15", "codex").unwrap();
    assert_eq!(codex_day.amount.tokens, tokens(650, 90, 900, 50));
    assert_eq!(codex_day.amount.cost_usd, None);
}

#[test]
fn files_untouched_before_the_range_are_not_read() {
    let dirs = dirs();
    let path = dirs.claude_file("-work-app", SESSION);
    write(
        &path,
        &[reply("old", "m", "2026-08-16T03:00:00.000Z", 1, 5, 0, 0)],
    );
    let sixty_days_ago = UNIX_EPOCH + Duration::from_millis(at("2026-08-16T04:00:00.000Z"));
    File::options()
        .write(true)
        .open(&path)
        .unwrap()
        .set_modified(sixty_days_ago)
        .unwrap();
    let cache = Shared::default();
    let recent = dirs.report(30, &cache);
    assert_eq!(recent.totals.month.tokens, Tokens::default());
    assert!(recent.days.is_empty());
    let longer = dirs.report(90, &cache);
    assert_eq!(longer.days.len(), 1);
    assert_eq!(longer.days[0].date, "2026-08-16");
    assert_eq!(longer.totals.month.tokens, Tokens::default());
}

#[test]
fn json_uses_camel_case_and_omits_unknown_cost() {
    let dirs = dirs();
    write(
        &dirs.claude_file("-work-app", SESSION),
        &[reply(
            "a",
            "claude-sonnet-5-5",
            "2026-10-15T03:00:00.000Z",
            1,
            2,
            3,
            4,
        )],
    );
    let codex = dirs
        .codex
        .join("sessions/2026/10/15")
        .join(format!("rollout-2026-10-15T10-00-00-{THREAD}.jsonl"));
    write(
        &codex,
        &[
            codex_line(
                "2026-10-15T02:00:00.000Z",
                0,
                "session_meta",
                &format!(r#"{{"id":"{THREAD}","cwd":"/work/codex"}}"#),
            ),
            token_count(
                "2026-10-15T02:00:01.000Z",
                1,
                &usage(10, 0, 0, 1),
                &usage(10, 0, 0, 1),
            ),
        ],
    );
    let cache = Shared::default();
    let value = serde_json::to_value(dirs.report(30, &cache)).unwrap();
    for key in [
        "generatedAt",
        "from",
        "to",
        "days",
        "byModel",
        "byProject",
        "sessions",
        "totals",
        "costPartial",
    ] {
        assert!(value.get(key).is_some(), "缺少 {key}");
    }
    assert_eq!(value["generatedAt"], now());
    let claude = value["days"]
        .as_array()
        .unwrap()
        .iter()
        .find(|day| day["agent"] == "claude")
        .unwrap();
    assert_eq!(
        claude,
        &serde_json::json!({"date":"2026-10-15","agent":"claude","input":1,"output":2,"cacheRead":3,"cacheWrite":4,"costUsd":0.000032})
    );
    let codex_day = value["days"]
        .as_array()
        .unwrap()
        .iter()
        .find(|day| day["agent"] == "codex")
        .unwrap();
    assert!(codex_day.get("costUsd").is_none());
    let session = value["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|session| session["agent"] == "codex")
        .unwrap();
    for key in [
        "sessionId",
        "cwd",
        "input",
        "output",
        "cacheRead",
        "cacheWrite",
        "updatedAt",
    ] {
        assert!(session.get(key).is_some(), "會話缺少 {key}");
    }
    assert!(session.get("title").is_none());
    assert!(session.get("costUsd").is_none());
    let model = &value["byModel"][0];
    assert!(model.get("messages").is_some() && model.get("model").is_some());
    let totals = &value["totals"];
    for key in ["today", "week", "month"] {
        assert!(totals[key].get("cacheRead").is_some(), "合計缺少 {key}");
    }
    assert!(close(totals["today"]["costUsd"].as_f64(), 0.000032));
}

#[test]
fn missing_directories_give_an_empty_report() {
    let root = tempfile::tempdir().unwrap();
    let cache = Shared::default();
    let report = report_in(
        ZONE,
        &Harnesses::new(&root.path().join("nope"), &root.path().join("none")),
        30,
        now(),
        &cache,
    );
    assert!(report.days.is_empty() && report.sessions.is_empty() && report.by_model.is_empty());
    assert_eq!(report.totals.month.tokens, Tokens::default());
    assert_eq!(report.totals.month.cost_usd, None);
    let value: Value = serde_json::to_value(&report).unwrap();
    assert_eq!(value["costPartial"], false);
}

#[test]
fn long_and_broken_lines_are_skipped() {
    let dirs = dirs();
    let path = dirs.claude_file("-work-app", SESSION);
    write(
        &path,
        &[
            r#"{"type":"assistant","message":{"model":"m","id":"broken","usage":{"output_tokens":5}"#.into(),
            reply("ok", "m", "2026-10-15T03:00:00.000Z", 1, 2, 0, 0),
        ],
    );
    // 再追加一行很長的使用者行（例如內嵌圖片）與一則回覆。
    let mut file = OpenOptions::new().append(true).open(&path).unwrap();
    file.seek(SeekFrom::End(0)).unwrap();
    let huge = tool_result("2026-10-15T03:01:00.000Z").replace(
        r#""content":"{"#,
        &format!(r#""content":"{}{{"#, "A".repeat(3 * 1024 * 1024)),
    );
    writeln!(file, "{huge}").unwrap();
    writeln!(
        file,
        "{}",
        reply("after", "m", "2026-10-15T03:02:00.000Z", 1, 3, 0, 0)
    )
    .unwrap();
    drop(file);
    let cache = Shared::default();
    let report = dirs.report(30, &cache);
    assert_eq!(report.totals.today.tokens, tokens(2, 5, 0, 0));
}

fn sidechain(line: String) -> String {
    line.replace(r#""isSidechain":false"#, r#""isSidechain":true"#)
}

#[test]
fn session_usage_counts_its_conversation_and_subagents_only() {
    let dirs = dirs();
    write(
        &dirs.claude_file("-work-app", SESSION),
        &[
            reply(
                "m1",
                "claude-opus-5-5",
                "2026-10-15T01:00:00.000Z",
                10,
                100,
                1000,
                200,
            ),
            title("修复登录"),
        ],
    );
    // 子代理的工作目錄不同；會話的工作目錄仍以主檔為準。
    write(
        &dirs.subagent_file("-work-app", SESSION, "agent-a1.jsonl"),
        &[sidechain(reply(
            "m2",
            "claude-sonnet-5-5",
            "2026-10-15T01:01:00.000Z",
            5,
            50,
            0,
            0,
        ))
        .replace("/work/app", "/work/app/sub")],
    );
    write(
        &dirs.claude_file("-work-app", OTHER),
        &[reply(
            "m3",
            "claude-opus-5-5",
            "2026-10-14T02:00:00.000Z",
            1,
            999,
            0,
            0,
        )],
    );
    let cache = Shared::default();
    let report = dirs.session(&[("claude", SESSION)], &cache);
    assert_eq!(report.generated_at, now());
    assert_eq!(report.total.tokens, tokens(15, 150, 1000, 200));
    let models = report
        .by_model
        .iter()
        .map(|model| (model.model.as_str(), model.tokens, model.messages))
        .collect::<Vec<_>>();
    assert_eq!(
        models,
        vec![
            ("claude-opus-5-5", tokens(10, 100, 1000, 200), 1),
            ("claude-sonnet-5-5", tokens(5, 50, 0, 0), 1),
        ]
    );
    let priced = report
        .by_model
        .iter()
        .map(|model| model.cost_usd.unwrap())
        .sum::<f64>();
    assert!(priced > 0.0 && close(report.total.cost_usd, priced));
    assert!(!report.cost_partial);
    assert_eq!(report.conversations.len(), 1);
    let conversation = &report.conversations[0];
    assert_eq!(
        (conversation.agent, conversation.session_id.as_str()),
        ("claude", SESSION)
    );
    assert_eq!(conversation.title.as_deref(), Some("修复登录"));
    assert_eq!(conversation.cwd, "/work/app");
    assert_eq!(conversation.updated_at, at("2026-10-15T01:01:00.000Z"));
    assert_eq!(conversation.amount.tokens, report.total.tokens);
    // 與用量統計裡同一個會話的數字一致。
    let global = dirs.report(30, &cache);
    let listed = global
        .sessions
        .iter()
        .find(|session| session.session_id == SESSION)
        .unwrap();
    assert_eq!(listed.amount.tokens, report.total.tokens);
    assert!(close(
        listed.amount.cost_usd,
        report.total.cost_usd.unwrap()
    ));

    // 換過對話（例如 /clear 前後）：兩段都算，依綁定先後列出。
    let both = dirs.session(&[("claude", OTHER), ("claude", SESSION)], &cache);
    assert_eq!(both.total.tokens, tokens(16, 1149, 1000, 200));
    assert_eq!(
        both.conversations
            .iter()
            .map(|conversation| conversation.session_id.as_str())
            .collect::<Vec<_>>(),
        [OTHER, SESSION]
    );
    assert_eq!(both.by_model[0].messages, 2);

    // 對不上任何紀錄（CLI 不對、還沒寫出紀錄）：空的報告。
    let none = dirs.session(&[("codex", SESSION)], &cache);
    assert_eq!(none.total, Amount::default());
    assert!(none.by_model.is_empty() && none.conversations.is_empty());
}

#[test]
fn session_usage_folds_codex_child_threads_into_the_parent() {
    let dirs = dirs();
    let t = "2026-10-15T02:00:00.000Z";
    let day = dirs.codex.join("sessions/2026/10/15");
    write(
        &day.join(format!("rollout-2026-10-15T10-00-00-{THREAD}.jsonl")),
        &[
            codex_line(
                t,
                0,
                "session_meta",
                &format!(r#"{{"id":"{THREAD}","cwd":"/work/codex","source":"cli"}}"#),
            ),
            codex_line(
                t,
                1,
                "turn_context",
                r#"{"cwd":"/work/codex","model":"gpt-test"}"#,
            ),
            token_count(
                "2026-10-15T02:00:01.000Z",
                2,
                &usage(1000, 800, 0, 50),
                &usage(1000, 800, 0, 50),
            ),
        ],
    );
    // 子代理另開一個檔案（這裡是已封存的），記著父對話。
    write(
        &dirs
            .codex
            .join("archived_sessions")
            .join(format!("rollout-2026-10-15T10-05-00-{CHILD}.jsonl")),
        &[
            codex_line(
                t,
                0,
                "session_meta",
                &format!(
                    r#"{{"id":"{CHILD}","cwd":"/work/codex/sub","source":{{"subagent":"review"}},"parent_thread_id":"{THREAD}"}}"#
                ),
            ),
            codex_line(t, 1, "turn_context", r#"{"model":"gpt-other"}"#),
            token_count(
                "2026-10-15T02:05:00.000Z",
                2,
                &usage(100, 0, 0, 10),
                &usage(100, 0, 0, 10),
            ),
        ],
    );
    // 不相干的對話。
    write(
        &day.join(format!("rollout-2026-10-15T11-00-00-{LONE}.jsonl")),
        &[
            codex_line(
                t,
                0,
                "session_meta",
                &format!(r#"{{"id":"{LONE}","cwd":"/work/codex"}}"#),
            ),
            token_count(
                "2026-10-15T03:00:01.000Z",
                1,
                &usage(7, 0, 0, 7),
                &usage(7, 0, 0, 7),
            ),
        ],
    );
    write(
        &dirs.codex.join("session_index.jsonl"),
        &[format!(
            r#"{{"id":"{THREAD}","thread_name":"整理 Codex 用量","updated_at":"{t}"}}"#
        )],
    );
    let cache = Shared::default();
    let report = dirs.session(&[("codex", THREAD)], &cache);
    assert_eq!(report.total.tokens, tokens(300, 60, 800, 0));
    let models = report
        .by_model
        .iter()
        .map(|model| (model.agent, model.model.as_str(), model.tokens))
        .collect::<Vec<_>>();
    assert_eq!(
        models,
        vec![
            ("codex", "gpt-test", tokens(200, 50, 800, 0)),
            ("codex", "gpt-other", tokens(100, 10, 0, 0)),
        ]
    );
    assert_eq!(report.conversations.len(), 1);
    let conversation = &report.conversations[0];
    assert_eq!(conversation.session_id, THREAD);
    assert_eq!(conversation.title.as_deref(), Some("整理 Codex 用量"));
    assert_eq!(conversation.cwd, "/work/codex");
    assert_eq!(conversation.updated_at, at("2026-10-15T02:05:00.000Z"));
    // 合成的模型名稱不在價格表裡。
    assert_eq!(report.total.cost_usd, None);
    assert!(report.cost_partial);
}

#[test]
fn session_usage_reads_old_conversations_outside_the_window() {
    let dirs = dirs();
    let main = dirs.claude_file("-work-old", OTHER);
    write(
        &main,
        &[reply(
            "old",
            "claude-sonnet-5-5",
            "2026-09-01T03:00:00.000Z",
            1,
            5,
            0,
            0,
        )],
    );
    let agent = dirs.subagent_file("-work-old", OTHER, "agent-b2.jsonl");
    write(
        &agent,
        &[sidechain(reply(
            "old-sub",
            "claude-sonnet-5-5",
            "2026-09-01T03:10:00.000Z",
            2,
            7,
            0,
            0,
        ))],
    );
    // 44 天前寫完、之後沒動過：在用量統計更新的範圍（近 30 天加兩天緩衝）之外。
    let long_ago = UNIX_EPOCH + Duration::from_millis(at("2026-09-01T04:00:00.000Z"));
    for path in [&main, &agent] {
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(long_ago)
            .unwrap();
    }
    let cache = Shared::default();
    let report = dirs.session(&[("claude", OTHER)], &cache);
    assert_eq!(report.total.tokens, tokens(3, 12, 0, 0));
    assert_eq!(report.by_model[0].messages, 2);
    assert_eq!(report.conversations.len(), 1);
    assert_eq!(
        report.conversations[0].updated_at,
        at("2026-09-01T03:10:00.000Z")
    );
    // 解析過之後，近 30 天的統計也不會算到它。
    let recent = dirs.report(30, &cache);
    assert!(recent.sessions.is_empty());
    assert_eq!(recent.totals.month.tokens, Tokens::default());
}

#[test]
fn session_usage_json_uses_camel_case() {
    let dirs = dirs();
    write(
        &dirs.claude_file("-work-app", SESSION),
        &[reply(
            "a",
            "claude-sonnet-5-5",
            "2026-10-15T03:00:00.000Z",
            1,
            2,
            3,
            4,
        )],
    );
    let cache = Shared::default();
    let value = serde_json::to_value(dirs.session(&[("claude", SESSION)], &cache)).unwrap();
    assert_eq!(value["generatedAt"], now());
    assert_eq!(
        value["total"],
        json!({"input":1,"output":2,"cacheRead":3,"cacheWrite":4,"costUsd":0.000032})
    );
    assert_eq!(
        value["byModel"],
        json!([{"agent":"claude","model":"claude-sonnet-5-5","input":1,"output":2,"cacheRead":3,"cacheWrite":4,"messages":1,"costUsd":0.000032,"costs":{"input":0.000002,"output":0.00002,"cacheRead":0.0,"cacheWrite":0.00001}}])
    );
    assert_eq!(
        value["conversations"],
        json!([{"agent":"claude","sessionId":SESSION,"cwd":"/work/app","input":1,"output":2,"cacheRead":3,"cacheWrite":4,"costUsd":0.000032,"updatedAt":at("2026-10-15T03:00:00.000Z")}])
    );
    assert_eq!(value["costPartial"], false);

    // 沒有要算的對話（例如終端會話）：不讀任何檔案，直接是空的報告。
    let empty: Value = serde_json::to_value(dirs.session(&[], &cache)).unwrap();
    assert_eq!(
        empty,
        json!({"generatedAt":now(),"total":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0},"byModel":[],"conversations":[],"costPartial":false})
    );
}

#[test]
fn session_usage_follows_every_conversation_the_session_was_bound_to() {
    let dirs = dirs();
    let data = dirs.claude.parent().unwrap().to_path_buf();
    let store = Arc::new(Store::open(&data.join("data")).unwrap());
    let native = Arc::new(Native::new(dirs.claude.clone(), dirs.codex.clone()));
    let manager = Manager::new(data.join("replay"), Arc::clone(&store), native);
    let session = |id: &str, agent: &str, binding: Option<&str>| SessionInfo {
        context_window: None,
        directory: None,
        origin: None,
        review_of: None,
        automation: None,
        aside: false,
        hibernated: false,
        team_id: None,
        team_name: None,
        member_name: None,
        owner_backend_id: None,
        owner_project_id: None,
        pool_share_id: None,
        pool_replica_id: None,
        id: id.into(),
        project_id: "project".into(),
        title: "测试".into(),
        agent: agent.into(),
        executable: agent.into(),
        args: vec![],
        created_at: 1,
        status: "exited".into(),
        exit_code: Some(0),
        terminal_title: None,
        agent_session_id: binding.map(String::from),
        replaces: None,
        worktree: None,
        parent: None,
        compare: None,
        profile: None,
        interrupted_at: None,
    };
    let id = "5e0c7a52-3b1f-4d2e-9a8b-7c6d5e4f3a21";
    store
        .save_session(&session(id, "claude", Some(SESSION)))
        .unwrap();
    std::thread::sleep(Duration::from_millis(5));
    // 使用者在 CLI 裡 /clear：綁定換成新的對話，舊的仍要算。
    store
        .save_session(&session(id, "claude", Some(OTHER)))
        .unwrap();
    let (agent, ids) = manager.usage_targets(id).unwrap().unwrap();
    assert_eq!(agent, "claude");
    assert_eq!(ids, [SESSION, OTHER]);

    write(
        &dirs.claude_file("-work-app", SESSION),
        &[reply("a", "m", "2026-10-15T01:00:00.000Z", 1, 10, 0, 0)],
    );
    write(
        &dirs.claude_file("-work-app", OTHER),
        &[reply("b", "m", "2026-10-15T02:00:00.000Z", 1, 20, 0, 0)],
    );
    let wanted = ids
        .iter()
        .map(|id| ("claude", id.clone()))
        .collect::<Vec<_>>();
    let cache = Shared::default();
    let report = session_report(ZONE, &dirs.harnesses(), &wanted, now(), &cache);
    assert_eq!(report.total.tokens, tokens(2, 30, 0, 0));
    assert_eq!(report.conversations.len(), 2);

    // 綁定紀錄出現之前就存在的會話：只有目前的綁定。
    store
        .0
        .lock()
        .unwrap()
        .execute("DELETE FROM session_bindings", [])
        .unwrap();
    let (_, ids) = manager.usage_targets(id).unwrap().unwrap();
    assert_eq!(ids, [OTHER]);

    // 終端會話沒有用量；不存在的會話是 None。
    let shell = "8d2f3e4a-1b2c-4d3e-8f9a-0b1c2d3e4f5a";
    store.save_session(&session(shell, "shell", None)).unwrap();
    assert_eq!(
        manager.usage_targets(shell).unwrap(),
        Some(("shell".to_string(), Vec::new()))
    );
    assert_eq!(
        manager
            .usage_targets("3c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f")
            .unwrap(),
        None
    );
    assert_eq!(manager.usage_targets("../etc").unwrap(), None);
}

#[test]
fn concurrent_requests_share_the_cache_and_match_sequential_ones() {
    let dirs = dirs();
    write(
        &dirs.claude_file("-work-a", SESSION),
        &[
            reply(
                "a1",
                "claude-opus-5-5",
                "2026-10-14T03:00:00.000Z",
                3,
                30,
                100,
                0,
            ),
            reply(
                "a2",
                "claude-opus-5-5",
                "2026-10-15T01:00:00.000Z",
                4,
                40,
                200,
                0,
            ),
        ],
    );
    // 很舊的對話：一般的更新不解析它，只有會話用量指定它時才讀。同時來的會話用量請求就算等到了
    // 一次用量報表的更新，也要自己把它讀進來。
    let old = dirs.claude_file("-work-old", OTHER);
    write(
        &old,
        &[reply(
            "old",
            "claude-sonnet-5-5",
            "2026-09-01T03:00:00.000Z",
            1,
            5,
            0,
            0,
        )],
    );
    File::options()
        .write(true)
        .open(&old)
        .unwrap()
        .set_modified(UNIX_EPOCH + Duration::from_millis(at("2026-09-01T04:00:00.000Z")))
        .unwrap();
    let expected = dirs.report(30, &Shared::default()).totals.month.tokens;
    let expected_old = dirs
        .session(&[("claude", OTHER)], &Shared::default())
        .total
        .tokens;
    assert_eq!(expected, tokens(7, 70, 300, 0));
    assert_eq!(expected_old, tokens(1, 5, 0, 0));
    for _ in 0..20 {
        let cache = Shared::default();
        std::thread::scope(|scope| {
            let reports = (0..4)
                .map(|_| scope.spawn(|| dirs.report(30, &cache).totals.month.tokens))
                .collect::<Vec<_>>();
            let sessions = (0..4)
                .map(|_| scope.spawn(|| dirs.session(&[("claude", OTHER)], &cache).total.tokens))
                .collect::<Vec<_>>();
            for handle in reports {
                assert_eq!(handle.join().unwrap(), expected);
            }
            for handle in sessions {
                assert_eq!(handle.join().unwrap(), expected_old);
            }
        });
    }
}

#[test]
fn spend_since_counts_each_message_once_from_the_window_start() {
    let dirs = dirs();
    let main = dirs.claude_file("-work-app", SESSION);
    write(
        &main,
        &[
            // 時間窗開始之前的不算。
            reply(
                "msg_old",
                "claude-opus-5-5",
                "2026-10-15T04:00:00.000Z",
                10,
                100,
                0,
                0,
            ),
            // 串流回覆：同一訊息寫兩行，只算最後一行。
            reply(
                "msg_a",
                "claude-opus-5-5",
                "2026-10-15T06:00:00.000Z",
                10,
                50,
                0,
                0,
            ),
            reply(
                "msg_a",
                "claude-opus-5-5",
                "2026-10-15T06:00:01.000Z",
                10,
                100,
                0,
                0,
            ),
            reply(
                "msg_b",
                "claude-sonnet-5-5",
                "2026-10-15T07:00:00.000Z",
                10,
                100,
                0,
                0,
            ),
        ],
    );
    let cache = Shared::default();
    let since = at("2026-10-15T05:00:00.000Z");
    let all = spend_since(&dirs.harnesses(), "claude", since, None, now(), &cache);
    assert_eq!(all.messages, 2);
    assert!(all.usd > 0.0 && !all.partial, "{all:?}");
    let opus = spend_since(
        &dirs.harnesses(),
        "claude",
        since,
        Some("opus"),
        now(),
        &cache,
    );
    assert_eq!(opus.messages, 1);
    assert!(opus.usd < all.usd);
    let codex = spend_since(&dirs.harnesses(), "codex", since, None, now(), &cache);
    assert_eq!(codex.messages, 0);
}

#[test]
fn codex_guardian_usage_is_merged_once_without_double_counting_raw_response_completed() {
    const PARENT: &str = "019d5000-0000-7000-8000-000000000177";
    const GUARDIAN: &str = "019d5000-0000-7000-8000-000000000178";
    let dirs = dirs();
    let day = dirs.codex.join("sessions/2026/12/12");
    fs::create_dir_all(&day).unwrap();
    fs::write(
        day.join(format!("rollout-2026-12-12T18-00-00-{PARENT}.jsonl")),
        include_str!("../../src/harness/codex/testdata/0.177.3.jsonl"),
    )
    .unwrap();
    fs::write(
        day.join(format!("rollout-2026-12-12T18-00-01-{GUARDIAN}.jsonl")),
        include_str!("../../src/harness/codex/testdata/0.177.3-guardian.jsonl"),
    )
    .unwrap();

    let cache = Shared::default();
    let report = report_in(
        ZONE,
        &dirs.harnesses(),
        30,
        at("2026-12-13T00:00:00.000Z"),
        &cache,
    );
    // 主對話（gpt-5.4）1 筆與自動審查（codex-auto-review）1 筆分列模型，不會因父對話的 raw_response_completed 重複計入。
    let main_model = report
        .by_model
        .iter()
        .find(|m| m.agent == "codex" && m.model == "gpt-5.4")
        .expect("應統計主對話模型用量");
    assert_eq!(main_model.messages, 1);
    assert_eq!(
        main_model.tokens,
        Tokens {
            input: 4_000,
            output: 500,
            cache_read: 1_000,
            cache_write: 0,
        }
    );

    let guardian_model = report
        .by_model
        .iter()
        .find(|m| m.agent == "codex" && m.model == "codex-auto-review")
        .expect("應統計自動審查模型用量");
    assert_eq!(guardian_model.messages, 1);
    assert_eq!(
        guardian_model.tokens,
        Tokens {
            input: 1_000,
            output: 100,
            cache_read: 200,
            cache_write: 0,
        }
    );

    // 自動審查 rollout 透過 parent_thread_id 併入父對話，對話清單只有一筆父對話，合計剛好是兩筆總和。
    assert_eq!(report.by_model.len(), 2);
    assert_eq!(report.sessions.len(), 1);
    assert_eq!(report.sessions[0].session_id, PARENT);
    assert_eq!(
        report.sessions[0].amount.tokens,
        Tokens {
            input: 5_000,
            output: 600,
            cache_read: 1_200,
            cache_write: 0,
        }
    );
}

#[test]
fn switching_and_alternating_timezones_never_rereads_files_and_matches_fresh_caches_for_all_three_clis(
) {
    let root = tempfile::tempdir().unwrap();
    let claude_root = root.path().join("claude");
    let codex_root = root.path().join("codex");
    let agy_root = root.path().join("agy");
    let claude_proj = claude_root.join("projects").join("-work-demo");
    let codex_day = codex_root.join("sessions/2026/10/14");
    let agy_sid = "1dbc9ca4-b808-4fb0-a8a1-bc4f9e41e596";
    let agy_logs = agy_root
        .join("brain")
        .join(agy_sid)
        .join(".system_generated/logs");
    fs::create_dir_all(&claude_proj).unwrap();
    fs::create_dir_all(&codex_day).unwrap();
    fs::create_dir_all(&agy_logs).unwrap();

    // 四個跨日時間點（相對於 UTC、UTC+8、UTC+9、UTC-5 會切進不同日期）：
    // - 2026-10-14T15:30:00Z：UTC+8 為 10-14 23:30，UTC+9 為 10-15 00:30，UTC-5 為 10-14 10:30
    // - 2026-10-14T16:30:00Z：UTC+8 為 10-15 00:30，UTC+9 為 10-15 01:30，UTC-5 為 10-14 11:30
    // - 2026-10-15T04:30:00Z：UTC+8 為 10-15 12:30，UTC+9 為 10-15 13:30，UTC-5 為 10-14 23:30
    // - 2026-10-15T05:30:00Z：UTC+8 為 10-15 13:30，UTC+9 為 10-15 14:30，UTC-5 為 10-15 00:30
    let points = [
        ("2026-10-14T15:30:00.000Z", 100_u64),
        ("2026-10-14T16:30:00.000Z", 200),
        ("2026-10-15T04:30:00.000Z", 400),
        ("2026-10-15T05:30:00.000Z", 800),
    ];

    let claude_file = claude_proj.join(format!("{SESSION}.jsonl"));
    let codex_file = codex_day.join(format!("rollout-2026-10-14T15-00-00-{THREAD}.jsonl"));
    let agy_file = agy_logs.join("transcript_full.jsonl");

    let mut claude_lines = Vec::new();
    let mut codex_lines = vec![
        json!({
            "timestamp": "2026-10-14T15:00:00.000Z",
            "type": "session_meta",
            "payload": { "id": THREAD, "cwd": "/work/demo" }
        })
        .to_string(),
        json!({
            "timestamp": "2026-10-14T15:00:01.000Z",
            "type": "turn_context",
            "payload": { "model": "gpt-5.4", "cwd": "/work/demo" }
        })
        .to_string(),
    ];
    let mut agy_lines = Vec::new();
    let mut codex_cum_in = 0_u64;
    for (idx, (ts, inp)) in points.iter().enumerate() {
        claude_lines.push(reply(
            &format!("m{idx}"),
            "claude-sonnet-4-5",
            ts,
            *inp,
            10,
            0,
            0,
        ));
        codex_cum_in += inp;
        codex_lines.push(
            json!({
                "timestamp": ts,
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "last_token_usage": { "input_tokens": inp, "output_tokens": 10 },
                        "total_token_usage": { "input_tokens": codex_cum_in, "output_tokens": (idx as u64 + 1) * 10 }
                    }
                }
            })
            .to_string(),
        );
        agy_lines.push(
            json!({
                "step_index": idx + 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": ts,
                "model": "gemini-4-neon-high",
                "input_tokens": inp,
                "output_tokens": 10,
                "content": "ok"
            })
            .to_string(),
        );
    }
    write(&claude_file, &claude_lines);
    write(&codex_file, &codex_lines);
    write(&agy_file, &agy_lines);

    let harnesses = Harnesses::new(&claude_root, &codex_root).with_agy(&agy_root);
    let now_ms = at("2026-10-15T10:00:00.000Z");
    let shared = Shared::default();

    // 1. 模擬啟動後以 Zone::Local 首次掃描。
    let local_initial = report_in(Zone::Local, &harnesses, 7, now_ms, &shared);
    let initial_files = shared.parsed_files();
    let initial_bytes = shared.parsed_bytes();
    assert_eq!(initial_files, 3);
    assert!(initial_bytes > 0);

    // 2. 先以與本機相同的固定偏移、再以不同固定偏移，以及在 Local、UTC+8、UTC+9、UTC-5、UTC 之間交替查詢：
    //    parsed_files 與 parsed_bytes 不再增加，且與全新快取直接解析結果逐欄一致。
    let same_offset = jiff::Timestamp::from_millisecond(now_ms as i64)
        .unwrap()
        .to_zoned(jiff::tz::TimeZone::system())
        .offset()
        .seconds();
    let diff_offset = if same_offset == 9 * 3600 {
        8 * 3600
    } else {
        9 * 3600
    };
    let zones = [
        Zone::Fixed(same_offset),
        Zone::Fixed(diff_offset),
        Zone::Fixed(8 * 3600),
        Zone::Fixed(9 * 3600),
        Zone::Fixed(-5 * 3600),
        Zone::Fixed(0),
        Zone::Fixed(8 * 3600),
        Zone::Local,
        Zone::Fixed(-5 * 3600),
        Zone::Fixed(9 * 3600),
    ];
    for zone in zones {
        let from_shared = report_in(zone, &harnesses, 7, now_ms, &shared);
        assert_eq!(
            shared.parsed_files(),
            initial_files,
            "切換至 {zone:?} 時不得重讀任何檔案"
        );
        assert_eq!(
            shared.parsed_bytes(),
            initial_bytes,
            "切換至 {zone:?} 時不得重讀任何位元組"
        );
        let fresh = Shared::default();
        let from_fresh = report_in(zone, &harnesses, 7, now_ms, &fresh);
        assert_eq!(
            from_shared, from_fresh,
            "時區 {zone:?} 與全新快取結果必須完全一致"
        );
    }
    assert_eq!(
        report_in(Zone::Local, &harnesses, 7, now_ms, &shared),
        local_initial
    );

    // 3. 驗證三種 CLI 在各時區的切日合計數值：
    //    - UTC+8：10-14 = 100，10-15 = 200+400+800 = 1400
    //    - UTC+9：10-15 = 100+200+400+800 = 1500
    //    - UTC-5：10-14 = 100+200+400 = 700，10-15 = 800
    let rep_e8 = report_in(Zone::Fixed(8 * 3600), &harnesses, 7, now_ms, &shared);
    let rep_e9 = report_in(Zone::Fixed(9 * 3600), &harnesses, 7, now_ms, &shared);
    let rep_w5 = report_in(Zone::Fixed(-5 * 3600), &harnesses, 7, now_ms, &shared);
    for cli in ["claude", "codex", "agy"] {
        assert_eq!(
            day(&rep_e8, "2026-10-14", cli).map(|d| d.amount.tokens.input),
            Some(100),
            "{cli} +8 10-14"
        );
        assert_eq!(
            day(&rep_e8, "2026-10-15", cli).map(|d| d.amount.tokens.input),
            Some(1400),
            "{cli} +8 10-15"
        );
        assert_eq!(day(&rep_e9, "2026-10-14", cli), None, "{cli} +9 10-14");
        assert_eq!(
            day(&rep_e9, "2026-10-15", cli).map(|d| d.amount.tokens.input),
            Some(1500),
            "{cli} +9 10-15"
        );
        assert_eq!(
            day(&rep_w5, "2026-10-14", cli).map(|d| d.amount.tokens.input),
            Some(700),
            "{cli} -5 10-14"
        );
        assert_eq!(
            day(&rep_w5, "2026-10-15", cli).map(|d| d.amount.tokens.input),
            Some(800),
            "{cli} -5 10-15"
        );
    }
    assert_eq!(rep_e8.totals.today.tokens.input, 1400 * 3);
    assert_eq!(rep_e9.totals.today.tokens.input, 1500 * 3);
    assert_eq!(rep_w5.totals.today.tokens.input, 800 * 3);
    assert_eq!(shared.parsed_bytes(), initial_bytes);

    // 4. 單一檔案追加一行後再以不同時區查詢，只增量讀取追加的那一行。
    let extra = format!(
        "{}\n",
        reply(
            "m-extra",
            "claude-sonnet-4-5",
            "2026-10-15T06:00:00.000Z",
            50,
            5,
            0,
            0,
        )
    );
    OpenOptions::new()
        .append(true)
        .open(&claude_file)
        .unwrap()
        .write_all(extra.as_bytes())
        .unwrap();
    let rep_after_append = report_in(Zone::Fixed(-5 * 3600), &harnesses, 7, now_ms, &shared);
    assert_eq!(shared.parsed_files(), initial_files + 1);
    assert_eq!(shared.parsed_bytes(), initial_bytes + extra.len() as u64);
    assert_eq!(
        day(&rep_after_append, "2026-10-15", "claude").map(|d| d.amount.tokens.input),
        Some(850)
    );

    // 5. 價格表更新呼叫 clear() 時仍會清空快取，下次查詢重新完整讀取。
    let before_clear_files = shared.parsed_files();
    shared.clear();
    let _ = report_in(Zone::Fixed(8 * 3600), &harnesses, 7, now_ms, &shared);
    assert_eq!(shared.parsed_files(), before_clear_files + 3);
}
