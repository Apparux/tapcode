//! Claude Code 紀錄的體檢（設定 → Agent →「对话解析」，見 checkup.rs）：判斷一行紀錄屬於哪幾種，以及哪些種類
//! 由外掛讀取、哪些刻意略過。CLI 改版新增的種類會列為未識別：已接入解析的加入 `read`，確認不需顯示的加入
//! `skipped`。

use crate::harness::Kinds;
use serde_json::Value;

/// 一行紀錄的種類：頂層的 `type`；system 再依 `subtype`、attachment 再依附件類型細分；使用者訊息與回覆中的
/// 每個區塊（文字、思考、工具等）各算一種。寫入的 Claude Code 版本記在每一行的 `version`。
pub fn census(line: &Value, version: &mut Option<String>, add: &mut dyn FnMut(String)) {
    if let Some(value) = line["version"].as_str() {
        *version = Some(value.to_string());
    }
    let Some(kind) = line["type"].as_str() else {
        return;
    };
    add(kind.to_string());
    match kind {
        "system" => {
            if let Some(subtype) = line["subtype"].as_str() {
                add(format!("system / {subtype}"));
            }
        }
        "attachment" => {
            if let Some(attachment) = line["attachment"]["type"].as_str() {
                add(format!("attachment / {attachment}"));
            }
        }
        "user" | "assistant" => {
            for block in line["message"]["content"].as_array().into_iter().flatten() {
                if let Some(block) = block["type"].as_str() {
                    add(format!("{kind} / {block}"));
                }
            }
        }
        _ => {}
    }
}

pub const KINDS: Kinds = Kinds {
    read: &[
        "user",
        "assistant",
        "system",
        "attachment",
        "api-request",
        "ai-title",
        "summary",
        "cost-state",
        "permission-mode",
        "user / text",
        "user / image",
        "user / tool_result",
        "assistant / text",
        "assistant / thinking",
        "assistant / redacted_thinking",
        "assistant / tool_use",
        "assistant / fallback",
        "system / turn_duration",
        "system / compact_boundary",
        "system / api_error",
        "system / away_summary",
        "system / informational",
        "system / model_refusal_fallback",
        "system / model_refusal_no_fallback",
        "system / scheduled_task_fire",
        "system / local_command",
        "attachment / queued_command",
        "attachment / model",
    ],
    // CLI 的內部紀錄（請求內容、檔案備份、佇列變動、狀態旗標）與提供給模型的上下文：不在對話中顯示。
    skipped: &[
        "api-request-blob",
        // 記錄單次 API 請求的服務商與憑據類型（僅含 type、sessionId、provider、credential），無 uuid、時間或訊息內容，不顯示。
        "api-request-route",
        "api-request-shape",
        "atis-latch",
        "isolation-latch",
        "mode",
        "last-prompt",
        "queue-operation",
        "file-history-delta",
        "file-history-snapshot",
        // 會話切換至 git worktree 時記錄新工作目錄的內部標記（僅含 type、sessionId、relocatedCwd，無 uuid 與時間），工具步驟與後續行的 cwd 已涵蓋，不顯示。
        "relocated",
        // 供 CLI 恢復會話時還原 git worktree 狀態的內部快照（worktreeSession，無 uuid 與時間），不在對話中顯示。
        "worktree-state",
        // 2.1.321 的已使用工具名稱清單；實際呼叫與結果照 tool_use、tool_result 讀，不重複顯示名稱。
        "tools-used",
        // 2.1.354 起工具開始執行時寫入的內部紀錄（含 toolUseId、name、input、promptUuid、lastRowUuid，無 uuid 與 parentUuid，且可能早於佇列緩衝寫入）；實際呼叫與結果照 tool_use、tool_result 讀，不重複顯示。
        "call-started",
        // 給模型的 Read 分頁指引（包含下一頁 offset），不是使用者訊息或新的工具結果。
        "attachment / read_truncation_notice",
        "attachment / total_tokens_reminder",
        "attachment / environment",
        "attachment / silent_turn_reminder",
        "attachment / edited_text_file",
        "attachment / prompt_snapshot",
        "attachment / date",
        "attachment / deferred_tools_delta",
        "attachment / deferred_tools_record",
        "attachment / file",
        // 使用者以 @ 引用資料夾時附給模型的目錄清單，與 attachment / file 同類，訊息原文已有 @ 引用不重複顯示。
        "attachment / directory",
        "attachment / skill_listing",
        "attachment / session_context",
        "attachment / instructions",
        "attachment / agent_listing_delta",
        "attachment / compact_file_reference",
        "attachment / nested_memory",
        "attachment / remote_session_change",
        "attachment / thinking_drop",
        // 會話開頭給模型的自動模式說明（2.1.308 起）。
        "attachment / auto_mode",
        // 審批 hook（PermissionRequest，見 approvals.rs）回覆的決定：審批卡已由 Tap-Code 顯示，工具的結果照
        // tool_result 讀。
        "attachment / hook_permission_decision",
        // hook 回傳注入給模型的補充上下文（additionalContext，以 system-reminder 呈現給模型），不是使用者訊息或工具輸出，不顯示。
        "attachment / hook_additional_context",
        // 壓縮上下文後重新告訴模型的後台命令狀態：後台命令照工具呼叫與結束通知讀（parse.rs 的 backgrounds）。
        "attachment / task_status",
        // 叫用技能或斜線命令時記下它允許的工具（allowedTools）：只影響審批，技能的叫用照 Skill 工具讀。
        "attachment / command_permissions",
        // 提供給模型的 MCP 伺服器說明（這一輪新增、移除了哪些伺服器），跟 deferred_tools_delta 一樣不顯示。
        "attachment / mcp_instructions_delta",
        // 壓縮上下文後重新提供給模型的技能全文：技能的叫用照 Skill 工具讀，不重複顯示。
        "attachment / invoked_skills",
        // 給模型的內部關鍵系統提醒（例如 <pasted_content> 內容說明、資源不足提醒等），不在對話中顯示。
        "attachment / critical_system_reminder",
        // 會話恢復或接續時沿用的會話級定時任務快照（tasks 含 id、cron、prompt、recurring、createdAt、maxAgeMs）；
        // 任務建立照 CronCreate 工具呼叫讀，實際到點觸發照 system / scheduled_task_fire 與後續訊息顯示，此快照不重複顯示。
        "attachment / session_cron_carry",
    ],
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn kinds(line: Value) -> (Vec<String>, Option<String>) {
        let mut found = Vec::new();
        let mut version = None;
        census(&line, &mut version, &mut |kind| found.push(kind));
        (found, version)
    }

    #[test]
    fn a_line_counts_as_its_type_and_the_parts_inside() {
        let (found, version) = kinds(
            json!({"type":"assistant","version":"2.1.310","message":{"content":[
                {"type":"thinking","thinking":"…"},{"type":"text","text":"好"},{"type":"tool_use","name":"Bash"}
            ]}}),
        );
        assert_eq!(
            found,
            [
                "assistant",
                "assistant / thinking",
                "assistant / text",
                "assistant / tool_use"
            ]
        );
        assert_eq!(version.as_deref(), Some("2.1.310"));
        let (found, _) = kinds(json!({"type":"system","subtype":"model_refusal_no_fallback"}));
        assert_eq!(found, ["system", "system / model_refusal_no_fallback"]);
        let (found, _) = kinds(json!({"type":"attachment","attachment":{"type":"environment"}}));
        assert_eq!(found, ["attachment", "attachment / environment"]);
        // 使用者訊息為單一字串時只計 user。
        let (found, _) = kinds(json!({"type":"user","message":{"content":"修好登录页"}}));
        assert_eq!(found, ["user"]);
    }

    #[test]
    fn every_kind_written_by_2_1_310_is_read_or_skipped() {
        // 真實紀錄的結構（已去除內容）：2.1.310 寫入、體檢列為未識別的種類。前五行是第一次體檢的四種，
        // 後三行是 後續補充的體檢項目（叫用技能、載入 MCP 伺服器、壓縮上下文之後才寫）。
        let lines = [
            json!({"type":"attachment","attachment":{"type":"auto_mode","autoModeConsentFlow":false,"finishExposedWork":false,"bashFirst":true,"bashFirstSteer":"relaxed","steerOnly":true,"bypass":false},"rendered":[{"content":"…"}],"renderedRole":"system","version":"2.1.310"}),
            json!({"type":"attachment","attachment":{"type":"hook_permission_decision","decision":"allow","toolUseID":"toolu_1","hookEvent":"PermissionRequest"},"version":"2.1.310"}),
            json!({"type":"attachment","attachment":{"type":"task_status","taskId":"b1","taskType":"local_bash","description":"…","status":"running","deltaSummary":null,"outputFilePath":"…","shell":{"command":"…","kind":"bash","toolUseId":"toolu_2"}},"rendered":[{"content":"…"}],"renderedRole":"system","version":"2.1.310"}),
            json!({"type":"system","subtype":"model_refusal_no_fallback","content":"","level":"warning","originalModel":"claude-opus-5-5","apiRefusalCategory":"reasoning_extraction","apiRefusalExplanation":"…","refusedUserMessageUuid":"u1","isMeta":false,"version":"2.1.310"}),
            json!({"type":"assistant","requestedModel":"claude-opus-5-5","message":{"role":"assistant","model":"claude-opus-4-8","stop_reason":"tool_use","content":[{"type":"fallback","from":{"model":"claude-opus-5-5"},"to":{"model":"claude-opus-4-8"}}]},"version":"2.1.310"}),
            json!({"type":"attachment","attachment":{"type":"command_permissions","allowedTools":[]},"isSidechain":false,"version":"2.1.310"}),
            json!({"type":"attachment","attachment":{"type":"mcp_instructions_delta","addedNames":["plugin-authoring"],"addedBlocks":["## plugin-authoring\n…"],"removedNames":[]},"rendered":[{"content":"…"}],"renderedRole":"system","version":"2.1.310"}),
            json!({"type":"attachment","attachment":{"type":"invoked_skills","skills":[{"name":"plugin-authoring","path":"bundled:plugin-authoring","content":"…"}]},"rendered":[{"content":"…"}],"renderedRole":"system","version":"2.1.310"}),
        ];
        for line in lines {
            let (found, version) = kinds(line);
            assert_eq!(version.as_deref(), Some("2.1.310"));
            for kind in &found {
                assert!(
                    KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                    "未识别：{kind}"
                );
            }
        }
        assert!(KINDS.read.contains(&"system / model_refusal_no_fallback"));
    }

    #[test]
    fn records_written_by_2_1_321_are_classified_without_hiding_new_kinds() {
        let mut version = None;
        let mut found = Vec::new();
        for raw in include_str!("testdata/2.1.321.jsonl").lines() {
            census(
                &serde_json::from_str(raw).unwrap(),
                &mut version,
                &mut |kind| found.push(kind),
            );
        }
        assert_eq!(version.as_deref(), Some("2.1.321"));
        assert!(found
            .iter()
            .any(|kind| kind == "attachment / read_truncation_notice"));
        assert!(found.iter().any(|kind| kind == "attachment / directory"));
        assert!(KINDS.skipped.contains(&"attachment / directory"));
        let (csr, _) = kinds(json!({
            "type": "attachment",
            "attachment": { "type": "critical_system_reminder", "content": "…" },
            "version": "2.1.321"
        }));
        assert!(KINDS.skipped.contains(&csr[1].as_str()));
        assert!(found.iter().any(|kind| kind == "tools-used"));
        assert!(found
            .iter()
            .any(|kind| kind == "system / scheduled_task_fire"));
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "{kind}"
            );
        }
        let (future, _) =
            kinds(json!({"type":"attachment","attachment":{"type":"future_attachment"}}));
        assert!(!KINDS.read.contains(&future[1].as_str()));
        assert!(!KINDS.skipped.contains(&future[1].as_str()));
    }

    #[test]
    fn records_written_by_2_1_347_are_classified_and_include_api_request_route() {
        let mut version = None;
        let mut found = Vec::new();
        for fixture in [
            include_str!("testdata/2.1.347.jsonl"),
            include_str!("testdata/2.1.347-subagent.jsonl"),
        ] {
            for raw in fixture.lines() {
                census(
                    &serde_json::from_str(raw).unwrap(),
                    &mut version,
                    &mut |kind| found.push(kind),
                );
            }
        }
        assert_eq!(version.as_deref(), Some("2.1.347"));
        assert!(found.iter().any(|kind| kind == "api-request-route"));
        assert!(KINDS.skipped.contains(&"api-request-route"));
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "2.1.347 未識別種類：{kind}"
            );
        }
    }

    #[test]
    fn worktree_and_hook_additional_context_kinds_from_2_1_347_are_skipped() {
        let lines = [
            json!({
                "relocatedCwd": "/workspace/demo/.claude/worktrees/feature-branch",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "type": "relocated"
            }),
            json!({
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "type": "worktree-state",
                "worktreeSession": {
                    "enteredExisting": true,
                    "extensionRoot": "/workspace/demo",
                    "originalCwd": "/workspace/demo",
                    "preEnterOriginalCwd": "/workspace/demo",
                    "sessionId": "00000000-0000-4000-8000-000000000001",
                    "worktreeBranch": "worktree-feature-branch",
                    "worktreeName": "feature-branch",
                    "worktreePath": "/workspace/demo/.claude/worktrees/feature-branch"
                }
            }),
            json!({
                "agentId": "a7ae3085e3f99f264",
                "attachment": {
                    "content": ["補充說明"],
                    "hookEvent": "PostToolUse",
                    "hookName": "hook-demo",
                    "toolUseID": "toolu_010000000000000000000001",
                    "type": "hook_additional_context"
                },
                "cwd": "/workspace/demo",
                "entrypoint": "cli",
                "gitBranch": "worktree-feature-branch",
                "isSidechain": true,
                "parentUuid": "00000000-0000-4000-8000-000000000010",
                "rendered": [
                    {
                        "content": "<system-reminder>\nhook-demo hook additional context: 補充說明\n</system-reminder>"
                    }
                ],
                "renderedRole": "system",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "slug": "demo-worktree-check",
                "timestamp": "2026-12-21T01:20:00.000Z",
                "toolLimits": {
                    "disallowedTools": ["Agent"]
                },
                "type": "attachment",
                "userType": "external",
                "uuid": "00000000-0000-4000-8000-000000000011",
                "version": "2.1.347"
            }),
        ];
        let mut version = None;
        let mut found = Vec::new();
        for line in &lines {
            census(line, &mut version, &mut |kind| found.push(kind));
        }
        assert_eq!(version.as_deref(), Some("2.1.347"));
        assert_eq!(
            found,
            [
                "relocated",
                "worktree-state",
                "attachment",
                "attachment / hook_additional_context",
            ]
        );
        for skipped in [
            "relocated",
            "worktree-state",
            "attachment / hook_additional_context",
        ] {
            assert!(KINDS.skipped.contains(&skipped), "{skipped}");
        }

        let dir = tempfile::tempdir().unwrap();
        let claude = super::super::Claude::new(dir.path());
        let folder = claude.projects_dir().join("-workspace-demo");
        std::fs::create_dir_all(&folder).unwrap();
        let payload: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(
            folder.join("00000000-0000-4000-8000-000000000001.jsonl"),
            payload,
        )
        .unwrap();
        let report = crate::checkup::census(&claude, 100);
        assert!(report.unknown_in("2.1.347").is_empty());
        assert_eq!(crate::checkup::verdict(&report, "2.1.347"), None);
    }

    #[test]
    fn records_written_by_2_1_354_are_classified_and_include_call_started() {
        let mut version = None;
        let mut found = Vec::new();
        for fixture in [
            include_str!("testdata/2.1.354.jsonl"),
            include_str!("testdata/2.1.354-subagent.jsonl"),
        ] {
            for raw in fixture.lines() {
                census(
                    &serde_json::from_str(raw).unwrap(),
                    &mut version,
                    &mut |kind| found.push(kind),
                );
            }
        }
        let bash_call_started = json!({
            "input": {
                "command": "echo demo",
                "description": "執行示範命令"
            },
            "lastRowUuid": "00000000-0000-4000-8000-000000000003",
            "name": "Bash",
            "promptUuid": "00000000-0000-4000-8000-000000000002",
            "sessionId": "00000000-0000-4000-8000-000000000001",
            "timestamp": "2026-12-22T05:24:49.152Z",
            "toolUseId": "toolu_010000000000000000000002",
            "type": "call-started"
        });
        let session_cron_carry = json!({
            "attachment": {
                "tasks": [
                    {
                        "createdAt": 1_700_000_000_000u64,
                        "cron": "*/15 * * * *",
                        "id": "c1a2b3d4",
                        "maxAgeMs": 2_592_000_000u64,
                        "prompt": "檢查建置狀態並回報摘要",
                        "recurring": true
                    }
                ],
                "type": "session_cron_carry"
            },
            "cwd": "/workspace/demo",
            "entrypoint": "cli",
            "gitBranch": "main",
            "isSidechain": false,
            "parentUuid": "00000000-0000-4000-8000-000000000003",
            "sessionId": "00000000-0000-4000-8000-000000000001",
            "session_id": "00000000-0000-4000-8000-000000000001",
            "slug": "demo-cron-carry-check",
            "timestamp": "2026-01-01T00:00:00.000Z",
            "type": "attachment",
            "userType": "external",
            "uuid": "00000000-0000-4000-8000-000000000012",
            "version": "2.1.354"
        });
        census(&bash_call_started, &mut version, &mut |kind| {
            found.push(kind)
        });
        census(&session_cron_carry, &mut version, &mut |kind| {
            found.push(kind)
        });

        assert_eq!(version.as_deref(), Some("2.1.354"));
        assert!(found.iter().any(|kind| kind == "call-started"));
        assert!(found
            .iter()
            .any(|kind| kind == "attachment / session_cron_carry"));
        assert!(KINDS.skipped.contains(&"call-started"));
        assert!(KINDS.skipped.contains(&"attachment / session_cron_carry"));
        for kind in &found {
            assert!(
                KINDS.read.contains(&kind.as_str()) || KINDS.skipped.contains(&kind.as_str()),
                "2.1.354 未識別種類：{kind}"
            );
        }

        let dir = tempfile::tempdir().unwrap();
        let claude = super::super::Claude::new(dir.path());
        let folder = claude.projects_dir().join("-workspace-demo");
        std::fs::create_dir_all(&folder).unwrap();
        let transcript_path = folder.join("00000000-0000-4000-8000-000000000001.jsonl");
        let base_fixture = include_str!("testdata/2.1.354.jsonl");
        let base_path = folder.join("00000000-0000-4000-8000-000000000002.jsonl");
        std::fs::write(&base_path, base_fixture).unwrap();
        std::fs::write(
            &transcript_path,
            format!("{base_fixture}{bash_call_started}\n{session_cron_carry}\n"),
        )
        .unwrap();
        let report = crate::checkup::census(&claude, 100);
        assert!(report.unknown_in("2.1.354").is_empty());
        assert_eq!(crate::checkup::verdict(&report, "2.1.354"), None);

        use crate::harness::Harness;
        use crate::transcript::{Limits, Window};
        let base_page = claude
            .read(
                &base_path,
                Window::Tail,
                &Limits::default(),
                Some("/workspace/demo"),
            )
            .unwrap();
        let with_extra_page = claude
            .read(
                &transcript_path,
                Window::Tail,
                &Limits::default(),
                Some("/workspace/demo"),
            )
            .unwrap();
        assert_eq!(with_extra_page.events, base_page.events);
    }

    #[test]
    fn a_kind_is_either_read_or_skipped_never_both() {
        for kind in KINDS.read {
            assert!(!KINDS.skipped.contains(kind), "{kind}");
        }
    }
}
