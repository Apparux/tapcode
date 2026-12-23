//! Codex rollout 的體檢（設定 → Agent →「对话解析」，見 checkup.rs）：判斷一行紀錄屬於哪幾種，以及哪些種類由
//! 外掛讀取、哪些刻意略過。CLI 改版新增的種類會列為未識別：已接入解析的加入 `read`，確認不需顯示的加入
//! `skipped`。

use crate::harness::Kinds;
use serde_json::Value;

/// 一行紀錄的種類：頂層的 `type`；event_msg、response_item 再依 payload 類型細分，完成的項目（item_completed）
/// 再依項目類型細分。寫入的 Codex 版本只記在檔首的 session_meta（`cli_version`），之後的行沿用。
pub fn census(line: &Value, version: &mut Option<String>, add: &mut dyn FnMut(String)) {
    let payload = &line["payload"];
    let Some(kind) = line["type"].as_str() else {
        return;
    };
    add(kind.to_string());
    match kind {
        "session_meta" => {
            if let Some(value) = payload["cli_version"].as_str() {
                *version = Some(value.to_string());
            }
        }
        "event_msg" | "response_item" => {
            if let Some(inner) = payload["type"].as_str() {
                add(format!("{kind} / {inner}"));
                if inner == "item_completed" {
                    if let Some(item) = payload["item"]["type"].as_str() {
                        if item == "Extension" {
                            // 擴充項目依 action.type 細分：已知的 search 接入網頁搜尋，其餘未知 action 維持未識別。
                            if let Some(action) = payload["item"]["action"]["type"].as_str() {
                                add(format!("item_completed / Extension / {action}"));
                            } else {
                                add("item_completed / Extension".to_string());
                            }
                        } else {
                            add(format!("item_completed / {item}"));
                        }
                    }
                }
            }
        }
        _ => {}
    }
}

pub const KINDS: Kinds = Kinds {
    read: &[
        "session_meta",
        "turn_context",
        "response_item",
        "event_msg",
        "compacted",
        "event_msg / user_message",
        "event_msg / agent_message",
        "event_msg / agent_reasoning",
        "event_msg / token_count",
        "event_msg / task_started",
        "event_msg / task_complete",
        "event_msg / turn_aborted",
        "event_msg / thread_settings_applied",
        "event_msg / error",
        "event_msg / stream_error",
        "event_msg / warning",
        "event_msg / context_compacted",
        "event_msg / plan_update",
        "event_msg / exec_command_begin",
        "event_msg / exec_command_end",
        "event_msg / patch_apply_begin",
        "event_msg / patch_apply_end",
        "event_msg / item_completed",
        "item_completed / UserMessage",
        "item_completed / AgentMessage",
        "item_completed / Reasoning",
        "item_completed / CollabAgentToolCall",
        "item_completed / SubAgentActivity",
        "item_completed / CommandExecution",
        "item_completed / ContextCompaction",
        "item_completed / FileChange",
        "item_completed / ImageView",
        "item_completed / McpToolCall",
        "item_completed / Plan",
        "item_completed / WebSearch",
        "item_completed / Extension / search",
        "item_completed / Extension / openPage",
        "response_item / message",
        "response_item / function_call",
        "response_item / function_call_output",
        "response_item / custom_tool_call",
        "response_item / custom_tool_call_output",
        "response_item / local_shell_call",
        "response_item / local_shell_call_output",
        "response_item / web_search_call",
        "response_item / tool_search_call",
        "response_item / tool_search_output",
    ],
    skipped: &[
        // 代理間投遞的內部訊息（author / recipient），不是給使用者的 AgentMessage 回覆。
        "response_item / agent_message",
        // 代理間投遞是否喚醒一輪的旗標，不含對話內容；活動照 SubAgentActivity 讀。
        "inter_agent_communication_metadata",
        // 思考摘要由 event_msg 的 agent_reasoning 讀取，模型原始的 reasoning 不重複顯示。
        "response_item / reasoning",
        // 每次回應的用量（0.163.0 起）：`usage`、`thread_token_usage` 與緊接著的 token_count 的
        // `last_token_usage`、`total_token_usage` 相同，token_count 另外帶額度與上下文長度，用量照它讀。
        "token_usage_record",
        // 給模型的背景資訊（0.163.0 起）：說明、環境、技能清單、子代理名單，`full` 為 false 時只寫變動的
        // 部分。不是對話內容；模型與工作目錄照 turn_context、session_meta 讀，子代理照 CollabAgentToolCall。
        "world_state",
        // 給模型的工具清單（0.166.0 開了 JavaScript 工具 exec、js 時，第一輪之前寫一份，role 是 developer）：
        // 工具的名稱、說明與參數格式，不是對話內容；模型呼叫工具照 custom_tool_call、function_call 讀。
        "response_item / additional_tools",
        // 自動審查（guardian）模型每次回應的用量（含 response_id、token_usage、guardian、usage_metadata）；
        // 同一份用量另由自動審查自己的 rollout（thread_source = guardian_review、帶 parent_thread_id）的
        // token_count 記錄，彙整時併入父對話，這裡再算會重複；也不是主對話的上下文。
        "event_msg / raw_response_completed",
        // 設定變更紀錄（0.171.0-alpha.13.2 起，含 reasoning.effort 等）：harness_authored_configuration 為 true 時是 CLI 自身寫入；
        // 即使 client_authored 為 true，實際生效的模型與思考強度亦會反映在隨後的 turn_context／thread_settings_applied，不另顯示為對話項目。
        "response_item / configuration_update",
    ],
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn kinds(line: Value, version: &mut Option<String>) -> Vec<String> {
        let mut found = Vec::new();
        census(&line, version, &mut |kind| found.push(kind));
        found
    }

    #[test]
    fn the_version_comes_from_the_head_and_the_kinds_from_each_payload() {
        let mut version = None;
        let head = json!({"type":"session_meta","payload":{"cli_version":"0.165.0","cwd":"/w"}});
        assert_eq!(kinds(head, &mut version), ["session_meta"]);
        assert_eq!(version.as_deref(), Some("0.165.0"));
        let done =
            json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Plan"}}});
        assert_eq!(
            kinds(done, &mut version),
            [
                "event_msg",
                "event_msg / item_completed",
                "item_completed / Plan"
            ]
        );
        let call =
            json!({"type":"response_item","payload":{"type":"function_call","name":"shell"}});
        assert_eq!(
            kinds(call, &mut version),
            ["response_item", "response_item / function_call"]
        );
        // 之後的行沿用檔首記載的版本。
        assert_eq!(version.as_deref(), Some("0.165.0"));
        assert_eq!(
            kinds(json!({"type":"world_state"}), &mut version),
            ["world_state"]
        );
    }

    #[test]
    fn the_tool_list_written_for_the_model_is_skipped() {
        // Mac 上 0.166.0 的真實紀錄（已去除說明與參數）：開了 JavaScript 工具時第一輪之前的那一行。
        let line = json!({"type":"response_item","payload":{"type":"additional_tools",
            "id":"at_1","role":"developer","tools":[{"type":"namespace","name":"functions",
            "tools":[{"type":"custom","name":"exec"},{"type":"function","name":"wait"}]}]}});
        let found = kinds(line, &mut None);
        assert_eq!(found, ["response_item", "response_item / additional_tools"]);
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "{kind}"
            );
        }
    }

    #[test]
    fn every_kind_written_by_0_166_0_is_read_or_skipped() {
        // 真實紀錄（已去除內容）：主對話的第一輪與子代理的對話。
        let mut found = Vec::new();
        for text in [
            include_str!("testdata/0.166.0-parent.jsonl"),
            include_str!("testdata/0.166.0-child.jsonl"),
        ] {
            let mut version = None;
            for raw in text.lines() {
                let line: Value = serde_json::from_str(raw).unwrap();
                census(&line, &mut version, &mut |kind| found.push(kind));
            }
            assert_eq!(version.as_deref(), Some("0.166.0"));
        }
        for kind in ["token_usage_record", "world_state"] {
            assert!(found.iter().any(|found| found == kind), "{kind}");
            assert!(KINDS.skipped.contains(&kind), "{kind}");
        }
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "未识别：{kind}"
            );
        }
    }

    #[test]
    fn records_written_by_0_170_0_and_agent_communications_are_classified() {
        let mut version = None;
        let mut found = Vec::new();
        for raw in include_str!("testdata/0.170.0.jsonl")
            .lines()
            .chain(include_str!("testdata/agent-communication.jsonl").lines())
        {
            census(
                &serde_json::from_str(raw).unwrap(),
                &mut version,
                &mut |kind| found.push(kind),
            );
        }
        assert_eq!(version.as_deref(), Some("0.170.0"));
        for kind in [
            "response_item / tool_search_call",
            "response_item / tool_search_output",
            "item_completed / SubAgentActivity",
        ] {
            assert!(found.iter().any(|found| found == kind));
            assert!(KINDS.read.contains(&kind));
        }
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "{kind}"
            );
        }
        let future = kinds(
            json!({"type":"response_item","payload":{"type":"future_tool"}}),
            &mut version,
        );
        assert!(!KINDS.read.contains(&future[1].as_str()));
        assert!(!KINDS.skipped.contains(&future[1].as_str()));
    }

    #[test]
    fn records_written_by_0_177_3_are_classified_and_unknown_extension_stays_unrecognized() {
        let mut version = None;
        let mut found = Vec::new();
        for raw in include_str!("testdata/0.177.3.jsonl").lines() {
            census(
                &serde_json::from_str(raw).unwrap(),
                &mut version,
                &mut |kind| found.push(kind),
            );
        }
        assert_eq!(version.as_deref(), Some("0.177.3"));
        for read in [
            "item_completed / Extension / search",
            "item_completed / Extension / openPage",
        ] {
            assert!(found.iter().any(|kind| kind == read), "{read}");
            assert!(KINDS.read.contains(&read), "{read}");
        }
        for skipped in [
            "event_msg / raw_response_completed",
            "response_item / configuration_update",
        ] {
            assert!(found.iter().any(|kind| kind == skipped), "{skipped}");
            assert!(KINDS.skipped.contains(&skipped), "{skipped}");
        }
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "未识别：{kind}"
            );
        }
        // 自動審查（guardian）rollout 也只含已知種類。
        let mut guardian_version = None;
        let mut guardian_found = Vec::new();
        for raw in include_str!("testdata/0.177.3-guardian.jsonl").lines() {
            census(
                &serde_json::from_str(raw).unwrap(),
                &mut guardian_version,
                &mut |kind| guardian_found.push(kind),
            );
        }
        assert_eq!(guardian_version.as_deref(), Some("0.177.3"));
        for kind in &guardian_found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "未识别：{kind}"
            );
        }
        // 未知的 Extension action.type 與缺少 action.type 的 Extension 維持未識別。
        for unknown in [
            json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","action":{"type":"code_interpreter"}}}}),
            json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension"}}}),
        ] {
            let emitted = kinds(unknown, &mut version);
            let leaf = emitted.last().unwrap().as_str();
            assert!(!KINDS.read.contains(&leaf), "{leaf}");
            assert!(!KINDS.skipped.contains(&leaf), "{leaf}");
        }
    }

    #[test]
    fn a_kind_is_either_read_or_skipped_never_both() {
        for kind in KINDS.read {
            assert!(!KINDS.skipped.contains(kind), "{kind}");
        }
    }
}
