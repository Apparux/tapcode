# 原生紀錄測試資料

由官方 Antigravity CLI 1.5.17（Linux x64）連接本機 Gemini 相容回應服務寫入，使用固定假金鑰與隔離 HOME。沒有使用 Google 帳號，也沒有向真實模型服務傳送請求。

- `1.5.17-text.jsonl`、`1.5.17-tools.jsonl`：原生 `transcript.jsonl`，保留 CLI 的實際欄位及工具參數編碼。
- `1.5.17-resume.jsonl`：同一對話使用 `--conversation` 恢復後追加的第二輪。
- `1.5.17-models.txt`：API 模式下 `agy models` 的實際 Tab 清單，不據名稱推算模型能力。
- `1.5.17-statusline.jsonl`、`1.5.17-waiting.jsonl`：官方互動式 TUI 回報，僅保留會話、模型與狀態相關欄位；移除帳號與原始工作目錄。

原生紀錄只在步驟完成後追加；`PLANNER_RESPONSE` 帶有工具呼叫時不是一輪結束。狀態列的 `transcript_path` 在這一版指向錯誤產品目錄，因此不作為讀檔依據。工具結果 `GENERIC` 沒有原生工具 ID，僅核對過單一 `run_command` 的命令結果配對；無法確定的結果獨立顯示。

重現腳本與額外證據放在開發機的 `.tap-code/previews/antigravity/probe/`，不打包進產品。

## 提示与等待状态（2026-11-26）

- `1.5.17-notices.jsonl`：真实会话恢复后的 `SYSTEM_MESSAGE` 结构，去除私人内容与标识。只有封套内明确的 `[Notice]` 显示为通知，其余系统指示不显示。
- `1.5.17-errors.jsonl`：官方 CLI 连接隔离本机服务的 HTTP 429 响应后自行写入的 `ERROR_MESSAGE`。逐次保留 `error` 文本，不把重试当作本轮结束。
- `trust-folder.bin`、`onboarding-theme.bin`、`onboarding-terms.bin`：官方 CLI 在隔离 HOME 首次启动时的真实 ANSI 输出（120×40）。只识别明确的选择画面，条款、数据使用与文件夹信任由用户自行选择。

同一版本对 HTTP 401 只在终端写出 `agent executor error`，原生 JSONL 没有错误步骤；这类提示需要客户端从实际终端画面读取，不能从 `idle` 推断本轮成功。

`1.5.17-quota.json` 来自本机订阅账号经官方 CLI 交给 statusLine 的原生数据，仅保留产品类型、回报时间和额度字段，没有账号或凭据。官方字段说明：https://antigravity.google/docs/cli/statusline/ 。`remaining_fraction` 是剩余比例；`reset_time` 是带时区的时间，1970 年起点与零秒不代表待重置。只给 `remaining_amount` 而没有总额度时，不转换成百分比。

## 图片（2026-11-26）

`1.5.18-images.jsonl` 来自官方 CLI 1.5.18 的完整原生记录，保留并行 `read_file` 的前两次调用与对应结果。图片位于 `GENERIC.media`，通过 `mime_type` 与 `file://` URI 指向同一记录目录下的 `media/step_<序号>_media_<索引>` 文件。项目路径、会话标识与文件内容已替换为测试值，不包含原图；读取与缩图测试使用临时生成的图片。

## 后台命令（2026-11-26）

`1.5.18-backgrounds.jsonl` 由官方 CLI 1.5.18 连接隔离本机模型写入，实际并行运行两个短暂的 `sleep` 命令。`GENERIC / RUNNING` 提供任务识别码，开始时间、命令与说明来自对应的 `run_command`；命令结束后追加带同一任务识别码的系统完成通知。样本保留先后完成的两次通知，临时目录与会话标识已替换。

## 工具审批与提问终端画面（2026-12-08）

由官方 Antigravity CLI 1.5.26（Linux x64）连接隔离本机 Gemini 兼容服务写入，使用固定假密钥与隔离 HOME（120×36 终端），工作目录与会话标识已替换，不包含真实账号或凭据：

- `1.5.26-confirm-command.bin` / `1.5.26-confirm-command-done.bin`：`run_command` 权限确认面板（含 4 个选项与 `tab Amend` 提示）及确认执行完成后的主输入画面。
- `1.5.26-confirm-command-multiline.bin` / `1.5.26-confirm-command-long.bin` / `1.5.26-confirm-command-wide-wrap.bin` / `1.5.26-confirm-command-resize.bin` / `1.5.26-confirm-command-amend.bin`：多行且含伪装提问／Write-in 文本的 `run_command` 权限确认面板、超过面板高度被收合（`⋯ (42 lines hidden)`）的长命令确认面板、单行超过 120 栏宽度由 `agy` 自动折行且续行从第 0 栏起始的超宽命令确认面板、权限面板显示中连续改变终端大小（120×36 → 60×22 → 120×36，字节切点 4721、5916，验证清屏重画后不残留旧面板），以及选中拒绝项后按 `Tab` 进入 Amend 说明输入列（`enter Submit` + `>` 输入符）的真实画面。
- `1.5.26-confirm-edit.bin` / `1.5.26-confirm-edit-long.bin`：`edit_file` 修改受保护文件 `.env` 时的差异确认面板（单行与长差异截断 `… 26 more lines (f for full diff)`）。
- `1.5.26-question-single.bin` / `1.5.26-question-single-moved.bin`：`ask_question` 单选题（`Question 1/2`）初始游标与下移游标后的真实输出，用于验证游标移动不改变画面指纹。
- `1.5.26-question-multi.bin` / `1.5.26-question-multi-checked.bin`：`ask_question` 多选题（`Question 2/2`）勾选前后的真实输出。
- `1.5.26-question-writein.bin`：`ask_question` 选择 `Write-in...` 后进入的自由输入画面（`Your answer:`）。
- `1.5.26-question-zh-single.bin` / `1.5.26-question-zh-multi.bin` / `1.5.26-question-zh-multi-checked.bin` / `1.5.26-question-zh-writein.bin`：中文 `ask_question` 单选、多选、逐项勾选（宽字符局部重画）与 Write-in 自由输入画面的真实输出。
- `1.5.26-statusline-confirm.jsonl` / `1.5.26-statusline-question.jsonl`：连续两次命令审批与 `ask_question` 提问期间的原生 `statusLine` 时间序列（由录制工具附加 `rel_ms` 相对毫秒字段；含启动期 `authenticating`、`tool_confirmation_pending` 以及 `ask_question` 期间仅回报 `tool_use` 且未设置 `tool_confirmation_pending` 的真实行为）。

### 长命令与 Ctrl+G（1.5.26，2026-12-10）

五个 `inspect-*` 情境各由本机模拟模型提供一次工具调用，没有向账号或外部模型发出请求，也没有批准执行命令。每组保存三个连续的 PTY 前缀：`confirm-command-*`（等待批准）、`ctrl-g-*`（展开）、`ctrl-g-return-*`（未编辑，Esc 返回）。均使用独立临时 HOME 与 git 工作目录，结束后清除。`narrow60` 为 60×18、`narrow45` 为 45×22；`collapsed`、`controls` 和 `title-reset` 为 120×36。`*-title-reset.bin` 记录空标题控制序列在预览、展开和返回后的显示差别。

`--scenario cursor60 --scenario cursor45` 各记录五个阶段：初始画面、三次下移、按 Tab 后的说明输入列（不提交）。文件名为 `1.5.26-cursor60-{0..4}.bin`、`1.5.26-cursor45-{0..4}.bin`。`--scenario reflow` 只请求一次；`1.5.26-reflow120.bin` 为初始画面，`1.5.26-reflow60.bin` 为同一请求缩至 60 栏后的重画。

Ctrl+G 打开内置的 `Expanded Tool Permission Editor`，未调用测试用的 `EDITOR` 或 `VISUAL`。完整命令栏仍然分页：三组长命令分别只显示 7 行中的前 5 行、9 行中的前 5 行、49 行中的前 17 行。Esc 返回可见的审批选项，但没有请求标识可供核实。控制字符样本在引号内含 ESC、制表符及 BEL；普通预览并未原样显示，返回时还分别显示不同的请求文字与 `Full command:`。因此不从展开页代取命令，不自动按键，也不把显示文字当作无损的工具参数。

### 沙箱外执行与 strict 模式（1.5.26，2026-12-11）

- `1.5.26-confirm-command-bypass.bin`（120×36）、`1.5.26-confirm-command-bypass60.bin`（60×24）：隔离设置开启终端沙箱（`enableTerminalSandbox`），`run_command` 带 `BypassSandbox` 时的确认面板。问句为「🔓 Allow sandbox bypass for command execution?」，下一行是「⚠️ Confirm the command is safe to run outside of the sandbox …」警告；60 栏时警告行被直接截断，不折行。选项与普通命令面板相同。
- `1.5.26-confirm-command-strict.bin`：隔离设置为 `toolPermission: strict` 时的命令确认面板，只有「Yes, run command」与「No, cancel」，没有规则前缀选项。

情境通过 `Scenario.settings` 合并写入隔离设置文件，不读取真实设置。录制时临时目录路径过长会使横幅里的工作目录被截断，去隐私替换不到；在仓库根目录以 `TMPDIR=/var/tmp/<短目录>` 运行，录完删除该目录。

### 改版重录与隐私检查

录制脚本收录在 `record/record_prompts.py`，用于官方 `agy` 改版后按同一套隔离流程重录上述样本。脚本强制使用全新临时 `HOME` 与工作目录、`AGY_CLI_DISABLE_AUTO_UPDATE=true`、固定假密钥以及 `127.0.0.1` 随机端口的本机假 Gemini 兼容服务，自动跳过首次引导并在结束时删除临时目录。禁止读取或复制任何真实登录凭据文件，禁止向真实模型服务发送请求，禁止运行 `agy update` 或 `agy acp --login`。

常用命令（在仓库根目录运行）：

```bash
# 查看全部可录制情境（不启动 agy）
python3 server/src/harness/agy/testdata/record/record_prompts.py --list

# 重录单个或多个情境（以实际 agy 版本号替换 1.5.26）
python3 server/src/harness/agy/testdata/record/record_prompts.py \
  --version 1.5.26 --scenario confirm-command --scenario confirm-command-resize

# 重录全部情境
python3 server/src/harness/agy/testdata/record/record_prompts.py --version 1.5.26 --all
```

录制完成后必须执行隐私检查，确认无任何真实路径、账号、邮箱、主机名、内网地址、临时目录名或密钥残留，再检查 `git diff` 并提交：

```bash
python3 server/src/harness/agy/testdata/record/record_prompts.py --check-only
```

对终端缩放类样本（如 `confirm-command-resize.bin`），请同步核对脚本输出的 `cut1`、`cut2` 字节切点并更新对应单元测试。

## 子代理（1.5.26，2026-12-11）

- `1.5.26-subagent-parent.jsonl`、`1.5.26-subagent-child.jsonl`：由官方 CLI 1.5.26 在隔离 HOME 与本机假 Gemini 服务下执行 `invoke_subagent`（`research` 角色）写入的真实 `transcript_full.jsonl`。父对话记录包含启动子代理的 `PLANNER_RESPONSE`、返回 `conversationId` 的 `GENERIC`、等待期间的说明回复，以及子代理完成后触发下一轮的 `Subagent <uuid> has gone idle` 系统消息；子对话记录包含父对话经 `SYSTEM_MESSAGE`（`sender=<parent>`）投递的任务指令、工具步骤与最终回复。工作目录与家目录已替换为 `/work/demo`、`/home/demo`。
- 这两份只覆盖「启动 → 子代理完成 → 父对话收到闲置通知」。`record/record_prompts.py` 目前没有子代理情境，无法照它重录这两份；改版后需要重录时，须先为录制脚本补上子代理情境（并保存 `brain/<ID>/.system_generated/logs/` 下的记录，而不是终端输出）。
- 以下分支在 1.5.26 尚无实际记录，以合成测试覆盖（`subagents.rs` 中以 `synthetic_` 开头的测试，按实际记录的字段与已确认的文字组成）：状态文件 `subagents/<ID>.json` 的配对与 `SUBAGENT_STATE_KILLED`、摘要数据库 `conversation_summaries` 的 `CASCADE_RUN_STATUS_RUNNING`、`send_message` 再次唤醒（成功与错误文字取自 1.5.26 执行文件字串：`Message sent to %q.`、`Message sent to %d subagents: %s.`、`Message sent to %d of %d subagents: %s.`、`recipient %q not found`、`failed to deliver the message to %q: %w`）、重启通知 `[Notice] All your subagents and background tasks have been stopped`、子代理最后一行是可重试的错误（429）。执行文件中确实有 `subagentDescriptor`、`spawnStepIndex`、`SUBAGENT_STATE_ALIVE`／`SUBAGENT_STATE_KILLED`、`parent_conversation_id`；数据库的 `killed` 栏找不到证据，不再查询。

## 选项卡的读取（`choices.rs`）

对话页不显示终端画面。执行内核没有生成审批卡或提问卡时，`choices.rs` 从同一份画面读出问句与选项，测试使用以下样本：`1.5.26-confirm-command.bin`（编号选单与「查看完整命令」）、`1.5.26-ctrl-g-return-controls.bin`（防伪退回的命令面板，折行并入同一个选项）、`1.5.26-cursor60-{0..3}.bin` 与 `1.5.26-cursor45-{0..3}.bin`（每个光标位置）、`1.5.26-cursor60-4.bin` 与 `1.5.26-cursor45-4.bin`（窄屏的说明输入列）、`1.5.26-ctrl-g-*.bin`（展开页，返回与翻页）。多选题、启动时的配色与条款、信任文件夹与回到主输入框的画面读不出选项，卡片写「未能识别选项」。核心 `sessions.rs` 的测试以 cursor60 的连续前缀模拟终端重画，确认逐键移动光标、等重画后才按回车。

## 1.5.30 合成画面样本（2026-12-13，非实录）

以下两份样本依据 1.5.30 auto 模式版面分析报告手工合成，**不是实录**；不含任何真实路径、账号、主机名或凭据，一律采用中性假值（`/work/demo`、`demo/src/tool.py`、`demo/app/tool.py`、`00:00:00`）。后续取得官方 1.5.30 实录后再按上述隔离流程替换并更新外挂的 `checked` 版本：

- `1.5.30-confirm-command-reason.bin`（132×59，合成）：auto 模式命令确认面板，在 `Command` 盒线与 `Requesting permission for:` 之间带两行 `Reason: …` 说明、多行命令与 `⋯ (12 lines hidden)` 折叠标记，以及跨三行带省略号前缀的持久允许选项。用于验证 `prompt.rs` 解析 Reason 字段进 `fields`、标记截断并隐藏持久允许，以及 `choices.rs` 保持兼容。
- `1.5.30-working-task-row.bin`（132×56，合成）：作答后回到主输入框并附带后台任务行（`  ● [00:00:00] demo command`）、分隔盒线与底部 `esc to cancel` 工作状态列。用于验证主输入框识别、`state()` 在无面板超过 1.2 秒后退出等待状态以及不误记未识别日志。

## 长题目、长选项与折叠提问菜单（1.6.4）

由官方 Antigravity CLI 1.6.4（Linux x64）通过 `record/record_prompts.py --version 1.6.4 --scenario question-zh-long` 在 48×22 窄小终端、隔离 HOME 与本机假 Gemini 兼容服务下实录，工作目录与家目录已替换为 `/work/demo`、`/home/demo` 并通过 `--check-only` 隐私扫描：

- `1.6.4-question-zh-long.bin`：`Question 1/1:` 单独成行、题目跨行折行、选项编号 `> 1.` 单独成行且中文选项从下一行第 0 栏折行续接，画面仅容纳第 1 项并显示 `↓ 5 more` 收合提示与状态列 `⚑ 1 needs you`。
- `1.6.4-question-zh-long-scrolled.bin`：同一提问向下移动三次后的画面，顶部与底部分别显示 `↑ 3 more` 与 `↓ 2 more`，仅显示 `> 4.` 及其折行正文，用于验证结合会话记录补齐全部选项后菜单滚动不改变卡片指纹。
