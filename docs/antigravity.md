# 在 Flutter 客户端中使用 Antigravity

Flutter 的 macOS、iOS 与网页版可连接执行内核，操作执行机器上的 Google Antigravity CLI（`agy`）。客户端不包含 CLI，也不需要在手机上安装 CLI。当前解析已核对官方 CLI 1.5.18 的命令、原生记录及状态回报。

## 准备执行机器

在执行内核使用的同一个系统用户下安装官方 CLI，并完成首次启动：

```sh
curl -fsSL https://antigravity.google/cli/install.sh | bash
agy --version
agy
```

按 CLI 提示完成登录、配色、数据使用选择及项目目录信任。首次选择需要在原生终端中完成；Tap-Code 不代替用户接受条款、登录或批准权限。Linux、macOS 的安装与登录方式见[官方入门说明](https://antigravity.google/docs/getting-started?tab=cli)。

在「设置 → Agent → Antigravity」检查程序路径。若执行内核未找到 `agy`，指定其完整路径，或使用该页的官方安装方式。官方安装位置通常为 `~/.local/bin/agy`。CLI 由执行机器运行，iOS 与 Flutter 网页客户端使用相同的服务接口。Tap-Code 启动的 Antigravity 默认不自动更新，请在「设置 → Agent → Antigravity」手动更新（更新执行内核前已启动的会话与终端需重新连接或重新启动后生效，详见 [部署说明](deployment.md#antigravity-cli)）。

## 创建和恢复会话

1. 在新会话页选择项目目录与 Antigravity。
2. 模型清单来自执行机器的 `agy models`，使用 CLI 返回的完整名称。未登录或无法读取清单时保留默认设置，可进入终端使用 `/model` 选择；这会同时更改之后新会话的默认模型。
3. 选择启动模式，输入消息并发送。未指定模式时沿用 CLI 自己的设置；Tap-Code 不自动启用跳过权限确认。
4. 恢复历史会话时，使用明确的 `--conversation <会话 ID>`。模型名称从状态列读取；不会将记录中的内部模型代号误作为启动参数。

会话内可直接选择审批模式、模型与思考强度。审批模式通过后台 `Shift+Tab` 循环切换（支持 Default mode、Accept edits、Auto mode、Plan mode），无需跳转到终端；模型与思考强度的切换只作用于当前会话：Tap-Code 带着所选的完整模型名称（例如「Gemini 4 Neon (High)」，名称中已包含思考强度）重新连接当前会话并继续同一段对话，不使用 Antigravity 的 `/model`、`/effort`，因为它们会把选择写入执行机器上所有 Antigravity 会话共用的 `~/.gemini/antigravity-cli/settings.json`，之后新建、重新连接的会话都会改用该模型。当前回合尚未结束时，在回合结束后切换；CLI 回报新的模型后选项列才更新。在终端或输入框中直接使用 `/model`、`/effort` 时，按 Antigravity 自己的规则同时更改新会话的默认模型，正在运行的其他会话不受影响。「设置 → Agent」中修改默认模型照旧写入该文件。工具权限规则管理通过原生 `/permissions` 面板操作。斜杠提示也提供 `/compact`、`/context`、`/mcp`、`/plugin`、`/skills` 等官方命令，是否可用仍以执行机器的 CLI 和账号为准。

## 配置与权限

「设置 → Agent → Antigravity」提供原生模型、启动模式、工具权限、细粒度权限规则（`~/.gemini/antigravity-cli/settings.json` 中的 `permissions.allow` / `ask` / `deny`）与通知设置，并支持多组启动配置；会话内的「管理会话 → 权限」亦可随时维护这些规则并一键重新连接生效。配置中填写 `GEMINI_API_KEY` 后，仅当前会话通过 `--settings` 启用 Gemini API；可选的自定义地址使用官方 `GOOGLE_GEMINI_BASE_URL`。未填写时沿用 CLI 的登录状态。密钥是否有效，仍需由实际模型请求验证。

Tap-Code 通过仅对当前会话生效的状态列脚本读取会话 ID、模型、上下文和忙闲状态，不为此修改原生全局设置或项目 hook。已有的全局自定义状态列继续执行；如果启动参数已明确指定自定义状态列，则保留原命令，不强行覆盖。

**工作中补充指令：** 普通发送由 Tap-Code 排队，等当前回合结束再提交。点击 ⚡「插入当前回合」（包括队列中已有消息的同名操作），会立即将消息交给 Antigravity；模型在当前步骤结束后读取，不会取消正在运行的工具。Tap-Code 启动的交互会话使用 CLI 的 `queuedMessages: "send-immediately"`，不改写全局设置。已启动的会话可在更新执行内核后，等会话空闲再重新连接。旧会话若仍使用原生默认的 `Queue` 模式，可在终端输入补充指令后按 `Alt+M`，仅对这条消息立即发送（Antigravity CLI 1.4.0 起支持）。

工具权限确认与提问直接在对话页显示审批／提问卡片，点击选项后由 Tap-Code 在后台操作原生终端确认，无需切换到终端；遇到命令审批时，卡片额外提供「按前缀永久允许并运行」与自定义前缀编辑，自动提取 `command(前缀)` 写入全局 `settings.json` 并立即批准当前命令，避免每次参数微调重复审批。遇到无法识别的非常规画面时再提供「在终端里选」入口。CLI 回报等待确认时，Tap-Code 将会话标记为等待处理，不会向等待确认的面板自动发送排队消息。

## Auto 模式可用性与系统沙箱（Linux）

在 Ubuntu 24.04 及以上开启安全沙箱限制（`/proc/sys/kernel/apparmor_restrict_unprivileged_userns` 为 `1`）的机器上，即使以 `root` 运行，Antigravity 也会因无法启动终端沙箱而隐藏 Auto 模式。此外，部分账号类型受官方策略或灰度范围限制也暂不开放 Auto 模式。

Tap-Code 将启动意图与 CLI 实际模式分开处理：以 `--mode auto` 启动会话不会在收到状态列之前直接显示为 `auto`，始终以程序实际回报的 `cycle_mode` 为准。另外，实测 `agy 1.5.26` 在已加载系统规则且 `cycle_mode` 为 `auto` 时，状态列仍可能回报 `sandbox.enabled: false`，因此不能将 `sandbox.enabled == false` 单独视为被系统限制阻挡；执行内核结合系统设置、规范化真实路径对应的已加载系统规则、运行中程序的规则状态，以及会话开头的启动警告与账号不支持信号综合判断。无此系统限制的环境（例如 Debian、macOS）视为系统支持。

支持此接口的执行内核会在 `GET /api/v1/info` 的 `capabilities` 中声明 `"agentAutoMode": true`。**附近连接不提供此接口**（`GET` 与 `POST` 均拒绝）。

### 查询可用性：`GET /api/v1/agents/{id}/auto-mode`

可选查询参数：`?sessionId=<运行中会话 ID>`。携带 `sessionId` 时同时读取该会话本次启动后的最新状态列、会话开头的启动警告与末尾少量终端输出，用于识别实际模式、账号不支持或旧会话需重连等状态。若系统限制文件格式无法识别或无法读取，`GET` 返回 `400`。

响应字段：

- `available`（布尔）：当前检查是否允许尝试使用 Auto 模式。**仅当 `available` 为 `true` 且 `mode` 为 `"auto"` 时，界面才显示 Auto 已生效**。
- `reason`（字符串）：不可用原因，取值为 `"none"`、`"system"`（系统安全设置限制）、`"account"`（账号不支持或暂未开放，无法由 Tap-Code 处理）、`"unknown"`（其他原因，例如路径权限不安全、存在其他冲突规则或未知限制）。
- `message`（字符串）：面向页面的简体中文说明。
- `canEnable`（布尔）：是否可由 Tap-Code 在用户同意后协助添加系统规则或生成手动命令。若非 `root` 环境下已检测到内容相符的规则文件但无法读取系统加载状态，则 `canEnable` 为 `false`、`restartRequired` 为 `true`，以便前端区分「尚未执行命令」与「已生成规则、待重新连接验证」。
- `executable`（字符串或 `null`）：解析符号链接后的 `agy` 真实绝对路径；调用 `POST` 时须原样提交核对，防止路径变化后写错规则。
- `mode`（字符串或 `null`）：CLI 状态列回报的实际模式（`manual`、`accept-edits`、`auto`、`plan`），未收到回报时为 `null`。状态列回报的模式照原样保留，存在冲突时由 `available` 与 `reason` 体现。
- `restartRequired`（布尔）：系统规则已加载（或非 `root` 已检测到规则文件），但当前会话尚未套用规则，需要重新连接会话以生效。仅在确认存在沙箱限制或旧会话未套用规则时为 `true`，不会在账号未开放时误触发反复重连。
- `command`（字符串或 `null`）：非 `root` 执行 `POST` 开启时返回的可复制终端命令；`GET` 固定为 `null`。
- `session`（对象，仅 `POST` 且 `action: "restart"` 立即重连成功时返回）：接替会话的信息对象（含新会话 `id` 与 `replaces`）。
- `pendingReconnect`（布尔，仅 `POST` 且 `action: "restart"` 当前回合尚未结束时返回）：为 `true` 时表示已排定在本轮结束后以 `--mode auto` 重新连接；可用 `DELETE /api/v1/sessions/{id}/reconnect` 取消排定。

示例（系统限制且尚未加载系统规则）：

```json
{
  "available": false,
  "reason": "system",
  "message": "系统安全设置阻止 Antigravity 使用终端沙箱。需要为此程序添加系统规则，然后重新连接会话",
  "canEnable": true,
  "executable": "/usr/local/bin/agy",
  "mode": "manual",
  "restartRequired": false,
  "command": null
}
```

示例（账号暂未开放或不支持）：

```json
{
  "available": false,
  "reason": "account",
  "message": "当前账号暂未开放或不支持 Auto 模式，请更换受支持的账号",
  "canEnable": false,
  "executable": "/usr/local/bin/agy",
  "mode": "plan",
  "restartRequired": false,
  "command": null
}
```

### 协助开启或重连生效：`POST /api/v1/agents/{id}/auto-mode`

仅允许直接连接此执行内核（经中转返回 `403`）。携带 `sessionId` 时同时核对该会话的输入权（未持有输入权返回 `409`）。

请求体：

```json
{
  "confirmed": true,
  "action": "enable",
  "executable": "/usr/local/bin/agy",
  "sessionId": "<可选；action 为 restart 时必填>",
  "page": "<可选；携带 sessionId 时的页面标识>",
  "ownerKey": "<可选；携带 sessionId 时的输入权标识>"
}
```

- `action: "enable"`：
  - 执行内核以 `root`（系统级服务）运行时：校验程序文件名为 `agy` 且文件与每一层父目录均属 `root` 且群组与其他人不可写、确认没有其他系统规则覆盖同一路径后，根据 `/etc/apparmor.d/abi/5.0` 是否存在自动选用兼容 AppArmor 4.x（`abi <abi/4.0>`）或 5.x（`abi <abi/5.0>`）的模板写入 `/etc/apparmor.d/tap-antigravity`（权限 `0644`），执行 `/usr/sbin/apparmor_parser -r /etc/apparmor.d/tap-antigravity` 并确认出现在 `/sys/kernel/security/apparmor/profiles`（失败时自动还原旧文件并记录日志），返回 `restartRequired: true`：
    ```json
    {
      "available": false,
      "reason": "none",
      "message": "已加载系统规则，请重新连接会话，再确认实际审批模式",
      "canEnable": false,
      "executable": "/usr/local/bin/agy",
      "mode": null,
      "restartRequired": true,
      "command": null
    }
    ```
  - 执行内核以非 `root`（例如 `systemd --user`）运行时：不尝试提权也不写系统文件，返回含 `sudo` 的完整命令供用户在执行机器的 `bash` 或 `zsh` 终端中复制执行（`fish` 不支持 heredoc）；该规则仅授权所显示路径上的程序，执行完成后需重新连接会话验证实际状态：
    ```json
    {
      "available": false,
      "reason": "system",
      "message": "请在执行机器的 bash 或 zsh 终端中运行命令，然后重新连接会话",
      "canEnable": true,
      "executable": "/home/alice/.local/bin/agy",
      "mode": null,
      "restartRequired": false,
      "command": "sudo install -m 0644 /dev/stdin /etc/apparmor.d/tap-antigravity <<'TAP_CODE_RULE' && sudo /usr/sbin/apparmor_parser -r /etc/apparmor.d/tap-antigravity\nabi <abi/4.0>,\ninclude <tunables/global>\n\nprofile tap-antigravity /home/alice/.local/bin/agy flags=(unconfined) {\n  userns,\n}\nTAP_CODE_RULE"
    }
    ```
- `action: "restart"`：
  - 要求必填 `sessionId`，且当前状态为 `available: true` 或 `restartRequired: true`（否则返回 `409`，禁止直接切换）。
  - 通过既有会话重连机制以 `--mode auto` 重新启动该 Antigravity 会话（不中断其他会话）。立即重连成功时附加 `session`（新会话信息）并将 `mode` 置为 `null`；若当前回合尚未结束则附加 `"pendingReconnect": true`，在本轮结束后自动重连（可用 `DELETE /api/v1/sessions/{id}/reconnect` 取消）。**前端取得接替会话 ID 后须再次调用 `GET /api/v1/agents/agy/auto-mode?sessionId=<新会话 ID>` 确认 `available` 为 `true` 且 `mode` 为 `"auto"`**：
    ```json
    {
      "available": true,
      "reason": "none",
      "message": "已重新连接，请等待程序回报实际审批模式",
      "canEnable": false,
      "executable": "/usr/local/bin/agy",
      "mode": null,
      "restartRequired": false,
      "command": null,
      "session": { "id": "<新会话 ID>", "replaces": "<旧会话 ID>" }
    }
    ```
- 常见错误状态码：`400`（未确认 `confirmed: true`、参数无效、不支持此能力、程序不存在、限制文件格式无法识别或会话非此程序运行中）、`403`（经中转连接调用 `POST`）、`404`（指定会话不在运行）、`409`（`executable` 与重新解析的真实路径不符、账号不支持、尚未满足开启条件，或未持有该会话输入权）。

## 切换本机账号

在 Linux 执行机器上，Tap-Code 为每个新增的 Antigravity 账号分配独立配置目录（`<数据目录>/accounts/agy/<账号 ID>/profile`），默认账号沿用本机原有的 `~/.gemini` 目录，不带额外目录参数。Tap-Code **不再读取、解密、保管或覆写任何登录令牌文件**，登录均由官方 `agy acp --gemini-dir <配置目录> --login` 完成（同时设置 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`）。macOS 平台在实机验收完成前暂不启用多账号管理。

- **共享设置与对话记录**：独立配置目录将 `AGENTS.md`、`GEMINI.md`、`skills/`、`config/skills/`、`config/mcp_config.json`、`config/hooks.json`、`config/plugins/` 与 `antigravity-cli/brain`、`antigravity-cli/conversations` 以符号链接指向默认 `~/.gemini` 目录（若配置目录内已存在同名实体 `brain/` 或 `conversations/` 目录则拒绝准备，避免对话记录静默分散）；`settings.json` 首次准备时原样复制为独立文件（权限 `0600`、目录 `0700`），避免原子替换相互覆盖。在设置页编辑 `settings.json` 时会标示当前生效账号的名称。
- **启动探测与切换**：使用独立配置目录启动或重新连接会话时，执行内核携带 `--gemini_dir <配置目录>` 与 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`，并在启动锁之外通过空临时目录探测当前 `agy` 是否识别 `--gemini_dir`；若版本不识别则明确报错，不会静默回退到 `~/.gemini`。
- **会话温和重连与删除保护**：选择绑定了账号的配置或切换账号后，运行中的 Antigravity 主会话（含团队成员）会在当前回合结束、没有后台命令或未发送的输入时，携带新账号的配置目录与原对话编号尝试重新连接；若云端拒绝跨账号接续原对话，会话标记为重连失败，可在新账号下开启新会话。休眠和已停止的会话不会被唤醒，下次启动时生效。当前活动账号（无论登录状态）及仍有运行中会话使用的独立配置目录均不可删除。
- **外部终端不受影响**：切换账号仅改变 Tap-Code 启动或重新连接会话时使用的配置目录，不改写 `~/.gemini` 登录文件，无需重新启动终端或编辑器中已打开的外部 `agy`。
- **旧版登录包迁移**：升级后不再自动解密搬移旧版 `login.pack`；原当前活动账号保留默认 `~/.gemini` 登录不变（若升级前存在未完成的旧版切换记录，则标记为待确认），其余旧账号保留名称与配置绑定并标记为需要通过官方登录重新验证。重新登录后安全清零删除该账号的旧 `login.pack` 与 `backup/`；`.recovery/agy/` 恢复目录与旧切换记录仅在用户明确点击「清理旧版文件」确认后删除（旧版加密密钥由数据库密钥衍生，本机不另存独立的密钥文件）。
- **回退旧版注意事项**：如需回退到不支持独立配置目录的旧版执行内核，请先在账号页切换回默认账号（`~/.gemini`），以免旧版无法识别独立配置目录。

当前已知的剩余风险与实机验收前提：

1. `--gemini_dir` 尚未列入 `agy --help` 文档，未来版本可能调整或移除；执行内核在启动前自动探测，不支持时拒绝启动。
2. `config/mcp_config.json` 与 `config/hooks.json` 使用单文件符号链接，若 `agy` 对其执行原子改名写入，该账号目录下可能分岔出独立副本。
3. `$XDG_CONFIG_HOME/antigravity/credential-user-scope` 为共享缓存，切换账号时立即清理；在旧会话重连前的短暂并行窗口内，新旧会话可能先后写入同一缓存文件。
4. macOS 平台通过 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` 将令牌隔离至各配置目录文件的行为，尚须在 macOS 真机验收（防止写入同一个系统钥匙串条目），验收前 macOS 暂不开放。
5. 跨账号通过 `--conversation` 接续原对话依赖云端权限，真账号间能否无缝续聊尚须使用真实账号实机验收。

## 对话与当前范围

- 对话模式优先读取 CLI 的完整原生记录 `transcript_full.jsonl`（旧记录缺失时回退 `transcript.jsonl`），完整呈现用户原文、回复、思考与工具步骤，不再出现 `<truncated N bytes>` 截断占位；内部时间与设置说明不作为用户消息显示；原生错误、重试错误及明确的后台任务停止通知单独显示。
- 官方 CLI 在每个步骤完成后才追加原生记录，因此对话模式按步骤更新。终端保留 CLI 的即时输出；当前不承诺逐 token 显示。
- 工具调用与结果规范化为统一的步骤类型（读取、编辑、写入、运行、搜索网页、任务清单等），并行工具按序配对并自动剥离重复的 `Created At / Completed At` 与成功的 `Command exited with code 0.` 噪音；编辑／写入步骤附带差异，自然语言类步骤结果支持 Markdown 渲染。
- 上传图片与工具结果中的原生图片显示为缩略图，可点击查看原图；回复通过 Markdown 引用的本机图片也使用同一读图接口。上传的非图片附件保留文件路径，原生图片只读取同一记录目录内的副本。
- 模型回复结束后，后台提示显示具体的执行说明与已运行时间；多个命令显示数量，点击可查看各项说明、命令与耗时。任务按 CLI 原生识别码跟踪，完成后逐项移除。后台命令不阻止继续发送消息；只有计数、没有可靠明细时，保留「后台命令还在跑」提示。
- token 用量来自原生记录。订阅账号的额度来自 CLI 状态列，在「整体状况」分别列出 Gemini 与 Claude and GPT 的 5 小时、每周已用比例和重置时间；状态栏默认显示 Gemini 额度。未提供 Gemini 数据时显示已有的其他额度，不推测百分比。未提供可靠费用、速度或额度时不估造数字；CLI 标记为估算的费用不混入当前的实际费用字段。
- 首期不提供分叉、回退、顺便问、无人值守审查或定时任务。可使用 CLI 自己支持的终端命令。

只管理 Tap-Code 启动的 CLI 会话，不控制 Antigravity 桌面应用或 IDE 中已经打开的会话。现有 Claude Code 与 Codex 接入方式保持兼容；React 备用网页端此次不新增 Antigravity 专用界面。

官方参考：[命令与参数](https://antigravity.google/docs/cli/reference/)、[会话恢复](https://antigravity.google/docs/cli/conversations/)、[状态列](https://antigravity.google/docs/cli/statusline/)。

## 标志与像素角色

Flutter 各端使用 Antigravity 官方彩色标志与官方 CLI 的 Swarm 蜂后。像素角色保留官方图像的颜色、透明度和振翅姿势，沿用 Tap-Code 的工作状态动画。素材来源见 `app/assets/brands/README.md`。

## 代理范围

在「Agent → 配置」填写的代理环境变量只附加到使用该配置启动的会话及其子进程，不修改其他 Agent。所有会话仍继承执行内核的环境；若在服务启动环境或 `server.env` 设置代理，各 Agent 也会继承。需要分别配置时，应将代理放在各自的 Agent 配置中。更改不会影响已运行的 CLI，新启动或重新连接的会话使用新配置。

## 订阅额度

额度百分比由官方 `quota.remaining_fraction` 换算为已用比例：剩余 75% 显示为已用 25%。重置时间按 CLI 回报显示，未开始计时或没有可靠时间时不显示日期。最新额度在执行内核保存，结束会话或重启后仍可查看；较旧的回报保留原更新时间。启用多账号时，状态列附带当前会话所属的账号标识与世代，执行内核仅采计当前活动账号的额度读数，并在切换账号后立即清除上一个账号的残留读数。

API token 统计与订阅额度分别显示，不用 API 标价推算订阅余额。CLI 未回报额度、停用该额度，或只回报绝对余额而没有总量时，不显示虚构的百分比。
