use anyhow::Result;
use clap::{Parser, Subcommand};
use std::{net::SocketAddr, path::PathBuf, sync::Arc};
use tap_code_server::discovery::ingress::{Entry, Ingress, TaggedListener};
use tap_code_server::{http, native::Native, sessions::Manager, storage::Store, AppState};

#[derive(Parser)]
#[command(version = tap_code_server::VERSION, about = "Tap-Code 原生 CLI 桥梁后端")]
struct Args {
    #[arg(
        long,
        global = true,
        env = "TAP_CODE_DATA_DIR",
        default_value = ".tap-code"
    )]
    data_dir: PathBuf,
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    #[command(hide = true)]
    VerifyWorker {
        snapshot: PathBuf,
        log: PathBuf,
        seconds: u64,
    },
    Serve {
        #[arg(long, env = "TAP_CODE_LISTEN", default_value = "127.0.0.1:3001")]
        listen: SocketAddr,
        #[arg(long,env="TAP_CODE_ORIGINS",value_delimiter=',',default_values_t=[String::from("http://localhost:5173"),String::from("http://127.0.0.1:5173")])]
        origin: Vec<String>,
        #[arg(long, env = "TAP_CODE_STATIC_DIR")]
        static_dir: Option<PathBuf>,
        /// 客户端文件夹（兼容旧部署参数）：旧路径可自动查找同一版本的 app-web。
        #[arg(long, env = "TAP_CODE_WEB_DIR")]
        web_dir: Option<PathBuf>,
        /// 兼容既有 Flutter 网页地址的第二个监听端口，提供相同的客户端与接口。
        #[arg(long, env = "TAP_CODE_APP_LISTEN")]
        app_listen: Option<SocketAddr>,
        /// Flutter 网页版的文件夹（`flutter build web` 的结果，发布包里的 app-web）。
        #[arg(long, env = "TAP_CODE_APP_DIR")]
        app_dir: Option<PathBuf>,
        /// 兼容旧部署的页面选项；默认提供 Flutter，旧值 react 也使用 Flutter。
        #[arg(long, env = "TAP_CODE_MAIN_SITE")]
        main_site: Option<String>,
        /// 正在使用的发布版本的文件夹（release.json 所在处）；默认用前端文件夹的上一层。
        #[arg(long, env = "TAP_CODE_RELEASE_DIR")]
        release_dir: Option<PathBuf>,
        /// 标注脚本（tap-bridge.js）的文件夹；默认依次查找发布版本的 bridge/ 与前端文件夹。
        #[arg(long, env = "TAP_CODE_BRIDGE_DIR")]
        bridge_dir: Option<PathBuf>,
        /// 推送通知的联系方式（VAPID 的 sub），例如 mailto:你的邮箱；默认用打开 Tap-Code 的 https 网址。
        #[arg(long, env = "TAP_CODE_PUSH_SUBJECT")]
        push_subject: Option<String>,
        /// 插件的文件夹；相对路径对着服务的工作目录（见 docs/extensions/plugins.md）。
        #[arg(long, env = "TAP_CODE_PLUGINS_DIR", default_value = "plugins")]
        plugins_dir: PathBuf,
        /// 官方主题的文件夹；相对路径对着服务的工作目录（见 docs/extensions/themes.md）。
        #[arg(long, env = "TAP_CODE_THEMES_DIR", default_value = "themes")]
        themes_dir: PathBuf,
    },
    Token {
        #[command(subcommand)]
        command: TokenCommand,
    },
    #[command(hide = true)]
    BootstrapCredential {
        #[arg(long)]
        instance: String,
    },
    /// Claude Code 的 statusLine 命令（由 Tap-Code 啟動的會話以 --settings 呼叫）。
    #[command(hide = true)]
    Statusline {
        session: String,
        #[arg(long)]
        agent: Option<String>,
    },
    /// Claude Code、Codex 的 PermissionRequest hook（Codex 的提問也走這裡，見 approvals.rs）。沒給會話時
    /// 照環境變數 TAP_CODE_SESSION（Codex 的 hook 命令不能每個會話不同：它照命令記著信任）。
    #[command(hide = true)]
    Permission { session: Option<String> },
    /// Claude Code 的 MessageDisplay hook：回覆的原文交給後端，給提問卡當上文（見 approvals.rs）。
    #[command(hide = true)]
    Display { session: Option<String> },
    /// 會話的保管程序：替後端拿著終端與 CLI，後端重啟時不跟著結束（見 holder.rs）。
    #[command(hide = true)]
    Hold { session: String },
    /// 共享文件夾的 git remote helper（`git-remote-tap-pool` 叫起，見 pool/helper.rs）：參數是 git 給的
    /// 遠端名稱與網址。
    #[command(hide = true)]
    PoolHelper {
        #[arg(allow_hyphen_values = true)]
        remote: String,
        #[arg(allow_hyphen_values = true)]
        url: String,
    },
    #[command(hide = true)]
    Pool {
        #[command(subcommand)]
        command: PoolCommand,
    },
    /// 內建記憶體保護守護程序：由後端透過繼承的 Unix socketpair 啟動與控制（見 memory_guard/）。
    #[command(hide = true)]
    Guard {
        #[arg(long)]
        control_fd: i32,
        #[arg(long)]
        parent_pid: Option<u32>,
        #[arg(long, default_value_t = tap_code_server::memory_guard::daemon::DEFAULT_TICK_MS)]
        tick_ms: u64,
    },
    /// 各 CLI 對話解析的版本（「claude:4,codex:4」）：發佈時記進 release.json（scripts/package-release.sh）。
    #[command(hide = true)]
    Parsers,
    /// Windows 主控台 Ctrl+C 輔助子程序：在獨立短命子程序中附加至目標主控台並送出 CTRL_C_EVENT。
    #[command(hide = true)]
    ConsoleCtrl { pid: u32 },
    /// 部署腳本的 tap-code update 用：看頻道的最新一版、下載到 <app>/pending/（見 update.rs）。
    #[command(hide = true)]
    Update {
        #[command(subcommand)]
        command: UpdateCommand,
    },
    /// 团队协作的协调命令：在团队成员的会话中运行，查看团队、分派任务、汇报结论（经 hooks.sock 交给后端，
    /// 后端按调用的进程认出是哪个会话）。
    Team {
        #[command(subcommand)]
        command: TeamCommand,
    },
}

// 說明文字是簡體中文：統籌、成員的 CLI 會讀 `team --help`。
#[derive(Subcommand)]
enum TeamCommand {
    /// 验证项目快照。同一份程序已验证过的直接取结果，不要自己再跑。
    Verify {
        name: String,
        #[arg(long)]
        rerun: bool,
        #[arg(long,default_value_t=0,value_parser=clap::value_parser!(u64).range(0..=30))]
        wait: u64,
        /// 统筹按批次验证（如 B6）：记为该批次本轮整合的验证，批次须处于整合中
        #[arg(long)]
        batch: Option<String>,
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 查看所在团队的成员、任务与最新结论
    Status {
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
        /// 输出完整的 JSON
        #[arg(long)]
        json: bool,
    },
    /// 统筹按需查看进行中任务与成员当前进度（只读）
    Progress {
        /// 指定成员名称或会话 ID
        #[arg(long, allow_hyphen_values = true)]
        to: Option<String>,
        /// 指定任务编号（如 T01）
        #[arg(long, allow_hyphen_values = true)]
        task: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 统筹把任务分派给成员（按成员名称或会话 ID 查找）；重新运行相同的命令不会重复分派
    Assign {
        /// 成员名称或会话 ID；续派时默认沿用原负责人
        #[arg(long, required_unless_present = "task")]
        to: Option<String>,
        /// 任务标题；续派时默认沿用原标题
        #[arg(long, allow_hyphen_values = true, required_unless_present = "task")]
        title: Option<String>,
        /// 在原任务上继续派发指示
        #[arg(long, conflicts_with = "rework_of")]
        task: Option<String>,
        /// 具体要求
        #[arg(long, allow_hyphen_values = true)]
        prompt: Option<String>,
        /// 让成员在独立的 worktree 分支中工作（成员尚未启动、团队已启用 worktree 时有效）
        #[arg(long)]
        worktree: bool,
        /// 更正或改变成员正在做的工作时直接发送；等待审批或回答时仍排队，一般任务不必使用
        #[arg(long)]
        now: bool,
        /// 所属需求编号（如 R1）
        #[arg(long, allow_hyphen_values = true)]
        requirement: Option<String>,
        /// 所属批次编号（如 B1）
        #[arg(long, allow_hyphen_values = true)]
        batch: Option<String>,
        /// 返工或补充来源的任务编号（如 T01）
        #[arg(long, allow_hyphen_values = true)]
        rework_of: Option<String>,
        /// 审查报告文件路径（仅配合 --rework-of 使用，自动附原文并可自动登记返工审查结果）
        #[arg(long, allow_hyphen_values = true, requires = "rework_of")]
        report: Option<String>,
        /// 任务所属的阶段（带有效需求的新任务必填，或由 --step、--review-of、已有阶段的 --rework-of 继承）：plan（方案）、develop（开发）、review（审查）、verify（整合验证）、deliver（交付）、other（其他），也接受中文
        #[arg(long, allow_hyphen_values = true)]
        stage: Option<String>,
        /// 阶段的原名（如 调研），最多 40 字
        #[arg(long, allow_hyphen_values = true)]
        stage_name: Option<String>,
        /// 把计划步骤（如 S3）接到这个任务；默认沿用步骤的需求与阶段
        #[arg(long, allow_hyphen_values = true)]
        step: Option<String>,
        /// 审查对象（被审任务编号，如 T47）；未指定阶段时自动记为审查
        #[arg(long, allow_hyphen_values = true)]
        review_of: Option<String>,
        /// 同需求内已完成的前置任务编号（如 T12，可重复传入）
        #[arg(long = "after", allow_hyphen_values = true)]
        after: Vec<String>,
        /// 当前需求接下来准备推进的一步提示（选填，最多 80 字，不能包含换行）
        #[arg(long, allow_hyphen_values = true)]
        next: Option<String>,
        /// 对该任务恢复中途进度自动通知（默认仅记录时间线、不唤醒统筹；续派未指定时沿用原设置）
        #[arg(long)]
        notify_progress: bool,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 统筹管理团队需求（添加需求、更新需求状态）
    Requirement {
        #[command(subcommand)]
        command: TeamRequirementCommand,
    },
    /// 统筹管理开发批次（开启批次、更新批次状态与合并提交）
    Batch {
        #[command(subcommand)]
        command: TeamBatchCommand,
    },
    /// 统筹补登或更新既有任务的归类信息
    Task {
        #[command(subcommand)]
        command: TeamTaskCommand,
    },
    /// 统筹记录需求的计划步骤（下一步、不适用），只是记录，不影响派发
    Step {
        #[command(subcommand)]
        command: TeamStepCommand,
    },
    /// 统筹记录任务、步骤、需求、共同等待之间的依赖（后续等前置完成、通过、合入或决定），只是记录，不影响派发
    Depend {
        #[command(subcommand)]
        command: TeamDependCommand,
    },
    /// 统筹管理共同等待（开启、取消或补记用户口头决定的结果），只是记录，不直接送给成员
    Wait {
        #[command(subcommand)]
        command: TeamWaitCommand,
    },
    /// 统筹管理需求流程关卡（方案确认与连续退回决定：开启、取消、补记对话决定或查看列表）
    Gate {
        #[command(subcommand)]
        command: TeamGateCommand,
    },
    /// 统筹记录需求的交付（发布、部署或验收），只是记录，不改需求、批次与任务的状态
    Deliver {
        /// 需求编号（如 R12）
        #[arg(long)]
        requirement: String,
        /// 批次编号（如 B7，选填）；批次已归属需求时须为同一需求
        #[arg(long)]
        batch: Option<String>,
        /// 交付种类：released（发布）、deployed（部署）或 accepted（验收）
        #[arg(long)]
        kind: String,
        /// 版本、标签或提交（1–200 字，不能包含换行）
        #[arg(long = "ref", allow_hyphen_values = true)]
        reference: String,
        /// 补充说明（选填，最多 500 字）
        #[arg(long, allow_hyphen_values = true)]
        note: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 统筹记录任务代码审查结果（可多次记录；提供含结论行的 --report 时可省略条数与结论）
    ReviewResult {
        /// 任务编号（如 T01）
        #[arg(long)]
        task: String,
        /// 必修项条数（非负整数；省略时从 --report 结论行读取）
        #[arg(long, allow_hyphen_values = true)]
        must: Option<i64>,
        /// 应修项条数（非负整数；省略时从 --report 结论行读取）
        #[arg(long, allow_hyphen_values = true)]
        should: Option<i64>,
        /// 可选项条数（非负整数；省略时从 --report 结论行读取）
        #[arg(long, allow_hyphen_values = true)]
        optional: Option<i64>,
        /// 审查结论：pass（通过）或 rework（需返工）；省略时从 --report 结论行读取
        #[arg(long)]
        verdict: Option<String>,
        /// 审查报告文件路径
        #[arg(long, allow_hyphen_values = true)]
        report: Option<String>,
        /// 退回或审查结论的简短原因（选填，退回时建议填写，最多 200 字）
        #[arg(long, allow_hyphen_values = true)]
        reason: Option<String>,
        /// 审查时间（支持带时区的 ISO 8601 时间或毫秒时间戳；默认当前时间）
        #[arg(long, allow_hyphen_values = true)]
        at: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 查看所在团队的规则（只读；规则仅用户可在页面上修改）
    Rules {
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
        /// 输出完整的 JSON
        #[arg(long)]
        json: bool,
    },
    /// 统筹设置成员的角色说明
    Role {
        /// 成员名称或会话 ID
        #[arg(long)]
        to: String,
        /// 角色说明；空字符串表示清除
        #[arg(long, allow_hyphen_values = true)]
        prompt: String,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 提交用户发起的反思访谈结论
    ReviewReflect {
        #[arg(long)]
        interview: String,
        #[arg(long, allow_hyphen_values = true)]
        summary: String,
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 提交工作评价。成员评价统筹须经用户请求
    Review {
        /// 成员名称或会话 ID
        #[arg(long)]
        to: String,
        /// 0–100 的整数分数
        #[arg(long, allow_hyphen_values = true)]
        score: i64,
        /// 评价全文
        #[arg(long, allow_hyphen_values = true)]
        comment: String,
        /// 用户发起的评价请求 ID
        #[arg(long)]
        request: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 向团队时间线汇报结论并更新任务状态；成员只能汇报自己的任务
    Report {
        /// 结论（阶段汇报、running、blocked、统筹验收与取消，或团队规则未要求固定字段时使用）
        #[arg(long, allow_hyphen_values = true)]
        summary: Option<String>,
        /// 提交编号（成员汇报 --status done 且团队规则要求时必填，可多次传入；没有代码改动时填写 无）
        #[arg(long, value_name = "提交")]
        commit: Vec<String>,
        /// 改动内容（成员汇报 --status done 且团队规则要求时必填）
        #[arg(long, value_name = "改动内容", allow_hyphen_values = true)]
        changes: Option<String>,
        /// 验证命令与实际结果（成员汇报 --status done 且团队规则要求时必填）
        #[arg(long, value_name = "验证命令与实际结果", allow_hyphen_values = true)]
        verification: Option<String>,
        /// 未覆盖与注意事项（成员汇报 --status done 且团队规则要求时必填）
        #[arg(long, value_name = "未覆盖与注意事项", allow_hyphen_values = true)]
        notes: Option<String>,
        /// 任务的新状态：running、done、blocked 或 cancelled（只有统筹可以取消任务）
        #[arg(long)]
        status: Option<String>,
        /// 受阻时等待的对象（仅 --status blocked 可用）：user（用户）、leader（统筹）、member（其他成员）、external（外部条件）、resource（资源）
        #[arg(long)]
        waiting_on: Option<String>,
        /// 工作树保留未提交或未追踪文件的原因（仅 --status done 可用；原因将写入汇报结论）
        #[arg(long, value_name = "原因", allow_hyphen_values = true)]
        allow_dirty: Option<String>,
        /// 任务编号（例如 T01）；默认为分派给自己的最新任务
        #[arg(long)]
        task: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 统筹交接相关命令：写回交接说明草稿、分页查看交接包、确认接收交接包
    Handoff {
        #[command(subcommand)]
        command: TeamHandoffCommand,
    },
}

#[derive(Subcommand)]
enum TeamRequirementCommand {
    /// 添加新需求（自动生成 R1、R2 等编号，初始状态为 open）
    Add {
        /// 需求标题
        #[arg(long, allow_hyphen_values = true)]
        title: String,
        /// 用户原话
        #[arg(long, allow_hyphen_values = true)]
        quote: Option<String>,
        /// 创建时间（支持带时区的 ISO 8601 时间或毫秒时间戳；默认当前时间）
        #[arg(long, allow_hyphen_values = true)]
        created_at: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 更新需求状态、标题、原话或时间戳
    Set {
        /// 需求编号（如 R1）
        #[arg(long)]
        id: String,
        /// 需求状态：open（开放）、done（已完成）或 cancelled（已取消）
        #[arg(long)]
        status: Option<String>,
        /// 需求标题
        #[arg(long, allow_hyphen_values = true)]
        title: Option<String>,
        /// 用户原话（传空字符串可清除）
        #[arg(long, allow_hyphen_values = true)]
        quote: Option<String>,
        /// 创建时间（支持带时区的 ISO 8601 时间或毫秒时间戳）
        #[arg(long, allow_hyphen_values = true)]
        created_at: Option<String>,
        /// 完成时间（支持带时区的 ISO 8601 时间或毫秒时间戳；仅在状态为 done 或 cancelled 时有效）
        #[arg(long, allow_hyphen_values = true)]
        finished_at: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamBatchCommand {
    /// 开启新批次（自动生成 B1、B2 等编号，初始状态为 running）
    Open {
        /// 批次标题
        #[arg(long, allow_hyphen_values = true)]
        title: String,
        /// 所属需求编号（如 R1；跨需求批次可省略）
        #[arg(long, allow_hyphen_values = true)]
        requirement: Option<String>,
        /// 开始时间（支持带时区的 ISO 8601 时间或毫秒时间戳；默认当前时间）
        #[arg(long, allow_hyphen_values = true)]
        started_at: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 更新批次状态、合并提交编号、所属需求、标题或时间戳
    Set {
        /// 批次编号（如 B1）
        #[arg(long)]
        id: String,
        /// 批次状态：running（进行中）、integrating（整合中）、merged（已合入）或 cancelled（已取消）
        #[arg(long)]
        status: Option<String>,
        /// 合入 main 的提交编号（7–64 位十六进制，仅在状态为 merged 时有效）
        #[arg(long, allow_hyphen_values = true)]
        merged: Option<String>,
        /// 所属需求编号（传空字符串可设为跨需求）
        #[arg(long, allow_hyphen_values = true)]
        requirement: Option<String>,
        /// 批次标题
        #[arg(long, allow_hyphen_values = true)]
        title: Option<String>,
        /// 开始时间（支持带时区的 ISO 8601 时间或毫秒时间戳）
        #[arg(long, allow_hyphen_values = true)]
        started_at: Option<String>,
        /// 结束时间（支持带时区的 ISO 8601 时间或毫秒时间戳；仅在状态为 merged 或 cancelled 时有效）
        #[arg(long, allow_hyphen_values = true)]
        ended_at: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamTaskCommand {
    /// 补登或修改任务的所属需求、批次与返工来源（传空字符串可清除对应归类）
    Set {
        /// 任务编号（如 T01）
        #[arg(long)]
        task: String,
        /// 所属需求编号（如 R1）
        #[arg(long, allow_hyphen_values = true)]
        requirement: Option<String>,
        /// 所属批次编号（如 B1）
        #[arg(long, allow_hyphen_values = true)]
        batch: Option<String>,
        /// 返工或补充来源的任务编号（如 T01）
        #[arg(long, allow_hyphen_values = true)]
        rework_of: Option<String>,
        /// 阶段：plan（方案）、develop（开发）、review（审查）、verify（整合验证）、deliver（交付）、other（其他），也接受中文；传空字符串清除阶段与原名
        #[arg(long, allow_hyphen_values = true)]
        stage: Option<String>,
        /// 阶段的原名（如 调研），最多 40 字；传空字符串只清除原名
        #[arg(long, allow_hyphen_values = true)]
        stage_name: Option<String>,
        /// 审查对象（被审任务编号，如 T47）；传空字符串清除
        #[arg(long, allow_hyphen_values = true)]
        review_of: Option<String>,
        /// 下一步提示（最多 80 字，不能包含换行）；传空字符串清除
        #[arg(long, allow_hyphen_values = true)]
        next: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamStepCommand {
    /// 记录一个计划中的步骤（自动生成 S1、S2 等编号）；同一需求、同一阶段的同名步骤不重复记录
    Add {
        /// 需求编号（如 R1）
        #[arg(long)]
        requirement: String,
        /// 阶段：plan（方案）、develop（开发）、review（审查）、verify（整合验证）、deliver（交付）、other（其他），也接受中文
        #[arg(long, allow_hyphen_values = true)]
        stage: String,
        /// 步骤名称，最多 80 字
        #[arg(long, allow_hyphen_values = true)]
        name: String,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 记录需求的某个阶段不适用（例如不需要整合验证）
    Skip {
        /// 需求编号（如 R1）
        #[arg(long)]
        requirement: String,
        /// 阶段：plan（方案）、develop（开发）、review（审查）、verify（整合验证）、deliver（交付）、other（其他），也接受中文
        #[arg(long, allow_hyphen_values = true)]
        stage: String,
        /// 说明，最多 80 字
        #[arg(long, allow_hyphen_values = true)]
        name: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 修改步骤的名称、阶段、状态，或接到既有的任务
    Set {
        /// 步骤编号（如 S3）
        #[arg(long)]
        id: String,
        /// 步骤名称，最多 80 字
        #[arg(long, allow_hyphen_values = true)]
        name: Option<String>,
        /// 阶段：plan（方案）、develop（开发）、review（审查）、verify（整合验证）、deliver（交付）、other（其他），也接受中文
        #[arg(long, allow_hyphen_values = true)]
        stage: Option<String>,
        /// 状态：planned（计划中）、done（已完成）、skipped（不适用）或 cancelled（取消）
        #[arg(long)]
        state: Option<String>,
        /// 接到的任务编号（如 T41）；传空字符串解除
        #[arg(long, allow_hyphen_values = true)]
        task: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamDependCommand {
    /// 记录 --after 要等 --before 达到条件（自动生成 L1、L2 等编号）；引用写 task:T41、step:S3、requirement:R12、wait:D17，或只写 T41、S3、R12、D17
    Add {
        /// 前置：任务、步骤、需求或共同等待
        #[arg(long, allow_hyphen_values = true)]
        before: String,
        /// 后续：任务、步骤或需求（不能是共同等待）
        #[arg(long, allow_hyphen_values = true)]
        after: String,
        /// 条件：done（完成，默认）、passed（通过审查或验证）、merged（合入）、decided（决定，共同等待专用且默认）
        #[arg(long)]
        when: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 移除依赖（保留记录，不再显示）
    Remove {
        /// 依赖编号（如 L4）
        #[arg(long)]
        id: String,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamWaitCommand {
    /// 创建共同等待（自动生成 D1、D2 等编号与选项编号 o1、o2…）
    Open {
        /// 需要用户决定的问题（1–200 字，不能包含换行）
        #[arg(long, allow_hyphen_values = true)]
        question: String,
        /// 供用户选择的选项（重复传入 2–10 次）
        #[arg(long = "option", required = true, allow_hyphen_values = true)]
        options: Vec<String>,
        /// 补充说明（选填，最多 1000 字）
        #[arg(long, allow_hyphen_values = true)]
        detail: Option<String>,
        /// 直接受影响的目标引用（task:T41、step:S3、requirement:R12 或简写，可重复传入）
        #[arg(long = "target", allow_hyphen_values = true)]
        targets: Vec<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 取消仍开启的共同等待
    Cancel {
        /// 共同等待编号（如 D17）
        #[arg(long)]
        id: String,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 用户已在对话中口头回答后，补记共同等待的结果（不另发通知、不改任务状态）
    Resolve {
        /// 共同等待编号（如 D17）
        #[arg(long)]
        id: String,
        /// 选定的选项编号（如 o1）
        #[arg(long)]
        option: String,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamGateCommand {
    /// 开启方案确认关卡（--requirement + --title + --file），或为已暂停／需重新决定的返工链重新开启决定（--task）
    Open {
        /// 需求编号（如 R12，开启方案确认关卡时使用）
        #[arg(long, conflicts_with = "task")]
        requirement: Option<String>,
        /// 目标任务编号（如 T11，重新开启返工链决定时使用）
        #[arg(long, conflicts_with = "requirement")]
        task: Option<String>,
        /// 关卡标题（方案关卡必填，1–200 字，不能包含换行）
        #[arg(long, allow_hyphen_values = true)]
        title: Option<String>,
        /// 方案 Markdown 文件路径（方案关卡必填，普通 UTF-8 文件，上限 128 KiB）
        #[arg(long, conflicts_with = "task")]
        file: Option<PathBuf>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 取消仍开启的方案确认关卡（默认仍暂缓开发；不再需要自愿确认时加 --release，方案必审模式下禁止 --release）
    Cancel {
        /// 关卡编号（如 D15）
        #[arg(long)]
        id: String,
        /// 解除自愿方案确认限制（仅团队未强制要求方案必审时可用）
        #[arg(long)]
        release: bool,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 用户已在对话中明确决定后，由统筹补记流程关卡结果（校验版本与必填参数，不重复通知统筹）
    Resolve {
        /// 关卡编号（如 D15）
        #[arg(long)]
        id: String,
        /// 当前关卡版本号（可由 team gate list 查看）
        #[arg(long)]
        revision: u64,
        /// 选定的选项编号（方案：o1 批准、o2 附意见退回；返工：o1 再试一次、o2 换人做、o3 先停下）
        #[arg(long)]
        option: String,
        /// 退回意见或补充说明（方案退回 o2 时必填，1–1000 字）
        #[arg(long, allow_hyphen_values = true)]
        comment: Option<String>,
        /// 换人做（返工 o2）时指定的接手成员名称或会话 ID
        #[arg(long, allow_hyphen_values = true)]
        member: Option<String>,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 查看当前团队的流程关卡列表（断线恢复后可核对最新状态与版本号）
    List {
        /// 按需求编号过滤（如 R15，选填）
        #[arg(long)]
        requirement: Option<String>,
        /// 输出完整 JSON
        #[arg(long)]
        json: bool,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}

#[derive(Subcommand)]
enum TeamHandoffCommand {
    /// 当值统筹将撰写的交接说明正文通过标准输入保存至草稿（不开始交接）
    Draft {
        /// 草稿编号
        #[arg(long)]
        id: String,
        /// 草稿修订号
        #[arg(long)]
        revision: u64,
        /// 从标准输入读取 UTF-8 正文
        #[arg(long)]
        stdin: bool,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 分页读取指定任期的交接包清单与快照后增量变动（仅本任期当值或候任统筹可用）
    Show {
        /// 任期编号
        #[arg(long)]
        term: String,
        /// 分页游标
        #[arg(long)]
        cursor: Option<String>,
        /// 输出完整 JSON
        #[arg(long)]
        json: bool,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
    /// 候任统筹确认已收到完整交接包
    Accept {
        /// 任期编号
        #[arg(long)]
        term: String,
        /// 交接包版本号
        #[arg(long)]
        revision: u64,
        /// 团队 ID；默认为当前会话所在的团队
        #[arg(long, env = "TAP_CODE_TEAM_ID")]
        team: Option<String>,
    },
}
#[derive(Subcommand)]
enum UpdateCommand {
    /// 頻道的最新一版比正在用的新嗎（latest=、newer=、restart= 一行一項）
    Check {
        /// 部署的資料夾（裡面有 current 與 releases）
        #[arg(long)]
        app: PathBuf,
        /// stable 或 preview；沒給時照選過的頻道
        #[arg(long)]
        channel: Option<String>,
    },
    /// 比正在用的新就下載、核對、解開，再印 ready=<資料夾>
    Fetch {
        #[arg(long)]
        app: PathBuf,
        #[arg(long)]
        channel: Option<String>,
    },
}
#[derive(Subcommand)]
enum PoolCommand {
    PreReceive { share: String },
    ReceiveSupervisor { share: String, stream: String },
}

#[derive(Subcommand)]
enum TokenCommand {
    Create {
        #[arg(long, default_value = "个人设备")]
        label: String,
        #[arg(long, visible_alias = "valid-days")]
        days: Option<u32>,
        #[arg(long)]
        plain: bool,
    },
    List,
    Revoke {
        id: String,
    },
}

/// glibc 的配置器：大的暫時緩衝（解開一張截圖做縮圖就要十幾 MB）用完後會留在各執行緒的配置區裡、
/// 不還給系統——它會把 mmap 的門檻跟著放大，之後同樣大小的緩衝改從配置區拿。打開一段有許多截圖的
/// 長對話，常駐記憶體就從 30 MB 長到 100 MB 以上，正式環境跑了兩小時是 275 MB。固定門檻（256 KB
/// 以上一律單獨對應，用完就還），配置區最多兩個：同樣打開那段對話，之後留著的約 25 MB。
#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn tune_allocator() {
    // SAFETY：只在還沒有其他執行緒時呼叫一次；mallopt 只改配置器的參數。
    unsafe {
        libc::mallopt(libc::M_MMAP_THRESHOLD, 256 * 1024);
        libc::mallopt(libc::M_ARENA_MAX, 2);
    }
}
#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
fn tune_allocator() {}

/// 配置區裡用過、放掉的小塊記憶體 glibc 自己不還（夾在還在用的中間就還不了）：往回翻長對話、讀大的
/// 紀錄行、送終端輸出時用過的暫時緩衝都留著。重現：往回翻 440 MB 的對話後常駐 59 MB，還了以後 34 MB。
/// 每分鐘請它把空著的頁還給系統一次（只動空著的，花不到幾毫秒）。
#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn spawn_trim(mut shutdown: tokio::sync::watch::Receiver<bool>) {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(60));
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            // SAFETY：malloc_trim 只把配置區裡空著的頁還給系統，不動還在用的記憶體。
            let _ = tokio::task::spawn_blocking(|| unsafe { libc::malloc_trim(0) }).await;
        }
    });
}
#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
fn spawn_trim(_shutdown: tokio::sync::watch::Receiver<bool>) {}

fn main() -> Result<()> {
    tune_allocator();
    let args = Args::parse();
    // statusLine、審批的 hook 與保管程序都不用非同步的執行環境，也不開資料庫：statusLine 會被頻繁
    // 呼叫，存完資料、轉交使用者自己的 statusLine 就結束；保管程序一直在（每個會話一個），少開幾個
    // 用不到的執行緒。
    match &args.command {
        Command::BootstrapCredential { instance } => {
            use std::io::Write;
            anyhow::ensure!(
                !instance.is_empty()
                    && instance.len() <= 64
                    && instance.as_bytes()[0].is_ascii_lowercase()
                    && instance
                        .bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'),
                "实例名称格式有误"
            );
            if std::env::var_os("TAP_CODE_SESSION").is_some() {
                eprintln!("此终端会保存回放，未创建首次访问凭据。请改用 SSH 终端，或在其中执行：{instance} token create --label '恢复登录'");
                return Ok(());
            }
            let tty_path = if cfg!(windows) { "CONOUT$" } else { "/dev/tty" };
            let Ok(mut tty) = std::fs::OpenOptions::new().write(true).open(tty_path) else {
                eprintln!("没有控制终端，未创建首次访问凭据。请在服务器终端执行：{instance} token create --label '恢复登录'");
                return Ok(());
            };
            let store = Store::open(&args.data_dir)?;
            if let Some(secret) = store.bootstrap_token()? {
                if tap_code_server::system::access::effective_user_id() == Some(0) {
                    writeln!(tty, "此执行内核以 root 运行。持有访问凭据的设备可以操作本机的 root 终端。建议以日常使用 CLI 的用户安装。")?;
                }
                writeln!(tty, "首次访问凭据：{secret}\n请保存在密码管理器中。登录后可在“设置 → 设备与登录”配对其他设备并撤销此凭据。")?;
                tty.flush()?;
            }
            return Ok(());
        }
        Command::Statusline { session, agent } => {
            if let Some(cli) = agent.as_deref().and_then(tap_code_server::harness::cli::of) {
                cli.statusline_run(&args.data_dir, session);
            } else {
                tap_code_server::statusline::run(&args.data_dir, session);
            }
            return Ok(());
        }
        Command::Parsers => {
            println!("{}", tap_code_server::harness::parser_versions());
            return Ok(());
        }
        Command::ConsoleCtrl { pid } => {
            tap_code_server::system::process::run_console_ctrl_helper(*pid)?;
            return Ok(());
        }
        Command::Permission { session } | Command::Display { session } => {
            let session = session
                .clone()
                .or_else(|| std::env::var(tap_code_server::resources::SESSION_ENV).ok())
                .unwrap_or_default();
            tap_code_server::approvals::hook(&args.data_dir, &session);
            return Ok(());
        }
        Command::Hold { session } => return tap_code_server::holder::run(&args.data_dir, session),
        Command::PoolHelper { remote, url } => std::process::exit(
            tap_code_server::pool::helper::run(&args.data_dir, remote, url),
        ),
        Command::Pool {
            command: PoolCommand::PreReceive { share },
        } => {
            std::process::exit(tap_code_server::pool::pre_receive(&args.data_dir, share));
        }
        Command::Pool {
            command: PoolCommand::ReceiveSupervisor { share, stream },
        } => {
            std::process::exit(tap_code_server::pool::receive_supervisor(
                &args.data_dir,
                share,
                stream,
            ));
        }
        Command::Guard {
            control_fd,
            parent_pid,
            tick_ms,
        } => {
            return tap_code_server::memory_guard::daemon::run_cli(
                &args.data_dir,
                *control_fd,
                *parent_pid,
                *tick_ms,
            );
        }
        Command::VerifyWorker {
            snapshot,
            log,
            seconds,
        } => return tap_code_server::teams::verify::worker(snapshot, log, *seconds),
        Command::Team { command } => {
            return match command {
                TeamCommand::Verify {
                    name,
                    rerun,
                    wait,
                    batch,
                    team,
                } => tap_code_server::teams::verify::cli(
                    &args.data_dir,
                    team.as_deref(),
                    name,
                    *rerun,
                    *wait,
                    batch.as_deref(),
                ),
                TeamCommand::Status { team, json } => {
                    tap_code_server::teams::cli_status(&args.data_dir, team.as_deref(), *json)
                }
                TeamCommand::Progress { to, task, team } => tap_code_server::teams::cli_progress(
                    &args.data_dir,
                    team.as_deref(),
                    to.as_deref(),
                    task.as_deref(),
                ),
                TeamCommand::Assign {
                    task,
                    to,
                    title,
                    prompt,
                    worktree,
                    now,
                    requirement,
                    batch,
                    rework_of,
                    report,
                    stage,
                    stage_name,
                    step,
                    review_of,
                    after,
                    next,
                    notify_progress,
                    team,
                } => tap_code_server::teams::cli_assign(
                    &args.data_dir,
                    team.as_deref(),
                    to.as_deref(),
                    title.as_deref(),
                    task.as_deref(),
                    prompt.as_deref(),
                    *worktree,
                    *now,
                    requirement.as_deref(),
                    batch.as_deref(),
                    rework_of.as_deref(),
                    report.as_deref(),
                    stage.as_deref(),
                    stage_name.as_deref(),
                    step.as_deref(),
                    review_of.as_deref(),
                    after,
                    next.as_deref(),
                    *notify_progress,
                ),
                TeamCommand::Requirement { command } => match command {
                    TeamRequirementCommand::Add {
                        title,
                        quote,
                        created_at,
                        team,
                    } => tap_code_server::teams::dashboard::cli_requirement_add(
                        &args.data_dir,
                        team.as_deref(),
                        title,
                        quote.as_deref(),
                        created_at.as_deref(),
                    ),
                    TeamRequirementCommand::Set {
                        id,
                        status,
                        title,
                        quote,
                        created_at,
                        finished_at,
                        team,
                    } => tap_code_server::teams::dashboard::cli_requirement_set(
                        &args.data_dir,
                        team.as_deref(),
                        id,
                        status.as_deref(),
                        title.as_deref(),
                        quote.as_deref(),
                        created_at.as_deref(),
                        finished_at.as_deref(),
                    ),
                },
                TeamCommand::Batch { command } => match command {
                    TeamBatchCommand::Open {
                        title,
                        requirement,
                        started_at,
                        team,
                    } => tap_code_server::teams::dashboard::cli_batch_open(
                        &args.data_dir,
                        team.as_deref(),
                        title,
                        requirement.as_deref(),
                        started_at.as_deref(),
                    ),
                    TeamBatchCommand::Set {
                        id,
                        status,
                        merged,
                        requirement,
                        title,
                        started_at,
                        ended_at,
                        team,
                    } => tap_code_server::teams::dashboard::cli_batch_set(
                        &args.data_dir,
                        team.as_deref(),
                        id,
                        status.as_deref(),
                        merged.as_deref(),
                        requirement.as_deref(),
                        title.as_deref(),
                        started_at.as_deref(),
                        ended_at.as_deref(),
                    ),
                },
                TeamCommand::Task { command } => match command {
                    TeamTaskCommand::Set {
                        task,
                        requirement,
                        batch,
                        rework_of,
                        stage,
                        stage_name,
                        review_of,
                        next,
                        team,
                    } => tap_code_server::teams::dashboard::cli_task_set(
                        &args.data_dir,
                        team.as_deref(),
                        task,
                        requirement.as_deref(),
                        batch.as_deref(),
                        rework_of.as_deref(),
                        stage.as_deref(),
                        stage_name.as_deref(),
                        review_of.as_deref(),
                        next.as_deref(),
                    ),
                },
                TeamCommand::Step { command } => match command {
                    TeamStepCommand::Add {
                        requirement,
                        stage,
                        name,
                        team,
                    } => tap_code_server::teams::cli_step_add(
                        &args.data_dir,
                        team.as_deref(),
                        requirement,
                        stage,
                        name,
                    ),
                    TeamStepCommand::Skip {
                        requirement,
                        stage,
                        name,
                        team,
                    } => tap_code_server::teams::cli_step_skip(
                        &args.data_dir,
                        team.as_deref(),
                        requirement,
                        stage,
                        name.as_deref(),
                    ),
                    TeamStepCommand::Set {
                        id,
                        name,
                        stage,
                        state,
                        task,
                        team,
                    } => tap_code_server::teams::cli_step_set(
                        &args.data_dir,
                        team.as_deref(),
                        id,
                        name.as_deref(),
                        stage.as_deref(),
                        state.as_deref(),
                        task.as_deref(),
                    ),
                },
                TeamCommand::Depend { command } => match command {
                    TeamDependCommand::Add {
                        before,
                        after,
                        when,
                        team,
                    } => tap_code_server::teams::cli_depend_add(
                        &args.data_dir,
                        team.as_deref(),
                        before,
                        after,
                        when.as_deref(),
                    ),
                    TeamDependCommand::Remove { id, team } => {
                        tap_code_server::teams::cli_depend_remove(
                            &args.data_dir,
                            team.as_deref(),
                            id,
                        )
                    }
                },
                TeamCommand::Wait { command } => match command {
                    TeamWaitCommand::Open {
                        question,
                        options,
                        detail,
                        targets,
                        team,
                    } => tap_code_server::teams::cli_wait_open(
                        &args.data_dir,
                        team.as_deref(),
                        question,
                        options,
                        detail.as_deref(),
                        targets,
                    ),
                    TeamWaitCommand::Cancel { id, team } => {
                        tap_code_server::teams::cli_wait_cancel(&args.data_dir, team.as_deref(), id)
                    }
                    TeamWaitCommand::Resolve { id, option, team } => {
                        tap_code_server::teams::cli_wait_resolve(
                            &args.data_dir,
                            team.as_deref(),
                            id,
                            option,
                        )
                    }
                },
                TeamCommand::Gate { command } => match command {
                    TeamGateCommand::Open {
                        requirement,
                        task,
                        title,
                        file,
                        team,
                    } => tap_code_server::teams::cli_gate_open(
                        &args.data_dir,
                        team.as_deref(),
                        requirement.as_deref(),
                        task.as_deref(),
                        title.as_deref(),
                        file.as_deref(),
                    ),
                    TeamGateCommand::Cancel { id, release, team } => {
                        tap_code_server::teams::cli_gate_cancel(
                            &args.data_dir,
                            team.as_deref(),
                            id,
                            *release,
                        )
                    }
                    TeamGateCommand::Resolve {
                        id,
                        revision,
                        option,
                        comment,
                        member,
                        team,
                    } => tap_code_server::teams::cli_gate_resolve(
                        &args.data_dir,
                        team.as_deref(),
                        id,
                        *revision,
                        option,
                        comment.as_deref(),
                        member.as_deref(),
                    ),
                    TeamGateCommand::List {
                        requirement,
                        json,
                        team,
                    } => tap_code_server::teams::cli_gate_list(
                        &args.data_dir,
                        team.as_deref(),
                        requirement.as_deref(),
                        *json,
                    ),
                },
                TeamCommand::Deliver {
                    requirement,
                    batch,
                    kind,
                    reference,
                    note,
                    team,
                } => tap_code_server::teams::cli_deliver(
                    &args.data_dir,
                    team.as_deref(),
                    tap_code_server::teams::DeliverArgs {
                        requirement,
                        batch: batch.as_deref(),
                        kind,
                        reference,
                        note: note.as_deref(),
                    },
                ),
                TeamCommand::ReviewResult {
                    task,
                    must,
                    should,
                    optional,
                    verdict,
                    report,
                    reason,
                    at,
                    team,
                } => tap_code_server::teams::dashboard::cli_review_result(
                    &args.data_dir,
                    team.as_deref(),
                    task,
                    *must,
                    *should,
                    *optional,
                    verdict.as_deref(),
                    report.as_deref(),
                    reason.as_deref(),
                    at.as_deref(),
                ),
                TeamCommand::Rules { team, json } => {
                    tap_code_server::teams::cli_rules(&args.data_dir, team.as_deref(), *json)
                }
                TeamCommand::Role { to, prompt, team } => {
                    tap_code_server::teams::cli_role(&args.data_dir, team.as_deref(), to, prompt)
                }
                TeamCommand::ReviewReflect {
                    interview,
                    summary,
                    team,
                } => tap_code_server::teams::cli_review_reflect(
                    &args.data_dir,
                    team.as_deref(),
                    interview,
                    summary,
                ),
                TeamCommand::Review {
                    to,
                    score,
                    comment,
                    request,
                    team,
                } => tap_code_server::teams::cli_review(
                    &args.data_dir,
                    team.as_deref(),
                    to,
                    *score,
                    comment,
                    request.as_deref(),
                ),
                TeamCommand::Report {
                    summary,
                    commit,
                    changes,
                    verification,
                    notes,
                    status,
                    waiting_on,
                    allow_dirty,
                    task,
                    team,
                } => tap_code_server::teams::cli_report(
                    &args.data_dir,
                    team.as_deref(),
                    summary.as_deref(),
                    commit,
                    changes.as_deref(),
                    verification.as_deref(),
                    notes.as_deref(),
                    status.as_deref(),
                    waiting_on.as_deref(),
                    allow_dirty.as_deref(),
                    task.as_deref(),
                ),
                TeamCommand::Handoff { command } => match command {
                    TeamHandoffCommand::Draft {
                        id,
                        revision,
                        stdin,
                        team,
                    } => tap_code_server::teams::handoff::cli_draft(
                        &args.data_dir,
                        team.as_deref(),
                        id,
                        *revision,
                        *stdin,
                    ),
                    TeamHandoffCommand::Show {
                        term,
                        cursor,
                        json,
                        team,
                    } => tap_code_server::teams::handoff::cli_show(
                        &args.data_dir,
                        team.as_deref(),
                        term,
                        cursor.as_deref(),
                        *json,
                    ),
                    TeamHandoffCommand::Accept {
                        term,
                        revision,
                        team,
                    } => tap_code_server::teams::handoff::cli_accept(
                        &args.data_dir,
                        team.as_deref(),
                        term,
                        *revision,
                    ),
                },
            };
        }
        Command::Update { command } => {
            let (app, channel, fetch) = match command {
                UpdateCommand::Check { app, channel } => (app, channel, false),
                UpdateCommand::Fetch { app, channel } => (app, channel, true),
            };
            let result = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()?
                .block_on(tap_code_server::update::cli(
                    &args.data_dir,
                    app,
                    channel.as_deref(),
                    fetch,
                ));
            if let Err(error) = result {
                eprintln!("tap-code-server: {error}");
                std::process::exit(1);
            }
            return Ok(());
        }
        _ => {}
    }
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?
        .block_on(run(args))
}

async fn run(args: Args) -> Result<()> {
    let store = Arc::new(Store::open(&args.data_dir)?);
    match args.command {
        Command::Token { command } => match command {
            TokenCommand::Create { label, days, plain } => {
                let expires_at = match days {
                    None => None,
                    Some(days) if (1..=3650).contains(&days) => {
                        Some(tap_code_server::storage::now() + u64::from(days) * 86_400_000)
                    }
                    Some(_) => anyhow::bail!("有效期需为 1–3650 天"),
                };
                let created = store.create_token_with(&label, expires_at)?;
                if plain {
                    println!("{}", created["token"].as_str().unwrap_or_default());
                } else {
                    println!("{}", serde_json::to_string_pretty(&created)?);
                }
            }
            TokenCommand::List => {
                println!("{}", serde_json::to_string_pretty(&store.tokens()?)?);
            }
            TokenCommand::Revoke { id } => {
                let output = serde_json::json!({"revoked":store.revoke(&id)?});
                println!("{}", serde_json::to_string_pretty(&output)?);
            }
        },
        Command::Statusline { .. }
        | Command::BootstrapCredential { .. }
        | Command::Permission { .. }
        | Command::Display { .. }
        | Command::Hold { .. }
        | Command::PoolHelper { .. }
        | Command::Pool { .. }
        | Command::Guard { .. }
        | Command::Parsers
        | Command::ConsoleCtrl { .. }
        | Command::Update { .. }
        | Command::Team { .. }
        | Command::VerifyWorker { .. } => {}
        Command::Serve {
            listen,
            mut origin,
            static_dir,
            web_dir,
            app_listen,
            app_dir,
            main_site,
            release_dir,
            bridge_dir,
            push_subject,
            plugins_dir,
            themes_dir,
        } => {
            // 日誌（設定的「日志」頁）：寫在資料目錄的 logs/tap-code.log，見 logs.rs。
            tap_code_server::logs::init(&args.data_dir);
            // 執行內核與網頁端解耦：先解析發佈目錄與安裝根目錄（不依賴 app-web 存在），再由 HostedWeb 按需掛載網頁端。
            let legacy_web = web_dir.or_else(|| static_dir.clone());
            let resolved_release_dir = tap_code_server::update::resolve_release_dir(
                release_dir.as_deref(),
                legacy_web.as_deref(),
            );
            if let Some(dir) = &resolved_release_dir {
                tap_code_server::update::set_release_dir(dir.clone());
            }
            let app_root =
                tap_code_server::update::resolve_app_root(resolved_release_dir.as_deref());
            if let Some(dir) = bridge_dir {
                tap_code_server::update::set_bridge_dir(dir);
            }
            let hosted_web = tap_code_server::app_site::HostedWeb::open(
                &args.data_dir,
                app_dir.as_deref(),
                legacy_web.as_deref(),
                resolved_release_dir.as_deref(),
                app_root.as_deref(),
            );
            tap_code_server::update::set_hosted_web(Arc::clone(&hosted_web));
            if let Some(bundle) = hosted_web.active() {
                tap_code_server::update::set_web_dir(bundle.app_dir.clone());
            } else if let Some(dir) = &legacy_web {
                tap_code_server::update::set_web_dir(dir.clone());
            }
            // 回退分支的掃描結果：重新啟動後接著掃，不必從頭讀長紀錄。
            tap_code_server::rewinds::set_index_dir(args.data_dir.join("rewind-index"));
            let push = Arc::new(tap_code_server::push::Push::open(
                Arc::clone(&store),
                push_subject,
            )?);
            push.channels.seed_origins(&origin);
            let listener = tokio::net::TcpListener::bind(listen).await?;
            let address = listener.local_addr()?;
            origin.push(format!("http://{address}"));
            let mut listening = vec![address];
            // 只聽一個對外的位址時，本機迴環的同一個連接埠也聽（見 loopback_twin）；被別的程式占用時
            // 只提醒，原本的位址照常。
            let twin = match tap_code_server::loopback_twin(address) {
                Some(local) => match tokio::net::TcpListener::bind(local).await {
                    Ok(twin) => {
                        origin.push(format!("http://{local}"));
                        listening.push(local);
                        Some(twin)
                    }
                    Err(error) => {
                        tap_code_server::log_warn!("未能同时监听本机地址 {local}：{error}");
                        None
                    }
                },
                None => None,
            };
            let twin_bound = twin.is_some();
            // 舊設定仍能解析，主要網址與原本的 Flutter 網址共用同一套動態網頁路由（即使啟動時尚未掛載網頁端）。
            let (_, unknown_site) =
                tap_code_server::app_site::MainSite::parse(main_site.as_deref());
            if let Some(warning) = unknown_site {
                tap_code_server::log_warn!("{warning}");
            }
            if hosted_web.active().is_none()
                && (static_dir.is_some()
                    || app_dir.as_deref().is_some_and(|dir| {
                        !tap_code_server::app_site::is_release_app_web(
                            dir,
                            resolved_release_dir.as_deref(),
                            app_root.as_deref(),
                        )
                    }))
            {
                tap_code_server::log_warn!(
                    "尚未找到 Flutter 网页版的 index.html；当前仅提供接口与未挂载提示页，请检查 TAP_CODE_APP_DIR 或安装网页客户端。"
                );
            }
            // 另一個連接埠：聽不了只提醒，主要的照常。即使啟動時尚未掛載網頁端也使用同一套動態路由監聽。
            let mut app_listeners = Vec::new();
            if let Some(app_address) = app_listen {
                let mut wanted = vec![app_address];
                wanted.extend(tap_code_server::loopback_twin(app_address));
                for wanted in wanted {
                    let entry = if wanted == app_address {
                        Entry::App
                    } else {
                        Entry::Twin
                    };
                    match tokio::net::TcpListener::bind(wanted).await {
                        Ok(listener) => {
                            let local = listener.local_addr()?;
                            origin.push(format!("http://{local}"));
                            listening.push(local);
                            app_listeners.push(TaggedListener::new(listener, entry));
                        }
                        Err(error) => {
                            tap_code_server::log_warn!("未能监听网页应用的地址 {wanted}：{error}")
                        }
                    }
                }
            }
            let (shutdown, _) = tokio::sync::watch::channel(false);
            // 新開的 CLI 交給保管程序拿著（後端重啟、部署時不跟著結束，見 holder.rs）；
            // TAP_CODE_HOLD=0 時照舊在後端裡開終端。Windows：執行內核所在的 Job（工作排程器、
            // 服務管理員開的）不讓子程序脫離時，保管程序會跟著那個 Job 一起結束，照實記下、
            // 一律照 TAP_CODE_HOLD=0。
            let mut sessions = Manager::new(
                args.data_dir.join("replay"),
                Arc::clone(&store),
                Arc::new(
                    Native::from_env()
                        .with_tools(args.data_dir.join("tools"))
                        .with_accounts_root(args.data_dir.join("accounts")),
                ),
            );
            if tap_code_server::system::ipc::SUPPORTED
                && std::env::var("TAP_CODE_HOLD").as_deref() != Ok("0")
            {
                if !tap_code_server::system::process::breakaway_allowed() {
                    tap_code_server::log_warn!(
                        "执行内核所在的 Job 不允许子程序脱离：会话改由执行内核自己开终端，执行内核重启时会话会停止"
                    );
                } else if let Some(binary) = tap_code_server::sessions::server_program() {
                    sessions = sessions.with_holder(binary);
                }
            }
            // 上次同步的模型價格與持久化／公開模型清單：啟動時從本機讀回（零網路）。
            tap_code_server::pricing::open(&args.data_dir);
            tap_code_server::models::open(&args.data_dir);
            tap_code_server::models::seed_known(&store, &sessions.native);
            // 本機 CLI 帳號保管庫：啟動時先復原上次中斷的切換交易。
            let accounts = tap_code_server::accounts::Accounts::open(
                args.data_dir.clone(),
                Arc::clone(&store),
                Arc::clone(&sessions.native),
            );
            // 預覽特性 `nearby-guidance-preview`（Linux／macOS）開啟時才組裝附近連線執行器；
            // 預設正式建置不啟動 LAN listener、不建立 DNS-SD 廣播器、不開背景網路監聽任務。
            let (guidance, lan_runtime) = if tap_code_server::discovery::admin::PREVIEW {
                let keys = tap_code_server::discovery::tls::TlsKeyStore::new(&args.data_dir);
                match tap_code_server::discovery::bonjour::SystemInterfaceResolver::open(&keys) {
                    Ok(resolver) => {
                        let registry =
                            Arc::new(tap_code_server::discovery::lan::GenerationRegistry::new());
                        let limits = Arc::new(tap_code_server::http::nearby::Limits::default());
                        let advertiser =
                            Arc::new(tap_code_server::discovery::bonjour::MdnsSdAdvertiser::new());
                        let rt = Arc::new(tap_code_server::discovery::lan::LanTlsRuntime::new(
                            &args.data_dir,
                            registry,
                            limits,
                            Arc::new(resolver),
                            advertiser,
                            tokio::runtime::Handle::current(),
                        ));
                        let admin = tap_code_server::discovery::admin::Admin::with_runtime(
                            Arc::new(Arc::clone(&rt)),
                        );
                        (admin, Some(rt))
                    }
                    Err(error) => {
                        tap_code_server::log_warn!(
                            "无法初始化附近连接接口盐，附近连接暂不可用：{error:#}"
                        );
                        (Default::default(), None)
                    }
                }
            } else {
                (Default::default(), None)
            };
            let plugins = tap_code_server::plugins::Plugins::open_with_hosted_web(
                &args.data_dir,
                &plugins_dir,
                Some(Arc::clone(&hosted_web)),
            )?;
            let themes = tap_code_server::themes::Themes::open_with_hosted_web(
                &args.data_dir,
                &themes_dir,
                Some(Arc::clone(&hosted_web)),
            )?;
            let web_updater = Arc::new(tap_code_server::update::WebUpdater::open(
                &args.data_dir,
                app_root,
                resolved_release_dir,
                Arc::clone(&hosted_web),
            ));
            if let Err(error) = web_updater.adopt_core_settings() {
                tap_code_server::log_warn!("网页客户端未能沿用执行内核的更新频道：{error}");
            }
            let state = Arc::new(AppState {
                sessions,
                store,
                origins: origin,
                connections: Arc::new(tokio::sync::Semaphore::new(32)),
                shutdown,
                previews: tap_code_server::preview::Previews::default(),
                usage: Default::default(),
                images: tap_code_server::images::Images::default(),
                push,
                plugins,
                themes,
                hosted_web: Arc::clone(&hosted_web),
                updater: tap_code_server::update::Updater::open(&args.data_dir),
                web_updater,
                pairings: tap_code_server::pairing::Pairings::default(),
                follows: tap_code_server::follow::Follows::new(),
                quota: Default::default(),
                cpa: Default::default(),
                search: Default::default(),
                devproxy: Default::default(),
                listening: listening.clone(),
                servers: Default::default(),
                pool_flows: Default::default(),
                pool_handshakes: Arc::new(tokio::sync::Semaphore::new(16)),
                pool_registrations: Default::default(),
                pool_reverse: Default::default(),
                pool_runtime: Default::default(),
                pool_recovery_failed: Default::default(),
                accounts,
                resources_feed: Default::default(),
                pr_feed: Default::default(),
                guidance,
                memory_guard: tap_code_server::memory_guard::api::MemoryGuard::open(),
            });
            state.bind();
            // 停止訊號從這裡起由自己處理，一直用到關機。恢復寫回時持有使用者倉庫的鎖，這時被要求停止也要先放開。
            let (ask, mut asked) = tokio::sync::watch::channel(false);
            // 登記要在這裡就完成：背景工作不一定在恢復開始之前被執行到。
            let stop = stop_requested();
            tokio::spawn(async move {
                stop.await;
                let _ = ask.send(true);
            });
            let stopped = tokio::select! {
                biased;
                recovered = tap_code_server::pool::recover_before_serving(Arc::clone(&state)) => {
                    recovered?;
                    false
                }
                _ = asked.wait_for(|asked| *asked) => true,
            };
            if stopped {
                let _ = state.shutdown.send(true);
                state.pool_flows.shutdown().await;
                if let Err(error) = state.store.checkpoint() {
                    tap_code_server::log_warn!("停止时未能写回数据库日志：{error:#}");
                }
                // 可能還有執行緒在等上一次的接收程序退出，它不持有任何來源的鎖，不等它。
                std::process::exit(0);
            }
            // 晚綁定附近入口專用 Router 並啟動生命週期任務（喚醒、網卡切換、憑證續簽與優雅退出 goodbye）。
            let lan_lifecycle = lan_runtime.map(|rt| {
                rt.bind_state(&state);
                let _ = rt.set_router(http::nearby::router(Arc::clone(&state)));
                let watcher =
                    Arc::new(tap_code_server::discovery::bonjour::SystemNetworkWatcher::default());
                rt.spawn_lifecycle_for_state(Arc::clone(&state), watcher)
            });
            // 上一個後端開的、還被保管程序拿著的 CLI 先接回來；接不回來的才標成這次重啟停掉的。
            let attached = state.sessions.reattach();
            if let Err(error) = tap_code_server::teams::recover_task_attempts(&state.store) {
                tap_code_server::log_warn!("无法恢复任务发送记录：{error:#}");
            }
            if !attached.is_empty() {
                println!("Tap-Code reattached {} running session(s)", attached.len());
                note(format!("已接回 {} 个仍在运行的会话", attached.len()));
            }
            // 這兩行照舊印到標準輸出（部署腳本、測試照它找位址），日誌另外記一份中文的。
            println!("Tap-Code listening http://{address}");
            note(format!(
                "Tap-Code {} 已启动，监听 http://{address}",
                tap_code_server::VERSION
            ));
            if twin_bound {
                if let Some(local) = listening.get(1) {
                    println!("Tap-Code also listening http://{local} (this machine only)");
                    note(format!("同时监听本机地址 http://{local}"));
                }
            }
            if state.hosted_web.active().is_some() {
                note(format!("主要端口 http://{address} 提供 Flutter 网页版"));
            }
            for listener in &app_listeners {
                let local = axum::serve::Listener::local_addr(listener)?.local;
                // 保留預覽工具辨識位址的啟動訊息。
                println!("Tap-Code app listening http://{local}");
                note(format!("Flutter 网页版同时监听 http://{local}"));
            }
            // 權限與網路暴露的提醒（見 docs/deployment.md「以普通用户运行」）。
            if address.ip().is_unspecified() {
                tap_code_server::log_warn!(
                    "正在监听所有网卡（{address}）：请只监听 127.0.0.1，经 HTTPS 反向代理、Tailscale 或 SSH 隧道连接"
                );
            }
            if tap_code_server::account::is_root() {
                tap_code_server::log_warn!(
                    "正在以 root 运行：访问凭据可以在本机执行任何命令。自行部署请用普通用户安装（以该用户执行 scripts/tap-code.sh install）"
                );
            }
            tap_code_server::topics::spawn(Arc::clone(&state));
            tap_code_server::queue::spawn(Arc::clone(&state));
            tap_code_server::teams::verify::spawn(Arc::clone(&state));
            tap_code_server::quota::spawn(Arc::clone(&state));
            tap_code_server::metrics::spawn(state.shutdown.subscribe());
            tap_code_server::pairing::spawn(Arc::clone(&state));
            tap_code_server::servers::spawn(Arc::clone(&state));
            tap_code_server::pool::start(&state, &args.data_dir);
            tap_code_server::devproxy::spawn_watcher(Arc::clone(&state));
            tap_code_server::update::spawn_version_watch(state.shutdown.subscribe());
            tap_code_server::pricing::spawn_auto_sync(Arc::clone(&state));
            tap_code_server::models::spawn_auto_sync(Arc::clone(&state));
            tap_code_server::update::spawn_check(Arc::clone(&state));
            // 還沒做完的「全部更新」接著做（要在開始接受請求之前）。
            tap_code_server::update::all::resume(&state);
            tap_code_server::checkup::spawn_watch(Arc::clone(&state));
            tap_code_server::search::spawn(Arc::clone(&state));
            tap_code_server::approvals::spawn(Arc::clone(&state), &args.data_dir);
            tap_code_server::teams::spawn_poller(Arc::clone(&state));
            // 成員記憶體上限：偵測本機能力、設好成員 slice。
            tap_code_server::teams::member_limits::init(&state);
            tap_code_server::automations::spawn(Arc::clone(&state));
            tap_code_server::resources::spawn_reaper(Arc::clone(&state));
            tap_code_server::resources::spawn_feed(Arc::clone(&state));
            spawn_trim(state.shutdown.subscribe());
            if let Some(program) =
                tap_code_server::sessions::server_program().or_else(|| std::env::current_exe().ok())
            {
                tap_code_server::memory_guard::api::MemoryGuard::start(
                    &state,
                    args.data_dir.clone(),
                    program,
                );
            }
            let root_sync = state
                .memory_guard
                .supervisor()
                .map(|guard| tap_code_server::memory_guard::sync::spawn(Arc::clone(&state), guard));
            let cleanup = Arc::clone(&state);
            // 主要連接埠、迴環副本與保留的第二個連接埠共用同一套動態網頁路由。
            let app = http::hosted_router(Arc::clone(&state));
            for listener in app_listeners {
                let app = app.clone();
                let mut stop = state.shutdown.subscribe();
                tokio::spawn(async move {
                    let _ = axum::serve(
                        listener,
                        app.into_make_service_with_connect_info::<Ingress>(),
                    )
                    .with_graceful_shutdown(async move {
                        let _ = stop.wait_for(|stopped| *stopped).await;
                    })
                    .await;
                });
            }
            if let Some(twin) = twin {
                let app = app.clone();
                let mut stop = cleanup.shutdown.subscribe();
                tokio::spawn(async move {
                    let _ = axum::serve(
                        TaggedListener::new(twin, Entry::Twin),
                        app.into_make_service_with_connect_info::<Ingress>(),
                    )
                    .with_graceful_shutdown(async move {
                        let _ = stop.wait_for(|stopped| *stopped).await;
                    })
                    .await;
                });
            }
            axum::serve(
                TaggedListener::new(listener, Entry::Main),
                app.into_make_service_with_connect_info::<Ingress>(),
            )
            .with_graceful_shutdown(async move {
                let _ = asked.wait_for(|asked| *asked).await;
                let _ = cleanup.shutdown.send(true);
                tap_code_server::pool::stop(&cleanup).await;
                cleanup.pool_flows.shutdown().await;
                if let Some(lan_task) = lan_lifecycle {
                    let _ = lan_task.await;
                }
                if let Some(guard) = cleanup.memory_guard.supervisor() {
                    let _ = tokio::task::spawn_blocking(move || guard.shutdown()).await;
                }
                if let Some(sync) = root_sync {
                    let _ = sync.await;
                }
                cleanup.sessions.shutdown();
                // 正常停止時把 WAL 寫回主資料庫：停止後資料目錄只剩一個完整的資料庫檔，備份與卸載
                // （--purge）不必再等待保存的記錄。
                if let Err(error) = cleanup.store.checkpoint() {
                    tap_code_server::log_warn!("停止时未能写回数据库日志：{error:#}");
                }
            })
            .await?;
        }
    }
    Ok(())
}

/// 等到被要求停止：Ctrl+C、SIGTERM；Windows 另有主控台視窗被關掉（CTRL_CLOSE_EVENT）與系統關機
/// （CTRL_SHUTDOWN_EVENT，服務才收得到），後兩個系統只給幾秒就結束程序：保管程序拿著的會話不受影響。
///
/// 呼叫時就登記好，不等回傳的 future 被執行：之後送來的訊號都由它收下。要在 tokio 執行環境裡呼叫。
#[cfg(unix)]
fn stop_requested() -> impl std::future::Future<Output = ()> {
    use tokio::signal::unix::{signal, SignalKind};
    let mut term = signal(SignalKind::terminate()).expect("install SIGTERM");
    let mut interrupt = signal(SignalKind::interrupt()).expect("install SIGINT");
    async move {
        tokio::select! { _ = interrupt.recv() => {}, _ = term.recv() => {} }
    }
}
#[cfg(windows)]
fn stop_requested() -> impl std::future::Future<Output = ()> {
    use tokio::signal::windows::{ctrl_c, ctrl_close, ctrl_shutdown};
    let mut interrupt = ctrl_c().expect("install Ctrl+C");
    let ends = (ctrl_close(), ctrl_shutdown());
    async move {
        match ends {
            (Ok(mut close), Ok(mut shutdown)) => {
                tokio::select! {
                    _ = interrupt.recv() => {},
                    _ = close.recv() => {},
                    _ = shutdown.recv() => {},
                }
            }
            _ => {
                let _ = interrupt.recv().await;
            }
        }
    }
}
#[cfg(not(any(unix, windows)))]
async fn stop_requested() {
    let _ = tokio::signal::ctrl_c().await;
}

/// 只記進日誌（同一件事已經用 println! 印到標準輸出了）。
fn note(message: String) {
    tap_code_server::logs::note(tap_code_server::logs::Level::Info, message);
}

#[cfg(all(test, unix))]
mod tests {
    /// 收下訊號不靠背景工作先跑到：呼叫之後、第一次執行之前送來的 SIGTERM 也收得到。
    #[tokio::test]
    async fn stop_signals_are_registered_before_the_future_runs() {
        let stop = super::stop_requested();
        // SAFETY：只對測試程序自己送訊號；上一行已登記處理，不會結束程序。
        unsafe { libc::raise(libc::SIGTERM) };
        tokio::time::timeout(std::time::Duration::from_secs(10), stop)
            .await
            .unwrap();
    }
}
