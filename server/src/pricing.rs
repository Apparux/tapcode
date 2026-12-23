//! 依 API 標價估算一則回覆的費用（美元）。訂閱方案實際不按 token 收費，這是「換算成 API 會花多少」。
//!
//! 內置的價格表（每百萬 token）：
//! - Claude：Anthropic 官方 Claude API 文件的模型價格表。快取寫入 5 分鐘為輸入價 1.25 倍、
//!   1 小時為 2 倍；快取讀取一般為 0.1 倍，Claude Opus 5.5、Sonnet 5.5 為 0.05 倍，Claude Fable 5.1、5.2 為
//!   0.025 倍；快速模式為標準價 2 倍；Claude Haiku 5.5 提示超過 10 萬 token 改用較高的一檔。
//! - OpenAI（Codex，或經代理改走 OpenAI 模型的 Claude Code）：OpenAI 官方價格頁標準檔（輸入 ≤272K），
//!   OpenAI 不另收快取寫入，寫入以輸入價計。
//! - Google Gemini（Antigravity CLI）：Google Gemini API 標價，快取寫入以輸入價計。
//!
//! 價格會變：使用者在「设置 → 执行机器 → 模型价格」按同步時，從公開的價格表取一份存在資料目錄
//! （見 `synced.rs`），同一個模型兩邊都有時照同步的那一份；沒同步過、或同步的表裡沒有的模型照內置的。
//! 查不到價格的模型不計費用，報表會標示費用不完整。改了內置的表要一併改 `synced::BUILTIN_DATE`
//! （頁面寫給使用者看的核對日期）。

mod synced;

pub use synced::{open, reset, spawn_auto_sync, status, sync, update, Patch, Table, BUILTIN_DATE};
pub(crate) async fn changed(state: &std::sync::Arc<crate::AppState>) -> anyhow::Result<()> {
    let state = state.clone();
    tokio::task::spawn_blocking(move || {
        state.usage.clear();
        state.sessions.prices_changed()
    })
    .await?
}

/// 每百萬 token 的價格。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Price {
    pub input: f64,
    pub output: f64,
    pub cache_read: f64,
    pub cache_write_5m: f64,
    pub cache_write_1h: f64,
}

/// 一個模型的價格：一般的那一檔，以及提示超過某個長度時整個請求改用的較高一檔。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rate {
    pub base: Price,
    /// （提示超過幾個 token、那一檔的價格）。
    pub long: Option<(u64, Price)>,
}

/// 一則回覆的用量（`input` 不含快取）。
#[derive(Debug, Clone, Copy, Default)]
pub struct Usage {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write_5m: u64,
    pub cache_write_1h: u64,
    /// Claude 的快速模式（`usage.speed == "fast"`）。
    pub fast: bool,
}

const fn claude(input: f64, output: f64, read: f64) -> Price {
    Price {
        input,
        output,
        cache_read: read,
        cache_write_5m: input * 1.25,
        cache_write_1h: input * 2.0,
    }
}

const fn openai(input: f64, cached: f64, output: f64) -> Price {
    Price {
        input,
        output,
        cache_read: cached,
        cache_write_5m: input,
        cache_write_1h: input,
    }
}

const fn gemini(input: f64, cached: f64, output: f64) -> Price {
    Price {
        input,
        output,
        cache_read: cached,
        cache_write_5m: input,
        cache_write_1h: input,
    }
}

/// 模型 ID 前綴 → 價格。比對時取最長的前綴，所以 `claude-opus-5-5` 不會被當成 `claude-opus-5`。
const TABLE: &[(&str, Price)] = &[
    ("claude-fable-5-2", claude(8.0, 40.0, 0.2)),
    ("claude-mythos-5-2", claude(8.0, 40.0, 0.2)),
    ("claude-fable-5-1", claude(10.0, 50.0, 0.25)),
    ("claude-mythos-5-1", claude(10.0, 50.0, 0.25)),
    ("claude-fable-5", claude(10.0, 50.0, 1.0)),
    ("claude-mythos-5", claude(10.0, 50.0, 1.0)),
    ("claude-opus-5-5", claude(4.0, 20.0, 0.2)),
    ("claude-opus-5", claude(5.0, 25.0, 0.5)),
    ("claude-opus-4-8", claude(5.0, 25.0, 0.5)),
    ("claude-opus-4-7", claude(5.0, 25.0, 0.5)),
    ("claude-opus-4-6", claude(5.0, 25.0, 0.5)),
    ("claude-sonnet-5-5", claude(2.0, 10.0, 0.1)),
    ("claude-sonnet-5", claude(2.0, 10.0, 0.2)),
    ("claude-sonnet-4-6", claude(3.0, 15.0, 0.3)),
    ("claude-haiku-5-5", claude(0.1, 0.5, 0.01)),
    ("claude-haiku-4-5", claude(1.0, 5.0, 0.1)),
    ("gpt-6.1-sol", openai(2.0, 0.1, 10.0)),
    ("gpt-6-astra", openai(10.0, 1.0, 50.0)),
    ("gpt-6-luna", openai(0.1, 0.01, 0.5)),
    ("gpt-6-sol", openai(2.0, 0.2, 10.0)),
    ("gpt-5.6-cyber", openai(12.5, 1.25, 75.0)),
    ("gpt-5.6-sol", openai(4.0, 0.4, 20.0)),
    ("gpt-5.6-terra", openai(2.0, 0.2, 12.0)),
    ("gpt-5.6-luna", openai(0.2, 0.02, 1.2)),
    ("gpt-5.5-cyber", openai(12.5, 1.25, 75.0)),
    ("gpt-5.5", openai(5.0, 0.5, 30.0)),
    ("gpt-5.4-mini", openai(0.75, 0.075, 4.5)),
    ("gpt-5.4-nano", openai(0.2, 0.02, 1.25)),
    ("gpt-5.4", openai(2.5, 0.25, 15.0)),
    ("gpt-5.2", openai(1.75, 0.175, 14.0)),
    ("gpt-5.1", openai(1.25, 0.125, 10.0)),
    ("gpt-5-mini", openai(0.25, 0.025, 2.0)),
    ("gpt-5-nano", openai(0.05, 0.005, 0.4)),
    ("gpt-5", openai(1.25, 0.125, 10.0)),
    ("gemini-4-neon", gemini(3.0, 0.15, 15.0)),
    ("gemini-4-carbon", gemini(2.0, 0.2, 10.0)),
    ("gemini-4-argon", gemini(2.0, 0.2, 10.0)),
    ("gemini-4-hydrogen", gemini(1.5, 0.15, 7.5)),
    ("gemini-3.8-flash", gemini(0.75, 0.075, 3.75)),
    ("gemini-3.7-flash", gemini(0.75, 0.075, 3.75)),
    ("gemini-3.6-flash", gemini(0.75, 0.075, 3.75)),
    ("gemini-3.1-pro", gemini(2.0, 0.2, 12.0)),
    ("gemini-2.5-pro", gemini(1.25, 0.125, 10.0)),
    ("gemini-2.5-flash", gemini(0.3, 0.03, 2.5)),
];

/// Claude Haiku 5.5 提示超過 10 萬 token 時的價格。
const HAIKU_5_5_LONG: Price = claude(0.5, 2.5, 0.05);

/// 模型 ID 去掉經代理、雲端平台轉送時加在前面的路由：`sub2/gpt-6.1-sol`（自訂的 Codex 供應者）、
/// `openai/gpt-5.5`、`us.anthropic.claude-opus-5-5-…`（Bedrock）都只看後面的模型名稱。
pub fn bare_model(model: &str) -> &str {
    let tail = model.rsplit('/').next().unwrap_or(model);
    ["claude-", "gpt-", "gemini-"]
        .iter()
        .filter_map(|family| tail.find(family))
        .min()
        .map_or(tail, |at| &tail[at..])
}

/// 比對用的模型名稱：小寫、去掉前面的路由與 `[1m]` 等後綴。
fn normal(model: &str) -> String {
    let model = model.trim().to_ascii_lowercase();
    let model = bare_model(&model);
    model.split('[').next().unwrap_or_default().to_string()
}

/// `model` 是不是 `prefix` 那個模型：一樣，或後面接著日期、版本（`-`、`@`、`.`、`_` 隔開）。
fn matches(model: &str, prefix: &str) -> bool {
    model == prefix
        || model
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with(['-', '@', '.', '_']))
}

/// 內置的表裡最長的相符前綴與它的價格。
fn builtin(model: &str) -> Option<(usize, Rate)> {
    TABLE
        .iter()
        .filter(|(prefix, _)| matches(model, prefix))
        .max_by_key(|(prefix, _)| prefix.len())
        .map(|(prefix, price)| {
            let long = (*prefix == "claude-haiku-5-5").then_some((100_000, HAIKU_5_5_LONG));
            (prefix.len(), Rate { base: *price, long })
        })
}

/// 依模型 ID 找價格：去掉前面的路由與 `[1m]` 等後綴，取最長的相符前綴（日期版本如
/// `claude-opus-5-20260401` 也對得上）。同步的與內置的都有時取前綴比較長的，一樣長取同步的。
fn rate_in(synced: Option<&Table>, model: &str) -> Option<Rate> {
    let model = normal(model);
    let built = builtin(&model);
    let found = synced.and_then(|table| table.find(&model));
    match (found, built) {
        (Some((length, rate)), Some((other, _))) if length >= other => Some(rate),
        (Some((_, rate)), None) => Some(rate),
        (_, built) => built.map(|(_, rate)| rate),
    }
}

/// 這個模型現在的價格（同步過的優先，見 [`rate_in`]）。
pub fn rate(model: &str) -> Option<Rate> {
    rate_in(synced::current().as_deref(), model)
}

/// 這個模型一般那一檔的價格。
pub fn price(model: &str) -> Option<Price> {
    rate(model).map(|rate| rate.base)
}

/// 照這個價格算一則回覆的費用：提示超過較高一檔的門檻時整個請求照那一檔，快速模式兩倍。
fn cost_at(rate: &Rate, usage: &Usage) -> f64 {
    let prompt = usage.input + usage.cache_read + usage.cache_write_5m + usage.cache_write_1h;
    let price = match rate.long {
        Some((above, long)) if prompt > above => long,
        _ => rate.base,
    };
    let speed = if usage.fast { 2.0 } else { 1.0 };
    (usage.input as f64 * price.input
        + usage.output as f64 * price.output
        + usage.cache_read as f64 * price.cache_read
        + usage.cache_write_5m as f64 * price.cache_write_5m
        + usage.cache_write_1h as f64 * price.cache_write_1h)
        * speed
        / 1_000_000.0
}

/// 一則回覆的估算費用；查不到價格時為 `None`。
pub fn cost(model: &str, usage: &Usage) -> Option<f64> {
    rate(model).map(|rate| cost_at(&rate, usage))
}

fn count(value: &serde_json::Value) -> u64 {
    value.as_u64().unwrap_or(0)
}

/// Claude Code 一則回覆的費用（紀錄裡的 `message.usage`）。快取寫入分 5 分鐘與 1 小時兩種價格，
/// 沒有細項時全數以 5 分鐘計；`speed: "fast"` 是快速模式。
pub fn claude_message(model: &str, usage: &serde_json::Value) -> Option<f64> {
    let write = count(&usage["cache_creation_input_tokens"]);
    let hour = count(&usage["cache_creation"]["ephemeral_1h_input_tokens"]).min(write);
    cost(
        model,
        &Usage {
            input: count(&usage["input_tokens"]),
            output: count(&usage["output_tokens"]),
            cache_read: count(&usage["cache_read_input_tokens"]),
            cache_write_5m: write - hour,
            cache_write_1h: hour,
            fast: usage["speed"].as_str() == Some("fast"),
        },
    )
}

/// Codex 一次請求的費用（`token_count` 的 `last_token_usage`）。`input_tokens` 已含快取讀取與寫入，
/// `output_tokens` 已含推理。
pub fn codex_request(model: &str, last: &serde_json::Value) -> Option<f64> {
    let input = count(&last["input_tokens"]);
    let cached = count(&last["cached_input_tokens"]);
    let written = count(&last["cache_write_input_tokens"]);
    cost(
        model,
        &Usage {
            input: input.saturating_sub(cached).saturating_sub(written),
            output: count(&last["output_tokens"]),
            cache_read: cached,
            cache_write_5m: written,
            ..Usage::default()
        },
    )
}

/// Antigravity 一則規劃回覆的費用（`PLANNER_RESPONSE` 的 `tokens` 不含快取讀取）。
pub fn agy_message(model: &str, tokens: &crate::usage::Tokens) -> Option<f64> {
    cost(
        model,
        &Usage {
            input: tokens.input,
            output: tokens.output,
            cache_read: tokens.cache_read,
            cache_write_5m: tokens.cache_write,
            ..Usage::default()
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: f64, b: f64) -> bool {
        (a - b).abs() < 1e-9
    }

    #[test]
    fn longest_prefix_wins_and_suffixes_are_ignored() {
        assert_eq!(price("claude-opus-5-5").unwrap().input, 4.0);
        assert_eq!(price("claude-opus-5").unwrap().input, 5.0);
        assert_eq!(price("claude-opus-5-20260401").unwrap().input, 5.0);
        assert_eq!(price("claude-opus-5[1m]").unwrap().input, 5.0);
        assert_eq!(price("gpt-5.6-sol").unwrap().output, 20.0);
        assert_eq!(price("gpt-5.1-codex-max").unwrap().input, 1.25);
        assert_eq!(price("gpt-5.4-mini").unwrap().input, 0.75);
        assert!(price("claude-unknown-9").is_none());
        // 「gpt-5」不能吃掉「gpt-5o」這種不同的名稱。
        assert!(price("gpt-5o").is_none());
    }

    #[test]
    fn the_builtin_table_has_the_current_models() {
        // 照官方價格表核對：Fable 5.2 是 8／40、快取讀取 0.2，Sonnet 5.5 的快取讀取 0.1。
        let fable = price("claude-fable-5-2").unwrap();
        assert_eq!(
            (fable.input, fable.output, fable.cache_read),
            (8.0, 40.0, 0.2)
        );
        assert_eq!((fable.cache_write_5m, fable.cache_write_1h), (10.0, 16.0));
        assert_eq!(price("claude-mythos-5-2").unwrap(), fable);
        assert_eq!(price("claude-fable-5-1").unwrap().input, 10.0);
        assert_eq!(price("claude-sonnet-5-5").unwrap().cache_read, 0.1);
    }

    fn synced(models: &[(&str, Rate)]) -> Table {
        Table::new(
            "https://example.test/prices.json".into(),
            1,
            models
                .iter()
                .map(|(name, rate)| (name.to_string(), *rate))
                .collect(),
        )
    }

    fn flat(input: f64) -> Rate {
        Rate {
            base: openai(input, input, input),
            long: None,
        }
    }

    #[test]
    fn synced_prices_win_unless_the_builtin_name_is_more_specific() {
        let table = synced(&[
            ("claude-opus-5-5", flat(3.0)),
            ("claude-opus", flat(9.0)),
            ("gpt-5.5-pro", flat(30.0)),
            ("claude-next-7", flat(1.5)),
        ]);
        let input = |model: &str| rate_in(Some(&table), model).map(|rate| rate.base.input);
        // 同一個模型兩邊都有：照同步的。
        assert_eq!(input("claude-opus-5-5"), Some(3.0));
        assert_eq!(
            input("us.anthropic.claude-opus-5-5-20260101-v1:0"),
            Some(3.0)
        );
        // 內置的名稱比較精確（同步的只有「claude-opus」）：照內置的。
        assert_eq!(input("claude-opus-5"), Some(5.0));
        // 同步的名稱比較精確：不被內置的「gpt-5.5」吃掉。
        assert_eq!(input("sub2/gpt-5.5-pro"), Some(30.0));
        assert_eq!(input("gpt-5.5"), Some(5.0));
        // 只有一邊有的照那一邊；兩邊都沒有的不計費。
        assert_eq!(input("claude-next-7[1m]"), Some(1.5));
        assert_eq!(input("gpt-6.1-sol"), Some(2.0));
        assert_eq!(input("mystery-model"), None);
        // 沒同步過：只看內置的。
        assert_eq!(
            rate_in(None, "claude-opus-5-5").map(|rate| rate.base.input),
            Some(4.0)
        );
    }

    #[test]
    fn a_prompt_over_the_threshold_is_charged_at_the_higher_tier() {
        let rate = Rate {
            base: openai(5.0, 0.5, 30.0),
            long: Some((272_000, openai(10.0, 1.0, 45.0))),
        };
        let within = Usage {
            input: 72_000,
            cache_read: 200_000,
            output: 1_000_000,
            ..Usage::default()
        };
        // 提示剛好 272K：照一般那一檔，0.072M × 5 + 0.2M × 0.5 + 1M × 30。
        assert!(close(cost_at(&rate, &within), 30.46));
        let over = Usage {
            input: 72_001,
            ..within
        };
        // 多一個 token：整個請求照較高的一檔，0.072001M × 10 + 0.2M × 1 + 1M × 45。
        assert!(close(cost_at(&rate, &over), 45.92001));
    }

    #[test]
    fn routed_model_names_find_their_price() {
        // 自訂的 Codex 供應者、OpenAI 相容的路由、Bedrock 的 ID：只看後面的模型名稱。
        assert_eq!(price("sub2/gpt-6.1-sol").unwrap().input, 2.0);
        assert_eq!(price("openai/gpt-5.5").unwrap().output, 30.0);
        assert_eq!(price("anthropic/claude-sonnet-5-5").unwrap().input, 2.0);
        assert_eq!(
            price("us.anthropic.claude-opus-5-5-20260101-v1:0")
                .unwrap()
                .input,
            4.0
        );
        assert!(price("sub2/mystery-model").is_none());
        assert_eq!(bare_model("sub2/gpt-6.1-sol"), "gpt-6.1-sol");
        assert_eq!(bare_model("gpt-5.5"), "gpt-5.5");
        // 長提示的 Haiku 價格照樣認得。
        let long = Usage {
            input: 200_000,
            ..Usage::default()
        };
        assert!(close(
            cost("anthropic/claude-haiku-5-5", &long).unwrap(),
            0.1
        ));
    }

    #[test]
    fn claude_cost_uses_cache_tiers_and_fast_mode() {
        let usage = Usage {
            input: 1_000_000,
            output: 1_000_000,
            cache_read: 1_000_000,
            cache_write_5m: 1_000_000,
            cache_write_1h: 1_000_000,
            fast: false,
        };
        // Opus 5.5：4 + 20 + 0.2 + 5 + 8
        assert!(close(cost("claude-opus-5-5", &usage).unwrap(), 37.2));
        let fast = Usage {
            fast: true,
            ..usage
        };
        assert!(close(cost("claude-opus-5-5", &fast).unwrap(), 74.4));
        // Fable 5.1 的快取讀取只要 0.25。
        assert!(close(
            cost(
                "claude-fable-5-1",
                &Usage {
                    cache_read: 1_000_000,
                    ..Usage::default()
                }
            )
            .unwrap(),
            0.25
        ));
    }

    #[test]
    fn haiku_long_prompts_and_openai_cache_writes() {
        let long = Usage {
            input: 200_000,
            output: 1_000_000,
            ..Usage::default()
        };
        // 提示超過 10 萬：0.2M × 0.5 + 1M × 2.5
        assert!(close(cost("claude-haiku-5-5", &long).unwrap(), 2.6));
        let short = Usage {
            input: 50_000,
            ..Usage::default()
        };
        assert!(close(cost("claude-haiku-5-5", &short).unwrap(), 0.005));
        // OpenAI 的快取寫入以輸入價計。
        let codex = Usage {
            cache_write_5m: 1_000_000,
            ..Usage::default()
        };
        assert!(close(cost("gpt-6-sol", &codex).unwrap(), 2.0));
        assert!(cost("mystery-model", &codex).is_none());
    }

    #[test]
    fn antigravity_gemini_and_effort_suffixed_models_have_prices() {
        // Antigravity 的模型 slug 帶思考強度後綴（-high / -xhigh / -low），以及路由前綴都應命中價格表。
        let neon = price("gemini-4-neon-high").unwrap();
        assert_eq!(
            (neon.input, neon.cache_read, neon.output),
            (3.0, 0.15, 15.0)
        );
        assert_eq!(price("google/gemini-4-neon-xhigh").unwrap(), neon);
        assert_eq!(price("gemini-3.1-pro-low").unwrap().output, 12.0);
        assert_eq!(price("gemini-3.8-flash-medium").unwrap().input, 0.75);
        assert_eq!(price("claude-opus-5-5-high").unwrap().input, 4.0);
        let tokens = crate::usage::Tokens {
            input: 1_000_000,
            output: 1_000_000,
            cache_read: 1_000_000,
            cache_write: 0,
        };
        assert!(close(
            agy_message("gemini-4-neon-high", &tokens).unwrap(),
            18.15
        ));
    }
}
