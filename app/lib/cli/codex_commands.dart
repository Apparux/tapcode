// Codex 的命令：內建的斜杠命令、「+」裡的常用命令、選單命令與上下文明細。對應 web/src/cli/codex/index.ts 的
// COMMANDS 與適配器的 quick、menus、context（逐行搬）。
import '../logic/composer.dart' show SlashCommand;
import '../ui/icons.dart' show TapIcon;
import 'types.dart';

// 內建的斜杠命令，只是輸入提示；送出的仍是使用者看到的文字。
const codexCommands = [
  SlashCommand(command: '/model', hint: '切换模型与思考强度', interactive: true),
  SlashCommand(command: '/permissions', hint: '切换审批模式', interactive: true),
  SlashCommand(command: '/new', hint: '开始新对话'),
  SlashCommand(command: '/compact', hint: '压缩上下文'),
  SlashCommand(command: '/diff', hint: '查看改动'),
  SlashCommand(command: '/review', hint: '审阅改动', interactive: true),
  SlashCommand(command: '/init', hint: '生成 AGENTS.md'),
  SlashCommand(command: '/mention', hint: '引用文件', interactive: true),
  SlashCommand(command: '/status', hint: '会话与额度', interactive: true),
  SlashCommand(command: '/mcp', hint: '列出 MCP 服务器及可用工具', instant: true, terminal: true),
  SlashCommand(command: '/mcp verbose', hint: '查看 MCP 工具与资源详情', instant: true, terminal: true),
  SlashCommand(command: '/mcp login', hint: '登录指定的 MCP 服务器', argumentHint: '<名称>', terminal: true),
  SlashCommand(command: '/plugins', hint: '浏览和管理 Codex 插件', interactive: true),
  SlashCommand(command: '/skills', hint: '浏览可用技能', interactive: true),
  SlashCommand(command: '/quit', hint: '退出 Codex'),
];

const codexQuick = [
  QuickCommand(command: '/compact', label: '压缩上下文', icon: TapIcon.minimize2),
  QuickCommand(command: '/new', label: '开始新对话', icon: TapIcon.squarePen),
  QuickCommand(command: '/status', label: '会话与额度', icon: TapIcon.activity),
  QuickCommand(command: '/diff', label: '查看改动', icon: TapIcon.fileDiff),
  QuickCommand(command: '/review', label: '审阅改动', icon: TapIcon.scanSearch),
  QuickCommand(command: '/init', label: '生成 AGENTS.md', icon: TapIcon.filePlus2),
];

const codexMenus = [
  CliMenuCommand(command: '/model', chip: MenuChip.model),
  CliMenuCommand(command: '/permissions', chip: MenuChip.mode),
];

const codexContext = (command: '/status', label: '在终端看 /status');
