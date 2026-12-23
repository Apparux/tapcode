//! 语言转换（`lang-convert`）的执行内核端实现：与前端 `app/lib/plugins/lang_convert/` 共用同一份字典
//! （`app/assets/zhtw/zhtw.json`，在 `build.rs` 压缩嵌入）与完全一致的简转台算法（OpenCC `s2twp`、
//! 分句门控、台湾用语覆写、个人词库、日常/正式写法、台湾标点与代码块/文件引用跳过）。
//!
//! 仅当插件启用且目标成员 CLI 开启「发送前自动转换」，或插件启用后名称精确匹配失败走简繁等价匹配时
//! 才会惰性解压并初始化引擎（`OnceLock`）；插件停用时（包括名称未命中）零内存与零性能开销，发送内容保持原样。

use flate2::read::GzDecoder;
use serde::Deserialize;
use serde_json::{Map, Value};
use std::{
    collections::{HashMap, HashSet},
    io::Read,
    sync::{Arc, OnceLock},
};

const COMPRESSED_DATA: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/zhtw.json.gz"));

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ZhTwStyle {
    Everyday,
    Formal,
}

/// 解析后的 `lang-convert` 插件设置（对应 `plugin-data/lang-convert/settings.json`）。
#[derive(Debug, Clone)]
pub struct LangConvertSettings {
    /// 转换方向为「简体中文 → 繁体中文（台湾用语）」（与 Flutter 端支持方向一致）。
    pub taiwan: bool,
    pub style: ZhTwStyle,
    /// 各 CLI 是否启用「发送前自动转换」（如 `claude`、`codex`；`shell` 永不自动转换）。
    pub convert_on_send: HashMap<String, bool>,
    /// 个人词库：简体原文 → 目标写法。
    pub personal: HashMap<String, String>,
}

impl Default for LangConvertSettings {
    fn default() -> Self {
        Self {
            taiwan: true,
            style: ZhTwStyle::Everyday,
            convert_on_send: HashMap::new(),
            personal: HashMap::new(),
        }
    }
}

/// 针对单次投递可直接使用的转换配置（含预建个人词库 Trie）。
#[derive(Debug, Clone)]
pub struct LangConvertConfig {
    pub style: ZhTwStyle,
    personal: Option<Arc<Trie<String>>>,
}

impl LangConvertConfig {
    pub fn from_settings(settings: &LangConvertSettings) -> Self {
        let personal = if settings.personal.is_empty() {
            None
        } else {
            let mut trie = Trie::new();
            for (k, v) in &settings.personal {
                if !k.is_empty() {
                    trie.set(k, v.clone());
                }
            }
            Some(Arc::new(trie))
        };
        Self {
            style: settings.style,
            personal,
        }
    }

    pub fn everyday() -> Self {
        Self {
            style: ZhTwStyle::Everyday,
            personal: None,
        }
    }

    /// 是否带有非默认的正式写法或个人词库（用于名称匹配决定是否需要回退默认日常写法）。
    pub fn has_custom_rules(&self) -> bool {
        self.style != ZhTwStyle::Everyday || self.personal.is_some()
    }
}

/// 团队系统消息投递转换时的识别字上下文（成员名与项目验证名称），转换期间遮罩以保持原名。
#[derive(Debug, Clone, Default)]
pub struct TeamMaskContext {
    pub member_names: Vec<String>,
    pub verify_names: Vec<String>,
}

/// 解析 `plugin-data/lang-convert/settings.json`（与 `app/lib/plugins/lang_convert/load.dart` 一致）。
pub fn parse_settings(raw: Option<&Map<String, Value>>) -> LangConvertSettings {
    let Some(map) = raw else {
        return LangConvertSettings::default();
    };
    let decode = |key: &str| -> Option<Value> {
        let text = map.get(key)?.as_str()?;
        if text.is_empty() {
            return None;
        }
        serde_json::from_str(text).ok()
    };

    let taiwan = match decode("pair") {
        Some(Value::Object(pair)) => {
            pair.get("from").and_then(Value::as_str) == Some("cn")
                && pair.get("to").and_then(Value::as_str) == Some("tw")
        }
        _ => true,
    };

    let style = match map.get("style").and_then(Value::as_str) {
        Some("formal") => ZhTwStyle::Formal,
        _ => ZhTwStyle::Everyday,
    };

    let mut convert_on_send = HashMap::new();
    if let Some(Value::Object(sends)) = decode("convertOnSend") {
        for (agent, val) in sends {
            if agent != "shell" && val.as_bool() == Some(true) {
                convert_on_send.insert(agent, true);
            }
        }
    }

    let mut personal = HashMap::new();
    if let Some(Value::Array(items)) = decode("personal") {
        for item in items {
            if let Some(pair) = item.as_array() {
                if pair.len() >= 2 {
                    if let (Some(src), Some(dst)) = (pair[0].as_str(), pair[1].as_str()) {
                        if !src.is_empty() {
                            personal.insert(src.to_string(), dst.to_string());
                        }
                    }
                }
            }
        }
    }

    LangConvertSettings {
        taiwan,
        style,
        convert_on_send,
        personal,
    }
}

impl LangConvertSettings {
    /// 目标成员 CLI 是否应自动转换。
    pub fn should_convert(&self, agent: &str) -> bool {
        self.taiwan
            && !agent.is_empty()
            && agent != "shell"
            && self.convert_on_send.get(agent).copied().unwrap_or(false)
    }
}

/// 文本中是否包含汉字（Unicode `Script=Han`）。
pub fn has_han(text: &str) -> bool {
    text.chars().any(is_han)
}

fn is_han(ch: char) -> bool {
    matches!(
        ch,
        '\u{3005}'
            | '\u{3007}'
            | '\u{3021}'..='\u{3029}'
            | '\u{3038}'..='\u{303B}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{20000}'..='\u{2A6DF}'
            | '\u{2A700}'..='\u{2CEAF}'
            | '\u{2CEB0}'..='\u{2EBEF}'
            | '\u{2F800}'..='\u{2FA1F}'
            | '\u{30000}'..='\u{323AF}'
    )
}

fn is_cjk_punct(ch: char) -> bool {
    ('\u{3000}'..='\u{303F}').contains(&ch)
        || ('\u{FF01}'..='\u{FF65}').contains(&ch)
        || matches!(ch, '‥' | '…' | '‧' | '─')
}

fn is_cjk(ch: Option<char>) -> bool {
    ch.is_some_and(|c| is_han(c) || is_cjk_punct(c))
}

fn is_cjk_closing(ch: Option<char>) -> bool {
    matches!(ch, Some('」' | '』' | '）' | '》' | '〉' | '】' | '…'))
}

fn is_slash_command(text: &str) -> bool {
    text.trim_start().starts_with('/')
}

/// 照 `app/lib/plugins/lang_convert/text.dart` 的 `convertDraft` 转换整段文本：
/// 跳过围栏代码块（``` / ~~~ 及更长围栏）、行内反引号代码与 `@...` / `.tap-code/uploads/...` 文件引用，
/// 对每段正文套用引擎与台湾标点。
pub fn convert_draft(text: &str, cfg: &LangConvertConfig) -> String {
    if !has_han(text) || is_slash_command(text) {
        return text.to_string();
    }
    let Some(engine) = engine() else {
        return text.to_string();
    };
    let mask = code_mask(text);
    convert_with_engine(Some(engine), text, cfg, &mask)
}

/// 转换 Tap-Code 投递的团队系统提示词（通知、规则、团队说明、角色说明、看守、验证结果、交接包等）：
/// 在 `code_mask` 基础上额外遮罩固定结构标头、成员名、验证名称、`team …` 命令行、路径、网址与 JSON，
/// 保证旧版客户端、`transcript.rs` 与 `team` 命令识别字不受语言转换影响。
pub fn convert_team_text(text: &str, cfg: &LangConvertConfig, ctx: &TeamMaskContext) -> String {
    if !has_han(text) || is_slash_command(text) {
        return text.to_string();
    }
    let Some(engine) = engine() else {
        return text.to_string();
    };
    let mut mask = code_mask(text);
    apply_team_mask(text, ctx, &mut mask);
    convert_with_engine(Some(engine), text, cfg, &mask)
}

fn convert_with_engine(
    engine: Option<&ZhTwEngine>,
    text: &str,
    cfg: &LangConvertConfig,
    mask: &[u8],
) -> String {
    let Some(engine) = engine else {
        return text.to_string();
    };
    let assume_simplified = engine.leans_simplified(text);
    let bytes = text.as_bytes();

    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < bytes.len() {
        let convertible = bytes[i] != b'\n' && mask[i] == 0;
        let mut j = i;
        while j < bytes.len() && (bytes[j] != b'\n' && mask[j] == 0) == convertible {
            let ch_len = text[j..].chars().next().map_or(1, char::len_utf8);
            j += ch_len;
        }
        let slice = &text[i..j];
        if convertible && has_han(slice) {
            let converted = engine.convert(
                slice,
                cfg.style,
                Some(assume_simplified),
                cfg.personal.as_deref(),
            );
            out.push_str(&taiwan_punctuation(&converted));
        } else if convertible {
            out.push_str(&taiwan_punctuation(slice));
        } else {
            out.push_str(slice);
        }
        i = j;
    }
    out
}

/// 仅用于简繁等价的名称匹配（如统筹输入繁体成员名或验证名称时仍可匹配简体原名）。
pub fn fold_for_match(text: &str) -> String {
    fold_for_match_with(text, None)
}

/// 按指定配置（含日常/正式写法与个人词库）将名称折算为规范形式，供简繁等价比对使用。
pub fn fold_for_match_with(text: &str, cfg: Option<&LangConvertConfig>) -> String {
    let trimmed = text.trim();
    if !has_han(trimmed) {
        return trimmed.to_lowercase();
    }
    let Some(engine) = engine() else {
        return trimmed.to_lowercase();
    };
    let (style, personal) = match cfg {
        Some(c) => (c.style, c.personal.as_deref()),
        None => (ZhTwStyle::Everyday, None),
    };
    engine
        .convert(trimmed, style, Some(true), personal)
        .to_lowercase()
}

/// 标出不应转换的字节范围（1）：围栏代码块（``` / ~~~ 及更长围栏）、行内反引号、`@路径` 与 `.tap-code/uploads/...`。
fn code_mask(text: &str) -> Vec<u8> {
    let bytes = text.as_bytes();
    let mut mask = vec![0u8; bytes.len()];
    let mut fence: Option<(u8, usize)> = None;
    let mut line_start = 0usize;

    for line in text.split('\n') {
        let line_end = line_start + line.len();
        let raw_line = line.strip_suffix('\r').unwrap_or(line);
        let trimmed = raw_line.trim_start_matches([' ', '\t']);
        let fence_marker = trimmed
            .as_bytes()
            .first()
            .copied()
            .filter(|&b| b == b'`' || b == b'~');
        let fence_count = fence_marker.map_or(0, |marker| {
            trimmed
                .as_bytes()
                .iter()
                .take_while(|&&b| b == marker)
                .count()
        });

        if let Some((open_marker, open_width)) = fence {
            mask[line_start..line_end].fill(1);
            if fence_marker == Some(open_marker)
                && fence_count >= open_width
                && trimmed[fence_count..].trim().is_empty()
            {
                fence = None;
            }
        } else if let Some(marker) = fence_marker.filter(|_| fence_count >= 3) {
            let rest = &trimmed[fence_count..];
            // CommonMark：反引号围栏的 info string 不能包含反引号（避免把行内 ```code``` 误当成围栏）。
            if marker != b'`' || !rest.contains('`') {
                mask[line_start..line_end].fill(1);
                fence = Some((marker, fence_count));
            } else {
                mask_inline_backticks(line, line_start, &mut mask);
            }
        } else {
            mask_inline_backticks(line, line_start, &mut mask);
        }
        line_start = (line_end + 1).min(bytes.len());
    }

    // 标记 `@\S+` 与 `.tap-code/uploads/\S*`
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'@' {
            let mut j = i + 1;
            while j < bytes.len() {
                let ch = text[j..].chars().next().unwrap();
                if ch.is_whitespace() {
                    break;
                }
                j += ch.len_utf8();
            }
            if j > i + 1 {
                mask[i..j].fill(1);
                i = j;
                continue;
            }
        } else if text[i..].starts_with(".tap-code/uploads/")
            || text[i..].starts_with(r".tap-code\uploads\")
        {
            let mut j = i + ".tap-code/uploads/".len();
            while j < bytes.len() {
                let ch = text[j..].chars().next().unwrap();
                if ch.is_whitespace() {
                    break;
                }
                j += ch.len_utf8();
            }
            mask[i..j].fill(1);
            i = j;
            continue;
        }
        i += text[i..].chars().next().map_or(1, char::len_utf8);
    }

    mask
}

fn mask_inline_backticks(line: &str, line_start: usize, mask: &mut [u8]) {
    let lb = line.as_bytes();
    let mut i = 0;
    while i < lb.len() {
        if lb[i] != b'`' {
            i += 1;
            continue;
        }
        let mut j = i;
        while j < lb.len() && lb[j] == b'`' {
            j += 1;
        }
        let ticks = &line[i..j];
        if let Some(rel) = line[j..].find(ticks) {
            let end = j + rel + ticks.len();
            mask[line_start + i..line_start + end].fill(1);
            i = end;
        } else {
            i = j;
        }
    }
}

/// 团队系统消息附加遮罩：结构标头、验证名称、成员名、`team …` 命令行、网址、含 `/` 路径与 JSON 对象。
fn apply_team_mask(text: &str, ctx: &TeamMaskContext, mask: &mut [u8]) {
    mask_structural_headers(text, mask);
    mask_team_commands(text, mask);
    mask_urls_paths_and_json(text, mask);
    mask_identifiers(text, ctx, mask);
}

fn mask_all_literal(text: &str, literal: &str, mask: &mut [u8]) {
    if literal.is_empty() {
        return;
    }
    let mut pos = 0;
    while let Some(rel) = text[pos..].find(literal) {
        let start = pos + rel;
        let end = start + literal.len();
        mask[start..end].fill(1);
        pos = end;
    }
}

fn mask_structural_headers(text: &str, mask: &mut [u8]) {
    use crate::teams::headers;

    // 1. 固定单行字面标头（全部新版无产品名标头与分隔行），行内提及（如「以【团队通知】开头」）一并保护。
    for literal in headers::ALL_PLAIN.iter().copied().chain([
        "[验证结果]",
        "以下是用户的消息：",
        "以下是本次的消息：",
    ]) {
        mask_all_literal(text, literal, mask);
    }

    let mut line_start = 0usize;
    let bytes = text.as_bytes();
    for line in text.split('\n') {
        let line_end = line_start + line.len();
        let raw_line = line.strip_suffix('\r').unwrap_or(line);

        // 2a. 新版直接验证结果标头：顺带遮罩紧随其后的验证名称（直到 ` · 通过/失败/已中断`）。
        let mut nvpos = 0;
        while let Some(rel) = raw_line[nvpos..].find(headers::VERIFY) {
            let name_start = nvpos + rel + headers::VERIFY.len();
            mask_verify_outcome_name(raw_line, line_start, name_start, mask);
            nvpos = name_start;
        }

        // 2b. 旧版 `【Tap-Code …】`（保留兼容保护，行内提及也一并保护）。
        let mut pos = 0;
        while let Some(rel) = raw_line[pos..].find(headers::LEGACY_TAP_PREFIX) {
            let start = pos + rel;
            if let Some(close_rel) = raw_line[start..].find('】') {
                let end = start + close_rel + '】'.len_utf8();
                mask[line_start + start..line_start + end].fill(1);
                // 若为旧版直接验证结果标头，顺带遮罩紧随其后的验证名称（直到 ` · 通过/失败/已中断`）。
                if &raw_line[start..end] == headers::LEGACY_VERIFY {
                    mask_verify_outcome_name(raw_line, line_start, end, mask);
                }
                pos = end;
            } else {
                break;
            }
        }

        // 3. `[验证结果] <名称> · 通过|失败|已中断` 中的验证名称。
        let mut vpos = 0;
        while let Some(rel) = raw_line[vpos..].find("[验证结果] ") {
            let name_start = vpos + rel + "[验证结果] ".len();
            mask_verify_outcome_name(raw_line, line_start, name_start, mask);
            vpos = name_start;
        }

        // 4. `[团队交接包 | …]` 标头（行首允许空白）。
        let leading = raw_line.len() - raw_line.trim_start_matches([' ', '\t']).len();
        if raw_line[leading..].starts_with(headers::HANDOFF_PREFIX) {
            if let Some(close_rel) = raw_line[leading..].find(']') {
                let end = leading + close_rel + 1;
                mask[line_start + leading..line_start + end].fill(1);
            }
        }

        // 5. `[团队任务 Txx]` / `[转派任务 Txx]` / `[重试任务 Txx]` 标头。
        for prefix in ["[团队任务 ", "[转派任务 ", "[重试任务 "] {
            let mut tpos = 0;
            while let Some(rel) = raw_line[tpos..].find(prefix) {
                let start = tpos + rel;
                let code_start = start + prefix.len();
                if let Some(close_rel) = raw_line[code_start..].find(']') {
                    let code = &raw_line[code_start..code_start + close_rel];
                    if !code.is_empty()
                        && code
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
                    {
                        let end = code_start + close_rel + 1;
                        mask[line_start + start..line_start + end].fill(1);
                        tpos = end;
                        continue;
                    }
                }
                tpos = code_start;
            }
        }

        line_start = (line_end + 1).min(bytes.len());
    }
}

fn mask_verify_outcome_name(raw_line: &str, line_start: usize, name_start: usize, mask: &mut [u8]) {
    let rest = &raw_line[name_start..];
    for status in [" · 通过", " · 失败", " · 已中断"] {
        if let Some(rel) = rest.find(status) {
            if rel > 0 {
                mask[line_start + name_start..line_start + name_start + rel].fill(1);
            }
            return;
        }
    }
}

const TEAM_SUBCOMMANDS: &[&str] = &[
    "status",
    "assign",
    "report",
    "verify",
    "role",
    "rules",
    "review",
    "review-result",
    "review-reflect",
    "handoff",
    "requirement",
    "batch",
    "task",
    "run",
    "queue",
    "cancel",
    "help",
];

const TEAM_BOOL_FLAGS: &[&str] = &["--rerun", "--now", "--worktree", "--help", "-h", "--json"];

fn is_team_subcommand(word: &str) -> bool {
    TEAM_SUBCOMMANDS.contains(&word)
}

fn is_standalone_team_command(trimmed: &str) -> bool {
    // 形式 1：`team <subcmd> ...`
    if let Some(rest) = trimmed.strip_prefix("team ") {
        let sub = rest.split_whitespace().next().unwrap_or("");
        return is_team_subcommand(sub);
    }
    // 形式 2：`"$TAP_CODE_SERVER" team <subcmd>` / `'$TAP_CODE_SERVER' team <subcmd>` / `/path/to/tap-code-server team <subcmd>`
    let rest = if let Some(after) = trimmed.strip_prefix("\"$TAP_CODE_SERVER\"") {
        after
    } else if let Some(after) = trimmed.strip_prefix("'$TAP_CODE_SERVER'") {
        after
    } else if let Some(first) = trimmed.split_whitespace().next() {
        if first.contains("tap-code-server") || first == "$TAP_CODE_SERVER" {
            &trimmed[first.len()..]
        } else {
            return false;
        }
    } else {
        return false;
    };
    let rest = rest.trim_start_matches([' ', '\t']);
    rest.strip_prefix("team ")
        .and_then(|after| after.split_whitespace().next())
        .is_some_and(is_team_subcommand)
}

fn mask_team_commands(text: &str, mask: &mut [u8]) {
    let bytes = text.as_bytes();
    let mut line_start = 0usize;
    for line in text.split('\n') {
        let line_end = line_start + line.len();
        let raw_line = line.strip_suffix('\r').unwrap_or(line);
        let trimmed = raw_line.trim_start_matches([' ', '\t']);

        if is_standalone_team_command(trimmed) {
            mask[line_start..line_end].fill(1);
            line_start = (line_end + 1).min(bytes.len());
            continue;
        }

        // 行内嵌入的 `team <subcmd> ...`
        let mut pos = 0;
        while let Some(rel) = raw_line[pos..].find("team ") {
            let start = pos + rel;
            let prev_ok = start == 0
                || !raw_line[..start]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_');
            if !prev_ok {
                pos = start + 5;
                continue;
            }
            let after_team = start + 5;
            let sub_end = raw_line[after_team..]
                .find(|c: char| !(c.is_ascii_lowercase() || c == '-'))
                .map_or(raw_line.len(), |r| after_team + r);
            let sub = &raw_line[after_team..sub_end];
            if !is_team_subcommand(sub) {
                pos = after_team;
                continue;
            }
            // 扫描命令后续参数（旗标、引号值、占位符、`team verify <名称>`）。
            let end = scan_inline_team_args(raw_line, sub, sub_end);
            mask[line_start + start..line_start + end].fill(1);
            pos = end;
        }

        line_start = (line_end + 1).min(bytes.len());
    }
}

fn is_cjk_boundary_punct(ch: char) -> bool {
    matches!(
        ch,
        '，' | '。'
            | '！'
            | '？'
            | '；'
            | '：'
            | '、'
            | '（'
            | '）'
            | '「'
            | '」'
            | '『'
            | '』'
            | '【'
            | '】'
            | '｜'
            | '《'
            | '》'
    )
}

fn scan_inline_team_args(line: &str, sub: &str, mut cursor: usize) -> usize {
    let mut last_end = cursor;
    let mut expect_value = false;
    let mut verify_name_tokens = 0usize;
    let allow_verify_positional = sub == "verify";

    loop {
        let ws_len = line[cursor..]
            .chars()
            .take_while(|c| matches!(c, ' ' | '\t'))
            .map(char::len_utf8)
            .sum::<usize>();
        if ws_len == 0 && cursor > last_end {
            break;
        }
        let tok_start = cursor + ws_len;
        if tok_start >= line.len() {
            break;
        }
        let rest = &line[tok_start..];
        let first = rest.chars().next().unwrap();
        if is_cjk_boundary_punct(first) {
            break;
        }

        // 引号包裹的参数（"..." 或 '...'）
        if first == '"' || first == '\'' {
            if let Some(close_rel) = rest[1..].find(first) {
                let tok_end = tok_start + 1 + close_rel + 1;
                last_end = tok_end;
                cursor = tok_end;
                expect_value = false;
                continue;
            }
            break;
        }

        // 占位符 `<...>` 或 `[...]`
        if first == '<' || first == '[' {
            let close = if first == '<' { '>' } else { ']' };
            if let Some(close_rel) = rest[1..].find(close) {
                let tok_end = tok_start + 1 + close_rel + 1;
                last_end = tok_end;
                cursor = tok_end;
                expect_value = false;
                continue;
            }
            break;
        }

        // 取出到下一个空白或中文标点之前的 token
        let tok_len = rest
            .char_indices()
            .find(|&(_, c)| c.is_whitespace() || is_cjk_boundary_punct(c))
            .map_or(rest.len(), |(idx, _)| idx);
        if tok_len == 0 {
            break;
        }
        let token = &rest[..tok_len];
        let tok_end = tok_start + tok_len;

        if expect_value {
            last_end = tok_end;
            cursor = tok_end;
            expect_value = false;
            continue;
        }

        // 选项旗标（如 `--to`、`--task`、`--rerun`）
        if token.starts_with('-')
            && token.len() >= 2
            && token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'='))
        {
            last_end = tok_end;
            cursor = tok_end;
            expect_value = !token.contains('=') && !TEAM_BOOL_FLAGS.contains(&token);
            continue;
        }

        // 已知子动作（如 `team requirement add/set`、`team task set`）
        if matches!(sub, "requirement" | "batch" | "task")
            && matches!(
                token,
                "add" | "set" | "open" | "close" | "list" | "add/set" | "open/set"
            )
        {
            last_end = tok_end;
            cursor = tok_end;
            continue;
        }

        // `team verify <名称>` 的位置参数（如 `team verify 后端测试`、`team verify Flutter 网页版 --rerun`）
        if allow_verify_positional && verify_name_tokens < 4 {
            verify_name_tokens += 1;
            last_end = tok_end;
            cursor = tok_end;
            continue;
        }

        break;
    }

    last_end
}

fn is_token_delimiter(ch: char) -> bool {
    ch.is_whitespace()
        || is_cjk_boundary_punct(ch)
        || matches!(ch, '"' | '\'' | '`' | '(' | ')' | '[' | ']' | '<' | '>')
}

fn is_valid_path_segment_ascii(seg: &str) -> bool {
    !seg.is_empty()
        && seg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'~'))
}

fn has_ascii_file_extension(path: &str) -> bool {
    let last = path.rsplit('/').next().unwrap_or("");
    let Some((_, ext)) = last.rsplit_once('.') else {
        return false;
    };
    (1..=8).contains(&ext.len()) && ext.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn mask_urls_paths_and_json(text: &str, mask: &mut [u8]) {
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if mask[i] != 0 {
            i += text[i..].chars().next().map_or(1, char::len_utf8);
            continue;
        }

        // 1. 网址：`http://...` 或 `https://...`
        if text[i..].starts_with("https://") || text[i..].starts_with("http://") {
            let mut j = i;
            while j < bytes.len() {
                let ch = text[j..].chars().next().unwrap();
                if is_token_delimiter(ch) {
                    break;
                }
                j += ch.len_utf8();
            }
            // 去掉末尾常见的 ASCII 句末标点（如 `.` `,` `;`），但保留 `?` `/` `=` 等查询字符。
            while j > i && matches!(bytes[j - 1], b'.' | b',' | b';') {
                j -= 1;
            }
            if j > i + 8 {
                mask[i..j].fill(1);
                i = j;
                continue;
            }
        }

        // 2. JSON 对象片段：`{"..."}` 或 `{ "..."}`（验证为合法 JSON，不误伤普通花括号文本）。
        if bytes[i] == b'{' {
            let after = text[i + 1..].trim_start_matches([' ', '\t']);
            if after.starts_with('"') {
                if let Some(end) = find_valid_json_object_end(text, i) {
                    mask[i..end].fill(1);
                    i = end;
                    continue;
                }
            }
        }

        // 3. 含 `/` 的文件路径：以 ASCII 段或 `/`、`./`、`../`、`~/` 开头，或带 ASCII 文件扩展名。
        //    不误伤中文斜线并列词（如「日常/正式写法」「通过/失败」）。
        let at_token_start = i == 0
            || text[..i]
                .chars()
                .next_back()
                .is_some_and(is_token_delimiter);
        if at_token_start {
            let mut j = i;
            while j < bytes.len() {
                let ch = text[j..].chars().next().unwrap();
                if is_token_delimiter(ch) {
                    break;
                }
                j += ch.len_utf8();
            }
            let mut end = j;
            while end > i && matches!(bytes[end - 1], b'.' | b',' | b';' | b':' | b'!' | b'?') {
                end -= 1;
            }
            let token = &text[i..end];
            if let Some(slash) = token.find('/') {
                let head = &token[..slash];
                let tail = &token[slash + 1..];
                let starts_like_path =
                    (head.is_empty() && !tail.is_empty() && !tail.starts_with('/'))
                        || (is_valid_path_segment_ascii(head) && !tail.is_empty());
                if !tail.is_empty() && (starts_like_path || has_ascii_file_extension(token)) {
                    mask[i..end].fill(1);
                    i = end;
                    continue;
                }
            }
        }

        i += text[i..].chars().next().map_or(1, char::len_utf8);
    }
}

fn find_valid_json_object_end(text: &str, start: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let limit = bytes.len().min(start + 8192);
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    let mut i = start;
    while i < limit {
        let b = bytes[i];
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
        } else {
            match b {
                b'"' => in_string = true,
                b'{' => depth += 1,
                b'}' => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        let end = i + 1;
                        if serde_json::from_str::<Value>(&text[start..end]).is_ok() {
                            return Some(end);
                        }
                        return None;
                    }
                }
                b'\n' => return None,
                _ => {}
            }
        }
        i += 1;
    }
    None
}

fn is_generic_role_word(name: &str) -> bool {
    matches!(name, "统筹" | "成员")
}

fn is_explicit_member_slot(text: &str, start: usize, end: usize) -> bool {
    let before = text[..start].chars().next_back();
    let after = text[end..].chars().next();
    matches!(
        (before, after),
        (Some('「'), Some('」'))
            | (Some('『'), Some('』'))
            | (Some('"'), Some('"'))
            | (Some('\''), Some('\''))
            | (Some('（'), Some('）'))
    ) || matches!(before, Some('@'))
        || (text[..start].ends_with("- ") && matches!(after, Some('（' | '(' | '：' | ':')))
        || text[..start].ends_with("--to ")
}

fn mask_identifiers(text: &str, ctx: &TeamMaskContext, mask: &mut [u8]) {
    let mut verify_sorted: Vec<&str> = ctx
        .verify_names
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    verify_sorted.sort_by(|a, b| b.len().cmp(&a.len()));
    verify_sorted.dedup();
    for name in verify_sorted {
        mask_all_literal(text, name, mask);
    }

    let mut member_sorted: Vec<&str> = ctx
        .member_names
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    member_sorted.sort_by(|a, b| b.len().cmp(&a.len()));
    member_sorted.dedup();
    for name in member_sorted {
        let generic = is_generic_role_word(name);
        let mut pos = 0;
        while let Some(rel) = text[pos..].find(name) {
            let start = pos + rel;
            let end = start + name.len();
            if !generic || is_explicit_member_slot(text, start, end) {
                mask[start..end].fill(1);
            }
            pos = end;
        }
    }
}

/// 台湾标点转换（逐行对照 `app/lib/plugins/lang_convert/punctuation.dart`）。
pub fn taiwan_punctuation(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out: Vec<char> = Vec::with_capacity(chars.len());
    let mut open_double = 0usize;
    let mut open_single = 0usize;

    let at = |idx: usize| -> Option<char> { chars.get(idx).copied() };
    let quoted_chinese = |open: usize, close: char, before: Option<char>| -> bool {
        if is_cjk(before) || is_cjk(at(open + 1)) {
            return true;
        }
        let end = chars[open + 1..]
            .iter()
            .position(|&c| c == close)
            .map(|p| open + 1 + p);
        let inner = match end {
            Some(e) => &chars[open + 1..e],
            None => &chars[open + 1..],
        };
        inner.iter().copied().any(is_han) || end.is_some_and(|e| is_cjk(at(e + 1)))
    };

    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        let prev = out.last().copied();
        let next = at(i + 1);
        if c == '“' {
            if quoted_chinese(i, '”', prev) {
                out.push('「');
                open_double += 1;
                i += 1;
                continue;
            }
        } else if c == '”' {
            if open_double > 0 || is_cjk(prev) || is_cjk(next) {
                out.push('」');
                open_double = open_double.saturating_sub(1);
                i += 1;
                continue;
            }
        } else if c == '‘' {
            if quoted_chinese(i, '’', prev) {
                out.push('『');
                open_single += 1;
                i += 1;
                continue;
            }
        } else if c == '’' {
            if open_single > 0 || is_cjk(prev) {
                out.push('』');
                open_single = open_single.saturating_sub(1);
                i += 1;
                continue;
            }
        } else if (c == '·' || c == '・') && prev.is_some_and(is_han) && next.is_some_and(is_han)
        {
            out.push('‧');
            i += 1;
            continue;
        } else if c == '—' && next == Some('—') {
            out.push('─');
            out.push('─');
            i += 2;
            continue;
        } else if let Some(full) = full_width(c) {
            let is_line_end = |ch: Option<char>| matches!(ch, None | Some('\n' | '\r'));
            let is_space = |ch: Option<char>| matches!(ch, Some(' ' | '\t'));
            if (prev.is_some_and(is_han) || is_cjk_closing(prev))
                && (c != '.'
                    || is_line_end(next)
                    || is_space(next)
                    || is_cjk(next)
                    || matches!(next, Some('”' | '’')))
            {
                out.push(full);
                if is_space(next) && !is_line_end(at(i + 2)) && !is_space(at(i + 2)) {
                    i += 2;
                } else {
                    i += 1;
                }
                continue;
            }
        }
        out.push(c);
        i += 1;
    }

    out.into_iter().collect()
}

fn full_width(c: char) -> Option<char> {
    match c {
        ',' => Some('，'),
        '.' => Some('。'),
        '?' => Some('？'),
        '!' => Some('！'),
        ':' => Some('：'),
        ';' => Some('；'),
        _ => None,
    }
}

// ── 字典与引擎（逐行对照 app/lib/plugins/lang_convert/engine.dart） ──

#[derive(Debug, Clone)]
struct Trie<T> {
    words: HashMap<String, T>,
    reach: HashMap<char, usize>,
}

impl<T> Trie<T> {
    fn new() -> Self {
        Self {
            words: HashMap::new(),
            reach: HashMap::new(),
        }
    }

    fn set(&mut self, key: &str, value: T) {
        let mut chars = key.chars();
        let Some(first) = chars.next() else {
            return;
        };
        let len = 1 + chars.count();
        self.words.insert(key.to_string(), value);
        let slot = self.reach.entry(first).or_insert(0);
        if *slot < len {
            *slot = len;
        }
    }

    fn longest(&self, chars: &[char], start: usize) -> Option<(usize, &T)> {
        let first = *chars.get(start)?;
        let reach = *self.reach.get(&first)?;
        let end = chars.len().min(start + reach);
        let mut best = None;
        let mut buf = String::with_capacity(reach * 4);
        for (idx, &ch) in chars[start..end].iter().enumerate() {
            buf.push(ch);
            if let Some(value) = self.words.get(&buf) {
                best = Some((start + idx + 1, value));
            }
        }
        best
    }
}

#[derive(Deserialize)]
struct RawData {
    dicts: HashMap<String, String>,
    rules: RawRules,
}

#[derive(Deserialize)]
#[allow(non_snake_case)]
struct RawRules {
    TW_PHRASES_DROPPED: Vec<String>,
    TW_PHRASES_OPTIONAL: Vec<String>,
    TW_PHRASES_FORMAL: Vec<String>,
    ADDED_TERMS: Vec<[String; 2]>,
    OPTIONAL_TERMS: Vec<[String; 2]>,
    NOT_AT_CLAUSE_END: Vec<String>,
    GUARDS: Vec<String>,
    CHAR_PREFERENCES: HashMap<String, [String; 2]>,
    TAIWAN_MD_REQUIRED: Vec<(String, Vec<String>)>,
    TAIWAN_MD_SUGGESTED: Vec<(String, Vec<String>)>,
    TAIWAN_MD_EXCLUDED: Vec<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TwKind {
    Term,
    Optional,
    Formal,
    Variant,
}

struct TwRule {
    out: String,
    kind: TwKind,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OverrideKind {
    Added,
    Optional,
    Guard,
    TaiwanMd,
    TaiwanMdSuggested,
}

struct OverrideRule {
    kind: OverrideKind,
    out: Option<String>,
    more: Vec<String>,
}

struct StageOne {
    out: Vec<char>,
    tai: Vec<usize>,
}

const TELLTALE: &[char] = &[
    '么', '着', '于', '几', '面', '干', '里', '后', '只', '系', '松', '冲', '谷', '斗', '范', '余',
    '制', '复', '征', '志', '卷', '台', '板', '姜', '朴', '舍', '尸', '游', '凶', '郁', '签', '蒙',
    '胡', '须',
];

const SIMPLIFIED_IN_TAIWAN: &[char] = &[
    '着', '荐', '万', '别', '厂', '叶', '广', '确', '种', '适', '价', '党', '帘', '柜', '腊', '苹',
    '蜡', '虫',
];

fn is_clause_end(ch: char) -> bool {
    matches!(
        ch,
        '，' | '。' | '！' | '？' | '；' | '：' | '、' | '\n' | ',' | '.' | '!' | '?' | ';' | ':'
    )
}

fn split_dict(dict: &str) -> Vec<(&str, &str)> {
    if dict.is_empty() {
        return Vec::new();
    }
    dict.split('|')
        .filter_map(|line| {
            let space = line.find(' ')?;
            (space > 0).then(|| (&line[..space], &line[space + 1..]))
        })
        .collect()
}

struct ZhTwEngine {
    compat: HashMap<char, Vec<char>>,
    simplified_only: HashSet<char>,
    traditional_only: HashSet<char>,
    st_keys: HashSet<char>,
    traditional_chars: HashSet<char>,
    segmentation: Trie<()>,
    stage_one: Trie<String>,
    stage_two: Trie<TwRule>,
    variants: Trie<String>,
    overrides: Trie<OverrideRule>,
    not_at_end: HashSet<String>,
    char_preferences: HashMap<char, (char, char)>,
}

static ENGINE: OnceLock<Option<ZhTwEngine>> = OnceLock::new();

#[cfg(test)]
std::thread_local! {
    static TEST_ENGINE_LOOKUPS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// 僅供測試核對目前執行緒是否觸碰過語言轉換引擎（避免全域 `OnceLock` 受併發測試順序干擾）。
#[cfg(test)]
pub(crate) fn test_engine_lookups() -> usize {
    TEST_ENGINE_LOOKUPS.with(|count| count.get())
}

fn engine() -> Option<&'static ZhTwEngine> {
    #[cfg(test)]
    TEST_ENGINE_LOOKUPS.with(|count| count.set(count.get() + 1));
    ENGINE
        .get_or_init(|| match ZhTwEngine::load_from_gzip(COMPRESSED_DATA) {
            Ok(built) => Some(built),
            Err(err) => {
                crate::log_warn!("语言转换引擎加载失败，将保持原文不转换：{err}");
                None
            }
        })
        .as_ref()
}

impl ZhTwEngine {
    fn load_from_gzip(compressed: &[u8]) -> Result<Self, String> {
        let mut decoder = GzDecoder::new(compressed);
        let mut json = String::new();
        decoder
            .read_to_string(&mut json)
            .map_err(|err| format!("解压语言转换字典失败：{err}"))?;
        let raw: RawData =
            serde_json::from_str(&json).map_err(|err| format!("解析语言转换字典失败：{err}"))?;
        Ok(Self::build(raw))
    }

    fn build(d: RawData) -> Self {
        let dict = |name: &str| -> &str { d.dicts.get(name).map_or("", String::as_str) };

        let mut compat = HashMap::new();
        for (src, dst) in split_dict(dict("CJK_Compatibility_Ideographs")) {
            let mut chars = src.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                compat.insert(ch, dst.chars().collect());
            }
        }

        let mut traditional_chars = HashSet::new();
        for name in [
            "STCharacters",
            "STPhrases",
            "TWVariants",
            "TWVariantsPhrases",
            "TWPhrases",
        ] {
            for (_, target) in split_dict(dict(name)) {
                traditional_chars.extend(target.chars());
            }
        }

        let st_characters = split_dict(dict("STCharacters"));
        let mut st_keys = HashSet::new();
        for (key, _) in &st_characters {
            let mut chars = key.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                st_keys.insert(ch);
            }
        }
        let simplified_only: HashSet<char> = st_keys
            .iter()
            .copied()
            .filter(|ch| !traditional_chars.contains(ch))
            .collect();

        let mut traditional_only = HashSet::new();
        for (_, target) in &st_characters {
            for ch in target.chars() {
                if !st_keys.contains(&ch) {
                    traditional_only.insert(ch);
                }
            }
        }

        let mut segmentation = Trie::new();
        for name in ["STPhrases_GeneratedFromRegionalPhrases", "STPhrases"] {
            for (src, _) in split_dict(dict(name)) {
                segmentation.set(src, ());
            }
        }

        let mut stage_one = Trie::new();
        for name in [
            "STCharacters",
            "STPhrases_GeneratedFromRegionalPhrases",
            "STPhrases",
        ] {
            for (src, dst) in split_dict(dict(name)) {
                stage_one.set(src, dst.to_string());
            }
        }

        let dropped: HashSet<&str> = d
            .rules
            .TW_PHRASES_DROPPED
            .iter()
            .map(String::as_str)
            .collect();
        let optional: HashSet<&str> = d
            .rules
            .TW_PHRASES_OPTIONAL
            .iter()
            .map(String::as_str)
            .collect();
        let formal: HashSet<&str> = d
            .rules
            .TW_PHRASES_FORMAL
            .iter()
            .map(String::as_str)
            .collect();

        let mut stage_two = Trie::new();
        let group_names = ["TWPhrases", "TWVariantsPhrases", "TWVariants"];
        for (index, name) in group_names.iter().enumerate().rev() {
            for (src, dst) in split_dict(dict(name)) {
                if index > 0 {
                    stage_two.set(
                        src,
                        TwRule {
                            out: dst.to_string(),
                            kind: TwKind::Variant,
                        },
                    );
                } else if !dropped.contains(src) {
                    let kind = if optional.contains(src) {
                        TwKind::Optional
                    } else if formal.contains(src) {
                        TwKind::Formal
                    } else {
                        TwKind::Term
                    };
                    stage_two.set(
                        src,
                        TwRule {
                            out: dst.to_string(),
                            kind,
                        },
                    );
                }
            }
        }

        let mut variants = Trie::new();
        for name in ["TWVariants", "TWVariantsPhrases"] {
            for (src, dst) in split_dict(dict(name)) {
                variants.set(src, dst.to_string());
            }
        }

        let excluded: HashSet<&str> = d
            .rules
            .TAIWAN_MD_EXCLUDED
            .iter()
            .map(String::as_str)
            .collect();
        let mut overrides = Trie::new();
        for (key, words) in d.rules.TAIWAN_MD_SUGGESTED {
            if !excluded.contains(key.as_str()) && !words.is_empty() {
                overrides.set(
                    &key,
                    OverrideRule {
                        kind: OverrideKind::TaiwanMdSuggested,
                        out: Some(words[0].clone()),
                        more: words[1..].to_vec(),
                    },
                );
            }
        }
        for (key, words) in d.rules.TAIWAN_MD_REQUIRED {
            if !excluded.contains(key.as_str()) && !words.is_empty() {
                overrides.set(
                    &key,
                    OverrideRule {
                        kind: OverrideKind::TaiwanMd,
                        out: Some(words[0].clone()),
                        more: words[1..].to_vec(),
                    },
                );
            }
        }
        for key in d.rules.GUARDS {
            overrides.set(
                &key,
                OverrideRule {
                    kind: OverrideKind::Guard,
                    out: None,
                    more: Vec::new(),
                },
            );
        }
        for [key, out] in d.rules.OPTIONAL_TERMS {
            overrides.set(
                &key,
                OverrideRule {
                    kind: OverrideKind::Optional,
                    out: Some(out),
                    more: Vec::new(),
                },
            );
        }
        for [key, out] in d.rules.ADDED_TERMS {
            overrides.set(
                &key,
                OverrideRule {
                    kind: OverrideKind::Added,
                    out: Some(out),
                    more: Vec::new(),
                },
            );
        }

        let not_at_end: HashSet<String> = d.rules.NOT_AT_CLAUSE_END.into_iter().collect();

        let mut char_preferences = HashMap::new();
        for (k, [from, to]) in d.rules.CHAR_PREFERENCES {
            if let (Some(kc), Some(fc), Some(tc)) =
                (k.chars().next(), from.chars().next(), to.chars().next())
            {
                char_preferences.insert(kc, (fc, tc));
            }
        }

        Self {
            compat,
            simplified_only,
            traditional_only,
            st_keys,
            traditional_chars,
            segmentation,
            stage_one,
            stage_two,
            variants,
            overrides,
            not_at_end,
            char_preferences,
        }
    }

    fn is_simplified_char(&self, ch: char) -> bool {
        self.simplified_only.contains(&ch) || SIMPLIFIED_IN_TAIWAN.contains(&ch)
    }

    fn is_shared(&self, ch: char) -> bool {
        self.st_keys.contains(&ch)
            && self.traditional_chars.contains(&ch)
            && !SIMPLIFIED_IN_TAIWAN.contains(&ch)
    }

    fn leans_simplified(&self, text: &str) -> bool {
        let mut balance = 0isize;
        for ch in text.chars() {
            if self.is_simplified_char(ch) {
                balance += 1;
            } else if self.traditional_only.contains(&ch) {
                balance -= 1;
            }
        }
        balance > 0
    }

    fn norm_chars(&self, chars: &[char]) -> Vec<char> {
        let mut norm = Vec::with_capacity(chars.len());
        for &c in chars {
            if let Some(rep) = self.compat.get(&c) {
                norm.extend_from_slice(rep);
            } else {
                norm.push(c);
            }
        }
        norm
    }

    fn replace_all(&self, trie: &Trie<String>, chars: &[char]) -> String {
        let mut out = String::with_capacity(chars.len() * 3);
        let mut i = 0;
        while i < chars.len() {
            if let Some((end, value)) = trie.longest(chars, i) {
                out.push_str(value);
                i = end;
            } else {
                out.push(chars[i]);
                i += 1;
            }
        }
        out
    }

    fn segment(&self, chars: &[char]) -> Vec<(usize, usize)> {
        let mut segments = Vec::new();
        let mut unmatched: Option<usize> = None;
        let mut i = 0;
        while i < chars.len() {
            if let Some((end, _)) = self.segmentation.longest(chars, i) {
                if let Some(start) = unmatched.take() {
                    segments.push((start, i));
                }
                segments.push((i, end));
                i = end;
            } else {
                if unmatched.is_none() {
                    unmatched = Some(i);
                }
                i += 1;
            }
        }
        if let Some(start) = unmatched {
            segments.push((start, chars.len()));
        }
        segments
    }

    fn stage_one_of(&self, norm: &[char]) -> Vec<StageOne> {
        let mut parts = Vec::new();
        let mut i = 0;
        while i < norm.len() {
            let (to, mut out) = match self.stage_one.longest(norm, i) {
                Some((end, val)) => (end, val.chars().collect::<Vec<_>>()),
                None => (i + 1, vec![norm[i]]),
            };
            let mut tai = Vec::new();
            if out.len() == to - i {
                for (k, ch) in out.iter_mut().enumerate() {
                    let source = norm[i + k];
                    if let Some(&(expected, preferred)) = self.char_preferences.get(&source) {
                        if *ch == expected {
                            *ch = preferred;
                        }
                    }
                    if source == '台' && *ch == '臺' {
                        tai.push(k);
                    }
                }
            }
            parts.push(StageOne { out, tai });
            i = to;
        }
        parts
    }

    fn tai_positions(parts: &[StageOne]) -> HashSet<usize> {
        let mut positions = HashSet::new();
        let mut offset = 0;
        for part in parts {
            for &k in &part.tai {
                positions.insert(offset + k);
            }
            offset += part.out.len();
        }
        positions
    }

    fn style_tai(chunk: &mut [char], from: usize, tai_at: &HashSet<usize>, style: ZhTwStyle) {
        if style != ZhTwStyle::Everyday {
            return;
        }
        for (k, ch) in chunk.iter_mut().enumerate() {
            if *ch == '臺' && tai_at.contains(&(from + k)) {
                *ch = '台';
            }
        }
    }

    fn script_of(&self, chars: &[char], style: ZhTwStyle) -> String {
        let norm = self.norm_chars(chars);
        let mut out = String::with_capacity(chars.len() * 3);
        for (s, e) in self.segment(&norm) {
            let one = self.stage_one_of(&norm[s..e]);
            let tai_at = Self::tai_positions(&one);
            let flat: Vec<char> = one.iter().flat_map(|p| p.out.iter().copied()).collect();
            let mut script: Vec<char> = self.replace_all(&self.variants, &flat).chars().collect();
            if script.len() == flat.len() {
                Self::style_tai(&mut script, 0, &tai_at, style);
            }
            out.extend(script);
        }
        out
    }

    fn opencc_text(&self, chars: &[char], style: ZhTwStyle) -> String {
        let norm = self.norm_chars(chars);
        let mut out = String::with_capacity(chars.len() * 3);
        for (s, e) in self.segment(&norm) {
            let one = self.stage_one_of(&norm[s..e]);
            let tai_at = Self::tai_positions(&one);
            let flat: Vec<char> = one.iter().flat_map(|p| p.out.iter().copied()).collect();

            let mut k = 0;
            while k < flat.len() {
                let (end, rule) = match self.stage_two.longest(&flat, k) {
                    Some((end, rule)) => (end, Some(rule)),
                    None => (k + 1, None),
                };
                let raw = &flat[k..end];
                let mut script_chars: Vec<char> =
                    self.replace_all(&self.variants, raw).chars().collect();
                if script_chars.len() == raw.len() {
                    Self::style_tai(&mut script_chars, k, &tai_at, style);
                }
                match rule {
                    None => {
                        let mut plain = raw.to_vec();
                        Self::style_tai(&mut plain, k, &tai_at, style);
                        out.extend(plain);
                    }
                    Some(r) if r.kind == TwKind::Variant => {
                        let mut plain: Vec<char> = r.out.chars().collect();
                        if plain.len() == raw.len() {
                            Self::style_tai(&mut plain, k, &tai_at, style);
                        }
                        out.extend(plain);
                    }
                    Some(r) if r.kind == TwKind::Term => out.push_str(&r.out),
                    Some(r) if r.kind == TwKind::Optional => out.extend(script_chars),
                    Some(r) => {
                        if style == ZhTwStyle::Formal {
                            out.push_str(&r.out);
                        } else {
                            out.extend(script_chars);
                        }
                    }
                }
                k = end;
            }
        }
        out
    }

    fn phrase_spans(&self, chars: &[char]) -> Vec<(usize, usize)> {
        let norm = self.norm_chars(chars);
        let mut spans = Vec::new();
        let mut i = 0;
        while i < norm.len() {
            if let Some((end, _)) = self.segmentation.longest(&norm, i) {
                if end - i > 1 {
                    spans.push((i, end));
                    i = end;
                    continue;
                }
            }
            i += 1;
        }
        spans
    }

    fn convert_span(
        &self,
        chars: &[char],
        style: ZhTwStyle,
        personal: Option<&Trie<String>>,
    ) -> String {
        let spans = self.phrase_spans(chars);
        let cuts = |from: usize, to: usize| {
            spans
                .iter()
                .any(|&(a, b)| (a < from && from < b) || (a < to && to < b))
        };

        let mut out = String::with_capacity(chars.len() * 3);
        let mut gap = 0usize;
        let mut i = 0usize;
        while i < chars.len() {
            let mine = personal.and_then(|t| t.longest(chars, i));
            let mut rule = self
                .overrides
                .longest(chars, i)
                .map(|(end, r)| (end, r.kind, r.out.as_deref(), r.more.as_slice()));
            if let Some((end, kind, _, _)) = rule {
                if kind != OverrideKind::Guard && cuts(i, end) {
                    rule = None;
                }
            }
            if let Some((end, _, _, _)) = rule {
                let word: String = chars[i..end].iter().collect();
                let next_is_han = chars.get(end).copied().is_some_and(is_han);
                if self.not_at_end.contains(&word) && !next_is_han {
                    rule = Some((end, OverrideKind::Guard, None, &[]));
                }
            }

            enum Hit<'a> {
                Personal(usize, &'a str),
                Rule(usize, OverrideKind, Option<&'a str>, &'a [String]),
            }

            let hit = match (mine, rule) {
                (Some((me, mv)), Some((re, rk, ro, rm))) => {
                    if me >= re {
                        Some(Hit::Personal(me, mv.as_str()))
                    } else {
                        Some(Hit::Rule(re, rk, ro, rm))
                    }
                }
                (Some((me, mv)), None) => Some(Hit::Personal(me, mv.as_str())),
                (None, Some((re, rk, ro, rm))) => Some(Hit::Rule(re, rk, ro, rm)),
                (None, None) => None,
            };

            let Some(hit) = hit else {
                i += 1;
                continue;
            };

            if i > gap {
                out.push_str(&self.opencc_text(&chars[gap..i], style));
            }
            let end = match hit {
                Hit::Personal(end, val) => {
                    out.push_str(val);
                    end
                }
                Hit::Rule(end, kind, val, more) => {
                    let src = &chars[i..end];
                    match kind {
                        OverrideKind::Guard | OverrideKind::Optional => {
                            out.push_str(&self.script_of(src, style));
                        }
                        OverrideKind::Added => {
                            if let Some(v) = val {
                                out.push_str(v);
                            } else {
                                out.push_str(&self.script_of(src, style));
                            }
                        }
                        OverrideKind::TaiwanMd => {
                            let base = self.opencc_text(src, style);
                            let in_theirs =
                                val.is_some_and(|v| v == base) || more.iter().any(|m| m == &base);
                            if in_theirs {
                                out.push_str(&base);
                            } else if let Some(v) = val {
                                out.push_str(v);
                            } else {
                                out.push_str(&base);
                            }
                        }
                        OverrideKind::TaiwanMdSuggested => {
                            out.push_str(&self.opencc_text(src, style));
                        }
                    }
                    end
                }
            };
            i = end;
            gap = end;
        }
        if chars.len() > gap {
            out.push_str(&self.opencc_text(&chars[gap..], style));
        }
        out
    }

    fn simplified_evidence(&self, chars: &[char]) -> usize {
        let mut count = 0;
        let mut i = 0;
        while i < chars.len() {
            if self.simplified_only.contains(&chars[i]) {
                count += 1;
                i += 1;
                continue;
            }
            if let Some((end, value)) = self.stage_one.longest(chars, i) {
                if end - i > 1 {
                    let val_chars: Vec<char> = value.chars().collect();
                    let out: Vec<char> = self
                        .replace_all(&self.variants, &val_chars)
                        .chars()
                        .collect();
                    let mut evidence = chars[i + 1..end]
                        .iter()
                        .any(|ch| self.simplified_only.contains(ch));
                    if !evidence && out.len() == end - i {
                        for (k, &och) in out.iter().enumerate() {
                            let ch = chars[i + k];
                            if (TELLTALE.contains(&ch) || SIMPLIFIED_IN_TAIWAN.contains(&ch))
                                && och != ch
                            {
                                evidence = true;
                                break;
                            }
                        }
                    }
                    if evidence {
                        count += 1;
                    }
                    i = end;
                    continue;
                }
            }
            if SIMPLIFIED_IN_TAIWAN.contains(&chars[i]) {
                count += 1;
            }
            i += 1;
        }
        count
    }

    fn convert(
        &self,
        text: &str,
        style: ZhTwStyle,
        assume_simplified: Option<bool>,
        personal: Option<&Trie<String>>,
    ) -> String {
        let chars: Vec<char> = text.chars().collect();
        let simplified_count = self.simplified_evidence(&chars);
        let traditional_count = chars
            .iter()
            .filter(|ch| self.traditional_only.contains(ch))
            .count();
        let mostly_simplified = assume_simplified.unwrap_or(simplified_count > traditional_count);
        if simplified_count == 0 && assume_simplified != Some(true) {
            return text.to_string();
        }

        let mut out = String::with_capacity(text.len());
        let mut start = 0usize;
        for i in 0..=chars.len() {
            if i < chars.len() && !is_clause_end(chars[i]) {
                continue;
            }
            let end = (i + 1).min(chars.len());
            if end <= start {
                start = end;
                continue;
            }
            let clause = &chars[start..end];
            let has_s = self.simplified_evidence(clause) > 0;
            let has_t = clause.iter().any(|ch| self.traditional_only.contains(ch));
            if has_s && has_t {
                let is_trad = |idx: isize| -> bool {
                    idx >= 0
                        && (idx as usize) < clause.len()
                        && self.traditional_only.contains(&clause[idx as usize])
                };
                let fixed: Vec<bool> = (0..clause.len())
                    .map(|k| {
                        self.traditional_only.contains(&clause[k])
                            || (self.is_shared(clause[k])
                                && (is_trad(k as isize - 1) || is_trad(k as isize + 1)))
                    })
                    .collect();
                let mut run_start = 0usize;
                for k in 0..=clause.len() {
                    if k < clause.len() && fixed[k] == fixed[run_start] {
                        continue;
                    }
                    let run = &clause[run_start..k];
                    if !fixed[run_start] && self.simplified_evidence(run) > 0 {
                        out.push_str(&self.convert_span(run, style, personal));
                    } else {
                        out.extend(run);
                    }
                    run_start = k;
                }
            } else if has_s || (!has_t && mostly_simplified) {
                out.push_str(&self.convert_span(clause, style, personal));
            } else {
                out.extend(clause);
            }
            start = end;
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn conv(text: &str) -> String {
        engine()
            .expect("built-in zhtw engine")
            .convert(text, ZhTwStyle::Everyday, None, None)
    }

    #[test]
    fn parity_with_dart_engine_core_cases() {
        assert_eq!(conv("这个问题是什么"), "這個問題是什麼");
        for (s, tw) in [
            ("什么", "什麼"),
            ("怎么样", "怎麼樣"),
            ("那么", "那麼"),
            ("几个", "幾個"),
            ("出租车", "計程車"),
            ("于是", "於是"),
            ("看着", "看著"),
            ("着急", "著急"),
        ] {
            assert_eq!(conv(s), tw, "{s}");
        }
        for keep in ["老么", "么女", "茶几", "于丹", "老么在看著", "我們這麼做"] {
            assert_eq!(conv(keep), keep);
        }
        assert_eq!(conv("你需要什么权限我给你"), "你需要什麼權限我給你");
        assert_eq!(
            conv("app有好多任务失败的通知，特别难看"),
            "app有好多任務失敗的通知，特別難看"
        );
        assert_eq!(
            conv("可以只处理官网订阅的认证类型"),
            "可以只處理官網訂閱的認證類型"
        );
        assert_eq!(conv("我的这台服务器"), "我的這台伺服器");
    }

    #[test]
    fn preserves_traditional_and_converts_mixed_clauses() {
        let eng = engine().expect("built-in zhtw engine");
        for text in [
            "這個項目很重要，請把權限給我",
            "干擾和若干問題",
            "我們在台灣，這台伺服器",
            "支持你的決定，文件放在桌面",
            "皇后住在後宮",
            "了解詳情",
            "快捷鍵已被占用",
        ] {
            assert_eq!(conv(text), text);
            assert_eq!(eng.convert(text, ZhTwStyle::Formal, None, None), text);
        }
        assert_eq!(conv("這個项目的代码有问题"), "這個專案的程式碼有問題");
        assert_eq!(conv("這個项目的干擾"), "這個專案的干擾");
        assert_eq!(conv("保存"), "保存");
        assert_eq!(
            eng.convert("保存", ZhTwStyle::Everyday, Some(true), None),
            "儲存"
        );
        assert_eq!(
            eng.convert("刷新", ZhTwStyle::Everyday, Some(true), None),
            "重新整理"
        );
    }

    #[test]
    fn parity_with_taiwan_terms_and_formal_style() {
        let eng = engine().expect("built-in zhtw engine");
        assert_eq!(
            conv("这个函数的参数类型不对，抛出异常了"),
            "這個函式的參數型別不對，拋出例外了"
        );
        assert_eq!(
            conv("用户反馈说请求超时，返回值是空的"),
            "使用者回饋說請求逾時，回傳值是空的"
        );
        assert_eq!(conv("在终端里运行"), "在終端機裡執行");
        assert_eq!(conv("打包以后推送到远程仓库"), "打包以後推送到遠端倉庫");
        assert_eq!(
            eng.convert("我的这台服务器", ZhTwStyle::Formal, None, None),
            "我的這臺伺服器"
        );
    }

    #[test]
    fn personal_dict_and_draft_code_mask_and_punctuation() {
        let mut settings = LangConvertSettings::default();
        settings
            .personal
            .insert("服务器".to_string(), "主機".to_string());
        let cfg = LangConvertConfig::from_settings(&settings);
        let input = "重启“服务器”后运行 `team report --status done`，查看 @src/配置.rs 和 .tap-code/uploads/标注.png。\n```bash\n# 这是注释\necho 简体\n```\n最后确认。";
        let out = convert_draft(input, &cfg);
        assert!(out.contains("重新啟動「主機」後執行 `team report --status done`"));
        assert!(out.contains("@src/配置.rs"));
        assert!(out.contains(".tap-code/uploads/标注.png"));
        assert!(out.contains("# 这是注释\necho 简体"));
        assert!(out.ends_with("最後確認。"));
    }

    #[test]
    fn code_mask_handles_tilde_and_longer_backtick_fences() {
        let cfg = LangConvertConfig::everyday();
        let tilde = "说明：\n~~~\n断言失败：保存设置\n~~~\n重启服务器。";
        let out = convert_draft(tilde, &cfg);
        assert_eq!(
            out,
            "說明：\n~~~\n断言失败：保存设置\n~~~\n重新啟動伺服器。"
        );

        let nested = "日志：\n````\n```\n断言失败：网络错误\n```\n````\n重启服务器。";
        let out_nested = convert_draft(nested, &cfg);
        assert_eq!(
            out_nested,
            "日誌：\n````\n```\n断言失败：网络错误\n```\n````\n重新啟動伺服器。"
        );

        let indented = "1. 日志：\n   ~~~\n   断言失败：保存设置\n   ~~~\n   重启服务器。";
        let out_indented = convert_draft(indented, &cfg);
        assert_eq!(
            out_indented,
            "1. 日誌：\n   ~~~\n   断言失败：保存设置\n   ~~~\n   重新啟動伺服器。"
        );

        let inline_triple = "请检查 ```保存设置``` 与重启服务器。";
        let out_inline = convert_draft(inline_triple, &cfg);
        assert_eq!(out_inline, "請檢查 ```保存设置``` 與重新啟動伺服器。");
    }

    #[test]
    fn shared_fixture_cases_match_draft_and_team_conversion() {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Fixture {
            draft_cases: Vec<DraftCase>,
            team_cases: Vec<TeamCase>,
        }
        #[derive(Deserialize)]
        struct DraftCase {
            name: String,
            style: Option<String>,
            #[serde(default)]
            personal: HashMap<String, String>,
            input: String,
            expected: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct TeamCase {
            name: String,
            style: Option<String>,
            #[serde(default)]
            personal: HashMap<String, String>,
            #[serde(default)]
            member_names: Vec<String>,
            #[serde(default)]
            verify_names: Vec<String>,
            input: String,
            expected: String,
        }

        let fixture: Fixture = serde_json::from_str(include_str!(
            "../../app/test/fixtures/lang_convert_cases.json"
        ))
        .expect("parse shared lang_convert_cases.json");
        assert!(!fixture.draft_cases.is_empty());
        assert!(!fixture.team_cases.is_empty());
        assert!(fixture
            .draft_cases
            .iter()
            .any(|c| c.name == "draft_known_limitation_unmasked_path_url_json"));
        assert!(fixture
            .draft_cases
            .iter()
            .any(|c| c.name == "guards_keep_tongguo_for_acceptance_and_review"));

        let build_cfg = |style: Option<&str>, personal: HashMap<String, String>| {
            let settings = LangConvertSettings {
                taiwan: true,
                style: if style == Some("formal") {
                    ZhTwStyle::Formal
                } else {
                    ZhTwStyle::Everyday
                },
                convert_on_send: HashMap::new(),
                personal,
            };
            LangConvertConfig::from_settings(&settings)
        };

        for case in fixture.draft_cases {
            let cfg = build_cfg(case.style.as_deref(), case.personal);
            assert_eq!(
                convert_draft(&case.input, &cfg),
                case.expected,
                "draftCases[{}]",
                case.name
            );
        }

        for case in fixture.team_cases {
            let cfg = build_cfg(case.style.as_deref(), case.personal);
            let ctx = TeamMaskContext {
                member_names: case.member_names,
                verify_names: case.verify_names,
            };
            assert_eq!(
                convert_team_text(&case.input, &cfg, &ctx),
                case.expected,
                "teamCases[{}]",
                case.name
            );
        }
    }

    #[test]
    fn engine_load_failure_falls_back_to_original_without_panic() {
        let bad_gzip = ZhTwEngine::load_from_gzip(b"not-valid-gzip-bytes");
        assert!(bad_gzip.is_err());

        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        std::io::Write::write_all(&mut encoder, b"{\"broken\":true}").unwrap();
        let bad_json_gz = encoder.finish().unwrap();
        let bad_json = ZhTwEngine::load_from_gzip(&bad_json_gz);
        assert!(bad_json.is_err());

        let cfg = LangConvertConfig::everyday();
        let input = "重启服务器后检查网络。";
        let mask = vec![0u8; input.len()];
        assert_eq!(convert_with_engine(None, input, &cfg, &mask), input);
    }

    #[test]
    fn guards_preserve_tongguo_in_team_acceptance_and_review_phrases() {
        let cfg = LangConvertConfig::everyday();
        let ctx = TeamMaskContext::default();
        assert_eq!(
            convert_team_text(
                "结论与改动的文件数会自动发给你（以【Tap-Code 团队通知】开头）；验收通过时用 team report --task <编号> --status done。",
                &cfg,
                &ctx
            ),
            "結論與改動的檔案數會自動發給你（以【Tap-Code 团队通知】開頭）；驗收通過時用 team report --task <编号> --status done。"
        );
        assert_eq!(
            convert_team_text(
                "- 检查结果，验收通过时运行上面的命令将任务标为完成；需要返工或继续时用 team assign 分派新的任务。",
                &cfg,
                &ctx
            ),
            "- 檢查結果，驗收通過時執行上面的命令將任務標為完成；需要返工或繼續時用 team assign 分派新的任務。"
        );
        assert_eq!(conv("验收通过时"), "驗收通過時");
        assert_eq!(conv("审查通过时"), "審查通過時");
        assert_eq!(conv("评审通过后"), "評審通過後");
        assert_eq!(conv("请仅通过评价命令提交"), "請僅透過評價命令提交");
    }

    #[test]
    fn parse_settings_respects_pair_style_convert_on_send_and_personal() {
        let raw = json!({
            "pair": "{\"from\":\"cn\",\"to\":\"tw\"}",
            "style": "formal",
            "convertOnSend": "{\"claude\":true,\"codex\":false,\"shell\":true}",
            "personal": "[[\"服务器\",\"主機\"]]"
        });
        let parsed = parse_settings(raw.as_object());
        assert!(parsed.taiwan);
        assert_eq!(parsed.style, ZhTwStyle::Formal);
        assert!(parsed.should_convert("claude"));
        assert!(!parsed.should_convert("codex"));
        assert!(!parsed.should_convert("shell"));
        assert_eq!(
            parsed.personal.get("服务器").map(String::as_str),
            Some("主機")
        );

        let other_pair = json!({
            "pair": "{\"from\":\"tw\",\"to\":\"cn\"}",
            "convertOnSend": "{\"claude\":true}"
        });
        let parsed_other = parse_settings(other_pair.as_object());
        assert!(!parsed_other.taiwan);
        assert!(!parsed_other.should_convert("claude"));
    }

    #[test]
    fn fold_for_match_equates_simplified_and_traditional_member_names() {
        assert_eq!(fold_for_match("后端主力"), fold_for_match("後端主力"));
        assert_eq!(fold_for_match("前端开发"), fold_for_match("前端開發"));
        assert_eq!(fold_for_match("Frontend"), fold_for_match("frontend"));

        let mut formal_settings = LangConvertSettings {
            style: ZhTwStyle::Formal,
            ..Default::default()
        };
        formal_settings
            .personal
            .insert("服务器".to_string(), "主機".to_string());
        let cfg = LangConvertConfig::from_settings(&formal_settings);
        assert_eq!(
            fold_for_match_with("后台开发", Some(&cfg)),
            fold_for_match_with("後臺開發", Some(&cfg))
        );
        assert_eq!(
            fold_for_match_with("服务器组", Some(&cfg)),
            fold_for_match_with("主機組", Some(&cfg))
        );
    }

    #[test]
    fn mask_structural_headers_protects_all_plain_and_legacy_headers() {
        use crate::teams::headers;

        let cfg = LangConvertConfig::everyday();
        let ctx = TeamMaskContext {
            member_names: vec![],
            verify_names: vec!["后端测试".into()],
        };
        for &head in headers::ALL_PLAIN {
            let input = format!("{head}请查看服务器日志与文件说明。");
            let out = convert_team_text(&input, &cfg, &ctx);
            assert!(
                out.starts_with(head),
                "新版标头 {head} 应保持简体原样，实际：{out}"
            );
            assert!(
                out.contains("請檢視") || out.contains("伺服器") || out.contains("檔案"),
                "标头后的正文应正常转为繁体：{out}"
            );
        }
        // 新旧两套直接验证结果标头均保护紧随其后的验证名称，正文转为繁体。
        let new_verify = convert_team_text(
            "【验证结果】后端测试 · 失败 · 用时 3 分钟\n请查看服务器日志",
            &cfg,
            &ctx,
        );
        assert!(
            new_verify.starts_with("【验证结果】后端测试 · 失敗 · 用時 3 分鐘"),
            "{new_verify}"
        );
        let old_verify = convert_team_text(
            "【Tap-Code 验证结果】后端测试 · 失败 · 用时 3 分钟\n请查看服务器日志",
            &cfg,
            &ctx,
        );
        assert!(
            old_verify.starts_with("【Tap-Code 验证结果】后端测试 · 失敗 · 用時 3 分鐘"),
            "{old_verify}"
        );
        // 行内提及新标头（例如统筹说明里「以【团队通知】开头」）与旧标头一样受保护。
        let mention = convert_team_text("结论会自动发给你（以【团队通知】开头）。", &cfg, &ctx);
        assert!(mention.contains("【团队通知】"), "{mention}");
        assert!(mention.contains("結論"), "{mention}");
    }
}
