// Claude Code 的命令：內建的斜杠命令、「+」裡的常用命令、選單命令與上下文明細。對應 web/src/cli/claude/index.ts 的
// COMMANDS 與適配器的 quick、menus、context（逐行搬）。
import '../logic/composer.dart' show SlashCommand;
import '../ui/icons.dart' show TapIcon;
import 'types.dart';

// 內建的斜杠命令，只是輸入提示；送出的仍是使用者看到的文字。
// Claude Code 2.1.300：/context、/agents（已移除，只印一段說明）只印出結果，/doctor 改成交給
// 模型的技能，這些都記在對話紀錄裡；/help 與其他 interactive 的命令會打開要按鍵操作的畫面。
const claudeCommands = [
  SlashCommand(command: '/compact', hint: '压缩上下文，可附加保留重点', argumentHint: '[说明]'),
  // Claude Code 工作中也能用（不排隊、不打斷這一輪）；回答顯示在終端的框裡，按 Esc 收起。
  SlashCommand(command: '/btw', hint: '顺便问一个问题，不打断当前对话', argumentHint: '<问题>', terminal: true),
  SlashCommand(command: '/clear', hint: '清空对话，开始新的上下文'),
  SlashCommand(command: '/context', hint: '查看上下文明细', instant: true),
  SlashCommand(command: '/model', hint: '切换模型', interactive: true),
  SlashCommand(command: '/resume', hint: '恢复历史对话', interactive: true),
  SlashCommand(command: '/rewind', hint: '回退到之前的节点', interactive: true),
  SlashCommand(command: '/review', hint: '审查代码改动'),
  SlashCommand(command: '/security-review', hint: '安全审查当前改动'),
  SlashCommand(command: '/init', hint: '生成 CLAUDE.md'),
  SlashCommand(command: '/memory', hint: '编辑记忆文件', interactive: true),
  SlashCommand(command: '/usage', hint: '用量与额度', interactive: true),
  SlashCommand(command: '/status', hint: '账号、模型与环境', interactive: true),
  SlashCommand(command: '/config', hint: '设置', interactive: true),
  SlashCommand(command: '/permissions', hint: '权限规则', interactive: true),
  SlashCommand(command: '/agents', hint: '子代理', instant: true),
  SlashCommand(command: '/mcp', hint: '查看和管理 MCP 服务器', interactive: true),
  SlashCommand(command: '/plugin', hint: '管理 Claude Code 插件', interactive: true),
  SlashCommand(command: '/plugins', hint: '管理 Claude Code 插件（/plugin 别名）', interactive: true),
  SlashCommand(command: '/skills', hint: '查看可用技能', interactive: true),
  SlashCommand(command: '/reload-plugins', hint: '在当前会话启用待生效的插件更改'),
  SlashCommand(command: '/reload-skills', hint: '重新读取新增或修改的技能'),
  SlashCommand(command: '/hooks', hint: '查看 hooks 设置', interactive: true),
  SlashCommand(command: '/add-dir', hint: '加入其他工作目录', argumentHint: '<目录>'),
  SlashCommand(command: '/export', hint: '导出对话', interactive: true),
  SlashCommand(command: '/doctor', hint: '诊断安装与设置', instant: true),
  SlashCommand(command: '/help', hint: '帮助', interactive: true),
  SlashCommand(command: '/exit', hint: '退出 Claude Code'),
];

const claudeQuick = [
  QuickCommand(command: '/compact', label: '压缩上下文', icon: TapIcon.minimize2),
  QuickCommand(command: '/clear', label: '清空对话', icon: TapIcon.eraser),
  QuickCommand(command: '/context', label: '上下文明细', icon: TapIcon.gauge),
  QuickCommand(command: '/rewind', label: '回退到之前', icon: TapIcon.undo2),
  QuickCommand(command: '/resume', label: '恢复历史对话', icon: TapIcon.history),
  QuickCommand(command: '/review', label: '审查改动', icon: TapIcon.scanSearch),
];

const claudeMenus = [CliMenuCommand(command: '/model', chip: MenuChip.model)];

const claudeContext = (command: '/context', label: '在终端看 /context 明细');
