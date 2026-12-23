// 官方 Antigravity CLI reference 的斜杠命令；已核對的模型選單由對話頁操作，其餘完整面板保留原生終端入口。
import '../logic/composer.dart' show SlashCommand;
import '../ui/icons.dart' show TapIcon;
import 'types.dart';

const agyCommands = [
  // agy 自己的 /model、/effort 會把選擇寫進共用的 settings.json：提示寫明。選項列換模型只作用於這個會話。
  SlashCommand(command: '/model', hint: '选择模型（同时更改新会话的默认模型）', interactive: true),
  SlashCommand(command: '/effort', hint: '更改思考强度（同时更改新会话的默认模型）', interactive: true),
  SlashCommand(command: '/permissions', hint: '管理工具权限', interactive: true),
  SlashCommand(command: '/config', hint: '管理 Antigravity 设置', interactive: true),
  SlashCommand(command: '/resume', hint: '恢复历史对话', interactive: true),
  SlashCommand(command: '/clear', hint: '清空上下文并开始新对话'),
  SlashCommand(command: '/compact', hint: '压缩上下文，可附加说明', argumentHint: '[说明]'),
  SlashCommand(command: '/fork', hint: '在终端中分叉当前对话', interactive: true),
  SlashCommand(command: '/rewind', hint: '回退到之前的节点', interactive: true),
  SlashCommand(command: '/plan', hint: '研究与制定计划', argumentHint: '[任务]'),
  SlashCommand(command: '/context', hint: '查看上下文用量', interactive: true),
  SlashCommand(command: '/usage', hint: '查看模型额度', interactive: true),
  SlashCommand(command: '/diff', hint: '查看改动与提交', interactive: true),
  SlashCommand(command: '/artifact', hint: '查看与批准成果', interactive: true),
  SlashCommand(command: '/agents', hint: '管理代理与后台子代理', interactive: true),
  SlashCommand(command: '/tasks', hint: '查看后台任务', interactive: true),
  SlashCommand(command: '/mcp', hint: '管理 MCP 服务器', interactive: true),
  SlashCommand(command: '/plugin', hint: '管理插件', interactive: true),
  SlashCommand(command: '/skills', hint: '查看技能', interactive: true),
  SlashCommand(command: '/hooks', hint: '查看当前 hook', interactive: true),
  SlashCommand(command: '/add-dir', hint: '加入其他工作目录', argumentHint: '<目录>'),
  SlashCommand(command: '/rename', hint: '更改对话名称', argumentHint: '<名称>'),
  SlashCommand(command: '/help', hint: '查看命令与快捷键', interactive: true),
  SlashCommand(command: '/btw', hint: '在后台提问，不打断当前对话', argumentHint: '<问题>', terminal: true),
  SlashCommand(command: '/boost', hint: '多代理深入推理', argumentHint: '<任务>'),
  SlashCommand(command: '/browser', hint: '交给浏览器代理操作', argumentHint: '<任务>'),
  SlashCommand(command: '/credits', hint: '查看 AI 点数', interactive: true),
  SlashCommand(command: '/goal', hint: '持续工作直到目标完成', argumentHint: '<目标>'),
  SlashCommand(command: '/grill-me', hint: '逐题访谈并明确需求', argumentHint: '[任务]'),
  SlashCommand(command: '/learn', hint: '将纠正整理为规则或技能', argumentHint: '[说明]'),
  SlashCommand(command: '/schedule', hint: '安排 CLI 内的任务', argumentHint: '<时间> <任务>'),
  SlashCommand(command: '/swarm', hint: '启动协作代理组', argumentHint: '<任务>'),
  SlashCommand(command: '/teamwork', hint: '启动多代理团队', argumentHint: '<任务>'),
  SlashCommand(command: '/keybindings', hint: '编辑键盘快捷键', interactive: true),
  SlashCommand(command: '/statusline', hint: '管理 CLI 状态列', interactive: true),
  SlashCommand(command: '/title', hint: '设置终端标题', interactive: true),
  SlashCommand(command: '/changelog', hint: '查看 CLI 更新记录', interactive: true),
  SlashCommand(command: '/codesearch', hint: '在终端中搜索代码', argumentHint: '<问题>', terminal: true),
  SlashCommand(command: '/copy', hint: '将回复复制到执行机器的剪贴板', argumentHint: '[次数|btw]', terminal: true),
  SlashCommand(command: '/open', hint: '在执行机器的编辑器中打开文件', argumentHint: '<路径>', terminal: true),
  SlashCommand(command: '/agy-customizations', hint: '创建或调整规则、技能、插件与 MCP', argumentHint: '[需求]'),
  SlashCommand(command: '/antigravity-guide', hint: '查询 Antigravity 官方使用说明', argumentHint: '[问题]'),
  SlashCommand(command: '/feedback', hint: '反馈 CLI 问题', interactive: true),
  SlashCommand(command: '/logout', hint: '退出执行机器上的 Antigravity 账号', interactive: true),
  SlashCommand(command: '/remote-control', hint: '管理 Antigravity 自己的远程连接', argumentHint: '[on|off]', terminal: true),
  SlashCommand(command: '/voice', hint: '在执行机器使用语音', argumentHint: '[live|dictate]', terminal: true),
  SlashCommand(command: '/exit', hint: '退出 Antigravity'),
];

const agyQuick = [
  QuickCommand(command: '/compact', label: '压缩上下文', icon: TapIcon.minimize2),
  QuickCommand(command: '/clear', label: '开始新对话', icon: TapIcon.squarePen),
  QuickCommand(command: '/context', label: '上下文明细', icon: TapIcon.gauge),
  QuickCommand(command: '/usage', label: '用量与额度', icon: TapIcon.activity),
  QuickCommand(command: '/diff', label: '查看改动', icon: TapIcon.fileDiff),
  QuickCommand(command: '/artifact', label: '查看成果', icon: TapIcon.scanSearch),
];

const agyContext = (command: '/context', label: '在终端看 /context 明细');
