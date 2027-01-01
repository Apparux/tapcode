use super::*;
use crate::teams::flow_waits::{WaitOption, WaitResolution};
use serde_json::json;
use std::time::Instant;

fn sample_members(agy_quota: bool) -> Vec<DiagramMemberInput> {
    vec![
        DiagramMemberInput {
            id: "m0".into(),
            name: "统筹".into(),
            role: "leader".into(),
            agent: "claude".into(),
            model: Some("Opus 5.5".into()),
            live_state: "idle".into(),
            ..Default::default()
        },
        DiagramMemberInput {
            id: "m1".into(),
            name: "后端主力".into(),
            role: "worker".into(),
            agent: "codex".into(),
            model: Some("GPT-5.4".into()),
            live_state: "running".into(),
            ..Default::default()
        },
        DiagramMemberInput {
            id: "m2".into(),
            name: "前端主力".into(),
            role: "worker".into(),
            agent: "agy".into(),
            model: Some("Gemini 3.1 Pro".into()),
            live_state: if agy_quota {
                "quota_exhausted".into()
            } else {
                "running".into()
            },
            quota: agy_quota.then(|| quota::MemberQuota {
                exhausted: true,
                label: "每 5 小时".into(),
                resets_at: Some(1_800_014_400_000),
            }),
            ..Default::default()
        },
        DiagramMemberInput {
            id: "m3".into(),
            name: "前端后备".into(),
            role: "worker".into(),
            agent: "claude".into(),
            model: Some("Sonnet 5.5".into()),
            live_state: "running".into(),
            ..Default::default()
        },
        DiagramMemberInput {
            id: "m4".into(),
            name: "代码审查".into(),
            role: "worker".into(),
            agent: "claude".into(),
            model: Some("Opus 5.5".into()),
            live_state: "idle".into(),
            ..Default::default()
        },
    ]
}

fn req_row(
    id: &str,
    title: &str,
    created_at: u64,
    updated_at: u64,
    quote: Option<&str>,
) -> TeamRequirement {
    TeamRequirement {
        id: id.into(),
        team_id: "demo".into(),
        title: title.into(),
        quote: quote.map(Into::into),
        status: "open".into(),
        created_at,
        updated_at,
        finished_at: None,
        plan_required: false,
    }
}

#[allow(clippy::too_many_arguments)]
fn make_task(
    code: &str,
    title: &str,
    req_id: Option<&str>,
    batch_id: Option<&str>,
    stage: Option<&str>,
    status: &str,
    owner: Option<&str>,
    created_at: u64,
    delivered_at: Option<u64>,
    finished_at: Option<u64>,
    rework_of: Option<&str>,
    review_of: Option<&str>,
    next_hint: Option<&str>,
    assigned_model: Option<&str>,
) -> DiagramTaskRow {
    DiagramTaskRow {
        base: FlowTask {
            id: format!("id-{code}"),
            code: code.into(),
            title: title.into(),
            status: status.into(),
            assignee: owner.map(Into::into),
            requirement_id: req_id.map(Into::into),
            batch_id: batch_id.map(Into::into),
            rework_of: rework_of.map(Into::into),
            queue_id: None,
            wait_reason: None,
            created_at,
            updated_at: finished_at.or(delivered_at).unwrap_or(created_at),
            delivered_at,
            finished_at,
            stage: stage.map(Into::into),
            stage_name: None,
            review_of: review_of.map(Into::into),
        },
        next_hint: next_hint.map(Into::into),
        assigned_model: assigned_model.map(Into::into),
    }
}

#[test]
fn scenario_a_b_c_d_e_projection_matches_contract_schema() {
    // 情境 a：R14 雙並行、選 T3（含 currentAction 與 events）、另有開放方案關卡 D15（R15 置頂）。
    let mut members_a = sample_members(true);
    members_a[3].turn_task_id = Some("id-T3".into());
    members_a[3].current_action = Some("运行 npm test -- reader-anchor".into());

    let mut input_a = DiagramInput {
        team_id: "demo".into(),
        revision: 114,
        ended_limit: 0,
        selected_hint: Some("R14".into()),
        members: members_a,
        leader_sessions: vec!["m0".into()],
        requirements: vec![
            req_row(
                "R14",
                "夜间护眼阅读模式",
                1_800_000_000_000,
                1_800_002_040_000,
                Some("做夜间护眼阅读模式，切换时保留当前阅读位置。"),
            ),
            req_row(
                "R15",
                "批注导出为 PDF",
                1_800_000_000_000,
                1_800_001_980_000,
                None,
            ),
            req_row(
                "R16",
                "阅读时长统计与周报",
                1_800_000_000_000,
                1_800_001_860_000,
                None,
            ),
            req_row(
                "R20",
                "离线缓存清理",
                1_800_000_000_000,
                1_800_001_560_000,
                None,
            ),
        ],
        ..Default::default()
    };
    for i in 1..=12 {
        input_a.requirements.push(TeamRequirement {
            id: format!("R{}", i),
            team_id: "demo".into(),
            title: format!("历史需求 {i}"),
            quote: None,
            status: "done".into(),
            created_at: 1_799_000_000_000,
            updated_at: 1_799_500_000_000 + i * 1_000,
            finished_at: Some(1_799_500_000_000 + i * 1_000),
            plan_required: false,
        });
    }
    input_a.batches.push(TeamBatch {
        id: "B2".into(),
        team_id: "demo".into(),
        requirement_id: Some("R14".into()),
        title: "夜间阅读第一批".into(),
        status: "running".into(),
        merged_commit: None,
        started_at: 1_800_001_200_000,
        updated_at: 1_800_001_380_000,
        ended_at: None,
        integrating_at: None,
        integration_round: 0,
    });
    input_a.tasks = vec![
        make_task(
            "T1",
            "拟定深色配色与章节锚点方案",
            Some("R14"),
            None,
            Some("plan"),
            "done",
            Some("m0"),
            1_800_000_060_000,
            Some(1_800_000_060_000),
            Some(1_800_000_600_000),
            None,
            None,
            None,
            Some("Opus 5.5"),
        ),
        make_task(
            "T2",
            "书签与阅读进度位置持久化",
            Some("R14"),
            Some("B2"),
            Some("develop"),
            "running",
            Some("m1"),
            1_800_001_200_000,
            Some(1_800_001_200_000),
            None,
            None,
            None,
            None,
            Some("GPT-5.4"),
        ),
        make_task(
            "T3",
            "阅读页夜间配色与定位切换",
            Some("R14"),
            Some("B2"),
            Some("develop"),
            "running",
            Some("m3"),
            1_800_002_040_000,
            Some(1_800_001_380_000),
            None,
            None,
            None,
            Some("审查：合并前核对与视觉校对"),
            Some("Sonnet 5.5"),
        ),
        make_task(
            "T4",
            "整理 PDF 版式与章节目录方案",
            Some("R15"),
            None,
            Some("plan"),
            "done",
            Some("m0"),
            1_800_000_000_000,
            Some(1_800_000_000_000),
            Some(1_800_000_720_000),
            None,
            None,
            Some("开发：批注导出 PDF 功能"),
            Some("Opus 5.5"),
        ),
        make_task(
            "T6",
            "周报折线与对比视图",
            Some("R16"),
            None,
            Some("develop"),
            "running",
            Some("m2"),
            1_800_000_600_000,
            Some(1_800_000_660_000),
            None,
            None,
            None,
            None,
            Some("Gemini 3.1 Pro"),
        ),
        make_task(
            "T90",
            "缓存清理界面",
            Some("R20"),
            None,
            Some("develop"),
            "pending",
            Some("m2"),
            1_800_001_560_000,
            None,
            None,
            None,
            None,
            None,
            None,
        ),
    ];
    input_a.task_events.insert(
        "id-T1".into(),
        TaskEventSummary {
            last_seq: 1,
            last_at: 1_800_000_600_000,
            done_result: Some("已交付配色方案".into()),
            ..Default::default()
        },
    );
    input_a.selected_task_details.insert(
        "id-T3".into(),
        SelectedTaskDetailInput {
            prompt: Some("按配色方案实现阅读页切换。".into()),
            dispatch_prompt: None,
            events: vec![DiagramDetailEvent {
                at: 1_800_001_380_000,
                text: "已接手任务".into(),
            }],
        },
    );
    input_a.waits = vec![
        WaitRow {
            id: "D14".into(),
            kind: "decision".into(),
            question: "配色与阅读位置方案确认".into(),
            detail: None,
            options: vec![
                WaitOption {
                    id: "o1".into(),
                    label: "批准方案".into(),
                    description: None,
                },
                WaitOption {
                    id: "o2".into(),
                    label: "附意见退回".into(),
                    description: None,
                },
            ],
            source_session_id: Some("m0".into()),
            source_seq: None,
            state: "resolved".into(),
            resolution: Some(WaitResolution {
                option_id: "o1".into(),
                label: "批准方案".into(),
                via: "page".into(),
                comment: None,
                member_id: None,
            }),
            revision: 2,
            created_at: 1_800_000_600_000,
            updated_at: 1_800_001_140_000,
            resolved_at: Some(1_800_001_140_000),
            resolved_by: Some("page".into()),
            gate_json: Some(json!({"type": "plan"}).to_string()),
            targets: vec!["requirement:R14".into()],
        },
        WaitRow {
            id: "D15".into(),
            kind: "decision".into(),
            question: "PDF 版式与章节目录".into(),
            detail: None,
            options: vec![
                WaitOption {
                    id: "o1".into(),
                    label: "批准方案".into(),
                    description: None,
                },
                WaitOption {
                    id: "o2".into(),
                    label: "附意见退回".into(),
                    description: None,
                },
            ],
            source_session_id: Some("m0".into()),
            source_seq: None,
            state: "open".into(),
            resolution: None,
            revision: 1,
            created_at: 1_800_000_720_000,
            updated_at: 1_800_001_980_000,
            resolved_at: None,
            resolved_by: None,
            gate_json: Some(
                json!({
                    "type": "plan",
                    "name": "PDF-版式与目录方案.md",
                    "markdown": "# 批注导出为 PDF 方案\n\n- A4 竖版"
                })
                .to_string(),
            ),
            targets: vec!["requirement:R15".into()],
        },
    ];

    let snap_a = project_diagram(&input_a, 1_800_002_040_000).unwrap();
    let json_a = serde_json::to_value(&snap_a).unwrap();
    assert_eq!(json_a["schema"], 1);
    assert_eq!(json_a["pendingCount"], 1);
    assert_eq!(json_a["ended"], json!({"total": 12, "items": []}));
    assert_eq!(json_a["requirements"][0]["id"], "R15");
    assert_eq!(json_a["requirements"][0]["summary"], "方案确认");
    assert_eq!(json_a["requirements"][0]["pendingWaitIds"], json!(["D15"]));
    assert_eq!(json_a["requirements"][1]["id"], "R14");
    assert_eq!(json_a["requirements"][1]["summary"], "同时进行 2 项");
    assert_eq!(json_a["requirements"][2]["summary"], "等待额度恢复");
    assert_eq!(
        json_a["requirements"][2]["quotaResetsAt"],
        1_800_014_400_000_u64
    );
    assert_eq!(
        json_a["selected"]["rows"],
        json!([["task:T1"], ["wait:D14"], ["task:T2", "task:T3"]])
    );
    assert_eq!(
        json_a["selected"]["next"],
        json!("审查：合并前核对与视觉校对")
    );
    assert_eq!(
        json_a["selected"]["details"]["task:T3"]["currentAction"],
        json!("运行 npm test -- reader-anchor")
    );

    // 情境 b：選 R15（省略 requirement 亦會自動選置頂的 R15），驗方案正文與 options。
    let mut input_b = input_a.clone();
    input_b.selected_hint = None;
    let json_b =
        serde_json::to_value(project_diagram(&input_b, 1_800_002_040_000).unwrap()).unwrap();
    assert_eq!(json_b["selected"]["id"], "R15");
    assert_eq!(json_b["selected"]["next"], json!("开发：批注导出 PDF 功能"));
    assert_eq!(
        json_b["selected"]["nodes"][1]["document"]["name"],
        json!("PDF-版式与目录方案.md")
    );

    // 情境 c & e：三次連續退回產生返工關卡 D16（returns、candidateIds、target、return 邊、review 詳情）與 R17 複審中。
    let mut input_c = DiagramInput {
        team_id: "demo".into(),
        revision: 128,
        ended_limit: 0,
        selected_hint: Some("R16".into()),
        members: sample_members(true),
        leader_sessions: vec!["m0".into()],
        requirements: vec![
            req_row(
                "R16",
                "阅读时长统计与周报",
                1_800_000_000_000,
                1_800_004_020_000,
                None,
            ),
            req_row(
                "R17",
                "EPUB 目录层级解析",
                1_800_000_000_000,
                1_800_003_900_000,
                None,
            ),
        ],
        tasks: vec![
            make_task(
                "T5",
                "方案",
                Some("R16"),
                None,
                Some("plan"),
                "done",
                Some("m0"),
                1_800_000_000_000,
                Some(1_800_000_000_000),
                Some(1_800_000_480_000),
                None,
                None,
                None,
                Some("Opus 5.5"),
            ),
            make_task(
                "T6",
                "周报折线",
                Some("R16"),
                None,
                Some("develop"),
                "running",
                Some("m2"),
                1_800_000_600_000,
                Some(1_800_000_660_000),
                None,
                None,
                None,
                None,
                Some("Gemini 3.1 Pro"),
            ),
            make_task(
                "T7",
                "时长聚合第 1 轮",
                Some("R16"),
                Some("B3"),
                Some("develop"),
                "done",
                Some("m1"),
                1_800_000_600_000,
                Some(1_800_000_600_000),
                Some(1_800_001_320_000),
                None,
                None,
                None,
                Some("GPT-5.4"),
            ),
            make_task(
                "T8",
                "审查第 1 轮",
                Some("R16"),
                Some("B3"),
                Some("review"),
                "done",
                Some("m4"),
                1_800_001_320_000,
                Some(1_800_001_320_000),
                Some(1_800_001_560_000),
                None,
                Some("T7"),
                None,
                Some("Opus 5.5"),
            ),
            make_task(
                "T9",
                "时长聚合第 2 轮",
                Some("R16"),
                Some("B3"),
                Some("develop"),
                "done",
                Some("m1"),
                1_800_001_560_000,
                Some(1_800_001_560_000),
                Some(1_800_002_520_000),
                Some("T7"),
                None,
                None,
                Some("GPT-5.4"),
            ),
            make_task(
                "T10",
                "审查第 2 轮",
                Some("R16"),
                Some("B3"),
                Some("review"),
                "done",
                Some("m4"),
                1_800_002_520_000,
                Some(1_800_002_520_000),
                Some(1_800_002_580_000),
                None,
                Some("T9"),
                None,
                Some("Opus 5.5"),
            ),
            make_task(
                "T11",
                "时长聚合第 3 轮",
                Some("R16"),
                Some("B3"),
                Some("develop"),
                "done",
                Some("m1"),
                1_800_002_580_000,
                Some(1_800_002_580_000),
                Some(1_800_003_360_000),
                Some("T9"),
                None,
                None,
                Some("GPT-5.4"),
            ),
            make_task(
                "T12",
                "审查第 3 轮",
                Some("R16"),
                Some("B3"),
                Some("review"),
                "done",
                Some("m4"),
                1_800_003_360_000,
                Some(1_800_003_360_000),
                Some(1_800_003_720_000),
                None,
                Some("T11"),
                None,
                Some("Opus 5.5"),
            ),
            // R17：第 2 輪交付後正在複審（T73 reviewOf T72）
            make_task(
                "T71",
                "目录解析初版",
                Some("R17"),
                None,
                Some("develop"),
                "done",
                Some("m1"),
                1_800_001_000_000,
                Some(1_800_001_000_000),
                Some(1_800_002_000_000),
                None,
                None,
                None,
                Some("GPT-5.4"),
            ),
            make_task(
                "T72",
                "目录解析返工",
                Some("R17"),
                None,
                Some("develop"),
                "done",
                Some("m1"),
                1_800_002_200_000,
                Some(1_800_002_200_000),
                Some(1_800_003_000_000),
                Some("T71"),
                None,
                None,
                Some("GPT-5.4"),
            ),
            make_task(
                "T73",
                "目录解析复审",
                Some("R17"),
                None,
                Some("review"),
                "running",
                Some("m4"),
                1_800_003_100_000,
                Some(1_800_003_100_000),
                None,
                None,
                Some("T72"),
                Some("验证：样本书集回归验证"),
                Some("Opus 5.5"),
            ),
        ],
        batches: vec![TeamBatch {
            id: "B3".into(),
            team_id: "demo".into(),
            requirement_id: Some("R16".into()),
            title: "统计第一批".into(),
            status: "running".into(),
            merged_commit: None,
            started_at: 1_800_000_600_000,
            updated_at: 1_800_003_720_000,
            ended_at: None,
            integrating_at: None,
            integration_round: 0,
        }],
        reviews: vec![
            DiagramReviewRow {
                base: FlowReview {
                    id: "20".into(),
                    task_id: "id-T7".into(),
                    reviewer: Some("m4".into()),
                    verdict: "rework".into(),
                    must: 1,
                    should: 1,
                    optional: 0,
                    created_at: 1_800_001_560_000,
                },
                reason: Some("跨时区自然日切分未按用户当地零点对齐".into()),
            },
            DiagramReviewRow {
                base: FlowReview {
                    id: "21".into(),
                    task_id: "id-T9".into(),
                    reviewer: Some("m4".into()),
                    verdict: "rework".into(),
                    must: 1,
                    should: 0,
                    optional: 0,
                    created_at: 1_800_002_580_000,
                },
                reason: Some("跨午夜连续阅读会话未拆成两段计数".into()),
            },
            DiagramReviewRow {
                base: FlowReview {
                    id: "22".into(),
                    task_id: "id-T11".into(),
                    reviewer: Some("m4".into()),
                    verdict: "rework".into(),
                    must: 1,
                    should: 0,
                    optional: 0,
                    created_at: 1_800_003_720_000,
                },
                reason: Some("离线补传缺少时区偏移字段".into()),
            },
            DiagramReviewRow {
                base: FlowReview {
                    id: "30".into(),
                    task_id: "id-T71".into(),
                    reviewer: Some("m4".into()),
                    verdict: "rework".into(),
                    must: 1,
                    should: 0,
                    optional: 0,
                    created_at: 1_800_002_100_000,
                },
                reason: Some("多级目录层级错位".into()),
            },
        ],
        waits: vec![
            WaitRow {
                id: "D6".into(),
                kind: "decision".into(),
                question: "统计方案确认".into(),
                detail: None,
                options: vec![WaitOption {
                    id: "o1".into(),
                    label: "批准方案".into(),
                    description: None,
                }],
                source_session_id: Some("m0".into()),
                source_seq: None,
                state: "resolved".into(),
                resolution: Some(WaitResolution {
                    option_id: "o1".into(),
                    label: "批准方案".into(),
                    via: "page".into(),
                    comment: None,
                    member_id: None,
                }),
                revision: 2,
                created_at: 1_800_000_480_000,
                updated_at: 1_800_000_540_000,
                resolved_at: Some(1_800_000_540_000),
                resolved_by: Some("page".into()),
                gate_json: Some(json!({"type": "plan"}).to_string()),
                targets: vec!["requirement:R16".into()],
            },
            WaitRow {
                id: "D16".into(),
                kind: "decision".into(),
                question: "任务连续退回 3 次，请选择处理方式".into(),
                detail: None,
                options: vec![
                    WaitOption {
                        id: "o1".into(),
                        label: "再试一次".into(),
                        description: None,
                    },
                    WaitOption {
                        id: "o2".into(),
                        label: "换人做".into(),
                        description: None,
                    },
                    WaitOption {
                        id: "o3".into(),
                        label: "先停下".into(),
                        description: None,
                    },
                ],
                source_session_id: Some("m0".into()),
                source_seq: None,
                state: "open".into(),
                resolution: None,
                revision: 1,
                created_at: 1_800_003_720_000,
                updated_at: 1_800_004_020_000,
                resolved_at: None,
                resolved_by: None,
                gate_json: Some(
                    json!({"type": "rework", "taskId": "id-T11", "reviewId": "22"}).to_string(),
                ),
                targets: vec!["task:T11".into()],
            },
        ],
        ..Default::default()
    };
    input_c.task_events.insert(
        "id-T11".into(),
        TaskEventSummary {
            last_seq: 10,
            last_at: 1_800_003_360_000,
            done_result: Some("已交付跨时区时长聚合接口".into()),
            done_changes: Some(DiagramChanges {
                added: 114,
                removed: 38,
            }),
            done_files: vec![
                DiagramFileChange {
                    path: "src/stats/timezone_agg.rs".into(),
                    added: 92,
                    removed: 31,
                },
                DiagramFileChange {
                    path: "src/stats/offline_sync.rs".into(),
                    added: 22,
                    removed: 7,
                },
            ],
            ..Default::default()
        },
    );

    let json_c =
        serde_json::to_value(project_diagram(&input_c, 1_800_004_020_000).unwrap()).unwrap();
    assert_eq!(json_c["requirements"][0]["id"], "R16");
    assert_eq!(json_c["requirements"][0]["summary"], "退回第 3 次");
    assert_eq!(json_c["requirements"][0]["taskCount"], 8);
    assert_eq!(json_c["requirements"][0]["doneCount"], 7);
    assert_eq!(json_c["requirements"][0]["activeCount"], 0);
    assert_eq!(json_c["requirements"][0]["quotaCount"], 1);
    assert_eq!(json_c["requirements"][1]["id"], "R17");
    assert_eq!(json_c["requirements"][1]["summary"], "复审中");
    assert_eq!(
        json_c["selected"]["rows"],
        json!([
            ["task:T5"],
            ["wait:D6"],
            ["task:T6", "task:T7"],
            ["task:T8"],
            ["review:20"],
            ["task:T9"],
            ["task:T10"],
            ["review:21"],
            ["task:T11"],
            ["task:T12"],
            ["review:22"],
            ["wait:D16"]
        ])
    );
    assert_eq!(
        json_c["selected"]["edges"],
        json!([
            {"kind": "return", "source": "review:20", "target": "task:T7"},
            {"kind": "return", "source": "review:21", "target": "task:T9"},
            {"kind": "return", "source": "review:22", "target": "task:T11"}
        ])
    );
    let d16 = json_c["selected"]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == "wait:D16")
        .unwrap();
    assert_eq!(d16["gateType"], "rework");
    assert_eq!(d16["target"], "task:T11");
    assert_eq!(
        d16["returns"],
        json!(["review:20", "review:21", "review:22"])
    );
    assert_eq!(d16["candidateIds"], json!(["m2", "m3", "m4"]));
    assert_eq!(
        json_c["selected"]["details"]["review:22"]["files"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
}

#[test]
fn large_requirement_29_steps_10_parallel_and_29_real_tasks_plus_non_transitive_overlap() {
    // 1. 樣本 d：24 任務（前 14 完成 + 10 並行進行中）+ 1 整合驗證 + 1 合入 + 3 計畫步驟 = 29 畫面節點。
    let mut input = DiagramInput {
        team_id: "demo".into(),
        revision: 200,
        selected_hint: Some("R19".into()),
        members: sample_members(false),
        leader_sessions: vec!["m0".into()],
        requirements: vec![req_row(
            "R19",
            "整书全文检索与高亮定位",
            1_800_000_000_000,
            1_800_002_500_000,
            None,
        )],
        batches: vec![
            TeamBatch {
                id: "B1".into(),
                team_id: "demo".into(),
                requirement_id: Some("R19".into()),
                title: "第 1 批合入".into(),
                status: "merged".into(),
                merged_commit: Some("a1b2c3d".into()),
                started_at: 1_800_000_000_000,
                updated_at: 1_800_001_800_000,
                ended_at: Some(1_800_001_800_000),
                integrating_at: Some(1_800_001_680_000),
                integration_round: 1,
            },
            TeamBatch {
                id: "B2".into(),
                team_id: "demo".into(),
                requirement_id: Some("R19".into()),
                title: "第 2 批".into(),
                status: "running".into(),
                merged_commit: None,
                started_at: 1_800_001_900_000,
                updated_at: 1_800_002_500_000,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            },
        ],
        verifies: vec![FlowVerify {
            id: "job1".into(),
            name: "整合验证".into(),
            commit: "a1b2c3d".into(),
            snapshot: "tree-1".into(),
            status: "passed".into(),
            queued_at: 1_800_001_680_000,
            finished_at: Some(1_800_001_780_000),
            batches: BTreeMap::from([("B1".into(), 1)]),
            ..Default::default()
        }],
        steps: vec![
            StepRow {
                id: "S1".into(),
                requirement_id: "R19".into(),
                stage: "review".into(),
                name: Some("第 2 批代码审查".into()),
                state: "planned".into(),
                ..Default::default()
            },
            StepRow {
                id: "S2".into(),
                requirement_id: "R19".into(),
                stage: "verify".into(),
                name: Some("全文检索回归验证".into()),
                state: "planned".into(),
                ..Default::default()
            },
            StepRow {
                id: "S3".into(),
                requirement_id: "R19".into(),
                stage: "deliver".into(),
                name: Some("第 2 批合入".into()),
                state: "planned".into(),
                ..Default::default()
            },
        ],
        ..Default::default()
    };

    // 前 14 筆完成任務：每筆首尾相接（不重疊，T_i 結束 == T_{i+1} 開始），各自一列。
    for i in 0..14 {
        let start = 1_800_000_000_000 + i * 120_000;
        let end = start + 120_000;
        input.tasks.push(make_task(
            &format!("T{}", 30 + i),
            &format!("已完成步骤 {i}"),
            Some("R19"),
            Some("B1"),
            Some("develop"),
            "done",
            Some("m1"),
            start,
            Some(start),
            Some(end),
            None,
            None,
            Some("不应重复显示的提示"),
            Some("GPT-5.4"),
        ));
    }
    // 10 筆同時進行中的第 2 批任務 -> 合成同一列 10 項。
    for i in 0..10 {
        let start = 1_800_001_900_000 + i * 10_000;
        input.tasks.push(make_task(
            &format!("T{}", 50 + i),
            &format!("并行任务 {i}"),
            Some("R19"),
            Some("B2"),
            Some("develop"),
            "running",
            Some("m1"),
            start,
            Some(start),
            None,
            None,
            None,
            Some("不应重复显示的提示"),
            Some("GPT-5.4"),
        ));
    }

    let snap = project_diagram(&input, 1_800_002_600_000).unwrap();
    assert_eq!(
        snap.requirements[0].summary.as_deref(),
        Some("同时进行 10 项")
    );
    assert_eq!(snap.requirements[0].task_count, 24);
    assert_eq!(snap.requirements[0].done_count, 14);
    assert_eq!(snap.requirements[0].active_count, 10);
    let sel = snap.selected.unwrap();
    assert_eq!(sel.nodes.len(), 29);
    // 有未掛任務的 planned step 時，next 為 None。
    assert_eq!(sel.next, None);
    // 14 單列 + verify + merge + 1 列(10 項) + 3 列(step) = 20 列。
    assert_eq!(sel.rows.len(), 20);
    assert_eq!(sel.rows[16].len(), 10);
    assert_eq!(sel.rows[17], vec!["step:S1"]);
    assert_eq!(sel.rows[18], vec!["step:S2"]);
    assert_eq!(sel.rows[19], vec!["step:S3"]);

    // 2. 另測 29 筆真任務（19 完成 + 10 並行）。
    let mut input_29_real = DiagramInput {
        team_id: "demo".into(),
        revision: 201,
        selected_hint: Some("R29".into()),
        requirements: vec![req_row("R29", "二十九项真任务", 1_000, 50_000, None)],
        ..Default::default()
    };
    for i in 0..19 {
        let s = 1_000 + i * 1_000;
        input_29_real.tasks.push(make_task(
            &format!("T{}", i + 1),
            "完成项",
            Some("R29"),
            None,
            Some("develop"),
            "done",
            Some("m1"),
            s,
            Some(s),
            Some(s + 500),
            None,
            None,
            None,
            None,
        ));
    }
    for i in 19..29 {
        let s = 30_000 + i * 10;
        input_29_real.tasks.push(make_task(
            &format!("T{}", i + 1),
            "并行项",
            Some("R29"),
            None,
            Some("develop"),
            "running",
            Some("m1"),
            s,
            Some(s),
            None,
            None,
            None,
            Some("收尾回归"),
            None,
        ));
    }
    let snap_29 = project_diagram(&input_29_real, 60_000).unwrap();
    let sel_29 = snap_29.selected.unwrap();
    assert_eq!(sel_29.nodes.len(), 29);
    assert_eq!(sel_29.rows.len(), 20);
    assert_eq!(sel_29.rows[19].len(), 10);
    assert_eq!(sel_29.next.as_deref(), Some("收尾回归"));

    // 3. 非傳遞重疊：A=[1000, 3000]、B=[2000, 5000]、C=[4000, 6000]。
    // A 與 B 重疊（2000 < 3000），B 與 C 重疊（4000 < 5000），但 C 開始時 A 已結束（4000 >= 3000），不可併成三項同列。
    let non_trans = DiagramInput {
        team_id: "demo".into(),
        revision: 1,
        requirements: vec![req_row("R1", "非传递重叠", 1_000, 6_000, None)],
        tasks: vec![
            make_task(
                "T1",
                "A",
                Some("R1"),
                None,
                Some("develop"),
                "done",
                Some("m1"),
                1_000,
                Some(1_000),
                Some(3_000),
                None,
                None,
                None,
                None,
            ),
            make_task(
                "T2",
                "B",
                Some("R1"),
                None,
                Some("develop"),
                "done",
                Some("m2"),
                2_000,
                Some(2_000),
                Some(5_000),
                None,
                None,
                None,
                None,
            ),
            make_task(
                "T3",
                "C",
                Some("R1"),
                None,
                Some("develop"),
                "done",
                Some("m3"),
                4_000,
                Some(4_000),
                Some(6_000),
                None,
                None,
                None,
                None,
            ),
        ],
        ..Default::default()
    };
    let rows = project_diagram(&non_trans, 7_000)
        .unwrap()
        .selected
        .unwrap()
        .rows;
    assert_eq!(rows, vec![vec!["task:T1", "task:T2"], vec!["task:T3"]]);
}

#[test]
fn edge_cases_empty_legacy_broken_chain_same_ms_cross_batch_and_after_edges() {
    // 1. 空團隊：selected = null。
    let empty = project_diagram(
        &DiagramInput {
            team_id: "empty".into(),
            revision: 1,
            ..Default::default()
        },
        1_000,
    )
    .unwrap();
    assert!(empty.selected.is_none());
    assert_eq!(empty.pending_count, 0);

    // 2. 斷鏈（round=null）、舊已結束無 finished_at（endedAt=null 且獨立一列）、同毫秒排序、跨批分開、after 邊分開、歷史模型缺值隱藏。
    let mut members = sample_members(false);
    members[1].model = Some("GPT-6.0-New".into());
    let input = DiagramInput {
        team_id: "demo".into(),
        revision: 5,
        members,
        requirements: vec![req_row("R1", "边界测试", 1_000, 9_000, None)],
        batches: vec![
            TeamBatch {
                id: "B1".into(),
                team_id: "demo".into(),
                requirement_id: Some("R1".into()),
                title: "第一批".into(),
                status: "running".into(),
                merged_commit: None,
                started_at: 1_000,
                updated_at: 1_000,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            },
            TeamBatch {
                id: "B2".into(),
                team_id: "demo".into(),
                requirement_id: Some("R1".into()),
                title: "第二批".into(),
                status: "running".into(),
                merged_commit: None,
                started_at: 1_000,
                updated_at: 1_000,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            },
        ],
        tasks: vec![
            // T1：舊歷史任務，status=done 但無 finished_at、無 assigned_model → endedAt=null、獨立一列、不回現任模型 GPT-6.0-New。
            make_task(
                "T1",
                "旧完成无结束时间",
                Some("R1"),
                Some("B1"),
                Some("develop"),
                "done",
                Some("m1"),
                2_000,
                Some(2_000),
                None,
                None,
                None,
                None,
                None,
            ),
            // T2：同毫秒 B1 進行中任務（無 assigned_model，進行中用現任 members.model）。
            make_task(
                "T2",
                "同批进行中",
                Some("R1"),
                Some("B1"),
                Some("develop"),
                "running",
                Some("m1"),
                2_000,
                Some(2_000),
                None,
                None,
                None,
                None,
                None,
            ),
            // T3：同毫秒但屬 B2（跨批不可併列）。
            make_task(
                "T3",
                "跨批进行中",
                Some("R1"),
                Some("B2"),
                Some("develop"),
                "running",
                Some("m2"),
                2_000,
                Some(2_000),
                None,
                None,
                None,
                None,
                None,
            ),
            // T4：斷鏈返工（指向不存在的 T88）且與 T3 有顯式 after 依賴。
            make_task(
                "T4",
                "断链且有前置",
                Some("R1"),
                Some("B2"),
                Some("develop"),
                "running",
                Some("m3"),
                3_000,
                Some(3_000),
                None,
                Some("T88"),
                None,
                None,
                None,
            ),
        ],
        reviews: vec![DiagramReviewRow {
            base: FlowReview {
                id: "rv-same-ms".into(),
                task_id: "id-T1".into(),
                reviewer: Some("m4".into()),
                verdict: "pass".into(),
                must: 0,
                should: 0,
                optional: 0,
                created_at: 2_000,
            },
            reason: None,
        }],
        dependencies: vec![DependencyRow {
            id: "L1".into(),
            before_ref: "task:T3".into(),
            after_ref: "task:T4".into(),
            kind: "requires".into(),
            when_cond: "done".into(),
            created_by: Some("m0".into()),
            created_at: 3_000,
            removed_at: None,
        }],
        ..Default::default()
    };

    let val = serde_json::to_value(project_diagram(&input, 9_000).unwrap()).unwrap();
    let sel = &val["selected"];
    // 同毫秒 2_000：review 在 task 之前；T1 無 finished_at 獨立列；T2(B1) 與 T3(B2) 跨批獨立列；T3 與 T4 因 after 依賴獨立列。
    assert_eq!(
        sel["rows"],
        json!([
            ["review:rv-same-ms"],
            ["task:T1"],
            ["task:T2"],
            ["task:T3"],
            ["task:T4"]
        ])
    );
    let nodes = sel["nodes"].as_array().unwrap();
    let t1 = nodes.iter().find(|n| n["id"] == "task:T1").unwrap();
    assert!(t1["endedAt"].is_null());
    assert!(
        t1.get("model").is_none(),
        "歷史任務無快照時應省略 model：{t1}"
    );
    let t2 = nodes.iter().find(|n| n["id"] == "task:T2").unwrap();
    assert_eq!(t2["model"], "GPT-6.0-New");
    let t4 = nodes.iter().find(|n| n["id"] == "task:T4").unwrap();
    assert!(t4["round"].is_null());
    assert!(t4["reworkOf"].is_null());
    assert_eq!(
        sel["edges"],
        json!([{"kind": "after", "source": "task:T3", "target": "task:T4"}])
    );

    // 不存在的需求回 RequirementNotFound。
    let mut bad = input.clone();
    bad.selected_hint = Some("R404".into());
    assert_eq!(
        project_diagram(&bad, 9_000).unwrap_err(),
        DiagramError::RequirementNotFound("R404".into())
    );
}

#[test]
fn old_sqlite_database_upgrades_idempotently_and_preserves_rows() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("tap-code.sqlite3");
    {
        // 模擬缺少 require_plan_approval、rework_limit、next_hint、assigned_model、reason、gate_json、plan_required 的舊資料庫。
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE teams (
                id TEXT PRIMARY KEY, name TEXT NOT NULL, project_id TEXT NOT NULL,
                auto_worktree INTEGER NOT NULL DEFAULT 1, idle_sleep_minutes INTEGER NOT NULL DEFAULT 10,
                status TEXT NOT NULL DEFAULT 'active', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
            );
            CREATE TABLE team_tasks (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, code TEXT NOT NULL,
                assignee_session_id TEXT, title TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
                worktree_branch TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                requirement_id TEXT, batch_id TEXT, rework_of TEXT
            );
            CREATE TABLE team_requirements (
                team_id TEXT NOT NULL, id TEXT NOT NULL, title TEXT NOT NULL, quote TEXT,
                status TEXT NOT NULL DEFAULT 'open', created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL, finished_at INTEGER, PRIMARY KEY (team_id, id)
            );
            CREATE TABLE team_task_reviews (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                reviewer_session_id TEXT, must_count INTEGER NOT NULL, should_count INTEGER NOT NULL,
                optional_count INTEGER NOT NULL, verdict TEXT NOT NULL, report_path TEXT,
                created_at INTEGER NOT NULL
            );
            CREATE TABLE team_waits (
                team_id TEXT NOT NULL, id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'decision',
                question TEXT NOT NULL, detail TEXT, options_json TEXT NOT NULL,
                source_session_id TEXT, source_seq INTEGER, state TEXT NOT NULL DEFAULT 'open',
                resolution_json TEXT, revision INTEGER NOT NULL DEFAULT 1,
                created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                resolved_at INTEGER, resolved_by TEXT, PRIMARY KEY (team_id, id)
            );
            INSERT INTO teams VALUES ('t1', '旧团队', 'p1', 1, 10, 'active', 100, 100);
            INSERT INTO team_requirements VALUES ('t1', 'R1', '旧需求', '原话', 'open', 100, 100, NULL);
            INSERT INTO team_tasks VALUES ('tk1', 't1', 'T01', 'm1', '旧任务', 'done', NULL, 100, 200, 'R1', NULL, NULL);
            INSERT INTO team_task_reviews VALUES ('rv1', 't1', 'tk1', 'm4', 0, 1, 0, 'pass', NULL, 200);
            INSERT INTO team_waits VALUES ('t1', 'D1', 'decision', '旧等待', NULL, '[]', 'm0', NULL, 'open', NULL, 1, 150, 150, NULL, NULL);",
        )
        .unwrap();
    }

    // 連續開啟兩次驗證冪等升級。
    let store1 = Store::open(dir.path()).unwrap();
    drop(store1);
    let store2 = Store::open(dir.path()).unwrap();
    let loaded_team = load_team(&store2, "t1").unwrap().unwrap();
    assert!(!loaded_team.require_plan_approval);
    assert_eq!(loaded_team.rework_limit, 3);
    let conn = store2.0.lock().unwrap();
    let reqs = dashboard::read_requirements(&conn, "t1").unwrap();
    assert_eq!(reqs.len(), 1);
    assert!(!reqs[0].plan_required);
    let tasks = read_diagram_tasks(&conn, "t1").unwrap();
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].next_hint, None);
    assert_eq!(tasks[0].assigned_model, None);
    let reviews = read_diagram_reviews(&conn, "t1").unwrap();
    assert_eq!(reviews.len(), 1);
    assert_eq!(reviews[0].reason, None);
    let waits = flow_waits::read_waits(&conn, "t1").unwrap();
    assert_eq!(waits.len(), 1);
    assert_eq!(waits[0].gate_json, None);
}

#[test]
fn scale_benchmark_1000_tasks_150_batches_and_single_requirement_incremental_recompute() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    let team = TeamRecord {
        id: "scale".into(),
        name: "规模测试".into(),
        project_id: "p1".into(),
        auto_worktree: false,
        idle_sleep_minutes: 30,
        notify_leader: true,
        require_plan_approval: false,
        rework_limit: DEFAULT_REWORK_LIMIT,
        watchdog_profile: watchdog::Profile::Standard,
        status: "active".into(),
        created_at: 1_000_000,
        updated_at: 1_000_000,
    };
    {
        let mut conn = store.0.lock().unwrap();
        let tx = conn.transaction().unwrap();
        tx.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('scale', '规模测试', 'p1', 0, 30, 'active', 1000000, 1000000)",
            [],
        )
        .unwrap();
        // 50 個需求（40 開放、10 已完成）、150 個批次、1000 項任務、3000 筆事件。
        for r in 1..=50 {
            let status = if r <= 40 { "open" } else { "done" };
            let fin: Option<i64> = (r > 40).then_some(2_000_000 + r * 1_000);
            tx.execute(
                "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at)
                 VALUES ('scale', ?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    format!("R{r}"),
                    format!("规模需求 {r}"),
                    format!("用户原始描述 {r}"),
                    status,
                    1_000_000 + r * 100,
                    1_500_000 + r * 1_000,
                    fin,
                ],
            )
            .unwrap();
        }
        for b in 1..=150 {
            let r = ((b - 1) % 50) + 1;
            let status = if b % 3 == 0 { "merged" } else { "running" };
            let ended = (status == "merged").then_some(1_800_000 + b * 100);
            tx.execute(
                "INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at, integrating_at, integration_round)
                 VALUES ('scale', ?1, ?2, ?3, ?4, 'abc1234', ?5, ?6, ?7, ?8, 1)",
                params![
                    format!("B{b}"),
                    format!("R{r}"),
                    format!("第 {b} 批"),
                    status,
                    1_100_000 + b * 100,
                    1_800_000 + b * 100,
                    ended,
                    ended,
                ],
            )
            .unwrap();
        }
        for t in 1..=1_000 {
            let b = ((t - 1) % 150) + 1;
            let r = ((b - 1) % 50) + 1;
            let done = t <= 920;
            let status = if done { "done" } else { "running" };
            let created = 1_200_000 + (t as i64) * 500;
            let finished = done.then_some(created + 300);
            let stage = match t % 4 {
                0 => "review",
                1 => "plan",
                _ => "develop",
            };
            let tid = format!("tk-{t}");
            let code = format!("T{t:04}");
            tx.execute(
                "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at, requirement_id, batch_id, stage, next_hint, assigned_model)
                 VALUES (?1, 'scale', ?2, 'm1', ?3, ?4, ?5, ?6, ?7, ?6, ?8, ?9, ?10, ?11, '下一步验证', 'GPT-5.4')",
                params![
                    tid,
                    code,
                    format!("大规模合成任务 {t}"),
                    format!("详细任务要求 {t}"),
                    status,
                    created,
                    finished.unwrap_or(created),
                    finished,
                    format!("R{r}"),
                    format!("B{b}"),
                    stage,
                ],
            )
            .unwrap();
            for k in [
                "dispatch",
                "task_progress",
                if done { "task_done" } else { "member_update" },
            ] {
                tx.execute(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES ('scale', ?1, 'm1', ?2, ?3, ?4)",
                    params![
                        k,
                        tid,
                        json!({"summary": format!("{k} {code}"), "text": format!("{k} {code}")}).to_string(),
                        created + 100,
                    ],
                )
                .unwrap();
            }
        }
        tx.commit().unwrap();
    }

    let members = sample_members(false);
    let query = FlowQuery {
        view: Some("diagram".into()),
        requirement: Some("R40".into()),
        ended: Some(0),
    };

    let t0 = Instant::now();
    let (cold_snap, cold_recomputed) = build_diagram_with_store(
        &store,
        &team,
        1,
        members.clone(),
        vec!["backend".into()],
        &query,
        1_000_000,
        3_000_000,
    )
    .unwrap();
    let cold_ms = t0.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(cold_snap.requirements.len(), 40);
    assert_eq!(cold_snap.ended.total, 10);
    assert_eq!(cold_recomputed, 50);

    let t1 = Instant::now();
    let (_, warm_recomputed) = build_diagram_with_store(
        &store,
        &team,
        1,
        members.clone(),
        vec!["backend".into()],
        &query,
        1_000_000,
        3_000_001,
    )
    .unwrap();
    let warm_ms = t1.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(warm_recomputed, 0, "未變動時不應重算任何需求列");

    // 只更新 R40 底下一筆任務並新增一筆事件：50 個需求中只能重算 R40 這 1 個需求！
    {
        let conn = store.0.lock().unwrap();
        let target_tid: String = conn
            .query_row(
                "SELECT id FROM team_tasks WHERE team_id = 'scale' AND requirement_id = 'R40' LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE team_tasks SET updated_at = 3000500 WHERE id = ?1",
            [&target_tid],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('scale', 'task_progress', 'm1', ?1, '{\"summary\":\"增量进展\",\"text\":\"增量进展\"}', 3000500)",
            [&target_tid],
        )
        .unwrap();
    }

    let t2 = Instant::now();
    let (inc_snap, inc_recomputed) = build_diagram_with_store(
        &store,
        &team,
        2,
        members,
        vec!["backend".into()],
        &query,
        1_000_000,
        3_000_600,
    )
    .unwrap();
    let inc_ms = t2.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(
        inc_recomputed, 1,
        "單一需求更新時只能重算該需求（預期 1，實際 {inc_recomputed}）"
    );
    assert!(inc_snap.selected.is_some());
    println!(
        "[diagram-benchmark 1000-tasks/150-batches/50-reqs/3000-events] cold={cold_ms:.2}ms warm={warm_ms:.2}ms incremental_1req={inc_ms:.2}ms (recomputed={inc_recomputed}/50)"
    );
    assert!(
        inc_ms < 200.0,
        "1000 任務增量單次讀取應足夠快（實際 {inc_ms:.2}ms）"
    );
}

#[test]
fn production_scale_benchmark_37000_events_12mb_1030_tasks_170_batches_155_requirements() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    let team = TeamRecord {
        id: "prod-scale".into(),
        name: "正式规模基准".into(),
        project_id: "p1".into(),
        auto_worktree: false,
        idle_sleep_minutes: 30,
        notify_leader: true,
        require_plan_approval: false,
        rework_limit: DEFAULT_REWORK_LIMIT,
        watchdog_profile: watchdog::Profile::Standard,
        status: "active".into(),
        created_at: 1_000_000,
        updated_at: 1_000_000,
    };

    let mut total_payload_bytes: usize = 0;
    let total_events: usize = 37_000;
    {
        let mut conn = store.0.lock().unwrap();
        let tx = conn.transaction().unwrap();
        tx.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('prod-scale', '正式规模基准', 'p1', 0, 30, 'active', 1000000, 1000000)",
            [],
        )
        .unwrap();

        // 155 項需求（35 開放、120 已完成）。
        for r in 1..=155_i64 {
            let status = if r <= 35 { "open" } else { "done" };
            let fin = (r > 35).then_some(3_000_000 + r * 1_000);
            tx.execute(
                "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at)
                 VALUES ('prod-scale', ?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    format!("R{r}"),
                    format!("正式规模需求 {r}"),
                    format!("用户原始需求说明第 {r} 项"),
                    status,
                    1_000_000 + r * 500,
                    2_000_000 + r * 500,
                    fin,
                ],
            )
            .unwrap();
        }

        // 170 個批次。
        for b in 1..=170_i64 {
            let r = ((b - 1) % 155) + 1;
            let status = if b <= 130 { "merged" } else { "running" };
            let ended = (status == "merged").then_some(2_400_000 + b * 100);
            tx.execute(
                "INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at, integrating_at, integration_round)
                 VALUES ('prod-scale', ?1, ?2, ?3, ?4, 'a1b2c3d4', ?5, ?6, ?7, ?8, 1)",
                params![
                    format!("B{b}"),
                    format!("R{r}"),
                    format!("第 {b} 批次"),
                    status,
                    1_100_000 + b * 100,
                    2_400_000 + b * 100,
                    ended,
                    ended,
                ],
            )
            .unwrap();
        }

        // 1,030 項任務（使用四位數 T0001..T1030）。
        for t in 1..=1_030_usize {
            let b = ((t - 1) % 170) + 1;
            let r = ((b - 1) % 155) + 1;
            let done = r > 35 || t % 5 != 0;
            let status = if done { "done" } else { "running" };
            let created = 1_200_000 + (t as i64) * 500;
            let finished = done.then_some(created + 350);
            let stage = match t % 5 {
                0 => "review",
                1 => "plan",
                2 => "verify",
                _ => "develop",
            };
            let tid = format!("ptk-{t:04}");
            let code = format!("T{t:04}");
            tx.execute(
                "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at, requirement_id, batch_id, stage, next_hint, assigned_model)
                 VALUES (?1, 'prod-scale', ?2, 'm1', ?3, ?4, ?5, ?6, ?7, ?6, ?8, ?9, ?10, ?11, '进入下一步审查与验证', 'GPT-5.4')",
                params![
                    tid,
                    code,
                    format!("正式规模合成任务 {t:04}"),
                    format!("请完成模块 {t:04} 的实现、边界检查与回归测试"),
                    status,
                    created,
                    finished.unwrap_or(created),
                    finished,
                    format!("R{r}"),
                    format!("B{b}"),
                    stage,
                ],
            )
            .unwrap();
        }

        // 2 筆開放關卡／等待（讓 pendingCount 與選中需求方案載入路徑一併覆蓋）。
        let plan_gate_json = json!({
            "type": "plan",
            "name": "docs/r1-architecture.md",
            "markdown": "# R1 实施方案\n\n".to_string() + &"详细章节说明与边界验证要点。\n".repeat(120),
        })
        .to_string();
        let plan_opts = serde_json::to_string(&vec![
            json!({"id": "o1", "label": "批准方案"}),
            json!({"id": "o2", "label": "附意见退回"}),
        ])
        .unwrap();
        tx.execute(
            "INSERT INTO team_waits (team_id, id, kind, question, options_json, state, revision, created_at, updated_at, gate_json)
             VALUES ('prod-scale', 'D1', 'decision', '请确认 R1 实施方案', ?1, 'open', 1, 2500000, 2500000, ?2)",
            params![plan_opts, plan_gate_json],
        )
        .unwrap();
        tx.execute(
            "INSERT INTO team_wait_targets (team_id, wait_id, target_ref) VALUES ('prod-scale', 'D1', 'requirement:R1')",
            [],
        )
        .unwrap();

        // 37,000 筆事件，payload_json 合計約 12 MB（平均每筆 ~340 bytes）。
        let padding_note = "合成任务进度与上下文摘要记录，用于逼近真实团队事件负载体积：涵盖命令输出摘要、阶段检查与改动。".repeat(2);
        let mut ev_stmt = tx
            .prepare(
                "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                 VALUES ('prod-scale', ?1, 'm1', ?2, ?3, ?4)",
            )
            .unwrap();
        for i in 0..total_events {
            let t = (i % 1_030) + 1;
            let tid = format!("ptk-{t:04}");
            let code = format!("T{t:04}");
            let kind = match i % 18 {
                0 => "dispatch",
                1..=9 => "task_progress",
                10..=14 => "reply",
                15..=16 => "member_update",
                _ => "task_done",
            };
            let payload = if kind == "task_done" {
                json!({
                    "summary": format!("已完成 {code} 的核心实现与单元测试验证"),
                    "text": format!("任务 {code} 交付：{padding_note}"),
                    "diff": {"added": 48, "removed": 12},
                    "diffFiles": [
                        {"path": format!("server/src/mod_{t:04}.rs"), "added": 36, "removed": 10},
                        {"path": format!("server/tests/mod_{t:04}.rs"), "added": 12, "removed": 2}
                    ]
                })
                .to_string()
            } else if kind == "dispatch" {
                json!({
                    "text": format!("已将任务 {code} 分派给「开发」"),
                    "prompt": format!("执行 {code}：{padding_note}")
                })
                .to_string()
            } else {
                json!({
                    "summary": format!("{kind} #{i} ({code})"),
                    "text": format!("[{code}] 第 {i} 笔事件：{padding_note}")
                })
                .to_string()
            };
            total_payload_bytes += payload.len();
            ev_stmt
                .execute(params![kind, tid, payload, 1_300_000 + (i as i64) * 20])
                .unwrap();
        }
        drop(ev_stmt);
        tx.commit().unwrap();
    }

    let payload_mib = total_payload_bytes as f64 / (1024.0 * 1024.0);
    assert!(
        (11.5..=13.5).contains(&payload_mib),
        "事件 payload 總量應接近 12 MB（實際 {payload_mib:.2} MiB）"
    );

    invalidate_diagram_cache(&store, "prod-scale");
    let members = sample_members(false);
    let query = FlowQuery {
        view: Some("diagram".into()),
        requirement: Some("R1".into()),
        ended: Some(0),
    };

    // 1. 首次讀取（cold read）：短鎖取出原始列，鎖外解析並投影 155 項需求與選中需求詳情。
    let t_cold = Instant::now();
    let (cold_snap, cold_recomputed) = build_diagram_with_store(
        &store,
        &team,
        10,
        members.clone(),
        vec!["backend".into()],
        &query,
        1_000_000,
        4_000_000,
    )
    .unwrap();
    let cold_read_ms = t_cold.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(cold_snap.requirements.len(), 35);
    assert_eq!(cold_snap.ended.total, 120);
    assert_eq!(cold_snap.pending_count, 1);
    assert!(cold_snap.selected.is_some());

    // 2. 內容沒變時的讀取（unchanged warm read）。
    let t_warm = Instant::now();
    let (warm_snap, warm_recomputed) = build_diagram_with_store(
        &store,
        &team,
        10,
        members,
        vec!["backend".into()],
        &query,
        1_000_000,
        4_000_001,
    )
    .unwrap();
    let unchanged_read_ms = t_warm.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(warm_recomputed, 0);
    assert_eq!(warm_snap.pending_count, 1);

    // 先在 rev=10 建立一次 pending_cache，模擬線上穩定運行後新增 1 筆事件（rev=11）。
    assert_eq!(
        diagram_pending_count_with_store(&store, &team, 10, 1_000_000).unwrap(),
        1
    );
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('prod-scale', 'task_progress', 'm1', 'ptk-0001', '{\"summary\":\"新增单笔进度\",\"text\":\"新增单笔进度\"}', 4000500)",
            [],
        )
        .unwrap();
    }

    // 3. 只多一筆事件時的 flowPendingCount。
    let t_pending = Instant::now();
    let pending_after_plus_one =
        diagram_pending_count_with_store(&store, &team, 11, 1_000_000).unwrap();
    let plus_one_pending_ms = t_pending.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(pending_after_plus_one, 1);

    println!(
        "[production-diagram-benchmark events={total_events} payload={payload_mib:.2}MiB tasks=1030 batches=170 reqs=155] cold_read={cold_read_ms:.3}ms (recomputed={cold_recomputed}) unchanged_read={unchanged_read_ms:.3}ms (recomputed={warm_recomputed}) plus_one_event_flowPendingCount={plus_one_pending_ms:.3}ms"
    );
}

#[test]
fn queued_task_has_no_started_at_delivered_or_written_starts_timing_and_waiting_for_task_updates_cache(
) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    let team = TeamRecord {
        id: "queue-demo".into(),
        name: "队列测试".into(),
        project_id: "proj-q".into(),
        auto_worktree: false,
        idle_sleep_minutes: 30,
        notify_leader: true,
        require_plan_approval: false,
        rework_limit: DEFAULT_REWORK_LIMIT,
        watchdog_profile: watchdog::Profile::Standard,
        status: "active".into(),
        created_at: 1_000,
        updated_at: 1_000,
    };

    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('queue-demo', '队列测试', 'proj-q', 0, 30, 'active', 1000, 1000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_requirements (id, team_id, title, quote, status, created_at, updated_at)
             VALUES ('R1', 'queue-demo', '排队与起算测试', '核对排队耗时与等待前序任务', 'open', 1_000, 2_000)",
            [],
        )
        .unwrap();
        // T1：成員 m1 正在執行的前序任務（於 2_500 送達）。
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, requirement_id, stage)
             VALUES ('id-T1', 'queue-demo', 'T1', 'm1', '前序核心接口', '实现接口', 'running', 1_200, 2_500, 2_500, 'R1', 'develop')",
            [],
        )
        .unwrap();
        // T2：派給同一成員 m1、仍在佇列中（尚未送達、attempt 僅 queued_at=1_500 無 written_at）。
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, requirement_id, stage)
             VALUES ('id-T2', 'queue-demo', 'T2', 'm1', '后续客户端联动', '接入新接口', 'running', 1_500, 1_500, NULL, 'R1', 'develop')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, write_state)
             VALUES ('att-T2-q', 'queue-demo', 'id-T2', 'm1', 'q-2', 'assign', 'd2', 1_500, NULL, 'queued')",
            [],
        )
        .unwrap();
        // T3：舊資料無 delivered_at，第 1 次排隊未寫入（queued_at=1_600），第 2 次於 4_200 真正寫入 CLI（write_state='written'）。
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, requirement_id, stage)
             VALUES ('id-T3', 'queue-demo', 'T3', 'm2', '旧记录无送达时刻但已写入', '核对写入时刻', 'running', 1_600, 4_200, NULL, 'R1', 'develop')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, write_state)
             VALUES ('att-T3-1', 'queue-demo', 'id-T3', 'm2', 'q-3a', 'assign', 'd3a', 1_600, NULL, 'failed'),
                    ('att-T3-2', 'queue-demo', 'id-T3', 'm2', 'q-3b', 'retry', 'd3b', 2_000, 4_200, 'written')",
            [],
        )
        .unwrap();
    }

    let query = FlowQuery {
        view: Some("diagram".into()),
        requirement: Some("R1".into()),
        ended: Some(0),
    };

    // 1. m1 目前 turn_task_id 指向 id-T1：T2 為 queued，startedAt 為 null，且 waitingForTask = "T1"；
    //    T1 從送達時刻 2_500 起算；T3 從寫入時刻 4_200 起算（不用排隊時刻 1_600／2_000）；
    //    需求 activeCount 只算 T1 與 T3（2 項），summary 顯示「同时进行 2 项 · 排队 1 项」。
    let mut members = sample_members(false);
    members[1].turn_task_id = Some("id-T1".into());
    members[2].turn_task_id = Some("id-T3".into());

    let (snap1, recomputed1) = build_diagram_with_store(
        &store,
        &team,
        1,
        members.clone(),
        Vec::new(),
        &query,
        1_000,
        6_000,
    )
    .unwrap();
    assert_eq!(recomputed1, 1);
    assert_eq!(snap1.requirements[0].active_count, 2);
    assert_eq!(
        snap1.requirements[0].summary.as_deref(),
        Some("同时进行 2 项 · 排队 1 项")
    );
    let j1 = serde_json::to_value(&snap1).unwrap();
    let nodes1 = j1["selected"]["nodes"].as_array().unwrap();
    let n_t1 = nodes1.iter().find(|n| n["id"] == "task:T1").unwrap();
    let n_t2 = nodes1.iter().find(|n| n["id"] == "task:T2").unwrap();
    let n_t3 = nodes1.iter().find(|n| n["id"] == "task:T3").unwrap();
    assert_eq!(n_t1["state"], "running");
    assert_eq!(n_t1["startedAt"], json!(2_500));
    assert!(n_t1.get("waitingForTask").is_none());

    assert_eq!(n_t2["state"], "queued");
    assert_eq!(n_t2["startedAt"], Value::Null);
    assert_eq!(n_t2["waitingForTask"], json!("T1"));

    assert_eq!(n_t3["state"], "running");
    assert_eq!(n_t3["startedAt"], json!(4_200));

    // 2. 已開始過的 T1，即使成員 m1 中途先處理別的事（turn_task_id 暫時改為空或別項），T1 仍維持 running 不跳回 queued。
    let mut members_detour = members.clone();
    members_detour[1].turn_task_id = None;
    let (snap_detour, _) = build_diagram_with_store(
        &store,
        &team,
        1,
        members_detour,
        Vec::new(),
        &query,
        1_000,
        6_500,
    )
    .unwrap();
    let j_detour = serde_json::to_value(&snap_detour).unwrap();
    let detour_nodes = j_detour["selected"]["nodes"].as_array().unwrap();
    let detour_t1 = detour_nodes.iter().find(|n| n["id"] == "task:T1").unwrap();
    let detour_t2 = detour_nodes.iter().find(|n| n["id"] == "task:T2").unwrap();
    assert_eq!(detour_t1["state"], "running");
    assert!(detour_t2.get("waitingForTask").is_none());

    // 3. 前一項任務 T1 結束（status='done'）後：即使熱快取仍在，waitingForTask 消失；隨後 T2 於 7_000 送達，startedAt 從 7_000 起算。
    //    另測試跨需求：若 T1 在別的需求結束而本需求僅有 T2 排隊，requirement_fingerprint 因 turn_task_id 目標狀態變更而重算。
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "UPDATE team_tasks SET status = 'done', finished_at = 6_800, updated_at = 6_800 WHERE id = 'id-T1'",
            [],
        )
        .unwrap();
    }
    let (snap_after_t1, recomputed_after_t1) = build_diagram_with_store(
        &store,
        &team,
        2,
        members.clone(),
        Vec::new(),
        &query,
        1_000,
        6_900,
    )
    .unwrap();
    assert!(recomputed_after_t1 >= 1);
    assert_eq!(snap_after_t1.requirements[0].active_count, 1);
    assert_eq!(
        snap_after_t1.requirements[0].summary.as_deref(),
        Some("开发中 · 排队 1 项")
    );
    let j_after = serde_json::to_value(&snap_after_t1).unwrap();
    let after_t2 = j_after["selected"]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == "task:T2")
        .unwrap();
    assert_eq!(after_t2["state"], "queued");
    assert_eq!(after_t2["startedAt"], Value::Null);
    assert!(
        after_t2.get("waitingForTask").is_none(),
        "前序任务 T1 已完成后 waitingForTask 必须消失"
    );

    // T2 正式送達（delivered_at = 7_000）：轉為 running 且 startedAt = 7_000（不含 1_500..7_000 的排隊時間）。
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "UPDATE team_tasks SET delivered_at = 7_000, updated_at = 7_000 WHERE id = 'id-T2'",
            [],
        )
        .unwrap();
        conn.execute(
            "UPDATE team_task_attempts SET written_at = 7_000, write_state = 'written' WHERE id = 'att-T2-q'",
            [],
        )
        .unwrap();
    }
    members[1].turn_task_id = Some("id-T2".into());
    let (snap_delivered, _) =
        build_diagram_with_store(&store, &team, 3, members, Vec::new(), &query, 1_000, 8_000)
            .unwrap();
    assert_eq!(snap_delivered.requirements[0].active_count, 2);
    assert_eq!(
        snap_delivered.requirements[0].summary.as_deref(),
        Some("同时进行 2 项")
    );
    let j_del = serde_json::to_value(&snap_delivered).unwrap();
    let del_t2 = j_del["selected"]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == "task:T2")
        .unwrap();
    assert_eq!(del_t2["state"], "running");
    assert_eq!(del_t2["startedAt"], json!(7_000));
    assert!(del_t2.get("waitingForTask").is_none());
}
