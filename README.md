<div align="center">

<img src="assets/logo.svg" width="76" height="76" alt="Tap Code Logo">

# Tap Code

**一处运行，全端接力 · 自托管的原生 AI CLI 与多机工程执行工作台**

<p>
  <a href="https://github.com/tapaixx/Tap-Code/releases"><img src="https://img.shields.io/github/v/release/tapaixx/Tap-Code?include_prereleases&style=flat-square&logo=github&label=Release&color=1f6feb" alt="Latest Release"></a>
  <a href="https://github.com/tapaixx/Tap-Code/releases"><img src="https://img.shields.io/github/downloads/tapaixx/Tap-Code/total?style=flat-square&logo=github&label=Downloads&color=238636" alt="Total Downloads"></a>
  <a href="https://github.com/tapaixx/Tap-Code/stargazers"><img src="https://img.shields.io/github/stars/tapaixx/Tap-Code?style=flat-square&logo=github&label=Stars&color=e3b341" alt="GitHub Stars"></a>
  <img src="https://img.shields.io/badge/Tap_Code_Core-Rust_%C2%B7_Axum_%C2%B7_SQLite-dea584?style=flat-square&logo=rust&logoColor=white" alt="Tap Code Core">
  <img src="https://img.shields.io/badge/Tap_Code-Flutter_Multi--Platform-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Tap Code Client">
</p>

<p>
  <a href="#安装流程"><img src="https://img.shields.io/badge/macOS-Apple_Silicon-0e1218?style=flat-square&logo=apple&logoColor=white" alt="macOS Apple Silicon"></a>
  <a href="#安装流程"><img src="https://img.shields.io/badge/Windows-x64-0078D4?style=flat-square&logo=windows&logoColor=white" alt="Windows x64"></a>
  <a href="#安装流程"><img src="https://img.shields.io/badge/Linux-x64-FCC624?style=flat-square&logo=linux&logoColor=black" alt="Linux x64"></a>
  <a href="#安装流程"><img src="https://img.shields.io/badge/iOS-IPA-151a22?style=flat-square&logo=apple&logoColor=white" alt="iOS IPA"></a>
  <a href="#安装流程"><img src="https://img.shields.io/badge/Android-ARM64-3DDC84?style=flat-square&logo=android&logoColor=black" alt="Android ARM64"></a>
  <a href="#安装流程"><img src="https://img.shields.io/badge/Web-Self--Hosted-388bfd?style=flat-square&logo=googlechrome&logoColor=white" alt="Self-Hosted Web"></a>
  <img src="https://img.shields.io/badge/Native_AI_CLI-Claude_Code_%C2%B7_Codex_%C2%B7_Antigravity-79c0ff?style=flat-square&labelColor=0e1218" alt="Native AI CLIs">
</p>

<p>
  <a href="#快速开始">快速开始</a> ·
  <a href="#项目简介">项目简介</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#同类方案对比">同类方案对比</a> ·
  <a href="#界面预览">界面预览</a> ·
  <a href="#系统架构">系统架构</a> ·
  <a href="#更新与重新安装">更新与重新安装</a> ·
  <a href="#使用指南">使用指南</a> ·
  <a href="#安装流程">安装流程</a> ·
  <a href="#命令参考">命令参考</a> ·
  <a href="#源代码结构">源代码结构</a> ·
  <a href="https://github.com/tapaixx/Tap-Code/releases">下载安装包</a>
</p>

</div>

<img src="assets/promo-hero-banner.png" alt="Tap Code 原生 AI 工程工作台总览：桌面三栏工作台、移动端内联权限审批与双排实体终端键帽" width="100%">

> **预览版说明：** 目前提供预览版，本文的安装命令均带有 `--preview`（Windows 为 `-Preview`）；正式版发布后可省略。未加 `--preview` 而正式版尚未发布时，安装脚本提示「尚未发布正式版。如需安装预览版，请加 --preview。」并返回 `1`，本机不做任何更改，也不会自动改装预览版。

---

## 项目简介

**Tap Code** 将已经安装并登录的 Claude Code、Codex 和 Antigravity CLI 接入同一套自托管工作台。代码、CLI 进程和会话记录留在执行机器上；开发者可在电脑发起任务、在手机审批或补充要求、再回到终端审阅结果。也可将本地项目的构建与测试交给授权的远端算力，由执行内核校验冲突并写回本机。

- **跨设备接力**：结构化对话与原生终端随时切换；已受保管的 CLI 在客户端断开或兼容的内核更新期间继续执行。
- **本地项目，远端算力**：本地主工作区保留，由自己的 Linux、Mac 或 Windows 执行机器完成指定任务。任务完成与同步写回分别呈现。
- **多 Agent 工程协作**：在隔离工作树中并行实施、交叉审阅，由统筹会话跟进成员任务、验证结果、额度与资源状态。

### 选择适合你的使用方式

| 你想做什么 | 从这里开始 |
|---|---|
| 在 Mac 或 Windows 上连接现有 CLI | [下载桌面客户端](https://github.com/tapaixx/Tap-Code/releases)，在登录页安装本机执行内核或连接已有内核。 |
| 在 Linux VPS 或家庭服务器上持续运行 CLI | [部署执行内核](#场景二在-linux-服务器上部署浏览器或手机连接)，通过网页或已配对设备接入。 |
| 在 iPhone 或 Android 上接续任务 | 已有可访问的 HTTPS 地址时，直接用手机浏览器登录，无需安装或签名；需要原生客户端时再选择 [iPhone](#iphone) 或 [Android](#android) 安装包。 |

当前发布的是预览版；Tap Code 不提供模型订阅，使用执行机器上已有的 CLI 与其所属账户。

### 核心组件

| 核心组件 | 技术架构 | 运行位置与核心职责 |
| :--- | :--- | :--- |
| **执行内核（`Tap Code Core`）** | `Rust` · `Axum` · `SQLite` · 原生 `PTY` | 部署于代码与 AI CLI 所在的机器（支持 **Linux x64**、**Windows x64**、**macOS Apple 芯片**）。单端口统一提供 REST 接口、WebSocket 实时流与网页资源，并通过独立 `hold` 守护进程维持会话常驻。 |
| **全平台客户端（`Tap Code`）** | `Flutter` 跨平台统一渲染引擎 | 提供外观与交互一致的 **macOS**、**Windows**、**iOS**、**Android** 原生客户端及 **网页客户端**，支持多服务器并发连接、结构化对话审阅与原生终端控制。 |

> [!NOTE]
> **原生直连设计原则**：Tap Code 直接驱动机器上原有的官方 AI CLI，**不修改二进制程序、不劫持模型 API 请求、不改写或注入隐藏系统提示词**。既有的账号订阅与额度、项目级规范文件（`CLAUDE.md`／`AGENTS.md`）、MCP 服务器、Skills、Hooks 及本地编译工具链均原样生效。

### 同类方案对比

Tap Code 与 [T3 Code](https://github.com/pingdotgg/t3code)、[Orca](https://github.com/stablyai/orca) 都通过界面管理现有编程 Agent。三者的主要区别在于对执行环境、会话生命周期与跨机工作流的设计，而非简单的功能数量。

| 维度 | Tap Code | T3 Code | Orca |
| :--- | :--- | :--- | :--- |
| 产品定位 | 自托管的跨设备 CLI 工作台、多机算力与工程协作 | 多 Agent 控制平面，统一线程、工具与远程环境 | 面向并行 Agent 的桌面开发环境，集成工作树、编辑器及工单 |
| 架构与会话接续 | Rust 执行内核、Flutter 客户端；独立 `hold` 托管 PTY，兼容内核更新时保留已受保管的 CLI | 环境端服务与多端客户端；支持在更新、崩溃或重启后恢复符合条件的线程 | 桌面端及 `orca serve`；独立终端守护进程持有 PTY，支持会话恢复与重新连接 |
| 跨机开发 | 本地主工作区不迁移；远端授权副本完成任务后，经冲突校验写回来源目录 | 支持局域网、Tailscale、SSH 与 T3 Connect；空闲线程可携带对话及代码迁移至其他机器 | 支持 SSH 工作树、远端 Orca Server 与按工作区配置的云环境 |
| 多 Agent 协作 | 多工作树方案对比、跨 CLI 审查、持久化任务与统筹／成员管理 | 原生子代理、跨提供商及跨机器委派、可持久化工作流（Labs） | 并行工作树、GitHub／Linear 工单、Bot、可调度的 Orca CLI |
| 移动端 | 结构化审批与对话、原生终端及双排虚拟键帽、单设备输入权；iOS／Android 与 Web | iOS／Android 与 Web，支持线程审批、队列及设备通知 | iOS／Android 移动伴侣，支持对话、终端输入、文件与源代码管理 |
| 开发预览 | 自动识别开发端口，DOM 点选、区域及手绘标注，附带相关错误与失败请求 | 内置预览浏览器，支持元素选择、区域标注和 Agent 操作页面 | 内置浏览器、Design Mode、编辑器及多窗格工作区 |
| 连接与通知 | 可使用自己的地址、HTTPS 代理或 Tailscale，不要求项目提供的云中继；Web Push、Bark 及可选群机器人／Webhook | 支持直连或 T3 Connect；后台移动推送依赖 T3 Connect | 可经自有远程环境直连或使用 Orca Relay；移动伴侣支持通知 |
| 开源许可 | Apache-2.0 | MIT | MIT |

资料来源：[T3 Code 用户指南](https://github.com/pingdotgg/t3code/blob/main/docs/user/README.md)、[线程恢复](https://github.com/pingdotgg/t3code/blob/main/docs/user/updating.md#continue-threads-after-restarts)、[移动通知](https://github.com/pingdotgg/t3code/blob/main/docs/user/mobile-notifications.md)、[远程接入](https://github.com/pingdotgg/t3code/blob/main/docs/user/remote-access.md)、[预览浏览器](https://github.com/pingdotgg/t3code/blob/main/docs/user/browser.md)；[Orca 文档](https://orca.dev/docs/)、[会话恢复](https://orca.dev/docs/model/session-restore)、[移动伴侣](https://orca.dev/docs/mobile)、[运行方式](https://orca.dev/docs/ways-to-run)。

**为何选择 Tap Code？** 如果主要需求是在自己的多台机器之间分配工程任务、保留本地工作区与原始 CLI 运行环境，并在手机和电脑之间完整接续，Tap Code 的执行内核与 Flutter 客户端提供了一种面向上述场景的设计选择。若主要需求是桌面 IDE 工作区管理或广泛的模型提供商接入，Orca 和 T3 Code 也值得考虑。

以上为公开功能及架构比较，不是同机性能测试。内存占用、首屏加载、长对话滚动、重连耗时及多会话资源开销均需要在相同环境下测量，不能仅依据所用语言或框架判断。

本仓库公开提供源代码、[构建说明](docs/building.md)、[贡献指南](CONTRIBUTING.md)、跨平台安装脚本、发布工作流与带 SHA-256 校验文件的 [安装包](https://github.com/tapaixx/Tap-Code/releases)。公开发布从对应标签构建，检查各平台产物，客户端经独立的签名环节再发布。安装包的内容与构建来源可通过源码、工作流与发布记录核对；校验文件用于验证下载完整性，不代表已实现逐字节可复现构建。

---

## 核心特性

<img src="assets/promo-bento-features.png" alt="Tap Code 底层架构与工程能力总览：零侵入原生接入、独立进程守护、持久化队列与回合内注入、移动终端工程、单向远程算力池、多工作树并行竞优" width="100%">

### 1. 原生 AI CLI 零侵入接入与多配置治理

- **官方会话流只读解析**：原生支持 **Claude Code**、**Codex**、**Antigravity CLI（`agy`）** 与系统标准 Shell。执行内核直接只读监听各 CLI 写入磁盘的官方会话记录与进程状态，不靠猜测终端字符画面还原对话，确保工具轨迹与文件改动精确可靠。
- **既有开发环境无缝继承**：无需重新配置密钥或迁移工作流，直接复用机器上已登录的 CLI 凭据、自定义系统规则、MCP 服务矩阵及项目级 Hooks。
- **多组配置方案（Profile）切换**：在同一客户端内可视化维护各 CLI 的多套模型供应商、审批策略、思考强度与运行参数，新建会话时按需一键选用。

### 2. 结构化对话与全彩原生终端双模协同

- **结构化工程对话视图**：将冗长的终端输出提炼为清晰的工程卡片——支持行内附图缩略图、思考过程折叠、工具调用自动分组、语法高亮文件 Diff、测试交付卡片以及单轮耗时与费用估算。
- **全功能原生终端与移动实体键帽**：顶栏一键切换「对话／终端」视图（按设备与会话独立记忆偏好）。电脑端保留全宽原生 TUI；移动端自动按屏幕宽度重排阅读版，并在底部提供双排实体终端键帽（涵盖 <kbd>Esc</kbd>、<kbd>Shift+Tab</kbd>、<kbd>^C</kbd>、<kbd>/</kbd>、黏滞 <kbd>Ctrl</kbd>／<kbd>Alt</kbd> 及方向导航键）。

### 3. 独立 `hold` 会话守护、回合调度与在线审批

- **进程级会话隔离托管**：启用保管程序时，独立的 `tap-code-server hold` 进程持有会话的原生 PTY 与有界回放缓冲。浏览器关闭、手机锁屏、网络切换及兼容的 `Tap Code Core` 更新不会主动结束受保管的 CLI；重新连接后继续接收输出。主机重启、进程异常结束或不兼容的守护协议升级不在此保证范围内。
- **持久化指令队列与回合内注入**：CLI 执行期间发送的指令由内核持久化排队，当前回合空闲后按序自动投递；点击 **`⚡ 插入当前回合`** 可在下一次工具调用间隙即时注入补充上下文，无需强制中断重来。
- **内联权限审批与独占焦点保护**：命令执行、文件修改、目录信任与 `AskUserQuestion` 多选追问自动转为中文交互卡片，支持一键 **允许**、**拒绝** 或 **拒绝并说明**；多设备同屏观看同一会话时，终端输入权仅归属当前主动接管的单一设备，防止多端误触。

### 4. 本地项目，远程执行（单向出站内核池）

- **由本机发起的远端连接**：跨机通道由本机执行内核主动向授权的远端服务器发起。不需要为远端算力节点反向连接本机而额外开放入站端口，也无需切换主工作内核；远端执行内核本身须能通过已配置的网络路径访问。
- **项目级细粒度授权与隔离副本**：添加远程服务器不会自动授予本地目录访问权，支持按项目单独授权或随时撤销。首次派发任务时自动在远端克隆独立 Git 副本，后续会话自动复用。
- **状态明确分离与冲突保护写回**：界面严格区分「远程任务完成」与「代码同步写回」状态。远端推送经版本校验无冲突后自动安全写回本机原目录；若本机存在未同步的本地修改则自动拦截保护，由开发者在本机安全决策。

### 5. 多工作树并行竞优、跨引擎审查与预览标注

- **多 Worktree 方案并行对比**：在 Git 项目新建会话时点击 **`＋ 方案`**，同一提示词最多可并行开辟 3 个隔离 `.tap-code/worktrees/` 分支，分别指派不同 CLI 或模型独立实现，完成后在对比面板核对改动规模与效果并一键择优合并。
- **后台分支派工与只读「顺便问」**：输入草稿后使用 <kbd>Ctrl/⌘</kbd>+<kbd>Shift</kbd>+<kbd>Enter</kbd>（派给新会话）可将支线任务派发至后台独立工作树并行推进；选中任意一段回复点击 **顺便问**，即可基于当前上下文分叉出**只读沙盒会话**解答疑问，不污染主线上下文。
- **跨 CLI 只读交叉代码审查**：开发完成后一键唤醒另一款引擎（例如调用 Codex 审查 Claude Code 的代码改动）在只读模式下逐行检查，生成的严重／一般／建议分级意见直接映射为行内评论，点击 **交给它修** 即可闭环修复。
- **开发预览沙盒与画面圈选标注**：自动检测会话内启动的前端开发端口并打开隔离预览，支持**点选 DOM 元素、框选区域、手绘标注**，自动附带页面未捕获异常、`console.error` 与失败网络请求一并生成修改指令。

### 6. 全渠道离线通知、额度洞察与双版本线独立更新

- **多渠道离线消息触达**：当所有已登录设备均退至后台时，支持通过端到端加密 **Web Push**、**macOS 系统通知**、**Bark**（支持点击通知直接深链唤起对应会话）以及**企业微信、钉钉（含加签）、飞书（含签名校验）群机器人**或通用 JSON Webhook 推送「等你确认」与「本轮完成」提醒。
- **额度环、资源监控与费用统计**：底部状态栏实时呈现上下文窗口占用率、5 小时／每周额度环、本机 CPU／内存及会话衍生子进程（支持一键清理残留进程）；按今日、7 天、30 天统计各模型与项目的 Token 消耗与估算花费。
- **双版本线解耦热更新**：客户端（`app-*`）、托管网页端与执行内核（`core-*`）独立发布与升级。原生客户端未连接内核即可直连 GitHub Releases 检查自更新；Linux 网页端支持内存零重启热切换；执行内核升级若 30 秒健康检查未通过则自动回退至上一可用版本。

---

## 界面预览

> [!TIP]
> 以下全部实景界面截图与架构流程图均采用 `<picture>` 标签封装，**自动跟随当前 GitHub 浅色／深色外观实时切换**。

### 1. 电脑端三栏工程工作台

- **左栏（跨机连接与项目导航）**：统一聚合本机与多台远程服务器项目，按文件夹归组并默认折叠已结束会话；需要人工审批的会话自动置顶于「待处理」分区并以琥珀色圆点醒目提示。
- **中栏（结构化对话与回合控制）**：集中展示用户指令、思考耗时、工具执行步骤摘要、Markdown 技术说明及测试通过交付卡；底部输入栏支持模型、思考强度、审批模式与附件粘贴。
- **右栏（实时 Git Diff 审阅与辅助面板）**：按「上一轮」「未提交」「对比分支」「整段对话」实时检视文件改动，支持点击任意代码行撰写行内审阅评论并汇总修复。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-workspace-dark.png">
  <img alt="Tap Code 桌面三栏工程工作台：跨机项目侧栏、结构化对话与工具轨迹、右侧实时 Git Diff 审阅栏" src="assets/desktop-workspace-light.png" width="100%">
</picture>

### 2. 手机跨端接力：会话抽屉、内联审批与实体键帽终端

- **跨服务器会话抽屉（左）**：单手滑动切换本机与中转服务器会话，支持左滑置顶常用会话，并在底部实时检视宿主机 CPU 与内存负载。
- **内联中文权限审批（中）**：CLI 请求执行高敏脚本或修改文件时，对话流底部直接呈现结构化审批卡片，无需切回桌面即可放行、拒绝或附带补充要求。
- **自适应终端与双排键帽（右）**：针对窄屏终端自动优化排版，配合双排高频物理终端键帽与黏滞修饰键，在手机上亦能从容执行交互式命令与测试诊断。

| 跨服务器会话抽屉与待处理聚合 | 结构化对话与内联审批卡片 | 自适应终端与双排实体键帽 |
| :---: | :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-drawer-dark.png"><img alt="手机会话抽屉：展示本机与中转服务器分组、待处理提示与资源占用" src="assets/mobile-drawer-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-chat-dark.png"><img alt="手机结构化对话与中文权限审批卡片" src="assets/mobile-chat-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="assets/mobile-terminal-dark.png"><img alt="手机自适应宽度终端与双排实体终端键帽" src="assets/mobile-terminal-light.png" width="260"></picture> |

### 3. 本地项目，远程执行（单向内核池同步与写回）

- **本地上下文与远端算力解耦**：左侧会话栏仍停留在本地 `api-gateway` 项目视图下，会话实际在已授权的 `云端编译机` 独立副本上执行高负载编译与基准测试。
- **同步状态显式提醒**：顶部琥珀色提示条与底部状态栏明确提示「远程任务已完成，改动尚未写回本机」，避免误将远端完成等同于本地文件已更新。
- **一键校验与安全写回**：点击 **推送并写回本机** 后，经版本基线核对无冲突即自动写回本地原目录，开发者可立即在本机运行与验收。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-pool-dark.png">
  <img alt="本地项目远程执行：在本地项目下运行远程会话，完成后提示一键推送并写回本机" src="assets/desktop-pool-light.png" width="100%">
</picture>

### 4. 多代理团队协作面板

- **异构 CLI 协同编排**：在同一工程内由统筹会话拆分需求批次，并行调度多个 **Claude Code**、**Codex** 与 **Antigravity** 成员会话分别负责实现、审查与集成验证。
- **全局态势一屏掌控**：顶部实时汇总活跃成员数、待处理审批项、整体需求批次完成度及各成员当前所属工作阶段，点击任意成员卡片即可切入对应会话细节。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/desktop-team-dark.png">
  <img alt="多代理团队协作面板：统筹与多个 AI CLI 成员并行推进需求与验证" src="assets/desktop-team-light.png" width="100%">
</picture>

---

## 系统架构

<img src="assets/promo-workflow-render.png" alt="Tap Code 单向出站拓扑架构：移动终端、主力桌面与云端算力节点的工程闭环" width="100%">

### 组件拓扑与数据流向图

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/arch-flowchart-dark.png">
  <img alt="Tap Code 系统组件拓扑与数据流向图：全平台客户端、单端口执行内核、hold 独立会话守护与单向出站远端算力内核池" src="assets/arch-flowchart-light.png" width="100%">
</picture>

- **客户端接入层（Layer 01）**：Flutter 统一构建的桌面、移动与网页客户端通过同源 HTTP 与 WebSocket 连接执行内核；跨网访问可经 Tailscale 或 HTTPS 反向代理安全接入。
- **本地核心服务层（Layer 02）**：`Tap Code Core` 在单一端口承载全部接口与实时流，负责设备配对鉴权、输入焦点唯一归属仲裁、官方 CLI 磁盘会话流只读解析（Harness）、持久化消息队列及多渠道离线通知分发。
- **独立会话守护层（Layer 03）**：独立的 `tap-code-server hold` 进程持有受保管会话的原生 PTY；在兼容内核更新或重启期间，CLI 可以继续运行，内核重新连接后接续输出。
- **远端算力内核池（Layer 04 · 可选）**：由本机核心层主动向远端内核建立单向出站反向同步通道，按项目授权初始化隔离 Git 副本执行远端构建与测试，通过版本冲突保护校验后自动写回本机工作区。

---

## 快速开始

### 场景一：在 Mac 或 Windows 电脑上使用（管理本机与远程会话）

1. 前往 [Releases 页面](https://github.com/tapaixx/Tap-Code/releases) 下载最新 `app-*` 客户端安装包：
   - **Windows x64**：运行 `Tap-Code-<版本>-windows-x64-setup.exe`（当前用户安装，无需管理员权限，支持应用内自动更新）。
   - **macOS（Apple 芯片）**：打开 `Tap-Code-<版本>-macos-unsigned.dmg`，将 **Tap Code** 拖入「应用程序」（首次打开如遇未公证提示，在终端执行 `xattr -dr com.apple.quarantine "/Applications/Tap Code.app"` 或在「系统设置 → 隐私与安全性」点击「仍要打开」）。
2. 启动 **Tap Code**：
   - **使用本机 CLI**：在登录页点击「本机执行内核」，选择预览版频道一键下载安装并自动连接，无需手动复制凭据。
   - **连接远程服务器**：填写服务器地址与访问凭据，或用已登录设备生成的 8 位配对码／二维码登录。

### 场景二：在 Linux 服务器上部署（浏览器或手机连接）

以日常运行 Claude Code / Codex 的**普通用户**登录服务器，执行一键安装脚本：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview
loginctl enable-linger "$USER"   # 退出 SSH 后保持用户服务继续运行
```

安装完成后终端会**一次性显示初始访问凭据**（请立即妥善保存）。执行内核默认仅安全监听 `127.0.0.1:3001`：
- **本机或 SSH 隧道访问**：在本机执行 `ssh -N -L 13001:127.0.0.1:3001 user@server`，浏览器打开 `http://127.0.0.1:13001` 粘贴凭据登录。
- **手机与外网长期访问**：使用 Tailscale（`tailscale serve --bg 3001`）或 Caddy／Nginx 配置 HTTPS 反向代理，并通过 `--origin https://你的域名` 授权来源（详见下方 [Linux 远程连接](#5-远程连接)）。

### 场景三：用手机访问已有执行内核

1. 确认手机可通过 Tailscale 或可信 HTTPS 反向代理访问已运行的执行内核。不要直接将默认内核端口暴露至公网。
2. 使用 Safari 或 Android 浏览器打开该 HTTPS 地址，以访问凭据或已登录设备生成的配对码登录。Mac／Windows 桌面托管网页端时，桌面客户端须保持运行。
3. iPhone 需要主屏幕入口或 Web Push 时，在 Safari 中选择「添加到主屏幕」，启用「作为网页 App 打开」（如系统显示该选项），从主屏幕打开 Tap Code，再主动开启「系统通知」和允许 iOS 通知。普通 Safari 标签页不能代替此步骤。
4. 如需原生客户端，请参阅 [iPhone](#iphone) 或 [Android](#android) 安装说明。

### 场景四：在 Windows 服务器或开发机用命令行安装执行内核

在普通用户 PowerShell 中执行（无需管理员权限）：

```powershell
$env:TAP_CODE_CHANNEL = 'preview'
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
```

---

## 更新与重新安装

**优先使用更新，更新失败时再重新安装。**

- **会话影响对比**：一般更新会保留由保管程序持有的全部运行中会话；**重新安装执行内核会结束所有运行中的会话**并断开已连接设备，但会话记录、访问凭据、设备凭据与自定义插件／主题均保留。
- **配置项说明**：卸载执行内核会移除 `server.env` 中的监听地址（`--listen`）、反向代理来源（`--origin`）与更新频道设置。重装前请先用下方命令查看当前监听地址与来源，并在重装命令中按需带回。
- **执行位置要求**：切勿在 Tap Code 自己的会话终端中执行卸载或重装命令，请通过 SSH 或系统独立终端执行。`uninstall.sh` 检测到运行于待卸载服务内或缺少控制终端时会拒绝执行并返回非零状态码，搭配 `&&` 连接时不会继续执行后续安装。
- 以下所有命令均不要求关闭系统安全设置。

### Linux 执行内核（当前用户）

- **一般更新**：在客户端「设置 → 版本与更新」在线更新，或在终端执行：

```bash
tap-code update
```

- **重新安装（保留数据与凭据）**：

1. 查看当前监听地址与来源（仅列出这两项，不显示其他配置）：

```bash
grep -E '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' "${XDG_CONFIG_HOME:-$HOME/.config}/tap-code/server.env" 2>/dev/null || true
```

2. 卸载现有程序文件（默认保留数据目录），交互确认完成且卸载成功后自动重装预览版：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash && \
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview
```

如需带回原有监听地址或反向代理来源，请在 `install.sh` 参数末尾一并补充（示例）：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash && \
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview --listen 127.0.0.1:3001 --origin https://tap.example.com
```

### Linux 执行内核（root 系统级 `--system`）

- **一般更新**：在客户端「设置 → 版本与更新」在线更新，或以 root 执行 `tap-code update`。
- **重新安装（保留 `/var/lib/tap-code` 数据与凭据）**：

1. 查看当前监听地址与来源：

```bash
grep -E '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' /etc/tap-code/server.env 2>/dev/null || true
```

2. 以 root 在 SSH 或独立终端执行卸载（保留数据），确认成功后自动重装预览版（如需带回 `--listen` 或 `--origin`，按上方示例附在 `--preview` 之后）：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash -s -- --system && \
  curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --system --preview
```

### Mac 客户端（`Tap Code.app`）

- **一般更新**：在「设置 → 版本与更新」点击「更新」，客户端在后台核对校验码与发布签名后自动替换并重启；已保存的服务器与设置均保留，不影响运行中的本机执行内核会话。
- **终端重新安装**：当应用内更新失败或客户端无法打开时，可在系统「终端」中执行以下命令，自动查询公开仓库最新 `app-*` 版本的 `.dmg` 与 `.sha256`、核对校验码、退出旧版、替换 `/Applications/Tap Code.app` 并重新打开（已保存的服务器与设置保留，无需关闭系统安全设置）：

```bash
(
  set -euo pipefail
  APP="/Applications/Tap Code.app"
  NEW="/Applications/Tap Code.new.app"
  WORK=$(mktemp -d)
  trap 'hdiutil detach "$WORK/mnt" -quiet 2>/dev/null || true; rm -rf "$WORK" "$NEW"' EXIT
  URL=$(curl -fsSL "https://api.github.com/repos/tapaixx/Tap-Code/releases?per_page=100" |
    grep -o 'https://[^"]*/app-[^"]*-macos-unsigned\.dmg"' | tr -d '"' |
    sed -E 's#.*/app-(pre-)?([0-9.]+)/.*#\2 &#' | sort -V | tail -n 1 | cut -d ' ' -f 2)
  cd "$WORK"
  curl -fL --progress-bar -O "$URL"
  curl -fsSL "$URL.sha256" | shasum -a 256 -c -
  mkdir mnt
  hdiutil attach "$(basename "$URL")" -nobrowse -readonly -mountpoint "$WORK/mnt" -quiet
  rm -rf "$NEW"
  ditto "mnt/Tap Code.app" "$NEW"
  if pgrep -x Tap-Code-Client >/dev/null; then
    osascript -e 'tell application id "com.tap-code.client" to quit' || true
    for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Tap-Code-Client >/dev/null || break; sleep 1; done
  fi
  if pgrep -x Tap-Code-Client >/dev/null; then
    echo "Tap Code 仍在运行，请先退出后重新执行。" >&2
    exit 1
  fi
  rm -rf "$APP"
  mv "$NEW" "$APP"
  open "$APP"
)
```

### Mac 本机执行内核

- **一般更新**：在 Mac 客户端「设置 → 版本与更新」或「本机执行内核」中在线更新，受保管会话保持运行。
- **重新安装（保留数据与凭据）**：会结束当前所有运行中的会话并移除本机监听配置。请先在系统「终端」（勿在 Tap Code 会话内）查看当前监听地址与来源，再执行卸载脚本（保留数据），完成后打开 Mac 客户端，在「本机执行内核」中重新安装并按需恢复局域网访问等设置：

```bash
grep -E '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' "${XDG_CONFIG_HOME:-$HOME/.config}/tap-code/server.env" 2>/dev/null || true
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash
```

### Windows 执行内核与桌面客户端

- **一般更新**：桌面客户端在「设置 → 版本与更新」点击「更新」自动校验签名并替换重启；执行内核在客户端「设置 → 版本与更新」或「本机执行内核」在线更新（受保管会话不中断）。
- **重新安装执行内核（保留 `%LOCALAPPDATA%\tap-code\data\` 数据与凭据）**：会结束所有运行中的会话并移除 `server.env` 中的监听与来源配置。请在普通用户 PowerShell（勿在 Tap Code 会话内）执行：

1. 查看当前监听地址与来源：

```powershell
Select-String -Path "$env:APPDATA\tap-code\server.env" -Pattern '^(TAP_CODE_LISTEN|TAP_CODE_ORIGINS)=' -ErrorAction SilentlyContinue
```

2. 卸载现有执行内核（保留数据），确认卸载成功后重装预览版（如需带回监听地址或来源，取消对应注释并填写）：

```powershell
powershell -NoProfile -Command "irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 | iex"
if ($LASTEXITCODE -eq 0) {
  $env:TAP_CODE_CHANNEL = 'preview'
  # $env:TAP_CODE_LISTEN = '127.0.0.1:3001'
  # $env:TAP_CODE_ORIGIN = 'https://tap.example.com'
  irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
}
```

- **重新安装桌面客户端**：先退出正在运行的 Tap Code，前往[发布页面](https://github.com/tapaixx/Tap-Code/releases)下载最新 `Tap-Code-<版本>-windows-x64-setup.exe` 直接覆盖安装，无需先卸载；已保存的服务器与设置均保留。

### Android 客户端

- **一般更新**：在「设置 → 版本与更新」点击「更新」，客户端下载并核对新版后，由系统提示确认安装；首次更新时须按提示允许 Tap Code 安装未知应用。按钮显示为「下载」的较早版本，由浏览器下载新版 APK 后直接覆盖安装。
- **重新安装（无命令行方式）**：前往[发布页面](https://github.com/tapaixx/Tap-Code/releases)下载最新 `Tap-Code-<版本>-android-arm64.apk`，直接在手机上打开覆盖安装，**无需先卸载**。每次发布均使用同一把固定发布密钥签名，覆盖安装会保留本机保存的服务器与设置；如果先卸载旧应用，本机保存的服务器与设置会被清除（不影响服务器上的执行内核）。

### iPhone 客户端

- **一般更新**：在 SideStore 或 AltStore 中通过订阅源（预览版 `ios-source-preview.json`、正式版 `ios-source.json`）直接点击更新，或在「设置 → 版本与更新」点击「下载」重新获取 IPA 后签名覆盖安装。
- **重新安装（无命令行方式）**：前往[发布页面](https://github.com/tapaixx/Tap-Code/releases)下载最新 `Tap-Code-<版本>-ios-unsigned.ipa`，使用**原本相同的签名工具与同一 Apple ID 证书**重新签名覆盖安装，**无需先卸载**。以原签名工具与原账号覆盖安装会保留本机保存的服务器与设置；如果先卸载旧应用，本机保存的服务器与设置会被清除；若更换签名工具或 Apple ID，新旧应用会在主屏幕并存且数据隔离（均不影响服务器上的执行内核）。

---

## 使用指南

| 高频工程操作 | 触发方式与快捷入口 |
| :--- | :--- |
| **全局检索项目与会话** | 电脑端按 <kbd>Ctrl / ⌘</kbd> + <kbd>K</kbd>，或点击左侧会话栏顶部搜索框 |
| **换行与发送消息** | 对话输入框内按 <kbd>Enter</kbd> 发送（忙碌时自动加入队列），<kbd>Shift</kbd> + <kbd>Enter</kbd> 换行 |
| **后台独立分支派工** | 输入草稿后按 <kbd>Ctrl / ⌘</kbd> + <kbd>Shift</kbd> + <kbd>Enter</kbd>，或点击输入框 `＋ → 派给新会话` |
| **支线只读沙盒提问** | 在对话流中划词选中任意回复或输出片段，点击浮出的 **顺便问**（不污染主会话上下文） |
| **回合内即时补充上下文** | CLI 执行期间点击待发队列项或输入框旁的 **`⚡ 插入当前回合`** |
| **切换对话／原生终端** | 点击会话顶栏右侧的 **对话／终端** 切换按钮（按设备与会话独立记忆） |
| **检视 Diff 与行内评论** | 点击顶栏 `+N −M`、交付卡 **查看改动** 或展开右侧 **改动** 面板，点击行号添加评论 |

### 1. 项目管理、新建会话与历史接续

- **添加项目与新建会话**：在左侧会话栏点击 **新会话**，选择服务器上的项目文件夹（支持自动列出 CLI 最近使用过的工作目录），选择要启动的 CLI（Claude Code、Codex、Antigravity 或终端），并在底部选项列按需指定**配置方案、审批模式、模型、思考强度与快速模式**。
- **新会话直接携带附件**：尚未启动会话前，即可在「新会话」输入框中直接**粘贴剪贴板截图、拖放文件或点击「+」选择图片与文件**；图片支持先行圈选标注，发送首条消息时自动创建会话并按目标 CLI 语法注入文件引用。
- **接续 CLI 原有历史**：点击会话栏底部的「历史对话」或项目下的「接着之前的对话」，可直接列出该机器上由 CLI 原生保存、尚未在 Tap Code 打开的历史记录，点击即通过 `--resume` 在原目录无缝继续。
- **会话栏分组与状态识别**：会话按项目文件夹归组，同一项目内的已结束会话默认折叠在底部「已结束 N 个」中；需要人工介入的会话（权限审批、提问）自动置顶在「待处理」区域并以琥珀色圆点醒目标识。

### 2. 对话与终端切换、消息队列与权限审批

- **双视图独立记忆**：点击顶栏右侧的 **对话／终端** 按钮随时切换视图（手机默认显示对话，电脑默认显示终端，每台设备按会话独立记住选择）。
- **忙碌排队与即时插话**：当 CLI 正在执行任务时，发送按钮自动变为 **加入队列**，消息由执行内核持久化保管并在当前回合结束后依次送达；若需中途纠正方向，点击队列项或输入框旁的 **⚡ 插入当前回合**，CLI 会在下一次工具调用间隙立即读入该消息。
- **在线回应审批与提问**：遇到命令执行、文件修改或 `AskUserQuestion` 多选提问时，对话流底部直接弹出结构化卡片，支持点击 **允许**、**拒绝**、**拒绝并说明** 或填写自定义补充回答；遇到无法结构化识别的复杂交互菜单时，点击 **在终端中处理** 即可配合双排实体键帽完成操作。
- **多设备输入权接力**：多台设备可同时实时观看同一会话。终端与快捷键输入权仅归属一台设备；切换到另一台设备准备操作时，点击提示条的 **切换到这台** 即可安全接管，防止多端误触。

### 3. 代码审阅、多方案并行、派工与交叉审查

- **改动审阅与行内评论**：点击顶栏的 `+N −M`、交付卡上的 **查看改动** 或展开右侧栏切至 **改动**，即可按「上一轮」「未提交」「对比分支」「这段对话」查看语法高亮 Diff。点击任意代码行号可撰写行内审阅意见，多条意见可一键汇总放入输入框交给 CLI 修改。
- **多方案并行对比（`+ 方案`）**：在有提交记录的 Git 项目新建会话时，点击输入卡上方的 **＋ 方案**（最多 3 个方案），可为不同方案分别指定不同的 CLI 或模型。发送后各方案在独立的 `.tap-code/worktrees/` 分支中并行实现，完成后通过 **比较方案** 面板对比改动行数与效果，一键合并最佳方案并清理其余工作树。
- **派给新会话与选中文字「顺便问」**：
  - 点击输入框「+ → 派给新会话」（电脑快捷键 `Ctrl/⌘ + Shift + Enter`），可在不打断当前对话的前提下，将草稿派发到独立 Worktree 的新子会话并行处理，完成后在当前输入卡上方直接查看改动并合并。
  - 在对话中选中任意一段回复、思考或命令输出，浮出 **引用**（按 Markdown 引用块插入输入框）与 **顺便问**（基于当前上下文分叉出一个**只读沙盒会话**解答支线问题，不污染主对话上下文）。
- **跨 CLI 交叉审查**：任务完成后，在子任务列或右侧「改动」栏顶部点击 **交叉审查**，即可唤醒另一款 CLI（如用 Codex 审查 Claude Code 的改动）在只读模式下逐行检查，产出的严重／一般／建议分级意见直接映射为行内评论，点击 **交给它修** 即可闭环修复。

### 4. 开发预览、画面标注、项目动作与 Git 菜单

- **开发服务器在线预览与视觉标注**：会话内运行前端开发服务（如 Vite、Next.js）时，底部状态栏自动浮现监听端口，点击即可在侧边或全屏打开沙盒预览。开启 **标注** 工具条后，支持 **点元素**、**框一块**、**手绘** 逐处填写修改要求，系统自动生成带标记的截图并收集页面未捕获异常、`console.error` 与失败请求，一并整理进输入框。
- **项目快捷动作（`▶ 动作`）**：点击状态栏的 **▶ 动作 → 编辑动作…**，可将常用构建、测试、Lint 命令保存至项目根目录的 `tap-code.json`（可纳入版本控制，团队共享），之后一键在专属附属终端中运行或重跑。
- **Git 快捷菜单与本机资源管理**：点击状态栏左下角的分支名或右侧栏的 **Git**，即可完成切换／新建／合并／变基分支、拉取、推送（推送前展示待推送提交明细）、贮藏及提交拣选／回滚；点击状态栏右下角的 **本机** 可查看整机 CPU、内存及每个会话开启的子进程与监听端口，并可单独清理残留子进程。

### 5. 多服务器连接与「本地项目，远程执行」

- **连接其他服务器**：在「设置 → 服务器」中通过扫码或输入 8 位配对码连接其他运行 `Tap Code Core` 的机器（支持自动探测在线 Tailscale 节点）。连接后远端项目直接呈现在左侧会话栏，无设备在前台查看满 5 分钟后自动休眠省流，点击即刻重连，远端提醒同样经本机统一转发。
- **本地项目，远程执行**：当本机为轻薄本而编译测试在远程大内存 Linux 服务器时，无需把主工作区迁往远端：
  1. 在本机添加一次远程服务器；
  2. 在本地项目的「新会话」页点击 **执行位置：本机**，选择该远程服务器并确认首次授权；
  3. 发送任务后，本机内核主动建立反向同步通道，在远端自动克隆独立副本并调用远端 CLI 与算力执行；
  4. 任务完成后界面明确区分「任务完成」与「同步状态」——点击 **推送并写回本机**（或在远端会话内执行 `git push`），核对将提交的文件与差异、按需填写提交说明后，改动即自动安全写回本机原目录；若本地同时有未同步修改则自动保护拦截，绝不覆盖本地工作区。

### 6. 设备安全、离线通知与独立版本更新

- **设备配对与凭据管理**：新设备优先在已登录设备的「设置 → 设备与登录 → 扫码登录新设备」通过一次性 8 位配对码（不区分大小写，有效期 5 分钟，双端核对 4 位校验码）登录；设备遗失或不再使用时可随时在列表内单独撤销。
- **离线推送渠道**：开启「系统通知」可订阅端到端加密的 Web Push（iOS 需先添加到主屏幕）；在「设置 → 通知渠道」中可配置 **Bark**（支持点击通知直接唤起客户端对应会话）或 **企业微信、钉钉（含加签）、飞书（含签名校验）群机器人**与通用 JSON Webhook。
- **客户端与执行内核独立更新**：打开「设置 → 本设备 → 版本与更新」，选择「客户端」（网页端为「网页客户端」）管理当前设备的 **客户端／网页客户端更新**（原生客户端直连 GitHub Releases 检查更新，即使未连接任何执行内核也可升级；Linux 网页端支持内存热切换零重启与回退）；选择「执行内核」管理当前服务器的 **执行内核更新**（升级时受保管会话保持运行，30 秒健康检查未通过自动回退上一版）。

---

## 安装流程

以下两章提供完整的跨平台部署步骤与脚本参数说明：

- [安装流程](#安装流程)：[版本线与安装包对照](#版本线与安装包对照)及按平台从头到尾的部署、远程连接、迁移与卸载步骤。
- [命令参考](#命令参考)：每个脚本与命令的选项、默认值、权限、退出码与目录结构。

### 版本线与安装包对照

发布分为**执行内核**（`Tap Code Core`，标签 `core-pre-<版本>`／`core-<版本>`）与**客户端**（`Tap Code`，标签 `app-pre-<版本>`／`app-<版本>`）两条独立版本线，每个安装包与压缩包均附带同名的 `.sha256` 校验文件。请按设备用途在[发布页面](https://github.com/tapaixx/Tap-Code/releases)选择对应的版本线下载，或直接使用下方脚本安装：

#### 1. 执行内核（`Tap Code Core`，标签 `core-pre-<版本>`／`core-<版本>`）

执行内核安装包仅包含执行内核与部署脚本（文件名以 `tap-code-kernel-` 开头，不含网页客户端、默认插件或默认主题），用于运行 AI CLI、保管终端会话并提供接口与 WebSocket 服务；Linux 新安装时由 `install.sh` 自动另行下载同频道网页客户端包。`core-pre-0.0.2` 及之后的版本可直接一次更新到纯执行内核包；首个公开预览版 `core-pre-0.0.1` 会先自动升级到过渡版本（`tap-code-core-`），再更新一次即可到最新版本：

| 执行机器 | 发布包文件名 | 安装方式 |
|---|---|---|
| Linux x64 | `tap-code-kernel-<版本>-linux-x64.tar.gz` | `curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh \| bash -s -- --preview`（同时自动下载并安装网页客户端；root 系统级部署须加 `--system`） |
| macOS（Apple 芯片） | `tap-code-kernel-<版本>-macos-arm64.tar.gz` | 在 Mac 客户端「本机执行内核」中一键安装，或运行上方 `install.sh` 命令 |
| Windows x64 | `tap-code-kernel-<版本>-windows-x64.zip` | PowerShell（当前用户，无需管理员权限）：`$env:TAP_CODE_CHANNEL='preview'; irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 \| iex`，或在 Windows 客户端「本机执行内核」中安装 |

#### 2. 客户端（`Tap Code`，标签 `app-pre-<版本>`／`app-<版本>`）

用于连接本机或远程执行内核：

| 使用场景 | 发布包文件名 | 安装与使用说明 |
|---|---|---|
| Windows（x64，Windows 10/11） | `Tap-Code-<版本>-windows-x64-setup.exe` | 安装程序，仅为当前用户安装，无需管理员权限，安装后支持应用内自动更新；尚未代码签名，首次运行如遇 SmartScreen 提示请选择「更多信息 → 仍要运行」。另附便携版压缩包 `Tap-Code-<版本>-windows-x64-unsigned.zip`（解压即用，不支持应用内自动更新） |
| Mac（Apple 芯片，macOS 12 及以上） | `Tap-Code-<版本>-macos-unsigned.dmg` | 打开后将「Tap Code」拖入「应用程序」，支持应用内自动更新；未经 Apple 公证，首次打开请在「系统设置 → 隐私与安全性」点击「仍要打开」，或在终端执行 `xattr -dr com.apple.quarantine "/Applications/Tap Code.app"` |
| Android（64 位 ARM，Android 9 及以上） | `Tap-Code-<版本>-android-arm64.apk` | 已使用固定发布密钥签名，可直接安装并支持覆盖更新 |
| iPhone（iOS） | `Tap-Code-<版本>-ios-unsigned.ipa` | 未签名，须使用自有证书重新签名后安装；也可在 SideStore／AltStore 中添加订阅源自动获取更新（预览版 `ios-source-preview.json`、正式版 `ios-source.json`） |
| 网页客户端 | `Tap-Code-<版本>-web.tar.gz` | Linux 执行 `install.sh` 时自动随同安装至独立的 `web-client/` 目录，之后在「设置 → 版本与更新」独立更新；Mac 与 Windows 桌面客户端已内置此网页资源并在客户端开启期间按需挂载至本机执行内核端口，客户端关闭后网页端随之停止提供 |

### 开始之前：权限与安全

- 持有访问凭据的设备，可以用执行内核所在的系统用户身份执行任何命令：打开终端、读写该用户可访问的文件、访问该用户可访问的网络。
- 请用普通用户安装。最简单的是你自己的登录用户：CLI 直接使用你已登录的 `~/.claude`、`~/.codex`。
- 需要与个人文件隔开时，新建专用用户（例如 `sudo useradd --create-home --shell /bin/bash tapcode`），通过 SSH 或 `sudo machinectl shell tapcode@` 以该用户实际登录后，再登录 CLI、存放项目并安装。`sudo -u tapcode` 无法使用该用户的 systemd 用户服务。另请对该用户执行一次 `sudo loginctl enable-linger tapcode`。
- 以 root 运行等于交出整台机器。系统级部署必须由 root 执行并明确加 `--system`，见[系统级部署](#系统级部署)。
- 执行内核默认只监听 `127.0.0.1:3001`。不要把端口直接开放到公网，也不要监听 `0.0.0.0`；远程设备请通过 SSH 隧道、HTTPS 反向代理或 Tailscale 连接。
- 请勿通过不受信任的网络发送访问凭据。

### 名词说明

- **执行内核**：在服务器上运行 CLI、保存会话记录，并提供网页、API 与 WebSocket 的服务。
- **实例**：一份独立安装的执行内核，以实例名称区分，默认名称为 `tap-code`。
- **频道**：更新来源，分为正式版（`stable`）与预览版（`preview`）。
- **保管程序**：为每个会话保持 CLI 运行的独立程序。执行内核重启或更新时，受保管的会话不中断。
- **控制终端**：你正在输入命令的终端窗口。自动化脚本、计划任务与管道中通常没有控制终端。
- **linger**：systemd 的设置，使普通用户退出登录后，其用户服务继续运行。
- **LaunchAgent**：macOS 在用户登录后自动运行的服务。
- **旧服务管理器**：旧版本在 `127.0.0.1:3199/manage/` 提供的独立管理页（Manager），新版本已移除。

### Linux

#### 1. 前置需求

- Linux x86_64（amd64），使用 systemd。
- 工具：`curl`、`tar`、`sha256sum`、`systemctl` 与 `python3`（安装与卸载脚本用它检查参数、安装包与路径）。缺少时脚本提示「请先安装 …。」并返回 1。已登录的 GitHub CLI（`gh`）可用时，安装脚本优先用它下载。
- Claude Code、Codex 等 CLI 已由运行 Tap Code 的用户安装并登录。
- 普通用户安装时，建议执行一次 `loginctl enable-linger "$USER"`，使退出登录后服务继续运行（可能需要输入密码）。

不需要 git、Node.js 或 Rust。

#### 2. 下载并查看脚本，然后执行

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh
less install.sh                      # 查看脚本内容
bash install.sh --preview            # 预览版（正式版发布前使用）
```

正式版发布后，可省略 `--preview`：

```bash
bash install.sh                      # 正式版
```

也可以不保存文件，直接执行：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.sh | bash -s -- --preview
```

安装摘要示例：

```text
实例：tap-code（当前用户）
状态：运行中
部署命令：/home/alice/.local/bin/tap-code
本机工作区：http://127.0.0.1:3001
远程连接请使用 SSH 隧道或 HTTPS 反向代理。请勿通过不受信任的网络发送访问凭据。
如需在退出登录后继续运行：loginctl enable-linger alice
```

更新请使用 `tap-code update`。同一台机器可以用 `--name` 安装多个实例，例如测试用的 `bash install.sh --preview --name tap-test --listen 127.0.0.1:3011`。各实例有自己的服务、程序、数据与设置，命令也以实例名称命名（例如 `tap-test status`）。

<details>
<summary>展开查看：安装脚本执行步骤、异常提示与重复运行行为</summary>

安装脚本的步骤：

1. 检查全部参数、平台与工具；有误时不做任何更改，参数错误返回 2。
2. 按频道解析要安装的执行内核版本（正式版经 `releases/latest` 跳转取得 `core-<版本>`，不消耗 API 配额；预览版从 GitHub Releases 挑选带有 Linux x64 附件的最新一版；也可使用 `--version <版本>` 直接指定），显示「==> 正在下载 Tap-Code preview 安装包（tapaixx/Tap-Code，版本 …）」（正式版为 `stable`），下载执行内核包 `tap-code-kernel-<版本>-linux-x64.tar.gz`（过渡版本及更早的版本为 `tap-code-core-<版本>-linux-x64.tar.gz`，只知道版本号时先尝试前者）与对应的 `.sha256`。执行内核包自带网页客户端时直接使用；不带时，另下载同一频道、与该执行内核兼容的最新网页客户端包 `Tap-Code-<版本>-web.tar.gz` 与 `.sha256`（按各版本的 `Tap-Code-<版本>-release.json` 比较接口兼容等级，不兼容的版本跳过并列出）。两者分别核对校验码与安装包结构。以下情况返回 1，本机不做任何更改：
   - 正式版尚未发布：「尚未发布正式版。如需安装预览版，请加 --preview。」
   - 匿名查询配额用完：「GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。」（可登录 `gh` 或使用 `--version` 指定版本）
   - 其他查版失败：「未能找到可安装的版本。」
   - 其他下载失败：「未能下载安装包。」或「未能下载校验文件。」（使用 GitHub CLI 时为「GitHub CLI 未能下载安装包。」）
   - 校验不符：「安装包与校验文件不符，尚未更改本机。」
   - 安装包结构有误：「安装包结构有误，尚未更改本机。」
   - 平台不受支持：「目前没有适用于此平台的安装包。」
   - 找不到网页客户端包：「未能找到可安装的网页客户端版本。」；都与该执行内核不兼容时：「未能找到与此执行内核兼容的网页客户端版本（不兼容：…）。」
   - 网页客户端下载失败：「未能下载网页客户端安装包，尚未更改本机；请检查网络后重新运行安装。」或「未能下载网页客户端校验文件，尚未更改本机；请检查网络后重新运行安装。」（使用 GitHub CLI 时为「GitHub CLI 未能下载网页客户端安装包，尚未更改本机；请检查网络后重新运行安装。」）
3. 以当前用户的 systemd 用户服务（`tap-code.service`）安装并启动执行内核，监听 `127.0.0.1:3001`，通过健康检查才算完成。健康检查只认本实例的程序：同一地址由其他程序（例如另一个实例）回应时不算通过。以下情况返回 1，不显示首次访问凭据：
   - 端口被占用：「监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。请重新运行安装并用 --listen 指定其他地址，或停止占用该端口的程序。」重新运行安装时给出的 `--listen`、`--origin` 会写入设置，显示「此实例尚未成功启动，已应用新的 --listen 或 --origin。」后再启动。
   - 其他原因：「执行内核未通过健康检查。请检查 tap-code logs，修复后执行 tap-code start 或重新运行安装。」
4. 首次安装时先显示初始访问凭据，再显示安装摘要：
   - 已启用 linger 时不显示最后一行；系统级安装时写「（系统级）」，也没有最后一行。
   - 使用 `--no-start` 时状态写「已安装，未启动」，并在本机工作区之后显示「请执行：tap-code start」。
   - Linux 实例尚未安装网页客户端时（例如手动安装了不带网页客户端的执行内核包），在本机工作区之后显示「网页客户端：尚未安装，暂时无法打开网页。」与补装方法：执行 `tap-code update`；无法下载时，将网页客户端包传到本机并解压，再执行 `tap-code apply --web <解压出的 tap-code-web 目录>`。
   - 命令所在目录不在 `PATH` 中时，另外显示「请将 /home/alice/.local/bin 加入 PATH。」。

已有执行内核时再次运行安装脚本，显示「执行内核已安装；保留现有版本、设置和运行状态。」与安装摘要：不更新版本、不改设置、不启动或停止服务，只处理旧服务管理器与旧入口的迁移（见第 10 步）；Linux 实例尚未安装网页客户端时一并安装。安装在启动前中断时，再次运行安装脚本会继续启动并发出首次访问凭据。已安装实例再次传入参数时的提示：

- 给出 `--listen` 或 `--origin` 时：「未应用 --listen 或 --origin：此实例已安装。」与「请编辑 /home/alice/.config/tap-code/server.env 中的 TAP_CODE_LISTEN 或 TAP_CODE_ORIGINS，然后执行：tap-code restart」「TAP_CODE_LISTEN 只接受 IP:PORT；使用 Docker 网络时请填写该网络的网关 IP。」。
- 给出 `--preview`，而该实例使用正式版频道时：「未应用 --channel：此实例已安装。请执行：tap-code channel preview」。未加 `--preview` 时安装脚本不指定频道，不会提示切换到正式版。

</details>

#### 3. 记下首次访问凭据

首次安装成功时，终端只显示一次：

```text
首次访问凭据：〈本次新建的值〉
请保存在密码管理器中。登录后可在“设置 → 设备与登录”配对其他设备并撤销此凭据。
```

- 该值只在控制终端显示一次，不写入日志、命令输出或其他文件。请立即保存。
- 以 root 安装时，前面另有一行「此执行内核以 root 运行。持有访问凭据的设备可以操作本机的 root 终端。建议以日常使用 CLI 的用户安装。」
- 再次运行安装脚本不会生成第二把凭据，也不会再次显示；已有凭据、凭据曾发出后已撤销时也一样。
- 没有控制终端时不创建凭据，显示「没有控制终端，未创建首次访问凭据。请在服务器终端执行：tap-code token create --label '恢复登录'」。
- 在 Tap Code 自己的终端里安装时也不创建凭据（该终端会保存回放），显示「此终端会保存回放，未创建首次访问凭据。请改用 SSH 终端，或在其中执行：tap-code token create --label '恢复登录'」。
- 凭据丢失或已全部撤销时，在服务器终端执行 `tap-code token create --label '恢复登录'` 创建新的凭据，无需重新安装（系统级实例加 `sudo`）。

#### 4. 打开工作区

在服务器本机打开 `http://127.0.0.1:3001`，粘贴访问凭据登录。同一地址同时提供网页、API 与 WebSocket，没有第二个网页端口。

#### 5. 远程连接

执行内核只监听本机。从其他设备连接时选择以下方式之一。

**SSH 隧道**（最简单，无需改动服务器）：

```bash
ssh -N -L 13001:127.0.0.1:3001 user@server
```

保持该命令运行，在本机浏览器打开 `http://127.0.0.1:13001`。

**HTTPS 反向代理**（手机长期使用时推荐）：把整个站点转发到执行内核，并保留 `Host`、`Origin` 与 WebSocket 升级。安装时用 `--origin` 写入你的 HTTPS 网址：

```bash
bash install.sh --preview --origin https://tap.example.com
```

Caddy 示例：

```text
tap.example.com {
    reverse_proxy 127.0.0.1:3001
}
```

Nginx 示例：

```nginx
server {
    listen 443 ssl;
    server_name tap.example.com;
    # ssl_certificate 与 ssl_certificate_key 按你的证书配置
    location / {
        proxy_pass http://127.0.0.1:3001;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Origin $http_origin;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 1d;
    }
}
```

已经安装过的执行内核，请在部署设置 `server.env` 的 `TAP_CODE_ORIGINS` 写入网址（多个以英文逗号分隔），再执行 `tap-code restart`；再次运行安装脚本不会更改已有设置，只提示「未应用 --listen 或 --origin：此实例已安装。」。

反向代理运行在 Docker 中时，用 `--listen docker:网络名` 安装（例如 `--listen docker:proxy_net`）：

- 执行内核改为监听该 Docker 网络的网关地址，容器可以访问，外部不能访问。代理应转发到该网关 IP 的 3001 端口。
- 安装的用户须能执行 `docker`；找不到该网络时显示「找不到 Docker 网络 proxy_net 的网关。」并返回 1。
- 已安装的执行内核只能在 `server.env` 中填写网关 IP，`docker:` 写法仅在安装时有效。

**Tailscale**：在服务器执行 `tailscale serve --bg 3001`，用 Tailscale 给出的 HTTPS 网址连接；安装时把该网址传给 `--origin`。

推送通知需要 HTTPS 网址，执行内核还须能访问 Apple、Google、Mozilla 的推送服务。

#### 6. 配对与撤销设备

- 在已登录的设备打开「设置 → 设备与登录 → 扫码登录新设备」，用新设备扫码或输入 8 位配对码，两边核对 4 位数字后允许。配对码 5 分钟内有效、只能使用一次，二维码中不含长期凭据。
- 同一页面列出每台设备，可单独退出或撤销访问凭据。设备丢失时请撤销它；任何一把凭据都能创建新的凭据，请把可疑的凭据全部撤销。
- 新设备登录后，建议撤销初始访问凭据。

#### 7. 更新

- 网页：在「设置 → 本设备 → 版本与更新」中，「网页客户端」和「执行内核」两个标签页各自独立维护更新频道、开发环境与更新操作：
  - 更新网页客户端时，点击「下载更新」与「应用并刷新页面」，仅在内存中切换 `web-client/current`，无需重启执行内核，也不会因与执行内核版本字符串不同而受阻；
  - 更新执行内核时，点击「下载更新」与「重新启动以应用」，仅更新 `Tap Code Core`。
- 命令行（更新执行内核）：

```bash
tap-code update                    # 更新到当前频道的最新版本
tap-code update --channel preview  # 改为预览版频道并更新
tap-code channel                   # 查看当前频道
```

更新时正在运行的 CLI 由各自的保管程序持有，不会中断。新版本 30 秒内未通过健康检查时，自动回到原版本。

#### 8. 停机与恢复

网页无法启动已停止的执行内核。服务异常时通过 SSH 登录服务器，依次执行：

```bash
tap-code status           # 版本、监听地址、健康检查与服务状态
tap-code logs             # 跟随查看服务日志（Ctrl+C 退出）
tap-code doctor           # 检查监听地址、CLI 与部署设置
tap-code start            # 启动服务
tap-code rollback         # 新版本有问题时，回到上一个完整版本
tap-code rollback --web   # 网页客户端更新后无法打开时，只将网页客户端换回上一版
```

- 系统级实例（`--system`）的命令须以 root 执行：在命令前加 `sudo`，例如 `sudo tap-code status`、`sudo tap-code start`。普通账号直接执行时显示「tap-code 已安装为系统服务，请使用 sudo 执行此命令。」。
- 也可以直接查看 systemd 日志：普通用户 `journalctl --user -u tap-code`，系统级 `sudo journalctl -u tap-code`。
- 服务崩溃时由 systemd 自动重新启动。

<details>
<summary>展开查看：在网页端执行停止或卸载后的 SSH 结果核对命令</summary>

在网页「设置 → 执行内核」停止或卸载后：

- 页面显示「已提交停止请求，请通过 SSH 确认结果」（卸载为「已提交卸载请求，请通过 SSH 确认结果」）；执行内核已开始处理时显示「执行内核已开始处理停止请求，请通过 SSH 确认结果」；未收到回应时显示「停止请求已发送，但未收到响应，请通过 SSH 确认结果」。连接断开不代表操作已完成。
- 页面同时列出可复制的查询命令，请通过 SSH 执行以确认结果。系统级实例的命令以 `sudo` 开头：
  - 「查看操作结果」：`cat -- '<部署目录>/service-operations/<操作编号>/state'`，结果为 `completed` 表示已完成，`failed` 或 `cancelled` 表示未完成；
  - 「查看执行日志」：`journalctl --user -u tap-code-maint-<操作编号前 16 位>.service`（系统级为 `sudo journalctl -u …`）；
  - 「查看处理状态（仅在处理期间有效）」：`systemctl --user status tap-code-maint-<操作编号前 16 位>.service`（系统级为 `sudo systemctl status …`）。
- 停止后，页面另列重新启动的命令：`systemctl --user start tap-code.service`（系统级为 `sudo systemctl start tap-code.service`），也可以执行 `tap-code start`（系统级为 `sudo tap-code start`）。
- 卸载后 `tap-code` 命令已移除，`tap-code status` 无法使用。请用页面列出的命令确认结果，再按[重新安装后接回数据](#重新安装后接回数据)重新安装。

</details>

#### 9. 卸载

见[卸载](#卸载)一节。

#### 10. 从旧服务管理器迁移

<details>
<summary>展开查看：从早期独立服务管理器（Manager）迁移的步骤</summary>

旧版本在 `127.0.0.1:3199/manage/` 提供旧服务管理器（Manager）。新版本已移除旧服务管理器，改由执行内核直接提供网页，并在「设置 → 执行内核」管理更新、重启、停止与卸载。

迁移方法：用原来安装时的同一个系统用户，重新下载并运行新版 `install.sh`。非默认实例加 `--name`，系统级加 `--system`；原先使用预览版或正式版尚未发布时加 `--preview`。

- 仅安装旧服务管理器、没有执行内核时：安装脚本先安装并启动执行内核、显示首次访问凭据，成功后再移除旧服务管理器（显示「已移除旧服务管理器：…」）。执行内核未运行（例如使用 `--no-start`）时显示「执行内核未运行，暂时保留旧服务管理器。请执行 tap-code start，确认可访问后再次运行安装脚本。」
- 旧服务管理器已安装执行内核，或曾用 `--adopt-existing` 接管执行内核时：执行内核的版本、运行状态、会话、数据、访问凭据与代理设置保持不变，只移除旧服务管理器。已停止的执行内核不会被启动。
- 移除的内容只有旧服务管理器的服务单元、程序、维护凭据与运行记录（例如 `tap-code-manager.service`）。执行内核的数据、设置与命令保留。
- 旧服务管理器的访问凭据不能登录执行内核，请使用执行内核原有的访问凭据。
- 旧部署另设第二个网页地址（`TAP_CODE_APP_LISTEN`）时，安装脚本显示「旧入口：http://…。请先更新反向代理和设备书签。」与「确认迁移后请在终端执行：tap-code install --app-listen off」。
  - 执行该命令（或 `bash install.sh --preview --app-listen off`）时提示「确认已迁移代理和书签后，请输入实例名称「tap-code」关闭旧入口：」。输入不符或没有终端时显示「未关闭旧入口；请在控制终端重新确认。」并返回 2。
  - 执行内核运行中时，移除设置后重启并确认只剩主地址；无法确认时显示「无法确认仅保留主入口，已恢复旧入口设置。」并返回 1。
  - 执行内核未运行时只更新设置，显示「已更新设置；下次启动时只使用主入口。」。
- 早期以 Python 或 Nginx 托管网页的服务（例如 `tap-code-frontend`）不属于旧服务管理器，不会被删除。把反向代理改为直接指向执行内核并验证后，再自行停用。
- 旧版 `install.sh` 副本仍会寻找旧的发布包名称，新版本可能找不到。请重新下载新版 `install.sh`。

</details>

#### 系统级部署

由 root 安装为系统服务时，必须明确加 `--system`：

```bash
sudo bash install.sh --preview --system
```

- root 未加 `--system` 时显示「系统级安装需要明确指定 --system。建议以日常使用 CLI 的普通用户安装。」；普通用户加 `--system` 时显示「--system 需要 root 权限。」。
- 显示首次访问凭据前提示「此执行内核以 root 运行。持有访问凭据的设备可以操作本机的 root 终端。建议以日常使用 CLI 的用户安装。」
- 服务为 `/etc/systemd/system/tap-code.service`，命令为 `/usr/local/bin/tap-code`，路径见[相关文件路径](#相关文件路径)。
- 之后的 `tap-code` 命令与日志查看都须加 `sudo`。

### macOS

#### 1. 前置需求

- Apple 芯片的 Mac，macOS 12 或更新。
- Claude Code、Codex 等 CLI 已由当前用户安装并登录。

#### 2. 安装客户端

在 Mac 上运行 `install.sh` 只会提示「请从 https://github.com/tapaixx/Tap-Code/releases 下载 macOS 客户端安装包（.dmg），再从客户端的“本机执行内核”安装。」。

1. 从[发布页面](https://github.com/tapaixx/Tap-Code/releases)打开最新的「Tap Code」版本，下载 `Tap-Code-<版本>-macos-unsigned.dmg`。
2. 双击打开 DMG 映像，把「Tap Code」拖进「应用程序」文件夹。
3. 首次打开时系统提示无法验证。点击「完成」，打开「系统设置 → 隐私与安全性」，在「安全性」中点击「仍要打开」并输入登录密码。也可以在终端执行 `xattr -dr com.apple.quarantine "/Applications/Tap Code.app"` 后再打开。
4. 客户端使用临时签名，未经 Apple 公证。

#### 3. 选择本机执行内核或远程服务器

- **本机执行内核**：在登录页或「设置 → 执行内核 → 本机执行内核」选择频道并安装（正式版尚未发布时请选择预览版）。执行内核以当前用户的 LaunchAgent 运行，只监听 `127.0.0.1:3001`，无需管理员权限。安装完成后可直接连接。
- **远程服务器**：在登录页填写服务器的网址与访问凭据，或使用配对码登录。

#### 4. 本机执行内核的启停与更新

- 在「本机执行内核」面板中启动、停止、重启、检查并应用更新。执行内核未运行时面板仍可操作。
- Mac 睡眠时执行内核与 CLI 一起暂停。需要随时可用时，在「系统设置」中防止自动睡眠，或执行 `caffeinate -s`（接通电源时有效）。
- 其他设备连接该 Mac 的方式与 Linux 相同：SSH 隧道、HTTPS 反向代理或 Tailscale。

#### 5. 更新客户端与内置网页端

客户端直接向 GitHub Releases 检查与下载更新，不依赖执行内核在线：在登录页、离线重连提示卡、版本不兼容提示页或「设置 → 版本与更新」中均可打开客户端更新、切换频道并独立配置客户端开发环境。Mac 桌面客户端内置网页客户端资源：当桌面客户端打开并连接本机执行内核时，同端口同时提供网页端访问；退出桌面客户端后，网页端立即关闭，后台执行内核与 CLI 会话继续运行。手动更新时退出客户端，打开新的 `Tap-Code-<版本>-macos-unsigned.dmg` 并将「Tap Code」拖入「应用程序」替换旧版；从浏览器下载的新版本首次打开时，仍需按「2. 安装客户端」的第 3 步操作。服务器与设置保留。

#### 6. 卸载本机执行内核

在「本机执行内核」面板选择卸载，或使用 `uninstall.sh`（见[卸载](#卸载)）。客户端 App 本身请拖到废纸篓删除。

#### 7. 管理远程服务器

客户端可以对已直接连接的服务器检查更新、应用更新、回到上一版与重启。远程服务器的停止、启动与卸载请通过 SSH 在该服务器上执行。

### Windows

#### 1. 前置需求

- Windows 10（1803 或更新）或 Windows 11，64 位（x64）。
- 系统内置 PowerShell（Windows PowerShell 5.1 或 PowerShell 7）。不需要管理员权限，不需要安装 git、Node.js 或 Rust。
- 所需的 AI CLI 已由当前用户安装并登录。

#### 2. 安装执行内核

建议先下载并查看脚本，再执行（以当前普通用户运行，无需管理员权限）：

```powershell
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 -OutFile install.ps1
notepad install.ps1                  # 查看脚本内容
.\install.ps1 -Preview               # 预览版（正式版发布前使用）
```

也可以在 PowerShell 中直接运行：

```powershell
$env:TAP_CODE_CHANNEL = 'preview'
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
```

正式版发布后，可省略 `-Preview` 或 `$env:TAP_CODE_CHANNEL`：

```powershell
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/install.ps1 | iex
```

安装脚本会：

1. 验证全部参数与架构（仅支持 Windows x64），按频道解析执行内核版本（正式版经 `releases/latest` 跳转取 `core-<版本>`，预览版经 Releases API 取带有 Windows x64 附件的最新一版，或通过 `-Version` 直接指定），从 GitHub Releases 通过 HTTPS 下载 `tap-code-kernel-<版本>-windows-x64.zip`（过渡版本及更早的版本为 `tap-code-core-<版本>-windows-x64.zip`，只知道版本号时先尝试前者）与 `.sha256` 并核对校验码；校验不符时删除临时文件并中止，本机不做任何更改。
2. 解压至 `%LOCALAPPDATA%\tap-code\releases\<版本>\`，更新 `current` 目录联结与 `current.txt` 指针，并在 `%APPDATA%\tap-code\server.env` 写入默认监听地址 `TAP_CODE_LISTEN=127.0.0.1:3001`（不修改系统级 `PATH` 或防火墙规则）。
3. 将 `%LOCALAPPDATA%\tap-code\bin` 加入当前用户 `PATH`（传入 `-NoPath` 可跳过），并注册当前用户登录计划任务 `Tap-Code-tap-code`（有限权限，登录后自动启动，无需管理员权限）。
4. 启动执行内核并完成健康检查；首次安装时在控制台一次性显示「首次访问凭据」（不写入日志或文件）。

#### 3. 更新、启停与卸载

- **执行内核更新与回退**：在「设置 → 本设备 → 版本与更新 → 执行内核」中检查并下载更新后，选择「重新启动以应用」，也可在此回到上一版或重启执行内核。执行内核更新期间，受保管程序与正在运行的 CLI 保持运行，新版本未通过健康检查时自动切回原版本并在日志中记录原因。Windows 执行内核包不含网页端资源，网页端由已打开的 Windows 桌面客户端按需提供。
- **命令行更新与管理**：安装完成后在终端执行 `tap-code update`、`tap-code update --channel preview`、`tap-code channel`、`tap-code rollback`、`tap-code status`、`tap-code start`、`tap-code stop`、`tap-code restart`、`tap-code logs`、`tap-code token create --label '恢复登录'`。
- **卸载（默认保留数据）**：见[卸载](#卸载)一节。

#### 4. Windows 桌面客户端

从[发布页面](https://github.com/tapaixx/Tap-Code/releases)打开最新的「Tap Code」版本，下载 `Tap-Code-<版本>-windows-x64-setup.exe` 并运行。

- 安装包仅为当前用户安装，不请求管理员权限，默认位置为 `%LOCALAPPDATA%\Programs\Tap-Code`，并在「开始」菜单与桌面（默认勾选）创建「Tap Code」快捷方式。
- 安装包尚未代码签名，首次运行如遇 Windows SmartScreen 提示，请选择「更多信息 → 仍要运行」。
- 之后客户端直接向 GitHub Releases 检查新版本，不依赖已连接的执行内核：在登录页、离线提示卡或「设置 → 版本与更新」点击「更新」，客户端下载安装包，核对校验码与发布签名后，点击「重新启动以完成更新」即可完成更新；安装失败时自动恢复原版本。Windows 桌面客户端内置网页端资源，客户端运行并连接本机执行内核期间开放同端口网页访问，关闭客户端后网页访问随之停止。
- 卸载：在「设置 → 应用 → 安装的应用」（Windows 10 为「应用和功能」）中卸载 Tap Code，已保存的服务器与设置保留。
- 同一版本另附便携版 `Tap-Code-<版本>-windows-x64-unsigned.zip`，解压后直接运行，不能在客户端内自动更新。

桌面客户端也可以安装与管理本机执行内核：在登录页点击「本机执行内核」，或打开「设置 → Tap Code Core → 此电脑」，即可下载并安装、启动、停止、更新、卸载（默认保留数据）与设置监听地址。客户端以当前用户运行随附的 `install.ps1`（带 `-NoCredential`），同样从 GitHub Releases 下载并核对 `.sha256`，无需管理员权限；安装完成后由客户端创建自己的登录凭据并自动连接，不显示首次访问凭据。

### iPhone

**无需签名的使用方式（推荐首次体验）：** 若已有手机可访问的 Tap Code HTTPS 地址，先按[手机网页接入步骤](#场景三用手机访问已有执行内核)登录；如需 iOS Web Push，须从主屏幕网页 App 主动授权通知。以下步骤适用于需要安装原生客户端的用户。

1. 支持两种安装与更新方式：
   - **通过 SideStore／AltStore 订阅源安装（推荐）**：在签名工具中添加公开仓库的订阅源地址，之后有新版本可直接点击更新并自动重新签名。
     - 正式版订阅源：`https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source.json`（尚未发布正式版前暂不生成）
     - 预览版订阅源：`https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source-preview.json`
   - **手动下载安装包**：从[发布页面](https://github.com/tapaixx/Tap-Code/releases)打开最新的「Tap Code」版本，下载 `Tap-Code-<版本>-ios-unsigned.ipa`。该文件未签名，需要使用 Apple 开发者账号或自有签名证书与描述文件，通过 Xcode 或其他重新签名工具签名后安装到设备。
2. 在登录页填写**手机可以访问**的 HTTPS 网址（例如反向代理或 Tailscale 的网址）与访问凭据，或用其他已登录设备生成的配对码登录。
3. 「设置 → 本设备 → 版本与更新 → 执行内核」可对每台直接连接的服务器检查执行内核更新、应用更新、回到上一版与重启。
4. iPhone 不能启动、停止、安装或卸载执行内核；这些操作请在服务器上通过 SSH 执行，或在 Mac 或 Windows 客户端操作本机执行内核。
5. 更新 iPhone 客户端：客户端直接向 GitHub Releases 检查更新，可在 SideStore／AltStore 订阅源中直接点击更新，或在登录页与「设置 → 版本与更新」点击「下载」获取新安装包后重新签名覆盖安装。删除 App 不影响服务器上的执行内核。
   - **关于签名工具改写包名与数据保留**：SideStore 与 AltStore 重新签名时，会将应用原始包名 `com.tap-code.ios` 改写为 `com.tap-code.ios.<你的 Team ID>`。使用同一 Apple ID 的 SideStore 或 AltStore 覆盖更新时，已保存的服务器与设置均保留；如果此前是通过 Xcode、其他签名工具或不同 Apple ID 安装，新装的应用会与原有应用在主屏幕并存，已保存的服务器与设置不会自动带入新应用，需在新应用中重新登录或扫码配对后再删除旧应用。

### Android

已有可访问的 HTTPS 地址时，也可直接在手机浏览器登录。需要使用原生客户端时，按以下步骤安装 APK。

1. 从[发布页面](https://github.com/tapaixx/Tap-Code/releases)打开最新的「Tap Code」版本，下载 `Tap-Code-<版本>-android-arm64.apk`（仅支持 64 位 ARM 架构、Android 9 或更新系统，不上架应用商店；已使用固定发布密钥签名，可直接安装）。首次通过浏览器安装时，须按系统提示允许该浏览器安装未知应用。
2. 在登录页填写**手机可以访问**的 HTTPS 网址（例如反向代理或 Tailscale 的网址）与访问凭据，或使用其他已登录设备生成的配对码登录。Android 版目前不提供应用不在前台时的系统通知。
3. 「设置 → 本设备 → 版本与更新 → 执行内核」可对每台直接连接的服务器检查执行内核更新、应用更新、回到上一版与重启。
4. Android 不能启动、停止、安装或卸载执行内核；这些操作请在服务器上通过 SSH 执行，或在 Mac 或 Windows 客户端操作本机执行内核。
5. 更新 Android 客户端：客户端直接向 GitHub Releases 检查更新，在登录页或「设置 → 版本与更新」有新版本时点击「更新」，下载并核对完成后由系统提示确认安装（首次更新时须按提示允许 Tap Code 安装未知应用；按钮显示为「下载」的较早版本，由浏览器下载新安装包后直接覆盖安装），已保存的服务器与设置均保留。不可直接安装比当前更旧的版本；降级须先卸载现有应用，本地数据会清除。删除 App 不影响服务器上的执行内核。

### 卸载

卸载默认**保留数据**：数据库、会话与回放记录、访问凭据与设备凭据、自建插件与主题。项目源代码、CLI 自己的设置与登录不在卸载范围内。

卸载会：

- 停止该实例，断开所有设备，结束该实例的所有会话（包括受保管的 CLI 与附属终端）；
- 移除该实例的服务单元、程序版本、指向它的命令，以及部署设置（例如 `server.env`、更新频道）；
- 一并移除同一实例的旧服务管理器（如有）。

同一台机器上的其他实例不受影响。请在 SSH 或本机独立终端中执行；在要卸载的 Tap Code 会话中执行时显示「请在要卸载的服务之外执行卸载。」并返回 1（仅 Linux 实际卸载时检查）。卸载脚本需要 `python3`。

#### Linux

与安装一样，可以先下载并查看卸载脚本：

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh
less uninstall.sh                    # 查看脚本内容
bash uninstall.sh --dry-run          # 只列出计划，不做任何更改
```

也可以不保存文件，直接执行：

```bash
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | bash -s -- --dry-run
```

计划示例（普通用户的默认实例，保留数据）：

```text
实例：tap-code（当前用户）
将结束的会话：2 个；所有设备将断开连接。
即将移除：
  /home/alice/.local/share/tap-code/current
  /home/alice/.local/bin/tap-code
  /home/alice/.local/share/tap-code/releases
  /home/alice/.local/share/tap-code/pending
  /home/alice/.config/tap-code/server.env
  /home/alice/.local/share/tap-code/data/update-channel
  /home/alice/.config/systemd/user/tap-code.service
将保留：/home/alice/.local/share/tap-code/data
数据定位记录：/home/alice/.local/state/tap-code-retained/data.json
将保留：/home/alice/.local/share/tap-code/service-operations（用于通过 SSH 查看停止或卸载的结果）。
将保留：项目源代码、其他实例及客户端。
```

- 「将结束的会话」是此实例运行中的会话数量。执行内核已停止或无法读取时写「无法确认会话数量；将结束此实例的会话并断开所有设备。」；仅安装旧服务管理器时写「没有待停止的执行内核服务。」。
- 「即将移除」逐项列出完整路径：当前版本、命令、程序版本、已下载的版本（存在时）、部署设置、数据目录中的更新频道设置与服务单元，同一实例的旧服务管理器文件也列在其中。
- 命令不指向本实例时，在「实例：」一行之前显示「将保留：不指向本实例的命令 …」。
- 曾从网页停止或卸载过时，保留维护记录 `service-operations`，用于通过 SSH 查看结果；`--purge` 时一并删除。维护工作中断时可能留下暂存文件（`state.new`、`.failed-…`），计划在「即将移除」中列出，卸载时清除。
- 系统级卸载另外保留 `/usr/local/lib/tap-code` 目录本身（「保留外部维护工作及操作记录」），其中的程序版本与当前版本链接仍会移除。
- 同时存在旧服务管理器与早期的网页托管服务（`tap-code-frontend`）时，计划显示「将保留旧网页代理：…。确认代理已切换后请另行处理。」，卸载不处理它。
- 没有该实例时显示「未发现此实例，无需卸载。」并结束。

一般卸载（保留数据）：

```bash
bash uninstall.sh
```

脚本列出计划后，从终端读取确认：显示「请输入「tap-code」以确认：」，输入实例名称后开始卸载，完成时显示「卸载已完成。」。输入不符时显示「确认不符，未更改本机。」并返回 2。通过管道传入脚本不代表同意删除；确认始终从终端（`/dev/tty`）读取。

连同数据一起删除（不可恢复）：

```bash
bash uninstall.sh --purge
```

确认提示为「请输入「删除数据 tap-code」以确认：」（实例名称按实际填写）。`--purge` 另外删除本实例专用的执行内核数据目录（包括密钥）、数据定位记录、`service-operations`、已空的实例目录与部署锁文件；项目、其他实例与客户端 App 不受影响。

- 执行内核与保管程序都停止后，卸载脚本先把数据库尚未写回的记录（`tap-code.sqlite3-wal`）写回主数据库，再核对数据目录与项目不重叠，然后删除。先一般卸载、之后再 `--purge` 也一样。
- 仍有其他程序打开数据库、无法写回时显示「数据库仍有待保存的记录，未能写回主数据库（…）；未删除数据。」并返回 1；服务恢复原状，不另外留下数据定位记录。关闭占用数据库的程序后重新执行。

没有控制终端时只显示「没有控制终端，未更改本机。自动化须同时指定 --name、--yes 和 --confirm-name。」并返回 2。自动化环境必须同时给出 `--name`、`--yes` 与完全相同的 `--confirm-name`，否则显示「实例名称或非交互确认参数有误。」：

```bash
bash uninstall.sh --name tap-code --yes --confirm-name tap-code            # 保留数据
bash uninstall.sh --name tap-code --yes --confirm-name tap-code --purge    # 删除数据
```

系统级实例加 `--system` 并以 root 执行（root 未加 `--system`、普通用户加 `--system` 时显示「系统级操作需要 root 并明确指定 --system；普通用户不能指定 --system。」并返回 2）：

```bash
sudo bash uninstall.sh --system --dry-run
sudo bash uninstall.sh --system
curl -fsSL https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh | sudo bash -s -- --system --dry-run
```

服务器上已有命令时，也可以离线执行同一套卸载。`tap-code` 由 root 执行时自动作为系统级处理；`--name` 必须写在 `uninstall` 之前，使用 `--yes` 时必须明确给出 `--name`：

```bash
tap-code uninstall --dry-run
tap-code uninstall
tap-code --name tap-test uninstall --yes --confirm-name tap-test
sudo tap-code uninstall --dry-run   # 系统级
```

网页「设置 → 执行内核」也可以卸载提供该网页的 Linux 执行内核（保留数据，需要输入实例名称确认）；网页不提供删除数据。卸载结果的确认方式见[停机与恢复](#8-停机与恢复)；Mac 客户端提供的网页、iPhone 与 Android 不提供停止和卸载。

#### macOS

在客户端的「本机执行内核」面板选择卸载，或在终端运行 `uninstall.sh`（不使用 sudo，不接受 `--system`）：

```bash
curl -fsSLO https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.sh
less uninstall.sh
bash uninstall.sh --dry-run
bash uninstall.sh
```

- 卸载只处理当前用户已识别的本机 LaunchAgent 执行内核，不删除客户端 App、钥匙串与其他 App。
- 加 `--system` 时显示「Mac 本机部署不支持 --system。」；使用 sudo 时显示「Mac 本机部署须由登录用户卸载。」，都返回 2。
- 在 Mac 上卸载（包括客户端「本机执行内核」面板）需要 python3（随 Xcode Command Line Tools 安装）。未安装时面板显示缺少 python3 的原因，请先执行 `xcode-select --install`，再重新卸载。
- 仍由旧版托管应用（旧 Tap-Code.app）管理的部署，请先在客户端迁移到 LaunchAgent，或执行 `tap-code migrate-launch-agent`。

#### Windows

在 PowerShell 中先下载并查看 `uninstall.ps1`，再按需演练或执行（默认保留 `%LOCALAPPDATA%\<实例>\data\`，无需管理员权限）：

```powershell
irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 -OutFile uninstall.ps1
.\uninstall.ps1 -DryRun                                           # 只列计划，不更改本机
.\uninstall.ps1                                                   # 交互确认后卸载，保留数据
.\uninstall.ps1 -Name tap-code -Yes -ConfirmName tap-code         # 非交互卸载，保留数据
.\uninstall.ps1 -Name tap-code -Purge -Yes -ConfirmName tap-code  # 卸载并清除数据
```

也可以直接执行 `irm https://raw.githubusercontent.com/tapaixx/Tap-Code/main/uninstall.ps1 | iex` 或 `tap-code uninstall` 进行交互卸载。卸载只移除经 `.tap-code-managed` 核对的当前用户实例目录、计划任务与用户 `PATH` 条目；如遇被占用的可执行文件，自动移入延迟清理目录。

#### iPhone

iPhone 只能删除 App 本身，不能卸载服务器上的执行内核。

#### Android

Android 只能删除 App 本身，不能卸载服务器上的执行内核。

#### 重新安装后接回数据

保留数据卸载后，用同一用户、同一实例名称（和同样的 `--system`）重新运行 `install.sh`。执行内核接回原来的数据，原有访问凭据可以继续登录，不会显示新的首次凭据。

部署设置已随卸载移除：原先使用 `--listen`、`--origin` 或 `--preview` 的，重新安装时请再次给出。

#### 仅安装旧服务管理器、已停机的情况

- 仅安装旧服务管理器时，`uninstall.sh` 同样会移除它。
- 执行内核已停止时也可以卸载。
- 找不到该实例时显示「未发现此实例，无需卸载。」，不做任何更改并返回 0。
- 卸载中途失败（例如无法确认服务已停止或保管程序已退出）时返回 1，保留数据与定位记录，显示「卸载未完成；已恢复原服务的启用和运行状态。」；无法自动恢复时显示「卸载未完成；未能自动恢复服务，请通过 SSH 检查：…」。可以重新执行。

---

## 命令参考

命令示例使用默认实例名称 `tap-code`。非默认实例在命令前加 `--name NAME`（例如 `tap-code --name tap-test status`），或使用以实例命名的命令（例如 `tap-test status`）。实例名称以小写字母开头，只含小写字母、数字与 `-`。系统级实例的命令都须以 root 执行（加 `sudo`）。

### install.sh

```text
用法：install.sh [--name NAME] [--preview | --dev] [--version VER] [--system] [--listen ADDR]
                  [--origin URL]… [--no-start] [--help]
```

| 选项 | 默认值 | 可否重复 | 权限 | 说明 |
|---|---|---|---|---|
| `--name NAME` | `tap-code` | 否（「--name 只能指定一次。」） | — | 实例名称：小写字母开头，只含小写字母、数字与 `-`，最长 64 个字符（否则「实例名称格式有误。」）；不能以 `-manager`、`-retained`、`-frontend` 结尾（「实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。」）；服务、命令与目录都以它命名 |
| `--preview` | 正式版 | 可以（无影响） | — | 安装预览版；之后的更新也从预览版频道获取。正式版发布前必须给出；不能与 `--dev` 同时指定 |
| `--dev` | 正式版 | 可以（无影响） | — | 安装私有仓库开发版，并开启实例的开发环境；须通过 `TAP_CODE_REPO` 指定私有仓库，并通过 `TAP_CODE_GITHUB_TOKEN` 或已登录的 `gh` 提供访问权限；不能与 `--preview` 同时指定 |
| `--version VER` | 最新版本 | 否（「--version 只能指定一次。」） | — | 安装指定版本的执行内核（例如 `0.1`、`pre-0.1.3` 或 `dev-0.1.3`），不查询发布列表；格式不符时显示「版本号格式有误。请使用例如 0.1、pre-0.1.3 或 dev-0.1.3。」并返回 2。指定 `pre-*` 版本时自动设为预览版频道，指定 `dev-*` 版本时自动设为开发版频道 |
| `--system` | 普通用户的 systemd 用户服务 | 可以（无影响） | 需要 root | 安装为系统服务。root 未给出时「系统级安装需要明确指定 --system。建议以日常使用 CLI 的普通用户安装。」，普通用户给出时「--system 需要 root 权限。」 |
| `--listen ADDR` | `127.0.0.1:3001` | 否（「只能指定一个监听地址；旧版 --listen 曾指向服务管理器。」） | — | 监听地址：`IP:PORT`（IPv6 加方括号，例如 `[::1]:3001`），或 `docker:NETWORK[:PORT]`（该 Docker 网络的网关地址，端口默认 3001）。不接受主机名、`0.0.0.0`、`[::]`（「监听地址须为明确的 IP:PORT 或 docker:NETWORK[:PORT]，不能监听所有接口。」） |
| `--origin URL` | 无 | 可以，重复的值只写一次 | — | 允许的网页来源：`http://` 或 `https://` 加主机与可选端口，不能含路径或通配符（「--origin 需要明确的 HTTP 或 HTTPS 来源（不能包含路径或通配符）。」）。经反向代理或 Tailscale 访问时填写 |
| `--no-start` | 安装后启动 | 可以（无影响） | — | 只安装，不启动 |
| `--help`、`-h` | — | — | — | 显示用法，不做任何更改 |

- 只在新安装时写入 `--listen`、`--origin` 与频道。已有执行内核时再次运行不改版本、设置与运行状态，并提示未应用的参数（见[安装流程](#2-下载并查看脚本然后执行)）。
- 未加 `--preview` 且未指定 `--version` 时，从 `releases/latest` 跳转获取正式版标签，不消耗 GitHub API 配额；正式版尚未发布时显示「尚未发布正式版。如需安装预览版，请加 --preview。」并返回 1。
- 预览版从 GitHub Releases 列表挑选带有本平台附件的最新一版；匿名查询配额用完时显示「GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。」并返回 1（可登录 `gh` 或使用 `--version` 指定版本）；其他查询失败重试 3 次后显示「未能找到可安装的版本。」并返回 1。
- 带值的选项缺少值时显示「… 需要参数。」；不认识的选项显示「不支持的参数：…」。以上参数错误都返回 2。
- 示例：

```bash
bash install.sh --preview
bash install.sh --version pre-0.1.3
bash install.sh --preview --name tap-test --listen 127.0.0.1:3011
bash install.sh --preview --origin https://tap.example.com --origin https://tap.example.ts.net
bash install.sh --preview --listen docker:proxy_net
sudo bash install.sh --preview --system
```

兼容旧版本的参数：

| 参数 | 实际处理 |
|---|---|
| `--adopt-existing`、`--with-core` | 接受但不起作用，不再需要提供 |
| `--core-listen ADDR` | 视为 `--listen ADDR`；与 `--listen` 同时给出时显示「只能指定一个监听地址；旧版 --listen 曾指向服务管理器。」 |
| `--app-listen off` | 只接受 `off`：移除旧部署的第二个网页地址，须在终端输入实例名称确认。给出其他值时显示「不支持新增第二个入口，请改用 --listen。」 |
| `--no-app` | 接受但不起作用 |
| `--workspace-url`、`--allow-all-origins` | 报错并返回 2：「… 已停用；请用 --origin 明确指定反向代理来源。」 |

环境变量 `TAP_CODE_REPO` 指定下载发布包的 GitHub 仓库（`所有者/仓库`），默认 `tapaixx/Tap-Code`；格式不符时显示「TAP_CODE_REPO 格式有误。」并返回 2。安装私有仓库（`--dev` 或自定义 `TAP_CODE_REPO`）时可通过环境变量 `TAP_CODE_GITHUB_TOKEN` 提供读取权限，公开仓库正式版与预览版不会发送该令牌。

### uninstall.sh

```text
用法：uninstall.sh [--name NAME] [--system] [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]
```

以下示例假定已下载 `uninstall.sh`（见[卸载](#linux-1)）。

| 选项 | 默认值 | 可否重复 | 权限 | 说明 |
|---|---|---|---|---|
| `--name NAME` | `tap-code` | 否 | — | 要卸载的实例 |
| `--system` | 当前用户的实例 | 可以（无影响） | 需要 root；仅 Linux | 卸载系统级实例。root 必须给出，普通用户与 Mac 不能给出 |
| `--dry-run` | 执行卸载 | 可以（无影响） | — | 只列计划，不停止服务、不做任何更改 |
| `--purge` | 保留数据 | 可以（无影响） | — | 同时删除本实例的执行内核数据目录、数据定位记录与 `service-operations`，不可恢复 |
| `--yes` | 交互确认 | 可以（无影响） | — | 非交互同意；必须同时给出 `--name` 与相同的 `--confirm-name` |
| `--confirm-name NAME` | — | 以最后一个为准 | — | 非交互确认的实例名称，必须与 `--name` 完全一致 |
| `--help` | — | — | — | 显示用法，不读取部署（不接受 `-h`） |

- 交互确认从终端（`/dev/tty`）读取：一般卸载输入实例名称，`--purge` 输入 `删除数据 NAME`；不符时「确认不符，未更改本机。」。
- 参数无法解析时显示「卸载参数有误，请执行 --help 查看用法。」；实例名称格式有误或非交互参数不完整时显示「实例名称或非交互确认参数有误。」。都返回 2。
- 以 `-manager`、`-retained`、`-frontend` 结尾的名称：不存在时显示「未发现此实例，无需卸载。」；已存在的执行内核实例照常卸载；名称属于旧服务管理器或其他用途时显示「名称 NAME 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。」并返回 2。
- 预先给出的同意不会跳过列出计划与安全检查。
- 示例：

```bash
bash uninstall.sh --dry-run
bash uninstall.sh --name tap-test
bash uninstall.sh --name tap-test --yes --confirm-name tap-test
sudo bash uninstall.sh --system --purge
```

### tap-code

```text
tap-code [--name NAME] <命令> [选项]
```

普通用户的命令在 `~/.local/bin/tap-code`，系统级在 `/usr/local/bin/tap-code`。`--name NAME` 必须写在命令之前，规则与 `install.sh` 相同。由 root 执行时管理系统级实例，由普通用户执行时管理该用户的实例；系统级实例由普通账号执行时显示「tap-code 已安装为系统服务，请使用 sudo 执行此命令。」。`tap-code --help` 显示用法并返回 0；不带命令或参数有误时显示同一份用法并返回 2。

实例名称以 `-manager`、`-retained`、`-frontend` 结尾时，新安装一律拒绝；已安装的执行内核实例仍可操作。没有该名称的服务单元时，`install` 显示「实例名称格式有误：…」；服务单元存在但不属于执行内核（例如属于旧服务管理器）时，所有命令（包括 `install`）与 `uninstall.sh` 都显示「名称 NAME 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。」并返回 2。

#### 安装：install

```text
tap-code install [--listen IP:PORT|docker:NETWORK[:PORT]] [--origin URL]…
                 [--channel stable|preview|dev] [--web-bundle DIR]
                 [--no-start] [--no-build] [--app-listen off]
```

在解开的发布包中执行时安装该版本；在源代码仓库中执行时先在本机构建。一般用户请使用 `install.sh`。

| 选项 | 默认值 | 可否重复 | 说明 |
|---|---|---|---|
| `--listen ADDR` | `127.0.0.1:3001` | 否 | `IP:PORT` 或 `docker:NETWORK[:PORT]`；只在新安装时写入 |
| `--origin URL` | 无 | 可以，重复的值只写一次 | 与 `install.sh` 相同；只在新安装时写入 |
| `--channel stable\|preview\|dev` | 与安装的版本相同 | 可以，以最后一个为准 | 之后从哪个频道更新；只在新安装时写入，已安装时用 `tap-code channel` |
| `--web-bundle DIR` | 无 | 否 | Linux 专用：同时将解开的网页客户端包安装至实例的 `web-client/` 目录（`install.sh` 在执行内核包不带网页客户端时自动传入）。新安装时先按要安装的执行内核检查，不兼容时不更改本机；执行内核包自带网页客户端时可省略 |
| `--no-start` | 安装后启动 | 可以（无影响） | 只安装，不启动 |
| `--no-build` | 构建 | 可以（无影响） | 仅源代码安装：使用已构建的结果 |

- 已有部署保持原状：修改监听地址或来源请编辑 `server.env` 后 `tap-code restart`，切换频道用 `tap-code channel`。`server.env` 中的 `TAP_CODE_LISTEN` 只接受 `IP:PORT`；使用 Docker 网络时填写该网络的网关 IP（`docker:NETWORK` 只在新安装时由 `--listen` 换算）。
- 兼容参数：`--app-listen off`（同 `install.sh`，其他值「不支持新增第二个入口，请改用 --listen。」）；`--no-app` 不起作用；`--app APP` 仅供 macOS 旧托管应用使用，新部署给出时显示「新的 Mac 部署使用 LaunchAgent。」。
- 系统服务需要以 root 执行；`--system` 只由 `install.sh` 处理。

#### 更新：update、apply、channel、rollback

| 命令 | 说明 |
|---|---|
| `tap-code update [--channel stable\|preview]` | 下载频道上的最新版本并切换（比当前版本新才下载）；执行内核未改动时只替换网页，不重启。已是最新时显示「已是最新版本（…）」 |
| `tap-code update --local-build` | 仅源代码安装：在本机构建最新提交并切换；Linux 上随后换上同一次构建的网页客户端 |
| `tap-code apply DIR [--web WEBDIR]` | 切换到已下载的版本目录；带 `--web` 时随后换上已下载的网页客户端（「设置 → 执行内核」使用） |
| `tap-code apply --web WEBDIR` | 只换上已下载的网页客户端，不重启执行内核 |
| `tap-code channel` | 显示当前更新频道 |
| `tap-code channel stable\|preview` | 更改更新频道，显示「已切换到 … 频道。请执行：tap-code update」 |
| `tap-code rollback` | 回到上一个完整版本；没有上一版时显示「没有可回退的上一版本。」。执行内核相同时不重启。Linux 上现有的网页客户端与该版本不兼容时，一并换回兼容的一份 |
| `tap-code rollback --web` | Linux 专用：只将网页客户端换回上一版（`web-client/` 中上次更新前的版本），不重启执行内核；再执行一次即换回。没有上一版时显示「没有可回退的上一版网页客户端。」，与当前执行内核不兼容时不切换 |

兼容参数 `--web`、`h5`、`--full`、`--no-pull` 仍被接受，但不影响更新方式。

#### 服务与诊断

| 命令 | 需要已安装 | 说明 |
|---|---|---|
| `tap-code status` | 是 | 版本、发布版本、服务与监听地址、数据与设置位置、健康检查与服务状态 |
| `tap-code doctor` | 是 | 检查部署：监听地址是否对外、CLI 是否可用等；最后显示「未发现问题」或「发现 N 个问题」 |
| `tap-code logs` | 是 | 跟随查看服务日志；普通用户对应 `journalctl --user -u tap-code`，系统级对应 `sudo journalctl -u tap-code` |
| `tap-code start` | 是 | 启动服务，并设为开机（普通用户为登录或启用 linger 后）自动启动；接回受保管的会话 |
| `tap-code stop` | 是 | 停止服务；不改变开机自动启动的设置，受保管的会话保留 |
| `tap-code restart` | 是 | 重启服务；正在运行的 CLI 继续运行，执行内核启动后接回 |
| `tap-code run` | 是 | 以当前版本运行执行内核，输出写入数据目录的 `logs/server.log`；供 macOS LaunchAgent 启动服务使用，服务运行时请勿手动执行 |

#### 登录凭据：token

| 命令 | 说明 |
|---|---|
| `tap-code token create [--label NAME]` | 创建访问凭据，标签默认「个人设备」；以 JSON 输出，值只在创建时显示一次 |
| `tap-code token list` | 列出访问凭据（不显示值） |
| `tap-code token revoke ID` | 撤销访问凭据 |

系统级实例的以上命令都须加 `sudo`。

#### 卸载：uninstall

```text
tap-code [--name NAME] uninstall [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]
```

与 `uninstall.sh` 使用同一套计划、确认与安全检查，选项含义相同。`tap-code uninstall --help` 显示「用法：tap-code uninstall [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]」与「默认保留数据。非交互操作须在 uninstall 前明确指定实例名，并提供一致的确认名称。」。不同之处：

- 由 root 执行时自动作为系统级处理，不必给出 `--system`；普通用户给出 `--system` 时显示「--system 需要 Linux 系统级部署。」。
- `--name` 必须写在 `uninstall` 之前，写在之后时显示「请将 --name 放在 uninstall 前。」。
- 使用 `--yes` 时必须明确给出 `--name`，否则显示「非交互卸载需要明确指定 --name。」。
- 网页「设置 → 执行内核」的卸载使用同一套流程，不提供 `--purge`。

#### macOS 旧部署专用

以下命令仅用于从旧版托管应用（旧 Tap-Code.app）迁移，不是一般安装方法：

| 命令 | 说明 |
|---|---|
| `tap-code migrate-launch-agent` | 把旧托管应用管理的执行内核迁移到 LaunchAgent，保留版本、设置、数据与运行状态 |
| `tap-code retire-app [APP]` | 迁移后退出并移除该部署的旧托管应用 |
| `tap-code app-service APP` | 旧托管应用内部使用 |

### Windows PowerShell 脚本（install.ps1、uninstall.ps1、tap-code）

#### install.ps1

```text
用法：install.ps1 [-Name NAME] [-Preview | -Dev] [-Version VER] [-Listen IP:PORT] [-Origin URL]...
                  [-NoStart] [-NoPath] [-NoCredential] [-Help]
```

| 选项 | 默认值 | 可否重复 | 说明 |
|---|---|---|---|
| `-Name NAME` | `tap-code` | 否 | 实例名称（小写字母开头，仅含小写字母、数字与 `-`，不能以 `-manager`、`-retained`、`-frontend` 结尾） |
| `-Preview` | 正式版 | 否 | 安装 `preview` 频道（正式版发布前须指定；不可与 `-Dev` 同时指定） |
| `-Dev` | 正式版 | 否 | 安装私有仓库 `dev` 开发版并启用实例开发环境（须通过 `TAP_CODE_REPO` 指定私有仓库，并通过 `TAP_CODE_GITHUB_TOKEN` 或登录 `gh` 提供访问权限；不可与 `-Preview` 同时指定） |
| `-Version VER` | 最新版本 | 否 | 安装指定版本的执行内核（例如 `0.1`、`pre-0.1.3` 或 `dev-0.1.3`），不查询发布列表；格式不符时返回 2；指定 `pre-*` 时自动设为预览版频道，指定 `dev-*` 时自动设为开发版频道 |
| `-Listen IP:PORT` | `127.0.0.1:3001` | 否 | 监听地址（IPv6 须加方括号，禁止 `0.0.0.0`、`[::]` 与主机名） |
| `-Origin URL` | 无 | 可以（字符串数组） | 反向代理来源（仅接受 `http://` 或 `https://`，不可含路径或通配符） |
| `-NoStart` | 安装后启动 | 否 | 仅安装与配置，不立即启动执行内核 |
| `-NoPath` | 加入当前用户 PATH | 否 | 不修改当前用户 `HKCU\Environment\Path` |
| `-NoCredential` | 首次安装时显示首次访问凭据 | 否 | 不创建首次访问凭据（Windows 桌面客户端安装本机执行内核时使用，客户端另行创建自己的登录凭据） |
| `-Help` | — | — | 显示用法并返回 0 |

通过 `irm ... | iex` 运行时，可使用环境变量 `TAP_CODE_CHANNEL=preview|dev`、`TAP_CODE_VERSION`、`TAP_CODE_NAME`、`TAP_CODE_LISTEN`、`TAP_CODE_ORIGIN`（逗号分隔）、`TAP_CODE_REPO`（默认 `tapaixx/Tap-Code`）、`TAP_CODE_GITHUB_TOKEN`（仅对私有仓库或 `dev` 频道生效）；显式参数优先。匿名查询配额用完时显示「GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。」并返回 1；匿名查询返回 401／404 且仓库本身也无法访问时显示「无法访问 <仓库>：私有仓库需要登录。请在终端执行 gh auth login 后重试。」并返回 1；其他查询失败重试 3 次后显示「未能找到可安装的版本。」并返回 1。

#### uninstall.ps1

```text
用法：uninstall.ps1 [-Name NAME] [-Purge] [-DryRun] [-Yes -ConfirmName NAME] [-Help]
```

| 选项 | 默认值 | 说明 |
|---|---|---|
| `-Name NAME` | `tap-code` | 要卸载的实例名称 |
| `-Purge` | 保留数据 | 一并删除 `%LOCALAPPDATA%\<实例>\data\` |
| `-DryRun` | 执行卸载 | 仅列出将移除与保留的路径、计划任务与 PATH 条目，不更改本机 |
| `-Yes` | 交互确认 | 跳过交互确认；必须同时显式指定 `-Name NAME` 与 `-ConfirmName NAME` |
| `-ConfirmName NAME` | — | 与 `-Yes` 配合核对实例名称 |
| `-Help` | — | 显示用法并返回 0 |

#### tap-code（Windows 实例命令）

位于 `%LOCALAPPDATA%\<实例>\bin\<实例>.cmd`（转发至当前版本的 `tap-code.ps1`；支持前置选项 `--name NAME`、`--log PATH`、`--delay SEC`）：

| 命令 | 说明 |
|---|---|
| `tap-code status` | 显示运行状态、版本、监听地址、目录与登录启动任务状态 |
| `tap-code start` | 启动执行内核并通过健康检查 |
| `tap-code stop` | 仅核对记录的 PID 与本实例可执行文件路径后停止后端，不中止保管程序与 CLI 子进程 |
| `tap-code restart` | 安全停止并经登录计划任务（或直接方式）重新启动执行内核 |
| `tap-code update [--channel stable\|preview]` | 下载并应用频道最新版本；执行内核未改动时不重启，新版本未通过健康检查时自动回退 |
| `tap-code apply DIR [--web WEBDIR]` | 应用已下载并校验的更新包目录；带 `--web` 时随后换上已下载的网页客户端（「设置 → 执行内核」使用；不另外下载） |
| `tap-code apply --web WEBDIR` | 只换上已下载的网页客户端，不重启执行内核 |
| `tap-code rollback` | 回到上一个完整版本；执行内核相同时不重启，否则自动重启并在失败时恢复原版本 |
| `tap-code channel [stable\|preview]` | 查看或切换更新频道 |
| `tap-code logs [-n 行数] [-f]` | 查看执行内核日志（`%LOCALAPPDATA%\<实例>\data\logs\tap-code.log`） |
| `tap-code token create [--label NAME] \| list \| revoke ID` | 管理访问凭据 |
| `tap-code uninstall [选项]` | 调用内置卸载脚本 |

Windows 脚本沿用同一套退出码：`0` 成功／帮助／演练／未发现实例；`1` 下载、校验、健康检查、切换或安全检查失败（应用失败并已自动回退时亦返回 `1` 并在更新日志末尾写入 `TAP-UPDATE-EXIT 1`）；`2` 参数格式有误、`--log` 超出数据目录范围或缺少非交互确认参数。

Windows 目录位置（当前用户，实例 `tap-code`）：

| 内容 | 路径 |
|---|---|
| 程序版本 | `%LOCALAPPDATA%\tap-code\releases\<版本>\` |
| 当前版本 | `%LOCALAPPDATA%\tap-code\current`（目录联结）与 `current.txt` |
| 已下载、尚未切换的版本 | `%LOCALAPPDATA%\tap-code\pending\<版本>\` |
| 数据（数据库、凭据、回放、更新日志与运行日志） | `%LOCALAPPDATA%\tap-code\data\` |
| 命令入口 | `%LOCALAPPDATA%\tap-code\bin\tap-code.cmd` |
| 配置文件 | `%APPDATA%\tap-code\server.env` |
| 登录自动启动任务 | 任务计划程序 `Tap-Code-tap-code`（当前用户，有限权限） |

### 退出码

`install.sh`、`uninstall.sh` 与 `tap-code` 使用同一套退出码：

| 退出码 | 含义 |
|---|---|
| 0 | 成功；显示用法；只列计划；未发现该实例、无需卸载 |
| 1 | 执行失败或安全检查未通过：缺少工具、平台不受支持、正式版尚未发布、下载、校验、健康检查、服务操作失败，卸载中途失败（保留数据与定位记录，可重试） |
| 2 | 参数有误：不认识的选项、缺少值、格式有误、`--system` 与权限不符、名称不是已安装的执行内核实例；确认不符或没有控制终端 |

### 相关文件路径

普通用户（systemd 用户服务，实例 `tap-code`）：

| 内容 | 路径 |
|---|---|
| 程序版本（执行内核） | `~/.local/share/tap-code/releases/<版本>/` |
| 当前执行内核版本 | `~/.local/share/tap-code/current` |
| 已下载、尚未切换的执行内核 | `~/.local/share/tap-code/pending/<版本>/` |
| 独立网页客户端（仅 Linux） | `~/.local/share/tap-code/web-client/`（含 `releases/`、`pending/`、`current`） |
| 数据（数据库、凭据摘要、回放、插件与主题） | `~/.local/share/tap-code/data/` |
| 部署设置 | `~/.config/tap-code/server.env` |
| 服务单元 | `~/.config/systemd/user/tap-code.service` |
| 命令 | `~/.local/bin/tap-code` |
| 服务日志 | `journalctl --user -u tap-code` |
| 卸载后保留数据的定位记录 | `~/.local/state/tap-code-retained/data.json` |
| 停止、卸载的操作记录（卸载时保留，`--purge` 时删除） | `~/.local/share/tap-code/service-operations/` |

系统级（`--system`）：

| 内容 | 路径 |
|---|---|
| 程序版本（执行内核） | `/usr/local/lib/tap-code/releases/<版本>/` |
| 当前执行内核版本 | `/usr/local/lib/tap-code/current` |
| 已下载、尚未切换的执行内核 | `/usr/local/lib/tap-code/pending/<版本>/` |
| 独立网页客户端（仅 Linux） | `/usr/local/lib/tap-code/web-client/`（含 `releases/`、`pending/`、`current`） |
| 数据 | `/var/lib/tap-code/` |
| 部署设置 | `/etc/tap-code/server.env` |
| 服务单元 | `/etc/systemd/system/tap-code.service` |
| 命令 | `/usr/local/bin/tap-code` |
| 服务日志 | `sudo journalctl -u tap-code` |
| 卸载后保留数据的定位记录 | `/var/lib/tap-code-retained/data.json` |
| 停止、卸载的操作记录（卸载时保留，`--purge` 时删除） | `/usr/local/lib/tap-code/service-operations/` |

非默认实例把路径中的 `tap-code` 换成实例名称。`XDG_DATA_HOME`、`XDG_CONFIG_HOME`、`XDG_STATE_HOME` 设置时，普通用户的路径以它们为准。

macOS 的本机执行内核以 LaunchAgent `com.tap-code.tap-code` 运行，服务定义为 `~/Library/LaunchAgents/com.tap-code.tap-code.plist`；程序、数据、设置与命令的位置与 Linux 普通用户相同（`~/.local/share/tap-code/`、`~/.config/tap-code/`、`~/.local/bin/tap-code`），服务日志在数据目录的 `logs/server.log`。客户端的设置在 `~/Library/Application Support/com.tap-code.client`。

## 源代码结构

Tap Code 的核心是 Rust 执行内核与 Flutter 客户端，两者放在同一个仓库的不同目录中，因此 `Cargo.toml` 与 `pubspec.yaml` 不在根目录。

| 目录 | 内容 | 语言与工具 |
| --- | --- | --- |
| [`server/`](server) | 执行内核：接口、实时流、会话守护与数据存储，工程文件为 `server/Cargo.toml` | Rust |
| [`app/`](app) | 网页、macOS、Windows、iOS 与 Android 客户端，工程文件为 `app/pubspec.yaml` | Dart（Flutter） |
| [`bridge/`](bridge) | 开发预览页面使用的标注脚本 | TypeScript |
| [`plugins/`](plugins) | 默认插件与插件接口的类型定义 | TypeScript |
| [`themes/`](themes) | 默认主题 | JSON、CSS |
| [`scripts/`](scripts) | 构建、安装、卸载与检查脚本 | Shell、PowerShell、Node.js |
| [`docs/`](docs) | 构建、部署与功能说明 | Markdown |

根目录的 `package.json` 与 `vitest.config.ts` 仅用于构建和测试标注脚本、默认插件与主题；`.source-sync.json` 与 `ios-source-preview.json` 分别用于源代码同步与 iPhone 订阅来源，由发布流程自动更新。

从源代码构建的步骤见 [构建说明](docs/building.md)。

## 许可与版权

- **项目授权**：Tap Code 自身的源码采用 [Apache License 2.0](LICENSE) 授权。随附的字体、图标与依赖套件保留各自的授权，清单见 [第三方许可清单](THIRD_PARTY_LICENSES.md)。
- **第三方标识**：界面与说明中使用的 Claude Code、Codex、Antigravity 的名称、标识与像素角色，版权与商标权分别属于 Anthropic、OpenAI 与 Google，仅用于标明对应的 CLI，不在本项目的 Apache License 2.0 授权范围内。Tap Code 与上述厂商没有隶属、合作或背书关系。
- **参与贡献**：欢迎提交 Issue 与 Pull Request，流程见 [参与贡献](CONTRIBUTING.md)。
- **安全漏洞**：请通过 [私密漏洞报告](https://github.com/tapaixx/Tap-Code/security/advisories/new) 提交，不要在公开的 Issue 中披露。
