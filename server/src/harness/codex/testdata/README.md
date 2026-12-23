# Codex 记录核对样本

`0.166.0-parent.jsonl` 与 `0.166.0-child.jsonl` 保留原有主会话、子代理及恢复流程的回归样本。

`0.170.0.jsonl` 从本机 CLI 0.170.0 写入的真实记录截取，包含会话信息、设置、回复、用量、用户消息与工具搜索。样本来自数段记录，保留各行结构和关联的调用标识，不代表连续的一轮。私人文本、路径和标识已替换；模型名称、token 数及种类字段保留。

`agent-communication.jsonl` 从本机 0.170.0 的记录截取，结构也见于报告中的 0.166.0：代理间 `agent_message`、`SubAgentActivity` 和 `inter_agent_communication_metadata`。前者按 author 与 recipient 投递给其他代理，不是给用户的回复；最后一项仅控制是否唤醒。两者略过。`SubAgentActivity` 已由子代理扫描器读取，补入体检的已读取清单。

外挂 v6 新增 `tool_search_call` 与 `tool_search_output`：显示查询与找到的工具名称，按 call_id 关联，避免重复显示，不把工具说明与参数定义放进对话。空结果和失败结果分别显示，向前翻页后到达的结果也可与原步骤关联。

## 子代理 v1 与 v2（0.170.0，2026-12-11）

`0.170.0-v1-parent.jsonl`、`0.170.0-v1-child.jsonl`、`0.170.0-v2-parent.jsonl`、`0.170.0-v2-child.jsonl` 由本机 CLI 0.170.0 写入。录制使用全新的 `CODEX_HOME`、`HOME` 与一次性工作区，模型改为连接本机假 Responses 服务（只监听 127.0.0.1）；没有读取或复制用户的设置与凭据，没有连接真实模型服务，子代理只回复文字，不执行命令、不改文件。录制与精简工具在 `record/`：

```bash
SCENARIO=redispatch bash server/src/harness/codex/testdata/record/record_codex.sh <输出目录>
python3 -I server/src/harness/codex/testdata/record/trim_rollouts.py <输出目录> server/src/harness/codex/testdata
```

`trim_rollouts.py` 只去掉与子代理判断无关、体积大的行（`base_instructions`、developer 指示、`world_state`、`turn_context`、token 用量），其余照原样保留（含 ordinal 与时间），临时目录替换为 `/work/demo`、`/home/demo`，并做隐私检查（`</root>` 与 `/root/<任务>` 是 codex 的标签与代理路径，不是文件路径）。

记录内容（父对话开出一个子代理 → 等待 → 再派一次 → 等待 → 结束）：

- v1（`multi_agent_v1`）：`spawn_agent` 的 `CollabAgentToolCall` 带子代理的对话 ID；子代理完成时父对话收到 `<subagent_notification>`（`agent_path` 是子代理的对话 ID，`status` 是 `{"completed":"OK"}`）；`send_input` 的参数是 `target` 与 `message`（`resume_agent` 才用 `id`）；再次派工后子代理写新的 `task_started` 与 `task_complete`，没有第二次通知。
- v2（`collaboration`，`-c features.multi_agent_v2=true`）：工具为 `spawn_agent`（`task_name`、`message`）、`send_message`、`followup_task`、`interrupt_agent`、`wait_agent`、`list_agents`；`spawn_agent` 的结果是 `{"task_name":"/root/<任务>"}`；父对话以 `SubAgentActivity` 记录 `started`、`completed`，`followup_task` 记录 `interacted`；没有 `<subagent_notification>`；子代理的结果以 `agent_message`（`FINAL_ANSWER`）送回父对话；子代理记录前 `subagent_history_start_ordinal` 行是从父对话复制的上下文（含一次 `turn_aborted`）。
- 尚未录到：v1 的 `close_agent`、v2 的 `interrupt_agent` 与中断、错误时的通知或 `SubAgentActivity` 种类。这些情况照子代理自己的记录（`turn_aborted`）判断，不猜测父对话的文字。

## 0.177.3 记录格式核对（v11，2026-12-13）

`0.177.3.jsonl` 与 `0.177.3-guardian.jsonl` 为依据 0.177.3／0.177.1／0.171.0-alpha.13.2 体检报告结构与公开源码合成的去识别化样本（本机仅安装 0.170.0，未读取或改写用户凭据，未使用真实账号调用模型）：

- `event_msg / raw_response_completed`：自动审查（guardian，`codex-auto-review`）模型每次响应的用量；同一份用量另由自动审查自己的 rollout（`thread_source = guardian_review`、带 `parent_thread_id`，见 `0.177.3-guardian.jsonl`）的 `token_count` 记录，汇总时并入父对话，此处跳过以避免重复统计，也不作为主对话上下文长度。
- `event_msg / item_completed`（`item.type = "Extension"`）：按 `action.type` 细分；`action.type = "search"` 映射为 `WebSearch` 步骤（标题显示查询与结果数），`action.type = "openPage"` 映射为 `WebFetch` 步骤（摘要为 `action.url`），展开后以 Markdown 链接列出标题与域名；其他未知 `action.type` 保持未识别。
- `response_item / configuration_update`（0.171.0-alpha.13.2 起）：`harness_authored_configuration: true` 为 CLI 内置设置变更，归入 `skipped`；若出现 `client_authored: true`，生效的模型与思考强度仍由相邻的 `turn_context`／`thread_settings_applied` 反映到状态栏，不另在对话中显示。
- 重新连接状态（`cli.reconnecting`）：依 `openai/codex`（tag `rust-v0.177.3`）源码，`codex-rs/rollout/src/policy.rs:220` 将 `EventMsg::StreamError` 列为暂态事件、不写入 rollout；重连提示只在 TUI 底部状态栏显示（`codex-rs/tui/src/chatwidget/streaming.rs:523-533`、`protocol.rs:292-308`、`reconnect.rs:64-72`、`status_indicator_widget.rs:303-363`），收到下一笔非重试通知即恢复或隐藏（`protocol.rs:68-77`、`chatwidget.rs:1030-1034`）。因此改由 Codex 外挂通过通用终端画面接口判读状态栏（`Reconnecting... n/m`、`Reconnecting... waiting for network`、`Server is busy, reconnecting n/m`、`Reconnecting to server…`），同时保留 rollout `stream_error` 解析作为旧版／未来写入时的 60 秒时效备援。
