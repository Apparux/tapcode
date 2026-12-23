# Claude Code 核对样本与录制说明

## 2.1.321 样本

`2.1.321.jsonl` 来自本机 CLI 写入的真实记录，包含子代理的提问、思考、回复及用量，以及问题报告中的 `read_truncation_notice` 与 `tools-used`。私人文本、目录和标识已替换，字段结构与 token 数保留。

`read_truncation_notice` 的 `renderedRole` 为 `system`，内容是告知模型 Read 只返回部分行、应使用哪个 offset 继续读取；不作为新的用户消息或工具结果显示。`tools-used` 仅列出工具名称，不包含调用或结果。`attachment / directory` 为用户以 `@` 引用文件夹时附给模型的目录清单，与 `attachment / file` 同类（用户消息中已保留 `@` 引用，不重复显示）。三者登记为略过，不改变原有对话读取方式，因此只改归类时不递增外挂版本。

`2.1.321-subagents.jsonl` 为子代理状态判定核对样本（私人内容与标识已替换），包含 CLI 合成的额度错误中止行（`isApiErrorMessage: true`、`stop_reason: "stop_sequence"`）、模型拒绝行（`stop_reason: "refusal"`）、用户中断行（`[Request interrupted by user]`）以及主对话的 `TaskStop` 工具调用行。

## 2.1.347 完整核对样本与 `api-request-route`

`2.1.347.jsonl`（主对话，75 行）与 `2.1.347-subagent.jsonl`（子代理 `a7ae3085e3f99f264`，15 行）由 `record/` 下的隔离录制脚本运行官方 Claude Code 2.1.347 产生（标识、目录与端口已去识别化），覆盖对话解析、子代理、用量与体检全部链路：
- `api-request-route`（主对话第 1、24、42、55、59、74 行）：仅包含 `type`、`sessionId`、`provider`、`credential` 四个字段，无 `uuid`、时间或消息内容，是 CLI 记录本次 API 请求所走服务商与凭据类型的内部记录，登记为 `skipped` 且不影响对话、子代理状态或用量统计。
- 第 1 轮（执行命令、修改文件、启动子代理）：第 4 行用户提问；第 20–21、25 行 `Bash` 执行与输出；第 31–32 行 `Edit` 修改 `README.md` 与结果；第 37–38 行 `Agent` 启动子代理与返回；第 45–46 行回复；第 49、52–53 行子代理完成通知（`<task-notification>`）与主对话收尾；第 56 行 `cost-state`。
- 第 2 轮（`--resume` 恢复）：第 60 行恢复后的新提问；第 65–66 行 `Read` 读取更新后的 `README.md`；第 70–71 行回复总结；第 73 行 `mode`；第 75 行 `cost-state`。
- 子代理记录 `2.1.347-subagent.jsonl`：第 1 行子代理提示，第 2–12 行内部附件与 `api-request*`，第 13–14 行思考与回复文本，第 15 行 `attachment / prompt_snapshot`。

核对确认除 `api-request-route` 归入 `skipped` 外，其余全部记录类型与读写方式均与 2.1.321 一致，外挂 `checked` 更新为 `2.1.347`，版本维持 `14`。

此外，针对 2.1.347 在启用 git worktree（`--worktree` 或 `EnterWorktree`）及触发返回 `additionalContext` 的 hook 时写入的三类记录，已在隔离环境以官方 2.1.347 实测核对并归入 `skipped`（对话事件读取方式不变，外挂版本维持 `14`）：
- `relocated`：仅含 `type`、`sessionId`、`relocatedCwd`，无 `uuid` 与时间，记录会话记录搬移至 `.claude/worktrees/<名称>` 后的工作目录（搬移后的目录同步纳入 `history.rs` 的项目 worktree 扫描）；工具调用本身已由 `tool_use`／`tool_result` 呈现，后续记录行亦带新 `cwd`。
- `worktree-state`：仅含 `type`、`sessionId`、`worktreeSession`，无 `uuid` 与时间，供 CLI 恢复会话时还原 worktree 状态，每轮收尾重复写入。
- `attachment / hook_additional_context`：`renderedRole` 为 `system`，内容为 hook 注入给模型的 `<system-reminder>` 补充上下文（`hookSpecificOutput.additionalContext`），不是用户消息或工具输出；其 `uuid`／`parentUuid` 参与消息树连通（计为中性节点，不影响压缩摘要未覆盖轮数与子代理状态）。

## 2.1.354 完整核对样本与 `call-started`

`2.1.354.jsonl`（主对话，73 行）与 `2.1.354-subagent.jsonl`（子代理 `aeb702a698afb5264`，15 行）由 `record/` 下的隔离录制脚本运行官方 Claude Code 2.1.354 产生（标识、目录与端口已去识别化）：
- `call-started`（主对话第 2 行）：包含 `type`、`sessionId`、`timestamp`、`toolUseId`、`name`、`input`、`promptUuid`、`lastRowUuid`，无 `uuid` 与 `parentUuid`，是 CLI 在工具开始执行时直接刷盘的内部状态记录（可能早于队列缓冲中的本轮消息落盘）；实际工具调用与输出仍由 `assistant / tool_use` 与 `user / tool_result` 完整记录，因此归入 `skipped`，不重复生成工具事件，也不影响轮次、后台命令、子代理状态与用量统计。
- 其余对话、子代理、恢复会话与用量记录结构与 2.1.347 一致，外挂 `checked` 更新为 `2.1.354`，读取方式不变、版本维持 `14`。

### 隔离重录步骤（`record/`）

后续 Claude Code 改版需要重录样本时，在仓库根目录执行（绝不读取或复制 `~/.claude/` 或真实凭据，不连真实模型服务）：

```bash
OUT=$(mktemp -d /tmp/claude-out.XXXXXX)
scripts/limit.sh --outside -- bash server/src/harness/claude/testdata/record/record_claude.sh "$OUT"
python3 -I server/src/harness/claude/testdata/record/trim_transcripts.py "$OUT" server/src/harness/claude/testdata
rm -rf "$OUT"
```

`trim_transcripts.py` 会去识别化目录、UUID、端口与假密钥并自动执行隐私扫描，确认输出为 `OK` 后再纳入测试。

## 2.1.347 粘贴格式核对样本

`2.1.347-pasted.jsonl` 来自全新隔离环境与本机假模型服务录制的 Claude Code 2.1.347 粘贴格式核对样本（标识与目录已去识别化），核实了以下实际写法：
- 每段粘贴统一以 `\n\n<pasted_content id="XXXX">\n…\n</pasted_content id="XXXX">\n` 独立成行包装（同一会话各段共用同一 4 位小写十六进制 ID）；即使打字与粘贴在同一行，CLI 仍在标签前后插入换行；相邻两段粘贴之间形成 `\n\n\n`；粘贴中的 CRLF 会被 CLI 转为 `\n`。
- 无论是纯打字、打字加粘贴的打字部分，还是粘贴段内文，文本中出现的 `<pasted_content`、`</pasted_content`、`</\pasted_content`（不区分大小写，边界按 ASCII 字母／数字／下划线判定，因此 `<pasted_content标签>` 会被转义，`<pasted_content_extra>` 不变）均会在 `<` 后插入单个反斜线；原本含 `<\pasted_content>` 与 `<\\pasted_content>` 时不再重复转义。
- 粘贴以 `<task-notification>` 或 `<command-name>` 开头的内容同样会被包在 `<pasted_content>` 中；解析端仅在去提醒并修剪后的文本以成对 `<pasted_content>` 开头时跳过命令与通知分类并按普通用户消息保留。

`2.1.347-pasted.jsonl` 各行录制输入原文：
- 第 1 行：纯粘贴团队通知 `【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 成员A完成了任务 T01`（第 2、3 行为对应的系统提醒与模型回复）。
- 第 4 行：打字 `看这段 ` 后同一行粘贴 `粘贴内容第1行\n粘贴内容第2行`。
- 第 5 行：粘贴 `另一段粘贴第1行\n另一段粘贴第2行` 后接打字 ` 帮我看`。
- 第 6 行：粘贴 `甲段第1行\n甲段第2行`、中间打字 ` 中间打字 `、再粘贴 `乙段第1行\n乙段第2行`。
- 第 7 行：连续两次相邻粘贴 `紧接甲第1行` 与 `紧接乙第1行`（中间无打字）。
- 第 8 行：打字 `打字段含 <pasted_content> ：`（不带反斜线）后粘贴含各类标签原文的 6 行（`A` 原文 `<pasted_content>` 与 `</pasted_content>`、`B` 原文带 `id="1234"`、`C` 原文 `</\pasted_content>`、`D` 原文 `<\\pasted_content>` 与 `<\\/pasted_content>`、`E` 大写 `<PASTED_CONTENT>` 与 `</PASTED_CONTENT>`、`F` 原文 `<pasted_content标签>` 与 `<pasted_content_extra>`）。
- 第 9 行：纯粘贴 `<task-notification>\n<task-id>t1</task-id>\n<summary>不是通知是粘贴</summary>\n</task-notification>`。
- 第 10 行：工作中插入（`queued_command`）纯粘贴 `<command-name>/help</command-name>`。
- 第 11 行：无粘贴的纯打字 `纯打字含 <pasted_content> 与 </pasted_content> 测试`（不带反斜线，实录确认 CLI 仍写入 `<\pasted_content>` 与 `<\/pasted_content>`）。

## 2.1.347 粘贴中看不见的字符

在全新隔离环境（新的 HOME 与配置目录、本机假模型服务）以终端括号粘贴实测 Claude Code 2.1.347，记录里的文字与送入的不同：
- 删除看不见的字符：零宽空格与零宽连接符（U+200B–200F）、词连接符等（U+2060–206F）、BOM（U+FEFF）、软连字号（U+00AD）、方向控制（U+202A–202E）、字形选择符（U+FE00–FE0F、U+E0100 起）、标签字符（U+E0000 起）、控制字符（如 U+0007）与韩文填充符（U+3164）。emoji 里的 ZWJ 与 VS16（`👨‍💻`、`❤️`、`1️⃣`）保留。
- U+2028、U+2029、U+0085 改成换行；制表符改成 4 个空格；不间断空格、全角空格、盲文空白（U+2800）、私用区与未分配的字符照原样保留；不做 NFKC（全角英数字不变）。
- 多行的粘贴（含被收成「[Pasted text #N]」的长粘贴）：直接删除后写入，不提示。单行的粘贴：删除后在输入框上方显示「Removed N invisible characters · review your prompt · enter to send」，第一次回车不发送，要再按一次。

因此执行内核与页面比对「送出的消息」与记录时，两端一律去掉这些字符（`teams/attempts.rs` 的 `invisible`、`app/lib/logic/steer.dart` 的 `invisibleChars`），另以只看文字与数字的宽松摘要作退路；页面直接送出的消息再以 `input_ack` 带回的送出记录 ID 对上记录里的 `origin.id`，不依赖文字比对。
